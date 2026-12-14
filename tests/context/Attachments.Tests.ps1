$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\TestHelpers.ps1"

$envData = New-TestEnvironment
$testRoot = $envData.TestRoot
$workspacePath = $envData.Workspace

try {
    $globalCfgDir = Join-Path $testRoot 'global-cfg'
    Set-Content -LiteralPath (Join-Path $workspacePath 'AGENTS.md') -Value 'Always use snake_case.' -Encoding UTF8
    $dotH = Join-Path $workspacePath '.shellossus'
    $skillFolder = Join-Path $dotH 'skills\sql-tuning'
    $promptFolder = Join-Path $dotH 'prompts'
    New-Item -ItemType Directory -Path $skillFolder -Force | Out-Null
    New-Item -ItemType Directory -Path $promptFolder -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $dotH 'APPEND_SYSTEM.md') -Value 'Prefer CTEs over subqueries.' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $skillFolder 'SKILL.md') -Value "---`nname: sql-tuning`ndescription: Optimize heavy SQL queries`n---`nCheck indexes." -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $promptFolder 'review.md') -Value 'Review carefully: $ARGUMENTS' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $workspacePath 'hello.txt') -Value 'hello' -Encoding UTF8
    # 5. Get-SoulContext / Get-MemoryContext XML-escape source attributes, and Build-SystemPrompt validates SYSTEM.md / APPEND_SYSTEM.md size and container/reparse attributes.
    $ampCfgDir = Join-Path $testRoot 'cfg&special'
    New-Item -ItemType Directory -Path $ampCfgDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $ampCfgDir 'SOUL.md') -Value 'Soul with amp path.' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $ampCfgDir 'MEMORY.md') -Value 'Memory with amp path.' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $ampCfgDir 'SYSTEM.md') -Value ('S' * 300000) -Encoding UTF8
    $soulXml = Get-SoulContext -Root '' -ConfigDir $ampCfgDir
    $memXml = Get-MemoryContext -Root '' -ConfigDir $ampCfgDir
    Assert-True ($soulXml.Contains('cfg&amp;special') -and $memXml.Contains('cfg&amp;special')) 'Get-SoulContext or Get-MemoryContext did not XML-escape source path.'
    $sysIgnoreOversized = Build-SystemPrompt -Root $workspacePath -ConfigDir $ampCfgDir
    Assert-True ($sysIgnoreOversized.Contains('You are Shellossus')) 'Build-SystemPrompt did not ignore oversized SYSTEM.md (>256KB).'

    # 6. @file truncation notices (>300 lines and >20000 chars) and skipping nonexistent or binary @file tokens.
    $longLines = @(1..350 | ForEach-Object { "line-$_" }) -join "`n"
    Set-AgentUtf8Content -LiteralPath (Join-Path $workspacePath 'long.txt') -Value $longLines
    $expandedLong = Expand-UserPrompt -Root $workspacePath -Prompt 'Inspect @long.txt'
    Assert-True ($expandedLong.Contains('<file path="long.txt">') -and $expandedLong.Contains('line-300') -and (-not $expandedLong.Contains('line-301')) -and $expandedLong.Contains('[... truncated at 300 lines / 20000 chars; use read_file with start_line to read more ...]')) 'Expand-UserPrompt did not truncate >300-line @file at line 300 with truncation notice.'

    Set-AgentUtf8Content -LiteralPath (Join-Path $workspacePath 'wide.txt') -Value ('W' * 25000)
    $expandedWide = Expand-UserPrompt -Root $workspacePath -Prompt 'Inspect @wide.txt'
    Assert-True ($expandedWide.Contains('<file path="wide.txt">') -and $expandedWide.Contains(('W' * 20000) + "`n[... truncated at 300 lines / 20000 chars; use read_file with start_line to read more ...]") -and (-not $expandedWide.Contains('W' * 20001))) 'Expand-UserPrompt did not truncate >20000-char @file at 20000 chars with truncation notice.'

    Set-AgentUtf8Content -LiteralPath (Join-Path $workspacePath 'bin.dat') -Value "abc`0def"
    $expandedSkipped = Expand-UserPrompt -Root $workspacePath -Prompt 'Check @nonexistent.txt and @bin.dat'
    Assert-True ($expandedSkipped -eq 'Check @nonexistent.txt and @bin.dat' -and (-not $expandedSkipped.Contains('<file'))) 'Expand-UserPrompt attached nonexistent or binary @file.'

    # A repeated @file that resolves to the same path attaches once. Distinct files still attach. The user text keeps every @ token.
    Set-AgentUtf8Content -LiteralPath (Join-Path $workspacePath 'a.txt') -Value 'alpha'
    Set-AgentUtf8Content -LiteralPath (Join-Path $workspacePath 'b.txt') -Value 'beta'
    $expandedRepeat = Expand-UserPrompt -Root $workspacePath -Prompt '@a.txt @a.txt'
    $repeatFileCount = @($expandedRepeat -split '<file', 0, 'SimpleMatch').Count - 1
    Assert-True ($repeatFileCount -eq 1) "Prompt @a.txt @a.txt yielded $repeatFileCount <file blocks."
    Assert-True ($expandedRepeat.StartsWith('@a.txt @a.txt')) 'Expand-UserPrompt removed a repeated @ token from the user text.'
    $expandedAlias = Expand-UserPrompt -Root $workspacePath -Prompt '@a.txt @./a.txt'
    $aliasFileCount = @($expandedAlias -split '<file', 0, 'SimpleMatch').Count - 1
    Assert-True ($aliasFileCount -eq 1) "Prompt @a.txt @./a.txt yielded $aliasFileCount <file blocks."
    Assert-True ($expandedAlias.StartsWith('@a.txt @./a.txt')) 'Expand-UserPrompt removed an alias @ token from the user text.'
    $expandedDistinct = Expand-UserPrompt -Root $workspacePath -Prompt '@a.txt @b.txt'
    $distinctFileCount = @($expandedDistinct -split '<file', 0, 'SimpleMatch').Count - 1
    Assert-True ($distinctFileCount -eq 2) "Prompt @a.txt @b.txt yielded $distinctFileCount <file blocks."

    Set-AgentUtf8Content -LiteralPath (Join-Path $workspacePath 'two words.txt') -Value 'quoted-test'
    foreach ($quoted in @('@"two words.txt"', '"@two words.txt"', "@'two words.txt'", "'@two words.txt'")) {
        $question = "Read $quoted, then @a.txt."
        $result = Expand-UserPrompt -Root $workspacePath -Prompt $question
        Assert-True ($result.StartsWith($question) -and $result.Contains('<file path="two words.txt">') -and $result.Contains('quoted-test') -and $result.Contains('<file path="a.txt">')) "Failed to expand $quoted followed by another file."
    }
    $explicitOnly = Expand-UserPrompt -Root $workspacePath -Prompt 'Template @"two words.txt" @b.txt' -AttachmentSource '/review "@two words.txt" @"./two words.txt" @".env"'
    Assert-True ((@($explicitOnly -split '<file').Count -eq 2) -and $explicitOnly.Contains('quoted-test')) 'Quoted references bypassed deduplication, protected paths or the original prompt boundary.'
    foreach ($literal in @('@"two words.txt', 'x@"two words.txt"', '"@two words.txt"suffix', 'Do not attach "words @a.txt here"', '@"../two words.txt"', '@"."')) {
        Assert-True ((Expand-UserPrompt -Root $workspacePath -Prompt $literal) -ceq $literal) "Unexpected attachment from $literal"
    }

    # 7. Expand-UserPrompt, Resolve-SkillCommand, and Resolve-AgentRoleCommand escape XML special characters in attributes.
    $xmlSpecialFileName = "a&b'c.txt"
    Set-AgentUtf8Content -LiteralPath (Join-Path $workspacePath $xmlSpecialFileName) -Value 'xml-attr-test'
    $expandedXmlSpecial = Expand-UserPrompt -Root $workspacePath -Prompt "Check @$xmlSpecialFileName"
    Assert-True ($expandedXmlSpecial.Contains('<file path="a&amp;b&apos;c.txt">') -and $expandedXmlSpecial.Contains('xml-attr-test')) 'Expand-UserPrompt did not escape XML special characters (&, '') in @file path attribute.'

    $xmlSkillDir = Join-Path $dotH "skills\dir&'xml"
    New-Item -ItemType Directory -Path $xmlSkillDir -Force | Out-Null
    $xmlSkillFile = Join-Path $xmlSkillDir 'SKILL.md'
    Set-AgentUtf8Content -LiteralPath $xmlSkillFile -Value "---`nname: xml-skill`ndescription: XML escape skill`n---`nSkill body."
    $null = Get-SkillsCatalog -Root $workspacePath -ConfigDir $globalCfgDir
    $script:SkillsByName['xml-skill'].name = "xml&'skill"
    $resolvedXmlSkill = Resolve-SkillCommand -Root $workspacePath -ConfigDir $globalCfgDir -InputText '/skill:xml-skill'
    Assert-True ($resolvedXmlSkill.Contains('name="xml&amp;&apos;skill"') -and $resolvedXmlSkill.Contains('dir&amp;&apos;xml/SKILL.md"')) 'Resolve-SkillCommand did not escape XML special characters in name and path attributes.'

    $null = Get-AgentRolesCatalog -Root $workspacePath -ConfigDir $globalCfgDir
    $script:AgentRolesByName['xml-role'] = @{
        name = "role&'name"
        permission = "Read&'Only"
        description = 'XML escape role'
        system_prompt = 'Role body.'
        tools = @()
        model = ''
        builtin = $false
    }
    $resolvedXmlRole = Resolve-AgentRoleCommand -Root $workspacePath -ConfigDir $globalCfgDir -InputText '/agent:xml-role'
    Assert-True ($resolvedXmlRole.Contains('<agent_role name="role&amp;&apos;name" permission="Read&amp;&apos;Only">') -and $resolvedXmlRole.Contains('Role body.')) 'Resolve-AgentRoleCommand did not escape XML special characters in name and permission attributes.'

    # A skill file whose ancestor is a reparse point is omitted. The same file via its real directory still loads.
    $reparseSkillOutside = Join-Path $testRoot 'reparse-skill-outside'
    $reparseSkillLink = Join-Path $testRoot 'reparse-skill-link'
    $ancestorSkillDir = Join-Path $reparseSkillOutside 'skills\ancestor-skill'
    $ancestorRoleDir = Join-Path $reparseSkillOutside 'agents'
    New-Item -ItemType Directory -Path $ancestorSkillDir, $ancestorRoleDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $ancestorSkillDir 'SKILL.md') -Value "---`nname: ancestor-skill`ndescription: Skip when an ancestor is a reparse point`n---`nDo not catalog through a junction." -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $ancestorRoleDir 'ancestor-role.md') -Value "---`nname: ancestor-role`ndescription: Skip when an ancestor is a reparse point`npermission: ReadOnly`n---`nDo not catalog through a junction." -Encoding UTF8
    $ancestorJunctionCreated = $false
    try {
        New-Item -ItemType Junction -Path $reparseSkillLink -Target $reparseSkillOutside -ErrorAction Stop | Out-Null
        $ancestorJunctionItem = Get-Item -LiteralPath $reparseSkillLink -Force -ErrorAction Stop
        if ($ancestorJunctionItem.LinkType -eq 'Junction' -or (($ancestorJunctionItem.Attributes -band 1024) -ne 0 -and $ancestorJunctionItem.LinkType -eq 'Junction')) {
            $ancestorJunctionCreated = $true
        }
    }
    catch {
        $ancestorJunctionCreated = $false
    }
    if ($ancestorJunctionCreated) {
        try {
            $linkedSkills = Get-SkillsCatalog -Root $reparseSkillLink -ConfigDir ''
            Assert-True ((-not $script:SkillsByName.ContainsKey('ancestor-skill')) -and ($linkedSkills -notlike '*ancestor-skill*')) 'Get-SkillsCatalog listed a skill whose ancestor is a reparse point.'
            $linkedRoles = Get-AgentRolesCatalog -Root $reparseSkillLink -ConfigDir ''
            Assert-True ((-not $script:AgentRolesByName.ContainsKey('ancestor-role')) -and ($linkedRoles -notlike '*ancestor-role*')) 'Get-AgentRolesCatalog listed a role whose ancestor is a reparse point.'
            $realSkills = Get-SkillsCatalog -Root $reparseSkillOutside -ConfigDir ''
            Assert-True ($script:SkillsByName.ContainsKey('ancestor-skill') -and ($realSkills -like '*ancestor-skill*')) 'Get-SkillsCatalog skipped a skill with no reparse ancestor.'
            $realRoles = Get-AgentRolesCatalog -Root $reparseSkillOutside -ConfigDir ''
            Assert-True ($script:AgentRolesByName.ContainsKey('ancestor-role') -and ($realRoles -like '*ancestor-role*')) 'Get-AgentRolesCatalog skipped a role with no reparse ancestor.'
        }
        finally {
            if (Test-Path -LiteralPath $reparseSkillLink) {
                (Get-Item -LiteralPath $reparseSkillLink -Force).Delete()
            }
            $null = Get-SkillsCatalog -Root $workspacePath -ConfigDir $globalCfgDir
            $null = Get-AgentRolesCatalog -Root $workspacePath -ConfigDir $globalCfgDir
        }
    }
    elseif ($env:OS -eq 'Windows_NT') {
        throw 'Junction creation failed on Windows. This assertion must not be skipped in the Windows CI job.'
    }

    # Registered skill keys use forward slashes. A backslash relative path resolves only with -AllowRegisteredSkill.
    $backslashSkillDir = Join-Path $testRoot 'backslash-skill'
    New-Item -ItemType Directory -Path $backslashSkillDir -Force | Out-Null
    $backslashSkillFile = Join-Path $backslashSkillDir 'SKILL.md'
    Set-Content -LiteralPath $backslashSkillFile -Value "---`nname: demo`ndescription: Backslash skill key`n---`nOutside body." -Encoding UTF8
    $backslashSkillFull = (Get-Item -LiteralPath $backslashSkillFile -Force).FullName
    $hadDemoSkillKey = $script:RegisteredSkills.ContainsKey('skills/demo/SKILL.md')
    $priorDemoSkill = $null
    if ($hadDemoSkillKey) { $priorDemoSkill = $script:RegisteredSkills['skills/demo/SKILL.md'] }
    $script:RegisteredSkills['skills/demo/SKILL.md'] = $backslashSkillFull
    try {
        $unswitched = $null
        $unswitchedThrew = $false
        try {
            $unswitched = Resolve-AgentPath -Root $workspacePath -RelativePath 'skills\demo\SKILL.md'
        }
        catch {
            $unswitchedThrew = $true
        }
        $stayedInside = $false
        if ($unswitchedThrew) {
            $stayedInside = $true
        }
        elseif ($unswitched) {
            $stayedInside = ($unswitched -ne $backslashSkillFull) -and (Test-AgentPathWithinRoot -RootPath $workspacePath -TargetPath $unswitched)
        }
        Assert-True $stayedInside 'A backslash skill path escaped the workspace without -AllowRegisteredSkill.'
        $resolvedBackslash = $null
        $backslashThrew = $false
        $backslashMessage = ''
        try {
            $resolvedBackslash = Resolve-AgentPath -Root $workspacePath -RelativePath 'skills\demo\SKILL.md' -AllowRegisteredSkill
        }
        catch {
            $backslashThrew = $true
            $backslashMessage = $_.Exception.Message
        }
        Assert-True ((-not $backslashThrew) -and ($resolvedBackslash -eq $backslashSkillFull)) "Resolve-AgentPath did not resolve a registered skill path that uses backslashes. $backslashMessage"
    }
    finally {
        if ($hadDemoSkillKey) { $script:RegisteredSkills['skills/demo/SKILL.md'] = $priorDemoSkill }
        else { [void]$script:RegisteredSkills.Remove('skills/demo/SKILL.md') }
    }

    # Bounded reader: the same full path is kept once, a 9000-character soul truncates, and a reparse candidate is skipped.
    $boundedDupDir = Join-Path $testRoot 'bounded-dup'
    New-Item -ItemType Directory -Path $boundedDupDir -Force | Out-Null
    $boundedDupSoul = Join-Path $boundedDupDir 'SOUL.md'
    Set-AgentUtf8Content -LiteralPath $boundedDupSoul -Value 'dup-soul-body'
    $boundedDupDirect = Get-BoundedTextFiles -Paths @($boundedDupSoul, $boundedDupSoul) -Tag 'soul'
    $boundedDupDirectCount = @($boundedDupDirect -split '<soul ', 0, 'SimpleMatch').Count - 1
    Assert-True (($boundedDupDirectCount -eq 1) -and $boundedDupDirect.Contains('dup-soul-body')) "A repeated soul path yielded $boundedDupDirectCount blocks."
    $boundedDupCaller = Get-SoulContext -Root $boundedDupDir -ConfigDir $boundedDupDir
    $boundedDupCallerCount = @($boundedDupCaller -split '<soul ', 0, 'SimpleMatch').Count - 1
    Assert-True ($boundedDupCallerCount -eq 1) "Get-SoulContext repeated the soul file shared by root and config dir ($boundedDupCallerCount blocks)."

    $boundedTruncDir = Join-Path $testRoot 'bounded-trunc'
    New-Item -ItemType Directory -Path $boundedTruncDir -Force | Out-Null
    Set-AgentUtf8Content -LiteralPath (Join-Path $boundedTruncDir 'SOUL.md') -Value ('Z' * 9000)
    $boundedTruncSoul = Get-SoulContext -Root $boundedTruncDir -ConfigDir ''
    Assert-True ($boundedTruncSoul.Contains(('Z' * 8000) + "`n...(truncated)") -and $boundedTruncSoul.Contains('</soul>')) 'A 9000-character soul was not truncated with ...(truncated).'
    Assert-True (-not $boundedTruncSoul.Contains('Z' * 8001)) 'Soul truncation kept more than 8000 characters.'

    if ($env:OS -eq 'Windows_NT') {
        $junctionReal = Join-Path $testRoot 'bounded-junction-real'
        $junctionLink = Join-Path $testRoot 'bounded-junction-link'
        New-Item -ItemType Directory -Path $junctionReal -Force | Out-Null
        Set-AgentUtf8Content -LiteralPath (Join-Path $junctionReal 'SOUL.md') -Value 'junction-only-soul'
        $junctionCreated = $false
        try {
            New-Item -ItemType Junction -Path $junctionLink -Target $junctionReal -ErrorAction Stop | Out-Null
            $junctionItem = Get-Item -LiteralPath $junctionLink -Force -ErrorAction Stop
            if (($junctionItem.LinkType -eq 'Junction') -or (($junctionItem.Attributes -band 1024) -ne 0)) {
                $junctionCreated = $true
            }
        }
        catch {
            $junctionCreated = $false
        }
        if (-not $junctionCreated) {
            throw 'Junction creation failed on Windows. This assertion must not be skipped in the Windows CI job.'
        }
        try {
            $junctionSoul = Get-SoulContext -Root $junctionLink -ConfigDir ''
            Assert-True ((-not $junctionSoul) -or (-not $junctionSoul.Contains('junction-only-soul'))) 'A soul behind a junction was loaded.'
            $junctionRealSoul = Get-SoulContext -Root $junctionReal -ConfigDir ''
            Assert-True ($junctionRealSoul.Contains('junction-only-soul')) 'SOUL.md without a reparse ancestor was skipped.'
            $junctionBoth = Get-BoundedTextFiles -Paths @((Join-Path $junctionReal 'SOUL.md'), (Join-Path $junctionLink 'SOUL.md')) -Tag 'soul'
            $junctionCount = @($junctionBoth -split '<soul ', 0, 'SimpleMatch').Count - 1
            Assert-True ($junctionCount -eq 1) "Junction candidate was repeated ($junctionCount soul blocks)."
        }
        finally {
            if (Test-Path -LiteralPath $junctionLink) {
                (Get-Item -LiteralPath $junctionLink -Force).Delete()
            }
        }
    }
    else {
        $symlinkTarget = Join-Path $testRoot 'bounded-symlink-target.md'
        $symlinkRoot = Join-Path $testRoot 'bounded-symlink-root'
        New-Item -ItemType Directory -Path $symlinkRoot -Force | Out-Null
        Set-AgentUtf8Content -LiteralPath $symlinkTarget -Value 'reparse-only-soul'
        $symlinkPath = Join-Path $symlinkRoot 'SOUL.md'
        try {
            New-Item -ItemType SymbolicLink -Path $symlinkPath -Target $symlinkTarget -ErrorAction Stop | Out-Null
        }
        catch {
            throw 'File symlink creation failed. A file symlink is the reparse candidate on this OS.'
        }
        $symlinkItem = Get-Item -LiteralPath $symlinkPath -Force -ErrorAction Stop
        if (($symlinkItem.Attributes -band 1024) -eq 0) {
            throw 'File symlink was not a reparse point.'
        }
        try {
            $symlinkSoul = Get-SoulContext -Root $symlinkRoot -ConfigDir ''
            Assert-True ((-not $symlinkSoul) -or (-not $symlinkSoul.Contains('reparse-only-soul'))) 'A symlinked soul candidate was loaded.'
            $symlinkBoth = Get-BoundedTextFiles -Paths @($symlinkTarget, $symlinkPath) -Tag 'soul'
            $symlinkCount = @($symlinkBoth -split '<soul ', 0, 'SimpleMatch').Count - 1
            Assert-True (($symlinkCount -eq 1) -and $symlinkBoth.Contains('reparse-only-soul')) "Symlink candidate was not skipped ($symlinkCount soul blocks)."
            Assert-True ((Get-Content -LiteralPath $symlinkTarget -Raw -Encoding UTF8) -ceq 'reparse-only-soul') 'Reading the symlink candidate changed its target.'
        }
        finally {
            if (Test-Path -LiteralPath $symlinkPath) {
                (Get-Item -LiteralPath $symlinkPath -Force).Delete()
            }
        }
    }

    # Files under the user config directory stay eligible. They are not sent through the workspace boundary.
    $globalWs = Join-Path $testRoot 'bounded-global-ws'
    $globalCfg = Join-Path (Join-Path $testRoot 'bounded-global-home') '.shellossus'
    New-Item -ItemType Directory -Path $globalWs, $globalCfg -Force | Out-Null
    Set-AgentUtf8Content -LiteralPath (Join-Path $globalCfg 'SOUL.md') -Value 'global-soul-eligible'
    Set-AgentUtf8Content -LiteralPath (Join-Path $globalCfg 'MEMORY.md') -Value 'global-memory-eligible'
    Set-AgentUtf8Content -LiteralPath (Join-Path $globalCfg 'AGENTS.md') -Value 'global-agents-eligible'
    Set-AgentUtf8Content -LiteralPath (Join-Path $globalCfg 'SYSTEM.md') -Value 'global-system-eligible'
    Set-AgentUtf8Content -LiteralPath (Join-Path $globalCfg 'APPEND_SYSTEM.md') -Value 'global-append-eligible'
    $globalSoulPath = Join-Path $globalCfg 'SOUL.md'
    Assert-True (-not (Test-AgentPathWithinRoot -RootPath $globalWs -TargetPath $globalSoulPath)) 'Config-dir soul fixture was inside the workspace.'
    $globalPrompt = Build-SystemPrompt -Root $globalWs -ConfigDir $globalCfg
    Assert-True ($globalPrompt.Contains('global-system-eligible') -and $globalPrompt.Contains('global-append-eligible') -and $globalPrompt.Contains('global-soul-eligible') -and $globalPrompt.Contains('<soul source=') -and $globalPrompt.Contains('global-memory-eligible') -and $globalPrompt.Contains('global-agents-eligible') -and $globalPrompt.Contains('Project instructions from ')) 'A user config directory outside the workspace was dropped.'

    $longSysRoot = Join-Path $testRoot 'bounded-long-sys'
    $longSysCfg = Join-Path $testRoot 'bounded-long-sys-cfg'
    New-Item -ItemType Directory -Path (Join-Path $longSysRoot '.shellossus'), $longSysCfg -Force | Out-Null
    Set-AgentUtf8Content -LiteralPath (Join-Path $longSysRoot '.shellossus/SYSTEM.md') -Value ('Q' * 9000)
    Set-AgentUtf8Content -LiteralPath (Join-Path $longSysCfg 'SYSTEM.md') -Value 'SECOND-SYSTEM-BODY'
    $longSysPrompt = Build-SystemPrompt -Root $longSysRoot -ConfigDir $longSysCfg
    Assert-True ($longSysPrompt.StartsWith('Q' * 9000) -and (-not $longSysPrompt.Contains('...(truncated)')) -and (-not $longSysPrompt.Contains('SECOND-SYSTEM-BODY')) -and (-not $longSysPrompt.Contains('Project instructions from ')) -and (-not $longSysPrompt.Contains('You are Shellossus'))) 'SYSTEM.md changed shape, truncated at 8000 chars, or lost first-file precedence.'

    $longAppendRoot = Join-Path $testRoot 'bounded-long-append'
    $longAppendCfg = Join-Path $testRoot 'bounded-long-append-cfg'
    New-Item -ItemType Directory -Path (Join-Path $longAppendRoot '.shellossus'), $longAppendCfg -Force | Out-Null
    Set-AgentUtf8Content -LiteralPath (Join-Path $longAppendCfg 'APPEND_SYSTEM.md') -Value ('A' * 9000)
    Set-AgentUtf8Content -LiteralPath (Join-Path $longAppendRoot '.shellossus/APPEND_SYSTEM.md') -Value 'APPEND-SECOND-BODY'
    $longAppendPrompt = Build-SystemPrompt -Root $longAppendRoot -ConfigDir $longAppendCfg
    $longAppendAt = $longAppendPrompt.IndexOf('A' * 9000)
    $longAppendSecond = $longAppendPrompt.IndexOf('APPEND-SECOND-BODY')
    Assert-True ($longAppendPrompt.Contains('You are Shellossus') -and ($longAppendAt -ge 0) -and ($longAppendSecond -gt $longAppendAt) -and (-not $longAppendPrompt.Contains('...(truncated)')) -and (-not $longAppendPrompt.Contains('Project instructions from '))) 'APPEND_SYSTEM.md changed shape or truncated at 8000 chars.'

    $agentsShape = Get-AgentsContext -Root $workspacePath -ConfigDir ''
    Assert-True ($agentsShape.Contains('Project instructions from ') -and $agentsShape.Contains('Always use snake_case.')) 'AGENTS.md prose shape changed.'

    Set-Content -LiteralPath (Join-Path $workspacePath 'SOUL.md') -Value "# Agent Soul`nBe precise and helpful." -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $workspacePath 'MEMORY.md') -Value "# Project Memory`n- Use ASCII everywhere" -Encoding UTF8
    $script:bannerLines = @()
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor)
        $text = ($Object | ForEach-Object { [string]$_ }) -join ' '
        $script:bannerLines += $text
    }
    try {
        Write-TuiStartupBanner -RootPath $workspacePath -ConfigDir $globalCfgDir -Model 'banner-model'
    }
    finally {
        Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
    }
    $bannerText = Strip-AnsiCodes -Text ($script:bannerLines -join "`n")
    $bannerSoulAt = $bannerText.IndexOf('SOUL.md')
    $bannerMemoryAt = $bannerText.IndexOf('MEMORY.md')
    $bannerAgentsAt = $bannerText.IndexOf('AGENTS.md')
    Assert-True (($bannerSoulAt -ge 0) -and ($bannerMemoryAt -gt $bannerSoulAt) -and ($bannerAgentsAt -gt $bannerMemoryAt)) 'Startup banner no longer names SOUL.md, MEMORY.md, and AGENTS.md.'
}
finally {
    Remove-TestEnvironment -Env $envData
}
