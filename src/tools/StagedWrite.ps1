# Confirmation, staged replacement, journal entries and cleanup.

function Invoke-AgentStagedWrite {
    param(
        [string]$Root,
        [string]$Name,
        $Arguments,
        $originalFile,
        [string]$after,
        [int]$editsApplied,
        [int]$firstChangedLine,
        [string]$parent,
        [string]$leaf,
        [string[]]$dirsToCreate
    )
    $before = $originalFile.text
    if ($after.Length -gt 1MB -or ($null -ne $before -and $before.Length -gt 1MB)) { throw 'File content exceeds 1 MiB limit.' }
    if ($after -match '\x00' -or ($null -ne $before -and $before -match '\x00')) { throw 'Binary content is not supported.' }
    if ($script:OutputMode -ne 'json') {
        Write-Host ''
        Write-UnifiedDiffCard -Path $Arguments.path -ToolName $Name -Before $before -After $after
    }
    if ($script:AgentPermission -in @('AutoEdit', 'Auto')) {
        if ($script:OutputMode -ne 'json') {
            Write-Host ('  ' + $script:Gm.Aqua + $script:Box.Check + ' [auto-approved by ' + $script:AgentPermission + ' mode]' + $script:Gm.Reset)
        }
    }
    else {
        if ($script:OutputMode -eq 'json') {
            return (@{ status = 'cancelled'; message = 'Interactive confirmation is disabled in JSON mode. Use -Permission AutoEdit or Auto to allow file modifications.' } | ConvertTo-Json -Compress)
        }
        $confirmed = $false
        while (-not $confirmed) {
            $promptStr = '  ' + $script:Gm.BoldYellow + $script:Box.Arrow + ' Confirm [y]es, [n]o, [a]ll edits, [d]iff: ' + $script:Gm.Fg
            $choice = Read-TuiConfirmation -PromptText $promptStr -AllowDiff -ActionType 'write'
            if ($choice -eq 'd') {
                Write-Host ''
                Write-UnifiedDiffCard -Path $Arguments.path -ToolName $Name -Before $before -After $after -MaxLines 500
                continue
            }
            if ($choice -eq 'a') {
                $script:AgentPermission = 'AutoEdit'
                Write-Host ('  ' + $script:Gm.Aqua + $script:Box.Check + ' [switched permission to AutoEdit for this session]' + $script:Gm.Reset)
                $confirmed = $true
                break
            }
            if ($choice -eq 'y') {
                $confirmed = $true
                break
            }
            Write-Host ('  ' + $script:Gm.Red + $script:Box.Cross + ' cancelled' + $script:Gm.Reset)
            return (@{ status = 'cancelled'; message = 'User declined. Do not retry without a new user request.' } | ConvertTo-Json -Compress)
        }
    }
    $stageFile = New-AgentTempFile
    $backup = $null
    $backupPath = $null
    $backupRecorded = $false
    $createdDirs = @()
    $writeCommitted = $false
    try {
        $encoding = if ($originalFile) { $originalFile.encoding }
        elseif ($Arguments.path -like '*.ps1' -and $after -match '[^\x00-\x7F]') { 'utf8BOM' }
        else { 'utf8NoBOM' }
        if ($null -ne $originalFile.unix_mode) {
            # Keep staged contents private until verification is complete.
            Set-ItemProperty -LiteralPath $stageFile.FullName -Name UnixFileMode -Value 384 -ErrorAction Stop
        }
        elseif ($originalFile -and $env:OS -ne 'Windows_NT') {
            # Older Unix hosts lack UnixFileMode. Inherit permissions via the file provider.
            $path = Resolve-AgentPath -Root $Root -RelativePath $Arguments.path
            if (-not (Test-AgentEditableFileUnchanged -Path $path -OriginalFile $originalFile)) {
                throw 'File changed during confirmation. No write performed.'
            }
            Copy-Item -LiteralPath $path -Destination $stageFile.FullName -Force -ErrorAction Stop
        }
        Set-AgentEditableContent -Path $stageFile.FullName -Text $after -Encoding $encoding
        if ((Get-Item -LiteralPath $stageFile.FullName -Force -ErrorAction Stop).Length -gt 1MB) {
            throw 'Encoded file exceeds 1 MiB limit. No write performed.'
        }
        $stagedCheck = Read-AgentUndoContent -Path $stageFile.FullName
        if (-not $after.Equals($stagedCheck, [StringComparison]::Ordinal) -or
            (Get-AgentEditableEncoding -Path $stageFile.FullName) -ne $encoding) {
            throw 'Staged file verification failed. No write performed.'
        }
        $afterHash = Read-AgentUndoContent -Path $stageFile.FullName -Hash
        if ($null -ne $before) {
            $path = Resolve-AgentPath -Root $Root -RelativePath $Arguments.path
            if (-not (Test-AgentEditableFileUnchanged -Path $path -OriginalFile $originalFile)) {
                throw 'File changed during confirmation. No write performed.'
            }
            $backup = New-AgentUndoBackup -Path $path -Before $before -BeforeHash $originalFile.hash
            $backupPath = $backup.FullName
            if ($null -ne $originalFile.unix_mode) {
                # Preserve rwx bits only, never grant setuid/setgid to new content.
                $mode = [int]$originalFile.unix_mode -band 511
                Set-ItemProperty -LiteralPath $stageFile.FullName -Name UnixFileMode -Value $mode -ErrorAction Stop
                if ([int](Get-Item -LiteralPath $stageFile.FullName -Force -ErrorAction Stop).UnixFileMode -ne $mode) {
                    throw 'Could not preserve Unix file permissions. No write performed.'
                }
            }
            $path = Resolve-AgentPath -Root $Root -RelativePath $Arguments.path
            if (-not (Test-AgentEditableFileUnchanged -Path $path -OriginalFile $originalFile)) {
                throw 'File changed before replacement. No write performed.'
            }
            if ($script:OutputMode -ne 'json') {
                Write-Host ($script:Gm.Grey1 + 'Backup: ' + (Format-TuiText $backupPath) + $script:Gm.Reset)
            }
            $script:CurrentTurnWrites += @{
                action = 'modified'
                root = $Root
                full_path = $path
                rel_path = $Arguments.path
                backup = $backupPath
                before_content = $before
                after_content = $after
                before_hash = $originalFile.hash
                after_hash = $afterHash
            }
            $backupRecorded = $true
            Move-Item -LiteralPath $stageFile.FullName -Destination $path -Force -ErrorAction Stop
        }
        else {
            $existingAncestor = if ($dirsToCreate.Count -gt 0) { Split-Path -Path ([string]$dirsToCreate[0]) -Parent } else { $parent }
            if (-not $existingAncestor) { $existingAncestor = '.' }
            $existingBase = Resolve-AgentPath -Root $Root -RelativePath $existingAncestor
            if (-not (Get-Item -LiteralPath $existingBase -Force).PSIsContainer) { throw 'Parent must be a directory.' }
            foreach ($dirPath in $dirsToCreate) {
                if (-not (Test-Path -LiteralPath $dirPath)) {
                    New-Item -ItemType Directory -Path $dirPath -ErrorAction Stop | Out-Null
                    $createdDirs = @($dirPath) + $createdDirs
                }
            }
            $parent = Resolve-AgentPath -Root $Root -RelativePath (Split-Path $Arguments.path -Parent)
            $path = Join-Path $parent $leaf
            if ($null -ne (Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue)) { throw 'File was created during confirmation. No write performed.' }
            Move-Item -LiteralPath $stageFile.FullName -Destination $path -Force -ErrorAction Stop
            $writeCommitted = $true
            $script:CurrentTurnWrites += @{
                action = 'created'
                root = $Root
                full_path = $path
                rel_path = $Arguments.path
                after_content = $after
                after_hash = $afterHash
                created_dirs = $createdDirs
            }
        }
        if ((Read-AgentUndoContent -Path $path -Hash) -cne $afterHash) {
            if ($backupPath) {
                throw ('Written file verification failed (backup kept at ' + $backupPath + ').')
            }
            throw 'Written file verification failed.'
        }
    }
    finally {
        Clear-WorkspaceWalkCache
        if ((-not $writeCommitted) -and $createdDirs.Count -gt 0) {
            foreach ($cd in $createdDirs) {
                if ($cd -and (Test-Path -LiteralPath $cd)) {
                    try {
                        if (-not (Test-PathHasReparsePoint -Path $cd -StopAt $Root)) {
                            $dirItem = Get-Item -LiteralPath $cd -Force -ErrorAction SilentlyContinue
                            if ($dirItem -and $dirItem.PSIsContainer) {
                                $remaining = @(Get-ChildItem -LiteralPath $cd -Force -ErrorAction SilentlyContinue)
                                if ($remaining.Count -eq 0) {
                                    Remove-Item -LiteralPath $cd -Force -ErrorAction SilentlyContinue
                                }
                            }
                        }
                    } catch {}
                }
            }
        }
        if (Test-Path -LiteralPath $stageFile.FullName) {
            Remove-Item -LiteralPath $stageFile.FullName -Force -ErrorAction SilentlyContinue
        }
        if ($backup -and (-not $backupRecorded) -and (Test-Path -LiteralPath $backup.FullName)) {
            Remove-Item -LiteralPath $backup.FullName -Force -ErrorAction SilentlyContinue
        }
    }
    return (@{ status = 'written'; path = $Arguments.path; backup = $backupPath; edits_applied = $editsApplied; first_changed_line = $firstChangedLine } | ConvertTo-Json -Compress)
}
