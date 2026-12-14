$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\TestHelpers.ps1"

$envData = New-TestEnvironment
$testRoot = $envData.TestRoot
$workspacePath = $envData.Workspace

try {
    Set-Content -LiteralPath (Join-Path $workspacePath 'hello.txt') -Value 'hello' -Encoding UTF8
    # Task 11 (Stage C): -AuthHeader, -MaxTokens, -Temperature, and SHELLOSSUS_EXTRA_HEADERS propagate across turns and background workers.
    $savedGwAuth = $script:AuthHeaderName
    $savedGwMax = $script:MaxOutputTokens
    $savedGwTemp = $script:ModelTemperature
    $savedGwExtra = $script:ExtraHttpHeaders
    $savedGwMode = $script:OutputMode
    $script:gwSeenHeaders = $null
    $script:gwSeenPayload = $null
    $script:gwWorkerAuthEnv = ''
    $script:gwWorkerExtraEnv = ''
    try {
        $script:OutputMode = 'json'
        $null = Set-AgentAuthHeader -HeaderSpec 'api-key'
        $null = Set-AgentMaxTokens -MaxTokensSpec '2048'
        $null = Set-AgentTemperature -TemperatureSpec '0.35'
        $null = Set-AgentExtraHeaders -HeadersSpec '{"X-Title":"shellossus","HTTP-Referer":"https://docs.example.com","X-Proxy-Token":"gw-secret-token-77"}'
        & {
            function Invoke-WebRequest {
                param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
                $script:gwSeenHeaders = $Headers
                $script:gwSeenPayload = $Body | ConvertFrom-Json
                $ok = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'gw-ok' } }) } | ConvertTo-Json -Depth 8 -Compress
                Set-Content -LiteralPath $OutFile -Value $ok -Encoding UTF8 -NoNewline
            }
            $gwState = @{
                session_id = 't11-gw-turn'
                workspace = $workspacePath
                model = 'azure-deploy'
                messages = @(
                    @{ role = 'system'; content = 'sys' },
                    @{ role = 'user'; content = 'ping' }
                )
            }
            Invoke-AgentTurn -State $gwState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'azure-deploy' -ApiKey 'az-secret-123' -Root $workspacePath -Steps 2
            Assert-True ($gwState.messages[-1].content -ceq 'gw-ok') 'Gateway turn did not complete.'
            Assert-True ((-not $script:gwSeenHeaders.ContainsKey('Authorization')) -and ($script:gwSeenHeaders['api-key'] -ceq 'az-secret-123') -and ($script:gwSeenHeaders['X-Title'] -ceq 'shellossus') -and ($script:gwSeenHeaders['HTTP-Referer'] -ceq 'https://docs.example.com')) 'Invoke-AgentTurn did not send custom AuthHeader and ExtraHeaders.'
            Assert-True ([int]$script:gwSeenPayload.max_tokens -eq 2048 -and [double]$script:gwSeenPayload.temperature -eq 0.35) "Invoke-AgentTurn did not send max_tokens/temperature: $($script:gwSeenPayload | ConvertTo-Json -Compress)"

            # Unset max_tokens/temperature must be omitted from JSON request body.
            $null = Set-AgentMaxTokens -MaxTokensSpec ''
            $null = Set-AgentTemperature -TemperatureSpec ''
            $gwState2 = @{
                session_id = 't11-gw-default'
                workspace = $workspacePath
                model = 'azure-deploy'
                messages = @(
                    @{ role = 'system'; content = 'sys' },
                    @{ role = 'user'; content = 'ping2' }
                )
            }
            Invoke-AgentTurn -State $gwState2 -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'azure-deploy' -ApiKey 'az-secret-123' -Root $workspacePath -Steps 2
            $pNames2 = @(Get-ObjectPropertyNames -InputObject $script:gwSeenPayload)
            Assert-True (($pNames2 -notcontains 'max_tokens') -and ($pNames2 -notcontains 'temperature')) 'Unset max_tokens/temperature were still emitted in request payload.'
        }

        # Background HTTP worker receives SHELLOSSUS_HTTP_AUTH_HEADER and SHELLOSSUS_HTTP_EXTRA_HEADERS and redacts proxy secret on error.
        & {
            function Start-Process {
                param($FilePath, $ArgumentList, $RedirectStandardOutput, $RedirectStandardError, [switch]$NoNewWindow, [switch]$PassThru, $ErrorAction)
                $script:gwWorkerAuthEnv = [string]$env:SHELLOSSUS_HTTP_AUTH_HEADER
                $script:gwWorkerExtraEnv = [string]$env:SHELLOSSUS_HTTP_EXTRA_HEADERS
                Set-AgentUtf8Content -LiteralPath $env:SHELLOSSUS_HTTP_ERR -Value 'Gateway error echoing gw-secret-token-77 and az-secret-123'
                return @{ HasExited = $true; Id = 0; ExitCode = 1 }
            }
            $gwTmpOut = New-AgentTempFile
            $gwErrMsg = ''
            try {
                Invoke-AgentHttpRequest -Uri 'https://example.invalid/v1/chat/completions' -ApiKey 'az-secret-123' -Body '{}' -OutFile $gwTmpOut.FullName -ForceBackgroundWorker
            }
            catch { $gwErrMsg = [string]$_.Exception.Message }
            finally { Remove-Item -LiteralPath $gwTmpOut.FullName -Force -ErrorAction SilentlyContinue }
            Assert-True ($script:gwWorkerAuthEnv -ceq 'api-key' -and $script:gwWorkerExtraEnv.Contains('X-Title')) "HTTP worker did not receive gateway header env vars: auth='$($script:gwWorkerAuthEnv)' extra='$($script:gwWorkerExtraEnv)'"
            Assert-True (($gwErrMsg -notlike '*gw-secret-token-77*') -and ($gwErrMsg -notlike '*az-secret-123*') -and $gwErrMsg.Contains('[redacted]')) "HTTP worker error leaked API key or proxy secret: $gwErrMsg"
        }

        # Regression (I12): parallel subagent passes explicit clear sentinels when parent cleared MaxTokens/Temperature/ExtraHeaders and redacts stderr secrets.
        & {
            $null = Set-AgentMaxTokens -MaxTokensSpec ''
            $null = Set-AgentTemperature -TemperatureSpec ''
            $null = Set-AgentExtraHeaders -HeadersSpec ''
            $script:gwSubClearMax = ''
            $script:gwSubClearTemp = ''
            $script:gwSubClearExtra = ''
            function Start-Process {
                param($FilePath, $ArgumentList, $WorkingDirectory, $RedirectStandardOutput, $RedirectStandardError, [switch]$NoNewWindow, [switch]$PassThru, $ErrorAction)
                $script:gwSubClearMax = [string]$env:SHELLOSSUS_SUB_MAX_TOKENS
                $script:gwSubClearTemp = [string]$env:SHELLOSSUS_SUB_TEMPERATURE
                $script:gwSubClearExtra = [string]$env:SHELLOSSUS_EXTRA_HEADERS
                Set-AgentUtf8Content -LiteralPath $RedirectStandardError -Value 'Subagent stderr leaked az-secret-123'
                return @{ HasExited = $true; Id = 0; ExitCode = 1 }
            }
            $subClearRes = @(Invoke-ParallelSubagentProcesses -Root $workspacePath -Tasks @(@{ role = 'recon'; prompt = 'check' }) -MaxSteps 2 -ApiKey 'az-secret-123')
            Assert-True ($script:gwSubClearMax -ceq '__CLEAR__' -and $script:gwSubClearTemp -ceq '__CLEAR__' -and $script:gwSubClearExtra -ceq '{}') "Parallel subagent did not propagate cleared gateway/gen overrides: max='$($script:gwSubClearMax)' temp='$($script:gwSubClearTemp)' extra='$($script:gwSubClearExtra)'"
            Assert-True ($subClearRes.Count -eq 1 -and ([string]$subClearRes[0].output -notlike '*az-secret-123*') -and ([string]$subClearRes[0].output).Contains('[redacted]')) "Parallel subagent stderr leaked API key: $($subClearRes[0].output)"
        }
    }
    finally {
        $script:AuthHeaderName = $savedGwAuth
        $script:MaxOutputTokens = $savedGwMax
        $script:ModelTemperature = $savedGwTemp
        $script:ExtraHttpHeaders = $savedGwExtra
        $script:OutputMode = $savedGwMode
        Remove-Variable -Name gwSeenHeaders, gwSeenPayload, gwWorkerAuthEnv, gwWorkerExtraEnv, gwSubClearMax, gwSubClearTemp, gwSubClearExtra -Scope Script -ErrorAction SilentlyContinue
    }

    # Task 9 (Stage C): live incremental TUI streaming in -Stream mode with fail-closed rollback and untouched -Mode json.
    & {
        $savedLsStream = $script:StreamRequests
        $savedLsMode = $script:OutputMode
        $savedLsHideSpin = $script:HideSpinner
        $savedLsShowReas = $script:ShowReasoning
        $script:lsCaptured = @()
        try {
            $script:StreamRequests = $true
            $script:OutputMode = 'text'
            $script:HideSpinner = $false
            $script:ShowReasoning = 'full'

            & {
                function Write-Host {
                    param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $Separator, $ForegroundColor, $BackgroundColor)
                    $script:lsCaptured += (($Object | ForEach-Object { [string]$_ }) -join ' ')
                }

                # 1. Incremental SSE file stepping: reasoning (full) -> content -> reasoning -> content, ANSI sanitization, partial line wait, close.
                $lsFile = New-AgentTempFile
                try {
                    $lsState = New-AgentLiveStreamState
                    $chunk1 = "data: {""choices"":[{""index"":0,""delta"":{""reasoning_content"":""Think step 1""}}]}`n`n"
                    Set-Content -LiteralPath $lsFile.FullName -Value $chunk1 -Encoding UTF8 -NoNewline
                    $emitted1 = Step-AgentLiveStreamFile -Path $lsFile.FullName -State $lsState -ShowReasoning 'full'
                    Assert-True ($emitted1 -and $lsState.streamed_reasoning -and (-not $lsState.streamed_content) -and $lsState.active_section -eq 'reasoning') 'Step 1 did not stream reasoning delta incrementally.'

                    # Compact reasoning mode defers reasoning to Write-AgentReasoning instead of live-streaming it.
                    $compactState = New-AgentLiveStreamState
                    $compactEmitted = Step-AgentLiveStreamFile -Path $lsFile.FullName -State $compactState -ShowReasoning 'compact'
                    Assert-True ((-not $compactEmitted) -and (-not $compactState.streamed_reasoning)) 'Compact reasoning mode should not live-stream reasoning.'

                    # Append content delta 1 (with JSON-escaped ESC sequence) + incomplete trailing line (no newline yet).
                    $escChar = [string][char]27
                    $chunk2 = $chunk1 + "data: {""choices"":[{""index"":0,""delta"":{""content"":""Hello \u001b[31mworld""}}]}`n`ndata: {""choices"":[{""delta"":{""con"
                    Set-Content -LiteralPath $lsFile.FullName -Value $chunk2 -Encoding UTF8 -NoNewline
                    $emitted2 = Step-AgentLiveStreamFile -Path $lsFile.FullName -State $lsState -ShowReasoning 'full'
                    Assert-True ($emitted2 -and $lsState.streamed_content -and $lsState.active_section -eq 'content') 'Step 2 did not switch from reasoning to content cleanly.'

                    # Switch content -> reasoning -> content + [DONE].
                    $chunk3 = $chunk2 + "tent"":""\nline2""}}]}`n`ndata: {""choices"":[{""index"":0,""delta"":{""reasoning_content"":""Think step 2""}}]}`n`ndata: {""choices"":[{""index"":0,""delta"":{""content"":""Final""},""finish_reason"":""stop""}]}`n`ndata: [DONE]`n`n"
                    Set-Content -LiteralPath $lsFile.FullName -Value $chunk3 -Encoding UTF8 -NoNewline
                    $emitted3 = Step-AgentLiveStreamFile -Path $lsFile.FullName -State $lsState -ShowReasoning 'full' -Final
                    Close-AgentLiveStream -State $lsState
                    $joinedOut = $script:lsCaptured -join ''
                    $plainOut = Strip-AnsiCodes -Text $joinedOut
                    Assert-True ($emitted3 -and $lsState.active_section -eq 'none' -and $plainOut.Contains('[reasoning]') -and $plainOut.Contains('Think step 1') -and $plainOut.Contains('Think step 2') -and $plainOut.Contains('Shellossus') -and $plainOut.Contains('Hello ?[31mworld') -and $plainOut.Contains('line2') -and $plainOut.Contains('Final')) "Live stream TUI output missing expected incremental chunks: $plainOut"
                    Assert-True (-not $joinedOut.Contains("$escChar[31mworld")) 'Live stream did not sanitize injected ANSI escape sequence.'
                }
                finally {
                    Remove-Item -LiteralPath $lsFile.FullName -Force -ErrorAction SilentlyContinue
                }

                # 2. Regression (I10): when worker exits without any mid-flight streamed output (e.g. PS 5.1 exclusive lock), skip -Final so Write-AgentReply renders rich Markdown.
                $script:lsCaptured = @()
                $lsLockedFile = New-AgentTempFile
                try {
                    Set-Content -LiteralPath $lsLockedFile.FullName -Value ("data: {""choices"":[{""index"":0,""delta"":{""content"":""LockedStreamReply""},""finish_reason"":""stop""}]}`n`ndata: [DONE]`n`n") -Encoding UTF8 -NoNewline
                    $exitedProc = [pscustomobject]@{ HasExited = $true; Id = 0; ExitCode = 0 }
                    $script:LastHttpStreamedContent = $false
                    Wait-AgentProcessWithSpinner -Process $exitedProc -StatusLabel 'Waiting' -TimeoutSec 5 -PollMs 10 -ResponsePath $lsLockedFile.FullName -LiveStream
                    Assert-True (-not $script:LastHttpStreamedContent) 'Post-exit -Final should be skipped when no mid-flight output was streamed.'
                }
                finally {
                    Remove-Item -LiteralPath $lsLockedFile.FullName -Force -ErrorAction SilentlyContinue
                }

                # 3. Regression (C4 + C6): real Invoke-AgentTurn with incomplete live-streamed SSE fails closed with rollback notice, leaves State.messages untouched, and truncates stale OutFile before each request.
                $script:lsCaptured = @()
                $lsFixtureFile = New-AgentTempFile
                try {
                    $badSsePartial = "data: {""choices"":[{""index"":0,""delta"":{""content"":""Partial unverified answer""}}]}`n`n"
                    Set-Content -LiteralPath $lsFixtureFile.FullName -Value $badSsePartial -Encoding UTF8 -NoNewline
                    $script:lsMockSrcPath = $lsFixtureFile.FullName
                    $script:lsTruncSeenEmpty = $false
                    function Start-Process {
                        param($FilePath, $ArgumentList, $RedirectStandardOutput, $RedirectStandardError, [switch]$NoNewWindow, [switch]$PassThru, $ErrorAction)
                        $preLen = (Get-Item -LiteralPath $env:SHELLOSSUS_HTTP_OUT -Force).Length
                        if ($preLen -eq 0) { $script:lsTruncSeenEmpty = $true }
                        Copy-Item -LiteralPath $script:lsMockSrcPath -Destination $env:SHELLOSSUS_HTTP_OUT -Force
                        # Simulate one live poll tick while running so Wait-AgentProcessWithSpinner streams the partial chunk before exit.
                        $mockProc = [pscustomobject]@{ _polls = 0; Id = 0; ExitCode = 0 }
                        $mockProc | Add-Member -MemberType ScriptProperty -Name HasExited -Value {
                            $this._polls++
                            return ($this._polls -gt 2)
                        }
                        return $mockProc
                    }
                    # Verify stale OutFile truncation before spawning worker (C4).
                    $staleOut = New-AgentTempFile
                    try {
                        Set-Content -LiteralPath $staleOut.FullName -Value 'STALE_ATTEMPT_0_DATA' -Encoding UTF8 -NoNewline
                        Invoke-AgentHttpRequest -Uri 'https://example.invalid/v1/chat/completions' -ApiKey 'k' -Body '{}' -OutFile $staleOut.FullName -ForceBackgroundWorker -LiveStream
                        Assert-True $script:lsTruncSeenEmpty 'Invoke-AgentHttpRequest did not truncate stale OutFile before starting request.'
                    }
                    finally {
                        Remove-Item -LiteralPath $staleOut.FullName -Force -ErrorAction SilentlyContinue
                    }

                    # Run real Invoke-AgentTurn (via ForceBackgroundWorker path: no Invoke-WebRequest function override active).
                    $script:lsCaptured = @()
                    $lsBadState = @{
                        session_id = 't9-incomplete'
                        workspace = $workspacePath
                        model = 'test-model'
                        messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'hi' })
                    }
                    $lsBadThrew = $false
                    try {
                        Invoke-AgentTurn -State $lsBadState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'k' -Root $workspacePath -Steps 2
                    }
                    catch {
                        $lsBadThrew = $true
                    }
                    $badOutPlain = Strip-AnsiCodes -Text ($script:lsCaptured -join "`n")
                    Assert-True ($lsBadThrew -and $lsBadState.messages.Count -eq 2 -and $badOutPlain.Contains('Partial unverified answer') -and $badOutPlain.Contains('[stream rolled back]')) "Incomplete live stream turn did not fail closed with rollback notice and untouched state: $badOutPlain"
                }
                finally {
                    Remove-Item -LiteralPath $lsFixtureFile.FullName -Force -ErrorAction SilentlyContinue
                    Remove-Variable -Name lsMockSrcPath, lsTruncSeenEmpty -Scope Script -ErrorAction SilentlyContinue
                }

                # 4. Completed live stream in Invoke-AgentTurn does not print duplicate reply card, and -Mode json never prints TUI stream framing.
                $script:lsCaptured = @()
                $script:lsCompleteBody = "data: {""choices"":[{""index"":0,""delta"":{""content"":""UniqueStreamToken99""},""finish_reason"":""stop""}]}`n`ndata: [DONE]`n`n"
                function Invoke-AgentHttpRequest {
                    param([string]$Uri, [string]$ApiKey, [string]$Body, [string]$OutFile, [int]$TimeoutSec, [string]$StatusLabel, [switch]$ForceBackgroundWorker, [switch]$LiveStream)
                    Set-Content -LiteralPath $OutFile -Value $script:lsCompleteBody -Encoding UTF8 -NoNewline
                    $script:LastHttpStreamedContent = $false
                    $script:LastHttpStreamedReasoning = $false
                    if ($LiveStream -and $script:StreamRequests -and $script:OutputMode -ne 'json') {
                        $st = New-AgentLiveStreamState
                        $null = Step-AgentLiveStreamFile -Path $OutFile -State $st -ShowReasoning $script:ShowReasoning -Final
                        Close-AgentLiveStream -State $st
                        $script:LastHttpStreamedContent = [bool]$st.streamed_content
                        $script:LastHttpStreamedReasoning = [bool]$st.streamed_reasoning
                    }
                }
                $lsGoodState = @{
                    session_id = 't9-good'
                    workspace = $workspacePath
                    model = 'test-model'
                    messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'hello' })
                }
                Invoke-AgentTurn -State $lsGoodState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'k' -Root $workspacePath -Steps 2
                $goodJoined = Strip-AnsiCodes -Text ($script:lsCaptured -join '')
                $tokenMatches = ([regex]::Matches($goodJoined, 'UniqueStreamToken99')).Count
                Assert-True ($lsGoodState.messages[-1].content -ceq 'UniqueStreamToken99' -and $tokenMatches -eq 1) "Live-streamed turn duplicated or omitted reply (count=$tokenMatches): $goodJoined"

                $script:lsCaptured = @()
                $script:OutputMode = 'json'
                $lsJsonState = @{
                    session_id = 't9-json'
                    workspace = $workspacePath
                    model = 'test-model'
                    messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'hello json' })
                }
                Invoke-AgentTurn -State $lsJsonState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'k' -Root $workspacePath -Steps 2
                foreach ($jLine in $script:lsCaptured) {
                    $null = $jLine | ConvertFrom-Json -ErrorAction Stop
                }
                Assert-True ($script:lsCaptured.Count -ge 2 -and $lsJsonState.messages[-1].content -ceq 'UniqueStreamToken99') 'JSON mode emitted non-JSON live stream output.'

                # 5. Compact reasoning mode flushes compact [reasoning] BEFORE streamed content (never after) without duplicates.
                $script:lsCaptured = @()
                $script:OutputMode = 'text'
                $script:ShowReasoning = 'compact'
                $script:lsCompleteBody = @(
                    'data: {"choices":[{"index":0,"delta":{"role":"assistant","reasoning_content":"Step 1\nStep 2\n"}}]}',
                    '',
                    'data: {"choices":[{"index":0,"delta":{"reasoning_content":"Step 3\nStep 4"}}]}',
                    '',
                    'data: {"choices":[{"index":0,"delta":{"content":"CompactOrderAnswer"}}]}',
                    '',
                    'data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}',
                    '',
                    'data: [DONE]',
                    ''
                ) -join "`n"
                $lsCompactOrderState = @{
                    session_id = 't9-compact-order'
                    workspace = $workspacePath
                    model = 'test-model'
                    messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'think then answer' })
                }
                Invoke-AgentTurn -State $lsCompactOrderState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'k' -Root $workspacePath -Steps 2
                $compactOrderPlain = Strip-AnsiCodes -Text ($script:lsCaptured -join "`n")
                $reasIdx = $compactOrderPlain.IndexOf('[reasoning: last 3 of 4 lines')
                $ansIdx = $compactOrderPlain.IndexOf('CompactOrderAnswer')
                $reasCount = ([regex]::Matches($compactOrderPlain, '\[reasoning:')).Count
                Assert-True ($reasIdx -ge 0 -and $ansIdx -gt $reasIdx -and $reasCount -eq 1 -and (-not $compactOrderPlain.Contains('Step 1')) -and $compactOrderPlain.Contains('Step 4')) "Compact live stream printed reasoning out of order or duplicated (reasIdx=$reasIdx, ansIdx=$ansIdx, count=$reasCount): $compactOrderPlain"

                # 6. Live stream renders Markdown incrementally (headings, bold/code inline, aligned tables, fenced code blocks).
                $script:lsCaptured = @()
                $script:OutputMode = 'text'
                $script:ShowReasoning = 'hide'
                $mdFile = New-AgentTempFile
                try {
                    $mdStream = @(
                        'data: {"choices":[{"index":0,"delta":{"content":"# Title\nHello **bo"}}]}',
                        '',
                        'data: {"choices":[{"index":0,"delta":{"content":"ld** and `code`\n| A | B |\n|---|---|\n| 1 | **2** |\n"}}]}',
                        '',
                        'data: {"choices":[{"index":0,"delta":{"content":"```sql\nSELECT 1;\n```\n"}}]}',
                        '',
                        'data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}',
                        '',
                        'data: [DONE]',
                        ''
                    ) -join "`n"
                    Set-Content -LiteralPath $mdFile.FullName -Value $mdStream -Encoding UTF8 -NoNewline
                    $mdState = New-AgentLiveStreamState
                    $null = Step-AgentLiveStreamFile -Path $mdFile.FullName -State $mdState -ShowReasoning 'hide' -Final
                    Close-AgentLiveStream -State $mdState
                    $mdRawOut = $script:lsCaptured -join "`n"
                    $mdPlainOut = Strip-AnsiCodes -Text $mdRawOut
                    Assert-True ($mdRawOut.Contains($script:Gm.BoldRed) -and $mdRawOut.Contains($script:Gm.BoldOrange) -and (-not $mdPlainOut.Contains('# Title')) -and (-not $mdPlainOut.Contains('**bold**')) -and (-not $mdPlainOut.Contains('`code`'))) "Live stream did not render Markdown headings or inline styles: $mdPlainOut"
                    Assert-True ($mdPlainOut.Contains('| A   | B   |') -and $mdPlainOut.Contains('|-----+-----|') -and $mdPlainOut.Contains('| 1   | 2   |')) "Live stream did not align Markdown table: $mdPlainOut"
                    Assert-True ($mdPlainOut.Contains(' sql ') -and $mdPlainOut.Contains('SELECT 1;') -and (-not $mdPlainOut.Contains('```sql'))) "Live stream did not render fenced code block: $mdPlainOut"
                }
                finally {
                    Remove-Item -LiteralPath $mdFile.FullName -Force -ErrorAction SilentlyContinue
                }

                # 7. Incremental O(delta) live stream reader: byte_offset advances cleanly, handles split UTF-8 multi-byte chars and CRLF, and never re-reads processed prefix in FullLanguage.
                $script:lsCaptured = @()
                $script:OutputMode = 'text'
                $script:ShowReasoning = 'hide'
                $deltaFile = New-AgentTempFile
                try {
                    $deltaState = New-AgentLiveStreamState
                    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
                    $cyrWord = ([string][char]0x041F) + ([string][char]0x0440) + ([string][char]0x0438) + ([string][char]0x0432) + ([string][char]0x0435) + ([string][char]0x0442)
                    $part1Str = "data: {""choices"":[{""index"":0,""delta"":{""content"":""$cyrWord\n""}}]}`r`n`r`n"
                    $part2FullStr = "data: {""choices"":[{""index"":0,""delta"":{""content"":""$cyrWord-2\n""},""finish_reason"":""stop""}]}`r`n`r`ndata: [DONE]`r`n`r`n"
                    $part1Bytes = $utf8NoBom.GetBytes($part1Str)
                    $part2Bytes = $utf8NoBom.GetBytes($part2FullStr)
                    # Split part2 right in the middle of the first 2-byte UTF-8 Cyrillic character!
                    $splitAt = $part2FullStr.IndexOf($cyrWord) + 1
                    $part2HeadBytes = $part2Bytes[0..($splitAt - 1)]
                    $part2TailBytes = $part2Bytes[$splitAt..($part2Bytes.Length - 1)]
                    $fsW = [System.IO.FileStream]::new($deltaFile.FullName, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)
                    try {
                        $fsW.Write($part1Bytes, 0, $part1Bytes.Length)
                        $fsW.Write($part2HeadBytes, 0, $part2HeadBytes.Length)
                        $fsW.Flush()
                        $e1 = Step-AgentLiveStreamFile -Path $deltaFile.FullName -State $deltaState -ShowReasoning 'hide'
                        Assert-True ($e1 -and $deltaState.byte_offset -eq $part1Bytes.Length) "O(delta) reader did not advance byte_offset cleanly past complete line while holding open handle (got offset=$($deltaState.byte_offset), expected=$($part1Bytes.Length))."
                        $bytesAfterStep1 = [long]$deltaState.total_bytes_read

                        $fsW.Write($part2TailBytes, 0, $part2TailBytes.Length)
                        $fsW.Flush()
                        $e2 = Step-AgentLiveStreamFile -Path $deltaFile.FullName -State $deltaState -ShowReasoning 'hide'
                        Assert-True ($e2 -and $deltaState.byte_offset -eq ($part1Bytes.Length + $part2Bytes.Length)) "O(delta) reader did not advance byte_offset to end on step 2 (got $($deltaState.byte_offset))."
                    }
                    finally {
                        $fsW.Dispose()
                    }
                    Close-AgentLiveStream -State $deltaState
                    $deltaPlain = Strip-AnsiCodes -Text ($script:lsCaptured -join "`n")
                    $totalFileBytes = $part1Bytes.Length + $part2Bytes.Length
                    Assert-True ($deltaPlain.Contains($cyrWord) -and $deltaPlain.Contains("$cyrWord-2") -and (-not $deltaPlain.Contains([string][char]0xFFFD))) "Split UTF-8 multi-byte Cyrillic char corrupted across incremental reads: $deltaPlain"
                    Assert-True ($deltaState.total_bytes_read -le ($totalFileBytes + $part2HeadBytes.Length)) "Live stream reader re-read already processed bytes quadratically (total_bytes_read=$($deltaState.total_bytes_read), file=$totalFileBytes)."
                }
                finally {
                    Remove-Item -LiteralPath $deltaFile.FullName -Force -ErrorAction SilentlyContinue
                }
            }
        }
        finally {
            $script:StreamRequests = $savedLsStream
            $script:OutputMode = $savedLsMode
            $script:HideSpinner = $savedLsHideSpin
            $script:ShowReasoning = $savedLsShowReas
            Remove-Variable -Name lsCaptured, lsCompleteBody -Scope Script -ErrorAction SilentlyContinue
        }
    }
}
finally {
    Stop-AgentPersistentHttpWorker
    Remove-TestEnvironment -Env $envData
}
