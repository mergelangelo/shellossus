# Valid compaction boundaries and cumulative file operations.

function Find-CompactionCutPoint {
    param([array]$Messages, [int]$StartIndex = 1, [int]$KeepRecent = 4, [int]$KeepRecentTokens = 0)
    $startIdx = if ($StartIndex -gt 1) { $StartIndex } else { 1 }
    $validCuts = @()
    for ($i = $startIdx; $i -lt $Messages.Count; $i++) {
        $m = $Messages[$i]
        $isCapabilityNote = $m.role -eq 'user' -and $m.content -is [string] -and $m.content.StartsWith('[Capability State Change]')
        if ($m.role -ne 'tool' -and -not $isCapabilityNote) {
            $validCuts += $i
        }
    }
    if ($validCuts.Count -eq 0) {
        return @{ cut_index = $startIdx; first_kept_index = $startIdx; turn_start_index = -1; is_split_turn = $false }
    }
    $targetCut = $Messages.Count - $KeepRecent
    if ($KeepRecentTokens -gt 0) {
        $accTokens = 0
        $tokenCut = $validCuts[0]
        for ($i = $Messages.Count - 1; $i -ge $startIdx; $i--) {
            $accTokens += (Get-MessageEstimatedTokens -Message $Messages[$i])
            if ($accTokens -ge $KeepRecentTokens) {
                $foundCand = $null
                foreach ($vc in $validCuts) {
                    if ($vc -ge $i) { $foundCand = $vc; break }
                }
                $tokenCut = if ($null -ne $foundCand) { $foundCand } else { $validCuts[$validCuts.Count - 1] }
                break
            }
        }
        $targetCut = $tokenCut
    }
    if ($targetCut -lt $startIdx) { $targetCut = $startIdx }
    if ($targetCut -ge $Messages.Count) { $targetCut = $Messages.Count - 1 }
    $chosenCut = $validCuts[0]
    foreach ($vc in $validCuts) {
        if ($vc -le $targetCut) {
            $chosenCut = $vc
        }
        else {
            break
        }
    }
    if ($chosenCut -le $startIdx -and $validCuts.Count -gt 1) {
        foreach ($vc in $validCuts) {
            if ($vc -gt $startIdx) {
                $chosenCut = $vc
                break
            }
        }
    }
    $targetCut = $chosenCut
    $isSplit = $false
    $turnStart = -1
    if ($targetCut -gt $startIdx -and $Messages[$targetCut].role -eq 'assistant') {
        for ($j = $targetCut - 1; $j -ge $startIdx; $j--) {
            if ($Messages[$j].role -eq 'user') {
                $turnStart = $j
                $isSplit = $true
                break
            }
        }
    }
    return @{
        cut_index = $targetCut
        first_kept_index = $targetCut
        turn_start_index = $turnStart
        is_split_turn = $isSplit
    }
}

function Get-CompactionFileOperations {
    param([array]$Messages)
    $readSet = @{}
    $modSet = @{}
    for ($mi = 0; $mi -lt $Messages.Count; $mi++) {
        $m = $Messages[$mi]
        if ($m.role -eq 'user' -and $m.content -is [string] -and $m.content.StartsWith('[Compacted Conversation Summary]')) {
            $cText = [string]$m.content
            if ($cText -match '(?s)<read-files>\r?\n(.*?)\r?\n</read-files>') {
                foreach ($rf in @($Matches[1] -split '\r?\n')) {
                    if ($rf.Trim()) { $readSet[$rf.Trim()] = $true }
                }
            }
            if ($cText -match '(?s)<modified-files>\r?\n(.*?)\r?\n</modified-files>') {
                foreach ($mf in @($Matches[1] -split '\r?\n')) {
                    if ($mf.Trim()) { $modSet[$mf.Trim()] = $true }
                }
            }
        }
        if ($m.tool_calls) {
            # IDs are unique within one response. Results may arrive out of order.
            $toolResultsById = [hashtable]::new([StringComparer]::Ordinal)
            for ($ri = $mi + 1; $ri -lt $Messages.Count -and $Messages[$ri].role -eq 'tool'; $ri++) {
                $result = $Messages[$ri]
                if ($result.tool_call_id -and $result.content -is [string]) {
                    $toolResultsById[[string]$result.tool_call_id] = [string]$result.content
                }
            }
            foreach ($tc in @($m.tool_calls)) {
                $tcId = if ($tc -and $tc.id) { [string]$tc.id } else { '' }
                if (-not $tcId -or -not $toolResultsById.ContainsKey($tcId)) { continue }
                $rawToolOut = $toolResultsById[$tcId]
                if (-not $rawToolOut) { continue }
                $parsedToolRes = $null
                try {
                    $parsedToolRes = $rawToolOut | ConvertFrom-Json -ErrorAction Stop
                }
                catch {
                    continue
                }
                if ($null -eq $parsedToolRes -or $parsedToolRes.error) { continue }
                $rawFnName = if ($tc.function -and $tc.function.name) { [string]$tc.function.name } else { '' }
                $fnName = if (Get-Command -Name 'Resolve-ToolCanonicalName' -ErrorAction SilentlyContinue) {
                    Resolve-ToolCanonicalName -Name $rawFnName
                }
                else {
                    $rawFnName
                }
                $fnArgsRaw = if ($tc.function -and $tc.function.arguments) { [string]$tc.function.arguments } else { '' }
                if (-not $fnArgsRaw) { continue }
                try {
                    Assert-AgentToolArgumentSize -RawArguments $fnArgsRaw
                    $parsedArgs = ConvertFrom-AgentJson -Json $fnArgsRaw
                    if (Get-Command -Name 'Format-AgentToolArguments' -ErrorAction SilentlyContinue) {
                        $parsedArgs = Format-AgentToolArguments -Name $fnName -Arguments $parsedArgs
                    }
                    $p = if ($parsedArgs.path) { [string]$parsedArgs.path } else { '' }
                    if ($p) {
                        if ($fnName -in @('read_file', 'read')) {
                            if ($parsedToolRes.status -notin @('cancelled', 'instructions_required', 'repeated_call_warning', 'loop_detected', 'error')) {
                                $readSet[$p] = $true
                            }
                        }
                        elseif ($fnName -in @('write_file', 'edit_file', 'write', 'edit')) {
                            if ($parsedToolRes.status -eq 'written') {
                                $modSet[$p] = $true
                            }
                        }
                        elseif ($fnName -in @('delete_file', 'delete', 'rm', 'remove_file', 'unlink')) {
                            if ($parsedToolRes.status -eq 'deleted') {
                                $modSet[$p] = $true
                            }
                        }
                    }
                    if ($fnName -in @('move_file', 'move', 'mv', 'rename', 'rename_file') -and $parsedToolRes.status -eq 'moved') {
                        if ($parsedArgs.source) { $modSet[[string]$parsedArgs.source] = $true }
                        if ($parsedArgs.destination) { $modSet[[string]$parsedArgs.destination] = $true }
                    }
                }
                catch {}
            }
        }
        if ($m.role -eq 'tool' -and $m.content -is [string] -and ($m.content.Contains('"read_files"') -or $m.content.Contains('"modified_files"'))) {
            try {
                $parsedToolOut = $m.content | ConvertFrom-Json -ErrorAction Stop
                if (-not $parsedToolOut.error) {
                    if ($parsedToolOut.read_files) {
                        foreach ($srf in @($parsedToolOut.read_files)) {
                            if ($srf -and ([string]$srf).Trim()) { $readSet[([string]$srf).Trim()] = $true }
                        }
                    }
                    if ($parsedToolOut.modified_files) {
                        foreach ($smf in @($parsedToolOut.modified_files)) {
                            if ($smf -and ([string]$smf).Trim()) { $modSet[([string]$smf).Trim()] = $true }
                        }
                    }
                }
            }
            catch {}
        }
    }
    $readOnly = @($readSet.Keys | Where-Object { -not $modSet.ContainsKey($_) } | Sort-Object)
    $modified = @($modSet.Keys | Sort-Object)
    $sections = @()
    if ($readOnly.Count -gt 0) {
        $sections += ("<read-files>`n" + ($readOnly -join "`n") + "`n</read-files>")
    }
    if ($modified.Count -gt 0) {
        $sections += ("<modified-files>`n" + ($modified -join "`n") + "`n</modified-files>")
    }
    $xmlSuffix = if ($sections.Count -gt 0) { "`n`n" + ($sections -join "`n`n") } else { '' }
    return @{
        read_files = $readOnly
        modified_files = $modified
        xml = $xmlSuffix
    }
}
