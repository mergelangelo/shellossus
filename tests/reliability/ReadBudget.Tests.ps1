param([switch]$ConstrainedLanguage)
. "$PSScriptRoot\..\helpers\ReliabilitySetup.ps1"
try {
    # A read must leave room for a later indivisible grep hit plus surrounding lines.
    $null = Set-AgentContextLimits -WindowSpec 8000 -CompactSpec '100%'
    $lines = @((@('x' * 255) * 5) + @('needle') + (@('z' * 255) * 5))
    Set-AgentUtf8Content -LiteralPath (Join-Path $workspacePath 'context.log') -Value ($lines -join "`n")
    Set-AgentUtf8Content -LiteralPath (Join-Path $workspacePath 'many.txt') -Value ((@('x' * 78) * 300) -join "`n")
    $calls = @(
        @{ id = 'a'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"many.txt"}' } }
        @{ id = 'b'; type = 'function'; function = @{ name = 'grep_files'; arguments = '{"path":".","pattern":"needle","context_lines":5,"literal":true}' } }
    )
    $history = @(@{ role = 'user'; content = '' }, @{ role = 'assistant'; tool_calls = $calls })
    $state = @{ messages = $history }
    $toolset = @(Get-AgentTools)
    $argumentsById = Assert-AgentToolCallBatch -Message $history[1] -FinishReason 'tool_calls' -PassThru
    $initial = Measure-AgentTurnRequest -State $state -ModelId 'mock' -Tools $toolset
    $state.messages[0].content = 'p' * ((6000 - $initial.request_tokens) * 4)
    for ($i = 0; $i -lt 2; $i++) {
        $budget = Get-AgentResultBudgetBytes -State $state -ModelId 'mock' -Tools $toolset -Calls $calls -Index $i -ArgumentsById $argumentsById
        $output = Invoke-AgentTool -Root $workspacePath -Call $calls[$i] -ResultBudgetBytes $budget
        $state.messages += @{ role = 'tool'; tool_call_id = $calls[$i].id; content = $output }
    }
    $first = ConvertFrom-AgentJson -Json $state.messages[-2].content
    $last = ConvertFrom-AgentJson -Json $state.messages[-1].content
    Assert-True ($first.text.Length -gt 0 -and $first.next_start_line -gt 1 -and $last.matches[0].context.Count -eq 11) 'Incomplete mixed results'
    $post = Measure-AgentTurnRequest -State $state -ModelId 'mock' -Tools $toolset
    Assert-True ($post.request_tokens -le $post.input_limit) 'Read crowded out later grep hit'

    # SmallWindowDefaultRead. Capture the two real HTTP bodies, including tool envelopes.
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        if ((ConvertFrom-AgentJson -Json $Body).tools) { $mock.bodies += $Body }
        $choice = if ($mock.bodies.Count -eq 1) {
            @{ finish_reason = 'tool_calls'; message = @{ tool_calls = $mock.calls } }
        }
        else { @{ finish_reason = 'stop'; message = @{ content = 'done' } } }
        @{ choices = @($choice) } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $OutFile -Encoding Ascii
    }
    $script:AgentPermission = 'Ask'
    $path = Join-Path $workspacePath 'lines.txt'
    $content = (@(('x' * 78)) * 300) -join "`n"
    Set-AgentUtf8Content -LiteralPath $path -Value $content
    $first = @{ id = 'a'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"lines.txt"}' } }
    $second = @{ id = 'b'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"lines.txt","start_line":3}' } }
    foreach ($size in 8000, 4000, 8192, 16000, 128000, 8001) {
        $null = Set-AgentContextLimits -WindowSpec $size
        $mock = @{ bodies = @(); calls = @($first) }
        if ($size -eq 8001) { $mock.calls += $second }
        $state = @{ workspace = $workspacePath; messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'Read.' }) }
        $txn = @{}
        Invoke-AgentTurn -State $state -Root $workspacePath -Endpoint 'https://example.invalid' -ModelId 'mock' -Steps 2 -Transaction $txn 6>$null
        Assert-True ($mock.bodies.Count -eq 2 -and $state.messages[-1].content -eq 'done') "Read aborted the turn size=$size requests=$($mock.bodies.Count) last=$($state.messages[-1].role)"
        $wire = ConvertFrom-AgentJson -Json $mock.bodies[1]
        $estimate = Get-AgentRequestEstimatedTokens -Body $mock.bodies[1] -MessageCount $wire.messages.Count
        Assert-True ($estimate + $(if ($size -gt 32768) { 4096 } else { [int]($size / 8) }) -le $size) 'Next POST exceeds context window'
        $pages = @($wire.messages | Where-Object { $_.role -eq 'tool' })
        Assert-True ($pages.Count -eq $mock.calls.Count) 'Missing or synthetic result'
        foreach ($entry in $pages) {
            $page = ConvertFrom-AgentJson -Json $entry.content
            Assert-True ($page.truncated -and $page.next_start_line -gt $page.start_line -and $page.text.Length -gt 0) 'No useful first page'
            if ($size -gt 8192) { Assert-True ($page.end_line -eq 253) 'Large window page changed' }
        }
    }

    $line = ('"\' + [char]0x4e2d + [char]0xd83d + [char]0xde00) * 90
    Set-AgentUtf8Content -LiteralPath $path -Value ($line + "`n" + $line)
    $req = @{ path = 'lines.txt' }
    $joined = ''
    for ($i = 0; $i -lt 20; $i++) {
        $json = Invoke-AgentReadFile -Path $path -Item (Get-Item $path) -Arguments $req -ToolStart (Get-Date) -ResultBudgetBytes 800
        Assert-True ((Get-AgentUtf8TextSize (ConvertTo-Json -InputObject $json -Compress)) -le 800) 'Escaped page too large'
        $page = ConvertFrom-AgentJson -Json $json
        $joined += $page.text
        if (-not $page.truncated) { break }
        if (-not $page.next_start_char) { $joined += "`n" }
        $req.start_line = $page.next_start_line
        $req.start_char = $page.next_start_char
    }
    Assert-True ($joined -ceq ($line + "`n" + $line)) 'Split lines lost data'
}
finally {
    . "$PSScriptRoot\..\helpers\ReliabilityCleanup.ps1"
}
