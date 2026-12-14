$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\TestHelpers.ps1"

$envData = New-TestEnvironment
$testRoot = $envData.TestRoot
$workspacePath = $envData.Workspace

try {
    . "$PSScriptRoot\..\helpers\ConstrainedFixtures.ps1"
    # Task 4: True cold-start ConstrainedLanguage child-process verification (LanguageMode set on line 1 before loading any module or script).
    $coldRoot = Join-Path $testRoot 'cold-clm-child'
    $coldWs = Join-Path $coldRoot 'workspace'
    $coldCfg = Join-Path $coldRoot 'missing-config.env'
    $coldSessDir = Join-Path $coldRoot 'sessions'
    New-Item -ItemType Directory -Path $coldWs, $coldSessDir -Force | Out-Null
    Set-TestRawBytes -LiteralPath (Join-Path $coldWs 'utf16le.txt') -Bytes ([byte[]]@(255, 254, 97, 0, 10, 0, 98, 0))
    Set-TestRawBytes -LiteralPath (Join-Path $coldWs 'bad-utf8.txt') -Bytes ([byte[]]@(195, 40))

    $coldRunnerPath = Join-Path $coldRoot 'cold-clm-runner.ps1'
    $coldRunnerLines = @(
        '$ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage''',
        '$ErrorActionPreference = ''Stop''',
        'if ($ExecutionContext.SessionState.LanguageMode -ne ''ConstrainedLanguage'') { throw ''Cold child is not in ConstrainedLanguage.'' }',
        '$docLines = @(& $env:SHELLOSSUS_COLD_BUNDLED -Doctor -Mode json -Workspace $env:SHELLOSSUS_COLD_WS -ConfigPath $env:SHELLOSSUS_COLD_CFG -BaseUrl ''https://example.invalid/v1'' -Model ''test-model'' -NoSession)',
        '$global:LASTEXITCODE = 0',
        'if ($docLines.Count -ne 1) { throw "Expected 1 JSON line from -Doctor, got $($docLines.Count)." }',
        '$docObj = $docLines[0] | ConvertFrom-Json',
        '$langCheck = @($docObj.checks | Where-Object { $_.name -eq ''language_mode'' })[0]',
        'if ($docObj.type -ne ''doctor'' -or -not $langCheck -or $langCheck.status -ne ''pass'' -or $langCheck.message -notlike ''*Language mode: ConstrainedLanguage*'') {',
        '    throw "Unexpected cold CLM doctor output: $($docLines[0])"',
        '}',
        '. $env:SHELLOSSUS_COLD_BUNDLED -LibraryOnly',
        'if ($ExecutionContext.SessionState.LanguageMode -ne ''ConstrainedLanguage'') { throw ''LanguageMode changed after sourcing shellossus.ps1.'' }',
        '$script:OutputMode = ''json''',
        '$script:AgentPermission = ''AutoEdit''',
        '$script:AgentConfigPath = $env:SHELLOSSUS_COLD_CFG',
        '$script:ActiveWorkspace = $env:SHELLOSSUS_COLD_WS',
        '$script:CurrentTurnWrites = @()',
        '$utf16Full = Join-Path $env:SHELLOSSUS_COLD_WS ''utf16le.txt''',
        '$origUtf16Digest = Get-AgentFileContentDigest -LiteralPath $utf16Full',
        '$badRes = Invoke-AgentTool -Root $env:SHELLOSSUS_COLD_WS -Call @{ id = ''c-bad''; function = @{ name = ''edit_file''; arguments = ''{"path":"bad-utf8.txt","old_text":"x","new_text":"y"}'' } } | ConvertFrom-Json',
        'if ($badRes.error -notlike ''*Invalid or unsupported file encoding*'') { throw "Cold CLM bad-utf8 check failed: $($badRes | ConvertTo-Json -Compress)" }',
        '$nonAsciiText = ''Write-Output "'' + ([string][char]0x00E9) + ''"''',
        '$wrBomArgs = @{ path = ''bom-script.ps1''; content = $nonAsciiText } | ConvertTo-Json -Compress',
        '$wrBomRes = Invoke-AgentTool -Root $env:SHELLOSSUS_COLD_WS -Call @{ id = ''c-w1''; function = @{ name = ''write_file''; arguments = $wrBomArgs } } | ConvertFrom-Json',
        'if ($wrBomRes.status -ne ''written'') { throw "Cold CLM write_file bom-script.ps1 failed: $($wrBomRes.error)" }',
        '$edBomArgs = @{ path = ''bom-script.ps1''; old_text = ''Write-Output''; new_text = ''Write-Host'' } | ConvertTo-Json -Compress',
        '$edBomRes = Invoke-AgentTool -Root $env:SHELLOSSUS_COLD_WS -Call @{ id = ''c-e1''; function = @{ name = ''edit_file''; arguments = $edBomArgs } } | ConvertFrom-Json',
        'if ($edBomRes.status -ne ''written'') { throw "Cold CLM edit_file bom-script.ps1 failed: $($edBomRes.error)" }',
        '$edUtf16Res = Invoke-AgentTool -Root $env:SHELLOSSUS_COLD_WS -Call @{ id = ''c-e2''; function = @{ name = ''edit_file''; arguments = ''{"path":"utf16le.txt","old_text":"b","new_text":"beta"}'' } } | ConvertFrom-Json',
        'if ($edUtf16Res.status -ne ''written'') { throw "Cold CLM edit_file utf16le.txt failed: $($edUtf16Res.error)" }',
        '$wrUtf16Res = Invoke-AgentTool -Root $env:SHELLOSSUS_COLD_WS -Call @{ id = ''c-w2''; function = @{ name = ''write_file''; arguments = ''{"path":"utf16le.txt","content":"alpha\nbeta","overwrite":true}'' } } | ConvertFrom-Json',
        'if ($wrUtf16Res.status -ne ''written'') { throw "Cold CLM overwrite utf16le.txt failed: $($wrUtf16Res.error)" }',
        '$coldUndoState = @{ messages = @(@{ role = ''user''; content = ''u'' }) }',
        'Invoke-AgentUndo -State $coldUndoState -UndoEntry @{ messages = @(); writes = @($script:CurrentTurnWrites) }',
        'if (Test-Path -LiteralPath (Join-Path $env:SHELLOSSUS_COLD_WS ''bom-script.ps1'')) { throw ''Cold CLM undo did not remove created bom-script.ps1.'' }',
        'if ((Get-AgentFileContentDigest -LiteralPath $utf16Full) -cne $origUtf16Digest) { throw ''Cold CLM undo did not restore original UTF-16 LE bytes.'' }',
        '$coldSessFile = Join-Path $env:SHELLOSSUS_COLD_SESS ''cold-sess.jsonl''',
        '$coldState = @{ messages = @(@{ role = ''system''; content = ''sys'' }, @{ role = ''user''; content = ''hello cold clm'' }, @{ role = ''assistant''; content = ''ok'' }) }',
        'Save-AgentSession -SessionFile $coldSessFile -State $coldState -Workspace $env:SHELLOSSUS_COLD_WS -Model ''test-model'' -SessionId ''sid-cold-1''',
        '$coldState.messages += @{ role = ''user''; content = ''turn 2'' }',
        '$coldState.messages += @{ role = ''assistant''; content = ''reply 2'' }',
        'Save-AgentSession -SessionFile $coldSessFile -State $coldState -Workspace $env:SHELLOSSUS_COLD_WS -Model ''test-model'' -SessionId ''sid-cold-1''',
        '$coldResumed = @{ messages = @() }',
        'Invoke-SessionResume -SessionFile $coldSessFile -State $coldResumed -CurrentWorkspace $env:SHELLOSSUS_COLD_WS | Out-Null',
        'if ($coldResumed.session_id -ne ''sid-cold-1'' -or $coldResumed.messages.Count -lt 5) { throw ''Cold CLM Invoke-SessionResume failed.'' }',
        'Clear-WorkspaceWalkCache',
        '$coldGrep1 = Invoke-AgentTool -Root $env:SHELLOSSUS_COLD_WS -Call @{ id = ''c-g1''; function = @{ name = ''grep_files''; arguments = ''{"path":".","pattern":"a","literal":true}'' } } | ConvertFrom-Json',
        '$coldGrep2 = Invoke-AgentTool -Root $env:SHELLOSSUS_COLD_WS -Call @{ id = ''c-g2''; function = @{ name = ''grep_files''; arguments = ''{"path":".","pattern":"b","literal":true}'' } } | ConvertFrom-Json',
        'if ($coldGrep1.matches.Count -ne 1 -or $coldGrep2.matches.Count -ne 1 -or $script:WorkspaceWalkCache.Count -eq 0) { throw ''Cold CLM cached literal grep_files failed.'' }',
        '$null = Invoke-AgentTool -Root $env:SHELLOSSUS_COLD_WS -Call @{ id = ''c-w3''; function = @{ name = ''write_file''; arguments = ''{"path":"cold-added.txt","content":"gamma","overwrite":true}'' } } | ConvertFrom-Json',
        'if ($script:WorkspaceWalkCache.Count -ne 0) { throw ''Cold CLM write_file did not invalidate walk cache.'' }',
        '$resolvedSelf = Resolve-StandaloneScriptPath -Required',
        '$workerArgs = Get-AgentWorkerArguments -ScriptPath $resolvedSelf -WorkerMode ''http''',
        'if (-not $workerArgs) { throw ''Cold CLM Get-AgentWorkerArguments returned empty result.'' }',
        '$coldTodo = @{ content = ''cold task''; status = ''pending'' }',
        '$script:ActiveSessionTodos = @($coldTodo)',
        '$coldCtx = Get-AgentExecutionContext',
        '$coldTodo.status = ''completed''',
        '$script:ActiveEndpoint = ''https://leaked.example.invalid/v1/chat/completions''',
        'Restore-AgentExecutionContext -Context $coldCtx',
        'if ($script:ActiveSessionTodos[0].status -cne ''pending'' -or $script:ActiveEndpoint -cne $coldCtx.session.endpoint) { throw ''Cold CLM execution context roundtrip failed.'' }',
        '$null = Set-AgentStreamSetting -StreamSpec ''true''',
        'if (-not $script:StreamRequests) { throw ''Cold CLM Set-AgentStreamSetting failed.'' }',
        '$coldSse = ConvertFrom-AgentSseResponse -RawText (": keepalive`ndata: {`"choices`":[{`"index`":0,`"delta`":{`"content`":`"cold-`"}}]}", "", "data: {`"choices`":[{`"index`":0,`"delta`":{`"content`":`"sse`"},`"finish_reason`":`"stop`"}]}", "", "data: [DONE]" -join "`n")',
        'if ($coldSse.choices[0].message.content -cne ''cold-sse'' -or $coldSse.choices[0].finish_reason -cne ''stop'') { throw ''Cold CLM ConvertFrom-AgentSseResponse failed.'' }',
        '$null = Set-AgentStreamSetting -StreamSpec ''false''',
        'Write-Output ''COLD_CLM_CHILD_OK'''
    )
    Set-AgentUtf8Content -LiteralPath $coldRunnerPath -Value ($coldRunnerLines -join "`n")

    $coldPsExe = Get-AgentPowerShellExecutable
    $coldBundledPath = (Get-Item -LiteralPath "$PSScriptRoot\..\..\shellossus.ps1" -Force).FullName
    $coldOutput = @(Invoke-WithProcessEnvironment -Values @{
        SHELLOSSUS_COLD_BUNDLED = $coldBundledPath
        SHELLOSSUS_COLD_WS = $coldWs
        SHELLOSSUS_COLD_CFG = $coldCfg
        SHELLOSSUS_COLD_SESS = $coldSessDir
        SHELLOSSUS_API_KEY = $null
    } -Action {
        & $coldPsExe -NoProfile -NonInteractive -File $coldRunnerPath 2>&1
    })
    $coldExit = $LASTEXITCODE
    $coldJoined = ($coldOutput | ForEach-Object { [string]$_ }) -join "`n"
    Assert-True ($coldExit -eq 0 -and ($coldOutput -contains 'COLD_CLM_CHILD_OK')) "Cold-start ConstrainedLanguage child check failed (exit=$coldExit): $coldJoined"

    # Task 7: ConstrainedLanguage verification for Set-AgentStreamSetting, ConvertFrom-AgentSseResponse,
    # Invoke-AgentTurn over SSE, Invoke-AgentCompact over SSE, and truncated SSE safety rejection.
    $savedClStream = $script:StreamRequests
    $savedClPerm7 = $script:AgentPermission
    $savedClMode7 = $script:OutputMode
    try {
        Assert-True ($ExecutionContext.SessionState.LanguageMode -eq 'ConstrainedLanguage') 'Expected ConstrainedLanguage before Task 7 SSE checks.'
        $clStreamTrue = Set-AgentStreamSetting -StreamSpec 'true'
        Assert-True ($clStreamTrue -and $script:StreamRequests) 'ConstrainedLanguage Set-AgentStreamSetting true failed.'

        $clSseRaw = @(
            ': clm keepalive',
            'data: {"choices":[{"index":0,"delta":{"role":"assistant","reasoning_content":"clm-think-","content":"clm-"}}]}',
            '',
            'data: {"choices":[{"index":0,"delta":{"reasoning_content":"done","content":"reply","tool_calls":[{"index":0,"id":"cl_tc_0","type":"function","extra_content":{"provider":"x"},"function":{"name":"read_file","arguments":"{\"path\":"}},{"index":1,"id":"cl_tc_1","type":"function","function":{"name":"list_files","arguments":"{}"}}]}}]}',
            '',
            'data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"a/b/keep.txt\"}"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":18,"completion_tokens":9}}',
            '',
            'data: [DONE]'
        ) -join "`r`n"
        $clSseObj = ConvertFrom-AgentSseResponse -RawText $clSseRaw
        Assert-True ($clSseObj.choices[0].finish_reason -ceq 'tool_calls' -and $clSseObj.choices[0].message.reasoning_content -ceq 'clm-think-done' -and $clSseObj.choices[0].message.content -ceq 'clm-reply') 'ConstrainedLanguage ConvertFrom-AgentSseResponse content/reasoning failed.'
        Assert-True (@($clSseObj.choices[0].message.tool_calls).Count -eq 2 -and $clSseObj.choices[0].message.tool_calls[0].function.arguments -ceq '{"path":"a/b/keep.txt"}' -and $clSseObj.choices[0].message.tool_calls[0].extra_content.provider -ceq 'x') 'ConstrainedLanguage ConvertFrom-AgentSseResponse indexed tool_calls or extension failed.'
        Assert-True ([int]$clSseObj.usage.prompt_tokens -eq 18 -and [int]$clSseObj.usage.completion_tokens -eq 9) 'ConstrainedLanguage ConvertFrom-AgentSseResponse usage failed.'

        foreach ($clBadSse in @(
            'data: {"choices":[{"index":0,"delta":{"content":"no-done"},"finish_reason":"stop"}]}',
            ("data: {`"choices`":[{`"index`":0,`"delta`":{`"content`":`"no-finish`"}}]}`n`ndata: [DONE]"),
            ("data: {broken`n`ndata: [DONE]"),
            ("event: error`ndata: {`"error`":{`"message`":`"clm-stream-err`"}}`n`ndata: [DONE]")
        )) {
            $clBadThrew = $false
            try { $null = ConvertFrom-AgentSseResponse -RawText $clBadSse }
            catch { $clBadThrew = $true }
            Assert-True $clBadThrew "ConstrainedLanguage ConvertFrom-AgentSseResponse accepted unsafe stream: $clBadSse"
        }

        $script:OutputMode = 'json'
        $script:AgentPermission = 'AutoEdit'
        $script:clSseTurnStep = 0
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $script:clSseTurnStep++
            $reqJson = $Body | ConvertFrom-Json
            Assert-True ([bool]$reqJson.stream -and $Headers['Accept'] -eq 'text/event-stream, application/json') 'ConstrainedLanguage SSE request missing stream=true or Accept header.'
            if ($script:clSseTurnStep -eq 1) {
                $out1 = @(
                    'data: {"choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"clm_r1","type":"function","function":{"name":"read_file","arguments":"{\"path\":\"a/b/keep.txt\"}"}}]},"finish_reason":"tool_calls"}]}',
                    '',
                    'data: [DONE]'
                ) -join "`n"
                Set-Content -LiteralPath $OutFile -Value $out1 -Encoding UTF8 -NoNewline
                return
            }
            $out2 = @(
                'data: {"choices":[{"index":0,"delta":{"role":"assistant","content":"CLM SSE complete"},"finish_reason":"stop"}],"usage":{"prompt_tokens":10,"completion_tokens":4}}',
                '',
                'data: [DONE]'
            ) -join "`n"
            Set-Content -LiteralPath $OutFile -Value $out2 -Encoding UTF8 -NoNewline
        }
        try {
            $clSseState = @{
                session_id = 'clm-sse-turn'
                workspace = $workspacePath
                model = 'test-model'
                usage_input_tokens = 0
                usage_output_tokens = 0
                messages = @(
                    @{ role = 'system'; content = 'sys' },
                    @{ role = 'user'; content = 'Read keep.txt in CLM over SSE' }
                )
            }
            Invoke-AgentTurn -State $clSseState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'k' -Root $workspacePath -Steps 4
            Assert-True ($clSseState.messages[-1].content -ceq 'CLM SSE complete' -and $clSseState.usage_input_tokens -eq 10 -and $clSseState.usage_output_tokens -eq 4) 'ConstrainedLanguage Invoke-AgentTurn over SSE failed.'

            $clSseState.messages += @{ role = 'user'; content = 'Recent user turn' }
            $clSseState.messages += @{ role = 'assistant'; content = 'Recent assistant turn' }
            $didClSseCompact = Invoke-AgentCompact -State $clSseState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'k' -KeepRecent 2
            Assert-True ([bool]$didClSseCompact -and ([string]$clSseState.messages[1].content).Contains('CLM SSE complete')) 'ConstrainedLanguage Invoke-AgentCompact over SSE failed.'
        }
        finally {
            Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
            Remove-Variable -Name clSseTurnStep -Scope Script -ErrorAction SilentlyContinue
        }
    }
    finally {
        $script:StreamRequests = $savedClStream
        $script:AgentPermission = $savedClPerm7
        $script:OutputMode = $savedClMode7
    }

    # Verify SHELLOSSUS_SEARCH_URL helpers, JSON search response parsing, and -Version work under ConstrainedLanguage.
    $savedClSearchUrl = $script:SearchUrl
    try {
        Assert-True ((Set-AgentSearchUrl -UrlSpec 'https://searx.example.com/search?q={query}&format=json') -ceq 'https://searx.example.com/search?q={query}&format=json') 'Set-AgentSearchUrl failed in ConstrainedLanguage.'
        $clJsonHits = @(ConvertFrom-AgentSearchResponse -RawText '{"results":[{"title":"CLM Hit","url":"https://docs.example.com/clm","content":"Safe JSON parsing."}]}' -Limit 5)
        Assert-True ($clJsonHits.Count -eq 1 -and $clJsonHits[0].title -ceq 'CLM Hit' -and $clJsonHits[0].snippet -ceq 'Safe JSON parsing.') 'ConvertFrom-AgentSearchResponse JSON parsing failed in ConstrainedLanguage.'
        $clVerObj = (& "$PSScriptRoot\..\..\shellossus.ps1" -Version -Mode json) | ConvertFrom-Json
        Assert-True ($clVerObj.type -ceq 'version' -and $clVerObj.version -ceq $script:AgentVersion) 'Standalone -Version -Mode json failed in ConstrainedLanguage.'
        $clHelpText = (& "$PSScriptRoot\..\..\shellossus.ps1" -Help | Out-String).Trim()
        $clHelpAlias = (& "$PSScriptRoot\..\..\shellossus.ps1" -h | Out-String).Trim()
        $clHelpDouble = (& "$PSScriptRoot\..\..\shellossus.ps1" --help | Out-String).Trim()
        Assert-True ($clHelpText.Contains("shellossus v$($script:AgentVersion)") -and $clHelpAlias -ceq $clHelpText -and $clHelpDouble -ceq $clHelpText) 'Standalone -Help / -h / --help failed in ConstrainedLanguage.'
        $clHelpJson = (& "$PSScriptRoot\..\..\shellossus.ps1" -Help -Mode json) | ConvertFrom-Json
        Assert-True ($clHelpJson.type -ceq 'help' -and $clHelpJson.version -ceq $script:AgentVersion -and $clHelpJson.text -ceq (Format-AgentCliHelp)) 'Standalone -Help -Mode json failed in ConstrainedLanguage.'
        $clGetHelp = Get-Help -Name "$PSScriptRoot\..\..\shellossus.ps1"
        Assert-True ($clGetHelp -and $clGetHelp.Synopsis -like '*pure PowerShell coding agent*') 'Get-Help on shellossus.ps1 failed in ConstrainedLanguage.'

        # Verify SSRF-checked fetch_url redirects and Retry-After header extraction work under ConstrainedLanguage with real .NET header collections.
        Assert-True ((Get-AgentRetryAfterSeconds -ErrorRecord @{ Exception = @{ Response = @{ Headers = $clWhc } } }) -eq 17) 'Get-AgentRetryAfterSeconds failed on real WebHeaderCollection in ConstrainedLanguage.'
        $clRedirWhc = Get-WebRedirectInfo -Response @{ StatusCode = 302; Headers = $clWhc }
        Assert-True ($null -ne $clRedirWhc -and $clRedirWhc.status_code -eq 302 -and $clRedirWhc.location -ceq '/clm-whc-target') 'Get-WebRedirectInfo failed on real WebHeaderCollection in ConstrainedLanguage.'
        if ($null -ne $clHttpMsg429) {
            Assert-True ((Get-AgentRetryAfterSeconds -ErrorRecord @{ Exception = @{ Response = $clHttpMsg429 } }) -eq 11) 'Get-AgentRetryAfterSeconds failed on real HttpResponseMessage in ConstrainedLanguage.'
            $clRedirHttp = Get-WebRedirectInfo -ErrorRecord @{ Exception = @{ Response = $clHttpMsg302 } }
            Assert-True ($null -ne $clRedirHttp -and $clRedirHttp.status_code -eq 302 -and $clRedirHttp.location -ceq '/clm-rel-target') 'Get-WebRedirectInfo failed on real HttpResponseMessage in ConstrainedLanguage.'
        }
        Assert-True ((Resolve-SafeWebRedirectUrl -BaseUrl 'http://example.com/docs/v1/a' -Location '../v2/b' -StatusCode 302) -ceq 'http://example.com/docs/v2/b') 'Resolve-SafeWebRedirectUrl relative path failed in ConstrainedLanguage.'
        Assert-True ((Resolve-SafeWebRedirectUrl -BaseUrl 'http://example.com/a' -Location 'https://example.com/a/' -StatusCode 301) -ceq 'https://example.com/a/') 'Resolve-SafeWebRedirectUrl upgrade failed in ConstrainedLanguage.'
        $clDownBlocked = $false
        try { $null = Resolve-SafeWebRedirectUrl -BaseUrl 'https://example.com/a' -Location 'http://example.com/a' -StatusCode 301 }
        catch { $clDownBlocked = $true }
        Assert-True $clDownBlocked 'Resolve-SafeWebRedirectUrl did not block https->http downgrade in ConstrainedLanguage.'
        $clMetaBlocked = $false
        try { $null = Resolve-SafeWebRedirectUrl -BaseUrl 'https://example.com/a' -Location 'https://169.254.169.254/latest/meta-data/' -StatusCode 302 }
        catch { $clMetaBlocked = $true }
        Assert-True $clMetaBlocked 'Resolve-SafeWebRedirectUrl did not block metadata IP in ConstrainedLanguage.'

        # Verify delete_file and move_file with /undo work under ConstrainedLanguage.
        $savedClPerm10 = $script:AgentPermission
        $savedClMode10 = $script:OutputMode
        $savedClWrites10 = @($script:CurrentTurnWrites)
        try {
            $script:AgentPermission = 'AutoEdit'
            $script:OutputMode = 'json'
            $script:CurrentTurnWrites = @()
            $null = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'cl-10w'; function = @{ name = 'write_file'; arguments = '{"path":"cl-mv-src.txt","content":"cl-move-data"}' } } | ConvertFrom-Json
            $clMvRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'cl-10m'; function = @{ name = 'move_file'; arguments = '{"source":"cl-mv-src.txt","destination":"cl-mv-dir/dst.txt"}' } } | ConvertFrom-Json
            Assert-True ($clMvRes.status -ceq 'moved' -and (Test-Path -LiteralPath (Join-Path $workspacePath 'cl-mv-dir/dst.txt'))) 'ConstrainedLanguage move_file failed.'
            $clDelRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'cl-10d'; function = @{ name = 'delete_file'; arguments = '{"path":"cl-mv-dir/dst.txt"}' } } | ConvertFrom-Json
            Assert-True ($clDelRes.status -ceq 'deleted' -and (-not (Test-Path -LiteralPath (Join-Path $workspacePath 'cl-mv-dir/dst.txt')))) 'ConstrainedLanguage delete_file failed.'
            Invoke-AgentUndo -State @{ messages = @() } -UndoEntry @{ messages = @(); writes = @($script:CurrentTurnWrites) }
            Assert-True ((-not (Test-Path -LiteralPath (Join-Path $workspacePath 'cl-mv-src.txt'))) -and (-not (Test-Path -LiteralPath (Join-Path $workspacePath 'cl-mv-dir')))) 'ConstrainedLanguage write->move->delete /undo failed.'
        }
        finally {
            $script:AgentPermission = $savedClPerm10
            $script:OutputMode = $savedClMode10
            $script:CurrentTurnWrites = @($savedClWrites10)
        }

        # Verify Task 11 gateway/generation helpers work under ConstrainedLanguage.
        $savedClAuth11 = $script:AuthHeaderName
        $savedClMax11 = $script:MaxOutputTokens
        $savedClTemp11 = $script:ModelTemperature
        $savedClExtra11 = $script:ExtraHttpHeaders
        try {
            Assert-True ((Set-AgentAuthHeader -HeaderSpec 'api-key') -ceq 'api-key') 'CLM Set-AgentAuthHeader failed.'
            Assert-True ((Set-AgentMaxTokens -MaxTokensSpec '1024') -eq 1024) 'CLM Set-AgentMaxTokens failed.'
            Assert-True ((Set-AgentTemperature -TemperatureSpec '0.25') -eq 0.25) 'CLM Set-AgentTemperature failed.'
            $clExtra = Set-AgentExtraHeaders -HeadersSpec '{"X-Title":"shellossus","X-Proxy-Token":"clm-secret-42"}'
            $clHdrs = New-AgentApiHeaders -ApiKey 'clm-key-999' -AuthHeaderName 'api-key' -ExtraHeaders $clExtra
            Assert-True ($clHdrs['api-key'] -ceq 'clm-key-999' -and $clHdrs['X-Title'] -ceq 'shellossus') 'CLM New-AgentApiHeaders failed.'
            $clRedacted = Protect-AgentHeaderSecrets -Text 'Err clm-key-999 clm-secret-42' -ApiKey 'clm-key-999' -ExtraHeaders $clExtra
            Assert-True (($clRedacted -notlike '*clm-key-999*') -and ($clRedacted -notlike '*clm-secret-42*')) 'CLM Protect-AgentHeaderSecrets failed.'
        }
        finally {
            $script:AuthHeaderName = $savedClAuth11
            $script:MaxOutputTokens = $savedClMax11
            $script:ModelTemperature = $savedClTemp11
            $script:ExtraHttpHeaders = $savedClExtra11
        }

        # Verify Task 9 live incremental SSE TUI streaming helpers work under ConstrainedLanguage (including incremental processed_char_offset advancement).
        Assert-True (Test-IsStreamOptionsUnsupportedError -Message "400 Bad Request: Unknown parameter 'stream_options'") 'CLM Test-IsStreamOptionsUnsupportedError missed valid 400 stream_options error.'
        Assert-True (-not (Test-IsStreamOptionsUnsupportedError -Message '429 Too Many Requests')) 'CLM Test-IsStreamOptionsUnsupportedError falsely matched unrelated 429 error.'
        $clLsFile = New-AgentTempFile
        try {
            $clLsChunk1 = "data: {""choices"":[{""index"":0,""delta"":{""reasoning_content"":""CLM think""}}]}`n`ndata: {""choices"":[{""index"":0,""delta"":{""content"":""# CLM\n**bold** ``code``\n""}}]}`n`n"
            $clLsChunk2 = "data: {""choices"":[{""index"":0,""delta"":{""content"":""| K | V |\n|---|---|\n| a | b |\n""},""finish_reason"":""stop""}]}`n`ndata: [DONE]`n`n"
            Set-Content -LiteralPath $clLsFile.FullName -Value $clLsChunk1 -Encoding UTF8 -NoNewline
            $clLsState = New-AgentLiveStreamState
            $clEmitted1 = Step-AgentLiveStreamFile -Path $clLsFile.FullName -State $clLsState -ShowReasoning 'compact'
            Assert-True ($clEmitted1 -and $clLsState.processed_char_offset -gt 0) 'ConstrainedLanguage live SSE did not advance processed_char_offset on chunk 1.'
            $offsetAfter1 = [int]$clLsState.processed_char_offset
            Set-Content -LiteralPath $clLsFile.FullName -Value ($clLsChunk1 + $clLsChunk2) -Encoding UTF8 -NoNewline
            $clEmitted2 = Step-AgentLiveStreamFile -Path $clLsFile.FullName -State $clLsState -ShowReasoning 'compact' -Final
            Close-AgentLiveStream -State $clLsState
            Assert-True ($clEmitted2 -and $clLsState.processed_char_offset -gt $offsetAfter1 -and $clLsState.streamed_reasoning -and $clLsState.streamed_content -and $clLsState.active_section -eq 'none') 'ConstrainedLanguage live SSE TUI streaming helpers failed.'
        }
        finally {
            Remove-Item -LiteralPath $clLsFile.FullName -Force -ErrorAction SilentlyContinue
        }

        # Verify persistent HTTP worker queue mode executes a queued job and exits cleanly on stop.flag under ConstrainedLanguage.
        $clQueueDir = New-AgentPrivateWorkerDir
        Assert-True ([bool]$clQueueDir -and (Test-Path -LiteralPath $clQueueDir -PathType Container)) 'New-AgentPrivateWorkerDir failed under ConstrainedLanguage.'
        $clJobIn = New-AgentTempFile
        $clJobOut = New-AgentTempFile
        $clJobErr = New-AgentTempFile
        $clJobMeta = New-AgentTempFile
        try {
            Set-AgentUtf8Content -LiteralPath $clJobIn.FullName -Value '{}'
            $clJobObj = @{
                seq = 1
                uri = 'badclmscheme://example.invalid/v1'
                in_file = $clJobIn.FullName
                out_file = $clJobOut.FullName
                err_file = $clJobErr.FullName
                meta_file = $clJobMeta.FullName
                timeout_sec = 5
                stream = $false
            }
            Set-AgentUtf8Content -LiteralPath (Join-Path $clQueueDir 'job-1.json') -Value ($clJobObj | ConvertTo-Json -Compress)
            Set-AgentUtf8Content -LiteralPath (Join-Path $clQueueDir 'stop.flag') -Value 'stop'
            Invoke-WithProcessEnvironment -Values @{
                SHELLOSSUS_HTTP_QUEUE_DIR = $clQueueDir
                SHELLOSSUS_API_KEY = 'badclmscheme'
                SHELLOSSUS_HTTP_AUTH_HEADER = 'Authorization'
                SHELLOSSUS_HTTP_EXTRA_HEADERS = $null
                SHELLOSSUS_HTTP_PARENT_PID = $null
                SHELLOSSUS_HTTP_PARENT_TICKS = $null
                SHELLOSSUS_HTTP_IDLE_SEC = '5'
            } -Action {
                Invoke-InternalHttpWorker
            }
            $clDonePath = Join-Path $clQueueDir 'done-1.json'
            Assert-True ((Test-Path -LiteralPath $clDonePath -PathType Leaf) -and (-not (Test-Path -LiteralPath (Join-Path $clQueueDir 'job-1.json')))) 'ConstrainedLanguage persistent HTTP worker did not process job-1.json and write done-1.json.'
            $clDoneObj = Get-Content -LiteralPath $clDonePath -Raw -Encoding UTF8 | ConvertFrom-Json
            $clJobErrTxt = Get-Content -LiteralPath $clJobErr.FullName -Raw -Encoding UTF8
            Assert-True ($clDoneObj.seq -eq 1 -and $clDoneObj.ok -eq $false -and [bool]$clJobErrTxt -and (-not $clJobErrTxt.Contains('badclmscheme'))) "ConstrainedLanguage persistent HTTP worker failed error redaction or done payload: err='$clJobErrTxt'"
        }
        finally {
            Remove-Item -LiteralPath $clQueueDir -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $clJobIn.FullName, $clJobOut.FullName, $clJobErr.FullName, $clJobMeta.FullName -Force -ErrorAction SilentlyContinue
        }
    }
    finally {
        $script:SearchUrl = $savedClSearchUrl
    }
}
finally {
    Remove-TestEnvironment -Env $envData
}
