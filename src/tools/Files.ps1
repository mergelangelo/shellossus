# File creation, overwrite and non-overlapping batch edits.

function Invoke-AgentCreateOrOverwrite {
    param([string]$Root, $Arguments)
    $originalFile = $null
    $editsApplied = 1
    $firstChangedLine = 1
    $writeTarget = Resolve-AgentWriteTarget -Root $Root -RelativePath $Arguments.path
    $path = [string]$writeTarget.full_path
    $leaf = [string]$writeTarget.leaf
    $parent = [string]$writeTarget.parent
    $dirsToCreate = @($writeTarget.dirs_to_create)
    if ($Arguments.content -isnot [string]) { throw 'content must be a string.' }
    $allowOverwrite = ($Arguments.overwrite -eq $true)
    if (Test-Path -LiteralPath $path) {
        if (-not $allowOverwrite) { throw 'File already exists. Use edit_file or set overwrite=true.' }
        $path = Resolve-AgentPath -Root $Root -RelativePath $Arguments.path
        $originalFile = Read-AgentEditableFile -Path $path
    }
    $after = if ($originalFile) {
        ConvertTo-ExistingLineEndings -Content $Arguments.content -Original $originalFile.text
    }
    else { $Arguments.content }
    return (Invoke-AgentStagedWrite -Root $Root -Name 'write_file' -Arguments $Arguments -OriginalFile $originalFile -after $after -editsApplied $editsApplied -firstChangedLine $firstChangedLine -parent $parent -leaf $leaf -dirsToCreate $dirsToCreate)
}

function Invoke-AgentEditFile {
    param([string]$Root, $Arguments)
    $path = Resolve-AgentPath -Root $Root -RelativePath $Arguments.path
    $originalFile = Read-AgentEditableFile -Path $path
    $before = $originalFile.text
    $rawEdits = if ($null -ne $Arguments.edits) {
        @($Arguments.edits)
    }
    else {
        @(@{ old_text = $Arguments.old_text; new_text = $Arguments.new_text })
    }
    if ($rawEdits.Count -gt $script:AgentMaxBatchEdits) {
        throw "edits[] may contain at most $($script:AgentMaxBatchEdits) operations."
    }
    $resolvedEdits = @()
    foreach ($ed in $rawEdits) {
        if ($ed.old_text -isnot [string] -or -not $ed.old_text -or $ed.new_text -isnot [string]) { throw 'Each edit must have nonempty old_text and string new_text.' }
        $m = Find-EditMatch -Content $before -OldText $ed.old_text
        $replacement = $ed.new_text
        if ($ed.old_text.EndsWith("`r") -and $replacement.EndsWith("`r") -and $m.matched_text.EndsWith("`r`n")) {
            $replacement += "`n"
        }
        $repText = ConvertTo-ExistingLineEndings -Content $replacement -Original $before
        $resolvedEdits += @{ index = $m.index; length = $m.length; matched_text = $m.matched_text; new_text = $repText }
    }
    for ($i = 0; $i -lt $resolvedEdits.Count; $i++) {
        for ($j = $i + 1; $j -lt $resolvedEdits.Count; $j++) {
            $a = $resolvedEdits[$i]
            $b = $resolvedEdits[$j]
            if ($a.index -lt ($b.index + $b.length) -and $b.index -lt ($a.index + $a.length)) {
                throw 'Batch edits overlap. Provide non-overlapping edit blocks.'
            }
        }
    }
    $sortedAsc = @($resolvedEdits | Sort-Object { $_.index })
    $minIdx = $sortedAsc[0].index
    $firstChangedLine = (@($before.Substring(0, $minIdx) -split "`n")).Count
    $editsApplied = $resolvedEdits.Count
    $after = $before
    foreach ($ed in @($resolvedEdits | Sort-Object { $_.index } -Descending)) {
        $after = $after.Substring(0, $ed.index) + $ed.new_text + $after.Substring($ed.index + $ed.length)
    }
    if ($after -ceq $before) { return (@{ status = 'unchanged' } | ConvertTo-Json -Compress) }
    return (Invoke-AgentStagedWrite -Root $Root -Name 'edit_file' -Arguments $Arguments -OriginalFile $originalFile -after $after -editsApplied $editsApplied -firstChangedLine $firstChangedLine)
}

function Invoke-AgentWrite {
    param([string]$Root, [string]$Name, $Arguments)
    if ($Name -eq 'write_file') {
        return (Invoke-AgentCreateOrOverwrite -Root $Root -Arguments $Arguments)
    }
    return (Invoke-AgentEditFile -Root $Root -Arguments $Arguments)
}
