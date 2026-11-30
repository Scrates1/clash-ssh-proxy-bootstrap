# Exact Windows OpenSSH invocation construction and managed-process lifecycle.

function Resolve-TunnelSshExecutable {
    return Resolve-SystemExecutable -SystemRelativePath 'OpenSSH\ssh.exe' -FallbackCommandName 'ssh.exe' -RequireTrustedLocation
}

function Get-LauncherRecordedExecutablePath {
    param($Target)

    if ($null -eq $Target -or $null -eq (Get-Command Get-TunnelLauncherPath -ErrorAction SilentlyContinue)) {
        return $null
    }
    try {
        $launcherPath = Get-TunnelLauncherPath $Target
        if ([string]::IsNullOrWhiteSpace($launcherPath) -or -not (Test-Path -LiteralPath $launcherPath -PathType Leaf)) {
            return $null
        }
        $launcherItem = Get-Item -LiteralPath $launcherPath -Force -ErrorAction Stop
        if (($launcherItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            return $null
        }
        $content = Read-Utf8TextFile $launcherPath
        if ($content -match '(?m)^\s*(?:shell\.Run\s+"(?<vbs>(?:""|[^"])*)"\s*,|commandLine\s*=\s*"(?<vbs>(?:""|[^"])*)"\s*$)') {
            $unquotedCommandLine = $Matches['vbs'].Replace('""', '"')
            $tokens = ConvertFrom-WindowsCommandLine $unquotedCommandLine
            if ($tokens.Count -gt 0 -and [IO.Path]::GetFileName($tokens[0]) -ieq 'ssh.exe') {
                return [IO.Path]::GetFullPath($tokens[0])
            }
        }
    }
    catch {}
    return $null
}

function Get-LegacyTunnelExecutables {
    param(
        [string]$PrimaryExecutable,
        $Target
    )

    $candidates = New-Object 'System.Collections.Generic.List[string]'
    [void]$candidates.Add($PrimaryExecutable)
    foreach ($programRoot in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if ([string]::IsNullOrWhiteSpace($programRoot)) { continue }
        foreach ($rel in @('OpenSSH\ssh.exe', 'Git\usr\bin\ssh.exe')) {
            try {
                [void]$candidates.Add([IO.Path]::GetFullPath((Join-Path $programRoot $rel)))
            }
            catch {}
        }
    }
    $recorded = Get-LauncherRecordedExecutablePath $Target
    if (-not [string]::IsNullOrWhiteSpace($recorded)) {
        [void]$candidates.Add($recorded)
    }
    return @($candidates.ToArray() | Select-Object -Unique)
}

function Get-TunnelSshInvocation {
    param(
        $ManagerConfig,
        $Target
    )

    $sshExecutable = Resolve-TunnelSshExecutable
    $identityPath = Resolve-IdentityPath $Target.identityFile
    $destination = Get-SshDestination $Target
    $localEndpoint = Format-HostPort -HostName ([string]$ManagerConfig.proxy.localHost) -Port ([int]$ManagerConfig.proxy.localPort)
    $commonTail = @(
        '-i', $identityPath,
        '-p', [string]$Target.sshPort,
        '-R', "127.0.0.1:$($Target.remoteProxyPort):$localEndpoint",
        '-o', 'ExitOnForwardFailure=yes',
        '-o', 'ServerAliveInterval=30',
        '-o', 'ServerAliveCountMax=3',
        '-o', 'TCPKeepAlive=yes',
        '-o', 'BatchMode=yes',
        '-o', 'IdentitiesOnly=yes',
        '-o', 'StrictHostKeyChecking=yes',
        $destination
    )
    $argumentValues = @('-N', '-T', '-F', 'none') + $commonTail
    $legacyArguments = @('-N', '-T') + $commonTail
    $legacyExecutables = Get-LegacyTunnelExecutables -PrimaryExecutable ([string]$sshExecutable) -Target $Target
    $commandLine = (@(@($sshExecutable) + @($argumentValues)) | ForEach-Object {
        ConvertTo-WindowsArgument ([string]$_)
    }) -join ' '

    return [pscustomobject]@{
        Executable = [string]$sshExecutable
        LegacyExecutables = @($legacyExecutables)
        Arguments = @($argumentValues)
        LegacyArguments = @($legacyArguments)
        CommandLine = $commandLine
    }
}

function ConvertFrom-WindowsCommandLine {
    param([string]$CommandLine)

    $result = New-Object 'System.Collections.Generic.List[string]'
    $length = $CommandLine.Length
    $index = 0
    while ($index -lt $length) {
        while ($index -lt $length -and [char]::IsWhiteSpace($CommandLine[$index])) {
            $index++
        }
        if ($index -ge $length) {
            break
        }

        $builder = New-Object Text.StringBuilder
        $inQuotes = $false
        while ($index -lt $length) {
            if (-not $inQuotes -and [char]::IsWhiteSpace($CommandLine[$index])) {
                break
            }

            $backslashCount = 0
            while ($index -lt $length -and $CommandLine[$index] -eq '\') {
                $backslashCount++
                $index++
            }
            if ($index -lt $length -and $CommandLine[$index] -eq '"') {
                for ($slash = 0; $slash -lt [math]::Floor($backslashCount / 2); $slash++) {
                    [void]$builder.Append('\')
                }
                if (($backslashCount % 2) -eq 1) {
                    [void]$builder.Append('"')
                    $index++
                    continue
                }
                if ($inQuotes -and $index + 1 -lt $length -and $CommandLine[$index + 1] -eq '"') {
                    [void]$builder.Append('"')
                    $index += 2
                    continue
                }
                $inQuotes = -not $inQuotes
                $index++
                continue
            }
            for ($slash = 0; $slash -lt $backslashCount; $slash++) {
                [void]$builder.Append('\')
            }
            if ($index -lt $length) {
                [void]$builder.Append($CommandLine[$index])
                $index++
            }
        }
        [void]$result.Add($builder.ToString())
    }
    return $result.ToArray()
}

function Test-TunnelArgumentSequence {
    param(
        [string[]]$Actual,
        [string[]]$Expected
    )

    if ($Actual.Count -ne $Expected.Count) {
        return $false
    }
    $actualExecutableMatches = [string]::Equals(
        [string]$Actual[0],
        [string]$Expected[0],
        [StringComparison]::OrdinalIgnoreCase
    ) -or [string]::Equals(
        [IO.Path]::GetFileName([string]$Actual[0]),
        [IO.Path]::GetFileName([string]$Expected[0]),
        [StringComparison]::OrdinalIgnoreCase
    )
    if (-not $actualExecutableMatches) {
        return $false
    }
    for ($index = 1; $index -lt $Expected.Count; $index++) {
        $comparison = if ($index -gt 0 -and [string]$Expected[$index - 1] -eq '-i') {
            [StringComparison]::OrdinalIgnoreCase
        }
        else {
            [StringComparison]::Ordinal
        }
        if (-not [string]::Equals([string]$Actual[$index], [string]$Expected[$index], $comparison)) {
            return $false
        }
    }
    return $true
}

function Test-AllowedTunnelExecutable {
    param(
        [AllowNull()][string]$ExecutablePath,
        $Invocation,
        [switch]$AllowLegacyExecutables
    )

    if ([string]::IsNullOrWhiteSpace($ExecutablePath)) {
        return $true
    }
    if ([string]::Equals($ExecutablePath, [string]$Invocation.Executable, [StringComparison]::OrdinalIgnoreCase)) {
        return $true
    }
    if ($AllowLegacyExecutables -and
        $null -ne $Invocation.PSObject.Properties['LegacyExecutables'] -and
        $null -ne $Invocation.LegacyExecutables) {
        foreach ($candidate in @($Invocation.LegacyExecutables)) {
            if ([string]::Equals($ExecutablePath, [string]$candidate, [StringComparison]::OrdinalIgnoreCase)) {
                return $true
            }
        }
    }
    return $false
}

function Test-ManagedTunnelCommandLine {
    param(
        [string]$CommandLine,
        $Invocation,
        [AllowNull()][string]$ExecutablePath
    )

    if ([string]::IsNullOrWhiteSpace($CommandLine)) {
        return $false
    }
    $actual = @(ConvertFrom-WindowsCommandLine $CommandLine)
    $expected = @([string]$Invocation.Executable) + @($Invocation.Arguments | ForEach-Object { [string]$_ })
    if ((Test-AllowedTunnelExecutable -ExecutablePath $ExecutablePath -Invocation $Invocation) -and
        (Test-TunnelArgumentSequence -Actual $actual -Expected $expected)) {
        return $true
    }
    # Match pre-hardening launchers (different OpenSSH/launcher path or pre -F none args) during upgrade.
    if (Test-AllowedTunnelExecutable -ExecutablePath $ExecutablePath -Invocation $Invocation -AllowLegacyExecutables) {
        if (Test-TunnelArgumentSequence -Actual $actual -Expected $expected) {
            return $true
        }
        if ($null -ne $Invocation.PSObject.Properties['LegacyArguments'] -and $null -ne $Invocation.LegacyArguments) {
            $legacyExpected = @([string]$Invocation.Executable) + @($Invocation.LegacyArguments | ForEach-Object { [string]$_ })
            if (Test-TunnelArgumentSequence -Actual $actual -Expected $legacyExpected) {
                return $true
            }
        }
    }
    return $false
}

function Get-ManagedTunnelProcesses {
    param(
        $ManagerConfig,
        $Target
    )

    $invocation = Get-TunnelSshInvocation $ManagerConfig $Target
    return @(Get-CimInstance Win32_Process -Filter "Name='ssh.exe'" -ErrorAction Stop | Where-Object {
        Test-ManagedTunnelCommandLine ([string]$_.CommandLine) $invocation ([string]$_.ExecutablePath)
    })
}

function Wait-ManagedTunnelProcess {
    param(
        $ManagerConfig,
        $Target,
        [int]$TimeoutSeconds = 7,
        [int]$SettleMilliseconds = 450
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $trackedPid = $null
    $trackedStopwatch = $null
    do {
        $processes = @(Get-ManagedTunnelProcesses $ManagerConfig $Target)
        if ($processes.Count -gt 0) {
            if ($SettleMilliseconds -le 0 -or $null -eq $processes[0].PSObject.Properties['ProcessId']) {
                return $true
            }
            $activePids = @($processes | ForEach-Object { [int]$_.ProcessId })
            if ($null -ne $trackedPid -and $activePids -contains $trackedPid) {
                if ($trackedStopwatch.ElapsedMilliseconds -ge $SettleMilliseconds) {
                    return $true
                }
            }
            else {
                $trackedPid = [int]$activePids[0]
                $trackedStopwatch = [Diagnostics.Stopwatch]::StartNew()
            }
        }
        else {
            $trackedPid = $null
            $trackedStopwatch = $null
        }
        Start-Sleep -Milliseconds 100
    } while ((Get-Date) -lt $deadline)

    return $false
}

function Stop-ManagedTunnelProcesses {
    param(
        $ManagerConfig,
        $Target,
        [ValidateRange(1, 60000)]
        [int]$TimeoutMilliseconds = 5000,
        [ValidateRange(0, 5000)]
        [int]$QuietPeriodMilliseconds = 250,
        [ValidateRange(0, 1000)]
        [int]$PollMilliseconds = 50
    )

    $stopwatch = [Diagnostics.Stopwatch]::StartNew()
    $quietStopwatch = $null
    $stoppedAtLeastOne = $false
    do {
        $processes = @(Get-ManagedTunnelProcesses $ManagerConfig $Target)
        if ($processes.Count -eq 0) {
            if (-not $stoppedAtLeastOne) {
                return
            }
            if ($null -eq $quietStopwatch) {
                $quietStopwatch = [Diagnostics.Stopwatch]::StartNew()
            }
            if ($quietStopwatch.ElapsedMilliseconds -ge $QuietPeriodMilliseconds) {
                return
            }
        }
        else {
            $stoppedAtLeastOne = $true
            $quietStopwatch = $null
            $processIds = @($processes | ForEach-Object { [int]$_.ProcessId })
            Stop-Process -Id $processIds -Force -ErrorAction SilentlyContinue
        }
        if ($PollMilliseconds -gt 0) {
            Start-Sleep -Milliseconds $PollMilliseconds
        }
    } while ($stopwatch.ElapsedMilliseconds -lt $TimeoutMilliseconds)

    $remaining = @(Get-ManagedTunnelProcesses $ManagerConfig $Target)
    if ($remaining.Count -gt 0) {
        throw "Unable to stop $($remaining.Count) managed SSH tunnel process(es) for $($Target.name)"
    }
}
