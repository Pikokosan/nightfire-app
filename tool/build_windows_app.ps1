param(
    [switch]$Check,
    [switch]$Release,
    # The local toolchain (Flutter, caches). It lives in the firmware repo's
    # tools/ folder, which git ignores.
    [string]$ToolsRoot = $(if ($env:NIGHTFIRE_TOOLS) { $env:NIGHTFIRE_TOOLS } else {
        Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'Nightfire-combined/Nightfire-combined/tools' })
)

# Builds the Windows desktop app. Needs Visual Studio 2022 (or its Build Tools)
# with the "Desktop development with C++" workload, and Windows Developer Mode
# for the plugin symlinks.

$ErrorActionPreference = "Stop"

# See build_android_app.ps1: pass Flutter's stderr through as text so a warning
# does not abort the build under "Stop". Failures come from the exit code.
function Invoke-Flutter {
    $ErrorActionPreference = 'Continue'
    & $Flutter @args 2>&1 | ForEach-Object { "$_" }
}

$AppRoot = Split-Path -Parent $PSScriptRoot
$Flutter = Join-Path $ToolsRoot "flutter/bin/flutter.bat"
if (-not (Test-Path -LiteralPath $Flutter)) {
    throw "Workspace Flutter SDK missing. Install Flutter in $ToolsRoot/flutter or pass -ToolsRoot."
}
$env:PUB_CACHE = Join-Path $ToolsRoot "pub-cache"
$PreviousAppData = $env:APPDATA
$env:APPDATA = Join-Path $ToolsRoot 'flutter-profile'
Push-Location $AppRoot
try {
    Invoke-Flutter --suppress-analytics config --enable-windows-desktop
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
    Invoke-Flutter --suppress-analytics build windows $Mode --no-pub --no-tree-shake-icons
    if ($LASTEXITCODE -ne 0) { throw "Windows build failed. Run 'flutter doctor' to check the Visual Studio C++ workload." }
    $Folder = if ($Release) { 'Release' } else { 'Debug' }
    Write-Output "Built build/windows/x64/runner/$Folder/nightfire_controller.exe"
}
finally {
    $env:APPDATA = $PreviousAppData
    Pop-Location
}
