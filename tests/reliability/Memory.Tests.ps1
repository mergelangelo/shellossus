param([switch]$ConstrainedLanguage)
. "$PSScriptRoot\..\helpers\ReliabilitySetup.ps1"
try {
    # Inject nonterminating read errors so the memory tool must request ErrorAction Stop.
    $readErrorRoot = Join-Path $workspacePath 'unreadable-memory'
    New-Item -ItemType Directory -Path $readErrorRoot -Force | Out-Null
    $readErrorMemory = Join-Path $readErrorRoot 'MEMORY.md'
    Set-AgentUtf8Content -LiteralPath $readErrorMemory -Value 'original memory'
    $script:CurrentTurnWrites = @()
    & {
        $probe = @{ reads = 0; fail_at = 0; backup = ''; corrupt_backup = $false }
        function Get-Content {
            [CmdletBinding()]
            param($LiteralPath, [switch]$Raw, $Encoding, [switch]$AsByteStream, [int]$TotalCount, [int]$ReadCount)
            if ($LiteralPath -eq $readErrorMemory -and $Raw) {
                $probe.reads++
                if ($probe.reads -eq $probe.fail_at) {
                    $readAction = $PSBoundParameters['ErrorAction']
                    if ($null -eq $readAction) { $readAction = 'Continue' }
                    Write-Error 'Injected memory read error.' -Category ReadError -ErrorAction $readAction
                    return
                }
            }
            Microsoft.PowerShell.Management\Get-Content @PSBoundParameters
        }
        function Copy-Item {
            [CmdletBinding()]
            param($LiteralPath, $Destination, [switch]$Force)
            Microsoft.PowerShell.Management\Copy-Item @PSBoundParameters
            if ($LiteralPath -eq $readErrorMemory) {
                $probe.backup = $Destination
                if ($probe.corrupt_backup) {
                    Set-AgentUtf8Content -LiteralPath $Destination -Value 'damaged copy'
                }
            }
        }

        try {
            foreach ($case in @(
                @{ action = 'view'; fail_at = 1 }
                @{ action = 'append'; fail_at = 1 }
                @{ action = 'set'; fail_at = 2 }
                @{ action = 'clear'; fail_at = 3 }
            )) {
                $probe.reads = 0
                $probe.fail_at = $case.fail_at
                $arguments = @{ action = $case.action }
                if ($case.action -in @('append', 'set')) { $arguments.content = 'replacement' }
                $result = Invoke-AgentTool -Root $readErrorRoot -Call @{ function = @{
                    name = 'memory'; arguments = ($arguments | ConvertTo-Json -Compress)
                } } | ConvertFrom-Json
                Assert-True ($result.error -like '*Injected memory read error*') "Unexpected memory $($case.action) result: $($result | ConvertTo-Json -Compress)"
                Assert-True ((Microsoft.PowerShell.Management\Get-Content -LiteralPath $readErrorMemory -Raw) -ceq 'original memory') 'A read failure changed the memory file.'
                Assert-True (@($script:CurrentTurnWrites).Count -eq 0) 'A failed read recorded an undo operation.'
            }
            Assert-True ($probe.backup -and -not (Test-Path -LiteralPath $probe.backup)) 'A failed pre-write read left a temporary backup.'

            $manualArgs = @{ action = 'set'; content = 'replacement'; user_initiated = $true }
            $probe.corrupt_backup = $true
            $probe.fail_at = 0
            $backupError = ''
            try { $null = Invoke-AgentMemory -Root $readErrorRoot -Arguments $manualArgs }
            catch { $backupError = $_.Exception.Message }
            Assert-True ($backupError -like '*Backup verification failed*') 'A manual memory replacement proceeded without a verified backup.'
            Assert-True ((Microsoft.PowerShell.Management\Get-Content -LiteralPath $readErrorMemory -Raw) -ceq 'original memory') 'A bad backup allowed a manual replacement.'

            $probe.corrupt_backup = $false
            $probe.reads = 0
            $probe.fail_at = 4
            $verifyError = ''
            try { $null = Invoke-AgentMemory -Root $readErrorRoot -Arguments $manualArgs }
            catch { $verifyError = $_.Exception.Message }
            Assert-True ($verifyError -like '*Injected memory read error*' -and $verifyError.Contains($probe.backup)) 'A failed manual write verification did not report its backup.'
            Assert-True ((Microsoft.PowerShell.Management\Get-Content -LiteralPath $probe.backup -Raw) -ceq 'original memory') 'A failed manual write verification lost the original data.'
            Assert-True (@($script:CurrentTurnWrites).Count -eq 0) 'Manual memory changes joined the undo journal.'
        }
        finally {
            if ($probe.backup) { Remove-Item -LiteralPath $probe.backup -Force -ErrorAction SilentlyContinue }
        }
    }

    # Exercise real turn entry points with a mixed file/memory journal and distinct todo snapshots.
    $memoryRoot = Join-Path $workspacePath 'memory-undo'
    $memoryConfig = Join-Path $envData.TestRoot 'memory-config'
    New-Item -ItemType Directory -Path $memoryRoot, $memoryConfig -Force | Out-Null
    $workspaceMemory = Join-Path $memoryRoot '.shellossus/MEMORY.md'
    $globalMemory = Join-Path $memoryConfig 'MEMORY.md'
    $memorySession = Join-Path $envData.TestRoot 'memory-undo.jsonl'
    $savedMemoryConfig = $script:AgentConfigPath
    $script:AgentConfigPath = Join-Path $memoryConfig '.env'
    try {
        & {
            $script:observedMemoryWrites = @()
            function Invoke-WebRequest {
                param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
                $request = $Body | ConvertFrom-Json
                if ($request.messages[-1].role -eq 'tool') {
                    $script:observedMemoryWrites = @($script:CurrentTurnWrites)
                    $finish = if ($failTurn) { 'content_filter' } else { 'stop' }
                    $choice = @{ finish_reason = $finish; message = @{ content = 'Done.' } }
                }
                else {
                    $calls = @(
                        @{ name = 'memory'; arguments = '{"action":"append","content":"workspace note"}' }
                        @{ name = 'edit_file'; arguments = '{"path":".shellossus/MEMORY.md","old_text":"workspace note","new_text":"edited note"}' }
                        @{ name = 'memory'; arguments = '{"action":"clear"}' }
                        @{ name = 'memory'; arguments = '{"scope":"global","action":"append","content":"global note"}' }
                        @{ name = 'memory'; arguments = '{"scope":"global","action":"clear"}' }
                        @{ name = 'memory'; arguments = '{"action":"set","content":"recreated note"}' }
                        @{ name = 'todo'; arguments = '{"todos":[{"content":"new task","status":"completed"}]}' }
                    )
                    $toolCalls = @(for ($i = 0; $i -lt $calls.Count; $i++) {
                        @{ id = "memory-undo-$i"; type = 'function'; function = $calls[$i] }
                    })
                    $choice = @{ finish_reason = 'tool_calls'; message = @{ content = ''; tool_calls = $toolCalls } }
                }
                $reply = @{ choices = @($choice) } | ConvertTo-Json -Depth 10 -Compress
                Set-Content -LiteralPath $OutFile -Value $reply -Encoding UTF8 -NoNewline
            }

            foreach ($failTurn in @($true, $false)) {
                Set-AgentUtf8Content -LiteralPath $globalMemory -Value ''
                $memoryState = @{
                    workspace = $memoryRoot
                    todos = @(@{ content = 'state task'; status = 'pending' })
                    messages = @(@{ role = 'system'; content = 'system before' }, @{ role = 'user'; content = 'update memory' })
                }
                $script:ActiveSessionTodos = @(@{ content = 'active task'; status = 'in_progress' })
                $script:observedMemoryWrites = @()
                $turn = Invoke-ReplContinueCommand -State $memoryState -Endpoint 'https://example.invalid/v1/chat/completions' -Model 'test-model' -ApiKey 'fake' -RootPath $memoryRoot -SessionFile $memorySession -MaxSteps 4
                $writes = @($script:observedMemoryWrites)
                Assert-True (@($script:CurrentTurnWrites).Count -eq 0) 'Completed or rolled-back continue left CurrentTurnWrites populated.'
                Assert-True (($writes.action -join ',') -eq 'created,modified,deleted,modified,deleted,created') 'Memory and regular file writes did not share the journal.'
                if ($failTurn) {
                    Assert-True (@($turn.undo_stack).Count -eq 0 -and @($memoryState.messages).Count -eq 2) 'A failed turn did not restore history and its undo stack.'
                }
                else {
                    $frame = $turn.undo_stack[0]
                    Assert-True ($memoryState.todos[0].content -eq 'new task' -and $script:ActiveSessionTodos[0].content -eq 'new task') 'The todo tool did not update both task boards.'
                    Assert-True ((Get-Content -LiteralPath $workspaceMemory -Raw) -like '*recreated note*' -and -not (Test-Path -LiteralPath $globalMemory)) 'The memory mutations did not reach disk.'

                    Set-AgentUtf8Content -LiteralPath $globalMemory -Value 'manual replacement'
                    $manualConflict = ''
                    try { Invoke-AgentUndo -State $memoryState -UndoEntry $frame }
                    catch { $manualConflict = $_.Exception.Message }
                    Assert-True ($manualConflict -like '*manual changes*' -and (Test-Path -LiteralPath $workspaceMemory)) 'A manually recreated memory file did not stop undo preflight.'
                    Remove-Item -LiteralPath $globalMemory -Force

                    $partialError = & {
                        function Copy-Item {
                            [CmdletBinding()]
                            param($LiteralPath, $Destination, [switch]$Force)
                            if ($Destination -eq $globalMemory) { throw 'Injected memory restore failure.' }
                            Microsoft.PowerShell.Management\Copy-Item @PSBoundParameters
                        }
                        try { Invoke-AgentUndo -State $memoryState -UndoEntry $frame }
                        catch { $_.Exception.Message }
                    }
                    Assert-True ($partialError -like '*Injected memory restore failure*' -and $partialError.Contains($globalMemory) -and $partialError.Contains($writes[4].backup)) 'Partial undo did not report pending memory operations and backup paths.'
                    Assert-True ($writes[-1].undone -and -not $writes[2].undone -and -not (Test-Path -LiteralPath $workspaceMemory)) 'Partial undo did not stop before earlier writes.'
                    Assert-True ($memoryState.todos[0].content -eq 'new task' -and $script:ActiveSessionTodos[0].content -eq 'new task') 'Partial undo restored todo before restoring files.'
                    Clear-AgentUndoBackups -UndoEntries @($frame) -Writes $writes
                    Assert-True (Test-Path -LiteralPath $writes[4].backup) 'Partial undo lost a recovery backup.'
                    $undo = Invoke-ReplUndoCommand -State $memoryState -RootPath $memoryRoot -Model 'test-model' -SessionFile $memorySession -UndoStack @($frame)
                    Assert-True (@($undo.undo_stack).Count -eq 0) 'The partial undo could not be retried.'
                    $meta = Get-Content -LiteralPath $memorySession -TotalCount 1 | ConvertFrom-Json
                    Assert-True ($meta.todos[0].content -eq 'active task') 'Undo did not persist the restored task board.'
                }
                Assert-True (-not (Test-Path -LiteralPath $workspaceMemory) -and (Test-Path -LiteralPath $globalMemory -PathType Leaf) -and (Get-Item -LiteralPath $globalMemory).Length -eq 0) 'Rollback did not distinguish missing from empty memory.'
                Assert-True ($memoryState.todos[0].content -eq 'state task' -and $script:ActiveSessionTodos[0].content -eq 'active task') 'Rollback did not restore the two task snapshots independently.'
                Assert-True ($memoryState.messages[0].content -notlike '*recreated note*') 'Restored system prompt still includes undone memory.'
                foreach ($w in $writes) {
                    Assert-True (-not $w.backup -or -not (Test-Path -LiteralPath $w.backup)) 'Successful rollback left a recovery backup.'
                }
            }
        }
    }
    finally {
        foreach ($w in @($script:CurrentTurnWrites)) {
            if ($w.backup) { Remove-Item -LiteralPath $w.backup -Force -ErrorAction SilentlyContinue }
        }
        Remove-Variable -Name observedMemoryWrites -Scope Script -ErrorAction SilentlyContinue
        $script:AgentConfigPath = $savedMemoryConfig
        $script:ActiveSessionTodos = @()
    }
}
finally {
    . "$PSScriptRoot\..\helpers\ReliabilityCleanup.ps1"
}
