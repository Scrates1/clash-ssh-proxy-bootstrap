[CmdletBinding()]
param(
    [string]$Config,
    [ValidateRange(17900, 18100)]
    [int]$Port = 17997,
    [switch]$OpenBrowser,
    [switch]$SmokeTest,
    [switch]$BrowserTest,
    [switch]$HandoffWait
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

trap {
    $hostErrorMessage = $_.Exception.Message
    if (-not $SmokeTest -and -not $BrowserTest) {
        if ($null -ne (Get-Command Show-ManagerUiError -ErrorAction SilentlyContinue)) {
            Show-ManagerUiError $hostErrorMessage
        }
        else {
            try {
                $errorShell = New-Object -ComObject WScript.Shell
                [void]$errorShell.Popup("Clash SSH Proxy Manager could not start:`r`n`r`n$hostErrorMessage", 0, 'Clash SSH Proxy Manager', 16)
            }
            catch {}
        }
    }
    if ($SmokeTest) { break }
    [Console]::Error.WriteLine($hostErrorMessage)
    exit 1
}

$handoffTokenRaw = [Environment]::GetEnvironmentVariable('CLASH_SSH_PROXY_HANDOFF_TOKEN', 'Process')
[Environment]::SetEnvironmentVariable('CLASH_SSH_PROXY_HANDOFF_TOKEN', $null, 'Process')
$script:TestUpdateApiUrl = if ($BrowserTest -or $SmokeTest) { [string][Environment]::GetEnvironmentVariable('CLASH_SSH_PROXY_TEST_UPDATE_API_URL', 'Process') } else { '' }
$script:TestStagingRoot = if ($BrowserTest -or $SmokeTest) { [string][Environment]::GetEnvironmentVariable('CLASH_SSH_PROXY_TEST_STAGING_ROOT', 'Process') } else { '' }

$script:RepositoryRoot = $PSScriptRoot
$script:SmokeTestMode = [bool]$SmokeTest
$script:BrowserTestMode = [bool]$BrowserTest
$script:Utf8Encoding = New-Object System.Text.UTF8Encoding($false)
$OutputEncoding = $script:Utf8Encoding
try { [Console]::InputEncoding = $script:Utf8Encoding } catch {}
try { [Console]::OutputEncoding = $script:Utf8Encoding } catch {}

function Format-HostBootstrapArg {
    param([AllowEmptyString()][string]$Value)
    if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') { return $Value }
    return '"' + ($Value -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
}

function Assert-NoReparseChain {
    param([string]$TargetPath)
    $cursor = [IO.Path]::GetFullPath($TargetPath)
    while (-not [string]::IsNullOrWhiteSpace($cursor)) {
        if (Test-Path -LiteralPath $cursor) {
            $item = Get-Item -LiteralPath $cursor -Force -ErrorAction Stop
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Refusing to traverse reparse point during startup recovery: $cursor"
            }
        }
        $parent = Split-Path -Parent $cursor
        if ([string]::IsNullOrWhiteSpace($parent) -or $parent -eq $cursor) { break }
        $cursor = $parent
    }
}

function Test-HostPrivilegedSid {
    param([string]$Sid)
    return $Sid -eq 'S-1-5-18' -or $Sid -eq 'S-1-5-32-544' -or $Sid.StartsWith('S-1-5-80-', [StringComparison]::OrdinalIgnoreCase)
}

function Assert-HostTrustedRecoveryAcl {
    param(
        [string]$TargetPath,
        [int]$ForbiddenMask = 0x500D0156,
        [switch]$RequireProtectedInheritance,
        [switch]$IgnoreInheritOnlyOnSelf
    )
    $acl = Get-Acl -LiteralPath $TargetPath -ErrorAction Stop
    if ($null -eq $acl) {
        throw "Refusing startup recovery: unable to read ACL for '$TargetPath'."
    }
    if ($RequireProtectedInheritance -and -not $acl.AreAccessRulesProtected) {
        throw "Refusing startup recovery: staging path '$TargetPath' inherits unshielded permissions."
    }
    $ownerSid = [string]$acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    if (-not (Test-HostPrivilegedSid $ownerSid)) {
        throw "Refusing startup recovery: untrusted owner '$ownerSid' on '$TargetPath'."
    }
    foreach ($rule in @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))) {
        if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) { continue }
        $isInheritOnly = (($rule.PropagationFlags -band [System.Security.AccessControl.PropagationFlags]::InheritOnly) -ne 0)
        if ($IgnoreInheritOnlyOnSelf -and $isInheritOnly) { continue }
        if (([int]$rule.FileSystemRights -band $ForbiddenMask) -eq 0) { continue }
        $sid = [string]$rule.IdentityReference.Value
        if (Test-HostPrivilegedSid $sid) { continue }
        if ($sid -eq 'S-1-3-0' -and $isInheritOnly) { continue }
        throw "Refusing startup recovery: untrusted write/modify/replace permission for '$sid' on '$TargetPath'."
    }
}

function Assert-HostTrustedStagingHierarchy {
    param([string]$StagingRoot)
    $fullStaging = [IO.Path]::GetFullPath($StagingRoot)
    Assert-NoReparseChain $fullStaging
    $stagingParent = Split-Path -Parent $fullStaging
    if ([string]::IsNullOrWhiteSpace($stagingParent) -or -not (Test-Path -LiteralPath $stagingParent -PathType Container)) {
        throw "Refusing startup recovery: staging parent directory is invalid: $stagingParent"
    }
    $grandParent = Split-Path -Parent $stagingParent
    $cursor = $grandParent
    while (-not [string]::IsNullOrWhiteSpace($cursor)) {
        if (Test-Path -LiteralPath $cursor) {
            Assert-HostTrustedRecoveryAcl -TargetPath $cursor -ForbiddenMask 0x500D0040 -IgnoreInheritOnlyOnSelf
        }
        $nextParent = Split-Path -Parent $cursor
        if ([string]::IsNullOrWhiteSpace($nextParent) -or $nextParent -eq $cursor) { break }
        $cursor = $nextParent
    }
    Assert-HostTrustedRecoveryAcl -TargetPath $stagingParent -ForbiddenMask 0x500D0156 -RequireProtectedInheritance
    Assert-HostTrustedRecoveryAcl -TargetPath $fullStaging -ForbiddenMask 0x500D0156 -RequireProtectedInheritance
}

$commonPath = Join-Path $script:RepositoryRoot 'src/Common.ps1'
$bootstrapPath = Join-Path $script:RepositoryRoot 'src/ui/Bootstrap.ps1'
$httpPath = Join-Path $script:RepositoryRoot 'src/ui/Http.ps1'
$recoveryMarker = Join-Path $script:RepositoryRoot '.clash-update-recovery.json'
$isAdminNow = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $SmokeTest -and -not $BrowserTest -and -not $isAdminNow) {
    $needsRecoveryElevation = (Test-Path -LiteralPath $recoveryMarker -PathType Leaf) -or
        -not (Test-Path -LiteralPath $commonPath -PathType Leaf) -or
        -not (Test-Path -LiteralPath $bootstrapPath -PathType Leaf) -or
        -not (Test-Path -LiteralPath $httpPath -PathType Leaf)
    if ($needsRecoveryElevation) {
        $sysPs = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $psExe = if (Test-Path -LiteralPath $sysPs -PathType Leaf) { $sysPs } else { 'powershell.exe' }
        $elevArgs = @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', $PSCommandPath, '-Port', [string]$Port)
        if (-not [string]::IsNullOrWhiteSpace($Config)) { $elevArgs += @('-Config', $Config) }
        if ($OpenBrowser) { $elevArgs += '-OpenBrowser' }
        if ($HandoffWait) { $elevArgs += '-HandoffWait' }
        $elevArgLine = ($elevArgs | ForEach-Object { Format-HostBootstrapArg ([string]$_) }) -join ' '
        try {
            [void](Start-Process -FilePath $psExe -Verb RunAs -WindowStyle Hidden -ArgumentList $elevArgLine)
        }
        catch [System.ComponentModel.Win32Exception] {
            if ($_.Exception.NativeErrorCode -eq 1223) { exit 0 }
            throw
        }
        exit 0
    }
}
else {
    $recStagingRoot = if (($SmokeTest -or $BrowserTest) -and -not [string]::IsNullOrWhiteSpace($script:TestStagingRoot)) {
        [IO.Path]::GetFullPath($script:TestStagingRoot)
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:ProgramData)) {
        Join-Path $env:ProgramData 'ClashSshProxy\staging'
    }
    else { '' }

    $hasStagingSessions = (-not [string]::IsNullOrWhiteSpace($recStagingRoot)) -and
        (Test-Path -LiteralPath $recStagingRoot -PathType Container) -and
        (@(Get-ChildItem -LiteralPath $recStagingRoot -Directory -Filter 'update-*' -ErrorAction SilentlyContinue).Count -gt 0)
    if ((Test-Path -LiteralPath $recoveryMarker -PathType Leaf) -or $hasStagingSessions) {
        $recApplyMutex = New-Object System.Threading.Mutex($false, 'Local\ClashSshProxySelfUpdateApply')
        $recHeld = $false
        try {
            try { $recHeld = $recApplyMutex.WaitOne(30000, $false) }
            catch [System.Threading.AbandonedMutexException] { $recHeld = $true }
            if (-not $recHeld) {
                throw 'Another self-update commit is still running; wait a moment and reopen.'
            }
            Assert-NoReparseChain $script:RepositoryRoot
            $normRepo = [IO.Path]::GetFullPath($script:RepositoryRoot).TrimEnd('\')
            if (-not [string]::IsNullOrWhiteSpace($recStagingRoot) -and (Test-Path -LiteralPath $recStagingRoot -PathType Container)) {
                Assert-HostTrustedStagingHierarchy $recStagingRoot
                foreach ($sDir in @(Get-ChildItem -LiteralPath $recStagingRoot -Directory -Filter 'update-*' -Force -ErrorAction SilentlyContinue)) {
                    if (($sDir.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                        throw "Refusing to inspect reparse staging directory: $($sDir.FullName)"
                    }
                    Assert-HostTrustedRecoveryAcl -TargetPath $sDir.FullName -ForbiddenMask 0x500D0156
                    $txPath = Join-Path $sDir.FullName 'transaction.json'
                    if (-not (Test-Path -LiteralPath $txPath -PathType Leaf)) { continue }
                    $txItem = Get-Item -LiteralPath $txPath -Force -ErrorAction Stop
                    if (($txItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                        throw "Refusing to read reparse transaction file: $txPath"
                    }
                    Assert-HostTrustedRecoveryAcl -TargetPath $txPath -ForbiddenMask 0x500D0156
                    $recTx = [IO.File]::ReadAllText($txPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
                    $txRepo = if ($null -ne $recTx.PSObject.Properties['repositoryRoot']) { [IO.Path]::GetFullPath([string]$recTx.repositoryRoot).TrimEnd('\') } else { '' }
                    $txPhase = if ($null -ne $recTx.PSObject.Properties['phase']) { [string]$recTx.phase } else { '' }
                    if ($txPhase -ne 'applying' -or $txRepo -ine $normRepo) { continue }

                    $bakRoot = [IO.Path]::GetFullPath((Join-Path $sDir.FullName 'backup'))
                    $recordedBak = if ($null -ne $recTx.PSObject.Properties['backupDirectory'] -and -not [string]::IsNullOrWhiteSpace([string]$recTx.backupDirectory)) {
                        [IO.Path]::GetFullPath([string]$recTx.backupDirectory)
                    } else { '' }
                    if ($recordedBak.TrimEnd('\') -ine $bakRoot.TrimEnd('\') -or -not (Test-Path -LiteralPath $bakRoot -PathType Container)) {
                        throw "Interrupted update backup directory is invalid or missing: $bakRoot"
                    }
                    foreach ($chk in (@(Get-Item -LiteralPath $bakRoot -Force) + @(Get-ChildItem -LiteralPath $bakRoot -Recurse -Force))) {
                        if (($chk.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                            throw "Refusing to restore from backup containing reparse point: $($chk.FullName)"
                        }
                        Assert-HostTrustedRecoveryAcl -TargetPath $chk.FullName -ForbiddenMask 0x500D0156
                    }
                    $webDir = Join-Path $script:RepositoryRoot 'web'
                    if (Test-Path -LiteralPath $webDir) {
                        $webItem = Get-Item -LiteralPath $webDir -Force
                        if (($webItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                            throw "Refusing to traverse reparse directory: $webDir"
                        }
                    }
                    $fixedDirs = @('src', 'web\dist', 'linux', 'docs', 'skills')
                    $fixedFiles = @(
                        'Open-ProxyManager.vbs', 'Open-ProxyManager.cmd', 'Open-ProxyManager-React.vbs', 'Open-ProxyManager-React.cmd',
                        'proxy-manager.ps1', 'proxy-manager-react-host.ps1',
                        'CHANGELOG.md', 'LICENSE', 'README.md', 'README.zh-CN.md', 'SECURITY.md', 'AGENTS.md',
                        'config.example.json', 'config.schema.json', 'VERSION'
                    )
                    $exDirs = @($recTx.existedDirs | ForEach-Object { [string]$_ })
                    $exFiles = @($recTx.existedFiles | ForEach-Object { [string]$_ })
                    foreach ($mDir in $fixedDirs) {
                        $dstDir = Join-Path $script:RepositoryRoot $mDir
                        if (Test-Path -LiteralPath $dstDir) {
                            $dstItem = Get-Item -LiteralPath $dstDir -Force
                            if (($dstItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw "Refusing to remove reparse directory: $dstDir" }
                            Remove-Item -LiteralPath $dstDir -Recurse -Force -ErrorAction Stop
                        }
                        if ($exDirs -contains $mDir -and (Test-Path -LiteralPath (Join-Path $bakRoot $mDir) -PathType Container)) {
                            $dstParent = Split-Path -Parent $dstDir
                            if (-not (Test-Path -LiteralPath $dstParent -PathType Container)) {
                                [void](New-Item -ItemType Directory -Path $dstParent -Force)
                            }
                            Copy-Item -LiteralPath (Join-Path $bakRoot $mDir) -Destination $dstDir -Recurse -Force -ErrorAction Stop
                        }
                    }
                    foreach ($mFile in $fixedFiles) {
                        $dstFile = Join-Path $script:RepositoryRoot $mFile
                        if ($exFiles -contains $mFile -and (Test-Path -LiteralPath (Join-Path $bakRoot $mFile) -PathType Leaf)) {
                            Copy-Item -LiteralPath (Join-Path $bakRoot $mFile) -Destination $dstFile -Force -ErrorAction Stop
                        }
                        elseif (Test-Path -LiteralPath $dstFile -PathType Leaf) {
                            $dstFileItem = Get-Item -LiteralPath $dstFile -Force
                            if (($dstFileItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw "Refusing to remove reparse file: $dstFile" }
                            Remove-Item -LiteralPath $dstFile -Force -ErrorAction Stop
                        }
                    }
                    Remove-Item -LiteralPath $sDir.FullName -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
            if (Test-Path -LiteralPath $recoveryMarker -PathType Leaf) {
                $recMarkerItem = Get-Item -LiteralPath $recoveryMarker -Force -ErrorAction Stop
                if (($recMarkerItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                    throw "Refusing to remove reparse recovery marker: $recoveryMarker"
                }
                Remove-Item -LiteralPath $recoveryMarker -Force -ErrorAction Stop
            }
        }
        finally {
            if ($recHeld) { try { $recApplyMutex.ReleaseMutex() } catch {} }
            $recApplyMutex.Dispose()
        }
    }
}

if (-not (Test-Path -LiteralPath $commonPath -PathType Leaf)) { throw "Shared module was not found: $commonPath" }
if (-not (Test-Path -LiteralPath $bootstrapPath -PathType Leaf)) { throw "UI bootstrap module was not found: $bootstrapPath" }
if (-not (Test-Path -LiteralPath $httpPath -PathType Leaf)) { throw "UI HTTP module was not found: $httpPath" }
. $commonPath
. $bootstrapPath
. $httpPath

$script:RunningHostVersion = Get-LocalManagerVersion -RepositoryRoot $script:RepositoryRoot
$script:Config = if ([string]::IsNullOrWhiteSpace($Config)) { Get-DefaultConfigPath } else { Resolve-ManagerPath -Path $Config }
$script:ManagerPath = Join-Path $script:RepositoryRoot 'proxy-manager.ps1'
$script:WebRoot = Join-Path $script:RepositoryRoot 'web/dist'
$script:SessionToken = if ($HandoffWait -and -not [string]::IsNullOrWhiteSpace($handoffTokenRaw) -and $handoffTokenRaw -match '^[0-9a-f]{32}$') {
    $handoffTokenRaw
}
else {
    [Guid]::NewGuid().ToString('N')
}
$script:LogEntries = New-Object 'System.Collections.Generic.List[object]'
$script:InstanceMutex = $null
$script:BrowserOpenEvent = $null
$script:Listener = $null
$script:BoundPort = 0
$script:SshBootstrapProcesses = @{}

function Start-Listener {
    param([int]$PreferredPort)
    $retryPreferred = if ($HandoffWait) { 30 } else { 0 }
    Start-ManagerHttpListener -PreferredPort $PreferredPort -RetryPreferredCount $retryPreferred -RetryDelayMilliseconds 100
}

try {
    $mutexName = Get-UiInstanceMutexName -SmokeTest:($SmokeTest -or $BrowserTest)
    # Wake an already-running elevated session before UAC so reopening never prompts unnecessarily.
    if ($OpenBrowser -and -not $SmokeTest -and -not $BrowserTest -and (Test-SignaledExistingUiInstance -MutexName $mutexName)) {
        return
    }
    if (-not $SmokeTest -and -not $BrowserTest -and -not (Test-Administrator)) {
        Start-ElevatedReactHost -HostScriptPath $PSCommandPath -ResolvedConfigPath $script:Config `
            -Port $Port -OpenBrowser:$OpenBrowser -SmokeTest:$SmokeTest -BrowserTest:$BrowserTest
        return
    }
    if (-not (Test-Path -LiteralPath (Join-Path $script:WebRoot 'index.html') -PathType Leaf)) {
        throw 'React UI build output is missing. Run npm install and npm run build in web/ first.'
    }

    $script:BrowserOpenEvent = New-UiBrowserOpenEvent -MutexName $mutexName
    $mutexWaitMs = if ($HandoffWait) { 15000 } else { 0 }
    $script:InstanceMutex = Enter-UiInstanceMutex -Name $mutexName -WaitMilliseconds $mutexWaitMs
    if ($null -eq $script:InstanceMutex) {
        if ($OpenBrowser) { [void]$script:BrowserOpenEvent.Set(); return }
        throw 'Clash SSH Proxy Manager is already running for this Windows session.'
    }

    Add-WebLog "React manager v$($script:RunningHostVersion) started. Local status is ready to inspect." 'success'
    Start-Listener $Port
    if ($HandoffWait -and $script:BoundPort -ne $Port) {
        $script:SessionToken = [Guid]::NewGuid().ToString('N')
        $OpenBrowser = $true
    }
    if ($SmokeTest) {
        Invoke-ManagerHttpSmokeTest
        Write-Output 'React UI smoke test passed'
        return
    }

    $url = "http://127.0.0.1:$($script:BoundPort)/#token=$($script:SessionToken)"
    Write-Output "React UI listening at $url"
    Initialize-ManagerTrayIcon -ConfigPath $script:Config -Disabled:($SmokeTest -or $BrowserTest)
    Start-StartupReconciliationIfNeeded -Skip:($SmokeTest -or $BrowserTest)
    if ($OpenBrowser) {
        [void]$script:BrowserOpenEvent.Reset()
        Open-ManagerBrowser -Url $url
    }

    $trayExitRequested = $false
    $contextTask = $null
    while ($script:Listener.IsListening -and -not $trayExitRequested) {
        try {
            if ($null -eq $contextTask) {
                $contextTask = $script:Listener.GetContextAsync()
            }
            if ($contextTask.Wait(25)) {
                $readyTask = $contextTask
                $contextTask = $null
                if ($readyTask.IsCompleted -and -not $readyTask.IsFaulted -and -not $readyTask.IsCanceled) {
                    Invoke-ManagerHttpRequest -Context $readyTask.Result
                }
            }
            Step-AsyncBridgeJobs
            Show-RequestedManagerBrowser -OpenEvent $script:BrowserOpenEvent -Url $url
            if (Test-HostRestartReady) {
                [void](Start-ReplacementManagerHost -RepositoryRoot $script:RepositoryRoot -ConfigPath $script:Config `
                    -BoundPort $script:BoundPort -SessionToken $script:SessionToken -BrowserTestMode:$BrowserTest)
                break
            }
            if ((Invoke-ManagerTrayPump -Url $url -ConfigPath $script:Config -ManagerPath $script:ManagerPath) -eq 'exit') {
                $trayExitRequested = $true
                break
            }
        }
        catch [System.Net.HttpListenerException] { if ($script:Listener.IsListening) { throw }; break }
        catch [System.AggregateException] { if ($script:Listener.IsListening) { throw }; break }
    }
}
finally {
    Stop-AllAsyncBridgeJobs
    Dispose-ManagerTrayIcon
    if ($null -ne $script:Listener) {
        try { $script:Listener.Stop() } catch {}
        try { $script:Listener.Close() } catch {}
        $script:Listener = $null
    }
    if ($null -ne $script:BrowserOpenEvent) {
        try { $script:BrowserOpenEvent.Dispose() } catch {}
        $script:BrowserOpenEvent = $null
    }
    $disposedProcessIds = @{}
    foreach ($entry in $script:SshBootstrapProcesses.GetEnumerator()) {
        $bootstrapProcess = $entry.Value
        if ($null -ne $bootstrapProcess -and -not $disposedProcessIds.ContainsKey($bootstrapProcess.Id)) {
            $disposedProcessIds[$bootstrapProcess.Id] = $true
            try { $bootstrapProcess.Dispose() } catch {}
        }
    }
    $script:SshBootstrapProcesses.Clear()
    if ($null -ne $script:InstanceMutex) {
        Exit-UiInstanceMutex $script:InstanceMutex
        $script:InstanceMutex = $null
    }
}
