# Session creation, branching, import, export, clipboard, reload and save.

function Export-AgentSessionOutput {
    param(
        [Parameter(Mandatory = $true)]$State,
        [Parameter(Mandatory = $true)][string]$ExportPath,
        [Parameter(Mandatory = $true)][string]$RootPath,
        [string]$Model = '',
        [string]$Indent = ''
    )
    if ($ExportPath -match '\.jsonl$') {
        Save-AgentSession -SessionFile $ExportPath -State $State -Workspace $RootPath -Model $Model -AsExport
        Write-Host ($script:Gm.Green + "${Indent}Exported session JSONL: $(Format-TuiText $ExportPath)" + $script:Gm.Reset)
        return $ExportPath
    }
    $outHtml = if ($ExportPath -match '\.html?$') { $ExportPath } else { $ExportPath + '.html' }
    $exported = Export-AgentSessionHtml -State $State -OutputPath $outHtml
    Write-Host ($script:Gm.Green + "${Indent}Exported session HTML: $(Format-TuiText $exported)" + $script:Gm.Reset)
    return $exported
}

function Reset-AgentSessionApprovals {
    param($State)
    $script:AutoApproveWeb = $false
    $script:AutoApproveCommands = $false
    if ($script:StartupPermissionSpecified) {
        $startupPerm = [string]$script:StartupAgentPermission
        if ($startupPerm -in @('ReadOnly', 'Ask', 'AutoEdit', 'Auto')) {
            $script:AgentPermission = $startupPerm
        }
        else {
            $script:AgentPermission = 'Ask'
        }
    }
    else {
        $script:AgentPermission = 'Ask'
    }
    if ($State) {
        Sync-AgentCapabilities -State $State | Out-Null
    }
}

function Invoke-ReplNewSessionCommand {
    param($State, [string]$RootPath, [string]$ConfigDir = '', [string]$Model = '', [string]$SessionDir = '', [switch]$NoSession, [AllowEmptyCollection()][array]$UndoStack = @())
    $newId = 'sess-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + (Get-Random -Minimum 100000 -Maximum 999999)
    $fullSystemPrompt = Build-SystemPrompt -Root $RootPath -ConfigDir $ConfigDir
    $system = @{ role = 'system'; content = $fullSystemPrompt }
    $State.session_id = $newId
    $State.session_name = ''
    $State.parent_session = ''
    $State.workspace = $RootPath
    $State.model = $Model
    $State.messages = @($system)
    $State.tree_entries = @()
    $State.leaf_id = $null
    $State.session_revision_path = $null
    $State.session_revision_hash = $null
    $State.todos = @()
    $State.usage_input_tokens = 0
    $State.usage_output_tokens = 0
    $State.last_prompt_tokens = 0
    $State.last_prompt_chars = 0
    $State.scoped_instr_cache = @{}
    $State.step_limit_reached = $false
    $State.loop_detected = $false
    $State.repeated_tool = $null
    $State.last_diagnostics = $null
    $State.diagnostics_log = @()
    $State.last_failed_question = ''
    $script:ActiveSessionTodos = @()
    Reset-AgentSessionApprovals -State $State
    Clear-WorkspaceWalkCache
    $State.journal_marks = @()
    Clear-AgentUndoBackups -UndoEntries $UndoStack
    $sessionFile = if ($NoSession) { '' } else { Join-Path $SessionDir ($newId + '.jsonl') }
    $script:ActiveSessionId = $newId
    $script:ActiveSessionFile = $sessionFile
    Write-Host ($script:Gm.Grey1 + '  Started a new conversation session.' + $script:Gm.Reset)
    return @{ state = $State; system = $system; full_system_prompt = $fullSystemPrompt; session_file = $sessionFile; undo_stack = @() }
}

function Invoke-ReplTodoCommand {
    param($State, [string]$TodoArg = '')
    $sub = if ($TodoArg) { $TodoArg.Trim().ToLower() } else { '' }
    if ($sub -eq 'clear') {
        $script:ActiveSessionTodos = @()
        if ($State) { $State.todos = @() }
        Write-Host ($script:Gm.Grey1 + '  Cleared active todo list.' + $script:Gm.Reset)
        return
    }
    $currTodos = @(if ($script:ActiveSessionTodos -and @($script:ActiveSessionTodos).Count -gt 0) { @($script:ActiveSessionTodos) } elseif ($State -and $State.todos -and @($State.todos).Count -gt 0) { @($State.todos) })
    if ($currTodos.Count -gt 0) {
        Write-TodoCard -Todos $currTodos
    }
    else {
        Write-Host ($script:Gm.Grey1 + '  No active tasks in todo list.' + $script:Gm.Reset)
    }
}

function Invoke-ReplNameCommand {
    param($State, [string]$SessionFile = '', [string]$RootPath, [string]$Model = '', [string]$NameArg = '')
    $trimmedName = if ($NameArg) { $NameArg.Trim() } else { '' }
    if ($trimmedName) {
        $previousName = $State.session_name
        $State.session_name = $trimmedName
        try {
            Save-AgentSession -SessionFile $SessionFile -State $State -Workspace $RootPath -Model $Model
        }
        catch {
            $State.session_name = $previousName
            Write-Host ($script:Gm.Red + '  ' + (Format-TuiText $_.Exception.Message) + $script:Gm.Reset)
            return
        }
        Write-Host ($script:Gm.Green + "  Session name set to: $(Format-TuiText $State.session_name)" + $script:Gm.Reset)
    }
    else {
        $nm = if ($State.session_name) { $State.session_name } else { '(unnamed)' }
        Write-Host ($script:Gm.Aqua + "  Session name: $(Format-TuiText $nm) (use /name <text> to set)" + $script:Gm.Reset)
    }
}

function Invoke-ReplTreeCommand {
    param($State, [string]$SessionFile = '', [string]$RootPath, [string]$Model = '', [AllowEmptyCollection()][array]$UndoStack = @(), [string]$TargetEntryId = '')
    $targetId = if ($TargetEntryId) { $TargetEntryId.Trim() } else { '' }
    if ($targetId) {
        try {
            Switch-SessionBranch -State $State -TargetId $targetId | Out-Null
            Clear-WorkspaceWalkCache
            $State.journal_marks = @()
            Clear-AgentUndoBackups -UndoEntries $UndoStack
            $UndoStack = @()
            Save-AgentSession -SessionFile $SessionFile -State $State -Workspace $RootPath -Model $Model
            Write-Host ($script:Gm.Green + "  Switched active branch to entry $(Format-TuiText $targetId) ($($State.messages.Count) messages in active path)." + $script:Gm.Reset)
        }
        catch {
            Write-Host ($script:Gm.Red + '  ' + (Format-TuiText $_.Exception.Message) + $script:Gm.Reset)
        }
    }
    else {
        foreach ($tLn in @(Format-TuiTreeCard -State $State)) {
            Write-Host $tLn
        }
    }
    return @{ state = $State; undo_stack = @($UndoStack) }
}

function Invoke-ReplForkCommand {
    param($State, [string]$SessionDir, [string]$SessionFile = '', [switch]$NoSession, [AllowEmptyCollection()][array]$UndoStack = @(), [string]$ForkEntryId = '')
    $entryId = if ($ForkEntryId) { $ForkEntryId.Trim() } else { '' }
    try {
        $forkRes = Invoke-SessionFork -State $State -SessionDir $SessionDir -EntryId $entryId -NoSession:$NoSession
        $State = $forkRes.state
        $SessionFile = if ($NoSession) { '' } else { $forkRes.session_file }
        $State.journal_marks = @()
        Clear-AgentUndoBackups -UndoEntries $UndoStack
        $UndoStack = @()
        Clear-WorkspaceWalkCache
        Reset-AgentSessionApprovals -State $State
        Write-Host ($script:Gm.Green + "  Forked session to: $(Format-TuiText $forkRes.session_file) (id=$(Format-TuiText $forkRes.session_id))" + $script:Gm.Reset)
    }
    catch {
        Write-Host ($script:Gm.Red + '  Fork failed: ' + (Format-TuiText $_.Exception.Message) + $script:Gm.Reset)
    }
    return @{ state = $State; session_file = $SessionFile; undo_stack = @($UndoStack) }
}

function Invoke-ReplExportCommand {
    param($State, [string]$RootPath, [string]$Model = '', [string]$ExportArg = '')
    $expArg = if ($ExportArg) { $ExportArg.Trim() } else { '' }
    try {
        if (-not $expArg) {
            $baseName = if ($State.session_id) { [string]$State.session_id } else { 'session-export' }
            $expArg = Join-Path $RootPath ($baseName + '.html')
        }
        elseif ($expArg -notmatch '^([a-zA-Z]:[\\/]|[\\/])') {
            $expArg = Join-Path $RootPath $expArg
        }
        $null = Export-AgentSessionOutput -State $State -ExportPath $expArg -RootPath $RootPath -Model $Model -Indent '  '
    }
    catch {
        Write-Host ($script:Gm.Red + '  Export failed: ' + (Format-TuiText $_.Exception.Message) + $script:Gm.Reset)
    }
}

function Invoke-ReplImportCommand {
    param($State, [string]$RootPath, [string]$SessionFile = '', [string]$Model = '', [switch]$NoSession, [AllowEmptyCollection()][array]$UndoStack = @(), [string]$LastFailedQuestion = '', [string]$ImportArg = '')
    $impArg = if ($ImportArg) { $ImportArg.Trim() } else { '' }
    if (-not $impArg) {
        Write-Host ($script:Gm.Red + '  Usage: /import <path-to-session.jsonl>' + $script:Gm.Reset)
        return @{ state = $State; session_file = $SessionFile; model = $Model; undo_stack = @($UndoStack); last_failed_question = $LastFailedQuestion }
    }
    $impPath = if (Test-Path -LiteralPath $impArg) { $impArg } else { Join-Path $RootPath $impArg }
    if (-not (Test-Path -LiteralPath $impPath)) {
        Write-Host ($script:Gm.Red + "  File not found: $(Format-TuiText $impArg)" + $script:Gm.Reset)
        return @{ state = $State; session_file = $SessionFile; model = $Model; undo_stack = @($UndoStack); last_failed_question = $LastFailedQuestion }
    }
    try {
        Invoke-SessionResume -SessionFile $impPath -State $State -CurrentWorkspace $RootPath | Out-Null
        $SessionFile = if ($NoSession) { '' } else { $impPath }
        if ($NoSession) { $script:ActiveSessionFile = '' }
        $State.journal_marks = @()
        Clear-AgentUndoBackups -UndoEntries $UndoStack
        $UndoStack = @()
        $LastFailedQuestion = ''
        if ($State.model) { $Model = $State.model }
        Clear-WorkspaceWalkCache
        Reset-AgentSessionApprovals -State $State
        Write-Host ($script:Gm.Green + "  Imported session: $(Format-TuiText $impPath) ($($State.messages.Count) messages)" + $script:Gm.Reset)
    }
    catch {
        Write-Host ($script:Gm.Red + '  Import failed: ' + (Format-TuiText $_.Exception.Message) + $script:Gm.Reset)
    }
    return @{ state = $State; session_file = $SessionFile; model = $Model; undo_stack = @($UndoStack); last_failed_question = $LastFailedQuestion }
}

function Invoke-ReplCopyCommand {
    param($State)
    $lastAssistant = $null
    for ($i = $State.messages.Count - 1; $i -ge 0; $i--) {
        if ($State.messages[$i].role -eq 'assistant' -and $State.messages[$i].content) {
            $lastAssistant = [string]$State.messages[$i].content
            break
        }
    }
    if (-not $lastAssistant) {
        Write-Host ($script:Gm.Grey1 + '  No assistant message to copy.' + $script:Gm.Reset)
        return
    }
    try {
        Set-Clipboard -Value $lastAssistant -ErrorAction Stop
        Write-Host ($script:Gm.Green + "  Copied last assistant response ($($lastAssistant.Length) chars) to clipboard." + $script:Gm.Reset)
    }
    catch {
        Write-Host ($script:Gm.Red + '  Clipboard copy failed: ' + (Format-TuiText $_.Exception.Message) + $script:Gm.Reset)
    }
}

function Invoke-ReplReloadCommand {
    param($State, $SystemMessage, [string]$RootPath, [string]$ConfigDir = '')
    Clear-WorkspaceWalkCache
    $State.scoped_instr_cache = @{}
    $fullSystemPrompt = Build-SystemPrompt -Root $RootPath -ConfigDir $ConfigDir
    $SystemMessage.content = $fullSystemPrompt
    if ($State.messages.Count -gt 0 -and $State.messages[0].role -eq 'system') {
        $State.messages[0].content = $fullSystemPrompt
    }
    Sync-AgentCapabilities -State $State | Out-Null
    Write-Host ($script:Gm.Green + '  Reloaded context files (AGENTS.md, SOUL.md, MEMORY.md, SYSTEM.md), skills, and templates.' + $script:Gm.Reset)
    return @{ state = $State; system = $SystemMessage; full_system_prompt = $fullSystemPrompt }
}

function Invoke-ReplSaveCommand {
    param($State, [string]$SessionDir, [string]$SessionFile = '', [string]$RootPath, [string]$Model = '', [string]$SaveArg = '')
    $target = $SessionFile
    if ($SaveArg -and $SaveArg.Trim()) {
        $nameArg = $SaveArg.Trim()
        if ($nameArg -notmatch '\.jsonl$') { $nameArg += '.jsonl' }
        $target = Join-Path $SessionDir (Split-Path $nameArg -Leaf)
    }
    if (-not $target -or -not $target.Trim()) {
        Write-Host ($script:Gm.Yellow + '  Session not saved. Provide a name, or sessions are disabled (-NoSession).' + $script:Gm.Reset)
        return @{ session_file = '' }
    }
    try {
        Save-AgentSession -SessionFile $target -State $State -Workspace $RootPath -Model $Model
        Write-Host ($script:Gm.Green + "  Saved session: $(Format-TuiText $target)" + $script:Gm.Reset)
        return @{ session_file = $target }
    }
    catch {
        Write-Host ($script:Gm.Red + '  ' + (Format-TuiText $_.Exception.Message) + $script:Gm.Reset)
        return @{ session_file = $SessionFile }
    }
}
