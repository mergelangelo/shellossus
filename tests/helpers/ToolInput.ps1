$script:approval = ''
$script:prompts = 0
function Read-Host {
    param($Prompt)
    $script:prompts++
    if ($script:approval -is [array]) {
        $next = $script:approval[0]
        if ($script:approval.Count -le 1) { $script:approval = '' }
        else { $script:approval = @($script:approval[1..($script:approval.Count - 1)]) }
        return $next
    }
    return $script:approval
}
