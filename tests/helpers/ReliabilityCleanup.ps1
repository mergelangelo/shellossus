Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
foreach ($p in $testProcesses) { if (-not $p.HasExited) { Stop-Process -InputObject $p -Force -ErrorAction SilentlyContinue } }
if ($processDir -and (Test-Path -LiteralPath $processDir)) {
    foreach ($pidFile in @(Get-ChildItem -LiteralPath $processDir -Filter '*.pid' -File)) {
        $parts = (Get-Content -LiteralPath $pidFile.FullName -Raw).Trim() -split '\|'
        $p = Get-Process -Id ([int]$parts[0]) -ErrorAction SilentlyContinue
        if ($p -and -not $p.HasExited -and $p.StartTime.Ticks -eq [long]$parts[1]) { Stop-Process -InputObject $p -Force -ErrorAction SilentlyContinue }
    }
}
foreach ($backup in $testBackups) { if ($backup -and (Test-Path -LiteralPath $backup)) { Remove-Item -LiteralPath $backup -Force } }
Remove-TestEnvironment -Env $envData
