$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\TestHelpers.ps1"

$envData = New-TestEnvironment
$testRoot = $envData.TestRoot
$workspacePath = $envData.Workspace

try {
    # Reusing a call ID in a later response must not reassign the earlier result.
    & {
        foreach ($order in @('written,cancelled','cancelled,written')) {
            $statuses = $order -split ','
            $history = @(foreach ($idx in 0,1) {
                $fn = @{ name = 'write_file'; arguments = (@{ path = "$idx.txt"; content = 'data' } | ConvertTo-Json -Compress) }
                @{ role = 'assistant'; tool_calls = @(@{ id = 'same'; type = 'function'; function = $fn }) }
                @{ role = 'tool'; tool_call_id = 'same'; content = (@{ status = $statuses[$idx] } | ConvertTo-Json -Compress) }
            })
            Assert-True (Test-ValidConversationBoundary -Messages $history) 'Rejected call ID reuse across responses'
            $ops = Get-CompactionFileOperations -Messages $history
            $expected = if ($statuses[0] -eq 'written') { '0.txt' } else { '1.txt' }
            Assert-True (($ops.modified_files -join ',') -ceq $expected) 'Lost write on reused call ID'
        }
    }

    Set-Content -LiteralPath (Join-Path $workspacePath 'hello.txt') -Value 'hello' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $workspacePath '.env') -Value 'SECRET=hidden' -Encoding UTF8

    # AGENTS.md, APPEND_SYSTEM.md, Skills catalog, Prompt templates, and @file prompt expansion.
    Set-Content -LiteralPath (Join-Path $workspacePath 'AGENTS.md') -Value 'Always use snake_case.' -Encoding UTF8
    $dotH = Join-Path $workspacePath '.shellossus'
    $skillFolder = Join-Path $dotH 'skills\sql-tuning'
    $promptFolder = Join-Path $dotH 'prompts'
    New-Item -ItemType Directory -Path $skillFolder -Force | Out-Null
    New-Item -ItemType Directory -Path $promptFolder -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $dotH 'APPEND_SYSTEM.md') -Value 'Prefer CTEs over subqueries.' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $skillFolder 'SKILL.md') -Value "---`nname: sql-tuning`ndescription: Optimize heavy SQL queries`n---`nCheck indexes." -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $promptFolder 'review.md') -Value 'Review carefully: $ARGUMENTS' -Encoding UTF8
    $fullSys = Build-SystemPrompt -Root $workspacePath -ConfigDir ''
    Assert-True ($fullSys.Contains('Always use snake_case.') -and $fullSys.Contains('Prefer CTEs over subqueries.') -and $fullSys.Contains('sql-tuning')) 'Build-SystemPrompt missed AGENTS.md, APPEND_SYSTEM.md, or skills.'
    Set-Content -LiteralPath (Join-Path $workspacePath 'CLAUDE.md') -Value 'Do not load this legacy instruction.' -Encoding UTF8
    $withoutLegacy = Build-SystemPrompt -Root $workspacePath -ConfigDir ''
    Assert-True (-not $withoutLegacy.Contains('Do not load this legacy instruction.')) 'CLAUDE.md was loaded as an instruction file.'
    $nestedDir = Join-Path $workspacePath 'scope/nested'
    New-Item -ItemType Directory -Path $nestedDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $workspacePath 'scope/AGENTS.md') -Value 'Parent scoped rule.' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $nestedDir 'AGENTS.md') -Value 'Child scoped rule.' -Encoding UTF8
    $scoped = Get-ScopedAgentInstructions -Root $workspacePath -TargetPath 'scope/nested/file.txt'
    Assert-True ($scoped.Contains('Parent scoped rule.') -and $scoped.Contains('Child scoped rule.') -and $scoped.IndexOf('Parent scoped rule.') -lt $scoped.IndexOf('Child scoped rule.')) 'Nested instructions were not loaded in parent-first order.'
    $scopedMissingSubdir = Get-ScopedAgentInstructions -Root $workspacePath -TargetPath 'scope/nested/brand_new_dir/deeper_dir/file.txt'
    Assert-True ($scopedMissingSubdir.Contains('Parent scoped rule.') -and $scopedMissingSubdir.Contains('Child scoped rule.') -and $scopedMissingSubdir.IndexOf('Parent scoped rule.') -lt $scopedMissingSubdir.IndexOf('Child scoped rule.')) 'Get-ScopedAgentInstructions failed when target path is inside non-existent subdirectories.'
    Assert-True (-not (Get-ScopedAgentInstructions -Root $workspacePath -TargetPath 'hello.txt')) 'Nested instructions leaked to the workspace root.'
    $tpl = Resolve-PromptTemplate -Root $workspacePath -ConfigDir '' -InputText '/review @hello.txt'
    Assert-True ($tpl -eq 'Review carefully: @hello.txt') 'Prompt template expansion failed.'
    $expanded = Expand-UserPrompt -Root $workspacePath -Prompt 'Check @hello.txt and @.env'
    Assert-True ($expanded.Contains('<file path="hello.txt">') -and (-not $expanded.Contains('SECRET=hidden'))) '@file expansion failed or leaked .env.'

    # Global skills in ConfigDir/skills can be read via read_file, while writes outside workspace stay blocked.
    $globalCfgDir = Join-Path $testRoot 'global-cfg'
    $globalSkillDir = Join-Path $globalCfgDir 'skills\corp-standard'
    New-Item -ItemType Directory -Path $globalSkillDir -Force | Out-Null
    $globalSkillPath = Join-Path $globalSkillDir 'SKILL.md'
    Set-Content -LiteralPath $globalSkillPath -Value "---`nname: corp-standard`ndescription: Global skill`n---`nGlobal rules body." -Encoding UTF8
    $sysWithGlobal = Build-SystemPrompt -Root $workspacePath -ConfigDir $globalCfgDir
    Assert-True ($sysWithGlobal.Contains('corp-standard')) 'Global skill was not listed in system prompt.'
    $call = @{ id = 'g-read'; function = @{ name = 'read_file'; arguments = (@{ path = $globalSkillPath } | ConvertTo-Json -Compress) } }
    $readGlobalSkill = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($readGlobalSkill.text -like '*Global rules body*') 'Global skill could not be read via read_file.'
    $call = @{ id = 'g-edit'; function = @{ name = 'edit_file'; arguments = (@{ path = $globalSkillPath; old_text = 'Global'; new_text = 'Hacked' } | ConvertTo-Json -Compress) } }
    $editGlobalSkill = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($editGlobalSkill.error -like '*outside*') 'Editing global skill outside workspace must be blocked.'

    # Expand-TemplateArgs ($1, $@, $ARGUMENTS, ${2:-default}, ${@:2}, ${@:1:2}, non-recursive) & /skill:name.
    $tplOut = Expand-TemplateArgs -Content 'A=$1 B=${2:-fallback} ALL=$@ SLICE=${@:2} LEN=${@:1:2}' -ArgsString '"hello $2" world three'
    Assert-True ($tplOut -eq 'A=hello $2 B=world ALL=hello $2 world three SLICE=world three LEN=hello $2 world') 'Expand-TemplateArgs bash-style positional/slice/default substitution failed.'
    Assert-True ((Expand-TemplateArgs -Content 'Review SQL.' -ArgsString '"orders table"') -ceq 'Review SQL.' + "`n`n" + '"orders table"') 'A plain template lost its argument fallback.'
    $skillCmdOut = Resolve-PromptTemplate -Root $workspacePath -ConfigDir $globalCfgDir -InputText '/skill:sql-tuning orders_table'
    Assert-True ($skillCmdOut.Contains('<skill name="sql-tuning"') -and $skillCmdOut.Contains("Check indexes.`n</skill>`n`nUser: orders_table")) '/skill:name duplicated or misplaced the argument fallback.'

    # Session JSONL persistence roundtrip and project-scoped session lookup.
    $sessionDirTest = Join-Path $testRoot 'sessions'
    $sessionFile = Join-Path $sessionDirTest 'test-ws1.jsonl'
    $otherWs = Join-Path $testRoot 'other-workspace'
    New-Item -ItemType Directory -Path $otherWs -Force | Out-Null
    $sampleState = @{
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'hi' },
            @{ role = 'assistant'; content = 'hello' }
        )
        todos = @(
            @{ content = 'Task 1'; status = 'completed' },
            @{ content = 'Task 2'; status = 'pending' }
        )
    }
    $script:ActiveSessionTodos = @($sampleState.todos)
    Save-AgentSession -SessionFile $sessionFile -State $sampleState -Workspace $workspacePath -Model 'model-a' -SessionId 'sid-1'
    $meta1 = Get-AgentSessionMeta -SessionFile $sessionFile
    Assert-True ($meta1.version -eq 1 -and $meta1.id -eq 'sid-1' -and $meta1.model -eq 'model-a') 'Session metadata header missing or invalid.'
    $script:ActiveSessionTodos = @()
    $restoredState = @{}
    $restoredMsgs = @(Read-AgentSession -SessionFile $sessionFile -State $restoredState)
    Assert-True ($restoredMsgs.Count -eq 3 -and $restoredMsgs[2].content -eq 'hello' -and $restoredState.session_id -eq 'sid-1' -and $restoredState.todos.Count -eq 2 -and $script:ActiveSessionTodos.Count -eq 2 -and $script:ActiveSessionTodos[0].content -eq 'Task 1') 'Session JSONL roundtrip with todos failed.'
    Start-Sleep -Milliseconds 50
    $otherSessionFile = Join-Path $sessionDirTest 'test-ws2.jsonl'
    Save-AgentSession -SessionFile $otherSessionFile -State $sampleState -Workspace $otherWs -Model 'model-b' -SessionId 'sid-2'
    $foundWs1 = Find-ProjectSession -SessionDir $sessionDirTest -Workspace $workspacePath
    Assert-True ($foundWs1 -eq (Get-Item -LiteralPath $sessionFile -Force).FullName) 'Find-ProjectSession did not select the current workspace session.'
    $crossResumeThrew = $false
    try {
        Invoke-SessionResume -SessionFile $otherSessionFile -State @{} -CurrentWorkspace $workspacePath | Out-Null
    }
    catch {
        if ($_.Exception.Message -like '*different workspace*') { $crossResumeThrew = $true }
    }
    Assert-True $crossResumeThrew 'Invoke-SessionResume must reject sessions from a different workspace.'
    $dirtyState = @{
        model = 'stale-model'
        undo_stack = @(@{ dummy = 1 })
        last_failed_question = 'old-failure'
        messages = @()
    }
    Invoke-SessionResume -SessionFile $sessionFile -State $dirtyState -CurrentWorkspace $workspacePath | Out-Null
    Assert-True ($dirtyState.model -eq 'model-a' -and $dirtyState.undo_stack.Count -eq 0 -and $dirtyState.last_failed_question -eq '' -and $dirtyState.messages.Count -eq 3) 'Invoke-SessionResume did not synchronize model or clear undo_stack/last_failed_question.'
    $reasonSessionFile = Join-Path $testRoot 'reason-sessions/reason-roundtrip.jsonl'
    $reasonState = @{
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'assistant'; content = 'using a tool'; reasoning_content = 'plan the call'; tool_calls = @{ id = 'tc-reason'; type = 'function'; function = @{ name = 'list_files'; arguments = '{}' } } },
            @{ role = 'tool'; tool_call_id = 'tc-reason'; content = '{}' }
        )
    }
    $reasonSaveOut = @(Save-AgentSession -SessionFile $reasonSessionFile -State $reasonState -Workspace $workspacePath -Model 'model-a' -SessionId 'sid-reason')
    Assert-True ($reasonSaveOut.Count -eq 0 -and [string]$reasonState.messages[1].id -eq 'e0001') 'Empty tree first id was not e0001 or Save-AgentSession emitted pipeline output.'
    $reasonRestoredState = @{}
    $reasonMsgs = @(Read-AgentSession -SessionFile $reasonSessionFile -State $reasonRestoredState)
    $reasonToolId = ''
    if ($reasonMsgs.Count -gt 1 -and $reasonMsgs[1].tool_calls) {
        $reasonToolId = [string]@($reasonMsgs[1].tool_calls)[0].id
    }
    Assert-True ($reasonMsgs.Count -eq 3 -and [string]$reasonMsgs[1].reasoning_content -eq 'plan the call' -and ($reasonMsgs[1].tool_calls -is [array]) -and @($reasonMsgs[1].tool_calls).Count -eq 1 -and $reasonToolId -eq 'tc-reason') 'Session roundtrip dropped reasoning_content or tool_calls.'

    # Session tree branching (/tree), session forking (/fork), and HTML session export (/export).
    $treeSessionDir = Join-Path $testRoot 'tree-sessions'
    $treeSessionFile = Join-Path $treeSessionDir 'tree-test.jsonl'
    $treeState = @{
        session_id = 'sess-tree-1'
        session_name = 'Tree Test'
        workspace = $workspacePath
        model = 'test-model'
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'Branch A user' },
            @{ role = 'assistant'; content = 'Branch A reply' }
        )
    }
    Ensure-SessionTree -State $treeState
    $firstUserEntryId = $treeState.messages[1].id
    $branchALeafId = $treeState.leaf_id
    Switch-SessionBranch -State $treeState -TargetId $firstUserEntryId | Out-Null
    Assert-True ($treeState.messages.Count -eq 2 -and $treeState.leaf_id -eq $firstUserEntryId) 'Switch-SessionBranch to earlier entry failed.'
    $treeState.messages += @{ role = 'assistant'; content = 'Branch B reply' }
    Ensure-SessionTree -State $treeState
    $branchBLeafId = $treeState.leaf_id
    $allNodes = @(Get-SessionTree -State $treeState)
    Assert-True ($allNodes.Count -eq 3 -and $branchALeafId -ne $branchBLeafId) 'Session tree failed to retain both branches.'
    Save-AgentSession -SessionFile $treeSessionFile -State $treeState -Workspace $workspacePath -Model 'test-model'
    $reloadedTreeState = @{ session_id = ''; workspace = $workspacePath; model = ''; messages = @() }
    Invoke-SessionResume -SessionFile $treeSessionFile -State $reloadedTreeState -CurrentWorkspace $workspacePath | Out-Null
    Switch-SessionBranch -State $reloadedTreeState -TargetId $branchALeafId | Out-Null
    Assert-True ($reloadedTreeState.messages[-1].content -eq 'Branch A reply') 'Saved session lost inactive tree branch on reload.'
    $forkResult = Invoke-SessionFork -State $reloadedTreeState -SessionDir $treeSessionDir -EntryId $firstUserEntryId -NewName 'Forked Session'
    Assert-True ((Test-Path -LiteralPath $forkResult.session_file) -and $forkResult.state.messages.Count -eq 2 -and $forkResult.state.parent_session -eq 'sess-tree-1') 'Invoke-SessionFork failed.'
    $htmlOutPath = Join-Path $testRoot 'exported-session.html'
    $exportedHtml = Export-AgentSessionHtml -State $reloadedTreeState -OutputPath $htmlOutPath
    $htmlContent = Get-Content -LiteralPath $exportedHtml -Raw -Encoding UTF8
    Assert-True ($htmlContent.Contains('<!DOCTYPE html>') -and $htmlContent.Contains('Branch A reply')) 'Export-AgentSessionHtml failed.'

    # Compaction, iterative compaction, and compaction preservation across /tree switches and session resume.
    $script:lastCompactBody = ''
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $payload = $Body | ConvertFrom-Json
        $script:lastCompactBody = [string]$payload.messages[1].content
        $resp = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = "## Goal`nCompacted goal summary" } }) } | ConvertTo-Json -Depth 10 -Compress
        Set-Content -LiteralPath $OutFile -Value $resp -Encoding UTF8 -NoNewline
    }
    $compactState = @{ messages = @(
        @{ role = 'system'; content = 'sys' },
        @{ role = 'user'; content = 'Update query' },
        @{ role = 'assistant'; content = $null; tool_calls = @(@{ id = 'tc9'; type = 'function'; function = @{ name = 'edit_file'; arguments = '{"path":"important-query.sql","old_text":"SELECT 1","new_text":"SELECT 2"}' } }) },
        @{ role = 'tool'; tool_call_id = 'tc9'; content = '{"status":"written","path":"important-query.sql"}' },
        @{ role = 'assistant'; content = 'Updated query.' },
        @{ role = 'user'; content = 'Recent question' },
        @{ role = 'assistant'; content = 'Recent answer' }
    ) }
    $didCompact = Invoke-AgentCompact -State $compactState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -KeepRecent 2
    Assert-True ($didCompact -and $script:lastCompactBody.Contains('edit_file') -and $script:lastCompactBody.Contains('important-query.sql')) 'Compaction dropped tool call name or file path.'
    Assert-True ($compactState.messages[1].content.Contains('<modified-files>') -and $compactState.messages[1].content.Contains('important-query.sql')) 'Compaction summary missing <modified-files> XML.'

    $compactState.messages += @(
        @{ role = 'user'; content = 'Read another file' },
        @{ role = 'assistant'; content = $null; tool_calls = @(@{ id = 'tc10'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"schema.sql"}' } }) },
        @{ role = 'tool'; tool_call_id = 'tc10'; content = '{"path":"schema.sql","text":"CREATE TABLE t(id INT);"}' },
        @{ role = 'assistant'; content = 'Schema inspected.' },
        @{ role = 'user'; content = 'Final question' },
        @{ role = 'assistant'; content = 'Final answer' }
    )
    $cutInfo = Find-CompactionCutPoint -Messages $compactState.messages -StartIndex 1 -KeepRecentTokens 10
    Assert-True ($compactState.messages[$cutInfo.first_kept_index].role -ne 'tool') 'Find-CompactionCutPoint cut directly on a tool message.'
    $didIterativeCompact = Invoke-AgentCompact -State $compactState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -KeepRecent 2
    Assert-True ($didIterativeCompact -and $script:lastCompactBody.Contains("[previous_compaction]: ## Goal`nCompacted goal summary")) 'Iterative compaction did not pass the previous handoff.'
    Assert-True ($compactState.messages[1].content.Contains('<read-files>') -and $compactState.messages[1].content.Contains('schema.sql') -and $compactState.messages[1].content.Contains('important-query.sql')) 'Iterative compaction lost cumulative file operations.'

    $compTreeState = @{
        session_id = 'sess-comp-tree'
        workspace = $workspacePath
        model = 'test-model'
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'old user 1' },
            @{ role = 'assistant'; content = 'old assistant 1' },
            @{ role = 'user'; content = 'recent user 2' },
            @{ role = 'assistant'; content = 'recent assistant 2' }
        )
    }
    Ensure-SessionTree -State $compTreeState
    $compOk = Invoke-AgentCompact -State $compTreeState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -KeepRecent 2
    Assert-True ($compOk -and $compTreeState.messages[1].content.StartsWith('[Compacted Conversation Summary]')) 'Compaction before tree switch failed.'
    $leafAfterCompact = $compTreeState.leaf_id
    $lastMsgIdAfterCompact = $compTreeState.messages[-1].id
    Switch-SessionBranch -State $compTreeState -TargetId $leafAfterCompact | Out-Null
    Assert-True ($compTreeState.messages.Count -eq 4 -and $compTreeState.messages[1].content.StartsWith('[Compacted Conversation Summary]')) 'Switch-SessionBranch to leaf_id lost compaction summary.'
    Switch-SessionBranch -State $compTreeState -TargetId $lastMsgIdAfterCompact | Out-Null
    Assert-True ($compTreeState.messages.Count -eq 4 -and $compTreeState.messages[1].content.StartsWith('[Compacted Conversation Summary]')) 'Switch-SessionBranch to last message id lost compaction summary.'
    $compSessFile = Join-Path $treeSessionDir 'comp-tree.jsonl'
    Save-AgentSession -SessionFile $compSessFile -State $compTreeState -Workspace $workspacePath -Model 'test-model'
    $resumedCompState = @{ session_id = ''; workspace = $workspacePath; model = ''; messages = @() }
    Invoke-SessionResume -SessionFile $compSessFile -State $resumedCompState -CurrentWorkspace $workspacePath | Out-Null
    Switch-SessionBranch -State $resumedCompState -TargetId $resumedCompState.leaf_id | Out-Null
    Assert-True ($resumedCompState.messages.Count -eq 4 -and $resumedCompState.messages[1].content.StartsWith('[Compacted Conversation Summary]')) 'Resumed session lost compaction summary after Switch-SessionBranch.'

    # /tree and /fork reject switching to an unfinished tool_calls message.
    $tcTreeState = @{
        session_id = 'sess-tc-bound'
        workspace = $workspacePath
        model = 'test-model'
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'list files please' },
            @{ role = 'assistant'; content = ''; tool_calls = @(@{ id = 'tc_1'; type = 'function'; function = @{ name = 'list_files'; arguments = '{"path":"."}' } }) },
            @{ role = 'tool'; tool_call_id = 'tc_1'; content = '{"entries":[]}' },
            @{ role = 'assistant'; content = 'done listing' }
        )
    }
    Ensure-SessionTree -State $tcTreeState
    $unfinishedTcEntryId = $tcTreeState.messages[2].id
    $completedToolEntryId = $tcTreeState.messages[3].id
    $tcSwitchThrew = $false
    try {
        Switch-SessionBranch -State $tcTreeState -TargetId $unfinishedTcEntryId | Out-Null
    }
    catch {
        if ($_.Exception.Message -like '*incomplete tool_calls*') { $tcSwitchThrew = $true }
    }
    Assert-True ($tcSwitchThrew -and $tcTreeState.messages.Count -eq 5) 'Switch-SessionBranch allowed switching to an unfinished tool_calls entry.'
    $tcForkThrew = $false
    try {
        Invoke-SessionFork -State $tcTreeState -SessionDir $treeSessionDir -EntryId $unfinishedTcEntryId | Out-Null
    }
    catch {
        if ($_.Exception.Message -like '*incomplete tool_calls*') { $tcForkThrew = $true }
    }
    Assert-True $tcForkThrew 'Invoke-SessionFork allowed forking at an unfinished tool_calls entry.'
    Switch-SessionBranch -State $tcTreeState -TargetId $completedToolEntryId | Out-Null
    Assert-True ($tcTreeState.messages.Count -eq 4 -and $tcTreeState.messages[-1].role -eq 'tool') 'Switch-SessionBranch failed to allow switching to completed tool result.'

    # Dynamic <capabilities> block in Build-SystemPrompt and Sync-AgentCapabilities across mode switches without notice bloat.
    $script:AgentPermission = 'ReadOnly'
    $roSys = Build-SystemPrompt -Root $workspacePath -ConfigDir ''
    Assert-True ($roSys.Contains('Permission mode: ReadOnly.') -and $roSys.Contains('Available tools: list_files, read_file, find_files, grep_files, fetch_url, web_search, todo, ask_user, memory, run_agent.') -and $roSys.Contains('File modification and shell execution are unavailable.') -and $roSys.Contains('Web tools (fetch_url, web_search): network requests require explicit user confirmation before connecting.')) 'Build-SystemPrompt in ReadOnly mode did not render expected dynamic <capabilities> block.'
    Assert-True ($roSys.Contains('Environment: OS=') -and $roSys.Contains('Command shell (run_command):') -and $roSys.Contains('Get-Command') -and $roSys.Contains($workspacePath)) 'Build-SystemPrompt missing environment, run_command shell, workspace, or Get-Command guidance.'
    Assert-True (-not $roSys.Contains('Available tools: list_files, read_file, find_files, grep_files, write_file')) 'ReadOnly system prompt listed write_file as available.'

    $script:AgentPermission = 'AutoEdit'
    $autoEditSys = Build-SystemPrompt -Root $workspacePath -ConfigDir ''
    Assert-True ($autoEditSys.Contains('Web tools (fetch_url, web_search): network requests require explicit user confirmation before connecting.')) 'Build-SystemPrompt in AutoEdit mode did not indicate separate web confirmation.'
    $script:AutoApproveWeb = $true
    $webApprovedSys = Build-SystemPrompt -Root $workspacePath -ConfigDir ''
    Assert-True ($webApprovedSys.Contains('Web tools (fetch_url, web_search): network requests are automatically approved without confirmation.')) 'Build-SystemPrompt did not reflect explicit web approval.'
    $script:AutoApproveWeb = $false
    $syncState = @{
        workspace = $workspacePath
        messages = @(
            @{ role = 'system'; content = $autoEditSys },
            @{ role = 'user'; content = 'Write file' },
            @{ role = 'assistant'; content = 'Wrote file in AutoEdit.' }
        )
    }
    $script:AgentPermission = 'ReadOnly'
    $sync1 = Sync-AgentCapabilities -State $syncState -RecordTransition
    Assert-True ($sync1.prompt_updated -and $sync1.consistent -and $syncState.messages[0].content.Contains('Permission mode: ReadOnly.')) 'Sync-AgentCapabilities did not update system prompt to ReadOnly.'
    $notices1 = @($syncState.messages | Where-Object { $_.role -eq 'user' -and ([string]$_.content).StartsWith('[Capability State Change]') })
    Assert-True ($notices1.Count -eq 1 -and $notices1[0].content.Contains('Permission mode is now ReadOnly.')) 'Expected exactly one capability transition notice after switching to ReadOnly.'

    $script:AgentPermission = 'Ask'
    $sync2 = Sync-AgentCapabilities -State $syncState -RecordTransition
    $notices2 = @($syncState.messages | Where-Object { $_.role -eq 'user' -and ([string]$_.content).StartsWith('[Capability State Change]') })
    Assert-True ($notices2.Count -eq 1 -and $sync2.prompt_updated -and $sync2.consistent -and $syncState.messages[0].content.Contains('Permission mode: Ask.') -and $notices2[0].content.Contains('Permission mode is now Ask.')) 'Repeated permission changes accumulated multiple capability notices or failed to update to Ask.'
    Assert-True ($compTreeState.messages[0].content.Contains('<capabilities>') -and $compTreeState.messages[0].content.Contains('Get-Command') -and $resumedCompState.messages[0].content.Contains('<capabilities>')) 'Capabilities and environment block was not preserved across compaction and session resume.'

    # Subagent roles catalog (.shellossus/agents/*.md), /agent:<role> command expansion, and compaction tracking of subagent files.
    $agentsDir = Join-Path $dotH 'agents'
    New-Item -ItemType Directory -Path $agentsDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $agentsDir 'sql-auditor.md') -Value "---`nname: sql-auditor`ndescription: Audit SQL queries for locks`ntools: read_file, grep_files`n---`nFocus on `$1 lock contention." -Encoding UTF8
    $rolesCat = Get-AgentRolesCatalog -Root $workspacePath -ConfigDir $globalCfgDir
    Assert-True ($rolesCat.Contains('<available_agents>') -and $rolesCat.Contains('sql-auditor')) 'Get-AgentRolesCatalog did not load custom agent role.'
    $resolvedSqlAuditor = Resolve-AgentRole -Name 'sql-auditor' -Root $workspacePath -ConfigDir $globalCfgDir
    Assert-True ($resolvedSqlAuditor.permission -eq 'ReadOnly' -and $resolvedSqlAuditor.tools.Count -eq 2) 'Custom role with read-only tools did not auto-infer ReadOnly permission.'
    Assert-True ((Resolve-AgentRole -Name 'scout' -Root $workspacePath).name -eq 'recon' -and (Resolve-AgentRole -Name 'reviewer' -Root $workspacePath).name -eq 'audit' -and (Resolve-AgentRole -Name 'security' -Root $workspacePath).name -eq 'audit' -and (Resolve-AgentRole -Name 'worker' -Root $workspacePath).name -eq 'craft' -and (Resolve-AgentRole -Name 'implementer' -Root $workspacePath).name -eq 'craft') 'Built-in role alias resolution failed.'
    $secAliasCmd = Resolve-PromptTemplate -Root $workspacePath -ConfigDir $globalCfgDir -InputText '/agent:security "check auth"'
    $implAliasCmd = Resolve-PromptTemplate -Root $workspacePath -ConfigDir $globalCfgDir -InputText '/agent:implementer "add helper"'
    Assert-True ($secAliasCmd.Contains('<agent_role name="audit" permission="ReadOnly">') -and $implAliasCmd.Contains('<agent_role name="craft" permission="inherit">')) '/agent:security or /agent:implementer alias expansion failed.'
    $agentCmdOut = Resolve-PromptTemplate -Root $workspacePath -ConfigDir $globalCfgDir -InputText '/agent:sql-auditor orders_table "review only" tail'
    Assert-True ($agentCmdOut.Contains('<agent_role name="sql-auditor" permission="ReadOnly">') -and $agentCmdOut.Contains('Focus on orders_table lock contention.') -and $agentCmdOut.Contains('run_agent with role="sql-auditor"')) '/agent:<role> command expansion failed.'
    Assert-True ($agentCmdOut.IndexOf('orders_table') -eq $agentCmdOut.LastIndexOf('orders_table') -and $agentCmdOut.EndsWith('Additional arguments: "review only" tail')) '/agent:<role> repeated a substituted argument or lost the unused arguments.'
    $agentWithoutPlaceholders = Resolve-PromptTemplate -Root $workspacePath -ConfigDir $globalCfgDir -InputText '/agent:recon "find slow queries"'
    Assert-True ($agentWithoutPlaceholders.IndexOf('find slow queries') -eq $agentWithoutPlaceholders.LastIndexOf('find slow queries') -and $agentWithoutPlaceholders.EndsWith('with role="recon": "find slow queries"')) '/agent:<role> duplicated the argument fallback.'
    $sliceWithRemainder = Expand-TemplateArgs -Content 'Slice: ${@:2:2} ${4:-default}' -ArgsString '"first arg" two three "" last' -ForCommand
    Assert-True ($sliceWithRemainder.text -ceq 'Slice: two three default' -and $sliceWithRemainder.remaining_args -ceq '"first arg" last') 'Argument slices or defaults did not account for the consumed positions.'
    $subOps = Get-CompactionFileOperations -Messages @(
        @{ role = 'assistant'; content = ''; tool_calls = @(@{ id = 'sub1'; type = 'function'; function = @{ name = 'run_agent'; arguments = '{"role":"craft","prompt":"fix"}' } }) },
        @{ role = 'tool'; tool_call_id = 'sub1'; content = '{"status":"completed","read_files":["sub-read.sql","sub-both.sql"],"modified_files":["sub-both.sql","sub-mod.sql"]}' }
    )
    Assert-True (($subOps.read_files -contains 'sub-read.sql') -and ($subOps.read_files -notcontains 'sub-both.sql') -and ($subOps.modified_files -contains 'sub-both.sql') -and ($subOps.modified_files -contains 'sub-mod.sql')) 'Get-CompactionFileOperations did not extract read_files and modified_files from run_agent tool result.'

    # Context window (default 128k) and auto-compact threshold (default 96k = 75%), token spec parsing, and API prompt_tokens tracking.
    Assert-True ((Resolve-TokenBudgetValue -Spec '128k') -eq 128000) 'Resolve-TokenBudgetValue 128k failed.'
    Assert-True ((Resolve-TokenBudgetValue -Spec '75%' -BaseTokens 128000) -eq 96000) 'Resolve-TokenBudgetValue 75% of 128k failed.'
    $defStats = Get-ContextStats -State $sampleState
    Assert-True ($defStats.context_window_tokens -eq 128000 -and $defStats.compact_threshold_tokens -eq 96000) "Expected default 128k/96k limits, got $($defStats.context_window_tokens)/$($defStats.compact_threshold_tokens)"
    $customLim = Set-AgentContextLimits -WindowSpec '64k' -CompactSpec '48k'
    Assert-True ($customLim.context_window_tokens -eq 64000 -and $customLim.compact_threshold_tokens -eq 48000 -and $customLim.compact_pct -eq 75) 'Set-AgentContextLimits 64k/48k failed.'
    $null = Set-AgentContextLimits -WindowSpec '128k' -CompactSpec '75%'

    # SOUL.md and MEMORY.md injection into Build-SystemPrompt
    Set-Content -LiteralPath (Join-Path $workspacePath 'SOUL.md') -Value "# Agent Soul`nBe precise and helpful." -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $workspacePath 'MEMORY.md') -Value "# Project Memory`n- Use ASCII everywhere" -Encoding UTF8
    $sysWithSoul = Build-SystemPrompt -Root $workspacePath -ConfigDir $globalCfgDir
    Assert-True ($sysWithSoul.Contains('<soul source=') -and $sysWithSoul.Contains('Be precise and helpful.') -and $sysWithSoul.Contains('</soul>')) 'SOUL.md not injected into Build-SystemPrompt.'
    Assert-True ($sysWithSoul.Contains('<memory source=') -and $sysWithSoul.Contains('Use ASCII everywhere') -and $sysWithSoul.Contains('</memory>')) 'MEMORY.md not injected into Build-SystemPrompt.'
    Assert-True ($sysWithSoul.Contains('Persistent project memory: call memory tool')) 'memory capability guidance not found in Build-SystemPrompt.'

    # Regression: Get-AgentSessionMeta returns both name and session_name, and resuming a session without todos clears previous session todos.
    $sessWithTodosFile = Join-Path $testRoot 'sess-with-todos.jsonl'
    $sessNoTodosFile = Join-Path $testRoot 'sess-no-todos.jsonl'
    $script:ActiveSessionTodos = @(@{ content = 'Task from session A'; status = 'in_progress' })
    $stateWithTodos = @{
        session_id = 'sess-a'
        session_name = 'Named Session A'
        workspace = $workspacePath
        model = 'model-a'
        messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'hello a' })
        todos = $script:ActiveSessionTodos
    }
    Save-AgentSession -SessionFile $sessWithTodosFile -State $stateWithTodos -Workspace $workspacePath -Model 'model-a'
    $metaA = Get-AgentSessionMeta -SessionFile $sessWithTodosFile
    Assert-True ($metaA.name -eq 'Named Session A' -and $metaA.session_name -eq 'Named Session A') 'Get-AgentSessionMeta must expose both name and session_name.'

    $script:ActiveSessionTodos = @()
    $stateNoTodos = @{
        session_id = 'sess-b'
        session_name = ''
        workspace = $workspacePath
        model = 'model-b'
        messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'hello b' })
        todos = @()
    }
    Save-AgentSession -SessionFile $sessNoTodosFile -State $stateNoTodos -Workspace $workspacePath -Model 'model-b'

    # Load session A (populates ActiveSessionTodos and State.todos), then resume session B (must clear both).
    $switchState = @{ session_id = ''; workspace = $workspacePath; model = 'model-a'; messages = @() }
    Invoke-SessionResume -SessionFile $sessWithTodosFile -State $switchState -CurrentWorkspace $workspacePath | Out-Null
    Assert-True (@($switchState.todos).Count -eq 1 -and @($script:ActiveSessionTodos).Count -eq 1 -and $switchState.session_name -eq 'Named Session A') 'Session A todos or name failed to load.'
    Invoke-SessionResume -SessionFile $sessNoTodosFile -State $switchState -CurrentWorkspace $workspacePath | Out-Null
    Assert-True (@($switchState.todos).Count -eq 0 -and @($script:ActiveSessionTodos).Count -eq 0 -and $switchState.session_name -eq '') 'Resuming session without todos leaked todos or session_name from previous session.'

    # Regression (Item 7):
    # - Get-CompactionFileOperations ignores cancelled, failed, unchanged, or instructions_required tool calls.
    # - Invoke-AgentCompact adds $reply.usage to $State.usage_input_tokens / $State.usage_output_tokens.
    # - Get-ContextStats accounts for $m.reasoning_content length in chars and est_tokens.
    $filteredOps = Get-CompactionFileOperations -Messages @(
        @{ role = 'assistant'; content = $null; tool_calls = @(
            @{ id = 'r-ok'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"ok-read.txt"}' } },
            @{ id = 'r-err'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"err-read.txt"}' } },
            @{ id = 'r-blk'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"blocked-read.txt"}' } },
            @{ id = 'w-ok'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"ok-write.txt","content":"a"}' } },
            @{ id = 'w-can'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"cancelled-write.txt","content":"b"}' } },
            @{ id = 'e-unc'; type = 'function'; function = @{ name = 'edit_file'; arguments = '{"path":"unchanged-edit.txt","old_text":"x","new_text":"x"}' } },
            @{ id = 'e-blk'; type = 'function'; function = @{ name = 'edit_file'; arguments = '{"path":"blocked-edit.txt","old_text":"x","new_text":"y"}' } }
        ) },
        @{ role = 'tool'; tool_call_id = 'r-ok'; content = '{"text":"hello","start_line":1,"end_line":1}' },
        @{ role = 'tool'; tool_call_id = 'r-err'; content = '{"error":"File not found"}' },
        @{ role = 'tool'; tool_call_id = 'r-blk'; content = '{"status":"instructions_required","instructions":"rule"}' },
        @{ role = 'tool'; tool_call_id = 'w-ok'; content = '{"status":"written","path":"ok-write.txt"}' },
        @{ role = 'tool'; tool_call_id = 'w-can'; content = '{"status":"cancelled","message":"User declined."}' },
        @{ role = 'tool'; tool_call_id = 'e-unc'; content = '{"status":"unchanged"}' },
        @{ role = 'tool'; tool_call_id = 'e-blk'; content = '{"status":"instructions_required","instructions":"rule"}' }
    )
    Assert-True (@($filteredOps.read_files).Count -eq 1 -and $filteredOps.read_files[0] -eq 'ok-read.txt') 'Get-CompactionFileOperations included failed or blocked read_file calls.'
    Assert-True (@($filteredOps.modified_files).Count -eq 1 -and $filteredOps.modified_files[0] -eq 'ok-write.txt') 'Get-CompactionFileOperations included cancelled, unchanged, or blocked write/edit calls.'

    $reasoningMsg = @{ role = 'assistant'; content = 'abcd'; reasoning_content = ('r' * 400) }
    $msgEst = Get-MessageEstimatedTokens -Message $reasoningMsg
    $statsWithReasoning = Get-ContextStats -State @{ messages = @($reasoningMsg) }
    Assert-True ($statsWithReasoning.chars -eq 404 -and $statsWithReasoning.est_tokens -eq $msgEst) 'Get-ContextStats did not include reasoning_content in chars and est_tokens.'

    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $resp = @{
            choices = @(@{ finish_reason = 'stop'; message = @{ content = "## Goal`nCompacted with usage" } })
            usage = @{ prompt_tokens = 320; completion_tokens = 85 }
        } | ConvertTo-Json -Depth 10 -Compress
        Set-Content -LiteralPath $OutFile -Value $resp -Encoding UTF8 -NoNewline
    }
    $usageCompactState = @{
        usage_input_tokens = 100
        usage_output_tokens = 15
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'u1' },
            @{ role = 'assistant'; content = 'a1' },
            @{ role = 'user'; content = 'u2' },
            @{ role = 'assistant'; content = 'a2' }
        )
    }
    $didUsageCompact = Invoke-AgentCompact -State $usageCompactState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -KeepRecent 2
    Assert-True ($didUsageCompact -and $usageCompactState.usage_input_tokens -eq 420 -and $usageCompactState.usage_output_tokens -eq 100) 'Invoke-AgentCompact did not add $reply.usage to $State.usage_input_tokens / $State.usage_output_tokens.'

    # Regression (Task 4):
    # 1. Invoke-AgentUndo restores $State.leaf_id (including when pre-turn leaf was a compaction entry).
    $undoTreeState = @{
        session_id = 'sess-undo-tree'
        workspace = $workspacePath
        model = 'test-model'
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'turn 1 user' },
            @{ role = 'assistant'; content = 'turn 1 assistant' },
            @{ role = 'user'; content = 'turn 2 user' },
            @{ role = 'assistant'; content = 'turn 2 assistant' }
        )
    }
    Ensure-SessionTree -State $undoTreeState
    $null = Invoke-AgentCompact -State $undoTreeState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -KeepRecent 2
    $compLeafBeforeTurn = [string]$undoTreeState.leaf_id
    $beforeTurnMsgs = @($undoTreeState.messages)
    $undoTreeState.messages += @{ role = 'user'; content = 'turn 3 user' }
    $undoTreeState.messages += @{ role = 'assistant'; content = 'turn 3 assistant' }
    Ensure-SessionTree -State $undoTreeState
    Assert-True ($undoTreeState.leaf_id -ne $compLeafBeforeTurn) 'Turn 3 did not advance leaf_id.'
    Invoke-AgentUndo -State $undoTreeState -UndoEntry @{ messages = $beforeTurnMsgs; writes = @() }
    Assert-True ($undoTreeState.leaf_id -eq $compLeafBeforeTurn) "Invoke-AgentUndo did not restore leaf_id to compaction leaf ($compLeafBeforeTurn vs $($undoTreeState.leaf_id))."

    # Task 7: Invoke-AgentUndo restores tree_entries when $UndoEntry includes tree_entries (rolling back an auto-compaction turn leaves no dangling compaction entry).
    $beforeAutoCompactMsgs = @($undoTreeState.messages)
    $beforeAutoCompactLeaf = [string]$undoTreeState.leaf_id
    $beforeAutoCompactTree = @($undoTreeState.tree_entries)
    $undoTreeState.messages += @(
        @{ role = 'user'; content = 'extra turn user' },
        @{ role = 'assistant'; content = 'extra turn assistant' }
    )
    $null = Invoke-AgentCompact -State $undoTreeState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -KeepRecent 2
    Assert-True (@($undoTreeState.tree_entries).Count -gt $beforeAutoCompactTree.Count) 'Expected auto-compaction to append tree entries.'
    Invoke-AgentUndo -State $undoTreeState -UndoEntry @{ messages = $beforeAutoCompactMsgs; leaf_id = $beforeAutoCompactLeaf; tree_entries = $beforeAutoCompactTree; writes = @() }
    Assert-True (@($undoTreeState.tree_entries).Count -eq $beforeAutoCompactTree.Count -and $undoTreeState.leaf_id -eq $beforeAutoCompactLeaf) 'Invoke-AgentUndo did not restore tree_entries after auto-compaction rollback.'

    # 2. Read-AgentSession on a reused $State resets tree_entries so repeated reads do not duplicate branch_entry records.
    $reusedReadState = @{ tree_entries = @() }
    $null = Read-AgentSession -SessionFile $treeSessionFile -State $reusedReadState
    $firstBranchCount = @($reusedReadState.tree_entries).Count
    $null = Read-AgentSession -SessionFile $treeSessionFile -State $reusedReadState
    Assert-True ($firstBranchCount -gt 0 -and @($reusedReadState.tree_entries).Count -eq $firstBranchCount) 'Read-AgentSession duplicated tree_entries on reused State hashtable.'

    # 3. Invoke-SessionFork deep-clones messages, tool_calls, tree_entries, and todos so mutating fork does not mutate parent.
    $forkParentState = @{
        session_id = 'sess-fork-parent'
        workspace = $workspacePath
        model = 'test-model'
        todos = @(@{ content = 'Original Todo'; status = 'pending' })
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'run tool' },
            @{ role = 'assistant'; content = ''; tool_calls = @(@{ id = 'tc_fork'; type = 'function'; function = @{ name = 'list_files'; arguments = '{"path":"."}' } }) },
            @{ role = 'tool'; tool_call_id = 'tc_fork'; content = '{"entries":[]}' },
            @{ role = 'assistant'; content = 'original reply' }
        )
    }
    Ensure-SessionTree -State $forkParentState
    $forkCloneRes = Invoke-SessionFork -State $forkParentState -SessionDir $treeSessionDir -NewName 'Isolated Fork'
    $forkCloneRes.state.messages[1].content = 'mutated in fork'
    $forkCloneRes.state.messages[2].tool_calls[0].function.arguments = '{"path":"mutated"}'
    $forkCloneRes.state.tree_entries[0].content = 'mutated tree entry'
    Assert-True (@($forkCloneRes.state.todos).Count -eq 1 -and $forkCloneRes.state.todos[0].content -eq 'Original Todo') 'Invoke-SessionFork did not copy todos into forkState.'
    $forkCloneRes.state.todos[0].status = 'completed'
    Assert-True ($forkParentState.messages[1].content -eq 'run tool' -and $forkParentState.messages[2].tool_calls[0].function.arguments -eq '{"path":"."}' -and $forkParentState.tree_entries[0].content -eq 'run tool' -and $forkParentState.todos[0].status -eq 'pending') 'Mutating forked state mutated parent state in memory.'

    # 4. Export-AgentSessionHtml skips [Capability State Change] and labels compaction summaries as COMPACTION SUMMARY.
    $htmlFilterState = @{
        session_id = 'sess-html-filter'
        workspace = $workspacePath
        model = 'test-model'
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ id = 'e0005'; entry_type = 'compaction'; role = 'user'; content = "[Compacted Conversation Summary]`n## Goal`nShip fix" },
            @{ role = 'user'; content = "[Capability State Change]`nPermission mode is now Ask." },
            @{ id = 'e0006'; role = 'user'; content = 'Real user prompt' }
        )
    }
    $filteredHtmlPath = Join-Path $testRoot 'filtered-export.html'
    $null = Export-AgentSessionHtml -State $htmlFilterState -OutputPath $filteredHtmlPath
    $filteredHtml = Get-Content -LiteralPath $filteredHtmlPath -Raw -Encoding UTF8
    Assert-True (-not $filteredHtml.Contains('[Capability State Change]')) 'Export-AgentSessionHtml included ephemeral [Capability State Change] message.'
    Assert-True ($filteredHtml.Contains('COMPACTION SUMMARY')) 'Export-AgentSessionHtml did not render COMPACTION SUMMARY header for compaction message.'

    # 5. Get-SoulContext / Get-MemoryContext XML-escape source attributes, and Build-SystemPrompt validates SYSTEM.md / APPEND_SYSTEM.md size and container/reparse attributes.
    $ampCfgDir = Join-Path $testRoot 'cfg&special'
    New-Item -ItemType Directory -Path $ampCfgDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $ampCfgDir 'SOUL.md') -Value 'Soul with amp path.' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $ampCfgDir 'MEMORY.md') -Value 'Memory with amp path.' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $ampCfgDir 'SYSTEM.md') -Value ('S' * 300000) -Encoding UTF8
    $soulXml = Get-SoulContext -Root '' -ConfigDir $ampCfgDir
    $memXml = Get-MemoryContext -Root '' -ConfigDir $ampCfgDir
    Assert-True ($soulXml.Contains('cfg&amp;special') -and $memXml.Contains('cfg&amp;special')) 'Get-SoulContext or Get-MemoryContext did not XML-escape source path.'
    $sysIgnoreOversized = Build-SystemPrompt -Root $workspacePath -ConfigDir $ampCfgDir
    Assert-True ($sysIgnoreOversized.Contains('You are Shellossus')) 'Build-SystemPrompt did not ignore oversized SYSTEM.md (>256KB).'

    # 6. @file truncation notices (>300 lines and >20000 chars) and skipping nonexistent or binary @file tokens.
    $longLines = @(1..350 | ForEach-Object { "line-$_" }) -join "`n"
    Set-AgentUtf8Content -LiteralPath (Join-Path $workspacePath 'long.txt') -Value $longLines
    $expandedLong = Expand-UserPrompt -Root $workspacePath -Prompt 'Inspect @long.txt'
    Assert-True ($expandedLong.Contains('<file path="long.txt">') -and $expandedLong.Contains('line-300') -and (-not $expandedLong.Contains('line-301')) -and $expandedLong.Contains('[... truncated at 300 lines / 20000 chars; use read_file with start_line to read more ...]')) 'Expand-UserPrompt did not truncate >300-line @file at line 300 with truncation notice.'

    Set-AgentUtf8Content -LiteralPath (Join-Path $workspacePath 'wide.txt') -Value ('W' * 25000)
    $expandedWide = Expand-UserPrompt -Root $workspacePath -Prompt 'Inspect @wide.txt'
    Assert-True ($expandedWide.Contains('<file path="wide.txt">') -and $expandedWide.Contains(('W' * 20000) + "`n[... truncated at 300 lines / 20000 chars; use read_file with start_line to read more ...]") -and (-not $expandedWide.Contains('W' * 20001))) 'Expand-UserPrompt did not truncate >20000-char @file at 20000 chars with truncation notice.'

    Set-AgentUtf8Content -LiteralPath (Join-Path $workspacePath 'bin.dat') -Value "abc`0def"
    $expandedSkipped = Expand-UserPrompt -Root $workspacePath -Prompt 'Check @nonexistent.txt and @bin.dat'
    Assert-True ($expandedSkipped -eq 'Check @nonexistent.txt and @bin.dat' -and (-not $expandedSkipped.Contains('<file'))) 'Expand-UserPrompt attached nonexistent or binary @file.'

    # A repeated @file that resolves to the same path attaches once. Distinct files still attach. The user text keeps every @ token.
    Set-AgentUtf8Content -LiteralPath (Join-Path $workspacePath 'a.txt') -Value 'alpha'
    Set-AgentUtf8Content -LiteralPath (Join-Path $workspacePath 'b.txt') -Value 'beta'
    $expandedRepeat = Expand-UserPrompt -Root $workspacePath -Prompt '@a.txt @a.txt'
    $repeatFileCount = @($expandedRepeat -split '<file', 0, 'SimpleMatch').Count - 1
    Assert-True ($repeatFileCount -eq 1) "Prompt @a.txt @a.txt yielded $repeatFileCount <file blocks."
    Assert-True ($expandedRepeat.StartsWith('@a.txt @a.txt')) 'Expand-UserPrompt removed a repeated @ token from the user text.'
    $expandedAlias = Expand-UserPrompt -Root $workspacePath -Prompt '@a.txt @./a.txt'
    $aliasFileCount = @($expandedAlias -split '<file', 0, 'SimpleMatch').Count - 1
    Assert-True ($aliasFileCount -eq 1) "Prompt @a.txt @./a.txt yielded $aliasFileCount <file blocks."
    Assert-True ($expandedAlias.StartsWith('@a.txt @./a.txt')) 'Expand-UserPrompt removed an alias @ token from the user text.'
    $expandedDistinct = Expand-UserPrompt -Root $workspacePath -Prompt '@a.txt @b.txt'
    $distinctFileCount = @($expandedDistinct -split '<file', 0, 'SimpleMatch').Count - 1
    Assert-True ($distinctFileCount -eq 2) "Prompt @a.txt @b.txt yielded $distinctFileCount <file blocks."

    Set-AgentUtf8Content -LiteralPath (Join-Path $workspacePath 'two words.txt') -Value 'quoted-test'
    foreach ($quoted in @('@"two words.txt"', '"@two words.txt"', "@'two words.txt'", "'@two words.txt'")) {
        $question = "Read $quoted, then @a.txt."
        $result = Expand-UserPrompt -Root $workspacePath -Prompt $question
        Assert-True ($result.StartsWith($question) -and $result.Contains('<file path="two words.txt">') -and $result.Contains('quoted-test') -and $result.Contains('<file path="a.txt">')) "Failed to expand $quoted followed by another file."
    }
    $explicitOnly = Expand-UserPrompt -Root $workspacePath -Prompt 'Template @"two words.txt" @b.txt' -AttachmentSource '/review "@two words.txt" @"./two words.txt" @".env"'
    Assert-True ((@($explicitOnly -split '<file').Count -eq 2) -and $explicitOnly.Contains('quoted-test')) 'Quoted references bypassed deduplication, protected paths or the original prompt boundary.'
    foreach ($literal in @('@"two words.txt', 'x@"two words.txt"', '"@two words.txt"suffix', 'Do not attach "words @a.txt here"', '@"../two words.txt"', '@"."')) {
        Assert-True ((Expand-UserPrompt -Root $workspacePath -Prompt $literal) -ceq $literal) "Unexpected attachment from $literal"
    }

    # 7. Expand-UserPrompt, Resolve-SkillCommand, and Resolve-AgentRoleCommand escape XML special characters in attributes.
    $xmlSpecialFileName = "a&b'c.txt"
    Set-AgentUtf8Content -LiteralPath (Join-Path $workspacePath $xmlSpecialFileName) -Value 'xml-attr-test'
    $expandedXmlSpecial = Expand-UserPrompt -Root $workspacePath -Prompt "Check @$xmlSpecialFileName"
    Assert-True ($expandedXmlSpecial.Contains('<file path="a&amp;b&apos;c.txt">') -and $expandedXmlSpecial.Contains('xml-attr-test')) 'Expand-UserPrompt did not escape XML special characters (&, '') in @file path attribute.'

    $xmlSkillDir = Join-Path $dotH "skills\dir&'xml"
    New-Item -ItemType Directory -Path $xmlSkillDir -Force | Out-Null
    $xmlSkillFile = Join-Path $xmlSkillDir 'SKILL.md'
    Set-AgentUtf8Content -LiteralPath $xmlSkillFile -Value "---`nname: xml-skill`ndescription: XML escape skill`n---`nSkill body."
    $null = Get-SkillsCatalog -Root $workspacePath -ConfigDir $globalCfgDir
    $script:SkillsByName['xml-skill'].name = "xml&'skill"
    $resolvedXmlSkill = Resolve-SkillCommand -Root $workspacePath -ConfigDir $globalCfgDir -InputText '/skill:xml-skill'
    Assert-True ($resolvedXmlSkill.Contains('name="xml&amp;&apos;skill"') -and $resolvedXmlSkill.Contains('dir&amp;&apos;xml/SKILL.md"')) 'Resolve-SkillCommand did not escape XML special characters in name and path attributes.'

    $null = Get-AgentRolesCatalog -Root $workspacePath -ConfigDir $globalCfgDir
    $script:AgentRolesByName['xml-role'] = @{
        name = "role&'name"
        permission = "Read&'Only"
        description = 'XML escape role'
        system_prompt = 'Role body.'
        tools = @()
        model = ''
        builtin = $false
    }
    $resolvedXmlRole = Resolve-AgentRoleCommand -Root $workspacePath -ConfigDir $globalCfgDir -InputText '/agent:xml-role'
    Assert-True ($resolvedXmlRole.Contains('<agent_role name="role&amp;&apos;name" permission="Read&amp;&apos;Only">') -and $resolvedXmlRole.Contains('Role body.')) 'Resolve-AgentRoleCommand did not escape XML special characters in name and permission attributes.'

    # A skill file whose ancestor is a reparse point is omitted. The same file via its real directory still loads.
    $reparseSkillOutside = Join-Path $testRoot 'reparse-skill-outside'
    $reparseSkillLink = Join-Path $testRoot 'reparse-skill-link'
    $ancestorSkillDir = Join-Path $reparseSkillOutside 'skills\ancestor-skill'
    $ancestorRoleDir = Join-Path $reparseSkillOutside 'agents'
    New-Item -ItemType Directory -Path $ancestorSkillDir, $ancestorRoleDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $ancestorSkillDir 'SKILL.md') -Value "---`nname: ancestor-skill`ndescription: Skip when an ancestor is a reparse point`n---`nDo not catalog through a junction." -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $ancestorRoleDir 'ancestor-role.md') -Value "---`nname: ancestor-role`ndescription: Skip when an ancestor is a reparse point`npermission: ReadOnly`n---`nDo not catalog through a junction." -Encoding UTF8
    $ancestorJunctionCreated = $false
    try {
        New-Item -ItemType Junction -Path $reparseSkillLink -Target $reparseSkillOutside -ErrorAction Stop | Out-Null
        $ancestorJunctionItem = Get-Item -LiteralPath $reparseSkillLink -Force -ErrorAction Stop
        if ($ancestorJunctionItem.LinkType -eq 'Junction' -or (($ancestorJunctionItem.Attributes -band 1024) -ne 0 -and $ancestorJunctionItem.LinkType -eq 'Junction')) {
            $ancestorJunctionCreated = $true
        }
    }
    catch {
        $ancestorJunctionCreated = $false
    }
    if ($ancestorJunctionCreated) {
        try {
            $linkedSkills = Get-SkillsCatalog -Root $reparseSkillLink -ConfigDir ''
            Assert-True ((-not $script:SkillsByName.ContainsKey('ancestor-skill')) -and ($linkedSkills -notlike '*ancestor-skill*')) 'Get-SkillsCatalog listed a skill whose ancestor is a reparse point.'
            $linkedRoles = Get-AgentRolesCatalog -Root $reparseSkillLink -ConfigDir ''
            Assert-True ((-not $script:AgentRolesByName.ContainsKey('ancestor-role')) -and ($linkedRoles -notlike '*ancestor-role*')) 'Get-AgentRolesCatalog listed a role whose ancestor is a reparse point.'
            $realSkills = Get-SkillsCatalog -Root $reparseSkillOutside -ConfigDir ''
            Assert-True ($script:SkillsByName.ContainsKey('ancestor-skill') -and ($realSkills -like '*ancestor-skill*')) 'Get-SkillsCatalog skipped a skill with no reparse ancestor.'
            $realRoles = Get-AgentRolesCatalog -Root $reparseSkillOutside -ConfigDir ''
            Assert-True ($script:AgentRolesByName.ContainsKey('ancestor-role') -and ($realRoles -like '*ancestor-role*')) 'Get-AgentRolesCatalog skipped a role with no reparse ancestor.'
        }
        finally {
            if (Test-Path -LiteralPath $reparseSkillLink) {
                (Get-Item -LiteralPath $reparseSkillLink -Force).Delete()
            }
            $null = Get-SkillsCatalog -Root $workspacePath -ConfigDir $globalCfgDir
            $null = Get-AgentRolesCatalog -Root $workspacePath -ConfigDir $globalCfgDir
        }
    }
    elseif ($env:OS -eq 'Windows_NT') {
        throw 'Junction creation failed on Windows. This assertion must not be skipped in the Windows CI job.'
    }

    # Registered skill keys use forward slashes. A backslash relative path resolves only with -AllowRegisteredSkill.
    $backslashSkillDir = Join-Path $testRoot 'backslash-skill'
    New-Item -ItemType Directory -Path $backslashSkillDir -Force | Out-Null
    $backslashSkillFile = Join-Path $backslashSkillDir 'SKILL.md'
    Set-Content -LiteralPath $backslashSkillFile -Value "---`nname: demo`ndescription: Backslash skill key`n---`nOutside body." -Encoding UTF8
    $backslashSkillFull = (Get-Item -LiteralPath $backslashSkillFile -Force).FullName
    $hadDemoSkillKey = $script:RegisteredSkills.ContainsKey('skills/demo/SKILL.md')
    $priorDemoSkill = $null
    if ($hadDemoSkillKey) { $priorDemoSkill = $script:RegisteredSkills['skills/demo/SKILL.md'] }
    $script:RegisteredSkills['skills/demo/SKILL.md'] = $backslashSkillFull
    try {
        $unswitched = $null
        $unswitchedThrew = $false
        try {
            $unswitched = Resolve-AgentPath -Root $workspacePath -RelativePath 'skills\demo\SKILL.md'
        }
        catch {
            $unswitchedThrew = $true
        }
        $stayedInside = $false
        if ($unswitchedThrew) {
            $stayedInside = $true
        }
        elseif ($unswitched) {
            $stayedInside = ($unswitched -ne $backslashSkillFull) -and (Test-AgentPathWithinRoot -RootPath $workspacePath -TargetPath $unswitched)
        }
        Assert-True $stayedInside 'A backslash skill path escaped the workspace without -AllowRegisteredSkill.'
        $resolvedBackslash = $null
        $backslashThrew = $false
        $backslashMessage = ''
        try {
            $resolvedBackslash = Resolve-AgentPath -Root $workspacePath -RelativePath 'skills\demo\SKILL.md' -AllowRegisteredSkill
        }
        catch {
            $backslashThrew = $true
            $backslashMessage = $_.Exception.Message
        }
        Assert-True ((-not $backslashThrew) -and ($resolvedBackslash -eq $backslashSkillFull)) "Resolve-AgentPath did not resolve a registered skill path that uses backslashes. $backslashMessage"
    }
    finally {
        if ($hadDemoSkillKey) { $script:RegisteredSkills['skills/demo/SKILL.md'] = $priorDemoSkill }
        else { [void]$script:RegisteredSkills.Remove('skills/demo/SKILL.md') }
    }

    # Bounded reader: the same full path is kept once, a 9000-character soul truncates, and a reparse candidate is skipped.
    $boundedDupDir = Join-Path $testRoot 'bounded-dup'
    New-Item -ItemType Directory -Path $boundedDupDir -Force | Out-Null
    $boundedDupSoul = Join-Path $boundedDupDir 'SOUL.md'
    Set-AgentUtf8Content -LiteralPath $boundedDupSoul -Value 'dup-soul-body'
    $boundedDupDirect = Get-BoundedTextFiles -Paths @($boundedDupSoul, $boundedDupSoul) -Tag 'soul'
    $boundedDupDirectCount = @($boundedDupDirect -split '<soul ', 0, 'SimpleMatch').Count - 1
    Assert-True (($boundedDupDirectCount -eq 1) -and $boundedDupDirect.Contains('dup-soul-body')) "A repeated soul path yielded $boundedDupDirectCount blocks."
    $boundedDupCaller = Get-SoulContext -Root $boundedDupDir -ConfigDir $boundedDupDir
    $boundedDupCallerCount = @($boundedDupCaller -split '<soul ', 0, 'SimpleMatch').Count - 1
    Assert-True ($boundedDupCallerCount -eq 1) "Get-SoulContext repeated the soul file shared by root and config dir ($boundedDupCallerCount blocks)."

    $boundedTruncDir = Join-Path $testRoot 'bounded-trunc'
    New-Item -ItemType Directory -Path $boundedTruncDir -Force | Out-Null
    Set-AgentUtf8Content -LiteralPath (Join-Path $boundedTruncDir 'SOUL.md') -Value ('Z' * 9000)
    $boundedTruncSoul = Get-SoulContext -Root $boundedTruncDir -ConfigDir ''
    Assert-True ($boundedTruncSoul.Contains(('Z' * 8000) + "`n...(truncated)") -and $boundedTruncSoul.Contains('</soul>')) 'A 9000-character soul was not truncated with ...(truncated).'
    Assert-True (-not $boundedTruncSoul.Contains('Z' * 8001)) 'Soul truncation kept more than 8000 characters.'

    if ($env:OS -eq 'Windows_NT') {
        $junctionReal = Join-Path $testRoot 'bounded-junction-real'
        $junctionLink = Join-Path $testRoot 'bounded-junction-link'
        New-Item -ItemType Directory -Path $junctionReal -Force | Out-Null
        Set-AgentUtf8Content -LiteralPath (Join-Path $junctionReal 'SOUL.md') -Value 'junction-only-soul'
        $junctionCreated = $false
        try {
            New-Item -ItemType Junction -Path $junctionLink -Target $junctionReal -ErrorAction Stop | Out-Null
            $junctionItem = Get-Item -LiteralPath $junctionLink -Force -ErrorAction Stop
            if (($junctionItem.LinkType -eq 'Junction') -or (($junctionItem.Attributes -band 1024) -ne 0)) {
                $junctionCreated = $true
            }
        }
        catch {
            $junctionCreated = $false
        }
        if (-not $junctionCreated) {
            throw 'Junction creation failed on Windows. This assertion must not be skipped in the Windows CI job.'
        }
        try {
            $junctionSoul = Get-SoulContext -Root $junctionLink -ConfigDir ''
            Assert-True ((-not $junctionSoul) -or (-not $junctionSoul.Contains('junction-only-soul'))) 'A soul behind a junction was loaded.'
            $junctionRealSoul = Get-SoulContext -Root $junctionReal -ConfigDir ''
            Assert-True ($junctionRealSoul.Contains('junction-only-soul')) 'SOUL.md without a reparse ancestor was skipped.'
            $junctionBoth = Get-BoundedTextFiles -Paths @((Join-Path $junctionReal 'SOUL.md'), (Join-Path $junctionLink 'SOUL.md')) -Tag 'soul'
            $junctionCount = @($junctionBoth -split '<soul ', 0, 'SimpleMatch').Count - 1
            Assert-True ($junctionCount -eq 1) "Junction candidate was repeated ($junctionCount soul blocks)."
        }
        finally {
            if (Test-Path -LiteralPath $junctionLink) {
                (Get-Item -LiteralPath $junctionLink -Force).Delete()
            }
        }
    }
    else {
        $symlinkTarget = Join-Path $testRoot 'bounded-symlink-target.md'
        $symlinkRoot = Join-Path $testRoot 'bounded-symlink-root'
        New-Item -ItemType Directory -Path $symlinkRoot -Force | Out-Null
        Set-AgentUtf8Content -LiteralPath $symlinkTarget -Value 'reparse-only-soul'
        $symlinkPath = Join-Path $symlinkRoot 'SOUL.md'
        try {
            New-Item -ItemType SymbolicLink -Path $symlinkPath -Target $symlinkTarget -ErrorAction Stop | Out-Null
        }
        catch {
            throw 'File symlink creation failed. A file symlink is the reparse candidate on this OS.'
        }
        $symlinkItem = Get-Item -LiteralPath $symlinkPath -Force -ErrorAction Stop
        if (($symlinkItem.Attributes -band 1024) -eq 0) {
            throw 'File symlink was not a reparse point.'
        }
        try {
            $symlinkSoul = Get-SoulContext -Root $symlinkRoot -ConfigDir ''
            Assert-True ((-not $symlinkSoul) -or (-not $symlinkSoul.Contains('reparse-only-soul'))) 'A symlinked soul candidate was loaded.'
            $symlinkBoth = Get-BoundedTextFiles -Paths @($symlinkTarget, $symlinkPath) -Tag 'soul'
            $symlinkCount = @($symlinkBoth -split '<soul ', 0, 'SimpleMatch').Count - 1
            Assert-True (($symlinkCount -eq 1) -and $symlinkBoth.Contains('reparse-only-soul')) "Symlink candidate was not skipped ($symlinkCount soul blocks)."
            Assert-True ((Get-Content -LiteralPath $symlinkTarget -Raw -Encoding UTF8) -ceq 'reparse-only-soul') 'Reading the symlink candidate changed its target.'
        }
        finally {
            if (Test-Path -LiteralPath $symlinkPath) {
                (Get-Item -LiteralPath $symlinkPath -Force).Delete()
            }
        }
    }

    # Files under the user config directory stay eligible. They are not sent through the workspace boundary.
    $globalWs = Join-Path $testRoot 'bounded-global-ws'
    $globalCfg = Join-Path (Join-Path $testRoot 'bounded-global-home') '.shellossus'
    New-Item -ItemType Directory -Path $globalWs, $globalCfg -Force | Out-Null
    Set-AgentUtf8Content -LiteralPath (Join-Path $globalCfg 'SOUL.md') -Value 'global-soul-eligible'
    Set-AgentUtf8Content -LiteralPath (Join-Path $globalCfg 'MEMORY.md') -Value 'global-memory-eligible'
    Set-AgentUtf8Content -LiteralPath (Join-Path $globalCfg 'AGENTS.md') -Value 'global-agents-eligible'
    Set-AgentUtf8Content -LiteralPath (Join-Path $globalCfg 'SYSTEM.md') -Value 'global-system-eligible'
    Set-AgentUtf8Content -LiteralPath (Join-Path $globalCfg 'APPEND_SYSTEM.md') -Value 'global-append-eligible'
    $globalSoulPath = Join-Path $globalCfg 'SOUL.md'
    Assert-True (-not (Test-AgentPathWithinRoot -RootPath $globalWs -TargetPath $globalSoulPath)) 'Config-dir soul fixture was inside the workspace.'
    $globalPrompt = Build-SystemPrompt -Root $globalWs -ConfigDir $globalCfg
    Assert-True ($globalPrompt.Contains('global-system-eligible') -and $globalPrompt.Contains('global-append-eligible') -and $globalPrompt.Contains('global-soul-eligible') -and $globalPrompt.Contains('<soul source=') -and $globalPrompt.Contains('global-memory-eligible') -and $globalPrompt.Contains('global-agents-eligible') -and $globalPrompt.Contains('Project instructions from ')) 'A user config directory outside the workspace was dropped.'

    $longSysRoot = Join-Path $testRoot 'bounded-long-sys'
    $longSysCfg = Join-Path $testRoot 'bounded-long-sys-cfg'
    New-Item -ItemType Directory -Path (Join-Path $longSysRoot '.shellossus'), $longSysCfg -Force | Out-Null
    Set-AgentUtf8Content -LiteralPath (Join-Path $longSysRoot '.shellossus/SYSTEM.md') -Value ('Q' * 9000)
    Set-AgentUtf8Content -LiteralPath (Join-Path $longSysCfg 'SYSTEM.md') -Value 'SECOND-SYSTEM-BODY'
    $longSysPrompt = Build-SystemPrompt -Root $longSysRoot -ConfigDir $longSysCfg
    Assert-True ($longSysPrompt.StartsWith('Q' * 9000) -and (-not $longSysPrompt.Contains('...(truncated)')) -and (-not $longSysPrompt.Contains('SECOND-SYSTEM-BODY')) -and (-not $longSysPrompt.Contains('Project instructions from ')) -and (-not $longSysPrompt.Contains('You are Shellossus'))) 'SYSTEM.md changed shape, truncated at 8000 chars, or lost first-file precedence.'

    $longAppendRoot = Join-Path $testRoot 'bounded-long-append'
    $longAppendCfg = Join-Path $testRoot 'bounded-long-append-cfg'
    New-Item -ItemType Directory -Path (Join-Path $longAppendRoot '.shellossus'), $longAppendCfg -Force | Out-Null
    Set-AgentUtf8Content -LiteralPath (Join-Path $longAppendCfg 'APPEND_SYSTEM.md') -Value ('A' * 9000)
    Set-AgentUtf8Content -LiteralPath (Join-Path $longAppendRoot '.shellossus/APPEND_SYSTEM.md') -Value 'APPEND-SECOND-BODY'
    $longAppendPrompt = Build-SystemPrompt -Root $longAppendRoot -ConfigDir $longAppendCfg
    $longAppendAt = $longAppendPrompt.IndexOf('A' * 9000)
    $longAppendSecond = $longAppendPrompt.IndexOf('APPEND-SECOND-BODY')
    Assert-True ($longAppendPrompt.Contains('You are Shellossus') -and ($longAppendAt -ge 0) -and ($longAppendSecond -gt $longAppendAt) -and (-not $longAppendPrompt.Contains('...(truncated)')) -and (-not $longAppendPrompt.Contains('Project instructions from '))) 'APPEND_SYSTEM.md changed shape or truncated at 8000 chars.'

    $agentsShape = Get-AgentsContext -Root $workspacePath -ConfigDir ''
    Assert-True ($agentsShape.Contains('Project instructions from ') -and $agentsShape.Contains('Always use snake_case.')) 'AGENTS.md prose shape changed.'

    $script:bannerLines = @()
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
        $text = ($Object | ForEach-Object { [string]$_ }) -join ' '
        $script:bannerLines += $text
    }
    try {
        Write-TuiStartupBanner -RootPath $workspacePath -ConfigDir $globalCfgDir -Model 'banner-model'
    }
    finally {
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
    }
    $bannerText = Strip-AnsiCodes -Text ($script:bannerLines -join "`n")
    $bannerSoulAt = $bannerText.IndexOf('SOUL.md')
    $bannerMemoryAt = $bannerText.IndexOf('MEMORY.md')
    $bannerAgentsAt = $bannerText.IndexOf('AGENTS.md')
    Assert-True (($bannerSoulAt -ge 0) -and ($bannerMemoryAt -gt $bannerSoulAt) -and ($bannerAgentsAt -gt $bannerMemoryAt)) 'Startup banner no longer names SOUL.md, MEMORY.md, and AGENTS.md.'

    # Regression (Task 2): Find-CompactionCutPoint must never return a tool message index even when recent messages end with tool results.
    $toolTailMsgs = @(
        @{ role = 'system'; content = 'sys' },
        @{ role = 'user'; content = 'u1' },
        @{ role = 'assistant'; content = ''; tool_calls = @(@{ id = 'c1'; function = @{ name = 'read_file'; arguments = '{}' } }) },
        @{ role = 'tool'; tool_call_id = 'c1'; content = 'r1' },
        @{ role = 'tool'; tool_call_id = 'c2'; content = 'r2' },
        @{ role = 'tool'; tool_call_id = 'c3'; content = 'r3' }
    )
    $cutRes = Find-CompactionCutPoint -Messages $toolTailMsgs -StartIndex 1 -KeepRecent 2
    Assert-True ($toolTailMsgs[$cutRes.cut_index].role -ne 'tool') "Expected non-tool cut_index, got $($cutRes.cut_index) with role=$($toolTailMsgs[$cutRes.cut_index].role)."
    Assert-True ($cutRes.cut_index -eq 2) "Expected cut_index=2 (assistant with tool_calls), got $($cutRes.cut_index)."
    $cutResStart2 = Find-CompactionCutPoint -Messages $toolTailMsgs -StartIndex 2 -KeepRecent 2
    Assert-True ($toolTailMsgs[$cutResStart2.cut_index].role -ne 'tool' -and $cutResStart2.cut_index -eq 2) "Expected cut_index=2 when StartIndex=2, got $($cutResStart2.cut_index)."

    # Regression (Task 13): Invoke-ReplNewSessionCommand, Invoke-SessionResume, and Invoke-SessionFork reset counters/caches and respect -NoSession.
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
    }
    try {
        $dirtyState13 = @{
            session_id = 'sess-dirty'
            workspace = $workspacePath
            model = 'old-model'
            messages = @(
                @{ role = 'system'; content = 'sys' },
                @{ role = 'user'; content = 'hello' },
                @{ role = 'assistant'; content = 'world' }
            )
            usage_input_tokens = 500
            usage_output_tokens = 250
            last_prompt_tokens = 400
            last_prompt_chars = 1600
            scoped_instr_cache = @{ 'sub/AGENTS.md' = $true }
            step_limit_reached = $true
            loop_detected = $true
            repeated_tool = 'read_file'
            last_diagnostics = @{ step = 3 }
            diagnostics_log = @(@{ step = 3 })
            last_failed_question = 'failed-q'
        }
        $forkDir13 = Join-Path $testRoot 'fork-nosess-13'
        New-Item -ItemType Directory -Path $forkDir13 -Force | Out-Null
        $forkNoSessRes = Invoke-SessionFork -State $dirtyState13 -SessionDir $forkDir13 -NoSession
        Assert-True ($forkNoSessRes.session_file -eq '' -and @(Get-ChildItem -LiteralPath $forkDir13).Count -eq 0) 'Invoke-SessionFork -NoSession must not write a session file.'
        Assert-True ($forkNoSessRes.state.usage_input_tokens -eq 0 -and $forkNoSessRes.state.usage_output_tokens -eq 0 -and $forkNoSessRes.state.last_prompt_tokens -eq 0 -and $forkNoSessRes.state.scoped_instr_cache.Count -eq 0) 'Invoke-SessionFork did not initialize token counters and scoped_instr_cache.'

        $savedSess13 = Join-Path $forkDir13 'saved-13.jsonl'
        Save-AgentSession -SessionFile $savedSess13 -State $dirtyState13 -Workspace $workspacePath -Model 'resumed-model-13' -SessionId 'sess-saved-13'
        $dirtyState13.usage_input_tokens = 999
        $dirtyState13.usage_output_tokens = 888
        $dirtyState13.scoped_instr_cache = @{ 'stale' = $true }
        $script:ActiveSessionFile = 'stale-session-file'
        Invoke-SessionResume -SessionFile $savedSess13 -State $dirtyState13 -CurrentWorkspace $workspacePath | Out-Null
        Assert-True ($dirtyState13.usage_input_tokens -eq 0 -and $dirtyState13.usage_output_tokens -eq 0 -and $dirtyState13.scoped_instr_cache.Count -eq 0) 'Invoke-SessionResume did not reset usage_input_tokens, usage_output_tokens, and scoped_instr_cache.'
        Assert-True ($null -eq $dirtyState13.last_diagnostics -and $dirtyState13.diagnostics_log.Count -eq 0 -and $null -eq $dirtyState13.repeated_tool) 'Resume carried diagnostics or repeated tool state over from the old session.'
        Assert-True ($script:ActiveSessionId -eq 'sess-saved-13' -and $script:ActiveModelId -eq 'resumed-model-13' -and $script:ActiveSessionFile -eq $savedSess13) 'Invoke-SessionResume did not sync ActiveSessionId, ActiveSessionFile, and ActiveModelId.'

        $dirtyState13.usage_input_tokens = 777
        $dirtyState13.usage_output_tokens = 666
        $dirtyState13.last_prompt_tokens = 555
        $dirtyState13.last_prompt_chars = 2220
        $dirtyState13.scoped_instr_cache = @{ 'stale2' = $true }
        $dirtyState13.step_limit_reached = $true
        $dirtyState13.loop_detected = $true
        $dirtyState13.last_failed_question = 'failed-q2'
        $dirtyState13.repeated_tool = 'grep_files'
        $dirtyState13.last_diagnostics = @{ step = 2 }
        $dirtyState13.diagnostics_log = @(@{ step = 2 })
        $null = Invoke-ReplNewSessionCommand -State $dirtyState13 -RootPath $workspacePath -ConfigDir '' -Model 'new-model-13' -SessionDir $forkDir13 -NoSession
        Assert-True ($dirtyState13.usage_input_tokens -eq 0 -and $dirtyState13.usage_output_tokens -eq 0 -and $dirtyState13.last_prompt_tokens -eq 0 -and $dirtyState13.last_prompt_chars -eq 0 -and $dirtyState13.scoped_instr_cache.Count -eq 0 -and (-not $dirtyState13.step_limit_reached) -and (-not $dirtyState13.loop_detected) -and $dirtyState13.last_failed_question -eq '') 'Invoke-ReplNewSessionCommand did not reset all per-session counters/flags/caches.'
        Assert-True ($null -eq $dirtyState13.last_diagnostics -and $dirtyState13.diagnostics_log.Count -eq 0 -and $null -eq $dirtyState13.repeated_tool) '/new carried diagnostics or repeated tool state over from the old session.'
    }
    finally {
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
    }

    # Regression (Task 16): Resolve-PromptTemplate rejects binary/oversized templates, and Expand-UserPrompt checks NUL byte before 20000-char truncation.
    $tplDir16 = Join-Path $workspacePath '.shellossus/prompts'
    New-Item -ItemType Directory -Path $tplDir16 -Force | Out-Null
    $binTplFile = Join-Path $tplDir16 'bintpl.md'
    Set-Content -LiteralPath $binTplFile -Value ("Hello " + [char]0 + " world") -Encoding Ascii -NoNewline
    Assert-True ($null -eq (Resolve-PromptTemplate -Root $workspacePath -ConfigDir '' -InputText '/bintpl')) 'Resolve-PromptTemplate should reject template containing NUL byte.'
    Remove-Item -LiteralPath $binTplFile -Force -ErrorAction SilentlyContinue

    $lateNullFile = Join-Path $workspacePath 'late-null.bin'
    $lateNullText = ('A' * 20050) + [char]0 + 'tail'
    Set-Content -LiteralPath $lateNullFile -Value $lateNullText -Encoding Ascii -NoNewline
    $expandedLateNull = Expand-UserPrompt -Root $workspacePath -Prompt 'check @late-null.bin'
    Assert-True ($expandedLateNull -notlike '*<file path="late-null.bin">*') 'Expand-UserPrompt should reject @file with NUL byte after 20000 chars.'
    Remove-Item -LiteralPath $lateNullFile -Force -ErrorAction SilentlyContinue

    # Regression (Task 17): Build-BranchContextMessages attaches child compaction entry of LeafId even when an older compaction exists earlier on the branch.
    $twoCompState = @{
        messages = @(@{ role = 'system'; content = 'sys' })
        tree_entries = @(
            @{ id = 'e1'; parent_id = $null; entry_type = 'message'; role = 'user'; content = 'u1' },
            @{ id = 'e2'; parent_id = 'e1'; entry_type = 'message'; role = 'assistant'; content = 'a1' },
            @{ id = 'c1'; parent_id = 'e2'; entry_type = 'compaction'; role = 'user'; content = '[Compacted Conversation Summary] First summary'; first_kept_entry_id = 'e2' },
            @{ id = 'e3'; parent_id = 'c1'; entry_type = 'message'; role = 'user'; content = 'u2' },
            @{ id = 'e4'; parent_id = 'e3'; entry_type = 'message'; role = 'assistant'; content = 'a2' },
            @{ id = 'c2'; parent_id = 'e4'; entry_type = 'compaction'; role = 'user'; content = '[Compacted Conversation Summary] Second summary'; first_kept_entry_id = 'e4' }
        )
        leaf_id = 'c2'
    }
    $rebuiltTwoComp = @(Build-BranchContextMessages -State $twoCompState -LeafId 'e4')
    Assert-True ($rebuiltTwoComp[1].content -like '*Second summary*') 'Build-BranchContextMessages should attach child compaction c2 of LeafId e4 even when older compaction c1 is on the path.'

    # Regression (Task 18): Get-SkillsCatalog and Get-AgentRolesCatalog only parse metadata from YAML frontmatter, ignoring body lines.
    $fmRoot18 = Join-Path $testRoot 'fm-catalog-18'
    $fmSkillDir18 = Join-Path $fmRoot18 '.shellossus/skills/real-skill'
    $fmRoleDir18 = Join-Path $fmRoot18 '.shellossus/agents'
    New-Item -ItemType Directory -Path $fmSkillDir18, $fmRoleDir18 -Force | Out-Null
    $skillMd18 = @"
---
name: frontmatter-skill
description: Real skill description
---
Body instructions:
name: body-spoofed-skill
description: Body spoofed description
disable-model-invocation: true
"@
    Set-AgentUtf8Content -LiteralPath (Join-Path $fmSkillDir18 'SKILL.md') -Value $skillMd18
    $roleMd18 = @"
---
name: frontmatter-role
description: Real role description
---
Body instructions:
name: body-spoofed-role
permission: ReadOnly
tools: list_files
"@
    Set-AgentUtf8Content -LiteralPath (Join-Path $fmRoleDir18 'custom.md') -Value $roleMd18
    $skillsCat18 = Get-SkillsCatalog -Root $fmRoot18 -ConfigDir ''
    Assert-True ($script:SkillsByName.ContainsKey('frontmatter-skill') -and (-not $script:SkillsByName.ContainsKey('body-spoofed-skill'))) 'Get-SkillsCatalog matched name: in Markdown body instead of frontmatter.'
    Assert-True ($script:SkillsByName['frontmatter-skill'].description -ceq 'Real skill description' -and (-not $script:SkillsByName['frontmatter-skill'].disable_model_invocation)) 'Get-SkillsCatalog matched description or disable-model-invocation in Markdown body.'
    Assert-True ($skillsCat18.Contains('frontmatter-skill')) 'Skill with body disable-model-invocation: true should remain in catalog.'

    $rolesCat18 = Get-AgentRolesCatalog -Root $fmRoot18 -ConfigDir ''
    Assert-True ($script:AgentRolesByName.ContainsKey('frontmatter-role') -and (-not $script:AgentRolesByName.ContainsKey('body-spoofed-role'))) 'Get-AgentRolesCatalog matched name: in Markdown body instead of frontmatter.'
    Assert-True ($script:AgentRolesByName['frontmatter-role'].permission -ceq 'inherit' -and @($script:AgentRolesByName['frontmatter-role'].tools).Count -eq 0) 'Get-AgentRolesCatalog matched permission: or tools: in Markdown body.'
    Assert-True ($rolesCat18.Contains('frontmatter-role')) 'Get-AgentRolesCatalog output did not contain frontmatter-role.'

    # Task 6: after a successful resume, reread AGENTS.md, SOUL.md, and MEMORY.md from disk.
    $task6Ws = Join-Path $testRoot 'task6-workspace'
    $task6Cfg = Split-Path -Path ([string]$script:AgentConfigPath) -Parent
    New-Item -ItemType Directory -Path $task6Ws -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $task6Ws 'AGENTS.md') -Value 'TASK6-OLD-AGENTS' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $task6Ws 'SOUL.md') -Value 'TASK6-OLD-SOUL' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $task6Ws 'MEMORY.md') -Value 'TASK6-OLD-MEMORY' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $task6Cfg 'AGENTS.md') -Value 'TASK6-OLD-CONFIG-AGENTS' -Encoding UTF8
    $task6SessDir = Join-Path $testRoot 'task6-sessions'
    $task6SessFile = Join-Path $task6SessDir 'task6.jsonl'
    $task6Saved = @{
        messages = @(
            @{ role = 'system'; content = 'STALE TASK6-OLD-AGENTS TASK6-OLD-SOUL TASK6-OLD-MEMORY TASK6-OLD-CONFIG-AGENTS' },
            @{ role = 'user'; content = 'TASK6-USER-KEEP' },
            @{ role = 'assistant'; content = 'TASK6-ASSISTANT-KEEP' }
        )
    }
    Save-AgentSession -SessionFile $task6SessFile -State $task6Saved -Workspace $task6Ws -Model 'task6-model' -SessionId 'sess-task6'
    Set-Content -LiteralPath (Join-Path $task6Ws 'AGENTS.md') -Value 'TASK6-NEW-AGENTS' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $task6Ws 'SOUL.md') -Value 'TASK6-NEW-SOUL' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $task6Ws 'MEMORY.md') -Value 'TASK6-NEW-MEMORY' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $task6Cfg 'AGENTS.md') -Value 'TASK6-NEW-CONFIG-AGENTS' -Encoding UTF8
    $script:AgentPermission = 'Ask'
    $task6Live = @{
        messages = @(
            @{ role = 'system'; content = 'TASK6-LIVE-SYSTEM' },
            @{ role = 'user'; content = 'TASK6-LIVE-USER' }
        )
    }
    Invoke-SessionResume -SessionFile $task6SessFile -State $task6Live -CurrentWorkspace $task6Ws | Out-Null
    $task6Sys = [string]$task6Live.messages[0].content
    Assert-True ($task6Sys.Contains('TASK6-NEW-AGENTS') -and $task6Sys.Contains('TASK6-NEW-SOUL') -and $task6Sys.Contains('TASK6-NEW-MEMORY') -and $task6Sys.Contains('TASK6-NEW-CONFIG-AGENTS')) 'Resume did not load current AGENTS.md, SOUL.md, and MEMORY.md into the system message.'
    Assert-True ((-not $task6Sys.Contains('TASK6-OLD-AGENTS')) -and (-not $task6Sys.Contains('TASK6-OLD-SOUL')) -and (-not $task6Sys.Contains('TASK6-OLD-MEMORY')) -and (-not $task6Sys.Contains('TASK6-OLD-CONFIG-AGENTS'))) 'Resume kept a stale copy of AGENTS.md, SOUL.md, or MEMORY.md as the system prompt.'
    $task6Users = @($task6Live.messages | Where-Object { $_.role -eq 'user' -and [string]$_.content -eq 'TASK6-USER-KEEP' })
    $task6Asst = @($task6Live.messages | Where-Object { $_.role -eq 'assistant' -and [string]$_.content -eq 'TASK6-ASSISTANT-KEEP' })
    Assert-True ($task6Users.Count -eq 1 -and $task6Asst.Count -eq 1) 'Resume dropped the saved user or assistant message.'
    $task6LiveLeft = @($task6Live.messages | Where-Object { [string]$_.content -eq 'TASK6-LIVE-USER' })
    Assert-True ($task6LiveLeft.Count -eq 0) 'Resume kept the pre-load live user message.'
    Assert-True ($task6Sys.Contains('Permission mode: Ask.')) 'Resume system prompt is missing the current capabilities permission.'

    # A resume that fails before load must leave the current system message alone.
    $task6OtherWs = Join-Path $testRoot 'task6-other-ws'
    New-Item -ItemType Directory -Path $task6OtherWs -Force | Out-Null
    $task6ForeignFile = Join-Path $task6SessDir 'foreign.jsonl'
    $task6Foreign = @{
        messages = @(
            @{ role = 'system'; content = 'TASK6-FOREIGN-SYSTEM' },
            @{ role = 'user'; content = 'TASK6-FOREIGN-USER' }
        )
    }
    Save-AgentSession -SessionFile $task6ForeignFile -State $task6Foreign -Workspace $task6OtherWs -Model 'task6-model' -SessionId 'sess-task6-foreign'
    $task6FailState = @{
        messages = @(
            @{ role = 'system'; content = 'TASK6-CURRENT-SYSTEM' },
            @{ role = 'user'; content = 'TASK6-CURRENT-USER' }
        )
    }
    $task6FailThrew = $false
    try {
        Invoke-SessionResume -SessionFile $task6ForeignFile -State $task6FailState -CurrentWorkspace $task6Ws | Out-Null
    }
    catch {
        if ($_.Exception.Message -like '*different workspace*') { $task6FailThrew = $true }
    }
    Assert-True $task6FailThrew 'Resume of a different workspace should fail before load.'
    Assert-True (([string]$task6FailState.messages[0].content -eq 'TASK6-CURRENT-SYSTEM') -and ([string]$task6FailState.messages[1].content -eq 'TASK6-CURRENT-USER')) 'Failed resume replaced the current system message.'

    # A loaded transcript with no system message must not gain a freshly built one.
    $task6NoSysWs = Join-Path $testRoot 'task6-nosys-workspace'
    New-Item -ItemType Directory -Path $task6NoSysWs -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $task6NoSysWs 'AGENTS.md') -Value 'TASK6-NOSYS-AGENTS' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $task6NoSysWs 'SOUL.md') -Value 'TASK6-NOSYS-SOUL' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $task6NoSysWs 'MEMORY.md') -Value 'TASK6-NOSYS-MEMORY' -Encoding UTF8
    $task6NoSysFile = Join-Path $task6SessDir 'nosys.jsonl'
    $task6NoSysSaved = @{
        messages = @(
            @{ role = 'user'; content = 'TASK6-NOSYS-USER' },
            @{ role = 'assistant'; content = 'TASK6-NOSYS-ASSISTANT' }
        )
    }
    Save-AgentSession -SessionFile $task6NoSysFile -State $task6NoSysSaved -Workspace $task6NoSysWs -Model 'task6-model' -SessionId 'sess-task6-nosys'
    $task6NoSysState = @{ messages = @() }
    Invoke-SessionResume -SessionFile $task6NoSysFile -State $task6NoSysState -CurrentWorkspace $task6NoSysWs | Out-Null
    $task6NoSysJoined = (@($task6NoSysState.messages | ForEach-Object { [string]$_.content }) -join "`n")
    Assert-True ((-not $task6NoSysJoined.Contains('TASK6-NOSYS-AGENTS')) -and (-not $task6NoSysJoined.Contains('TASK6-NOSYS-SOUL')) -and (-not $task6NoSysJoined.Contains('TASK6-NOSYS-MEMORY'))) 'Resume invented a system prompt for a transcript that had no system message.'
    $task6NoSysUsers = @($task6NoSysState.messages | Where-Object { $_.role -eq 'user' -and [string]$_.content -eq 'TASK6-NOSYS-USER' })
    $task6NoSysAsst = @($task6NoSysState.messages | Where-Object { $_.role -eq 'assistant' -and [string]$_.content -eq 'TASK6-NOSYS-ASSISTANT' })
    Assert-True ($task6NoSysUsers.Count -eq 1 -and $task6NoSysAsst.Count -eq 1) 'Resume of a transcript without a system message dropped user or assistant text.'
    Remove-Item -LiteralPath (Join-Path $task6Cfg 'AGENTS.md') -Force -ErrorAction SilentlyContinue

    # Task 12: an exact catalog role named coder is used before the coder-to-craft alias.
    $task12CoderWs = Join-Path $testRoot 'task12-coder-ws'
    $task12CoderDir = Join-Path $task12CoderWs 'agents'
    New-Item -ItemType Directory -Path $task12CoderDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $task12CoderDir 'coder.md') -Value "---`nname: coder`ndescription: Custom coder role`n---`nTASK12_CUSTOM_CODER_PROMPT" -Encoding UTF8
    $task12SavedRoles = $script:AgentRolesByName
    $task12SavedPerm = $script:AgentPermission
    $task12SavedMode = $script:OutputMode
    $task12SavedDepth = $script:SubagentDepth
    $task12SavedTools = $script:EnabledTools
    $task12SavedNoTools = $script:NoTools
    $task12SavedState = $script:ActiveState
    $script:AgentRolesByName = @{}
    $script:AgentPermission = 'Ask'
    $script:OutputMode = 'text'
    $script:SubagentDepth = 0
    $script:EnabledTools = @()
    $script:NoTools = $false
    $script:ActiveState = $null
    $script:task12CoderSys = ''
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $task12Req = $Body | ConvertFrom-Json
        foreach ($task12Msg in @($task12Req.messages)) {
            if ($task12Msg.role -eq 'system') { $script:task12CoderSys = [string]$task12Msg.content }
        }
        $task12Resp = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'custom coder finished' } }) } | ConvertTo-Json -Depth 10 -Compress
        Set-Content -LiteralPath $OutFile -Value $task12Resp -Encoding UTF8 -NoNewline
    }
    try {
        $task12Res = Invoke-AgentTool -Root $task12CoderWs -Call @{
            id = 'task12-coder'
            function = @{ name = 'run_agent'; arguments = '{"role":"coder","prompt":"Use the custom coder role"}' }
        } | ConvertFrom-Json
        Assert-True ($task12Res.status -eq 'completed' -and $task12Res.role -eq 'coder') "run_agent role=coder status=$($task12Res.status) role=$($task12Res.role) output=$($task12Res.output)"
        Assert-True ($script:task12CoderSys.Contains('[Subagent Role: coder]') -and $script:task12CoderSys.Contains('TASK12_CUSTOM_CODER_PROMPT')) 'run_agent role=coder did not use the custom coder prompt.'
        Assert-True (-not $script:task12CoderSys.Contains('You are a Shellossus craft subagent.')) 'run_agent role=coder used the builtin craft prompt.'
        $task12Trimmed = Resolve-AgentRole -Name ' Coder ' -Root $task12CoderWs -ConfigDir ''
        Assert-True ($task12Trimmed.name -eq 'coder' -and $task12Trimmed.system_prompt.Contains('TASK12_CUSTOM_CODER_PROMPT')) 'Trimmed exact role name was not matched before the coder alias.'
        $task12Cmd = Resolve-AgentRoleCommand -Root $task12CoderWs -ConfigDir '' -InputText '/agent:coder'
        Assert-True ($task12Cmd -and $task12Cmd.Contains('<agent_role name="coder"') -and $task12Cmd.Contains('TASK12_CUSTOM_CODER_PROMPT') -and -not $task12Cmd.Contains('You are a Shellossus craft subagent.')) '/agent:coder did not use the exact custom role.'
    }
    finally {
        Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
        $script:AgentRolesByName = $task12SavedRoles
        $script:AgentPermission = $task12SavedPerm
        $script:OutputMode = $task12SavedMode
        $script:SubagentDepth = $task12SavedDepth
        $script:EnabledTools = $task12SavedTools
        $script:NoTools = $task12SavedNoTools
        $script:ActiveState = $task12SavedState
    }

    # Task 12: with no custom coder role, coder still resolves to builtin craft and the other aliases stay.
    $task12AliasWs = Join-Path $testRoot 'task12-alias-ws'
    New-Item -ItemType Directory -Path $task12AliasWs -Force | Out-Null
    $script:AgentRolesByName = @{}
    $task12CoderAlias = Resolve-AgentRole -Name 'coder' -Root $task12AliasWs -ConfigDir ''
    Assert-True ($task12CoderAlias.name -eq 'craft' -and $task12CoderAlias.builtin -and $task12CoderAlias.system_prompt.Contains('You are a Shellossus craft subagent.')) 'role=coder did not resolve to builtin craft when no custom coder role exists.'
    Assert-True ((Resolve-AgentRole -Name 'worker' -Root $task12AliasWs).name -eq 'craft' -and (Resolve-AgentRole -Name 'builder' -Root $task12AliasWs).name -eq 'craft' -and (Resolve-AgentRole -Name 'self' -Root $task12AliasWs).name -eq 'craft' -and (Resolve-AgentRole -Name 'default' -Root $task12AliasWs).name -eq 'craft') 'Craft aliases were removed.'
    Assert-True ((Resolve-AgentRole -Name 'scout' -Root $task12AliasWs).name -eq 'recon' -and (Resolve-AgentRole -Name 'explore' -Root $task12AliasWs).name -eq 'recon' -and (Resolve-AgentRole -Name 'reviewer' -Root $task12AliasWs).name -eq 'audit' -and (Resolve-AgentRole -Name 'auditor' -Root $task12AliasWs).name -eq 'audit') 'Recon or audit aliases were removed.'
    $task12LateCoderDir = Join-Path $task12AliasWs 'agents'
    New-Item -ItemType Directory -Path $task12LateCoderDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $task12LateCoderDir 'coder.md') -Value "---`nname: coder`ndescription: Late custom coder`n---`nTASK12_LATE_CODER_PROMPT" -Encoding UTF8
    $task12LateCoder = Resolve-AgentRole -Name 'coder' -Root $task12AliasWs -ConfigDir ''
    Assert-True ($task12LateCoder.name -eq 'coder' -and $task12LateCoder.system_prompt.Contains('TASK12_LATE_CODER_PROMPT') -and -not $task12LateCoder.builtin) 'A coder.md added after the catalog was cached still resolved to craft.'

    # Task 12: a role file added after the catalog was loaded is found on the next resolve.
    # The third resolve uses that refresh and does not reread.
    $task12LateWs = Join-Path $testRoot 'task12-late-ws'
    $task12LateDir = Join-Path $task12LateWs 'agents'
    New-Item -ItemType Directory -Path $task12LateDir -Force | Out-Null
    $script:AgentRolesByName = @{}
    $task12FirstResolve = Resolve-AgentRole -Name 'craft' -Root $task12LateWs -ConfigDir ''
    Assert-True ($task12FirstResolve.name -eq 'craft' -and -not $script:AgentRolesByName.ContainsKey('late-role')) 'Catalog preload did not keep the builtin craft role.'
    Set-Content -LiteralPath (Join-Path $task12LateDir 'late-role.md') -Value "---`nname: late-role`ndescription: Added after catalog load`n---`nLATE_ROLE_V1" -Encoding UTF8
    $task12SecondResolve = Resolve-AgentRole -Name 'late-role' -Root $task12LateWs -ConfigDir ''
    Assert-True ($task12SecondResolve.name -eq 'late-role' -and $task12SecondResolve.system_prompt -eq 'LATE_ROLE_V1') 'A role file added after the catalog was loaded was not found on the next resolve.'
    Set-Content -LiteralPath (Join-Path $task12LateDir 'late-role.md') -Value "---`nname: late-role`ndescription: Added after catalog load`n---`nLATE_ROLE_V2" -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $task12LateDir 'later-role.md') -Value "---`nname: later-role`ndescription: Second late role`n---`nLATER_ROLE_BODY" -Encoding UTF8
    $task12ThirdResolve = Resolve-AgentRole -Name 'late-role' -Root $task12LateWs -ConfigDir ''
    Assert-True ($task12ThirdResolve.system_prompt -eq 'LATE_ROLE_V1' -and -not $script:AgentRolesByName.ContainsKey('later-role')) 'The third resolve reread the catalog after the refresh.'
    $task12Later = Resolve-AgentRole -Name 'later-role' -Root $task12LateWs -ConfigDir ''
    Assert-True ($task12Later.name -eq 'later-role' -and $task12Later.system_prompt -eq 'LATER_ROLE_BODY' -and $script:AgentRolesByName['late-role'].system_prompt -eq 'LATE_ROLE_V2') 'A later miss did not reread the catalog once.'
    $task12UnknownThrew = $false
    $task12UnknownErr = ''
    try {
        $null = Resolve-AgentRole -Name 'missing-role' -Root $task12LateWs -ConfigDir ''
    }
    catch {
        $task12UnknownThrew = $true
        $task12UnknownErr = [string]$_.Exception.Message
    }
    Assert-True ($task12UnknownThrew -and ($task12UnknownErr -like "Unknown agent role 'missing-role'*")) "Unknown role error changed: $task12UnknownErr"

    # Invoke-CompactionBatch forwards configured $script:RequestTimeoutSec to Invoke-AgentHttpRequest and Invoke-WebRequest.
    $savedCompactTimeout = $script:RequestTimeoutSec
    $savedCompactMode = $script:OutputMode
    $script:capturedCompactTimeouts = @()
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $script:capturedCompactTimeouts += [int]$TimeoutSec
        $resp = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = "## Goal`nTest compaction timeout`n## Progress`nDone`n## Key Decisions`nNone`n## Next Steps`nNone`n## Critical Context`nNone" } }) } | ConvertTo-Json -Depth 8 -Compress
        Set-Content -LiteralPath $OutFile -Value $resp -Encoding UTF8 -NoNewline
    }
    try {
        $script:OutputMode = 'json'
        $null = Set-AgentRequestTimeout -TimeoutSpec '420'
        $compTimeoutState = @{
            session_id = 'compact-timeout'
            workspace = $workspacePath
            model = 'test-model'
            usage_input_tokens = 0
            usage_output_tokens = 0
            messages = @(
                @{ role = 'system'; content = 'sys' },
                @{ role = 'user'; content = 'Old question 1' },
                @{ role = 'assistant'; content = 'Old answer 1' },
                @{ role = 'user'; content = 'Recent question 2' },
                @{ role = 'assistant'; content = 'Recent answer 2' }
            )
        }
        $batchSummary = Invoke-CompactionBatch -State $compTimeoutState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'test-key' -SystemPrompt 'Summarize.' -UserBody 'Turn 1' -SummaryLimit 4000
        Assert-True ($batchSummary.Contains('Test compaction timeout')) 'Invoke-CompactionBatch did not return summary response.'
        $didCompact = Invoke-AgentCompact -State $compTimeoutState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'test-key' -KeepRecent 2
        Assert-True ([bool]$didCompact) 'Invoke-AgentCompact did not succeed.'
        Assert-True ($script:capturedCompactTimeouts.Count -eq 2 -and $script:capturedCompactTimeouts[0] -eq 420 -and $script:capturedCompactTimeouts[1] -eq 420) "Invoke-CompactionBatch/Invoke-AgentCompact did not pass RequestTimeoutSec=420 to Invoke-WebRequest (got: $($script:capturedCompactTimeouts -join ','))."
    }
    finally {
        Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
        Remove-Variable -Name capturedCompactTimeouts -Scope Script -ErrorAction SilentlyContinue
        $script:RequestTimeoutSec = $savedCompactTimeout
        $script:OutputMode = $savedCompactMode
    }

    # Task 7: Invoke-CompactionBatch and Invoke-AgentCompact support SSE streaming when $script:StreamRequests = $true,
    # and reject incomplete SSE compaction streams without mutating $State.messages.
    $savedCompactStream = $script:StreamRequests
    $savedCompactStreamMode = $script:OutputMode
    $script:compactStreamPayloads = @()
    $script:compactStreamAccepts = @()
    $script:compactStreamTruncate = $false
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $reqJson = $Body | ConvertFrom-Json
        $script:compactStreamPayloads += $reqJson
        $script:compactStreamAccepts += ([string]$Headers['Accept'])
        if ($script:compactStreamTruncate) {
            $truncSse = @(
                'data: {"choices":[{"index":0,"delta":{"role":"assistant","content":"## Goal\nTruncated"}}]}',
                ''
            ) -join "`n"
            Set-Content -LiteralPath $OutFile -Value $truncSse -Encoding UTF8 -NoNewline
            return
        }
        $sseSummary = @(
            ': compaction keepalive',
            'data: {"choices":[{"index":0,"delta":{"role":"assistant","content":"## Goal\nSSE "}}]}',
            '',
            'data: {"choices":[{"index":0,"delta":{"content":"compacted summary\n## Progress\nDone"}}]}',
            '',
            'data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":22,"completion_tokens":14,"total_tokens":36}}',
            '',
            'data: [DONE]'
        ) -join "`r`n"
        Set-Content -LiteralPath $OutFile -Value $sseSummary -Encoding UTF8 -NoNewline
    }
    try {
        $script:OutputMode = 'json'
        $script:StreamRequests = $true
        $sseCompState = @{
            session_id = 'compact-sse'
            workspace = $workspacePath
            model = 'test-model'
            usage_input_tokens = 0
            usage_output_tokens = 0
            messages = @(
                @{ role = 'system'; content = 'sys' },
                @{ role = 'user'; content = 'Turn 1 user' },
                @{ role = 'assistant'; content = 'Turn 1 assistant' },
                @{ role = 'user'; content = 'Turn 2 user' },
                @{ role = 'assistant'; content = 'Turn 2 assistant' }
            )
        }

        $script:compactStreamTruncate = $true
        $truncCompactThrew = $false
        try {
            $null = Invoke-AgentCompact -State $sseCompState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'test-key' -KeepRecent 2
        }
        catch {
            if ($_.Exception.Message -like '*Incomplete SSE stream*') { $truncCompactThrew = $true }
        }
        Assert-True ($truncCompactThrew -and $sseCompState.messages.Count -eq 5 -and $sseCompState.messages[1].content -ceq 'Turn 1 user') 'Truncated SSE compaction did not throw or mutated conversation history.'

        $script:compactStreamTruncate = $false
        $script:compactStreamPayloads = @()
        $script:compactStreamAccepts = @()
        $didSseCompact = Invoke-AgentCompact -State $sseCompState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'test-key' -KeepRecent 2
        Assert-True ([bool]$didSseCompact -and ([string]$sseCompState.messages[1].content).Contains('SSE compacted summary')) 'Invoke-AgentCompact over SSE did not assemble compacted summary.'
        Assert-True ($script:compactStreamPayloads.Count -eq 1 -and [bool]$script:compactStreamPayloads[0].stream -and $script:compactStreamPayloads[0].stream_options.include_usage -eq $true -and $script:compactStreamAccepts[0] -eq 'text/event-stream, application/json') 'Invoke-CompactionBatch did not send stream=true with stream_options.include_usage and Accept header.'
        Assert-True ($sseCompState.usage_input_tokens -eq 22 -and $sseCompState.usage_output_tokens -eq 14) "SSE compaction did not record usage tokens: in=$($sseCompState.usage_input_tokens), out=$($sseCompState.usage_output_tokens)"

        # Verify automatic 400 fallback when a strict gateway rejects stream_options during SSE compaction.
        $savedCompInclUsage = $script:StreamIncludeUsageSupported
        $script:compactStreamRejectOpts = $true
        $script:compactStreamPayloads = @()
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $pObj = $Body | ConvertFrom-Json
            $script:compactStreamPayloads += $pObj
            if ($script:compactStreamRejectOpts -and $null -ne $pObj.stream_options) {
                throw "Response status code does not indicate success: 400 (Bad Request). (Unknown parameter: 'stream_options')"
            }
            $sseFallback = @(
                'data: {"choices":[{"index":0,"delta":{"content":"## Goal\nFallback summary"},"finish_reason":"stop"}]}',
                '',
                'data: [DONE]'
            ) -join "`n"
            Set-Content -LiteralPath $OutFile -Value $sseFallback -Encoding UTF8 -NoNewline
        }
        try {
            $script:StreamIncludeUsageSupported = $true
            $fbState = @{
                session_id = 'sse-compact-fb'
                workspace = $workspacePath
                model = 'test-model'
                usage_input_tokens = 0
                usage_output_tokens = 0
                messages = @(
                    @{ role = 'system'; content = 'sys' },
                    @{ role = 'user'; content = 'u1' },
                    @{ role = 'assistant'; content = 'a1' },
                    @{ role = 'user'; content = 'u2' },
                    @{ role = 'assistant'; content = 'a2' }
                )
            }
            $didFbCompact = Invoke-AgentCompact -State $fbState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'test-key' -KeepRecent 2
            Assert-True ([bool]$didFbCompact -and $script:compactStreamPayloads.Count -eq 2 -and ($null -ne $script:compactStreamPayloads[0].stream_options) -and ($null -eq $script:compactStreamPayloads[1].stream_options) -and (-not $script:StreamIncludeUsageSupported)) 'Invoke-CompactionBatch did not auto-fallback when gateway rejected stream_options.'
        }
        finally {
            $script:StreamIncludeUsageSupported = $savedCompInclUsage
            Remove-Variable -Name compactStreamRejectOpts -Scope Script -ErrorAction SilentlyContinue
        }
    }
    finally {
        Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
        Remove-Variable -Name compactStreamPayloads, compactStreamAccepts, compactStreamTruncate -Scope Script -ErrorAction SilentlyContinue
        $script:StreamRequests = $savedCompactStream
        $script:OutputMode = $savedCompactStreamMode
    }

    # Regression: -NoPromptTemplates only disables .shellossus/prompts/*.md templates, not /skill: or /agent: commands; -NoSkills blocks /skill: even when cached.
    $savedNoPromptTpl = $script:NoPromptTemplates
    $savedNoSkills = $script:NoSkills
    try {
        $script:NoSkills = $false
        $script:NoPromptTemplates = $true
        $null = Get-SkillsCatalog -Root $workspacePath -ConfigDir $globalCfgDir
        $blockedTpl = Resolve-PromptTemplate -Root $workspacePath -ConfigDir $globalCfgDir -InputText '/review @hello.txt'
        $allowedSkill = Resolve-PromptTemplate -Root $workspacePath -ConfigDir $globalCfgDir -InputText '/skill:sql-tuning orders_table'
        $allowedAgent = Resolve-PromptTemplate -Root $workspacePath -ConfigDir $globalCfgDir -InputText '/agent:recon "check files"'
        Assert-True ($null -eq $blockedTpl) '-NoPromptTemplates did not disable prompt template expansion.'
        Assert-True ($null -ne $allowedSkill -and $allowedSkill.Contains('<skill name="sql-tuning"')) '-NoPromptTemplates unexpectedly disabled /skill:<name>.'
        Assert-True ($null -ne $allowedAgent -and $allowedAgent.Contains('<agent_role name="recon"')) '-NoPromptTemplates unexpectedly disabled /agent:<role>.'
        $script:NoSkills = $true
        $blockedSkill = Resolve-PromptTemplate -Root $workspacePath -ConfigDir $globalCfgDir -InputText '/skill:sql-tuning orders_table'
        Assert-True ($null -eq $blockedSkill) '-NoSkills did not disable cached /skill:<name>.'
    }
    finally {
        $script:NoPromptTemplates = $savedNoPromptTpl
        $script:NoSkills = $savedNoSkills
    }
}
finally {
    Remove-TestEnvironment -Env $envData
}
