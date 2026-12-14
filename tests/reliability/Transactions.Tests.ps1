param([switch]$ConstrainedLanguage)
. "$PSScriptRoot\..\helpers\ReliabilitySetup.ps1"
try {
    # Task 1: Turn transaction state machine, backup protection, recovery manifest, no double rollback,
    # Save-AgentSession rollback across entrypoints, and real PipelineStoppedException emergency rollback.
    & {
        $txRoot = Join-Path $workspacePath 'tx-lifecycle'
        $txCfgDir = Join-Path $envData.TestRoot 'tx-config'
        $txSessDir = Join-Path $envData.TestRoot 'tx-sessions'
        $txAltTmp = Join-Path $envData.TestRoot 'tx-alt-tmp'
        New-Item -ItemType Directory -Path $txRoot, $txCfgDir, $txSessDir, $txAltTmp -Force | Out-Null

        $savedTxCfg = $script:AgentConfigPath
        $savedTxSessFile = $script:ActiveSessionFile
        $savedTxPerm = $script:AgentPermission
        $savedTxMode = $script:OutputMode
        $savedEnvTemp = $env:TEMP
        $savedEnvTmpDir = $env:TMPDIR
        $savedEnvTmp = $env:TMP
        $createdManifests = @()
        $createdBackups = @()
        try {
            # 1a. Protect-AgentTurnBackups marks backups preserved and prevents Clear-AgentUndoBackups deletion.
            Protect-AgentTurnBackups -Writes @()
            $protBak = New-AgentTempFile
            $createdBackups += $protBak.FullName
            $protWrite = @{ rel_path = 'a.txt'; full_path = (Join-Path $txRoot 'a.txt'); action = 'modified'; backup = $protBak.FullName; undone = $false }
            Protect-AgentTurnBackups -Writes @($null, $protWrite)
            Assert-True ([bool]$protWrite.preserve_backup) 'Protect-AgentTurnBackups did not set preserve_backup on write entry.'
            Clear-AgentUndoBackups -UndoEntries @() -Writes @($protWrite)
            Assert-True (Test-Path -LiteralPath $protBak.FullName) 'Clear-AgentUndoBackups deleted a backup protected by Protect-AgentTurnBackups.'
            Remove-Item -LiteralPath $protBak.FullName -Force -ErrorAction SilentlyContinue

            # 1b. Write-AgentRecoveryManifest writes valid shellossus.recovery.v1 JSON in primary config recovery/,
            # secondary session recovery/, OS temp fallback, and returns '' safely on total I/O failure.
            $script:AgentConfigPath = Join-Path $txCfgDir '.env'
            $script:ActiveSessionFile = ''
            $manPath1 = Write-AgentRecoveryManifest -Workspace $txRoot -SessionId 'sess-tx-1' -Reason 'turn_failed' -RollbackError 'conflict on a.txt' -Writes @($null, $protWrite)
            $createdManifests += $manPath1
            $expectedRecDir1 = Join-Path $txCfgDir 'recovery'
            Assert-True ($manPath1 -and (Test-Path -LiteralPath $manPath1) -and ((Split-Path $manPath1 -Parent) -eq $expectedRecDir1)) "Primary config recovery manifest path invalid: $manPath1"
            Assert-True ((Split-Path $manPath1 -Leaf) -match '^recovery-\d{8}-\d{6}-\d+-\d+\.json$') "Primary recovery manifest filename format invalid: $manPath1"
            $manObj1 = (Get-Content -LiteralPath $manPath1 -Raw -Encoding UTF8) | ConvertFrom-Json
            Assert-True ($manObj1.schema -eq 'shellossus.recovery.v1' -and [bool]$manObj1.created_at -and $manObj1.reason -eq 'turn_failed' -and $manObj1.workspace -eq $txRoot -and $manObj1.session_id -eq 'sess-tx-1' -and $manObj1.rollback_error -eq 'conflict on a.txt') 'Recovery manifest metadata fields did not match schema.'
            Assert-True (@($manObj1.operations).Count -eq 1 -and $manObj1.operations[0].rel_path -eq 'a.txt' -and $manObj1.operations[0].action -eq 'modified' -and $manObj1.operations[0].backup -eq $protBak.FullName -and (-not [bool]$manObj1.operations[0].undone) -and [bool]$manObj1.operations[0].preserve_backup) 'Recovery manifest operations array did not match recorded write.'

            $script:AgentConfigPath = ''
            $script:ActiveSessionFile = Join-Path $txSessDir 'active.jsonl'
            $manPath2 = Write-AgentRecoveryManifest -Workspace $txRoot -SessionId 'sess-tx-2' -Reason 'pipeline_stopped' -RollbackError 'session fallback test' -Writes @($protWrite)
            $createdManifests += $manPath2
            $expectedRecDir2 = Join-Path $txSessDir 'recovery'
            Assert-True ($manPath2 -and (Test-Path -LiteralPath $manPath2) -and ((Split-Path $manPath2 -Parent) -eq $expectedRecDir2)) "Session-dir recovery manifest path invalid: $manPath2"

            # Block primary recovery dir with a regular file so Write-AgentRecoveryManifest falls back to OS temp.
            $blockedCfgDir = Join-Path $envData.TestRoot 'tx-blocked-cfg'
            New-Item -ItemType Directory -Path $blockedCfgDir -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $blockedCfgDir 'recovery') -Value 'not-a-dir' -Encoding Ascii -NoNewline
            $script:AgentConfigPath = Join-Path $blockedCfgDir '.env'
            $script:ActiveSessionFile = ''
            $env:TEMP = $txAltTmp
            $env:TMPDIR = $txAltTmp
            $env:TMP = $txAltTmp
            $manPath3 = Write-AgentRecoveryManifest -Workspace $txRoot -SessionId 'sess-tx-3' -Reason 'pipeline_stopped' -RollbackError 'fallback to temp' -Writes @($protWrite)
            $createdManifests += $manPath3
            Assert-True ($manPath3 -and (Test-Path -LiteralPath $manPath3) -and ((Split-Path $manPath3 -Leaf) -match '^shellossus-recovery-\d+-\d+-\d+\.json$')) "Temp fallback recovery manifest path invalid: $manPath3"
            $manObj3 = (Get-Content -LiteralPath $manPath3 -Raw -Encoding UTF8) | ConvertFrom-Json
            Assert-True ($manObj3.schema -eq 'shellossus.recovery.v1' -and $manObj3.reason -eq 'pipeline_stopped') 'Temp fallback manifest content invalid.'

            # Total I/O failure must never throw and must keep preserve_backup intact.
            $blockedTmpFile = Join-Path $envData.TestRoot 'tx-blocked-tmp-file'
            Set-Content -LiteralPath $blockedTmpFile -Value 'file-not-dir' -Encoding Ascii -NoNewline
            $env:TEMP = $blockedTmpFile
            $env:TMPDIR = $blockedTmpFile
            $env:TMP = $blockedTmpFile
            $manFail = & {
                function New-Item { throw 'Injected total manifest I/O failure.' }
                Write-AgentRecoveryManifest -Workspace $txRoot -SessionId 'sess-tx-fail' -Reason 'turn_failed' -RollbackError 'io fail' -Writes @($protWrite)
            }
            Assert-True ($manFail -ceq '' -and [bool]$protWrite.preserve_backup) 'Write-AgentRecoveryManifest threw or cleared preserve_backup on total I/O failure.'
            $env:TEMP = $savedEnvTemp
            $env:TMPDIR = $savedEnvTmpDir
            $env:TMP = $savedEnvTmp

            # 1c. Explicit state machine transitions in ConstrainedLanguage & FullLanguage:
            # active -> committed (REPL frame & -DiscardUndoFrame), active -> rolled_back, active -> recovery_required, and idempotency.
            $script:AgentConfigPath = Join-Path $txCfgDir '.env'
            $script:AgentPermission = 'AutoEdit'
            $script:OutputMode = 'json'

            $smFile = Join-Path $txRoot 'sm-target.txt'
            Set-Content -LiteralPath $smFile -Value 'sm-v0' -Encoding UTF8 -NoNewline
            $smState = @{
                session_id = 'sess-sm'
                workspace = $txRoot
                messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'u0' })
            }
            $smBox = @{ undo_stack = @() }
            $txCommit = Start-AgentTurnTransaction -State $smState -UndoBox $smBox -UndoStack @()
            Assert-True ($txCommit.state -eq 'active' -and @($script:CurrentTurnWrites).Count -eq 0) 'Start-AgentTurnTransaction did not initialize active state and empty CurrentTurnWrites.'
            $null = Invoke-AgentTool -Root $txRoot -Call @{ function = @{ name = 'edit_file'; arguments = '{"path":"sm-target.txt","old_text":"sm-v0","new_text":"sm-v1"}' } } | ConvertFrom-Json
            $commitBak = [string]$script:CurrentTurnWrites[0].backup
            $createdBackups += $commitBak
            $smState.messages += @{ role = 'assistant'; content = 'a1' }
            Complete-AgentTurnTransaction -Transaction $txCommit
            Assert-True ($txCommit.state -eq 'committed' -and @($script:CurrentTurnWrites).Count -eq 0 -and @($smBox.undo_stack).Count -eq 1 -and (Test-Path -LiteralPath $commitBak)) 'Complete-AgentTurnTransaction did not commit undo frame and clear CurrentTurnWrites.'
            $noopAfterCommit = Undo-AgentTurnTransaction -Transaction $txCommit -State $smState -Reason 'pipeline_stopped'
            Assert-True ($null -eq $noopAfterCommit -and $txCommit.state -eq 'committed' -and ((Get-Content -LiteralPath $smFile -Raw -Encoding UTF8) -ceq 'sm-v1')) 'Undo-AgentTurnTransaction rolled back an already committed transaction.'
            Clear-AgentUndoBackups -UndoEntries $smBox.undo_stack -Writes @()
            $smBox.undo_stack = @()

            # -DiscardUndoFrame (-Prompt mode) cleans up backups and keeps undo_stack empty.
            $txDiscard = Start-AgentTurnTransaction -State $smState -UndoBox $smBox -UndoStack @()
            $null = Invoke-AgentTool -Root $txRoot -Call @{ function = @{ name = 'edit_file'; arguments = '{"path":"sm-target.txt","old_text":"sm-v1","new_text":"sm-v2"}' } } | ConvertFrom-Json
            $discardBak = [string]$script:CurrentTurnWrites[0].backup
            $createdBackups += $discardBak
            Assert-True ([bool]$discardBak -and (Test-Path -LiteralPath $discardBak)) 'Fixture edit before DiscardUndoFrame did not create backup.'
            Complete-AgentTurnTransaction -Transaction $txDiscard -DiscardUndoFrame
            Assert-True ($txDiscard.state -eq 'committed' -and @($script:CurrentTurnWrites).Count -eq 0 -and @($smBox.undo_stack).Count -eq 0 -and (-not (Test-Path -LiteralPath $discardBak))) 'Complete-AgentTurnTransaction -DiscardUndoFrame leaked backup or pushed an undo frame.'

            # active -> rolled_back restores modified & created files, restores state, cleans backups, and is idempotent.
            $preRbCount = @($smState.messages).Count
            $txRb = Start-AgentTurnTransaction -State $smState -UndoBox $smBox -UndoStack @()
            $smState.messages += @{ role = 'user'; content = 'uncommitted question' }
            $null = Invoke-AgentTool -Root $txRoot -Call @{ function = @{ name = 'edit_file'; arguments = '{"path":"sm-target.txt","old_text":"sm-v2","new_text":"sm-v3"}' } } | ConvertFrom-Json
            $rbBak = [string]$script:CurrentTurnWrites[0].backup
            $createdBackups += $rbBak
            $null = Invoke-AgentTool -Root $txRoot -Call @{ function = @{ name = 'write_file'; arguments = '{"path":"sm-created.txt","content":"temp-new"}' } } | ConvertFrom-Json
            $rbRes1 = Undo-AgentTurnTransaction -Transaction $txRb -State $smState -Reason 'pipeline_stopped'
            Assert-True ($rbRes1.succeeded -and $txRb.state -eq 'rolled_back' -and @($script:CurrentTurnWrites).Count -eq 0) 'Undo-AgentTurnTransaction did not transition to rolled_back and clear CurrentTurnWrites.'
            Assert-True (((Get-Content -LiteralPath $smFile -Raw -Encoding UTF8) -ceq 'sm-v2') -and (-not (Test-Path -LiteralPath (Join-Path $txRoot 'sm-created.txt'))) -and (-not (Test-Path -LiteralPath $rbBak)) -and @($smState.messages).Count -eq $preRbCount) 'Undo-AgentTurnTransaction did not restore files, messages, and temporary backups.'
            Set-Content -LiteralPath $smFile -Value 'post-rollback-edit' -Encoding UTF8 -NoNewline
            $rbRes2 = Undo-AgentTurnTransaction -Transaction $txRb -State $smState -Reason 'pipeline_stopped'
            Assert-True ($rbRes2.succeeded -and $txRb.state -eq 'rolled_back' -and ((Get-Content -LiteralPath $smFile -Raw -Encoding UTF8) -ceq 'post-rollback-edit')) 'Second Undo-AgentTurnTransaction re-ran rollback after rolled_back.'

            # active -> recovery_required preserves manual change, keeps backup, writes manifest once, and is idempotent.
            $recDirCountBefore = @(Get-ChildItem -LiteralPath $expectedRecDir1 -Filter 'recovery-*.json' -File -ErrorAction SilentlyContinue).Count
            $txRec = Start-AgentTurnTransaction -State $smState -UndoBox $smBox -UndoStack @()
            $null = Invoke-AgentTool -Root $txRoot -Call @{ function = @{ name = 'edit_file'; arguments = '{"path":"sm-target.txt","old_text":"post-rollback-edit","new_text":"agent-conflict-edit"}' } } | ConvertFrom-Json
            $conflictBak = [string]$script:CurrentTurnWrites[0].backup
            $createdBackups += $conflictBak
            Set-Content -LiteralPath $smFile -Value 'manual-override-on-disk' -Encoding UTF8 -NoNewline
            $recRes1 = Undo-AgentTurnTransaction -Transaction $txRec -State $smState -Reason 'pipeline_stopped'
            $createdManifests += [string]$recRes1.recovery_manifest
            Assert-True ((-not $recRes1.succeeded) -and $txRec.state -eq 'recovery_required' -and [bool]$recRes1.recovery_manifest -and (Test-Path -LiteralPath $recRes1.recovery_manifest)) 'Conflict rollback did not enter recovery_required with a manifest on disk.'
            Assert-True (((Get-Content -LiteralPath $smFile -Raw -Encoding UTF8) -ceq 'manual-override-on-disk') -and (Test-Path -LiteralPath $conflictBak) -and @($smBox.undo_stack).Count -eq 1 -and [bool]$smBox.undo_stack[0].preserve_backups) 'Conflict rollback overwrote manual edit or failed to preserve backup and undo_box frame.'
            Clear-AgentUndoBackups -UndoEntries $smBox.undo_stack -Writes $script:CurrentTurnWrites
            Assert-True (Test-Path -LiteralPath $conflictBak) 'Outer Clear-AgentUndoBackups deleted backup in recovery_required state.'
            $recDirCountMid = @(Get-ChildItem -LiteralPath $expectedRecDir1 -Filter 'recovery-*.json' -File -ErrorAction SilentlyContinue).Count
            $recRes2 = Undo-AgentTurnTransaction -Transaction $txRec -State $smState -Reason 'pipeline_stopped'
            $recDirCountAfter = @(Get-ChildItem -LiteralPath $expectedRecDir1 -Filter 'recovery-*.json' -File -ErrorAction SilentlyContinue).Count
            Assert-True (($recDirCountMid -eq ($recDirCountBefore + 1)) -and ($recDirCountAfter -eq $recDirCountMid) -and ($recRes2.recovery_manifest -ceq $recRes1.recovery_manifest)) 'Repeated Undo-AgentTurnTransaction in recovery_required wrote a duplicate manifest.'
            Remove-Item -LiteralPath $conflictBak -Force -ErrorAction SilentlyContinue
            $script:CurrentTurnWrites = @()

            # 1d. Entrypoint integration: single rollback execution (no double rollback in finally after catch),
            # recovery_manifest surfaced in text & JSON modes, and Save-AgentSession failure rollback across -Prompt, REPL, and /continue.
            $entryCfgFile = Join-Path $txCfgDir 'entrypoint.env'
            Save-AgentConfig -Path $entryCfgFile -Config @{
                SHELLOSSUS_BASE_URL = 'https://example.invalid/v1'
                SHELLOSSUS_MODEL = 'test-model'
                SHELLOSSUS_API_KEY = 'test-key'
            }
            $script:AgentConfigPath = $entryCfgFile
            $entryRecDir = Join-Path $txCfgDir 'recovery'
            $global:txEntryMode = ''
            $global:txEntryStep = 0
            $global:txHostLines = @()
            $global:txRollbackCalls = 0
            $global:txRestoreCopies = 0
            $global:txQueue = @()
            $global:txLastBackup = ''
            $global:txLockPath = ''
            $global:txModTarget = Join-Path $txRoot 'entry-mod.txt'
            $savedOrigRollback = ${function:Invoke-AgentTurnRollback}
            $origCopyCmdlet = Get-Command -Name 'Copy-Item' -CommandType Cmdlet
            function script:Invoke-AgentTurnRollback {
                param($State, $Snapshot, [AllowEmptyCollection()][array]$Writes = @(), [AllowEmptyCollection()][array]$UndoStack = @(), [string]$Reason = 'turn_failed')
                $global:txRollbackCalls++
                & $savedOrigRollback @PSBoundParameters
            }
            function Copy-Item {
                param($Path, $LiteralPath, $Destination, [switch]$Force, $ErrorAction)
                if ([string]$Destination -eq [string]$global:txModTarget) {
                    $global:txRestoreCopies++
                }
                & $origCopyCmdlet @PSBoundParameters
            }
            function Invoke-WebRequest {
                param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
                $global:txEntryStep++
                if ($global:txEntryStep -eq 1) {
                    $calls = @(
                        @{ id = 'tx-e1'; type = 'function'; function = @{ name = 'edit_file'; arguments = '{"path":"entry-mod.txt","old_text":"before-entry","new_text":"after-entry"}' } }
                        @{ id = 'tx-w1'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"entry-new.txt","content":"created-entry"}' } }
                    )
                    $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{ content = ''; tool_calls = $calls } }) } | ConvertTo-Json -Depth 10 -Compress
                    Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
                    return
                }
                $parsed = $Body | ConvertFrom-Json
                foreach ($m in @($parsed.messages)) {
                    if ($m.role -eq 'tool' -and $m.tool_call_id -eq 'tx-e1') {
                        $tr = $m.content | ConvertFrom-Json
                        if ($tr.backup) { $global:txLastBackup = [string]$tr.backup }
                    }
                }
                if ($global:txEntryMode -eq 'conflict_http_fail') {
                    Set-Content -LiteralPath (Join-Path $txRoot 'entry-mod.txt') -Value 'manual-entry-conflict' -Encoding UTF8 -NoNewline
                    throw 'HTTP 500 Entry Conflict'
                }
                if ($global:txEntryMode -eq 'clean_http_fail') {
                    throw 'HTTP 500 Entry Clean'
                }
                if ($global:txEntryMode -eq 'save_fail') {
                    if ($global:txLockPath) {
                        New-Item -ItemType File -Path $global:txLockPath -Force | Out-Null
                    }
                    $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Turn finished before save.' } }) } | ConvertTo-Json -Depth 5 -Compress
                    Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
                    return
                }
                $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'ok' } }) } | ConvertTo-Json -Depth 5 -Compress
                Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
            }
            function Write-Host {
                param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $Separator, $ForegroundColor, $BackgroundColor)
                $t = ($Object | ForEach-Object { [string]$_ }) -join ' '
                if ($t) { $global:txHostLines += $t }
            }
            function Start-Sleep { param($Seconds, $Milliseconds) }
            function global:Read-Host {
                param($Prompt)
                if (-not $global:txQueue -or @($global:txQueue).Count -eq 0) { return '/exit' }
                $n = [string]@($global:txQueue)[0]
                if (@($global:txQueue).Count -le 1) { $global:txQueue = @() }
                else { $global:txQueue = @(@($global:txQueue)[1..(@($global:txQueue).Count - 1)]) }
                return $n
            }
            try {
                $entryModFile = Join-Path $txRoot 'entry-mod.txt'
                $entryNewFile = Join-Path $txRoot 'entry-new.txt'

                # (i) /continue clean catch rollback runs Invoke-AgentTurnRollback exactly once.
                Set-Content -LiteralPath $entryModFile -Value 'before-entry' -Encoding UTF8 -NoNewline
                Remove-Item -LiteralPath $entryNewFile -Force -ErrorAction SilentlyContinue
                $global:txEntryMode = 'clean_http_fail'
                $global:txEntryStep = 0
                $global:txRollbackCalls = 0
                $global:txHostLines = @()
                $script:OutputMode = 'text'
                $script:AgentPermission = 'AutoEdit'
                $contCleanState = @{ workspace = $txRoot; messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'go' }) }
                $null = Invoke-ReplContinueCommand -State $contCleanState -Endpoint 'https://example.invalid/v1/chat/completions' -Model 'test-model' -ApiKey 'fake' -RootPath $txRoot -SessionFile '' -MaxSteps 4 -UndoStack @()
                Assert-True ($global:txRollbackCalls -eq 1) "Expected /continue catch rollback to run once, ran $($global:txRollbackCalls) times."
                Assert-True (((Get-Content -LiteralPath $entryModFile -Raw -Encoding UTF8) -ceq 'before-entry') -and (-not (Test-Path -LiteralPath $entryNewFile))) '/continue clean rollback did not restore files.'

                # (ii) /continue conflict catch rollback runs once and surfaces Recovery manifest path.
                Set-Content -LiteralPath $entryModFile -Value 'before-entry' -Encoding UTF8 -NoNewline
                $global:txEntryMode = 'conflict_http_fail'
                $global:txEntryStep = 0
                $global:txRollbackCalls = 0
                $global:txHostLines = @()
                $global:txLastBackup = ''
                $contConfState = @{ session_id = 'sess-cont-conf'; workspace = $txRoot; messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'go' }) }
                $null = Invoke-ReplContinueCommand -State $contConfState -Endpoint 'https://example.invalid/v1/chat/completions' -Model 'test-model' -ApiKey 'fake' -RootPath $txRoot -SessionFile '' -MaxSteps 4 -UndoStack @()
                $createdBackups += $global:txLastBackup
                $contConfText = Strip-AnsiCodes -Text ($global:txHostLines -join "`n")
                Assert-True ($global:txRollbackCalls -eq 1) "Expected /continue conflict rollback to run once, ran $($global:txRollbackCalls) times."
                Assert-True ($contConfText -match 'Recovery manifest:\s*(\S+)') "Failed /continue rollback did not surface Recovery manifest path: $contConfText"
                $contManPath = $Matches[1]
                $createdManifests += $contManPath
                Assert-True ((Test-Path -LiteralPath $contManPath) -and (Test-Path -LiteralPath $global:txLastBackup)) '/continue conflict manifest or backup missing.'
                Remove-Item -LiteralPath $global:txLastBackup -Force -ErrorAction SilentlyContinue
                Remove-Item -LiteralPath $entryNewFile -Force -ErrorAction SilentlyContinue

                # (iii) -Prompt -Mode json conflict rollback runs once and emits recovery_manifest in turn_end JSON.
                Set-Content -LiteralPath $entryModFile -Value 'before-entry' -Encoding UTF8 -NoNewline
                $global:txEntryMode = 'conflict_http_fail'
                $global:txEntryStep = 0
                $global:txHostLines = @()
                $global:txLastBackup = ''
                $recBeforePrompt = @(Get-ChildItem -LiteralPath $entryRecDir -Filter 'recovery-*.json' -File -ErrorAction SilentlyContinue).Count
                $promptJsonThrew = $false
                try {
                    & "$PSScriptRoot\..\..\shellossus.ps1" -Workspace $txRoot -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -Prompt 'run' -Permission AutoEdit -Mode json -NoSession -ConfigPath $entryCfgFile
                }
                catch { $promptJsonThrew = $true }
                $recAfterPrompt = @(Get-ChildItem -LiteralPath $entryRecDir -Filter 'recovery-*.json' -File -ErrorAction SilentlyContinue).Count
                $createdBackups += $global:txLastBackup
                Assert-True ($promptJsonThrew -and (($recAfterPrompt - $recBeforePrompt) -eq 1)) "JSON -Prompt conflict rollback manifest delta was $($recAfterPrompt - $recBeforePrompt) (expected 1; threw=$promptJsonThrew)."
                $turnEndEv = $null
                foreach ($ln in @($global:txHostLines)) {
                    if (-not ([string]$ln).Trim()) { continue }
                    $ev = ([string]$ln) | ConvertFrom-Json
                    if ($ev.type -eq 'turn_end') { $turnEndEv = $ev }
                }
                Assert-True ($null -ne $turnEndEv -and $turnEndEv.status -eq 'error' -and [bool]$turnEndEv.recovery_manifest -and (Test-Path -LiteralPath $turnEndEv.recovery_manifest)) 'JSON -Prompt turn_end did not include a valid recovery_manifest path.'
                $createdManifests += [string]$turnEndEv.recovery_manifest
                Assert-True (Test-Path -LiteralPath $global:txLastBackup) 'JSON -Prompt deleted preserved backup after conflict.'
                Remove-Item -LiteralPath $global:txLastBackup -Force -ErrorAction SilentlyContinue
                Remove-Item -LiteralPath $entryNewFile -Force -ErrorAction SilentlyContinue

                # (iv) REPL conflict rollback runs once (1 manifest, undo:1) and surfaces Recovery manifest path.
                Set-Content -LiteralPath $entryModFile -Value 'before-entry' -Encoding UTF8 -NoNewline
                $global:txEntryMode = 'conflict_http_fail'
                $global:txEntryStep = 0
                $global:txHostLines = @()
                $global:txLastBackup = ''
                $global:txQueue = @('do repl conflict', '/exit')
                $recBeforeRepl = @(Get-ChildItem -LiteralPath $entryRecDir -Filter 'recovery-*.json' -File -ErrorAction SilentlyContinue).Count
                & "$PSScriptRoot\..\..\shellossus.ps1" -Workspace $txRoot -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -Permission AutoEdit -Mode text -NoSession -ConfigPath $entryCfgFile
                $recAfterRepl = @(Get-ChildItem -LiteralPath $entryRecDir -Filter 'recovery-*.json' -File -ErrorAction SilentlyContinue).Count
                $createdBackups += $global:txLastBackup
                $replConfText = Strip-AnsiCodes -Text ($global:txHostLines -join "`n")
                Assert-True ((($recAfterRepl - $recBeforeRepl) -eq 1) -and ($replConfText -like '*undo:1*') -and ($replConfText -notlike '*undo:2*')) "REPL conflict rollback manifest delta=$($recAfterRepl - $recBeforeRepl) or unexpected undo count: $replConfText"
                Assert-True ($replConfText -match 'Recovery manifest:\s*(\S+)') "REPL conflict rollback did not surface Recovery manifest path: $replConfText"
                $createdManifests += $Matches[1]
                Assert-True ((Test-Path -LiteralPath $Matches[1]) -and (Test-Path -LiteralPath $global:txLastBackup)) 'REPL conflict manifest or backup missing after REPL exit.'
                Remove-Item -LiteralPath $global:txLastBackup -Force -ErrorAction SilentlyContinue
                Remove-Item -LiteralPath $entryNewFile -Force -ErrorAction SilentlyContinue

                # (v) Save-AgentSession failure (before committed) rolls back modified & created files, messages, and backups across -Prompt, REPL, and /continue.
                # (v-a) -Prompt
                $promptSaveSess = Join-Path $txSessDir 'prompt-save-fail.jsonl'
                Save-AgentSession -SessionFile $promptSaveSess -State @{ messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'seed-q' }, @{ role = 'assistant'; content = 'seed-a' }) } -Workspace $txRoot -Model 'test-model' -SessionId 'sess-prompt-save'
                Set-Content -LiteralPath $entryModFile -Value 'before-entry' -Encoding UTF8 -NoNewline
                Remove-Item -LiteralPath $entryNewFile -Force -ErrorAction SilentlyContinue
                $global:txEntryMode = 'save_fail'
                $global:txEntryStep = 0
                $global:txRestoreCopies = 0
                $global:txLastBackup = ''
                $global:txLockPath = $promptSaveSess + '.lock'
                $promptSaveThrew = $false
                try {
                    & "$PSScriptRoot\..\..\shellossus.ps1" -Workspace $txRoot -Session $promptSaveSess -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -Prompt 'save fail prompt' -Permission AutoEdit -Mode text -ConfigPath $entryCfgFile
                }
                catch {
                    if ($_.Exception.Message -like '*save is locked*') { $promptSaveThrew = $true }
                }
                finally {
                    if (Test-Path -LiteralPath $global:txLockPath) { Remove-Item -LiteralPath $global:txLockPath -Force }
                }
                Assert-True ($promptSaveThrew -and $global:txRestoreCopies -eq 1) "Single-shot -Prompt Save-AgentSession failure did not roll back once (threw=$promptSaveThrew, restores=$($global:txRestoreCopies))."
                Assert-True (((Get-Content -LiteralPath $entryModFile -Raw -Encoding UTF8) -ceq 'before-entry') -and (-not (Test-Path -LiteralPath $entryNewFile)) -and (-not (Test-Path -LiteralPath $global:txLastBackup))) 'Single-shot -Prompt Save-AgentSession failure left file edits, created files, or temporary backups.'
                $promptSavedMsgs = @(Read-AgentSession -SessionFile $promptSaveSess)
                Assert-True ($promptSavedMsgs.Count -eq 3 -and $promptSavedMsgs[-1].content -ceq 'seed-a') 'Single-shot -Prompt Save-AgentSession failure corrupted saved session.'

                # (v-b) REPL
                $replSaveSess = Join-Path $txSessDir 'repl-save-fail-both.jsonl'
                Save-AgentSession -SessionFile $replSaveSess -State @{ messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'seed-rq' }, @{ role = 'assistant'; content = 'seed-ra' }) } -Workspace $txRoot -Model 'test-model' -SessionId 'sess-repl-save'
                Set-Content -LiteralPath $entryModFile -Value 'before-entry' -Encoding UTF8 -NoNewline
                Remove-Item -LiteralPath $entryNewFile -Force -ErrorAction SilentlyContinue
                $global:txEntryMode = 'save_fail'
                $global:txEntryStep = 0
                $global:txRestoreCopies = 0
                $global:txHostLines = @()
                $global:txLastBackup = ''
                $global:txLockPath = $replSaveSess + '.lock'
                $global:txQueue = @('save fail repl turn', '/status', '/exit')
                try {
                    & "$PSScriptRoot\..\..\shellossus.ps1" -Workspace $txRoot -Session $replSaveSess -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -Permission AutoEdit -Mode text -ConfigPath $entryCfgFile
                }
                finally {
                    if (Test-Path -LiteralPath $global:txLockPath) { Remove-Item -LiteralPath $global:txLockPath -Force }
                }
                $replSaveOut = Strip-AnsiCodes -Text ($global:txHostLines -join "`n")
                Assert-True ($global:txRestoreCopies -eq 1 -and ($replSaveOut -like '*Request failed; turn rolled back*save is locked*')) "REPL Save-AgentSession failure did not roll back once: restores=$($global:txRestoreCopies) out=$replSaveOut"
                Assert-True (((Get-Content -LiteralPath $entryModFile -Raw -Encoding UTF8) -ceq 'before-entry') -and (-not (Test-Path -LiteralPath $entryNewFile)) -and (-not (Test-Path -LiteralPath $global:txLastBackup))) 'REPL Save-AgentSession failure left file edits, created files, or temporary backups.'
                $replSavedMsgs = @(Read-AgentSession -SessionFile $replSaveSess)
                Assert-True ($replSavedMsgs.Count -eq 3 -and $replSavedMsgs[-1].content -ceq 'seed-ra') 'REPL Save-AgentSession failure modified saved session.'

                # (v-c) /continue
                $contSaveSess = Join-Path $txSessDir 'cont-save-fail-both.jsonl'
                Set-Content -LiteralPath $entryModFile -Value 'before-entry' -Encoding UTF8 -NoNewline
                Remove-Item -LiteralPath $entryNewFile -Force -ErrorAction SilentlyContinue
                $global:txEntryMode = 'save_fail'
                $global:txEntryStep = 0
                $global:txRollbackCalls = 0
                $global:txRestoreCopies = 0
                $global:txHostLines = @()
                $global:txLastBackup = ''
                $global:txLockPath = $contSaveSess + '.lock'
                $contSaveState = @{ workspace = $txRoot; messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'cont-seed' }) }
                try {
                    $contSaveRes = Invoke-ReplContinueCommand -State $contSaveState -Endpoint 'https://example.invalid/v1/chat/completions' -Model 'test-model' -ApiKey 'fake' -RootPath $txRoot -SessionFile $contSaveSess -MaxSteps 4 -UndoStack @()
                }
                finally {
                    if (Test-Path -LiteralPath $global:txLockPath) { Remove-Item -LiteralPath $global:txLockPath -Force }
                }
                Assert-True ($global:txRollbackCalls -eq 1 -and $global:txRestoreCopies -eq 1 -and @($contSaveRes.undo_stack).Count -eq 0) "/continue Save-AgentSession failure rollback calls=$($global:txRollbackCalls) restores=$($global:txRestoreCopies)."
                Assert-True (((Get-Content -LiteralPath $entryModFile -Raw -Encoding UTF8) -ceq 'before-entry') -and (-not (Test-Path -LiteralPath $entryNewFile)) -and (-not (Test-Path -LiteralPath $global:txLastBackup)) -and @($contSaveState.messages).Count -eq 2) '/continue Save-AgentSession failure did not restore files, messages, and backups.'
            }
            finally {
                Set-Item Function:\script:Invoke-AgentTurnRollback -Value $savedOrigRollback
                Remove-Item Function:\Copy-Item -ErrorAction SilentlyContinue
                Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
                Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
                Remove-Item Function:\Start-Sleep -ErrorAction SilentlyContinue
                Remove-Item Function:\global:Read-Host -ErrorAction SilentlyContinue
                Remove-Variable -Name txEntryMode, txEntryStep, txHostLines, txRollbackCalls, txRestoreCopies, txQueue, txLastBackup, txLockPath, txModTarget -Scope Global -ErrorAction SilentlyContinue
            }
        }
        finally {
            $script:AgentConfigPath = $savedTxCfg
            $script:ActiveSessionFile = $savedTxSessFile
            $script:AgentPermission = $savedTxPerm
            $script:OutputMode = $savedTxMode
            $env:TEMP = $savedEnvTemp
            $env:TMPDIR = $savedEnvTmpDir
            $env:TMP = $savedEnvTmp
            foreach ($mp in $createdManifests) {
                if ($mp -and (Test-Path -LiteralPath $mp)) { Remove-Item -LiteralPath $mp -Force -ErrorAction SilentlyContinue }
            }
            foreach ($bp in $createdBackups) {
                if ($bp -and (Test-Path -LiteralPath $bp)) { Remove-Item -LiteralPath $bp -Force -ErrorAction SilentlyContinue }
            }
        }
    }
}
finally {
    . "$PSScriptRoot\..\helpers\ReliabilityCleanup.ps1"
}
