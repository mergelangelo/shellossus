param([switch]$ConstrainedLanguage)
. "$PSScriptRoot\..\helpers\ReliabilitySetup.ps1"
try {
    foreach ($number in 1..201) {
        Set-Content -LiteralPath (Join-Path $workspacePath ("example-{0:D4}.txt" -f $number)) -Value 'test' -Encoding Ascii
    }
    $call = @{ type = 'function'; id = 'find'; function = @{ name = 'find_files'; arguments = '{"path":".","pattern":"*.txt"}' } }
    $raw = Invoke-AgentTool -Root $workspacePath -Call $call
    $local = ConvertFrom-AgentJson -Json $raw
    $history = @(
        @{ role = 'user'; content = 'List files.' }
        @{ role = 'assistant'; tool_calls = @($call) }
        @{ role = 'tool'; tool_call_id = 'find'; content = $raw }
    )
    $messages = @(ConvertTo-AgentApiMessages -Messages $history)
    $wire = ConvertFrom-AgentJson -Json $messages[-1].content
    Assert-True ($local.files.Count -eq 200 -and $local.matches.Count -eq 200 -and $history[-1].content -ceq $raw) 'Local find result changed'
    Assert-True ($null -eq $wire.files -and $wire.matches.Count -eq 200 -and $messages[-1].content.Length -lt $raw.Length * 0.6) 'Duplicate list sent to API'
    Assert-True ($wire.truncated -and $wire.next_file_offset -eq 200 -and $wire.matches[-1].path -ceq 'example-0200.txt') 'Projection lost continuation'
    $measured = @{ messages = $history; last_prompt_tokens = 3000; last_prompt_chars = (Get-AgentHistoryStats @{ messages = @($history[0..1]) }).chars }
    $expectedUsage = 3000 + [int](($messages[-1].content.Length + 3) / 4)
    $estimate = Measure-AgentTurnRequest -State $measured -ModelId 'mock' -Tools @()
    Assert-True ($estimate.request_tokens -eq $expectedUsage) 'Server usage counted duplicate local find results'
    $call.function.name = 'read_file'
    Assert-True (@(ConvertTo-AgentApiMessages -Messages $history)[-1].content -ceq $raw) 'Unrelated tool result changed'
    $call.function.name = 'find_files'
    foreach ($content in '{"files":["a"],"matches":["b"]}', '{"files":[]}', 'invalid') {
        $history[-1].content = $content
        Assert-True (@(ConvertTo-AgentApiMessages -Messages $history)[-1].content -ceq $content) 'Rewrote historical result'
    }
}
finally {
    . "$PSScriptRoot\..\helpers\ReliabilityCleanup.ps1"
}
