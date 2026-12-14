# Snapshots, undo frames, transaction lifecycle and recovery.

function New-AgentTurnSnapshot {
    param($State)
    $execCtx = Get-AgentExecutionContext
    $leafId = if ($State.leaf_id) { [string]$State.leaf_id } else { '' }
    $messages = @(Copy-SessionHashtableArray -Items $State.messages)
    $treeEntries = @(Copy-SessionHashtableArray -Items $State.tree_entries)
    return @{
        journal_marks = @($State.journal_marks)
        messages = $messages
        leaf_id = $leafId
        tree_entries = $treeEntries
        todos = @(Copy-SessionHashtableArray -Items $State.todos)
        active_session_todos = @($execCtx.session.todos)
        agent_permission = $execCtx.agent_permission
        permission_revision = $execCtx.permission_revision
        auto_approve_commands = $execCtx.auto_approve_commands
        auto_approve_web = $execCtx.auto_approve_web
    }
}

function Test-AgentTurnFrameHasPermission {
    param($Frame)
    if ($null -eq $Frame) { return $false }
    foreach ($name in @(Get-ObjectPropertyNames -InputObject $Frame)) {
        if ($name -eq 'agent_permission') { return $true }
    }
    return $false
}

function Restore-AgentTurnPermission {
    param($Frame, $State)
    if (-not (Test-AgentTurnFrameHasPermission -Frame $Frame)) { return }
    if ([long]$Frame.permission_revision -eq $script:PermissionRevision) {
        $script:AgentPermission = [string]$Frame.agent_permission
        $script:AutoApproveCommands = [bool]$Frame.auto_approve_commands
        $script:AutoApproveWeb = [bool]$Frame.auto_approve_web
    }
    if ($State) {
        Sync-AgentCapabilities -State $State | Out-Null
    }
}

function New-AgentUndoFrame {
    param($Snapshot, [AllowEmptyCollection()][array]$Writes = @())
    $frame = @{
        journal_marks = @($Snapshot.journal_marks)
        messages = @($Snapshot.messages)
        leaf_id = [string]$Snapshot.leaf_id
        tree_entries = @($Snapshot.tree_entries)
        writes = @($Writes)
    }
    if ($null -ne $Snapshot.todos) { $frame.todos = @($Snapshot.todos) }
    if ($null -ne $Snapshot.active_session_todos) { $frame.active_session_todos = @($Snapshot.active_session_todos) }
    if (Test-AgentTurnFrameHasPermission -Frame $Snapshot) {
        $frame.agent_permission = [string]$Snapshot.agent_permission
        $frame.permission_revision = [long]$Snapshot.permission_revision
        $frame.auto_approve_commands = [bool]$Snapshot.auto_approve_commands
        $frame.auto_approve_web = [bool]$Snapshot.auto_approve_web
    }
    return $frame
}

function Add-AgentUndoFrame {
    param([array]$UndoStack, $Frame)
    $stack = @($UndoStack) + @($Frame)
    $excess = $stack.Count - $script:AgentMaxUndoFrames
    if ($excess -gt 0) {
        Clear-AgentUndoBackups -UndoEntries @($stack | Select-Object -First $excess)
        $stack | Select-Object -Skip $excess
    }
    else {
        $stack
    }
}

function Restore-AgentTurnSnapshot {
    param($State, $Snapshot, [AllowEmptyCollection()][array]$Writes = @())
    Invoke-AgentUndo -State $State -UndoEntry (New-AgentUndoFrame -Snapshot $Snapshot -Writes @($Writes))
    Restore-AgentTurnPermission -Frame $Snapshot -State $State
}

function Invoke-AgentTurnRollback {
    param($State, $Snapshot, [AllowEmptyCollection()][array]$Writes = @(), [AllowEmptyCollection()][array]$UndoStack = @(), [string]$Reason = 'turn_failed')
    Protect-AgentTurnBackups -Writes $Writes
    try {
        Restore-AgentTurnSnapshot -State $State -Snapshot $Snapshot -Writes $Writes
        return @{
            succeeded = $true
            undo_stack = @($UndoStack)
            error = ''
            recovery_manifest = ''
        }
    }
    catch {
        Protect-AgentTurnBackups -Writes $Writes
        $kept = New-AgentUndoFrame -Snapshot $Snapshot -Writes @($Writes)
        $kept.preserve_backups = $true
        $stack = @(Add-AgentUndoFrame -UndoStack $UndoStack -Frame $kept)
        $rbErr = Format-AgentError -ErrorRecord $_
        $ws = if ($State -and $State.workspace) { [string]$State.workspace } elseif ($script:ActiveWorkspace) { [string]$script:ActiveWorkspace } else { '' }
        $sid = if ($State -and $State.session_id) { [string]$State.session_id } elseif ($script:ActiveSessionId) { [string]$script:ActiveSessionId } else { '' }
        $manifestPath = Write-AgentRecoveryManifest -Workspace $ws -SessionId $sid -Reason $Reason -RollbackError $rbErr -Writes $Writes
        return @{
            succeeded = $false
            undo_stack = @($stack)
            error = $rbErr
            recovery_manifest = [string]$manifestPath
        }
    }
}

function Start-AgentTurnTransaction {
    param($State, $UndoBox = $null, [AllowEmptyCollection()][array]$UndoStack = @())
    Clear-WorkspaceWalkCache
    Ensure-SessionTree -State $State
    $snapshot = New-AgentTurnSnapshot -State $State
    $State.journal_marks = @()
    $script:CurrentTurnWrites = @()
    if ($null -eq $UndoBox -or $UndoBox -isnot [hashtable]) {
        $UndoBox = @{ undo_stack = @($UndoStack) }
    }
    else {
        $UndoBox.undo_stack = @($UndoStack)
    }
    return @{
        state = 'active'
        snapshot = $snapshot
        undo_box = $UndoBox
        rollback = $null
    }
}

function Complete-AgentTurnTransaction {
    param($Transaction, [switch]$DiscardUndoFrame)
    if ($null -eq $Transaction -or $Transaction.state -ne 'active') { return }
    if ($DiscardUndoFrame) {
        Clear-AgentUndoBackups -Writes @($script:CurrentTurnWrites)
    }
    else {
        $frame = New-AgentUndoFrame -Snapshot $Transaction.snapshot -Writes @($script:CurrentTurnWrites)
        $Transaction.undo_box.undo_stack = @(Add-AgentUndoFrame -UndoStack $Transaction.undo_box.undo_stack -Frame $frame)
    }
    $script:CurrentTurnWrites = @()
    $Transaction.state = 'committed'
    Clear-WorkspaceWalkCache
}

function Undo-AgentTurnTransaction {
    param($Transaction, $State, [string]$Reason = 'turn_failed')
    Clear-WorkspaceWalkCache
    if ($null -eq $Transaction) { return $null }
    if ($Transaction.state -ne 'active') { return $Transaction.rollback }
    Protect-AgentTurnBackups -Writes @($script:CurrentTurnWrites)
    $rollback = Invoke-AgentTurnRollback -State $State -Snapshot $Transaction.snapshot -Writes @($script:CurrentTurnWrites) -UndoStack $Transaction.undo_box.undo_stack -Reason $Reason
    $Transaction.undo_box.undo_stack = @($rollback.undo_stack)
    $Transaction.rollback = $rollback
    if ($rollback.succeeded) {
        $Transaction.state = 'rolled_back'
        $script:CurrentTurnWrites = @()
    }
    else {
        $Transaction.state = 'recovery_required'
    }
    Clear-WorkspaceWalkCache
    return $rollback
}
