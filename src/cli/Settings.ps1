# Interactive memory, permissions, diagnostics, reasoning, context, model and theme.

function Invoke-ReplMemoryCommand {
    param(
        $State,
        [string]$RootPath,
        [string]$ConfigDir = '',
        [string]$MemArg = ''
    )
    $effConfigDir = if ($ConfigDir) {
        $ConfigDir
    }
    elseif ($script:AgentConfigPath) {
        Split-Path $script:AgentConfigPath -Parent
    }
    else {
        Join-Path (Get-AgentUserRoot) '.shellossus'
    }
    $raw = if ($MemArg) { $MemArg.Trim() } else { '' }
    if ($raw -match '^(?i)all(?:\s+view)?$') {
        $null = Invoke-AgentMemory -Root $RootPath -Arguments @{ action = 'view'; scope = 'workspace'; config_dir = $effConfigDir }
        $null = Invoke-AgentMemory -Root $RootPath -Arguments @{ action = 'view'; scope = 'global'; config_dir = $effConfigDir }
        return
    }
    $scope = 'workspace'
    $rest = $raw
    if ($rest -match '^(?i)(global|g|--global|-g|workspace|ws|--workspace|-w)(?:\s+([\s\S]*))?$') {
        $scTok = $Matches[1].ToLower()
        $scope = if ($scTok -in @('global', 'g', '--global', '-g')) { 'global' } else { 'workspace' }
        $rest = if ($Matches[2]) { $Matches[2].Trim() } else { '' }
    }
    $action = 'view'
    $content = ''
    if (-not $rest -or $rest -match '^(?i)view$') {
        $action = 'view'
    }
    elseif ($rest -match '^(?i)view\s+(global|g|--global|-g|workspace|ws|--workspace|-w)$') {
        $scTok = $Matches[1].ToLower()
        $scope = if ($scTok -in @('global', 'g', '--global', '-g')) { 'global' } else { 'workspace' }
        $action = 'view'
    }
    elseif ($rest -match '^(?i)clear(?:\s+(global|g|--global|-g|workspace|ws|--workspace|-w))?$') {
        if ($Matches[1]) {
            $scTok = $Matches[1].ToLower()
            $scope = if ($scTok -in @('global', 'g', '--global', '-g')) { 'global' } else { 'workspace' }
        }
        $action = 'clear'
    }
    elseif ($rest -match '^(?i)(?:add|append)\s+(?:(--global|-g|--workspace|-w)\s+)?([\s\S]+)$') {
        if ($Matches[1]) {
            $scTok = $Matches[1].ToLower()
            $scope = if ($scTok -in @('--global', '-g')) { 'global' } else { 'workspace' }
        }
        $action = 'append'
        $content = $Matches[2].Trim()
    }
    elseif ($rest -match '^(?i)set\s+(?:(--global|-g|--workspace|-w)\s+)?([\s\S]+)$') {
        if ($Matches[1]) {
            $scTok = $Matches[1].ToLower()
            $scope = if ($scTok -in @('--global', '-g')) { 'global' } else { 'workspace' }
        }
        $action = 'set'
        $content = $Matches[2].Trim()
    }
    else {
        Write-Host ($script:Gm.Red + '  Usage: /memory [workspace|global|all] [view | add <text> | set <text> | clear]' + $script:Gm.Reset)
        return
    }

    try {
        $callArg = @{ action = $action; scope = $scope; content = $content; config_dir = $effConfigDir; user_initiated = $true }
        $null = Invoke-AgentMemory -Root $RootPath -Arguments $callArg
        if ($action -in @('append', 'set', 'clear')) {
            Sync-AgentMemoryContext -State $State -Root $RootPath -ConfigDir $effConfigDir | Out-Null
            if ($action -eq 'clear') {
                Write-Host ($script:Gm.Grey1 + "  Cleared $scope memory." + $script:Gm.Reset)
            }
            elseif ($action -eq 'set') {
                Write-Host ($script:Gm.Green + "  Updated $scope memory." + $script:Gm.Reset)
            }
            else {
                Write-Host ($script:Gm.Green + "  Added $scope memory entry." + $script:Gm.Reset)
            }
        }
    }
    catch {
        Write-Host ($script:Gm.Red + '  ' + (Format-TuiText $_.Exception.Message) + $script:Gm.Reset)
    }
}

function Invoke-ReplPermissionCommand {
    param($State, [string]$ReqPerm = '')
    if (-not $ReqPerm) {
        $permItems = @(
            @{ label = 'ReadOnly'; value = 'ReadOnly'; description = 'Read/search only; no file writes or shell commands'; active = ($script:AgentPermission -eq 'ReadOnly') },
            @{ label = 'Ask'; value = 'Ask'; description = 'Confirm file writes, shell commands, and web requests'; active = ($script:AgentPermission -eq 'Ask') },
            @{ label = 'AutoEdit'; value = 'AutoEdit'; description = 'Auto-approve file edits. Confirm shell commands and web requests'; active = ($script:AgentPermission -eq 'AutoEdit') },
            @{ label = 'Auto'; value = 'Auto'; description = 'Auto-approve file writes, shell commands, and web requests'; active = ($script:AgentPermission -eq 'Auto') }
        )
        $pickedPerm = Invoke-TuiSelector -Title "Permission Mode (current: $($script:AgentPermission))" -Items $permItems
        if ($pickedPerm) { $ReqPerm = [string]$pickedPerm }
    }
    if ($ReqPerm) {
        $matchedPerm = @('ReadOnly', 'Ask', 'AutoEdit', 'Auto') | Where-Object { $_ -ieq $ReqPerm } | Select-Object -First 1
        if ($matchedPerm) {
            $rank = @{ ReadOnly = 0; Ask = 1; AutoEdit = 2; Auto = 3 }
            if ($matchedPerm -ne 'Auto' -and $rank[$matchedPerm] -le $rank[[string]$script:AgentPermission]) {
                $script:AutoApproveCommands = $false
                $script:AutoApproveWeb = $false
            }
            # Older turns cannot restore approvals across an explicit permission selection.
            $script:PermissionRevision++
            $script:AgentPermission = $matchedPerm
            $syncRes = Sync-AgentCapabilities -State $State -RecordTransition
            $toolsInfo = if ($syncRes.tools.Count -gt 0) { $syncRes.tools -join ', ' } else { 'none' }
            Write-Host ($script:Gm.Green + "  Permission mode set to: $($script:AgentPermission) (tools: $toolsInfo)" + $script:Gm.Reset)
        }
        else {
            Write-Host ($script:Gm.Red + '  Invalid permission mode. Choose: ReadOnly, Ask, AutoEdit, Auto' + $script:Gm.Reset)
        }
    }
}

function Invoke-ReplDiagnosticsCommand {
    param([string]$RootPath, [string]$Arg = '')
    if ($Arg) {
        $dArg = $Arg.Trim().ToLower()
        if ($dArg -in @('on', 'true', '1')) {
            $script:Diagnostics = $true
            Write-Host ($script:Gm.Green + '  Diagnostics enabled.' + $script:Gm.Reset)
        }
        elseif ($dArg -in @('off', 'false', '0')) {
            $script:Diagnostics = $false
            Write-Host ($script:Gm.Green + '  Diagnostics disabled.' + $script:Gm.Reset)
        }
        else {
            Write-Host ($script:Gm.Red + '  Usage: /diagnostics [on|off]' + $script:Gm.Reset)
        }
    }
    else {
        $capNow = Get-AgentCapabilities -Root $RootPath
        $tList = if ($capNow.tool_names.Count -gt 0) { $capNow.tool_names -join ', ' } else { 'none' }
        Write-Host ($script:Gm.Aqua + "  Diagnostics: $($script:Diagnostics) | Mode: $($capNow.permission) | Shell: $(Format-TuiText $capNow.environment.shell_exe) $(Format-TuiText $capNow.environment.shell_version) | Tools: $tList" + $script:Gm.Reset)
    }
}

function Invoke-ReplReasoningCommand {
    param([string]$ArgR = '')
    if (-not $ArgR) {
        $effLabel = if ($script:ReasoningEffort) { $script:ReasoningEffort } else { 'default' }
        $rItems = @(
            @{ label = 'compact'; value = 'compact'; description = 'Show last 3 lines of reasoning block'; active = ($script:ShowReasoning -eq 'compact') },
            @{ label = 'full'; value = 'full'; description = 'Show full reasoning block'; active = ($script:ShowReasoning -eq 'full') },
            @{ label = 'hide'; value = 'hide'; description = 'Hide reasoning display'; active = ($script:ShowReasoning -eq 'hide') },
            @{ label = 'low'; value = 'low'; description = 'Set API reasoning_effort = low'; active = ($script:ReasoningEffort -eq 'low') },
            @{ label = 'medium'; value = 'medium'; description = 'Set API reasoning_effort = medium'; active = ($script:ReasoningEffort -eq 'medium') },
            @{ label = 'high'; value = 'high'; description = 'Set API reasoning_effort = high'; active = ($script:ReasoningEffort -eq 'high') },
            @{ label = 'default'; value = 'default'; description = 'Reset API reasoning_effort to provider default'; active = (-not $script:ReasoningEffort) }
        )
        $pickedR = Invoke-TuiSelector -Title "Reasoning (view: $($script:ShowReasoning) | effort: $effLabel)" -Items $rItems
        if ($pickedR) { $ArgR = ([string]$pickedR).ToLower() }
    }
    if ($ArgR) {
        if ($ArgR -in @('compact', 'full', 'hide')) {
            $script:ShowReasoning = $ArgR
            Write-Host ($script:Gm.Green + "  Reasoning display set to: $($script:ShowReasoning)" + $script:Gm.Reset)
        }
        elseif ($ArgR -in @('low', 'medium', 'high')) {
            $script:ReasoningEffort = $ArgR
            Write-Host ($script:Gm.Green + "  Reasoning effort set to: $($script:ReasoningEffort)" + $script:Gm.Reset)
        }
        elseif ($ArgR -eq 'default' -or $ArgR -eq 'off') {
            $script:ReasoningEffort = ''
            Write-Host ($script:Gm.Green + '  Reasoning effort reset to provider default.' + $script:Gm.Reset)
        }
        else {
            Write-Host ($script:Gm.Red + '  Usage: /reasoning [compact|full|hide|low|medium|high|default]' + $script:Gm.Reset)
        }
    }
}

function Invoke-ReplContextCommand {
    param($State, [string]$CtxArg = '')
    if (-not $CtxArg) {
        $curSt = Get-ContextStats -State $State
        $curWinFmt = Format-TokenCount -Tokens $curSt.context_window_tokens
        $curCompFmt = Format-TokenCount -Tokens $curSt.compact_threshold_tokens
        $ctxItems = @(
            @{ label = '128k / 96k (75%)'; value = '128k 96k'; description = 'Default for 128k models (gpt-oss-120b, GPT-4o, DeepSeek, GLM)'; active = ($curSt.context_window_tokens -eq 128000 -and $curSt.compact_threshold_tokens -eq 96000) },
            @{ label = '128k / 80k (62%)'; value = '128k 80k'; description = '128k window with earlier compaction for faster prefill & deep reasoning'; active = ($curSt.context_window_tokens -eq 128000 -and $curSt.compact_threshold_tokens -eq 80000) },
            @{ label = '64k / 48k (75%)'; value = '64k 48k'; description = 'vLLM / corporate server with max_model_len=64k'; active = ($curSt.context_window_tokens -eq 64000 -and $curSt.compact_threshold_tokens -eq 48000) },
            @{ label = '32k / 24k (75%)'; value = '32k 24k'; description = 'Compact deployment with max_model_len=32k'; active = ($curSt.context_window_tokens -eq 32000 -and $curSt.compact_threshold_tokens -eq 24000) },
            @{ label = '200k / 150k (75%)'; value = '200k 150k'; description = 'Large context window (200k tokens)'; active = ($curSt.context_window_tokens -eq 200000 -and $curSt.compact_threshold_tokens -eq 150000) },
            @{ label = '[Custom limits...]'; value = '__custom__'; description = 'Enter "<window> [compact]" e.g. "128k 85k" or "128k 70%"'; active = $false }
        )
        $pickedCtx = Invoke-TuiSelector -Title "Context Window & Auto-Compact (current: $curWinFmt / compact at $curCompFmt)" -Items $ctxItems -PromptText 'Select preset or type "<window> [compact]" (Enter cancels)' -AllowFreeText
        if ($pickedCtx -eq '__custom__') {
            Write-Host ('  ' + $script:Gm.BoldYellow + 'Enter "<window> [compact]" (e.g. 128k 80k or 128k 70%): ' + $script:Gm.Fg) -NoNewline
            $customCtx = Read-Host
            Write-Host $script:Gm.Reset -NoNewline
            if ($customCtx -and $customCtx.Trim()) { $CtxArg = $customCtx.Trim() }
        }
        elseif ($pickedCtx) {
            $CtxArg = [string]$pickedCtx
        }
    }
    if ($CtxArg) {
        try {
            $tokensParts = @($CtxArg -split '\s+' | Where-Object { $_ })
            $limRes = if ($tokensParts.Count -ge 2 -and ($tokensParts[0] -ieq 'compact' -or $tokensParts[0] -ieq 'threshold')) {
                Set-AgentContextLimits -CompactSpec $tokensParts[1]
            }
            elseif ($tokensParts.Count -ge 2) {
                Set-AgentContextLimits -WindowSpec $tokensParts[0] -CompactSpec $tokensParts[1]
            }
            else {
                Set-AgentContextLimits -WindowSpec $tokensParts[0]
            }
            if ($script:AgentConfigPath) {
                $null = Update-AgentConfigOptionalKey -Path $script:AgentConfigPath -Key 'SHELLOSSUS_CONTEXT_WINDOW' -Value "$($limRes.context_window_tokens)"
                $null = Update-AgentConfigOptionalKey -Path $script:AgentConfigPath -Key 'SHELLOSSUS_COMPACT_THRESHOLD' -Value "$($limRes.compact_threshold_tokens)"
            }
            $wFmt = Format-TokenCount -Tokens $limRes.context_window_tokens
            $cFmt = Format-TokenCount -Tokens $limRes.compact_threshold_tokens
            Write-Host ($script:Gm.Green + "  Context window set to $wFmt tokens | Auto-compact threshold: $cFmt ($($limRes.compact_pct)%)" + $script:Gm.Reset)
        }
        catch {
            Write-Host ($script:Gm.Red + '  ' + (Format-TuiText $_.Exception.Message) + $script:Gm.Reset)
        }
    }
}

function Select-ReplModelId {
    param([string]$CurrentModel, [string]$SessionDir, [string]$NewModel = '')
    if (-not $NewModel) {
        $knownModels = @($CurrentModel)
        if (Test-Path -LiteralPath $SessionDir) {
            foreach ($sf in @(Get-ChildItem -LiteralPath $SessionDir -Filter '*.jsonl' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 15)) {
                $mMeta = Get-AgentSessionMeta -SessionFile $sf.FullName
                if ($mMeta -and $mMeta.model -and ($knownModels -notcontains [string]$mMeta.model)) {
                    $knownModels += [string]$mMeta.model
                }
            }
        }
        $mItems = @()
        foreach ($km in $knownModels) {
            $mItems += @{ label = $km; value = $km; description = $(if ($km -eq $CurrentModel) { 'active model' } else { 'recent session model' }); active = ($km -eq $CurrentModel) }
        }
        $mItems += @{ label = '[Custom model ID...]'; value = '__custom__'; description = 'Type any OpenAI-compatible model ID'; active = $false }
        $pickedM = Invoke-TuiSelector -Title "Select Model (current: $CurrentModel)" -Items $mItems -PromptText 'Select number or type model ID (Enter cancels)' -AllowFreeText
        if ($pickedM -eq '__custom__') {
            Write-Host ('  ' + $script:Gm.BoldYellow + 'Enter model ID: ' + $script:Gm.Fg) -NoNewline
            $customM = Read-Host
            Write-Host $script:Gm.Reset -NoNewline
            if ($customM -and $customM.Trim()) { $NewModel = $customM.Trim() }
        }
        elseif ($pickedM) {
            $NewModel = [string]$pickedM
        }
    }
    return $NewModel
}

function Invoke-ReplThemeCommand {
    param([string]$ThemeArg = '')
    if (-not $ThemeArg) {
        $catalog = @(Get-AgentThemesCatalog)
        $tItems = @()
        foreach ($th in $catalog) {
            $tItems += @{
                label       = "$($th.id) ($($th.label))"
                value       = $th.id
                description = $th.description
                active      = ($th.id -eq $script:ActiveTheme)
            }
        }
        $pickedTheme = Invoke-TuiSelector -Title "Color Theme (current: $($script:ActiveTheme))" -Items $tItems
        if ($pickedTheme) { $ThemeArg = [string]$pickedTheme }
    }
    if ($ThemeArg) {
        try {
            $applied = Set-AgentTheme -Name $ThemeArg
            if ($script:OutputMode -ne 'json' -and $script:Gm.OscInit) {
                $script:OscThemeApplied = $true
                Write-Host $script:Gm.OscInit -NoNewline
            }
            if ($script:AgentConfigPath) {
                $null = Update-AgentConfigOptionalKey -Path $script:AgentConfigPath -Key 'SHELLOSSUS_THEME' -Value $applied.id
            }
            Write-Host ($script:Gm.Green + "  Theme set to: $($applied.id) ($($applied.label))" + $script:Gm.Reset)
        }
        catch {
            Write-Host ($script:Gm.Red + '  ' + (Format-TuiText $_.Exception.Message) + $script:Gm.Reset)
        }
    }
}
