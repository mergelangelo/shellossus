# Private queue lifecycle and internal HTTP worker modes.

function New-AgentPrivateWorkerDir {
    $baseTmp = if ($env:TEMP) { $env:TEMP } elseif ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TMP) { $env:TMP } else { '/tmp' }
    if ($env:OS -ne 'Windows_NT' -and (Test-PathHasReparsePoint -Path $baseTmp)) {
        $physicalCand = '/private' + $baseTmp
        if ((Test-Path -LiteralPath $physicalCand) -and (-not (Test-PathHasReparsePoint -Path $physicalCand))) {
            $baseTmp = $physicalCand
        }
    }
    if (-not (Test-Path -LiteralPath $baseTmp)) {
        try { New-Item -ItemType Directory -Path $baseTmp -Force -ErrorAction Stop | Out-Null }
        catch { return '' }
    }
    for ($attempt = 0; $attempt -lt 20; $attempt++) {
        $r1 = Get-Random -Minimum 100000 -Maximum 999999
        $r2 = Get-Random -Minimum 100000 -Maximum 999999
        $cand = Join-Path $baseTmp ("shellossus-httpw-$PID-$r1-$r2")
        if (-not (Test-Path -LiteralPath $cand)) {
            $dir = $null
            try {
                $dir = New-Item -ItemType Directory -Path $cand -ErrorAction Stop
                if ($env:OS -ne 'Windows_NT') {
                    Set-ItemProperty -LiteralPath $dir.FullName -Name UnixFileMode -Value 448 -ErrorAction Stop
                    $dirCheck = Get-Item -LiteralPath $dir.FullName -Force -ErrorAction Stop
                    if ($null -eq $dirCheck.UnixFileMode -or (([int]$dirCheck.UnixFileMode -band 63) -ne 0)) {
                        throw 'Private worker directory mode check failed.'
                    }
                }
                if (-not (Test-AgentConfigPrivacy -Path (Join-Path $dir.FullName 'probe') -ParentOnly)) {
                    throw 'Private worker directory privacy check failed.'
                }
                return [string]$dir.FullName
            }
            catch {
                if ($dir -and $dir.FullName) {
                    Remove-Item -LiteralPath $dir.FullName -Recurse -Force -ErrorAction SilentlyContinue
                }
                return ''
            }
        }
    }
    return ''
}

function Stop-AgentPersistentHttpWorker {
    $w = $script:PersistentHttpWorker
    $script:PersistentHttpWorker = $null
    if ($null -eq $w) { return }
    try {
        if ($w.queue_dir -and (Test-Path -LiteralPath $w.queue_dir -PathType Container)) {
            $stopTmp = Join-Path $w.queue_dir 'stop.tmp'
            $stopFlag = Join-Path $w.queue_dir 'stop.flag'
            try {
                Set-AgentUtf8Content -LiteralPath $stopTmp -Value 'stop'
                Move-Item -LiteralPath $stopTmp -Destination $stopFlag -Force -ErrorAction SilentlyContinue
            }
            catch {}
        }
        if ($w.proc) {
            for ($wi = 0; $wi -lt 8; $wi++) {
                if ($w.proc.HasExited) { break }
                Start-Sleep -Milliseconds 50
            }
            if (-not $w.proc.HasExited) {
                Stop-Process -InputObject $w.proc -Force -ErrorAction SilentlyContinue
                if ($w.proc_id -gt 0) {
                    Stop-Process -Id $w.proc_id -Force -ErrorAction SilentlyContinue
                }
                Wait-Process -InputObject $w.proc -Timeout 2 -ErrorAction SilentlyContinue
            }
        }
    }
    catch {}
    finally {
        if ($w.queue_dir -and (Test-Path -LiteralPath $w.queue_dir)) {
            Remove-Item -LiteralPath $w.queue_dir -Recurse -Force -ErrorAction SilentlyContinue
        }
        if ($w.stdout_file) { Remove-Item -LiteralPath $w.stdout_file -Force -ErrorAction SilentlyContinue }
        if ($w.stderr_file) { Remove-Item -LiteralPath $w.stderr_file -Force -ErrorAction SilentlyContinue }
    }
}

function Get-AgentPersistentHttpWorker {
    param(
        [string]$ShellExe,
        [string]$WorkerScript,
        [string]$ApiKey,
        [string]$AuthHeaderName,
        [AllowEmptyString()][string]$ExtraHeadersJson = ''
    )
    $effAuth = if ($AuthHeaderName) { $AuthHeaderName } else { 'Authorization' }
    $fingerprint = "$WorkerScript|$effAuth|$ApiKey|$ExtraHeadersJson"
    $existing = $script:PersistentHttpWorker
    if ($null -ne $existing) {
        $alive = $false
        try { $alive = ($null -ne $existing.proc) -and (-not $existing.proc.HasExited) } catch { $alive = $false }
        if ($alive -and ($existing.auth_fingerprint -ceq $fingerprint) -and $existing.queue_dir -and (Test-Path -LiteralPath $existing.queue_dir -PathType Container) -and (-not (Test-PathHasReparsePoint -Path $existing.queue_dir))) {
            return $existing
        }
        Stop-AgentPersistentHttpWorker
    }
    $queueDir = New-AgentPrivateWorkerDir
    if (-not $queueDir) { return $null }
    $stdoutTemp = New-AgentTempFile
    $stderrTemp = New-AgentTempFile
    try {
        $argList = Get-AgentWorkerArguments -ScriptPath $WorkerScript -WorkerMode 'http'
        $parentTicks = Get-AgentProcessStartTicks -ProcessId $PID
        $proc = Invoke-WithProcessEnvironment -Values @{
            SHELLOSSUS_HTTP_QUEUE_DIR = $queueDir
            SHELLOSSUS_HTTP_PARENT_PID = [string]$PID
            SHELLOSSUS_HTTP_PARENT_TICKS = [string]$parentTicks
            SHELLOSSUS_HTTP_IDLE_SEC = '900'
            SHELLOSSUS_API_KEY = $ApiKey
            OPENAI_API_KEY = $null
            SHELLOSSUS_HTTP_AUTH_HEADER = $effAuth
            SHELLOSSUS_HTTP_EXTRA_HEADERS = $(if ($ExtraHeadersJson) { $ExtraHeadersJson } else { $null })
        } -Action {
            Start-Process -FilePath $ShellExe -ArgumentList $argList -RedirectStandardOutput $stdoutTemp.FullName -RedirectStandardError $stderrTemp.FullName -NoNewWindow -PassThru -ErrorAction Stop
        }
        $procId = 0
        try { $procId = [int]$proc.Id } catch { $procId = 0 }
        $worker = @{
            proc = $proc
            proc_id = $procId
            queue_dir = $queueDir
            stdout_file = $stdoutTemp.FullName
            stderr_file = $stderrTemp.FullName
            auth_fingerprint = $fingerprint
            worker_script = $WorkerScript
            seq = 0
        }
        $script:PersistentHttpWorker = $worker
        return $worker
    }
    catch {
        Remove-Item -LiteralPath $queueDir -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $stdoutTemp.FullName, $stderrTemp.FullName -Force -ErrorAction SilentlyContinue
        return $null
    }
}

function Invoke-InternalHttpSingleRequest {
    param(
        [string]$Uri,
        [string]$InFile,
        [string]$OutFile,
        [string]$ErrFile,
        [string]$MetaFile,
        [int]$TimeoutSec = 180,
        [bool]$AcceptSse = $false,
        [string]$ApiKey = '',
        [string]$AuthHeaderName = 'Authorization',
        [hashtable]$ExtraHeaders = @{}
    )
    try {
        if (-not $Uri) { throw 'HTTP worker URI is required.' }
        if (-not $InFile) { throw 'HTTP worker input file is required.' }
        if (-not $OutFile) { throw 'HTTP worker output file is required.' }
        $workerHeaders = New-AgentApiHeaders -ApiKey $ApiKey -AuthHeaderName $AuthHeaderName -ExtraHeaders $ExtraHeaders -AcceptSse:$AcceptSse
        $null = Microsoft.PowerShell.Utility\Invoke-WebRequest -Uri $Uri -Method 'Post' -Headers $workerHeaders -ContentType 'application/json; charset=utf-8' -InFile $InFile -OutFile $OutFile -MaximumRedirection 0 -TimeoutSec $TimeoutSec -UseBasicParsing -ErrorAction Stop
        return $true
    }
    catch {
        $errRec = $_
        $msg = [string]$errRec.Exception.Message
        $details = $null
        if ($errRec.ErrorDetails -and $errRec.ErrorDetails.Message) {
            $details = ([string]$errRec.ErrorDetails.Message).Trim()
        }
        if ($details) {
            # Four bytes per code unit is a safe UTF-8 upper bound.
            if ($details.Length -le 4096) {
                try {
                    $parsed = $details | ConvertFrom-Json -ErrorAction Stop
                    if ($parsed.error -and $parsed.error.message) { $details = [string]$parsed.error.message }
                }
                catch {}
            }
            if ($details.Length -gt 300) { $details = $details.Substring(0, 300) + '...' }
            $msg = $msg + ' (' + $details + ')'
        }
        if ($MetaFile) {
            try {
                $retryAfterSec = Get-AgentRetryAfterSeconds -ErrorRecord $errRec
                if ($null -ne $retryAfterSec) {
                    Set-AgentUtf8Content -LiteralPath $MetaFile -Value (@{ retry_after_sec = [int]$retryAfterSec } | ConvertTo-Json -Compress)
                }
            }
            catch {}
        }
        if ($ErrFile) {
            $msg = Protect-AgentHeaderSecrets -Text $msg -ApiKey $ApiKey -ExtraHeaders $ExtraHeaders
            Set-AgentUtf8Content -LiteralPath $ErrFile -Value $msg
        }
        return $false
    }
}

function Invoke-InternalHttpWorkerLoop {
    param(
        [string]$QueueDir,
        [string]$ApiKey,
        [string]$AuthHeaderName,
        [hashtable]$ExtraHeaders
    )
    if (-not $QueueDir -or (-not (Test-Path -LiteralPath $QueueDir -PathType Container)) -or (Test-PathHasReparsePoint -Path $QueueDir)) {
        throw 'Invalid HTTP worker queue directory.'
    }
    $parentPid = 0
    if ($env:SHELLOSSUS_HTTP_PARENT_PID -and $env:SHELLOSSUS_HTTP_PARENT_PID -match '^\d+$') {
        $parentPid = [int]$env:SHELLOSSUS_HTTP_PARENT_PID
    }
    $parentTicks = [long]0
    if ($env:SHELLOSSUS_HTTP_PARENT_TICKS -and $env:SHELLOSSUS_HTTP_PARENT_TICKS -match '^\d+$') {
        $parentTicks = [long]$env:SHELLOSSUS_HTTP_PARENT_TICKS
    }
    $idleSec = 900
    if ($env:SHELLOSSUS_HTTP_IDLE_SEC -and $env:SHELLOSSUS_HTTP_IDLE_SEC -match '^\d+$') {
        $idleSec = [int]$env:SHELLOSSUS_HTTP_IDLE_SEC
        if ($idleSec -lt 1) { $idleSec = 1 }
    }
    $nextSeq = 1
    $lastActivity = Get-Date
    $lastParentCheck = Get-Date
    $stopFlagPath = Join-Path $QueueDir 'stop.flag'
    while ($true) {
        $jobPath = Join-Path $QueueDir ("job-$nextSeq.json")
        if (Test-Path -LiteralPath $jobPath -PathType Leaf) {
            $jobItem = Get-Item -LiteralPath $jobPath -Force -ErrorAction SilentlyContinue
            if ($null -eq $jobItem -or $jobItem.PSIsContainer -or (($jobItem.Attributes -band 1024) -ne 0)) {
                throw 'Unsafe HTTP worker job file.'
            }
            $jobRaw = Get-Content -LiteralPath $jobPath -Raw -Encoding UTF8 -ErrorAction Stop
            Remove-Item -LiteralPath $jobPath -Force -ErrorAction SilentlyContinue
            $job = $jobRaw | ConvertFrom-Json -ErrorAction Stop
            $jobTimeout = if ($null -ne $job.timeout_sec) { [int]$job.timeout_sec } else { 180 }
            $jobStream = [bool]($job.stream -eq $true)
            $jobOk = Invoke-InternalHttpSingleRequest `
                -Uri ([string]$job.uri) `
                -InFile ([string]$job.in_file) `
                -OutFile ([string]$job.out_file) `
                -ErrFile ([string]$job.err_file) `
                -MetaFile ([string]$job.meta_file) `
                -TimeoutSec $jobTimeout `
                -AcceptSse $jobStream `
                -ApiKey $ApiKey `
                -AuthHeaderName $AuthHeaderName `
                -ExtraHeaders $ExtraHeaders
            $doneTmp = Join-Path $QueueDir ("done-$nextSeq.tmp")
            $donePath = Join-Path $QueueDir ("done-$nextSeq.json")
            Set-AgentUtf8Content -LiteralPath $doneTmp -Value (@{ seq = $nextSeq; ok = [bool]$jobOk } | ConvertTo-Json -Compress)
            Move-Item -LiteralPath $doneTmp -Destination $donePath -Force -ErrorAction Stop
            $nextSeq++
            $lastActivity = Get-Date
            continue
        }
        if (Test-Path -LiteralPath $stopFlagPath) { break }
        $now = Get-Date
        if ($parentPid -gt 0 -and ($now - $lastParentCheck).TotalSeconds -ge 1) {
            $pLive = Get-Process -Id $parentPid -ErrorAction SilentlyContinue
            if ($null -eq $pLive) { break }
            if ($parentTicks -gt 0) {
                $liveTicks = Get-AgentProcessStartTicks -ProcessId $parentPid
                if ($liveTicks -gt 0 -and $liveTicks -ne $parentTicks) { break }
            }
            $lastParentCheck = $now
        }
        if (($now - $lastActivity).TotalSeconds -ge $idleSec) { break }
        Start-Sleep -Milliseconds 15
    }
}

function Invoke-InternalHttpWorker {
    $script:InternalWorkerFailed = $false
    $workerAuthHdr = 'Authorization'
    $workerExtraHdrs = @{}
    try {
        if ($env:SHELLOSSUS_HTTP_AUTH_HEADER) {
            $workerAuthHdr = ConvertTo-AgentAuthHeaderName -HeaderSpec $env:SHELLOSSUS_HTTP_AUTH_HEADER
        }
        if ($env:SHELLOSSUS_HTTP_EXTRA_HEADERS) {
            $workerExtraHdrs = ConvertFrom-AgentExtraHeaders -HeadersSpec $env:SHELLOSSUS_HTTP_EXTRA_HEADERS -AuthHeaderName $workerAuthHdr
        }
        if ($env:SHELLOSSUS_HTTP_QUEUE_DIR) {
            Invoke-InternalHttpWorkerLoop -QueueDir $env:SHELLOSSUS_HTTP_QUEUE_DIR -ApiKey ([string]$env:SHELLOSSUS_API_KEY) -AuthHeaderName $workerAuthHdr -ExtraHeaders $workerExtraHdrs
            return
        }
        $timeoutVal = if ($env:SHELLOSSUS_HTTP_TIMEOUT) { [int]$env:SHELLOSSUS_HTTP_TIMEOUT } else { 180 }
        $ok = Invoke-InternalHttpSingleRequest `
            -Uri ([string]$env:SHELLOSSUS_HTTP_URI) `
            -InFile ([string]$env:SHELLOSSUS_HTTP_IN) `
            -OutFile ([string]$env:SHELLOSSUS_HTTP_OUT) `
            -ErrFile ([string]$env:SHELLOSSUS_HTTP_ERR) `
            -MetaFile ([string]$env:SHELLOSSUS_HTTP_META) `
            -TimeoutSec $timeoutVal `
            -AcceptSse ($env:SHELLOSSUS_HTTP_STREAM -eq '1') `
            -ApiKey ([string]$env:SHELLOSSUS_API_KEY) `
            -AuthHeaderName $workerAuthHdr `
            -ExtraHeaders $workerExtraHdrs
        if (-not $ok) { $script:InternalWorkerFailed = $true }
    }
    catch {
        $msg = Protect-AgentHeaderSecrets -Text ([string]$_.Exception.Message) -ApiKey ([string]$env:SHELLOSSUS_API_KEY) -ExtraHeaders $workerExtraHdrs
        if ($env:SHELLOSSUS_HTTP_ERR) {
            Set-AgentUtf8Content -LiteralPath $env:SHELLOSSUS_HTTP_ERR -Value $msg
        }
        $script:InternalWorkerFailed = $true
    }
}
