$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\TestHelpers.ps1"

$envData = New-TestEnvironment
$testRoot = $envData.TestRoot
$workspacePath = $envData.Workspace

try {
    . "$PSScriptRoot\..\helpers\ConstrainedFixtures.ps1"
    # ConstrainedLanguage Inline TUI verification
    Assert-True ((Get-GitBranchLabel -Root $workspacePath) -eq 'cl-tui') 'ConstrainedLanguage Get-GitBranchLabel failed.'
    Assert-True ((Format-TokenCount -Tokens 15400) -eq '15.4k') 'ConstrainedLanguage Format-TokenCount failed.'
    Assert-True ((Format-AgentSeconds -Seconds 0.3) -ceq '0.3s') 'ConstrainedLanguage Format-AgentSeconds failed.'
    $clGauge = Strip-AnsiCodes -Text (Format-ContextGauge -Chars 15000 -MaxChars 60000 -Width 8)
    Assert-True ($clGauge.Contains('25%')) 'ConstrainedLanguage Format-ContextGauge failed.'
    $clBar = @(Format-TuiStatusBar -State $reloadedTreeState -Root $workspacePath -Model 'test-model' -UndoCount 1 -Width 85)
    $clBarPlain = ($clBar | ForEach-Object { Strip-AnsiCodes -Text $_ }) -join "`n"
    Assert-True ($clBarPlain.Contains('cl-tui') -and $clBarPlain.Contains('test-model') -and $clBarPlain.Contains('undo:1')) 'ConstrainedLanguage Format-TuiStatusBar failed.'
    $clMascotFull = @(Get-TuiMascotLines -Mode 'full')
    $clMascotCompact = @(Get-TuiMascotLines -Mode 'compact')
    Assert-True ($clMascotFull.Count -eq 8 -and (Strip-AnsiCodes -Text $clMascotFull[0]).Length -eq 20) 'ConstrainedLanguage full mascot rendering failed.'
    Assert-True ($clMascotCompact.Count -eq 4 -and (Strip-AnsiCodes -Text $clMascotCompact[0]).Length -eq 10) 'ConstrainedLanguage compact mascot rendering failed.'
    Assert-True ($clMascotFull[4].Contains("$script:Esc[48;2;247;211;138m") -and $clMascotCompact[2].Contains("$script:Esc[38;2;247;211;138m")) 'ConstrainedLanguage mascot eye colors are missing.'
    Write-TuiPromptFrame -State $reloadedTreeState -Root $workspacePath -Model 'test-model' -UndoCount 1
    $clDiff = @(Format-UnifiedDiff -Path 'a.txt' -ToolName 'edit_file' -Before "x`ny" -After "x`nz")
    $clDiffPlain = ($clDiff | ForEach-Object { Strip-AnsiCodes -Text $_ }) -join "`n"
    Assert-True ($clDiffPlain.Contains('+1 -1') -and $clDiffPlain.Contains('- y') -and $clDiffPlain.Contains('+ z')) 'ConstrainedLanguage Format-UnifiedDiff failed.'
    $clCard = @(Format-ToolCallCard -Name 'read_file' -Target 'a.txt' -Detail 'lines 1..2' -Status 'ok' -Summary '2 lines' -ElapsedMs 5)
    Assert-True ($clCard.Count -eq 2) 'ConstrainedLanguage Format-ToolCallCard failed.'
    Assert-True ((Resolve-ReplCommandAlias -InputText '/p Auto') -eq '/permission Auto') 'ConstrainedLanguage Resolve-ReplCommandAlias failed.'
    $clStatusCard = @(Format-TuiStatusCard -State $reloadedTreeState -Model 'test-model' -MaxSteps 50 -SessionFile $sessionFile -UndoCount 1)
    Assert-True ($clStatusCard.Count -ge 7) 'ConstrainedLanguage Format-TuiStatusCard failed.'
    $clTreeCard = @(Format-TuiTreeCard -State $reloadedTreeState)
    Assert-True ($clTreeCard.Count -ge 4) 'ConstrainedLanguage Format-TuiTreeCard failed.'
    Write-TuiHelpCard
    $script:approval = '2'
    $clPicked = Invoke-TuiSelector -Title 'CL Picker' -Items @(
        @{ label = 'One'; value = 'v1'; description = 'd1'; active = $false },
        @{ label = 'Two'; value = 'v2'; description = 'd2'; active = $true }
    )
    Assert-True ($clPicked -eq 'v2') 'ConstrainedLanguage Invoke-TuiSelector failed.'
    $script:approval = 'on'
    $clPrefixPicked = Invoke-TuiSelector -Title 'CL Picker' -Items @(
        @{ label = 'One'; value = 'v1'; description = 'd1'; active = $false },
        @{ label = 'Two'; value = 'v2'; description = 'd2'; active = $true }
    )
    Assert-True ($clPrefixPicked -eq 'v1') 'ConstrainedLanguage Invoke-TuiSelector prefix match failed.'
    $null = Set-AgentTheme -Name 'tokyo-night'
    Assert-True ($script:ActiveTheme -eq 'tokyo-night' -and $script:Gm.OscInit.Contains('#1a1b26')) 'ConstrainedLanguage Set-AgentTheme failed.'
    $null = Set-AgentNoColor -Enabled $true
    $clNoColorMascot = @(Get-TuiMascotLines -Mode 'compact') -join "`n"
    $clNoColorBar = @(Format-TuiStatusBar -State $reloadedTreeState -Root $workspacePath -Model 'test-model' -UndoCount 0) -join "`n"
    Assert-True (($script:Gm.Reset -ceq '') -and (-not $clNoColorMascot.Contains($script:Esc)) -and (-not $clNoColorBar.Contains($script:Esc))) 'ConstrainedLanguage Set-AgentNoColor failed.'
    $null = Set-AgentNoColor -Enabled $false
    $null = Set-AgentTheme -Name 'gruvbox-material'
    $script:approval = 'WRITE'

    $clCyr = ([string][char]0x0447) + ([string][char]0x0442) + ([string][char]0x043E) + '?'
    $clAsciiJson = ConvertTo-AsciiJson -Json (@{ q = $clCyr } | ConvertTo-Json -Compress)
    Assert-True (($clAsciiJson -notmatch '[^\x00-\x7F]') -and (([string]($clAsciiJson | ConvertFrom-Json).q) -eq $clCyr)) 'ConstrainedLanguage ConvertTo-AsciiJson failed.'
    $clLim = Set-AgentContextLimits -WindowSpec '128k' -CompactSpec '80k'
    Assert-True ($clLim.context_window_tokens -eq 128000 -and $clLim.compact_threshold_tokens -eq 80000) 'ConstrainedLanguage Set-AgentContextLimits failed.'
    $null = Set-AgentContextLimits -WindowSpec '128k' -CompactSpec '75%'
    $clTimeout = Set-AgentRequestTimeout -TimeoutSpec '300'
    Assert-True ($clTimeout -eq 300 -and $script:RequestTimeoutSec -eq 300) 'ConstrainedLanguage Set-AgentRequestTimeout failed.'
    $null = Set-AgentRequestTimeout -TimeoutSpec '180'
    Assert-True ((ConvertTo-UrlEncodedString -Text $clCyr) -eq '%D1%87%D1%82%D0%BE%3F') 'ConstrainedLanguage ConvertTo-UrlEncodedString failed.'
    $clEmoji = ([string][char]0xD83D) + ([string][char]0xDE00)
    Assert-True ((ConvertTo-UrlEncodedString -Text $clEmoji) -eq '%F0%9F%98%80') 'ConstrainedLanguage supplementary Unicode encoding failed.'
    $clScopedDir = Join-Path $workspacePath 'cl-scoped'
    New-Item -ItemType Directory -Path $clScopedDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $clScopedDir 'AGENTS.md') -Value 'Constrained scoped rule.' -Encoding UTF8
    $clScoped = Get-ScopedAgentInstructions -Root $workspacePath -TargetPath 'cl-scoped/file.txt'
    Assert-True ($clScoped.Contains('Constrained scoped rule.')) 'ConstrainedLanguage scoped AGENTS.md lookup failed.'
    Assert-True ((ConvertFrom-HtmlToText -Html '<p>Hi &amp; bye</p>').Contains('Hi & bye')) 'ConstrainedLanguage ConvertFrom-HtmlToText failed.'

    # Exercise the worker's DNS validation without issuing DNS or HTTP requests.
    if (-not (Get-Command -Name 'Resolve-DnsName' -ErrorAction SilentlyContinue)) {
        $clDnsUnavailable = ''
        try { Assert-SafeWebResolution -Target 'https://public.test/' }
        catch { $clDnsUnavailable = $_.Exception.Message }
        Assert-True ($clDnsUnavailable -like 'DNS resolution failed*Resolve-DnsName is unavailable*') 'Missing DNS cmdlet must fail closed in ConstrainedLanguage.'
    }
    & {
        function Resolve-DnsName {
            [CmdletBinding()]
            param([string]$Name, [string]$Type, [switch]$DnsOnly)
            Assert-True ($Type -eq 'A_AAAA' -and $DnsOnly -and $ErrorActionPreference -eq 'Stop') 'Expected a terminating DNS query for A and AAAA records.'
            if ($Name -eq 'missing.test') { throw 'Mock DNS name does not exist.' }
            @{ Type = 'CNAME'; Section = 'Answer'; NameHost = 'alias.test' }
            @{ Type = 'A'; Section = 'Additional'; IPAddress = '10.0.0.1' }
            if ($Name -ne 'empty.test') {
                @{ Type = 'AAAA'; Section = 'Answer'; IPAddress = '2606:4700:4700::1111' }
            }
            if ($Name -eq 'mixed.test') {
                @{ Type = 'A'; Section = 'Answer'; IPAddress = '8.8.8.8' }
                @{ Type = 'AAAA'; Section = 'Answer'; IPAddress = 'fd00::1' }
            }
            if ($Name -eq 'private-v4.test') {
                @{ Type = 'A'; Section = 'Answer'; IPAddress = '192.168.1.1' }
            }
        }

        Assert-SafeWebResolution -Target 'https://public.test/'
        Assert-SafeWebResolution -Target 'https://[2606:4700:4700::1111]/'
        foreach ($dnsCase in @(
            @{ name = 'mixed.test'; error = 'Blocked request*' }
            @{ name = 'private-v4.test'; error = 'Blocked request*' }
            @{ name = 'empty.test'; error = 'DNS resolution failed*no IPv4 or IPv6 addresses*' }
            @{ name = 'missing.test'; error = 'DNS resolution failed*Mock DNS name does not exist*' }
        )) {
            $dnsError = ''
            try { Assert-SafeWebResolution -Target ('https://' + $dnsCase.name + '/') }
            catch { $dnsError = $_.Exception.Message }
            Assert-True ($dnsError -like $dnsCase.error) "Unexpected DNS validation result for $($dnsCase.name): $dnsError"
        }
    }

    $clTmp = New-AgentTempFile
    try {
        Assert-True ($null -ne $clTmp -and (Test-Path -LiteralPath $clTmp.FullName)) 'ConstrainedLanguage New-AgentTempFile failed.'
        Set-AgentUtf8Content -LiteralPath $clTmp.FullName -Value ''
        $clEmptyRead = Get-Content -LiteralPath $clTmp.FullName -Raw -Encoding UTF8
        if ($null -eq $clEmptyRead) { $clEmptyRead = '' }
        Assert-True ($clEmptyRead -ceq '' -and (Get-Item -LiteralPath $clTmp.FullName -Force).Length -eq 0) 'ConstrainedLanguage Set-AgentUtf8Content with empty string failed.'
        Set-AgentUtf8Content -LiteralPath $clTmp.FullName -Value 'ascii-no-bom'
        Assert-True ((Get-Content -LiteralPath $clTmp.FullName -Raw -Encoding UTF8) -ceq 'ascii-no-bom' -and (Get-Item -LiteralPath $clTmp.FullName -Force).Length -eq 12) 'ConstrainedLanguage Set-AgentUtf8Content with ASCII string failed or wrote BOM.'
        $clUnicodeVal = ([string][char]0x0442) + ([string][char]0x0435) + ([string][char]0x0441) + ([string][char]0x0442)
        Set-AgentUtf8Content -LiteralPath $clTmp.FullName -Value $clUnicodeVal
        Assert-True ((Get-Content -LiteralPath $clTmp.FullName -Raw -Encoding UTF8) -ceq $clUnicodeVal -and (Get-Item -LiteralPath $clTmp.FullName -Force).Length -eq 8) 'ConstrainedLanguage Set-AgentUtf8Content with Unicode string failed or wrote BOM.'
    }
    finally {
        if ($clTmp -and (Test-Path -LiteralPath $clTmp.FullName)) {
            Remove-Item -LiteralPath $clTmp.FullName -Force -ErrorAction SilentlyContinue
        }
    }
    $bundledText = Get-Content -LiteralPath "$PSScriptRoot\..\..\shellossus.ps1" -Raw -Encoding UTF8
    $forbiddenTempCmd = 'New-' + 'TemporaryFile'
    Assert-True (-not $bundledText.Contains($forbiddenTempCmd)) 'shellossus.ps1 must use New-AgentTempFile instead of the legacy utility temp-file cmdlet.'

    # Regression (Batch 1 in ConstrainedLanguage):
    # Task 1: single-letter relative paths with colons rejected in ConstrainedLanguage
    $clColonWriteBlocked = $false
    try { Resolve-AgentWriteTarget -Root $workspacePath -RelativePath 'c:secret.txt' | Out-Null }
    catch { if ($_.Exception.Message -eq 'Invalid path syntax.') { $clColonWriteBlocked = $true } }
    Assert-True $clColonWriteBlocked 'ConstrainedLanguage Resolve-AgentWriteTarget did not reject c:secret.txt.'

    $clColonReadBlocked = $false
    try { Resolve-AgentPath -Root $workspacePath -RelativePath 'a:.env' | Out-Null }
    catch { if ($_.Exception.Message -eq 'Invalid path syntax.') { $clColonReadBlocked = $true } }
    Assert-True $clColonReadBlocked 'ConstrainedLanguage Resolve-AgentPath did not reject a:.env.'

    # Task 2: Find-CompactionCutPoint never cuts on a tool message in ConstrainedLanguage
    $clToolTailMsgs = @(
        @{ role = 'system'; content = 'sys' },
        @{ role = 'user'; content = 'u1' },
        @{ role = 'assistant'; content = ''; tool_calls = @(@{ id = 'c1'; function = @{ name = 'read_file'; arguments = '{}' } }) },
        @{ role = 'tool'; tool_call_id = 'c1'; content = 'r1' },
        @{ role = 'tool'; tool_call_id = 'c2'; content = 'r2' }
    )
    $clCutRes = Find-CompactionCutPoint -Messages $clToolTailMsgs -StartIndex 1 -KeepRecent 1
    Assert-True ($clToolTailMsgs[$clCutRes.cut_index].role -ne 'tool' -and $clCutRes.cut_index -eq 2) 'ConstrainedLanguage Find-CompactionCutPoint cut on a tool message.'

    # Task 3 & Task 4: /**/ candidate expansion in find_files and single-file grep_files filtering in ConstrainedLanguage
    $clFindGlob = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'cl-fglob'; function = @{ name = 'find_files'; arguments = '{"path":".","pattern":"a/**/*.txt"}' } } | ConvertFrom-Json
    $clFoundGlobPaths = @($clFindGlob.matches | ForEach-Object { $_.path })
    Assert-True ($clFoundGlobPaths -contains 'a/b/keep.txt') 'ConstrainedLanguage find_files with a/**/*.txt failed.'

    $clSingleGrepIg = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'cl-sg-ig'; function = @{ name = 'grep_files'; arguments = '{"path":"a/b/private.log","pattern":"secret"}' } } | ConvertFrom-Json
    Assert-True (@($clSingleGrepIg.matches).Count -eq 0) 'ConstrainedLanguage single-file grep_files did not enforce .gitignore.'

    $clSingleGrepInc = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'cl-sg-inc'; function = @{ name = 'grep_files'; arguments = '{"path":"a/b/keep.txt","pattern":"public","include":"*.ps1"}' } } | ConvertFrom-Json
    Assert-True (@($clSingleGrepInc.matches).Count -eq 0) 'ConstrainedLanguage single-file grep_files did not enforce include filter.'

    # Regression (Batch 2 in ConstrainedLanguage):
    # Task 6: escaped .gitignore wildcards/brackets in ConstrainedLanguage
    $clEscBrack = Convert-IgnorePatternToRule -Line '\[draft\].txt'
    $clEscStar = Convert-IgnorePatternToRule -Line 'note\*.txt'
    Assert-True ((Test-PathIgnored -RelativePath '[draft].txt' -IsDir $false -Rules @($clEscBrack)) -and (-not (Test-PathIgnored -RelativePath 'd.txt' -IsDir $false -Rules @($clEscBrack)))) 'ConstrainedLanguage escaped bracket ignore rule failed.'
    Assert-True ((Test-PathIgnored -RelativePath 'note*.txt' -IsDir $false -Rules @($clEscStar)) -and (-not (Test-PathIgnored -RelativePath 'note1.txt' -IsDir $false -Rules @($clEscStar)))) 'ConstrainedLanguage escaped star ignore rule failed.'

    # Task 7: Find-EditMatch CRLF old_text against LF content in ConstrainedLanguage
    $clEditMatch = Find-EditMatch -Content "line1`nline2`nline3`n" -OldText "line1`r`nline2`r`n"
    Assert-True ($clEditMatch.index -eq 0 -and $clEditMatch.matched_text -ceq "line1`nline2`n") 'ConstrainedLanguage Find-EditMatch CRLF-to-LF match failed.'

    # Task 8 & Task 15: ConvertFrom-HtmlToText entity order and Test-SafeWebUrl IPv6 checks in ConstrainedLanguage
    Assert-True ((ConvertFrom-HtmlToText -Html '<p>&amp;lt;x&amp;gt;</p>') -ceq '&lt;x&gt;') 'ConstrainedLanguage ConvertFrom-HtmlToText double-unescaped &amp;lt;.'
    foreach ($clBadV6 in @('http://[0:0:0:0:0:0:127.0.0.1]/', 'http://[::100.64.0.1]/', 'http://[::224.0.0.1]/')) {
        $clBlockedV6 = $false
        try { Test-SafeWebUrl -Url $clBadV6 | Out-Null } catch { $clBlockedV6 = $true }
        Assert-True $clBlockedV6 "ConstrainedLanguage Test-SafeWebUrl did not block $clBadV6."
    }
    Assert-True ((Test-SafeWebUrl -Url 'https://[2001:db8::1]/') -and (Test-SafeWebUrl -Url 'https://[2002::1]/') -and (Test-SafeWebUrl -Url 'https://[100::1]/')) 'ConstrainedLanguage Test-SafeWebUrl blocked valid IPv6 URL.'

    # Task 2: address classifier has no .NET calls and must run in ConstrainedLanguage.
    Assert-True (Test-BlockedWebAddress -Address '10.0.0.1') 'ConstrainedLanguage Test-BlockedWebAddress did not block 10.0.0.1.'
    Assert-True (-not (Test-BlockedWebAddress -Address '8.8.8.8')) 'ConstrainedLanguage Test-BlockedWebAddress blocked 8.8.8.8.'

    # Task 9: Normalizer alias dropping in ConstrainedLanguage
    $clNormRead = Format-AgentToolArguments -Name 'read_file' -Arguments @{ path = 'a.txt'; file_path = 'a.txt' }
    Test-AgentToolArguments -Name 'read_file' -Arguments $clNormRead
    $clNormTodo = Format-TodoArguments -Arguments @{ todos = @(@{ content = 'a'; task = 'a'; status = 'pending'; state = 'pending' }); tasks = @() }
    Test-AgentToolArguments -Name 'todo' -Arguments $clNormTodo

    # Task 14: Test-PathHasReparsePoint non-existent StopAt in ConstrainedLanguage
    $clNonExistStop = Join-Path $testRoot 'cl-uncreated-home/.shellossus'
    Assert-True (-not (Test-PathHasReparsePoint -Path (Join-Path $clNonExistStop 'MEMORY.md') -StopAt $clNonExistStop)) 'ConstrainedLanguage Test-PathHasReparsePoint failed on non-existent StopAt.'

    # Task 16: Expand-UserPrompt late NUL byte check before 20,000-char truncation in ConstrainedLanguage
    $clLateNull = Join-Path $workspacePath 'cl-late-null.bin'
    Set-Content -LiteralPath $clLateNull -Value (('A' * 20010) + [char]0 + 'z') -Encoding Ascii -NoNewline
    $clExpandedNull = Expand-UserPrompt -Root $workspacePath -Prompt 'check @cl-late-null.bin'
    Assert-True ($clExpandedNull -notlike '*<file path="cl-late-null.bin">*') 'ConstrainedLanguage Expand-UserPrompt did not reject late NUL byte.'
    Remove-Item -LiteralPath $clLateNull -Force -ErrorAction SilentlyContinue

    # Task 17: Build-BranchContextMessages with two compactions on branch in ConstrainedLanguage
    $clTwoCompState = @{
        messages = @(@{ role = 'system'; content = 'sys' })
        tree_entries = @(
            @{ id = 'e1'; parent_id = $null; entry_type = 'message'; role = 'user'; content = 'u1' },
            @{ id = 'c1'; parent_id = 'e1'; entry_type = 'compaction'; role = 'user'; content = '[Compacted Conversation Summary] First'; first_kept_entry_id = 'e1' },
            @{ id = 'e2'; parent_id = 'c1'; entry_type = 'message'; role = 'assistant'; content = 'a1' },
            @{ id = 'c2'; parent_id = 'e2'; entry_type = 'compaction'; role = 'user'; content = '[Compacted Conversation Summary] Second'; first_kept_entry_id = 'e2' }
        )
        leaf_id = 'c2'
    }
    $clRebuiltComp = @(Build-BranchContextMessages -State $clTwoCompState -LeafId 'e2')
    Assert-True ($clRebuiltComp[1].content -like '*Second*') 'ConstrainedLanguage Build-BranchContextMessages failed to attach second child compaction.'

    $script:AgentPermission = 'AutoEdit'
    $script:AutoApproveCommands = $true
    $script:AutoApproveWeb = $true
    $clPermissionState = @{ messages = @(@{ role = 'system'; content = 'sys' }); workspace = $workspacePath }
    $clPermissionFrame = New-AgentUndoFrame -Snapshot (New-AgentTurnSnapshot -State $clPermissionState)
    Invoke-ReplPermissionCommand -State $clPermissionState -ReqPerm 'Ask'
    Restore-AgentTurnPermission -State $clPermissionState -Frame $clPermissionFrame
    Assert-True ($script:AgentPermission -eq 'Ask' -and -not $script:AutoApproveCommands -and -not $script:AutoApproveWeb) 'ConstrainedLanguage undo restored revoked approvals.'
}
finally {
    Remove-TestEnvironment -Env $envData
}
