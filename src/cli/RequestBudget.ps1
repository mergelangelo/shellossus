# Request serialization, preflight budgets and overflow recovery.

function Get-AgentRequestEstimatedTokens {
    param([string]$Body, [int]$MessageCount)
    # Gateways use different tokenizers. Estimate from the serialized request
    # before transport escaping and leave room for the chat template.
    return [int](((Get-AgentUtf8TextSize $Body) + 3) / 4) + (4 * $MessageCount) + 16
}

function Measure-AgentTurnRequest {
    param($State, [string]$ModelId, [array]$Tools)
    $useStreamOptions = [bool]($script:StreamRequests -and $script:StreamIncludeUsageSupported)
    $request = @{
        model = $ModelId
        messages = @(ConvertTo-AgentApiMessages -Messages $State.messages)
        tools = $Tools
        stream = [bool]$script:StreamRequests
    }
    if ($useStreamOptions) { $request.stream_options = @{ include_usage = $true } }
    if ($script:ReasoningEffort) { $request.reasoning_effort = $script:ReasoningEffort }
    if ($script:MaxOutputTokens -gt 0) { $request.max_tokens = [int]$script:MaxOutputTokens }
    if ($null -ne $script:ModelTemperature) { $request.temperature = [double]$script:ModelTemperature }
    $body = $request | ConvertTo-Json -Depth 40 -Compress
    $estimated = Get-AgentRequestEstimatedTokens -Body $body -MessageCount $request.messages.Count
    if ($State.last_prompt_tokens -gt 0) {
        # Usage is measured against the model's view, including projected find results.
        $wireState = @{ messages = $request.messages; last_prompt_tokens = $State.last_prompt_tokens; last_prompt_chars = $State.last_prompt_chars }
        $measuredEstimate = (Get-AgentHistoryStats -State $wireState).est_tokens
        if ($measuredEstimate -gt $estimated) { $estimated = $measuredEstimate }
    }
    $window = $script:ContextWindowTokens
    $reserve = [int]($window / 8)
    if ($reserve -gt 4096) { $reserve = 4096 }
    if ($script:MaxOutputTokens -gt 0) {
        $reserve = [int]$script:MaxOutputTokens
    }
    return @{
        body = $body
        request = $request
        request_tokens = $estimated
        reply_reserve = $reserve
        input_limit = $window - $reserve
        used_stream_options = $useStreamOptions
    }
}

function New-AgentTurnRequest {
    param($State, [string]$Endpoint, [string]$ModelId, [string]$ApiKey, [array]$Tools, [switch]$RecoverOverflow)
    $budget = Measure-AgentTurnRequest -State $State -ModelId $ModelId -Tools $Tools
    $window = $script:ContextWindowTokens
    $reserve = $budget.reply_reserve
    if ($reserve -ge $window) {
        throw "MaxTokens ($reserve) leaves no room for input in the $window-token context window. Reduce MaxTokens or increase ContextWindow."
    }
    $body = $budget.body
    $request = $budget.request
    $estimated = $budget.request_tokens
    $inputLimit = $budget.input_limit
    $useStreamOptions = $budget.used_stream_options
    $overBudget = $estimated -gt $inputLimit
    $advice = 'Shorten the prompt, attachments or tool output, reduce enabled tools, or use a larger context window if the model supports it.'
    if ($script:MaxOutputTokens -gt 0) { $advice += ' You can also reduce MaxTokens.' }
    $needCompaction = $overBudget -or $RecoverOverflow
    if ($needCompaction -or $estimated -gt $script:CompactThresholdTokens) {
        $keepRecent = if ($needCompaction) { 1 } else { 4 }
        $cut = (Find-CompactionCutPoint -Messages $State.messages -KeepRecent $keepRecent).cut_index
        if ($cut -gt 1 -and $request.messages[0].role -eq 'system') {
            if ($needCompaction) {
                # Keep the newest prompt verbatim, or the newest assistant message
                # together with its tool results. Older history is compressible.
                $request.messages = @($request.messages[0]) + @($request.messages[$cut..($request.messages.Count - 1)])
                $requiredBody = $request | ConvertTo-Json -Depth 40 -Compress
                $required = Get-AgentRequestEstimatedTokens -Body $requiredBody -MessageCount $request.messages.Count
                if ($required -gt $inputLimit) {
                    throw "Required context exceeds the $window-token window ($required estimated input tokens plus $reserve reserved for the reply). $advice"
                }
            }
            if ($script:OutputMode -ne 'json') {
                Write-Host ($script:Gm.Yellow + '  [auto-compact] Compacting older history before sending the request...' + $script:Gm.Reset)
            }
            # Stage the candidate. Compaction may assign message IDs and grow a short history.
            $candidate = @{} + $State
            $candidate.messages = @(Copy-SessionHashtableArray -Items $State.messages)
            $compacted = $false
            try {
                $compacted = Invoke-AgentCompact -State $candidate -Endpoint $Endpoint -ModelId $ModelId -ApiKey $ApiKey -KeepRecent $keepRecent
            }
            catch {
                if ($needCompaction) {
                    $detail = Format-AgentError -ErrorRecord $_
                    throw "The request needs context compaction before it can fit the model window. Compaction failed. $detail"
                }
            }
            finally {
                foreach ($key in @('usage_input_tokens', 'usage_output_tokens')) {
                    if ($candidate[$key] -ne $State[$key]) { $State[$key] = $candidate[$key] }
                }
            }
            if ($compacted) {
                $request.messages = @(ConvertTo-AgentApiMessages -Messages $candidate.messages)
                $compactedBody = $request | ConvertTo-Json -Depth 40 -Compress
                $compactedEstimate = Get-AgentRequestEstimatedTokens -Body $compactedBody -MessageCount $request.messages.Count
                if ($compactedEstimate -le $inputLimit) {
                    foreach ($key in $candidate.Keys) { $State[$key] = $candidate[$key] }
                    return @{ body = $compactedBody; compacted = $true; used_stream_options = $useStreamOptions }
                }
                if ($needCompaction) {
                    throw "Context after compaction exceeds the $window-token window ($compactedEstimate estimated input tokens plus $reserve reserved for the reply). $advice"
                }
            }
        }
    }
    if ($overBudget) {
        throw "Required context exceeds the $window-token window ($estimated estimated input tokens plus $reserve reserved for the reply). $advice"
    }
    if ($RecoverOverflow) {
        throw "The model rejected the request for context length and no older history could be compacted. $advice"
    }
    return @{ body = $body; compacted = $false; used_stream_options = $useStreamOptions }
}

function Get-AgentResultBudgetBytes {
    param($State, [string]$ModelId, [array]$Tools, [array]$Calls, [int]$Index, $ArgumentsById = $null)
    # Reserve actual IDs and envelopes for pending calls without adding fake results to history.
    $pending = @(for ($i = $Index; $i -lt $Calls.Count; $i++) {
        @{ role = 'tool'; tool_call_id = $Calls[$i].id; content = '{}' }
    })
    $preview = @{} + $State
    $preview.messages = @($State.messages) + $pending
    $budget = Measure-AgentTurnRequest -State $preview -ModelId $ModelId -Tools $Tools
    # Leave a token for rounding. Re-evaluate after each result to reuse unspent space.
    $remaining = $budget.input_limit - $budget.request_tokens - 1
    # A grep hit with context is indivisible. Estimate its extra space from
    # the 300-character line cap (both sides, plus the repeated matching line).
    # Actual JSON sizes and the final dispatch preflight still govern the limit.
    $extra = 0
    $currentExtra = 0
    if ($pending.Count -gt 1 -and $ArgumentsById) {
        for ($i = $Index; $i -lt $Calls.Count; $i++) {
            $call = $Calls[$i]
            if ((Resolve-ToolCanonicalName -Name $call.function.name) -ne 'grep_files') { continue }
            $context = [int]$ArgumentsById[$call.id].context_lines
            if ($context -gt 0) {
                $bytes = 300 * (2 * $context + 1)
                $extra += $bytes
                if ($i -eq $Index) { $currentExtra = $bytes }
            }
        }
    }
    # Avoid forcing a summary of the user's question just to fit a larger page.
    $beforeCompact = $script:CompactThresholdTokens - $budget.request_tokens - 1
    if ($beforeCompact -ge (256 * $pending.Count + $extra / 4) -and $beforeCompact -lt $remaining) {
        $remaining = $beforeCompact
    }
    if ($remaining -le 0) { return 0 }
    $available = $remaining * 4
    if ($extra -eq 0) { return [int]($available / $pending.Count) }
    # Share any shortfall proportionally. Keep up to 512 bytes per call
    # for basic result fields, cursors and at least a short line.
    $pool = $available - (512 * $pending.Count)
    if ($pool -le 0) { return [int]($available / $pending.Count) }
    if ($pool -gt $extra) { $pool = $extra }
    return [int](($available - $pool) / $pending.Count + $pool * ($currentExtra / $extra))
}

function Test-AgentResultFits {
    param([string]$Content, [int]$Budget)
    if ($Budget -lt 0) { return $true }
    if ($Content.Length -gt $Budget) { return $false }
    $quoted = ConvertTo-Json -InputObject $Content -Compress
    return (Get-AgentUtf8TextSize -Text $quoted) -le $Budget
}
