$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\TestHelpers.ps1"

$envData = New-TestEnvironment
$testRoot = $envData.TestRoot
$workspacePath = $envData.Workspace

try {
    . "$PSScriptRoot\..\helpers\ToolInput.ps1"
    # Web tools: fetch_url (HTML stripping, entity decoding, scheme guard) and web_search.
    Assert-True ((ConvertTo-UrlEncodedString -Text 'a b?') -eq 'a+b%3F') 'ConvertTo-UrlEncodedString failed.'
    $supplementary = ([string][char]0xD83D) + ([string][char]0xDE00)
    Assert-True ((ConvertTo-UrlEncodedString -Text $supplementary) -eq '%F0%9F%98%80') 'Search Unicode surrogate encoding failed.'
    $badSurrogateRejected = $false
    try { $null = ConvertTo-UrlEncodedString -Text ([string][char]0xD83D) } catch { $badSurrogateRejected = $true }
    Assert-True $badSurrogateRejected 'An invalid Unicode surrogate was accepted.'
    $cleanHtml = ConvertFrom-HtmlToText -Html '<html><head><style>body{}</style><script>alert(1)</script></head><body><h1>Title</h1><p>Hello &amp; world</p></body></html>'
    Assert-True ($cleanHtml.Contains('Title') -and $cleanHtml.Contains('Hello & world') -and (-not $cleanHtml.Contains('alert(1)'))) "ConvertFrom-HtmlToText unexpected: $cleanHtml"

    $badSchemeRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-bad'; function = @{ name = 'fetch_url'; arguments = '{"url":"file:///etc/passwd"}' } } | ConvertFrom-Json
    Assert-True ($badSchemeRes.error -like '*http*') 'fetch_url must reject non-http/https URLs.'

    function Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
        if ($Uri -like '*duckduckgo*') {
            $ddgHtml = '<div class="result"><a class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.com%2Fdocs">Example Docs</a><a class="result__snippet">Official documentation snippet.</a></div>'
            Set-Content -LiteralPath $OutFile -Value $ddgHtml -Encoding UTF8 -NoNewline
        }
        else {
            $pageHtml = '<html><body><h1>Guide</h1><p>PowerShell 5.1 guide text.</p></body></html>'
            Set-Content -LiteralPath $OutFile -Value $pageHtml -Encoding UTF8 -NoNewline
        }
    }
    $script:WebDownloadUseHostCommand = $true
    $savedWebDownloadApproval = $script:AutoApproveWeb
    $script:AutoApproveWeb = $true
    try {
        $fetchRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-fetch'; function = @{ name = 'fetch_url'; arguments = '{"url":"https://example.com/docs"}' } } | ConvertFrom-Json
        Assert-True ($fetchRes.url -eq 'https://example.com/docs' -and $fetchRes.content.Contains('PowerShell 5.1 guide text.')) 'fetch_url failed to return cleaned page content.'

        $searchRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-search'; function = @{ name = 'web_search'; arguments = '{"query":"powershell 5.1","limit":5}' } } | ConvertFrom-Json
        Assert-True ($searchRes.count -eq 1 -and $searchRes.results[0].title -eq 'Example Docs' -and $searchRes.results[0].url -eq 'https://example.com/docs') 'web_search failed to parse search results.'

        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            Set-Content -LiteralPath $OutFile -Value ('a' * 2100000) -Encoding UTF8 -NoNewline
        }
        $largeFetch = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-large'; function = @{ name = 'fetch_url'; arguments = '{"url":"https://example.com/large"}' } } | ConvertFrom-Json
        Assert-True ($largeFetch.error -like '*exceeds*') 'fetch_url accepted an oversized response.'
        $largeSearch = Invoke-AgentTool -Root $workspacePath -Call @{ id = 's-large'; function = @{ name = 'web_search'; arguments = '{"query":"large"}' } } | ConvertFrom-Json
        Assert-True ($largeSearch.error -like '*exceeds*') 'web_search accepted an oversized response.'

        # Regression (Item 12a): Invoke-AgentWebDownload propagates HTTP/network failure reason instead of blind 'Web request failed.'
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            throw 'Response status code does not indicate success: 404 (Not Found).'
        }
        $errFetch = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-404'; function = @{ name = 'fetch_url'; arguments = '{"url":"https://example.com/missing"}' } } | ConvertFrom-Json
        Assert-True ($errFetch.error -like '*404*' -and $errFetch.error -like '*Not Found*') 'fetch_url did not surface HTTP 404 failure details.'

        # Regression (Item 12b): ConvertFrom-UrlEncodedString decodes multi-byte UTF-8 (Cyrillic and 4-byte UTF-8) in URLs and web_search results.
        $expectedCyrillicWord = ([string][char]0x0447) + ([string][char]0x0442) + ([string][char]0x043E) + '?'
        $decodedCyrUrl = ConvertFrom-UrlEncodedString -Text 'https%3A%2F%2Fru.wikipedia.org%2Fwiki%2F%D1%87%D1%82%D0%BE%3F'
        Assert-True ($decodedCyrUrl -eq ('https://ru.wikipedia.org/wiki/' + $expectedCyrillicWord)) 'ConvertFrom-UrlEncodedString failed to decode Cyrillic UTF-8 percent-encoded URL.'
        $expectedEmoji = ([string][char]0xD83D) + ([string][char]0xDE00)
        $decodedEmoji = ConvertFrom-UrlEncodedString -Text 'https://example.com/%F0%9F%98%80'
        Assert-True ($decodedEmoji -eq ('https://example.com/' + $expectedEmoji)) 'ConvertFrom-UrlEncodedString failed to decode 4-byte UTF-8 sequence into surrogate pair.'

        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $ddgUtf8Html = '<div class="result"><a class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fru.wikipedia.org%2Fwiki%2F%D1%87%D1%82%D0%BE%3F">Wiki Article</a><a class="result__snippet">UTF-8 snippet.</a></div>'
            Set-Content -LiteralPath $OutFile -Value $ddgUtf8Html -Encoding UTF8 -NoNewline
        }
        $utf8SearchRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-search-utf8'; function = @{ name = 'web_search'; arguments = '{"query":"utf8 test","limit":5}' } } | ConvertFrom-Json
        Assert-True ($utf8SearchRes.count -eq 1 -and $utf8SearchRes.results[0].url -eq ('https://ru.wikipedia.org/wiki/' + $expectedCyrillicWord)) 'web_search corrupted multi-byte UTF-8 URL in DuckDuckGo redirect.'

        # SHELLOSSUS_SEARCH_URL precedence (env > script:SearchUrl > DuckDuckGo), {query} placeholder, and JSON search formats.
        $savedToolSearchUrl = $script:SearchUrl
        $savedEnvSearchUrl = $env:SHELLOSSUS_SEARCH_URL
        $script:capturedSearchUris = @()
        $script:mockSearchBody = ''
        function Invoke-WebRequest {
            param($Uri, $Method, $Headers, $ContentType, $Body, $TimeoutSec, $ErrorAction, [switch]$UseBasicParsing, $OutFile)
            $script:capturedSearchUris += [string]$Uri
            Set-Content -LiteralPath $OutFile -Value $script:mockSearchBody -Encoding UTF8 -NoNewline
        }
        try {
            Remove-Item -LiteralPath 'Env:SHELLOSSUS_SEARCH_URL' -ErrorAction SilentlyContinue
            $script:SearchUrl = 'https://searx.example.com/search?q={query}&format=json'
            $script:mockSearchBody = '{"results":[{"title":"<b>PS 5.1</b> Ref","url":"https://docs.example.com/ps51","content":"Official <i>PowerShell</i> reference."},{"title":"Second","url":"https://docs.example.com/2","content":"Second item."}]}'
            $searxRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-searx'; function = @{ name = 'web_search'; arguments = '{"query":"powershell 5.1","limit":1}' } } | ConvertFrom-Json
            Assert-True ($script:capturedSearchUris[-1] -ceq 'https://searx.example.com/search?q=powershell+5.1&format=json') "web_search did not expand {query} from script:SearchUrl: $($script:capturedSearchUris[-1])"
            Assert-True ($searxRes.count -eq 1 -and $searxRes.results[0].title -ceq 'PS 5.1 Ref' -and $searxRes.results[0].url -ceq 'https://docs.example.com/ps51' -and $searxRes.results[0].snippet -ceq 'Official PowerShell reference.') 'web_search failed to parse SearXNG JSON results or respect limit.'

            # Env SHELLOSSUS_SEARCH_URL overrides script:SearchUrl; Brave-style nested web.results works.
            $env:SHELLOSSUS_SEARCH_URL = 'https://brave.example.com/res/v1/web/search?q='
            $script:mockSearchBody = '{"web":{"results":[{"title":"Brave Hit","url":"https://brave.example.com/hit","description":"Brave snippet text."}]}}'
            $braveRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-brave'; function = @{ name = 'web_search'; arguments = '{"query":"clm test","limit":5}' } } | ConvertFrom-Json
            Assert-True ($script:capturedSearchUris[-1] -ceq 'https://brave.example.com/res/v1/web/search?q=clm+test') "Env SHELLOSSUS_SEARCH_URL did not override script:SearchUrl: $($script:capturedSearchUris[-1])"
            Assert-True ($braveRes.count -eq 1 -and $braveRes.results[0].title -ceq 'Brave Hit' -and $braveRes.results[0].snippet -ceq 'Brave snippet text.') 'web_search failed to parse Brave-style JSON web.results.'

            # Top-level JSON array with link/snippet works, and code-like angle brackets in snippets are preserved.
            $script:mockSearchBody = '[{"title":"Array Hit","link":"https://array.example.com/1","snippet":"Check if (a < b && c > d) and vector<int> &amp; <b>bold</b>."}]'
            $arrRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-json-arr'; function = @{ name = 'web_search'; arguments = '{"query":"arr","limit":5}' } } | ConvertFrom-Json
            Assert-True ($arrRes.count -eq 1 -and $arrRes.results[0].url -ceq 'https://array.example.com/1' -and $arrRes.results[0].snippet -ceq 'Check if (a < b && c > d) and vector<int> & bold.') "web_search corrupted code angle brackets or HTML in JSON snippet: $($arrRes.results[0].snippet)"

            # Runtime env SHELLOSSUS_SEARCH_URL rejects authority hijack (missing path/query or {query} in host).
            foreach ($hijackSearchEnv in @('https://search.example.com', 'https://{query}.example.com/search')) {
                $env:SHELLOSSUS_SEARCH_URL = $hijackSearchEnv
                $hijackRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-hijack'; function = @{ name = 'web_search'; arguments = '{"query":".attacker.com","limit":5}' } } | ConvertFrom-Json
                Assert-True ([bool]$hijackRes.error) "Invoke-AgentWebSearch allowed unsafe runtime SHELLOSSUS_SEARCH_URL: $hijackSearchEnv"
            }
            $env:SHELLOSSUS_SEARCH_URL = 'https://brave.example.com/res/v1/web/search?q='

            # Malformed JSON response fails closed with a clear error.
            $script:mockSearchBody = '{"results":[{"title":"broken"'
            $badJsonRes = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-bad-json'; function = @{ name = 'web_search'; arguments = '{"query":"broken","limit":5}' } } | ConvertFrom-Json
            Assert-True ($badJsonRes.error -like '*invalid JSON*') "Malformed JSON search response did not fail closed: $($badJsonRes | ConvertTo-Json -Compress)"
        }
        finally {
            $script:SearchUrl = $savedToolSearchUrl
            if ($null -eq $savedEnvSearchUrl) { Remove-Item -LiteralPath 'Env:SHELLOSSUS_SEARCH_URL' -ErrorAction SilentlyContinue }
            else { $env:SHELLOSSUS_SEARCH_URL = $savedEnvSearchUrl }
            Remove-Variable -Name capturedSearchUris, mockSearchBody -Scope Script -ErrorAction SilentlyContinue
        }
    }
    finally {
        $script:AutoApproveWeb = $savedWebDownloadApproval
        Remove-Variable -Name WebDownloadUseHostCommand -Scope Script -ErrorAction SilentlyContinue
        Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
    }

    # Regression (Item 12c): SSRF protection blocks localhost, loopback, link-local metadata, private IPv4/IPv6, and obfuscated numeric IPs.
    foreach ($unsafeUrl in @(
        'http://localhost/admin',
        'http://localhost:8080/api',
        'http://sub.localhost/test',
        'http://127.0.0.1:9000/health',
        'http://169.254.169.254/latest/meta-data/',
        'http://10.0.0.1/internal',
        'http://172.16.0.1/secret',
        'http://172.31.255.254/secret',
        'http://192.168.1.1/router',
        'http://[::1]:8080/loopback',
        'http://[fe80::1]/linklocal',
        'http://[fd00::1]/ula',
        'http://2130706433/decimal-loopback',
        'http://0x7f000001/hex-loopback',
        'http://0177.0.0.1/octal-loopback',
        'http://metadata.google.internal/computeMetadata/v1/'
    )) {
        $ssrfThrew = $false
        try {
            $null = Test-SafeWebUrl -Url $unsafeUrl
        }
        catch {
            $ssrfThrew = $true
        }
        Assert-True $ssrfThrew "Test-SafeWebUrl failed to block unsafe SSRF URL: $unsafeUrl"
        $ssrfFetch = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-ssrf'; function = @{ name = 'fetch_url'; arguments = (@{ url = $unsafeUrl } | ConvertTo-Json -Compress) } } | ConvertFrom-Json
        Assert-True ($null -ne $ssrfFetch.error -and $ssrfFetch.error.Length -gt 0) "fetch_url did not block unsafe SSRF URL: $unsafeUrl"
    }

    # Web approval is independent of file approval and cancels without prompting in JSON mode.
    $savedApprovalWeb = $script:approval
    $savedPermWeb = $script:AgentPermission
    $savedModeWeb = $script:OutputMode
    try {
        $script:approval = 'n'
        $script:AgentPermission = 'Ask'
        $askCancelFetch = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-ask-no'; function = @{ name = 'fetch_url'; arguments = '{"url":"https://example.com/docs"}' } } | ConvertFrom-Json
        Assert-True ($askCancelFetch.status -eq 'cancelled') 'fetch_url in Ask mode did not cancel when declined.'
        $askCancelSearch = Invoke-AgentTool -Root $workspacePath -Call @{ id = 's-ask-no'; function = @{ name = 'web_search'; arguments = '{"query":"powershell"}' } } | ConvertFrom-Json
        Assert-True ($askCancelSearch.status -eq 'cancelled') 'web_search in Ask mode did not cancel when declined.'

        $script:AgentPermission = 'ReadOnly'
        $roCancelFetch = Invoke-AgentTool -Root $workspacePath -Call @{ id = 'w-ro-no'; function = @{ name = 'fetch_url'; arguments = '{"url":"https://example.com/docs"}' } } | ConvertFrom-Json
        Assert-True ($roCancelFetch.status -eq 'cancelled') 'fetch_url in ReadOnly mode did not require confirmation.'

        $script:AgentPermission = 'AutoEdit'
        $webConfirm = Request-AgentWebConfirmation -ToolName 'fetch_url' -Target 'https://example.com/docs'
        Assert-True (-not $webConfirm.approved -and ($webConfirm.response | ConvertFrom-Json).status -eq 'cancelled') 'AutoEdit bypassed web confirmation.'
        $script:OutputMode = 'json'
        $script:approval = $null
        $promptCount = $script:prompts
        foreach ($mode in @('Ask', 'AutoEdit')) {
            $script:AgentPermission = $mode
            $webConfirm = Request-AgentWebConfirmation -ToolName 'fetch_url' -Target 'https://example.com/docs'
            Assert-True (-not $webConfirm.approved -and ($webConfirm.response | ConvertFrom-Json).status -eq 'cancelled' -and $script:prompts -eq $promptCount) "Web confirmation in JSON mode under $mode did not cancel immediately."
        }
        $script:AgentPermission = 'Auto'
        Assert-True ((Request-AgentWebConfirmation -ToolName 'fetch_url' -Target 'https://example.com/docs').approved) 'Auto mode did not approve a web request.'
    }
    finally {
        $script:approval = $savedApprovalWeb
        $script:AgentPermission = $savedPermWeb
        $script:OutputMode = $savedModeWeb
    }
}
finally {
    Remove-TestEnvironment -Env $envData
}
