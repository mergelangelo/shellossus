# Window settings and history token estimates.

function Resolve-TokenBudgetValue {
    param([string]$Spec, [int]$BaseTokens = 0)
    if (-not $Spec -or -not $Spec.Trim()) { return 0 }
    $s = $Spec.Trim().ToLower()
    if ($s -match '^(\d+(?:\.\d+)?)%$') {
        if ($BaseTokens -le 0) { throw "Percentage '$Spec' requires a base context window." }
        $pct = [double]$Matches[1]
        if ($pct -lt 10 -or $pct -gt 100) { throw 'Auto-compact percentage must be between 10% and 100%.' }
        return [int](($BaseTokens * $pct) / 100.0)
    }
    if ($s -match '^(\d+(?:\.\d+)?)k$') {
        return [int](([double]$Matches[1]) * 1000.0)
    }
    if ($s -match '^(\d+(?:\.\d+)?)m$') {
        return [int](([double]$Matches[1]) * 1000000.0)
    }
    if ($s -match '^\d+$') {
        return [int]$s
    }
    throw "Invalid token value '$Spec'. Use a number like 128k, 96k, 64000, or a percentage like 75%."
}

function Set-AgentContextLimits {
    param([string]$WindowSpec = '', [string]$CompactSpec = '')
    $winTok = if ($WindowSpec -and $WindowSpec.Trim()) {
        Resolve-TokenBudgetValue -Spec $WindowSpec
    }
    elseif ($script:ContextWindowTokens -gt 0) {
        [int]$script:ContextWindowTokens
    }
    else {
        128000
    }
    if ($winTok -lt 4000 -or $winTok -gt 2000000) {
        throw 'Context window must be between 4k and 2000k tokens.'
    }
    $compTok = if ($CompactSpec -and $CompactSpec.Trim()) {
        Resolve-TokenBudgetValue -Spec $CompactSpec -BaseTokens $winTok
    }
    elseif ($WindowSpec -and $WindowSpec.Trim()) {
        [int](($winTok * 75) / 100)
    }
    elseif ($script:CompactThresholdTokens -gt 0 -and $script:CompactThresholdTokens -le $winTok) {
        [int]$script:CompactThresholdTokens
    }
    else {
        [int](($winTok * 75) / 100)
    }
    if ($compTok -lt 2000 -or $compTok -gt $winTok) {
        throw "Auto-compact threshold ($compTok) must be between 2k and context window ($winTok)."
    }
    $script:ContextWindowTokens = $winTok
    $script:CompactThresholdTokens = $compTok
    return @{
        context_window_tokens = $script:ContextWindowTokens
        compact_threshold_tokens = $script:CompactThresholdTokens
        compact_pct = [int](($script:CompactThresholdTokens * 100) / $script:ContextWindowTokens)
    }
}

function Get-MessageEstimatedTokens {
    param($Message)
    if ($null -eq $Message) { return 0 }
    $chars = 0
    if ($Message.content) { $chars += ([string]$Message.content).Length }
    if ($Message.reasoning_content) { $chars += ([string]$Message.reasoning_content).Length }
    if ($Message.tool_calls) { $chars += (($Message.tool_calls | ConvertTo-Json -Depth 10 -Compress)).Length }
    return [int](($chars + 3) / 4)
}

function Get-AgentHistoryStats {
    param($State)
    $chars = 0
    $msgCount = 0
    if ($State -and $State.messages) {
        $msgCount = $State.messages.Count
        foreach ($m in @($State.messages)) {
            if ($m.content) { $chars += ([string]$m.content).Length }
            if ($m.reasoning_content) { $chars += ([string]$m.reasoning_content).Length }
            if ($m.tool_calls) { $chars += (($m.tool_calls | ConvertTo-Json -Depth 10 -Compress)).Length }
        }
    }
    $charTokens = [int](($chars + 3) / 4)
    $tokens = if ($State -and $State.last_prompt_tokens -gt 0 -and $State.last_prompt_chars -gt 0 -and $chars -ge [int]$State.last_prompt_chars) {
        [int]$State.last_prompt_tokens + [int]((($chars - [int]$State.last_prompt_chars) + 3) / 4)
    }
    else {
        $charTokens
    }
    $winTok = if ($script:ContextWindowTokens -gt 0) { [int]$script:ContextWindowTokens } else { 128000 }
    $compTok = if ($script:CompactThresholdTokens -gt 0 -and $script:CompactThresholdTokens -le $winTok) { [int]$script:CompactThresholdTokens } else { [int](($winTok * 75) / 100) }
    $compPct = [int](($compTok * 100) / $winTok)
    $usageIn = if ($State -and $State.usage_input_tokens) { [int]$State.usage_input_tokens } else { 0 }
    $usageOut = if ($State -and $State.usage_output_tokens) { [int]$State.usage_output_tokens } else { 0 }
    return @{
        messages = $msgCount
        chars = $chars
        est_tokens = $tokens
        context_window_tokens = $winTok
        compact_threshold_tokens = $compTok
        compact_pct = $compPct
        usage_input_tokens = $usageIn
        usage_output_tokens = $usageOut
        usage_total_tokens = ($usageIn + $usageOut)
    }
}

function Get-ContextStats {
    param($State, [string]$ModelId)
    $stats = Get-AgentHistoryStats -State $State
    $budget = Measure-AgentTurnRequest -State $State -ModelId $ModelId -Tools @(Get-AgentTools) -HistoryStats $stats
    foreach ($key in 'request_tokens', 'reply_reserve', 'input_limit') {
        $stats[$key] = $budget[$key]
    }
    return $stats
}
