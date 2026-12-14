param(
    [string]$Filter = '*.Tests.ps1'
)

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path $PSScriptRoot -Parent
$asciiTargets = @(
    (Join-Path $repoRoot 'build.ps1'),
    (Join-Path $repoRoot 'shellossus.ps1')
)
foreach ($scanDir in @((Join-Path $repoRoot 'src'), $PSScriptRoot)) {
    if (Test-Path -LiteralPath $scanDir) {
        foreach ($f in @(Get-ChildItem -LiteralPath $scanDir -Filter '*.ps1' -Recurse -File)) {
            $asciiTargets += $f.FullName
        }
    }
}
foreach ($targetFile in $asciiTargets) {
    if (-not (Test-Path -LiteralPath $targetFile)) { continue }
    $rawContent = Get-Content -LiteralPath $targetFile -Raw -Encoding UTF8 -ErrorAction Stop
    if ($null -ne $rawContent -and ([string]$rawContent -match '[^\x00-\x7F]')) {
        throw "Non-ASCII character detected in $targetFile. All .ps1 files must be strictly 7-bit ASCII."
    }
}

# A source checkout has no artifact. Still reject a stale local bundle.
if (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'shellossus.ps1'))) {
    & "$PSScriptRoot\..\build.ps1"
}
& "$PSScriptRoot\..\build.ps1" -Check

# Run each file in a fresh host. A mock, language mode or process-wide
# environment variable from one test must never affect another suite.
$hostName = if ($PSVersionTable.PSEdition -eq 'Desktop') { 'powershell.exe' }
elseif ($env:OS -eq 'Windows_NT') { 'pwsh.exe' }
else { 'pwsh' }
$hostPath = Join-Path $PSHOME $hostName
$started = Get-Date
$passed = 0
$failures = @()
$files = @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.Tests.ps1' -Recurse -File | Sort-Object FullName)
foreach ($file in $files) {
    $relative = $file.FullName.Substring($PSScriptRoot.Length + 1).Replace('\', '/')
    $group = ($relative -split '/')[0] -replace '\.Tests\.ps1$', ''
    if ($relative -notlike $Filter -and $file.Name -notlike $Filter -and "$group.Tests.ps1" -notlike $Filter) { continue }
    $modes = @('default')
    if ($group -in 'Doctor','Reliability') { $modes += 'ConstrainedLanguage' }
    foreach ($mode in $modes) {
        $params = @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $file.FullName)
        $label = $relative
        if ($mode -eq 'ConstrainedLanguage') {
            $params += '-ConstrainedLanguage'
            $label += ' (ConstrainedLanguage)'
        }
        Write-Host "==> Running $label ..."
        $start = Get-Date
        & $hostPath @params
        $code = $LASTEXITCODE
        $elapsed = [int]((Get-Date) - $start).TotalMilliseconds
        if ($code -eq 0) {
            $passed++
            Write-Host "[PASS] $label ($elapsed ms)"
        }
        else {
            $failures += $label
            Write-Host "[FAIL] $label (exit $code, $elapsed ms)"
        }
    }
}
if ($passed + $failures.Count -eq 0) { throw "No test suites matched filter: $Filter" }
$elapsed = [int]((Get-Date) - $started).TotalMilliseconds
Write-Host "Suite runs: $passed passed, $($failures.Count) failed in $elapsed ms."
if ($failures.Count) { throw "Failed suites: $($failures -join ', ')" }
Write-Host 'All smoke checks passed.'
