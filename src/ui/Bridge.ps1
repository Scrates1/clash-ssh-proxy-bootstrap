# Local state snapshot assembly and non-blocking async CLI subprocess scheduler for the React UI host.

if ($null -eq (Get-Variable -Name Utf8Encoding -Scope Script -ErrorAction SilentlyContinue) -or $null -eq $script:Utf8Encoding) {
    $script:Utf8Encoding = New-Object System.Text.UTF8Encoding($false)
}
if ($null -eq (Get-Variable -Name LogEntries -Scope Script -ErrorAction SilentlyContinue) -or $null -eq $script:LogEntries) {
    $script:LogEntries = New-Object 'System.Collections.Generic.List[object]'
}
if ($null -eq (Get-Variable -Name SshBootstrapProcesses -Scope Script -ErrorAction SilentlyContinue) -or $null -eq $script:SshBootstrapProcesses) {
    $script:SshBootstrapProcesses = @{}
}
$script:PendingStateContexts = New-Object 'System.Collections.Generic.List[object]'
$script:ActiveStateJob = $null
$script:StateEpoch = 0
$script:MutationQueue = New-Object 'System.Collections.Generic.Queue[object]'
$script:ActiveMutationJob = $null
$script:ActiveUpdateJobs = New-Object 'System.Collections.Generic.List[object]'
$script:ActiveSelfUpdateJob = $null
$script:SelfUpdateStatus = $null
$script:PendingHostRestart = $false
$script:PendingHostRestartAtUtc = [DateTime]::MaxValue

function Get-PropertyValue {
    param([AllowNull()]$Object, [string]$Name, $DefaultValue = $null)
    if ($null -ne $Object -and $null -ne $Object.PSObject.Properties[$Name] -and $null -ne $Object.$Name) {
        return $Object.$Name
    }
    return $DefaultValue
}

function Add-WebLog {
    param(
        [string]$Message,
        [ValidateSet('default', 'success', 'warning', 'error')]
        [string]$Tone = 'default'
    )

    if ([string]::IsNullOrWhiteSpace($Message)) { return }
    $cleanMessage = [regex]::Replace($Message, ([string][char]27) + '\[[0-?]*[ -/]*[@-~]', '')
    [void]$script:LogEntries.Insert(0, [pscustomobject]@{
        id = [Guid]::NewGuid().ToString('N')
        time = Get-Date -Format 'HH:mm:ss'
        message = $cleanMessage.Trim()
        tone = $Tone
    })
    while ($script:LogEntries.Count -gt 12) {
        $script:LogEntries.RemoveAt($script:LogEntries.Count - 1)
    }
}

function Get-WebConfigAutoStart {
    param([AllowNull()]$Config)

    $settingsObj = Get-PropertyValue $Config 'settings' $null
    if ($null -eq $settingsObj) { return $true }
    $rawAutoStart = Get-PropertyValue $settingsObj 'autoStart' $null
    if ($rawAutoStart -is [bool]) { return [bool]$rawAutoStart }
    return $true
}

function Read-WebConfig {
    $fallback = [pscustomobject]@{
        version = 1
        proxy = [pscustomobject]@{ localHost = '127.0.0.1'; localPort = 7897 }
        defaults = [pscustomobject]@{ sshPort = 22; identityFile = '~/.ssh/id_ed25519'; remoteProxyPort = 17897; noProxyExtra = @() }
        settings = [pscustomobject]@{ autoStart = $true }
        targets = @()
    }
    if ([string]::IsNullOrWhiteSpace($script:Config) -or -not (Test-Path -LiteralPath $script:Config -PathType Leaf)) {
        return $fallback
    }
    try {
        $raw = Read-Utf8TextFile $script:Config
        if (-not $raw.TrimStart().StartsWith('{')) { return $fallback }
        return ($raw | ConvertFrom-Json)
    }
    catch {
        return $fallback
    }
}

function Test-WebTargetManagedIdentity {
    param(
        [string]$TargetId,
        [string]$IdentityFile
    )

    if ($TargetId -notmatch '^tgt-[0-9a-f]{32}$' -or [string]::IsNullOrWhiteSpace($IdentityFile)) {
        return $false
    }
    try {
        $actual = (Resolve-ManagerPath -Path $IdentityFile).ToUpperInvariant()
        $candidateRoots = @()
        if (-not [string]::IsNullOrWhiteSpace($script:Config)) {
            $candidateRoots += (Join-Path (Split-Path -Parent (Resolve-ManagerPath -Path $script:Config)) 'keys')
        }
        $candidateRoots += (Join-Path (Split-Path -Parent (Get-DefaultConfigPath)) 'keys')
        foreach ($root in ($candidateRoots | Select-Object -Unique)) {
            $expected = (Resolve-ManagerPath -Path (Join-Path $root "$TargetId.ed25519")).ToUpperInvariant()
            if ([string]::Equals($actual, $expected, [StringComparison]::OrdinalIgnoreCase)) {
                return $true
            }
        }
        return $false
    }
    catch {
        return $false
    }
}

function Invoke-ManagerCommand {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Command,
        [hashtable]$Parameters = @{}
    )

    if (-not (Test-Path -LiteralPath $script:ManagerPath -PathType Leaf)) {
        throw "Manager script was not found: $script:ManagerPath"
    }
    $invokeParameters = @{ Config = $script:Config; Confirm = $false; ThrowOnFailure = $true }
    foreach ($key in $Parameters.Keys) {
        $value = $Parameters[$key]
        if ($null -eq $value) { continue }
        $invokeParameters[$key] = $value
    }
    $previousErrorAction = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $rawRecords = @(& $script:ManagerPath $Command @invokeParameters 2>&1)
    }
    finally {
        $ErrorActionPreference = $previousErrorAction
    }
    $records = @(
        $rawRecords | Where-Object {
            $_ -isnot [System.Management.Automation.ProgressRecord] -and
            $_ -isnot [System.Management.Automation.ErrorRecord] -and
            $_ -isnot [System.Management.Automation.WarningRecord]
        }
    )
    $text = (@($records | ForEach-Object { [string]$_ }) -join [Environment]::NewLine).Trim()
    if ($records.Count -gt 0 -and [string]::IsNullOrWhiteSpace($text)) {
        throw "$Command returned no output"
    }
    return $text
}

function Invoke-ManagerJson {
    param(
        [string]$Command,
        [hashtable]$Parameters = @{}
    )

    $Parameters.Json = $true
    $text = Invoke-ManagerCommand $Command $Parameters
    if ([string]::IsNullOrWhiteSpace($text)) {
        throw "$Command returned no JSON result"
    }
    try {
        return ($text | ConvertFrom-Json)
    }
    catch {
        throw "$Command returned invalid JSON: $text"
    }
}

function ConvertTo-StatusLookupMap {
    param($StatusPayload)

    $map = @{}
    if ($null -eq $StatusPayload) { return $map }
    $items = New-Object 'System.Collections.Generic.List[object]'
    foreach ($entry in @($StatusPayload)) {
        if ($entry -is [System.Array]) {
            foreach ($nested in $entry) { [void]$items.Add($nested) }
        }
        elseif ($null -ne $entry) {
            [void]$items.Add($entry)
        }
    }
    foreach ($item in $items) {
        $name = [string](Get-PropertyValue $item 'Name' '')
        if (-not [string]::IsNullOrWhiteSpace($name)) {
            $map[$name] = $item
        }
    }
    return $map
}

function Build-LiveStatePayload {
    param(
        $Config,
        $ConfigError,
        [hashtable]$StatusMap
    )

    $proxy = Get-PropertyValue $Config 'proxy' ([pscustomobject]@{ localHost = '127.0.0.1'; localPort = 7897 })
    $localHost = [string](Get-PropertyValue $proxy 'localHost' '127.0.0.1')
    $localPort = [int](Get-PropertyValue $proxy 'localPort' 7897)
    $defaults = Get-PropertyValue $Config 'defaults' ([pscustomobject]@{ sshPort = 22; identityFile = '~/.ssh/id_ed25519'; remoteProxyPort = 17897; noProxyExtra = @() })
    $autoStartEnabled = Get-WebConfigAutoStart $Config
    $autoStartDriftedCount = 0
    $hasTriggerDriftCheck = $null -eq $ConfigError -and ($null -ne (Get-Command Get-UiTaskLogonTriggerSyncState -ErrorAction SilentlyContinue))

    $targets = foreach ($rawTarget in @($Config.targets)) {
        $name = [string](Get-PropertyValue $rawTarget 'name' '')
        $targetId = [string](Get-PropertyValue $rawTarget 'id' (Get-LegacyTargetId $name))
        $hostName = [string](Get-PropertyValue $rawTarget 'host' '')
        $userName = [string](Get-PropertyValue $rawTarget 'user' '')
        $safeTaskDefault = 'ClashProxyTo-' + [regex]::Replace($name, '[^A-Za-z0-9._-]', '-')
        $taskName = [string](Get-PropertyValue $rawTarget 'taskName' $safeTaskDefault)
        $enabled = [bool](Get-PropertyValue $rawTarget 'enabled' $true)
        $sshPort = [int](Get-PropertyValue $rawTarget 'sshPort' (Get-PropertyValue $defaults 'sshPort' 22))
        $identityFile = [string](Get-PropertyValue $rawTarget 'identityFile' (Get-PropertyValue $defaults 'identityFile' '~/.ssh/id_ed25519'))
        $inferredManaged = Test-WebTargetManagedIdentity -TargetId $targetId -IdentityFile $identityFile
        $identityManaged = [bool](Get-PropertyValue $rawTarget 'identityManaged' $inferredManaged)
        $remoteProxyPort = [int](Get-PropertyValue $rawTarget 'remoteProxyPort' (Get-PropertyValue $defaults 'remoteProxyPort' 17897))
        $status = if ($null -ne $StatusMap -and $StatusMap.ContainsKey($name)) { $StatusMap[$name] } else { $null }
        if ($hasTriggerDriftCheck) {
            $syncState = Get-UiTaskLogonTriggerSyncState -TaskName $taskName -TargetName $name -Destination "$userName@$hostName" -DesiredAutoStart $autoStartEnabled
            if ($syncState -eq 'drifted') {
                $autoStartDriftedCount++
            }
        }
        $defaultTaskState = if ($null -ne (Get-Command Get-UiTaskStateFast -ErrorAction SilentlyContinue)) {
            $fastState = Get-UiTaskStateFast $taskName
            if ($fastState -ne 'Missing') { $fastState } elseif ($enabled) { 'Unknown' } else { 'Disabled' }
        }
        elseif ($enabled) { 'Unknown' } else { 'Disabled' }
        $defaultProxyState = if ($enabled) { 'UNKNOWN' } else { 'DISABLED' }
        $noProxyExtra = @(
            (Get-PropertyValue $rawTarget 'noProxyExtra' (Get-PropertyValue $defaults 'noProxyExtra' @())) |
                Where-Object { $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_) }
        )
        [ordered]@{
            id = $targetId
            name = $name
            host = $hostName
            user = $userName
            destination = [string](Get-PropertyValue $status 'Destination' "$userName@$hostName")
            task = $taskName
            taskState = [string](Get-PropertyValue $status 'TaskState' $defaultTaskState)
            enabled = $enabled
            ssh = [string](Get-PropertyValue $status 'SSH' 'UNKNOWN')
            proxy = [string](Get-PropertyValue $status 'Proxy' $defaultProxyState)
            remotePort = $remoteProxyPort
            sshPort = $sshPort
            identityFile = $identityFile
            identityManaged = $identityManaged
            noProxyExtra = $noProxyExtra
            checkedAt = [string](Get-PropertyValue $status 'CheckedAt' '')
            durationMs = [int](Get-PropertyValue $status 'DurationMs' 0)
        }
    }

    $runningVer = if ($null -ne (Get-Command Resolve-EffectiveRunningVersion -ErrorAction SilentlyContinue)) {
        Resolve-EffectiveRunningVersion -RepositoryRoot $script:RepositoryRoot
    } else { '0.0.0' }
    $diskVer = if ($null -ne (Get-Command Read-ValidDiskManagerVersion -ErrorAction SilentlyContinue)) {
        Read-ValidDiskManagerVersion -RepositoryRoot $script:RepositoryRoot
    } else { $runningVer }
    $restartReq = (-not [string]::IsNullOrWhiteSpace($diskVer)) -and ($diskVer -ne $runningVer)
    $isElevated = if ($null -ne (Get-Command Test-Administrator -ErrorAction SilentlyContinue)) {
        [bool](Test-Administrator)
    } else { $false }

    $state = [ordered]@{
        mode = 'live'
        configPath = $script:Config
        localProxy = [ordered]@{
            host = $localHost
            port = $localPort
            up = Test-LocalTcpEndpoint -HostName $localHost -Port $localPort -TimeoutMilliseconds 600
        }
        settings = [ordered]@{
            autoStart = $autoStartEnabled
            autoStartDriftedCount = $autoStartDriftedCount
        }
        targets = @($targets | ForEach-Object { $_ })
        logs = @($script:LogEntries | ForEach-Object { $_ })
        checkedAt = (Get-Date).ToUniversalTime().ToString('o')
        runtime = [ordered]@{
            currentVersion = $runningVer
            diskVersion = if (-not [string]::IsNullOrWhiteSpace($diskVer)) { $diskVer } else { '' }
            restartRequired = $restartReq
            isElevated = $isElevated
        }
    }
    if ($null -ne $ConfigError) {
        $state.configError = $ConfigError
    }
    return $state
}

function Get-LiveState {
    $config = Read-WebConfig
    $configError = Get-ManagerConfigValidationState -ConfigPath $script:Config -ManagerPath $script:ManagerPath
    $statusMap = @{}
    if ($null -eq $configError -and @($config.targets).Count -gt 0) {
        try {
            $statusMap = ConvertTo-StatusLookupMap (Invoke-ManagerJson 'status')
        }
        catch {
            Add-WebLog "Status refresh could not complete: $($_.Exception.Message)" 'warning'
        }
    }
    return Build-LiveStatePayload -Config $config -ConfigError $configError -StatusMap $statusMap
}

function Get-TargetCommandParameters {
    param($Target)

    $parameters = @{ Name = [string](Get-PropertyValue $Target 'name' '') }
    foreach ($mapping in @(
        @('id', 'TargetId'),
        @('host', 'RemoteHost'),
        @('user', 'RemoteUser'),
        @('sshPort', 'SshPort'),
        @('identityFile', 'IdentityFile'),
        @('remoteProxyPort', 'RemoteProxyPort'),
        @('taskName', 'TaskName')
    )) {
        $value = Get-PropertyValue $Target $mapping[0] $null
        if ($null -ne $value -and -not [string]::IsNullOrWhiteSpace([string]$value)) {
            $parameters[$mapping[1]] = $value
        }
    }
    if ($null -ne $Target -and $null -ne $Target.PSObject.Properties['noProxyExtra']) {
        $extra = [string](Get-PropertyValue $Target 'noProxyExtra' '')
        $parameters.NoProxyExtra = @($extra -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    }
    return $parameters
}

function Start-InteractiveBootstrap {
    param($Target)

    $idKey = [string](Get-PropertyValue $Target 'id' '')
    $connKey = '{0}@{1}:{2}' -f `
        ([string](Get-PropertyValue $Target 'user' '')).Trim().ToLowerInvariant(), `
        ([string](Get-PropertyValue $Target 'host' '')).Trim().ToLowerInvariant(), `
        ([int](Get-PropertyValue $Target 'sshPort' 22))

    foreach ($candidateKey in @($idKey, $connKey)) {
        if ([string]::IsNullOrWhiteSpace($candidateKey)) { continue }
        $existingProcess = Get-TrackedUiProcess -Registry $script:SshBootstrapProcesses -Key $candidateKey
        if ($null -ne $existingProcess) {
            [void](Show-UiProcessWindow -Process $existingProcess -WindowTitles @('Clash SSH Proxy - SSH key setup'))
            return [pscustomobject]@{ Started = $false; AlreadyRunning = $true }
        }
    }

    $process = Start-InteractiveSshBootstrapProcess `
        -ManagerPath $script:ManagerPath `
        -Config $script:Config `
        -Parameters (Get-TargetCommandParameters $Target) `
        -WorkingDirectory $script:RepositoryRoot
    if (-not [string]::IsNullOrWhiteSpace($idKey)) {
        $script:SshBootstrapProcesses[$idKey] = $process
    }
    $script:SshBootstrapProcesses[$connKey] = $process
    return [pscustomobject]@{ Started = $true; AlreadyRunning = $false }
}

function Invoke-ApiAction {
    param($Body)

    $command = [string](Get-PropertyValue $Body 'command' '')
    $target = Get-PropertyValue $Body 'target' $null
    $deleteIdentityFile = [bool](Get-PropertyValue $Body 'deleteIdentityFile' $false)
    $skipRemoteUninstall = [bool](Get-PropertyValue $Body 'skipRemoteUninstall' $false)
    if ($command -notin @('status', 'add', 'update', 'update-all', 'enable', 'disable', 'remove', 'prepare-ssh', 'bootstrap-key', 'set-autostart')) {
        throw (New-ManagerActionException 'INVALID_COMMAND' "Unsupported manager action: $command" @{ command = $command })
    }
    if ($command -eq 'status') {
        Add-WebLog 'Health check requested.'
        return [ordered]@{ ok = $true; message = 'Health check completed.' }
    }
    if ($command -eq 'update-all') {
        $output = Invoke-ManagerCommand 'update-all' @{}
        $message = if ([string]::IsNullOrWhiteSpace($output)) { 'All targets were updated.' } else { $output }
        Add-WebLog $message 'success'
        return [ordered]@{ ok = $true; message = $message }
    }
    if ($command -eq 'set-autostart') {
        if ($null -eq $Body -or $null -eq $Body.PSObject.Properties['autoStart'] -or $Body.autoStart -isnot [bool]) {
            throw (New-ManagerActionException 'INVALID_REQUEST' "Action 'set-autostart' requires a boolean 'autoStart' field." @{})
        }
        $autoStartBool = [bool]$Body.autoStart
        $autoStartArg = if ($autoStartBool) { 'on' } else { 'off' }
        $result = Invoke-ManagerJson 'set-autostart' @{ AutoStart = $autoStartArg }
        $resultData = Get-PropertyValue $result 'data' $null
        $effectiveAutoStart = [bool](Get-PropertyValue $resultData 'autoStart' $autoStartBool)
        $message = [string](Get-PropertyValue $result 'message' $(if ($effectiveAutoStart) { 'Enabled start on Windows sign-in for background tunnels.' } else { 'Disabled start on Windows sign-in for background tunnels.' }))
        Add-WebLog $message 'success'
        return [ordered]@{ ok = $true; message = $message; autoStart = $effectiveAutoStart }
    }
    if ($null -eq $target) {
        throw "Action '$command' requires a target."
    }
    $parameters = Get-TargetCommandParameters $target
    if ($command -eq 'bootstrap-key') {
        $bootstrapIdentityFile = [string](Get-PropertyValue $Body 'bootstrapIdentityFile' '')
        if (-not [string]::IsNullOrWhiteSpace($bootstrapIdentityFile)) {
            $parameters.BootstrapIdentityFile = Assert-UiBootstrapIdentityPath $bootstrapIdentityFile
            $result = Invoke-ManagerJson 'bootstrap-key' $parameters
            Add-WebLog "Deployed dedicated SSH key for $($parameters.Name) using an existing key." 'success'
            return [ordered]@{
                ok = $true
                message = [string](Get-PropertyValue $result 'message' 'Dedicated SSH key deployed.')
                ready = $true
                alreadyRunning = $false
            }
        }
        $launch = Start-InteractiveBootstrap $target
        if ($launch.AlreadyRunning) {
            Add-WebLog "The interactive SSH key setup window for $($parameters.Name) is already open." 'warning'
            return [ordered]@{ ok = $true; message = 'Interactive SSH setup is already open.'; alreadyRunning = $true }
        }
        Add-WebLog "Opened an interactive SSH key setup window for $($parameters.Name)." 'success'
        return [ordered]@{ ok = $true; message = 'Interactive SSH setup opened.'; alreadyRunning = $false }
    }
    if ($command -eq 'prepare-ssh') {
        $readiness = Invoke-ManagerJson 'prepare-ssh' $parameters
        Add-WebLog "SSH readiness checked for $($parameters.Name)." 'success'
        return [ordered]@{
            ok = $true
            message = 'SSH readiness checked.'
            ready = [bool](Get-PropertyValue $readiness 'Ready' $false)
            interactionRequired = [bool](Get-PropertyValue $readiness 'InteractionRequired' $false)
            identityCreated = [bool](Get-PropertyValue $readiness 'IdentityCreated' $false)
            publicKeyUpdated = [bool](Get-PropertyValue $readiness 'PublicKeyUpdated' $false)
        }
    }
    if ($command -eq 'remove') {
        if ($deleteIdentityFile) { $parameters.DeleteIdentityFile = $true }
        if ($skipRemoteUninstall) { $parameters.SkipRemoteUninstall = $true }
    }
    $output = Invoke-ManagerCommand $command $parameters
    $message = if ([string]::IsNullOrWhiteSpace($output)) { "$command completed." } else { $output }
    $tone = if ($command -eq 'remove') { 'warning' } else { 'success' }
    Add-WebLog $message $tone
    return [ordered]@{ ok = $true; message = $message }
}

function Get-HostPowerShellExecutable {
    try {
        $selfPath = (Get-Process -Id $PID -ErrorAction Stop).Path
        if (-not [string]::IsNullOrWhiteSpace($selfPath) -and (Test-Path -LiteralPath $selfPath -PathType Leaf)) {
            return $selfPath
        }
    }
    catch {}
    return (Get-Command powershell.exe -ErrorAction Stop).Source
}

function Start-EncodedPowerShellSubprocess {
    param([string]$ScriptSource)

    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($ScriptSource))
    $args = @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded)
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = Get-HostPowerShellExecutable
    $startInfo.Arguments = ($args | ForEach-Object { ConvertTo-WindowsArgument ([string]$_) }) -join ' '
    $startInfo.WorkingDirectory = $script:RepositoryRoot
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.StandardOutputEncoding = $script:Utf8Encoding
    $startInfo.StandardErrorEncoding = $script:Utf8Encoding

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $startInfo
    if (-not $process.Start()) {
        $process.Dispose()
        throw 'Unable to start background PowerShell worker.'
    }
    $process.StandardInput.Close()
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    return [pscustomobject]@{
        Process = $process
        StdoutTask = $stdoutTask
        StderrTask = $stderrTask
        StartedAt = [Diagnostics.Stopwatch]::StartNew()
    }
}

function Start-CliJsonSubprocess {
    param(
        [string]$Command,
        [hashtable]$Parameters = @{}
    )

    $payload = [ordered]@{
        managerPath = $script:ManagerPath
        config = $script:Config
        command = $Command
        parameters = $Parameters
    }
    $payloadBase64 = [Convert]::ToBase64String($script:Utf8Encoding.GetBytes(($payload | ConvertTo-Json -Depth 8 -Compress)))
    $workerScript = @"
`$ErrorActionPreference = 'Stop'
`$utf8 = New-Object System.Text.UTF8Encoding(`$false)
`$OutputEncoding = `$utf8
try { [Console]::OutputEncoding = `$utf8 } catch {}
`$payloadJson = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$payloadBase64'))
`$payload = `$payloadJson | ConvertFrom-Json
`$invokeParams = @{ Config = [string]`$payload.config; Confirm = `$false; Json = `$true }
if (`$null -ne `$payload.parameters) {
    foreach (`$prop in `$payload.parameters.PSObject.Properties) {
        if (`$prop.Name -eq 'NoProxyExtra') {
            `$invokeParams['NoProxyExtra'] = [string[]]@(`$prop.Value | ForEach-Object { [string]`$_ })
        }
        elseif (`$prop.Value -is [bool]) {
            if ([bool]`$prop.Value) { `$invokeParams[`$prop.Name] = `$true }
        }
        elseif (`$null -ne `$prop.Value) {
            `$invokeParams[`$prop.Name] = `$prop.Value
        }
    }
}
`$global:LASTEXITCODE = 0
& ([string]`$payload.managerPath) ([string]`$payload.command) @invokeParams
if (`$LASTEXITCODE -ne 0) { exit `$LASTEXITCODE }
exit 0
"@
    return Start-EncodedPowerShellSubprocess -ScriptSource $workerScript
}

function Start-UpdateCheckSubprocess {
    param([bool]$Force)

    $commonPath = Join-Path $script:RepositoryRoot 'src/Common.ps1'
    $updateModulePath = Join-Path $script:UiModuleRoot 'UpdateCheck.ps1'
    $testApiUrl = if ([bool]$script:BrowserTestMode -and -not [string]::IsNullOrWhiteSpace($script:TestUpdateApiUrl)) { [string]$script:TestUpdateApiUrl } else { '' }
    $payload = [ordered]@{
        commonPath = $commonPath
        updateModulePath = $updateModulePath
        configPath = $script:Config
        repoRoot = $script:RepositoryRoot
        force = $Force
        testApiUrl = $testApiUrl
        allowLoopbackHttp = ([bool]$script:BrowserTestMode -and -not [string]::IsNullOrWhiteSpace($testApiUrl))
    }
    $payloadBase64 = [Convert]::ToBase64String($script:Utf8Encoding.GetBytes(($payload | ConvertTo-Json -Depth 4 -Compress)))
    $workerScript = @"
`$ErrorActionPreference = 'Stop'
`$utf8 = New-Object System.Text.UTF8Encoding(`$false)
`$OutputEncoding = `$utf8
try { [Console]::OutputEncoding = `$utf8 } catch {}
`$payload = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$payloadBase64')) | ConvertFrom-Json
. ([string]`$payload.commonPath)
. ([string]`$payload.updateModulePath)
`$invokeParams = @{
    ConfigPath = [string]`$payload.configPath
    RepositoryRoot = [string]`$payload.repoRoot
    Force = [bool]`$payload.force
}
if (-not [string]::IsNullOrWhiteSpace([string]`$payload.testApiUrl)) {
    `$invokeParams['ApiUrl'] = [string]`$payload.testApiUrl
}
if ([bool]`$payload.allowLoopbackHttp) {
    `$invokeParams['AllowLoopbackHttpForTests'] = `$true
}
`$status = Get-ManagerUpdateStatus @invokeParams
ConvertTo-Json -InputObject `$status -Depth 6 -Compress
"@
    return Start-EncodedPowerShellSubprocess -ScriptSource $workerScript
}

function Start-NewActiveStateJob {
    $worker = Start-CliJsonSubprocess -Command 'status'
    $worker | Add-Member -NotePropertyName 'StateEpoch' -NotePropertyValue $script:StateEpoch -Force
    return $worker
}

function Test-SelfUpdateOrRestartActive {
    return ($null -ne $script:ActiveSelfUpdateJob) -or [bool]$script:PendingHostRestart
}

function Test-ActiveSshBootstrapProcesses {
    foreach ($entry in $script:SshBootstrapProcesses.GetEnumerator()) {
        $proc = $entry.Value
        if ($null -ne $proc) {
            try {
                if (-not $proc.HasExited) { return $true }
            }
            catch {}
        }
    }
    return $false
}

function Start-SelfUpdateSubprocess {
    param(
        [string]$TargetVersion = '',
        [string]$ApplyingFlagPath = ''
    )

    $commonPath = Join-Path $script:RepositoryRoot 'src/Common.ps1'
    $updateModulePath = Join-Path $script:UiModuleRoot 'UpdateCheck.ps1'
    $selfUpdateModulePath = Join-Path $script:UiModuleRoot 'SelfUpdate.ps1'
    $runningVer = Resolve-EffectiveRunningVersion -RepositoryRoot $script:RepositoryRoot
    $testApiUrl = if ([bool]$script:BrowserTestMode -and -not [string]::IsNullOrWhiteSpace($script:TestUpdateApiUrl)) { [string]$script:TestUpdateApiUrl } else { '' }
    $testStagingRoot = if ([bool]$script:BrowserTestMode -and -not [string]::IsNullOrWhiteSpace($script:TestStagingRoot)) { [string]$script:TestStagingRoot } else { '' }

    $payload = [ordered]@{
        commonPath = $commonPath
        updateModulePath = $updateModulePath
        selfUpdateModulePath = $selfUpdateModulePath
        configPath = $script:Config
        repoRoot = $script:RepositoryRoot
        runningVersion = $runningVer
        targetVersion = $TargetVersion
        applyingFlagPath = $ApplyingFlagPath
        testApiUrl = $testApiUrl
        testStagingRoot = $testStagingRoot
        allowLoopbackHttp = ([bool]$script:BrowserTestMode -and -not [string]::IsNullOrWhiteSpace($testApiUrl))
    }
    $payloadBase64 = [Convert]::ToBase64String($script:Utf8Encoding.GetBytes(($payload | ConvertTo-Json -Depth 5 -Compress)))
    $workerScript = @"
`$ErrorActionPreference = 'Stop'
`$utf8 = New-Object System.Text.UTF8Encoding(`$false)
`$OutputEncoding = `$utf8
try { [Console]::OutputEncoding = `$utf8 } catch {}
try {
    `$payload = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$payloadBase64')) | ConvertFrom-Json
    . ([string]`$payload.commonPath)
    . ([string]`$payload.updateModulePath)
    . ([string]`$payload.selfUpdateModulePath)
    `$invokeParams = @{
        ConfigPath = [string]`$payload.configPath
        RepositoryRoot = [string]`$payload.repoRoot
        RunningVersion = [string]`$payload.runningVersion
        ExpectedTargetVersion = [string]`$payload.targetVersion
        ApplyingFlagPath = [string]`$payload.applyingFlagPath
    }
    if (-not [string]::IsNullOrWhiteSpace([string]`$payload.testApiUrl)) {
        `$invokeParams['ApiUrl'] = [string]`$payload.testApiUrl
    }
    if (-not [string]::IsNullOrWhiteSpace([string]`$payload.testStagingRoot)) {
        `$invokeParams['StagingRoot'] = [string]`$payload.testStagingRoot
    }
    if ([bool]`$payload.allowLoopbackHttp) {
        `$invokeParams['AllowLoopbackHttpForTests'] = `$true
    }
    `$res = Invoke-ManagerSelfUpdate @invokeParams
    ConvertTo-Json -InputObject `$res -Depth 6 -Compress
    exit 0
}
catch {
    `$err = `$_.Exception
    `$code = if (`$err.Data.Contains('ManagerErrorCode')) { [string]`$err.Data['ManagerErrorCode'] } else { 'UPDATE_FAILED' }
    `$details = if (`$err.Data.Contains('ManagerErrorDetails')) { `$err.Data['ManagerErrorDetails'] } else { @{} }
    `$out = [ordered]@{ ok = `$false; code = `$code; error = `$err.Message; details = `$details }
    ConvertTo-Json -InputObject `$out -Depth 6 -Compress
    exit 1
}
"@
    return Start-EncodedPowerShellSubprocess -ScriptSource $workerScript
}

function Request-LiveStateAsync {
    param([System.Net.HttpListenerContext]$Context)

    $config = Read-WebConfig
    if (Test-SelfUpdateOrRestartActive) {
        Write-JsonResponse $Context 200 (Build-LiveStatePayload -Config $config -ConfigError $null -StatusMap @{})
        return
    }
    $configError = Get-ManagerConfigValidationState -ConfigPath $script:Config -ManagerPath $script:ManagerPath
    if ($null -ne $configError -or @($config.targets).Count -eq 0 -or -not (Test-Path -LiteralPath $script:ManagerPath -PathType Leaf)) {
        Write-JsonResponse $Context 200 (Build-LiveStatePayload -Config $config -ConfigError $configError -StatusMap @{})
        return
    }

    [void]$script:PendingStateContexts.Add($Context)
    if ($null -eq $script:ActiveStateJob -and -not (Test-BridgeMutationsInFlight)) {
        try {
            $script:ActiveStateJob = Start-NewActiveStateJob
        }
        catch {
            $script:PendingStateContexts.Clear()
            Add-WebLog "Status refresh could not start: $($_.Exception.Message)" 'warning'
            Write-JsonResponse $Context 200 (Build-LiveStatePayload -Config $config -ConfigError $null -StatusMap @{})
        }
    }
}

function Request-UpdateStatusAsync {
    param(
        [System.Net.HttpListenerContext]$Context,
        [bool]$Force,
        [bool]$SkipNetwork,
        [bool]$CachedOnly = $false
    )

    if ($CachedOnly -or $SkipNetwork -or (Test-SelfUpdateOrRestartActive) -or (-not $Force -and (Test-ManagerUpdateCacheFresh -ConfigPath $script:Config))) {
        $useCachedOnly = $CachedOnly -or (Test-SelfUpdateOrRestartActive)
        $fastResult = Get-ManagerUpdateStatus -ConfigPath $script:Config -Force:$Force -SkipNetwork:$SkipNetwork -CachedOnly:$useCachedOnly -SelfUpdateState $script:SelfUpdateStatus
        Write-JsonResponse $Context 200 $fastResult
        return
    }

    try {
        $worker = Start-UpdateCheckSubprocess -Force $Force
        [void]$script:ActiveUpdateJobs.Add([pscustomobject]@{
            Context = $Context
            Force = $Force
            Worker = $worker
        })
    }
    catch {
        $fallback = Get-ManagerUpdateStatus -ConfigPath $script:Config -SkipNetwork -SelfUpdateState $script:SelfUpdateStatus
        $fallback.checkFailed = $Force
        Write-JsonResponse $Context 200 $fallback
    }
}

function Request-SelfUpdateApplyAsync {
    param(
        [System.Net.HttpListenerContext]$Context,
        $Body
    )

    if ($null -ne $script:ActiveSelfUpdateJob -and $null -ne $script:SelfUpdateStatus) {
        Write-JsonResponse $Context 202 $script:SelfUpdateStatus
        return
    }
    if ((Test-BridgeMutationsInFlight) -or (Test-ActiveSshBootstrapProcesses)) {
        Write-JsonResponse $Context 409 ([ordered]@{
            code = 'UPDATE_BUSY'
            error = 'Another manager operation or SSH setup window is active. Wait for it to finish before updating.'
        })
        return
    }
    $cap = Get-RepositoryUpdateCapabilities -RepositoryRoot $script:RepositoryRoot
    if (-not $cap.CanSelfUpdate) {
        Write-JsonResponse $Context 400 ([ordered]@{
            code = 'UPDATE_NOT_SUPPORTED'
            error = "Automatic self-update is unavailable ($($cap.DisabledReason))."
            details = @{ reason = [string]$cap.DisabledReason }
        })
        return
    }

    $requestedTarget = ConvertTo-NormalizedReleaseVersion ([string](Get-PropertyValue $Body 'targetVersion' ''))
    $jobId = [Guid]::NewGuid().ToString('N').Substring(0, 12)
    $script:SelfUpdateStatus = [ordered]@{
        jobId = $jobId
        state = 'running'
        stage = 'preparing'
        targetVersion = if (-not [string]::IsNullOrWhiteSpace($requestedTarget)) { $requestedTarget } else { '' }
        error = ''
        code = ''
    }
    $script:ActiveSelfUpdateJob = [pscustomobject]@{
        JobId = $jobId
        TargetVersion = if (-not [string]::IsNullOrWhiteSpace($requestedTarget)) { $requestedTarget } else { '' }
        ApplyingFlagPath = (Join-Path ([IO.Path]::GetTempPath()) "clash-selfupdate-applying-$jobId.flag")
        Worker = $null
        StartedAt = [Diagnostics.Stopwatch]::StartNew()
    }
    Add-WebLog 'Downloading and verifying manager update...'
    Write-JsonResponse $Context 202 $script:SelfUpdateStatus
}

function Request-HostRestart {
    param([System.Net.HttpListenerContext]$Context)

    $diskVer = Read-ValidDiskManagerVersion -RepositoryRoot $script:RepositoryRoot
    if ([bool]$script:PendingHostRestart) {
        Write-JsonResponse $Context 200 ([ordered]@{
            ok = $true
            restarting = $true
            targetVersion = if (-not [string]::IsNullOrWhiteSpace($diskVer)) { $diskVer } else { '' }
        })
        return
    }
    if (($null -ne $script:ActiveMutationJob) -or ($script:MutationQueue.Count -gt 0) -or ($null -ne $script:ActiveSelfUpdateJob) -or (Test-ActiveSshBootstrapProcesses)) {
        Write-JsonResponse $Context 409 ([ordered]@{
            code = 'UPDATE_BUSY'
            error = 'Another manager operation or SSH setup window is active. Wait for it to finish before restarting.'
        })
        return
    }
    if ([string]::IsNullOrWhiteSpace($diskVer)) {
        Write-JsonResponse $Context 400 ([ordered]@{
            code = 'UPDATE_PAYLOAD_INVALID'
            error = 'Cannot restart because VERSION on disk is missing or invalid.'
        })
        return
    }
    try {
        Assert-ValidUpdatePayloadRoot -PayloadRoot $script:RepositoryRoot -ExpectedVersion $diskVer
    }
    catch {
        Write-JsonResponse $Context 500 (ConvertTo-ManagerApiError $_.Exception)
        return
    }

    $script:PendingHostRestart = $true
    $script:PendingHostRestartAtUtc = [DateTime]::UtcNow.AddMilliseconds(180)
    Add-WebLog "Restarting local manager host to load v$diskVer..." 'success'
    Write-JsonResponse $Context 200 ([ordered]@{
        ok = $true
        restarting = $true
        targetVersion = $diskVer
    })
}

function Test-HostRestartReady {
    return [bool]$script:PendingHostRestart -and
        ([DateTime]::UtcNow -ge $script:PendingHostRestartAtUtc) -and
        ($null -eq $script:ActiveMutationJob) -and
        ($script:MutationQueue.Count -eq 0) -and
        ($null -eq $script:ActiveSelfUpdateJob)
}

function Request-ApiActionAsync {
    param(
        [System.Net.HttpListenerContext]$Context,
        $Body
    )

    if (Test-SelfUpdateOrRestartActive) {
        Write-JsonResponse $Context 409 ([ordered]@{
            code = 'UPDATE_IN_PROGRESS'
            error = 'Manager update or restart is in progress. Please wait a moment.'
        })
        return
    }

    $command = [string](Get-PropertyValue $Body 'command' '')
    $target = Get-PropertyValue $Body 'target' $null
    $deleteIdentityFile = [bool](Get-PropertyValue $Body 'deleteIdentityFile' $false)
    $skipRemoteUninstall = [bool](Get-PropertyValue $Body 'skipRemoteUninstall' $false)

    if ($command -notin @('status', 'add', 'update', 'update-all', 'enable', 'disable', 'remove', 'prepare-ssh', 'bootstrap-key', 'set-autostart')) {
        Write-JsonResponse $Context 400 ([ordered]@{ code = 'INVALID_COMMAND'; error = "Unsupported manager action: $command" })
        return
    }
    if ($command -eq 'status') {
        Add-WebLog 'Health check requested.'
        Write-JsonResponse $Context 200 ([ordered]@{ ok = $true; message = 'Health check completed.' })
        return
    }
    if ($command -eq 'update-all') {
        $script:StateEpoch++
        $script:MutationQueue.Enqueue([pscustomobject]@{
            Source = 'http'
            Context = $Context
            Command = 'update-all'
            TargetName = ''
            Parameters = @{}
        })
        return
    }
    if ($command -eq 'set-autostart') {
        if ($null -eq $Body -or $null -eq $Body.PSObject.Properties['autoStart'] -or $Body.autoStart -isnot [bool]) {
            Write-JsonResponse $Context 400 ([ordered]@{ code = 'INVALID_REQUEST'; error = "Action 'set-autostart' requires a boolean 'autoStart' field." })
            return
        }
        $autoStartArg = if ([bool]$Body.autoStart) { 'on' } else { 'off' }
        $script:StateEpoch++
        $script:MutationQueue.Enqueue([pscustomobject]@{
            Source = 'http'
            Context = $Context
            Command = 'set-autostart'
            TargetName = ''
            Parameters = @{ AutoStart = $autoStartArg }
        })
        return
    }
    if ($null -eq $target) {
        Write-JsonResponse $Context 400 ([ordered]@{ code = 'INVALID_REQUEST'; error = "Action '$command' requires a target." })
        return
    }

    $parameters = Get-TargetCommandParameters $target
    if ($command -eq 'bootstrap-key') {
        $bootstrapIdentityFile = [string](Get-PropertyValue $Body 'bootstrapIdentityFile' '')
        if ([string]::IsNullOrWhiteSpace($bootstrapIdentityFile)) {
            try {
                Write-JsonResponse $Context 200 (Invoke-ApiAction $Body)
            }
            catch {
                Add-WebLog $_.Exception.Message 'error'
                Write-JsonResponse $Context 500 (ConvertTo-ManagerApiError $_.Exception)
            }
            return
        }
        try {
            $parameters.BootstrapIdentityFile = Assert-UiBootstrapIdentityPath $bootstrapIdentityFile
        }
        catch {
            Add-WebLog $_.Exception.Message 'error'
            Write-JsonResponse $Context 500 (ConvertTo-ManagerApiError $_.Exception)
            return
        }
    }
    if ($command -eq 'remove') {
        if ($deleteIdentityFile) { $parameters.DeleteIdentityFile = $true }
        if ($skipRemoteUninstall) { $parameters.SkipRemoteUninstall = $true }
    }

    $script:StateEpoch++
    $script:MutationQueue.Enqueue([pscustomobject]@{
        Source = 'http'
        Context = $Context
        Command = $command
        TargetName = [string]$parameters.Name
        Parameters = $parameters
    })
}

function Enqueue-TrayTargetAction {
    param(
        [string]$Command,
        [string]$TargetName
    )

    if ([string]::IsNullOrWhiteSpace($TargetName) -or (Test-SelfUpdateOrRestartActive)) { return }
    $script:StateEpoch++
    $script:MutationQueue.Enqueue([pscustomobject]@{
        Source = 'tray'
        Context = $null
        Command = $Command
        TargetName = $TargetName
        Parameters = @{ Name = $TargetName }
    })
}

function Start-StartupReconciliationIfNeeded {
    param([switch]$Skip)

    if ($Skip -or -not (Test-Path -LiteralPath $script:ManagerPath -PathType Leaf)) { return }
    $cfg = Read-WebConfig
    if (-not (Get-WebConfigAutoStart $cfg)) { return }
    $active = Test-ManagerHasActiveTasks -ConfigPath $script:Config
    $needsRecovery = $false
    foreach ($t in @($active.Targets)) {
        if ($t.Enabled -and $t.TaskState -in @('Ready', 'Disabled')) {
            $needsRecovery = $true
            break
        }
    }
    if ($needsRecovery) {
        $script:MutationQueue.Enqueue([pscustomobject]@{
            Source = 'startup-reconcile'
            Context = $null
            Command = 'reconcile'
            TargetName = ''
            Parameters = @{}
        })
    }
}

function Test-BridgeMutationsInFlight {
    return ($null -ne $script:ActiveMutationJob) -or ($script:MutationQueue.Count -gt 0) -or (Test-SelfUpdateOrRestartActive)
}

function Read-CompletedWorkerOutput {
    param($Worker)

    $proc = $Worker.Process
    [void]$Worker.StdoutTask.Wait(1000)
    [void]$Worker.StderrTask.Wait(1000)
    $stdout = if ($Worker.StdoutTask.IsCompleted) { $Worker.StdoutTask.Result.Trim() } else { '' }
    $stderr = if ($Worker.StderrTask.IsCompleted) { $Worker.StderrTask.Result.Trim() } else { '' }
    $exitCode = [int]$proc.ExitCode
    $proc.Dispose()
    return [pscustomobject]@{
        ExitCode = $exitCode
        Stdout = $stdout
        Stderr = $stderr
    }
}

function Start-DeferredStateRefreshIfIdle {
    if ($null -ne $script:ActiveStateJob -or $script:PendingStateContexts.Count -eq 0 -or (Test-BridgeMutationsInFlight)) {
        return
    }
    $config = Read-WebConfig
    $configError = Get-ManagerConfigValidationState -ConfigPath $script:Config -ManagerPath $script:ManagerPath
    if ($null -ne $configError -or @($config.targets).Count -eq 0 -or -not (Test-Path -LiteralPath $script:ManagerPath -PathType Leaf)) {
        $payload = Build-LiveStatePayload -Config $config -ConfigError $configError -StatusMap @{}
        $waiting = $script:PendingStateContexts.ToArray()
        $script:PendingStateContexts.Clear()
        foreach ($ctx in $waiting) {
            Write-JsonResponse $ctx 200 $payload
        }
        return
    }
    try {
        $script:ActiveStateJob = Start-NewActiveStateJob
    }
    catch {
        Add-WebLog "Deferred status refresh could not start: $($_.Exception.Message)" 'warning'
        $payload = Build-LiveStatePayload -Config $config -ConfigError $null -StatusMap @{}
        $waiting = $script:PendingStateContexts.ToArray()
        $script:PendingStateContexts.Clear()
        foreach ($ctx in $waiting) {
            Write-JsonResponse $ctx 200 $payload
        }
    }
}

function Step-AsyncBridgeJobs {
    Start-DeferredStateRefreshIfIdle
    if ($null -ne $script:ActiveStateJob) {
        $proc = $script:ActiveStateJob.Process
        if ($proc.HasExited -or $script:ActiveStateJob.StartedAt.ElapsedMilliseconds -ge 55000) {
            $statusMap = @{}
            if (-not $proc.HasExited) {
                try { $proc.Kill() } catch {}
                [void]$proc.WaitForExit(1000)
                $proc.Dispose()
                Add-WebLog 'Status refresh timed out.' 'warning'
            }
            else {
                $res = Read-CompletedWorkerOutput $script:ActiveStateJob
                if ($res.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($res.Stdout)) {
                    try { $statusMap = ConvertTo-StatusLookupMap ($res.Stdout | ConvertFrom-Json) }
                    catch { Add-WebLog "Status refresh returned invalid JSON." 'warning' }
                }
                elseif (-not [string]::IsNullOrWhiteSpace($res.Stdout)) {
                    try {
                        $errObj = $res.Stdout | ConvertFrom-Json
                        Add-WebLog "Status refresh could not complete: $(Get-PropertyValue $errObj 'error' 'Unknown error')" 'warning'
                    }
                    catch { Add-WebLog "Status refresh could not complete." 'warning' }
                }
            }
            $completedJob = $script:ActiveStateJob
            $script:ActiveStateJob = $null
            if ($completedJob.StateEpoch -ne $script:StateEpoch) {
                # Never publish status probed under a superseded mutation epoch.
                # If mutations are still running, keep contexts queued until mutations drain.
                if ($script:PendingStateContexts.Count -gt 0 -and -not (Test-BridgeMutationsInFlight)) {
                    try {
                        $script:ActiveStateJob = Start-NewActiveStateJob
                        return
                    }
                    catch {
                        Add-WebLog "Post-mutation status refresh could not restart: $($_.Exception.Message)" 'warning'
                        $statusMap = @{}
                    }
                }
                else {
                    return
                }
            }
            $config = Read-WebConfig
            $configError = Get-ManagerConfigValidationState -ConfigPath $script:Config -ManagerPath $script:ManagerPath
            $payload = Build-LiveStatePayload -Config $config -ConfigError $configError -StatusMap $statusMap
            $waiting = $script:PendingStateContexts.ToArray()
            $script:PendingStateContexts.Clear()
            foreach ($ctx in $waiting) {
                Write-JsonResponse $ctx 200 $payload
            }
        }
    }

    for ($idx = $script:ActiveUpdateJobs.Count - 1; $idx -ge 0; $idx--) {
        $job = $script:ActiveUpdateJobs[$idx]
        $proc = $job.Worker.Process
        if ($proc.HasExited -or $job.Worker.StartedAt.ElapsedMilliseconds -ge 12000) {
            $script:ActiveUpdateJobs.RemoveAt($idx)
            if (-not $proc.HasExited) {
                try { $proc.Kill() } catch {}
                [void]$proc.WaitForExit(500)
                $proc.Dispose()
                $fallback = Get-ManagerUpdateStatus -ConfigPath $script:Config -SkipNetwork -SelfUpdateState $script:SelfUpdateStatus
                $fallback.checkFailed = [bool]$job.Force
                Write-JsonResponse $job.Context 200 $fallback
            }
            else {
                $res = Read-CompletedWorkerOutput $job.Worker
                try {
                    $parsed = $res.Stdout | ConvertFrom-Json
                    $assembled = Add-HostRuntimeVersionMetadata -BaseStatus $parsed -RepositoryRoot $script:RepositoryRoot -SelfUpdateState $script:SelfUpdateStatus
                    Write-JsonResponse $job.Context 200 $assembled
                }
                catch {
                    $fallback = Get-ManagerUpdateStatus -ConfigPath $script:Config -SkipNetwork -SelfUpdateState $script:SelfUpdateStatus
                    $fallback.checkFailed = [bool]$job.Force
                    Write-JsonResponse $job.Context 200 $fallback
                }
            }
        }
    }

    if ($null -ne $script:ActiveSelfUpdateJob) {
        if ($null -eq $script:ActiveSelfUpdateJob.Worker) {
            if ($null -eq $script:ActiveStateJob -and $script:ActiveUpdateJobs.Count -eq 0) {
                try {
                    $script:SelfUpdateStatus.stage = 'downloading'
                    $script:ActiveSelfUpdateJob.Worker = Start-SelfUpdateSubprocess -TargetVersion $script:ActiveSelfUpdateJob.TargetVersion -ApplyingFlagPath $script:ActiveSelfUpdateJob.ApplyingFlagPath
                }
                catch {
                    $errMsg = $_.Exception.Message
                    $script:SelfUpdateStatus.state = 'failed'
                    $script:SelfUpdateStatus.stage = 'failed'
                    $script:SelfUpdateStatus.code = 'UPDATE_START_FAILED'
                    $script:SelfUpdateStatus.error = $errMsg
                    $script:ActiveSelfUpdateJob = $null
                    Add-WebLog "Update failed to start: $errMsg" 'error'
                }
            }
        }
        else {
            $uWorker = $script:ActiveSelfUpdateJob.Worker
            $uProc = $uWorker.Process
            $flagPath = [string]$script:ActiveSelfUpdateJob.ApplyingFlagPath
            $inCommitPhase = (-not [string]::IsNullOrWhiteSpace($flagPath)) -and (Test-Path -LiteralPath $flagPath -PathType Leaf)
            $canAbortTimedOutWorker = $false
            $killGuardMutex = $null
            $killGuardHeld = $false
            if (-not $uProc.HasExited -and -not $inCommitPhase -and $uWorker.StartedAt.ElapsedMilliseconds -ge 150000) {
                $killGuardMutex = New-Object System.Threading.Mutex($false, 'Local\ClashSshProxySelfUpdateApply')
                try {
                    try { $killGuardHeld = $killGuardMutex.WaitOne(0, $false) }
                    catch [System.Threading.AbandonedMutexException] { $killGuardHeld = $true }
                    if ($killGuardHeld) {
                        $inCommitPhase = (-not [string]::IsNullOrWhiteSpace($flagPath)) -and (Test-Path -LiteralPath $flagPath -PathType Leaf)
                        if (-not $inCommitPhase) {
                            $canAbortTimedOutWorker = $true
                        }
                    }
                    else {
                        $inCommitPhase = $true
                    }
                }
                finally {
                    if (-not $canAbortTimedOutWorker) {
                        if ($killGuardHeld) { try { $killGuardMutex.ReleaseMutex() } catch {} }
                        $killGuardMutex.Dispose()
                        $killGuardMutex = $null
                        $killGuardHeld = $false
                    }
                }
            }
            if ($inCommitPhase -and $script:SelfUpdateStatus.stage -ne 'applying') {
                $script:SelfUpdateStatus.stage = 'applying'
            }
            # Never abort an in-progress local file-commit/rollback transaction at the 150s download deadline.
            if ($uProc.HasExited -or $canAbortTimedOutWorker) {
                $script:ActiveSelfUpdateJob = $null
                try {
                    if (-not [string]::IsNullOrWhiteSpace($flagPath)) {
                        Remove-Item -LiteralPath $flagPath -Force -ErrorAction SilentlyContinue
                    }
                    if (-not $uProc.HasExited) {
                        try { $uProc.Kill() } catch {}
                        [void]$uProc.WaitForExit(1000)
                        $uProc.Dispose()
                        $script:SelfUpdateStatus.state = 'failed'
                        $script:SelfUpdateStatus.stage = 'failed'
                        $script:SelfUpdateStatus.code = 'UPDATE_DOWNLOAD_TIMEOUT'
                        $script:SelfUpdateStatus.error = 'Self-update timed out before completion.'
                        Add-WebLog 'Self-update timed out before completion.' 'error'
                    }
                    else {
                        $uRes = Read-CompletedWorkerOutput $uWorker
                        $uParsed = $null
                        if (-not [string]::IsNullOrWhiteSpace($uRes.Stdout)) {
                            try { $uParsed = $uRes.Stdout | ConvertFrom-Json } catch {}
                        }
                        if ($uRes.ExitCode -eq 0 -and $null -ne $uParsed -and [bool](Get-PropertyValue $uParsed 'ok' $false)) {
                            $appliedVer = [string](Get-PropertyValue $uParsed 'targetVersion' '')
                            $script:SelfUpdateStatus.state = 'ready-to-restart'
                            $script:SelfUpdateStatus.stage = 'ready'
                            $script:SelfUpdateStatus.targetVersion = $appliedVer
                            $script:SelfUpdateStatus.error = ''
                            $script:SelfUpdateStatus.code = ''
                            Add-WebLog "Manager v$appliedVer is installed on disk and ready to restart." 'success'
                        }
                        else {
                            $errCode = if ($null -ne $uParsed) { [string](Get-PropertyValue $uParsed 'code' 'UPDATE_FAILED') } else { 'UPDATE_FAILED' }
                            $errText = if ($null -ne $uParsed) { [string](Get-PropertyValue $uParsed 'error' $uRes.Stderr) } elseif (-not [string]::IsNullOrWhiteSpace($uRes.Stderr)) { $uRes.Stderr } else { 'Self-update failed.' }
                            $script:SelfUpdateStatus.state = 'failed'
                            $script:SelfUpdateStatus.stage = 'failed'
                            $script:SelfUpdateStatus.code = $errCode
                            $script:SelfUpdateStatus.error = $errText
                            Add-WebLog "Manager update failed: $errText" 'error'
                        }
                    }
                }
                finally {
                    if ($null -ne $killGuardMutex) {
                        if ($killGuardHeld) { try { $killGuardMutex.ReleaseMutex() } catch {} }
                        $killGuardMutex.Dispose()
                    }
                }
            }
        }
    }

    if ($null -eq $script:ActiveMutationJob -and $script:MutationQueue.Count -gt 0) {
        $nextItem = $script:MutationQueue.Dequeue()
        try {
            $worker = Start-CliJsonSubprocess -Command $nextItem.Command -Parameters $nextItem.Parameters
            $script:ActiveMutationJob = [pscustomobject]@{
                Item = $nextItem
                Worker = $worker
            }
        }
        catch {
            Add-WebLog $_.Exception.Message 'error'
            if ($nextItem.Source -eq 'http' -and $null -ne $nextItem.Context) {
                Write-JsonResponse $nextItem.Context 500 (ConvertTo-ManagerApiError $_.Exception)
            }
            elseif ($nextItem.Source -eq 'tray') {
                Show-ManagerTrayNotification -Message $_.Exception.Message -IsError $true
            }
        }
    }

    if ($null -ne $script:ActiveMutationJob) {
        $item = $script:ActiveMutationJob.Item
        $worker = $script:ActiveMutationJob.Worker
        $proc = $worker.Process
        if ($proc.HasExited -or $worker.StartedAt.ElapsedMilliseconds -ge 290000) {
            $script:ActiveMutationJob = $null
            $script:StateEpoch++
            if (-not $proc.HasExited) {
                try { $proc.Kill() } catch {}
                [void]$proc.WaitForExit(1000)
                $proc.Dispose()
                $timeoutMsg = "Operation '$($item.Command)' timed out."
                Add-WebLog $timeoutMsg 'error'
                if ($item.Source -eq 'http' -and $null -ne $item.Context) {
                    Write-JsonResponse $item.Context 500 ([ordered]@{ code = 'MANAGER_TIMEOUT'; error = $timeoutMsg; details = @{ seconds = 290 } })
                }
                elseif ($item.Source -eq 'tray') {
                    Show-ManagerTrayNotification -Message $timeoutMsg -IsError $true
                }
                return
            }

            $res = Read-CompletedWorkerOutput $worker
            $parsed = $null
            if (-not [string]::IsNullOrWhiteSpace($res.Stdout)) {
                try { $parsed = $res.Stdout | ConvertFrom-Json } catch {}
            }

            if ($res.ExitCode -ne 0 -or ($null -ne $parsed -and (Get-PropertyValue $parsed 'ok' $true) -eq $false)) {
                $errMsg = if ($null -ne $parsed) {
                    [string](Get-PropertyValue $parsed 'error' (Get-PropertyValue $parsed 'message' $res.Stderr))
                }
                elseif (-not [string]::IsNullOrWhiteSpace($res.Stderr)) { $res.Stderr }
                else { "Action '$($item.Command)' failed (exit code $($res.ExitCode))." }

                Add-WebLog $errMsg 'error'
                if ($item.Source -eq 'http' -and $null -ne $item.Context) {
                    $errPayload = [ordered]@{ error = $errMsg }
                    if ($null -ne $parsed) {
                        $code = [string](Get-PropertyValue $parsed 'code' '')
                        if (-not [string]::IsNullOrWhiteSpace($code) -and $code -ne 'COMMAND_FAILED') {
                            $errPayload.code = $code
                            $errPayload.details = Get-PropertyValue $parsed 'details' @{}
                        }
                    }
                    Write-JsonResponse $item.Context 500 $errPayload
                }
                elseif ($item.Source -eq 'tray') {
                    Show-ManagerTrayNotification -Message $errMsg -IsError $true
                }
                return
            }

            if ($item.Command -eq 'prepare-ssh') {
                Add-WebLog "SSH readiness checked for $($item.TargetName)." 'success'
                if ($null -ne $item.Context) {
                    Write-JsonResponse $item.Context 200 ([ordered]@{
                        ok = $true
                        message = 'SSH readiness checked.'
                        ready = [bool](Get-PropertyValue $parsed 'Ready' $false)
                        interactionRequired = [bool](Get-PropertyValue $parsed 'InteractionRequired' $false)
                        identityCreated = [bool](Get-PropertyValue $parsed 'IdentityCreated' $false)
                        publicKeyUpdated = [bool](Get-PropertyValue $parsed 'PublicKeyUpdated' $false)
                    })
                }
                return
            }

            if ($item.Command -eq 'bootstrap-key') {
                $msg = [string](Get-PropertyValue $parsed 'message' "Dedicated SSH key deployed for $($item.TargetName).")
                Add-WebLog $msg 'success'
                if ($null -ne $item.Context) {
                    Write-JsonResponse $item.Context 200 ([ordered]@{
                        ok = $true
                        message = $msg
                        ready = $true
                        alreadyRunning = $false
                    })
                }
                return
            }

            if ($item.Command -eq 'set-autostart') {
                $autoStartData = Get-PropertyValue $parsed 'data' $null
                $effectiveAutoStart = [bool](Get-PropertyValue $autoStartData 'autoStart' ($item.Parameters.AutoStart -eq 'on'))
                $autoStartMsg = [string](Get-PropertyValue $parsed 'message' $(if ($effectiveAutoStart) { 'Enabled start on Windows sign-in for background tunnels.' } else { 'Disabled start on Windows sign-in for background tunnels.' }))
                Add-WebLog $autoStartMsg 'success'
                if ($item.Source -eq 'http' -and $null -ne $item.Context) {
                    Write-JsonResponse $item.Context 200 ([ordered]@{
                        ok = $true
                        message = $autoStartMsg
                        autoStart = $effectiveAutoStart
                    })
                }
                return
            }

            $msgText = if ($null -ne $parsed) {
                [string](Get-PropertyValue $parsed 'message' "$($item.Command) completed.")
            }
            elseif (-not [string]::IsNullOrWhiteSpace($res.Stdout)) { $res.Stdout }
            else { "$($item.Command) completed." }

            $tone = if ($item.Command -eq 'remove') { 'warning' } else { 'success' }
            if ($item.Source -ne 'startup-reconcile' -or ($null -ne $parsed -and [int](Get-PropertyValue (Get-PropertyValue $parsed 'data' $null) 'count' 0) -gt 0)) {
                Add-WebLog $msgText $tone
            }
            if ($item.Source -eq 'http' -and $null -ne $item.Context) {
                Write-JsonResponse $item.Context 200 ([ordered]@{ ok = $true; message = $msgText })
            }
        }
    }
}

function Stop-AllAsyncBridgeJobs {
    if ($null -ne $script:ActiveStateJob) {
        try { if (-not $script:ActiveStateJob.Process.HasExited) { $script:ActiveStateJob.Process.Kill() } } catch {}
        try { $script:ActiveStateJob.Process.Dispose() } catch {}
        $script:ActiveStateJob = $null
    }
    foreach ($ctx in $script:PendingStateContexts.ToArray()) {
        try { $ctx.Response.Abort() } catch {}
    }
    $script:PendingStateContexts.Clear()

    foreach ($job in $script:ActiveUpdateJobs.ToArray()) {
        try { if (-not $job.Worker.Process.HasExited) { $job.Worker.Process.Kill() } } catch {}
        try { $job.Worker.Process.Dispose() } catch {}
        try { $job.Context.Response.Abort() } catch {}
    }
    $script:ActiveUpdateJobs.Clear()

    if ($null -ne $script:ActiveSelfUpdateJob) {
        if ($null -ne $script:ActiveSelfUpdateJob.Worker -and $null -ne $script:ActiveSelfUpdateJob.Worker.Process) {
            try { if (-not $script:ActiveSelfUpdateJob.Worker.Process.HasExited) { $script:ActiveSelfUpdateJob.Worker.Process.Kill() } } catch {}
            try { $script:ActiveSelfUpdateJob.Worker.Process.Dispose() } catch {}
        }
        $script:ActiveSelfUpdateJob = $null
    }

    if ($null -ne $script:ActiveMutationJob) {
        try { if (-not $script:ActiveMutationJob.Worker.Process.HasExited) { $script:ActiveMutationJob.Worker.Process.Kill() } } catch {}
        try { $script:ActiveMutationJob.Worker.Process.Dispose() } catch {}
        if ($null -ne $script:ActiveMutationJob.Item.Context) {
            try { $script:ActiveMutationJob.Item.Context.Response.Abort() } catch {}
        }
        $script:ActiveMutationJob = $null
    }
    while ($script:MutationQueue.Count -gt 0) {
        $queued = $script:MutationQueue.Dequeue()
        if ($null -ne $queued.Context) {
            try { $queued.Context.Response.Abort() } catch {}
        }
    }
}
