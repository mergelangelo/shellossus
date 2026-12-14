# Newline conversion, encoding detection and byte-verified editable snapshots.

function ConvertTo-ExistingLineEndings {
    param([string]$Content, [string]$Original)
    if ($Original.Contains("`r`n")) {
        return $Content.Replace("`r`n", "`n").Replace("`n", "`r`n")
    }
    if ($Original.Contains("`n")) { return $Content.Replace("`r`n", "`n") }
    # Empty and single-line files do not establish a newline convention.
    return $Content
}

function Get-AgentEditableEncoding {
    param([string]$Path)
    $header = if ($PSVersionTable.PSVersion.Major -lt 6) {
        Get-Content -LiteralPath $Path -Encoding Byte -TotalCount 4 -ErrorAction Stop
    }
    else {
        Get-Content -LiteralPath $Path -AsByteStream -TotalCount 4 -ErrorAction Stop
    }
    switch -Regex ($header -join ' ') {
        '^(255 254 0 0|0 0 254 255)$' { throw 'Unsupported file encoding. UTF-32 is not supported.' }
        '^239 187 191( |$)' { return 'utf8BOM' }
        '^255 254( |$)' { return 'Unicode' }
        '^254 255( |$)' { return 'BigEndianUnicode' }
        default { return 'utf8NoBOM' }
    }
}

function Set-AgentEditableContent {
    param([string]$Path, [AllowEmptyString()][string]$Text, [string]$Encoding)
    if ($Encoding -eq 'utf8NoBOM') {
        Set-AgentUtf8Content -LiteralPath $Path -Value $Text
        return
    }
    if ($Encoding -eq 'utf8BOM' -and $PSVersionTable.PSVersion.Major -lt 6) {
        $Encoding = 'UTF8'
    }
    Set-Content -LiteralPath $Path -Value $Text -Encoding $Encoding -NoNewline -ErrorAction Stop
}

function Read-AgentEditableFile {
    param([string]$Path)
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($item.PSIsContainer -or $item.Length -gt 1MB) { throw 'Expected a text file up to 1 MiB.' }
    $snapshot = New-AgentTempFile
    try {
        Copy-Item -LiteralPath $Path -Destination $snapshot.FullName -Force -ErrorAction Stop
        if ((Get-Item -LiteralPath $snapshot.FullName -ErrorAction Stop).Length -gt 1MB) { throw 'Expected a text file up to 1 MiB.' }
        $encoding = Get-AgentEditableEncoding -Path $snapshot.FullName
        $hash = Read-AgentUndoContent -Path $snapshot.FullName -Hash
        $text = Read-AgentUndoContent -Path $snapshot.FullName
        if ($text -match '\x00') { throw 'Binary content is not supported.' }
        # Re-encoding a single snapshot detects any lossy decoding, including replacement characters.
        Set-AgentEditableContent -Path $snapshot.FullName -Text $text -Encoding $encoding
        if ((Read-AgentUndoContent -Path $snapshot.FullName -Hash) -cne $hash) {
            throw 'Invalid or unsupported file encoding. Expected UTF-8 or BOM-marked UTF-16.'
        }
        $unixMode = if ($env:OS -ne 'Windows_NT') { $item.UnixFileMode } else { $null }
        return @{ text = $text; encoding = $encoding; hash = $hash; unix_mode = $unixMode }
    }
    finally {
        Remove-Item -LiteralPath $snapshot.FullName -Force -ErrorAction SilentlyContinue
    }
}

function Test-AgentEditableFileUnchanged {
    param([string]$Path, $OriginalFile)
    if ($null -ne $OriginalFile.unix_mode -and
        $OriginalFile.unix_mode -ne (Get-Item -LiteralPath $Path -Force -ErrorAction Stop).UnixFileMode) {
        return $false
    }
    return ((Read-AgentUndoContent -Path $Path -Hash) -ceq $OriginalFile.hash)
}
