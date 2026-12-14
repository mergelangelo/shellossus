$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\TestHelpers.ps1"

$envData = New-TestEnvironment
$testRoot = $envData.TestRoot
$workspacePath = $envData.Workspace

try {
    # Workspace boundaries must not treat case variants or Unix backslashes as descendants.
    Assert-True (Test-AgentPathWithinRoot -RootPath '/tmp/workspace' -TargetPath '/tmp/workspace/file.txt') 'Workspace child was rejected.'
    Assert-True (-not (Test-AgentPathWithinRoot -RootPath '/tmp/workspace' -TargetPath '/tmp/WORKSPACE/file.txt')) 'Case-variant sibling was accepted.'
    Assert-True (-not (Test-AgentPathWithinRoot -RootPath '/tmp/workspace' -TargetPath '/tmp/workspace-other/file.txt')) 'Prefix sibling was accepted.'
    if ($env:OS -ne 'Windows_NT') {
        Assert-True (-not (Test-AgentPathWithinRoot -RootPath '/tmp/workspace' -TargetPath '/tmp/workspace\outside.txt')) 'Unix backslash sibling was accepted.'
        Assert-True (Test-AgentPathWithinRoot -RootPath '/tmp/workspace\' -TargetPath '/tmp/workspace\/file.txt') 'Unix directory with a trailing backslash was rejected.'
        Assert-True (-not (Test-AgentPathWithinRoot -RootPath '/tmp/workspace\' -TargetPath '/tmp/workspace/file.txt')) 'Unix trailing backslash was removed from the workspace name.'
    }
    $caseSibling = Join-Path $testRoot 'WORKSPACE'
    if (-not (Test-Path -LiteralPath $caseSibling)) {
        New-Item -ItemType Directory -Path $caseSibling -ErrorAction Stop | Out-Null
        $caseOutside = Join-Path $caseSibling 'outside.txt'
        Set-Content -LiteralPath $caseOutside -Value 'outside' -Encoding UTF8 -NoNewline
        $caseRejected = $false
        try { $null = Resolve-AgentPath -Root $workspacePath -RelativePath $caseOutside }
        catch { $caseRejected = $_.Exception.Message -like '*outside the workspace*' }
        Assert-True $caseRejected 'Case-variant sibling passed workspace validation.'
    }

    # A symlink must be rejected before an overwrite preview can read its target.
    $linkTarget = Join-Path $testRoot 'link-target.txt'
    $linkPath = Join-Path $workspacePath 'file-link.txt'
    Set-Content -LiteralPath $linkTarget -Value 'outside-private' -Encoding UTF8 -NoNewline
    $fileLinkAvailable = $false
    try {
        New-Item -ItemType SymbolicLink -Path $linkPath -Target $linkTarget -ErrorAction Stop | Out-Null
        $fileLinkAvailable = $true
    }
    catch { Write-Warning 'Symbolic link creation unavailable; file-link security check skipped.' }
    if ($fileLinkAvailable) {
        $savedOutputMode = $script:OutputMode
        $script:OutputMode = 'json'
        $linkRejected = $false
        try {
            $null = Invoke-AgentWrite -Root $workspacePath -Name 'write_file' -Arguments @{ path = 'file-link.txt'; content = 'new'; overwrite = $true }
        }
        catch { $linkRejected = $_.Exception.Message -like '*Reparse points*' }
        finally { $script:OutputMode = $savedOutputMode }
        Assert-True $linkRejected 'Overwrite did not reject the symlink before preview and confirmation.'
        Assert-True ((Get-Content -LiteralPath $linkTarget -Raw -Encoding UTF8) -ceq 'outside-private') 'Overwrite changed the symlink target.'
        Remove-Item -LiteralPath $linkPath -Force
    }

    # Undo must reject substituted parent links before restoring any file in the turn.
    $undoDir = Join-Path $workspacePath 'undo-parent'
    $savedUndoDir = Join-Path $workspacePath 'undo-parent-saved'
    $outsideDir = Join-Path $testRoot 'undo-outside'
    New-Item -ItemType Directory -Path $undoDir, $outsideDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $undoDir 'target.txt') -Value 'before' -Encoding UTF8 -NoNewline
    Set-Content -LiteralPath (Join-Path $outsideDir 'target.txt') -Value 'after' -Encoding UTF8 -NoNewline
    $savedPermission = $script:AgentPermission
    $savedOutputMode = $script:OutputMode
    $script:AgentPermission = 'AutoEdit'
    $script:OutputMode = 'json'
    $script:CurrentTurnWrites = @()
    $null = Invoke-AgentWrite -Root $workspacePath -Name 'write_file' -Arguments @{ path = 'undo-safe.txt'; content = 'safe' }
    $null = Invoke-AgentWrite -Root $workspacePath -Name 'edit_file' -Arguments @{ path = 'undo-parent/target.txt'; old_text = 'before'; new_text = 'after' }
    $undoSecurityEntry = @{ messages = @(); writes = @($script:CurrentTurnWrites) }
    Move-Item -LiteralPath $undoDir -Destination $savedUndoDir -ErrorAction Stop
    $dirLinkAvailable = $false
    try {
        New-Item -ItemType SymbolicLink -Path $undoDir -Target $outsideDir -ErrorAction Stop | Out-Null
        $dirLinkAvailable = $true
    }
    catch { Write-Warning 'Symbolic link creation unavailable; undo-link security check skipped.' }
    if ($dirLinkAvailable) {
        try {
            $undoRejected = $false
            try { Invoke-AgentUndo -State @{ messages = @() } -UndoEntry $undoSecurityEntry }
            catch { $undoRejected = $_.Exception.Message -like '*Unsafe undo path*' }
            Assert-True $undoRejected 'Undo accepted a substituted parent symlink.'
            Assert-True ((Get-Content -LiteralPath (Join-Path $outsideDir 'target.txt') -Raw -Encoding UTF8) -ceq 'after') 'Undo modified an external file.'
            Assert-True (Test-Path -LiteralPath (Join-Path $workspacePath 'undo-safe.txt')) 'Undo preflight modified a different file.'
            Assert-True (Test-Path -LiteralPath $undoSecurityEntry.writes[1].backup) 'Undo discarded the backup after rejecting a symlink.'
        }
        finally {
            if (Test-Path -LiteralPath $undoDir) {
                (Get-Item -LiteralPath $undoDir -Force).Delete()
            }
        }
    }
    Move-Item -LiteralPath $savedUndoDir -Destination $undoDir -ErrorAction Stop
    Invoke-AgentUndo -State @{ messages = @() } -UndoEntry $undoSecurityEntry
    Assert-True ((Get-Content -LiteralPath (Join-Path $undoDir 'target.txt') -Raw -Encoding UTF8) -ceq 'before') 'Undo retry failed after removing the symlink.'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $workspacePath 'undo-safe.txt'))) 'Undo retry did not remove the created file.'
    if ($fileLinkAvailable) {
        $script:CurrentTurnWrites = @()
        $null = Invoke-AgentWrite -Root $workspacePath -Name 'edit_file' -Arguments @{ path = 'undo-parent/target.txt'; old_text = 'before'; new_text = 'after' }
        $leafUndoEntry = @{ messages = @(); writes = @($script:CurrentTurnWrites) }
        $undoLeaf = Join-Path $undoDir 'target.txt'
        Remove-Item -LiteralPath $undoLeaf -Force
        New-Item -ItemType SymbolicLink -Path $undoLeaf -Target (Join-Path $outsideDir 'target.txt') -ErrorAction Stop | Out-Null
        $leafRejected = $false
        try { Invoke-AgentUndo -State @{ messages = @() } -UndoEntry $leafUndoEntry }
        catch { $leafRejected = $_.Exception.Message -like '*Unsafe undo path*' }
        Assert-True $leafRejected 'Undo accepted a substituted target symlink.'
        Assert-True ((Get-Content -LiteralPath (Join-Path $outsideDir 'target.txt') -Raw -Encoding UTF8) -ceq 'after') 'Undo modified the external symlink target.'
        Remove-Item -LiteralPath $undoLeaf -Force
        Set-Content -LiteralPath $undoLeaf -Value 'after' -Encoding UTF8 -NoNewline
        Invoke-AgentUndo -State @{ messages = @() } -UndoEntry $leafUndoEntry
        Assert-True ((Get-Content -LiteralPath $undoLeaf -Raw -Encoding UTF8) -ceq 'before') 'Undo retry failed after removing the target symlink.'
    }
    $script:AgentPermission = $savedPermission
    $script:OutputMode = $savedOutputMode
    $script:CurrentTurnWrites = @()

    Set-Content -LiteralPath (Join-Path $workspacePath 'hello.txt') -Value 'hello' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $testRoot 'outside.txt') -Value 'private' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $workspacePath '.env') -Value 'SECRET=hidden' -Encoding UTF8
    $customCfg = Join-Path $workspacePath 'custom.cfg'
    Set-Content -LiteralPath $customCfg -Value 'SHELLOSSUS_API_KEY="secret"' -Encoding UTF8
    $script:AgentConfigPath = Format-ConfigPath -Path (Join-Path $workspacePath '.\custom.cfg')

    # Basic read_file, unknown tool, malformed JSON arguments.
    $call = @{ id = 't1'; function = @{ name = 'read_file'; arguments = '{"path":"hello.txt"}' } }
    $result = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($result.text -eq 'hello') 'Text read failed.'
    $call.function.name = 'execute_command'
    $result = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($result.error -eq 'Unknown tool.') 'Unknown tool was not rejected.'
    $call.function.name = 'read_file'
    $call.function.arguments = '{broken'
    $result = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ([bool]$result.error) 'Malformed arguments were not rejected.'

    # read_file 300-line pagination and max_lines/total_lines metadata.
    Set-Content -LiteralPath (Join-Path $workspacePath 'long.txt') -Value (1..350) -Encoding UTF8
    $call.function.arguments = '{"path":"long.txt"}'
    $result = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True $result.truncated 'Long file was not marked truncated.'
    Assert-True (($result.text -split "`n").Count -eq 300) 'Line limit failed.'
    $call.function.arguments = '{"path":"long.txt","start_line":301}'
    $result = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True (-not $result.truncated) 'Tail read should not be marked truncated.'
    Assert-True ($result.start_line -eq 301) 'start_line was not returned.'
    $tailLines = @($result.text -split "`n")
    Assert-True ($tailLines.Count -eq 50 -and $tailLines[0] -eq '301' -and $tailLines[-1] -eq '350') 'start_line offset read failed.'
    $call.function.arguments = '{"path":"long.txt","start_line":10,"max_lines":5}'
    $sliceRes = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($sliceRes.total_lines -eq 350 -and $sliceRes.start_line -eq 10 -and $sliceRes.end_line -eq 14 -and $sliceRes.next_start_line -eq 15) 'read_file max_lines/total_lines metadata failed.'

    # read_file 20,000-char limit without skipping lines and start_char for >20,000-char single lines.
    $lines350 = 1..350 | ForEach-Object { ('L{0:D3}_' -f $_) + ('x' * 95) }
    Set-Content -LiteralPath (Join-Path $workspacePath 'lines350.txt') -Value ($lines350 -join "`n") -Encoding UTF8 -NoNewline
    $call.function.arguments = '{"path":"lines350.txt","start_line":1}'
    $rf1 = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($rf1.truncated -and $rf1.end_line -lt 300 -and $rf1.next_start_line -eq ($rf1.end_line + 1) -and $null -eq $rf1.next_start_char) 'read_file did not adjust end_line/next_start_line when hitting 20,000-char limit.'
    $call.function.arguments = ('{{"path":"lines350.txt","start_line":{0}}}' -f $rf1.next_start_line)
    $rf2 = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    $combinedLines = @($rf1.text -split "`n") + @($rf2.text -split "`n")
    Assert-True ($combinedLines.Count -eq 350 -and $combinedLines[0].StartsWith('L001_') -and $combinedLines[183].StartsWith('L184_') -and $combinedLines[349].StartsWith('L350_')) 'read_file skipped or truncated lines across 20,000-char pagination.'
    $longLine25k = ('A' * 20000) + ('B' * 5000)
    Set-Content -LiteralPath (Join-Path $workspacePath 'longline25k.txt') -Value $longLine25k -Encoding UTF8 -NoNewline
    $call.function.arguments = '{"path":"longline25k.txt","start_line":1}'
    $ll1 = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($ll1.truncated -and $ll1.text.Length -eq 20000 -and $ll1.end_line -eq 1 -and $ll1.next_start_line -eq 1 -and $ll1.next_start_char -eq 20001) 'read_file did not return next_start_char for >20,000-char line.'
    $call.function.arguments = '{"path":"longline25k.txt","start_line":1,"start_char":20001}'
    $ll2 = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ((-not $ll2.truncated) -and $ll2.text.Length -eq 5000 -and ($ll1.text + $ll2.text) -eq $longLine25k) 'read_file failed to resume mid-line with start_char.'

    # list_files hides .env and custom ConfigPath while showing .gitignore and .env.example.
    Set-Content -LiteralPath (Join-Path $workspacePath '.gitignore') -Value '*.log' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $workspacePath '.env.example') -Value 'SHELLOSSUS_MODEL=""' -Encoding UTF8
    $call.function.name = 'list_files'
    $call.function.arguments = '{"path":"."}'
    $listing = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($listing.entries.Name -contains '.gitignore') 'list_files missed .gitignore.'
    Assert-True ($listing.entries.Name -contains '.env.example') 'list_files missed .env.example.'
    Assert-True ($listing.entries.Name -notcontains '.env') 'list_files exposed .env.'
    Assert-True ($listing.entries.Name -notcontains 'custom.cfg') 'list_files exposed custom ConfigPath.'

    # write_file and edit_file approval, backups, CRLF preservation, overwrite=true.
    . "$PSScriptRoot\..\helpers\ToolInput.ps1"
    $call.function.name = 'write_file'
    $call.function.arguments = '{"path":"created.txt","content":"first"}'
    $result = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($result.status -eq 'cancelled') 'Write must require approval.'
    Assert-True (-not (Test-Path (Join-Path $workspacePath 'created.txt'))) 'Declined file was created.'
    $script:approval = 'WRITE'
    $result = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($result.status -eq 'written') 'Approved creation failed.'
    $result = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ([bool]$result.error) 'write_file must not overwrite.'
    $call.function.arguments = '{"path":"../escape.txt","content":"bad"}'
    $result = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ([bool]$result.error) 'Outside write was allowed.'
    Assert-True (-not (Test-Path (Join-Path $testRoot 'escape.txt'))) 'Outside file was created.'
    $call.function.arguments = '{"path":"../outside.txt","content":"bad"}'
    $result = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($result.error -like '*outside*') 'Existing outside file leaked existence instead of failing boundary check.'
    $script:AgentConfigPath = Format-ConfigPath -Path (Join-Path $workspacePath '.\uncreated.cfg')
    $call.function.arguments = '{"path":"uncreated.cfg","content":"bad"}'
    $result = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($result.error -like '*credential*') 'Agent must not write custom ConfigPath.'
    $call.function.name = 'edit_file'
    $call.function.arguments = '{"path":"created.txt","old_text":"first","new_text":"second"}'
    $result = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($result.status -eq 'written') 'Approved edit failed.'
    Assert-True ((Get-Content -LiteralPath $result.backup -Raw -Encoding UTF8) -eq 'first') 'Backup does not preserve original.'
    Remove-Item -LiteralPath $result.backup -Force
    Assert-True ((Get-Content (Join-Path $workspacePath 'created.txt') -Raw -Encoding UTF8) -eq 'second') 'Edit content mismatch.'
    $call.function.arguments = '{"path":"created.txt","old_text":"missing","new_text":"bad"}'
    $result = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ([bool]$result.error) 'Missing edit match was accepted.'
    Set-Content -LiteralPath (Join-Path $workspacePath 'crlf.txt') -Value "line1`r`nline2`r`nline3" -Encoding UTF8 -NoNewline
    $call.function.arguments = '{"path":"crlf.txt","old_text":"line1\nline2","new_text":"row1\nrow2"}'
    $result = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($result.status -eq 'written') 'Multi-line CRLF edit failed.'
    Remove-Item -LiteralPath $result.backup -Force
    $crlfAfter = Get-Content -LiteralPath (Join-Path $workspacePath 'crlf.txt') -Raw -Encoding UTF8
    Assert-True ($crlfAfter -eq "row1`r`nrow2`r`nline3") 'CRLF line endings were not preserved after edit.'

    $call.function.name = 'write_file'
    $call.function.arguments = '{"path":"created.txt","content":"overwritten","overwrite":true}'
    $result = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($result.status -eq 'written' -and [bool]$result.backup) 'Overwrite with backup failed.'
    Assert-True ((Get-Content -LiteralPath $result.backup -Raw -Encoding UTF8) -eq 'second') 'Overwrite backup content mismatch.'
    Remove-Item -LiteralPath $result.backup -Force
    Assert-True ((Get-Content -LiteralPath (Join-Path $workspacePath 'created.txt') -Raw -Encoding UTF8) -eq 'overwritten') 'Overwritten file content mismatch.'

    # find_files and grep_files search workspace while hiding credentials.
    $script:AgentConfigPath = Format-ConfigPath -Path (Join-Path $workspacePath '.\custom.cfg')
    $call.function.name = 'find_files'
    $call.function.arguments = '{"path":".","pattern":"*"}'
    $found = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($found.matches.path -contains 'hello.txt') 'find_files missed hello.txt.'
    Assert-True ($found.matches.path -notcontains '.env' -and $found.matches.path -notcontains 'custom.cfg') 'find_files exposed credentials.'

    $call.function.name = 'grep_files'
    $call.function.arguments = '{"path":".","pattern":"row2"}'
    $grepped = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($grepped.matches.Count -eq 1 -and $grepped.matches[0].path -eq 'crlf.txt' -and $grepped.matches[0].line_number -eq 2) 'grep_files failed to locate match.'
    $call.function.arguments = '{"path":".","pattern":"SECRET"}'
    $secretGrep = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($secretGrep.matches.Count -eq 0) 'grep_files leaked .env contents.'

    # run_command approval, execution, truncation log, and timeout.
    $call.function.name = 'run_command'
    $call.function.arguments = '{"command":"Write-Output \"cmd-ok\""}'
    $script:approval = 'WRITE'
    $cmdDeclined = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($cmdDeclined.status -eq 'cancelled') 'run_command must require RUN approval.'
    $script:approval = 'RUN'
    $cmdApproved = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($cmdApproved.status -eq 'executed' -and $cmdApproved.exit_code -eq 0 -and $cmdApproved.output.Trim() -eq 'cmd-ok') 'Approved run_command failed.'
    $script:approval = 'WRITE'

    # Fuzzy edit_file matching, batch edits[], large file edit, and /undo disk rollback.
    $script:CurrentTurnWrites = @()
    Set-Content -LiteralPath (Join-Path $workspacePath 'fuzzy.txt') -Value "alpha   `r`nbeta`t`r`ngamma" -Encoding UTF8 -NoNewline
    $call.function.name = 'edit_file'
    $call.function.arguments = '{"path":"fuzzy.txt","old_text":"alpha\nbeta","new_text":"A\nB"}'
    $fuzzyRes = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($fuzzyRes.status -eq 'written') 'Fuzzy edit_file with trailing whitespace failed.'
    Assert-True ((Get-Content -LiteralPath (Join-Path $workspacePath 'fuzzy.txt') -Raw -Encoding UTF8) -eq "A`r`nB`r`ngamma") 'Fuzzy edit_file output mismatch.'
    $call.function.name = 'write_file'
    $call.function.arguments = '{"path":"temp-new.txt","content":"temp"}'
    $tempWriteRes = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($tempWriteRes.status -eq 'written' -and (Test-Path -LiteralPath (Join-Path $workspacePath 'temp-new.txt'))) 'Temp file creation failed.'
    $undoEntry = @{ messages = @(@{ role = 'system'; content = 'sys' }); writes = @($script:CurrentTurnWrites) }
    $undoState = @{ messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'change' }) }
    Invoke-AgentUndo -State $undoState -UndoEntry $undoEntry
    Assert-True ($undoState.messages.Count -eq 1) 'Undo did not restore message state.'
    Assert-True ((Get-Content -LiteralPath (Join-Path $workspacePath 'fuzzy.txt') -Raw -Encoding UTF8) -eq "alpha   `r`nbeta`t`r`ngamma") 'Undo did not restore modified file from backup.'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $workspacePath 'temp-new.txt'))) 'Undo did not remove newly created file.'

    # Automatic parent directory creation in write_file and /undo cleanup of empty created directories.
    $script:CurrentTurnWrites = @()
    $script:approval = 'n'
    $call.function.name = 'write_file'
    $call.function.arguments = '{"path":"new_pkg/sub_mod/created.txt","content":"nested-content"}'
    $declinedNested = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($declinedNested.status -eq 'cancelled') 'Declined nested write_file should return cancelled.'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $workspacePath 'new_pkg'))) 'Declined nested write_file must not create missing parent directories.'
    $script:approval = 'WRITE'
    $approvedNested = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    $nestedFilePath = Join-Path (Join-Path (Join-Path $workspacePath 'new_pkg') 'sub_mod') 'created.txt'
    Assert-True ($approvedNested.status -eq 'written' -and (Test-Path -LiteralPath $nestedFilePath)) 'Approved nested write_file did not create file and parent directories.'
    Assert-True ((Get-Content -LiteralPath $nestedFilePath -Raw -Encoding UTF8) -ceq 'nested-content') 'Nested write_file content mismatch.'
    $nestedUndoEntry = @{ messages = @(@{ role = 'system'; content = 'sys' }); writes = @($script:CurrentTurnWrites) }
    $nestedUndoState = @{ messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'create nested' }) }
    Invoke-AgentUndo -State $nestedUndoState -UndoEntry $nestedUndoEntry
    Assert-True (-not (Test-Path -LiteralPath $nestedFilePath)) 'Undo did not remove created file in nested directory.'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path (Join-Path $workspacePath 'new_pkg') 'sub_mod'))) 'Undo did not remove empty leaf directory created by write_file.'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $workspacePath 'new_pkg'))) 'Undo did not remove empty ancestor directory created by write_file.'
    $call.function.arguments = '{"path":"missing_dir/../../outside.txt","content":"bad"}'
    $travNested = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ([bool]$travNested.error) 'write_file allowed traversal through nonexistent directory outside workspace.'

    Set-Content -LiteralPath (Join-Path $workspacePath 'batch.txt') -Value "one`r`ntwo`r`nthree`r`nfour" -Encoding UTF8 -NoNewline
    $call.function.name = 'edit_file'
    $call.function.arguments = '{"path":"batch.txt","edits":[{"old_text":"one","new_text":"1"},{"old_text":"four","new_text":"4"}]}'
    $batchRes = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($batchRes.status -eq 'written' -and $batchRes.edits_applied -eq 2 -and $batchRes.first_changed_line -eq 1) 'Batch edits[] failed.'
    Remove-Item -LiteralPath $batchRes.backup -Force
    Assert-True ((Get-Content -LiteralPath (Join-Path $workspacePath 'batch.txt') -Raw -Encoding UTF8) -eq "1`r`ntwo`r`nthree`r`n4") 'Batch edits[] content mismatch.'
    $call.function.arguments = '{"path":"batch.txt","edits":[{"old_text":"two\nthree","new_text":"X"},{"old_text":"three\n4","new_text":"Y"}]}'
    $overlapRes = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($overlapRes.error -like '*overlap*') 'Overlapping batch edits[] were not rejected.'

    # 4 Permission modes: ReadOnly, Ask, AutoEdit, Auto.
    $script:approval = ''
    $script:AgentPermission = 'ReadOnly'
    Assert-True (@(Get-AgentTools).Count -eq 10) 'ReadOnly mode should expose 10 tools.'
    $call.function.name = 'write_file'
    $call.function.arguments = '{"path":"ro.txt","content":"no"}'
    $roRes = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($roRes.error -like '*ReadOnly*') 'ReadOnly mode did not block write_file.'

    $script:AgentPermission = 'AutoEdit'
    $promptsBefore = $script:prompts
    $call.function.name = 'write_file'
    $call.function.arguments = '{"path":"autoedit.txt","content":"auto-written"}'
    $aeWrite = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($aeWrite.status -eq 'written' -and $script:prompts -eq $promptsBefore) 'AutoEdit mode should write without prompting Read-Host.'
    $call.function.name = 'run_command'
    $call.function.arguments = '{"command":"Write-Output \"should-prompt\""}'
    $aeCmd = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($aeCmd.status -eq 'cancelled' -and $script:prompts -gt $promptsBefore) 'AutoEdit mode must still prompt for run_command.'

    $script:AgentPermission = 'Auto'
    $promptsBefore = $script:prompts
    $autoCmd = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($autoCmd.status -eq 'executed' -and $script:prompts -eq $promptsBefore) 'Auto mode should execute run_command without prompting.'

    $call.function.arguments = '{"command":"1..320 | ForEach-Object { $_ }"}'
    $truncCmd = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($truncCmd.truncated -and [bool]$truncCmd.full_output_path -and (Test-Path -LiteralPath (Join-Path $workspacePath $truncCmd.full_output_path))) 'Truncated run_command did not save full output log.'
}
finally {
    Remove-TestEnvironment -Env $envData
}
