$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\TestHelpers.ps1"

$envData = New-TestEnvironment
$testRoot = $envData.TestRoot
$workspacePath = $envData.Workspace

try {
    Set-Content -LiteralPath (Join-Path $workspacePath 'hello.txt') -Value 'hello' -Encoding UTF8
    # Regression (Task 8): a failed HTTP worker restores previous SHELLOSSUS_HTTP_* values
    # and removes names that were absent. Impossible local URI, no live network call.
    $httpEnvNames = @(
        'SHELLOSSUS_HTTP_URI',
        'SHELLOSSUS_API_KEY',
        'OPENAI_API_KEY',
        'SHELLOSSUS_HTTP_IN',
        'SHELLOSSUS_HTTP_OUT',
        'SHELLOSSUS_HTTP_ERR',
        'SHELLOSSUS_HTTP_TIMEOUT'
    )
    $httpEnvPrior = @{}
    foreach ($httpEnvName in $httpEnvNames) {
        $httpEnvItem = Get-Item -Path ('Env:' + $httpEnvName) -ErrorAction SilentlyContinue
        if ($null -ne $httpEnvItem) {
            $httpEnvPrior[$httpEnvName] = [string]$httpEnvItem.Value
        }
    }
    $httpOutFile = Join-Path $testRoot 'http-worker-out.json'
    $prevHideSpinner = $script:HideSpinner
    $script:HideSpinner = $true
    try {
        foreach ($httpEnvName in $httpEnvNames) {
            Remove-Item -Path ('Env:' + $httpEnvName) -ErrorAction SilentlyContinue
        }
        $env:SHELLOSSUS_HTTP_URI = 'before'
        $env:SHELLOSSUS_API_KEY = 'before-key'
        $env:OPENAI_API_KEY = 'before-openai'
        $env:SHELLOSSUS_HTTP_TIMEOUT = '12'
        $httpEnvThrew = $false
        $httpEnvError = ''
        try {
            Invoke-AgentHttpRequest -Uri 'http://127.0.0.1:1/' -ApiKey 'fake-key' -Body '{}' -OutFile $httpOutFile -TimeoutSec 1 -StatusLabel 'http-env' -ForceBackgroundWorker
        }
        catch {
            $httpEnvThrew = $true
            $httpEnvError = [string]$_.Exception.Message
        }
        Assert-True ($httpEnvThrew) "Expected failed Invoke-AgentHttpRequest to throw. Detail: $httpEnvError"
        Assert-True ($env:SHELLOSSUS_HTTP_URI -eq 'before') "Expected SHELLOSSUS_HTTP_URI to survive a failed request, got '$($env:SHELLOSSUS_HTTP_URI)'."
        Assert-True ($env:SHELLOSSUS_API_KEY -eq 'before-key') "Expected SHELLOSSUS_API_KEY to survive a failed request, got '$($env:SHELLOSSUS_API_KEY)'."
        Assert-True ($env:OPENAI_API_KEY -eq 'before-openai') 'The HTTP worker did not restore the alternate key variable.'
        Assert-True ($env:SHELLOSSUS_HTTP_TIMEOUT -eq '12') "Expected SHELLOSSUS_HTTP_TIMEOUT to survive a failed request, got '$($env:SHELLOSSUS_HTTP_TIMEOUT)'."
        $httpInItem = Get-Item -Path 'Env:SHELLOSSUS_HTTP_IN' -ErrorAction SilentlyContinue
        $httpOutItem = Get-Item -Path 'Env:SHELLOSSUS_HTTP_OUT' -ErrorAction SilentlyContinue
        $httpErrItem = Get-Item -Path 'Env:SHELLOSSUS_HTTP_ERR' -ErrorAction SilentlyContinue
        Assert-True ($null -eq $httpInItem) "SHELLOSSUS_HTTP_IN was absent and should stay absent after a failed request, got '$($env:SHELLOSSUS_HTTP_IN)'."
        Assert-True ($null -eq $httpOutItem) "SHELLOSSUS_HTTP_OUT was absent and should stay absent after a failed request, got '$($env:SHELLOSSUS_HTTP_OUT)'."
        Assert-True ($null -eq $httpErrItem) "SHELLOSSUS_HTTP_ERR was absent and should stay absent after a failed request, got '$($env:SHELLOSSUS_HTTP_ERR)'."
    }
    finally {
        $script:HideSpinner = $prevHideSpinner
        foreach ($httpEnvName in $httpEnvNames) {
            if ($httpEnvPrior.ContainsKey($httpEnvName)) {
                Set-Item -Path ('Env:' + $httpEnvName) -Value $httpEnvPrior[$httpEnvName]
            }
            else {
                Remove-Item -Path ('Env:' + $httpEnvName) -ErrorAction SilentlyContinue
            }
        }
        if (Test-Path -LiteralPath $httpOutFile) {
            Remove-Item -LiteralPath $httpOutFile -Force -ErrorAction SilentlyContinue
        }
    }

    # Task 3: Renamed copy of shellossus.ps1 in a directory with spaces resolves itself via $script:BundledScriptPath
    # and executes -InternalWorker http (200 + 401 with ApiKey redaction), web (SSRF block), and subagent end-to-end.
    & {
        $spacedFolder = Join-Path $testRoot 'dir with spaces'
        New-Item -ItemType Directory -Path $spacedFolder -Force | Out-Null
        $renamedScript = Join-Path $spacedFolder 'renamed-agent.ps1'
        Copy-Item -LiteralPath "$PSScriptRoot\..\..\shellossus.ps1" -Destination $renamedScript -Force

        $badWorkerThrew = $false
        $badWorkerMsg = ''
        try {
            & $renamedScript -InternalWorker 'unsupported'
        }
        catch {
            $badWorkerThrew = $true
            $badWorkerMsg = [string]$_.Exception.Message
        }
        Assert-True ($badWorkerThrew -and $badWorkerMsg -like '*Unsupported internal worker mode*') "Expected unsupported -InternalWorker mode to fail, got threw=$badWorkerThrew msg='$badWorkerMsg'."

        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $listener.Start()
        $port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
        $serverRs = [powershell]::Create().AddScript({
            param($l)
            $seen = @()
            for ($reqIdx = 0; $reqIdx -lt 4; $reqIdx++) {
                $client = $l.AcceptTcpClient()
                try {
                    $stream = $client.GetStream()
                    $buf = [byte[]]::new(4096)
                    $ms = [System.IO.MemoryStream]::new()
                    $hdrEnd = -1
                    while ($hdrEnd -lt 0) {
                        $n = $stream.Read($buf, 0, $buf.Length)
                        if ($n -le 0) { break }
                        $ms.Write($buf, 0, $n)
                        $txt = [System.Text.Encoding]::ASCII.GetString($ms.ToArray())
                        $idx = $txt.IndexOf("`r`n`r`n")
                        if ($idx -ge 0) { $hdrEnd = $idx + 4 }
                    }
                    $allBytes = $ms.ToArray()
                    $hdrText = [System.Text.Encoding]::ASCII.GetString($allBytes, 0, $hdrEnd)
                    if ($hdrText -match '(?im)^Expect:\s*100-continue') {
                        $cont = [System.Text.Encoding]::ASCII.GetBytes("HTTP/1.1 100 Continue`r`n`r`n")
                        $stream.Write($cont, 0, $cont.Length)
                        $stream.Flush()
                    }
                    $contentLen = 0
                    if ($hdrText -match '(?im)^Content-Length:\s*(\d+)') { $contentLen = [int]$Matches[1] }
                    $haveBody = $allBytes.Length - $hdrEnd
                    while ($haveBody -lt $contentLen) {
                        $n = $stream.Read($buf, 0, $buf.Length)
                        if ($n -le 0) { break }
                        $ms.Write($buf, 0, $n)
                        $haveBody += $n
                    }
                    $finalBytes = $ms.ToArray()
                    $reqBody = if ($contentLen -gt 0) { [System.Text.Encoding]::UTF8.GetString($finalBytes, $hdrEnd, $contentLen) } else { '' }
                    $seen += @{ headers = $hdrText; body = $reqBody }
                    $extraHdr = ''
                    if ($reqIdx -eq 0) {
                        $statusLine = 'HTTP/1.1 200 OK'
                        $respJson = @{ ok = $true; worker = 'file-http' } | ConvertTo-Json -Compress
                    }
                    elseif ($reqIdx -eq 1) {
                        # Both PowerShell editions include status text in HTTP errors.
                        $statusLine = 'HTTP/1.1 401 Unauthorized secret-key-xyz'
                        $respJson = @{ error = @{ message = 'Denied token secret-key-xyz' } } | ConvertTo-Json -Compress
                    }
                    elseif ($reqIdx -eq 2) {
                        # Non-JSON HTML 429 with Retry-After tests inner catch preservation and worker meta propagation.
                        $statusLine = 'HTTP/1.1 429 Too Many Requests'
                        $extraHdr = "Retry-After: 9`r`n"
                        $respJson = '<html>Rate limited for secret-key-xyz</html>'
                    }
                    else {
                        $statusLine = 'HTTP/1.1 200 OK'
                        $respJson = @{
                            choices = @(@{ finish_reason = 'stop'; message = @{ role = 'assistant'; content = 'renamed subagent ok' } })
                            usage = @{ prompt_tokens = 12; completion_tokens = 4 }
                        } | ConvertTo-Json -Depth 8 -Compress
                    }
                    $respBytes = [System.Text.Encoding]::UTF8.GetBytes($respJson)
                    $respHdr = [System.Text.Encoding]::ASCII.GetBytes("$statusLine`r`n$($extraHdr)Content-Type: application/json`r`nContent-Length: $($respBytes.Length)`r`nConnection: close`r`n`r`n")
                    $stream.Write($respHdr, 0, $respHdr.Length)
                    $stream.Write($respBytes, 0, $respBytes.Length)
                    $stream.Flush()
                }
                finally {
                    $client.Close()
                }
            }
            return $seen
        }).AddArgument($listener)
        $serverHandle = $serverRs.BeginInvoke()

        $childShell = Get-AgentPowerShellExecutable
        $driverScript = Join-Path $spacedFolder 'driver.ps1'
        $driverOutFile = Join-Path $spacedFolder 'http-ok.json'
        $driverWebOut = Join-Path $spacedFolder 'web-blocked.tmp'
        $driverCode = @'
param([string]$AgentPath, [int]$Port, [string]$WorkspacePath, [string]$HttpOut, [string]$WebOut)
$ErrorActionPreference = 'Stop'
. $AgentPath -LibraryOnly
$script:HideSpinner = $true
$resolved = Resolve-StandaloneScriptPath -Required
if ($resolved -cne (Get-Item -LiteralPath $AgentPath -Force).FullName) {
    throw "Unexpected resolved path: $resolved"
}
$env:OPENAI_API_KEY = 'keep-openai-parent'
Invoke-AgentHttpRequest -Uri "http://127.0.0.1:$Port/v1/chat/completions" -ApiKey 'secret-key-xyz' -Body '{"ping":1}' -OutFile $HttpOut -TimeoutSec 10 -ForceBackgroundWorker
$pid1 = if ($script:PersistentHttpWorker) { [int]$script:PersistentHttpWorker.proc_id } else { 0 }
if ($env:OPENAI_API_KEY -cne 'keep-openai-parent') {
    throw 'OPENAI_API_KEY was not restored after background HTTP worker.'
}
$err401 = ''
try {
    Invoke-AgentHttpRequest -Uri "http://127.0.0.1:$Port/v1/chat/completions" -ApiKey 'secret-key-xyz' -Body '{"ping":2}' -OutFile $HttpOut -TimeoutSec 10 -ForceBackgroundWorker
}
catch {
    $err401 = [string]$_.Exception.Message
}
$pid2 = if ($script:PersistentHttpWorker) { [int]$script:PersistentHttpWorker.proc_id } else { 0 }
$err429 = ''
$retryAfter429 = $null
try {
    Invoke-AgentHttpRequest -Uri "http://127.0.0.1:$Port/v1/chat/completions" -ApiKey 'secret-key-xyz' -Body '{"ping":3}' -OutFile $HttpOut -TimeoutSec 10 -ForceBackgroundWorker
}
catch {
    $err429 = [string]$_.Exception.Message
    $retryAfter429 = $script:LastHttpRetryAfterSec
}
$pid3 = if ($script:PersistentHttpWorker) { [int]$script:PersistentHttpWorker.proc_id } else { 0 }
$errScheme = ''
try {
    Invoke-AgentHttpRequest -Uri 'badkeyscheme://example.invalid/v1' -ApiKey 'badkeyscheme' -Body '{}' -OutFile $HttpOut -TimeoutSec 5 -ForceBackgroundWorker
}
catch {
    $errScheme = [string]$_.Exception.Message
}
$pid4 = if ($script:PersistentHttpWorker) { [int]$script:PersistentHttpWorker.proc_id } else { 0 }
$qDirBeforeStop = if ($script:PersistentHttpWorker) { [string]$script:PersistentHttpWorker.queue_dir } else { '' }
Stop-AgentPersistentHttpWorker
$qDirRemoved = [bool]($qDirBeforeStop -and (-not (Test-Path -LiteralPath $qDirBeforeStop)))
$webErr = ''
try {
    Invoke-AgentWebDownload -Uri "http://127.0.0.1:$Port/private" -OutFile $WebOut
}
catch {
    $webErr = [string]$_.Exception.Message
}
$script:ActiveEndpoint = "http://127.0.0.1:$Port/v1/chat/completions"
$script:ActiveModelId = 'loopback-model'
$script:AgentConfigPath = Join-Path $WorkspacePath '.nonexistent-env'
$subRes = @(Invoke-ParallelSubagentProcesses -Root $WorkspacePath -Tasks @(@{ role = 'recon'; prompt = 'check renamed worker' }) -MaxSteps 3 -TimeoutSec 20 -ApiKey 'secret-key-xyz')
@{
    # Strip provider metadata so Windows PowerShell 5.1 serializes a JSON string.
    http_body = [string](Get-Content -LiteralPath $HttpOut -Raw -Encoding UTF8)
    err_401 = $err401
    err_429 = $err429
    retry_after_429 = $retryAfter429
    err_scheme = $errScheme
    pid1 = $pid1
    pid2 = $pid2
    pid3 = $pid3
    pid4 = $pid4
    queue_dir_removed = $qDirRemoved
    web_err = $webErr
    sub_status = [string]$subRes[0].status
    sub_output = [string]$subRes[0].output
} | ConvertTo-Json -Depth 6 -Compress
'@
        Set-Content -LiteralPath $driverScript -Value $driverCode -Encoding Ascii
        try {
            $driverRaw = & $childShell -NoProfile -NonInteractive -File $driverScript -AgentPath $renamedScript -Port $port -WorkspacePath $workspacePath -HttpOut $driverOutFile -WebOut $driverWebOut
            Assert-True ($LASTEXITCODE -eq 0) "Renamed worker driver failed (exit=$LASTEXITCODE): $($driverRaw -join "`n")"
            $driverJsonLine = @($driverRaw | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_.StartsWith('{') })[-1]
            Assert-True ([bool]$driverJsonLine) "Renamed worker driver did not return JSON output: $($driverRaw -join "`n")"
            $driverRes = $driverJsonLine | ConvertFrom-Json
            Assert-True ($driverRes.http_body -is [string]) 'Background HTTP worker response must be serialized as a JSON string without provider metadata.'
            $parsedOk = $driverRes.http_body | ConvertFrom-Json
            Assert-True ($parsedOk.ok -eq $true -and $parsedOk.worker -ceq 'file-http') "Background HTTP worker via -File did not return expected 200 payload: $($driverRes.http_body)"
            Assert-True ($driverRes.err_401 -like '*401*' -and $driverRes.err_401.Contains('[redacted]') -and $driverRes.err_401 -notlike '*secret-key-xyz*') "Background HTTP 401 error failed to redact ApiKey: $($driverRes.err_401)"
            Assert-True ($driverRes.err_429 -like '*429*' -and $driverRes.err_429 -notlike '*secret-key-xyz*' -and [int]$driverRes.retry_after_429 -eq 9) "Background HTTP 429 worker did not propagate Retry-After=9 or leaked ApiKey: err='$($driverRes.err_429)' ra='$($driverRes.retry_after_429)'"
            Assert-True ([bool]$driverRes.err_scheme -and (-not $driverRes.err_scheme.Contains('badkeyscheme'))) "Unsupported URI did not fail or leaked ApiKey: $($driverRes.err_scheme)"
            Assert-True ([int]$driverRes.pid1 -gt 0 -and [int]$driverRes.pid1 -eq [int]$driverRes.pid2 -and [int]$driverRes.pid2 -eq [int]$driverRes.pid3) "Persistent HTTP worker was not reused across same-credential requests: pid1=$($driverRes.pid1) pid2=$($driverRes.pid2) pid3=$($driverRes.pid3)"
            Assert-True ([int]$driverRes.pid4 -gt 0 -and [int]$driverRes.pid4 -ne [int]$driverRes.pid3) "Persistent HTTP worker did not recycle on credential change: pid3=$($driverRes.pid3) pid4=$($driverRes.pid4)"
            Assert-True ([bool]$driverRes.queue_dir_removed) 'Stop-AgentPersistentHttpWorker did not clean up worker queue directory.'
            Assert-True ($driverRes.web_err -like '*Blocked request*') "Renamed script -InternalWorker web did not block loopback SSRF: $($driverRes.web_err)"
            Assert-True ($driverRes.sub_status -ceq 'completed' -and $driverRes.sub_output -ceq 'renamed subagent ok') "Renamed script -InternalWorker subagent failed: status=$($driverRes.sub_status) output=$($driverRes.sub_output)"

            $seenReqs = @($serverRs.EndInvoke($serverHandle))
            Assert-True ($seenReqs.Count -eq 4) "Expected 4 loopback HTTP requests (200, 401, 429, subagent), got $($seenReqs.Count)."
            Assert-True ($seenReqs[0].headers -match '(?im)^Authorization:\s*Bearer secret-key-xyz\r?$' -and $seenReqs[0].body -ceq '{"ping":1}') 'First background HTTP request did not send expected Bearer header or body.'
        }
        finally {
            $listener.Stop()
            $serverRs.Dispose()
            Remove-Item -LiteralPath $spacedFolder -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    & {
        function Invoke-WebRequest { throw 'HTTP 400 included credential fixture-header-key' }
        $message = ''
        try {
            Invoke-AgentHttpRequest -Uri 'https://example.invalid/v1/chat/completions' -ApiKey 'fixture-header-key' -Body '{}' -OutFile $httpOutFile
        }
        catch { $message = $_.Exception.Message }
        Assert-True ($message -like '*HTTP 400*' -and $message.Contains('[redacted]') -and $message -notlike '*fixture-header-key*') 'A direct HTTP error exposed the API key.'
    }
}
finally {
    Stop-AgentPersistentHttpWorker
    Remove-TestEnvironment -Env $envData
}
