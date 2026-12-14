param([switch]$ConstrainedLanguage)
. "$PSScriptRoot\..\helpers\ReliabilitySetup.ps1"
try {
    & {
        foreach ($dir in 'src','dst') {
            $folder = Join-Path $workspacePath $dir
            New-Item -ItemType Directory -Path $folder | Out-Null
            Set-AgentUtf8Content -LiteralPath (Join-Path $folder 'AGENTS.md') -Value "rules for $dir"
            Set-AgentUtf8Content -LiteralPath (Join-Path $folder 'read.txt') -Value $dir
        }
        $probe = @{ step = 0 }
        function Invoke-WebRequest {
            param($Uri,$Method,$Headers,$ContentType,$Body,$TimeoutSec,$ErrorAction,[switch]$UseBasicParsing,$OutFile)
            $probe.step++
            $calls = @(if ($probe.step -eq 1) {
                foreach ($dir in 'src','dst') {
                    $argsJson = @{ path = "$dir/read.txt" } | ConvertTo-Json -Compress
                    @{ id = $dir; type = 'function'; function = @{ name = 'read_file'; arguments = $argsJson } }
                }
            }
            else {
                @{ id = 'move'; type = 'function'; function = @{ name = 'move_file'; arguments = '{"source":"src/read.txt","destination":"dst/moved.txt"}' } }
            })
            @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{ tool_calls = $calls } }) } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $OutFile -Encoding Ascii
        }
        $state = @{ workspace = $workspacePath; messages = @(@{ role = 'user'; content = 'Move.' }) }
        $turn = @{ State = $state; Endpoint = 'https://example.invalid'; ModelId = 'test'; Root = $workspacePath; Steps = 1 }
        Invoke-AgentTurn @turn 6>$null
        Invoke-AgentTurn @turn 6>$null
        $notice = ConvertFrom-AgentJson -Json $state.messages[-1].content
        Assert-True ($notice.instructions -match '(?s)rules for src.*rules for dst' -and (Test-Path (Join-Path $workspacePath 'src/read.txt'))) 'Move skipped combined instructions'
        Invoke-AgentTurn @turn 6>$null
        Assert-True (Test-Path (Join-Path $workspacePath 'dst/moved.txt')) 'Move remained blocked after instructions'
        Invoke-AgentUndo -State @{} -UndoEntry @{ writes = $script:CurrentTurnWrites; messages = @() }
        $script:CurrentTurnWrites = @()
    }

    $a = "Instructions for files under src:`nKeep docs"
    $b = "Instructions for files under dst:`nUpdate tests"
    function New-TestNotice {
        param([string]$Text)
        return (@{ status = 'instructions_required'; instructions = $Text } | ConvertTo-Json -Compress)
    }
    $forward = "$a`n`n$b"
    $both = New-TestNotice $forward
    $single = @((New-TestNotice $a),(New-TestNotice $b))
    Assert-True (-not (Test-ScopedInstructionsDelivered $forward $single -RequireCombined)) 'Move accepted separate notices'
    Assert-True (-not (Test-ScopedInstructionsDelivered "$b`n`n$a" @($both) -RequireCombined)) 'Move accepted reverse notice'
    Assert-True (Test-ScopedInstructionsDelivered $forward @($single + $both) -RequireCombined) 'Skipped fresh ordered notice'
    $updated = New-TestNotice ($a + ' changed')
    Assert-True (-not (Test-ScopedInstructionsDelivered $forward @($updated,$both) -RequireCombined)) 'Stale combined notice reused'
    Assert-True (Test-ScopedInstructionsDelivered $a @($both)) 'Unchanged individual rule prompted twice'

    $path = Join-Path $workspacePath 'trailing-cr.txt'
    $sample = "first`r`nsecond`r`nthird"
    foreach ($old in "second`r","first`nsecond`r") {
        $prefix = if ($old.StartsWith('first')) { '' } else { "first`r`n" }
        foreach ($new in "updated`r", "updated`n", '') {
            Set-AgentUtf8Content -LiteralPath $path -Value $sample
            $values = @{ path = 'trailing-cr.txt'; old_text = $old; new_text = $new }
            $null = Invoke-AgentEditFile -Root $workspacePath -Arguments $values
            $testBackups += $script:CurrentTurnWrites[-1].backup
            $expected = $prefix + $(if ($new) { "updated`r`n" } else { '' }) + 'third'
            Assert-True ((Get-Content $path -Raw) -ceq $expected) 'Trailing CR broke a CRLF edit'
            Invoke-AgentUndo -State @{} -UndoEntry @{ writes = $script:CurrentTurnWrites; messages = @() }
            $script:CurrentTurnWrites = @()
        }
    }

    foreach ($action in 'set','append') {
        $script:CurrentTurnWrites = @()
        $params = @{ action = $action; scope = 'workspace'; content = "one`r`ntwo" }
        $null = Invoke-AgentMemory -Root $workspacePath -Arguments $params
        $target = $script:CurrentTurnWrites[0].full_path
        $created = Read-AgentEditableFile -Path $target
        Assert-True ($created.encoding -eq 'utf8NoBOM' -and $created.text.Contains("one`ntwo`n") -and -not $created.text.Contains("`r")) 'New memory mixed CRLF and LF'
        $params.action = 'append'
        $params.content = 'another'
        $null = Invoke-AgentMemory -Root $workspacePath -Arguments $params
        $testBackups += $script:CurrentTurnWrites[-1].backup
        Assert-True ((Get-Content $target -Raw).StartsWith($created.text)) 'Append changed earlier memory bytes'
        Invoke-AgentUndo -State @{} -UndoEntry @{ writes = $script:CurrentTurnWrites; messages = @() }
        $script:CurrentTurnWrites = @()
    }

    # UnicodePageBoundary: a continuation cursor must never split a UTF-16 pair.
    & {
        $pair = [string][char]0xD83D + [char]0xDE00
        foreach ($offset in 19998,19999,20000,39999) {
            $expected = ('a' * $offset) + $pair + 'end'
            Set-AgentUtf8Content -LiteralPath (Join-Path $workspacePath 'unicode.txt') -Value $expected
            $pageArgs = @{ path = 'unicode.txt'; start_char = 1 }
            $actual = ''
            do {
                $call = @{ function = @{ name = 'read_file'; arguments = ($pageArgs | ConvertTo-Json -Compress) } }
                $result = Invoke-AgentTool -Root $workspacePath -Call $call
                $wire = ConvertTo-AsciiJson -Json (@{ content = $result } | ConvertTo-Json -Compress)
                $page = ConvertFrom-AgentJson -Json (ConvertFrom-AgentJson -Json $wire).content
                $actual += $page.text
                if ($page.truncated) {
                    Assert-True ($page.next_start_line -eq 1 -and $page.next_start_char -gt $pageArgs.start_char) 'Invalid continuation'
                    $pageArgs.start_char = $page.next_start_char
                }
            } while ($page.truncated)
            Assert-True ($actual.Equals($expected, [StringComparison]::Ordinal)) "Unicode lost at offset $offset"
        }
    }

    # Fresh and changed nested rules must precede the next call on that branch.
    & {
        $lib = Join-Path $workspacePath 'rules'
        New-Item -ItemType Directory -Path $lib | Out-Null
        $rules = Join-Path $lib 'AGENTS.md'
        $target = Join-Path $lib 'out.txt'
        $state = @{ workspace = $workspacePath; messages = @(@{ role = 'system'; content = 'sys' }) }
        $mock = @{ seq = 0 }
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $mock.seq++
            $fn = @{ name = 'write_file'; arguments = (@{ path = 'rules/out.txt'; content = "step-$($mock.seq)"; overwrite = $true } | ConvertTo-Json -Compress) }
            $call = @{ id = "rules-$($mock.seq)"; type = 'function'; function = $fn }
            @{ choices = @(@{ finish_reason = 'tool_calls'; message = @{ tool_calls = @($call) } }) } |
                ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $OutFile -Encoding Ascii
        }
        try {
            foreach ($value in '', 'OLD', 'NEW', 'OLD') {
                if ($value) { Set-AgentUtf8Content -LiteralPath $rules -Value $value }
                $before = if ($value) { Get-Content -LiteralPath $target -Raw }
                $state.messages += @{ role = 'user'; content = 'Write.' }
                $turn = @{ State = $state; Endpoint = 'https://example.invalid'; ModelId = 'test'; Root = $workspacePath; Steps = 1 }
                Invoke-AgentTurn @turn
                if ($value) {
                    $notice = $state.messages[-1].content | ConvertFrom-Json
                    Assert-True ($notice.status -eq 'instructions_required' -and $notice.instructions.Contains($value)) 'New scoped rules were skipped'
                    Assert-True ((Get-Content -LiteralPath $target -Raw) -ceq $before) 'Write preceded scoped rules'
                    Invoke-AgentTurn @turn
                }
                Assert-True ((Get-Content -LiteralPath $target -Raw) -ceq "step-$($mock.seq)") 'Retry blocked after scoped rules'
            }
        }
        finally {
            Clear-AgentUndoBackups -Writes $script:CurrentTurnWrites
            $script:CurrentTurnWrites = @()
        }
    }

    # MemoryPreservesEncodingAndNewlines, including the manual and global paths.
    & {
        $root = Join-Path $workspacePath 'memory-format'
        $configDir = Join-Path $root 'config'
        New-Item -ItemType Directory -Path $configDir -Force | Out-Null
        foreach ($scope in 'global','workspace') {
            $folder = if ($scope -eq 'global') { $configDir } else { $root }
            $path = Join-Path $folder 'MEMORY.md'
            foreach ($encoding in 'Unicode','BigEndianUnicode','utf8BOM','utf8NoBOM') {
                Set-AgentEditableContent -Path $path -Text "# Project Memory`r`n- older`r`n" -Encoding $encoding
                $original = Get-AgentFileContentDigest -LiteralPath $path
                $params = @{ scope = $scope; config_dir = $configDir; action = 'append'; content = 'another' }
                $null = Invoke-AgentMemory -Root $root -Arguments $params
                $snapshot = Read-AgentEditableFile -Path $path
                Assert-True ($snapshot.encoding -eq $encoding -and $snapshot.text -ceq "# Project Memory`r`n- older`r`n- another`r`n") 'Append changed memory format'
                $params.action = 'set'
                $params.content = "first`nlast"
                $null = Invoke-AgentMemory -Root $root -Arguments $params
                $snapshot = Read-AgentEditableFile -Path $path
                Assert-True ($snapshot.encoding -eq $encoding -and $snapshot.text -ceq "first`r`nlast`r`n") 'Set changed memory format'
                Invoke-AgentUndo -State @{} -UndoEntry @{ writes = $script:CurrentTurnWrites; messages = @() }
                $script:CurrentTurnWrites = @()
                Assert-True ((Get-AgentFileContentDigest -LiteralPath $path) -ceq $original) 'Memory undo changed bytes'
            }
        }
        Set-AgentEditableContent -Path $path -Text 'memo' -Encoding 'Unicode'
        $params.content = 'z' * 131071
        $failure = ''
        try { $null = Invoke-AgentMemory -Root $root -Arguments $params } catch { $failure = $_.Exception.Message }
        Assert-True ($failure -like '*byte limit*' -and (Get-Item -LiteralPath $path).Length -eq 10) 'Memory exceeded encoded byte limit'
    }

    # Byte limit includes the original BOM and encoding, even for a tiny edit.
    & {
        $path = Join-Path $workspacePath 'size-limit.txt'
        foreach ($encoding in 'Unicode','BigEndianUnicode','utf8BOM','utf8NoBOM') {
            $count = if ($encoding -in 'Unicode','BigEndianUnicode') { 524280 } elseif ($encoding -eq 'utf8BOM') { 1048566 } else { 1048569 }
            Set-AgentEditableContent -Path $path -Text (('a' * $count) + 'target') -Encoding $encoding
            $before = Get-AgentFileContentDigest -LiteralPath $path
            $call = @{ function = @{ name = 'edit_file'; arguments = '{"path":"size-limit.txt","old_text":"target","new_text":"a little longer"}' } }
            $result = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
            Assert-True ($result.error -like '*1 MiB*' -and $script:CurrentTurnWrites.Count -eq 0) "Oversized $encoding edit accepted"
            Assert-True ((Get-AgentFileContentDigest -LiteralPath $path) -ceq $before) 'Oversized edit changed bytes'
            $call.function.arguments = '{"path":"size-limit.txt","old_text":"target","new_text":"updated"}'
            $result = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
            Assert-True ($result.status -eq 'written' -and (Get-Item -LiteralPath $path).Length -eq 1MB) 'Exactly 1 MiB must fit'
            $call.function.arguments = '{"path":"size-limit.txt","old_text":"updated","new_text":"updated!"}'
            $result = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
            Assert-True ($result.error -like '*1 MiB*') 'One additional character exceeded byte limit'
            Invoke-AgentUndo -State @{} -UndoEntry @{ writes = $script:CurrentTurnWrites; messages = @() }
            $script:CurrentTurnWrites = @()
        }
        Set-AgentEditableContent -Path $path -Text 'short' -Encoding 'Unicode'
        $overwrite = @{ path = 'size-limit.txt'; content = ('z' * 524288); overwrite = $true } | ConvertTo-Json -Compress
        $result = Invoke-AgentTool -Root $workspacePath -Call @{ function = @{ name = 'write_file'; arguments = $overwrite } } | ConvertFrom-Json
        Assert-True ($result.error -like '*1 MiB*' -and (Get-Item -LiteralPath $path).Length -eq 12) 'UTF-16 overwrite ignored BOM'
    }

    # Leading LF in model text must not match only the LF half of a CRLF.
    & {
        $path = Join-Path $workspacePath 'leading-lf.txt'
        foreach ($nl in @("`r`n", "`n")) {
            foreach ($replacement in @("`nupdated", '')) {
                Set-AgentUtf8Content -LiteralPath $path -Value "first$($nl)second$($nl)third$nl"
                $hash = Get-AgentFileContentDigest -LiteralPath $path
                $edits = @(@{ old_text = "`nsecond"; new_text = $replacement }, @{ old_text = 'third'; new_text = 'last' })
                $result = Invoke-AgentEditFile -Root $workspacePath -Arguments @{ path = 'leading-lf.txt'; edits = $edits } | ConvertFrom-Json
                $expected = if ($replacement) { "first$($nl)updated$($nl)last$nl" } else { "first$($nl)last$nl" }
                Assert-True ($result.status -eq 'written' -and (Get-Content -LiteralPath $path -Raw) -ceq $expected) 'Unexpected CR after leading LF edit'
                Invoke-AgentUndo -State @{} -UndoEntry @{ writes = $script:CurrentTurnWrites; messages = @() }
                $script:CurrentTurnWrites = @()
                Assert-True ((Get-AgentFileContentDigest -LiteralPath $path) -ceq $hash) 'Undo changed original line endings'
            }
        }
        $ambiguous = $false
        try { $null = Find-EditMatch -Content "a`r`nb`r`nb" -OldText "`nb" }
        catch { $ambiguous = $_.Exception.Message -like '*more than once*' }
        Assert-True $ambiguous 'Ambiguous line break edit accepted'
    }

    # MoveFailureAfterDestinationReplace: a failed remove must not commit an overwrite.
    & {
        $moveRoot = Join-Path $workspacePath 'failed-move'
        New-Item -ItemType Directory -Path $moveRoot | Out-Null
        $probe = @{ src = (Join-Path $moveRoot 'src.txt'); dst = (Join-Path $moveRoot 'dst.txt') }
        function Remove-Item {
            [CmdletBinding()]
            param([string]$LiteralPath, [switch]$Force, [switch]$Recurse)
            if ($LiteralPath -eq $probe.src) {
                if ($probe.conflict) { Set-AgentUtf8Content -LiteralPath $probe.dst -Value 'MANUAL' }
                throw 'Simulated source removal failure'
            }
            Microsoft.PowerShell.Management\Remove-Item @PSBoundParameters
        }
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $payload = $Body | ConvertFrom-Json
            $fn = if ($probe.delegate -and $payload.messages[-1].content -eq 'Move.') {
                @{ name = 'run_agent'; arguments = '{"prompt":"Move child."}' }
            }
            elseif ($payload.messages[-1].role -eq 'user') {
                @{ name = 'move_file'; arguments = (@{ source = 'src.txt'; destination = $probe.target; overwrite = $true } | ConvertTo-Json -Compress) }
            }
            $choice = if ($fn) {
                @{ finish_reason = 'tool_calls'; message = @{ tool_calls = @(@{ id = 'move'; type = 'function'; function = $fn }) } }
            }
            else { @{ finish_reason = 'stop'; message = @{ content = 'Done.' } } }
            @{ choices = @($choice) } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $OutFile -Encoding Ascii
        }
        function Write-Host {
            param($Object)
            $event = [string]$Object | ConvertFrom-Json
            if ($event.type -eq 'turn_end') { $probe.ends += $event }
            if ($event.type -eq 'tool_execution_end') { $probe.result = $event.result | ConvertFrom-Json }
        }
        foreach ($variant in 'overwrite','create','conflict','child') {
            $probe.target = if ($variant -eq 'create') { 'nested/out.txt' } else { 'dst.txt' }
            $probe.ends = @()
            $probe.conflict = $variant -in @('conflict','child')
            $probe.delegate = $variant -eq 'child'
            Set-AgentUtf8Content -LiteralPath $probe.src -Value 'SOURCE'
            Set-AgentUtf8Content -LiteralPath $probe.dst -Value 'DESTINATION'
            $failed = $false
            try {
                & "$PSScriptRoot\..\..\shellossus.ps1" -Workspace $moveRoot -ConfigPath $script:AgentConfigPath -NoSession -Mode json -Permission AutoEdit -BaseUrl 'http://127.0.0.1/v1' -Model 'test' -Prompt 'Move.'
            }
            catch { $failed = $true }
            Assert-True ($probe.ends.Count -eq 1 -and (Get-Content -LiteralPath $probe.src -Raw) -ceq 'SOURCE') "Move lost source or final status ($variant)"
            $end = $probe.ends[0]
            $dst = Get-Content -LiteralPath $probe.dst -Raw
            if ($probe.conflict) {
                Assert-True ($failed -and $dst -ceq 'MANUAL' -and $end.status -eq 'error' -and $end.recovery_manifest) "Move lost manual changes or recovery info ($variant)"
                $manifest = Get-Content -LiteralPath $end.recovery_manifest -Raw | ConvertFrom-Json
                $backup = $manifest.operations[0].backup
                Assert-True ((Get-Content -LiteralPath $backup -Raw) -ceq 'DESTINATION') 'Recovery backup missing'
                foreach ($op in $manifest.operations) {
                    if ($op.backup) { Microsoft.PowerShell.Management\Remove-Item -LiteralPath $op.backup -Force }
                }
            }
            else {
                Assert-True ($probe.result.error -like '*source removal failure*' -and -not $failed) 'Move did not return recoverable error'
                Assert-True ($dst -ceq 'DESTINATION' -and -not (Test-Path -LiteralPath (Join-Path $moveRoot 'nested'))) 'Failed move left destination changed'
            }
        }
    }
}
finally {
    . "$PSScriptRoot\..\helpers\ReliabilityCleanup.ps1"
}
