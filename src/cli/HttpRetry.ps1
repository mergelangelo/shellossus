# Transport defaults and Retry-After parsing.

$script:LastHttpRetryAfterSec = $null
$script:LastHttpStreamedContent = $false
$script:LastHttpStreamedReasoning = $false
$script:PersistentHttpWorker = $null
$script:DisablePersistentHttpWorker = $false

function ConvertFrom-AgentRetryAfterValue {
    param($Value)
    if ($null -eq $Value -or $Value -is [bool]) { return $null }
    if ($Value -is [timespan]) {
        $totalSec = $Value.TotalSeconds
        if ($totalSec -le 1) { return 1 }
        if ($totalSec -ge 86400) { return 86400 }
        $intSec = [int]$totalSec
        if ($totalSec -gt $intSec) { $intSec++ }
        return $intSec
    }
    if ($Value -is [datetime]) {
        $diffSec = ($Value.ToUniversalTime() - [datetime]::UtcNow).TotalSeconds
        if ($diffSec -le 1) { return 1 }
        if ($diffSec -ge 86400) { return 86400 }
        $intSec = [int]$diffSec
        if ($diffSec -gt $intSec) { $intSec++ }
        return $intSec
    }
    if ($Value -is [int] -or $Value -is [long]) {
        if ([long]$Value -lt 0) { return $null }
        if ([long]$Value -lt 1) { return 1 }
        if ([long]$Value -ge 86400) { return 86400 }
        return [int]$Value
    }
    $s = ([string]$Value).Trim()
    if (-not $s) { return $null }
    if ($s -match '^[0-9]+\s*,') {
        $s = ($s -split ',')[0].Trim()
    }
    if ($s -match '^[0-9]+$') {
        if ($s.Length -gt 5) {
            $trimmedZeros = $s.TrimStart('0')
            if (-not $trimmedZeros) { return 1 }
            if ($trimmedZeros.Length -gt 5) { return 86400 }
            $s = $trimmedZeros
        }
        $n = [int]$s
        if ($n -lt 1) { return 1 }
        if ($n -ge 86400) { return 86400 }
        return $n
    }
    if ($s -match '^-') { return $null }
    if ($s -match '[A-Za-z]') {
        try {
            $dtUtc = ([datetime]$s).ToUniversalTime()
            $diffSec = ($dtUtc - [datetime]::UtcNow).TotalSeconds
            if ($diffSec -le 1) { return 1 }
            if ($diffSec -ge 86400) { return 86400 }
            $intSec = [int]$diffSec
            if ($diffSec -gt $intSec) { $intSec++ }
            return $intSec
        }
        catch { return $null }
    }
    return $null
}

function Get-AgentRetryAfterSeconds {
    param($ErrorRecord)
    if ($null -eq $ErrorRecord) { return $null }
    $resp = $null
    try {
        if ($ErrorRecord.Exception -and $ErrorRecord.Exception.Response) {
            $resp = $ErrorRecord.Exception.Response
        }
        elseif ($ErrorRecord.Exception -and $ErrorRecord.Exception.InnerException -and $ErrorRecord.Exception.InnerException.Response) {
            $resp = $ErrorRecord.Exception.InnerException.Response
        }
    }
    catch { return $null }
    if ($null -eq $resp) { return $null }
    $headers = $null
    try { $headers = $resp.Headers } catch { return $null }
    if ($null -eq $headers) { return $null }
    try {
        if ($headers -is [hashtable]) {
            foreach ($k in $headers.Keys) {
                if ([string]$k -ieq 'Retry-After') {
                    return (ConvertFrom-AgentRetryAfterValue -Value $headers[$k])
                }
            }
            return $null
        }
        try {
            if ($null -ne $headers.RetryAfter) {
                if ($null -ne $headers.RetryAfter.Delta) {
                    return (ConvertFrom-AgentRetryAfterValue -Value $headers.RetryAfter.Delta)
                }
                if ($null -ne $headers.RetryAfter.Date) {
                    return (ConvertFrom-AgentRetryAfterValue -Value $headers.RetryAfter.Date.UtcDateTime)
                }
            }
        }
        catch {}
        try {
            $directVal = $headers['Retry-After']
            if ($null -ne $directVal) {
                if ($directVal -isnot [string] -and $directVal -isnot [timespan] -and $directVal -isnot [datetime] -and $directVal -isnot [int] -and $directVal -isnot [long]) {
                    $directVal = @($directVal) | Select-Object -First 1
                }
                if ($null -ne $directVal) {
                    return (ConvertFrom-AgentRetryAfterValue -Value $directVal)
                }
            }
        }
        catch {}
        foreach ($entry in $headers) {
            if ($null -ne $entry -and $entry.Key -is [string] -and $entry.Key -ieq 'Retry-After') {
                $firstVal = @($entry.Value) | Select-Object -First 1
                if ($null -ne $firstVal) {
                    return (ConvertFrom-AgentRetryAfterValue -Value $firstVal)
                }
            }
        }
    }
    catch {}
    return $null
}
