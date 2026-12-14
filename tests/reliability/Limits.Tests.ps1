param([switch]$ConstrainedLanguage)
. "$PSScriptRoot\..\helpers\ReliabilitySetup.ps1"
try {
    # Page all matches, including inside a file and across file boundaries.
    $grepDir = Join-Path $workspacePath 'pages'
    New-Item -ItemType Directory -Path $grepDir | Out-Null
    Set-Content -LiteralPath (Join-Path $grepDir 'a.txt') -Value @('hit a1', 'gap', 'hit a3', 'hit a4') -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $grepDir 'b.txt') -Value @('gap', 'hit b2', 'hit b3') -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $grepDir 'c.txt') -Value 'hit c1' -Encoding UTF8
    foreach ($pageSize in @(1, 2, 3, 6, 7)) {
        $offset = 0
        $line = 1
        $seen = @()
        $pages = 0
        do {
            $argsJson = @{ path = 'pages'; pattern = 'hit'; literal = $true; limit = $pageSize; file_offset = $offset; start_line = $line; context_lines = 1 } | ConvertTo-Json -Compress
            $page = Invoke-AgentTool -Root $workspacePath -Call @{ function = @{ name = 'grep_files'; arguments = $argsJson } } | ConvertFrom-Json
            Assert-True (-not $page.error) "Search failed: $($page.error)"
            foreach ($hit in $page.matches) { $seen += "$($hit.file):$($hit.line_number)" }
            $pages++
            Assert-True ($pages -le 10) 'Search pagination did not terminate.'
            if ($page.truncated) {
                Assert-True ($null -ne $page.next_file_offset -and $page.next_start_line -ge 1) 'Truncated search has no continuation cursor.'
                Assert-True ($page.next_file_offset -gt $offset -or ($page.next_file_offset -eq $offset -and $page.next_start_line -gt $line)) 'Search cursor did not advance.'
                $offset = $page.next_file_offset
                $line = $page.next_start_line
            }
        } while ($page.truncated)
        Assert-True (($seen -join ',') -eq 'a.txt:1,a.txt:3,a.txt:4,b.txt:2,b.txt:3,c.txt:1') 'Search pagination lost or duplicated matches.'
        Assert-True ($null -eq $page.next_file_offset -and $null -eq $page.next_start_line) 'Complete search returned a continuation cursor.'
    }
    $single = Invoke-AgentTool -Root $workspacePath -Call @{ function = @{ name = 'grep_files'; arguments = '{"path":"pages/a.txt","pattern":"hit","limit":2,"start_line":3}' } } | ConvertFrom-Json
    Assert-True ($single.matches.Count -eq 2 -and $single.matches[0].line_number -eq 3 -and -not $single.truncated) 'Single-file start_line or exact-limit completion failed.'
    $badLine = Invoke-AgentTool -Root $workspacePath -Call @{ function = @{ name = 'grep_files'; arguments = '{"path":"pages","pattern":"hit","start_line":0}' } } | ConvertFrom-Json
    Assert-True ($badLine.error -like '*start_line*') 'Search accepted an invalid line cursor.'

    # Limits fail before parsing or side effects, including with multi-byte input.
    & {
        function Assert-LimitError {
            param([scriptblock]$Action, [string]$Expected)
            try { $null = & $Action }
            catch {
                Assert-True ($_.Exception.Message -like $Expected) "Expected $Expected, got $($_.Exception.Message)"
                return
            }
            throw "Expected $Expected."
        }

        $accent = [string][char]0x00E9
        $emoji = [string][char]0xD83D + [char]0xDE00
        Assert-True ((Get-AgentUtf8ByteCount ('a' + $accent + $emoji)) -eq 7) 'UTF-8 byte count lost a multi-byte character.'
        $head = Invoke-TruncateHead -Content ($accent + "`nabc") -MaxBytes 3
        $tail = Invoke-TruncateTail -Content ('a' + $emoji + $accent) -MaxBytes 5
        Assert-True ($head.content -ceq $accent -and $head.output_bytes -eq 2 -and $head.total_bytes -eq 6) 'Head byte truncation was incorrect.'
        Assert-True ($tail.content -ceq $accent -and $tail.output_bytes -eq 2 -and $tail.total_bytes -eq 7) 'Tail split a surrogate pair.'

        $limits = @{
            AgentMaxApiResponseBytes = 3
            AgentMaxToolArgumentBytes = 3
            AgentMaxBatchEdits = 1
            AgentMaxMemoryBytes = 4
            AgentMaxWalkEntries = 3
            AgentMaxSessionBytes = 3
            AgentMaxSessionRecords = 1
            AgentMaxTreeEntries = 1
            AgentMaxUndoFrames = 1
            AgentMaxTurnToolCalls = 2
            AgentMaxDiagnosticsEntries = 1
        }
        $savedLimits = @{}
        foreach ($key in $limits.Keys) { $savedLimits[$key] = Get-Variable -Name $key -Scope Script -ValueOnly }
        $root = Join-Path $workspacePath 'resource-limits'
        New-Item -ItemType Directory -Path $root | Out-Null
        try {
            foreach ($key in $limits.Keys) { Set-Variable -Name $key -Scope Script -Value $limits[$key] }
            $invalid = Join-Path $root 'invalid.jsonl'
            Set-AgentUtf8Content -LiteralPath $invalid -Value ($accent * 2)
            Assert-LimitError { Read-AgentApiResponse -Path $invalid } '*3-byte limit*'
            Assert-LimitError { Get-AgentSessionCandidate -SessionFile $invalid } '*3-byte limit*'
            Assert-LimitError { Assert-AgentToolArgumentSize -RawArguments ($accent * 2) } '*3-byte limit*'
            Assert-LimitError { ConvertFrom-AgentSessionLines -Lines @('x', 'y') } '*1-record limit*'
            Assert-LimitError { Format-EditArguments -Arguments @{ edits = @(@{}, @{}) } } '*at most 1 operations*'

            $session = Join-Path $root 'save.jsonl'
            $tree = @{ messages = @(@{ role = 'user'; content = 'first' }); tree_entries = @() }
            Assert-LimitError { Save-AgentSession -SessionFile $session -State $tree } '*record or byte limit*'
            Assert-True (-not (Test-Path -LiteralPath $session)) 'Oversized save left a session file.'
            Assert-LimitError { Save-AgentSession -State $tree } '*record or byte limit*'
            $tree.messages += @{ role = 'assistant'; content = 'second' }
            Assert-LimitError { Ensure-SessionTree -State $tree } '*1-entry limit*'
            Assert-True ($tree.tree_entries.Count -eq 1 -and -not $tree.messages[1].id) 'Tree limit partially applied a new entry.'

            function Invoke-ShellCommand {
                param($Root, $Command)
                return @{ output = 'output'; exit_code = 0 }
            }
            $operator = @{ messages = @(@{ role = 'system'; content = 'system' }) }
            Invoke-ReplBangCommand -State $operator -InputText '!test' -RootPath $root
            Assert-True ($operator.messages.Count -eq 1) 'A shell result rejected by the session budget stayed in context.'

            $mem = Join-Path $root 'MEMORY.md'
            Assert-LimitError { Invoke-AgentMemory -Root $root -Arguments @{ action = 'set'; content = ($accent * 2) } } '*4-byte limit*'
            Set-AgentUtf8Content -LiteralPath $mem -Value ($accent * 3)
            Assert-LimitError { Invoke-AgentMemory -Root $root -Arguments @{ action = 'view' } } '*4-byte limit*'

            $old = @{ writes = @(@{ backup = $invalid }) }
            $recovery = @{ preserve_backups = $true; writes = @(@{ backup = $mem }) }
            $stack = @(Add-AgentUndoFrame -UndoStack @($old, $recovery) -Frame @{ writes = @() })
            Assert-True ($stack.Count -eq 1 -and -not $stack[0].preserve_backups -and (Test-Path -LiteralPath $mem) -and -not (Test-Path -LiteralPath $invalid)) 'Undo retention removed recovery data or leaked an ordinary backup.'

            $walkRoot = Join-Path $root 'walk'
            $nested = Join-Path $walkRoot 'nested'
            New-Item -ItemType Directory -Path $nested -Force | Out-Null
            foreach ($name in @('a.txt', 'b.txt')) {
                Set-Content -LiteralPath (Join-Path $walkRoot $name) -Value 'needle' -Encoding Ascii
                Set-Content -LiteralPath (Join-Path $nested $name) -Value 'needle' -Encoding Ascii
            }
            $walkItem = Get-Item -LiteralPath $walkRoot
            $script:AgentMaxWalkEntries = 10
            $find = Invoke-AgentFindFiles -Root $root -Path $walkRoot -Item $walkItem -Arguments @{ pattern = '*.txt'; limit = 1 } -ToolStart (Get-Date) | ConvertFrom-Json
            Assert-True ($find.truncation_reason -eq 'max_matches' -and $find.next_file_offset -eq 1 -and $find.files_scanned -eq 2 -and $find.total_files -eq 2 -and -not $find.total_files_exact) 'Find did not return a cursor at the first omitted match.'
            $findPage = Invoke-AgentFindFiles -Root $root -Path $walkRoot -Item $walkItem -Arguments @{ pattern = '*.txt'; limit = 2; file_offset = $find.next_file_offset } -ToolStart (Get-Date) | ConvertFrom-Json
            Assert-True ($findPage.next_file_offset -eq 4 -and $findPage.files_scanned -eq 4 -and $findPage.truncated) 'Find offset did not account for a nonmatching directory.'
            $findLast = Invoke-AgentFindFiles -Root $root -Path $walkRoot -Item $walkItem -Arguments @{ pattern = '*.txt'; limit = 1; file_offset = $findPage.next_file_offset } -ToolStart (Get-Date) | ConvertFrom-Json
            $paths = @($find.matches + $findPage.matches + $findLast.matches | ForEach-Object { $_.relative_path -replace '\\', '/' })
            Assert-True (($paths -join ',') -eq 'a.txt,b.txt,nested/a.txt,nested/b.txt') 'Find skipped or repeated matches across pages.'
            Assert-True ($findLast.total_files_exact -and $findLast.total_files -eq 5 -and $findLast.files_scanned -eq 1 -and -not $findLast.truncated -and $null -eq $findLast.next_file_offset) 'Find returned an inaccurate final page.'
            $emptyFind = Invoke-AgentFindFiles -Root $root -Path $walkRoot -Item $walkItem -Arguments @{ pattern = '*'; file_offset = 100 } -ToolStart (Get-Date) | ConvertFrom-Json
            Assert-True ($emptyFind.count -eq 0 -and $emptyFind.files_scanned -eq 0 -and -not $emptyFind.truncated) 'Find beyond the end should return an empty page.'
            Assert-LimitError { Invoke-AgentFindFiles -Root $root -Path $walkRoot -Item $walkItem -Arguments @{ pattern = '*'; file_offset = -1 } -ToolStart (Get-Date) } '*file_offset*'
            $script:AgentMaxWalkEntries = $limits.AgentMaxWalkEntries
            $findCapped = Invoke-AgentFindFiles -Root $root -Path $walkRoot -Item $walkItem -Arguments @{ pattern = '*.txt' } -ToolStart (Get-Date) | ConvertFrom-Json
            Assert-True ($findCapped.truncation_reason -eq 'max_entries' -and $findCapped.truncated -and -not $findCapped.total_files_exact -and $null -eq $findCapped.next_file_offset) 'Find returned an unusable cursor at the traversal cap.'
            $grep = Invoke-AgentGrepFiles -Root $root -Path $walkRoot -Item $walkItem -Arguments @{ pattern = '^needle$' } -ToolStart (Get-Date) | ConvertFrom-Json
            Assert-True ($find.count -eq 1 -and $find.entries_visited -eq 3 -and $find.truncated) 'Find visited the nested directory after reaching its result limit.'
            Assert-True ($grep.matches.Count -eq 2 -and $grep.truncation_reason -eq 'max_entries' -and -not $grep.total_files_exact -and $null -eq $grep.next_file_offset) 'Grep did not report the incomplete traversal.'

            $script:AgentMaxApiResponseBytes = $savedLimits.AgentMaxApiResponseBytes
            $script:AgentMaxTreeEntries = $savedLimits.AgentMaxTreeEntries
            $script:AgentMaxToolArgumentBytes = $savedLimits.AgentMaxToolArgumentBytes
            $calls = @{ replies = 0; tools = 0 }
            function Invoke-AgentHttpRequest {
                param($Uri, $ApiKey, $Body, $OutFile, $TimeoutSec, $StatusLabel)
                $calls.replies++
                $reply = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{ tool_calls = @(foreach ($n in 1..2) {
                    @{ id = "$($calls.replies)-$n"; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"walk/a.txt"}' } }
                }) } }) }
                Set-AgentUtf8Content -LiteralPath $OutFile -Value ($reply | ConvertTo-Json -Depth 8 -Compress)
            }
            function Invoke-AgentTool {
                param($Root, $Call)
                $calls.tools++
                return '{}'
            }
            $state = @{ messages = @(@{ role = 'system'; content = 'system' }, @{ role = 'user'; content = 'test' }) }
            Assert-LimitError { Invoke-AgentTurn -State $state -Endpoint 'https://example.invalid/v1' -ModelId 'test' -ApiKey 'fake' -Root $root -Steps 3 } '*2-tool-call limit*'
            Assert-True ($calls.replies -eq 2 -and $calls.tools -eq 2 -and (Test-ValidConversationBoundary -Messages $state.messages)) 'Turn call limit dispatched or recorded an overflowing batch.'
            Assert-True ($state.diagnostics_log.Count -eq 1 -and $state.diagnostics_log[0].step -eq 1) 'Diagnostic retention did not keep the newest step.'
        }
        finally {
            foreach ($key in $savedLimits.Keys) { Set-Variable -Name $key -Scope Script -Value $savedLimits[$key] }
        }
    }
}
finally {
    . "$PSScriptRoot\..\helpers\ReliabilityCleanup.ps1"
}
