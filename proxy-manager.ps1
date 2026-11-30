[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [Parameter(Position = 0)]
    [ValidateSet('add', 'adopt', 'prepare-ssh', 'bootstrap-key', 'status', 'doctor', 'reconcile', 'enable', 'disable', 'update', 'update-all', 'install-all', 'remove', 'validate-config', 'help')]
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
            'add', 'adopt', 'enable', 'disable',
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
                Write-CliResult -CommandName 'validate-config' -Message "Configuration is valid: $Config" -Data ([ordered]@{ configPath = $Config; targetCount = @($managerConfig.targets).Count })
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
                $managerConfig = Read-ManagerConfig -Path $Config -AllowMissing
                Assert-GlobalProxyOverrideSafe $managerConfig 0 'add'
                Update-GlobalProxyFromCli $managerConfig
                if ($null -ne (Get-ConfigTarget $managerConfig $Name -AllowMissing)) {
                    throw (New-ManagerActionException 'TARGET_ALREADY_EXISTS' "Target '$Name' already exists. Use update instead." @{ name = $Name })
                }
                $target = New-TargetFromCli $managerConfig $null
                $installCompleted = $false
                try {
                    Install-Target $managerConfig $target $null $null
                    $installCompleted = $true
                    Set-ConfigTarget $managerConfig $target
                    Save-ManagerConfig $managerConfig $Config
                }
                catch {
                    if ($installCompleted) {
                        Undo-CompletedTargetInstall $managerConfig $target $null -RemoveRemoteInstallation
                    }
                    throw
                }
                Write-CliResult -CommandName 'add' -Message "Added $($target.name). Configuration saved to $Config" -Data ([ordered]@{ id = $target.id; name = $target.name; task = $target.taskName; identityFile = $target.identityFile; identityManaged = [bool]$target.identityManaged })
            }

            'adopt' {
                Assert-Administrator
                $managerConfig = Read-ManagerConfig -Path $Config -AllowMissing
                Assert-GlobalProxyOverrideSafe $managerConfig 0 'adopt'
                Update-GlobalProxyFromCli $managerConfig
                if ($null -ne (Get-ConfigTarget $managerConfig $Name -AllowMissing)) {
                    throw "Target '$Name' is already managed"
                }
                $target = New-TargetFromCli $managerConfig $null
                Assert-ClientTools
                Assert-IdentityFile $target
                $task = Get-ScheduledTask -TaskName $target.taskName -ErrorAction SilentlyContinue
                if ($null -eq $task) {
                    throw "Scheduled task '$($target.taskName)' does not exist"
                }
                if (-not (Test-TunnelTaskOwnedByTarget $task $target)) {
                    throw "Scheduled task '$($target.taskName)' is not recognized as a clash-ssh-proxy-bootstrap task"
                }
                $target.enabled = $task.State -ne 'Disabled'
                if (-not (Test-RemoteConnection $target)) {
                    throw "SSH verification failed for $(Get-SshDestination $target)"
                }
                if ($target.enabled -and -not (Test-RemoteProxy $target)) {
                    throw "Remote proxy verification failed for $($target.name)"
                }
                Set-ConfigTarget $managerConfig $target
                Save-ManagerConfig $managerConfig $Config
                Write-CliResult -CommandName 'adopt' -Message "Adopted $($target.name). Configuration saved to $Config" -Data ([ordered]@{ id = $target.id; name = $target.name; task = $target.taskName })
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

            'update' {
                $managerConfig = Read-ManagerConfig -Path $Config
                $previousManagerConfig = Copy-ManagerConfig $managerConfig
                Assert-GlobalProxyOverrideSafe $managerConfig 1 'update'
                Update-GlobalProxyFromCli $managerConfig
                $existing = Get-ConfigTarget $managerConfig $Name
                $previousTarget = Resolve-ConfiguredTarget $previousManagerConfig (Get-ConfigTarget $previousManagerConfig $Name)
                $target = New-TargetFromCli $managerConfig $existing
                $installCompleted = $false
                try {
                    Install-Target $managerConfig $target $previousManagerConfig $previousTarget
                    $installCompleted = $true
                    Set-ConfigTarget $managerConfig $target
                    Save-ManagerConfig $managerConfig $Config
                }
                catch {
                    if ($installCompleted) {
                        Undo-CompletedTargetInstall $managerConfig $target $previousTarget -PreviousManagerConfig $previousManagerConfig
                    }
                    throw
                }
                Write-CliResult -CommandName 'update' -Message "Updated $($target.name)." -Data ([ordered]@{ id = $target.id; name = $target.name; task = $target.taskName; identityFile = $target.identityFile; identityManaged = [bool]$target.identityManaged })
            }

            { $_ -in @('update-all', 'install-all') } {
                $managerConfig = Read-ManagerConfig -Path $Config
                $previousManagerConfig = Copy-ManagerConfig $managerConfig
                $proxyOverridden = $PSBoundParameters.ContainsKey('LocalProxyHost') -or $PSBoundParameters.ContainsKey('LocalProxyPort')
                Update-GlobalProxyFromCli $managerConfig
                Test-ManagerConfig $managerConfig
                if (@($managerConfig.targets).Count -eq 0) {
                    if ($proxyOverridden) { Save-ManagerConfig $managerConfig $Config }
                    Write-CliResult -CommandName $Command -Message 'No configured targets to update.' -Data ([ordered]@{ count = 0 })
                    break
                }
                $completedInstalls = New-Object 'System.Collections.Generic.List[object]'
                try {
                    foreach ($rawTarget in @($managerConfig.targets)) {
                        $target = Resolve-ConfiguredTarget $managerConfig $rawTarget
                        $previousTarget = Resolve-ConfiguredTarget $previousManagerConfig (Get-ConfigTarget $previousManagerConfig $target.name)
                        Install-Target $managerConfig $target $previousManagerConfig $previousTarget
                        [void]$completedInstalls.Add([pscustomobject]@{ Target = $target; PreviousTarget = $previousTarget })
                    }
                    Save-ManagerConfig $managerConfig $Config
                }
                catch {
                    for ($idx = $completedInstalls.Count -1; $idx -ge 0; $idx--) {
                        $completedInstall = $completedInstalls[$idx]
                        Undo-CompletedTargetInstall $managerConfig $completedInstall.Target $completedInstall.PreviousTarget -PreviousManagerConfig $previousManagerConfig
                    }
                    throw
                }
                Write-CliResult -CommandName $Command -Message 'All targets were updated.' -Data ([ordered]@{ count = $completedInstalls.Count })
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
