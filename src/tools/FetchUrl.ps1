# Page retrieval and text conversion for fetch_url.

function Invoke-AgentFetchUrl {
    param($Arguments)
    $toolStart = Get-Date
    $url = if ($Arguments.url) { $Arguments.url.Trim() } else { '' }
    $null = Test-SafeWebUrl -Url $url
    $maxChars = 20000
    if ($null -ne $Arguments.max_chars) {
        $maxChars = [int]$Arguments.max_chars
        if ($maxChars -lt 500 -or $maxChars -gt 50000) { throw 'max_chars must be between 500 and 50000.' }
    }
    $conf = Request-AgentWebConfirmation -ToolName 'fetch_url' -Target $url
    if (-not $conf.approved) { return $conf.response }
    $rawMode = ($Arguments.raw -eq $true)
    $tempOut = New-AgentTempFile
    try {
        Invoke-AgentWebDownload -Uri $url -OutFile $tempOut.FullName -MaxRedirects 3
        $finalUrl = if ($script:LastWebFinalUrl) { [string]$script:LastWebFinalUrl } else { $url }
        $rawText = Get-Content -LiteralPath $tempOut.FullName -Raw -Encoding UTF8 -ErrorAction Stop
        if ($null -eq $rawText) { $rawText = '' }
        if ($rawText -match '\x00') {
            throw 'Binary content is not supported.'
        }
        $isHtml = ($rawText -match '(?is)<\s*(!doctype\s+html|html|body|div|p|article|main|section|table|h1)\b')
        $content = if ((-not $rawMode) -and $isHtml) {
            ConvertFrom-HtmlToText -Html $rawText
        }
        else {
            $rawText.Trim()
        }
        $truncated = $false
        $totalLen = $content.Length
        if ($content.Length -gt $maxChars) {
            $content = $content.Substring(0, $maxChars) + "`n...(truncated at $maxChars chars)"
            $truncated = $true
        }
        $elapsedMs = [int](((Get-Date) - $toolStart).TotalMilliseconds)
        $sumStr = "$($content.Length) chars" + $(if ($truncated) { " (of $totalLen)" } else { '' })
        Write-ToolCallCard -Name 'fetch_url' -Target $url -Status 'ok' -Summary $sumStr -ElapsedMs $elapsedMs
        $fetchPayload = @{
            url = $url
            content = $content
            length = $totalLen
            truncated = $truncated
        }
        if ($finalUrl -and ($finalUrl -cne $url)) {
            $fetchPayload['final_url'] = $finalUrl
        }
        return ($fetchPayload | ConvertTo-Json -Depth 5 -Compress)
    }
    finally {
        Remove-Item -LiteralPath $tempOut.FullName -Force -ErrorAction SilentlyContinue
    }
}
