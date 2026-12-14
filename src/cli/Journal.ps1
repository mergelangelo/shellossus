# Local views of the retained turn journal. Never send previews to the model.

function Get-AgentJournalChanges {
    param([array]$Frames)
    $groups = @()
    foreach ($frame in $Frames) {
        foreach ($write in $frame.writes) {
            if (-not $write -or $write.undone) { continue }
            $group = $null
            foreach ($entry in $groups) {
                if ($entry.last.full_path.Equals($write.full_path, [StringComparison]::Ordinal)) {
                    $group = $entry
                    break
                }
            }
            if ($null -eq $group) {
                $groups += @{ first = $write; last = $write; continuous = $true }
            }
            else {
                if ($group.last.after_hash -cne $write.before_hash) { $group.continuous = $false }
                $group.last = $write
            }
        }
    }
    foreach ($group in $groups) {
        $first = $group.first
        $last = $group.last
        if ($group.continuous -and $first.before_hash -ceq $last.after_hash) { continue }
        $group.action = if ($first.action -eq 'created') { 'created' } elseif ($last.action -eq 'deleted') { 'deleted' } else { 'modified' }
        $group
    }
}

function Show-AgentJournal {
    param([string]$Command, $State, [array]$UndoStack)
    if ($Command -eq '/usage') {
        $inCount = [long]$State.usage_input_tokens
        $outCount = [long]$State.usage_output_tokens
        Write-Host "  Reported session tokens: in=$inCount out=$outCount total=$($inCount + $outCount)"
        return
    }
    $frames = @($UndoStack)
    if ($Command -eq '/diff' -and $frames.Count) { $frames = @($frames[-1]) }
    $changes = @(Get-AgentJournalChanges -Frames $frames)
    if (-not $changes.Count) { Write-Host '  No tracked file changes.'; return }
    foreach ($change in $changes) {
        $first = $change.first
        $last = $change.last
        $label = Format-TuiText $last.rel_path
        if ($Command -eq '/changes') {
            Write-Host "  $($change.action)  $label"
            continue
        }
        try {
            if (-not $change.continuous) { throw 'Changes outside the journal.' }
            Assert-AgentUndoPath -Write $last
            $before = $null
            $after = ''
            if ($first.action -ne 'created') {
                Assert-AgentUndoBackup -Write $first
                $original = Read-AgentEditableFile -Path $first.backup
                if ($original.hash -cne $first.before_hash) { throw 'Original file unavailable.' }
                $before = $original.text
            }
            if ($last.action -ne 'deleted') {
                $current = Read-AgentEditableFile -Path $last.full_path
                if ($current.hash -cne $last.after_hash) { throw 'File changed.' }
                $after = $current.text
            }
            elseif (Test-Path -LiteralPath $last.full_path) { throw 'File recreated.' }
            Write-UnifiedDiffCard -Path $last.rel_path -ToolName $change.action -Before $before -After $after
        }
        catch {
            Write-Host ($script:Gm.Yellow + "  Diff unavailable for $label (changed, unsafe or unsupported file)." + $script:Gm.Reset)
        }
    }
}
