# Web approvals, error formatting and HTML extraction.

function Test-AgentWebAutoApproval {
    param([string]$Permission = $script:AgentPermission)
    return ($Permission -eq 'Auto' -or $script:AutoApproveWeb)
}

function Request-AgentWebConfirmation {
    param([string]$ToolName, [string]$Target)
    if (Test-AgentWebAutoApproval) {
        return @{ approved = $true; response = $null }
    }
    if ($script:OutputMode -eq 'json') {
        return @{
            approved = $false
            response = (@{
                status = 'cancelled'
                message = 'Interactive confirmation is disabled in JSON mode. Use -Permission Auto to allow outbound web requests.'
            } | ConvertTo-Json -Compress)
        }
    }
    Write-Host ("`n  " + $script:Gm.Grey0 + $script:Box.TL + $script:Box.H + ' ' + $script:Gm.BoldYellow + $script:Box.Arrow + " $(Format-TuiText $ToolName) " + $script:Gm.Fg1 + (Format-TuiText $Target) + $script:Gm.Reset)
    $promptStr = '  ' + $script:Gm.Grey0 + $script:Box.V + ' ' + $script:Gm.BoldYellow + 'Confirm outbound web request [y]es, [n]o, [a]ll: ' + $script:Gm.Fg
    $choice = Read-TuiConfirmation -PromptText $promptStr -ActionType 'web'
    if ($choice -eq 'a') {
        $script:AutoApproveWeb = $true
        Write-Host ('  ' + $script:Gm.Grey0 + $script:Box.V + ' ' + $script:Gm.Aqua + $script:Box.Check + ' [auto-approving web requests for this session]' + $script:Gm.Reset)
        return @{ approved = $true; response = $null }
    }
    if ($choice -eq 'y') {
        return @{ approved = $true; response = $null }
    }
    Write-Host ('  ' + $script:Gm.Grey0 + $script:Box.BL + $script:Box.H + ' ' + $script:Gm.Red + $script:Box.Cross + ' cancelled' + $script:Gm.Reset)
    return @{
        approved = $false
        response = (@{
            status = 'cancelled'
            message = 'User declined web request. Do not retry without a new user request.'
        } | ConvertTo-Json -Compress)
    }
}

function Format-WebRequestError {
    param($ErrorRecord)
    $code = 0
    try {
        if ($ErrorRecord -and $ErrorRecord.Exception -and $ErrorRecord.Exception.Response -and $ErrorRecord.Exception.Response.StatusCode) {
            $code = [int]$ErrorRecord.Exception.Response.StatusCode
        }
    }
    catch {}
    $rawMsg = if ($ErrorRecord -and $ErrorRecord.Exception -and $ErrorRecord.Exception.Message) {
        [string]$ErrorRecord.Exception.Message
    }
    else {
        [string]$ErrorRecord
    }
    $cleanMsg = (($rawMsg -replace '[\r\n]+', ' ').Trim())
    $fqId = ''
    try {
        if ($ErrorRecord -and $ErrorRecord.FullyQualifiedErrorId) { $fqId = [string]$ErrorRecord.FullyQualifiedErrorId }
    }
    catch {}
    if (($fqId -like 'InsecureRedirection*') -or ($cleanMsg -match '(?i)insecure redirection')) {
        return 'Blocked insecure redirect downgrade from https to http.'
    }
    if ($cleanMsg.Length -gt 240) {
        $cleanMsg = $cleanMsg.Substring(0, 240) + '...'
    }
    if ($code -gt 0 -and ($cleanMsg -notmatch "\b$code\b")) {
        return "Web request failed (HTTP $code): $cleanMsg"
    }
    if ($cleanMsg -match '^Web request ') {
        return $cleanMsg
    }
    if ($cleanMsg) {
        return "Web request failed: $cleanMsg"
    }
    return 'Web request failed.'
}

function ConvertFrom-HtmlToText {
    param([string]$Html)
    if (-not $Html) { return '' }
    $s = $Html
    $s = $s -replace '(?is)<!--.*?-->', ''
    $s = $s -replace '(?is)<(script|style|noscript|svg|head)\b[^>]*>.*?</\1>', ''
    $s = $s -replace '(?is)<br\s*/?>', "`n"
    $s = $s -replace '(?is)</(p|div|section|article|header|footer|tr|table|ul|ol|blockquote|pre|h[1-6])>', "`n"
    $s = $s -replace '(?is)<li\b[^>]*>', "`n- "
    $s = $s -replace '(?is)<h([1-6])\b[^>]*>', "`n# "
    $s = $s -replace '(?is)<[^>]+>', ' '
    $s = $s.Replace('&nbsp;', ' ').Replace('&lt;', '<').Replace('&gt;', '>').Replace('&quot;', '"').Replace('&#39;', "'").Replace('&apos;', "'").Replace('&mdash;', '--').Replace('&ndash;', '-').Replace('&amp;', '&')
    $lines = @()
    foreach ($ln in @($s -split '\r?\n')) {
        $cleanLn = ($ln -replace '[ \t]+', ' ').Trim()
        $lines += $cleanLn
    }
    $joined = ($lines -join "`n") -replace '\n{3,}', "`n`n"
    return $joined.Trim()
}
