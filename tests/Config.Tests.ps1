$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\TestHelpers.ps1"

$envData = New-TestEnvironment
$testRoot = $envData.TestRoot
$workspacePath = $envData.Workspace

try {
    # Config is parsed as data; embedded PowerShell expressions stay literal.
    $configPath = Join-Path $testRoot '.env'
    Save-AgentConfig -Path $configPath -Config @{
        SHELLOSSUS_BASE_URL = 'https://example.invalid/v1'
        SHELLOSSUS_MODEL = 'test-model'
        SHELLOSSUS_API_KEY = 'fake=key#$(throw injected)'
        SHELLOSSUS_WORKSPACE = 'C:\folder with spaces'
    }
    $loadedConfig = Read-AgentConfig -Path $configPath
    Assert-True ($loadedConfig.SHELLOSSUS_API_KEY -eq 'fake=key#$(throw injected)') 'Config value was corrupted or evaluated.'
    Assert-True ($loadedConfig.SHELLOSSUS_WORKSPACE -eq 'C:\folder with spaces') 'Config path changed.'
    Assert-True (Test-AgentConfigPrivacy -Path $configPath) 'Saved credential file did not pass its privacy check.'
    if ($env:OS -ne 'Windows_NT') {
        Assert-True ([int](Get-Item -LiteralPath $configPath -Force).UnixFileMode -eq 384) 'Saved key did not have owner-only permissions.'
        $shared = Join-Path $testRoot 'shared-config'
        New-Item -ItemType Directory -Path $shared | Out-Null
        Set-ItemProperty -LiteralPath $shared -Name UnixFileMode -Value 511
        $unsafe = Join-Path $shared '.env'
        $refused = $false
        try { Save-AgentConfig -Path $unsafe -Config $loadedConfig }
        catch {
            if ($_.Exception.Message -notlike '*private API key storage*') { throw }
            $refused = $true
        }
        Assert-True ($refused -and @(Get-ChildItem -LiteralPath $shared -Force).Count -eq 0) 'An unsafe save wrote a key or left a staged file.'
    }
    & {
        $processIdentity = @{ ReturnValue = 0; Sid = 'S-1-5-21-1-2-3-500' }
        $aclFixture = @{ Sddl = 'O:S-1-5-21-1-2-3-500G:SYD:AI(A;ID;FA;;;SY)(A;ID;FA;;;BA)(A;ID;FA;;;S-1-5-21-1-2-3-500)' }
        function Get-Acl { return $aclFixture }
        function Invoke-CimMethod {
            param($Query, $MethodName)
            Assert-True ($Query -like "*ProcessId = $PID" -and $MethodName -eq 'GetOwnerSid') 'Privacy check did not query its own process SID.'
            return $processIdentity
        }
        function ConvertFrom-SddlString {
            param($Sddl)
            Assert-True ($Sddl -eq 'O:LA') 'Privacy check did not resolve the abbreviated user SID.'
            return @{ RawDescriptor = @{ Owner = @{ Value = 'S-1-5-21-1-2-3-500' } } }
        }
        Assert-True (Test-AgentPrivateWindowsAcl -Path 'fixture') 'Private Windows ACL was rejected.'

        $adminOwned = 'O:BAG:S-1-5-21-1-2-3-513D:(A;OICIID;FA;;;SY)(A;OICIID;FA;;;BA)(A;OICIID;FA;;;LA)'
        $aclFixture.Sddl = $adminOwned
        Assert-True (Test-AgentPrivateWindowsAcl -Path 'fixture') 'Administrators-owned ACL for the current user was rejected.'
        $processIdentity.Sid = 'S-1-5-21-1-2-3-501'
        Assert-True (-not (Test-AgentPrivateWindowsAcl -Path 'fixture')) 'Administrators-owned ACL granted access to a different user.'
        $processIdentity.Sid = 'S-1-5-21-1-2-3-500'
        $aclFixture.Sddl = $adminOwned + '(A;ID;FR;;;S-1-5-32-545)'
        Assert-True (-not (Test-AgentPrivateWindowsAcl -Path 'fixture')) 'Windows ACL granted read access to another principal.'
        $aclFixture.Sddl = 'O:BAG:SYD:NO_ACCESS_CONTROL'
        Assert-True (-not (Test-AgentPrivateWindowsAcl -Path 'fixture')) 'Null Windows DACL was accepted as private.'
    }
    $absentConfig = Read-AgentConfig -Path (Join-Path $testRoot 'missing.env')
    Assert-True ($absentConfig.Count -eq 0) 'Missing config should produce empty settings.'

    # Credential and secret file protection (.env and custom ConfigPath).
    Set-Content -LiteralPath (Join-Path $workspacePath '.env') -Value 'SECRET=hidden' -Encoding UTF8
    $call = @{ id = 'cfg-env'; function = @{ name = 'read_file'; arguments = '{"path":".env"}' } }
    $result = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ([bool]$result.error) 'Agent must not read .env.'

    $customCfg = Join-Path $workspacePath 'custom.cfg'
    Set-Content -LiteralPath $customCfg -Value 'SHELLOSSUS_API_KEY="secret"' -Encoding UTF8
    $script:AgentConfigPath = Format-ConfigPath -Path (Join-Path $workspacePath '.\custom.cfg')
    $call.function.arguments = '{"path":"custom.cfg"}'
    $result = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($result.error -like '*credential*') 'Agent must not read custom ConfigPath.'

    # Workspace boundary enforcement.
    Set-Content -LiteralPath (Join-Path $testRoot 'outside.txt') -Value 'private' -Encoding UTF8
    $call.function.arguments = '{"path":"../outside.txt"}'
    $result = Invoke-AgentTool -Root $workspacePath -Call $call | ConvertFrom-Json
    Assert-True ($result.error -like '*outside*') 'Workspace escape was not rejected.'

    # Error formatting helper.
    $errText = Format-AgentError -ErrorRecord @{ Exception = @{ Message = 'HTTP 400' }; ErrorDetails = @{ Message = '{"error":{"message":"Bad model"}}' } }
    Assert-True ($errText -eq 'HTTP 400 (Bad model)') 'Format-AgentError failed.'

    # Only SHELLOSSUS_* keys are configuration. An unknown key is rejected, and a missing file stays empty.
    $badKeyFile = Join-Path $testRoot 'bad-key.env'
    Set-Content -LiteralPath $badKeyFile -Value 'OTHER_MODEL="nope"' -Encoding UTF8
    $badKeyThrew = $false
    try {
        $null = Read-AgentConfig -Path $badKeyFile
    }
    catch {
        if ($_.Exception.Message -like '*Invalid config entry*') { $badKeyThrew = $true }
    }
    Assert-True $badKeyThrew 'Unsupported config key was accepted.'

    $fakeUserHome = Join-Path $testRoot 'user-home'
    $otherCfgDir = Join-Path $fakeUserHome 'other-agent'
    New-Item -ItemType Directory -Path $otherCfgDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $otherCfgDir '.env') -Value 'SHELLOSSUS_MODEL="from-other-dir"' -Encoding UTF8
    $defaultShellossusCfg = Join-Path (Join-Path $fakeUserHome '.shellossus') '.env'
    $missingCfg = Read-AgentConfig -Path $defaultShellossusCfg
    Assert-True ($missingCfg.Count -eq 0) 'Missing .shellossus/.env must stay empty.'

    # Regression: Format-ConfigPath resolves existing ancestor and strips .\ segments when intermediate directories do not exist.
    $deepUncreated = Format-ConfigPath -Path (Join-Path $workspacePath '.\uncreated-dir\nested\custom.cfg')
    $expectedDeep = Join-Path (Join-Path (Join-Path (Get-Item -LiteralPath $workspacePath -Force).FullName 'uncreated-dir') 'nested') 'custom.cfg'
    Assert-True ($deepUncreated -eq $expectedDeep -and (-not $deepUncreated.Contains('.\')) -and (-not $deepUncreated.Contains('./'))) "Format-ConfigPath did not normalize uncreated intermediate directories: $deepUncreated"

    # Regression: Test-IsSecretFile catches NTFS Alternate Data Streams (::$DATA) and trailing dots/spaces.
    $adsEnvItem = [pscustomobject]@{ PSIsContainer = $false; Name = '.env::$DATA'; FullName = (Join-Path $workspacePath '.env::$DATA') }
    $dotEnvItem = [pscustomobject]@{ PSIsContainer = $false; Name = '.env. '; FullName = (Join-Path $workspacePath '.env. ') }
    $adsCfgItem = [pscustomobject]@{ PSIsContainer = $false; Name = 'custom.cfg::$DATA'; FullName = ($script:AgentConfigPath + '::$DATA') }
    Assert-True (Test-IsSecretFile $adsEnvItem) 'Test-IsSecretFile missed .env::$DATA.'
    Assert-True (Test-IsSecretFile $dotEnvItem) 'Test-IsSecretFile missed .env with trailing dot/space.'
    Assert-True (Test-IsSecretFile $adsCfgItem) 'Test-IsSecretFile missed custom.cfg::$DATA.'

    # Regression: Resolve-AgentPath rejects paths with colons after optional drive prefix (NTFS ADS syntax).
    $adsPathRejected = $false
    try {
        $null = Resolve-AgentPath -Root $workspacePath -RelativePath '.env::$DATA'
    }
    catch {
        $adsPathRejected = ($_.Exception.Message -like '*Invalid path syntax*')
    }
    Assert-True $adsPathRejected 'Resolve-AgentPath did not reject NTFS Alternate Data Stream path syntax.'

    # Task 5: Test-ValidAgentBaseUrl allows HTTPS and loopback HTTP (localhost, 127.0.0.1, ::1), rejects remote HTTP and malformed URLs.
    foreach ($validUrl in @(
        'https://api.openai.com/v1',
        'https://gateway.corp.internal:8443/v1',
        'http://localhost:11434/v1',
        'http://LOCALHOST:11434/v1',
        'http://127.0.0.1:8000/v1',
        'http://[::1]:11434/v1',
        'http://[0:0:0:0:0:0:0:1]:8080/v1'
    )) {
        Assert-True (Test-ValidAgentBaseUrl -Url $validUrl) "Test-ValidAgentBaseUrl rejected valid base URL: $validUrl"
    }
    foreach ($invalidUrl in @(
        '',
        'ftp://localhost:11434/v1',
        'http://example.invalid/v1',
        'http://192.168.1.10:11434/v1',
        'http://10.0.0.1:8000/v1',
        'http://user:pass@localhost:11434/v1',
        'http://localhost:11434/v1?key=secret',
        'http://localhost:11434/v1#frag',
        'http://localhost:11434/v1/chat/completions',
        'http://localhost:11434/v1/models',
        'https://example.invalid/v1/chat/completions',
        'https://example.invalid/v1/models'
    )) {
        Assert-True (-not (Test-ValidAgentBaseUrl -Url $invalidUrl)) "Test-ValidAgentBaseUrl accepted invalid base URL: $invalidUrl"
    }

    # Task 5: Update-AgentConfigOptionalKey persists SHELLOSSUS_MODEL, SHELLOSSUS_CONTEXT_WINDOW, SHELLOSSUS_COMPACT_THRESHOLD, and SHELLOSSUS_THEME,
    # and Invoke-ReplContextCommand persists context limits to $script:AgentConfigPath.
    Assert-True (-not (Update-AgentConfigOptionalKey -Path (Join-Path $testRoot 'nonexistent-dir\missing.env') -Key 'SHELLOSSUS_MODEL' -Value 'x')) 'Update-AgentConfigOptionalKey should return false when config file does not exist.'
    Assert-True (Update-AgentConfigOptionalKey -Path $configPath -Key 'SHELLOSSUS_MODEL' -Value 'persisted-model') 'Update-AgentConfigOptionalKey failed for SHELLOSSUS_MODEL.'
    Assert-True (Update-AgentConfigOptionalKey -Path $configPath -Key 'SHELLOSSUS_THEME' -Value 'nord') 'Update-AgentConfigOptionalKey failed for SHELLOSSUS_THEME.'
    $script:AgentConfigPath = $configPath
    Invoke-ReplContextCommand -State @{ messages = @() } -CtxArg '64k 48k'
    $null = Set-AgentContextLimits -WindowSpec '128k' -CompactSpec '75%'
    $reloadedAfterUpdates = Read-AgentConfig -Path $configPath
    Assert-True ($reloadedAfterUpdates.SHELLOSSUS_MODEL -eq 'persisted-model') 'SHELLOSSUS_MODEL was not persisted by Update-AgentConfigOptionalKey.'
    Assert-True ($reloadedAfterUpdates.SHELLOSSUS_THEME -eq 'nord') 'SHELLOSSUS_THEME was not persisted by Update-AgentConfigOptionalKey.'
    Assert-True ($reloadedAfterUpdates.SHELLOSSUS_CONTEXT_WINDOW -eq '64000' -and $reloadedAfterUpdates.SHELLOSSUS_COMPACT_THRESHOLD -eq '48000') 'Invoke-ReplContextCommand did not persist SHELLOSSUS_CONTEXT_WINDOW and SHELLOSSUS_COMPACT_THRESHOLD.'

    # Task 7: Test-IsLoopbackBaseUrl detects valid loopback endpoints and rejects remote or invalid endpoints.
    Assert-True (Test-IsLoopbackBaseUrl -Url 'http://localhost:11434/v1') 'Test-IsLoopbackBaseUrl rejected http://localhost:11434/v1.'
    Assert-True (Test-IsLoopbackBaseUrl -Url 'http://127.0.0.1:8000/v1') 'Test-IsLoopbackBaseUrl rejected http://127.0.0.1:8000/v1.'
    Assert-True (Test-IsLoopbackBaseUrl -Url 'http://[::1]:11434/v1') 'Test-IsLoopbackBaseUrl rejected http://[::1]:11434/v1.'
    Assert-True (-not (Test-IsLoopbackBaseUrl -Url 'https://api.openai.com/v1')) 'Test-IsLoopbackBaseUrl accepted non-loopback https://api.openai.com/v1.'
    Assert-True (-not (Test-IsLoopbackBaseUrl -Url 'http://example.invalid/v1')) 'Test-IsLoopbackBaseUrl accepted invalid remote HTTP URL.'

    # Task 22: Get-AgentUserRoot is the shared home directory. Test-IsLoopbackHost is the shared loopback host check.
    Assert-True ([bool](Get-AgentUserRoot)) 'Get-AgentUserRoot returned an empty path.'
    Assert-True (Test-IsLoopbackHost -HostName 'localhost') 'Test-IsLoopbackHost rejected localhost.'
    Assert-True (Test-IsLoopbackHost -HostName '127.0.0.1') 'Test-IsLoopbackHost rejected 127.0.0.1.'
    Assert-True (Test-IsLoopbackHost -HostName '::1') 'Test-IsLoopbackHost rejected ::1.'
    Assert-True (Test-IsLoopbackHost -HostName '[::1]') 'Test-IsLoopbackHost rejected bracketed ::1.'
    Assert-True (Test-IsLoopbackHost -HostName '0:0:0:0:0:0:0:1') 'Test-IsLoopbackHost rejected expanded IPv6 loopback.'
    Assert-True (Test-IsLoopbackHost -HostName 'LOCALHOST') 'Test-IsLoopbackHost rejected LOCALHOST.'
    Assert-True (-not (Test-IsLoopbackHost -HostName 'example.com')) 'Test-IsLoopbackHost accepted example.com.'
    Assert-True (-not (Test-IsLoopbackHost -HostName '0.0.0.0')) 'Test-IsLoopbackHost accepted 0.0.0.0.'
    Assert-True (-not (Test-IsLoopbackHost -HostName 'foo.localhost')) 'Test-IsLoopbackHost accepted foo.localhost.'
    Assert-True (-not (Test-IsLoopbackHost -HostName 'printer.local')) 'Test-IsLoopbackHost accepted printer.local.'
    Assert-True (-not (Test-IsLoopbackHost -HostName 'metadata.google.internal')) 'Test-IsLoopbackHost accepted metadata.google.internal.'
    Assert-True (Test-ValidAgentBaseUrl -Url 'http://127.0.0.1:11434/v1') 'Test-ValidAgentBaseUrl rejected http://127.0.0.1:11434/v1.'
    Assert-True (-not (Test-ValidAgentBaseUrl -Url 'http://example.com')) 'Test-ValidAgentBaseUrl accepted http://example.com.'

    # Set-AgentUtf8Content writes BOM-less UTF-8 for empty, pure ASCII, and non-ASCII Unicode strings.
    $utf8Path = Join-Path $testRoot 'utf8-nobom.txt'
    Set-AgentUtf8Content -LiteralPath $utf8Path -Value ''
    $emptyRead = Get-Content -LiteralPath $utf8Path -Raw -Encoding UTF8
    if ($null -eq $emptyRead) { $emptyRead = '' }
    Assert-True ($emptyRead -ceq '' -and (Get-Item -LiteralPath $utf8Path -Force).Length -eq 0) 'Set-AgentUtf8Content empty string wrote unexpected bytes.'

    Set-AgentUtf8Content -LiteralPath $utf8Path -Value 'ascii-no-bom'
    Assert-True ((Get-Content -LiteralPath $utf8Path -Raw -Encoding UTF8) -ceq 'ascii-no-bom') 'Set-AgentUtf8Content ASCII roundtrip failed.'
    Assert-True ((Get-Item -LiteralPath $utf8Path -Force).Length -eq 12) 'Set-AgentUtf8Content ASCII string included a BOM or wrong byte length.'

    $unicodeVal = ([string][char]0x0442) + ([string][char]0x0435) + ([string][char]0x0441) + ([string][char]0x0442)
    Set-AgentUtf8Content -LiteralPath $utf8Path -Value $unicodeVal
    Assert-True ((Get-Content -LiteralPath $utf8Path -Raw -Encoding UTF8) -ceq $unicodeVal) 'Set-AgentUtf8Content Unicode roundtrip failed.'
    Assert-True ((Get-Item -LiteralPath $utf8Path -Force).Length -eq 8) 'Set-AgentUtf8Content Unicode string included a BOM or wrong byte length.'

    # Regression: Test-AgentPathWithinRoot and Get-WorkspaceRelativePath normalize trailing slashes, match Windows drive paths case-insensitively, and keep POSIX paths case-sensitive.
    Assert-True ((Get-WorkspaceRelativePath -Root $workspacePath -FullPath $workspacePath) -eq '.') 'Get-WorkspaceRelativePath did not return . for exact workspace root.'
    Assert-True ((Get-WorkspaceRelativePath -Root ($workspacePath + '/') -FullPath $workspacePath) -eq '.') 'Get-WorkspaceRelativePath did not return . when Root has trailing slash.'
    Assert-True ((Get-WorkspaceRelativePath -Root $workspacePath -FullPath ($workspacePath + '/')) -eq '.') 'Get-WorkspaceRelativePath did not return . when FullPath has trailing slash.'
    Assert-True ((Get-WorkspaceRelativePath -Root $workspacePath -FullPath (Join-Path (Join-Path $workspacePath 'sub') 'file.txt')) -eq 'sub/file.txt') 'Get-WorkspaceRelativePath did not return forward-slash relative path for nested file.'
    $savedOs = $env:OS
    try {
        $env:OS = 'Windows_NT'
        Assert-True (Test-AgentPathWithinRoot -RootPath 'C:\Workspace\Project\' -TargetPath 'C:\Workspace\Project') 'Test-AgentPathWithinRoot failed for trailing-slash root path on Windows.'
        Assert-True (Test-AgentPathWithinRoot -RootPath 'C:\Workspace\Project' -TargetPath 'c:\workspace\project') 'Test-AgentPathWithinRoot failed for case-variant exact root on Windows.'
        Assert-True (Test-AgentPathWithinRoot -RootPath 'C:\Workspace\Project\' -TargetPath 'C:\Workspace\Project\sub\file.txt') 'Test-AgentPathWithinRoot failed for child path on Windows.'
        Assert-True (Test-AgentPathWithinRoot -RootPath 'C:\Workspace\Project' -TargetPath 'c:\workspace\project\sub\file.txt') 'Test-AgentPathWithinRoot failed for case-variant child path on Windows.'
        Assert-True (Test-AgentPathWithinRoot -RootPath 'C:\Workspace\Project' -TargetPath 'c:\workspace\project/sub/file.txt') 'Test-AgentPathWithinRoot failed for case-variant forward-slash child path on Windows.'
        Assert-True (-not (Test-AgentPathWithinRoot -RootPath 'C:\Workspace\Project' -TargetPath 'c:\workspace\project_other\file.txt')) 'Test-AgentPathWithinRoot accepted sibling prefix path on Windows.'
        Assert-True (-not (Test-AgentPathWithinRoot -RootPath '/tmp/workspace' -TargetPath '/tmp/WORKSPACE/file.txt')) 'Test-AgentPathWithinRoot accepted case-variant POSIX path on Windows.'
        Assert-True ((Get-WorkspaceRelativePath -Root 'C:\repo\work' -FullPath 'c:\Repo\Work') -eq '.') 'Get-WorkspaceRelativePath failed for case-variant Windows drive root.'
        Assert-True ((Get-WorkspaceRelativePath -Root 'C:\repo\work\' -FullPath 'c:\Repo\Work\') -eq '.') 'Get-WorkspaceRelativePath failed for trailing-slash case-variant Windows drive root.'
        Assert-True ((Get-WorkspaceRelativePath -Root 'C:\repo\work' -FullPath 'c:\Repo\Work\src\a.ps1') -eq 'src/a.ps1') 'Get-WorkspaceRelativePath failed for case-variant Windows drive nested path.'
        Assert-True ((Get-WorkspaceRelativePath -Root '/tmp/workspace' -FullPath '/tmp/WORKSPACE/file.txt') -eq '/tmp/WORKSPACE/file.txt') 'Get-WorkspaceRelativePath stripped case-variant POSIX prefix on Windows.'

        $env:OS = ''
        Assert-True (Test-AgentPathWithinRoot -RootPath '/workspace/Project/' -TargetPath '/workspace/Project') 'Test-AgentPathWithinRoot failed for trailing-slash root path on Unix.'
        Assert-True (Test-AgentPathWithinRoot -RootPath '/workspace/Project' -TargetPath '/workspace/Project/sub/file.txt') 'Test-AgentPathWithinRoot failed for exact-case child path on Unix.'
        Assert-True (-not (Test-AgentPathWithinRoot -RootPath '/workspace/Project' -TargetPath '/workspace/project/sub/file.txt')) 'Test-AgentPathWithinRoot accepted wrong-case path on Unix.'
        Assert-True ((Get-WorkspaceRelativePath -Root '/workspace/Project/' -FullPath '/workspace/Project') -eq '.') 'Get-WorkspaceRelativePath failed for trailing-slash root on Unix.'
        Assert-True ((Get-WorkspaceRelativePath -Root '/workspace/Project' -FullPath '/workspace/Project/sub/file.txt') -eq 'sub/file.txt') 'Get-WorkspaceRelativePath failed for exact-case child path on Unix.'
        Assert-True ((Get-WorkspaceRelativePath -Root '/workspace/Project' -FullPath '/workspace/project/sub/file.txt') -eq '/workspace/project/sub/file.txt') 'Get-WorkspaceRelativePath stripped wrong-case prefix on Unix.'
    }
    finally {
        $env:OS = $savedOs
    }

    # Resolve-AgentWriteTarget is the single write-target check for new files.
    $missingTarget = Resolve-AgentWriteTarget -Root $workspacePath -RelativePath 'sub/new.txt'
    $missingAncestor = Resolve-ExistingPathAncestor -Root $workspacePath -RelativePath 'sub'
    $missingNames = @($missingAncestor.missing_names)
    $dirsToCreate = @($missingTarget.dirs_to_create)
    $lastDir = [string]$dirsToCreate[$dirsToCreate.Count - 1]
    Assert-True ($missingTarget.exists -eq $false) 'Resolve-AgentWriteTarget reported an existing file for sub/new.txt.'
    Assert-True ($missingTarget.leaf -eq 'new.txt') 'Resolve-AgentWriteTarget leaf was not new.txt.'
    Assert-True ($missingNames.Count -eq 1 -and [string]$missingNames[0] -eq 'sub') 'Resolve-ExistingPathAncestor missing_names was not sub.'
    Assert-True ($dirsToCreate.Count -eq $missingNames.Count -and (Split-Path -Path $lastDir -Leaf) -eq [string]$missingNames[0]) 'dirs_to_create was not the path equivalent of missing_names.'
    Assert-True (Test-AgentPathWithinRoot -RootPath $workspacePath -TargetPath $lastDir) 'dirs_to_create did not end in a path under the workspace.'
    Assert-True ((Split-Path -Path ([string]$missingTarget.full_path) -Leaf) -eq 'new.txt') 'full_path did not end with new.txt.'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $workspacePath 'sub'))) 'Resolve-AgentWriteTarget created the missing parent directory.'

    $beforeBadSegments = @((Get-ChildItem -LiteralPath $workspacePath -Force | ForEach-Object { $_.Name }) | Sort-Object)
    foreach ($badSegment in @(
        @{ Path = 'CON'; Message = 'Reserved file name.' },
        @{ Path = 'foo.'; Message = 'Invalid file name.' },
        @{ Path = 'a:b'; Message = 'Invalid file name.' }
    )) {
        $segmentThrew = $false
        $segmentMessage = ''
        try {
            Test-ValidPathSegment -Segment ([string]$badSegment.Path) -Kind File
        }
        catch {
            $segmentThrew = $true
            $segmentMessage = [string]$_.Exception.Message
        }
        Assert-True ($segmentThrew -and $segmentMessage -eq [string]$badSegment.Message) "Test-ValidPathSegment file segment $($badSegment.Path) returned: $segmentMessage"
        $writeThrew = $false
        $writeMessage = ''
        try {
            $null = Resolve-AgentWriteTarget -Root $workspacePath -RelativePath ([string]$badSegment.Path)
        }
        catch {
            $writeThrew = $true
            $writeMessage = [string]$_.Exception.Message
        }
        Assert-True $writeThrew "Resolve-AgentWriteTarget did not throw for segment $($badSegment.Path)."
        if ([string]$badSegment.Path -eq 'a:b') {
            Assert-True ($writeMessage.Length -gt 0) 'Resolve-AgentWriteTarget segment a:b threw an empty error.'
        }
        else {
            Assert-True ($writeMessage -eq [string]$badSegment.Message) "Resolve-AgentWriteTarget segment $($badSegment.Path) returned: $writeMessage"
        }
    }
    $dirConThrew = $false
    $dirConMessage = ''
    try { Test-ValidPathSegment -Segment 'CON' -Kind Directory }
    catch { $dirConThrew = $true; $dirConMessage = [string]$_.Exception.Message }
    Assert-True ($dirConThrew -and $dirConMessage -eq 'Invalid directory name.') "Directory segment CON returned: $dirConMessage"
    $dirDotThrew = $false
    $dirDotMessage = ''
    try { Test-ValidPathSegment -Segment 'foo.' -Kind Directory }
    catch { $dirDotThrew = $true; $dirDotMessage = [string]$_.Exception.Message }
    Assert-True ($dirDotThrew -and $dirDotMessage -eq 'Invalid directory name.') "Directory segment foo. returned: $dirDotMessage"
    $dirColonThrew = $false
    $dirColonMessage = ''
    try { Test-ValidPathSegment -Segment 'a:b' -Kind Directory }
    catch { $dirColonThrew = $true; $dirColonMessage = [string]$_.Exception.Message }
    Assert-True ($dirColonThrew -and $dirColonMessage -eq 'Invalid directory name.') "Directory segment a:b returned: $dirColonMessage"
    $afterBadSegments = @((Get-ChildItem -LiteralPath $workspacePath -Force | ForEach-Object { $_.Name }) | Sort-Object)
    Assert-True (($beforeBadSegments -join '|') -ceq ($afterBadSegments -join '|')) 'A rejected path segment created a file.'

    $savedSecretConfig = $script:AgentConfigPath
    try {
        $script:AgentConfigPath = Format-ConfigPath -Path (Join-Path $workspacePath 'secrets.txt')
        $secretThrew = $false
        $secretMessage = ''
        try {
            $null = Resolve-AgentWriteTarget -Root $workspacePath -RelativePath 'secrets.txt'
        }
        catch {
            $secretThrew = $true
            $secretMessage = [string]$_.Exception.Message
        }
        Assert-True ($secretThrew -and $secretMessage -eq 'Agent tools cannot write credential configuration files.') "Custom config leaf secrets.txt returned: $secretMessage"
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $workspacePath 'secrets.txt'))) 'Custom config rejection created secrets.txt.'
    }
    finally {
        $script:AgentConfigPath = $savedSecretConfig
    }

    foreach ($secretName in @('.env', '.env.local')) {
        $envThrew = $false
        $envMessage = ''
        try {
            $null = Resolve-AgentWriteTarget -Root $workspacePath -RelativePath $secretName
        }
        catch {
            $envThrew = $true
            $envMessage = [string]$_.Exception.Message
        }
        Assert-True ($envThrew -and $envMessage -eq 'Agent tools cannot write credential configuration files.') "Secret name $secretName returned: $envMessage"
    }
    $exampleTarget = Resolve-AgentWriteTarget -Root $workspacePath -RelativePath '.env.example'
    Assert-True ($exampleTarget.leaf -eq '.env.example' -and $exampleTarget.exists -eq $false) '.env.example was rejected or treated as an existing file.'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $workspacePath '.env.example'))) '.env.example was created by the resolver.'

    $junctionOutside = Join-Path $testRoot 'junction-outside'
    $junctionLink = Join-Path $workspacePath 'linked-parent'
    New-Item -ItemType Directory -Path $junctionOutside -Force | Out-Null
    $junctionCreated = $false
    try {
        New-Item -ItemType Junction -Path $junctionLink -Target $junctionOutside -ErrorAction Stop | Out-Null
        $junctionItem = Get-Item -LiteralPath $junctionLink -Force -ErrorAction Stop
        if ($junctionItem.LinkType -eq 'Junction' -or (($junctionItem.Attributes -band 1024) -ne 0 -and $junctionItem.LinkType -eq 'Junction')) {
            $junctionCreated = $true
        }
    }
    catch {
        $junctionCreated = $false
    }
    if ($junctionCreated) {
        try {
            Set-Content -LiteralPath (Join-Path $junctionOutside 'inside.txt') -Value 'inside' -Encoding UTF8 -NoNewline
            $ancestorThrew = $false
            $ancestorMessage = ''
            try {
                $null = Resolve-AgentPath -Root $workspacePath -RelativePath 'linked-parent/inside.txt'
            }
            catch {
                $ancestorThrew = $true
                $ancestorMessage = [string]$_.Exception.Message
            }
            Assert-True ($ancestorThrew -and $ancestorMessage -eq 'Reparse points are not allowed.') "Resolve-AgentPath reparse ancestor returned: $ancestorMessage"
            Assert-True ((Get-Content -LiteralPath (Join-Path $junctionOutside 'inside.txt') -Raw -Encoding UTF8) -ceq 'inside') 'Resolve-AgentPath changed a file under a reparse ancestor.'
            $junctionThrew = $false
            $junctionMessage = ''
            try {
                $null = Resolve-AgentWriteTarget -Root $workspacePath -RelativePath 'linked-parent/new.txt'
            }
            catch {
                $junctionThrew = $true
                $junctionMessage = [string]$_.Exception.Message
            }
            Assert-True ($junctionThrew -and $junctionMessage -eq 'Reparse points are not allowed.') "Junction ancestor returned: $junctionMessage"
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $junctionOutside 'new.txt'))) 'Junction ancestor rejection created a file in the link target.'
        }
        finally {
            if (Test-Path -LiteralPath $junctionLink) {
                (Get-Item -LiteralPath $junctionLink -Force).Delete()
            }
        }
    }
    elseif ($env:OS -eq 'Windows_NT') {
        throw 'Junction creation failed on Windows. This assertion must not be skipped in the Windows CI job.'
    }

    # A custom config filename that write_file rejects must not be offered as instructions_required.
    $savedPreviewPerm = $script:AgentPermission
    $savedPreviewMode = $script:OutputMode
    $savedPreviewCfg = $script:AgentConfigPath
    $previewDir = Join-Path $workspacePath 'preview-scope'
    New-Item -ItemType Directory -Path $previewDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $previewDir 'AGENTS.md') -Value 'Preview scope rule.' -Encoding UTF8
    try {
        $script:AgentPermission = 'AutoEdit'
        $script:OutputMode = 'json'
        $script:AgentConfigPath = Format-ConfigPath -Path (Join-Path $previewDir 'secrets.txt')
        $script:previewReplied = $false
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $reply = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'done' } }) }
            if (-not $script:previewReplied) {
                $script:previewReplied = $true
                $reply = @{
                    choices = @(@{
                        finish_reason = 'tool_calls'
                        message = @{
                            content = ''
                            tool_calls = @(@{
                                id = 'cfg-write'
                                type = 'function'
                                function = @{ name = 'write_file'; arguments = '{"path":"preview-scope/secrets.txt","content":"nope"}' }
                            })
                        }
                    })
                }
            }
            $json = $reply | ConvertTo-Json -Depth 12 -Compress
            Set-Content -LiteralPath $OutFile -Value $json -Encoding UTF8 -NoNewline
        }
        $previewState = @{ messages = @(@{ role = 'system'; content = 'sys' }, @{ role = 'user'; content = 'Write the config.' }) }
        Invoke-AgentTurn -State $previewState -Endpoint 'https://example.invalid/v1/chat/completions' -ModelId 'test-model' -ApiKey 'fake' -Root $workspacePath -Steps 3
        $toolMsgs = @($previewState.messages | Where-Object { $_.role -eq 'tool' })
        Assert-True ($toolMsgs.Count -eq 1) 'Custom config write did not return exactly one tool result.'
        $toolRes = $toolMsgs[0].content | ConvertFrom-Json
        Assert-True ($toolRes.error -eq 'Agent tools cannot write credential configuration files.') "Custom config write preview returned: $($toolMsgs[0].content)"
        Assert-True ([string]$toolMsgs[0].content -notlike '*instructions_required*') 'Custom config path received instructions_required.'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $previewDir 'secrets.txt'))) 'Custom config preview created secrets.txt.'
    }
    finally {
        Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
        $script:AgentPermission = $savedPreviewPerm
        $script:OutputMode = $savedPreviewMode
        $script:AgentConfigPath = $savedPreviewCfg
        $script:previewReplied = $false
    }

    # Regression (Task 1): single-letter relative paths with colons (e.g. 'c:secret.txt', 'a:.env') must be rejected with 'Invalid path syntax.'
    $colonWriteBlocked = $false
    try {
        Resolve-AgentWriteTarget -Root $workspacePath -RelativePath 'c:secret.txt' | Out-Null
    }
    catch {
        if ($_.Exception.Message -eq 'Invalid path syntax.') { $colonWriteBlocked = $true }
    }
    Assert-True $colonWriteBlocked 'Expected c:secret.txt to be rejected with Invalid path syntax. in Resolve-AgentWriteTarget.'

    $colonReadBlocked = $false
    try {
        Resolve-AgentPath -Root $workspacePath -RelativePath 'a:.env' | Out-Null
    }
    catch {
        if ($_.Exception.Message -eq 'Invalid path syntax.') { $colonReadBlocked = $true }
    }
    Assert-True $colonReadBlocked 'Expected a:.env to be rejected with Invalid path syntax. in Resolve-AgentPath.'

    # Regression (Task 14): Test-PathHasReparsePoint stops upward traversal at -StopAt even when $StopAt does not exist on disk yet.
    $realBase14 = Join-Path $testRoot 'real-base-14'
    $linkedBase14 = Join-Path $testRoot 'linked-base-14'
    New-Item -ItemType Directory -Path $realBase14 -Force | Out-Null
    $createdLink14 = $false
    try {
        New-Item -ItemType SymbolicLink -Path $linkedBase14 -Target $realBase14 -ErrorAction Stop | Out-Null
        $createdLink14 = $true
    }
    catch {
        if ($env:OS -eq 'Windows_NT') {
            try {
                New-Item -ItemType Junction -Path $linkedBase14 -Target $realBase14 -ErrorAction Stop | Out-Null
                $createdLink14 = $true
            }
            catch { $createdLink14 = $false }
        }
    }
    if ($createdLink14) {
        try {
            $nonExistentStop = Join-Path $linkedBase14 'uncreated-home/.shellossus'
            $targetInsideStop = Join-Path $nonExistentStop 'MEMORY.md'
            Assert-True (-not (Test-PathHasReparsePoint -Path $targetInsideStop -StopAt $nonExistentStop)) 'Test-PathHasReparsePoint should stop at non-existent StopAt boundary before reaching ancestor symlink.'
            Assert-True (Test-PathHasReparsePoint -Path $targetInsideStop) 'Test-PathHasReparsePoint without StopAt should detect ancestor symlink.'
        }
        finally {
            if (Test-Path -LiteralPath $linkedBase14) {
                (Get-Item -LiteralPath $linkedBase14 -Force).Delete()
            }
        }
    }

    # Configurable model request timeout: defaults, Set-AgentRequestTimeout validation (10..1800), and config round-trip.
    Assert-True ($script:RequestTimeoutSec -eq 180) "Expected default RequestTimeoutSec 180, got $($script:RequestTimeoutSec)."
    Assert-True ($script:MinRequestTimeoutSec -eq 10 -and $script:MaxRequestTimeoutSec -eq 1800 -and $script:MaxStepRetryBudgetSec -eq 3600) 'Expected timeout bounds 10..1800 and step retry budget 3600.'
    $savedReqTimeout = $script:RequestTimeoutSec
    try {
        foreach ($validSpec in @(
            @{ Spec = '10'; Expected = 10 },
            @{ Spec = '180'; Expected = 180 },
            @{ Spec = ' 600 '; Expected = 600 },
            @{ Spec = '1800'; Expected = 1800 }
        )) {
            $parsedTimeout = Set-AgentRequestTimeout -TimeoutSpec $validSpec.Spec
            Assert-True ($parsedTimeout -eq $validSpec.Expected -and $script:RequestTimeoutSec -eq $validSpec.Expected) "Set-AgentRequestTimeout failed for valid spec '$($validSpec.Spec)'."
        }
        $null = Set-AgentRequestTimeout -TimeoutSpec '333'
        foreach ($badSpec in @('0', '9', '1801', 'abc', '', '   ', '-30', '12.5', '999999999999')) {
            $badThrew = $false
            $badErr = ''
            try {
                $null = Set-AgentRequestTimeout -TimeoutSpec $badSpec
            }
            catch {
                $badThrew = $true
                $badErr = [string]$_.Exception.Message
            }
            Assert-True ($badThrew -and $badErr -eq 'RequestTimeoutSec must be an integer between 10 and 1800.') "Set-AgentRequestTimeout accepted or returned wrong error for '$badSpec': $badErr"
            Assert-True ($script:RequestTimeoutSec -eq 333) "Failed Set-AgentRequestTimeout mutated RequestTimeoutSec on '$badSpec'."
        }

        $timeoutCfgPath = Join-Path $testRoot 'timeout-roundtrip.env'
        Save-AgentConfig -Path $timeoutCfgPath -Config @{
            SHELLOSSUS_BASE_URL = 'https://example.invalid/v1'
            SHELLOSSUS_MODEL = 'test-model'
            SHELLOSSUS_REQUEST_TIMEOUT_SEC = '360'
        }
        $loadedTimeoutCfg = Read-AgentConfig -Path $timeoutCfgPath
        Assert-True ($loadedTimeoutCfg.SHELLOSSUS_REQUEST_TIMEOUT_SEC -eq '360') "Save/Read-AgentConfig did not round-trip SHELLOSSUS_REQUEST_TIMEOUT_SEC: $($loadedTimeoutCfg.SHELLOSSUS_REQUEST_TIMEOUT_SEC)"
        Assert-True (Update-AgentConfigOptionalKey -Path $timeoutCfgPath -Key 'SHELLOSSUS_REQUEST_TIMEOUT_SEC' -Value '420') 'Update-AgentConfigOptionalKey failed for SHELLOSSUS_REQUEST_TIMEOUT_SEC.'
        $updatedTimeoutCfg = Read-AgentConfig -Path $timeoutCfgPath
        Assert-True ($updatedTimeoutCfg.SHELLOSSUS_REQUEST_TIMEOUT_SEC -eq '420') 'Update-AgentConfigOptionalKey did not persist SHELLOSSUS_REQUEST_TIMEOUT_SEC.'
    }
    finally {
        $script:RequestTimeoutSec = $savedReqTimeout
    }

    # Optional SSE streaming setting: default false, ConvertTo-AgentStreamSetting / Set-AgentStreamSetting validation, and config round-trip.
    Assert-True ($script:StreamRequests -eq $false) "Expected default StreamRequests false, got $($script:StreamRequests)."
    $savedStreamReq = $script:StreamRequests
    try {
        foreach ($validStreamCase in @(
            @{ Spec = 'true'; Expected = $true },
            @{ Spec = 'TRUE'; Expected = $true },
            @{ Spec = ' 1 '; Expected = $true },
            @{ Spec = 'false'; Expected = $false },
            @{ Spec = 'False'; Expected = $false },
            @{ Spec = ' 0 '; Expected = $false },
            @{ Spec = ''; Expected = $false },
            @{ Spec = '   '; Expected = $false }
        )) {
            $convVal = ConvertTo-AgentStreamSetting -StreamSpec $validStreamCase.Spec
            Assert-True ($convVal -is [bool] -and $convVal -eq $validStreamCase.Expected) "ConvertTo-AgentStreamSetting failed for '$($validStreamCase.Spec)'."
            $setVal = Set-AgentStreamSetting -StreamSpec $validStreamCase.Spec
            Assert-True ($setVal -is [bool] -and $setVal -eq $validStreamCase.Expected -and $script:StreamRequests -eq $validStreamCase.Expected) "Set-AgentStreamSetting failed for '$($validStreamCase.Spec)'."
        }
        $null = Set-AgentStreamSetting -StreamSpec 'true'
        foreach ($badStreamSpec in @('yes', 'no', 'on', 'off', '2', '-1', 'abc', 'truee')) {
            $badStreamThrew = $false
            $badStreamErr = ''
            try {
                $null = Set-AgentStreamSetting -StreamSpec $badStreamSpec
            }
            catch {
                $badStreamThrew = $true
                $badStreamErr = [string]$_.Exception.Message
            }
            Assert-True ($badStreamThrew -and $badStreamErr -eq 'Stream setting must be true, false, 1, or 0.') "Set-AgentStreamSetting accepted or returned wrong error for '$badStreamSpec': $badStreamErr"
            Assert-True ($script:StreamRequests -eq $true) "Failed Set-AgentStreamSetting mutated StreamRequests on '$badStreamSpec'."
        }

        $streamCfgPath = Join-Path $testRoot 'stream-roundtrip.env'
        Save-AgentConfig -Path $streamCfgPath -Config @{
            SHELLOSSUS_BASE_URL = 'https://example.invalid/v1'
            SHELLOSSUS_MODEL = 'test-model'
            SHELLOSSUS_STREAM = 'true'
        }
        $loadedStreamCfg = Read-AgentConfig -Path $streamCfgPath
        Assert-True ($loadedStreamCfg.SHELLOSSUS_STREAM -eq 'true') "Save/Read-AgentConfig did not round-trip SHELLOSSUS_STREAM='true': $($loadedStreamCfg.SHELLOSSUS_STREAM)"
        Assert-True (Update-AgentConfigOptionalKey -Path $streamCfgPath -Key 'SHELLOSSUS_STREAM' -Value 'false') 'Update-AgentConfigOptionalKey failed for SHELLOSSUS_STREAM=false.'
        $updatedStreamCfg = Read-AgentConfig -Path $streamCfgPath
        Assert-True ($updatedStreamCfg.SHELLOSSUS_STREAM -eq 'false') "Update-AgentConfigOptionalKey did not persist SHELLOSSUS_STREAM='false': $($updatedStreamCfg.SHELLOSSUS_STREAM)"
    }
    finally {
        $script:StreamRequests = $savedStreamReq
    }

    # Optional SHELLOSSUS_SEARCH_URL setting: ConvertTo-AgentSearchUrl / Set-AgentSearchUrl validation and config round-trip.
    $savedSearchUrl = $script:SearchUrl
    try {
        Assert-True ((ConvertTo-AgentSearchUrl -UrlSpec '') -ceq '') 'Empty search URL should normalize to empty string.'
        Assert-True ((ConvertTo-AgentSearchUrl -UrlSpec '  https://search.example.com/search?q={query}&format=json  ') -ceq 'https://search.example.com/search?q={query}&format=json') 'ConvertTo-AgentSearchUrl did not accept valid {query} HTTPS URL.'
        Assert-True ((Set-AgentSearchUrl -UrlSpec 'https://search.example.com/html/?q=') -ceq 'https://search.example.com/html/?q=' -and $script:SearchUrl -ceq 'https://search.example.com/html/?q=') 'Set-AgentSearchUrl did not update script:SearchUrl.'
        foreach ($badSearchSpec in @(
            'http://127.0.0.1:8080/search?q=',
            'http://localhost/search?q={query}',
            'file:///etc/passwd',
            'https://user:secret@search.example.com/search?q=',
            'https://search.example.com',
            'https://{query}.example.com/search',
            'https://example.com.{query}/search',
            'https://127.0.0.{query}/search',
            'https://{query}',
            'not-a-url'
        )) {
            $badSearchThrew = $false
            try {
                $null = Set-AgentSearchUrl -UrlSpec $badSearchSpec
            }
            catch {
                $badSearchThrew = $true
            }
            Assert-True $badSearchThrew "Set-AgentSearchUrl accepted invalid or unsafe URL: $badSearchSpec"
            Assert-True ($script:SearchUrl -ceq 'https://search.example.com/html/?q=') "Failed Set-AgentSearchUrl mutated script:SearchUrl on '$badSearchSpec'."
        }

        $searchCfgPath = Join-Path $testRoot 'search-roundtrip.env'
        Save-AgentConfig -Path $searchCfgPath -Config @{
            SHELLOSSUS_BASE_URL = 'https://example.invalid/v1'
            SHELLOSSUS_MODEL = 'test-model'
            SHELLOSSUS_SEARCH_URL = 'https://search.example.com/search?q={query}&format=json'
        }
        $loadedSearchCfg = Read-AgentConfig -Path $searchCfgPath
        Assert-True ($loadedSearchCfg.SHELLOSSUS_SEARCH_URL -ceq 'https://search.example.com/search?q={query}&format=json') "Save/Read-AgentConfig did not round-trip SHELLOSSUS_SEARCH_URL: $($loadedSearchCfg.SHELLOSSUS_SEARCH_URL)"
        Assert-True (Update-AgentConfigOptionalKey -Path $searchCfgPath -Key 'SHELLOSSUS_SEARCH_URL' -Value 'https://search.example.com/api?q=') 'Update-AgentConfigOptionalKey failed for SHELLOSSUS_SEARCH_URL.'
        $updatedSearchCfg = Read-AgentConfig -Path $searchCfgPath
        Assert-True ($updatedSearchCfg.SHELLOSSUS_SEARCH_URL -ceq 'https://search.example.com/api?q=') 'Update-AgentConfigOptionalKey did not persist SHELLOSSUS_SEARCH_URL.'

        # -Setup preserves existing SHELLOSSUS_SEARCH_URL, and invalid SHELLOSSUS_SEARCH_URL fails closed at launch in -Mode json.
        $savedSearchEnvTest = $env:SHELLOSSUS_SEARCH_URL
        Remove-Item -LiteralPath 'Env:SHELLOSSUS_SEARCH_URL' -ErrorAction SilentlyContinue
        $global:setupSearchInputs = @('', '', '')
        $global:setupSearchIdx = 0
        function Read-Host {
            param([string]$Prompt, [switch]$AsSecureString)
            if ($AsSecureString) { return $null }
            $v = $global:setupSearchInputs[$global:setupSearchIdx]
            $global:setupSearchIdx++
            return $v
        }
        try {
            & "$PSScriptRoot\..\shellossus.ps1" -Setup -ConfigPath $searchCfgPath | Out-Null
            Assert-True ((Read-AgentConfig -Path $searchCfgPath).SHELLOSSUS_SEARCH_URL -ceq 'https://search.example.com/api?q=') '-Setup did not preserve SHELLOSSUS_SEARCH_URL.'

            $badSearchEnvCfg = Join-Path $testRoot 'bad-search-launch.env'
            Save-AgentConfig -Path $badSearchEnvCfg -Config @{
                SHELLOSSUS_BASE_URL = 'https://example.invalid/v1'
                SHELLOSSUS_MODEL = 'test-model'
                SHELLOSSUS_API_KEY = 'fake-key'
                SHELLOSSUS_SEARCH_URL = 'http://127.0.0.1:8080/search?q='
            }
            $global:badSearchLaunchEvents = @()
            $badLaunchThrew = $false
            function Write-Host {
                param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object, [switch]$NoNewline)
                $global:badSearchLaunchEvents += (($Object | ForEach-Object { [string]$_ }) -join ' ')
            }
            try {
                & "$PSScriptRoot\..\shellossus.ps1" -ConfigPath $badSearchEnvCfg -Workspace $workspacePath -Mode json -NoSession -Prompt 'hello' | Out-Null
            }
            catch {
                $badLaunchThrew = $true
            }
            finally {
                Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
            }
            $sawBadSearchJsonErr = [bool]($global:badSearchLaunchEvents | Where-Object { $_ -like '*"type":"turn_end"*' -and $_ -like '*"status":"error"*' })
            Assert-True ($badLaunchThrew -and $sawBadSearchJsonErr) 'Invalid SHELLOSSUS_SEARCH_URL at launch did not emit JSON turn_end error and throw.'
        }
        finally {
            Remove-Item Function:\Read-Host -ErrorAction SilentlyContinue
            Remove-Variable -Name setupSearchInputs, setupSearchIdx, badSearchLaunchEvents -Scope Global -ErrorAction SilentlyContinue
            if ($null -eq $savedSearchEnvTest) { Remove-Item -LiteralPath 'Env:SHELLOSSUS_SEARCH_URL' -ErrorAction SilentlyContinue }
            else { $env:SHELLOSSUS_SEARCH_URL = $savedSearchEnvTest }
        }
    }
    finally {
        $script:SearchUrl = $savedSearchUrl
    }

    # Task 11 (Stage C): corporate gateway settings (-AuthHeader, -MaxTokens, -Temperature, SHELLOSSUS_EXTRA_HEADERS).
    $savedAuthHdr11 = $script:AuthHeaderName
    $savedMaxTok11 = $script:MaxOutputTokens
    $savedTemp11 = $script:ModelTemperature
    $savedExtraHdr11 = $script:ExtraHttpHeaders
    try {
        Assert-True ((Set-AgentAuthHeader -HeaderSpec '') -ceq 'Authorization') 'Default AuthHeader must be Authorization.'
        Assert-True ((Set-AgentAuthHeader -HeaderSpec 'api-key') -ceq 'api-key') 'Set-AgentAuthHeader failed for api-key.'
        Assert-True ((Set-AgentAuthHeader -HeaderSpec 'X-API-Key') -ceq 'X-API-Key') 'Set-AgentAuthHeader failed for X-API-Key.'
        foreach ($badHdr in @('Host', 'Content-Type', 'User-Agent', 'Bad Header', "X-Key`r`nInjected: 1", "Authorization`n", "X-Key`n", 'X:Colon', '123-Start')) {
            $badHdrThrew = $false
            try { $null = ConvertTo-AgentAuthHeaderName -HeaderSpec $badHdr } catch { $badHdrThrew = $true }
            Assert-True $badHdrThrew "ConvertTo-AgentAuthHeaderName accepted invalid header '$badHdr'."
        }

        Assert-True ((Set-AgentMaxTokens -MaxTokensSpec '') -eq 0) 'Empty MaxTokens must reset to 0.'
        Assert-True ((Set-AgentMaxTokens -MaxTokensSpec '4096') -eq 4096) 'Set-AgentMaxTokens failed for 4096.'
        foreach ($badMt in @('0', '-10', '1000001', 'abc', '4.5', "100`n", ([string][char]0x0665))) {
            $badMtThrew = $false
            try { $null = ConvertTo-AgentMaxTokens -MaxTokensSpec $badMt } catch { $badMtThrew = $true }
            Assert-True $badMtThrew "ConvertTo-AgentMaxTokens accepted invalid value '$badMt'."
        }

        Assert-True ($null -eq (Set-AgentTemperature -TemperatureSpec '')) 'Empty Temperature must reset to $null.'
        Assert-True ((Set-AgentTemperature -TemperatureSpec '0') -eq 0.0) 'Set-AgentTemperature failed for 0.'
        Assert-True ((Set-AgentTemperature -TemperatureSpec '0.7') -eq 0.7) 'Set-AgentTemperature failed for 0.7.'
        Assert-True ((Set-AgentTemperature -TemperatureSpec '2.0') -eq 2.0) 'Set-AgentTemperature failed for 2.0.'
        foreach ($badTemp in @('-0.1', '2.1', '2.01', '0,7', 'abc', '1.12345', "0.5`n")) {
            $badTempThrew = $false
            try { $null = ConvertTo-AgentTemperature -TemperatureSpec $badTemp } catch { $badTempThrew = $true }
            Assert-True $badTempThrew "ConvertTo-AgentTemperature accepted invalid value '$badTemp'."
        }

        $null = Set-AgentAuthHeader -HeaderSpec 'api-key'
        $parsedExtra = Set-AgentExtraHeaders -HeadersSpec '{"X-Title":"shellossus","HTTP-Referer":"https://docs.example.com","X-Proxy-Token":"proxy-secret-999","X-Proxy-Auth":"Bearer bearer-secret-777"}'
        Assert-True ($parsedExtra['X-Title'] -ceq 'shellossus' -and $parsedExtra['HTTP-Referer'] -ceq 'https://docs.example.com') 'Set-AgentExtraHeaders failed to parse valid JSON object.'
        foreach ($badExtra in @(
            'not-json',
            '["a"]',
            '{"Authorization":"Bearer evil"}',
            '{"Authorization\n":"Bearer evil"}',
            '{"api-key":"override-active-auth"}',
            '{"Host":"evil.example"}',
            '{"Content-Type":"text/plain"}',
            '{"Bad Header":"x"}',
            '{"X-Title":"line1\r\nX-Evil: 1"}',
            '{"X-Title":"line1\nX-Evil: 1"}',
            '{"X-NonAscii":"\u0442\u0435\u0441\u0442"}',
            '{"X-Count":42}'
        )) {
            $badExtraThrew = $false
            try { $null = ConvertFrom-AgentExtraHeaders -HeadersSpec $badExtra -AuthHeaderName 'api-key' } catch { $badExtraThrew = $true }
            Assert-True $badExtraThrew "ConvertFrom-AgentExtraHeaders accepted unsafe input '$badExtra'."
        }

        $hdrDefault = New-AgentApiHeaders -ApiKey 'sk-test-12345' -AuthHeaderName 'Authorization' -ExtraHeaders @{ 'X-Title' = 'shellossus' }
        Assert-True ($hdrDefault['Authorization'] -ceq 'Bearer sk-test-12345' -and $hdrDefault['X-Title'] -ceq 'shellossus') 'New-AgentApiHeaders default Authorization header failed.'
        $hdrAzure = New-AgentApiHeaders -ApiKey 'az-key-98765' -AuthHeaderName 'api-key' -ExtraHeaders $parsedExtra -AcceptSse
        Assert-True ((-not $hdrAzure.ContainsKey('Authorization')) -and $hdrAzure['api-key'] -ceq 'az-key-98765' -and $hdrAzure['X-Title'] -ceq 'shellossus' -and $hdrAzure['Accept'] -ceq 'text/event-stream, application/json') 'New-AgentApiHeaders custom api-key header failed.'

        $redactedMsg = Protect-AgentHeaderSecrets -Text 'Err az-key-98765 proxy-secret-999 bearer-secret-777 shellossus' -ApiKey 'az-key-98765' -ExtraHeaders $parsedExtra
        Assert-True (($redactedMsg -notlike '*az-key-98765*') -and ($redactedMsg -notlike '*proxy-secret-999*') -and ($redactedMsg -notlike '*bearer-secret-777*') -and $redactedMsg.Contains('shellossus')) "Protect-AgentHeaderSecrets did not redact secrets properly: $redactedMsg"

        $gwCfgPath = Join-Path $testRoot 'gateway-roundtrip.env'
        Save-AgentConfig -Path $gwCfgPath -Config @{
            SHELLOSSUS_BASE_URL = 'https://example.invalid/v1'
            SHELLOSSUS_MODEL = 'test-model'
            SHELLOSSUS_AUTH_HEADER = 'api-key'
            SHELLOSSUS_MAX_TOKENS = '2048'
            SHELLOSSUS_TEMPERATURE = '0.3'
            SHELLOSSUS_EXTRA_HEADERS = '{"X-Title":"O''Brien","HTTP-Referer":"https://example.com"}'
        }
        $gwLoaded = Read-AgentConfig -Path $gwCfgPath
        Assert-True ($gwLoaded.SHELLOSSUS_AUTH_HEADER -ceq 'api-key' -and $gwLoaded.SHELLOSSUS_MAX_TOKENS -ceq '2048' -and $gwLoaded.SHELLOSSUS_TEMPERATURE -ceq '0.3' -and $gwLoaded.SHELLOSSUS_EXTRA_HEADERS -ceq '{"X-Title":"O''Brien","HTTP-Referer":"https://example.com"}') "Save/Read-AgentConfig roundtrip failed for gateway/generation keys with apostrophe: $($gwLoaded | ConvertTo-Json -Compress)"

        # Regression (I13): Format-ConfigPath preserves UNC paths so secret-bearing SHELLOSSUS_EXTRA_HEADERS is rejected on UNC paths across all platforms even when SHELLOSSUS_API_KEY is empty.
        Assert-True (Test-AgentConfigHasSecrets -Config @{ SHELLOSSUS_API_KEY = 'k' }) 'Test-AgentConfigHasSecrets did not detect SHELLOSSUS_API_KEY.'
        Assert-True (Test-AgentConfigHasSecrets -Config @{ SHELLOSSUS_API_KEY = ''; SHELLOSSUS_EXTRA_HEADERS = '{"X-Proxy-Token":"super-secret-value"}' }) 'Test-AgentConfigHasSecrets did not detect secret SHELLOSSUS_EXTRA_HEADERS.'
        Assert-True (-not (Test-AgentConfigHasSecrets -Config @{ SHELLOSSUS_API_KEY = ''; SHELLOSSUS_EXTRA_HEADERS = '{"X-Title":"shellossus"}' })) 'Test-AgentConfigHasSecrets falsely flagged non-secret SHELLOSSUS_EXTRA_HEADERS.'
        Assert-True ((Format-ConfigPath -Path '\\server\share\gw.env') -ceq '\\server\share\gw.env') 'Format-ConfigPath rewrote a UNC path into a local path.'
        Assert-True (-not (Test-AgentConfigPrivacy -Path '\\server\share\gw.env')) 'Test-AgentConfigPrivacy accepted a UNC path.'
        $secretExtraUncBlocked = $false
        try {
            Save-AgentConfig -Path '\\server\share\gw.env' -Config @{
                SHELLOSSUS_BASE_URL = 'https://example.invalid/v1'
                SHELLOSSUS_MODEL = 'test-model'
                SHELLOSSUS_API_KEY = ''
                SHELLOSSUS_EXTRA_HEADERS = '{"X-Proxy-Token":"super-secret-value"}'
            }
        }
        catch {
            if ($_.Exception.Message -like '*local config path*') { $secretExtraUncBlocked = $true }
        }
        Assert-True $secretExtraUncBlocked 'Save-AgentConfig allowed UNC path for secret-bearing SHELLOSSUS_EXTRA_HEADERS without API key.'

        # Default ConfigPath parameter uses platform-native Join-Path separators (no Windows backslashes on POSIX).
        $defaultCfgCaptured = & {
            . "$PSScriptRoot\..\shellossus.ps1" -LibraryOnly
            $ConfigPath
        }
        $expectedUserRoot = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
        $expectedDefaultCfg = Join-Path (Join-Path $expectedUserRoot '.shellossus') '.env'
        Assert-True ($defaultCfgCaptured -ceq $expectedDefaultCfg) "Default ConfigPath did not use native Join-Path: got '$defaultCfgCaptured', expected '$expectedDefaultCfg'."
    }
    finally {
        $script:AuthHeaderName = $savedAuthHdr11
        $script:MaxOutputTokens = $savedMaxTok11
        $script:ModelTemperature = $savedTemp11
        $script:ExtraHttpHeaders = $savedExtraHdr11
    }
}
finally {
    Remove-TestEnvironment -Env $envData
}
