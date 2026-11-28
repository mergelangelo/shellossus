$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\TestHelpers.ps1"

$tableLines = @(Format-MarkdownTable -Lines @('| Col | Val |', '|---|---|', '| a | **bold** |') -Indent '')
$plainTable = @($tableLines | ForEach-Object { $_ -replace '\x1b\[[0-9;]*m', '' })
Assert-True ($plainTable[0] -eq '| Col | Val  |') 'Table header alignment failed.'
Assert-True ($plainTable[1] -eq '|-----+------|') 'Table separator alignment failed.'
Assert-True ($plainTable[2] -eq '| a   | bold |') 'Table cell markdown stripping or padding failed.'

$inlineOut = Format-MarkdownInline -Text 'Hello **world** and `SELECT *`'
Assert-True ($inlineOut.Contains('38;2;231;138;78') -and (-not $inlineOut.Contains('**')) -and (-not $inlineOut.Contains('`'))) 'Gruvbox Material inline markdown formatting failed.'

Write-AgentReasoning -Text "Step 1`nStep 2`nStep 3`nStep 4"
Write-AgentReply -Content "# Title`n## Subtitle`n> quote`n- **item** with ``code```n| A | B |`n|---|---|`n| 1 | 2 |`n``````sql`nSELECT 1;`n``````"

# TUI primitives: token formatting, context gauge, git branch detection without git binary, status bar, unified diff, tool cards, multiline input, and selector.
Assert-True ((Format-TokenCount -Tokens 850) -eq '850') 'Format-TokenCount <1000 failed.'
Assert-True ((Format-TokenCount -Tokens 14250) -eq '14.3k') 'Format-TokenCount thousands failed.'

# Locale-independent seconds formatting (dot decimal even under comma-decimal locales like ru-RU).
$savedCulture = [System.Threading.Thread]::CurrentThread.CurrentCulture
try {
    try { [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('ru-RU') } catch {}
    Assert-True ((Format-AgentSeconds -Seconds 0.3) -ceq '0.3s') "Format-AgentSeconds failed for 0.3: $(Format-AgentSeconds -Seconds 0.3)"
    Assert-True ((Format-AgentSeconds -Seconds 1.26) -ceq '1.3s') "Format-AgentSeconds failed for 1.26: $(Format-AgentSeconds -Seconds 1.26)"
    Assert-True ((Format-AgentSeconds -Seconds 0) -ceq '0.0s') "Format-AgentSeconds failed for 0: $(Format-AgentSeconds -Seconds 0)"
    Assert-True ((Format-AgentSeconds -Seconds -2.5) -ceq '0.0s') "Format-AgentSeconds failed for negative input: $(Format-AgentSeconds -Seconds -2.5)"
}
finally {
    [System.Threading.Thread]::CurrentThread.CurrentCulture = $savedCulture
}

$gauge = Format-ContextGauge -Chars 30000 -MaxChars 60000 -Width 10
$plainGauge = Strip-AnsiCodes -Text $gauge
Assert-True ($plainGauge.Contains('50%') -and $plainGauge.Contains('7.5k/15.0k')) "Format-ContextGauge output unexpected: $plainGauge"

$envData = New-TestEnvironment
try {
    $ws = $envData.Workspace
    Assert-True ((Get-GitBranchLabel -Root $ws) -eq '') 'Expected empty git branch when .git does not exist.'
    $gitDir = Join-Path $ws '.git'
    New-Item -ItemType Directory -Path $gitDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $gitDir 'HEAD') -Value "ref: refs/heads/feat/inline-tui`n" -Encoding UTF8 -NoNewline
    Assert-True ((Get-GitBranchLabel -Root $ws) -eq 'feat/inline-tui') 'Get-GitBranchLabel failed to parse ref.'
    Set-Content -LiteralPath (Join-Path $gitDir 'HEAD') -Value "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4`n" -Encoding UTF8 -NoNewline
    Assert-True ((Get-GitBranchLabel -Root $ws) -eq 'a1b2c3d') 'Get-GitBranchLabel failed to format detached HEAD hash.'

    $statusState = @{
        session_id = 'sess-tui-1'
        session_name = 'demo'
        workspace = $ws
        model = 'glm-5'
        messages = @(
            @{ role = 'system'; content = 'sys' },
            @{ role = 'user'; content = ('a' * 4000) }
        )
        todos = @(
            @{ content = 'Task A'; status = 'completed' },
            @{ content = 'Task B'; status = 'in_progress' }
        )
        usage_input_tokens = 1200
        usage_output_tokens = 350
    }
    $script:AgentPermission = 'AutoEdit'
    $script:ReasoningEffort = 'high'
    $barLines = @(Format-TuiStatusBar -State $statusState -Root $ws -Model 'glm-5' -UndoCount 2 -Width 90)
    $plainBar = ($barLines | ForEach-Object { Strip-AnsiCodes -Text $_ }) -join "`n"
    Assert-True ($barLines.Count -ge 2 -and $plainBar.Contains('glm-5') -and $plainBar.Contains('AutoEdit') -and $plainBar.Contains('a1b2c3d') -and $plainBar.Contains('undo:2') -and $plainBar.Contains('todo:1/2')) "Format-TuiStatusBar missing expected segments: $plainBar"
    $script:AgentPermission = 'Ask'
    $script:ReasoningEffort = ''

    $todoCard = @(Format-TodoCard -Todos @(@{ content = 'Task 1'; status = 'completed' }, @{ content = 'Task 2'; status = 'in_progress' }, @{ content = 'Task 3'; status = 'pending' }))
    $plainTodo = ($todoCard | ForEach-Object { Strip-AnsiCodes -Text $_ }) -join "`n"
    Assert-True ($plainTodo.Contains('TODO') -and $plainTodo.Contains('1/3 completed') -and $plainTodo.Contains('[x] Task 1') -and $plainTodo.Contains('[>] Task 2') -and $plainTodo.Contains('[ ] Task 3')) "Format-TodoCard output unexpected: $plainTodo"
    Assert-True ($todoCard[0].Contains($script:Gm.BoldAqua)) 'Format-TodoCard header missing BoldAqua color sequence.'

    $diffCard = @(Format-UnifiedDiff -Path 'src/App.ps1' -ToolName 'edit_file' -Before "line1`nold_a`nold_b`nline4" -After "line1`nnew_a`nline4" -ContextLines 1)
    $plainDiff = ($diffCard | ForEach-Object { Strip-AnsiCodes -Text $_ }) -join "`n"
    Assert-True ($plainDiff.Contains('src/App.ps1') -and $plainDiff.Contains('+1 -2') -and $plainDiff.Contains('- old_a') -and $plainDiff.Contains('+ new_a')) "Format-UnifiedDiff output unexpected: $plainDiff"

    # Regression (Item 9): Format-UnifiedDiff splits distant batch edits into separate hunks instead of collapsing the unchanged middle.
    $batchBeforeLines = @(1..20 | ForEach-Object { ('line{0:D2}' -f $_) })
    $batchAfterLines = @($batchBeforeLines)
    $batchAfterLines[1] = 'line02_updated'
    $batchAfterLines[18] = 'line19_updated'
    $batchDiffCard = @(Format-UnifiedDiff -Path 'src/Batch.ps1' -ToolName 'edit_file' -Before ($batchBeforeLines -join "`n") -After ($batchAfterLines -join "`n") -ContextLines 2)
    $plainBatchDiff = ($batchDiffCard | ForEach-Object { Strip-AnsiCodes -Text $_ }) -join "`n"
    $hunkMatches = [regex]::Matches($plainBatchDiff, '@@ -')
    Assert-True ($plainBatchDiff.Contains('+2 -2') -and $plainBatchDiff.Contains('- line02') -and $plainBatchDiff.Contains('+ line02_updated') -and $plainBatchDiff.Contains('- line19') -and $plainBatchDiff.Contains('+ line19_updated') -and (-not $plainBatchDiff.Contains('line10')) -and ($hunkMatches.Count -eq 2)) "Format-UnifiedDiff failed to separate distant edits into hunks: $plainBatchDiff"

    $bigAfterText = (1..120 | ForEach-Object { "line$_" }) -join "`n"
    $bigDiffOut = @(Write-UnifiedDiffCard -Path 'src/Big.ps1' -ToolName 'write_file' -Before $null -After $bigAfterText -ContextLines 2 -MaxLines 500 6>&1)
    $plainBigDiff = ($bigDiffOut | ForEach-Object { Strip-AnsiCodes -Text ([string]$_) }) -join "`n"
    Assert-True ($plainBigDiff.Contains('line120') -and (-not $plainBigDiff.Contains('more lines')) -and (-not $plainBigDiff.Contains('more changed lines'))) "Write-UnifiedDiffCard failed to forward -ContextLines and -MaxLines: $plainBigDiff"

    $cardLines = @(Format-ToolCallCard -Name 'read_file' -Target 'src/Theme.ps1' -Detail 'lines 1-50' -Status 'ok' -Summary '50 lines (1.8k chars)' -ElapsedMs 12)
    $plainCard = ($cardLines | ForEach-Object { Strip-AnsiCodes -Text $_ }) -join "`n"
    Assert-True ($plainCard.Contains('read_file') -and $plainCard.Contains('src/Theme.ps1') -and $plainCard.Contains('50 lines') -and $plainCard.Contains('12ms')) "Format-ToolCallCard output unexpected: $plainCard"

    # Multiline input helper: single line, backslash continuation, and """ block.
    $script:mlQueue = @('single line prompt')
    function Read-Host {
        param($Prompt)
        $next = $script:mlQueue[0]
        if ($script:mlQueue.Count -eq 1) { $script:mlQueue = @() }
        else { $script:mlQueue = @($script:mlQueue[1..($script:mlQueue.Count - 1)]) }
        return $next
    }
    Assert-True ((Read-TuiMultilineInput) -eq 'single line prompt') 'Single line Read-TuiMultilineInput failed.'
    $script:mlQueue = @('SELECT * \', 'FROM users \', 'WHERE active = 1')
    Assert-True ((Read-TuiMultilineInput) -eq "SELECT * `nFROM users `nWHERE active = 1") 'Backslash continuation Read-TuiMultilineInput failed.'
    $script:mlQueue = @('"""first line', 'second line', 'third line"""')
    Assert-True ((Read-TuiMultilineInput) -eq "first line`nsecond line`nthird line") 'Triple-quote fenced Read-TuiMultilineInput failed.'
    $script:mlQueue = @('"""', 'alpha', 'beta', '"""   ')
    Assert-True ((Read-TuiMultilineInput) -eq "alpha`nbeta") 'Standalone closing fence with trailing spaces should not append empty line.'
    $script:mlQueue = @('<<<inline fenced>>>   ')
    Assert-True ((Read-TuiMultilineInput) -eq 'inline fenced') 'Inline closing fence with trailing spaces failed.'
    $script:mlQueue = @('```', 'line one', 'line two', '```')
    Assert-True ((Read-TuiMultilineInput) -eq "line one`nline two") 'Triple-backtick fenced Read-TuiMultilineInput failed.'
    $script:mlQueue = @('```powershell', 'Get-ChildItem', '```')
    Assert-True ((Read-TuiMultilineInput) -eq 'Get-ChildItem') 'Triple-backtick fenced Read-TuiMultilineInput with language tag failed.'
    $script:mlQueue = @('```inline backtick```')
    Assert-True ((Read-TuiMultilineInput) -eq 'inline backtick') 'Inline triple-backtick fenced Read-TuiMultilineInput failed.'
    $script:mlQueue = @($null)
    Assert-True ($null -eq (Read-TuiMultilineInput)) 'Read-TuiMultilineInput should return $null on EOF.'

    # Interactive selector helper: numbered pick, unambiguous prefix match, ambiguous prefix rejection, and Enter cancel.
    $items = @(
        @{ label = 'ReadOnly'; description = 'Safe inspection'; value = 'ReadOnly'; active = $false },
        @{ label = 'Ask'; description = 'Confirm writes and commands'; value = 'Ask'; active = $true },
        @{ label = 'AutoEdit'; description = 'Auto-approve file edits'; value = 'AutoEdit'; active = $false },
        @{ label = 'Auto'; description = 'Auto-approve edits and commands'; value = 'Auto'; active = $false }
    )
    $script:mlQueue = @('3')
    $picked = Invoke-TuiSelector -Title 'Select Permission' -Items $items
    Assert-True ($picked -eq 'AutoEdit') "Invoke-TuiSelector expected AutoEdit for input 3, got $picked"
    $script:mlQueue = @('read')
    $prefixReadPicked = Invoke-TuiSelector -Title 'Select Permission' -Items $items
    Assert-True ($prefixReadPicked -eq 'ReadOnly') "Invoke-TuiSelector expected ReadOnly for unambiguous prefix 'read', got $prefixReadPicked"
    $script:mlQueue = @('autoed')
    $prefixAutoEdPicked = Invoke-TuiSelector -Title 'Select Permission' -Items $items
    Assert-True ($prefixAutoEdPicked -eq 'AutoEdit') "Invoke-TuiSelector expected AutoEdit for unambiguous prefix 'autoed', got $prefixAutoEdPicked"
    $script:mlQueue = @('auto')
    $exactAutoPicked = Invoke-TuiSelector -Title 'Select Permission' -Items $items
    Assert-True ($exactAutoPicked -eq 'Auto') "Invoke-TuiSelector expected exact match Auto for 'auto', got $exactAutoPicked"
    $ambiguousItems = @(
        @{ label = 'AutoEdit'; description = 'Auto-approve file edits'; value = 'AutoEdit'; active = $false },
        @{ label = 'AutoRun'; description = 'Auto-approve commands'; value = 'AutoRun'; active = $false }
    )
    $script:mlQueue = @('auto')
    $ambiguousPicked = Invoke-TuiSelector -Title 'Select Mode' -Items $ambiguousItems
    Assert-True ($null -eq $ambiguousPicked) "Invoke-TuiSelector expected `$null for ambiguous prefix 'auto', got $ambiguousPicked"
    $script:mlQueue = @('Custom choice')
    $customPicked = Invoke-TuiSelector -Title 'Select Permission' -Items $items -AllowFreeText
    Assert-True ($customPicked -eq 'Custom choice') 'Invoke-TuiSelector -AllowFreeText failed.'
    $script:mlQueue = @('99999999999999999999')
    $largeNumPicked = Invoke-TuiSelector -Title 'Select Permission' -Items $items -AllowFreeText
    Assert-True ($largeNumPicked -eq '99999999999999999999') 'Invoke-TuiSelector -AllowFreeText overflowed on large numeric string.'
    $esc = [string][char]27
    $injected = $esc + ']52;fixture' + [char]7 + "`r`n" + [char]0x202e
    $selected = @{ value = $null }
    function Invoke-DirtySelector {
        $selected.value = Invoke-TuiSelector -Title "Title $injected" -Items @(@{
            label = "Label $injected"; description = "Description $injected"; value = $injected
        }) -PromptText "Prompt $injected"
    }
    $script:mlQueue = @('1')
    $menuText = @(Invoke-DirtySelector 6>&1 | ForEach-Object { [string]$_ }) -join "`n"
    Assert-True ($selected.value -ceq $injected -and $menuText.Contains($script:Gm.BoldOrange)) 'Selector lost the original value or theme codes.'
    $unsafeBar = @(Format-TuiStatusBar -State @{ session_name = "Session $injected" } -Root $ws -Model "Model $injected" -Width 120)
    $unsafeDiff = @(Format-UnifiedDiff -Path "Path $injected" -Before 'one' -After 'two')
    $unsafeTool = @(Format-ToolCallCard -Name "Tool $injected" -Summary "Summary $injected")
    $titleText = @(Write-TuiPromptFrame -State $statusState -Root $ws -Model "Model $injected" 6>&1 | ForEach-Object { [string]$_ }) -join "`n"
    Assert-True ($titleText.Contains($esc + ']0;')) 'Prompt frame lost its application-owned title sequence.'
    foreach ($rendered in @($menuText, $titleText) + $unsafeBar + $unsafeDiff + $unsafeTool) {
        Assert-True (-not $rendered.Contains($esc + ']52;') -and -not $rendered.Contains([string][char]0x202e) -and -not $rendered.Contains("`r")) 'Untrusted control characters reached a terminal renderer.'
    }
    $script:mlQueue = @('')
    $cancelled = Invoke-TuiSelector -Title 'Select Permission' -Items $items
    Assert-True ($null -eq $cancelled) 'Invoke-TuiSelector should return $null on empty input.'
    $savedModeForInput = $script:OutputMode
    try {
        $script:OutputMode = 'json'
        $script:mlQueue = @('1')
        Assert-True ($null -eq (Invoke-TuiSelector -Title 'Select Permission' -Items $items)) 'Invoke-TuiSelector must return $null in json mode without reading input.'
        Assert-True ((Read-TuiConfirmation -PromptText 'prompt: ' -ActionType 'write') -eq 'n') 'Read-TuiConfirmation must return n in json mode without reading input.'
        Assert-True ($script:mlQueue.Count -eq 1) 'JSON mode input helpers must not consume Read-Host queue.'
    }
    finally {
        $script:OutputMode = $savedModeForInput
    }

    $planCard = @(Format-PlanReviewCard -Question 'Review migration plan' -Plan "# Plan`n1. Step A`n2. Step B")
    $plainPlan = ($planCard | ForEach-Object { Strip-AnsiCodes -Text $_ }) -join "`n"
    Assert-True ($plainPlan.Contains('PLAN REVIEW') -and $plainPlan.Contains('Review migration plan') -and $plainPlan.Contains('Step A')) 'Format-PlanReviewCard failed.'

    $memCard = @(Format-MemoryCard -Scope 'workspace' -Action 'append' -Content '+ Invariant note')
    $plainMem = ($memCard | ForEach-Object { Strip-AnsiCodes -Text $_ }) -join "`n"
    Assert-True ($plainMem.Contains('MEMORY (WORKSPACE)') -and $plainMem.Contains('+ Invariant note')) 'Format-MemoryCard failed.'
    Assert-True ($memCard[0].Contains($script:Gm.BoldPurple)) 'Format-MemoryCard header missing BoldPurple color sequence.'

    # Regression (Item 10): All TUI boxed cards have aligned right walls on every line and fit Get-TerminalWidth without overflowing.
    $expectedTermW = Get-TerminalWidth
    Ensure-SessionTree -State $statusState
    $statusCardAligned = @(Format-TuiStatusCard -State $statusState -Model 'glm-5' -MaxSteps 50 -SessionFile 'test.jsonl' -UndoCount 2)
    $treeCardAligned = @(Format-TuiTreeCard -State $statusState)
    $helpCardAligned = @(Format-TuiHelpCard)
    foreach ($cardEntry in @(
        @{ name = 'Format-TodoCard'; lines = $todoCard },
        @{ name = 'Format-PlanReviewCard'; lines = $planCard },
        @{ name = 'Format-MemoryCard'; lines = $memCard },
        @{ name = 'Format-UnifiedDiff'; lines = $batchDiffCard },
        @{ name = 'Format-TuiStatusCard'; lines = $statusCardAligned },
        @{ name = 'Format-TuiTreeCard'; lines = $treeCardAligned },
        @{ name = 'Format-TuiHelpCard'; lines = $helpCardAligned }
    )) {
        $cLines = @($cardEntry.lines)
        Assert-True ($cLines.Count -ge 3) "$($cardEntry.name) should have at least 3 lines."
        $firstPlain = Strip-AnsiCodes -Text $cLines[0]
        $expectedW = $firstPlain.Length
        Assert-True ($expectedW -eq $expectedTermW) "$($cardEntry.name) width ($expectedW) did not match terminal width ($expectedTermW)."
        Assert-True ($firstPlain.EndsWith($script:Box.TR)) "$($cardEntry.name) top border does not end with TR corner."
        $lastPlain = Strip-AnsiCodes -Text $cLines[$cLines.Count - 1]
        Assert-True ($lastPlain.Length -eq $expectedW -and $lastPlain.EndsWith($script:Box.BR)) "$($cardEntry.name) bottom border misaligned."
        for ($rIdx = 1; $rIdx -lt ($cLines.Count - 1); $rIdx++) {
            $rowPlain = Strip-AnsiCodes -Text $cLines[$rIdx]
            Assert-True ($rowPlain.Length -eq $expectedW -and $rowPlain.EndsWith($script:Box.V)) "$($cardEntry.name) row $rIdx right border misaligned (len=$($rowPlain.Length), expected=$expectedW): $rowPlain"
        }
    }

    foreach ($testW in @(60, 140)) {
        $longLine = $script:Gm.Aqua + ('word12345 ' * 15).Trim() + $script:Gm.Reset
        $resizedBox = @(Format-TuiCardBox -Header ' Test Card ' -BodyLines @($longLine) -Width $testW)
        Assert-True ($resizedBox.Count -ge 3) "Format-TuiCardBox failed at width $testW."
        foreach ($rbLn in $resizedBox) {
            $rbPlain = Strip-AnsiCodes -Text $rbLn
            Assert-True ($rbPlain.Length -eq $testW) "Format-TuiCardBox line length ($($rbPlain.Length)) did not match width $testW."
        }
        $resizedBar = @(Format-TuiStatusBar -State $statusState -Root $ws -Model 'glm-5' -UndoCount 2 -Width $testW)
        foreach ($sbLn in $resizedBar) {
            $sbPlain = Strip-AnsiCodes -Text $sbLn
            Assert-True ($sbPlain.Length -eq $testW) "Format-TuiStatusBar line length ($($sbPlain.Length)) did not match width $testW."
        }
    }

    # Read-TuiConfirmation tests via mock Read-Host
    $script:mlQueue = @('y')
    Assert-True ((Read-TuiConfirmation -PromptText 'prompt: ' -ActionType 'write') -eq 'y') 'Read-TuiConfirmation y failed.'
    $script:mlQueue = @('yes')
    Assert-True ((Read-TuiConfirmation -PromptText 'prompt: ' -ActionType 'write') -eq 'y') 'Read-TuiConfirmation yes failed.'
    $script:mlQueue = @('WRITE')
    Assert-True ((Read-TuiConfirmation -PromptText 'prompt: ' -ActionType 'write') -eq 'y') 'Read-TuiConfirmation WRITE failed.'
    $script:mlQueue = @('WRITE')
    Assert-True ((Read-TuiConfirmation -PromptText 'prompt: ' -ActionType 'run') -ne 'y') 'Read-TuiConfirmation WRITE must not approve run.'
    $script:mlQueue = @('RUN')
    Assert-True ((Read-TuiConfirmation -PromptText 'prompt: ' -ActionType 'run') -eq 'y') 'Read-TuiConfirmation RUN failed.'
    $script:mlQueue = @('RUN')
    Assert-True ((Read-TuiConfirmation -PromptText 'prompt: ' -ActionType 'write') -ne 'y') 'Read-TuiConfirmation RUN must not approve write.'
    $script:mlQueue = @('a')
    Assert-True ((Read-TuiConfirmation -PromptText 'prompt: ' -ActionType 'write') -eq 'a') 'Read-TuiConfirmation a failed.'
    $script:mlQueue = @('d')
    Assert-True ((Read-TuiConfirmation -PromptText 'prompt: ' -AllowDiff -ActionType 'write') -eq 'd') 'Read-TuiConfirmation d failed.'
    $script:mlQueue = @('n')
    Assert-True ((Read-TuiConfirmation -PromptText 'prompt: ' -ActionType 'write') -eq 'n') 'Read-TuiConfirmation n failed.'
    $script:mlQueue = @('')
    Assert-True ((Read-TuiConfirmation -PromptText 'prompt: ' -ActionType 'write') -eq 'n') 'Read-TuiConfirmation empty cancel failed.'

    # The approved 10x8 Shellossus #6 artwork is retained in full (20x8) and compact (10x4) renderings.
    $compactMascot = @(Get-TuiMascotLines -Mode 'compact')
    Assert-True ($compactMascot.Count -eq 4) 'Compact mascot must have 4 lines.'
    foreach ($line in $compactMascot) {
        Assert-True ((Strip-AnsiCodes -Text $line).Length -eq 10) 'Compact mascot line width must be 10 chars.'
    }
    $eyeFg = "$script:Esc[38;2;247;211;138m"
    $cheekBg = "$script:Esc[48;2;181;124;114m"
    $handShadeFg = "$script:Esc[38;2;31;31;31m"
    $shadowBg = "$script:Esc[48;2;121;94;69m"
    Assert-True (([regex]::Matches($compactMascot[2], [regex]::Escape($eyeFg))).Count -eq 2) 'Compact mascot must show both light eyes.'
    Assert-True (([regex]::Matches($compactMascot[2], [regex]::Escape($cheekBg))).Count -eq 2) 'Compact mascot must show both muted cheeks.'
    Assert-True (([regex]::Matches($compactMascot[3], [regex]::Escape($handShadeFg))).Count -eq 2) 'Compact mascot must show soft gray hand shading.'
    Assert-True (([regex]::Matches($compactMascot[3], [regex]::Escape($shadowBg))).Count -eq 8) 'Compact mascot must show the bottom shadow row.'

    $fullMascot = @(Get-TuiMascotLines -Mode 'full')
    Assert-True ($fullMascot.Count -eq 8) 'Full mascot must have 8 lines.'
    $expectedPixels = @(
        '...ssss...',
        '.shhhhhhs.',
        '.shcaachs.',
        'shc####chs',
        'sc#p##p#cs',
        'scq####qcs',
        's#ghhhhg#s',
        '.dddddddd.'
    )
    $expectedColors = @{
        '.' = $script:Gm.Reset
        's' = "$script:Esc[48;2;159;123;85m"
        'h' = "$script:Esc[48;2;193;154;108m"
        'd' = "$script:Esc[48;2;121;94;69m"
        '#' = "$script:Esc[48;2;18;18;18m"
        'p' = "$script:Esc[48;2;247;211;138m"
        'q' = "$script:Esc[48;2;181;124;114m"
        'c' = "$script:Esc[48;2;92;70;54m"
        'a' = "$script:Esc[48;2;38;37;34m"
        'g' = "$script:Esc[48;2;31;31;31m"
    }
    for ($y = 0; $y -lt 8; $y++) {
        Assert-True ((Strip-AnsiCodes -Text $fullMascot[$y]).Length -eq 20) 'Full mascot line width must be 20 chars.'
        $pixels = [regex]::Matches($fullMascot[$y], '\x1b\[(?:0|48;2;[0-9;]+)m  ')
        Assert-True ($pixels.Count -eq 10) "Full mascot row $y must have 10 colored cells."
        for ($x = 0; $x -lt 10; $x++) {
            $expectedColor = $expectedColors[[string]$expectedPixels[$y][$x]]
            Assert-True ($pixels[$x].Value -ceq ($expectedColor + '  ')) "Full mascot pixel $x,$y differs from the approved design."
        }
    }

    Write-TuiMascotCard -Mode 'compact'
    Write-TuiMascotCard -Mode 'full'
    $savedOutputMode = $script:OutputMode
    try {
        $script:OutputMode = 'json'
        $jsonCard = @(Write-TuiMascotCard -Mode 'full' 6>&1)
        Assert-True ($jsonCard.Count -eq 0) 'Mascot card must not emit text in JSON mode.'
    }
    finally { $script:OutputMode = $savedOutputMode }
    $standaloneJson = @(& "$PSScriptRoot\..\shellossus.ps1" -Mascot -Mode json -ConfigPath (Join-Path $envData.TestRoot 'missing-config.env') 6>&1)
    Assert-True ($standaloneJson.Count -eq 0) '-Mascot -Mode json must not emit a text card.'

    # Theme catalog, alias resolution, palette switching, config persistence, and HTML export theme integration.
    $themesCatalog = @(Get-AgentThemesCatalog)
    Assert-True ($themesCatalog.Count -eq 9) 'Expected 9 built-in themes in catalog.'
    foreach ($tSpec in $themesCatalog) {
        $appliedSpec = Set-AgentTheme -Name $tSpec.id
        Assert-True ($appliedSpec.id -eq $tSpec.id -and $script:ActiveTheme -eq $tSpec.id) "Set-AgentTheme failed for $($tSpec.id)."
        Assert-True ($script:Gm.OscInit.Contains($tSpec.bg0) -and $script:Gm.OscInit.Contains($tSpec.fg)) "OscInit mismatch for $($tSpec.id)."
        Assert-True ($script:Gm.OscReset -ceq "$($script:Esc)]111$($script:Bel)$($script:Esc)]110$($script:Bel)") "OscReset mismatch for $($tSpec.id)."
        Assert-True ([bool]$script:Gm.BoldAqua -and [bool]$script:Gm.BoldPurple) "Missing BoldAqua or BoldPurple in $($tSpec.id) palette."
    }
    Assert-True ((Resolve-ThemeCanonicalName -Name 'mocha') -eq 'catppuccin-mocha') 'Alias mocha failed.'
    Assert-True ((Resolve-ThemeCanonicalName -Name 'tokyo') -eq 'tokyo-night') 'Alias tokyo failed.'
    Assert-True ((Resolve-ThemeCanonicalName -Name 'onedark') -eq 'one-dark') 'Alias onedark failed.'
    Assert-True ((Resolve-ThemeCanonicalName -Name 'rosepine') -eq 'rose-pine') 'Alias rosepine failed.'
    Assert-True ((Resolve-ThemeCanonicalName -Name 'light') -eq 'catppuccin-latte') 'Alias light failed.'
    $badThemeThrew = $false
    try { Set-AgentTheme -Name 'nonexistent-theme' | Out-Null } catch { $badThemeThrew = $true }
    Assert-True $badThemeThrew 'Set-AgentTheme should throw on unknown theme.'

    # Interactive /theme command & config persistence
    $themeCfgFile = Join-Path $ws 'theme-test.env'
    Save-AgentConfig -Path $themeCfgFile -Config @{
        SHELLOSSUS_BASE_URL = 'https://example.invalid/v1'
        SHELLOSSUS_MODEL = 'test-model'
        SHELLOSSUS_API_KEY = 'secret-key'
        SHELLOSSUS_WORKSPACE = ''
    }
    $prevCfgPath = $script:AgentConfigPath
    $script:AgentConfigPath = $themeCfgFile
    try {
        Invoke-ReplThemeCommand -ThemeArg 'dracula'
        Assert-True ($script:ActiveTheme -eq 'dracula') 'Invoke-ReplThemeCommand direct switch to dracula failed.'
        $reloadedCfg = Read-AgentConfig -Path $themeCfgFile
        Assert-True ($reloadedCfg.SHELLOSSUS_THEME -eq 'dracula' -and $reloadedCfg.SHELLOSSUS_API_KEY -eq 'secret-key') 'Theme persistence in .env config failed.'

        # Interactive picker via /theme without args (select #2 = catppuccin-mocha)
        $script:mlQueue = @('2')
        Invoke-ReplThemeCommand -ThemeArg ''
        Assert-True ($script:ActiveTheme -eq 'catppuccin-mocha') 'Invoke-ReplThemeCommand interactive selector failed.'
    }
    finally {
        $script:AgentConfigPath = $prevCfgPath
        $null = Set-AgentTheme -Name 'gruvbox-material'
    }

    # Regression: Split-AnsiLineToWidth breaks cleanly on a leading space at index 0 of an ANSI-colored segment.
    $ansiWrapInput = $script:Gm.Aqua + ('A' * 12) + $script:Gm.Reset + $script:Gm.Fg + ' ' + ('B' * 10) + $script:Gm.Reset
    $ansiWrapLines = @(Split-AnsiLineToWidth -Text $ansiWrapInput -MaxWidth 15)
    Assert-True ($ansiWrapLines.Count -eq 2 -and (Strip-AnsiCodes -Text $ansiWrapLines[0]) -eq ('A' * 12) -and (Strip-AnsiCodes -Text $ansiWrapLines[1]) -eq ('B' * 10)) 'Split-AnsiLineToWidth failed to word-wrap at space at index 0 of an ANSI token.'

    # Regression: Format-TuiCardBox splits embedded newlines and expands tabs to 4 spaces so borders remain aligned.
    $multiBodyBox = @(Format-TuiCardBox -Header ' Multi ' -BodyLines @("row1`r`nrow2`tindented") -Width 40)
    Assert-True ($multiBodyBox.Count -eq 4) "Format-TuiCardBox should split embedded newline into 2 body rows (4 lines total), got $($multiBodyBox.Count)."
    foreach ($mbLn in $multiBodyBox) {
        $mbPlain = Strip-AnsiCodes -Text $mbLn
        Assert-True ($mbPlain.Length -eq 40 -and (-not $mbPlain.Contains("`t")) -and (-not $mbPlain.Contains("`r"))) "Format-TuiCardBox row misaligned or contained raw tab/CR: $mbPlain"
    }

    # Regression: Get-GitBranchLabel supports .git file pointer (worktree / submodule gitdir:).
    $wtWs = Join-Path $envData.TestRoot 'wt-workspace'
    $wtGitDir = Join-Path $envData.TestRoot 'wt-gitdir'
    New-Item -ItemType Directory -Path $wtWs -Force | Out-Null
    New-Item -ItemType Directory -Path $wtGitDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $wtGitDir 'HEAD') -Value "ref: refs/heads/worktree-branch`n" -Encoding UTF8 -NoNewline
    Set-Content -LiteralPath (Join-Path $wtWs '.git') -Value "gitdir: ../wt-gitdir`n" -Encoding UTF8 -NoNewline
    Assert-True ((Get-GitBranchLabel -Root $wtWs) -eq 'worktree-branch') 'Get-GitBranchLabel failed to resolve relative gitdir pointer from .git file.'

    # Regression: Format-ToolCallCard collapses embedded newlines/tabs in Target, Detail, and Summary.
    $dirtyToolCard = @(Format-ToolCallCard -Name 'run_command' -Target "line1`r`nline2" -Detail "a`tb" -Status 'ok' -Summary "done`nnow" -ElapsedMs 5)
    Assert-True ($dirtyToolCard.Count -eq 2) 'Format-ToolCallCard must return 2 lines.'
    foreach ($dtcLn in $dirtyToolCard) {
        Assert-True ((-not $dtcLn.Contains("`n")) -and (-not $dtcLn.Contains("`r")) -and (-not $dtcLn.Contains("`t"))) 'Format-ToolCallCard left raw newline or tab in card line.'
    }

    # Regression: Format-TodoCard accepts a single todo hashtable without treating key count as todo count.
    $singleTodoCard = @(Format-TodoCard -Todos @{ content = 'Solo task'; status = 'in_progress' })
    $plainSingleTodo = ($singleTodoCard | ForEach-Object { Strip-AnsiCodes -Text $_ }) -join "`n"
    Assert-True ($plainSingleTodo.Contains('(0/1 completed)') -and $plainSingleTodo.Contains('[>] Solo task')) "Format-TodoCard failed on single hashtable input: $plainSingleTodo"

    # Regression: Format-DiffLinePreview expands tabs to 4 spaces and strips CR; Get-DiffMatchingBlocks caps per-line positions at 64.
    $tabPreview = Format-DiffLinePreview -Line "`t`treturn 1;`r" -MaxChars 50
    Assert-True ($tabPreview -eq '        return 1;') "Format-DiffLinePreview did not expand tabs or strip CR: '$tabPreview'"
    $manySameOld = @(1..80 | ForEach-Object { '}' })
    $manySameNew = @(1..80 | ForEach-Object { '}' })
    $manyBlocks = @(Get-DiffMatchingBlocks -OldLines $manySameOld -NewLines $manySameNew -OldLow 0 -OldHigh 80 -NewLow 0 -NewHigh 80)
    Assert-True ($manyBlocks.Count -ge 1) 'Get-DiffMatchingBlocks failed on repeated identical lines.'

    # Regression: Get-VisibleLength strips ANSI codes and preserves file globs; Format-MarkdownInline preserves file globs while formatting real italics.
    $globText = 'Edit src/*.ps1 and tests/*.ps1 files'
    Assert-True ((Get-VisibleLength -Text ($script:Gm.Aqua + $globText + $script:Gm.Reset)) -eq $globText.Length) 'Get-VisibleLength failed to strip ANSI or stripped glob asterisks.'
    $globInline = Strip-AnsiCodes -Text (Format-MarkdownInline -Text $globText)
    Assert-True ($globInline -eq $globText) "Format-MarkdownInline corrupted file globs: $globInline"
    $italicInline = Format-MarkdownInline -Text 'Hello *italic* and *two words*!'
    Assert-True ($italicInline.Contains($script:Gm.Purple + 'italic') -and $italicInline.Contains($script:Gm.Purple + 'two words') -and ((Strip-AnsiCodes -Text $italicInline) -eq 'Hello italic and two words!')) 'Format-MarkdownInline failed on valid single-asterisk italics.'

    # Regression: Format-MarkdownTable supports single-dash separator rows, pipes inside inline code backticks, and escaped \| pipes.
    $advTable = @(Format-MarkdownTable -Lines @(
        '| Expr | Notes |',
        '| - | :-: |',
        '| `a | b` | x \| y |'
    ) -Indent '')
    $plainAdvTable = @($advTable | ForEach-Object { Strip-AnsiCodes -Text $_ })
    Assert-True ($plainAdvTable.Count -eq 3) 'Format-MarkdownTable row count mismatch.'
    Assert-True ($plainAdvTable[1] -eq '|-------+-------|') "Format-MarkdownTable single-dash separator failed: $($plainAdvTable[1])"
    Assert-True ($plainAdvTable[2] -eq '| a | b | x | y |') "Format-MarkdownTable backtick pipe or escaped pipe failed: $($plainAdvTable[2])"

    # Regression: Write-AgentReply supports 4-backtick / tilde code fences containing 3-backtick lines and closes unclosed fences at EOF.
    $capturedReplyLines = @()
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
        $script:capturedReplyLines += (($Object | ForEach-Object { [string]$_ }) -join ' ')
    }
    try {
        $script:capturedReplyLines = @()
        $nestedFenceMd = @(
            '````markdown',
            '```powershell',
            'Write-Host "inside"',
            '```',
            '````',
            '~~~sh',
            'echo unclosed'
        ) -join "`n"
        Write-AgentReply -Content $nestedFenceMd
    }
    finally {
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
    }
    $plainReplyLines = @($script:capturedReplyLines | ForEach-Object { Strip-AnsiCodes -Text $_ })
    $codeCloseBorders = @($plainReplyLines | Where-Object { $_.Contains($script:Box.BL + ($script:Box.H * 30)) })
    $innerFenceCodeLines = @($plainReplyLines | Where-Object { $_.Contains('```powershell') -or $_.Contains('  ```  ') })
    Assert-True ($codeCloseBorders.Count -eq 2 -and $innerFenceCodeLines.Count -eq 2) "Write-AgentReply failed nested fence handling or EOF unclosed fence closure: $($plainReplyLines -join ' || ')"

    # Regression: Format-TuiHelpCard fits 80-column card box without line wrapping (33 body lines + 2 borders = 35 lines).
    $helpLinesCheck = @(Format-TuiHelpCard)
    Assert-True ($helpLinesCheck.Count -eq 35) "Expected Format-TuiHelpCard to have 35 lines without wrapping, got $($helpLinesCheck.Count)."

    # Regression (Task 7): Format-MarkdownTable clamps wide tables to fit within terminal width.
    $wideColA = 'A' * 65
    $wideColB = 'B' * 65
    $clampedTable = @(Format-MarkdownTable -Lines @(
        '| ColA | ColB |',
        '| --- | --- |',
        "| $wideColA | $wideColB |"
    ) -Indent '')
    $maxAllowedTableW = (Get-TerminalWidth) - 4
    foreach ($ctLn in $clampedTable) {
        $ctPlain = Strip-AnsiCodes -Text $ctLn
        Assert-True ($ctPlain.Length -le $maxAllowedTableW) "Format-MarkdownTable row length ($($ctPlain.Length)) exceeded max table width ($maxAllowedTableW): $ctPlain"
    }
    Assert-True ((Strip-AnsiCodes -Text $clampedTable[2]).Contains('...')) 'Format-MarkdownTable did not truncate wide cells with ellipsis.'

    # Regression: Reset-AgentTerminalPalette emits OSC 111/110 once after OscInit is emitted and stays silent otherwise or in JSON mode.
    $script:oscCaptured = @()
    $savedOscApplied = $script:OscThemeApplied
    $savedOscMode = $script:OutputMode
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
        $script:oscCaptured += (($Object | ForEach-Object { [string]$_ }) -join ' ')
    }
    try {
        $script:OscThemeApplied = $false
        $script:OutputMode = 'text'
        Reset-AgentTerminalPalette
        Assert-True ($script:oscCaptured.Count -eq 0) 'Reset-AgentTerminalPalette emitted output when OscInit was not applied.'

        Write-TuiStartupBanner -RootPath $ws -ConfigDir '' -Model 'test-model'
        Assert-True $script:OscThemeApplied 'Write-TuiStartupBanner did not mark OscThemeApplied.'
        $script:oscCaptured = @()
        Reset-AgentTerminalPalette
        Assert-True ($script:oscCaptured.Count -eq 1 -and $script:oscCaptured[0] -ceq $script:Gm.OscReset -and (-not $script:OscThemeApplied)) 'Reset-AgentTerminalPalette did not emit OSC 111/110 reset sequence or clear flag.'

        $script:oscCaptured = @()
        Reset-AgentTerminalPalette
        Assert-True ($script:oscCaptured.Count -eq 0) 'Second Reset-AgentTerminalPalette call should be a no-op.'

        $script:OscThemeApplied = $true
        $script:OutputMode = 'json'
        Reset-AgentTerminalPalette
        Assert-True ($script:oscCaptured.Count -eq 0 -and (-not $script:OscThemeApplied)) 'Reset-AgentTerminalPalette must not emit escape sequences in JSON mode.'
    }
    finally {
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        Remove-Variable -Name oscCaptured -Scope Script -ErrorAction SilentlyContinue
        $script:OscThemeApplied = $savedOscApplied
        $script:OutputMode = $savedOscMode
    }

    # Regression: Set-AgentNoColor and Resolve-AgentNoColorSetting disable ANSI/OSC output while preserving theme spec for HTML export.
    $savedNoColorEnv = (Get-Item -LiteralPath 'Env:NO_COLOR' -ErrorAction SilentlyContinue).Value
    $savedNoColorFlag = $script:NoColor
    $savedOscForNc = $script:OscThemeApplied
    $savedThemeForNc = $script:ActiveTheme
    $script:ncCaptured = @()
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
        $script:ncCaptured += (($Object | ForEach-Object { [string]$_ }) -join ' ')
    }
    try {
        Remove-Item -LiteralPath 'Env:NO_COLOR' -ErrorAction SilentlyContinue
        Assert-True (-not (Resolve-AgentNoColorSetting -Bound $false -Value $false)) 'Unset NO_COLOR unexpectedly enabled NoColor.'
        $env:NO_COLOR = ''
        Assert-True (-not (Resolve-AgentNoColorSetting -Bound $false -Value $false)) 'Empty NO_COLOR unexpectedly enabled NoColor.'
        $env:NO_COLOR = '1'
        Assert-True (Resolve-AgentNoColorSetting -Bound $false -Value $false) 'Non-empty NO_COLOR did not enable NoColor.'
        Assert-True (-not (Resolve-AgentNoColorSetting -Bound $true -Value $false)) 'Explicit -NoColor:$false did not override NO_COLOR.'
        Remove-Item -LiteralPath 'Env:NO_COLOR' -ErrorAction SilentlyContinue
        Assert-True (Resolve-AgentNoColorSetting -Bound $true -Value $true) 'Explicit -NoColor did not enable NoColor.'

        $null = Set-AgentNoColor -Enabled $true
        $null = Set-AgentTheme -Name 'tokyo-night'
        Assert-True ($script:ActiveTheme -eq 'tokyo-night' -and $script:ActiveThemeSpec.bg0 -eq '#1a1b26') 'NoColor mode cleared ActiveThemeSpec needed for HTML export.'
        foreach ($pk in $script:Gm.Keys) {
            Assert-True ($script:Gm[$pk] -ceq '') "Palette key '$pk' was non-empty in NoColor mode."
        }
        $ncMascotCompact = @(Get-TuiMascotLines -Mode 'compact')
        $ncMascotFull = @(Get-TuiMascotLines -Mode 'full')
        Assert-True ($ncMascotCompact.Count -eq 4 -and $ncMascotCompact[0].Length -eq 10) 'NoColor compact mascot dimensions mismatch.'
        Assert-True ($ncMascotFull.Count -eq 8 -and $ncMascotFull[0].Length -eq 20) 'NoColor full mascot dimensions mismatch.'

        $ncState = @{ session_id = 'nc-1'; messages = @(@{ role = 'user'; content = 'hi' }) }
        $script:OscThemeApplied = $false
        $script:ncCaptured = @()
        Write-TuiStartupBanner -RootPath $ws -ConfigDir '' -Model 'test-model'
        Write-TuiPromptFrame -State $ncState -Root $ws -Model 'test-model' -UndoCount 1
        Write-TuiMascotCard -Mode 'full'
        Write-AgentReply -Content "# Heading`n`nHello **bold** and *italic* ``code```n`n| A | B |`n| - | - |`n| 1 | 2 |"
        $ncJoined = ($script:ncCaptured -join "`n")
        $ncDiff = @(Format-UnifiedDiff -Path 'a.txt' -ToolName 'edit_file' -Before "old`nline" -After "new`nline") -join "`n"
        $ncStatus = @(Format-TuiStatusCard -State $ncState -Model 'test-model' -MaxSteps 50 -SessionFile '' -UndoCount 0) -join "`n"
        $ncHelp = @(Format-TuiHelpCard) -join "`n"
        Assert-True (-not $script:OscThemeApplied) 'NoColor mode unexpectedly marked OscThemeApplied.'
        Assert-True ((-not $ncJoined.Contains($script:Esc)) -and (-not $ncDiff.Contains($script:Esc)) -and (-not $ncStatus.Contains($script:Esc)) -and (-not $ncHelp.Contains($script:Esc))) 'NoColor mode emitted ANSI or OSC escape sequences.'
        Assert-True ($ncStatus.Contains('tokyo-night (no-color)')) "Format-TuiStatusCard did not indicate no-color mode: $ncStatus"

        $ncHtmlPath = Join-Path $ws 'nocolor-export.html'
        $null = Export-AgentSessionHtml -State $ncState -OutputPath $ncHtmlPath -Model 'test-model'
        $ncHtmlText = Get-Content -LiteralPath $ncHtmlPath -Raw -Encoding UTF8
        Assert-True ($ncHtmlText.Contains('#1a1b26')) 'HTML export lost theme colors under NoColor mode.'
        Remove-Item -LiteralPath $ncHtmlPath -Force -ErrorAction SilentlyContinue

        $null = Set-AgentNoColor -Enabled $false
        Assert-True ($script:Gm.Reset -ceq "$script:Esc[0m" -and $script:Gm.OscInit.Contains('#1a1b26')) 'Disabling NoColor did not restore TrueColor palette.'
    }
    finally {
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
        Remove-Variable -Name ncCaptured -Scope Script -ErrorAction SilentlyContinue
        if ($null -eq $savedNoColorEnv) { Remove-Item -LiteralPath 'Env:NO_COLOR' -ErrorAction SilentlyContinue }
        else { $env:NO_COLOR = $savedNoColorEnv }
        $script:NoColor = $savedNoColorFlag
        $null = Set-AgentTheme -Name $savedThemeForNc
        $script:OscThemeApplied = $savedOscForNc
    }
}
finally {
    Remove-Item Function:\Read-Host -ErrorAction SilentlyContinue
    Remove-TestEnvironment -Env $envData
}
