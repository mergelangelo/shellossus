# Standalone themed HTML export.

function Export-AgentSessionHtml {
    param($State, [string]$OutputPath)
    $title = if ($State.session_name) { [string]$State.session_name } elseif ($State.session_id) { [string]$State.session_id } else { 'shellossus session' }
    $cards = @()
    foreach ($m in @($State.messages)) {
        $role = [string]$m.role
        if ($role -eq 'system') { continue }
        if ($role -eq 'user' -and $m.content -and ([string]$m.content).StartsWith('[Capability State Change]')) { continue }
        $isCompaction = ($m.entry_type -eq 'compaction') -or ($role -eq 'user' -and $m.content -and ([string]$m.content).StartsWith('[Compacted Conversation Summary]'))
        $roleLabel = if ($isCompaction) { 'COMPACTION SUMMARY' } else { $role.ToUpper() }
        $bodyParts = @()
        if ($m.reasoning_content) {
            $bodyParts += '<div class="reasoning"><strong>Thinking:</strong><pre>' + (Escape-XmlText ([string]$m.reasoning_content)) + '</pre></div>'
        }
        if ($m.content) {
            $bodyParts += '<pre class="content">' + (Escape-XmlText ([string]$m.content)) + '</pre>'
        }
        if ($m.tool_calls) {
            foreach ($tc in @($m.tool_calls)) {
                $fnName = if ($tc.function -and $tc.function.name) { [string]$tc.function.name } else { 'tool' }
                $fnArgs = if ($tc.function -and $tc.function.arguments) { [string]$tc.function.arguments } else { '{}' }
                $bodyParts += '<div class="tool-call"><code>' + (Escape-XmlText "$fnName($fnArgs)") + '</code></div>'
            }
        }
        $idBadge = if ($m.id) { ' <span class="badge">#' + (Escape-XmlText ([string]$m.id)) + '</span>' } else { '' }
        $cards += ('<div class="card role-' + (Escape-XmlText $role) + '"><div class="role-header">' + (Escape-XmlText $roleLabel) + $idBadge + '</div>' + ($bodyParts -join "`n") + '</div>')
    }
    $th = if ($script:ActiveThemeSpec) { $script:ActiveThemeSpec } else { (Get-AgentThemesCatalog)[0] }
    $html = @(
        '<!DOCTYPE html>',
        '<html lang="en"><head><meta charset="utf-8">',
        ('<title>' + (Escape-XmlText $title) + '</title>'),
        '<style>',
        ("body { background: $($th.bg_outer); color: $($th.fg); font-family: Consolas, monospace; margin: 2rem auto; max-width: 960px; padding: 0 1rem; }"),
        ("h1 { color: $($th.green); border-bottom: 1px solid $($th.bg1); padding-bottom: 0.5rem; }"),
        (".meta { color: $($th.grey1); margin-bottom: 1.5rem; font-size: 0.9rem; }"),
        (".card { background: $($th.bg0); border: 1px solid $($th.bg1); border-radius: 6px; padding: 1rem; margin-bottom: 1rem; }"),
        (".role-user { border-left: 4px solid $($th.blue); }"),
        (".role-assistant { border-left: 4px solid $($th.green); }"),
        (".role-tool { border-left: 4px solid $($th.yellow); background: $($th.bg_outer); }"),
        (".role-header { font-weight: bold; margin-bottom: 0.5rem; color: $($th.orange); }"),
        (".badge { color: $($th.grey1); font-weight: normal; font-size: 0.85rem; }"),
        (".reasoning { color: $($th.grey1); border-left: 2px solid $($th.grey0); padding-left: 0.75rem; margin-bottom: 0.5rem; }"),
        (".tool-call { color: $($th.yellow); margin-top: 0.5rem; }"),
        'pre { white-space: pre-wrap; word-wrap: break-word; margin: 0; }',
        '</style></head><body>',
        ('<h1>' + (Escape-XmlText $title) + '</h1>'),
        ('<div class="meta">Session: ' + (Escape-XmlText ([string]$State.session_id)) + ' | Model: ' + (Escape-XmlText ([string]$State.model)) + ' | Workspace: ' + (Escape-XmlText ([string]$State.workspace)) + '</div>'),
        ($cards -join "`n"),
        '</body></html>'
    ) -join "`n"
    $parent = Split-Path $OutputPath -Parent
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force -ErrorAction Stop | Out-Null
    }
    Set-Content -LiteralPath $OutputPath -Value $html -Encoding UTF8 -ErrorAction Stop
    return $OutputPath
}
