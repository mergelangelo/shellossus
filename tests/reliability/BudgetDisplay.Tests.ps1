param([switch]$ConstrainedLanguage)
. "$PSScriptRoot\..\helpers\ReliabilitySetup.ps1"
try {
    $state = @{ messages = @(@{ role = 'user'; content = 'test' }) }
    $original = $state | ConvertTo-Json -Compress
    foreach ($disabled in $false, $true) {
        $script:NoTools = $disabled
        foreach ($size in 4000, 8000, 128000) {
            $null = Set-AgentContextLimits -WindowSpec $size
            $toolset = @(Get-AgentTools)
            Assert-True ($toolset.Count -eq $(if ($disabled) { 0 } else { 15 })) 'Unexpected active tool count'
            $stats = Get-ContextStats -State $state -ModelId 'mock'
            $body = (New-AgentTurnRequest -State $state -ModelId 'mock' -Tools $toolset).body
            $expected = Get-AgentRequestEstimatedTokens -Body $body -MessageCount 1
            Assert-True ($stats.request_tokens -eq $expected) "UI omitted request overhead ($size, $disabled, $($stats.request_tokens) vs $expected, $($body.Length))"
            Assert-True ($stats.reply_reserve -eq $(if ($size -gt 32768) { 4096 } else { $size / 8 })) 'Wrong reserve'
        }
    }
    Assert-True (($state | ConvertTo-Json -Compress) -ceq $original) 'Status mutated conversation'
    $null = Set-AgentContextLimits -WindowSpec '8k'
    $script:MaxOutputTokens = 512
    $state.last_prompt_tokens = 3000
    $state.last_prompt_chars = 4
    $stats = Get-ContextStats -State $state -ModelId 'mock'
    Assert-True ($stats.reply_reserve -eq 512 -and $stats.input_limit -eq 7488) 'Wrong explicit reserve at 8k'
    Assert-True ($stats.request_tokens -eq $stats.est_tokens -and $stats.request_tokens -lt 3010) 'Double counted prior usage'
    $script:MaxOutputTokens = 8000
    $card = Format-TuiStatusCard -State $state -Model 'mock'
    Assert-True (($card -join ' ') -match 'no room') 'Missing invalid reserve warning'
    $rejected = $false
    try { $null = New-AgentTurnRequest -State $state -ModelId 'mock' -Tools @() } catch { $rejected = $_ -match 'no room' }
    Assert-True $rejected 'Dispatch accepted invalid reserve'
}
finally {
    . "$PSScriptRoot\..\helpers\ReliabilityCleanup.ps1"
}
