param([switch]$ConstrainedLanguage)
. "$PSScriptRoot\..\helpers\ReliabilitySetup.ps1"
try {
    # Stale session .lock metadata, dead-PID / PID-reuse / aged recovery, and fail-closed active/directory locks.
    & {
        $lockDir = Join-Path $envData.TestRoot 'stale-lock-tests'
        New-Item -ItemType Directory -Path $lockDir -Force | Out-Null
        $lockSess = Join-Path $lockDir 'session-lock.jsonl'
        $lockFile = $lockSess + '.lock'
        $lockState = @{
            session_id = 'sess-lock-test'
            workspace = $workspacePath
            model = 'test-model'
            messages = @(
                @{ role = 'system'; content = 'sys' },
                @{ role = 'user'; content = 'initial' }
            )
        }
        Save-AgentSession -SessionFile $lockSess -State $lockState -Workspace $workspacePath -Model 'test-model'

        # 1. Active save writes lock metadata (pid, start_ticks, host, created_utc) and concurrent save reports owner PID.
        $lockState.messages += @{ role = 'assistant'; content = 'with-lock-meta' }
        $script:observedLockJson = $null
        $script:concurrentLockErr = ''
        $concurrentState = @{ messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'other' }) }
        & {
            function Move-Item {
                param($LiteralPath, $Destination, [switch]$Force, $ErrorAction)
                if (Test-Path -LiteralPath $lockFile) {
                    $rawLock = Get-Content -LiteralPath $lockFile -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
                    if ($rawLock) {
                        $script:observedLockJson = $rawLock | ConvertFrom-Json
                    }
                }
                try {
                    Save-AgentSession -SessionFile $lockSess -State $concurrentState -Workspace $workspacePath -Model 'test-model'
                }
                catch {
                    $script:concurrentLockErr = [string]$_.Exception.Message
                }
                Microsoft.PowerShell.Management\Move-Item -LiteralPath $LiteralPath -Destination $Destination -Force:$Force -ErrorAction $ErrorAction
            }
            Save-AgentSession -SessionFile $lockSess -State $lockState -Workspace $workspacePath -Model 'test-model'
        }
        Assert-True ($null -ne $script:observedLockJson -and [int]$script:observedLockJson.pid -eq $PID -and ([string]$script:observedLockJson.created_utc).Length -gt 0 -and [long]$script:observedLockJson.start_ticks -gt 0 -and ([string]$script:observedLockJson.token).Length -gt 0) 'Active session .lock did not contain valid pid/start_ticks/created_utc/token metadata.'
        Assert-True ($script:concurrentLockErr -like '*save is locked*' -and $script:concurrentLockErr -like "*pid=$PID*") "Concurrent save error did not include lock owner PID: $($script:concurrentLockErr)"
        Assert-True (-not (Test-Path -LiteralPath $lockFile)) 'Lock file remained after normal save.'
        $observedHost = [string]$script:observedLockJson.host
        $observedTicks = [long]$script:observedLockJson.start_ticks
        Remove-Variable -Name observedLockJson, concurrentLockErr -Scope Script -ErrorAction SilentlyContinue

        # Find a guaranteed-dead PID for local stale-PID tests.
        $deadPid = 0
        for ($candPid = 999983; $candPid -gt 50000; $candPid -= 7) {
            if (-not (Get-Process -Id $candPid -ErrorAction SilentlyContinue)) {
                $deadPid = $candPid
                break
            }
        }
        Assert-True ($deadPid -gt 0) 'Could not find an unused PID for stale lock test.'

        # 2. Dead PID lock on same host is reclaimed automatically.
        $deadMeta = @{ pid = $deadPid; start_ticks = 123456; host = $observedHost; created_utc = [datetime]::UtcNow.ToString('o') } | ConvertTo-Json -Compress
        Set-AgentUtf8Content -LiteralPath $lockFile -Value $deadMeta
        $lockState.messages += @{ role = 'user'; content = 'after-dead-pid' }
        Save-AgentSession -SessionFile $lockSess -State $lockState -Workspace $workspacePath -Model 'test-model'
        Assert-True (-not (Test-Path -LiteralPath $lockFile)) 'Dead-PID lock was not cleaned up.'
        Assert-True (@(Get-ChildItem -LiteralPath $lockDir -Filter '*.stale-*' -Force).Count -eq 0) 'Temporary stale-lock rename artifact leaked.'
        Assert-True ((@(Read-AgentSession -SessionFile $lockSess))[-1].content -ceq 'after-dead-pid') 'Session did not save after reclaiming dead-PID lock.'

        # 3. PID reuse (live PID with mismatched 64-bit start_ticks) is reclaimed automatically, including PS 5.1 [decimal] ticks.
        $reusedTicks = $observedTicks - 1
        $reusedMeta = @{ pid = $PID; start_ticks = $reusedTicks; host = $observedHost; created_utc = [datetime]::UtcNow.ToString('o') } | ConvertTo-Json -Compress
        Set-AgentUtf8Content -LiteralPath $lockFile -Value $reusedMeta
        Assert-True (Test-AgentIntegralLong -Value ([decimal]$reusedTicks)) 'Test-AgentIntegralLong rejected PS 5.1 [decimal] 64-bit ticks.'
        $lockState.messages += @{ role = 'assistant'; content = 'after-pid-reuse' }
        Save-AgentSession -SessionFile $lockSess -State $lockState -Workspace $workspacePath -Model 'test-model'
        Assert-True (-not (Test-Path -LiteralPath $lockFile)) 'PID-reuse lock was not cleaned up.'
        Assert-True ((@(Read-AgentSession -SessionFile $lockSess))[-1].content -ceq 'after-pid-reuse') 'Session did not save after reclaiming PID-reuse lock.'

        # 3b. Ownership token & snapshot verification prevent deleting another writer's live lock.
        $otherOwnerMeta = @{ pid = $PID; start_ticks = $observedTicks; host = $observedHost; token = 'other-writer-token'; created_utc = [datetime]::UtcNow.ToString('o') } | ConvertTo-Json -Compress
        Set-AgentUtf8Content -LiteralPath $lockFile -Value $otherOwnerMeta
        Exit-AgentSessionLock -LockPath $lockFile -Token 'stale-writer-token'
        Assert-True (Test-Path -LiteralPath $lockFile) 'Exit-AgentSessionLock removed a lock owned by another token.'
        $staleSnap = @{ raw = '{"pid":1}'; length = 9; last_write_ticks = [long]1 }
        Assert-True (-not (Clear-StaleAgentSessionLock -LockPath $lockFile -ExpectedSnapshot $staleSnap)) 'Clear-StaleAgentSessionLock removed a lock that no longer matched its stale snapshot.'
        Assert-True (Test-Path -LiteralPath $lockFile) 'Live lock disappeared after mismatched snapshot reclaim attempt.'
        Exit-AgentSessionLock -LockPath $lockFile -Token 'other-writer-token'
        Assert-True (-not (Test-Path -LiteralPath $lockFile)) 'Exit-AgentSessionLock did not remove its own lock.'

        # 3c. Unknown host identity fails closed (fresh lock with empty host is NOT stolen, aged one IS).
        $unknownHostMeta = @{ pid = $deadPid; start_ticks = 123456; host = ''; created_utc = [datetime]::UtcNow.ToString('o') } | ConvertTo-Json -Compress
        Set-AgentUtf8Content -LiteralPath $lockFile -Value $unknownHostMeta
        $unkFreshState = Get-AgentSessionLockState -LockPath $lockFile
        Assert-True (-not $unkFreshState.stale) 'Fresh lock with unknown/empty host was treated as stale.'
        Set-ItemProperty -LiteralPath $lockFile -Name LastWriteTimeUtc -Value ([datetime]::UtcNow.AddMinutes(-5))
        $unkAgedState = Get-AgentSessionLockState -LockPath $lockFile
        Assert-True ($unkAgedState.stale) 'Aged lock with unknown/empty host was not treated as stale.'
        Remove-Item -LiteralPath $lockFile -Force -ErrorAction SilentlyContinue

        # 3d. Live PID with unreadable StartTime (e.g. elevated/SYSTEM PID reuse) stays blocked when fresh and ages out when old.
        $unreadableMeta = @{ pid = $PID; start_ticks = $observedTicks; host = $observedHost; created_utc = [datetime]::UtcNow.ToString('o') } | ConvertTo-Json -Compress
        Set-AgentUtf8Content -LiteralPath $lockFile -Value $unreadableMeta
        & {
            function Get-AgentProcessStartTicks { param([int]$ProcessId) return [long]0 }
            $freshUnreadable = Get-AgentSessionLockState -LockPath $lockFile
            Assert-True (-not $freshUnreadable.stale) 'Fresh lock with unreadable StartTime was prematurely marked stale.'
            Set-ItemProperty -LiteralPath $lockFile -Name LastWriteTimeUtc -Value ([datetime]::UtcNow.AddMinutes(-5))
            $agedUnreadable = Get-AgentSessionLockState -LockPath $lockFile
            Assert-True ($agedUnreadable.stale) 'Aged lock with unreadable StartTime remained wedged forever.'
        }
        Remove-Item -LiteralPath $lockFile -Force -ErrorAction SilentlyContinue

        # 3e. Dangling symlink at .lock path fails closed and never creates the target file.
        if ($env:OS -ne 'Windows_NT' -and $ExecutionContext.SessionState.LanguageMode -eq 'FullLanguage') {
            $dangleTarget = Join-Path $envData.TestRoot 'never-created-lock-target.txt'
            Remove-Item -LiteralPath $dangleTarget -Force -ErrorAction SilentlyContinue
            $symCreated = $false
            try {
                $null = New-Item -ItemType SymbolicLink -Path $lockFile -Target $dangleTarget -ErrorAction Stop
                $symCreated = $true
            }
            catch { $symCreated = $false }
            if ($symCreated) {
                $symBlocked = $false
                try {
                    Save-AgentSession -SessionFile $lockSess -State $lockState -Workspace $workspacePath -Model 'test-model'
                }
                catch {
                    if ($_.Exception.Message -like '*save is locked*') { $symBlocked = $true }
                }
                finally {
                    $targetCreated = Test-Path -LiteralPath $dangleTarget
                    Remove-Item -LiteralPath $lockFile -Force -ErrorAction SilentlyContinue
                }
                Assert-True ($symBlocked -and (-not $targetCreated)) 'Dangling symlink at .lock path was followed or not blocked.'
            }
        }

        # 4. Active live-PID lock is NOT stolen even if older than stale timeout.
        $liveMeta = @{ pid = $PID; start_ticks = $observedTicks; host = $observedHost; created_utc = [datetime]::UtcNow.AddMinutes(-10).ToString('o') } | ConvertTo-Json -Compress
        Set-AgentUtf8Content -LiteralPath $lockFile -Value $liveMeta
        Set-ItemProperty -LiteralPath $lockFile -Name LastWriteTimeUtc -Value ([datetime]::UtcNow.AddMinutes(-10))
        $liveBlocked = $false
        $liveErr = ''
        try {
            Save-AgentSession -SessionFile $lockSess -State $lockState -Workspace $workspacePath -Model 'test-model'
        }
        catch {
            $liveErr = [string]$_.Exception.Message
            if ($liveErr -like '*save is locked*' -and $liveErr -like "*pid=$PID*") { $liveBlocked = $true }
        }
        finally {
            $liveStillThere = Test-Path -LiteralPath $lockFile
            Remove-Item -LiteralPath $lockFile -Force -ErrorAction SilentlyContinue
        }
        Assert-True ($liveBlocked -and $liveStillThere) "Old lock owned by live PID was stolen or had wrong error: $liveErr"

        # 5. Fresh empty lock is NOT stolen.
        $null = New-Item -ItemType File -Path $lockFile -Force
        $freshEmptyBlocked = $false
        try {
            Save-AgentSession -SessionFile $lockSess -State $lockState -Workspace $workspacePath -Model 'test-model'
        }
        catch {
            if ($_.Exception.Message -like '*save is locked*') { $freshEmptyBlocked = $true }
        }
        finally {
            $freshEmptyKept = Test-Path -LiteralPath $lockFile
            Remove-Item -LiteralPath $lockFile -Force -ErrorAction SilentlyContinue
        }
        Assert-True ($freshEmptyBlocked -and $freshEmptyKept) 'Fresh empty lock file was stolen.'

        # 6. Aged empty and corrupt lock files ARE reclaimed.
        foreach ($staleBody in @('', '{not-valid-json')) {
            if ($staleBody) { Set-AgentUtf8Content -LiteralPath $lockFile -Value $staleBody }
            else { $null = New-Item -ItemType File -Path $lockFile -Force }
            Set-ItemProperty -LiteralPath $lockFile -Name LastWriteTimeUtc -Value ([datetime]::UtcNow.AddMinutes(-5))
            $lockState.messages += @{ role = 'user'; content = ('aged-' + $staleBody.Length) }
            Save-AgentSession -SessionFile $lockSess -State $lockState -Workspace $workspacePath -Model 'test-model'
            Assert-True (-not (Test-Path -LiteralPath $lockFile)) 'Aged unreadable/empty lock file was not reclaimed.'
        }

        # 7. Foreign-host lock with locally-dead PID is NOT stolen while fresh, but IS reclaimed once aged.
        $foreignMeta = @{ pid = $deadPid; start_ticks = 999; host = 'foreign-host-never-matches.invalid'; created_utc = [datetime]::UtcNow.ToString('o') } | ConvertTo-Json -Compress
        Set-AgentUtf8Content -LiteralPath $lockFile -Value $foreignMeta
        $foreignFreshBlocked = $false
        try {
            Save-AgentSession -SessionFile $lockSess -State $lockState -Workspace $workspacePath -Model 'test-model'
        }
        catch {
            if ($_.Exception.Message -like '*save is locked*') { $foreignFreshBlocked = $true }
        }
        Assert-True ($foreignFreshBlocked -and (Test-Path -LiteralPath $lockFile)) 'Fresh foreign-host lock was prematurely stolen.'
        Set-ItemProperty -LiteralPath $lockFile -Name LastWriteTimeUtc -Value ([datetime]::UtcNow.AddMinutes(-5))
        $lockState.messages += @{ role = 'assistant'; content = 'after-aged-foreign' }
        Save-AgentSession -SessionFile $lockSess -State $lockState -Workspace $workspacePath -Model 'test-model'
        Assert-True (-not (Test-Path -LiteralPath $lockFile)) 'Aged foreign-host lock was not reclaimed.'

        # 8. Directory at .lock path fails closed and is never deleted.
        $null = New-Item -ItemType Directory -Path $lockFile -Force
        Set-ItemProperty -LiteralPath $lockFile -Name LastWriteTimeUtc -Value ([datetime]::UtcNow.AddMinutes(-10))
        $dirBlocked = $false
        try {
            Save-AgentSession -SessionFile $lockSess -State $lockState -Workspace $workspacePath -Model 'test-model'
        }
        catch {
            if ($_.Exception.Message -like '*save is locked*') { $dirBlocked = $true }
        }
        finally {
            $dirStillExists = Test-Path -LiteralPath $lockFile -PathType Container
            Remove-Item -LiteralPath $lockFile -Force -ErrorAction SilentlyContinue
        }
        Assert-True ($dirBlocked -and $dirStillExists) 'Directory at .lock path was removed or not rejected.'
    }

    # Task 5: Retry-After parsing, exponential backoff with jitter, 3 transient retries, budget cap, non-retryable 400/401/403, and worker meta propagation.
    & {
        Assert-True ((ConvertFrom-AgentRetryAfterValue -Value '15') -eq 15) 'ConvertFrom-AgentRetryAfterValue failed for integer seconds.'
        Assert-True ((ConvertFrom-AgentRetryAfterValue -Value ' 0 ') -eq 1) 'ConvertFrom-AgentRetryAfterValue did not clamp 0 to 1.'
        Assert-True ((ConvertFrom-AgentRetryAfterValue -Value ' 7 ') -eq 7) 'ConvertFrom-AgentRetryAfterValue failed for trimmed integer.'
        $futureHttpDate = [datetime]::UtcNow.AddSeconds(30).ToString('r')
        $parsedFuture = ConvertFrom-AgentRetryAfterValue -Value $futureHttpDate
        Assert-True ($null -ne $parsedFuture -and $parsedFuture -ge 28 -and $parsedFuture -le 32) "ConvertFrom-AgentRetryAfterValue failed for future HTTP-date '$futureHttpDate': got $parsedFuture"
        $pastHttpDate = [datetime]::UtcNow.AddSeconds(-30).ToString('r')
        Assert-True ((ConvertFrom-AgentRetryAfterValue -Value $pastHttpDate) -eq 1) 'ConvertFrom-AgentRetryAfterValue did not clamp past HTTP-date to 1.'
        Assert-True ((ConvertFrom-AgentRetryAfterValue -Value '9999999999') -eq 86400) 'ConvertFrom-AgentRetryAfterValue did not cap huge positive Retry-After at 86400.'
        Assert-True ((ConvertFrom-AgentRetryAfterValue -Value '00000012') -eq 12) 'ConvertFrom-AgentRetryAfterValue failed for leading-zero integer.'
        Assert-True ((ConvertFrom-AgentRetryAfterValue -Value '15, 30') -eq 15) 'ConvertFrom-AgentRetryAfterValue failed for comma-joined duplicate Retry-After.'
        $arabicFive = [string][char]0x0665
        foreach ($badRa in @('', '   ', 'abc', '-5', '12abc', '1.5', $arabicFive)) {
            Assert-True ($null -eq (ConvertFrom-AgentRetryAfterValue -Value $badRa)) "ConvertFrom-AgentRetryAfterValue accepted invalid value '$badRa'."
        }

        Assert-True ((Get-AgentHttpRetryDelay -Attempt 0 -RetryAfterSec 17) -eq 17) 'Get-AgentHttpRetryDelay did not honor RetryAfterSec.'
        for ($sample = 0; $sample -lt 10; $sample++) {
            $d0 = Get-AgentHttpRetryDelay -Attempt 0
            $d1 = Get-AgentHttpRetryDelay -Attempt 1
            $d2 = Get-AgentHttpRetryDelay -Attempt 2
            Assert-True ($d0 -ge 2 -and $d0 -le 3) "Attempt 0 backoff+jitter out of range [2..3]: $d0"
            Assert-True ($d1 -ge 4 -and $d1 -le 6) "Attempt 1 backoff+jitter out of range [4..6]: $d1"
            Assert-True ($d2 -ge 8 -and $d2 -le 12) "Attempt 2 backoff+jitter out of range [8..12]: $d2"
        }

        $savedRetryMode = $script:OutputMode
        $savedRetryBudget = $script:MaxStepRetryBudgetSec
        $savedRetryReqTimeout = $script:RequestTimeoutSec
        $script:OutputMode = 'json'
        $script:MaxStepRetryBudgetSec = 3600
        $script:RequestTimeoutSec = 60
        $script:t5Sleeps = @()
        $script:t5Calls = 0
        $script:t5Scenario = ''
        try {
            & {
                function Start-Sleep {
                    param($Seconds, $Milliseconds)
                    if ($null -ne $Seconds) { $script:t5Sleeps += [int]$Seconds }
                }
                function Invoke-WebRequest {
                    param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
                    $script:t5Calls++
                    if ($script:t5Scenario -eq '429_retry_after') {
                        if ($script:t5Calls -eq 1) {
                            $script:LastHttpRetryAfterSec = 7
                            throw 'Response status code does not indicate success: 429 (Too Many Requests).'
                        }
                    }
                    elseif ($script:t5Scenario -eq '503_three_retries') {
                        if ($script:t5Calls -le 3) {
                            throw 'Response status code does not indicate success: 503 (Service Unavailable).'
                        }
                    }
                    elseif ($script:t5Scenario -eq '429_over_budget') {
                        $script:LastHttpRetryAfterSec = 500
                        throw 'Response status code does not indicate success: 429 (Too Many Requests).'
                    }
                    elseif ($script:t5Scenario -eq '429_over_single_cap') {
                        $script:LastHttpRetryAfterSec = 3500
                        throw 'Response status code does not indicate success: 429 (Too Many Requests).'
                    }
                    elseif ($script:t5Scenario -eq 'non_transient_401') {
                        $script:LastHttpRetryAfterSec = 2
                        throw 'Response status code does not indicate success: 401 (Unauthorized).'
                    }
                    elseif ($script:t5Scenario -eq 'non_transient_400') {
                        throw 'Response status code does not indicate success: 400 (Bad Request).'
                    }
                    elseif ($script:t5Scenario -eq 'non_transient_403') {
                        throw 'Response status code does not indicate success: 403 (Forbidden).'
                    }
                    $okReply = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'retry-ok' } }) } | ConvertTo-Json -Depth 8 -Compress
                    Set-Content -LiteralPath $OutFile -Value $okReply -Encoding UTF8 -NoNewline
                }

                # Override Get-AgentRetryAfterSeconds only for simulating header extraction on mocked errors where ErrorRecord has no HttpResponseMessage in CLM.
                $origGetRa = ${function:Get-AgentRetryAfterSeconds}
                function Get-AgentRetryAfterSeconds {
                    param($ErrorRecord)
                    if ($null -ne $script:LastHttpRetryAfterSec) { return $script:LastHttpRetryAfterSec }
                    return (& $origGetRa -ErrorRecord $ErrorRecord)
                }
                try {
                    # 1. 429 with Retry-After: 7 sleeps 7s and recovers.
                    $script:t5Scenario = '429_retry_after'
                    $script:t5Calls = 0
                    $script:t5Sleeps = @()
                    $st429 = @{ session_id = 't5-429'; workspace = $workspacePath; model = 'test-model'; messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'hi' }) }
                    Invoke-AgentTurn -State $st429 -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'k' -Root $workspacePath -Steps 2
                    Assert-True ($script:t5Calls -eq 2 -and $script:t5Sleeps.Count -eq 1 -and $script:t5Sleeps[0] -eq 7 -and $st429.messages[-1].content -ceq 'retry-ok') "429 Retry-After did not sleep 7s and recover: calls=$($script:t5Calls) sleeps=$($script:t5Sleeps -join ',')"

                    # 2. Up to 3 transient 503 retries succeed on 4th attempt with exponential backoff+jitter.
                    $script:t5Scenario = '503_three_retries'
                    $script:t5Calls = 0
                    $script:t5Sleeps = @()
                    $st503 = @{ session_id = 't5-503'; workspace = $workspacePath; model = 'test-model'; messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'hi' }) }
                    Invoke-AgentTurn -State $st503 -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'k' -Root $workspacePath -Steps 2
                    Assert-True ($script:t5Calls -eq 4 -and $script:t5Sleeps.Count -eq 3 -and $st503.messages[-1].content -ceq 'retry-ok') "3 transient 503 retries did not recover on 4th attempt: calls=$($script:t5Calls) sleeps=$($script:t5Sleeps -join ',')"
                    Assert-True ($script:t5Sleeps[0] -ge 2 -and $script:t5Sleeps[0] -le 3 -and $script:t5Sleeps[1] -ge 4 -and $script:t5Sleeps[1] -le 6 -and $script:t5Sleeps[2] -ge 8 -and $script:t5Sleeps[2] -le 12) "Unexpected backoff delays: $($script:t5Sleeps -join ',')"

                    # 3. Retry-After exceeding remaining step budget stops retrying without sleeping.
                    $script:MaxStepRetryBudgetSec = 30
                    $script:t5Scenario = '429_over_budget'
                    $script:t5Calls = 0
                    $script:t5Sleeps = @()
                    $stOver = @{ session_id = 't5-over'; workspace = $workspacePath; model = 'test-model'; messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'hi' }) }
                    $overThrew = $false
                    try {
                        Invoke-AgentTurn -State $stOver -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'k' -Root $workspacePath -Steps 2
                    }
                    catch {
                        if ($_.Exception.Message -like '*429*') { $overThrew = $true }
                    }
                    Assert-True ($overThrew -and $script:t5Calls -eq 1 -and $script:t5Sleeps.Count -eq 0) "Over-budget Retry-After did not cut off immediately: calls=$($script:t5Calls) sleeps=$($script:t5Sleeps -join ',')"
                    $script:MaxStepRetryBudgetSec = 3600

                    # 3b. Huge Retry-After (3500s) within 3600s step budget fails fast instead of sleeping ~1 hour (exceeds MaxHttpRetryDelaySec).
                    $script:t5Scenario = '429_over_single_cap'
                    $script:t5Calls = 0
                    $script:t5Sleeps = @()
                    $stCap = @{ session_id = 't5-cap'; workspace = $workspacePath; model = 'test-model'; messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'hi' }) }
                    $capThrew = $false
                    try {
                        Invoke-AgentTurn -State $stCap -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'k' -Root $workspacePath -Steps 2
                    }
                    catch {
                        if ($_.Exception.Message -like '*429*') { $capThrew = $true }
                    }
                    Assert-True ($capThrew -and $script:t5Calls -eq 1 -and $script:t5Sleeps.Count -eq 0) "Retry-After exceeding MaxHttpRetryDelaySec was not rejected fast: calls=$($script:t5Calls) sleeps=$($script:t5Sleeps -join ',')"

                    # 4. Non-transient 400, 401, 403 are never retried (even if Retry-After is present).
                    foreach ($nonTrans in @('non_transient_400', 'non_transient_401', 'non_transient_403')) {
                        $script:t5Scenario = $nonTrans
                        $script:t5Calls = 0
                        $script:t5Sleeps = @()
                        $stNt = @{ session_id = "t5-$nonTrans"; workspace = $workspacePath; model = 'test-model'; messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'hi' }) }
                        $ntThrew = $false
                        try {
                            Invoke-AgentTurn -State $stNt -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'k' -Root $workspacePath -Steps 2
                        }
                        catch { $ntThrew = $true }
                        Assert-True ($ntThrew -and $script:t5Calls -eq 1 -and $script:t5Sleeps.Count -eq 0) "Non-transient case '$nonTrans' was retried: calls=$($script:t5Calls) sleeps=$($script:t5Sleeps -join ',')"
                    }
                }
                finally {
                    Set-Item Function:\Get-AgentRetryAfterSeconds -Value $origGetRa
                }

                # 5. Get-AgentRetryAfterSeconds extracts Retry-After from hashtable, WebHeaderCollection, Dictionary<string,string[]>, and HttpResponseMessage.
                $hdrErrObj = @{ Exception = @{ Response = @{ Headers = @{ 'Retry-After' = '19' } } } }
                Assert-True ((Get-AgentRetryAfterSeconds -ErrorRecord $hdrErrObj) -eq 19) 'Get-AgentRetryAfterSeconds did not extract Retry-After from Response.Headers hashtable.'
                if ($ExecutionContext.SessionState.LanguageMode -eq 'FullLanguage') {
                    $whcRa = New-Object System.Net.WebHeaderCollection
                    $whcRa.Add('Retry-After', '13')
                    Assert-True ((Get-AgentRetryAfterSeconds -ErrorRecord @{ Exception = @{ Response = @{ Headers = $whcRa } } }) -eq 13) 'Get-AgentRetryAfterSeconds failed for WebHeaderCollection.'
                    $dictRa = New-Object 'System.Collections.Generic.Dictionary[string,string[]]'
                    $dictRa.Add('Retry-After', [string[]]@('21', '42'))
                    Assert-True ((Get-AgentRetryAfterSeconds -ErrorRecord @{ Exception = @{ Response = @{ Headers = $dictRa } } }) -eq 21) 'Get-AgentRetryAfterSeconds failed for multi-valued Dictionary header.'
                    if ($PSVersionTable.PSVersion.Major -ge 6) {
                        $httpMsgRa = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::TooManyRequests)
                        $httpMsgRa.Headers.Add('Retry-After', '8')
                        Assert-True ((Get-AgentRetryAfterSeconds -ErrorRecord @{ Exception = @{ Response = $httpMsgRa } }) -eq 8) 'Get-AgentRetryAfterSeconds failed for HttpResponseMessage Delta.'
                    }
                }

                # 6. Background HTTP worker propagates retry_after_sec via SHELLOSSUS_HTTP_META and cleans up temp file.
                $script:capturedMetaPath = ''
                function Start-Process {
                    param($FilePath, $ArgumentList, $RedirectStandardOutput, $RedirectStandardError, [switch]$NoNewWindow, [switch]$PassThru, $ErrorAction)
                    $script:capturedMetaPath = [string]$env:SHELLOSSUS_HTTP_META
                    Set-AgentUtf8Content -LiteralPath $env:SHELLOSSUS_HTTP_ERR -Value 'HTTP 429 Too Many Requests'
                    if ($env:SHELLOSSUS_HTTP_META) {
                        Set-AgentUtf8Content -LiteralPath $env:SHELLOSSUS_HTTP_META -Value '{"retry_after_sec":11}'
                    }
                    return @{ HasExited = $true; Id = 999995; ExitCode = 1 }
                }
                $bgRaTmp = New-AgentTempFile
                $bgRaThrew = $false
                try {
                    Invoke-AgentHttpRequest -Uri 'https://example.invalid/v1/chat/completions' -ApiKey 'k' -Body '{}' -OutFile $bgRaTmp.FullName -ForceBackgroundWorker
                }
                catch {
                    if ($_.Exception.Message -like '*429*') { $bgRaThrew = $true }
                }
                finally {
                    Remove-Item -LiteralPath $bgRaTmp.FullName -Force -ErrorAction SilentlyContinue
                }
                Assert-True ($bgRaThrew -and $script:LastHttpRetryAfterSec -eq 11) "Background HTTP worker did not propagate retry_after_sec=11 (got '$($script:LastHttpRetryAfterSec)')."
                Assert-True ($script:capturedMetaPath -and (-not (Test-Path -LiteralPath $script:capturedMetaPath))) 'Background HTTP worker leaked SHELLOSSUS_HTTP_META temp file.'
                $script:LastHttpRetryAfterSec = $null
            }
        }
        finally {
            $script:OutputMode = $savedRetryMode
            $script:MaxStepRetryBudgetSec = $savedRetryBudget
            $script:RequestTimeoutSec = $savedRetryReqTimeout
            $script:LastHttpRetryAfterSec = $null
            Remove-Variable -Name t5Sleeps, t5Calls, t5Scenario, capturedMetaPath -Scope Script -ErrorAction SilentlyContinue
        }
    }
}
finally {
    . "$PSScriptRoot\..\helpers\ReliabilityCleanup.ps1"
}
