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
