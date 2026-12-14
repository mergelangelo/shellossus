$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\TestHelpers.ps1"

$envData = New-TestEnvironment
$testRoot = $envData.TestRoot
$workspacePath = $envData.Workspace

try {
    . "$PSScriptRoot\..\helpers\ToolInput.ps1"
    # Todo tool: aliases, argument normalization, validation, and checklist execution.
    Assert-True ((Resolve-ToolCanonicalName -Name 'manage_todo') -eq 'todo') 'Resolve-ToolCanonicalName manage_todo alias failed.'
    Assert-True ((Resolve-ToolCanonicalName -Name 'todos') -eq 'todo') 'Resolve-ToolCanonicalName todos alias failed.'
    Assert-True ((Resolve-ToolCanonicalName -Name 'tasks') -eq 'todo') 'Resolve-ToolCanonicalName tasks alias failed.'
    Assert-True ((Resolve-ToolCanonicalName -Name 'task_board') -eq 'todo') 'Resolve-ToolCanonicalName task_board alias failed.'

    $normTodoArgs = Format-TodoArguments -Arguments ([pscustomobject]@{ tasks = '[{"title":"Step 1","done":true},{"task":"Step 2","status":"in_progress"},{"text":"Step 3","status":"pending"}]' })
    Assert-True ($normTodoArgs.todos.Count -eq 3 -and $normTodoArgs.todos[0].content -eq 'Step 1' -and $normTodoArgs.todos[0].status -eq 'completed' -and $normTodoArgs.todos[1].content -eq 'Step 2' -and $normTodoArgs.todos[2].content -eq 'Step 3') 'Format-TodoArguments normalization failed.'

    $todoCall = @{
        id = 'td-1'
        function = @{
            name = 'todo'
            arguments = '{"todos":[{"content":"Setup environment","status":"completed"},{"content":"Implement feature","status":"in_progress"},{"content":"Add unit tests","status":"pending"}]}'
        }
    }
    $todoRes = Invoke-AgentTool -Root $workspacePath -Call $todoCall | ConvertFrom-Json
    Assert-True ($todoRes.success -and $todoRes.total -eq 3 -and $todoRes.completed -eq 1 -and $todoRes.in_progress -eq 1 -and $todoRes.pending -eq 1) 'Invoke-AgentTool todo execution failed.'
    Assert-True ($script:ActiveSessionTodos.Count -eq 3 -and $script:ActiveSessionTodos[0].content -eq 'Setup environment' -and $script:ActiveSessionTodos[0].status -eq 'completed') 'Invoke-AgentTool did not update $script:ActiveSessionTodos.'

    $badTodoCall = @{ id = 'td-bad'; function = @{ name = 'todo'; arguments = '{"todos":[{"content":"","status":"pending"}]}' } }
    $badTodoRes = Invoke-AgentTool -Root $workspacePath -Call $badTodoCall | ConvertFrom-Json
    Assert-True ($badTodoRes.error -like '*content*') 'todo tool did not reject empty content.'

    $badStatusCall = @{ id = 'td-bad-st'; function = @{ name = 'todo'; arguments = '{"todos":[{"content":"Valid task","status":"invalid_status"}]}' } }
    $badStatusRes = Invoke-AgentTool -Root $workspacePath -Call $badStatusCall | ConvertFrom-Json
    Assert-True ($badStatusRes.error -like '*status*') 'todo tool did not reject invalid status.'

    # Ask_user tool: aliases, argument normalization, plan-review approval, questions, and custom free text.
    Assert-True ((Resolve-ToolCanonicalName -Name 'ask') -eq 'ask_user') 'Resolve-ToolCanonicalName ask alias failed.'
    Assert-True ((Resolve-ToolCanonicalName -Name 'ask_user_question') -eq 'ask_user') 'Resolve-ToolCanonicalName ask_user_question alias failed.'
    Assert-True ((Resolve-ToolCanonicalName -Name 'plan_review') -eq 'ask_user') 'Resolve-ToolCanonicalName plan_review alias failed.'
    Assert-True ((Resolve-ToolCanonicalName -Name 'question') -eq 'ask_user') 'Resolve-ToolCanonicalName question alias failed.'

    $normAskQuestion = Format-AskUserArguments -Arguments ([pscustomobject]@{ question = 'Which framework?'; options = @('Pester 4', 'Pester 5') })
    Assert-True ($normAskQuestion.question -eq 'Which framework?' -and $normAskQuestion.intent -eq 'question' -and $normAskQuestion.options.Count -eq 2 -and $normAskQuestion.options[0].label -eq 'Pester 4' -and $normAskQuestion.allow_custom) 'Format-AskUserArguments question normalization failed.'

    $normPlanArgs = Format-AskUserArguments -Arguments ([pscustomobject]@{ prompt = 'Review refactor'; plan = "# Plan`n1. Do refactor" })
    Assert-True ($normPlanArgs.question -eq 'Review refactor' -and $normPlanArgs.intent -eq 'plan-review' -and $normPlanArgs.options.Count -eq 3 -and $normPlanArgs.options[0].value -eq 'Approve') 'Format-AskUserArguments plan-review default options failed.'

    $norm = Format-AskUserArguments -Arguments ([pscustomobject]@{
        question = 'Ship it?'
        plan_review = 'Do A then B'
    })
    Assert-True ($norm.intent -eq 'plan-review' -and $norm.plan -eq 'Do A then B') 'plan_review text was dropped.'

    $normPlanReview = Format-AskUserArguments -Arguments ([pscustomobject]@{
        question = 'Ship it?'
        planReview = 'Do A then B'
    })
    Assert-True ($normPlanReview.intent -eq 'plan-review' -and $normPlanReview.plan -eq 'Do A then B') 'planReview text was dropped.'

    $normPlanWins = Format-AskUserArguments -Arguments ([pscustomobject]@{
        question = 'Ship it?'
        plan = 'Original plan'
        plan_review = 'Do A then B'
    })
    Assert-True ($normPlanWins.intent -eq 'plan-review' -and $normPlanWins.plan -eq 'Original plan') 'plan lost to plan_review.'

    # A non-array options value must survive so the validator can reject it.
    $norm = Format-AskUserArguments -Arguments ([pscustomobject]@{ question = 'Q'; options = 123 })
    $threw = $false
    $throwText = ''
    try { Test-AgentToolArguments -Name 'ask_user' -Arguments $norm } catch { $threw = $true; $throwText = [string]$_.Exception.Message }
    Assert-True ($threw) 'options=123 was rewritten into Yes/No and passed validation.'
    Assert-True ($throwText -eq "Argument 'options' must be an array.") "options=123 validation error was: $throwText"

    $normFalseOpt = Format-AskUserArguments -Arguments ([pscustomobject]@{ question = 'Q'; options = $false })
    $threwFalseOpt = $false
    $throwTextFalse = ''
    try { Test-AgentToolArguments -Name 'ask_user' -Arguments $normFalseOpt } catch { $threwFalseOpt = $true; $throwTextFalse = [string]$_.Exception.Message }
    Assert-True ($threwFalseOpt) 'options=$false was rewritten into Yes/No and passed validation.'
    Assert-True ($throwTextFalse -eq "Argument 'options' must be an array.") "options=`$false validation error was: $throwTextFalse"

    # A JSON string of a scalar parses to a ValueType. It must stay a ValueType so validation rejects it.
    foreach ($badOpt in @('false', '123', 'true', '0')) {
        $normBadStr = Format-AskUserArguments -Arguments ([pscustomobject]@{ question = 'Q'; options = $badOpt })
        $threwBadStr = $false
        $throwBadStr = ''
        try { Test-AgentToolArguments -Name 'ask_user' -Arguments $normBadStr } catch { $threwBadStr = $true; $throwBadStr = [string]$_.Exception.Message }
        Assert-True ($threwBadStr) "options='$badOpt' was rewritten into Yes/No and passed validation."
        Assert-True ($throwBadStr -eq "Argument 'options' must be an array.") "options='$badOpt' validation error was: $throwBadStr"
    }

    $normJsonOpt = Format-AskUserArguments -Arguments ([pscustomobject]@{ question = 'Q'; options = '["A","B"]' })
    Assert-True ($normJsonOpt.options.Count -eq 2 -and $normJsonOpt.options[0].label -eq 'A' -and $normJsonOpt.options[1].value -eq 'B') 'JSON options array string was not normalized.'

    $normJsonObj = Format-AskUserArguments -Arguments ([pscustomobject]@{ question = 'Q'; options = '{"label":"Ship"}' })
    Assert-True ($normJsonObj.options.Count -eq 1 -and $normJsonObj.options[0].label -eq 'Ship' -and $normJsonObj.options[0].value -eq 'Ship') 'JSON options object string was not normalized.'

    $normEmptyArr = Format-AskUserArguments -Arguments ([pscustomobject]@{ question = 'Q'; options = '[]' })
    Assert-True ($normEmptyArr.options.Count -eq 2 -and $normEmptyArr.options[0].value -eq 'Yes' -and $normEmptyArr.options[1].value -eq 'No') 'Empty JSON options array did not become Yes/No.'

    $normEmptyPlan = Format-AskUserArguments -Arguments ([pscustomobject]@{ question = 'Q'; intent = 'plan-review'; options = '[]' })
    Assert-True ($normEmptyPlan.options.Count -eq 3 -and $normEmptyPlan.options[0].value -eq 'Approve') 'Empty JSON options array did not use plan-review defaults.'

    $normLabelOpt = Format-AskUserArguments -Arguments ([pscustomobject]@{ question = 'Q'; options = ([pscustomobject]@{ label = 'Ship' }) })
    Assert-True ($normLabelOpt.options.Count -eq 1 -and $normLabelOpt.options[0].label -eq 'Ship' -and $normLabelOpt.options[0].value -eq 'Ship') 'Single labeled options object was not normalized.'

    $normOmitOpt = Format-AskUserArguments -Arguments ([pscustomobject]@{ question = 'Q' })
    Assert-True ($normOmitOpt.intent -eq 'question' -and $normOmitOpt.options.Count -eq 2 -and $normOmitOpt.options[0].value -eq 'Yes' -and $normOmitOpt.options[1].value -eq 'No') 'Omitted options did not become Yes/No.'

    $normOmitPlanOpt = Format-AskUserArguments -Arguments ([pscustomobject]@{ question = 'Q'; intent = 'plan-review' })
    Assert-True ($normOmitPlanOpt.intent -eq 'plan-review' -and $normOmitPlanOpt.options.Count -eq 3 -and $normOmitPlanOpt.options[0].value -eq 'Approve' -and $normOmitPlanOpt.options[1].value -eq 'Revise' -and $normOmitPlanOpt.options[2].value -eq 'Decline') 'Omitted plan-review options did not use the plan-review defaults.'

    # Test execution: plan approval by index '1'
    $script:approval = '1'
    $planCall = @{
        id = 'ask-plan-1'
        function = @{
            name = 'ask_user'
            arguments = '{"question":"Approve refactoring plan?","intent":"plan-review","plan":"# Refactor Plan\n1. Add tests\n2. Modify src"}'
        }
    }
    $planRes = Invoke-AgentTool -Root $workspacePath -Call $planCall | ConvertFrom-Json
    Assert-True ($planRes.question -eq 'Approve refactoring plan?' -and $planRes.intent -eq 'plan-review' -and $planRes.approved -and $planRes.answer -eq 'Approve' -and (-not $planRes.cancelled)) 'ask_user plan approval failed.'

    foreach ($explicitChoice in @('approve', 'Approve (Recommended)')) {
        $script:approval = $explicitChoice
        $planRes = Invoke-AgentTool -Root $workspacePath -Call $planCall | ConvertFrom-Json
        Assert-True ($planRes.approved -and $planRes.answer -eq 'Approve' -and $null -eq $planRes.custom) "Exact plan choice was not approved: $explicitChoice"
    }
    foreach ($feedback in @('Approve only after you remove the migration', 'Okay, but do not implement yet', 'Yes', 'Appr')) {
        $script:approval = $feedback
        $planRes = Invoke-AgentTool -Root $workspacePath -Call $planCall | ConvertFrom-Json
        Assert-True (-not $planRes.approved -and -not $planRes.cancelled -and $planRes.answer -ceq $feedback -and $planRes.custom -ceq $feedback) "Free text was not returned as feedback: $feedback"
    }
    $script:approval = @('4', 'Approve')
    $planRes = Invoke-AgentTool -Root $workspacePath -Call $planCall | ConvertFrom-Json
    Assert-True (-not $planRes.approved -and -not $planRes.cancelled -and $planRes.custom -ceq 'Approve') 'Custom feedback matching an option was treated as approval.'

    $strictPlan = @{ function = @{ name = 'ask_user'; arguments = '{"question":"Approve?","intent":"plan-review","allow_custom":false}' } }
    $script:approval = 'Appr'
    $planRes = Invoke-AgentTool -Root $workspacePath -Call $strictPlan | ConvertFrom-Json
    Assert-True (-not $planRes.approved -and $planRes.cancelled) 'A prefix selected an approval option with custom responses disabled.'

    $conditionalPlan = @{ function = @{ name = 'ask_user'; arguments = '{"question":"Approve?","intent":"plan-review","options":[{"label":"Approve","value":"Approve"},{"label":"Approve only after removing the migration","value":"Approve"},{"label":"Yes, after revision","value":"Yes, after revision"}]}' } }
    foreach ($choice in @('2', '3', 'Approve')) {
        $script:approval = $choice
        $planRes = Invoke-AgentTool -Root $workspacePath -Call $conditionalPlan | ConvertFrom-Json
        Assert-True (-not $planRes.approved -and -not $planRes.cancelled) "Conditional or ambiguous plan choice was approved: $choice"
    }

    # Test execution: choice by label
    $script:approval = 'Pester 5'
    $qCall = @{
        id = 'ask-q-1'
        function = @{
            name = 'ask_user'
            arguments = '{"question":"Select test framework","options":["Pester 4","Pester 5"]}'
        }
    }
    $qRes = Invoke-AgentTool -Root $workspacePath -Call $qCall | ConvertFrom-Json
    Assert-True ($qRes.answer -eq 'Pester 5' -and (-not $qRes.approved) -and (-not $qRes.cancelled)) 'ask_user question choice failed.'

    # Test execution: select 'Other' option by number (3) and provide custom response
    $script:approval = @('3', 'Mocha')
    $qOtherCall = @{
        id = 'ask-q-other'
        function = @{
            name = 'ask_user'
            arguments = '{"question":"Select test framework","options":["Pester 4","Pester 5"]}'
        }
    }
    $qOtherRes = Invoke-AgentTool -Root $workspacePath -Call $qOtherCall | ConvertFrom-Json
    Assert-True ($qOtherRes.answer -eq 'Mocha' -and $qOtherRes.custom -eq 'Mocha' -and (-not $qOtherRes.approved) -and (-not $qOtherRes.cancelled)) 'ask_user Other choice failed.'

    # Test execution: custom free-text feedback
    $script:approval = 'Please add backward compatibility'
    $customCall = @{
        id = 'ask-custom-1'
        function = @{
            name = 'ask_user'
            arguments = '{"question":"Approve changes?","intent":"plan-review"}'
        }
    }
    $customRes = Invoke-AgentTool -Root $workspacePath -Call $customCall | ConvertFrom-Json
    Assert-True ($customRes.custom -eq 'Please add backward compatibility' -and (-not $customRes.approved) -and (-not $customRes.cancelled)) 'ask_user custom feedback failed.'

    # Test execution: cancel on empty input
    $script:approval = ''
    $cancelCall = @{
        id = 'ask-cancel-1'
        function = @{
            name = 'ask_user'
            arguments = '{"question":"Continue?"}'
        }
    }
    $cancelRes = Invoke-AgentTool -Root $workspacePath -Call $cancelCall | ConvertFrom-Json
    Assert-True ($cancelRes.cancelled -and $null -eq $cancelRes.answer) 'ask_user cancellation failed.'

    # Validation: empty question rejected
    $badAskCall = @{ id = 'ask-bad'; function = @{ name = 'ask_user'; arguments = '{"question":""}' } }
    $badAskRes = Invoke-AgentTool -Root $workspacePath -Call $badAskCall | ConvertFrom-Json
    Assert-True ($badAskRes.error -like '*question*') 'ask_user tool did not reject empty question.'

    # Regression: ask_user in -Mode json must return status=cancelled immediately without calling Read-Host.
    $prevModeAsk = $script:OutputMode
    $script:OutputMode = 'json'
    $savedApprovalAsk = $script:approval
    $script:approval = $null
    try {
        $jsonAskRes = Invoke-AgentTool -Root $workspacePath -Call $cancelCall | ConvertFrom-Json
        Assert-True ($jsonAskRes.status -eq 'cancelled' -and $jsonAskRes.cancelled -and (-not $jsonAskRes.approved) -and $null -eq $jsonAskRes.answer) 'ask_user in JSON mode did not cancel immediately.'
    }
    finally {
        $script:OutputMode = $prevModeAsk
        $script:approval = $savedApprovalAsk
    }
}
finally {
    Remove-TestEnvironment -Env $envData
}
