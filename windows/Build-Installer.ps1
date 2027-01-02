param(
    [string]$Makensis,
    [Parameter(Mandatory = $true)] [string]$NodeRuntime,
    [string]$WslNodeRuntime,
    [string]$Output,
    [string]$GatewayPayload,
    [string]$WebView2Sdk,
    [string]$FlutterSdk,
    [string]$StagingRoot,
    [switch]$AllowWebView2Download,
    [switch]$KeepStaging,
    [switch]$StageOnly,
    [ValidatePattern('^\d+\.\d+\.\d+$')] [string]$Version = '0.8.6'
)

$ErrorActionPreference = 'Stop'
$version = $Version
if (-not $Makensis -and -not $StageOnly) {
    throw 'Missing required parameter -Makensis. Pass -Makensis to build the installer or -StageOnly for isolated staging.'
}
if (-not $Output) { $Output = Join-Path $PSScriptRoot "..\dist\AgentRelay-Windows-$version-x64.exe" }
$workspace = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
$gateway = Join-Path $workspace 'gateway'
$brandIcon = Join-Path $workspace 'docs\brand\agentrelay.ico'
$compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
$framework = Split-Path $compiler -Parent
$nodeDir = (Resolve-Path -LiteralPath $NodeRuntime).Path
$node = Join-Path $nodeDir 'node.exe'
$license = Join-Path $nodeDir 'LICENSE'
$nsis = $null
$requiredTools = @($compiler, $node, $license, $brandIcon)
if ($Makensis) {
    $nsis = (Resolve-Path -LiteralPath $Makensis).Path
    $requiredTools += $nsis
}
foreach ($tool in $requiredTools) {
    if (-not (Test-Path -LiteralPath $tool -PathType Leaf)) { throw "Missing installer input: $tool" }
}
$webview2Params = @{}
if ($WebView2Sdk) { $webview2Params['SdkPath'] = $WebView2Sdk }
if ($AllowWebView2Download) { $webview2Params['AllowDownload'] = $true }
$webview2 = & (Join-Path $PSScriptRoot 'Resolve-WebView2Sdk.ps1') @webview2Params
$wslNode = $null
if ($WslNodeRuntime) {
    $wslNodeDir = (Resolve-Path -LiteralPath $WslNodeRuntime).Path
    $wslNode = Join-Path $wslNodeDir 'bin\node'
    $wslLicense = Join-Path $wslNodeDir 'LICENSE'
    foreach ($tool in @($wslNode, $wslLicense)) {
        if (-not (Test-Path -LiteralPath $tool -PathType Leaf)) { throw "Missing WSL Node input: $tool" }
    }
    $stream = [IO.File]::OpenRead($wslNode)
    try {
        $header = New-Object byte[] 20
        if ($stream.Read($header, 0, 20) -ne 20 -or $header[0] -ne 127 -or $header[1] -ne 69 -or
            $header[2] -ne 76 -or $header[3] -ne 70 -or $header[4] -ne 2 -or $header[5] -ne 1 -or
            $header[18] -ne 62 -or $header[19] -ne 0) { throw 'WSL Node must be the official Linux x64 executable.' }
    } finally { $stream.Dispose() }
}

$outputPath = [IO.Path]::GetFullPath($Output)
if ($nsis) {
    New-Item -ItemType Directory -Path (Split-Path -Parent $outputPath) -Force | Out-Null
}
$stagingBase = if ($StagingRoot) {
    $resolvedBase = [IO.Path]::GetFullPath($StagingRoot)
    New-Item -ItemType Directory -Path $resolvedBase -Force | Out-Null
    $resolvedBase
} else {
    [IO.Path]::GetTempPath()
}
$jobRoot = Join-Path $stagingBase ('deskduo-package-' + [Guid]::NewGuid().ToString('N'))
$compile = Join-Path $jobRoot 'compile'
$stage = Join-Path $jobRoot 'payload'
$stageGateway = Join-Path $stage 'gateway'
$stageNode = Join-Path $stage 'runtime'
$stageScripts = Join-Path $stageGateway 'scripts'
try {
New-Item -ItemType Directory -Path $compile,$stageGateway,$stageNode,$stageScripts -Force | Out-Null

if ($GatewayPayload) {
    # Windows-only releases can use the previously verified production build.
    $gateway = (Resolve-Path -LiteralPath $GatewayPayload).Path
    foreach ($required in @('dist\client\index.html','dist\desktop-relay\app-server.js','dist-server\server\index.js','dist-server\server\providers\claude\index.js','dist-server\server\providers\claude\wsl-worker.js','dist-server\server\providers\claude\login.js','node_modules\express\package.json')) {
        if (-not (Test-Path -LiteralPath (Join-Path $gateway $required) -PathType Leaf)) { throw "Missing gateway payload: $required" }
    }
    foreach ($item in @('dist','dist-server','node_modules')) {
        Copy-Item -LiteralPath (Join-Path $gateway $item) -Destination $stageGateway -Recurse
    }
} else {
    foreach ($item in @('src','scripts','public','package.json','package-lock.json','index.html','update.html','workbench.html','tsconfig.json','tsconfig.server.json','tsconfig.client.json','vite.config.ts')) {
        Copy-Item -LiteralPath (Join-Path $gateway $item) -Destination $compile -Recurse
    }
    Push-Location -LiteralPath $compile
    try {
        & npm.cmd ci --no-audit --no-fund
        if ($LASTEXITCODE -ne 0) { throw 'Gateway build dependencies failed to install.' }
        & npm.cmd run build
        if ($LASTEXITCODE -ne 0) { throw 'Gateway build failed.' }
    } finally { Pop-Location }
    foreach ($item in @('dist','dist-server')) {
        Copy-Item -LiteralPath (Join-Path $compile $item) -Destination $stageGateway -Recurse
    }
}

# Optional offline Flutter Web desktop-ui clean build when Flutter SDK is supplied/available.
$desktopUiSource = Join-Path $workspace 'desktop-ui'
$desktopUiPubspec = Join-Path $desktopUiSource 'pubspec.yaml'
$flutterExe = $null
if ($FlutterSdk) {
    $resolvedFlutter = (Resolve-Path -LiteralPath $FlutterSdk).Path
    $flutterCandidate = if (Test-Path -LiteralPath (Join-Path $resolvedFlutter 'bin\flutter.bat') -PathType Leaf) {
        Join-Path $resolvedFlutter 'bin\flutter.bat'
    } elseif (Test-Path -LiteralPath (Join-Path $resolvedFlutter 'flutter.bat') -PathType Leaf) {
        Join-Path $resolvedFlutter 'flutter.bat'
    } elseif (Test-Path -LiteralPath $resolvedFlutter -PathType Leaf) {
        $resolvedFlutter
    } else { $null }
    if (-not $flutterCandidate) { throw "Missing Flutter executable under -FlutterSdk: $FlutterSdk" }
    $flutterExe = $flutterCandidate
} elseif (-not $GatewayPayload) {
    foreach ($envSdk in @($env:AGENTRELAY_FLUTTER_SDK, $env:FLUTTER_ROOT)) {
        if ([string]::IsNullOrWhiteSpace($envSdk)) { continue }
        $cand = Join-Path $envSdk 'bin\flutter.bat'
        if (Test-Path -LiteralPath $cand -PathType Leaf) { $flutterExe = $cand; break }
    }
    if (-not $flutterExe) {
        $cmd = Get-Command flutter.bat -ErrorAction SilentlyContinue
        if (-not $cmd) { $cmd = Get-Command flutter -ErrorAction SilentlyContinue }
        if ($cmd) { $flutterExe = $cmd.Source }
    }
}

if ($flutterExe -and (Test-Path -LiteralPath $desktopUiPubspec -PathType Leaf)) {
    $desktopUiCompile = Join-Path $jobRoot 'desktop-ui-compile'
    New-Item -ItemType Directory -Path $desktopUiCompile -Force | Out-Null
    foreach ($uiItem in @('lib','web','assets','pubspec.yaml','pubspec.lock','analysis_options.yaml','LICENSE','THIRD_PARTY_NOTICES.md','UPSTREAM-ATTRIBUTION.md')) {
        $srcItem = Join-Path $desktopUiSource $uiItem
        if (Test-Path -LiteralPath $srcItem) {
            Copy-Item -LiteralPath $srcItem -Destination $desktopUiCompile -Recurse
        }
    }
    Push-Location -LiteralPath $desktopUiCompile
    try {
        & $flutterExe build web --release --base-href /desktop-ui/ --no-web-resources-cdn
        if ($LASTEXITCODE -ne 0) { throw 'Flutter desktop-ui web build failed.' }
    } finally { Pop-Location }
    $builtDesktopUi = Join-Path $desktopUiCompile 'build\web'
    if (-not (Test-Path -LiteralPath (Join-Path $builtDesktopUi 'index.html') -PathType Leaf)) {
        throw 'Missing built Flutter desktop-ui output: build\web\index.html'
    }
    $stageDesktopUi = Join-Path $stageGateway 'dist\client\desktop-ui'
    if (Test-Path -LiteralPath $stageDesktopUi) { Remove-Item -LiteralPath $stageDesktopUi -Recurse -Force }
    Copy-Item -LiteralPath $builtDesktopUi -Destination $stageDesktopUi -Recurse
}

$stagedPrimaryUi = Join-Path $stageGateway 'dist\client\desktop-ui\index.html'
$stagedLegacyUi = Join-Path $stageGateway 'dist\client\workbench.html'
if (-not (Test-Path -LiteralPath $stagedPrimaryUi -PathType Leaf) -and -not (Test-Path -LiteralPath $stagedLegacyUi -PathType Leaf)) {
    throw 'Missing built desktop workbench payload: expected dist\client\desktop-ui\index.html or dist\client\workbench.html'
}
foreach ($item in @('package.json','package-lock.json','LICENSE','THIRD_PARTY_NOTICES.md')) {
    Copy-Item -LiteralPath (Join-Path $gateway $item) -Destination $stageGateway -Recurse
}
foreach ($script in @('prepare-terminal.mjs','rotating-log.mjs','terminal-job-windows.ps1')) {
    Copy-Item -LiteralPath (Join-Path $gateway ('scripts\' + $script)) -Destination $stageScripts
}
Copy-Item -LiteralPath $node,$license -Destination $stageNode
if ($wslNode) {
    $stageWsl = Join-Path $stageNode 'wsl'
    New-Item -ItemType Directory -Path $stageWsl -Force | Out-Null
    Copy-Item -LiteralPath $wslNode,$wslLicense -Destination $stageWsl
}
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'managed-gateway.mjs') -Destination $stage
Copy-Item -LiteralPath $webview2.CoreDll -Destination (Join-Path $stage 'Microsoft.Web.WebView2.Core.dll')
Copy-Item -LiteralPath $webview2.WinFormsDll -Destination (Join-Path $stage 'Microsoft.Web.WebView2.WinForms.dll')
Copy-Item -LiteralPath $webview2.LoaderDll -Destination (Join-Path $stage 'WebView2Loader.dll')
Copy-Item -LiteralPath $webview2.LicenseFile -Destination (Join-Path $stage 'WebView2-LICENSE.txt')
Copy-Item -LiteralPath $webview2.NoticeFile -Destination (Join-Path $stage 'WebView2-NOTICE.txt')
$desktopUiLicense = Join-Path $desktopUiSource 'LICENSE'
$desktopUiAttribution = Join-Path $desktopUiSource 'UPSTREAM-ATTRIBUTION.md'
$desktopUiNotices = Join-Path $desktopUiSource 'THIRD_PARTY_NOTICES.md'
$desktopUiFontOfl = Join-Path $desktopUiSource 'assets\fonts\OFL.txt'
if (Test-Path -LiteralPath $desktopUiLicense -PathType Leaf) {
    Copy-Item -LiteralPath $desktopUiLicense -Destination (Join-Path $stage 'DESKTOP-UI-AGPL-3.0-LICENSE.txt')
}
if (Test-Path -LiteralPath $desktopUiAttribution -PathType Leaf) {
    Copy-Item -LiteralPath $desktopUiAttribution -Destination (Join-Path $stage 'UPSTREAM-ATTRIBUTION.md')
}
if (Test-Path -LiteralPath $desktopUiNotices -PathType Leaf) {
    Copy-Item -LiteralPath $desktopUiNotices -Destination (Join-Path $stage 'DESKTOP-UI-THIRD-PARTY-NOTICES.md')
}
if (Test-Path -LiteralPath $desktopUiFontOfl -PathType Leaf) {
    Copy-Item -LiteralPath $desktopUiFontOfl -Destination (Join-Path $stage 'NOTOSANSSC-OFL-LICENSE.txt')
    $stageDesktopUiDir = Join-Path $stageGateway 'dist\client\desktop-ui'
    if (Test-Path -LiteralPath $stageDesktopUiDir -PathType Container) {
        $stageFontDir = Join-Path $stageDesktopUiDir 'assets\fonts'
        New-Item -ItemType Directory -Path $stageFontDir -Force | Out-Null
        Copy-Item -LiteralPath $desktopUiFontOfl -Destination (Join-Path $stageFontDir 'OFL.txt') -Force
    }
}
$bridgePayload = Join-Path $stage 'tools\antigravity'
$windowsPayload = Join-Path $stage 'tools\windows'
$claudePayload = Join-Path $stage 'tools\claude'
New-Item -ItemType Directory -Path $bridgePayload,$windowsPayload,$claudePayload -Force | Out-Null
foreach ($entry in @('bridge.mjs','catalog.mjs','native-metadata.mjs','conversation-service.mjs','desktop-controls.mjs','native-interactions.mjs',
    'native-models.mjs','native-queue.mjs','loopback-fetch.mjs','bridge-lock.mjs','MULTIGRAVITY-LICENSE.txt','windows-setup.ps1','README.md')) {
    Copy-Item -LiteralPath (Join-Path $workspace ("tools\antigravity\" + $entry)) -Destination $bridgePayload
}
foreach ($entry in @('AgentRelayUpdate.ps1','CodexDesktop.ps1','CodexDesktopTasks.mjs','RelayCheck.mjs','Protect-GatewayData.ps1')) {
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot $entry) -Destination $windowsPayload
}
foreach ($entry in @('configure.mjs','check-wsl.mjs','README.md','desktop-presence.mjs',
    'desktop-control.mjs','desktop-control-hook.py','desktop-loopback-peer.py')) {
    Copy-Item -LiteralPath (Join-Path $workspace ("tools\claude\" + $entry)) -Destination $claudePayload
}

if (-not $GatewayPayload) {
    Push-Location -LiteralPath $stageGateway
    try {
        & npm.cmd ci --omit=dev --no-audit --no-fund
        if ($LASTEXITCODE -ne 0) { throw 'Gateway runtime dependencies failed to install.' }
    } finally { Pop-Location }
}

$program = Join-Path $stage 'DeskDuo.exe'
$versionSource = Join-Path $compile 'WindowsVersion.cs'
[IO.File]::WriteAllText($versionSource, @"
using System.Reflection;
[assembly: AssemblyTitle("AgentRelay")]
[assembly: AssemblyProduct("AgentRelay")]
[assembly: AssemblyVersion("$version.0")]
[assembly: AssemblyFileVersion("$version.0")]
[assembly: AssemblyInformationalVersion("$version")]
"@)
$compilerArgs = @(
    '/nologo', '/codepage:65001', '/target:winexe', '/platform:x64', "/out:$program"
    "/win32icon:$brandIcon"
    "/reference:$(Join-Path $framework 'System.Windows.Forms.dll')"
    "/reference:$(Join-Path $framework 'System.Drawing.dll')"
    "/reference:$(Join-Path $framework 'System.Web.Extensions.dll')"
    "/reference:$($webview2.CoreDll)"
    "/reference:$($webview2.WinFormsDll)"
    (Join-Path $PSScriptRoot 'DeskDuoTray.cs')
    (Join-Path $PSScriptRoot 'DesktopBindings.cs')
    (Join-Path $PSScriptRoot 'DesktopWorkbenchForm.cs')
    (Join-Path $PSScriptRoot 'BridgeEventStorage.cs')
    (Join-Path $PSScriptRoot 'CodexRecoveryTray.cs')
    (Join-Path $PSScriptRoot 'ClaudeConfig.cs')
    (Join-Path $PSScriptRoot 'ClaudeTray.cs')
    (Join-Path $workspace 'tools\antigravity\AntigravityTray.cs')
    (Join-Path $workspace 'tools\antigravity\AutoUpdateTray.cs')
    $versionSource
)
& $compiler @compilerArgs
if ($LASTEXITCODE -ne 0) { throw 'Windows tray compiler failed.' }

$check = Start-Process -FilePath $program -ArgumentList '--check' -WindowStyle Hidden -Wait -PassThru
if ($check.ExitCode -ne 0) { throw 'Tray runtime files failed validation.' }

if ($nsis) {
    $packed = Join-Path $jobRoot 'DeskDuo-installer.exe'
    $env:DESKDUO_WINDOWS_OUT = $packed
    $env:DESKDUO_WINDOWS_STAGE = $stage
    try {
        & $nsis /V2 /INPUTCHARSET UTF8 "/DDESKDUO_VERSION=$version" (Join-Path $PSScriptRoot 'DeskDuo.nsi')
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $packed -PathType Leaf)) {
            throw 'Windows installer compile failed.'
        }
        Move-Item -LiteralPath $packed -Destination $outputPath -Force
        $digest = (Get-FileHash -LiteralPath $outputPath -Algorithm SHA256).Hash.ToLowerInvariant()
        $manifest = $outputPath + '.sha256'
        $temporaryManifest = $manifest + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
        try {
            [IO.File]::WriteAllText($temporaryManifest, ($digest + '  ' + [IO.Path]::GetFileName($outputPath) + "`r`n"), [Text.Encoding]::ASCII)
            Move-Item -LiteralPath $temporaryManifest -Destination $manifest -Force
        } finally {
            if (Test-Path -LiteralPath $temporaryManifest -PathType Leaf) { Remove-Item -LiteralPath $temporaryManifest -Force }
        }
        if (-not $StageOnly) {
            . (Join-Path $PSScriptRoot 'AgentRelayUpdate.ps1')
            Publish-RelayUpdate $outputPath $manifest
        }
        Write-Host "Installer: $outputPath"
        Write-Host "Installer checksum: $manifest"
        if ($KeepStaging) { Write-Host "Staging for verification: $stage" }
    } finally {
        Remove-Item Env:DESKDUO_WINDOWS_OUT, Env:DESKDUO_WINDOWS_STAGE -ErrorAction SilentlyContinue
    }
} else {
    Write-Host "Stage-only build validated (--check exit 0): $stage"
}

} finally {
    if (-not $KeepStaging -and (Test-Path -LiteralPath $jobRoot -PathType Container)) {
        Remove-Item -LiteralPath $jobRoot -Recurse -Force
    }
}
