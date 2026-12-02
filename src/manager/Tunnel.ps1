# Windows Task Scheduler, secure launcher, and managed SSH tunnel lifecycle.

function Get-TaskSchedulerRootFast {
    if ($null -eq $script:TaskSchedulerRoot) {
        $script:TaskSchedulerService = New-Object -ComObject 'Schedule.Service'
        $script:TaskSchedulerService.Connect()
        $script:TaskSchedulerRoot = $script:TaskSchedulerService.GetFolder('\')
    }
    return $script:TaskSchedulerRoot
}

function Get-RegisteredTaskFast {
    param([string]$TaskName)

    try {
        $root = Get-TaskSchedulerRootFast
        return $root.GetTask($TaskName)
    }
    catch [System.IO.FileNotFoundException] {
        return $null
    }
    catch [System.UnauthorizedAccessException] {
        return $null
    }
    catch [System.Runtime.InteropServices.COMException] {
        if ($_.Exception.HResult -eq -2147024894 -or $_.Exception.HResult -eq -2147024891) {
            return $null
        }
        throw
    }
}

function Get-RegisteredTaskStateFast {
    param([AllowNull()]$RegisteredTask)

    if ($null -eq $RegisteredTask) {
        return 'Missing'
    }
    switch ([int]$RegisteredTask.State) {
        1 { return 'Disabled' }
        2 { return 'Queued' }
        3 { return 'Ready' }
        4 { return 'Running' }
        default { return 'Unknown' }
    }
}

function Test-RegisteredTaskHasDefinition {
    param([AllowNull()]$RegisteredTask)

    if ($null -eq $RegisteredTask) {
        return $false
    }
    if ([Runtime.InteropServices.Marshal]::IsComObject($RegisteredTask)) {
        return $null -ne $RegisteredTask.Definition
    }
    return (Test-ObjectProperty $RegisteredTask 'Definition') -and ($null -ne $RegisteredTask.Definition)
}

function Get-RegisteredTaskLogonTriggerInfo {
    param([AllowNull()]$RegisteredTask)

    $empty = [pscustomobject]@{
        HasLogonTrigger = $false
        Enabled = $null
        States = @()
    }
    if (-not (Test-RegisteredTaskHasDefinition $RegisteredTask)) {
        return $empty
    }
    $definition = $RegisteredTask.Definition
    $isComDef = [Runtime.InteropServices.Marshal]::IsComObject($definition)
    if (-not $isComDef -and (-not (Test-ObjectProperty $definition 'Triggers') -or $null -eq $definition.Triggers)) {
        return $empty
    }
    $triggers = $definition.Triggers
    if ($null -eq $triggers) {
        return $empty
    }

    $states = New-Object 'System.Collections.Generic.List[bool]'
    $useComIndex = [Runtime.InteropServices.Marshal]::IsComObject($triggers) -or
        ($null -ne $triggers.PSObject.Methods['Item'])
    if ($useComIndex) {
        for ($index = 1; $index -le [int]$triggers.Count; $index++) {
            $trigger = $triggers.Item($index)
            if ($null -ne $trigger -and [int]$trigger.Type -eq 9) {
                [void]$states.Add([bool]$trigger.Enabled)
            }
        }
    }
    else {
        foreach ($trigger in @($triggers)) {
            if ($null -ne $trigger -and [int]$trigger.Type -eq 9) {
                [void]$states.Add([bool]$trigger.Enabled)
            }
        }
    }

    if ($states.Count -eq 0) {
        return $empty
    }
    $anyEnabled = $false
    foreach ($stateVal in $states) {
        if ($stateVal) {
            $anyEnabled = $true
            break
        }
    }
    return [pscustomobject]@{
        HasLogonTrigger = $true
        Enabled = $anyEnabled
        States = $states.ToArray()
    }
}

function Test-LogonTriggerInfoSynced {
    param(
        $TriggerInfo,
        [bool]$DesiredAutoStart
    )

    if ($null -eq $TriggerInfo -or -not [bool]$TriggerInfo.HasLogonTrigger) {
        return $false
    }
    foreach ($stateVal in @($TriggerInfo.States)) {
        if ([bool]$stateVal -ne $DesiredAutoStart) {
            return $false
        }
    }
    return $true
}

function Register-UpdatedTaskDefinitionFast {
    param(
        [string]$TaskName,
        $Definition,
        [bool]$TaskEnabled
    )

    $Definition.Settings.Enabled = $TaskEnabled
    $logonType = 3
    if ($null -ne $Definition.Principal -and
        ([Runtime.InteropServices.Marshal]::IsComObject($Definition.Principal) -or
        (Test-ObjectProperty $Definition.Principal 'LogonType'))) {
        $parsedLogonType = [int]$Definition.Principal.LogonType
        if ($parsedLogonType -gt 0) {
            $logonType = $parsedLogonType
        }
    }
    $root = Get-TaskSchedulerRootFast
    # TASK_CREATE_OR_UPDATE = 6; null userId/password preserves Principal.UserId without stopping running instances.
    [void]$root.RegisterTaskDefinition($TaskName, $Definition, 6, $null, $null, $logonType)
}

function Sync-RegisteredTaskLogonTrigger {
    param(
        [AllowNull()]$RegisteredTask,
        [string]$TaskName,
        [bool]$AutoStart
    )

    if (-not (Test-RegisteredTaskHasDefinition $RegisteredTask)) {
        return [pscustomobject]@{
            Changed = $false
            PreviousStates = @()
            CreatedTrigger = $false
        }
    }

    $info = Get-RegisteredTaskLogonTriggerInfo $RegisteredTask
    if (Test-LogonTriggerInfoSynced -TriggerInfo $info -DesiredAutoStart $AutoStart) {
        return [pscustomobject]@{
            Changed = $false
            PreviousStates = @($info.States)
            CreatedTrigger = $false
        }
    }

    $wasTaskEnabled = [bool]$RegisteredTask.Enabled
    $definition = $RegisteredTask.Definition
    $triggers = $definition.Triggers
    if ($null -eq $triggers) {
        return [pscustomobject]@{
            Changed = $false
            PreviousStates = @()
            CreatedTrigger = $false
        }
    }
    $createdTrigger = $false

    if (-not [bool]$info.HasLogonTrigger) {
        $newTrigger = $triggers.Create(9)
        $newTrigger.Delay = 'PT15S'
        $principalUser = ''
        if ($null -ne $definition.Principal -and
            ([Runtime.InteropServices.Marshal]::IsComObject($definition.Principal) -or
            (Test-ObjectProperty $definition.Principal 'UserId'))) {
            $principalUser = [string]$definition.Principal.UserId
        }
        if ([string]::IsNullOrWhiteSpace($principalUser)) {
            $principalUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        }
        $newTrigger.UserId = $principalUser
        $newTrigger.Enabled = $AutoStart
        $createdTrigger = $true
    }
    else {
        $useComIndex = [Runtime.InteropServices.Marshal]::IsComObject($triggers) -or
            ($null -ne $triggers.PSObject.Methods['Item'])
        if ($useComIndex) {
            for ($index = 1; $index -le [int]$triggers.Count; $index++) {
                $trigger = $triggers.Item($index)
                if ($null -ne $trigger -and [int]$trigger.Type -eq 9) {
                    $trigger.Enabled = $AutoStart
                }
            }
        }
        else {
            foreach ($trigger in @($triggers)) {
                if ($null -ne $trigger -and [int]$trigger.Type -eq 9) {
                    $trigger.Enabled = $AutoStart
                }
            }
        }
    }

    Register-UpdatedTaskDefinitionFast -TaskName $TaskName -Definition $definition -TaskEnabled $wasTaskEnabled
    return [pscustomobject]@{
        Changed = $true
        PreviousStates = @($info.States)
        CreatedTrigger = $createdTrigger
    }
}

function Restore-RegisteredTaskLogonTrigger {
    param(
        [string]$TaskName,
        [object[]]$PreviousStates = @(),
        [switch]$CreatedTrigger
    )

    $task = Get-RegisteredTaskFast $TaskName
    if (-not (Test-RegisteredTaskHasDefinition $task)) {
        return
    }
    $wasTaskEnabled = [bool]$task.Enabled
    $definition = $task.Definition
    $triggers = $definition.Triggers
    if ($null -eq $triggers) {
        return
    }
    $useComIndex = [Runtime.InteropServices.Marshal]::IsComObject($triggers) -or
        ($null -ne $triggers.PSObject.Methods['Item'])

    if ($CreatedTrigger) {
        if ($useComIndex) {
            for ($index = [int]$triggers.Count; $index -ge 1; $index--) {
                $trigger = $triggers.Item($index)
                if ($null -ne $trigger -and [int]$trigger.Type -eq 9) {
                    $triggers.Remove($index)
                    break
                }
            }
        }
    }
    else {
        $stateCursor = 0
        $prevList = @($PreviousStates)
        if ($useComIndex) {
            for ($index = 1; $index -le [int]$triggers.Count; $index++) {
                $trigger = $triggers.Item($index)
                if ($null -ne $trigger -and [int]$trigger.Type -eq 9 -and $stateCursor -lt $prevList.Count) {
                    $trigger.Enabled = [bool]$prevList[$stateCursor]
                    $stateCursor++
                }
            }
        }
        else {
            foreach ($trigger in @($triggers)) {
                if ($null -ne $trigger -and [int]$trigger.Type -eq 9 -and $stateCursor -lt $prevList.Count) {
                    $trigger.Enabled = [bool]$prevList[$stateCursor]
                    $stateCursor++
                }
            }
        }
    }

    Register-UpdatedTaskDefinitionFast -TaskName $TaskName -Definition $definition -TaskEnabled $wasTaskEnabled
}

function ConvertTo-VbScriptLiteral {
    param([string]$Value)
    return '"' + $Value.Replace('"', '""') + '"'
}

function Get-TunnelLauncherContent {
    param(
        [Parameter(Mandatory = $true)]
        [string]$SshCommandLine,
        [ValidateRange(1000, 60000)]
        [int]$RetryDelayMilliseconds = 5000
    )

    return @(
        'Option Explicit',
        "Const retryDelayMilliseconds = $RetryDelayMilliseconds",
        'Dim shell',
        'Set shell = CreateObject("WScript.Shell")',
        'Do',
        "    shell.Run $(ConvertTo-VbScriptLiteral $SshCommandLine), 0, True",
        '    WScript.Sleep retryDelayMilliseconds',
        'Loop'
    ) -join "`r`n"
}

function Get-TunnelLauncherPath {
    param($Target)

    $launcherDirectory = Join-Path $env:ProgramData 'ClashSshProxy\tasks'
    return Join-Path $launcherDirectory ($Target.name + '.vbs')
}

function Assert-SecureLauncherDirectory {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        throw "Task launcher directory does not exist: $Path"
    }
    $directory = Get-Item -LiteralPath $Path -Force
    if (($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Task launcher directory must not be a reparse point: $Path"
    }
    $acl = Get-Acl -LiteralPath $Path
    $ownerSid = $acl.Owner
    if (-not $acl.AreAccessRulesProtected) {
        throw "Task launcher directory still inherits permissions: $Path"
    }
    try {
        $ownerSid = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
    }
    catch {}
    if ($ownerSid -notin @('S-1-5-18', 'S-1-5-32-544')) {
        throw "Task launcher directory has an unexpected owner: $ownerSid"
    }
    $expectedSids = @('S-1-5-18', 'S-1-5-32-544')
    $observedSids = @{}
    $rawRules = $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])
    foreach ($entry in @($rawRules)) {
        $sid = [string]$entry.IdentityReference.Value
        if ($entry.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow -or
            $sid -notin $expectedSids -or
            ($entry.FileSystemRights -band [Security.AccessControl.FileSystemRights]::FullControl) -ne
                [Security.AccessControl.FileSystemRights]::FullControl) {
            throw "Task launcher directory grants access to an unexpected principal: $sid"
        }
        $observedSids[$sid] = $true
    }
    if (@($expectedSids | Where-Object { -not $observedSids.ContainsKey($_) }).Count -gt 0) {
        throw "Task launcher directory is missing required access rules: $Path"
    }
}

function Initialize-SecureLauncherDirectory {
    param([string]$Path)

    $icaclsPath = Resolve-SystemExecutable -SystemRelativePath 'icacls.exe' -FallbackCommandName 'icacls.exe' -RequireTrustedLocation
    $launcherRoot = Split-Path -Parent $Path
    foreach ($directoryPath in @($launcherRoot, $Path)) {
        if (Test-Path -LiteralPath $directoryPath) {
            $existing = Get-Item -LiteralPath $directoryPath -Force
            if (-not $existing.PSIsContainer -or
                ($existing.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Task launcher path is not a regular directory: $directoryPath"
            }
        }
        else {
            New-Item -ItemType Directory -Path $directoryPath | Out-Null
        }
        Invoke-NativeChecked $icaclsPath @(
            $directoryPath, '/setowner', '*S-1-5-32-544', '/T'
        ) 'Secure task launcher directory owner' | Out-Null
        Invoke-NativeChecked $icaclsPath @(
            $directoryPath, '/reset', '/T'
        ) 'Reset task launcher directory permissions' | Out-Null
        Invoke-NativeChecked $icaclsPath @(
            $directoryPath, '/inheritance:r', '/grant:r',
            '*S-1-5-18:(OI)(CI)(F)', '*S-1-5-32-544:(OI)(CI)(F)'
        ) 'Secure task launcher directory permissions' | Out-Null
        Assert-SecureLauncherDirectory $directoryPath
    }
}

function Write-TunnelLauncher {
    param(
        $Target,
        [string]$SshCommandLine
    )

    $launcherPath = Get-TunnelLauncherPath $Target
    $launcherDirectory = Split-Path -Parent $launcherPath
    Initialize-SecureLauncherDirectory $launcherDirectory | Out-Null

    if (Test-Path -LiteralPath $launcherPath) {
        $existingLauncher = Get-Item -LiteralPath $launcherPath -Force
        if ($existingLauncher.PSIsContainer -or (($existingLauncher.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
            throw "Task launcher path must be a regular file: $launcherPath"
        }
    }

    $content = Get-TunnelLauncherContent $SshCommandLine
    $temporaryPath = "$launcherPath.$PID.$([guid]::NewGuid().ToString('N')).tmp"
    $encoding = New-Object Text.UnicodeEncoding($false, $true)
    try {
        [IO.File]::WriteAllText($temporaryPath, ($content + "`r`n"), $encoding)
        if (Test-Path -LiteralPath $launcherPath -PathType Leaf) {
            [IO.File]::Replace($temporaryPath, $launcherPath, [NullString]::Value, $false)
        }
        else {
            [IO.File]::Move($temporaryPath, $launcherPath)
        }
    }
    finally {
        if (Test-Path -LiteralPath $temporaryPath -PathType Leaf) {
            Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
        }
    }
    Assert-SecureLauncherDirectory $launcherDirectory
    return $launcherPath
}

function Remove-TunnelLauncher {
    param($Target)

    $launcherPath = Get-TunnelLauncherPath $Target
    if (Test-Path -LiteralPath $launcherPath -PathType Leaf) {
        Remove-Item -LiteralPath $launcherPath -Force
    }
    $launcherDirectory = Split-Path -Parent $launcherPath
    if ((Test-Path -LiteralPath $launcherDirectory -PathType Container) -and
        @(Get-ChildItem -LiteralPath $launcherDirectory -Force).Count -eq 0) {
        Remove-Item -LiteralPath $launcherDirectory -Force
    }
}

function Assert-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw (New-ManagerActionException 'ELEVATION_REQUIRED' `
            'Run this command from an elevated PowerShell window because scheduled tasks are modified.' `
            @{})
    }
}

function Test-SameScheduledTaskName {
    param(
        [AllowNull()][string]$Left,
        [AllowNull()][string]$Right
    )
    return [string]::Equals($Left, $Right, [StringComparison]::OrdinalIgnoreCase)
}

function Test-TunnelTaskOwnedByTarget {
    param(
        $ScheduledTask,
        $Target
    )

    $description = [string]$ScheduledTask.Description
    $destination = Get-SshDestination $Target
    $managedDescription = "Managed by clash-ssh-proxy-bootstrap; target=$($Target.name); destination=$destination"
    $legacyDescription = "Clash SSH reverse proxy for $($Target.name) ($destination)"
    if ([string]::Equals($description, $managedDescription, [StringComparison]::Ordinal) -or
        [string]::Equals($description, $legacyDescription, [StringComparison]::Ordinal)) {
        return $true
    }

    # Compatibility with tasks created before the ownership marker was added.
    $launcherPath = Get-TunnelLauncherPath $Target
    foreach ($action in @($ScheduledTask.Actions)) {
        $executeName = [IO.Path]::GetFileName([string]$action.Execute)
        $arguments = [string]$action.Arguments
        if ([string]::Equals($executeName, 'wscript.exe', [StringComparison]::OrdinalIgnoreCase) -and
            $arguments.IndexOf($launcherPath, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
            return $true
        }
    }
    return $false
}

function Test-RegisteredTunnelTaskOwnedByTarget {
    param(
        $RegisteredTask,
        $Target
    )

    $actions = @()
    $definition = $RegisteredTask.Definition
    for ($index = 1; $index -le [int]$definition.Actions.Count; $index++) {
        $action = $definition.Actions.Item($index)
        if ($null -eq $action) { continue }
        try {
            $actions += [pscustomobject]@{
                Execute = [string]$action.Path
                Arguments = [string]$action.Arguments
            }
        }
        catch {
            # Non-Exec actions (e.g., ComHandler) do not expose Path/Arguments under StrictMode.
            continue
        }
    }
    $taskView = [pscustomobject]@{
        Description = [string]$definition.RegistrationInfo.Description
        Actions = @($actions)
    }
    return Test-TunnelTaskOwnedByTarget $taskView $Target
}

function Assert-TunnelTaskTransitionAvailable {
    param(
        $Target,
        [AllowNull()]$PreviousTarget
    )

    $reusesPreviousTask = $null -ne $PreviousTarget -and
        (Test-SameScheduledTaskName $Target.taskName $PreviousTarget.taskName)
    $existing = Get-ScheduledTask -TaskName $Target.taskName -ErrorAction SilentlyContinue
    if ($null -ne $existing -and -not $reusesPreviousTask) {
        throw "Scheduled task '$($Target.taskName)' already exists. Use adopt or choose another task name."
    }
    if ($null -ne $PreviousTarget) {
        $previousExisting = if ($reusesPreviousTask) {
            $existing
        }
        else {
            Get-ScheduledTask -TaskName $PreviousTarget.taskName -ErrorAction SilentlyContinue
        }
        if ($null -ne $previousExisting -and
            -not (Test-TunnelTaskOwnedByTarget $previousExisting $PreviousTarget)) {
            throw "Scheduled task '$($PreviousTarget.taskName)' is not owned by target '$($Target.name)'. Refusing to modify it."
        }
    }
}

function Remove-TunnelTaskRegistration {
    param([string]$TaskName)

    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($null -ne $task) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    }
}

function Disable-FailedTunnelInstall {
    param(
        $ManagerConfig,
        $Target,
        [AllowNull()]$PreviousTarget,
        [switch]$CurrentTaskRegistered,
        [switch]$LauncherWritten
    )

    if ($CurrentTaskRegistered) {
        try {
            Stop-TunnelTask $ManagerConfig $Target -Disable -AllowMissing
        }
        catch {
            Write-Warning "Unable to stop failed task '$($Target.taskName)': $($_.Exception.Message)"
        }
    }
    try {
        Remove-TunnelTaskRegistration $Target.taskName
    }
    catch {
        Write-Warning "Unable to remove failed task '$($Target.taskName)': $($_.Exception.Message)"
    }
    if ($LauncherWritten) {
        try {
            Remove-TunnelLauncher $Target
        }
        catch {
            Write-Warning "Unable to remove failed launcher for '$($Target.name)': $($_.Exception.Message)"
        }
    }
}

function Set-TunnelTaskRegistration {
    param(
        $ManagerConfig,
        $Target,
        [AllowNull()]$PreviousManagerConfig,
        [AllowNull()]$PreviousTarget,
        [switch]$ForceOverwrite
    )

    $invocation = Get-TunnelSshInvocation $ManagerConfig $Target
    $wscriptPath = Resolve-SystemExecutable -SystemRelativePath 'wscript.exe' -FallbackCommandName 'wscript.exe' -RequireTrustedLocation
    $destination = Get-SshDestination $Target
    $launcherPath = Get-TunnelLauncherPath $Target
    $taskArgumentValues = @('//B', '//Nologo', $launcherPath)
    $taskArgumentLine = ($taskArgumentValues | ForEach-Object { ConvertTo-WindowsArgument ([string]$_) }) -join ' '
    $userId = [Security.Principal.WindowsIdentity]::GetCurrent().Name

    $autoStartEnabled = Get-ManagerAutoStartSetting $ManagerConfig
    $action = New-ScheduledTaskAction -Execute $wscriptPath -Argument $taskArgumentLine
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $userId
    $trigger.Delay = 'PT15S'
    if (Test-ObjectProperty $trigger 'Enabled') {
        $trigger.Enabled = $autoStartEnabled
    }
    else {
        Add-Member -InputObject $trigger -NotePropertyName 'Enabled' -NotePropertyValue $autoStartEnabled -Force
    }
    $principal = New-ScheduledTaskPrincipal -UserId $userId -LogonType Interactive -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet `
        -RestartCount 255 `
        -RestartInterval (New-TimeSpan -Minutes 1) `
        -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -MultipleInstances IgnoreNew `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -StartWhenAvailable

    $definition = New-ScheduledTask `
        -Action $action `
        -Trigger $trigger `
        -Principal $principal `
        -Settings $settings `
        -Description "Managed by clash-ssh-proxy-bootstrap; target=$($Target.name); destination=$destination"

    $sameTaskUpdate = $ForceOverwrite -or ($null -ne $PreviousTarget -and
        (Test-SameScheduledTaskName $Target.taskName $PreviousTarget.taskName))
    $stateTracker = [ordered]@{
        TransitionStarted = $false
        LauncherWritten = $false
        CurrentTaskRegistered = $false
    }

    try {
        if ($null -ne $PreviousTarget) {
            $oldConfig = if ($null -ne $PreviousManagerConfig) { $PreviousManagerConfig } else { $ManagerConfig }
            Stop-TunnelTask $oldConfig $PreviousTarget -Disable -AllowMissing
            $stateTracker.TransitionStarted = $true
            if (-not $sameTaskUpdate) {
                Remove-TunnelTaskRegistration $PreviousTarget.taskName
            }
        }
        else {
            $stateTracker.TransitionStarted = $true
        }

        $stateTracker.LauncherWritten = $true
        Write-TunnelLauncher $Target $invocation.CommandLine | Out-Null
        if ($sameTaskUpdate) {
            Register-ScheduledTask -TaskName $Target.taskName -InputObject $definition -Force | Out-Null
        }
        else {
            Register-ScheduledTask -TaskName $Target.taskName -InputObject $definition | Out-Null
        }
        $stateTracker.CurrentTaskRegistered = $true
        if (-not $Target.enabled) {
            Disable-ScheduledTask -TaskName $Target.taskName | Out-Null
            $state = (Get-ScheduledTask -TaskName $Target.taskName).State
            if ($state -ne 'Disabled') {
                throw "Scheduled task '$($Target.taskName)' was not disabled; current state: $state"
            }
            Write-Step "Target $($Target.name) remains disabled; its scheduled task is disabled"
            return
        }

        Start-ScheduledTask -TaskName $Target.taskName

        $deadline = (Get-Date).AddSeconds(15)
        while ((Get-ScheduledTask -TaskName $Target.taskName).State -ne 'Running' -and (Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 250
        }
        $state = (Get-ScheduledTask -TaskName $Target.taskName).State
        if ($state -ne 'Running') {
            throw "Scheduled task '$($Target.taskName)' did not enter Running state; current state: $state"
        }
    }
    catch {
        $_.Exception.Data['TunnelRegistrationState'] = $stateTracker
        throw
    }
}

function Register-TunnelTask {
    param(
        $ManagerConfig,
        $Target,
        [AllowNull()]$PreviousManagerConfig,
        [AllowNull()]$PreviousTarget
    )

    Assert-Administrator
    Assert-TunnelTaskTransitionAvailable $Target $PreviousTarget
    try {
        Set-TunnelTaskRegistration -ManagerConfig $ManagerConfig -Target $Target `
            -PreviousManagerConfig $PreviousManagerConfig -PreviousTarget $PreviousTarget
    }
    catch {
        $regState = $_.Exception.Data['TunnelRegistrationState']
        if ($null -ne $regState -and [bool]$regState.TransitionStarted) {
            Disable-FailedTunnelInstall `
                $ManagerConfig $Target $PreviousTarget `
                -CurrentTaskRegistered:([bool]$regState.CurrentTaskRegistered) `
                -LauncherWritten:([bool]$regState.LauncherWritten)
        }
        throw
    }
}

function Stop-TunnelTask {
    param(
        $ManagerConfig,
        $Target,
        [switch]$Disable,
        [switch]$AllowMissing
    )

    Assert-Administrator
    $task = Get-RegisteredTaskFast $Target.taskName
    if ($null -eq $task) {
        if (-not $AllowMissing) {
            throw "Scheduled task '$($Target.taskName)' does not exist. Run update to recreate it."
        }
    }
    else {
        if (-not (Test-RegisteredTunnelTaskOwnedByTarget $task $Target)) {
            throw "Scheduled task '$($Target.taskName)' is not owned by target '$($Target.name)'. Refusing to modify it."
        }
        $taskWasActive = (Get-RegisteredTaskStateFast $task) -in @('Running', 'Queued')
        if ($Disable) {
            $task.Enabled = $false
        }
        if ($taskWasActive) {
            [void]$task.Stop(0)
        }
    }
    Stop-ManagedTunnelProcesses $ManagerConfig $Target

    if ($Disable -and $null -ne $task) {
        if ([bool]$task.Enabled) {
            throw "Scheduled task '$($Target.taskName)' is still enabled"
        }
    }
}

function Start-TunnelTask {
    param(
        $ManagerConfig,
        $Target
    )

    Assert-Administrator
    Assert-ClientTools
    Assert-IdentityFile $Target
    if (-not (Test-LocalTcpPort $ManagerConfig.proxy.localHost ([int]$ManagerConfig.proxy.localPort))) {
        throw "Local Clash proxy is not listening on $($ManagerConfig.proxy.localHost):$($ManagerConfig.proxy.localPort)"
    }
    $task = Get-RegisteredTaskFast $Target.taskName
    if ($null -eq $task) {
        throw "Scheduled task '$($Target.taskName)' does not exist. Run update to recreate it."
    }
    if (-not (Test-RegisteredTunnelTaskOwnedByTarget $task $Target)) {
        throw "Scheduled task '$($Target.taskName)' is not owned by target '$($Target.name)'. Refusing to start it."
    }
    $wasDisabled = -not [bool]$task.Enabled
    $desiredAutoStart = Get-ManagerAutoStartSetting $ManagerConfig
    $triggerSync = Sync-RegisteredTaskLogonTrigger -RegisteredTask $task -TaskName $Target.taskName -AutoStart $desiredAutoStart
    if ($triggerSync.Changed) {
        $refreshedTask = Get-RegisteredTaskFast $Target.taskName
        if ($null -ne $refreshedTask) {
            $task = $refreshedTask
        }
    }

    try {
        if ($wasDisabled) {
            $task.Enabled = $true
        }
        [void]$task.Run($null)
        if (-not (Wait-ManagedTunnelProcess $ManagerConfig $Target)) {
            if (-not (Test-RemoteConnection $Target)) {
                throw "SSH key authentication failed for $(Get-SshDestination $Target)"
            }
            throw "SSH tunnel process failed to stay running for $($Target.name)"
        }
    }
    catch {
        $failedTask = Get-ScheduledTask -TaskName $Target.taskName -ErrorAction SilentlyContinue
        if ($null -ne $failedTask -and $failedTask.State -eq 'Running') {
            Stop-ScheduledTask -TaskName $Target.taskName
        }
        Stop-ManagedTunnelProcesses $ManagerConfig $Target
        if ($wasDisabled) {
            Disable-ScheduledTask -TaskName $Target.taskName | Out-Null
        }
        throw
    }
}
