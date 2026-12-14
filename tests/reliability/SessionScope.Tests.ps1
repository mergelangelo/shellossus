param([switch]$ConstrainedLanguage)
. "$PSScriptRoot\..\helpers\ReliabilitySetup.ps1"
try {
    $parent = @{ session_id = 'parent'; messages = @(@{ role = 'system'; content = 'sys' }) }
    $script:ActiveSessionId = 'parent'
    $script:ActiveSessionFile = 'parent.jsonl'
    $script:ActiveState = $parent
    $script:ActiveSessionTodos = @(@{ content = 'parent task'; status = 'pending' })
    $observed = @{}
    function Invoke-AgentTurn {
        param($State, $Endpoint, $ModelId, $ApiKey, $Root, $Steps)
        $observed.id = $script:ActiveSessionId
        $observed.file = $script:ActiveSessionFile
        $observed.same = $script:ActiveState -eq $State
        $script:ActiveSessionId = 'leaked'
        $script:ActiveSessionFile = 'leaked.jsonl'
        $script:ActiveSessionTodos = @()
        throw 'simulated child failure'
    }
    $caught = $false
    try { Invoke-SubagentInProcess -Root $workspacePath -TaskPrompt 'Test' -RoleName recon }
    catch { $caught = $_.Exception.Message -like '*simulated child failure*' }
    Assert-True $caught 'Failed to exercise child exception'
    Assert-True ($observed.id -like 'sub-*' -and -not $observed.file -and $observed.same) 'Child inherited parent identity or file'
    Assert-True ($script:ActiveSessionId -eq 'parent' -and $script:ActiveSessionFile -eq 'parent.jsonl') 'Child identity leaked'
    Assert-True ($script:ActiveState -eq $parent -and $script:ActiveSessionTodos[0].content -eq 'parent task') 'Parent state lost'
}
finally {
    . "$PSScriptRoot\..\helpers\ReliabilityCleanup.ps1"
}
