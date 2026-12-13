$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\TestHelpers.ps1"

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
    $script:approval = ''
    $script:prompts = 0
    function Read-Host {
        param($Prompt)
        $script:prompts++
        if ($script:approval -is [array]) {
            $next = $script:approval[0]
            if ($script:approval.Count -le 1) { $script:approval = '' }
            else { $script:approval = @($script:approval[1..($script:approval.Count - 1)]) }
            return $next
        }
        return $script:approval
    }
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

    # Task 18: Windows -Command quoting matches the previous inline escape and never adds -ExecutionPolicy.
    $savedQuoteOs = Get-Item -LiteralPath 'Env:OS' -ErrorAction SilentlyContinue
    try {
        $quoteCmd = 'say "hi"\'
        $env:OS = 'Windows_NT'
        $windowsArgs = Get-AgentCommandArguments -CommandText $quoteCmd
        $expectedWindows = '-NoProfile -NonInteractive -Command "say \"hi\"\\"'
        Assert-True ($windowsArgs -is [string]) 'Windows command arguments were not one string.'
        Assert-True ($windowsArgs -eq $expectedWindows) "Windows escape changed for a command containing say `"hi`": $windowsArgs"
        Assert-True (($windowsArgs -notmatch 'ExecutionPolicy') -and ($windowsArgs -notmatch 'Bypass')) 'Get-AgentCommandArguments added ExecutionPolicy or Bypass.'
        $env:OS = 'Other'
        $unixArgs = @(Get-AgentCommandArguments -CommandText $quoteCmd)
        Assert-True ($unixArgs.Count -eq 4 -and $unixArgs[0] -eq '-NoProfile' -and $unixArgs[1] -eq '-NonInteractive' -and $unixArgs[2] -eq '-Command' -and $unixArgs[3] -eq $quoteCmd) "Non-Windows arguments were not the four-element raw command."
        $unixJoined = $unixArgs -join ' '
        Assert-True (($unixJoined -notmatch 'ExecutionPolicy') -and ($unixJoined -notmatch 'Bypass')) 'Non-Windows arguments added ExecutionPolicy or Bypass.'

        # Task 3: Get-AgentWorkerArguments uses fixed -File -InternalWorker modes (never -EncodedCommand) and quotes Windows paths with spaces.
        $winWorkerPath = 'C:\Program Files\My "Agent"\my-agent.ps1'
        $env:OS = 'Windows_NT'
        foreach ($wMode in @('http', 'web', 'subagent')) {
            $winWorkerArgs = Get-AgentWorkerArguments -ScriptPath $winWorkerPath -WorkerMode $wMode
            $expectedWinWorker = "-NoProfile -NonInteractive -OutputFormat Text -File `"C:\Program Files\My \`"Agent\`"\my-agent.ps1`" -InternalWorker $wMode"
            Assert-True ($winWorkerArgs -is [string]) "Windows worker arguments for $wMode were not a single string."
            Assert-True ($winWorkerArgs -ceq $expectedWinWorker) "Windows worker arguments mismatch for ${wMode}: $winWorkerArgs"
            Assert-True (($winWorkerArgs -notmatch 'EncodedCommand') -and ($winWorkerArgs -notmatch 'ExecutionPolicy') -and ($winWorkerArgs -notmatch 'Bypass')) "Windows worker arguments included forbidden flags: $winWorkerArgs"
        }
        $env:OS = 'Other'
        $posixPlainPath = '/Users/me/shellossus/my-agent.ps1'
        $posixPlainArgs = @(Get-AgentWorkerArguments -ScriptPath $posixPlainPath -WorkerMode 'http')
        Assert-True ($posixPlainArgs.Count -eq 8 -and $posixPlainArgs[4] -ceq '-File' -and $posixPlainArgs[5] -ceq $posixPlainPath -and $posixPlainArgs[7] -ceq 'http') "POSIX plain worker arguments mismatch: $($posixPlainArgs -join '|')"
        $posixWorkerPath = '/Users/me/dir with spaces/my-agent.ps1'
        foreach ($wMode in @('http', 'web', 'subagent')) {
            $posixWorkerArgs = @(Get-AgentWorkerArguments -ScriptPath $posixWorkerPath -WorkerMode $wMode)
            Assert-True ($posixWorkerArgs.Count -eq 8 -and $posixWorkerArgs[0] -ceq '-NoProfile' -and $posixWorkerArgs[1] -ceq '-NonInteractive' -and $posixWorkerArgs[2] -ceq '-OutputFormat' -and $posixWorkerArgs[3] -ceq 'Text' -and $posixWorkerArgs[4] -ceq '-File' -and $posixWorkerArgs[5] -ceq "`"$posixWorkerPath`"" -and $posixWorkerArgs[6] -ceq '-InternalWorker' -and $posixWorkerArgs[7] -ceq $wMode) "POSIX spaced worker arguments mismatch for ${wMode}: $($posixWorkerArgs -join '|')"
            Assert-True ((($posixWorkerArgs -join ' ') -notmatch 'EncodedCommand') -and (($posixWorkerArgs -join ' ') -notmatch 'ExecutionPolicy') -and (($posixWorkerArgs -join ' ') -notmatch 'Bypass')) "POSIX worker arguments included forbidden flags."
        }
        foreach ($badMode in @('', 'eval', 'powershell', 'custom')) {
            $badModeThrew = $false
            try { $null = Get-AgentWorkerArguments -ScriptPath $posixWorkerPath -WorkerMode $badMode }
            catch { $badModeThrew = $true }
            Assert-True $badModeThrew "Get-AgentWorkerArguments accepted unsupported mode '$badMode'."
        }
        $emptyScriptThrew = $false
        try { $null = Get-AgentWorkerArguments -ScriptPath '   ' -WorkerMode 'http' }
        catch { $emptyScriptThrew = $true }
        Assert-True $emptyScriptThrew 'Get-AgentWorkerArguments accepted blank -ScriptPath.'
    }
    finally {
        if ($null -eq $savedQuoteOs) {
            Remove-Item -LiteralPath 'Env:OS' -ErrorAction SilentlyContinue
        }
        else {
            Set-Item -LiteralPath 'Env:OS' -Value ([string]$savedQuoteOs.Value)
        }
    }

    # Task 3: Resolve-StandaloneScriptPath resolves $script:BundledScriptPath (including renamed script in directory with spaces) and rejects missing/reparse candidates.
    $savedStandaloneOverride = $script:StandaloneScriptPath
    $savedBundledPath = $script:BundledScriptPath
    $spacedDir = Join-Path $testRoot 'folder with spaces'
    New-Item -ItemType Directory -Path $spacedDir -Force | Out-Null
    $renamedStandalone = Join-Path $spacedDir 'custom-agent.ps1'
    Copy-Item -LiteralPath "$PSScriptRoot\..\shellossus.ps1" -Destination $renamedStandalone -Force
    try {
        $script:StandaloneScriptPath = ''
        $script:BundledScriptPath = $renamedStandalone
        $resolvedBundled = Resolve-StandaloneScriptPath -Required
        Assert-True ($resolvedBundled -ceq (Get-Item -LiteralPath $renamedStandalone -Force).FullName) "Resolve-StandaloneScriptPath did not resolve renamed BundledScriptPath in spaced dir: '$resolvedBundled'"

        $script:StandaloneScriptPath = Join-Path $spacedDir 'does-not-exist.ps1'
        Assert-True ((Resolve-StandaloneScriptPath) -ceq '') 'Resolve-StandaloneScriptPath without -Required should return empty string when override path is missing.'
        $reqMissingThrew = $false
        try { $null = Resolve-StandaloneScriptPath -Required }
        catch { $reqMissingThrew = $true }
        Assert-True $reqMissingThrew 'Resolve-StandaloneScriptPath -Required did not throw when override path is missing.'
    }
    finally {
        $script:StandaloneScriptPath = $savedStandaloneOverride
        $script:BundledScriptPath = $savedBundledPath
        Remove-Item -LiteralPath $spacedDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    # Child shell publishes the current session values, including empty, and does not keep a stale parent value.
    $savedChildSessionId = $env:SHELLOSSUS_SESSION_ID
    $savedChildSessionFile = $env:SHELLOSSUS_SESSION_FILE
    $savedChildModel = $env:SHELLOSSUS_MODEL
    $savedChildReason = $env:SHELLOSSUS_REASONING_LEVEL
    $savedChildSKey = $env:SHELLOSSUS_API_KEY
    $savedChildOKey = $env:OPENAI_API_KEY
    $savedScriptSessionId = $script:ActiveSessionId
    $savedScriptSessionFile = $script:ActiveSessionFile
    $savedScriptModelId = $script:ActiveModelId
    $savedScriptReason = $script:ReasoningEffort
    try {
        $env:SHELLOSSUS_SESSION_ID = 'stale'
        $script:ActiveSessionId = ''
        $staleChild = Invoke-ShellCommand -Root $workspacePath -Command 'Write-Output $env:SHELLOSSUS_SESSION_ID'
        Assert-True (([string]$staleChild.output).Trim() -eq '') "Child inherited a stale SHELLOSSUS_SESSION_ID, got '$($staleChild.output)'."
        Assert-True ($env:SHELLOSSUS_SESSION_ID -eq 'stale') 'Parent SHELLOSSUS_SESSION_ID was not restored to stale.'

        $env:SHELLOSSUS_SESSION_FILE = 'stale-file'
        $script:ActiveSessionFile = ''
        $env:SHELLOSSUS_MODEL = 'stale-model'
        $script:ActiveModelId = ''
        $env:SHELLOSSUS_REASONING_LEVEL = 'stale-reason'
        $script:ReasoningEffort = ''
        $staleOthers = Invoke-ShellCommand -Root $workspacePath -Command 'Write-Output $env:SHELLOSSUS_SESSION_FILE; Write-Output $env:SHELLOSSUS_MODEL; Write-Output $env:SHELLOSSUS_REASONING_LEVEL'
        Assert-True (([string]$staleOthers.output).Trim() -eq '') "Child inherited a stale session file, model, or reasoning level, got '$($staleOthers.output)'."
        Assert-True ($env:SHELLOSSUS_SESSION_FILE -eq 'stale-file' -and $env:SHELLOSSUS_MODEL -eq 'stale-model' -and $env:SHELLOSSUS_REASONING_LEVEL -eq 'stale-reason') 'Parent session file, model, or reasoning level was not restored.'

        $script:ActiveSessionId = 'live-session'
        $script:ActiveSessionFile = 'live-file'
        $script:ActiveModelId = 'live-model'
        $script:ReasoningEffort = 'high'
        $liveChild = Invoke-ShellCommand -Root $workspacePath -Command 'Write-Output $env:SHELLOSSUS_SESSION_ID; Write-Output $env:SHELLOSSUS_SESSION_FILE; Write-Output $env:SHELLOSSUS_MODEL; Write-Output $env:SHELLOSSUS_REASONING_LEVEL'
        $liveLines = @(([string]$liveChild.output) -split "`r?`n" | Where-Object { $_ -ne '' })
        Assert-True ($liveLines.Count -eq 4 -and $liveLines[0] -eq 'live-session' -and $liveLines[1] -eq 'live-file' -and $liveLines[2] -eq 'live-model' -and $liveLines[3] -eq 'high') "Child did not see the current session values, got '$($liveChild.output)'."
        Assert-True ($env:SHELLOSSUS_SESSION_ID -eq 'stale' -and $env:SHELLOSSUS_SESSION_FILE -eq 'stale-file' -and $env:SHELLOSSUS_MODEL -eq 'stale-model' -and $env:SHELLOSSUS_REASONING_LEVEL -eq 'stale-reason') 'Parent session environment changed while publishing current session values.'

        $env:SHELLOSSUS_API_KEY = 'sec-s'
        $env:OPENAI_API_KEY = 'sec-o'
        $keyChild = Invoke-ShellCommand -Root $workspacePath -Command 'Write-Output $env:SHELLOSSUS_API_KEY; Write-Output $env:OPENAI_API_KEY'
        Assert-True (([string]$keyChild.output).Trim() -eq '') 'Invoke-ShellCommand did not scrub API keys from the child environment.'
        Assert-True ($env:SHELLOSSUS_API_KEY -eq 'sec-s' -and $env:OPENAI_API_KEY -eq 'sec-o') 'Invoke-ShellCommand did not restore API keys after the command.'
    }
    finally {
        $env:SHELLOSSUS_SESSION_ID = $savedChildSessionId
        $env:SHELLOSSUS_SESSION_FILE = $savedChildSessionFile
        $env:SHELLOSSUS_MODEL = $savedChildModel
        $env:SHELLOSSUS_REASONING_LEVEL = $savedChildReason
        $env:SHELLOSSUS_API_KEY = $savedChildSKey
        $env:OPENAI_API_KEY = $savedChildOKey
        $script:ActiveSessionId = $savedScriptSessionId
        $script:ActiveSessionFile = $savedScriptSessionFile
        $script:ActiveModelId = $savedScriptModelId
        $script:ReasoningEffort = $savedScriptReason
    }

    # A junction at .shellossus must not receive the truncated output log. Skip only when this OS cannot create a junction.
    $junctionRoot = Join-Path $testRoot 'junction-shell-ws'
    $junctionOutside = Join-Path $testRoot 'junction-shell-outside'
    New-Item -ItemType Directory -Path $junctionRoot, $junctionOutside -Force | Out-Null
    $dotJunction = Join-Path $junctionRoot '.shellossus'
    $junctionCreated = $false
    try {
        New-Item -ItemType Junction -Path $dotJunction -Target $junctionOutside -ErrorAction Stop | Out-Null
        $junctionItem = Get-Item -LiteralPath $dotJunction -Force -ErrorAction Stop
        if (($junctionItem.Attributes -band 1024) -eq 0) { throw 'Junction was not created.' }
        $junctionCreated = $true
    }
    catch {
        if ($env:OS -eq 'Windows_NT') { throw }
    }
    if ($junctionCreated) {
        try {
            $beforeJunction = @(Get-ChildItem -LiteralPath $junctionOutside -Force -ErrorAction SilentlyContinue)
            $junctionCmd = Invoke-ShellCommand -Root $junctionRoot -Command '1..320 | ForEach-Object { $_ }'
            $afterJunction = @(Get-ChildItem -LiteralPath $junctionOutside -Force -ErrorAction SilentlyContinue)
            Assert-True ($junctionCmd.truncated -and $null -eq $junctionCmd.full_output_path) 'Reparse .shellossus copied the output log.'
            Assert-True ($afterJunction.Count -eq $beforeJunction.Count) 'Junction target gained a new file from the output log.'
            Assert-True (([string]$junctionCmd.output).Trim().Length -gt 0) 'Command output was dropped when the output log was skipped.'
        }
        finally {
            $junctionItem = Get-Item -LiteralPath $dotJunction -Force -ErrorAction SilentlyContinue
            if ($junctionItem -and (($junctionItem.Attributes -band 1024) -ne 0)) {
                $junctionItem.Delete()
            }
        }
    }

    $call.function.arguments = '{"command":"Start-Sleep -Seconds 10","timeout_sec":1}'
    $timeoutRes = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($timeoutRes.status -eq 'timed_out' -and $timeoutRes.timed_out -eq $true) 'Hanging run_command was not terminated on timeout.'
    $script:AgentPermission = 'Ask'
    $script:approval = 'WRITE'

    # grep_files include filter, context_lines, and 500-file pagination.
    $call.function.name = 'grep_files'
    $call.function.arguments = '{"path":".","pattern":"two","include":"batch.txt","context_lines":1}'
    $ctxGrep = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($ctxGrep.matches.Count -eq 1 -and $ctxGrep.matches[0].context.Count -ge 2) 'grep_files include/context_lines failed.'

    # Context lines use the same 300-character cap as the match line.
    $longPre = 'P' * 2000
    $longPost = 'Q' * 2000
    Set-Content -LiteralPath (Join-Path $workspacePath 'longctx.txt') -Value ($longPre + "`n" + 'NEEDLE_CTX' + "`n" + $longPost) -Encoding UTF8 -NoNewline
    $call.function.arguments = '{"path":"longctx.txt","pattern":"NEEDLE_CTX","literal":true,"context_lines":1}'
    $longCtx = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    $longCtxMatch = $longCtx.matches[0]
    $preLen = [int]$longCtxMatch.context[0].Length
    $postLen = [int]$longCtxMatch.context[2].Length
    Assert-True ($longCtx.matches.Count -eq 1 -and $longCtxMatch.context.Count -eq 3 -and $longCtxMatch.context[1] -eq 'NEEDLE_CTX') 'grep_files did not return the long lines around the match.'
    Assert-True ($preLen -eq 303 -and $postLen -eq 303 -and $longCtx.lines_truncated -eq $true) "grep context lines were not capped at 300 chars (pre=$preLen post=$postLen lines_truncated=$($longCtx.lines_truncated))."
    Assert-True ($longCtxMatch.context[0] -eq (('P' * 300) + '...') -and $longCtxMatch.context[2] -eq (('Q' * 300) + '...')) 'grep context lines were not the first 300 characters plus an ellipsis.'
    Remove-Item -LiteralPath (Join-Path $workspacePath 'longctx.txt') -Force

    $grepDir501 = Join-Path $workspacePath 'grep501'
    New-Item -ItemType Directory -Path $grepDir501 -Force | Out-Null
    1..500 | ForEach-Object {
        $fname = Join-Path $grepDir501 ('f{0:D4}.txt' -f $_)
        Set-Content -LiteralPath $fname -Value 'haystack' -Encoding UTF8 -NoNewline
    }
    Set-Content -LiteralPath (Join-Path $grepDir501 'f0501.txt') -Value 'NEEDLE_501' -Encoding UTF8 -NoNewline
    $call.function.arguments = '{"path":"grep501","pattern":"NEEDLE_501","literal":true}'
    $g501Page1 = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($g501Page1.matches.Count -eq 0 -and $g501Page1.truncated -eq $true -and $g501Page1.truncation_reason -eq 'max_files' -and $g501Page1.files_scanned -eq 500 -and $g501Page1.total_files -eq 501 -and $g501Page1.next_file_offset -eq 500) 'grep_files did not report file-limit truncation on 501 files.'
    $call.function.arguments = '{"path":"grep501","pattern":"NEEDLE_501","literal":true,"file_offset":500}'
    $g501Page2 = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($g501Page2.matches.Count -eq 1 -and $g501Page2.truncated -eq $false -and $g501Page2.files_scanned -eq 1) 'grep_files failed to find match in 501st file using file_offset.'
    Set-Content -LiteralPath (Join-Path $grepDir501 'f0500.txt') -Value 'NEEDLE_501' -Encoding UTF8 -NoNewline
    $call.function.arguments = '{"path":"grep501","pattern":"NEEDLE_501","literal":true,"limit":1}'
    $combinedLimit = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($combinedLimit.truncation_reason -eq 'max_matches_and_max_files' -and $combinedLimit.files_scanned -eq 500 -and $combinedLimit.next_file_offset -eq 500 -and $combinedLimit.next_start_line -eq 1) 'Combined grep file/match limit lost the continuation cursor.'
    $call.function.arguments = '{"path":"grep501","pattern":"NEEDLE_501","literal":true,"limit":1,"file_offset":500,"start_line":1}'
    $combinedTail = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($combinedTail.matches.Count -eq 1 -and -not $combinedTail.truncated -and $combinedTail.matches[0].file -eq 'f0501.txt') 'Combined-limit continuation skipped the final file.'
    Remove-Item -LiteralPath $grepDir501 -Recurse -Force

    # Large file (>20,000 chars) edit_file and strict argument validation.
    $largePrefix = ('A' * 15000) + "`r`n"
    $largeSuffix = "`r`n" + ('B' * 15000)
    Set-Content -LiteralPath (Join-Path $workspacePath 'large.txt') -Value ($largePrefix + 'TARGET_LINE' + $largeSuffix) -Encoding UTF8 -NoNewline
    $call.function.name = 'edit_file'
    $call.function.arguments = '{"path":"large.txt","old_text":"TARGET_LINE","new_text":"REPLACED_LINE"}'
    $largeEdit = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($largeEdit.status -eq 'written') 'Editing a file larger than 20,000 chars failed.'
    Remove-Item -LiteralPath $largeEdit.backup -Force
    $largeAfter = Get-Content -LiteralPath (Join-Path $workspacePath 'large.txt') -Raw -Encoding UTF8
    Assert-True ($largeAfter.Length -gt 30000 -and $largeAfter.Contains('REPLACED_LINE')) 'Large file content corrupted after edit.'

    $call.function.name = 'write_file'
    $call.function.arguments = '{"path":"created.txt","content":"bad","overwrite":"false"}'
    $badBool = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($badBool.error -like '*must be a boolean*') 'String "false" was coerced to boolean instead of rejected.'
    $call.function.name = 'list_files'
    $call.function.arguments = '{"path":".","extra_field":1}'
    $badUnknown = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($badUnknown.error -like '*Unknown argument*') 'Unknown tool argument was not rejected.'

    # Multi-file and multi-step /undo conflict guards and retries.
    $script:AgentPermission = 'AutoEdit'
    $script:CurrentTurnWrites = @()
    Set-Content -LiteralPath (Join-Path $workspacePath 'manual-guard-1.txt') -Value 'v1-a' -Encoding UTF8 -NoNewline
    Set-Content -LiteralPath (Join-Path $workspacePath 'manual-guard-2.txt') -Value 'v1-b' -Encoding UTF8 -NoNewline
    $call.function.name = 'edit_file'
    $call.function.arguments = '{"path":"manual-guard-1.txt","old_text":"v1-a","new_text":"v2-a"}'
    $mgRes1 = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    $call.function.arguments = '{"path":"manual-guard-2.txt","old_text":"v1-b","new_text":"v2-b"}'
    $mgRes2 = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($mgRes1.status -eq 'written' -and $mgRes2.status -eq 'written') 'Setup for multi-file undo guard test failed.'
    Set-Content -LiteralPath (Join-Path $workspacePath 'manual-guard-1.txt') -Value 'v3-manual-user-edit' -Encoding UTF8 -NoNewline
    $mgUndoEntry = @{ messages = @(@{ role = 'system'; content = 'sys' }); writes = @($script:CurrentTurnWrites) }
    $mgState = @{ messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'edit' }) }
    $undoThrew = $false
    try {
        Invoke-AgentUndo -State $mgState -UndoEntry $mgUndoEntry
    }
    catch {
        $undoThrew = $true
    }
    Assert-True $undoThrew 'Invoke-AgentUndo must throw when manual edits would be overwritten.'
    Assert-True ((Test-Path -LiteralPath $mgRes1.backup) -and (Test-Path -LiteralPath $mgRes2.backup)) 'Failed undo deleted a backup file during preflight.'
    Assert-True ((Get-Content -LiteralPath (Join-Path $workspacePath 'manual-guard-1.txt') -Raw -Encoding UTF8) -eq 'v3-manual-user-edit') 'Undo overwrote manual user edits.'
    Copy-Item -LiteralPath $mgRes2.backup -Destination (Join-Path $workspacePath 'manual-guard-2.txt') -Force
    Remove-Item -LiteralPath $mgRes2.backup -Force
    $mgUndoEntry.writes[1].undone = $true
    Set-Content -LiteralPath (Join-Path $workspacePath 'manual-guard-1.txt') -Value 'v2-a' -Encoding UTF8 -NoNewline
    Invoke-AgentUndo -State $mgState -UndoEntry $mgUndoEntry
    Assert-True ($mgState.messages.Count -eq 1) 'Retry undo after resolving conflict did not restore message state.'
    Assert-True ((Get-Content -LiteralPath (Join-Path $workspacePath 'manual-guard-1.txt') -Raw -Encoding UTF8) -eq 'v1-a') 'Retry undo did not restore first file.'
    Assert-True ((Get-Content -LiteralPath (Join-Path $workspacePath 'manual-guard-2.txt') -Raw -Encoding UTF8) -eq 'v1-b') 'Retry undo did not preserve second file.'

    $script:CurrentTurnWrites = @()
    $call.function.name = 'write_file'
    $call.function.arguments = '{"path":"chain-create.txt","content":"step1"}'
    $cc1 = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    $call.function.name = 'edit_file'
    $call.function.arguments = '{"path":"chain-create.txt","old_text":"step1","new_text":"step2"}'
    $cc2 = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($cc1.status -eq 'written' -and $cc2.status -eq 'written') 'Setup for create+edit undo test failed.'
    $ccUndoEntry = @{ messages = @(@{ role = 'system'; content = 'sys' }); writes = @($script:CurrentTurnWrites) }
    $ccState = @{ messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'create and edit' }) }
    Invoke-AgentUndo -State $ccState -UndoEntry $ccUndoEntry
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $workspacePath 'chain-create.txt'))) 'Undo of create+edit did not remove the created file.'
    Assert-True (-not (Test-Path -LiteralPath $cc2.backup)) 'Undo of create+edit left intermediate backup behind.'

    Set-Content -LiteralPath (Join-Path $workspacePath 'chain-edit.txt') -Value 'orig-0' -Encoding UTF8 -NoNewline
    $script:CurrentTurnWrites = @()
    $call.function.name = 'edit_file'
    $call.function.arguments = '{"path":"chain-edit.txt","old_text":"orig-0","new_text":"edit-1"}'
    $ce1 = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    $call.function.arguments = '{"path":"chain-edit.txt","old_text":"edit-1","new_text":"edit-2"}'
    $ce2 = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($ce1.status -eq 'written' -and $ce2.status -eq 'written') 'Setup for edit+edit undo test failed.'
    $ceUndoEntry = @{ messages = @(@{ role = 'system'; content = 'sys' }); writes = @($script:CurrentTurnWrites) }
    $ceState = @{ messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'two edits' }) }
    Invoke-AgentUndo -State $ceState -UndoEntry $ceUndoEntry
    Assert-True ((Get-Content -LiteralPath (Join-Path $workspacePath 'chain-edit.txt') -Raw -Encoding UTF8) -eq 'orig-0') 'Undo of two sequential edits did not restore original content.'
    Assert-True ((-not (Test-Path -LiteralPath $ce1.backup)) -and (-not (Test-Path -LiteralPath $ce2.backup))) 'Undo of two sequential edits left backup files behind.'
    $script:AgentPermission = 'Ask'

    # Truncation helpers, Format-EditArguments, tool filtering, and .gitignore rules (including parent directories).
    Assert-True ((Format-ByteSize -Bytes 1536) -eq '1.5KB') 'Format-ByteSize failed.'
    $headRes = Invoke-TruncateHead -Content ("line1`nline2`nline3`nline4") -MaxLines 2 -MaxBytes 1000
    Assert-True ($headRes.truncated -and $headRes.truncated_by -eq 'lines' -and $headRes.output_lines -eq 2 -and $headRes.content -eq "line1`nline2") 'Invoke-TruncateHead lines limit failed.'
    $tailRes = Invoke-TruncateTail -Content ("line1`nline2`nline3`nline4") -MaxLines 2 -MaxBytes 1000
    Assert-True ($tailRes.truncated -and $tailRes.truncated_by -eq 'lines' -and $tailRes.output_lines -eq 2 -and $tailRes.content -eq "line3`nline4") 'Invoke-TruncateTail lines limit failed.'
    Assert-True ($headRes.truncatedBy -ceq $headRes.truncated_by -and $tailRes.truncatedBy -ceq $tailRes.truncated_by) 'truncated_by did not equal truncatedBy.'
    $headEmpty = Invoke-TruncateHead -Content ''
    $headUnder = Invoke-TruncateHead -Content "a`nb" -MaxLines 10 -MaxBytes 100
    $tailEmpty = Invoke-TruncateTail -Content ''
    $tailUnder = Invoke-TruncateTail -Content "a`nb" -MaxLines 10 -MaxBytes 100
    Assert-True ((-not $headEmpty.truncated) -and ($null -eq $headEmpty.truncatedBy) -and ($null -eq $headEmpty.truncated_by) -and (-not ($headEmpty.truncatedBy -is [string]))) 'Invoke-TruncateHead empty truncatedBy was not null.'
    Assert-True ((-not $headUnder.truncated) -and ($null -eq $headUnder.truncatedBy) -and ($null -eq $headUnder.truncated_by) -and (-not ($headUnder.truncatedBy -is [string]))) 'Invoke-TruncateHead under-limit truncatedBy was not null.'
    Assert-True ((-not $tailEmpty.truncated) -and ($null -eq $tailEmpty.truncatedBy) -and ($null -eq $tailEmpty.truncated_by) -and (-not ($tailEmpty.truncatedBy -is [string]))) 'Invoke-TruncateTail empty truncatedBy was not null.'
    Assert-True ((-not $tailUnder.truncated) -and ($null -eq $tailUnder.truncatedBy) -and ($null -eq $tailUnder.truncated_by) -and (-not ($tailUnder.truncatedBy -is [string]))) 'Invoke-TruncateTail under-limit truncatedBy was not null.'
    $lineTrunc = Invoke-TruncateLine -Line ('x' * 600) -MaxChars 500
    Assert-True ($lineTrunc.was_truncated -and $lineTrunc.text.EndsWith('... [truncated]')) 'Invoke-TruncateLine failed.'

    # ConvertTo-NormalizedObjectArray wraps one hashtable when the detector matches and leaves an int untouched.
    $wrappedOne = ConvertTo-NormalizedObjectArray -Value @{ name = 'solo' } -ItemNormalizer { param($Item) $Item } -SingleItemDetector { param($Item) $true }
    Assert-True (($wrappedOne -is [array]) -and ($wrappedOne.Count -eq 1) -and ($wrappedOne[0] -is [hashtable]) -and ($wrappedOne[0].name -eq 'solo')) 'ConvertTo-NormalizedObjectArray did not wrap a hashtable when the detector matched.'
    $untouchedInt = ConvertTo-NormalizedObjectArray -Value ([int]7) -ItemNormalizer { param($Item) $Item } -SingleItemDetector { param($Item) $true }
    Assert-True (($untouchedInt -is [int]) -and ($untouchedInt -eq 7)) 'ConvertTo-NormalizedObjectArray did not leave an int untouched.'

    $normArgs = Format-EditArguments -ArgsObj ([pscustomobject]@{ path = 'hello.txt'; oldText = 'a'; newText = 'b'; edits = '[{"oldText":"x","newText":"y"}]' })
    Assert-True ($normArgs.old_text -eq 'a' -and $normArgs.new_text -eq 'b' -and $normArgs.edits[0].old_text -eq 'x' -and $normArgs.edits[0].new_text -eq 'y') 'Format-EditArguments camelCase / JSON edits normalization failed.'
    $norm = Format-EditArguments -Arguments ([pscustomobject]@{
        path = 'a.txt'; old_text = 'keep'; oldText = 'drop'; new_text = 'N'; newText = 'D'
    })
    Assert-True ($norm.old_text -eq 'keep' -and $norm.new_text -eq 'N') 'camelCase alias clobbered canonical edit fields.'
    Assert-True ((-not $norm.ContainsKey('oldText')) -and (-not $norm.ContainsKey('newText'))) 'camelCase alias was kept beside canonical edit fields.'
    $normValidated = $true
    try { Test-AgentToolArguments -Name 'edit_file' -Arguments $norm } catch { $normValidated = $false }
    Assert-True $normValidated 'Canonical edit fields with aliases did not validate.'
    $normEdits = Format-EditArguments -Arguments ([pscustomobject]@{
        path = 'b.txt'
        edits = @([pscustomobject]@{ old_text = 'keep'; oldText = 'drop'; new_text = 'N'; newText = 'D' })
    })
    Assert-True ($normEdits.edits[0].old_text -eq 'keep' -and $normEdits.edits[0].new_text -eq 'N') 'camelCase alias clobbered canonical edits[] fields.'
    Assert-True ((-not $normEdits.edits[0].ContainsKey('oldText')) -and (-not $normEdits.edits[0].ContainsKey('newText'))) 'camelCase alias was kept beside canonical edits[] fields.'
    $editsValidated = $true
    try { Test-AgentToolArguments -Name 'edit_file' -Arguments $normEdits } catch { $editsValidated = $false }
    Assert-True $editsValidated 'Canonical edits[] fields with aliases did not validate.'
    # Get-Member lists oldText before old_text, so the canonical assignment used to win by accident.
    # Reversing that list puts each alias after its canonical name, which is the order that clobbered.
    $savedGetObjectPropertyNames = ${function:Get-ObjectPropertyNames}
    try {
        function Get-ObjectPropertyNames {
            param($InputObject)
            $names = @(& $savedGetObjectPropertyNames -InputObject $InputObject)
            $rev = @()
            for ($i = $names.Count - 1; $i -ge 0; $i--) { $rev += $names[$i] }
            return $rev
        }
        $normReversed = Format-EditArguments -Arguments ([pscustomobject]@{
            path = 'a.txt'; old_text = 'keep'; oldText = 'drop'; new_text = 'N'; newText = 'D'
        })
        Assert-True ($normReversed.old_text -eq 'keep' -and $normReversed.new_text -eq 'N') 'camelCase alias clobbered canonical edit fields.'
        $normReversedEdits = Format-EditArguments -Arguments ([pscustomobject]@{
            path = 'b.txt'
            edits = @([pscustomobject]@{ old_text = 'keep'; oldText = 'drop'; new_text = 'N'; newText = 'D' })
        })
        Assert-True ($normReversedEdits.edits[0].old_text -eq 'keep' -and $normReversedEdits.edits[0].new_text -eq 'N') 'camelCase alias clobbered canonical edits[] fields.'
    }
    finally {
        ${function:Get-ObjectPropertyNames} = $savedGetObjectPropertyNames
    }
    $script:EnabledTools = @('read', 'grep')
    $filteredTools = @(Get-AgentTools)
    Assert-True ($filteredTools.Count -eq 2) 'Tool filtering via $script:EnabledTools failed.'
    $capFiltered = Get-AgentCapabilities
    Assert-True ($capFiltered.tool_names.Count -eq 2 -and ($capFiltered.tool_names -join ',') -eq 'read_file,grep_files' -and (-not $capFiltered.can_write) -and (-not $capFiltered.can_exec)) 'Get-AgentCapabilities did not reflect $script:EnabledTools.'
    $script:EnabledTools = @()
    $script:AgentPermission = 'ReadOnly'
    $capRo = Get-AgentCapabilities
    Assert-True ($capRo.permission -eq 'ReadOnly' -and $capRo.tool_names.Count -eq 10 -and ($capRo.tool_names -contains 'memory') -and ($capRo.tool_names -contains 'ask_user') -and ($capRo.tool_names -contains 'todo') -and ($capRo.tool_names -contains 'fetch_url') -and ($capRo.tool_names -contains 'web_search') -and ($capRo.tool_names -contains 'run_agent') -and (-not $capRo.can_write) -and (-not $capRo.can_exec)) 'Get-AgentCapabilities in ReadOnly mode failed.'
    $script:AgentPermission = 'AutoEdit'
    $capAe = Get-AgentCapabilities
    Assert-True ($capAe.permission -eq 'AutoEdit' -and $capAe.can_write -and (-not $capAe.write_requires_confirmation) -and $capAe.exec_requires_confirmation) 'Get-AgentCapabilities in AutoEdit mode failed.'
    $script:NoTools = $true
    $capNoTools = Get-AgentCapabilities
    Assert-True ($capNoTools.no_tools -and $capNoTools.tool_names.Count -eq 0 -and $capNoTools.tools.Count -eq 0) 'Get-AgentCapabilities with $script:NoTools failed.'
    $script:NoTools = $false
    $script:AgentPermission = 'Ask'
    $envInfo = Get-AgentEnvironment -Root $workspacePath
    Assert-True ([bool]$envInfo.os -and [bool]$envInfo.ps_version -and ($envInfo.shell_exe -in @('powershell', 'pwsh')) -and [bool]$envInfo.shell_version -and $envInfo.workspace -eq (Get-Item -LiteralPath $workspacePath -Force).FullName) 'Get-AgentEnvironment did not return expected OS, PowerShell, shell, and workspace metadata.'
    $capWithEnv = Get-AgentCapabilities -Root $workspacePath
    Assert-True ($capWithEnv.environment.shell_exe -eq $envInfo.shell_exe -and $capWithEnv.environment.workspace -eq $envInfo.workspace) 'Get-AgentCapabilities did not include environment metadata.'

    $ignoreTestDir = Join-Path $workspacePath 'igtest'
    New-Item -ItemType Directory -Path (Join-Path $ignoreTestDir 'build') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $ignoreTestDir 'sub') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $ignoreTestDir '.gitignore') -Value @('# comment', 'build/', '*.log', '!keep.log') -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $ignoreTestDir 'build\out.txt') -Value 'findme_ignored' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $ignoreTestDir 'debug.log') -Value 'findme_ignored' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $ignoreTestDir 'keep.log') -Value 'findme_kept' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $ignoreTestDir 'sub\q1.sql') -Value 'SELECT 1' -Encoding UTF8
    $call = @{ id = 'ig-find'; function = @{ name = 'find_files'; arguments = '{"path":"igtest","pattern":"*.log"}' } }
    $igFind = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($igFind.count -eq 1 -and $igFind.files[0].relative_path -eq 'keep.log') '.gitignore negation (!) in find_files failed.'
    $call = @{ id = 'ig-pathglob'; function = @{ name = 'find_files'; arguments = '{"path":"igtest","pattern":"sub/*.sql"}' } }
    $igPathGlob = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($igPathGlob.count -eq 1 -and $igPathGlob.files[0].relative_path -eq 'sub/q1.sql') 'Path glob (sub/*.sql) in find_files failed.'
    $call = @{ id = 'ig-grep'; function = @{ name = 'grep_files'; arguments = '{"path":"igtest","pattern":"findme_"}' } }
    $igGrep = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($igGrep.matches.Count -eq 1 -and $igGrep.matches[0].file -eq 'keep.log') '.gitignore filtering in grep_files failed.'
    Remove-Item -LiteralPath $ignoreTestDir -Recurse -Force

    # Parent directory .gitignore rules apply when searching from a child directory (path = "a/b").
    $dirA = Join-Path $workspacePath 'a'
    $dirAB = Join-Path $dirA 'b'
    New-Item -ItemType Directory -Path $dirAB -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $dirA '.gitignore') -Value '*.log' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $dirAB 'private.log') -Value 'secret log token' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $dirAB 'keep.txt') -Value 'public log token' -Encoding UTF8
    $findSubCall = @{ id = 'f-sub'; function = @{ name = 'find_files'; arguments = '{"path":"a/b","pattern":"*"}' } }
    $findSubRes = Invoke-AgentTool -Root $workspacePath -Call $findSubCall | ConvertFrom-Json
    $findSubPaths = @($findSubRes.matches | ForEach-Object { $_.path })
    Assert-True (($findSubPaths -contains 'a/b/keep.txt') -and (-not ($findSubPaths -contains 'a/b/private.log'))) 'Parent directory .gitignore was ignored when find_files started in a/b.'
    $grepSubCall = @{ id = 'g-sub'; function = @{ name = 'grep_files'; arguments = '{"path":"a/b","pattern":"token"}' } }
    $grepSubRes = Invoke-AgentTool -Root $workspacePath -Call $grepSubCall | ConvertFrom-Json
    $grepSubPaths = @($grepSubRes.matches | ForEach-Object { $_.path })
    Assert-True (($grepSubPaths -contains 'a/b/keep.txt') -and (-not ($grepSubPaths -contains 'a/b/private.log'))) 'Parent directory .gitignore was ignored when grep_files started in a/b.'

    # Combined regex segments (Compress-IgnoreRules) and directory pruning before entry (.venv / build).
    $pruneDir = Join-Path $workspacePath 'prunetest'
    $venvSub = Join-Path (Join-Path $pruneDir '.venv') 'lib\site-packages\pkg'
    $srcSub = Join-Path $pruneDir 'src'
    New-Item -ItemType Directory -Path $venvSub -Force | Out-Null
    New-Item -ItemType Directory -Path $srcSub -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $pruneDir '.gitignore') -Value @('.venv/', '*.tmp', '*.bak') -Encoding UTF8
    Set-Content -LiteralPath (Join-Path (Join-Path $pruneDir '.venv') '.gitignore') -Value '!leaked.py' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $venvSub 'leaked.py') -Value 'PRUNE_TOKEN_123' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $srcSub 'app.py') -Value 'PRUNE_TOKEN_123' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $srcSub 'scratch.tmp') -Value 'PRUNE_TOKEN_123' -Encoding UTF8
    $compressedRules = @(Get-WorkspaceIgnoreRules -Root $pruneDir -SearchPath $pruneDir)
    Assert-True ($compressedRules.Count -eq 1 -and $compressedRules[0].combined -eq $true) 'Positive-only .gitignore rules should be compressed into a single combined regex segment.'
    $pruneFindCall = @{ id = 'p-find'; function = @{ name = 'find_files'; arguments = '{"path":"prunetest","pattern":"*.py"}' } }
    $pruneFindRes = Invoke-AgentTool -Root $workspacePath -Call $pruneFindCall | ConvertFrom-Json
    Assert-True ($pruneFindRes.count -eq 1 -and $pruneFindRes.files[0].relative_path -eq 'src/app.py') 'Pruned directory .venv was entered during find_files.'
    $pruneGrepCall = @{ id = 'p-grep'; function = @{ name = 'grep_files'; arguments = '{"path":"prunetest","pattern":"PRUNE_TOKEN_123"}' } }
    $pruneGrepRes = Invoke-AgentTool -Root $workspacePath -Call $pruneGrepCall | ConvertFrom-Json
    Assert-True ($pruneGrepRes.matches.Count -eq 1 -and $pruneGrepRes.matches[0].file -eq 'src/app.py') 'Pruned directory .venv or ignored .tmp file was scanned during grep_files.'
    Remove-Item -LiteralPath $pruneDir -Recurse -Force

    # Subagent tool (run_agent): argument normalization, validation, depth guard, single, parallel, pipeline, and shared /undo.
    $normSub = Format-RunAgentArguments -ArgsObj ([pscustomobject]@{
        agent = 'scout'
        task = 'Find entrypoints'
        maxSteps = 8
        tasks = '[{"agent":"reviewer","task":"Audit code"}]'
    })
    Assert-True ($normSub.role -eq 'scout' -and $normSub.prompt -eq 'Find entrypoints' -and $normSub.max_steps -eq 8 -and $normSub.parallel[0].role -eq 'reviewer' -and $normSub.parallel[0].prompt -eq 'Audit code') 'Format-RunAgentArguments alias normalization failed.'

    $badSubBoth = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'sub-bad1'; function = @{ name = 'run_agent'; arguments = '{"prompt":"a","parallel":[{"prompt":"b"}]}' } } | ConvertFrom-Json
    Assert-True ($badSubBoth.error -like '*only one execution mode*') 'run_agent did not reject multiple execution modes.'
    $badSubNone = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'sub-bad2'; function = @{ name = 'run_agent'; arguments = '{"role":"recon"}' } } | ConvertFrom-Json
    Assert-True ($badSubNone.error -like '*requires one of*') 'run_agent did not reject missing execution mode.'
    $badSubForkPar = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'sub-bad3'; function = @{ name = 'run_agent'; arguments = '{"context":"fork","parallel":[{"prompt":"x"}]}' } } | ConvertFrom-Json
    Assert-True ($badSubForkPar.error -like '*cannot be ''fork'' when using parallel*') 'run_agent did not reject context=fork with parallel[].'

    # Depth guard hides run_agent inside subagents.
    $script:SubagentDepth = 1
    try {
        Assert-True (-not (Test-IsToolEnabled -Name 'run_agent')) 'run_agent must be disabled when SubagentDepth >= MaxSubagentDepth.'
        $blockedSub = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'sub-depth'; function = @{ name = 'run_agent'; arguments = '{"prompt":"nested"}' } } | ConvertFrom-Json
        Assert-True ($blockedSub.error -like '*disabled*') 'Nested run_agent call at depth 1 was not blocked.'
    }
    finally {
        $script:SubagentDepth = 0
    }

    # Single recon (clamped to ReadOnly), pipeline ({previous} -> craft edit), parallel fan-out, and unified /undo rollback.
    $script:AgentPermission = 'AutoEdit'
    $script:CurrentTurnWrites = @()
    Set-Content -LiteralPath (Join-Path $workspacePath 'sub-target.txt') -Value 'OLD_TOKEN' -Encoding UTF8 -NoNewline
    $script:subMockStep = 0
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $script:subMockStep++
        $reqObj = $Body | ConvertFrom-Json
        $toolNamesInReq = @($reqObj.tools | ForEach-Object { $_.function.name })
        Assert-True ($toolNamesInReq -notcontains 'run_agent') 'Subagent request must not expose recursive run_agent tool.'
        if ($script:subMockStep -eq 1) {
            Assert-True ($toolNamesInReq -notcontains 'write_file') 'recon subagent must run in ReadOnly mode even when parent is AutoEdit.'
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = 'sr-1'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"sub-target.txt"}' } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:subMockStep -eq 2) {
            $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Found OLD_TOKEN in sub-target.txt' } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:subMockStep -eq 3) {
            Assert-True ($toolNamesInReq -contains 'edit_file') 'craft subagent in AutoEdit should have edit_file.'
            $userMsg = [string]$reqObj.messages[-1].content
            Assert-True ($userMsg.Contains('Found OLD_TOKEN in sub-target.txt')) 'Pipeline did not substitute {previous} output.'
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = 'sc-1'; type = 'function'; function = @{ name = 'edit_file'; arguments = '{"path":"sub-target.txt","old_text":"OLD_TOKEN","new_text":"NEW_FROM_SUBAGENT"}' } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:subMockStep -eq 4) {
            $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Replaced token in sub-target.txt' } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        else {
            $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = "Parallel worker step $($script:subMockStep)" } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
    }
    try {
        $pipeCall = @{
            id = 'sub-pipe'
            function = @{
                name = 'subagent'
                arguments = '{"chain":[{"agent":"scout","task":"Inspect sub-target.txt"},{"agent":"worker","task":"Update based on: {previous}"}]}'
            }
        }
        $pipeRes = Invoke-AgentTool -Root $workspacePath -Call $pipeCall | ConvertFrom-Json
        Assert-True ($pipeRes.status -eq 'completed' -and $pipeRes.mode -eq 'pipeline' -and $pipeRes.steps_count -eq 2) 'Pipeline run_agent execution failed.'
        Assert-True ($pipeRes.output -eq 'Replaced token in sub-target.txt' -and ($pipeRes.modified_files -contains 'sub-target.txt')) 'Pipeline did not report output or modified_files.'
        Assert-True ((Get-Content -LiteralPath (Join-Path $workspacePath 'sub-target.txt') -Raw -Encoding UTF8) -eq 'NEW_FROM_SUBAGENT') 'Subagent edit was not written to disk.'

        # Parent /undo reverts the subagent's file modification.
        $subUndoState = @{ messages = @(@{ role = 'system'; content = 'sys' }) }
        Invoke-AgentUndo -State $subUndoState -UndoEntry @{ messages = @(@{ role = 'system'; content = 'sys' }); writes = @($script:CurrentTurnWrites) }
        Assert-True ((Get-Content -LiteralPath (Join-Path $workspacePath 'sub-target.txt') -Raw -Encoding UTF8) -eq 'OLD_TOKEN') 'Parent /undo did not revert subagent file edit.'

        $parCall = @{
            id = 'sub-par'
            function = @{
                name = 'run_agent'
                arguments = '{"parallel":[{"role":"recon","prompt":"Check A"},{"role":"audit","prompt":"Check B"}]}'
            }
        }
        $parRes = Invoke-AgentTool -Root $workspacePath -Call $parCall | ConvertFrom-Json
        Assert-True ($parRes.status -eq 'completed' -and $parRes.mode -eq 'parallel' -and $parRes.tasks_count -eq 2 -and $parRes.output.Contains('Task 1 (recon)') -and $parRes.output.Contains('Task 2 (audit)')) 'Parallel run_agent execution failed.'

        # Regression (Item 8d): parallel and pipeline propagate non-completed statuses (step_limit_reached, loop_detected, error).
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = 'sl-1'; type = 'function'; function = @{ name = 'list_files'; arguments = '{"path":"."}' } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
            Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
        }
        $parLimitRes = Invoke-AgentTool -Root $workspacePath -Call @{
            id = 'sub-par-lim'
            function = @{ name = 'run_agent'; arguments = '{"max_steps":1,"parallel":[{"role":"recon","prompt":"Hit step limit"}]}' }
        } | ConvertFrom-Json
        Assert-True ($parLimitRes.status -eq 'step_limit_reached') "Expected parallel status=step_limit_reached when child task hit step limit, got $($parLimitRes.status)."

        $pipeLoopRes = Invoke-AgentTool -Root $workspacePath -Call @{
            id = 'sub-pipe-loop'
            function = @{ name = 'run_agent'; arguments = '{"max_steps":10,"pipeline":[{"role":"recon","prompt":"Hit loop"}]}' }
        } | ConvertFrom-Json
        Assert-True ($pipeLoopRes.status -eq 'loop_detected') "Expected pipeline status=loop_detected when child step hit loop, got $($pipeLoopRes.status)."

        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            throw 'Child subagent failure'
        }
        $parErrRes = Invoke-AgentTool -Root $workspacePath -Call @{
            id = 'sub-par-err'
            function = @{ name = 'run_agent'; arguments = '{"parallel":[{"role":"recon","prompt":"Fail task"}]}' }
        } | ConvertFrom-Json
        Assert-True ($parErrRes.status -eq 'error') "Expected parallel status=error when child task threw error, got $($parErrRes.status)."
        $parChild = $parErrRes.results[0]
        Assert-True ($parChild.role -eq 'recon' -and $parChild.permission -eq 'ReadOnly' -and $parChild.context -eq 'clean' -and $parChild.status -eq 'error') 'Parallel in-process error result did not keep role, ReadOnly permission, clean context, and error status.'
        Assert-True ($parChild.output -eq 'Subagent error: Child subagent failure') "Parallel error output prefix changed: $($parChild.output)"
        Assert-True ([int]$parChild.steps_used -eq 0 -and [int]$parChild.usage_input_tokens -eq 0 -and [int]$parChild.usage_output_tokens -eq 0) 'Parallel error result did not zero steps and usage.'
        Assert-True ($parChild.read_files -is [array] -and $parChild.read_files.Count -eq 0 -and $parChild.modified_files -is [array] -and $parChild.modified_files.Count -eq 0) 'Parallel error result file lists were not empty arrays.'

        $pipeErrRes = Invoke-AgentTool -Root $workspacePath -Call @{
            id = 'sub-pipe-err'
            function = @{ name = 'run_agent'; arguments = '{"pipeline":[{"role":"recon","prompt":"Fail step 1"},{"role":"recon","prompt":"Should not run"}]}' }
        } | ConvertFrom-Json
        Assert-True ($pipeErrRes.status -eq 'error' -and $pipeErrRes.steps_count -eq 1) "Expected pipeline status=error and early stop when step 1 failed, got status=$($pipeErrRes.status) steps=$($pipeErrRes.steps_count)."
        $pipeChild = $pipeErrRes.results[0]
        Assert-True ($pipeChild.role -eq 'recon' -and $pipeChild.permission -eq 'AutoEdit' -and $pipeChild.context -eq 'clean' -and $pipeChild.status -eq 'error') 'Pipeline error result did not pass the current AutoEdit permission and clean step context.'
        Assert-True ($pipeChild.output -eq 'Subagent error: Child subagent failure') "Pipeline error output prefix changed: $($pipeChild.output)"
        Assert-True ([int]$pipeChild.steps_used -eq 0 -and [int]$pipeChild.usage_input_tokens -eq 0 -and [int]$pipeChild.usage_output_tokens -eq 0) 'Pipeline error result did not zero steps and usage.'
        Assert-True ($pipeChild.read_files -is [array] -and $pipeChild.read_files.Count -eq 0 -and $pipeChild.modified_files -is [array] -and $pipeChild.modified_files.Count -eq 0) 'Pipeline error result file lists were not empty arrays.'

        $script:AgentPermission = 'Ask'
        $pipeForkRes = Invoke-AgentTool -Root $workspacePath -Call @{
            id = 'sub-pipe-err-fork'
            function = @{ name = 'run_agent'; arguments = '{"pipeline":[{"role":"audit","prompt":"Fail fork step","context":"fork"}]}' }
        } | ConvertFrom-Json
        $pipeForkChild = $pipeForkRes.results[0]
        Assert-True ($pipeForkRes.status -eq 'error' -and $pipeForkRes.steps_count -eq 1) 'Pipeline fork error did not stop at the failing step.'
        Assert-True ($pipeForkChild.role -eq 'audit' -and $pipeForkChild.permission -eq 'Ask' -and $pipeForkChild.context -eq 'fork' -and $pipeForkChild.output -eq 'Subagent error: Child subagent failure') 'Pipeline error result did not pass the current permission and step context.'
        $script:AgentPermission = 'AutoEdit'

        $directErr = @(New-SubagentErrorResult -Role 'recon' -Context 'clean' -Message 'Child subagent failure')
        Assert-True ($directErr.Count -eq 1) 'New-SubagentErrorResult unrolled its result.'
        $directOne = $directErr[0]
        $directKeys = @($directOne.Keys | Sort-Object) -join ','
        Assert-True ($directKeys -eq 'context,modified_files,output,permission,read_files,role,status,steps_used,usage_input_tokens,usage_output_tokens') "New-SubagentErrorResult keys changed: $directKeys"
        Assert-True ($directOne.permission -eq 'ReadOnly' -and $directOne.status -eq 'error' -and $directOne.output -eq 'Subagent error: Child subagent failure' -and $directOne.steps_used -eq 0 -and $directOne.usage_input_tokens -eq 0 -and $directOne.usage_output_tokens -eq 0) 'New-SubagentErrorResult default shape changed.'
        Assert-True ($directOne.read_files -is [array] -and $directOne.read_files.Count -eq 0 -and $directOne.modified_files -is [array] -and $directOne.modified_files.Count -eq 0) 'New-SubagentErrorResult did not return real empty arrays.'
        $explicitErr = New-SubagentErrorResult -Role 'audit' -Context 'fork' -Message 'Child subagent failure' -Permission 'Ask'
        Assert-True ($explicitErr.role -eq 'audit' -and $explicitErr.permission -eq 'Ask' -and $explicitErr.context -eq 'fork' -and $explicitErr.output -eq 'Subagent error: Child subagent failure') 'New-SubagentErrorResult did not keep explicit permission and context.'

        $slowWorkerScript = Join-Path $testRoot 'slow-subagent.ps1'
        $slowWorkerText = @'
param([Parameter(ValueFromRemainingArguments = $true)]$Remaining)
[Console]::Error.WriteLine('#< CLIXML')
Start-Sleep -Seconds 30
'@
        Set-Content -LiteralPath $slowWorkerScript -Value $slowWorkerText -Encoding Ascii
        $timedOutResults = @(Invoke-ParallelSubagentProcesses -Root $workspacePath -Tasks @(@{ role = 'recon'; prompt = 'Slow task' }) -ScriptPath $slowWorkerScript -TimeoutSec 1)
        Assert-True ($timedOutResults.Count -eq 1 -and $timedOutResults[0].status -eq 'timed_out' -and $timedOutResults[0].output -eq 'Subagent timed out after 1s.') "Expected timed_out status and timeout message from Invoke-ParallelSubagentProcesses, got status=$($timedOutResults[0].status) output=$($timedOutResults[0].output)."
        Assert-True ((Resolve-SubagentAggregateStatus -Results $timedOutResults) -eq 'timed_out') 'Resolve-SubagentAggregateStatus did not return timed_out.'
        Assert-True ((Resolve-SubagentAggregateStatus -Results @(@{ status = 'completed' }, @{ status = 'step_limit_reached' }, @{ status = 'timed_out' })) -eq 'timed_out') 'Resolve-SubagentAggregateStatus did not prioritize timed_out above step_limit_reached.'
        Assert-True ((Resolve-SubagentAggregateStatus -Results @(@{ status = 'timed_out' }, @{ status = 'error' })) -eq 'error') 'Resolve-SubagentAggregateStatus did not prioritize error above timed_out.'
    }
    finally {
        Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
        $script:AgentPermission = 'Ask'
    }

    # TUI tool card and unified diff rendering in text mode.
    $script:tuiCaptured = @()
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
        $text = ($Object | ForEach-Object { [string]$_ }) -join ' '
        $script:tuiCaptured += (Strip-AnsiCodes -Text $text)
    }
    try {
        $script:OutputMode = 'text'
        $script:AgentPermission = 'AutoEdit'
        Set-Content -LiteralPath (Join-Path $workspacePath 'tui-diff.txt') -Value "alpha`nbeta`ngamma" -Encoding UTF8 -NoNewline
        $null = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'tui-r'; function = @{ name = 'read_file'; arguments = '{"path":"tui-diff.txt"}' } }
        $null = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'tui-e'; function = @{ name = 'edit_file'; arguments = '{"path":"tui-diff.txt","old_text":"beta","new_text":"BETA_NEW"}' } }
        $joinedTui = $script:tuiCaptured -join "`n"
        Assert-True ($joinedTui.Contains('read_file') -and $joinedTui.Contains('3 lines')) "Expected TUI tool card for read_file, got: $joinedTui"
        Assert-True ($joinedTui.Contains('DIFF edit_file: tui-diff.txt +1 -1') -and $joinedTui.Contains('- beta') -and $joinedTui.Contains('+ BETA_NEW')) "Expected unified diff card for edit_file, got: $joinedTui"
    }
    finally {
        $script:AgentPermission = 'Ask'
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
    }

    # Web tools: fetch_url (HTML stripping, entity decoding, scheme guard) and web_search.
    Assert-True ((ConvertTo-UrlEncodedString -Text 'a b?') -eq 'a+b%3F') 'ConvertTo-UrlEncodedString failed.'
    $supplementary = ([string][char]0xD83D) + ([string][char]0xDE00)
    Assert-True ((ConvertTo-UrlEncodedString -Text $supplementary) -eq '%F0%9F%98%80') 'Search Unicode surrogate encoding failed.'
    $badSurrogateRejected = $false
    try { $null = ConvertTo-UrlEncodedString -Text ([string][char]0xD83D) } catch { $badSurrogateRejected = $true }
    Assert-True $badSurrogateRejected 'An invalid Unicode surrogate was accepted.'
    $cleanHtml = ConvertFrom-HtmlToText -Html '<html><head><style>body{}</style><script>alert(1)</script></head><body><h1>Title</h1><p>Hello &amp; world</p></body></html>'
    Assert-True ($cleanHtml.Contains('Title') -and $cleanHtml.Contains('Hello & world') -and (-not $cleanHtml.Contains('alert(1)'))) "ConvertFrom-HtmlToText unexpected: $cleanHtml"

    $badSchemeRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-bad'; function = @{ name = 'fetch_url'; arguments = '{"url":"file:///etc/passwd"}' } } | ConvertFrom-Json
    Assert-True ($badSchemeRes.error -like '*http*') 'fetch_url must reject non-http/https URLs.'

    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        if ($Uri -like '*duckduckgo*') {
            $ddgHtml = '<div class="result"><a class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.com%2Fdocs">Example Docs</a><a class="result__snippet">Official documentation snippet.</a></div>'
            Set-Content -LiteralPath $OutFile -Value $ddgHtml -Encoding UTF8 -NoNewline
        }
        else {
            $pageHtml = '<html><body><h1>Guide</h1><p>PowerShell 5.1 guide text.</p></body></html>'
            Set-Content -LiteralPath $OutFile -Value $pageHtml -Encoding UTF8 -NoNewline
        }
    }
    $script:WebDownloadUseHostCommand = $true
    $savedWebDownloadApproval = $script:AutoApproveWeb
    $script:AutoApproveWeb = $true
    try {
        $fetchRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-fetch'; function = @{ name = 'fetch_url'; arguments = '{"url":"https://example.com/docs"}' } } | ConvertFrom-Json
        Assert-True ($fetchRes.url -eq 'https://example.com/docs' -and $fetchRes.content.Contains('PowerShell 5.1 guide text.')) 'fetch_url failed to return cleaned page content.'

        $searchRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-search'; function = @{ name = 'web_search'; arguments = '{"query":"powershell 5.1","limit":5}' } } | ConvertFrom-Json
        Assert-True ($searchRes.count -eq 1 -and $searchRes.results[0].title -eq 'Example Docs' -and $searchRes.results[0].url -eq 'https://example.com/docs') 'web_search failed to parse search results.'

        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            Set-Content -LiteralPath $OutFile -Value ('a' * 2100000) -Encoding UTF8 -NoNewline
        }
        $largeFetch = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-large'; function = @{ name = 'fetch_url'; arguments = '{"url":"https://example.com/large"}' } } | ConvertFrom-Json
        Assert-True ($largeFetch.error -like '*exceeds*') 'fetch_url accepted an oversized response.'
        $largeSearch = Invoke-AgentTool -Root $workspacePath -Call @{ id = 's-large'; function = @{ name = 'web_search'; arguments = '{"query":"large"}' } } | ConvertFrom-Json
        Assert-True ($largeSearch.error -like '*exceeds*') 'web_search accepted an oversized response.'

        # Regression (Item 12a): Invoke-AgentWebDownload propagates HTTP/network failure reason instead of blind 'Web request failed.'
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            throw 'Response status code does not indicate success: 404 (Not Found).'
        }
        $errFetch = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-404'; function = @{ name = 'fetch_url'; arguments = '{"url":"https://example.com/missing"}' } } | ConvertFrom-Json
        Assert-True ($errFetch.error -like '*404*' -and $errFetch.error -like '*Not Found*') 'fetch_url did not surface HTTP 404 failure details.'

        # Regression (Item 12b): ConvertFrom-UrlEncodedString decodes multi-byte UTF-8 (Cyrillic and 4-byte UTF-8) in URLs and web_search results.
        $expectedCyrillicWord = ([string][char]0x0447) + ([string][char]0x0442) + ([string][char]0x043E) + '?'
        $decodedCyrUrl = ConvertFrom-UrlEncodedString -Text 'https%3A%2F%2Fru.wikipedia.org%2Fwiki%2F%D1%87%D1%82%D0%BE%3F'
        Assert-True ($decodedCyrUrl -eq ('https://ru.wikipedia.org/wiki/' + $expectedCyrillicWord)) 'ConvertFrom-UrlEncodedString failed to decode Cyrillic UTF-8 percent-encoded URL.'
        $expectedEmoji = ([string][char]0xD83D) + ([string][char]0xDE00)
        $decodedEmoji = ConvertFrom-UrlEncodedString -Text 'https://example.com/%F0%9F%98%80'
        Assert-True ($decodedEmoji -eq ('https://example.com/' + $expectedEmoji)) 'ConvertFrom-UrlEncodedString failed to decode 4-byte UTF-8 sequence into surrogate pair.'

        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $ddgUtf8Html = '<div class="result"><a class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fru.wikipedia.org%2Fwiki%2F%D1%87%D1%82%D0%BE%3F">Wiki Article</a><a class="result__snippet">UTF-8 snippet.</a></div>'
            Set-Content -LiteralPath $OutFile -Value $ddgUtf8Html -Encoding UTF8 -NoNewline
        }
        $utf8SearchRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-search-utf8'; function = @{ name = 'web_search'; arguments = '{"query":"utf8 test","limit":5}' } } | ConvertFrom-Json
        Assert-True ($utf8SearchRes.count -eq 1 -and $utf8SearchRes.results[0].url -eq ('https://ru.wikipedia.org/wiki/' + $expectedCyrillicWord)) 'web_search corrupted multi-byte UTF-8 URL in DuckDuckGo redirect.'

        # SHELLOSSUS_SEARCH_URL precedence (env > script:SearchUrl > DuckDuckGo), {query} placeholder, and JSON search formats.
        $savedToolSearchUrl = $script:SearchUrl
        $savedEnvSearchUrl = $env:SHELLOSSUS_SEARCH_URL
        $script:capturedSearchUris = @()
        $script:mockSearchBody = ''
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $script:capturedSearchUris += [string]$Uri
            Set-Content -LiteralPath $OutFile -Value $script:mockSearchBody -Encoding UTF8 -NoNewline
        }
        try {
            Remove-Item -LiteralPath 'Env:SHELLOSSUS_SEARCH_URL' -ErrorAction SilentlyContinue
            $script:SearchUrl = 'https://searx.example.com/search?q={query}&format=json'
            $script:mockSearchBody = '{"results":[{"title":"<b>PS 5.1</b> Ref","url":"https://docs.example.com/ps51","content":"Official <i>PowerShell</i> reference."},{"title":"Second","url":"https://docs.example.com/2","content":"Second item."}]}'
            $searxRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-searx'; function = @{ name = 'web_search'; arguments = '{"query":"powershell 5.1","limit":1}' } } | ConvertFrom-Json
            Assert-True ($script:capturedSearchUris[-1] -ceq 'https://searx.example.com/search?q=powershell+5.1&format=json') "web_search did not expand {query} from script:SearchUrl: $($script:capturedSearchUris[-1])"
            Assert-True ($searxRes.count -eq 1 -and $searxRes.results[0].title -ceq 'PS 5.1 Ref' -and $searxRes.results[0].url -ceq 'https://docs.example.com/ps51' -and $searxRes.results[0].snippet -ceq 'Official PowerShell reference.') 'web_search failed to parse SearXNG JSON results or respect limit.'

            # Env SHELLOSSUS_SEARCH_URL overrides script:SearchUrl; Brave-style nested web.results works.
            $env:SHELLOSSUS_SEARCH_URL = 'https://brave.example.com/res/v1/web/search?q='
            $script:mockSearchBody = '{"web":{"results":[{"title":"Brave Hit","url":"https://brave.example.com/hit","description":"Brave snippet text."}]}}'
            $braveRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-brave'; function = @{ name = 'web_search'; arguments = '{"query":"clm test","limit":5}' } } | ConvertFrom-Json
            Assert-True ($script:capturedSearchUris[-1] -ceq 'https://brave.example.com/res/v1/web/search?q=clm+test') "Env SHELLOSSUS_SEARCH_URL did not override script:SearchUrl: $($script:capturedSearchUris[-1])"
            Assert-True ($braveRes.count -eq 1 -and $braveRes.results[0].title -ceq 'Brave Hit' -and $braveRes.results[0].snippet -ceq 'Brave snippet text.') 'web_search failed to parse Brave-style JSON web.results.'

            # Top-level JSON array with link/snippet works, and code-like angle brackets in snippets are preserved.
            $script:mockSearchBody = '[{"title":"Array Hit","link":"https://array.example.com/1","snippet":"Check if (a < b && c > d) and vector<int> &amp; <b>bold</b>."}]'
            $arrRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-json-arr'; function = @{ name = 'web_search'; arguments = '{"query":"arr","limit":5}' } } | ConvertFrom-Json
            Assert-True ($arrRes.count -eq 1 -and $arrRes.results[0].url -ceq 'https://array.example.com/1' -and $arrRes.results[0].snippet -ceq 'Check if (a < b && c > d) and vector<int> & bold.') "web_search corrupted code angle brackets or HTML in JSON snippet: $($arrRes.results[0].snippet)"

            # Runtime env SHELLOSSUS_SEARCH_URL rejects authority hijack (missing path/query or {query} in host).
            foreach ($hijackSearchEnv in @('https://search.example.com', 'https://{query}.example.com/search')) {
                $env:SHELLOSSUS_SEARCH_URL = $hijackSearchEnv
                $hijackRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-hijack'; function = @{ name = 'web_search'; arguments = '{"query":".attacker.com","limit":5}' } } | ConvertFrom-Json
                Assert-True ([bool]$hijackRes.error) "Invoke-AgentWebSearch allowed unsafe runtime SHELLOSSUS_SEARCH_URL: $hijackSearchEnv"
            }
            $env:SHELLOSSUS_SEARCH_URL = 'https://brave.example.com/res/v1/web/search?q='

            # Malformed JSON response fails closed with a clear error.
            $script:mockSearchBody = '{"results":[{"title":"broken"'
            $badJsonRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-bad-json'; function = @{ name = 'web_search'; arguments = '{"query":"broken","limit":5}' } } | ConvertFrom-Json
            Assert-True ($badJsonRes.error -like '*invalid JSON*') "Malformed JSON search response did not fail closed: $($badJsonRes | ConvertTo-Json -Compress)"
        }
        finally {
            $script:SearchUrl = $savedToolSearchUrl
            if ($null -eq $savedEnvSearchUrl) { Remove-Item -LiteralPath 'Env:SHELLOSSUS_SEARCH_URL' -ErrorAction SilentlyContinue }
            else { $env:SHELLOSSUS_SEARCH_URL = $savedEnvSearchUrl }
            Remove-Variable -Name capturedSearchUris, mockSearchBody -Scope Script -ErrorAction SilentlyContinue
        }
    }
    finally {
        $script:AutoApproveWeb = $savedWebDownloadApproval
        Remove-Variable -Name WebDownloadUseHostCommand -Scope Script -ErrorAction SilentlyContinue
        Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
    }

    # Regression (Item 12c): SSRF protection blocks localhost, loopback, link-local metadata, private IPv4/IPv6, and obfuscated numeric IPs.
    foreach ($unsafeUrl in @(
        'http://localhost/admin',
        'http://localhost:8080/api',
        'http://sub.localhost/test',
        'http://127.0.0.1:9000/health',
        'http://169.254.169.254/latest/meta-data/',
        'http://10.0.0.1/internal',
        'http://172.16.0.1/secret',
        'http://172.31.255.254/secret',
        'http://192.168.1.1/router',
        'http://[::1]:8080/loopback',
        'http://[fe80::1]/linklocal',
        'http://[fd00::1]/ula',
        'http://2130706433/decimal-loopback',
        'http://0x7f000001/hex-loopback',
        'http://0177.0.0.1/octal-loopback',
        'http://metadata.google.internal/computeMetadata/v1/'
    )) {
        $ssrfThrew = $false
        try {
            $null = Test-SafeWebUrl -Url $unsafeUrl
        }
        catch {
            $ssrfThrew = $true
        }
        Assert-True $ssrfThrew "Test-SafeWebUrl failed to block unsafe SSRF URL: $unsafeUrl"
        $ssrfFetch = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-ssrf'; function = @{ name = 'fetch_url'; arguments = (@{ url = $unsafeUrl } | ConvertTo-Json -Compress) } } | ConvertFrom-Json
        Assert-True ($null -ne $ssrfFetch.error -and $ssrfFetch.error.Length -gt 0) "fetch_url did not block unsafe SSRF URL: $unsafeUrl"
    }

    # Web approval is independent of file approval and cancels without prompting in JSON mode.
    $savedApprovalWeb = $script:approval
    $savedPermWeb = $script:AgentPermission
    $savedModeWeb = $script:OutputMode
    try {
        $script:approval = 'n'
        $script:AgentPermission = 'Ask'
        $askCancelFetch = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-ask-no'; function = @{ name = 'fetch_url'; arguments = '{"url":"https://example.com/docs"}' } } | ConvertFrom-Json
        Assert-True ($askCancelFetch.status -eq 'cancelled') 'fetch_url in Ask mode did not cancel when declined.'
        $askCancelSearch = Invoke-AgentTool -Root $workspacePath -Call @{ id = 's-ask-no'; function = @{ name = 'web_search'; arguments = '{"query":"powershell"}' } } | ConvertFrom-Json
        Assert-True ($askCancelSearch.status -eq 'cancelled') 'web_search in Ask mode did not cancel when declined.'

        $script:AgentPermission = 'ReadOnly'
        $roCancelFetch = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-ro-no'; function = @{ name = 'fetch_url'; arguments = '{"url":"https://example.com/docs"}' } } | ConvertFrom-Json
        Assert-True ($roCancelFetch.status -eq 'cancelled') 'fetch_url in ReadOnly mode did not require confirmation.'

        $script:AgentPermission = 'AutoEdit'
        $webConfirm = Request-AgentWebConfirmation -ToolName 'fetch_url' -Target 'https://example.com/docs'
        Assert-True (-not $webConfirm.approved -and ($webConfirm.response | ConvertFrom-Json).status -eq 'cancelled') 'AutoEdit bypassed web confirmation.'
        $script:OutputMode = 'json'
        $script:approval = $null
        $promptCount = $script:prompts
        foreach ($mode in @('Ask', 'AutoEdit')) {
            $script:AgentPermission = $mode
            $webConfirm = Request-AgentWebConfirmation -ToolName 'fetch_url' -Target 'https://example.com/docs'
            Assert-True (-not $webConfirm.approved -and ($webConfirm.response | ConvertFrom-Json).status -eq 'cancelled' -and $script:prompts -eq $promptCount) "Web confirmation in JSON mode under $mode did not cancel immediately."
        }
        $script:AgentPermission = 'Auto'
        Assert-True ((Request-AgentWebConfirmation -ToolName 'fetch_url' -Target 'https://example.com/docs').approved) 'Auto mode did not approve a web request.'
    }
    finally {
        $script:approval = $savedApprovalWeb
        $script:AgentPermission = $savedPermWeb
        $script:OutputMode = $savedModeWeb
    }

    # Todo tool: aliases, argument normalization, validation, and checklist execution.
    Assert-True ((Resolve-ToolCanonicalName -Name 'manage_todo') -eq 'todo') 'Resolve-ToolCanonicalName manage_todo alias failed.'
    Assert-True ((Resolve-ToolCanonicalName -Name 'todos') -eq 'todo') 'Resolve-ToolCanonicalName todos alias failed.'
    Assert-True ((Resolve-ToolCanonicalName -Name 'tasks') -eq 'todo') 'Resolve-ToolCanonicalName tasks alias failed.'
    Assert-True ((Resolve-ToolCanonicalName -Name 'task_board') -eq 'todo') 'Resolve-ToolCanonicalName task_board alias failed.'

    $normTodoArgs = Format-TodoArguments -Arguments ([pscustomobject]@{ tasks = '[{"title":"Step 1","done":true},{"task":"Step 2","status":"in_progress"},{"text":"Step 3","status":"pending"}]' })
    Assert-True ($normTodoArgs.todos.Count -eq 3 -and $normTodoArgs.todos[0].content -eq 'Step 1' -and $normTodoArgs.todos[0].status -eq 'completed' -and $normTodoArgs.todos[1].content -eq 'Step 2' -and $normTodoArgs.todos[2].content -eq 'Step 3') 'Format-TodoArguments normalization failed.'

    $todoCall = @{
        id = 'td-1'
        function = @{
            name = 'todo'
            arguments = '{"todos":[{"content":"Setup environment","status":"completed"},{"content":"Implement feature","status":"in_progress"},{"content":"Add unit tests","status":"pending"}]}'
        }
    }
    $todoRes = Invoke-AgentTool -Root $workspacePath -Call $todoCall | ConvertFrom-Json
    Assert-True ($todoRes.success -and $todoRes.total -eq 3 -and $todoRes.completed -eq 1 -and $todoRes.in_progress -eq 1 -and $todoRes.pending -eq 1) 'Invoke-AgentTool todo execution failed.'
    Assert-True ($script:ActiveSessionTodos.Count -eq 3 -and $script:ActiveSessionTodos[0].content -eq 'Setup environment' -and $script:ActiveSessionTodos[0].status -eq 'completed') 'Invoke-AgentTool did not update $script:ActiveSessionTodos.'

    $badTodoCall = @{ id = 'td-bad'; function = @{ name = 'todo'; arguments = '{"todos":[{"content":"","status":"pending"}]}' } }
    $badTodoRes = Invoke-AgentTool -Root $workspacePath -Call $badTodoCall | ConvertFrom-Json
    Assert-True ($badTodoRes.error -like '*content*') 'todo tool did not reject empty content.'

    $badStatusCall = @{ id = 'td-bad-st'; function = @{ name = 'todo'; arguments = '{"todos":[{"content":"Valid task","status":"invalid_status"}]}' } }
    $badStatusRes = Invoke-AgentTool -Root $workspacePath -Call $badStatusCall | ConvertFrom-Json
    Assert-True ($badStatusRes.error -like '*status*') 'todo tool did not reject invalid status.'

    # Ask_user tool: aliases, argument normalization, plan-review approval, questions, and custom free text.
    Assert-True ((Resolve-ToolCanonicalName -Name 'ask') -eq 'ask_user') 'Resolve-ToolCanonicalName ask alias failed.'
    Assert-True ((Resolve-ToolCanonicalName -Name 'ask_user_question') -eq 'ask_user') 'Resolve-ToolCanonicalName ask_user_question alias failed.'
    Assert-True ((Resolve-ToolCanonicalName -Name 'plan_review') -eq 'ask_user') 'Resolve-ToolCanonicalName plan_review alias failed.'
    Assert-True ((Resolve-ToolCanonicalName -Name 'question') -eq 'ask_user') 'Resolve-ToolCanonicalName question alias failed.'

    $normAskQuestion = Format-AskUserArguments -Arguments ([pscustomobject]@{ question = 'Which framework?'; options = @('Pester 4', 'Pester 5') })
    Assert-True ($normAskQuestion.question -eq 'Which framework?' -and $normAskQuestion.intent -eq 'question' -and $normAskQuestion.options.Count -eq 2 -and $normAskQuestion.options[0].label -eq 'Pester 4' -and $normAskQuestion.allow_custom) 'Format-AskUserArguments question normalization failed.'

    $normPlanArgs = Format-AskUserArguments -Arguments ([pscustomobject]@{ prompt = 'Review refactor'; plan = "# Plan`n1. Do refactor" })
    Assert-True ($normPlanArgs.question -eq 'Review refactor' -and $normPlanArgs.intent -eq 'plan-review' -and $normPlanArgs.options.Count -eq 3 -and $normPlanArgs.options[0].value -eq 'Approve') 'Format-AskUserArguments plan-review default options failed.'

    $norm = Format-AskUserArguments -Arguments ([pscustomobject]@{
        question = 'Ship it?'
        plan_review = 'Do A then B'
    })
    Assert-True ($norm.intent -eq 'plan-review' -and $norm.plan -eq 'Do A then B') 'plan_review text was dropped.'

    $normPlanReview = Format-AskUserArguments -Arguments ([pscustomobject]@{
        question = 'Ship it?'
        planReview = 'Do A then B'
    })
    Assert-True ($normPlanReview.intent -eq 'plan-review' -and $normPlanReview.plan -eq 'Do A then B') 'planReview text was dropped.'

    $normPlanWins = Format-AskUserArguments -Arguments ([pscustomobject]@{
        question = 'Ship it?'
        plan = 'Original plan'
        plan_review = 'Do A then B'
    })
    Assert-True ($normPlanWins.intent -eq 'plan-review' -and $normPlanWins.plan -eq 'Original plan') 'plan lost to plan_review.'

    # A non-array options value must survive so the validator can reject it.
    $norm = Format-AskUserArguments -Arguments ([pscustomobject]@{ question = 'Q'; options = 123 })
    $threw = $false
    $throwText = ''
    try { Test-AgentToolArguments -Name 'ask_user' -Arguments $norm } catch { $threw = $true; $throwText = [string]$_.Exception.Message }
    Assert-True ($threw) 'options=123 was rewritten into Yes/No and passed validation.'
    Assert-True ($throwText -eq "Argument 'options' must be an array.") "options=123 validation error was: $throwText"

    $normFalseOpt = Format-AskUserArguments -Arguments ([pscustomobject]@{ question = 'Q'; options = $false })
    $threwFalseOpt = $false
    $throwTextFalse = ''
    try { Test-AgentToolArguments -Name 'ask_user' -Arguments $normFalseOpt } catch { $threwFalseOpt = $true; $throwTextFalse = [string]$_.Exception.Message }
    Assert-True ($threwFalseOpt) 'options=$false was rewritten into Yes/No and passed validation.'
    Assert-True ($throwTextFalse -eq "Argument 'options' must be an array.") "options=`$false validation error was: $throwTextFalse"

    # A JSON string of a scalar parses to a ValueType. It must stay a ValueType so validation rejects it.
    foreach ($badOpt in @('false', '123', 'true', '0')) {
        $normBadStr = Format-AskUserArguments -Arguments ([pscustomobject]@{ question = 'Q'; options = $badOpt })
        $threwBadStr = $false
        $throwBadStr = ''
        try { Test-AgentToolArguments -Name 'ask_user' -Arguments $normBadStr } catch { $threwBadStr = $true; $throwBadStr = [string]$_.Exception.Message }
        Assert-True ($threwBadStr) "options='$badOpt' was rewritten into Yes/No and passed validation."
        Assert-True ($throwBadStr -eq "Argument 'options' must be an array.") "options='$badOpt' validation error was: $throwBadStr"
    }

    $normJsonOpt = Format-AskUserArguments -Arguments ([pscustomobject]@{ question = 'Q'; options = '["A","B"]' })
    Assert-True ($normJsonOpt.options.Count -eq 2 -and $normJsonOpt.options[0].label -eq 'A' -and $normJsonOpt.options[1].value -eq 'B') 'JSON options array string was not normalized.'

    $normJsonObj = Format-AskUserArguments -Arguments ([pscustomobject]@{ question = 'Q'; options = '{"label":"Ship"}' })
    Assert-True ($normJsonObj.options.Count -eq 1 -and $normJsonObj.options[0].label -eq 'Ship' -and $normJsonObj.options[0].value -eq 'Ship') 'JSON options object string was not normalized.'

    $normEmptyArr = Format-AskUserArguments -Arguments ([pscustomobject]@{ question = 'Q'; options = '[]' })
    Assert-True ($normEmptyArr.options.Count -eq 2 -and $normEmptyArr.options[0].value -eq 'Yes' -and $normEmptyArr.options[1].value -eq 'No') 'Empty JSON options array did not become Yes/No.'

    $normEmptyPlan = Format-AskUserArguments -Arguments ([pscustomobject]@{ question = 'Q'; intent = 'plan-review'; options = '[]' })
    Assert-True ($normEmptyPlan.options.Count -eq 3 -and $normEmptyPlan.options[0].value -eq 'Approve') 'Empty JSON options array did not use plan-review defaults.'

    $normLabelOpt = Format-AskUserArguments -Arguments ([pscustomobject]@{ question = 'Q'; options = ([pscustomobject]@{ label = 'Ship' }) })
    Assert-True ($normLabelOpt.options.Count -eq 1 -and $normLabelOpt.options[0].label -eq 'Ship' -and $normLabelOpt.options[0].value -eq 'Ship') 'Single labeled options object was not normalized.'

    $normOmitOpt = Format-AskUserArguments -Arguments ([pscustomobject]@{ question = 'Q' })
    Assert-True ($normOmitOpt.intent -eq 'question' -and $normOmitOpt.options.Count -eq 2 -and $normOmitOpt.options[0].value -eq 'Yes' -and $normOmitOpt.options[1].value -eq 'No') 'Omitted options did not become Yes/No.'

    $normOmitPlanOpt = Format-AskUserArguments -Arguments ([pscustomobject]@{ question = 'Q'; intent = 'plan-review' })
    Assert-True ($normOmitPlanOpt.intent -eq 'plan-review' -and $normOmitPlanOpt.options.Count -eq 3 -and $normOmitPlanOpt.options[0].value -eq 'Approve' -and $normOmitPlanOpt.options[1].value -eq 'Revise' -and $normOmitPlanOpt.options[2].value -eq 'Decline') 'Omitted plan-review options did not use the plan-review defaults.'

    # Test execution: plan approval by index '1'
    $script:approval = '1'
    $planCall = @{
        id = 'ask-plan-1'
        function = @{
            name = 'ask_user'
            arguments = '{"question":"Approve refactoring plan?","intent":"plan-review","plan":"# Refactor Plan\n1. Add tests\n2. Modify src"}'
        }
    }
    $planRes = Invoke-AgentTool -Root $workspacePath -Call $planCall | ConvertFrom-Json
    Assert-True ($planRes.question -eq 'Approve refactoring plan?' -and $planRes.intent -eq 'plan-review' -and $planRes.approved -and $planRes.answer -eq 'Approve' -and (-not $planRes.cancelled)) 'ask_user plan approval failed.'

    foreach ($explicitChoice in @('approve', 'Approve (Recommended)')) {
        $script:approval = $explicitChoice
        $planRes = Invoke-AgentTool -Root $workspacePath -Call $planCall | ConvertFrom-Json
        Assert-True ($planRes.approved -and $planRes.answer -eq 'Approve' -and $null -eq $planRes.custom) "Exact plan choice was not approved: $explicitChoice"
    }
    foreach ($feedback in @('Approve only after you remove the migration', 'Okay, but do not implement yet', 'Yes', 'Appr')) {
        $script:approval = $feedback
        $planRes = Invoke-AgentTool -Root $workspacePath -Call $planCall | ConvertFrom-Json
        Assert-True (-not $planRes.approved -and -not $planRes.cancelled -and $planRes.answer -ceq $feedback -and $planRes.custom -ceq $feedback) "Free text was not returned as feedback: $feedback"
    }
    $script:approval = @('4', 'Approve')
    $planRes = Invoke-AgentTool -Root $workspacePath -Call $planCall | ConvertFrom-Json
    Assert-True (-not $planRes.approved -and -not $planRes.cancelled -and $planRes.custom -ceq 'Approve') 'Custom feedback matching an option was treated as approval.'

    $strictPlan = @{ function = @{ name = 'ask_user'; arguments = '{"question":"Approve?","intent":"plan-review","allow_custom":false}' } }
    $script:approval = 'Appr'
    $planRes = Invoke-AgentTool -Root $workspacePath -Call $strictPlan | ConvertFrom-Json
    Assert-True (-not $planRes.approved -and $planRes.cancelled) 'A prefix selected an approval option with custom responses disabled.'

    $conditionalPlan = @{ function = @{ name = 'ask_user'; arguments = '{"question":"Approve?","intent":"plan-review","options":[{"label":"Approve","value":"Approve"},{"label":"Approve only after removing the migration","value":"Approve"},{"label":"Yes, after revision","value":"Yes, after revision"}]}' } }
    foreach ($choice in @('2', '3', 'Approve')) {
        $script:approval = $choice
        $planRes = Invoke-AgentTool -Root $workspacePath -Call $conditionalPlan | ConvertFrom-Json
        Assert-True (-not $planRes.approved -and -not $planRes.cancelled) "Conditional or ambiguous plan choice was approved: $choice"
    }

    # Test execution: choice by label
    $script:approval = 'Pester 5'
    $qCall = @{
        id = 'ask-q-1'
        function = @{
            name = 'ask_user'
            arguments = '{"question":"Select test framework","options":["Pester 4","Pester 5"]}'
        }
    }
    $qRes = Invoke-AgentTool -Root $workspacePath -Call $qCall | ConvertFrom-Json
    Assert-True ($qRes.answer -eq 'Pester 5' -and (-not $qRes.approved) -and (-not $qRes.cancelled)) 'ask_user question choice failed.'

    # Test execution: select 'Other' option by number (3) and provide custom response
    $script:approval = @('3', 'Mocha')
    $qOtherCall = @{
        id = 'ask-q-other'
        function = @{
            name = 'ask_user'
            arguments = '{"question":"Select test framework","options":["Pester 4","Pester 5"]}'
        }
    }
    $qOtherRes = Invoke-AgentTool -Root $workspacePath -Call $qOtherCall | ConvertFrom-Json
    Assert-True ($qOtherRes.answer -eq 'Mocha' -and $qOtherRes.custom -eq 'Mocha' -and (-not $qOtherRes.approved) -and (-not $qOtherRes.cancelled)) 'ask_user Other choice failed.'

    # Test execution: custom free-text feedback
    $script:approval = 'Please add backward compatibility'
    $customCall = @{
        id = 'ask-custom-1'
        function = @{
            name = 'ask_user'
            arguments = '{"question":"Approve changes?","intent":"plan-review"}'
        }
    }
    $customRes = Invoke-AgentTool -Root $workspacePath -Call $customCall | ConvertFrom-Json
    Assert-True ($customRes.custom -eq 'Please add backward compatibility' -and (-not $customRes.approved) -and (-not $customRes.cancelled)) 'ask_user custom feedback failed.'

    # Test execution: cancel on empty input
    $script:approval = ''
    $cancelCall = @{
        id = 'ask-cancel-1'
        function = @{
            name = 'ask_user'
            arguments = '{"question":"Continue?"}'
        }
    }
    $cancelRes = Invoke-AgentTool -Root $workspacePath -Call $cancelCall | ConvertFrom-Json
    Assert-True ($cancelRes.cancelled -and $null -eq $cancelRes.answer) 'ask_user cancellation failed.'

    # Validation: empty question rejected
    $badAskCall = @{ id = 'ask-bad'; function = @{ name = 'ask_user'; arguments = '{"question":""}' } }
    $badAskRes = Invoke-AgentTool -Root $workspacePath -Call $badAskCall | ConvertFrom-Json
    Assert-True ($badAskRes.error -like '*question*') 'ask_user tool did not reject empty question.'

    # Regression: ask_user in -Mode json must return status=cancelled immediately without calling Read-Host.
    $prevModeAsk = $script:OutputMode
    $script:OutputMode = 'json'
    $savedApprovalAsk = $script:approval
    $script:approval = $null
    try {
        $jsonAskRes = Invoke-AgentTool -Root $workspacePath -Call $cancelCall | ConvertFrom-Json
        Assert-True ($jsonAskRes.status -eq 'cancelled' -and $jsonAskRes.cancelled -and (-not $jsonAskRes.approved) -and $null -eq $jsonAskRes.answer) 'ask_user in JSON mode did not cancel immediately.'
    }
    finally {
        $script:OutputMode = $prevModeAsk
        $script:approval = $savedApprovalAsk
    }

    # memory tool tests
    Assert-True ((Resolve-ToolCanonicalName 'memory') -eq 'memory') 'Canonical memory name resolution failed.'
    Assert-True ((Resolve-ToolCanonicalName 'remember') -eq 'memory') 'Canonical remember alias resolution failed.'
    Assert-True ((Resolve-ToolCanonicalName 'manage_memory') -eq 'memory') 'Canonical manage_memory alias resolution failed.'
    Assert-True ((Resolve-ToolCanonicalName 'recall') -eq 'memory') 'Canonical recall alias resolution failed.'

    $memNorm = Format-MemoryArguments -ArgsObj ([pscustomobject]@{ note = 'Use UTF-8'; action = 'APPEND'; scope = 'WORKSPACE' })
    Assert-True ($memNorm.action -eq 'append' -and $memNorm.scope -eq 'workspace' -and $memNorm.content -eq 'Use UTF-8') 'Format-MemoryArguments normalization failed.'

    # view/clear switch the action only for $true or the strings true and 1. [bool]"false" is $true in PowerShell.
    $onlyFalse = Format-MemoryArguments -Arguments ([pscustomobject]@{ view = 'false' })
    Assert-True ($onlyFalse.action -eq 'append') 'view="false" became a view action.'
    $onlyTrue = Format-MemoryArguments -Arguments ([pscustomobject]@{ view = 'true' })
    Assert-True ($onlyTrue.action -eq 'view') 'view="true" did not select view.'
    $withAction = Format-MemoryArguments -Arguments ([pscustomobject]@{ action = 'save'; view = 'false' })
    Assert-True ($withAction.action -eq 'save') 'an explicit action was overwritten.'
    $saveRejected = $false
    $saveRejectText = ''
    try { Test-AgentToolArguments -Name 'memory' -Arguments $withAction } catch { $saveRejected = $true; $saveRejectText = [string]$_.Exception.Message }
    Assert-True $saveRejected 'action save became legal.'
    Assert-True ($saveRejectText -eq "action must be 'append', 'view', 'set', or 'clear'.") "action save validation error was: $saveRejectText"
    $viewZero = Format-MemoryArguments -Arguments ([pscustomobject]@{ view = '0' })
    Assert-True ($viewZero.action -eq 'append') 'view="0" became a view action.'
    $viewOne = Format-MemoryArguments -Arguments ([pscustomobject]@{ view = '1' })
    Assert-True ($viewOne.action -eq 'view') 'view="1" did not select view.'
    $viewFalseBool = Format-MemoryArguments -Arguments ([pscustomobject]@{ view = $false })
    Assert-True ($viewFalseBool.action -eq 'append') 'view=$false became a view action.'
    $viewTrueBool = Format-MemoryArguments -Arguments ([pscustomobject]@{ view = $true })
    Assert-True ($viewTrueBool.action -eq 'view') 'view=$true did not select view.'
    $viewIntOne = Format-MemoryArguments -Arguments ([pscustomobject]@{ view = 1 })
    Assert-True ($viewIntOne.action -eq 'append') 'view=1 (integer) became a view action.'
    $viewIntZero = Format-MemoryArguments -Arguments ([pscustomobject]@{ view = 0 })
    Assert-True ($viewIntZero.action -eq 'append') 'view=0 (integer) became a view action.'
    $viewUpper = Format-MemoryArguments -Arguments ([pscustomobject]@{ view = 'TRUE' })
    Assert-True ($viewUpper.action -eq 'view') 'view="TRUE" did not select view.'
    $viewMixedFalse = Format-MemoryArguments -Arguments ([pscustomobject]@{ view = 'False' })
    Assert-True ($viewMixedFalse.action -eq 'append') 'view="False" became a view action.'
    $clearFalse = Format-MemoryArguments -Arguments ([pscustomobject]@{ clear = 'false' })
    Assert-True ($clearFalse.action -eq 'append') 'clear="false" became a clear action.'
    $clearTrue = Format-MemoryArguments -Arguments ([pscustomobject]@{ clear = 'true' })
    Assert-True ($clearTrue.action -eq 'clear') 'clear="true" did not select clear.'
    $clearZero = Format-MemoryArguments -Arguments ([pscustomobject]@{ clear = '0' })
    Assert-True ($clearZero.action -eq 'append') 'clear="0" became a clear action.'
    $clearOne = Format-MemoryArguments -Arguments ([pscustomobject]@{ clear = '1' })
    Assert-True ($clearOne.action -eq 'clear') 'clear="1" did not select clear.'
    $clearFalseBool = Format-MemoryArguments -Arguments ([pscustomobject]@{ clear = $false })
    Assert-True ($clearFalseBool.action -eq 'append') 'clear=$false became a clear action.'
    $clearTrueBool = Format-MemoryArguments -Arguments ([pscustomobject]@{ clear = $true })
    Assert-True ($clearTrueBool.action -eq 'clear') 'clear=$true did not select clear.'
    $clearUpper = Format-MemoryArguments -Arguments ([pscustomobject]@{ clear = 'TRUE' })
    Assert-True ($clearUpper.action -eq 'clear') 'clear="TRUE" did not select clear.'
    $explicitOverTrue = Format-MemoryArguments -Arguments ([pscustomobject]@{ action = 'set'; view = 'true'; clear = 'true' })
    Assert-True ($explicitOverTrue.action -eq 'set') 'an explicit action lost to a true view flag.'
    $falseViewRealClear = Format-MemoryArguments -Arguments ([pscustomobject]@{ view = 'false'; clear = 'true' })
    Assert-True ($falseViewRealClear.action -eq 'clear') 'view="false" blocked a real clear flag.'

    # Regression (Task 14): a model-supplied user_initiated flag stays on the normalized object and is rejected.
    # Direct Invoke-AgentMemory and /memory keep passing the flag and skip Ask confirmation.
    $norm = Format-MemoryArguments -Arguments ([pscustomobject]@{ action = 'append'; content = 'x'; user_initiated = $true })
    $threw = $false
    try { Test-AgentToolArguments -Name 'memory' -Arguments $norm } catch { $threw = $_.Exception.Message -match 'user_initiated' }
    Assert-True ($threw) 'model-supplied user_initiated was stripped instead of rejected.'
    Assert-True ($norm.ContainsKey('user_initiated') -and ($norm.user_initiated -eq $true)) 'Format-MemoryArguments dropped user_initiated before validation.'

    $savedPermUserInit = $script:AgentPermission
    $savedApprovalUserInit = $script:approval
    $savedOutputUserInit = $script:OutputMode
    $savedActiveUserInit = $script:ActiveState
    $userInitRoot = Join-Path $workspacePath 'user-init-mem'
    New-Item -ItemType Directory -Path $userInitRoot -Force | Out-Null
    try {
        $script:OutputMode = 'text'
        $script:AgentPermission = 'Auto'
        $modelSupplied = Invoke-AgentTool -Root $userInitRoot -Call @{ id = 'mem-ui'; function = @{ name = 'memory'; arguments = '{"action":"append","content":"x","user_initiated":true}' } } | ConvertFrom-Json
        Assert-True ($modelSupplied.error -like '*Unknown argument*user_initiated*') "model tool call did not reject user_initiated: $($modelSupplied.error)"
        Assert-True ((-not (Test-Path -LiteralPath (Join-Path $userInitRoot 'MEMORY.md'))) -and (-not (Test-Path -LiteralPath (Join-Path $userInitRoot '.shellossus/MEMORY.md')))) 'model-supplied user_initiated wrote memory.'

        $script:AgentPermission = 'Ask'
        $script:approval = 'n'
        $promptsBeforeDecline = $script:prompts
        $declinedDirect = Invoke-AgentMemory -Root $userInitRoot -Arguments @{ action = 'append'; content = 'should-not-write' } | ConvertFrom-Json
        Assert-True ($declinedDirect.status -eq 'cancelled' -and (-not $declinedDirect.success) -and ($script:prompts -gt $promptsBeforeDecline)) 'Ask mode memory append without user_initiated did not require confirmation.'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $userInitRoot '.shellossus/MEMORY.md'))) 'declined direct memory append wrote a file.'

        $promptsBeforeUserInit = $script:prompts
        $userInitAsk = Invoke-AgentMemory -Root $userInitRoot -Arguments @{ action = 'append'; content = 'x'; user_initiated = $true } | ConvertFrom-Json
        Assert-True ($userInitAsk.success -and $userInitAsk.status -eq 'written' -and ($script:prompts -eq $promptsBeforeUserInit)) 'Ask mode treated a direct user_initiated memory call as unknown or required confirmation.'

        $script:AgentPermission = 'Auto'
        $userInitAuto = Invoke-AgentMemory -Root $userInitRoot -Arguments @{ action = 'append'; content = 'x'; user_initiated = $true } | ConvertFrom-Json
        Assert-True ($userInitAuto.success -and $userInitAuto.status -eq 'written' -and (-not ($userInitAuto.error -like '*Unknown argument*'))) 'Auto mode treated a direct user_initiated memory call as unknown.'

        $script:AgentPermission = 'Ask'
        $script:approval = 'n'
        $promptsBeforeReplMem = $script:prompts
        $replMemState = @{
            workspace = $userInitRoot
            messages = @(
                @{ role = 'system'; content = 'sys' }
            )
        }
        $script:ActiveState = $replMemState
        Invoke-ReplMemoryCommand -State $replMemState -RootPath $userInitRoot -ConfigDir $testRoot -MemArg 'add typed note'
        $replMemFile = Join-Path $userInitRoot '.shellossus/MEMORY.md'
        $replMemText = ''
        if (Test-Path -LiteralPath $replMemFile) { $replMemText = [string](Get-Content -LiteralPath $replMemFile -Raw -Encoding UTF8) }
        Assert-True (($script:prompts -eq $promptsBeforeReplMem) -and $replMemText.Contains('typed note')) 'user-typed /memory change required confirmation or was rejected.'
    }
    finally {
        $script:AgentPermission = $savedPermUserInit
        $script:approval = $savedApprovalUserInit
        $script:OutputMode = $savedOutputUserInit
        $script:ActiveState = $savedActiveUserInit
        if (Test-Path -LiteralPath $userInitRoot) {
            Remove-Item -LiteralPath $userInitRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    # append memory (also verify live Sync-AgentMemoryContext updates active system prompt)
    $script:approval = 'WRITE'
    $memSyncState = @{
        workspace = $workspacePath
        messages = @(
            @{ role = 'system'; content = (Build-SystemPrompt -Root $workspacePath -ConfigDir '') }
        )
    }
    $script:ActiveState = $memSyncState
    $memAppendCall = @{
        id = 'mem-1'
        function = @{
            name = 'memory'
            arguments = '{"action":"append","content":"Keep all scripts ASCII"}'
        }
    }
    $memAppendRes = Invoke-AgentTool -Root $workspacePath -Call $memAppendCall | ConvertFrom-Json
    Assert-True ($memAppendRes.success -and $memAppendRes.action -eq 'append' -and ($memAppendRes.memory -like '*Keep all scripts ASCII*')) 'memory append failed.'
    Assert-True ($memSyncState.messages[0].content.Contains('<memory source=') -and $memSyncState.messages[0].content.Contains('Keep all scripts ASCII')) 'memory append did not sync <memory> block in active system prompt.'

    # view memory
    $memViewCall = @{
        id = 'mem-2'
        function = @{
            name = 'memory'
            arguments = '{"action":"view"}'
        }
    }
    $memViewRes = Invoke-AgentTool -Root $workspacePath -Call $memViewCall | ConvertFrom-Json
    Assert-True ($memViewRes.success -and $memViewRes.action -eq 'view' -and ($memViewRes.memory -like '*Keep all scripts ASCII*')) 'memory view failed.'

    # clear memory
    $memClearCall = @{
        id = 'mem-3'
        function = @{
            name = 'memory'
            arguments = '{"action":"clear"}'
        }
    }
    $memClearRes = Invoke-AgentTool -Root $workspacePath -Call $memClearCall | ConvertFrom-Json
    Assert-True ($memClearRes.success -and $memClearRes.action -eq 'clear' -and -not $memClearRes.memory) 'memory clear failed.'
    Assert-True (-not $memSyncState.messages[0].content.Contains('Keep all scripts ASCII')) 'memory clear did not remove <memory> block from active system prompt.'
    $script:ActiveState = $null

    # ReadOnly blocks model memory append, while direct operator /memory commands remain allowed.
    $script:AgentPermission = 'ReadOnly'
    $roMemRes = Invoke-AgentTool -Root $workspacePath -Call $memAppendCall | ConvertFrom-Json
    Assert-True ($roMemRes.error -like '*ReadOnly*') 'ReadOnly mode did not block memory modification.'
    $roModelUiRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'mem-ro-ui'; function = @{ name = 'memory'; arguments = '{"action":"append","content":"nope","user_initiated":true}' } } | ConvertFrom-Json
    Assert-True ($roModelUiRes.error -like '*Unknown argument*user_initiated*') 'ReadOnly mode allowed model-supplied user_initiated.'
    $roReplMemRoot = Join-Path $testRoot 'mem-ro-repl'
    New-Item -ItemType Directory -Path $roReplMemRoot -Force | Out-Null
    $roReplState = @{ workspace = $roReplMemRoot; messages = @(@{ role = 'system'; content = 'sys' }) }
    try {
        Invoke-ReplMemoryCommand -State $roReplState -RootPath $roReplMemRoot -ConfigDir $testRoot -MemArg 'add operator note in readonly'
        $roReplMemFile = Join-Path $roReplMemRoot '.shellossus/MEMORY.md'
        Assert-True ((Test-Path -LiteralPath $roReplMemFile) -and (Get-Content -LiteralPath $roReplMemFile -Raw -Encoding UTF8).Contains('operator note in readonly') -and $roReplState.messages[0].content.Contains('operator note in readonly')) 'Operator /memory add failed in ReadOnly mode.'
        Invoke-ReplMemoryCommand -State $roReplState -RootPath $roReplMemRoot -ConfigDir $testRoot -MemArg 'clear'
        Assert-True (-not (Test-Path -LiteralPath $roReplMemFile)) 'Operator /memory clear failed in ReadOnly mode.'
    }
    finally {
        Remove-Item -LiteralPath $roReplMemRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    $script:AgentPermission = 'Ask'

    # Regression (Item 13a): memory mutations require confirmation in Ask mode and cancel in JSON mode.
    $script:approval = 'n'
    $declinedMemRes = Invoke-AgentTool -Root $workspacePath -Call $memAppendCall | ConvertFrom-Json
    Assert-True ($declinedMemRes.status -eq 'cancelled' -and (-not $declinedMemRes.success)) 'memory append in Ask mode did not cancel when declined.'
    $prevModeMem = $script:OutputMode
    $script:OutputMode = 'json'
    $script:approval = $null
    try {
        $jsonMemRes = Invoke-AgentTool -Root $workspacePath -Call $memAppendCall | ConvertFrom-Json
        Assert-True ($jsonMemRes.status -eq 'cancelled' -and (-not $jsonMemRes.success)) 'memory append in JSON mode under Ask permission did not cancel immediately.'
    }
    finally {
        $script:OutputMode = $prevModeMem
        $script:approval = 'WRITE'
    }

    # Regression (Item 13b): memory checks parent directory (.shellossus) for symlink/reparse-point traversal via Test-PathHasReparsePoint.
    $memSymlinkWs = Join-Path $testRoot 'mem-symlink-ws'
    $memOutsideDir = Join-Path $testRoot 'mem-outside-dir'
    New-Item -ItemType Directory -Path $memSymlinkWs -Force | Out-Null
    New-Item -ItemType Directory -Path $memOutsideDir -Force | Out-Null
    $dotShellLink = Join-Path $memSymlinkWs '.shellossus'
    $createdDirLink = $false
    try {
        New-Item -ItemType SymbolicLink -Path $dotShellLink -Target $memOutsideDir -ErrorAction Stop | Out-Null
        $createdDirLink = $true
    }
    catch {
        if ($env:OS -eq 'Windows_NT') {
            try {
                New-Item -ItemType Junction -Path $dotShellLink -Target $memOutsideDir -ErrorAction Stop | Out-Null
                $createdDirLink = $true
            }
            catch {
                $createdDirLink = $false
            }
        }
        else {
            $createdDirLink = $false
        }
    }
    if ($createdDirLink) {
        Assert-True (Test-PathHasReparsePoint -Path (Join-Path $dotShellLink 'MEMORY.md') -StopAt $memSymlinkWs) 'Test-PathHasReparsePoint failed to detect symlinked .shellossus parent directory.'
        $symlinkMemRes = Invoke-AgentTool -Root $memSymlinkWs -Call $memAppendCall | ConvertFrom-Json
        Assert-True ($symlinkMemRes.error -like '*Symlink*' -or $symlinkMemRes.error -like '*reparse*') 'memory append did not block symlinked .shellossus directory.'
    }

    # Regression (Item 14): Convert-IgnorePatternToRule supports character classes [...] in .gitignore.
    $ccRules = @(
        (Convert-IgnorePatternToRule -Line '*.[ch]'),
        (Convert-IgnorePatternToRule -Line '[Bb]uild/'),
        (Convert-IgnorePatternToRule -Line 'file[0-9].log'),
        (Convert-IgnorePatternToRule -Line '[!a-z].tmp')
    )
    Assert-True (Test-PathIgnored -RelativePath 'src/main.c' -IsDir $false -Rules $ccRules) 'Character class *.[ch] failed to match src/main.c.'
    Assert-True (Test-PathIgnored -RelativePath 'include/util.h' -IsDir $false -Rules $ccRules) 'Character class *.[ch] failed to match include/util.h.'
    Assert-True (-not (Test-PathIgnored -RelativePath 'src/main.cpp' -IsDir $false -Rules $ccRules)) 'Character class *.[ch] falsely matched src/main.cpp.'
    Assert-True (Test-PathIgnored -RelativePath 'Build' -IsDir $true -Rules $ccRules) 'Character class [Bb]uild/ failed to match Build/ directory.'
    Assert-True (Test-PathIgnored -RelativePath 'build' -IsDir $true -Rules $ccRules) 'Character class [Bb]uild/ failed to match build/ directory.'
    Assert-True (-not (Test-PathIgnored -RelativePath 'rebuild' -IsDir $true -Rules $ccRules)) 'Character class [Bb]uild/ falsely matched rebuild/ directory.'
    Assert-True (Test-PathIgnored -RelativePath 'logs/file7.log' -IsDir $false -Rules $ccRules) 'Character class file[0-9].log failed to match logs/file7.log.'
    Assert-True (Test-PathIgnored -RelativePath '9.tmp' -IsDir $false -Rules $ccRules) 'Negated character class [!a-z].tmp failed to match 9.tmp.'
    Assert-True (-not (Test-PathIgnored -RelativePath 'a.tmp' -IsDir $false -Rules $ccRules)) 'Negated character class [!a-z].tmp falsely matched a.tmp.'

    # Regression (Item 15): build.ps1 rejects non-ASCII characters in source/test .ps1 files instead of silently replacing them with '?'.
    $badBuildDir = Join-Path $testRoot 'bad-ascii-build'
    $badSrcDir = Join-Path $badBuildDir 'src'
    New-Item -ItemType Directory -Path $badSrcDir -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'build.ps1') -Destination (Join-Path $badBuildDir 'build.ps1') -Force
    $nonAsciiChar = [string][char]0x0410
    Set-Content -LiteralPath (Join-Path $badSrcDir 'Config.ps1') -Value ("# Non-ASCII: " + $nonAsciiChar) -Encoding UTF8
    $buildThrew = $false
    $buildErrText = ''
    try {
        & (Join-Path $badBuildDir 'build.ps1')
    }
    catch {
        $buildThrew = $true
        $buildErrText = [string]$_.Exception.Message
    }
    Assert-True ($buildThrew -and $buildErrText -like '*Non-ASCII character U+0410*' -and $buildErrText -like '*7-bit ASCII*') "build.ps1 did not fail on non-ASCII source file. Error: $buildErrText"

    # Regression (Item 16): read_file streams files in batches (-ReadCount) and accurately slices across batch boundaries.
    $batchedFile = Join-Path $workspacePath 'batched1250.txt'
    $batchedLines = 1..1250 | ForEach-Object { "row-$_" }
    Set-Content -LiteralPath $batchedFile -Value ($batchedLines -join "`n") -Encoding UTF8 -NoNewline
    $call = @{ id = 'rf-batch'; function = @{ name = 'read_file'; arguments = '{"path":"batched1250.txt","start_line":498,"max_lines":6}' } }
    $batchReadRes = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    $batchReturnedLines = @($batchReadRes.text -split "`n")
    Assert-True ($batchReadRes.total_lines -eq 1250 -and $batchReadRes.start_line -eq 498 -and $batchReadRes.end_line -eq 503 -and $batchReadRes.truncated -and $batchReadRes.next_start_line -eq 504) 'read_file across 500-line batch boundary returned wrong pagination metadata.'
    Assert-True ($batchReturnedLines.Count -eq 6 -and $batchReturnedLines[0] -eq 'row-498' -and $batchReturnedLines[2] -eq 'row-500' -and $batchReturnedLines[3] -eq 'row-501' -and $batchReturnedLines[5] -eq 'row-503') 'read_file across 500-line batch boundary returned wrong lines.'
    $fnReadDef = [string](Get-Command -Name 'Invoke-AgentReadFile').Definition
    Assert-True ($fnReadDef -match '-ReadCount\s+500') 'Invoke-AgentReadFile should stream lines using Get-Content -ReadCount 500.'

    # Regression (Item 17): Read-DirectoryIgnoreRules caches compiled rules by file fingerprint and invalidates on modification/deletion.
    $cacheIgDir = Join-Path $workspacePath 'igcache-test'
    New-Item -ItemType Directory -Path $cacheIgDir -Force | Out-Null
    $cacheIgFile = Join-Path $cacheIgDir '.gitignore'
    Set-Content -LiteralPath $cacheIgFile -Value '*.cached1' -Encoding UTF8
    $rulesV1 = @(Read-DirectoryIgnoreRules -RootFull $workspacePath -DirFull $cacheIgDir)
    Assert-True ($rulesV1.Count -eq 1 -and $rulesV1[0].pattern -eq '*.cached1') 'Read-DirectoryIgnoreRules failed initial read.'
    Assert-True ($null -ne $script:IgnoreRulesCache -and $script:IgnoreRulesCache.Count -ge 1) 'Read-DirectoryIgnoreRules did not populate $script:IgnoreRulesCache.'
    $rulesV1Cached = @(Read-DirectoryIgnoreRules -RootFull $workspacePath -DirFull $cacheIgDir)
    Assert-True ($rulesV1Cached.Count -eq 1 -and $rulesV1Cached[0].regex -ceq $rulesV1[0].regex) 'Read-DirectoryIgnoreRules cache hit returned different rules.'
    Set-Content -LiteralPath $cacheIgFile -Value @('*.cached1', '*.cached2') -Encoding UTF8
    $rulesV2 = @(Read-DirectoryIgnoreRules -RootFull $workspacePath -DirFull $cacheIgDir)
    Assert-True ($rulesV2.Count -eq 2 -and $rulesV2[1].pattern -eq '*.cached2') 'Read-DirectoryIgnoreRules did not invalidate cache when .gitignore changed.'
    Remove-Item -LiteralPath $cacheIgFile -Force
    $rulesV3 = @(Read-DirectoryIgnoreRules -RootFull $workspacePath -DirFull $cacheIgDir)
    Assert-True ($rulesV3.Count -eq 0) 'Read-DirectoryIgnoreRules did not invalidate cache when .gitignore was deleted.'
    Remove-Item -LiteralPath $cacheIgDir -Recurse -Force

    # Regression: Format-AskUserArguments and Format-MemoryArguments preserve unknown arguments and non-string types for validation.
    $unknownAskRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'ask-unk'; function = @{ name = 'ask_user'; arguments = '{"question":"Continue?","unexpected_param":123}' } } | ConvertFrom-Json
    Assert-True ($unknownAskRes.error -like '*Unknown argument*unexpected_param*') "ask_user did not reject unknown argument: $($unknownAskRes.error)"
    $unknownMemRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'mem-unk'; function = @{ name = 'memory'; arguments = '{"action":"view","unexpected_param":123}' } } | ConvertFrom-Json
    Assert-True ($unknownMemRes.error -like '*Unknown argument*unexpected_param*') "memory did not reject unknown argument: $($unknownMemRes.error)"
    $badTypeMemRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'mem-type'; function = @{ name = 'memory'; arguments = '{"action":"append","content":12345}' } } | ConvertFrom-Json
    Assert-True ($badTypeMemRes.error -like '*must be a string*') "memory did not reject non-string content: $($badTypeMemRes.error)"

    # Regression: Request-AgentWebConfirmation 'a' ([a]ll) sets $script:AutoApproveWeb = $true without escalating $script:AgentPermission to AutoEdit.
    $savedPermWebAll = $script:AgentPermission
    $savedAutoWebAll = $script:AutoApproveWeb
    $savedApprovalWebAll = $script:approval
    try {
        $script:AgentPermission = 'Ask'
        $script:AutoApproveWeb = $false
        $script:approval = 'a'
        $webConf1 = Request-AgentWebConfirmation -ToolName 'fetch_url' -Target 'https://example.com/1'
        Assert-True ($webConf1.approved -and $script:AutoApproveWeb -eq $true) 'Entering a at web confirmation did not set $script:AutoApproveWeb = $true.'
        Assert-True ($script:AgentPermission -eq 'Ask') "Entering a at web confirmation must not escalate AgentPermission to AutoEdit (got $($script:AgentPermission))."
        $promptsBeforeWeb2 = $script:prompts
        $script:approval = 'n'
        $webConf2 = Request-AgentWebConfirmation -ToolName 'fetch_url' -Target 'https://example.com/2'
        Assert-True ($webConf2.approved -and $script:prompts -eq $promptsBeforeWeb2) 'Subsequent web request was not auto-approved when $script:AutoApproveWeb is true.'
    }
    finally {
        $script:AgentPermission = $savedPermWebAll
        $script:AutoApproveWeb = $savedAutoWebAll
        $script:approval = $savedApprovalWebAll
    }

    # Regression: Test-SafeWebUrl blocks IPv4-compatible/mapped IPv6, hex-encoded private IPv4 in IPv6, and NAT64 prefix.
    foreach ($ipv6SsrfUrl in @(
        'http://[::127.0.0.1]/',
        'http://[::ffff:127.0.0.1]/',
        'http://[::10.0.0.1]/',
        'http://[::192.168.1.1]/',
        'http://[::169.254.169.254]/',
        'http://[::172.16.0.1]/',
        'http://[::7f00:1]/',
        'http://[::ffff:7f00:1]/',
        'http://[0:0:0:0:0:0:7f00:1]/',
        'http://[0:0:0:0:0:ffff:7f00:1]/',
        'http://[64:ff9b::127.0.0.1]/',
        'http://[64:ff9b::7f00:1]/'
    )) {
        $v6Blocked = $false
        try {
            $null = Test-SafeWebUrl -Url $ipv6SsrfUrl
        }
        catch {
            $v6Blocked = $true
        }
        Assert-True $v6Blocked "Test-SafeWebUrl failed to block IPv6 SSRF URL: $ipv6SsrfUrl"
    }

    # Regression: Invoke-AgentWebDownload scrubs SHELLOSSUS_API_KEY and OPENAI_API_KEY during download and restores them in finally.
    $savedEnvS = $env:SHELLOSSUS_API_KEY
    $savedEnvO = $env:OPENAI_API_KEY
    $script:leakedKeysDuringWeb = $true
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $script:leakedKeysDuringWeb = ([bool]$env:SHELLOSSUS_API_KEY -or [bool]$env:OPENAI_API_KEY)
        Set-Content -LiteralPath $OutFile -Value 'ok' -Encoding UTF8 -NoNewline
    }
    $dlTmp = New-AgentTempFile
    $script:WebDownloadUseHostCommand = $true
    try {
        $env:SHELLOSSUS_API_KEY = 'sec-s'
        $env:OPENAI_API_KEY = 'sec-o'
        Invoke-AgentWebDownload -Uri 'https://example.com/test' -OutFile $dlTmp.FullName
        Assert-True (-not $script:leakedKeysDuringWeb) 'Invoke-AgentWebDownload did not scrub API keys from environment during download.'
        Assert-True ($env:SHELLOSSUS_API_KEY -eq 'sec-s' -and $env:OPENAI_API_KEY -eq 'sec-o') 'Invoke-AgentWebDownload did not restore API keys after download.'
    }
    finally {
        $env:SHELLOSSUS_API_KEY = $savedEnvS
        $env:OPENAI_API_KEY = $savedEnvO
        Remove-Variable -Name WebDownloadUseHostCommand -Scope Script -ErrorAction SilentlyContinue
        Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $dlTmp.FullName -Force -ErrorAction SilentlyContinue
    }

    # Regression: Wait-AgentProcessWithSpinner clamps long status labels to terminal width without [Math]::Max.
    $script:clampedSpinOut = @()
    $script:spinFakeProc = @{ Id = 0; HasExited = $false; ExitCode = 0 }
    $script:spinPolls = 0
    $savedGetTerminalWidth = ${function:Get-TerminalWidth}
    function Get-TerminalWidth { return 40 }
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
        $script:clampedSpinOut += (($Object | ForEach-Object { [string]$_ }) -join ' ')
    }
    function Start-Sleep {
        param($Seconds, $Milliseconds)
        $script:spinPolls++
        if ($script:spinPolls -ge 1) { $script:spinFakeProc.HasExited = $true }
    }
    try {
        $script:OutputMode = 'text'
        $veryLongLabel = 'Waiting for subagent with an extremely long status label that exceeds forty columns'
        Wait-AgentProcessWithSpinner -Process $script:spinFakeProc -StatusLabel $veryLongLabel -TimeoutSec 10 -PollMs 10
        $visFrame = (Strip-AnsiCodes -Text $script:clampedSpinOut[0]).TrimStart("`r")
        Assert-True ($visFrame.Length -le 39) "Wait-AgentProcessWithSpinner did not clamp spinner line to (Get-TerminalWidth) - 1 (got length $($visFrame.Length): $visFrame)."
    }
    finally {
        ${function:Get-TerminalWidth} = $savedGetTerminalWidth
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        Remove-Item Function:\Start-Sleep -ErrorAction SilentlyContinue
    }

    # Regression: Get-SubagentToolNames excludes write/exec/state/interactive tools for ReadOnly subagents,
    # excludes web tools in non-interactive ReadOnly mode when AutoApproveWeb is false, and Invoke-SubagentInProcess
    # isolates parent $script:ActiveSessionTodos and $parentState.todos from craft subagent todo calls.
    $savedPermSubTodo = $script:AgentPermission
    $savedModeSubTodo = $script:OutputMode
    $savedAutoWebSubTodo = $script:AutoApproveWeb
    $savedStateSubTodo = $script:ActiveState
    $savedTodosSubTodo = @($script:ActiveSessionTodos)
    try {
        $script:AgentPermission = 'AutoEdit'
        $script:OutputMode = 'text'
        $script:AutoApproveWeb = $false
        $reconRole = Resolve-AgentRole -Name 'recon' -Root $workspacePath -ConfigDir ''
        $auditRole = Resolve-AgentRole -Name 'audit' -Root $workspacePath -ConfigDir ''
        $reconTools = @(Get-SubagentToolNames -Role $reconRole)
        $auditTools = @(Get-SubagentToolNames -Role $auditRole)
        foreach ($excludedTool in @('write_file', 'edit_file', 'run_command', 'memory', 'todo', 'ask_user', 'run_agent')) {
            Assert-True ($reconTools -notcontains $excludedTool) "recon ReadOnly subagent exposed $excludedTool."
            Assert-True ($auditTools -notcontains $excludedTool) "audit ReadOnly subagent exposed $excludedTool."
        }
        Assert-True (($reconTools -contains 'read_file') -and ($reconTools -contains 'fetch_url') -and ($reconTools -contains 'web_search')) 'Interactive ReadOnly recon subagent should retain read_file, fetch_url, and web_search.'

        $nonInteractiveRoTools = @(Get-SubagentToolNames -Role $reconRole -ForceReadOnly -NonInteractive)
        Assert-True (($nonInteractiveRoTools -notcontains 'fetch_url') -and ($nonInteractiveRoTools -notcontains 'web_search')) 'Get-SubagentToolNames -ForceReadOnly -NonInteractive did not exclude fetch_url and web_search when AutoApproveWeb is false.'
        Assert-True (($nonInteractiveRoTools -contains 'list_files') -and ($nonInteractiveRoTools -contains 'read_file') -and ($nonInteractiveRoTools -contains 'find_files') -and ($nonInteractiveRoTools -contains 'grep_files')) 'Get-SubagentToolNames -ForceReadOnly -NonInteractive dropped core workspace read tools.'

        $script:OutputMode = 'json'
        $parentTodoList = @(@{ content = 'Parent task 1'; status = 'in_progress' }, @{ content = 'Parent task 2'; status = 'pending' })
        $parentStateForSubTodo = @{
            session_id = 'parent-todo-sess'
            workspace = $workspacePath
            model = 'test-model'
            messages = @(@{ role = 'system'; content = 'sys' })
            todos = @($parentTodoList)
        }
        $script:ActiveState = $parentStateForSubTodo
        $script:ActiveSessionTodos = @($parentTodoList)
        $script:subTodoStep = 0
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $script:subTodoStep++
            if ($script:subTodoStep -eq 1) {
                $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                    content = ''
                    tool_calls = @(@{ id = 'sub-td-1'; type = 'function'; function = @{ name = 'todo'; arguments = '{"todos":[{"content":"Subagent local step","status":"completed"}]}' } })
                } }) } | ConvertTo-Json -Depth 10 -Compress
            }
            elseif ($script:subTodoStep -eq 2) {
                $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Craft subagent finished' } }) } | ConvertTo-Json -Depth 10 -Compress
            }
            elseif ($script:subTodoStep -eq 3) {
                $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                    content = ''
                    tool_calls = @(@{ id = 'sub-td-2'; type = 'function'; function = @{ name = 'todo'; arguments = '{"todos":[{"content":"Subagent failing step","status":"in_progress"}]}' } })
                } }) } | ConvertTo-Json -Depth 10 -Compress
            }
            else {
                throw 'Subagent failed after updating todo'
            }
            Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
        }
        $craftTodoRes = Invoke-AgentTool -Root $workspacePath -Call @{
            id = 'sub-craft-todo'
            function = @{ name = 'run_agent'; arguments = '{"role":"craft","prompt":"Run subagent with local todo"}' }
        } | ConvertFrom-Json
        Assert-True ($craftTodoRes.status -eq 'completed') 'Craft subagent with todo call did not complete.'
        Assert-True ($script:ActiveSessionTodos.Count -eq 2 -and $script:ActiveSessionTodos[0].content -eq 'Parent task 1' -and $script:ActiveSessionTodos[1].content -eq 'Parent task 2') 'Craft subagent todo call overwrote parent $script:ActiveSessionTodos.'
        Assert-True ($parentStateForSubTodo.todos.Count -eq 2 -and $parentStateForSubTodo.todos[0].content -eq 'Parent task 1' -and $parentStateForSubTodo.todos[1].content -eq 'Parent task 2') 'Craft subagent todo call overwrote $parentState.todos.'
        Assert-True ($script:ActiveState -eq $parentStateForSubTodo) 'Invoke-SubagentInProcess did not restore $script:ActiveState.'

        $craftFailRes = Invoke-AgentTool -Root $workspacePath -Call @{
            id = 'sub-craft-todo-fail'
            function = @{ name = 'run_agent'; arguments = '{"role":"craft","prompt":"Run failing subagent with local todo"}' }
        } | ConvertFrom-Json
        Assert-True ([bool]$craftFailRes.error) 'Expected failing craft subagent to return an error.'
        Assert-True ($script:ActiveSessionTodos.Count -eq 2 -and $script:ActiveSessionTodos[0].content -eq 'Parent task 1' -and $script:ActiveSessionTodos[1].content -eq 'Parent task 2') 'Failing craft subagent todo call corrupted parent $script:ActiveSessionTodos.'
        Assert-True ($parentStateForSubTodo.todos.Count -eq 2 -and $parentStateForSubTodo.todos[0].content -eq 'Parent task 1' -and $parentStateForSubTodo.todos[1].content -eq 'Parent task 2') 'Failing craft subagent todo call corrupted $parentState.todos.'
    }
    finally {
        Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
        $script:AgentPermission = $savedPermSubTodo
        $script:OutputMode = $savedModeSubTodo
        $script:AutoApproveWeb = $savedAutoWebSubTodo
        $script:ActiveState = $savedStateSubTodo
        $script:ActiveSessionTodos = $savedTodosSubTodo
    }

    # Regression (Task 4): Clear-AgentUndoBackups removes temporary backup files across UndoEntries and Writes.
    $tmpBak1 = New-AgentTempFile
    $tmpBak2 = New-AgentTempFile
    $tmpBak3 = New-AgentTempFile
    Assert-True ((Test-Path -LiteralPath $tmpBak1.FullName) -and (Test-Path -LiteralPath $tmpBak2.FullName) -and (Test-Path -LiteralPath $tmpBak3.FullName)) 'New-AgentTempFile did not create temporary backup files.'
    $mockUndoEntries = @(
        $null,
        @{ writes = @($null, @{ action = 'created'; backup = $null }, @{ action = 'modified'; backup = $tmpBak1.FullName }) },
        @{ writes = @(@{ action = 'modified'; backup = $tmpBak2.FullName }) }
    )
    $mockWrites = @(
        $null,
        @{ action = 'modified'; backup = $tmpBak3.FullName }
    )
    Clear-AgentUndoBackups -UndoEntries $mockUndoEntries -Writes $mockWrites
    Assert-True ((-not (Test-Path -LiteralPath $tmpBak1.FullName)) -and (-not (Test-Path -LiteralPath $tmpBak2.FullName)) -and (-not (Test-Path -LiteralPath $tmpBak3.FullName))) 'Clear-AgentUndoBackups did not remove all backup files in UndoEntries and Writes.'

    # Characterization captured from the tool schema before the single-table refactor.
    # Serializes Get-AgentTools to JSON, then locks tool order plus every property name and description.
    function Compare-OrdinalSchemaPath {
        param([string]$Left, [string]$Right)
        $n = $Left.Length
        if ($Right.Length -lt $n) { $n = $Right.Length }
        for ($i = 0; $i -lt $n; $i++) {
            $lc = [int][char]$Left[$i]
            $rc = [int][char]$Right[$i]
            if ($lc -lt $rc) { return -1 }
            if ($lc -gt $rc) { return 1 }
        }
        if ($Left.Length -lt $Right.Length) { return -1 }
        if ($Left.Length -gt $Right.Length) { return 1 }
        return 0
    }
    function Sort-SchemaPropertyRecords {
        param($Records)
        $items = @($Records)
        for ($i = 0; $i -lt $items.Count; $i++) {
            for ($j = $i + 1; $j -lt $items.Count; $j++) {
                $cmp = Compare-OrdinalSchemaPath -Left ([string]$items[$j].path) -Right ([string]$items[$i].path)
                if ($cmp -lt 0) {
                    $tmp = $items[$i]
                    $items[$i] = $items[$j]
                    $items[$j] = $tmp
                }
            }
        }
        foreach ($item in $items) { Write-Output $item }
    }
    function Get-CapturedSchemaProperties {
        param($Node, [string]$Prefix)
        $found = @()
        if ($null -eq $Node) { return }
        $nodeNames = @($Node.PSObject.Properties.Name)
        if ($nodeNames -notcontains 'properties' -or $null -eq $Node.properties) { return }
        $propNames = @($Node.properties.PSObject.Properties.Name)
        foreach ($propName in $propNames) {
            $child = $Node.properties.$propName
            $path = if ($Prefix) { $Prefix + '.' + $propName } else { [string]$propName }
            $desc = ''
            $childNames = @()
            if ($null -ne $child) { $childNames = @($child.PSObject.Properties.Name) }
            if ($childNames -contains 'description' -and $null -ne $child.description) {
                $desc = [string]$child.description
            }
            $found += @{ path = $path; description = $desc }
            if ($childNames -contains 'items') {
                $nested = @(Get-CapturedSchemaProperties -Node $child.items -Prefix ($path + '.items'))
                foreach ($nestedItem in $nested) { $found += $nestedItem }
            }
        }
        foreach ($foundItem in $found) { Write-Output $foundItem }
    }
    function Get-CapturedToolSchemaText {
        param($Tools)
        $toolsJson = @($Tools) | ConvertTo-Json -Depth 30
        # Windows PowerShell 5.1 returns a JSON array as one object.
        # Wrapping that object in @() nests it, and [string] then joins every tool name.
        $parsed = $toolsJson | ConvertFrom-Json
        $lines = @()
        foreach ($tool in $parsed) {
            if ($lines.Count -gt 0) { $lines += '' }
            $lines += ('tool: ' + [string]$tool.function.name)
            $lines += ('description: ' + [string]$tool.function.description)
            $records = @(Get-CapturedSchemaProperties -Node $tool.function.parameters -Prefix '')
            $records = @(Sort-SchemaPropertyRecords -Records $records)
            foreach ($rec in $records) {
                $lines += ('property: ' + [string]$rec.path)
                if ($rec.description) {
                    $lines += ('description: ' + [string]$rec.description)
                }
                else {
                    $lines += 'description:'
                }
            }
        }
        return ($lines -join "`n")
    }
    $savedSchemaPerm = $script:AgentPermission
    $savedSchemaNoTools = $script:NoTools
    $savedSchemaEnabled = @($script:EnabledTools)
    $savedSchemaExcluded = @($script:ExcludedTools)
    $savedSchemaDepth = $script:SubagentDepth
    try {
        $script:AgentPermission = 'Ask'
        $script:NoTools = $false
        $script:EnabledTools = @()
        $script:ExcludedTools = @()
        $script:SubagentDepth = 0
        $actualSchemaText = [string](Get-CapturedToolSchemaText -Tools @(Get-AgentTools))
        $expectedSchemaText = @'
tool: list_files
description: List up to 200 entries in a directory. Names only; no file contents.
property: limit
description: Optional maximum number of entries to return (1..500, default 200).
property: path
description: Workspace-relative path; . means the root.

tool: read_file
description: Read a UTF-8 text file: up to 300 lines and 20000 characters, maximum file size 1 MiB. Returns total_lines and pagination metadata.
property: limit
description: Optional alias for max_lines (1..300).
property: max_lines
description: Optional maximum number of lines to read (1..300, default 300).
property: offset
description: Optional alias for start_line (1-based line offset).
property: path
description: Workspace-relative path; . means the root.
property: start_char
description: Optional 1-based character offset within start_line for reading long lines (default 1).
property: start_line
description: Optional 1-based first line to read (default 1).

tool: find_files
description: Find files or directories recursively by wildcard pattern (e.g. *.sql, src/*.ps1), respecting .gitignore/.ignore.
property: file_offset
description: Resume at next_file_offset with the same path and pattern (default 0).
property: limit
description: Optional maximum number of results (1..1000, default 200).
property: path
description: Workspace-relative directory path; . means the root.
property: pattern
description: File name or relative path wildcard pattern, e.g. *.sql or src/*.ps1.

tool: grep_files
description: Search UTF-8 text files for a regex or literal pattern (respecting .gitignore/.ignore), returning matching paths, line numbers, and lines.
property: case_sensitive
description: Set true for case-sensitive matching.
property: context_lines
description: Optional surrounding context lines (0..5).
property: file_offset
description: Optional 0-based file offset. To continue, use next_file_offset together with next_start_line from the previous result (default 0).
property: glob
description: Optional alias for include wildcard filter.
property: include
description: Optional file name wildcard filter, e.g. *.sql or *.ps1.
property: limit
description: Optional maximum number of matches to return (1..500, default 100).
property: literal
description: Set true for literal substring match instead of regex.
property: path
description: Workspace-relative file or directory path; . means the root.
property: pattern
description: Regex or literal search pattern.
property: start_line
description: Optional 1-based first matching line to include in the file at file_offset; later files start at line 1 (default 1).

tool: fetch_url
description: Fetch an HTTP/HTTPS URL and return readable text, Markdown, or JSON content (up to 20000 characters by default).
property: max_chars
description: Optional maximum characters to return (500..50000, default 20000).
property: raw
description: Optional: set true to return raw HTML without tag stripping.
property: url
description: HTTP or HTTPS URL to fetch.

tool: web_search
description: Search the web for a query and return matching result titles, URLs, and snippets.
property: limit
description: Optional maximum number of results (1..20, default 8).
property: query
description: Search query text.

tool: todo
description: Track task plan and progress during multi-step work. Call this to initialize or update the active todo list (replaces entire list on each call).
property: todos
description: Complete ordered list of task items: array of {content, status}. Status must be pending, in_progress, or completed.
property: todos.items.content
description: Clear, concise description of the task.
property: todos.items.status
description: Task status: pending, in_progress, or completed.

tool: ask_user
description: Ask the user a concise question, request an architectural decision, or present a Markdown implementation plan for explicit review and approval before making changes.
property: allow_custom
description: Whether the user can provide custom free-text feedback if none of the options fit (default true).
property: intent
description: Presentation intent: 'question' for architectural/decision choices (default), or 'plan-review' for reviewing a Markdown plan before modifying files.
property: options
description: Optional choices to show the user (list of strings or objects with label and description). Put recommended choice first.
property: plan
description: Markdown text of the plan under review (used when intent is 'plan-review').
property: question
description: The question or plan summary to present to the user.

tool: memory
description: Record, view, or manage persistent long-term memories, user preferences, and project invariants that survive across CLI sessions in MEMORY.md.
property: action
description: Action to perform: 'append' to add a new memory note (default), 'view' to read memory, 'set' to replace memory content, or 'clear' to reset.
property: content
description: The fact, preference, or architectural invariant to record (required for 'append' and 'set').
property: scope
description: Storage scope: 'workspace' (default, stored in .shellossus/MEMORY.md) or 'global' (stored in global config MEMORY.md).

tool: write_file
description: Create a UTF-8 text file (or overwrite when overwrite=true).
property: content
description: Complete file contents, up to 1 MiB.
property: overwrite
description: Set true to overwrite an existing file (saves a backup).
property: path
description: Workspace-relative text file path. Missing parent directories inside the workspace are created automatically.

tool: edit_file
description: Replace one or more unique blocks in a UTF-8 text file (supports single old_text/new_text or batch edits[] array; saves a backup).
property: edits
description: Optional batch of non-overlapping edits: array of {old_text, new_text} objects.
property: edits.items.new_text
description:
property: edits.items.old_text
description:
property: new_text
description: Single edit: replacement text.
property: old_text
description: Single edit: nonempty text occurring once in the file.
property: path
description: Workspace-relative path to an existing text file.

tool: delete_file
description: Delete an existing regular file inside the workspace (up to 1 MiB; saves a verified backup for /undo).
property: path
description: Workspace-relative path to an existing regular file to delete.

tool: move_file
description: Move or rename an existing regular file inside the workspace (creates missing destination parent directories; saves verified backups for /undo).
property: destination
description: Workspace-relative destination file path. Missing parent directories inside the workspace are created automatically.
property: overwrite
description: Set true to overwrite an existing destination file (saves a backup).
property: source
description: Workspace-relative path to an existing regular file.

tool: run_command
description: Execute PowerShell with the user's OS permissions, starting in the workspace directory.
property: command
description: PowerShell command to execute.
property: timeout_sec
description: Optional timeout in seconds (1..600, default 60).

tool: run_agent
description: Delegate a task, parallel fan-out, or sequential pipeline to isolated subagents (roles: recon [ReadOnly], audit [ReadOnly], craft [inherits permission]). Keeps main context clean.
property: context
description: Optional context mode for single/pipeline tasks: clean (default, fresh context) or fork (clones parent conversation history).
property: max_steps
description: Optional step budget per subagent run (1..50, default 15).
property: parallel
description: Concurrent ReadOnly fan-out tasks (1..8 items of {role, prompt}).
property: parallel.items.prompt
description:
property: parallel.items.role
description:
property: pipeline
description: Sequential pipeline steps (1..8 items of {role, prompt, context}); use {previous} or $PREVIOUS in prompt to reference prior step output.
property: pipeline.items.context
description:
property: pipeline.items.prompt
description:
property: pipeline.items.role
description:
property: prompt
description: Single-task instruction for the subagent (mutually exclusive with parallel and pipeline).
property: role
description: Optional subagent role: recon (ReadOnly search), audit (ReadOnly review), craft (inherits permission), or custom role name.
'@
        $actualSchemaText = $actualSchemaText.TrimEnd("`r", "`n")
        $expectedSchemaText = $expectedSchemaText.TrimEnd("`r", "`n")
        if ($actualSchemaText -cne $expectedSchemaText) {
            $actualLines = @($actualSchemaText -split "`n")
            $expectedLines = @($expectedSchemaText -split "`n")
            $maxLines = $actualLines.Count
            if ($expectedLines.Count -gt $maxLines) { $maxLines = $expectedLines.Count }
            $diffAt = -1
            for ($lineIdx = 0; $lineIdx -lt $maxLines; $lineIdx++) {
                $actualLine = if ($lineIdx -lt $actualLines.Count) { [string]$actualLines[$lineIdx] } else { '<missing>' }
                $expectedLine = if ($lineIdx -lt $expectedLines.Count) { [string]$expectedLines[$lineIdx] } else { '<missing>' }
                if ($actualLine -cne $expectedLine) { $diffAt = $lineIdx; break }
            }
            $shownActual = if ($diffAt -ge 0 -and $diffAt -lt $actualLines.Count) { [string]$actualLines[$diffAt] } else { '<missing>' }
            $shownExpected = if ($diffAt -ge 0 -and $diffAt -lt $expectedLines.Count) { [string]$expectedLines[$diffAt] } else { '<missing>' }
            throw ("Tool schema names or descriptions drifted at line {0}. Actual: [{1}] Expected: [{2}]" -f ($diffAt + 1), $shownActual, $shownExpected)
        }
    }
    finally {
        $script:AgentPermission = $savedSchemaPerm
        $script:NoTools = $savedSchemaNoTools
        $script:EnabledTools = $savedSchemaEnabled
        $script:ExcludedTools = $savedSchemaExcluded
        $script:SubagentDepth = $savedSchemaDepth
    }

    # Regression (Task 3): find_files expands leading **/, middle /**/, and trailing /** including multiple /**/ segments.
    New-Item -ItemType Directory -Path (Join-Path $workspacePath 'sub/deep') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $workspacePath 'sub/root.txt') -Value 'r' -Encoding Ascii
    Set-Content -LiteralPath (Join-Path $workspacePath 'sub/deep/leaf.txt') -Value 'l' -Encoding Ascii
    $findGlobRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'f-glob1'; function = @{ name = 'find_files'; arguments = '{"path":".","pattern":"sub/**/*.txt"}' } } | ConvertFrom-Json
    $foundGlobPaths = @($findGlobRes.matches | ForEach-Object { $_.path })
    Assert-True ($foundGlobPaths -contains 'sub/root.txt' -and $foundGlobPaths -contains 'sub/deep/leaf.txt') 'find_files with sub/**/*.txt should match both sub/root.txt and sub/deep/leaf.txt.'

    New-Item -ItemType Directory -Path (Join-Path $workspacePath 'mglob/a/b') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $workspacePath 'mglob/a/x/b') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $workspacePath 'mglob/a/b/y') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $workspacePath 'mglob/a/x/b/y') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $workspacePath 'mglob/a/b/c.txt') -Value '1' -Encoding Ascii
    Set-Content -LiteralPath (Join-Path $workspacePath 'mglob/a/x/b/c.txt') -Value '2' -Encoding Ascii
    Set-Content -LiteralPath (Join-Path $workspacePath 'mglob/a/b/y/c.txt') -Value '3' -Encoding Ascii
    Set-Content -LiteralPath (Join-Path $workspacePath 'mglob/a/x/b/y/c.txt') -Value '4' -Encoding Ascii
    $findMultiGlob = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'f-glob2'; function = @{ name = 'find_files'; arguments = '{"path":"mglob","pattern":"a/**/b/**/c.txt"}' } } | ConvertFrom-Json
    $multiRelPaths = @($findMultiGlob.matches | ForEach-Object { $_.relative_path })
    Assert-True ($multiRelPaths.Count -eq 4 -and ($multiRelPaths -contains 'a/b/c.txt') -and ($multiRelPaths -contains 'a/x/b/c.txt') -and ($multiRelPaths -contains 'a/b/y/c.txt') -and ($multiRelPaths -contains 'a/x/b/y/c.txt')) 'find_files with a/**/b/**/c.txt failed to match all 0-or-more subdirectory combinations.'
    Remove-Item -LiteralPath (Join-Path $workspacePath 'mglob') -Recurse -Force

    # Regression (Task 4): single-file grep_files respects include filter (with backslash normalization and /**/ expansion) and workspace .gitignore rules.
    Set-Content -LiteralPath (Join-Path $workspacePath 'single-grep.txt') -Value 'needle_here' -Encoding Ascii
    $singleGrepMismatch = Invoke-AgentTool -Root $workspacePath -Call @{
        id = 'g-single-inc1'
        function = @{ name = 'grep_files'; arguments = '{"path":"single-grep.txt","pattern":"needle_here","include":"*.ps1"}' }
    } | ConvertFrom-Json
    Assert-True (@($singleGrepMismatch.matches).Count -eq 0) 'Single-file grep_files should return 0 matches when include filter does not match.'

    Set-Content -LiteralPath (Join-Path $workspacePath 'sub/root.txt') -Value 'needle_sub_root' -Encoding Ascii
    $singleGrepMatch = Invoke-AgentTool -Root $workspacePath -Call @{
        id = 'g-single-inc2'
        function = @{ name = 'grep_files'; arguments = '{"path":"sub/root.txt","pattern":"needle_sub_root","include":"sub\\**\\*.txt"}' }
    } | ConvertFrom-Json
    Assert-True (@($singleGrepMatch.matches).Count -eq 1) 'Single-file grep_files should match when normalized/expanded include filter matches.'

    Set-Content -LiteralPath (Join-Path $workspacePath 'sub/ignored-single.log') -Value 'needle_ignored_single' -Encoding Ascii
    $singleGrepIgnored = Invoke-AgentTool -Root $workspacePath -Call @{
        id = 'g-single-ig'
        function = @{ name = 'grep_files'; arguments = '{"path":"sub/ignored-single.log","pattern":"needle_ignored_single"}' }
    } | ConvertFrom-Json
    Assert-True (@($singleGrepIgnored.matches).Count -eq 0) 'Single-file grep_files should return 0 matches when target file is ignored by .gitignore.'
    Remove-Item -LiteralPath (Join-Path $workspacePath 'sub') -Recurse -Force
    Remove-Item -LiteralPath (Join-Path $workspacePath 'single-grep.txt') -Force

    # Regression (Task 6): Convert-IgnorePatternToRule handles escaped wildcard/bracket/backslash sequences (\\, \[, \], \*, \?).
    $escRuleBrack = Convert-IgnorePatternToRule -Line '\[draft\].txt'
    Assert-True (Test-PathIgnored -RelativePath '[draft].txt' -IsDir $false -Rules @($escRuleBrack)) 'Escaped \[draft\].txt in .gitignore should match literal [draft].txt.'
    Assert-True (Test-PathIgnored -RelativePath 'docs/[draft].txt' -IsDir $false -Rules @($escRuleBrack)) 'Escaped \[draft\].txt in .gitignore should match nested docs/[draft].txt.'
    Assert-True (-not (Test-PathIgnored -RelativePath 'd.txt' -IsDir $false -Rules @($escRuleBrack))) 'Escaped \[draft\].txt in .gitignore must not act as character class [draft].'
    $escRuleStar = Convert-IgnorePatternToRule -Line 'note\*.txt'
    Assert-True ((Test-PathIgnored -RelativePath 'note*.txt' -IsDir $false -Rules @($escRuleStar)) -and (-not (Test-PathIgnored -RelativePath 'note1.txt' -IsDir $false -Rules @($escRuleStar)))) 'Escaped \* in .gitignore should match only literal *.'
    $escRuleQmark = Convert-IgnorePatternToRule -Line 'what\?.txt'
    Assert-True ((Test-PathIgnored -RelativePath 'what?.txt' -IsDir $false -Rules @($escRuleQmark)) -and (-not (Test-PathIgnored -RelativePath 'what1.txt' -IsDir $false -Rules @($escRuleQmark)))) 'Escaped \? in .gitignore should match only literal ?.'

    # Regression (Task 7): Find-EditMatch normalizes CRLF old_text (with or without trailing CRLF) against LF file content.
    $lfContent = "line1`nline2`nline3`n"
    $mExactCrlf = Find-EditMatch -Content $lfContent -OldText "line1`r`nline2"
    Assert-True ($mExactCrlf.index -eq 0 -and $mExactCrlf.matched_text -ceq "line1`nline2") 'Find-EditMatch should match CRLF old_text against LF file content.'
    $mExactCrlfTrail = Find-EditMatch -Content $lfContent -OldText "line1`r`nline2`r`n"
    Assert-True ($mExactCrlfTrail.index -eq 0 -and $mExactCrlfTrail.matched_text -ceq "line1`nline2`n") 'Find-EditMatch should match CRLF old_text with trailing CRLF against LF file content.'
    $mFuzzyCrlfTrail = Find-EditMatch -Content $lfContent -OldText "line1   `r`nline2`r`n"
    Assert-True ($mFuzzyCrlfTrail.index -eq 0 -and $mFuzzyCrlfTrail.matched_text -ceq "line1`nline2`n") 'Fuzzy matching should include the LF corresponding to the final CRLF in old_text.'

    # Regression (Task 8): ConvertFrom-HtmlToText decodes &amp; last; Invoke-AgentWebSearch decodes &amp; in uddg redirect links.
    $htmlText = ConvertFrom-HtmlToText -Html '<p>Escaped: &amp;lt;tag&amp;gt; &amp;quot;q&amp;quot;</p>'
    Assert-True ($htmlText -ceq 'Escaped: &lt;tag&gt; &quot;q&quot;') "Expected '&lt;tag&gt; &quot;q&quot;', got '$htmlText'"
    $savedPermSearch8 = $script:AgentPermission
    $savedWebDl8 = ${function:Invoke-AgentWebDownload}
    try {
        $script:AgentPermission = 'AutoEdit'
        function Invoke-AgentWebDownload {
            param([string]$Uri, [string]$OutFile, [int]$MaxBytes = 2097152)
            $ddgHtml = '<div class="result"><a class="result__a" href="//duckduckgo.com/l/?kh=-1&amp;uddg=https%3A%2F%2Fexample.com%2Fpath%3Fa%3D1%26b%3D2">Example &amp;lt;Title&amp;gt;</a><a class="result__snippet">Snippet &amp;amp; text</a></div>'
            Set-Content -LiteralPath $OutFile -Value $ddgHtml -Encoding UTF8 -NoNewline
        }
        $wsRes8 = Invoke-AgentWebSearch -Arguments @{ query = 'test query'; limit = 5 } | ConvertFrom-Json
        Assert-True ($wsRes8.count -eq 1 -and $wsRes8.results[0].url -ceq 'https://example.com/path?a=1&b=2') "Expected decoded uddg URL after &amp;, got '$($wsRes8.results[0].url)'"
        Assert-True ($wsRes8.results[0].title -ceq 'Example &lt;Title&gt;' -and $wsRes8.results[0].snippet -ceq 'Snippet &amp; text') 'Invoke-AgentWebSearch double-decoded HTML entities in title or snippet.'
    }
    finally {
        $script:AgentPermission = $savedPermSearch8
        ${function:Invoke-AgentWebDownload} = $savedWebDl8
    }

    # Regression (Task 9): Normalizers drop redundant alias keys when canonical keys are also present so Test-AgentToolArguments succeeds.
    foreach ($toolName9 in @('list_files', 'read_file', 'find_files', 'grep_files', 'write_file')) {
        $baseArgs9 = @{ path = 'a.txt'; file_path = 'b.txt'; filepath = 'c.txt' }
        if ($toolName9 -eq 'find_files' -or $toolName9 -eq 'grep_files') { $baseArgs9['pattern'] = 'x' }
        if ($toolName9 -eq 'write_file') { $baseArgs9['content'] = 'hello' }
        $norm9 = Format-AgentToolArguments -Name $toolName9 -Arguments $baseArgs9
        Assert-True ($norm9['path'] -eq 'a.txt' -and (-not $norm9.ContainsKey('file_path')) -and (-not $norm9.ContainsKey('filepath'))) "Format-AgentToolArguments did not drop path aliases for $toolName9."
        Test-AgentToolArguments -Name $toolName9 -Arguments $norm9
    }
    $normEdit9 = Format-EditArguments -Arguments @{
        path = 'a.txt'; file_path = 'a.txt'; filePath = 'a.txt'
        old_text = 'o'; oldText = 'o'; new_text = 'n'; newText = 'n'
    }
    Assert-True ((-not $normEdit9.ContainsKey('file_path')) -and (-not $normEdit9.ContainsKey('oldText')) -and (-not $normEdit9.ContainsKey('newText'))) 'Format-EditArguments did not drop redundant aliases.'
    Test-AgentToolArguments -Name 'edit_file' -Arguments $normEdit9

    $normBatchEdit9 = Format-EditArguments -Arguments @{
        path = 'a.txt'; file_path = 'a.txt'
        edits = @(@{ old_text = 'o1'; oldText = 'o1'; new_text = 'n1'; newText = 'n1' })
    }
    Assert-True ((-not $normBatchEdit9.ContainsKey('file_path')) -and (-not $normBatchEdit9.edits[0].ContainsKey('oldText')) -and (-not $normBatchEdit9.edits[0].ContainsKey('newText'))) 'Format-EditArguments did not drop redundant batch aliases.'
    Test-AgentToolArguments -Name 'edit_file' -Arguments $normBatchEdit9

    $normRunSingle9 = Format-RunAgentArguments -Arguments @{
        prompt = 'p'; task = 't'; role = 'recon'; agent = 'recon'; max_steps = 5; maxSteps = 5
    }
    Assert-True ((-not $normRunSingle9.ContainsKey('task')) -and (-not $normRunSingle9.ContainsKey('agent')) -and (-not $normRunSingle9.ContainsKey('maxSteps'))) 'Format-RunAgentArguments did not drop single-task aliases.'
    Test-AgentToolArguments -Name 'run_agent' -Arguments $normRunSingle9

    $normRunPar9 = Format-RunAgentArguments -Arguments @{
        parallel = @(@{ prompt = 'p1'; task = 't1'; role = 'recon'; agent = 'recon' }); tasks = @()
    }
    Assert-True ((-not $normRunPar9.ContainsKey('tasks')) -and (-not $normRunPar9.parallel[0].ContainsKey('task')) -and (-not $normRunPar9.parallel[0].ContainsKey('agent'))) 'Format-RunAgentArguments did not drop parallel aliases.'
    Test-AgentToolArguments -Name 'run_agent' -Arguments $normRunPar9

    $normRunPipe9 = Format-RunAgentArguments -Arguments @{
        pipeline = @(@{ prompt = 'p2'; task = 't2'; role = 'craft'; agent = 'craft' }); chain = @(); steps = @()
    }
    Assert-True ((-not $normRunPipe9.ContainsKey('chain')) -and (-not $normRunPipe9.ContainsKey('steps')) -and (-not $normRunPipe9.pipeline[0].ContainsKey('task')) -and (-not $normRunPipe9.pipeline[0].ContainsKey('agent'))) 'Format-RunAgentArguments did not drop pipeline aliases.'
    Test-AgentToolArguments -Name 'run_agent' -Arguments $normRunPipe9

    $normTodo9 = Format-TodoArguments -Arguments @{
        todos = @(@{ content = 'c'; task = 't'; title = 'ti'; text = 'tx'; description = 'd'; status = 'pending'; state = 'pending'; done = $false })
        tasks = @(); items = @(); checklist = @()
    }
    Assert-True ((-not $normTodo9.ContainsKey('tasks')) -and (-not $normTodo9.ContainsKey('items')) -and (-not $normTodo9.ContainsKey('checklist'))) 'Format-TodoArguments did not drop top-level aliases.'
    Assert-True ((-not $normTodo9.todos[0].ContainsKey('task')) -and (-not $normTodo9.todos[0].ContainsKey('title')) -and (-not $normTodo9.todos[0].ContainsKey('state')) -and (-not $normTodo9.todos[0].ContainsKey('done'))) 'Format-TodoArguments did not drop item-level aliases.'
    Test-AgentToolArguments -Name 'todo' -Arguments $normTodo9

    # Regression (Task 12): Invoke-SubagentInProcess preserves session-wide [a]ll permission upgrades from craft subagents
    # and syncs parent <memory> block when subagent updates MEMORY.md.
    $savedPerm12 = $script:AgentPermission
    $savedMode12 = $script:OutputMode
    $savedState12 = $script:ActiveState
    $savedApproval12 = $script:approval
    try {
        $script:AgentPermission = 'Ask'
        $script:OutputMode = 'text'
        $script:approval = 'a'
        $parentSys12 = Build-SystemPrompt -Root $workspacePath -ConfigDir ''
        $parentState12 = @{
            session_id = 'parent-12'
            workspace = $workspacePath
            model = 'test-model'
            messages = @(@{ role = 'system'; content = $parentSys12 })
        }
        $script:ActiveState = $parentState12
        $script:sub12Step = 0
        function Write-Host {
            param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
        }
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $script:sub12Step++
            if ($script:sub12Step -eq 1) {
                $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                    content = ''
                    tool_calls = @(@{ id = 's12-m1'; type = 'function'; function = @{ name = 'memory'; arguments = '{"action":"set","scope":"workspace","content":"Subagent learned invariant 12"}' } })
                } }) } | ConvertTo-Json -Depth 10 -Compress
            }
            else {
                $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Updated memory and approved all edits.' } }) } | ConvertTo-Json -Depth 10 -Compress
            }
            Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
        }
        $sub12Res = Invoke-SubagentInProcess -Root $workspacePath -RoleName 'craft' -TaskPrompt 'Record invariant' -ContextMode 'clean' -MaxSteps 4
        Assert-True ($sub12Res.status -eq 'completed') 'Craft subagent in Task 12 did not complete.'
        Assert-True ($script:AgentPermission -eq 'AutoEdit') "Expected session-wide [a]ll upgrade to AutoEdit to persist after craft subagent, got '$($script:AgentPermission)'."
        Assert-True (([string]$parentState12.messages[0].content).Contains('Subagent learned invariant 12')) 'Parent system prompt did not sync <memory> changes made inside subagent.'
    }
    finally {
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
        $memFile12 = Join-Path $workspacePath '.shellossus/MEMORY.md'
        if (Test-Path -LiteralPath $memFile12) { Remove-Item -LiteralPath $memFile12 -Force -ErrorAction SilentlyContinue }
        $script:AgentPermission = $savedPerm12
        $script:OutputMode = $savedMode12
        $script:ActiveState = $savedState12
        $script:approval = $savedApproval12
    }

    # Regression (Task 15): Test-SafeWebUrl blocks uncompressed zero IPv6 prefixes and CGNAT/multicast inside IPv6 without blocking 2001:db8::, 2002::, or 100::.
    foreach ($badIpv6Url15 in @(
        'http://[0:0:0:0:0:0:127.0.0.1]/',
        'http://[0:0:0:0:0:ffff:127.0.0.1]/',
        'http://[::100.64.0.1]/',
        'http://[::ffff:100.64.0.1]/',
        'http://[::224.0.0.1]/',
        'http://[::ffff:224.0.0.1]/',
        'http://[::6440:1]/',
        'http://[::e000:1]/'
    )) {
        $blocked15 = $false
        try { Test-SafeWebUrl -Url $badIpv6Url15 | Out-Null } catch { $blocked15 = $true }
        Assert-True $blocked15 "Expected $badIpv6Url15 to be blocked by Test-SafeWebUrl."
    }
    foreach ($goodIpv6Url15 in @(
        'https://[2001:db8::1]/',
        'https://[2002::1]/',
        'https://[100::1]/'
    )) {
        Assert-True (Test-SafeWebUrl -Url $goodIpv6Url15) "Expected $goodIpv6Url15 to be allowed by Test-SafeWebUrl."
    }

    # Task 2: canonical address classification, independent of host-text denylist.
    foreach ($blockedAddr in @(
        '10.0.0.1',
        '127.0.0.1',
        '169.254.169.254',
        '100.64.0.1',
        '0.0.0.0',
        '192.168.1.1',
        '172.16.0.1',
        '224.0.0.1',
        '::1',
        'fe80::1',
        'fe80::1%lo0',
        'fd00::1',
        '::ffff:10.0.0.1',
        '64:ff9b::8.8.8.8',
        '64:ff9b:1::127.0.0.1',
        '64:ff9b:1::7f00:1',
        '::ffff:0:7f00:1',
        '::ffff:0:10.0.0.1'
    )) {
        Assert-True (Test-BlockedWebAddress -Address $blockedAddr) "Test-BlockedWebAddress did not block $blockedAddr."
    }
    foreach ($publicAddr in @(
        '8.8.8.8',
        '1.1.1.1',
        '2001:db8::1',
        '::ffff:8.8.8.8'
    )) {
        Assert-True (-not (Test-BlockedWebAddress -Address $publicAddr)) "Test-BlockedWebAddress blocked public address $publicAddr."
    }

    # Task 2: the download worker blocks resolved local addresses before Invoke-WebRequest.
    Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
    $downloadCmd = Get-Command -Name 'Invoke-WebRequest' -ErrorAction SilentlyContinue
    Assert-True ($downloadCmd -and $downloadCmd.CommandType -ne 'Function') 'Invoke-WebRequest must be the cmdlet for this worker case.'
    foreach ($blockedUri in @(
        'http://10.0.0.1/',
        'http://127.0.0.1/',
        'http://169.254.169.254/',
        'http://100.64.0.1/',
        'http://[fd00::1]/',
        'http://localhost/'
    )) {
        $blockedOut = Join-Path $testRoot ('blocked-web-' + ($blockedUri -replace '[^0-9A-Za-z]', '-') + '.tmp')
        if (Test-Path -LiteralPath $blockedOut) { Remove-Item -LiteralPath $blockedOut -Force }
        $blockedThrew = $false
        $blockedMsg = ''
        try {
            Invoke-AgentWebDownload -Uri $blockedUri -OutFile $blockedOut
        }
        catch {
            $blockedThrew = $true
            $blockedMsg = [string]$_
        }
        Assert-True $blockedThrew "Invoke-AgentWebDownload did not throw for $blockedUri."
        Assert-True ($blockedMsg -like '*Blocked request*') "Invoke-AgentWebDownload for $blockedUri did not report Blocked request: $blockedMsg"
        $blockedExists = Test-Path -LiteralPath $blockedOut
        $blockedEmpty = $false
        if ($blockedExists) {
            $blockedEmpty = ((Get-Item -LiteralPath $blockedOut -Force).Length -eq 0)
        }
        Assert-True ((-not $blockedExists) -or $blockedEmpty) "Invoke-AgentWebDownload wrote a response body for $blockedUri."
        if ($blockedExists) { Remove-Item -LiteralPath $blockedOut -Force -ErrorAction SilentlyContinue }
    }

    # Task 3: a function named Invoke-WebRequest must not skip the download worker.
    Remove-Variable -Name WebDownloadUseHostCommand -Scope Script -ErrorAction SilentlyContinue
    $script:hostDownloadRan = $false
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $script:hostDownloadRan = $true
        if ($OutFile) {
            Set-Content -LiteralPath $OutFile -Value 'fake-download-body' -Encoding ASCII -NoNewline
        }
    }
    $seamOut = Join-Path $testRoot 'blocked-web-function-seam.tmp'
    if (Test-Path -LiteralPath $seamOut) { Remove-Item -LiteralPath $seamOut -Force }
    $seamThrew = $false
    $seamMsg = ''
    try {
        Invoke-AgentWebDownload -Uri 'http://10.0.0.1/' -OutFile $seamOut
    }
    catch {
        $seamThrew = $true
        $seamMsg = [string]$_
    }
    finally {
        Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $seamOut) { Remove-Item -LiteralPath $seamOut -Force -ErrorAction SilentlyContinue }
    }
    Assert-True (-not $script:hostDownloadRan) 'Fake Invoke-WebRequest ran in-process and wrote the download body.'
    Assert-True $seamThrew 'Invoke-AgentWebDownload did not throw for http://10.0.0.1/ when Invoke-WebRequest was a function.'
    Assert-True ($seamMsg -like '*Blocked request*') "Invoke-AgentWebDownload for http://10.0.0.1/ did not report Blocked request: $seamMsg"

    # Task 3: the test-only host command still refuses redirects when the parameter exists.
    $script:seenMaxRedir = $null
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile, $MaximumRedirection)
        $script:seenMaxRedir = $MaximumRedirection
        if ($OutFile) {
            Set-Content -LiteralPath $OutFile -Value 'ok' -Encoding ASCII -NoNewline
        }
    }
    $maxRedirOut = Join-Path $testRoot 'host-maxredir.tmp'
    if (Test-Path -LiteralPath $maxRedirOut) { Remove-Item -LiteralPath $maxRedirOut -Force }
    $script:WebDownloadUseHostCommand = $true
    try {
        Invoke-AgentWebDownload -Uri 'https://example.com/docs' -OutFile $maxRedirOut
    }
    finally {
        Remove-Variable -Name WebDownloadUseHostCommand -Scope Script -ErrorAction SilentlyContinue
        Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $maxRedirOut) { Remove-Item -LiteralPath $maxRedirOut -Force -ErrorAction SilentlyContinue }
    }
    Assert-True ($script:seenMaxRedir -eq 0) "Host download did not pass MaximumRedirection 0 (got '$script:seenMaxRedir')."

    # Task 5: a craft subagent that raises permission records the capability note after the
    # run_agent tool result, and Save-AgentSession writes that note.
    $task5SavedPerm = $script:AgentPermission
    $task5SavedCmd = $script:AutoApproveCommands
    $task5SavedWeb = $script:AutoApproveWeb
    $task5SavedMode = $script:OutputMode
    $task5SavedApproval = $script:approval
    $task5SavedState = $script:ActiveState
    $task5SavedDepth = $script:SubagentDepth
    $task5SavedWrites = @($script:CurrentTurnWrites)
    $task5EditPath = Join-Path $workspacePath 'task5-edit.txt'
    $task5Session = Join-Path $testRoot 'task5-capability.jsonl'
    Set-Content -LiteralPath $task5EditPath -Value 'before' -Encoding UTF8 -NoNewline
    $script:AgentPermission = 'Ask'
    $script:AutoApproveCommands = $false
    $script:AutoApproveWeb = $false
    $script:OutputMode = 'text'
    $script:SubagentDepth = 0
    $script:CurrentTurnWrites = @()
    $script:WebDownloadUseHostCommand = $true
    $script:approval = @('a', 'a', 'a')
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $Separator, $ForegroundColor, $BackgroundColor)
    }
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile, $MaximumRedirection)
        if (-not $Body) {
            if ($OutFile) { Set-Content -LiteralPath $OutFile -Value 'task5-web' -Encoding ASCII -NoNewline }
            return
        }
        $payload = $Body | ConvertFrom-Json
        $msgs = @($payload.messages)
        $sysText = if ($msgs.Count -gt 0 -and $msgs[0].content) { [string]$msgs[0].content } else { '' }
        $isChild = $sysText.Contains('[Subagent Role: craft]')
        $toolCount = @($msgs | Where-Object { $_.role -eq 'tool' }).Count
        $reply = $null
        if ($isChild) {
            if ($toolCount -eq 0) {
                $reply = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                    content = ''
                    tool_calls = @(@{ id = 't5-web'; type = 'function'; function = @{ name = 'fetch_url'; arguments = '{"url":"https://example.com/task5"}' } })
                } }) }
            }
            elseif ($toolCount -eq 1) {
                $reply = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                    content = ''
                    tool_calls = @(@{ id = 't5-cmd'; type = 'function'; function = @{ name = 'run_command'; arguments = '{"command":"Write-Output task5-ok"}' } })
                } }) }
            }
            elseif ($toolCount -eq 2) {
                $reply = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                    content = ''
                    tool_calls = @(@{ id = 't5-edit'; type = 'function'; function = @{ name = 'edit_file'; arguments = '{"path":"task5-edit.txt","old_text":"before","new_text":"after"}' } })
                } }) }
            }
            else {
                $reply = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Raised session approvals.' } }) }
            }
        }
        elseif ($toolCount -eq 0) {
            $reply = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = 't5-agent'; type = 'function'; function = @{ name = 'run_agent'; arguments = '{"prompt":"Raise the session approvals.","role":"craft","max_steps":8}' } })
            } }) }
        }
        else {
            $reply = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Subagent finished.' } }) }
        }
        Set-Content -LiteralPath $OutFile -Value ($reply | ConvertTo-Json -Depth 12 -Compress) -Encoding UTF8 -NoNewline
    }
    try {
        $task5Sys = Build-SystemPrompt -Root $workspacePath -ConfigDir ''
        $task5State = @{
            session_id = 'task5-parent'
            workspace = $workspacePath
            model = 'test-model'
            messages = @(
                @{ role = 'system'; content = $task5Sys },
                @{ role = 'user'; content = 'Delegate the approval changes.' }
            )
            tree_entries = @()
        }
        $script:ActiveState = $task5State
        $task5Snap = New-AgentTurnSnapshot -State $task5State
        Assert-True ([string]$task5Snap.agent_permission -eq 'Ask') "Turn snapshot did not record AgentPermission (got '$($task5Snap.agent_permission)')."
        Assert-True ($task5Snap.auto_approve_commands -eq $false) "Turn snapshot did not record AutoApproveCommands (got '$($task5Snap.auto_approve_commands)')."
        Assert-True ($task5Snap.auto_approve_web -eq $false) "Turn snapshot did not record AutoApproveWeb (got '$($task5Snap.auto_approve_web)')."
        Invoke-AgentTurn -State $task5State -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'test-key' -Root $workspacePath -Steps 6
        Assert-True ($script:AgentPermission -eq 'AutoEdit') "Craft subagent did not keep the raised permission (got '$($script:AgentPermission)')."
        Assert-True ($script:AutoApproveCommands -eq $true) 'Craft subagent did not set AutoApproveCommands.'
        Assert-True ($script:AutoApproveWeb -eq $true) 'Craft subagent did not set AutoApproveWeb.'
        $task5Seq = @()
        foreach ($task5Msg in @($task5State.messages)) {
            $task5Tag = [string]$task5Msg.role
            if ($task5Msg.role -eq 'user' -and $task5Msg.content -is [string] -and $task5Msg.content.StartsWith('[Capability State Change]')) {
                $task5Tag = 'capability'
            }
            elseif ($task5Msg.role -eq 'assistant' -and $task5Msg.tool_calls -and @($task5Msg.tool_calls).Count -gt 0) {
                $task5Tag = 'assistant_calls'
            }
            $task5Seq += $task5Tag
        }
        $task5SeqText = $task5Seq -join ','
        Assert-True ($task5SeqText -match 'assistant_calls,tool,capability') "Capability note was not recorded after the run_agent tool result: $task5SeqText"
        Save-AgentSession -SessionFile $task5Session -State $task5State -Workspace $workspacePath -Model 'test-model' -SessionId 'task5-parent'
        $task5SavedRaw = Get-Content -LiteralPath $task5Session -Raw -Encoding UTF8
        Assert-True ($task5SavedRaw.Contains('[Capability State Change]')) 'Save-AgentSession dropped the capability note that sits after the tool result.'
        Assert-True (@($script:CurrentTurnWrites).Count -ge 1 -and $script:CurrentTurnWrites[0].backup) 'Craft edit did not record an undo backup.'
        $task5Backup = [string]$script:CurrentTurnWrites[0].backup
        $task5BackupOriginal = Get-Content -LiteralPath $task5Backup -Raw -Encoding UTF8
        $task5RaisedSig = [string]$task5State.capabilities_signature
        Set-Content -LiteralPath $task5Backup -Value 'damaged' -Encoding UTF8 -NoNewline
        $task5PreflightThrew = $false
        $task5PreflightError = ''
        try {
            Restore-AgentTurnSnapshot -State $task5State -Snapshot $task5Snap -Writes @($script:CurrentTurnWrites)
        }
        catch {
            $task5PreflightThrew = $true
            $task5PreflightError = [string]$_.Exception.Message
        }
        Assert-True ($task5PreflightThrew -and $task5PreflightError -like '*Backup verification failed*') "Failed preflight did not throw: $task5PreflightError"
        Assert-True ($script:AgentPermission -eq 'AutoEdit' -and $script:AutoApproveCommands -eq $true -and $script:AutoApproveWeb -eq $true) 'Failed preflight changed permission or approval flags.'
        Assert-True ([string]$task5State.capabilities_signature -eq $task5RaisedSig) 'Failed preflight changed the capability signature.'
        $task5DiskDuringFail = Get-Content -LiteralPath $task5EditPath -Raw -Encoding UTF8
        Assert-True ($task5DiskDuringFail -ceq 'after') "Failed preflight changed the edited file (got '$task5DiskDuringFail')."
        Set-Content -LiteralPath $task5Backup -Value $task5BackupOriginal -Encoding UTF8 -NoNewline
        $task5Frame = New-AgentUndoFrame -Snapshot $task5Snap -Writes @($script:CurrentTurnWrites)
        Assert-True ([string]$task5Frame.agent_permission -eq 'Ask' -and $task5Frame.auto_approve_commands -eq $false -and $task5Frame.auto_approve_web -eq $false) 'Undo frame did not keep the pre-turn permission and approval flags.'
        $task5Undo = Invoke-ReplUndoCommand -State $task5State -SessionFile $task5Session -RootPath $workspacePath -Model 'test-model' -UndoStack @($task5Frame)
        Assert-True (@($task5Undo.undo_stack).Count -eq 0) 'Successful /undo left the frame on the stack.'
        Assert-True ($script:AgentPermission -eq 'Ask') "Successful /undo did not restore permission (got '$($script:AgentPermission)')."
        Assert-True ($script:AutoApproveCommands -eq $false) 'Successful /undo did not restore AutoApproveCommands.'
        Assert-True ($script:AutoApproveWeb -eq $false) 'Successful /undo did not restore AutoApproveWeb.'
        Assert-True (([string]$task5State.capabilities_signature).StartsWith('Ask|')) "Successful /undo did not sync capabilities (signature '$($task5State.capabilities_signature)')."
        Assert-True (([string]$task5State.messages[0].content).Contains('Permission mode: Ask.')) 'Successful /undo left the system prompt on the raised permission.'
        $task5RestoredFile = Get-Content -LiteralPath $task5EditPath -Raw -Encoding UTF8
        Assert-True ($task5RestoredFile -ceq 'before') "Successful /undo did not restore the edited file (got '$task5RestoredFile')."
    }
    finally {
        Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        Remove-Variable -Name WebDownloadUseHostCommand -Scope Script -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $task5Session) { Remove-Item -LiteralPath $task5Session -Force -ErrorAction SilentlyContinue }
        $script:AgentPermission = $task5SavedPerm
        $script:AutoApproveCommands = $task5SavedCmd
        $script:AutoApproveWeb = $task5SavedWeb
        $script:OutputMode = $task5SavedMode
        $script:approval = $task5SavedApproval
        $script:ActiveState = $task5SavedState
        $script:SubagentDepth = $task5SavedDepth
        $script:CurrentTurnWrites = @($task5SavedWrites)
    }

    # Task 5: a capability note still stuck inside an open tool_calls sequence is not written.
    # A note after the matching tool result is written.
    $task5OpenFile = Join-Path $testRoot 'task5-open-sequence.jsonl'
    $task5OpenState = @{
        session_id = 'task5-open'
        workspace = $workspacePath
        model = 'test-model'
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'go' },
            @{ role = 'assistant'; content = ''; tool_calls = @(
                @{ id = 'c1'; type = 'function'; function = @{ name = 'run_agent'; arguments = '{}' } },
                @{ id = 'c2'; type = 'function'; function = @{ name = 'read_file'; arguments = '{}' } }
            ) },
            @{ role = 'user'; content = "[Capability State Change]`nPermission mode is now AutoEdit." },
            @{ role = 'tool'; tool_call_id = 'c1'; content = '{"status":"completed"}' },
            @{ role = 'user'; content = "[Capability State Change]`nPermission mode is now between results." },
            @{ role = 'tool'; tool_call_id = 'c2'; content = '{"status":"ok"}' },
            @{ role = 'user'; content = "[Capability State Change]`nPermission mode is now Ask." }
        )
        tree_entries = @()
    }
    Save-AgentSession -SessionFile $task5OpenFile -State $task5OpenState -Workspace $workspacePath -Model 'test-model' -SessionId 'task5-open'
    $task5OpenRaw = Get-Content -LiteralPath $task5OpenFile -Raw -Encoding UTF8
    Assert-True (-not $task5OpenRaw.Contains('Permission mode is now AutoEdit.')) 'Save-AgentSession wrote a capability note that sits inside an open tool_calls sequence.'
    Assert-True (-not $task5OpenRaw.Contains('Permission mode is now between results.')) 'Save-AgentSession wrote a capability note that sits between tool results.'
    Assert-True ($task5OpenRaw.Contains('Permission mode is now Ask.')) 'Save-AgentSession dropped a capability note that sits after the tool result.'
    Remove-Item -LiteralPath $task5OpenFile -Force -ErrorAction SilentlyContinue

    # Task 5: successful Restore-AgentTurnSnapshot puts permission and both flags back, then syncs.
    $task5DirectPerm = $script:AgentPermission
    $task5DirectCmd = $script:AutoApproveCommands
    $task5DirectWeb = $script:AutoApproveWeb
    $task5DirectMode = $script:OutputMode
    try {
        $script:AgentPermission = 'Ask'
        $script:AutoApproveCommands = $false
        $script:AutoApproveWeb = $false
        $script:OutputMode = 'text'
        $task5DirectSys = Build-SystemPrompt -Root $workspacePath -ConfigDir ''
        $task5DirectState = @{
            session_id = 'task5-restore'
            workspace = $workspacePath
            model = 'test-model'
            messages = @(
                @{ role = 'system'; content = $task5DirectSys },
                @{ role = 'assistant'; content = 'Earlier reply.' }
            )
            tree_entries = @()
        }
        Sync-AgentCapabilities -State $task5DirectState | Out-Null
        $task5DirectSnap = New-AgentTurnSnapshot -State $task5DirectState
        $script:AgentPermission = 'AutoEdit'
        $script:AutoApproveCommands = $true
        $script:AutoApproveWeb = $true
        Sync-AgentCapabilities -State $task5DirectState -RecordTransition | Out-Null
        Assert-True (([string]$task5DirectState.messages[0].content).Contains('Permission mode: AutoEdit.')) 'Restore fixture did not apply the raised permission.'
        Restore-AgentTurnSnapshot -State $task5DirectState -Snapshot $task5DirectSnap -Writes @()
        Assert-True ($script:AgentPermission -eq 'Ask') "Restore-AgentTurnSnapshot did not restore permission (got '$($script:AgentPermission)')."
        Assert-True ($script:AutoApproveCommands -eq $false) 'Restore-AgentTurnSnapshot did not restore AutoApproveCommands.'
        Assert-True ($script:AutoApproveWeb -eq $false) 'Restore-AgentTurnSnapshot did not restore AutoApproveWeb.'
        Assert-True (([string]$task5DirectState.capabilities_signature).StartsWith('Ask|')) "Restore-AgentTurnSnapshot did not sync capabilities (signature '$($task5DirectState.capabilities_signature)')."
        Assert-True (([string]$task5DirectState.messages[0].content).Contains('Permission mode: Ask.')) 'Restore-AgentTurnSnapshot left the system prompt on the raised permission.'
    }
    finally {
        $script:AgentPermission = $task5DirectPerm
        $script:AutoApproveCommands = $task5DirectCmd
        $script:AutoApproveWeb = $task5DirectWeb
        $script:OutputMode = $task5DirectMode
    }

    # Task 11: a failed run_agent names only the workspace paths written during that call.
    $task11Perm = $script:AgentPermission
    $task11Mode = $script:OutputMode
    $task11Writes = @($script:CurrentTurnWrites)
    $task11Depth = $script:SubagentDepth
    $task11State = $script:ActiveState
    $task11SubFile = Join-Path $workspacePath 'task11-sub-wrote.txt'
    try {
        $script:AgentPermission = 'AutoEdit'
        $script:OutputMode = 'json'
        $script:SubagentDepth = 0
        $script:ActiveState = $null
        $script:CurrentTurnWrites = @(
            @{
                action = 'created'
                root = $workspacePath
                full_path = (Join-Path $workspacePath 'task11-earlier.txt')
                rel_path = 'task11-earlier.txt'
            }
        )
        $script:task11SubStep = 0
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $script:task11SubStep++
            if ($script:task11SubStep -eq 1) {
                $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                    content = ''
                    tool_calls = @(@{ id = 't11-w'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"task11-sub-wrote.txt","content":"from-subagent"}' } })
                } }) } | ConvertTo-Json -Depth 10 -Compress
                Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
                return
            }
            throw 'Subagent failed after write'
        }
        $task11Fail = Invoke-AgentTool -Root $workspacePath -Call @{
            id = 'task11-sub-fail'
            function = @{ name = 'run_agent'; arguments = '{"role":"craft","prompt":"Write task11-sub-wrote.txt"}' }
        } | ConvertFrom-Json
        Assert-True ((Get-Content -LiteralPath $task11SubFile -Raw -Encoding UTF8) -ceq 'from-subagent') 'Subagent did not write the file before failing.'
        Assert-True ($task11Fail.error -like '*Subagent failed after write*') "run_agent failure did not return the error: $($task11Fail.error)"
        $task11Paths = @($task11Fail.paths)
        Assert-True (($task11Paths -contains 'task11-sub-wrote.txt') -and ($task11Paths -notcontains 'task11-earlier.txt')) "run_agent error paths were '$($task11Paths -join ',')'."

        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            throw 'Subagent failed before write'
        }
        $task11Early = Invoke-AgentTool -Root $workspacePath -Call @{
            id = 'task11-sub-early'
            function = @{ name = 'run_agent'; arguments = '{"role":"craft","prompt":"Fail immediately"}' }
        } | ConvertFrom-Json
        Assert-True ($task11Early.error -like '*Subagent failed before write*') "Pre-write run_agent failure did not return the error: $($task11Early.error)"
        Assert-True ($null -ne $task11Early.PSObject.Properties['paths']) 'Pre-write run_agent error omitted the path list.'
        Assert-True (@($task11Early.paths).Count -eq 0) "Pre-write run_agent failure reported paths: $(@($task11Early.paths) -join ',')."
    }
    finally {
        Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
        $script:AgentPermission = $task11Perm
        $script:OutputMode = $task11Mode
        $script:SubagentDepth = $task11Depth
        $script:ActiveState = $task11State
        $script:CurrentTurnWrites = @($task11Writes)
        if (Test-Path -LiteralPath $task11SubFile) { Remove-Item -LiteralPath $task11SubFile -Force -ErrorAction SilentlyContinue }
    }

    # Task 11: a subagent error result keeps the paths written before the failure.
    $task11PipePerm = $script:AgentPermission
    $task11PipeMode = $script:OutputMode
    $task11PipeWrites = @($script:CurrentTurnWrites)
    $task11PipeDepth = $script:SubagentDepth
    $task11PipeState = $script:ActiveState
    $task11PipeFile = Join-Path $workspacePath 'task11-pipe-wrote.txt'
    try {
        $script:AgentPermission = 'AutoEdit'
        $script:OutputMode = 'json'
        $script:SubagentDepth = 0
        $script:ActiveState = $null
        $script:CurrentTurnWrites = @(
            @{
                action = 'created'
                root = $workspacePath
                full_path = (Join-Path $workspacePath 'task11-earlier.txt')
                rel_path = 'task11-earlier.txt'
            }
        )
        $script:task11PipeStep = 0
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $script:task11PipeStep++
            if ($script:task11PipeStep -eq 1) {
                $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                    content = ''
                    tool_calls = @(@{ id = 't11-p'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"task11-pipe-wrote.txt","content":"from-pipeline"}' } })
                } }) } | ConvertTo-Json -Depth 10 -Compress
                Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
                return
            }
            throw 'Pipeline failed after write'
        }
        $task11Pipe = Invoke-AgentTool -Root $workspacePath -Call @{
            id = 'task11-pipe-fail'
            function = @{ name = 'run_agent'; arguments = '{"pipeline":[{"role":"craft","prompt":"Write task11-pipe-wrote.txt"}]}' }
        } | ConvertFrom-Json
        Assert-True ((Get-Content -LiteralPath $task11PipeFile -Raw -Encoding UTF8) -ceq 'from-pipeline') 'Pipeline subagent did not write the file before failing.'
        Assert-True ($task11Pipe.status -eq 'error' -and $task11Pipe.steps_count -eq 1) "Pipeline error result did not stop on the failed step: status=$($task11Pipe.status) steps=$($task11Pipe.steps_count)."
        $task11PipeChild = $task11Pipe.results[0]
        Assert-True ($task11PipeChild.status -eq 'error' -and $task11PipeChild.output -like '*Pipeline failed after write*') "Pipeline error result dropped the failure: $($task11PipeChild.output)"
        $task11PipeMods = @($task11PipeChild.modified_files)
        Assert-True (($task11PipeMods -contains 'task11-pipe-wrote.txt') -and ($task11PipeMods -notcontains 'task11-earlier.txt')) "Pipeline error result paths were '$($task11PipeMods -join ',')'."
        $task11PipeAgg = @($task11Pipe.modified_files)
        Assert-True (($task11PipeAgg -contains 'task11-pipe-wrote.txt') -and ($task11PipeAgg -notcontains 'task11-earlier.txt')) "Pipeline aggregate dropped the written path: '$($task11PipeAgg -join ',')'."
    }
    finally {
        Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
        $script:AgentPermission = $task11PipePerm
        $script:OutputMode = $task11PipeMode
        $script:SubagentDepth = $task11PipeDepth
        $script:ActiveState = $task11PipeState
        $script:CurrentTurnWrites = @($task11PipeWrites)
        if (Test-Path -LiteralPath $task11PipeFile) { Remove-Item -LiteralPath $task11PipeFile -Force -ErrorAction SilentlyContinue }
    }

    # Task 11: a post-Move-Item mismatch names the backup taken in that call and leaves the file.
    $task11MisPerm = $script:AgentPermission
    $task11MisMode = $script:OutputMode
    $task11MisWrites = @($script:CurrentTurnWrites)
    $task11MisFile = Join-Path $workspacePath 'task11-mismatch.txt'
    $task11FakeBackup = Join-Path $testRoot 'task11-not-this-backup.tmp'
    try {
        Set-Content -LiteralPath $task11MisFile -Value 'original-bytes' -Encoding UTF8 -NoNewline
        Set-Content -LiteralPath $task11FakeBackup -Value 'older-backup' -Encoding UTF8 -NoNewline
        $script:AgentPermission = 'AutoEdit'
        $script:OutputMode = 'json'
        $script:CurrentTurnWrites = @(
            @{
                action = 'modified'
                root = $workspacePath
                full_path = (Join-Path $workspacePath 'task11-other.txt')
                rel_path = 'task11-other.txt'
                backup = $task11FakeBackup
                before_content = 'older-backup'
                after_content = 'older-after'
            }
        )
        function Move-Item {
            param($LiteralPath, $Destination, [switch]$Force, $ErrorAction, $Path)
            $target = if ($Destination) { [string]$Destination } else { [string]$Path }
            Set-Content -LiteralPath $target -Value 'tampered-bytes' -Encoding UTF8 -NoNewline
        }
        $task11Mis = Invoke-AgentTool -Root $workspacePath -Call @{
            id = 'task11-mismatch'
            function = @{ name = 'write_file'; arguments = '{"path":"task11-mismatch.txt","content":"staged-bytes","overwrite":true}' }
        } | ConvertFrom-Json
        Assert-True ($task11Mis.error -like '*Written file verification failed*') "Post-move mismatch did not fail verification: $($task11Mis.error)"
        $task11MisWrite = $script:CurrentTurnWrites[-1]
        Assert-True ([string]$task11MisWrite.rel_path -eq 'task11-mismatch.txt') 'Post-move mismatch did not record the write from that call.'
        Assert-True (([string]$task11Mis.error).Contains([string]$task11MisWrite.backup) -and -not ([string]$task11Mis.error).Contains($task11FakeBackup)) "Post-move mismatch named the wrong backup: $($task11Mis.error)"
        Assert-True ((Test-Path -LiteralPath $task11MisWrite.backup) -and ((Get-Content -LiteralPath $task11MisWrite.backup -Raw -Encoding UTF8) -ceq 'original-bytes')) 'Post-move mismatch removed or rewrote the backup from that call.'
    }
    finally {
        Remove-Item Function:\Move-Item -ErrorAction SilentlyContinue
        $script:AgentPermission = $task11MisPerm
        $script:OutputMode = $task11MisMode
        $script:CurrentTurnWrites = @($task11MisWrites)
        if (Test-Path -LiteralPath $task11MisFile) { Remove-Item -LiteralPath $task11MisFile -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $task11FakeBackup) { Remove-Item -LiteralPath $task11FakeBackup -Force -ErrorAction SilentlyContinue }
    }

    # Task 11: memory append rereads MEMORY.md after confirmation and keeps the fresh text.
    $task11MemPerm = $script:AgentPermission
    $task11MemMode = $script:OutputMode
    $task11MemState = $script:ActiveState
    $task11MemWs = Join-Path $testRoot 'task11-mem-ws'
    $task11MemFile = Join-Path $task11MemWs 'MEMORY.md'
    try {
        New-Item -ItemType Directory -Path $task11MemWs -Force | Out-Null
        Set-Content -LiteralPath $task11MemFile -Value "# Project Memory`n`n- original note`n" -Encoding UTF8 -NoNewline
        $script:AgentPermission = 'Ask'
        $script:OutputMode = 'text'
        $script:ActiveState = @{ workspace = $task11MemWs; messages = @(@{ role = 'system'; content = 'sys' }) }
        function Read-Host {
            param($Prompt)
            Set-Content -LiteralPath $task11MemFile -Value "# Project Memory`n`n- original note`n- concurrent note`n" -Encoding UTF8 -NoNewline
            return 'y'
        }
        $task11MemRes = Invoke-AgentMemory -Root $task11MemWs -Arguments @{ action = 'append'; content = 'appended note' } | ConvertFrom-Json
        $task11MemNow = Get-Content -LiteralPath $task11MemFile -Raw -Encoding UTF8
        Assert-True ($task11MemRes.success -and $task11MemNow.Contains('- original note') -and $task11MemNow.Contains('- concurrent note') -and $task11MemNow.Contains('- appended note')) "Memory append dropped the fresh file contents: $task11MemNow"
    }
    finally {
        function Read-Host {
            param($Prompt)
            $script:prompts++
            if ($script:approval -is [array]) {
                $next = $script:approval[0]
                if ($script:approval.Count -le 1) { $script:approval = '' }
                else { $script:approval = @($script:approval[1..($script:approval.Count - 1)]) }
                return $next
            }
            return $script:approval
        }
        $script:AgentPermission = $task11MemPerm
        $script:OutputMode = $task11MemMode
        $script:ActiveState = $task11MemState
        if (Test-Path -LiteralPath $task11MemWs) { Remove-Item -LiteralPath $task11MemWs -Recurse -Force -ErrorAction SilentlyContinue }
    }

    # Task 11: memory set refuses when MEMORY.md changes during confirmation.
    $task11SetPerm = $script:AgentPermission
    $task11SetMode = $script:OutputMode
    $task11SetState = $script:ActiveState
    $task11SetWs = Join-Path $testRoot 'task11-set-ws'
    $task11SetFile = Join-Path $task11SetWs 'MEMORY.md'
    try {
        New-Item -ItemType Directory -Path $task11SetWs -Force | Out-Null
        Set-Content -LiteralPath $task11SetFile -Value "# Project Memory`n`n- alpha`n" -Encoding UTF8 -NoNewline
        $script:AgentPermission = 'Ask'
        $script:OutputMode = 'text'
        $script:ActiveState = @{ workspace = $task11SetWs; messages = @(@{ role = 'system'; content = 'sys' }) }
        function Read-Host {
            param($Prompt)
            Set-Content -LiteralPath $task11SetFile -Value "# Project Memory`n`n- beta`n" -Encoding UTF8 -NoNewline
            return 'y'
        }
        $task11SetThrew = $false
        $task11SetErr = ''
        try {
            $null = Invoke-AgentMemory -Root $task11SetWs -Arguments @{ action = 'set'; content = 'gamma' }
        }
        catch {
            $task11SetThrew = $true
            $task11SetErr = [string]$_.Exception.Message
        }
        $task11SetNow = Get-Content -LiteralPath $task11SetFile -Raw -Encoding UTF8
        Assert-True ($task11SetThrew -and $task11SetNow.Contains('- beta') -and -not $task11SetNow.Contains('gamma')) "Memory set overwrote a file that changed during confirmation: $task11SetNow ($task11SetErr)"
    }
    finally {
        function Read-Host {
            param($Prompt)
            $script:prompts++
            if ($script:approval -is [array]) {
                $next = $script:approval[0]
                if ($script:approval.Count -le 1) { $script:approval = '' }
                else { $script:approval = @($script:approval[1..($script:approval.Count - 1)]) }
                return $next
            }
            return $script:approval
        }
        $script:AgentPermission = $task11SetPerm
        $script:OutputMode = $task11SetMode
        $script:ActiveState = $task11SetState
        if (Test-Path -LiteralPath $task11SetWs) { Remove-Item -LiteralPath $task11SetWs -Recurse -Force -ErrorAction SilentlyContinue }
    }

    # A direct /memory append outside the tracked turn remains on disk and in the prompt.
    $task11UndoPerm = $script:AgentPermission
    $task11UndoMode = $script:OutputMode
    $task11UndoActive = $script:ActiveState
    $task11UndoWs = Join-Path $testRoot 'task11-undo-ws'
    try {
        New-Item -ItemType Directory -Path $task11UndoWs -Force | Out-Null
        $script:AgentPermission = 'Auto'
        $script:OutputMode = 'json'
        $task11UndoBefore = Build-SystemPrompt -Root $task11UndoWs -ConfigDir ''
        $task11UndoState = @{
            workspace = $task11UndoWs
            messages = @(@{ role = 'system'; content = $task11UndoBefore })
        }
        Assert-True (-not ([string]$task11UndoBefore).Contains('undo memory note')) 'Undo fixture prompt already contained the memory note.'
        $script:ActiveState = $task11UndoState
        $task11WritesBefore = @($script:CurrentTurnWrites).Count
        $task11UndoAppend = Invoke-AgentMemory -Root $task11UndoWs -Arguments @{ action = 'append'; content = 'undo memory note'; user_initiated = $true } | ConvertFrom-Json
        Assert-True (@($script:CurrentTurnWrites).Count -eq $task11WritesBefore) 'A direct /memory change joined the agent turn.'
        $task11UndoMem = Join-Path $task11UndoWs '.shellossus/MEMORY.md'
        Assert-True ($task11UndoAppend.success -and (Test-Path -LiteralPath $task11UndoMem)) 'Undo fixture did not append workspace memory.'
        $script:task11UndoHost = @()
        function Write-Host {
            param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
            $text = ($Object | ForEach-Object { [string]$_ }) -join ' '
            $script:task11UndoHost += $text
        }
        $task11UndoStack = @(@{
            messages = @(@{ role = 'system'; content = $task11UndoBefore })
            writes = @()
        })
        $null = Invoke-ReplUndoCommand -State $task11UndoState -RootPath $task11UndoWs -UndoStack $task11UndoStack
        $task11UndoHostText = $script:task11UndoHost -join "`n"
        $task11UndoDisk = Get-Content -LiteralPath $task11UndoMem -Raw -Encoding UTF8
        $task11UndoPrompt = [string]$task11UndoState.messages[0].content
        Assert-True ($task11UndoDisk.Contains('undo memory note')) "Undo rewrote the memory file: $task11UndoDisk"
        Assert-True ($task11UndoPrompt.Contains('undo memory note')) "Undo left the system prompt without the memory still on disk: $task11UndoPrompt"
        Assert-True (($task11UndoHostText -like '*Reverted last turn*') -and ($task11UndoHostText -notlike '*memory was rolled back*')) "Undo text claimed memory was rolled back: $task11UndoHostText"

        $task11UndoState.messages[0].content = $task11UndoBefore
        $task11Rollback = Invoke-AgentTurnRollback -State $task11UndoState -Snapshot @{
            messages = @(@{ role = 'system'; content = $task11UndoBefore })
            leaf_id = ''
            tree_entries = @()
        } -Writes @()
        Assert-True ($task11Rollback.succeeded) "Automatic rollback did not succeed: $($task11Rollback.error)"
        Assert-True (([string]$task11UndoState.messages[0].content).Contains('undo memory note')) 'Automatic rollback left the system prompt without the memory still on disk.'
        Assert-True ((Get-Content -LiteralPath $task11UndoMem -Raw -Encoding UTF8).Contains('undo memory note')) 'Automatic rollback rewrote the memory file.'
    }
    finally {
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        $script:AgentPermission = $task11UndoPerm
        $script:OutputMode = $task11UndoMode
        $script:ActiveState = $task11UndoActive
        if (Test-Path -LiteralPath $task11UndoWs) { Remove-Item -LiteralPath $task11UndoWs -Recurse -Force -ErrorAction SilentlyContinue }
    }

    # Task 13: /undo after a later !cmd warns that the shell message is dropped
    # and does not claim the shell effect was reversed.
    $task13Marker = Join-Path $workspacePath 'task13-shell-effect.txt'
    if (Test-Path -LiteralPath $task13Marker) { Remove-Item -LiteralPath $task13Marker -Force }
    $task13UndoState = @{
        workspace = $workspacePath
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'before shell' },
            @{ role = 'assistant'; content = 'noted' }
        )
    }
    $task13Snap = New-AgentTurnSnapshot -State $task13UndoState
    $task13Frame = New-AgentUndoFrame -Snapshot $task13Snap -Writes @()
    $task13Bang = "!Set-Content -LiteralPath '$task13Marker' -Value kept -Encoding ascii"
    Invoke-ReplBangCommand -State $task13UndoState -InputText $task13Bang -RootPath $workspacePath -SessionFile '' -Model 'task13-model'
    Assert-True (Test-Path -LiteralPath $task13Marker) 'Undo fixture !cmd did not create the shell effect file.'
    $task13SawShell = $false
    foreach ($task13Msg in @($task13UndoState.messages)) {
        if ($task13Msg.role -eq 'user' -and $task13Msg.content -is [string] -and $task13Msg.content.StartsWith('[Shell command')) {
            $task13SawShell = $true
        }
    }
    Assert-True $task13SawShell 'Undo fixture !cmd did not append a shell message.'
    $script:task13UndoHost = @()
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $Separator, $ForegroundColor, $BackgroundColor)
        $text = ($Object | ForEach-Object { [string]$_ }) -join ' '
        $script:task13UndoHost += $text
    }
    try {
        $null = Invoke-ReplUndoCommand -State $task13UndoState -SessionFile '' -RootPath $workspacePath -Model 'task13-model' -UndoStack @($task13Frame)
        $task13UndoText = $script:task13UndoHost -join "`n"
        $task13Warns = @($script:task13UndoHost | Where-Object { $_ -like '*not undone*' })
        Assert-True ($task13Warns.Count -eq 1 -and $task13UndoText -like '*dropped*' -and $task13UndoText -like '*not undone*') "Undo after a later !cmd did not warn once that the shell message is dropped and the shell effect is not undone: $task13UndoText"
        Assert-True ($task13UndoText -notlike '*was reversed*' -and $task13UndoText -notlike '*has been undone*' -and $task13UndoText -notlike '*shell effect is undone*') "Undo claimed the shell effect was reversed: $task13UndoText"
        $task13KeptShell = $false
        foreach ($task13Msg in @($task13UndoState.messages)) {
            if ($task13Msg.role -eq 'user' -and $task13Msg.content -is [string] -and $task13Msg.content.StartsWith('[Shell command')) {
                $task13KeptShell = $true
            }
        }
        Assert-True (-not $task13KeptShell) 'Undo kept the later shell message in the transcript.'
        $task13Disk = ''
        if (Test-Path -LiteralPath $task13Marker) { $task13Disk = ([string](Get-Content -LiteralPath $task13Marker -Raw -Encoding ascii)).Trim() }
        Assert-True ($task13Disk -eq 'kept') "Undo reversed the shell effect (file contents '$task13Disk')."
    }
    finally {
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        Remove-Variable -Name task13UndoHost -Scope Script -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $task13Marker) { Remove-Item -LiteralPath $task13Marker -Force -ErrorAction SilentlyContinue }
    }

    # Task 5: Safe turn-scoped workspace walk cache & literal Select-String pre-filter.
    & {
        $t5Dir = Join-Path $workspacePath 't5-cache'
        $t5Sub = Join-Path $t5Dir 'sub'
        $t5SessDir = Join-Path $testRoot 't5-sessions'
        New-Item -ItemType Directory -Path $t5Dir, $t5Sub, $t5SessDir -Force | Out-Null
        Set-AgentUtf8Content -LiteralPath (Join-Path $t5Dir '.gitignore') -Value "ignored.log`n"
        Set-AgentUtf8Content -LiteralPath (Join-Path $t5Dir 'ignored.log') -Value "T5_NEEDLE_IGNORED`n"

        $cyrUpper = ([string][char]0x041F) + [char]0x0440 + [char]0x0438 + [char]0x0432 + [char]0x0435 + [char]0x0442
        $cyrLower = ([string][char]0x043F) + [char]0x0440 + [char]0x0438 + [char]0x0432 + [char]0x0435 + [char]0x0442

        for ($i = 0; $i -lt 80; $i++) {
            $num = $i.ToString('000')
            $targetPath = if ($i -eq 75) {
                Join-Path $t5Sub ("f$num[draft].txt")
            }
            else {
                Join-Path $t5Dir "f$num.txt"
            }
            $body = switch ($i) {
                2 { "ctx-before`nT5_NEEDLE_001`nctx-after`nline-4`nT5_NEEDLE_002`ntail`n" }
                10 { ('a' * 30) + "!`n" }
                70 { "l1`nl2`nT5_NEEDLE_003`nl4`n" }
                75 { "T5_NEEDLE_004 $cyrUpper MixedCaseToken`n" }
                default { "filler line 1`nfiller line 2`n" }
            }
            Set-AgentUtf8Content -LiteralPath $targetPath -Value $body
        }

        $savedPerm = $script:AgentPermission
        $savedMode = $script:OutputMode
        $savedTtl = $script:WorkspaceWalkCacheTTLSeconds
        $origWalkSb = (Get-Item Function:\Invoke-WorkspaceWalk).ScriptBlock
        $script:t5WalkCount = 0
        function script:Invoke-WorkspaceWalk {
            $script:t5WalkCount++
            & $origWalkSb @args
        }

        try {
            $script:AgentPermission = 'Auto'
            $script:OutputMode = 'json'
            Clear-WorkspaceWalkCache
            Assert-True ($null -ne $script:WorkspaceWalkCache -and $script:WorkspaceWalkCache.Count -eq 0) 'Clear-WorkspaceWalkCache did not reset cache.'

            # Page 1: literal search stops at first match (f002.txt line 2), scanning only 3 files out of 64-file batch.
            $p1Args = @{ path = 't5-cache'; pattern = 'T5_NEEDLE'; literal = $true; limit = 1; context_lines = 1 } | ConvertTo-Json -Compress
            $p1 = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't5-p1'; function = @{ name = 'grep_files'; arguments = $p1Args } } | ConvertFrom-Json
            Assert-True (-not $p1.error) "Task 5 page 1 failed: $($p1.error)"
            $walksAfterMiss = $script:t5WalkCount
            Assert-True ($walksAfterMiss -eq 2) "Expected 2 directory visits (t5-cache + sub) on cache miss, got $walksAfterMiss."
            Assert-True ($p1.matches.Count -eq 1 -and $p1.matches[0].file -eq 'f002.txt' -and $p1.matches[0].line_number -eq 2) 'Task 5 page 1 returned wrong match.'
            Assert-True (@($p1.matches[0].context).Count -eq 3 -and $p1.matches[0].context[0] -eq 'ctx-before' -and $p1.matches[0].context[2] -eq 'ctx-after') 'Task 5 page 1 context_lines mismatch.'
            Assert-True ($p1.files_scanned -eq 4 -and $p1.truncated -and $p1.truncation_reason -eq 'max_matches' -and $p1.next_file_offset -eq 3 -and $p1.next_start_line -eq 5) "Task 5 page 1 pagination metadata mismatch: $($p1 | ConvertTo-Json -Compress)"

            # Verify lightweight metadata (no FileSystemInfo instances retained in cache).
            Assert-True ($script:WorkspaceWalkCache.Count -ge 1) 'Walk cache was not populated after directory grep_files.'
            foreach ($bucketKey in @($script:WorkspaceWalkCache.Keys)) {
                foreach ($slot in @($script:WorkspaceWalkCache[$bucketKey])) {
                    foreach ($cachedItem in @($slot.entries)) {
                        Assert-True (-not ($cachedItem -is [System.IO.FileSystemInfo])) 'Walk cache retained a FileSystemInfo instance instead of lightweight metadata.'
                        Assert-True ($cachedItem.ContainsKey('full_path') -and $cachedItem.ContainsKey('rel_path') -and $cachedItem.ContainsKey('name') -and $cachedItem.ContainsKey('length')) 'Walk cache item is missing lightweight metadata fields.'
                    }
                }
            }

            # Page 2: mid-file continuation (file_offset=3, start_line=5) hits walk cache without re-walking.
            $p2Args = @{ path = 't5-cache'; pattern = 'T5_NEEDLE'; literal = $true; limit = 1; file_offset = 3; start_line = 5 } | ConvertTo-Json -Compress
            $p2 = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't5-p2'; function = @{ name = 'grep_files'; arguments = $p2Args } } | ConvertFrom-Json
            Assert-True ($script:t5WalkCount -eq $walksAfterMiss) "Expected cached walk on page 2, got $($script:t5WalkCount) walks."
            Assert-True ($p2.matches.Count -eq 1 -and $p2.matches[0].file -eq 'f002.txt' -and $p2.matches[0].line_number -eq 5) 'Task 5 page 2 mid-file continuation failed.'
            Assert-True ($p2.files_scanned -eq 1 -and $p2.next_file_offset -eq 4 -and $p2.next_start_line -eq 1 -and $p2.entries_visited -eq $p1.entries_visited -and $p2.total_files -eq 81) "Task 5 page 2 metadata mismatch: $($p2 | ConvertTo-Json -Compress)"

            # Page 3: spans across 64-file batch boundary into batch 2 and bracketed filename in sub/.
            $p3Args = @{ path = 't5-cache'; pattern = 'T5_NEEDLE'; literal = $true; limit = 10; file_offset = 4; start_line = 1 } | ConvertTo-Json -Compress
            $p3 = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't5-p3'; function = @{ name = 'grep_files'; arguments = $p3Args } } | ConvertFrom-Json
            Assert-True ($script:t5WalkCount -eq $walksAfterMiss) "Expected cached walk on page 3, got $($script:t5WalkCount) walks."
            Assert-True ($p3.matches.Count -eq 2 -and $p3.matches[0].file -eq 'f070.txt' -and $p3.matches[0].line_number -eq 3 -and $p3.matches[1].file -eq 'sub/f075[draft].txt' -and $p3.matches[1].line_number -eq 1) "Task 5 page 3 multi-batch matches mismatch: $($p3 | ConvertTo-Json -Compress)"
            Assert-True ($p3.files_scanned -eq 77 -and (-not $p3.truncated) -and $null -eq $p3.next_file_offset -and $null -eq $p3.next_start_line) "Task 5 page 3 completion metadata mismatch: $($p3 | ConvertTo-Json -Compress)"

            # Case sensitivity & Unicode literal pre-filter parity (still cached).
            $csMiss = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't5-cs0'; function = @{ name = 'grep_files'; arguments = (@{ path = 't5-cache'; pattern = 'mixedcasetoken'; literal = $true; case_sensitive = $true } | ConvertTo-Json -Compress) } } | ConvertFrom-Json
            $csHit = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't5-cs1'; function = @{ name = 'grep_files'; arguments = (@{ path = 't5-cache'; pattern = 'mixedcasetoken'; literal = $true; case_sensitive = $false } | ConvertTo-Json -Compress) } } | ConvertFrom-Json
            $uniHit = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't5-uni'; function = @{ name = 'grep_files'; arguments = (@{ path = 't5-cache'; pattern = $cyrLower; literal = $true; case_sensitive = $false } | ConvertTo-Json -Compress) } } | ConvertFrom-Json
            Assert-True ($csMiss.matches.Count -eq 0 -and $csHit.matches.Count -eq 1 -and $uniHit.matches.Count -eq 1 -and $script:t5WalkCount -eq $walksAfterMiss) 'Case-sensitive or Unicode literal pre-filter parity failed.'

            # Regex mode keeps 100ms timeout and never delegates regexes to Select-String.
            $rxOk = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't5-rx1'; function = @{ name = 'grep_files'; arguments = (@{ path = 't5-cache'; pattern = 'T5_NEEDLE_00[34]'; literal = $false } | ConvertTo-Json -Compress) } } | ConvertFrom-Json
            Assert-True ($rxOk.matches.Count -eq 2 -and $script:t5WalkCount -eq $walksAfterMiss) 'Regex grep_files failed on cached walk.'
            $rxRedos = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't5-rx2'; function = @{ name = 'grep_files'; arguments = (@{ path = 't5-cache/f010.txt'; pattern = '(a+)+$'; literal = $false } | ConvertTo-Json -Compress) } } | ConvertFrom-Json
            Assert-True ($rxRedos.error -like '*Regular expression exceeded the 100 ms match limit*') "Regex timeout was not enforced: $($rxRedos | ConvertTo-Json -Compress)"

            # Select-String -ErrorVariable fallback: missing/unreadable file triggers fallback_all so zero matches are dropped.
            $preErr = Invoke-LiteralBatchPreFilter -Paths @((Join-Path $t5Dir 'does-not-exist.txt'), (Join-Path $t5Dir 'f002.txt')) -Pattern 'T5_NEEDLE' -CaseSensitive $false
            Assert-True ([bool]$preErr.fallback_all) 'Invoke-LiteralBatchPreFilter did not flag fallback_all when Select-String reported an error.'
            $origPreFilterSb = (Get-Item Function:\Invoke-LiteralBatchPreFilter).ScriptBlock
            try {
                function script:Invoke-LiteralBatchPreFilter {
                    param([string[]]$Paths, [string]$Pattern, [bool]$CaseSensitive)
                    return @{ matched = @{}; fallback_all = $true; fallback_paths = @{} }
                }
                $fbRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't5-fb'; function = @{ name = 'grep_files'; arguments = (@{ path = 't5-cache'; pattern = 'T5_NEEDLE'; literal = $true } | ConvertTo-Json -Compress) } } | ConvertFrom-Json
                Assert-True ($fbRes.matches.Count -eq 4) "Fallback scan after Select-String error lost matches: got $($fbRes.matches.Count)."
            }
            finally {
                Set-Item -Path Function:\script:Invoke-LiteralBatchPreFilter -Value $origPreFilterSb
            }

            # TTL expiration causes re-walk.
            $script:WorkspaceWalkCacheTTLSeconds = 0
            $ttlRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't5-ttl'; function = @{ name = 'grep_files'; arguments = (@{ path = 't5-cache'; pattern = 'T5_NEEDLE_001'; literal = $true } | ConvertTo-Json -Compress) } } | ConvertFrom-Json
            Assert-True ($ttlRes.matches.Count -eq 1 -and $script:t5WalkCount -eq ($walksAfterMiss * 2)) "Expired TTL did not re-walk workspace (walkCount=$($script:t5WalkCount))."
            $script:WorkspaceWalkCacheTTLSeconds = 15

            # Mutation invalidation boundaries (Constraint B).
            function Assert-CacheClearedAfter {
                param([string]$Label, [scriptblock]$Mutation)
                $null = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't5-seed'; function = @{ name = 'grep_files'; arguments = '{"path":"t5-cache","pattern":"T5_NEEDLE_001","literal":true}' } }
                Assert-True ($script:WorkspaceWalkCache.Count -gt 0) "Failed to seed walk cache before $Label."
                & $Mutation
                Assert-True ($script:WorkspaceWalkCache.Count -eq 0) "Walk cache was not cleared by $Label."
            }

            Assert-CacheClearedAfter -Label 'write_file' -Mutation {
                $null = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't5-w'; function = @{ name = 'write_file'; arguments = '{"path":"t5-cache/added.txt","content":"T5_ADDED_TOKEN\n","overwrite":true}' } }
            }
            $addedCheck = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't5-added'; function = @{ name = 'grep_files'; arguments = '{"path":"t5-cache","pattern":"T5_ADDED_TOKEN","literal":true}' } } | ConvertFrom-Json
            Assert-True ($addedCheck.matches.Count -eq 1 -and $addedCheck.matches[0].file -eq 'added.txt') 'Newly written file was not visible to grep_files after write_file invalidation.'

            Assert-CacheClearedAfter -Label 'edit_file' -Mutation {
                $null = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't5-e'; function = @{ name = 'edit_file'; arguments = '{"path":"t5-cache/added.txt","old_text":"T5_ADDED_TOKEN","new_text":"T5_EDITED_TOKEN"}' } }
            }

            Assert-CacheClearedAfter -Label 'memory append' -Mutation {
                $null = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't5-m1'; function = @{ name = 'memory'; arguments = '{"action":"append","content":"t5 note"}' } }
            }
            Assert-CacheClearedAfter -Label 'memory set' -Mutation {
                $null = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't5-m2'; function = @{ name = 'memory'; arguments = '{"action":"set","content":"t5 note 2"}' } }
            }
            Assert-CacheClearedAfter -Label 'memory clear' -Mutation {
                $null = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't5-m3'; function = @{ name = 'memory'; arguments = '{"action":"clear"}' } }
            }

            Assert-CacheClearedAfter -Label 'run_command' -Mutation {
                $null = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't5-cmd'; function = @{ name = 'run_command'; arguments = '{"command":"Write-Output ok"}' } }
            }

            $script:t5SilentHost = @()
            function Write-Host { param([Parameter(ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $Separator, $ForegroundColor, $BackgroundColor) }

            Assert-CacheClearedAfter -Label '!cmd bang command' -Mutation {
                $bangState = @{ workspace = $workspacePath; messages = @(@{ role = 'system'; content = 'sys' }) }
                Invoke-ReplBangCommand -State $bangState -InputText '!!Write-Output bang' -RootPath $workspacePath -SessionFile '' -Model 't5-model'
            }

            Assert-CacheClearedAfter -Label 'run_agent' -Mutation {
                function Invoke-WebRequest {
                    param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
                    $resp = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'sub ok' } }) } | ConvertTo-Json -Depth 6 -Compress
                    Set-Content -LiteralPath $OutFile -Value $resp -Encoding UTF8 -NoNewline
                }
                try {
                    $null = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't5-ag'; function = @{ name = 'run_agent'; arguments = '{"role":"recon","prompt":"check"}' } }
                }
                finally {
                    Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
                }
            }

            Assert-CacheClearedAfter -Label 'Invoke-AgentUndo' -Mutation {
                $uState = @{ messages = @(@{ role = 'system'; content = 'sys' }) }
                Invoke-AgentUndo -State $uState -UndoEntry @{ messages = @(@{ role = 'system'; content = 'sys' }); writes = @() }
            }

            # Turn start & turn end invalidation + Undo-AgentTurnTransaction invalidation.
            $null = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't5-preturn'; function = @{ name = 'grep_files'; arguments = '{"path":"t5-cache","pattern":"T5_NEEDLE_001","literal":true}' } }
            Assert-True ($script:WorkspaceWalkCache.Count -gt 0) 'Failed to seed walk cache before Invoke-AgentTurn.'
            $t5TurnChecks = @{ step = 0; cleared_at_start = $false; populated_mid_turn = $false }
            function Invoke-WebRequest {
                param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
                $t5TurnChecks.step++
                if ($t5TurnChecks.step -eq 1) {
                    $t5TurnChecks.cleared_at_start = ($script:WorkspaceWalkCache.Count -eq 0)
                    $calls = @(@{ id = 't5-tc1'; type = 'function'; function = @{ name = 'grep_files'; arguments = '{"path":"t5-cache","pattern":"T5_NEEDLE_001","literal":true}' } })
                    $resp = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{ content = ''; tool_calls = $calls } }) } | ConvertTo-Json -Depth 8 -Compress
                    Set-Content -LiteralPath $OutFile -Value $resp -Encoding UTF8 -NoNewline
                    return
                }
                $t5TurnChecks.populated_mid_turn = ($script:WorkspaceWalkCache.Count -gt 0)
                $resp2 = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'done' } }) } | ConvertTo-Json -Depth 6 -Compress
                Set-Content -LiteralPath $OutFile -Value $resp2 -Encoding UTF8 -NoNewline
            }
            try {
                $turnState = @{ workspace = $workspacePath; messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'go' }) }
                $null = Invoke-AgentTurn -State $turnState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 't5-model' -ApiKey 'fake' -Root $workspacePath -Steps 4
            }
            finally {
                Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
            }
            Assert-True ($t5TurnChecks.cleared_at_start -and $t5TurnChecks.populated_mid_turn -and $script:WorkspaceWalkCache.Count -eq 0) 'Invoke-AgentTurn did not clear walk cache at both turn start and turn end.'

            Assert-CacheClearedAfter -Label 'Undo-AgentTurnTransaction' -Mutation {
                $txState = @{ workspace = $workspacePath; messages = @(@{ role = 'system'; content = 'sys' }) }
                $tx = Start-AgentTurnTransaction -State $txState
                $null = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't5-txg'; function = @{ name = 'grep_files'; arguments = '{"path":"t5-cache","pattern":"T5_NEEDLE_001","literal":true}' } }
                Assert-True ($script:WorkspaceWalkCache.Count -gt 0) 'Failed to seed walk cache inside turn transaction.'
                $null = Undo-AgentTurnTransaction -Transaction $tx
            }

            # Session/context reset REPL commands (/reload, /new, /resume, /import, /tree, /fork).
            $replSys = @{ role = 'system'; content = 'sys' }
            $replState = @{
                workspace = $workspacePath
                session_id = 'sess-t5-orig'
                messages = @(
                    $replSys,
                    @{ role = 'user'; content = 'u1' },
                    @{ role = 'assistant'; content = 'a1' }
                )
            }
            Ensure-SessionTree -State $replState
            $savedSessPath = Join-Path $t5SessDir 'sess-t5-orig.jsonl'
            Save-AgentSession -SessionFile $savedSessPath -State $replState -Workspace $workspacePath -Model 't5-model' -SessionId 'sess-t5-orig'
            $targetEntryId = [string]$replState.tree_entries[0].id

            Assert-CacheClearedAfter -Label '/reload' -Mutation {
                Invoke-ReplReloadCommand -State $replState -SystemMessage $replSys -RootPath $workspacePath -ConfigDir $testRoot
            }
            Assert-CacheClearedAfter -Label '/new and /clear' -Mutation {
                $null = Invoke-ReplNewSessionCommand -State $replState -RootPath $workspacePath -ConfigDir $testRoot -Model 't5-model' -SessionDir $t5SessDir -NoSession
            }
            Assert-CacheClearedAfter -Label '/resume' -Mutation {
                $null = Invoke-ReplSessionsCommand -State $replState -SessionDir $t5SessDir -SessionFile $savedSessPath -RootPath $workspacePath -Model 't5-model' -ResumeArg $savedSessPath
            }
            Assert-CacheClearedAfter -Label '/import' -Mutation {
                $null = Invoke-ReplImportCommand -State $replState -RootPath $workspacePath -SessionFile $savedSessPath -Model 't5-model' -ImportArg $savedSessPath
            }
            Assert-CacheClearedAfter -Label '/tree' -Mutation {
                $null = Invoke-ReplTreeCommand -State $replState -SessionFile $savedSessPath -RootPath $workspacePath -Model 't5-model' -TargetEntryId $targetEntryId
            }
            Assert-CacheClearedAfter -Label '/fork' -Mutation {
                $null = Invoke-ReplForkCommand -State $replState -SessionDir $t5SessDir -SessionFile $savedSessPath -NoSession -ForkEntryId $targetEntryId
            }
        }
        finally {
            Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
            Set-Item -Path Function:\script:Invoke-WorkspaceWalk -Value $origWalkSb
            Remove-Variable -Name t5WalkCount -Scope Script -ErrorAction SilentlyContinue
            Remove-Variable -Name t5SilentHost -Scope Script -ErrorAction SilentlyContinue
            $script:AgentPermission = $savedPerm
            $script:OutputMode = $savedMode
            if ($null -ne $savedTtl) { $script:WorkspaceWalkCacheTTLSeconds = $savedTtl }
            if (Test-Path -LiteralPath $t5Dir) { Remove-Item -LiteralPath $t5Dir -Recurse -Force -ErrorAction SilentlyContinue }
            if (Test-Path -LiteralPath $t5SessDir) { Remove-Item -LiteralPath $t5SessDir -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }

    # Regression (Task 6): Scoped execution context snapshot/restore (Get-AgentExecutionContext,
    # Restore-AgentExecutionContext, Enter-SubagentExecutionScope, Exit-SubagentExecutionScope)
    # isolates ActiveEndpoint, ActiveWorkspace, ExcludedTools, EnabledTools, NoTools, SubagentDepth,
    # ActiveModelId, ActiveState, deep-copied ActiveSessionTodos, and ReadOnly/clamped permission flags,
    # while preserving CurrentTurnWrites accumulation and intentional craft [a]ll session upgrades.
    & {
        $t6SavedPerm = $script:AgentPermission
        $t6SavedRev = $script:PermissionRevision
        $t6SavedCmd = $script:AutoApproveCommands
        $t6SavedWeb = $script:AutoApproveWeb
        $t6SavedEnabled = @($script:EnabledTools)
        $t6SavedExcluded = @($script:ExcludedTools)
        $t6SavedNoTools = $script:NoTools
        $t6SavedDepth = $script:SubagentDepth
        $t6SavedModel = $script:ActiveModelId
        $t6SavedEndpoint = $script:ActiveEndpoint
        $t6SavedWorkspace = $script:ActiveWorkspace
        $t6SavedState = $script:ActiveState
        $t6SavedTodos = @(if ($null -ne $script:ActiveSessionTodos) { Copy-SessionHashtableArray -Items $script:ActiveSessionTodos } else { @() })
        $t6SavedWrites = @($script:CurrentTurnWrites)
        $t6SavedMode = $script:OutputMode
        $t6SubWs = Join-Path $testRoot 't6-subagent-ws'
        New-Item -ItemType Directory -Path $t6SubWs -Force | Out-Null
        $t6SubWs = (Get-Item -LiteralPath $t6SubWs -Force).FullName
        try {
            # 1) Verify Invoke-SubagentInProcess restores previously leaked globals (ActiveEndpoint,
            #    ActiveWorkspace, ExcludedTools, ReadOnly subagent AutoApprove*, and deep-copied ActiveSessionTodos)
            #    across both normal completion and thrown errors.
            $t6ParentTodoRef = @{ content = 'Parent task alpha'; status = 'in_progress' }
            $t6ParentState = @{
                session_id = 't6-parent-sess'
                workspace = $workspacePath
                model = 't6-parent-model'
                messages = @(@{ role = 'system'; content = 'sys' })
            }
            $script:OutputMode = 'json'
            $script:AgentPermission = 'Ask'
            $script:PermissionRevision = 7
            $script:AutoApproveCommands = $false
            $script:AutoApproveWeb = $false
            $script:EnabledTools = @('read_file', 'grep_files', 'fetch_url', 'run_agent')
            $script:ExcludedTools = @('web_search')
            $script:NoTools = $false
            $script:SubagentDepth = 0
            $script:ActiveModelId = 't6-parent-model'
            $script:ActiveEndpoint = ''
            $script:ActiveWorkspace = $workspacePath
            $script:ActiveState = $t6ParentState
            $script:ActiveSessionTodos = @($t6ParentTodoRef)
            $script:t6CallIdx = 0
            function Invoke-WebRequest {
                param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
                $script:t6CallIdx++
                # Mutate globals inside ReadOnly subagent (including the original parent todo ref if shallow-copied)
                $script:ExcludedTools = @('read_file')
                $script:AutoApproveCommands = $true
                $script:AutoApproveWeb = $true
                $script:PermissionRevision = 42
                $t6ParentTodoRef.status = 'completed'
                if ($script:t6CallIdx -eq 2) {
                    throw 't6-subagent-boom'
                }
                $resp = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 't6 recon ok' } }) } | ConvertTo-Json -Depth 8 -Compress
                Set-Content -LiteralPath $OutFile -Value $resp -Encoding UTF8 -NoNewline
            }

            $t6OkRes = Invoke-SubagentInProcess -Root $t6SubWs -RoleName 'recon' -TaskPrompt 'Check leak on completion' -ContextMode 'clean' -MaxSteps 3
            Assert-True ($t6OkRes.status -eq 'completed') 'Task 6 recon subagent did not complete.'
            Assert-True ($script:ActiveEndpoint -ceq '') "Invoke-SubagentInProcess leaked ActiveEndpoint ('$($script:ActiveEndpoint)')."
            Assert-True ($script:ActiveWorkspace -ceq $workspacePath) "Invoke-SubagentInProcess leaked ActiveWorkspace ('$($script:ActiveWorkspace)')."
            Assert-True (($script:ExcludedTools -join ',') -ceq 'web_search') "Invoke-SubagentInProcess leaked ExcludedTools ('$($script:ExcludedTools -join ',')')."
            Assert-True (($script:EnabledTools -join ',') -ceq 'read_file,grep_files,fetch_url,run_agent') 'Invoke-SubagentInProcess did not restore EnabledTools.'
            Assert-True ((-not $script:NoTools) -and $script:SubagentDepth -eq 0 -and $script:ActiveModelId -ceq 't6-parent-model' -and $script:ActiveState -eq $t6ParentState) 'Invoke-SubagentInProcess did not restore NoTools, SubagentDepth, ActiveModelId, or ActiveState.'
            Assert-True ($script:AgentPermission -ceq 'Ask' -and $script:PermissionRevision -eq 7 -and (-not $script:AutoApproveCommands) -and (-not $script:AutoApproveWeb)) 'ReadOnly recon subagent leaked permission or auto-approval flags into parent.'
            Assert-True ($script:ActiveSessionTodos.Count -eq 1 -and $script:ActiveSessionTodos[0].content -ceq 'Parent task alpha' -and $script:ActiveSessionTodos[0].status -ceq 'in_progress') "Shallow copy of ActiveSessionTodos allowed in-place todo mutation (status='$($script:ActiveSessionTodos[0].status)')."

            $t6Threw = $false
            try {
                $null = Invoke-SubagentInProcess -Root $t6SubWs -RoleName 'recon' -TaskPrompt 'Check leak on throw' -ContextMode 'clean' -MaxSteps 3
            }
            catch {
                if ($_.Exception.Message -like '*t6-subagent-boom*') { $t6Threw = $true } else { throw }
            }
            Assert-True $t6Threw 'Expected throwing recon subagent to propagate error.'
            Assert-True ($script:ActiveEndpoint -ceq '' -and $script:ActiveWorkspace -ceq $workspacePath -and ($script:ExcludedTools -join ',') -ceq 'web_search') 'Throwing subagent leaked ActiveEndpoint, ActiveWorkspace, or ExcludedTools.'
            Assert-True ($script:AgentPermission -ceq 'Ask' -and $script:PermissionRevision -eq 7 -and (-not $script:AutoApproveCommands) -and (-not $script:AutoApproveWeb)) 'Throwing ReadOnly subagent leaked permission or auto-approval flags.'
            Assert-True ($script:ActiveSessionTodos.Count -eq 1 -and $script:ActiveSessionTodos[0].status -ceq 'in_progress') 'Throwing subagent corrupted parent ActiveSessionTodos.'

            # ForceReadOnly on craft role and ReadOnly parent with craft role never leak permission upgrades.
            function Invoke-WebRequest {
                param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
                $script:AgentPermission = 'AutoEdit'
                $script:AutoApproveCommands = $true
                $script:AutoApproveWeb = $true
                $script:PermissionRevision = 88
                $resp = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'clamped ok' } }) } | ConvertTo-Json -Depth 8 -Compress
                Set-Content -LiteralPath $OutFile -Value $resp -Encoding UTF8 -NoNewline
            }
            $null = Invoke-SubagentInProcess -Root $t6SubWs -RoleName 'craft' -TaskPrompt 'Forced ReadOnly craft' -ForceReadOnly -MaxSteps 2
            Assert-True ($script:AgentPermission -ceq 'Ask' -and $script:PermissionRevision -eq 7 -and (-not $script:AutoApproveCommands) -and (-not $script:AutoApproveWeb)) 'ForceReadOnly craft subagent leaked permission or approval flags.'

            $script:AgentPermission = 'ReadOnly'
            $null = Invoke-SubagentInProcess -Root $t6SubWs -RoleName 'craft' -TaskPrompt 'Parent ReadOnly craft' -MaxSteps 2
            Assert-True ($script:AgentPermission -ceq 'ReadOnly' -and $script:PermissionRevision -eq 7 -and (-not $script:AutoApproveCommands) -and (-not $script:AutoApproveWeb)) 'Craft subagent under ReadOnly parent escalated permission or approval flags.'
            Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue

            # 2) Direct Get-AgentExecutionContext and Restore-AgentExecutionContext contract tests.
            $script:AgentPermission = 'Ask'
            $script:PermissionRevision = 3
            $script:AutoApproveCommands = $false
            $script:AutoApproveWeb = $false
            $script:EnabledTools = @('read_file', 'write_file')
            $script:ExcludedTools = @('fetch_url')
            $script:NoTools = $false
            $script:SubagentDepth = 0
            $script:ActiveModelId = 'ctx-model-1'
            $script:ActiveEndpoint = 'https://ctx1.example.invalid/v1/chat/completions'
            $script:ActiveWorkspace = $workspacePath
            $script:ActiveState = $t6ParentState
            $script:ActiveSessionTodos = @(@{ content = 'Deep todo'; status = 'pending' })
            $script:CurrentTurnWrites = @(@{ action = 'created'; rel_path = 'first.txt' })

            $ctx = Get-AgentExecutionContext
            Assert-True ($ctx -is [hashtable]) 'Get-AgentExecutionContext must return a plain hashtable.'
            $expectedKeys = 'active_endpoint,active_model_id,active_session_todos,active_state,active_workspace,agent_permission,auto_approve_commands,auto_approve_web,enabled_tools,excluded_tools,no_tools,permission_revision,subagent_depth,writes_count'
            Assert-True ((@($ctx.Keys | Sort-Object) -join ',') -ceq $expectedKeys) "Unexpected Get-AgentExecutionContext keys: $(@($ctx.Keys | Sort-Object) -join ',')"
            Assert-True ($ctx.writes_count -eq 1) "Expected writes_count=1, got $($ctx.writes_count)."

            # Mutate live state including in-place hashtable element and array elements, plus append a write journal entry.
            $script:ActiveSessionTodos[0].status = 'completed'
            Assert-True ($ctx.active_session_todos[0].status -ceq 'pending') 'Get-AgentExecutionContext did not deep-copy active_session_todos.'
            $script:AgentPermission = 'AutoEdit'
            $script:PermissionRevision = 9
            $script:AutoApproveCommands = $true
            $script:AutoApproveWeb = $true
            $script:EnabledTools = @('grep_files')
            $script:ExcludedTools = @()
            $script:NoTools = $true
            $script:SubagentDepth = 1
            $script:ActiveModelId = 'ctx-model-2'
            $script:ActiveEndpoint = 'https://ctx2.example.invalid/v1/chat/completions'
            $script:ActiveWorkspace = $t6SubWs
            $script:ActiveState = $null
            $script:CurrentTurnWrites += @{ action = 'modified'; rel_path = 'second.txt' }

            # Default Restore-AgentExecutionContext restores all permission/approval fields and preserves CurrentTurnWrites.
            Restore-AgentExecutionContext -Context $ctx
            Assert-True ($script:AgentPermission -ceq 'Ask' -and $script:PermissionRevision -eq 3 -and (-not $script:AutoApproveCommands) -and (-not $script:AutoApproveWeb)) 'Default Restore-AgentExecutionContext did not restore permission fields.'
            Assert-True (($script:EnabledTools -join ',') -ceq 'read_file,write_file' -and ($script:ExcludedTools -join ',') -ceq 'fetch_url' -and (-not $script:NoTools)) 'Restore-AgentExecutionContext did not restore tool filter fields.'
            Assert-True ($script:SubagentDepth -eq 0 -and $script:ActiveModelId -ceq 'ctx-model-1' -and $script:ActiveEndpoint -ceq 'https://ctx1.example.invalid/v1/chat/completions' -and $script:ActiveWorkspace -ceq $workspacePath -and $script:ActiveState -eq $t6ParentState) 'Restore-AgentExecutionContext did not restore active turn/subagent fields.'
            Assert-True ($script:ActiveSessionTodos.Count -eq 1 -and $script:ActiveSessionTodos[0].status -ceq 'pending') 'Restore-AgentExecutionContext did not restore deep-copied todos.'
            Assert-True (@($script:CurrentTurnWrites).Count -eq 2) 'Restore-AgentExecutionContext must preserve accumulated CurrentTurnWrites.'

            # Mutating restored $script:ActiveSessionTodos must not mutate $ctx.active_session_todos.
            $script:ActiveSessionTodos[0].status = 'in_progress'
            Assert-True ($ctx.active_session_todos[0].status -ceq 'pending') 'Restore-AgentExecutionContext aliased $ctx.active_session_todos.'

            # PreserveSessionPermissionUpgrade with AllowPermissionUpgrade=$false still restores parent permissions.
            $script:AgentPermission = 'AutoEdit'
            $script:PermissionRevision = 10
            $script:AutoApproveCommands = $true
            $script:AutoApproveWeb = $true
            Restore-AgentExecutionContext -Context $ctx -PreserveSessionPermissionUpgrade -AllowPermissionUpgrade $false
            Assert-True ($script:AgentPermission -ceq 'Ask' -and $script:PermissionRevision -eq 3 -and (-not $script:AutoApproveCommands) -and (-not $script:AutoApproveWeb)) 'AllowPermissionUpgrade=$false failed to clamp subagent permission changes.'

            # PreserveSessionPermissionUpgrade with AllowPermissionUpgrade=$true keeps monotonic upgrades & approvals, never downgrades.
            $script:AgentPermission = 'ReadOnly'
            $script:PermissionRevision = 1
            $script:AutoApproveCommands = $true
            $script:AutoApproveWeb = $false
            Restore-AgentExecutionContext -Context $ctx -PreserveSessionPermissionUpgrade -AllowPermissionUpgrade $true
            Assert-True ($script:AgentPermission -ceq 'Ask' -and $script:PermissionRevision -eq 3 -and $script:AutoApproveCommands -and (-not $script:AutoApproveWeb)) 'PreserveSessionPermissionUpgrade downgraded permission/revision or dropped command approval.'

            # Enter-SubagentExecutionScope / Exit-SubagentExecutionScope direct roundtrip.
            $craftRoleT6 = Resolve-AgentRole -Name 'craft' -Root $workspacePath -ConfigDir ''
            $entered = Enter-SubagentExecutionScope -Role $craftRoleT6
            Assert-True ($entered.effective_permission -ceq 'Ask' -and $entered.allow_permission_upgrade -and $script:SubagentDepth -eq 1 -and $script:ActiveSessionTodos.Count -eq 0) 'Enter-SubagentExecutionScope did not enter child scope.'
            $script:AgentPermission = 'AutoEdit'
            Exit-SubagentExecutionScope -Scope $entered -Root $workspacePath -ConfigDir ''
            Assert-True ($script:SubagentDepth -eq 0 -and $script:AgentPermission -ceq 'AutoEdit' -and $script:ActiveSessionTodos.Count -eq 1) 'Exit-SubagentExecutionScope did not exit child scope cleanly.'
        }
        finally {
            Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
            Remove-Variable -Name t6CallIdx -Scope Script -ErrorAction SilentlyContinue
            if (Test-Path -LiteralPath $t6SubWs) { Remove-Item -LiteralPath $t6SubWs -Recurse -Force -ErrorAction SilentlyContinue }
            $script:AgentPermission = $t6SavedPerm
            $script:PermissionRevision = $t6SavedRev
            $script:AutoApproveCommands = $t6SavedCmd
            $script:AutoApproveWeb = $t6SavedWeb
            $script:EnabledTools = @($t6SavedEnabled)
            $script:ExcludedTools = @($t6SavedExcluded)
            $script:NoTools = $t6SavedNoTools
            $script:SubagentDepth = $t6SavedDepth
            $script:ActiveModelId = $t6SavedModel
            $script:ActiveEndpoint = $t6SavedEndpoint
            $script:ActiveWorkspace = $t6SavedWorkspace
            $script:ActiveState = $t6SavedState
            $script:ActiveSessionTodos = @($t6SavedTodos)
            $script:CurrentTurnWrites = @($t6SavedWrites)
            $script:OutputMode = $t6SavedMode
        }
    }

    # Task 6 (Stage B): safe SSRF-checked redirect handling for fetch_url (max 3 hops, relative Location, no https->http downgrade, SSRF blocking).
    & {
        Assert-True ((Resolve-SafeWebRedirectUrl -BaseUrl 'http://example.com/docs' -Location 'https://example.com/docs/' -StatusCode 301) -ceq 'https://example.com/docs/') 'Resolve-SafeWebRedirectUrl failed for http->https upgrade.'
        Assert-True ((Resolve-SafeWebRedirectUrl -BaseUrl 'https://example.com:8443/docs/v1/page.html?x=1' -Location '/v2/index.html' -StatusCode 302) -ceq 'https://example.com:8443/v2/index.html') 'Resolve-SafeWebRedirectUrl failed for root-relative Location.'
        Assert-True ((Resolve-SafeWebRedirectUrl -BaseUrl 'https://example.com/docs/v1/page.html' -Location '../v2/guide.html?q=1' -StatusCode 307) -ceq 'https://example.com/docs/v2/guide.html?q=1') 'Resolve-SafeWebRedirectUrl failed for parent-relative Location.'
        Assert-True ((Resolve-SafeWebRedirectUrl -BaseUrl 'https://example.com/docs/v1/page.html' -Location 'sibling.html' -StatusCode 308) -ceq 'https://example.com/docs/v1/sibling.html') 'Resolve-SafeWebRedirectUrl failed for sibling-relative Location.'
        Assert-True ((Resolve-SafeWebRedirectUrl -BaseUrl 'https://example.com/docs/page' -Location '?tab=api' -StatusCode 302) -ceq 'https://example.com/docs/page?tab=api') 'Resolve-SafeWebRedirectUrl failed for query-relative Location.'
        Assert-True ((Resolve-SafeWebRedirectUrl -BaseUrl 'https://example.com/docs' -Location '//cdn.example.com/latest' -StatusCode 302) -ceq 'https://cdn.example.com/latest') 'Resolve-SafeWebRedirectUrl failed for scheme-relative Location.'

        $unsafeRedirectCases = @(
            @{ base = 'https://example.com/secure'; loc = 'http://example.com/insecure'; desc = 'https->http downgrade' },
            @{ base = 'https://example.com/a'; loc = 'https://127.0.0.1/admin'; desc = 'loopback IPv4' },
            @{ base = 'https://example.com/a'; loc = 'https://169.254.169.254/latest/meta-data/'; desc = 'cloud metadata IP' },
            @{ base = 'https://example.com/a'; loc = '//127.0.0.1/secret'; desc = 'scheme-relative loopback' },
            @{ base = 'https://example.com/a'; loc = '//[::1]/secret'; desc = 'scheme-relative IPv6 loopback' },
            @{ base = 'https://example.com/a'; loc = '/\127.0.0.1'; desc = 'backslash authority confusion' },
            @{ base = 'https://example.com/a'; loc = '///127.0.0.1/secret'; desc = 'triple-slash malformed Location' },
            @{ base = 'https://example.com/a'; loc = 'https://user:pass@example.com/x'; desc = 'embedded credentials' },
            @{ base = 'https://example.com/a'; loc = 'file:///etc/passwd'; desc = 'non-http scheme' },
            @{ base = 'https://example.com/a'; loc = ''; desc = 'missing Location' }
        )
        foreach ($rc in $unsafeRedirectCases) {
            $rBlocked = $false
            try { $null = Resolve-SafeWebRedirectUrl -BaseUrl $rc.base -Location $rc.loc -StatusCode 302 }
            catch { $rBlocked = $true }
            Assert-True $rBlocked "Resolve-SafeWebRedirectUrl failed to block $($rc.desc) ($($rc.loc))."
        }

        $riResp = Get-WebRedirectInfo -Response @{ StatusCode = 301; Headers = @{ Location = '/moved' } }
        Assert-True ($null -ne $riResp -and $riResp.status_code -eq 301 -and $riResp.location -ceq '/moved') 'Get-WebRedirectInfo failed for response hashtable.'
        $riErr = Get-WebRedirectInfo -ErrorRecord @{ Exception = @{ Response = @{ StatusCode = 307; Headers = @{ 'location' = @('https://example.org/next') } } } }
        Assert-True ($null -ne $riErr -and $riErr.status_code -eq 307 -and $riErr.location -ceq 'https://example.org/next') 'Get-WebRedirectInfo failed for error record.'
        $whcRedir = New-Object System.Net.WebHeaderCollection
        $whcRedir.Add('Location', '/whc-moved?a=1')
        $riWhc = Get-WebRedirectInfo -Response @{ StatusCode = 302; Headers = $whcRedir }
        Assert-True ($null -ne $riWhc -and $riWhc.status_code -eq 302 -and $riWhc.location -ceq '/whc-moved?a=1') "Get-WebRedirectInfo failed for real System.Net.WebHeaderCollection (got '$($riWhc.location)')."
        if ($PSVersionTable.PSVersion.Major -ge 6) {
            $httpRedirMsg = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::MovedPermanently)
            $httpRedirMsg.Headers.Location = [uri]::new('/ps7-moved', [System.UriKind]::Relative)
            $riPs7 = Get-WebRedirectInfo -ErrorRecord @{ Exception = @{ Response = $httpRedirMsg } }
            Assert-True ($null -ne $riPs7 -and $riPs7.status_code -eq 301 -and $riPs7.location -ceq '/ps7-moved') "Get-WebRedirectInfo failed for real HttpResponseMessage (got '$($riPs7.location)')."
        }
        $insecErrStr = Format-WebRequestError -ErrorRecord @{ FullyQualifiedErrorId = 'InsecureRedirection,Microsoft.PowerShell.Commands.InvokeWebRequestCommand'; Exception = @{ Message = 'Cannot perform insecure redirection.' } }
        Assert-True ($insecErrStr -like '*Blocked insecure redirect downgrade*') "Format-WebRequestError did not normalize InsecureRedirection: $insecErrStr"
        Assert-True ($null -eq (Get-WebRedirectInfo -Response @{ StatusCode = 200; Headers = @{ Location = '/ignored' } })) 'Get-WebRedirectInfo treated 200 as redirect.'
        Assert-True ($null -eq (Get-WebRedirectInfo -Response @{ StatusCode = 304; Headers = @{} })) 'Get-WebRedirectInfo treated 304 as redirect.'

        $savedPermR = $script:AgentPermission
        $savedAutoWebR = $script:AutoApproveWeb
        $savedModeR = $script:OutputMode
        $savedHostCmdR = $script:WebDownloadUseHostCommand
        $script:AgentPermission = 'Auto'
        $script:AutoApproveWeb = $true
        $script:OutputMode = 'json'
        $script:WebDownloadUseHostCommand = $true
        $script:redirVisited = @()
        $script:redirSeenMax = @()
        $script:redirMode = ''
        try {
            & {
                function Invoke-WebRequest {
                    param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, [switch]$PassThru, $OutFile, $MaximumRedirection)
                    $script:redirVisited += [string]$Uri
                    $script:redirSeenMax += $MaximumRedirection
                    if ($script:redirMode -eq 'chain3') {
                        if ($Uri -eq 'http://example.com/start') {
                            return @{ StatusCode = 301; Headers = @{ Location = 'https://example.com/docs/v1/index.html' } }
                        }
                        if ($Uri -eq 'https://example.com/docs/v1/index.html') {
                            return @{ StatusCode = 302; Headers = @{ Location = '../v2/guide.html?lang=ps' } }
                        }
                        if ($Uri -eq 'https://example.com/docs/v2/guide.html?lang=ps') {
                            return @{ StatusCode = 308; Headers = @{ Location = '/final/doc.html' } }
                        }
                        if ($Uri -eq 'https://example.com/final/doc.html') {
                            Set-Content -LiteralPath $OutFile -Value '<html><body><h1>Final Doc</h1><p>Arrived safely.</p></body></html>' -Encoding UTF8 -NoNewline
                            return @{ StatusCode = 200; Headers = @{} }
                        }
                    }
                    elseif ($script:redirMode -eq 'chain4') {
                        if ($Uri -eq 'https://example.com/h0') { return @{ StatusCode = 302; Headers = @{ Location = '/h1' } } }
                        if ($Uri -eq 'https://example.com/h1') { return @{ StatusCode = 302; Headers = @{ Location = '/h2' } } }
                        if ($Uri -eq 'https://example.com/h2') { return @{ StatusCode = 302; Headers = @{ Location = '/h3' } } }
                        if ($Uri -eq 'https://example.com/h3') { return @{ StatusCode = 302; Headers = @{ Location = '/h4' } } }
                        Set-Content -LiteralPath $OutFile -Value 'should-not-reach' -Encoding UTF8 -NoNewline
                        return @{ StatusCode = 200; Headers = @{} }
                    }
                    elseif ($script:redirMode -eq 'ssrf_loopback') {
                        if ($Uri -eq 'https://example.com/public') { return @{ StatusCode = 302; Headers = @{ Location = 'https://127.0.0.1/secret' } } }
                        Set-Content -LiteralPath $OutFile -Value 'LEAKED' -Encoding UTF8 -NoNewline
                        return @{ StatusCode = 200; Headers = @{} }
                    }
                    elseif ($script:redirMode -eq 'ssrf_metadata') {
                        if ($Uri -eq 'https://example.com/public') { return @{ StatusCode = 307; Headers = @{ Location = 'https://169.254.169.254/latest/meta-data/' } } }
                        Set-Content -LiteralPath $OutFile -Value 'LEAKED' -Encoding UTF8 -NoNewline
                        return @{ StatusCode = 200; Headers = @{} }
                    }
                    elseif ($script:redirMode -eq 'downgrade') {
                        if ($Uri -eq 'https://example.com/secure') { return @{ StatusCode = 301; Headers = @{ Location = 'http://example.com/plain' } } }
                        Set-Content -LiteralPath $OutFile -Value 'DOWNGRADED' -Encoding UTF8 -NoNewline
                        return @{ StatusCode = 200; Headers = @{} }
                    }
                    elseif ($script:redirMode -eq 'missing_loc') {
                        return @{ StatusCode = 302; Headers = @{} }
                    }
                    elseif ($script:redirMode -eq 'case_path') {
                        if ($Uri -ceq 'https://example.com/Docs') {
                            return @{ StatusCode = 301; Headers = @{ Location = 'https://example.com/docs' } }
                        }
                        if ($Uri -ceq 'https://example.com/docs') {
                            Set-Content -LiteralPath $OutFile -Value 'Lowercase docs' -Encoding UTF8 -NoNewline
                            return @{ StatusCode = 200; Headers = @{} }
                        }
                    }
                    elseif ($script:redirMode -eq 'web_search_302') {
                        return @{ StatusCode = 302; Headers = @{ Location = 'https://example.com/other-search' } }
                    }
                    elseif ($script:redirMode -eq 'throw_302') {
                        if ($Uri -eq 'https://example.com/throw-start') {
                            $rMsg = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::Found)
                            $rMsg.Headers.Location = [uri]::new('/throw-final', [System.UriKind]::Relative)
                            $hEx = [Microsoft.PowerShell.Commands.HttpResponseException]::new('302 Found', $rMsg)
                            throw $hEx
                        }
                        if ($Uri -eq 'https://example.com/throw-final') {
                            Set-Content -LiteralPath $OutFile -Value 'Thrown 302 resolved.' -Encoding UTF8 -NoNewline
                            return
                        }
                    }
                    throw "Unexpected URI in redirect mock: $Uri"
                }

                # 1. Valid 3-hop chain (http->https + relative + root-relative) succeeds and always passes MaximumRedirection=0.
                $script:redirMode = 'chain3'
                $script:redirVisited = @()
                $script:redirSeenMax = @()
                $r3 = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'r-3'; function = @{ name = 'fetch_url'; arguments = '{"url":"http://example.com/start"}' } } | ConvertFrom-Json
                Assert-True ($r3.url -ceq 'http://example.com/start' -and $r3.final_url -ceq 'https://example.com/final/doc.html' -and $r3.content.Contains('Arrived safely.')) "3-hop redirect failed: $($r3 | ConvertTo-Json -Compress)"
                Assert-True ($script:redirVisited.Count -eq 4 -and (@($script:redirSeenMax | Where-Object { $_ -ne 0 }).Count -eq 0)) "3-hop redirect did not keep MaximumRedirection=0 on every hop."

                # 2. 4-hop chain exceeds max 3 hops and fails closed without reaching hop 4.
                $script:redirMode = 'chain4'
                $script:redirVisited = @()
                $r4 = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'r-4'; function = @{ name = 'fetch_url'; arguments = '{"url":"https://example.com/h0"}' } } | ConvertFrom-Json
                Assert-True ($r4.error -like '*maximum redirect*' -and ($script:redirVisited -notcontains 'https://example.com/h4')) "4-hop redirect was not stopped at 3 hops: $($r4.error)"

                # 3. SSRF redirect to 127.0.0.1 is blocked before connecting to target.
                $script:redirMode = 'ssrf_loopback'
                $script:redirVisited = @()
                $rLoop = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'r-loop'; function = @{ name = 'fetch_url'; arguments = '{"url":"https://example.com/public"}' } } | ConvertFrom-Json
                Assert-True ($rLoop.error -like '*Blocked*' -and $script:redirVisited.Count -eq 1) "SSRF loopback redirect was not blocked before connecting: $($rLoop.error)"

                # 4. SSRF redirect to 169.254.169.254 metadata is blocked before connecting.
                $script:redirMode = 'ssrf_metadata'
                $script:redirVisited = @()
                $rMeta = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'r-meta'; function = @{ name = 'fetch_url'; arguments = '{"url":"https://example.com/public"}' } } | ConvertFrom-Json
                Assert-True ($rMeta.error -like '*Blocked*' -and $script:redirVisited.Count -eq 1) "SSRF metadata redirect was not blocked before connecting: $($rMeta.error)"

                # 5. https->http downgrade is blocked before connecting.
                $script:redirMode = 'downgrade'
                $script:redirVisited = @()
                $rDown = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'r-down'; function = @{ name = 'fetch_url'; arguments = '{"url":"https://example.com/secure"}' } } | ConvertFrom-Json
                Assert-True ($rDown.error -like '*downgrade*' -and $script:redirVisited.Count -eq 1) "https->http redirect downgrade was not blocked: $($rDown.error)"

                # 6. Missing Location header fails cleanly.
                $script:redirMode = 'missing_loc'
                $script:redirVisited = @()
                $rNoLoc = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'r-noloc'; function = @{ name = 'fetch_url'; arguments = '{"url":"https://example.com/noloc"}' } } | ConvertFrom-Json
                Assert-True ($rNoLoc.error -like '*Location*') "Missing Location header did not report clear error: $($rNoLoc.error)"

                # 6b. Throwing 302 (real PS 7 HttpResponseException / PS 5.1 WebException style) resolves relative Location cleanly.
                if ($PSVersionTable.PSVersion.Major -ge 6) {
                    $script:redirMode = 'throw_302'
                    $script:redirVisited = @()
                    $rThrow302 = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'r-t302'; function = @{ name = 'fetch_url'; arguments = '{"url":"https://example.com/throw-start"}' } } | ConvertFrom-Json
                    Assert-True ($rThrow302.final_url -ceq 'https://example.com/throw-final' -and $rThrow302.content -ceq 'Thrown 302 resolved.') "Throwing 302 redirect did not resolve cleanly: $($rThrow302 | ConvertTo-Json -Compress)"
                }

                # 6c. Case-only path redirect (/Docs -> /docs) records final_url case-sensitively.
                $script:redirMode = 'case_path'
                $script:redirVisited = @()
                $rCase = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'r-case'; function = @{ name = 'fetch_url'; arguments = '{"url":"https://example.com/Docs"}' } } | ConvertFrom-Json
                Assert-True ($rCase.final_url -ceq 'https://example.com/docs' -and $rCase.content -ceq 'Lowercase docs') "Case-only path redirect did not set final_url: $($rCase | ConvertTo-Json -Compress)"

                # 6d. web_search keeps redirects disabled (MaxRedirects=0) and fails closed on 302.
                $script:redirMode = 'web_search_302'
                $script:redirVisited = @()
                $rSearch302 = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'r-ws302'; function = @{ name = 'web_search'; arguments = '{"query":"test redirect block"}' } } | ConvertFrom-Json
                Assert-True ($rSearch302.error -like '*redirects are disabled*' -and $script:redirVisited.Count -eq 1) "web_search did not block 302 redirect: $($rSearch302.error)"
            }

            # 7. Worker mode passes SHELLOSSUS_WEB_MAX_REDIRECTS=3, reads SHELLOSSUS_WEB_META final_url, and cleans up temp file.
            $script:WebDownloadUseHostCommand = $false
            $script:seenWebMaxRedirEnv = ''
            $script:seenWebMetaPath = ''
            & {
                function Start-Process {
                    param($FilePath, $ArgumentList, $RedirectStandardOutput, $RedirectStandardError, [switch]$NoNewWindow, [switch]$PassThru, $ErrorAction)
                    $script:seenWebMaxRedirEnv = [string]$env:SHELLOSSUS_WEB_MAX_REDIRECTS
                    $script:seenWebMetaPath = [string]$env:SHELLOSSUS_WEB_META
                    Set-AgentUtf8Content -LiteralPath $env:SHELLOSSUS_WEB_DOWNLOAD_FILE -Value 'Worker redirected body'
                    if ($env:SHELLOSSUS_WEB_META) {
                        Set-AgentUtf8Content -LiteralPath $env:SHELLOSSUS_WEB_META -Value '{"final_url":"https://example.com/final-worker"}'
                    }
                    return @{ HasExited = $true; Id = 0; ExitCode = 0 }
                }
                $rWorker = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'r-worker'; function = @{ name = 'fetch_url'; arguments = '{"url":"https://example.com/start-worker"}' } } | ConvertFrom-Json
                Assert-True ($script:seenWebMaxRedirEnv -ceq '3') "Worker mode did not pass SHELLOSSUS_WEB_MAX_REDIRECTS=3 (got '$($script:seenWebMaxRedirEnv)')."
                Assert-True ($rWorker.final_url -ceq 'https://example.com/final-worker' -and $rWorker.content -ceq 'Worker redirected body') "Worker mode did not propagate final_url from SHELLOSSUS_WEB_META."
                Assert-True ($script:seenWebMetaPath -and (-not (Test-Path -LiteralPath $script:seenWebMetaPath))) 'Worker mode leaked SHELLOSSUS_WEB_META temp file.'
            }
        }
        finally {
            $script:AgentPermission = $savedPermR
            $script:AutoApproveWeb = $savedAutoWebR
            $script:OutputMode = $savedModeR
            $script:WebDownloadUseHostCommand = $savedHostCmdR
            Remove-Variable -Name redirVisited, redirSeenMax, redirMode, seenWebMaxRedirEnv, seenWebMetaPath -Scope Script -ErrorAction SilentlyContinue
        }
    }

    # Task 10 (Stage C): delete_file and move_file tools with security guards and conflict-aware /undo.
    & {
        $savedPerm10 = $script:AgentPermission
        $savedMode10 = $script:OutputMode
        $savedAppr10 = $script:approval
        $savedWrites10 = @($script:CurrentTurnWrites)
        try {
            # 1. Canonical aliases, normalizers, and schema registration.
            Assert-True ((Resolve-ToolCanonicalName -Name 'rm') -ceq 'delete_file') 'rm alias did not resolve to delete_file.'
            Assert-True ((Resolve-ToolCanonicalName -Name 'delete') -ceq 'delete_file') 'delete alias did not resolve to delete_file.'
            Assert-True ((Resolve-ToolCanonicalName -Name 'mv') -ceq 'move_file') 'mv alias did not resolve to move_file.'
            Assert-True ((Resolve-ToolCanonicalName -Name 'rename') -ceq 'move_file') 'rename alias did not resolve to move_file.'
            $normDel = Format-AgentToolArguments -Name 'delete_file' -Arguments (@{ file_path = 'a.txt' })
            Assert-True ($normDel.path -ceq 'a.txt') 'delete_file normalizer did not map file_path to path.'
            $normMov = Format-AgentToolArguments -Name 'move_file' -Arguments (@{ from = 'a.txt'; to = 'b.txt'; overwrite = $true })
            Assert-True ($normMov.source -ceq 'a.txt' -and $normMov.destination -ceq 'b.txt' -and $normMov.overwrite -eq $true) 'move_file normalizer did not map from/to to source/destination.'

            # 2. ReadOnly hides and blocks delete_file and move_file (and ReadOnly subagent excludes them).
            $script:AgentPermission = 'ReadOnly'
            $script:OutputMode = 'json'
            $roCap10 = Get-AgentCapabilities -Root $workspacePath
            Assert-True (($roCap10.tool_names -notcontains 'delete_file') -and ($roCap10.tool_names -notcontains 'move_file')) 'ReadOnly capabilities exposed delete_file or move_file.'
            $roDelRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't10-ro-d'; function = @{ name = 'delete_file'; arguments = '{"path":"hello.txt"}' } } | ConvertFrom-Json
            Assert-True ($roDelRes.error -like '*ReadOnly*') "ReadOnly did not block delete_file: $($roDelRes.error)"
            $roMovRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't10-ro-m'; function = @{ name = 'move_file'; arguments = '{"source":"hello.txt","destination":"hello2.txt"}' } } | ConvertFrom-Json
            Assert-True ($roMovRes.error -like '*ReadOnly*') "ReadOnly did not block move_file: $($roMovRes.error)"

            # 3. Ask mode: JSON cancels without touching disk; interactive 'n' cancels; 'y' executes.
            $script:AgentPermission = 'Ask'
            $t10AskFile = Join-Path $workspacePath 't10-ask.txt'
            Set-Content -LiteralPath $t10AskFile -Value 'ask-content' -Encoding UTF8 -NoNewline
            $askJsonDel = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't10-aj'; function = @{ name = 'delete_file'; arguments = '{"path":"t10-ask.txt"}' } } | ConvertFrom-Json
            Assert-True ($askJsonDel.status -ceq 'cancelled' -and (Test-Path -LiteralPath $t10AskFile)) 'Ask+JSON delete_file did not cancel cleanly.'

            $script:OutputMode = 'text'
            $script:approval = 'n'
            $askNoDel = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't10-an'; function = @{ name = 'delete_file'; arguments = '{"path":"t10-ask.txt"}' } } | ConvertFrom-Json
            Assert-True ($askNoDel.status -ceq 'cancelled' -and (Test-Path -LiteralPath $t10AskFile)) 'Ask+no delete_file did not cancel cleanly.'

            $script:approval = 'y'
            $script:CurrentTurnWrites = @()
            $askYesDel = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't10-ay'; function = @{ name = 'delete_file'; arguments = '{"path":"t10-ask.txt"}' } } | ConvertFrom-Json
            Assert-True ($askYesDel.status -ceq 'deleted' -and (-not (Test-Path -LiteralPath $t10AskFile)) -and (Test-Path -LiteralPath $askYesDel.backup)) "Ask+yes delete_file failed: $($askYesDel | ConvertTo-Json -Compress)"
            $undoState10 = @{ messages = @(@{ role = 'user'; content = 'del' }) }
            Invoke-AgentUndo -State $undoState10 -UndoEntry @{ messages = @(); writes = @($script:CurrentTurnWrites) }
            Assert-True ((Test-Path -LiteralPath $t10AskFile) -and (Get-Content -LiteralPath $t10AskFile -Raw -Encoding UTF8) -ceq 'ask-content') 'Invoke-AgentUndo did not restore deleted file.'

            # 4. AutoEdit: delete_file conflict detection on /undo + multi-step write->edit->delete /undo.
            $script:AgentPermission = 'AutoEdit'
            $script:OutputMode = 'json'
            $script:CurrentTurnWrites = @()
            $delConfRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't10-dc'; function = @{ name = 'delete_file'; arguments = '{"path":"t10-ask.txt"}' } } | ConvertFrom-Json
            Assert-True ($delConfRes.status -ceq 'deleted' -and (-not (Test-Path -LiteralPath $t10AskFile))) 'AutoEdit delete_file failed.'
            Set-Content -LiteralPath $t10AskFile -Value 'manual-recreated' -Encoding UTF8 -NoNewline
            $delConflictThrew = $false
            $delUndoEntry = @{ messages = @(); writes = @($script:CurrentTurnWrites) }
            try { Invoke-AgentUndo -State @{ messages = @() } -UndoEntry $delUndoEntry }
            catch { if ($_.Exception.Message -like '*changed after*') { $delConflictThrew = $true } }
            Assert-True ($delConflictThrew -and (Get-Content -LiteralPath $t10AskFile -Raw -Encoding UTF8) -ceq 'manual-recreated') 'delete_file /undo overwrote manually recreated file.'
            $delUndoEntry.preserve_backups = $false
            foreach ($dw in @($delUndoEntry.writes)) { if ($dw) { $dw.preserve_backup = $false } }
            Clear-AgentUndoBackups -Writes $delUndoEntry.writes

            # Chain: write_file -> edit_file -> delete_file in one turn, then /undo removes file cleanly.
            $script:CurrentTurnWrites = @()
            $null = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't10-c1'; function = @{ name = 'write_file'; arguments = '{"path":"t10-chain.txt","content":"v1"}' } } | ConvertFrom-Json
            $null = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't10-c2'; function = @{ name = 'edit_file'; arguments = '{"path":"t10-chain.txt","old_text":"v1","new_text":"v2"}' } } | ConvertFrom-Json
            $c3 = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't10-c3'; function = @{ name = 'delete_file'; arguments = '{"path":"t10-chain.txt"}' } } | ConvertFrom-Json
            Assert-True ($c3.status -ceq 'deleted') 'Chained delete_file failed.'
            Invoke-AgentUndo -State @{ messages = @() } -UndoEntry @{ messages = @(); writes = @($script:CurrentTurnWrites) }
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $workspacePath 't10-chain.txt'))) 'Undo of write->edit->delete chain left file behind.'

            # 5. Security guards: reject directory, outside workspace, and .env secret file.
            $t10Dir = Join-Path $workspacePath 't10-dir'
            New-Item -ItemType Directory -Path $t10Dir -Force | Out-Null
            $t10Env = Join-Path $workspacePath '.env'
            Set-Content -LiteralPath $t10Env -Value 'SECRET=1' -Encoding UTF8 -NoNewline
            $delDirErr = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't10-sd'; function = @{ name = 'delete_file'; arguments = '{"path":"t10-dir"}' } } | ConvertFrom-Json
            Assert-True ($delDirErr.error -like '*directory*' -or $delDirErr.error -like '*directories*') "delete_file did not reject directory: $($delDirErr.error)"
            $delOutErr = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't10-so'; function = @{ name = 'delete_file'; arguments = '{"path":"../outside.txt"}' } } | ConvertFrom-Json
            Assert-True ([bool]$delOutErr.error) 'delete_file did not reject outside workspace path.'
            $delEnvErr = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't10-se'; function = @{ name = 'delete_file'; arguments = '{"path":".env"}' } } | ConvertFrom-Json
            Assert-True ($delEnvErr.error -like '*credential*' -and (Test-Path -LiteralPath $t10Env)) "delete_file did not reject .env: $($delEnvErr.error)"

            # 6. move_file into new nested directory + /undo cleans up destination and created dirs and restores source.
            $t10Src = Join-Path $workspacePath 't10-move-src.txt'
            Set-Content -LiteralPath $t10Src -Value 'move-payload-1' -Encoding UTF8 -NoNewline
            $script:CurrentTurnWrites = @()
            $movRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't10-m1'; function = @{ name = 'move_file'; arguments = '{"source":"t10-move-src.txt","destination":"t10-nested/sub/moved.txt"}' } } | ConvertFrom-Json
            $t10Dst = Join-Path $workspacePath 't10-nested/sub/moved.txt'
            Assert-True ($movRes.status -ceq 'moved' -and (-not (Test-Path -LiteralPath $t10Src)) -and (Test-Path -LiteralPath $t10Dst) -and (Get-Content -LiteralPath $t10Dst -Raw -Encoding UTF8) -ceq 'move-payload-1') "move_file into nested dir failed: $($movRes | ConvertTo-Json -Compress)"
            Invoke-AgentUndo -State @{ messages = @() } -UndoEntry @{ messages = @(); writes = @($script:CurrentTurnWrites) }
            Assert-True ((Test-Path -LiteralPath $t10Src) -and (Get-Content -LiteralPath $t10Src -Raw -Encoding UTF8) -ceq 'move-payload-1' -and (-not (Test-Path -LiteralPath (Join-Path $workspacePath 't10-nested')))) 'Invoke-AgentUndo on move_file did not restore source and remove created nested dirs.'

            # 7. move_file refuses overwrite by default, succeeds with overwrite=true, and /undo restores BOTH files.
            $t10ExistingDst = Join-Path $workspacePath 't10-existing-dst.txt'
            Set-Content -LiteralPath $t10ExistingDst -Value 'original-dst-body' -Encoding UTF8 -NoNewline
            $movNoOv = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't10-m2'; function = @{ name = 'move_file'; arguments = '{"source":"t10-move-src.txt","destination":"t10-existing-dst.txt"}' } } | ConvertFrom-Json
            Assert-True ($movNoOv.error -like '*already exists*' -and (Test-Path -LiteralPath $t10Src) -and (Get-Content -LiteralPath $t10ExistingDst -Raw -Encoding UTF8) -ceq 'original-dst-body') "move_file overwrote without overwrite=true: $($movNoOv.error)"

            $script:CurrentTurnWrites = @()
            $movOv = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't10-m3'; function = @{ name = 'move_file'; arguments = '{"source":"t10-move-src.txt","destination":"t10-existing-dst.txt","overwrite":true}' } } | ConvertFrom-Json
            Assert-True ($movOv.status -ceq 'moved' -and (-not (Test-Path -LiteralPath $t10Src)) -and (Get-Content -LiteralPath $t10ExistingDst -Raw -Encoding UTF8) -ceq 'move-payload-1') "move_file overwrite=true failed: $($movOv | ConvertTo-Json -Compress)"
            Invoke-AgentUndo -State @{ messages = @() } -UndoEntry @{ messages = @(); writes = @($script:CurrentTurnWrites) }
            Assert-True ((Test-Path -LiteralPath $t10Src) -and (Get-Content -LiteralPath $t10Src -Raw -Encoding UTF8) -ceq 'move-payload-1' -and (Get-Content -LiteralPath $t10ExistingDst -Raw -Encoding UTF8) -ceq 'original-dst-body') 'Invoke-AgentUndo on move_file overwrite=true did not restore both source and destination.'

            # 8. move_file conflict detection on /undo if destination was edited externally.
            $script:CurrentTurnWrites = @()
            $movConf = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't10-m4'; function = @{ name = 'move_file'; arguments = '{"source":"t10-move-src.txt","destination":"t10-conf-dst.txt"}' } } | ConvertFrom-Json
            Assert-True ($movConf.status -ceq 'moved') 'move_file for conflict test failed.'
            $t10ConfDst = Join-Path $workspacePath 't10-conf-dst.txt'
            Set-Content -LiteralPath $t10ConfDst -Value 'manual-edit-after-move' -Encoding UTF8 -NoNewline
            $movUndoEntry = @{ messages = @(); writes = @($script:CurrentTurnWrites) }
            $movConfThrew = $false
            try { Invoke-AgentUndo -State @{ messages = @() } -UndoEntry $movUndoEntry }
            catch { if ($_.Exception.Message -like '*changed after*') { $movConfThrew = $true } }
            Assert-True ($movConfThrew -and (-not (Test-Path -LiteralPath $t10Src)) -and (Get-Content -LiteralPath $t10ConfDst -Raw -Encoding UTF8) -ceq 'manual-edit-after-move') 'move_file /undo did not abort cleanly on manual destination edit.'
            $movUndoEntry.preserve_backups = $false
            foreach ($mw in @($movUndoEntry.writes)) { if ($mw) { $mw.preserve_backup = $false } }
            Clear-AgentUndoBackups -Writes $movUndoEntry.writes

            # 9. move_file security guards: rejects .env destination, outside workspace, directory source.
            $movEnvErr = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't10-me'; function = @{ name = 'move_file'; arguments = '{"source":"t10-conf-dst.txt","destination":".env","overwrite":true}' } } | ConvertFrom-Json
            Assert-True ($movEnvErr.error -like '*credential*') "move_file did not block .env destination: $($movEnvErr.error)"
            $movOutErr = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't10-mo'; function = @{ name = 'move_file'; arguments = '{"source":"t10-conf-dst.txt","destination":"../escape-move.txt"}' } } | ConvertFrom-Json
            Assert-True ($movOutErr.error -like '*outside*') "move_file did not block outside workspace destination: $($movOutErr.error)"
            $movDirErr = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't10-md'; function = @{ name = 'move_file'; arguments = '{"source":"t10-dir","destination":"t10-dir2"}' } } | ConvertFrom-Json
            Assert-True ($movDirErr.error -like '*directories*' -or $movDirErr.error -like '*directory*') "move_file did not block directory source: $($movDirErr.error)"

            # 10. Regression (C2): case-only rename on case-insensitive FS (macOS/Windows) fails safely without deleting source.
            $t10CaseSrc = Join-Path $workspacePath 'T10CaseFile.txt'
            Set-Content -LiteralPath $t10CaseSrc -Value 'keep-case-data' -Encoding UTF8 -NoNewline
            $t10CaseProbe = Get-Item -LiteralPath (Join-Path $workspacePath 't10casefile.txt') -Force -ErrorAction SilentlyContinue
            if ($null -ne $t10CaseProbe) {
                $movCaseErr = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't10-case'; function = @{ name = 'move_file'; arguments = '{"source":"T10CaseFile.txt","destination":"t10casefile.txt","overwrite":true}' } } | ConvertFrom-Json
                Assert-True ($movCaseErr.error -like '*two-step*' -and (Test-Path -LiteralPath $t10CaseSrc) -and (Get-Content -LiteralPath $t10CaseSrc -Raw -Encoding UTF8) -ceq 'keep-case-data') "Case-only move_file did not protect source on case-insensitive FS: $($movCaseErr | ConvertTo-Json -Compress)"
            }
            Remove-Item -LiteralPath $t10CaseSrc -Force -ErrorAction SilentlyContinue

            # 11. Regression (I8): mixing memory tool and delete_file on MEMORY.md in same turn undoes cleanly.
            $t10MemPath = Join-Path $workspacePath '.shellossus/MEMORY.md'
            $hadMemBefore = Test-Path -LiteralPath $t10MemPath
            if ($hadMemBefore) { Remove-Item -LiteralPath $t10MemPath -Force }
            $script:CurrentTurnWrites = @()
            $memSet10 = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't10-mem1'; function = @{ name = 'memory'; arguments = '{"action":"set","scope":"workspace","content":"Remember invariant 10"}' } } | ConvertFrom-Json
            Assert-True ($memSet10.status -ceq 'written' -and (Test-Path -LiteralPath $t10MemPath)) 'memory set before delete_file failed.'
            $memDel10 = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't10-mem2'; function = @{ name = 'delete_file'; arguments = '{"path":".shellossus/MEMORY.md"}' } } | ConvertFrom-Json
            Assert-True ($memDel10.status -ceq 'deleted' -and (-not (Test-Path -LiteralPath $t10MemPath))) 'delete_file on MEMORY.md failed.'
            Invoke-AgentUndo -State @{ messages = @() } -UndoEntry @{ messages = @(); writes = @($script:CurrentTurnWrites) }
            Assert-True (-not (Test-Path -LiteralPath $t10MemPath)) 'Undo of memory set -> delete_file left MEMORY.md behind.'

            # 12. Regression (I9): Assert-AgentUndoPath rejects non-directory parent and dangling symlinks.
            $t10ParentFile = Join-Path $workspacePath 't10-not-a-dir'
            Set-Content -LiteralPath $t10ParentFile -Value 'file-blocker' -Encoding UTF8 -NoNewline
            $nonDirBlocked = $false
            try {
                Assert-AgentUndoPath -Write @{ root = $workspacePath; full_path = (Join-Path $t10ParentFile 'child.txt'); rel_path = 't10-not-a-dir/child.txt' }
            }
            catch {
                if ($_.Exception.Message -like '*not a directory*') { $nonDirBlocked = $true }
            }
            Assert-True $nonDirBlocked 'Assert-AgentUndoPath did not reject a file posing as a parent directory.'
            Remove-Item -LiteralPath $t10ParentFile -Force -ErrorAction SilentlyContinue

            $t10Dangling = Join-Path $workspacePath 't10-dangling-link'
            $createdDangling = $false
            try {
                $null = New-Item -ItemType SymbolicLink -Path $t10Dangling -Target (Join-Path $workspacePath 't10-missing-target') -ErrorAction Stop
                $createdDangling = $true
            }
            catch { $createdDangling = $false }
            if ($createdDangling) {
                try {
                    Assert-True (Test-PathHasReparsePoint -Path $t10Dangling -StopAt $workspacePath) 'Test-PathHasReparsePoint missed dangling symlink.'
                    $danglingBlocked = $false
                    try { $null = Resolve-AgentWriteTarget -Root $workspacePath -RelativePath 't10-dangling-link' }
                    catch { if ($_.Exception.Message -like '*Reparse*') { $danglingBlocked = $true } }
                    Assert-True $danglingBlocked 'Resolve-AgentWriteTarget did not reject dangling symlink target.'
                }
                finally {
                    (Get-Item -LiteralPath $t10Dangling -Force -ErrorAction SilentlyContinue).Delete()
                }
            }
        }
        finally {
            $script:AgentPermission = $savedPerm10
            $script:OutputMode = $savedMode10
            $script:approval = $savedAppr10
            $script:CurrentTurnWrites = @($savedWrites10)
            Remove-Item -LiteralPath (Join-Path $workspacePath '.env'), (Join-Path $workspacePath 't10-ask.txt'), (Join-Path $workspacePath 't10-move-src.txt'), (Join-Path $workspacePath 't10-existing-dst.txt'), (Join-Path $workspacePath 't10-conf-dst.txt'), (Join-Path $workspacePath 't10-dir') -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    # Regression (Task 11 / C5): run_command scrubs SHELLOSSUS_EXTRA_HEADERS alongside API keys from child processes.
    & {
        $savedPermSh11 = $script:AgentPermission
        $savedModeSh11 = $script:OutputMode
        $savedExtraEnv11 = $env:SHELLOSSUS_EXTRA_HEADERS
        try {
            $script:AgentPermission = 'Auto'
            $script:OutputMode = 'json'
            $env:SHELLOSSUS_EXTRA_HEADERS = '{"X-Proxy-Token":"scrub-me-secret-999"}'
            $scrubRes = Invoke-AgentTool -Root $workspacePath -Call @{
                id = 't11-scrub'
                function = @{ name = 'run_command'; arguments = '{"command":"Write-Output (''HDR=['' + $env:SHELLOSSUS_EXTRA_HEADERS + '']'')"}' }
            } | ConvertFrom-Json
            Assert-True ($scrubRes.status -ceq 'executed' -and ([string]$scrubRes.output).Contains('HDR=[]') -and (-not ([string]$scrubRes.output).Contains('scrub-me-secret-999'))) "run_command leaked SHELLOSSUS_EXTRA_HEADERS: $($scrubRes | ConvertTo-Json -Compress)"

            # Invoke-AgentWebDownload also scrubs SHELLOSSUS_EXTRA_HEADERS from host-command and worker-process environments.
            $webScrubOut = Join-Path $testRoot 'web-scrub.txt'
            $savedWebUseHost = $script:WebDownloadUseHostCommand
            $script:seenWebHostExtra = 'UNSET'
            $script:seenWebProcExtra = 'UNSET'
            try {
                $script:WebDownloadUseHostCommand = $true
                function Invoke-WebRequest {
                    param($Uri, $Method, $Headers, $TimeoutSec, $MaximumRedirection, [switch]$UseBasicParsing, $OutFile, $ErrorAction)
                    $script:seenWebHostExtra = $env:SHELLOSSUS_EXTRA_HEADERS
                    Set-Content -LiteralPath $OutFile -Value 'ok' -Encoding Ascii -NoNewline
                }
                Invoke-AgentWebDownload -Uri 'https://example.com/scrub' -OutFile $webScrubOut
                Assert-True ($null -eq $script:seenWebHostExtra) "Invoke-AgentWebDownload (host path) leaked SHELLOSSUS_EXTRA_HEADERS: $($script:seenWebHostExtra)"

                $script:WebDownloadUseHostCommand = $false
                function Start-Process {
                    param($FilePath, $ArgumentList, $RedirectStandardOutput, $RedirectStandardError, [switch]$NoNewWindow, [switch]$PassThru, $ErrorAction)
                    $script:seenWebProcExtra = $env:SHELLOSSUS_EXTRA_HEADERS
                    Set-Content -LiteralPath $env:SHELLOSSUS_WEB_DOWNLOAD_FILE -Value 'ok' -Encoding Ascii -NoNewline
                    return @{ Id = 0; ExitCode = 0; HasExited = $true }
                }
                Invoke-AgentWebDownload -Uri 'https://example.com/scrub' -OutFile $webScrubOut
                Assert-True ($null -eq $script:seenWebProcExtra) "Invoke-AgentWebDownload (worker path) leaked SHELLOSSUS_EXTRA_HEADERS: $($script:seenWebProcExtra)"
            }
            finally {
                $script:WebDownloadUseHostCommand = $savedWebUseHost
                Remove-Item -LiteralPath $webScrubOut -Force -ErrorAction SilentlyContinue
                Remove-Variable -Name seenWebHostExtra, seenWebProcExtra -Scope Script -ErrorAction SilentlyContinue
            }

            # Regression: fetch_url rejects binary responses containing NUL bytes (both default and raw=true).
            $savedWebHostBin = $script:WebDownloadUseHostCommand
            try {
                $script:WebDownloadUseHostCommand = $true
                function Invoke-WebRequest {
                    param($Uri, $Method, $Headers, $TimeoutSec, $MaximumRedirection, [switch]$UseBasicParsing, $OutFile, $ErrorAction)
                    $binPayload = "PDF-1.7" + [string][char]0 + "binary-body"
                    Set-Content -LiteralPath $OutFile -Value $binPayload -Encoding Ascii -NoNewline
                }
                $binFetchRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'web-bin-1'; function = @{ name = 'fetch_url'; arguments = '{"url":"https://example.com/file.pdf"}' } } | ConvertFrom-Json
                Assert-True ($binFetchRes.error -like '*Binary content is not supported*') "fetch_url did not reject binary response: $($binFetchRes | ConvertTo-Json -Compress)"
                $binFetchRawRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'web-bin-2'; function = @{ name = 'fetch_url'; arguments = '{"url":"https://example.com/file.pdf","raw":true}' } } | ConvertFrom-Json
                Assert-True ($binFetchRawRes.error -like '*Binary content is not supported*') "fetch_url raw=true did not reject binary response: $($binFetchRawRes | ConvertTo-Json -Compress)"
            }
            finally {
                $script:WebDownloadUseHostCommand = $savedWebHostBin
            }
        }
        finally {
            $script:AgentPermission = $savedPermSh11
            $script:OutputMode = $savedModeSh11
            if ($null -eq $savedExtraEnv11) { Remove-Item Env:SHELLOSSUS_EXTRA_HEADERS -ErrorAction SilentlyContinue }
            else { $env:SHELLOSSUS_EXTRA_HEADERS = $savedExtraEnv11 }
        }
    }

    # Regression: Invoke-AgentStagedWrite cleans up newly created directories if creation fails before commit.
    & {
        $savedPermStaged = $script:AgentPermission
        $savedModeStaged = $script:OutputMode
        $savedWritesStaged = @($script:CurrentTurnWrites)
        $keepDir = Join-Path $workspacePath 'staged-keep'
        $keepFile = Join-Path $keepDir 'existing.txt'
        try {
            $script:AgentPermission = 'Auto'
            $script:OutputMode = 'json'
            $script:CurrentTurnWrites = @()
            New-Item -ItemType Directory -Path $keepDir -Force | Out-Null
            Set-Content -LiteralPath $keepFile -Value 'keep-me' -Encoding Ascii -NoNewline

            & {
                function Move-Item {
                    param($LiteralPath, $Destination, [switch]$Force, $ErrorAction)
                    throw 'Simulated staged move failure'
                }
                $failMoveRes = Invoke-AgentTool -Root $workspacePath -Call @{
                    id = 'staged-clean-1'
                    function = @{ name = 'write_file'; arguments = '{"path":"staged-keep/new1/new2/out.txt","content":"hello"}' }
                } | ConvertFrom-Json
                Assert-True ($failMoveRes.error -like '*Simulated staged move failure*') "write_file did not surface simulated move failure: $($failMoveRes | ConvertTo-Json -Compress)"
            }
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $keepDir 'new1'))) 'Invoke-AgentStagedWrite left newly created directories behind after Move-Item failure.'
            Assert-True ((Test-Path -LiteralPath $keepDir) -and (Test-Path -LiteralPath $keepFile)) 'Invoke-AgentStagedWrite cleanup disturbed pre-existing parent directory or files.'
            Assert-True ($script:CurrentTurnWrites.Count -eq 0) 'Invoke-AgentStagedWrite recorded a phantom CurrentTurnWrites entry on failed Move-Item.'

            & {
                function New-Item {
                    param($ItemType, $Path, [switch]$Force, $ErrorAction)
                    if ($ItemType -eq 'Directory' -and ([string]$Path) -like '*fail-dir') {
                        throw 'Simulated directory creation failure'
                    }
                    return (Microsoft.PowerShell.Management\New-Item -ItemType $ItemType -Path $Path -Force:$Force -ErrorAction $ErrorAction)
                }
                $failDirRes = Invoke-AgentTool -Root $workspacePath -Call @{
                    id = 'staged-clean-2'
                    function = @{ name = 'write_file'; arguments = '{"path":"staged-partial/created-ok/fail-dir/out.txt","content":"hello"}' }
                } | ConvertFrom-Json
                Assert-True ($failDirRes.error -like '*Simulated directory creation failure*') "write_file did not surface simulated dir failure: $($failDirRes | ConvertTo-Json -Compress)"
            }
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $workspacePath 'staged-partial'))) 'Invoke-AgentStagedWrite left partially created ancestor directories behind after New-Item failure.'
            Assert-True ($script:CurrentTurnWrites.Count -eq 0) 'Invoke-AgentStagedWrite recorded CurrentTurnWrites entry on partial directory failure.'
        }
        finally {
            $script:AgentPermission = $savedPermStaged
            $script:OutputMode = $savedModeStaged
            $script:CurrentTurnWrites = @($savedWritesStaged)
            Remove-Item -LiteralPath $keepDir, (Join-Path $workspacePath 'staged-partial') -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    # Regression: run_command TUI footer formats elapsed seconds with dot decimal regardless of OS locale.
    & {
        $savedPermLoc = $script:AgentPermission
        $savedModeLoc = $script:OutputMode
        $savedCultureLoc = [System.Threading.Thread]::CurrentThread.CurrentCulture
        $script:locHostLines = @()
        try {
            $script:AgentPermission = 'Auto'
            $script:OutputMode = 'text'
            try { [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('ru-RU') } catch {}
            function Invoke-ShellCommand {
                param([string]$Root, [string]$Command, [int]$TimeoutSec)
                return @{
                    exit_code = 0
                    output = 'ok'
                    truncated = $false
                    full_output_path = $null
                    timed_out = $false
                    termination_errors = @()
                    wall_time_seconds = 0.3
                }
            }
            function Write-Host {
                param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $Separator, $ForegroundColor, $BackgroundColor)
                $script:locHostLines += (($Object | ForEach-Object { [string]$_ }) -join ' ')
            }
            $null = Invoke-AgentCommand -Root $workspacePath -Arguments ([pscustomobject]@{ command = 'Write-Output ok' })
            $joinedFooter = Strip-AnsiCodes -Text ($script:locHostLines -join "`n")
            Assert-True ($joinedFooter.Contains('0.3s') -and (-not $joinedFooter.Contains('0,3s'))) "Invoke-AgentCommand footer used locale comma decimal: $joinedFooter"
        }
        finally {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = $savedCultureLoc
            $script:AgentPermission = $savedPermLoc
            $script:OutputMode = $savedModeLoc
            Remove-Variable -Name locHostLines -Scope Script -ErrorAction SilentlyContinue
        }
    }
}
finally {
    Remove-TestEnvironment -Env $envData
}
