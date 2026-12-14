# Set up fixtures before entering ConstrainedLanguage mode.
Set-Content -LiteralPath (Join-Path $workspacePath 'long.txt') -Value (1..350) -Encoding UTF8
Set-Content -LiteralPath (Join-Path $workspacePath 'crlf.txt') -Value "row1`r`nrow2`r`nline3" -Encoding UTF8 -NoNewline
Set-Content -LiteralPath (Join-Path $workspacePath 'batch.txt') -Value "1`r`ntwo`r`nthree`r`n4" -Encoding UTF8 -NoNewline
$longLine25k = ('A' * 20000) + ('B' * 5000)
Set-Content -LiteralPath (Join-Path $workspacePath 'longline25k.txt') -Value $longLine25k -Encoding UTF8 -NoNewline
Set-Content -LiteralPath (Join-Path $workspacePath 'AGENTS.md') -Value 'Always use snake_case.' -Encoding UTF8
$dotH = Join-Path $workspacePath '.shellossus'
$skillFolder = Join-Path $dotH 'skills\sql-tuning'
New-Item -ItemType Directory -Path $skillFolder -Force | Out-Null
Set-Content -LiteralPath (Join-Path $skillFolder 'SKILL.md') -Value "---`nname: sql-tuning`ndescription: Optimize heavy SQL queries`n---`nCheck indexes." -Encoding UTF8
$globalCfgDir = Join-Path $testRoot 'global-cfg'
$globalSkillDir = Join-Path $globalCfgDir 'skills\corp-standard'
New-Item -ItemType Directory -Path $globalSkillDir -Force | Out-Null
$globalSkillPath = Join-Path $globalSkillDir 'SKILL.md'
Set-Content -LiteralPath $globalSkillPath -Value "---`nname: corp-standard`ndescription: Global skill`n---`nGlobal rules body." -Encoding UTF8
$dirA = Join-Path $workspacePath 'a'
$dirAB = Join-Path $dirA 'b'
New-Item -ItemType Directory -Path $dirAB -Force | Out-Null
Set-Content -LiteralPath (Join-Path $dirA '.gitignore') -Value '*.log' -Encoding UTF8
Set-Content -LiteralPath (Join-Path $dirAB 'private.log') -Value 'secret log token' -Encoding UTF8
Set-Content -LiteralPath (Join-Path $dirAB 'keep.txt') -Value 'public log token' -Encoding UTF8
$clGitDir = Join-Path $workspacePath '.git'
New-Item -ItemType Directory -Path $clGitDir -Force | Out-Null
Set-Content -LiteralPath (Join-Path $clGitDir 'HEAD') -Value "ref: refs/heads/cl-tui`n" -Encoding UTF8 -NoNewline

$sessionDirTest = Join-Path $testRoot 'sessions'
$sessionFile = Join-Path $sessionDirTest 'test-ws1.jsonl'
$sampleState = @{ messages = @(
    @{ role = 'system'; content = 'sys' },
    @{ role = 'user'; content = 'hi' },
    @{ role = 'assistant'; content = 'hello' }
) }
Save-AgentSession -SessionFile $sessionFile -State $sampleState -Workspace $workspacePath -Model 'model-a' -SessionId 'sid-1'

$reloadedTreeState = @{
    session_id = 'sess-tree-cl'
    workspace = $workspacePath
    model = 'test-model'
    messages = @(
        @{ role = 'system'; content = 'sys' },
        @{ role = 'user'; content = 'u1' },
        @{ role = 'assistant'; content = 'a1' },
        @{ role = 'user'; content = 'u2' }
    )
}
Ensure-SessionTree -State $reloadedTreeState

$resumedCompState = @{
    session_id = 'sess-comp-cl'
    workspace = $workspacePath
    model = 'test-model'
    leaf_id = 'e0003'
    messages = @(
        @{ role = 'system'; content = 'sys' },
        @{ id = 'e0003'; parent_id = 'e0002'; entry_type = 'compaction'; first_kept_entry_id = 'e0002'; role = 'user'; content = "[Compacted Conversation Summary]`nSummary text" },
        @{ id = 'e0002'; parent_id = 'e0001'; role = 'assistant'; content = 'recent reply' }
    )
    tree_entries = @(
        @{ id = 'e0001'; parent_id = $null; role = 'user'; content = 'old q' },
        @{ id = 'e0002'; parent_id = 'e0001'; role = 'assistant'; content = 'recent reply' },
        @{ id = 'e0003'; parent_id = 'e0002'; entry_type = 'compaction'; first_kept_entry_id = 'e0002'; role = 'user'; content = "[Compacted Conversation Summary]`nSummary text" }
    )
}

$clConfigPath = Join-Path $testRoot '.env'
$loadedConfig = @{
    SHELLOSSUS_BASE_URL = 'https://example.invalid/v1'
    SHELLOSSUS_MODEL = 'test-model'
    SHELLOSSUS_API_KEY = 'fake=key#$(throw injected)'
    SHELLOSSUS_WORKSPACE = 'C:\folder with spaces'
}

$clWhc = New-Object System.Net.WebHeaderCollection
$clWhc.Add('Retry-After', '17')
$clWhc.Add('Location', '/clm-whc-target')
$clHttpMsg429 = $null
$clHttpMsg302 = $null
if ($PSVersionTable.PSVersion.Major -ge 6) {
    $clHttpMsg429 = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::TooManyRequests)
    $clHttpMsg429.Headers.Add('Retry-After', '11')
    $clHttpMsg302 = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::Found)
    $clHttpMsg302.Headers.Location = [uri]::new('/clm-rel-target', [System.UriKind]::Relative)
}

$script:approval = 'WRITE'
function Read-Host {
    param($Prompt)
    return $script:approval
}

# Switch to ConstrainedLanguage and re-source shellossus.ps1.
$ExecutionContext.SessionState.LanguageMode = 'ConstrainedLanguage'
. "$PSScriptRoot\..\..\shellossus.ps1" -LibraryOnly

function Set-TestRawBytes {
    param([string]$LiteralPath, [byte[]]$Bytes)
    if ($Bytes.Count -eq 0) {
        $null = New-Item -ItemType File -Path $LiteralPath -Force -ErrorAction Stop
        return
    }
    if ($PSVersionTable.PSEdition -eq 'Desktop') {
        Set-Content -LiteralPath $LiteralPath -Value $Bytes -Encoding Byte -ErrorAction Stop
    }
    else {
        Set-Content -LiteralPath $LiteralPath -Value $Bytes -AsByteStream -ErrorAction Stop
    }
}
