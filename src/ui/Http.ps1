# Local manager HTTP listener, request validation, static file server, and browser security policy helpers.

$script:UiModuleRoot = $PSScriptRoot
foreach ($subModule in @('UpdateCheck.ps1', 'SelfUpdate.ps1', 'Bridge.ps1')) {
    $subModulePath = Join-Path $script:UiModuleRoot $subModule
    if (Test-Path -LiteralPath $subModulePath -PathType Leaf) {
        . $subModulePath
    }
}

function Get-MimeType {
    param([string]$Path)
    switch ([IO.Path]::GetExtension($Path).ToLowerInvariant()) {
        '.html' { return 'text/html; charset=utf-8' }
        '.js' { return 'text/javascript; charset=utf-8' }
        '.css' { return 'text/css; charset=utf-8' }
        '.json' { return 'application/json; charset=utf-8' }
        '.svg' { return 'image/svg+xml' }
        '.png' { return 'image/png' }
        '.ico' { return 'image/x-icon' }
        default { return 'application/octet-stream' }
    }
}

function Get-ManagerHttpSecurityHeaders {
    return [ordered]@{
        'Content-Security-Policy' = "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; font-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'; form-action 'self'"
        'X-Content-Type-Options' = 'nosniff'
        'X-Frame-Options' = 'DENY'
        'Referrer-Policy' = 'no-referrer'
        'Permissions-Policy' = 'camera=(), microphone=(), geolocation=()'
        'Cross-Origin-Resource-Policy' = 'same-origin'
    }
}

function Write-HttpResponse {
    param(
        [System.Net.HttpListenerContext]$Context,
        [int]$StatusCode,
        [string]$ContentType,
        [byte[]]$Bytes,
        [string]$CacheControl = 'no-store',
        [switch]$HeadOnly
    )

    try {
        $response = $Context.Response
        $response.StatusCode = $StatusCode
        $response.ContentType = $ContentType
        $response.ContentLength64 = $Bytes.LongLength
        $response.Headers['Cache-Control'] = $CacheControl
        foreach ($header in (Get-ManagerHttpSecurityHeaders).GetEnumerator()) {
            $response.Headers[$header.Key] = $header.Value
        }
        if (-not $HeadOnly -and $Bytes.Length -gt 0) {
            $response.OutputStream.Write($Bytes, 0, $Bytes.Length)
        }
        $response.Close()
    }
    catch [System.Net.HttpListenerException] {
        try { $Context.Response.Abort() } catch {}
    }
    catch [System.ObjectDisposedException] {
        # Client disconnected or aborted before the response finished writing.
    }
    catch [System.IO.IOException] {
        try { $Context.Response.Abort() } catch {}
    }
}

function Write-JsonResponse {
    param([System.Net.HttpListenerContext]$Context, [int]$StatusCode, $Value)
    $utf8 = if ($null -ne $script:Utf8Encoding) { $script:Utf8Encoding } else { New-Object System.Text.UTF8Encoding($false) }
    $bytes = $utf8.GetBytes((ConvertTo-Json -InputObject $Value -Depth 10 -Compress))
    Write-HttpResponse -Context $Context -StatusCode $StatusCode -ContentType 'application/json; charset=utf-8' -Bytes $bytes
}

function Write-TextResponse {
    param(
        [System.Net.HttpListenerContext]$Context,
        [int]$StatusCode,
        [string]$Content,
        [string]$ContentType = 'text/plain; charset=utf-8',
        [switch]$HeadOnly
    )
    $utf8 = if ($null -ne $script:Utf8Encoding) { $script:Utf8Encoding } else { New-Object System.Text.UTF8Encoding($false) }
    Write-HttpResponse -Context $Context -StatusCode $StatusCode -ContentType $ContentType -Bytes $utf8.GetBytes($Content) -HeadOnly:$HeadOnly
}

function Test-ApiToken {
    param([System.Net.HttpListenerRequest]$Request)
    $candidate = [string]$Request.Headers['X-Proxy-Manager-Token']
    if ([string]::IsNullOrEmpty($candidate) -or [string]::IsNullOrEmpty($script:SessionToken)) {
        return $false
    }
    if ($candidate.Length -ne $script:SessionToken.Length) {
        return $false
    }
    $diff = 0
    for ($i = 0; $i -lt $candidate.Length; $i++) {
        $diff = $diff -bor ([int][char]$candidate[$i] -bxor [int][char]$script:SessionToken[$i])
    }
    return ($diff -eq 0)
}

function Get-RequestBodyEncoding {
    param([System.Net.HttpListenerRequest]$Request)

    $contentType = [string]$Request.ContentType
    if (-not [string]::IsNullOrWhiteSpace($contentType) -and $contentType -match '(?i)charset\s*=\s*([^\s;]+)') {
        $charset = $Matches[1].Trim('"', "'")
        if (-not ($charset -match '^(?i)utf-?8$')) {
            try { return [System.Text.Encoding]::GetEncoding($charset) } catch {}
        }
    }
    # RFC 8259 JSON is UTF-8; Windows PowerShell 5.1 otherwise defaults
    # HttpListenerRequest.ContentEncoding to the legacy ANSI code page.
    return New-Object System.Text.UTF8Encoding($false, $true)
}

function Get-BodyText {
    param(
        [System.Net.HttpListenerRequest]$Request,
        [int]$MaximumBytes = 65536
    )

    Assert-ManagerRequestLength -ContentLength $Request.ContentLength64 -MaximumBytes $MaximumBytes
    if ($Request.ContentLength64 -eq 0) {
        return ''
    }
    $encoding = Get-RequestBodyEncoding $Request
    $memory = New-Object System.IO.MemoryStream
    $buffer = New-Object byte[] 4096
    $expectedLength = $Request.ContentLength64
    try {
        while ($true) {
            if ($expectedLength -ge 0 -and $memory.Length -ge $expectedLength) {
                break
            }
            $toRead = if ($expectedLength -ge 0) {
                [int][Math]::Min([long]$buffer.Length, ($expectedLength - $memory.Length))
            }
            else {
                $buffer.Length
            }
            $readCount = $Request.InputStream.Read($buffer, 0, $toRead)
            if ($readCount -le 0) {
                break
            }
            if (($memory.Length + $readCount) -gt $MaximumBytes) {
                throw [IO.InvalidDataException]::new("Request body exceeds the $MaximumBytes-byte limit.")
            }
            $memory.Write($buffer, 0, $readCount)
        }
        $rawBytes = $memory.ToArray()
        if ($rawBytes.Length -ge 3 -and $rawBytes[0] -eq 0xEF -and $rawBytes[1] -eq 0xBB -and $rawBytes[2] -eq 0xBF) {
            return $encoding.GetString($rawBytes, 3, ($rawBytes.Length - 3))
        }
        return $encoding.GetString($rawBytes)
    }
    finally {
        $memory.Dispose()
    }
}

function Serve-ManagerStaticFile {
    param([System.Net.HttpListenerContext]$Context, [string]$WebRoot)

    $method = $Context.Request.HttpMethod
    if ($method -notin @('GET', 'HEAD')) {
        Write-TextResponse $Context 405 'Method not allowed'
        return
    }
    $isHead = ($method -eq 'HEAD')
    $root = [IO.Path]::GetFullPath($WebRoot)
    try {
        # Use the escaped request path: HttpListener.Url can interpret an
        # encoded question mark as a query separator before validation.
        $rawPath = ($Context.Request.RawUrl -split '\?', 2)[0]
        $relativePath = [Uri]::UnescapeDataString($rawPath.TrimStart('/'))
        if ($relativePath -match '[\x00-\x1F<>:"|?*]') {
            throw [IO.InvalidDataException]::new('The requested path is invalid.')
        }
        foreach ($segment in ($relativePath -split '[\\/]')) {
            if ($segment -match '^(?i)(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\.|$)') {
                throw [IO.InvalidDataException]::new('Reserved device name is not allowed.')
            }
        }
        if ([string]::IsNullOrWhiteSpace($relativePath)) { $relativePath = 'index.html' }
        $candidate = [IO.Path]::GetFullPath((Join-Path $root $relativePath))
    }
    catch {
        Write-TextResponse $Context 400 'Invalid request path' -HeadOnly:$isHead
        return
    }
    if (-not ($candidate.Equals($root, [StringComparison]::OrdinalIgnoreCase) -or $candidate.StartsWith($root + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase))) {
        Write-TextResponse $Context 403 'Forbidden' -HeadOnly:$isHead
        return
    }
    if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
        $ext = [IO.Path]::GetExtension($relativePath)
        if ($relativePath.StartsWith('assets/', [StringComparison]::OrdinalIgnoreCase) -or
            (-not [string]::IsNullOrEmpty($ext) -and $ext -notmatch '^(?i)\.html?$')) {
            Write-TextResponse $Context 404 'Asset not found' -HeadOnly:$isHead
            return
        }
        $candidate = Join-Path $root 'index.html'
    }
    if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
        Write-TextResponse $Context 503 'React UI has not been built. Run npm install and npm run build in web/.' -HeadOnly:$isHead
        return
    }
    $cacheControl = if ([IO.Path]::GetFileName($candidate) -eq 'index.html') { 'no-store' } else { 'public, max-age=31536000, immutable' }
    Write-HttpResponse -Context $Context -StatusCode 200 -ContentType (Get-MimeType $candidate) -Bytes ([IO.File]::ReadAllBytes($candidate)) -CacheControl $cacheControl -HeadOnly:$isHead
}

function Handle-Request {
    param(
        [System.Net.HttpListenerContext]$Context,
        [switch]$Synchronous
    )

    $request = $Context.Request
    $path = $request.Url.AbsolutePath
    if ($path.StartsWith('/api/', [StringComparison]::OrdinalIgnoreCase)) {
        if (-not (Test-ManagerApiOrigin -Origin ([string]$request.Headers['Origin']) -BoundPort $script:BoundPort)) {
            Write-JsonResponse $Context 403 ([ordered]@{ code = 'ORIGIN_REJECTED'; error = 'The request origin is not allowed.' })
            return
        }
        if (-not (Test-ApiToken $request)) {
            Write-JsonResponse $Context 401 ([ordered]@{ code = 'INVALID_SESSION'; error = 'Invalid manager session token.' })
            return
        }
        $skipNetwork = [bool]($script:SmokeTestMode -or $script:BrowserTestMode)
        try {
            if ($path -eq '/api/state' -and $request.HttpMethod -eq 'GET') {
                Clear-ManagerWindowClosed
                if ($Synchronous) {
                    Write-JsonResponse $Context 200 (Get-LiveState)
                }
                else {
                    Request-LiveStateAsync -Context $Context
                }
                return
            }
            if ($path -eq '/api/update' -and $request.HttpMethod -in @('GET', 'POST')) {
                $forceUpdate = ($request.HttpMethod -eq 'POST')
                $cachedOnly = ($request.HttpMethod -eq 'GET') -and ($request.Url.Query -match '(?:^|[?&])cached=1(?:&|$)')
                $effectiveSkipNetwork = $skipNetwork -and (-not ([bool]$script:BrowserTestMode -and -not [string]::IsNullOrWhiteSpace($script:TestUpdateApiUrl)))
                if ($Synchronous) {
                    $apiOverride = if ([bool]$script:BrowserTestMode -and -not [string]::IsNullOrWhiteSpace($script:TestUpdateApiUrl)) { [string]$script:TestUpdateApiUrl } else { $script:DefaultReleasesApiUrl }
                    $allowTestHttp = [bool]$script:BrowserTestMode -and -not [string]::IsNullOrWhiteSpace($script:TestUpdateApiUrl)
                    Write-JsonResponse $Context 200 (Get-ManagerUpdateStatus -ConfigPath $script:Config -Force:$forceUpdate -SkipNetwork:$effectiveSkipNetwork -CachedOnly:$cachedOnly -ApiUrl $apiOverride -SelfUpdateState $script:SelfUpdateStatus -AllowLoopbackHttpForTests:$allowTestHttp)
                }
                else {
                    Request-UpdateStatusAsync -Context $Context -Force $forceUpdate -SkipNetwork $effectiveSkipNetwork -CachedOnly $cachedOnly
                }
                return
            }
            if ($path -eq '/api/update/apply' -and $request.HttpMethod -eq 'POST') {
                $applyBody = $null
                if ($request.ContentLength64 -gt 0) {
                    $applyBodyText = Get-BodyText $request
                    if (-not [string]::IsNullOrWhiteSpace($applyBodyText)) {
                        try { $applyBody = $applyBodyText | ConvertFrom-Json }
                        catch {
                            Write-JsonResponse $Context 400 ([ordered]@{ code = 'INVALID_JSON'; error = 'The request body is not valid JSON.' })
                            return
                        }
                    }
                }
                Request-SelfUpdateApplyAsync -Context $Context -Body $applyBody
                return
            }
            if ($path -eq '/api/update/restart' -and $request.HttpMethod -eq 'POST') {
                Request-HostRestart -Context $Context
                return
            }
            if ($path -eq '/api/heartbeat' -and $request.HttpMethod -eq 'POST') {
                Clear-ManagerWindowClosed
                Write-JsonResponse $Context 200 ([ordered]@{ ok = $true })
                return
            }
            if ($path -eq '/api/window-closed' -and $request.HttpMethod -eq 'POST') {
                Register-ManagerWindowClosed
                Write-JsonResponse $Context 200 ([ordered]@{ ok = $true })
                return
            }
            if ($path -eq '/api/action' -and $request.HttpMethod -eq 'POST') {
                try {
                    $bodyText = Get-BodyText $request
                }
                catch [IO.InvalidDataException] {
                    Write-JsonResponse $Context 413 ([ordered]@{ code = 'REQUEST_TOO_LARGE'; error = $_.Exception.Message })
                    return
                }
                catch [Text.DecoderFallbackException] {
                    Write-JsonResponse $Context 400 ([ordered]@{ code = 'INVALID_JSON'; error = 'Request body contains invalid UTF-8 bytes.' })
                    return
                }
                if ([string]::IsNullOrWhiteSpace($bodyText)) {
                    Write-JsonResponse $Context 400 ([ordered]@{ code = 'INVALID_REQUEST'; error = 'The request body is required.' })
                    return
                }
                try {
                    $body = $bodyText | ConvertFrom-Json
                }
                catch {
                    Write-JsonResponse $Context 400 ([ordered]@{ code = 'INVALID_JSON'; error = 'The request body is not valid JSON.' })
                    return
                }
                if ($Synchronous) {
                    Write-JsonResponse $Context 200 (Invoke-ApiAction $body)
                }
                else {
                    Request-ApiActionAsync -Context $Context -Body $body
                }
                return
            }
            Write-JsonResponse $Context 404 ([ordered]@{ error = 'API endpoint not found.' })
        }
        catch {
            $errCode = if ($_.Exception.Data.Contains('ManagerErrorCode')) { [string]$_.Exception.Data['ManagerErrorCode'] } else { '' }
            $statusCode = if ($errCode -in @('INVALID_REQUEST', 'INVALID_COMMAND')) { 400 } else { 500 }
            if ($statusCode -ge 500) {
                Add-WebLog $_.Exception.Message 'error'
            }
            Write-JsonResponse $Context $statusCode (ConvertTo-ManagerApiError $_.Exception)
        }
        return
    }
    Serve-ManagerStaticFile $Context $script:WebRoot
}

function Invoke-ManagerHttpRequest {
    param(
        [System.Net.HttpListenerContext]$Context,
        [switch]$Synchronous
    )

    try {
        Handle-Request -Context $Context -Synchronous:$Synchronous
    }
    catch {
        Add-WebLog "Request failed: $($_.Exception.Message)" 'error'
        Write-JsonResponse $Context 500 ([ordered]@{ code = 'REQUEST_FAILED'; error = 'The request could not be completed.' })
    }
}

function Start-ManagerHttpListener {
    param(
        [int]$PreferredPort,
        [int]$RetryPreferredCount = 0,
        [int]$RetryDelayMilliseconds = 100
    )

    for ($retry = 0; $retry -lt $RetryPreferredCount; $retry++) {
        $preferredListener = New-Object System.Net.HttpListener
        try {
            $preferredListener.Prefixes.Add("http://127.0.0.1:$PreferredPort/")
            $preferredListener.Start()
            try {
                $preferredListener.TimeoutManager.EntityBody = [TimeSpan]::FromSeconds(15)
                $preferredListener.TimeoutManager.HeaderWait = [TimeSpan]::FromSeconds(15)
            }
            catch {}
            $script:BoundPort = $PreferredPort
            $script:Listener = $preferredListener
            return
        }
        catch [System.Net.HttpListenerException] {
            $preferredListener.Close()
            Start-Sleep -Milliseconds $RetryDelayMilliseconds
        }
        catch {
            $preferredListener.Close()
            throw
        }
    }

    for ($candidatePort = $PreferredPort; $candidatePort -le ($PreferredPort + 20); $candidatePort++) {
        $candidateListener = New-Object System.Net.HttpListener
        try {
            $candidateListener.Prefixes.Add("http://127.0.0.1:$candidatePort/")
            $candidateListener.Start()
            try {
                $candidateListener.TimeoutManager.EntityBody = [TimeSpan]::FromSeconds(15)
                $candidateListener.TimeoutManager.HeaderWait = [TimeSpan]::FromSeconds(15)
            }
            catch {}
            $script:BoundPort = $candidatePort
            $script:Listener = $candidateListener
            return
        }
        catch [System.Net.HttpListenerException] {
            $candidateListener.Close()
            if ($candidatePort -eq ($PreferredPort + 20)) { throw }
        }
        catch {
            $candidateListener.Close()
            throw
        }
    }
}

function ConvertTo-ManagerApiError {
    param([System.Exception]$Exception)

    $body = [ordered]@{ error = $Exception.Message }
    if ($Exception.Data.Contains('ManagerErrorCode')) {
        $body.code = [string]$Exception.Data['ManagerErrorCode']
        $body.details = $Exception.Data['ManagerErrorDetails']
    }
    return $body
}

function Assert-UiBootstrapIdentityPath {
    param([string]$BootstrapIdentityFile)

    if ([string]::IsNullOrWhiteSpace($BootstrapIdentityFile) -or $BootstrapIdentityFile -match '[\x00-\x1F\x7F]') {
        throw (New-ManagerActionException 'BOOTSTRAP_IDENTITY_INVALID' 'The bootstrap SSH identity path is invalid.' @{})
    }
    $trimmed = $BootstrapIdentityFile.Trim()
    $expanded = [Environment]::ExpandEnvironmentVariables($trimmed)
    if ($trimmed.StartsWith('\\') -or $trimmed.StartsWith('//') -or
        $expanded.StartsWith('\\') -or $expanded.StartsWith('//')) {
        throw (New-ManagerActionException 'BOOTSTRAP_IDENTITY_INVALID' 'Network or device paths are not allowed for the bootstrap SSH identity.' @{})
    }
    $profileRoot = [IO.Path]::GetFullPath([Environment]::GetFolderPath('UserProfile')).TrimEnd('\')
    try {
        $resolved = Assert-SafeLocalFilePath -Path $trimmed -Label 'Bootstrap SSH identity'
    }
    catch {
        throw (New-ManagerActionException 'BOOTSTRAP_IDENTITY_INVALID' $_.Exception.Message @{ path = $trimmed })
    }
    if (-not $resolved.StartsWith(($profileRoot + '\'), [StringComparison]::OrdinalIgnoreCase)) {
        throw (New-ManagerActionException 'BOOTSTRAP_IDENTITY_INVALID' 'The bootstrap SSH identity must be located inside your Windows user profile directory.' @{ path = $resolved })
    }
    return $resolved
}

function Get-ManagerConfigValidationState {
    param(
        [string]$ConfigPath,
        [string]$ManagerPath
    )

    if ([string]::IsNullOrWhiteSpace($ConfigPath) -or -not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        return $null
    }
    $previousErrorAction = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        [void](& $ManagerPath 'validate-config' -Config $ConfigPath -Confirm:$false -ThrowOnFailure -Json 2>&1)
        return $null
    }
    catch {
        $code = if ($_.Exception.Data.Contains('ManagerErrorCode')) {
            [string]$_.Exception.Data['ManagerErrorCode']
        }
        else {
            'CONFIG_INVALID'
        }
        return [ordered]@{
            code = $code
            message = [string]$_.Exception.Message
        }
    }
    finally {
        $ErrorActionPreference = $previousErrorAction
    }
}

function Test-ManagerApiOrigin {
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Origin,
        [int]$BoundPort
    )

    if ([string]::IsNullOrWhiteSpace($Origin)) {
        return $true
    }
    $originUri = $null
    if (-not [Uri]::TryCreate($Origin, [UriKind]::Absolute, [ref]$originUri)) {
        return $false
    }
    return $originUri.Scheme -eq 'http' -and
        $originUri.Host -eq '127.0.0.1' -and
        $originUri.Port -eq $BoundPort -and
        [string]::IsNullOrEmpty($originUri.UserInfo) -and
        [string]::IsNullOrEmpty($originUri.Query) -and
        [string]::IsNullOrEmpty($originUri.Fragment) -and
        $originUri.AbsolutePath -eq '/'
}

function Assert-ManagerRequestLength {
    param(
        [long]$ContentLength,
        [ValidateRange(1024, 1048576)]
        [int]$MaximumBytes = 65536
    )

    if ($ContentLength -gt $MaximumBytes) {
        throw [IO.InvalidDataException]::new("Request body exceeds the $MaximumBytes-byte limit.")
    }
}

function Invoke-ManagerHttpSmokeRequest {
    param(
        [ValidateSet('GET', 'POST')]
        [string]$Method,
        [string]$Path,
        [string]$ContentType = 'application/json; charset=utf-8',
        [hashtable]$Headers = @{},
        [AllowNull()]
        [string]$Body
    )

    if (-not ('System.Net.Http.HttpClient' -as [type])) {
        Add-Type -AssemblyName System.Net.Http -ErrorAction Stop
    }
    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.UseProxy = $false
    $handler.AllowAutoRedirect = $false
    $client = New-Object System.Net.Http.HttpClient($handler)
    $client.Timeout = [TimeSpan]::FromSeconds(5)
    $requestMessage = $null
    $response = $null
    try {
        $httpMethod = if ($Method -eq 'POST') { [System.Net.Http.HttpMethod]::Post } else { [System.Net.Http.HttpMethod]::Get }
        $requestMessage = New-Object System.Net.Http.HttpRequestMessage($httpMethod, "http://127.0.0.1:$($script:BoundPort)$Path")
        foreach ($header in $Headers.GetEnumerator()) {
            [void]$requestMessage.Headers.TryAddWithoutValidation([string]$header.Key, [string]$header.Value)
        }
        if ($PSBoundParameters.ContainsKey('Body') -and $null -ne $Body) {
            $bodyBytes = [Text.Encoding]::UTF8.GetBytes($Body)
            $content = New-Object System.Net.Http.ByteArrayContent(,$bodyBytes)
            $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse($ContentType)
            $requestMessage.Content = $content
        }
        elseif ($Method -eq 'POST') {
            $requestMessage.Content = New-Object System.Net.Http.ByteArrayContent(,[byte[]]@())
        }

        $contextTask = $script:Listener.GetContextAsync()
        $sendTask = $client.SendAsync($requestMessage)
        if (-not $contextTask.Wait(5000)) {
            throw "Smoke request was not received: $Method $Path"
        }
        Handle-Request -Context $contextTask.Result -Synchronous
        if (-not $sendTask.Wait(5000)) {
            throw "Smoke response timed out: $Method $Path"
        }
        $response = $sendTask.GetAwaiter().GetResult()
        $responseBytes = $response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
        $responseBody = [Text.Encoding]::UTF8.GetString($responseBytes)
        $cspValues = $null
        $csp = if ($response.Headers.TryGetValues('Content-Security-Policy', [ref]$cspValues)) {
            ($cspValues -join ', ')
        }
        else { '' }
        return [pscustomobject]@{
            StatusCode = [int]$response.StatusCode
            Body = $responseBody
            ContentSecurityPolicy = $csp
        }
    }
    finally {
        if ($null -ne $response) { $response.Dispose() }
        if ($null -ne $requestMessage) { $requestMessage.Dispose() }
        $client.Dispose()
        $handler.Dispose()
    }
}

function Invoke-ManagerHttpSmokeTest {
    $page = Invoke-ManagerHttpSmokeRequest -Method GET -Path '/'
    if ($page.StatusCode -ne 200 -or
        $page.Body -notmatch '<div id="root"></div>' -or
        [string]::IsNullOrWhiteSpace($page.ContentSecurityPolicy)) {
        throw 'React static-file or security-header smoke test failed'
    }

    $missingAsset = Invoke-ManagerHttpSmokeRequest -Method GET -Path '/assets/nonexistent.js'
    if ($missingAsset.StatusCode -ne 404) {
        throw 'Missing static asset unexpectedly returned SPA fallback'
    }

    $unauthorized = Invoke-ManagerHttpSmokeRequest -Method GET -Path '/api/state'
    if ($unauthorized.StatusCode -ne 401 -or $unauthorized.Body -notmatch 'INVALID_SESSION') {
        throw 'React API authentication smoke test failed'
    }

    $authorizedHeaders = @{
        'X-Proxy-Manager-Token' = $script:SessionToken
        'Origin' = "http://127.0.0.1:$($script:BoundPort)"
    }
    $heartbeat = Invoke-ManagerHttpSmokeRequest `
        -Method POST `
        -Path '/api/heartbeat' `
        -Headers $authorizedHeaders
    if ($heartbeat.StatusCode -ne 200 -or $heartbeat.Body -notmatch '"ok":true') {
        throw 'React API authorized-request smoke test failed'
    }

    # Verify UTF-8 body decoding even when Content-Type omits charset (browser fetch default).
    $unicodeTask = (-join ([char[]]@(0x4ee3, 0x7406, 0x6d4b, 0x8bd5)))
    $utf8Action = Invoke-ManagerHttpSmokeRequest `
        -Method POST `
        -Path '/api/action' `
        -ContentType 'application/json' `
        -Headers $authorizedHeaders `
        -Body "{`"command`":`"status`",`"note`":`"$unicodeTask`"}"
    if ($utf8Action.StatusCode -ne 200 -or $utf8Action.Body -notmatch '"ok":true') {
        throw 'React API UTF-8 body decoding smoke test failed'
    }

    $updateCheck = Invoke-ManagerHttpSmokeRequest `
        -Method GET `
        -Path '/api/update' `
        -Headers $authorizedHeaders
    if ($updateCheck.StatusCode -ne 200 -or $updateCheck.Body -notmatch '"currentVersion"') {
        throw 'React API update-status smoke test failed'
    }

    $invalidAutoStart = Invoke-ManagerHttpSmokeRequest `
        -Method POST `
        -Path '/api/action' `
        -Headers $authorizedHeaders `
        -Body '{"command":"set-autostart","autoStart":"yes"}'
    if ($invalidAutoStart.StatusCode -ne 400 -or $invalidAutoStart.Body -notmatch 'INVALID_REQUEST') {
        throw 'React API set-autostart validation smoke test failed'
    }

    $crossOriginHeaders = @{
        'X-Proxy-Manager-Token' = $script:SessionToken
        'Origin' = 'https://untrusted.example'
    }
    $crossOrigin = Invoke-ManagerHttpSmokeRequest `
        -Method POST `
        -Path '/api/heartbeat' `
        -Headers $crossOriginHeaders
    if ($crossOrigin.StatusCode -ne 403 -or $crossOrigin.Body -notmatch 'ORIGIN_REJECTED') {
        throw 'React API cross-origin smoke test failed'
    }
}
