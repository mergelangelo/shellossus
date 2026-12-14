# Configuration, API credentials, private storage and endpoint validation.

$script:AgentVersion = '0.10.0'
$script:RegisteredSkills = @{}

function Read-AgentConfig {
    param([string]$Path)
    $config = @{}
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $config }
    $lineNumber = 0
    foreach ($line in @(Get-Content -LiteralPath $Path -Encoding UTF8 -ErrorAction Stop)) {
        $lineNumber++
        $trimmed = $line.Trim()
        if (-not $trimmed -or $trimmed.StartsWith('#')) { continue }
        if ($trimmed -notmatch '^(SHELLOSSUS_(?:BASE_URL|MODEL|API_KEY|WORKSPACE|CONTEXT_WINDOW|COMPACT_THRESHOLD|REQUEST_TIMEOUT_SEC|STREAM|THEME|SEARCH_URL|AUTH_HEADER|MAX_TOKENS|TEMPERATURE|EXTRA_HEADERS))\s*=(.*)$') {
            throw "Invalid config entry at line $lineNumber. Expected a supported SHELLOSSUS_* key=value."
        }
        $normalizedKey = $Matches[1].ToUpper()
        $value = $Matches[2].Trim()
        if ($value.Length -ge 2 -and (($value.StartsWith('"') -and $value.EndsWith('"')) -or ($value.StartsWith("'") -and $value.EndsWith("'")))) {
            $value = $value.Substring(1, $value.Length - 2)
        }
        # Values are data. Never evaluate config as PowerShell code.
        $config[$normalizedKey] = $value
    }
    return $config
}

function Test-AgentPrivateWindowsAcl {
    param([string]$Path)
    $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    if ($acl.Sddl -notmatch '^O:(?<owner>[^:]+)G:[^:]+D:(?<dacl>[^:]+)(?:S:.*)?$') { return $false }
    $principals = @($Matches.owner)
    $dacl = $Matches.dacl
    if ($dacl -notmatch '^(?:P|AI|AR)*(?<rules>(?:\([^()]+\))+)$') { return $false }
    foreach ($rule in ($Matches.rules.Trim('(', ')') -split '\)\(')) {
        $parts = $rule -split ';'
        if ($parts.Count -ne 6 -or $parts[0] -notin @('A', 'D')) { return $false }
        # Inherit-only rules do not grant access to this object. The file is checked separately.
        if ($parts[0] -eq 'A' -and $parts[1] -notmatch 'IO') { $principals += $parts[5] }
    }
    $privileged = @('SY', 'BA', 'S-1-5-18', 'S-1-5-32-544')
    $accounts = @($principals | Where-Object { $_ -notin $privileged } | Select-Object -Unique)
    if ($accounts.Count -eq 0) { return $true }

    # An elevated process can create Administrators-owned files with a separate
    # ACE for its user. Compare that ACE with the process SID, not the owner.
    $identity = Invoke-CimMethod -Query "SELECT * FROM Win32_Process WHERE ProcessId = $PID" -MethodName GetOwnerSid -OperationTimeoutSec 2 -ErrorAction Stop
    if ($identity.ReturnValue -ne 0 -or -not $identity.Sid) { return $false }
    foreach ($account in $accounts) {
        $sid = $account
        if ($account -cmatch '^[A-Z]{2}$') {
            # SDDL can abbreviate an individual SID, for example LA for the local Administrator.
            $descriptor = ConvertFrom-SddlString -Sddl "O:$account" -ErrorAction Stop
            $sid = $descriptor.RawDescriptor.Owner.Value
        }
        if ($sid -ne $identity.Sid) { return $false }
    }
    return $true
}

function Test-AgentConfigPrivacy {
    param([string]$Path, [switch]$ParentOnly)
    try {
        $full = Format-ConfigPath -Path $Path
        if (-not $full -or $full -match '^[\\/]{2}' -or (Test-PathHasReparsePoint -Path $full)) { return $false }
        $parent = Get-Item -LiteralPath (Split-Path $full -Parent) -Force -ErrorAction Stop
        if (-not $parent.PSIsContainer) { return $false }
        if (-not $ParentOnly) {
            $file = Get-Item -LiteralPath $full -Force -ErrorAction Stop
            if ($file.PSIsContainer -or ($file.Attributes -band 1024)) { return $false }
        }
        if ($env:OS -eq 'Windows_NT') {
            if ($parent.PSDrive.DisplayRoot -match '^[\\/]{2}') { return $false }
            return ((Test-AgentPrivateWindowsAcl -Path $parent.FullName) -and ($ParentOnly -or (Test-AgentPrivateWindowsAcl -Path $file.FullName)))
        }
        if ($null -eq $parent.UnixFileMode -or $parent.User -cne [Environment]::UserName -or ([int]$parent.UnixFileMode -band 18)) {
            return $false
        }
        # Parent directories must not be replaceable by another user.
        $ancestorPath = Split-Path $parent.FullName -Parent
        while ($ancestorPath) {
            $ancestor = Get-Item -LiteralPath $ancestorPath -Force -ErrorAction Stop
            if ($null -eq $ancestor.UnixFileMode -or
                ($ancestor.User -cne [Environment]::UserName -and $ancestor.UnixStat.UserId -ne 0) -or
                (([int]$ancestor.UnixFileMode -band 18) -and -not ($ancestor.UnixStat.UserId -eq 0 -and $ancestor.UnixStat.IsSticky))) {
                return $false
            }
            $ancestorPath = Split-Path $ancestor.FullName -Parent
        }
        return ($ParentOnly -or ($null -ne $file.UnixFileMode -and $file.User -ceq [Environment]::UserName -and
            -not ([int]$file.UnixFileMode -band 63) -and $file.UnixStat.HardlinkCount -eq 1))
    }
    catch { return $false }
}

function Get-AgentConfiguredApiKey {
    param($Config)
    if ($env:SHELLOSSUS_API_KEY) { return $env:SHELLOSSUS_API_KEY }
    return $Config.SHELLOSSUS_API_KEY
}

function Read-AgentApiKey {
    param([string]$Prompt = 'API key')
    $secret = $null
    try {
        $secret = Read-Host -Prompt (Format-TuiText $Prompt) -AsSecureString -ErrorAction Stop
        if (-not $secret -or $secret.Length -eq 0) { return '' }
        return ([pscredential]::new('shellossus', $secret)).GetNetworkCredential().Password
    }
    catch { throw 'Hidden key input is unavailable. Set SHELLOSSUS_API_KEY in the environment.' }
    finally {
        if ($secret -is [securestring]) { $secret.Dispose() }
    }
}

function Test-AgentConfigHasSecrets {
    param($Config)
    if ($null -eq $Config) { return $false }
    $apiKeyVal = if ($Config -is [hashtable]) { $Config['SHELLOSSUS_API_KEY'] } else { $Config.SHELLOSSUS_API_KEY }
    if ($apiKeyVal) { return $true }
    $ehVal = if ($Config -is [hashtable]) {
        if ($Config.ContainsKey('SHELLOSSUS_EXTRA_HEADERS')) { $Config['SHELLOSSUS_EXTRA_HEADERS'] } else { $null }
    }
    else {
        $Config.SHELLOSSUS_EXTRA_HEADERS
    }
    if ($ehVal) {
        $ehStr = [string]$ehVal
        if ($ehStr -match '(?i)"[^"]*(?:key|token|secret|auth|pass|cookie|cred)[^"]*"\s*:\s*"[^"]{6,}"') {
            return $true
        }
    }
    return $false
}

function Save-AgentConfig {
    param([string]$Path, $Config)
    $lines = @('# shellossus settings. Contains an API key: do not commit or share.')
    foreach ($key in @('SHELLOSSUS_BASE_URL', 'SHELLOSSUS_MODEL', 'SHELLOSSUS_API_KEY', 'SHELLOSSUS_WORKSPACE')) {
        $value = [string]$Config[$key]
        if ($value -match "[`r`n]") { throw 'Config values must be single-line.' }
        # Quotes preserve paths, # and = without interpreting backslashes.
        if ($value.Contains('"')) { throw 'Config values cannot contain double quotes.' }
        $lines += $key + '="' + $value + '"'
    }
    foreach ($optKey in @('SHELLOSSUS_CONTEXT_WINDOW', 'SHELLOSSUS_COMPACT_THRESHOLD', 'SHELLOSSUS_REQUEST_TIMEOUT_SEC', 'SHELLOSSUS_STREAM', 'SHELLOSSUS_THEME', 'SHELLOSSUS_SEARCH_URL', 'SHELLOSSUS_AUTH_HEADER', 'SHELLOSSUS_MAX_TOKENS', 'SHELLOSSUS_TEMPERATURE', 'SHELLOSSUS_EXTRA_HEADERS')) {
        if ($Config.ContainsKey($optKey) -and $null -ne $Config[$optKey] -and ([string]$Config[$optKey]).Length -gt 0) {
            $optVal = [string]$Config[$optKey]
            if ($optVal -match "[`r`n]") { throw 'Invalid optional config value.' }
            if ($optKey -eq 'SHELLOSSUS_EXTRA_HEADERS' -and $optVal.StartsWith('{') -and $optVal.EndsWith('}')) {
                $lines += $optKey + '=' + $optVal
            }
            elseif ($optKey -eq 'SHELLOSSUS_EXTRA_HEADERS' -and $optVal.Contains('"')) {
                if ($optVal.Contains("'")) { throw 'Invalid optional config value.' }
                $lines += $optKey + "='" + $optVal + "'"
            }
            else {
                if ($optVal.Contains('"')) { throw 'Invalid optional config value.' }
                $lines += $optKey + '="' + $optVal + '"'
            }
        }
    }
    $hasSecrets = Test-AgentConfigHasSecrets -Config $Config
    $Path = Format-ConfigPath -Path $Path
    if ($hasSecrets -and ($Path -match '^[\\/]{2}' -or (Test-PathHasReparsePoint -Path $Path))) {
        throw 'Choose a local config path without reparse points or use SHELLOSSUS_API_KEY from the environment.'
    }
    $parent = Split-Path $Path -Parent
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -ErrorAction Stop | Out-Null }
    if (-not $hasSecrets) {
        Set-Content -LiteralPath $Path -Value $lines -Encoding UTF8 -ErrorAction Stop
        return
    }

    $privacyError = 'Cannot verify private API key storage. Choose a private -ConfigPath or use SHELLOSSUS_API_KEY from the environment.'
    if (-not (Test-AgentConfigPrivacy -Path $Path -ParentOnly) -or (Test-Path -LiteralPath $Path -PathType Container)) {
        throw $privacyError
    }
    $stagePath = Join-Path $parent ('.config-' + $PID + '-' + (Get-Random -Minimum 10000000 -Maximum 99999999) + '.tmp')
    $stage = New-Item -ItemType File -Path $stagePath -ErrorAction Stop
    try {
        if ($env:OS -ne 'Windows_NT') {
            try { Set-ItemProperty -LiteralPath $stage.FullName -Name UnixFileMode -Value 384 -ErrorAction Stop }
            catch { throw $privacyError }
        }
        if (-not (Test-AgentConfigPrivacy -Path $stage.FullName)) { throw $privacyError }
        Set-Content -LiteralPath $stage.FullName -Value $lines -Encoding UTF8 -ErrorAction Stop
        if (-not (Test-AgentConfigPrivacy -Path $stage.FullName) -or (Test-PathHasReparsePoint -Path $Path) -or (Test-Path -LiteralPath $Path -PathType Container)) {
            throw $privacyError
        }
        Move-Item -LiteralPath $stage.FullName -Destination $Path -Force -ErrorAction Stop
    }
    finally {
        Remove-Item -LiteralPath $stage.FullName -Force -ErrorAction SilentlyContinue
    }
}

function Get-AgentUserRoot {
    if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
}

function Test-IsLoopbackHost {
    param([string]$HostName)
    if (-not $HostName) { return $false }
    $h = ($HostName -replace '^\[|\]$', '').Trim().ToLower()
    return ($h -eq 'localhost' -or $h -eq '127.0.0.1' -or $h -match '^(?:::1|(?:0{1,4}:){7}0{0,3}1)$')
}

function Test-ValidAgentBaseUrl {
    param([string]$Url)
    if (-not $Url -or ($Url -notmatch '^https?://[^\s]+$')) { return $false }
    try {
        $uri = [uri]$Url
        if (-not $uri.IsAbsoluteUri -or -not $uri.Host -or $uri.UserInfo -or $uri.Query -or $uri.Fragment) {
            return $false
        }
        if ($uri.AbsolutePath -match '/(?:chat/completions|models)/?$') {
            return $false
        }
        if ($uri.Scheme -ieq 'https') {
            return $true
        }
        if ($uri.Scheme -ieq 'http') {
            if (Test-IsLoopbackHost -HostName $uri.Host) {
                return $true
            }
        }
    }
    catch {}
    return $false
}

function Test-IsLoopbackBaseUrl {
    param([string]$Url)
    if (-not (Test-ValidAgentBaseUrl -Url $Url)) { return $false }
    try {
        $uri = [uri]$Url
        return (Test-IsLoopbackHost -HostName $uri.Host)
    }
    catch {
        return $false
    }
}

function Update-AgentConfigOptionalKey {
    param([string]$Path, [string]$Key, [string]$Value)
    if (-not $Path -or -not $Key) { return $false }
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    $cfg = @{}
    try {
        $cfg = Read-AgentConfig -Path $Path
        if (-not $cfg -or $cfg.Count -eq 0) { return $false }
        $cfg[$Key] = $Value
        Save-AgentConfig -Path $Path -Config $cfg
        return $true
    }
    catch {
        return $false
    }
    finally {
        if ($cfg) { $cfg.Clear() }
    }
}

function Format-ConfigPath {
    param([string]$Path)
    if (-not $Path) { return '' }
    if ($Path -match '^[\\/]{2}') { return $Path }
    if (Test-Path -LiteralPath $Path) { return (Get-Item -LiteralPath $Path -Force).FullName }
    $segments = @()
    $curr = $Path
    for ($depth = 0; $depth -lt 64; $depth++) {
        if (-not $curr) { break }
        $leaf = Split-Path $curr -Leaf
        $parent = Split-Path $curr -Parent
        if ($leaf -and $leaf -ne '.') {
            $segments = @($leaf) + $segments
        }
        if (-not $parent) {
            if ($curr -notmatch '^([a-zA-Z]:[/\\]?|[/\\])$') { $curr = '.' }
            break
        }
        if ($parent -ieq $curr) { break }
        $curr = $parent
        while ((Split-Path $curr -Leaf) -eq '.') {
            $nextParent = Split-Path $curr -Parent
            if (-not $nextParent -or $nextParent -ieq $curr) {
                $curr = '.'
                break
            }
            $curr = $nextParent
        }
        if (Test-Path -LiteralPath $curr) { break }
    }
    $basePath = if ($curr -and (Test-Path -LiteralPath $curr)) {
        (Get-Item -LiteralPath $curr -Force).FullName
    }
    elseif ($curr -match '^[a-zA-Z]:[/\\]?$') {
        $curr
    }
    else {
        (Get-Item -LiteralPath (Get-Location).Path -Force).FullName
    }
    foreach ($seg in $segments) {
        $basePath = Join-Path $basePath $seg
    }
    return $basePath
}
