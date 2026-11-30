# Windows OpenSSH argument construction and generic local/remote probes.

function Resolve-IdentityPath {
    param([string]$Path)
    return Assert-SafeLocalFilePath -Path $Path -Label 'SSH identity path'
}

function Get-SshDestination {
    param($Target)
    $userName = [string]$Target.user
    $hostName = [string]$Target.host
    if ([string]::IsNullOrWhiteSpace($userName) -or
        $userName -match '[\s@\x00-\x1F\x7F]' -or $userName.StartsWith('-')) {
        throw 'SSH user is invalid'
    }
    if ([string]::IsNullOrWhiteSpace($hostName) -or
        $hostName -match '[\s@\x00-\x1F\x7F]' -or $hostName.StartsWith('-')) {
        throw 'SSH host is invalid'
    }
    return "$userName@$hostName"
}

function Get-SshArguments {
    param($Target)
    $identity = Resolve-IdentityPath $Target.identityFile
    return @(
        '-F', 'none',
        '-p', [string]$Target.sshPort,
        '-i', $identity,
        '-o', 'BatchMode=yes',
        '-o', 'IdentitiesOnly=yes',
        '-o', 'StrictHostKeyChecking=yes',
        '-o', 'ConnectTimeout=8'
    )
}

function Get-ScpArguments {
    param($Target)
    $identity = Resolve-IdentityPath $Target.identityFile
    return @(
        '-F', 'none',
        '-P', [string]$Target.sshPort,
        '-i', $identity,
        '-o', 'BatchMode=yes',
        '-o', 'IdentitiesOnly=yes',
        '-o', 'StrictHostKeyChecking=yes',
        '-o', 'ConnectTimeout=8'
    )
}

function Assert-ClientTools {
    foreach ($tool in @('ssh.exe', 'scp.exe')) {
        if ($null -eq (Get-Command $tool -ErrorAction SilentlyContinue)) {
            throw "$tool was not found. Install the Windows OpenSSH Client feature."
        }
    }
}

function Assert-IdentityFile {
    param($Target)
    $identity = Resolve-IdentityPath $Target.identityFile
    if (-not (Test-Path -LiteralPath $identity -PathType Leaf)) {
        throw "SSH identity file not found: $identity"
    }
}

function Invoke-NativeChecked {
    param(
        [string]$FilePath,
        [string[]]$ArgumentList,
        [string]$Description,
        [switch]$Interactive
    )

    $jsonVar = Get-Variable -Name JsonOutput -Scope Script -ErrorAction SilentlyContinue
    $isJsonMode = ($null -ne $jsonVar -and [bool]$jsonVar.Value)
    $hadLastExitCode = Test-Path Variable:\LASTEXITCODE
    $previousLastExitCode = if ($hadLastExitCode) { $global:LASTEXITCODE } else { 0 }
    $previousErrorActionPreference = $ErrorActionPreference
    $exitCode = 0
    $stderrMessages = New-Object 'System.Collections.Generic.List[string]'

    try {
        # Windows PowerShell 5.1 converts redirected native stderr lines (such as
        # sshd login banners or post-quantum KEX warnings) into ErrorRecords that
        # throw NativeCommandError under Stop even when exit code is 0.
        $ErrorActionPreference = 'Continue'
        if ($Interactive) {
            & $FilePath @ArgumentList
        }
        elseif ($isJsonMode) {
            foreach ($record in @(& $FilePath @ArgumentList 2>&1)) {
                if ($record -is [System.Management.Automation.ErrorRecord]) {
                    $line = [string]$record.Exception.Message
                    if (-not [string]::IsNullOrWhiteSpace($line)) {
                        [void]$stderrMessages.Add($line.Trim())
                    }
                }
            }
        }
        else {
            foreach ($record in @(& $FilePath @ArgumentList 2>&1)) {
                if ($record -is [System.Management.Automation.ErrorRecord]) {
                    $line = [string]$record.Exception.Message
                    if (-not [string]::IsNullOrWhiteSpace($line)) {
                        [void]$stderrMessages.Add($line.Trim())
                    }
                }
                else {
                    Write-Output $record
                }
            }
        }
        $exitCode = if (Test-Path Variable:\LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
    }
    finally {
        $ErrorActionPreference = $previousErrorActionPreference
        if ($hadLastExitCode) {
            $global:LASTEXITCODE = $previousLastExitCode
        }
        else {
            $global:LASTEXITCODE = 0
        }
    }

    if ($exitCode -ne 0) {
        $detail = ($stderrMessages -join ' ').Trim()
        if (-not [string]::IsNullOrWhiteSpace($detail)) {
            throw "$Description failed with exit code ${exitCode}: $detail"
        }
        throw "$Description failed with exit code $exitCode"
    }
}

function Invoke-RemoteCommand {
    param(
        $Target,
        [string]$RemoteCommand,
        [string]$Description = 'Remote command'
    )
    $sshPath = Resolve-SystemExecutable -SystemRelativePath 'OpenSSH\ssh.exe' -FallbackCommandName 'ssh.exe'
    $arguments = @(Get-SshArguments $Target) + @((Get-SshDestination $Target), (ConvertTo-RemoteScriptCommand $RemoteCommand))
    Invoke-NativeChecked -FilePath $sshPath -ArgumentList $arguments -Description $Description
}

function Invoke-RemoteProbe {
    param(
        $Target,
        [string]$RemoteCommand,
        [switch]$ShowDiagnostics,
        [switch]$IgnoreUserSshConfig
    )
    $arguments = @(Get-SshArguments $Target) + @((Get-SshDestination $Target), (ConvertTo-RemoteScriptCommand $RemoteCommand))
    $sshCommand = Get-Command ssh.exe -ErrorAction SilentlyContinue
    if ($null -eq $sshCommand) {
        return 255
    }
    $exitCode = 255
    $hadLastExitCode = Test-Path Variable:\LASTEXITCODE
    $previousLastExitCode = if ($hadLastExitCode) { $global:LASTEXITCODE } else { 0 }
    $previousErrorActionPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        if ($ShowDiagnostics) {
            & $sshCommand.Source @arguments 1> $null
        }
        else {
            & $sshCommand.Source @arguments 1> $null 2> $null
        }
        $exitCode = if (Test-Path Variable:\LASTEXITCODE) { [int]$LASTEXITCODE } else { 255 }
    }
    finally {
        $ErrorActionPreference = $previousErrorActionPreference
        if ($hadLastExitCode) {
            $global:LASTEXITCODE = $previousLastExitCode
        }
        else {
            $global:LASTEXITCODE = 0
        }
    }
    return [int]$exitCode
}

function Test-RemoteCommand {
    param(
        $Target,
        [string]$RemoteCommand,
        [switch]$ShowDiagnostics,
        [switch]$IgnoreUserSshConfig
    )
    return (Invoke-RemoteProbe $Target $RemoteCommand -ShowDiagnostics:$ShowDiagnostics -IgnoreUserSshConfig:$IgnoreUserSshConfig) -eq 0
}

function Test-RemoteConnection {
    param($Target, [switch]$ShowDiagnostics)
    return Test-RemoteCommand $Target 'printf REMOTE_OK' -ShowDiagnostics:$ShowDiagnostics -IgnoreUserSshConfig
}

function Test-LocalTcpPort {
    param(
        [string]$HostName,
        [int]$Port,
        [ValidateRange(50, 5000)]
        [int]$TimeoutMilliseconds = 3000
    )
    return Test-LocalTcpEndpoint -HostName $HostName -Port $Port -TimeoutMilliseconds $TimeoutMilliseconds
}

function ConvertTo-ShellLiteral {
    param([string]$Value)
    $singleQuote = [char]39
    $doubleQuote = [char]34
    $escapedSingleQuote = [string]$singleQuote + $doubleQuote + $singleQuote + $doubleQuote + $singleQuote
    return [string]$singleQuote + $Value.Replace([string]$singleQuote, $escapedSingleQuote) + $singleQuote
}

function ConvertTo-RemoteScriptCommand {
    param([string]$ScriptText)

    # Legacy PowerShell native argument passing removes embedded double quotes.
    # Keep every shell expansion and argument intact across the SSH boundary.
    $encodedScript = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($ScriptText.Replace("`r`n", "`n")))
    return "printf %s $(ConvertTo-ShellLiteral $encodedScript) | base64 -d | sh"
}
