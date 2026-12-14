param([switch]$ConstrainedLanguage)
. "$PSScriptRoot\..\helpers\ReliabilitySetup.ps1"
try {
    $a = Join-Path $workspacePath 'a.txt'
    $b = Join-Path $workspacePath 'b.txt'
    Set-AgentUtf8Content -LiteralPath $a -Value 'base'
    $frames = @()
    $state = @{ messages = @(@{ role = 'system'; content = 'sys' }); todos = @(@{ content = 'initial' }) }
    foreach ($n in 1, 2, 3) {
        $snapshot = New-AgentTurnSnapshot -State $state
        $script:CurrentTurnWrites = @()
        $path = if ($n -lt 3) { 'a.txt' } else { 'b.txt' }
        $arg = @{ path = $path; content = "step$n"; overwrite = $true }
        $call = @{ id = 'a'; type = 'function'; function = @{ name = 'write_file'; arguments = ($arg | ConvertTo-Json -Compress) } }
        $null = Invoke-AgentTool -Root $workspacePath -Call $call
        $testBackups += $script:CurrentTurnWrites[0].backup
        $frames += New-AgentUndoFrame -Snapshot $snapshot -Writes $script:CurrentTurnWrites
        $state.messages += @{ role = 'user'; content = "step$n" }
        $state.todos = @()
    }
    foreach ($bad in '0', '-1', '4', '9999999999999', '2.1', 'two') {
        $result = Invoke-ReplUndoCommand -State $state -RootPath $workspacePath -UndoStack $frames -Count $bad 6>$null
        Assert-True ($result.undo_stack.Count -eq 3 -and (Test-Path $b)) "Invalid count $bad changed history"
    }
    foreach ($manual in 'manual', 'step1') {
        Set-AgentUtf8Content -LiteralPath $a -Value $manual
        $result = Invoke-ReplUndoCommand -State $state -RootPath $workspacePath -UndoStack $frames -Count 3 6>$null
        Assert-True ($result.undo_stack.Count -eq 3 -and (Test-Path $b) -and $state.messages.Count -eq 4) 'Preflight changed disk or conversation'
        Assert-True ((Get-Content $a -Raw) -ceq $manual -and (Test-Path $testBackups[0])) 'Manual edit or backup lost'
    }
    Set-AgentUtf8Content -LiteralPath $a -Value 'step2'
    $result = Invoke-ReplUndoCommand -State $state -RootPath $workspacePath -UndoStack $frames -Count 3 6>$null
    Assert-True ($result.undo_stack.Count -eq 0 -and -not (Test-Path $b) -and (Get-Content $a -Raw) -ceq 'base') 'Multi-turn restore failed'
    Assert-True ($state.messages.Count -eq 1 -and $state.todos[0].content -eq 'initial' -and -not (Test-Path $testBackups[0])) 'Did not restore oldest frame'
    Assert-True ((Resolve-ReplCommandAlias '/u 3') -ceq '/undo 3') 'Undo alias dropped count'
}
finally {
    . "$PSScriptRoot\..\helpers\ReliabilityCleanup.ps1"
}
