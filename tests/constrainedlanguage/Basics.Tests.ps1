$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\TestHelpers.ps1"

$envData = New-TestEnvironment
$testRoot = $envData.TestRoot
$workspacePath = $envData.Workspace

try {
    . "$PSScriptRoot\..\helpers\ConstrainedFixtures.ps1"
    $call = @{ id = 'cl'; function = @{ name = 'read_file'; arguments = '{"path":"long.txt","start_line":301}' } }
    $result = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($result.start_line -eq 301 -and (-not $result.truncated)) 'ConstrainedLanguage file read failed.'

    $call = @{ id = 'cl-write'; function = @{ name = 'write_file'; arguments = '{"path":"constrained.txt","content":"ok"}' } }
    $result = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($result.status -eq 'written') 'ConstrainedLanguage creation failed.'

    $call = @{ id = 'cl-edit'; function = @{ name = 'edit_file'; arguments = '{"path":"crlf.txt","old_text":"row2\nline3","new_text":"row2\nrow3"}' } }
    $result = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($result.status -eq 'written') 'ConstrainedLanguage CRLF edit failed.'
    Remove-Item -LiteralPath $result.backup -Force

    $call = @{ id = 'cl-grep'; function = @{ name = 'grep_files'; arguments = '{"path":".","pattern":"row3"}' } }
    $result = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($result.matches.Count -eq 1) 'ConstrainedLanguage grep_files failed.'

    $script:approval = 'RUN'
    $call = @{ id = 'cl-cmd'; function = @{ name = 'run_command'; arguments = '{"command":"Write-Output \"cl-cmd-ok\""}' } }
    $result = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($result.status -eq 'executed' -and $result.output.Trim() -eq 'cl-cmd-ok') 'ConstrainedLanguage run_command failed.'
    $script:approval = 'WRITE'

    $errText = Format-AgentError -ErrorRecord @{ Exception = @{ Message = 'HTTP 400' }; ErrorDetails = @{ Message = '{"error":{"message":"Bad model"}}' } }
    Assert-True ($errText -eq 'HTTP 400 (Bad model)') 'ConstrainedLanguage error formatting failed.'

    $tableLines = @(Format-MarkdownTable -Lines @('| Col | Val |', '|---|---|', '| a | **bold** |') -Indent '')
    $plainTable = @($tableLines | ForEach-Object { $_ -replace '\x1b\[[0-9;]*m', '' })
    Assert-True ($plainTable[0] -eq '| Col | Val  |') 'Table header alignment failed.'
    Assert-True ($plainTable[1] -eq '|-----+------|') 'Table separator alignment failed.'
    Assert-True ($plainTable[2] -eq '| a   | bold |') 'Table cell markdown stripping or padding failed.'

    $inlineOut = Format-MarkdownInline -Text 'Hello **world** and `SELECT *`'
    Assert-True ($inlineOut.Contains('38;2;231;138;78') -and (-not $inlineOut.Contains('**')) -and (-not $inlineOut.Contains('`'))) 'Gruvbox Material inline markdown formatting failed.'

    $clSys = Build-SystemPrompt -Root $workspacePath -ConfigDir $globalCfgDir
    Assert-True ($clSys.Contains('sql-tuning') -and $clSys.Contains('corp-standard')) 'ConstrainedLanguage Build-SystemPrompt failed.'

    $call = @{ id = 'cl-skill'; function = @{ name = 'read_file'; arguments = (@{ path = $globalSkillPath } | ConvertTo-Json -Compress) } }
    $clSkillRes = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($clSkillRes.text -like '*Global rules body*') 'ConstrainedLanguage global skill read failed.'

    $call = @{ id = 'cl-bad-bool'; function = @{ name = 'write_file'; arguments = '{"path":"constrained.txt","content":"no","overwrite":"false"}' } }
    $clBadBool = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($clBadBool.error -like '*must be a boolean*') 'ConstrainedLanguage boolean validation failed.'

    $clFoundSess = Find-ProjectSession -SessionDir $sessionDirTest -Workspace $workspacePath
    Assert-True ($clFoundSess -eq (Get-Item -LiteralPath $sessionFile -Force).FullName) 'ConstrainedLanguage Find-ProjectSession failed.'

    $clMatch = Find-EditMatch -Content "one   `r`ntwo" -OldText "one`ntwo"
    Assert-True ($clMatch.index -eq 0 -and $clMatch.length -eq 11) 'ConstrainedLanguage Find-EditMatch failed.'

    $script:AgentPermission = 'AutoEdit'
    $call = @{ id = 'cl-batch'; function = @{ name = 'edit_file'; arguments = '{"path":"batch.txt","edits":[{"old_text":"two","new_text":"2"},{"old_text":"three","new_text":"3"}]}' } }
    $clBatch = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($clBatch.status -eq 'written' -and $clBatch.edits_applied -eq 2) 'ConstrainedLanguage batch edit_file failed.'
    Remove-Item -LiteralPath $clBatch.backup -Force

    $script:CurrentTurnWrites = @()
    $call = @{ id = 'cl-u1'; function = @{ name = 'write_file'; arguments = '{"path":"cl_new_dir/cl_sub/cl-undo-chain.txt","content":"a"}' } }
    $null = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    $call = @{ id = 'cl-u2'; function = @{ name = 'edit_file'; arguments = '{"path":"cl_new_dir/cl_sub/cl-undo-chain.txt","old_text":"a","new_text":"b"}' } }
    $null = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    $clUndoState = @{ messages = @(@{ role = 'user'; content = 'u' }) }
    Invoke-AgentUndo -State $clUndoState -UndoEntry @{ messages = @(); writes = @($script:CurrentTurnWrites) }
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $workspacePath 'cl_new_dir'))) 'ConstrainedLanguage multi-step Invoke-AgentUndo with nested directory cleanup failed.'

    $call = @{ id = 'cl-ll'; function = @{ name = 'read_file'; arguments = '{"path":"longline25k.txt","start_line":1,"start_char":20001}' } }
    $clLl = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($clLl.text.Length -eq 5000 -and (-not $clLl.truncated)) 'ConstrainedLanguage read_file start_char failed.'

    $clTpl = Expand-TemplateArgs -Content 'Hello $1 ${2:-world} ${@:2}' -ArgsString 'there a b'
    Assert-True ($clTpl -eq 'Hello there a a b') 'ConstrainedLanguage Expand-TemplateArgs failed.'

    $clTrunc = Invoke-TruncateHead -Content ("a`nb`nc") -MaxLines 2 -MaxBytes 100
    Assert-True ($clTrunc.truncated -and $clTrunc.content -eq "a`nb") 'ConstrainedLanguage Invoke-TruncateHead failed.'

    $clTreeNodes = @(Get-SessionTree -State $reloadedTreeState)
    Assert-True ($clTreeNodes.Count -eq 3) 'ConstrainedLanguage Get-SessionTree failed.'
    $clArrCopy = @(Copy-SessionHashtableArray -Items $reloadedTreeState.messages)
    Assert-True ($clArrCopy.Count -eq $reloadedTreeState.messages.Count -and $clArrCopy[0].content -eq 'sys') 'ConstrainedLanguage Copy-SessionHashtableArray failed.'

    Switch-SessionBranch -State $resumedCompState -TargetId $resumedCompState.leaf_id | Out-Null
    Assert-True ($resumedCompState.messages[1].content.StartsWith('[Compacted Conversation Summary]')) 'ConstrainedLanguage compaction branch switch failed.'

    & {
        $savedWindow = $script:ContextWindowTokens
        $savedThreshold = $script:CompactThresholdTokens
        $null = Set-AgentContextLimits -WindowSpec '4k' -CompactSpec '75%'
        $mock = @{ calls = 0; failAt = 2; prior = ''; transcript = '' }
        $glyph = ([string][char]0xd83d) + ([string][char]0xde00)
        $nonAscii = [string][char]0x044f
        $rule = 'Never run external programs.'
        $correction = 'Correction: use staging.json.'
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $mock.calls++
            $payload = $Body | ConvertFrom-Json
            $userBody = $payload.messages[1].content
            $promptBytes = Get-AgentUtf8TextSize ($payload.messages[0].content + $userBody)
            Assert-True ($promptBytes + 1000 + 128 -le 4000) 'A compaction request exceeded the 4k window budget.'
            Assert-True ($userBody -cnotmatch '\ufffd|(?<![\ud800-\udbff])[\udc00-\udfff]|[\ud800-\udbff](?![\udc00-\udfff])') 'A compaction batch split a surrogate pair.'
            Assert-True ($userBody -match '(?s)\A<previous-summary>\n(.*?)\n</previous-summary>\n\n<conversation>\n(.*?)\n</conversation>') 'Compaction request is missing its handoff or transcript.'
            $previous = $Matches[1]
            $transcript = $Matches[2]
            Assert-True ($previous -ceq $mock.prior) 'Compaction did not carry the previous batch summary forward.'
            $mock.transcript += $transcript
            $summary = if ($previous) { $previous } else { "## Constraints & Preferences`nUse draft.json." }
            if ($transcript.Contains($rule)) { $summary += "`n$rule" }
            if ($transcript.Contains($correction)) { $summary = $summary.Replace('Use draft.json.', 'Use staging.json.') }
            $mock.prior = $summary
            if ($mock.calls -eq $mock.failAt) { $summary = $nonAscii * 501 }
            $response = @{
                choices = @(@{ finish_reason = 'stop'; message = @{ content = $summary } })
                usage = @{ prompt_tokens = 11; completion_tokens = 7 }
            } | ConvertTo-Json -Depth 5 -Compress
            Set-Content -LiteralPath $OutFile -Value $response -Encoding UTF8 -NoNewline
        }

        try {
            $longUser = "[Compacted Conversation Summary]`nMessage start.`n" + ($glyph * 900) + "`n$rule`n" + ('x' * 900) + "`nMessage tail."
            $toolResult = '{"text":"tool result start ' + ('x' * 3000) + ' tool result tail"}'
            $compactState = @{ messages = @(
                @{ role = 'system'; content = 'sys' },
                @{ role = 'user'; content = $longUser },
                @{ role = 'assistant'; content = ''; tool_calls = @(@{ id = 'cl-read'; function = @{ name = 'read_file'; arguments = '{"path":"example.json"}' } }) },
                @{ role = 'tool'; tool_call_id = 'cl-read'; content = $toolResult },
                @{ role = 'user'; content = $correction },
                @{ role = 'assistant'; content = 'Correction acknowledged.' },
                @{ role = 'user'; content = 'Recent user message.' },
                @{ role = 'assistant'; content = 'Recent assistant message.' }
            ) }
            $compactArgs = @{ State = $compactState; Endpoint = 'https://example.invalid'; ModelId = 'test-model'; ApiKey = 'fake'; KeepRecent = 2; Focus = 'file paths' }
            $failed = $false
            try { $null = Invoke-AgentCompact @compactArgs }
            catch {
                if ($_.Exception.Message -notlike '*summary exceeded its size limit*') { throw }
                $failed = $true
            }
            Assert-True ($failed -and $mock.calls -eq 2 -and $compactState.messages.Count -eq 8 -and $compactState.messages[1].content -ceq $longUser) 'Oversized intermediate summary changed the active history.'
            Assert-True (-not $compactState.ContainsKey('tree_entries') -and -not $compactState.ContainsKey('leaf_id')) 'A failed compaction changed the session tree.'
            $mock.calls = 0
            $mock.failAt = 0
            $mock.prior = ''
            $mock.transcript = ''
            $didCompact = Invoke-AgentCompact @compactArgs
            $summary = $compactState.messages[1].content
            Assert-True ($didCompact -and $mock.calls -gt 2 -and $summary.Contains($rule) -and $summary.Contains('Use staging.json.') -and -not $summary.Contains('Use draft.json.')) 'Compaction lost a long user message constraint or its later correction.'
            Assert-True ($mock.transcript.Contains('Message start.') -and $mock.transcript.Contains('Message tail.') -and -not $mock.transcript.Contains('Recent user message.')) 'Compaction dropped part of the long user message or summarized retained history.'
            Assert-True ($mock.transcript.Contains('tool result start') -and -not $mock.transcript.Contains('tool result tail') -and $summary.Contains('example.json')) 'Compaction failed to shorten tool output separately while retaining file operations.'
            Assert-True ($compactState.usage_input_tokens -eq (11 * ($mock.calls + 2)) -and $compactState.usage_output_tokens -eq (7 * ($mock.calls + 2))) 'Compaction did not count usage for each batch.'
        }
        finally {
            $script:ContextWindowTokens = $savedWindow
            $script:CompactThresholdTokens = $savedThreshold
        }
    }

    $findSubCall = @{ id = 'f-sub'; function = @{ name = 'find_files'; arguments = '{"path":"a/b","pattern":"*"}' } }
    $clFindSub = Invoke-AgentTool -Root $workspacePath -Call $findSubCall | ConvertFrom-Json
    $clFindPaths = @($clFindSub.matches | ForEach-Object { $_.path })
    Assert-True (($clFindPaths -contains 'a/b/keep.txt') -and (-not ($clFindPaths -contains 'a/b/private.log'))) 'ConstrainedLanguage parent .gitignore in find_files failed.'

    $clHtmlPath = Join-Path $testRoot 'cl-export.html'
    $null = Export-AgentSessionHtml -State $reloadedTreeState -OutputPath $clHtmlPath
    Assert-True (Test-Path -LiteralPath $clHtmlPath) 'ConstrainedLanguage Export-AgentSessionHtml failed.'

    $script:AgentPermission = 'Ask'
    Write-AgentReasoning -Text "Step 1`nStep 2`nStep 3`nStep 4"
    Write-AgentReply -Content "# Title`n## Subtitle`n> quote`n- **item** with ``code```n| A | B |`n|---|---|`n| 1 | 2 |`n``````sql`nSELECT 1;`n``````"
    Save-AgentConfig -Path $clConfigPath -Config $loadedConfig
    $constrainedConfig = Read-AgentConfig -Path $clConfigPath
    Assert-True ($constrainedConfig.SHELLOSSUS_API_KEY -eq $loadedConfig.SHELLOSSUS_API_KEY) 'ConstrainedLanguage config roundtrip failed.'

    $clProfilePath = Join-Path $testRoot 'cl-profile.ps1'
    Invoke-AgentProfileInstall -AgentPath "$PSScriptRoot\..\..\shellossus.ps1" -ProfilePath $clProfilePath -Shortcut 'shoscl'
    $clProfText = Get-Content -LiteralPath $clProfilePath -Raw -Encoding UTF8
    Assert-True ($clProfText.Contains('function global:shellossus') -and $clProfText.Contains('function global:shoscl')) 'ConstrainedLanguage Invoke-AgentProfileInstall failed.'

    $clEmptyCont = @{ messages = @(@{ role = 'system'; content = 'sys' }) }
    Assert-True (-not (Invoke-AgentContinue -State $clEmptyCont -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 2)) 'ConstrainedLanguage Invoke-AgentContinue failed.'

    $clDoneProc = @{ Id = 0; HasExited = $true; ExitCode = 0 }
    Wait-AgentProcessWithSpinner -Process $clDoneProc -StatusLabel 'CL wait check' -TimeoutSec 5 -PollMs 10

    $clCap = Get-AgentCapabilities -Root $workspacePath
    Assert-True ($clCap.permission -eq 'Ask' -and $clCap.tool_names.Count -eq 15 -and ($clCap.tool_names -contains 'delete_file') -and ($clCap.tool_names -contains 'move_file') -and ($clCap.tool_names -contains 'memory') -and ($clCap.tool_names -contains 'ask_user') -and ($clCap.tool_names -contains 'todo') -and ($clCap.tool_names -contains 'fetch_url') -and ($clCap.tool_names -contains 'web_search') -and ($clCap.tool_names -contains 'run_agent') -and $clCap.environment.language_mode -eq 'ConstrainedLanguage') 'ConstrainedLanguage Get-AgentCapabilities or Get-AgentEnvironment failed.'
    $clSyncState = @{ messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'q' }, @{ role = 'assistant'; content = 'a' }) }
    $clSyncRes = Sync-AgentCapabilities -State $clSyncState -RecordTransition
    Assert-True ($clSyncRes.consistent -and $clSyncState.messages[0].content.Contains('<capabilities>')) 'ConstrainedLanguage Sync-AgentCapabilities failed.'
    $clSig = Get-ToolCallSignature -Call @{ function = @{ name = 'read_file'; arguments = '{"max_lines":10,"path":"a.txt"}' } } -Epoch 1
    Assert-True ($clSig -eq '1|read_file|{max_lines:10,path:"a.txt"}') 'ConstrainedLanguage Get-ToolCallSignature failed.'
    $clTodoCall = @{ id = 'cl-td'; function = @{ name = 'todo'; arguments = '{"todos":[{"content":"cl task","status":"completed"}]}' } }
    $clTodoRes = Invoke-AgentTool -Root $workspacePath -Call $clTodoCall | ConvertFrom-Json
    Assert-True ($clTodoRes.success -and $clTodoRes.total -eq 1 -and $clTodoRes.completed -eq 1) 'ConstrainedLanguage todo execution failed.'
    $savedAppr = $script:approval
    $script:approval = '1'
    $clAskCall = @{ id = 'cl-ask'; function = @{ name = 'ask_user'; arguments = '{"question":"Confirm?","intent":"plan-review","plan":"# CL Plan"}' } }
    $clAskRes = Invoke-AgentTool -Root $workspacePath -Call $clAskCall | ConvertFrom-Json
    Assert-True ($clAskRes.question -eq 'Confirm?' -and $clAskRes.intent -eq 'plan-review' -and $clAskRes.approved) 'ConstrainedLanguage ask_user execution failed.'
    $script:approval = 'Okay, but wait for my review'
    $clAskRes = Invoke-AgentTool -Root $workspacePath -Call $clAskCall | ConvertFrom-Json
    Assert-True (-not $clAskRes.approved -and $clAskRes.custom -ceq $script:approval) 'ConstrainedLanguage plan review approved conditional feedback.'
    $script:approval = $savedAppr
    $clMemCall = @{ id = 'cl-mem'; function = @{ name = 'memory'; arguments = '{"action":"append","content":"CL invariant"}' } }
    $clMemRes = Invoke-AgentTool -Root $workspacePath -Call $clMemCall | ConvertFrom-Json
    Assert-True ($clMemRes.success -and $clMemRes.action -eq 'append' -and ($clMemRes.memory -like '*CL invariant*')) 'ConstrainedLanguage memory execution failed.'
    $clWalk = @(Get-WorkspaceWalkEntries -Root $workspacePath -SearchPath $workspacePath -FilesOnly)
    Assert-True ($clWalk.Count -ge 1) 'ConstrainedLanguage Get-WorkspaceWalkEntries failed.'
    Clear-WorkspaceWalkCache
    $clBudget1 = @{ visited = 0; limit = 500; truncated = $false }
    $clCached1 = @(Get-CachedWorkspaceFileEntries -Root $workspacePath -SearchPath $workspacePath -Budget $clBudget1)
    $clBudget2 = @{ visited = 0; limit = 500; truncated = $false }
    $clCached2 = @(Get-CachedWorkspaceFileEntries -Root $workspacePath -SearchPath $workspacePath -Budget $clBudget2)
    Assert-True ($clCached1.Count -ge 1 -and $clCached2.Count -eq $clCached1.Count -and $clBudget2.visited -eq $clBudget1.visited) 'ConstrainedLanguage Get-CachedWorkspaceFileEntries failed.'
    $clLitGrep1 = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'cl-lg1'; function = @{ name = 'grep_files'; arguments = '{"path":".","pattern":"row3","literal":true,"limit":1}' } } | ConvertFrom-Json
    $clLitGrep2 = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'cl-lg2'; function = @{ name = 'grep_files'; arguments = '{"path":".","pattern":"ROW3","literal":true,"case_sensitive":true}' } } | ConvertFrom-Json
    Assert-True ($clLitGrep1.matches.Count -eq 1 -and $clLitGrep2.matches.Count -eq 0 -and $script:WorkspaceWalkCache.Count -gt 0) 'ConstrainedLanguage cached literal grep_files failed.'
    Clear-WorkspaceWalkCache
    Assert-True ($script:WorkspaceWalkCache.Count -eq 0) 'ConstrainedLanguage Clear-WorkspaceWalkCache failed.'
    $clNormSub = Format-RunAgentArguments -ArgsObj ('{"agent":"scout","task":"check"}' | ConvertFrom-Json)
    Assert-True ($clNormSub.role -eq 'scout' -and $clNormSub.prompt -eq 'check') 'ConstrainedLanguage Format-RunAgentArguments failed.'
    $clRole = Resolve-AgentRole -Name 'scout' -Root $workspacePath
    Assert-True ($clRole.name -eq 'recon' -and $clRole.permission -eq 'ReadOnly') 'ConstrainedLanguage Resolve-AgentRole failed.'
    $clAgentCmd = Resolve-PromptTemplate -Root $workspacePath -ConfigDir $globalCfgDir -InputText '/agent:recon find queries'
    Assert-True ($clAgentCmd.Contains('<agent_role name="recon"') -and $clAgentCmd.Contains('find queries')) 'ConstrainedLanguage /agent:<role> failed.'
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'CL subagent ok' } }) } | ConvertTo-Json -Depth 10 -Compress
        Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
    }
    $clSubCall = @{ id = 'cl-sub'; function = @{ name = 'run_agent'; arguments = '{"role":"recon","prompt":"Quick check"}' } }
    $clSubRes = Invoke-AgentTool -Root $workspacePath -Call $clSubCall | ConvertFrom-Json
    Assert-True ($clSubRes.status -eq 'completed' -and $clSubRes.output -eq 'CL subagent ok') 'ConstrainedLanguage run_agent execution failed.'
    Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
}
finally {
    Remove-TestEnvironment -Env $envData
}
