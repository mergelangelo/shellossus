$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\TestHelpers.ps1"

$envData = New-TestEnvironment
$testRoot = $envData.TestRoot
$workspacePath = $envData.Workspace

try {
    Set-Content -LiteralPath (Join-Path $workspacePath 'hello.txt') -Value 'hello' -Encoding UTF8
    $setupCfgFile = Join-Path $testRoot 'setup.env'
    Set-Content -LiteralPath $setupCfgFile -Value 'SHELLOSSUS_API_KEY=fake' -Encoding Ascii
    # Regression: memory tool mutations advance $mutationEpoch and update $State.messages[0].content during Invoke-AgentTurn.
    $script:memTurnStep = 0
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $script:memTurnStep++
        if ($script:memTurnStep -eq 1) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{ content = ''; tool_calls = @(@{ id = 'mv-1'; type = 'function'; function = @{ name = 'memory'; arguments = '{"action":"view"}' } }) } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:memTurnStep -eq 2) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{ content = ''; tool_calls = @(@{ id = 'ma-1'; type = 'function'; function = @{ name = 'memory'; arguments = '{"action":"append","content":"Turn memory rule"}' } }) } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:memTurnStep -eq 3) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{ content = ''; tool_calls = @(@{ id = 'mv-2'; type = 'function'; function = @{ name = 'memory'; arguments = '{"action":"view"}' } }) } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        else {
            $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Memory turn ok.' } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
    }
    $memTurnState = @{
        workspace = $workspacePath
        messages = @(
            @{ role = 'system'; content = (Build-SystemPrompt -Root $workspacePath -ConfigDir '') },
            @{ role = 'user'; content = 'View, append, and view memory' }
        )
    }
    $prevPermMemTurn = $script:AgentPermission
    $script:AgentPermission = 'AutoEdit'
    try {
        Invoke-AgentTurn -State $memTurnState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 6 -MaxRepeatCalls 2
    }
    finally {
        $script:AgentPermission = $prevPermMemTurn
    }
    Assert-True ((-not $memTurnState.loop_detected) -and $memTurnState.messages[-1].content -eq 'Memory turn ok.' -and $memTurnState.messages[0].content.Contains('Turn memory rule')) 'Invoke-AgentTurn did not advance mutationEpoch or update system prompt after memory append.'

    # Regression (Item 7d): After context compaction removes old role='tool' messages from $State.messages,
    # Invoke-AgentTurn must remember that scoped AGENTS.md instructions were already delivered and not re-block with instructions_required.
    $scopedCompDir = Join-Path $workspacePath 'scoped-compact/sub'
    New-Item -ItemType Directory -Path $scopedCompDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $workspacePath 'scoped-compact/AGENTS.md') -Value 'Scoped compact parent rule.' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $scopedCompDir 'data.txt') -Value 'initial-data' -Encoding UTF8
    $script:scTurnStep = 0
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $payload = $Body | ConvertFrom-Json
        if ($payload.messages[0].content -like '*context compaction assistant*') {
            $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = "## Goal`nCompacted scoped history" } }) } | ConvertTo-Json -Depth 10 -Compress
            Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
            return
        }
        $script:scTurnStep++
        if ($script:scTurnStep -eq 1) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{ content = ''; tool_calls = @(@{ id = 'sc-r1'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"scoped-compact/sub/data.txt"}' } }) } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:scTurnStep -eq 2) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{ content = ''; tool_calls = @(@{ id = 'sc-r2'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"scoped-compact/sub/data.txt"}' } }) } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:scTurnStep -eq 3) {
            $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'First scoped read done.' } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:scTurnStep -eq 4) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{ content = ''; tool_calls = @(@{ id = 'sc-w1'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"scoped-compact/sub/after-compact.txt","content":"ok-after-compact"}' } }) } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        else {
            $lastToolRes = $payload.messages[-1].content | ConvertFrom-Json
            Assert-True ($lastToolRes.status -eq 'written') "Expected status=written after compaction without re-triggering instructions_required, got: $($payload.messages[-1].content)"
            $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Post-compact write succeeded immediately.' } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
    }
    $script:AgentPermission = 'AutoEdit'
    $scState = @{
        workspace = $workspacePath
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'Read scoped file' }
        )
    }
    Invoke-AgentTurn -State $scState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 5
    $scState.messages += @(
        @{ role = 'user'; content = 'Filler turn' },
        @{ role = 'assistant'; content = 'Filler reply' }
    )
    $didScCompact = Invoke-AgentCompact -State $scState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -KeepRecent 2
    Assert-True ($didScCompact -and (@($scState.messages | Where-Object { $_.role -eq 'tool' }).Count -eq 0)) 'Compaction did not remove old tool messages from $State.messages.'
    $scState.messages += @{ role = 'user'; content = 'Now write in same scoped dir after compaction' }
    Invoke-AgentTurn -State $scState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 4
    Assert-True ((Test-Path -LiteralPath (Join-Path $scopedCompDir 'after-compact.txt')) -and $scState.messages[-1].content -eq 'Post-compact write succeeded immediately.') 'Scoped AGENTS.md check re-blocked file tool call after compaction.'
    $script:AgentPermission = 'Ask'
    Remove-Item -LiteralPath (Join-Path $workspacePath 'scoped-compact') -Recurse -Force

    # Regression: Scoped AGENTS.md interception (status='instructions_required') does not consume the loop-guard repetition budget.
    $scopedRepDir = Join-Path $workspacePath 'scoped-repeat/nested'
    New-Item -ItemType Directory -Path $scopedRepDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $workspacePath 'scoped-repeat/AGENTS.md') -Value 'Scoped repeat rule.' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $scopedRepDir 'input.txt') -Value 'scoped-input-content' -Encoding UTF8
    $script:srStep = 0
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $script:srStep++
        $payload = $Body | ConvertFrom-Json
        if ($script:srStep -eq 1) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{ content = ''; tool_calls = @(@{ id = 'sr-r1'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"scoped-repeat/nested/input.txt"}' } }) } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:srStep -eq 2) {
            $firstToolRes = $payload.messages[-1].content | ConvertFrom-Json
            Assert-True ($firstToolRes.status -eq 'instructions_required') "Expected first scoped read_file to return instructions_required, got: $($payload.messages[-1].content)"
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{ content = ''; tool_calls = @(@{ id = 'sr-r2'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"scoped-repeat/nested/input.txt"}' } }) } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        else {
            $secondToolRes = $payload.messages[-1].content | ConvertFrom-Json
            Assert-True ($secondToolRes.status -ne 'repeated_call_warning' -and ([string]$secondToolRes.text).Contains('scoped-input-content')) "Expected immediate retry after instructions_required to succeed with MaxRepeatCalls=2, got: $($payload.messages[-1].content)"
            $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Scoped retry read succeeded.' } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
    }
    $srState = @{
        workspace = $workspacePath
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'Read scoped file with MaxRepeatCalls=2' }
        )
    }
    Invoke-AgentTurn -State $srState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 4 -MaxRepeatCalls 2
    Assert-True ($script:srStep -eq 3 -and (-not $srState.loop_detected) -and $srState.messages[-1].content -eq 'Scoped retry read succeeded.') 'Scoped instructions_required interception falsely triggered loop-guard penalty on immediate retry.'
    Remove-Item -LiteralPath (Join-Path $workspacePath 'scoped-repeat') -Recurse -Force

    # Regression (Item 11): REPL /memory command (Invoke-ReplMemoryCommand) supports workspace & global scopes and view/add/set/clear/all actions.
    $replMemCfgDir = Join-Path $testRoot 'repl-mem-global'
    New-Item -ItemType Directory -Path $replMemCfgDir -Force | Out-Null
    $replMemState = @{
        workspace = $workspacePath
        messages = @(
            @{ role = 'system'; content = (Build-SystemPrompt -Root $workspacePath -ConfigDir $replMemCfgDir) },
            @{ role = 'user'; content = 'hello' }
        )
    }
    Invoke-ReplMemoryCommand -State $replMemState -RootPath $workspacePath -ConfigDir $replMemCfgDir -MemArg 'global add Global pref 1'
    $globalMemFile = Join-Path $replMemCfgDir 'MEMORY.md'
    Assert-True ((Test-Path -LiteralPath $globalMemFile) -and (Get-Content -LiteralPath $globalMemFile -Raw).Contains('Global pref 1') -and $replMemState.messages[0].content.Contains('Global pref 1')) 'Invoke-ReplMemoryCommand global add failed.'
    Invoke-ReplMemoryCommand -State $replMemState -RootPath $workspacePath -ConfigDir $replMemCfgDir -MemArg 'global set # Global Replaced'
    Assert-True ((Get-Content -LiteralPath $globalMemFile -Raw).Contains('# Global Replaced') -and (-not (Get-Content -LiteralPath $globalMemFile -Raw).Contains('Global pref 1')) -and $replMemState.messages[0].content.Contains('# Global Replaced')) 'Invoke-ReplMemoryCommand global set failed.'
    Invoke-ReplMemoryCommand -State $replMemState -RootPath $workspacePath -ConfigDir $replMemCfgDir -MemArg 'set # Workspace Replaced'
    $wsMemFile = Join-Path $workspacePath '.shellossus/MEMORY.md'
    Assert-True ((Test-Path -LiteralPath $wsMemFile) -and (Get-Content -LiteralPath $wsMemFile -Raw).Contains('# Workspace Replaced') -and $replMemState.messages[0].content.Contains('# Workspace Replaced')) 'Invoke-ReplMemoryCommand workspace set failed.'
    Invoke-ReplMemoryCommand -State $replMemState -RootPath $workspacePath -ConfigDir $replMemCfgDir -MemArg 'global view'
    Invoke-ReplMemoryCommand -State $replMemState -RootPath $workspacePath -ConfigDir $replMemCfgDir -MemArg 'all'
    Invoke-ReplMemoryCommand -State $replMemState -RootPath $workspacePath -ConfigDir $replMemCfgDir -MemArg 'global clear'
    Assert-True ((-not (Test-Path -LiteralPath $globalMemFile)) -and (-not $replMemState.messages[0].content.Contains('# Global Replaced')) -and $replMemState.messages[0].content.Contains('# Workspace Replaced')) 'Invoke-ReplMemoryCommand global clear failed.'
    Invoke-ReplMemoryCommand -State $replMemState -RootPath $workspacePath -ConfigDir $replMemCfgDir -MemArg 'clear'
    Assert-True (-not (Test-Path -LiteralPath $wsMemFile)) 'Invoke-ReplMemoryCommand workspace clear failed.'

    # Regression (Task 6): Copy-SessionHashtableArray produces independent hashtable copies, and single-shot -Prompt rolls back writes and emits turn_end status='error' on failure.
    $copyTestState = @{
        messages = @(
            @{ role = 'system'; content = 'original-sys' },
            @{ role = 'user'; content = 'original-user' }
        )
        tree_entries = @(
            @{ id = 'e0001'; parent_id = $null; role = 'user'; content = 'original-user' }
        )
    }
    $beforeTurnSnap = @(Copy-SessionHashtableArray -Items $copyTestState.messages)
    $beforeTreeSnap = @(Copy-SessionHashtableArray -Items $copyTestState.tree_entries)
    $copyTestState.messages[0].content = 'mutated-sys'
    $copyTestState.tree_entries[0].content = 'mutated-user'
    Assert-True ($beforeTurnSnap.Count -eq 2 -and ($beforeTurnSnap[0] -is [hashtable]) -and $beforeTurnSnap[0].content -eq 'original-sys' -and $beforeTreeSnap.Count -eq 1 -and ($beforeTreeSnap[0] -is [hashtable]) -and $beforeTreeSnap[0].content -eq 'original-user') 'Copy-SessionHashtableArray did not deep-copy session hashtables.'

    $singleShotRollbackFile = Join-Path $workspacePath 'single-shot-rollback.txt'
    $global:ssStep = 0
    $global:ssSawFile = $false
    $global:ssJsonLines = @()
    $global:ssTargetFile = $singleShotRollbackFile
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $global:ssStep++
        if ($global:ssStep -eq 1) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = 'ss-w1'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"single-shot-rollback.txt","content":"temp-data"}' } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
            Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
            return
        }
        if (Test-Path -LiteralPath $global:ssTargetFile) { $global:ssSawFile = $true }
        throw 'HTTP 500 Internal Server Error'
    }
    function Start-Sleep {
        param($Seconds, $Milliseconds)
    }
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
        $text = ($Object | ForEach-Object { [string]$_ }) -join ' '
        if ($text.Trim()) { $global:ssJsonLines += $text }
    }
    $ssThrew = $false
    try {
        & "$PSScriptRoot\..\..\shellossus.ps1" -Workspace $workspacePath -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -Prompt 'Write file then fail' -Permission AutoEdit -Mode json -NoSession -ConfigPath $setupCfgFile
    }
    catch {
        if ($_.Exception.Message -like '*500*') { $ssThrew = $true }
    }
    finally {
        Remove-Item Function:\Start-Sleep -ErrorAction SilentlyContinue
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
    }
    try {
        Assert-True ($ssThrew -and $global:ssSawFile) "Single-shot -Prompt test did not execute step 1 write followed by step 2 HTTP 500 failure (step=$($global:ssStep), sawFile=$($global:ssSawFile), threw=$ssThrew)."
        Assert-True (-not (Test-Path -LiteralPath $singleShotRollbackFile)) 'Single-shot -Prompt failure did not roll back file created during turn.'
        Assert-True ($global:ssJsonLines.Count -ge 2) 'Single-shot -Prompt in JSON mode did not emit JSON events.'
        $lastSsEv = $global:ssJsonLines[-1] | ConvertFrom-Json -ErrorAction Stop
        Assert-True ($lastSsEv.type -eq 'turn_end' -and $lastSsEv.status -eq 'error' -and $lastSsEv.error -like '*500*') "Single-shot -Prompt failure did not emit turn_end status='error' event: $($global:ssJsonLines[-1])"
    }
    finally {
        Remove-Variable -Name ssStep, ssSawFile, ssJsonLines, ssTargetFile -Scope Global -ErrorAction SilentlyContinue
    }

    # Regression: REPL !cmd shortcut interpolates the actual command string into conversation context (not literal $cmdStr).
    $bangSessDir = Join-Path $testRoot 'bang-sessions'
    New-Item -ItemType Directory -Path $bangSessDir -Force | Out-Null
    $bangSessFile = Join-Path $bangSessDir 'bang-test.jsonl'
    $global:bangReadQueue = @('!Write-Output "bang-check-42"', '/exit')
    function global:Read-Host {
        param($Prompt)
        if (-not $global:bangReadQueue -or $global:bangReadQueue.Count -eq 0) { return '/exit' }
        $next = $global:bangReadQueue[0]
        if ($global:bangReadQueue.Count -eq 1) { $global:bangReadQueue = @() }
        else { $global:bangReadQueue = @($global:bangReadQueue[1..($global:bangReadQueue.Count - 1)]) }
        return $next
    }
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
    }
    try {
        & "$PSScriptRoot\..\..\shellossus.ps1" -Workspace $workspacePath -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -Session $bangSessFile -SessionDir $bangSessDir -ConfigPath $setupCfgFile
    }
    finally {
        Remove-Item Function:\global:Read-Host -ErrorAction SilentlyContinue
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        Remove-Variable -Name bangReadQueue -Scope Global -ErrorAction SilentlyContinue
    }
    Assert-True (Test-Path -LiteralPath $bangSessFile) 'REPL !cmd session file was not saved.'
    $bangLoadedState = @{ session_id = ''; workspace = $workspacePath; model = 'test-model'; messages = @() }
    Invoke-SessionResume -SessionFile $bangSessFile -State $bangLoadedState -CurrentWorkspace $workspacePath | Out-Null
    $bangUserMsgs = @($bangLoadedState.messages | Where-Object { $_.role -eq 'user' })
    Assert-True ($bangUserMsgs.Count -eq 1) "Expected 1 user message from !cmd in session history, got $($bangUserMsgs.Count)."
    $bangContent = [string]$bangUserMsgs[0].content
    Assert-True ($bangContent.Contains('[Shell command Write-Output "bang-check-42" exit=0]') -and (-not $bangContent.Contains('$cmdStr')) -and $bangContent.Contains('bang-check-42')) "REPL !cmd message did not interpolate command string properly: $bangContent"
}
finally {
    Stop-AgentPersistentHttpWorker
    Remove-TestEnvironment -Env $envData
}
