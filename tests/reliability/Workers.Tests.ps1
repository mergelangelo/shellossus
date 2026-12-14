param([switch]$ConstrainedLanguage)
. "$PSScriptRoot\..\helpers\ReliabilitySetup.ps1"
try {
    # Exercise the real agent loop with a transport mock that deliberately
    # requests a forbidden write, not just the displayed list of tools.
    $roleDir = Join-Path $workspacePath '.shellossus/agents'
    New-Item -ItemType Directory -Path $roleDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $roleDir 'writer-only.md') -Encoding UTF8 -Value "---`nname: writer-only`ntools: write_file`n---`nWrite files."
    Set-Content -LiteralPath (Join-Path $roleDir 'reader.md') -Encoding UTF8 -Value "---`nname: reader`ntools: read, grep*`n---`nRead files."
    $script:AgentRolesByName = @{}
    $script:EnabledTools = @('read_file', 'run_agent')
    $script:policyStep = 0
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $req = $Body | ConvertFrom-Json
        Assert-True (@($req.tools).Count -eq 0) 'Empty subagent intersection exposed tools.'
        $script:policyStep++
        if ($script:policyStep -eq 1) {
            $reply = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{ tool_calls = @(@{ id = 'denied'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"forbidden.txt","content":"must not exist"}' } }) } }) }
        }
        else {
            $toolResult = $req.messages[-1].content | ConvertFrom-Json
            Assert-True ($toolResult.error -like '*disabled*') 'A hidden tool could still execute.'
            $reply = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'write denied' } }) }
        }
        $reply | ConvertTo-Json -Depth 15 -Compress | Set-Content -LiteralPath $OutFile -Encoding UTF8
    }
    try {
        $res = Invoke-AgentTool -Root $workspacePath -Call @{ function = @{ name = 'run_agent'; arguments = '{"role":"writer-only","prompt":"Try a write"}' } } | ConvertFrom-Json
        Assert-True ($res.status -eq 'completed' -and $res.output -eq 'write denied') 'Subagent restriction regression failed.'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $workspacePath 'forbidden.txt'))) 'Subagent bypassed the parent tool allowlist.'
        Assert-True (-not $script:NoTools -and ($script:EnabledTools -join ',') -eq 'read_file,run_agent') 'Subagent did not restore parent filters.'
    }
    finally { Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue }

    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        Assert-True ($Headers.Authorization -ceq 'Bearer failure-fixture-key') 'The failing subagent lost its explicit credential.'
        throw 'Injected subagent transport failure.'
    }
    try {
        $res = Invoke-AgentTool -Root $workspacePath -ApiKey 'failure-fixture-key' -Call @{ function = @{ name = 'run_agent'; arguments = '{"role":"writer-only","prompt":"Fail the request"}' } } | ConvertFrom-Json
        Assert-True ($res.error -like '*Injected subagent transport failure*') 'Failed subagent request did not propagate its error.'
        Assert-True (-not (Get-Variable -Name ActiveApiKey -Scope Script -ErrorAction SilentlyContinue)) 'A failed library turn retained its credential in script scope.'
        Assert-True (-not $script:NoTools -and $script:AgentPermission -eq 'AutoEdit' -and $script:SubagentDepth -eq 0 -and ($script:EnabledTools -join ',') -eq 'read_file,run_agent') 'Failed subagent leaked restricted state into the parent.'
    }
    finally { Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue }

    # Model-authored task text stays literal even when it names an existing file.
    Set-AgentUtf8Content -LiteralPath (Join-Path $workspacePath 'model-only.txt') -Value 'private attachment marker'
    & {
        $receivedTasks = @{ prompts = @() }
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $request = $Body | ConvertFrom-Json
            $task = [string]$request.messages[-1].content
            $receivedTasks.prompts += $task
            Assert-True (@($request.tools).Count -eq 0) 'Attachment fixture unexpectedly exposed a file tool.'
            $replyText = if ($task -eq 'Generate a reference') { 'generated @model-only.txt' } else { 'done' }
            @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = $replyText } }) } |
                ConvertTo-Json -Depth 10 -Compress | Set-Content -LiteralPath $OutFile -Encoding UTF8 -NoNewline
        }
        foreach ($arguments in @(
            '{"role":"writer-only","prompt":"Inspect @model-only.txt"}'
            '{"parallel":[{"role":"writer-only","prompt":"Parallel @model-only.txt"}]}'
            '{"pipeline":[{"role":"writer-only","prompt":"Generate a reference"},{"role":"writer-only","prompt":"Use {previous} and $PREVIOUS"}]}'
        )) {
            $res = Invoke-AgentTool -Root $workspacePath -Call @{ function = @{ name = 'run_agent'; arguments = $arguments } } | ConvertFrom-Json
            Assert-True ($res.status -eq 'completed') "Subagent attachment fixture failed: $($res.error)"
        }
        $expected = @('Inspect @model-only.txt', 'Parallel @model-only.txt', 'Generate a reference', 'Use generated @model-only.txt and generated @model-only.txt')
        Assert-True (($receivedTasks.prompts -join '|') -ceq ($expected -join '|')) 'A model task or pipeline result was expanded as a file attachment.'
    }

    # CLI input can attach a file through a template argument. Template text and literal worker input stay inert.
    $templateDir = Join-Path $workspacePath '.shellossus/prompts'
    New-Item -ItemType Directory -Path $templateDir -Force | Out-Null
    Set-AgentUtf8Content -LiteralPath (Join-Path $templateDir 'check-files.md') -Value 'Review $1 and @model-only.txt'
    Set-AgentUtf8Content -LiteralPath (Join-Path $workspacePath 'explicit.txt') -Value 'user attachment marker'
    $promptConfig = Join-Path $envData.TestRoot 'attachment-policy.env'
    Save-AgentConfig -Path $promptConfig -Config @{ SHELLOSSUS_API_KEY = 'test-key' }
    & {
        $received = @{ prompts = @(); fail_next = $false; queue = @() }
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $request = $Body | ConvertFrom-Json
            $received.prompts += [string]$request.messages[-1].content
            $finish = if ($received.fail_next) { 'content_filter' } else { 'stop' }
            $received.fail_next = $false
            @{ choices = @(@{ finish_reason = $finish; message = @{ content = 'done' } }) } |
                ConvertTo-Json -Depth 10 -Compress | Set-Content -LiteralPath $OutFile -Encoding UTF8 -NoNewline
        }
        function Read-Host {
            param($Prompt)
            if ($received.queue.Count -eq 0) { return '/exit' }
            $next = $received.queue[0]
            $received.queue = @($received.queue | Select-Object -Skip 1)
            return $next
        }
        $cliArgs = @{ Workspace = $workspacePath; BaseUrl = 'https://example.invalid/v1'; Model = 'test-model'; ConfigPath = $promptConfig; NoSession = $true }
        $userInput = '/check-files "@explicit.txt"'
        & "$PSScriptRoot\..\..\shellossus.ps1" @cliArgs -Mode json -Prompt $userInput
        & "$PSScriptRoot\..\..\shellossus.ps1" @cliArgs -Mode json -Prompt $userInput -LiteralPrompt
        $received.fail_next = $true
        $received.queue = @($userInput, '/retry', '/exit')
        & "$PSScriptRoot\..\..\shellossus.ps1" @cliArgs -Mode text
        Assert-True ($received.prompts.Count -eq 4 -and $received.prompts[1] -ceq $userInput) 'The worker prompt expanded user shortcuts or the REPL did not retry.'
        foreach ($promptIndex in @(0, 2, 3)) {
            $sent = $received.prompts[$promptIndex]
            Assert-True ($sent -like 'Review @explicit.txt and @model-only.txt*<file path="explicit.txt">*user attachment marker*') 'An explicit template argument lost its file attachment.'
            Assert-True ($sent -notlike '*private attachment marker*' -and $sent -notlike '*<file path="model-only.txt">*') 'Template text or retry requested an implicit attachment.'
        }
    }

    # Actual worker processes receive the same role/parent intersection, CLI flags
    # (-NoSkills, -NoPromptTemplates, -NoContextFiles, -ReasoningEffort), role in system prompt
    # rather than user -Prompt, and aggregate token usage into parent $State.
    $workerScript = Join-Path $envData.TestRoot 'policy-worker.ps1'
    $libraryPath = (Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'shellossus.ps1').Replace("'", "''")
    $workerText = @'
param(
    $Workspace,
    $BaseUrl,
    $Model,
    $Permission,
    $Mode,
    [switch]$NoSession,
    $MaxSteps,
    $ContextWindow,
    $CompactThreshold,
    $RequestTimeoutSec,
    [switch]$Stream,
    $Tools,
    [switch]$NoTools,
    $ExcludeTools,
    $Prompt,
    [switch]$LiteralPrompt,
    $ConfigPath,
    [switch]$NoSkills,
    [switch]$NoPromptTemplates,
    [switch]$NoContextFiles,
    $ReasoningEffort
)
$allowed = $Tools
$disabled = [bool]$NoTools
$denied = $ExcludeTools
$passedNoSkills = [bool]$NoSkills
$passedNoTemplates = [bool]$NoPromptTemplates
$passedNoContext = [bool]$NoContextFiles
$passedReasoning = [string]$ReasoningEffort
$passedWindow = [string]$ContextWindow
$passedThreshold = [string]$CompactThreshold
$passedTimeout = [string]$RequestTimeoutSec
$passedStream = [bool]$Stream
$passedStreamBound = ($PSBoundParameters.Keys -contains 'Stream')
$passedPrompt = [string]$Prompt
$passedLiteralPrompt = [bool]$LiteralPrompt
. '__LIBRARY__' -LibraryOnly
$script:EnabledTools = @($allowed -split ',' | Where-Object { $_ })
$script:ExcludedTools = @($denied -split ',' | Where-Object { $_ })
$script:NoTools = $disabled
$script:NoSkills = $passedNoSkills
$script:NoPromptTemplates = $passedNoTemplates
$script:NoContextFiles = $passedNoContext
$script:ReasoningEffort = $passedReasoning
$script:AgentPermission = 'ReadOnly'
$sysPrompt = Build-SystemPrompt -Root $Workspace -ConfigDir ''
$names = @(Get-AgentTools | ForEach-Object { $_.function.name })
$payload = @{
    tools = $names
    no_tools = $disabled
    no_skills = $passedNoSkills
    no_templates = $passedNoTemplates
    no_context = $passedNoContext
    reasoning_effort = $passedReasoning
    context_window = $passedWindow
    compact_threshold = $passedThreshold
    request_timeout = $passedTimeout
    stream = $passedStream
    stream_bound = $passedStreamBound
    env_stream_scrubbed = ($null -eq $env:SHELLOSSUS_STREAM -or $env:SHELLOSSUS_STREAM -eq '')
    user_prompt = $passedPrompt
    literal_prompt = $passedLiteralPrompt
    sys_has_role = $sysPrompt.Contains("[Subagent Role: $($env:SHELLOSSUS_SUB_ROLE)]")
    key_matches_fixture = ($env:SHELLOSSUS_API_KEY -ceq 'worker-fixture-key')
}
@{ type = 'message_end'; role = 'assistant'; content = ($payload | ConvertTo-Json -Compress) } | ConvertTo-Json -Compress
@{ type = 'turn_end'; status = 'completed'; usage_input_tokens = 125; usage_output_tokens = 35 } | ConvertTo-Json -Compress
'@
    Set-Content -LiteralPath $workerScript -Value $workerText.Replace('__LIBRARY__', $libraryPath) -Encoding Ascii
    $script:EnabledTools = @('r*', 'grep*')
    $script:ExcludedTools = @('grep_files')
    $script:NoSkills = $true
    $script:NoPromptTemplates = $true
    $script:NoContextFiles = $true
    $script:ReasoningEffort = 'high'
    $script:AutoApproveWeb = $true
    $savedWorkerWindow = $script:ContextWindowTokens
    $savedWorkerThreshold = $script:CompactThresholdTokens
    $savedWorkerReqTimeout = $script:RequestTimeoutSec
    $null = Set-AgentContextLimits -WindowSpec '8k' -CompactSpec '4k'
    $script:RequestTimeoutSec = 480
    $parentStateForParallel = @{ usage_input_tokens = 10; usage_output_tokens = 5 }
    $script:ActiveState = $parentStateForParallel
    try {
        $workerResults = @(Invoke-ParallelSubagentProcesses -Root $workspacePath -Tasks @(@{ role = 'reader'; prompt = '/check-files @model-only.txt' }, @{ role = 'writer-only'; prompt = 'inspect' }) -ScriptPath $workerScript -ApiKey 'worker-fixture-key')
        Assert-True ($workerResults.Count -eq 2) 'Parallel worker filter test did not return two results.'
        $reader = $workerResults[0].output | ConvertFrom-Json
        $writer = $workerResults[1].output | ConvertFrom-Json
        Assert-True ($reader.key_matches_fixture -and $writer.key_matches_fixture) 'Parallel workers did not receive the explicit credential.'
        Assert-True (($reader.tools -join ',') -eq 'read_file') 'Worker did not inherit aliases, wildcard filters, or exclusions.'
        Assert-True ($writer.no_tools -and $writer.tools.Count -eq 0) 'Empty worker allowlist enabled tools.'
        Assert-True ($reader.no_skills -and $reader.no_templates -and $reader.no_context -and $reader.reasoning_effort -eq 'high') 'Worker did not receive -NoSkills, -NoPromptTemplates, -NoContextFiles, or -ReasoningEffort.'
        Assert-True ($reader.context_window -eq '8000' -and $reader.compact_threshold -eq '4000') 'Worker did not inherit the active context limits.'
        Assert-True ($reader.request_timeout -eq '480' -and $writer.request_timeout -eq '480') "Worker did not inherit RequestTimeoutSec=480 (got reader='$($reader.request_timeout)', writer='$($writer.request_timeout)')."
        Assert-True ($reader.stream_bound -and (-not $reader.stream) -and (-not $writer.stream)) 'Parallel worker did not receive explicit Stream=$false when parent StreamRequests is false.'
        Assert-True ($reader.user_prompt -ceq '/check-files @model-only.txt' -and $reader.literal_prompt -and $reader.sys_has_role) ("Parallel worker did not receive a literal user prompt and separate role: " + ($reader | ConvertTo-Json -Compress))
        Assert-True ($parentStateForParallel.usage_input_tokens -eq 260 -and $parentStateForParallel.usage_output_tokens -eq 75) "Parallel worker token usage was not aggregated into parent state (got in=$($parentStateForParallel.usage_input_tokens), out=$($parentStateForParallel.usage_output_tokens))."

        $savedWorkerStream = $script:StreamRequests
        $savedOuterEnvStream = $env:SHELLOSSUS_STREAM
        try {
            $script:StreamRequests = $true
            $env:SHELLOSSUS_STREAM = 'false'
            $streamTrueWorkerRes = @(Invoke-ParallelSubagentProcesses -Root $workspacePath -Tasks @(@{ role = 'reader'; prompt = 'stream check' }) -ScriptPath $workerScript -ApiKey 'worker-fixture-key')
            $streamTrueReader = $streamTrueWorkerRes[0].output | ConvertFrom-Json
            Assert-True ($streamTrueReader.stream_bound -and $streamTrueReader.stream -and $streamTrueReader.env_stream_scrubbed) 'Parallel worker did not inherit StreamRequests=true or failed to scrub outer SHELLOSSUS_STREAM.'

            $script:StreamRequests = $false
            $env:SHELLOSSUS_STREAM = 'true'
            $streamFalseWorkerRes = @(Invoke-ParallelSubagentProcesses -Root $workspacePath -Tasks @(@{ role = 'reader'; prompt = 'stream false check' }) -ScriptPath $workerScript -ApiKey 'worker-fixture-key')
            $streamFalseReader = $streamFalseWorkerRes[0].output | ConvertFrom-Json
            Assert-True ($streamFalseReader.stream_bound -and (-not $streamFalseReader.stream) -and $streamFalseReader.env_stream_scrubbed) 'Parallel worker inherited stale outer SHELLOSSUS_STREAM=true when parent StreamRequests=false.'
        }
        finally {
            $script:StreamRequests = $savedWorkerStream
            if ($null -eq $savedOuterEnvStream) { Remove-Item Env:SHELLOSSUS_STREAM -ErrorAction SilentlyContinue }
            else { $env:SHELLOSSUS_STREAM = $savedOuterEnvStream }
        }

        # Parallel supervisor default TimeoutSec scales dynamically to max(180, min(3600, RequestTimeoutSec + 30)) when omitted.
        foreach ($supCase in @(
            @{ ReqTimeout = 60; MidIso = '2026-01-01T00:02:00Z'; EndIso = '2026-01-01T00:03:00Z'; ExpectedTimeout = 180 },
            @{ ReqTimeout = 600; MidIso = '2026-01-01T00:04:00Z'; EndIso = '2026-01-01T00:10:30Z'; ExpectedTimeout = 630 },
            @{ ReqTimeout = 1800; MidIso = '2026-01-01T00:30:10Z'; EndIso = '2026-01-01T00:30:30Z'; ExpectedTimeout = 1830 },
            @{ ReqTimeout = 3580; MidIso = '2026-01-01T00:59:50Z'; EndIso = '2026-01-01T01:00:00Z'; ExpectedTimeout = 3600 }
        )) {
            $script:RequestTimeoutSec = $supCase.ReqTimeout
            $script:supClockStep = 0
            $script:supMidIso = $supCase.MidIso
            $script:supEndIso = $supCase.EndIso
            $savedSupMode = $script:OutputMode
            $script:OutputMode = 'json'
            try {
                $supRes = @(& {
                    function Start-Process {
                        param($FilePath, $ArgumentList, $WorkingDirectory, $RedirectStandardOutput, $RedirectStandardError, [switch]$NoNewWindow, [switch]$PassThru, $ErrorAction)
                        return @{ HasExited = $false; Id = 999997; ExitCode = 1 }
                    }
                    function Get-Date {
                        $script:supClockStep++
                        if ($script:supClockStep -eq 1) { return [datetime]'2026-01-01T00:00:00Z' }
                        if ($script:supClockStep -eq 2) { return [datetime]$script:supMidIso }
                        return [datetime]$script:supEndIso
                    }
                    function Start-Sleep { param($Milliseconds, $Seconds) }
                    function Stop-AgentProcessTree { param($Process) return $true }
                    function Wait-Process { param($InputObject, $Timeout, $ErrorAction) }
                    Invoke-ParallelSubagentProcesses -Root $workspacePath -Tasks @(@{ role = 'recon'; prompt = 'scale check' }) -ScriptPath $workerScript -ApiKey 'worker-fixture-key'
                })
                Assert-True ($script:supClockStep -eq 3 -and $supRes[0].status -eq 'timed_out' -and $supRes[0].output -eq "Subagent timed out after $($supCase.ExpectedTimeout)s.") "Supervisor timeout scaling failed for RequestTimeoutSec=$($supCase.ReqTimeout): steps=$($script:supClockStep), status=$($supRes[0].status), output='$($supRes[0].output)'"
            }
            finally {
                $script:OutputMode = $savedSupMode
                Remove-Variable -Name supClockStep, supMidIso, supEndIso -Scope Script -ErrorAction SilentlyContinue
            }
        }
        $script:RequestTimeoutSec = 480

        # Regression (Task 11): Aborted/crashed parallel worker that emitted message_end with read_file tool_call
        # but never emitted tool_execution_end or completed turn_end must not report pending read_file as completed.
        $abortWorkerScript = Join-Path $envData.TestRoot 'abort-worker.ps1'
        $abortWorkerText = @'
param($Workspace, $BaseUrl, $Model, $Permission, $Mode, [switch]$NoSession, $MaxSteps, $Tools, [switch]$NoTools, $ExcludeTools, $Prompt, $ConfigPath, [switch]$NoSkills, [switch]$NoPromptTemplates, [switch]$NoContextFiles, $ReasoningEffort)
@{
    type = 'message_end'
    role = 'assistant'
    content = "auto_web=$($env:SHELLOSSUS_SUB_AUTO_WEB)"
    tool_calls = @(@{ id = 'tc-unexecuted'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"never-read.txt"}' } })
} | ConvertTo-Json -Depth 10 -Compress
[Console]::Error.WriteLine('#< CLIXML')
[Console]::Error.WriteLine('<Objs Version="1.1.0.1" xmlns="http://schemas.microsoft.com/powershell/2004/04"><Obj S="progress" RefId="0"><AV>Preparing modules for first use.</AV></Obj></Objs>')
exit 1
'@
        Set-Content -LiteralPath $abortWorkerScript -Value $abortWorkerText -Encoding Ascii
        $abortResults = @(Invoke-ParallelSubagentProcesses -Root $workspacePath -Tasks @(@{ role = 'recon'; prompt = 'abort test' }) -ScriptPath $abortWorkerScript)
        Assert-True ($abortResults.Count -eq 1 -and $abortResults[0].status -eq 'error') 'Expected aborted worker status to be error.'
        Assert-True ($abortResults[0].output -eq 'auto_web=1') "Expected SHELLOSSUS_SUB_AUTO_WEB=1 in worker, got '$($abortResults[0].output)'."
        Assert-True (@($abortResults[0].read_files).Count -eq 0) 'Aborted worker before tool_execution_end must not report pending read_file as completed.'

        $stderrWorkerScript = Join-Path $envData.TestRoot 'stderr-worker.ps1'
        $stderrWorkerText = @'
param($Workspace, $BaseUrl, $Model, $Permission, $Mode, [switch]$NoSession, $MaxSteps, $Tools, [switch]$NoTools, $ExcludeTools, $Prompt, $ConfigPath, [switch]$NoSkills, [switch]$NoPromptTemplates, [switch]$NoContextFiles, $ReasoningEffort)
[Console]::Error.WriteLine('#< CLIXML')
[Console]::Error.WriteLine('<Objs Version="1.1.0.1" xmlns="http://schemas.microsoft.com/powershell/2004/04"><Obj S="progress" RefId="0"><AV>Preparing modules for first use.</AV></Obj></Objs>')
[Console]::Error.WriteLine('boom')
exit 1
'@
        Set-Content -LiteralPath $stderrWorkerScript -Value $stderrWorkerText -Encoding Ascii
        $stderrResults = @(Invoke-ParallelSubagentProcesses -Root $workspacePath -Tasks @(@{ role = 'recon'; prompt = 'stderr test' }) -ScriptPath $stderrWorkerScript)
        Assert-True ($stderrResults.Count -eq 1 -and $stderrResults[0].status -eq 'error' -and $stderrResults[0].output -eq 'Subagent error: boom') "Plain worker stderr was not kept: $($stderrResults[0].output)"
    }
    finally {
        $script:EnabledTools = @()
        $script:ExcludedTools = @()
        $script:NoSkills = $false
        $script:NoPromptTemplates = $false
        $script:NoContextFiles = $false
        $script:ReasoningEffort = ''
        $script:AutoApproveWeb = $false
        $script:ContextWindowTokens = $savedWorkerWindow
        $script:CompactThresholdTokens = $savedWorkerThreshold
        $script:RequestTimeoutSec = $savedWorkerReqTimeout
        $script:ActiveState = $null
    }

    # A timed-out command must stop child and grandchild processes as well.
    # Keep an unrelated process alive to detect overly broad termination.
    $processDir = Join-Path $envData.TestRoot 'process fixtures'
    New-Item -ItemType Directory -Path $processDir | Out-Null
    $leafText = @'
$self = Get-Process -Id $PID
Set-Content -LiteralPath (Join-Path $PSScriptRoot 'leaf.pid') -Value "$PID|$($self.StartTime.Ticks)" -Encoding Ascii
Start-Sleep -Seconds 30
Set-Content -LiteralPath (Join-Path $PSScriptRoot 'late.txt') -Value 'unexpected write'
'@
    $middleText = @'
$self = Get-Process -Id $PID
Set-Content -LiteralPath (Join-Path $PSScriptRoot 'middle.pid') -Value "$PID|$($self.StartTime.Ticks)" -Encoding Ascii
$argText = '-NoProfile -NonInteractive -File "' + (Join-Path $PSScriptRoot 'leaf.ps1') + '"'
Start-Process -FilePath $self.Path -ArgumentList $argText | Out-Null
Start-Sleep -Seconds 30
'@
    $parentText = $middleText.Replace('middle.pid', 'parent.pid').Replace('leaf.ps1', 'middle.ps1')
    Set-Content -LiteralPath (Join-Path $processDir 'leaf.ps1') -Value $leafText -Encoding Ascii
    Set-Content -LiteralPath (Join-Path $processDir 'middle.ps1') -Value $middleText -Encoding Ascii
    Set-Content -LiteralPath (Join-Path $processDir 'parent.ps1') -Value $parentText -Encoding Ascii
    $shellExe = (Get-AgentEnvironment).shell_exe
    $bystander = Start-Process -FilePath $shellExe -ArgumentList '-NoProfile -NonInteractive -Command "Start-Sleep -Seconds 30"' -PassThru
    $testProcesses += $bystander
    $parentPath = (Join-Path $processDir 'parent.ps1').Replace("'", "''")
    $timeout = Invoke-ShellCommand -Root $workspacePath -Command "& '$parentPath'" -TimeoutSec 4
    Assert-True ($timeout.timed_out -and $timeout.termination_errors.Count -eq 0) "Tree timeout failed: $($timeout.termination_errors -join '; ')"
    foreach ($pidName in @('parent.pid', 'middle.pid', 'leaf.pid')) {
        $pidPath = Join-Path $processDir $pidName
        Assert-True (Test-Path -LiteralPath $pidPath) "Process fixture did not start: $pidName"
        $parts = (Get-Content -LiteralPath $pidPath -Raw).Trim() -split '\|'
        $p = Get-Process -Id ([int]$parts[0]) -ErrorAction SilentlyContinue
        $stillRunning = $false
        if ($p -and ($p.StartTime.Ticks -eq [long]$parts[1])) {
            if (-not $p.HasExited) {
                Wait-Process -InputObject $p -Timeout 3 -ErrorAction SilentlyContinue
            }
            $stillRunning = -not $p.HasExited
        }
        Assert-True (-not $stillRunning) "Timeout left $pidName running."
    }
    Assert-True (-not $bystander.HasExited) 'Tree cleanup stopped an unrelated process.'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $processDir 'late.txt'))) 'A timed-out descendant wrote after cleanup.'

    # A tracked PID with a different birth time belongs to a different process.
    $staleIdentity = @{}
    $staleIdentity[[string]$bystander.Id] = @{ id = $bystander.Id; start_ticks = $bystander.StartTime.Ticks - 1; depth = 0 }
    $identityErrors = @(Stop-AgentProcessTree -Tracked $staleIdentity)
    Assert-True ($identityErrors.Count -eq 0 -and -not $bystander.HasExited) 'Cleanup killed a process with a reused PID.'

    # Errors during monitoring also take the finally cleanup path.
    $script:inspectionPidPath = Join-Path $processDir 'inspection.pid'
    $savedParentsFunction = ${function:Get-AgentProcessParents}
    function Get-AgentProcessParents {
        $waitStart = Get-Date
        while (-not (Test-Path -LiteralPath $script:inspectionPidPath)) {
            if (((Get-Date) - $waitStart).TotalSeconds -gt 10) { throw 'Inspection fixture did not start.' }
            Start-Sleep -Milliseconds 50
        }
        throw 'Injected process inspection failure.'
    }
    $inspectionCommand = @'
$self = Get-Process -Id $PID
Set-Content -LiteralPath '__PIDPATH__' -Value "$PID|$($self.StartTime.Ticks)" -Encoding Ascii
Start-Sleep -Seconds 30
'@
    $inspectionCommand = $inspectionCommand.Replace('__PIDPATH__', $script:inspectionPidPath.Replace("'", "''"))
    $inspectionScript = Join-Path $processDir 'inspection.ps1'
    Set-Content -LiteralPath $inspectionScript -Value $inspectionCommand -Encoding Ascii
    $inspectionFailed = $false
    $inspectionError = ''
    try { $null = Invoke-ShellCommand -Root $workspacePath -Command ("& '" + $inspectionScript.Replace("'", "''") + "'") -TimeoutSec 15 }
    catch { $inspectionError = $_.Exception.Message; $inspectionFailed = $inspectionError -like '*Injected process inspection failure*' }
    finally { Set-Item Function:\Get-AgentProcessParents -Value $savedParentsFunction }
    Assert-True $inspectionFailed "Expected process inspection failure was not reported: $inspectionError"
    $parts = (Get-Content -LiteralPath $script:inspectionPidPath -Raw).Trim() -split '\|'
    $p = Get-Process -Id ([int]$parts[0]) -ErrorAction SilentlyContinue
    $stillRunning = $false
    if ($p -and ($p.StartTime.Ticks -eq [long]$parts[1])) {
        if (-not $p.HasExited) {
            Wait-Process -InputObject $p -Timeout 3 -ErrorAction SilentlyContinue
        }
        $stillRunning = -not $p.HasExited
    }
    Assert-True (-not $stillRunning) 'A monitoring exception leaked the command process.'

    # Task 13: a process snapshot is collected at most once per second. A later
    # call in that second reuses it, including when a command is stopped.
    $script:AgentProcessParentsCachedAt = $null
    $script:AgentProcessParentsCache = $null
    $script:AgentProcessParentCollections = 0
    $task13First = @(Get-AgentProcessParents)
    $task13Second = @(Get-AgentProcessParents)
    $task13FirstIds = (@($task13First | ForEach-Object { [string]$_.id }) -join ',')
    $task13SecondIds = (@($task13Second | ForEach-Object { [string]$_.id }) -join ',')
    Assert-True ($script:AgentProcessParentCollections -eq 1) "Two process snapshots inside one second collected the full process table $($script:AgentProcessParentCollections) times."
    Assert-True (($task13FirstIds -eq $task13SecondIds) -and ($task13FirstIds.Length -gt 0)) "Second snapshot did not reuse the first process table."
    $script:AgentProcessParentsCachedAt = (Get-Date).AddSeconds(-2)
    $null = @(Get-AgentProcessParents)
    Assert-True ($script:AgentProcessParentCollections -eq 2) "A snapshot older than one second did not collect a new process table (collections=$($script:AgentProcessParentCollections))."
    $task13Tracked = @{}
    $task13Tracked['420000010'] = @{ id = 420000010; start_ticks = 1; depth = 0 }
    $task13StopErrors = @(Stop-AgentProcessTree -Tracked $task13Tracked)
    Assert-True ($task13StopErrors.Count -eq 0) "Stop failed while reusing the process snapshot: $($task13StopErrors -join '; ')"
    Assert-True ($script:AgentProcessParentCollections -eq 2) "Stopping a command collected a new full process table inside the same second (collections=$($script:AgentProcessParentCollections))."
    $script:AgentProcessParentsCachedAt = $null
    $script:AgentProcessParentsCache = $null
    $script:AgentProcessParentCollections = 0
}
finally {
    . "$PSScriptRoot\..\helpers\ReliabilityCleanup.ps1"
}
