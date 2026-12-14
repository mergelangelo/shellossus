$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\TestHelpers.ps1"

$envData = New-TestEnvironment
$testRoot = $envData.TestRoot
$workspacePath = $envData.Workspace

try {
    Set-Content -LiteralPath (Join-Path $workspacePath 'hello.txt') -Value 'hello' -Encoding UTF8
    $setupCfgFile = Join-Path $testRoot 'setup.env'
    Set-Content -LiteralPath $setupCfgFile -Value 'SHELLOSSUS_API_KEY=fake' -Encoding Ascii
    # Task 7: /import parses into temporary state. A broken JSONL reports the error and leaves the live session alone. A valid import still replaces the session and resets permission when -Permission was not passed.
    $task7SavedPerm = $script:AgentPermission
    $task7SavedMode = $script:OutputMode
    $task7SavedWeb = $script:AutoApproveWeb
    $task7SavedStartupSpecified = $script:StartupPermissionSpecified
    $task7SavedStartupPerm = $script:StartupAgentPermission
    $task7SavedCmd = $script:AutoApproveCommands
    $task7SavedTodos = @($script:ActiveSessionTodos)
    $task7Dir = Join-Path $testRoot 'task7-sessions'
    New-Item -ItemType Directory -Path $task7Dir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $workspacePath 'AGENTS.md') -Value 'TASK7-DISK-AGENTS' -Encoding UTF8
    $task7Good = Join-Path $task7Dir 'good.jsonl'
    $script:ActiveSessionTodos = @(@{ content = 'IMPORTED-TODO'; status = 'pending' })
    $task7GoodSrc = @{
        session_id = 'sess-task7-good'
        session_name = 'IMPORTED-NAME'
        leaf_id = 'e0001'
        messages = @(
            @{ role = 'system'; content = 'STALE-TASK7-SYSTEM' },
            @{ id = 'e0001'; parent_id = $null; role = 'user'; content = 'IMPORTED-USER' }
        )
        tree_entries = @(
            @{ id = 'e0001'; parent_id = $null; role = 'user'; content = 'IMPORTED-USER' },
            @{ id = 'e0009'; parent_id = 'e0001'; role = 'assistant'; content = 'IMPORTED-TREE' }
        )
        todos = @(@{ content = 'IMPORTED-TODO'; status = 'pending' })
    }
    Save-AgentSession -SessionFile $task7Good -State $task7GoodSrc -Workspace $workspacePath -Model 'imported-model' -SessionId 'sess-task7-good'
    $task7Bad = Join-Path $task7Dir 'broken.jsonl'
    $task7BadLines = @(Get-Content -LiteralPath $task7Good -Encoding UTF8)
    $task7BadLines += 'this is not json'
    Set-Content -LiteralPath $task7Bad -Value $task7BadLines -Encoding UTF8
    $global:task7Host = @()
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $Separator, $ForegroundColor, $BackgroundColor)
        $text = ($Object | ForEach-Object { [string]$_ }) -join ' '
        if ($text) { $global:task7Host = @($global:task7Host) + @($text) }
    }
    try {
        $script:OutputMode = 'text'
        $script:StartupPermissionSpecified = $false
        $script:StartupAgentPermission = 'Auto'
        $script:AgentPermission = 'AutoEdit'
        $script:AutoApproveWeb = $true
        $script:AutoApproveCommands = $true
        $script:ActiveSessionTodos = @(@{ content = 'LIVE-ACTIVE-TODO'; status = 'in_progress' })
        $task7Live = @{
            session_id = 'sess-task7-live'
            session_name = 'LIVE-NAME'
            parent_session = 'sess-task7-parent'
            leaf_id = 'live-leaf'
            workspace = $workspacePath
            model = 'live-model'
            messages = @(
                @{ role = 'system'; content = 'LIVE-SYSTEM' },
                @{ role = 'user'; content = 'LIVE-USER' }
            )
            tree_entries = @(
                @{ id = 'live-leaf'; parent_id = $null; role = 'user'; content = 'LIVE-TREE' }
            )
            todos = @(
                @{ content = 'LIVE-TODO'; status = 'pending' }
            )
        }
        $task7Fail = Invoke-ReplImportCommand -State $task7Live -RootPath $workspacePath -SessionFile '' -Model 'live-model' -UndoStack @() -ImportArg $task7Bad
        Assert-True ([string]$task7Live.session_name -eq 'LIVE-NAME') 'Failed /import changed the live session name.'
        Assert-True (@($task7Live.tree_entries).Count -eq 1 -and [string]$task7Live.tree_entries[0].id -eq 'live-leaf' -and [string]$task7Live.tree_entries[0].content -eq 'LIVE-TREE') 'Failed /import changed the live tree.'
        Assert-True (@($task7Live.todos).Count -eq 1 -and [string]$task7Live.todos[0].content -eq 'LIVE-TODO' -and [string]$task7Live.todos[0].status -eq 'pending') 'Failed /import changed the live todo.'
        Assert-True (@($task7Live.messages).Count -eq 2 -and [string]$task7Live.messages[0].content -eq 'LIVE-SYSTEM' -and [string]$task7Live.messages[1].role -eq 'user' -and [string]$task7Live.messages[1].content -eq 'LIVE-USER') 'Failed /import changed the live messages.'
        Assert-True (@($script:ActiveSessionTodos).Count -eq 1 -and [string]$script:ActiveSessionTodos[0].content -eq 'LIVE-ACTIVE-TODO' -and [string]$script:ActiveSessionTodos[0].status -eq 'in_progress') 'Failed /import changed ActiveSessionTodos.'
        Assert-True ([string]$task7Live.session_id -eq 'sess-task7-live' -and [string]$task7Live.parent_session -eq 'sess-task7-parent' -and [string]$task7Live.leaf_id -eq 'live-leaf') 'Failed /import changed live session identity.'
        Assert-True ([string]$task7Fail.session_file -eq '') 'Failed /import adopted the broken session file.'
        $task7FailText = $global:task7Host -join "`n"
        Assert-True ($task7FailText -like '*Import failed*') "Failed /import did not report the error: $task7FailText"
        Assert-True ($task7FailText -notlike '*Imported session*') 'Failed /import reported success.'
        Assert-True ($script:AgentPermission -eq 'AutoEdit' -and $script:AutoApproveWeb -eq $true -and $script:AutoApproveCommands -eq $true) 'Failed /import reset permission or web approval.'

        $global:task7Host = @()
        $script:StartupPermissionSpecified = $false
        $script:StartupAgentPermission = 'Auto'
        $script:AgentPermission = 'Auto'
        $script:AutoApproveWeb = $true
        $script:AutoApproveCommands = $true
        $script:ActiveSessionTodos = @(@{ content = 'LIVE-ACTIVE-TODO'; status = 'in_progress' })
        $task7LiveOk = @{
            session_id = 'sess-task7-live'
            session_name = 'LIVE-NAME'
            parent_session = 'sess-task7-parent'
            leaf_id = 'live-leaf'
            workspace = $workspacePath
            model = 'live-model'
            messages = @(
                @{ role = 'system'; content = 'LIVE-SYSTEM' },
                @{ role = 'user'; content = 'LIVE-USER' }
            )
            tree_entries = @(
                @{ id = 'live-leaf'; parent_id = $null; role = 'user'; content = 'LIVE-TREE' }
            )
            todos = @(
                @{ content = 'LIVE-TODO'; status = 'pending' }
            )
        }
        $task7Ok = Invoke-ReplImportCommand -State $task7LiveOk -RootPath $workspacePath -SessionFile '' -Model 'live-model' -UndoStack @() -ImportArg $task7Good
        Assert-True ([string]$task7Ok.state.session_name -eq 'IMPORTED-NAME') 'Valid /import did not replace the session name.'
        $task7TreeText = (@($task7Ok.state.tree_entries | ForEach-Object { [string]$_.content }) -join "`n")
        Assert-True (($task7TreeText -like '*IMPORTED-TREE*') -and ($task7TreeText -notlike '*LIVE-TREE*')) 'Valid /import did not replace the session tree.'
        Assert-True (@($task7Ok.state.todos).Count -eq 1 -and [string]$task7Ok.state.todos[0].content -eq 'IMPORTED-TODO') 'Valid /import did not replace the session todo.'
        Assert-True (@($script:ActiveSessionTodos).Count -eq 1 -and [string]$script:ActiveSessionTodos[0].content -eq 'IMPORTED-TODO') 'Valid /import did not replace ActiveSessionTodos.'
        $task7OkUsers = @($task7Ok.state.messages | Where-Object { $_.role -eq 'user' -and [string]$_.content -eq 'IMPORTED-USER' })
        $task7OkLiveLeft = @($task7Ok.state.messages | Where-Object { [string]$_.content -eq 'LIVE-USER' })
        Assert-True ($task7OkUsers.Count -eq 1 -and $task7OkLiveLeft.Count -eq 0) 'Valid /import did not replace the live user message.'
        Assert-True ($script:AgentPermission -eq 'Ask' -and $script:AutoApproveWeb -eq $false -and $script:AutoApproveCommands -eq $false) "Valid /import without -Permission left permission=$($script:AgentPermission) web=$($script:AutoApproveWeb) commands=$($script:AutoApproveCommands)."
        $task7Sys = [string]$task7Ok.state.messages[0].content
        Assert-True ($task7Ok.state.messages[0].role -eq 'system' -and $task7Sys.Contains('TASK7-DISK-AGENTS') -and (-not $task7Sys.Contains('STALE-TASK7-SYSTEM')) -and $task7Sys.Contains('Permission mode: Ask.')) 'Valid /import did not rebuild the system prompt from disk and reset permission.'
        $task7OkText = $global:task7Host -join "`n"
        Assert-True ($task7OkText -like '*Imported session*') "Valid /import did not report success: $task7OkText"
    }
    finally {
        $script:AgentPermission = $task7SavedPerm
        $script:OutputMode = $task7SavedMode
        $script:AutoApproveWeb = $task7SavedWeb
        $script:StartupPermissionSpecified = $task7SavedStartupSpecified
        $script:StartupAgentPermission = $task7SavedStartupPerm
        $script:AutoApproveCommands = $task7SavedCmd
        $script:ActiveSessionTodos = @($task7SavedTodos)
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
    }

    # Task 8: a -Session file that does not exist yet is the path run_command publishes.
    $task8Dir = Join-Path $testRoot 'task8-sessions'
    New-Item -ItemType Directory -Path $task8Dir -Force | Out-Null
    $task8Missing = Join-Path $task8Dir 'fresh-task8.jsonl'
    $task8Out = Join-Path $task8Dir 'published-env.txt'
    Assert-True (-not (Test-Path -LiteralPath $task8Missing)) 'Task 8 fixture session file already existed.'
    $task8SavedEnvFile = $env:SHELLOSSUS_SESSION_FILE
    $env:SHELLOSSUS_SESSION_FILE = 'stale-task8-session-file'
    $task8Cmd = '!Set-Content -LiteralPath "' + $task8Out + '" -Value $env:SHELLOSSUS_SESSION_FILE -Encoding ascii'
    $global:task8Queue = @($task8Cmd, '/exit')
    function global:Read-Host {
        param($Prompt)
        if (-not $global:task8Queue -or $global:task8Queue.Count -eq 0) { return '/exit' }
        $next = $global:task8Queue[0]
        if ($global:task8Queue.Count -eq 1) { $global:task8Queue = @() }
        else { $global:task8Queue = @($global:task8Queue[1..($global:task8Queue.Count - 1)]) }
        return $next
    }
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $Separator, $ForegroundColor, $BackgroundColor)
    }
    try {
        & "$PSScriptRoot\..\..\shellossus.ps1" -Workspace $workspacePath -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -Session $task8Missing -SessionDir $task8Dir -ConfigPath $setupCfgFile
        Assert-True (Test-Path -LiteralPath $task8Out) 'run_command did not record SHELLOSSUS_SESSION_FILE for a new -Session path.'
        $task8Published = ([string](Get-Content -LiteralPath $task8Out -Raw -Encoding ascii)).Trim()
        Assert-True ($task8Published -eq $task8Missing) "A -Session path that does not exist yet was not published. Expected '$task8Missing', got '$task8Published'."
    }
    finally {
        $env:SHELLOSSUS_SESSION_FILE = $task8SavedEnvFile
        Remove-Item Function:\global:Read-Host -ErrorAction SilentlyContinue
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        Remove-Variable -Name task8Queue -Scope Global -ErrorAction SilentlyContinue
    }

    # Task 8: a .jsonl export writes the export file and leaves the session path run_command publishes unchanged.
    $task8Live = Join-Path $task8Dir 'live-task8.jsonl'
    $task8Export = Join-Path $task8Dir 'export-task8.jsonl'
    $task8SavedActive = $script:ActiveSessionFile
    $task8SavedId = $script:ActiveSessionId
    $task8SavedModel = $script:ActiveModelId
    $task8SavedEnvFile2 = $env:SHELLOSSUS_SESSION_FILE
    $script:ActiveSessionFile = $task8Live
    $script:ActiveSessionId = 'sess-task8-live'
    $script:ActiveModelId = 'task8-live-model'
    $env:SHELLOSSUS_SESSION_FILE = 'stale-task8-session-file'
    $task8ExportState = @{
        session_id = 'sess-task8-live'
        session_name = 'Task 8 Live'
        workspace = $workspacePath
        model = 'task8-live-model'
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'Export me' },
            @{ role = 'assistant'; content = 'Exported answer' }
        )
    }
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $Separator, $ForegroundColor, $BackgroundColor)
    }
    try {
        $null = Export-AgentSessionOutput -State $task8ExportState -ExportPath $task8Export -RootPath $workspacePath -Model 'task8-live-model'
        Assert-True (Test-Path -LiteralPath $task8Export) 'JSONL export did not write the export file.'
        $task8ExportRaw = [string](Get-Content -LiteralPath $task8Export -Raw -Encoding UTF8)
        Assert-True ($task8ExportRaw.Contains('Exported answer')) 'JSONL export did not contain the session text.'
        $task8Child = Invoke-ShellCommand -Root $workspacePath -Command 'Write-Output $env:SHELLOSSUS_SESSION_FILE'
        $task8PublishedExport = ([string]$task8Child.output).Trim()
        Assert-True ($task8PublishedExport -eq $task8Live) "JSONL export changed the session file run_command publishes. Expected '$task8Live', got '$task8PublishedExport'."
    }
    finally {
        $script:ActiveSessionFile = $task8SavedActive
        $script:ActiveSessionId = $task8SavedId
        $script:ActiveModelId = $task8SavedModel
        $env:SHELLOSSUS_SESSION_FILE = $task8SavedEnvFile2
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
    }

    # Task 8: /save with a new name publishes that file, and saving it again keeps publishing it.
    $task8Before = Join-Path $task8Dir 'before-save.jsonl'
    $task8Named = Join-Path $task8Dir 'after-save.jsonl'
    $task8SavedActive2 = $script:ActiveSessionFile
    $task8SavedId2 = $script:ActiveSessionId
    $task8SavedModel2 = $script:ActiveModelId
    $task8SavedEnvFile3 = $env:SHELLOSSUS_SESSION_FILE
    $script:ActiveSessionFile = $task8Before
    $script:ActiveSessionId = 'sess-task8-before'
    $script:ActiveModelId = 'task8-before-model'
    $env:SHELLOSSUS_SESSION_FILE = 'stale-task8-session-file'
    $task8SaveState = @{
        session_id = 'sess-task8-save'
        workspace = $workspacePath
        model = 'task8-save-model'
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'Save me' }
        )
    }
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $Separator, $ForegroundColor, $BackgroundColor)
    }
    try {
        $task8Save = Invoke-ReplSaveCommand -State $task8SaveState -SessionDir $task8Dir -SessionFile $task8Before -RootPath $workspacePath -Model 'task8-save-model' -SaveArg 'after-save'
        Assert-True ([string]$task8Save.session_file -eq $task8Named) "/save did not switch to the named session file. Expected '$task8Named', got '$($task8Save.session_file)'."
        Assert-True (Test-Path -LiteralPath $task8Named) '/save did not write the named session file.'
        $task8SaveChild = Invoke-ShellCommand -Root $workspacePath -Command 'Write-Output $env:SHELLOSSUS_SESSION_FILE'
        $task8PublishedSave = ([string]$task8SaveChild.output).Trim()
        Assert-True ($task8PublishedSave -eq $task8Named) "/save did not publish the new session file. Expected '$task8Named', got '$task8PublishedSave'."
        Save-AgentSession -SessionFile $task8Named -State $task8SaveState -Workspace $workspacePath -Model 'task8-save-model'
        $task8TurnChild = Invoke-ShellCommand -Root $workspacePath -Command 'Write-Output $env:SHELLOSSUS_SESSION_FILE'
        $task8PublishedTurn = ([string]$task8TurnChild.output).Trim()
        Assert-True ($task8PublishedTurn -eq $task8Named) "Ordinary save of the current session file did not keep publishing it. Expected '$task8Named', got '$task8PublishedTurn'."
    }
    finally {
        $script:ActiveSessionFile = $task8SavedActive2
        $script:ActiveSessionId = $task8SavedId2
        $script:ActiveModelId = $task8SavedModel2
        $env:SHELLOSSUS_SESSION_FILE = $task8SavedEnvFile3
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
    }

    # Regression (Task 9): -Mode json without -Prompt must not enter the REPL or print "You:".
    # The failure is a JSONL error that names -Prompt. -Mode text without -Prompt still reads input.
    $task9Cfg = Join-Path $testRoot 'task9-ready.env'
    Save-AgentConfig -Path $task9Cfg -Config @{
        SHELLOSSUS_BASE_URL = 'https://example.invalid/v1'
        SHELLOSSUS_MODEL = 'test-model'
        SHELLOSSUS_API_KEY = 'task9-key'
    }
    $task9Script = Join-Path $PSScriptRoot '..\..\shellossus.ps1'
    $task9Shell = (Get-AgentEnvironment -Root $workspacePath).shell_exe
    $task9Cases = @(
        @{ label = 'text'; mode = 'text'; marker = 'task9-text-readhost.txt'; expectRead = $true },
        @{ label = 'json'; mode = 'json'; marker = 'task9-json-readhost.txt'; expectRead = $false }
    )
    foreach ($task9Case in $task9Cases) {
        $task9Marker = Join-Path $testRoot $task9Case.marker
        if (Test-Path -LiteralPath $task9Marker) { Remove-Item -LiteralPath $task9Marker -Force }
        $task9Out = Join-Path $testRoot ("task9-" + $task9Case.label + '.out')
        $task9Err = Join-Path $testRoot ("task9-" + $task9Case.label + '.err')
        $task9Cmd = "function global:Read-Host { param(`$Prompt) Set-Content -LiteralPath '$($task9Marker.Replace("'", "''"))' -Value 'called' -Encoding Ascii; return '/exit' }; `$env:SHELLOSSUS_BASE_URL = ''; `$env:SHELLOSSUS_MODEL = ''; `$env:SHELLOSSUS_API_KEY = ''; `$env:SHELLOSSUS_WORKSPACE = ''; & '$($task9Script.Replace("'", "''"))' -Mode $($task9Case.mode) -ConfigPath '$($task9Cfg.Replace("'", "''"))' -Workspace '$($workspacePath.Replace("'", "''"))' -NoSession"
        $task9Args = Get-AgentCommandArguments -CommandText $task9Cmd
        $task9Proc = Start-Process -FilePath $task9Shell -ArgumentList $task9Args -WorkingDirectory $workspacePath -RedirectStandardOutput $task9Out -RedirectStandardError $task9Err -NoNewWindow -PassThru
        $task9Exited = $task9Proc.WaitForExit(20000)
        if (-not $task9Exited) { Stop-Process -Id $task9Proc.Id -Force -ErrorAction SilentlyContinue }
        $task9OutText = ''
        $task9ErrText = ''
        if (Test-Path -LiteralPath $task9Out) { $task9OutText = [string](Get-Content -LiteralPath $task9Out -Raw -ErrorAction SilentlyContinue) }
        if (Test-Path -LiteralPath $task9Err) { $task9ErrText = [string](Get-Content -LiteralPath $task9Err -Raw -ErrorAction SilentlyContinue) }
        Assert-True $task9Exited "shellossus -Mode $($task9Case.mode) without -Prompt did not exit. stderr: $task9ErrText"
        $task9Read = Test-Path -LiteralPath $task9Marker
        if ($task9Case.expectRead) {
            Assert-True $task9Read "shellossus -Mode text without -Prompt did not call the Read-Host stand-in. stdout: $task9OutText stderr: $task9ErrText"
        }
        else {
            Assert-True (-not $task9Read) 'shellossus -Mode json without -Prompt called the Read-Host stand-in.'
            Assert-True ($task9OutText -notlike '*You:*') "shellossus -Mode json without -Prompt wrote a You: prompt to stdout: $task9OutText"
            $task9SawPromptError = $false
            foreach ($task9Line in @($task9OutText -split "[\r\n]+")) {
                if (-not $task9Line.Trim()) { continue }
                $task9Ev = $task9Line | ConvertFrom-Json -ErrorAction Stop
                Assert-True ([bool]$task9Ev.type) "Unexpected non-JSON stdout in -Mode json without -Prompt: $task9Line"
                if ($task9Ev.type -eq 'turn_end' -and $task9Ev.status -eq 'error' -and [string]$task9Ev.error -like '*-Prompt*') {
                    $task9SawPromptError = $true
                }
            }
            Assert-True $task9SawPromptError "Expected a JSONL turn_end error naming -Prompt. stdout: $task9OutText stderr: $task9ErrText"
        }
    }

    # Task 13: an empty session path must not claim the session was saved.
    # A /save that writes a real file still prints that path.
    $task13Dir = Join-Path $testRoot 'task13-save'
    New-Item -ItemType Directory -Path $task13Dir -Force | Out-Null
    $task13State = @{
        session_id = 'task13-empty'
        workspace = $workspacePath
        model = 'task13-model'
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'unsaved' }
        )
    }
    $script:task13SaveHost = @()
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $Separator, $ForegroundColor, $BackgroundColor)
        $text = ($Object | ForEach-Object { [string]$_ }) -join ' '
        $script:task13SaveHost += $text
    }
    try {
        $task13Empty = Invoke-ReplSaveCommand -State $task13State -SessionDir $task13Dir -SessionFile '' -RootPath $workspacePath -Model 'task13-model' -SaveArg ''
        $task13EmptyText = $script:task13SaveHost -join "`n"
        Assert-True ($task13EmptyText -notlike '*Saved session*') "Empty /save printed Saved session: $task13EmptyText"
        Assert-True ([string]$task13Empty.session_file -eq '') 'Empty /save returned a session path.'
        $task13Files = @(Get-ChildItem -LiteralPath $task13Dir -Filter '*.jsonl' -File -ErrorAction SilentlyContinue)
        Assert-True ($task13Files.Count -eq 0) 'Empty /save wrote a session file.'
        $script:task13SaveHost = @()
        $task13NamedPath = Join-Path $task13Dir 'kept-name.jsonl'
        $task13Named = Invoke-ReplSaveCommand -State $task13State -SessionDir $task13Dir -SessionFile '' -RootPath $workspacePath -Model 'task13-model' -SaveArg 'kept-name'
        $task13NamedText = $script:task13SaveHost -join "`n"
        Assert-True (Test-Path -LiteralPath $task13NamedPath) 'Named /save did not write the session file.'
        Assert-True (($task13NamedText -like '*Saved session*') -and $task13NamedText.Contains($task13NamedPath)) "Named /save did not print the saved path: $task13NamedText"
        Assert-True ([string]$task13Named.session_file -eq $task13NamedPath) 'Named /save did not return the written path.'
    }
    finally {
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        Remove-Variable -Name task13SaveHost -Scope Script -ErrorAction SilentlyContinue
    }
}
finally {
    Stop-AgentPersistentHttpWorker
    Remove-TestEnvironment -Env $envData
}
