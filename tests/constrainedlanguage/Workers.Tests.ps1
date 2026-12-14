$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\TestHelpers.ps1"

$envData = New-TestEnvironment
$testRoot = $envData.TestRoot
$workspacePath = $envData.Workspace

try {
    . "$PSScriptRoot\..\helpers\ConstrainedFixtures.ps1"
    # Task 3: Direct execution of Resolve-StandaloneScriptPath, Get-AgentWorkerArguments, Invoke-InternalWebWorker,
    # Invoke-InternalHttpWorker, and Invoke-InternalSubagentWorker validation in ConstrainedLanguage mode.
    $clStandalone = Resolve-StandaloneScriptPath -Required
    Assert-True ([bool]$clStandalone -and (Test-Path -LiteralPath $clStandalone -PathType Leaf)) 'ConstrainedLanguage Resolve-StandaloneScriptPath -Required failed.'
    $savedClOs = Get-Item -LiteralPath 'Env:OS' -ErrorAction SilentlyContinue
    try {
        $env:OS = 'Windows_NT'
        $clWinArgs = Get-AgentWorkerArguments -ScriptPath 'C:\Dir With Spaces\shellossus.ps1' -WorkerMode 'http'
        Assert-True ($clWinArgs -ceq '-NoProfile -NonInteractive -OutputFormat Text -File "C:\Dir With Spaces\shellossus.ps1" -InternalWorker http') "ConstrainedLanguage Windows Get-AgentWorkerArguments failed: $clWinArgs"
        $env:OS = 'Other'
        $clPosixPlain = @(Get-AgentWorkerArguments -ScriptPath '/opt/shellossus/shellossus.ps1' -WorkerMode 'subagent')
        Assert-True ($clPosixPlain.Count -eq 8 -and $clPosixPlain[4] -ceq '-File' -and $clPosixPlain[5] -ceq '/opt/shellossus/shellossus.ps1' -and $clPosixPlain[7] -ceq 'subagent') 'ConstrainedLanguage POSIX plain Get-AgentWorkerArguments failed.'
        $clPosixArgs = @(Get-AgentWorkerArguments -ScriptPath '/opt/dir with spaces/shellossus.ps1' -WorkerMode 'web')
        Assert-True ($clPosixArgs.Count -eq 8 -and $clPosixArgs[4] -ceq '-File' -and $clPosixArgs[5] -ceq '"/opt/dir with spaces/shellossus.ps1"' -and $clPosixArgs[7] -ceq 'web') 'ConstrainedLanguage POSIX spaced Get-AgentWorkerArguments failed.'
    }
    finally {
        if ($null -eq $savedClOs) { Remove-Item -LiteralPath 'Env:OS' -ErrorAction SilentlyContinue }
        else { Set-Item -LiteralPath 'Env:OS' -Value ([string]$savedClOs.Value) }
    }
    $clBadModeThrew = $false
    try { $null = Get-AgentWorkerArguments -ScriptPath $clStandalone -WorkerMode 'eval' }
    catch { $clBadModeThrew = $true }
    Assert-True $clBadModeThrew 'ConstrainedLanguage Get-AgentWorkerArguments accepted invalid worker mode.'

    $clWebOut = Join-Path $testRoot 'cl-web-blocked.tmp'
    $clWebMessages = @(Invoke-WithProcessEnvironment -Values @{
        SHELLOSSUS_WEB_DOWNLOAD_URI = 'http://127.0.0.1/secret'
        SHELLOSSUS_WEB_DOWNLOAD_FILE = $clWebOut
    } -Action {
        Invoke-InternalWebWorker
    })
    Assert-True ($script:InternalWorkerFailed -and ($clWebMessages -join ' ') -like '*Blocked request*' -and (-not (Test-Path -LiteralPath $clWebOut))) "ConstrainedLanguage Invoke-InternalWebWorker did not block 127.0.0.1: $($clWebMessages -join ' ')"

    $clHttpIn = New-AgentTempFile
    $clHttpOut = Join-Path $testRoot 'cl-http-out.tmp'
    $clHttpErr = New-AgentTempFile
    try {
        Set-AgentUtf8Content -LiteralPath $clHttpIn.FullName -Value '{}'
        Invoke-WithProcessEnvironment -Values @{
            SHELLOSSUS_HTTP_URI = 'badclscheme://example.invalid/v1'
            SHELLOSSUS_API_KEY = 'cl-key'
            SHELLOSSUS_HTTP_IN = $clHttpIn.FullName
            SHELLOSSUS_HTTP_OUT = $clHttpOut
            SHELLOSSUS_HTTP_ERR = $clHttpErr.FullName
            SHELLOSSUS_HTTP_TIMEOUT = '2'
        } -Action {
            Invoke-InternalHttpWorker
        }
        $clErrWritten = Get-Content -LiteralPath $clHttpErr.FullName -Raw -Encoding UTF8
        Assert-True ($script:InternalWorkerFailed -and [bool]$clErrWritten -and $clErrWritten.Trim().Length -gt 0) 'ConstrainedLanguage Invoke-InternalHttpWorker did not record error output.'
    }
    finally {
        Remove-Item -LiteralPath $clHttpIn.FullName, $clHttpErr.FullName, $clHttpOut -Force -ErrorAction SilentlyContinue
    }

    $clSubMissingThrew = $false
    try {
        Invoke-WithProcessEnvironment -Values @{
            SHELLOSSUS_SUB_SCRIPT = (Join-Path $testRoot 'missing-sub-worker.ps1')
            SHELLOSSUS_SUB_PROMPT = (Join-Path $testRoot 'missing-prompt.tmp')
        } -Action {
            Invoke-InternalSubagentWorker
        }
    }
    catch {
        $clSubMissingThrew = $true
    }
    Assert-True $clSubMissingThrew 'ConstrainedLanguage Invoke-InternalSubagentWorker accepted missing SHELLOSSUS_SUB_SCRIPT.'

    # Task 4: Get-AgentFileContentDigest native + ConstrainedLanguage pure-PowerShell fallback verification.

    $digestDir = Join-Path $testRoot 'digest-checks'
    New-Item -ItemType Directory -Path $digestDir -Force | Out-Null
    $nativeSamplePath = Join-Path $digestDir 'native-sample.bin'
    Set-TestRawBytes -LiteralPath $nativeSamplePath -Bytes ([byte[]]@(1, 2, 3, 4, 250, 255))
    $nativeDigest = Get-AgentFileContentDigest -LiteralPath $nativeSamplePath
    Assert-True ([bool]$nativeDigest -and $nativeDigest -cmatch '^[0-9A-F]{64}$') "Expected 64-char hex SHA-256 digest from native Get-AgentFileContentDigest, got: $nativeDigest"

    $missingDigestThrew = $false
    try { $null = Get-AgentFileContentDigest -LiteralPath (Join-Path $digestDir 'does-not-exist.bin') }
    catch { $missingDigestThrew = $true }
    Assert-True $missingDigestThrew 'Get-AgentFileContentDigest did not throw on missing file.'

    $dirDigestThrew = $false
    try { $null = Get-AgentFileContentDigest -LiteralPath $digestDir }
    catch { $dirDigestThrew = $true }
    Assert-True $dirDigestThrew 'Get-AgentFileContentDigest did not throw on directory path.'

    & {
        # Windows PowerShell 5.1 Get-FileHash silently skips directories.
        function Get-FileHash { return $null }
        $skippedDirDigestThrew = $false
        try { $null = Get-AgentFileContentDigest -LiteralPath $digestDir }
        catch { $skippedDirDigestThrew = $true }
        Assert-True $skippedDirDigestThrew 'Get-AgentFileContentDigest accepted a directory when Get-FileHash silently skipped it.'
    }

    & {
        function Get-FileHash {
            throw 'Simulated non-CLM I/O failure.'
        }
        $nonClmRethrown = $false
        try { $null = Get-AgentFileContentDigest -LiteralPath $nativeSamplePath }
        catch {
            if ($_.Exception.Message -like '*Simulated non-CLM I/O failure*') {
                $nonClmRethrown = $true
            }
        }
        Assert-True $nonClmRethrown 'Get-AgentFileContentDigest swallowed a non-ConstrainedLanguage error.'
    }

    & {
        function Get-FileHash {
            throw 'Cannot invoke method. Method invocation is supported only on core types in this language mode.'
        }

        $fbMissingThrew = $false
        try { $null = Get-AgentFileContentDigest -LiteralPath (Join-Path $digestDir 'fb-missing.bin') }
        catch { $fbMissingThrew = $true }
        Assert-True $fbMissingThrew 'Fallback Get-AgentFileContentDigest did not throw on missing file.'

        $fbDirThrew = $false
        try { $null = Get-AgentFileContentDigest -LiteralPath $digestDir }
        catch { $fbDirThrew = $true }
        Assert-True $fbDirThrew 'Fallback Get-AgentFileContentDigest did not throw on directory.'

        $fbEmptyPath = Join-Path $digestDir 'empty.bin'
        Set-TestRawBytes -LiteralPath $fbEmptyPath -Bytes ([byte[]]@())
        $fbEmptyDigest1 = Get-AgentFileContentDigest -LiteralPath $fbEmptyPath
        $fbEmptyDigest2 = Get-AgentFileContentDigest -LiteralPath $fbEmptyPath
        Assert-True ([bool]$fbEmptyDigest1 -and $fbEmptyDigest1 -ceq $fbEmptyDigest2) 'Fallback Get-AgentFileContentDigest failed or was non-deterministic on empty file.'

        [byte[]]$baseBytes = @(10, 20, 30, 40, 50, 60, 70, 80, 90, 100, 110, 120, 130, 140, 150, 160, 170, 180, 190, 200)
        $fbBaseA = Join-Path $digestDir 'base-a.bin'
        $fbBaseB = Join-Path $digestDir 'base-b.bin'
        $fbFlipStart = Join-Path $digestDir 'flip-start.bin'
        $fbFlipMid = Join-Path $digestDir 'flip-mid.bin'
        $fbFlipEnd = Join-Path $digestDir 'flip-end.bin'
        $fbLenPlus = Join-Path $digestDir 'len-plus.bin'

        # Enumerate into independent arrays on Windows PowerShell 5.1 as well.
        [byte[]]$startBytes = @($baseBytes | ForEach-Object { $_ }); $startBytes[0] = 11
        [byte[]]$midBytes = @($baseBytes | ForEach-Object { $_ }); $midBytes[10] = 111
        [byte[]]$endBytes = @($baseBytes | ForEach-Object { $_ }); $endBytes[19] = 201
        [byte[]]$lenBytes = @($baseBytes) + @([byte]0)
        Assert-True ($baseBytes[0] -eq 10 -and $baseBytes[10] -eq 110 -and $baseBytes[19] -eq 200) 'Byte mutation fixtures changed the original sample.'

        Set-TestRawBytes -LiteralPath $fbBaseA -Bytes $baseBytes
        Set-TestRawBytes -LiteralPath $fbBaseB -Bytes $baseBytes
        Set-TestRawBytes -LiteralPath $fbFlipStart -Bytes $startBytes
        Set-TestRawBytes -LiteralPath $fbFlipMid -Bytes $midBytes
        Set-TestRawBytes -LiteralPath $fbFlipEnd -Bytes $endBytes
        Set-TestRawBytes -LiteralPath $fbLenPlus -Bytes $lenBytes

        $dBaseA = Get-AgentFileContentDigest -LiteralPath $fbBaseA
        $dBaseB = Get-AgentFileContentDigest -LiteralPath $fbBaseB
        $dStart = Get-AgentFileContentDigest -LiteralPath $fbFlipStart
        $dMid = Get-AgentFileContentDigest -LiteralPath $fbFlipMid
        $dEnd = Get-AgentFileContentDigest -LiteralPath $fbFlipEnd
        $dLen = Get-AgentFileContentDigest -LiteralPath $fbLenPlus

        Assert-True ($dBaseA -ceq $dBaseB) 'Fallback Get-AgentFileContentDigest returned different digests for identical bytes.'
        Assert-True ($dBaseA -cne $fbEmptyDigest1) 'Fallback digest collided with empty file.'
        Assert-True ($dBaseA -cne $dStart) "Fallback digest did not change on 1-byte flip at start (base=$dBaseA, changed=$dStart)."
        Assert-True ($dBaseA -cne $dMid) 'Fallback digest did not change on 1-byte flip in middle.'
        Assert-True ($dBaseA -cne $dEnd) 'Fallback digest did not change on 1-byte flip at end.'
        Assert-True ($dBaseA -cne $dLen) 'Fallback digest did not change on length extension.'
        $uniqueSet = @($dBaseA, $dStart, $dMid, $dEnd, $dLen, $fbEmptyDigest1 | Select-Object -Unique)
        Assert-True ($uniqueSet.Count -eq 6) 'Fallback digests were not pairwise distinct across byte mutations.'

        # Verify Save-AgentSession + Assert-AgentSessionRevision + Invoke-SessionResume under fallback.
        $fbSessFile = Join-Path $sessionDirTest 'fb-clm-sess.jsonl'
        $fbSessState = @{
            messages = @(
                @{ role = 'system'; content = 'sys' },
                @{ role = 'user'; content = 'fallback user msg' },
                @{ role = 'assistant'; content = 'fallback assistant reply' }
            )
        }
        Save-AgentSession -SessionFile $fbSessFile -State $fbSessState -Workspace $workspacePath -Model 'fb-model' -SessionId 'sid-fb-1'
        $fbSessState.messages += @{ role = 'user'; content = 'second turn' }
        $fbSessState.messages += @{ role = 'assistant'; content = 'second reply' }
        Save-AgentSession -SessionFile $fbSessFile -State $fbSessState -Workspace $workspacePath -Model 'fb-model' -SessionId 'sid-fb-1'
        $fbResumed = @{ messages = @() }
        Invoke-SessionResume -SessionFile $fbSessFile -State $fbResumed -CurrentWorkspace $workspacePath | Out-Null
        Assert-True ($fbResumed.session_id -eq 'sid-fb-1' -and $fbResumed.messages.Count -ge 5) 'Invoke-SessionResume failed under Get-AgentFileContentDigest fallback.'
        $fbResumed.messages += @{ role = 'user'; content = 'post-resume turn' }
        $fbResumed.messages += @{ role = 'assistant'; content = 'post-resume reply' }
        Save-AgentSession -SessionFile $fbSessFile -State $fbResumed -Workspace $workspacePath -Model 'fb-model' -SessionId 'sid-fb-1'

        # Verify UTF-16 LE BOM edit_file + write_file + Invoke-AgentUndo + invalid binary rejection under fallback.
        $savedPermFb = $script:AgentPermission
        $savedModeFb = $script:OutputMode
        $script:AgentPermission = 'AutoEdit'
        $script:OutputMode = 'json'
        try {
            $fbUtf16Rel = 'fb-utf16le.txt'
            $fbUtf16Full = Join-Path $workspacePath $fbUtf16Rel
            [byte[]]$utf16OrigBytes = @(255, 254, 111, 0, 110, 0, 101, 0, 10, 0, 116, 0, 119, 0, 111, 0)
            Set-TestRawBytes -LiteralPath $fbUtf16Full -Bytes $utf16OrigBytes
            $utf16OrigDigest = Get-AgentFileContentDigest -LiteralPath $fbUtf16Full

            $script:CurrentTurnWrites = @()
            $fbEditArgs = @{ path = $fbUtf16Rel; old_text = 'two'; new_text = '2' } | ConvertTo-Json -Compress
            $fbEditRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'fb-ed'; function = @{ name = 'edit_file'; arguments = $fbEditArgs } } | ConvertFrom-Json
            Assert-True ($fbEditRes.status -eq 'written') "Fallback UTF-16 LE edit_file failed: $($fbEditRes.error)"

            $fbWriteArgs = @{ path = $fbUtf16Rel; content = "alpha`nbeta"; overwrite = $true } | ConvertTo-Json -Compress
            $fbWriteRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'fb-wr'; function = @{ name = 'write_file'; arguments = $fbWriteArgs } } | ConvertFrom-Json
            Assert-True ($fbWriteRes.status -eq 'written') "Fallback UTF-16 LE overwrite write_file failed: $($fbWriteRes.error)"
            Assert-True ((Get-AgentFileContentDigest -LiteralPath $fbUtf16Full) -cne $utf16OrigDigest) 'Fallback UTF-16 LE file digest did not change after edits.'

            $fbUndoState = @{ messages = @(@{ role = 'user'; content = 'u' }) }
            Invoke-AgentUndo -State $fbUndoState -UndoEntry @{ messages = @(); writes = @($script:CurrentTurnWrites) }
            Assert-True ((Get-AgentFileContentDigest -LiteralPath $fbUtf16Full) -ceq $utf16OrigDigest) 'Fallback Invoke-AgentUndo did not restore exact original UTF-16 LE bytes.'

            $fbBadBinRel = 'fb-invalid-utf8.txt'
            $fbBadBinFull = Join-Path $workspacePath $fbBadBinRel
            Set-TestRawBytes -LiteralPath $fbBadBinFull -Bytes ([byte[]]@(195, 40))
            $badOrigDigest = Get-AgentFileContentDigest -LiteralPath $fbBadBinFull
            $fbBadEditArgs = @{ path = $fbBadBinRel; old_text = 'a'; new_text = 'b' } | ConvertTo-Json -Compress
            $fbBadEditRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'fb-bad'; function = @{ name = 'edit_file'; arguments = $fbBadEditArgs } } | ConvertFrom-Json
            Assert-True ($fbBadEditRes.error -like '*Invalid or unsupported file encoding*') "Fallback edit_file did not reject invalid UTF-8 bytes: $($fbBadEditRes | ConvertTo-Json -Compress)"
            Assert-True ((Get-AgentFileContentDigest -LiteralPath $fbBadBinFull) -ceq $badOrigDigest) 'Fallback edit_file altered invalid UTF-8 file.'

            $script:CurrentTurnWrites = @()
            $fbConflictRel = 'fb-manual-conflict.txt'
            $fbConflictFull = Join-Path $workspacePath $fbConflictRel
            $null = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'fb-cw'; function = @{ name = 'write_file'; arguments = (@{ path = $fbConflictRel; content = 'agent-v1' } | ConvertTo-Json -Compress) } } | ConvertFrom-Json
            Set-AgentUtf8Content -LiteralPath $fbConflictFull -Value 'user-manual-edit'
            $fbConflictThrew = $false
            try { Invoke-AgentUndo -State @{ messages = @() } -UndoEntry @{ messages = @(); writes = @($script:CurrentTurnWrites) } }
            catch {
                if ($_.Exception.Message -like '*Refusing to overwrite manual changes*') { $fbConflictThrew = $true }
            }
            Assert-True $fbConflictThrew 'Fallback Invoke-AgentUndo did not detect manual modification after write_file.'
        }
        finally {
            $script:AgentPermission = $savedPermFb
            $script:OutputMode = $savedModeFb
        }
    }

    # Task 6: Get-AgentExecutionContext, Restore-AgentExecutionContext, Enter-SubagentExecutionScope,
    # Exit-SubagentExecutionScope, and Invoke-SubagentInProcess isolation in ConstrainedLanguage mode.
    & {
        $cl6Perm = $script:AgentPermission
        $cl6Rev = $script:PermissionRevision
        $cl6Cmd = $script:AutoApproveCommands
        $cl6Web = $script:AutoApproveWeb
        $cl6Enabled = @($script:EnabledTools)
        $cl6Excluded = @($script:ExcludedTools)
        $cl6NoTools = $script:NoTools
        $cl6Depth = $script:SubagentDepth
        $cl6Model = $script:ActiveModelId
        $cl6Endpoint = $script:ActiveEndpoint
        $cl6Workspace = $script:ActiveWorkspace
        $cl6State = $script:ActiveState
        $cl6Todos = @(if ($null -ne $script:ActiveSessionTodos) { Copy-SessionHashtableArray -Items $script:ActiveSessionTodos } else { @() })
        $cl6Mode = $script:OutputMode
        $cl6SubWs = Join-Path $testRoot 'cl6-sub-ws'
        New-Item -ItemType Directory -Path $cl6SubWs -Force | Out-Null
        $cl6SubWs = (Get-Item -LiteralPath $cl6SubWs -Force).FullName
        try {
            $cl6TodoRef = @{ content = 'CL parent todo'; status = 'pending' }
            $cl6ParentState = @{ session_id = 'cl6-sess'; workspace = $workspacePath; model = 'cl6-model'; messages = @(@{ role = 'system'; content = 'sys' }) }
            $script:OutputMode = 'json'
            $script:AgentPermission = 'Ask'
            $script:PermissionRevision = 5
            $script:AutoApproveCommands = $false
            $script:AutoApproveWeb = $false
            $script:EnabledTools = @('read_file', 'run_agent')
            $script:ExcludedTools = @('web_search')
            $script:NoTools = $false
            $script:SubagentDepth = 0
            $script:ActiveModelId = 'cl6-model'
            $script:ActiveEndpoint = ''
            $script:ActiveWorkspace = $workspacePath
            $script:ActiveState = $cl6ParentState
            $script:ActiveSessionTodos = @($cl6TodoRef)

            $cl6Ctx = Get-AgentExecutionContext
            Assert-True ($cl6Ctx -is [hashtable] -and $cl6Ctx.permission_revision -eq 5 -and $cl6Ctx.active_session_todos.Count -eq 1) 'ConstrainedLanguage Get-AgentExecutionContext failed.'
            $cl6TodoRef.status = 'completed'
            Assert-True ($cl6Ctx.active_session_todos[0].status -ceq 'pending') 'ConstrainedLanguage Get-AgentExecutionContext did not deep-copy todos.'
            Restore-AgentExecutionContext -Context $cl6Ctx
            Assert-True ($script:ActiveSessionTodos[0].status -ceq 'pending') 'ConstrainedLanguage Restore-AgentExecutionContext did not restore deep-copied todos.'

            function Invoke-WebRequest {
                param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
                $script:ExcludedTools = @('read_file')
                $script:AutoApproveWeb = $true
                $resp = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = 'cl6 sub ok' } }) } | ConvertTo-Json -Depth 6 -Compress
                Set-Content -LiteralPath $OutFile -Value $resp -Encoding UTF8 -NoNewline
            }
            $cl6SubOut = Invoke-SubagentInProcess -Root $cl6SubWs -RoleName 'recon' -TaskPrompt 'CL6 isolation' -MaxSteps 2
            Assert-True ($cl6SubOut.status -eq 'completed' -and $script:ActiveEndpoint -ceq '' -and $script:ActiveWorkspace -ceq $workspacePath -and ($script:ExcludedTools -join ',') -ceq 'web_search' -and (-not $script:AutoApproveWeb)) 'ConstrainedLanguage Invoke-SubagentInProcess leaked execution context.'
        }
        finally {
            Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
            if (Test-Path -LiteralPath $cl6SubWs) { Remove-Item -LiteralPath $cl6SubWs -Recurse -Force -ErrorAction SilentlyContinue }
            $script:AgentPermission = $cl6Perm
            $script:PermissionRevision = $cl6Rev
            $script:AutoApproveCommands = $cl6Cmd
            $script:AutoApproveWeb = $cl6Web
            $script:EnabledTools = @($cl6Enabled)
            $script:ExcludedTools = @($cl6Excluded)
            $script:NoTools = $cl6NoTools
            $script:SubagentDepth = $cl6Depth
            $script:ActiveModelId = $cl6Model
            $script:ActiveEndpoint = $cl6Endpoint
            $script:ActiveWorkspace = $cl6Workspace
            $script:ActiveState = $cl6State
            $script:ActiveSessionTodos = @($cl6Todos)
            $script:OutputMode = $cl6Mode
        }
    }
}
finally {
    Remove-TestEnvironment -Env $envData
}
