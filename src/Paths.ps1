# Error formatting, secret-file guards, workspace resolution, reparse checks and UTF-8 staging.

function Format-AgentError {
    param($ErrorRecord)
    $msg = $ErrorRecord.Exception.Message
    $details = $null
    if ($ErrorRecord.ErrorDetails -and $ErrorRecord.ErrorDetails.Message) {
        $details = $ErrorRecord.ErrorDetails.Message.Trim()
    }
    if ($details) {
        if ($details.Length -le 16KB -and (Get-AgentUtf8ByteCount $details) -le 16KB) {
            try {
                $parsed = $details | ConvertFrom-Json -ErrorAction Stop
                if ($parsed.error -and $parsed.error.message) { $details = [string]$parsed.error.message }
            }
            catch {}
        }
        if ($details.Length -gt 300) { $details = $details.Substring(0, 300) + '...' }
        return ($msg + ' (' + $details + ')')
    }
    return $msg
}

function Format-PreviewText {
    param([string]$Text)
    return ($Text -replace '[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]', '?')
}

function Format-TuiText {
    param([string]$Text, [switch]$Multiline)
    $clean = Format-PreviewText $Text
    if ($Multiline) { return ($clean -replace '\r\n', "`n" -replace '[\r\u2028\u2029]', '?' -replace '\t', '    ') }
    return ($clean -replace '\r\n|\n', '\n' -replace '\r', '\r' -replace '\t', '\t' -replace '[\u2028\u2029]', '?')
}

function Test-IsSecretFile {
    param($Item)
    if ($Item.PSIsContainer) { return $false }
    $cleanName = ($Item.Name -replace ':.*$', '').TrimEnd('.', ' ')
    $cleanFull = ($Item.FullName -replace '(?<!^[a-zA-Z]):.*$', '').TrimEnd('.', ' ')
    return ($cleanName -eq '.env' -or ($cleanName -like '.env.*' -and $cleanName -ne '.env.example') -or $cleanFull -eq $script:AgentConfigPath)
}

function Test-ValidPathSegment {
    param([string]$Segment, [ValidateSet('Directory','File')][string]$Kind)
    $invalid = (-not $Segment -or $Segment -eq '.' -or $Segment -eq '..' -or $Segment -match '[<>:"/\\|?*\x00-\x1f]' -or $Segment -match '[. ]$')
    $reserved = $Segment -match '^(?i:CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(?:\.|$)'
    if ($Kind -eq 'Directory') {
        if ($invalid -or $reserved) { throw 'Invalid directory name.' }
        return
    }
    if ($invalid) { throw 'Invalid file name.' }
    if ($reserved) { throw 'Reserved file name.' }
}

function Resolve-ExistingPathAncestor {
    param([string]$Root, [string]$RelativePath)
    $missingNames = @()
    $currRel = $RelativePath
    while ($currRel) {
        $probeCand = if ($currRel -match '^([a-zA-Z]:[/\\]|[/\\])') { $currRel } else { Join-Path $Root $currRel }
        if ($null -ne (Get-Item -LiteralPath $probeCand -Force -ErrorAction SilentlyContinue)) { break }
        $seg = Split-Path $currRel -Leaf
        Test-ValidPathSegment -Segment $seg -Kind Directory
        $missingNames = @($seg) + @($missingNames)
        $nextParent = Split-Path $currRel -Parent
        if (-not $nextParent -or $nextParent -eq $currRel) {
            $currRel = ''
            break
        }
        $currRel = $nextParent
    }
    $existingRel = if ($currRel) { $currRel } else { '.' }
    $existing = Resolve-AgentPath -Root $Root -RelativePath $existingRel
    return @{
        existing = $existing
        missing_names = @($missingNames)
    }
}

function Resolve-AgentWriteTarget {
    param([string]$Root, [string]$RelativePath)
    if ($RelativePath -match '[/\\]$') { throw 'Invalid file name.' }
    if (($RelativePath -replace '^[a-zA-Z]:(?=[/\\]|$)', '').Contains(':')) { throw 'Invalid path syntax.' }
    $rawParent = Split-Path $RelativePath -Parent
    $parentRel = if ($rawParent) { $rawParent } else { '.' }
    $ancestor = Resolve-ExistingPathAncestor -Root $Root -RelativePath $parentRel
    if (-not (Get-Item -LiteralPath $ancestor.existing -Force).PSIsContainer) { throw 'Parent must be a directory.' }
    $leaf = Split-Path $RelativePath -Leaf
    Test-ValidPathSegment -Segment $leaf -Kind File
    $parent = [string]$ancestor.existing
    $dirsToCreate = @()
    foreach ($dirName in @($ancestor.missing_names)) {
        $parent = Join-Path $parent $dirName
        $dirsToCreate += $parent
    }
    $fullPath = Join-Path $parent $leaf
    $cleanLeaf = ($leaf -replace ':.*$', '').TrimEnd('.', ' ')
    if ($cleanLeaf -eq '.env' -or ($cleanLeaf -like '.env.*' -and $cleanLeaf -ne '.env.example') -or $fullPath -eq $script:AgentConfigPath) {
        throw 'Agent tools cannot write credential configuration files.'
    }
    $exists = $false
    if ($null -ne (Get-Item -LiteralPath $fullPath -Force -ErrorAction SilentlyContinue)) {
        $fullPath = Resolve-AgentPath -Root $Root -RelativePath $RelativePath
        $exists = $true
    }
    return @{
        full_path = [string]$fullPath
        parent = [string]$parent
        leaf = [string]$leaf
        dirs_to_create = @($dirsToCreate)
        exists = $exists
    }
}

function Test-AgentPathWithinRoot {
    param([string]$RootPath, [string]$TargetPath)
    $isWin = ($env:OS -eq 'Windows_NT')
    $isWinDrivePath = $isWin -and ($RootPath -match '^[a-zA-Z]:[/\\]')
    $prefix = if ($isWin) { $RootPath.TrimEnd('\').TrimEnd('/') } else { $RootPath.TrimEnd('/') }
    $targetNorm = if ($isWin) { $TargetPath.TrimEnd('\').TrimEnd('/') } else { $TargetPath.TrimEnd('/') }
    if ($isWinDrivePath) {
        if ($targetNorm -ieq $prefix) { return $true }
        if ($TargetPath.StartsWith($prefix + '/', [StringComparison]::OrdinalIgnoreCase)) { return $true }
        if ($TargetPath.StartsWith($prefix + '\', [StringComparison]::OrdinalIgnoreCase)) { return $true }
        return $false
    }
    if ($targetNorm -ceq $prefix) { return $true }
    if ($TargetPath.StartsWith($prefix + '/', [StringComparison]::Ordinal)) { return $true }
    if ($isWin -and $TargetPath.StartsWith($prefix + '\', [StringComparison]::Ordinal)) { return $true }
    return $false
}

function Get-WorkspaceRelativePath {
    param([string]$Root, [string]$FullPath)
    $rootFull = if ($Root -and (Test-Path -LiteralPath $Root)) { (Get-Item -LiteralPath $Root -Force).FullName } else { $Root }
    $resolvedFull = if ($FullPath -and (Test-Path -LiteralPath $FullPath)) { (Get-Item -LiteralPath $FullPath -Force).FullName } else { $FullPath }
    $isWin = ($env:OS -eq 'Windows_NT')
    $isWinDrivePath = $isWin -and ($rootFull -match '^[a-zA-Z]:[/\\]')
    $rootNorm = if ($isWin) { $rootFull.TrimEnd('\').TrimEnd('/') } else { $rootFull.TrimEnd('/') }
    $fullNorm = if ($isWin) { $resolvedFull.TrimEnd('\').TrimEnd('/') } else { $resolvedFull.TrimEnd('/') }
    if ($isWinDrivePath) {
        if ($fullNorm -ieq $rootNorm) { return '.' }
        if ($resolvedFull.StartsWith($rootNorm + '\', [StringComparison]::OrdinalIgnoreCase) -or
            $resolvedFull.StartsWith($rootNorm + '/', [StringComparison]::OrdinalIgnoreCase)) {
            return $resolvedFull.Substring($rootNorm.Length + 1).Replace('\', '/')
        }
        return $FullPath
    }
    if ($fullNorm -ceq $rootNorm) { return '.' }
    if ($resolvedFull.StartsWith($rootNorm + '/', [StringComparison]::Ordinal) -or
        ($isWin -and $resolvedFull.StartsWith($rootNorm + '\', [StringComparison]::Ordinal))) {
        return $resolvedFull.Substring($rootNorm.Length + 1).Replace('\', '/')
    }
    return $FullPath
}

function Test-PathHasReparsePoint {
    param([string]$Path, [string]$StopAt = '')
    if (-not $Path) { return $false }
    $stopNorm = ''
    if ($StopAt) {
        $stopItem = Get-Item -LiteralPath $StopAt -Force -ErrorAction SilentlyContinue
        if ($null -ne $stopItem) { $stopNorm = $stopItem.FullName.Replace('\', '/').TrimEnd('/') }
        if (-not $stopNorm) {
            $stopNorm = $StopAt.Replace('\', '/').TrimEnd('/')
        }
    }
    $curr = $Path
    while ($curr) {
        $currNorm = $curr.Replace('\', '/').TrimEnd('/')
        $item = Get-Item -LiteralPath $curr -Force -ErrorAction SilentlyContinue
        if ($null -ne $item) {
            if (($item.Attributes -band 1024) -ne 0) { return $true }
            if ($stopNorm -and ($item.FullName.Replace('\', '/').TrimEnd('/') -ieq $stopNorm)) { break }
        }
        if ($stopNorm -and ($currNorm -ieq $stopNorm)) { break }
        $parent = Split-Path $curr -Parent
        if (-not $parent -or ($parent -ieq $curr)) { break }
        $curr = $parent
    }
    return $false
}

function New-AgentTempFile {
    $baseTmp = if ($env:TEMP) { $env:TEMP } elseif ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TMP) { $env:TMP } else { '/tmp' }
    if (-not (Test-Path -LiteralPath $baseTmp)) {
        New-Item -ItemType Directory -Path $baseTmp -Force -ErrorAction Stop | Out-Null
    }
    for ($attempt = 0; $attempt -lt 20; $attempt++) {
        $r1 = Get-Random -Minimum 100000 -Maximum 999999
        $r2 = Get-Random -Minimum 100000 -Maximum 999999
        $cand = Join-Path $baseTmp ("shellossus-$PID-$r1-$r2.tmp")
        if (-not (Test-Path -LiteralPath $cand)) {
            return (New-Item -ItemType File -Path $cand -ErrorAction Stop)
        }
    }
    throw 'Failed to allocate a unique temporary file.'
}

function Set-AgentUtf8Content {
    param(
        [Parameter(Mandatory = $true)][string]$LiteralPath,
        [AllowEmptyString()][string]$Value = ''
    )
    if ($null -eq $Value -or $Value.Length -eq 0) {
        $null = New-Item -ItemType File -Path $LiteralPath -Force -ErrorAction Stop
    }
    elseif ($Value -notmatch '[^\x00-\x7F]') {
        Set-Content -LiteralPath $LiteralPath -Value $Value -Encoding Ascii -NoNewline -ErrorAction Stop
    }
    else {
        Set-Content -LiteralPath $LiteralPath -Value $Value -Encoding UTF8 -NoNewline -ErrorAction Stop
        if ($PSVersionTable.PSVersion.Major -lt 6) {
            $rawBytes = Get-Content -LiteralPath $LiteralPath -Encoding Byte -ReadCount 0 -ErrorAction Stop
            if ($rawBytes -is [array] -and $rawBytes.Count -eq 1 -and $rawBytes[0] -is [array]) {
                $rawBytes = $rawBytes[0]
            }
            if ($null -ne $rawBytes -and $rawBytes.Count -ge 3 -and $rawBytes[0] -eq 239 -and $rawBytes[1] -eq 187 -and $rawBytes[2] -eq 191) {
                if ($rawBytes.Count -eq 3) {
                    $null = New-Item -ItemType File -Path $LiteralPath -Force -ErrorAction Stop
                }
                else {
                    [byte[]]$stripped = $rawBytes[3..($rawBytes.Count - 1)]
                    Set-Content -LiteralPath $LiteralPath -Value $stripped -Encoding Byte -ErrorAction Stop
                }
            }
        }
    }
}

function Resolve-AgentPath {
    param([string]$Root, [string]$RelativePath, [switch]$AllowRegisteredSkill)
    if (-not $RelativePath) { $RelativePath = '.' }
    if (($RelativePath -replace '^[a-zA-Z]:(?=[/\\]|$)', '').Contains(':')) { throw 'Invalid path syntax.' }
    if ($AllowRegisteredSkill -and $script:RegisteredSkills -and $script:RegisteredSkills.Count -gt 0) {
        $skillTarget = $null
        $slash = $RelativePath.Replace('\', '/')
        if ($script:RegisteredSkills.ContainsKey($RelativePath)) {
            $skillTarget = $script:RegisteredSkills[$RelativePath]
        }
        elseif ($script:RegisteredSkills.ContainsKey($slash)) {
            $skillTarget = $script:RegisteredSkills[$slash]
        }
        elseif (Test-Path -LiteralPath $RelativePath) {
            $candFull = (Get-Item -LiteralPath $RelativePath -Force -ErrorAction SilentlyContinue).FullName
            if ($candFull -and $script:RegisteredSkills.ContainsKey($candFull)) {
                $skillTarget = $script:RegisteredSkills[$candFull]
            }
        }
        if ($skillTarget -and (Test-Path -LiteralPath $skillTarget)) {
            $skillItem = Get-Item -LiteralPath $skillTarget -Force -ErrorAction Stop
            if ($skillItem.PSProvider.Name -ne 'FileSystem' -or $skillItem.PSIsContainer) { throw 'Invalid skill file.' }
            if (Test-IsSecretFile $skillItem) { throw 'Agent tools cannot access credential configuration files.' }
            if (Test-PathHasReparsePoint -Path $skillItem.FullName) { throw 'Reparse points are not allowed.' }
            return $skillItem.FullName
        }
    }
    $rootItem = Get-Item -LiteralPath $Root -Force -ErrorAction Stop
    $targetCandidate = if ($RelativePath -match '^([a-zA-Z]:[/\\]|[/\\])') {
        $RelativePath
    }
    else {
        Join-Path $rootItem.FullName $RelativePath
    }
    $item = Get-Item -LiteralPath $targetCandidate -Force -ErrorAction Stop
    if ($item.PSProvider.Name -ne 'FileSystem') { throw 'Only filesystem paths are supported.' }
    if (Test-IsSecretFile $item) {
        throw 'Agent tools cannot access credential configuration files.'
    }
    if (-not (Test-AgentPathWithinRoot -RootPath $rootItem.FullName -TargetPath $item.FullName)) {
        throw 'Path is outside the workspace.'
    }
    # Reject junctions/symlinks, including those in workspace ancestors.
    if (Test-PathHasReparsePoint -Path $item.FullName) { throw 'Reparse points are not allowed.' }
    return $item.FullName
}
