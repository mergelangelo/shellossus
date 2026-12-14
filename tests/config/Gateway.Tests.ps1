$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\TestHelpers.ps1"

$envData = New-TestEnvironment
$testRoot = $envData.TestRoot
$workspacePath = $envData.Workspace

try {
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
            & "$PSScriptRoot\..\..\shellossus.ps1" -Setup -ConfigPath $searchCfgPath | Out-Null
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
                & "$PSScriptRoot\..\..\shellossus.ps1" -ConfigPath $badSearchEnvCfg -Workspace $workspacePath -Mode json -NoSession -Prompt 'hello' | Out-Null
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
            . "$PSScriptRoot\..\..\shellossus.ps1" -LibraryOnly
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
