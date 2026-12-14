# Output size labels, line clipping and head/tail truncation.

function Format-ByteSize {
    param([long]$Bytes)
    if ($Bytes -lt 1024) { return "${Bytes}B" }
    if ($Bytes -lt 1048576) {
        $kb = [int](($Bytes * 10) / 1024)
        $frac = $kb % 10
        $whole = ($kb - $frac) / 10
        return "${whole}.${frac}KB"
    }
    $mb = [int](($Bytes * 10) / 1048576)
    $fracMb = $mb % 10
    $wholeMb = ($mb - $fracMb) / 10
    return "${wholeMb}.${fracMb}MB"
}

function Invoke-TruncateLine {
    param([string]$Line, [int]$MaxChars = 500)
    if ($null -eq $Line) { return @{ text = ''; wasTruncated = $false; was_truncated = $false } }
    if ($Line.Length -le $MaxChars) {
        return @{ text = $Line; wasTruncated = $false; was_truncated = $false }
    }
    return @{ text = ($Line.Substring(0, $MaxChars) + '... [truncated]'); wasTruncated = $true; was_truncated = $true }
}

function New-TruncateResult {
    param(
        [string]$Content, [bool]$Truncated, $TruncatedBy,
        [int]$TotalLines, [int]$TotalBytes, [int]$OutputLines, [int]$OutputBytes,
        [bool]$LastLinePartial, [bool]$FirstLineExceedsLimit,
        [int]$MaxLines, [int]$MaxBytes
    )
    return @{
        content = $Content
        truncated = $Truncated
        truncatedBy = $TruncatedBy
        truncated_by = $TruncatedBy
        totalLines = $TotalLines
        total_lines = $TotalLines
        totalBytes = $TotalBytes
        total_bytes = $TotalBytes
        outputLines = $OutputLines
        output_lines = $OutputLines
        outputBytes = $OutputBytes
        output_bytes = $OutputBytes
        lastLinePartial = $LastLinePartial
        firstLineExceedsLimit = $FirstLineExceedsLimit
        maxLines = $MaxLines
        maxBytes = $MaxBytes
    }
}

function Invoke-TruncateHead {
    param([string]$Content, [int]$MaxLines = 2000, [int]$MaxBytes = 51200)
    if (-not $Content) {
        return (New-TruncateResult -Content '' -Truncated $false -TruncatedBy $null `
            -TotalLines 0 -TotalBytes 0 -OutputLines 0 -OutputBytes 0 `
            -LastLinePartial $false -FirstLineExceedsLimit $false `
            -MaxLines $MaxLines -MaxBytes $MaxBytes)
    }
    $norm = $Content.Replace("`r`n", "`n")
    $lines = @($norm -split "`n")
    if ($norm.EndsWith("`n") -and $lines.Count -gt 0 -and $lines[$lines.Count - 1] -eq '') {
        if ($lines.Count -eq 1) { $lines = @() }
        else { $lines = @($lines[0..($lines.Count - 2)]) }
    }
    $totalLines = $lines.Count
    $totalBytes = Get-AgentUtf8ByteCount $norm
    if ($totalLines -le $MaxLines -and $totalBytes -le $MaxBytes) {
        return (New-TruncateResult -Content $norm -Truncated $false -TruncatedBy $null `
            -TotalLines $totalLines -TotalBytes $totalBytes -OutputLines $totalLines -OutputBytes $totalBytes `
            -LastLinePartial $false -FirstLineExceedsLimit $false `
            -MaxLines $MaxLines -MaxBytes $MaxBytes)
    }
    if ($lines.Count -gt 0 -and (Get-AgentUtf8ByteCount $lines[0]) -gt $MaxBytes) {
        return (New-TruncateResult -Content '' -Truncated $true -TruncatedBy 'bytes' `
            -TotalLines $totalLines -TotalBytes $totalBytes -OutputLines 0 -OutputBytes 0 `
            -LastLinePartial $false -FirstLineExceedsLimit $true `
            -MaxLines $MaxLines -MaxBytes $MaxBytes)
    }
    $outBytes = 0
    $truncBy = 'lines'
    $outLines = @(for ($i = 0; $i -lt $lines.Count -and $i -lt $MaxLines; $i++) {
        $ln = [string]$lines[$i]
        $lnBytes = (Get-AgentUtf8ByteCount $ln) + $(if ($i -gt 0) { 1 } else { 0 })
        if (($outBytes + $lnBytes) -gt $MaxBytes) {
            $truncBy = 'bytes'
            break
        }
        $outBytes += $lnBytes
        $ln
    })
    if ($outLines.Count -ge $MaxLines -and $truncBy -ne 'bytes') {
        $truncBy = 'lines'
    }
    $outText = $outLines -join "`n"
    return (New-TruncateResult -Content $outText -Truncated $true -TruncatedBy $truncBy `
        -TotalLines $totalLines -TotalBytes $totalBytes -OutputLines $outLines.Count -OutputBytes (Get-AgentUtf8ByteCount $outText) `
        -LastLinePartial $false -FirstLineExceedsLimit $false `
        -MaxLines $MaxLines -MaxBytes $MaxBytes)
}

function Invoke-TruncateTail {
    param([string]$Content, [int]$MaxLines = 2000, [int]$MaxBytes = 51200)
    if (-not $Content) {
        return (New-TruncateResult -Content '' -Truncated $false -TruncatedBy $null `
            -TotalLines 0 -TotalBytes 0 -OutputLines 0 -OutputBytes 0 `
            -LastLinePartial $false -FirstLineExceedsLimit $false `
            -MaxLines $MaxLines -MaxBytes $MaxBytes)
    }
    $norm = $Content.Replace("`r`n", "`n")
    $lines = @($norm -split "`n")
    if ($norm.EndsWith("`n") -and $lines.Count -gt 0 -and $lines[$lines.Count - 1] -eq '') {
        if ($lines.Count -eq 1) { $lines = @() }
        else { $lines = @($lines[0..($lines.Count - 2)]) }
    }
    $totalLines = $lines.Count
    $totalBytes = Get-AgentUtf8ByteCount $norm
    if ($totalLines -le $MaxLines -and $totalBytes -le $MaxBytes) {
        return (New-TruncateResult -Content $norm -Truncated $false -TruncatedBy $null `
            -TotalLines $totalLines -TotalBytes $totalBytes -OutputLines $totalLines -OutputBytes $totalBytes `
            -LastLinePartial $false -FirstLineExceedsLimit $false `
            -MaxLines $MaxLines -MaxBytes $MaxBytes)
    }
    $outBytes = 0
    $truncBy = 'lines'
    $lastPartial = $false
    $revLines = @(for ($i = $lines.Count - 1; $i -ge 0 -and (($lines.Count - 1 - $i) -lt $MaxLines); $i--) {
        $ln = [string]$lines[$i]
        $isFirst = ($i -eq ($lines.Count - 1))
        $lnBytes = (Get-AgentUtf8ByteCount $ln) + $(if (-not $isFirst) { 1 } else { 0 })
        if (($outBytes + $lnBytes) -gt $MaxBytes) {
            $truncBy = 'bytes'
            if ($isFirst) {
                $lastPartial = $true
                $low = if ($ln.Length -gt $MaxBytes) { $ln.Length - $MaxBytes } else { 0 }
                $high = $ln.Length
                while ($low -lt $high) {
                    $mid = ($low + $high) -shr 1
                    if ((Get-AgentUtf8ByteCount ($ln.Substring($mid))) -gt $MaxBytes) { $low = $mid + 1 }
                    else { $high = $mid }
                }
                if ($low -gt 0 -and $low -lt $ln.Length -and [char]::IsSurrogatePair($ln, $low - 1)) { $low++ }
                $outBytes = Get-AgentUtf8ByteCount ($ln.Substring($low))
                if ($outBytes -gt 0) { $ln.Substring($low) }
            }
            break
        }
        $outBytes += $lnBytes
        $ln
    })
    $outLines = @(for ($j = $revLines.Count - 1; $j -ge 0; $j--) {
        $revLines[$j]
    })
    if ($outLines.Count -ge $MaxLines -and $truncBy -ne 'bytes') {
        $truncBy = 'lines'
    }
    $outText = $outLines -join "`n"
    return (New-TruncateResult -Content $outText -Truncated $true -TruncatedBy $truncBy `
        -TotalLines $totalLines -TotalBytes $totalBytes -OutputLines $outLines.Count -OutputBytes (Get-AgentUtf8ByteCount $outText) `
        -LastLinePartial $lastPartial -FirstLineExceedsLimit $false `
        -MaxLines $MaxLines -MaxBytes $MaxBytes)
}
