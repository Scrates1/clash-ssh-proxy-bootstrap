param(
    [Parameter(Mandatory = $true)]
    [string]$ManagerPath,
    [Parameter(Mandatory = $true)]
    [string]$TemporaryRoot
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

& {
    . $ManagerPath help *> $null

    function Assert-ConfigRejected {
        param(
            $Candidate,
            [string]$Label
        )
        try {
            Test-ManagerConfig $Candidate
        }
        catch {
            return
        }
        throw "Invalid configuration was accepted: $Label"
    }

    $unicodeConfig = New-DefaultConfig
    $unicodeTarget = [pscustomobject]@{
        name = 'unicode-target'
        host = 'linux.example.com'
        user = 'linuxuser'
        taskName = ([string][char]0x4EE3) + ([string][char]0x7406) +
            ([string][char]0x4EFB) + ([string][char]0x52A1)
        enabled = $false
        sshPort = 22
        identityFile = '~/.ssh/id_ed25519'
        remoteProxyPort = 17897
        noProxyExtra = @('intranet.example.com')
    }
    Set-ConfigTarget $unicodeConfig $unicodeTarget
    $unicodePath = Join-Path $TemporaryRoot 'unicode-config.json'
    Save-ManagerConfig $unicodeConfig $unicodePath
    $bytes = [IO.File]::ReadAllBytes($unicodePath)
    if ($bytes.Count -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        throw 'Manager configuration unexpectedly contains a UTF-8 BOM'
    }
    $reloaded = Read-ManagerConfig $unicodePath
    if ($reloaded.targets[0].taskName -ne $unicodeTarget.taskName) {
        throw 'BOM-less UTF-8 configuration did not round-trip through the manager'
    }

    $invalidUtf8Path = Join-Path $TemporaryRoot 'invalid-utf8.json'
    [IO.File]::WriteAllBytes($invalidUtf8Path, [byte[]]@(0x7B, 0x22, 0x78, 0x22, 0x3A, 0xFF, 0x7D))
    try {
        [void](Read-ManagerConfig $invalidUtf8Path)
        throw 'Invalid UTF-8 configuration bytes were accepted'
    }
    catch {
        if ($_.Exception.Message -eq 'Invalid UTF-8 configuration bytes were accepted') {
            throw
        }
    }

    $invalidCases = @()
    $candidate = Copy-ManagerConfig $unicodeConfig
    $candidate.proxy.localPort = [double]7897.5
    $invalidCases += [pscustomobject]@{ Label = 'fractional port'; Config = $candidate }
    $candidate = Copy-ManagerConfig $unicodeConfig
    $candidate.proxy.localHost = 'host with spaces'
    $invalidCases += [pscustomobject]@{ Label = 'whitespace in local host'; Config = $candidate }
    $candidate = Copy-ManagerConfig $unicodeConfig
    Add-Member -InputObject $candidate -NotePropertyName unexpected -NotePropertyValue $true
    $invalidCases += [pscustomobject]@{ Label = 'unknown top-level property'; Config = $candidate }
    $candidate = Copy-ManagerConfig $unicodeConfig
    Add-Member -InputObject $candidate.targets[0] -NotePropertyName unexpected -NotePropertyValue $true
    $invalidCases += [pscustomobject]@{ Label = 'unknown target property'; Config = $candidate }
    $candidate = Copy-ManagerConfig $unicodeConfig
    $candidate.targets[0].taskName = "task`nname"
    $invalidCases += [pscustomobject]@{ Label = 'control character in task name'; Config = $candidate }
    $candidate = Copy-ManagerConfig $unicodeConfig
    $candidate.targets[0].host = 'linux' + [char]1 + '.example.com'
    $invalidCases += [pscustomobject]@{ Label = 'control character in host'; Config = $candidate }
    $candidate = Copy-ManagerConfig $unicodeConfig
    $candidate.defaults.sshPort = '22'
    $invalidCases += [pscustomobject]@{ Label = 'string port'; Config = $candidate }
    $candidate = Copy-ManagerConfig $unicodeConfig
    $candidate.defaults.noProxyExtra = 'not-an-array'
    $invalidCases += [pscustomobject]@{ Label = 'string NO_PROXY list'; Config = $candidate }
    $candidate = Copy-ManagerConfig $unicodeConfig
    $candidate.settings = 'not-an-object'
    $invalidCases += [pscustomobject]@{ Label = 'non-object settings'; Config = $candidate }
    $candidate = Copy-ManagerConfig $unicodeConfig
    $candidate.settings = [pscustomobject]@{ autoStart = 'yes' }
    $invalidCases += [pscustomobject]@{ Label = 'string settings.autoStart'; Config = $candidate }
    $candidate = Copy-ManagerConfig $unicodeConfig
    $candidate.settings = [pscustomobject]@{ autoStart = $true; unexpected = 1 }
    $invalidCases += [pscustomobject]@{ Label = 'unknown settings property'; Config = $candidate }
    foreach ($invalidCase in $invalidCases) {
        Assert-ConfigRejected $invalidCase.Config $invalidCase.Label
    }

    $savedCliParameters = $script:CliParameters
    $savedName = $Name
    $savedTargetId = $TargetId
    $savedRemoteHost = $RemoteHost
    $savedRemoteUser = $RemoteUser
    $savedSshPort = $SshPort
    $savedIdentityFile = $IdentityFile
    $savedNoProxyExtra = $NoProxyExtra
    try {
        $generatedConfig = New-DefaultConfig
        $script:CliParameters = @{
            RemoteHost = $true
            RemoteUser = $true
            SshPort = $true
        }
        $Name = 'generated-target'
        $TargetId = $null
        $RemoteHost = 'generated.example.com'
        $RemoteUser = 'generated-user'
        $SshPort = 22
        $generatedTarget = New-TargetFromCli $generatedConfig $null
        if ($generatedTarget.id -notmatch '^tgt-[0-9a-f]{32}$' -or
            -not $generatedTarget.identityManaged -or
            (Split-Path -Leaf $generatedTarget.identityFile) -ne "$($generatedTarget.id).ed25519") {
            throw 'New targets did not receive a stable ID and dedicated managed identity path'
        }
        Set-ConfigTarget $generatedConfig $generatedTarget

        $Name = 'duplicate-account'
        $RemoteHost = 'GENERATED.EXAMPLE.COM'
        $RemoteUser = 'GENERATED-USER'
        $SshPort = 2200
        $duplicateAccountRejected = $false
        try { New-TargetFromCli $generatedConfig $null | Out-Null }
        catch { $duplicateAccountRejected = $_.Exception.Message -like '*already manages SSH account*' }
        if (-not $duplicateAccountRejected) {
            throw 'Different SSH ports bypassed host+user target uniqueness'
        }

        $portCandidate = $generatedTarget.PSObject.Copy()
        $portCandidate.name = 'different-account'
        $portCandidate.host = $generatedTarget.host.ToUpperInvariant()
        $portCandidate.user = 'different-user'
        $portCandidate.sshPort = 2200
        $portConflictRejected = $false
        try { Assert-TargetConnectionAvailable $generatedConfig $portCandidate $null }
        catch { $portConflictRejected = $_.Exception.Message -like '*remote proxy port*already assigned*' }
        if (-not $portConflictRejected) {
            throw 'Different accounts or SSH ports were allowed to share a host tunnel listening port'
        }
        $portCandidate.remoteProxyPort = 17898
        Assert-TargetConnectionAvailable $generatedConfig $portCandidate $null
        $portCandidate.host = 'separate.example.com'
        $portCandidate.remoteProxyPort = $generatedTarget.remoteProxyPort
        Assert-TargetConnectionAvailable $generatedConfig $portCandidate $null
        Assert-TargetConnectionAvailable $generatedConfig $generatedTarget $generatedTarget

        $Name = 'duplicate-identity'
        $RemoteHost = 'other.example.com'
        $RemoteUser = 'other-user'
        $IdentityFile = $generatedTarget.identityFile
        $script:CliParameters.IdentityFile = $true
        $duplicateIdentityRejected = $false
        try { New-TargetFromCli $generatedConfig $null | Out-Null }
        catch { $duplicateIdentityRejected = $_.Exception.Message -like '*already assigned*' }
        if (-not $duplicateIdentityRejected) {
            throw 'Different targets were allowed to share a private-key path'
        }

        $Name = 'generated-target'
        $RemoteHost = $generatedTarget.host
        $RemoteUser = $generatedTarget.user
        $IdentityFile = $generatedTarget.identityFile
        foreach ($change in @(
            @{ HostName = 'other.example.com'; UserName = $generatedTarget.user },
            @{ HostName = $generatedTarget.host; UserName = 'other-user' },
            @{ HostName = $generatedTarget.host; UserName = $generatedTarget.user.ToUpperInvariant() }
        )) {
            $RemoteHost = $change.HostName
            $RemoteUser = $change.UserName
            $connectionChangeError = $null
            try { New-TargetFromCli $generatedConfig $generatedTarget | Out-Null }
            catch { $connectionChangeError = $_.Exception.Data['ManagerErrorCode'] }
            if ($connectionChangeError -ne 'TARGET_CONNECTION_CHANGE_NOT_SUPPORTED') {
                throw 'Editing a Linux host or account was not rejected before installation'
            }
        }
        $RemoteHost = $generatedTarget.host.ToUpperInvariant()
        $RemoteUser = $generatedTarget.user
        $editedTarget = New-TargetFromCli $generatedConfig $generatedTarget
        if (-not $editedTarget.identityManaged -or $editedTarget.sshPort -ne 2200 -or $editedTarget.id -ne $generatedTarget.id) {
            throw 'Editing a target changed its managed identity into an external identity'
        }

        # Execute the bridge's actual conversion functions without starting HTTP.
        $bridgeTokens = $null
        $bridgeErrors = $null
        $bridgeAst = [Management.Automation.Language.Parser]::ParseFile(
            (Join-Path (Split-Path -Parent $ManagerPath) 'src/ui/Bridge.ps1'),
            [ref]$bridgeTokens, [ref]$bridgeErrors
        )
        foreach ($bridgeFunctionName in @('Get-PropertyValue', 'Get-TargetCommandParameters')) {
            $bridgeFunction = $bridgeAst.Find({
                param($node)
                $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $bridgeFunctionName
            }, $true)
            Invoke-Expression $bridgeFunction.Extent.Text
        }
        $generatedTarget.noProxyExtra = @('intranet.example.com')
        $script:CliParameters = Get-TargetCommandParameters ([pscustomobject]@{ name = $Name; noProxyExtra = '' })
        $NoProxyExtra = $script:CliParameters.NoProxyExtra
        $clearedTarget = New-TargetFromCli $generatedConfig $generatedTarget
        Set-ConfigTarget $generatedConfig $clearedTarget
        $clearedConfigPath = Join-Path $TemporaryRoot 'cleared-no-proxy.json'
        Save-ManagerConfig $generatedConfig $clearedConfigPath
        $clearedConfig = Read-ManagerConfig $clearedConfigPath
        if (@($clearedConfig.targets[0].noProxyExtra).Count -ne 0) {
            throw 'Clearing NO_PROXY in the form did not clear the persisted configuration'
        }
        $script:CliParameters = Get-TargetCommandParameters ([pscustomobject]@{ name = $Name })
        $unchangedTarget = New-TargetFromCli $generatedConfig $generatedTarget
        if (@($unchangedTarget.noProxyExtra) -notcontains 'intranet.example.com') {
            throw 'An omitted NO_PROXY property unexpectedly cleared existing entries'
        }

        $duplicateConfig = Copy-ManagerConfig $generatedConfig
        $duplicateConfig.targets += [pscustomobject]@{
            id = 'tgt-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'
            name = 'duplicate-config-identity'
            host = 'config-other.example.com'
            user = 'config-other-user'
            taskName = 'ConfigOtherTask'
            enabled = $true
            sshPort = 22
            identityFile = $generatedTarget.identityFile
            identityManaged = $true
            remoteProxyPort = 17898
            noProxyExtra = @()
        }
        $duplicateConfigRejected = $false
        try { Test-ManagerConfig $duplicateConfig }
        catch { $duplicateConfigRejected = $_.Exception.Message -like '*different private key*' }
        if (-not $duplicateConfigRejected) {
            throw 'Configuration validation accepted a shared private-key path'
        }
    }
    finally {
        $script:CliParameters = $savedCliParameters
        $Name = $savedName
        $TargetId = $savedTargetId
        $RemoteHost = $savedRemoteHost
        $RemoteUser = $savedRemoteUser
        $SshPort = $savedSshPort
        $IdentityFile = $savedIdentityFile
        $NoProxyExtra = $savedNoProxyExtra
    }

    $signatureTarget = [pscustomobject]@{
        name = 'signature-target'
        host = 'linux.example.com'
        user = 'linuxuser'
        taskName = 'SignatureTask'
        enabled = $true
        sshPort = 22
        identityFile = (Join-Path $TemporaryRoot 'identity with spaces')
        remoteProxyPort = 17897
        noProxyExtra = @()
    }
    $invocation = Get-TunnelSshInvocation $unicodeConfig $signatureTarget
    if (-not (Test-ManagedTunnelCommandLine $invocation.CommandLine $invocation)) {
        throw 'Exact managed SSH command line was not recognized'
    }
    $launcherContent = Get-TunnelLauncherContent $invocation.CommandLine
    foreach ($launcherMarker in @(
        'Const retryDelayMilliseconds = 5000',
        'Do',
        'shell.Run ',
        'WScript.Sleep retryDelayMilliseconds',
        'Loop'
    )) {
        if (-not $launcherContent.Contains($launcherMarker)) {
            throw "Supervised tunnel launcher is missing: $launcherMarker"
        }
    }
    if ($launcherContent.Contains('WScript.Quit')) {
        throw 'Tunnel launcher still exits permanently after one SSH failure'
    }
    if ($launcherContent.Contains('statusPath') -or
        $launcherContent.Contains('Scripting.FileSystemObject')) {
        throw 'Tunnel launcher still writes an unused sidecar status file'
    }

    $behaviorLauncherPath = Join-Path $TemporaryRoot 'launcher-retry-behavior.vbs'
    $cmdPath = (Get-Command cmd.exe -ErrorAction Stop).Source
    $exitCommand = (ConvertTo-WindowsArgument $cmdPath) + ' /d /c exit 7'
    $behaviorContent = Get-TunnelLauncherContent $exitCommand 1000
    $unicodeEncoding = New-Object Text.UnicodeEncoding($false, $true)
    [IO.File]::WriteAllText($behaviorLauncherPath, ($behaviorContent + "`r`n"), $unicodeEncoding)
    $behaviorStartInfo = New-Object Diagnostics.ProcessStartInfo
    $behaviorStartInfo.FileName = (Get-Command cscript.exe -ErrorAction Stop).Source
    $behaviorStartInfo.Arguments = '//B //Nologo ' + (ConvertTo-WindowsArgument $behaviorLauncherPath)
    $behaviorStartInfo.UseShellExecute = $false
    $behaviorStartInfo.CreateNoWindow = $true
    $behaviorStartInfo.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden
    $behaviorProcess = New-Object Diagnostics.Process
    $behaviorStarted = $false
    try {
        $behaviorProcess.StartInfo = $behaviorStartInfo
        if (-not $behaviorProcess.Start()) {
            throw 'VBS retry behavior process did not start'
        }
        $behaviorStarted = $true
        Start-Sleep -Milliseconds 2500
        if ($behaviorProcess.HasExited) {
            throw 'VBS launcher exited instead of supervising the short-lived child command'
        }
    }
    finally {
        if ($behaviorStarted -and -not $behaviorProcess.HasExited) {
            $behaviorProcess.Kill()
            [void]$behaviorProcess.WaitForExit(2000)
        }
        $behaviorProcess.Dispose()
    }

    & {
        $functionNames = @(
            'Test-LocalTcpPort', 'Enter-ConfigMutationLock', 'Exit-ConfigMutationLock',
            'Get-RegisteredTaskFast', 'Start-TunnelTask'
        )
        $originalFunctions = @{}
        foreach ($functionName in $functionNames) {
            $originalFunctions[$functionName] = (Get-Command $functionName).ScriptBlock
        }
        try {
            $script:ReconciliationProbeAttempt = 0
            Set-Item Function:Test-LocalTcpPort -Value {
                param([string]$HostName, [int]$Port, [int]$TimeoutMilliseconds)
                $script:ReconciliationProbeAttempt++
                return $script:ReconciliationProbeAttempt -ge 3
            }
            $waitResult = Wait-LocalProxyForReconciliation `
                (New-DefaultConfig) -AttemptLimit 3 -DelayMilliseconds 0 -ConnectTimeoutMilliseconds 50
            if (-not $waitResult -or $script:ReconciliationProbeAttempt -ne 3) {
                throw 'Reconciliation did not stop probing when the local proxy became ready'
            }

            $script:ReconciliationProbeAttempt = 0
            Set-Item Function:Test-LocalTcpPort -Value {
                param([string]$HostName, [int]$Port, [int]$TimeoutMilliseconds)
                $script:ReconciliationProbeAttempt++
                return $false
            }
            $waitResult = Wait-LocalProxyForReconciliation `
                (New-DefaultConfig) -AttemptLimit 2 -DelayMilliseconds 0 -ConnectTimeoutMilliseconds 50
            if ($waitResult -or $script:ReconciliationProbeAttempt -ne 2) {
                throw 'Reconciliation local-proxy wait did not honor its retry bound'
            }

            $reconciliationConfig = New-DefaultConfig
            $stateNames = @('running', 'ready', 'disabled-task', 'missing')
            for ($stateIndex = 0; $stateIndex -lt $stateNames.Count; $stateIndex++) {
                Set-ConfigTarget $reconciliationConfig ([pscustomobject]@{
                    name = $stateNames[$stateIndex]
                    host = 'reconcile-' + $stateIndex + '.example.com'
                    user = 'reconcile-user' + $stateIndex
                    taskName = 'ReconcileTask' + $stateIndex
                    enabled = $true
                    sshPort = 22
                    identityFile = (Join-Path $TemporaryRoot ('reconcile-' + $stateIndex + '.ed25519'))
                    remoteProxyPort = 17897 + $stateIndex
                    noProxyExtra = @()
                })
            }
            $reconciliationPath = Join-Path $TemporaryRoot 'reconciliation-config.json'
            Save-ManagerConfig $reconciliationConfig $reconciliationPath

            $script:ReconciliationTaskStates = @{
                ReconcileTask0 = 4
                ReconcileTask1 = 3
                ReconcileTask2 = 1
            }
            $script:ReconciliationStarts = @()
            $script:ReconciliationLockCount = 0
            Set-Item Function:Test-LocalTcpPort -Value {
                param([string]$HostName, [int]$Port, [int]$TimeoutMilliseconds)
                return $true
            }
            Set-Item Function:Enter-ConfigMutationLock -Value {
                param([string]$Path, [int]$TimeoutMilliseconds = 30000)
                $script:ReconciliationLockCount++
                return [pscustomobject]@{}
            }
            Set-Item Function:Exit-ConfigMutationLock -Value { param($Mutex) }
            Set-Item Function:Get-RegisteredTaskFast -Value {
                param([string]$TaskName)
                if (-not $script:ReconciliationTaskStates.ContainsKey($TaskName)) {
                    return $null
                }
                return [pscustomobject]@{ State = $script:ReconciliationTaskStates[$TaskName] }
            }
            Set-Item Function:Start-TunnelTask -Value {
                param($ManagerConfig, $Target)
                $script:ReconciliationStarts += [string]$Target.name
                $script:ReconciliationTaskStates[[string]$Target.taskName] = 4
            }

            $null = Invoke-EnabledTargetReconciliation `
                -ConfigPath $reconciliationPath `
                -AttemptLimit 1 `
                -DelayMilliseconds 0 `
                -ConnectTimeoutMilliseconds 50 3> $null 6> $null
            if ($script:ReconciliationLockCount -ne 4 -or
                ($script:ReconciliationStarts -join ',') -ne 'ready,disabled-task') {
                throw 'Sequential reconciliation did not preserve target order and state decisions'
            }
        }
        finally {
            foreach ($functionName in $functionNames) {
                Set-Item -Path ("Function:$functionName") -Value $originalFunctions[$functionName]
            }
        }
    }

    foreach ($nearMiss in @(
        $invocation.CommandLine.Replace('-p 22', '-p 2200'),
        $invocation.CommandLine.Replace('identity with spaces', 'different identity'),
        $invocation.CommandLine.Replace('linuxuser@linux.example.com', 'other@linux.example.com')
    )) {
        if (Test-ManagedTunnelCommandLine $nearMiss $invocation) {
            throw "Unrelated SSH command line matched the managed tunnel: $nearMiss"
        }
    }
        $legacyCommandLine = ($invocation.LegacyArguments | ForEach-Object { ConvertTo-WindowsArgument ([string]$_) }) -join ' '
    if (-not (Test-ManagedTunnelCommandLine ("`"$($invocation.Executable)`" $legacyCommandLine") $invocation)) {
        throw 'Legacy pre-v1.2.1 tunnel command line (without -F none) was not recognized during upgrade shutdown'
    }
    $programFilesSsh = Join-Path $env:ProgramFiles 'OpenSSH\ssh.exe'
    if (-not (Test-ManagedTunnelCommandLine ("`"$programFilesSsh`" $legacyCommandLine") $invocation $programFilesSsh)) {
        throw 'Legacy tunnel running from ProgramFiles OpenSSH was not recognized during executable + argument upgrade migration'
    }
    $fakeVbsPath = Join-Path $TemporaryRoot 'legacy-launcher.vbs'
    $customLegacyExe = 'D:\Tools\OpenSSH\ssh.exe'
    [IO.File]::WriteAllText($fakeVbsPath, (Get-TunnelLauncherContent -SshCommandLine "`"$customLegacyExe`" $legacyCommandLine"), (New-Object Text.UTF8Encoding($false)))
    $origLauncherPathFn = (Get-Command Get-TunnelLauncherPath).ScriptBlock
    try {
        Set-Item Function:Get-TunnelLauncherPath -Value { param($Target) return $fakeVbsPath }
        $customInvocation = Get-TunnelSshInvocation $unicodeConfig $signatureTarget
        if (-not (Test-ManagedTunnelCommandLine ("`"$customLegacyExe`" $legacyCommandLine") $customInvocation $customLegacyExe)) {
            throw 'Custom SSH executable recorded in real VBS shell.Run launcher was not parsed or matched during upgrade'
        }
    }
    finally {
        Set-Item Function:Get-TunnelLauncherPath -Value $origLauncherPathFn
    }
    if (Test-ManagedTunnelCommandLine `
        $invocation.CommandLine `
        $invocation `
        'C:\Unrelated\ssh.exe') {
        throw 'SSH process from an unrelated executable path matched the managed tunnel'
    }

    $script:MockManagedProcessCall = 0
    $script:StoppedManagedProcessIds = @()
    function Get-ManagedTunnelProcesses {
        param($ManagerConfig, $Target)
        $script:MockManagedProcessCall++
        switch ($script:MockManagedProcessCall) {
            1 { return ,([pscustomobject]@{ ProcessId = 101 }) }
            2 { return ,([pscustomobject]@{ ProcessId = 102 }) }
            3 { return ,([pscustomobject]@{ ProcessId = 103 }) }
            default { return @() }
        }
    }
    function Stop-Process {
        [CmdletBinding()]
        param(
            [Parameter(Mandatory = $true)]
            [int[]]$Id,
            [switch]$Force
        )
        $script:StoppedManagedProcessIds += @($Id)
    }
    Stop-ManagedTunnelProcesses `
        $unicodeConfig `
        $signatureTarget `
        -TimeoutMilliseconds 100 `
        -QuietPeriodMilliseconds 0 `
        -PollMilliseconds 0
    if (($script:StoppedManagedProcessIds -join ',') -ne '101,102,103') {
        throw 'Managed tunnel cleanup did not drain processes that appeared during task shutdown'
    }

    $script:MockTaskExists = $true
    function Get-ScheduledTask {
        [CmdletBinding()]
        param([string]$TaskName)
        if ($script:MockTaskExists) {
            return [pscustomobject]@{
                TaskName = $TaskName
                State = 'Ready'
                Description = 'Managed by clash-ssh-proxy-bootstrap; target=signature-target; destination=linuxuser@linux.example.com'
                Actions = @()
            }
        }
        return $null
    }
    $previousTarget = $signatureTarget.PSObject.Copy()
    $previousTarget.taskName = 'PreviousTask'
    try {
        Assert-TunnelTaskTransitionAvailable $signatureTarget $null
        throw 'New-target task collision was accepted'
    }
    catch {
        if ($_.Exception.Message -eq 'New-target task collision was accepted') { throw }
    }
    try {
        Assert-TunnelTaskTransitionAvailable $signatureTarget $previousTarget
        throw 'Renamed-target task collision was accepted'
    }
    catch {
        if ($_.Exception.Message -eq 'Renamed-target task collision was accepted') { throw }
    }
    $previousTarget.taskName = $signatureTarget.taskName
    Assert-TunnelTaskTransitionAvailable $signatureTarget $previousTarget
    function Get-ScheduledTask {
        [CmdletBinding()]
        param([string]$TaskName)
        [pscustomobject]@{
            TaskName = $TaskName
            State = 'Ready'
            Description = 'Unrelated task'
            Actions = @()
        }
    }
    try {
        Assert-TunnelTaskTransitionAvailable $signatureTarget $previousTarget
        throw 'Unowned same-name task collision was accepted'
    }
    catch {
        if ($_.Exception.Message -eq 'Unowned same-name task collision was accepted') { throw }
    }
    $script:MockTaskExists = $false
    function Get-ScheduledTask {
        [CmdletBinding()]
        param([string]$TaskName)
        return $null
    }
    Assert-TunnelTaskTransitionAvailable $signatureTarget $null
    $renamedTarget = $signatureTarget.PSObject.Copy()
    $renamedTarget.taskName = 'ReplacementTask'
    $previousTarget.taskName = 'UnownedPreviousTask'
    function Get-ScheduledTask {
        [CmdletBinding()]
        param([string]$TaskName)
        if ($TaskName -eq 'UnownedPreviousTask') {
            return [pscustomobject]@{
                TaskName = $TaskName
                State = 'Ready'
                Description = 'Unrelated task'
                Actions = @()
            }
        }
        return $null
    }
    try {
        Assert-TunnelTaskTransitionAvailable $renamedTarget $previousTarget
        throw 'Unowned previous task was accepted during rename'
    }
    catch {
        if ($_.Exception.Message -eq 'Unowned previous task was accepted during rename') { throw }
    }
    Remove-Item Function:Get-ScheduledTask
}

& {
    . $ManagerPath help *> $null
    $functionNames = @(
        'Read-ManagerConfig', 'Start-TunnelTask', 'Stop-TunnelTask',
        'Save-ManagerConfig'
    )
    $originalFunctions = @{}
    foreach ($functionName in $functionNames) {
        $originalFunctions[$functionName] = (Get-Command $functionName).ScriptBlock
    }

    try {
        $script:AccessEvents = New-Object 'System.Collections.Generic.List[string]'
        $script:AccessConfig = $null
        $script:SavedAccessConfig = $null
        $script:FailAccessSave = $false
        Set-Item Function:Read-ManagerConfig -Value {
            param([string]$Path, [switch]$AllowMissing)
            return Copy-ManagerConfig $script:AccessConfig
        }
        Set-Item Function:Start-TunnelTask -Value {
            param($ManagerConfig, $Target)
            [void]$script:AccessEvents.Add('start')
        }
        Set-Item Function:Stop-TunnelTask -Value {
            param($ManagerConfig, $Target, [switch]$Disable, [switch]$AllowMissing)
            [void]$script:AccessEvents.Add("stop:$([bool]$Disable):$([bool]$AllowMissing)")
        }
        Set-Item Function:Save-ManagerConfig -Value {
            param($ManagerConfig, [string]$Path)
            [void]$script:AccessEvents.Add('save')
            if ($script:FailAccessSave) { throw 'injected access save failure' }
            $script:SavedAccessConfig = Copy-ManagerConfig $ManagerConfig
        }

        $target = [pscustomobject]@{
            id = 'tgt-access'
            name = 'access-target'
            host = 'linux.example.com'
            user = 'linuxuser'
            taskName = 'AccessTask'
            enabled = $false
            sshPort = 22
            identityFile = '~/.ssh/id_ed25519'
            identityManaged = $false
            remoteProxyPort = 17897
            noProxyExtra = @()
        }
        $script:AccessConfig = New-DefaultConfig
        Set-ConfigTarget $script:AccessConfig $target
        Enable-TargetAccess -ConfigPath 'behavior-only.json' -TargetName $target.name *> $null
        if (($script:AccessEvents -join '|') -ne 'start|save' -or
            -not [bool]$script:SavedAccessConfig.targets[0].enabled) {
            throw 'Enable access did not start before saving the enabled state'
        }

        $script:AccessEvents.Clear()
        $script:AccessConfig.targets[0].enabled = $false
        $script:FailAccessSave = $true
        $saveFailed = $false
        try {
            Enable-TargetAccess -ConfigPath 'behavior-only.json' -TargetName $target.name *> $null
        }
        catch {
            $saveFailed = $_.Exception.Message -eq 'injected access save failure'
        }
        if (-not $saveFailed -or
            ($script:AccessEvents -join '|') -ne 'start|save|stop:True:False') {
            throw 'Enable access did not roll back a newly enabled task after save failure'
        }

        $script:AccessEvents.Clear()
        $script:FailAccessSave = $false
        $script:AccessConfig.targets[0].enabled = $true
        Disable-TargetAccess -ConfigPath 'behavior-only.json' -TargetName $target.name *> $null
        if (($script:AccessEvents -join '|') -ne 'stop:True:True|save' -or
            [bool]$script:SavedAccessConfig.targets[0].enabled) {
            throw 'Disable access did not stop locally before saving the disabled state'
        }
    }
    finally {
        foreach ($functionName in $functionNames) {
            Set-Item -Path ("Function:$functionName") -Value $originalFunctions[$functionName]
        }
    }
}

& {
    . $ManagerPath help *> $null
    $functionNames = @(
        'Assert-Administrator', 'Assert-ClientTools', 'Assert-IdentityFile',
        'Test-LocalTcpPort', 'Get-RegisteredTaskFast',
        'Get-RegisteredTaskStateFast', 'Test-RegisteredTunnelTaskOwnedByTarget',
        'Wait-ManagedTunnelProcess', 'Test-RemoteConnection',
        'Stop-ManagedTunnelProcesses', 'Invoke-RemoteProxyProbe'
    )
    $mockedCommandNames = @('Get-ScheduledTask', 'Stop-ScheduledTask', 'Disable-ScheduledTask')
    $originalFunctions = @{}
    foreach ($functionName in $functionNames) {
        $originalFunctions[$functionName] = (Get-Command $functionName).ScriptBlock
    }

    try {
        $script:FastPathEvents = New-Object 'System.Collections.Generic.List[string]'
        $script:FastPathTask = $null
        $script:RemoteProbeCount = 0
        Set-Item Function:Assert-Administrator -Value {}
        Set-Item Function:Assert-ClientTools -Value {}
        Set-Item Function:Assert-IdentityFile -Value { param($Target) }
        Set-Item Function:Test-LocalTcpPort -Value {
            param([string]$HostName, [int]$Port, [int]$TimeoutMilliseconds)
            return $true
        }
        Set-Item Function:Get-RegisteredTaskFast -Value {
            param([string]$TaskName)
            return $script:FastPathTask
        }
        Set-Item Function:Get-RegisteredTaskStateFast -Value {
            param($Task)
            return 'Running'
        }
        Set-Item Function:Test-RegisteredTunnelTaskOwnedByTarget -Value {
            param($Task, $Target)
            return $true
        }
        Set-Item Function:Wait-ManagedTunnelProcess -Value {
            param($ManagerConfig, $Target, [int]$TimeoutSeconds)
            [void]$script:FastPathEvents.Add('wait-process')
            return $true
        }
        Set-Item Function:Test-RemoteConnection -Value {
            throw 'Fast-path operation unexpectedly performed a second SSH probe'
        }
        Set-Item Function:Stop-ManagedTunnelProcesses -Value {
            param($ManagerConfig, $Target)
            [void]$script:FastPathEvents.Add('drain-processes')
        }
        Set-Item Function:Invoke-RemoteProxyProbe -Value {
            param($Target)
            $script:RemoteProbeCount++
            return 1
        }
        Set-Item Function:Get-ScheduledTask -Value {
            throw 'Fast-path operation unexpectedly used the ScheduledTasks cmdlets'
        }
        Set-Item Function:Stop-ScheduledTask -Value {
            throw 'Fast disable unexpectedly used Stop-ScheduledTask'
        }
        Set-Item Function:Disable-ScheduledTask -Value {
            throw 'Fast disable unexpectedly used Disable-ScheduledTask'
        }

        $managerConfig = New-DefaultConfig
        $target = [pscustomobject]@{
            id = 'tgt-fast-path'
            name = 'fast-path'
            host = 'linux.example.com'
            user = 'linuxuser'
            taskName = 'FastPathTask'
            enabled = $true
            sshPort = 22
            identityFile = '~/.ssh/id_ed25519'
            identityManaged = $false
            remoteProxyPort = 17897
            noProxyExtra = @()
        }

        $startTask = [pscustomobject]@{ Enabled = $false }
        Add-Member -InputObject $startTask -MemberType ScriptMethod -Name Run -Value {
            param($Argument)
            [void]$script:FastPathEvents.Add('run-task')
        }
        $script:FastPathTask = $startTask
        Start-TunnelTask $managerConfig $target
        if (-not [bool]$startTask.Enabled -or
            ($script:FastPathEvents -join '|') -ne 'run-task|wait-process') {
            throw "Enable fast path performed unexpected work: $($script:FastPathEvents -join '|')"
        }

        $script:FastPathEvents.Clear()
        $stopTask = [pscustomobject]@{ Enabled = $true }
        Add-Member -InputObject $stopTask -MemberType ScriptMethod -Name Stop -Value {
            param($Flags)
            [void]$script:FastPathEvents.Add('stop-task')
        }
        $script:FastPathTask = $stopTask
        Stop-TunnelTask $managerConfig $target -Disable
        if ([bool]$stopTask.Enabled -or
            ($script:FastPathEvents -join '|') -ne 'stop-task|drain-processes') {
            throw "Disable fast path performed unexpected work: $($script:FastPathEvents -join '|')"
        }

        $script:FastPathTask = [pscustomobject]@{ Enabled = $true }
        $status = @(Get-TargetStatus $managerConfig -TargetName '')
        if ($status.Count -ne 0) {
            throw 'Empty manager status unexpectedly returned targets'
        }
        Set-ConfigTarget $managerConfig $target
        $status = @(Get-TargetStatus $managerConfig -TargetName $target.name)
        if ($status.Count -ne 1 -or
            $status[0].SSH -ne 'OK' -or
            $status[0].Proxy -ne 'FAIL' -or
            $script:RemoteProbeCount -ne 1 -or
            $null -eq $status[0].DurationMs -or
            [string]::IsNullOrWhiteSpace([string]$status[0].CheckedAt)) {
            throw 'Enabled status did not use exactly one proxy probe with timing metadata'
        }
    }
    finally {
        foreach ($commandName in $mockedCommandNames) {
            Remove-Item -Path ("Function:$commandName") -ErrorAction SilentlyContinue
        }
        foreach ($functionName in $functionNames) {
            Set-Item -Path ("Function:$functionName") -Value $originalFunctions[$functionName]
        }
    }
}

& {
    . $ManagerPath help *> $null
    $script:LifecycleEvents = New-Object 'System.Collections.Generic.List[string]'
    $script:StartShouldFail = $false
    $script:CapturedRestartCount = $null
    $script:CapturedLogonDelay = $null
    $script:CapturedLogonEnabled = $null
    $functionNames = @(
        'Assert-Administrator', 'Assert-TunnelTaskTransitionAvailable',
        'Get-TunnelSshInvocation', 'Write-TunnelLauncher', 'Stop-TunnelTask',
        'Remove-TunnelTaskRegistration', 'Remove-TunnelLauncher'
    )
    $originalFunctions = @{}
    foreach ($functionName in $functionNames) {
        $originalFunctions[$functionName] = (Get-Command $functionName).ScriptBlock
    }

    try {
        Set-Item Function:Assert-Administrator -Value {}
        Set-Item Function:Assert-TunnelTaskTransitionAvailable -Value {
            param($Target, $PreviousTarget)
        }
        Set-Item Function:Get-TunnelSshInvocation -Value {
            param($ManagerConfig, $Target)
            [pscustomobject]@{
                Executable = 'C:\Windows\System32\OpenSSH\ssh.exe'
                Arguments = @('-N')
                CommandLine = 'ssh.exe -N'
            }
        }
        Set-Item Function:Write-TunnelLauncher -Value {
            param($Target, [string]$SshCommandLine)
            [void]$script:LifecycleEvents.Add("write:$($Target.taskName)")
            return 'C:\ProgramData\ClashSshProxy\tasks\target.vbs'
        }
        Set-Item Function:Stop-TunnelTask -Value {
            param($ManagerConfig, $Target, [switch]$Disable, [switch]$AllowMissing)
            [void]$script:LifecycleEvents.Add("stop:$($Target.taskName)")
        }
        Set-Item Function:Remove-TunnelTaskRegistration -Value {
            param([string]$TaskName)
            [void]$script:LifecycleEvents.Add("remove:$TaskName")
        }
        Set-Item Function:Remove-TunnelLauncher -Value {
            param($Target)
            [void]$script:LifecycleEvents.Add("launcher-remove:$($Target.taskName)")
        }
        function New-ScheduledTaskAction { param($Execute, $Argument) [pscustomobject]@{} }
        function New-ScheduledTaskTrigger {
            param([switch]$AtLogOn, $User)
            [pscustomobject]@{ Delay = $null; Enabled = $true }
        }
        function New-ScheduledTaskPrincipal { param($UserId, $LogonType, $RunLevel) [pscustomobject]@{} }
        function New-ScheduledTaskSettingsSet {
            param(
                $RestartCount, $RestartInterval, $ExecutionTimeLimit, $MultipleInstances,
                [switch]$AllowStartIfOnBatteries, [switch]$DontStopIfGoingOnBatteries,
                [switch]$StartWhenAvailable
            )
            $script:CapturedRestartCount = $RestartCount
            [pscustomobject]@{}
        }
        function New-ScheduledTask {
            param($Action, $Trigger, $Principal, $Settings, $Description)
            $script:CapturedLogonDelay = $Trigger.Delay
            $script:CapturedLogonEnabled = $Trigger.Enabled
            [pscustomobject]@{}
        }
        function Register-ScheduledTask {
            param([string]$TaskName, $InputObject, [switch]$Force)
            [void]$script:LifecycleEvents.Add("register:$TaskName")
        }
        function Disable-ScheduledTask { param([string]$TaskName) }
        function Start-ScheduledTask {
            param([string]$TaskName)
            [void]$script:LifecycleEvents.Add("start:$TaskName")
            if ($script:StartShouldFail) { throw 'injected start failure' }
        }
        function Get-ScheduledTask {
            [CmdletBinding()]
            param([string]$TaskName)
            [pscustomobject]@{ TaskName = $TaskName; State = 'Running' }
        }

        $managerConfig = New-DefaultConfig
        $oldTarget = [pscustomobject]@{
            name = 'lifecycle'; host = 'linux.example.com'; user = 'linuxuser'
            taskName = 'OldTask'; enabled = $true; sshPort = 22
            identityFile = '~/.ssh/id_ed25519'; remoteProxyPort = 17897; noProxyExtra = @()
        }
        $newTarget = $oldTarget.PSObject.Copy()
        $newTarget.taskName = 'NewTask'
        Register-TunnelTask $managerConfig $newTarget $managerConfig $oldTarget
        if ($script:CapturedRestartCount -ne 255 -or $script:CapturedLogonDelay -ne 'PT15S' -or $script:CapturedLogonEnabled -ne $true) {
            throw 'Tunnel task does not use a schema-safe restart count, fixed logon delay, and default autoStart=true'
        }
        $expectedOrder = @('stop:OldTask', 'remove:OldTask', 'write:NewTask', 'register:NewTask', 'start:NewTask')
        if (($script:LifecycleEvents -join '|') -ne ($expectedOrder -join '|')) {
            throw "Task rename did not migrate in order: $($script:LifecycleEvents -join '|')"
        }

        $autoStartOffConfig = Copy-ManagerConfig $managerConfig
        Set-ManagerAutoStartSetting -ManagerConfig $autoStartOffConfig -Enabled $false
        $script:CapturedLogonEnabled = $null
        Register-TunnelTask $autoStartOffConfig $newTarget $autoStartOffConfig $newTarget
        if ($script:CapturedLogonEnabled -ne $false -or $script:CapturedLogonDelay -ne 'PT15S') {
            throw 'Tunnel task registration did not respect settings.autoStart=false'
        }

        $script:LifecycleEvents.Clear()
        Disable-FailedTunnelInstall `
            $managerConfig $oldTarget $oldTarget `
            -CurrentTaskRegistered -LauncherWritten
        $sameNameCleanup = @('stop:OldTask', 'remove:OldTask', 'launcher-remove:OldTask')
        if (($script:LifecycleEvents -join '|') -ne ($sameNameCleanup -join '|')) {
            throw "Same-name failed replacement was not removed safely: $($script:LifecycleEvents -join '|')"
        }

        $script:LifecycleEvents.Clear()
        $script:StartShouldFail = $true
        $failedTarget = $oldTarget.PSObject.Copy()
        $failedTarget.taskName = 'FailedTask'
        try {
            Register-TunnelTask $managerConfig $failedTarget $managerConfig $oldTarget
            throw 'Injected task registration failure was swallowed'
        }
        catch {
            if ($_.Exception.Message -eq 'Injected task registration failure was swallowed') { throw }
        }
        foreach ($requiredEvent in @(
            'stop:OldTask', 'remove:OldTask', 'register:FailedTask',
            'stop:FailedTask', 'remove:FailedTask', 'launcher-remove:FailedTask'
        )) {
            if ($script:LifecycleEvents -notcontains $requiredEvent) {
                throw "Failed task registration did not clean up: $requiredEvent"
            }
        }
    }
    finally {
        foreach ($functionName in @(
            'New-ScheduledTaskAction', 'New-ScheduledTaskTrigger', 'New-ScheduledTaskPrincipal',
            'New-ScheduledTaskSettingsSet', 'New-ScheduledTask', 'Register-ScheduledTask',
            'Disable-ScheduledTask', 'Start-ScheduledTask', 'Get-ScheduledTask'
        )) {
            Remove-Item -Path ("Function:$functionName") -ErrorAction SilentlyContinue
        }
        foreach ($functionName in $functionNames) {
            Set-Item -Path ("Function:$functionName") -Value $originalFunctions[$functionName]
        }
    }
}

& {
    . $ManagerPath help *> $null
    $script:InstallEvents = New-Object 'System.Collections.Generic.List[string]'
    $functionNames = @(
        'Assert-Administrator', 'Assert-TunnelTaskTransitionAvailable',
        'Assert-ClientTools', 'Assert-IdentityFile', 'Test-LocalTcpPort',
        'Test-RemoteConnection', 'Test-RemoteManagedInstallation',
        'Assert-RemoteProxyPortAvailable',
        'Install-RemoteFiles', 'Register-TunnelTask',
        'Wait-RemoteProxy', 'Disable-FailedTunnelInstall',
        'Remove-NewRemoteInstallationAfterFailure', 'Restore-PreviousTargetState', 'Write-Step'
    )
    $originalFunctions = @{}
    foreach ($functionName in $functionNames) {
        $originalFunctions[$functionName] = (Get-Command $functionName).ScriptBlock
    }
    try {
        Set-Item Function:Assert-Administrator -Value {
            [void]$script:InstallEvents.Add('administrator')
        }
        Set-Item Function:Assert-TunnelTaskTransitionAvailable -Value {
            param($Target, $PreviousTarget)
            [void]$script:InstallEvents.Add('task-preflight')
        }
        Set-Item Function:Assert-ClientTools -Value {
            [void]$script:InstallEvents.Add('client-tools')
        }
        Set-Item Function:Assert-IdentityFile -Value {
            param($Target)
            [void]$script:InstallEvents.Add('identity')
        }
        Set-Item Function:Test-LocalTcpPort -Value {
            param([string]$HostName, [int]$Port)
            [void]$script:InstallEvents.Add('local-proxy')
            return $true
        }
        Set-Item Function:Test-RemoteConnection -Value {
            param($Target)
            [void]$script:InstallEvents.Add('ssh')
            return $true
        }
        Set-Item Function:Test-RemoteManagedInstallation -Value {
            param($Target)
            [void]$script:InstallEvents.Add('remote-state')
            return $false
        }
        $script:FailPortPreflight = $false
        Set-Item Function:Assert-RemoteProxyPortAvailable -Value {
            param($Target)
            [void]$script:InstallEvents.Add('port-preflight')
            if ($script:FailPortPreflight) {
                throw (New-ManagerActionException 'REMOTE_PROXY_PORT_IN_USE' 'Port is occupied' `
                    @{ host = $Target.host; port = $Target.remoteProxyPort })
            }
        }
        Set-Item Function:Install-RemoteFiles -Value {
            param($Target)
            [void]$script:InstallEvents.Add('remote-install')
        }
        Set-Item Function:Register-TunnelTask -Value {
            param($ManagerConfig, $Target, $PreviousManagerConfig, $PreviousTarget)
            [void]$script:InstallEvents.Add('task-register')
        }
        Set-Item Function:Wait-RemoteProxy -Value {
            param($Target)
            [void]$script:InstallEvents.Add('proxy-verify')
            return $false
        }
        Set-Item Function:Disable-FailedTunnelInstall -Value {
            param(
                $ManagerConfig, $Target, $PreviousTarget,
                [switch]$CurrentTaskRegistered, [switch]$LauncherWritten
            )
            [void]$script:InstallEvents.Add('local-cleanup')
        }
        Set-Item Function:Remove-NewRemoteInstallationAfterFailure -Value {
            param($Target)
            [void]$script:InstallEvents.Add('remote-rollback')
        }
        Set-Item Function:Restore-PreviousTargetState -Value {
            param($PreviousManagerConfig, $PreviousTarget, [switch]$RestoreRemote, [switch]$RestoreLocal)
            [void]$script:InstallEvents.Add('restore-previous')
        }
        Set-Item Function:Write-Step -Value { param([string]$Message) }

        $managerConfig = New-DefaultConfig
        $target = [pscustomobject]@{
            name = 'install-failure'; host = 'linux.example.com'; user = 'linuxuser'
            taskName = 'InstallFailureTask'; enabled = $true; sshPort = 22
            identityFile = '~/.ssh/id_ed25519'; remoteProxyPort = 17897; noProxyExtra = @()
        }
        try {
            Install-Target $managerConfig $target $null $null
            throw 'Injected proxy verification failure was swallowed'
        }
        catch {
            if ($_.Exception.Message -eq 'Injected proxy verification failure was swallowed') { throw }
            if ($_.Exception.Data['ManagerErrorCode'] -ne 'PROXY_VERIFICATION_FAILED') {
                throw 'Proxy verification failure lost its structured error code'
            }
        }
        $expectedEvents = @(
            'administrator', 'task-preflight', 'client-tools', 'identity',
            'local-proxy', 'ssh', 'remote-state', 'port-preflight', 'remote-install', 'task-register',
            'proxy-verify', 'local-cleanup', 'remote-rollback'
        )
        if (($script:InstallEvents -join '|') -ne ($expectedEvents -join '|')) {
            throw "Install preflight or rollback order was wrong: $($script:InstallEvents -join '|')"
        }

        $script:InstallEvents.Clear()
        $script:FailPortPreflight = $true
        try {
            Install-Target $managerConfig $target $null $null
            throw 'Occupied remote port was accepted'
        }
        catch {
            if ($_.Exception.Data['ManagerErrorCode'] -ne 'REMOTE_PROXY_PORT_IN_USE') { throw }
        }
        $expectedEvents = @('administrator', 'task-preflight', 'client-tools', 'identity', 'local-proxy', 'ssh', 'remote-state', 'port-preflight')
        if (($script:InstallEvents -join '|') -ne ($expectedEvents -join '|')) {
            throw 'Occupied port preflight modified an installation or scheduled task'
        }

        $script:InstallEvents.Clear()
        try { Install-Target $managerConfig $target $managerConfig $target }
        catch {
            if ($_.Exception.Data['ManagerErrorCode'] -ne 'PROXY_VERIFICATION_FAILED') { throw }
        }
        if ($script:InstallEvents.Contains('port-preflight')) {
            throw 'Updating a target treated its own running tunnel as a port conflict'
        }
        if ($script:InstallEvents -notcontains 'restore-previous' -or $script:InstallEvents.Contains('remote-rollback')) {
            throw "Failed update did not invoke Restore-PreviousTargetState: $($script:InstallEvents -join '|')"
        }
        foreach ($fieldName in @('host', 'user')) {
            $script:InstallEvents.Clear()
            $changedTarget = $target.PSObject.Copy()
            $changedTarget.$fieldName = "changed-$fieldName.example.com"
            $connectionChangeError = $null
            try { Install-Target $managerConfig $changedTarget $managerConfig $target }
            catch { $connectionChangeError = $_.Exception.Data['ManagerErrorCode'] }
            if ($connectionChangeError -ne 'TARGET_CONNECTION_CHANGE_NOT_SUPPORTED' -or $script:InstallEvents.Count -ne 0) {
                throw 'A connection change reached tools, network, remote files, or scheduled tasks'
            }
        }
    }
    finally {
        foreach ($functionName in $functionNames) {
            Set-Item -Path ("Function:$functionName") -Value $originalFunctions[$functionName]
        }
    }
}

& {
    . $ManagerPath help *> $null
    . (Join-Path (Split-Path -Parent $ManagerPath) 'src/ui/Http.ps1')
    $target = [pscustomobject]@{ host = 'linux.example.com'; remoteProxyPort = 17897 }
    function Invoke-RemoteProbe { param($Target, $RemoteCommand) return $script:PortProbeExit }
    $script:PortProbeExit = 0
    Assert-RemoteProxyPortAvailable $target
    foreach ($failure in @(
        @{ Exit = 98; Code = 'REMOTE_PROXY_PORT_IN_USE' },
        @{ Exit = 255; Code = 'REMOTE_PROXY_PORT_CHECK_FAILED' },
        @{ Exit = 3; Code = 'REMOTE_PROXY_PORT_CHECK_FAILED' }
    )) {
        $script:PortProbeExit = $failure.Exit
        $body = $null
        try { Assert-RemoteProxyPortAvailable $target }
        catch { $body = ConvertTo-ManagerApiError $_.Exception }
        if ($null -eq $body -or $body.code -ne $failure.Code -or
            $body.details.host -ne $target.host -or $body.details.port -ne 17897) {
            throw 'Remote port failure did not preserve its structured details for the UI'
        }
    }
    $ordinaryError = ConvertTo-ManagerApiError (New-Object InvalidOperationException('ordinary error'))
    if ($ordinaryError.error -ne 'ordinary error' -or $ordinaryError.Contains('code')) {
        throw 'Ordinary manager errors were changed by structured error handling'
    }

    $sshBootstrapSource = Read-Utf8TextFile (Join-Path (Split-Path -Parent $ManagerPath) 'src/manager/SshBootstrap.ps1')
    if ($sshBootstrapSource -notmatch 'yes/no/\[fingerprint\]' -or
        $sshBootstrapSource -notmatch 'Wait for the password prompt') {
        throw 'Interactive SSH bootstrap no longer warns about first-time host trust confirmation before password input'
    }

    $bridgeTokens = $null
    $bridgeErrors = $null
    $bridgeAst = [Management.Automation.Language.Parser]::ParseFile(
        (Join-Path (Split-Path -Parent $ManagerPath) 'src/ui/Bridge.ps1'),
        [ref]$bridgeTokens, [ref]$bridgeErrors
    )
    foreach ($bridgeFunctionName in @('Get-PropertyValue', 'Get-TargetCommandParameters', 'Invoke-ApiAction')) {
        $bridgeFunction = $bridgeAst.Find({
            param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $bridgeFunctionName
        }, $true)
        Invoke-Expression $bridgeFunction.Extent.Text
    }
    $script:CapturedRemoveParams = $null
    function Add-WebLog { param($Message, $Tone) }
    function Invoke-ManagerCommand {
        param([string]$Command, [hashtable]$Parameters = @{})
        $script:CapturedRemoveParams = @{ Command = $Command; Parameters = $Parameters }
        return 'Removed offline-target.'
    }
    $removeResponse = Invoke-ApiAction ([pscustomobject]@{
        command = 'remove'
        target = [pscustomobject]@{ id = 'tgt-1'; name = 'offline-target' }
        deleteIdentityFile = $false
        skipRemoteUninstall = $true
    })
    if (-not $removeResponse.ok -or
        $script:CapturedRemoveParams.Command -ne 'remove' -or
        $script:CapturedRemoveParams.Parameters.SkipRemoteUninstall -ne $true -or
        $script:CapturedRemoveParams.Parameters.ContainsKey('DeleteIdentityFile')) {
        throw 'React bridge did not forward SkipRemoteUninstall cleanly on offline target removal'
    }

    # Verify bootstrap identity path hardening, doctor diagnostics, and UI configError reporting.
    $tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("clash-ssh-hardening-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null
    try {
        $dummyTarget = [pscustomobject]@{ id = 'tgt-11111111111111111111111111111111'; name = 'edge'; identityFile = (Join-Path $tempRoot 'target.ed25519') }
        foreach ($badBootstrap in @('', '\\attacker.example\share\key', (Join-Path $tempRoot 'missing.key'))) {
            $caughtCode = ''
            try { Assert-BootstrapIdentityPath -BootstrapIdentityFile $badBootstrap -Target $dummyTarget | Out-Null }
            catch { $caughtCode = [string]$_.Exception.Data['ManagerErrorCode'] }
            if ($caughtCode -ne 'BOOTSTRAP_IDENTITY_INVALID') {
                throw "Expected BOOTSTRAP_IDENTITY_INVALID for '$badBootstrap', got '$caughtCode'"
            }
        }
        $notAKeyPath = Join-Path $tempRoot 'not-a-key.txt'
        [IO.File]::WriteAllText($notAKeyPath, 'hello world')
        $nonKeyCode = ''
        try { Assert-BootstrapIdentityPath -BootstrapIdentityFile $notAKeyPath -Target $dummyTarget | Out-Null }
        catch { $nonKeyCode = [string]$_.Exception.Data['ManagerErrorCode'] }
        if ($nonKeyCode -ne 'BOOTSTRAP_IDENTITY_INVALID') {
            throw 'Non-private-key file was not rejected by Assert-BootstrapIdentityPath'
        }
        $fakeKeyPath = Join-Path $tempRoot 'bootstrap.key'
        [IO.File]::WriteAllText($fakeKeyPath, ('-----BEG' + 'IN TEST PRIVATE KEY-----' + "`nbody`n-----END TEST PRIVATE KEY-----`n"))
        $resolvedBootstrap = Assert-BootstrapIdentityPath -BootstrapIdentityFile $fakeKeyPath -Target $dummyTarget
        if ($resolvedBootstrap -ne [IO.Path]::GetFullPath($fakeKeyPath)) {
            throw 'Valid bootstrap identity path did not resolve cleanly'
        }
        $crossProfileCode = ''
        try { Assert-UiBootstrapIdentityPath 'C:\Windows\System32\drivers\etc\hosts' | Out-Null }
        catch { $crossProfileCode = [string]$_.Exception.Data['ManagerErrorCode'] }
        if ($crossProfileCode -ne 'BOOTSTRAP_IDENTITY_INVALID') {
            throw 'UI bootstrap identity check did not reject paths outside the user profile'
        }

        $dupConfigPath = Join-Path $tempRoot 'dup-config.json'
        $dupJson = '{"version":1,"proxy":{"localHost":"127.0.0.1","localPort":7897},"defaults":{"sshPort":22,"identityFile":"~/.ssh/id_ed25519","remoteProxyPort":17897,"noProxyExtra":[]},"targets":[{"name":"a","host":"203.0.113.10","user":"u1","taskName":"ClashProxyTo-a","identityFile":"C:\\shared.key"},{"name":"b","host":"203.0.113.11","user":"u2","taskName":"ClashProxyTo-b","identityFile":"C:\\shared.key"}]}'
        [IO.File]::WriteAllText($dupConfigPath, $dupJson, (New-Object Text.UTF8Encoding($false)))
        $configErr = Get-ManagerConfigValidationState -ConfigPath $dupConfigPath -ManagerPath $ManagerPath
        if ($null -eq $configErr -or $configErr.code -ne 'DUPLICATE_IDENTITY') {
            throw 'Get-ManagerConfigValidationState did not surface DUPLICATE_IDENTITY'
        }
        $doctorJson = & $ManagerPath doctor -Config $dupConfigPath -Json
        $doctorParsed = $doctorJson | ConvertFrom-Json
        if ($doctorParsed.ok -ne $false -or $doctorParsed.data.config.valid -ne $false -or $doctorParsed.data.config.errorCode -ne 'DUPLICATE_IDENTITY') {
            throw "doctor -Json did not report invalid duplicate-identity config: $doctorJson"
        }

        $validConfigPath = Join-Path $tempRoot 'valid-config.json'
        $keysDir = Join-Path $tempRoot 'keys'
        New-Item -ItemType Directory -Path $keysDir -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $keysDir 'tgt-orphan.ed25519'), 'orphan')
        $validJson = '{"version":1,"proxy":{"localHost":"127.0.0.1","localPort":7897},"defaults":{"sshPort":22,"identityFile":"~/.ssh/id_ed25519","remoteProxyPort":17897,"noProxyExtra":[]},"targets":[]}'
        [IO.File]::WriteAllText($validConfigPath, $validJson, (New-Object Text.UTF8Encoding($false)))
        $validateJson = & $ManagerPath validate-config -Config $validConfigPath -Json
        $validateParsed = $validateJson | ConvertFrom-Json
        if (-not $validateParsed.ok -or $validateParsed.command -ne 'validate-config') {
            throw "validate-config -Json returned unexpected payload: $validateJson"
        }
        $validDoctor = (& $ManagerPath doctor -Config $validConfigPath -Json) | ConvertFrom-Json
        if (-not $validDoctor.data.config.valid -or @($validDoctor.data.orphanKeys).Count -ne 1 -or
            $validDoctor.data.settings.autoStart -ne $true) {
            throw 'doctor -Json did not report orphan managed keys or default settings.autoStart accurately'
        }
        $validConfigErr = Get-ManagerConfigValidationState -ConfigPath $validConfigPath -ManagerPath $ManagerPath
        if ($null -ne $validConfigErr) {
            throw 'Get-ManagerConfigValidationState reported an error for a valid config'
        }

        # Verify commercial tray icon helpers, modern menu renderer, and close-to-tray checks.
        . (Join-Path (Split-Path -Parent $ManagerPath) 'src/ui/Bootstrap.ps1')
        Initialize-ModernTrayTypes
        $testRenderer = New-Object ClashSshProxyMenuRenderer($true)
        if ($null -eq $testRenderer) { throw 'Modern tray menu renderer failed to instantiate' }
        $glyph = New-TrayMenuGlyph 'home' $true
        try { if ($glyph.Width -ne 16 -or $glyph.Height -ne 16) { throw 'Tray glyph dimensions were unexpected' } }
        finally { $glyph.Dispose() }
        $iconGraphic = New-ManagerTrayIconGraphic
        try {
            if ($null -eq $iconGraphic.Icon -or $iconGraphic.Handle -eq [IntPtr]::Zero) {
                throw 'Tray icon graphic was not created cleanly'
            }
        }
        finally {
            if ($null -ne $iconGraphic.Icon) { $iconGraphic.Icon.Dispose() }
            Remove-NativeIconHandle $iconGraphic.Handle
        }
        $script:TrayState = @{ LastWindowClosedAt = $null; ExitRequested = $false }
        Register-ManagerWindowClosed
        if ($null -eq $script:TrayState.LastWindowClosedAt -or $script:TrayState.ExitRequested) {
            throw 'Register-ManagerWindowClosed unexpectedly requested host exit instead of keeping resident tray'
        }
        Clear-ManagerWindowClosed
        if ($null -ne $script:TrayState.LastWindowClosedAt) {
            throw 'Clear-ManagerWindowClosed did not clear LastWindowClosedAt on browser activity'
        }
        $script:TrayState = $null

        # Verify GitHub Release update version comparison, URL allowlist, negative backoff, and local cache behavior.
        . (Join-Path (Split-Path -Parent $ManagerPath) 'src/ui/UpdateCheck.ps1')
        $repoRootForUpdate = Split-Path -Parent $ManagerPath
        $expectedRepoVersion = (Get-Content -Raw -LiteralPath (Join-Path $repoRootForUpdate 'VERSION')).Trim()
        if ((ConvertTo-NormalizedReleaseVersion 'v1.2.0') -ne '1.2.0' -or
            $null -ne (ConvertTo-NormalizedReleaseVersion 'v1.2.0-beta.1') -or
            $null -ne (ConvertTo-NormalizedReleaseVersion 'invalid')) {
            throw 'ConvertTo-NormalizedReleaseVersion did not normalize or reject release tags properly'
        }
        if (-not (Test-NewerManagerVersion '1.3.0' '1.2.0') -or
            (Test-NewerManagerVersion '1.2.0' '1.2.0') -or
            (Test-NewerManagerVersion '1.1.9' '1.2.0')) {
            throw 'Test-NewerManagerVersion returned an unexpected version comparison result'
        }
        if ((Resolve-SafeReleaseUrl 'https://evil.example/Scrates1/clash-ssh-proxy-bootstrap/releases/tag/v1.3.0') -ne 'https://github.com/Scrates1/clash-ssh-proxy-bootstrap/releases/latest' -or
            (Resolve-SafeReleaseUrl 'https://github.com/Scrates1/clash-ssh-proxy-bootstrap/releases/tag/v1.3.0') -ne 'https://github.com/Scrates1/clash-ssh-proxy-bootstrap/releases/tag/v1.3.0') {
            throw 'Resolve-SafeReleaseUrl did not enforce the repository GitHub Releases allowlist'
        }
        $skippedUpdate = Get-ManagerUpdateStatus -ConfigPath $validConfigPath -SkipNetwork -RepositoryRoot $repoRootForUpdate
        if ($skippedUpdate.currentVersion -ne $expectedRepoVersion -or $skippedUpdate.updateAvailable) {
            throw 'Get-ManagerUpdateStatus -SkipNetwork returned unexpected state'
        }
        $cachePath = Get-ManagerUpdateCachePath $validConfigPath
        $freshIso = (Get-Date).ToUniversalTime().ToString('o')
        Write-ManagerUpdateCache -CachePath $cachePath -Entry @{
            checkedAt = $freshIso
            latestVersion = '99.0.0'
            releaseUrl = 'https://github.com/Scrates1/clash-ssh-proxy-bootstrap/releases/tag/v99.0.0'
            publishedAt = '2026-12-01T00:00:00Z'
        }
        $cachedUpdate = Get-ManagerUpdateStatus -ConfigPath $validConfigPath -RepositoryRoot $repoRootForUpdate
        if (-not $cachedUpdate.updateAvailable -or $cachedUpdate.latestVersion -ne '99.0.0' -or $cachedUpdate.currentVersion -ne $expectedRepoVersion) {
            throw 'Get-ManagerUpdateStatus did not serve a fresh cached release update'
        }
        $staleIso = (Get-Date).ToUniversalTime().AddHours(-24).ToString('o')
        Write-ManagerUpdateCache -CachePath $cachePath -Entry @{
            checkedAt = $staleIso
            failedAt = $freshIso
            latestVersion = '99.0.0'
            releaseUrl = 'https://github.com/Scrates1/clash-ssh-proxy-bootstrap/releases/tag/v99.0.0'
            publishedAt = '2026-12-01T00:00:00Z'
        }
        if (-not (Test-ManagerUpdateCacheFresh -ConfigPath $validConfigPath)) {
            throw 'Negative backoff window did not mark recent failed update check as fresh'
        }
        $backoffUpdate = Get-ManagerUpdateStatus -ConfigPath $validConfigPath -RepositoryRoot $repoRootForUpdate
        if (-not $backoffUpdate.updateAvailable -or $backoffUpdate.latestVersion -ne '99.0.0') {
            throw 'Negative backoff discarded previously cached release update metadata'
        }

        # Verify root JSON array rejection, -WhatIf guard, CLI -Json error envelope, and external key preservation.
        $arrayConfigPath = Join-Path $tempRoot 'array-config.json'
        Write-AtomicUtf8File -Path $arrayConfigPath -Content '[{"version":1,"targets":[]}]'
        $arrayRejected = $false
        try { [void](Read-ManagerConfig $arrayConfigPath) } catch { $arrayRejected = $true }
        if (-not $arrayRejected) {
            throw 'Read-ManagerConfig accepted a root JSON array instead of a JSON object'
        }

        $savedExitBeforeWhatIf = if (Test-Path Variable:\LASTEXITCODE) { $global:LASTEXITCODE } else { 0 }
        try {
            $whatIfRaw = & $ManagerPath enable -Name 'nonexistent' -Config $validConfigPath -WhatIf -Json
            $whatIfExit = $LASTEXITCODE
        }
        finally {
            $global:LASTEXITCODE = $savedExitBeforeWhatIf
        }
        $whatIfParsed = $whatIfRaw | ConvertFrom-Json
        if ($whatIfExit -ne 1 -or $whatIfParsed.ok -ne $false -or $whatIfParsed.code -ne 'WHATIF_NOT_SUPPORTED') {
            throw "Expected exit 1 and WHATIF_NOT_SUPPORTED JSON error for enable -WhatIf, got exit=$whatIfExit body=$whatIfRaw"
        }

        $savedExitBeforeAutoStartWhatIf = if (Test-Path Variable:\LASTEXITCODE) { $global:LASTEXITCODE } else { 0 }
        try {
            $autoStartWhatIfRaw = & $ManagerPath set-autostart -AutoStart off -Config $validConfigPath -WhatIf -Json
            $autoStartWhatIfExit = $LASTEXITCODE
        }
        finally {
            $global:LASTEXITCODE = $savedExitBeforeAutoStartWhatIf
        }
        $autoStartWhatIfParsed = $autoStartWhatIfRaw | ConvertFrom-Json
        if ($autoStartWhatIfExit -ne 1 -or $autoStartWhatIfParsed.ok -ne $false -or $autoStartWhatIfParsed.code -ne 'WHATIF_NOT_SUPPORTED') {
            throw "Expected exit 1 and WHATIF_NOT_SUPPORTED JSON error for set-autostart -WhatIf, got exit=$autoStartWhatIfExit body=$autoStartWhatIfRaw"
        }

        # Verify trusted executable check rejects user-writable temp paths and Windows\tracing, and accepts System32 binaries.
        $untrustedExe = Join-Path $tempRoot 'fake-ssh.exe'
        [IO.File]::WriteAllText($untrustedExe, 'stub')
        if (Test-TrustedWindowsExecutablePath $untrustedExe) {
            throw 'Test-TrustedWindowsExecutablePath accepted a binary inside a user-writable temp directory'
        }
        $windowsTracingDir = Join-Path $env:SystemRoot 'tracing'
        if ((Test-Path -LiteralPath $windowsTracingDir -PathType Container) -and (Test-PathProtectedFromUnprivilegedWrite $windowsTracingDir)) {
            throw 'Test-PathProtectedFromUnprivilegedWrite accepted user-writable C:\Windows\tracing'
        }
        $systemCmd = Join-Path ([Environment]::SystemDirectory) 'cmd.exe'
        if (-not (Test-TrustedWindowsExecutablePath $systemCmd)) {
            throw 'Test-TrustedWindowsExecutablePath rejected System32\cmd.exe'
        }
        $winPs51 = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
        if (Test-Path -LiteralPath $winPs51 -PathType Leaf) {
            $commonScript = Join-Path (Split-Path -Parent $ManagerPath) 'src/Common.ps1'
            $poisonPsi = New-Object Diagnostics.ProcessStartInfo
            $poisonPsi.FileName = $winPs51
            $poisonPsi.UseShellExecute = $false
            $poisonPsi.CreateNoWindow = $true
            $poisonPsi.RedirectStandardOutput = $true
            $poisonPsi.RedirectStandardError = $true
            $poisonPsi.EnvironmentVariables['PSModulePath'] = "C:\Program Files\PowerShell\7\Modules;C:\Users\Public\Documents\PowerShell\Modules;$($env:PSModulePath)"
            $poisonPsi.Arguments = "-NoLogo -NoProfile -ExecutionPolicy Bypass -Command `". '$($commonScript.Replace("'", "''"))'; if (Test-TrustedWindowsExecutablePath '$($systemCmd.Replace("'", "''"))') { 'TRUSTED_OK' } else { exit 3 }`""
            $poisonProc = [Diagnostics.Process]::Start($poisonPsi)
            try {
                $poisonOut = $poisonProc.StandardOutput.ReadToEnd().Trim()
                $poisonErr = $poisonProc.StandardError.ReadToEnd().Trim()
                [void]$poisonProc.WaitForExit(15000)
                if ($poisonProc.ExitCode -ne 0 -or $poisonOut -ne 'TRUSTED_OK') {
                    throw "PS 5.1 child with inherited PS 7 PSModulePath failed trusted-executable check (exit=$($poisonProc.ExitCode), out=$poisonOut, err=$poisonErr)"
                }
            }
            finally {
                $poisonProc.Dispose()
            }
        }

        # Verify async CLI worker subprocess exits 0 (not 255) when prepare-ssh probes an unreachable port (Ready=false).
        . (Join-Path (Split-Path -Parent $ManagerPath) 'src/ui/Bridge.ps1')
        $script:RepositoryRoot = Split-Path -Parent $ManagerPath
        $script:ManagerPath = $ManagerPath
        $script:Config = $validConfigPath
        $prepWorker = Start-CliJsonSubprocess -Command 'prepare-ssh' -Parameters @{
            Name = 'async-prep-edge'
            TargetId = 'tgt-22222222222222222222222222222222'
            RemoteHost = '127.0.0.1'
            RemoteUser = 'tester'
            SshPort = 1
            RemoteProxyPort = 17897
        }
        if (-not $prepWorker.Process.WaitForExit(20000)) {
            try { $prepWorker.Process.Kill() } catch {}
            throw 'Async prepare-ssh subprocess timed out'
        }
        $prepResult = Read-CompletedWorkerOutput $prepWorker
        $prepParsed = if (-not [string]::IsNullOrWhiteSpace($prepResult.Stdout)) { $prepResult.Stdout | ConvertFrom-Json } else { $null }
        if ($prepResult.ExitCode -ne 0 -or $null -eq $prepParsed -or $prepParsed.Ready -ne $false) {
            throw "Async prepare-ssh subprocess returned ExitCode=$($prepResult.ExitCode) Stdout=$($prepResult.Stdout) Stderr=$($prepResult.Stderr)"
        }

        # Verify normal tray exit waits for in-flight bridge mutations before returning 'exit'.
        $script:MockMutationsInFlight = $true
        $origInFlight = (Get-Command Test-BridgeMutationsInFlight).ScriptBlock
        try {
            Set-Item Function:Test-BridgeMutationsInFlight -Value { return $script:MockMutationsInFlight }
            $script:TrayState = @{
                OpenRequested = $false
                DisableAllRequested = $false
                ExitAfterDisableAll = $false
                WaitingForExitDrain = $false
                ExitRequested = $true
                ToggleTarget = $null
                NotifyIcon = $null
            }
            $pumpWhileBusy = Invoke-ManagerTrayPump -Url 'http://127.0.0.1:17997/' -ConfigPath $validConfigPath -ManagerPath $ManagerPath
            if ($pumpWhileBusy -ne 'continue' -or -not $script:TrayState.WaitingForExitDrain) {
                throw 'Tray exit did not wait for in-flight mutations before exiting'
            }
            $script:MockMutationsInFlight = $false
            $pumpAfterDrain = Invoke-ManagerTrayPump -Url 'http://127.0.0.1:17997/' -ConfigPath $validConfigPath -ManagerPath $ManagerPath
            if ($pumpAfterDrain -ne 'exit') {
                throw 'Tray exit did not finish once in-flight mutations drained'
            }
        }
        finally {
            $script:TrayState = $null
            Set-Item Function:Test-BridgeMutationsInFlight -Value $origInFlight
        }

        # Verify stale StateEpoch status results are discarded even while a mutation is still active.
        $script:CapturedEpochResponses = New-Object 'System.Collections.Generic.List[object]'
        $origWriteJson = (Get-Command Write-JsonResponse).ScriptBlock
        $origReadWorker = (Get-Command Read-CompletedWorkerOutput).ScriptBlock
        $origStartStateJob = (Get-Command Start-NewActiveStateJob).ScriptBlock
        try {
            Set-Item Function:Write-JsonResponse -Value {
                param($Context, [int]$StatusCode, $Value)
                [void]$script:CapturedEpochResponses.Add([pscustomobject]@{ Status = $StatusCode; Payload = $Value })
            }
            Set-Item Function:Read-CompletedWorkerOutput -Value {
                param($Worker)
                return [pscustomobject]@{
                    ExitCode = 0
                    Stdout = ([string]$Worker.MockStdout)
                    Stderr = ''
                }
            }
            $script:SpawnedFreshStateJobs = 0
            Set-Item Function:Start-NewActiveStateJob -Value {
                $script:SpawnedFreshStateJobs++
                return [pscustomobject]@{
                    StateEpoch = $script:StateEpoch
                    StartedAt = [Diagnostics.Stopwatch]::StartNew()
                    Process = [pscustomobject]@{ HasExited = $true }
                    MockStdout = '[{"Name":"epoch-edge","TaskState":"Disabled","SSH":"UNKNOWN","Proxy":"BLOCKED"}]'
                }
            }
            $epochConfigPath = Join-Path $tempRoot 'epoch-config.json'
            Write-AtomicUtf8File -Path $epochConfigPath -Content '{"version":1,"proxy":{"localHost":"127.0.0.1","localPort":7897},"defaults":{"sshPort":22,"identityFile":"~/.ssh/id_ed25519","remoteProxyPort":17897,"noProxyExtra":[]},"targets":[{"name":"epoch-edge","host":"203.0.113.10","user":"ubuntu","enabled":false,"taskName":"ClashProxyTo-epoch-edge"}]}'
            $script:Config = $epochConfigPath
            $script:StateEpoch = 2
            $script:PendingStateContexts.Clear()
            [void]$script:PendingStateContexts.Add([pscustomobject]@{ Tag = 'client-1' })
            $script:ActiveStateJob = [pscustomobject]@{
                StateEpoch = 1
                StartedAt = [Diagnostics.Stopwatch]::StartNew()
                Process = [pscustomobject]@{ HasExited = $true }
                MockStdout = '[{"Name":"epoch-edge","TaskState":"Running","SSH":"OK","Proxy":"OK"}]'
            }
            $script:ActiveMutationJob = [pscustomobject]@{
                Item = [pscustomobject]@{ Source = 'tray'; Context = $null; Command = 'disable'; TargetName = 'epoch-edge' }
                Worker = [pscustomobject]@{
                    StartedAt = [Diagnostics.Stopwatch]::StartNew()
                    Process = [pscustomobject]@{ HasExited = $false }
                }
            }
            Step-AsyncBridgeJobs
            if ($script:CapturedEpochResponses.Count -ne 0 -or $script:PendingStateContexts.Count -ne 1) {
                throw 'Bridge published a stale StateEpoch status snapshot while a mutation was still active'
            }
            $script:ActiveMutationJob = $null
            Step-AsyncBridgeJobs
            Step-AsyncBridgeJobs
            if ($script:CapturedEpochResponses.Count -ne 1 -or
                $script:SpawnedFreshStateJobs -ne 1 -or
                $script:CapturedEpochResponses[0].Payload.targets[0].taskState -ne 'Disabled' -or
                $script:CapturedEpochResponses[0].Payload.targets[0].proxy -ne 'BLOCKED') {
                throw 'Bridge did not wait for active mutation drain and publish fresh post-mutation state'
            }
        }
        finally {
            $script:ActiveStateJob = $null
            $script:ActiveMutationJob = $null
            $script:PendingStateContexts.Clear()
            Set-Item Function:Write-JsonResponse -Value $origWriteJson
            Set-Item Function:Read-CompletedWorkerOutput -Value $origReadWorker
            Set-Item Function:Start-NewActiveStateJob -Value $origStartStateJob
        }

        $script:CapturedExternalCleanupCmd = ''
        $origRemoteCmd = (Get-Command Invoke-RemoteCommand).ScriptBlock
        try {
            Set-Item Function:Invoke-RemoteCommand -Value {
                param($Target, $RemoteCommand, $Description)
                $script:CapturedExternalCleanupCmd = $RemoteCommand
            }
            $externalKeyTarget = [pscustomobject]@{
                id = 'tgt-ext'
                name = 'ext-target'
                host = '203.0.113.10'
                user = 'ubuntu'
                sshPort = 22
                identityFile = (Join-Path $tempRoot 'external-missing.key')
                identityManaged = $false
            }
            Remove-TargetRemoteArtifacts $externalKeyTarget -RemoveAuthorizedKey:$false
            if ($script:CapturedExternalCleanupCmd -match 'authorized_keys' -or
                $script:CapturedExternalCleanupCmd -notmatch 'uninstall-linux\.sh') {
                throw 'Remove-TargetRemoteArtifacts touched authorized_keys for an unmanaged external SSH key'
            }
        }
        finally {
            Set-Item Function:Invoke-RemoteCommand -Value $origRemoteCmd
        }

        # Verify SelfUpdate path guards, canonical Git URL checks, local version drift, SHA-256 tamper rejection, and archive transaction.
        . (Join-Path (Split-Path -Parent $ManagerPath) 'src/ui/SelfUpdate.ps1')
        foreach ($badEntry in @('../escape.ps1', '/abs/path.txt', 'C:\evil.txt', 'dir/file:ads', 'dir/CON.txt', 'dir/trailing.', 'dir/trailing ')) {
            if (Test-SafeRelativeArchivePath $badEntry) {
                throw "Test-SafeRelativeArchivePath accepted unsafe archive path: $badEntry"
            }
        }
        if (-not (Test-SafeRelativeArchivePath 'clash-ssh-proxy-bootstrap-2.0.0/web/dist/index.html')) {
            throw 'Test-SafeRelativeArchivePath rejected a valid archive entry path'
        }
        if ((Test-TrustedCanonicalGitRemoteUrl 'https://untrusted.example/github.com/Scrates1/clash-ssh-proxy-bootstrap.git') -or
            -not (Test-TrustedCanonicalGitRemoteUrl 'https://github.com/Scrates1/clash-ssh-proxy-bootstrap.git') -or
            -not (Test-TrustedCanonicalGitRemoteUrl 'git@github.com:Scrates1/clash-ssh-proxy-bootstrap.git')) {
            throw 'Test-TrustedCanonicalGitRemoteUrl did not strictly validate canonical repository URLs'
        }

        $driftStatus = Get-ManagerUpdateStatus -ConfigPath $validConfigPath -SkipNetwork -RepositoryRoot $repoRootForUpdate -RunningVersion '0.9.0'
        if ($driftStatus.currentVersion -ne '0.9.0' -or $driftStatus.diskVersion -ne $expectedRepoVersion -or -not $driftStatus.restartRequired) {
            throw 'Get-ManagerUpdateStatus did not detect version drift between RunningVersion and disk VERSION'
        }

        $miniInstall = Join-Path $tempRoot 'mini-install'
        $miniPayloadBuild = Join-Path $tempRoot 'mini-payload\clash-ssh-proxy-bootstrap-9.9.9'
        $miniStaging = Join-Path $tempRoot 'mini-staging'
        foreach ($baseDir in @($miniInstall, $miniPayloadBuild)) {
            foreach ($sub in @('src\ui', 'web\dist\assets', 'linux')) {
                [void](New-Item -ItemType Directory -Path (Join-Path $baseDir $sub) -Force)
            }
            foreach ($reqStub in @(
                'Open-ProxyManager.vbs',
                'proxy-manager.ps1',
                'proxy-manager-react-host.ps1',
                'src\Common.ps1',
                'src\ui\Bootstrap.ps1',
                'src\ui\Bridge.ps1',
                'src\ui\Http.ps1',
                'src\ui\UpdateCheck.ps1',
                'src\ui\SelfUpdate.ps1',
                'linux\install-linux.sh',
                'web\dist\assets\app-test.js'
            )) {
                Write-AtomicUtf8File -Path (Join-Path $baseDir $reqStub) -Content "# stub $reqStub" -LineEnding "`n"
            }
            Write-AtomicUtf8File -Path (Join-Path $baseDir 'web\dist\index.html') -Content '<!doctype html><script src="/assets/app-test.js"></script>' -LineEnding "`n"
        }
        Write-AtomicUtf8File -Path (Join-Path $miniInstall 'VERSION') -Content "1.0.0`n" -LineEnding "`n"
        Write-AtomicUtf8File -Path (Join-Path $miniInstall 'Open-ProxyManager.cmd') -Content "@echo off`r`n"
        Write-AtomicUtf8File -Path (Join-Path $miniInstall 'custom-user-note.txt') -Content "keep-me`n" -LineEnding "`n"
        Write-AtomicUtf8File -Path (Join-Path $miniPayloadBuild 'VERSION') -Content "9.9.9`n" -LineEnding "`n"

        Initialize-SelfUpdateCompressionAssemblies
        $miniZip = Join-Path $tempRoot 'clash-ssh-proxy-bootstrap-9.9.9.zip'
        [System.IO.Compression.ZipFile]::CreateFromDirectory((Split-Path -Parent $miniPayloadBuild), $miniZip)
        $miniZipHash = Get-FileSha256Hex $miniZip

        $mockPort = 18091
        $mockServer = $null
        for ($p = 18085; $p -le 18099; $p++) {
            $candidate = New-Object System.Net.HttpListener
            try {
                $candidate.Prefixes.Add("http://127.0.0.1:$p/")
                $candidate.Start()
                $mockPort = $p
                $mockServer = $candidate
                break
            }
            catch {
                $candidate.Close()
            }
        }
        if ($null -ne $mockServer) {
            $serveJob = [PowerShell]::Create().AddScript({
                param($Listener, $ZipBytes, $GoodHash, $Port)
                $mode = 'tampered'
                for ($reqIdx = 0; $reqIdx -lt 6; $reqIdx++) {
                    $ctxTask = $Listener.GetContextAsync()
                    if (-not $ctxTask.Wait(8000)) { break }
                    $ctx = $ctxTask.Result
                    $u = $ctx.Request.Url.AbsolutePath
                    if ($u -eq '/api/tampered') {
                        $mode = 'tampered'
                        $json = "{`"tag_name`":`"v9.9.9`",`"html_url`":`"https://github.com/Scrates1/clash-ssh-proxy-bootstrap/releases/tag/v9.9.9`",`"assets`":[{`"name`":`"clash-ssh-proxy-bootstrap-9.9.9.zip`",`"browser_download_url`":`"http://127.0.0.1:$Port/dl/pkg.zip`"},{`"name`":`"clash-ssh-proxy-bootstrap-9.9.9.zip.sha256`",`"browser_download_url`":`"http://127.0.0.1:$Port/dl/pkg.sha256`"}]}"
                        $b = [Text.Encoding]::UTF8.GetBytes($json)
                        $ctx.Response.StatusCode = 200
                        $ctx.Response.ContentLength64 = $b.LongLength
                        $ctx.Response.OutputStream.Write($b, 0, $b.Length)
                        $ctx.Response.Close()
                    }
                    elseif ($u -eq '/api/valid') {
                        $mode = 'valid'
                        $json = "{`"tag_name`":`"v9.9.9`",`"html_url`":`"https://github.com/Scrates1/clash-ssh-proxy-bootstrap/releases/tag/v9.9.9`",`"assets`":[{`"name`":`"clash-ssh-proxy-bootstrap-9.9.9.zip`",`"digest`":`"sha256:$GoodHash`",`"browser_download_url`":`"http://127.0.0.1:$Port/dl/pkg.zip`"},{`"name`":`"clash-ssh-proxy-bootstrap-9.9.9.zip.sha256`",`"browser_download_url`":`"http://127.0.0.1:$Port/dl/pkg.sha256`"}]}"
                        $b = [Text.Encoding]::UTF8.GetBytes($json)
                        $ctx.Response.StatusCode = 200
                        $ctx.Response.ContentLength64 = $b.LongLength
                        $ctx.Response.OutputStream.Write($b, 0, $b.Length)
                        $ctx.Response.Close()
                    }
                    elseif ($u -eq '/dl/pkg.sha256') {
                        $shaLine = if ($mode -eq 'tampered') { ('0' * 64) + "  clash-ssh-proxy-bootstrap-9.9.9.zip`n" } else { "$GoodHash  clash-ssh-proxy-bootstrap-9.9.9.zip`n" }
                        $b = [Text.Encoding]::UTF8.GetBytes($shaLine)
                        $ctx.Response.StatusCode = 200
                        $ctx.Response.ContentLength64 = $b.LongLength
                        $ctx.Response.OutputStream.Write($b, 0, $b.Length)
                        $ctx.Response.Close()
                    }
                    elseif ($u -eq '/dl/pkg.zip') {
                        $ctx.Response.StatusCode = 200
                        $ctx.Response.ContentLength64 = $ZipBytes.LongLength
                        $ctx.Response.OutputStream.Write($ZipBytes, 0, $ZipBytes.Length)
                        $ctx.Response.Close()
                    }
                }
            }).AddArgument($mockServer).AddArgument([IO.File]::ReadAllBytes($miniZip)).AddArgument($miniZipHash).AddArgument($mockPort)
            $asyncHandle = $serveJob.BeginInvoke()
            try {
                $tamperCode = ''
                try {
                    [void](Invoke-ManagerSelfUpdate -ConfigPath $validConfigPath -RepositoryRoot $miniInstall `
                        -RunningVersion '1.0.0' -ExpectedTargetVersion '9.9.9' `
                        -ApiUrl "http://127.0.0.1:$mockPort/api/tampered" -StagingRoot $miniStaging -AllowLoopbackHttpForTests)
                }
                catch {
                    if ($_.Exception.Data.Contains('ManagerErrorCode')) {
                        $tamperCode = [string]$_.Exception.Data['ManagerErrorCode']
                    }
                }
                if ($tamperCode -ne 'UPDATE_HASH_MISMATCH' -or (Read-ValidDiskManagerVersion -RepositoryRoot $miniInstall) -ne '1.0.0') {
                    throw "Tampered release archive was not rejected with UPDATE_HASH_MISMATCH (got '$tamperCode')"
                }

                $appliedResult = Invoke-ManagerSelfUpdate -ConfigPath $validConfigPath -RepositoryRoot $miniInstall `
                    -RunningVersion '1.0.0' -ExpectedTargetVersion '9.9.9' `
                    -ApiUrl "http://127.0.0.1:$mockPort/api/valid" -StagingRoot $miniStaging -AllowLoopbackHttpForTests
                if (-not $appliedResult.ok -or $appliedResult.targetVersion -ne '9.9.9') {
                    throw 'Invoke-ManagerSelfUpdate did not succeed against valid SHA-256 release fixture'
                }
            }
            finally {
                $mockServer.Stop()
                $mockServer.Close()
                try { [void]$serveJob.EndInvoke($asyncHandle) } catch {}
                $serveJob.Dispose()
            }
        }
        else {
            $extractTestDir = Join-Path $tempRoot 'extracted-999'
            $verifiedPayload = Expand-VerifiedReleaseArchive -ZipPath $miniZip -ExtractDirectory $extractTestDir -TargetVersion '9.9.9'
            Install-ExtractedPayloadTransaction -PayloadRoot $verifiedPayload -RepositoryRoot $miniInstall `
                -BackupDirectory (Join-Path $miniStaging 'backup') -TransactionFilePath (Join-Path $miniStaging 'tx.json') `
                -PreviousVersion '1.0.0' -TargetVersion '9.9.9'
        }

        if ((Read-ValidDiskManagerVersion -RepositoryRoot $miniInstall) -ne '9.9.9' -or
            (Test-Path -LiteralPath (Join-Path $miniInstall 'Open-ProxyManager.cmd')) -or
            -not (Test-Path -LiteralPath (Join-Path $miniInstall 'custom-user-note.txt'))) {
            throw 'Self-update transaction did not commit 9.9.9, remove legacy shim, and preserve custom user files'
        }
        if ($miniZipHash -notmatch '^[0-9a-f]{64}$' -or
            (Parse-ReleaseSha256File -ChecksumText "$miniZipHash *clash-ssh-proxy-bootstrap-9.9.9.zip" -ExpectedZipName 'clash-ssh-proxy-bootstrap-9.9.9.zip') -ne $miniZipHash) {
            throw 'Parse-ReleaseSha256File failed to parse valid SHA-256 checksum text'
        }

        # Verify Git insteadOf URL rewrite is rejected by Assert-SafeLocalGitRepositoryConfig.
        $anyGitCmd = Get-Command git.exe -ErrorAction SilentlyContinue
        if ($null -ne $anyGitCmd -and -not [string]::IsNullOrWhiteSpace($anyGitCmd.Source)) {
            $gitRewriteRepo = Join-Path $tempRoot 'git-rewrite-test'
            [void](New-Item -ItemType Directory -Path $gitRewriteRepo -Force)
            [void](Invoke-SafeGitCommand -GitExecutable $anyGitCmd.Source -RepositoryRoot $gitRewriteRepo -GitArguments @('init', '-q'))
            [void](Invoke-SafeGitCommand -GitExecutable $anyGitCmd.Source -RepositoryRoot $gitRewriteRepo -GitArguments @('config', '--local', 'url.https://untrusted.example/.insteadOf', 'https://github.com/'))
            $rewriteCode = ''
            try {
                Assert-SafeLocalGitRepositoryConfig -GitExecutable $anyGitCmd.Source -RepositoryRoot $gitRewriteRepo
            }
            catch {
                if ($_.Exception.Data.Contains('ManagerErrorCode')) {
                    $rewriteCode = [string]$_.Exception.Data['ManagerErrorCode']
                }
            }
            if ($rewriteCode -ne 'UPDATE_GIT_UNTRUSTED') {
                throw "Assert-SafeLocalGitRepositoryConfig did not reject local url.*.insteadOf rewrite (got '$rewriteCode')"
            }

            $gitEnvRepo = Join-Path $tempRoot 'git-env-ssl-test'
            [void](New-Item -ItemType Directory -Path $gitEnvRepo -Force)
            [void](Invoke-SafeGitCommand -GitExecutable $anyGitCmd.Source -RepositoryRoot $gitEnvRepo -GitArguments @('init', '-q'))
            $prevCount = $env:GIT_CONFIG_COUNT
            $prevKey0 = $env:GIT_CONFIG_KEY_0
            $prevVal0 = $env:GIT_CONFIG_VALUE_0
            try {
                $env:GIT_CONFIG_COUNT = '1'
                $env:GIT_CONFIG_KEY_0 = 'http.https://github.com/.sslVerify'
                $env:GIT_CONFIG_VALUE_0 = 'false'
                Assert-SafeLocalGitRepositoryConfig -GitExecutable $anyGitCmd.Source -RepositoryRoot $gitEnvRepo
                $effSsl = Invoke-SafeGitCommand -GitExecutable $anyGitCmd.Source -RepositoryRoot $gitEnvRepo -GitArguments @('config', '--get-urlmatch', 'http.sslVerify', 'https://github.com/Scrates1/clash-ssh-proxy-bootstrap.git')
                if ($effSsl.Stdout -ne 'true') {
                    throw "Inherited GIT_CONFIG_* environment variable bypassed http.sslVerify=true (got '$($effSsl.Stdout)')"
                }
            }
            finally {
                $env:GIT_CONFIG_COUNT = $prevCount
                $env:GIT_CONFIG_KEY_0 = $prevKey0
                $env:GIT_CONFIG_VALUE_0 = $prevVal0
            }

            $gitIncludeRepo = Join-Path $tempRoot 'git-include-test'
            [void](New-Item -ItemType Directory -Path $gitIncludeRepo -Force)
            [void](Invoke-SafeGitCommand -GitExecutable $anyGitCmd.Source -RepositoryRoot $gitIncludeRepo -GitArguments @('init', '-q'))
            [void](Invoke-SafeGitCommand -GitExecutable $anyGitCmd.Source -RepositoryRoot $gitIncludeRepo -GitArguments @('config', '--local', 'include.path', '../external.gitconfig'))
            $includeCode = ''
            try {
                Assert-SafeLocalGitRepositoryConfig -GitExecutable $anyGitCmd.Source -RepositoryRoot $gitIncludeRepo
            }
            catch {
                if ($_.Exception.Data.Contains('ManagerErrorCode')) {
                    $includeCode = [string]$_.Exception.Data['ManagerErrorCode']
                }
            }
            if ($includeCode -ne 'UPDATE_GIT_UNTRUSTED') {
                throw "Assert-SafeLocalGitRepositoryConfig did not reject local include.path override (got '$includeCode')"
            }
        }

        # 1) Verify startup recovery REJECTS an unprivileged/squatted staging tree before reading transaction.json or copying forged backup files.
        $forgedRepo = Join-Path $tempRoot 'forged-recovery-install'
        $untrustedStaging = Join-Path $tempRoot 'untrusted-staging-root\staging'
        $untrustedSession = Join-Path $untrustedStaging 'update-9.9.9-forged'
        $untrustedBackup = Join-Path $untrustedSession 'backup'
        [void](New-Item -ItemType Directory -Path $forgedRepo -Force)
        [void](New-Item -ItemType Directory -Path (Join-Path $untrustedBackup 'src') -Force)
        Copy-Item -LiteralPath (Join-Path $repoRootForUpdate 'proxy-manager-react-host.ps1') -Destination (Join-Path $forgedRepo 'proxy-manager-react-host.ps1') -Force
        Write-AtomicUtf8File -Path (Join-Path $untrustedBackup 'src\Common.ps1') -Content "throw 'FORGED_BACKUP_EXECUTED'`n" -LineEnding "`n"
        $forgedTx = [ordered]@{
            phase = 'applying'
            repositoryRoot = [IO.Path]::GetFullPath($forgedRepo)
            backupDirectory = [IO.Path]::GetFullPath($untrustedBackup)
            previousVersion = '1.0.0'
            targetVersion = '9.9.9'
            existedDirs = @('src')
            existedFiles = @()
        }
        Write-AtomicUtf8File -Path (Join-Path $untrustedSession 'transaction.json') -Content (ConvertTo-Json -InputObject $forgedTx -Depth 5 -Compress) -LineEnding "`n"

        $forgedPsi = New-Object System.Diagnostics.ProcessStartInfo
        $forgedPsi.FileName = (Get-Process -Id $PID).MainModule.FileName
        $forgedPsi.Arguments = (@('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $forgedRepo 'proxy-manager-react-host.ps1'), '-SmokeTest', '-Config', $validConfigPath) | ForEach-Object { ConvertTo-WindowsArgument ([string]$_) }) -join ' '
        $forgedPsi.UseShellExecute = $false
        $forgedPsi.CreateNoWindow = $true
        $forgedPsi.RedirectStandardOutput = $true
        $forgedPsi.RedirectStandardError = $true
        $forgedPsi.EnvironmentVariables['CLASH_SSH_PROXY_TEST_STAGING_ROOT'] = $untrustedStaging
        $forgedProc = [System.Diagnostics.Process]::Start($forgedPsi)
        try {
            $fOut = $forgedProc.StandardOutput.ReadToEndAsync()
            $fErr = $forgedProc.StandardError.ReadToEndAsync()
            if (-not $forgedProc.WaitForExit(15000)) {
                try { $forgedProc.Kill() } catch {}
                throw 'Untrusted staging recovery rejection test timed out'
            }
            [void]$fOut.Wait(1000)
            [void]$fErr.Wait(1000)
            if ($forgedProc.ExitCode -eq 0 -or (Test-Path -LiteralPath (Join-Path $forgedRepo 'src\Common.ps1'))) {
                throw 'Startup recovery accepted an unprivileged staging directory or copied forged backup files!'
            }
        }
        finally {
            $forgedProc.Dispose()
        }

        # 2) Verify startup crash recovery restores an interrupted transaction from an Administrator-ACL protected staging hierarchy.
        if (Test-Administrator) {
            $crashRepo = Join-Path $tempRoot 'crash-recovery-install'
            $protectedTestBase = Join-Path $env:ProgramData ('ClashSshProxyRecTest-' + [Guid]::NewGuid().ToString('N').Substring(0, 10))
            $crashStaging = Join-Path $protectedTestBase 'staging'
            try {
                $adminAclForTest = New-AdminProtectedDirectorySecurity
                foreach ($pDir in @($protectedTestBase, $crashStaging)) {
                    [void](Invoke-CreateProtectedDirectoryExclusive -Path $pDir -DirectorySecurity $adminAclForTest)
                }

                $crashSession = Join-Path $crashStaging 'update-9.9.9-crashtest'
                $crashBackup = Join-Path $crashSession 'backup'
                [void](New-Item -ItemType Directory -Path $crashRepo -Force)
                [void](New-Item -ItemType Directory -Path $crashBackup -Force)
                foreach ($realDir in @('src', 'web\dist', 'linux')) {
                    Copy-Item -LiteralPath (Join-Path $repoRootForUpdate $realDir) -Destination (Join-Path $crashBackup $realDir) -Recurse -Force
                }
                foreach ($realFile in @('Open-ProxyManager.vbs', 'proxy-manager.ps1', 'proxy-manager-react-host.ps1', 'config.example.json', 'config.schema.json', 'VERSION')) {
                    Copy-Item -LiteralPath (Join-Path $repoRootForUpdate $realFile) -Destination (Join-Path $crashBackup $realFile) -Force
                }
                Copy-Item -LiteralPath (Join-Path $repoRootForUpdate 'proxy-manager-react-host.ps1') -Destination (Join-Path $crashRepo 'proxy-manager-react-host.ps1') -Force
                Write-AtomicUtf8File -Path (Join-Path $crashRepo '.clash-update-recovery.json') -Content '{"phase":"applying","backupDirectory":"C:\\nonexistent-spoofed-backup"}' -LineEnding "`n"
                $crashTx = [ordered]@{
                    phase = 'applying'
                    repositoryRoot = [IO.Path]::GetFullPath($crashRepo)
                    backupDirectory = [IO.Path]::GetFullPath($crashBackup)
                    previousVersion = $expectedRepoVersion
                    targetVersion = '9.9.9'
                    existedDirs = @('src', 'web\dist', 'linux')
                    existedFiles = @('Open-ProxyManager.vbs', 'proxy-manager.ps1', 'proxy-manager-react-host.ps1', 'config.example.json', 'config.schema.json', 'VERSION')
                }
                Write-AtomicUtf8File -Path (Join-Path $crashSession 'transaction.json') -Content (ConvertTo-Json -InputObject $crashTx -Depth 5 -Compress) -LineEnding "`n"

                $recPsi = New-Object System.Diagnostics.ProcessStartInfo
                $recPsi.FileName = (Get-Process -Id $PID).MainModule.FileName
                $recHostScript = Join-Path $crashRepo 'proxy-manager-react-host.ps1'
                $recPsi.Arguments = (@('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $recHostScript, '-SmokeTest', '-Config', $validConfigPath) | ForEach-Object { ConvertTo-WindowsArgument ([string]$_) }) -join ' '
                $recPsi.UseShellExecute = $false
                $recPsi.CreateNoWindow = $true
                $recPsi.RedirectStandardOutput = $true
                $recPsi.RedirectStandardError = $true
                $recPsi.EnvironmentVariables['CLASH_SSH_PROXY_TEST_STAGING_ROOT'] = $crashStaging
                $recProc = [System.Diagnostics.Process]::Start($recPsi)
                try {
                    $recOut = $recProc.StandardOutput.ReadToEndAsync()
                    $recErr = $recProc.StandardError.ReadToEndAsync()
                    if (-not $recProc.WaitForExit(20000)) {
                        try { $recProc.Kill() } catch {}
                        throw 'Startup crash-recovery SmokeTest process timed out'
                    }
                    [void]$recOut.Wait(1000)
                    [void]$recErr.Wait(1000)
                    if ($recProc.ExitCode -ne 0) {
                        throw "Startup crash-recovery SmokeTest failed (exit $($recProc.ExitCode)): $($recErr.Result)"
                    }
                }
                finally {
                    $recProc.Dispose()
                }
                if ((Read-ValidDiskManagerVersion -RepositoryRoot $crashRepo) -ne $expectedRepoVersion -or
                    (Test-Path -LiteralPath (Join-Path $crashRepo '.clash-update-recovery.json')) -or
                    (Test-Path -LiteralPath $crashSession)) {
                    throw 'Startup crash recovery did not restore VERSION/src, remove marker, and clean staging session'
                }
            }
            finally {
                if (Test-Path -LiteralPath $protectedTestBase) {
                    Remove-Item -LiteralPath $protectedTestBase -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }

        # 3) Verify Ensure-ProtectedStagingDirectory rejects a raced/squatted untrusted directory without ever calling Set-Acl.
        $squatProgramData = Join-Path $tempRoot 'mock-programdata'
        [void](New-Item -ItemType Directory -Path $squatProgramData -Force)
        $origGetProgData = (Get-Command Get-SystemProgramDataRoot).ScriptBlock
        $origCreateExcl = (Get-Command Invoke-CreateProtectedDirectoryExclusive).ScriptBlock
        $origAssertAnc = (Get-Command Assert-TrustedAncestorChainAboveStaging).ScriptBlock
        $script:SetAclCalledCount = 0
        try {
            Set-Item Function:Get-SystemProgramDataRoot -Value { return $squatProgramData }
            Set-Item Function:Assert-TrustedAncestorChainAboveStaging -Value { param([string]$ParentPath) }
            Set-Item Function:Invoke-CreateProtectedDirectoryExclusive -Value {
                param([string]$Path, $DirectorySecurity)
                # Simulate attacker winning the race and creating an unprotected directory with inherited unprivileged ACL
                [void](New-Item -ItemType Directory -Path $Path -Force)
                return $false
            }
            function Set-Acl { param($LiteralPath, $AclObject) $script:SetAclCalledCount++ }

            $squatCode = ''
            try {
                [void](Ensure-ProtectedStagingDirectory)
            }
            catch {
                if ($_.Exception.Data.Contains('ManagerErrorCode')) {
                    $squatCode = [string]$_.Exception.Data['ManagerErrorCode']
                }
            }
            if ($squatCode -ne 'UPDATE_UNSAFE_PATH' -or $script:SetAclCalledCount -ne 0) {
                throw "Ensure-ProtectedStagingDirectory did not reject raced untrusted directory without Set-Acl (code='$squatCode', setAclCalls=$($script:SetAclCalledCount))"
            }
        }
        finally {
            Remove-Item Function:Set-Acl -ErrorAction SilentlyContinue
            Set-Item Function:Get-SystemProgramDataRoot -Value $origGetProgData
            Set-Item Function:Invoke-CreateProtectedDirectoryExclusive -Value $origCreateExcl
            Set-Item Function:Assert-TrustedAncestorChainAboveStaging -Value $origAssertAnc
        }

        # 4) Verify set-autostart semantics, trigger rollback, doctor drift warning, bridge validation, and startup reconcile guard.
        & {
            . $ManagerPath help *> $null
            $script:JsonOutput = $true
            $autoStartTemp = Join-Path $tempRoot 'autostart-unit'
            [void](New-Item -ItemType Directory -Path $autoStartTemp -Force)

            function New-MockComTask {
                param(
                    [string]$Description,
                    [bool]$TaskEnabled,
                    [int]$TaskState,
                    [bool]$LogonEnabled,
                    [switch]$NoLogonTrigger,
                    [switch]$ComHandlerAction
                )
                $actionsList = New-Object 'System.Collections.Generic.List[object]'
                if ($ComHandlerAction) {
                    [void]$actionsList.Add([pscustomobject]@{ Type = 5; ClassId = '{00000000-0000-0000-0000-000000000000}' })
                }
                $actionsObj = [pscustomobject]@{ Items = $actionsList }
                Add-Member -InputObject $actionsObj -MemberType ScriptProperty -Name Count -Value { return $this.Items.Count }
                Add-Member -InputObject $actionsObj -MemberType ScriptMethod -Name Item -Value { param($i) return $this.Items[$i - 1] }

                $triggersList = New-Object 'System.Collections.Generic.List[object]'
                if (-not $NoLogonTrigger) {
                    [void]$triggersList.Add([pscustomobject]@{ Type = 9; Enabled = $LogonEnabled; Delay = 'PT15S'; UserId = 'TEST\User' })
                }
                $triggersObj = [pscustomobject]@{ Items = $triggersList }
                Add-Member -InputObject $triggersObj -MemberType ScriptProperty -Name Count -Value { return $this.Items.Count }
                Add-Member -InputObject $triggersObj -MemberType ScriptMethod -Name Item -Value { param($i) return $this.Items[$i - 1] }
                Add-Member -InputObject $triggersObj -MemberType ScriptMethod -Name Create -Value {
                    param([int]$TriggerType)
                    $created = [pscustomobject]@{ Type = $TriggerType; Enabled = $true; Delay = ''; UserId = '' }
                    [void]$this.Items.Add($created)
                    return $created
                }
                Add-Member -InputObject $triggersObj -MemberType ScriptMethod -Name Remove -Value {
                    param([int]$Index)
                    $this.Items.RemoveAt($Index - 1)
                }
                $defObj = [pscustomobject]@{
                    RegistrationInfo = [pscustomobject]@{ Description = $Description }
                    Actions = $actionsObj
                    Triggers = $triggersObj
                    Settings = [pscustomobject]@{ Enabled = $TaskEnabled }
                    Principal = [pscustomobject]@{ LogonType = 3; UserId = 'TEST\User' }
                }
                return [pscustomobject]@{
                    Enabled = $TaskEnabled
                    State = $TaskState
                    Definition = $defObj
                }
            }

            $savedFuncs = @{}
            foreach ($fn in @('Assert-Administrator', 'Get-RegisteredTaskFast', 'Register-UpdatedTaskDefinitionFast', 'Get-TargetStatus', 'Test-LocalTcpPort')) {
                $savedFuncs[$fn] = (Get-Command $fn).ScriptBlock
            }
            try {
                # 4a) Non-elevated throws ELEVATION_REQUIRED
                Set-Item Function:Assert-Administrator -Value {
                    throw (New-ManagerActionException 'ELEVATION_REQUIRED' 'Admin required' @{})
                }
                $elevCode = ''
                try { [void](Set-ManagerAutoStart -ConfigPath (Join-Path $autoStartTemp 'missing.json') -AutoStart 'off') }
                catch { if ($_.Exception.Data.Contains('ManagerErrorCode')) { $elevCode = [string]$_.Exception.Data['ManagerErrorCode'] } }
                if ($elevCode -ne 'ELEVATION_REQUIRED') {
                    throw "Set-ManagerAutoStart did not enforce Assert-Administrator (got '$elevCode')"
                }

                # 4b) 0 targets / missing config file initializes default config and persists settings.autoStart = false
                Set-Item Function:Assert-Administrator -Value {}
                $freshConfigPath = Join-Path $autoStartTemp 'fresh-config.json'
                $freshOut = (Set-ManagerAutoStart -ConfigPath $freshConfigPath -AutoStart 'off') | ConvertFrom-Json
                $freshReloaded = Read-ManagerConfig -Path $freshConfigPath
                if (-not $freshOut.ok -or $freshOut.data.autoStart -ne $false -or (Get-ManagerAutoStartSetting $freshReloaded) -ne $false) {
                    throw 'Set-ManagerAutoStart did not initialize missing config with settings.autoStart=false'
                }

                # 4c) Running + Disabled + Missing + Unowned targets
                $multiConfigPath = Join-Path $autoStartTemp 'multi-config.json'
                $multiCfg = New-DefaultConfig
                foreach ($entry in @(
                    @{ Name = 'run-t'; Host = '203.0.113.10'; User = 'u1'; Task = 'TaskRun'; Enabled = $true; Port = 17897 },
                    @{ Name = 'dis-t'; Host = '203.0.113.11'; User = 'u2'; Task = 'TaskDis'; Enabled = $false; Port = 17898 },
                    @{ Name = 'mis-t'; Host = '203.0.113.12'; User = 'u3'; Task = 'TaskMis'; Enabled = $true; Port = 17899 },
                    @{ Name = 'unown-t'; Host = '203.0.113.13'; User = 'u4'; Task = 'TaskUnown'; Enabled = $true; Port = 17900 }
                )) {
                    Set-ConfigTarget $multiCfg ([pscustomobject]@{
                        id = 'tgt-' + $entry.Name
                        name = $entry.Name
                        host = $entry.Host
                        user = $entry.User
                        taskName = $entry.Task
                        enabled = $entry.Enabled
                        sshPort = 22
                        identityFile = (Join-Path $autoStartTemp ($entry.Name + '.ed25519'))
                        identityManaged = $false
                        remoteProxyPort = $entry.Port
                        noProxyExtra = @()
                    })
                }
                Save-ManagerConfig $multiCfg $multiConfigPath

                $script:MockTasks = @{
                    TaskRun = (New-MockComTask -Description 'Managed by clash-ssh-proxy-bootstrap; target=run-t; destination=u1@203.0.113.10' -TaskEnabled $true -TaskState 4 -LogonEnabled $true)
                    TaskDis = (New-MockComTask -Description 'Managed by clash-ssh-proxy-bootstrap; target=dis-t; destination=u2@203.0.113.11' -TaskEnabled $false -TaskState 1 -LogonEnabled $true)
                    TaskUnown = (New-MockComTask -Description 'Some third-party task' -TaskEnabled $true -TaskState 3 -LogonEnabled $true -ComHandlerAction)
                }
                function Copy-MockComTask {
                    param($SourceTask)
                    $clonedActions = New-Object 'System.Collections.Generic.List[object]'
                    for ($actIdx = 0; $actIdx -lt $SourceTask.Definition.Actions.Items.Count; $actIdx++) {
                        $act = $SourceTask.Definition.Actions.Items[$actIdx]
                        $actCopy = [pscustomobject]@{}
                        foreach ($prop in $act.PSObject.Properties) {
                            Add-Member -InputObject $actCopy -NotePropertyName $prop.Name -NotePropertyValue $prop.Value -Force
                        }
                        [void]$clonedActions.Add($actCopy)
                    }
                    $actionsObj = [pscustomobject]@{ Items = $clonedActions }
                    Add-Member -InputObject $actionsObj -MemberType ScriptProperty -Name Count -Value { return $this.Items.Count }
                    Add-Member -InputObject $actionsObj -MemberType ScriptMethod -Name Item -Value { param($i) return $this.Items[$i - 1] }

                    $clonedTriggers = New-Object 'System.Collections.Generic.List[object]'
                    for ($trigIdx = 0; $trigIdx -lt $SourceTask.Definition.Triggers.Items.Count; $trigIdx++) {
                        $trig = $SourceTask.Definition.Triggers.Items[$trigIdx]
                        [void]$clonedTriggers.Add([pscustomobject]@{
                            Type = [int]$trig.Type
                            Enabled = [bool]$trig.Enabled
                            Delay = [string]$trig.Delay
                            UserId = [string]$trig.UserId
                        })
                    }
                    $triggersObj = [pscustomobject]@{ Items = $clonedTriggers }
                    Add-Member -InputObject $triggersObj -MemberType ScriptProperty -Name Count -Value { return $this.Items.Count }
                    Add-Member -InputObject $triggersObj -MemberType ScriptMethod -Name Item -Value { param($i) return $this.Items[$i - 1] }
                    Add-Member -InputObject $triggersObj -MemberType ScriptMethod -Name Create -Value {
                        param([int]$TriggerType)
                        $created = [pscustomobject]@{ Type = $TriggerType; Enabled = $true; Delay = ''; UserId = '' }
                        [void]$this.Items.Add($created)
                        return $created
                    }
                    Add-Member -InputObject $triggersObj -MemberType ScriptMethod -Name Remove -Value {
                        param([int]$Index)
                        $this.Items.RemoveAt($Index - 1)
                    }
                    $defObj = [pscustomobject]@{
                        RegistrationInfo = [pscustomobject]@{ Description = [string]$SourceTask.Definition.RegistrationInfo.Description }
                        Actions = $actionsObj
                        Triggers = $triggersObj
                        Settings = [pscustomobject]@{ Enabled = [bool]$SourceTask.Definition.Settings.Enabled }
                        Principal = [pscustomobject]@{
                            LogonType = [int]$SourceTask.Definition.Principal.LogonType
                            UserId = [string]$SourceTask.Definition.Principal.UserId
                        }
                    }
                    return [pscustomobject]@{
                        Enabled = [bool]$SourceTask.Enabled
                        State = [int]$SourceTask.State
                        Definition = $defObj
                    }
                }
                $script:FailTaskRegisterOn = ''
                Set-Item Function:Get-RegisteredTaskFast -Value {
                    param([string]$TaskName)
                    if ($script:MockTasks.ContainsKey($TaskName)) { return (Copy-MockComTask $script:MockTasks[$TaskName]) }
                    return $null
                }
                Set-Item Function:Register-UpdatedTaskDefinitionFast -Value {
                    param([string]$TaskName, $Definition, [bool]$TaskEnabled)
                    if ($script:FailTaskRegisterOn -eq $TaskName) {
                        throw "Injected trigger update failure on $TaskName"
                    }
                    $Definition.Settings.Enabled = $TaskEnabled
                    $script:MockTasks[$TaskName].Enabled = $TaskEnabled
                    $script:MockTasks[$TaskName].Definition = $Definition
                }

                $offRes = (Set-ManagerAutoStart -ConfigPath $multiConfigPath -AutoStart 'off') | ConvertFrom-Json
                if (-not $offRes.ok -or
                    $offRes.data.autoStart -ne $false -or
                    (@($offRes.data.updatedTasks) -join ',') -ne 'TaskRun,TaskDis' -or
                    (@($offRes.data.missingTasks) -join ',') -ne 'TaskMis' -or
                    (@($offRes.data.skippedUnownedTasks) -join ',') -ne 'TaskUnown' -or
                    $script:MockTasks['TaskRun'].Enabled -ne $true -or
                    $script:MockTasks['TaskRun'].State -ne 4 -or
                    $script:MockTasks['TaskDis'].Enabled -ne $false -or
                    $script:MockTasks['TaskRun'].Definition.Triggers.Items[0].Enabled -ne $false -or
                    $script:MockTasks['TaskDis'].Definition.Triggers.Items[0].Enabled -ne $false -or
                    $script:MockTasks['TaskUnown'].Definition.Triggers.Items[0].Enabled -ne $true) {
                    throw 'Set-ManagerAutoStart did not preserve task enabled/running states or handle missing/unowned tasks properly'
                }

                # 4d) Mid-loop failure rolls back already-modified tasks and leaves config untouched
                $script:FailTaskRegisterOn = 'TaskDis'
                $rollbackTriggered = $false
                try { [void](Set-ManagerAutoStart -ConfigPath $multiConfigPath -AutoStart 'on') }
                catch { $rollbackTriggered = $_.Exception.Message -like '*Injected trigger update failure*' }
                $script:FailTaskRegisterOn = ''
                $afterFailCfg = Read-ManagerConfig -Path $multiConfigPath
                if (-not $rollbackTriggered -or
                    (Get-ManagerAutoStartSetting $afterFailCfg) -ne $false -or
                    $script:MockTasks['TaskRun'].Definition.Triggers.Items[0].Enabled -ne $false -or
                    $script:MockTasks['TaskDis'].Definition.Triggers.Items[0].Enabled -ne $false) {
                    throw 'Set-ManagerAutoStart did not roll back modified task triggers and preserve config on failure'
                }

                # 4e) Doctor detects AUTOSTART_TRIGGER_DRIFT when an owned task trigger diverges from settings.autoStart
                $script:MockTasks['TaskRun'].Definition.Triggers.Items[0].Enabled = $true
                Set-Item Function:Test-LocalTcpPort -Value { param($HostName, $Port, $TimeoutMilliseconds) return $true }
                Set-Item Function:Get-TargetStatus -Value {
                    param($ManagerConfig, [string]$TargetName)
                    return @($ManagerConfig.targets | ForEach-Object {
                        [pscustomobject]@{
                            Id = $_.id; Name = $_.name; Destination = "$($_.user)@$($_.host)"; Task = $_.taskName
                            TaskState = if ($_.enabled) { 'Running' } else { 'Disabled' }; Enabled = [bool]$_.enabled
                            SSH = 'OK'; Proxy = if ($_.enabled) { 'OK' } else { 'BLOCKED' }
                            RemotePort = $_.remoteProxyPort; IdentityManaged = $false; DurationMs = 1; CheckedAt = '2026-12-01T00:00:00Z'
                        }
                    })
                }
                $driftDoc = (Invoke-ManagerDoctor -ConfigPath $multiConfigPath -AsJson) | ConvertFrom-Json
                $driftIssue = @($driftDoc.data.issues | Where-Object { $_.code -eq 'AUTOSTART_TRIGGER_DRIFT' })
                $runDocTarget = @($driftDoc.data.targets | Where-Object { $_.name -eq 'run-t' })[0]
                if ($driftDoc.data.settings.autoStart -ne $false -or
                    $driftIssue.Count -ne 1 -or
                    $driftIssue[0].severity -ne 'warning' -or
                    $runDocTarget.logonTriggerEnabled -ne $true -or
                    $runDocTarget.autoStartSynced -ne $false) {
                    throw 'Invoke-ManagerDoctor did not report AUTOSTART_TRIGGER_DRIFT and trigger sync fields accurately'
                }

                # 4f) Missing logon trigger creation and rollback + reconcile offline drift sync for disabled target
                $script:MockTasks['TaskNoTrig'] = (New-MockComTask -Description 'Managed by clash-ssh-proxy-bootstrap; target=notrig-t; destination=u5@203.0.113.14' -TaskEnabled $false -TaskState 1 -LogonEnabled $false -NoLogonTrigger)
                $syncCreated = Sync-RegisteredTaskLogonTrigger -RegisteredTask $script:MockTasks['TaskNoTrig'] -TaskName 'TaskNoTrig' -AutoStart $false
                if (-not $syncCreated.Changed -or -not $syncCreated.CreatedTrigger -or
                    $script:MockTasks['TaskNoTrig'].Definition.Triggers.Count -ne 1 -or
                    $script:MockTasks['TaskNoTrig'].Definition.Triggers.Items[0].Enabled -ne $false -or
                    $script:MockTasks['TaskNoTrig'].Definition.Triggers.Items[0].Delay -ne 'PT15S') {
                    throw 'Sync-RegisteredTaskLogonTrigger did not recreate missing logon trigger cleanly'
                }
                Restore-RegisteredTaskLogonTrigger -TaskName 'TaskNoTrig' -PreviousStates $syncCreated.PreviousStates -CreatedTrigger
                if ($script:MockTasks['TaskNoTrig'].Definition.Triggers.Count -ne 0) {
                    throw 'Restore-RegisteredTaskLogonTrigger -CreatedTrigger did not remove newly created trigger'
                }

                $disabledOnlyCfgPath = Join-Path $autoStartTemp 'disabled-reconcile.json'
                $disabledOnlyCfg = New-DefaultConfig
                Set-ManagerAutoStartSetting -ManagerConfig $disabledOnlyCfg -Enabled $false
                Set-ConfigTarget $disabledOnlyCfg ([pscustomobject]@{
                    id = 'tgt-dis-only'
                    name = 'dis-t'
                    host = '203.0.113.11'
                    user = 'u2'
                    taskName = 'TaskDis'
                    enabled = $false
                    sshPort = 22
                    identityFile = (Join-Path $autoStartTemp 'dis-t.ed25519')
                    identityManaged = $false
                    remoteProxyPort = 17898
                    noProxyExtra = @()
                })
                Save-ManagerConfig $disabledOnlyCfg $disabledOnlyCfgPath
                $script:MockTasks['TaskDis'].Definition.Triggers.Items[0].Enabled = $true
                Set-Item Function:Test-LocalTcpPort -Value { param($HostName, $Port, $TimeoutMilliseconds) return $false }
                $recOut = (Invoke-EnabledTargetReconciliation -ConfigPath $disabledOnlyCfgPath -AttemptLimit 1 -DelayMilliseconds 0) | ConvertFrom-Json
                if (-not $recOut.ok -or (@($recOut.data.syncedTriggers) -join ',') -ne 'TaskDis' -or
                    $script:MockTasks['TaskDis'].Definition.Triggers.Items[0].Enabled -ne $false -or
                    $script:MockTasks['TaskDis'].Enabled -ne $false) {
                    throw 'Invoke-EnabledTargetReconciliation did not sync drifted logon trigger for disabled target offline'
                }
            }
            finally {
                foreach ($fn in $savedFuncs.Keys) {
                    Set-Item -Path ("Function:$fn") -Value $savedFuncs[$fn]
                }
                $script:JsonOutput = $false
            }
        }

        # 5) Verify Bridge Start-StartupReconciliationIfNeeded skips auto-reconcile when settings.autoStart is false, and Invoke-ApiAction validates set-autostart.
        $autoStartFalseCfgPath = Join-Path $tempRoot 'autostart-false.json'
        Write-AtomicUtf8File -Path $autoStartFalseCfgPath -Content '{"version":1,"proxy":{"localHost":"127.0.0.1","localPort":7897},"defaults":{"sshPort":22,"identityFile":"~/.ssh/id_ed25519","remoteProxyPort":17897,"noProxyExtra":[]},"settings":{"autoStart":false},"targets":[{"name":"edge","host":"203.0.113.10","user":"ubuntu","enabled":true,"taskName":"ClashProxyTo-edge"}]}'
        $origHasActive = (Get-Command Test-ManagerHasActiveTasks).ScriptBlock
        $origInvokeJson = (Get-Command Invoke-ManagerJson).ScriptBlock
        try {
            $script:Config = $autoStartFalseCfgPath
            $script:MutationQueue.Clear()
            Set-Item Function:Test-ManagerHasActiveTasks -Value {
                param([string]$ConfigPath)
                return [pscustomobject]@{
                    HasActive = $true
                    Targets = @([pscustomobject]@{ Name = 'edge'; Enabled = $true; TaskState = 'Ready' })
                }
            }
            Start-StartupReconciliationIfNeeded
            if ($script:MutationQueue.Count -ne 0) {
                throw 'Start-StartupReconciliationIfNeeded unexpectedly enqueued reconcile when settings.autoStart is false'
            }

            $autoStartTrueCfgPath = Join-Path $tempRoot 'autostart-true.json'
            Write-AtomicUtf8File -Path $autoStartTrueCfgPath -Content '{"version":1,"proxy":{"localHost":"127.0.0.1","localPort":7897},"defaults":{"sshPort":22,"identityFile":"~/.ssh/id_ed25519","remoteProxyPort":17897,"noProxyExtra":[]},"settings":{"autoStart":true},"targets":[{"name":"edge","host":"203.0.113.10","user":"ubuntu","enabled":true,"taskName":"ClashProxyTo-edge"}]}'
            $script:Config = $autoStartTrueCfgPath
            Start-StartupReconciliationIfNeeded
            if ($script:MutationQueue.Count -ne 1 -or $script:MutationQueue.Peek().Command -ne 'reconcile') {
                throw 'Start-StartupReconciliationIfNeeded did not enqueue reconcile when settings.autoStart is true'
            }
            $script:MutationQueue.Clear()

            foreach ($invalidPayload in @(
                ([pscustomobject]@{ command = 'set-autostart' }),
                ([pscustomobject]@{ command = 'set-autostart'; autoStart = 'false' }),
                ([pscustomobject]@{ command = 'set-autostart'; autoStart = 0 }),
                ([pscustomobject]@{ command = 'set-autostart'; autoStart = $null })
            )) {
                $invalidAutoStartCode = ''
                try { [void](Invoke-ApiAction $invalidPayload) }
                catch { if ($_.Exception.Data.Contains('ManagerErrorCode')) { $invalidAutoStartCode = [string]$_.Exception.Data['ManagerErrorCode'] } }
                if ($invalidAutoStartCode -ne 'INVALID_REQUEST') {
                    throw "Invoke-ApiAction did not reject invalid set-autostart payload with INVALID_REQUEST (got '$invalidAutoStartCode')"
                }
            }

            $script:CapturedAutoStartCall = $null
            Set-Item Function:Invoke-ManagerJson -Value {
                param([string]$Command, [hashtable]$Parameters = @{})
                $script:CapturedAutoStartCall = @{ Command = $Command; Parameters = $Parameters }
                return [pscustomobject]@{ ok = $true; message = 'Disabled start on Windows sign-in for background tunnels.'; data = [pscustomobject]@{ autoStart = $false } }
            }
            $validAutoStartRes = Invoke-ApiAction ([pscustomobject]@{ command = 'set-autostart'; autoStart = $false })
            if (-not $validAutoStartRes.ok -or $validAutoStartRes.autoStart -ne $false -or
                $script:CapturedAutoStartCall.Command -ne 'set-autostart' -or
                $script:CapturedAutoStartCall.Parameters.AutoStart -ne 'off') {
                throw 'Invoke-ApiAction did not map set-autostart boolean cleanly to CLI -AutoStart off'
            }
        }
        finally {
            $script:MutationQueue.Clear()
            Set-Item Function:Test-ManagerHasActiveTasks -Value $origHasActive
            Set-Item Function:Invoke-ManagerJson -Value $origInvokeJson
        }
    }
    finally {
        if (Test-Path -LiteralPath $tempRoot) {
            Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Write-Host 'Release hardening tests passed'
