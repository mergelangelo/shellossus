$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\TestHelpers.ps1"

$envData = New-TestEnvironment
$testRoot = $envData.TestRoot
$workspacePath = $envData.Workspace

try {
    . "$PSScriptRoot\..\helpers\ToolInput.ps1"
    # Task 11: a post-Move-Item mismatch names the backup taken in that call and leaves the file.
    $task11MisPerm = $script:AgentPermission
    $task11MisMode = $script:OutputMode
    $task11MisWrites = @($script:CurrentTurnWrites)
    $task11MisFile = Join-Path $workspacePath 'task11-mismatch.txt'
    $task11FakeBackup = Join-Path $testRoot 'task11-not-this-backup.tmp'
    try {
        Set-Content -LiteralPath $task11MisFile -Value 'original-bytes' -Encoding UTF8 -NoNewline
        Set-Content -LiteralPath $task11FakeBackup -Value 'older-backup' -Encoding UTF8 -NoNewline
        $script:AgentPermission = 'AutoEdit'
        $script:OutputMode = 'json'
        $script:CurrentTurnWrites = @(
            @{
                action = 'modified'
                root = $workspacePath
                full_path = (Join-Path $workspacePath 'task11-other.txt')
                rel_path = 'task11-other.txt'
                backup = $task11FakeBackup
                before_content = 'older-backup'
                after_content = 'older-after'
            }
        )
        function Move-Item {
            param($LiteralPath, $Destination, [switch]$Force, $ErrorAction, $Path)
            $target = if ($Destination) { [string]$Destination } else { [string]$Path }
            Set-Content -LiteralPath $target -Value 'tampered-bytes' -Encoding UTF8 -NoNewline
        }
        $task11Mis = Invoke-AgentTool -Root $workspacePath -Call @{
            id = 'task11-mismatch'
            function = @{ name = 'write_file'; arguments = '{"path":"task11-mismatch.txt","content":"staged-bytes","overwrite":true}' }
        } | ConvertFrom-Json
        Assert-True ($task11Mis.error -like '*Written file verification failed*') "Post-move mismatch did not fail verification: $($task11Mis.error)"
        $task11MisWrite = $script:CurrentTurnWrites[-1]
        Assert-True ([string]$task11MisWrite.rel_path -eq 'task11-mismatch.txt') 'Post-move mismatch did not record the write from that call.'
        Assert-True (([string]$task11Mis.error).Contains([string]$task11MisWrite.backup) -and -not ([string]$task11Mis.error).Contains($task11FakeBackup)) "Post-move mismatch named the wrong backup: $($task11Mis.error)"
        Assert-True ((Test-Path -LiteralPath $task11MisWrite.backup) -and ((Get-Content -LiteralPath $task11MisWrite.backup -Raw -Encoding UTF8) -ceq 'original-bytes')) 'Post-move mismatch removed or rewrote the backup from that call.'
    }
    finally {
        Remove-Item Function:\Move-Item -ErrorAction SilentlyContinue
        $script:AgentPermission = $task11MisPerm
        $script:OutputMode = $task11MisMode
        $script:CurrentTurnWrites = @($task11MisWrites)
        if (Test-Path -LiteralPath $task11MisFile) { Remove-Item -LiteralPath $task11MisFile -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $task11FakeBackup) { Remove-Item -LiteralPath $task11FakeBackup -Force -ErrorAction SilentlyContinue }
    }

    # Task 11: memory append rereads MEMORY.md after confirmation and keeps the fresh text.
    $task11MemPerm = $script:AgentPermission
    $task11MemMode = $script:OutputMode
    $task11MemState = $script:ActiveState
    $task11MemWs = Join-Path $testRoot 'task11-mem-ws'
    $task11MemFile = Join-Path $task11MemWs 'MEMORY.md'
    try {
        New-Item -ItemType Directory -Path $task11MemWs -Force | Out-Null
        Set-Content -LiteralPath $task11MemFile -Value "# Project Memory`n`n- original note`n" -Encoding UTF8 -NoNewline
        $script:AgentPermission = 'Ask'
        $script:OutputMode = 'text'
        $script:ActiveState = @{ workspace = $task11MemWs; messages = @(@{ role = 'system'; content = 'sys' }) }
        function Read-Host {
            param($Prompt)
            Set-Content -LiteralPath $task11MemFile -Value "# Project Memory`n`n- original note`n- concurrent note`n" -Encoding UTF8 -NoNewline
            return 'y'
        }
        $task11MemRes = Invoke-AgentMemory -Root $task11MemWs -Arguments @{ action = 'append'; content = 'appended note' } | ConvertFrom-Json
        $task11MemNow = Get-Content -LiteralPath $task11MemFile -Raw -Encoding UTF8
        Assert-True ($task11MemRes.success -and $task11MemNow.Contains('- original note') -and $task11MemNow.Contains('- concurrent note') -and $task11MemNow.Contains('- appended note')) "Memory append dropped the fresh file contents: $task11MemNow"
    }
    finally {
        function Read-Host {
            param($Prompt)
            $script:prompts++
            if ($script:approval -is [array]) {
                $next = $script:approval[0]
                if ($script:approval.Count -le 1) { $script:approval = '' }
                else { $script:approval = @($script:approval[1..($script:approval.Count - 1)]) }
                return $next
            }
            return $script:approval
        }
        $script:AgentPermission = $task11MemPerm
        $script:OutputMode = $task11MemMode
        $script:ActiveState = $task11MemState
        if (Test-Path -LiteralPath $task11MemWs) { Remove-Item -LiteralPath $task11MemWs -Recurse -Force -ErrorAction SilentlyContinue }
    }

    # Task 11: memory set refuses when MEMORY.md changes during confirmation.
    $task11SetPerm = $script:AgentPermission
    $task11SetMode = $script:OutputMode
    $task11SetState = $script:ActiveState
    $task11SetWs = Join-Path $testRoot 'task11-set-ws'
    $task11SetFile = Join-Path $task11SetWs 'MEMORY.md'
    try {
        New-Item -ItemType Directory -Path $task11SetWs -Force | Out-Null
        Set-Content -LiteralPath $task11SetFile -Value "# Project Memory`n`n- alpha`n" -Encoding UTF8 -NoNewline
        $script:AgentPermission = 'Ask'
        $script:OutputMode = 'text'
        $script:ActiveState = @{ workspace = $task11SetWs; messages = @(@{ role = 'system'; content = 'sys' }) }
        function Read-Host {
            param($Prompt)
            Set-Content -LiteralPath $task11SetFile -Value "# Project Memory`n`n- beta`n" -Encoding UTF8 -NoNewline
            return 'y'
        }
        $task11SetThrew = $false
        $task11SetErr = ''
        try {
            $null = Invoke-AgentMemory -Root $task11SetWs -Arguments @{ action = 'set'; content = 'gamma' }
        }
        catch {
            $task11SetThrew = $true
            $task11SetErr = [string]$_.Exception.Message
        }
        $task11SetNow = Get-Content -LiteralPath $task11SetFile -Raw -Encoding UTF8
        Assert-True ($task11SetThrew -and $task11SetNow.Contains('- beta') -and -not $task11SetNow.Contains('gamma')) "Memory set overwrote a file that changed during confirmation: $task11SetNow ($task11SetErr)"
    }
    finally {
        function Read-Host {
            param($Prompt)
            $script:prompts++
            if ($script:approval -is [array]) {
                $next = $script:approval[0]
                if ($script:approval.Count -le 1) { $script:approval = '' }
                else { $script:approval = @($script:approval[1..($script:approval.Count - 1)]) }
                return $next
            }
            return $script:approval
        }
        $script:AgentPermission = $task11SetPerm
        $script:OutputMode = $task11SetMode
        $script:ActiveState = $task11SetState
        if (Test-Path -LiteralPath $task11SetWs) { Remove-Item -LiteralPath $task11SetWs -Recurse -Force -ErrorAction SilentlyContinue }
    }

    # A direct /memory append outside the tracked turn remains on disk and in the prompt.
    $task11UndoPerm = $script:AgentPermission
    $task11UndoMode = $script:OutputMode
    $task11UndoActive = $script:ActiveState
    $task11UndoWs = Join-Path $testRoot 'task11-undo-ws'
    try {
        New-Item -ItemType Directory -Path $task11UndoWs -Force | Out-Null
        $script:AgentPermission = 'Auto'
        $script:OutputMode = 'json'
        $task11UndoBefore = Build-SystemPrompt -Root $task11UndoWs -ConfigDir ''
        $task11UndoState = @{
            workspace = $task11UndoWs
            messages = @(@{ role = 'system'; content = $task11UndoBefore })
        }
        Assert-True (-not ([string]$task11UndoBefore).Contains('undo memory note')) 'Undo fixture prompt already contained the memory note.'
        $script:ActiveState = $task11UndoState
        $task11WritesBefore = @($script:CurrentTurnWrites).Count
        $task11UndoAppend = Invoke-AgentMemory -Root $task11UndoWs -Arguments @{ action = 'append'; content = 'undo memory note'; user_initiated = $true } | ConvertFrom-Json
        Assert-True (@($script:CurrentTurnWrites).Count -eq $task11WritesBefore) 'A direct /memory change joined the agent turn.'
        $task11UndoMem = Join-Path $task11UndoWs '.shellossus/MEMORY.md'
        Assert-True ($task11UndoAppend.success -and (Test-Path -LiteralPath $task11UndoMem)) 'Undo fixture did not append workspace memory.'
        $script:task11UndoHost = @()
        function Write-Host {
            param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
            $text = ($Object | ForEach-Object { [string]$_ }) -join ' '
            $script:task11UndoHost += $text
        }
        $task11UndoStack = @(@{
            messages = @(@{ role = 'system'; content = $task11UndoBefore })
            writes = @()
        })
        $null = Invoke-ReplUndoCommand -State $task11UndoState -RootPath $task11UndoWs -UndoStack $task11UndoStack
        $task11UndoHostText = $script:task11UndoHost -join "`n"
        $task11UndoDisk = Get-Content -LiteralPath $task11UndoMem -Raw -Encoding UTF8
        $task11UndoPrompt = [string]$task11UndoState.messages[0].content
        Assert-True ($task11UndoDisk.Contains('undo memory note')) "Undo rewrote the memory file: $task11UndoDisk"
        Assert-True ($task11UndoPrompt.Contains('undo memory note')) "Undo left the system prompt without the memory still on disk: $task11UndoPrompt"
        Assert-True (($task11UndoHostText -like '*Reverted last turn*') -and ($task11UndoHostText -notlike '*memory was rolled back*')) "Undo text claimed memory was rolled back: $task11UndoHostText"

        $task11UndoState.messages[0].content = $task11UndoBefore
        $task11Rollback = Invoke-AgentTurnRollback -State $task11UndoState -Snapshot @{
            messages = @(@{ role = 'system'; content = $task11UndoBefore })
            leaf_id = ''
            tree_entries = @()
        } -Writes @()
        Assert-True ($task11Rollback.succeeded) "Automatic rollback did not succeed: $($task11Rollback.error)"
        Assert-True (([string]$task11UndoState.messages[0].content).Contains('undo memory note')) 'Automatic rollback left the system prompt without the memory still on disk.'
        Assert-True ((Get-Content -LiteralPath $task11UndoMem -Raw -Encoding UTF8).Contains('undo memory note')) 'Automatic rollback rewrote the memory file.'
    }
    finally {
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        $script:AgentPermission = $task11UndoPerm
        $script:OutputMode = $task11UndoMode
        $script:ActiveState = $task11UndoActive
        if (Test-Path -LiteralPath $task11UndoWs) { Remove-Item -LiteralPath $task11UndoWs -Recurse -Force -ErrorAction SilentlyContinue }
    }

    # Task 13: /undo after a later !cmd warns that the shell message is dropped
    # and does not claim the shell effect was reversed.
    $task13Marker = Join-Path $workspacePath 'task13-shell-effect.txt'
    if (Test-Path -LiteralPath $task13Marker) { Remove-Item -LiteralPath $task13Marker -Force }
    $task13UndoState = @{
        workspace = $workspacePath
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'before shell' },
            @{ role = 'assistant'; content = 'noted' }
        )
    }
    $task13Snap = New-AgentTurnSnapshot -State $task13UndoState
    $task13Frame = New-AgentUndoFrame -Snapshot $task13Snap -Writes @()
    $task13Bang = "!Set-Content -LiteralPath '$task13Marker' -Value kept -Encoding ascii"
    Invoke-ReplBangCommand -State $task13UndoState -InputText $task13Bang -RootPath $workspacePath -SessionFile '' -Model 'task13-model'
    Assert-True (Test-Path -LiteralPath $task13Marker) 'Undo fixture !cmd did not create the shell effect file.'
    $task13SawShell = $false
    foreach ($task13Msg in @($task13UndoState.messages)) {
        if ($task13Msg.role -eq 'user' -and $task13Msg.content -is [string] -and $task13Msg.content.StartsWith('[Shell command')) {
            $task13SawShell = $true
        }
    }
    Assert-True $task13SawShell 'Undo fixture !cmd did not append a shell message.'
    $script:task13UndoHost = @()
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $Separator, $ForegroundColor, $BackgroundColor)
        $text = ($Object | ForEach-Object { [string]$_ }) -join ' '
        $script:task13UndoHost += $text
    }
    try {
        $null = Invoke-ReplUndoCommand -State $task13UndoState -SessionFile '' -RootPath $workspacePath -Model 'task13-model' -UndoStack @($task13Frame)
        $task13UndoText = $script:task13UndoHost -join "`n"
        $task13Warns = @($script:task13UndoHost | Where-Object { $_ -like '*not undone*' })
        Assert-True ($task13Warns.Count -eq 1 -and $task13UndoText -like '*dropped*' -and $task13UndoText -like '*not undone*') "Undo after a later !cmd did not warn once that the shell message is dropped and the shell effect is not undone: $task13UndoText"
        Assert-True ($task13UndoText -notlike '*was reversed*' -and $task13UndoText -notlike '*has been undone*' -and $task13UndoText -notlike '*shell effect is undone*') "Undo claimed the shell effect was reversed: $task13UndoText"
        $task13KeptShell = $false
        foreach ($task13Msg in @($task13UndoState.messages)) {
            if ($task13Msg.role -eq 'user' -and $task13Msg.content -is [string] -and $task13Msg.content.StartsWith('[Shell command')) {
                $task13KeptShell = $true
            }
        }
        Assert-True (-not $task13KeptShell) 'Undo kept the later shell message in the transcript.'
        $task13Disk = ''
        if (Test-Path -LiteralPath $task13Marker) { $task13Disk = ([string](Get-Content -LiteralPath $task13Marker -Raw -Encoding ascii)).Trim() }
        Assert-True ($task13Disk -eq 'kept') "Undo reversed the shell effect (file contents '$task13Disk')."
    }
    finally {
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        Remove-Variable -Name task13UndoHost -Scope Script -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $task13Marker) { Remove-Item -LiteralPath $task13Marker -Force -ErrorAction SilentlyContinue }
    }
}
finally {
    Remove-TestEnvironment -Env $envData
}
