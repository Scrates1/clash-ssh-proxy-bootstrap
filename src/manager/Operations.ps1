# Cross-platform manager operations and status presentation.

function Restore-PreviousTargetState {
    param(
        $PreviousManagerConfig,
        $PreviousTarget,
        [switch]$RestoreRemote,
        [switch]$RestoreLocal
    )

    if ($null -eq $PreviousTarget) {
        return
    }
    if ($RestoreRemote) {
        try {
            Install-RemoteFiles $PreviousTarget
        }
        catch {
            Write-Warning "Unable to restore remote files for '$($PreviousTarget.name)': $($_.Exception.Message)"
        }
    }
    if ($RestoreLocal) {
        try {
            Set-TunnelTaskRegistration `
                -ManagerConfig $PreviousManagerConfig `
                -Target $PreviousTarget `
                -PreviousManagerConfig $PreviousManagerConfig `
                -PreviousTarget $PreviousTarget `
                -ForceOverwrite
        }
        catch {
            Write-Warning "Unable to restore scheduled task '$($PreviousTarget.taskName)' for '$($PreviousTarget.name)': $($_.Exception.Message)"
        }
    }
}

function Install-Target {
    param(
        $ManagerConfig,
        $Target,
        [AllowNull()]$PreviousManagerConfig,
        [AllowNull()]$PreviousTarget
    )

    Assert-TargetConnectionUnchanged $Target $PreviousTarget
    Assert-Administrator
    Assert-TunnelTaskTransitionAvailable $Target $PreviousTarget
    Assert-ClientTools
    Assert-IdentityFile $Target
    if (-not (Test-LocalTcpPort $ManagerConfig.proxy.localHost ([int]$ManagerConfig.proxy.localPort))) {
        throw (New-ManagerActionException 'LOCAL_PROXY_OFFLINE' `
            "Local Clash proxy is not listening on $($ManagerConfig.proxy.localHost):$($ManagerConfig.proxy.localPort)" `
            @{ localProxy = "$($ManagerConfig.proxy.localHost):$($ManagerConfig.proxy.localPort)" })
    }
    if (-not (Test-RemoteConnection $Target)) {
        throw (New-ManagerActionException 'SSH_CONNECT_FAILED' `
            "Unable to connect to $($Target.name) ($(Get-SshDestination $Target)) with its SSH key. Check that the Linux host is online, or run Configure SSH login / bootstrap-key." `
            @{ target = $Target.name; destination = (Get-SshDestination $Target) })
    }
    if ($null -eq $PreviousTarget -and (Test-RemoteManagedInstallation $Target)) {
        throw "Linux account $((Get-SshDestination $Target)) already has clash-ssh-proxy integration. Adopt the existing task or uninstall that integration before adding a new target."
    }
    $reusesRemotePort = $null -ne $PreviousTarget -and
        [string]::Equals($Target.host, $PreviousTarget.host, [StringComparison]::OrdinalIgnoreCase) -and
        $Target.remoteProxyPort -eq $PreviousTarget.remoteProxyPort
    if ($Target.enabled -and -not $reusesRemotePort) {
        Assert-RemoteProxyPortAvailable $Target
    }

    $remoteInstallAttempted = $false
    $localRegistrationAttempted = $false
    $localRegistrationCompleted = $false
    try {
        Write-Step "Installing Linux files on $($Target.name)"
        $remoteInstallAttempted = $true
        Install-RemoteFiles $Target
        Write-Step "Registering scheduled task $($Target.taskName)"
        $localRegistrationAttempted = $true
        Register-TunnelTask $ManagerConfig $Target $PreviousManagerConfig $PreviousTarget
        $localRegistrationCompleted = $true
        if ($Target.enabled) {
            Write-Step "Verifying reverse tunnel for $($Target.name)"
            if (-not (Wait-RemoteProxy $Target)) {
                throw (New-ManagerActionException 'PROXY_VERIFICATION_FAILED' `
                    "Proxy verification failed for $($Target.name) through $($Target.host):$($Target.remoteProxyPort). Check the local Clash proxy, SSH forwarding permissions, and access to the health endpoints." `
                    @{ host = $Target.host; port = $Target.remoteProxyPort; localProxy = "$($ManagerConfig.proxy.localHost):$($ManagerConfig.proxy.localPort)" })
            }
        }
        else {
            Write-Step "Skipping proxy verification because $($Target.name) is disabled"
        }
    }
    catch {
        if ($localRegistrationCompleted) {
            Disable-FailedTunnelInstall `
                $ManagerConfig $Target $PreviousTarget `
                -CurrentTaskRegistered -LauncherWritten
        }
        if ($null -eq $PreviousTarget) {
            if ($remoteInstallAttempted) {
                Remove-NewRemoteInstallationAfterFailure $Target
            }
        }
        else {
            $restoreConfig = if ($null -ne $PreviousManagerConfig) { $PreviousManagerConfig } else { $ManagerConfig }
            Restore-PreviousTargetState `
                -PreviousManagerConfig $restoreConfig `
                -PreviousTarget $PreviousTarget `
                -RestoreRemote:$remoteInstallAttempted `
                -RestoreLocal:$localRegistrationAttempted
        }
        throw
    }
}

function Test-JsonOutputMode {
    $jsonVar = Get-Variable -Name JsonOutput -Scope Script -ErrorAction SilentlyContinue
    return ($null -ne $jsonVar -and [bool]$jsonVar.Value)
}

function Write-CliResult {
    param(
        [string]$CommandName,
        [string]$Message,
        $Data = $null,
        [string]$Code = 'OK',
        [bool]$Ok = $true,
        [AllowNull()][string]$NextAction = $null,
        [string]$ForegroundColor = 'Green'
    )

    if (Test-JsonOutputMode) {
        $payload = [ordered]@{
            ok = $Ok
            command = $CommandName
            code = $Code
            message = $Message
            data = $Data
            nextAction = $NextAction
        }
        ConvertTo-Json -InputObject $payload -Depth 8 -Compress
        return
    }
    Write-Host $Message -ForegroundColor $ForegroundColor
}

function Invoke-AddTargetCommand {
    param([string]$ConfigPath)

    $managerConfig = Read-ManagerConfig -Path $ConfigPath -AllowMissing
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
        Save-ManagerConfig $managerConfig $ConfigPath
    }
    catch {
        if ($installCompleted) {
            Undo-CompletedTargetInstall $managerConfig $target $null -RemoveRemoteInstallation
        }
        throw
    }
    Write-CliResult -CommandName 'add' -Message "Added $($target.name). Configuration saved to $ConfigPath" -Data ([ordered]@{
        id = $target.id
        name = $target.name
        task = $target.taskName
        identityFile = $target.identityFile
        identityManaged = [bool]$target.identityManaged
    })
}

function Invoke-AdoptTargetCommand {
    param([string]$ConfigPath)

    Assert-Administrator
    $managerConfig = Read-ManagerConfig -Path $ConfigPath -AllowMissing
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
    Save-ManagerConfig $managerConfig $ConfigPath
    Write-CliResult -CommandName 'adopt' -Message "Adopted $($target.name). Configuration saved to $ConfigPath" -Data ([ordered]@{
        id = $target.id
        name = $target.name
        task = $target.taskName
    })
}

function Invoke-UpdateTargetCommand {
    param([string]$ConfigPath)

    $managerConfig = Read-ManagerConfig -Path $ConfigPath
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
        Save-ManagerConfig $managerConfig $ConfigPath
    }
    catch {
        if ($installCompleted) {
            Undo-CompletedTargetInstall $managerConfig $target $previousTarget -PreviousManagerConfig $previousManagerConfig
        }
        throw
    }
    Write-CliResult -CommandName 'update' -Message "Updated $($target.name)." -Data ([ordered]@{
        id = $target.id
        name = $target.name
        task = $target.taskName
        identityFile = $target.identityFile
        identityManaged = [bool]$target.identityManaged
    })
}

function Invoke-UpdateAllTargetsCommand {
    param(
        [string]$ConfigPath,
        [string]$CommandName = 'update-all'
    )

    $managerConfig = Read-ManagerConfig -Path $ConfigPath
    $previousManagerConfig = Copy-ManagerConfig $managerConfig
    $proxyOverridden = $script:CliParameters.ContainsKey('LocalProxyHost') -or $script:CliParameters.ContainsKey('LocalProxyPort')
    Update-GlobalProxyFromCli $managerConfig
    Test-ManagerConfig $managerConfig
    if (@($managerConfig.targets).Count -eq 0) {
        if ($proxyOverridden) { Save-ManagerConfig $managerConfig $ConfigPath }
        Write-CliResult -CommandName $CommandName -Message 'No configured targets to update.' -Data ([ordered]@{ count = 0 })
        return
    }
    $completedInstalls = New-Object 'System.Collections.Generic.List[object]'
    try {
        foreach ($rawTarget in @($managerConfig.targets)) {
            $target = Resolve-ConfiguredTarget $managerConfig $rawTarget
            $previousTarget = Resolve-ConfiguredTarget $previousManagerConfig (Get-ConfigTarget $previousManagerConfig $target.name)
            Install-Target $managerConfig $target $previousManagerConfig $previousTarget
            [void]$completedInstalls.Add([pscustomobject]@{ Target = $target; PreviousTarget = $previousTarget })
        }
        Save-ManagerConfig $managerConfig $ConfigPath
    }
    catch {
        for ($idx = $completedInstalls.Count - 1; $idx -ge 0; $idx--) {
            $completedInstall = $completedInstalls[$idx]
            Undo-CompletedTargetInstall $managerConfig $completedInstall.Target $completedInstall.PreviousTarget -PreviousManagerConfig $previousManagerConfig
        }
        throw
    }
    Write-CliResult -CommandName $CommandName -Message 'All targets were updated.' -Data ([ordered]@{ count = $completedInstalls.Count })
}

function Set-ManagerAutoStart {
    param(
        [string]$ConfigPath,
        [string]$AutoStart
    )

    Assert-Administrator
    if ([string]::IsNullOrWhiteSpace($AutoStart) -or $AutoStart -notin @('on', 'off')) {
        throw (New-ManagerActionException 'INVALID_REQUEST' "Parameter -AutoStart must be 'on' or 'off'." @{ autoStart = $AutoStart })
    }
    $desiredAutoStart = ($AutoStart -eq 'on')

    $managerConfig = Read-ManagerConfig -Path $ConfigPath -AllowMissing
    $updatedTasks = New-Object 'System.Collections.Generic.List[string]'
    $missingTasks = New-Object 'System.Collections.Generic.List[string]'
    $skippedUnownedTasks = New-Object 'System.Collections.Generic.List[string]'
    $rollbackEntries = New-Object 'System.Collections.Generic.List[object]'

    try {
        foreach ($rawTarget in @($managerConfig.targets)) {
            $target = Resolve-ConfiguredTarget $managerConfig $rawTarget
            $task = Get-RegisteredTaskFast $target.taskName
            if ($null -eq $task) {
                [void]$missingTasks.Add([string]$target.taskName)
                continue
            }
            if (-not (Test-RegisteredTunnelTaskOwnedByTarget $task $target)) {
                [void]$skippedUnownedTasks.Add([string]$target.taskName)
                continue
            }
            $syncResult = Sync-RegisteredTaskLogonTrigger -RegisteredTask $task -TaskName $target.taskName -AutoStart $desiredAutoStart
            if ($syncResult.Changed) {
                [void]$rollbackEntries.Add([pscustomobject]@{
                    TaskName = [string]$target.taskName
                    PreviousStates = @($syncResult.PreviousStates)
                    CreatedTrigger = [bool]$syncResult.CreatedTrigger
                })
                [void]$updatedTasks.Add([string]$target.taskName)
            }
        }

        Set-ManagerAutoStartSetting -ManagerConfig $managerConfig -Enabled $desiredAutoStart
        Save-ManagerConfig $managerConfig $ConfigPath
    }
    catch {
        for ($idx = $rollbackEntries.Count - 1; $idx -ge 0; $idx--) {
            $entry = $rollbackEntries[$idx]
            try {
                Restore-RegisteredTaskLogonTrigger `
                    -TaskName $entry.TaskName `
                    -PreviousStates $entry.PreviousStates `
                    -CreatedTrigger:([bool]$entry.CreatedTrigger)
            }
            catch {
                Write-Warning "Unable to roll back logon trigger for task '$($entry.TaskName)': $($_.Exception.Message)"
            }
        }
        throw
    }

    $statusText = if ($desiredAutoStart) { 'Enabled' } else { 'Disabled' }
    Write-CliResult -CommandName 'set-autostart' `
        -Message "$statusText start on Windows sign-in for background tunnels." `
        -Data ([ordered]@{
            autoStart = $desiredAutoStart
            updatedTasks = $updatedTasks.ToArray()
            missingTasks = $missingTasks.ToArray()
            skippedUnownedTasks = $skippedUnownedTasks.ToArray()
        })
}

function Enable-TargetAccess {
    param(
        [string]$ConfigPath,
        [string]$TargetName
    )

    $managerConfig = Read-ManagerConfig -Path $ConfigPath
    $rawTarget = Get-ConfigTarget $managerConfig $TargetName
    $target = Resolve-ConfiguredTarget $managerConfig $rawTarget
    $wasEnabled = $target.enabled
    Start-TunnelTask $managerConfig $target
    try {
        $target.enabled = $true
        Set-ConfigTarget $managerConfig $target
        Save-ManagerConfig $managerConfig $ConfigPath
    }
    catch {
        if (-not $wasEnabled) {
            Stop-TunnelTask $managerConfig $target -Disable
        }
        throw
    }
    Write-CliResult -CommandName 'enable' `
        -Message "Enabled and started $($target.name). End-to-end health verification is pending." `
        -Data ([ordered]@{ id = $target.id; name = $target.name; enabled = $true; task = $target.taskName })
}

function Disable-TargetAccess {
    param(
        [string]$ConfigPath,
        [string]$TargetName
    )

    $managerConfig = Read-ManagerConfig -Path $ConfigPath
    $rawTarget = Get-ConfigTarget $managerConfig $TargetName
    $target = Resolve-ConfiguredTarget $managerConfig $rawTarget
    Stop-TunnelTask $managerConfig $target -Disable -AllowMissing
    $target.enabled = $false
    Set-ConfigTarget $managerConfig $target
    Save-ManagerConfig $managerConfig $ConfigPath
    Write-CliResult -CommandName 'disable' `
        -Message "Disabled $($target.name) locally. Remote proxy closure verification is pending." `
        -Data ([ordered]@{ id = $target.id; name = $target.name; enabled = $false; task = $target.taskName })
}

function Remove-NewRemoteInstallationAfterFailure {
    param($Target)

    try {
        $remoteCommand = 'set -eu; if [ -x "$HOME/.config/clash-ssh-proxy/uninstall-linux.sh" ]; then "$HOME/.config/clash-ssh-proxy/uninstall-linux.sh"; fi'
        Invoke-RemoteCommand $Target $remoteCommand 'Roll back failed Linux installation' | Out-Null
    }
    catch {
        Write-Warning "Unable to roll back Linux files for '$($Target.name)': $($_.Exception.Message)"
    }
}

function Remove-TargetRemoteArtifacts {
    param(
        $Target,
        [bool]$RemoveAuthorizedKey = $true
    )

    Assert-ClientTools
    $shouldRemoveKey = if ($PSBoundParameters.ContainsKey('RemoveAuthorizedKey')) {
        $RemoveAuthorizedKey
    }
    elseif ($null -ne $Target.PSObject.Properties['identityManaged']) {
        [bool]$Target.identityManaged
    }
    else {
        $true
    }

    if (-not $shouldRemoveKey) {
        $uninstallOnlyCommand = @'
set -eu
if [ -x "$HOME/.config/clash-ssh-proxy/uninstall-linux.sh" ]; then
    "$HOME/.config/clash-ssh-proxy/uninstall-linux.sh" --purge
fi
echo "Removed clash-ssh-proxy remote integration (external SSH key preserved)"
'@
        Invoke-RemoteCommand $Target $uninstallOnlyCommand 'Remove Linux integration'
        return
    }

    $identity = Get-SshPublicKeyForCleanup $Target
    $encodedKey = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($identity))
    $encodedKeyLiteral = ConvertTo-ShellLiteral $encodedKey
    $remoteCommand = @'
set -eu
umask 077
if [ -x "$HOME/.config/clash-ssh-proxy/uninstall-linux.sh" ]; then
    "$HOME/.config/clash-ssh-proxy/uninstall-linux.sh" --purge
fi
authorized_keys="$HOME/.ssh/authorized_keys"
if [ -L "$authorized_keys" ]; then
    echo "Refusing to edit a symbolic-link authorized_keys file" >&2
    exit 1
fi
if [ -e "$authorized_keys" ] && [ ! -f "$authorized_keys" ]; then
    echo "authorized_keys is not a regular file" >&2
    exit 1
fi
if [ -f "$authorized_keys" ]; then
    key="$(printf %s __ENCODED_KEY__ | base64 -d)"
    key_type="$(printf '%s\n' "$key" | awk '{print $1}')"
    key_data="$(printf '%s\n' "$key" | awk '{print $2}')"
    temporary="$(mktemp "$authorized_keys.clash-ssh-proxy.XXXXXX")"
    trap 'rm -f -- "$temporary"' EXIT
    awk -v key_type="$key_type" -v key_data="$key_data" '
        {
            for (i = 1; i < NF; i++) {
                if ($i == key_type && $(i + 1) == key_data) next
            }
            print
        }
    ' "$authorized_keys" > "$temporary"
    chmod 600 "$temporary"
    mv -f -- "$temporary" "$authorized_keys"
    trap - EXIT
fi
echo "Removed clash-ssh-proxy remote integration and SSH public key"
'@.Replace('__ENCODED_KEY__', $encodedKeyLiteral)
    Invoke-RemoteCommand $Target $remoteCommand 'Remove Linux integration and SSH public key'
}

function Remove-ManagedTargetInstallation {
    param(
        [string]$ConfigPath,
        $ManagerConfig,
        $Target,
        [switch]$SkipRemoteUninstall,
        [switch]$DeleteIdentityFile
    )

    if ($DeleteIdentityFile) {
        Assert-ManagedIdentityDeletable $Target
    }
    Assert-Administrator
    Assert-TunnelTaskTransitionAvailable $Target $Target

    Stop-TunnelTask $ManagerConfig $Target -Disable -AllowMissing
    if (-not $SkipRemoteUninstall) {
        if ([bool]$Target.enabled) {
            $Target.enabled = $false
            Set-ConfigTarget $ManagerConfig $Target
            Save-ManagerConfig $ManagerConfig $ConfigPath
        }
        Remove-TargetRemoteArtifacts $Target -RemoveAuthorizedKey:([bool]$Target.identityManaged)
    }

    try {
        Remove-TunnelTaskRegistration $Target.taskName
        Remove-TunnelLauncher $Target
        $ManagerConfig.targets = @($ManagerConfig.targets | Where-Object { $_.name -ne $Target.name })
        Save-ManagerConfig $ManagerConfig $ConfigPath
    }
    catch {
        if (-not $SkipRemoteUninstall) {
            throw "Remote integration was removed for '$($Target.name)', but local cleanup failed: $($_.Exception.Message). Re-run remove with -SkipRemoteUninstall to finish local cleanup."
        }
        throw
    }

    $identityDeleted = $false
    if ($DeleteIdentityFile) {
        try {
            Remove-ManagedSshIdentity $Target
            $identityDeleted = $true
        }
        catch {
            Write-Warning "Target '$($Target.name)' was removed, but deleting its local key file failed: $($_.Exception.Message)"
        }
    }
    $keyMessage = if ($identityDeleted) { ' Dedicated SSH identity removed.' } else { '' }
    Write-CliResult -CommandName 'remove' `
        -Message "Removed $($Target.name).$keyMessage" `
        -Data ([ordered]@{ id = $Target.id; name = $Target.name; identityDeleted = $identityDeleted; skippedRemoteUninstall = [bool]$SkipRemoteUninstall })
}

function Undo-CompletedTargetInstall {
    param(
        $ManagerConfig,
        $Target,
        [AllowNull()]$PreviousTarget,
        [AllowNull()]$PreviousManagerConfig = $null,
        [switch]$RemoveRemoteInstallation
    )

    Disable-FailedTunnelInstall `
        $ManagerConfig $Target $PreviousTarget `
        -CurrentTaskRegistered -LauncherWritten
    if ($RemoveRemoteInstallation) {
        Remove-NewRemoteInstallationAfterFailure $Target
    }
    elseif ($null -ne $PreviousTarget) {
        $restoreConfig = if ($null -ne $PreviousManagerConfig) { $PreviousManagerConfig } else { $ManagerConfig }
        Restore-PreviousTargetState `
            -PreviousManagerConfig $restoreConfig `
            -PreviousTarget $PreviousTarget `
            -RestoreRemote `
            -RestoreLocal
    }
}

function Wait-LocalProxyForReconciliation {
    param(
        $ManagerConfig,
        [ValidateRange(1, 120)]
        [int]$AttemptLimit = 15,
        [ValidateRange(0, 10000)]
        [int]$DelayMilliseconds = 2000,
        [ValidateRange(50, 5000)]
        [int]$ConnectTimeoutMilliseconds = 100
    )

    for ($attempt = 1; $attempt -le $AttemptLimit; $attempt++) {
        if (Test-LocalTcpPort `
            ([string]$ManagerConfig.proxy.localHost) `
            ([int]$ManagerConfig.proxy.localPort) `
            $ConnectTimeoutMilliseconds) {
            return $true
        }
        if ($attempt -lt $AttemptLimit -and $DelayMilliseconds -gt 0) {
            Start-Sleep -Milliseconds $DelayMilliseconds
        }
    }

    return $false
}

function Invoke-EnabledTargetReconciliation {
    param(
        [string]$ConfigPath,
        [ValidateRange(1, 120)]
        [int]$AttemptLimit = 15,
        [ValidateRange(0, 10000)]
        [int]$DelayMilliseconds = 2000,
        [ValidateRange(50, 5000)]
        [int]$ConnectTimeoutMilliseconds = 100
    )

    $initialConfig = Read-ManagerConfig -Path $ConfigPath -AllowMissing
    $resolvedTargets = @($initialConfig.targets | ForEach-Object { Resolve-ConfiguredTarget $initialConfig $_ })
    $targetNames = @($resolvedTargets | Where-Object { [bool]$_.enabled } | ForEach-Object { [string]$_.name })
    $desiredInitialAutoStart = Get-ManagerAutoStartSetting $initialConfig
    $driftedDisabledNames = New-Object 'System.Collections.Generic.List[string]'
    foreach ($disabledTarget in @($resolvedTargets | Where-Object { -not [bool]$_.enabled })) {
        $probeTask = Get-RegisteredTaskFast $disabledTarget.taskName
        if ((Test-RegisteredTaskHasDefinition $probeTask) -and
            (Test-RegisteredTunnelTaskOwnedByTarget $probeTask $disabledTarget)) {
            $probeInfo = Get-RegisteredTaskLogonTriggerInfo $probeTask
            if (-not (Test-LogonTriggerInfoSynced -TriggerInfo $probeInfo -DesiredAutoStart $desiredInitialAutoStart)) {
                [void]$driftedDisabledNames.Add([string]$disabledTarget.name)
            }
        }
    }

    if ($targetNames.Count -eq 0 -and $driftedDisabledNames.Count -eq 0) {
        Write-CliResult -CommandName 'reconcile' -Message 'No enabled targets need reconciliation.' -Data ([ordered]@{
            recovered = @()
            syncedTriggers = @()
            count = 0
        })
        return
    }

    if ($targetNames.Count -gt 0 -and -not (Wait-LocalProxyForReconciliation `
        $initialConfig $AttemptLimit $DelayMilliseconds $ConnectTimeoutMilliseconds)) {
        throw "Local proxy did not become ready after $AttemptLimit checks"
    }

    $recoveredTargets = New-Object 'System.Collections.Generic.List[string]'
    $syncedTriggers = New-Object 'System.Collections.Generic.List[string]'

    foreach ($targetName in $targetNames) {
        $targetLock = Enter-ConfigMutationLock -Path $ConfigPath
        try {
            $currentConfig = Read-ManagerConfig -Path $ConfigPath -AllowMissing
            $rawTarget = Get-ConfigTarget $currentConfig $targetName -AllowMissing
            if ($null -eq $rawTarget) {
                if (-not (Test-JsonOutputMode)) { Write-Host "Skipped $targetName because it was removed while reconciliation was waiting." }
                continue
            }

            $target = Resolve-ConfiguredTarget $currentConfig $rawTarget
            if (-not [bool]$target.enabled) {
                if (-not (Test-JsonOutputMode)) { Write-Host "Skipped $targetName because it is no longer enabled." }
                continue
            }

            try {
                $task = Get-RegisteredTaskFast $target.taskName
                $desiredAutoStart = Get-ManagerAutoStartSetting $currentConfig
                if ((Test-RegisteredTaskHasDefinition $task) -and
                    (Test-RegisteredTunnelTaskOwnedByTarget $task $target)) {
                    $triggerInfo = Get-RegisteredTaskLogonTriggerInfo $task
                    if (-not (Test-LogonTriggerInfoSynced -TriggerInfo $triggerInfo -DesiredAutoStart $desiredAutoStart)) {
                        Assert-Administrator
                        $syncRes = Sync-RegisteredTaskLogonTrigger -RegisteredTask $task -TaskName $target.taskName -AutoStart $desiredAutoStart
                        if ($syncRes.Changed) {
                            [void]$syncedTriggers.Add([string]$target.taskName)
                            $refreshedTask = Get-RegisteredTaskFast $target.taskName
                            if ($null -ne $refreshedTask) { $task = $refreshedTask }
                        }
                    }
                }
                $taskState = Get-RegisteredTaskStateFast $task
                switch ($taskState) {
                    { $_ -in @('Running', 'Queued') } {
                        if (-not (Test-JsonOutputMode)) { Write-Host "$targetName is already $($taskState.ToLowerInvariant())." }
                    }
                    'Missing' {
                        Write-Warning "Scheduled task '$($target.taskName)' is missing. Use update to recreate it."
                    }
                    { $_ -in @('Ready', 'Disabled') } {
                        [void](Start-TunnelTask $currentConfig $target)
                        [void]$recoveredTargets.Add($targetName)
                        if (-not (Test-JsonOutputMode)) { Write-Host "Recovered $targetName from task state $taskState." }
                    }
                    default {
                        Write-Warning "Scheduled task '$($target.taskName)' has unsupported state '$taskState'."
                    }
                }
            }
            catch {
                Write-Warning "Unable to reconcile ${targetName}: $($_.Exception.Message)"
            }
        }
        finally {
            Exit-ConfigMutationLock $targetLock
        }
    }

    foreach ($disabledName in $driftedDisabledNames) {
        $targetLock = Enter-ConfigMutationLock -Path $ConfigPath
        try {
            $currentConfig = Read-ManagerConfig -Path $ConfigPath -AllowMissing
            $rawTarget = Get-ConfigTarget $currentConfig $disabledName -AllowMissing
            if ($null -eq $rawTarget) { continue }
            $target = Resolve-ConfiguredTarget $currentConfig $rawTarget
            $desiredAutoStart = Get-ManagerAutoStartSetting $currentConfig
            try {
                $task = Get-RegisteredTaskFast $target.taskName
                if ((Test-RegisteredTaskHasDefinition $task) -and
                    (Test-RegisteredTunnelTaskOwnedByTarget $task $target)) {
                    $triggerInfo = Get-RegisteredTaskLogonTriggerInfo $task
                    if (-not (Test-LogonTriggerInfoSynced -TriggerInfo $triggerInfo -DesiredAutoStart $desiredAutoStart)) {
                        Assert-Administrator
                        $syncRes = Sync-RegisteredTaskLogonTrigger -RegisteredTask $task -TaskName $target.taskName -AutoStart $desiredAutoStart
                        if ($syncRes.Changed) {
                            [void]$syncedTriggers.Add([string]$target.taskName)
                        }
                    }
                }
            }
            catch {
                Write-Warning "Unable to sync logon trigger for ${disabledName}: $($_.Exception.Message)"
            }
        }
        finally {
            Exit-ConfigMutationLock $targetLock
        }
    }

    if (Test-JsonOutputMode) {
        Write-CliResult -CommandName 'reconcile' `
            -Message "Reconciled $($recoveredTargets.Count) target(s)." `
            -Data ([ordered]@{
                recovered = $recoveredTargets.ToArray()
                syncedTriggers = $syncedTriggers.ToArray()
                count = $recoveredTargets.Count
            })
    }
}

function Start-SshProbeProcess {
    param(
        [string]$SshExecutable,
        $Target,
        [string]$RemoteScript
    )

    $arguments = @(Get-SshArguments $Target) + @((Get-SshDestination $Target), (ConvertTo-RemoteScriptCommand $RemoteScript))
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $SshExecutable
    $startInfo.Arguments = ($arguments | ForEach-Object { ConvertTo-WindowsArgument ([string]$_) }) -join ' '
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $startInfo
    if (-not $process.Start()) {
        $process.Dispose()
        throw "Unable to launch ssh.exe probe for $($Target.name)"
    }
    $process.StandardInput.Close()
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    return [pscustomobject]@{
        Process = $process
        StdoutTask = $stdoutTask
        StderrTask = $stderrTask
    }
}

function Test-StandardProbeFunctionsUnmocked {
    foreach ($fnName in @('Invoke-RemoteProxyProbe', 'Get-RemoteTunnelState', 'Test-RemoteConnection', 'Invoke-RemoteProbe')) {
        $cmd = Get-Command $fnName -ErrorAction SilentlyContinue
        if ($null -eq $cmd -or $cmd.CommandType -ne [System.Management.Automation.CommandTypes]::Function) {
            return $false
        }
        if ([string]::IsNullOrWhiteSpace($cmd.ScriptBlock.File)) {
            return $false
        }
    }
    return $true
}

function Get-TargetStatus {
    param(
        $ManagerConfig,
        [string]$TargetName,
        [ValidateRange(1, 16)]
        [int]$MaxParallel = 5
    )

    $rawTargets = @($ManagerConfig.targets)
    if (-not [string]::IsNullOrWhiteSpace($TargetName)) {
        $rawTargets = @(Get-ConfigTarget $ManagerConfig $TargetName)
    }
    if ($rawTargets.Count -eq 0) {
        return @()
    }

    $sshCommand = Get-Command ssh.exe -ErrorAction SilentlyContinue
    $useParallel = ($rawTargets.Count -ge 2) -and ($MaxParallel -gt 1) -and ($null -ne $sshCommand) -and (Test-StandardProbeFunctionsUnmocked)

    if (-not $useParallel) {
        $results = foreach ($rawTarget in $rawTargets) {
            $statusTimer = [Diagnostics.Stopwatch]::StartNew()
            $target = Resolve-ConfiguredTarget $ManagerConfig $rawTarget
            $task = Get-RegisteredTaskFast $target.taskName
            $taskState = Get-RegisteredTaskStateFast $task
            $sshOk = $false
            $proxyOk = $false
            $proxyStatus = if ($target.enabled) { 'FAIL' } else { 'UNKNOWN' }
            try {
                Assert-IdentityFile $target
                if (-not $target.enabled) {
                    $proxyStatus = Get-RemoteTunnelState $target
                    $sshOk = $proxyStatus -ne 'UNKNOWN'
                }
                elseif ($taskState -eq 'Running') {
                    $proxyExitCode = Invoke-RemoteProxyProbe $target
                    $sshOk = $proxyExitCode -ne 255
                    $proxyOk = $proxyExitCode -eq 0
                    $proxyStatus = if ($proxyOk) { 'OK' } else { 'FAIL' }
                }
                else {
                    $sshOk = Test-RemoteConnection $target
                }
            }
            catch {
                $sshOk = $false
                $proxyOk = $false
            }
            finally {
                $statusTimer.Stop()
            }

            [pscustomobject]@{
                Id = $target.id
                Name = $target.name
                Destination = Get-SshDestination $target
                Task = $target.taskName
                TaskState = $taskState
                Enabled = [bool]$target.enabled
                SSH = if ($sshOk) { 'OK' } else { 'FAIL' }
                Proxy = $proxyStatus
                RemotePort = $target.remoteProxyPort
                IdentityManaged = [bool]$target.identityManaged
                DurationMs = [math]::Round($statusTimer.Elapsed.TotalMilliseconds)
                CheckedAt = (Get-Date).ToUniversalTime().ToString('o')
            }
        }
        return @($results)
    }

    $entries = New-Object 'System.Collections.Generic.List[object]'
    foreach ($rawTarget in $rawTargets) {
        $target = Resolve-ConfiguredTarget $ManagerConfig $rawTarget
        $task = Get-RegisteredTaskFast $target.taskName
        $taskState = Get-RegisteredTaskStateFast $task
        $identityOk = $false
        try {
            Assert-IdentityFile $target
            $identityOk = $true
        }
        catch {
            $identityOk = $false
        }
        $probeKind = if (-not $identityOk) {
            'none'
        }
        elseif (-not $target.enabled) {
            'disabled-state'
        }
        elseif ($taskState -eq 'Running') {
            'proxy-health'
        }
        else {
            'ssh-only'
        }
        $remoteScript = switch ($probeKind) {
            'disabled-state' { Get-RemoteTunnelStateScript $target }
            'proxy-health' { Get-RemoteProxyProbeScript $target }
            'ssh-only' { 'printf REMOTE_OK' }
            default { '' }
        }
        [void]$entries.Add([pscustomobject]@{
            Target = $target
            TaskState = $taskState
            ProbeKind = $probeKind
            RemoteScript = $remoteScript
            Timer = $null
            Handle = $null
            ExitCode = 255
            CompletedAt = ''
            DurationMs = 0
        })
    }

    $queueIndex = 0
    $running = New-Object 'System.Collections.Generic.List[object]'
    try {
        while ($queueIndex -lt $entries.Count -or $running.Count -gt 0) {
            while ($queueIndex -lt $entries.Count -and $running.Count -lt $MaxParallel) {
                $item = $entries[$queueIndex]
                $queueIndex++
                $item.Timer = [Diagnostics.Stopwatch]::StartNew()
                if ($item.ProbeKind -eq 'none') {
                    $item.Timer.Stop()
                    $item.DurationMs = [math]::Round($item.Timer.Elapsed.TotalMilliseconds)
                    $item.CompletedAt = (Get-Date).ToUniversalTime().ToString('o')
                    continue
                }
                try {
                    $item.Handle = Start-SshProbeProcess -SshExecutable $sshCommand.Source -Target $item.Target -RemoteScript $item.RemoteScript
                    [void]$running.Add($item)
                }
                catch {
                    $item.Timer.Stop()
                    $item.ExitCode = 255
                    $item.DurationMs = [math]::Round($item.Timer.Elapsed.TotalMilliseconds)
                    $item.CompletedAt = (Get-Date).ToUniversalTime().ToString('o')
                }
            }

            for ($idx = $running.Count - 1; $idx -ge 0; $idx--) {
                $activeItem = $running[$idx]
                $proc = $activeItem.Handle.Process
                if ($proc.HasExited -or $activeItem.Timer.ElapsedMilliseconds -ge 25000) {
                    if (-not $proc.HasExited) {
                        try { $proc.Kill() } catch {}
                        [void]$proc.WaitForExit(1000)
                        $activeItem.ExitCode = 255
                    }
                    else {
                        [void]$activeItem.Handle.StdoutTask.Wait(500)
                        [void]$activeItem.Handle.StderrTask.Wait(500)
                        $activeItem.ExitCode = [int]$proc.ExitCode
                    }
                    $proc.Dispose()
                    $activeItem.Handle = $null
                    $activeItem.Timer.Stop()
                    $activeItem.DurationMs = [math]::Round($activeItem.Timer.Elapsed.TotalMilliseconds)
                    $activeItem.CompletedAt = (Get-Date).ToUniversalTime().ToString('o')
                    $running.RemoveAt($idx)
                }
            }
            if ($running.Count -gt 0) {
                Start-Sleep -Milliseconds 30
            }
        }
    }
    finally {
        foreach ($activeItem in $running) {
            if ($null -ne $activeItem.Handle -and $null -ne $activeItem.Handle.Process) {
                try {
                    if (-not $activeItem.Handle.Process.HasExited) { $activeItem.Handle.Process.Kill() }
                } catch {}
                try { $activeItem.Handle.Process.Dispose() } catch {}
            }
        }
    }

    $parallelResults = foreach ($entry in $entries) {
        $target = $entry.Target
        $sshOk = $false
        $proxyStatus = if ($target.enabled) { 'FAIL' } else { 'UNKNOWN' }
        switch ($entry.ProbeKind) {
            'disabled-state' {
                $proxyStatus = switch ($entry.ExitCode) {
                    0 { 'BLOCKED' }
                    98 { 'LEAK' }
                    default { 'UNKNOWN' }
                }
                $sshOk = $proxyStatus -ne 'UNKNOWN'
            }
            'proxy-health' {
                $sshOk = $entry.ExitCode -ne 255
                $proxyStatus = if ($entry.ExitCode -eq 0) { 'OK' } else { 'FAIL' }
            }
            'ssh-only' {
                $sshOk = $entry.ExitCode -eq 0
            }
        }
        [pscustomobject]@{
            Id = $target.id
            Name = $target.name
            Destination = Get-SshDestination $target
            Task = $target.taskName
            TaskState = $entry.TaskState
            Enabled = [bool]$target.enabled
            SSH = if ($sshOk) { 'OK' } else { 'FAIL' }
            Proxy = $proxyStatus
            RemotePort = $target.remoteProxyPort
            IdentityManaged = [bool]$target.identityManaged
            DurationMs = $entry.DurationMs
            CheckedAt = if (-not [string]::IsNullOrWhiteSpace($entry.CompletedAt)) { $entry.CompletedAt } else { (Get-Date).ToUniversalTime().ToString('o') }
        }
    }
    return @($parallelResults)
}

function Show-Status {
    param(
        $ManagerConfig,
        [string]$TargetName,
        [switch]$AsJson
    )

    $results = @(Get-TargetStatus $ManagerConfig -TargetName $TargetName)
    if ($AsJson) {
        ConvertTo-Json -InputObject @($results) -Depth 4 -Compress
        return
    }

    if (@($results).Count -eq 0) {
        Write-Host "No managed Linux targets in $Config"
        return
    }
    $results | Format-Table -AutoSize
}

function Test-CurrentProcessElevated {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return [bool]$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-ManagerDoctor {
    param(
        [string]$ConfigPath,
        [string]$KeyDirectory = '',
        [switch]$AsJson
    )

    $isElevated = Test-CurrentProcessElevated
    $configExists = Test-Path -LiteralPath $ConfigPath -PathType Leaf
    $configValid = $true
    $configErrorCode = $null
    $configErrorMessage = $null
    $managerConfig = $null
    $issues = New-Object 'System.Collections.Generic.List[object]'

    try {
        $managerConfig = Read-ManagerConfig -Path $ConfigPath -AllowMissing
    }
    catch {
        $configValid = $false
        $configErrorMessage = $_.Exception.Message
        $configErrorCode = if ($_.Exception.Data.Contains('ManagerErrorCode')) {
            [string]$_.Exception.Data['ManagerErrorCode']
        }
        else {
            'CONFIG_INVALID'
        }
        [void]$issues.Add([ordered]@{
            severity = 'error'
            code = $configErrorCode
            message = $configErrorMessage
            target = $null
        })
    }

    $localHost = '127.0.0.1'
    $localPort = 7897
    if ($null -ne $managerConfig -and (Test-ObjectProperty $managerConfig 'proxy')) {
        $localHost = [string](Get-ObjectProperty $managerConfig.proxy 'localHost' '127.0.0.1')
        $localPort = [int](Get-ObjectProperty $managerConfig.proxy 'localPort' 7897)
    }
    $localProxyUp = Test-LocalTcpPort $localHost $localPort 800
    if (-not $localProxyUp) {
        [void]$issues.Add([ordered]@{
            severity = 'warning'
            code = 'LOCAL_PROXY_OFFLINE'
            message = "Local proxy endpoint ${localHost}:${localPort} is not listening."
            target = $null
        })
    }

    $autoStartSetting = if ($configValid -and $null -ne $managerConfig) {
        Get-ManagerAutoStartSetting $managerConfig
    }
    else {
        $true
    }
    $targetReports = New-Object 'System.Collections.Generic.List[object]'
    $referencedIdentityPaths = @{}
    if ($configValid -and $null -ne $managerConfig) {
        $statusList = @(Get-TargetStatus $managerConfig -TargetName '')
        $statusByName = @{}
        foreach ($st in $statusList) {
            $statusByName[[string]$st.Name] = $st
        }
        foreach ($rawTarget in @($managerConfig.targets)) {
            $resolved = Resolve-ConfiguredTarget $managerConfig $rawTarget
            $referencedIdentityPaths[(Get-CanonicalIdentityPath $resolved.identityFile)] = $true
            $st = if ($statusByName.ContainsKey($resolved.name)) { $statusByName[$resolved.name] } else { $null }
            $taskObj = Get-RegisteredTaskFast $resolved.taskName
            $taskOwned = if ($null -ne $taskObj) { [bool](Test-RegisteredTunnelTaskOwnedByTarget $taskObj $resolved) } else { $false }
            $taskState = if ($null -ne $st) { [string]$st.TaskState } else { 'Unknown' }
            $sshState = if ($null -ne $st) { [string]$st.SSH } else { 'FAIL' }
            $proxyState = if ($null -ne $st) { [string]$st.Proxy } else { 'UNKNOWN' }
            $logonTriggerEnabled = $null
            $autoStartSynced = $null
            if ($null -ne $taskObj -and $taskOwned -and (Test-RegisteredTaskHasDefinition $taskObj)) {
                $triggerInfo = Get-RegisteredTaskLogonTriggerInfo $taskObj
                $logonTriggerEnabled = $triggerInfo.Enabled
                $autoStartSynced = Test-LogonTriggerInfoSynced -TriggerInfo $triggerInfo -DesiredAutoStart $autoStartSetting
                if (-not $autoStartSynced) {
                    [void]$issues.Add([ordered]@{
                        severity = 'warning'
                        code = 'AUTOSTART_TRIGGER_DRIFT'
                        message = "Scheduled task '$($resolved.taskName)' logon trigger does not match settings.autoStart ($autoStartSetting)."
                        target = [string]$resolved.name
                    })
                }
            }
            $healthy = if ($resolved.enabled) { $taskState -eq 'Running' -and $sshState -eq 'OK' -and $proxyState -eq 'OK' } else { $proxyState -ne 'LEAK' }
            if (-not $healthy) {
                [void]$issues.Add([ordered]@{
                    severity = 'error'
                    code = 'TARGET_UNHEALTHY'
                    message = "Target '$($resolved.name)' is not healthy (Task=$taskState, SSH=$sshState, Proxy=$proxyState)."
                    target = [string]$resolved.name
                })
            }
            if ($null -ne $taskObj -and -not $taskOwned) {
                [void]$issues.Add([ordered]@{
                    severity = 'warning'
                    code = 'TASK_NOT_OWNED'
                    message = "Scheduled task '$($resolved.taskName)' for target '$($resolved.name)' does not match standard manager ownership metadata."
                    target = [string]$resolved.name
                })
            }
            [void]$targetReports.Add([ordered]@{
                id = [string]$resolved.id
                name = [string]$resolved.name
                destination = Get-SshDestination $resolved
                task = [string]$resolved.taskName
                taskState = $taskState
                taskOwned = $taskOwned
                enabled = [bool]$resolved.enabled
                ssh = $sshState
                proxy = $proxyState
                remotePort = [int]$resolved.remoteProxyPort
                identityManaged = [bool]$resolved.identityManaged
                healthy = $healthy
                logonTriggerEnabled = $logonTriggerEnabled
                autoStartSynced = $autoStartSynced
            })
        }
    }

    $resolvedKeyDir = if (-not [string]::IsNullOrWhiteSpace($KeyDirectory)) {
        $KeyDirectory
    }
    else {
        $configParent = Split-Path -Parent $ConfigPath
        if (-not [string]::IsNullOrWhiteSpace($configParent)) { Join-Path $configParent 'keys' } else { '' }
    }
    $orphanKeys = New-Object 'System.Collections.Generic.List[string]'
    if ($configValid -and -not [string]::IsNullOrWhiteSpace($resolvedKeyDir) -and (Test-Path -LiteralPath $resolvedKeyDir -PathType Container)) {
        foreach ($keyFile in @(Get-ChildItem -LiteralPath $resolvedKeyDir -Filter '*.ed25519' -File -ErrorAction SilentlyContinue)) {
            $canonicalKey = Get-CanonicalIdentityPath $keyFile.FullName
            if (-not $referencedIdentityPaths.ContainsKey($canonicalKey)) {
                [void]$orphanKeys.Add([string]$keyFile.FullName)
            }
        }
    }
    if ($orphanKeys.Count -gt 0) {
        [void]$issues.Add([ordered]@{
            severity = 'warning'
            code = 'ORPHAN_MANAGED_KEYS'
            message = "$($orphanKeys.Count) unused managed key file(s) found under $resolvedKeyDir."
            target = $null
        })
    }

    $hasError = $false
    foreach ($issueItem in $issues) {
        if ($issueItem.severity -eq 'error') { $hasError = $true; break }
    }
    $overallOk = $configValid -and $localProxyUp -and (-not $hasError)
    $reportCode = if ($overallOk) { 'OK' } elseif (-not $configValid) { $configErrorCode } else { 'ISSUES_DETECTED' }
    $reportMessage = if ($overallOk) { 'All manager diagnostics passed.' } else { 'Manager diagnostics detected issues.' }
    $reportNextAction = if (-not $configValid) { 'Fix the configuration error reported in data.config.errorMessage.' } elseif (-not $isElevated) { 'Run mutating proxy-manager commands from an elevated PowerShell window.' } else { $null }
    $reportTargets = $targetReports.ToArray()
    $reportOrphanKeys = $orphanKeys.ToArray()
    $reportIssues = $issues.ToArray()
    $report = [ordered]@{
        ok = $overallOk
        command = 'doctor'
        code = $reportCode
        message = $reportMessage
        data = [ordered]@{
            isElevated = $isElevated
            canMutateTasks = $isElevated
            config = [ordered]@{
                path = $ConfigPath
                exists = $configExists
                valid = $configValid
                errorCode = $configErrorCode
                errorMessage = $configErrorMessage
            }
            localProxy = [ordered]@{
                host = $localHost
                port = $localPort
                up = $localProxyUp
            }
            settings = [ordered]@{
                autoStart = $autoStartSetting
            }
            targets = $reportTargets
            orphanKeys = $reportOrphanKeys
            issues = $reportIssues
        }
        nextAction = $reportNextAction
    }

    if ($AsJson) {
        ConvertTo-Json -InputObject $report -Depth 8 -Compress
        return
    }

    Write-Host "Clash SSH Proxy Doctor" -ForegroundColor Cyan
    Write-Host "  Elevated      : $isElevated"
    Write-Host "  Config        : $ConfigPath ($(if ($configValid) { 'VALID' } else { 'INVALID: ' + $configErrorMessage }))"
    Write-Host "  Local proxy   : ${localHost}:${localPort} ($(if ($localProxyUp) { 'UP' } else { 'OFFLINE' }))"
    Write-Host "  Auto-start    : $(if ($autoStartSetting) { 'Enabled' } else { 'Disabled' })"
    Write-Host "  Targets       : $($targetReports.Count)"
    foreach ($tr in $targetReports) {
        Write-Host "    - $($tr.name) ($($tr.destination)): Task=$($tr.taskState) SSH=$($tr.ssh) Proxy=$($tr.proxy) ManagedKey=$($tr.identityManaged)"
    }
    if ($orphanKeys.Count -gt 0) {
        Write-Host "  Orphan keys   : $($orphanKeys.Count) unused key(s) in $resolvedKeyDir" -ForegroundColor Yellow
    }
    if ($issues.Count -eq 0) {
        Write-Host 'All checks passed.' -ForegroundColor Green
    }
}

function Show-Help {
    @'
Clash SSH proxy manager

Usage:
  .\proxy-manager.ps1 prepare-ssh     -Name NAME -RemoteHost HOST -RemoteUser USER [options] [-Json]
  .\proxy-manager.ps1 bootstrap-key   -Name NAME -RemoteHost HOST -RemoteUser USER [-BootstrapIdentityFile PATH] [options] [-Json]
  .\proxy-manager.ps1 add             -Name NAME -RemoteHost HOST -RemoteUser USER [options] [-Json]
  .\proxy-manager.ps1 adopt           -Name NAME -RemoteHost HOST -RemoteUser USER -TaskName TASK [options] [-Json]
  .\proxy-manager.ps1 status          [-Name NAME] [-Json]
  .\proxy-manager.ps1 doctor          [-Config PATH] [-Json]
  .\proxy-manager.ps1 reconcile       [-Config PATH] [-Json]
  .\proxy-manager.ps1 enable          -Name NAME [-Json]
  .\proxy-manager.ps1 disable         -Name NAME [-Json]
  .\proxy-manager.ps1 set-autostart   -AutoStart on|off [-Config PATH] [-Json]
  .\proxy-manager.ps1 update          -Name NAME [options] [-Json]
  .\proxy-manager.ps1 update-all      [options] [-Json]
  .\proxy-manager.ps1 install-all     [options] [-Json]
  .\proxy-manager.ps1 remove          -Name NAME [-SkipRemoteUninstall] [-DeleteIdentityFile] [-Json]
  .\proxy-manager.ps1 validate-config [-Config PATH] [-Json]

Configuration defaults to:
  %LOCALAPPDATA%\ClashSshProxy\config.json

Important:
  * New targets receive a stable ID and a dedicated Ed25519 identity under
    <config-dir>\keys. Pass the same -TargetId to a manual
    prepare-ssh/bootstrap-key/add sequence when the target is not saved yet.
  * prepare-ssh creates a local Ed25519 identity when missing and silently checks key login.
  * bootstrap-key installs the dedicated public key interactively, or non-interactively
    when -BootstrapIdentityFile is explicitly supplied with an authorized local private key.
  * doctor checks config validity, elevation status, local Clash reachability,
    target health, and unused managed key files without modifying state.
  * enable marks a target enabled and launches its tunnel after local checks.
  * reconcile waits briefly for Clash, then sequentially recovers enabled targets.
  * status performs end-to-end SSH and proxy verification, optionally for one target.
  * disable marks the target disabled locally; status verifies remote closure separately.
  * set-autostart enables or disables Windows sign-in logon triggers on managed tunnel
    tasks without stopping currently running tunnels or modifying target enabled states.
  * remove clears the Windows task, Linux integration, and managed authorized_keys entry.
    -SkipRemoteUninstall removes local state only when a Linux host is permanently offline.
    -DeleteIdentityFile additionally removes the manager-generated private key and .pub file.
    External identity files and unmanaged remote authorized_keys entries are never deleted.
  * Commands that modify scheduled tasks must run in elevated PowerShell.
  * Passwords are never accepted as parameters or stored.
  * The Linux reverse endpoint is always bound to 127.0.0.1.
'@ | Write-Host
}
