# Worker and utility modes, setup wizard and configuration resolution.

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
}
