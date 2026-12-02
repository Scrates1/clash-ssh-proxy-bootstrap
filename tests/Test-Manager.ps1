$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$repoRoot = Split-Path -Parent $PSScriptRoot
$manager = Join-Path $repoRoot 'proxy-manager.ps1'
$reactHost = Join-Path $repoRoot 'proxy-manager-react-host.ps1'
$exampleConfig = Join-Path $repoRoot 'config.example.json'
$helpDocument = Join-Path $repoRoot 'docs\WINDOWS-UI.zh-CN.md'
$englishHelpDocument = Join-Path $repoRoot 'docs\WINDOWS-UI.en-US.md'
$architectureDocument = Join-Path $repoRoot 'docs\ARCHITECTURE.zh-CN.md'
$englishArchitectureDocument = Join-Path $repoRoot 'docs\ARCHITECTURE.en-US.md'
$versionFile = Join-Path $repoRoot 'VERSION'
$launcherVbs = Join-Path $repoRoot 'Open-ProxyManager.vbs'

function Assert-PowerShellParses {
    param([string]$Path)
    $tokens = $null
    $parseErrors = $null
    [System.Management.Automation.Language.Parser]::ParseFile(
        $Path,
        [ref]$tokens,
        [ref]$parseErrors
    ) | Out-Null
    if ($parseErrors.Count -gt 0) {
        throw "PowerShell parse errors in $Path"
    }
}

$sourceRoot = Join-Path $repoRoot 'src'
$commonModule = Join-Path $sourceRoot 'Common.ps1'
$managerModuleRoot = Join-Path $sourceRoot 'manager'
$sharedUiModule = Join-Path $sourceRoot 'ui\Bootstrap.ps1'
$bridgeUiModule = Join-Path $sourceRoot 'ui\Bridge.ps1'
$httpUiModule = Join-Path $sourceRoot 'ui\Http.ps1'
$updateCheckUiModule = Join-Path $sourceRoot 'ui\UpdateCheck.ps1'
$selfUpdateUiModule = Join-Path $sourceRoot 'ui\SelfUpdate.ps1'
$hardeningTest = Join-Path $PSScriptRoot 'Test-Hardening.ps1'
$uiLifecycleTest = Join-Path $PSScriptRoot 'Test-UiLifecycle.ps1'
$managerModulePaths = @(
    $commonModule,
    (Join-Path $managerModuleRoot 'Config.ps1'),
    (Join-Path $managerModuleRoot 'Transport.ps1'),
    (Join-Path $managerModuleRoot 'SshBootstrap.ps1'),
    (Join-Path $managerModuleRoot 'TunnelProcess.ps1'),
    (Join-Path $managerModuleRoot 'Tunnel.ps1'),
    (Join-Path $managerModuleRoot 'Remote.ps1'),
    (Join-Path $managerModuleRoot 'Operations.ps1')
)
$reactModulePaths = @($commonModule, $sharedUiModule, $bridgeUiModule, $httpUiModule, $updateCheckUiModule, $selfUpdateUiModule)
foreach ($sourcePath in @($manager, $reactHost) + $managerModulePaths + $reactModulePaths) {
    if (-not (Test-Path -LiteralPath $sourcePath -PathType Leaf)) {
        throw "Expected PowerShell source file is missing: $sourcePath"
    }
    Assert-PowerShellParses $sourcePath
}
Assert-PowerShellParses $hardeningTest
Assert-PowerShellParses $uiLifecycleTest

. $sharedUiModule
. $httpUiModule
$productionMutexName = Get-UiInstanceMutexName
$smokeMutexName = Get-UiInstanceMutexName -SmokeTest
if ($productionMutexName -eq $smokeMutexName -or
    $productionMutexName -ne 'Local\ClashSshProxyManager' -or
    $smokeMutexName -notlike 'Local\ClashSshProxyManager.Smoke.*') {
    throw 'Smoke tests do not use an isolated UI instance mutex'
}
$trackedProcesses = @{ target = [pscustomobject]@{ Id = 101; HasExited = $false } }
if ((Get-TrackedUiProcess -Registry $trackedProcesses -Key 'target').Id -ne 101) {
    throw 'Running interactive UI process was not reused'
}
$trackedProcesses.target = [pscustomobject]@{ Id = 102; HasExited = $true }
if ($null -ne (Get-TrackedUiProcess -Registry $trackedProcesses -Key 'target') -or $trackedProcesses.ContainsKey('target')) {
    throw 'Exited interactive UI process was not removed from tracking'
}
$securityHeaders = Get-ManagerHttpSecurityHeaders
foreach ($requiredHeader in @(
    'Content-Security-Policy', 'X-Content-Type-Options', 'X-Frame-Options',
    'Referrer-Policy', 'Permissions-Policy', 'Cross-Origin-Resource-Policy'
)) {
    if (-not $securityHeaders.Contains($requiredHeader)) {
        throw "Manager HTTP security header is missing: $requiredHeader"
    }
}
if (-not (Test-ManagerApiOrigin -Origin '' -BoundPort 17997) -or
    -not (Test-ManagerApiOrigin -Origin 'http://127.0.0.1:17997' -BoundPort 17997) -or
    (Test-ManagerApiOrigin -Origin 'https://evil.example' -BoundPort 17997) -or
    (Test-ManagerApiOrigin -Origin 'http://127.0.0.1:17998' -BoundPort 17997)) {
    throw 'Manager API origin validation is incorrect'
}
$oversizedRequestRejected = $false
try {
    Assert-ManagerRequestLength -ContentLength 65537
}
catch [IO.InvalidDataException] {
    $oversizedRequestRejected = $true
}
if (-not $oversizedRequestRejected) {
    throw 'Manager API request-size validation accepted an oversized body'
}

if ((Get-Content -LiteralPath $manager).Count -ge 300 -or
    (Get-Content -LiteralPath $reactHost).Count -ge 500) {
    throw 'Public entry scripts have accumulated implementation details again'
}

$reactSmokeOutput = @(& $reactHost -Config $exampleConfig -SmokeTest)
if ($reactSmokeOutput -notcontains 'React UI smoke test passed') {
    throw 'React UI smoke test did not complete'
}

& cscript.exe //B //Nologo $launcherVbs --smoke-test
if ($LASTEXITCODE -ne 0) {
    throw "Windowless launcher smoke test failed with exit code $LASTEXITCODE"
}

$expectedVersion = (Get-Content -Raw -LiteralPath $versionFile).Trim()
if ($expectedVersion -notmatch '^\d+\.\d+\.\d+$') {
    throw "Unexpected repository version format: $expectedVersion"
}
$readmePath = Join-Path $repoRoot 'README.md'
$chineseReadmePath = Join-Path $repoRoot 'README.zh-CN.md'
$legacyEnglishReadmePath = Join-Path $repoRoot 'README.en.md'
if (-not (Test-Path -LiteralPath $readmePath -PathType Leaf) -or
    -not (Test-Path -LiteralPath $chineseReadmePath -PathType Leaf) -or
    (Test-Path -LiteralPath $legacyEnglishReadmePath)) {
    throw 'README language entry files are out of sync'
}
$readmeSource = Get-Content -Raw -Encoding UTF8 -LiteralPath $readmePath
$chineseReadmeSource = Get-Content -Raw -Encoding UTF8 -LiteralPath $chineseReadmePath
if (-not $readmeSource.Contains('README.zh-CN.md') -or
    -not $readmeSource.Contains("clash-ssh-proxy-bootstrap-$expectedVersion.zip") -or
    -not $chineseReadmeSource.Contains('README.md') -or
    -not $chineseReadmeSource.Contains("clash-ssh-proxy-bootstrap-$expectedVersion.zip")) {
    throw "README language switcher or v$expectedVersion release download link is missing"
}
if (-not (Test-Path -LiteralPath $helpDocument -PathType Leaf)) {
    throw 'Chinese Windows UI help document is missing'
}
if (-not (Test-Path -LiteralPath $englishHelpDocument -PathType Leaf)) {
    throw 'English Windows UI help document is missing'
}
if (-not (Test-Path -LiteralPath $architectureDocument -PathType Leaf)) {
    throw 'Architecture document is missing'
}
if (-not (Test-Path -LiteralPath $englishArchitectureDocument -PathType Leaf)) {
    throw 'English architecture document is missing'
}
$architectureSource = Get-Content -Raw -Encoding UTF8 -LiteralPath $architectureDocument
$englishArchitectureSource = Get-Content -Raw -Encoding UTF8 -LiteralPath $englishArchitectureDocument
foreach ($term in @(
    'src/Common.ps1', 'SshBootstrap.ps1', 'TunnelProcess.ps1',
    'Remote.ps1', 'proxy-manager-react-host.ps1', 'web/src',
    'ui/Bootstrap.ps1', 'ui/Http.ps1', 'linux/install-linux.sh',
    'tests/Test-Hardening.ps1', 'tests/Test-UiLifecycle.ps1', 'tests/test-privacy.sh'
)) {
    if (-not $architectureSource.Contains($term)) { throw "Architecture guide is missing: $term" }
    if (-not $englishArchitectureSource.Contains($term)) { throw "English architecture guide is missing: $term" }
}
if (-not $architectureSource.Contains('diagrams/architecture-zh.svg') -or
    -not $architectureSource.Contains('diagrams/architecture-zh.dark.svg')) {
    throw 'Chinese architecture guide is missing light/dark SVG diagram embeds'
}
if (-not $englishArchitectureSource.Contains('diagrams/architecture-en.svg') -or
    -not $englishArchitectureSource.Contains('diagrams/architecture-en.dark.svg')) {
    throw 'English architecture guide is missing light/dark SVG diagram embeds'
}
foreach ($diagramName in @(
    'architecture-zh.svg', 'architecture-zh.dark.svg',
    'architecture-en.svg', 'architecture-en.dark.svg'
)) {
    $diagramPath = Join-Path $repoRoot "docs\diagrams\$diagramName"
    if (-not (Test-Path -LiteralPath $diagramPath -PathType Leaf)) {
        throw "Architecture SVG diagram is missing: $diagramPath"
    }
    $diagramXml = [xml](Get-Content -Raw -Encoding UTF8 -LiteralPath $diagramPath)
    if ($diagramXml.DocumentElement.LocalName -ne 'svg') {
        throw "Invalid SVG root element in $diagramPath"
    }
}
$helpSource = Get-Content -Raw -Encoding UTF8 -LiteralPath $helpDocument
$englishHelpSource = Get-Content -Raw -Encoding UTF8 -LiteralPath $englishHelpDocument
foreach ($term in @('Add target', 'Advanced SSH settings', 'Configure SSH login', 'BLOCKED', 'CHECKING', 'RECOVERING', $expectedVersion, 'Open-ProxyManager.vbs')) {
    if (-not $helpSource.Contains($term)) { throw "UI help is missing: $term" }
}
foreach ($term in @('Add target', 'Advanced SSH settings', 'Configure SSH login', 'BLOCKED', 'CHECKING', 'RECOVERING', $expectedVersion, 'Open-ProxyManager.vbs')) {
    if (-not $englishHelpSource.Contains($term)) { throw "English UI help is missing: $term" }
}

$config = Get-Content -Raw -LiteralPath $exampleConfig | ConvertFrom-Json
if ($config.version -ne 1) { throw 'Unexpected config version' }
if ($config.settings.autoStart -ne $true) { throw 'Example settings.autoStart must be true' }
if (@($config.targets).Count -ne 1) { throw 'Example must contain one target' }
if ($config.targets[0].host -ne 'linux.example.com') { throw 'Example contains a non-placeholder host' }
if ($config.targets[0].user -ne 'linuxuser') { throw 'Example contains a non-placeholder user' }
if ($config.targets[0].enabled -ne $true) { throw 'Example target must be enabled' }

$schema = Get-Content -Raw -LiteralPath (Join-Path $repoRoot 'config.schema.json') | ConvertFrom-Json
if ($schema.properties.targets.items.properties.enabled.type -ne 'boolean') {
    throw 'Schema is missing the target enabled boolean'
}
if ($schema.properties.settings.properties.autoStart.type -ne 'boolean' -or
    @($schema.required) -contains 'settings') {
    throw 'Schema must define optional settings.autoStart boolean'
}
foreach ($propertyName in @('host', 'user')) {
    $pattern = [string]$schema.properties.targets.items.properties.$propertyName.pattern
    if ([string]::IsNullOrWhiteSpace($pattern) -or '-option' -match $pattern) {
        throw "Schema does not reject a leading SSH option in target $propertyName"
    }
}

& $manager validate-config -Config $exampleConfig

$temporaryRoot = Join-Path ([IO.Path]::GetTempPath()) ('clash-manager-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $temporaryRoot | Out-Null
try {
    & $uiLifecycleTest -RepositoryRoot $repoRoot -TemporaryRoot $temporaryRoot
    & $hardeningTest `
        -ManagerPath $manager `
        -TemporaryRoot $temporaryRoot
    & (Join-Path $PSScriptRoot 'Test-RemoteTransport.ps1') `
        -ManagerPath $manager `
        -TemporaryRoot $temporaryRoot

    $legacyConfig = Get-Content -Raw -LiteralPath $exampleConfig | ConvertFrom-Json
    $legacyConfig.targets[0].PSObject.Properties.Remove('enabled')
    $legacyConfig.PSObject.Properties.Remove('settings')
    $legacyPath = Join-Path $temporaryRoot 'legacy.json'
    [IO.File]::WriteAllText($legacyPath, ($legacyConfig | ConvertTo-Json -Depth 8))
    $legacyValidated = (& $manager validate-config -Config $legacyPath -Json) | ConvertFrom-Json
    if (-not $legacyValidated.ok -or $legacyValidated.data.autoStart -ne $true) {
        throw 'Legacy config without settings did not default autoStart to true'
    }

    $emptyConfig = Get-Content -Raw -LiteralPath $exampleConfig | ConvertFrom-Json
    $emptyConfig.targets = @()
    $emptyPath = Join-Path $temporaryRoot 'empty.json'
    [IO.File]::WriteAllText($emptyPath, ($emptyConfig | ConvertTo-Json -Depth 8))
    $statusJson = & $manager status -Config $emptyPath -Json
    if ($statusJson -ne '[]') { throw "Empty JSON status was unexpected: $statusJson" }
    & $manager reconcile -Config $emptyPath *> $null

    $invalidConfig = Get-Content -Raw -LiteralPath $exampleConfig | ConvertFrom-Json
    $invalidConfig.targets[0].enabled = 'yes'
    $invalidPath = Join-Path $temporaryRoot 'invalid-enabled.json'
    [IO.File]::WriteAllText($invalidPath, ($invalidConfig | ConvertTo-Json -Depth 8))
    $invalidRejected = $false
    try {
        & $manager validate-config -Config $invalidPath
    }
    catch {
        $invalidRejected = $true
    }
    if (-not $invalidRejected) { throw 'String enabled value should have been rejected' }

    foreach ($invalidSshField in @('host', 'user')) {
        $invalidSshConfig = Get-Content -Raw -LiteralPath $exampleConfig | ConvertFrom-Json
        $invalidSshConfig.targets[0].$invalidSshField = '-F'
        $invalidSshPath = Join-Path $temporaryRoot "invalid-ssh-$invalidSshField.json"
        [IO.File]::WriteAllText(
            $invalidSshPath,
            ($invalidSshConfig | ConvertTo-Json -Depth 8)
        )
        $invalidSshRejected = $false
        try {
            & $manager validate-config -Config $invalidSshPath
        }
        catch {
            $invalidSshRejected = $_.Exception.Message.Contains("Invalid $invalidSshField")
        }
        if (-not $invalidSshRejected) {
            throw "Leading SSH option was accepted as target $invalidSshField"
        }
    }

    $lockReadyPath = Join-Path $temporaryRoot 'lock-ready.txt'
    $lockPath = Join-Path $temporaryRoot 'lock-target.json'
    $lockPayload = [pscustomobject]@{
        Manager = $manager
        LockPath = $lockPath
        ReadyPath = $lockReadyPath
    } | ConvertTo-Json -Compress
    $lockPayloadBase64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($lockPayload))
    $lockHolderSource = @"
`$ErrorActionPreference = 'Stop'
`$payload = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$lockPayloadBase64')) | ConvertFrom-Json
. ([string]`$payload.Manager) help *> `$null
`$mutex = Enter-ConfigMutationLock -Path ([string]`$payload.LockPath) -TimeoutMilliseconds 2000
try {
    [IO.File]::WriteAllText([string]`$payload.ReadyPath, 'ready')
    Start-Sleep -Milliseconds 800
}
finally {
    Exit-ConfigMutationLock `$mutex
}
"@
    $lockHolderInfo = New-Object Diagnostics.ProcessStartInfo
    $lockHolderInfo.FileName = (Get-Command powershell.exe -ErrorAction Stop).Source
    $lockHolderInfo.Arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' +
        [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($lockHolderSource))
    $lockHolderInfo.UseShellExecute = $false
    $lockHolderInfo.CreateNoWindow = $true
    $lockHolderInfo.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden
    $lockHolderInfo.RedirectStandardOutput = $true
    $lockHolderInfo.RedirectStandardError = $true
    $lockHolder = New-Object Diagnostics.Process
    try {
        $lockHolder.StartInfo = $lockHolderInfo
        if (-not $lockHolder.Start()) {
            throw 'Config lock holder did not start'
        }
        $readyDeadline = (Get-Date).AddSeconds(5)
        while (-not (Test-Path -LiteralPath $lockReadyPath -PathType Leaf) -and
            -not $lockHolder.HasExited -and (Get-Date) -lt $readyDeadline) {
            Start-Sleep -Milliseconds 25
        }
        if (-not (Test-Path -LiteralPath $lockReadyPath -PathType Leaf)) {
            $holderError = $lockHolder.StandardError.ReadToEnd()
            throw "Config lock holder was not ready: $holderError"
        }

        $contentionRejected = & {
            param($ManagerPath, $ConfigPath)
            . $ManagerPath help *> $null
            $contendingMutex = $null
            try {
                $contendingMutex = Enter-ConfigMutationLock `
                    -Path $ConfigPath `
                    -TimeoutMilliseconds 100
                return $false
            }
            catch {
                return $_.Exception.Message.Contains('Another proxy-manager process')
            }
            finally {
                if ($null -ne $contendingMutex) {
                    Exit-ConfigMutationLock $contendingMutex
                }
            }
        } $manager $lockPath
        if (-not $contentionRejected) {
            throw 'Config mutation lock did not reject cross-process contention'
        }
        if (-not $lockHolder.WaitForExit(5000) -or $lockHolder.ExitCode -ne 0) {
            throw "Config lock holder failed: $($lockHolder.StandardError.ReadToEnd())"
        }

        $lockReusable = & {
            param($ManagerPath, $ConfigPath)
            . $ManagerPath help *> $null
            $mutex = Enter-ConfigMutationLock -Path $ConfigPath -TimeoutMilliseconds 1000
            try {
                return $null -ne $mutex
            }
            finally {
                Exit-ConfigMutationLock $mutex
            }
        } $manager $lockPath
        if (-not $lockReusable) {
            throw 'Config mutation lock was not reusable after release'
        }
    }
    finally {
        try {
            if (-not $lockHolder.HasExited) {
                $lockHolder.Kill()
                [void]$lockHolder.WaitForExit(2000)
            }
        }
        catch {}
        $lockHolder.Dispose()
    }

    $sshIdentityResult = & {
        param($ManagerPath, $TemporaryRoot)
        . $ManagerPath help *> $null

        foreach ($invalidDestinationField in @('host', 'user')) {
            $invalidDestination = [pscustomobject]@{
                host = 'example.invalid'
                user = 'test-user'
            }
            $invalidDestination.$invalidDestinationField = '-F'
            $destinationRejected = $false
            try {
                [void](Get-SshDestination $invalidDestination)
            }
            catch {
                $destinationRejected = $_.Exception.Message.Contains('is invalid')
            }
            if (-not $destinationRejected) {
                throw "Direct SSH destination accepted leading option in $invalidDestinationField"
            }
        }

        $identityPath = Join-Path $TemporaryRoot 'ssh identity with spaces\id ed25519'
        $target = [pscustomobject]@{
            name = 'ssh-identity-test'
            host = 'example.invalid'
            user = 'test-user'
            sshPort = 22
            identityFile = $identityPath
        }

        $missingRejected = $false
        try {
            [void](Initialize-SshIdentity $target)
        }
        catch {
            $missingRejected = $_.Exception.Message.Contains('SSH identity file not found')
        }
        if (-not $missingRejected) {
            throw 'Missing SSH identity was not rejected without creation permission'
        }

        $first = Initialize-SshIdentity $target -CreateIfMissing
        if (-not $first.IdentityCreated -or
            -not (Test-Path -LiteralPath $identityPath -PathType Leaf) -or
            -not (Test-Path -LiteralPath "$identityPath.pub" -PathType Leaf) -or
            $first.PublicKey -notmatch '^ssh-ed25519\s+') {
            throw 'Missing Ed25519 identity was not created correctly'
        }
        $privateHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $identityPath).Hash

        $second = Initialize-SshIdentity $target -CreateIfMissing
        if ($second.IdentityCreated -or $second.PublicKeyUpdated -or
            (Get-FileHash -Algorithm SHA256 -LiteralPath $identityPath).Hash -ne $privateHash) {
            throw 'Existing SSH identity preparation was not idempotent'
        }

        [IO.File]::WriteAllText("$identityPath.pub", 'ssh-ed25519 stale-value stale')
        $third = Initialize-SshIdentity $target -CreateIfMissing
        $expectedKeyMaterial = @($first.PublicKey -split '\s+')[1]
        if (-not $third.PublicKeyUpdated -or
            -not (Get-Content -Raw -LiteralPath "$identityPath.pub").Contains($expectedKeyMaterial)) {
            throw 'Stale SSH public-key file was not rebuilt from the private key'
        }

        $publicKeySentinel = Join-Path $TemporaryRoot 'public-key-hardlink-sentinel.txt'
        [IO.File]::WriteAllText($publicKeySentinel, 'hardlink-sentinel')
        Remove-Item -LiteralPath "$identityPath.pub" -Force
        New-Item -ItemType HardLink -Path "$identityPath.pub" -Target $publicKeySentinel | Out-Null
        $hardLinkRepair = Initialize-SshIdentity $target -CreateIfMissing
        if (-not $hardLinkRepair.PublicKeyUpdated -or
            (Get-Content -Raw -LiteralPath $publicKeySentinel) -ne 'hardlink-sentinel' -or
            -not (Get-Content -Raw -LiteralPath "$identityPath.pub").Contains($expectedKeyMaterial)) {
            throw 'SSH public-key repair modified a hard-linked source file'
        }

        $encryptedIdentityPath = Join-Path $TemporaryRoot 'encrypted identity\id ed25519'
        New-Item -ItemType Directory -Path (Split-Path -Parent $encryptedIdentityPath) | Out-Null
        [void](Invoke-SshKeygen `
            -ArgumentList @(
                '-q', '-t', 'ed25519', '-N', 'test-only-passphrase',
                '-C', 'encrypted-regression', '-f', $encryptedIdentityPath
            ) `
            -Description 'Create encrypted test SSH identity')
        $encryptedHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $encryptedIdentityPath).Hash
        $encryptedTarget = [pscustomobject]@{
            name = 'encrypted-identity-test'
            host = 'example.invalid'
            user = 'test-user'
            sshPort = 22
            identityFile = $encryptedIdentityPath
        }
        $encryptedTimer = [Diagnostics.Stopwatch]::StartNew()
        $encryptedRejected = $false
        try {
            [void](Initialize-SshIdentity $encryptedTarget -CreateIfMissing)
        }
        catch {
            $encryptedRejected = $_.Exception.Message.Contains('without a passphrase')
        }
        $encryptedTimer.Stop()
        if (-not $encryptedRejected -or
            (Get-FileHash -Algorithm SHA256 -LiteralPath $encryptedIdentityPath).Hash -ne $encryptedHash -or
            $encryptedTimer.ElapsedMilliseconds -ge 16000) {
            throw 'Encrypted SSH identity was not rejected quickly and without modification'
        }

        $originalRemoteConnection = (Get-Command Test-RemoteConnection).ScriptBlock
        $originalNativeCommand = (Get-Command Invoke-NativeChecked).ScriptBlock
        $safeAuthorizedKeysAppend = $false
        try {
            Set-Item -Path Function:Test-RemoteConnection -Value { param($Target) return $true }
            Set-Item -Path Function:Invoke-NativeChecked -Value { throw 'Interactive SSH should have been skipped' }
            $ready = Get-SshReadiness $target
            if (-not $ready.Ready -or $ready.InteractionRequired) {
                throw 'Ready SSH authentication was not detected'
            }
            Install-PublicKey $target *> $null

            Set-Item -Path Function:Test-RemoteConnection -Value { param($Target) return $false }
            $pending = Get-SshReadiness $target
            if ($pending.Ready -or -not $pending.InteractionRequired) {
                throw 'Missing remote public key did not request interaction'
            }

            $script:SshInstallProbeCalls = 0
            $script:SshInstallDiagnosticCalls = 0
            $script:CapturedSshInstallCommand = $null
            $script:CapturedSshInstallArguments = @()
            Set-Item -Path Function:Test-RemoteConnection -Value {
                param($Target, [switch]$ShowDiagnostics)
                $script:SshInstallProbeCalls++
                if ($ShowDiagnostics) { $script:SshInstallDiagnosticCalls++ }
                return $script:SshInstallProbeCalls -ge 2
            }
            Set-Item -Path Function:Invoke-NativeChecked -Value {
                param(
                    [string]$FilePath,
                    [string[]]$ArgumentList,
                    [string]$Description
                )
                $script:CapturedSshInstallArguments = @($ArgumentList)
                $script:CapturedSshInstallCommand = $ArgumentList[$ArgumentList.Count - 1]
            }
            Install-PublicKey $target *> $null

            # Exercise a real Windows executable boundary: mocks alone cannot
            # detect PowerShell 5.1 removing the shell script's double quotes.
            $argumentEchoPath = Join-Path $TemporaryRoot 'echo-ssh-command.ps1'
            $commandCapturePath = Join-Path $TemporaryRoot 'received-ssh-command.txt'
            [IO.File]::WriteAllText($argumentEchoPath, @'
param([string]$CapturePath)
[IO.File]::WriteAllText($CapturePath, [string]::Join(' ', [string[]]$args))
'@)
            & $originalNativeCommand -FilePath 'powershell.exe' -ArgumentList @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
                $argumentEchoPath, $commandCapturePath, $script:CapturedSshInstallCommand
            ) -Description 'Capture SSH command after native argument passing'
            $receivedCommand = [IO.File]::ReadAllText($commandCapturePath)
            if ($receivedCommand -cne $script:CapturedSshInstallCommand) {
                throw 'Native argument passing corrupted the SSH public-key install command'
            }
            if ($receivedCommand -notmatch "^printf %s '([A-Za-z0-9+/=]+)' \| base64 -d \| sh$") {
                throw 'SSH public-key installation did not encode the complete shell script'
            }
            $decodedInstallScript = [Text.Encoding]::UTF8.GetString(
                [Convert]::FromBase64String($Matches[1])
            )
            $safeAuthorizedKeysAppend =
                $script:SshInstallProbeCalls -eq 2 -and
                $script:SshInstallDiagnosticCalls -eq 1 -and
                $script:CapturedSshInstallArguments -contains 'BatchMode=no' -and
                $script:CapturedSshInstallArguments -contains 'ConnectTimeout=8' -and
                $decodedInstallScript -match
                    'awk -v key_type=.*\|\| \{ \[ ! -s .*authorized_keys.*printf ''\\n'''
            if (-not $safeAuthorizedKeysAppend) {
                throw 'Public-key installation does not protect a missing authorized_keys newline'
            }

            Set-Item -Path Function:Test-RemoteConnection -Value { param($Target) return $false }
            $verificationError = ''
            try { Install-PublicKey $target *> $null }
            catch { $verificationError = $_.Exception.Message }
            if (-not $verificationError.Contains('batch-mode SSH verification failed') -or
                -not $verificationError.Contains((Get-SshDestination $target)) -or
                -not $verificationError.Contains($identityPath) -or
                -not $verificationError.Contains('Review the SSH error above')) {
                throw 'Failed public-key verification did not identify the target and identity'
            }
        }
        finally {
            Set-Item -Path Function:Test-RemoteConnection -Value $originalRemoteConnection
            Set-Item -Path Function:Invoke-NativeChecked -Value $originalNativeCommand
        }

        # An invalid port makes OpenSSH fail locally, without contacting a server.
        $invalidPortTarget = $target.PSObject.Copy()
        $invalidPortTarget.sshPort = 'invalid-test-port'
        $previousNativeExitCode = $global:LASTEXITCODE
        try {
            $quietProbe = @(Invoke-RemoteProbe $invalidPortTarget 'printf REMOTE_OK' 2>&1)
            $diagnosticProbe = @(Invoke-RemoteProbe $invalidPortTarget 'printf REMOTE_OK' -ShowDiagnostics 2>&1)
            if ($quietProbe.Count -ne 1 -or $quietProbe[0] -ne 255 -or
                $diagnosticProbe[-1] -ne 255 -or
                ($diagnosticProbe -join "`n") -notmatch 'Bad port') {
                throw 'SSH probes did not keep routine failures quiet and expose requested diagnostics'
            }
        }
        finally {
            # GitHub's PowerShell wrapper exits with LASTEXITCODE after the suite.
            # An expected native failure must not become the suite's exit status.
            $global:LASTEXITCODE = $previousNativeExitCode
        }
        if ($ErrorActionPreference -ne 'Stop') {
            throw 'SSH diagnostic probe did not restore the error preference'
        }

        $failedIdentityPath = Join-Path $TemporaryRoot 'ssh-failure\id_ed25519'
        $failedParent = Split-Path -Parent $failedIdentityPath
        New-Item -ItemType Directory -Path $failedParent | Out-Null
        $existingPublicKeyPath = "$failedIdentityPath.pub"
        [IO.File]::WriteAllText($existingPublicKeyPath, 'pre-existing-public-key')
        $failedTarget = [pscustomobject]@{
            name = 'ssh-failure-test'
            host = 'example.invalid'
            user = 'test-user'
            sshPort = 22
            identityFile = $failedIdentityPath
        }
        $orphanPublicKeyRejected = $false
        try {
            [void](Initialize-SshIdentity $failedTarget -CreateIfMissing)
        }
        catch {
            $orphanPublicKeyRejected = $_.Exception.Message.Contains(
                'private key is missing but its public-key file already exists'
            )
        }
        if (-not $orphanPublicKeyRejected -or
            (Test-Path -LiteralPath $failedIdentityPath -PathType Leaf) -or
            (Get-Content -Raw -LiteralPath $existingPublicKeyPath) -ne 'pre-existing-public-key') {
            throw 'Orphaned public-key protection did not preserve the existing file'
        }

        $generationFailurePath = Join-Path $TemporaryRoot 'ssh-generation-failure\id_ed25519'
        $generationFailureTarget = [pscustomobject]@{
            name = 'ssh-generation-failure-test'
            host = 'example.invalid'
            user = 'test-user'
            sshPort = 22
            identityFile = $generationFailurePath
        }
        $originalSshKeygen = (Get-Command Invoke-SshKeygen).ScriptBlock
        $generationFailureObserved = $false
        try {
            Set-Item -Path Function:Invoke-SshKeygen -Value {
                param([string[]]$ArgumentList, [string]$Description)
                $requestedPath = $ArgumentList[$ArgumentList.Count - 1]
                New-Item -ItemType Directory -Path (Split-Path -Parent $requestedPath) -Force | Out-Null
                [IO.File]::WriteAllText($requestedPath, 'partial-private-key')
                [IO.File]::WriteAllText("$requestedPath.pub", 'partial-public-key')
                throw 'simulated ssh-keygen failure'
            }
            [void](Initialize-SshIdentity $generationFailureTarget -CreateIfMissing)
        }
        catch {
            $generationFailureObserved = $_.Exception.Message.Contains('simulated ssh-keygen failure')
        }
        finally {
            Set-Item -Path Function:Invoke-SshKeygen -Value $originalSshKeygen
        }
        if (-not $generationFailureObserved -or
            (Test-Path -LiteralPath $generationFailurePath) -or
            (Test-Path -LiteralPath "$generationFailurePath.pub") -or
            @(Get-ChildItem -LiteralPath (Split-Path -Parent $generationFailurePath) -Force |
                Where-Object { $_.Name -like '*.clash-ssh-proxy.*.tmp*' }).Count -gt 0) {
            throw 'Failed SSH identity generation left partial key files behind'
        }

        $publicWriteFailurePath = Join-Path $TemporaryRoot 'ssh-public-write-failure\id_ed25519'
        $publicWriteFailureTarget = [pscustomobject]@{
            name = 'ssh-public-write-failure-test'
            host = 'example.invalid'
            user = 'test-user'
            sshPort = 22
            identityFile = $publicWriteFailurePath
        }
        $originalPublicKeyWriter = (Get-Command Write-SshPublicKeyFile).ScriptBlock
        $publicWriteFailureObserved = $false
        try {
            Set-Item -Path Function:Write-SshPublicKeyFile -Value {
                throw 'simulated public-key write failure'
            }
            [void](Initialize-SshIdentity $publicWriteFailureTarget -CreateIfMissing)
        }
        catch {
            $publicWriteFailureObserved = $_.Exception.Message.Contains(
                'simulated public-key write failure'
            )
        }
        finally {
            Set-Item -Path Function:Write-SshPublicKeyFile -Value $originalPublicKeyWriter
        }
        if (-not $publicWriteFailureObserved -or
            -not (Test-Path -LiteralPath $publicWriteFailurePath -PathType Leaf) -or
            (Test-Path -LiteralPath "$publicWriteFailurePath.pub")) {
            throw 'Public-key write failure did not preserve the installed private key'
        }
        $preservedPrivateHash = (
            Get-FileHash -Algorithm SHA256 -LiteralPath $publicWriteFailurePath
        ).Hash
        $publicWriteRecovery = Initialize-SshIdentity `
            $publicWriteFailureTarget `
            -CreateIfMissing
        if ($publicWriteRecovery.IdentityCreated -or
            -not $publicWriteRecovery.PublicKeyUpdated -or
            (Get-FileHash -Algorithm SHA256 -LiteralPath $publicWriteFailurePath).Hash -ne
                $preservedPrivateHash) {
            throw 'Private key was not reused when recovering its public-key file'
        }

        $raceIdentityPath = Join-Path $TemporaryRoot 'ssh-race\id_ed25519'
        $raceTarget = [pscustomobject]@{
            name = 'ssh-race-test'
            host = 'example.invalid'
            user = 'test-user'
            sshPort = 22
            identityFile = $raceIdentityPath
        }
        $script:SshRaceIdentityPath = $raceIdentityPath
        $originalSshKeygen = (Get-Command Invoke-SshKeygen).ScriptBlock
        $raceRejected = $false
        try {
            Set-Item -Path Function:Invoke-SshKeygen -Value {
                param([string[]]$ArgumentList, [string]$Description)
                $requestedPath = $ArgumentList[$ArgumentList.Count - 1]
                if ($Description -eq 'Create SSH identity') {
                    New-Item -ItemType Directory -Path (Split-Path -Parent $requestedPath) -Force | Out-Null
                    [IO.File]::WriteAllText($requestedPath, 'temporary-private-key')
                    [IO.File]::WriteAllText("$requestedPath.pub", 'temporary-public-key')
                    return ''
                }
                if ($Description -eq 'Verify new SSH identity') {
                    [IO.File]::WriteAllText($script:SshRaceIdentityPath, 'concurrent-private-key')
                    [IO.File]::WriteAllText("$($script:SshRaceIdentityPath).pub", 'concurrent-public-key')
                    return 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIREVIEW race-test'
                }
                throw "Unexpected ssh-keygen description: $Description"
            }
            [void](Initialize-SshIdentity $raceTarget -CreateIfMissing)
        }
        catch {
            $raceRejected = $_.Exception.Message.Contains('path changed while it was being created')
        }
        finally {
            Set-Item -Path Function:Invoke-SshKeygen -Value $originalSshKeygen
        }
        $raceParent = Split-Path -Parent $raceIdentityPath
        if (-not $raceRejected -or
            (Get-Content -Raw -LiteralPath $raceIdentityPath) -ne 'concurrent-private-key' -or
            (Get-Content -Raw -LiteralPath "$raceIdentityPath.pub") -ne 'concurrent-public-key' -or
            @(Get-ChildItem -LiteralPath $raceParent -Force |
                Where-Object { $_.Name -like '*.clash-ssh-proxy.*.tmp*' }).Count -gt 0) {
            throw 'Concurrent SSH identity creation was not preserved safely'
        }

        return [pscustomobject]@{
            IdentityCreated = [bool]$first.IdentityCreated
            ExistingIdentityReused = -not [bool]$second.IdentityCreated
            PublicKeyRepaired = [bool]$third.PublicKeyUpdated
            InteractionRequested = [bool]$pending.InteractionRequired
            EncryptedIdentityRejected = [bool]$encryptedRejected
            SafeAuthorizedKeysAppend = [bool]$safeAuthorizedKeysAppend
            FailurePreservedPublicKey = [bool]$orphanPublicKeyRejected
            FailureCleanedPartialFiles = [bool]$generationFailureObserved
            PublicWriteFailureRecovered = [bool]$publicWriteFailureObserved
            ConcurrentIdentityPreserved = [bool]$raceRejected
        }
    } $manager $temporaryRoot
    if (-not $sshIdentityResult.IdentityCreated -or
        -not $sshIdentityResult.ExistingIdentityReused -or
        -not $sshIdentityResult.PublicKeyRepaired -or
        -not $sshIdentityResult.InteractionRequested -or
        -not $sshIdentityResult.EncryptedIdentityRejected -or
        -not $sshIdentityResult.SafeAuthorizedKeysAppend -or
        -not $sshIdentityResult.FailurePreservedPublicKey -or
        -not $sshIdentityResult.FailureCleanedPartialFiles -or
        -not $sshIdentityResult.PublicWriteFailureRecovered -or
        -not $sshIdentityResult.ConcurrentIdentityPreserved) {
        throw 'SSH identity integration result was incomplete'
    }
}
finally {
    Remove-Item -LiteralPath $temporaryRoot -Recurse -Force
}

$managerEntrySource = Get-Content -Raw -LiteralPath $manager
$managerConfigSource = Get-Content -Raw -LiteralPath (Join-Path $managerModuleRoot 'Config.ps1')
$managerTransportSource = Get-Content -Raw -LiteralPath (Join-Path $managerModuleRoot 'Transport.ps1')
$managerSshBootstrapSource = Get-Content -Raw -LiteralPath (Join-Path $managerModuleRoot 'SshBootstrap.ps1')
$managerTunnelProcessSource = Get-Content -Raw -LiteralPath (Join-Path $managerModuleRoot 'TunnelProcess.ps1')
$managerTunnelSource = Get-Content -Raw -LiteralPath (Join-Path $managerModuleRoot 'Tunnel.ps1')
$managerRemoteSource = Get-Content -Raw -LiteralPath (Join-Path $managerModuleRoot 'Remote.ps1')
$managerOperationsSource = Get-Content -Raw -LiteralPath (Join-Path $managerModuleRoot 'Operations.ps1')
$managerSource = @(
    $managerEntrySource,
    (Get-Content -Raw -LiteralPath $commonModule),
    $managerConfigSource,
    $managerTransportSource,
    $managerSshBootstrapSource,
    $managerTunnelProcessSource,
    $managerTunnelSource,
    $managerRemoteSource,
    $managerOperationsSource
) -join "`n"
if (-not $managerEntrySource.Contains("'src/manager'") -or
    -not $managerEntrySource.Contains("'src/Common.ps1'")) {
    throw 'CLI entry does not load the shared and manager module layers'
}
foreach ($command in @('enable', 'disable', 'reconcile', 'set-autostart')) {
    if ($managerSource -notmatch [regex]::Escape("'$command'")) {
        throw "Manager command is missing: $command"
    }
}

foreach ($removedCommand in @('start', 'stop')) {
    if ($managerSource.Contains("'$removedCommand'")) {
        throw "Removed public command is still exposed: $removedCommand"
    }
}

foreach ($requiredSource in @(
    'function Invoke-RemoteProbe',
    'function Initialize-SshIdentity',
    'function ConvertTo-NormalizedSshPublicKey',
    'function Write-SshPublicKeyFile',
    'function Get-SshReadiness',
    'function Install-PublicKey',
    'RedirectStandardInput',
    'WaitForExit(15000)',
    '[IO.File]::Move($temporaryIdentityPath, $identityPath)',
    'function Write-AtomicUtf8File',
    '[System.IO.File]::Replace($temporaryPath, $resolvedPath, [NullString]::Value, $false)',
    'awk -v key_type=',
    '[ ! -s `"`$HOME/.ssh/authorized_keys`" ]',
    "'ConnectTimeout=8'",
    'function Get-RemoteTunnelState',
    'Remote proxy closure verification is pending',
    'function Write-TunnelLauncher',
    'function Remove-TunnelLauncher',
    'function Assert-SecureLauncherDirectory',
    'function Initialize-SecureLauncherDirectory',
    "Join-Path `$env:ProgramData 'ClashSshProxy\tasks'",
    "'/inheritance:r'",
    "'/setowner'",
    'AreAccessRulesProtected',
    '[IO.FileAttributes]::ReparsePoint',
    'wscript.exe',
    "'//B', '//Nologo'",
    'Stop-ManagedTunnelProcesses',
    "'BLOCKED'",
    'UTF8Encoding',
    'previousErrorActionPreference',
    "'LEAK'",
    'function Start-TunnelTask',
    'function Stop-TunnelTask',
    'function Get-RegisteredTaskFast',
    "New-Object -ComObject 'Schedule.Service'",
    'function Wait-ManagedTunnelProcess',
    'function Test-TunnelTaskOwnedByTarget',
    'function Test-RegisteredTunnelTaskOwnedByTarget',
    '[Diagnostics.Stopwatch]::StartNew()',
    '$QuietPeriodMilliseconds',
    '[void]$task.Stop(0)',
    'function Invoke-RemoteProxyProbe',
    'function Test-RemoteManagedInstallation',
    'Invoke-RemoteProxyProbe $target',
    "[guid]::NewGuid().ToString('N')",
    'DurationMs',
    'CheckedAt',
    'function Get-ConfigMutationLockName',
    ".StartsWith('-')",
    'function Enter-ConfigMutationLock',
    'function Exit-ConfigMutationLock',
    '$configMutationLock = Enter-ConfigMutationLock -Path $Config',
    'function Wait-LocalProxyForReconciliation',
    'function Invoke-EnabledTargetReconciliation',
    'Invoke-EnabledTargetReconciliation -ConfigPath $Config',
    'Show-Status $managerConfig -TargetName $Name'
)) {
    if (-not $managerSource.Contains($requiredSource)) {
        throw "Manager hardening is missing: $requiredSource"
    }
}
$mutationWrapperMatch = [regex]::Match(
    $managerEntrySource,
    '(?s)\$configMutationLock = \$null.*?Enter-ConfigMutationLock.*?switch \(\$Command\).*?finally.*?Exit-ConfigMutationLock'
)
$requiredMutationCommands = @(
    'add', 'adopt', 'enable', 'disable', 'set-autostart',
    'update', 'update-all', 'install-all', 'remove'
)
$mutationCommandMatch = [regex]::Match(
    $managerEntrySource,
    '(?s)if \(\$Command -in @\((?<commands>.*?)\)\)'
)
$missingMutationCommands = @($requiredMutationCommands | Where-Object {
    -not $mutationCommandMatch.Groups['commands'].Value.Contains("'$_'")
})
if (-not $mutationWrapperMatch.Success -or
    -not $mutationCommandMatch.Success -or
    $missingMutationCommands.Count -gt 0 -or
    -not $managerSource.Contains('Remove-Item -LiteralPath $temporaryPath -Force')) {
    throw 'Configuration mutations are not serialized across the complete transaction'
}
if ($managerTunnelSource.Contains('Get-TunnelLauncherStatusPath') -or
    $managerTunnelSource.Contains('Scripting.FileSystemObject') -or
    $managerTunnelSource.Contains('.vbs.status')) {
    throw 'Unused launcher sidecar status handling is still present'
}
if ($managerEntrySource.Contains('@($completedInstalls)')) {
    throw 'update-all rollback uses an incompatible generic-list array conversion'
}
foreach ($removedManagerMarker in @('ConvertTo-PowerShellLiteral', "'-WindowStyle', 'Hidden'", 'Get-Command powershell.exe')) {
    if ($managerSource.Contains($removedManagerMarker)) {
        throw "Removed console launcher is still present: $removedManagerMarker"
    }
}


$reactHostSource = Get-Content -Raw -LiteralPath $reactHost
$reactUiSource = $reactHostSource + (Get-Content -Raw -LiteralPath $sharedUiModule)
if (-not $reactHostSource.Contains("'src/ui/Bootstrap.ps1'") -or
    -not $reactHostSource.Contains("'src/ui/Http.ps1'") -or
    -not $reactHostSource.Contains('web/dist') -or
    -not $reactHostSource.Contains('Start-Listener') -or
    -not $reactHostSource.Contains('Enter-UiInstanceMutex')) {
    throw 'React host is missing required local bridge wiring'
}
foreach ($interactiveConsoleMarker in @(
    "'-EncodedCommand'",
    '-Verb Open',
    '[Console]::IsInputRedirected',
    "Read-Host 'Press Enter to close this window'"
)) {
    if (-not $reactUiSource.Contains($interactiveConsoleMarker)) {
        throw "Interactive SSH console is missing: $interactiveConsoleMarker"
    }
}

foreach ($legacyLauncher in @('Open-ProxyManager.cmd', 'Open-ProxyManager-React.vbs', 'Open-ProxyManager-React.cmd')) {
    if (Test-Path -LiteralPath (Join-Path $repoRoot $legacyLauncher)) {
        throw "Redundant root launcher should not exist: $legacyLauncher"
    }
}
$launcherVbsSource = Get-Content -Raw -LiteralPath $launcherVbs
foreach ($launcherMarker in @(
    'shell.Run(commandLine, 0, waitForExit)',
    '-WindowStyle Hidden',
    'proxy-manager-react-host.ps1',
    '-SmokeTest',
    '--smoke-test'
)) {
    if (-not $launcherVbsSource.Contains($launcherMarker)) {
        throw "React launcher is missing: $launcherMarker"
    }
}

$denyBoundaryMarker = '`Disable proxy` ' + ([string][char]0x4E0D) + ([string][char]0x662F) +
    ' Linux ' + ([string][char]0x9632) + ([string][char]0x706B) + ([string][char]0x5899)
if (-not $helpSource.Contains($denyBoundaryMarker)) {
    throw 'UI help does not explain the Disable proxy boundary'
}

Write-Host 'PowerShell manager tests passed'
