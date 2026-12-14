$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\TestHelpers.ps1"

$envData = New-TestEnvironment
$testRoot = $envData.TestRoot
$workspacePath = $envData.Workspace

try {
    Set-Content -LiteralPath (Join-Path $workspacePath 'hello.txt') -Value 'hello' -Encoding UTF8
    # Regression (Task 11): /resume with -NoSession loads the chosen session messages
    # but returns an empty session_file. Save-AgentSession already no-ops on an empty path.
    $resumeNoSessDir = Join-Path $testRoot 'resume-nosession'
    New-Item -ItemType Directory -Path $resumeNoSessDir -Force | Out-Null
    $resumeNoSessFile = Join-Path $resumeNoSessDir 'kept-session.jsonl'
    $resumeNoSessSource = @{
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'Resumed user text for NoSession' }
        )
    }
    Save-AgentSession -SessionFile $resumeNoSessFile -State $resumeNoSessSource -Workspace $workspacePath -Model 'resume-model' -SessionId 'sess-resume-nosession'
    $resumeNoSessState = @{
        messages = @(
            @{ role = 'system'; content = 'live-system' },
            @{ role = 'user'; content = 'live-user-not-resumed' }
        )
        model = 'live-model'
    }
    $resumeNoSessResult = Invoke-ReplSessionsCommand -State $resumeNoSessState -SessionDir $resumeNoSessDir -SessionFile '' -RootPath $workspacePath -Model 'live-model' -UndoStack @() -LastFailedQuestion 'stale' -ResumeArg 'kept-session.jsonl' -NoSession
    Assert-True ([string]$resumeNoSessResult.session_file -eq '') "Expected empty session_file after resume -NoSession, got '$($resumeNoSessResult.session_file)'."
    $resumeNoSessUsers = @($resumeNoSessResult.state.messages | Where-Object { $_.role -eq 'user' -and [string]$_.content -eq 'Resumed user text for NoSession' })
    Assert-True ($resumeNoSessUsers.Count -eq 1) 'Resumed messages did not contain the saved user text.'
    $resumeNoSessBytesBefore = Get-Content -LiteralPath $resumeNoSessFile -Raw
    $resumeNoSessStampBefore = (Get-Item -LiteralPath $resumeNoSessFile).LastWriteTimeUtc
    Save-AgentSession -SessionFile '' -State $resumeNoSessResult.state -Workspace $workspacePath -Model 'resume-model'
    $resumeNoSessBytesAfter = Get-Content -LiteralPath $resumeNoSessFile -Raw
    $resumeNoSessStampAfter = (Get-Item -LiteralPath $resumeNoSessFile).LastWriteTimeUtc
    Assert-True (($resumeNoSessStampBefore -eq $resumeNoSessStampAfter) -and ($resumeNoSessBytesBefore -eq $resumeNoSessBytesAfter)) "Save-AgentSession -SessionFile '' rewrote the resumed JSONL."

    # Regression (Task 12): /model persists the new model into the open session file.
    # An empty session file still returns the new model and writes nothing.
    $modelPersistDir = Join-Path $testRoot 'model-persist'
    New-Item -ItemType Directory -Path $modelPersistDir -Force | Out-Null
    $modelPersistFile = Join-Path $modelPersistDir 'open-session.jsonl'
    $modelPersistState = @{
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'Model persist user text' }
        )
        model = 'old-model'
        session_id = 'sess-model-persist'
    }
    Save-AgentSession -SessionFile $modelPersistFile -State $modelPersistState -Workspace $workspacePath -Model 'old-model' -SessionId 'sess-model-persist'
    $modelPersistMetaBefore = Get-AgentSessionMeta -SessionFile $modelPersistFile
    Assert-True ($modelPersistMetaBefore.model -eq 'old-model') "Fixture session meta model was not old-model, got '$($modelPersistMetaBefore.model)'."
    $modelPersistLive = @{}
    $null = Invoke-SessionResume -SessionFile $modelPersistFile -State $modelPersistLive -CurrentWorkspace $workspacePath
    $modelPersistResult = Invoke-ReplModelCommand -State $modelPersistLive -CurrentModel 'old-model' -SessionDir $modelPersistDir -NewModel 'new-model' -SessionFile $modelPersistFile -RootPath $workspacePath
    Assert-True ($modelPersistResult -eq 'new-model') "Expected Invoke-ReplModelCommand to return new-model, got '$modelPersistResult'."
    $modelPersistMetaAfter = Get-AgentSessionMeta -SessionFile $modelPersistFile
    Assert-True ($modelPersistMetaAfter.model -eq 'new-model') "Expected SHELLOSSUS session meta model new-model on disk, got '$($modelPersistMetaAfter.model)'."

    $modelEmptyFile = Join-Path $modelPersistDir 'untouched-session.jsonl'
    $modelEmptyState = @{
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'Untouched user text' }
        )
        model = 'old-model'
        session_id = 'sess-model-empty'
    }
    Save-AgentSession -SessionFile $modelEmptyFile -State $modelEmptyState -Workspace $workspacePath -Model 'old-model' -SessionId 'sess-model-empty'
    $modelEmptyBytesBefore = Get-Content -LiteralPath $modelEmptyFile -Raw
    $modelEmptyStampBefore = (Get-Item -LiteralPath $modelEmptyFile).LastWriteTimeUtc
    $modelEmptyNamesBefore = @((Get-ChildItem -LiteralPath $modelPersistDir -File | Sort-Object Name | ForEach-Object { $_.Name }) -join '|')
    $modelEmptyLive = @{
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'Untouched user text' }
        )
        model = 'old-model'
        session_id = 'sess-model-empty'
    }
    $modelEmptyResult = Invoke-ReplModelCommand -State $modelEmptyLive -CurrentModel 'old-model' -SessionDir $modelPersistDir -NewModel 'new-model' -SessionFile '' -RootPath $workspacePath
    Assert-True ($modelEmptyResult -eq 'new-model') "Expected empty session file to return new-model, got '$modelEmptyResult'."
    $modelEmptyBytesAfter = Get-Content -LiteralPath $modelEmptyFile -Raw
    $modelEmptyStampAfter = (Get-Item -LiteralPath $modelEmptyFile).LastWriteTimeUtc
    $modelEmptyNamesAfter = @((Get-ChildItem -LiteralPath $modelPersistDir -File | Sort-Object Name | ForEach-Object { $_.Name }) -join '|')
    $modelEmptyMeta = Get-AgentSessionMeta -SessionFile $modelEmptyFile
    Assert-True ($modelEmptyMeta.model -eq 'old-model') "Empty session file rewrote meta model to '$($modelEmptyMeta.model)'."
    Assert-True (($modelEmptyStampBefore -eq $modelEmptyStampAfter) -and ($modelEmptyBytesBefore -eq $modelEmptyBytesAfter) -and ($modelEmptyNamesBefore -eq $modelEmptyNamesAfter)) "Invoke-ReplModelCommand -SessionFile '' wrote session data."

    # Regression (Task 16): an exception restores the pre-turn messages and undo writes.
    # A cancelled tool inside a successful turn keeps the new messages; restore is catch-only.
    $script:crStep = 0
    $script:crSawFile = $false
    $script:crTargetFile = Join-Path $workspacePath 'continue-rollback.txt'
    $script:crCancelStep = 0
    $crCancelFile = Join-Path $workspacePath 'continue-cancelled.txt'
    $savedCrPerm = $script:AgentPermission
    $savedCrMode = $script:OutputMode
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
    }
    function Start-Sleep {
        param($Seconds, $Milliseconds)
    }
    try {
        $script:AgentPermission = 'AutoEdit'
        $script:OutputMode = 'text'
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $script:crStep++
            if ($script:crStep -eq 1) {
                $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                    content = ''
                    tool_calls = @(@{ id = 'cr-w1'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"continue-rollback.txt","content":"temp-data"}' } })
                } }) } | ConvertTo-Json -Depth 10 -Compress
                Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
                return
            }
            if (Test-Path -LiteralPath $script:crTargetFile) { $script:crSawFile = $true }
            throw 'HTTP 500 Internal Server Error'
        }
        $crState = @{
            messages = @(
                @{ role = 'system'; content = 'sys-keep' },
                @{ role = 'user'; content = 'user-keep' }
            )
        }
        $crResult = Invoke-ReplContinueCommand -State $crState -Endpoint 'https://example.invalid/v1/chat/completions' -Model 'test-model' -ApiKey 'fake' -RootPath $workspacePath -SessionFile '' -MaxSteps 4 -UndoStack @()
        Assert-True ($script:crSawFile) 'Continue failure did not write the file before the exception.'
        Assert-True (-not (Test-Path -LiteralPath $script:crTargetFile)) 'Exception did not undo the file written during the turn.'
        $crRoles = @($crState.messages | ForEach-Object { [string]$_.role })
        $crSys = [string]$crState.messages[0].content
        Assert-True ($crRoles.Count -eq 2 -and $crRoles[0] -eq 'system' -and $crRoles[1] -eq 'user' -and $crSys.StartsWith('sys-keep') -and $crSys.Contains('Permission mode: AutoEdit.') -and [string]$crState.messages[1].content -eq 'user-keep') 'Exception did not restore pre-turn messages.'
        Assert-True ([string]$crState.leaf_id -eq 'e0001' -and @($crState.tree_entries).Count -eq 1 -and [string]$crState.tree_entries[0].id -eq 'e0001') 'Exception did not restore pre-turn leaf_id and tree_entries.'
        Assert-True ($null -ne $crResult.undo_stack -and @($crResult.undo_stack).Count -eq 0) 'Failed continue pushed an undo-stack entry.'

        $script:AgentPermission = 'Ask'
        $script:OutputMode = 'json'
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $script:crCancelStep++
            if ($script:crCancelStep -eq 1) {
                $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                    content = ''
                    tool_calls = @(@{ id = 'cr-can-1'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"continue-cancelled.txt","content":"nope"}' } })
                } }) } | ConvertTo-Json -Depth 10 -Compress
            }
            else {
                $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Kept after cancel.' } }) } | ConvertTo-Json -Depth 10 -Compress
            }
            Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
        }
        $crCancelState = @{
            messages = @(
                @{ role = 'system'; content = 'sys-keep' },
                @{ role = 'user'; content = 'user-keep' }
            )
        }
        $crCancelResult = Invoke-ReplContinueCommand -State $crCancelState -Endpoint 'https://example.invalid/v1/chat/completions' -Model 'test-model' -ApiKey 'fake' -RootPath $workspacePath -SessionFile '' -MaxSteps 4 -UndoStack @()
        Assert-True (-not (Test-Path -LiteralPath $crCancelFile)) 'Cancelled write_file created a file.'
        Assert-True ([string]$crCancelState.messages[-1].content -eq 'Kept after cancel.') 'Successful turn with a cancelled tool did not keep the final assistant message.'
        $crCancelTool = @($crCancelState.messages | Where-Object { $_.role -eq 'tool' })
        $crCancelParsed = $crCancelTool[0].content | ConvertFrom-Json
        Assert-True ($crCancelTool.Count -eq 1 -and $crCancelParsed.status -eq 'cancelled') 'Successful turn did not keep the cancelled tool result.'
        $crCancelStack = @($crCancelResult.undo_stack)
        Assert-True ($crCancelStack.Count -eq 1 -and @($crCancelStack[0].messages).Count -eq 2 -and [string]$crCancelStack[0].leaf_id -eq 'e0001' -and [string]$crCancelState.leaf_id -ne 'e0001') 'Successful turn restored the pre-turn snapshot or dropped the undo entry.'
    }
    finally {
        $script:AgentPermission = $savedCrPerm
        $script:OutputMode = $savedCrMode
        $script:CurrentTurnWrites = @()
        Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        Remove-Item Function:\Start-Sleep -ErrorAction SilentlyContinue
        if ($script:crTargetFile -and (Test-Path -LiteralPath $script:crTargetFile)) { Remove-Item -LiteralPath $script:crTargetFile -Force -ErrorAction SilentlyContinue }
        if ($crCancelFile -and (Test-Path -LiteralPath $crCancelFile)) { Remove-Item -LiteralPath $crCancelFile -Force -ErrorAction SilentlyContinue }
    }

    # Regression (Task 5): invoking shellossus.ps1 in -Mode json with missing BaseUrl, missing Model, or missing API key
    # never hangs on Read-Host or emits plain-text Write-Host; it emits only valid JSONL on stdout.
    $emptyCfgPath = Join-Path $testRoot 'empty-json.cfg'
    $shellExe = (Get-AgentEnvironment -Root $workspacePath).shell_exe
    $scriptPath = Join-Path $PSScriptRoot '..\..\shellossus.ps1'
    $jsonCases = @(
        @{ label = 'missing BaseUrl'; extra = '' },
        @{ label = 'missing Model'; extra = "-BaseUrl 'https://example.invalid/v1'" },
        @{ label = 'missing API key'; extra = "-BaseUrl 'https://example.invalid/v1' -Model 'test-model'" }
    )
    $caseIdx = 0
    foreach ($jc in $jsonCases) {
        $caseIdx++
        $jsonOutFile = Join-Path $testRoot "json-missing-$caseIdx.out"
        $jsonErrFile = Join-Path $testRoot "json-missing-$caseIdx.err"
        $cmdText = "`$env:SHELLOSSUS_BASE_URL = ''; `$env:SHELLOSSUS_MODEL = ''; `$env:SHELLOSSUS_API_KEY = ''; & '$($scriptPath.Replace("'", "''"))' -Mode json -ConfigPath '$($emptyCfgPath.Replace("'", "''"))' -Workspace '$($workspacePath.Replace("'", "''"))' -Prompt 'hi' $($jc.extra)"
        $argList = Get-AgentCommandArguments -CommandText $cmdText
        $p = Start-Process -FilePath $shellExe -ArgumentList $argList -WorkingDirectory $workspacePath -RedirectStandardOutput $jsonOutFile -RedirectStandardError $jsonErrFile -NoNewWindow -PassThru
        $exited = $p.WaitForExit(10000)
        if (-not $exited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
        Assert-True $exited "shellossus -Mode json hung on Read-Host when $($jc.label)."
        $outLines = @(if (Test-Path -LiteralPath $jsonOutFile) { Get-Content -LiteralPath $jsonOutFile } else { @() })
        $sawTurnEndError = $false
        foreach ($ol in $outLines) {
            if ($ol.Trim()) {
                $ev = $ol | ConvertFrom-Json -ErrorAction Stop
                Assert-True ([bool]$ev.type) "Unexpected non-JSON stdout in -Mode json ($($jc.label)): $ol"
                if ($ev.type -eq 'turn_end' -and $ev.status -eq 'error' -and [bool]$ev.error) {
                    $sawTurnEndError = $true
                }
            }
        }
        Assert-True $sawTurnEndError "Expected turn_end error JSON event in -Mode json when $($jc.label)."
    }

    $script:jsonBannerLines = @()
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
        $script:jsonBannerLines += (($Object | ForEach-Object { [string]$_ }) -join ' ')
    }
    try {
        $script:OutputMode = 'json'
        Write-TuiStartupBanner -RootPath $workspacePath -ConfigDir '' -Model 'test-model'
        Assert-True ($script:jsonBannerLines.Count -eq 0) 'Write-TuiStartupBanner emitted output in JSON mode.'
    }
    finally {
        $script:OutputMode = 'text'
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
    }

    # Regression (Task 10): Invoke-ReplContextCommand and Select-ReplModelId pass -AllowFreeText to Invoke-TuiSelector.
    $savedCfg10 = $script:AgentConfigPath
    function Read-Host { return '96k 64k' }
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
    }
    try {
        $script:AgentConfigPath = ''
        $ctxDummyState = @{ messages = @() }
        Invoke-ReplContextCommand -State $ctxDummyState -CtxArg ''
        $stAfter10 = Get-ContextStats -State $ctxDummyState
        Assert-True ($stAfter10.context_window_tokens -eq 96000 -and $stAfter10.compact_threshold_tokens -eq 64000) 'Invoke-ReplContextCommand should accept direct free-text input in selector.'

        function Read-Host { return 'custom-direct-model-v2' }
        $pickedModel10 = Select-ReplModelId -CurrentModel 'old-model' -SessionDir (Join-Path $testRoot 'no-such-sess-dir') -NewModel ''
        Assert-True ($pickedModel10 -ceq 'custom-direct-model-v2') "Select-ReplModelId should accept direct free-text model ID in selector, got '$pickedModel10'."
    }
    finally {
        $script:AgentConfigPath = $savedCfg10
        Remove-Item Function:\Read-Host -ErrorAction SilentlyContinue
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        $null = Set-AgentContextLimits -WindowSpec '128k' -CompactSpec '75%'
    }
}
finally {
    Stop-AgentPersistentHttpWorker
    Remove-TestEnvironment -Env $envData
}
