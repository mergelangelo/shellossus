param([switch]$ConstrainedLanguage)
. "$PSScriptRoot\..\helpers\ReliabilitySetup.ps1"
try {
    # SmallWindowSearchContinuation. Include nonmatching candidates before and between hits.
    foreach ($n in 1..201) {
        $leaf = ("entry-{0:D3}-" -f $n) + ('y' * 40) + '.txt'
        Set-Content -LiteralPath (Join-Path $workspacePath $leaf) -Value "needle one`nspacer`nneedle two" -Encoding Ascii
    }
    foreach ($leaf in 'aaa.log', 'entry-050-b.log', '.env') {
        Set-Content -LiteralPath (Join-Path $workspacePath $leaf) -Value 'unrelated' -Encoding Ascii
    }
    $null = Set-AgentContextLimits -WindowSpec 8000
    foreach ($name in 'find_files', 'grep_files') {
        $keys = @()
        $req = @{ path = '.'; pattern = $(if ($name -eq 'find_files') { '*.txt' } else { 'needle' }); file_offset = 0 }
        if ($name -eq 'grep_files') { $req.literal = $true }
        $all = @{} + $req
        $all.limit = 500
        $unpaged = @{ id = 'all'; type = 'function'; function = @{ name = $name; arguments = ($all | ConvertTo-Json -Compress) } }
        $baseline = ConvertFrom-AgentJson -Json (Invoke-AgentTool -Root $workspacePath -Call $unpaged)
        $expected = @(foreach ($hit in $baseline.matches) { "$($hit.path)|$($hit.line_number)" })
        Assert-True ($expected.Count -eq $(if ($name -eq 'grep_files') { 402 } else { 201 })) 'Fixture incomplete'
        $reduced = $false
        for ($i = 0; $i -lt 20; $i++) {
            $call = @{ id = 'search'; type = 'function'; function = @{ name = $name; arguments = ($req | ConvertTo-Json -Compress) } }
            $state = @{ messages = @(@{ role = 'user'; content = 'Find.' }, @{ role = 'assistant'; tool_calls = @($call) }) }
            $toolset = @(Get-AgentTools)
            $budget = Get-AgentResultBudgetBytes -State $state -ModelId 'mock' -Tools $toolset -Calls @($call) -Index 0
            $raw = Invoke-AgentTool -Root $workspacePath -Call $call -ResultBudgetBytes $budget
            $page = ConvertFrom-AgentJson -Json $raw
            Assert-True (-not $page.error -and $page.matches.Count -gt 0) "Empty search page $name ($($page.error))"
            $state.messages += @{ role = 'tool'; tool_call_id = 'search'; content = $raw }
            $post = Measure-AgentTurnRequest -State $state -ModelId 'mock' -Tools $toolset
            Assert-True ($post.request_tokens -le $post.input_limit) "Oversized $name response"
            if ($name -eq 'find_files') {
                Assert-True ($page.files.Count -eq $page.matches.Count -and $page.count -eq $page.matches.Count) 'Mismatched local arrays'
            }
            foreach ($hit in $page.matches) { $keys += "$($hit.path)|$($hit.line_number)" }
            if (-not $page.truncated) { break }
            if ($page.truncation_reason -eq 'context_budget') { $reduced = $true }
            Assert-True ($page.next_file_offset -gt $req.file_offset -or $page.next_start_line -gt $req.start_line) 'Stalled search cursor'
            $req.file_offset = $page.next_file_offset
            if ($name -eq 'grep_files') { $req.start_line = $page.next_start_line }
        }
        Assert-True ($reduced -and ($keys -join ',') -ceq ($expected -join ',')) "Missing or repeated hits for $name ($($keys.Count))"
    }
}
finally {
    . "$PSScriptRoot\..\helpers\ReliabilityCleanup.ps1"
}
