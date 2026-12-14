param([switch]$ConstrainedLanguage)
. "$PSScriptRoot\..\helpers\ReliabilitySetup.ps1"
try {
    # Operator shortcuts retain OS access while the model's shell tool is gated.
    $script:AgentPermission = 'ReadOnly'
    $script:OutputMode = 'text'
    try {
        $operatorState = @{ messages = @(@{ role = 'system'; content = 'sys' }); workspace = $workspacePath }
        $outsidePath = Join-Path $envData.TestRoot 'operator-output.txt'
        $quotedPath = $outsidePath.Replace("'", "''")
        $command = "Set-Content -LiteralPath '$quotedPath' -Value 'operator output' -Encoding Ascii"
        $arguments = @{ command = $command } | ConvertTo-Json -Compress
        $blocked = Invoke-AgentTool -Root $workspacePath -Call @{ function = @{ name = 'run_command'; arguments = $arguments } } | ConvertFrom-Json
        Assert-True ($blocked.error -like '*ReadOnly*' -and -not (Test-Path -LiteralPath $outsidePath)) 'ReadOnly allowed a model command.'
        Invoke-ReplBangCommand -State $operatorState -RootPath $workspacePath -InputText "!!$command"
        Assert-True ((Test-Path -LiteralPath $outsidePath) -and $operatorState.messages.Count -eq 1) 'The local operator shortcut did not run or changed the conversation.'
        Invoke-ReplBangCommand -State $operatorState -RootPath $workspacePath -InputText "!Get-Content -LiteralPath '$quotedPath'"
        Assert-True ($operatorState.messages.Count -eq 2 -and $operatorState.messages[-1].content -like '*operator output*') 'The operator shortcut did not include its output in the conversation.'
    }
    finally {
        $script:AgentPermission = 'AutoEdit'
        $script:OutputMode = 'json'
    }

    # A staged replacement must neither drop execute bits nor expose private files.
    if ($env:OS -ne 'Windows_NT' -and $null -ne (Get-Item -LiteralPath $workspacePath).UnixFileMode) {
        $modePath = Join-Path $workspacePath 'mode.txt'
        foreach ($mode in @(493, 384)) { # 0755, 0600
            Set-AgentUtf8Content -LiteralPath $modePath -Value 'before'
            Set-ItemProperty -LiteralPath $modePath -Name UnixFileMode -Value $mode -ErrorAction Stop
            $script:CurrentTurnWrites = @()
            foreach ($tool in @(
                @{ name = 'edit_file'; arguments = '{"path":"mode.txt","old_text":"before","new_text":"edited"}' }
                @{ name = 'write_file'; arguments = '{"path":"mode.txt","content":"","overwrite":true}' }
            )) {
                $write = Invoke-AgentTool -Root $workspacePath -Call @{ function = $tool } | ConvertFrom-Json
                Assert-True ($write.status -eq 'written') "$($tool.name) failed: $($write.error)"
                $testBackups += $write.backup
                Assert-True ([int](Get-Item -LiteralPath $modePath).UnixFileMode -eq $mode) "$($tool.name) changed Unix permission bits ($mode)."
            }
            Invoke-AgentUndo -State @{ messages = @() } -UndoEntry @{ messages = @(); writes = @($script:CurrentTurnWrites) }
            Assert-True ([int](Get-Item -LiteralPath $modePath).UnixFileMode -eq $mode -and (Get-Content -LiteralPath $modePath -Raw) -ceq 'before') 'Undo lost original permissions or content.'
        }
        $script:CurrentTurnWrites = @()
        $modeSnapshot = Read-AgentEditableFile -Path $modePath
        Set-ItemProperty -LiteralPath $modePath -Name UnixFileMode -Value 448
        $modeConflict = ''
        try {
            Invoke-AgentStagedWrite -Root $workspacePath -Name 'edit_file' -Arguments @{ path = 'mode.txt' } -OriginalFile $modeSnapshot -After 'edited'
        }
        catch { $modeConflict = $_.Exception.Message }
        Assert-True ($modeConflict -like '*changed during confirmation*' -and $script:CurrentTurnWrites.Count -eq 0) 'A permission change after the snapshot did not stop the edit.'
        Assert-True ([int](Get-Item -LiteralPath $modePath).UnixFileMode -eq 448 -and (Get-Content -LiteralPath $modePath -Raw) -ceq 'before') 'A conflicting edit overwrote manual changes.'
    }

    # Both overwrite and edit preserve the existing newline convention.
    foreach ($case in @(
        @{ before = "a`r`nb`r`n"; incoming = "a`nc`n"; expected = "a`r`nc`r`n" },
        @{ before = "a`nb`n"; incoming = "a`r`nc`r`n"; expected = "a`nc`n" },
        @{ before = ''; incoming = "a`r`nc"; expected = "a`r`nc" },
        @{ before = 'a'; incoming = "a`nc"; expected = "a`nc" }
    )) {
        $path = Join-Path $workspacePath 'endings.txt'
        Set-AgentUtf8Content -LiteralPath $path -Value $case.before
        $script:CurrentTurnWrites = @()
        $argsJson = @{ path = 'endings.txt'; content = $case.incoming; overwrite = $true } | ConvertTo-Json -Compress
        $res = Invoke-AgentTool -Root $workspacePath -Call @{ function = @{ name = 'write_file'; arguments = $argsJson } } | ConvertFrom-Json
        Assert-True ($res.status -eq 'written') "Overwrite failed in newline preservation test: $($res.error)"
        $testBackups += $res.backup
        Assert-True ((Get-Content -LiteralPath $path -Raw -Encoding UTF8) -ceq $case.expected) 'Overwrite changed the existing newline convention.'
        Invoke-AgentUndo -State @{ messages = @() } -UndoEntry @{ messages = @(); writes = @($script:CurrentTurnWrites) }
        $restored = Get-Content -LiteralPath $path -Raw -Encoding UTF8
        if ($null -eq $restored) { $restored = '' }
        Assert-True ($restored -ceq $case.before) 'Undo did not restore original newlines/content.'
    }
    Set-Content -LiteralPath $path -Value "a`nb`nc" -Encoding UTF8 -NoNewline
    $res = Invoke-AgentTool -Root $workspacePath -Call @{ function = @{ name = 'edit_file'; arguments = '{"path":"endings.txt","old_text":"b","new_text":"B\r\nC"}' } } | ConvertFrom-Json
    $testBackups += $res.backup
    Assert-True ((Get-Content -LiteralPath $path -Raw -Encoding UTF8) -ceq "a`nB`nC`nc") 'edit_file introduced CRLF into an LF file.'

    # A unique replacement must include exactly the separators specified by old_text.
    $matchPath = Join-Path $workspacePath 'edit-match.txt'
    foreach ($case in @(
        @{ name = 'exact overlap'; before = 'aaa'; old = 'aa'; error = '*occurs more than once*' }
        @{ name = 'CRLF overlap'; before = "a`r`na`r`na"; old = "a`na"; error = '*occurs more than once*' }
        @{ name = 'LF overlap'; before = "a`na`na"; old = "a`r`na"; error = '*occurs more than once*' }
        @{ name = 'CRLF fuzzy'; before = "foo  `r`nbar`r`n"; old = "foo`n"; new = "baz`n"; after = "baz`r`nbar`r`n" }
        @{ name = 'LF fuzzy'; before = "foo  `nbar`n"; old = "foo`r`n"; new = "baz`r`n"; after = "baz`nbar`n" }
        @{ name = 'fuzzy deletion'; before = "foo  `r`nbar`r`n"; old = "foo`n"; new = ''; after = "bar`r`n" }
        @{ name = 'unterminated duplicate'; before = "foo  `nfoo  "; old = "foo`n"; new = "baz`n"; after = "baz`nfoo  " }
        @{ name = 'missing final newline'; before = 'foo  '; old = "foo`n"; error = '*old_text was not found*' }
    )) {
        Set-AgentUtf8Content -LiteralPath $matchPath -Value $case.before
        $script:CurrentTurnWrites = @()
        $replacement = if ($case.error) { 'replacement' } else { $case.new }
        $argsJson = @{ path = 'edit-match.txt'; old_text = $case.old; new_text = $replacement } | ConvertTo-Json -Compress
        $res = Invoke-AgentTool -Root $workspacePath -Call @{ function = @{ name = 'edit_file'; arguments = $argsJson } } | ConvertFrom-Json
        if ($res.backup) { $testBackups += $res.backup }
        $actual = Get-Content -LiteralPath $matchPath -Raw -Encoding UTF8
        if ($case.error) {
            Assert-True ($res.error -like $case.error -and $actual -ceq $case.before -and $script:CurrentTurnWrites.Count -eq 0) "Unsafe edit was not rejected for $($case.name)."
        }
        else {
            Assert-True ($res.status -eq 'written' -and $actual -ceq $case.after) "Incorrect replacement for $($case.name)."
        }
    }

    # File tools preserve encoding and verify backups even when only the BOM differs.
    $encodedPath = Join-Path $workspacePath 'encoded.txt'
    $expectedPath = Join-Path $envData.TestRoot 'expected-encoding.txt'
    $utf8Bom = if ($PSVersionTable.PSVersion.Major -lt 6) { 'UTF8' } else { 'utf8BOM' }
    $nonAscii = ([string][char]0x044F) + ([string][char]0xFFFD)
    $encodedBefore = "original $nonAscii`r`n"
    foreach ($encoding in @($utf8Bom, 'Unicode', 'BigEndianUnicode')) {
        $script:CurrentTurnWrites = @()
        Set-Content -LiteralPath $encodedPath -Value $encodedBefore -Encoding $encoding -NoNewline
        $originalHash = (Get-FileHash -LiteralPath $encodedPath).Hash
        $edit = Invoke-AgentTool -Root $workspacePath -Call @{ function = @{
            name = 'edit_file'; arguments = '{"path":"encoded.txt","old_text":"original","new_text":"edited"}'
        } } | ConvertFrom-Json
        Assert-True ($edit.status -eq 'written') "Editing $encoding failed: $($edit.error)"
        $testBackups += $edit.backup
        Set-Content -LiteralPath $expectedPath -Value "edited $nonAscii`r`n" -Encoding $encoding -NoNewline
        Assert-True ((Get-FileHash -LiteralPath $encodedPath).Hash -ceq (Get-FileHash -LiteralPath $expectedPath).Hash) "edit_file changed $encoding encoding."
        Assert-True ((Get-FileHash -LiteralPath $edit.backup).Hash -ceq $originalHash) "Backup did not preserve $encoding bytes."

        $overwrite = Invoke-AgentTool -Root $workspacePath -Call @{ function = @{
            name = 'write_file'; arguments = '{"path":"encoded.txt","content":"","overwrite":true}'
        } } | ConvertFrom-Json
        Assert-True ($overwrite.status -eq 'written') "Overwriting $encoding failed: $($overwrite.error)"
        $testBackups += $overwrite.backup
        Set-Content -LiteralPath $expectedPath -Value '' -Encoding $encoding -NoNewline
        Assert-True ((Get-FileHash -LiteralPath $encodedPath).Hash -ceq (Get-FileHash -LiteralPath $expectedPath).Hash) "Overwriting with empty content lost the $encoding BOM."
        $encodingFrame = @{ messages = @(); writes = @($script:CurrentTurnWrites) }
        if ($encoding -eq $utf8Bom) {
            Set-AgentUtf8Content -LiteralPath $encodedPath -Value ''
            $bomConflict = ''
            try { Invoke-AgentUndo -State @{ messages = @() } -UndoEntry $encodingFrame }
            catch { $bomConflict = $_.Exception.Message }
            Assert-True ($bomConflict -like '*manual changes*') 'Undo missed a BOM-only change to the target.'
            Copy-Item -LiteralPath $expectedPath -Destination $encodedPath -Force

            Set-AgentUtf8Content -LiteralPath $edit.backup -Value $encodedBefore
            $backupConflict = ''
            try { Invoke-AgentUndo -State @{ messages = @() } -UndoEntry $encodingFrame }
            catch { $backupConflict = $_.Exception.Message }
            Assert-True ($backupConflict -like '*Backup verification failed*') 'Undo accepted a backup with a missing BOM.'
            Set-Content -LiteralPath $edit.backup -Value $encodedBefore -Encoding $encoding -NoNewline
        }
        Invoke-AgentUndo -State @{ messages = @() } -UndoEntry $encodingFrame
        Assert-True ((Get-FileHash -LiteralPath $encodedPath).Hash -ceq $originalHash) "Undo did not restore the original $encoding bytes."
    }

    foreach ($name in @('unicode.ps1', 'unicode.txt', 'ascii.ps1')) {
        $script:CurrentTurnWrites = @()
        $value = if ($name -eq 'ascii.ps1') { 'Write-Output 1' } else { "Write-Output '$nonAscii'" }
        $argsJson = @{ path = $name; content = $value } | ConvertTo-Json -Compress
        $created = Invoke-AgentTool -Root $workspacePath -Call @{ function = @{ name = 'write_file'; arguments = $argsJson } } | ConvertFrom-Json
        Assert-True ($created.status -eq 'written') "Writing $name failed: $($created.error)"
        if ($name -eq 'unicode.ps1') {
            Set-Content -LiteralPath $expectedPath -Value $value -Encoding $utf8Bom -NoNewline
        }
        else { Set-AgentUtf8Content -LiteralPath $expectedPath -Value $value }
        Assert-True ((Get-FileHash -LiteralPath (Join-Path $workspacePath $name)).Hash -ceq (Get-FileHash -LiteralPath $expectedPath).Hash) "Unexpected encoding for new $name."
    }

    foreach ($badEncoding in @(
        @{ name = 'legacy'; bytes = [byte[]]@(0xCF, 0xF0) }
        @{ name = 'malformed UTF-8'; bytes = [byte[]]@(0xEF, 0xBB, 0xBF, 0xC3, 0x28) }
        @{ name = 'malformed UTF-16'; bytes = [byte[]]@(0xFF, 0xFE, 0x41) }
        @{ name = 'UTF-32'; bytes = [byte[]]@(0xFF, 0xFE, 0, 0, 0x41, 0, 0, 0) }
    )) {
        if ($PSVersionTable.PSVersion.Major -lt 6) {
            Set-Content -LiteralPath $encodedPath -Value $badEncoding.bytes -Encoding Byte
        }
        else { Set-Content -LiteralPath $encodedPath -Value $badEncoding.bytes -AsByteStream }
        $originalHash = (Get-FileHash -LiteralPath $encodedPath).Hash
        $script:CurrentTurnWrites = @()
        $rejected = Invoke-AgentTool -Root $workspacePath -Call @{ function = @{
            name = 'write_file'; arguments = '{"path":"encoded.txt","content":"replacement","overwrite":true}'
        } } | ConvertFrom-Json
        Assert-True ($rejected.error -like '*encoding*' -and $script:CurrentTurnWrites.Count -eq 0) "write_file accepted $($badEncoding.name)."
        Assert-True ((Get-FileHash -LiteralPath $encodedPath).Hash -ceq $originalHash) "write_file changed $($badEncoding.name) bytes."
    }

    Set-AgentUtf8Content -LiteralPath $encodedPath -Value 'original'
    Set-Content -LiteralPath $expectedPath -Value 'original' -Encoding $utf8Bom -NoNewline
    $script:AgentPermission = 'Ask'
    $script:OutputMode = 'text'
    try {
        $conflict = & {
            function Read-TuiConfirmation {
                param($PromptText, [switch]$AllowDiff, $ActionType)
                Copy-Item -LiteralPath $expectedPath -Destination $encodedPath -Force
                return 'y'
            }
            Invoke-AgentTool -Root $workspacePath -Call @{ function = @{
                name = 'edit_file'; arguments = '{"path":"encoded.txt","old_text":"original","new_text":"edited"}'
            } } | ConvertFrom-Json
        }
        Assert-True ($conflict.error -like '*changed during confirmation*' -and $script:CurrentTurnWrites.Count -eq 0) 'A BOM-only change during confirmation did not stop the edit.'
        Assert-True ((Get-FileHash -LiteralPath $encodedPath).Hash -ceq (Get-FileHash -LiteralPath $expectedPath).Hash) 'The edit overwrote a BOM-only manual change.'
    }
    finally {
        $script:AgentPermission = 'AutoEdit'
        $script:OutputMode = 'json'
    }

    # Corruption anywhere in an undo chain must prevent ALL restores/deletes.
    $script:CurrentTurnWrites = @()
    Set-Content -LiteralPath (Join-Path $workspacePath 'original.txt') -Value 'original' -Encoding UTF8 -NoNewline
    foreach ($pair in @(@('original', 'edited-once'), @('edited-once', 'edited-twice'))) {
        $argsJson = @{ path = 'original.txt'; old_text = $pair[0]; new_text = $pair[1] } | ConvertTo-Json -Compress
        $res = Invoke-AgentTool -Root $workspacePath -Call @{ function = @{ name = 'edit_file'; arguments = $argsJson } } | ConvertFrom-Json
        $testBackups += $res.backup
    }
    $null = Invoke-AgentTool -Root $workspacePath -Call @{ function = @{ name = 'write_file'; arguments = '{"path":"created.txt","content":"keep until undo succeeds"}' } }
    $entry = @{ messages = @(@{ role = 'system'; content = 'before' }); writes = @($script:CurrentTurnWrites) }
    $state = @{ messages = @(@{ role = 'user'; content = 'after' }) }
    $corruptBackup = $entry.writes[0].backup
    Set-Content -LiteralPath $corruptBackup -Value 'damaged' -Encoding UTF8 -NoNewline
    $undoFailed = $false
    try { Invoke-AgentUndo -State $state -UndoEntry $entry } catch { $undoFailed = $_.Exception.Message -like '*Backup verification failed*' }
    Assert-True $undoFailed 'Undo accepted a corrupted intermediate backup.'
    Assert-True ((Get-Content -LiteralPath (Join-Path $workspacePath 'original.txt') -Raw) -eq 'edited-twice') 'Failed preflight partially restored a file.'
    Assert-True (Test-Path -LiteralPath (Join-Path $workspacePath 'created.txt')) 'Failed preflight deleted a created file.'
    Assert-True ($state.messages[0].content -eq 'after') 'Failed preflight changed conversation state.'
    Assert-True ((Test-Path -LiteralPath $entry.writes[0].backup) -and (Test-Path -LiteralPath $entry.writes[1].backup)) 'Failed preflight removed backups.'
    Set-Content -LiteralPath $corruptBackup -Value 'original' -Encoding UTF8 -NoNewline
    Invoke-AgentUndo -State $state -UndoEntry $entry
    Assert-True ((Get-Content -LiteralPath (Join-Path $workspacePath 'original.txt') -Raw) -eq 'original') 'Undo could not be retried after repairing a backup.'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $workspacePath 'created.txt'))) 'Successful undo did not remove the created file.'

    # A failed preflight inside Restore-AgentTurnSnapshot must not touch history, the session tree, file bytes, or backups.
    $script:CurrentTurnWrites = @()
    $script:AgentPermission = 'AutoEdit'
    $script:OutputMode = 'json'
    $atomicPath = Join-Path $workspacePath 'rollback-atomic.txt'
    Set-Content -LiteralPath $atomicPath -Value 'original-bytes' -Encoding UTF8 -NoNewline
    $atomicArgs = @{ path = 'rollback-atomic.txt'; old_text = 'original-bytes'; new_text = 'edited-bytes' } | ConvertTo-Json -Compress
    $atomicEdit = Invoke-AgentTool -Root $workspacePath -Call @{ function = @{ name = 'edit_file'; arguments = $atomicArgs } } | ConvertFrom-Json
    Assert-True ($atomicEdit.status -eq 'written' -and @($script:CurrentTurnWrites).Count -eq 1) 'Rollback fixture edit did not record a backup.'
    $atomicBackup = [string]$script:CurrentTurnWrites[0].backup
    $atomicBackupBefore = Get-Content -LiteralPath $atomicBackup -Raw -Encoding UTF8
    Set-Content -LiteralPath $atomicBackup -Value 'damaged' -Encoding UTF8 -NoNewline
    $atomicState = @{
        messages = @(
            @{ role = 'system'; content = 'sys-live' },
            @{ role = 'user'; content = 'user-live' },
            @{ role = 'assistant'; content = 'assistant-live' }
        )
        leaf_id = 'leaf-live'
        tree_entries = @(@{ id = 'leaf-live'; parent_id = $null; role = 'assistant'; content = 'assistant-live' })
    }
    $atomicSnapshot = @{
        messages = @(
            @{ role = 'system'; content = 'sys-snap' },
            @{ role = 'user'; content = 'user-snap' }
        )
        leaf_id = 'leaf-snap'
        tree_entries = @(@{ id = 'leaf-snap'; parent_id = $null; role = 'user'; content = 'user-snap' })
    }
    $atomicThrew = $false
    $atomicError = ''
    try {
        Restore-AgentTurnSnapshot -State $atomicState -Snapshot $atomicSnapshot -Writes @($script:CurrentTurnWrites)
    }
    catch {
        $atomicThrew = $true
        $atomicError = [string]$_.Exception.Message
    }
    Assert-True ($atomicThrew -and $atomicError -like '*Backup verification failed*') "Restore-AgentTurnSnapshot did not fail preflight: $atomicError"
    Assert-True (@($atomicState.messages).Count -eq 3 -and [string]$atomicState.messages[0].content -eq 'sys-live' -and [string]$atomicState.messages[2].content -eq 'assistant-live') 'Failed preflight changed messages.'
    Assert-True ([string]$atomicState.leaf_id -eq 'leaf-live') 'Failed preflight changed leaf_id.'
    Assert-True (@($atomicState.tree_entries).Count -eq 1 -and [string]$atomicState.tree_entries[0].id -eq 'leaf-live' -and [string]$atomicState.tree_entries[0].content -eq 'assistant-live') 'Failed preflight changed tree_entries.'
    $atomicFileAfter = Get-Content -LiteralPath $atomicPath -Raw -Encoding UTF8
    Assert-True ($atomicFileAfter -ceq 'edited-bytes') "Failed preflight changed file bytes: $atomicFileAfter"
    $atomicBackupAfter = ''
    if (Test-Path -LiteralPath $atomicBackup) { $atomicBackupAfter = Get-Content -LiteralPath $atomicBackup -Raw -Encoding UTF8 }
    Assert-True ((Test-Path -LiteralPath $atomicBackup) -and $atomicBackupAfter -ceq 'damaged' -and $atomicBackupBefore -ceq 'original-bytes') 'Failed preflight removed or rewrote the backup.'
}
finally {
    . "$PSScriptRoot\..\helpers\ReliabilityCleanup.ps1"
}
