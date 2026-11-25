param(
    [string]$JdkPath = $env:JAVA_HOME,
    [switch]$Check,
    [ValidateSet('android-arm64', 'android-x64')]
    [string]$TargetPlatform = 'android-arm64',
    # The local toolchain (Flutter, Android SDK, caches). It lives in the
    # firmware repo's tools/ folder, which git ignores.
    [string]$ToolsRoot = $(if ($env:NIGHTFIRE_TOOLS) { $env:NIGHTFIRE_TOOLS } else {
        Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'Nightfire-combined/Nightfire-combined/tools' })
)

$ErrorActionPreference = "Stop"
$AppRoot = Split-Path -Parent $PSScriptRoot
$Flutter = Join-Path $ToolsRoot "flutter/bin/flutter.bat"
$Sdk = Join-Path $ToolsRoot "android-sdk"
if (-not (Test-Path -LiteralPath $Flutter)) {
    throw "Workspace Flutter SDK missing. Install Flutter in $ToolsRoot/flutter or pass -ToolsRoot."
}
if (-not (Test-Path -LiteralPath $Sdk)) {
    throw "Workspace Android SDK missing. Install the SDK in $ToolsRoot/android-sdk or pass -ToolsRoot."
}
if (-not $JdkPath) {
    throw "Supply -JdkPath or set JAVA_HOME to a compatible JDK."
}
$env:JAVA_HOME = $JdkPath
$env:ANDROID_HOME = $Sdk
$env:ANDROID_SDK_ROOT = $Sdk
$env:PUB_CACHE = Join-Path $ToolsRoot "pub-cache"
$env:GRADLE_USER_HOME = Join-Path $ToolsRoot "gradle-cache"
$PreviousAppData = $env:APPDATA
$env:APPDATA = Join-Path $ToolsRoot 'flutter-profile'
$PreviousWindowsTarget = $env:FLUTTER_WINDOWS
# Android builds do not need desktop plugin symlinks or Windows Developer Mode.
$env:FLUTTER_WINDOWS = 'false'
Push-Location $AppRoot
try {
    & $Flutter --suppress-analytics pub get --offline
    if ($LASTEXITCODE -ne 0) { throw 'Offline dependency resolution failed. Populate $ToolsRoot/pub-cache first.' }
    if ($Check) {
        & $Flutter --suppress-analytics analyze --no-pub
        if ($LASTEXITCODE -ne 0) { throw "Flutter analysis failed." }
        & $Flutter --suppress-analytics test --no-pub
        if ($LASTEXITCODE -ne 0) { throw "Flutter tests failed." }
    }
    & $Flutter --suppress-analytics build apk --debug --no-pub --target-platform $TargetPlatform
    if ($LASTEXITCODE -ne 0) { throw "Android APK build failed." }
}
finally {
    $env:FLUTTER_WINDOWS = $PreviousWindowsTarget
    $env:APPDATA = $PreviousAppData
    Pop-Location
}
