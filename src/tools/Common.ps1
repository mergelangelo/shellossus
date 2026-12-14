# Runtime defaults and JSON parsing with lossless timestamp strings.

$script:CurrentTurnWrites = @()
$script:AgentPermission = 'Ask'
$script:OutputMode = 'text'
$script:ShowReasoning = 'compact'
# The bundled param block already initializes ReasoningEffort, NoTools and Diagnostics.
$script:EnabledTools = @()
$script:ExcludedTools = @()
$script:ActiveSessionId = ''
$script:ActiveSessionFile = ''
$script:ActiveModelId = ''
$script:MaxRepeatToolCalls = 3
$script:ActiveWorkspace = ''
$script:ActiveEndpoint = ''
$script:ActiveState = $null
$script:SubagentDepth = 0
$script:MaxSubagentDepth = 1
$script:ActiveSessionTodos = @()
$script:AutoApproveWeb = $false
$script:AutoApproveCommands = $false
$script:PermissionRevision = 0
$script:StartupAgentPermission = 'Ask'
$script:StartupPermissionSpecified = $false
if (-not (Get-Variable -Name StandaloneScriptPath -Scope Script -ErrorAction SilentlyContinue)) {
    $script:StandaloneScriptPath = ''
}
$script:InternalWorkerFailed = $false

$script:AgentMaxApiResponseBytes = 8MB
$script:AgentMaxToolArgumentBytes = 1MB
$script:AgentMaxTurnToolCalls = 128
$script:AgentMaxTurnPayloadBytes = 32MB
$script:AgentMaxBatchEdits = 64
$script:AgentMaxMemoryBytes = 256KB
$script:AgentMaxSessionBytes = 32MB
$script:AgentMaxSessionRecords = 10000
$script:AgentMaxTreeEntries = 5000
$script:AgentMaxUndoFrames = 20
$script:AgentMaxDiagnosticsEntries = 100
$script:AgentMaxWalkEntries = 10000
$script:RequestTimeoutSec = 180
$script:MinRequestTimeoutSec = 10
$script:MaxRequestTimeoutSec = 1800
$script:MaxStepRetryBudgetSec = 3600
$script:StreamRequests = $false
$script:StreamIncludeUsageSupported = $true
$script:SearchUrl = ''
$script:AuthHeaderName = 'Authorization'
$script:MaxOutputTokens = 0
$script:ModelTemperature = $null
$script:ExtraHttpHeaders = @{}
$script:AgentJsonSupportsDateKind = (Get-Command ConvertFrom-Json).Parameters.Keys -contains 'DateKind'

function Restore-AgentJsonStrings {
    param($Value)
    if ($Value -is [string]) {
        if ($Value.StartsWith('!')) { return $Value.Substring(1) }
    }
    elseif ($Value -is [array]) {
        for ($i = 0; $i -lt $Value.Count; $i++) {
            $Value[$i] = Restore-AgentJsonStrings -Value $Value[$i]
        }
    }
    elseif ($null -ne $Value -and $Value -isnot [ValueType]) {
        foreach ($property in $Value.PSObject.Properties) {
            $key = $property.Name
            $Value.$key = Restore-AgentJsonStrings -Value $Value.$key
        }
    }
    return ,$Value
}

function ConvertFrom-AgentJson {
    param([string]$Json)
    if ($script:AgentJsonSupportsDateKind) {
        return ($Json | ConvertFrom-Json -DateKind String -ErrorAction Stop)
    }
    if ($Json -notmatch '\d{4}-\d\d-\d\dT|\\u00[0-9a-f]{2}') {
        return ($Json | ConvertFrom-Json -ErrorAction Stop)
    }
    # Older parsers infer DateTime and lose the original offset and precision.
    # Prefix every string value once, leaving keys and escape sequences intact.
    $parts = $Json -split '("(?>[^"\\]+|\\.)*")'
    for ($i = 1; $i -lt $parts.Count; $i += 2) {
        if ($parts[$i + 1] -notmatch '^\s*:') {
            $parts[$i] = '"!' + $parts[$i].Substring(1)
        }
    }
    $parsed = ($parts -join '') | ConvertFrom-Json -ErrorAction Stop
    return (Restore-AgentJsonStrings -Value $parsed)
}
