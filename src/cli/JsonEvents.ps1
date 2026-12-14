# API message projection, ASCII escaping and JSONL events.

function Get-FindApiContent {
    param([string]$Content)
    if (-not $Content -or -not $Content.Contains('"files"')) { return $Content }
    try {
        $result = ConvertFrom-AgentJson -Json $Content
        if ($result.matches -isnot [array] -or $result.files -isnot [array] -or
            $result.matches.Count -ne $result.files.Count) { return $Content }
        $first = ConvertTo-Json -InputObject $result.matches -Depth 20 -Compress
        $second = ConvertTo-Json -InputObject $result.files -Depth 20 -Compress
        if (-not $first.Equals($second, [StringComparison]::Ordinal)) { return $Content }
        $copy = @{}
        foreach ($key in (Get-ObjectPropertyNames -InputObject $result)) {
            if ($key -cne 'files') { $copy[$key] = $result.$key }
        }
        return ($copy | ConvertTo-Json -Depth 20 -Compress)
    }
    catch { return $Content }
}

function ConvertTo-AgentApiMessages {
    param([array]$Messages)
    $findIds = @()
    foreach ($message in $Messages) {
        if ($message.role -ne 'tool') { $findIds = @() }
        $apiMessage = @{ role = $message.role; content = $message.content }
        if ($message.role -eq 'assistant') {
            if ($message.reasoning_content) { $apiMessage.reasoning_content = $message.reasoning_content }
            # Tool calls are provider data. Replay the arguments, IDs, and extensions intact.
            if ($message.tool_calls) {
                $apiMessage.tool_calls = @($message.tool_calls)
                foreach ($call in $message.tool_calls) {
                    if ((Resolve-ToolCanonicalName -Name $call.function.name) -eq 'find_files') {
                        $findIds += $call.id
                    }
                }
            }
        }
        elseif ($message.role -eq 'tool') {
            $apiMessage.tool_call_id = $message.tool_call_id
            if ($findIds -ccontains $message.tool_call_id -and $message.content -is [string]) {
                $apiMessage.content = Get-FindApiContent -Content $message.content
            }
        }
        $apiMessage
    }
}

function ConvertTo-AsciiJson {
    param([string]$Json)
    if (-not $Json -or ($Json -notmatch '[^\x00-\x7F]')) { return $Json }
    $parts = @($Json -split '([^\x00-\x7F]+)')
    for ($i = 1; $i -lt $parts.Count; $i += 2) {
        $escaped = foreach ($ch in [char[]]$parts[$i]) {
            '\u{0:x4}' -f [int][char]$ch
        }
        $parts[$i] = ($escaped -join '')
    }
    return ($parts -join '')
}

function Write-AgentJsonEvent {
    param([string]$EventType, [hashtable]$Payload = @{})
    if ($script:OutputMode -ne 'json') { return }
    $ev = @{
        type = $EventType
        timestamp = (Get-Date -Format 'yyyy-MM-ddTHH:mm:ssK')
    }
    foreach ($k in $Payload.Keys) { $ev[$k] = $Payload[$k] }
    Write-Host (ConvertTo-AsciiJson -Json ($ev | ConvertTo-Json -Depth 20 -Compress))
}
