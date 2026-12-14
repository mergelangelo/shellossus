. "$PSScriptRoot\..\TestHelpers.ps1"
$fixture = New-TestEnvironment
$oldKey = $env:SHELLOSSUS_API_KEY
try {
    $env:SHELLOSSUS_API_KEY = 'mock-credential'
    $note = Join-Path $fixture.Workspace 'test.txt'
    $probe = @{
        at = 0; requests = 0
        commands = @('/checkpoint start', 'First', 'Second', '/usage', '/changes', '/diff', '/diff all', '/checkpoint list', '/restore start', '/undo', 'Third', 'Fourth', '/u 2', '/exit')
    }
    function Read-Host {
        if ($probe.at -ge $probe.commands.Count) { throw 'Unexpected prompt' }
        $command = $probe.commands[$probe.at]
        $probe.at++
        if ($command -eq '/undo') { $probe.restored = -not (Test-Path $note) }
        return $command
    }
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $probe.requests++
        $choice = @{ finish_reason = 'stop'; message = @{ content = 'done' } }
        if ($probe.requests % 2 -eq 1) {
            $arg = @{ path = 'test.txt'; content = "step-$($probe.requests)"; overwrite = $true }
            $op = @{ id = 'a'; type = 'function'; function = @{ name = 'write_file'; arguments = ($arg | ConvertTo-Json -Compress) } }
            $choice = @{ finish_reason = 'tool_calls'; message = @{ tool_calls = @($op) } }
        }
        @{ choices = @($choice); usage = @{ prompt_tokens = 20; completion_tokens = 10 } } |
            ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $OutFile -Encoding Ascii
    }
    $options = @{
        Workspace = $fixture.Workspace; BaseUrl = 'https://example.invalid/v1'; Model = 'mock'
        NoSession = $true; ConfigPath = $script:AgentConfigPath; Stream = $false
        NoSkills = $true; NoContextFiles = $true; Permission = 'AutoEdit'; NoColor = $true
    }
    $output = @(& "$PSScriptRoot\..\..\shellossus.ps1" @options 6>&1) -join "`n"
    Assert-True ($probe.requests -eq 8 -and $probe.restored -and -not (Test-Path $note)) 'REPL restore or multi-undo failed'
    Assert-True ($output -match 'in=80 out=40 total=120' -and $output -match 'start \(2 turns back\)' -and $output -match 'Nothing to undo') 'Missing usage or checkpoint output'
    Assert-True ($output -match 'created  test.txt' -and $output -match 'DIFF modified') 'Missing journal previews'
}
finally {
    $env:SHELLOSSUS_API_KEY = $oldKey
    Remove-TestEnvironment -Env $fixture
}
