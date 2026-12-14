# Workspace session selection, resume and fork.

function Get-AgentSessionCandidate {
    param([string]$SessionFile)
    if (-not (Test-Path -LiteralPath $SessionFile -PathType Leaf)) { throw "Session file not found: $SessionFile" }
    $item = Get-Item -LiteralPath $SessionFile -ErrorAction Stop
    if ($item.Length -gt $script:AgentMaxSessionBytes) {
        throw "Session exceeds the $($script:AgentMaxSessionBytes)-byte limit."
    }
    $path = Convert-Path -LiteralPath $SessionFile -ErrorAction Stop
    $snapshot = New-AgentTempFile
    try {
        Copy-Item -LiteralPath $path -Destination $snapshot.FullName -Force -ErrorAction Stop
        if ((Get-Item -LiteralPath $snapshot.FullName -ErrorAction Stop).Length -gt $script:AgentMaxSessionBytes) {
            throw "Session exceeds the $($script:AgentMaxSessionBytes)-byte limit."
        }
        $lines = @(Get-Content -LiteralPath $snapshot.FullName -TotalCount ($script:AgentMaxSessionRecords + 1) -Encoding UTF8 -ErrorAction Stop)
        $candidate = ConvertFrom-AgentSessionLines -Lines $lines
        $candidate.session_revision_path = $path
        $candidate.session_revision_hash = Get-AgentFileContentDigest -LiteralPath $snapshot.FullName
        return $candidate
    }
    finally {
        Remove-Item -LiteralPath $snapshot.FullName -Force -ErrorAction SilentlyContinue
    }
}

function Read-AgentSession {
    param([string]$SessionFile, $State = $null)
    $candidate = Get-AgentSessionCandidate -SessionFile $SessionFile
    if ($null -ne $State) {
        foreach ($key in $candidate.Keys) {
            if ($key -ne 'messages') { $State[$key] = $candidate[$key] }
        }
    }
    $script:ActiveSessionTodos = @($candidate.todos)
    return $candidate.messages
}

function Find-ProjectSession {
    param([string]$SessionDir, [string]$Workspace)
    if (-not $SessionDir -or -not (Test-Path -LiteralPath $SessionDir)) { return $null }
    $targetWs = if ($Workspace -and (Test-Path -LiteralPath $Workspace)) { (Get-Item -LiteralPath $Workspace -Force).FullName } else { $Workspace }
    $targetNorm = ([string]$targetWs).TrimEnd('\').TrimEnd('/')
    foreach ($file in @(Get-ChildItem -LiteralPath $SessionDir -Filter '*.jsonl' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)) {
        $meta = Get-AgentSessionMeta -SessionFile $file.FullName
        if ($meta -and $meta.workspace) {
            $metaNorm = ([string]$meta.workspace).TrimEnd('\').TrimEnd('/')
            if ($metaNorm -ieq $targetNorm) {
                return $file.FullName
            }
        }
    }
    return $null
}

function Invoke-SessionResume {
    param([string]$SessionFile, $State, [string]$CurrentWorkspace = '')
    $candidate = Get-AgentSessionCandidate -SessionFile $SessionFile
    if ($CurrentWorkspace) {
        $targetWs = if (Test-Path -LiteralPath $CurrentWorkspace) { (Get-Item -LiteralPath $CurrentWorkspace -Force).FullName } else { $CurrentWorkspace }
        $metaNorm = ([string]$candidate.workspace).TrimEnd('\').TrimEnd('/')
        $targetNorm = ([string]$targetWs).TrimEnd('\').TrimEnd('/')
        if ($metaNorm -and $metaNorm -ine $targetNorm) {
            throw "Cannot resume session from a different workspace ($($candidate.workspace))."
        }
        $candidate.workspace = $targetWs
    }
    foreach ($key in @('session_id', 'workspace', 'model')) {
        if (-not $candidate.ContainsKey($key)) { $candidate[$key] = $State[$key] }
    }
    $loadedHadSystem = ($candidate.messages.Count -gt 0 -and $candidate.messages[0].role -eq 'system')
    if ($candidate.leaf_id) {
        $candidate.messages = @(Build-BranchContextMessages -State $candidate -LeafId $candidate.leaf_id)
    }
    if (-not (Test-ValidConversationBoundary -Messages $candidate.messages)) {
        throw 'The session active branch contains incomplete or mismatched tool results.'
    }
    $candidate.undo_stack = @()
    $candidate.last_failed_question = ''
    $candidate.usage_input_tokens = 0
    $candidate.usage_output_tokens = 0
    $candidate.last_prompt_tokens = 0
    $candidate.last_prompt_chars = 0
    $candidate.scoped_instr_cache = @{}
    $candidate.step_limit_reached = $false
    $candidate.loop_detected = $false
    $candidate.repeated_tool = $null
    $candidate.last_diagnostics = $null
    $candidate.diagnostics_log = @()
    if ($loadedHadSystem) {
        $refreshConfig = ''
        if ($script:AgentConfigPath) {
            $refreshConfig = [string](Split-Path -Path ([string]$script:AgentConfigPath) -Parent)
        }
        if (-not $refreshConfig) { $refreshConfig = '.' }
        $candidate.messages[0].content = Build-SystemPrompt -Root ([string]$candidate.workspace) -ConfigDir $refreshConfig
    }
    Sync-AgentCapabilities -State $candidate | Out-Null
    foreach ($key in $candidate.Keys) { $State[$key] = $candidate[$key] }
    $script:ActiveSessionTodos = @($candidate.todos)
    if ($State.session_id) { $script:ActiveSessionId = [string]$State.session_id }
    if ($State.model) { $script:ActiveModelId = [string]$State.model }
    $script:ActiveSessionFile = $SessionFile
    return $State
}

function Copy-SessionHashtable {
    param($InputObject)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [string] -or $InputObject -is [ValueType]) { return $InputObject }
    if ($InputObject -is [array]) {
        $arrCopy = @()
        foreach ($el in $InputObject) {
            $arrCopy += (Copy-SessionHashtable -InputObject $el)
        }
        return ,$arrCopy
    }
    $props = if ($InputObject -is [hashtable]) { @($InputObject.Keys) } else { @(Get-Member -InputObject $InputObject -MemberType NoteProperty | ForEach-Object { $_.Name }) }
    $copy = @{}
    foreach ($p in $props) {
        $val = $null
        if ($InputObject -is [hashtable]) { $val = $InputObject[$p] } else { $val = $InputObject.$p }
        if ($null -eq $val -or $val -is [string] -or $val -is [ValueType]) {
            $copy[$p] = $val
        }
        elseif ($val -is [array] -or $p -eq 'tool_calls') {
            $subArr = @()
            foreach ($subEl in @($val)) {
                $subArr += (Copy-SessionHashtable -InputObject $subEl)
            }
            $copy[$p] = $subArr
        }
        else {
            $copy[$p] = (Copy-SessionHashtable -InputObject $val)
        }
    }
    return $copy
}

function Copy-SessionHashtableArray {
    param($Items)
    if ($null -eq $Items) { return @() }
    $copied = @()
    foreach ($it in @($Items)) {
        if ($null -ne $it) {
            $copied += (Copy-SessionHashtable -InputObject $it)
        }
    }
    return $copied
}

function Invoke-SessionFork {
    param($State, [string]$SessionDir, [string]$Workspace = '', [string]$Model = '', [string]$FromId = '', [string]$EntryId = '', [string]$NewName = '', [switch]$NoSession)
    Ensure-SessionTree -State $State
    $effWs = if ($Workspace) { $Workspace } elseif ($State.workspace) { [string]$State.workspace } else { '' }
    $effMdl = if ($Model) { $Model } elseif ($State.model) { [string]$State.model } else { '' }
    $effName = if ($NewName) { $NewName } elseif ($State.session_name) { "$($State.session_name) (fork)" } else { '' }
    $effId = if ($EntryId) { $EntryId } else { $FromId }
    $forkMessages = @()
    foreach ($m in @($State.messages)) {
        if ($null -ne $m) {
            $forkMessages += (Copy-SessionHashtable -InputObject $m)
        }
    }
    $forkTreeEntries = @()
    foreach ($te in @($State.tree_entries)) {
        if ($null -ne $te) {
            $forkTreeEntries += (Copy-SessionHashtable -InputObject $te)
        }
    }
    $forkTodos = @()
    if ($State.todos) {
        foreach ($td in @($State.todos)) {
            if ($null -ne $td) {
                $forkTodos += (Copy-SessionHashtable -InputObject $td)
            }
        }
    }
    $forkState = @{
        session_id = 'sess-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + (Get-Random -Minimum 100000 -Maximum 999999)
        session_name = $effName
        parent_session = [string]$State.session_id
        workspace = $effWs
        model = $effMdl
        leaf_id = $State.leaf_id
        messages = $forkMessages
        tree_entries = $forkTreeEntries
        todos = $forkTodos
        undo_stack = @()
        last_failed_question = ''
        usage_input_tokens = 0
        usage_output_tokens = 0
        last_prompt_tokens = 0
        last_prompt_chars = 0
        scoped_instr_cache = @{}
    }
    if ($effId) {
        Switch-SessionBranch -State $forkState -TargetId $effId | Out-Null
    }
    elseif (-not (Test-ValidConversationBoundary -Messages $forkState.messages)) {
        throw 'Cannot fork session: incomplete tool_calls sequence (missing tool result).'
    }
    $forkFile = if ($NoSession) { '' } else { Join-Path $SessionDir ($forkState.session_id + '.jsonl') }
    $script:ActiveSessionId = $forkState.session_id
    $script:ActiveSessionFile = $forkFile
    $script:ActiveModelId = $effMdl
    if (-not $NoSession) {
        Save-AgentSession -SessionFile $forkFile -State $forkState -Workspace $effWs -Model $effMdl -SessionId $forkState.session_id
    }
    return @{ state = $forkState; session_file = $forkFile; session_id = $forkState.session_id }
}
