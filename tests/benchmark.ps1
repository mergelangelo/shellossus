# Opt-in model evaluation. Never execute code returned by a model.
param(
    [switch]$ListScenarios,
    [switch]$Live,
    [string]$CaseId = '*',
    [string]$Gateway = $env:SHELLOSSUS_BASE_URL,
    [string]$ModelId = $env:SHELLOSSUS_MODEL
)
$ErrorActionPreference = 'Stop'

function New-BenchmarkCase {
    param([string]$Id, [string]$Task, $Before, $After)
    if ($Before -is [string]) { $Before = @{ 'app.ps1' = $Before } }
    if ($After -is [string]) { $After = @{ 'app.ps1' = $After } }
    return @{ id = $Id; task = $Task; before = $Before; after = $After }
}

$cases = @(
    New-BenchmarkCase inclusive 'Include the upper limit in the comparison.' '$n -lt $limit' '$n -le $limit'
    New-BenchmarkCase strict 'Make the lower bound exclusive.' '$x -ge 5' '$x -gt 5'
    New-BenchmarkCase case 'Require a case-sensitive equality comparison.' '$name -eq "abc"' '$name -ceq "abc"'
    New-BenchmarkCase match 'Make the regex comparison case-sensitive.' '$name -match "^A"' '$name -cmatch "^A"'
    New-BenchmarkCase null 'Move $null to the left of the comparison.' '$rows -ne $null' '$null -ne $rows'
    New-BenchmarkCase last 'Return the last element using a negative index.' 'return $rows[0]' 'return $rows[-1]'
    New-BenchmarkCase join 'Change only the separator to a semicolon.' '$names -join ","' '$names -join ";"'
    New-BenchmarkCase range 'Produce exactly 10 numbers starting at zero.' '0..10' '0..9'
    New-BenchmarkCase filter 'Filter to enabled items by removing negation.' '$rows | Where-Object { -not $_.Enabled }' '$rows | Where-Object { $_.Enabled }'
    New-BenchmarkCase sort 'Append the descending switch to the sort.' 'Sort-Object Size' 'Sort-Object Size -Descending'
    New-BenchmarkCase count 'Wrap the command in an array expression before counting.' '(Get-Item *).Count' '@(Get-Item *).Count'
    New-BenchmarkCase literal 'Use the literal path parameter for the read.' 'Get-Content -Path $path' 'Get-Content -LiteralPath $path'
    New-BenchmarkCase encoding 'Append explicit UTF8 encoding to the file read.' 'Get-Content $p' 'Get-Content $p -Encoding UTF8'
    New-BenchmarkCase raw 'Read the file as one string by appending the appropriate switch.' 'Get-Content $file' 'Get-Content $file -Raw'
    New-BenchmarkCase json 'Raise JSON serialization depth to 12.' '$v | ConvertTo-Json -Depth 2' '$v | ConvertTo-Json -Depth 12'
    New-BenchmarkCase failfast 'Set the error action to Stop.' '$ErrorActionPreference = "Continue"' '$ErrorActionPreference = "Stop"'
    New-BenchmarkCase type 'Change the function argument type to long.' 'param([int]$bytes)' 'param([long]$bytes)'
    New-BenchmarkCase cast 'Cast the right operand to int with a prefix cast.' '$n + $text' '$n + [int]$text'
    New-BenchmarkCase swap 'Swap the two output variables.' 'return $a, $b' 'return $b, $a'
    New-BenchmarkCase dedupe 'Append the unique switch to the sort.' '$a | Sort-Object' '$a | Sort-Object -Unique'
    New-BenchmarkCase timeout 'Double only the timeout in settings.ini.' @{ 'settings.ini' = "timeout=30`nretry=3" } @{ 'settings.ini' = "timeout=60`nretry=3" }
    New-BenchmarkCase retry 'Set retry to 4 in production only.' @{ 'prod.ini' = 'retry=2'; 'dev.ini' = 'retry=1' } @{ 'prod.ini' = 'retry=4'; 'dev.ini' = 'retry=1' }
    New-BenchmarkCase rename 'Rename the public function Get-A to Get-B and update its caller.' @{ 'lib.ps1' = 'function Get-A { 1 }'; 'app.ps1' = 'Get-A' } @{ 'lib.ps1' = 'function Get-B { 1 }'; 'app.ps1' = 'Get-B' }
    New-BenchmarkCase version 'Sync the version in README.md to version.txt.' @{ 'README.md' = 'Version 1.0'; 'version.txt' = '1.2' } @{ 'README.md' = 'Version 1.2'; 'version.txt' = '1.2' }
    New-BenchmarkCase move 'Rename notes.txt to NOTES.md.' @{ 'notes.txt' = '# Notes' } @{ 'NOTES.md' = '# Notes' }
    New-BenchmarkCase remove 'Remove the obsolete duplicate old.ps1.' @{ 'old.ps1' = 'return 1'; 'new.ps1' = 'return 1' } @{ 'new.ps1' = 'return 1' }
    New-BenchmarkCase extract 'Extract the function to lib.ps1 and replace its line with . ./lib.ps1' @{ 'app.ps1' = "function Get-N { 5 }`nGet-N" } @{ 'lib.ps1' = 'function Get-N { 5 }'; 'app.ps1' = ". ./lib.ps1`nGet-N" }
    New-BenchmarkCase docs 'Create README.md containing only a level-one heading with the project name from name.txt.' @{ 'name.txt' = 'Example' } @{ 'name.txt' = 'Example'; 'README.md' = '# Example' }
    New-BenchmarkCase order 'Sort the file list alphabetically, one item per line.' @{ 'list.txt' = "cat`nant`nbat" } @{ 'list.txt' = "ant`nbat`ncat" }
    New-BenchmarkCase cleanup 'Remove only the duplicate middle line from config.txt.' @{ 'config.txt' = "x=1`nx=1`ny=2" } @{ 'config.txt' = "x=1`ny=2" }
)
$selected = @($cases | Where-Object { $_.id -like $CaseId })
if (-not $selected.Count) { throw 'No matching benchmark cases.' }
if ($ListScenarios -or -not $Live) {
    foreach ($case in $selected) { @{ id = $case.id; task = $case.task } }
    return
}
if (-not $Gateway -or -not $ModelId -or -not $env:SHELLOSSUS_API_KEY) {
    throw 'Set Gateway, ModelId and SHELLOSSUS_API_KEY before running live cases.'
}
. "$PSScriptRoot\TestHelpers.ps1"

function Test-BenchmarkWorkspace {
    param([string]$Root, $Expected)
    $items = @(Get-ChildItem -LiteralPath $Root -Force)
    if ($items.Count -ne $Expected.Count) { return $false }
    foreach ($item in $items) {
        if ($item.PSIsContainer -or ($item.Attributes -band 1024) -or $item.Name -cnotin $Expected.Keys) { return $false }
        $actual = [string](Get-Content -LiteralPath $item.FullName -Raw -Encoding UTF8)
        if (($actual -replace "`r`n", "`n" -creplace "`n\z", '') -cne $Expected[$item.Name]) { return $false }
    }
    return $true
}

$results = @(foreach ($case in $selected) {
    $fixture = New-TestEnvironment
    try {
        $root = $fixture.Workspace
        foreach ($name in $case.before.Keys) {
            Set-AgentUtf8Content -LiteralPath (Join-Path $root $name) -Value $case.before[$name]
        }
        $options = @{
            Workspace = $root; ConfigPath = $script:AgentConfigPath; Model = $ModelId; BaseUrl = $Gateway
            NoSession = $true; NoContextFiles = $true; NoPromptTemplates = $true; NoSkills = $true
            Mode = 'json'; Stream = $false; MaxSteps = 10; Permission = 'AutoEdit'; LiteralPrompt = $true
            Tools = 'list_files,find_files,grep_files,read_file,edit_file,write_file,move_file,delete_file'
            Prompt = $case.task + ' Apply the minimal edit in the workspace. Preserve all unrelated text, spacing and files. Default target is app.ps1.'
        }
        $row = @{ id = $case.id; steps = 0; calls = 0; tool_errors = 0; tokens = $null; status = 'error' }
        $start = Get-Date
        try {
            & "$PSScriptRoot\..\shellossus.ps1" @options 6>&1 | ForEach-Object {
                $eventData = ConvertFrom-AgentJson -Json ([string]$_)
                switch ($eventData.type) {
                    'turn_start' { $row.steps++ }
                    'tool_execution_start' { $row.calls++ }
                    'tool_execution_end' {
                        $toolResult = ConvertFrom-AgentJson -Json $eventData.result
                        if ($toolResult.error -or $toolResult.status -eq 'cancelled') { $row.tool_errors++ }
                    }
                    'turn_end' {
                        $row.status = $eventData.status
                        $total = [long]$eventData.usage_input_tokens + [long]$eventData.usage_output_tokens
                        if ($total -gt 0) { $row.tokens = $total }
                    }
                }
            }
        }
        catch { $row.status = 'error' }
        $row.elapsed_ms = [long](((Get-Date) - $start).TotalMilliseconds)
        $row.passed = $row.status -eq 'completed' -and (Test-BenchmarkWorkspace $root $case.after)
        $row
    }
    finally { Remove-TestEnvironment -Env $fixture }
})
$passed = @($results | Where-Object { $_.passed }).Count
@{
    model = $ModelId; total = $results.Count; passed = $passed
    pass_percent = (100.0 * $passed / $results.Count)
    results = $results
}
