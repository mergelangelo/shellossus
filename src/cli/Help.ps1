# Standalone CLI reference, startup banner and catalog cards.

function Format-AgentCliHelp {
    $ver = if ($script:AgentVersion) { [string]$script:AgentVersion } else { '0.0.0' }
    $lines = @(
        "shellossus v$ver - Zero-dependency pure PowerShell coding agent",
        '',
        'USAGE',
        '  shellossus [options]',
        '  .\shellossus.ps1 [options]',
        '',
        'QUICK START',
        '  .\shellossus.ps1 -Install              Register shellossus in $PROFILE',
        '  shellossus -Setup                      Configure API base URL, model & key',
        '  shellossus -Doctor                     Validate runtime, config & endpoint',
        '  shellossus                             Start interactive coding session',
        '',
        'SETUP & DIAGNOSTICS',
        '  -Install [-Shortcut <name>|-NoShortcut] [-ProfilePath <path>]',
        '  -Setup                                 Interactive configuration wizard',
        '  -Doctor                                Run health & GET /models checks',
        '  -Version                               Print version and exit',
        '  -Help, -h, --help                      Show this help and exit',
        '  -Mascot                                Render the pixel mascot and exit',
        '',
        'CONNECTION & EXECUTION',
        '  -BaseUrl <url>                         OpenAI-compatible API URL (https or localhost)',
        '  -Model <id>                            Model or deployment ID',
        '  -Workspace <dir>                       Workspace root (default: .)',
        '  -ConfigPath <path>                     Config .env path (default: ~/.shellossus/.env)',
        '  -Permission <mode>                     ReadOnly | Ask (default) | AutoEdit | Auto',
        '  -Prompt <text> [-LiteralPrompt]        Run a single prompt non-interactively',
        '  -Mode <text|json>                      text (TrueColor TUI) or json (JSONL stream)',
        '  -Stream                                Stream SSE responses live (-Stream:$false overrides)',
        '  -RequestTimeoutSec <10..1800>          Per-request HTTP timeout (default: 180)',
        '  -MaxSteps <1..500>                     Max tool-loop steps per turn (default: 50)',
        '  -MaxRepeatCalls <1..50>                Loop-guard threshold (default: 3)',
        '  -AuthHeader <name>                     Auth header (default: Authorization; e.g. api-key)',
        '  -MaxTokens <n> | -Temperature <0..2>   Optional generation limits',
        '  -ReasoningEffort <low|medium|high>     Reasoning effort hint for supported models',
        '',
        'SESSIONS, CONTEXT & TOOLS',
        '  -Continue | -Session <name|path>       Resume latest or specific workspace session',
        '  -Fork <name|path> [-SessionName <str>] Fork an existing session at startup',
        '  -SessionDir <dir> | -NoSession         Custom session directory or ephemeral mode',
        '  -Export <path>                         Export session to standalone .html or .jsonl',
        '  -ContextWindow <spec>                  Context budget (e.g. 128k, default: 128k)',
        '  -CompactThreshold <spec>               Auto-compact threshold (e.g. 96k or 75%)',
        '  -Tools <csv> | -ExcludeTools <csv>     Allowlist or denylist of built-in tools',
        '  -NoTools | -NoSkills | -NoContextFiles Disable tools, skills, or context markdown',
        '  -NoPromptTemplates | -HideReasoning    Disable slash templates or hide reasoning',
        '  -Theme <id> | -NoColor | -Diagnostics  Theme, plain no-ANSI mode, or diagnostics',
        '',
        'ENVIRONMENT (.env / $env:)',
        '  SHELLOSSUS_BASE_URL, SHELLOSSUS_MODEL, SHELLOSSUS_API_KEY (env/.env only),',
        '  SHELLOSSUS_WORKSPACE, SHELLOSSUS_CONTEXT_WINDOW, SHELLOSSUS_COMPACT_THRESHOLD,',
        '  SHELLOSSUS_REQUEST_TIMEOUT_SEC, SHELLOSSUS_STREAM, SHELLOSSUS_AUTH_HEADER,',
        '  SHELLOSSUS_MAX_TOKENS, SHELLOSSUS_TEMPERATURE, SHELLOSSUS_EXTRA_HEADERS,',
        '  SHELLOSSUS_SEARCH_URL, SHELLOSSUS_THEME, NO_COLOR (disables ANSI/OSC output)',
        '',
        'MORE HELP',
        '  Get-Help .\shellossus.ps1 -Detailed    Full parameter descriptions',
        '  Get-Help .\shellossus.ps1 -Examples    Copy-paste usage examples',
        '  In interactive mode, type /help (or ?) for slash commands and shortcuts.'
    )
    return ($lines -join "`n")
}

function Write-AgentCliHelp {
    param([string]$Mode = $script:OutputMode)
    $helpText = Format-AgentCliHelp
    if ($Mode -ieq 'json') {
        $payload = @{
            type = 'help'
            version = [string]$script:AgentVersion
            synopsis = 'Zero-dependency pure PowerShell coding agent for Windows PowerShell 5.1, PowerShell 7+, and ConstrainedLanguage.'
            usage = @('shellossus [options]', '.\shellossus.ps1 [options]')
            text = $helpText
        }
        Write-Output (ConvertTo-AsciiJson -Json ($payload | ConvertTo-Json -Depth 6 -Compress))
        return
    }
    Write-Output $helpText
}

function Write-TuiStartupBanner {
    param([string]$RootPath, [string]$ConfigDir, [string]$Model)
    if ($script:OutputMode -eq 'json') { return }
    $wInit = Get-TerminalWidth
    $hdrInit = ' ' + $script:Gm.BoldGreen + $script:Box.Dot + " shellossus v$($script:AgentVersion) " + $script:Gm.Grey1 + 'inline TUI' + $script:Gm.Reset + ' '
    $ctxLoaded = @()
    if (Get-SoulContext -Root $RootPath -ConfigDir $ConfigDir) { $ctxLoaded += 'SOUL.md' }
    if (Get-MemoryContext -Root $RootPath -ConfigDir $ConfigDir) { $ctxLoaded += 'MEMORY.md' }
    if (Get-AgentsContext -Root $RootPath -ConfigDir $ConfigDir) { $ctxLoaded += 'AGENTS.md' }
    if (Get-SkillsCatalog -Root $RootPath -ConfigDir $ConfigDir) { $ctxLoaded += "skills ($($script:SkillsByName.Count))" }
    $null = Get-AgentRolesCatalog -Root $RootPath -ConfigDir $ConfigDir
    if ($script:AgentRolesByName -and $script:AgentRolesByName.Count -gt 0) { $ctxLoaded += "agents ($($script:AgentRolesByName.Count))" }
    $loadedStr = if ($ctxLoaded.Count -gt 0) { $script:Gm.Aqua + 'Loaded: ' + $script:Gm.Fg + ($ctxLoaded -join ' | ') + $script:Gm.Reset } else { $script:Gm.Grey1 + 'Workspace ready' + $script:Gm.Reset }
    $modelStr = $script:Gm.Aqua + 'Model: ' + $script:Gm.Fg + (Format-TuiText $Model) + $script:Gm.Grey1 + ' | ' + $script:Gm.Aqua + 'Mode: ' + $script:Gm.Fg + $script:AgentPermission + $script:Gm.Reset
    $shortcutsStr = $script:Gm.Grey1 + 'Shortcuts: ' + $script:Gm.Aqua + '? (/help)' + $script:Gm.Grey1 + ' | ' + $script:Gm.Aqua + '/p' + $script:Gm.Grey1 + ' mode | ' + $script:Gm.Aqua + '/m' + $script:Gm.Grey1 + ' model | ' + $script:Gm.Aqua + '/s' + $script:Gm.Grey1 + ' status | ' + $script:Gm.Aqua + '/u' + $script:Gm.Grey1 + ' undo' + $script:Gm.Reset
    $textLines = @($loadedStr, $modelStr, $shortcutsStr)

    $mascotLines = @(Get-TuiMascotLines -Mode 'compact')
    $body = @()
    if ($wInit -ge 76) {
        $mascotVisW = if ($mascotLines.Count -gt 0) { (Strip-AnsiCodes -Text $mascotLines[0]).Length } else { 10 }
        $maxBannerTextW = $wInit - $mascotVisW - 9
        for ($mIdx = 0; $mIdx -lt $mascotLines.Count; $mIdx++) {
            $mLine = $mascotLines[$mIdx]
            $rawTextLine = if ($mIdx -lt $textLines.Count) { $textLines[$mIdx] } else { '' }
            $tLine = Limit-AnsiLineToWidth -Text $rawTextLine -MaxWidth $maxBannerTextW
            $body += ('  ' + $mLine + '   ' + $tLine)
        }
    }
    else {
        if ($ctxLoaded.Count -gt 0) {
            $body += $loadedStr
        }
        $body += $shortcutsStr
    }
    $boxLines = @(Format-TuiCardBox -Header $hdrInit -BodyLines $body -Indent '' -Width $wInit)
    for ($bIdx = 0; $bIdx -lt $boxLines.Count; $bIdx++) {
        if ($bIdx -eq 0) {
            if ($script:Gm.OscInit) { $script:OscThemeApplied = $true }
            Write-Host ($script:Gm.OscInit + $boxLines[$bIdx])
        }
        else {
            Write-Host $boxLines[$bIdx]
        }
    }
}

function Write-TuiAgentsCard {
    param([string]$RootPath, [string]$ConfigDir)
    $null = Get-AgentRolesCatalog -Root $RootPath -ConfigDir $ConfigDir
    $w = Get-TerminalWidth
    $hdr = ' ' + $script:Gm.BoldOrange + 'Subagent Roles' + $script:Gm.Reset + ' '
    $body = @()
    foreach ($rKey in @($script:AgentRolesByName.Keys | Sort-Object)) {
        $rObj = $script:AgentRolesByName[$rKey]
        $srcTag = if ($rObj.builtin) { 'built-in' } else { $rObj.rel_path }
        $body += ($script:Gm.Aqua + ("{0,-12} " -f (Format-TuiText $rObj.name)) + $script:Gm.Yellow + ("[{0}; {1}] " -f (Format-TuiText $rObj.permission), (Format-TuiText $srcTag)) + $script:Gm.Fg + (Format-TuiText $rObj.description) + $script:Gm.Reset)
    }
    $body += ($script:Gm.Grey1 + '(Invoke via /agent:<role> <task> or let the model call run_agent)' + $script:Gm.Reset)
    foreach ($ln in @(Format-TuiCardBox -Header $hdr -BodyLines $body -Width $w)) {
        Write-Host $ln
    }
}

function Write-TuiSkillsCard {
    param([string]$RootPath, [string]$ConfigDir)
    $null = Get-SkillsCatalog -Root $RootPath -ConfigDir $ConfigDir
    $w = Get-TerminalWidth
    $hdr = ' ' + $script:Gm.BoldOrange + 'Available Skills' + $script:Gm.Reset + ' '
    $body = @()
    if (-not $script:SkillsByName -or $script:SkillsByName.Count -eq 0) {
        $body += ($script:Gm.Grey1 + 'No skills found in .shellossus/skills or ~/.shellossus/skills.' + $script:Gm.Reset)
    }
    else {
        foreach ($sKey in @($script:SkillsByName.Keys | Sort-Object)) {
            $sObj = $script:SkillsByName[$sKey]
            $body += ($script:Gm.Aqua + ("{0,-18} " -f (Format-TuiText $sObj.name)) + $script:Gm.Fg + (Format-TuiText $sObj.description) + $script:Gm.Reset)
        }
        $body += ($script:Gm.Grey1 + '(Invoke via /skill:<name> [args])' + $script:Gm.Reset)
    }
    foreach ($ln in @(Format-TuiCardBox -Header $hdr -BodyLines $body -Width $w)) {
        Write-Host $ln
    }
}
