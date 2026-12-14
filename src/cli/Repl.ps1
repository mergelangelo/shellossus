# Aliases, status, tree, and interactive help.

function Resolve-ReplCommandAlias {
    param([string]$InputText)
    if (-not $InputText) { return '' }
    $t = $InputText.Trim()
    if ($t -eq '?' -or $t -eq '/?' -or $t -eq '/h') { return '/help' }
    if ($t -eq '/q') { return '/exit' }
    if ($t -match '^/u(?:\s+(.+))?$') { return $(if ($Matches[1]) { '/undo ' + $Matches[1] } else { '/undo' }) }
    if ($t -eq '/s') { return '/status' }
    if ($t -match '^/(?:p|perm)(?:\s+(.+))?$') {
        return $(if ($Matches[1]) { '/permission ' + $Matches[1] } else { '/permission' })
    }
    if ($t -match '^/m(?:\s+(.+))?$') {
        return $(if ($Matches[1]) { '/model ' + $Matches[1] } else { '/model' })
    }
    if ($t -match '^/c(?:\s+(.+))?$') {
        return $(if ($Matches[1]) { '/compact ' + $Matches[1] } else { '/compact' })
    }
    if ($t -match '^/t(?:\s+(.+))?$') {
        return $(if ($Matches[1]) { '/tree ' + $Matches[1] } else { '/tree' })
    }
    if ($t -match '^/r(?:\s+(.+))?$') {
        return $(if ($Matches[1]) { '/resume ' + $Matches[1] } else { '/resume' })
    }
    if ($t -match '^/ctx(?:\s+(.+))?$') {
        return $(if ($Matches[1]) { '/context ' + $Matches[1] } else { '/context' })
    }
    if ($t -match '^/td(?:\s+(.+))?$') {
        return $(if ($Matches[1]) { '/todo ' + $Matches[1] } else { '/todo' })
    }
    if ($t -match '^/mem(?:\s+(.+))?$') {
        return $(if ($Matches[1]) { '/memory ' + $Matches[1] } else { '/memory' })
    }
    if ($t -match '^/th(?:\s+(.+))?$') {
        return $(if ($Matches[1]) { '/theme ' + $Matches[1] } else { '/theme' })
    }
    return $t
}

function Format-TuiStatusCard {
    param($State, [string]$Model, [int]$MaxSteps = 50, [string]$SessionFile = '', [int]$UndoCount = 0)
    $w = Get-TerminalWidth
    $st = Get-ContextStats -State $State -ModelId $Model
    $reserveLabel = if ($st.input_limit -le 0) { 'no room for input' } else { "$($st.reply_reserve) tokens" }
    $inTok = if ($State -and $State.usage_input_tokens) { [int]$State.usage_input_tokens } else { 0 }
    $outTok = if ($State -and $State.usage_output_tokens) { [int]$State.usage_output_tokens } else { 0 }
    $nmInfo = if ($State -and $State.session_name) { [string]$State.session_name } else { '(unnamed)' }
    $leafInfo = if ($State -and $State.leaf_id) { [string]$State.leaf_id } else { '(root)' }
    $sessFileStr = if ($SessionFile) { $SessionFile } else { '(ephemeral -NoSession)' }
    $effLabel = if ($script:ReasoningEffort) { $script:ReasoningEffort } else { 'default' }
    $capNow = Get-AgentCapabilities -Root $script:ActiveWorkspace
    $toolsStr = if ($capNow.tool_names.Count -gt 0) { $capNow.tool_names -join ', ' } else { 'none' }
    $compLabel = (Format-TokenCount -Tokens $st.compact_threshold_tokens) + " ($($st.compact_pct)%)"
    $hdr = ' ' + $script:Gm.BoldOrange + 'Session Status' + $script:Gm.Reset + ' '
    $body = @(
        ($script:Gm.Grey1 + 'Model:       ' + $script:Gm.Fg1 + (Format-TuiText $Model) + $script:Gm.Grey1 + " (reasoning: view=$($script:ShowReasoning), effort=$effLabel) | Timeout: $($script:RequestTimeoutSec)s" + $script:Gm.Reset),
        ($script:Gm.Grey1 + 'Permission:  ' + (Format-PermissionBadge -Permission $script:AgentPermission) + $script:Gm.Grey1 + " | Theme: $($script:ActiveTheme)$(if ($script:NoColor) { ' (no-color)' }) | MaxSteps: $MaxSteps | Undo stack: $UndoCount" + $script:Gm.Reset),
        ($script:Gm.Grey1 + 'Context:     ' + (Format-ContextGauge -Tokens $st.request_tokens -MaxTokens $st.context_window_tokens -CompactTokens $st.compact_threshold_tokens -Width 12) + $script:Gm.Grey1 + " | Reply: $reserveLabel | Auto-compact: $compLabel | Msgs: $($st.messages)" + $script:Gm.Reset),
        ($script:Gm.Grey1 + 'API Tokens:  ' + $script:Gm.Aqua + "in=$inTok out=$outTok" + $script:Gm.Grey1 + " (total=$(Format-TokenCount -Tokens ($inTok + $outTok)))" + $script:Gm.Reset),
        ($script:Gm.Grey1 + 'Session:     ' + $script:Gm.Fg + "$(Format-TuiText $State.session_id) " + $script:Gm.Grey1 + "| Name: $(Format-TuiText $nmInfo) | Leaf: $(Format-TuiText $leafInfo)" + $script:Gm.Reset),
        ($script:Gm.Grey1 + 'File:        ' + $script:Gm.Grey2 + (Format-TuiText $sessFileStr) + $script:Gm.Reset),
        ($script:Gm.Grey1 + 'Tools:       ' + $script:Gm.Aqua + $toolsStr + $script:Gm.Reset)
    )
    $tdList = @(if ($script:ActiveSessionTodos -and @($script:ActiveSessionTodos).Count -gt 0) { @($script:ActiveSessionTodos) } elseif ($State -and $State.todos -and @($State.todos).Count -gt 0) { @($State.todos) })
    if ($tdList.Count -gt 0) {
        $tDone = @($tdList | Where-Object { $_.status -eq 'completed' }).Count
        $tTot = $tdList.Count
        $body += ($script:Gm.Grey1 + 'Tasks (Todo): ' + $script:Gm.BoldAqua + "$tDone/$tTot completed" + $script:Gm.Reset)
    }
    return @(Format-TuiCardBox -Header $hdr -BodyLines $body -Width $w)
}

function Format-TuiTreeCard {
    param($State)
    $w = Get-TerminalWidth
    $treeNodes = @(Get-SessionTree -State $State)
    $hdr = ' ' + $script:Gm.BoldOrange + 'Conversation Tree' + $script:Gm.Reset + ' '
    $body = @()
    if ($treeNodes.Count -eq 0) {
        $body += ($script:Gm.Grey1 + 'Session tree is empty.' + $script:Gm.Reset)
    }
    else {
        foreach ($node in $treeNodes) {
            $marker = if ($node.is_leaf) { $script:Box.Dot } elseif ($node.active) { $script:Box.Arrow } else { '-' }
            $parentInfo = if ($node.parent_id) { " <- $(Format-TuiText $node.parent_id)" } else { ' (root)' }
            $color = if ($node.is_leaf) { $script:Gm.BoldGreen } elseif ($node.active) { $script:Gm.Aqua } else { $script:Gm.Grey1 }
            $body += ($color + ("{0} [{1}] ({2}{3}) " -f $marker, (Format-TuiText $node.id), (Format-TuiText $node.role), $parentInfo) + $script:Gm.Fg + (Format-TuiText $node.preview) + $script:Gm.Reset)
        }
        $body += ($script:Gm.Grey1 + '(Use /tree <entry-id> to switch branch, or /fork <entry-id> to fork)' + $script:Gm.Reset)
    }
    return @(Format-TuiCardBox -Header $hdr -BodyLines $body -Width $w)
}

function Format-TuiHelpCard {
    $w = Get-TerminalWidth
    $hdr = ' ' + $script:Gm.BoldOrange + 'Shellossus TUI Commands & Shortcuts' + $script:Gm.Reset + ' '
    $body = @(
        ($script:Gm.BoldYellow + 'Mode & Model (call without args for interactive picker)' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /permission (/p) [mode]      ' + $script:Gm.Fg + 'Pick or set: ReadOnly|Ask|AutoEdit|Auto' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /model (/m) [id]             ' + $script:Gm.Fg + 'Pick or switch active model ID' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /theme (/th) [name]          ' + $script:Gm.Fg + 'Pick or switch TUI color theme' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /context (/ctx) [win] [comp] ' + $script:Gm.Fg + 'Set context window & compact threshold' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /reasoning [arg]             ' + $script:Gm.Fg + 'Set view (compact|full|hide) or effort' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /status (/s, /tokens)        ' + $script:Gm.Fg + 'Show status dashboard, context & tokens' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /diagnostics [on|off]        ' + $script:Gm.Fg + 'Toggle capability/tool diagnostics' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /doctor                      ' + $script:Gm.Fg + 'Check runtime, config, endpoint & storage' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /mascot                      ' + $script:Gm.Fg + 'Display the Shellossus pixel mascot' + $script:Gm.Reset),
        ($script:Gm.BoldYellow + 'History, Undo & Compaction' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /todo (/td) [clear]          ' + $script:Gm.Fg + 'View or clear active task plan checklist' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /memory (/mem) [ws|global] ..' + $script:Gm.Fg + 'View, add, set, or clear agent memory' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /usage                       ' + $script:Gm.Fg + 'Show reported session token totals' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /changes                     ' + $script:Gm.Fg + 'List files changed in retained turns' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /diff [all]                  ' + $script:Gm.Fg + 'Preview last turn or all retained changes' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /checkpoint [name|list]      ' + $script:Gm.Fg + 'Mark or list local turn boundaries' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /restore [name]              ' + $script:Gm.Fg + 'Undo turns back to a checkpoint' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /undo [N] (/u)               ' + $script:Gm.Fg + 'Revert the last N turns (default 1)' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /retry                       ' + $script:Gm.Fg + 'Retry the last failed user request' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /continue [steps]            ' + $script:Gm.Fg + 'Continue after step limit or last reply' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /compact (/c) [focus]        ' + $script:Gm.Fg + 'Summarize older turns into a handoff' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /copy                        ' + $script:Gm.Fg + 'Copy last assistant response to clipboard' + $script:Gm.Reset),
        ($script:Gm.BoldYellow + 'Sessions & Branch Tree' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /sessions                    ' + $script:Gm.Fg + 'Browse and resume workspace sessions' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /resume (/r) [num|name]      ' + $script:Gm.Fg + 'Resume saved session (picker when no arg)' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /tree (/t) [entry-id]        ' + $script:Gm.Fg + 'View session tree or switch active branch' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /fork [entry-id] (/clone)    ' + $script:Gm.Fg + 'Fork current branch into a new session' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /name [name] | /save [name]  ' + $script:Gm.Fg + 'Name or save current session' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /export [path] | /import <p> ' + $script:Gm.Fg + 'Export HTML/JSONL or import JSONL session' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /new (/clear) | /exit (/q)   ' + $script:Gm.Fg + 'Start a fresh session or exit shellossus' + $script:Gm.Reset),
        ($script:Gm.BoldYellow + 'Delegation, Skills & Input Syntax' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /agents | /agent:<role> <q>  ' + $script:Gm.Fg + 'List or run subagents (recon|audit|craft)' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /skills | /skill:<name> [a]  ' + $script:Gm.Fg + 'List or invoke a SKILL.md skill directly' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  /<template> [args] | /reload ' + $script:Gm.Fg + 'Run prompt template or reload context' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  @path/to/file                ' + $script:Gm.Fg + 'Inline-attach workspace file into prompt' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  !cmd / !!cmd                 ' + $script:Gm.Fg + 'Run directly (! adds output, !! local)' + $script:Gm.Reset),
        ($script:Gm.Aqua + '  """ ... """ or trailing \    ' + $script:Gm.Fg + 'Multi-line prompt input block' + $script:Gm.Reset)
    )
    return @(Format-TuiCardBox -Header $hdr -BodyLines $body -Width $w)
}

function Write-TuiHelpCard {
    if ($script:OutputMode -eq 'json') { return }
    foreach ($ln in @(Format-TuiHelpCard)) {
        Write-Host $ln
    }
}
