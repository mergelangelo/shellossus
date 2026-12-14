# Exact, newline-aware and unambiguous fuzzy edit matching.

function Format-FuzzyLine {
    param([string]$Line)
    $s = $Line.TrimEnd()
    $s = $s -replace '^\uFEFF', ''
    $s = $s -replace '[\u2018\u2019\u201A\u201B]', "'"
    $s = $s -replace '[\u201C\u201D\u201E\u201F]', '"'
    $s = $s -replace '[\u2010-\u2015\u2212]', '-'
    $s = $s -replace '[\u00A0\u2002-\u200A\u202F\u205F\u3000]', ' '
    return $s
}

function Find-EditMatch {
    param([string]$Content, [string]$OldText)
    $idx = $Content.IndexOf($OldText, [StringComparison]::Ordinal)
    if ($idx -ge 0) {
        if ($Content.IndexOf($OldText, $idx + 1, [StringComparison]::Ordinal) -ge 0) {
            throw 'old_text occurs more than once. Provide more context.'
        }
        # A leading LF can match inside CRLF. Consume the pair before inserting
        # normalized replacement text, otherwise the orphan CR is left behind.
        if ($idx -gt 0 -and $OldText.StartsWith("`n") -and $Content[$idx - 1] -eq "`r") {
            $idx--
            $OldText = "`r" + $OldText
        }
        $end = $idx + $OldText.Length
        if ($end -lt $Content.Length -and $OldText.EndsWith("`r") -and $Content[$end] -eq "`n") {
            $OldText += "`n"
        }
        return @{ index = $idx; length = $OldText.Length; matched_text = $OldText }
    }
    if ($Content.Contains("`r`n")) {
        $crlfOld = $OldText.Replace("`r`n", "`n").Replace("`n", "`r`n")
        $idx = $Content.IndexOf($crlfOld, [StringComparison]::Ordinal)
        if ($idx -ge 0) {
            if ($Content.IndexOf($crlfOld, $idx + 1, [StringComparison]::Ordinal) -ge 0) {
                throw 'old_text occurs more than once. Provide more context.'
            }
            return @{ index = $idx; length = $crlfOld.Length; matched_text = $crlfOld }
        }
    }
    elseif ($OldText.Contains("`r`n")) {
        $lfOld = $OldText.Replace("`r`n", "`n")
        $idx = $Content.IndexOf($lfOld, [StringComparison]::Ordinal)
        if ($idx -ge 0) {
            if ($Content.IndexOf($lfOld, $idx + 1, [StringComparison]::Ordinal) -ge 0) {
                throw 'old_text occurs more than once. Provide more context.'
            }
            return @{ index = $idx; length = $lfOld.Length; matched_text = $lfOld }
        }
    }
    $contentLines = @($Content -split "`n")
    $oldClean = $OldText.Replace("`r`n", "`n").TrimEnd("`r")
    $includeTrailingNewline = $oldClean.EndsWith("`n")
    if ($includeTrailingNewline) {
        $oldClean = $oldClean.Substring(0, $oldClean.Length - 1)
    }
    $oldLines = @($oldClean -split "`n")
    if ($oldLines.Count -gt 0 -and $oldLines.Count -le $contentLines.Count) {
        $lineStarts = @()
        $pos = 0
        for ($i = 0; $i -lt $contentLines.Count; $i++) {
            $lineStarts += $pos
            $pos += $contentLines[$i].Length + 1
        }
        $normContent = @($contentLines | ForEach-Object { Format-FuzzyLine -Line $_ })
        $normOld = @($oldLines | ForEach-Object { Format-FuzzyLine -Line $_ })
        $matchesFound = @()
        $maxStart = $contentLines.Count - $oldLines.Count
        # A trailing newline requires a following split element, even if it is empty at EOF.
        if ($includeTrailingNewline) { $maxStart-- }
        for ($i = 0; $i -le $maxStart; $i++) {
            $ok = $true
            for ($j = 0; $j -lt $oldLines.Count; $j++) {
                if ($normContent[$i + $j] -cne $normOld[$j]) { $ok = $false; break }
            }
            if ($ok) { $matchesFound += $i }
        }
        if ($matchesFound.Count -gt 1) {
            throw 'old_text occurs more than once. Provide more context.'
        }
        if ($matchesFound.Count -eq 1) {
            $startLineIdx = $matchesFound[0]
            $endLineIdx = $startLineIdx + $oldLines.Count - 1
            $charStart = $lineStarts[$startLineIdx]
            $charEnd = if ($includeTrailingNewline) {
                $lineStarts[$endLineIdx + 1]
            }
            else {
                $endLineRaw = $contentLines[$endLineIdx]
                $endLineCleanLen = if ($endLineRaw.EndsWith("`r")) { $endLineRaw.Length - 1 } else { $endLineRaw.Length }
                $lineStarts[$endLineIdx] + $endLineCleanLen
            }
            $matchedLen = $charEnd - $charStart
            return @{
                index = $charStart
                length = $matchedLen
                matched_text = $Content.Substring($charStart, $matchedLen)
            }
        }
    }
    throw 'old_text was not found. Read the file again.'
}
