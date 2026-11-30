# Linux-side installation, proxy verification, and SSH public-key bootstrap.

function Install-RemoteFiles {
    param($Target)

    $linuxSource = Join-Path $script:RepositoryRoot 'linux'
    if (-not (Test-Path -LiteralPath (Join-Path $linuxSource 'install-linux.sh') -PathType Leaf)) {
        throw "Linux installer files were not found under $linuxSource"
    }

    $safeName = [regex]::Replace($Target.name, '[^A-Za-z0-9._-]', '-')
    $stageNonce = [guid]::NewGuid().ToString('N')
    $remoteStage = "/tmp/clash-ssh-proxy-$safeName-$stageNonce"
    $quotedStage = ConvertTo-ShellLiteral $remoteStage
    Invoke-RemoteCommand $Target "set -eu; test ! -e $quotedStage; mkdir -m 700 $quotedStage" 'Create remote staging directory'

    try {
        $scpPath = Resolve-SystemExecutable -SystemRelativePath 'OpenSSH\scp.exe' -FallbackCommandName 'scp.exe'
        $scpArguments = @(Get-ScpArguments $Target) + @(
            '-r',
            $linuxSource,
            "$(Get-SshDestination $Target):$remoteStage/"
        )
        Invoke-NativeChecked -FilePath $scpPath -ArgumentList $scpArguments -Description 'Upload Linux installer'

        $extra = (@($Target.noProxyExtra) -join ',')
        $installer = "$remoteStage/linux/install-linux.sh"
        $remoteCommand = "bash $(ConvertTo-ShellLiteral $installer) --remote-proxy-port $($Target.remoteProxyPort) --no-proxy-extra $(ConvertTo-ShellLiteral $extra)"
        Invoke-RemoteCommand $Target $remoteCommand 'Install Linux account proxy'
    }
    finally {
        $hadLastExit = Test-Path Variable:\LASTEXITCODE
        $prevLastExit = if ($hadLastExit) { $global:LASTEXITCODE } else { 0 }
        $prevErrorAction = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $sshCleanup = Get-Command ssh.exe -ErrorAction SilentlyContinue
            if ($null -ne $sshCleanup) {
                $cleanupArguments = @(Get-SshArguments $Target) + @(
                    (Get-SshDestination $Target),
                    "test ! -d $quotedStage || rm -r -- $quotedStage"
                )
                & $sshCleanup.Source @cleanupArguments 1> $null 2> $null
            }
        }
        catch {}
        finally {
            $ErrorActionPreference = $prevErrorAction
            if ($hadLastExit) {
                $global:LASTEXITCODE = $prevLastExit
            }
        }
    }
}

function Test-RemoteManagedInstallation {
    param($Target)

    $command = 'test -e "$HOME/.config/clash-ssh-proxy" || test -L "$HOME/.config/clash-ssh-proxy"'
    $exitCode = Invoke-RemoteProbe $Target $command
    if ($exitCode -eq 255) {
        throw "SSH connection was lost while checking the existing Linux installation for $($Target.name)"
    }
    return $exitCode -eq 0
}

function Assert-RemoteProxyPortAvailable {
    param($Target)

    # A successful TCP connection means the requested loopback port is occupied,
    # even when the listener belongs to another account or another controller.
    $probe = "</dev/tcp/127.0.0.1/$($Target.remoteProxyPort)"
    $command = "command -v timeout >/dev/null 2>&1 || exit 3; command -v bash >/dev/null 2>&1 || exit 3; timeout 2 bash -c $(ConvertTo-ShellLiteral $probe) >/dev/null 2>&1; result=`$?; case `$result in 0) exit 98 ;; 1) exit 0 ;; *) exit 3 ;; esac"
    $exitCode = Invoke-RemoteProbe $Target $command
    if ($exitCode -eq 0) { return }
    $details = @{ host = $Target.host; port = $Target.remoteProxyPort }
    if ($exitCode -eq 98) {
        throw (New-ManagerActionException 'REMOTE_PROXY_PORT_IN_USE' `
            "Remote proxy port $($Target.remoteProxyPort) on $($Target.host) is already listening. Choose another remote proxy port before installing. No files or scheduled tasks were changed." $details)
    }
    throw (New-ManagerActionException 'REMOTE_PROXY_PORT_CHECK_FAILED' `
        "Could not check remote proxy port $($Target.remoteProxyPort) on $($Target.host) (SSH probe exit $exitCode). Check SSH connectivity and the availability of Bash and timeout. No files or scheduled tasks were changed." $details)
}

function Invoke-RemoteProxyProbe {
    param($Target)
    # Probe the configured port ourselves, including targets with older runtime
    # files whose check-linux.sh may still honor a health endpoint in NO_PROXY.
    return Invoke-RemoteProbe $Target (Get-RemoteProxyProbeScript $Target)
}

function Get-RemoteProxyProbeScript {
    param($Target)
    $proxyUrl = ConvertTo-ShellLiteral "http://127.0.0.1:$($Target.remoteProxyPort)"
    $command = @'
set -eu
for url in https://www.gstatic.com/generate_204 https://cp.cloudflare.com/generate_204 https://www.google.com/generate_204; do
    if curl -fsS -o /dev/null --connect-timeout 2 --max-time 4 --noproxy '' -x __PROXY_URL__ "$url" 2>/dev/null; then
        exit 0
    fi
done
exit 1
'@.Replace('__PROXY_URL__', $proxyUrl)
    return $command
}

function Test-RemoteProxy {
    param($Target)
    return (Invoke-RemoteProxyProbe $Target) -eq 0
}

function Wait-RemoteProxy {
    param(
        $Target,
        [int]$TimeoutSeconds = 20
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        if (Test-RemoteProxy $Target) {
            return $true
        }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $deadline)
    return $false
}

function Get-RemoteTunnelStateScript {
    param($Target)
    $probe = "</dev/tcp/127.0.0.1/$($Target.remoteProxyPort)"
    return "command -v timeout >/dev/null 2>&1 || exit 3; command -v bash >/dev/null 2>&1 || exit 3; timeout 2 bash -c $(ConvertTo-ShellLiteral $probe) >/dev/null 2>&1; result=`$?; case `$result in 0) exit 98 ;; 1) exit 0 ;; *) exit 3 ;; esac"
}

function Get-RemoteTunnelState {
    param($Target)
    $exitCode = Invoke-RemoteProbe $Target (Get-RemoteTunnelStateScript $Target)
    switch ($exitCode) {
        0 { return 'BLOCKED' }
        98 { return 'LEAK' }
        default { return 'UNKNOWN' }
    }
}
