param([switch]$ConstrainedLanguage)
. "$PSScriptRoot\..\helpers\ReliabilitySetup.ps1"
try {
    & {
        $mock = @{ messages = @() }
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $payload = $Body | ConvertFrom-Json
            foreach ($message in $payload.messages) {
                $allowed = @('role', 'content')
                if ($message.role -eq 'assistant') { $allowed += @('reasoning_content', 'tool_calls') }
                if ($message.role -eq 'tool') { $allowed += 'tool_call_id' }
                $actual = @(Get-ObjectPropertyNames -InputObject $message | Sort-Object) -join ','
                Assert-True ($actual -eq (($allowed | Sort-Object) -join ',')) "Unexpected fields in API message with role '$($message.role)': $actual"
            }
            if ($payload.messages[0].content -like '*context compaction assistant*') {
                $answer = "## Goal`nKeep the tool exchange."
            }
            else {
                $mock.messages = $payload.messages
                $answer = 'Request accepted.'
            }
            @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = $answer } }) } |
                ConvertTo-Json -Depth 5 -Compress | Set-Content -LiteralPath $OutFile -Encoding UTF8 -NoNewline
        }

        $arguments = '{"path":"wire.txt"}'
        $state = @{ messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'Earlier task.' },
            @{ role = 'assistant'; content = $null; reasoning_content = 'Read the file first.'; tool_calls = @(
                @{ id = 'wire-call'; type = 'function'; function = @{ name = 'read_file'; arguments = $arguments }; extra_content = @{ opaque = 'provider-data' } }
            ) },
            @{ role = 'tool'; content = '{"text":"file contents"}'; tool_call_id = 'wire-call' },
            @{ role = 'user'; content = 'Continue.' }
        ) }
        $turnArgs = @{ Endpoint = 'https://example.invalid/v1/chat/completions'; ModelId = 'test-model'; ApiKey = 'fake' }
        Assert-True (Invoke-AgentCompact @turnArgs -State $state -KeepRecent 2) 'Could not prepare compacted session fixture.'
        $sessionFile = Join-Path $envData.TestRoot 'wire-messages.jsonl'
        Save-AgentSession -SessionFile $sessionFile -State $state -Workspace $workspacePath -Model 'test-model'
        $resumed = @{}
        $null = Invoke-SessionResume -SessionFile $sessionFile -State $resumed -CurrentWorkspace $workspacePath
        $handoff = $resumed.messages[1]
        $resumed.messages[-1].local_note = 'Session-only value.'
        Invoke-AgentTurn @turnArgs -State $resumed -Root $workspacePath -Steps 1

        $wire = $mock.messages
        Assert-True ($wire.Count -eq 5 -and $wire[1].role -eq 'user' -and $wire[1].content -ceq $handoff.content) 'The request lost the compacted handoff or changed the message order.'
        Assert-True ($null -eq $wire[2].content -and $wire[2].reasoning_content -ceq 'Read the file first.' -and $wire[2].tool_calls -is [array]) 'The request changed assistant content, reasoning or tool call shape.'
        $wireCall = $wire[2].tool_calls[0]
        Assert-True ($wireCall.id -ceq 'wire-call' -and $wireCall.function.arguments -ceq $arguments -and $wireCall.extra_content.opaque -ceq 'provider-data' -and $wire[3].tool_call_id -ceq $wireCall.id -and $wire[3].content -ceq '{"text":"file contents"}') 'The request changed the tool exchange.'
        Assert-True ($handoff.entry_type -eq 'compaction' -and $handoff.id -and $handoff.parent_id -and $handoff.first_kept_entry_id -eq $resumed.messages[2].id) 'Preparing the request removed local tree metadata.'
        Save-AgentSession -SessionFile $sessionFile -State $resumed -Workspace $workspacePath -Model 'test-model'
        $saved = @(Read-AgentSession -SessionFile $sessionFile)
        Assert-True ($saved[1].id -eq $handoff.id -and $saved[1].parent_id -eq $handoff.parent_id -and $saved[1].entry_type -eq 'compaction' -and $saved[1].first_kept_entry_id -eq $handoff.first_kept_entry_id) 'Session JSONL lost the compaction metadata.'
    }

    & {
        # A valid write at the front of an invalid batch must never run.
        $savedWrites = $script:CurrentTurnWrites
        $script:CurrentTurnWrites = @()
        $mock = @{ posts = 0; events = @(); message = $null; finish = 'tool_calls' }
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $mock.posts++
            $reply = if ($mock.posts -eq 1) {
                @{ finish_reason = $mock.finish; message = $mock.message }
            }
            else {
                @{ finish_reason = 'stop'; message = @{ content = 'Tools finished.' } }
            }
            @{ choices = @($reply) } | ConvertTo-Json -Depth 15 -Compress |
                Set-Content -LiteralPath $OutFile -Encoding UTF8 -NoNewline
        }
        function Write-Host {
            param($Object)
            $mock.events += [string]$Object
        }
        $write = @{ id = 'Call'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"batch-write.txt","content":"written"}' } }
        $read = @{ id = 'call'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"batch-write.txt"}' } }
        $path = Join-Path $workspacePath 'batch-write.txt'
        $turnArgs = @{ Endpoint = 'https://example.invalid/v1/chat/completions'; ModelId = 'test-model'; ApiKey = 'fake'; Root = $workspacePath; Steps = 2 }
        try {
            $oversized = @($write) + @(1..64 | ForEach-Object { @{ id = "read-$_"; type = 'function'; function = $read.function } })
            $invalidArgs = @{ id = 'bad-args'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":false}' } }
            $cases = @(
                @{ calls = @($write, $write); error = '*unique nonempty string ID*' },
                @{ calls = @($write, @{ id = 'bad-range'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"filePath":"batch-write.txt","max_lines":301}' } }); error = '*Call 2*max_lines*' },
                @{ calls = @($write, @{ id = 'bad-offset'; type = 'function'; function = @{ name = 'find_files'; arguments = '{"path":".","pattern":"*","file_offset":2147483648}' } }); error = '*Call 2*file_offset*' },
                @{ calls = @($write, @{ id = 'bad-timeout'; type = 'function'; function = @{ name = 'run_command'; arguments = '{"command":"Get-Date","timeout_sec":0}' } }); error = '*Call 2*timeout_sec*' },
                @{ calls = @($write, @{ id = '  '; type = 'function'; function = $read.function }); error = '*unique nonempty string ID*' },
                @{ calls = @($write, @{ id = 42; type = 'function'; function = $read.function }); error = '*unique nonempty string ID*' },
                @{ calls = @($write, @($read)); error = '*unique nonempty string ID*' },
                @{ calls = @($write, $null); error = '*unique nonempty string ID*' },
                @{ calls = @($write, @{ id = 'other'; type = 'custom'; function = $read.function }); error = "*type 'function'*" },
                @{ calls = @($write, @{ id = 'other'; type = 'function'; function = @($read.function) }); error = '*needs a function object*' },
                @{ calls = @($write, @{ id = 'other'; type = 'function'; function = @{ name = 'read_file'; arguments = @{ path = '.' } } }); error = '*string arguments*' },
                @{ calls = @($write, $invalidArgs, $read); error = '*Call 2*path*must be a string*' },
                @{ calls = @($write, @{ id = 'bad-json'; type = 'function'; function = @{ name = 'read_file'; arguments = '{bad' } }); error = '*Call 2*JSON*' },
                @{ calls = @($write, @{ id = 'array'; type = 'function'; function = @{ name = 'read_file'; arguments = '[{"path":"file.txt"}]' } }); error = '*Call 2*JSON object*' },
                @{ calls = @($write, @{ id = 'missing'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"other.txt"}' } }); error = '*Call 2*Missing required argument*content*' },
                @{ calls = @($write, @{ id = 'bad-bool'; type = 'function'; function = @{ name = 'grep'; arguments = '{"path":".","pattern":"x","literal":"false"}' } }); error = '*Call 2*literal*must be a boolean*' },
                @{ calls = @($write, @{ id = 'extra'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"other.txt","extra":0}' } }); error = '*Call 2*Unknown argument*extra*' },
                @{ calls = @($write, @{ id = 'unknown'; type = 'function'; function = @{ name = 'no_such_tool'; arguments = '{}' } }); error = '*Call 2*Unknown tool*' },
                @{ calls = @($write, @{ id = 'nested'; type = 'function'; function = @{ name = 'edit'; arguments = '{"path":"batch-write.txt","edits":[{"oldText":"written","newText":false}]}' } }); error = '*Call 2*string new_text*' },
                @{ calls = $write; error = '*Expected an array*' },
                @{ calls = $oversized; error = '*at most 64 calls*' },
                @{ calls = @(); error = '*does not match finish_reason*' },
                @{ calls = @($write); finish = 'stop'; error = '*does not match finish_reason*' }
            )
            foreach ($case in $cases) {
                $mock.posts = 0
                $mock.events = @()
                $mock.finish = if ($case.finish) { $case.finish } else { 'tool_calls' }
                $mock.message = @{ role = 'assistant'; content = 'Model output'; tool_calls = $case.calls }
                $state = @{ messages = @(@{ role = 'user'; content = 'Run tools.' }) }
                $rejected = $false
                try { Invoke-AgentTurn @turnArgs -State $state }
                catch {
                    if ($_.Exception.Message -notlike $case.error) { throw }
                    $rejected = $true
                }
                Assert-True ($rejected -and $mock.posts -eq 1 -and $state.messages.Count -eq 1 -and -not $state.ContainsKey('tree_entries')) "Malformed batch was accepted or entered history ($($case.error))."
                Assert-True (-not (Test-Path -LiteralPath $path) -and @($script:CurrentTurnWrites).Count -eq 0) 'A tool ran before the whole batch passed validation.'
                Assert-True (($mock.events -join "`n") -notmatch '"type":"(?:message_end|tool_execution_start|tool_execution_end)"') 'Malformed batch emitted accepted-message or tool execution events.'
            }

            $mock.posts = 0
            $assistantCalls = @{ role = 'assistant'; tool_calls = @($write, $read) }
            $firstResult = @{ role = 'tool'; tool_call_id = $write.id; content = '{}' }
            foreach ($badId in @($write.id, 'other', '', 42)) {
                $state = @{ messages = @($assistantCalls, $firstResult, @{ role = 'tool'; tool_call_id = $badId; content = '{}' }) }
                $rejected = $false
                try { Invoke-AgentTurn @turnArgs -State $state }
                catch {
                    if ($_.Exception.Message -notlike '*inconsistent tool calls or results*') { throw }
                    $rejected = $true
                }
                Assert-True ($rejected -and $mock.posts -eq 0) 'An inconsistent tool result was sent to the API.'
            }

            # Old sessions may contain calls that produced argument errors. Replay never executes them.
            $legacy = ConvertFrom-AgentSessionLines -Lines @(
                (@{ role = 'assistant'; tool_calls = @($invalidArgs) } | ConvertTo-Json -Depth 8 -Compress),
                '{"role":"tool","tool_call_id":"bad-args","content":"argument error"}'
            )
            Assert-True ($legacy.messages[0].tool_calls[0].function.arguments -ceq $invalidArgs.function.arguments) 'Session replay rejected or rewrote historical tool arguments.'

            # A valid batch may depend on earlier calls. Keep provider IDs and raw aliases intact.
            $mock.finish = 'tool_calls'
            $alias = @{ id = 'alias'; type = 'function'; function = @{ name = 'read'; arguments = '{"filePath":"batch-write.txt"}' } }
            $mock.message = @{ role = 'assistant'; tool_calls = @($write, $alias, $read) }
            $state = @{ messages = @(@{ role = 'user'; content = 'Run tools.' }) }
            Invoke-AgentTurn @turnArgs -State $state
            $toolResults = @($state.messages | Where-Object { $_.role -eq 'tool' })
            $writeResult = $toolResults[0].content | ConvertFrom-Json
            $aliasResult = $toolResults[1].content | ConvertFrom-Json
            $readResult = $toolResults[2].content | ConvertFrom-Json
            Assert-True ($mock.posts -eq 2 -and (Test-ValidConversationBoundary -Messages $state.messages)) 'A valid batch did not produce a complete conversation.'
            Assert-True ($toolResults.Count -eq 3 -and ($toolResults.tool_call_id -join ',') -ceq 'Call,alias,call') 'Tool results lost the order or exact IDs of the calls.'
            Assert-True ($writeResult.status -eq 'written' -and $aliasResult.text -eq 'written' -and $readResult.text -eq 'written') 'A valid batch did not run in order with normalized aliases.'
            Assert-True ($state.messages[1].tool_calls[1].function.arguments -ceq $alias.function.arguments) 'Validation rewrote the original tool arguments.'
        }
        finally {
            $script:CurrentTurnWrites = $savedWrites
        }
    }

    # ISO timestamps are user text, including offsets and the original fractional precision.
    & {
        $savedWrites = $script:CurrentTurnWrites
        $savedDateKind = $script:AgentJsonSupportsDateKind
        $path = Join-Path $workspacePath 'exact-iso.txt'
        $reply = Join-Path $workspacePath 'iso-reply.json'
        $utc = '2026-11-28T15:00:00Z'
        $offset = '2026-11-28T18:00:00.120+03:00'
        try {
            # Also exercise the compatibility path on hosts with -DateKind.
            foreach ($useDateKind in @($savedDateKind, $false)) {
                $script:AgentJsonSupportsDateKind = $useDateKind
                $script:CurrentTurnWrites = @()
                $write = @{ id = 'date-write'; type = 'function'; function = @{
                    name = 'write_file'; arguments = '{"path":"exact-iso.txt","content":"2026-11-28T15:00:00Z"}'
                } }
                $edit = @{ id = 'date-edit'; type = 'function'; function = @{
                    name = 'edit_file'; arguments = '{"path":"exact-iso.txt","edits":[{"old_text":"\u0032026-11-28T15:00:00Z","new_text":"2026-11-28T18:00:00.120+03:00"}]}'
                } }
                $checked = Assert-AgentToolCallBatch -Message @{ role = 'assistant'; tool_calls = @($write, $edit) } -FinishReason 'tool_calls' -PassThru
                Assert-True ($checked['date-write'].content -is [string] -and $checked['date-write'].content -ceq $utc) 'Batch validation converted ISO text to a date.'
                foreach ($call in @($write, $edit)) {
                    $result = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
                    $expected = if ($call.id -eq 'date-write') { $utc } else { $offset }
                    Assert-True ($result.status -eq 'written' -and (Get-Content -LiteralPath $path -Raw) -ceq $expected) "Lost ISO text in $($call.id): $($result.error)"
                }
                Invoke-AgentUndo -State @{ messages = @() } -UndoEntry @{ messages = @(); writes = @($script:CurrentTurnWrites) }

                $mixed = ConvertFrom-AgentJson -Json '{"2026-11-28T15:00:00Z":["!keep","\"quoted\"","","2026-11-28T15:00:00Z",false,42,null]}'
                $values = $mixed.$utc
                Assert-True ($values.Count -eq 7 -and $values[0] -ceq '!keep' -and $values[1] -ceq '"quoted"' -and $values[2] -ceq '' -and $values[3] -is [string] -and $values[3] -ceq $utc -and $values[4] -is [bool] -and $values[5] -eq 42 -and $null -eq $values[6]) 'JSON string preservation changed keys, escapes or scalar types.'
                $line = '{"role":"assistant","content":"2026-11-28T18:00:00.120+03:00"}'
                Set-AgentUtf8Content -LiteralPath $reply -Value ('{"choices":[{"message":' + $line + ',"finish_reason":"stop"}]}')
                $jsonReply = Read-AgentApiResponse -Path $reply
                $sse = ('data: {"choices":[{"index":0,"delta":' + $line + ',"finish_reason":"stop"}]}') + "`n`ndata: [DONE]`n"
                $streamReply = ConvertFrom-AgentSseResponse -RawText $sse
                $session = ConvertFrom-AgentSessionLines -Lines @('{"role":"user","content":"time?"}', $line)
                foreach ($message in @($jsonReply.choices[0].message, $streamReply.choices[0].message, $session.messages[-1])) {
                    Assert-True ($message.content -is [string] -and $message.content -ceq $offset) 'Transport or session replay rewrote ISO text.'
                }
            }
        }
        finally {
            $script:AgentJsonSupportsDateKind = $savedDateKind
            $script:CurrentTurnWrites = $savedWrites
        }
    }

    # Fixed worker modes launch via -File without -EncodedCommand and request data stays separate.
    $shellName = if ($PSVersionTable.PSEdition -eq 'Desktop') { 'powershell.exe' } elseif ($IsWindows) { 'pwsh.exe' } else { 'pwsh' }
    $installedShell = Join-Path $PSHOME $shellName
    $expectedWorkerScript = Resolve-StandaloneScriptPath -Required
    $bundledSourceText = Get-Content -LiteralPath $expectedWorkerScript -Raw -Encoding UTF8
    $forbiddenEncodedFlag = '-Encoded' + 'Command'
    Assert-True (-not $bundledSourceText.Contains($forbiddenEncodedFlag)) 'Bundled shellossus.ps1 still contains -EncodedCommand.'
    foreach ($modeCheck in @('http', 'web', 'subagent')) {
        $modeArgs = Get-AgentWorkerArguments -ScriptPath $expectedWorkerScript -WorkerMode $modeCheck
        $modeArgsJoined = if ($modeArgs -is [string]) { $modeArgs } else { $modeArgs -join ' ' }
        Assert-True ($modeArgsJoined.Contains('-File') -and $modeArgsJoined.Contains("-InternalWorker $modeCheck") -and (-not $modeArgsJoined.Contains($forbiddenEncodedFlag))) "Worker arguments for $modeCheck did not use fixed -File dispatch: $modeArgsJoined"
    }
    & {
        $launches = @{ items = @(); kind = '' }
        function Start-Process {
            [CmdletBinding()]
            param($FilePath, $ArgumentList, $RedirectStandardOutput, $RedirectStandardError, [switch]$NoNewWindow, [switch]$PassThru)
            if ($launches.kind -eq 'post') {
                $uri = $env:SHELLOSSUS_HTTP_URI
                $body = Get-Content -LiteralPath $env:SHELLOSSUS_HTTP_IN -Raw -Encoding Ascii
                $destination = $env:SHELLOSSUS_HTTP_OUT
            }
            else {
                $uri = $env:SHELLOSSUS_WEB_DOWNLOAD_URI
                $body = ''
                $destination = $env:SHELLOSSUS_WEB_DOWNLOAD_FILE
            }
            $launches.items += @{ executable = $FilePath; arguments = $ArgumentList; uri = $uri; body = $body }
            Set-AgentUtf8Content -LiteralPath $destination -Value 'response'
            return @{ HasExited = $true; ExitCode = 0; Id = 0 }
        }

        $outPath = Join-Path $envData.TestRoot 'fixed-worker-response.txt'
        foreach ($kind in @('post', 'get')) {
            $expectedMode = if ($kind -eq 'post') { 'http' } else { 'web' }
            $expectedArgs = Get-AgentWorkerArguments -ScriptPath $expectedWorkerScript -WorkerMode $expectedMode
            $launches.kind = $kind
            $launches.items = @()
            foreach ($uri in @('https://example.invalid/first', 'https://example.invalid/second')) {
                if ($kind -eq 'post') {
                    Invoke-AgentHttpRequest -Uri $uri -ApiKey 'test-key' -Body $uri -OutFile $outPath -ForceBackgroundWorker
                }
                else { Invoke-AgentWebDownload -Uri $uri -OutFile $outPath }
            }
            Assert-True ($launches.items.Count -eq 2 -and $launches.items[0].uri -ne $launches.items[1].uri) "The $kind worker lost request data."
            if ($kind -eq 'post') {
                Assert-True ($launches.items[0].body -ceq $launches.items[0].uri -and $launches.items[1].body -ceq $launches.items[1].uri) 'The API worker lost its file-backed request body.'
            }
            foreach ($launch in $launches.items) {
                $argStr = if ($launch.arguments -is [string]) { $launch.arguments } else { $launch.arguments -join ' ' }
                $expectedStr = if ($expectedArgs -is [string]) { $expectedArgs } else { $expectedArgs -join ' ' }
                Assert-True ($launch.executable -ceq $installedShell -and $argStr -ceq $expectedStr -and (-not $argStr.Contains($forbiddenEncodedFlag))) "The $kind worker did not launch fixed -File -InternalWorker $expectedMode using the installed PowerShell: $argStr"
            }
            Assert-True (($launches.items[0].arguments -join ' ') -ceq ($launches.items[1].arguments -join ' ')) "Request data changed the $kind worker program."
        }
    }
}
finally {
    . "$PSScriptRoot\..\helpers\ReliabilityCleanup.ps1"
}
