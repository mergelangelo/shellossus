function Format-E2eQuotedArg {
    param([string]$Value)
    $escaped = ($Value -replace '(\\*)"', '$1$1\"') -replace '(\\*)$', '$1$1'
    return ('"' + $escaped + '"')
}

function Invoke-E2eRunner {
    param(
        [hashtable]$Spec,
        [int]$TimeoutSec = 180
    )
    $specPath = Join-Path $e2eRoot ('spec-' + [guid]::NewGuid().ToString('N') + '.json')
    $runnerPath = Join-Path $e2eRoot ('run-' + [guid]::NewGuid().ToString('N') + '.ps1')
    $stdoutPath = Join-Path $e2eRoot ('out-' + [guid]::NewGuid().ToString('N') + '.log')
    $stderrPath = Join-Path $e2eRoot ('err-' + [guid]::NewGuid().ToString('N') + '.log')

    $specJson = ConvertTo-AsciiJson -Json ($Spec | ConvertTo-Json -Depth 10 -Compress)
    Set-AgentUtf8Content -LiteralPath $specPath -Value $specJson

    $runnerCode = @'
param([string]$SpecFile)
$ErrorActionPreference = 'Stop'
$spec = Get-Content -LiteralPath $SpecFile -Raw -Encoding UTF8 | ConvertFrom-Json
if ($spec.mode -eq 'compact') {
    . $spec.agent_script -LibraryOnly
    $endpoint = ($spec.base_url.TrimEnd('/')) + '/chat/completions'
    $script:RequestTimeoutSec = [int]$spec.timeout_sec
    $script:OutputMode = 'json'
    if ($env:SHELLOSSUS_AUTH_HEADER) { $null = Set-AgentAuthHeader -HeaderSpec $env:SHELLOSSUS_AUTH_HEADER }
    if ($env:SHELLOSSUS_EXTRA_HEADERS) { $null = Set-AgentExtraHeaders -HeadersSpec $env:SHELLOSSUS_EXTRA_HEADERS }
    $state = @{
        session_id = 'live-e2e-compact'
        workspace = $spec.workspace
        model = $spec.model
        messages = @(
            @{ role = 'system'; content = 'You are a concise assistant.' },
            @{ role = 'user'; content = 'Project setup note: Always use port 8443 for the API listener and keep TLS enabled.' },
            @{ role = 'assistant'; content = 'Noted. I will always use port 8443 with TLS enabled.' },
            @{ role = 'user'; content = 'Also log audit events to audit.log in JSON format.' },
            @{ role = 'assistant'; content = 'Understood. Audit events will be written to audit.log as JSON.' },
            @{ role = 'user'; content = 'We finished reviewing the database migration plan.' },
            @{ role = 'assistant'; content = 'Great, ready for the next task.' },
            @{ role = 'user'; content = 'Recent question: what file holds the schema?' },
            @{ role = 'assistant'; content = 'Recent answer: schema.sql.' }
        )
    }
    $didCompact = Invoke-AgentCompact -State $state -Endpoint $endpoint -ModelId $spec.model -ApiKey $env:SHELLOSSUS_API_KEY -KeepRecent 2
    $summaryText = if ($state.messages.Count -ge 2) { [string]$state.messages[1].content } else { '' }
    $lastContent = if ($state.messages.Count -ge 1) { [string]$state.messages[-1].content } else { '' }
    $result = @{
        compacted = [bool]$didCompact
        message_count = $state.messages.Count
        summary = $summaryText
        last_content = $lastContent
    }
    Write-Output (ConvertTo-AsciiJson -Json ($result | ConvertTo-Json -Depth 6 -Compress))
    exit 0
}
$cliArgs = @{
    BaseUrl = [string]$spec.base_url
    Model = [string]$spec.model
    Workspace = [string]$spec.workspace
    ConfigPath = [string]$spec.config_path
    Mode = 'json'
    RequestTimeoutSec = [int]$spec.timeout_sec
}
if ($spec.doctor) {
    $cliArgs['Doctor'] = $true
}
else {
    $cliArgs['NoSession'] = $true
    $cliArgs['Permission'] = [string]$spec.permission
    $cliArgs['Prompt'] = [string]$spec.prompt
    if ($spec.no_tools) { $cliArgs['NoTools'] = $true }
    if ($spec.stream) { $cliArgs['Stream'] = $true }
    if ($spec.max_steps) { $cliArgs['MaxSteps'] = [int]$spec.max_steps }
}
if ($spec.constrained_language) {
    $ExecutionContext.SessionState.LanguageMode = 'ConstrainedLanguage'
}
$global:LASTEXITCODE = 0
& $spec.agent_script @cliArgs
if ($null -ne $LASTEXITCODE) { exit [int]$LASTEXITCODE }
exit 0
'@
    Set-Content -LiteralPath $runnerPath -Value $runnerCode -Encoding Ascii

    $proc = $null
    try {
        $startArgList = if ($env:OS -eq 'Windows_NT') {
            '-NoProfile -File ' + (Format-E2eQuotedArg -Value $runnerPath) + ' -SpecFile ' + (Format-E2eQuotedArg -Value $specPath)
        }
        else {
            $runnerArg = if ($runnerPath -match '[\s"]') { Format-E2eQuotedArg -Value $runnerPath } else { $runnerPath }
            $specArg = if ($specPath -match '[\s"]') { Format-E2eQuotedArg -Value $specPath } else { $specPath }
            @('-NoProfile', '-File', $runnerArg, '-SpecFile', $specArg)
        }
        $proc = Start-Process -FilePath $shellExe -ArgumentList $startArgList -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath -NoNewWindow -PassThru -ErrorAction Stop
        # Touch Handle immediately so Windows PowerShell 5.1 populates ExitCode reliably after exit.
        try { $null = $proc.Handle } catch {}
        $deadline = (Get-Date).AddSeconds($TimeoutSec)
        while (-not $proc.HasExited) {
            if ((Get-Date) -gt $deadline) {
                Stop-Process -InputObject $proc -Force -ErrorAction SilentlyContinue
                throw "Scenario process timed out after ${TimeoutSec}s."
            }
            Start-Sleep -Milliseconds 200
        }
        try { $proc.WaitForExit() } catch {}
        $exitCode = if ($null -ne $proc.ExitCode) { [int]$proc.ExitCode } else { -1 }
        $stdoutText = if (Test-Path -LiteralPath $stdoutPath) { [string](Get-Content -LiteralPath $stdoutPath -Raw -Encoding UTF8 -ErrorAction SilentlyContinue) } else { '' }
        $stderrText = if (Test-Path -LiteralPath $stderrPath) { [string](Get-Content -LiteralPath $stderrPath -Raw -Encoding UTF8 -ErrorAction SilentlyContinue) } else { '' }
        return @{
            exit_code = $exitCode
            stdout = $stdoutText
            stderr = $stderrText
        }
    }
    finally {
        if ($proc -and -not $proc.HasExited) {
            Stop-Process -InputObject $proc -Force -ErrorAction SilentlyContinue
        }
        Remove-Item -LiteralPath $specPath, $runnerPath, $stdoutPath, $stderrPath -Force -ErrorAction SilentlyContinue
    }
}

function ConvertFrom-E2eJsonLines {
    param([AllowEmptyString()][string]$RawText)
    $events = @()
    if (-not $RawText) { return @() }
    foreach ($line in @($RawText -split '\r?\n')) {
        $trimmed = $line.Trim()
        if (-not $trimmed) { continue }
        $events += ($trimmed | ConvertFrom-Json -ErrorAction Stop)
    }
    return @($events)
}

function Assert-NoApiKeyLeak {
    param([AllowEmptyString()][string]$Text, [string]$Secret, [bool]$IsRealSecret)
    if ($IsRealSecret -and $Secret -and $Secret.Length -ge 6 -and $Text -and $Text.Contains($Secret)) {
        throw 'API key leaked into scenario output.'
    }
    if ($Text -and $parsedEffectiveExtraHeaders -and $parsedEffectiveExtraHeaders.Count -gt 0) {
        $redacted = Protect-AgentHeaderSecrets -Text $Text -ApiKey '' -ExtraHeaders $parsedEffectiveExtraHeaders
        if ($redacted -cne $Text) {
            throw 'Secret extra header value leaked into scenario output.'
        }
    }
}
