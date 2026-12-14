$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\TestHelpers.ps1"

$envData = New-TestEnvironment
$testRoot = $envData.TestRoot
$workspacePath = $envData.Workspace

try {
    . "$PSScriptRoot\..\helpers\ToolInput.ps1"
    # memory tool tests
    Assert-True ((Resolve-ToolCanonicalName 'memory') -eq 'memory') 'Canonical memory name resolution failed.'
    Assert-True ((Resolve-ToolCanonicalName 'remember') -eq 'memory') 'Canonical remember alias resolution failed.'
    Assert-True ((Resolve-ToolCanonicalName 'manage_memory') -eq 'memory') 'Canonical manage_memory alias resolution failed.'
    Assert-True ((Resolve-ToolCanonicalName 'recall') -eq 'memory') 'Canonical recall alias resolution failed.'

    $memNorm = Format-MemoryArguments -ArgsObj ([pscustomobject]@{ note = 'Use UTF-8'; action = 'APPEND'; scope = 'WORKSPACE' })
    Assert-True ($memNorm.action -eq 'append' -and $memNorm.scope -eq 'workspace' -and $memNorm.content -eq 'Use UTF-8') 'Format-MemoryArguments normalization failed.'

    # view/clear switch the action only for $true or the strings true and 1. [bool]"false" is $true in PowerShell.
    $onlyFalse = Format-MemoryArguments -Arguments ([pscustomobject]@{ view = 'false' })
    Assert-True ($onlyFalse.action -eq 'append') 'view="false" became a view action.'
    $onlyTrue = Format-MemoryArguments -Arguments ([pscustomobject]@{ view = 'true' })
    Assert-True ($onlyTrue.action -eq 'view') 'view="true" did not select view.'
    $withAction = Format-MemoryArguments -Arguments ([pscustomobject]@{ action = 'save'; view = 'false' })
    Assert-True ($withAction.action -eq 'save') 'an explicit action was overwritten.'
    $saveRejected = $false
    $saveRejectText = ''
    try { Test-AgentToolArguments -Name 'memory' -Arguments $withAction } catch { $saveRejected = $true; $saveRejectText = [string]$_.Exception.Message }
    Assert-True $saveRejected 'action save became legal.'
    Assert-True ($saveRejectText -eq "action must be 'append', 'view', 'set', or 'clear'.") "action save validation error was: $saveRejectText"
    $viewZero = Format-MemoryArguments -Arguments ([pscustomobject]@{ view = '0' })
    Assert-True ($viewZero.action -eq 'append') 'view="0" became a view action.'
    $viewOne = Format-MemoryArguments -Arguments ([pscustomobject]@{ view = '1' })
    Assert-True ($viewOne.action -eq 'view') 'view="1" did not select view.'
    $viewFalseBool = Format-MemoryArguments -Arguments ([pscustomobject]@{ view = $false })
    Assert-True ($viewFalseBool.action -eq 'append') 'view=$false became a view action.'
    $viewTrueBool = Format-MemoryArguments -Arguments ([pscustomobject]@{ view = $true })
    Assert-True ($viewTrueBool.action -eq 'view') 'view=$true did not select view.'
    $viewIntOne = Format-MemoryArguments -Arguments ([pscustomobject]@{ view = 1 })
    Assert-True ($viewIntOne.action -eq 'append') 'view=1 (integer) became a view action.'
    $viewIntZero = Format-MemoryArguments -Arguments ([pscustomobject]@{ view = 0 })
    Assert-True ($viewIntZero.action -eq 'append') 'view=0 (integer) became a view action.'
    $viewUpper = Format-MemoryArguments -Arguments ([pscustomobject]@{ view = 'TRUE' })
    Assert-True ($viewUpper.action -eq 'view') 'view="TRUE" did not select view.'
    $viewMixedFalse = Format-MemoryArguments -Arguments ([pscustomobject]@{ view = 'False' })
    Assert-True ($viewMixedFalse.action -eq 'append') 'view="False" became a view action.'
    $clearFalse = Format-MemoryArguments -Arguments ([pscustomobject]@{ clear = 'false' })
    Assert-True ($clearFalse.action -eq 'append') 'clear="false" became a clear action.'
    $clearTrue = Format-MemoryArguments -Arguments ([pscustomobject]@{ clear = 'true' })
    Assert-True ($clearTrue.action -eq 'clear') 'clear="true" did not select clear.'
    $clearZero = Format-MemoryArguments -Arguments ([pscustomobject]@{ clear = '0' })
    Assert-True ($clearZero.action -eq 'append') 'clear="0" became a clear action.'
    $clearOne = Format-MemoryArguments -Arguments ([pscustomobject]@{ clear = '1' })
    Assert-True ($clearOne.action -eq 'clear') 'clear="1" did not select clear.'
    $clearFalseBool = Format-MemoryArguments -Arguments ([pscustomobject]@{ clear = $false })
    Assert-True ($clearFalseBool.action -eq 'append') 'clear=$false became a clear action.'
    $clearTrueBool = Format-MemoryArguments -Arguments ([pscustomobject]@{ clear = $true })
    Assert-True ($clearTrueBool.action -eq 'clear') 'clear=$true did not select clear.'
    $clearUpper = Format-MemoryArguments -Arguments ([pscustomobject]@{ clear = 'TRUE' })
    Assert-True ($clearUpper.action -eq 'clear') 'clear="TRUE" did not select clear.'
    $explicitOverTrue = Format-MemoryArguments -Arguments ([pscustomobject]@{ action = 'set'; view = 'true'; clear = 'true' })
    Assert-True ($explicitOverTrue.action -eq 'set') 'an explicit action lost to a true view flag.'
    $falseViewRealClear = Format-MemoryArguments -Arguments ([pscustomobject]@{ view = 'false'; clear = 'true' })
    Assert-True ($falseViewRealClear.action -eq 'clear') 'view="false" blocked a real clear flag.'

    # Regression (Task 14): a model-supplied user_initiated flag stays on the normalized object and is rejected.
    # Direct Invoke-AgentMemory and /memory keep passing the flag and skip Ask confirmation.
    $norm = Format-MemoryArguments -Arguments ([pscustomobject]@{ action = 'append'; content = 'x'; user_initiated = $true })
    $threw = $false
    try { Test-AgentToolArguments -Name 'memory' -Arguments $norm } catch { $threw = $_.Exception.Message -match 'user_initiated' }
    Assert-True ($threw) 'model-supplied user_initiated was stripped instead of rejected.'
    Assert-True ($norm.ContainsKey('user_initiated') -and ($norm.user_initiated -eq $true)) 'Format-MemoryArguments dropped user_initiated before validation.'

    $savedPermUserInit = $script:AgentPermission
    $savedApprovalUserInit = $script:approval
    $savedOutputUserInit = $script:OutputMode
    $savedActiveUserInit = $script:ActiveState
    $userInitRoot = Join-Path $workspacePath 'user-init-mem'
    New-Item -ItemType Directory -Path $userInitRoot -Force | Out-Null
    try {
        $script:OutputMode = 'text'
        $script:AgentPermission = 'Auto'
        $modelSupplied = Invoke-AgentTool -Root $userInitRoot -Call @{ id = 'mem-ui'; function = @{ name = 'memory'; arguments = '{"action":"append","content":"x","user_initiated":true}' } } | ConvertFrom-Json
        Assert-True ($modelSupplied.error -like '*Unknown argument*user_initiated*') "model tool call did not reject user_initiated: $($modelSupplied.error)"
        Assert-True ((-not (Test-Path -LiteralPath (Join-Path $userInitRoot 'MEMORY.md'))) -and (-not (Test-Path -LiteralPath (Join-Path $userInitRoot '.shellossus/MEMORY.md')))) 'model-supplied user_initiated wrote memory.'

        $script:AgentPermission = 'Ask'
        $script:approval = 'n'
        $promptsBeforeDecline = $script:prompts
        $declinedDirect = Invoke-AgentMemory -Root $userInitRoot -Arguments @{ action = 'append'; content = 'should-not-write' } | ConvertFrom-Json
        Assert-True ($declinedDirect.status -eq 'cancelled' -and (-not $declinedDirect.success) -and ($script:prompts -gt $promptsBeforeDecline)) 'Ask mode memory append without user_initiated did not require confirmation.'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $userInitRoot '.shellossus/MEMORY.md'))) 'declined direct memory append wrote a file.'

        $promptsBeforeUserInit = $script:prompts
        $userInitAsk = Invoke-AgentMemory -Root $userInitRoot -Arguments @{ action = 'append'; content = 'x'; user_initiated = $true } | ConvertFrom-Json
        Assert-True ($userInitAsk.success -and $userInitAsk.status -eq 'written' -and ($script:prompts -eq $promptsBeforeUserInit)) 'Ask mode treated a direct user_initiated memory call as unknown or required confirmation.'

        $script:AgentPermission = 'Auto'
        $userInitAuto = Invoke-AgentMemory -Root $userInitRoot -Arguments @{ action = 'append'; content = 'x'; user_initiated = $true } | ConvertFrom-Json
        Assert-True ($userInitAuto.success -and $userInitAuto.status -eq 'written' -and (-not ($userInitAuto.error -like '*Unknown argument*'))) 'Auto mode treated a direct user_initiated memory call as unknown.'

        $script:AgentPermission = 'Ask'
        $script:approval = 'n'
        $promptsBeforeReplMem = $script:prompts
        $replMemState = @{
            workspace = $userInitRoot
            messages = @(
                @{ role = 'system'; content = 'sys' }
            )
        }
        $script:ActiveState = $replMemState
        Invoke-ReplMemoryCommand -State $replMemState -RootPath $userInitRoot -ConfigDir $testRoot -MemArg 'add typed note'
        $replMemFile = Join-Path $userInitRoot '.shellossus/MEMORY.md'
        $replMemText = ''
        if (Test-Path -LiteralPath $replMemFile) { $replMemText = [string](Get-Content -LiteralPath $replMemFile -Raw -Encoding UTF8) }
        Assert-True (($script:prompts -eq $promptsBeforeReplMem) -and $replMemText.Contains('typed note')) 'user-typed /memory change required confirmation or was rejected.'
    }
    finally {
        $script:AgentPermission = $savedPermUserInit
        $script:approval = $savedApprovalUserInit
        $script:OutputMode = $savedOutputUserInit
        $script:ActiveState = $savedActiveUserInit
        if (Test-Path -LiteralPath $userInitRoot) {
            Remove-Item -LiteralPath $userInitRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    # append memory (also verify live Sync-AgentMemoryContext updates active system prompt)
    $script:approval = 'WRITE'
    $memSyncState = @{
        workspace = $workspacePath
        messages = @(
            @{ role = 'system'; content = (Build-SystemPrompt -Root $workspacePath -ConfigDir '') }
        )
    }
    $script:ActiveState = $memSyncState
    $memAppendCall = @{
        id = 'mem-1'
        function = @{
            name = 'memory'
            arguments = '{"action":"append","content":"Keep all scripts ASCII"}'
        }
    }
    $memAppendRes = Invoke-AgentTool -Root $workspacePath -Call $memAppendCall | ConvertFrom-Json
    Assert-True ($memAppendRes.success -and $memAppendRes.action -eq 'append' -and ($memAppendRes.memory -like '*Keep all scripts ASCII*')) 'memory append failed.'
    Assert-True ($memSyncState.messages[0].content.Contains('<memory source=') -and $memSyncState.messages[0].content.Contains('Keep all scripts ASCII')) 'memory append did not sync <memory> block in active system prompt.'

    # view memory
    $memViewCall = @{
        id = 'mem-2'
        function = @{
            name = 'memory'
            arguments = '{"action":"view"}'
        }
    }
    $memViewRes = Invoke-AgentTool -Root $workspacePath -Call $memViewCall | ConvertFrom-Json
    Assert-True ($memViewRes.success -and $memViewRes.action -eq 'view' -and ($memViewRes.memory -like '*Keep all scripts ASCII*')) 'memory view failed.'

    # clear memory
    $memClearCall = @{
        id = 'mem-3'
        function = @{
            name = 'memory'
            arguments = '{"action":"clear"}'
        }
    }
    $memClearRes = Invoke-AgentTool -Root $workspacePath -Call $memClearCall | ConvertFrom-Json
    Assert-True ($memClearRes.success -and $memClearRes.action -eq 'clear' -and -not $memClearRes.memory) 'memory clear failed.'
    Assert-True (-not $memSyncState.messages[0].content.Contains('Keep all scripts ASCII')) 'memory clear did not remove <memory> block from active system prompt.'
    $script:ActiveState = $null

    # ReadOnly blocks model memory append, while direct operator /memory commands remain allowed.
    $script:AgentPermission = 'ReadOnly'
    $roMemRes = Invoke-AgentTool -Root $workspacePath -Call $memAppendCall | ConvertFrom-Json
    Assert-True ($roMemRes.error -like '*ReadOnly*') 'ReadOnly mode did not block memory modification.'
    $roModelUiRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'mem-ro-ui'; function = @{ name = 'memory'; arguments = '{"action":"append","content":"nope","user_initiated":true}' } } | ConvertFrom-Json
    Assert-True ($roModelUiRes.error -like '*Unknown argument*user_initiated*') 'ReadOnly mode allowed model-supplied user_initiated.'
    $roReplMemRoot = Join-Path $testRoot 'mem-ro-repl'
    New-Item -ItemType Directory -Path $roReplMemRoot -Force | Out-Null
    $roReplState = @{ workspace = $roReplMemRoot; messages = @(@{ role = 'system'; content = 'sys' }) }
    try {
        Invoke-ReplMemoryCommand -State $roReplState -RootPath $roReplMemRoot -ConfigDir $testRoot -MemArg 'add operator note in readonly'
        $roReplMemFile = Join-Path $roReplMemRoot '.shellossus/MEMORY.md'
        Assert-True ((Test-Path -LiteralPath $roReplMemFile) -and (Get-Content -LiteralPath $roReplMemFile -Raw -Encoding UTF8).Contains('operator note in readonly') -and $roReplState.messages[0].content.Contains('operator note in readonly')) 'Operator /memory add failed in ReadOnly mode.'
        Invoke-ReplMemoryCommand -State $roReplState -RootPath $roReplMemRoot -ConfigDir $testRoot -MemArg 'clear'
        Assert-True (-not (Test-Path -LiteralPath $roReplMemFile)) 'Operator /memory clear failed in ReadOnly mode.'
    }
    finally {
        Remove-Item -LiteralPath $roReplMemRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    $script:AgentPermission = 'Ask'

    # Regression (Item 13a): memory mutations require confirmation in Ask mode and cancel in JSON mode.
    $script:approval = 'n'
    $declinedMemRes = Invoke-AgentTool -Root $workspacePath -Call $memAppendCall | ConvertFrom-Json
    Assert-True ($declinedMemRes.status -eq 'cancelled' -and (-not $declinedMemRes.success)) 'memory append in Ask mode did not cancel when declined.'
    $prevModeMem = $script:OutputMode
    $script:OutputMode = 'json'
    $script:approval = $null
    try {
        $jsonMemRes = Invoke-AgentTool -Root $workspacePath -Call $memAppendCall | ConvertFrom-Json
        Assert-True ($jsonMemRes.status -eq 'cancelled' -and (-not $jsonMemRes.success)) 'memory append in JSON mode under Ask permission did not cancel immediately.'
    }
    finally {
        $script:OutputMode = $prevModeMem
        $script:approval = 'WRITE'
    }

    # Regression (Item 13b): memory checks parent directory (.shellossus) for symlink/reparse-point traversal via Test-PathHasReparsePoint.
    $memSymlinkWs = Join-Path $testRoot 'mem-symlink-ws'
    $memOutsideDir = Join-Path $testRoot 'mem-outside-dir'
    New-Item -ItemType Directory -Path $memSymlinkWs -Force | Out-Null
    New-Item -ItemType Directory -Path $memOutsideDir -Force | Out-Null
    $dotShellLink = Join-Path $memSymlinkWs '.shellossus'
    $createdDirLink = $false
    try {
        New-Item -ItemType SymbolicLink -Path $dotShellLink -Target $memOutsideDir -ErrorAction Stop | Out-Null
        $createdDirLink = $true
    }
    catch {
        if ($env:OS -eq 'Windows_NT') {
            try {
                New-Item -ItemType Junction -Path $dotShellLink -Target $memOutsideDir -ErrorAction Stop | Out-Null
                $createdDirLink = $true
            }
            catch {
                $createdDirLink = $false
            }
        }
        else {
            $createdDirLink = $false
        }
    }
    if ($createdDirLink) {
        Assert-True (Test-PathHasReparsePoint -Path (Join-Path $dotShellLink 'MEMORY.md') -StopAt $memSymlinkWs) 'Test-PathHasReparsePoint failed to detect symlinked .shellossus parent directory.'
        $symlinkMemRes = Invoke-AgentTool -Root $memSymlinkWs -Call $memAppendCall | ConvertFrom-Json
        Assert-True ($symlinkMemRes.error -like '*Symlink*' -or $symlinkMemRes.error -like '*reparse*') 'memory append did not block symlinked .shellossus directory.'
    }
}
finally {
    Remove-TestEnvironment -Env $envData
}
