# Line and character pagination for read_file.

function Get-ReadPagePrefixLength {
    param([string]$Text, [int]$Limit)
    if ($Limit -le 0) { return 0 }
    if ($Limit -ge $Text.Length) { return $Text.Length }
    if ([int]$Text[$Limit - 1] -ge 0xD800 -and [int]$Text[$Limit - 1] -le 0xDBFF -and
        [int]$Text[$Limit] -ge 0xDC00 -and [int]$Text[$Limit] -le 0xDFFF) {
        return ($Limit - 1)
    }
    return $Limit
}

function Invoke-AgentReadFile {
    param([string]$Path, $Item, $Arguments, [datetime]$ToolStart, [int]$ResultBudgetBytes = -1)
    if ($Item.PSIsContainer) { throw 'Expected a text file.' }
    if ($Item.Length -gt 1MB) { throw 'File exceeds 1 MiB.' }
    $startLine = 1
    if ($null -ne $Arguments.start_line) {
        $startLine = [int]$Arguments.start_line
        if ($startLine -lt 1) { throw 'start_line must be at least 1.' }
    }
    elseif ($null -ne $Arguments.offset) {
        $startLine = [int]$Arguments.offset
        if ($startLine -lt 1) { throw 'offset must be at least 1.' }
    }
    $startChar = 1
    if ($null -ne $Arguments.start_char) {
        $startChar = [int]$Arguments.start_char
        if ($startChar -lt 1) { throw 'start_char must be at least 1.' }
    }
    $maxLines = 300
    if ($null -ne $Arguments.max_lines) {
        $maxLines = [int]$Arguments.max_lines
        if ($maxLines -lt 1 -or $maxLines -gt 300) { throw 'max_lines must be between 1 and 300.' }
    }
    elseif ($null -ne $Arguments.limit) {
        $maxLines = [int]$Arguments.limit
        if ($maxLines -lt 1 -or $maxLines -gt 300) { throw 'limit must be between 1 and 300.' }
    }
    $reqStartIdx = $startLine - 1
    $reqEndIdx = $reqStartIdx + $maxLines - 1
    $windowLines = @()
    $totalLines = 0
    Get-Content -LiteralPath $Path -ReadCount 500 -Encoding UTF8 -ErrorAction Stop | ForEach-Object {
        $batch = @($_)
        $batchCount = $batch.Count
        if ($batchCount -gt 0) {
            $batchStart = $totalLines
            $batchEnd = $totalLines + $batchCount - 1
            if ($batchEnd -ge $reqStartIdx -and $batchStart -le $reqEndIdx) {
                $sliceFrom = if ($reqStartIdx -gt $batchStart) { $reqStartIdx - $batchStart } else { 0 }
                $sliceTo = if ($reqEndIdx -lt $batchEnd) { $reqEndIdx - $batchStart } else { $batchCount - 1 }
                for ($k = $sliceFrom; $k -le $sliceTo; $k++) {
                    $windowLines += [string]$batch[$k]
                }
            }
            $totalLines += $batchCount
        }
    }
    $charBudget = 20000
    if ($totalLines -eq 0 -or $startLine -gt $totalLines) {
        $elapsedMs = [int](((Get-Date) - $ToolStart).TotalMilliseconds)
        Write-ToolCallCard -Name 'read_file' -Target $Arguments.path -Detail "lines $startLine..$totalLines" -Status 'ok' -Summary "0 lines ($totalLines total)" -ElapsedMs $elapsedMs
        return (@{
            text = ''
            start_line = $startLine
            start_char = $startChar
            end_line = $totalLines
            total_lines = $totalLines
            truncated = $false
            next_start_line = $null
            next_start_char = $null
            notice = $null
        } | ConvertTo-Json -Compress)
    }
    $pageLines = @()
    $currentLen = 0
    $nextStartChar = $null
    for ($idx = 0; $idx -lt $windowLines.Count; $idx++) {
        $i = $reqStartIdx + $idx
        $lineStr = [string]$windowLines[$idx]
        if ($i -eq ($startLine - 1) -and $startChar -gt 1) {
            if ($startChar -gt ($lineStr.Length + 1)) {
                $lineStr = ''
            }
            else {
                $lineStr = $lineStr.Substring($startChar - 1)
            }
        }
        if ($pageLines.Count -eq 0 -and $lineStr.Length -gt $charBudget) {
            $prefix = Get-ReadPagePrefixLength -Text $lineStr -Limit $charBudget
            $pageLines += $lineStr.Substring(0, $prefix)
            $nextStartChar = $startChar + $prefix
            break
        }
        $addedLen = if ($pageLines.Count -eq 0) { $lineStr.Length } else { 1 + $lineStr.Length }
        if (($currentLen + $addedLen) -gt $charBudget) {
            break
        }
        $pageLines += $lineStr
        $currentLen += $addedLen
    }
    $page = New-ReadFilePage $pageLines $startLine $startChar $totalLines $nextStartChar
    if (-not (Test-AgentResultFits $page $ResultBudgetBytes)) {
        # The full page failed. Search shorter prefixes of complete lines first.
        $page = $null
        $lo = 1
        $hi = $pageLines.Count - 1
        while ($lo -le $hi) {
            $mid = ($lo + $hi) -shr 1
            $candidate = New-ReadFilePage $pageLines[0..($mid - 1)] $startLine $startChar $totalLines
            if (Test-AgentResultFits $candidate $ResultBudgetBytes) {
                $page = $candidate
                $lo = $mid + 1
            }
            else { $hi = $mid - 1 }
        }
        if ($null -eq $page) {
            # If even one character cannot fit, keep the smallest useful result.
            # Normal preflight will compact older history or explain the overflow.
            $line = $pageLines[0]
            $lo = 1
            $hi = $line.Length - 1
            while ($lo -le $hi) {
                $mid = ($lo + $hi) -shr 1
                $take = Get-ReadPagePrefixLength -Text $line -Limit $mid
                if (-not $take) { $lo = $mid + 1; continue }
                $candidate = New-ReadFilePage @($line.Substring(0, $take)) $startLine $startChar $totalLines ($startChar + $take)
                if (Test-AgentResultFits $candidate $ResultBudgetBytes) {
                    $page = $candidate
                    $lo = $mid + 1
                }
                else { $hi = $mid - 1 }
            }
            if ($null -eq $page) {
                $take = Get-ReadPagePrefixLength -Text $line -Limit 1
                if (-not $take -and $line.Length) { $take = 2 }
                if ($take -lt $line.Length) { $nextStartChar = $startChar + $take }
                $page = New-ReadFilePage @($line.Substring(0, $take)) $startLine $startChar $totalLines $nextStartChar
            }
        }
    }
    $shown = ConvertFrom-AgentJson -Json $page
    $elapsedMs = [int](((Get-Date) - $ToolStart).TotalMilliseconds)
    $sumText = "$($shown.end_line - $startLine + 1) lines ($totalLines total)" + $(if ($shown.truncated) { ' [paginated]' } else { '' })
    Write-ToolCallCard -Name 'read_file' -Target $Arguments.path -Detail "lines $startLine..$($shown.end_line)" -Status 'ok' -Summary $sumText -ElapsedMs $elapsedMs
    return $page
}

function New-ReadFilePage {
    param([array]$PageLines, [int]$StartLine, [int]$StartChar, [int]$TotalLines, $NextStartChar = $null)
    $endLine = $startLine + $pageLines.Count - 1
    $truncated = $null -ne $nextStartChar -or $endLine -lt $totalLines
    $nextStartLine = if ($null -ne $nextStartChar) { $endLine } elseif ($truncated) { $endLine + 1 }
    $readNotice = if ($truncated -and $null -ne $nextStartChar) {
        "[Showing line ${startLine} chars ${startChar}..$($nextStartChar - 1). Use start_line=${nextStartLine}, start_char=${nextStartChar} to continue.]"
    }
    elseif ($truncated) {
        "[Showing lines ${startLine}-${endLine} of ${totalLines}. Use start_line=${nextStartLine} to continue.]"
    }
    else {
        $null
    }
    return (@{
        text = ($pageLines -join "`n")
        start_line = $startLine
        start_char = $startChar
        end_line = $endLine
        total_lines = $totalLines
        truncated = $truncated
        next_start_line = $nextStartLine
        next_start_char = $nextStartChar
        notice = $readNotice
    } | ConvertTo-Json -Compress)
}
