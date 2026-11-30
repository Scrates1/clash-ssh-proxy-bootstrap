# Periodic GitHub Release update checker with 12-hour positive caching, 30-minute failure backoff, and local Clash proxy support.

$script:CanonicalReleasesUrl = 'https://github.com/Scrates1/clash-ssh-proxy-bootstrap/releases/latest'
$script:DefaultReleasesApiUrl = 'https://api.github.com/repos/Scrates1/clash-ssh-proxy-bootstrap/releases/latest'

function ConvertTo-NormalizedReleaseVersion {
    param([AllowNull()][string]$Tag)

    if ([string]::IsNullOrWhiteSpace($Tag)) {
        return $null
    }
    $trimmed = $Tag.Trim()
    if ($trimmed.StartsWith('v', [StringComparison]::OrdinalIgnoreCase)) {
        $trimmed = $trimmed.Substring(1)
    }
    if ($trimmed -notmatch '^\d+\.\d+\.\d+$') {
        return $null
    }
    $parsed = $null
    if (-not [version]::TryParse($trimmed, [ref]$parsed)) {
        return $null
    }
    return $trimmed
}

function Read-ValidDiskManagerVersion {
    param([string]$RepositoryRoot = $script:RepositoryRoot)

    if ([string]::IsNullOrWhiteSpace($RepositoryRoot)) {
        return $null
    }
    try {
        $versionPath = Join-Path $RepositoryRoot 'VERSION'
        if (-not (Test-Path -LiteralPath $versionPath -PathType Leaf)) {
            return $null
        }
        $item = Get-Item -LiteralPath $versionPath -Force -ErrorAction Stop
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            return $null
        }
        $raw = (Read-Utf8TextFile $versionPath).Trim()
        return ConvertTo-NormalizedReleaseVersion $raw
    }
    catch {
        return $null
    }
}

function Get-LocalManagerVersion {
    param([string]$RepositoryRoot = $script:RepositoryRoot)

    $valid = Read-ValidDiskManagerVersion -RepositoryRoot $RepositoryRoot
    if (-not [string]::IsNullOrWhiteSpace($valid)) {
        return $valid
    }
    return '0.0.0'
}

function Test-NewerManagerVersion {
    param(
        [AllowNull()][string]$CandidateVersion,
        [AllowNull()][string]$CurrentVersion
    )

    $candidate = ConvertTo-NormalizedReleaseVersion $CandidateVersion
    $current = ConvertTo-NormalizedReleaseVersion $CurrentVersion
    if ([string]::IsNullOrWhiteSpace($candidate) -or [string]::IsNullOrWhiteSpace($current)) {
        return $false
    }
    return ([version]$candidate) -gt ([version]$current)
}

function Resolve-SafeReleaseUrl {
    param([AllowNull()][string]$CandidateUrl)

    if ([string]::IsNullOrWhiteSpace($CandidateUrl)) {
        return $script:CanonicalReleasesUrl
    }
    $uri = $null
    if (-not [Uri]::TryCreate($CandidateUrl.Trim(), [UriKind]::Absolute, [ref]$uri)) {
        return $script:CanonicalReleasesUrl
    }
    if ($uri.Scheme -eq 'https' -and
        $uri.Port -eq 443 -and
        $uri.Host.Equals('github.com', [StringComparison]::OrdinalIgnoreCase) -and
        $uri.AbsolutePath.StartsWith('/Scrates1/clash-ssh-proxy-bootstrap/releases', [StringComparison]::OrdinalIgnoreCase) -and
        [string]::IsNullOrEmpty($uri.UserInfo)) {
        return $uri.AbsoluteUri
    }
    return $script:CanonicalReleasesUrl
}

function Test-AllowedGitHubDownloadUri {
    param(
        [AllowNull()][Uri]$Uri,
        [ValidateSet('api-initial', 'api-redirect', 'asset-initial', 'asset-redirect')]
        [string]$Kind,
        [switch]$AllowLoopbackHttpForTests
    )

    if ($null -eq $Uri -or -not $Uri.IsAbsoluteUri -or -not [string]::IsNullOrEmpty($Uri.UserInfo)) {
        return $false
    }
    if ($AllowLoopbackHttpForTests -and $Uri.Scheme -eq 'http' -and $Uri.Host -eq '127.0.0.1') {
        return $true
    }
    if ($Uri.Scheme -ne 'https' -or $Uri.Port -ne 443) {
        return $false
    }
    $hostLower = $Uri.Host.ToLowerInvariant()
    switch ($Kind) {
        'api-initial' {
            return ($hostLower -eq 'api.github.com' -and
                $Uri.AbsolutePath.Equals('/repos/Scrates1/clash-ssh-proxy-bootstrap/releases/latest', [StringComparison]::OrdinalIgnoreCase))
        }
        'api-redirect' {
            return ($hostLower -in @('api.github.com', 'github.com'))
        }
        'asset-initial' {
            return ($hostLower -eq 'github.com' -and
                $Uri.AbsolutePath.StartsWith('/Scrates1/clash-ssh-proxy-bootstrap/releases/download/v', [StringComparison]::OrdinalIgnoreCase))
        }
        'asset-redirect' {
            return ($hostLower -in @(
                'github.com',
                'objects.githubusercontent.com',
                'release-assets.githubusercontent.com',
                'github-releases.githubusercontent.com'
            ))
        }
    }
    return $false
}

function Test-PathAndAncestorsReparseFree {
    param([string]$TargetPath)

    if ([string]::IsNullOrWhiteSpace($TargetPath)) {
        return $false
    }
    try {
        $cursor = [IO.Path]::GetFullPath($TargetPath)
        while (-not [string]::IsNullOrWhiteSpace($cursor)) {
            if (Test-Path -LiteralPath $cursor) {
                $item = Get-Item -LiteralPath $cursor -Force -ErrorAction Stop
                if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                    return $false
                }
            }
            $parent = Split-Path -Parent $cursor
            if ([string]::IsNullOrWhiteSpace($parent) -or [string]::Equals($parent, $cursor, [StringComparison]::OrdinalIgnoreCase)) {
                break
            }
            $cursor = $parent
        }
        return $true
    }
    catch {
        return $false
    }
}

function Resolve-TrustedGitExecutable {
    $candidates = New-Object 'System.Collections.Generic.List[string]'
    foreach ($root in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if ([string]::IsNullOrWhiteSpace($root)) { continue }
        [void]$candidates.Add((Join-Path $root 'Git\cmd\git.exe'))
        [void]$candidates.Add((Join-Path $root 'Git\bin\git.exe'))
    }
    $gitCmd = Get-Command git.exe -ErrorAction SilentlyContinue
    if ($null -ne $gitCmd -and -not [string]::IsNullOrWhiteSpace($gitCmd.Source)) {
        [void]$candidates.Add($gitCmd.Source)
    }
    foreach ($candidate in ($candidates.ToArray() | Select-Object -Unique)) {
        if (Test-TrustedWindowsExecutablePath $candidate) {
            return [IO.Path]::GetFullPath($candidate)
        }
    }
    return $null
}

function Get-RepositoryUpdateCapabilities {
    param([string]$RepositoryRoot = $script:RepositoryRoot)

    if ([string]::IsNullOrWhiteSpace($RepositoryRoot) -or -not (Test-Path -LiteralPath $RepositoryRoot -PathType Container)) {
        return [pscustomobject]@{
            InstallKind = 'archive'
            CanSelfUpdate = $false
            DisabledReason = 'INSTALL_ROOT_MISSING'
        }
    }
    if (-not (Test-PathAndAncestorsReparseFree $RepositoryRoot)) {
        return [pscustomobject]@{
            InstallKind = 'archive'
            CanSelfUpdate = $false
            DisabledReason = 'UNSAFE_REPARSE_PATH'
        }
    }
    $gitMarker = Join-Path $RepositoryRoot '.git'
    if (Test-Path -LiteralPath $gitMarker) {
        $trustedGit = Resolve-TrustedGitExecutable
        if ($null -ne $trustedGit) {
            return [pscustomobject]@{
                InstallKind = 'git'
                CanSelfUpdate = $true
                DisabledReason = ''
            }
        }
        return [pscustomobject]@{
            InstallKind = 'git'
            CanSelfUpdate = $false
            DisabledReason = 'GIT_UNTRUSTED_OR_MISSING'
        }
    }
    return [pscustomobject]@{
        InstallKind = 'archive'
        CanSelfUpdate = $true
        DisabledReason = ''
    }
}

function Get-ManagerUpdateCachePath {
    param([string]$ConfigPath)

    $resolved = Resolve-ManagerPath -Path $ConfigPath
    $parent = Split-Path -Parent $resolved
    return Join-Path $parent 'update-check.json'
}

function Read-ManagerUpdateCache {
    param([string]$CachePath)

    if (-not (Test-Path -LiteralPath $CachePath -PathType Leaf)) {
        return $null
    }
    try {
        return (Read-Utf8TextFile $CachePath | ConvertFrom-Json)
    }
    catch {
        return $null
    }
}

function Write-ManagerUpdateCache {
    param(
        [string]$CachePath,
        [hashtable]$Entry
    )

    try {
        $json = ConvertTo-Json -InputObject ([pscustomobject]$Entry) -Depth 5 -Compress
        Write-AtomicUtf8File -Path $CachePath -Content $json -LineEnding "`n"
    }
    catch {
        # Update cache persistence is best-effort and must never break the UI.
    }
}

function Get-ConfiguredUpdateProxy {
    param([string]$ConfigPath)

    $localHost = '127.0.0.1'
    $localPort = 7897
    try {
        if (-not [string]::IsNullOrWhiteSpace($ConfigPath) -and (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
            $parsed = Read-Utf8TextFile $ConfigPath | ConvertFrom-Json
            if ($null -ne $parsed -and $null -ne $parsed.PSObject.Properties['proxy'] -and $null -ne $parsed.proxy) {
                if ($null -ne $parsed.proxy.PSObject.Properties['localHost'] -and -not [string]::IsNullOrWhiteSpace([string]$parsed.proxy.localHost)) {
                    $localHost = [string]$parsed.proxy.localHost
                }
                if ($null -ne $parsed.proxy.PSObject.Properties['localPort'] -and [int]$parsed.proxy.localPort -ge 1 -and [int]$parsed.proxy.localPort -le 65535) {
                    $localPort = [int]$parsed.proxy.localPort
                }
            }
        }
    }
    catch {}
    return [pscustomobject]@{ Host = $localHost; Port = $localPort }
}

function Get-UpdateProxyCandidateList {
    param([string]$ConfigPath)

    $proxyInfo = Get-ConfiguredUpdateProxy $ConfigPath
    $candidates = New-Object 'System.Collections.Generic.List[string]'
    if (Test-LocalTcpEndpoint -HostName $proxyInfo.Host -Port $proxyInfo.Port -TimeoutMilliseconds 400) {
        $proxyEndpoint = Format-HostPort -HostName $proxyInfo.Host -Port $proxyInfo.Port
        [void]$candidates.Add("http://$proxyEndpoint")
    }
    [void]$candidates.Add('')
    return ,$candidates.ToArray()
}

function Invoke-GitHubReleaseRequest {
    param(
        [string]$ApiUrl,
        [string]$CurrentVersion,
        [AllowNull()][string]$ProxyUri,
        [int]$TimeoutMilliseconds = 5000,
        [int]$MaximumBytes = 1048576,
        [switch]$AllowLoopbackHttpForTests
    )

    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    }
    catch {}

    $currentUri = $null
    if (-not [Uri]::TryCreate($ApiUrl, [UriKind]::Absolute, [ref]$currentUri)) {
        throw 'Invalid GitHub Releases API URL.'
    }
    if (-not (Test-AllowedGitHubDownloadUri -Uri $currentUri -Kind 'api-initial' -AllowLoopbackHttpForTests:$AllowLoopbackHttpForTests)) {
        throw "Disallowed GitHub Releases API URL: $ApiUrl"
    }

    $deadline = [Diagnostics.Stopwatch]::StartNew()
    for ($hop = 0; $hop -le 5; $hop++) {
        $remainingMs = [Math]::Max(500, $TimeoutMilliseconds - [int]$deadline.ElapsedMilliseconds)
        if ($deadline.ElapsedMilliseconds -ge $TimeoutMilliseconds) {
            throw 'Timed out querying GitHub Releases API.'
        }

        $request = [Net.HttpWebRequest]::Create($currentUri)
        $request.Method = 'GET'
        $request.UserAgent = "ClashSshProxyManager/$CurrentVersion"
        $request.Accept = 'application/vnd.github+json'
        if ($currentUri.Host.Equals('api.github.com', [StringComparison]::OrdinalIgnoreCase)) {
            $request.Headers['X-GitHub-Api-Version'] = '2022-11-28'
        }
        $request.Timeout = $remainingMs
        $request.ReadWriteTimeout = $remainingMs
        $request.AllowAutoRedirect = $false
        $request.Proxy = if (-not [string]::IsNullOrWhiteSpace($ProxyUri)) {
            New-Object System.Net.WebProxy($ProxyUri)
        }
        else {
            [System.Net.GlobalProxySelection]::GetEmptyWebProxy()
        }

        $response = $null
        try {
            try {
                $response = [Net.HttpWebResponse]$request.GetResponse()
            }
            catch [Net.WebException] {
                if ($null -ne $_.Exception.Response) {
                    $response = [Net.HttpWebResponse]$_.Exception.Response
                }
                else {
                    throw
                }
            }

            $statusCode = [int]$response.StatusCode
            if ($statusCode -in @(301, 302, 303, 307, 308)) {
                if ($hop -ge 5) {
                    throw 'Exceeded maximum redirects for GitHub Releases API.'
                }
                $location = [string]$response.Headers['Location']
                if ([string]::IsNullOrWhiteSpace($location)) {
                    throw 'Redirect response from GitHub Releases API did not contain a Location header.'
                }
                $nextUri = $null
                if (-not [Uri]::TryCreate($currentUri, $location, [ref]$nextUri)) {
                    throw 'Invalid redirect URI from GitHub Releases API.'
                }
                if (-not (Test-AllowedGitHubDownloadUri -Uri $nextUri -Kind 'api-redirect' -AllowLoopbackHttpForTests:$AllowLoopbackHttpForTests)) {
                    throw "Disallowed redirect host for GitHub Releases API: $($nextUri.Host)"
                }
                $currentUri = $nextUri
                continue
            }
            if ($statusCode -lt 200 -or $statusCode -ge 300) {
                throw "GitHub Releases API returned HTTP $statusCode."
            }

            $stream = $response.GetResponseStream()
            $memory = New-Object System.IO.MemoryStream
            $buffer = New-Object byte[] 8192
            try {
                while ($true) {
                    if ($deadline.ElapsedMilliseconds -ge $TimeoutMilliseconds) {
                        throw 'Timed out reading GitHub Releases API body.'
                    }
                    $read = $stream.Read($buffer, 0, $buffer.Length)
                    if ($read -le 0) { break }
                    if (($memory.Length + $read) -gt $MaximumBytes) {
                        throw 'GitHub Releases API response exceeded size limit.'
                    }
                    $memory.Write($buffer, 0, $read)
                }
                $utf8 = New-Object System.Text.UTF8Encoding($false, $true)
                $jsonText = $utf8.GetString($memory.ToArray())
                return ($jsonText | ConvertFrom-Json)
            }
            finally {
                $memory.Dispose()
                if ($null -ne $stream) { $stream.Dispose() }
            }
        }
        finally {
            if ($null -ne $response) {
                $response.Dispose()
            }
        }
    }
    throw 'Exceeded redirect limit.'
}

function Get-LatestGitHubReleaseInfo {
    param(
        [string]$ConfigPath,
        [string]$CurrentVersion,
        [string]$ApiUrl = $script:DefaultReleasesApiUrl,
        [switch]$AllowLoopbackHttpForTests
    )

    $proxyCandidates = if ($AllowLoopbackHttpForTests) { @('') } else { @(Get-UpdateProxyCandidateList $ConfigPath) }
    $payload = $null
    foreach ($proxyUri in $proxyCandidates) {
        try {
            $payload = Invoke-GitHubReleaseRequest -ApiUrl $ApiUrl -CurrentVersion $CurrentVersion `
                -ProxyUri $proxyUri -AllowLoopbackHttpForTests:$AllowLoopbackHttpForTests
            if ($null -ne $payload) { break }
        }
        catch {
            continue
        }
    }
    if ($null -eq $payload) {
        return $null
    }

    $isDraft = $null -ne $payload.PSObject.Properties['draft'] -and [bool]$payload.draft
    $isPrerelease = $null -ne $payload.PSObject.Properties['prerelease'] -and [bool]$payload.prerelease
    if ($isDraft -or $isPrerelease) {
        return [pscustomobject]@{
            LatestVersion = $CurrentVersion
            ReleaseUrl = $script:CanonicalReleasesUrl
            PublishedAt = ''
            ZipAssetUrl = ''
            ShaAssetUrl = ''
            ZipAssetDigest = ''
        }
    }

    $tagName = if ($null -ne $payload.PSObject.Properties['tag_name']) { [string]$payload.tag_name } else { '' }
    $latestVersion = ConvertTo-NormalizedReleaseVersion $tagName
    if ([string]::IsNullOrWhiteSpace($latestVersion)) {
        return $null
    }
    $rawUrl = if ($null -ne $payload.PSObject.Properties['html_url']) { [string]$payload.html_url } else { '' }
    $publishedAt = if ($null -ne $payload.PSObject.Properties['published_at'] -and $null -ne $payload.published_at) { ConvertTo-IsoUtcString $payload.published_at } else { '' }

    $expectedZipName = "clash-ssh-proxy-bootstrap-$latestVersion.zip"
    $expectedShaName = "$expectedZipName.sha256"
    $zipAssetUrl = ''
    $shaAssetUrl = ''
    $zipAssetDigest = ''
    if ($null -ne $payload.PSObject.Properties['assets'] -and $null -ne $payload.assets) {
        foreach ($asset in @($payload.assets)) {
            if ($null -eq $asset) { continue }
            $assetName = if ($null -ne $asset.PSObject.Properties['name']) { [string]$asset.name } else { '' }
            $downloadUrl = if ($null -ne $asset.PSObject.Properties['browser_download_url']) { [string]$asset.browser_download_url } else { '' }
            $candidateUri = $null
            if ([Uri]::TryCreate($downloadUrl, [UriKind]::Absolute, [ref]$candidateUri) -and
                (Test-AllowedGitHubDownloadUri -Uri $candidateUri -Kind 'asset-initial' -AllowLoopbackHttpForTests:$AllowLoopbackHttpForTests)) {
                if ($assetName.Equals($expectedZipName, [StringComparison]::OrdinalIgnoreCase)) {
                    $zipAssetUrl = $candidateUri.AbsoluteUri
                    if ($null -ne $asset.PSObject.Properties['digest'] -and -not [string]::IsNullOrWhiteSpace([string]$asset.digest)) {
                        $rawDigest = ([string]$asset.digest).Trim()
                        if ($rawDigest -match '^sha256:(?<hex>[0-9a-fA-F]{64})$') {
                            $zipAssetDigest = $Matches['hex'].ToLowerInvariant()
                        }
                    }
                }
                elseif ($assetName.Equals($expectedShaName, [StringComparison]::OrdinalIgnoreCase)) {
                    $shaAssetUrl = $candidateUri.AbsoluteUri
                }
            }
        }
    }

    return [pscustomobject]@{
        LatestVersion = $latestVersion
        ReleaseUrl = Resolve-SafeReleaseUrl $rawUrl
        PublishedAt = $publishedAt
        ZipAssetUrl = $zipAssetUrl
        ShaAssetUrl = $shaAssetUrl
        ZipAssetDigest = $zipAssetDigest
    }
}

function ConvertTo-IsoUtcString {
    param([AllowNull()]$Value)

    if ($null -eq $Value) { return '' }
    if ($Value -is [DateTime]) {
        $utc = if ($Value.Kind -eq [DateTimeKind]::Unspecified) {
            [DateTime]::SpecifyKind($Value, [DateTimeKind]::Utc)
        }
        else {
            $Value.ToUniversalTime()
        }
        return $utc.ToString('o')
    }
    if ($Value -is [DateTimeOffset]) {
        return $Value.ToUniversalTime().ToString('o')
    }
    return ([string]$Value).Trim()
}

function Test-ManagerUpdateCacheFresh {
    param(
        [string]$ConfigPath,
        [int]$CacheTtlSeconds = 43200,
        [int]$FailureBackoffSeconds = 1800
    )

    $cachePath = Get-ManagerUpdateCachePath $ConfigPath
    $cached = Read-ManagerUpdateCache $cachePath
    if ($null -eq $cached) { return $false }

    $cachedVersion = if ($null -ne $cached.PSObject.Properties['latestVersion']) { ConvertTo-NormalizedReleaseVersion ([string]$cached.latestVersion) } else { $null }
    $checkedAt = if ($null -ne $cached.PSObject.Properties['checkedAt']) { ConvertTo-IsoUtcString $cached.checkedAt } else { '' }
    if (-not [string]::IsNullOrWhiteSpace($cachedVersion) -and -not [string]::IsNullOrWhiteSpace($checkedAt)) {
        $parsedTime = [DateTimeOffset]::MinValue
        if ([DateTimeOffset]::TryParse($checkedAt, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsedTime)) {
            $age = ([DateTimeOffset]::UtcNow - $parsedTime).TotalSeconds
            if ($age -ge 0 -and $age -lt $CacheTtlSeconds) { return $true }
        }
    }

    $failedAt = if ($null -ne $cached.PSObject.Properties['failedAt']) { ConvertTo-IsoUtcString $cached.failedAt } else { '' }
    if (-not [string]::IsNullOrWhiteSpace($failedAt)) {
        $parsedFail = [DateTimeOffset]::MinValue
        if ([DateTimeOffset]::TryParse($failedAt, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsedFail)) {
            $failAge = ([DateTimeOffset]::UtcNow - $parsedFail).TotalSeconds
            if ($failAge -ge 0 -and $failAge -lt $FailureBackoffSeconds) { return $true }
        }
    }
    return $false
}

function Resolve-EffectiveRunningVersion {
    param(
        [string]$RunningVersion = '',
        [string]$RepositoryRoot = $script:RepositoryRoot
    )

    $explicit = ConvertTo-NormalizedReleaseVersion $RunningVersion
    if (-not [string]::IsNullOrWhiteSpace($explicit)) {
        return $explicit
    }
    $hostPinnedVar = Get-Variable -Name RunningHostVersion -Scope Script -ErrorAction SilentlyContinue
    if ($null -ne $hostPinnedVar -and -not [string]::IsNullOrWhiteSpace([string]$hostPinnedVar.Value)) {
        $pinned = ConvertTo-NormalizedReleaseVersion ([string]$hostPinnedVar.Value)
        if (-not [string]::IsNullOrWhiteSpace($pinned)) {
            return $pinned
        }
    }
    return Get-LocalManagerVersion -RepositoryRoot $RepositoryRoot
}

function Add-HostRuntimeVersionMetadata {
    param(
        $BaseStatus,
        [string]$RunningVersion = '',
        [string]$RepositoryRoot = $script:RepositoryRoot,
        [AllowNull()]$SelfUpdateState = $null
    )

    $currentVersion = Resolve-EffectiveRunningVersion -RunningVersion $RunningVersion -RepositoryRoot $RepositoryRoot
    $diskVersion = Read-ValidDiskManagerVersion -RepositoryRoot $RepositoryRoot
    $restartRequired = (-not [string]::IsNullOrWhiteSpace($diskVersion)) -and ($diskVersion -ne $currentVersion)
    $diskIsDowngrade = $restartRequired -and (Test-NewerManagerVersion $currentVersion $diskVersion)
    $highestLocal = if (-not [string]::IsNullOrWhiteSpace($diskVersion) -and (Test-NewerManagerVersion $diskVersion $currentVersion)) {
        $diskVersion
    }
    else {
        $currentVersion
    }

    $getBaseField = {
        param($Obj, [string]$Key, $DefaultVal)
        if ($null -eq $Obj) { return $DefaultVal }
        if ($Obj -is [System.Collections.IDictionary]) {
            if ($Obj.Contains($Key) -and $null -ne $Obj[$Key]) { return $Obj[$Key] }
            return $DefaultVal
        }
        if ($null -ne $Obj.PSObject.Properties[$Key] -and $null -ne $Obj.$Key) {
            return $Obj.$Key
        }
        return $DefaultVal
    }

    $rawLatest = ConvertTo-NormalizedReleaseVersion ([string](& $getBaseField $BaseStatus 'latestVersion' ''))
    $latestVersion = if (-not [string]::IsNullOrWhiteSpace($rawLatest)) { $rawLatest } else { $highestLocal }
    $releaseUrl = Resolve-SafeReleaseUrl ([string](& $getBaseField $BaseStatus 'releaseUrl' $script:CanonicalReleasesUrl))
    $publishedAt = ConvertTo-IsoUtcString (& $getBaseField $BaseStatus 'publishedAt' '')
    $checkedAt = ConvertTo-IsoUtcString (& $getBaseField $BaseStatus 'checkedAt' '')
    $checkFailed = [bool](& $getBaseField $BaseStatus 'checkFailed' $false)

    $capabilities = Get-RepositoryUpdateCapabilities -RepositoryRoot $RepositoryRoot
    $result = [ordered]@{
        currentVersion = $currentVersion
        diskVersion = if (-not [string]::IsNullOrWhiteSpace($diskVersion)) { $diskVersion } else { '' }
        restartRequired = $restartRequired
        diskIsDowngrade = $diskIsDowngrade
        latestVersion = $latestVersion
        updateAvailable = Test-NewerManagerVersion $latestVersion $highestLocal
        releaseUrl = $releaseUrl
        publishedAt = $publishedAt
        checkedAt = $checkedAt
        checkFailed = $checkFailed
        installKind = [string]$capabilities.InstallKind
        canSelfUpdate = [bool]$capabilities.CanSelfUpdate
        selfUpdateDisabledReason = [string]$capabilities.DisabledReason
    }
    if ($null -ne $SelfUpdateState) {
        $result.selfUpdate = $SelfUpdateState
    }
    return $result
}

function Get-ManagerUpdateStatus {
    param(
        [string]$ConfigPath,
        [switch]$Force,
        [switch]$SkipNetwork,
        [switch]$CachedOnly,
        [int]$CacheTtlSeconds = 43200,
        [int]$FailureBackoffSeconds = 1800,
        [string]$ApiUrl = $script:DefaultReleasesApiUrl,
        [string]$RepositoryRoot = $script:RepositoryRoot,
        [string]$RunningVersion = '',
        [AllowNull()]$SelfUpdateState = $null,
        [switch]$AllowLoopbackHttpForTests
    )

    $currentVersion = Resolve-EffectiveRunningVersion -RunningVersion $RunningVersion -RepositoryRoot $RepositoryRoot
    if ($SkipNetwork -and -not $CachedOnly) {
        return Add-HostRuntimeVersionMetadata -BaseStatus @{
            latestVersion = $currentVersion
            releaseUrl = $script:CanonicalReleasesUrl
            publishedAt = ''
            checkedAt = ''
            checkFailed = $false
        } -RunningVersion $currentVersion -RepositoryRoot $RepositoryRoot -SelfUpdateState $SelfUpdateState
    }

    $cachePath = Get-ManagerUpdateCachePath $ConfigPath
    $cached = Read-ManagerUpdateCache $cachePath
    $cachedVersion = if ($null -ne $cached -and $null -ne $cached.PSObject.Properties['latestVersion']) {
        ConvertTo-NormalizedReleaseVersion ([string]$cached.latestVersion)
    } else { $null }
    $cachedCheckedAt = if ($null -ne $cached -and $null -ne $cached.PSObject.Properties['checkedAt']) {
        ConvertTo-IsoUtcString $cached.checkedAt
    } else { '' }
    $cachedFailedAt = if ($null -ne $cached -and $null -ne $cached.PSObject.Properties['failedAt']) {
        ConvertTo-IsoUtcString $cached.failedAt
    } else { '' }
    $cachedUrl = if ($null -ne $cached -and $null -ne $cached.PSObject.Properties['releaseUrl']) {
        Resolve-SafeReleaseUrl ([string]$cached.releaseUrl)
    } else { $script:CanonicalReleasesUrl }
    $cachedPublishedAt = if ($null -ne $cached -and $null -ne $cached.PSObject.Properties['publishedAt']) {
        ConvertTo-IsoUtcString $cached.publishedAt
    } else { '' }

    if ($CachedOnly) {
        $ver = if (-not [string]::IsNullOrWhiteSpace($cachedVersion)) { $cachedVersion } else { $currentVersion }
        return Add-HostRuntimeVersionMetadata -BaseStatus @{
            latestVersion = $ver
            releaseUrl = $cachedUrl
            publishedAt = $cachedPublishedAt
            checkedAt = $cachedCheckedAt
            checkFailed = $false
        } -RunningVersion $currentVersion -RepositoryRoot $RepositoryRoot -SelfUpdateState $SelfUpdateState
    }

    if (-not $Force) {
        if (-not [string]::IsNullOrWhiteSpace($cachedVersion) -and -not [string]::IsNullOrWhiteSpace($cachedCheckedAt)) {
            $parsedTime = [DateTimeOffset]::MinValue
            if ([DateTimeOffset]::TryParse($cachedCheckedAt, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsedTime)) {
                $ageSeconds = ([DateTimeOffset]::UtcNow - $parsedTime).TotalSeconds
                if ($ageSeconds -ge 0 -and $ageSeconds -lt $CacheTtlSeconds) {
                    return Add-HostRuntimeVersionMetadata -BaseStatus @{
                        latestVersion = $cachedVersion
                        releaseUrl = $cachedUrl
                        publishedAt = $cachedPublishedAt
                        checkedAt = $cachedCheckedAt
                        checkFailed = $false
                    } -RunningVersion $currentVersion -RepositoryRoot $RepositoryRoot -SelfUpdateState $SelfUpdateState
                }
            }
        }
        if (-not [string]::IsNullOrWhiteSpace($cachedFailedAt)) {
            $parsedFailed = [DateTimeOffset]::MinValue
            if ([DateTimeOffset]::TryParse($cachedFailedAt, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsedFailed)) {
                $failAge = ([DateTimeOffset]::UtcNow - $parsedFailed).TotalSeconds
                if ($failAge -ge 0 -and $failAge -lt $FailureBackoffSeconds) {
                    $fallbackVer = if (-not [string]::IsNullOrWhiteSpace($cachedVersion)) { $cachedVersion } else { $currentVersion }
                    return Add-HostRuntimeVersionMetadata -BaseStatus @{
                        latestVersion = $fallbackVer
                        releaseUrl = $cachedUrl
                        publishedAt = $cachedPublishedAt
                        checkedAt = $cachedCheckedAt
                        checkFailed = $false
                    } -RunningVersion $currentVersion -RepositoryRoot $RepositoryRoot -SelfUpdateState $SelfUpdateState
                }
            }
        }
    }

    $live = Get-LatestGitHubReleaseInfo -ConfigPath $ConfigPath -CurrentVersion $currentVersion -ApiUrl $ApiUrl -AllowLoopbackHttpForTests:$AllowLoopbackHttpForTests
    $nowIso = (Get-Date).ToUniversalTime().ToString('o')
    if ($null -ne $live) {
        Write-ManagerUpdateCache -CachePath $cachePath -Entry @{
            checkedAt = $nowIso
            failedAt = ''
            latestVersion = $live.LatestVersion
            releaseUrl = $live.ReleaseUrl
            publishedAt = $live.PublishedAt
            zipAssetUrl = $live.ZipAssetUrl
            shaAssetUrl = $live.ShaAssetUrl
            zipAssetDigest = $live.ZipAssetDigest
        }
        return Add-HostRuntimeVersionMetadata -BaseStatus @{
            latestVersion = $live.LatestVersion
            releaseUrl = $live.ReleaseUrl
            publishedAt = $live.PublishedAt
            checkedAt = $nowIso
            checkFailed = $false
        } -RunningVersion $currentVersion -RepositoryRoot $RepositoryRoot -SelfUpdateState $SelfUpdateState
    }

    Write-ManagerUpdateCache -CachePath $cachePath -Entry @{
        checkedAt = $cachedCheckedAt
        failedAt = $nowIso
        latestVersion = if (-not [string]::IsNullOrWhiteSpace($cachedVersion)) { $cachedVersion } else { '' }
        releaseUrl = $cachedUrl
        publishedAt = $cachedPublishedAt
    }

    $fallbackVersion = if (-not [string]::IsNullOrWhiteSpace($cachedVersion)) { $cachedVersion } else { $currentVersion }
    return Add-HostRuntimeVersionMetadata -BaseStatus @{
        latestVersion = $fallbackVersion
        releaseUrl = $cachedUrl
        publishedAt = $cachedPublishedAt
        checkedAt = $cachedCheckedAt
        checkFailed = [bool]$Force
    } -RunningVersion $currentVersion -RepositoryRoot $RepositoryRoot -SelfUpdateState $SelfUpdateState
}
