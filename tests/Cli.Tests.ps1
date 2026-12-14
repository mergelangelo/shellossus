$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\TestHelpers.ps1"

$envData = New-TestEnvironment
$testRoot = $envData.TestRoot
$workspacePath = $envData.Workspace

try {
    Set-Content -LiteralPath (Join-Path $workspacePath 'hello.txt') -Value 'hello' -Encoding UTF8

    # Agent/tool/API round trip without any network or real key.
    $script:requests = 0
    function Invoke-RestMethod {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction)
        $script:requests++
        $payload = $Body | ConvertFrom-Json
        Assert-True ($Method -eq 'Post') 'Expected POST.'
        Assert-True ($payload.model -eq 'test-model') 'Wrong model.'
        if ($script:requests -eq 1) {
            return @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = $null
                reasoning_content = 'Inspect directory.'
                tool_calls = @(@{ id = 't1'; type = 'function'; function = @{ name = 'list_files'; arguments = '{"path":"."}' } })
            } }) }
        }
        $last = $payload.messages[-1]
        Assert-True ($last.role -eq 'tool' -and $last.tool_call_id -eq 't1') 'Missing tool response.'
        $listing = $last.content | ConvertFrom-Json
        Assert-True ($listing.entries.Name -contains 'hello.txt') 'Tool result missing file.'
        return @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Files inspected.' } }) }
    }
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $mockReply = Invoke-RestMethod -Uri $Uri -Method $Method -Headers $Headers -ContentType $ContentType -Body $Body -TimeoutSec $TimeoutSec -ErrorAction $ErrorAction
        $mockReply | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $OutFile -Encoding UTF8
    }
    $state = @{ messages = @(@{ role = 'user'; content = 'List files' }) }
    Invoke-AgentTurn -State $state -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 3
    Assert-True ($script:requests -eq 2) 'Expected two API calls.'
    Assert-True ($state.messages[-1].content -eq 'Files inspected.') 'Missing final answer.'

    # Scoped instructions must reach the model before any parallel writes execute.
    $scopedDir = Join-Path $workspacePath 'scoped/nested'
    New-Item -ItemType Directory -Path $scopedDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $workspacePath 'scoped/AGENTS.md') -Value 'Scoped parent rule.' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $scopedDir 'AGENTS.md') -Value 'Scoped child rule.' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $scopedDir 'input.txt') -Value 'input' -Encoding UTF8
    $script:scopeStep = 0
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $script:scopeStep++
        $payload = $Body | ConvertFrom-Json
        if ($script:scopeStep -eq 2) {
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $scopedDir 'a.txt'))) 'First scoped write happened before instructions were delivered.'
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $scopedDir 'b.txt'))) 'Second scoped write happened before instructions were delivered.'
            $notice1 = $payload.messages[-2].content | ConvertFrom-Json
            $notice2 = $payload.messages[-1].content | ConvertFrom-Json
            $notice3 = $payload.messages[-3].content | ConvertFrom-Json
            Assert-True ($notice1.status -eq 'instructions_required' -and $notice2.status -eq 'instructions_required' -and $notice3.status -eq 'instructions_required' -and $notice1.instructions.Contains('Scoped parent rule.') -and $notice1.instructions.Contains('Scoped child rule.')) 'Scoped instructions were not delivered before file reads and writes.'
        }
        $message = if ($script:scopeStep -lt 3) {
            @{ content = $null; tool_calls = @(
                @{ id = "scope-read-$script:scopeStep"; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"scoped/nested/input.txt"}' } },
                @{ id = "scope-a-$script:scopeStep"; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"scoped/nested/a.txt","content":"a"}' } },
                @{ id = "scope-b-$script:scopeStep"; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"scoped/nested/b.txt","content":"b"}' } }
            ) }
        } else { @{ content = 'Scoped writes complete.' } }
        $reason = if ($script:scopeStep -lt 3) { 'tool_calls' } else { 'stop' }
        @{ choices = @(@{ finish_reason = $reason; message = $message }) } | ConvertTo-Json -Depth 15 -Compress | Set-Content -LiteralPath $OutFile -Encoding UTF8 -NoNewline
    }
    $script:AgentPermission = 'AutoEdit'
    $script:OutputMode = 'json'
    $scopeState = @{ messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'Write files.' }) }
    Invoke-AgentTurn -State $scopeState -Endpoint 'https://example.invalid' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 4
    Assert-True ($script:scopeStep -eq 3 -and (Test-Path -LiteralPath (Join-Path $scopedDir 'a.txt')) -and (Test-Path -LiteralPath (Join-Path $scopedDir 'b.txt'))) 'Scoped writes did not complete after instructions.'
    $script:AgentPermission = 'Ask'
    $script:OutputMode = 'text'
    Remove-Item -LiteralPath (Join-Path $workspacePath 'scoped') -Recurse -Force

    # JSON mode (-Mode json) emits only pure JSONL without plain-text tool logs or Read-Host prompts.
    $capturedHostLines = @()
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
        $text = ($Object | ForEach-Object { [string]$_ }) -join ' '
        $script:capturedHostLines += $text
    }
    $script:OutputMode = 'json'
    try {
        $script:capturedHostLines = @()
        $jsonListCall = @{ id = 'j-list'; function = @{ name = 'list_files'; arguments = '{"path":"."}' } }
        $jsonListRes = Invoke-AgentTool -Root $workspacePath -Call $jsonListCall | ConvertFrom-Json
        Assert-True ($null -ne $jsonListRes.entries -and $script:capturedHostLines.Count -eq 0) 'Invoke-AgentTool emitted plain-text Write-Host output in JSON mode.'
        $script:AgentPermission = 'Ask'
        $jsonWriteCall = @{ id = 'j-write'; function = @{ name = 'write_file'; arguments = '{"path":"json-blocked.txt","content":"x"}' } }
        $jsonWriteRes = Invoke-AgentTool -Root $workspacePath -Call $jsonWriteCall | ConvertFrom-Json
        Assert-True ($jsonWriteRes.status -eq 'cancelled' -and $script:capturedHostLines.Count -eq 0) 'write_file in Ask+JSON mode did not cancel cleanly or emitted plain text.'
        $script:turnStep = 0
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $script:turnStep++
            if ($script:turnStep -eq 1) {
                $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                    content = ''
                    tool_calls = @(@{ id = 'jtc1'; type = 'function'; function = @{ name = 'list_files'; arguments = '{"path":"."}' } })
                } }) } | ConvertTo-Json -Depth 10 -Compress
            }
            else {
                $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'JSON turn complete.' } }) } | ConvertTo-Json -Depth 10 -Compress
            }
            Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
        }
        $script:capturedHostLines = @()
        $jsonTurnState = @{ messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'go' }) }
        Invoke-AgentTurn -State $jsonTurnState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 4
        Assert-True ($script:capturedHostLines.Count -ge 4) 'Invoke-AgentTurn emitted no JSON events in JSON mode.'
        foreach ($jLine in $script:capturedHostLines) {
            $parsedEv = $jLine | ConvertFrom-Json -ErrorAction Stop
            Assert-True ([bool]$parsedEv.type) "Non-JSON event line emitted in JSON mode: $jLine"
        }
        Assert-True ($parsedEv.type -eq 'turn_end' -and $parsedEv.status -eq 'completed') 'A direct library turn did not emit its final JSONL event.'
    }
    finally {
        $script:OutputMode = 'text'
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
    }

    # Truncated model response (finish_reason=length) is rejected before accepting message or running tools.
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $resp = @{ choices = @(@{ finish_reason = 'length'; message = @{
            content = 'Partial reply...'
            tool_calls = @(@{ id = 'bad'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"should-not-exist.txt","content":"x"}' } })
        } }) } | ConvertTo-Json -Depth 10 -Compress
        Set-Content -LiteralPath $OutFile -Value $resp -Encoding UTF8 -NoNewline
    }
    $truncState = @{ messages = @(@{ role = 'user'; content = 'Hi' }) }
    $lengthThrew = $false
    try {
        Invoke-AgentTurn -State $truncState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 2
    }
    catch {
        if ($_.Exception.Message -like '*finish_reason=length*') { $lengthThrew = $true }
    }
    Assert-True $lengthThrew 'Truncated response (finish_reason=length) was not rejected.'
    Assert-True ($truncState.messages.Count -eq 1 -and (-not (Test-Path -LiteralPath (Join-Path $workspacePath 'should-not-exist.txt')))) 'Truncated response modified state or executed tool.'
    $compactTruncState = @{ messages = @(
        @{ role = 'system'; content = 'sys' },
        @{ role = 'user'; content = 'm1' },
        @{ role = 'assistant'; content = 'm2' },
        @{ role = 'user'; content = 'm3' },
        @{ role = 'assistant'; content = 'm4' }
    ) }
    $compactLengthThrew = $false
    try {
        Invoke-AgentCompact -State $compactTruncState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -KeepRecent 2 | Out-Null
    }
    catch {
        if ($_.Exception.Message -like '*finish_reason=length*') { $compactLengthThrew = $true }
    }
    Assert-True ($compactLengthThrew -and $compactTruncState.messages.Count -eq 5) 'Invoke-AgentCompact accepted a truncated summary with finish_reason=length.'

    # MaxSteps default (50), step limit tracking, /continue (Invoke-AgentContinue), and mid-turn auto-compaction.
    Assert-True ($MaxSteps -eq 50) "Expected default MaxSteps=50, got $MaxSteps."
    $emptyContState = @{ messages = @(@{ role = 'system'; content = 'sys' }) }
    Assert-True (-not (Invoke-AgentContinue -State $emptyContState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 2)) 'Invoke-AgentContinue should return false when there is no conversation to continue.'

    $script:contTurnStep = 0
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $script:contTurnStep++
        if ($script:contTurnStep -le 2) {
            $limVal = $script:contTurnStep * 10
            $resp = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = "ct-$($script:contTurnStep)"; type = 'function'; function = @{ name = 'list_files'; arguments = "{`"path`":`".`",`"limit`":$limVal}" } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        else {
            $resp = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Continued and finished.' } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        Set-Content -LiteralPath $OutFile -Value $resp -Encoding UTF8 -NoNewline
    }
    $contState = @{ messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'Multi-step task' }) }
    Invoke-AgentTurn -State $contState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 2
    Assert-True ([bool]$contState.step_limit_reached) 'Expected step_limit_reached=true after hitting step limit.'
    Assert-True ($contState.messages[-1].role -eq 'tool') 'Expected last message to be tool output when step limit is reached.'
    $contRes = Invoke-AgentContinue -State $contState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 2
    Assert-True ($contRes -and (-not $contState.step_limit_reached) -and $contState.messages[-1].content -eq 'Continued and finished.') 'Invoke-AgentContinue failed to resume after step limit.'
    $userMsgCount = @($contState.messages | Where-Object { $_.role -eq 'user' }).Count
    Assert-True ($userMsgCount -eq 1) 'Invoke-AgentContinue after tool_calls should not inject a redundant user message.'

    # Invoke-AgentContinue after an assistant stop message appends 'Continue.' user prompt.
    $contRes2 = Invoke-AgentContinue -State $contState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 2
    $userMsgsAfter = @($contState.messages | Where-Object { $_.role -eq 'user' })
    Assert-True ($contRes2 -and $userMsgsAfter.Count -eq 2 -and $userMsgsAfter[-1].content -eq 'Continue.') 'Invoke-AgentContinue after assistant stop should append Continue. user prompt.'

    # Mid-turn proactive auto-compaction when context exceeds compact threshold across steps.
    $null = Set-AgentContextLimits -WindowSpec '20k' -CompactSpec '15k'
    $bigFiller = 'X' * 22000
    $midCompactState = @{
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = $bigFiller },
            @{ role = 'assistant'; content = $bigFiller },
            @{ role = 'user'; content = 'run step' }
        )
    }
    $script:midStepReq = 0
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $parsedBody = $Body | ConvertFrom-Json
        if ($parsedBody.messages[0].content -like '*context compaction assistant*') {
            Assert-True ($script:midStepReq -eq 1) 'Expected compaction only after the first chat request.'
            $resp = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = "## Goal`nMid-turn compacted." } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        else {
            $script:midStepReq++
            if ($script:midStepReq -eq 1) {
                $resp = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                    content = 'Y' * 14000
                    tool_calls = @(@{ id = 'mc-1'; type = 'function'; function = @{ name = 'list_files'; arguments = '{"path":"."}' } })
                } }) } | ConvertTo-Json -Depth 10 -Compress
            }
            else {
                Assert-True ($parsedBody.messages[1].content.StartsWith('[Compacted Conversation Summary]') -and $parsedBody.messages[-1].tool_call_id -eq 'mc-1') 'Mid-turn compaction did not retain the latest tool exchange.'
                $resp = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Done after mid-turn compact.' } }) } | ConvertTo-Json -Depth 10 -Compress
            }
        }
        Set-Content -LiteralPath $OutFile -Value $resp -Encoding UTF8 -NoNewline
    }
    Invoke-AgentTurn -State $midCompactState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 3
    $null = Set-AgentContextLimits -WindowSpec '128k' -CompactSpec '75%'
    Assert-True ($midCompactState.messages[1].content.StartsWith('[Compacted Conversation Summary]') -and $midCompactState.messages[-1].content -eq 'Done after mid-turn compact.') 'Mid-turn proactive auto-compaction did not trigger inside Invoke-AgentTurn.'

    # Live waiting spinner/timer (Wait-AgentProcessWithSpinner) in text mode vs silent in JSON mode.
    $script:spinnerLines = @()
    $script:fakeProc = @{ Id = 0; HasExited = $false; ExitCode = 0 }
    $script:sleepCount = 0
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
        $text = ($Object | ForEach-Object { [string]$_ }) -join ' '
        $script:spinnerLines += $text
    }
    function Start-Sleep {
        param($Seconds, $Milliseconds)
        $script:sleepCount++
        if ($script:sleepCount -ge 2) { $script:fakeProc.HasExited = $true }
    }
    try {
        $script:OutputMode = 'text'
        Wait-AgentProcessWithSpinner -Process $script:fakeProc -StatusLabel '[step 1/50] Waiting for test-model' -TimeoutSec 30 -PollMs 10
        Assert-True ($script:spinnerLines.Count -ge 3) 'Expected spinner frames and clear line in text mode.'
        Assert-True ([bool]($script:spinnerLines | Where-Object { $_ -like '*Waiting for test-model*' })) 'Spinner did not render status label.'
        Assert-True ($script:spinnerLines[-1] -match '^\r +\r$') 'Spinner did not clear status line upon completion.'

        $script:spinnerLines = @()
        $script:sleepCount = 0
        $script:fakeProc.HasExited = $false
        $script:OutputMode = 'json'
        Wait-AgentProcessWithSpinner -Process $script:fakeProc -StatusLabel '[step 1/50] Waiting for test-model' -TimeoutSec 30 -PollMs 10
        Assert-True ($script:spinnerLines.Count -eq 0) 'Wait-AgentProcessWithSpinner emitted output in JSON mode.'
    }
    finally {
        $script:OutputMode = 'text'
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        Remove-Item Function:\Start-Sleep -ErrorAction SilentlyContinue
    }

    # Scenario: AutoEdit -> ReadOnly -> Ask synchronization, diagnostics, and real write preview/confirmation in Ask.
    $script:Diagnostics = $true
    $script:AgentPermission = 'AutoEdit'
    $modeSwitchState = @{
        messages = @(
            @{ role = 'system'; content = (Build-SystemPrompt -Root $workspacePath -ConfigDir '') }
        )
    }
    $script:modeStep = 0
    $script:capturedPayloads = @()
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $script:modeStep++
        $parsed = $Body | ConvertFrom-Json
        $script:capturedPayloads += $parsed
        if ($script:modeStep -eq 1) {
            $resp = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = 'ae-w1'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"mode-test.txt","content":"v1-autoedit","overwrite":true}' } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:modeStep -eq 2) {
            $resp = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Wrote mode-test.txt in AutoEdit.' } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:modeStep -eq 3) {
            $resp = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Cannot modify files in ReadOnly mode.' } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:modeStep -eq 4) {
            $resp = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = 'ask-w1'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"mode-test.txt","content":"v2-ask-confirmed","overwrite":true}' } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        else {
            $resp = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Updated mode-test.txt after WRITE confirmation.' } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        Set-Content -LiteralPath $OutFile -Value $resp -Encoding UTF8 -NoNewline
    }
    function Read-Host {
        param($Prompt)
        return 'WRITE'
    }
    try {
        # 1. AutoEdit turn writes file without confirmation.
        $modeSwitchState.messages += @{ role = 'user'; content = 'Create mode-test.txt' }
        Invoke-AgentTurn -State $modeSwitchState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 4
        Assert-True ((Get-Content -LiteralPath (Join-Path $workspacePath 'mode-test.txt') -Raw -Encoding UTF8) -eq 'v1-autoedit') 'AutoEdit write failed.'
        Assert-True ($modeSwitchState.last_diagnostics.permission -eq 'AutoEdit' -and ($modeSwitchState.last_diagnostics.tools -contains 'write_file')) 'Diagnostics did not record AutoEdit capabilities.'

        # 2. Switch to ReadOnly: tools and system prompt must exclude write_file/edit_file/run_command.
        $script:AgentPermission = 'ReadOnly'
        Sync-AgentCapabilities -State $modeSwitchState -RecordTransition | Out-Null
        $modeSwitchState.messages += @{ role = 'user'; content = 'Update mode-test.txt in ReadOnly' }
        Invoke-AgentTurn -State $modeSwitchState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 4
        $roPayload = $script:capturedPayloads[2]
        $roToolNames = @($roPayload.tools | ForEach-Object { $_.function.name })
        Assert-True ($roToolNames.Count -eq 10 -and ($roToolNames -contains 'memory') -and ($roToolNames -contains 'ask_user') -and ($roToolNames -contains 'todo') -and ($roToolNames -notcontains 'write_file') -and ($roToolNames -contains 'fetch_url') -and ($roToolNames -contains 'web_search') -and ($roToolNames -contains 'run_agent') -and $roPayload.messages[0].content.Contains('Permission mode: ReadOnly.')) 'ReadOnly turn payload was out of sync with active permission.'

        # 3. Switch to Ask: write_file is restored, transition notice replaces ReadOnly notice, and real write with WRITE confirmation succeeds.
        $script:AgentPermission = 'Ask'
        Sync-AgentCapabilities -State $modeSwitchState -RecordTransition | Out-Null
        $modeSwitchState.messages += @{ role = 'user'; content = 'Now update mode-test.txt in Ask mode' }
        Invoke-AgentTurn -State $modeSwitchState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 4
        $askPayload = $script:capturedPayloads[3]
        $askToolNames = @($askPayload.tools | ForEach-Object { $_.function.name })
        $capNoticesInAsk = @($askPayload.messages | Where-Object { $_.role -eq 'user' -and ([string]$_.content).StartsWith('[Capability State Change]') })
        Assert-True (($askToolNames -contains 'write_file') -and $askPayload.messages[0].content.Contains('Permission mode: Ask.') -and $capNoticesInAsk.Count -eq 1 -and $capNoticesInAsk[0].content.Contains('Permission mode is now Ask.')) 'Ask turn payload did not synchronize tools, system prompt, or single transition notice.'
        Assert-True ((Get-Content -LiteralPath (Join-Path $workspacePath 'mode-test.txt') -Raw -Encoding UTF8) -eq 'v2-ask-confirmed') 'Ask mode turn did not perform real confirmed write.'
    }
    finally {
        $script:Diagnostics = $false
        $script:AgentPermission = 'Ask'
        Remove-Item Function:\Read-Host -ErrorAction SilentlyContinue
    }

    # Repetition / loop detector:
    # (a) Read -> Edit -> Read is allowed because edit mutates workspace state.
    $script:AgentPermission = 'AutoEdit'
    Set-Content -LiteralPath (Join-Path $workspacePath 'loop-check.txt') -Value 'before' -Encoding UTF8 -NoNewline
    $script:rerStep = 0
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $script:rerStep++
        if ($script:rerStep -eq 1) {
            $resp = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = 'r1'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"loop-check.txt"}' } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:rerStep -eq 2) {
            $resp = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = 'e1'; type = 'function'; function = @{ name = 'edit_file'; arguments = '{"path":"loop-check.txt","old_text":"before","new_text":"after"}' } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:rerStep -eq 3) {
            $resp = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = 'r2'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"loop-check.txt"}' } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        else {
            $resp = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Read-Edit-Read completed.' } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        Set-Content -LiteralPath $OutFile -Value $resp -Encoding UTF8 -NoNewline
    }
    $rerState = @{ messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'edit and verify' }) }
    Invoke-AgentTurn -State $rerState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 6 -MaxRepeatCalls 2
    Assert-True ((-not $rerState.loop_detected) -and $rerState.messages[-1].content -eq 'Read-Edit-Read completed.') 'Read after edit was falsely flagged as a loop.'

    # (b) Repeated identical calls without state change warn first, then stop turn cleanly while preserving earlier edits.
    $script:loopStep = 0
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $script:loopStep++
        if ($script:loopStep -eq 1) {
            $resp = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = 'lw-1'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"preserved-edit.txt","content":"keep-me","overwrite":true}' } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        else {
            $resp = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = "lr-$($script:loopStep)"; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"loop-check.txt"}' } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        Set-Content -LiteralPath $OutFile -Value $resp -Encoding UTF8 -NoNewline
    }
    $loopState = @{ messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'loop test' }) }
    Invoke-AgentTurn -State $loopState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 10
    Assert-True ([bool]$loopState.loop_detected -and $loopState.repeated_tool -eq 'read_file') 'Repetition detector did not stop identical tool loop.'
    Assert-True ($script:loopStep -eq 5) "Expected loop to stop on 4th identical read_file call (step 5 total with default MaxRepeatCalls=3), got $($script:loopStep)."
    $toolOutputs = @($loopState.messages | Where-Object { $_.role -eq 'tool' } | ForEach-Object { $_.content | ConvertFrom-Json })
    Assert-True ($toolOutputs[3].status -eq 'repeated_call_warning' -and $toolOutputs[4].status -eq 'loop_detected') 'Expected repeated_call_warning on 3rd identical call followed by loop_detected on 4th.'
    Assert-True ((Test-Path -LiteralPath (Join-Path $workspacePath 'preserved-edit.txt')) -and ((Get-Content -LiteralPath (Join-Path $workspacePath 'preserved-edit.txt') -Raw -Encoding UTF8) -eq 'keep-me')) 'Earlier completed write in turn was lost when loop stopped.'
    Assert-True (Test-ValidConversationBoundary -Messages $loopState.messages) 'Conversation boundary invalid after loop stop.'
    $script:AgentPermission = 'Ask'

    # Installer: first install, reinstall, shortcuts, conflict detection (alias, function, executable),
    # profile preservation & backup, and paths with spaces + argument forwarding.
    $profileFile = Join-Path $testRoot 'profile.ps1'
    $existingProfile = "# keep my settings`r`n# footer line"
    Set-Content -LiteralPath $profileFile -Value $existingProfile -Encoding UTF8 -NoNewline

    # 1. Install into an existing profile with -Shortcut sss and verify backup & profile preservation.
    & "$PSScriptRoot\..\shellossus.ps1" -Install -ProfilePath $profileFile -Shortcut 'sss'
    $profileText = Get-Content -LiteralPath $profileFile -Raw -Encoding UTF8
    Assert-True ($profileText.Contains('# keep my settings') -and $profileText.Contains('# footer line')) 'Profile user contents were lost during install.'
    Assert-True (((@($profileText -split '(?m)^# >>> shellossus >>>\r?$').Count - 1) -eq 1) -and $profileText.Contains('function global:shellossus') -and $profileText.Contains('function global:sss')) 'Expected shellossus and sss functions in installed block.'
    $backups = @(Get-ChildItem -LiteralPath $testRoot -Filter 'profile.ps1.shellossus-backup-*' -File)
    Assert-True ($backups.Count -ge 1) 'Installer did not create a profile backup before modifying existing profile.'

    # 2. Invalid shortcut syntax rejection (spaces, special chars, leading digit) and mutually exclusive flags.
    foreach ($badName in @('bad space', 'bad$char', '1startdigit', 'a;b', '')) {
        $badThrew = $false
        try {
            & "$PSScriptRoot\..\shellossus.ps1" -Install -ProfilePath $profileFile -Shortcut $badName
        }
        catch {
            if ($_.Exception.Message -like '*Invalid shortcut name*') { $badThrew = $true }
        }
        Assert-True $badThrew "Installer accepted invalid shortcut syntax: '$badName'."
    }
    $bothFlagsThrew = $false
    try {
        & "$PSScriptRoot\..\shellossus.ps1" -Install -ProfilePath $profileFile -Shortcut 's' -NoShortcut
    }
    catch {
        if ($_.Exception.Message -like '*Cannot specify both*') { $bothFlagsThrew = $true }
    }
    Assert-True $bothFlagsThrew 'Installer allowed both -Shortcut and -NoShortcut.'

    # 3. Conflict detection with existing Alias, Function, and Executable (via Get-Command -All).
    Set-Alias -Name 'sc_conflict_alias' -Value Get-ChildItem -Scope Global
    function global:sc_conflict_func { Write-Output 'user custom function' }
    $binDir = Join-Path $testRoot 'bin'
    New-Item -ItemType Directory -Path $binDir -Force | Out-Null
    $exeScript = Join-Path $binDir 'sc_conflict_exe.cmd'
    Set-Content -LiteralPath $exeScript -Value '@echo off' -Encoding Ascii
    Set-Content -LiteralPath (Join-Path $binDir 'sc_conflict_exe.ps1') -Value 'Write-Output "ext"' -Encoding Ascii
    $savedPath = $env:PATH
    $env:PATH = $binDir + [System.IO.Path]::PathSeparator + $env:PATH
    try {
        foreach ($conflictName in @('sc_conflict_alias', 'sc_conflict_func', 'sc_conflict_exe')) {
            $confThrew = $false
            try {
                & "$PSScriptRoot\..\shellossus.ps1" -Install -ProfilePath $profileFile -Shortcut $conflictName
            }
            catch {
                if ($_.Exception.Message -like "*conflicts with existing*") { $confThrew = $true }
            }
            Assert-True $confThrew "Installer did not reject conflicting command '$conflictName'."
        }

        # 4. Own previously installed shortcut function is recognized and NOT treated as a conflict on rerun.
        . $profileFile
        & "$PSScriptRoot\..\shellossus.ps1" -Install -ProfilePath $profileFile -Shortcut 'sss'
        $profileTextAfterRerun = Get-Content -LiteralPath $profileFile -Raw -Encoding UTF8
        Assert-True (((@($profileTextAfterRerun -split '(?m)^# >>> shellossus >>>\r?$').Count - 1) -eq 1) -and $profileTextAfterRerun.Contains('function global:sss')) 'Rerun with own existing shortcut failed or duplicated block.'

        # 5. Interactive flows: first install menu (conflict retry -> custom name) and reinstall menu (keep -> change -> remove).
        $interactiveProfile = Join-Path $testRoot 'interactive-profile.ps1'
        $global:readQueue = @('1', '4', 'bad name!', '4', 'shos_custom')
        Set-Alias -Name 's' -Value Get-Location -Scope Global
        function global:Read-Host {
            param($Prompt)
            if (-not $global:readQueue -or $global:readQueue.Count -eq 0) { return '5' }
            $next = $global:readQueue[0]
            if ($global:readQueue.Count -eq 1) { $global:readQueue = @() }
            else { $global:readQueue = @($global:readQueue[1..($global:readQueue.Count - 1)]) }
            return $next
        }
        try {
            # First install: '1' ('s') conflicts with alias 's', then '4' ('bad name!') fails syntax, then '4' ('shos_custom') succeeds.
            & "$PSScriptRoot\..\shellossus.ps1" -Install -ProfilePath $interactiveProfile
            $intText1 = Get-Content -LiteralPath $interactiveProfile -Raw -Encoding UTF8
            Assert-True ($intText1.Contains('function global:shos_custom')) 'Interactive first install with conflict retry and custom shortcut failed.'

            # Reinstall 1: '1' (Keep 'shos_custom').
            $global:readQueue = @('1')
            & "$PSScriptRoot\..\shellossus.ps1" -Install -ProfilePath $interactiveProfile
            $intText2 = Get-Content -LiteralPath $interactiveProfile -Raw -Encoding UTF8
            Assert-True ($intText2.Contains('function global:shos_custom') -and ((@($intText2 -split '(?m)^# >>> shellossus >>>\r?$').Count - 1) -eq 1)) 'Interactive reinstall keep shortcut failed.'

            # Reinstall 2: '2' (Change shortcut) -> '3' ('shos').
            $global:readQueue = @('2', '3')
            & "$PSScriptRoot\..\shellossus.ps1" -Install -ProfilePath $interactiveProfile
            $intText3 = Get-Content -LiteralPath $interactiveProfile -Raw -Encoding UTF8
            Assert-True ($intText3.Contains('function global:shos') -and (-not $intText3.Contains('function global:shos_custom'))) 'Interactive reinstall change shortcut failed.'

            # Reinstall 3: '3' (Remove shortcut).
            $global:readQueue = @('3')
            & "$PSScriptRoot\..\shellossus.ps1" -Install -ProfilePath $interactiveProfile
            $intText4 = Get-Content -LiteralPath $interactiveProfile -Raw -Encoding UTF8
            Assert-True ($intText4.Contains('function global:shellossus') -and (-not $intText4.Contains('function global:shos'))) 'Interactive reinstall remove shortcut failed.'
        }
        finally {
            Remove-Item Function:\global:Read-Host -ErrorAction SilentlyContinue
            Remove-Variable -Name readQueue -Scope Global -ErrorAction SilentlyContinue
            Remove-Item Alias:\s -Force -ErrorAction SilentlyContinue
        }

        # 6. Paths with spaces and full @args forwarding through registered functions.
        $spacedDir = Join-Path $testRoot 'Folder With Spaces'
        New-Item -ItemType Directory -Path $spacedDir -Force | Out-Null
        $spacedAgent = Join-Path $spacedDir 'shellossus.ps1'
        Set-Content -LiteralPath $spacedAgent -Value 'param([string]$Workspace, [string]$Prompt, [int]$MaxSteps) (@{ ws = $Workspace; prompt = $Prompt; steps = $MaxSteps } | ConvertTo-Json -Compress)' -Encoding Ascii
        $spacedProfile = Join-Path $spacedDir 'spaced profile.ps1'
        Invoke-AgentProfileInstall -AgentPath $spacedAgent -ProfilePath $spacedProfile -Shortcut 'shos_spaced'
        . $spacedProfile
        $forwardedRaw = shos_spaced -Workspace 'C:\Project With Spaces' -Prompt 'hello world' -MaxSteps 7
        $forwardedObj = $forwardedRaw | ConvertFrom-Json
        Assert-True ($forwardedObj.ws -eq 'C:\Project With Spaces' -and $forwardedObj.prompt -eq 'hello world' -and $forwardedObj.steps -eq 7) 'Shortcut function failed to forward arguments or path with spaces.'
    }
    finally {
        $env:PATH = $savedPath
        Remove-Item Alias:\sc_conflict_alias -Force -ErrorAction SilentlyContinue
        Remove-Item Function:\global:sc_conflict_func -Force -ErrorAction SilentlyContinue
        Remove-Item Function:\global:sss -Force -ErrorAction SilentlyContinue
        Remove-Item Function:\global:shellossus -Force -ErrorAction SilentlyContinue
        Remove-Item Function:\global:shos_spaced -Force -ErrorAction SilentlyContinue
    }

    # A profile write that cannot succeed must not announce that the command was registered.
    $installAgent = Join-Path $testRoot 'install-agent.ps1'
    Set-Content -LiteralPath $installAgent -Value "Write-Output 'agent'" -Encoding Ascii
    $installBlocker = Join-Path $testRoot 'install-parent-blocked'
    Set-Content -LiteralPath $installBlocker -Value 'not-a-directory' -Encoding Ascii
    $blockedProfile = Join-Path $installBlocker 'profile.ps1'
    $installResult = & {
        $ErrorActionPreference = 'Continue'
        $text = ''
        $threw = $false
        try {
            $chunks = @(Invoke-AgentProfileInstall -AgentPath $installAgent -ProfilePath $blockedProfile -Shortcut 'task10sc' *>&1)
            foreach ($chunk in $chunks) { $text += [string]$chunk + "`n" }
        }
        catch {
            $threw = $true
            $text += [string]$_.Exception.Message
        }
        @{ text = $text; threw = $threw }
    }
    Assert-True ($installResult.text -notlike '*Command registered*') ("A failed profile write printed Command registered. threw=$($installResult.threw)")
    Assert-True (-not (Test-Path -LiteralPath $blockedProfile)) 'A failed profile write still created the profile file.'
    Assert-True ((Get-Content -LiteralPath $installBlocker -Raw -Encoding UTF8).Trim() -eq 'not-a-directory') 'A failed profile write changed the blocked parent path.'

    # Subagent context=fork boundary safety and mutationEpoch advancement on subagent file modification.
    $script:AgentPermission = 'AutoEdit'
    Set-Content -LiteralPath (Join-Path $workspacePath 'fork-edit.txt') -Value 'v1' -Encoding UTF8 -NoNewline
    $script:forkTurnStep = 0
    $script:forkedSawPriorHistory = $false
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        Assert-True ($Headers.Authorization -ceq 'Bearer fake') 'The parent or its in-process subagent lost the turn credential.'
        $script:forkTurnStep++
        $pObj = $Body | ConvertFrom-Json
        if ($script:forkTurnStep -eq 1) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = 'fk-r1'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"fork-edit.txt"}' } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:forkTurnStep -eq 2) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = 'fk-sub'; type = 'function'; function = @{ name = 'run_agent'; arguments = '{"role":"craft","context":"fork","prompt":"Edit fork-edit.txt based on prior history"}' } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:forkTurnStep -eq 3) {
            $allTxt = ($pObj.messages | ForEach-Object { [string]$_.content }) -join "`n"
            if ($allTxt.Contains('PRIOR_SECRET_CONTEXT')) { $script:forkedSawPriorHistory = $true }
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = 'fk-e1'; type = 'function'; function = @{ name = 'edit_file'; arguments = '{"path":"fork-edit.txt","old_text":"v1","new_text":"v2"}' } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:forkTurnStep -eq 4) {
            $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Subagent updated fork-edit.txt to v2.' } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:forkTurnStep -eq 5) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = 'fk-r2'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"fork-edit.txt"}' } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        else {
            $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Verified v2 after subagent edit.' } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
    }
    $forkParentState = @{
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'Remember PRIOR_SECRET_CONTEXT' },
            @{ role = 'assistant'; content = 'Noted.' },
            @{ role = 'user'; content = 'Read, delegate edit, and re-read fork-edit.txt' }
        )
    }
    Invoke-AgentTurn -State $forkParentState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 6 -MaxRepeatCalls 2
    Assert-True (-not (Get-Variable -Name ActiveApiKey -Scope Script -ErrorAction SilentlyContinue)) 'A completed library turn retained its credential in script scope.'
    Assert-True ($script:forkedSawPriorHistory -and (-not $forkParentState.loop_detected) -and $forkParentState.messages[-1].content -eq 'Verified v2 after subagent edit.') 'run_agent context=fork or mutationEpoch advancement after subagent edit failed.'
    $forkReport = ($forkParentState.messages | Where-Object { $_.tool_call_id -eq 'fk-sub' }).content | ConvertFrom-Json
    Assert-True ($forkReport.steps_used -eq 2 -and $forkReport.output -eq 'Subagent updated fork-edit.txt to v2.') 'Forked subagent counted parent steps or lost its own reply.'
    Assert-True ($forkReport.modified_files.Count -eq 1 -and $forkReport.modified_files[0] -eq 'fork-edit.txt') 'Forked subagent did not report its own edit.'
    $script:AgentPermission = 'Ask'

    # TUI REPL command alias resolution, status dashboard card, and tree card rendering.
    Assert-True ((Resolve-ReplCommandAlias -InputText '?') -eq '/help') 'Alias ? -> /help failed.'
    Assert-True ((Resolve-ReplCommandAlias -InputText '/p AutoEdit') -eq '/permission AutoEdit') 'Alias /p AutoEdit -> /permission AutoEdit failed.'
    Assert-True ((Resolve-ReplCommandAlias -InputText '/m glm-5') -eq '/model glm-5') 'Alias /m -> /model failed.'
    Assert-True ((Resolve-ReplCommandAlias -InputText '/u') -eq '/undo') 'Alias /u -> /undo failed.'
    Assert-True ((Resolve-ReplCommandAlias -InputText '/t e0002') -eq '/tree e0002') 'Alias /t -> /tree failed.'
    Assert-True ((Resolve-ReplCommandAlias -InputText '/ctx 128k 80k') -eq '/context 128k 80k') 'Alias /ctx -> /context failed.'
    Assert-True ((Resolve-ReplCommandAlias -InputText '/mem') -eq '/memory') 'Alias /mem -> /memory failed.'
    Assert-True ((Resolve-ReplCommandAlias -InputText '/mem add invariant') -eq '/memory add invariant') 'Alias /mem add -> /memory add failed.'

    Ensure-SessionTree -State $forkParentState
    $statusCard = @(Format-TuiStatusCard -State $forkParentState -Model 'test-model' -MaxSteps 50 -SessionFile 'test.jsonl' -UndoCount 1)
    $plainStatus = ($statusCard | ForEach-Object { Strip-AnsiCodes -Text $_ }) -join "`n"
    Assert-True ($plainStatus.Contains('test-model') -and $plainStatus.Contains('Ask') -and $plainStatus.Contains('128.0k') -and $plainStatus.Contains('96.0k') -and $plainStatus.Contains('test.jsonl')) "Format-TuiStatusCard output unexpected: $plainStatus"

    $treeCard = @(Format-TuiTreeCard -State $forkParentState)
    $plainTree = ($treeCard | ForEach-Object { Strip-AnsiCodes -Text $_ }) -join "`n"
    Assert-True ($plainTree.Contains('e0001') -and $plainTree.Contains('(root)')) "Format-TuiTreeCard output unexpected: $plainTree"

    # Non-ASCII JSON payload escaping (prevents Windows PowerShell 5.1 UTF-8 BOM / codepage 400 Bad Request).
    $cyrText = ([string][char]0x0447) + ([string][char]0x0442) + ([string][char]0x043E) + '?'
    $rawPayload = (@{ model = 'test-model'; messages = @(@{ role = 'user'; content = $cyrText }) } | ConvertTo-Json -Depth 10 -Compress)
    $asciiPayload = ConvertTo-AsciiJson -Json $rawPayload
    Assert-True ($asciiPayload -notmatch '[^\x00-\x7F]') "ConvertTo-AsciiJson left non-ASCII chars: $asciiPayload"
    Assert-True ($asciiPayload.Contains('\u0447\u0442\u043e?')) "ConvertTo-AsciiJson did not escape Cyrillic as expected: $asciiPayload"
    $parsedPayload = $asciiPayload | ConvertFrom-Json -ErrorAction Stop
    Assert-True ([string]$parsedPayload.messages[0].content -eq $cyrText) 'ConvertTo-AsciiJson round-trip failed.'

    # Regression: -Setup preserves saved SHELLOSSUS_WORKSPACE, SHELLOSSUS_CONTEXT_WINDOW, SHELLOSSUS_COMPACT_THRESHOLD, and SHELLOSSUS_THEME when Enter is pressed.
    $setupCfgFile = Join-Path $testRoot 'setup-preserve.env'
    Save-AgentConfig -Path $setupCfgFile -Config @{
        SHELLOSSUS_BASE_URL = 'https://saved.invalid/v1'
        SHELLOSSUS_MODEL = 'saved-model'
        SHELLOSSUS_API_KEY = 'saved-key'
        SHELLOSSUS_WORKSPACE = 'C:\SavedWorkspace'
        SHELLOSSUS_CONTEXT_WINDOW = '64k'
        SHELLOSSUS_COMPACT_THRESHOLD = '48k'
        SHELLOSSUS_THEME = 'dracula'
    }
    $global:setupReadQueue = @('', 'updated-model', '', '')
    function global:Read-Host {
        param($Prompt, [switch]$AsSecureString)
        if (-not $global:setupReadQueue -or $global:setupReadQueue.Count -eq 0) { return '' }
        $next = $global:setupReadQueue[0]
        if ($global:setupReadQueue.Count -eq 1) { $global:setupReadQueue = @() }
        else { $global:setupReadQueue = @($global:setupReadQueue[1..($global:setupReadQueue.Count - 1)]) }
        if ($Prompt -eq 'API key') {
            Assert-True $AsSecureString 'Setup requested a visible key.'
            if ($next) { return (ConvertTo-SecureString -String $next -AsPlainText -Force) }
            return
        }
        return $next
    }
    try {
        & "$PSScriptRoot\..\shellossus.ps1" -Setup -ConfigPath $setupCfgFile
        $afterSetupCfg = Read-AgentConfig -Path $setupCfgFile
        Assert-True ($afterSetupCfg.SHELLOSSUS_BASE_URL -eq 'https://saved.invalid/v1' -and $afterSetupCfg.SHELLOSSUS_MODEL -eq 'updated-model' -and $afterSetupCfg.SHELLOSSUS_API_KEY -eq 'saved-key' -and $afterSetupCfg.SHELLOSSUS_WORKSPACE -eq 'C:\SavedWorkspace' -and $afterSetupCfg.SHELLOSSUS_CONTEXT_WINDOW -eq '64k' -and $afterSetupCfg.SHELLOSSUS_COMPACT_THRESHOLD -eq '48k' -and $afterSetupCfg.SHELLOSSUS_THEME -eq 'dracula') '-Setup failed to preserve existing workspace or optional settings on Enter.'
    }
    finally {
        Remove-Item Function:\global:Read-Host -ErrorAction SilentlyContinue
        Remove-Variable -Name setupReadQueue -Scope Global -ErrorAction SilentlyContinue
        $null = Set-AgentTheme -Name 'gruvbox-material'
    }

    # -Setup must reach the wizard when the existing config cannot be parsed.
    # A broken config outside -Setup and -Doctor still fails.
    $task10Script = "$PSScriptRoot\..\shellossus.ps1"
    $task10BadCfg = Join-Path $testRoot 'task10-broken.env'
    Set-Content -LiteralPath $task10BadCfg -Value 'NOT_A_VALID_LINE=1' -Encoding Ascii
    $task10PlainThrew = $false
    $task10PlainMsg = ''
    try {
        & $task10Script -ConfigPath $task10BadCfg -Workspace $workspacePath -Prompt 'hello' -NoSession
    }
    catch {
        $task10PlainThrew = $true
        $task10PlainMsg = [string]$_.Exception.Message
    }
    Assert-True ($task10PlainThrew -and $task10PlainMsg -like '*Invalid config entry*') 'Broken config outside -Setup and -Doctor did not fail with the parse error.'
    $global:task10Prompts = @()
    $global:task10ReadQueue = @('https://api.example/v1', 'task10-model', 'task10-key', '')
    function global:Read-Host {
        param($Prompt, [switch]$AsSecureString)
        $global:task10Prompts += [string]$Prompt
        if (-not $global:task10ReadQueue -or $global:task10ReadQueue.Count -eq 0) { return '' }
        $next = $global:task10ReadQueue[0]
        if ($global:task10ReadQueue.Count -eq 1) { $global:task10ReadQueue = @() }
        else { $global:task10ReadQueue = @($global:task10ReadQueue[1..($global:task10ReadQueue.Count - 1)]) }
        if ($Prompt -eq 'API key') {
            Assert-True $AsSecureString 'Setup requested a visible key.'
            if ($next) { return (ConvertTo-SecureString -String $next -AsPlainText -Force) }
            return
        }
        return $next
    }
    $task10SetupThrew = $false
    $task10SetupMsg = ''
    try {
        & $task10Script -Setup -ConfigPath $task10BadCfg -Workspace $workspacePath
    }
    catch {
        $task10SetupThrew = $true
        $task10SetupMsg = [string]$_.Exception.Message
    }
    finally {
        Remove-Item Function:\global:Read-Host -ErrorAction SilentlyContinue
        Remove-Variable -Name task10ReadQueue -Scope Global -ErrorAction SilentlyContinue
    }
    Assert-True ((-not $task10SetupThrew) -and ($global:task10Prompts.Count -ge 1) -and ($global:task10Prompts[0] -like '*API base URL*')) ("-Setup with an invalid config did not reach the wizard. prompts=$($global:task10Prompts.Count) error=$task10SetupMsg")
    $task10Saved = Read-AgentConfig -Path $task10BadCfg
    Assert-True ($task10Saved.SHELLOSSUS_BASE_URL -eq 'https://api.example/v1' -and $task10Saved.SHELLOSSUS_MODEL -eq 'task10-model' -and $task10Saved.SHELLOSSUS_API_KEY -eq 'task10-key') '-Setup wizard did not save settings after an invalid config.'
    Remove-Variable -Name task10Prompts -Scope Global -ErrorAction SilentlyContinue

    $task10Unread = Join-Path $testRoot 'task10-unreadable-config'
    New-Item -ItemType Directory -Path $task10Unread -Force | Out-Null
    $task10UnreadPlain = $false
    try {
        & $task10Script -ConfigPath $task10Unread -Workspace $workspacePath -Prompt 'hello' -NoSession
    }
    catch { $task10UnreadPlain = $true }
    Assert-True $task10UnreadPlain 'Unreadable config outside -Setup and -Doctor did not fail.'
    $global:task10Prompts = @()
    $global:task10ReadQueue = @('https://api.example/v1', 'task10-model', 'task10-key', '')
    function global:Read-Host {
        param($Prompt, [switch]$AsSecureString)
        $global:task10Prompts += [string]$Prompt
        if (-not $global:task10ReadQueue -or $global:task10ReadQueue.Count -eq 0) { return '' }
        $next = $global:task10ReadQueue[0]
        if ($global:task10ReadQueue.Count -eq 1) { $global:task10ReadQueue = @() }
        else { $global:task10ReadQueue = @($global:task10ReadQueue[1..($global:task10ReadQueue.Count - 1)]) }
        if ($Prompt -eq 'API key') {
            Assert-True $AsSecureString 'Setup requested a visible key.'
            if ($next) { return (ConvertTo-SecureString -String $next -AsPlainText -Force) }
            return
        }
        return $next
    }
    $task10DirMsg = ''
    try {
        & $task10Script -Setup -ConfigPath $task10Unread -Workspace $workspacePath
    }
    catch {
        $task10DirMsg = [string]$_.Exception.Message
    }
    finally {
        Remove-Item Function:\global:Read-Host -ErrorAction SilentlyContinue
        Remove-Variable -Name task10ReadQueue -Scope Global -ErrorAction SilentlyContinue
    }
    Assert-True (($global:task10Prompts.Count -ge 1) -and ($global:task10Prompts[0] -like '*API base URL*')) ("-Setup with an unreadable config did not print the setup prompt. prompts=$($global:task10Prompts.Count) error=$task10DirMsg")
    Remove-Variable -Name task10Prompts -Scope Global -ErrorAction SilentlyContinue

    # Regression: memory tool mutations advance $mutationEpoch and update $State.messages[0].content during Invoke-AgentTurn.
    $script:memTurnStep = 0
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $script:memTurnStep++
        if ($script:memTurnStep -eq 1) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{ content = ''; tool_calls = @(@{ id = 'mv-1'; type = 'function'; function = @{ name = 'memory'; arguments = '{"action":"view"}' } }) } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:memTurnStep -eq 2) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{ content = ''; tool_calls = @(@{ id = 'ma-1'; type = 'function'; function = @{ name = 'memory'; arguments = '{"action":"append","content":"Turn memory rule"}' } }) } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:memTurnStep -eq 3) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{ content = ''; tool_calls = @(@{ id = 'mv-2'; type = 'function'; function = @{ name = 'memory'; arguments = '{"action":"view"}' } }) } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        else {
            $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Memory turn ok.' } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
    }
    $memTurnState = @{
        workspace = $workspacePath
        messages = @(
            @{ role = 'system'; content = (Build-SystemPrompt -Root $workspacePath -ConfigDir '') },
            @{ role = 'user'; content = 'View, append, and view memory' }
        )
    }
    $prevPermMemTurn = $script:AgentPermission
    $script:AgentPermission = 'AutoEdit'
    try {
        Invoke-AgentTurn -State $memTurnState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 6 -MaxRepeatCalls 2
    }
    finally {
        $script:AgentPermission = $prevPermMemTurn
    }
    Assert-True ((-not $memTurnState.loop_detected) -and $memTurnState.messages[-1].content -eq 'Memory turn ok.' -and $memTurnState.messages[0].content.Contains('Turn memory rule')) 'Invoke-AgentTurn did not advance mutationEpoch or update system prompt after memory append.'

    # Regression (Item 7d): After context compaction removes old role='tool' messages from $State.messages,
    # Invoke-AgentTurn must remember that scoped AGENTS.md instructions were already delivered and not re-block with instructions_required.
    $scopedCompDir = Join-Path $workspacePath 'scoped-compact/sub'
    New-Item -ItemType Directory -Path $scopedCompDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $workspacePath 'scoped-compact/AGENTS.md') -Value 'Scoped compact parent rule.' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $scopedCompDir 'data.txt') -Value 'initial-data' -Encoding UTF8
    $script:scTurnStep = 0
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $payload = $Body | ConvertFrom-Json
        if ($payload.messages[0].content -like '*context compaction assistant*') {
            $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = "## Goal`nCompacted scoped history" } }) } | ConvertTo-Json -Depth 10 -Compress
            Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
            return
        }
        $script:scTurnStep++
        if ($script:scTurnStep -eq 1) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{ content = ''; tool_calls = @(@{ id = 'sc-r1'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"scoped-compact/sub/data.txt"}' } }) } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:scTurnStep -eq 2) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{ content = ''; tool_calls = @(@{ id = 'sc-r2'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"scoped-compact/sub/data.txt"}' } }) } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:scTurnStep -eq 3) {
            $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'First scoped read done.' } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:scTurnStep -eq 4) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{ content = ''; tool_calls = @(@{ id = 'sc-w1'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"scoped-compact/sub/after-compact.txt","content":"ok-after-compact"}' } }) } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        else {
            $lastToolRes = $payload.messages[-1].content | ConvertFrom-Json
            Assert-True ($lastToolRes.status -eq 'written') "Expected status=written after compaction without re-triggering instructions_required, got: $($payload.messages[-1].content)"
            $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Post-compact write succeeded immediately.' } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
    }
    $script:AgentPermission = 'AutoEdit'
    $scState = @{
        workspace = $workspacePath
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'Read scoped file' }
        )
    }
    Invoke-AgentTurn -State $scState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 5
    $scState.messages += @(
        @{ role = 'user'; content = 'Filler turn' },
        @{ role = 'assistant'; content = 'Filler reply' }
    )
    $didScCompact = Invoke-AgentCompact -State $scState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -KeepRecent 2
    Assert-True ($didScCompact -and (@($scState.messages | Where-Object { $_.role -eq 'tool' }).Count -eq 0)) 'Compaction did not remove old tool messages from $State.messages.'
    $scState.messages += @{ role = 'user'; content = 'Now write in same scoped dir after compaction' }
    Invoke-AgentTurn -State $scState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 4
    Assert-True ((Test-Path -LiteralPath (Join-Path $scopedCompDir 'after-compact.txt')) -and $scState.messages[-1].content -eq 'Post-compact write succeeded immediately.') 'Scoped AGENTS.md check re-blocked file tool call after compaction.'
    $script:AgentPermission = 'Ask'
    Remove-Item -LiteralPath (Join-Path $workspacePath 'scoped-compact') -Recurse -Force

    # Regression: Scoped AGENTS.md interception (status='instructions_required') does not consume the loop-guard repetition budget.
    $scopedRepDir = Join-Path $workspacePath 'scoped-repeat/nested'
    New-Item -ItemType Directory -Path $scopedRepDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $workspacePath 'scoped-repeat/AGENTS.md') -Value 'Scoped repeat rule.' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $scopedRepDir 'input.txt') -Value 'scoped-input-content' -Encoding UTF8
    $script:srStep = 0
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $script:srStep++
        $payload = $Body | ConvertFrom-Json
        if ($script:srStep -eq 1) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{ content = ''; tool_calls = @(@{ id = 'sr-r1'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"scoped-repeat/nested/input.txt"}' } }) } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:srStep -eq 2) {
            $firstToolRes = $payload.messages[-1].content | ConvertFrom-Json
            Assert-True ($firstToolRes.status -eq 'instructions_required') "Expected first scoped read_file to return instructions_required, got: $($payload.messages[-1].content)"
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{ content = ''; tool_calls = @(@{ id = 'sr-r2'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"scoped-repeat/nested/input.txt"}' } }) } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        else {
            $secondToolRes = $payload.messages[-1].content | ConvertFrom-Json
            Assert-True ($secondToolRes.status -ne 'repeated_call_warning' -and ([string]$secondToolRes.text).Contains('scoped-input-content')) "Expected immediate retry after instructions_required to succeed with MaxRepeatCalls=2, got: $($payload.messages[-1].content)"
            $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Scoped retry read succeeded.' } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
    }
    $srState = @{
        workspace = $workspacePath
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'Read scoped file with MaxRepeatCalls=2' }
        )
    }
    Invoke-AgentTurn -State $srState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 4 -MaxRepeatCalls 2
    Assert-True ($script:srStep -eq 3 -and (-not $srState.loop_detected) -and $srState.messages[-1].content -eq 'Scoped retry read succeeded.') 'Scoped instructions_required interception falsely triggered loop-guard penalty on immediate retry.'
    Remove-Item -LiteralPath (Join-Path $workspacePath 'scoped-repeat') -Recurse -Force

    # Regression (Item 11): REPL /memory command (Invoke-ReplMemoryCommand) supports workspace & global scopes and view/add/set/clear/all actions.
    $replMemCfgDir = Join-Path $testRoot 'repl-mem-global'
    New-Item -ItemType Directory -Path $replMemCfgDir -Force | Out-Null
    $replMemState = @{
        workspace = $workspacePath
        messages = @(
            @{ role = 'system'; content = (Build-SystemPrompt -Root $workspacePath -ConfigDir $replMemCfgDir) },
            @{ role = 'user'; content = 'hello' }
        )
    }
    Invoke-ReplMemoryCommand -State $replMemState -RootPath $workspacePath -ConfigDir $replMemCfgDir -MemArg 'global add Global pref 1'
    $globalMemFile = Join-Path $replMemCfgDir 'MEMORY.md'
    Assert-True ((Test-Path -LiteralPath $globalMemFile) -and (Get-Content -LiteralPath $globalMemFile -Raw).Contains('Global pref 1') -and $replMemState.messages[0].content.Contains('Global pref 1')) 'Invoke-ReplMemoryCommand global add failed.'
    Invoke-ReplMemoryCommand -State $replMemState -RootPath $workspacePath -ConfigDir $replMemCfgDir -MemArg 'global set # Global Replaced'
    Assert-True ((Get-Content -LiteralPath $globalMemFile -Raw).Contains('# Global Replaced') -and (-not (Get-Content -LiteralPath $globalMemFile -Raw).Contains('Global pref 1')) -and $replMemState.messages[0].content.Contains('# Global Replaced')) 'Invoke-ReplMemoryCommand global set failed.'
    Invoke-ReplMemoryCommand -State $replMemState -RootPath $workspacePath -ConfigDir $replMemCfgDir -MemArg 'set # Workspace Replaced'
    $wsMemFile = Join-Path $workspacePath '.shellossus/MEMORY.md'
    Assert-True ((Test-Path -LiteralPath $wsMemFile) -and (Get-Content -LiteralPath $wsMemFile -Raw).Contains('# Workspace Replaced') -and $replMemState.messages[0].content.Contains('# Workspace Replaced')) 'Invoke-ReplMemoryCommand workspace set failed.'
    Invoke-ReplMemoryCommand -State $replMemState -RootPath $workspacePath -ConfigDir $replMemCfgDir -MemArg 'global view'
    Invoke-ReplMemoryCommand -State $replMemState -RootPath $workspacePath -ConfigDir $replMemCfgDir -MemArg 'all'
    Invoke-ReplMemoryCommand -State $replMemState -RootPath $workspacePath -ConfigDir $replMemCfgDir -MemArg 'global clear'
    Assert-True ((-not (Test-Path -LiteralPath $globalMemFile)) -and (-not $replMemState.messages[0].content.Contains('# Global Replaced')) -and $replMemState.messages[0].content.Contains('# Workspace Replaced')) 'Invoke-ReplMemoryCommand global clear failed.'
    Invoke-ReplMemoryCommand -State $replMemState -RootPath $workspacePath -ConfigDir $replMemCfgDir -MemArg 'clear'
    Assert-True (-not (Test-Path -LiteralPath $wsMemFile)) 'Invoke-ReplMemoryCommand workspace clear failed.'

    # Regression (Task 6): Copy-SessionHashtableArray produces independent hashtable copies, and single-shot -Prompt rolls back writes and emits turn_end status='error' on failure.
    $copyTestState = @{
        messages = @(
            @{ role = 'system'; content = 'original-sys' },
            @{ role = 'user'; content = 'original-user' }
        )
        tree_entries = @(
            @{ id = 'e0001'; parent_id = $null; role = 'user'; content = 'original-user' }
        )
    }
    $beforeTurnSnap = @(Copy-SessionHashtableArray -Items $copyTestState.messages)
    $beforeTreeSnap = @(Copy-SessionHashtableArray -Items $copyTestState.tree_entries)
    $copyTestState.messages[0].content = 'mutated-sys'
    $copyTestState.tree_entries[0].content = 'mutated-user'
    Assert-True ($beforeTurnSnap.Count -eq 2 -and ($beforeTurnSnap[0] -is [hashtable]) -and $beforeTurnSnap[0].content -eq 'original-sys' -and $beforeTreeSnap.Count -eq 1 -and ($beforeTreeSnap[0] -is [hashtable]) -and $beforeTreeSnap[0].content -eq 'original-user') 'Copy-SessionHashtableArray did not deep-copy session hashtables.'

    $singleShotRollbackFile = Join-Path $workspacePath 'single-shot-rollback.txt'
    $global:ssStep = 0
    $global:ssSawFile = $false
    $global:ssJsonLines = @()
    $global:ssTargetFile = $singleShotRollbackFile
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $global:ssStep++
        if ($global:ssStep -eq 1) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = 'ss-w1'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"single-shot-rollback.txt","content":"temp-data"}' } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
            Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
            return
        }
        if (Test-Path -LiteralPath $global:ssTargetFile) { $global:ssSawFile = $true }
        throw 'HTTP 500 Internal Server Error'
    }
    function Start-Sleep {
        param($Seconds, $Milliseconds)
    }
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
        $text = ($Object | ForEach-Object { [string]$_ }) -join ' '
        if ($text.Trim()) { $global:ssJsonLines += $text }
    }
    $ssThrew = $false
    try {
        & "$PSScriptRoot\..\shellossus.ps1" -Workspace $workspacePath -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -Prompt 'Write file then fail' -Permission AutoEdit -Mode json -NoSession -ConfigPath $setupCfgFile
    }
    catch {
        if ($_.Exception.Message -like '*500*') { $ssThrew = $true }
    }
    finally {
        Remove-Item Function:\Start-Sleep -ErrorAction SilentlyContinue
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
    }
    try {
        Assert-True ($ssThrew -and $global:ssSawFile) "Single-shot -Prompt test did not execute step 1 write followed by step 2 HTTP 500 failure (step=$($global:ssStep), sawFile=$($global:ssSawFile), threw=$ssThrew)."
        Assert-True (-not (Test-Path -LiteralPath $singleShotRollbackFile)) 'Single-shot -Prompt failure did not roll back file created during turn.'
        Assert-True ($global:ssJsonLines.Count -ge 2) 'Single-shot -Prompt in JSON mode did not emit JSON events.'
        $lastSsEv = $global:ssJsonLines[-1] | ConvertFrom-Json -ErrorAction Stop
        Assert-True ($lastSsEv.type -eq 'turn_end' -and $lastSsEv.status -eq 'error' -and $lastSsEv.error -like '*500*') "Single-shot -Prompt failure did not emit turn_end status='error' event: $($global:ssJsonLines[-1])"
    }
    finally {
        Remove-Variable -Name ssStep, ssSawFile, ssJsonLines, ssTargetFile -Scope Global -ErrorAction SilentlyContinue
    }

    # Regression: REPL !cmd shortcut interpolates the actual command string into conversation context (not literal $cmdStr).
    $bangSessDir = Join-Path $testRoot 'bang-sessions'
    New-Item -ItemType Directory -Path $bangSessDir -Force | Out-Null
    $bangSessFile = Join-Path $bangSessDir 'bang-test.jsonl'
    $global:bangReadQueue = @('!Write-Output "bang-check-42"', '/exit')
    function global:Read-Host {
        param($Prompt)
        if (-not $global:bangReadQueue -or $global:bangReadQueue.Count -eq 0) { return '/exit' }
        $next = $global:bangReadQueue[0]
        if ($global:bangReadQueue.Count -eq 1) { $global:bangReadQueue = @() }
        else { $global:bangReadQueue = @($global:bangReadQueue[1..($global:bangReadQueue.Count - 1)]) }
        return $next
    }
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
    }
    try {
        & "$PSScriptRoot\..\shellossus.ps1" -Workspace $workspacePath -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -Session $bangSessFile -SessionDir $bangSessDir -ConfigPath $setupCfgFile
    }
    finally {
        Remove-Item Function:\global:Read-Host -ErrorAction SilentlyContinue
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        Remove-Variable -Name bangReadQueue -Scope Global -ErrorAction SilentlyContinue
    }
    Assert-True (Test-Path -LiteralPath $bangSessFile) 'REPL !cmd session file was not saved.'
    $bangLoadedState = @{ session_id = ''; workspace = $workspacePath; model = 'test-model'; messages = @() }
    Invoke-SessionResume -SessionFile $bangSessFile -State $bangLoadedState -CurrentWorkspace $workspacePath | Out-Null
    $bangUserMsgs = @($bangLoadedState.messages | Where-Object { $_.role -eq 'user' })
    Assert-True ($bangUserMsgs.Count -eq 1) "Expected 1 user message from !cmd in session history, got $($bangUserMsgs.Count)."
    $bangContent = [string]$bangUserMsgs[0].content
    Assert-True ($bangContent.Contains('[Shell command Write-Output "bang-check-42" exit=0]') -and (-not $bangContent.Contains('$cmdStr')) -and $bangContent.Contains('bang-check-42')) "REPL !cmd message did not interpolate command string properly: $bangContent"

    # Regression (Task 2): CLI -Export works offline without BaseUrl/Model/ApiKey for -Session, -Continue, and shorthand .jsonl -> .html,
    # supports both .html and .jsonl targets, does not hijack existing output .jsonl when -Session/-Continue is passed, and enforces -CurrentWorkspace.
    $expSessDir = Join-Path $testRoot 'export-sessions'
    New-Item -ItemType Directory -Path $expSessDir -Force | Out-Null
    $expSavedJsonl = Join-Path $expSessDir 'sess-export-source.jsonl'
    $expSourceState = @{
        session_id = 'sess-export-source'
        session_name = 'Offline Export Test'
        workspace = $workspacePath
        model = 'offline-saved-model'
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'Export question 101' },
            @{ role = 'assistant'; content = 'Export answer 202' }
        )
    }
    Save-AgentSession -SessionFile $expSavedJsonl -State $expSourceState -Workspace $workspacePath -Model 'offline-saved-model' -SessionId 'sess-export-source'
    $emptyCfgFile = Join-Path $testRoot 'empty-export.env'
    Set-Content -LiteralPath $emptyCfgFile -Value '' -Encoding Ascii -NoNewline

    $savedExpEnv = @{
        SHELLOSSUS_BASE_URL = $env:SHELLOSSUS_BASE_URL
        SHELLOSSUS_MODEL = $env:SHELLOSSUS_MODEL
        SHELLOSSUS_API_KEY = $env:SHELLOSSUS_API_KEY
    }
    $env:SHELLOSSUS_BASE_URL = $null
    $env:SHELLOSSUS_MODEL = $null
    $env:SHELLOSSUS_API_KEY = $null
    function global:Read-Host {
        param($Prompt)
        throw "Unexpected Read-Host prompt during offline -Export: $Prompt"
    }
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
    }
    try {
        # 1. -Session <saved.jsonl> -Export <out.html> without BaseUrl/Model/ApiKey produces valid HTML.
        $outSessHtml = Join-Path $testRoot 'exported-from-session.html'
        & "$PSScriptRoot\..\shellossus.ps1" -Workspace $workspacePath -Session $expSavedJsonl -Export $outSessHtml -ConfigPath $emptyCfgFile
        Assert-True (Test-Path -LiteralPath $outSessHtml) '-Session -Export <out.html> did not create HTML file.'
        $outSessHtmlText = Get-Content -LiteralPath $outSessHtml -Raw -Encoding UTF8
        Assert-True ($outSessHtmlText.Contains('<!DOCTYPE html>') -and $outSessHtmlText.Contains('Export question 101') -and $outSessHtmlText.Contains('Export answer 202') -and $outSessHtmlText.Contains('offline-saved-model')) "-Session -Export <out.html> content invalid: $outSessHtmlText"

        # 2. -Continue -Export <out.jsonl> without BaseUrl/Model/ApiKey produces valid JSONL (not HTML), even if <out.jsonl> already exists.
        $outContJsonl = Join-Path $testRoot 'exported-from-continue.jsonl'
        Set-Content -LiteralPath $outContJsonl -Value 'stale-placeholder' -Encoding Ascii
        & "$PSScriptRoot\..\shellossus.ps1" -Workspace $workspacePath -Continue -SessionDir $expSessDir -Export $outContJsonl -ConfigPath $emptyCfgFile
        Assert-True (Test-Path -LiteralPath $outContJsonl) '-Continue -Export <out.jsonl> did not write JSONL file.'
        $outContLines = @(Get-Content -LiteralPath $outContJsonl -Encoding UTF8 | Where-Object { $_.Trim() })
        Assert-True ($outContLines.Count -ge 3) "Expected at least 3 JSONL lines in exported session, got $($outContLines.Count)."
        $firstMeta = $outContLines[0] | ConvertFrom-Json -ErrorAction Stop
        $outContRaw = Get-Content -LiteralPath $outContJsonl -Raw -Encoding UTF8
        Assert-True ($firstMeta.type -eq 'session_meta' -and $firstMeta.model -eq 'offline-saved-model' -and (-not $outContRaw.Contains('<!DOCTYPE html>')) -and $outContRaw.Contains('Export answer 202')) "-Continue -Export <out.jsonl> did not produce valid JSONL export: $outContRaw"

        # 3. Shorthand -Export <existing.jsonl> converts to <existing.html> and enforces -CurrentWorkspace.
        $shorthandHtml = $expSavedJsonl -replace '\.jsonl$', '.html'
        if (Test-Path -LiteralPath $shorthandHtml) { Remove-Item -LiteralPath $shorthandHtml -Force }
        & "$PSScriptRoot\..\shellossus.ps1" -Workspace $workspacePath -Export $expSavedJsonl -ConfigPath $emptyCfgFile
        Assert-True (Test-Path -LiteralPath $shorthandHtml) 'Shorthand -Export <existing.jsonl> did not create <existing.html>.'
        $shorthandHtmlText = Get-Content -LiteralPath $shorthandHtml -Raw -Encoding UTF8
        Assert-True ($shorthandHtmlText.Contains('<!DOCTYPE html>') -and $shorthandHtmlText.Contains('Export answer 202')) 'Shorthand -Export <existing.jsonl> HTML content invalid.'

        $otherExportWs = Join-Path $testRoot 'other-export-ws'
        New-Item -ItemType Directory -Path $otherExportWs -Force | Out-Null
        $wrongWsThrew = $false
        try {
            & "$PSScriptRoot\..\shellossus.ps1" -Workspace $otherExportWs -Export $expSavedJsonl -ConfigPath $emptyCfgFile
        }
        catch {
            if ($_.Exception.Message -like '*different workspace*') { $wrongWsThrew = $true }
        }
        Assert-True $wrongWsThrew 'Shorthand -Export <existing.jsonl> did not enforce -CurrentWorkspace.'
    }
    finally {
        $env:SHELLOSSUS_BASE_URL = $savedExpEnv.SHELLOSSUS_BASE_URL
        $env:SHELLOSSUS_MODEL = $savedExpEnv.SHELLOSSUS_MODEL
        $env:SHELLOSSUS_API_KEY = $savedExpEnv.SHELLOSSUS_API_KEY
        Remove-Item Function:\global:Read-Host -ErrorAction SilentlyContinue
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
    }

    # Regression (Task 4): Single-shot -Prompt and REPL (/new and /exit) clean up .tmp undo backup files when /undo is not called.
    $bakTargetFile = Join-Path $workspacePath 'backup-cleanup-target.txt'
    Set-Content -LiteralPath $bakTargetFile -Value 'line-v0' -Encoding UTF8 -NoNewline
    $global:bakStep = 0
    $global:ssBackupPath = ''
    $global:ssBackupExistedDuringTurn = $false
    $global:replBackup1Path = ''
    $global:replBackup1ExistedDuringTurn1 = $false
    $global:replBackup1ExistedAfterNew = $true
    $global:replBackup2Path = ''
    $global:replBackup2ExistedDuringTurn2 = $false
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $global:bakStep++
        $payload = $Body | ConvertFrom-Json
        if ($global:bakStep -eq 1) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = 'bk-ss-1'; type = 'function'; function = @{ name = 'edit_file'; arguments = '{"path":"backup-cleanup-target.txt","old_text":"line-v0","new_text":"line-v1"}' } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($global:bakStep -eq 2) {
            $toolRes = $payload.messages[-1].content | ConvertFrom-Json
            $global:ssBackupPath = [string]$toolRes.backup
            if ($global:ssBackupPath -and (Test-Path -LiteralPath $global:ssBackupPath)) {
                $global:ssBackupExistedDuringTurn = $true
            }
            $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Single-shot edit complete.' } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($global:bakStep -eq 3) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = 'bk-rp-1'; type = 'function'; function = @{ name = 'edit_file'; arguments = '{"path":"backup-cleanup-target.txt","old_text":"line-v1","new_text":"line-v2"}' } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($global:bakStep -eq 4) {
            $toolRes = $payload.messages[-1].content | ConvertFrom-Json
            $global:replBackup1Path = [string]$toolRes.backup
            if ($global:replBackup1Path -and (Test-Path -LiteralPath $global:replBackup1Path)) {
                $global:replBackup1ExistedDuringTurn1 = $true
            }
            $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'REPL turn 1 edit complete.' } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($global:bakStep -eq 5) {
            $global:replBackup1ExistedAfterNew = [bool]($global:replBackup1Path -and (Test-Path -LiteralPath $global:replBackup1Path))
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = 'bk-rp-2'; type = 'function'; function = @{ name = 'edit_file'; arguments = '{"path":"backup-cleanup-target.txt","old_text":"line-v2","new_text":"line-v3"}' } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        else {
            $toolRes = $payload.messages[-1].content | ConvertFrom-Json
            $global:replBackup2Path = [string]$toolRes.backup
            if ($global:replBackup2Path -and (Test-Path -LiteralPath $global:replBackup2Path)) {
                $global:replBackup2ExistedDuringTurn2 = $true
            }
            $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'REPL turn 2 edit complete.' } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
    }
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
    }
    try {
        & "$PSScriptRoot\..\shellossus.ps1" -Workspace $workspacePath -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -Prompt 'Edit file in single-shot mode' -Permission AutoEdit -NoSession -ConfigPath $setupCfgFile
        Assert-True ([bool]$global:ssBackupPath -and $global:ssBackupExistedDuringTurn) 'Single-shot edit_file did not create a backup temp file during the turn.'
        Assert-True (-not (Test-Path -LiteralPath $global:ssBackupPath)) "Single-shot -Prompt leaked undo backup file after exit: $($global:ssBackupPath)"

        $global:replBakQueue = @('Edit in turn 1', '/new', 'Edit in turn 2 after /new', '/exit')
        function global:Read-Host {
            param($Prompt)
            if (-not $global:replBakQueue -or $global:replBakQueue.Count -eq 0) { return '/exit' }
            $next = $global:replBakQueue[0]
            if ($global:replBakQueue.Count -eq 1) { $global:replBakQueue = @() }
            else { $global:replBakQueue = @($global:replBakQueue[1..($global:replBakQueue.Count - 1)]) }
            return $next
        }
        & "$PSScriptRoot\..\shellossus.ps1" -Workspace $workspacePath -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -Permission AutoEdit -NoSession -ConfigPath $setupCfgFile
        Assert-True ([bool]$global:replBackup1Path -and $global:replBackup1ExistedDuringTurn1) 'REPL turn 1 edit_file did not create a backup temp file.'
        Assert-True (-not $global:replBackup1ExistedAfterNew) "REPL /new did not clean up turn 1 undo backup file: $($global:replBackup1Path)"
        Assert-True ([bool]$global:replBackup2Path -and $global:replBackup2ExistedDuringTurn2) 'REPL turn 2 edit_file did not create a backup temp file.'
        Assert-True (-not (Test-Path -LiteralPath $global:replBackup2Path)) "REPL /exit leaked turn 2 undo backup file: $($global:replBackup2Path)"
    }
    finally {
        Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
        Remove-Item Function:\global:Read-Host -ErrorAction SilentlyContinue
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        if ($global:ssBackupPath -and (Test-Path -LiteralPath $global:ssBackupPath)) { Remove-Item -LiteralPath $global:ssBackupPath -Force -ErrorAction SilentlyContinue }
        if ($global:replBackup1Path -and (Test-Path -LiteralPath $global:replBackup1Path)) { Remove-Item -LiteralPath $global:replBackup1Path -Force -ErrorAction SilentlyContinue }
        if ($global:replBackup2Path -and (Test-Path -LiteralPath $global:replBackup2Path)) { Remove-Item -LiteralPath $global:replBackup2Path -Force -ErrorAction SilentlyContinue }
        Remove-Variable -Name bakStep, ssBackupPath, ssBackupExistedDuringTurn, replBackup1Path, replBackup1ExistedDuringTurn1, replBackup1ExistedAfterNew, replBackup2Path, replBackup2ExistedDuringTurn2, replBakQueue -Scope Global -ErrorAction SilentlyContinue
    }

    # Regression (Task 5): In REPL with -NoSession, !cmd followed by a prompt turn and /undo preserves the !cmd message,
    # keeps tree_entries and leaf_id synchronized without duplicate or orphaned entries, and /tree reflects the active branch.
    $global:bangNoSessQueue = @('!Write-Output "tree-sync"', '/status', 'Prompt after bang', '/undo', '/tree', '/exit')
    $global:bangNoSessAfterBangLeaf = ''
    $global:bangNoSessAfterBangTreeCount = -1
    $global:bangNoSessFinalState = $null
    $global:bangNoSessHostLines = @()
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Assistant reply after bang.' } }) } | ConvertTo-Json -Depth 10 -Compress
        Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
    }
    function global:Read-Host {
        param($Prompt)
        if (-not $global:bangNoSessQueue -or $global:bangNoSessQueue.Count -eq 0) { return '/exit' }
        $next = $global:bangNoSessQueue[0]
        if ($global:bangNoSessQueue.Count -eq 1) { $global:bangNoSessQueue = @() }
        else { $global:bangNoSessQueue = @($global:bangNoSessQueue[1..($global:bangNoSessQueue.Count - 1)]) }
        if ($next -eq 'Prompt after bang' -and $state) {
            $global:bangNoSessAfterBangLeaf = [string]$state.leaf_id
            $global:bangNoSessAfterBangTreeCount = @($state.tree_entries).Count
        }
        elseif ($next -eq '/exit' -and $state) {
            $global:bangNoSessFinalState = $state
        }
        return $next
    }
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
        $text = ($Object | ForEach-Object { [string]$_ }) -join ' '
        if ($text) { $global:bangNoSessHostLines += (Strip-AnsiCodes -Text $text) }
    }
    try {
        & "$PSScriptRoot\..\shellossus.ps1" -Workspace $workspacePath -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -NoSession -ConfigPath $setupCfgFile
        Assert-True ($global:bangNoSessAfterBangLeaf -eq 'e0001' -and $global:bangNoSessAfterBangTreeCount -eq 1) "Expected !cmd under -NoSession to immediately sync tree_entries (1) and leaf_id (e0001), got count=$($global:bangNoSessAfterBangTreeCount), leaf='$($global:bangNoSessAfterBangLeaf)'."
        Assert-True ($null -ne $global:bangNoSessFinalState) 'Failed to capture final REPL state after /undo.'
        $finalNonSys = @($global:bangNoSessFinalState.messages | Where-Object { $_.role -ne 'system' })
        Assert-True ($finalNonSys.Count -eq 1 -and $finalNonSys[0].id -eq 'e0001' -and ([string]$finalNonSys[0].content).Contains('tree-sync')) 'After prompt turn and /undo, !cmd message was not preserved with id e0001 in $state.messages.'
        Assert-True ([string]$global:bangNoSessFinalState.leaf_id -eq 'e0001' -and @($global:bangNoSessFinalState.tree_entries).Count -eq 1 -and [string]$global:bangNoSessFinalState.tree_entries[0].id -eq 'e0001') "Expected 1 synchronized tree entry (e0001) and leaf_id='e0001' after /undo, got count=$(@($global:bangNoSessFinalState.tree_entries).Count), leaf_id='$($global:bangNoSessFinalState.leaf_id)'."
        $treeNodesAfterUndo = @(Get-SessionTree -State $global:bangNoSessFinalState)
        Assert-True ($treeNodesAfterUndo.Count -eq 1 -and $treeNodesAfterUndo[0].id -eq 'e0001' -and $treeNodesAfterUndo[0].active -and $treeNodesAfterUndo[0].is_leaf) '/tree state after /undo did not accurately reflect the single active !cmd branch leaf.'
        $joinedTreeHost = $global:bangNoSessHostLines -join "`n"
        Assert-True ($joinedTreeHost.Contains('[e0001] (user (root))') -and $joinedTreeHost.Contains('tree-sync') -and (-not $joinedTreeHost.Contains('Prompt after bang'))) "Rendered /tree output after /undo was not synchronized: $joinedTreeHost"
    }
    finally {
        Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
        Remove-Item Function:\global:Read-Host -ErrorAction SilentlyContinue
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        Remove-Variable -Name bangNoSessQueue, bangNoSessAfterBangLeaf, bangNoSessAfterBangTreeCount, bangNoSessFinalState, bangNoSessHostLines -Scope Global -ErrorAction SilentlyContinue
    }

    # Regression (Task 7): Scoped AGENTS.md pre-check normalizes file_path aliases, delegates outside-workspace tool calls
    # to Invoke-AgentTool (rendering TUI error cards without wrapping as 'Cannot verify scoped AGENTS.md instructions'),
    # and still reports genuine instruction-file errors with a TUI error card.
    $t7ScopedDir = Join-Path $workspacePath 'scoped-t7/sub'
    New-Item -ItemType Directory -Path $t7ScopedDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $testRoot 'outside.txt') -Value 'outside-secret' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $workspacePath 'scoped-t7/AGENTS.md') -Value 'Scoped T7 rule.' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $t7ScopedDir 'existing.txt') -Value 't7-data' -Encoding UTF8
    $script:t7HostLines = @()
    $script:t7Step = 0
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
        $text = ($Object | ForEach-Object { [string]$_ }) -join ' '
        if ($text) { $script:t7HostLines += (Strip-AnsiCodes -Text $text) }
    }
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $script:t7Step++
        $payload = $Body | ConvertFrom-Json
        if ($script:t7Step -eq 1) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(
                    @{ id = 't7-out-r'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"../outside.txt"}' } },
                    @{ id = 't7-out-w'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"../outside-w.txt","content":"x"}' } }
                )
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:t7Step -eq 2) {
            $resOutR = $payload.messages[-2].content | ConvertFrom-Json
            $resOutW = $payload.messages[-1].content | ConvertFrom-Json
            Assert-True ($resOutR.error -eq 'Path is outside the workspace.' -and (-not ([string]$resOutR.error).Contains('Cannot verify scoped AGENTS.md'))) "Expected standard outside-workspace error for read_file, got: $($resOutR.error)"
            Assert-True ($resOutW.error -eq 'Path is outside the workspace.' -and (-not ([string]$resOutW.error).Contains('Cannot verify scoped AGENTS.md'))) "Expected standard outside-workspace error for write_file, got: $($resOutW.error)"
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(
                    @{ id = 't7-fp-r1'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"file_path":"scoped-t7/sub/existing.txt"}' } },
                    @{ id = 't7-fp-w1'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"file_path":"scoped-t7/sub/created.txt","content":"via-file-path"}' } }
                )
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:t7Step -eq 3) {
            $resFpR1 = $payload.messages[-2].content | ConvertFrom-Json
            $resFpW1 = $payload.messages[-1].content | ConvertFrom-Json
            Assert-True ($resFpR1.status -eq 'instructions_required' -and $resFpW1.status -eq 'instructions_required' -and $resFpR1.instructions.Contains('Scoped T7 rule.')) 'file_path alias bypassed scoped AGENTS.md interception.'
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $t7ScopedDir 'created.txt'))) 'write_file with file_path wrote file before scoped instructions were acknowledged.'
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(
                    @{ id = 't7-fp-r2'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"file_path":"scoped-t7/sub/existing.txt"}' } },
                    @{ id = 't7-fp-w2'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"file_path":"scoped-t7/sub/created.txt","content":"via-file-path"}' } }
                )
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        else {
            $resFpR2 = $payload.messages[-2].content | ConvertFrom-Json
            $resFpW2 = $payload.messages[-1].content | ConvertFrom-Json
            Assert-True (([string]$resFpR2.text).Contains('t7-data') -and $resFpW2.status -eq 'written') 'Retry with file_path alias failed after scoped instructions were delivered.'
            $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'T7 turn complete.' } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
    }
    $script:AgentPermission = 'AutoEdit'
    $script:OutputMode = 'text'
    try {
        $t7State = @{ messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'Run T7 checks' }) }
        Invoke-AgentTurn -State $t7State -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 6
        Assert-True ($script:t7Step -eq 4 -and (Test-Path -LiteralPath (Join-Path $t7ScopedDir 'created.txt'))) 'T7 turn did not complete all expected steps.'
        $joinedT7Host = $script:t7HostLines -join "`n"
        Assert-True ($joinedT7Host.Contains('read_file ../outside.txt') -and $joinedT7Host.Contains('write_file ../outside-w.txt') -and $joinedT7Host.Contains('Path is outside the workspace.')) "Expected TUI error cards for failed tool calls in text mode, got:`n$joinedT7Host"

        # Genuine oversized scoped AGENTS.md instruction file error still returns 'Cannot verify scoped AGENTS.md instructions' and renders error card.
        Set-Content -LiteralPath (Join-Path $workspacePath 'scoped-t7/AGENTS.md') -Value ('A' * 70000) -Encoding UTF8 -NoNewline
        $script:t7HostLines = @()
        $script:t7OversizedStep = 0
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $script:t7OversizedStep++
            $payload = $Body | ConvertFrom-Json
            if ($script:t7OversizedStep -eq 1) {
                $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                    content = ''
                    tool_calls = @(@{ id = 't7-ov-1'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"scoped-t7/sub/existing.txt"}' } })
                } }) } | ConvertTo-Json -Depth 10 -Compress
            }
            else {
                $ovRes = $payload.messages[-1].content | ConvertFrom-Json
                Assert-True ($ovRes.error -like 'Cannot verify scoped AGENTS.md instructions:*Invalid or oversized instruction file*') "Expected oversized scoped AGENTS.md error, got: $($ovRes.error)"
                $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Handled oversized instruction error.' } }) } | ConvertTo-Json -Depth 10 -Compress
            }
            Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
        }
        $t7OvState = @{ messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'Read with oversized AGENTS.md' }) }
        Invoke-AgentTurn -State $t7OvState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 4
        $joinedOvHost = $script:t7HostLines -join "`n"
        Assert-True ($joinedOvHost.Contains('read_file scoped-t7/sub/existing.txt') -and $joinedOvHost.Contains('Cannot verify scoped AGENTS.md instructions:')) "Expected TUI error card for oversized scoped AGENTS.md error, got:`n$joinedOvHost"
    }
    finally {
        $script:AgentPermission = 'Ask'
        $script:OutputMode = 'text'
        Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath (Join-Path $testRoot 'outside.txt')) {
            Remove-Item -LiteralPath (Join-Path $testRoot 'outside.txt') -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path -LiteralPath (Join-Path $workspacePath 'scoped-t7')) {
            Remove-Item -LiteralPath (Join-Path $workspacePath 'scoped-t7') -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    # Regression (Task 8): a failed HTTP worker restores previous SHELLOSSUS_HTTP_* values
    # and removes names that were absent. Impossible local URI, no live network call.
    $httpEnvNames = @(
        'SHELLOSSUS_HTTP_URI',
        'SHELLOSSUS_API_KEY',
        'OPENAI_API_KEY',
        'SHELLOSSUS_HTTP_IN',
        'SHELLOSSUS_HTTP_OUT',
        'SHELLOSSUS_HTTP_ERR',
        'SHELLOSSUS_HTTP_TIMEOUT'
    )
    $httpEnvPrior = @{}
    foreach ($httpEnvName in $httpEnvNames) {
        $httpEnvItem = Get-Item -Path ('Env:' + $httpEnvName) -ErrorAction SilentlyContinue
        if ($null -ne $httpEnvItem) {
            $httpEnvPrior[$httpEnvName] = [string]$httpEnvItem.Value
        }
    }
    $httpOutFile = Join-Path $testRoot 'http-worker-out.json'
    $prevHideSpinner = $script:HideSpinner
    $script:HideSpinner = $true
    try {
        foreach ($httpEnvName in $httpEnvNames) {
            Remove-Item -Path ('Env:' + $httpEnvName) -ErrorAction SilentlyContinue
        }
        $env:SHELLOSSUS_HTTP_URI = 'before'
        $env:SHELLOSSUS_API_KEY = 'before-key'
        $env:OPENAI_API_KEY = 'before-openai'
        $env:SHELLOSSUS_HTTP_TIMEOUT = '12'
        $httpEnvThrew = $false
        $httpEnvError = ''
        try {
            Invoke-AgentHttpRequest -Uri 'http://127.0.0.1:1/' -ApiKey 'fake-key' -Body '{}' -OutFile $httpOutFile -TimeoutSec 1 -StatusLabel 'http-env' -ForceBackgroundWorker
        }
        catch {
            $httpEnvThrew = $true
            $httpEnvError = [string]$_.Exception.Message
        }
        Assert-True ($httpEnvThrew) "Expected failed Invoke-AgentHttpRequest to throw. Detail: $httpEnvError"
        Assert-True ($env:SHELLOSSUS_HTTP_URI -eq 'before') "Expected SHELLOSSUS_HTTP_URI to survive a failed request, got '$($env:SHELLOSSUS_HTTP_URI)'."
        Assert-True ($env:SHELLOSSUS_API_KEY -eq 'before-key') "Expected SHELLOSSUS_API_KEY to survive a failed request, got '$($env:SHELLOSSUS_API_KEY)'."
        Assert-True ($env:OPENAI_API_KEY -eq 'before-openai') 'The HTTP worker did not restore the alternate key variable.'
        Assert-True ($env:SHELLOSSUS_HTTP_TIMEOUT -eq '12') "Expected SHELLOSSUS_HTTP_TIMEOUT to survive a failed request, got '$($env:SHELLOSSUS_HTTP_TIMEOUT)'."
        $httpInItem = Get-Item -Path 'Env:SHELLOSSUS_HTTP_IN' -ErrorAction SilentlyContinue
        $httpOutItem = Get-Item -Path 'Env:SHELLOSSUS_HTTP_OUT' -ErrorAction SilentlyContinue
        $httpErrItem = Get-Item -Path 'Env:SHELLOSSUS_HTTP_ERR' -ErrorAction SilentlyContinue
        Assert-True ($null -eq $httpInItem) "SHELLOSSUS_HTTP_IN was absent and should stay absent after a failed request, got '$($env:SHELLOSSUS_HTTP_IN)'."
        Assert-True ($null -eq $httpOutItem) "SHELLOSSUS_HTTP_OUT was absent and should stay absent after a failed request, got '$($env:SHELLOSSUS_HTTP_OUT)'."
        Assert-True ($null -eq $httpErrItem) "SHELLOSSUS_HTTP_ERR was absent and should stay absent after a failed request, got '$($env:SHELLOSSUS_HTTP_ERR)'."
    }
    finally {
        $script:HideSpinner = $prevHideSpinner
        foreach ($httpEnvName in $httpEnvNames) {
            if ($httpEnvPrior.ContainsKey($httpEnvName)) {
                Set-Item -Path ('Env:' + $httpEnvName) -Value $httpEnvPrior[$httpEnvName]
            }
            else {
                Remove-Item -Path ('Env:' + $httpEnvName) -ErrorAction SilentlyContinue
            }
        }
        if (Test-Path -LiteralPath $httpOutFile) {
            Remove-Item -LiteralPath $httpOutFile -Force -ErrorAction SilentlyContinue
        }
    }

    # Task 3: Renamed copy of shellossus.ps1 in a directory with spaces resolves itself via $script:BundledScriptPath
    # and executes -InternalWorker http (200 + 401 with ApiKey redaction), web (SSRF block), and subagent end-to-end.
    & {
        $spacedFolder = Join-Path $testRoot 'dir with spaces'
        New-Item -ItemType Directory -Path $spacedFolder -Force | Out-Null
        $renamedScript = Join-Path $spacedFolder 'renamed-agent.ps1'
        Copy-Item -LiteralPath "$PSScriptRoot\..\shellossus.ps1" -Destination $renamedScript -Force

        $badWorkerThrew = $false
        $badWorkerMsg = ''
        try {
            & $renamedScript -InternalWorker 'unsupported'
        }
        catch {
            $badWorkerThrew = $true
            $badWorkerMsg = [string]$_.Exception.Message
        }
        Assert-True ($badWorkerThrew -and $badWorkerMsg -like '*Unsupported internal worker mode*') "Expected unsupported -InternalWorker mode to fail, got threw=$badWorkerThrew msg='$badWorkerMsg'."

        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $listener.Start()
        $port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
        $serverRs = [powershell]::Create().AddScript({
            param($l)
            $seen = @()
            for ($reqIdx = 0; $reqIdx -lt 4; $reqIdx++) {
                $client = $l.AcceptTcpClient()
                try {
                    $stream = $client.GetStream()
                    $buf = [byte[]]::new(4096)
                    $ms = [System.IO.MemoryStream]::new()
                    $hdrEnd = -1
                    while ($hdrEnd -lt 0) {
                        $n = $stream.Read($buf, 0, $buf.Length)
                        if ($n -le 0) { break }
                        $ms.Write($buf, 0, $n)
                        $txt = [System.Text.Encoding]::ASCII.GetString($ms.ToArray())
                        $idx = $txt.IndexOf("`r`n`r`n")
                        if ($idx -ge 0) { $hdrEnd = $idx + 4 }
                    }
                    $allBytes = $ms.ToArray()
                    $hdrText = [System.Text.Encoding]::ASCII.GetString($allBytes, 0, $hdrEnd)
                    if ($hdrText -match '(?im)^Expect:\s*100-continue') {
                        $cont = [System.Text.Encoding]::ASCII.GetBytes("HTTP/1.1 100 Continue`r`n`r`n")
                        $stream.Write($cont, 0, $cont.Length)
                        $stream.Flush()
                    }
                    $contentLen = 0
                    if ($hdrText -match '(?im)^Content-Length:\s*(\d+)') { $contentLen = [int]$Matches[1] }
                    $haveBody = $allBytes.Length - $hdrEnd
                    while ($haveBody -lt $contentLen) {
                        $n = $stream.Read($buf, 0, $buf.Length)
                        if ($n -le 0) { break }
                        $ms.Write($buf, 0, $n)
                        $haveBody += $n
                    }
                    $finalBytes = $ms.ToArray()
                    $reqBody = if ($contentLen -gt 0) { [System.Text.Encoding]::UTF8.GetString($finalBytes, $hdrEnd, $contentLen) } else { '' }
                    $seen += @{ headers = $hdrText; body = $reqBody }
                    $extraHdr = ''
                    if ($reqIdx -eq 0) {
                        $statusLine = 'HTTP/1.1 200 OK'
                        $respJson = @{ ok = $true; worker = 'file-http' } | ConvertTo-Json -Compress
                    }
                    elseif ($reqIdx -eq 1) {
                        # Both PowerShell editions include status text in HTTP errors.
                        $statusLine = 'HTTP/1.1 401 Unauthorized secret-key-xyz'
                        $respJson = @{ error = @{ message = 'Denied token secret-key-xyz' } } | ConvertTo-Json -Compress
                    }
                    elseif ($reqIdx -eq 2) {
                        # Non-JSON HTML 429 with Retry-After tests inner catch preservation and worker meta propagation.
                        $statusLine = 'HTTP/1.1 429 Too Many Requests'
                        $extraHdr = "Retry-After: 9`r`n"
                        $respJson = '<html>Rate limited for secret-key-xyz</html>'
                    }
                    else {
                        $statusLine = 'HTTP/1.1 200 OK'
                        $respJson = @{
                            choices = @(@{ finish_reason = 'stop'; message = @{ role = 'assistant'; content = 'renamed subagent ok' } })
                            usage = @{ prompt_tokens = 12; completion_tokens = 4 }
                        } | ConvertTo-Json -Depth 8 -Compress
                    }
                    $respBytes = [System.Text.Encoding]::UTF8.GetBytes($respJson)
                    $respHdr = [System.Text.Encoding]::ASCII.GetBytes("$statusLine`r`n$($extraHdr)Content-Type: application/json`r`nContent-Length: $($respBytes.Length)`r`nConnection: close`r`n`r`n")
                    $stream.Write($respHdr, 0, $respHdr.Length)
                    $stream.Write($respBytes, 0, $respBytes.Length)
                    $stream.Flush()
                }
                finally {
                    $client.Close()
                }
            }
            return $seen
        }).AddArgument($listener)
        $serverHandle = $serverRs.BeginInvoke()

        $childShell = Get-AgentPowerShellExecutable
        $driverScript = Join-Path $spacedFolder 'driver.ps1'
        $driverOutFile = Join-Path $spacedFolder 'http-ok.json'
        $driverWebOut = Join-Path $spacedFolder 'web-blocked.tmp'
        $driverCode = @'
param([string]$AgentPath, [int]$Port, [string]$WorkspacePath, [string]$HttpOut, [string]$WebOut)
$ErrorActionPreference = 'Stop'
. $AgentPath -LibraryOnly
$script:HideSpinner = $true
$resolved = Resolve-StandaloneScriptPath -Required
if ($resolved -cne (Get-Item -LiteralPath $AgentPath -Force).FullName) {
    throw "Unexpected resolved path: $resolved"
}
$env:OPENAI_API_KEY = 'keep-openai-parent'
Invoke-AgentHttpRequest -Uri "http://127.0.0.1:$Port/v1/chat/completions" -ApiKey 'secret-key-xyz' -Body '{"ping":1}' -OutFile $HttpOut -TimeoutSec 10 -ForceBackgroundWorker
$pid1 = if ($script:PersistentHttpWorker) { [int]$script:PersistentHttpWorker.proc_id } else { 0 }
if ($env:OPENAI_API_KEY -cne 'keep-openai-parent') {
    throw 'OPENAI_API_KEY was not restored after background HTTP worker.'
}
$err401 = ''
try {
    Invoke-AgentHttpRequest -Uri "http://127.0.0.1:$Port/v1/chat/completions" -ApiKey 'secret-key-xyz' -Body '{"ping":2}' -OutFile $HttpOut -TimeoutSec 10 -ForceBackgroundWorker
}
catch {
    $err401 = [string]$_.Exception.Message
}
$pid2 = if ($script:PersistentHttpWorker) { [int]$script:PersistentHttpWorker.proc_id } else { 0 }
$err429 = ''
$retryAfter429 = $null
try {
    Invoke-AgentHttpRequest -Uri "http://127.0.0.1:$Port/v1/chat/completions" -ApiKey 'secret-key-xyz' -Body '{"ping":3}' -OutFile $HttpOut -TimeoutSec 10 -ForceBackgroundWorker
}
catch {
    $err429 = [string]$_.Exception.Message
    $retryAfter429 = $script:LastHttpRetryAfterSec
}
$pid3 = if ($script:PersistentHttpWorker) { [int]$script:PersistentHttpWorker.proc_id } else { 0 }
$errScheme = ''
try {
    Invoke-AgentHttpRequest -Uri 'badkeyscheme://example.invalid/v1' -ApiKey 'badkeyscheme' -Body '{}' -OutFile $HttpOut -TimeoutSec 5 -ForceBackgroundWorker
}
catch {
    $errScheme = [string]$_.Exception.Message
}
$pid4 = if ($script:PersistentHttpWorker) { [int]$script:PersistentHttpWorker.proc_id } else { 0 }
$qDirBeforeStop = if ($script:PersistentHttpWorker) { [string]$script:PersistentHttpWorker.queue_dir } else { '' }
Stop-AgentPersistentHttpWorker
$qDirRemoved = [bool]($qDirBeforeStop -and (-not (Test-Path -LiteralPath $qDirBeforeStop)))
$webErr = ''
try {
    Invoke-AgentWebDownload -Uri "http://127.0.0.1:$Port/private" -OutFile $WebOut
}
catch {
    $webErr = [string]$_.Exception.Message
}
$script:ActiveEndpoint = "http://127.0.0.1:$Port/v1/chat/completions"
$script:ActiveModelId = 'loopback-model'
$script:AgentConfigPath = Join-Path $WorkspacePath '.nonexistent-env'
$subRes = @(Invoke-ParallelSubagentProcesses -Root $WorkspacePath -Tasks @(@{ role = 'recon'; prompt = 'check renamed worker' }) -MaxSteps 3 -TimeoutSec 20 -ApiKey 'secret-key-xyz')
@{
    # Strip provider metadata so Windows PowerShell 5.1 serializes a JSON string.
    http_body = [string](Get-Content -LiteralPath $HttpOut -Raw -Encoding UTF8)
    err_401 = $err401
    err_429 = $err429
    retry_after_429 = $retryAfter429
    err_scheme = $errScheme
    pid1 = $pid1
    pid2 = $pid2
    pid3 = $pid3
    pid4 = $pid4
    queue_dir_removed = $qDirRemoved
    web_err = $webErr
    sub_status = [string]$subRes[0].status
    sub_output = [string]$subRes[0].output
} | ConvertTo-Json -Depth 6 -Compress
'@
        Set-Content -LiteralPath $driverScript -Value $driverCode -Encoding Ascii
        try {
            $driverRaw = & $childShell -NoProfile -NonInteractive -File $driverScript -AgentPath $renamedScript -Port $port -WorkspacePath $workspacePath -HttpOut $driverOutFile -WebOut $driverWebOut
            Assert-True ($LASTEXITCODE -eq 0) "Renamed worker driver failed (exit=$LASTEXITCODE): $($driverRaw -join "`n")"
            $driverJsonLine = @($driverRaw | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_.StartsWith('{') })[-1]
            Assert-True ([bool]$driverJsonLine) "Renamed worker driver did not return JSON output: $($driverRaw -join "`n")"
            $driverRes = $driverJsonLine | ConvertFrom-Json
            Assert-True ($driverRes.http_body -is [string]) 'Background HTTP worker response must be serialized as a JSON string without provider metadata.'
            $parsedOk = $driverRes.http_body | ConvertFrom-Json
            Assert-True ($parsedOk.ok -eq $true -and $parsedOk.worker -ceq 'file-http') "Background HTTP worker via -File did not return expected 200 payload: $($driverRes.http_body)"
            Assert-True ($driverRes.err_401 -like '*401*' -and $driverRes.err_401.Contains('[redacted]') -and $driverRes.err_401 -notlike '*secret-key-xyz*') "Background HTTP 401 error failed to redact ApiKey: $($driverRes.err_401)"
            Assert-True ($driverRes.err_429 -like '*429*' -and $driverRes.err_429 -notlike '*secret-key-xyz*' -and [int]$driverRes.retry_after_429 -eq 9) "Background HTTP 429 worker did not propagate Retry-After=9 or leaked ApiKey: err='$($driverRes.err_429)' ra='$($driverRes.retry_after_429)'"
            Assert-True ([bool]$driverRes.err_scheme -and (-not $driverRes.err_scheme.Contains('badkeyscheme'))) "Unsupported URI did not fail or leaked ApiKey: $($driverRes.err_scheme)"
            Assert-True ([int]$driverRes.pid1 -gt 0 -and [int]$driverRes.pid1 -eq [int]$driverRes.pid2 -and [int]$driverRes.pid2 -eq [int]$driverRes.pid3) "Persistent HTTP worker was not reused across same-credential requests: pid1=$($driverRes.pid1) pid2=$($driverRes.pid2) pid3=$($driverRes.pid3)"
            Assert-True ([int]$driverRes.pid4 -gt 0 -and [int]$driverRes.pid4 -ne [int]$driverRes.pid3) "Persistent HTTP worker did not recycle on credential change: pid3=$($driverRes.pid3) pid4=$($driverRes.pid4)"
            Assert-True ([bool]$driverRes.queue_dir_removed) 'Stop-AgentPersistentHttpWorker did not clean up worker queue directory.'
            Assert-True ($driverRes.web_err -like '*Blocked request*') "Renamed script -InternalWorker web did not block loopback SSRF: $($driverRes.web_err)"
            Assert-True ($driverRes.sub_status -ceq 'completed' -and $driverRes.sub_output -ceq 'renamed subagent ok') "Renamed script -InternalWorker subagent failed: status=$($driverRes.sub_status) output=$($driverRes.sub_output)"

            $seenReqs = @($serverRs.EndInvoke($serverHandle))
            Assert-True ($seenReqs.Count -eq 4) "Expected 4 loopback HTTP requests (200, 401, 429, subagent), got $($seenReqs.Count)."
            Assert-True ($seenReqs[0].headers -match '(?im)^Authorization:\s*Bearer secret-key-xyz\r?$' -and $seenReqs[0].body -ceq '{"ping":1}') 'First background HTTP request did not send expected Bearer header or body.'
        }
        finally {
            $listener.Stop()
            $serverRs.Dispose()
            Remove-Item -LiteralPath $spacedFolder -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    & {
        function Invoke-WebRequest { throw 'HTTP 400 included credential fixture-header-key' }
        $message = ''
        try {
            Invoke-AgentHttpRequest -Uri 'https://example.invalid/v1/chat/completions' -ApiKey 'fixture-header-key' -Body '{}' -OutFile $httpOutFile
        }
        catch { $message = $_.Exception.Message }
        Assert-True ($message -like '*HTTP 400*' -and $message.Contains('[redacted]') -and $message -notlike '*fixture-header-key*') 'A direct HTTP error exposed the API key.'
    }

    # Regression (Task 11): /resume with -NoSession loads the chosen session messages
    # but returns an empty session_file. Save-AgentSession already no-ops on an empty path.
    $resumeNoSessDir = Join-Path $testRoot 'resume-nosession'
    New-Item -ItemType Directory -Path $resumeNoSessDir -Force | Out-Null
    $resumeNoSessFile = Join-Path $resumeNoSessDir 'kept-session.jsonl'
    $resumeNoSessSource = @{
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'Resumed user text for NoSession' }
        )
    }
    Save-AgentSession -SessionFile $resumeNoSessFile -State $resumeNoSessSource -Workspace $workspacePath -Model 'resume-model' -SessionId 'sess-resume-nosession'
    $resumeNoSessState = @{
        messages = @(
            @{ role = 'system'; content = 'live-system' },
            @{ role = 'user'; content = 'live-user-not-resumed' }
        )
        model = 'live-model'
    }
    $resumeNoSessResult = Invoke-ReplSessionsCommand -State $resumeNoSessState -SessionDir $resumeNoSessDir -SessionFile '' -RootPath $workspacePath -Model 'live-model' -UndoStack @() -LastFailedQuestion 'stale' -ResumeArg 'kept-session.jsonl' -NoSession
    Assert-True ([string]$resumeNoSessResult.session_file -eq '') "Expected empty session_file after resume -NoSession, got '$($resumeNoSessResult.session_file)'."
    $resumeNoSessUsers = @($resumeNoSessResult.state.messages | Where-Object { $_.role -eq 'user' -and [string]$_.content -eq 'Resumed user text for NoSession' })
    Assert-True ($resumeNoSessUsers.Count -eq 1) 'Resumed messages did not contain the saved user text.'
    $resumeNoSessBytesBefore = Get-Content -LiteralPath $resumeNoSessFile -Raw
    $resumeNoSessStampBefore = (Get-Item -LiteralPath $resumeNoSessFile).LastWriteTimeUtc
    Save-AgentSession -SessionFile '' -State $resumeNoSessResult.state -Workspace $workspacePath -Model 'resume-model'
    $resumeNoSessBytesAfter = Get-Content -LiteralPath $resumeNoSessFile -Raw
    $resumeNoSessStampAfter = (Get-Item -LiteralPath $resumeNoSessFile).LastWriteTimeUtc
    Assert-True (($resumeNoSessStampBefore -eq $resumeNoSessStampAfter) -and ($resumeNoSessBytesBefore -eq $resumeNoSessBytesAfter)) "Save-AgentSession -SessionFile '' rewrote the resumed JSONL."

    # Regression (Task 12): /model persists the new model into the open session file.
    # An empty session file still returns the new model and writes nothing.
    $modelPersistDir = Join-Path $testRoot 'model-persist'
    New-Item -ItemType Directory -Path $modelPersistDir -Force | Out-Null
    $modelPersistFile = Join-Path $modelPersistDir 'open-session.jsonl'
    $modelPersistState = @{
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'Model persist user text' }
        )
        model = 'old-model'
        session_id = 'sess-model-persist'
    }
    Save-AgentSession -SessionFile $modelPersistFile -State $modelPersistState -Workspace $workspacePath -Model 'old-model' -SessionId 'sess-model-persist'
    $modelPersistMetaBefore = Get-AgentSessionMeta -SessionFile $modelPersistFile
    Assert-True ($modelPersistMetaBefore.model -eq 'old-model') "Fixture session meta model was not old-model, got '$($modelPersistMetaBefore.model)'."
    $modelPersistLive = @{}
    $null = Invoke-SessionResume -SessionFile $modelPersistFile -State $modelPersistLive -CurrentWorkspace $workspacePath
    $modelPersistResult = Invoke-ReplModelCommand -State $modelPersistLive -CurrentModel 'old-model' -SessionDir $modelPersistDir -NewModel 'new-model' -SessionFile $modelPersistFile -RootPath $workspacePath
    Assert-True ($modelPersistResult -eq 'new-model') "Expected Invoke-ReplModelCommand to return new-model, got '$modelPersistResult'."
    $modelPersistMetaAfter = Get-AgentSessionMeta -SessionFile $modelPersistFile
    Assert-True ($modelPersistMetaAfter.model -eq 'new-model') "Expected SHELLOSSUS session meta model new-model on disk, got '$($modelPersistMetaAfter.model)'."

    $modelEmptyFile = Join-Path $modelPersistDir 'untouched-session.jsonl'
    $modelEmptyState = @{
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'Untouched user text' }
        )
        model = 'old-model'
        session_id = 'sess-model-empty'
    }
    Save-AgentSession -SessionFile $modelEmptyFile -State $modelEmptyState -Workspace $workspacePath -Model 'old-model' -SessionId 'sess-model-empty'
    $modelEmptyBytesBefore = Get-Content -LiteralPath $modelEmptyFile -Raw
    $modelEmptyStampBefore = (Get-Item -LiteralPath $modelEmptyFile).LastWriteTimeUtc
    $modelEmptyNamesBefore = @((Get-ChildItem -LiteralPath $modelPersistDir -File | Sort-Object Name | ForEach-Object { $_.Name }) -join '|')
    $modelEmptyLive = @{
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'Untouched user text' }
        )
        model = 'old-model'
        session_id = 'sess-model-empty'
    }
    $modelEmptyResult = Invoke-ReplModelCommand -State $modelEmptyLive -CurrentModel 'old-model' -SessionDir $modelPersistDir -NewModel 'new-model' -SessionFile '' -RootPath $workspacePath
    Assert-True ($modelEmptyResult -eq 'new-model') "Expected empty session file to return new-model, got '$modelEmptyResult'."
    $modelEmptyBytesAfter = Get-Content -LiteralPath $modelEmptyFile -Raw
    $modelEmptyStampAfter = (Get-Item -LiteralPath $modelEmptyFile).LastWriteTimeUtc
    $modelEmptyNamesAfter = @((Get-ChildItem -LiteralPath $modelPersistDir -File | Sort-Object Name | ForEach-Object { $_.Name }) -join '|')
    $modelEmptyMeta = Get-AgentSessionMeta -SessionFile $modelEmptyFile
    Assert-True ($modelEmptyMeta.model -eq 'old-model') "Empty session file rewrote meta model to '$($modelEmptyMeta.model)'."
    Assert-True (($modelEmptyStampBefore -eq $modelEmptyStampAfter) -and ($modelEmptyBytesBefore -eq $modelEmptyBytesAfter) -and ($modelEmptyNamesBefore -eq $modelEmptyNamesAfter)) "Invoke-ReplModelCommand -SessionFile '' wrote session data."

    # Regression (Task 16): an exception restores the pre-turn messages and undo writes.
    # A cancelled tool inside a successful turn keeps the new messages; restore is catch-only.
    $script:crStep = 0
    $script:crSawFile = $false
    $script:crTargetFile = Join-Path $workspacePath 'continue-rollback.txt'
    $script:crCancelStep = 0
    $crCancelFile = Join-Path $workspacePath 'continue-cancelled.txt'
    $savedCrPerm = $script:AgentPermission
    $savedCrMode = $script:OutputMode
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
    }
    function Start-Sleep {
        param($Seconds, $Milliseconds)
    }
    try {
        $script:AgentPermission = 'AutoEdit'
        $script:OutputMode = 'text'
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $script:crStep++
            if ($script:crStep -eq 1) {
                $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                    content = ''
                    tool_calls = @(@{ id = 'cr-w1'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"continue-rollback.txt","content":"temp-data"}' } })
                } }) } | ConvertTo-Json -Depth 10 -Compress
                Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
                return
            }
            if (Test-Path -LiteralPath $script:crTargetFile) { $script:crSawFile = $true }
            throw 'HTTP 500 Internal Server Error'
        }
        $crState = @{
            messages = @(
                @{ role = 'system'; content = 'sys-keep' },
                @{ role = 'user'; content = 'user-keep' }
            )
        }
        $crResult = Invoke-ReplContinueCommand -State $crState -Endpoint 'https://example.invalid/v1/chat/completions' -Model 'test-model' -ApiKey 'fake' -RootPath $workspacePath -SessionFile '' -MaxSteps 4 -UndoStack @()
        Assert-True ($script:crSawFile) 'Continue failure did not write the file before the exception.'
        Assert-True (-not (Test-Path -LiteralPath $script:crTargetFile)) 'Exception did not undo the file written during the turn.'
        $crRoles = @($crState.messages | ForEach-Object { [string]$_.role })
        $crSys = [string]$crState.messages[0].content
        Assert-True ($crRoles.Count -eq 2 -and $crRoles[0] -eq 'system' -and $crRoles[1] -eq 'user' -and $crSys.StartsWith('sys-keep') -and $crSys.Contains('Permission mode: AutoEdit.') -and [string]$crState.messages[1].content -eq 'user-keep') 'Exception did not restore pre-turn messages.'
        Assert-True ([string]$crState.leaf_id -eq 'e0001' -and @($crState.tree_entries).Count -eq 1 -and [string]$crState.tree_entries[0].id -eq 'e0001') 'Exception did not restore pre-turn leaf_id and tree_entries.'
        Assert-True ($null -ne $crResult.undo_stack -and @($crResult.undo_stack).Count -eq 0) 'Failed continue pushed an undo-stack entry.'

        $script:AgentPermission = 'Ask'
        $script:OutputMode = 'json'
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $script:crCancelStep++
            if ($script:crCancelStep -eq 1) {
                $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                    content = ''
                    tool_calls = @(@{ id = 'cr-can-1'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"continue-cancelled.txt","content":"nope"}' } })
                } }) } | ConvertTo-Json -Depth 10 -Compress
            }
            else {
                $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Kept after cancel.' } }) } | ConvertTo-Json -Depth 10 -Compress
            }
            Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
        }
        $crCancelState = @{
            messages = @(
                @{ role = 'system'; content = 'sys-keep' },
                @{ role = 'user'; content = 'user-keep' }
            )
        }
        $crCancelResult = Invoke-ReplContinueCommand -State $crCancelState -Endpoint 'https://example.invalid/v1/chat/completions' -Model 'test-model' -ApiKey 'fake' -RootPath $workspacePath -SessionFile '' -MaxSteps 4 -UndoStack @()
        Assert-True (-not (Test-Path -LiteralPath $crCancelFile)) 'Cancelled write_file created a file.'
        Assert-True ([string]$crCancelState.messages[-1].content -eq 'Kept after cancel.') 'Successful turn with a cancelled tool did not keep the final assistant message.'
        $crCancelTool = @($crCancelState.messages | Where-Object { $_.role -eq 'tool' })
        $crCancelParsed = $crCancelTool[0].content | ConvertFrom-Json
        Assert-True ($crCancelTool.Count -eq 1 -and $crCancelParsed.status -eq 'cancelled') 'Successful turn did not keep the cancelled tool result.'
        $crCancelStack = @($crCancelResult.undo_stack)
        Assert-True ($crCancelStack.Count -eq 1 -and @($crCancelStack[0].messages).Count -eq 2 -and [string]$crCancelStack[0].leaf_id -eq 'e0001' -and [string]$crCancelState.leaf_id -ne 'e0001') 'Successful turn restored the pre-turn snapshot or dropped the undo entry.'
    }
    finally {
        $script:AgentPermission = $savedCrPerm
        $script:OutputMode = $savedCrMode
        $script:CurrentTurnWrites = @()
        Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        Remove-Item Function:\Start-Sleep -ErrorAction SilentlyContinue
        if ($script:crTargetFile -and (Test-Path -LiteralPath $script:crTargetFile)) { Remove-Item -LiteralPath $script:crTargetFile -Force -ErrorAction SilentlyContinue }
        if ($crCancelFile -and (Test-Path -LiteralPath $crCancelFile)) { Remove-Item -LiteralPath $crCancelFile -Force -ErrorAction SilentlyContinue }
    }

    # Regression (Task 5): invoking shellossus.ps1 in -Mode json with missing BaseUrl, missing Model, or missing API key
    # never hangs on Read-Host or emits plain-text Write-Host; it emits only valid JSONL on stdout.
    $emptyCfgPath = Join-Path $testRoot 'empty-json.cfg'
    $shellExe = (Get-AgentEnvironment -Root $workspacePath).shell_exe
    $scriptPath = Join-Path $PSScriptRoot '..\shellossus.ps1'
    $jsonCases = @(
        @{ label = 'missing BaseUrl'; extra = '' },
        @{ label = 'missing Model'; extra = "-BaseUrl 'https://example.invalid/v1'" },
        @{ label = 'missing API key'; extra = "-BaseUrl 'https://example.invalid/v1' -Model 'test-model'" }
    )
    $caseIdx = 0
    foreach ($jc in $jsonCases) {
        $caseIdx++
        $jsonOutFile = Join-Path $testRoot "json-missing-$caseIdx.out"
        $jsonErrFile = Join-Path $testRoot "json-missing-$caseIdx.err"
        $cmdText = "`$env:SHELLOSSUS_BASE_URL = ''; `$env:SHELLOSSUS_MODEL = ''; `$env:SHELLOSSUS_API_KEY = ''; & '$($scriptPath.Replace("'", "''"))' -Mode json -ConfigPath '$($emptyCfgPath.Replace("'", "''"))' -Workspace '$($workspacePath.Replace("'", "''"))' -Prompt 'hi' $($jc.extra)"
        $argList = Get-AgentCommandArguments -CommandText $cmdText
        $p = Start-Process -FilePath $shellExe -ArgumentList $argList -WorkingDirectory $workspacePath -RedirectStandardOutput $jsonOutFile -RedirectStandardError $jsonErrFile -NoNewWindow -PassThru
        $exited = $p.WaitForExit(10000)
        if (-not $exited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
        Assert-True $exited "shellossus -Mode json hung on Read-Host when $($jc.label)."
        $outLines = @(if (Test-Path -LiteralPath $jsonOutFile) { Get-Content -LiteralPath $jsonOutFile } else { @() })
        $sawTurnEndError = $false
        foreach ($ol in $outLines) {
            if ($ol.Trim()) {
                $ev = $ol | ConvertFrom-Json -ErrorAction Stop
                Assert-True ([bool]$ev.type) "Unexpected non-JSON stdout in -Mode json ($($jc.label)): $ol"
                if ($ev.type -eq 'turn_end' -and $ev.status -eq 'error' -and [bool]$ev.error) {
                    $sawTurnEndError = $true
                }
            }
        }
        Assert-True $sawTurnEndError "Expected turn_end error JSON event in -Mode json when $($jc.label)."
    }

    $script:jsonBannerLines = @()
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
        $script:jsonBannerLines += (($Object | ForEach-Object { [string]$_ }) -join ' ')
    }
    try {
        $script:OutputMode = 'json'
        Write-TuiStartupBanner -RootPath $workspacePath -ConfigDir '' -Model 'test-model'
        Assert-True ($script:jsonBannerLines.Count -eq 0) 'Write-TuiStartupBanner emitted output in JSON mode.'
    }
    finally {
        $script:OutputMode = 'text'
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
    }

    # Regression (Task 10): Invoke-ReplContextCommand and Select-ReplModelId pass -AllowFreeText to Invoke-TuiSelector.
    $savedCfg10 = $script:AgentConfigPath
    function Read-Host { return '96k 64k' }
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
    }
    try {
        $script:AgentConfigPath = ''
        $ctxDummyState = @{ messages = @() }
        Invoke-ReplContextCommand -State $ctxDummyState -CtxArg ''
        $stAfter10 = Get-ContextStats -State $ctxDummyState
        Assert-True ($stAfter10.context_window_tokens -eq 96000 -and $stAfter10.compact_threshold_tokens -eq 64000) 'Invoke-ReplContextCommand should accept direct free-text input in selector.'

        function Read-Host { return 'custom-direct-model-v2' }
        $pickedModel10 = Select-ReplModelId -CurrentModel 'old-model' -SessionDir (Join-Path $testRoot 'no-such-sess-dir') -NewModel ''
        Assert-True ($pickedModel10 -ceq 'custom-direct-model-v2') "Select-ReplModelId should accept direct free-text model ID in selector, got '$pickedModel10'."
    }
    finally {
        $script:AgentConfigPath = $savedCfg10
        Remove-Item Function:\Read-Host -ErrorAction SilentlyContinue
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        $null = Set-AgentContextLimits -WindowSpec '128k' -CompactSpec '75%'
    }

    # Regression (Task 4): web and command [a]ll stay inside the session that declared them.
    $task4SavedPerm = $script:AgentPermission
    $task4SavedMode = $script:OutputMode
    $task4SavedWeb = $script:AutoApproveWeb
    $task4SavedStartupSpecified = $script:StartupPermissionSpecified
    $task4SavedStartupPerm = $script:StartupAgentPermission
    $task4SavedCmd = $script:AutoApproveCommands
    $task4SavedRevision = $script:PermissionRevision
    $task4Dir = Join-Path $testRoot 'task4-sessions'
    New-Item -ItemType Directory -Path $task4Dir -Force | Out-Null
    $global:task4Host = @()
    $global:task4Queue = @()
    $script:task4UseApproval = $true
    $script:approval = ''
    $script:prompts = 0
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $Separator, $ForegroundColor, $BackgroundColor)
        $text = ($Object | ForEach-Object { [string]$_ }) -join ' '
        if ($text) { $global:task4Host = @($global:task4Host) + @($text) }
    }
    function Read-Host {
        param($Prompt)
        if ($global:task4Queue -and @($global:task4Queue).Count -gt 0) {
            $next = [string]@($global:task4Queue)[0]
            if (@($global:task4Queue).Count -le 1) { $global:task4Queue = @() }
            else { $global:task4Queue = @(@($global:task4Queue)[1..(@($global:task4Queue).Count - 1)]) }
            return $next
        }
        if ($script:task4UseApproval) {
            $script:prompts++
            return $script:approval
        }
        return '/exit'
    }
    try {
        $script:OutputMode = 'text'
        foreach ($transition in @(
            @{ from = 'AutoEdit'; to = 'Ask' }
            @{ from = 'Ask'; to = 'Ask'; pick = '2' }
            @{ from = 'Ask'; to = 'ReadOnly' }
            @{ from = 'Auto'; to = 'AutoEdit' }
        )) {
            $script:AgentPermission = $transition.from
            $script:AutoApproveWeb = $true
            $script:AutoApproveCommands = $true
            $permState = @{ messages = @(@{ role = 'system'; content = 'sys' }); workspace = $workspacePath }
            $null = Sync-AgentCapabilities -State $permState
            $frame = New-AgentUndoFrame -Snapshot (New-AgentTurnSnapshot -State $permState)
            if ($transition.pick) {
                $script:approval = $transition.pick
                Invoke-ReplPermissionCommand -State $permState
            }
            else { Invoke-ReplPermissionCommand -State $permState -ReqPerm $transition.to }
            $label = "$($transition.from) -> $($transition.to)"
            Assert-True ($script:AgentPermission -eq $transition.to -and -not $script:AutoApproveCommands -and -not $script:AutoApproveWeb) "Temporary approvals survived $label."

            $undo = Invoke-ReplUndoCommand -State $permState -RootPath $workspacePath -UndoStack @($frame)
            Assert-True ($undo.undo_stack.Count -eq 0 -and $script:AgentPermission -eq $transition.to -and -not $script:AutoApproveCommands -and -not $script:AutoApproveWeb) "Undo revived permissions or approvals from before $label."
            Assert-True ($permState.messages[0].content -like "*Permission mode: $($transition.to).*" -and $permState.messages[0].content -like '*network requests require explicit user confirmation*') "The system prompt still advertised old permissions after $label and undo."

            $script:approval = 'n'
            $webConfirm = Request-AgentWebConfirmation -ToolName 'fetch_url' -Target 'https://example.com/permission-reset'
            Assert-True (-not $webConfirm.approved) "Web confirmation was bypassed after $label."
            if ($transition.to -ne 'ReadOnly') {
                $command = Invoke-AgentTool -Root $workspacePath -Call @{ function = @{
                    name = 'run_command'; arguments = '{"command":"Write-Output permission-reset"}'
                } } | ConvertFrom-Json
                Assert-True ($command.status -eq 'cancelled') "Command confirmation was bypassed after $label."
            }
        }

        $script:AgentPermission = 'Ask'
        $script:StartupPermissionSpecified = $false
        $script:StartupAgentPermission = 'Ask'
        $script:AutoApproveWeb = $false
        $script:AutoApproveCommands = $false
        $script:approval = 'a'
        $webNew = Request-AgentWebConfirmation -ToolName 'fetch_url' -Target 'https://example.com/task4-new'
        Assert-True ($webNew.approved -and $script:AutoApproveWeb -eq $true) 'Web [a]ll did not approve the request for this session.'
        $script:AutoApproveCommands = $true
        $task4New = @{ messages = @(@{ role = 'system'; content = 'sys' }); workspace = $workspacePath; model = 'test-model' }
        $null = Invoke-ReplNewSessionCommand -State $task4New -RootPath $workspacePath -ConfigDir '' -Model 'test-model' -SessionDir $task4Dir -UndoStack @()
        Assert-True ($script:AutoApproveWeb -eq $false) 'Web [a]ll survived /new.'
        Assert-True ($script:AutoApproveCommands -eq $false) '/new left the command-only approval flag set.'

        $script:OutputMode = 'text'
        $script:AgentPermission = 'Ask'
        $script:AutoApproveWeb = $false
        $script:approval = 'a'
        $webFork = Request-AgentWebConfirmation -ToolName 'fetch_url' -Target 'https://example.com/task4-fork'
        Assert-True ($webFork.approved -and $script:AutoApproveWeb -eq $true) 'Web [a]ll did not set the flag before /fork.'
        $script:AutoApproveCommands = $true
        $task4Fork = @{
            session_id = 'sess-task4-fork-src'
            workspace = $workspacePath
            model = 'test-model'
            messages = @(
                @{ role = 'system'; content = 'sys' },
                @{ role = 'user'; content = 'fork-user' },
                @{ role = 'assistant'; content = 'fork-assistant' }
            )
        }
        $task4ForkRes = Invoke-ReplForkCommand -State $task4Fork -SessionDir $task4Dir -NoSession -UndoStack @()
        Assert-True ([string]$task4ForkRes.state.session_id -ne 'sess-task4-fork-src') 'Successful /fork did not create a new session id.'
        Assert-True ($script:AutoApproveWeb -eq $false) 'Web [a]ll survived /fork.'
        Assert-True ($script:AutoApproveCommands -eq $false) '/fork left the command-only approval flag set.'

        $task4Good = Join-Path $task4Dir 'good.jsonl'
        $task4GoodSrc = @{
            session_id = 'sess-task4-good'
            messages = @(
                @{ role = 'system'; content = 'sys' },
                @{ role = 'user'; content = 'task4-imported-user' },
                @{ role = 'assistant'; content = 'task4-imported-assistant' }
            )
        }
        Save-AgentSession -SessionFile $task4Good -State $task4GoodSrc -Workspace $workspacePath -Model 'test-model' -SessionId 'sess-task4-good'
        $script:AgentPermission = 'Ask'
        $script:AutoApproveWeb = $false
        $script:approval = 'a'
        $webImport = Request-AgentWebConfirmation -ToolName 'fetch_url' -Target 'https://example.com/task4-import'
        Assert-True ($webImport.approved -and $script:AutoApproveWeb -eq $true) 'Web [a]ll did not set the flag before /import.'
        $script:AutoApproveCommands = $true
        $task4ImportLive = @{ messages = @(@{ role = 'system'; content = 'live' }); workspace = $workspacePath; model = 'live-model' }
        $task4ImportRes = Invoke-ReplImportCommand -State $task4ImportLive -RootPath $workspacePath -SessionFile '' -Model 'live-model' -UndoStack @() -ImportArg $task4Good
        $task4ImportUsers = @($task4ImportRes.state.messages | Where-Object { $_.role -eq 'user' -and [string]$_.content -eq 'task4-imported-user' })
        Assert-True ($task4ImportUsers.Count -eq 1) 'Successful /import did not load the saved user text.'
        Assert-True ($script:AutoApproveWeb -eq $false) 'Web [a]ll survived /import.'
        Assert-True ($script:AutoApproveCommands -eq $false) '/import left the command-only approval flag set.'

        $script:AgentPermission = 'Ask'
        $script:AutoApproveWeb = $false
        $script:approval = 'a'
        $webResume = Request-AgentWebConfirmation -ToolName 'fetch_url' -Target 'https://example.com/task4-resume'
        Assert-True ($webResume.approved -and $script:AutoApproveWeb -eq $true) 'Web [a]ll did not set the flag before /resume.'
        $script:AutoApproveCommands = $true
        $task4ResumeLive = @{ messages = @(@{ role = 'system'; content = 'live' }); workspace = $workspacePath; model = 'live-model' }
        $task4ResumeRes = Invoke-ReplSessionsCommand -State $task4ResumeLive -SessionDir $task4Dir -SessionFile '' -RootPath $workspacePath -Model 'live-model' -UndoStack @() -ResumeArg 'good.jsonl'
        $task4ResumeUsers = @($task4ResumeRes.state.messages | Where-Object { $_.role -eq 'user' -and [string]$_.content -eq 'task4-imported-user' })
        Assert-True ($task4ResumeUsers.Count -eq 1) 'Successful /resume did not load the saved user text.'
        Assert-True ($script:AutoApproveWeb -eq $false) 'Web [a]ll survived /resume.'
        Assert-True ($script:AutoApproveCommands -eq $false) '/resume left the command-only approval flag set.'

        $script:AutoApproveWeb = $true
        $script:AutoApproveCommands = $true
        $script:AgentPermission = 'AutoEdit'
        $task4MissLive = @{ messages = @(@{ role = 'system'; content = 'live' }); workspace = $workspacePath; model = 'live-model' }
        $null = Invoke-ReplImportCommand -State $task4MissLive -RootPath $workspacePath -SessionFile '' -Model 'live-model' -UndoStack @() -ImportArg (Join-Path $task4Dir 'missing.jsonl')
        Assert-True ($script:AutoApproveWeb -eq $true -and $script:AutoApproveCommands -eq $true -and $script:AgentPermission -eq 'AutoEdit') 'Failed /import cleared session approvals or permission.'
        $task4Other = Join-Path $testRoot 'task4-other-ws'
        New-Item -ItemType Directory -Path $task4Other -Force | Out-Null
        $task4Foreign = Join-Path $task4Dir 'foreign.jsonl'
        $task4ForeignSrc = @{
            messages = @(
                @{ role = 'system'; content = 'sys' },
                @{ role = 'user'; content = 'foreign-user' }
            )
        }
        Save-AgentSession -SessionFile $task4Foreign -State $task4ForeignSrc -Workspace $task4Other -Model 'test-model' -SessionId 'sess-task4-foreign'
        $script:AutoApproveWeb = $true
        $script:AutoApproveCommands = $true
        $script:AgentPermission = 'AutoEdit'
        $task4BadImport = @{ messages = @(@{ role = 'system'; content = 'live' }); workspace = $workspacePath; model = 'live-model' }
        $null = Invoke-ReplImportCommand -State $task4BadImport -RootPath $workspacePath -SessionFile '' -Model 'live-model' -UndoStack @() -ImportArg $task4Foreign
        Assert-True ($script:AutoApproveWeb -eq $true -and $script:AutoApproveCommands -eq $true -and $script:AgentPermission -eq 'AutoEdit') 'Import of another workspace cleared session approvals or permission.'
        $script:AutoApproveWeb = $true
        $script:AutoApproveCommands = $true
        $script:AgentPermission = 'AutoEdit'
        $task4MissResume = @{ messages = @(@{ role = 'system'; content = 'live' }); workspace = $workspacePath; model = 'live-model' }
        $null = Invoke-ReplSessionsCommand -State $task4MissResume -SessionDir $task4Dir -SessionFile '' -RootPath $workspacePath -Model 'live-model' -UndoStack @() -ResumeArg 'missing.jsonl'
        Assert-True ($script:AutoApproveWeb -eq $true -and $script:AutoApproveCommands -eq $true -and $script:AgentPermission -eq 'AutoEdit') 'Resume of a missing session cleared session approvals or permission.'
        $script:AutoApproveWeb = $true
        $script:AutoApproveCommands = $true
        $script:AgentPermission = 'AutoEdit'
        $task4BadResume = @{ messages = @(@{ role = 'system'; content = 'live' }); workspace = $workspacePath; model = 'live-model' }
        $null = Invoke-ReplSessionsCommand -State $task4BadResume -SessionDir $task4Dir -SessionFile '' -RootPath $workspacePath -Model 'live-model' -UndoStack @() -ResumeArg 'foreign.jsonl'
        Assert-True ($script:AutoApproveWeb -eq $true -and $script:AutoApproveCommands -eq $true -and $script:AgentPermission -eq 'AutoEdit') 'Failed /resume cleared session approvals or permission.'
        $script:AutoApproveWeb = $true
        $script:AutoApproveCommands = $true
        $script:AgentPermission = 'AutoEdit'
        $task4BadFork = @{
            session_id = 'sess-task4-bad-fork'
            workspace = $workspacePath
            model = 'test-model'
            messages = @(
                @{ role = 'system'; content = 'sys' },
                @{ role = 'user'; content = 'do a thing' },
                @{ role = 'assistant'; content = ''; tool_calls = @(@{ id = 'missing-tool'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"hello.txt"}' } }) }
            )
        }
        $null = Invoke-ReplForkCommand -State $task4BadFork -SessionDir $task4Dir -NoSession -UndoStack @()
        Assert-True ($script:AutoApproveWeb -eq $true -and $script:AutoApproveCommands -eq $true -and $script:AgentPermission -eq 'AutoEdit') 'Failed /fork cleared session approvals or permission.'

        $script:OutputMode = 'text'
        $script:AgentPermission = 'Ask'
        $script:StartupPermissionSpecified = $false
        $script:StartupAgentPermission = 'Ask'
        $script:AutoApproveWeb = $false
        $script:AutoApproveCommands = $false
        $script:approval = 'a'
        $script:prompts = 0
        $global:task4Host = @()
        $task4CmdCall = @{ id = 't4-cmd'; function = @{ name = 'run_command'; arguments = '{"command":"Write-Output task4-cmd"}' } }
        $task4Cmd1 = Invoke-AgentTool -Root $workspacePath -Call $task4CmdCall | ConvertFrom-Json
        $task4ShellText = $global:task4Host -join "`n"
        Assert-True ($task4Cmd1.status -eq 'executed') 'Shell [a]ll did not run the approved command.'
        Assert-True ($script:AgentPermission -eq 'Ask') "Shell [a]ll changed AgentPermission to $($script:AgentPermission)."
        Assert-True ($script:AutoApproveCommands -eq $true) 'Shell [a]ll did not set the command-only approval flag.'
        $task4Cap = Get-AgentCapabilities -Root $workspacePath
        Assert-True ((-not $task4Cap.exec_requires_confirmation) -and ($task4Cap.permission -eq 'Ask')) 'Command-only approval still told the model that run_command needs confirmation.'
        Assert-True ($task4ShellText -like '*commands are auto-approved for this session*') 'Shell [a]ll did not say commands are auto-approved for this session.'
        Assert-True ($task4ShellText -notlike '*switched permission to Auto*') 'Shell [a]ll still announced a switch to Auto.'
        $task4PromptsAfterAll = $script:prompts
        $script:approval = 'n'
        $task4WriteCall = @{ id = 't4-write'; function = @{ name = 'write_file'; arguments = '{"path":"task4-shell-all.txt","content":"nope"}' } }
        $task4Write = Invoke-AgentTool -Root $workspacePath -Call $task4WriteCall | ConvertFrom-Json
        Assert-True ($task4Write.status -eq 'cancelled' -and $script:prompts -gt $task4PromptsAfterAll) 'Shell [a]ll auto-approved a later file write.'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $workspacePath 'task4-shell-all.txt'))) 'Shell [a]ll created a file without write approval.'
        Assert-True ($script:AgentPermission -eq 'Ask') 'File confirmation after shell [a]ll changed AgentPermission.'
        $script:approval = 'n'
        $task4PromptsBeforeCmd2 = $script:prompts
        $task4Cmd2 = Invoke-AgentTool -Root $workspacePath -Call $task4CmdCall | ConvertFrom-Json
        Assert-True ($task4Cmd2.status -eq 'executed' -and $script:prompts -eq $task4PromptsBeforeCmd2) 'A later run_command was not auto-approved after shell [a]ll.'
        $task4AfterShell = @{ messages = @(@{ role = 'system'; content = 'sys' }); workspace = $workspacePath; model = 'test-model' }
        $null = Invoke-ReplNewSessionCommand -State $task4AfterShell -RootPath $workspacePath -ConfigDir '' -Model 'test-model' -SessionDir $task4Dir -UndoStack @()
        Assert-True ($script:AutoApproveCommands -eq $false) '/new after shell [a]ll left the command flag set.'
        $task4CapAfter = Get-AgentCapabilities -Root $workspacePath
        Assert-True ($task4CapAfter.exec_requires_confirmation) '/new left run_command auto-approved in capabilities.'
        $script:approval = 'n'
        $task4PromptsBeforeCmd3 = $script:prompts
        $task4Cmd3 = Invoke-AgentTool -Root $workspacePath -Call $task4CmdCall | ConvertFrom-Json
        Assert-True ($task4Cmd3.status -eq 'cancelled' -and $script:prompts -gt $task4PromptsBeforeCmd3) '/new did not make the next run_command ask again.'

        $script:OutputMode = 'text'
        $script:StartupPermissionSpecified = $false
        $script:StartupAgentPermission = 'Auto'
        $script:AgentPermission = 'Ask'
        $script:AutoApproveWeb = $true
        $script:AutoApproveCommands = $true
        $script:approval = 'a'
        $task4EditCall = @{ id = 't4-edit-all'; function = @{ name = 'write_file'; arguments = '{"path":"task4-file-all.txt","content":"yes"}' } }
        $task4Edit = Invoke-AgentTool -Root $workspacePath -Call $task4EditCall | ConvertFrom-Json
        Assert-True ($task4Edit.status -eq 'written' -and $script:AgentPermission -eq 'AutoEdit') 'File [a]ll did not switch permission to AutoEdit.'
        $task4AskNew = @{ messages = @(@{ role = 'system'; content = 'old' }); workspace = $workspacePath; model = 'test-model' }
        $task4AskRes = Invoke-ReplNewSessionCommand -State $task4AskNew -RootPath $workspacePath -ConfigDir '' -Model 'test-model' -SessionDir $task4Dir -UndoStack @()
        Assert-True ($script:AgentPermission -eq 'Ask') "Process without -Permission returned $($script:AgentPermission) from /new after file [a]ll."
        Assert-True (([string]$task4AskRes.state.messages[0].content) -match 'Permission mode: Ask\.') '/new did not sync capabilities back to Ask.'
        Assert-True ($script:AutoApproveWeb -eq $false -and $script:AutoApproveCommands -eq $false) '/new after file [a]ll left a session approval flag set.'

        $script:StartupPermissionSpecified = $true
        $script:StartupAgentPermission = 'Auto'
        $script:AgentPermission = 'Ask'
        $task4AutoNew = @{ messages = @(@{ role = 'system'; content = 'old' }); workspace = $workspacePath; model = 'test-model' }
        $task4AutoRes = Invoke-ReplNewSessionCommand -State $task4AutoNew -RootPath $workspacePath -ConfigDir '' -Model 'test-model' -SessionDir $task4Dir -UndoStack @()
        Assert-True ($script:AgentPermission -eq 'Auto') "Process started with -Permission Auto restored $($script:AgentPermission) on /new."
        Assert-True (([string]$task4AutoRes.state.messages[0].content) -match 'Permission mode: Auto\.') '/new did not sync capabilities back to the startup Auto permission.'

        $script:OutputMode = 'json'
        $script:AgentPermission = 'Ask'
        $script:AutoApproveCommands = $true
        $script:prompts = 0
        $task4JsonAsk = Invoke-AgentTool -Root $workspacePath -Call $task4CmdCall | ConvertFrom-Json
        Assert-True ($task4JsonAsk.status -eq 'cancelled' -and $script:prompts -eq 0) 'JSON mode ran a command without Auto permission.'
        $script:AgentPermission = 'Auto'
        $task4JsonAuto = Invoke-AgentTool -Root $workspacePath -Call $task4CmdCall | ConvertFrom-Json
        Assert-True ($task4JsonAuto.status -eq 'executed' -and $script:prompts -eq 0) 'JSON mode with Auto permission did not run the command.'
        $script:OutputMode = 'text'

        $task4Cfg = Join-Path $testRoot 'task4.env'
        Save-AgentConfig -Path $task4Cfg -Config @{
            SHELLOSSUS_BASE_URL = 'https://example.invalid/v1'
            SHELLOSSUS_MODEL = 'test-model'
            SHELLOSSUS_API_KEY = 'test-key'
        }
        $script:task4UseApproval = $false
        $global:task4Host = @()
        $global:task4Queue = @('/permission Ask', '/status', '/new', '/status', '/exit')
        & "$PSScriptRoot\..\shellossus.ps1" -Workspace $workspacePath -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -Permission Auto -Mode text -NoSession -ConfigPath $task4Cfg
        $task4AutoText = $global:task4Host -join "`n"
        $task4AutoPermLines = @($global:task4Host | Where-Object { $_ -like '*Permission:*' })
        Assert-True ($task4AutoText -like '*Permission mode set to: Ask*') 'REPL started with -Permission Auto did not accept /permission Ask.'
        Assert-True ($task4AutoPermLines.Count -ge 1 -and $task4AutoPermLines[-1] -match '\[Auto\]') 'REPL started with -Permission Auto did not keep Auto after /new.'
        $global:task4Host = @()
        $global:task4Queue = @('/permission Auto', '/new', '/status', '/exit')
        & "$PSScriptRoot\..\shellossus.ps1" -Workspace $workspacePath -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -Mode text -NoSession -ConfigPath $task4Cfg
        $task4DefaultText = $global:task4Host -join "`n"
        $task4DefaultPermLines = @($global:task4Host | Where-Object { $_ -like '*Permission:*' })
        Assert-True ($task4DefaultText -like '*Permission mode set to: Auto*') 'REPL started without -Permission did not accept /permission Auto.'
        Assert-True ($task4DefaultPermLines.Count -ge 1 -and $task4DefaultPermLines[-1] -match '\[Ask\]' -and $task4DefaultPermLines[-1] -notmatch '\[Auto\]') 'REPL started without -Permission did not return to Ask after /new.'
    }
    finally {
        $script:AgentPermission = $task4SavedPerm
        $script:OutputMode = $task4SavedMode
        $script:AutoApproveWeb = $task4SavedWeb
        $script:StartupPermissionSpecified = $task4SavedStartupSpecified
        $script:StartupAgentPermission = $task4SavedStartupPerm
        $script:AutoApproveCommands = $task4SavedCmd
        $script:PermissionRevision = $task4SavedRevision
        $script:approval = ''
        $script:task4UseApproval = $false
        $global:task4Queue = @()
        Remove-Item Function:\Read-Host -ErrorAction SilentlyContinue
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
    }

    # Task 7: /import parses into temporary state. A broken JSONL reports the error and leaves the live session alone. A valid import still replaces the session and resets permission when -Permission was not passed.
    $task7SavedPerm = $script:AgentPermission
    $task7SavedMode = $script:OutputMode
    $task7SavedWeb = $script:AutoApproveWeb
    $task7SavedStartupSpecified = $script:StartupPermissionSpecified
    $task7SavedStartupPerm = $script:StartupAgentPermission
    $task7SavedCmd = $script:AutoApproveCommands
    $task7SavedTodos = @($script:ActiveSessionTodos)
    $task7Dir = Join-Path $testRoot 'task7-sessions'
    New-Item -ItemType Directory -Path $task7Dir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $workspacePath 'AGENTS.md') -Value 'TASK7-DISK-AGENTS' -Encoding UTF8
    $task7Good = Join-Path $task7Dir 'good.jsonl'
    $script:ActiveSessionTodos = @(@{ content = 'IMPORTED-TODO'; status = 'pending' })
    $task7GoodSrc = @{
        session_id = 'sess-task7-good'
        session_name = 'IMPORTED-NAME'
        leaf_id = 'e0001'
        messages = @(
            @{ role = 'system'; content = 'STALE-TASK7-SYSTEM' },
            @{ id = 'e0001'; parent_id = $null; role = 'user'; content = 'IMPORTED-USER' }
        )
        tree_entries = @(
            @{ id = 'e0001'; parent_id = $null; role = 'user'; content = 'IMPORTED-USER' },
            @{ id = 'e0009'; parent_id = 'e0001'; role = 'assistant'; content = 'IMPORTED-TREE' }
        )
        todos = @(@{ content = 'IMPORTED-TODO'; status = 'pending' })
    }
    Save-AgentSession -SessionFile $task7Good -State $task7GoodSrc -Workspace $workspacePath -Model 'imported-model' -SessionId 'sess-task7-good'
    $task7Bad = Join-Path $task7Dir 'broken.jsonl'
    $task7BadLines = @(Get-Content -LiteralPath $task7Good -Encoding UTF8)
    $task7BadLines += 'this is not json'
    Set-Content -LiteralPath $task7Bad -Value $task7BadLines -Encoding UTF8
    $global:task7Host = @()
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $Separator, $ForegroundColor, $BackgroundColor)
        $text = ($Object | ForEach-Object { [string]$_ }) -join ' '
        if ($text) { $global:task7Host = @($global:task7Host) + @($text) }
    }
    try {
        $script:OutputMode = 'text'
        $script:StartupPermissionSpecified = $false
        $script:StartupAgentPermission = 'Auto'
        $script:AgentPermission = 'AutoEdit'
        $script:AutoApproveWeb = $true
        $script:AutoApproveCommands = $true
        $script:ActiveSessionTodos = @(@{ content = 'LIVE-ACTIVE-TODO'; status = 'in_progress' })
        $task7Live = @{
            session_id = 'sess-task7-live'
            session_name = 'LIVE-NAME'
            parent_session = 'sess-task7-parent'
            leaf_id = 'live-leaf'
            workspace = $workspacePath
            model = 'live-model'
            messages = @(
                @{ role = 'system'; content = 'LIVE-SYSTEM' },
                @{ role = 'user'; content = 'LIVE-USER' }
            )
            tree_entries = @(
                @{ id = 'live-leaf'; parent_id = $null; role = 'user'; content = 'LIVE-TREE' }
            )
            todos = @(
                @{ content = 'LIVE-TODO'; status = 'pending' }
            )
        }
        $task7Fail = Invoke-ReplImportCommand -State $task7Live -RootPath $workspacePath -SessionFile '' -Model 'live-model' -UndoStack @() -ImportArg $task7Bad
        Assert-True ([string]$task7Live.session_name -eq 'LIVE-NAME') 'Failed /import changed the live session name.'
        Assert-True (@($task7Live.tree_entries).Count -eq 1 -and [string]$task7Live.tree_entries[0].id -eq 'live-leaf' -and [string]$task7Live.tree_entries[0].content -eq 'LIVE-TREE') 'Failed /import changed the live tree.'
        Assert-True (@($task7Live.todos).Count -eq 1 -and [string]$task7Live.todos[0].content -eq 'LIVE-TODO' -and [string]$task7Live.todos[0].status -eq 'pending') 'Failed /import changed the live todo.'
        Assert-True (@($task7Live.messages).Count -eq 2 -and [string]$task7Live.messages[0].content -eq 'LIVE-SYSTEM' -and [string]$task7Live.messages[1].role -eq 'user' -and [string]$task7Live.messages[1].content -eq 'LIVE-USER') 'Failed /import changed the live messages.'
        Assert-True (@($script:ActiveSessionTodos).Count -eq 1 -and [string]$script:ActiveSessionTodos[0].content -eq 'LIVE-ACTIVE-TODO' -and [string]$script:ActiveSessionTodos[0].status -eq 'in_progress') 'Failed /import changed ActiveSessionTodos.'
        Assert-True ([string]$task7Live.session_id -eq 'sess-task7-live' -and [string]$task7Live.parent_session -eq 'sess-task7-parent' -and [string]$task7Live.leaf_id -eq 'live-leaf') 'Failed /import changed live session identity.'
        Assert-True ([string]$task7Fail.session_file -eq '') 'Failed /import adopted the broken session file.'
        $task7FailText = $global:task7Host -join "`n"
        Assert-True ($task7FailText -like '*Import failed*') "Failed /import did not report the error: $task7FailText"
        Assert-True ($task7FailText -notlike '*Imported session*') 'Failed /import reported success.'
        Assert-True ($script:AgentPermission -eq 'AutoEdit' -and $script:AutoApproveWeb -eq $true -and $script:AutoApproveCommands -eq $true) 'Failed /import reset permission or web approval.'

        $global:task7Host = @()
        $script:StartupPermissionSpecified = $false
        $script:StartupAgentPermission = 'Auto'
        $script:AgentPermission = 'Auto'
        $script:AutoApproveWeb = $true
        $script:AutoApproveCommands = $true
        $script:ActiveSessionTodos = @(@{ content = 'LIVE-ACTIVE-TODO'; status = 'in_progress' })
        $task7LiveOk = @{
            session_id = 'sess-task7-live'
            session_name = 'LIVE-NAME'
            parent_session = 'sess-task7-parent'
            leaf_id = 'live-leaf'
            workspace = $workspacePath
            model = 'live-model'
            messages = @(
                @{ role = 'system'; content = 'LIVE-SYSTEM' },
                @{ role = 'user'; content = 'LIVE-USER' }
            )
            tree_entries = @(
                @{ id = 'live-leaf'; parent_id = $null; role = 'user'; content = 'LIVE-TREE' }
            )
            todos = @(
                @{ content = 'LIVE-TODO'; status = 'pending' }
            )
        }
        $task7Ok = Invoke-ReplImportCommand -State $task7LiveOk -RootPath $workspacePath -SessionFile '' -Model 'live-model' -UndoStack @() -ImportArg $task7Good
        Assert-True ([string]$task7Ok.state.session_name -eq 'IMPORTED-NAME') 'Valid /import did not replace the session name.'
        $task7TreeText = (@($task7Ok.state.tree_entries | ForEach-Object { [string]$_.content }) -join "`n")
        Assert-True (($task7TreeText -like '*IMPORTED-TREE*') -and ($task7TreeText -notlike '*LIVE-TREE*')) 'Valid /import did not replace the session tree.'
        Assert-True (@($task7Ok.state.todos).Count -eq 1 -and [string]$task7Ok.state.todos[0].content -eq 'IMPORTED-TODO') 'Valid /import did not replace the session todo.'
        Assert-True (@($script:ActiveSessionTodos).Count -eq 1 -and [string]$script:ActiveSessionTodos[0].content -eq 'IMPORTED-TODO') 'Valid /import did not replace ActiveSessionTodos.'
        $task7OkUsers = @($task7Ok.state.messages | Where-Object { $_.role -eq 'user' -and [string]$_.content -eq 'IMPORTED-USER' })
        $task7OkLiveLeft = @($task7Ok.state.messages | Where-Object { [string]$_.content -eq 'LIVE-USER' })
        Assert-True ($task7OkUsers.Count -eq 1 -and $task7OkLiveLeft.Count -eq 0) 'Valid /import did not replace the live user message.'
        Assert-True ($script:AgentPermission -eq 'Ask' -and $script:AutoApproveWeb -eq $false -and $script:AutoApproveCommands -eq $false) "Valid /import without -Permission left permission=$($script:AgentPermission) web=$($script:AutoApproveWeb) commands=$($script:AutoApproveCommands)."
        $task7Sys = [string]$task7Ok.state.messages[0].content
        Assert-True ($task7Ok.state.messages[0].role -eq 'system' -and $task7Sys.Contains('TASK7-DISK-AGENTS') -and (-not $task7Sys.Contains('STALE-TASK7-SYSTEM')) -and $task7Sys.Contains('Permission mode: Ask.')) 'Valid /import did not rebuild the system prompt from disk and reset permission.'
        $task7OkText = $global:task7Host -join "`n"
        Assert-True ($task7OkText -like '*Imported session*') "Valid /import did not report success: $task7OkText"
    }
    finally {
        $script:AgentPermission = $task7SavedPerm
        $script:OutputMode = $task7SavedMode
        $script:AutoApproveWeb = $task7SavedWeb
        $script:StartupPermissionSpecified = $task7SavedStartupSpecified
        $script:StartupAgentPermission = $task7SavedStartupPerm
        $script:AutoApproveCommands = $task7SavedCmd
        $script:ActiveSessionTodos = @($task7SavedTodos)
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
    }

    # Task 8: a -Session file that does not exist yet is the path run_command publishes.
    $task8Dir = Join-Path $testRoot 'task8-sessions'
    New-Item -ItemType Directory -Path $task8Dir -Force | Out-Null
    $task8Missing = Join-Path $task8Dir 'fresh-task8.jsonl'
    $task8Out = Join-Path $task8Dir 'published-env.txt'
    Assert-True (-not (Test-Path -LiteralPath $task8Missing)) 'Task 8 fixture session file already existed.'
    $task8SavedEnvFile = $env:SHELLOSSUS_SESSION_FILE
    $env:SHELLOSSUS_SESSION_FILE = 'stale-task8-session-file'
    $task8Cmd = '!Set-Content -LiteralPath "' + $task8Out + '" -Value $env:SHELLOSSUS_SESSION_FILE -Encoding ascii'
    $global:task8Queue = @($task8Cmd, '/exit')
    function global:Read-Host {
        param($Prompt)
        if (-not $global:task8Queue -or $global:task8Queue.Count -eq 0) { return '/exit' }
        $next = $global:task8Queue[0]
        if ($global:task8Queue.Count -eq 1) { $global:task8Queue = @() }
        else { $global:task8Queue = @($global:task8Queue[1..($global:task8Queue.Count - 1)]) }
        return $next
    }
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $Separator, $ForegroundColor, $BackgroundColor)
    }
    try {
        & "$PSScriptRoot\..\shellossus.ps1" -Workspace $workspacePath -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -Session $task8Missing -SessionDir $task8Dir -ConfigPath $setupCfgFile
        Assert-True (Test-Path -LiteralPath $task8Out) 'run_command did not record SHELLOSSUS_SESSION_FILE for a new -Session path.'
        $task8Published = ([string](Get-Content -LiteralPath $task8Out -Raw -Encoding ascii)).Trim()
        Assert-True ($task8Published -eq $task8Missing) "A -Session path that does not exist yet was not published. Expected '$task8Missing', got '$task8Published'."
    }
    finally {
        $env:SHELLOSSUS_SESSION_FILE = $task8SavedEnvFile
        Remove-Item Function:\global:Read-Host -ErrorAction SilentlyContinue
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        Remove-Variable -Name task8Queue -Scope Global -ErrorAction SilentlyContinue
    }

    # Task 8: a .jsonl export writes the export file and leaves the session path run_command publishes unchanged.
    $task8Live = Join-Path $task8Dir 'live-task8.jsonl'
    $task8Export = Join-Path $task8Dir 'export-task8.jsonl'
    $task8SavedActive = $script:ActiveSessionFile
    $task8SavedId = $script:ActiveSessionId
    $task8SavedModel = $script:ActiveModelId
    $task8SavedEnvFile2 = $env:SHELLOSSUS_SESSION_FILE
    $script:ActiveSessionFile = $task8Live
    $script:ActiveSessionId = 'sess-task8-live'
    $script:ActiveModelId = 'task8-live-model'
    $env:SHELLOSSUS_SESSION_FILE = 'stale-task8-session-file'
    $task8ExportState = @{
        session_id = 'sess-task8-live'
        session_name = 'Task 8 Live'
        workspace = $workspacePath
        model = 'task8-live-model'
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'Export me' },
            @{ role = 'assistant'; content = 'Exported answer' }
        )
    }
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $Separator, $ForegroundColor, $BackgroundColor)
    }
    try {
        $null = Export-AgentSessionOutput -State $task8ExportState -ExportPath $task8Export -RootPath $workspacePath -Model 'task8-live-model'
        Assert-True (Test-Path -LiteralPath $task8Export) 'JSONL export did not write the export file.'
        $task8ExportRaw = [string](Get-Content -LiteralPath $task8Export -Raw -Encoding UTF8)
        Assert-True ($task8ExportRaw.Contains('Exported answer')) 'JSONL export did not contain the session text.'
        $task8Child = Invoke-ShellCommand -Root $workspacePath -Command 'Write-Output $env:SHELLOSSUS_SESSION_FILE'
        $task8PublishedExport = ([string]$task8Child.output).Trim()
        Assert-True ($task8PublishedExport -eq $task8Live) "JSONL export changed the session file run_command publishes. Expected '$task8Live', got '$task8PublishedExport'."
    }
    finally {
        $script:ActiveSessionFile = $task8SavedActive
        $script:ActiveSessionId = $task8SavedId
        $script:ActiveModelId = $task8SavedModel
        $env:SHELLOSSUS_SESSION_FILE = $task8SavedEnvFile2
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
    }

    # Task 8: /save with a new name publishes that file, and saving it again keeps publishing it.
    $task8Before = Join-Path $task8Dir 'before-save.jsonl'
    $task8Named = Join-Path $task8Dir 'after-save.jsonl'
    $task8SavedActive2 = $script:ActiveSessionFile
    $task8SavedId2 = $script:ActiveSessionId
    $task8SavedModel2 = $script:ActiveModelId
    $task8SavedEnvFile3 = $env:SHELLOSSUS_SESSION_FILE
    $script:ActiveSessionFile = $task8Before
    $script:ActiveSessionId = 'sess-task8-before'
    $script:ActiveModelId = 'task8-before-model'
    $env:SHELLOSSUS_SESSION_FILE = 'stale-task8-session-file'
    $task8SaveState = @{
        session_id = 'sess-task8-save'
        workspace = $workspacePath
        model = 'task8-save-model'
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'Save me' }
        )
    }
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $Separator, $ForegroundColor, $BackgroundColor)
    }
    try {
        $task8Save = Invoke-ReplSaveCommand -State $task8SaveState -SessionDir $task8Dir -SessionFile $task8Before -RootPath $workspacePath -Model 'task8-save-model' -SaveArg 'after-save'
        Assert-True ([string]$task8Save.session_file -eq $task8Named) "/save did not switch to the named session file. Expected '$task8Named', got '$($task8Save.session_file)'."
        Assert-True (Test-Path -LiteralPath $task8Named) '/save did not write the named session file.'
        $task8SaveChild = Invoke-ShellCommand -Root $workspacePath -Command 'Write-Output $env:SHELLOSSUS_SESSION_FILE'
        $task8PublishedSave = ([string]$task8SaveChild.output).Trim()
        Assert-True ($task8PublishedSave -eq $task8Named) "/save did not publish the new session file. Expected '$task8Named', got '$task8PublishedSave'."
        Save-AgentSession -SessionFile $task8Named -State $task8SaveState -Workspace $workspacePath -Model 'task8-save-model'
        $task8TurnChild = Invoke-ShellCommand -Root $workspacePath -Command 'Write-Output $env:SHELLOSSUS_SESSION_FILE'
        $task8PublishedTurn = ([string]$task8TurnChild.output).Trim()
        Assert-True ($task8PublishedTurn -eq $task8Named) "Ordinary save of the current session file did not keep publishing it. Expected '$task8Named', got '$task8PublishedTurn'."
    }
    finally {
        $script:ActiveSessionFile = $task8SavedActive2
        $script:ActiveSessionId = $task8SavedId2
        $script:ActiveModelId = $task8SavedModel2
        $env:SHELLOSSUS_SESSION_FILE = $task8SavedEnvFile3
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
    }

    # Regression (Task 9): -Mode json without -Prompt must not enter the REPL or print "You:".
    # The failure is a JSONL error that names -Prompt. -Mode text without -Prompt still reads input.
    $task9Cfg = Join-Path $testRoot 'task9-ready.env'
    Save-AgentConfig -Path $task9Cfg -Config @{
        SHELLOSSUS_BASE_URL = 'https://example.invalid/v1'
        SHELLOSSUS_MODEL = 'test-model'
        SHELLOSSUS_API_KEY = 'task9-key'
    }
    $task9Script = Join-Path $PSScriptRoot '..\shellossus.ps1'
    $task9Shell = (Get-AgentEnvironment -Root $workspacePath).shell_exe
    $task9Cases = @(
        @{ label = 'text'; mode = 'text'; marker = 'task9-text-readhost.txt'; expectRead = $true },
        @{ label = 'json'; mode = 'json'; marker = 'task9-json-readhost.txt'; expectRead = $false }
    )
    foreach ($task9Case in $task9Cases) {
        $task9Marker = Join-Path $testRoot $task9Case.marker
        if (Test-Path -LiteralPath $task9Marker) { Remove-Item -LiteralPath $task9Marker -Force }
        $task9Out = Join-Path $testRoot ("task9-" + $task9Case.label + '.out')
        $task9Err = Join-Path $testRoot ("task9-" + $task9Case.label + '.err')
        $task9Cmd = "function global:Read-Host { param(`$Prompt) Set-Content -LiteralPath '$($task9Marker.Replace("'", "''"))' -Value 'called' -Encoding Ascii; return '/exit' }; `$env:SHELLOSSUS_BASE_URL = ''; `$env:SHELLOSSUS_MODEL = ''; `$env:SHELLOSSUS_API_KEY = ''; `$env:SHELLOSSUS_WORKSPACE = ''; & '$($task9Script.Replace("'", "''"))' -Mode $($task9Case.mode) -ConfigPath '$($task9Cfg.Replace("'", "''"))' -Workspace '$($workspacePath.Replace("'", "''"))' -NoSession"
        $task9Args = Get-AgentCommandArguments -CommandText $task9Cmd
        $task9Proc = Start-Process -FilePath $task9Shell -ArgumentList $task9Args -WorkingDirectory $workspacePath -RedirectStandardOutput $task9Out -RedirectStandardError $task9Err -NoNewWindow -PassThru
        $task9Exited = $task9Proc.WaitForExit(20000)
        if (-not $task9Exited) { Stop-Process -Id $task9Proc.Id -Force -ErrorAction SilentlyContinue }
        $task9OutText = ''
        $task9ErrText = ''
        if (Test-Path -LiteralPath $task9Out) { $task9OutText = [string](Get-Content -LiteralPath $task9Out -Raw -ErrorAction SilentlyContinue) }
        if (Test-Path -LiteralPath $task9Err) { $task9ErrText = [string](Get-Content -LiteralPath $task9Err -Raw -ErrorAction SilentlyContinue) }
        Assert-True $task9Exited "shellossus -Mode $($task9Case.mode) without -Prompt did not exit. stderr: $task9ErrText"
        $task9Read = Test-Path -LiteralPath $task9Marker
        if ($task9Case.expectRead) {
            Assert-True $task9Read "shellossus -Mode text without -Prompt did not call the Read-Host stand-in. stdout: $task9OutText stderr: $task9ErrText"
        }
        else {
            Assert-True (-not $task9Read) 'shellossus -Mode json without -Prompt called the Read-Host stand-in.'
            Assert-True ($task9OutText -notlike '*You:*') "shellossus -Mode json without -Prompt wrote a You: prompt to stdout: $task9OutText"
            $task9SawPromptError = $false
            foreach ($task9Line in @($task9OutText -split "[\r\n]+")) {
                if (-not $task9Line.Trim()) { continue }
                $task9Ev = $task9Line | ConvertFrom-Json -ErrorAction Stop
                Assert-True ([bool]$task9Ev.type) "Unexpected non-JSON stdout in -Mode json without -Prompt: $task9Line"
                if ($task9Ev.type -eq 'turn_end' -and $task9Ev.status -eq 'error' -and [string]$task9Ev.error -like '*-Prompt*') {
                    $task9SawPromptError = $true
                }
            }
            Assert-True $task9SawPromptError "Expected a JSONL turn_end error naming -Prompt. stdout: $task9OutText stderr: $task9ErrText"
        }
    }

    # Task 13: an empty session path must not claim the session was saved.
    # A /save that writes a real file still prints that path.
    $task13Dir = Join-Path $testRoot 'task13-save'
    New-Item -ItemType Directory -Path $task13Dir -Force | Out-Null
    $task13State = @{
        session_id = 'task13-empty'
        workspace = $workspacePath
        model = 'task13-model'
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'unsaved' }
        )
    }
    $script:task13SaveHost = @()
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $Separator, $ForegroundColor, $BackgroundColor)
        $text = ($Object | ForEach-Object { [string]$_ }) -join ' '
        $script:task13SaveHost += $text
    }
    try {
        $task13Empty = Invoke-ReplSaveCommand -State $task13State -SessionDir $task13Dir -SessionFile '' -RootPath $workspacePath -Model 'task13-model' -SaveArg ''
        $task13EmptyText = $script:task13SaveHost -join "`n"
        Assert-True ($task13EmptyText -notlike '*Saved session*') "Empty /save printed Saved session: $task13EmptyText"
        Assert-True ([string]$task13Empty.session_file -eq '') 'Empty /save returned a session path.'
        $task13Files = @(Get-ChildItem -LiteralPath $task13Dir -Filter '*.jsonl' -File -ErrorAction SilentlyContinue)
        Assert-True ($task13Files.Count -eq 0) 'Empty /save wrote a session file.'
        $script:task13SaveHost = @()
        $task13NamedPath = Join-Path $task13Dir 'kept-name.jsonl'
        $task13Named = Invoke-ReplSaveCommand -State $task13State -SessionDir $task13Dir -SessionFile '' -RootPath $workspacePath -Model 'task13-model' -SaveArg 'kept-name'
        $task13NamedText = $script:task13SaveHost -join "`n"
        Assert-True (Test-Path -LiteralPath $task13NamedPath) 'Named /save did not write the session file.'
        Assert-True (($task13NamedText -like '*Saved session*') -and $task13NamedText.Contains($task13NamedPath)) "Named /save did not print the saved path: $task13NamedText"
        Assert-True ([string]$task13Named.session_file -eq $task13NamedPath) 'Named /save did not return the written path.'
    }
    finally {
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        Remove-Variable -Name task13SaveHost -Scope Script -ErrorAction SilentlyContinue
    }

    # Configurable RequestTimeoutSec: precedence (CLI > env > config > default 180), -Setup preservation/override,
    # JSON turn_end error on invalid launch value, HTTP/spinner defaults, step retry budget clamping/cutoff, and TUI status card.
    $savedCliTimeout = $script:RequestTimeoutSec
    $savedCliRetryBudget = $script:MaxStepRetryBudgetSec
    $savedEnvTimeout = $env:SHELLOSSUS_REQUEST_TIMEOUT_SEC
    $savedEnvKeyForTimeout = $env:SHELLOSSUS_API_KEY
    try {
        Remove-Item Env:SHELLOSSUS_REQUEST_TIMEOUT_SEC -ErrorAction SilentlyContinue
        $env:SHELLOSSUS_API_KEY = 'timeout-test-key'

        $precEmptyCfg = Join-Path $testRoot 'timeout-prec-empty.env'
        Save-AgentConfig -Path $precEmptyCfg -Config @{
            SHELLOSSUS_BASE_URL = 'https://example.invalid/v1'
            SHELLOSSUS_MODEL = 'test-model'
        }
        $precWithCfg = Join-Path $testRoot 'timeout-prec-set.env'
        Save-AgentConfig -Path $precWithCfg -Config @{
            SHELLOSSUS_BASE_URL = 'https://example.invalid/v1'
            SHELLOSSUS_MODEL = 'test-model'
            SHELLOSSUS_REQUEST_TIMEOUT_SEC = '240'
        }

        $global:capturedCliTimeouts = @()
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $global:capturedCliTimeouts += [int]$TimeoutSec
            $resp = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'ok' } }) } | ConvertTo-Json -Depth 8 -Compress
            Set-Content -LiteralPath $OutFile -Value $resp -Encoding UTF8 -NoNewline
        }
        try {
            $null = & "$PSScriptRoot\..\shellossus.ps1" -Workspace $workspacePath -ConfigPath $precEmptyCfg -Prompt 'ping' -Mode json -NoSession
            $null = & "$PSScriptRoot\..\shellossus.ps1" -Workspace $workspacePath -ConfigPath $precWithCfg -Prompt 'ping' -Mode json -NoSession
            $env:SHELLOSSUS_REQUEST_TIMEOUT_SEC = '360'
            $null = & "$PSScriptRoot\..\shellossus.ps1" -Workspace $workspacePath -ConfigPath $precWithCfg -Prompt 'ping' -Mode json -NoSession
            $null = & "$PSScriptRoot\..\shellossus.ps1" -Workspace $workspacePath -ConfigPath $precWithCfg -RequestTimeoutSec 480 -Prompt 'ping' -Mode json -NoSession
            Remove-Item Env:SHELLOSSUS_REQUEST_TIMEOUT_SEC -ErrorAction SilentlyContinue
            Assert-True (($global:capturedCliTimeouts -join ',') -eq '180,240,360,480') "Unexpected RequestTimeoutSec precedence order: $($global:capturedCliTimeouts -join ',')"
        }
        finally {
            Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
            Remove-Variable -Name capturedCliTimeouts -Scope Global -ErrorAction SilentlyContinue
            Remove-Item Env:SHELLOSSUS_REQUEST_TIMEOUT_SEC -ErrorAction SilentlyContinue
        }

        # -Setup preserves existing SHELLOSSUS_REQUEST_TIMEOUT_SEC and overrides when -RequestTimeoutSec is passed.
        $setupTimeoutCfg = Join-Path $testRoot 'setup-timeout.env'
        Save-AgentConfig -Path $setupTimeoutCfg -Config @{
            SHELLOSSUS_BASE_URL = 'https://old.invalid/v1'
            SHELLOSSUS_MODEL = 'old-model'
            SHELLOSSUS_API_KEY = 'old-key'
            SHELLOSSUS_REQUEST_TIMEOUT_SEC = '300'
        }
        function global:Read-Host {
            param($Prompt, [switch]$AsSecureString)
            if ($AsSecureString) { return }
            return ''
        }
        function Write-Host {
            param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
        }
        try {
            & "$PSScriptRoot\..\shellossus.ps1" -Setup -ConfigPath $setupTimeoutCfg -BaseUrl 'https://new.invalid/v1' -Model 'new-model'
            $afterPreserve = Read-AgentConfig -Path $setupTimeoutCfg
            Assert-True ($afterPreserve.SHELLOSSUS_REQUEST_TIMEOUT_SEC -eq '300' -and $afterPreserve.SHELLOSSUS_MODEL -eq 'new-model') '-Setup without -RequestTimeoutSec did not preserve SHELLOSSUS_REQUEST_TIMEOUT_SEC.'

            & "$PSScriptRoot\..\shellossus.ps1" -Setup -ConfigPath $setupTimeoutCfg -BaseUrl 'https://new.invalid/v1' -Model 'new-model' -RequestTimeoutSec 540
            $afterOverride = Read-AgentConfig -Path $setupTimeoutCfg
            Assert-True ($afterOverride.SHELLOSSUS_REQUEST_TIMEOUT_SEC -eq '540') '-Setup with -RequestTimeoutSec 540 did not persist 540.'

            $badSetupThrew = $false
            try {
                & "$PSScriptRoot\..\shellossus.ps1" -Setup -ConfigPath $setupTimeoutCfg -BaseUrl 'https://new.invalid/v1' -Model 'bad-model' -RequestTimeoutSec 9
            }
            catch {
                if ($_.Exception.Message -eq 'RequestTimeoutSec must be an integer between 10 and 1800.') { $badSetupThrew = $true }
            }
            Assert-True ($badSetupThrew -and (Read-AgentConfig -Path $setupTimeoutCfg).SHELLOSSUS_REQUEST_TIMEOUT_SEC -eq '540') '-Setup accepted invalid -RequestTimeoutSec 9 or overwrote existing config.'
        }
        finally {
            Remove-Item Function:\global:Read-Host -ErrorAction SilentlyContinue
            Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        }

        # Invalid -RequestTimeoutSec in -Mode json emits turn_end error and throws.
        foreach ($badLaunchVal in @('0', '9', '1801', 'abc')) {
            $script:badJsonLines = @()
            $badLaunchThrew = $false
            try {
                & "$PSScriptRoot\..\shellossus.ps1" -Workspace $workspacePath -ConfigPath $precEmptyCfg -RequestTimeoutSec $badLaunchVal -Prompt 'ping' -Mode json -NoSession 6>&1 | ForEach-Object { $script:badJsonLines += [string]$_ }
            }
            catch {
                if ($_.Exception.Message -eq 'RequestTimeoutSec must be an integer between 10 and 1800.') { $badLaunchThrew = $true }
            }
            $sawTurnEndErr = $false
            foreach ($jl in $script:badJsonLines) {
                if (-not ([string]$jl).Trim()) { continue }
                $jev = ([string]$jl) | ConvertFrom-Json -ErrorAction Stop
                if ($jev.type -eq 'turn_end' -and $jev.status -eq 'error' -and $jev.error -eq 'RequestTimeoutSec must be an integer between 10 and 1800.') {
                    $sawTurnEndErr = $true
                }
            }
            Remove-Variable -Name badJsonLines -Scope Script -ErrorAction SilentlyContinue
            Assert-True ($badLaunchThrew -and $sawTurnEndErr) "Expected JSON turn_end error and exception for -RequestTimeoutSec '$badLaunchVal'."
        }

        # Invoke-AgentHttpRequest and Wait-AgentProcessWithSpinner default to $script:RequestTimeoutSec.
        $null = Set-AgentRequestTimeout -TimeoutSpec '315'
        $script:defaultHttpCaptured = 0
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $script:defaultHttpCaptured = [int]$TimeoutSec
            Set-Content -LiteralPath $OutFile -Value '{"ok":true}' -Encoding UTF8 -NoNewline
        }
        $httpTmp = New-AgentTempFile
        try {
            Invoke-AgentHttpRequest -Uri 'https://example.invalid/v1/chat/completions' -ApiKey 'k' -Body '{}' -OutFile $httpTmp.FullName
            Assert-True ($script:defaultHttpCaptured -eq 315) "Invoke-AgentHttpRequest default TimeoutSec did not use RequestTimeoutSec=315 (got $($script:defaultHttpCaptured))."
        }
        finally {
            Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
            Remove-Variable -Name defaultHttpCaptured -Scope Script -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $httpTmp.FullName -Force -ErrorAction SilentlyContinue
        }

        $script:spinClockCalls = 0
        $fakeSpinProc = [pscustomobject]@{ HasExited = $false; Id = 999998 }
        $savedHideSpinner = $script:HideSpinner
        $script:HideSpinner = $true
        function Get-Date {
            $script:spinClockCalls++
            if ($script:spinClockCalls -eq 1) { return [datetime]'2026-01-01T00:00:00Z' }
            if ($script:spinClockCalls -eq 2) { return [datetime]'2026-01-01T00:03:20Z' }
            return [datetime]'2026-01-01T00:05:20Z'
        }
        function Start-Sleep { param($Milliseconds, $Seconds) }
        function Stop-Process { param($InputObject, $Id, [switch]$Force, $ErrorAction) }
        function Wait-Process { param($InputObject, $Timeout, $ErrorAction) }
        try {
            $spinErr = ''
            try {
                Wait-AgentProcessWithSpinner -Process $fakeSpinProc
            }
            catch {
                $spinErr = [string]$_.Exception.Message
            }
            Assert-True ($script:spinClockCalls -eq 3 -and $spinErr -eq 'Request timed out after 315s.') "Wait-AgentProcessWithSpinner did not wait until 315+5s (calls=$($script:spinClockCalls), err='$spinErr')."
        }
        finally {
            $script:HideSpinner = $savedHideSpinner
            Remove-Item Function:\Get-Date -ErrorAction SilentlyContinue
            Remove-Item Function:\Start-Sleep -ErrorAction SilentlyContinue
            Remove-Item Function:\Stop-Process -ErrorAction SilentlyContinue
            Remove-Item Function:\Wait-Process -ErrorAction SilentlyContinue
            Remove-Variable -Name spinClockCalls -Scope Script -ErrorAction SilentlyContinue
        }

        # Invoke-AgentTurn clamps retry TimeoutSec to remaining MaxStepRetryBudgetSec and stops retrying when remaining <= delay + MinRequestTimeoutSec.
        $savedTurnMode = $script:OutputMode
        $script:OutputMode = 'json'
        $script:retryClampTimeouts = @()
        try {
            & {
                function Invoke-AgentHttpRequest {
                    param([string]$Uri, [string]$ApiKey, [string]$Body, [string]$OutFile, [int]$TimeoutSec, [string]$StatusLabel, [switch]$ForceBackgroundWorker)
                    $script:retryClampTimeouts += $TimeoutSec
                    if ($script:retryClampTimeouts.Count -eq 1) {
                        throw 'HTTP 503 Service Unavailable'
                    }
                    $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'recovered' } }) } | ConvertTo-Json -Depth 8 -Compress
                    Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
                }
                function Start-Sleep { param($Seconds, $Milliseconds) }

                $script:RequestTimeoutSec = 40
                $script:MaxStepRetryBudgetSec = 30
                $clampState = @{
                    session_id = 'clamp-test'
                    workspace = $workspacePath
                    model = 'test-model'
                    messages = @(
                        @{ role = 'system'; content = 'sys' },
                        @{ role = 'user'; content = 'hello' }
                    )
                }
                Invoke-AgentTurn -State $clampState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'k' -Root $workspacePath -Steps 3
                Assert-True ($clampState.messages[-1].content -eq 'recovered' -and $script:retryClampTimeouts.Count -eq 2) 'Expected 1 transient retry within budget.'
                Assert-True ($script:retryClampTimeouts[0] -eq 40 -and $script:retryClampTimeouts[1] -le 28 -and $script:retryClampTimeouts[1] -ge 10) "Expected retry TimeoutSec clamped to <=28, got: $($script:retryClampTimeouts -join ',')"

                $script:retryClampTimeouts = @()
                $script:RequestTimeoutSec = 20
                $script:MaxStepRetryBudgetSec = 12
                $cutoffState = @{
                    session_id = 'cutoff-test'
                    workspace = $workspacePath
                    model = 'test-model'
                    messages = @(
                        @{ role = 'system'; content = 'sys' },
                        @{ role = 'user'; content = 'hello' }
                    )
                }
                $cutoffThrew = $false
                try {
                    Invoke-AgentTurn -State $cutoffState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'k' -Root $workspacePath -Steps 3
                }
                catch {
                    if ($_.Exception.Message -like '*503*') { $cutoffThrew = $true }
                }
                Assert-True ($cutoffThrew -and $script:retryClampTimeouts.Count -eq 1) "Expected retry cutoff when remaining budget <= delay + MinRequestTimeoutSec, got attempts=$($script:retryClampTimeouts.Count)."
            }
        }
        finally {
            $script:OutputMode = $savedTurnMode
            Remove-Variable -Name retryClampTimeouts -Scope Script -ErrorAction SilentlyContinue
        }

        # Format-TuiStatusCard includes active RequestTimeoutSec.
        $null = Set-AgentRequestTimeout -TimeoutSpec '540'
        $statusTimeoutState = @{
            session_id = 'status-timeout'
            workspace = $workspacePath
            model = 'test-model'
            messages = @(@{ role = 'system'; content = 'sys' })
        }
        $statusTimeoutPlain = ((Format-TuiStatusCard -State $statusTimeoutState -Model 'test-model' -MaxSteps 50 -SessionFile 'test.jsonl' -UndoCount 0) | ForEach-Object { Strip-AnsiCodes -Text $_ }) -join "`n"
        Assert-True ($statusTimeoutPlain.Contains('540s')) "Format-TuiStatusCard did not include 540s timeout: $statusTimeoutPlain"
    }
    finally {
        $script:RequestTimeoutSec = $savedCliTimeout
        $script:MaxStepRetryBudgetSec = $savedCliRetryBudget
        if ($null -eq $savedEnvTimeout) { Remove-Item Env:SHELLOSSUS_REQUEST_TIMEOUT_SEC -ErrorAction SilentlyContinue }
        else { $env:SHELLOSSUS_REQUEST_TIMEOUT_SEC = $savedEnvTimeout }
        if ($null -eq $savedEnvKeyForTimeout) { Remove-Item Env:SHELLOSSUS_API_KEY -ErrorAction SilentlyContinue }
        else { $env:SHELLOSSUS_API_KEY = $savedEnvKeyForTimeout }
    }

    # Task 7: Optional network-level SSE transport (-Stream / SHELLOSSUS_STREAM), strict ConvertFrom-AgentSseResponse assembly,
    # safety rejection before tool execution, plain JSON fallback, and O(N) high-chunk assembly.
    $savedCliStream = $script:StreamRequests
    $savedEnvStream = $env:SHELLOSSUS_STREAM
    $savedEnvKeyForStream = $env:SHELLOSSUS_API_KEY
    $savedPermForStream = $script:AgentPermission
    $savedModeForStream = $script:OutputMode
    try {
        Remove-Item Env:SHELLOSSUS_STREAM -ErrorAction SilentlyContinue
        $env:SHELLOSSUS_API_KEY = 'stream-test-key'

        # 7a. Precedence: CLI -Stream / -Stream:$false > $env:SHELLOSSUS_STREAM > $config.SHELLOSSUS_STREAM > $false,
        # stream_options.include_usage sent only when streaming, and Accept header set when streaming.
        $streamEmptyCfg = Join-Path $testRoot 'stream-prec-empty.env'
        Save-AgentConfig -Path $streamEmptyCfg -Config @{
            SHELLOSSUS_BASE_URL = 'https://example.invalid/v1'
            SHELLOSSUS_MODEL = 'test-model'
        }
        $streamTrueCfg = Join-Path $testRoot 'stream-prec-true.env'
        Save-AgentConfig -Path $streamTrueCfg -Config @{
            SHELLOSSUS_BASE_URL = 'https://example.invalid/v1'
            SHELLOSSUS_MODEL = 'test-model'
            SHELLOSSUS_STREAM = 'true'
        }

        $global:capturedStreamFlags = @()
        $global:capturedAcceptHeaders = @()
        $global:capturedStreamOptions = @()
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $parsedReq = $Body | ConvertFrom-Json
            $global:capturedStreamFlags += [bool]$parsedReq.stream
            $hasIncUsage = ($null -ne $parsedReq.stream_options -and $parsedReq.stream_options.include_usage -eq $true)
            $global:capturedStreamOptions += $hasIncUsage
            $global:capturedAcceptHeaders += ([string]$Headers['Accept'])
            $resp = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'ok' } }) } | ConvertTo-Json -Depth 8 -Compress
            Set-Content -LiteralPath $OutFile -Value $resp -Encoding UTF8 -NoNewline
        }
        try {
            $null = & "$PSScriptRoot\..\shellossus.ps1" -Workspace $workspacePath -ConfigPath $streamEmptyCfg -Prompt 'ping' -Mode json -NoSession
            $null = & "$PSScriptRoot\..\shellossus.ps1" -Workspace $workspacePath -ConfigPath $streamTrueCfg -Prompt 'ping' -Mode json -NoSession
            $env:SHELLOSSUS_STREAM = 'false'
            $null = & "$PSScriptRoot\..\shellossus.ps1" -Workspace $workspacePath -ConfigPath $streamTrueCfg -Prompt 'ping' -Mode json -NoSession
            $null = & "$PSScriptRoot\..\shellossus.ps1" -Workspace $workspacePath -ConfigPath $streamTrueCfg -Stream -Prompt 'ping' -Mode json -NoSession
            $env:SHELLOSSUS_STREAM = 'true'
            $null = & "$PSScriptRoot\..\shellossus.ps1" -Workspace $workspacePath -ConfigPath $streamTrueCfg -Stream:$false -Prompt 'ping' -Mode json -NoSession
            Remove-Item Env:SHELLOSSUS_STREAM -ErrorAction SilentlyContinue
            Assert-True (($global:capturedStreamFlags -join ',') -eq 'False,True,False,True,False') "Unexpected Stream precedence order: $($global:capturedStreamFlags -join ',')"
            Assert-True (($global:capturedStreamOptions -join ',') -eq 'False,True,False,True,False') "Unexpected stream_options.include_usage flags: $($global:capturedStreamOptions -join ',')"
            Assert-True ($global:capturedAcceptHeaders[0] -eq '' -and $global:capturedAcceptHeaders[1] -eq 'text/event-stream, application/json' -and $global:capturedAcceptHeaders[2] -eq '' -and $global:capturedAcceptHeaders[3] -eq 'text/event-stream, application/json' -and $global:capturedAcceptHeaders[4] -eq '') "Unexpected Accept headers for stream toggle: $($global:capturedAcceptHeaders -join '|')"
        }
        finally {
            Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
            Remove-Variable -Name capturedStreamFlags, capturedAcceptHeaders, capturedStreamOptions -Scope Global -ErrorAction SilentlyContinue
            Remove-Item Env:SHELLOSSUS_STREAM -ErrorAction SilentlyContinue
        }

        # 7b. -Setup preserves SHELLOSSUS_STREAM ('true' and 'false') when -Stream is unbound, and overrides when -Stream or -Stream:$false is bound.
        $setupStreamCfg = Join-Path $testRoot 'setup-stream.env'
        Save-AgentConfig -Path $setupStreamCfg -Config @{
            SHELLOSSUS_BASE_URL = 'https://old.invalid/v1'
            SHELLOSSUS_MODEL = 'old-model'
            SHELLOSSUS_API_KEY = 'old-key'
            SHELLOSSUS_STREAM = 'true'
        }
        function global:Read-Host {
            param($Prompt, [switch]$AsSecureString)
            if ($AsSecureString) { return }
            return ''
        }
        function Write-Host {
            param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
        }
        try {
            & "$PSScriptRoot\..\shellossus.ps1" -Setup -ConfigPath $setupStreamCfg -BaseUrl 'https://new.invalid/v1' -Model 'new-model'
            Assert-True ((Read-AgentConfig -Path $setupStreamCfg).SHELLOSSUS_STREAM -eq 'true') '-Setup without -Stream did not preserve SHELLOSSUS_STREAM=true.'

            & "$PSScriptRoot\..\shellossus.ps1" -Setup -ConfigPath $setupStreamCfg -BaseUrl 'https://new.invalid/v1' -Model 'new-model' -Stream:$false
            Assert-True ((Read-AgentConfig -Path $setupStreamCfg).SHELLOSSUS_STREAM -eq 'false') '-Setup with -Stream:$false did not persist false.'

            & "$PSScriptRoot\..\shellossus.ps1" -Setup -ConfigPath $setupStreamCfg -BaseUrl 'https://new.invalid/v1' -Model 'new-model'
            Assert-True ((Read-AgentConfig -Path $setupStreamCfg).SHELLOSSUS_STREAM -eq 'false') '-Setup without -Stream did not preserve SHELLOSSUS_STREAM=false.'

            & "$PSScriptRoot\..\shellossus.ps1" -Setup -ConfigPath $setupStreamCfg -BaseUrl 'https://new.invalid/v1' -Model 'new-model' -Stream
            Assert-True ((Read-AgentConfig -Path $setupStreamCfg).SHELLOSSUS_STREAM -eq 'true') '-Setup with -Stream did not persist true.'
        }
        finally {
            Remove-Item Function:\global:Read-Host -ErrorAction SilentlyContinue
            Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        }

        # 7c. Invalid SHELLOSSUS_STREAM at launch in -Mode json emits turn_end error and throws.
        foreach ($badStreamEnv in @('yes', 'on', '2', 'invalid')) {
            $env:SHELLOSSUS_STREAM = $badStreamEnv
            $script:badStreamJsonLines = @()
            $badStreamLaunchThrew = $false
            try {
                & "$PSScriptRoot\..\shellossus.ps1" -Workspace $workspacePath -ConfigPath $streamEmptyCfg -Prompt 'ping' -Mode json -NoSession 6>&1 | ForEach-Object { $script:badStreamJsonLines += [string]$_ }
            }
            catch {
                if ($_.Exception.Message -eq 'Stream setting must be true, false, 1, or 0.') { $badStreamLaunchThrew = $true }
            }
            finally {
                Remove-Item Env:SHELLOSSUS_STREAM -ErrorAction SilentlyContinue
            }
            $sawStreamTurnEndErr = $false
            foreach ($jl in $script:badStreamJsonLines) {
                if (-not ([string]$jl).Trim()) { continue }
                $jev = ([string]$jl) | ConvertFrom-Json -ErrorAction Stop
                if ($jev.type -eq 'turn_end' -and $jev.status -eq 'error' -and $jev.error -eq 'Stream setting must be true, false, 1, or 0.') {
                    $sawStreamTurnEndErr = $true
                }
            }
            Remove-Variable -Name badStreamJsonLines -Scope Script -ErrorAction SilentlyContinue
            Assert-True ($badStreamLaunchThrew -and $sawStreamTurnEndErr) "Expected JSON turn_end error and exception for SHELLOSSUS_STREAM='$badStreamEnv'."
        }

        # 7d. Multi-chunk SSE assembly in Invoke-AgentTurn: CRLF + LF, : keepalive comments, multi-line data:,
        # reasoning_content, content, multiple indexed tool_calls (index=0 and index=1) with chunked name/arguments and provider extensions,
        # usage token accounting, plain JSON fallback (with UTF-8 BOM), and auto-detected SSE when StreamRequests=false.
        $sseTargetA = Join-Path $workspacePath 'sse-read-a.txt'
        $sseTargetB = Join-Path $workspacePath 'sse-read-b.txt'
        Set-Content -LiteralPath $sseTargetA -Value 'alpha-sse-data' -Encoding UTF8 -NoNewline
        Set-Content -LiteralPath $sseTargetB -Value 'beta-sse-data' -Encoding UTF8 -NoNewline

        $script:OutputMode = 'json'
        $script:AgentPermission = 'AutoEdit'
        $script:StreamRequests = $true
        $script:sseTurnStep = 0
        $script:sseCapturedToolCallsReplay = $null
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $script:sseTurnStep++
            $reqObj = $Body | ConvertFrom-Json
            Assert-True ([bool]$reqObj.stream -and $reqObj.stream_options.include_usage -eq $true -and $Headers['Accept'] -eq 'text/event-stream, application/json') 'SSE turn request missing stream=true, stream_options.include_usage, or Accept header.'
            if ($script:sseTurnStep -eq 1) {
                $sseStep1 = @(
                    ': keepalive comment 1',
                    'id: 1',
                    'retry: 1000',
                    'data: {"choices":[{"index":0,"delta":{"role":"assistant","reasoning_content":"Think "}}]}',
                    '',
                    ': keepalive comment 2',
                    'data: {"choices":[{"index":0,"delta":{"reasoning_content":"carefully.","content":"Checking "}}]}',
                    '',
                    'data: {"choices":[{"index":0,"delta":{"content":"both files.","tool_calls":[{"index":0,"id":"call_sse_0","type":"function","extra_content":{"google":{"thought_signature":"sig-0"}},"function":{"name":"read_","arguments":"{\"pa"}}]}}]}',
                    '',
                    'data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"id":"call_sse_1","type":"function","function":{"name":"read_file","arguments":"{\"path\":\"sse-"}}]}}]}',
                    '',
                    'data: {',
                    'data:  "choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_sse_0","extra_content":{},"function":{"name":"file","arguments":"th\":\"sse-read-a.txt\"}"}},{"index":1,"function":{"arguments":"read-b.txt\"}"}}]}}]',
                    'data: }',
                    '',
                    'data: {"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":40,"completion_tokens":15,"total_tokens":55}}',
                    '',
                    'data: [DONE]',
                    ''
                ) -join "`r`n"
                Set-Content -LiteralPath $OutFile -Value $sseStep1 -Encoding UTF8 -NoNewline
                return
            }
            foreach ($m in @($reqObj.messages)) {
                if ($m.role -eq 'assistant' -and $m.tool_calls) {
                    $script:sseCapturedToolCallsReplay = $m.tool_calls
                }
            }
            $sseStep2 = @(
                ': final answer stream',
                'data: {"choices":[{"index":0,"delta":{"role":"assistant","content":"Read: "}}]}',
                '',
                'data: {"choices":[{"index":0,"delta":{"content":"alpha + beta"}}]}',
                '',
                'data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":60,"completion_tokens":10,"total_tokens":70}}',
                '',
                'data: [DONE]'
            ) -join "`n"
            Set-Content -LiteralPath $OutFile -Value $sseStep2 -Encoding UTF8 -NoNewline
        }
        try {
            $sseState = @{
                session_id = 'sse-turn-test'
                workspace = $workspacePath
                model = 'test-model'
                usage_input_tokens = 0
                usage_output_tokens = 0
                messages = @(
                    @{ role = 'system'; content = 'sys' },
                    @{ role = 'user'; content = 'Read both files over SSE.' }
                )
            }
            Invoke-AgentTurn -State $sseState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'k' -Root $workspacePath -Steps 4
            Assert-True ($sseState.messages[-1].role -eq 'assistant' -and $sseState.messages[-1].content -ceq 'Read: alpha + beta') "Unexpected final SSE assistant message: $($sseState.messages[-1].content)"
            $sseAsst1 = @($sseState.messages | Where-Object { $_.role -eq 'assistant' })[0]
            Assert-True ($sseAsst1.reasoning_content -ceq 'Think carefully.' -and $sseAsst1.content -ceq 'Checking both files.') 'SSE assistant reasoning_content or content was not assembled accurately.'
            Assert-True (@($sseAsst1.tool_calls).Count -eq 2 -and $sseAsst1.tool_calls[0].id -ceq 'call_sse_0' -and $sseAsst1.tool_calls[1].id -ceq 'call_sse_1') 'SSE indexed tool_calls were not assembled in index order.'
            Assert-True ($sseAsst1.tool_calls[0].extra_content.google.thought_signature -ceq 'sig-0' -and $script:sseCapturedToolCallsReplay[0].extra_content.google.thought_signature -ceq 'sig-0') 'SSE tool_call provider extension (extra_content) was not preserved and replayed.'
            $sseToolMsgs = @($sseState.messages | Where-Object { $_.role -eq 'tool' })
            Assert-True ($sseToolMsgs.Count -eq 2 -and ([string]$sseToolMsgs[0].content).Contains('alpha-sse-data') -and ([string]$sseToolMsgs[1].content).Contains('beta-sse-data')) 'SSE assembled tool calls did not execute against both target files.'
            Assert-True ($sseState.usage_input_tokens -eq 100 -and $sseState.usage_output_tokens -eq 25) "SSE usage tokens were not accumulated accurately: in=$($sseState.usage_input_tokens), out=$($sseState.usage_output_tokens)"
        }
        finally {
            Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
            Remove-Variable -Name sseTurnStep, sseCapturedToolCallsReplay -Scope Script -ErrorAction SilentlyContinue
        }

        # 7d2. Automatic fallback when a strict gateway rejects stream_options with HTTP 400 (retries immediately without duplicate turn_start and remembers for the session).
        $savedIncUsageFlag = $script:StreamIncludeUsageSupported
        $script:fbStreamPayloads = @()
        $script:fbJsonLines = @()
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $pObj = $Body | ConvertFrom-Json
            $script:fbStreamPayloads += $pObj
            if ($null -ne $pObj.stream_options) {
                throw "Response status code does not indicate success: 400 (Bad Request). (Unknown parameter: 'stream_options')"
            }
            $sseOk = @(
                'data: {"choices":[{"index":0,"delta":{"content":"Strict gateway ok"},"finish_reason":"stop"}]}',
                '',
                'data: [DONE]'
            ) -join "`n"
            Set-Content -LiteralPath $OutFile -Value $sseOk -Encoding UTF8 -NoNewline
        }
        try {
            $script:StreamIncludeUsageSupported = $true
            $script:OutputMode = 'json'
            $script:StreamRequests = $true
            $fbTurnState = @{
                session_id = 'sse-stream-opts-fb'
                workspace = $workspacePath
                model = 'test-model'
                messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'turn 1' })
            }
            & {
                function Write-Host {
                    param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $Separator, $ForegroundColor, $BackgroundColor)
                    $script:fbJsonLines += (($Object | ForEach-Object { [string]$_ }) -join ' ')
                }
                Invoke-AgentTurn -State $fbTurnState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'k' -Root $workspacePath -Steps 2
                $fbTurnState.messages += @{ role = 'user'; content = 'turn 2' }
                Invoke-AgentTurn -State $fbTurnState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'k' -Root $workspacePath -Steps 2
            }
            $turnStartCount = @($script:fbJsonLines | Where-Object { $_ -like '*"turn_start"*' }).Count
            Assert-True ($script:fbStreamPayloads.Count -eq 3 -and ($null -ne $script:fbStreamPayloads[0].stream_options) -and ($null -eq $script:fbStreamPayloads[1].stream_options) -and ($null -eq $script:fbStreamPayloads[2].stream_options) -and (-not $script:StreamIncludeUsageSupported)) "SSE stream_options 400 fallback did not retry cleanly or remember disablement (payloads=$($script:fbStreamPayloads.Count))."
            Assert-True ($turnStartCount -eq 2 -and $fbTurnState.messages[-1].content -ceq 'Strict gateway ok') "SSE stream_options fallback emitted duplicate turn_start ($turnStartCount) or wrong reply."
        }
        finally {
            $script:StreamIncludeUsageSupported = $savedIncUsageFlag
            Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
            Remove-Variable -Name fbStreamPayloads, fbJsonLines -Scope Script -ErrorAction SilentlyContinue
        }

        # 7e. O(N) high-chunk SSE stream assembly (600 content chunks) and plain-JSON + BOM fallback + auto-detected SSE.
        $manyLines = @(foreach ($ci in 1..600) {
            'data: {"choices":[{"index":0,"delta":{"content":"x"}}]}'
            ''
        }) + @(
            'data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":12,"completion_tokens":600}}',
            '',
            'data: [DONE]'
        )
        $manyRes = ConvertFrom-AgentSseResponse -RawText ($manyLines -join "`n")
        Assert-True ($manyRes.choices[0].finish_reason -ceq 'stop' -and $manyRes.choices[0].message.content -ceq ('x' * 600) -and [int]$manyRes.usage.completion_tokens -eq 600) 'High-chunk SSE assembly corrupted content or usage.'

        $bomJsonTmp = New-AgentTempFile
        $autoSseTmp = New-AgentTempFile
        try {
            $script:StreamRequests = $true
            $bomPrefix = [string][char]0xFEFF
            Set-AgentUtf8Content -LiteralPath $bomJsonTmp.FullName -Value ($bomPrefix + '  {"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"plain-json-fallback"}}]}')
            $parsedFallback = Read-AgentApiResponse -Path $bomJsonTmp.FullName
            Assert-True ($parsedFallback.choices[0].message.content -ceq 'plain-json-fallback') 'Read-AgentApiResponse failed plain JSON fallback with UTF-8 BOM when StreamRequests=true.'

            $script:StreamRequests = $false
            Set-AgentUtf8Content -LiteralPath $autoSseTmp.FullName -Value ($bomPrefix + ": comment`ndata: {`"choices`":[{`"index`":0,`"delta`":{`"content`":`"auto-sse`"},`"finish_reason`":`"stop`"}]}`n`ndata: [DONE]`n")
            $parsedAutoSse = Read-AgentApiResponse -Path $autoSseTmp.FullName
            Assert-True ($parsedAutoSse.choices[0].message.content -ceq 'auto-sse' -and $parsedAutoSse.choices[0].finish_reason -ceq 'stop') 'Read-AgentApiResponse failed auto-detected SSE when StreamRequests=false.'
        }
        finally {
            Remove-Item -LiteralPath $bomJsonTmp.FullName, $autoSseTmp.FullName -Force -ErrorAction SilentlyContinue
        }

        # 7f. CRITICAL SAFETY INVARIANT: Incomplete, truncated, malformed, error, length, or content_filter SSE streams
        # MUST throw BEFORE returning or executing ANY tool calls, leaving zero side effects on disk or in $State!
        $neverWriteRel = 'sse-must-never-exist.txt'
        $neverWriteFull = Join-Path $workspacePath $neverWriteRel
        Remove-Item -LiteralPath $neverWriteFull -Force -ErrorAction SilentlyContinue

        $safetyStreams = @(
            @{
                Name = 'invalid_second_call_arguments'
                Like = '*Call 2*path*must be a string*'
                Body = (@(
                    'data: {"choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"write","type":"function","function":{"name":"write_file","arguments":"{\"path\":\"sse-must-never-exist.txt\",\"content\":\"first\"}"}},{"index":1,"id":"read","type":"function","function":{"name":"read_file","arguments":"{\"path\":false}"}}]},"finish_reason":"tool_calls"}]}',
                    '',
                    'data: [DONE]'
                ) -join "`n")
            },
            @{
                Name = 'second_call_out_of_range'
                Like = '*Call 2*max_lines*'
                Body = (@(
                    'data: {"choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"write","type":"function","function":{"name":"write_file","arguments":"{\"path\":\"sse-must-never-exist.txt\",\"content\":\"first\"}"}},{"index":1,"id":"read","type":"function","function":{"name":"read_file","arguments":"{\"path\":\"a\",\"max_lines\":301}"}}]},"finish_reason":"tool_calls"}]}',
                    '',
                    'data: [DONE]'
                ) -join "`n")
            },
            @{
                Name = 'missing_done'
                Like = '*Incomplete SSE stream*'
                Body = (@(
                    'data: {"choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"c_bad_1","type":"function","function":{"name":"write_file","arguments":"{\"path\":\"sse-must-never-exist.txt\",\"content\":\"pwned\"}"}}]},"finish_reason":"tool_calls"}]}',
                    ''
                ) -join "`n")
            },
            @{
                Name = 'missing_finish_reason'
                Like = '*Incomplete SSE stream*'
                Body = (@(
                    'data: {"choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"c_bad_2","type":"function","function":{"name":"write_file","arguments":"{\"path\":\"sse-must-never-exist.txt\",\"content\":\"pwned\"}"}}]}}]}',
                    '',
                    'data: [DONE]'
                ) -join "`n")
            },
            @{
                Name = 'finish_length'
                Like = '*length*'
                Body = (@(
                    'data: {"choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"c_bad_3","type":"function","function":{"name":"write_file","arguments":"{\"path\":\"sse-must-never-exist.txt\",\"content\":\"pwned\"}"}}]},"finish_reason":"length"}]}',
                    '',
                    'data: [DONE]'
                ) -join "`n")
            },
            @{
                Name = 'finish_content_filter'
                Like = '*content_filter*'
                Body = (@(
                    'data: {"choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"c_bad_4","type":"function","function":{"name":"write_file","arguments":"{\"path\":\"sse-must-never-exist.txt\",\"content\":\"pwned\"}"}}]},"finish_reason":"content_filter"}]}',
                    '',
                    'data: [DONE]'
                ) -join "`n")
            },
            @{
                Name = 'corrupted_json_delta'
                Like = '*Invalid JSON*SSE*'
                Body = (@(
                    'data: {"choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"c_bad_5","type":"function","function":{"name":"write_file","arguments":"{\"path\":\"sse-must-never-exist.txt\",\"content\":\"pwned\"}"}}]}}]}',
                    '',
                    'data: {"choices":[{"broken_json',
                    '',
                    'data: {"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}',
                    '',
                    'data: [DONE]'
                ) -join "`n")
            },
            @{
                Name = 'event_error'
                Like = '*Upstream gateway stream aborted*'
                Body = (@(
                    'data: {"choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"c_bad_6","type":"function","function":{"name":"write_file","arguments":"{\"path\":\"sse-must-never-exist.txt\",\"content\":\"pwned\"}"}}]}}]}',
                    '',
                    'event: error',
                    'data: {"error":{"message":"Upstream gateway stream aborted"}}',
                    '',
                    'data: [DONE]'
                ) -join "`n")
            },
            @{
                Name = 'chunk_error_object'
                Like = '*Provider overloaded mid-stream*'
                Body = (@(
                    'data: {"choices":[{"index":0,"delta":{"content":"partial"}}]}',
                    '',
                    'data: {"error":{"message":"Provider overloaded mid-stream"}}',
                    '',
                    'data: [DONE]'
                ) -join "`n")
            },
            @{
                Name = 'raw_html_gateway_fault'
                Like = '*SSE*'
                Body = "<html><body>502 Bad Gateway</body></html>"
            },
            @{
                Name = 'huge_tool_call_index'
                Like = '*Invalid tool_call index*'
                Body = (@(
                    'data: {"choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"index":9999999999999,"id":"c_bad_idx","type":"function","function":{"name":"write_file","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}',
                    '',
                    'data: [DONE]'
                ) -join "`n")
            }
        )

        $script:StreamRequests = $true
        $script:AgentPermission = 'AutoEdit'
        $script:OutputMode = 'json'
        foreach ($sc in $safetyStreams) {
            $script:currentBadSseBody = $sc.Body
            $script:toolDispatchCountOnBadSse = 0
            $origDispatch = ${function:Invoke-AgentTool}
            function Invoke-AgentTool {
                $script:toolDispatchCountOnBadSse++
                & $origDispatch @args
            }
            function Invoke-WebRequest {
                param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
                Set-Content -LiteralPath $OutFile -Value $script:currentBadSseBody -Encoding UTF8 -NoNewline
            }
            try {
                $badTurnState = @{
                    session_id = "bad-sse-$($sc.Name)"
                    workspace = $workspacePath
                    model = 'test-model'
                    messages = @(
                        @{ role = 'system'; content = 'sys' },
                        @{ role = 'user'; content = 'Attempt unsafe stream' }
                    )
                }
                $badThrew = $false
                $badMsg = ''
                try {
                    Invoke-AgentTurn -State $badTurnState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'k' -Root $workspacePath -Steps 3
                }
                catch {
                    $badThrew = $true
                    $badMsg = [string]$_.Exception.Message
                }
                Assert-True ($badThrew -and ($badMsg -like $sc.Like)) "Safety SSE case '$($sc.Name)' did not throw expected error '$($sc.Like)' (got: '$badMsg')."
                Assert-True ($script:toolDispatchCountOnBadSse -eq 0 -and (-not (Test-Path -LiteralPath $neverWriteFull))) "CRITICAL VIOLATION: Tool executed during unsafe SSE case '$($sc.Name)'!"
                Assert-True ($badTurnState.messages.Count -eq 2 -and $badTurnState.messages[-1].role -eq 'user') "Failed SSE case '$($sc.Name)' mutated conversation messages."
            }
            finally {
                Set-Item Function:\Invoke-AgentTool -Value $origDispatch
                Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
                Remove-Variable -Name currentBadSseBody, toolDispatchCountOnBadSse -Scope Script -ErrorAction SilentlyContinue
            }
        }
    }
    finally {
        $script:StreamRequests = $savedCliStream
        $script:AgentPermission = $savedPermForStream
        $script:OutputMode = $savedModeForStream
        if ($null -eq $savedEnvStream) { Remove-Item Env:SHELLOSSUS_STREAM -ErrorAction SilentlyContinue }
        else { $env:SHELLOSSUS_STREAM = $savedEnvStream }
        if ($null -eq $savedEnvKeyForStream) { Remove-Item Env:SHELLOSSUS_API_KEY -ErrorAction SilentlyContinue }
        else { $env:SHELLOSSUS_API_KEY = $savedEnvKeyForStream }
    }

    # Task 11 (Stage C): -AuthHeader, -MaxTokens, -Temperature, and SHELLOSSUS_EXTRA_HEADERS propagate across turns and background workers.
    $savedGwAuth = $script:AuthHeaderName
    $savedGwMax = $script:MaxOutputTokens
    $savedGwTemp = $script:ModelTemperature
    $savedGwExtra = $script:ExtraHttpHeaders
    $savedGwMode = $script:OutputMode
    $script:gwSeenHeaders = $null
    $script:gwSeenPayload = $null
    $script:gwWorkerAuthEnv = ''
    $script:gwWorkerExtraEnv = ''
    try {
        $script:OutputMode = 'json'
        $null = Set-AgentAuthHeader -HeaderSpec 'api-key'
        $null = Set-AgentMaxTokens -MaxTokensSpec '2048'
        $null = Set-AgentTemperature -TemperatureSpec '0.35'
        $null = Set-AgentExtraHeaders -HeadersSpec '{"X-Title":"shellossus","HTTP-Referer":"https://docs.example.com","X-Proxy-Token":"gw-secret-token-77"}'
        & {
            function Invoke-WebRequest {
                param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
                $script:gwSeenHeaders = $Headers
                $script:gwSeenPayload = $Body | ConvertFrom-Json
                $ok = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'gw-ok' } }) } | ConvertTo-Json -Depth 8 -Compress
                Set-Content -LiteralPath $OutFile -Value $ok -Encoding UTF8 -NoNewline
            }
            $gwState = @{
                session_id = 't11-gw-turn'
                workspace = $workspacePath
                model = 'azure-deploy'
                messages = @(
                    @{ role = 'system'; content = 'sys' },
                    @{ role = 'user'; content = 'ping' }
                )
            }
            Invoke-AgentTurn -State $gwState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'azure-deploy' -ApiKey 'az-secret-123' -Root $workspacePath -Steps 2
            Assert-True ($gwState.messages[-1].content -ceq 'gw-ok') 'Gateway turn did not complete.'
            Assert-True ((-not $script:gwSeenHeaders.ContainsKey('Authorization')) -and ($script:gwSeenHeaders['api-key'] -ceq 'az-secret-123') -and ($script:gwSeenHeaders['X-Title'] -ceq 'shellossus') -and ($script:gwSeenHeaders['HTTP-Referer'] -ceq 'https://docs.example.com')) 'Invoke-AgentTurn did not send custom AuthHeader and ExtraHeaders.'
            Assert-True ([int]$script:gwSeenPayload.max_tokens -eq 2048 -and [double]$script:gwSeenPayload.temperature -eq 0.35) "Invoke-AgentTurn did not send max_tokens/temperature: $($script:gwSeenPayload | ConvertTo-Json -Compress)"

            # Unset max_tokens/temperature must be omitted from JSON request body.
            $null = Set-AgentMaxTokens -MaxTokensSpec ''
            $null = Set-AgentTemperature -TemperatureSpec ''
            $gwState2 = @{
                session_id = 't11-gw-default'
                workspace = $workspacePath
                model = 'azure-deploy'
                messages = @(
                    @{ role = 'system'; content = 'sys' },
                    @{ role = 'user'; content = 'ping2' }
                )
            }
            Invoke-AgentTurn -State $gwState2 -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'azure-deploy' -ApiKey 'az-secret-123' -Root $workspacePath -Steps 2
            $pNames2 = @(Get-ObjectPropertyNames -InputObject $script:gwSeenPayload)
            Assert-True (($pNames2 -notcontains 'max_tokens') -and ($pNames2 -notcontains 'temperature')) 'Unset max_tokens/temperature were still emitted in request payload.'
        }

        # Background HTTP worker receives SHELLOSSUS_HTTP_AUTH_HEADER and SHELLOSSUS_HTTP_EXTRA_HEADERS and redacts proxy secret on error.
        & {
            function Start-Process {
                param($FilePath, $ArgumentList, $RedirectStandardOutput, $RedirectStandardError, [switch]$NoNewWindow, [switch]$PassThru, $ErrorAction)
                $script:gwWorkerAuthEnv = [string]$env:SHELLOSSUS_HTTP_AUTH_HEADER
                $script:gwWorkerExtraEnv = [string]$env:SHELLOSSUS_HTTP_EXTRA_HEADERS
                Set-AgentUtf8Content -LiteralPath $env:SHELLOSSUS_HTTP_ERR -Value 'Gateway error echoing gw-secret-token-77 and az-secret-123'
                return @{ HasExited = $true; Id = 0; ExitCode = 1 }
            }
            $gwTmpOut = New-AgentTempFile
            $gwErrMsg = ''
            try {
                Invoke-AgentHttpRequest -Uri 'https://example.invalid/v1/chat/completions' -ApiKey 'az-secret-123' -Body '{}' -OutFile $gwTmpOut.FullName -ForceBackgroundWorker
            }
            catch { $gwErrMsg = [string]$_.Exception.Message }
            finally { Remove-Item -LiteralPath $gwTmpOut.FullName -Force -ErrorAction SilentlyContinue }
            Assert-True ($script:gwWorkerAuthEnv -ceq 'api-key' -and $script:gwWorkerExtraEnv.Contains('X-Title')) "HTTP worker did not receive gateway header env vars: auth='$($script:gwWorkerAuthEnv)' extra='$($script:gwWorkerExtraEnv)'"
            Assert-True (($gwErrMsg -notlike '*gw-secret-token-77*') -and ($gwErrMsg -notlike '*az-secret-123*') -and $gwErrMsg.Contains('[redacted]')) "HTTP worker error leaked API key or proxy secret: $gwErrMsg"
        }

        # Regression (I12): parallel subagent passes explicit clear sentinels when parent cleared MaxTokens/Temperature/ExtraHeaders and redacts stderr secrets.
        & {
            $null = Set-AgentMaxTokens -MaxTokensSpec ''
            $null = Set-AgentTemperature -TemperatureSpec ''
            $null = Set-AgentExtraHeaders -HeadersSpec ''
            $script:gwSubClearMax = ''
            $script:gwSubClearTemp = ''
            $script:gwSubClearExtra = ''
            function Start-Process {
                param($FilePath, $ArgumentList, $WorkingDirectory, $RedirectStandardOutput, $RedirectStandardError, [switch]$NoNewWindow, [switch]$PassThru, $ErrorAction)
                $script:gwSubClearMax = [string]$env:SHELLOSSUS_SUB_MAX_TOKENS
                $script:gwSubClearTemp = [string]$env:SHELLOSSUS_SUB_TEMPERATURE
                $script:gwSubClearExtra = [string]$env:SHELLOSSUS_EXTRA_HEADERS
                Set-AgentUtf8Content -LiteralPath $RedirectStandardError -Value 'Subagent stderr leaked az-secret-123'
                return @{ HasExited = $true; Id = 0; ExitCode = 1 }
            }
            $subClearRes = @(Invoke-ParallelSubagentProcesses -Root $workspacePath -Tasks @(@{ role = 'recon'; prompt = 'check' }) -MaxSteps 2 -ApiKey 'az-secret-123')
            Assert-True ($script:gwSubClearMax -ceq '__CLEAR__' -and $script:gwSubClearTemp -ceq '__CLEAR__' -and $script:gwSubClearExtra -ceq '{}') "Parallel subagent did not propagate cleared gateway/gen overrides: max='$($script:gwSubClearMax)' temp='$($script:gwSubClearTemp)' extra='$($script:gwSubClearExtra)'"
            Assert-True ($subClearRes.Count -eq 1 -and ([string]$subClearRes[0].output -notlike '*az-secret-123*') -and ([string]$subClearRes[0].output).Contains('[redacted]')) "Parallel subagent stderr leaked API key: $($subClearRes[0].output)"
        }
    }
    finally {
        $script:AuthHeaderName = $savedGwAuth
        $script:MaxOutputTokens = $savedGwMax
        $script:ModelTemperature = $savedGwTemp
        $script:ExtraHttpHeaders = $savedGwExtra
        $script:OutputMode = $savedGwMode
        Remove-Variable -Name gwSeenHeaders, gwSeenPayload, gwWorkerAuthEnv, gwWorkerExtraEnv, gwSubClearMax, gwSubClearTemp, gwSubClearExtra -Scope Script -ErrorAction SilentlyContinue
    }

    # Task 9 (Stage C): live incremental TUI streaming in -Stream mode with fail-closed rollback and untouched -Mode json.
    & {
        $savedLsStream = $script:StreamRequests
        $savedLsMode = $script:OutputMode
        $savedLsHideSpin = $script:HideSpinner
        $savedLsShowReas = $script:ShowReasoning
        $script:lsCaptured = @()
        try {
            $script:StreamRequests = $true
            $script:OutputMode = 'text'
            $script:HideSpinner = $false
            $script:ShowReasoning = 'full'

            & {
                function Write-Host {
                    param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $Separator, $ForegroundColor, $BackgroundColor)
                    $script:lsCaptured += (($Object | ForEach-Object { [string]$_ }) -join ' ')
                }

                # 1. Incremental SSE file stepping: reasoning (full) -> content -> reasoning -> content, ANSI sanitization, partial line wait, close.
                $lsFile = New-AgentTempFile
                try {
                    $lsState = New-AgentLiveStreamState
                    $chunk1 = "data: {""choices"":[{""index"":0,""delta"":{""reasoning_content"":""Think step 1""}}]}`n`n"
                    Set-Content -LiteralPath $lsFile.FullName -Value $chunk1 -Encoding UTF8 -NoNewline
                    $emitted1 = Step-AgentLiveStreamFile -Path $lsFile.FullName -State $lsState -ShowReasoning 'full'
                    Assert-True ($emitted1 -and $lsState.streamed_reasoning -and (-not $lsState.streamed_content) -and $lsState.active_section -eq 'reasoning') 'Step 1 did not stream reasoning delta incrementally.'

                    # Compact reasoning mode defers reasoning to Write-AgentReasoning instead of live-streaming it.
                    $compactState = New-AgentLiveStreamState
                    $compactEmitted = Step-AgentLiveStreamFile -Path $lsFile.FullName -State $compactState -ShowReasoning 'compact'
                    Assert-True ((-not $compactEmitted) -and (-not $compactState.streamed_reasoning)) 'Compact reasoning mode should not live-stream reasoning.'

                    # Append content delta 1 (with JSON-escaped ESC sequence) + incomplete trailing line (no newline yet).
                    $escChar = [string][char]27
                    $chunk2 = $chunk1 + "data: {""choices"":[{""index"":0,""delta"":{""content"":""Hello \u001b[31mworld""}}]}`n`ndata: {""choices"":[{""delta"":{""con"
                    Set-Content -LiteralPath $lsFile.FullName -Value $chunk2 -Encoding UTF8 -NoNewline
                    $emitted2 = Step-AgentLiveStreamFile -Path $lsFile.FullName -State $lsState -ShowReasoning 'full'
                    Assert-True ($emitted2 -and $lsState.streamed_content -and $lsState.active_section -eq 'content') 'Step 2 did not switch from reasoning to content cleanly.'

                    # Switch content -> reasoning -> content + [DONE].
                    $chunk3 = $chunk2 + "tent"":""\nline2""}}]}`n`ndata: {""choices"":[{""index"":0,""delta"":{""reasoning_content"":""Think step 2""}}]}`n`ndata: {""choices"":[{""index"":0,""delta"":{""content"":""Final""},""finish_reason"":""stop""}]}`n`ndata: [DONE]`n`n"
                    Set-Content -LiteralPath $lsFile.FullName -Value $chunk3 -Encoding UTF8 -NoNewline
                    $emitted3 = Step-AgentLiveStreamFile -Path $lsFile.FullName -State $lsState -ShowReasoning 'full' -Final
                    Close-AgentLiveStream -State $lsState
                    $joinedOut = $script:lsCaptured -join ''
                    $plainOut = Strip-AnsiCodes -Text $joinedOut
                    Assert-True ($emitted3 -and $lsState.active_section -eq 'none' -and $plainOut.Contains('[reasoning]') -and $plainOut.Contains('Think step 1') -and $plainOut.Contains('Think step 2') -and $plainOut.Contains('Shellossus') -and $plainOut.Contains('Hello ?[31mworld') -and $plainOut.Contains('line2') -and $plainOut.Contains('Final')) "Live stream TUI output missing expected incremental chunks: $plainOut"
                    Assert-True (-not $joinedOut.Contains("$escChar[31mworld")) 'Live stream did not sanitize injected ANSI escape sequence.'
                }
                finally {
                    Remove-Item -LiteralPath $lsFile.FullName -Force -ErrorAction SilentlyContinue
                }

                # 2. Regression (I10): when worker exits without any mid-flight streamed output (e.g. PS 5.1 exclusive lock), skip -Final so Write-AgentReply renders rich Markdown.
                $script:lsCaptured = @()
                $lsLockedFile = New-AgentTempFile
                try {
                    Set-Content -LiteralPath $lsLockedFile.FullName -Value ("data: {""choices"":[{""index"":0,""delta"":{""content"":""LockedStreamReply""},""finish_reason"":""stop""}]}`n`ndata: [DONE]`n`n") -Encoding UTF8 -NoNewline
                    $exitedProc = [pscustomobject]@{ HasExited = $true; Id = 0; ExitCode = 0 }
                    $script:LastHttpStreamedContent = $false
                    Wait-AgentProcessWithSpinner -Process $exitedProc -StatusLabel 'Waiting' -TimeoutSec 5 -PollMs 10 -ResponsePath $lsLockedFile.FullName -LiveStream
                    Assert-True (-not $script:LastHttpStreamedContent) 'Post-exit -Final should be skipped when no mid-flight output was streamed.'
                }
                finally {
                    Remove-Item -LiteralPath $lsLockedFile.FullName -Force -ErrorAction SilentlyContinue
                }

                # 3. Regression (C4 + C6): real Invoke-AgentTurn with incomplete live-streamed SSE fails closed with rollback notice, leaves State.messages untouched, and truncates stale OutFile before each request.
                $script:lsCaptured = @()
                $lsFixtureFile = New-AgentTempFile
                try {
                    $badSsePartial = "data: {""choices"":[{""index"":0,""delta"":{""content"":""Partial unverified answer""}}]}`n`n"
                    Set-Content -LiteralPath $lsFixtureFile.FullName -Value $badSsePartial -Encoding UTF8 -NoNewline
                    $script:lsMockSrcPath = $lsFixtureFile.FullName
                    $script:lsTruncSeenEmpty = $false
                    function Start-Process {
                        param($FilePath, $ArgumentList, $RedirectStandardOutput, $RedirectStandardError, [switch]$NoNewWindow, [switch]$PassThru, $ErrorAction)
                        $preLen = (Get-Item -LiteralPath $env:SHELLOSSUS_HTTP_OUT -Force).Length
                        if ($preLen -eq 0) { $script:lsTruncSeenEmpty = $true }
                        Copy-Item -LiteralPath $script:lsMockSrcPath -Destination $env:SHELLOSSUS_HTTP_OUT -Force
                        # Simulate one live poll tick while running so Wait-AgentProcessWithSpinner streams the partial chunk before exit.
                        $mockProc = [pscustomobject]@{ _polls = 0; Id = 0; ExitCode = 0 }
                        $mockProc | Add-Member -MemberType ScriptProperty -Name HasExited -Value {
                            $this._polls++
                            return ($this._polls -gt 2)
                        }
                        return $mockProc
                    }
                    # Verify stale OutFile truncation before spawning worker (C4).
                    $staleOut = New-AgentTempFile
                    try {
                        Set-Content -LiteralPath $staleOut.FullName -Value 'STALE_ATTEMPT_0_DATA' -Encoding UTF8 -NoNewline
                        Invoke-AgentHttpRequest -Uri 'https://example.invalid/v1/chat/completions' -ApiKey 'k' -Body '{}' -OutFile $staleOut.FullName -ForceBackgroundWorker -LiveStream
                        Assert-True $script:lsTruncSeenEmpty 'Invoke-AgentHttpRequest did not truncate stale OutFile before starting request.'
                    }
                    finally {
                        Remove-Item -LiteralPath $staleOut.FullName -Force -ErrorAction SilentlyContinue
                    }

                    # Run real Invoke-AgentTurn (via ForceBackgroundWorker path: no Invoke-WebRequest function override active).
                    $script:lsCaptured = @()
                    $lsBadState = @{
                        session_id = 't9-incomplete'
                        workspace = $workspacePath
                        model = 'test-model'
                        messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'hi' })
                    }
                    $lsBadThrew = $false
                    try {
                        Invoke-AgentTurn -State $lsBadState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'k' -Root $workspacePath -Steps 2
                    }
                    catch {
                        $lsBadThrew = $true
                    }
                    $badOutPlain = Strip-AnsiCodes -Text ($script:lsCaptured -join "`n")
                    Assert-True ($lsBadThrew -and $lsBadState.messages.Count -eq 2 -and $badOutPlain.Contains('Partial unverified answer') -and $badOutPlain.Contains('[stream rolled back]')) "Incomplete live stream turn did not fail closed with rollback notice and untouched state: $badOutPlain"
                }
                finally {
                    Remove-Item -LiteralPath $lsFixtureFile.FullName -Force -ErrorAction SilentlyContinue
                    Remove-Variable -Name lsMockSrcPath, lsTruncSeenEmpty -Scope Script -ErrorAction SilentlyContinue
                }

                # 4. Completed live stream in Invoke-AgentTurn does not print duplicate reply card, and -Mode json never prints TUI stream framing.
                $script:lsCaptured = @()
                $script:lsCompleteBody = "data: {""choices"":[{""index"":0,""delta"":{""content"":""UniqueStreamToken99""},""finish_reason"":""stop""}]}`n`ndata: [DONE]`n`n"
                function Invoke-AgentHttpRequest {
                    param([string]$Uri, [string]$ApiKey, [string]$Body, [string]$OutFile, [int]$TimeoutSec, [string]$StatusLabel, [switch]$ForceBackgroundWorker, [switch]$LiveStream)
                    Set-Content -LiteralPath $OutFile -Value $script:lsCompleteBody -Encoding UTF8 -NoNewline
                    $script:LastHttpStreamedContent = $false
                    $script:LastHttpStreamedReasoning = $false
                    if ($LiveStream -and $script:StreamRequests -and $script:OutputMode -ne 'json') {
                        $st = New-AgentLiveStreamState
                        $null = Step-AgentLiveStreamFile -Path $OutFile -State $st -ShowReasoning $script:ShowReasoning -Final
                        Close-AgentLiveStream -State $st
                        $script:LastHttpStreamedContent = [bool]$st.streamed_content
                        $script:LastHttpStreamedReasoning = [bool]$st.streamed_reasoning
                    }
                }
                $lsGoodState = @{
                    session_id = 't9-good'
                    workspace = $workspacePath
                    model = 'test-model'
                    messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'hello' })
                }
                Invoke-AgentTurn -State $lsGoodState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'k' -Root $workspacePath -Steps 2
                $goodJoined = Strip-AnsiCodes -Text ($script:lsCaptured -join '')
                $tokenMatches = ([regex]::Matches($goodJoined, 'UniqueStreamToken99')).Count
                Assert-True ($lsGoodState.messages[-1].content -ceq 'UniqueStreamToken99' -and $tokenMatches -eq 1) "Live-streamed turn duplicated or omitted reply (count=$tokenMatches): $goodJoined"

                $script:lsCaptured = @()
                $script:OutputMode = 'json'
                $lsJsonState = @{
                    session_id = 't9-json'
                    workspace = $workspacePath
                    model = 'test-model'
                    messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'hello json' })
                }
                Invoke-AgentTurn -State $lsJsonState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'k' -Root $workspacePath -Steps 2
                foreach ($jLine in $script:lsCaptured) {
                    $null = $jLine | ConvertFrom-Json -ErrorAction Stop
                }
                Assert-True ($script:lsCaptured.Count -ge 2 -and $lsJsonState.messages[-1].content -ceq 'UniqueStreamToken99') 'JSON mode emitted non-JSON live stream output.'

                # 5. Compact reasoning mode flushes compact [reasoning] BEFORE streamed content (never after) without duplicates.
                $script:lsCaptured = @()
                $script:OutputMode = 'text'
                $script:ShowReasoning = 'compact'
                $script:lsCompleteBody = @(
                    'data: {"choices":[{"index":0,"delta":{"role":"assistant","reasoning_content":"Step 1\nStep 2\n"}}]}',
                    '',
                    'data: {"choices":[{"index":0,"delta":{"reasoning_content":"Step 3\nStep 4"}}]}',
                    '',
                    'data: {"choices":[{"index":0,"delta":{"content":"CompactOrderAnswer"}}]}',
                    '',
                    'data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}',
                    '',
                    'data: [DONE]',
                    ''
                ) -join "`n"
                $lsCompactOrderState = @{
                    session_id = 't9-compact-order'
                    workspace = $workspacePath
                    model = 'test-model'
                    messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'think then answer' })
                }
                Invoke-AgentTurn -State $lsCompactOrderState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'k' -Root $workspacePath -Steps 2
                $compactOrderPlain = Strip-AnsiCodes -Text ($script:lsCaptured -join "`n")
                $reasIdx = $compactOrderPlain.IndexOf('[reasoning: last 3 of 4 lines')
                $ansIdx = $compactOrderPlain.IndexOf('CompactOrderAnswer')
                $reasCount = ([regex]::Matches($compactOrderPlain, '\[reasoning:')).Count
                Assert-True ($reasIdx -ge 0 -and $ansIdx -gt $reasIdx -and $reasCount -eq 1 -and (-not $compactOrderPlain.Contains('Step 1')) -and $compactOrderPlain.Contains('Step 4')) "Compact live stream printed reasoning out of order or duplicated (reasIdx=$reasIdx, ansIdx=$ansIdx, count=$reasCount): $compactOrderPlain"

                # 6. Live stream renders Markdown incrementally (headings, bold/code inline, aligned tables, fenced code blocks).
                $script:lsCaptured = @()
                $script:OutputMode = 'text'
                $script:ShowReasoning = 'hide'
                $mdFile = New-AgentTempFile
                try {
                    $mdStream = @(
                        'data: {"choices":[{"index":0,"delta":{"content":"# Title\nHello **bo"}}]}',
                        '',
                        'data: {"choices":[{"index":0,"delta":{"content":"ld** and `code`\n| A | B |\n|---|---|\n| 1 | **2** |\n"}}]}',
                        '',
                        'data: {"choices":[{"index":0,"delta":{"content":"```sql\nSELECT 1;\n```\n"}}]}',
                        '',
                        'data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}',
                        '',
                        'data: [DONE]',
                        ''
                    ) -join "`n"
                    Set-Content -LiteralPath $mdFile.FullName -Value $mdStream -Encoding UTF8 -NoNewline
                    $mdState = New-AgentLiveStreamState
                    $null = Step-AgentLiveStreamFile -Path $mdFile.FullName -State $mdState -ShowReasoning 'hide' -Final
                    Close-AgentLiveStream -State $mdState
                    $mdRawOut = $script:lsCaptured -join "`n"
                    $mdPlainOut = Strip-AnsiCodes -Text $mdRawOut
                    Assert-True ($mdRawOut.Contains($script:Gm.BoldRed) -and $mdRawOut.Contains($script:Gm.BoldOrange) -and (-not $mdPlainOut.Contains('# Title')) -and (-not $mdPlainOut.Contains('**bold**')) -and (-not $mdPlainOut.Contains('`code`'))) "Live stream did not render Markdown headings or inline styles: $mdPlainOut"
                    Assert-True ($mdPlainOut.Contains('| A   | B   |') -and $mdPlainOut.Contains('|-----+-----|') -and $mdPlainOut.Contains('| 1   | 2   |')) "Live stream did not align Markdown table: $mdPlainOut"
                    Assert-True ($mdPlainOut.Contains(' sql ') -and $mdPlainOut.Contains('SELECT 1;') -and (-not $mdPlainOut.Contains('```sql'))) "Live stream did not render fenced code block: $mdPlainOut"
                }
                finally {
                    Remove-Item -LiteralPath $mdFile.FullName -Force -ErrorAction SilentlyContinue
                }

                # 7. Incremental O(delta) live stream reader: byte_offset advances cleanly, handles split UTF-8 multi-byte chars and CRLF, and never re-reads processed prefix in FullLanguage.
                $script:lsCaptured = @()
                $script:OutputMode = 'text'
                $script:ShowReasoning = 'hide'
                $deltaFile = New-AgentTempFile
                try {
                    $deltaState = New-AgentLiveStreamState
                    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
                    $cyrWord = ([string][char]0x041F) + ([string][char]0x0440) + ([string][char]0x0438) + ([string][char]0x0432) + ([string][char]0x0435) + ([string][char]0x0442)
                    $part1Str = "data: {""choices"":[{""index"":0,""delta"":{""content"":""$cyrWord\n""}}]}`r`n`r`n"
                    $part2FullStr = "data: {""choices"":[{""index"":0,""delta"":{""content"":""$cyrWord-2\n""},""finish_reason"":""stop""}]}`r`n`r`ndata: [DONE]`r`n`r`n"
                    $part1Bytes = $utf8NoBom.GetBytes($part1Str)
                    $part2Bytes = $utf8NoBom.GetBytes($part2FullStr)
                    # Split part2 right in the middle of the first 2-byte UTF-8 Cyrillic character!
                    $splitAt = $part2FullStr.IndexOf($cyrWord) + 1
                    $part2HeadBytes = $part2Bytes[0..($splitAt - 1)]
                    $part2TailBytes = $part2Bytes[$splitAt..($part2Bytes.Length - 1)]
                    $fsW = [System.IO.FileStream]::new($deltaFile.FullName, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)
                    try {
                        $fsW.Write($part1Bytes, 0, $part1Bytes.Length)
                        $fsW.Write($part2HeadBytes, 0, $part2HeadBytes.Length)
                        $fsW.Flush()
                        $e1 = Step-AgentLiveStreamFile -Path $deltaFile.FullName -State $deltaState -ShowReasoning 'hide'
                        Assert-True ($e1 -and $deltaState.byte_offset -eq $part1Bytes.Length) "O(delta) reader did not advance byte_offset cleanly past complete line while holding open handle (got offset=$($deltaState.byte_offset), expected=$($part1Bytes.Length))."
                        $bytesAfterStep1 = [long]$deltaState.total_bytes_read

                        $fsW.Write($part2TailBytes, 0, $part2TailBytes.Length)
                        $fsW.Flush()
                        $e2 = Step-AgentLiveStreamFile -Path $deltaFile.FullName -State $deltaState -ShowReasoning 'hide'
                        Assert-True ($e2 -and $deltaState.byte_offset -eq ($part1Bytes.Length + $part2Bytes.Length)) "O(delta) reader did not advance byte_offset to end on step 2 (got $($deltaState.byte_offset))."
                    }
                    finally {
                        $fsW.Dispose()
                    }
                    Close-AgentLiveStream -State $deltaState
                    $deltaPlain = Strip-AnsiCodes -Text ($script:lsCaptured -join "`n")
                    $totalFileBytes = $part1Bytes.Length + $part2Bytes.Length
                    Assert-True ($deltaPlain.Contains($cyrWord) -and $deltaPlain.Contains("$cyrWord-2") -and (-not $deltaPlain.Contains([string][char]0xFFFD))) "Split UTF-8 multi-byte Cyrillic char corrupted across incremental reads: $deltaPlain"
                    Assert-True ($deltaState.total_bytes_read -le ($totalFileBytes + $part2HeadBytes.Length)) "Live stream reader re-read already processed bytes quadratically (total_bytes_read=$($deltaState.total_bytes_read), file=$totalFileBytes)."
                }
                finally {
                    Remove-Item -LiteralPath $deltaFile.FullName -Force -ErrorAction SilentlyContinue
                }
            }
        }
        finally {
            $script:StreamRequests = $savedLsStream
            $script:OutputMode = $savedLsMode
            $script:HideSpinner = $savedLsHideSpin
            $script:ShowReasoning = $savedLsShowReas
            Remove-Variable -Name lsCaptured, lsCompleteBody -Scope Script -ErrorAction SilentlyContinue
        }
    }
}
finally {
    Stop-AgentPersistentHttpWorker
    Remove-TestEnvironment -Env $envData
}
