$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\TestHelpers.ps1"

$envData = New-TestEnvironment
$testRoot = $envData.TestRoot
$workspacePath = $envData.Workspace

try {
    . "$PSScriptRoot\..\helpers\ToolInput.ps1"
    $call = @{ function = @{} }
    $script:approval = 'WRITE'
    Set-Content -LiteralPath (Join-Path $workspacePath 'batch.txt') -Value @('1','two','3') -Encoding UTF8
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
}
finally {
    Remove-TestEnvironment -Env $envData
}
