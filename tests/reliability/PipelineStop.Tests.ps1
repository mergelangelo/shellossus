param([switch]$ConstrainedLanguage)
. "$PSScriptRoot\..\helpers\ReliabilitySetup.ps1"
try {
    if (-not $ConstrainedLanguage) {
        & {
            $stopRoot = Join-Path $workspacePath 'pipeline-stop'
            $stopCfgDir = Join-Path $envData.TestRoot 'pipeline-stop-cfg'
            $stopSessDir = Join-Path $envData.TestRoot 'pipeline-stop-sess'
            $stopSignalDir = Join-Path $envData.TestRoot 'pipeline-stop-signals'
            New-Item -ItemType Directory -Path $stopRoot, $stopCfgDir, $stopSessDir, $stopSignalDir -Force | Out-Null
            $stopCfgFile = Join-Path $stopCfgDir '.env'
            Save-AgentConfig -Path $stopCfgFile -Config @{
                SHELLOSSUS_BASE_URL = 'https://example.invalid/v1'
                SHELLOSSUS_MODEL = 'test-model'
                SHELLOSSUS_API_KEY = 'test-key'
            }
            $bundledScriptPath = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'shellossus.ps1'

            function Invoke-StoppedRunspaceTurn {
                param([scriptblock]$WorkerScript, [hashtable]$Bag, [string]$ReadyFile)
                if (Test-Path -LiteralPath $ReadyFile) { Remove-Item -LiteralPath $ReadyFile -Force }
                $ps = [powershell]::Create()
                try {
                    $null = $ps.AddScript($WorkerScript).AddArgument($Bag)
                    $null = $ps.BeginInvoke()
                    $waitStart = Get-Date
                    while (-not (Test-Path -LiteralPath $ReadyFile)) {
                        if ($ps.InvocationStateInfo.State -in @('Completed', 'Failed', 'Stopped')) {
                            $reasonText = if ($ps.InvocationStateInfo.Reason) { $ps.InvocationStateInfo.Reason.Message } else { 'no reason' }
                            throw "Worker exited early ($($ps.InvocationStateInfo.State)) before ready signal: $reasonText"
                        }
                        if (((Get-Date) - $waitStart).TotalSeconds -gt 15) {
                            throw 'Timed out waiting for worker turn to reach mid-turn ready point.'
                        }
                        Start-Sleep -Milliseconds 25
                    }
                    $ps.Stop()
                }
                finally {
                    $ps.Dispose()
                }
            }

            $stopCleanupPaths = @()
            try {
                # B1. Pipeline stop during single-shot -Prompt after modifying & creating files:
                # catch is bypassed, finally rolls back modified & created files, cleans backups, and leaves session clean.
                $b1Mod = Join-Path $stopRoot 'b1-mod.txt'
                $b1New = Join-Path $stopRoot 'b1-new.txt'
                $b1Ready = Join-Path $stopSignalDir 'b1.ready'
                $b1Sess = Join-Path $stopSessDir 'b1.jsonl'
                Set-Content -LiteralPath $b1Mod -Value 'b1-original' -Encoding UTF8 -NoNewline
                Remove-Item -LiteralPath $b1New -Force -ErrorAction SilentlyContinue
                Save-AgentSession -SessionFile $b1Sess -State @{ messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'seed' }, @{ role = 'assistant'; content = 'seed-reply' }) } -Workspace $stopRoot -Model 'test-model' -SessionId 'sess-b1'
                $b1Bag = @{
                    script_path = $bundledScriptPath
                    workspace = $stopRoot
                    config_path = $stopCfgFile
                    session_file = $b1Sess
                    ready_file = $b1Ready
                    mod_file = $b1Mod
                    new_file = $b1New
                    saw_partial = $false
                    entered_catch = $false
                    backup = ''
                }
                Invoke-StoppedRunspaceTurn -ReadyFile $b1Ready -Bag $b1Bag -WorkerScript {
                    param($b)
                    $global:b1Step = 0
                    function global:Invoke-WebRequest {
                        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
                        $global:b1Step++
                        if ($global:b1Step -eq 1) {
                            $calls = @(
                                @{ id = 'b1-e'; type = 'function'; function = @{ name = 'edit_file'; arguments = '{"path":"b1-mod.txt","old_text":"b1-original","new_text":"b1-mid-turn"}' } }
                                @{ id = 'b1-w'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"b1-new.txt","content":"b1-created"}' } }
                            )
                            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{ content = ''; tool_calls = $calls } }) } | ConvertTo-Json -Depth 10 -Compress
                            Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
                            return
                        }
                        $req = $Body | ConvertFrom-Json
                        foreach ($m in @($req.messages)) {
                            if ($m.role -eq 'tool' -and $m.tool_call_id -eq 'b1-e') {
                                $b.backup = [string](($m.content | ConvertFrom-Json).backup)
                            }
                        }
                        if (((Get-Content -LiteralPath $b.mod_file -Raw -Encoding UTF8) -ceq 'b1-mid-turn') -and (Test-Path -LiteralPath $b.new_file)) {
                            $b.saw_partial = $true
                        }
                        Set-Content -LiteralPath $b.ready_file -Value 'ready' -Encoding Ascii -NoNewline
                        Microsoft.PowerShell.Utility\Start-Sleep -Seconds 30
                    }
                    function global:Write-Host { param([Parameter(ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $Separator, $ForegroundColor, $BackgroundColor) }
                    try {
                        & $b.script_path -Workspace $b.workspace -Session $b.session_file -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -Prompt 'interrupt me' -Permission AutoEdit -Mode text -ConfigPath $b.config_path
                    }
                    catch {
                        $b.entered_catch = $true
                    }
                }
                $stopCleanupPaths += $b1Bag.backup
                Assert-True ([bool]$b1Bag.saw_partial -and (-not [bool]$b1Bag.entered_catch)) "B1 pipeline stop did not hit mid-turn state or unexpectedly entered catch (saw=$($b1Bag.saw_partial), catch=$($b1Bag.entered_catch))."
                Assert-True (((Get-Content -LiteralPath $b1Mod -Raw -Encoding UTF8) -ceq 'b1-original') -and (-not (Test-Path -LiteralPath $b1New))) 'B1 pipeline stop did not roll back modified and created files in -Prompt.'
                Assert-True ([bool]$b1Bag.backup -and (-not (Test-Path -LiteralPath $b1Bag.backup))) 'B1 pipeline stop leaked temporary undo backup after clean rollback.'
                $b1Msgs = @(Read-AgentSession -SessionFile $b1Sess)
                Assert-True ($b1Msgs.Count -eq 3 -and $b1Msgs[-1].content -ceq 'seed-reply') 'B1 pipeline stop modified saved session.'

                # B2. Pipeline stop during interactive REPL turn restores files, $state.messages, and cleans up backups.
                $b2Mod = Join-Path $stopRoot 'b2-mod.txt'
                $b2New = Join-Path $stopRoot 'b2-new.txt'
                $b2Ready = Join-Path $stopSignalDir 'b2.ready'
                Set-Content -LiteralPath $b2Mod -Value 'b2-original' -Encoding UTF8 -NoNewline
                Remove-Item -LiteralPath $b2New -Force -ErrorAction SilentlyContinue
                $b2Bag = @{
                    script_path = $bundledScriptPath
                    workspace = $stopRoot
                    config_path = $stopCfgFile
                    ready_file = $b2Ready
                    mod_file = $b2Mod
                    new_file = $b2New
                    saw_partial = $false
                    entered_catch = $false
                    backup = ''
                    live_state = $null
                }
                Invoke-StoppedRunspaceTurn -ReadyFile $b2Ready -Bag $b2Bag -WorkerScript {
                    param($b)
                    $global:b2Step = 0
                    $global:b2ReadCount = 0
                    function global:Read-Host {
                        param($Prompt)
                        $global:b2ReadCount++
                        if ($global:b2ReadCount -eq 1) { return 'edit in repl then stop' }
                        return '/exit'
                    }
                    function global:Invoke-WebRequest {
                        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
                        $global:b2Step++
                        if ($global:b2Step -eq 1) {
                            $calls = @(
                                @{ id = 'b2-e'; type = 'function'; function = @{ name = 'edit_file'; arguments = '{"path":"b2-mod.txt","old_text":"b2-original","new_text":"b2-mid-turn"}' } }
                                @{ id = 'b2-w'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"b2-new.txt","content":"b2-created"}' } }
                            )
                            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{ content = ''; tool_calls = $calls } }) } | ConvertTo-Json -Depth 10 -Compress
                            Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
                            return
                        }
                        $b.live_state = $state
                        $req = $Body | ConvertFrom-Json
                        foreach ($m in @($req.messages)) {
                            if ($m.role -eq 'tool' -and $m.tool_call_id -eq 'b2-e') {
                                $b.backup = [string](($m.content | ConvertFrom-Json).backup)
                            }
                        }
                        if (((Get-Content -LiteralPath $b.mod_file -Raw -Encoding UTF8) -ceq 'b2-mid-turn') -and (Test-Path -LiteralPath $b.new_file) -and @($state.messages).Count -ge 4) {
                            $b.saw_partial = $true
                        }
                        Set-Content -LiteralPath $b.ready_file -Value 'ready' -Encoding Ascii -NoNewline
                        Microsoft.PowerShell.Utility\Start-Sleep -Seconds 30
                    }
                    function global:Write-Host { param([Parameter(ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $Separator, $ForegroundColor, $BackgroundColor) }
                    try {
                        & $b.script_path -Workspace $b.workspace -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -Permission AutoEdit -Mode text -NoSession -ConfigPath $b.config_path
                    }
                    catch {
                        $b.entered_catch = $true
                    }
                }
                $stopCleanupPaths += $b2Bag.backup
                Assert-True ([bool]$b2Bag.saw_partial -and (-not [bool]$b2Bag.entered_catch)) 'B2 REPL pipeline stop did not reach mid-turn partial state or entered catch.'
                Assert-True (((Get-Content -LiteralPath $b2Mod -Raw -Encoding UTF8) -ceq 'b2-original') -and (-not (Test-Path -LiteralPath $b2New))) 'B2 REPL pipeline stop did not restore modified and created files.'
                Assert-True ($null -ne $b2Bag.live_state -and @($b2Bag.live_state.messages).Count -eq 1 -and $b2Bag.live_state.messages[0].role -eq 'system') 'B2 REPL pipeline stop did not restore $state.messages to pre-turn snapshot.'
                Assert-True ([bool]$b2Bag.backup -and (-not (Test-Path -LiteralPath $b2Bag.backup))) 'B2 REPL pipeline stop leaked temporary undo backup.'

                # B3. Pipeline stop when rollback hits a manual-edit conflict:
                # manual edit on disk is NOT overwritten, backup survives outer Clear-AgentUndoBackups, and recovery-*.json manifest is written to disk.
                $b3ConflictDir = Join-Path $envData.TestRoot 'pipeline-stop-conflict-cfg'
                New-Item -ItemType Directory -Path $b3ConflictDir -Force | Out-Null
                $b3CfgFile = Join-Path $b3ConflictDir '.env'
                Save-AgentConfig -Path $b3CfgFile -Config @{
                    SHELLOSSUS_BASE_URL = 'https://example.invalid/v1'
                    SHELLOSSUS_MODEL = 'test-model'
                    SHELLOSSUS_API_KEY = 'test-key'
                }
                $b3File = Join-Path $stopRoot 'b3-conflict.txt'
                $b3Ready = Join-Path $stopSignalDir 'b3.ready'
                Set-Content -LiteralPath $b3File -Value 'b3-before' -Encoding UTF8 -NoNewline
                $b3Bag = @{
                    script_path = $bundledScriptPath
                    workspace = $stopRoot
                    config_path = $b3CfgFile
                    ready_file = $b3Ready
                    target_file = $b3File
                    backup = ''
                }
                Invoke-StoppedRunspaceTurn -ReadyFile $b3Ready -Bag $b3Bag -WorkerScript {
                    param($b)
                    $global:b3Step = 0
                    function global:Invoke-WebRequest {
                        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
                        $global:b3Step++
                        if ($global:b3Step -eq 1) {
                            $calls = @(
                                @{ id = 'b3-e'; type = 'function'; function = @{ name = 'edit_file'; arguments = '{"path":"b3-conflict.txt","old_text":"b3-before","new_text":"b3-agent"}' } }
                            )
                            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{ content = ''; tool_calls = $calls } }) } | ConvertTo-Json -Depth 10 -Compress
                            Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
                            return
                        }
                        $req = $Body | ConvertFrom-Json
                        $b.backup = [string](($req.messages[-1].content | ConvertFrom-Json).backup)
                        Set-Content -LiteralPath $b.target_file -Value 'b3-manual-external-edit' -Encoding UTF8 -NoNewline
                        Set-Content -LiteralPath $b.ready_file -Value 'ready' -Encoding Ascii -NoNewline
                        Microsoft.PowerShell.Utility\Start-Sleep -Seconds 30
                    }
                    function global:Write-Host { param([Parameter(ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $Separator, $ForegroundColor, $BackgroundColor) }
                    & $b.script_path -Workspace $b.workspace -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -Prompt 'conflict on stop' -Permission AutoEdit -Mode text -NoSession -ConfigPath $b.config_path
                }
                $stopCleanupPaths += $b3Bag.backup
                Assert-True ((Get-Content -LiteralPath $b3File -Raw -Encoding UTF8) -ceq 'b3-manual-external-edit') 'B3 pipeline-stop conflict overwrote manual change on disk.'
                Assert-True ([bool]$b3Bag.backup -and (Test-Path -LiteralPath $b3Bag.backup) -and ((Get-Content -LiteralPath $b3Bag.backup -Raw -Encoding UTF8) -ceq 'b3-before')) 'B3 pipeline-stop conflict did not preserve backup file across outer Clear-AgentUndoBackups.'
                $b3RecDir = Join-Path $b3ConflictDir 'recovery'
                $b3Manifests = @(Get-ChildItem -LiteralPath $b3RecDir -Filter 'recovery-*.json' -File -ErrorAction SilentlyContinue)
                Assert-True ($b3Manifests.Count -eq 1) "Expected exactly 1 recovery manifest in $b3RecDir after B3 pipeline-stop conflict, found $($b3Manifests.Count)."
                $stopCleanupPaths += $b3Manifests[0].FullName
                $b3Man = (Get-Content -LiteralPath $b3Manifests[0].FullName -Raw -Encoding UTF8) | ConvertFrom-Json
                Assert-True ($b3Man.schema -eq 'shellossus.recovery.v1' -and $b3Man.reason -eq 'pipeline_stopped' -and $b3Man.rollback_error -like '*manual changes*') 'B3 recovery manifest metadata invalid.'
                Assert-True (@($b3Man.operations).Count -eq 1 -and $b3Man.operations[0].rel_path -eq 'b3-conflict.txt' -and $b3Man.operations[0].backup -eq $b3Bag.backup -and [bool]$b3Man.operations[0].preserve_backup -and (-not [bool]$b3Man.operations[0].undone)) 'B3 recovery manifest operation record invalid.'

                # B4. /continue interrupted by pipeline stop rolls back partial /continue writes & messages
                # while preserving prior $undoStack recovery backups across outer Clear-AgentUndoBackups.
                $b4PriorFile = Join-Path $stopRoot 'b4-prior.txt'
                $b4ContMod = Join-Path $stopRoot 'b4-cont-mod.txt'
                $b4ContNew = Join-Path $stopRoot 'b4-cont-new.txt'
                $b4Ready = Join-Path $stopSignalDir 'b4.ready'
                Set-Content -LiteralPath $b4PriorFile -Value 'b4-prior-before' -Encoding UTF8 -NoNewline
                Set-Content -LiteralPath $b4ContMod -Value 'b4-cont-before' -Encoding UTF8 -NoNewline
                Remove-Item -LiteralPath $b4ContNew -Force -ErrorAction SilentlyContinue
                $b4Bag = @{
                    script_path = $bundledScriptPath
                    workspace = $stopRoot
                    config_path = $stopCfgFile
                    ready_file = $b4Ready
                    prior_file = $b4PriorFile
                    cont_mod = $b4ContMod
                    cont_new = $b4ContNew
                    prior_backup = ''
                    cont_backup = ''
                    pre_cont_msg_count = 0
                    live_state = $null
                    saw_cont_partial = $false
                }
                Invoke-StoppedRunspaceTurn -ReadyFile $b4Ready -Bag $b4Bag -WorkerScript {
                    param($b)
                    $global:b4Turn = 0
                    $global:b4Step = 0
                    $global:b4Queue = @('turn1 conflict', '/continue', '/exit')
                    function global:Read-Host {
                        param($Prompt)
                        if (-not $global:b4Queue -or @($global:b4Queue).Count -eq 0) { return '/exit' }
                        $n = [string]@($global:b4Queue)[0]
                        if (@($global:b4Queue).Count -le 1) { $global:b4Queue = @() }
                        else { $global:b4Queue = @(@($global:b4Queue)[1..(@($global:b4Queue).Count - 1)]) }
                        if ($n -eq '/continue') {
                            $global:b4Turn = 2
                            $global:b4Step = 0
                            $b.pre_cont_msg_count = @($state.messages).Count
                        }
                        elseif ($n -eq 'turn1 conflict') {
                            $global:b4Turn = 1
                            $global:b4Step = 0
                        }
                        return $n
                    }
                    function global:Start-Sleep { param($Seconds, $Milliseconds) }
                    function global:Write-Host { param([Parameter(ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $Separator, $ForegroundColor, $BackgroundColor) }
                    function global:Invoke-WebRequest {
                        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
                        $global:b4Step++
                        if ($global:b4Turn -eq 1) {
                            if ($global:b4Step -eq 1) {
                                $calls = @(@{ id = 'b4-p1'; type = 'function'; function = @{ name = 'edit_file'; arguments = '{"path":"b4-prior.txt","old_text":"b4-prior-before","new_text":"b4-prior-agent"}' } })
                                $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{ content = ''; tool_calls = $calls } }) } | ConvertTo-Json -Depth 10 -Compress
                                Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
                                return
                            }
                            $req1 = $Body | ConvertFrom-Json
                            $b.prior_backup = [string](($req1.messages[-1].content | ConvertFrom-Json).backup)
                            Set-Content -LiteralPath $b.prior_file -Value 'b4-prior-manual' -Encoding UTF8 -NoNewline
                            throw 'HTTP 500 Turn 1 Fail'
                        }
                        if ($global:b4Step -eq 1) {
                            $calls2 = @(
                                @{ id = 'b4-c1'; type = 'function'; function = @{ name = 'edit_file'; arguments = '{"path":"b4-cont-mod.txt","old_text":"b4-cont-before","new_text":"b4-cont-mid"}' } }
                                @{ id = 'b4-c2'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"b4-cont-new.txt","content":"b4-cont-created"}' } }
                            )
                            $r2 = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{ content = ''; tool_calls = $calls2 } }) } | ConvertTo-Json -Depth 10 -Compress
                            Set-Content -LiteralPath $OutFile -Value $r2 -Encoding UTF8 -NoNewline
                            return
                        }
                        $b.live_state = $state
                        $req2 = $Body | ConvertFrom-Json
                        foreach ($m in @($req2.messages)) {
                            if ($m.role -eq 'tool' -and $m.tool_call_id -eq 'b4-c1') {
                                $b.cont_backup = [string](($m.content | ConvertFrom-Json).backup)
                            }
                        }
                        if (((Get-Content -LiteralPath $b.cont_mod -Raw -Encoding UTF8) -ceq 'b4-cont-mid') -and (Test-Path -LiteralPath $b.cont_new)) {
                            $b.saw_cont_partial = $true
                        }
                        Set-Content -LiteralPath $b.ready_file -Value 'ready' -Encoding Ascii -NoNewline
                        Microsoft.PowerShell.Utility\Start-Sleep -Seconds 30
                    }
                    & $b.script_path -Workspace $b.workspace -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -Permission AutoEdit -Mode text -NoSession -ConfigPath $b.config_path
                }
                $stopCleanupPaths += @($b4Bag.prior_backup, $b4Bag.cont_backup)
                Assert-True ([bool]$b4Bag.saw_cont_partial) 'B4 /continue did not reach mid-turn partial state before Stop().'
                Assert-True (((Get-Content -LiteralPath $b4ContMod -Raw -Encoding UTF8) -ceq 'b4-cont-before') -and (-not (Test-Path -LiteralPath $b4ContNew))) 'B4 /continue pipeline stop did not roll back partial /continue writes.'
                Assert-True ([bool]$b4Bag.cont_backup -and (-not (Test-Path -LiteralPath $b4Bag.cont_backup))) 'B4 /continue pipeline stop leaked /continue temporary backup.'
                Assert-True ($null -ne $b4Bag.live_state -and @($b4Bag.live_state.messages).Count -eq $b4Bag.pre_cont_msg_count) 'B4 /continue pipeline stop did not restore pre-continue messages.'
                Assert-True ([bool]$b4Bag.prior_backup -and (Test-Path -LiteralPath $b4Bag.prior_backup) -and ((Get-Content -LiteralPath $b4Bag.prior_backup -Raw -Encoding UTF8) -ceq 'b4-prior-before')) 'B4 /continue pipeline stop lost prior undoStack recovery backup during outer Clear-AgentUndoBackups.'
            }
            finally {
                foreach ($cp in $stopCleanupPaths) {
                    if ($cp -and (Test-Path -LiteralPath $cp)) { Remove-Item -LiteralPath $cp -Force -ErrorAction SilentlyContinue }
                }
                $stopRecDir = Join-Path $stopCfgDir 'recovery'
                if (Test-Path -LiteralPath $stopRecDir) {
                    Remove-Item -LiteralPath $stopRecDir -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }
}
finally {
    . "$PSScriptRoot\..\helpers\ReliabilityCleanup.ps1"
}
