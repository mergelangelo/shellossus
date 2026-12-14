$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\TestHelpers.ps1"

$envData = New-TestEnvironment
$testRoot = $envData.TestRoot
$workspacePath = $envData.Workspace

try {
    . "$PSScriptRoot\..\helpers\ToolInput.ps1"
    $script:AgentPermission = 'Auto'
    $call = @{ function = @{ name = 'run_command' } }
    # Task 18: Windows -Command quoting matches the previous inline escape and never adds -ExecutionPolicy.
    $savedQuoteOs = Get-Item -LiteralPath 'Env:OS' -ErrorAction SilentlyContinue
    try {
        $quoteCmd = 'say "hi"\'
        $env:OS = 'Windows_NT'
        $windowsArgs = Get-AgentCommandArguments -CommandText $quoteCmd
        $expectedWindows = '-NoProfile -NonInteractive -Command "say \"hi\"\\"'
        Assert-True ($windowsArgs -is [string]) 'Windows command arguments were not one string.'
        Assert-True ($windowsArgs -eq $expectedWindows) "Windows escape changed for a command containing say `"hi`": $windowsArgs"
        Assert-True (($windowsArgs -notmatch 'ExecutionPolicy') -and ($windowsArgs -notmatch 'Bypass')) 'Get-AgentCommandArguments added ExecutionPolicy or Bypass.'
        $env:OS = 'Other'
        $unixArgs = @(Get-AgentCommandArguments -CommandText $quoteCmd)
        Assert-True ($unixArgs.Count -eq 4 -and $unixArgs[0] -eq '-NoProfile' -and $unixArgs[1] -eq '-NonInteractive' -and $unixArgs[2] -eq '-Command' -and $unixArgs[3] -eq $quoteCmd) "Non-Windows arguments were not the four-element raw command."
        $unixJoined = $unixArgs -join ' '
        Assert-True (($unixJoined -notmatch 'ExecutionPolicy') -and ($unixJoined -notmatch 'Bypass')) 'Non-Windows arguments added ExecutionPolicy or Bypass.'

        # Task 3: Get-AgentWorkerArguments uses fixed -File -InternalWorker modes (never -EncodedCommand) and quotes Windows paths with spaces.
        $winWorkerPath = 'C:\Program Files\My "Agent"\my-agent.ps1'
        $env:OS = 'Windows_NT'
        foreach ($wMode in @('http', 'web', 'subagent')) {
            $winWorkerArgs = Get-AgentWorkerArguments -ScriptPath $winWorkerPath -WorkerMode $wMode
            $expectedWinWorker = "-NoProfile -NonInteractive -OutputFormat Text -File `"C:\Program Files\My \`"Agent\`"\my-agent.ps1`" -InternalWorker $wMode"
            Assert-True ($winWorkerArgs -is [string]) "Windows worker arguments for $wMode were not a single string."
            Assert-True ($winWorkerArgs -ceq $expectedWinWorker) "Windows worker arguments mismatch for ${wMode}: $winWorkerArgs"
            Assert-True (($winWorkerArgs -notmatch 'EncodedCommand') -and ($winWorkerArgs -notmatch 'ExecutionPolicy') -and ($winWorkerArgs -notmatch 'Bypass')) "Windows worker arguments included forbidden flags: $winWorkerArgs"
        }
        $env:OS = 'Other'
        $posixPlainPath = '/Users/me/shellossus/my-agent.ps1'
        $posixPlainArgs = @(Get-AgentWorkerArguments -ScriptPath $posixPlainPath -WorkerMode 'http')
        Assert-True ($posixPlainArgs.Count -eq 8 -and $posixPlainArgs[4] -ceq '-File' -and $posixPlainArgs[5] -ceq $posixPlainPath -and $posixPlainArgs[7] -ceq 'http') "POSIX plain worker arguments mismatch: $($posixPlainArgs -join '|')"
        $posixWorkerPath = '/Users/me/dir with spaces/my-agent.ps1'
        foreach ($wMode in @('http', 'web', 'subagent')) {
            $posixWorkerArgs = @(Get-AgentWorkerArguments -ScriptPath $posixWorkerPath -WorkerMode $wMode)
            Assert-True ($posixWorkerArgs.Count -eq 8 -and $posixWorkerArgs[0] -ceq '-NoProfile' -and $posixWorkerArgs[1] -ceq '-NonInteractive' -and $posixWorkerArgs[2] -ceq '-OutputFormat' -and $posixWorkerArgs[3] -ceq 'Text' -and $posixWorkerArgs[4] -ceq '-File' -and $posixWorkerArgs[5] -ceq "`"$posixWorkerPath`"" -and $posixWorkerArgs[6] -ceq '-InternalWorker' -and $posixWorkerArgs[7] -ceq $wMode) "POSIX spaced worker arguments mismatch for ${wMode}: $($posixWorkerArgs -join '|')"
            Assert-True ((($posixWorkerArgs -join ' ') -notmatch 'EncodedCommand') -and (($posixWorkerArgs -join ' ') -notmatch 'ExecutionPolicy') -and (($posixWorkerArgs -join ' ') -notmatch 'Bypass')) "POSIX worker arguments included forbidden flags."
        }
        foreach ($badMode in @('', 'eval', 'powershell', 'custom')) {
            $badModeThrew = $false
            try { $null = Get-AgentWorkerArguments -ScriptPath $posixWorkerPath -WorkerMode $badMode }
            catch { $badModeThrew = $true }
            Assert-True $badModeThrew "Get-AgentWorkerArguments accepted unsupported mode '$badMode'."
        }
        $emptyScriptThrew = $false
        try { $null = Get-AgentWorkerArguments -ScriptPath '   ' -WorkerMode 'http' }
        catch { $emptyScriptThrew = $true }
        Assert-True $emptyScriptThrew 'Get-AgentWorkerArguments accepted blank -ScriptPath.'
    }
    finally {
        if ($null -eq $savedQuoteOs) {
            Remove-Item -LiteralPath 'Env:OS' -ErrorAction SilentlyContinue
        }
        else {
            Set-Item -LiteralPath 'Env:OS' -Value ([string]$savedQuoteOs.Value)
        }
    }

    # Task 3: Resolve-StandaloneScriptPath resolves $script:BundledScriptPath (including renamed script in directory with spaces) and rejects missing/reparse candidates.
    $savedStandaloneOverride = $script:StandaloneScriptPath
    $savedBundledPath = $script:BundledScriptPath
    $spacedDir = Join-Path $testRoot 'folder with spaces'
    New-Item -ItemType Directory -Path $spacedDir -Force | Out-Null
    $renamedStandalone = Join-Path $spacedDir 'custom-agent.ps1'
    Copy-Item -LiteralPath "$PSScriptRoot\..\..\shellossus.ps1" -Destination $renamedStandalone -Force
    try {
        $script:StandaloneScriptPath = ''
        $script:BundledScriptPath = $renamedStandalone
        $resolvedBundled = Resolve-StandaloneScriptPath -Required
        Assert-True ($resolvedBundled -ceq (Get-Item -LiteralPath $renamedStandalone -Force).FullName) "Resolve-StandaloneScriptPath did not resolve renamed BundledScriptPath in spaced dir: '$resolvedBundled'"

        $script:StandaloneScriptPath = Join-Path $spacedDir 'does-not-exist.ps1'
        Assert-True ((Resolve-StandaloneScriptPath) -ceq '') 'Resolve-StandaloneScriptPath without -Required should return empty string when override path is missing.'
        $reqMissingThrew = $false
        try { $null = Resolve-StandaloneScriptPath -Required }
        catch { $reqMissingThrew = $true }
        Assert-True $reqMissingThrew 'Resolve-StandaloneScriptPath -Required did not throw when override path is missing.'
    }
    finally {
        $script:StandaloneScriptPath = $savedStandaloneOverride
        $script:BundledScriptPath = $savedBundledPath
        Remove-Item -LiteralPath $spacedDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    # Child shell publishes the current session values, including empty, and does not keep a stale parent value.
    $savedChildSessionId = $env:SHELLOSSUS_SESSION_ID
    $savedChildSessionFile = $env:SHELLOSSUS_SESSION_FILE
    $savedChildModel = $env:SHELLOSSUS_MODEL
    $savedChildReason = $env:SHELLOSSUS_REASONING_LEVEL
    $savedChildSKey = $env:SHELLOSSUS_API_KEY
    $savedChildOKey = $env:OPENAI_API_KEY
    $savedScriptSessionId = $script:ActiveSessionId
    $savedScriptSessionFile = $script:ActiveSessionFile
    $savedScriptModelId = $script:ActiveModelId
    $savedScriptReason = $script:ReasoningEffort
    try {
        $env:SHELLOSSUS_SESSION_ID = 'stale'
        $script:ActiveSessionId = ''
        $staleChild = Invoke-ShellCommand -Root $workspacePath -Command 'Write-Output $env:SHELLOSSUS_SESSION_ID'
        Assert-True (([string]$staleChild.output).Trim() -eq '') "Child inherited a stale SHELLOSSUS_SESSION_ID, got '$($staleChild.output)'."
        Assert-True ($env:SHELLOSSUS_SESSION_ID -eq 'stale') 'Parent SHELLOSSUS_SESSION_ID was not restored to stale.'

        $env:SHELLOSSUS_SESSION_FILE = 'stale-file'
        $script:ActiveSessionFile = ''
        $env:SHELLOSSUS_MODEL = 'stale-model'
        $script:ActiveModelId = ''
        $env:SHELLOSSUS_REASONING_LEVEL = 'stale-reason'
        $script:ReasoningEffort = ''
        $staleOthers = Invoke-ShellCommand -Root $workspacePath -Command 'Write-Output $env:SHELLOSSUS_SESSION_FILE; Write-Output $env:SHELLOSSUS_MODEL; Write-Output $env:SHELLOSSUS_REASONING_LEVEL'
        Assert-True (([string]$staleOthers.output).Trim() -eq '') "Child inherited a stale session file, model, or reasoning level, got '$($staleOthers.output)'."
        Assert-True ($env:SHELLOSSUS_SESSION_FILE -eq 'stale-file' -and $env:SHELLOSSUS_MODEL -eq 'stale-model' -and $env:SHELLOSSUS_REASONING_LEVEL -eq 'stale-reason') 'Parent session file, model, or reasoning level was not restored.'

        $script:ActiveSessionId = 'live-session'
        $script:ActiveSessionFile = 'live-file'
        $script:ActiveModelId = 'live-model'
        $script:ReasoningEffort = 'high'
        $liveChild = Invoke-ShellCommand -Root $workspacePath -Command 'Write-Output $env:SHELLOSSUS_SESSION_ID; Write-Output $env:SHELLOSSUS_SESSION_FILE; Write-Output $env:SHELLOSSUS_MODEL; Write-Output $env:SHELLOSSUS_REASONING_LEVEL'
        $liveLines = @(([string]$liveChild.output) -split "`r?`n" | Where-Object { $_ -ne '' })
        Assert-True ($liveLines.Count -eq 4 -and $liveLines[0] -eq 'live-session' -and $liveLines[1] -eq 'live-file' -and $liveLines[2] -eq 'live-model' -and $liveLines[3] -eq 'high') "Child did not see the current session values, got '$($liveChild.output)'."
        Assert-True ($env:SHELLOSSUS_SESSION_ID -eq 'stale' -and $env:SHELLOSSUS_SESSION_FILE -eq 'stale-file' -and $env:SHELLOSSUS_MODEL -eq 'stale-model' -and $env:SHELLOSSUS_REASONING_LEVEL -eq 'stale-reason') 'Parent session environment changed while publishing current session values.'

        $env:SHELLOSSUS_API_KEY = 'sec-s'
        $env:OPENAI_API_KEY = 'sec-o'
        $keyChild = Invoke-ShellCommand -Root $workspacePath -Command 'Write-Output $env:SHELLOSSUS_API_KEY; Write-Output $env:OPENAI_API_KEY'
        Assert-True (([string]$keyChild.output).Trim() -eq '') 'Invoke-ShellCommand did not scrub API keys from the child environment.'
        Assert-True ($env:SHELLOSSUS_API_KEY -eq 'sec-s' -and $env:OPENAI_API_KEY -eq 'sec-o') 'Invoke-ShellCommand did not restore API keys after the command.'
    }
    finally {
        $env:SHELLOSSUS_SESSION_ID = $savedChildSessionId
        $env:SHELLOSSUS_SESSION_FILE = $savedChildSessionFile
        $env:SHELLOSSUS_MODEL = $savedChildModel
        $env:SHELLOSSUS_REASONING_LEVEL = $savedChildReason
        $env:SHELLOSSUS_API_KEY = $savedChildSKey
        $env:OPENAI_API_KEY = $savedChildOKey
        $script:ActiveSessionId = $savedScriptSessionId
        $script:ActiveSessionFile = $savedScriptSessionFile
        $script:ActiveModelId = $savedScriptModelId
        $script:ReasoningEffort = $savedScriptReason
    }

    # A junction at .shellossus must not receive the truncated output log. Skip only when this OS cannot create a junction.
    $junctionRoot = Join-Path $testRoot 'junction-shell-ws'
    $junctionOutside = Join-Path $testRoot 'junction-shell-outside'
    New-Item -ItemType Directory -Path $junctionRoot, $junctionOutside -Force | Out-Null
    $dotJunction = Join-Path $junctionRoot '.shellossus'
    $junctionCreated = $false
    try {
        New-Item -ItemType Junction -Path $dotJunction -Target $junctionOutside -ErrorAction Stop | Out-Null
        $junctionItem = Get-Item -LiteralPath $dotJunction -Force -ErrorAction Stop
        if (($junctionItem.Attributes -band 1024) -eq 0) { throw 'Junction was not created.' }
        $junctionCreated = $true
    }
    catch {
        if ($env:OS -eq 'Windows_NT') { throw }
    }
    if ($junctionCreated) {
        try {
            $beforeJunction = @(Get-ChildItem -LiteralPath $junctionOutside -Force -ErrorAction SilentlyContinue)
            $junctionCmd = Invoke-ShellCommand -Root $junctionRoot -Command '1..320 | ForEach-Object { $_ }'
            $afterJunction = @(Get-ChildItem -LiteralPath $junctionOutside -Force -ErrorAction SilentlyContinue)
            Assert-True ($junctionCmd.truncated -and $null -eq $junctionCmd.full_output_path) 'Reparse .shellossus copied the output log.'
            Assert-True ($afterJunction.Count -eq $beforeJunction.Count) 'Junction target gained a new file from the output log.'
            Assert-True (([string]$junctionCmd.output).Trim().Length -gt 0) 'Command output was dropped when the output log was skipped.'
        }
        finally {
            $junctionItem = Get-Item -LiteralPath $dotJunction -Force -ErrorAction SilentlyContinue
            if ($junctionItem -and (($junctionItem.Attributes -band 1024) -ne 0)) {
                $junctionItem.Delete()
            }
        }
    }

    $call.function.arguments = '{"command":"Start-Sleep -Seconds 10","timeout_sec":1}'
    $timeoutRes = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($timeoutRes.status -eq 'timed_out' -and $timeoutRes.timed_out -eq $true) 'Hanging run_command was not terminated on timeout.'
    $script:AgentPermission = 'Ask'
    $script:approval = 'WRITE'
}
finally {
    Remove-TestEnvironment -Env $envData
}
