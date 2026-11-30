[CmdletBinding()]
param(
    [string]$Config,
    [ValidateRange(17900, 18100)]
    [int]$Port = 17997,
    [switch]$OpenBrowser,
    [switch]$SmokeTest,
    [switch]$BrowserTest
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

$script:RepositoryRoot = $PSScriptRoot
$script:SmokeTestMode = [bool]$SmokeTest
$script:BrowserTestMode = [bool]$BrowserTest
$script:Utf8Encoding = New-Object System.Text.UTF8Encoding($false)
$OutputEncoding = $script:Utf8Encoding
try { [Console]::InputEncoding = $script:Utf8Encoding } catch {}
try { [Console]::OutputEncoding = $script:Utf8Encoding } catch {}

$commonPath = Join-Path $script:RepositoryRoot 'src/Common.ps1'
$bootstrapPath = Join-Path $script:RepositoryRoot 'src/ui/Bootstrap.ps1'
$httpPath = Join-Path $script:RepositoryRoot 'src/ui/Http.ps1'
if (-not (Test-Path -LiteralPath $commonPath -PathType Leaf)) { throw "Shared module was not found: $commonPath" }
if (-not (Test-Path -LiteralPath $bootstrapPath -PathType Leaf)) { throw "UI bootstrap module was not found: $bootstrapPath" }
if (-not (Test-Path -LiteralPath $httpPath -PathType Leaf)) { throw "UI HTTP module was not found: $httpPath" }
. $commonPath
. $bootstrapPath
. $httpPath

$script:Config = if ([string]::IsNullOrWhiteSpace($Config)) { Get-DefaultConfigPath } else { Resolve-ManagerPath -Path $Config }
$script:ManagerPath = Join-Path $script:RepositoryRoot 'proxy-manager.ps1'
$script:WebRoot = Join-Path $script:RepositoryRoot 'web/dist'
$script:SessionToken = [Guid]::NewGuid().ToString('N')
$script:LogEntries = New-Object 'System.Collections.Generic.List[object]'
$script:InstanceMutex = $null
$script:BrowserOpenEvent = $null
$script:Listener = $null
$script:BoundPort = 0
$script:SshBootstrapProcesses = @{}

function Start-Listener {
    param([int]$PreferredPort)
    Start-ManagerHttpListener -PreferredPort $PreferredPort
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
    $script:InstanceMutex = Enter-UiInstanceMutex -Name $mutexName
    if ($null -eq $script:InstanceMutex) {
        if ($OpenBrowser) { [void]$script:BrowserOpenEvent.Set(); return }
        throw 'Clash SSH Proxy Manager is already running for this Windows session.'
    }

    Add-WebLog 'React manager started. Local status is ready to inspect.' 'success'
    Start-Listener $Port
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
