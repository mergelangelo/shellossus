param([switch]$ConstrainedLanguage)
. "$PSScriptRoot\..\helpers\ReliabilitySetup.ps1"
try {
    $state = @{ workspace = $workspacePath; messages = @(@{ role = 'system'; content = 'sys' }) }
    $frames = @()
    $path = Join-Path $workspacePath 'note.txt'
    Set-AgentUtf8Content -LiteralPath $path -Value 'base'
    $null = Invoke-ReplCheckpointCommand -State $state -Command '/checkpoint' -UndoStack $frames 6>$null
    foreach ($n in 1, 2) {
        $tx = Start-AgentTurnTransaction -State $state -UndoStack $frames
        $arg = @{ path = 'note.txt'; content = "step$n"; overwrite = $true }
        $call = @{ id = 'a'; type = 'function'; function = @{ name = 'write_file'; arguments = ($arg | ConvertTo-Json -Compress) } }
        $null = Invoke-AgentTool -Root $workspacePath -Call $call
        $testBackups += $script:CurrentTurnWrites[0].backup
        $state.messages += @{ role = 'user'; content = "step$n" }
        Complete-AgentTurnTransaction -Transaction $tx
        $frames = @($tx.undo_box.undo_stack)
        if ($n -eq 1) { $null = Invoke-ReplCheckpointCommand -State $state -Command '/checkpoint named' -UndoStack $frames 6>$null }
    }
    $opts = @{ State = $state; RootPath = $workspacePath; UndoStack = $frames }
    Set-AgentUtf8Content -LiteralPath $path -Value 'manual'
    $result = Invoke-ReplCheckpointCommand @opts -Command '/restore' 6>$null
    Assert-True ($result.undo_stack.Count -eq 2 -and (Get-Content $path -Raw) -eq 'manual') 'Restore overwrote manual work'
    Set-AgentUtf8Content -LiteralPath $path -Value 'step2'
    $result = Invoke-ReplCheckpointCommand @opts -Command '/restore named' 6>$null
    Assert-True ($result.undo_stack.Count -eq 1 -and (Get-Content $path -Raw) -eq 'step1') 'Named checkpoint failed'
    $opts.UndoStack = $result.undo_stack
    $result = Invoke-ReplCheckpointCommand @opts -Command '/restore' 6>$null
    Assert-True ($result.undo_stack.Count -eq 0 -and (Get-Content $path -Raw) -eq 'base') 'Initial checkpoint failed'
    $tx = Start-AgentTurnTransaction -State $state -UndoStack @()
    $null = Undo-AgentTurnTransaction -Transaction $tx -State $state
    $opts.UndoStack = @()
    $text = (Invoke-ReplCheckpointCommand @opts -Command '/checkpoint list' 6>&1) -join ' '
    Assert-True ($text -match 'default' -and $text -notmatch 'named') 'Rollback lost checkpoint or restored future marker'
    $script:AgentMaxUndoFrames = 1
    foreach ($n in 1, 2) {
        $tx = Start-AgentTurnTransaction -State $state -UndoStack $opts.UndoStack
        Complete-AgentTurnTransaction -Transaction $tx
        $opts.UndoStack = $tx.undo_box.undo_stack
    }
    $result = Invoke-ReplCheckpointCommand @opts -Command '/restore' 6>$null
    Assert-True ($result.undo_stack.Count -eq 1) 'Expired checkpoint restored a different turn'
}
finally {
    . "$PSScriptRoot\..\helpers\ReliabilityCleanup.ps1"
}
