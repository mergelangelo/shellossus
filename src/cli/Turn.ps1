# Retry delays, outcome events, scoped rules and the model/tool loop.

$script:MaxHttpRetryDelaySec = 60

function Get-AgentHttpRetryDelay {
    param([int]$Attempt = 0, $RetryAfterSec = $null)
    if ($null -ne $RetryAfterSec -and ($RetryAfterSec -is [int] -or $RetryAfterSec -is [long]) -and [long]$RetryAfterSec -gt 0 -and [long]$RetryAfterSec -le 86400) {
        return [int]$RetryAfterSec
    }
    $clampedAttempt = if ($Attempt -lt 0) { 0 } elseif ($Attempt -gt 4) { 4 } else { $Attempt }
    $base = 2 * (1 -shl $clampedAttempt)
    if ($base -gt 30) { $base = 30 }
    $jitterMax = [int]($base / 2) + 1
    $jitter = Get-Random -Minimum 0 -Maximum $jitterMax
    return ($base + $jitter)
}

function Set-AgentTurnOutcome {
    param($State, [int]$Step, [string]$Status, [hashtable]$Transaction)
    # In-process subagents report their status through the run_agent tool result.
    if ($script:OutputMode -ne 'json' -or $script:SubagentDepth -gt 0) { return }
    $payload = @{
        step = $Step
        status = $Status
        usage_input_tokens = [int]$State.usage_input_tokens
        usage_output_tokens = [int]$State.usage_output_tokens
    }
    if ($Status -eq 'loop_detected') { $payload.tool = $State.repeated_tool }
    if ($null -ne $Transaction) {
        # The CLI publishes this only after saving the session and committing the turn.
        $Transaction.pending_turn_end = $payload
    }
    else {
        Write-AgentJsonEvent -EventType 'turn_end' -Payload $payload
    }
}

function Test-ScopedInstructionsDelivered {
    param([string]$Instructions, [string[]]$PriorToolContents, [switch]$RequireCombined)
    # The active leaf's ancestors arrive newest first. Only the most recent
    # delivery for each directory matters, even if an old rule was reinstated.
    $pending = @($Instructions -split "`n`n(?=Instructions for files under )")
    foreach ($content in $PriorToolContents) {
        if (-not $content.Contains('instructions_required')) { continue }
        try { $notice = ConvertFrom-AgentJson -Json $content }
        catch { continue }
        if ($notice.status -ne 'instructions_required' -or $notice.instructions -isnot [string]) { continue }
        # A move must see the source and destination rules together in order.
        if ($Instructions.Equals($notice.instructions, [StringComparison]::Ordinal)) { return $true }
        foreach ($block in @($notice.instructions -split "`n`n(?=Instructions for files under )")) {
            $heading = ($block -split "`n", 2)[0]
            foreach ($wanted in $pending) {
                $wantedHeading = ($wanted -split "`n", 2)[0]
                if (-not $wantedHeading.Equals($heading, [StringComparison]::Ordinal)) { continue }
                if (-not $wanted.Equals($block, [StringComparison]::Ordinal)) { return $false }
                $pending = @($pending | Where-Object { -not $_.Equals($wanted, [StringComparison]::Ordinal) })
                break
            }
        }
        if (-not $RequireCombined -and $pending.Count -eq 0) { return $true }
    }
    return $false
}

function Invoke-AgentTurn {
    param($State, [string]$Endpoint, [string]$ModelId, [string]$ApiKey, [string]$Root, [int]$Steps = 50, [int]$MaxRepeatCalls = 0, [hashtable]$Transaction = $null)
    if (-not (Test-ValidConversationBoundary -Messages $State.messages)) {
        Clear-WorkspaceWalkCache
        throw 'Cannot send conversation with inconsistent tool calls or results.'
    }
    Clear-WorkspaceWalkCache
    $overflowRetried = $false
    $recoverOverflow = $false
    $script:ActiveModelId = $ModelId
    $script:ActiveEndpoint = $Endpoint
    $script:ActiveState = $State
    if ($Root) { $script:ActiveWorkspace = $Root }
    $State.step_limit_reached = $false
    $State.loop_detected = $false
    $State.repeated_tool = $null
    $repeatLimit = if ($MaxRepeatCalls -gt 0) { $MaxRepeatCalls } elseif ($script:MaxRepeatToolCalls -gt 0) { [int]$script:MaxRepeatToolCalls } else { 3 }
    # Count attempts, with a warning on a repeat and a stop on the next attempt.
    $repeatWarningAt = if ($repeatLimit -eq 1) { 2 } else { $repeatLimit }
    $mutationEpoch = 0
    $turnToolCalls = 0
    $turnPayloadBytes = 0
    $toolCallCounts = @{}
    try {
    for ($step = 0; $step -lt $Steps; $step++) {
        $capSync = Sync-AgentCapabilities -State $State -Root $Root
        $activeTools = @(Get-AgentTools)
        $request = New-AgentTurnRequest -State $State -Endpoint $Endpoint -ModelId $ModelId -ApiKey $ApiKey -Tools $activeTools -RecoverOverflow:$recoverOverflow
        $recoverOverflow = $false
        if ($request.compacted) {
            $mutationEpoch++
            $toolCallCounts = @{}
        }
        $diagEntry = @{
            step = $step
            model = $ModelId
            permission = $capSync.permission
            tools = @($capSync.tools)
            capabilities_updated = [bool]$capSync.prompt_updated
            consistent = [bool]$capSync.consistent
        }
        $State.last_diagnostics = $diagEntry
        if ($null -eq $State.diagnostics_log) { $State.diagnostics_log = @() }
        $State.diagnostics_log += $diagEntry
        if ($State.diagnostics_log.Count -gt $script:AgentMaxDiagnosticsEntries) {
            $State.diagnostics_log = @($State.diagnostics_log | Select-Object -Last $script:AgentMaxDiagnosticsEntries)
        }
        if ($script:Diagnostics) {
            if ($script:OutputMode -eq 'json') {
                Write-AgentJsonEvent -EventType 'diagnostics' -Payload $diagEntry
            }
            else {
                $toolsCsv = if ($capSync.tools.Count -gt 0) { $capSync.tools -join ',' } else { 'none' }
                Write-Host ($script:Gm.Grey1 + ("  [diag] mode={0} | tools={1} | capabilities_updated={2} | consistent={3}" -f $capSync.permission, $toolsCsv, $capSync.prompt_updated, $capSync.consistent) + $script:Gm.Reset)
            }
        }
        Write-AgentJsonEvent -EventType 'turn_start' -Payload @{ model = $ModelId; step = $step }
        $statusLabel = "[step {0}/{1}] Waiting for {2}" -f ($step + 1), $Steps, $ModelId
        $tempResponse = New-AgentTempFile
        $reply = $null
        $stepStreamedContent = $false
        $stepStreamedReasoning = $false
        try {
            $maxRetries = 3
            $streamOptionsRetried = $false
            $stepStart = Get-Date
            $attemptTimeoutSec = [int]$script:RequestTimeoutSec
            for ($attempt = 0; $attempt -le $maxRetries; $attempt++) {
                try {
                    $script:LastHttpStreamedContent = $false
                    $script:LastHttpStreamedReasoning = $false
                    $stepStreamedContent = $false
                    $stepStreamedReasoning = $false
                    # Transient retries reuse the checked body. Context recovery rebuilds it.
                    Invoke-AgentHttpRequest -Uri $Endpoint -ApiKey $ApiKey -Body $request.body -OutFile $tempResponse.FullName -TimeoutSec $attemptTimeoutSec -StatusLabel $statusLabel -LiveStream
                    $stepStreamedContent = [bool]$script:LastHttpStreamedContent
                    $stepStreamedReasoning = [bool]$script:LastHttpStreamedReasoning
                    $responseBytes = (Get-Item -LiteralPath $tempResponse.FullName -ErrorAction Stop).Length
                    if ($turnPayloadBytes + $responseBytes -gt $script:AgentMaxTurnPayloadBytes) {
                        throw "Turn exceeds the $($script:AgentMaxTurnPayloadBytes)-byte payload limit."
                    }
                    $reply = Read-AgentApiResponse -Path $tempResponse.FullName
                    $turnPayloadBytes += $responseBytes
                    break
                }
                catch {
                    if ($script:LastHttpStreamedContent -or $script:LastHttpStreamedReasoning -or $stepStreamedContent -or $stepStreamedReasoning) {
                        Write-AgentLiveStreamRollbackNotice
                        $script:LastHttpStreamedContent = $false
                        $script:LastHttpStreamedReasoning = $false
                        $stepStreamedContent = $false
                        $stepStreamedReasoning = $false
                    }
                    $retryAfterSec = $script:LastHttpRetryAfterSec
                    $script:LastHttpRetryAfterSec = $null
                    if ($null -eq $retryAfterSec) {
                        $retryAfterSec = Get-AgentRetryAfterSeconds -ErrorRecord $_
                    }
                    $errFormatted = Format-AgentError -ErrorRecord $_
                    if ((-not $streamOptionsRetried) -and $request.used_stream_options -and (Test-IsStreamOptionsUnsupportedError -Message $errFormatted)) {
                        $streamOptionsRetried = $true
                        $script:StreamIncludeUsageSupported = $false
                        $request = New-AgentTurnRequest -State $State -Endpoint $Endpoint -ModelId $ModelId -ApiKey $ApiKey -Tools $activeTools
                        $attempt--
                        continue
                    }
                    $contextError = $errFormatted -match '(?i)(context_length|maximum context|context window)'
                    if (-not $contextError -and ($attempt -lt $maxRetries) -and ($errFormatted -match '(?i)\b(408|429|500|502|503|504|timeout|timed out)\b')) {
                        $delay = Get-AgentHttpRetryDelay -Attempt $attempt -RetryAfterSec $retryAfterSec
                        $remainingStepBudget = $script:MaxStepRetryBudgetSec - [int](((Get-Date) - $stepStart).TotalSeconds)
                        $maxRetryDelay = if ($script:MaxHttpRetryDelaySec -gt 0) { [int]$script:MaxHttpRetryDelaySec } else { 60 }
                        if (($delay -le $maxRetryDelay) -and ($remainingStepBudget -gt ($delay + $script:MinRequestTimeoutSec))) {
                            $maxRetryTimeout = $remainingStepBudget - $delay
                            $attemptTimeoutSec = if ($script:RequestTimeoutSec -lt $maxRetryTimeout) { [int]$script:RequestTimeoutSec } else { [int]$maxRetryTimeout }
                            if ($script:OutputMode -ne 'json') {
                                Write-Host ($script:Gm.Yellow + ("  [retry {0}/{1}] Transient error ({2}); waiting {3}s..." -f ($attempt + 1), $maxRetries, (Format-TuiText $errFormatted), $delay) + $script:Gm.Reset)
                            }
                            Start-Sleep -Seconds $delay
                            continue
                        }
                    }
                    if (-not $overflowRetried -and ($contextError -or $errFormatted -match '(?i)(too many tokens|token limit)')) {
                        $overflowRetried = $true
                        if ($errFormatted -match '(?i)maximum context length is (\d{1,9})\b') {
                            $srvLim = [int]$Matches[1]
                            if ($srvLim -gt 0 -and $srvLim -lt 4000) {
                                throw "The model reported a $srvLim-token context window. The minimum supported window is 4000 tokens."
                            }
                            if ($srvLim -ge 4000 -and $srvLim -lt $script:ContextWindowTokens) {
                                $null = Set-AgentContextLimits -WindowSpec ([string]$srvLim) -CompactSpec '75%'
                            }
                        }
                        if ($script:OutputMode -ne 'json') {
                            Write-Host ($script:Gm.Yellow + '  [auto-recovery] Model reported a context overflow. Checking the request again...' + $script:Gm.Reset)
                        }
                        $recoverOverflow = $true
                        $step--
                        break
                    }
                    throw
                }
            }
        }
        finally {
            Remove-Item -LiteralPath $tempResponse.FullName -Force -ErrorAction SilentlyContinue
        }
        if ($null -eq $reply) { continue }
        try {
            if ($reply.choices -isnot [array] -or $reply.choices.Count -eq 0) {
                throw 'API returned no assistant choice array.'
            }
            $choice = $reply.choices[0]
            if (-not (Test-IsJsonObject $choice) -or -not $choice.message) { throw 'API returned no assistant message.' }
            if ($null -ne $choice.finish_reason -and $choice.finish_reason -isnot [string]) {
                throw 'API returned an invalid finish_reason.'
            }
            $finishReason = [string]$choice.finish_reason
            if ($finishReason -and ($finishReason -notin @('stop', 'tool_calls'))) {
                throw "Incomplete model response (finish_reason=$finishReason)."
            }
            $message = $choice.message
            $argumentsById = Assert-AgentToolCallBatch -Message $message -FinishReason $finishReason -PassThru
            if ($message.tool_calls) {
                $turnToolCalls += $message.tool_calls.Count
                if ($turnToolCalls -gt $script:AgentMaxTurnToolCalls) {
                    throw "Turn exceeds the $($script:AgentMaxTurnToolCalls)-tool-call limit."
                }
            }
        }
        catch {
            if ($stepStreamedContent -or $stepStreamedReasoning) {
                Write-AgentLiveStreamRollbackNotice
            }
            throw
        }
        if ($reply.usage) {
            if ($reply.usage.prompt_tokens) { $State.usage_input_tokens = [int]$State.usage_input_tokens + [int]$reply.usage.prompt_tokens }
            if ($reply.usage.completion_tokens) { $State.usage_output_tokens = [int]$State.usage_output_tokens + [int]$reply.usage.completion_tokens }
        }
        $assistant = @{ role = 'assistant'; content = $message.content }
        if ($message.reasoning_content) {
            $assistant.reasoning_content = $message.reasoning_content
            if ($script:OutputMode -ne 'json' -and (-not $stepStreamedReasoning)) {
                Write-AgentReasoning -Text ([string]$message.reasoning_content)
            }
        }
        if ($message.tool_calls) { $assistant.tool_calls = @($message.tool_calls) }
        $State.messages += $assistant
        if ($reply.usage -and $reply.usage.prompt_tokens) {
            $compTok = if ($reply.usage.completion_tokens) { [int]$reply.usage.completion_tokens } else { 0 }
            $State.last_prompt_tokens = [int]$reply.usage.prompt_tokens + $compTok
            $wireState = @{ messages = @(ConvertTo-AgentApiMessages -Messages $State.messages) }
            $State.last_prompt_chars = (Get-AgentHistoryStats -State $wireState).chars
        }
        Ensure-SessionTree -State $State
        Write-AgentJsonEvent -EventType 'message_end' -Payload @{
            role = 'assistant'
            content = $message.content
            tool_calls = @(if ($message.tool_calls) { @($message.tool_calls) })
        }
        if ($message.content -and $script:OutputMode -ne 'json' -and (-not $stepStreamedContent)) { Write-AgentReply -Content $message.content }
        if (-not $message.tool_calls) {
            Set-AgentTurnOutcome -State $State -Step $step -Status 'completed' -Transaction $Transaction
            return
        }
        $loopAborted = $false
        $ranSubagent = $false
        # Only instructions visible before this model response count as received.
        $scopedTreeToolContents = @()
        if ($State.tree_entries -and $State.leaf_id) {
            $byId = @{}
            foreach ($te in @($State.tree_entries)) {
                if ($te -and $te.id) { $byId[[string]$te.id] = $te }
            }
            $curr = if ($byId.ContainsKey([string]$State.leaf_id)) { $byId[[string]$State.leaf_id] } else { $null }
            $guard = 0
            while ($null -ne $curr -and $guard -lt 5000) {
                $guard++
                if ($curr.role -eq 'tool' -and $curr.content) {
                    $scopedTreeToolContents += [string]$curr.content
                }
                if ($curr.parent_id -and $byId.ContainsKey([string]$curr.parent_id)) {
                    $curr = $byId[[string]$curr.parent_id]
                }
                else {
                    $curr = $null
                }
            }
        }
        $callIndex = -1
        foreach ($call in $message.tool_calls) {
            $callIndex++
            $canonToolName = Resolve-ToolCanonicalName -Name ([string]$call.function.name)
            $sig = Get-ToolCallSignature -Call $call -Epoch $mutationEpoch
            $prevCount = if ($toolCallCounts.ContainsKey($sig)) { [int]$toolCallCounts[$sig] } else { 0 }
            $newCount = $prevCount + 1
            $toolCallCounts[$sig] = $newCount
            Write-AgentJsonEvent -EventType 'tool_execution_start' -Payload @{ id = [string]$call.id; name = [string]$call.function.name }
            if ($loopAborted -or ($newCount -gt $repeatWarningAt)) {
                if (-not $loopAborted) {
                    $State.loop_detected = $true
                    $State.repeated_tool = $canonToolName
                    $loopAborted = $true
                }
                $stopObj = @{
                    status = 'loop_detected'
                    error = "Turn stopped: tool '$canonToolName' was called repeatedly with identical arguments ($newCount times) without state changes."
                }
                $output = ($stopObj | ConvertTo-Json -Compress)
                Write-AgentJsonEvent -EventType 'tool_execution_end' -Payload @{ id = [string]$call.id; name = [string]$call.function.name; result = $output }
                $State.messages += @{ role = 'tool'; tool_call_id = $call.id; content = $output }
                Ensure-SessionTree -State $State
                continue
            }
            if ($newCount -eq $repeatWarningAt) {
                $warnObj = @{
                    status = 'repeated_call_warning'
                    warning = "Repeated identical tool call '$canonToolName' with the same arguments without any intervening file or state changes. Do not repeat identical calls; use the result already in context, try different arguments, or explain why you cannot proceed."
                }
                $output = ($warnObj | ConvertTo-Json -Compress)
                if ($script:OutputMode -ne 'json') {
                    Write-Host ($script:Gm.Yellow + "  [loop-guard] Repeated identical call to $(Format-TuiText $canonToolName); returning warning." + $script:Gm.Reset)
                }
                Write-AgentJsonEvent -EventType 'tool_execution_end' -Payload @{ id = [string]$call.id; name = [string]$call.function.name; result = $output }
                $State.messages += @{ role = 'tool'; tool_call_id = $call.id; content = $output }
                Ensure-SessionTree -State $State
                continue
            }
            $output = $null
            if ($canonToolName -in @('read_file', 'write_file', 'edit_file', 'delete_file', 'move_file') -and ($canonToolName -eq 'read_file' -or $script:AgentPermission -ne 'ReadOnly') -and (Test-IsToolEnabled -Name $canonToolName) -and -not $script:NoContextFiles) {
                $scopeArgs = $argumentsById[$call.id]
                $scopeTargets = @()
                try {
                    $rootResolved = Resolve-AgentPath -Root $Root -RelativePath '.'
                    if ($canonToolName -eq 'move_file') {
                        if ($scopeArgs.source -is [string] -and $scopeArgs.source) {
                            $null = Resolve-AgentPath -Root $rootResolved -RelativePath $scopeArgs.source
                            $scopeTargets += [string]$scopeArgs.source
                        }
                        if ($scopeArgs.destination -is [string] -and $scopeArgs.destination) {
                            $null = Resolve-AgentWriteTarget -Root $rootResolved -RelativePath $scopeArgs.destination
                            $scopeTargets += [string]$scopeArgs.destination
                        }
                    }
                    elseif ($scopeArgs.path -is [string] -and $scopeArgs.path) {
                        if ($canonToolName -eq 'read_file') {
                            $resolvedTarget = Resolve-AgentPath -Root $rootResolved -RelativePath $scopeArgs.path -AllowRegisteredSkill
                            if (Test-AgentPathWithinRoot -RootPath $rootResolved -TargetPath $resolvedTarget) {
                                $scopeTargets += [string]$scopeArgs.path
                            }
                        }
                        elseif ($canonToolName -in @('edit_file', 'delete_file')) {
                            $null = Resolve-AgentPath -Root $rootResolved -RelativePath $scopeArgs.path
                            $scopeTargets += [string]$scopeArgs.path
                        }
                        else {
                            $null = Resolve-AgentWriteTarget -Root $rootResolved -RelativePath $scopeArgs.path
                            $scopeTargets += [string]$scopeArgs.path
                        }
                    }
                }
                catch {
                    $scopeTargets = @()
                }
                if ($scopeTargets.Count -gt 0) {
                    try {
                        $instrBlocks = @()
                        foreach ($st in $scopeTargets) {
                            $stInstr = Get-ScopedAgentInstructions -Root $Root -TargetPath $st -AllowRegisteredSkill:($canonToolName -eq 'read_file')
                            if ($stInstr) {
                                foreach ($sec in @($stInstr -split "`n`n(?=Instructions for files under )")) {
                                    if ($sec -and -not ($instrBlocks | Where-Object { $_.Equals($sec, [StringComparison]::Ordinal) })) {
                                        $instrBlocks += $sec
                                    }
                                }
                            }
                        }
                        $instructions = $instrBlocks -join "`n`n"
                        if ($instructions) {
                            $notice = (@{ status = 'instructions_required'; instructions = $instructions; message = 'Apply these scoped AGENTS.md instructions, then retry the file tool call.' } | ConvertTo-Json -Compress)
                            if (-not (Test-ScopedInstructionsDelivered -Instructions $instructions -PriorToolContents $scopedTreeToolContents -RequireCombined:($canonToolName -eq 'move_file'))) {
                                $output = $notice
                                $toolCallCounts[$sig] = $prevCount
                            }
                        }
                    }
                    catch {
                        $errMsg = 'Cannot verify scoped AGENTS.md instructions: ' + $_.Exception.Message
                        Write-ToolCallCard -Name $canonToolName -Target ([string]$scopeTargets[0]) -Status 'error' -Summary $errMsg
                        $output = (@{ error = $errMsg } | ConvertTo-Json -Compress)
                    }
                }
            }
            if ($null -eq $output) {
                $pageBudget = -1
                if ($canonToolName -in @('read_file', 'find_files', 'grep_files')) {
                    $pageBudget = Get-AgentResultBudgetBytes -State $State -ModelId $ModelId -Tools $activeTools -Calls $message.tool_calls -Index $callIndex -ArgumentsById $argumentsById
                }
                $output = Invoke-AgentTool -Root $Root -Call $call -ApiKey $ApiKey -ResultBudgetBytes $pageBudget
            }
            $turnPayloadBytes += Get-AgentUtf8ByteCount $output
            if ($turnPayloadBytes -gt $script:AgentMaxTurnPayloadBytes) {
                throw "Turn exceeds the $($script:AgentMaxTurnPayloadBytes)-byte payload limit."
            }
            Write-AgentJsonEvent -EventType 'tool_execution_end' -Payload @{ id = [string]$call.id; name = [string]$call.function.name; result = $output }
            $State.messages += @{ role = 'tool'; tool_call_id = $call.id; content = $output }
            Ensure-SessionTree -State $State
            if ($canonToolName -in @('write_file', 'edit_file', 'delete_file', 'move_file', 'run_command')) {
                try {
                    $parsedOut = $output | ConvertFrom-Json -ErrorAction Stop
                    if ($parsedOut.status -in @('written', 'deleted', 'moved', 'executed', 'timed_out')) {
                        $mutationEpoch++
                    }
                }
                catch {}
            }
            elseif ($canonToolName -eq 'run_agent') {
                $ranSubagent = $true
                try {
                    $parsedOut = $output | ConvertFrom-Json -ErrorAction Stop
                    if ($parsedOut.modified_files -and @($parsedOut.modified_files).Count -gt 0) {
                        $mutationEpoch++
                    }
                }
                catch {}
            }
            elseif ($canonToolName -eq 'memory') {
                try {
                    $parsedOut = $output | ConvertFrom-Json -ErrorAction Stop
                    if ($parsedOut.success -and $parsedOut.action -in @('append', 'set', 'clear')) {
                        $mutationEpoch++
                        Sync-AgentMemoryContext -State $State -Root $Root | Out-Null
                    }
                }
                catch {}
            }
        }
        if ($ranSubagent -and (Test-ValidConversationBoundary -Messages @($State.messages))) {
            Sync-AgentCapabilities -State $State -Root $Root | Out-Null
        }
        if ($loopAborted) {
            if ($script:OutputMode -ne 'json') {
                Write-Host ($script:Gm.Yellow + "Loop detected: repeated identical calls to '$(Format-TuiText $State.repeated_tool)'. Turn stopped (completed edits are preserved; use /undo to revert)." + $script:Gm.Reset)
            }
            Set-AgentTurnOutcome -State $State -Step $step -Status 'loop_detected' -Transaction $Transaction
            return
        }
    }
    $State.step_limit_reached = $true
    if ($script:OutputMode -ne 'json') {
        Write-Host ($script:Gm.Yellow + 'Step limit reached. Use /continue to keep going, or /clear to start over.' + $script:Gm.Reset)
    }
    Set-AgentTurnOutcome -State $State -Step $Steps -Status 'step_limit_reached' -Transaction $Transaction
    }
    finally {
        Clear-WorkspaceWalkCache
    }
}

function Invoke-AgentContinue {
    param($State, [string]$Endpoint, [string]$ModelId, [string]$ApiKey, [string]$Root, [int]$Steps = 50)
    if (-not $State -or -not $State.messages -or $State.messages.Count -eq 0) { return $false }
    $nonSystem = @($State.messages | Where-Object { $_.role -ne 'system' })
    if ($nonSystem.Count -eq 0) { return $false }
    $lastMsg = $State.messages[$State.messages.Count - 1]
    if ($lastMsg.role -eq 'assistant' -and (-not $lastMsg.tool_calls -or @($lastMsg.tool_calls).Count -eq 0)) {
        $State.messages += @{ role = 'user'; content = 'Continue.' }
        Ensure-SessionTree -State $State
    }
    Invoke-AgentTurn -State $State -Endpoint $Endpoint -ModelId $ModelId -ApiKey $ApiKey -Root $Root -Steps $Steps
    return $true
}
