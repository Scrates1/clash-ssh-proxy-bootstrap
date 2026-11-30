# Secure in-app self-update engine (archive SHA-256 + ZipArchive transaction, trusted Git fast-forward, and successor host handoff).

$script:ManagedUpdateRootFiles = @(
    'Open-ProxyManager.vbs',
    'proxy-manager.ps1',
    'proxy-manager-react-host.ps1',
    'CHANGELOG.md',
    'LICENSE',
    'README.md',
    'README.zh-CN.md',
    'SECURITY.md',
    'AGENTS.md',
    'config.example.json',
    'config.schema.json'
)

$script:LegacyObsoleteRootFiles = @(
    'Open-ProxyManager.cmd',
    'Open-ProxyManager-React.vbs',
    'Open-ProxyManager-React.cmd',
    'README.en.md'
)

$script:ManagedUpdateDirectories = @(
    'src',
    'web\dist',
    'linux',
    'docs',
    'skills'
)

function Initialize-SelfUpdateCompressionAssemblies {
    try { Add-Type -AssemblyName System.IO.Compression -ErrorAction Stop } catch {}
    try { Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop } catch {}
    if (-not ('System.IO.Compression.ZipFile' -as [type])) {
        throw (New-ManagerActionException 'UPDATE_RUNTIME_UNSUPPORTED' 'System.IO.Compression.ZipFile is unavailable in this PowerShell runtime.' @{})
    }
}

function Test-SafeRelativeArchivePath {
    param([AllowNull()][string]$EntryPath)

    if ([string]::IsNullOrWhiteSpace($EntryPath)) {
        return $false
    }
    if ($EntryPath.StartsWith('/') -or $EntryPath.StartsWith('\') -or $EntryPath -match '[\x00-\x1F<>:"|?*]') {
        return $false
    }
    $normalized = $EntryPath.Replace('/', '\').TrimEnd('\')
    if ([string]::IsNullOrWhiteSpace($normalized)) {
        return $false
    }
    foreach ($segment in ($normalized -split '\\')) {
        if ([string]::IsNullOrEmpty($segment) -or $segment -eq '.' -or $segment -eq '..') {
            return $false
        }
        if ($segment.EndsWith('.') -or $segment.EndsWith(' ')) {
            return $false
        }
        if ($segment -match '^(?i)(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\.|$)') {
            return $false
        }
    }
    return $true
}

function Assert-RepositoryTreeReparseFree {
    param([string]$RepositoryRoot)

    if (-not (Test-PathAndAncestorsReparseFree $RepositoryRoot)) {
        throw (New-ManagerActionException 'UPDATE_UNSAFE_PATH' 'Refusing to update an installation path containing symbolic links or junctions.' @{ path = $RepositoryRoot })
    }
    $subRoots = @('src', 'web', 'linux', 'docs', 'skills')
    foreach ($rel in ($script:ManagedUpdateRootFiles + $script:LegacyObsoleteRootFiles + @('VERSION'))) {
        $candidate = Join-Path $RepositoryRoot $rel
        if (Test-Path -LiteralPath $candidate) {
            $item = Get-Item -LiteralPath $candidate -Force -ErrorAction Stop
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw (New-ManagerActionException 'UPDATE_UNSAFE_PATH' "Refusing to modify reparse point: $candidate" @{ path = $candidate })
            }
        }
    }
    foreach ($dirRel in $subRoots) {
        $dirPath = Join-Path $RepositoryRoot $dirRel
        if (-not (Test-Path -LiteralPath $dirPath)) { continue }
        $dirItem = Get-Item -LiteralPath $dirPath -Force -ErrorAction Stop
        if (($dirItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw (New-ManagerActionException 'UPDATE_UNSAFE_PATH' "Refusing to traverse reparse directory: $dirPath" @{ path = $dirPath })
        }
        $children = @(Get-ChildItem -LiteralPath $dirPath -Recurse -Force -ErrorAction Stop)
        foreach ($child in $children) {
            if (($child.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw (New-ManagerActionException 'UPDATE_UNSAFE_PATH' "Refusing to modify reparse entry: $($child.FullName)" @{ path = $child.FullName })
            }
        }
    }
}

function Initialize-SelfUpdateStagingNative {
    if ($null -ne ('ClashSshProxyStagingNative' -as [type])) {
        return
    }
    $source = @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

public static class ClashSshProxyStagingNative
{
    [StructLayout(LayoutKind.Sequential)]
    private struct SECURITY_ATTRIBUTES
    {
        public int nLength;
        public IntPtr lpSecurityDescriptor;
        [MarshalAs(UnmanagedType.Bool)]
        public bool bInheritHandle;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CreateDirectoryW(string lpPathName, ref SECURITY_ATTRIBUTES lpSecurityAttributes);

    public static bool TryCreateExclusiveDirectory(string path, byte[] securityDescriptor)
    {
        IntPtr sdPtr = Marshal.AllocHGlobal(securityDescriptor.Length);
        try
        {
            Marshal.Copy(securityDescriptor, 0, sdPtr, securityDescriptor.Length);
            SECURITY_ATTRIBUTES sa = new SECURITY_ATTRIBUTES();
            sa.nLength = Marshal.SizeOf(typeof(SECURITY_ATTRIBUTES));
            sa.lpSecurityDescriptor = sdPtr;
            sa.bInheritHandle = false;
            if (CreateDirectoryW(path, ref sa))
            {
                return true;
            }
            int err = Marshal.GetLastWin32Error();
            if (err == 183)
            {
                return false;
            }
            throw new Win32Exception(err);
        }
        finally
        {
            Marshal.FreeHGlobal(sdPtr);
        }
    }
}
'@
    Add-Type -TypeDefinition $source -ErrorAction Stop
}

function Invoke-CreateProtectedDirectoryExclusive {
    param(
        [string]$Path,
        [System.Security.AccessControl.DirectorySecurity]$DirectorySecurity
    )
    Initialize-SelfUpdateStagingNative
    $sdBytes = $DirectorySecurity.GetSecurityDescriptorBinaryForm()
    return [ClashSshProxyStagingNative]::TryCreateExclusiveDirectory($Path, $sdBytes)
}

function New-AdminProtectedDirectorySecurity {
    $acl = New-Object System.Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    $inheritFlags = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    $propFlags = [System.Security.AccessControl.PropagationFlags]::None
    $allow = [System.Security.AccessControl.AccessControlType]::Allow
    $fullControl = [System.Security.AccessControl.FileSystemRights]::FullControl
    foreach ($sidValue in @('S-1-5-18', 'S-1-5-32-544')) {
        $sid = New-Object System.Security.Principal.SecurityIdentifier($sidValue)
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($sid, $fullControl, $inheritFlags, $propFlags, $allow)
        $acl.AddAccessRule($rule)
    }
    $acl.SetOwner((New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')))
    return $acl
}

function Assert-TrustedAncestorChainAboveStaging {
    param([string]$ParentPath)
    $cursor = [IO.Path]::GetFullPath($ParentPath)
    while (-not [string]::IsNullOrWhiteSpace($cursor)) {
        if (Test-Path -LiteralPath $cursor) {
            $item = Get-Item -LiteralPath $cursor -Force -ErrorAction Stop
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw (New-ManagerActionException 'UPDATE_UNSAFE_PATH' "Staging ancestor is a reparse point: $cursor" @{ path = $cursor })
            }
            $acl = Get-Acl -LiteralPath $cursor -ErrorAction Stop
            $ownerSid = $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
            if (-not (Test-PrivilegedSystemSid $ownerSid)) {
                throw (New-ManagerActionException 'UPDATE_UNSAFE_PATH' "Staging ancestor has untrusted owner '$ownerSid': $cursor" @{ path = $cursor })
            }
            foreach ($rule in @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))) {
                if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) { continue }
                if (($rule.PropagationFlags -band [System.Security.AccessControl.PropagationFlags]::InheritOnly) -ne 0) { continue }
                if (([int]$rule.FileSystemRights -band 0x500D0040) -eq 0) { continue }
                if (-not (Test-PrivilegedSystemSid ([string]$rule.IdentityReference.Value))) {
                    throw (New-ManagerActionException 'UPDATE_UNSAFE_PATH' "Staging ancestor grants replace/delete/DACL rights to '$($rule.IdentityReference.Value)': $cursor" @{ path = $cursor })
                }
            }
        }
        $nextParent = Split-Path -Parent $cursor
        if ([string]::IsNullOrWhiteSpace($nextParent) -or $nextParent -eq $cursor) { break }
        $cursor = $nextParent
    }
}

function Get-SystemProgramDataRoot {
    $programData = [Environment]::GetFolderPath('CommonApplicationData')
    if ([string]::IsNullOrWhiteSpace($programData)) { $programData = $env:ProgramData }
    return $programData
}

function Ensure-ProtectedStagingDirectory {
    param([string]$CustomStagingRoot = '')

    if (-not [string]::IsNullOrWhiteSpace($CustomStagingRoot)) {
        $resolvedCustom = [IO.Path]::GetFullPath($CustomStagingRoot)
        if (-not (Test-Path -LiteralPath $resolvedCustom -PathType Container)) {
            [void](New-Item -ItemType Directory -Path $resolvedCustom -Force)
        }
        if (-not (Test-PathAndAncestorsReparseFree $resolvedCustom)) {
            throw (New-ManagerActionException 'UPDATE_UNSAFE_PATH' 'Staging root contains a reparse point.' @{ path = $resolvedCustom })
        }
        return $resolvedCustom
    }

    $programData = Get-SystemProgramDataRoot
    $baseRoot = Join-Path $programData 'ClashSshProxy'
    $stagingRoot = Join-Path $baseRoot 'staging'

    Assert-TrustedAncestorChainAboveStaging -ParentPath $programData
    $adminAcl = New-AdminProtectedDirectorySecurity

    foreach ($dir in @($baseRoot, $stagingRoot)) {
        # Create atomically via Win32 CreateDirectoryW with SECURITY_ATTRIBUTES, and NEVER overwrite ACL via Set-Acl.
        # If an unprivileged process pre-created or raced the path (ERROR_ALREADY_EXISTS), its untrusted owner/DACL
        # remains intact and is rejected immediately below.
        [void](Invoke-CreateProtectedDirectoryExclusive -Path $dir -DirectorySecurity $adminAcl)
        $item = Get-Item -LiteralPath $dir -Force -ErrorAction Stop
        if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw (New-ManagerActionException 'UPDATE_UNSAFE_PATH' "Staging directory is not a regular non-reparse directory: $dir" @{ path = $dir })
        }
        $actualAcl = Get-Acl -LiteralPath $dir -ErrorAction Stop
        if ($null -eq $actualAcl -or -not $actualAcl.AreAccessRulesProtected -or -not (Test-PathProtectedFromUnprivilegedWrite $dir)) {
            throw (New-ManagerActionException 'UPDATE_UNSAFE_PATH' "Refusing staging directory with untrusted owner or permissions: $dir" @{ path = $dir })
        }
    }
    return $stagingRoot
}

function Invoke-SafeAssetDownload {
    param(
        [string]$AssetUrl,
        [string]$DestinationPath,
        [string]$CurrentVersion,
        [AllowNull()][string]$ProxyUri,
        [int]$TimeoutMilliseconds = 60000,
        [long]$MaximumBytes = 67108864,
        [switch]$AllowLoopbackHttpForTests
    )

    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    }
    catch {}

    $currentUri = $null
    if (-not [Uri]::TryCreate($AssetUrl, [UriKind]::Absolute, [ref]$currentUri)) {
        throw (New-ManagerActionException 'UPDATE_DOWNLOAD_FAILED' "Invalid release asset URL: $AssetUrl" @{})
    }
    if (-not (Test-AllowedGitHubDownloadUri -Uri $currentUri -Kind 'asset-initial' -AllowLoopbackHttpForTests:$AllowLoopbackHttpForTests)) {
        throw (New-ManagerActionException 'UPDATE_DOWNLOAD_FAILED' "Disallowed release asset URL: $AssetUrl" @{})
    }

    $deadline = [Diagnostics.Stopwatch]::StartNew()
    for ($hop = 0; $hop -le 5; $hop++) {
        if ($deadline.ElapsedMilliseconds -ge $TimeoutMilliseconds) {
            throw (New-ManagerActionException 'UPDATE_DOWNLOAD_TIMEOUT' 'Timed out downloading release package.' @{})
        }
        $remainingMs = [Math]::Max(1000, $TimeoutMilliseconds - [int]$deadline.ElapsedMilliseconds)

        $request = [Net.HttpWebRequest]::Create($currentUri)
        $request.Method = 'GET'
        $request.UserAgent = "ClashSshProxyManager/$CurrentVersion"
        $request.Accept = 'application/octet-stream'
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
                    throw (New-ManagerActionException 'UPDATE_DOWNLOAD_FAILED' 'Exceeded maximum redirects downloading release asset.' @{})
                }
                $location = [string]$response.Headers['Location']
                $nextUri = $null
                if ([string]::IsNullOrWhiteSpace($location) -or -not [Uri]::TryCreate($currentUri, $location, [ref]$nextUri)) {
                    throw (New-ManagerActionException 'UPDATE_DOWNLOAD_FAILED' 'Invalid redirect Location while downloading release asset.' @{})
                }
                if (-not (Test-AllowedGitHubDownloadUri -Uri $nextUri -Kind 'asset-redirect' -AllowLoopbackHttpForTests:$AllowLoopbackHttpForTests)) {
                    throw (New-ManagerActionException 'UPDATE_DOWNLOAD_FAILED' "Disallowed redirect host for release asset: $($nextUri.Host)" @{})
                }
                $currentUri = $nextUri
                continue
            }
            if ($statusCode -lt 200 -or $statusCode -ge 300) {
                throw (New-ManagerActionException 'UPDATE_DOWNLOAD_FAILED' "Release asset download returned HTTP $statusCode." @{ status = $statusCode })
            }
            if ($response.ContentLength -gt $MaximumBytes) {
                throw (New-ManagerActionException 'UPDATE_DOWNLOAD_FAILED' 'Release asset exceeds maximum allowed size.' @{})
            }

            $netStream = $response.GetResponseStream()
            $fileStream = New-Object System.IO.FileStream($DestinationPath, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
            $buffer = New-Object byte[] 16384
            [long]$totalBytes = 0
            try {
                while ($true) {
                    if ($deadline.ElapsedMilliseconds -ge $TimeoutMilliseconds) {
                        throw (New-ManagerActionException 'UPDATE_DOWNLOAD_TIMEOUT' 'Timed out while streaming release package.' @{})
                    }
                    $read = $netStream.Read($buffer, 0, $buffer.Length)
                    if ($read -le 0) { break }
                    $totalBytes += $read
                    if ($totalBytes -gt $MaximumBytes) {
                        throw (New-ManagerActionException 'UPDATE_DOWNLOAD_FAILED' 'Release asset stream exceeded maximum allowed size.' @{})
                    }
                    $fileStream.Write($buffer, 0, $read)
                }
                $fileStream.Flush($true)
            }
            finally {
                $fileStream.Dispose()
                if ($null -ne $netStream) { $netStream.Dispose() }
            }
            return $totalBytes
        }
        finally {
            if ($null -ne $response) { $response.Dispose() }
        }
    }
    throw (New-ManagerActionException 'UPDATE_DOWNLOAD_FAILED' 'Exceeded redirect limit.' @{})
}

function Invoke-AssetDownloadWithProxyFallback {
    param(
        [string]$ConfigPath,
        [string]$AssetUrl,
        [string]$DestinationPath,
        [string]$CurrentVersion,
        [int]$TimeoutMilliseconds = 60000,
        [long]$MaximumBytes = 67108864,
        [switch]$AllowLoopbackHttpForTests
    )

    $proxyCandidates = if ($AllowLoopbackHttpForTests) { @('') } else { @(Get-UpdateProxyCandidateList $ConfigPath) }
    $lastError = $null
    foreach ($proxyUri in $proxyCandidates) {
        try {
            if (Test-Path -LiteralPath $DestinationPath) {
                Remove-Item -LiteralPath $DestinationPath -Force -ErrorAction SilentlyContinue
            }
            [void](Invoke-SafeAssetDownload -AssetUrl $AssetUrl -DestinationPath $DestinationPath `
                -CurrentVersion $CurrentVersion -ProxyUri $proxyUri `
                -TimeoutMilliseconds $TimeoutMilliseconds -MaximumBytes $MaximumBytes `
                -AllowLoopbackHttpForTests:$AllowLoopbackHttpForTests)
            return
        }
        catch {
            $lastError = $_
        }
    }
    if ($null -ne $lastError) { throw $lastError }
    throw (New-ManagerActionException 'UPDATE_DOWNLOAD_FAILED' 'Unable to download release asset.' @{})
}

function Get-FileSha256Hex {
    param([string]$FilePath)

    $sha = [System.Security.Cryptography.SHA256]::Create()
    $stream = [System.IO.File]::OpenRead($FilePath)
    try {
        $hashBytes = $sha.ComputeHash($stream)
        return ([BitConverter]::ToString($hashBytes)).Replace('-', '').ToLowerInvariant()
    }
    finally {
        $stream.Dispose()
        $sha.Dispose()
    }
}

function Parse-ReleaseSha256File {
    param(
        [string]$ChecksumText,
        [string]$ExpectedZipName
    )

    foreach ($rawLine in ($ChecksumText -split "`r?`n")) {
        $line = $rawLine.Trim()
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if ($line -match '^(?<hex>[0-9a-fA-F]{64})(?:\s+\*?(?<name>\S+))?$') {
            $name = $Matches['name']
            if ([string]::IsNullOrWhiteSpace($name) -or ([IO.Path]::GetFileName($name)).Equals($ExpectedZipName, [StringComparison]::OrdinalIgnoreCase)) {
                return $Matches['hex'].ToLowerInvariant()
            }
        }
    }
    throw (New-ManagerActionException 'UPDATE_HASH_MISMATCH' "Could not parse a valid SHA-256 entry for $ExpectedZipName." @{})
}

function Assert-ValidUpdatePayloadRoot {
    param(
        [string]$PayloadRoot,
        [string]$ExpectedVersion
    )

    $diskVer = Read-ValidDiskManagerVersion -RepositoryRoot $PayloadRoot
    if ($diskVer -ne $ExpectedVersion) {
        throw (New-ManagerActionException 'UPDATE_PAYLOAD_INVALID' "Payload VERSION '$diskVer' does not match expected '$ExpectedVersion'." @{})
    }
    $requiredRelative = @(
        'Open-ProxyManager.vbs',
        'proxy-manager.ps1',
        'proxy-manager-react-host.ps1',
        'src\Common.ps1',
        'src\ui\Bootstrap.ps1',
        'src\ui\Bridge.ps1',
        'src\ui\Http.ps1',
        'src\ui\UpdateCheck.ps1',
        'web\dist\index.html',
        'linux\install-linux.sh'
    )
    foreach ($rel in $requiredRelative) {
        $full = Join-Path $PayloadRoot $rel
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
            throw (New-ManagerActionException 'UPDATE_PAYLOAD_INVALID' "Release payload is missing required file: $rel" @{ file = $rel })
        }
        $item = Get-Item -LiteralPath $full -Force -ErrorAction Stop
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw (New-ManagerActionException 'UPDATE_PAYLOAD_INVALID' "Release payload contains a reparse point: $rel" @{ file = $rel })
        }
    }

    $indexHtml = Read-Utf8TextFile (Join-Path $PayloadRoot 'web\dist\index.html')
    $assetMatches = [regex]::Matches($indexHtml, '(?:src|href)="/?(?<rel>assets/[^"?#\s>]+)"')
    foreach ($m in $assetMatches) {
        $assetRel = $m.Groups['rel'].Value.Replace('/', '\')
        if (-not (Test-SafeRelativeArchivePath $assetRel)) {
            throw (New-ManagerActionException 'UPDATE_PAYLOAD_INVALID' "Invalid frontend asset reference in index.html: $assetRel" @{})
        }
        $assetFull = Join-Path (Join-Path $PayloadRoot 'web\dist') $assetRel
        if (-not (Test-Path -LiteralPath $assetFull -PathType Leaf)) {
            throw (New-ManagerActionException 'UPDATE_PAYLOAD_INVALID' "Missing referenced frontend bundle asset: $assetRel" @{ file = $assetRel })
        }
    }
}

function Expand-VerifiedReleaseArchive {
    param(
        [string]$ZipPath,
        [string]$ExtractDirectory,
        [string]$TargetVersion,
        [int]$MaxEntries = 600,
        [long]$MaxExtractedBytes = 134217728
    )

    Initialize-SelfUpdateCompressionAssemblies
    if (Test-Path -LiteralPath $ExtractDirectory) {
        Remove-Item -LiteralPath $ExtractDirectory -Recurse -Force -ErrorAction Stop
    }
    [void](New-Item -ItemType Directory -Path $ExtractDirectory -Force)
    $extractRootFull = [IO.Path]::GetFullPath($ExtractDirectory).TrimEnd('\') + '\'

    $archive = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    $seenPaths = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    [long]$totalExtracted = 0
    try {
        if ($archive.Entries.Count -eq 0 -or $archive.Entries.Count -gt $MaxEntries) {
            throw (New-ManagerActionException 'UPDATE_ARCHIVE_INVALID' "Unexpected archive entry count: $($archive.Entries.Count)." @{})
        }
        foreach ($entry in $archive.Entries) {
            $rawName = [string]$entry.FullName
            $isDirectoryEntry = $rawName.EndsWith('/') -or $rawName.EndsWith('\')
            $trimmedName = $rawName.TrimEnd('/', '\')
            if ([string]::IsNullOrWhiteSpace($trimmedName)) { continue }

            $unixMode = ($entry.ExternalAttributes -shr 16) -band 0xF000
            if ($unixMode -eq 0xA000) {
                throw (New-ManagerActionException 'UPDATE_ARCHIVE_INVALID' "Refusing symbolic-link archive entry: $rawName" @{})
            }
            if (-not (Test-SafeRelativeArchivePath $trimmedName)) {
                throw (New-ManagerActionException 'UPDATE_ARCHIVE_INVALID' "Unsafe archive entry path: $rawName" @{})
            }

            $relativeNormalized = $trimmedName.Replace('/', '\')
            $destFull = [IO.Path]::GetFullPath((Join-Path $ExtractDirectory $relativeNormalized))
            if (-not $destFull.StartsWith($extractRootFull, [StringComparison]::OrdinalIgnoreCase)) {
                throw (New-ManagerActionException 'UPDATE_ARCHIVE_INVALID' "Archive entry escaped extraction root: $rawName" @{})
            }
            if (-not $seenPaths.Add($relativeNormalized)) {
                throw (New-ManagerActionException 'UPDATE_ARCHIVE_INVALID' "Duplicate archive entry path: $rawName" @{})
            }

            if ($isDirectoryEntry) {
                if (Test-Path -LiteralPath $destFull -PathType Leaf) {
                    throw (New-ManagerActionException 'UPDATE_ARCHIVE_INVALID' "Directory conflicts with file in archive: $rawName" @{})
                }
                [void](New-Item -ItemType Directory -Path $destFull -Force)
                continue
            }

            $parentDir = Split-Path -Parent $destFull
            if (-not (Test-Path -LiteralPath $parentDir -PathType Container)) {
                if (Test-Path -LiteralPath $parentDir -PathType Leaf) {
                    throw (New-ManagerActionException 'UPDATE_ARCHIVE_INVALID' "File parent conflicts with existing file in archive: $rawName" @{})
                }
                [void](New-Item -ItemType Directory -Path $parentDir -Force)
            }

            $entryStream = $entry.Open()
            $outStream = New-Object System.IO.FileStream($destFull, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
            $buffer = New-Object byte[] 16384
            try {
                while ($true) {
                    $read = $entryStream.Read($buffer, 0, $buffer.Length)
                    if ($read -le 0) { break }
                    $totalExtracted += $read
                    if ($totalExtracted -gt $MaxExtractedBytes) {
                        throw (New-ManagerActionException 'UPDATE_ARCHIVE_INVALID' 'Extracted archive size exceeded safety limit.' @{})
                    }
                    $outStream.Write($buffer, 0, $read)
                }
                $outStream.Flush($true)
            }
            finally {
                $outStream.Dispose()
                $entryStream.Dispose()
            }
        }
    }
    finally {
        $archive.Dispose()
    }

    $prefixedRoot = Join-Path $ExtractDirectory "clash-ssh-proxy-bootstrap-$TargetVersion"
    $payloadRoot = if (Test-Path -LiteralPath $prefixedRoot -PathType Container) { $prefixedRoot } else { $ExtractDirectory }
    Assert-ValidUpdatePayloadRoot -PayloadRoot $payloadRoot -ExpectedVersion $TargetVersion
    return $payloadRoot
}

function Copy-PlainDirectoryTree {
    param(
        [string]$SourceDir,
        [string]$DestinationDir
    )

    if (-not (Test-Path -LiteralPath $DestinationDir -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $DestinationDir -Force)
    }
    foreach ($item in @(Get-ChildItem -LiteralPath $SourceDir -Force -ErrorAction Stop)) {
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Refusing to copy reparse point: $($item.FullName)"
        }
        $targetChild = Join-Path $DestinationDir $item.Name
        if ($item.PSIsContainer) {
            Copy-PlainDirectoryTree -SourceDir $item.FullName -DestinationDir $targetChild
        }
        else {
            [IO.File]::Copy($item.FullName, $targetChild, $true)
        }
    }
}

function Install-ExtractedPayloadTransaction {
    param(
        [string]$PayloadRoot,
        [string]$RepositoryRoot,
        [string]$BackupDirectory,
        [string]$TransactionFilePath,
        [string]$PreviousVersion,
        [string]$TargetVersion,
        [string]$ApplyingFlagPath = ''
    )

    Assert-RepositoryTreeReparseFree -RepositoryRoot $RepositoryRoot
    [void](New-Item -ItemType Directory -Path $BackupDirectory -Force)

    $applyMutex = New-Object System.Threading.Mutex($false, 'Local\ClashSshProxySelfUpdateApply')
    $applyMutexHeld = $false
    try {
        try { $applyMutexHeld = $applyMutex.WaitOne(30000, $false) }
        catch [System.Threading.AbandonedMutexException] { $applyMutexHeld = $true }
        if (-not $applyMutexHeld) {
            throw (New-ManagerActionException 'UPDATE_BUSY' 'Another self-update commit transaction is currently active.' @{})
        }
        if (-not [string]::IsNullOrWhiteSpace($ApplyingFlagPath)) {
            try { [IO.File]::WriteAllText($ApplyingFlagPath, 'applying') } catch {}
        }

    $existedFiles = New-Object 'System.Collections.Generic.List[string]'
    $existedDirs = New-Object 'System.Collections.Generic.List[string]'
    $allManagedFiles = $script:ManagedUpdateRootFiles + $script:LegacyObsoleteRootFiles + @('VERSION')

    foreach ($relFile in $allManagedFiles) {
        $srcPath = Join-Path $RepositoryRoot $relFile
        if (Test-Path -LiteralPath $srcPath -PathType Leaf) {
            [void]$existedFiles.Add($relFile)
            $bakPath = Join-Path $BackupDirectory $relFile
            $bakParent = Split-Path -Parent $bakPath
            if (-not (Test-Path -LiteralPath $bakParent -PathType Container)) {
                [void](New-Item -ItemType Directory -Path $bakParent -Force)
            }
            [IO.File]::Copy($srcPath, $bakPath, $true)
        }
    }
    foreach ($relDir in $script:ManagedUpdateDirectories) {
        $srcDir = Join-Path $RepositoryRoot $relDir
        if (Test-Path -LiteralPath $srcDir -PathType Container) {
            [void]$existedDirs.Add($relDir)
            $bakDir = Join-Path $BackupDirectory $relDir
            Copy-PlainDirectoryTree -SourceDir $srcDir -DestinationDir $bakDir
        }
    }

    $txRecord = [ordered]@{
        phase = 'applying'
        repositoryRoot = [IO.Path]::GetFullPath($RepositoryRoot)
        backupDirectory = [IO.Path]::GetFullPath($BackupDirectory)
        previousVersion = $PreviousVersion
        targetVersion = $TargetVersion
        startedAt = (Get-Date).ToUniversalTime().ToString('o')
        existedFiles = $existedFiles.ToArray()
        existedDirs = $existedDirs.ToArray()
        managedDirs = $script:ManagedUpdateDirectories
        managedFiles = $allManagedFiles
    }
    $txJson = ConvertTo-Json -InputObject $txRecord -Depth 5 -Compress
    Write-AtomicUtf8File -Path $TransactionFilePath -Content $txJson -LineEnding "`n"
    $recoveryMarkerPath = Join-Path $RepositoryRoot '.clash-update-recovery.json'
    Write-AtomicUtf8File -Path $recoveryMarkerPath -Content $txJson -LineEnding "`n"

    try {
        # Remove VERSION first so an interrupted copy can never masquerade as a completed update.
        $versionTarget = Join-Path $RepositoryRoot 'VERSION'
        if (Test-Path -LiteralPath $versionTarget -PathType Leaf) {
            Remove-Item -LiteralPath $versionTarget -Force -ErrorAction Stop
        }
        foreach ($legacyRel in $script:LegacyObsoleteRootFiles) {
            $legacyPath = Join-Path $RepositoryRoot $legacyRel
            if (Test-Path -LiteralPath $legacyPath -PathType Leaf) {
                Remove-Item -LiteralPath $legacyPath -Force -ErrorAction Stop
            }
        }
        foreach ($relDir in $script:ManagedUpdateDirectories) {
            $payloadDir = Join-Path $PayloadRoot $relDir
            $destDir = Join-Path $RepositoryRoot $relDir
            if (Test-Path -LiteralPath $destDir -PathType Container) {
                Remove-Item -LiteralPath $destDir -Recurse -Force -ErrorAction Stop
            }
            if (Test-Path -LiteralPath $payloadDir -PathType Container) {
                Copy-PlainDirectoryTree -SourceDir $payloadDir -DestinationDir $destDir
            }
        }
        foreach ($relFile in $script:ManagedUpdateRootFiles) {
            $payloadFile = Join-Path $PayloadRoot $relFile
            $destFile = Join-Path $RepositoryRoot $relFile
            if (Test-Path -LiteralPath $payloadFile -PathType Leaf) {
                [IO.File]::Copy($payloadFile, $destFile, $true)
            }
            elseif (Test-Path -LiteralPath $destFile -PathType Leaf) {
                Remove-Item -LiteralPath $destFile -Force -ErrorAction Stop
            }
        }

        # Commit VERSION strictly last and verify the resulting installation payload.
        Write-AtomicUtf8File -Path $versionTarget -Content "$TargetVersion`n" -LineEnding "`n"
        Assert-ValidUpdatePayloadRoot -PayloadRoot $RepositoryRoot -ExpectedVersion $TargetVersion

        $txRecord.phase = 'committed'
        $txRecord.completedAt = (Get-Date).ToUniversalTime().ToString('o')
        Write-AtomicUtf8File -Path $TransactionFilePath -Content (ConvertTo-Json -InputObject $txRecord -Depth 5 -Compress) -LineEnding "`n"
        Remove-Item -LiteralPath $recoveryMarkerPath -Force -ErrorAction SilentlyContinue
    }
    catch {
        $applyException = $_.Exception
        try {
            Assert-RepositoryTreeReparseFree -RepositoryRoot $RepositoryRoot
            foreach ($relDir in $script:ManagedUpdateDirectories) {
                $destDir = Join-Path $RepositoryRoot $relDir
                if (Test-Path -LiteralPath $destDir) {
                    Remove-Item -LiteralPath $destDir -Recurse -Force -ErrorAction Stop
                }
                if ($existedDirs.Contains($relDir)) {
                    Copy-PlainDirectoryTree -SourceDir (Join-Path $BackupDirectory $relDir) -DestinationDir $destDir
                }
            }
            foreach ($relFile in $allManagedFiles) {
                $destFile = Join-Path $RepositoryRoot $relFile
                if ($existedFiles.Contains($relFile)) {
                    [IO.File]::Copy((Join-Path $BackupDirectory $relFile), $destFile, $true)
                }
                elseif (Test-Path -LiteralPath $destFile -PathType Leaf) {
                    Remove-Item -LiteralPath $destFile -Force -ErrorAction Stop
                }
            }
            $txRecord.phase = 'rolled-back'
            Write-AtomicUtf8File -Path $TransactionFilePath -Content (ConvertTo-Json -InputObject $txRecord -Depth 5 -Compress) -LineEnding "`n"
            Remove-Item -LiteralPath $recoveryMarkerPath -Force -ErrorAction SilentlyContinue
        }
        catch {
            throw (New-ManagerActionException 'UPDATE_ROLLBACK_FAILED' `
                "Update failed ($($applyException.Message)) and automatic rollback was incomplete ($($_.Exception.Message)). Backup preserved at $BackupDirectory" `
                @{ backupPath = $BackupDirectory })
        }
        if ($applyException.Data.Contains('ManagerErrorCode')) {
            throw $applyException
        }
        throw (New-ManagerActionException 'UPDATE_APPLY_FAILED' "Failed to apply update files (rolled back cleanly): $($applyException.Message)" @{})
        }
    }
    finally {
        if (-not [string]::IsNullOrWhiteSpace($ApplyingFlagPath)) {
            Remove-Item -LiteralPath $ApplyingFlagPath -Force -ErrorAction SilentlyContinue
        }
        if ($applyMutexHeld) {
            try { $applyMutex.ReleaseMutex() } catch {}
        }
        $applyMutex.Dispose()
    }
}

function Test-TrustedCanonicalGitRemoteUrl {
    param([AllowNull()][string]$RemoteUrl)

    if ([string]::IsNullOrWhiteSpace($RemoteUrl)) { return $false }
    $trimmed = $RemoteUrl.Trim()
    if ($trimmed -match '^git@github\.com:Scrates1/clash-ssh-proxy-bootstrap(?:\.git)?$') {
        return $true
    }
    $uri = $null
    if ([Uri]::TryCreate($trimmed, [UriKind]::Absolute, [ref]$uri)) {
        $validUserInfo = ($uri.Scheme -eq 'https' -and [string]::IsNullOrEmpty($uri.UserInfo)) -or
            ($uri.Scheme -eq 'ssh' -and $uri.UserInfo -in @('', 'git'))
        if ($validUserInfo -and
            $uri.Host.Equals('github.com', [StringComparison]::OrdinalIgnoreCase) -and
            $uri.AbsolutePath -match '^/Scrates1/clash-ssh-proxy-bootstrap(?:\.git)?/?$') {
            return $true
        }
    }
    return $false
}

function Invoke-SafeGitCommand {
    param(
        [string]$GitExecutable,
        [string]$RepositoryRoot,
        [string[]]$GitArguments,
        [AllowNull()][string]$HttpProxy = $null,
        [int]$TimeoutMilliseconds = 45000,
        [switch]$NoTimeout
    )

    $safePrefix = @(
        '-C', $RepositoryRoot,
        '-c', 'core.hooksPath=NUL',
        '-c', 'core.fsmonitor=false',
        '-c', 'submodule.recurse=false',
        '-c', 'credential.interactive=never',
        '-c', 'credential.helper=',
        '-c', 'filter.lfs.clean=',
        '-c', 'filter.lfs.smudge=',
        '-c', 'filter.lfs.process=',
        '-c', 'protocol.allow=never',
        '-c', 'protocol.https.allow=always',
        '-c', 'http.sslVerify=true'
    )
    if ($null -ne $HttpProxy) {
        $safePrefix += @('-c', "http.proxy=$HttpProxy", '-c', "https.proxy=$HttpProxy")
    }
    $allArgs = $safePrefix + $GitArguments

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $GitExecutable
    $psi.Arguments = ($allArgs | ForEach-Object { ConvertTo-WindowsArgument ([string]$_) }) -join ' '
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)
    foreach ($envKey in @($psi.EnvironmentVariables.Keys)) {
        if (([string]$envKey).StartsWith('GIT_', [StringComparison]::OrdinalIgnoreCase)) {
            $psi.EnvironmentVariables.Remove([string]$envKey)
        }
    }
    $psi.EnvironmentVariables['GIT_TERMINAL_PROMPT'] = '0'
    $psi.EnvironmentVariables['GIT_CONFIG_NOSYSTEM'] = '1'
    $psi.EnvironmentVariables['GIT_CONFIG_GLOBAL'] = 'NUL'
    $psi.EnvironmentVariables['GIT_ATTR_NOSYSTEM'] = '1'

    $proc = [System.Diagnostics.Process]::Start($psi)
    try {
        $proc.StandardInput.Close()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        if ($NoTimeout) {
            $proc.WaitForExit()
        }
        elseif (-not $proc.WaitForExit($TimeoutMilliseconds)) {
            try { $proc.Kill() } catch {}
            throw (New-ManagerActionException 'UPDATE_GIT_FAILED' 'Git command timed out during update.' @{})
        }
        [void]$outTask.Wait(1000)
        [void]$errTask.Wait(1000)
        return [pscustomobject]@{
            ExitCode = [int]$proc.ExitCode
            Stdout = if ($outTask.IsCompleted) { $outTask.Result.Trim() } else { '' }
            Stderr = if ($errTask.IsCompleted) { $errTask.Result.Trim() } else { '' }
        }
    }
    finally {
        $proc.Dispose()
    }
}

function Assert-SafeLocalGitRepositoryConfig {
    param(
        [string]$GitExecutable,
        [string]$RepositoryRoot,
        [string]$CanonicalHttpsRepo = 'https://github.com/Scrates1/clash-ssh-proxy-bootstrap.git'
    )

    $forbiddenPattern = '^(?i)(include\..+|includeif\..+|url\..+|http\..+|https\..+|protocol\..+|credential\..+|filter\..+|diff\..+\.(command|textconv)|merge\..+\.driver|remote\..*\.(proxy|uploadpack|receivepack|vcs)|core\.(sshcommand|gitproxy|askpass|fsmonitor|hookspath|pager|editor|alternateobjectdirectories))$'
    foreach ($includeFlag in @('--no-includes', '--includes')) {
        $localKeysRes = Invoke-SafeGitCommand -GitExecutable $GitExecutable -RepositoryRoot $RepositoryRoot -GitArguments @('config', '--local', $includeFlag, '--name-only', '--list')
        if ($localKeysRes.ExitCode -ne 0) {
            throw (New-ManagerActionException 'UPDATE_GIT_FAILED' 'Unable to inspect local Git configuration.' @{})
        }
        if (-not [string]::IsNullOrWhiteSpace($localKeysRes.Stdout)) {
            foreach ($keyLine in ($localKeysRes.Stdout -split "`r?`n")) {
                $key = $keyLine.Trim()
                if (-not [string]::IsNullOrWhiteSpace($key) -and $key -match $forbiddenPattern) {
                    throw (New-ManagerActionException 'UPDATE_GIT_UNTRUSTED' "Refusing automatic Git update because local Git config overrides '$key'." @{ key = $key })
                }
            }
        }
    }

    $resolvedUrlRes = Invoke-SafeGitCommand -GitExecutable $GitExecutable -RepositoryRoot $RepositoryRoot -GitArguments @('ls-remote', '--get-url', $CanonicalHttpsRepo)
    if ($resolvedUrlRes.ExitCode -ne 0 -or -not [string]::Equals($resolvedUrlRes.Stdout, $CanonicalHttpsRepo, [StringComparison]::Ordinal)) {
        throw (New-ManagerActionException 'UPDATE_GIT_UNTRUSTED' "Git URL resolution rewrote canonical repository URL to '$($resolvedUrlRes.Stdout)'." @{})
    }

    $sslVerifyRes = Invoke-SafeGitCommand -GitExecutable $GitExecutable -RepositoryRoot $RepositoryRoot -GitArguments @('config', '--get-urlmatch', 'http.sslVerify', $CanonicalHttpsRepo)
    if ($sslVerifyRes.ExitCode -ne 0 -or -not $sslVerifyRes.Stdout.Equals('true', [StringComparison]::OrdinalIgnoreCase)) {
        throw (New-ManagerActionException 'UPDATE_GIT_UNTRUSTED' "Effective Git TLS verification for '$CanonicalHttpsRepo' is not enabled." @{})
    }
}

function Invoke-TrustedGitSelfUpdate {
    param(
        [string]$ConfigPath,
        [string]$RepositoryRoot,
        [string]$TargetVersion,
        [string]$ApplyingFlagPath = ''
    )

    Assert-RepositoryTreeReparseFree -RepositoryRoot $RepositoryRoot
    $gitExe = Resolve-TrustedGitExecutable
    if ([string]::IsNullOrWhiteSpace($gitExe)) {
        throw (New-ManagerActionException 'UPDATE_GIT_UNTRUSTED' 'Trusted Git executable was not found under protected Program Files.' @{})
    }

    $canonicalHttpsRepo = 'https://github.com/Scrates1/clash-ssh-proxy-bootstrap.git'
    Assert-SafeLocalGitRepositoryConfig -GitExecutable $gitExe -RepositoryRoot $RepositoryRoot -CanonicalHttpsRepo $canonicalHttpsRepo

    $statusRes = Invoke-SafeGitCommand -GitExecutable $gitExe -RepositoryRoot $RepositoryRoot -GitArguments @('status', '--porcelain', '--untracked-files=normal')
    if ($statusRes.ExitCode -ne 0) {
        throw (New-ManagerActionException 'UPDATE_GIT_FAILED' "Unable to inspect Git working tree: $($statusRes.Stderr)" @{})
    }
    if (-not [string]::IsNullOrWhiteSpace($statusRes.Stdout)) {
        throw (New-ManagerActionException 'UPDATE_GIT_DIRTY' 'Local Git repository has uncommitted changes. Commit or clean them before updating.' @{})
    }

    $remotesRes = Invoke-SafeGitCommand -GitExecutable $gitExe -RepositoryRoot $RepositoryRoot -GitArguments @('config', '--local', '--get-regexp', '^remote\..*\.url$')
    $hasCanonicalRemote = $false
    if ($remotesRes.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($remotesRes.Stdout)) {
        foreach ($line in ($remotesRes.Stdout -split "`r?`n")) {
            $parts = $line -split '\s+', 2
            if ($parts.Count -eq 2 -and (Test-TrustedCanonicalGitRemoteUrl $parts[1])) {
                $hasCanonicalRemote = $true
                break
            }
        }
    }
    if (-not $hasCanonicalRemote) {
        throw (New-ManagerActionException 'UPDATE_GIT_UNTRUSTED' 'This Git checkout does not point to the official Scrates1/clash-ssh-proxy-bootstrap repository.' @{})
    }

    $tagRefSpec = "+refs/tags/v${TargetVersion}:refs/tags/v${TargetVersion}"
    $fetched = $false
    $lastFetchErr = ''
    foreach ($proxyCandidate in (Get-UpdateProxyCandidateList $ConfigPath)) {
        $proxyArg = if ($null -ne $proxyCandidate) { [string]$proxyCandidate } else { '' }
        $fetchRes = Invoke-SafeGitCommand -GitExecutable $gitExe -RepositoryRoot $RepositoryRoot `
            -HttpProxy $proxyArg -GitArguments @('fetch', '--no-tags', $canonicalHttpsRepo, $tagRefSpec)
        if ($fetchRes.ExitCode -eq 0) {
            $fetched = $true
            break
        }
        $lastFetchErr = $fetchRes.Stderr
    }
    if (-not $fetched) {
        throw (New-ManagerActionException 'UPDATE_DOWNLOAD_FAILED' "Failed to fetch tag v$TargetVersion from GitHub: $lastFetchErr" @{})
    }

    $targetRev = Invoke-SafeGitCommand -GitExecutable $gitExe -RepositoryRoot $RepositoryRoot -GitArguments @('rev-parse', '--verify', "refs/tags/v${TargetVersion}^{commit}")
    $headRev = Invoke-SafeGitCommand -GitExecutable $gitExe -RepositoryRoot $RepositoryRoot -GitArguments @('rev-parse', '--verify', 'HEAD')
    if ($targetRev.ExitCode -ne 0 -or $headRev.ExitCode -ne 0) {
        throw (New-ManagerActionException 'UPDATE_GIT_FAILED' "Unable to resolve Git commit for v$TargetVersion." @{})
    }
    $targetOid = $targetRev.Stdout
    $headOid = $headRev.Stdout

    $ancestryRes = Invoke-SafeGitCommand -GitExecutable $gitExe -RepositoryRoot $RepositoryRoot -GitArguments @('merge-base', '--is-ancestor', $headOid, $targetOid)
    if ($ancestryRes.ExitCode -ne 0) {
        throw (New-ManagerActionException 'UPDATE_GIT_DIVERGED' "Local Git branch has commits not in v$TargetVersion and cannot be fast-forwarded safely." @{})
    }

    if ($headOid -ne $targetOid) {
        $gitApplyMutex = New-Object System.Threading.Mutex($false, 'Local\ClashSshProxySelfUpdateApply')
        $gitApplyHeld = $false
        try {
            try { $gitApplyHeld = $gitApplyMutex.WaitOne(30000, $false) }
            catch [System.Threading.AbandonedMutexException] { $gitApplyHeld = $true }
            if (-not $gitApplyHeld) {
                throw (New-ManagerActionException 'UPDATE_BUSY' 'Another self-update commit transaction is currently active.' @{})
            }
            if (-not [string]::IsNullOrWhiteSpace($ApplyingFlagPath)) {
                try { [IO.File]::WriteAllText($ApplyingFlagPath, 'applying') } catch {}
            }
            $mergeRes = Invoke-SafeGitCommand -GitExecutable $gitExe -RepositoryRoot $RepositoryRoot -NoTimeout -GitArguments @('merge', '--ff-only', $targetOid)
            if ($mergeRes.ExitCode -ne 0) {
                throw (New-ManagerActionException 'UPDATE_GIT_DIVERGED' "Git fast-forward to v$TargetVersion failed: $($mergeRes.Stderr)" @{})
            }
        }
        finally {
            if (-not [string]::IsNullOrWhiteSpace($ApplyingFlagPath)) {
                Remove-Item -LiteralPath $ApplyingFlagPath -Force -ErrorAction SilentlyContinue
            }
            if ($gitApplyHeld) {
                try { $gitApplyMutex.ReleaseMutex() } catch {}
            }
            $gitApplyMutex.Dispose()
        }
    }

    $afterHead = Invoke-SafeGitCommand -GitExecutable $gitExe -RepositoryRoot $RepositoryRoot -GitArguments @('rev-parse', '--verify', 'HEAD')
    if ($afterHead.ExitCode -ne 0 -or $afterHead.Stdout -ne $targetOid) {
        throw (New-ManagerActionException 'UPDATE_GIT_FAILED' "Git HEAD after fast-forward did not match v$TargetVersion commit." @{})
    }
    Assert-ValidUpdatePayloadRoot -PayloadRoot $RepositoryRoot -ExpectedVersion $TargetVersion
}

function Invoke-ManagerSelfUpdate {
    param(
        [string]$ConfigPath,
        [string]$RepositoryRoot,
        [string]$RunningVersion,
        [string]$ExpectedTargetVersion = '',
        [string]$ApiUrl = $script:DefaultReleasesApiUrl,
        [string]$StagingRoot = '',
        [string]$ApplyingFlagPath = '',
        [switch]$AllowLoopbackHttpForTests
    )

    $configModulePath = Join-Path $RepositoryRoot 'src\manager\Config.ps1'
    if ($null -eq (Get-Command Enter-ConfigMutationLock -ErrorAction SilentlyContinue) -and (Test-Path -LiteralPath $configModulePath -PathType Leaf)) {
        . $configModulePath
    }

    $effectiveRunning = Resolve-EffectiveRunningVersion -RunningVersion $RunningVersion -RepositoryRoot $RepositoryRoot
    $capabilities = Get-RepositoryUpdateCapabilities -RepositoryRoot $RepositoryRoot
    if (-not $capabilities.CanSelfUpdate) {
        throw (New-ManagerActionException 'UPDATE_NOT_SUPPORTED' "Automatic self-update is unavailable ($($capabilities.DisabledReason))." @{ reason = $capabilities.DisabledReason })
    }

    $liveRelease = Get-LatestGitHubReleaseInfo -ConfigPath $ConfigPath -CurrentVersion $effectiveRunning `
        -ApiUrl $ApiUrl -AllowLoopbackHttpForTests:$AllowLoopbackHttpForTests
    if ($null -eq $liveRelease -or [string]::IsNullOrWhiteSpace($liveRelease.LatestVersion)) {
        throw (New-ManagerActionException 'UPDATE_DOWNLOAD_FAILED' 'Unable to retrieve latest release metadata from GitHub Releases.' @{})
    }

    $targetVersion = $liveRelease.LatestVersion
    if (-not [string]::IsNullOrWhiteSpace($ExpectedTargetVersion) -and $ExpectedTargetVersion -ne $targetVersion) {
        throw (New-ManagerActionException 'UPDATE_VERSION_CHANGED' "Latest release changed from v$ExpectedTargetVersion to v$targetVersion. Refresh update status and retry." @{ latestVersion = $targetVersion })
    }

    $diskVersion = Read-ValidDiskManagerVersion -RepositoryRoot $RepositoryRoot
    if (-not [string]::IsNullOrWhiteSpace($diskVersion) -and (Test-NewerManagerVersion $diskVersion $targetVersion)) {
        throw (New-ManagerActionException 'UPDATE_DOWNGRADE_REFUSED' "Local files on disk (v$diskVersion) are already newer than v$targetVersion." @{})
    }
    if ($diskVersion -eq $targetVersion) {
        Assert-ValidUpdatePayloadRoot -PayloadRoot $RepositoryRoot -ExpectedVersion $targetVersion
        return [ordered]@{
            ok = $true
            targetVersion = $targetVersion
            alreadyOnDisk = $true
            installKind = [string]$capabilities.InstallKind
        }
    }
    if (-not (Test-NewerManagerVersion $targetVersion $effectiveRunning)) {
        return [ordered]@{
            ok = $true
            targetVersion = $effectiveRunning
            alreadyOnDisk = $true
            installKind = [string]$capabilities.InstallKind
        }
    }

    if ($capabilities.InstallKind -eq 'git') {
        $mutationLock = $null
        if ($null -ne (Get-Command Enter-ConfigMutationLock -ErrorAction SilentlyContinue)) {
            $mutationLock = Enter-ConfigMutationLock -Path $ConfigPath -TimeoutMilliseconds 15000
        }
        try {
            Invoke-TrustedGitSelfUpdate -ConfigPath $ConfigPath -RepositoryRoot $RepositoryRoot -TargetVersion $targetVersion -ApplyingFlagPath $ApplyingFlagPath
        }
        finally {
            if ($null -ne $mutationLock) { Exit-ConfigMutationLock $mutationLock }
        }
    }
    else {
        if ([string]::IsNullOrWhiteSpace($liveRelease.ZipAssetUrl) -or [string]::IsNullOrWhiteSpace($liveRelease.ShaAssetUrl)) {
            throw (New-ManagerActionException 'UPDATE_ASSET_MISSING' "Release v$targetVersion does not contain the expected ZIP and SHA-256 assets." @{ version = $targetVersion })
        }

        $stagingBase = Ensure-ProtectedStagingDirectory -CustomStagingRoot $StagingRoot
        $sessionId = "update-$targetVersion-$([Guid]::NewGuid().ToString('N').Substring(0, 12))"
        $sessionDir = Join-Path $stagingBase $sessionId
        if ([string]::IsNullOrWhiteSpace($StagingRoot)) {
            $sessionCreated = Invoke-CreateProtectedDirectoryExclusive -Path $sessionDir -DirectorySecurity (New-AdminProtectedDirectorySecurity)
            if (-not $sessionCreated -or -not (Test-PathProtectedFromUnprivilegedWrite $sessionDir)) {
                throw (New-ManagerActionException 'UPDATE_UNSAFE_PATH' "Unable to exclusively create protected update session directory: $sessionDir" @{ path = $sessionDir })
            }
        }
        else {
            [void](New-Item -ItemType Directory -Path $sessionDir -Force)
        }
        $zipPath = Join-Path $sessionDir "clash-ssh-proxy-bootstrap-$targetVersion.zip"
        $shaPath = Join-Path $sessionDir "clash-ssh-proxy-bootstrap-$targetVersion.zip.sha256"
        $extractDir = Join-Path $sessionDir 'extracted'
        $backupDir = Join-Path $sessionDir 'backup'
        $txFile = Join-Path $sessionDir 'transaction.json'
        $keepStagingForRecovery = $false

        try {
            Invoke-AssetDownloadWithProxyFallback -ConfigPath $ConfigPath -AssetUrl $liveRelease.ShaAssetUrl `
                -DestinationPath $shaPath -CurrentVersion $effectiveRunning `
                -TimeoutMilliseconds 20000 -MaximumBytes 8192 `
                -AllowLoopbackHttpForTests:$AllowLoopbackHttpForTests

            $expectedZipName = "clash-ssh-proxy-bootstrap-$targetVersion.zip"
            $expectedSha256 = Parse-ReleaseSha256File -ChecksumText (Read-Utf8TextFile $shaPath) -ExpectedZipName $expectedZipName
            if (-not [string]::IsNullOrWhiteSpace($liveRelease.ZipAssetDigest) -and $expectedSha256 -ne $liveRelease.ZipAssetDigest) {
                throw (New-ManagerActionException 'UPDATE_HASH_MISMATCH' 'Checksum file SHA-256 did not match GitHub release asset digest.' @{})
            }

            Invoke-AssetDownloadWithProxyFallback -ConfigPath $ConfigPath -AssetUrl $liveRelease.ZipAssetUrl `
                -DestinationPath $zipPath -CurrentVersion $effectiveRunning `
                -TimeoutMilliseconds 60000 -MaximumBytes 67108864 `
                -AllowLoopbackHttpForTests:$AllowLoopbackHttpForTests

            $actualSha256 = Get-FileSha256Hex $zipPath
            if ($actualSha256 -ne $expectedSha256) {
                throw (New-ManagerActionException 'UPDATE_HASH_MISMATCH' "Downloaded ZIP SHA-256 ($actualSha256) did not match expected ($expectedSha256)." @{})
            }

            $payloadRoot = Expand-VerifiedReleaseArchive -ZipPath $zipPath -ExtractDirectory $extractDir -TargetVersion $targetVersion

            $mutationLock = $null
            if ($null -ne (Get-Command Enter-ConfigMutationLock -ErrorAction SilentlyContinue)) {
                $mutationLock = Enter-ConfigMutationLock -Path $ConfigPath -TimeoutMilliseconds 15000
            }
            $keepStagingForRecovery = $true
            try {
                Install-ExtractedPayloadTransaction -PayloadRoot $payloadRoot -RepositoryRoot $RepositoryRoot `
                    -BackupDirectory $backupDir -TransactionFilePath $txFile `
                    -PreviousVersion $effectiveRunning -TargetVersion $targetVersion `
                    -ApplyingFlagPath $ApplyingFlagPath
                $keepStagingForRecovery = $false
            }
            catch {
                if (-not ($_.Exception.Data.Contains('ManagerErrorCode') -and [string]$_.Exception.Data['ManagerErrorCode'] -eq 'UPDATE_ROLLBACK_FAILED')) {
                    $keepStagingForRecovery = $false
                }
                throw
            }
            finally {
                if ($null -ne $mutationLock) { Exit-ConfigMutationLock $mutationLock }
            }
        }
        finally {
            if (-not $keepStagingForRecovery -and (Test-Path -LiteralPath $sessionDir)) {
                Remove-Item -LiteralPath $sessionDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    $nowIso = (Get-Date).ToUniversalTime().ToString('o')
    Write-ManagerUpdateCache -CachePath (Get-ManagerUpdateCachePath $ConfigPath) -Entry @{
        checkedAt = $nowIso
        failedAt = ''
        latestVersion = $targetVersion
        releaseUrl = $liveRelease.ReleaseUrl
        publishedAt = $liveRelease.PublishedAt
        zipAssetUrl = $liveRelease.ZipAssetUrl
        shaAssetUrl = $liveRelease.ShaAssetUrl
        zipAssetDigest = $liveRelease.ZipAssetDigest
    }

    return [ordered]@{
        ok = $true
        targetVersion = $targetVersion
        alreadyOnDisk = $false
        installKind = [string]$capabilities.InstallKind
    }
}

function Start-ReplacementManagerHost {
    param(
        [string]$RepositoryRoot,
        [string]$ConfigPath,
        [int]$BoundPort,
        [string]$SessionToken,
        [switch]$BrowserTestMode
    )

    $hostScript = Join-Path $RepositoryRoot 'proxy-manager-react-host.ps1'
    Assert-ValidUpdatePayloadRoot -PayloadRoot $RepositoryRoot -ExpectedVersion (Read-ValidDiskManagerVersion -RepositoryRoot $RepositoryRoot)

    $psExecutable = Get-HostPowerShellExecutable
    $argList = @(
        '-NoLogo',
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-WindowStyle', 'Hidden',
        '-File', $hostScript,
        '-Config', $ConfigPath,
        '-Port', [string]$BoundPort,
        '-HandoffWait'
    )
    if ($BrowserTestMode) {
        $argList += '-BrowserTest'
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $psExecutable
    $psi.Arguments = ($argList | ForEach-Object { ConvertTo-WindowsArgument ([string]$_) }) -join ' '
    $psi.WorkingDirectory = $RepositoryRoot
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
    if (-not [string]::IsNullOrWhiteSpace($SessionToken) -and $SessionToken -match '^[0-9a-f]{32}$') {
        $psi.EnvironmentVariables['CLASH_SSH_PROXY_HANDOFF_TOKEN'] = $SessionToken
    }

    $replacementProc = [System.Diagnostics.Process]::Start($psi)
    if ($null -eq $replacementProc) {
        throw 'Unable to start replacement manager host process.'
    }
    return [int]$replacementProc.Id
}
