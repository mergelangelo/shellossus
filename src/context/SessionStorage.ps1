# Atomic session persistence, metadata and JSONL parsing.

function Save-AgentSession {
    param([string]$SessionFile, $State, [string]$Workspace = '', [string]$Model = '', [string]$SessionId = '', [switch]$AsExport)
    if (-not $SessionFile) {
        Ensure-SessionTree -State $State
        Get-AgentSessionLines -State $State | Out-Null
        return
    }
    $parent = Split-Path $SessionFile -Parent
    if (-not $parent) { $parent = (Get-Location).Path }
    if (-not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force -ErrorAction Stop | Out-Null
    }
    $parent = Convert-Path -LiteralPath $parent -ErrorAction Stop
    $target = Join-Path $parent (Split-Path $SessionFile -Leaf)
    $lock = $target + '.lock'
    $lockToken = Enter-AgentSessionLock -LockPath $lock
    try {
        $expected = if ($State.session_revision_path -ieq $target) { $State.session_revision_hash }
        elseif ($AsExport) { Read-AgentUndoContent -Path $target -Hash }
        Assert-AgentSessionRevision -Path $target -Expected $expected
        Write-AgentSessionFile -Path $target -State $State -Workspace $Workspace -Model $Model -SessionId $SessionId -Expected $expected -AsExport:$AsExport
        if (-not $AsExport) { $script:ActiveSessionFile = $SessionFile }
    }
    finally {
        Exit-AgentSessionLock -LockPath $lock -Token $lockToken
    }
}

function Get-AgentSessionLines {
    param($State, $Meta)
    $recordCount = 0
    $bytes = if ($PSVersionTable.PSVersion.Major -lt 6) { 3 } else { 0 }
    $lineEndingBytes = [Environment]::NewLine.Length
    & {
        if ($Meta) { $Meta | ConvertTo-Json -Depth 5 -Compress }
        $activeIds = @{}
        $sessionMessages = @($State.messages)
        for ($mi = 0; $mi -lt $sessionMessages.Count; $mi++) {
            $m = $sessionMessages[$mi]
            $isCapNote = ($m.role -eq 'user' -and $m.content -is [string] -and $m.content.StartsWith('[Capability State Change]'))
            if ($isCapNote -and (Test-CapabilityNoteInsideOpenToolCalls -Messages $sessionMessages -NoteIndex $mi)) {
                continue
            }
            if ($m.id) { $activeIds[[string]$m.id] = $true }
            ($m | ConvertTo-Json -Depth 20 -Compress)
        }
        foreach ($te in @($State.tree_entries)) {
            if ($te -and $te.id -and -not $activeIds.ContainsKey([string]$te.id)) {
                $bEntry = @{
                    type = 'branch_entry'
                    id = [string]$te.id
                    parent_id = $te.parent_id
                    role = [string]$te.role
                    content = $te.content
                }
                Copy-MessageOptionalFields -Source $te -Target $bEntry
                ($bEntry | ConvertTo-Json -Depth 20 -Compress)
            }
        }
    } | ForEach-Object {
        $recordCount++
        $bytes += (Get-AgentUtf8ByteCount $_) + $lineEndingBytes
        if ($recordCount -gt $script:AgentMaxSessionRecords -or $bytes -gt $script:AgentMaxSessionBytes) {
            throw 'Session exceeds its record or byte limit. Start a new session with /new.'
        }
        $_
    }
}

function Write-AgentSessionFile {
    param([string]$Path, $State, [string]$Workspace, [string]$Model, [string]$SessionId, $Expected, [switch]$AsExport)
    Ensure-SessionTree -State $State
    $sid = if ($SessionId) { $SessionId } elseif ($State.session_id) { [string]$State.session_id } else { 'sess-' + (Get-Date -Format 'yyyyMMddHHmmss') + '-' + (Get-Random -Minimum 100000 -Maximum 999999) }
    $ws = if ($Workspace) { $Workspace } elseif ($State.workspace) { [string]$State.workspace } else { '' }
    if ($ws -and (Test-Path -LiteralPath $ws)) { $ws = (Get-Item -LiteralPath $ws -Force).FullName }
    $mdl = if ($Model) { $Model } elseif ($State.model) { [string]$State.model } else { '' }
    $sName = if ($State.session_name) { [string]$State.session_name } else { '' }
    $parentSess = if ($State.parent_session) { [string]$State.parent_session } else { '' }
    $meta = @{
        type = 'session_meta'
        version = 1
        id = $sid
        name = $sName
        workspace = $ws
        model = $mdl
        parent_session = $parentSess
        leaf_id = $State.leaf_id
        updated_at = (Get-Date -Format 'yyyy-MM-ddTHH:mm:ssK')
    }
    if ($script:ActiveSessionTodos -and $script:ActiveSessionTodos.Count -gt 0) {
        $meta.todos = @($script:ActiveSessionTodos)
    }
    elseif ($State -and $State.todos -and $State.todos.Count -gt 0) {
        $meta.todos = @($State.todos)
    }
    $tempPath = Join-Path (Split-Path $Path -Parent) ('.session-tmp-' + $PID + '-' + (Get-Random -Minimum 100000 -Maximum 999999) + '.tmp')
    try {
        Get-AgentSessionLines -State $State -Meta $meta | Set-Content -LiteralPath $tempPath -Encoding UTF8 -ErrorAction Stop
        $revision = Get-AgentFileContentDigest -LiteralPath $tempPath
        Assert-AgentSessionRevision -Path $Path -Expected $Expected
        Move-Item -LiteralPath $tempPath -Destination $Path -Force -ErrorAction Stop
    }
    finally {
        if (Test-Path -LiteralPath $tempPath) {
            Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
        }
    }
    if (-not $AsExport -or $State.session_revision_path -ieq $Path) {
        $State.session_revision_path = $Path
        $State.session_revision_hash = $revision
    }
    if (-not $AsExport) {
        $State.session_id = $sid
        $State.workspace = $ws
        $State.model = $mdl
        $script:ActiveSessionId = $sid
        $script:ActiveModelId = $mdl
    }
}

function Get-AgentSessionMeta {
    param([string]$SessionFile)
    $item = Get-Item -LiteralPath $SessionFile -ErrorAction SilentlyContinue
    if (-not $item -or $item.Length -gt $script:AgentMaxSessionBytes) { return $null }
    foreach ($line in @(Get-Content -LiteralPath $SessionFile -TotalCount 5 -Encoding UTF8 -ErrorAction SilentlyContinue)) {
        $trimmed = $line.Trim()
        if (-not $trimmed) { continue }
        try {
            $obj = ConvertFrom-AgentJson -Json $trimmed
            if ($obj.type -eq 'session_meta') {
                $resolvedName = if ($obj.name) { [string]$obj.name } elseif ($obj.session_name) { [string]$obj.session_name } else { '' }
                return @{
                    version = [int]$obj.version
                    id = [string]$obj.id
                    name = $resolvedName
                    session_name = $resolvedName
                    workspace = [string]$obj.workspace
                    model = [string]$obj.model
                    parent_session = if ($obj.parent_session) { [string]$obj.parent_session } else { '' }
                    leaf_id = if ($obj.leaf_id) { [string]$obj.leaf_id } else { '' }
                    updated_at = [string]$obj.updated_at
                }
            }
        }
        catch {}
        break
    }
    return $null
}

function ConvertFrom-AgentSessionLines {
    param([string[]]$Lines)
    if ($Lines.Count -gt $script:AgentMaxSessionRecords) {
        throw "Session exceeds the $($script:AgentMaxSessionRecords)-record limit."
    }
    $candidate = @{ messages = @(); tree_entries = @(); todos = @(); leaf_id = ''; session_name = ''; parent_session = '' }
    $ids = @{}
    $seenRecord = $false
    $unlinked = $false
    $lineNumber = 0
    foreach ($line in $Lines) {
        $lineNumber++
        $trimmed = $line.Trim()
        if (-not $trimmed) { continue }
        try {
            if (-not $trimmed.StartsWith('{')) { throw 'Expected a JSON object.' }
            $obj = ConvertFrom-AgentJson -Json $trimmed
        }
        catch { throw "Invalid session JSON object on line $lineNumber." }
        if ($null -ne $obj.type -and $obj.type -isnot [string]) { throw "Invalid session record type on line $lineNumber." }
        if ($obj.type -ceq 'session_meta') {
            if ($seenRecord) { throw 'Session metadata must occur once, before all messages.' }
            if (($obj.version -isnot [int] -and $obj.version -isnot [long]) -or $obj.version -ne 1) {
                throw 'Unsupported session format version. Expected version 1.'
            }
            foreach ($field in @('id', 'workspace', 'model', 'name', 'session_name', 'parent_session', 'leaf_id')) {
                if ($null -ne $obj.$field -and $obj.$field -isnot [string]) {
                    throw "Invalid session metadata field '$field'. Expected a string."
                }
            }
            if ($null -ne $obj.todos) {
                Test-AgentTodoArguments -Arguments $obj
                $candidate.todos = @($obj.todos)
            }
            $candidate.session_id = [string]$obj.id
            $candidate.workspace = [string]$obj.workspace
            $candidate.model = [string]$obj.model
            $candidate.session_name = if ($obj.name) { $obj.name } else { [string]$obj.session_name }
            $candidate.parent_session = [string]$obj.parent_session
            $candidate.leaf_id = [string]$obj.leaf_id
            $seenRecord = $true
            continue
        }
        $seenRecord = $true
        $isBranch = $obj.type -ceq 'branch_entry'
        if ($null -ne $obj.type -and -not $isBranch) { throw "Unknown session record type on line $lineNumber." }
        if ($obj.role -isnot [string] -or $obj.role -cnotin @('system', 'user', 'assistant', 'tool')) {
            throw "Invalid session message role on line $lineNumber."
        }
        if ($obj.role -eq 'system' -and ($isBranch -or $candidate.messages.Count -gt 0 -or $null -ne $obj.id)) {
            throw "A system message must be the first active message on line $lineNumber."
        }
        if ($obj.role -eq 'assistant') {
            # Older sessions can store one call as an object instead of an array.
            if (Test-IsJsonObject $obj.tool_calls) { $obj.tool_calls = @($obj.tool_calls) }
            Assert-AgentToolCallBatch -Message $obj -Replay
        }
        elseif ($obj.content -isnot [string] -or $null -ne $obj.tool_calls -or
            ($obj.role -ne 'tool' -and $null -ne $obj.tool_call_id)) {
            throw "Invalid session message content or tool fields on line $lineNumber."
        }
        if ($obj.role -eq 'tool' -and ($obj.tool_call_id -isnot [string] -or -not $obj.tool_call_id.Trim())) {
            throw "Invalid tool result ID on line $lineNumber."
        }
        if ($null -ne $obj.id) {
            if ($obj.id -isnot [string] -or -not $obj.id.Trim() -or $ids.ContainsKey($obj.id)) {
                throw "Invalid or duplicate session entry ID on line $lineNumber."
            }
            $ids[$obj.id] = $true
        }
        elseif ($isBranch -or $obj.parent_id) {
            throw "Missing session entry ID on line $lineNumber."
        }
        elseif ($obj.role -ne 'system' -and -not ($obj.role -eq 'user' -and $obj.content.StartsWith('[Capability State Change]'))) {
            $unlinked = $true
        }
        if (($null -ne $obj.parent_id -and $obj.parent_id -isnot [string]) -or
            ($null -ne $obj.first_kept_entry_id -and $obj.first_kept_entry_id -isnot [string]) -or
            ($null -ne $obj.entry_type -and ($obj.entry_type -isnot [string] -or $obj.entry_type -cnotin @('message', 'compaction'))) -or
            ($obj.entry_type -eq 'compaction' -and ($obj.role -ne 'user' -or -not $obj.id -or -not $obj.parent_id)) -or
            ($obj.first_kept_entry_id -and $obj.entry_type -ne 'compaction')) {
            throw "Invalid session tree fields on line $lineNumber."
        }
        $msg = @{ role = [string]$obj.role; content = $obj.content }
        if ($obj.id) { $msg.id = [string]$obj.id }
        if ($obj.parent_id) { $msg.parent_id = [string]$obj.parent_id }
        Copy-MessageOptionalFields -Source $obj -Target $msg
        if ($isBranch) { $candidate.tree_entries += $msg }
        else { $candidate.messages += $msg }
    }
    if (-not $seenRecord) { throw 'The session file is empty.' }
    if ($unlinked -and $ids.Count -gt 0) { throw 'The session mixes linked and unlinked messages.' }
    if ($candidate.leaf_id -and -not $ids.ContainsKey($candidate.leaf_id)) {
        throw 'The session active leaf ID does not exist in the tree.'
    }
    if (-not (Test-ValidConversationBoundary -Messages $candidate.messages)) {
        throw 'The session contains incomplete or mismatched tool results.'
    }
    # Ensure-SessionTree assigns IDs for legacy linear transcripts. Preserve an
    # explicit leaf, including one serialized as an inactive branch entry.
    $leaf = $candidate.leaf_id
    Ensure-SessionTree -State $candidate
    if ($leaf) { $candidate.leaf_id = $leaf }
    Assert-AgentSessionTree -Entries $candidate.tree_entries -LeafId $candidate.leaf_id
    return $candidate
}
