param([switch]$ConstrainedLanguage)
. "$PSScriptRoot\..\helpers\ReliabilitySetup.ps1"
try {
    $script:OutputMode = 'text'
    $file = Join-Path $workspacePath 'story.txt'
    Set-AgentUtf8Content -LiteralPath $file -Value 'initial'
    $frames = @()
    foreach ($value in 'middle', 'final') {
        $script:CurrentTurnWrites = @()
        $call = @{ id = 'a'; type = 'function'; function = @{ name = 'write_file'; arguments = (@{ path = 'story.txt'; content = $value; overwrite = $true } | ConvertTo-Json -Compress) } }
        $null = Invoke-AgentTool -Root $workspacePath -Call $call 6>$null
        $frames += @{ writes = @($script:CurrentTurnWrites) }
        $testBackups += $script:CurrentTurnWrites[0].backup
    }
    $state = @{ usage_input_tokens = 13; usage_output_tokens = 7 }
    function Get-TestView {
        param($Name)
        $lines = @(Show-AgentJournal -Command $Name -State $state -UndoStack $frames 6>&1)
        return Strip-AnsiCodes -Text ($lines -join "`n")
    }
    $last = Get-TestView '/diff'
    $all = Get-TestView '/diff all'
    Assert-True ($last -match 'middle' -and $last -match 'final' -and $last -notmatch 'initial') 'Incorrect last diff'
    Assert-True ($all -match 'initial' -and $all -match 'final' -and $all -notmatch 'middle') 'Incorrect net diff'
    Assert-True ((Get-TestView '/changes') -match 'modified.+story.txt') 'Missing change'
    Assert-True ((Get-TestView '/usage') -match 'in=13 out=7 total=20') 'Wrong token counters'
    Set-AgentUtf8Content -LiteralPath $file -Value 'manual-secret'
    $view = Get-TestView '/diff all'
    Assert-True ($view -match 'unavailable' -and $view -notmatch 'manual-secret') 'Displayed external changes'
    Assert-True ((Get-Content -LiteralPath $file -Raw) -ceq 'manual-secret' -and (Test-Path $testBackups[0])) 'Preview modified files or backups'
}
finally {
    . "$PSScriptRoot\..\helpers\ReliabilityCleanup.ps1"
}
