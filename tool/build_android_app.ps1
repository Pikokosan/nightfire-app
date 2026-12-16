param(
    [string]$JdkPath = $env:JAVA_HOME,
    [switch]$Check,
    # Optimised build. Still signed with the debug key (android/app/build.gradle.kts),
    # so it sideloads and updates a debug install, but cannot go on the Play Store.
    [switch]$Release,
    [ValidateSet('android-arm64', 'android-x64')]
    [string]$TargetPlatform = 'android-arm64',
    # The local toolchain (Flutter, Android SDK, caches). It lives in the
    # firmware repo's tools/ folder, which git ignores.
    [string]$ToolsRoot = $(if ($env:NIGHTFIRE_TOOLS) { $env:NIGHTFIRE_TOOLS } else {
        Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'Nightfire-combined/Nightfire-combined/tools' })
)

$ErrorActionPreference = "Stop"

# Run Flutter with its stderr passed through as plain text. Windows PowerShell
# 5.1 turns a native command's stderr into error records, and under "Stop" the
# first one (Gradle's JDK native-access warning, for example) aborts the build.
# Failures are detected from the exit code instead.
function Invoke-Flutter {
    $ErrorActionPreference = 'Continue'
    & $Flutter @args 2>&1 | ForEach-Object { "$_" }
}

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
    Invoke-Flutter --suppress-analytics pub get --offline
    if ($LASTEXITCODE -ne 0) { throw 'Offline dependency resolution failed. Populate $ToolsRoot/pub-cache first.' }
    if ($Check) {
        Invoke-Flutter --suppress-analytics analyze --no-pub
        if ($LASTEXITCODE -ne 0) { throw "Flutter analysis failed." }
        Invoke-Flutter --suppress-analytics test --no-pub
        if ($LASTEXITCODE -ne 0) { throw "Flutter tests failed." }
    }
    $Mode = if ($Release) { '--release' } else { '--debug' }
    # Flutter can reuse an old cut-down icon font, leaving new buttons blank.
    Invoke-Flutter --suppress-analytics build apk $Mode --no-pub --no-tree-shake-icons --target-platform $TargetPlatform
    if ($LASTEXITCODE -ne 0) { throw "Android APK build failed." }
    $Name = if ($Release) { 'app-release.apk' } else { 'app-debug.apk' }
    Write-Output "Built build/app/outputs/flutter-apk/$Name"
}
finally {
    $env:FLUTTER_WINDOWS = $PreviousWindowsTarget
    $env:APPDATA = $PreviousAppData
    Pop-Location
}
