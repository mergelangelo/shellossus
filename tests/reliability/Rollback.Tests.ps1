param([switch]$ConstrainedLanguage)
. "$PSScriptRoot\..\helpers\ReliabilitySetup.ps1"
try {
    # Failed rollback keeps one pre-turn frame and its backups; success still reports rollback and adds no second frame.
    $script:AgentPermission = 'AutoEdit'
    $script:OutputMode = 'text'
    $global:rbHost = @()
    $global:rbStep = 0
    $global:rbBackup = ''
    $global:rbCorrupt = $true
    $global:rbFileName = ''
    $global:rbOldText = ''
    $global:rbNewText = ''
    $global:rbQueue = @()
    $global:rbRepairOnUndo = $false
    $global:rbSessionSave = $null
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $Separator, $ForegroundColor, $BackgroundColor)
        $text = ($Object | ForEach-Object { [string]$_ }) -join ' '
        if ($text) { $global:rbHost = @($global:rbHost) + @($text) }
    }
    function Start-Sleep {
        param($Seconds, $Milliseconds)
    }
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $global:rbStep++
        if ($global:rbStep -eq 1) {
            $editArgs = @{ path = [string]$global:rbFileName; old_text = [string]$global:rbOldText; new_text = [string]$global:rbNewText } | ConvertTo-Json -Compress
            $reply = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = 'rb-w1'; type = 'function'; function = @{ name = 'edit_file'; arguments = $editArgs } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
            Set-Content -LiteralPath $OutFile -Value $reply -Encoding UTF8 -NoNewline
            return
        }
        $payload = $Body | ConvertFrom-Json
        $toolRes = $payload.messages[-1].content | ConvertFrom-Json
        if ($toolRes.backup -and -not $global:rbBackup) {
            $global:rbBackup = [string]$toolRes.backup
            if ($global:rbCorrupt) {
                Set-Content -LiteralPath $global:rbBackup -Value 'damaged' -Encoding UTF8 -NoNewline
            }
        }
        if ($global:rbSessionSave) {
            if ($global:rbSessionSave.fail) {
                New-Item -ItemType File -Path $global:rbSessionSave.lock -ErrorAction Stop | Out-Null
            }
            $reply = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Finished edit.' } }) } | ConvertTo-Json -Depth 5 -Compress
            Set-Content -LiteralPath $OutFile -Value $reply -Encoding UTF8 -NoNewline
            return
        }
        throw 'HTTP 500 Internal Server Error'
    }
    function global:Read-Host {
        param($Prompt)
        if (-not $global:rbQueue -or @($global:rbQueue).Count -eq 0) { return '/exit' }
        $next = [string]@($global:rbQueue)[0]
        if (@($global:rbQueue).Count -eq 1) { $global:rbQueue = @() }
        else { $global:rbQueue = @(@($global:rbQueue)[1..(@($global:rbQueue).Count - 1)]) }
        if ($global:rbSessionSave -and $next -ceq $global:rbSessionSave.second_prompt) {
            $global:rbStep = 0
            $global:rbBackup = ''
            $global:rbOldText = $global:rbNewText
            $global:rbNewText = 'unsaved'
            $global:rbSessionSave.fail = $true
        }
        if ($global:rbSessionSave -and $next -eq '/undo') {
            Assert-True ((Get-Content -LiteralPath $global:rbSessionSave.edited_file -Raw -Encoding UTF8) -ceq 'saved') 'The failed save did not roll back the second edit.'
            Remove-Item -LiteralPath $global:rbSessionSave.lock -ErrorAction Stop
        }
        if ($global:rbRepairOnUndo -and $next -eq '/undo' -and $global:rbBackup) {
            Set-Content -LiteralPath $global:rbBackup -Value ([string]$global:rbOldText) -Encoding UTF8 -NoNewline
        }
        return $next
    }
    $rbCfg = Join-Path $envData.TestRoot 'rollback-policy.env'
    Save-AgentConfig -Path $rbCfg -Config @{
        SHELLOSSUS_BASE_URL = 'https://example.invalid/v1'
        SHELLOSSUS_MODEL = 'test-model'
        SHELLOSSUS_API_KEY = 'test-key'
    }
    $rbSessDir = Join-Path $envData.TestRoot 'rollback-sessions'
    New-Item -ItemType Directory -Path $rbSessDir -Force | Out-Null
    try {
        $global:rbFileName = 'continue-fail-rollback.txt'
        $global:rbOldText = 'before-continue'
        $global:rbNewText = 'after-continue'
        $global:rbCorrupt = $true
        $global:rbStep = 0
        $global:rbBackup = ''
        $global:rbHost = @()
        $continueFailPath = Join-Path $workspacePath $global:rbFileName
        Set-Content -LiteralPath $continueFailPath -Value $global:rbOldText -Encoding UTF8 -NoNewline
        $failState = @{
            messages = @(
                @{ role = 'system'; content = 'sys-keep' },
                @{ role = 'user'; content = 'user-keep' }
            )
            leaf_id = ''
            tree_entries = @()
        }
        Ensure-SessionTree -State $failState
        $preLeaf = [string]$failState.leaf_id
        $preTreeCount = @($failState.tree_entries).Count
        $preMsgCount = @($failState.messages).Count
        Assert-True ($preLeaf -and $preTreeCount -ge 1 -and $preMsgCount -eq 2) 'Continue fixture did not establish a pre-turn tree.'
        $failSession = Join-Path $rbSessDir 'continue-recovery.jsonl'
        $global:rbSessionSave = @{ fail = $true; lock = $failSession + '.lock' }
        $failResult = Invoke-ReplContinueCommand -State $failState -Endpoint 'https://example.invalid/v1/chat/completions' -Model 'test-model' -ApiKey 'fake' -RootPath $workspacePath -SessionFile $failSession -MaxSteps 4 -UndoStack @()
        Assert-True ((Test-Path -LiteralPath $global:rbSessionSave.lock) -and -not (Test-Path -LiteralPath $failSession)) 'The recovery case did not reach a blocked session save.'
        Remove-Item -LiteralPath $global:rbSessionSave.lock
        $global:rbSessionSave = $null
        $failText = $global:rbHost -join "`n"
        Assert-True ([string]$global:rbBackup) 'Continue fixture did not record a backup path.'
        Assert-True ((Get-Content -LiteralPath $continueFailPath -Raw -Encoding UTF8) -ceq 'after-continue') 'Failed continue restored or skipped the edit.'
        Assert-True ($failText -like '*rollback did not succeed*' -and $failText -like '*Backup verification failed*' -and $failText -notlike '*turn rolled back*') "Failed continue claimed success or hid the rollback error: $failText"
        $keptStack = @($failResult.undo_stack)
        Assert-True ($keptStack.Count -eq 1) "Failed continue kept $($keptStack.Count) undo frames."
        Assert-True (@($failState.messages).Count -gt $preMsgCount -and [string]$failState.leaf_id -ne $preLeaf -and @($failState.tree_entries).Count -gt $preTreeCount) 'Failed continue applied history or the session tree.'
        $keptFrame = $keptStack[0]
        $frameBackup = ''
        foreach ($w in @($keptFrame.writes)) { if ($w -and $w.backup) { $frameBackup = [string]$w.backup } }
        Assert-True (@($keptFrame.messages).Count -eq $preMsgCount -and [string]$keptFrame.messages[0].content -eq 'sys-keep' -and [string]$keptFrame.leaf_id -eq $preLeaf -and @($keptFrame.tree_entries).Count -eq $preTreeCount -and $frameBackup -eq [string]$global:rbBackup) 'Kept frame is not the pre-turn snapshot plus the turn writes.'
        $ordinaryBak = New-AgentTempFile
        $ordinaryEntry = @{ messages = @(); leaf_id = ''; tree_entries = @(); writes = @(@{ action = 'modified'; backup = $ordinaryBak.FullName }) }
        Clear-AgentUndoBackups -UndoEntries (@($ordinaryEntry) + $keptStack) -Writes @($script:CurrentTurnWrites)
        Assert-True (-not (Test-Path -LiteralPath $ordinaryBak.FullName)) 'Ordinary undo backup survived cleanup.'
        Assert-True (Test-Path -LiteralPath $global:rbBackup) 'Clear-AgentUndoBackups deleted a failed-rollback backup.'
        $newState = @{ messages = @(@{ role = 'system'; content = 'sys' }); workspace = $workspacePath; model = 'test-model' }
        $newRes = Invoke-ReplNewSessionCommand -State $newState -RootPath $workspacePath -ConfigDir '' -Model 'test-model' -SessionDir $rbSessDir -UndoStack $keptStack
        Assert-True (@($newRes.undo_stack).Count -eq 0 -and (Test-Path -LiteralPath $global:rbBackup)) '/new deleted a failed-rollback backup.'
        $forkState = @{
            session_id = 'sess-fork-src'
            workspace = $workspacePath
            model = 'test-model'
            messages = @(
                @{ role = 'system'; content = 'sys' },
                @{ role = 'user'; content = 'fork-user' },
                @{ role = 'assistant'; content = 'fork-assistant' }
            )
        }
        $forkRes = Invoke-ReplForkCommand -State $forkState -SessionDir $rbSessDir -UndoStack $keptStack
        Assert-True (@($forkRes.undo_stack).Count -eq 0 -and (Test-Path -LiteralPath $global:rbBackup)) '/fork deleted a failed-rollback backup.'
        $importFile = Join-Path $rbSessDir 'import-source.jsonl'
        $importSource = @{
            session_id = 'sess-import-src'
            workspace = $workspacePath
            model = 'test-model'
            messages = @(
                @{ role = 'system'; content = 'sys' },
                @{ role = 'user'; content = 'imported-user' },
                @{ role = 'assistant'; content = 'imported-assistant' }
            )
        }
        Save-AgentSession -SessionFile $importFile -State $importSource -Workspace $workspacePath -Model 'test-model' -SessionId 'sess-import-src'
        $importLive = @{ messages = @(@{ role = 'system'; content = 'live' }); workspace = $workspacePath; model = 'test-model' }
        $importRes = Invoke-ReplImportCommand -State $importLive -RootPath $workspacePath -SessionFile '' -Model 'test-model' -UndoStack $keptStack -ImportArg $importFile
        Assert-True (@($importRes.undo_stack).Count -eq 0 -and (Test-Path -LiteralPath $global:rbBackup)) '/import deleted a failed-rollback backup.'
        $resumeLive = @{ messages = @(@{ role = 'system'; content = 'live' }); workspace = $workspacePath; model = 'test-model' }
        $resumeRes = Invoke-ReplSessionsCommand -State $resumeLive -SessionDir $rbSessDir -SessionFile '' -RootPath $workspacePath -Model 'test-model' -UndoStack $keptStack -ResumeArg 'import-source.jsonl'
        Assert-True (@($resumeRes.undo_stack).Count -eq 0 -and (Test-Path -LiteralPath $global:rbBackup)) '/resume deleted a failed-rollback backup.'
        Set-Content -LiteralPath $global:rbBackup -Value 'before-continue' -Encoding UTF8 -NoNewline
        $undoRes = Invoke-ReplUndoCommand -State $failState -SessionFile '' -RootPath $workspacePath -Model 'test-model' -UndoStack $keptStack
        Assert-True ((Get-Content -LiteralPath $continueFailPath -Raw -Encoding UTF8) -ceq 'before-continue') 'A later /undo of the kept frame did not restore the file.'
        Assert-True (-not (Test-Path -LiteralPath $global:rbBackup)) 'A later successful undo left the backup file in place.'
        Assert-True (@($undoRes.undo_stack).Count -eq 0) 'Successful /undo kept the frame.'

        $script:AgentPermission = 'AutoEdit'
        $global:rbFileName = 'continue-ok-rollback.txt'
        $global:rbOldText = 'before-ok'
        $global:rbNewText = 'after-ok'
        $global:rbCorrupt = $false
        $global:rbStep = 0
        $global:rbBackup = ''
        $global:rbHost = @()
        $continueOkPath = Join-Path $workspacePath $global:rbFileName
        Set-Content -LiteralPath $continueOkPath -Value $global:rbOldText -Encoding UTF8 -NoNewline
        $okState = @{
            messages = @(
                @{ role = 'system'; content = 'sys-ok' },
                @{ role = 'user'; content = 'user-ok' }
            )
            leaf_id = ''
            tree_entries = @()
        }
        Ensure-SessionTree -State $okState
        $okPreLeaf = [string]$okState.leaf_id
        $priorFrame = @{ messages = @(@{ role = 'system'; content = 'prior-frame' }); leaf_id = 'prior'; tree_entries = @(); writes = @() }
        $continueSession = Join-Path $rbSessDir 'continue-save.jsonl'
        $global:rbSessionSave = @{ fail = $true; lock = $continueSession + '.lock' }
        $okResult = Invoke-ReplContinueCommand -State $okState -Endpoint 'https://example.invalid/v1/chat/completions' -Model 'test-model' -ApiKey 'fake' -RootPath $workspacePath -SessionFile $continueSession -MaxSteps 4 -UndoStack @($priorFrame) -LastFailedQuestion 'previous failed prompt'
        Remove-Item -LiteralPath $global:rbSessionSave.lock -ErrorAction Stop
        $global:rbSessionSave = $null
        $okText = $global:rbHost -join "`n"
        Assert-True ($okText -like '*Continue failed; turn rolled back:*save is locked*' -and $okText -notlike '*did not succeed*') "A failed continue save did not report rollback: $okText"
        Assert-True (@($okResult.undo_stack).Count -eq 1 -and [string]$okResult.undo_stack[0].messages[0].content -eq 'prior-frame') 'A failed continue save kept a second undo frame.'
        Assert-True ($okResult.last_failed_question -ceq 'previous failed prompt') 'A failed continue save discarded the pending retry.'
        Assert-True ((Get-Content -LiteralPath $continueOkPath -Raw -Encoding UTF8) -ceq 'before-ok') 'Successful continue did not restore the file.'
        Assert-True (@($okState.messages).Count -eq 2 -and [string]$okState.messages[1].content -eq 'user-ok' -and [string]$okState.leaf_id -eq $okPreLeaf) 'Successful continue did not restore history.'
        Assert-True ([string]$global:rbBackup -and -not (Test-Path -LiteralPath $global:rbBackup)) 'Successful continue left the backup file in place.'

        $global:rbFileName = 'repl-fail-rollback.txt'
        $global:rbOldText = 'before-repl'
        $global:rbNewText = 'after-repl'
        $global:rbCorrupt = $true
        $global:rbStep = 0
        $global:rbBackup = ''
        $global:rbHost = @()
        $global:rbRepairOnUndo = $false
        $global:rbQueue = @('please edit', '/exit')
        $replFailPath = Join-Path $workspacePath $global:rbFileName
        Set-Content -LiteralPath $replFailPath -Value $global:rbOldText -Encoding UTF8 -NoNewline
        & "$PSScriptRoot\..\..\shellossus.ps1" -Workspace $workspacePath -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -Permission AutoEdit -Mode text -NoSession -ConfigPath $rbCfg
        $replFailText = $global:rbHost -join "`n"
        Assert-True ([string]$global:rbBackup) 'REPL fixture did not record a backup path.'
        Assert-True ($replFailText -like '*rollback did not succeed*' -and $replFailText -like '*Backup verification failed*' -and $replFailText -notlike '*turn rolled back*') "REPL claimed the turn rolled back: $replFailText"
        Assert-True ((Get-Content -LiteralPath $replFailPath -Raw -Encoding UTF8) -ceq 'after-repl') 'REPL failed rollback restored the file.'
        Assert-True (Test-Path -LiteralPath $global:rbBackup) 'REPL exit deleted the failed-rollback backup.'
        $replFailBackup = [string]$global:rbBackup

        $global:rbFileName = 'repl-undo-rollback.txt'
        $global:rbOldText = 'before-undo'
        $global:rbNewText = 'after-undo'
        $global:rbCorrupt = $true
        $global:rbStep = 0
        $global:rbBackup = ''
        $global:rbHost = @()
        $global:rbRepairOnUndo = $true
        $global:rbQueue = @('please edit', '/undo', '/exit')
        $replUndoPath = Join-Path $workspacePath $global:rbFileName
        Set-Content -LiteralPath $replUndoPath -Value $global:rbOldText -Encoding UTF8 -NoNewline
        & "$PSScriptRoot\..\..\shellossus.ps1" -Workspace $workspacePath -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -Permission AutoEdit -Mode text -NoSession -ConfigPath $rbCfg
        $replUndoText = $global:rbHost -join "`n"
        Assert-True ((Get-Content -LiteralPath $replUndoPath -Raw -Encoding UTF8) -ceq 'before-undo') "REPL /undo could not retry the kept frame: $replUndoText"
        Assert-True ([string]$global:rbBackup -and -not (Test-Path -LiteralPath $global:rbBackup)) 'Successful REPL /undo left the backup file in place.'
        Assert-True ($replUndoText -like '*Reverted last turn*') "REPL /undo did not restore the kept frame: $replUndoText"

        $global:rbFileName = 'repl-ok-rollback.txt'
        $global:rbOldText = 'before-repl-ok'
        $global:rbNewText = 'after-repl-ok'
        $global:rbCorrupt = $false
        $global:rbStep = 0
        $global:rbBackup = ''
        $global:rbHost = @()
        $global:rbRepairOnUndo = $false
        $global:rbQueue = @('please edit', '/undo', '/exit')
        $replOkPath = Join-Path $workspacePath $global:rbFileName
        Set-Content -LiteralPath $replOkPath -Value $global:rbOldText -Encoding UTF8 -NoNewline
        & "$PSScriptRoot\..\..\shellossus.ps1" -Workspace $workspacePath -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -Permission AutoEdit -Mode text -NoSession -ConfigPath $rbCfg
        $replOkText = $global:rbHost -join "`n"
        Assert-True ($replOkText -like '*Request failed; turn rolled back (use /retry to resend):*' -and $replOkText -like '*Nothing to undo*' -and $replOkText -notlike '*did not succeed*') "Successful REPL rollback kept a frame or changed the success text: $replOkText"
        Assert-True ((Get-Content -LiteralPath $replOkPath -Raw -Encoding UTF8) -ceq 'before-repl-ok') 'Successful REPL rollback did not restore the file.'
        Assert-True ([string]$global:rbBackup -and -not (Test-Path -LiteralPath $global:rbBackup)) 'Successful REPL rollback left the backup file in place.'

        $replSession = Join-Path $rbSessDir 'repl-save.jsonl'
        $seed = @{ messages = @(@{ role = 'system'; content = 'sys' }) }
        Save-AgentSession -SessionFile $replSession -State $seed -Workspace $workspacePath -Model 'test-model'
        $global:rbFileName = 'repl-save-rollback.txt'
        $global:rbOldText = 'original'
        $global:rbNewText = 'saved'
        $global:rbCorrupt = $false
        $global:rbStep = 0
        $global:rbBackup = ''
        $global:rbHost = @()
        $global:rbQueue = @('first edit', 'second edit', '/undo', '/exit')
        $editedFile = Join-Path $workspacePath $global:rbFileName
        Set-Content -LiteralPath $editedFile -Value $global:rbOldText -Encoding UTF8 -NoNewline
        $global:rbSessionSave = @{ fail = $false; lock = $replSession + '.lock'; edited_file = $editedFile; second_prompt = 'second edit' }
        & "$PSScriptRoot\..\..\shellossus.ps1" -Workspace $workspacePath -Session $replSession -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -Permission AutoEdit -Mode text -ConfigPath $rbCfg
        $replSaveText = $global:rbHost -join "`n"
        Assert-True ($replSaveText -like '*Request failed; turn rolled back*save is locked*' -and $replSaveText -like '*Reverted last turn*') "Expected a failed save followed by one successful undo: $replSaveText"
        Assert-True ((Get-Content -LiteralPath $editedFile -Raw -Encoding UTF8) -ceq 'original') 'The first undo after a failed save did not revert the last saved edit.'
        $savedMessages = @(Read-AgentSession -SessionFile $replSession)
        Assert-True ($savedMessages.Count -eq 1 -and $savedMessages[0].role -eq 'system') 'The transcript on disk did not reflect the undo.'
        $global:rbSessionSave = $null

        $global:rbFileName = 'prompt-fail-rollback.txt'
        $global:rbOldText = 'before-prompt'
        $global:rbNewText = 'after-prompt'
        $global:rbCorrupt = $true
        $global:rbStep = 0
        $global:rbBackup = ''
        $global:rbHost = @()
        $global:rbQueue = @()
        $promptFailPath = Join-Path $workspacePath $global:rbFileName
        Set-Content -LiteralPath $promptFailPath -Value $global:rbOldText -Encoding UTF8 -NoNewline
        $promptThrew = $false
        $promptErr = ''
        try {
            & "$PSScriptRoot\..\..\shellossus.ps1" -Workspace $workspacePath -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -Prompt 'edit the file' -Permission AutoEdit -Mode text -NoSession -ConfigPath $rbCfg
        }
        catch {
            $promptThrew = $true
            $promptErr = [string]$_.Exception.Message
        }
        $promptText = $global:rbHost -join "`n"
        Assert-True ($promptThrew -and $promptErr -like '*500*') "Single-shot -Prompt did not surface the request error: $promptErr"
        Assert-True ([string]$global:rbBackup) 'Single-shot fixture did not record a backup path.'
        Assert-True ($promptText -like '*rollback did not succeed*' -and $promptText -like '*Backup verification failed*' -and $promptText -notlike '*rolled back*') "Single-shot -Prompt claimed the turn rolled back: $promptText"
        Assert-True ((Get-Content -LiteralPath $promptFailPath -Raw -Encoding UTF8) -ceq 'after-prompt') 'Single-shot failed rollback restored the file.'
        Assert-True (Test-Path -LiteralPath $global:rbBackup) 'Single-shot exit deleted the failed-rollback backup.'
        $promptFailBackup = [string]$global:rbBackup

        $global:rbFileName = 'prompt-json-rollback.txt'
        $global:rbOldText = 'before-json'
        $global:rbNewText = 'after-json'
        $global:rbCorrupt = $true
        $global:rbStep = 0
        $global:rbBackup = ''
        $global:rbHost = @()
        $promptJsonPath = Join-Path $workspacePath $global:rbFileName
        Set-Content -LiteralPath $promptJsonPath -Value $global:rbOldText -Encoding UTF8 -NoNewline
        $jsonThrew = $false
        $jsonErr = ''
        try {
            & "$PSScriptRoot\..\..\shellossus.ps1" -Workspace $workspacePath -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -Prompt 'edit the file' -Permission AutoEdit -Mode json -NoSession -ConfigPath $rbCfg
        }
        catch {
            $jsonThrew = $true
            $jsonErr = [string]$_.Exception.Message
        }
        Assert-True ($jsonThrew -and $jsonErr -like '*500*' -and $jsonErr -notlike '*rolled back*') "JSON -Prompt did not surface the original request error: $jsonErr"
        Assert-True ([string]$global:rbBackup -and (Test-Path -LiteralPath $global:rbBackup)) 'JSON -Prompt exit deleted the failed-rollback backup.'
        Assert-True ((Get-Content -LiteralPath $promptJsonPath -Raw -Encoding UTF8) -ceq 'after-json') 'JSON -Prompt failed rollback restored the file.'
        $sawJsonEnd = $false
        foreach ($jsonLine in @($global:rbHost)) {
            $trim = [string]$jsonLine
            if (-not $trim.Trim()) { continue }
            Assert-True ($trim.Trim().StartsWith('{')) "JSON mode wrote plain text: $trim"
            Assert-True ($trim -notlike '*rolled back*' -and $trim -notlike '*did not succeed*') "JSON mode claimed a rollback result: $trim"
            $jsonEv = $trim | ConvertFrom-Json
            if ([string]$jsonEv.type -eq 'turn_end') {
                $sawJsonEnd = $true
                Assert-True ([string]$jsonEv.status -eq 'error' -and [string]$jsonEv.error -like '*500*' -and [string]$jsonEv.error -notlike '*rolled back*') "JSON turn_end claimed rollback: $trim"
                Assert-True ($jsonEv.rollback_error -like '*Backup verification failed*' -and $jsonEv.rollback_error.Contains($global:rbBackup)) 'JSON turn_end omitted the rollback failure and backup path.'
            }
        }
        Assert-True $sawJsonEnd 'JSON -Prompt did not emit turn_end.'
        if ($replFailBackup -and (Test-Path -LiteralPath $replFailBackup)) { Remove-Item -LiteralPath $replFailBackup -Force -ErrorAction SilentlyContinue }
        if ($promptFailBackup -and (Test-Path -LiteralPath $promptFailBackup)) { Remove-Item -LiteralPath $promptFailBackup -Force -ErrorAction SilentlyContinue }
        if ($global:rbBackup -and (Test-Path -LiteralPath $global:rbBackup)) { Remove-Item -LiteralPath $global:rbBackup -Force -ErrorAction SilentlyContinue }
    }
    finally {
        Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        Remove-Item Function:\Start-Sleep -ErrorAction SilentlyContinue
        Remove-Item Function:\global:Read-Host -ErrorAction SilentlyContinue
        $script:OutputMode = 'json'
        $script:AgentPermission = 'AutoEdit'
        $script:CurrentTurnWrites = @()
        Remove-Variable -Name rbHost, rbStep, rbBackup, rbCorrupt, rbFileName, rbOldText, rbNewText, rbQueue, rbRepairOnUndo, rbSessionSave -Scope Global -ErrorAction SilentlyContinue
    }

    # A copy failure after preflight must not apply history or the session tree, and must keep the backup.
    if (Get-Command chflags -ErrorAction SilentlyContinue) {
        $script:CurrentTurnWrites = @()
        $script:AgentPermission = 'AutoEdit'
        $script:OutputMode = 'json'
        $diskPath = Join-Path $workspacePath 'rollback-disk.txt'
        Set-Content -LiteralPath $diskPath -Value 'disk-before' -Encoding UTF8 -NoNewline
        $diskArgs = @{ path = 'rollback-disk.txt'; old_text = 'disk-before'; new_text = 'disk-after' } | ConvertTo-Json -Compress
        $diskEdit = Invoke-AgentTool -Root $workspacePath -Call @{ function = @{ name = 'edit_file'; arguments = $diskArgs } } | ConvertFrom-Json
        Assert-True ($diskEdit.status -eq 'written' -and @($script:CurrentTurnWrites).Count -eq 1) 'Disk-failure fixture edit did not record a backup.'
        $diskBackup = [string]$script:CurrentTurnWrites[0].backup
        $diskState = @{
            messages = @(
                @{ role = 'system'; content = 'sys-live' },
                @{ role = 'assistant'; content = 'live-after-edit' }
            )
            leaf_id = 'leaf-live'
            tree_entries = @(@{ id = 'leaf-live'; parent_id = $null; role = 'assistant'; content = 'live-after-edit' })
        }
        $diskSnap = @{
            messages = @(@{ role = 'system'; content = 'sys-snap' })
            leaf_id = 'leaf-snap'
            tree_entries = @(@{ id = 'leaf-snap'; parent_id = $null; role = 'system'; content = 'sys-snap' })
        }
        $diskLocked = $false
        try {
            & chflags uchg $diskPath
            if ($LASTEXITCODE -ne 0) { throw 'chflags uchg failed.' }
            $diskLocked = $true
            $diskThrew = $false
            $diskError = ''
            try {
                Restore-AgentTurnSnapshot -State $diskState -Snapshot $diskSnap -Writes @($script:CurrentTurnWrites)
            }
            catch {
                $diskThrew = $true
                $diskError = [string]$_.Exception.Message
            }
            Assert-True ($diskThrew -and $diskError -like '*Undo failed*') "Disk restore did not fail: $diskError"
            Assert-True (@($diskState.messages).Count -eq 2 -and [string]$diskState.messages[1].content -eq 'live-after-edit' -and [string]$diskState.leaf_id -eq 'leaf-live' -and [string]$diskState.tree_entries[0].id -eq 'leaf-live') 'Disk restore failure applied history or the session tree.'
            $diskBytes = Get-Content -LiteralPath $diskPath -Raw -Encoding UTF8
            Assert-True ($diskBytes -ceq 'disk-after' -and (Test-Path -LiteralPath $diskBackup)) "Disk restore failure removed the backup or rewrote the file: $diskBytes"
        }
        finally {
            if ($diskLocked) { & chflags nouchg $diskPath }
        }
    }
}
finally {
    . "$PSScriptRoot\..\helpers\ReliabilityCleanup.ps1"
}
