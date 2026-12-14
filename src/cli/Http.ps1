# Persistent and one-shot request dispatch and timeout handling.

function Invoke-AgentHttpRequest {
    param(
        [string]$Uri,
        [string]$ApiKey,
        [string]$Body,
        [string]$OutFile,
        [int]$TimeoutSec = $script:RequestTimeoutSec,
        [string]$StatusLabel = 'Waiting for model',
        [switch]$ForceBackgroundWorker,
        [switch]$LiveStream
    )
    $script:LastHttpRetryAfterSec = $null
    $script:LastHttpStreamedContent = $false
    $script:LastHttpStreamedReasoning = $false
    if ($LiveStream -and $OutFile -and (Test-Path -LiteralPath $OutFile -PathType Leaf)) {
        Set-AgentUtf8Content -LiteralPath $OutFile -Value ''
    }
    $asciiBody = ConvertTo-AsciiJson -Json $Body
    $iwrCmd = Get-Command -Name 'Invoke-WebRequest' -ErrorAction SilentlyContinue
    if ((-not $ForceBackgroundWorker) -and (($iwrCmd -and $iwrCmd.CommandType -eq 'Function') -or $script:DisableAsyncHttp)) {
        $reqHeaders = New-AgentApiHeaders -ApiKey $ApiKey -AuthHeaderName $script:AuthHeaderName -ExtraHeaders $script:ExtraHttpHeaders -AcceptSse:([bool]$script:StreamRequests)
        $request = @{
            Uri = $Uri
            Method = 'Post'
            Headers = $reqHeaders
            ContentType = 'application/json; charset=utf-8'
            Body = $asciiBody
            TimeoutSec = $TimeoutSec
            ErrorAction = 'Stop'
        }
        if ($iwrCmd -and $iwrCmd.CommandType -ne 'Function') {
            $request['MaximumRedirection'] = 0
        }
        try { Invoke-WebRequest @request -UseBasicParsing -OutFile $OutFile }
        catch {
            $script:LastHttpRetryAfterSec = Get-AgentRetryAfterSeconds -ErrorRecord $_
            $message = Format-AgentError -ErrorRecord $_
            $message = Protect-AgentHeaderSecrets -Text $message -ApiKey $ApiKey -ExtraHeaders $script:ExtraHttpHeaders
            throw (Format-TuiText $message)
        }
        Assert-AgentApiResponseSize -Path $OutFile
        return
    }
    $shellExe = Get-AgentPowerShellExecutable
    $workerScript = Resolve-StandaloneScriptPath -Required
    $reqTemp = New-AgentTempFile
    $errTemp = New-AgentTempFile
    $metaTemp = New-AgentTempFile
    $stdoutTemp = $null
    $stderrTemp = $null
    try {
        Set-Content -LiteralPath $reqTemp.FullName -Value $asciiBody -Encoding Ascii -NoNewline -ErrorAction Stop
        $authHdrVal = if ($script:AuthHeaderName) { [string]$script:AuthHeaderName } else { 'Authorization' }
        $extraHdrJson = if ($script:ExtraHttpHeaders -and $script:ExtraHttpHeaders.Count -gt 0) {
            ConvertTo-AsciiJson -Json ($script:ExtraHttpHeaders | ConvertTo-Json -Compress)
        }
        else { $null }
        $spCmd = Get-Command -Name 'Start-Process' -ErrorAction SilentlyContinue
        $canUsePersistent = (-not $script:DisablePersistentHttpWorker) -and (-not ($spCmd -and $spCmd.CommandType -eq 'Function'))
        $persistentWorker = $null
        if ($canUsePersistent) {
            $persistentWorker = Get-AgentPersistentHttpWorker -ShellExe $shellExe -WorkerScript $workerScript -ApiKey $ApiKey -AuthHeaderName $authHdrVal -ExtraHeadersJson $(if ($extraHdrJson) { $extraHdrJson } else { '' })
        }
        if ($null -ne $persistentWorker) {
            $persistentWorker.seq = [int]$persistentWorker.seq + 1
            $seq = [int]$persistentWorker.seq
            $jobTmp = Join-Path $persistentWorker.queue_dir ("job-$seq.tmp")
            $jobPath = Join-Path $persistentWorker.queue_dir ("job-$seq.json")
            $donePath = Join-Path $persistentWorker.queue_dir ("done-$seq.json")
            $jobObj = @{
                seq = $seq
                uri = $Uri
                in_file = $reqTemp.FullName
                out_file = $OutFile
                err_file = $errTemp.FullName
                meta_file = $metaTemp.FullName
                timeout_sec = [int]$TimeoutSec
                stream = [bool]$script:StreamRequests
            }
            $jobOk = $false
            try {
                Set-AgentUtf8Content -LiteralPath $jobTmp -Value (ConvertTo-AsciiJson -Json ($jobObj | ConvertTo-Json -Compress))
                Move-Item -LiteralPath $jobTmp -Destination $jobPath -Force -ErrorAction Stop
                Wait-AgentProcessWithSpinner -Process $persistentWorker.proc -StatusLabel $StatusLabel -TimeoutSec $TimeoutSec -ResponsePath $OutFile -LiveStream:$LiveStream -DoneMarkerPath $donePath
                if (Test-Path -LiteralPath $donePath -PathType Leaf) {
                    $doneRaw = Get-Content -LiteralPath $donePath -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
                    Remove-Item -LiteralPath $donePath -Force -ErrorAction SilentlyContinue
                    try {
                        $doneObj = $doneRaw | ConvertFrom-Json -ErrorAction Stop
                        $jobOk = [bool]($doneObj.ok -eq $true)
                    }
                    catch { $jobOk = $false }
                }
                else {
                    $wStderr = ''
                    if ($persistentWorker.stderr_file -and (Test-Path -LiteralPath $persistentWorker.stderr_file)) {
                        $wStderr = Get-Content -LiteralPath $persistentWorker.stderr_file -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
                    }
                    $wExitCode = $persistentWorker.proc.ExitCode
                    Stop-AgentPersistentHttpWorker
                    if ($wStderr -and $wStderr.Trim()) {
                        $wStderr = Protect-AgentHeaderSecrets -Text $wStderr -ApiKey $ApiKey -ExtraHeaders $script:ExtraHttpHeaders
                        throw (Format-TuiText $wStderr.Trim())
                    }
                    throw "HTTP worker exited unexpectedly (code $wExitCode)."
                }
            }
            catch {
                Remove-Item -LiteralPath $jobTmp, $jobPath, $donePath -Force -ErrorAction SilentlyContinue
                if ($null -ne $script:PersistentHttpWorker) {
                    Stop-AgentPersistentHttpWorker
                }
                throw
            }
            $metaItem = Get-Item -LiteralPath $metaTemp.FullName -Force -ErrorAction SilentlyContinue
            if ($metaItem -and $metaItem.Length -gt 0 -and $metaItem.Length -le 1024) {
                try {
                    $metaRaw = Get-Content -LiteralPath $metaTemp.FullName -Raw -Encoding UTF8 -ErrorAction Stop
                    $metaObj = $metaRaw | ConvertFrom-Json -ErrorAction Stop
                    if ((Test-IsJsonObject -Value $metaObj) -and $null -ne $metaObj.retry_after_sec) {
                        $script:LastHttpRetryAfterSec = ConvertFrom-AgentRetryAfterValue -Value $metaObj.retry_after_sec
                    }
                }
                catch {}
            }
            Assert-AgentApiResponseSize -Path $OutFile
            $errItem = Get-Item -LiteralPath $errTemp.FullName -Force -ErrorAction SilentlyContinue
            if ($errItem -and $errItem.Length -gt 0) {
                $errText = Get-Content -LiteralPath $errTemp.FullName -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
                if ($errText) {
                    $errText = Protect-AgentHeaderSecrets -Text $errText -ApiKey $ApiKey -ExtraHeaders $script:ExtraHttpHeaders
                    throw (Format-TuiText $errText.Trim())
                }
            }
            if (-not $jobOk) {
                throw 'HTTP worker request failed.'
            }
            return
        }
        $stdoutTemp = New-AgentTempFile
        $stderrTemp = New-AgentTempFile
        $argList = Get-AgentWorkerArguments -ScriptPath $workerScript -WorkerMode 'http'
        $proc = Invoke-WithProcessEnvironment -Values @{
            SHELLOSSUS_HTTP_URI = $Uri
            SHELLOSSUS_API_KEY = $ApiKey
            OPENAI_API_KEY = $null
            SHELLOSSUS_HTTP_IN = $reqTemp.FullName
            SHELLOSSUS_HTTP_OUT = $OutFile
            SHELLOSSUS_HTTP_ERR = $errTemp.FullName
            SHELLOSSUS_HTTP_META = $metaTemp.FullName
            SHELLOSSUS_HTTP_TIMEOUT = [string]$TimeoutSec
            SHELLOSSUS_HTTP_STREAM = $(if ($script:StreamRequests) { '1' } else { '0' })
            SHELLOSSUS_HTTP_AUTH_HEADER = $authHdrVal
            SHELLOSSUS_HTTP_EXTRA_HEADERS = $extraHdrJson
        } -Action {
            Start-Process -FilePath $shellExe -ArgumentList $argList -RedirectStandardOutput $stdoutTemp.FullName -RedirectStandardError $stderrTemp.FullName -NoNewWindow -PassThru -ErrorAction Stop
        }
        Wait-AgentProcessWithSpinner -Process $proc -StatusLabel $StatusLabel -TimeoutSec $TimeoutSec -ResponsePath $OutFile -LiveStream:$LiveStream
        $metaItem = Get-Item -LiteralPath $metaTemp.FullName -Force -ErrorAction SilentlyContinue
        if ($metaItem -and $metaItem.Length -gt 0 -and $metaItem.Length -le 1024) {
            try {
                $metaRaw = Get-Content -LiteralPath $metaTemp.FullName -Raw -Encoding UTF8 -ErrorAction Stop
                $metaObj = $metaRaw | ConvertFrom-Json -ErrorAction Stop
                if ((Test-IsJsonObject -Value $metaObj) -and $null -ne $metaObj.retry_after_sec) {
                    $script:LastHttpRetryAfterSec = ConvertFrom-AgentRetryAfterValue -Value $metaObj.retry_after_sec
                }
            }
            catch {}
        }
        Assert-AgentApiResponseSize -Path $OutFile
        $errItem = Get-Item -LiteralPath $errTemp.FullName -Force -ErrorAction SilentlyContinue
        if ($errItem -and $errItem.Length -gt 0) {
            $errText = Get-Content -LiteralPath $errTemp.FullName -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
            if ($errText) {
                $errText = Protect-AgentHeaderSecrets -Text $errText -ApiKey $ApiKey -ExtraHeaders $script:ExtraHttpHeaders
                throw (Format-TuiText $errText.Trim())
            }
        }
        if ($null -ne $proc.ExitCode -and [int]$proc.ExitCode -ne 0) {
            $stdErrText = Get-Content -LiteralPath $stderrTemp.FullName -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
            if ($stdErrText -and $stdErrText.Trim()) {
                $stdErrText = Protect-AgentHeaderSecrets -Text $stdErrText -ApiKey $ApiKey -ExtraHeaders $script:ExtraHttpHeaders
                throw (Format-TuiText $stdErrText.Trim())
            }
            throw "HTTP worker exited with code $($proc.ExitCode)."
        }
    }
    finally {
        Remove-Item -LiteralPath $reqTemp.FullName -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $errTemp.FullName -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $metaTemp.FullName -Force -ErrorAction SilentlyContinue
        if ($stdoutTemp) { Remove-Item -LiteralPath $stdoutTemp.FullName -Force -ErrorAction SilentlyContinue }
        if ($stderrTemp) { Remove-Item -LiteralPath $stderrTemp.FullName -Force -ErrorAction SilentlyContinue }
    }
}
