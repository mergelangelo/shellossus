$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\TestHelpers.ps1"

$envData = New-TestEnvironment
$testRoot = $envData.TestRoot
$workspacePath = $envData.Workspace

try {
    Set-Content -LiteralPath (Join-Path $workspacePath 'hello.txt') -Value 'hello' -Encoding UTF8
    $setupCfgFile = Join-Path $testRoot 'setup.env'
    Set-Content -LiteralPath $setupCfgFile -Value 'SHELLOSSUS_API_KEY=fake' -Encoding Ascii
    # Regression (Task 2): CLI -Export works offline without BaseUrl/Model/ApiKey for -Session, -Continue, and shorthand .jsonl -> .html,
    # supports both .html and .jsonl targets, does not hijack existing output .jsonl when -Session/-Continue is passed, and enforces -CurrentWorkspace.
    $expSessDir = Join-Path $testRoot 'export-sessions'
    New-Item -ItemType Directory -Path $expSessDir -Force | Out-Null
    $expSavedJsonl = Join-Path $expSessDir 'sess-export-source.jsonl'
    $expSourceState = @{
        session_id = 'sess-export-source'
        session_name = 'Offline Export Test'
        workspace = $workspacePath
        model = 'offline-saved-model'
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = 'Export question 101' },
            @{ role = 'assistant'; content = 'Export answer 202' }
        )
    }
    Save-AgentSession -SessionFile $expSavedJsonl -State $expSourceState -Workspace $workspacePath -Model 'offline-saved-model' -SessionId 'sess-export-source'
    $emptyCfgFile = Join-Path $testRoot 'empty-export.env'
    Set-Content -LiteralPath $emptyCfgFile -Value '' -Encoding Ascii -NoNewline

    $savedExpEnv = @{
        SHELLOSSUS_BASE_URL = $env:SHELLOSSUS_BASE_URL
        SHELLOSSUS_MODEL = $env:SHELLOSSUS_MODEL
        SHELLOSSUS_API_KEY = $env:SHELLOSSUS_API_KEY
    }
    $env:SHELLOSSUS_BASE_URL = $null
    $env:SHELLOSSUS_MODEL = $null
    $env:SHELLOSSUS_API_KEY = $null
    function global:Read-Host {
        param($Prompt)
        throw "Unexpected Read-Host prompt during offline -Export: $Prompt"
    }
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
    }
    try {
        # 1. -Session <saved.jsonl> -Export <out.html> without BaseUrl/Model/ApiKey produces valid HTML.
        $outSessHtml = Join-Path $testRoot 'exported-from-session.html'
        & "$PSScriptRoot\..\..\shellossus.ps1" -Workspace $workspacePath -Session $expSavedJsonl -Export $outSessHtml -ConfigPath $emptyCfgFile
        Assert-True (Test-Path -LiteralPath $outSessHtml) '-Session -Export <out.html> did not create HTML file.'
        $outSessHtmlText = Get-Content -LiteralPath $outSessHtml -Raw -Encoding UTF8
        Assert-True ($outSessHtmlText.Contains('<!DOCTYPE html>') -and $outSessHtmlText.Contains('Export question 101') -and $outSessHtmlText.Contains('Export answer 202') -and $outSessHtmlText.Contains('offline-saved-model')) "-Session -Export <out.html> content invalid: $outSessHtmlText"

        # 2. -Continue -Export <out.jsonl> without BaseUrl/Model/ApiKey produces valid JSONL (not HTML), even if <out.jsonl> already exists.
        $outContJsonl = Join-Path $testRoot 'exported-from-continue.jsonl'
        Set-Content -LiteralPath $outContJsonl -Value 'stale-placeholder' -Encoding Ascii
        & "$PSScriptRoot\..\..\shellossus.ps1" -Workspace $workspacePath -Continue -SessionDir $expSessDir -Export $outContJsonl -ConfigPath $emptyCfgFile
        Assert-True (Test-Path -LiteralPath $outContJsonl) '-Continue -Export <out.jsonl> did not write JSONL file.'
        $outContLines = @(Get-Content -LiteralPath $outContJsonl -Encoding UTF8 | Where-Object { $_.Trim() })
        Assert-True ($outContLines.Count -ge 3) "Expected at least 3 JSONL lines in exported session, got $($outContLines.Count)."
        $firstMeta = $outContLines[0] | ConvertFrom-Json -ErrorAction Stop
        $outContRaw = Get-Content -LiteralPath $outContJsonl -Raw -Encoding UTF8
        Assert-True ($firstMeta.type -eq 'session_meta' -and $firstMeta.model -eq 'offline-saved-model' -and (-not $outContRaw.Contains('<!DOCTYPE html>')) -and $outContRaw.Contains('Export answer 202')) "-Continue -Export <out.jsonl> did not produce valid JSONL export: $outContRaw"

        # 3. Shorthand -Export <existing.jsonl> converts to <existing.html> and enforces -CurrentWorkspace.
        $shorthandHtml = $expSavedJsonl -replace '\.jsonl$', '.html'
        if (Test-Path -LiteralPath $shorthandHtml) { Remove-Item -LiteralPath $shorthandHtml -Force }
        & "$PSScriptRoot\..\..\shellossus.ps1" -Workspace $workspacePath -Export $expSavedJsonl -ConfigPath $emptyCfgFile
        Assert-True (Test-Path -LiteralPath $shorthandHtml) 'Shorthand -Export <existing.jsonl> did not create <existing.html>.'
        $shorthandHtmlText = Get-Content -LiteralPath $shorthandHtml -Raw -Encoding UTF8
        Assert-True ($shorthandHtmlText.Contains('<!DOCTYPE html>') -and $shorthandHtmlText.Contains('Export answer 202')) 'Shorthand -Export <existing.jsonl> HTML content invalid.'

        $otherExportWs = Join-Path $testRoot 'other-export-ws'
        New-Item -ItemType Directory -Path $otherExportWs -Force | Out-Null
        $wrongWsThrew = $false
        try {
            & "$PSScriptRoot\..\..\shellossus.ps1" -Workspace $otherExportWs -Export $expSavedJsonl -ConfigPath $emptyCfgFile
        }
        catch {
            if ($_.Exception.Message -like '*different workspace*') { $wrongWsThrew = $true }
        }
        Assert-True $wrongWsThrew 'Shorthand -Export <existing.jsonl> did not enforce -CurrentWorkspace.'
    }
    finally {
        $env:SHELLOSSUS_BASE_URL = $savedExpEnv.SHELLOSSUS_BASE_URL
        $env:SHELLOSSUS_MODEL = $savedExpEnv.SHELLOSSUS_MODEL
        $env:SHELLOSSUS_API_KEY = $savedExpEnv.SHELLOSSUS_API_KEY
        Remove-Item Function:\global:Read-Host -ErrorAction SilentlyContinue
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
    }

    # Regression (Task 4): Single-shot -Prompt and REPL (/new and /exit) clean up .tmp undo backup files when /undo is not called.
    $bakTargetFile = Join-Path $workspacePath 'backup-cleanup-target.txt'
    Set-Content -LiteralPath $bakTargetFile -Value 'line-v0' -Encoding UTF8 -NoNewline
    $global:bakStep = 0
    $global:ssBackupPath = ''
    $global:ssBackupExistedDuringTurn = $false
    $global:replBackup1Path = ''
    $global:replBackup1ExistedDuringTurn1 = $false
    $global:replBackup1ExistedAfterNew = $true
    $global:replBackup2Path = ''
    $global:replBackup2ExistedDuringTurn2 = $false
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $global:bakStep++
        $payload = $Body | ConvertFrom-Json
        if ($global:bakStep -eq 1) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = 'bk-ss-1'; type = 'function'; function = @{ name = 'edit_file'; arguments = '{"path":"backup-cleanup-target.txt","old_text":"line-v0","new_text":"line-v1"}' } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($global:bakStep -eq 2) {
            $toolRes = $payload.messages[-1].content | ConvertFrom-Json
            $global:ssBackupPath = [string]$toolRes.backup
            if ($global:ssBackupPath -and (Test-Path -LiteralPath $global:ssBackupPath)) {
                $global:ssBackupExistedDuringTurn = $true
            }
            $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Single-shot edit complete.' } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($global:bakStep -eq 3) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = 'bk-rp-1'; type = 'function'; function = @{ name = 'edit_file'; arguments = '{"path":"backup-cleanup-target.txt","old_text":"line-v1","new_text":"line-v2"}' } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($global:bakStep -eq 4) {
            $toolRes = $payload.messages[-1].content | ConvertFrom-Json
            $global:replBackup1Path = [string]$toolRes.backup
            if ($global:replBackup1Path -and (Test-Path -LiteralPath $global:replBackup1Path)) {
                $global:replBackup1ExistedDuringTurn1 = $true
            }
            $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'REPL turn 1 edit complete.' } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($global:bakStep -eq 5) {
            $global:replBackup1ExistedAfterNew = [bool]($global:replBackup1Path -and (Test-Path -LiteralPath $global:replBackup1Path))
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(@{ id = 'bk-rp-2'; type = 'function'; function = @{ name = 'edit_file'; arguments = '{"path":"backup-cleanup-target.txt","old_text":"line-v2","new_text":"line-v3"}' } })
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        else {
            $toolRes = $payload.messages[-1].content | ConvertFrom-Json
            $global:replBackup2Path = [string]$toolRes.backup
            if ($global:replBackup2Path -and (Test-Path -LiteralPath $global:replBackup2Path)) {
                $global:replBackup2ExistedDuringTurn2 = $true
            }
            $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'REPL turn 2 edit complete.' } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
    }
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
    }
    try {
        & "$PSScriptRoot\..\..\shellossus.ps1" -Workspace $workspacePath -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -Prompt 'Edit file in single-shot mode' -Permission AutoEdit -NoSession -ConfigPath $setupCfgFile
        Assert-True ([bool]$global:ssBackupPath -and $global:ssBackupExistedDuringTurn) 'Single-shot edit_file did not create a backup temp file during the turn.'
        Assert-True (-not (Test-Path -LiteralPath $global:ssBackupPath)) "Single-shot -Prompt leaked undo backup file after exit: $($global:ssBackupPath)"

        $global:replBakQueue = @('Edit in turn 1', '/new', 'Edit in turn 2 after /new', '/exit')
        function global:Read-Host {
            param($Prompt)
            if (-not $global:replBakQueue -or $global:replBakQueue.Count -eq 0) { return '/exit' }
            $next = $global:replBakQueue[0]
            if ($global:replBakQueue.Count -eq 1) { $global:replBakQueue = @() }
            else { $global:replBakQueue = @($global:replBakQueue[1..($global:replBakQueue.Count - 1)]) }
            return $next
        }
        & "$PSScriptRoot\..\..\shellossus.ps1" -Workspace $workspacePath -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -Permission AutoEdit -NoSession -ConfigPath $setupCfgFile
        Assert-True ([bool]$global:replBackup1Path -and $global:replBackup1ExistedDuringTurn1) 'REPL turn 1 edit_file did not create a backup temp file.'
        Assert-True (-not $global:replBackup1ExistedAfterNew) "REPL /new did not clean up turn 1 undo backup file: $($global:replBackup1Path)"
        Assert-True ([bool]$global:replBackup2Path -and $global:replBackup2ExistedDuringTurn2) 'REPL turn 2 edit_file did not create a backup temp file.'
        Assert-True (-not (Test-Path -LiteralPath $global:replBackup2Path)) "REPL /exit leaked turn 2 undo backup file: $($global:replBackup2Path)"
    }
    finally {
        Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
        Remove-Item Function:\global:Read-Host -ErrorAction SilentlyContinue
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        if ($global:ssBackupPath -and (Test-Path -LiteralPath $global:ssBackupPath)) { Remove-Item -LiteralPath $global:ssBackupPath -Force -ErrorAction SilentlyContinue }
        if ($global:replBackup1Path -and (Test-Path -LiteralPath $global:replBackup1Path)) { Remove-Item -LiteralPath $global:replBackup1Path -Force -ErrorAction SilentlyContinue }
        if ($global:replBackup2Path -and (Test-Path -LiteralPath $global:replBackup2Path)) { Remove-Item -LiteralPath $global:replBackup2Path -Force -ErrorAction SilentlyContinue }
        Remove-Variable -Name bakStep, ssBackupPath, ssBackupExistedDuringTurn, replBackup1Path, replBackup1ExistedDuringTurn1, replBackup1ExistedAfterNew, replBackup2Path, replBackup2ExistedDuringTurn2, replBakQueue -Scope Global -ErrorAction SilentlyContinue
    }

    # Regression (Task 5): In REPL with -NoSession, !cmd followed by a prompt turn and /undo preserves the !cmd message,
    # keeps tree_entries and leaf_id synchronized without duplicate or orphaned entries, and /tree reflects the active branch.
    $global:bangNoSessQueue = @('!Write-Output "tree-sync"', '/status', 'Prompt after bang', '/undo', '/tree', '/exit')
    $global:bangNoSessAfterBangLeaf = ''
    $global:bangNoSessAfterBangTreeCount = -1
    $global:bangNoSessFinalState = $null
    $global:bangNoSessHostLines = @()
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Assistant reply after bang.' } }) } | ConvertTo-Json -Depth 10 -Compress
        Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
    }
    function global:Read-Host {
        param($Prompt)
        if (-not $global:bangNoSessQueue -or $global:bangNoSessQueue.Count -eq 0) { return '/exit' }
        $next = $global:bangNoSessQueue[0]
        if ($global:bangNoSessQueue.Count -eq 1) { $global:bangNoSessQueue = @() }
        else { $global:bangNoSessQueue = @($global:bangNoSessQueue[1..($global:bangNoSessQueue.Count - 1)]) }
        if ($next -eq 'Prompt after bang' -and $state) {
            $global:bangNoSessAfterBangLeaf = [string]$state.leaf_id
            $global:bangNoSessAfterBangTreeCount = @($state.tree_entries).Count
        }
        elseif ($next -eq '/exit' -and $state) {
            $global:bangNoSessFinalState = $state
        }
        return $next
    }
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
        $text = ($Object | ForEach-Object { [string]$_ }) -join ' '
        if ($text) { $global:bangNoSessHostLines += (Strip-AnsiCodes -Text $text) }
    }
    try {
        & "$PSScriptRoot\..\..\shellossus.ps1" -Workspace $workspacePath -BaseUrl 'https://example.invalid/v1' -Model 'test-model' -NoSession -ConfigPath $setupCfgFile
        Assert-True ($global:bangNoSessAfterBangLeaf -eq 'e0001' -and $global:bangNoSessAfterBangTreeCount -eq 1) "Expected !cmd under -NoSession to immediately sync tree_entries (1) and leaf_id (e0001), got count=$($global:bangNoSessAfterBangTreeCount), leaf='$($global:bangNoSessAfterBangLeaf)'."
        Assert-True ($null -ne $global:bangNoSessFinalState) 'Failed to capture final REPL state after /undo.'
        $finalNonSys = @($global:bangNoSessFinalState.messages | Where-Object { $_.role -ne 'system' })
        Assert-True ($finalNonSys.Count -eq 1 -and $finalNonSys[0].id -eq 'e0001' -and ([string]$finalNonSys[0].content).Contains('tree-sync')) 'After prompt turn and /undo, !cmd message was not preserved with id e0001 in $state.messages.'
        Assert-True ([string]$global:bangNoSessFinalState.leaf_id -eq 'e0001' -and @($global:bangNoSessFinalState.tree_entries).Count -eq 1 -and [string]$global:bangNoSessFinalState.tree_entries[0].id -eq 'e0001') "Expected 1 synchronized tree entry (e0001) and leaf_id='e0001' after /undo, got count=$(@($global:bangNoSessFinalState.tree_entries).Count), leaf_id='$($global:bangNoSessFinalState.leaf_id)'."
        $treeNodesAfterUndo = @(Get-SessionTree -State $global:bangNoSessFinalState)
        Assert-True ($treeNodesAfterUndo.Count -eq 1 -and $treeNodesAfterUndo[0].id -eq 'e0001' -and $treeNodesAfterUndo[0].active -and $treeNodesAfterUndo[0].is_leaf) '/tree state after /undo did not accurately reflect the single active !cmd branch leaf.'
        $joinedTreeHost = $global:bangNoSessHostLines -join "`n"
        Assert-True ($joinedTreeHost.Contains('[e0001] (user (root))') -and $joinedTreeHost.Contains('tree-sync') -and (-not $joinedTreeHost.Contains('Prompt after bang'))) "Rendered /tree output after /undo was not synchronized: $joinedTreeHost"
    }
    finally {
        Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
        Remove-Item Function:\global:Read-Host -ErrorAction SilentlyContinue
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        Remove-Variable -Name bangNoSessQueue, bangNoSessAfterBangLeaf, bangNoSessAfterBangTreeCount, bangNoSessFinalState, bangNoSessHostLines -Scope Global -ErrorAction SilentlyContinue
    }

    # Regression (Task 7): Scoped AGENTS.md pre-check normalizes file_path aliases, delegates outside-workspace tool calls
    # to Invoke-AgentTool (rendering TUI error cards without wrapping as 'Cannot verify scoped AGENTS.md instructions'),
    # and still reports genuine instruction-file errors with a TUI error card.
    $t7ScopedDir = Join-Path $workspacePath 'scoped-t7/sub'
    New-Item -ItemType Directory -Path $t7ScopedDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $testRoot 'outside.txt') -Value 'outside-secret' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $workspacePath 'scoped-t7/AGENTS.md') -Value 'Scoped T7 rule.' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $t7ScopedDir 'existing.txt') -Value 't7-data' -Encoding UTF8
    $script:t7HostLines = @()
    $script:t7Step = 0
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
        $text = ($Object | ForEach-Object { [string]$_ }) -join ' '
        if ($text) { $script:t7HostLines += (Strip-AnsiCodes -Text $text) }
    }
    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        $script:t7Step++
        $payload = $Body | ConvertFrom-Json
        if ($script:t7Step -eq 1) {
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(
                    @{ id = 't7-out-r'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"../outside.txt"}' } },
                    @{ id = 't7-out-w'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"path":"../outside-w.txt","content":"x"}' } }
                )
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:t7Step -eq 2) {
            $resOutR = $payload.messages[-2].content | ConvertFrom-Json
            $resOutW = $payload.messages[-1].content | ConvertFrom-Json
            Assert-True ($resOutR.error -eq 'Path is outside the workspace.' -and (-not ([string]$resOutR.error).Contains('Cannot verify scoped AGENTS.md'))) "Expected standard outside-workspace error for read_file, got: $($resOutR.error)"
            Assert-True ($resOutW.error -eq 'Path is outside the workspace.' -and (-not ([string]$resOutW.error).Contains('Cannot verify scoped AGENTS.md'))) "Expected standard outside-workspace error for write_file, got: $($resOutW.error)"
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(
                    @{ id = 't7-fp-r1'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"file_path":"scoped-t7/sub/existing.txt"}' } },
                    @{ id = 't7-fp-w1'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"file_path":"scoped-t7/sub/created.txt","content":"via-file-path"}' } }
                )
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        elseif ($script:t7Step -eq 3) {
            $resFpR1 = $payload.messages[-2].content | ConvertFrom-Json
            $resFpW1 = $payload.messages[-1].content | ConvertFrom-Json
            Assert-True ($resFpR1.status -eq 'instructions_required' -and $resFpW1.status -eq 'instructions_required' -and $resFpR1.instructions.Contains('Scoped T7 rule.')) 'file_path alias bypassed scoped AGENTS.md interception.'
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $t7ScopedDir 'created.txt'))) 'write_file with file_path wrote file before scoped instructions were acknowledged.'
            $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                content = ''
                tool_calls = @(
                    @{ id = 't7-fp-r2'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"file_path":"scoped-t7/sub/existing.txt"}' } },
                    @{ id = 't7-fp-w2'; type = 'function'; function = @{ name = 'write_file'; arguments = '{"file_path":"scoped-t7/sub/created.txt","content":"via-file-path"}' } }
                )
            } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        else {
            $resFpR2 = $payload.messages[-2].content | ConvertFrom-Json
            $resFpW2 = $payload.messages[-1].content | ConvertFrom-Json
            Assert-True (([string]$resFpR2.text).Contains('t7-data') -and $resFpW2.status -eq 'written') 'Retry with file_path alias failed after scoped instructions were delivered.'
            $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'T7 turn complete.' } }) } | ConvertTo-Json -Depth 10 -Compress
        }
        Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
    }
    $script:AgentPermission = 'AutoEdit'
    $script:OutputMode = 'text'
    try {
        $t7State = @{ messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'Run T7 checks' }) }
        Invoke-AgentTurn -State $t7State -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 6
        Assert-True ($script:t7Step -eq 4 -and (Test-Path -LiteralPath (Join-Path $t7ScopedDir 'created.txt'))) 'T7 turn did not complete all expected steps.'
        $joinedT7Host = $script:t7HostLines -join "`n"
        Assert-True ($joinedT7Host.Contains('read_file ../outside.txt') -and $joinedT7Host.Contains('write_file ../outside-w.txt') -and $joinedT7Host.Contains('Path is outside the workspace.')) "Expected TUI error cards for failed tool calls in text mode, got:`n$joinedT7Host"

        # Genuine oversized scoped AGENTS.md instruction file error still returns 'Cannot verify scoped AGENTS.md instructions' and renders error card.
        Set-Content -LiteralPath (Join-Path $workspacePath 'scoped-t7/AGENTS.md') -Value ('A' * 70000) -Encoding UTF8 -NoNewline
        $script:t7HostLines = @()
        $script:t7OversizedStep = 0
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $script:t7OversizedStep++
            $payload = $Body | ConvertFrom-Json
            if ($script:t7OversizedStep -eq 1) {
                $r = @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{
                    content = ''
                    tool_calls = @(@{ id = 't7-ov-1'; type = 'function'; function = @{ name = 'read_file'; arguments = '{"path":"scoped-t7/sub/existing.txt"}' } })
                } }) } | ConvertTo-Json -Depth 10 -Compress
            }
            else {
                $ovRes = $payload.messages[-1].content | ConvertFrom-Json
                Assert-True ($ovRes.error -like 'Cannot verify scoped AGENTS.md instructions:*Invalid or oversized instruction file*') "Expected oversized scoped AGENTS.md error, got: $($ovRes.error)"
                $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'Handled oversized instruction error.' } }) } | ConvertTo-Json -Depth 10 -Compress
            }
            Set-Content -LiteralPath $OutFile -Value $r -Encoding UTF8 -NoNewline
        }
        $t7OvState = @{ messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'Read with oversized AGENTS.md' }) }
        Invoke-AgentTurn -State $t7OvState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 4
        $joinedOvHost = $script:t7HostLines -join "`n"
        Assert-True ($joinedOvHost.Contains('read_file scoped-t7/sub/existing.txt') -and $joinedOvHost.Contains('Cannot verify scoped AGENTS.md instructions:')) "Expected TUI error card for oversized scoped AGENTS.md error, got:`n$joinedOvHost"
    }
    finally {
        $script:AgentPermission = 'Ask'
        $script:OutputMode = 'text'
        Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath (Join-Path $testRoot 'outside.txt')) {
            Remove-Item -LiteralPath (Join-Path $testRoot 'outside.txt') -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path -LiteralPath (Join-Path $workspacePath 'scoped-t7')) {
            Remove-Item -LiteralPath (Join-Path $workspacePath 'scoped-t7') -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
finally {
    Stop-AgentPersistentHttpWorker
    Remove-TestEnvironment -Env $envData
}
