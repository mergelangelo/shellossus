$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\TestHelpers.ps1"

$envData = New-TestEnvironment
$testRoot = $envData.TestRoot
$workspacePath = $envData.Workspace

try {
    . "$PSScriptRoot\..\helpers\ToolInput.ps1"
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
}
finally {
    Remove-TestEnvironment -Env $envData
}
