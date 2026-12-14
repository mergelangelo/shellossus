# Incremental SSE reads, terminal rendering and spinner wait loop.

function New-AgentLiveStreamState {
    return @{
        byte_offset = [long]0
        processed_char_offset = 0
        total_bytes_read = [long]0
        pending_data = @()
        last_file_length = [long]-1
        active_section = 'none'
        at_line_start = $true
        streamed_reasoning = $false
        streamed_content = $false
        saw_any_output = $false
        content_line_buf = ''
        md_state = (New-AgentMarkdownStreamState)
        pending_reasoning_parts = @()
    }
}

function Read-AgentLiveStreamDeltaText {
    param(
        [string]$Path,
        [hashtable]$State,
        [switch]$Final
    )
    $fileLen = [long]-1
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        $fileLen = [long]$item.Length
    }
    catch {
        return @{ ok = $false; has_lines = $false; delta = '' }
    }
    if ($fileLen -le 0) {
        return @{ ok = $true; has_lines = $false; delta = '' }
    }
    if ($script:AgentMaxApiResponseBytes -gt 0 -and $fileLen -gt $script:AgentMaxApiResponseBytes) {
        return @{ ok = $false; has_lines = $false; delta = '' }
    }
    if ($fileLen -lt [long]$State.byte_offset) {
        $State.byte_offset = [long]0
        $State.processed_char_offset = 0
        $State.pending_data = @()
    }
    if ((-not $Final) -and ($fileLen -eq $State.last_file_length)) {
        return @{ ok = $true; has_lines = $false; delta = '' }
    }
    if ($ExecutionContext.SessionState.LanguageMode -eq 'FullLanguage') {
        $offset = [long]$State.byte_offset
        if ($fileLen -le $offset) {
            $State.last_file_length = $fileLen
            return @{ ok = $true; has_lines = $false; delta = '' }
        }
        $toRead = [int]($fileLen - $offset)
        $fs = $null
        $totalRead = 0
        $buf = [byte[]]::new($toRead)
        try {
            $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
            $fs = [System.IO.FileStream]::new($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
            if ($offset -gt 0) {
                $null = $fs.Seek($offset, [System.IO.SeekOrigin]::Begin)
            }
            while ($totalRead -lt $toRead) {
                $n = $fs.Read($buf, $totalRead, $toRead - $totalRead)
                if ($n -le 0) { break }
                $totalRead += $n
            }
        }
        catch {
            # Graceful fallback when the worker holds an exclusive write lock (e.g. Windows PowerShell 5.1).
            return @{ ok = $false; has_lines = $false; delta = '' }
        }
        finally {
            if ($null -ne $fs) { $fs.Dispose() }
        }
        $State.last_file_length = $fileLen
        $State.total_bytes_read = [long]$State.total_bytes_read + $totalRead
        if ($totalRead -le 0) {
            return @{ ok = $true; has_lines = $false; delta = '' }
        }
        $decodeStart = 0
        if ($offset -eq 0 -and $totalRead -ge 3 -and $buf[0] -eq 239 -and $buf[1] -eq 187 -and $buf[2] -eq 191) {
            $decodeStart = 3
        }
        if ($Final) {
            $decodeLen = $totalRead - $decodeStart
            $State.byte_offset = $offset + $totalRead
            if ($decodeLen -le 0) {
                return @{ ok = $true; has_lines = $false; delta = '' }
            }
            $text = [System.Text.Encoding]::UTF8.GetString($buf, $decodeStart, $decodeLen)
            return @{ ok = $true; has_lines = $true; delta = $text }
        }
        $lastLfIdx = -1
        for ($bi = $totalRead - 1; $bi -ge $decodeStart; $bi--) {
            if ($buf[$bi] -eq 10) {
                $lastLfIdx = $bi
                break
            }
        }
        if ($lastLfIdx -lt 0) {
            return @{ ok = $true; has_lines = $false; delta = '' }
        }
        $decodeLen = $lastLfIdx - $decodeStart
        $State.byte_offset = $offset + $lastLfIdx + 1
        $text = if ($decodeLen -gt 0) { [System.Text.Encoding]::UTF8.GetString($buf, $decodeStart, $decodeLen) } else { '' }
        return @{ ok = $true; has_lines = $true; delta = $text }
    }
    $raw = $null
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 -ErrorAction Stop
    }
    catch {
        return @{ ok = $false; has_lines = $false; delta = '' }
    }
    $State.last_file_length = $fileLen
    if (-not $raw) {
        return @{ ok = $true; has_lines = $false; delta = '' }
    }
    $rawStr = [string]$raw
    $charOff = [int]$State.processed_char_offset
    if ($charOff -gt $rawStr.Length) {
        $charOff = 0
        $State.pending_data = @()
    }
    if ($charOff -eq 0 -and $rawStr.Length -gt 0 -and [int][char]$rawStr[0] -eq 0xFEFF) {
        $charOff = 1
    }
    if ($charOff -ge $rawStr.Length) {
        $State.processed_char_offset = $rawStr.Length
        return @{ ok = $true; has_lines = $false; delta = '' }
    }
    $slice = $rawStr.Substring($charOff)
    if ($Final) {
        $State.processed_char_offset = $rawStr.Length
        return @{ ok = $true; has_lines = $true; delta = $slice }
    }
    $lastNl = $slice.LastIndexOf("`n")
    if ($lastNl -lt 0) {
        return @{ ok = $true; has_lines = $false; delta = '' }
    }
    $State.processed_char_offset = $charOff + $lastNl + 1
    $delta = $slice.Substring(0, $lastNl)
    return @{ ok = $true; has_lines = $true; delta = $delta }
}

function Step-AgentLiveStreamFile {
    param(
        [string]$Path,
        [hashtable]$State,
        [string]$ShowReasoning = $script:ShowReasoning,
        [switch]$Final,
        [scriptblock]$OnBeforeFirstOutput = $null
    )
    if (-not $Path -or -not $State -or $script:OutputMode -eq 'json') { return $false }
    $readRes = Read-AgentLiveStreamDeltaText -Path $Path -State $State -Final:$Final
    if (-not $readRes.ok) { return $false }
    if ((-not $readRes.has_lines) -and (-not ($Final -and $State.pending_data.Count -gt 0))) {
        return $false
    }
    $lines = @()
    if ($readRes.has_lines) {
        $normDelta = ([string]$readRes.delta).Replace("`r`n", "`n")
        $lines = @($normDelta -split "`n")
    }
    $emitted = $false
    $flushEvent = {
        param([string]$Payload)
        $trimmed = $Payload.Trim()
        if (-not $trimmed -or $trimmed -ceq '[DONE]') { return }
        if (-not $trimmed.StartsWith('{')) { return }
        $ev = $null
        try { $ev = ConvertFrom-AgentJson -Json $trimmed } catch { return }
        if (-not (Test-IsJsonObject -Value $ev)) { return }
        if ($null -eq $ev.choices -or $ev.choices -isnot [array] -or $ev.choices.Count -eq 0) { return }
        $ch = $ev.choices[0]
        if (-not (Test-IsJsonObject -Value $ch) -or (-not (Test-IsJsonObject -Value $ch.delta))) { return }
        $delta = $ch.delta
        $dProps = @(Get-ObjectPropertyNames -InputObject $delta)
        if (($dProps -contains 'reasoning_content') -and $delta.reasoning_content -is [string] -and $delta.reasoning_content.Length -gt 0) {
            if ($ShowReasoning -eq 'full') {
                if ((-not $State.saw_any_output) -and ($null -ne $OnBeforeFirstOutput)) {
                    & $OnBeforeFirstOutput
                }
                Write-AgentLiveStreamDelta -State $State -Kind 'reasoning' -Delta $delta.reasoning_content
                $emitted = $true
            }
            elseif ($ShowReasoning -eq 'compact') {
                if ($null -eq $State.pending_reasoning_parts) { $State.pending_reasoning_parts = @() }
                $State.pending_reasoning_parts += $delta.reasoning_content
            }
        }
        if (($dProps -contains 'content') -and $delta.content -is [string] -and $delta.content.Length -gt 0) {
            if ($ShowReasoning -eq 'compact' -and $State.pending_reasoning_parts -and $State.pending_reasoning_parts.Count -gt 0) {
                $compactReas = ($State.pending_reasoning_parts -join '')
                $State.pending_reasoning_parts = @()
                if ($compactReas.Trim()) {
                    if ((-not $State.saw_any_output) -and ($null -ne $OnBeforeFirstOutput)) {
                        & $OnBeforeFirstOutput
                    }
                    if ($State.active_section -eq 'content') {
                        Flush-AgentLiveContentSection -State $State
                    }
                    Write-AgentReasoning -Text $compactReas -ViewMode 'compact'
                    $State.streamed_reasoning = $true
                    $State.saw_any_output = $true
                    $emitted = $true
                }
            }
            if ((-not $State.saw_any_output) -and ($null -ne $OnBeforeFirstOutput)) {
                & $OnBeforeFirstOutput
            }
            Write-AgentLiveStreamDelta -State $State -Kind 'content' -Delta $delta.content
            $emitted = $true
        }
    }
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = [string]$lines[$i]
        if ($line.EndsWith("`r")) { $line = $line.Substring(0, $line.Length - 1) }
        if ($line.Length -eq 0) {
            if ($State.pending_data.Count -gt 0) {
                $payload = ($State.pending_data -join "`n")
                $State.pending_data = @()
                . $flushEvent -Payload $payload
            }
            continue
        }
        if ($line.StartsWith(':')) { continue }
        if ($line.StartsWith('data:')) {
            $dVal = $line.Substring(5)
            if ($dVal.StartsWith(' ')) { $dVal = $dVal.Substring(1) }
            $State.pending_data += $dVal
        }
    }
    if ($Final -and $State.pending_data.Count -gt 0) {
        $payload = ($State.pending_data -join "`n")
        $State.pending_data = @()
        . $flushEvent -Payload $payload
    }
    return $emitted
}

function Wait-AgentProcessWithSpinner {
    param(
        $Process,
        [string]$StatusLabel = 'Waiting for model',
        [int]$TimeoutSec = $script:RequestTimeoutSec,
        [int]$PollMs = 200,
        [string]$ResponsePath,
        [switch]$LiveStream,
        [string]$DoneMarkerPath = ''
    )
    $frames = @('|', '/', '-', '\')
    $startWait = Get-Date
    $spinState = @{
        show = (($script:OutputMode -ne 'json') -and (-not $script:HideSpinner))
        frame_idx = 0
        last_vis_len = 0
    }
    $liveStreamActive = ($LiveStream -and $script:StreamRequests -and ($script:OutputMode -ne 'json') -and [bool]$ResponsePath)
    $liveState = if ($liveStreamActive) { New-AgentLiveStreamState } else { $null }
    $jobCompleted = $false
    $pollIter = 0
    $clearSpinnerLine = {
        if ($spinState.show -and $spinState.frame_idx -gt 0) {
            $clearWidth = if ($spinState.last_vis_len -gt 0) { $spinState.last_vis_len } else { $StatusLabel.Length + 28 }
            $clearLine = "`r" + (' ' * $clearWidth) + "`r"
            Write-Host $clearLine -NoNewline
            $spinState.frame_idx = 0
        }
        $spinState.show = $false
    }
    try {
        while ((-not $Process.HasExited) -and (-not ($DoneMarkerPath -and (Test-Path -LiteralPath $DoneMarkerPath -PathType Leaf)))) {
            if ($ResponsePath) { Assert-AgentApiResponseSize -Path $ResponsePath }
            if ($liveStreamActive) {
                $null = Step-AgentLiveStreamFile -Path $ResponsePath -State $liveState -ShowReasoning $script:ShowReasoning -OnBeforeFirstOutput $clearSpinnerLine
            }
            $elapsed = ((Get-Date) - $startWait).TotalSeconds
            if ($spinState.show) {
                $spinChar = $frames[$spinState.frame_idx % $frames.Count]
                $spinState.frame_idx++
                $maxSpinW = (Get-TerminalWidth) - 1
                if ($maxSpinW -lt 20) { $maxSpinW = 20 }
                $rawSpinLine = $script:Gm.Grey1 + ("  [{0}] {1} ({2})..." -f $spinChar, (Format-TuiText $StatusLabel), (Format-AgentSeconds -Seconds $elapsed)) + $script:Gm.Reset
                $clampedSpinLine = Limit-AnsiLineToWidth -Text $rawSpinLine -MaxWidth $maxSpinW
                $spinState.last_vis_len = (Strip-AnsiCodes -Text $clampedSpinLine).Length
                $statusLine = "`r" + $clampedSpinLine
                Write-Host $statusLine -NoNewline
            }
            if ($elapsed -ge ($TimeoutSec + 5)) {
                if (-not $Process.HasExited) {
                    Stop-Process -InputObject $Process -Force -ErrorAction SilentlyContinue
                    Stop-Process -Id $Process.Id -Force -ErrorAction SilentlyContinue
                }
                throw "Request timed out after ${TimeoutSec}s."
            }
            $sleepMs = $PollMs
            if ($DoneMarkerPath -and $pollIter -lt 4 -and $sleepMs -gt 25) {
                $sleepMs = 25
            }
            $pollIter++
            Start-Sleep -Milliseconds $sleepMs
        }
        $completedOk = $false
        if ($DoneMarkerPath) {
            if (Test-Path -LiteralPath $DoneMarkerPath -PathType Leaf) {
                $jobCompleted = $true
                try {
                    $doneRaw = Get-Content -LiteralPath $DoneMarkerPath -Raw -Encoding UTF8 -ErrorAction Stop
                    $doneObj = $doneRaw | ConvertFrom-Json -ErrorAction Stop
                    if ((Test-IsJsonObject -Value $doneObj) -and $doneObj.ok -eq $true) {
                        $completedOk = $true
                    }
                }
                catch {
                    $completedOk = $false
                }
            }
        }
        else {
            $completedOk = ($null -eq $Process.ExitCode -or [int]$Process.ExitCode -eq 0)
        }
        if ($liveStreamActive -and $liveState.saw_any_output -and $completedOk) {
            $null = Step-AgentLiveStreamFile -Path $ResponsePath -State $liveState -ShowReasoning $script:ShowReasoning -Final -OnBeforeFirstOutput $clearSpinnerLine
        }
    }
    finally {
        if ($spinState.show -and $spinState.frame_idx -gt 0) {
            $clearWidth = if ($spinState.last_vis_len -gt 0) { $spinState.last_vis_len } else { $StatusLabel.Length + 28 }
            $clearLine = "`r" + (' ' * $clearWidth) + "`r"
            Write-Host $clearLine -NoNewline
        }
        if ($liveStreamActive -and $liveState) {
            Close-AgentLiveStream -State $liveState -ShowReasoning $script:ShowReasoning
            $script:LastHttpStreamedContent = [bool]$liveState.streamed_content
            $script:LastHttpStreamedReasoning = [bool]$liveState.streamed_reasoning
        }
        if ((-not ($DoneMarkerPath -and $jobCompleted)) -and (-not $Process.HasExited)) {
            Stop-Process -InputObject $Process -Force -ErrorAction SilentlyContinue
            Stop-Process -Id $Process.Id -Force -ErrorAction SilentlyContinue
            Wait-Process -InputObject $Process -Timeout 2 -ErrorAction SilentlyContinue
        }
    }
}
