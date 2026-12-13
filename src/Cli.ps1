# CLI entrypoint: interactive setup, configuration resolution, single-shot execution, and interactive REPL loop.

if (-not $LibraryOnly) {
    if ($InternalWorker) {
        if ($InternalWorker -notin @('http', 'web', 'subagent')) {
            throw 'Unsupported internal worker mode.'
        }
        $script:InternalWorkerFailed = $false
        switch ($InternalWorker) {
            'http' { Invoke-InternalHttpWorker }
            'web' { Invoke-InternalWebWorker }
            'subagent' { Invoke-InternalSubagentWorker }
        }
        if ($script:InternalWorkerFailed) { exit 1 }
        return
    }
    $script:OutputMode = if ($Mode) { $Mode.ToLower() } else { 'text' }
    if ($script:OutputMode -notin @('text', 'json')) { throw 'Mode must be text or json.' }
    $null = Set-AgentNoColor -Enabled (Resolve-AgentNoColorSetting -Bound $script:StartupNoColorBound -Value $script:StartupNoColorValue)
    if ($Help -or (($PSBoundParameters.Keys -contains 'BaseUrl') -and ($BaseUrl -ceq '--help'))) {
        Write-AgentCliHelp -Mode $script:OutputMode
        return
    }
    if ($Version) {
        if ($script:OutputMode -eq 'json') {
            Write-Output (ConvertTo-AsciiJson -Json (@{ type = 'version'; version = [string]$script:AgentVersion } | ConvertTo-Json -Compress))
        }
        else {
            Write-Output "shellossus $($script:AgentVersion)"
        }
        return
    }
    if ($Install) {
        $targetAgentPath = if ($PSCommandPath) { $PSCommandPath } else { Join-Path $PSScriptRoot 'shellossus.ps1' }
        Invoke-AgentProfileInstall -AgentPath $targetAgentPath -ProfilePath $ProfilePath -Shortcut $Shortcut -ShortcutSpecified:($PSBoundParameters.Keys -contains 'Shortcut') -NoShortcut:$NoShortcut
        if (-not $Setup -and -not $Doctor) { return }
    }
    $config = @{}
    $script:AgentConfigPath = $ConfigPath
    $doctorConfigState = 'loaded'
    try {
        $script:AgentConfigPath = Format-ConfigPath -Path $ConfigPath
        if (-not (Test-Path -LiteralPath $ConfigPath)) { $doctorConfigState = 'missing' }
        $config = Read-AgentConfig -Path $ConfigPath
    }
    catch {
        if ($Doctor) {
            $doctorConfigState = 'invalid'
        }
        elseif ($Setup) {
            $config = @{}
        }
        else {
            Write-AgentJsonEvent -EventType 'turn_end' -Payload @{ status = 'error'; error = $_.Exception.Message }
            throw
        }
    }
    $keyStorageWarning = ''
    if ((Test-AgentConfigHasSecrets -Config $config) -and -not (Test-AgentConfigPrivacy -Path $script:AgentConfigPath)) {
        $keyStorageWarning = if ($config.SHELLOSSUS_API_KEY) {
            'The saved API key is plaintext and config privacy could not be verified. Move settings to a private location or use SHELLOSSUS_API_KEY from the environment.'
        }
        else {
            'Saved secret extra headers are plaintext and config privacy could not be verified. Move settings to a private location or use SHELLOSSUS_EXTRA_HEADERS from the environment.'
        }
        if (-not $Doctor) {
            if ($script:OutputMode -eq 'json') {
                Write-AgentJsonEvent -EventType 'diagnostics' -Payload @{ check = 'key_storage'; status = 'warn'; message = $keyStorageWarning }
            }
            else { Write-Warning $keyStorageWarning }
        }
    }
    if (-not $Theme -and $config.SHELLOSSUS_THEME) { $Theme = $config.SHELLOSSUS_THEME }
    if ($Theme) {
        try {
            $null = Set-AgentTheme -Name $Theme
        }
        catch {
            if (-not $Doctor) {
                Write-AgentJsonEvent -EventType 'turn_end' -Payload @{ status = 'error'; error = $_.Exception.Message }
                throw
            }
        }
    }
    if ($Setup -and -not $Doctor) {
        try {
        if ($script:Gm.OscInit) { $script:OscThemeApplied = $true }
        Write-Host ($script:Gm.OscInit + $script:Gm.Fg + "Save settings to: $(Format-TuiText $ConfigPath)" + $script:Gm.Reset)
        Write-Host ($script:Gm.Yellow + 'A saved API key is plaintext. Leave the key blank to keep an existing key or use SHELLOSSUS_API_KEY at launch.' + $script:Gm.Reset)
        $defaultUrl = $BaseUrl
        if (-not $defaultUrl) { $defaultUrl = $config.SHELLOSSUS_BASE_URL }
        $inputUrl = Read-Host "API base URL including /v1 [$(Format-TuiText $defaultUrl)]"
        if (-not $inputUrl) { $inputUrl = $defaultUrl }
        if (-not (Test-ValidAgentBaseUrl -Url $inputUrl)) { throw 'An HTTPS base URL (or http://localhost / http://127.0.0.1 for local servers) is required. Run: shellossus -Setup' }
        $defaultModel = $Model
        if (-not $defaultModel) { $defaultModel = $config.SHELLOSSUS_MODEL }
        $inputModel = Read-Host "Model ID [$(Format-TuiText $defaultModel)]"
        if (-not $inputModel) { $inputModel = $defaultModel }
        if (-not $inputModel) { throw 'Model ID is required.' }
        $inputKey = Read-AgentApiKey
        if (-not $inputKey) { $inputKey = $config.SHELLOSSUS_API_KEY }
        $defaultWorkspace = ''
        if ($PSBoundParameters.Keys -contains 'Workspace') { $defaultWorkspace = $Workspace }
        elseif ($env:SHELLOSSUS_WORKSPACE) { $defaultWorkspace = $env:SHELLOSSUS_WORKSPACE }
        elseif ($config.SHELLOSSUS_WORKSPACE) { $defaultWorkspace = $config.SHELLOSSUS_WORKSPACE }
        $wsPrompt = if ($defaultWorkspace) { "Default workspace [$(Format-TuiText $defaultWorkspace)] (Enter keeps saved, '-' clears)" } else { 'Default workspace (Enter = current folder at each launch)' }
        $inputWorkspace = Read-Host $wsPrompt
        if (-not $inputWorkspace) { $inputWorkspace = $defaultWorkspace }
        elseif ($inputWorkspace.Trim() -eq '-') { $inputWorkspace = '' }
        $newCfg = @{
            SHELLOSSUS_BASE_URL = $inputUrl
            SHELLOSSUS_MODEL = $inputModel
            SHELLOSSUS_API_KEY = $inputKey
            SHELLOSSUS_WORKSPACE = $inputWorkspace
        }
        foreach ($optK in @('SHELLOSSUS_CONTEXT_WINDOW', 'SHELLOSSUS_COMPACT_THRESHOLD', 'SHELLOSSUS_REQUEST_TIMEOUT_SEC', 'SHELLOSSUS_STREAM', 'SHELLOSSUS_THEME', 'SHELLOSSUS_SEARCH_URL', 'SHELLOSSUS_AUTH_HEADER', 'SHELLOSSUS_MAX_TOKENS', 'SHELLOSSUS_TEMPERATURE', 'SHELLOSSUS_EXTRA_HEADERS')) {
            if ($config.ContainsKey($optK) -and $null -ne $config[$optK] -and ([string]$config[$optK]).Length -gt 0) { $newCfg[$optK] = $config[$optK] }
        }
        if (($PSBoundParameters.Keys -contains 'ContextWindow') -and $ContextWindow) { $newCfg['SHELLOSSUS_CONTEXT_WINDOW'] = $ContextWindow }
        if (($PSBoundParameters.Keys -contains 'CompactThreshold') -and $CompactThreshold) { $newCfg['SHELLOSSUS_COMPACT_THRESHOLD'] = $CompactThreshold }
        if ($script:StartupRequestTimeoutBound -and $script:StartupRequestTimeoutSpec) {
            $null = Set-AgentRequestTimeout -TimeoutSpec $script:StartupRequestTimeoutSpec
            $newCfg['SHELLOSSUS_REQUEST_TIMEOUT_SEC'] = [string]$script:RequestTimeoutSec
        }
        if ($script:StartupStreamBound) {
            $null = Set-AgentStreamSetting -StreamSpec ($(if ($script:StartupStreamValue) { 'true' } else { 'false' }))
            $newCfg['SHELLOSSUS_STREAM'] = if ($script:StreamRequests) { 'true' } else { 'false' }
        }
        if ($script:StartupAuthHeaderBound) {
            if ($script:StartupAuthHeaderSpec -and $script:StartupAuthHeaderSpec.Trim()) {
                $newCfg['SHELLOSSUS_AUTH_HEADER'] = Set-AgentAuthHeader -HeaderSpec $script:StartupAuthHeaderSpec
            }
            else {
                $null = $newCfg.Remove('SHELLOSSUS_AUTH_HEADER')
            }
        }
        if ($script:StartupMaxTokensBound) {
            $mtVal = Set-AgentMaxTokens -MaxTokensSpec $script:StartupMaxTokensSpec
            if ($mtVal -gt 0) {
                $newCfg['SHELLOSSUS_MAX_TOKENS'] = [string]$mtVal
            }
            else {
                $null = $newCfg.Remove('SHELLOSSUS_MAX_TOKENS')
            }
        }
        if ($script:StartupTemperatureBound) {
            $tempVal = Set-AgentTemperature -TemperatureSpec $script:StartupTemperatureSpec
            if ($null -ne $tempVal) {
                $newCfg['SHELLOSSUS_TEMPERATURE'] = $script:StartupTemperatureSpec.Trim()
            }
            else {
                $null = $newCfg.Remove('SHELLOSSUS_TEMPERATURE')
            }
        }
        if (($PSBoundParameters.Keys -contains 'Theme') -and $Theme -and $script:ActiveTheme) { $newCfg['SHELLOSSUS_THEME'] = $script:ActiveTheme }
        try { Save-AgentConfig -Path $ConfigPath -Config $newCfg }
        finally {
            $newCfg.Clear()
            $config.Clear()
            Remove-Variable inputKey -ErrorAction SilentlyContinue
        }
        Write-Host ($script:Gm.BoldGreen + 'Settings saved. Run shellossus -Doctor to check them, then start shellossus from your working folder.' + $script:Gm.Reset)
        return
        }
        finally {
            Reset-AgentTerminalPalette
        }
    }
    if ($Mascot) {
        if ($Mode -ine 'json') { Write-TuiMascotCard -Mode 'full' }
        return
    }
    if (-not $BaseUrl) { $BaseUrl = $config.SHELLOSSUS_BASE_URL }
    if (-not $Model) { $Model = $config.SHELLOSSUS_MODEL }
    if ($PSBoundParameters.Keys -notcontains 'Workspace') {
        if ($env:SHELLOSSUS_WORKSPACE) { $Workspace = $env:SHELLOSSUS_WORKSPACE }
        elseif ($config.SHELLOSSUS_WORKSPACE) { $Workspace = $config.SHELLOSSUS_WORKSPACE }
    }
    try {
        $configDir = if ($script:AgentConfigPath) { Split-Path $script:AgentConfigPath -Parent } else { '' }
        if (-not $configDir) { $configDir = '.' }
        $sessionDir = if ($SessionDir) { $SessionDir } else { Join-Path $configDir 'sessions' }
    }
    catch {
        if (-not $Doctor) { throw }
        $doctorConfigState = 'invalid'
        $sessionDir = $SessionDir
    }
    $effectiveTimeoutSpec = if ($script:StartupRequestTimeoutSpec) { $script:StartupRequestTimeoutSpec } elseif ($config.SHELLOSSUS_REQUEST_TIMEOUT_SEC) { $config.SHELLOSSUS_REQUEST_TIMEOUT_SEC } else { '' }
    $effectiveStreamSpec = if ($script:StartupStreamBound) {
        if ($script:StartupStreamValue) { 'true' } else { 'false' }
    }
    elseif ($null -ne $env:SHELLOSSUS_STREAM -and ([string]$env:SHELLOSSUS_STREAM).Trim().Length -gt 0) {
        [string]$env:SHELLOSSUS_STREAM
    }
    elseif ($config.ContainsKey('SHELLOSSUS_STREAM') -and $null -ne $config['SHELLOSSUS_STREAM'] -and ([string]$config['SHELLOSSUS_STREAM']).Trim().Length -gt 0) {
        [string]$config['SHELLOSSUS_STREAM']
    }
    else {
        ''
    }
    $effectiveAuthHeaderSpec = if ($script:StartupAuthHeaderBound) {
        [string]$script:StartupAuthHeaderSpec
    }
    elseif ($null -ne $script:StartupAuthHeaderSpec -and ([string]$script:StartupAuthHeaderSpec).Trim().Length -gt 0) {
        [string]$script:StartupAuthHeaderSpec
    }
    elseif ($config.ContainsKey('SHELLOSSUS_AUTH_HEADER') -and $null -ne $config['SHELLOSSUS_AUTH_HEADER'] -and ([string]$config['SHELLOSSUS_AUTH_HEADER']).Trim().Length -gt 0) {
        [string]$config['SHELLOSSUS_AUTH_HEADER']
    }
    else { '' }
    $effectiveMaxTokensSpec = if ($script:StartupMaxTokensBound) {
        [string]$script:StartupMaxTokensSpec
    }
    elseif ($null -ne $script:StartupMaxTokensSpec -and ([string]$script:StartupMaxTokensSpec).Trim().Length -gt 0) {
        [string]$script:StartupMaxTokensSpec
    }
    elseif ($config.ContainsKey('SHELLOSSUS_MAX_TOKENS') -and $null -ne $config['SHELLOSSUS_MAX_TOKENS'] -and ([string]$config['SHELLOSSUS_MAX_TOKENS']).Trim().Length -gt 0) {
        [string]$config['SHELLOSSUS_MAX_TOKENS']
    }
    else { '' }
    $effectiveTemperatureSpec = if ($script:StartupTemperatureBound) {
        [string]$script:StartupTemperatureSpec
    }
    elseif ($null -ne $script:StartupTemperatureSpec -and ([string]$script:StartupTemperatureSpec).Trim().Length -gt 0) {
        [string]$script:StartupTemperatureSpec
    }
    elseif ($config.ContainsKey('SHELLOSSUS_TEMPERATURE') -and $null -ne $config['SHELLOSSUS_TEMPERATURE'] -and ([string]$config['SHELLOSSUS_TEMPERATURE']).Trim().Length -gt 0) {
        [string]$config['SHELLOSSUS_TEMPERATURE']
    }
    else { '' }
    $effectiveExtraHeadersSpec = if ($null -ne $env:SHELLOSSUS_EXTRA_HEADERS -and ([string]$env:SHELLOSSUS_EXTRA_HEADERS).Trim().Length -gt 0) {
        [string]$env:SHELLOSSUS_EXTRA_HEADERS
    }
    elseif ($config.ContainsKey('SHELLOSSUS_EXTRA_HEADERS') -and $null -ne $config['SHELLOSSUS_EXTRA_HEADERS'] -and ([string]$config['SHELLOSSUS_EXTRA_HEADERS']).Trim().Length -gt 0) {
        [string]$config['SHELLOSSUS_EXTRA_HEADERS']
    }
    else { '' }
    if ($Doctor) {
        $doctorKey = Get-AgentConfiguredApiKey -Config $config
        try {
            $report = Get-AgentDoctorReport -BaseUrl $BaseUrl -ModelId $Model -ApiKey $doctorKey -Workspace $Workspace -SessionDir $sessionDir -NoSession:$NoSession -ConfigState $doctorConfigState -KeyStorageWarning $keyStorageWarning -RequestTimeoutSpec $effectiveTimeoutSpec -StreamSpec $effectiveStreamSpec -AuthHeaderSpec $effectiveAuthHeaderSpec -MaxTokensSpec $effectiveMaxTokensSpec -TemperatureSpec $effectiveTemperatureSpec -ExtraHeadersSpec $effectiveExtraHeadersSpec
            Write-AgentDoctorReport -Report $report -Mode $Mode
        }
        finally { Remove-Variable doctorKey -ErrorAction SilentlyContinue; $config.Clear() }
        exit $report.exit_code
    }
    if ($effectiveTimeoutSpec) {
        try {
            $null = Set-AgentRequestTimeout -TimeoutSpec $effectiveTimeoutSpec
        }
        catch {
            Write-AgentJsonEvent -EventType 'turn_end' -Payload @{ status = 'error'; error = $_.Exception.Message }
            throw
        }
    }
    else {
        $script:RequestTimeoutSec = 180
    }
    try {
        $null = Set-AgentStreamSetting -StreamSpec $effectiveStreamSpec
    }
    catch {
        Write-AgentJsonEvent -EventType 'turn_end' -Payload @{ status = 'error'; error = $_.Exception.Message }
        throw
    }
    $effectiveSearchUrl = if ($null -ne $env:SHELLOSSUS_SEARCH_URL -and ([string]$env:SHELLOSSUS_SEARCH_URL).Trim().Length -gt 0) {
        [string]$env:SHELLOSSUS_SEARCH_URL
    }
    elseif ($config.ContainsKey('SHELLOSSUS_SEARCH_URL') -and $null -ne $config['SHELLOSSUS_SEARCH_URL'] -and ([string]$config['SHELLOSSUS_SEARCH_URL']).Trim().Length -gt 0) {
        [string]$config['SHELLOSSUS_SEARCH_URL']
    }
    else {
        ''
    }
    try {
        $null = Set-AgentSearchUrl -UrlSpec $effectiveSearchUrl
        $null = Set-AgentAuthHeader -HeaderSpec $effectiveAuthHeaderSpec
        $null = Set-AgentMaxTokens -MaxTokensSpec $effectiveMaxTokensSpec
        $null = Set-AgentTemperature -TemperatureSpec $effectiveTemperatureSpec
        $null = Set-AgentExtraHeaders -HeadersSpec $effectiveExtraHeadersSpec
    }
    catch {
        Write-AgentJsonEvent -EventType 'turn_end' -Payload @{ status = 'error'; error = $_.Exception.Message }
        throw
    }
    $rootItem = Get-Item -LiteralPath $Workspace -Force -ErrorAction Stop
    if (-not $rootItem.PSIsContainer) { throw 'Workspace must be a directory.' }
    $rootPath = Resolve-AgentPath -Root $rootItem.FullName -RelativePath '.'
    $script:ActiveWorkspace = $rootPath
    if (-not $Session -and -not $Continue -and -not $Fork -and $Export -and ($Export -match '\.jsonl$') -and (Test-Path -LiteralPath $Export)) {
        $config.Clear()
        $expState = @{ session_id = ''; workspace = $rootPath; model = $Model; messages = @() }
        Invoke-SessionResume -SessionFile $Export -State $expState -CurrentWorkspace $rootPath | Out-Null
        $outHtml = $Export -replace '\.jsonl$', '.html'
        $null = Export-AgentSessionOutput -State $expState -ExportPath $outHtml -RootPath $rootPath -Model $Model
        return
    }
    if (-not $Export) {
        if (-not $BaseUrl -and $script:OutputMode -ne 'json') { $BaseUrl = Read-Host 'API base URL (including /v1)' }
        if (-not (Test-ValidAgentBaseUrl -Url $BaseUrl)) {
            $urlErr = 'An HTTPS base URL (or http://localhost / http://127.0.0.1 for local servers) is required. Run: shellossus -Setup'
            Write-AgentJsonEvent -EventType 'turn_end' -Payload @{ status = 'error'; error = $urlErr }
            throw $urlErr
        }
        if (-not $Model -and $script:OutputMode -ne 'json') { $Model = Read-Host 'Model ID' }
        if (-not $Model) {
            $mdlErr = 'Model ID is required.'
            Write-AgentJsonEvent -EventType 'turn_end' -Payload @{ status = 'error'; error = $mdlErr }
            throw $mdlErr
        }
    }
    if ($MaxSteps -lt 1 -or $MaxSteps -gt 500) { throw 'MaxSteps must be between 1 and 500.' }
    if ($MaxRepeatCalls -lt 1 -or $MaxRepeatCalls -gt 50) { throw 'MaxRepeatCalls must be between 1 and 50.' }
    $script:MaxRepeatToolCalls = $MaxRepeatCalls
    if (-not $ContextWindow -and $config.SHELLOSSUS_CONTEXT_WINDOW) { $ContextWindow = $config.SHELLOSSUS_CONTEXT_WINDOW }
    if (-not $CompactThreshold -and $config.SHELLOSSUS_COMPACT_THRESHOLD) { $CompactThreshold = $config.SHELLOSSUS_COMPACT_THRESHOLD }
    if ($ContextWindow -or $CompactThreshold) {
        $null = Set-AgentContextLimits -WindowSpec $ContextWindow -CompactSpec $CompactThreshold
    }
    if ($Permission -notin @('ReadOnly', 'Ask', 'AutoEdit', 'Auto')) { throw 'Permission must be one of: ReadOnly, Ask, AutoEdit, Auto.' }
    $script:AgentPermission = $Permission
    $script:StartupAgentPermission = $Permission
    $script:StartupPermissionSpecified = ($PSBoundParameters.Keys -contains 'Permission')
    if ($env:SHELLOSSUS_SUB_AUTO_WEB -eq '1') { $script:AutoApproveWeb = $true }
    $script:EnabledTools = @(if ($Tools) { $Tools -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ } })
    $script:ExcludedTools = @(if ($ExcludeTools) { $ExcludeTools -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ } })
    if ($HideReasoning) { $script:ShowReasoning = 'hide' }
    if ($ReasoningEffort -and $ReasoningEffort -notin @('low', 'medium', 'high')) {
        throw 'ReasoningEffort must be low, medium, or high.'
    }
    $endpoint = ''
    $agentKey = ''
    if (-not $Export) {
        $endpoint = $BaseUrl.TrimEnd('/') + '/chat/completions'
        $agentKey = Get-AgentConfiguredApiKey -Config $config
        $config.Clear()
        if (-not $agentKey -and (Test-IsLoopbackBaseUrl -Url $BaseUrl)) {
            $agentKey = 'local'
        }
        if (-not $agentKey -and $script:OutputMode -ne 'json') {
            $agentKey = Read-AgentApiKey
        }
        if (-not $agentKey) {
            $keyErr = 'API key is required.'
            Write-AgentJsonEvent -EventType 'turn_end' -Payload @{ status = 'error'; error = $keyErr }
            throw $keyErr
        }
    }
    else {
        $config.Clear()
    }
    $sessionId = 'sess-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + (Get-Random -Minimum 100000 -Maximum 999999)
    $sessionFile = if ($NoSession) { '' } else { Join-Path $sessionDir ($sessionId + '.jsonl') }
    $fullSystemPrompt = Build-SystemPrompt -Root $rootPath -ConfigDir $configDir
    $system = @{ role = 'system'; content = $fullSystemPrompt }
    $state = @{
        session_id = $sessionId
        session_name = $SessionName
        workspace = $rootPath
        model = $Model
        messages = @($system)
        tree_entries = @()
        usage_input_tokens = 0
        usage_output_tokens = 0
    }
    $script:ActiveSessionId = $sessionId
    $script:ActiveSessionFile = $sessionFile
    $script:ActiveModelId = $Model
    Sync-AgentCapabilities -State $state | Out-Null
    $undoStack = @()
    $undoBox = @{ undo_stack = @() }
    $lastFailedQuestion = ''
    $lastFailedAttachmentSource = ''
    if ($Session) {
        $candSess = if (Test-Path -LiteralPath $Session) { $Session } else { Join-Path $sessionDir (Split-Path $Session -Leaf) }
        if (-not (Test-Path -LiteralPath $candSess) -and ($candSess -notmatch '\.jsonl$')) { $candSess += '.jsonl' }
        if (Test-Path -LiteralPath $candSess) {
            $sessionFile = if ($NoSession) { '' } else { $candSess }
            Invoke-SessionResume -SessionFile $candSess -State $state -CurrentWorkspace $rootPath | Out-Null
            if ($NoSession) { $script:ActiveSessionFile = '' }
            if ($PSBoundParameters.Keys -notcontains 'Model' -and $state.model) { $Model = $state.model }
        }
        elseif (-not $NoSession) {
            $sessionFile = $candSess
        }
    }
    elseif ($Fork) {
        $candFork = if (Test-Path -LiteralPath $Fork) { $Fork } else { Join-Path $sessionDir (Split-Path $Fork -Leaf) }
        if (-not (Test-Path -LiteralPath $candFork) -and ($candFork -notmatch '\.jsonl$')) { $candFork += '.jsonl' }
        if (-not (Test-Path -LiteralPath $candFork)) { throw "Session file to fork not found: $Fork" }
        $srcState = @{ session_id = ''; workspace = $rootPath; model = $Model; messages = @() }
        Invoke-SessionResume -SessionFile $candFork -State $srcState -CurrentWorkspace $rootPath | Out-Null
        $forkRes = Invoke-SessionFork -State $srcState -SessionDir $sessionDir -NewName $SessionName -NoSession:$NoSession
        $state = $forkRes.state
        $sessionFile = if ($NoSession) { '' } else { $forkRes.session_file }
        if ($PSBoundParameters.Keys -notcontains 'Model' -and $state.model) { $Model = $state.model }
    }
    elseif ($Continue) {
        $latestProjectSession = Find-ProjectSession -SessionDir $sessionDir -Workspace $rootPath
        if ($latestProjectSession) {
            $sessionFile = if ($NoSession) { '' } else { $latestProjectSession }
            Invoke-SessionResume -SessionFile $latestProjectSession -State $state -CurrentWorkspace $rootPath | Out-Null
            if ($NoSession) { $script:ActiveSessionFile = '' }
            if ($PSBoundParameters.Keys -notcontains 'Model' -and $state.model) { $Model = $state.model }
        }
    }
    $script:ActiveSessionFile = $sessionFile
    if ($Export) {
        $null = Export-AgentSessionOutput -State $state -ExportPath $Export -RootPath $rootPath -Model $Model
        return
    }
    try {
        if ($Prompt) {
            $tx = Start-AgentTurnTransaction -State $state -UndoBox $undoBox -UndoStack $undoStack
            try {
                $expandedPrompt = $Prompt
                if (-not $LiteralPrompt) {
                    $tplPrompt = Resolve-PromptTemplate -Root $rootPath -ConfigDir $configDir -InputText $Prompt.Trim()
                    $effectivePrompt = if ($null -ne $tplPrompt) { $tplPrompt } else { $Prompt }
                    $expandedPrompt = Expand-UserPrompt -Root $rootPath -Prompt $effectivePrompt -AttachmentSource $Prompt
                }
                $state.messages += @{ role = 'user'; content = $expandedPrompt }
                Invoke-AgentTurn -State $state -Endpoint $endpoint -ModelId $Model -ApiKey $agentKey -Root $rootPath -Steps $MaxSteps -Transaction $tx
                Save-AgentSession -SessionFile $sessionFile -State $state -Workspace $rootPath -Model $Model
                Complete-AgentTurnTransaction -Transaction $tx -DiscardUndoFrame
            }
            catch {
                $errMsg = Format-AgentError -ErrorRecord $_
                $rollback = Undo-AgentTurnTransaction -Transaction $tx -State $state -Reason 'turn_failed'
                $undoStack = @($tx.undo_box.undo_stack)
                $errorPayload = @{ status = 'error'; error = $errMsg }
                if (-not $rollback.succeeded) {
                    $errorPayload.rollback_error = $rollback.error
                    if ($rollback.recovery_manifest) {
                        $errorPayload.recovery_manifest = [string]$rollback.recovery_manifest
                    }
                    if ($script:OutputMode -ne 'json') {
                        $rbMsg = 'Rollback did not succeed: ' + (Format-TuiText $rollback.error)
                        if ($rollback.recovery_manifest) {
                            $rbMsg += ' Recovery manifest: ' + (Format-TuiText $rollback.recovery_manifest)
                        }
                        Write-Host ($script:Gm.Red + $rbMsg + $script:Gm.Reset)
                    }
                }
                Write-AgentJsonEvent -EventType 'turn_end' -Payload $errorPayload
                throw (Format-TuiText $errMsg)
            }
            finally {
                if ($tx.state -eq 'active') {
                    $null = Undo-AgentTurnTransaction -Transaction $tx -State $state -Reason 'pipeline_stopped'
                    $undoStack = @($tx.undo_box.undo_stack)
                }
            }
            # Keep output errors outside the rollback handler once the changes are committed.
            if ($tx.pending_turn_end) {
                Write-AgentJsonEvent -EventType 'turn_end' -Payload $tx.pending_turn_end
            }
            return
        }
        if ($script:OutputMode -eq 'json') {
            $jsonReplErr = '-Mode json requires -Prompt.'
            Write-AgentJsonEvent -EventType 'turn_end' -Payload @{ status = 'error'; error = $jsonReplErr }
            throw $jsonReplErr
        }
        Write-TuiStartupBanner -RootPath $rootPath -ConfigDir $configDir -Model $Model
        while ($true) {
            Write-TuiPromptFrame -State $state -Root $rootPath -Model $Model -UndoCount $undoStack.Count
            Write-Host ('  ' + $script:Gm.BoldBlue + $script:Box.Arrow + ' You: ' + $script:Gm.Fg) -NoNewline
            $question = Read-TuiMultilineInput
            Write-Host $script:Gm.Reset -NoNewline
            if ($null -eq $question) { break }
            if (-not $question) { continue }
            $rawTrimmed = $question.Trim()
            $trimmedQ = Resolve-ReplCommandAlias -InputText $rawTrimmed
            if ($trimmedQ -eq '/exit' -or $trimmedQ -eq '/quit') { break }
            if ($trimmedQ -eq '/clear' -or $trimmedQ -eq '/new') {
                $newRes = Invoke-ReplNewSessionCommand -State $state -RootPath $rootPath -ConfigDir $configDir -Model $Model -SessionDir $sessionDir -NoSession:$NoSession -UndoStack $undoStack
                $fullSystemPrompt = $newRes.full_system_prompt; $system = $newRes.system
                $sessionFile = $newRes.session_file; $undoStack = @($newRes.undo_stack); $undoBox.undo_stack = @($undoStack); $lastFailedQuestion = ''
                continue
            }
            if ($trimmedQ -match '^/(?:todo|todos)(?:\s+(.+))?$') { Invoke-ReplTodoCommand -State $state -TodoArg $Matches[1]; continue }
            if ($trimmedQ -match '^/(?:memory|mem)(?:\s+(.+))?$') { Invoke-ReplMemoryCommand -State $state -RootPath $rootPath -ConfigDir $configDir -MemArg $Matches[1]; continue }
            if ($trimmedQ -eq '/help' -or $trimmedQ -eq '/hotkeys') { Write-TuiHelpCard; continue }
            if ($trimmedQ -eq '/doctor') {
                $doctorSessionDir = if ($sessionFile) { Split-Path $sessionFile -Parent } else { $sessionDir }
                $docStreamSpec = if ($script:StreamRequests) { 'true' } else { 'false' }
                $docAuthSpec = if ($script:AuthHeaderName) { [string]$script:AuthHeaderName } else { '' }
                $docMaxTokSpec = if ($script:MaxOutputTokens -gt 0) { [string]$script:MaxOutputTokens } else { '' }
                $docTempSpec = if ($null -ne $script:ModelTemperature) { ([string]$script:ModelTemperature).Replace(',', '.') } else { '' }
                $docExtraSpec = if ($script:ExtraHttpHeaders -and $script:ExtraHttpHeaders.Count -gt 0) {
                    ConvertTo-AsciiJson -Json ($script:ExtraHttpHeaders | ConvertTo-Json -Compress)
                }
                else { '' }
                $report = Get-AgentDoctorReport -BaseUrl $BaseUrl -ModelId $Model -ApiKey $agentKey -Workspace $rootPath -SessionDir $doctorSessionDir -NoSession:(-not $sessionFile) -ConfigState $doctorConfigState -KeyStorageWarning $keyStorageWarning -RequestTimeoutSpec ([string]$script:RequestTimeoutSec) -StreamSpec $docStreamSpec -AuthHeaderSpec $docAuthSpec -MaxTokensSpec $docMaxTokSpec -TemperatureSpec $docTempSpec -ExtraHeadersSpec $docExtraSpec
                Write-AgentDoctorReport -Report $report -Mode $script:OutputMode
                continue
            }
            if ($trimmedQ -eq '/mascot') { Write-TuiMascotCard -Mode 'full'; continue }
            if ($trimmedQ -eq '/agents') { Write-TuiAgentsCard -RootPath $rootPath -ConfigDir $configDir; continue }
            if ($trimmedQ -eq '/skills') { Write-TuiSkillsCard -RootPath $rootPath -ConfigDir $configDir; continue }
            if ($trimmedQ -match '^/permission(?:\s+(.+))?$') { Invoke-ReplPermissionCommand -State $state -ReqPerm $(if ($Matches[1]) { $Matches[1].Trim() } else { '' }); continue }
            if ($trimmedQ -match '^/diagnostics(?:\s+(.+))?$') { Invoke-ReplDiagnosticsCommand -RootPath $rootPath -Arg $Matches[1]; continue }
            if ($trimmedQ -match '^/(?:reasoning|thinking)(?:\s+(.+))?$') { Invoke-ReplReasoningCommand -ArgR $(if ($Matches[1]) { $Matches[1].Trim().ToLower() } else { '' }); continue }
            if ($trimmedQ -match '^/name(?:\s+(.+))?$') { Invoke-ReplNameCommand -State $state -SessionFile $sessionFile -RootPath $rootPath -Model $Model -NameArg $Matches[1]; continue }
            if ($trimmedQ -match '^/tree(?:\s+(.+))?$') {
                $treeRes = Invoke-ReplTreeCommand -State $state -SessionFile $sessionFile -RootPath $rootPath -Model $Model -UndoStack $undoStack -TargetEntryId $Matches[1]
                $undoStack = @($treeRes.undo_stack); $undoBox.undo_stack = @($undoStack)
                continue
            }
            if ($trimmedQ -match '^/(?:fork|clone)(?:\s+(.+))?$') {
                $forkRes = Invoke-ReplForkCommand -State $state -SessionDir $sessionDir -SessionFile $sessionFile -NoSession:$NoSession -UndoStack $undoStack -ForkEntryId $Matches[1]
                $state = $forkRes.state; $sessionFile = $forkRes.session_file; $undoStack = @($forkRes.undo_stack); $undoBox.undo_stack = @($undoStack)
                continue
            }
            if ($trimmedQ -match '^/(?:export|share)(?:\s+(.+))?$') { Invoke-ReplExportCommand -State $state -RootPath $rootPath -Model $Model -ExportArg $Matches[1]; continue }
            if ($trimmedQ -match '^/import(?:\s+(.+))?$') {
                $impRes = Invoke-ReplImportCommand -State $state -RootPath $rootPath -SessionFile $sessionFile -Model $Model -NoSession:$NoSession -UndoStack $undoStack -LastFailedQuestion $lastFailedQuestion -ImportArg $Matches[1]
                $sessionFile = $impRes.session_file; $Model = $impRes.model
                $undoStack = @($impRes.undo_stack); $undoBox.undo_stack = @($undoStack); $lastFailedQuestion = $impRes.last_failed_question
                continue
            }
            if ($trimmedQ -eq '/copy') { Invoke-ReplCopyCommand -State $state; continue }
            if ($trimmedQ -eq '/reload') {
                $reloadRes = Invoke-ReplReloadCommand -State $state -SystemMessage $system -RootPath $rootPath -ConfigDir $configDir
                $fullSystemPrompt = $reloadRes.full_system_prompt; $system = $reloadRes.system
                continue
            }
            if ($trimmedQ -match '^/save(?:\s+(.+))?$') {
                $saveRes = Invoke-ReplSaveCommand -State $state -SessionDir $sessionDir -SessionFile $sessionFile -RootPath $rootPath -Model $Model -SaveArg $Matches[1]
                $sessionFile = $saveRes.session_file
                continue
            }
            if ($trimmedQ -eq '/undo') {
                $undoRes = Invoke-ReplUndoCommand -State $state -SessionFile $sessionFile -RootPath $rootPath -Model $Model -UndoStack $undoStack
                $undoStack = @($undoRes.undo_stack); $undoBox.undo_stack = @($undoStack)
                continue
            }
            if ($trimmedQ -eq '/status' -or $trimmedQ -eq '/tokens' -or $trimmedQ -eq '/session') {
                foreach ($sLn in @(Format-TuiStatusCard -State $state -Model $Model -MaxSteps $MaxSteps -SessionFile $sessionFile -UndoCount $undoStack.Count)) { Write-Host $sLn }
                continue
            }
            if ($trimmedQ -match '^/context(?:\s+(.+))?$') { Invoke-ReplContextCommand -State $state -CtxArg $(if ($Matches[1]) { $Matches[1].Trim() } else { '' }); continue }
            if ($trimmedQ -match '^/model(?:\s+(.+))?$') { $Model = Invoke-ReplModelCommand -State $state -CurrentModel $Model -SessionDir $sessionDir -NewModel $Matches[1] -SessionFile $sessionFile -RootPath $rootPath; continue }
            if ($trimmedQ -match '^/theme(?:\s+(.+))?$') { Invoke-ReplThemeCommand -ThemeArg $(if ($Matches[1]) { $Matches[1].Trim() } else { '' }); continue }
            if ($trimmedQ -match '^/compact(?:\s+(.+))?$') { Invoke-ReplCompactCommand -State $state -Endpoint $endpoint -Model $Model -ApiKey $agentKey -SessionFile $sessionFile -RootPath $rootPath -Focus $Matches[1]; continue }
            if ($trimmedQ -eq '/sessions' -or $trimmedQ -match '^/resume(?:\s+(.+))?$') {
                $resArg = if ($trimmedQ -ne '/sessions' -and $Matches[1]) { $Matches[1] } else { '' }
                $sessRes = Invoke-ReplSessionsCommand -State $state -SessionDir $sessionDir -SessionFile $sessionFile -RootPath $rootPath -Model $Model -UndoStack $undoStack -LastFailedQuestion $lastFailedQuestion -ResumeArg $resArg -NoSession:$NoSession
                $sessionFile = $sessRes.session_file; $Model = $sessRes.model
                $undoStack = @($sessRes.undo_stack); $undoBox.undo_stack = @($undoStack); $lastFailedQuestion = $sessRes.last_failed_question
                continue
            }
            if ($trimmedQ -match '^/continue(?:\s+(.+))?$') {
                $contRes = Invoke-ReplContinueCommand -State $state -Endpoint $endpoint -Model $Model -ApiKey $agentKey -RootPath $rootPath -SessionFile $sessionFile -MaxSteps $MaxSteps -UndoStack $undoStack -LastFailedQuestion $lastFailedQuestion -ContinueArg $Matches[1] -UndoBox $undoBox
                $undoStack = @($contRes.undo_stack); $undoBox.undo_stack = @($undoStack); $lastFailedQuestion = $contRes.last_failed_question
                continue
            }
            $attachmentSource = $question
            if ($trimmedQ -eq '/retry') {
                if (-not $lastFailedQuestion) {
                    Write-Host ($script:Gm.Grey1 + '  No failed request to retry.' + $script:Gm.Reset)
                    continue
                }
                $question = $lastFailedQuestion
                $attachmentSource = $lastFailedAttachmentSource
                Write-Host ($script:Gm.Aqua + '  [retry] Resending last failed prompt...' + $script:Gm.Reset)
            }
            elseif ($trimmedQ.StartsWith('/')) {
                $tplText = Resolve-PromptTemplate -Root $rootPath -ConfigDir $configDir -InputText $trimmedQ
                if ($null -eq $tplText) {
                    Write-Host ($script:Gm.Red + "  Unknown command or prompt template: $(Format-TuiText $trimmedQ) (use /help)" + $script:Gm.Reset)
                    continue
                }
                Write-Host ($script:Gm.Aqua + "  [template] Expanded $(Format-TuiText $trimmedQ)" + $script:Gm.Reset)
                $question = $tplText
            }
            if ($trimmedQ.StartsWith('!')) {
                Invoke-ReplBangCommand -State $state -InputText $trimmedQ -RootPath $rootPath -SessionFile $sessionFile -Model $Model
                continue
            }
            $tx = Start-AgentTurnTransaction -State $state -UndoBox $undoBox -UndoStack $undoStack
            try {
                $expandedQuestion = Expand-UserPrompt -Root $rootPath -Prompt $question -AttachmentSource $attachmentSource
                $state.messages += @{ role = 'user'; content = $expandedQuestion }
                Invoke-AgentTurn -State $state -Endpoint $endpoint -ModelId $Model -ApiKey $agentKey -Root $rootPath -Steps $MaxSteps
                Save-AgentSession -SessionFile $sessionFile -State $state -Workspace $rootPath -Model $Model
                Complete-AgentTurnTransaction -Transaction $tx
                $undoStack = @($tx.undo_box.undo_stack)
                $lastFailedQuestion = ''
            }
            catch {
                $lastFailedQuestion = $question
                $lastFailedAttachmentSource = $attachmentSource
                $requestErr = Format-AgentError -ErrorRecord $_
                $rollback = Undo-AgentTurnTransaction -Transaction $tx -State $state -Reason 'turn_failed'
                $undoStack = @($tx.undo_box.undo_stack)
                if ($rollback.succeeded) {
                    Write-Host ($script:Gm.Red + 'Request failed; turn rolled back (use /retry to resend): ' + (Format-TuiText $requestErr) + $script:Gm.Reset)
                }
                else {
                    $rbMsg = 'Request failed; rollback did not succeed: ' + (Format-TuiText $rollback.error)
                    if ($rollback.recovery_manifest) {
                        $rbMsg += ' Recovery manifest: ' + (Format-TuiText $rollback.recovery_manifest)
                    }
                    Write-Host ($script:Gm.Red + $rbMsg + $script:Gm.Reset)
                }
                continue
            }
            finally {
                if ($tx.state -eq 'active') {
                    $null = Undo-AgentTurnTransaction -Transaction $tx -State $state -Reason 'pipeline_stopped'
                    $undoStack = @($tx.undo_box.undo_stack)
                }
            }
        }
    }
    finally {
        Reset-AgentTerminalPalette
        Stop-AgentPersistentHttpWorker
        Clear-AgentUndoBackups -UndoEntries $undoBox.undo_stack -Writes $script:CurrentTurnWrites
        $script:CurrentTurnWrites = @()
        Remove-Variable agentKey -ErrorAction SilentlyContinue
    }
}
