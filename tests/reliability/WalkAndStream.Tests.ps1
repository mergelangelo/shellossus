param([switch]$ConstrainedLanguage)
. "$PSScriptRoot\..\helpers\ReliabilitySetup.ps1"
try {
    # Task 5: Cached walk budget replay (Constraint A) & mid-turn TOCTOU security re-verification (Constraint C).
    & {
        $t5RelRoot = Join-Path $workspacePath 't5-rel-walk'
        $t5IgnoredDir = Join-Path $t5RelRoot 'ignored-dir'
        $t5Nested = Join-Path $t5RelRoot 'z-nested'
        New-Item -ItemType Directory -Path $t5RelRoot, $t5IgnoredDir, $t5Nested -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $t5RelRoot '.gitignore') -Value "ignored-dir/`nignored.log" -Encoding Ascii
        Set-Content -LiteralPath (Join-Path $t5RelRoot 'ignored.log') -Value 't5hit' -Encoding Ascii
        Set-Content -LiteralPath (Join-Path $t5IgnoredDir 'inside.txt') -Value 't5hit' -Encoding Ascii
        Set-Content -LiteralPath (Join-Path $t5RelRoot 'a.txt') -Value 't5hit' -Encoding Ascii
        Set-Content -LiteralPath (Join-Path $t5RelRoot 'b.txt') -Value 't5hit' -Encoding Ascii
        Set-Content -LiteralPath (Join-Path $t5Nested 'c.txt') -Value 't5hit' -Encoding Ascii
        Set-Content -LiteralPath (Join-Path $t5Nested 'd.txt') -Value 't5hit' -Encoding Ascii

        $savedMaxWalk = $script:AgentMaxWalkEntries
        $savedCfgPath = $script:AgentConfigPath
        $t5SecDir = Join-Path $workspacePath 't5-sec'
        $t5SecSub = Join-Path $t5SecDir 'sub'
        $t5SecSubSaved = Join-Path $envData.TestRoot 't5-sec-sub-saved'
        $t5Outside = Join-Path $envData.TestRoot 't5-outside'
        $t5OutsideSub = Join-Path $t5Outside 'outside-sub'
        try {
            Clear-WorkspaceWalkCache
            $t5WalkItem = Get-Item -LiteralPath $t5RelRoot -Force

            # Constraint A: max_entries truncation and exact entries_visited replay across cache miss + cache hit.
            $script:AgentMaxWalkEntries = 4
            $gCap1 = Invoke-AgentGrepFiles -Root $workspacePath -Path $t5RelRoot -Item $t5WalkItem -Arguments @{ pattern = 't5hit'; literal = $true } -ToolStart (Get-Date) | ConvertFrom-Json
            $gCap2 = Invoke-AgentGrepFiles -Root $workspacePath -Path $t5RelRoot -Item $t5WalkItem -Arguments @{ pattern = 't5hit'; literal = $true } -ToolStart (Get-Date) | ConvertFrom-Json
            Assert-True ($gCap1.truncated -and $gCap1.truncation_reason -eq 'max_entries' -and (-not $gCap1.total_files_exact) -and $gCap1.entries_visited -eq 4) "Uncached max_entries walk metadata mismatch: $($gCap1 | ConvertTo-Json -Compress)"
            Assert-True ($gCap2.truncated -and $gCap2.truncation_reason -eq 'max_entries' -and (-not $gCap2.total_files_exact) -and $gCap2.entries_visited -eq 4 -and $gCap2.matches.Count -eq $gCap1.matches.Count) "Cached max_entries walk replay mismatch: $($gCap2 | ConvertTo-Json -Compress)"

            # Raising AgentMaxWalkEntries uses a distinct cache key (does not replay truncated walk) and counts ignored entries in visited.
            $script:AgentMaxWalkEntries = 50
            $gFull = Invoke-AgentGrepFiles -Root $workspacePath -Path $t5RelRoot -Item $t5WalkItem -Arguments @{ pattern = 't5hit'; literal = $true } -ToolStart (Get-Date) | ConvertFrom-Json
            Assert-True ((-not $gFull.truncated) -and $gFull.total_files_exact -and $gFull.matches.Count -eq 4 -and $gFull.entries_visited -eq 8) "Full walk ignored-entry visited count or limit cache key failed: $($gFull | ConvertTo-Json -Compress)"

            # find_files keeps streaming early-stop without descending into z-nested.
            $fStream = Invoke-AgentFindFiles -Root $workspacePath -Path $t5RelRoot -Item $t5WalkItem -Arguments @{ pattern = '*.txt'; limit = 1 } -ToolStart (Get-Date) | ConvertFrom-Json
            Assert-True ($fStream.count -eq 1 -and $fStream.truncated -and $fStream.entries_visited -lt $gFull.entries_visited) "find_files lost streaming early-stop: $($fStream | ConvertTo-Json -Compress)"

            # Constraint C: Mid-turn TOCTOU security re-verification on cached candidate paths.
            New-Item -ItemType Directory -Path $t5SecDir, $t5SecSub, $t5Outside, $t5OutsideSub -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $t5SecDir 'safe.txt') -Value 'T5_SAFE_HIT' -Encoding Ascii
            Set-Content -LiteralPath (Join-Path $t5SecDir 'swap-leaf.txt') -Value 'harmless' -Encoding Ascii
            Set-Content -LiteralPath (Join-Path $t5SecSub 'nested.txt') -Value 'harmless' -Encoding Ascii
            Set-Content -LiteralPath (Join-Path $t5SecDir 'gone.txt') -Value 'harmless' -Encoding Ascii
            Set-Content -LiteralPath (Join-Path $t5SecDir 'grow.txt') -Value 'harmless' -Encoding Ascii
            $dynCfgPath = Join-Path $t5SecDir 'dyn-cfg.txt'
            Set-Content -LiteralPath $dynCfgPath -Value 'harmless' -Encoding Ascii
            Set-Content -LiteralPath (Join-Path $t5Outside 'secret-leaf.txt') -Value 'T5_LEAK_TOKEN_LEAF' -Encoding Ascii
            Set-Content -LiteralPath (Join-Path $t5OutsideSub 'nested.txt') -Value 'T5_LEAK_TOKEN_SUBDIR' -Encoding Ascii

            Clear-WorkspaceWalkCache
            $seedRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't5-sec-seed'; function = @{ name = 'grep_files'; arguments = '{"path":"t5-sec","pattern":"T5_SAFE_HIT","literal":true}' } } | ConvertFrom-Json
            Assert-True ($seedRes.matches.Count -eq 1 -and $script:WorkspaceWalkCache.Count -gt 0) 'Failed to seed walk cache for security re-verification test.'

            # Mutate filesystem externally mid-turn WITHOUT clearing $script:WorkspaceWalkCache:
            # 1) Delete a cached file
            Remove-Item -LiteralPath (Join-Path $t5SecDir 'gone.txt') -Force
            # 2) Grow a cached file past 1MB
            Set-Content -LiteralPath (Join-Path $t5SecDir 'grow.txt') -Value (('x' * 1048600) + "`nT5_LEAK_TOKEN_OVERSIZE`n") -Encoding Ascii
            # 3) Turn a cached file into the active secret config file
            Set-Content -LiteralPath $dynCfgPath -Value 'SHELLOSSUS_API_KEY=T5_LEAK_TOKEN_SECRET' -Encoding Ascii
            $script:AgentConfigPath = Format-ConfigPath -Path $dynCfgPath
            # 4) Replace cached file and cached parent directory with symlinks pointing outside workspace
            $leafLinkCreated = $false
            $dirLinkCreated = $false
            $leafSwapPath = Join-Path $t5SecDir 'swap-leaf.txt'
            Remove-Item -LiteralPath $leafSwapPath -Force
            try {
                New-Item -ItemType SymbolicLink -Path $leafSwapPath -Target (Join-Path $t5Outside 'secret-leaf.txt') -ErrorAction Stop | Out-Null
                $leafLinkCreated = $true
            }
            catch { Write-Warning 'Symbolic link creation unavailable; leaf symlink TOCTOU check skipped.' }

            Move-Item -LiteralPath $t5SecSub -Destination $t5SecSubSaved -ErrorAction Stop
            try {
                New-Item -ItemType SymbolicLink -Path $t5SecSub -Target $t5OutsideSub -ErrorAction Stop | Out-Null
                $dirLinkCreated = $true
            }
            catch {
                Move-Item -LiteralPath $t5SecSubSaved -Destination $t5SecSub -ErrorAction SilentlyContinue
                Write-Warning 'Symbolic link creation unavailable; directory symlink TOCTOU check skipped.'
            }

            Assert-True ($script:WorkspaceWalkCache.Count -gt 0) 'Walk cache was unexpectedly cleared before TOCTOU check.'

            $litLeak = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't5-sec-lit'; function = @{ name = 'grep_files'; arguments = '{"path":"t5-sec","pattern":"T5_LEAK_TOKEN","literal":true}' } } | ConvertFrom-Json
            $rxLeak = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't5-sec-rx'; function = @{ name = 'grep_files'; arguments = '{"path":"t5-sec","pattern":"T5_LEAK_TOKEN","literal":false}' } } | ConvertFrom-Json
            $safeCheck = Invoke-AgentTool -Root $workspacePath -Call @{ id = 't5-sec-ok'; function = @{ name = 'grep_files'; arguments = '{"path":"t5-sec","pattern":"T5_SAFE_HIT","literal":true}' } } | ConvertFrom-Json

            Assert-True ((-not $litLeak.error) -and $litLeak.matches.Count -eq 0) "Literal grep_files leaked or crashed on mid-turn TOCTOU mutation: $($litLeak | ConvertTo-Json -Compress)"
            Assert-True ((-not $rxLeak.error) -and $rxLeak.matches.Count -eq 0) "Regex grep_files leaked or crashed on mid-turn TOCTOU mutation: $($rxLeak | ConvertTo-Json -Compress)"
            Assert-True ((-not $safeCheck.error) -and $safeCheck.matches.Count -eq 1 -and $safeCheck.matches[0].file -eq 'safe.txt') "Safe file search failed after mid-turn TOCTOU mutations: $($safeCheck | ConvertTo-Json -Compress)"
        }
        finally {
            $script:AgentMaxWalkEntries = $savedMaxWalk
            $script:AgentConfigPath = $savedCfgPath
            if (Test-Path -LiteralPath $t5SecSub) {
                if ($env:OS -eq 'Windows_NT') {
                    $itm = Get-Item -LiteralPath $t5SecSub -Force -ErrorAction SilentlyContinue
                    if ($itm -and ($itm.Attributes -band 1024) -ne 0) {
                        & cmd.exe /c rmdir "$t5SecSub" 2>$null | Out-Null
                    }
                }
                else {
                    Remove-Item -LiteralPath $t5SecSub -Force -Confirm:$false -ErrorAction SilentlyContinue
                }
            }
            if (Test-Path -LiteralPath $t5RelRoot) { Remove-Item -LiteralPath $t5RelRoot -Recurse -Force -ErrorAction SilentlyContinue }
            if (Test-Path -LiteralPath $t5SecDir) { Remove-Item -LiteralPath $t5SecDir -Recurse -Force -ErrorAction SilentlyContinue }
            if (Test-Path -LiteralPath $t5SecSubSaved) { Remove-Item -LiteralPath $t5SecSubSaved -Recurse -Force -ErrorAction SilentlyContinue }
            if (Test-Path -LiteralPath $t5Outside) { Remove-Item -LiteralPath $t5Outside -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }

    # Task 6: Execution context isolation across genuine PipelineStoppedException (unwinding via finally
    # while bypassing catch) and multi-step pipeline/parallel failures.
    & {
        $t6RelPerm = $script:AgentPermission
        $t6RelRev = $script:PermissionRevision
        $t6RelCmd = $script:AutoApproveCommands
        $t6RelWeb = $script:AutoApproveWeb
        $t6RelEnabled = @($script:EnabledTools)
        $t6RelExcluded = @($script:ExcludedTools)
        $t6RelNoTools = $script:NoTools
        $t6RelDepth = $script:SubagentDepth
        $t6RelModel = $script:ActiveModelId
        $t6RelEndpoint = $script:ActiveEndpoint
        $t6RelWorkspace = $script:ActiveWorkspace
        $t6RelState = $script:ActiveState
        $t6RelTodos = @(if ($null -ne $script:ActiveSessionTodos) { Copy-SessionHashtableArray -Items $script:ActiveSessionTodos } else { @() })
        $t6RelMode = $script:OutputMode
        $t6RelChildWs = Join-Path $envData.TestRoot 't6-rel-child-ws'
        New-Item -ItemType Directory -Path (Join-Path $t6RelChildWs '.shellossus/agents') -Force | Out-Null
        $t6RelChildWs = (Get-Item -LiteralPath $t6RelChildWs -Force).FullName
        Set-Content -LiteralPath (Join-Path $t6RelChildWs '.shellossus/agents/custom-ro.md') -Encoding UTF8 -Value "---`nname: custom-ro`npermission: ReadOnly`nmodel: child-override-model`ntools: read_file`n---`nInspect only."
        $script:AgentRolesByName = @{}
        try {
            $t6ParentTodoObj = @{ content = 'Parent live todo'; status = 'in_progress' }
            $t6ParentStateObj = @{
                session_id = 't6-rel-parent'
                workspace = $workspacePath
                model = 'rel-parent-model'
                messages = @(@{ role = 'system'; content = 'sys' })
            }
            $script:OutputMode = 'json'
            $script:AgentPermission = 'AutoEdit'
            $script:PermissionRevision = 11
            $script:AutoApproveCommands = $false
            $script:AutoApproveWeb = $false
            $script:EnabledTools = @('read_file', 'run_agent')
            $script:ExcludedTools = @('web_search')
            $script:NoTools = $false
            $script:SubagentDepth = 0
            $script:ActiveModelId = 'rel-parent-model'
            $script:ActiveEndpoint = 'https://parent.example.invalid/v1/chat/completions'
            $script:ActiveWorkspace = $workspacePath
            $script:ActiveState = $t6ParentStateObj
            $script:ActiveSessionTodos = @($t6ParentTodoObj)

            $t6Checks = @{ saw_child = $false }
            function Invoke-WebRequest {
                param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
                if ($script:SubagentDepth -eq 1 -and $script:ActiveModelId -ceq 'child-override-model' -and $script:ActiveWorkspace -ceq $t6RelChildWs -and $script:AgentPermission -ceq 'ReadOnly') {
                    $t6Checks.saw_child = $true
                }
                $script:ExcludedTools = @('grep_files')
                $script:AutoApproveWeb = $true
                $script:PermissionRevision = 99
                $t6ParentTodoObj.status = 'completed'
                # Emitting an object into Select-Object -First 1 throws genuine PipelineStoppedException!
                Write-Output 'pipeline-stopped-token'
                $resp = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'unreachable' } }) } | ConvertTo-Json -Depth 6 -Compress
                Set-Content -LiteralPath $OutFile -Value $resp -Encoding UTF8 -NoNewline
            }

            $stoppedToken = @(Invoke-SubagentInProcess -Root $t6RelChildWs -RoleName 'custom-ro' -TaskPrompt 'Trigger PipelineStoppedException' -MaxSteps 2 | Select-Object -First 1)
            Assert-True ($t6Checks.saw_child -and $stoppedToken.Count -eq 1 -and $stoppedToken[0] -ceq 'pipeline-stopped-token') 'Pipeline stop test did not enter child scope or did not receive pipeline-stopped-token.'
            Assert-True ($script:AgentPermission -ceq 'AutoEdit' -and $script:PermissionRevision -eq 11 -and (-not $script:AutoApproveCommands) -and (-not $script:AutoApproveWeb)) 'PipelineStoppedException leaked ReadOnly subagent permission or approval mutations.'
            Assert-True (($script:EnabledTools -join ',') -ceq 'read_file,run_agent' -and ($script:ExcludedTools -join ',') -ceq 'web_search' -and (-not $script:NoTools)) 'PipelineStoppedException leaked subagent tool filters.'
            Assert-True ($script:SubagentDepth -eq 0 -and $script:ActiveModelId -ceq 'rel-parent-model' -and $script:ActiveEndpoint -ceq 'https://parent.example.invalid/v1/chat/completions' -and $script:ActiveWorkspace -ceq $workspacePath -and $script:ActiveState -eq $t6ParentStateObj) 'PipelineStoppedException leaked ActiveModelId, ActiveEndpoint, ActiveWorkspace, ActiveState, or SubagentDepth.'
            Assert-True ($script:ActiveSessionTodos.Count -eq 1 -and $script:ActiveSessionTodos[0].content -ceq 'Parent live todo' -and $script:ActiveSessionTodos[0].status -ceq 'in_progress') 'PipelineStoppedException failed to restore deep-copied ActiveSessionTodos.'
        }
        finally {
            Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
            $script:AgentRolesByName = @{}
            if (Test-Path -LiteralPath $t6RelChildWs) { Remove-Item -LiteralPath $t6RelChildWs -Recurse -Force -ErrorAction SilentlyContinue }
            $script:AgentPermission = $t6RelPerm
            $script:PermissionRevision = $t6RelRev
            $script:AutoApproveCommands = $t6RelCmd
            $script:AutoApproveWeb = $t6RelWeb
            $script:EnabledTools = @($t6RelEnabled)
            $script:ExcludedTools = @($t6RelExcluded)
            $script:NoTools = $t6RelNoTools
            $script:SubagentDepth = $t6RelDepth
            $script:ActiveModelId = $t6RelModel
            $script:ActiveEndpoint = $t6RelEndpoint
            $script:ActiveWorkspace = $t6RelWorkspace
            $script:ActiveState = $t6RelState
            $script:ActiveSessionTodos = @($t6RelTodos)
            $script:OutputMode = $t6RelMode
        }
    }

    # Task 7: Multi-step SSE turn transaction rollback when step 1 edits a file over SSE and step 2 drops mid-stream (missing [DONE]),
    # plus background HTTP worker SHELLOSSUS_HTTP_STREAM forwarding.
    & {
        $savedT7Perm = $script:AgentPermission
        $savedT7Mode = $script:OutputMode
        $savedT7Stream = $script:StreamRequests
        $t7ModRel = 't7-sse-rollback.txt'
        $t7ModFull = Join-Path $workspacePath $t7ModRel
        Set-Content -LiteralPath $t7ModFull -Value 'original-before-sse-turn' -Encoding UTF8 -NoNewline
        $script:t7Step = 0
        $script:t7ToolCallsRun = 0
        $origT7Tool = ${function:Invoke-AgentTool}
        function Invoke-AgentTool {
            $script:t7ToolCallsRun++
            & $origT7Tool @args
        }
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $script:t7Step++
            if ($script:t7Step -eq 1) {
                $sse1 = @(
                    'data: {"choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"t7_edit_1","type":"function","function":{"name":"edit_file","arguments":"{\"path\":\"t7-sse-rollback.txt\",\"old_text\":\"original-before-sse-turn\",\"new_text\":\"mutated-in-step-1\"}"}}]}}]}',
                    '',
                    'data: {"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}',
                    '',
                    'data: [DONE]'
                ) -join "`n"
                Set-Content -LiteralPath $OutFile -Value $sse1 -Encoding UTF8 -NoNewline
                return
            }
            # Step 2 drops mid-stream with a second dangerous write_file tool_call and NO [DONE]!
            $sse2Trunc = @(
                'data: {"choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"t7_write_2","type":"function","function":{"name":"write_file","arguments":"{\"path\":\"t7-never-created.txt\",\"content\":\"bad\"}"}}]},"finish_reason":"tool_calls"}]}',
                ''
            ) -join "`n"
            Set-Content -LiteralPath $OutFile -Value $sse2Trunc -Encoding UTF8 -NoNewline
        }
        try {
            $script:AgentPermission = 'AutoEdit'
            $script:OutputMode = 'json'
            $script:StreamRequests = $true
            $t7State = @{
                session_id = 't7-sse-tx'
                workspace = $workspacePath
                model = 'test-model'
                messages = @(
                    @{ role = 'system'; content = 'sys' },
                    @{ role = 'user'; content = 'Edit file then stream drops.' }
                )
            }
            $t7Box = @{ undo_stack = @() }
            $t7Tx = Start-AgentTurnTransaction -State $t7State -UndoBox $t7Box -UndoStack @()
            $t7Threw = $false
            try {
                Invoke-AgentTurn -State $t7State -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'k' -Root $workspacePath -Steps 4
                Complete-AgentTurnTransaction -Transaction $t7Tx -DiscardUndoFrame
            }
            catch {
                if ($_.Exception.Message -like '*Incomplete SSE stream*') { $t7Threw = $true }
                $null = Undo-AgentTurnTransaction -Transaction $t7Tx -State $t7State -Reason 'turn_failed'
            }
            Assert-True ($t7Threw -and $script:t7Step -eq 2 -and $script:t7ToolCallsRun -eq 1) "Expected step 1 tool to run and step 2 truncated SSE to abort before second tool (steps=$($script:t7Step), tools=$($script:t7ToolCallsRun))."
            Assert-True (((Get-Content -LiteralPath $t7ModFull -Raw -Encoding UTF8) -ceq 'original-before-sse-turn') -and (-not (Test-Path -LiteralPath (Join-Path $workspacePath 't7-never-created.txt')))) 'Turn transaction rollback did not restore step 1 edit or allowed step 2 tool on truncated SSE.'
            Assert-True ($t7State.messages.Count -eq 2) 'Turn transaction rollback did not restore pre-turn messages after truncated SSE.'

            # Verify Invoke-AgentHttpRequest -ForceBackgroundWorker forwards SHELLOSSUS_HTTP_STREAM='1' when StreamRequests=$true.
            $script:capturedBgStreamEnv = ''
            & {
                function Start-Process {
                    param($FilePath, $ArgumentList, $RedirectStandardOutput, $RedirectStandardError, [switch]$NoNewWindow, [switch]$PassThru, $ErrorAction)
                    $script:capturedBgStreamEnv = [string]$env:SHELLOSSUS_HTTP_STREAM
                    Set-Content -LiteralPath $env:SHELLOSSUS_HTTP_OUT -Value "data: {`"choices`":[{`"index`":0,`"delta`":{`"content`":`"bg-sse`"},`"finish_reason`":`"stop`"}]}`n`ndata: [DONE]`n" -Encoding UTF8 -NoNewline
                    return @{ HasExited = $true; Id = 999996; ExitCode = 0 }
                }
                $bgTmp = New-AgentTempFile
                try {
                    $script:StreamRequests = $true
                    Invoke-AgentHttpRequest -Uri 'https://example.invalid/v1/chat/completions' -ApiKey 'k' -Body '{"stream":true}' -OutFile $bgTmp.FullName -ForceBackgroundWorker
                    $bgParsed = Read-AgentApiResponse -Path $bgTmp.FullName
                    Assert-True ($script:capturedBgStreamEnv -ceq '1' -and $bgParsed.choices[0].message.content -ceq 'bg-sse') "Background HTTP worker did not receive SHELLOSSUS_HTTP_STREAM='1' or failed SSE parse."
                }
                finally {
                    Remove-Item -LiteralPath $bgTmp.FullName -Force -ErrorAction SilentlyContinue
                }
            }
        }
        finally {
            Set-Item Function:\Invoke-AgentTool -Value $origT7Tool
            Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $t7ModFull -Force -ErrorAction SilentlyContinue
            Remove-Variable -Name t7Step, t7ToolCallsRun, capturedBgStreamEnv -Scope Script -ErrorAction SilentlyContinue
            $script:AgentPermission = $savedT7Perm
            $script:OutputMode = $savedT7Mode
            $script:StreamRequests = $savedT7Stream
        }
    }
}
finally {
    . "$PSScriptRoot\..\helpers\ReliabilityCleanup.ps1"
}
