# HTTP redirect extraction and target resolution.

$script:LastWebFinalUrl = ''

function Get-WebRedirectInfo {
    param($Response = $null, $ErrorRecord = $null)
    $respObj = $null
    if ($null -ne $Response) {
        $respObj = $Response
    }
    elseif ($null -ne $ErrorRecord) {
        try {
            if ($ErrorRecord.Exception -and $ErrorRecord.Exception.Response) {
                $respObj = $ErrorRecord.Exception.Response
            }
            elseif ($ErrorRecord.Exception -and $ErrorRecord.Exception.InnerException -and $ErrorRecord.Exception.InnerException.Response) {
                $respObj = $ErrorRecord.Exception.InnerException.Response
            }
        }
        catch { return $null }
    }
    if ($null -eq $respObj) { return $null }
    $code = 0
    try {
        if ($null -ne $respObj.StatusCode) {
            $code = [int]$respObj.StatusCode
        }
    }
    catch { return $null }
    if ($code -notin @(301, 302, 303, 307, 308)) { return $null }

    $locStr = ''
    $headerSources = @()
    try {
        if ($null -ne $respObj.Headers) { $headerSources += ,$respObj.Headers }
    }
    catch {}
    try {
        if ($null -ne $respObj.BaseResponse -and $null -ne $respObj.BaseResponse.Headers) {
            $headerSources += ,$respObj.BaseResponse.Headers
        }
    }
    catch {}

    foreach ($headers in $headerSources) {
        if ($locStr) { break }
        if ($null -eq $headers) { continue }
        $rawLoc = $null
        try {
            if ($headers -is [hashtable]) {
                foreach ($k in $headers.Keys) {
                    if ([string]$k -ieq 'Location') {
                        $rawLoc = $headers[$k]
                        break
                    }
                }
            }
            else {
                try {
                    if ($null -ne $headers.Location) { $rawLoc = $headers.Location }
                }
                catch {}
                if ($null -eq $rawLoc) {
                    try {
                        $directLoc = $headers['Location']
                        if ($null -ne $directLoc) { $rawLoc = $directLoc }
                    }
                    catch {}
                }
                if ($null -eq $rawLoc) {
                    foreach ($entry in $headers) {
                        if ($null -ne $entry -and $entry.Key -is [string] -and $entry.Key -ieq 'Location') {
                            $rawLoc = $entry.Value
                            break
                        }
                    }
                }
            }
        }
        catch {}
        if ($null -ne $rawLoc) {
            if ($rawLoc -is [string] -or $rawLoc -is [uri]) {
                $locStr = ([string]$rawLoc).Trim()
            }
            else {
                $firstLoc = @($rawLoc) | Select-Object -First 1
                if ($null -ne $firstLoc) { $locStr = ([string]$firstLoc).Trim() }
            }
        }
    }
    return @{
        status_code = $code
        location = $locStr
    }
}

function Resolve-SafeWebRedirectUrl {
    param(
        [string]$BaseUrl,
        [AllowEmptyString()][string]$Location,
        [int]$StatusCode = 302
    )
    $null = Test-SafeWebUrl -Url $BaseUrl
    $baseUri = [uri]$BaseUrl
    $loc = if ($null -ne $Location) { $Location.Trim() } else { '' }
    if (-not $loc) {
        throw "Redirect response (HTTP $StatusCode) is missing a Location header."
    }
    if ($loc.Contains('\') -or ($loc -match '[\s\x00-\x1F\x7F]')) {
        throw 'Redirect Location contains invalid characters.'
    }
    $origin = $baseUri.Scheme + '://' + $baseUri.Authority
    $candidate = ''
    if ($loc -match '^[A-Za-z][A-Za-z0-9+.-]*:') {
        if ($loc -notmatch '^https?://[^/]') {
            throw 'Redirect Location must be a valid http:// or https:// URL.'
        }
        $candidate = $loc
    }
    elseif ($loc.StartsWith('//')) {
        if ($loc.StartsWith('///') -or $loc.Length -le 2) {
            throw 'Redirect Location is malformed.'
        }
        $candidate = $baseUri.Scheme + ':' + $loc
    }
    elseif ($loc.StartsWith('/')) {
        $candidate = $origin + $loc
    }
    elseif ($loc.StartsWith('?')) {
        $candidate = $origin + $baseUri.AbsolutePath + $loc
    }
    elseif ($loc.StartsWith('#')) {
        $candidate = $origin + $baseUri.AbsolutePath + $baseUri.Query + $loc
    }
    else {
        $basePath = $baseUri.AbsolutePath
        $lastSlash = $basePath.LastIndexOf('/')
        $baseDir = if ($lastSlash -ge 0) { $basePath.Substring(0, $lastSlash + 1) } else { '/' }
        $candidate = $origin + $baseDir + $loc
    }
    $null = Test-SafeWebUrl -Url $candidate
    $targetUri = $null
    try {
        $targetUri = [uri]$candidate
    }
    catch {
        throw 'Redirect Location could not be parsed as a valid URL.'
    }
    if (-not $targetUri.IsAbsoluteUri -or $targetUri.Scheme -notin @('http', 'https') -or -not $targetUri.Host) {
        throw 'Redirect Location must resolve to a valid http:// or https:// URL.'
    }
    if ($baseUri.Scheme -ieq 'https' -and $targetUri.Scheme -ine 'https') {
        throw "Blocked insecure redirect downgrade from https to $($targetUri.Scheme)."
    }
    $resolvedUrl = $targetUri.AbsoluteUri
    $null = Test-SafeWebUrl -Url $resolvedUrl
    return $resolvedUrl
}
