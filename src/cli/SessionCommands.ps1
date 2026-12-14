# Undo, model switching, compaction, resume, continuation and operator commands.

function Test-UndoDropsLaterShellMessage {
    param($State, $UndoEntry)
    $kept = @{}
    if ($UndoEntry -and $UndoEntry.messages) {
        foreach ($s in @($UndoEntry.messages)) {
            if ($s -and $s.role -eq 'user' -and $s.content -is [string] -and $s.content.StartsWith('[Shell command')) {
                $kept[$s.content] = $true
            }
        }
    }
    if (-not $State -or -not $State.messages) { return $false }
    foreach ($m in @($State.messages)) {
        if (-not $m -or $m.role -ne 'user' -or $m.content -isnot [string]) { continue }
        if ($m.content.StartsWith('[Shell command') -and -not $kept.ContainsKey($m.content)) { return $true }
    }
    return $false
}

function Invoke-ReplUndoCommand {
    param($State, [string]$SessionFile = '', [string]$RootPath, [string]$Model = '', [AllowEmptyCollection()][array]$UndoStack = @(), [string]$Count = '1')
    if ($UndoStack.Count -eq 0) {
        Write-Host ($script:Gm.Grey1 + '  Nothing to undo.' + $script:Gm.Reset)
        return @{ state = $State; undo_stack = @() }
    }
    if ($Count -notmatch '^[1-9][0-9]?$' -or [int]$Count -gt $UndoStack.Count) {
        Write-Host "  Usage: /undo [1..$($UndoStack.Count)]"
        return @{ state = $State; undo_stack = @($UndoStack) }
    }
    $start = $UndoStack.Count - [int]$Count
    # Operator requests must match the latest write even for a single frame:
    # an intermediate value may have been restored manually.
    $lastUndo = @{} + $UndoStack[$start]
    $lastUndo.require_latest = $true
    if ([int]$Count -gt 1) {
        # The earliest snapshot owns the conversation. Share write records with
        # their frames so partial I/O failures remain recoverable on retry.
        $lastUndo.writes = @(for ($i = $start; $i -lt $UndoStack.Count; $i++) {
            foreach ($write in $UndoStack[$i].writes) { $write }
        })
    }
    $dropsLaterShell = Test-UndoDropsLaterShellMessage -State $State -UndoEntry $lastUndo
    try {
        Invoke-AgentUndo -State $State -UndoEntry $lastUndo
        Restore-AgentTurnPermission -Frame $lastUndo -State $State
        if ($start -eq 0) { $UndoStack = @() }
        else { $UndoStack = @($UndoStack[0..($start - 1)]) }
        if ($dropsLaterShell) {
            Write-Host ($script:Gm.Yellow + '  Warning: a later shell message is dropped from the transcript. The shell effect is not undone.' + $script:Gm.Reset)
        }
        $label = if ([int]$Count -eq 1) { 'last turn' } else { "$Count turns" }
        Write-Host ($script:Gm.Green + "  Reverted $label and restored tracked changes." + $script:Gm.Reset)
        Save-AgentSession -SessionFile $SessionFile -State $State -Workspace $RootPath -Model $Model
    }
    catch {
        Write-Host ($script:Gm.Red + '  ' + (Format-TuiText $_.Exception.Message) + $script:Gm.Reset)
    }
    return @{ state = $State; undo_stack = @($UndoStack) }
}

function Invoke-ReplModelCommand {
    param($State, [string]$CurrentModel, [string]$SessionDir, [string]$NewModel = '', [string]$SessionFile = '', [string]$RootPath)
    $reqModel = if ($NewModel) { $NewModel.Trim() } else { '' }
    $selectedModel = Select-ReplModelId -CurrentModel $CurrentModel -SessionDir $SessionDir -NewModel $reqModel
    if ($selectedModel) {
        try {
            Save-AgentSession -SessionFile $SessionFile -State $State -Workspace $RootPath -Model $selectedModel
        }
        catch {
            Write-Host ($script:Gm.Red + '  ' + (Format-TuiText $_.Exception.Message) + $script:Gm.Reset)
            return $CurrentModel
        }
        $CurrentModel = $selectedModel
        $State.model = $CurrentModel
        $script:ActiveModelId = $CurrentModel
        if ($script:AgentConfigPath) {
            $null = Update-AgentConfigOptionalKey -Path $script:AgentConfigPath -Key 'SHELLOSSUS_MODEL' -Value $CurrentModel
        }
        Write-Host ($script:Gm.Green + "  Model switched to: $(Format-TuiText $CurrentModel)" + $script:Gm.Reset)
    }
    return $CurrentModel
}

function Invoke-ReplCompactCommand {
    param($State, [string]$Endpoint, [string]$Model, [string]$ApiKey, [string]$SessionFile = '', [string]$RootPath, [string]$Focus = '')
    $trimmedFocus = if ($Focus) { $Focus.Trim() } else { '' }
    try {
        $snapshot = New-AgentTurnSnapshot -State $State
        if (Invoke-AgentCompact -State $State -Endpoint $Endpoint -ModelId $Model -ApiKey $ApiKey -Focus $trimmedFocus) {
            try {
                Save-AgentSession -SessionFile $SessionFile -State $State -Workspace $RootPath -Model $Model
            }
            catch {
                Restore-AgentTurnSnapshot -State $State -Snapshot $snapshot
                throw
            }
            $st = Get-ContextStats -State $State
            Write-Host ($script:Gm.Green + "  Context compacted (~$($st.est_tokens) tokens remaining)." + $script:Gm.Reset)
        }
        else {
            Write-Host ($script:Gm.Grey1 + '  Not enough history to compact yet.' + $script:Gm.Reset)
        }
    }
    catch {
        Write-Host ($script:Gm.Red + '  Compaction failed: ' + (Format-TuiText (Format-AgentError -ErrorRecord $_)) + $script:Gm.Reset)
    }
}

function Invoke-ReplSessionsCommand {
    param($State, [string]$SessionDir, [string]$SessionFile = '', [string]$RootPath, [string]$Model = '', [AllowEmptyCollection()][array]$UndoStack = @(), [string]$LastFailedQuestion = '', [string]$ResumeArg = '', [switch]$NoSession)
    $arg = if ($ResumeArg) { $ResumeArg.Trim() } else { '' }
    if (-not (Test-Path -LiteralPath $SessionDir)) {
        Write-Host ($script:Gm.Grey1 + '  No saved sessions found.' + $script:Gm.Reset)
        return @{ state = $State; session_file = $SessionFile; model = $Model; undo_stack = @($UndoStack); last_failed_question = $LastFailedQuestion }
    }
    $wsNorm = $RootPath.TrimEnd('\').TrimEnd('/')
    $list = @(Get-ChildItem -LiteralPath $SessionDir -Filter '*.jsonl' -File | Sort-Object LastWriteTime -Descending | Where-Object {
        $m = Get-AgentSessionMeta -SessionFile $_.FullName
        (-not $m) -or (-not $m.workspace) -or ($m.workspace.TrimEnd('\').TrimEnd('/') -ieq $wsNorm)
    } | Select-Object -First 15)
    if ($list.Count -eq 0) {
        Write-Host ($script:Gm.Grey1 + '  No saved sessions for this workspace.' + $script:Gm.Reset)
        return @{ state = $State; session_file = $SessionFile; model = $Model; undo_stack = @($UndoStack); last_failed_question = $LastFailedQuestion }
    }
    $chosen = $null
    if (-not $arg) {
        $sItems = @()
        for ($i = 0; $i -lt $list.Count; $i++) {
            $meta = Get-AgentSessionMeta -SessionFile $list[$i].FullName
            $mdlInfo = if ($meta -and $meta.model) { "model: $($meta.model)" } else { '' }
            $sName = if ($meta -and $meta.session_name) { [string]$meta.session_name } elseif ($meta -and $meta.name) { [string]$meta.name } else { '' }
            $nmTag = if ($sName) { "[$sName] " } else { '' }
            $desc = ("{0}{1} ({2})" -f $nmTag, $list[$i].LastWriteTime.ToString('yyyy-MM-dd HH:mm'), $mdlInfo)
            $sItems += @{
                label       = $list[$i].Name
                value       = $list[$i].FullName
                description = $desc
                active      = ($SessionFile -and ($list[$i].FullName -ieq $SessionFile))
            }
        }
        $pickedSess = Invoke-TuiSelector -Title 'Saved Workspace Sessions' -Items $sItems -PromptText 'Select session number to resume (Enter cancels)'
        if ($pickedSess) { $chosen = [string]$pickedSess }
    }
    elseif ($arg -match '^\d+$') {
        $idx = [int]$arg - 1
        if ($idx -ge 0 -and $idx -lt $list.Count) { $chosen = $list[$idx].FullName }
    }
    else {
        $cand = Join-Path $SessionDir (Split-Path $arg -Leaf)
        if (Test-Path -LiteralPath $cand) { $chosen = $cand }
        elseif (-not ($arg -match '\.jsonl$')) {
            $candJsonl = Join-Path $SessionDir ((Split-Path $arg -Leaf) + '.jsonl')
            if (Test-Path -LiteralPath $candJsonl) { $chosen = $candJsonl }
        }
    }
    if ($chosen) {
        try {
            Invoke-SessionResume -SessionFile $chosen -State $State -CurrentWorkspace $RootPath | Out-Null
            $SessionFile = if ($NoSession) { '' } else { $chosen }
            if ($NoSession) { $script:ActiveSessionFile = '' }
            $State.journal_marks = @()
            Clear-AgentUndoBackups -UndoEntries $UndoStack
            $UndoStack = @()
            $LastFailedQuestion = ''
            if ($State.model) { $Model = $State.model }
            Clear-WorkspaceWalkCache
            Reset-AgentSessionApprovals -State $State
            Write-Host ($script:Gm.Green + "  Resumed session: $(Format-TuiText $chosen) ($($State.messages.Count) messages, model=$(Format-TuiText $Model), permission=$($script:AgentPermission))" + $script:Gm.Reset)
        }
        catch {
            Write-Host ($script:Gm.Red + '  ' + (Format-TuiText $_.Exception.Message) + $script:Gm.Reset)
        }
    }
    elseif ($arg) {
        Write-Host ($script:Gm.Red + "  Session not found: $(Format-TuiText $arg)" + $script:Gm.Reset)
    }
    return @{ state = $State; session_file = $SessionFile; model = $Model; undo_stack = @($UndoStack); last_failed_question = $LastFailedQuestion }
}

function Invoke-ReplContinueCommand {
    param($State, [string]$Endpoint, [string]$Model, [string]$ApiKey, [string]$RootPath, [string]$SessionFile = '', [int]$MaxSteps = 50, [AllowEmptyCollection()][array]$UndoStack = @(), [string]$LastFailedQuestion = '', [string]$ContinueArg = '', $UndoBox = $null)
    $contSteps = $MaxSteps
    if ($ContinueArg -and $ContinueArg.Trim()) {
        $rawSteps = $ContinueArg.Trim()
        if ($rawSteps -notmatch '^\d+$') {
            Write-Host ($script:Gm.Red + '  Usage: /continue [steps]' + $script:Gm.Reset)
            return @{ state = $State; undo_stack = @($UndoStack); last_failed_question = $LastFailedQuestion }
        }
        $contSteps = [int]$rawSteps
        if ($contSteps -lt 1 -or $contSteps -gt 500) {
            Write-Host ($script:Gm.Red + '  Steps must be between 1 and 500.' + $script:Gm.Reset)
            return @{ state = $State; undo_stack = @($UndoStack); last_failed_question = $LastFailedQuestion }
        }
    }
    $nonSys = @($State.messages | Where-Object { $_.role -ne 'system' })
    if ($nonSys.Count -eq 0) {
        Write-Host ($script:Gm.Grey1 + '  Nothing to continue.' + $script:Gm.Reset)
        return @{ state = $State; undo_stack = @($UndoStack); last_failed_question = $LastFailedQuestion }
    }
    $tx = Start-AgentTurnTransaction -State $State -UndoBox $UndoBox -UndoStack $UndoStack
    try {
        Write-Host ($script:Gm.Aqua + "  [continue] Continuing agent turn (up to $contSteps steps)..." + $script:Gm.Reset)
        Invoke-AgentContinue -State $State -Endpoint $Endpoint -ModelId $Model -ApiKey $ApiKey -Root $RootPath -Steps $contSteps | Out-Null
        Save-AgentSession -SessionFile $SessionFile -State $State -Workspace $RootPath -Model $Model
        Complete-AgentTurnTransaction -Transaction $tx
        $UndoStack = @($tx.undo_box.undo_stack)
        return @{ state = $State; undo_stack = @($UndoStack); last_failed_question = '' }
    }
    catch {
        $requestErr = Format-AgentError -ErrorRecord $_
        $rollback = Undo-AgentTurnTransaction -Transaction $tx -State $State -Reason 'turn_failed'
        $UndoStack = @($tx.undo_box.undo_stack)
        if ($rollback.succeeded) {
            Write-Host ($script:Gm.Red + 'Continue failed; turn rolled back: ' + (Format-TuiText $requestErr) + $script:Gm.Reset)
        }
        else {
            $rbMsg = 'Continue failed; rollback did not succeed: ' + (Format-TuiText $rollback.error)
            if ($rollback.recovery_manifest) {
                $rbMsg += ' Recovery manifest: ' + (Format-TuiText $rollback.recovery_manifest)
            }
            Write-Host ($script:Gm.Red + $rbMsg + $script:Gm.Reset)
        }
        return @{ state = $State; undo_stack = @($UndoStack); last_failed_question = $LastFailedQuestion }
    }
    finally {
        if ($tx.state -eq 'active') {
            $null = Undo-AgentTurnTransaction -Transaction $tx -State $State -Reason 'pipeline_stopped'
            $UndoStack = @($tx.undo_box.undo_stack)
        }
    }
}

function Invoke-ReplBangCommand {
    param($State, [string]$InputText, [string]$RootPath, [string]$SessionFile = '', [string]$Model = '')
    $localOnly = $InputText.StartsWith('!!')
    $cmdStr = if ($localOnly) { $InputText.Substring(2).Trim() } else { $InputText.Substring(1).Trim() }
    if (-not $cmdStr) { return }
    Clear-WorkspaceWalkCache
    try {
        $res = Invoke-ShellCommand -Root $RootPath -Command $cmdStr
        Clear-WorkspaceWalkCache
        if ($res.output) { Write-Host ($script:Gm.Fg + (Format-TuiText -Text $res.output -Multiline) + $script:Gm.Reset) }
        Write-Host ($script:Gm.Grey1 + "  [exit $($res.exit_code)]" + $script:Gm.Reset)
        if (-not $localOnly) {
            $snapshot = New-AgentTurnSnapshot -State $State
            try {
                $State.messages += @{ role = 'user'; content = ("[Shell command $cmdStr exit=$($res.exit_code)]`n" + $res.output) }
                Save-AgentSession -SessionFile $SessionFile -State $State -Workspace $RootPath -Model $Model
            }
            catch {
                Restore-AgentTurnSnapshot -State $State -Snapshot $snapshot
                throw
            }
            Write-Host ($script:Gm.Aqua + '  (Output added to conversation context)' + $script:Gm.Reset)
        }
    }
    catch {
        Write-Host ($script:Gm.Red + '  Command error: ' + (Format-TuiText $_.Exception.Message) + $script:Gm.Reset)
    }
}
