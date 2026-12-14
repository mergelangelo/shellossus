$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\TestHelpers.ps1"

$envData = New-TestEnvironment
$testRoot = $envData.TestRoot
$workspacePath = $envData.Workspace

try {
    Set-Content -LiteralPath (Join-Path $workspacePath 'hello.txt') -Value 'hello' -Encoding UTF8
    # Installer: first install, reinstall, shortcuts, conflict detection (alias, function, executable),
    # profile preservation & backup, and paths with spaces + argument forwarding.
    $profileFile = Join-Path $testRoot 'profile.ps1'
    $existingProfile = "# keep my settings`r`n# footer line"
    Set-Content -LiteralPath $profileFile -Value $existingProfile -Encoding UTF8 -NoNewline

    # 1. Install into an existing profile with -Shortcut sss and verify backup & profile preservation.
    & "$PSScriptRoot\..\..\shellossus.ps1" -Install -ProfilePath $profileFile -Shortcut 'sss'
    $profileText = Get-Content -LiteralPath $profileFile -Raw -Encoding UTF8
    Assert-True ($profileText.Contains('# keep my settings') -and $profileText.Contains('# footer line')) 'Profile user contents were lost during install.'
    Assert-True (((@($profileText -split '(?m)^# >>> shellossus >>>\r?$').Count - 1) -eq 1) -and $profileText.Contains('function global:shellossus') -and $profileText.Contains('function global:sss')) 'Expected shellossus and sss functions in installed block.'
    $backups = @(Get-ChildItem -LiteralPath $testRoot -Filter 'profile.ps1.shellossus-backup-*' -File)
    Assert-True ($backups.Count -ge 1) 'Installer did not create a profile backup before modifying existing profile.'

    # 2. Invalid shortcut syntax rejection (spaces, special chars, leading digit) and mutually exclusive flags.
    foreach ($badName in @('bad space', 'bad$char', '1startdigit', 'a;b', '')) {
        $badThrew = $false
        try {
            & "$PSScriptRoot\..\..\shellossus.ps1" -Install -ProfilePath $profileFile -Shortcut $badName
        }
        catch {
            if ($_.Exception.Message -like '*Invalid shortcut name*') { $badThrew = $true }
        }
        Assert-True $badThrew "Installer accepted invalid shortcut syntax: '$badName'."
    }
    $bothFlagsThrew = $false
    try {
        & "$PSScriptRoot\..\..\shellossus.ps1" -Install -ProfilePath $profileFile -Shortcut 's' -NoShortcut
    }
    catch {
        if ($_.Exception.Message -like '*Cannot specify both*') { $bothFlagsThrew = $true }
    }
    Assert-True $bothFlagsThrew 'Installer allowed both -Shortcut and -NoShortcut.'

    # 3. Conflict detection with existing Alias, Function, and Executable (via Get-Command -All).
    Set-Alias -Name 'sc_conflict_alias' -Value Get-ChildItem -Scope Global
    function global:sc_conflict_func { Write-Output 'user custom function' }
    $binDir = Join-Path $testRoot 'bin'
    New-Item -ItemType Directory -Path $binDir -Force | Out-Null
    $exeScript = Join-Path $binDir 'sc_conflict_exe.cmd'
    Set-Content -LiteralPath $exeScript -Value '@echo off' -Encoding Ascii
    Set-Content -LiteralPath (Join-Path $binDir 'sc_conflict_exe.ps1') -Value 'Write-Output "ext"' -Encoding Ascii
    $savedPath = $env:PATH
    $env:PATH = $binDir + [System.IO.Path]::PathSeparator + $env:PATH
    try {
        foreach ($conflictName in @('sc_conflict_alias', 'sc_conflict_func', 'sc_conflict_exe')) {
            $confThrew = $false
            try {
                & "$PSScriptRoot\..\..\shellossus.ps1" -Install -ProfilePath $profileFile -Shortcut $conflictName
            }
            catch {
                if ($_.Exception.Message -like "*conflicts with existing*") { $confThrew = $true }
            }
            Assert-True $confThrew "Installer did not reject conflicting command '$conflictName'."
        }

        # 4. Own previously installed shortcut function is recognized and NOT treated as a conflict on rerun.
        . $profileFile
        & "$PSScriptRoot\..\..\shellossus.ps1" -Install -ProfilePath $profileFile -Shortcut 'sss'
        $profileTextAfterRerun = Get-Content -LiteralPath $profileFile -Raw -Encoding UTF8
        Assert-True (((@($profileTextAfterRerun -split '(?m)^# >>> shellossus >>>\r?$').Count - 1) -eq 1) -and $profileTextAfterRerun.Contains('function global:sss')) 'Rerun with own existing shortcut failed or duplicated block.'

        # 5. Interactive flows: first install menu (conflict retry -> custom name) and reinstall menu (keep -> change -> remove).
        $interactiveProfile = Join-Path $testRoot 'interactive-profile.ps1'
        $global:readQueue = @('1', '4', 'bad name!', '4', 'shos_custom')
        Set-Alias -Name 's' -Value Get-Location -Scope Global
        function global:Read-Host {
            param($Prompt)
            if (-not $global:readQueue -or $global:readQueue.Count -eq 0) { return '5' }
            $next = $global:readQueue[0]
            if ($global:readQueue.Count -eq 1) { $global:readQueue = @() }
            else { $global:readQueue = @($global:readQueue[1..($global:readQueue.Count - 1)]) }
            return $next
        }
        try {
            # First install: '1' ('s') conflicts with alias 's', then '4' ('bad name!') fails syntax, then '4' ('shos_custom') succeeds.
            & "$PSScriptRoot\..\..\shellossus.ps1" -Install -ProfilePath $interactiveProfile
            $intText1 = Get-Content -LiteralPath $interactiveProfile -Raw -Encoding UTF8
            Assert-True ($intText1.Contains('function global:shos_custom')) 'Interactive first install with conflict retry and custom shortcut failed.'

            # Reinstall 1: '1' (Keep 'shos_custom').
            $global:readQueue = @('1')
            & "$PSScriptRoot\..\..\shellossus.ps1" -Install -ProfilePath $interactiveProfile
            $intText2 = Get-Content -LiteralPath $interactiveProfile -Raw -Encoding UTF8
            Assert-True ($intText2.Contains('function global:shos_custom') -and ((@($intText2 -split '(?m)^# >>> shellossus >>>\r?$').Count - 1) -eq 1)) 'Interactive reinstall keep shortcut failed.'

            # Reinstall 2: '2' (Change shortcut) -> '3' ('shos').
            $global:readQueue = @('2', '3')
            & "$PSScriptRoot\..\..\shellossus.ps1" -Install -ProfilePath $interactiveProfile
            $intText3 = Get-Content -LiteralPath $interactiveProfile -Raw -Encoding UTF8
            Assert-True ($intText3.Contains('function global:shos') -and (-not $intText3.Contains('function global:shos_custom'))) 'Interactive reinstall change shortcut failed.'

            # Reinstall 3: '3' (Remove shortcut).
            $global:readQueue = @('3')
            & "$PSScriptRoot\..\..\shellossus.ps1" -Install -ProfilePath $interactiveProfile
            $intText4 = Get-Content -LiteralPath $interactiveProfile -Raw -Encoding UTF8
            Assert-True ($intText4.Contains('function global:shellossus') -and (-not $intText4.Contains('function global:shos'))) 'Interactive reinstall remove shortcut failed.'
        }
        finally {
            Remove-Item Function:\global:Read-Host -ErrorAction SilentlyContinue
            Remove-Variable -Name readQueue -Scope Global -ErrorAction SilentlyContinue
            Remove-Item Alias:\s -Force -ErrorAction SilentlyContinue
        }

        # 6. Paths with spaces and full @args forwarding through registered functions.
        $spacedDir = Join-Path $testRoot 'Folder With Spaces'
        New-Item -ItemType Directory -Path $spacedDir -Force | Out-Null
        $spacedAgent = Join-Path $spacedDir 'shellossus.ps1'
        Set-Content -LiteralPath $spacedAgent -Value 'param([string]$Workspace, [string]$Prompt, [int]$MaxSteps) (@{ ws = $Workspace; prompt = $Prompt; steps = $MaxSteps } | ConvertTo-Json -Compress)' -Encoding Ascii
        $spacedProfile = Join-Path $spacedDir 'spaced profile.ps1'
        Invoke-AgentProfileInstall -AgentPath $spacedAgent -ProfilePath $spacedProfile -Shortcut 'shos_spaced'
        . $spacedProfile
        $forwardedRaw = shos_spaced -Workspace 'C:\Project With Spaces' -Prompt 'hello world' -MaxSteps 7
        $forwardedObj = $forwardedRaw | ConvertFrom-Json
        Assert-True ($forwardedObj.ws -eq 'C:\Project With Spaces' -and $forwardedObj.prompt -eq 'hello world' -and $forwardedObj.steps -eq 7) 'Shortcut function failed to forward arguments or path with spaces.'
    }
    finally {
        $env:PATH = $savedPath
        Remove-Item Alias:\sc_conflict_alias -Force -ErrorAction SilentlyContinue
        Remove-Item Function:\global:sc_conflict_func -Force -ErrorAction SilentlyContinue
        Remove-Item Function:\global:sss -Force -ErrorAction SilentlyContinue
        Remove-Item Function:\global:shellossus -Force -ErrorAction SilentlyContinue
        Remove-Item Function:\global:shos_spaced -Force -ErrorAction SilentlyContinue
    }

    # A profile write that cannot succeed must not announce that the command was registered.
    $installAgent = Join-Path $testRoot 'install-agent.ps1'
    Set-Content -LiteralPath $installAgent -Value "Write-Output 'agent'" -Encoding Ascii
    $installBlocker = Join-Path $testRoot 'install-parent-blocked'
    Set-Content -LiteralPath $installBlocker -Value 'not-a-directory' -Encoding Ascii
    $blockedProfile = Join-Path $installBlocker 'profile.ps1'
    $installResult = & {
        $ErrorActionPreference = 'Continue'
        $text = ''
        $threw = $false
        try {
            $chunks = @(Invoke-AgentProfileInstall -AgentPath $installAgent -ProfilePath $blockedProfile -Shortcut 'task10sc' *>&1)
            foreach ($chunk in $chunks) { $text += [string]$chunk + "`n" }
        }
        catch {
            $threw = $true
            $text += [string]$_.Exception.Message
        }
        @{ text = $text; threw = $threw }
    }
    Assert-True ($installResult.text -notlike '*Command registered*') ("A failed profile write printed Command registered. threw=$($installResult.threw)")
    Assert-True (-not (Test-Path -LiteralPath $blockedProfile)) 'A failed profile write still created the profile file.'
    Assert-True ((Get-Content -LiteralPath $installBlocker -Raw -Encoding UTF8).Trim() -eq 'not-a-directory') 'A failed profile write changed the blocked parent path.'

    # Subagent context=fork boundary safety and mutationEpoch advancement on subagent file modification.
    $script:AgentPermission = 'AutoEdit'
    Set-Content -LiteralPath (Join-Path $workspacePath 'fork-edit.txt') -Value 'v1' -Encoding UTF8 -NoNewline
    $script:forkTurnStep = 0
    $script:forkedSawPriorHistory = $false
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        Assert-True ($Headers.Authorization -ceq 'Bearer fake') 'The parent or its in-process subagent lost the turn credential.'
        $script:forkTurnStep++
        $pObj = $Body | ConvertFrom-Json
        if ($script:forkTurnStep -eq 1) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = 'fk-r1'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"fork-edit.txt"}' } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:forkTurnStep -eq 2) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = 'fk-sub'; type = 'function'; function = @{ name = 'run_agent'; arguments = '{"role":"craft","context":"fork","prompt":"Edit fork-edit.txt based on prior history"}' } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:forkTurnStep -eq 3) {
            $allTxt = ($pObj.messages | ForEach-Object { [string]$_.content }) -join "`n"
            if ($allTxt.Contains('PRIOR_SECRET_CONTEXT')) { $script:forkedSawPriorHistory = $true }
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = 'fk-e1'; type = 'function'; function = @{ name = 'edit_file'; arguments = '{"path":"fork-edit.txt","old_text":"v1","new_text":"v2"}' } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:forkTurnStep -eq 4) {
            $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Subagent updated fork-edit.txt to v2.' } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:forkTurnStep -eq 5) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = 'fk-r2'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"fork-edit.txt"}' } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        else {
            $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Verified v2 after subagent edit.' } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
    }
    $forkParentState = @{
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'Remember PRIOR_SECRET_CONTEXT' },
            @{ role = 'assistant'; content = 'Noted.' },
            @{ role = 'user'; content = 'Read, delegate edit, and re-read fork-edit.txt' }
        )
    }
    Invoke-AgentTurn -State $forkParentState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 6 -MaxRepeatCalls 2
    Assert-True (-not (Get-Variable -Name ActiveApiKey -Scope Script -ErrorAction SilentlyContinue)) 'A completed library turn retained its credential in script scope.'
    Assert-True ($script:forkedSawPriorHistory -and (-not $forkParentState.loop_detected) -and $forkParentState.messages[-1].content -eq 'Verified v2 after subagent edit.') 'run_agent context=fork or mutationEpoch advancement after subagent edit failed.'
    $forkReport = ($forkParentState.messages | Where-Object { $_.tool_call_id -eq 'fk-sub' }).content | ConvertFrom-Json
    Assert-True ($forkReport.steps_used -eq 2 -and $forkReport.output -eq 'Subagent updated fork-edit.txt to v2.') 'Forked subagent counted parent steps or lost its own reply.'
    Assert-True ($forkReport.modified_files.Count -eq 1 -and $forkReport.modified_files[0] -eq 'fork-edit.txt') 'Forked subagent did not report its own edit.'
    $script:AgentPermission = 'Ask'

    # TUI REPL command alias resolution, status dashboard card, and tree card rendering.
    Assert-True ((Resolve-ReplCommandAlias -InputText '?') -eq '/help') 'Alias ? -> /help failed.'
    Assert-True ((Resolve-ReplCommandAlias -InputText '/p AutoEdit') -eq '/permission AutoEdit') 'Alias /p AutoEdit -> /permission AutoEdit failed.'
    Assert-True ((Resolve-ReplCommandAlias -InputText '/m glm-5') -eq '/model glm-5') 'Alias /m -> /model failed.'
    Assert-True ((Resolve-ReplCommandAlias -InputText '/u') -eq '/undo') 'Alias /u -> /undo failed.'
    Assert-True ((Resolve-ReplCommandAlias -InputText '/t e0002') -eq '/tree e0002') 'Alias /t -> /tree failed.'
    Assert-True ((Resolve-ReplCommandAlias -InputText '/ctx 128k 80k') -eq '/context 128k 80k') 'Alias /ctx -> /context failed.'
    Assert-True ((Resolve-ReplCommandAlias -InputText '/mem') -eq '/memory') 'Alias /mem -> /memory failed.'
    Assert-True ((Resolve-ReplCommandAlias -InputText '/mem add invariant') -eq '/memory add invariant') 'Alias /mem add -> /memory add failed.'

    Ensure-SessionTree -State $forkParentState
    $statusCard = @(Format-TuiStatusCard -State $forkParentState -Model 'test-model' -MaxSteps 50 -SessionFile 'test.jsonl' -UndoCount 1)
    $plainStatus = ($statusCard | ForEach-Object { Strip-AnsiCodes -Text $_ }) -join "`n"
    Assert-True ($plainStatus.Contains('test-model') -and $plainStatus.Contains('Ask') -and $plainStatus.Contains('128.0k') -and $plainStatus.Contains('96.0k') -and $plainStatus.Contains('test.jsonl')) "Format-TuiStatusCard output unexpected: $plainStatus"

    $treeCard = @(Format-TuiTreeCard -State $forkParentState)
    $plainTree = ($treeCard | ForEach-Object { Strip-AnsiCodes -Text $_ }) -join "`n"
    Assert-True ($plainTree.Contains('e0001') -and $plainTree.Contains('(root)')) "Format-TuiTreeCard output unexpected: $plainTree"

    # Non-ASCII JSON payload escaping (prevents Windows PowerShell 5.1 UTF-8 BOM / codepage 400 Bad Request).
    $cyrText = ([string][char]0x0447) + ([string][char]0x0442) + ([string][char]0x043E) + '?'
    $rawPayload = (@{ model = 'test-model'; messages = @(@{ role = 'user'; content = $cyrText }) } | ConvertTo-Json -Depth 10 -Compress)
    $asciiPayload = ConvertTo-AsciiJson -Json $rawPayload
    Assert-True ($asciiPayload -notmatch '[^\x00-\x7F]') "ConvertTo-AsciiJson left non-ASCII chars: $asciiPayload"
    Assert-True ($asciiPayload.Contains('\u0447\u0442\u043e?')) "ConvertTo-AsciiJson did not escape Cyrillic as expected: $asciiPayload"
    $parsedPayload = $asciiPayload | ConvertFrom-Json -ErrorAction Stop
    Assert-True ([string]$parsedPayload.messages[0].content -eq $cyrText) 'ConvertTo-AsciiJson round-trip failed.'

    # Regression: -Setup preserves saved SHELLOSSUS_WORKSPACE, SHELLOSSUS_CONTEXT_WINDOW, SHELLOSSUS_COMPACT_THRESHOLD, and SHELLOSSUS_THEME when Enter is pressed.
    $setupCfgFile = Join-Path $testRoot 'setup-preserve.env'
    Save-AgentConfig -Path $setupCfgFile -Config @{
        SHELLOSSUS_BASE_URL = 'https://saved.invalid/v1'
        SHELLOSSUS_MODEL = 'saved-model'
        SHELLOSSUS_API_KEY = 'saved-key'
        SHELLOSSUS_WORKSPACE = 'C:\SavedWorkspace'
        SHELLOSSUS_CONTEXT_WINDOW = '64k'
        SHELLOSSUS_COMPACT_THRESHOLD = '48k'
        SHELLOSSUS_THEME = 'dracula'
    }
    $global:setupReadQueue = @('', 'updated-model', '', '')
    function global:Read-Host {
        param($Prompt, [switch]$AsSecureString)
        if (-not $global:setupReadQueue -or $global:setupReadQueue.Count -eq 0) { return '' }
        $next = $global:setupReadQueue[0]
        if ($global:setupReadQueue.Count -eq 1) { $global:setupReadQueue = @() }
        else { $global:setupReadQueue = @($global:setupReadQueue[1..($global:setupReadQueue.Count - 1)]) }
        if ($Prompt -eq 'API key') {
            Assert-True $AsSecureString 'Setup requested a visible key.'
            if ($next) { return (ConvertTo-SecureString -String $next -AsPlainText -Force) }
            return
        }
        return $next
    }
    try {
        & "$PSScriptRoot\..\..\shellossus.ps1" -Setup -ConfigPath $setupCfgFile
        $afterSetupCfg = Read-AgentConfig -Path $setupCfgFile
        Assert-True ($afterSetupCfg.SHELLOSSUS_BASE_URL -eq 'https://saved.invalid/v1' -and $afterSetupCfg.SHELLOSSUS_MODEL -eq 'updated-model' -and $afterSetupCfg.SHELLOSSUS_API_KEY -eq 'saved-key' -and $afterSetupCfg.SHELLOSSUS_WORKSPACE -eq 'C:\SavedWorkspace' -and $afterSetupCfg.SHELLOSSUS_CONTEXT_WINDOW -eq '64k' -and $afterSetupCfg.SHELLOSSUS_COMPACT_THRESHOLD -eq '48k' -and $afterSetupCfg.SHELLOSSUS_THEME -eq 'dracula') '-Setup failed to preserve existing workspace or optional settings on Enter.'
    }
    finally {
        Remove-Item Function:\global:Read-Host -ErrorAction SilentlyContinue
        Remove-Variable -Name setupReadQueue -Scope Global -ErrorAction SilentlyContinue
        $null = Set-AgentTheme -Name 'gruvbox-material'
    }

    # -Setup must reach the wizard when the existing config cannot be parsed.
    # A broken config outside -Setup and -Doctor still fails.
    $task10Script = "$PSScriptRoot\..\..\shellossus.ps1"
    $task10BadCfg = Join-Path $testRoot 'task10-broken.env'
    Set-Content -LiteralPath $task10BadCfg -Value 'NOT_A_VALID_LINE=1' -Encoding Ascii
    $task10PlainThrew = $false
    $task10PlainMsg = ''
    try {
        & $task10Script -ConfigPath $task10BadCfg -Workspace $workspacePath -Prompt 'hello' -NoSession
    }
    catch {
        $task10PlainThrew = $true
        $task10PlainMsg = [string]$_.Exception.Message
    }
    Assert-True ($task10PlainThrew -and $task10PlainMsg -like '*Invalid config entry*') 'Broken config outside -Setup and -Doctor did not fail with the parse error.'
    $global:task10Prompts = @()
    $global:task10ReadQueue = @('https://api.example/v1', 'task10-model', 'task10-key', '')
    function global:Read-Host {
        param($Prompt, [switch]$AsSecureString)
        $global:task10Prompts += [string]$Prompt
        if (-not $global:task10ReadQueue -or $global:task10ReadQueue.Count -eq 0) { return '' }
        $next = $global:task10ReadQueue[0]
        if ($global:task10ReadQueue.Count -eq 1) { $global:task10ReadQueue = @() }
        else { $global:task10ReadQueue = @($global:task10ReadQueue[1..($global:task10ReadQueue.Count - 1)]) }
        if ($Prompt -eq 'API key') {
            Assert-True $AsSecureString 'Setup requested a visible key.'
            if ($next) { return (ConvertTo-SecureString -String $next -AsPlainText -Force) }
            return
        }
        return $next
    }
    $task10SetupThrew = $false
    $task10SetupMsg = ''
    try {
        & $task10Script -Setup -ConfigPath $task10BadCfg -Workspace $workspacePath
    }
    catch {
        $task10SetupThrew = $true
        $task10SetupMsg = [string]$_.Exception.Message
    }
    finally {
        Remove-Item Function:\global:Read-Host -ErrorAction SilentlyContinue
        Remove-Variable -Name task10ReadQueue -Scope Global -ErrorAction SilentlyContinue
    }
    Assert-True ((-not $task10SetupThrew) -and ($global:task10Prompts.Count -ge 1) -and ($global:task10Prompts[0] -like '*API base URL*')) ("-Setup with an invalid config did not reach the wizard. prompts=$($global:task10Prompts.Count) error=$task10SetupMsg")
    $task10Saved = Read-AgentConfig -Path $task10BadCfg
    Assert-True ($task10Saved.SHELLOSSUS_BASE_URL -eq 'https://api.example/v1' -and $task10Saved.SHELLOSSUS_MODEL -eq 'task10-model' -and $task10Saved.SHELLOSSUS_API_KEY -eq 'task10-key') '-Setup wizard did not save settings after an invalid config.'
    Remove-Variable -Name task10Prompts -Scope Global -ErrorAction SilentlyContinue

    $task10Unread = Join-Path $testRoot 'task10-unreadable-config'
    New-Item -ItemType Directory -Path $task10Unread -Force | Out-Null
    $task10UnreadPlain = $false
    try {
        & $task10Script -ConfigPath $task10Unread -Workspace $workspacePath -Prompt 'hello' -NoSession
    }
    catch { $task10UnreadPlain = $true }
    Assert-True $task10UnreadPlain 'Unreadable config outside -Setup and -Doctor did not fail.'
    $global:task10Prompts = @()
    $global:task10ReadQueue = @('https://api.example/v1', 'task10-model', 'task10-key', '')
    function global:Read-Host {
        param($Prompt, [switch]$AsSecureString)
        $global:task10Prompts += [string]$Prompt
        if (-not $global:task10ReadQueue -or $global:task10ReadQueue.Count -eq 0) { return '' }
        $next = $global:task10ReadQueue[0]
        if ($global:task10ReadQueue.Count -eq 1) { $global:task10ReadQueue = @() }
        else { $global:task10ReadQueue = @($global:task10ReadQueue[1..($global:task10ReadQueue.Count - 1)]) }
        if ($Prompt -eq 'API key') {
            Assert-True $AsSecureString 'Setup requested a visible key.'
            if ($next) { return (ConvertTo-SecureString -String $next -AsPlainText -Force) }
            return
        }
        return $next
    }
    $task10DirMsg = ''
    try {
        & $task10Script -Setup -ConfigPath $task10Unread -Workspace $workspacePath
    }
    catch {
        $task10DirMsg = [string]$_.Exception.Message
    }
    finally {
        Remove-Item Function:\global:Read-Host -ErrorAction SilentlyContinue
        Remove-Variable -Name task10ReadQueue -Scope Global -ErrorAction SilentlyContinue
    }
    Assert-True (($global:task10Prompts.Count -ge 1) -and ($global:task10Prompts[0] -like '*API base URL*')) ("-Setup with an unreadable config did not print the setup prompt. prompts=$($global:task10Prompts.Count) error=$task10DirMsg")
    Remove-Variable -Name task10Prompts -Scope Global -ErrorAction SilentlyContinue
}
finally {
    Stop-AgentPersistentHttpWorker
    Remove-TestEnvironment -Env $envData
}
