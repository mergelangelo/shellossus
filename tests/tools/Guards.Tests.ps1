$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\TestHelpers.ps1"

$envData = New-TestEnvironment
$testRoot = $envData.TestRoot
$workspacePath = $envData.Workspace

try {
    . "$PSScriptRoot\..\helpers\ToolInput.ps1"
    # Regression (Item 14): Convert-IgnorePatternToRule supports character classes [...] in .gitignore.
    $ccRules = @(
        (Convert-IgnorePatternToRule -Line '*.[ch]'),
        (Convert-IgnorePatternToRule -Line '[Bb]uild/'),
        (Convert-IgnorePatternToRule -Line 'file[0-9].log'),
        (Convert-IgnorePatternToRule -Line '[!a-z].tmp')
    )
    Assert-True (Test-PathIgnored -RelativePath 'src/main.c' -IsDir $false -Rules $ccRules) 'Character class *.[ch] failed to match src/main.c.'
    Assert-True (Test-PathIgnored -RelativePath 'include/util.h' -IsDir $false -Rules $ccRules) 'Character class *.[ch] failed to match include/util.h.'
    Assert-True (-not (Test-PathIgnored -RelativePath 'src/main.cpp' -IsDir $false -Rules $ccRules)) 'Character class *.[ch] falsely matched src/main.cpp.'
    Assert-True (Test-PathIgnored -RelativePath 'Build' -IsDir $true -Rules $ccRules) 'Character class [Bb]uild/ failed to match Build/ directory.'
    Assert-True (Test-PathIgnored -RelativePath 'build' -IsDir $true -Rules $ccRules) 'Character class [Bb]uild/ failed to match build/ directory.'
    Assert-True (-not (Test-PathIgnored -RelativePath 'rebuild' -IsDir $true -Rules $ccRules)) 'Character class [Bb]uild/ falsely matched rebuild/ directory.'
    Assert-True (Test-PathIgnored -RelativePath 'logs/file7.log' -IsDir $false -Rules $ccRules) 'Character class file[0-9].log failed to match logs/file7.log.'
    Assert-True (Test-PathIgnored -RelativePath '9.tmp' -IsDir $false -Rules $ccRules) 'Negated character class [!a-z].tmp failed to match 9.tmp.'
    Assert-True (-not (Test-PathIgnored -RelativePath 'a.tmp' -IsDir $false -Rules $ccRules)) 'Negated character class [!a-z].tmp falsely matched a.tmp.'

    # Regression (Item 15): build.ps1 rejects non-ASCII characters in source/test .ps1 files instead of silently replacing them with '?'.
    $badBuildDir = Join-Path $testRoot 'bad-ascii-build'
    $badSrcDir = Join-Path $badBuildDir 'src'
    New-Item -ItemType Directory -Path $badSrcDir -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'build.ps1') -Destination (Join-Path $badBuildDir 'build.ps1') -Force
    $nonAsciiChar = [string][char]0x0410
    Set-Content -LiteralPath (Join-Path $badSrcDir 'Config.ps1') -Value ("# Non-ASCII: " + $nonAsciiChar) -Encoding UTF8
    $buildThrew = $false
    $buildErrText = ''
    try {
        & (Join-Path $badBuildDir 'build.ps1')
    }
    catch {
        $buildThrew = $true
        $buildErrText = [string]$_.Exception.Message
    }
    Assert-True ($buildThrew -and $buildErrText -like '*Non-ASCII character U+0410*' -and $buildErrText -like '*7-bit ASCII*') "build.ps1 did not fail on non-ASCII source file. Error: $buildErrText"

    # Regression (Item 16): read_file streams files in batches (-ReadCount) and accurately slices across batch boundaries.
    $batchedFile = Join-Path $workspacePath 'batched1250.txt'
    $batchedLines = 1..1250 | ForEach-Object { "row-$_" }
    Set-Content -LiteralPath $batchedFile -Value ($batchedLines -join "`n") -Encoding UTF8 -NoNewline
    $call = @{ id = 'rf-batch'; function = @{ name = 'read_file'; arguments = '{"path":"batched1250.txt","start_line":498,"max_lines":6}' } }
    $batchReadRes = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    $batchReturnedLines = @($batchReadRes.text -split "`n")
    Assert-True ($batchReadRes.total_lines -eq 1250 -and $batchReadRes.start_line -eq 498 -and $batchReadRes.end_line -eq 503 -and $batchReadRes.truncated -and $batchReadRes.next_start_line -eq 504) 'read_file across 500-line batch boundary returned wrong pagination metadata.'
    Assert-True ($batchReturnedLines.Count -eq 6 -and $batchReturnedLines[0] -eq 'row-498' -and $batchReturnedLines[2] -eq 'row-500' -and $batchReturnedLines[3] -eq 'row-501' -and $batchReturnedLines[5] -eq 'row-503') 'read_file across 500-line batch boundary returned wrong lines.'
    $fnReadDef = [string](Get-Command -Name 'Invoke-AgentReadFile').Definition
    Assert-True ($fnReadDef -match '-ReadCount\s+500') 'Invoke-AgentReadFile should stream lines using Get-Content -ReadCount 500.'

    # Regression (Item 17): Read-DirectoryIgnoreRules caches compiled rules by file fingerprint and invalidates on modification/deletion.
    $cacheIgDir = Join-Path $workspacePath 'igcache-test'
    New-Item -ItemType Directory -Path $cacheIgDir -Force | Out-Null
    $cacheIgFile = Join-Path $cacheIgDir '.gitignore'
    Set-Content -LiteralPath $cacheIgFile -Value '*.cached1' -Encoding UTF8
    $rulesV1 = @(Read-DirectoryIgnoreRules -RootFull $workspacePath -DirFull $cacheIgDir)
    Assert-True ($rulesV1.Count -eq 1 -and $rulesV1[0].pattern -eq '*.cached1') 'Read-DirectoryIgnoreRules failed initial read.'
    Assert-True ($null -ne $script:IgnoreRulesCache -and $script:IgnoreRulesCache.Count -ge 1) 'Read-DirectoryIgnoreRules did not populate $script:IgnoreRulesCache.'
    $rulesV1Cached = @(Read-DirectoryIgnoreRules -RootFull $workspacePath -DirFull $cacheIgDir)
    Assert-True ($rulesV1Cached.Count -eq 1 -and $rulesV1Cached[0].regex -ceq $rulesV1[0].regex) 'Read-DirectoryIgnoreRules cache hit returned different rules.'
    Set-Content -LiteralPath $cacheIgFile -Value @('*.cached1', '*.cached2') -Encoding UTF8
    $rulesV2 = @(Read-DirectoryIgnoreRules -RootFull $workspacePath -DirFull $cacheIgDir)
    Assert-True ($rulesV2.Count -eq 2 -and $rulesV2[1].pattern -eq '*.cached2') 'Read-DirectoryIgnoreRules did not invalidate cache when .gitignore changed.'
    Remove-Item -LiteralPath $cacheIgFile -Force
    $rulesV3 = @(Read-DirectoryIgnoreRules -RootFull $workspacePath -DirFull $cacheIgDir)
    Assert-True ($rulesV3.Count -eq 0) 'Read-DirectoryIgnoreRules did not invalidate cache when .gitignore was deleted.'
    Remove-Item -LiteralPath $cacheIgDir -Recurse -Force

    # Regression: Format-AskUserArguments and Format-MemoryArguments preserve unknown arguments and non-string types for validation.
    $unknownAskRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'ask-unk'; function = @{ name = 'ask_user'; arguments = '{"question":"Continue?","unexpected_param":123}' } } | ConvertFrom-Json
    Assert-True ($unknownAskRes.error -like '*Unknown argument*unexpected_param*') "ask_user did not reject unknown argument: $($unknownAskRes.error)"
    $unknownMemRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'mem-unk'; function = @{ name = 'memory'; arguments = '{"action":"view","unexpected_param":123}' } } | ConvertFrom-Json
    Assert-True ($unknownMemRes.error -like '*Unknown argument*unexpected_param*') "memory did not reject unknown argument: $($unknownMemRes.error)"
    $badTypeMemRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'mem-type'; function = @{ name = 'memory'; arguments = '{"action":"append","content":12345}' } } | ConvertFrom-Json
    Assert-True ($badTypeMemRes.error -like '*must be a string*') "memory did not reject non-string content: $($badTypeMemRes.error)"

    # Regression: Request-AgentWebConfirmation 'a' ([a]ll) sets $script:AutoApproveWeb = $true without escalating $script:AgentPermission to AutoEdit.
    $savedPermWebAll = $script:AgentPermission
    $savedAutoWebAll = $script:AutoApproveWeb
    $savedApprovalWebAll = $script:approval
    try {
        $script:AgentPermission = 'Ask'
        $script:AutoApproveWeb = $false
        $script:approval = 'a'
        $webConf1 = Request-AgentWebConfirmation -ToolName 'fetch_url' -Target 'https://example.com/1'
        Assert-True ($webConf1.approved -and $script:AutoApproveWeb -eq $true) 'Entering a at web confirmation did not set $script:AutoApproveWeb = $true.'
        Assert-True ($script:AgentPermission -eq 'Ask') "Entering a at web confirmation must not escalate AgentPermission to AutoEdit (got $($script:AgentPermission))."
        $promptsBeforeWeb2 = $script:prompts
        $script:approval = 'n'
        $webConf2 = Request-AgentWebConfirmation -ToolName 'fetch_url' -Target 'https://example.com/2'
        Assert-True ($webConf2.approved -and $script:prompts -eq $promptsBeforeWeb2) 'Subsequent web request was not auto-approved when $script:AutoApproveWeb is true.'
    }
    finally {
        $script:AgentPermission = $savedPermWebAll
        $script:AutoApproveWeb = $savedAutoWebAll
        $script:approval = $savedApprovalWebAll
    }

    # Regression: Test-SafeWebUrl blocks IPv4-compatible/mapped IPv6, hex-encoded private IPv4 in IPv6, and NAT64 prefix.
    foreach ($ipv6SsrfUrl in @(
        'http://[::127.0.0.1]/',
        'http://[::ffff:127.0.0.1]/',
        'http://[::10.0.0.1]/',
        'http://[::192.168.1.1]/',
        'http://[::169.254.169.254]/',
        'http://[::172.16.0.1]/',
        'http://[::7f00:1]/',
        'http://[::ffff:7f00:1]/',
        'http://[0:0:0:0:0:0:7f00:1]/',
        'http://[0:0:0:0:0:ffff:7f00:1]/',
        'http://[64:ff9b::127.0.0.1]/',
        'http://[64:ff9b::7f00:1]/'
    )) {
        $v6Blocked = $false
        try {
            $null = Test-SafeWebUrl -Url $ipv6SsrfUrl
        }
        catch {
            $v6Blocked = $true
        }
        Assert-True $v6Blocked "Test-SafeWebUrl failed to block IPv6 SSRF URL: $ipv6SsrfUrl"
    }

    # Regression: Invoke-AgentWebDownload scrubs SHELLOSSUS_API_KEY and OPENAI_API_KEY during download and restores them in finally.
    $savedEnvS = $env:SHELLOSSUS_API_KEY
    $savedEnvO = $env:OPENAI_API_KEY
    $script:leakedKeysDuringWeb = $true
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $script:leakedKeysDuringWeb = ([bool]$env:SHELLOSSUS_API_KEY -or [bool]$env:OPENAI_API_KEY)
        Set-Content -LiteralPath $OutFile -Value 'ok' -Encoding UTF8 -NoNewline
    }
    $dlTmp = New-AgentTempFile
    $script:WebDownloadUseHostCommand = $true
    try {
        $env:SHELLOSSUS_API_KEY = 'sec-s'
        $env:OPENAI_API_KEY = 'sec-o'
        Invoke-AgentWebDownload -Uri 'https://example.com/test' -OutFile $dlTmp.FullName
        Assert-True (-not $script:leakedKeysDuringWeb) 'Invoke-AgentWebDownload did not scrub API keys from environment during download.'
        Assert-True ($env:SHELLOSSUS_API_KEY -eq 'sec-s' -and $env:OPENAI_API_KEY -eq 'sec-o') 'Invoke-AgentWebDownload did not restore API keys after download.'
    }
    finally {
        $env:SHELLOSSUS_API_KEY = $savedEnvS
        $env:OPENAI_API_KEY = $savedEnvO
        Remove-Variable -Name WebDownloadUseHostCommand -Scope Script -ErrorAction SilentlyContinue
        Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $dlTmp.FullName -Force -ErrorAction SilentlyContinue
    }

    # Regression: Wait-AgentProcessWithSpinner clamps long status labels to terminal width without [Math]::Max.
    $script:clampedSpinOut = @()
    $script:spinFakeProc = @{ Id = 0; HasExited = $false; ExitCode = 0 }
    $script:spinPolls = 0
    $savedGetTerminalWidth = ${function:Get-TerminalWidth}
    function Get-TerminalWidth { return 40 }
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
        $script:clampedSpinOut += (($Object | ForEach-Object { [string]$_ }) -join ' ')
    }
    function Start-Sleep {
        param($Seconds, $Milliseconds)
        $script:spinPolls++
        if ($script:spinPolls -ge 1) { $script:spinFakeProc.HasExited = $true }
    }
    try {
        $script:OutputMode = 'text'
        $veryLongLabel = 'Waiting for subagent with an extremely long status label that exceeds forty columns'
        Wait-AgentProcessWithSpinner -Process $script:spinFakeProc -StatusLabel $veryLongLabel -TimeoutSec 10 -PollMs 10
        $visFrame = (Strip-AnsiCodes -Text $script:clampedSpinOut[0]).TrimStart("`r")
        Assert-True ($visFrame.Length -le 39) "Wait-AgentProcessWithSpinner did not clamp spinner line to (Get-TerminalWidth) - 1 (got length $($visFrame.Length): $visFrame)."
    }
    finally {
        ${function:Get-TerminalWidth} = $savedGetTerminalWidth
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        Remove-Item Function:\Start-Sleep -ErrorAction SilentlyContinue
    }

    # Regression: Get-SubagentToolNames excludes write/exec/state/interactive tools for ReadOnly subagents,
    # excludes web tools in non-interactive ReadOnly mode when AutoApproveWeb is false, and Invoke-SubagentInProcess
    # isolates parent $script:ActiveSessionTodos and $parentState.todos from craft subagent todo calls.
    $savedPermSubTodo = $script:AgentPermission
    $savedModeSubTodo = $script:OutputMode
    $savedAutoWebSubTodo = $script:AutoApproveWeb
    $savedStateSubTodo = $script:ActiveState
    $savedTodosSubTodo = @($script:ActiveSessionTodos)
    try {
        $script:AgentPermission = 'AutoEdit'
        $script:OutputMode = 'text'
        $script:AutoApproveWeb = $false
        $reconRole = Resolve-AgentRole -Name 'recon' -Root $workspacePath -ConfigDir ''
        $auditRole = Resolve-AgentRole -Name 'audit' -Root $workspacePath -ConfigDir ''
        $reconTools = @(Get-SubagentToolNames -Role $reconRole)
        $auditTools = @(Get-SubagentToolNames -Role $auditRole)
        foreach ($excludedTool in @('write_file', 'edit_file', 'run_command', 'memory', 'todo', 'ask_user', 'run_agent')) {
            Assert-True ($reconTools -notcontains $excludedTool) "recon ReadOnly subagent exposed $excludedTool."
            Assert-True ($auditTools -notcontains $excludedTool) "audit ReadOnly subagent exposed $excludedTool."
        }
        Assert-True (($reconTools -contains 'read_file') -and ($reconTools -contains 'fetch_url') -and ($reconTools -contains 'web_search')) 'Interactive ReadOnly recon subagent should retain read_file, fetch_url, and web_search.'

        $nonInteractiveRoTools = @(Get-SubagentToolNames -Role $reconRole -ForceReadOnly -NonInteractive)
        Assert-True (($nonInteractiveRoTools -notcontains 'fetch_url') -and ($nonInteractiveRoTools -notcontains 'web_search')) 'Get-SubagentToolNames -ForceReadOnly -NonInteractive did not exclude fetch_url and web_search when AutoApproveWeb is false.'
        Assert-True (($nonInteractiveRoTools -contains 'list_files') -and ($nonInteractiveRoTools -contains 'read_file') -and ($nonInteractiveRoTools -contains 'find_files') -and ($nonInteractiveRoTools -contains 'grep_files')) 'Get-SubagentToolNames -ForceReadOnly -NonInteractive dropped core workspace read tools.'

        $script:OutputMode = 'json'
        $parentTodoList = @(@{ content = 'Parent task 1'; status = 'in_progress' }, @{ content = 'Parent task 2'; status = 'pending' })
        $parentStateForSubTodo = @{
            session_id = 'parent-todo-sess'
            workspace = $workspacePath
            model = 'test-model'
            messages = @(@{ role = 'system'; content = 'sys' })
            todos = @($parentTodoList)
        }
        $script:ActiveState = $parentStateForSubTodo
        $script:ActiveSessionTodos = @($parentTodoList)
        $script:subTodoStep = 0
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $script:subTodoStep++
            if ($script:subTodoStep -eq 1) {
                $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                    content = ''
                    tool_calls = @(@{ id = 'sub-td-1'; type = 'function'; function = @{ name = 'todo'; arguments = '{"todos":[{"content":"Subagent local step","status":"completed"}]}' } })
                } }) } | ConvertTo-Json -Depth 10 -Compress
            }
            elseif ($script:subTodoStep -eq 2) {
                $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Craft subagent finished' } }) } | ConvertTo-Json -Depth 10 -Compress
            }
            elseif ($script:subTodoStep -eq 3) {
                $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                    content = ''
                    tool_calls = @(@{ id = 'sub-td-2'; type = 'function'; function = @{ name = 'todo'; arguments = '{"todos":[{"content":"Subagent failing step","status":"in_progress"}]}' } })
                } }) } | ConvertTo-Json -Depth 10 -Compress
            }
            else {
                throw 'Subagent failed after updating todo'
            }
            Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
        }
        $craftTodoRes = Invoke-AgentTool -Root $workspacePath -Call @{
            id = 'sub-craft-todo'
            function = @{ name = 'run_agent'; arguments = '{"role":"craft","prompt":"Run subagent with local todo"}' }
        } | ConvertFrom-Json
        Assert-True ($craftTodoRes.status -eq 'completed') 'Craft subagent with todo call did not complete.'
        Assert-True ($script:ActiveSessionTodos.Count -eq 2 -and $script:ActiveSessionTodos[0].content -eq 'Parent task 1' -and $script:ActiveSessionTodos[1].content -eq 'Parent task 2') 'Craft subagent todo call overwrote parent $script:ActiveSessionTodos.'
        Assert-True ($parentStateForSubTodo.todos.Count -eq 2 -and $parentStateForSubTodo.todos[0].content -eq 'Parent task 1' -and $parentStateForSubTodo.todos[1].content -eq 'Parent task 2') 'Craft subagent todo call overwrote $parentState.todos.'
        Assert-True ($script:ActiveState -eq $parentStateForSubTodo) 'Invoke-SubagentInProcess did not restore $script:ActiveState.'

        $craftFailRes = Invoke-AgentTool -Root $workspacePath -Call @{
            id = 'sub-craft-todo-fail'
            function = @{ name = 'run_agent'; arguments = '{"role":"craft","prompt":"Run failing subagent with local todo"}' }
        } | ConvertFrom-Json
        Assert-True ([bool]$craftFailRes.error) 'Expected failing craft subagent to return an error.'
        Assert-True ($script:ActiveSessionTodos.Count -eq 2 -and $script:ActiveSessionTodos[0].content -eq 'Parent task 1' -and $script:ActiveSessionTodos[1].content -eq 'Parent task 2') 'Failing craft subagent todo call corrupted parent $script:ActiveSessionTodos.'
        Assert-True ($parentStateForSubTodo.todos.Count -eq 2 -and $parentStateForSubTodo.todos[0].content -eq 'Parent task 1' -and $parentStateForSubTodo.todos[1].content -eq 'Parent task 2') 'Failing craft subagent todo call corrupted $parentState.todos.'
    }
    finally {
        Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
        $script:AgentPermission = $savedPermSubTodo
        $script:OutputMode = $savedModeSubTodo
        $script:AutoApproveWeb = $savedAutoWebSubTodo
        $script:ActiveState = $savedStateSubTodo
        $script:ActiveSessionTodos = $savedTodosSubTodo
    }

    # Regression (Task 4): Clear-AgentUndoBackups removes temporary backup files across UndoEntries and Writes.
    $tmpBak1 = New-AgentTempFile
    $tmpBak2 = New-AgentTempFile
    $tmpBak3 = New-AgentTempFile
    Assert-True ((Test-Path -LiteralPath $tmpBak1.FullName) -and (Test-Path -LiteralPath $tmpBak2.FullName) -and (Test-Path -LiteralPath $tmpBak3.FullName)) 'New-AgentTempFile did not create temporary backup files.'
    $mockUndoEntries = @(
        $null,
        @{ writes = @($null, @{ action = 'created'; backup = $null }, @{ action = 'modified'; backup = $tmpBak1.FullName }) },
        @{ writes = @(@{ action = 'modified'; backup = $tmpBak2.FullName }) }
    )
    $mockWrites = @(
        $null,
        @{ action = 'modified'; backup = $tmpBak3.FullName }
    )
    Clear-AgentUndoBackups -UndoEntries $mockUndoEntries -Writes $mockWrites
    Assert-True ((-not (Test-Path -LiteralPath $tmpBak1.FullName)) -and (-not (Test-Path -LiteralPath $tmpBak2.FullName)) -and (-not (Test-Path -LiteralPath $tmpBak3.FullName))) 'Clear-AgentUndoBackups did not remove all backup files in UndoEntries and Writes.'
}
finally {
    Remove-TestEnvironment -Env $envData
}
