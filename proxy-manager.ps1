[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [Parameter(Position = 0)]
    [ValidateSet('add', 'adopt', 'prepare-ssh', 'bootstrap-key', 'status', 'doctor', 'reconcile', 'enable', 'disable', 'set-autostart', 'update', 'update-all', 'install-all', 'remove', 'validate-config', 'help')]
    [string]$Command = 'help',

    [string]$Name,
    [string]$TargetId,
    [string]$RemoteHost,
    [string]$RemoteUser,
    [int]$SshPort,
    [string]$IdentityFile,
    [string]$BootstrapIdentityFile,
    [string]$LocalProxyHost,
    [int]$LocalProxyPort,
    [int]$RemoteProxyPort,
    [string]$TaskName,
    [AllowEmptyCollection()][AllowEmptyString()][string[]]$NoProxyExtra,
    [ValidateSet('on', 'off')]
    [string]$AutoStart,
    [string]$Config,
    [switch]$Json,
    [switch]$ThrowOnFailure,
    [switch]$SkipRemoteUninstall,
    [switch]$DeleteIdentityFile
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:IsDotSourced = ($MyInvocation.InvocationName -eq '.')
$script:CliParameters = $PSBoundParameters
$script:JsonOutput = [bool]$Json
$script:RepositoryRoot = $PSScriptRoot
$script:Utf8Encoding = New-Object System.Text.UTF8Encoding($false)
$OutputEncoding = $script:Utf8Encoding
try { [Console]::InputEncoding = $script:Utf8Encoding } catch {}
try { [Console]::OutputEncoding = $script:Utf8Encoding } catch {}
$script:TaskSchedulerService = $null
$script:TaskSchedulerRoot = $null

try {
    $commonPath = Join-Path $script:RepositoryRoot 'src/Common.ps1'
    if (-not (Test-Path -LiteralPath $commonPath -PathType Leaf)) {
        throw "Shared module was not found: $commonPath"
    }
    . $commonPath

    $script:ManagerModuleRoot = Join-Path $script:RepositoryRoot 'src/manager'
    foreach ($moduleName in @(
        'Config.ps1', 'Transport.ps1', 'SshBootstrap.ps1', 'TunnelProcess.ps1',
        'Tunnel.ps1', 'Remote.ps1', 'Operations.ps1'
    )) {
        $modulePath = Join-Path $script:ManagerModuleRoot $moduleName
        if (-not (Test-Path -LiteralPath $modulePath -PathType Leaf)) {
            throw "Manager module was not found: $modulePath"
        }
        . $modulePath
    }

    if ($env:OS -ne 'Windows_NT' -and $Command -notin @('validate-config', 'help')) {
        throw 'proxy-manager.ps1 must run on Windows'
    }
    if ($WhatIfPreference -and $Command -notin @('remove', 'validate-config', 'help')) {
        throw (New-ManagerActionException 'WHATIF_NOT_SUPPORTED' "Command '$Command' does not support -WhatIf dry runs." @{ command = $Command })
    }

    $configMutationLock = $null
    try {
        if ($Command -in @(
            'add', 'adopt', 'enable', 'disable', 'set-autostart',
            'update', 'update-all', 'install-all', 'remove'
        )) {
            $configMutationLock = Enter-ConfigMutationLock -Path $Config
        }

        switch ($Command) {
            'help' {
                Show-Help
            }

            'validate-config' {
                $managerConfig = Read-ManagerConfig -Path $Config
                Test-ManagerConfig $managerConfig
                Write-CliResult -CommandName 'validate-config' -Message "Configuration is valid: $Config" -Data ([ordered]@{
                    configPath = $Config
                    targetCount = @($managerConfig.targets).Count
                    autoStart = (Get-ManagerAutoStartSetting $managerConfig)
                })
            }

            'prepare-ssh' {
                $managerConfig = Read-ManagerConfig -Path $Config -AllowMissing
                Update-GlobalProxyFromCli $managerConfig
                $existing = if (-not [string]::IsNullOrWhiteSpace($Name)) { Get-ConfigTarget $managerConfig $Name -AllowMissing } else { $null }
                $target = New-TargetFromCli $managerConfig $existing
                $readiness = Get-SshReadiness $target
                if ($Json) {
                    ConvertTo-Json -InputObject $readiness -Compress
                }
                elseif ($readiness.Ready) {
                    Write-Host "SSH public key authentication is ready for $($target.name)." -ForegroundColor Green
                }
                else {
                    Write-Host "SSH interaction is required once for $($target.name). Run bootstrap-key." -ForegroundColor Yellow
                }
            }

            'bootstrap-key' {
                $managerConfig = Read-ManagerConfig -Path $Config -AllowMissing
                Update-GlobalProxyFromCli $managerConfig
                $existing = if (-not [string]::IsNullOrWhiteSpace($Name)) { Get-ConfigTarget $managerConfig $Name -AllowMissing } else { $null }
                $target = New-TargetFromCli $managerConfig $existing
                $bootstrapResult = Install-PublicKey $target -BootstrapIdentityFile $BootstrapIdentityFile -PassThru
                if ($Json) {
                    Write-CliResult -CommandName 'bootstrap-key' -Message "SSH public key authentication is ready for $($target.name)." -Data $bootstrapResult
                }
            }

            'add' {
                Invoke-AddTargetCommand -ConfigPath $Config
            }

            'adopt' {
                Invoke-AdoptTargetCommand -ConfigPath $Config
            }

            'status' {
                $managerConfig = Read-ManagerConfig -Path $Config -AllowMissing
                Show-Status $managerConfig -TargetName $Name -AsJson:$Json
            }

            'doctor' {
                Invoke-ManagerDoctor -ConfigPath $Config -AsJson:$Json
            }

            'reconcile' {
                Invoke-EnabledTargetReconciliation -ConfigPath $Config
            }

            'enable' {
                Enable-TargetAccess -ConfigPath $Config -TargetName $Name
            }

            'disable' {
                Disable-TargetAccess -ConfigPath $Config -TargetName $Name
            }

            'set-autostart' {
                Set-ManagerAutoStart -ConfigPath $Config -AutoStart $AutoStart
            }

            'update' {
                Invoke-UpdateTargetCommand -ConfigPath $Config
            }

            { $_ -in @('update-all', 'install-all') } {
                Invoke-UpdateAllTargetsCommand -ConfigPath $Config -CommandName $Command
            }

            'remove' {
                $managerConfig = Read-ManagerConfig -Path $Config
                $rawTarget = Get-ConfigTarget $managerConfig $Name
                $target = Resolve-ConfiguredTarget $managerConfig $rawTarget
                $removalDescription = if ($DeleteIdentityFile) {
                    'Remove the Windows task, Linux integration, and dedicated SSH identity'
                }
                else {
                    'Remove the Windows task and Linux shell integration'
                }
                if (($Json -and -not $WhatIfPreference) -or $PSCmdlet.ShouldProcess($target.name, $removalDescription)) {
                    Remove-ManagedTargetInstallation -ConfigPath $Config -ManagerConfig $managerConfig -Target $target `
                        -SkipRemoteUninstall:$SkipRemoteUninstall -DeleteIdentityFile:$DeleteIdentityFile
                }
            }
        }
    }
    finally {
        if ($null -ne $configMutationLock) {
            Exit-ConfigMutationLock $configMutationLock
        }
    }
    if (-not $script:IsDotSourced -and $Command -ne 'doctor') {
        $global:LASTEXITCODE = 0
    }
}
catch {
    if ($Json -and -not $ThrowOnFailure -and -not $script:IsDotSourced) {
        $errException = $_.Exception
        $errCode = if ($errException.Data.Contains('ManagerErrorCode')) { [string]$errException.Data['ManagerErrorCode'] } else { 'COMMAND_FAILED' }
        $errDetails = if ($errException.Data.Contains('ManagerErrorDetails')) { $errException.Data['ManagerErrorDetails'] } else { @{} }
        $errPayload = [ordered]@{
            ok = $false
            command = $Command
            code = $errCode
            error = $errException.Message
            message = $errException.Message
            details = $errDetails
            nextAction = $null
        }
        ConvertTo-Json -InputObject $errPayload -Depth 8 -Compress
        exit 1
    }
    throw
}
