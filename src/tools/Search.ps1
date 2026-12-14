# Directory listings, candidate globs and paginated find_files.

function Invoke-AgentListFiles {
    param([string]$Path, $Item, $Arguments, [datetime]$ToolStart)
    if (-not $Item.PSIsContainer) { throw 'Expected a directory.' }
    $maxEntries = 200
    if ($null -ne $Arguments.limit) {
        $maxEntries = [int]$Arguments.limit
        if ($maxEntries -lt 1 -or $maxEntries -gt 500) { throw 'limit must be between 1 and 500.' }
    }
    $walkLimit = $script:AgentMaxWalkEntries
    $items = @(Get-ChildItem -LiteralPath $Path -Force -ErrorAction Stop | Select-Object -First ($walkLimit + 1))
    $walkTruncated = ($items.Count -gt $walkLimit)
    $entries = @($items | Select-Object -First $walkLimit | Where-Object {
        -not (Test-IsSecretFile $_)
    } | Sort-Object { $_.Name.ToLower() } | Select-Object -First ($maxEntries + 1))
    $isTrunc = ($entries.Count -gt $maxEntries -or $walkTruncated)
    $shownEntries = @($entries | Select-Object -First $maxEntries -Property Name, PSIsContainer, Length)
    $elapsedMs = [int](((Get-Date) - $ToolStart).TotalMilliseconds)
    $sumText = "$($shownEntries.Count) entries" + $(if ($isTrunc) { ' (truncated)' } else { '' })
    Write-ToolCallCard -Name 'list_files' -Target $Arguments.path -Status 'ok' -Summary $sumText -ElapsedMs $elapsedMs
    $notice = if ($walkTruncated) { "[Directory entry scan limit reached ($walkLimit)]" }
    elseif ($isTrunc) { "[${maxEntries} entries limit reached]" }
    else { $null }
    return (@{
        entries = $shownEntries
        truncated = $isTrunc
        notice = $notice
    } | ConvertTo-Json -Depth 5 -Compress)
}

function Get-GlobCandidatePatterns {
    param([string]$Pattern)
    if (-not $Pattern) { return @() }
    if ($Pattern.Length -gt 4096) { throw 'Glob pattern exceeds 4096 characters.' }
    $normPat = $Pattern.Replace('\', '/').TrimStart('/')
    if (-not $normPat) { return @($Pattern) }
    $candPats = @($normPat)
    while ($true) {
        $addedPat = $false
        foreach ($cp in @($candPats)) {
            if ($cp.StartsWith('**/')) {
                $trimmedLead = $cp.Substring(3)
                if ($trimmedLead -and ($candPats -notcontains $trimmedLead)) {
                    $candPats += $trimmedLead
                    if ($candPats.Count -gt 16) { throw 'Glob expands to more than 16 patterns.' }
                    $addedPat = $true
                }
            }
            $scanPos = 0
            while ($scanPos -lt $cp.Length) {
                $rem = $cp.Substring($scanPos)
                $relIdx = $rem.IndexOf('/**/')
                if ($relIdx -lt 0) { break }
                $absIdx = $scanPos + $relIdx
                $collapsedMid = $cp.Substring(0, $absIdx) + '/' + $cp.Substring($absIdx + 4)
                if ($collapsedMid -and ($candPats -notcontains $collapsedMid)) {
                    $candPats += $collapsedMid
                    if ($candPats.Count -gt 16) { throw 'Glob expands to more than 16 patterns.' }
                    $addedPat = $true
                }
                $scanPos = $absIdx + 3
            }
            if ($cp.EndsWith('/**')) {
                $trimmedTrail = $cp.Substring(0, $cp.Length - 3)
                if ($trimmedTrail -and ($candPats -notcontains $trimmedTrail)) {
                    $candPats += $trimmedTrail
                    if ($candPats.Count -gt 16) { throw 'Glob expands to more than 16 patterns.' }
                    $addedPat = $true
                }
            }
        }
        if (-not $addedPat) { break }
    }
    return @($candPats)
}

function Invoke-AgentFindFiles {
    param([string]$Root, [string]$Path, $Item, $Arguments, [datetime]$ToolStart)
    if (-not $Item.PSIsContainer) { throw 'Expected a directory.' }
    if (-not $Arguments.pattern.Trim()) { throw 'pattern must be a nonempty string.' }
    $maxFind = 200
    if ($null -ne $Arguments.limit) {
        $maxFind = [int]$Arguments.limit
        if ($maxFind -lt 1 -or $maxFind -gt 1000) { throw 'limit must be between 1 and 1000.' }
    }
    $fileOffset = [int]$Arguments.file_offset
    if ($fileOffset -lt 0) { throw 'file_offset must be at least 0.' }
    $rawPat = $Arguments.pattern.Trim()
    $isPathPat = ($rawPat.Contains('/') -or $rawPat.Contains('\'))
    $candPats = @(Get-GlobCandidatePatterns -Pattern $rawPat)
    $walk = @{ limit = $script:AgentMaxWalkEntries; visited = 0; truncated = $false; candidates = 0 }
    $found = @(Get-WorkspaceWalkEntries -Root $Root -SearchPath $Path -Budget $walk | ForEach-Object {
        # Count eligible entries independently of the raw directory traversal budget.
        $walk.candidates++
        if ($walk.candidates -le $fileOffset) { return }
        $walkEntry = $_
        $child = $walkEntry.item
        $relPath = $walkEntry.rel_path
        $relToSearch = Get-WorkspaceRelativePath -Root $Path -FullPath $child.FullName
        $isMatch = if ($isPathPat) {
            $matchedPat = $false
            foreach ($cp in $candPats) {
                if (($relPath -like $cp) -or ($relToSearch -like $cp)) {
                    $matchedPat = $true
                    break
                }
            }
            $matchedPat
        }
        else {
            ($child.Name -like $rawPat)
        }
        if ($isMatch) {
            @{
                path = $relPath
                relative_path = $relToSearch
                is_dir = [bool]$walkEntry.is_dir
                length = if ($walkEntry.is_dir) { $null } else { $child.Length }
            }
        }
    } | Select-Object -First ($maxFind + 1))
    $hasMore = $found.Count -gt $maxFind
    $truncated = ($hasMore -or $walk.truncated)
    # The lookahead match belongs on the next page, even after nonmatching entries.
    $nextFileOffset = if ($hasMore) { $walk.candidates - 1 } else { $null }
    $scanned = if ($walk.candidates -gt $fileOffset) { $walk.candidates - $fileOffset } else { 0 }
    $found = @($found | Select-Object -First $maxFind)
    $elapsedMs = [int](((Get-Date) - $ToolStart).TotalMilliseconds)
    $sumText = "$($found.Count) matches" + $(if ($truncated) { ' (truncated)' } else { '' })
    Write-ToolCallCard -Name 'find_files' -Target $Arguments.path -Detail "pattern=$rawPat" -Status 'ok' -Summary $sumText -ElapsedMs $elapsedMs
    $reason = if ($hasMore) { 'max_matches' } elseif ($walk.truncated) { 'max_entries' } else { $null }
    $notice = if ($hasMore) { "[Continue with file_offset=$nextFileOffset using the same path and pattern]" }
    elseif ($walk.truncated) { '[Workspace traversal limit reached. Narrow the search path]' }
    else { $null }
    return (@{
        matches = @($found)
        files = @($found)
        count = $found.Count
        truncated = $truncated
        truncation_reason = $reason
        files_scanned = $scanned
        total_files = $walk.candidates
        total_files_exact = (-not $truncated)
        entries_visited = $walk.visited
        next_file_offset = $nextFileOffset
        notice = $notice
    } | ConvertTo-Json -Depth 5 -Compress)
}
