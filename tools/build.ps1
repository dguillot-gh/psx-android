# Build a ported game's Android APK. Written by hand (not a model task).
#   pwsh -File tools\build.ps1 -GameDir <drive>\recomp-backups\android-recomp\tomba2_recomp [-Play]
# Finds Java 17+ and the Android SDK, checks the NDK/CMake versions the app needs,
# writes android\local.properties if missing, runs Gradle through gradle-wrapper.jar
# (no .bat needed), and copies the APK to <GameDir>\apk\.
param(
    [Parameter(Mandatory = $true)][string]$GameDir,
    [switch]$Play
)
$ErrorActionPreference = "Stop"
$ndkVersion = "28.2.13676358"
$cmakeVersion = "3.22.1"
$android = Join-Path $GameDir "android"
if (-not (Test-Path (Join-Path $android "app\build.gradle"))) { Write-Host "FAIL: no Android app in $android (run port-game.ps1 first)"; exit 1 }

. (Join-Path $PSScriptRoot "paths.ps1")

# --- Java ------------------------------------------------------------------
$java = Find-Java
if (-not $java) { Write-Host "FAIL: no Java found. Run tools\setup.ps1 (go.ps1 does it first)."; exit 1 }
Write-Host "Java: $java"

# --- Android SDK -----------------------------------------------------------
# The first SDK (drive first, then the PC) that has the NDK and CMake versions this app needs.
$sdk = @($SdkHome, $env:ANDROID_HOME, $env:ANDROID_SDK_ROOT, (Join-Path $env:LOCALAPPDATA "Android\Sdk")) |
    Where-Object { $_ -and (Test-Path (Join-Path $_ "ndk\$ndkVersion")) -and (Test-Path (Join-Path $_ "cmake\$cmakeVersion")) } |
    Select-Object -First 1
if (-not $sdk) { Write-Host "FAIL: no Android SDK with NDK $ndkVersion and CMake $cmakeVersion. Run tools\setup.ps1 (go.ps1 does it first)."; exit 1 }
Write-Host "SDK:  $sdk"
# Gradle's download cache goes on the drive, not the PC's user folder.
$env:GRADLE_USER_HOME = $GradleHome

# --- Local copy of the build tools (2026-11-06) -------------------------------
# Starting a program that lives on the USB hard drive costs ~0.75 s each time (measured: clang.exe from
# D: 741 ms per start, the same file copied to the SSD 7.5 ms). A build starts clang ~600 times, and
# Ninja starts them one after another, so a first build spent most of its time just starting compilers
# (one compile every 0.74 s on a 16-core PC), and the ~200 configure checks start clang/ninja ~3 times
# each. So, on a PC with a fast build folder (PSX_BUILD_ROOT, below), the SDK (NDK, CMake, Ninja),
# Java, Gradle's cache and ccache are copied once to <PSX_BUILD_ROOT>\tools (~4.5 GB) and the build runs
# them from there. A copy is refreshed when the drive's version list changes (a new NDK, JDK...).
#   PSX_LOCAL_TOOLS=off   run everything from the drive, as before
$rootFile = Join-Path $env:LOCALAPPDATA "psx-android\build-root.txt"
if (-not $env:PSX_BUILD_ROOT -and (Test-Path $rootFile)) {
    $line = (Get-Content $rootFile -TotalCount 1)
    if ($line) { $env:PSX_BUILD_ROOT = $line.Trim() }
}
$localTools = $null
if ($env:PSX_BUILD_ROOT -and $env:PSX_BUILD_ROOT -ne "off" -and $env:PSX_LOCAL_TOOLS -ne "off") {
    $localTools = Join-Path $env:PSX_BUILD_ROOT "tools"
    # Mirror $src into $dst unless $dst already holds a copy of the same version list (folder names two
    # levels down, e.g. ndk\28.2.13676358). Returns $dst, or $src if the copy failed.
    function Copy-Tool($src, $dst, [switch]$Keep) {
        $names = @(Get-ChildItem $src -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            $n = $_.Name; $n; Get-ChildItem $_.FullName -Directory -ErrorAction SilentlyContinue | ForEach-Object { "$n\$($_.Name)" } }) -join ";"
        $marker = Join-Path $dst ".psx-copy.txt"
        if ((Test-Path $marker) -and (Get-Content $marker -Raw).Trim() -eq "$src|$names") { return $dst }
        Write-Host "Local tools: copying $src to $dst (once per version)..."
        $copyStart = Get-Date
        # /MIR for the SDK and Java (exact copies); Gradle's cache is only added to (it also downloads into it).
        $mode = @("/MIR")
        if ($Keep) { $mode = @("/E", "/XD", (Join-Path $src "daemon"), (Join-Path $src ".tmp")) }
        robocopy $src $dst @mode /MT:16 /R:2 /W:2 /NFL /NDL /NJH /NJS | Out-Null
        if ($LASTEXITCODE -ge 8) { Write-Host "NOTE: copying $src failed (robocopy $LASTEXITCODE); using the drive's copy"; return $src }
        Set-Content -Path $marker -Value "$src|$names" -Encoding utf8NoBOM
        Write-Host ("Local tools: copied in {0:N0} s" -f ((Get-Date) - $copyStart).TotalSeconds)
        return $dst
    }
    $sdk = Copy-Tool $sdk (Join-Path $localTools "android-sdk")
    $jdkHome = Split-Path -Parent (Split-Path -Parent $java)
    $jdkLocal = Copy-Tool $jdkHome (Join-Path $localTools ("jdk\" + (Split-Path -Leaf $jdkHome)))
    $java = Join-Path $jdkLocal "bin\java.exe"
    $env:GRADLE_USER_HOME = Copy-Tool $GradleHome (Join-Path $localTools "gradle") -Keep
    if (Test-Path (Join-Path $ToolsCache "ccache")) { $null = Copy-Tool (Join-Path $ToolsCache "ccache") (Join-Path $localTools "ccache") }
    Write-Host "Local tools: $localTools (PSX_LOCAL_TOOLS=off to use the drive's)"
}

# --- local.properties --------------------------------------------------------
$props = Join-Path $android "local.properties"
$sdkLine = "sdk.dir=" + $sdk.Replace("\", "/")
if (-not (Test-Path $props) -or -not (Select-String -Path $props -SimpleMatch $sdkLine -Quiet)) {
    Set-Content -Path $props -Value $sdkLine -Encoding utf8NoBOM
    Write-Host "Wrote $props"
}

# --- Per-game BIOS -------------------------------------------------------------
# Every app bundles the free OpenBIOS. A game that needs Sony's BIOS names it in <GameDir>\android-bios.txt
# (one line, a file in framework\psxrecomp\bios\, e.g. SCPH1001.BIN): it is copied into this app and
# written into its game.toml.in, so the app passes it to the engine. Mizzurna Falls' fan translation
# keeps its own code in low RAM that OpenBIOS uses: fail-fast at 0x8000C000 (2026-10-09).
# Such an APK contains Sony's BIOS: for your own phone only, not for sharing.
$assets = Join-Path $android "app\src\main\assets"
$tomlIn = Join-Path $assets "game.toml.in"
$biosWant = Join-Path $GameDir "android-bios.txt"
# A game set up before its marker existed: the build PC's update (ci-build.ps1) refreshes recomps\<name>, not
# the work folder, so look there too.
if (-not (Test-Path $biosWant)) { $biosWant = Join-Path $DriveRoot ("recomps\" + (Split-Path $GameDir -Leaf) + "\android-bios.txt") }
$biosName = if (Test-Path $biosWant) { (Get-Content $biosWant -TotalCount 1).Trim() } else { "" }
Get-ChildItem (Join-Path $assets "bios") -File -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -notin "openbios.bin", "OpenBIOS.LICENSE", $biosName } | Remove-Item -Force
if ($biosName) {
    $src = Join-Path $FrameworkDir "bios\$biosName"
    if (-not (Test-Path $src)) { Write-Host "FAIL: this game needs $biosName (android-bios.txt), but $src is missing. It is not on GitHub (Sony's copyright): copy your own $biosName into that folder."; exit 1 }
    New-Item -ItemType Directory -Force (Join-Path $assets "bios") | Out-Null
    Copy-Item $src (Join-Path $assets "bios\$biosName") -Force
    Write-Host "BIOS: $biosName (from android-bios.txt)"
}
if (Test-Path $tomlIn) {
    $want = if ($biosName) { "bios/$biosName" } else { "bios/openbios.bin" }
    $t = Get-Content $tomlIn -Raw
    $n = [regex]::Replace($t, '(?m)^path = "bios/[^"]*"', "path = `"$want`"")
    if ($n -ne $t) { Set-Content -Path $tomlIn -Value $n -NoNewline -Encoding utf8NoBOM }
}

# --- Save sync provider -------------------------------------------------------
# The Recomp Launcher copies saves between phones through SaveSyncProvider (framework runtime\android).
# A game's manifest is copied from the template once, when it is ported, so games ported before the
# provider existed get its entry here. Only when this game's framework copy has the class.
$manifestPath = Join-Path $android "app\src\main\AndroidManifest.xml"
$providerJava = Join-Path $GameDir "psxrecomp\runtime\android\java\com\psxrecomp\android\SaveSyncProvider.java"
if ((-not (Test-Path $providerJava)) -and (Test-Path $manifestPath)) {
    # The other way round (a framework copy without the class): drop the entry, or the app would crash on start.
    $m = Get-Content $manifestPath -Raw
    $n = [regex]::Replace($m, '\s*<provider android:name="com\.psxrecomp\.android\.SaveSyncProvider"[^>]*/>', '')
    if ($n -ne $m) { Set-Content -Path $manifestPath -Value $n -NoNewline -Encoding utf8NoBOM; Write-Host "Removed the save sync provider (not in this framework copy)" }
} elseif (Test-Path $manifestPath) {
    $m = Get-Content $manifestPath -Raw
    $at = $m.LastIndexOf("</application>")
    if ($m -notmatch 'SaveSyncProvider' -and $at -gt 0) {
        $nl = if ($m.Contains("`r`n")) { "`r`n" } else { "`n" }   # keep the file's own line endings
        $entry = '    <provider android:name="com.psxrecomp.android.SaveSyncProvider"' + $nl +
                 '            android:authorities="${applicationId}.savesync"' + $nl +
                 '            android:exported="true" />' + $nl + "    "
        Set-Content -Path $manifestPath -Value $m.Insert($at, $entry) -NoNewline -Encoding utf8NoBOM
        Write-Host "Added the save sync provider to $manifestPath"
    }
}

# --- Gradle ------------------------------------------------------------------
$wrapper = Join-Path $android "gradle\wrapper\gradle-wrapper.jar"
# --no-daemon: no Gradle process stays running afterwards with files open on the USB drive.
# Push-Location is not needed: the job below starts in the android folder itself.
$gradleArgs = @("-classpath", $wrapper, "org.gradle.wrapper.GradleWrapperMain", "--no-daemon", ":app:assembleDebug")
if ($Play) { $gradleArgs += "-PpsxPlayBuild" }
# Every build gets its own version (2026-11-04): before this every APK said versionCode 1 / "0.1.0", so
# neither Android nor Recomp Launcher could tell builds apart. The code is the build time, (year-2020)MMddHHmm
# (611041920 = 2026-11-04 19:20), so it always goes up; the name is the app's own versionName plus that time.
# tools\version.init.gradle applies them, so no game's build.gradle needs editing.
$stampTime = Get-Date
$versionCode = ($stampTime.Year - 2020) * 100000000 + [int]$stampTime.ToString("MMddHHmm")
$baseVersion = "0.1"
$gradleFile = Get-Content (Join-Path $android "app\build.gradle") -Raw
if ($gradleFile -match 'versionName\s+"([^"]+)"') { $baseVersion = $Matches[1] }
$versionName = $baseVersion + " (" + $stampTime.ToString("yyyy-MM-dd HH:mm") + ")"
$gradleArgs += @("-I", (Join-Path $PSScriptRoot "version.init.gradle"), "-PpsxVersionCode=$versionCode", "-PpsxVersionName=$versionName")
Write-Host "Version: $versionName (code $versionCode)"
# Fast local build folder (2026-11-06). With PSX_BUILD_ROOT set (a folder on this PC's own SSD), the
# object files, Gradle output and the linker's ThinLTO cache go there instead of the work folder: on a
# USB hard drive writing thousands of object files is the slow part. The sources stay on the drive.
# Unset: everything builds inside the work folder, as before.
$outRoot = ""
# Per-PC default: %LOCALAPPDATA%\psx-android\build-root.txt (one line, a folder on this PC's SSD). It lives on
# the PC, not the drive, so another PC (with no such file) keeps building inside the work folder.
$rootFile = Join-Path $env:LOCALAPPDATA "psx-android\build-root.txt"
if (-not $env:PSX_BUILD_ROOT -and (Test-Path $rootFile)) {
    $line = (Get-Content $rootFile -TotalCount 1)
    if ($line) { $env:PSX_BUILD_ROOT = $line.Trim() }
}
# PSX_BUILD_ROOT=off: build inside the work folder this once, even with the per-PC file.
if ($env:PSX_BUILD_ROOT -and $env:PSX_BUILD_ROOT -ne "off") {
    $outRoot = Join-Path $env:PSX_BUILD_ROOT (Split-Path $GameDir -Leaf)
    New-Item -ItemType Directory -Force $outRoot | Out-Null
    # Size cap (this is a work PC, 2026-11-06): keep only the most recently built games' folders here
    # (PSX_BUILD_KEEP, default 4, each a few GB); older ones are deleted and simply rebuild from the drive
    # next time. The ThinLTO cache trims itself (tools\thinlto-cache.cmake, 5 GB).
    Set-Content -Path (Join-Path $outRoot "last-build.txt") -Value (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
    $keep = 4
    if ($env:PSX_BUILD_KEEP -match '^\d+$') { $keep = [int]$env:PSX_BUILD_KEEP }
    $stale = @(Get-ChildItem $env:PSX_BUILD_ROOT -Directory | Where-Object { $_.Name -notin "thinlto-cache", "ccache", "tools" } |
               Sort-Object { $m = Join-Path $_.FullName "last-build.txt"; if (Test-Path $m) { (Get-Item $m).LastWriteTime } else { $_.LastWriteTime } } -Descending |
               Select-Object -Skip $keep)
    foreach ($d in $stale) {
        Write-Host "Build folder cap: removing $($d.FullName) (not built recently; it rebuilds from the drive if needed)"
        # src is a junction to the game folder (compiler cache below): remove the link first, by itself.
        $link = Get-Item (Join-Path $d.FullName "src") -ErrorAction SilentlyContinue
        if ($link -and $link.LinkType) { Remove-Item $link.FullName -Force -ErrorAction SilentlyContinue }
        Remove-Item $d.FullName -Recurse -Force -ErrorAction SilentlyContinue
    }
    $ltoCache = Join-Path $env:PSX_BUILD_ROOT "thinlto-cache"
    $ltoInclude = Join-Path $PSScriptRoot "thinlto-cache.cmake"
    $gradleArgs += @("-I", (Join-Path $PSScriptRoot "build-dir.init.gradle"), "-PpsxBuildRoot=$outRoot",
                     "-PpsxThinltoCache=$ltoCache", "-PpsxProjectInclude=$ltoInclude")
    Write-Host "Build output: $outRoot (PSX_BUILD_ROOT; ThinLTO cache $ltoCache)"
}
# One signing key for every PC: Android only installs an update signed with the same key as the
# installed app. setup.ps1 puts the home PC's debug key (the one the installed games were first
# built with) on the drive; sign with it here, whichever PC builds. Without it Gradle uses this
# PC's own debug key, and the phone refuses the update (INSTALL_FAILED_UPDATE_INCOMPATIBLE).
# The GitHub build PC gets the same key from the workflow (a repository secret, written to a temporary
# file and passed as PSX_KEYSTORE); it wins over the drive's copy.
$sharedKey = if ($env:PSX_KEYSTORE) { $env:PSX_KEYSTORE } else { Join-Path $ToolsCache "debug.keystore" }
if (Test-Path $sharedKey) {
    $gradleArgs += @("-Pandroid.injected.signing.store.file=$sharedKey", "-Pandroid.injected.signing.store.password=android",
                     "-Pandroid.injected.signing.key.alias=androiddebugkey", "-Pandroid.injected.signing.key.password=android")
    Write-Host "Signing with the shared key ($sharedKey)"
} else {
    Write-Host "NOTE: no shared signing key on the drive yet (run tools\setup.ps1 on the home PC); using this PC's own key"
}
# SDL3 source: download it ONCE into tools-cache\deps (checked against the framework's pinned SHA-256) and
# point every build at it (PSX_SDL3_SOURCE_DIR, read by the framework's runtime.cmake). Before this, every game
# downloaded SDL itself, and a short internet drop failed the build (Gex 2, 2026-10-07).
$manifest = Join-Path $GameDir "psxrecomp\third_party\deps.manifest"
$sdlLine = if (Test-Path $manifest) { Get-Content $manifest | Where-Object { $_ -match '^SDL3\s' } | Select-Object -First 1 }
if ($sdlLine) {
    $f = $sdlLine -split '\s+'          # name, file, sha256, url
    $deps = Join-Path $ToolsCache "deps"
    $sdlDir = Join-Path $deps ($f[1] -replace '\.tar\.gz$', '')
    if (-not (Test-Path (Join-Path $sdlDir "CMakeLists.txt"))) {
        New-Item -ItemType Directory -Force $deps | Out-Null
        $tgz = Join-Path $deps $f[1]
        for ($try = 1; $try -le 5 -and -not (Test-Path $tgz); $try++) {
            Write-Host "Downloading $($f[1]) once for all builds (try $try)..."
            try { Invoke-WebRequest $f[3] -OutFile $tgz -UseBasicParsing } catch { Remove-Item $tgz -ErrorAction SilentlyContinue; Start-Sleep -Seconds (15 * $try) }
        }
        if ((Test-Path $tgz) -and (Get-FileHash $tgz -Algorithm SHA256).Hash -eq $f[2].ToUpper()) {
            & (Join-Path $env:SystemRoot "System32	ar.exe") -xzf $tgz -C $deps   # Windows tar (Git's tar misreads D: paths)
        } else {
            Remove-Item $tgz -ErrorAction SilentlyContinue
            Write-Host "NOTE: could not get a verified SDL3 copy; the build will try to download it itself"
        }
    }
    # With local tools (above) SDL's source is read from the copy beside them: then every path in a compile
    # command sits under the build root, which keeps the compiler cache's entries the same on every PC.
    if ($localTools -and (Test-Path (Join-Path $sdlDir "CMakeLists.txt"))) { $sdlDir = Copy-Tool $sdlDir (Join-Path $localTools ("deps\" + (Split-Path -Leaf $sdlDir))) }
    if (Test-Path (Join-Path $sdlDir "CMakeLists.txt")) { $env:PSX_SDL3_SOURCE_DIR = $sdlDir; Write-Host "SDL3 from $sdlDir (no download)" }
}
# Compiler cache (2026-11-06). ccache keeps every compiled object (ThinLTO bitcode, exactly what clang
# wrote) keyed by its source, headers and flags; an identical compile later, in this game or ANY other game
# with the same engine, is copied from the cache instead of compiled. So the engine (~180 runtime files
# plus SDL and the other libraries, ~90% of a first build's compile time) is compiled once per engine
# version on this PC, and every other game links those same objects; the per-game ThinLTO link still
# optimises across game code and engine exactly as before. ccache comes from tools-cache\ccache (setup.ps1).
#   PSX_CCACHE=off         build without it (as before)
#   PSX_CCACHE_DIR=<dir>   the cache folder (default <PSX_BUILD_ROOT>\ccache, or ccache's own default)
#   PSX_CCACHE_SIZE=<n>G   its size cap (default 8G; ccache drops the least recently used objects)
# Sharing needs the same compile command in every game, so paths are made relative (ccache base_dir):
# with PSX_BUILD_ROOT the game folder is reached through a junction <build folder>\src, so sources and
# build output sit side by side on the same drive in every game. The junction is only a link: deleting
# the build folder (by the cap above, Explorer, rm -rf) removes the link, never the game folder.
$ccacheStats = $null
$fastArgs = @()
$ccache = $null
if ($env:PSX_CCACHE -ne "off") {
    $ccRoot = if ($localTools -and (Test-Path (Join-Path $localTools "ccache"))) { Join-Path $localTools "ccache" } else { Join-Path $ToolsCache "ccache" }
    $ccache = Get-ChildItem $ccRoot -Filter ccache.exe -Recurse -ErrorAction SilentlyContinue |
        Sort-Object FullName -Descending | Select-Object -First 1 -ExpandProperty FullName
    if (-not $ccache) { $ccache = (Get-Command ccache -ErrorAction SilentlyContinue).Source }
    if (-not $ccache) { Write-Host "NOTE: no ccache (run tools\setup.ps1); building without the compiler cache" }
}
if ($ccache) {
    # Two levels: the main cache on this PC's SSD (<PSX_BUILD_ROOT>\ccache, fast), and a shared copy on the
    # drive (tools-cache\ccache-shared, ccache "remote storage"): ccache looks in the PC's cache first, then
    # on the drive, and stores every new object in both. So a PC the drive is plugged into (the home PC)
    # reuses what this PC compiled: compile commands use only paths relative to the build root (base_dir
    # below), so a key does not depend on the drive letter or the user folder.
    #   PSX_CCACHE_SHARED=off   no drive copy (only this PC's cache)
    $ccDir = $env:PSX_CCACHE_DIR
    if (-not $ccDir -and $outRoot) { $ccDir = Join-Path $env:PSX_BUILD_ROOT "ccache" }
    $ccShared = $null
    if ($env:PSX_CCACHE_SHARED -ne "off") { $ccShared = Join-Path $ToolsCache "ccache-shared"; New-Item -ItemType Directory -Force $ccShared | Out-Null }
    $ccSize = if ($env:PSX_CCACHE_SIZE) { $env:PSX_CCACHE_SIZE } else { "8G" }
    if ($outRoot) {
        $view = Join-Path $outRoot "src"
        $item = Get-Item $view -ErrorAction SilentlyContinue
        if ($item -and ($item.LinkType -ne "Junction" -or $item.Target -ne (Resolve-Path $GameDir).Path)) {
            if ($item.LinkType) { Remove-Item $view -Force } else { Write-Host "FAIL: $view is a real folder, expected a junction; delete it"; exit 1 }
            $item = $null
        }
        if (-not $item) { New-Item -ItemType Junction -Path $view -Target (Resolve-Path $GameDir).Path | Out-Null }
        $baseDir = $env:PSX_BUILD_ROOT
        $fastArgs += "-PpsxSourceView=$view"
    } else {
        $baseDir = Split-Path -Parent (Resolve-Path $GameDir).Path   # the work folder: game folders side by side
    }
    $launcher = @($ccache, "base_dir=$baseDir", "hash_dir=false", "max_size=$ccSize")
    if ($ccDir) { New-Item -ItemType Directory -Force $ccDir | Out-Null; $launcher += "cache_dir=$ccDir" }
    if ($ccShared) { $launcher += "remote_storage=file:///" + $ccShared.Replace("\", "/") }
    $fastArgs += "-PpsxCompilerLauncher=" + ($launcher -join ";")
    if ($ccDir) { $env:CCACHE_DIR = $ccDir }
    $ccacheStats = @(& $ccache --print-stats 2>$null)
    Write-Host "Compiler cache: $ccache ($(if ($ccDir) { $ccDir } else { 'default folder' }), max $ccSize$(if ($ccShared) { "; shared copy $ccShared" }))"
}
# Configure-check results (2026-11-06). The first configure of a build folder runs ~200 small test
# compiles (SDL's "Have symbol ..." checks, pthread, compiler flags), one after another: ~15 of a first
# build's 30 minutes on this PC. Their answers depend only on the NDK, the ABI, the Android API level and
# SDL's version, never on the game, so after a build they are saved in tools-cache\cmake-checks\<key>.cmake
# and handed to the next new build folder's configure (cmake -C), which then skips them. A changed NDK,
# API level, ABI, SDL or deps.manifest gives a new key, so the checks simply run once more.
#   PSX_CMAKE_CHECKS=off   run the checks every time (as before)
$checksFile = $null
if ($env:PSX_CMAKE_CHECKS -ne "off") {
    $gradleText = Get-Content (Join-Path $android "app\build.gradle") -Raw
    $keyText = "v1|ndk $ndkVersion|cmake $cmakeVersion|play $Play|sdl $(if ($env:PSX_SDL3_SOURCE_DIR) { Split-Path -Leaf $env:PSX_SDL3_SOURCE_DIR })|" +
        (([regex]::Matches($gradleText, '(ANDROID_PLATFORM=[^"]+|ANDROID_STL=[^"]+|abiFilters[^\r\n]*)') | ForEach-Object { $_.Value }) -join "|")
    if (Test-Path $manifest) { $keyText += "|deps " + (Get-FileHash $manifest -Algorithm SHA256).Hash }
    $checksDir = Join-Path $ToolsCache "cmake-checks"
    New-Item -ItemType Directory -Force $checksDir | Out-Null
    $keyTmp = Join-Path $checksDir "key.tmp"
    Set-Content -Path $keyTmp -Value $keyText -NoNewline -Encoding utf8NoBOM
    $checksKey = (Get-FileHash $keyTmp -Algorithm SHA256).Hash.Substring(0, 16)
    Remove-Item $keyTmp -Force
    $checksFile = Join-Path $checksDir "$checksKey.cmake"
    if (Test-Path $checksFile) {
        $fastArgs += "-PpsxCmakeChecks=$checksFile"
        Write-Host "Configure checks: reusing $checksFile"
    }
}
if ($fastArgs.Count) { $gradleArgs += @("-I", (Join-Path $PSScriptRoot "fastbuild.init.gradle")) + $fastArgs }
Write-Host "Building (the first build takes 30-60 minutes; later ones are much faster)..."
$log = Join-Path $GameDir "build-android.log"
$progress = Join-Path (Split-Path -Parent $PSScriptRoot) "progress.log"   # go.ps1's log, shown by watch.ps1

# Gradle runs as a background job so this window can print a heartbeat. The longest step
# (compiling the game's C code) prints nothing to the build log for many minutes; the
# heartbeat shows it is still working.
$job = Start-Job -ScriptBlock {
    param($java, $gradleArgs, $log, $dir, $gradleHome)
    Set-Location $dir
    $env:GRADLE_USER_HOME = $gradleHome
    & $java @gradleArgs *> $log
    $LASTEXITCODE
} -ArgumentList $java, $gradleArgs, $log, $android, $GradleHome

$started = Get-Date
while ($job.State -eq "Running") {
    Wait-Job $job -Timeout 60 | Out-Null
    if ($job.State -ne "Running") { break }
    $clang = @(Get-Process clang -ErrorAction SilentlyContinue)
    $what = if ($clang.Count) { "$($clang.Count) clang compiling" } else { "Gradle working (no compiler running right now)" }
    $cxxBase = if ($outRoot) { Join-Path $outRoot "cxx" } else { Join-Path $android "app\.cxx" }
    $ninja = Get-ChildItem (Join-Path $cxxBase "Debug\*\arm64-v8a") -Directory -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($ninja -and (Test-Path (Join-Path $ninja.FullName ".ninja_log")) -and (Test-Path (Join-Path $ninja.FullName "build.ninja"))) {
        $total = (Select-String -Path (Join-Path $ninja.FullName "build.ninja") -Pattern '^build \S+\.o:').Count
        $done = @(Get-Content (Join-Path $ninja.FullName ".ninja_log") | ForEach-Object { ($_ -split "`t")[3] } |
                  Where-Object { $_ -like "*.o" } | Sort-Object -Unique).Count
        if ($done -ge $total -and $clang.Count -eq 0) { $what = "all $total files compiled, linking (can take several minutes)" }
        else { $what += ", $done/$total files compiled" }
    }
    $line = "[{0}] BUILD: still working, {1} min so far: {2}" -f (Get-Date -Format "HH:mm:ss"), [int]((Get-Date) - $started).TotalMinutes, $what
    Write-Host $line
    Add-Content -Path $progress -Value $line
}
$code = Receive-Job $job | Select-Object -Last 1
Remove-Job $job
if ($null -eq $code) { $code = 1 }
if ($code -ne 0) {
    Write-Host "FAIL: Gradle build failed (exit $code). Last lines of $log :"
    Get-Content $log -Tail 25 | ForEach-Object { Write-Host "  $_" }
    exit 1
}
$apk = if ($outRoot) { Join-Path $outRoot "app\outputs\apk\debug\app-debug.apk" } else { Join-Path $android "app\build\outputs\apk\debug\app-debug.apk" }
if (-not (Test-Path $apk)) { Write-Host "FAIL: build said OK but $apk is missing"; exit 1 }
$apkDir = Join-Path $GameDir "apk"
New-Item -ItemType Directory -Force $apkDir | Out-Null
$kind = if ($Play) { "play" } else { "debug" }
$copy = Join-Path $apkDir ("{0}-{1}-{2}.apk" -f (Split-Path $GameDir -Leaf), $kind, (Get-Date -Format "yyyyMMdd-HHmm"))
Copy-Item $apk $copy
# Save this build folder's configure-check results for the next new build folder (see above).
if ($checksFile -and -not (Test-Path $checksFile)) {
    $cxxBase = if ($outRoot) { Join-Path $outRoot "cxx" } else { Join-Path $android "app\.cxx" }
    $cache = Get-ChildItem (Join-Path $cxxBase "Debug\*\*\CMakeCache.txt") -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($cache) {
        $out = @("# Configure-check results saved by tools\build.ps1 (an initial cache for cmake -C)", "# key: $keyText")
        $help = ""
        foreach ($l in (Get-Content $cache.FullName)) {
            if ($l.StartsWith("//")) { $help = $l.Substring(2); continue }
            if ($help -match '^(Have |Test )' -and $l -match '^([A-Za-z0-9_]+):INTERNAL=(.*)$' -and
                $Matches[2] -notmatch '[\[\]]') {
                $out += "set($($Matches[1]) [==[$($Matches[2])]==] CACHE INTERNAL [==[$($help -replace '[\[\]]', '')]==])"
            }
            $help = ""
        }
        if ($out.Count -gt 20) {
            Set-Content -Path "$checksFile.tmp" -Value $out -Encoding utf8NoBOM
            Move-Item "$checksFile.tmp" $checksFile -Force
            Write-Host "Configure checks: saved $($out.Count - 2) results to $checksFile"
        }
    }
}
if ($ccacheStats) {
    # Hits and misses of the whole cache during this build (other builds running at the same time count too).
    $before = @{}; foreach ($l in $ccacheStats) { $p = $l -split "`t"; if ($p.Count -eq 2) { $before[$p[0]] = [long]$p[1] } }
    $after = @{}; foreach ($l in @(& $ccache --print-stats 2>$null)) { $p = $l -split "`t"; if ($p.Count -eq 2) { $after[$p[0]] = [long]$p[1] } }
    $hit = ($after["direct_cache_hit"] + $after["preprocessed_cache_hit"]) - ($before["direct_cache_hit"] + $before["preprocessed_cache_hit"])
    $remote = $after["remote_storage_hit"] - $before["remote_storage_hit"]
    $miss = $after["cache_miss"] - $before["cache_miss"]
    Write-Host "Compiler cache: $hit objects reused ($remote of them from the drive's shared copy), $miss compiled"
}
Write-Host "OK: built $copy"
exit 0
