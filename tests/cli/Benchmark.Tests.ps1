. "$PSScriptRoot\..\TestHelpers.ps1"
$runner = "$PSScriptRoot\..\benchmark.ps1"
$cases = @(& $runner -ListScenarios)
Assert-True ($cases.Count -eq 30 -and @($cases.id | Sort-Object -Unique).Count -eq 30) 'Missing benchmark cases'
$oldKey = $env:SHELLOSSUS_API_KEY
try {
    $env:SHELLOSSUS_API_KEY = 'mock-credential'
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $post = ConvertFrom-AgentJson -Json $Body
        $probe.calls++
        $probe.tools = @($post.tools | ForEach-Object { $_.function.name })
        $choice = @{ finish_reason = 'stop'; message = @{ content = 'done' } }
        if ($probe.calls -eq 1 -and $variant -ne 'no-op') {
            $op = @{ id = 'a'; type = 'function'; function = @{ name = 'edit_file'; arguments = '{"path":"app.ps1","old_text":"-lt","new_text":"-le"}' } }
            $choice = @{ finish_reason = 'tool_calls'; message = @{ tool_calls = @($op) } }
            if ($variant -eq 'extra') {
                $choice.message.tool_calls += @{ id = 'b'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"extra.txt","content":"oops"}' } }
            }
        }
        @{ choices = @($choice); usage = @{ prompt_tokens = 20; completion_tokens = 10 } } |
            ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $OutFile -Encoding Ascii
    }
    foreach ($variant in 'exact', 'no-op', 'extra') {
        $probe = @{ calls = 0 }
        $report = & $runner -Live -CaseId inclusive -Gateway https://example.invalid/v1 -ModelId mock
        $row = $report.results[0]
        Assert-True ($report.total -eq 1 -and $probe.calls -gt 0 -and $probe.tools -notcontains 'run_command' -and $probe.tools -notcontains 'fetch_url') 'Wrong case or tools'
        Assert-True ($row.passed -eq ($variant -eq 'exact')) "Wrong benchmark verdict for $variant ($($row.status))"
        if ($variant -eq 'exact') {
            Assert-True ($row.steps -eq 2 -and $row.calls -eq 1 -and $row.tokens -eq 60 -and $report.pass_percent -eq 100) 'Metrics incorrect'
        }
    }
}
finally { $env:SHELLOSSUS_API_KEY = $oldKey }
