# Shared path, UTF-8 atomic I/O, network endpoint, and argument helpers used by all entry points.

if ($PSVersionTable.PSVersion.Major -le 5 -and -not [string]::IsNullOrWhiteSpace($env:PSModulePath)) {
    # Strip inherited PowerShell 7+ module directories when powershell.exe is launched
    # from pwsh / Windows Terminal / IDE hosts so PS 5.1 built-in modules autoload cleanly.
    $winPsSystemModules = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\Modules'
    $filteredModulePaths = @(
        ($env:PSModulePath -split ';') | Where-Object {
            -not [string]::IsNullOrWhiteSpace($_) -and
            $_ -notmatch '(?i)[\\/]PowerShell[\\/]([6-9]|\d{2,}|Modules)([\\/]|$)' -and
            $_ -notmatch '(?i)[\\/]Documents[\\/]PowerShell[\\/]Modules([\\/]|$)'
        }
    )
    if ($filteredModulePaths -notcontains $winPsSystemModules) {
        $filteredModulePaths = @($winPsSystemModules) + $filteredModulePaths
    }
    $env:PSModulePath = $filteredModulePaths -join ';'
}

function Get-DefaultConfigPath {
    if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
        return Join-Path $env:LOCALAPPDATA 'ClashSshProxy\config.json'
    }
    return Join-Path ([Environment]::GetFolderPath('UserProfile')) '.config\ClashSshProxy\config.json'
}

function Resolve-ManagerPath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,
        [string]$BaseDirectory = ''
    )

    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw 'File path cannot be empty.'
    }
    $expanded = [Environment]::ExpandEnvironmentVariables($Path.Trim())
    $profileRoot = [Environment]::GetFolderPath('UserProfile')
    if ($expanded -eq '~') {
        $expanded = $profileRoot
    }
    elseif ($expanded.StartsWith('~/') -or $expanded.StartsWith('~\')) {
        $expanded = Join-Path $profileRoot $expanded.Substring(2)
    }
    if ($env:OS -eq 'Windows_NT' -and $expanded -match '^[A-Za-z]:(?![\\/])') {
        throw "Drive-relative path is not supported: $Path"
    }
    if (-not [System.IO.Path]::IsPathRooted($expanded)) {
        $effectiveBase = if (-not [string]::IsNullOrWhiteSpace($BaseDirectory)) {
            $BaseDirectory
        }
        elseif ($null -ne $ExecutionContext -and $null -ne $ExecutionContext.SessionState.Path.CurrentFileSystemLocation) {
            $ExecutionContext.SessionState.Path.CurrentFileSystemLocation.ProviderPath
        }
        else {
            [Environment]::CurrentDirectory
        }
        $expanded = Join-Path $effectiveBase $expanded
    }
    return [System.IO.Path]::GetFullPath($expanded)
}

function Assert-SafeLocalFilePath {
    param(
        [AllowNull()]
        [string]$Path,
        [string]$Label = 'File path'
    )

    if ([string]::IsNullOrWhiteSpace($Path) -or $Path -match '[\x00-\x1F\x7F]') {
        throw "$Label is invalid"
    }
    $trimmed = $Path.Trim()
    $expanded = [Environment]::ExpandEnvironmentVariables($trimmed)
    if ($trimmed.StartsWith('\\') -or $trimmed.StartsWith('//') -or
        $expanded.StartsWith('\\') -or $expanded.StartsWith('//')) {
        throw "$Label must not be a network or device path: $Path"
    }
    $resolved = Resolve-ManagerPath -Path $trimmed
    $tail = if ($resolved -match '^[A-Za-z]:[\\/]') { $resolved.Substring(2) } else { $resolved }
    if ($tail -match '[:<>"|?*]') {
        throw "$Label contains unsupported path characters: $Path"
    }
    return $resolved
}

function Read-Utf8TextFile {
    param([string]$Path)

    # Windows PowerShell 5.1 otherwise treats BOM-less UTF-8 as the active ANSI
    # code page. Open with FileShare.ReadWrite | FileShare.Delete so concurrent
    # status readers never block atomic File.Replace writes.
    $resolvedPath = Resolve-ManagerPath -Path $Path
    $encoding = New-Object System.Text.UTF8Encoding($false, $true)
    $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
    $stream = New-Object System.IO.FileStream($resolvedPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
    try {
        $reader = New-Object System.IO.StreamReader($stream, $encoding)
        try {
            return $reader.ReadToEnd()
        }
        finally {
            $reader.Dispose()
        }
    }
    finally {
        $stream.Dispose()
    }
}

function Write-AtomicUtf8File {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,
        [AllowEmptyString()]
        [string]$Content,
        [string]$LineEnding = "`r`n"
    )

    $resolvedPath = Assert-SafeLocalFilePath -Path $Path -Label 'Output path'
    if (Test-Path -LiteralPath $resolvedPath) {
        $existingItem = Get-Item -LiteralPath $resolvedPath -Force
        if ($existingItem.PSIsContainer -or (($existingItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
            throw "Refusing to overwrite non-regular file or reparse point: $resolvedPath"
        }
    }
    $parent = Split-Path -Parent $resolvedPath
    if (-not [string]::IsNullOrWhiteSpace($parent) -and -not (Test-Path -LiteralPath $parent -PathType Container)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
    $leaf = Split-Path -Leaf $resolvedPath
    $temporaryPath = Join-Path $parent ".$leaf.$PID.$([guid]::NewGuid().ToString('N')).tmp"
    $encoding = New-Object System.Text.UTF8Encoding($false)
    try {
        [System.IO.File]::WriteAllText($temporaryPath, ($Content + $LineEnding), $encoding)
        $attempt = 0
        while ($true) {
            $attempt++
            try {
                if (Test-Path -LiteralPath $resolvedPath -PathType Leaf) {
                    [System.IO.File]::Replace($temporaryPath, $resolvedPath, [NullString]::Value, $false)
                }
                else {
                    [System.IO.File]::Move($temporaryPath, $resolvedPath)
                }
                break
            }
            catch [System.IO.IOException] {
                if ($attempt -ge 5 -or -not (Test-Path -LiteralPath $temporaryPath -PathType Leaf)) {
                    throw
                }
                Start-Sleep -Milliseconds 40
            }
        }
    }
    finally {
        if (Test-Path -LiteralPath $temporaryPath -PathType Leaf) {
            Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-LegacyTargetId {
    param([string]$TargetName)

    $bytes = [System.Text.Encoding]::UTF8.GetBytes([string]$TargetName)
    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hashBytes = $sha256.ComputeHash($bytes)
    }
    finally {
        $sha256.Dispose()
    }
    $hash = ([BitConverter]::ToString($hashBytes)).Replace('-', '').ToLowerInvariant()
    return "tgt-legacy-$hash"
}

function Format-HostPort {
    param(
        [string]$HostName,
        [int]$Port
    )

    $trimmed = $HostName.Trim()
    if ($trimmed.Contains(':') -and -not $trimmed.StartsWith('[')) {
        return "[$trimmed]:$Port"
    }
    return "${trimmed}:$Port"
}

function Test-LocalTcpEndpoint {
    param(
        [string]$HostName,
        [int]$Port,
        [ValidateRange(50, 5000)]
        [int]$TimeoutMilliseconds = 800
    )

    $cleanHost = $HostName.Trim()
    if ($cleanHost.StartsWith('[') -and $cleanHost.EndsWith(']') -and $cleanHost.Length -gt 2) {
        $cleanHost = $cleanHost.Substring(1, $cleanHost.Length - 2)
    }
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $connectTask = $client.ConnectAsync($cleanHost, $Port)
        if (-not $connectTask.Wait($TimeoutMilliseconds)) {
            return $false
        }
        return $client.Connected
    }
    catch {
        return $false
    }
    finally {
        $client.Dispose()
    }
}

function Test-PrivilegedSystemSid {
    param([AllowNull()][string]$Sid)

    if ([string]::IsNullOrWhiteSpace($Sid)) {
        return $false
    }
    return $Sid -eq 'S-1-5-18' -or $Sid -eq 'S-1-5-32-544' -or $Sid.StartsWith('S-1-5-80-', [StringComparison]::OrdinalIgnoreCase)
}

function Test-PathProtectedFromUnprivilegedWrite {
    param([string]$TargetPath)

    try {
        $acl = Get-Acl -LiteralPath $TargetPath -ErrorAction Stop
        $ownerSid = $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
        if (-not (Test-PrivilegedSystemSid $ownerSid)) {
            return $false
        }
        # Read raw SecurityIdentifier ACEs directly from the DACL to avoid Domain Controller LSA lookups
        # on off-VPN workstations. Reject any Allow ACE granting write/create/delete/DACL/owner bits.
        $writeMask = 0x500D0156
        $rawRules = $acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])
        foreach ($rule in @($rawRules)) {
            if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) {
                continue
            }
            if (([int]$rule.FileSystemRights -band $writeMask) -eq 0) {
                continue
            }
            $sid = [string]$rule.IdentityReference.Value
            if (Test-PrivilegedSystemSid $sid) {
                continue
            }
            $isInheritOnlyCreatorOwner = ($sid -eq 'S-1-3-0') -and
                (($rule.PropagationFlags -band [System.Security.AccessControl.PropagationFlags]::InheritOnly) -ne 0)
            if ($isInheritOnlyCreatorOwner) {
                continue
            }
            return $false
        }
        return $true
    }
    catch {
        return $false
    }
}

function Test-TrustedWindowsExecutablePath {
    param([string]$CandidatePath)

    if ([string]::IsNullOrWhiteSpace($CandidatePath)) {
        return $false
    }
    try {
        $resolved = [System.IO.Path]::GetFullPath($CandidatePath)
        if (-not (Test-Path -LiteralPath $resolved -PathType Leaf)) {
            return $false
        }
        $trustedRoots = @(
            [Environment]::SystemDirectory,
            $env:ProgramFiles,
            ${env:ProgramFiles(x86)}
        ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object {
            [System.IO.Path]::GetFullPath($_).TrimEnd('\') + '\'
        }
        $underTrustedRoot = $false
        foreach ($root in $trustedRoots) {
            if ($resolved.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
                $underTrustedRoot = $true
                break
            }
        }
        if (-not $underTrustedRoot) {
            return $false
        }
        $driveRoot = [System.IO.Path]::GetPathRoot($resolved)
        $cursor = $resolved
        while (-not [string]::IsNullOrWhiteSpace($cursor)) {
            if (Test-Path -LiteralPath $cursor) {
                $item = Get-Item -LiteralPath $cursor -Force -ErrorAction Stop
                if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    return $false
                }
                if (-not [string]::Equals($cursor, $driveRoot, [StringComparison]::OrdinalIgnoreCase)) {
                    if (-not (Test-PathProtectedFromUnprivilegedWrite $cursor)) {
                        return $false
                    }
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

function Resolve-SystemExecutable {
    param(
        [string]$SystemRelativePath,
        [string]$FallbackCommandName,
        [switch]$RequireTrustedLocation
    )

    $systemDir = [Environment]::SystemDirectory
    if (-not [string]::IsNullOrWhiteSpace($systemDir)) {
        $systemCandidate = Join-Path $systemDir $SystemRelativePath
        if (Test-Path -LiteralPath $systemCandidate -PathType Leaf) {
            if (-not $RequireTrustedLocation -or (Test-TrustedWindowsExecutablePath $systemCandidate)) {
                return $systemCandidate
            }
        }
    }
    $resolved = (Get-Command $FallbackCommandName -ErrorAction Stop).Source
    if ($RequireTrustedLocation -and -not (Test-TrustedWindowsExecutablePath $resolved)) {
        throw "Refusing to use untrusted executable '$resolved' from a user-writable PATH location for an elevated operation."
    }
    return $resolved
}

function ConvertTo-WindowsArgument {
    param([string]$Value)
    if ($Value.Length -eq 0) {
        return '""'
    }
    if ($Value -notmatch '[\s"]') {
        return $Value
    }
    $escaped = [regex]::Replace($Value, '(\\*)"', '$1$1\"')
    $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
    return '"' + $escaped + '"'
}

function New-ManagerActionException {
    param(
        [string]$Code,
        [string]$Message,
        [hashtable]$Details = @{}
    )

    $exception = New-Object System.InvalidOperationException($Message)
    $exception.Data['ManagerErrorCode'] = $Code
    $exception.Data['ManagerErrorDetails'] = $Details
    return $exception
}
