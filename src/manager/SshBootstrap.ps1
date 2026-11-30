# Local SSH identity preparation and interactive Linux public-key installation.

function Assert-SshKeygen {
    $sshKeygen = Get-Command ssh-keygen.exe -ErrorAction SilentlyContinue
    if ($null -eq $sshKeygen) {
        throw 'ssh-keygen.exe was not found. Install the Windows OpenSSH Client feature.'
    }
    return Resolve-SystemExecutable -SystemRelativePath 'OpenSSH\ssh-keygen.exe' -FallbackCommandName 'ssh-keygen.exe'
}

function Invoke-SshKeygen {
    param(
        [string[]]$ArgumentList,
        [string]$Description
    )

    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = Assert-SshKeygen
    $startInfo.Arguments = ($ArgumentList | ForEach-Object {
        ConvertTo-WindowsArgument ([string]$_)
    }) -join ' '
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true

    $process = New-Object System.Diagnostics.Process
    try {
        $process.StartInfo = $startInfo
        if (-not $process.Start()) {
            throw "$Description did not start"
        }
        $process.StandardInput.Close()
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(15000)) {
            try { $process.Kill() } catch {}
            [void]$process.WaitForExit(2000)
            throw "$Description timed out"
        }
        [void]$stdoutTask.Wait(2000)
        [void]$stderrTask.Wait(2000)
        $stdout = if ($stdoutTask.IsCompleted) { $stdoutTask.Result } else { '' }
        $stderr = if ($stderrTask.IsCompleted) { $stderrTask.Result } else { '' }
        if ($process.ExitCode -ne 0) {
            $detail = $stderr.Trim()
            if ([string]::IsNullOrWhiteSpace($detail)) {
                $detail = "exit code $($process.ExitCode)"
            }
            throw "$Description failed: $detail"
        }
        return $stdout.Trim()
    }
    finally {
        $process.Dispose()
    }
}

function Write-SshPublicKeyFile {
    param(
        [string]$Path,
        [string]$PublicKey
    )

    if ((Test-Path -LiteralPath $Path) -and
        -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "SSH public-key path is not a file: $Path"
    }
    Write-AtomicUtf8File -Path $Path -Content $PublicKey -LineEnding "`n"
}

function ConvertTo-NormalizedSshPublicKey {
    param(
        [string]$PublicKey,
        [string]$IdentityPath
    )

    $parts = @($PublicKey.Trim() -split '\s+')
    if ($parts.Count -lt 2 -or
        $parts[0] -notmatch '^(ssh-|ecdsa-)[A-Za-z0-9@._+-]+$' -or
        $parts[1] -notmatch '^[A-Za-z0-9+/]+={0,3}$') {
        throw "Unsupported public key derived from $IdentityPath"
    }
    return "$($parts[0]) $($parts[1])"
}

function Initialize-SshIdentity {
    param(
        $Target,
        [switch]$CreateIfMissing
    )

    Assert-ClientTools
    $identityPath = Resolve-IdentityPath $Target.identityFile
    $publicKeyPath = "$identityPath.pub"
    $identityCreated = $false
    $publicKeyUpdated = $false
    $derivedPublicKey = $null

    $keyLock = Enter-KeyMutationLock -IdentityPath $identityPath
    try {
        $publicKeyExistedBefore = Test-Path -LiteralPath $publicKeyPath -PathType Leaf
        if ((Test-Path -LiteralPath $publicKeyPath) -and -not $publicKeyExistedBefore) {
            throw "SSH public-key path is not a file: $publicKeyPath"
        }

        if (-not (Test-Path -LiteralPath $identityPath -PathType Leaf)) {
            if (-not $CreateIfMissing) {
                throw "SSH identity file not found: $identityPath"
            }
            if (Test-Path -LiteralPath $identityPath) {
                throw "SSH identity path is not a file: $identityPath"
            }
            if ($publicKeyExistedBefore) {
                throw "SSH private key is missing but its public-key file already exists: $publicKeyPath. Move that file or select a different identity path."
            }

            $parent = Split-Path -Parent $identityPath
            if ([string]::IsNullOrWhiteSpace($parent)) {
                throw "SSH identity path has no parent directory: $identityPath"
            }
            if (-not (Test-Path -LiteralPath $parent -PathType Container)) {
                New-Item -ItemType Directory -Path $parent -Force | Out-Null
            }

            $identityLeaf = Split-Path -Leaf $identityPath
            $temporaryIdentityPath = Join-Path $parent (
                ".$identityLeaf.clash-ssh-proxy.$PID.$([guid]::NewGuid().ToString('N')).tmp"
            )
            $temporaryPublicKeyPath = "$temporaryIdentityPath.pub"
            try {
                [void](Invoke-SshKeygen `
                    -ArgumentList @('-q', '-t', 'ed25519', '-N', '', '-C', 'clash-ssh-proxy', '-f', $temporaryIdentityPath) `
                    -Description 'Create SSH identity')
                if (-not (Test-Path -LiteralPath $temporaryIdentityPath -PathType Leaf) -or
                    -not (Test-Path -LiteralPath $temporaryPublicKeyPath -PathType Leaf)) {
                    throw 'ssh-keygen did not create a complete key pair'
                }

                $derivedPublicKey = Invoke-SshKeygen `
                    -ArgumentList @('-y', '-P', '', '-f', $temporaryIdentityPath) `
                    -Description 'Verify new SSH identity'
                $derivedPublicKey = ConvertTo-NormalizedSshPublicKey `
                    -PublicKey $derivedPublicKey `
                    -IdentityPath $identityPath
                if (Test-Path -LiteralPath $identityPath) {
                    throw "SSH identity path changed while it was being created: $identityPath. Retry the operation."
                }

                [IO.File]::Move($temporaryIdentityPath, $identityPath)
                $identityCreated = $true
            }
            finally {
                foreach ($temporaryPath in @($temporaryIdentityPath, $temporaryPublicKeyPath)) {
                    if (Test-Path -LiteralPath $temporaryPath -PathType Leaf) {
                        Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
                    }
                }
            }
        }

        if ($null -eq $derivedPublicKey) {
            try {
                $derivedPublicKey = Invoke-SshKeygen `
                    -ArgumentList @('-y', '-P', '', '-f', $identityPath) `
                    -Description 'Read SSH public key'
            }
            catch {
                throw "SSH identity must be readable without a passphrase for unattended reconnects: $identityPath. $($_.Exception.Message)"
            }
        }
        $derivedPublicKey = ConvertTo-NormalizedSshPublicKey `
            -PublicKey $derivedPublicKey `
            -IdentityPath $identityPath

        $existingPublicKey = if (Test-Path -LiteralPath $publicKeyPath -PathType Leaf) {
            ([string](Get-Content -Raw -LiteralPath $publicKeyPath)).Trim()
        }
        else {
            ''
        }
        $derivedParts = @($derivedPublicKey -split ' ')
        $existingParts = @($existingPublicKey -split '\s+')
        $publicMatches = $derivedParts.Count -ge 2 -and $existingParts.Count -ge 2 -and
            $derivedParts[0] -ceq $existingParts[0] -and
            $derivedParts[1] -ceq $existingParts[1]
        if (-not $publicMatches) {
            Write-SshPublicKeyFile -Path $publicKeyPath -PublicKey $derivedPublicKey
            $publicKeyUpdated = $true
        }
    }
    finally {
        Exit-KeyMutationLock $keyLock
    }

    return [pscustomobject]@{
        IdentityPath = $identityPath
        PublicKeyPath = $publicKeyPath
        PublicKey = $derivedPublicKey
        IdentityCreated = $identityCreated
        PublicKeyUpdated = $publicKeyUpdated
    }
}

function Get-SshReadiness {
    param($Target)

    $identity = Initialize-SshIdentity $Target -CreateIfMissing
    $ready = Test-RemoteConnection $Target
    $targetId = [string](Get-ObjectProperty $Target 'id' '')
    return [pscustomobject]@{
        TargetId = $targetId
        IdentityFile = [string]$identity.IdentityPath
        Ready = [bool]$ready
        InteractionRequired = -not [bool]$ready
        IdentityCreated = [bool]$identity.IdentityCreated
        PublicKeyUpdated = [bool]$identity.PublicKeyUpdated
    }
}

function Assert-NoReparsePointAncestors {
    param([string]$ResolvedPath)

    $cursor = $ResolvedPath
    while (-not [string]::IsNullOrWhiteSpace($cursor)) {
        if (Test-Path -LiteralPath $cursor) {
            $item = Get-Item -LiteralPath $cursor -Force
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw (New-ManagerActionException 'BOOTSTRAP_IDENTITY_INVALID' `
                    "Bootstrap SSH identity must not be a symbolic link or reside under a reparse point: $ResolvedPath" `
                    @{ path = $ResolvedPath })
            }
        }
        $parent = Split-Path -Parent $cursor
        if ([string]::IsNullOrWhiteSpace($parent) -or [string]::Equals($parent, $cursor, [StringComparison]::OrdinalIgnoreCase)) {
            break
        }
        $cursor = $parent
    }
}

function Assert-BootstrapIdentityPath {
    param(
        [string]$BootstrapIdentityFile,
        $Target
    )

    if ([string]::IsNullOrWhiteSpace($BootstrapIdentityFile) -or
        $BootstrapIdentityFile -match '[\x00-\x1F\x7F]') {
        throw (New-ManagerActionException 'BOOTSTRAP_IDENTITY_INVALID' `
            'The bootstrap SSH identity path is invalid.' @{})
    }

    $trimmed = $BootstrapIdentityFile.Trim()
    $expanded = [Environment]::ExpandEnvironmentVariables($trimmed)
    if ($trimmed.StartsWith('\\') -or $trimmed.StartsWith('//') -or
        $expanded.StartsWith('\\') -or $expanded.StartsWith('//')) {
        throw (New-ManagerActionException 'BOOTSTRAP_IDENTITY_INVALID' `
            'Network or device paths are not allowed for -BootstrapIdentityFile.' `
            @{ path = $trimmed })
    }

    try {
        $resolved = Assert-SafeLocalFilePath -Path $trimmed -Label 'Bootstrap SSH identity'
    }
    catch {
        throw (New-ManagerActionException 'BOOTSTRAP_IDENTITY_INVALID' $_.Exception.Message @{ path = $trimmed })
    }
    if ($resolved -notmatch '^[A-Za-z]:\\' -or $resolved.IndexOf(':', 2) -ge 0) {
        throw (New-ManagerActionException 'BOOTSTRAP_IDENTITY_INVALID' `
            "The bootstrap SSH identity must be a standard local file path: $resolved" `
            @{ path = $resolved })
    }
    if (-not (Test-Path -LiteralPath $resolved -PathType Leaf)) {
        throw (New-ManagerActionException 'BOOTSTRAP_IDENTITY_INVALID' `
            "Bootstrap SSH identity file was not found: $resolved" `
            @{ path = $resolved })
    }

    Assert-NoReparsePointAncestors -ResolvedPath $resolved
    $item = Get-Item -LiteralPath $resolved -Force
    if ($item.Length -le 0 -or $item.Length -gt 65536) {
        throw (New-ManagerActionException 'BOOTSTRAP_IDENTITY_INVALID' `
            "Bootstrap SSH identity file size is invalid: $resolved" `
            @{ path = $resolved })
    }

    $firstLine = ''
    foreach ($line in (Get-Content -LiteralPath $resolved -TotalCount 5 -ErrorAction Stop)) {
        if (-not [string]::IsNullOrWhiteSpace($line)) {
            $firstLine = $line.Trim()
            break
        }
    }
    if ($firstLine -notmatch '^-----BEGIN [A-Z0-9 ]+PRIVATE KEY-----$') {
        throw (New-ManagerActionException 'BOOTSTRAP_IDENTITY_INVALID' `
            "Bootstrap SSH identity file does not appear to be a valid private key: $resolved" `
            @{ path = $resolved })
    }

    $canonicalBootstrap = Get-CanonicalIdentityPath $resolved
    $targetIdentity = [string](Get-ObjectProperty $Target 'identityFile' '')
    if (-not [string]::IsNullOrWhiteSpace($targetIdentity) -and
        $canonicalBootstrap -eq (Get-CanonicalIdentityPath $targetIdentity)) {
        throw (New-ManagerActionException 'BOOTSTRAP_IDENTITY_INVALID' `
            'Bootstrap SSH identity must be different from the target dedicated identity.' `
            @{ path = $resolved })
    }

    foreach ($keyDir in @(Get-ManagedKeyDirectories)) {
        $managedKeyRoot = (Get-CanonicalIdentityPath $keyDir).TrimEnd('\') + '\'
        if ($canonicalBootstrap.StartsWith($managedKeyRoot, [StringComparison]::OrdinalIgnoreCase)) {
            throw (New-ManagerActionException 'BOOTSTRAP_IDENTITY_INVALID' `
                'Bootstrap SSH identity must not reference a managed target key.' `
                @{ path = $resolved })
        }
    }

    return $resolved
}

function Invoke-SshNonInteractiveBootstrap {
    param(
        $Target,
        [string]$BootstrapIdentityPath,
        [string]$RemoteCommand,
        [int]$TimeoutMilliseconds = 20000
    )

    $sshCommand = Get-Command ssh.exe -ErrorAction SilentlyContinue
    if ($null -eq $sshCommand) {
        throw 'ssh.exe was not found. Install the Windows OpenSSH Client feature.'
    }
    $sshPath = Resolve-SystemExecutable -SystemRelativePath 'OpenSSH\ssh.exe' -FallbackCommandName 'ssh.exe'
    $argumentList = @(
        '-F', 'none',
        '-p', [string]$Target.sshPort,
        '-i', $BootstrapIdentityPath,
        '-o', 'BatchMode=yes',
        '-o', 'IdentitiesOnly=yes',
        '-o', 'StrictHostKeyChecking=yes',
        '-o', 'PreferredAuthentications=publickey',
        '-o', 'PubkeyAuthentication=yes',
        '-o', 'PasswordAuthentication=no',
        '-o', 'KbdInteractiveAuthentication=no',
        '-o', 'ConnectTimeout=8',
        '-o', 'ServerAliveInterval=5',
        '-o', 'ServerAliveCountMax=2',
        (Get-SshDestination $Target),
        $RemoteCommand
    )

    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $sshPath
    $startInfo.Arguments = ($argumentList | ForEach-Object { ConvertTo-WindowsArgument ([string]$_) }) -join ' '
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.StandardOutputEncoding = $utf8
    $startInfo.StandardErrorEncoding = $utf8

    $process = New-Object System.Diagnostics.Process
    try {
        $process.StartInfo = $startInfo
        if (-not $process.Start()) {
            throw (New-ManagerActionException 'BOOTSTRAP_SSH_FAILED' 'Unable to launch ssh.exe for key deployment.' @{})
        }
        $process.StandardInput.Close()
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutMilliseconds)) {
            try { $process.Kill() } catch {}
            [void]$process.WaitForExit(2000)
            throw (New-ManagerActionException 'BOOTSTRAP_TIMEOUT' `
                "Timed out after $([math]::Round($TimeoutMilliseconds / 1000)) seconds while deploying the dedicated SSH public key to $(Get-SshDestination $Target)." `
                @{ destination = (Get-SshDestination $Target); timeoutSeconds = [math]::Round($TimeoutMilliseconds / 1000) })
        }
        [void]$stdoutTask.Wait(2000)
        [void]$stderrTask.Wait(2000)
        $stderr = if ($stderrTask.IsCompleted) { $stderrTask.Result.Trim() } else { '' }
        if ($process.ExitCode -ne 0) {
            $detail = if ([string]::IsNullOrWhiteSpace($stderr)) { "exit code $($process.ExitCode)" } else { $stderr }
            if ($detail -match 'Host key verification failed|REMOTE HOST IDENTIFICATION HAS CHANGED') {
                throw (New-ManagerActionException 'HOST_KEY_NOT_TRUSTED' `
                    "The SSH host key for $(Get-SshDestination $Target) is not trusted in known_hosts. Verify the host fingerprint first or use interactive SSH setup once." `
                    @{ destination = (Get-SshDestination $Target) })
            }
            if ($detail -match 'Permission denied \(|publickey|passphrase') {
                throw (New-ManagerActionException 'BOOTSTRAP_AUTH_FAILED' `
                    "The existing SSH key '$BootstrapIdentityPath' could not authenticate to $(Get-SshDestination $Target). Ensure it is authorized on the server and loaded in ssh-agent if passphrase-protected." `
                    @{ destination = (Get-SshDestination $Target); bootstrapIdentityFile = $BootstrapIdentityPath })
            }
            throw (New-ManagerActionException 'BOOTSTRAP_SSH_FAILED' `
                "Failed to deploy the dedicated SSH public key to $(Get-SshDestination $Target): $detail" `
                @{ destination = (Get-SshDestination $Target) })
        }
    }
    finally {
        $process.Dispose()
    }
}

function Get-SshPublicKeyForCleanup {
    param($Target)

    Assert-SshKeygen | Out-Null
    $identityPath = Resolve-IdentityPath $Target.identityFile
    $publicKeyPath = "$identityPath.pub"
    $deriveError = $null
    if (Test-Path -LiteralPath $identityPath -PathType Leaf) {
        try {
            $derived = Invoke-SshKeygen `
                -ArgumentList @('-y', '-P', '', '-f', $identityPath) `
                -Description 'Read SSH public key for cleanup'
            return ConvertTo-NormalizedSshPublicKey `
                -PublicKey $derived `
                -IdentityPath $identityPath
        }
        catch {
            $deriveError = $_.Exception.Message
        }
    }
    if (Test-Path -LiteralPath $publicKeyPath -PathType Leaf) {
        try {
            return ConvertTo-NormalizedSshPublicKey `
                -PublicKey ([string](Get-Content -Raw -LiteralPath $publicKeyPath)) `
                -IdentityPath $identityPath
        }
        catch {
            throw "SSH public-key file is invalid: $publicKeyPath. $($_.Exception.Message)"
        }
    }
    if ($null -ne $deriveError) {
        throw "SSH public key could not be read from the private key and no usable .pub file exists: $identityPath. $deriveError"
    }
    throw "SSH identity and public-key files are both missing: $identityPath"
}

function Assert-ManagedIdentityDeletable {
    param($Target)

    if (-not [bool]$Target.identityManaged) {
        throw "Refusing to delete externally selected SSH identity '$($Target.identityFile)'."
    }
    $actualPath = Get-CanonicalIdentityPath $Target.identityFile
    $matchedManagedRoot = $false
    foreach ($keyDir in @(Get-ManagedKeyDirectories)) {
        $expectedPath = Get-CanonicalIdentityPath (Join-Path $keyDir "$($Target.id).ed25519")
        if ([string]::Equals($actualPath, $expectedPath, [StringComparison]::OrdinalIgnoreCase)) {
            $matchedManagedRoot = $true
            break
        }
    }
    if (-not $matchedManagedRoot) {
        throw "Refusing to delete SSH identity outside the managed target key directory: $($Target.identityFile)"
    }
}

function Remove-ManagedSshIdentity {
    param($Target)

    Assert-ManagedIdentityDeletable $Target
    $resolvedPrivate = Resolve-IdentityPath $Target.identityFile
    $resolvedPublic = Resolve-IdentityPath "$($Target.identityFile).pub"
    $keyLock = Enter-KeyMutationLock -IdentityPath $resolvedPrivate
    try {
        foreach ($path in @($resolvedPrivate, $resolvedPublic)) {
            if (Test-Path -LiteralPath $path -PathType Leaf) {
                Remove-Item -LiteralPath $path -Force
            }
            elseif (Test-Path -LiteralPath $path) {
                throw "SSH identity path is not a regular file: $path"
            }
        }
    }
    finally {
        Exit-KeyMutationLock $keyLock
    }
}

function Install-PublicKey {
    param(
        $Target,
        [string]$BootstrapIdentityFile = '',
        [switch]$PassThru
    )

    $jsonVar = Get-Variable -Name JsonOutput -Scope Script -ErrorAction SilentlyContinue
    $isJsonMode = ($null -ne $jsonVar -and [bool]$jsonVar.Value)
    $targetId = [string](Get-ObjectProperty $Target 'id' '')
    $identity = Initialize-SshIdentity $Target -CreateIfMissing
    if (Test-RemoteConnection $Target) {
        if (-not $isJsonMode) {
            Write-Host "SSH public key authentication is already ready for $($Target.name)."
        }
        if ($PassThru) {
            return [pscustomobject]@{
                TargetId = $targetId
                Name = [string]$Target.name
                IdentityFile = [string]$identity.IdentityPath
                Ready = $true
                AlreadyReady = $true
                Method = 'already-ready'
            }
        }
        return
    }

    $publicKeyEntry = if (-not [string]::IsNullOrWhiteSpace($targetId) -and $targetId -match '^tgt-[A-Za-z0-9][A-Za-z0-9._-]*$') {
        "$($identity.PublicKey) clash-ssh-proxy:$targetId"
    }
    else {
        $identity.PublicKey
    }
    $encodedKey = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($publicKeyEntry))
    $remoteScript = "set -eu; umask 077; mkdir -p `"`$HOME/.ssh`"; if [ -L `"`$HOME/.ssh/authorized_keys`" ]; then echo 'Refusing to edit a symbolic-link authorized_keys file' >&2; exit 1; fi; if [ -e `"`$HOME/.ssh/authorized_keys`" ] && [ ! -f `"`$HOME/.ssh/authorized_keys`" ]; then echo 'authorized_keys is not a regular file' >&2; exit 1; fi; touch `"`$HOME/.ssh/authorized_keys`"; chmod 700 `"`$HOME/.ssh`"; chmod 600 `"`$HOME/.ssh/authorized_keys`"; key=`"`$(printf %s $(ConvertTo-ShellLiteral $encodedKey) | base64 -d)`"; key_type=`"`$(printf '%s\n' `"`$key`" | awk '{print `$1}')`"; key_data=`"`$(printf '%s\n' `"`$key`" | awk '{print `$2}')`"; awk -v key_type=`"`$key_type`" -v key_data=`"`$key_data`" '{ if (`$1 ~ /^#/) next; for (i = 1; i < NF; i++) if (`$i == key_type && `$(i + 1) == key_data) found = 1 } END { exit(found ? 0 : 1) }' `"`$HOME/.ssh/authorized_keys`" || { [ ! -s `"`$HOME/.ssh/authorized_keys`" ] || printf '\n' >> `"`$HOME/.ssh/authorized_keys`"; printf '%s\n' `"`$key`" >> `"`$HOME/.ssh/authorized_keys`"; }"
    $remoteCommand = ConvertTo-RemoteScriptCommand $remoteScript
    $method = 'interactive'

    if (-not [string]::IsNullOrWhiteSpace($BootstrapIdentityFile)) {
        $bootstrapPath = Assert-BootstrapIdentityPath -BootstrapIdentityFile $BootstrapIdentityFile -Target $Target
        Invoke-SshNonInteractiveBootstrap -Target $Target -BootstrapIdentityPath $bootstrapPath -RemoteCommand $remoteCommand
        $method = 'bootstrap-identity'
    }
    else {
        if ($isJsonMode) {
            throw (New-ManagerActionException 'SSH_AUTH_REQUIRED' `
                "SSH key authentication is not ready for $($Target.name). Run bootstrap-key interactively or pass -BootstrapIdentityFile with an authorized existing key." `
                @{ name = [string]$Target.name; targetId = $targetId; identityFile = [string]$identity.IdentityPath })
        }
        $sshPath = Resolve-SystemExecutable -SystemRelativePath 'OpenSSH\ssh.exe' -FallbackCommandName 'ssh.exe'
        $arguments = @(
            '-F', 'none',
            '-p', [string]$Target.sshPort,
            '-i', $identity.IdentityPath,
            '-o', 'BatchMode=no',
            '-o', 'IdentitiesOnly=yes',
            '-o', 'StrictHostKeyChecking=ask',
            '-o', 'ConnectTimeout=8',
            (Get-SshDestination $Target),
            $remoteCommand
        )
        Write-Host ''
        Write-Host 'If SSH asks to trust this host for the first time (yes/no/[fingerprint]), type yes and press Enter first.' -ForegroundColor Cyan
        Write-Host 'Wait for the password prompt before typing or pasting the Linux password (characters stay hidden; use right-click or Shift+Insert if Ctrl+V does not paste).' -ForegroundColor Yellow
        Write-Host 'The password is used only by SSH and is not stored.' -ForegroundColor Yellow
        Invoke-NativeChecked -FilePath $sshPath -ArgumentList $arguments -Description 'Install SSH public key' -Interactive
    }

    if (-not (Test-RemoteConnection $Target -ShowDiagnostics:(-not $isJsonMode))) {
        throw "The public-key install command completed, but batch-mode SSH verification failed for $(Get-SshDestination $Target) using identity '$($identity.IdentityPath)'. Review the SSH error above."
    }
    if (-not $isJsonMode) {
        Write-Host "SSH public key authentication is ready for $($Target.name)."
    }
    if ($PassThru) {
        return [pscustomobject]@{
            TargetId = $targetId
            Name = [string]$Target.name
            IdentityFile = [string]$identity.IdentityPath
            Ready = $true
            AlreadyReady = $false
            Method = $method
        }
    }
}
