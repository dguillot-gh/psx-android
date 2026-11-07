# Shared locations, dot-sourced by setup.ps1, build.ps1 and phone.ps1:   . (Join-Path $PSScriptRoot "paths.ps1")
# Everything lives on the USB drive next to this repo, not on the PC's C: drive:
#   <drive>\recomp-backups\tools-cache\jdk-17*        portable Java 17
#   <drive>\recomp-backups\tools-cache\android-sdk    Android SDK, NDK, CMake, adb
#   <drive>\recomp-backups\tools-cache\gradle         Gradle's download cache
#   <drive>\recomp-backups\android-recomp\<game>      ported games and their builds
$DriveRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)   # ...\recomp-backups
$ToolsCache = Join-Path $DriveRoot "tools-cache"
$SdkHome = Join-Path $ToolsCache "android-sdk"
$GradleHome = Join-Path $ToolsCache "gradle"
$DefaultWorkDir = Join-Path $DriveRoot "android-recomp"
# The psxrecomp framework: <root>\framework\psxrecomp on the USB drive; in a clone of the psx-android
# repository (no framework folder beside it) it is the repository's own framework\ submodule.
$RepoRoot = Split-Path -Parent $PSScriptRoot
$FrameworkDir = Join-Path $DriveRoot "framework\psxrecomp"
if (-not (Test-Path (Join-Path $FrameworkDir "runtime\runtime.cmake")) -and
    (Test-Path (Join-Path $RepoRoot "framework\runtime\runtime.cmake"))) { $FrameworkDir = Join-Path $RepoRoot "framework" }
$LlvmMingw = Join-Path $ToolsCache "llvm-mingw"    # portable C++ compiler for the recompiler (build-recompiler.ps1)

function Find-Java {
    $c = @()
    Get-Item (Join-Path $ToolsCache "jdk-17*") -ErrorAction SilentlyContinue | ForEach-Object { $c += Join-Path $_.FullName "bin\java.exe" }
    if ($env:JAVA_HOME) { $c += Join-Path $env:JAVA_HOME "bin\java.exe" }
    foreach ($p in "C:\Program Files\Microsoft\jdk-17*", "C:\Program Files\Microsoft\jdk-21*", "C:\Program Files\Eclipse Adoptium\jdk-17*",
                   "C:\Program Files\Java\jdk-17*", "C:\Program Files\Android\Android Studio\jbr") {
        Get-Item $p -ErrorAction SilentlyContinue | ForEach-Object { $c += Join-Path $_.FullName "bin\java.exe" }
    }
    $c | Where-Object { Test-Path $_ } | Select-Object -First 1
}

# The SDK on the drive wins; an SDK already installed on the PC is used only if the drive has none.
function Find-Sdk {
    @($SdkHome, $env:ANDROID_HOME, $env:ANDROID_SDK_ROOT, (Join-Path $env:LOCALAPPDATA "Android\Sdk")) |
        Where-Object { $_ -and (Test-Path (Join-Path $_ "platform-tools")) } | Select-Object -First 1
}

# Python 3 for the overlay pre-compile tools (standard library only). The portable copy on the
# drive (tools\setup.ps1 installs it) wins; else a real python on PATH (not the Microsoft Store stub).
$PythonHome = Join-Path $ToolsCache "python"
function Find-Python {
    $p = Join-Path $PythonHome "tools\python.exe"
    if (Test-Path $p) { return $p }
    foreach ($n in "python", "python3") {
        $c = Get-Command $n -ErrorAction SilentlyContinue | Where-Object { $_.Source -notmatch 'WindowsApps' } | Select-Object -First 1
        if ($c) { return $c.Source }
    }
    return $null
}

# This PC's copy of the build tools (2026-11-06): tools\build.ps1 copies the SDK, Java, Gradle's cache and
# ccache to <build root>\tools, because starting a program from the USB drive costs ~0.75 s each time
# (clang from the SSD: 7.5 ms). The build root is PSX_BUILD_ROOT or %LOCALAPPDATA%\psx-android\build-root.txt.
# $null when there is none (another PC, or PSX_LOCAL_TOOLS=off): then everything runs from the drive.
function Get-LocalTools {
    if ($env:PSX_LOCAL_TOOLS -eq "off") { return $null }
    $root = $env:PSX_BUILD_ROOT
    $rootFile = Join-Path $env:LOCALAPPDATA "psx-android\build-root.txt"
    if (-not $root -and (Test-Path $rootFile)) { $root = (Get-Content $rootFile -TotalCount 1).Trim() }
    if (-not $root -or $root -eq "off") { return $null }
    $t = Join-Path $root "tools"
    if (Test-Path (Join-Path $t "android-sdk\.psx-copy.txt")) { return $t }
    return $null
}

# The NDK's clang + sysroot that cross-compile overlay code for the phone (same NDK the app uses).
# This PC's copy first (see Get-LocalTools), then the drive's.
$NdkVersion = "28.2.13676358"
function Find-Ndk {
    $local = Get-LocalTools
    $localSdk = if ($local) { Join-Path $local "android-sdk" } else { $null }
    foreach ($sdk in @($localSdk, $SdkHome, $env:ANDROID_HOME, $env:ANDROID_SDK_ROOT, (Join-Path $env:LOCALAPPDATA "Android\Sdk"))) {
        if (-not $sdk) { continue }
        $tc = Join-Path $sdk "ndk\$NdkVersion\toolchains\llvm\prebuilt\windows-x86_64"
        if (Test-Path (Join-Path $tc "bin\clang.exe")) { return $tc }
    }
    return $null
}

function Find-Adb {
    $sdk = Find-Sdk
    if ($sdk -and (Test-Path (Join-Path $sdk "platform-tools\adb.exe"))) { return Join-Path $sdk "platform-tools\adb.exe" }
    $onPath = Get-Command adb -ErrorAction SilentlyContinue
    if ($onPath) { return $onPath.Source }
    return "adb"
}
