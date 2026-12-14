# Isolated web worker and bounded downloads.

function Invoke-InternalWebWorker {
    $script:InternalWorkerFailed = $false
    $currentUrl = ''
    $maxRedirects = 0
    $totalTimeoutSec = 30
    $started = Get-Date
    try {
        if (-not $env:SHELLOSSUS_WEB_DOWNLOAD_URI) {
            throw 'Web download URI is required.'
        }
        if (-not $env:SHELLOSSUS_WEB_DOWNLOAD_FILE) {
            throw 'Web download output file is required.'
        }
        $currentUrl = [string]$env:SHELLOSSUS_WEB_DOWNLOAD_URI
        if ($env:SHELLOSSUS_WEB_MAX_REDIRECTS -and $env:SHELLOSSUS_WEB_MAX_REDIRECTS -match '^[0-9]{1,2}$') {
            $maxRedirects = [int]$env:SHELLOSSUS_WEB_MAX_REDIRECTS
            if ($maxRedirects -lt 0) { $maxRedirects = 0 }
            if ($maxRedirects -gt 3) { $maxRedirects = 3 }
        }
        $null = Test-SafeWebUrl -Url $currentUrl
    }
    catch {
        Write-Output $_.Exception.Message
        $script:InternalWorkerFailed = $true
        return
    }
    $webHeaders = @{ 'User-Agent' = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) Shellossus/1.0' }
    $isDesktopPs = ($PSVersionTable.PSEdition -eq 'Desktop')
    for ($hop = 0; $hop -le $maxRedirects; $hop++) {
        try {
            $null = Test-SafeWebUrl -Url $currentUrl
            Assert-SafeWebResolution -Target ([uri]$currentUrl)
        }
        catch {
            Remove-Item -LiteralPath $env:SHELLOSSUS_WEB_DOWNLOAD_FILE -Force -ErrorAction SilentlyContinue
            Write-Output $_.Exception.Message
            $script:InternalWorkerFailed = $true
            return
        }
        $remainingSec = $totalTimeoutSec - [int](((Get-Date) - $started).TotalSeconds)
        if ($remainingSec -lt 1) {
            Remove-Item -LiteralPath $env:SHELLOSSUS_WEB_DOWNLOAD_FILE -Force -ErrorAction SilentlyContinue
            Write-Output 'Web request timed out.'
            $script:InternalWorkerFailed = $true
            return
        }
        $resp = $null
        $redir = $null
        if ($isDesktopPs) {
            # Windows PowerShell 5.1 does not attach Response to MaximumRedirectExceeded and
            # does not treat 308 as a redirect. Probe with HEAD without -OutFile to inspect 3xx
            # status and Location cleanly while avoiding the PS 5.1 -OutFile + -PassThru bug.
            $headResp = $null
            $headErr = @()
            try {
                $headResp = Microsoft.PowerShell.Utility\Invoke-WebRequest -Uri $currentUrl -Method Head -Headers $webHeaders -MaximumRedirection 0 -TimeoutSec $remainingSec -UseBasicParsing -ErrorAction SilentlyContinue -ErrorVariable headErr
            }
            catch {}
            $redir = Get-WebRedirectInfo -Response $headResp
            if ($null -eq $redir -and $headErr -and $headErr.Count -gt 0) {
                $redir = Get-WebRedirectInfo -ErrorRecord $headErr[0]
            }
        }
        if ($null -eq $redir) {
            $remainingSec = $totalTimeoutSec - [int](((Get-Date) - $started).TotalSeconds)
            if ($remainingSec -lt 1) {
                Remove-Item -LiteralPath $env:SHELLOSSUS_WEB_DOWNLOAD_FILE -Force -ErrorAction SilentlyContinue
                Write-Output 'Web request timed out.'
                $script:InternalWorkerFailed = $true
                return
            }
            try {
                # Avoid -PassThru with -OutFile: older PowerShell versions can leave -OutFile empty.
                $resp = Microsoft.PowerShell.Utility\Invoke-WebRequest -Uri $currentUrl -Method Get -Headers $webHeaders -MaximumRedirection 0 -TimeoutSec $remainingSec -UseBasicParsing -OutFile $env:SHELLOSSUS_WEB_DOWNLOAD_FILE -ErrorAction Stop
                $redir = Get-WebRedirectInfo -Response $resp
            }
            catch {
                $errRec = $_
                $redir = Get-WebRedirectInfo -ErrorRecord $errRec
                if ($null -eq $redir -and $isDesktopPs -and (($errRec.FullyQualifiedErrorId -like 'MaximumRedirectExceeded*') -or ([string]$errRec.Exception.Message -like '*maximum redirection count*'))) {
                    Remove-Item -LiteralPath $env:SHELLOSSUS_WEB_DOWNLOAD_FILE -Force -ErrorAction SilentlyContinue
                    if ($maxRedirects -eq 0) {
                        Write-Output 'Web request failed: redirects are disabled.'
                        $script:InternalWorkerFailed = $true
                        return
                    }
                    # Server rejected HEAD (e.g., 405) and redirected GET: inspect 3xx without -OutFile.
                    $getRedirResp = $null
                    $getRedirErr = @()
                    $fallbackRem = $totalTimeoutSec - [int](((Get-Date) - $started).TotalSeconds)
                    if ($fallbackRem -ge 1) {
                        try {
                            $getRedirResp = Microsoft.PowerShell.Utility\Invoke-WebRequest -Uri $currentUrl -Method Get -Headers $webHeaders -MaximumRedirection 0 -TimeoutSec $fallbackRem -UseBasicParsing -ErrorAction SilentlyContinue -ErrorVariable getRedirErr
                        }
                        catch {}
                        $redir = Get-WebRedirectInfo -Response $getRedirResp
                        if ($null -eq $redir -and $getRedirErr -and $getRedirErr.Count -gt 0) {
                            $redir = Get-WebRedirectInfo -ErrorRecord $getRedirErr[0]
                        }
                    }
                }
                if ($null -eq $redir) {
                    Remove-Item -LiteralPath $env:SHELLOSSUS_WEB_DOWNLOAD_FILE -Force -ErrorAction SilentlyContinue
                    Write-Output (Format-WebRequestError -ErrorRecord $errRec)
                    $script:InternalWorkerFailed = $true
                    return
                }
            }
        }
        if ($null -eq $redir) {
            if ($env:SHELLOSSUS_WEB_META) {
                try {
                    Set-AgentUtf8Content -LiteralPath $env:SHELLOSSUS_WEB_META -Value (@{ final_url = $currentUrl } | ConvertTo-Json -Compress)
                }
                catch {}
            }
            return
        }
        Remove-Item -LiteralPath $env:SHELLOSSUS_WEB_DOWNLOAD_FILE -Force -ErrorAction SilentlyContinue
        if ($hop -ge $maxRedirects) {
            if ($maxRedirects -eq 0) {
                Write-Output "Web request failed (HTTP $($redir.status_code)): redirects are disabled."
            }
            else {
                Write-Output "Web request failed: exceeded maximum redirect limit ($maxRedirects)."
            }
            $script:InternalWorkerFailed = $true
            return
        }
        try {
            $currentUrl = Resolve-SafeWebRedirectUrl -BaseUrl $currentUrl -Location $redir.location -StatusCode $redir.status_code
        }
        catch {
            Write-Output $_.Exception.Message
            $script:InternalWorkerFailed = $true
            return
        }
    }
}

function Invoke-AgentWebDownload {
    param([string]$Uri, [string]$OutFile, [int]$MaxBytes = 2097152, [int]$MaxRedirects = 0)
    $script:LastWebFinalUrl = $Uri
    if ($MaxRedirects -lt 0) { $MaxRedirects = 0 }
    if ($MaxRedirects -gt 3) { $MaxRedirects = 3 }
    if ($script:WebDownloadUseHostCommand -eq $true) {
        $webCommand = Get-Command -Name 'Invoke-WebRequest' -ErrorAction SilentlyContinue
        $hasMaxRedir = [bool]($webCommand -and $webCommand.Parameters -and $webCommand.Parameters.MaximumRedirection)
        $webState = @{ final_url = $Uri }
        $started = Get-Date
        $totalTimeoutSec = 30
        Invoke-WithProcessEnvironment -Values @{
            SHELLOSSUS_API_KEY = $null
            OPENAI_API_KEY = $null
            SHELLOSSUS_EXTRA_HEADERS = $null
        } -Action {
            $currentUrl = $Uri
            for ($hop = 0; $hop -le $MaxRedirects; $hop++) {
                $null = Test-SafeWebUrl -Url $currentUrl
                $remainingSec = $totalTimeoutSec - [int](((Get-Date) - $started).TotalSeconds)
                if ($remainingSec -lt 1) {
                    Remove-Item -LiteralPath $OutFile -Force -ErrorAction SilentlyContinue
                    throw 'Web request timed out.'
                }
                $request = @{
                    Uri = $currentUrl
                    Method = 'Get'
                    Headers = @{ 'User-Agent' = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) Shellossus/1.0' }
                    TimeoutSec = $remainingSec
                    UseBasicParsing = $true
                    OutFile = $OutFile
                    ErrorAction = 'Stop'
                }
                if ($hasMaxRedir) { $request['MaximumRedirection'] = 0 }
                $resp = $null
                $redir = $null
                try {
                    $resp = Invoke-WebRequest @request
                    $redir = Get-WebRedirectInfo -Response $resp
                }
                catch {
                    $errRec = $_
                    $redir = Get-WebRedirectInfo -ErrorRecord $errRec
                    if ($null -eq $redir) {
                        Remove-Item -LiteralPath $OutFile -Force -ErrorAction SilentlyContinue
                        throw (Format-WebRequestError -ErrorRecord $errRec)
                    }
                }
                if ($null -eq $redir) {
                    $webState.final_url = $currentUrl
                    break
                }
                Remove-Item -LiteralPath $OutFile -Force -ErrorAction SilentlyContinue
                if ($hop -ge $MaxRedirects) {
                    if ($MaxRedirects -eq 0) {
                        throw "Web request failed (HTTP $($redir.status_code)): redirects are disabled."
                    }
                    throw "Web request failed: exceeded maximum redirect limit ($MaxRedirects)."
                }
                $currentUrl = Resolve-SafeWebRedirectUrl -BaseUrl $currentUrl -Location $redir.location -StatusCode $redir.status_code
            }
        }
        $script:LastWebFinalUrl = $webState.final_url
    }
    else {
        $shellExe = Get-AgentPowerShellExecutable
        $workerScript = Resolve-StandaloneScriptPath -Required
        $stdout = New-AgentTempFile
        $stderr = New-AgentTempFile
        $meta = New-AgentTempFile
        $proc = $null
        $procId = 0
        try {
            $workerArguments = Get-AgentWorkerArguments -ScriptPath $workerScript -WorkerMode 'web'
            $proc = Invoke-WithProcessEnvironment -Values @{
                SHELLOSSUS_API_KEY = $null
                OPENAI_API_KEY = $null
                SHELLOSSUS_EXTRA_HEADERS = $null
                SHELLOSSUS_WEB_DOWNLOAD_URI = $Uri
                SHELLOSSUS_WEB_DOWNLOAD_FILE = $OutFile
                SHELLOSSUS_WEB_MAX_REDIRECTS = [string]$MaxRedirects
                SHELLOSSUS_WEB_META = $meta.FullName
            } -Action {
                Start-Process -FilePath $shellExe -ArgumentList $workerArguments -RedirectStandardOutput $stdout.FullName -RedirectStandardError $stderr.FullName -NoNewWindow -PassThru -ErrorAction Stop
            }
            $procId = 0
            try { $procId = [int]$proc.Id } catch { $procId = 0 }
            $started = Get-Date
            while ($procId -gt 0 -and (Get-Process -Id $procId -ErrorAction SilentlyContinue)) {
                $file = Get-Item -LiteralPath $OutFile -Force -ErrorAction SilentlyContinue
                if ($file -and $file.Length -gt $MaxBytes) {
                    Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue
                    throw "Web response exceeds $MaxBytes bytes."
                }
                if (((Get-Date) - $started).TotalSeconds -gt 35) {
                    Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue
                    throw 'Web request timed out.'
                }
                Start-Sleep -Milliseconds 100
            }
            $errOut = ''
            if (Test-Path -LiteralPath $stdout.FullName) {
                $errOut = Get-Content -LiteralPath $stdout.FullName -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
            }
            if ((-not $errOut -or -not $errOut.Trim()) -and (Test-Path -LiteralPath $stderr.FullName)) {
                $errOut = Get-Content -LiteralPath $stderr.FullName -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
            }
            $errDetail = if ($errOut -and $errOut.Trim()) { ($errOut -replace '[\r\n]+', ' ').Trim() } else { '' }
            if ($errDetail.Length -gt 240) { $errDetail = $errDetail.Substring(0, 240) + '...' }
            if ($errDetail) { throw $errDetail }
            if (($null -ne $proc.ExitCode -and $proc.ExitCode -ne 0) -or -not (Test-Path -LiteralPath $OutFile)) {
                throw 'Web request failed.'
            }
            $metaItem = Get-Item -LiteralPath $meta.FullName -Force -ErrorAction SilentlyContinue
            if ($metaItem -and $metaItem.Length -gt 0 -and $metaItem.Length -le 4096) {
                try {
                    $metaRaw = Get-Content -LiteralPath $meta.FullName -Raw -Encoding UTF8 -ErrorAction Stop
                    $metaObj = $metaRaw | ConvertFrom-Json -ErrorAction Stop
                    if ((Test-IsJsonObject -Value $metaObj) -and $metaObj.final_url -is [string] -and $metaObj.final_url.Trim()) {
                        $script:LastWebFinalUrl = $metaObj.final_url.Trim()
                    }
                }
                catch {}
            }
        }
        finally {
            if ($procId -gt 0 -and (Get-Process -Id $procId -ErrorAction SilentlyContinue)) {
                Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue
            }
            Remove-Item -LiteralPath $stdout.FullName, $stderr.FullName, $meta.FullName -Force -ErrorAction SilentlyContinue
        }
    }
    $resultFile = Get-Item -LiteralPath $OutFile -Force -ErrorAction Stop
    if ($resultFile.Length -gt $MaxBytes) { throw "Web response exceeds $MaxBytes bytes." }
}
