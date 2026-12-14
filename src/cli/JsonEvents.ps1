# API message projection, ASCII escaping and JSONL events.

function ConvertTo-AgentApiMessages {
    param([array]$Messages)
    foreach ($message in $Messages) {
        $apiMessage = @{ role = $message.role; content = $message.content }
        if ($message.role -eq 'assistant') {
            if ($message.reasoning_content) { $apiMessage.reasoning_content = $message.reasoning_content }
            # Tool calls are provider data. Replay the arguments, IDs, and extensions intact.
            if ($message.tool_calls) { $apiMessage.tool_calls = @($message.tool_calls) }
        }
        elseif ($message.role -eq 'tool') {
            $apiMessage.tool_call_id = $message.tool_call_id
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
