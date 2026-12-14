$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\TestHelpers.ps1"

$envData = New-TestEnvironment
$testRoot = $envData.TestRoot
$workspacePath = $envData.Workspace

try {
    $globalCfgDir = Join-Path $testRoot 'global-cfg'
    Set-Content -LiteralPath (Join-Path $workspacePath 'AGENTS.md') -Value 'Always use snake_case.' -Encoding UTF8
    $dotH = Join-Path $workspacePath '.shellossus'
    $skillFolder = Join-Path $dotH 'skills\sql-tuning'
    $promptFolder = Join-Path $dotH 'prompts'
    New-Item -ItemType Directory -Path $skillFolder -Force | Out-Null
    New-Item -ItemType Directory -Path $promptFolder -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $dotH 'APPEND_SYSTEM.md') -Value 'Prefer CTEs over subqueries.' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $skillFolder 'SKILL.md') -Value "---`nname: sql-tuning`ndescription: Optimize heavy SQL queries`n---`nCheck indexes." -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $promptFolder 'review.md') -Value 'Review carefully: $ARGUMENTS' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $workspacePath 'hello.txt') -Value 'hello' -Encoding UTF8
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
}
finally {
    Remove-TestEnvironment -Env $envData
}
