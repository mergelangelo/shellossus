# Host discovery, worker arguments and scoped process environments.

function Get-AgentEnvironment {
    param([string]$Root = '')
    $effRoot = if ($Root) { $Root } elseif ($script:ActiveWorkspace) { $script:ActiveWorkspace } else { (Get-Location).Path }
    if ($effRoot -and (Test-Path -LiteralPath $effRoot)) {
        $item = Get-Item -LiteralPath $effRoot -Force -ErrorAction SilentlyContinue
        if ($item) { $effRoot = $item.FullName }
    }
    $osDesc = if ($PSVersionTable -and $PSVersionTable.OS) {
        [string]$PSVersionTable.OS
    }
    elseif ($env:OS) {
        [string]$env:OS
    }
    elseif ($PSVersionTable -and $PSVersionTable.Platform) {
        [string]$PSVersionTable.Platform
    }
    else {
        'Windows'
    }
    $psVer = if ($PSVersionTable -and $PSVersionTable.PSVersion) { [string]$PSVersionTable.PSVersion } else { '5.1' }
    $editionName = if ($PSVersionTable -and $PSVersionTable.PSEdition) { [string]$PSVersionTable.PSEdition } else { 'Desktop' }
    $langMode = if ($ExecutionContext -and $ExecutionContext.SessionState -and $ExecutionContext.SessionState.LanguageMode) {
        [string]$ExecutionContext.SessionState.LanguageMode
    }
    else {
        'FullLanguage'
    }
    $shellExe = if ($editionName -eq 'Core') { 'pwsh' } else { 'powershell' }
    return @{
        os = $osDesc
        ps_version = $psVer
        ps_edition = $editionName
        language_mode = $langMode
        shell_exe = $shellExe
        shell_version = $psVer
        workspace = [string]$effRoot
    }
}

function Get-AgentPowerShellExecutable {
    $name = if ($PSVersionTable.PSEdition -eq 'Desktop') { 'powershell.exe' }
    elseif ($IsWindows) { 'pwsh.exe' }
    else { 'pwsh' }
    $path = Join-Path $PSHOME $name
    if (-not (Test-Path -LiteralPath $path -PathType Leaf -ErrorAction Stop)) {
        throw "PowerShell executable was not found in the current installation: $path"
    }
    return $path
}

function Resolve-ValidatedWorkerScriptPath {
    param([string]$Path)
    if (-not $Path -or -not $Path.Trim()) {
        throw 'Worker script path is required.'
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Worker script was not found: $Path"
    }
    if (Test-PathHasReparsePoint -Path $Path) {
        throw 'Reparse points are not allowed for worker script paths.'
    }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($item.PSIsContainer) {
        throw "Worker script must be a file: $Path"
    }
    if (Test-PathHasReparsePoint -Path $item.FullName) {
        throw 'Reparse points are not allowed for worker script paths.'
    }
    return [string]$item.FullName
}

function Resolve-StandaloneScriptPath {
    param([switch]$Required)
    if ($script:StandaloneScriptPath) {
        if ((Test-Path -LiteralPath $script:StandaloneScriptPath -PathType Leaf) -and (-not (Test-PathHasReparsePoint -Path $script:StandaloneScriptPath))) {
            $expItem = Get-Item -LiteralPath $script:StandaloneScriptPath -Force -ErrorAction SilentlyContinue
            if ($expItem -and (-not $expItem.PSIsContainer) -and (-not (Test-PathHasReparsePoint -Path $expItem.FullName))) {
                return [string]$expItem.FullName
            }
        }
        if ($Required) {
            throw 'Standalone script path could not be resolved for background worker.'
        }
        return ''
    }
    $cands = @()
    if ($script:BundledScriptPath) {
        $cands += $script:BundledScriptPath
    }
    if ($PSScriptRoot) {
        $cands += (Join-Path $PSScriptRoot 'shellossus.ps1')
        $parentDir = Split-Path $PSScriptRoot -Parent
        if ($parentDir) {
            $cands += (Join-Path $parentDir 'shellossus.ps1')
            $grandParentDir = Split-Path $parentDir -Parent
            if ($grandParentDir) {
                $cands += (Join-Path $grandParentDir 'shellossus.ps1')
            }
        }
    }
    foreach ($c in $cands) {
        if ($c -and (Test-Path -LiteralPath $c -PathType Leaf) -and (-not (Test-PathHasReparsePoint -Path $c))) {
            $item = Get-Item -LiteralPath $c -Force -ErrorAction SilentlyContinue
            if ($item -and (-not $item.PSIsContainer) -and (-not (Test-PathHasReparsePoint -Path $item.FullName))) {
                return [string]$item.FullName
            }
        }
    }
    if ($Required) {
        throw 'Standalone script path could not be resolved for background worker.'
    }
    return ''
}

function Get-AgentWorkerArguments {
    param(
        [string]$ScriptPath,
        [string]$WorkerMode
    )
    if (-not $ScriptPath -or -not $ScriptPath.Trim()) {
        throw 'Worker script path is required.'
    }
    if ($WorkerMode -notin @('http', 'web', 'subagent')) {
        throw 'Unsupported internal worker mode.'
    }
    $escapedPath = ($ScriptPath -replace '(\\*)"', '$1$1\"') -replace '(\\*)$', '$1$1'
    if ($env:OS -eq 'Windows_NT') {
        return "-NoProfile -NonInteractive -OutputFormat Text -File `"$escapedPath`" -InternalWorker $WorkerMode"
    }
    # Start-Process joins ArgumentList into ProcessStartInfo.Arguments without quoting spaces.
    $posixFileArg = if ($ScriptPath -match '[\s"]') { "`"$escapedPath`"" } else { $ScriptPath }
    return @('-NoProfile', '-NonInteractive', '-OutputFormat', 'Text', '-File', $posixFileArg, '-InternalWorker', $WorkerMode)
}

function Get-AgentCommandArguments {
    param([string]$CommandText)
    # Windows is one argument string. Elsewhere the raw command is the fourth element.
    # Never adds -ExecutionPolicy.
    if ($env:OS -eq 'Windows_NT') {
        $escaped = ($CommandText -replace '(\\*)"', '$1$1\"') -replace '(\\*)$', '$1$1'
        return "-NoProfile -NonInteractive -Command `"$escaped`""
    }
    return @('-NoProfile', '-NonInteractive', '-Command', $CommandText)
}

function Invoke-WithProcessEnvironment {
    param([hashtable]$Values, [scriptblock]$Action)
    # A null value removes that name for the action. Any other value is set.
    # A name that was present is restored with Set-Item. A name that was absent is removed.
    $names = @($Values.Keys)
    $present = @{}
    $prior = @{}
    foreach ($name in $names) {
        $item = Get-Item -LiteralPath ('Env:' + $name) -ErrorAction SilentlyContinue
        if ($null -eq $item) {
            $present[$name] = $false
        }
        else {
            $present[$name] = $true
            $prior[$name] = [string]$item.Value
        }
    }
    try {
        foreach ($name in $names) {
            if ($null -eq $Values[$name]) {
                Remove-Item -LiteralPath ('Env:' + $name) -ErrorAction SilentlyContinue
            }
            else {
                Set-Item -LiteralPath ('Env:' + $name) -Value ([string]$Values[$name])
            }
        }
        & $Action
    }
    finally {
        foreach ($name in $names) {
            if ($present[$name]) {
                Set-Item -LiteralPath ('Env:' + $name) -Value $prior[$name]
            }
            else {
                Remove-Item -LiteralPath ('Env:' + $name) -ErrorAction SilentlyContinue
            }
        }
    }
}
