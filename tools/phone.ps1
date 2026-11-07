# adb steps for one game app on the phone, with save backups built in. Hand-written.
#   pwsh -File tools\phone.ps1 -Action connect
#   pwsh -File tools\phone.ps1 -Action backup-saves -Package com.psxrecomp.tomba2
#   pwsh -File tools\phone.ps1 -Action install -Package com.psxrecomp.tomba2 -Apk <path>   (backs up saves first)
#   pwsh -File tools\phone.ps1 -Action launch -Package com.psxrecomp.tomba2
#   pwsh -File tools\phone.ps1 -Action push-disc -Folder <drive>\recomp-backups\android-recomp\tomba2_recomp\disc -Name tomba2_recomp
#   pwsh -File tools\phone.ps1 -Action pull-captures -Package com.psxrecomp.tomba2 -To <file>
#       the overlay code the game saved while playing (files/overlay_captures.json); read-only
#   pwsh -File tools\phone.ps1 -Action play-test -Package com.psxrecomp.tomba2 -OutDir <folder> [-Seconds 90]
#       opens the game, presses Play, then records frame rate, screenshots and the game's log
#   pwsh -File tools\phone.ps1 -Action import-card -Package com.psxrecomp.ff7 -Card <file.mcd> [-Slot 1] [-Overwrite]
#       puts a memory card image (e.g. from DuckStation) into the app; never replaces one without -Overwrite
# -DryRun prints the adb commands ("ADB: ...") without running anything.
param([string]$Action, [string]$Package, [string]$Apk, [string]$Folder, [string]$Name, [string]$To,
      [string]$OutDir = (Join-Path (Split-Path -Parent $PSScriptRoot) "saves-backup"),
      [int]$Seconds = 90, [string]$Card = "", [int]$Slot = 1, [switch]$Overwrite,
      [string]$Adb = "", [switch]$DryRun)

# adb: the given path, else the SDK's platform-tools (drive first), else PATH.
. (Join-Path $PSScriptRoot "paths.ps1")
if (-not $Adb) { $Adb = Find-Adb }
# Start adb's background server DETACHED. Started by an ordinary adb call, it inherits that call's
# output pipe; a caller reading the pipe (speed.ps1's `pwsh ... | Out-Host`) then waits forever for it
# to close (2026-10-07: Parasite Eve's pre-compile sat 45 min after "play captures saved").
if (-not $DryRun -and $Adb -and -not (Get-Process adb -ErrorAction SilentlyContinue)) {
    Start-Process -FilePath $Adb -ArgumentList "start-server" -WindowStyle Hidden
    Start-Sleep -Seconds 3
}
$CardSize = 131072   # a PS1 memory card image is exactly 128 KB

function Invoke-Adb([string[]]$a, [string]$To) {
    $line = "ADB: " + ($a -join " ")
    if ($To) { $line += " > $To" }
    Write-Host $line
    if ($DryRun) { return }
    if ($To) {
        # adb writes the file itself: raw bytes, never re-encoded by PowerShell.
        $p = Start-Process -FilePath $Adb -ArgumentList $a -RedirectStandardOutput $To -NoNewWindow -Wait -PassThru
        $global:LASTEXITCODE = $p.ExitCode
    } else { & $Adb @a }
}

function Backup {
    if (-not $Package) { Write-Host "FAIL: -Package needed"; exit 1 }
    $dir = Join-Path (Join-Path $OutDir $Package) (Get-Date -Format "yyyyMMdd-HHmmss")
    if (-not $DryRun) {
        $installed = @(& $Adb shell pm path $Package 2>$null) -match '^package:'
        if (-not $installed) { Write-Host "$Package is not on the phone yet: nothing to back up."; return }
    }
    foreach ($c in "card1.mcd", "card2.mcd") {
        if (-not $DryRun) {
            & $Adb shell run-as $Package ls "files/$c" *> $null
            if ($LASTEXITCODE -ne 0) { Write-Host "$c : none on the phone yet"; continue }
            New-Item -ItemType Directory -Force $dir | Out-Null
        }
        $t = Join-Path $dir $c
        Invoke-Adb @("exec-out", "run-as", $Package, "cat", "files/$c") $t
        if (-not $DryRun) {
            $n = (Get-Item $t).Length
            if ($n -ne $CardSize) { Write-Host "FAIL: $c backup is $n bytes, expected $CardSize. Nothing was installed."; exit 1 }
            Write-Host "$c : backed up to $t"
        }
    }
}

function Connect {
    $ready = @(& $Adb devices) | Where-Object { $_ -match "`tdevice$" }
    if ($ready) { Write-Host "Phone connected: $($ready[0])"; return $true }
    # Wireless debugging: a phone paired once shows up in mDNS; connect to it.
    $found = @(& $Adb mdns services) | Where-Object { $_ -match '_adb-tls-connect' }
    foreach ($s in $found) {
        if ($s -match '(\d+\.\d+\.\d+\.\d+:\d+)') { & $Adb connect $Matches[1] | Out-Host }
    }
    $ready = @(& $Adb devices) | Where-Object { $_ -match "`tdevice$" }
    if ($ready) { Write-Host "Phone connected: $($ready[0])"; return $true }
    Write-Host "No phone connected. Turn on Wireless debugging (pair once with: adb pair <ip:port>), or plug in USB."
    return $false
}

switch ($Action) {
    "devices" { Invoke-Adb @("devices") }
    "connect" { if ($DryRun) { Invoke-Adb @("devices") } elseif (-not (Connect)) { exit 1 } }
    "backup-saves" { Backup }
    "install" {
        if (-not $Apk -or -not (Test-Path $Apk)) { Write-Host "FAIL: apk not found"; exit 1 }
        if (-not $Package) { Write-Host "FAIL: -Package needed"; exit 1 }
        Backup
        # -d: builds carry their build time as versionCode (build.ps1), so going back to an older APK is a
        # "downgrade"; allowed for these debuggable builds, and the app data (saves) stays.
        Invoke-Adb @("install", "-r", "-d", $Apk)
        if (-not $DryRun -and $LASTEXITCODE -ne 0) { Write-Host "FAIL: adb install failed"; exit 1 }
    }
    "push-disc" {
        # Copy a game's disc images to the phone's Download\<Name> folder, where the app's
        # "Select game file" picker can find them. Files already there at the same size are skipped.
        if (-not $Folder -or -not (Test-Path $Folder)) { Write-Host "FAIL: -Folder (the game's disc folder) not found"; exit 1 }
        if (-not $Name) { Write-Host "FAIL: -Name needed (folder name to use on the phone)"; exit 1 }
        $remote = "/sdcard/Download/$Name"
        Invoke-Adb @("shell", "mkdir", "-p", $remote)
        Get-ChildItem $Folder -File | Where-Object { $_.Extension -in ".cue", ".bin", ".img", ".iso", ".chd" } | ForEach-Object {
            $dest = "$remote/$($_.Name)"
            if (-not $DryRun) {
                $have = (& $Adb shell stat -c %s "`"$dest`"" 2>$null) -join ""
                if ($have.Trim() -eq "$($_.Length)") { Write-Host "$($_.Name) : already on the phone"; return }
            }
            Invoke-Adb @("push", $_.FullName, $dest)
            if (-not $DryRun -and $LASTEXITCODE -ne 0) { Write-Host "FAIL: pushing $($_.Name)"; exit 1 }
        }
    }
    "launch" {
        if (-not $Package) { Write-Host "FAIL: -Package needed"; exit 1 }
        Invoke-Adb @("shell", "monkey", "-p", $Package, "-c", "android.intent.category.LAUNCHER", "1")
    }
    "home" { Invoke-Adb @("shell", "input", "keyevent", "KEYCODE_HOME") }
    "import-card" {
        # Put a PS1 memory card image (e.g. DuckStation's <game>_1.mcd, same 128 KB format) into the app as
        # card<Slot>.mcd. Never replaces an existing card: exit 2 if the phone already has one (a person
        # decides that, with -Overwrite, which backs the old card up first). Verified byte-for-byte.
        if (-not $Package -or -not $Card) { Write-Host "FAIL: -Package and -Card (the .mcd file) needed"; exit 1 }
        if (-not (Test-Path -LiteralPath $Card) -or (Get-Item -LiteralPath $Card).Length -ne $CardSize) {
            Write-Host "FAIL: $Card is not a 128 KB memory card image"; exit 1 }
        if ($Slot -ne 1 -and $Slot -ne 2) { Write-Host "FAIL: -Slot is 1 or 2"; exit 1 }
        $slot = $Slot
        $dest = "files/card$slot.mcd"
        & $Adb shell run-as $Package ls $dest *> $null
        if ($LASTEXITCODE -eq 0) {
            if (-not $Overwrite) { Write-Host "$Package already has card$slot.mcd: not replaced (rerun with -Overwrite to replace it; it is backed up first)"; exit 2 }
            Backup
        }
        # Via the phone's temp folder, then copied in as the app's own user. (Streaming it in with
        # "adb exec-in run-as ... cat > file" exited 0 but wrote nothing on the Pixel 8, 2026-10-06.)
        & $Adb shell run-as $Package mkdir -p files *> $null
        $tmp = "/data/local/tmp/psx-card.mcd"
        Invoke-Adb @("push", $Card, $tmp)
        $pushed = $LASTEXITCODE
        & $Adb shell chmod 644 $tmp
        Invoke-Adb @("shell", "run-as", $Package, "cp", $tmp, $dest)
        & $Adb shell run-as $Package chmod 771 files
        & $Adb shell run-as $Package chmod 600 $dest
        & $Adb shell rm $tmp *> $null
        $want = (Get-FileHash -LiteralPath $Card -Algorithm MD5).Hash.ToLower()
        $have = ((& $Adb shell run-as $Package md5sum $dest) -split '\s+')[0]
        if ($pushed -ne 0 -or $have -ne $want) { Write-Host "FAIL: the card on the phone does not match $Card"; exit 1 }
        Write-Host "$Package : memory card imported as card$slot.mcd (checked)"
    }
    "pull-captures" {
        # Read-only: copies the game's own record of code it loaded while playing. Exit 2 = none yet.
        if (-not $Package -or -not $To) { Write-Host "FAIL: -Package and -To needed"; exit 1 }
        & $Adb shell run-as $Package ls files/overlay_captures.json *> $null
        if ($LASTEXITCODE -ne 0) { Write-Host "$Package : no play captures on the phone yet"; exit 2 }
        Invoke-Adb @("exec-out", "run-as", $Package, "cat", "files/overlay_captures.json") $To
        # Older captures live in files/overlay_captures.json.d (one file each); the main file can hold
        # only the latest few. Madden 2002, 2026-11-05: main file 1 capture, history 64 more, and the
        # build had never seen them (the game ran its overlays on the interpreter at 0.31x; 0.54x with them).
        $hist = @(& $Adb shell run-as $Package ls files/overlay_captures.json.d 2>$null |
            ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^[0-9A-Fa-f]+\.json$' })
        if ($hist.Count) {
            $tmp = $To + ".history"
            New-Item -ItemType Directory -Force $tmp | Out-Null
            $files = @()
            foreach ($h in $hist) {
                $f = Join-Path $tmp $h
                Invoke-Adb @("exec-out", "run-as", $Package, "cat", "files/overlay_captures.json.d/$h") $f | Out-Null
                if ((Test-Path $f) -and (Get-Item $f).Length -gt 0) { $files += $f }
            }
            # Merged 40 files at a time (2026-11-06): all of them on one command line failed past ~100 files
            # ("filename or extension is too long"), silently, and the copies were then deleted, so Madden
            # 2002 (274 history files) lost two-thirds of its recordings. Each batch writes a new file that
            # replaces $To only when captures.py succeeded; on any failure the copies stay in $tmp.
            $py = Find-Python
            $merged = 0
            $failed = $false
            for ($i = 0; $i -lt $files.Count; $i += 40) {
                $last = $i + 39
                if ($last -ge $files.Count) { $last = $files.Count - 1 }
                $batch = @($files[$i..$last])
                $next = $To + ".merging"
                & $py (Join-Path $PSScriptRoot "captures.py") merge --out $next $To @batch | Out-Host
                if ($LASTEXITCODE -ne 0 -or -not (Test-Path $next) -or (Get-Item $next).Length -eq 0) {
                    Write-Host "FAIL: merging history files $($i + 1)-$($i + $batch.Count) of $($files.Count) failed (captures.py exit $LASTEXITCODE). $merged merged into $To; all copies kept in $tmp"
                    Remove-Item $next -Force -ErrorAction SilentlyContinue
                    $failed = $true
                    break
                }
                Move-Item $next $To -Force
                $merged += $batch.Count
            }
            if ($failed) { exit 1 }
            Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
        Write-Host "$Package : play captures saved to $To ($((Get-Item $To).Length) bytes, $($hist.Count) history file(s) merged)"
    }
    "play-test" {
        # Opens the game, presses Play on its start menu, then for -Seconds: frame rate every 10 s
        # (from Android's own frame timing, works on play builds), three screenshots, and the
        # game's log. Exit 2 = no disc picked yet in the app (pick it once on the phone).
        if (-not $Package -or -not $OutDir) { Write-Host "FAIL: -Package and -OutDir needed"; exit 1 }
        New-Item -ItemType Directory -Force $OutDir | Out-Null
        $ui = Join-Path $OutDir "ui.xml"
        function Read-Screen { & $Adb shell uiautomator dump /sdcard/psx-ui.xml *> $null; Invoke-Adb @("exec-out", "cat", "/sdcard/psx-ui.xml") $ui | Out-Null; Get-Content $ui -Raw }
        Invoke-Adb @("shell", "monkey", "-p", $Package, "-c", "android.intent.category.LAUNCHER", "1") | Out-Null
        Start-Sleep -Seconds 5
        $screen = Read-Screen
        if ($screen -match 'No game file selected') { Write-Host "$Package : no disc picked yet in the app. Pick it once on the phone (Select game file)."; exit 2 }
        # Operators only (-match/$Matches, -f): works in constrained PowerShell too.
        if ($screen -notmatch 'text="PLAY"[^>]*bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"') { Write-Host "FAIL: the start menu's PLAY button was not found (see $ui)"; exit 1 }
        $x = [int](([int]$Matches[1] + [int]$Matches[3]) / 2); $y = [int](([int]$Matches[2] + [int]$Matches[4]) / 2)
        # Phone clock at the moment Play is pressed: the log is taken from here on.
        $since = ((& $Adb shell "date '+%m-%d %H:%M:%S.000'") -join "").Trim()
        $sinceArg = "`"$since`""   # quoted: Start-Process joins arguments with plain spaces
        Invoke-Adb @("shell", "input", "tap", "$x", "$y")
        Start-Sleep -Seconds 8
        $fps = @(); $shots = 0; $t = 8
        while ($t -lt $Seconds) {
            # The game's SurfaceView layer, e.g. "52c5536 SurfaceView[com.psxrecomp.persona/...PsxGameActivity](BLAST)#6254"
            $layer = (& $Adb shell dumpsys SurfaceFlinger --list) | ForEach-Object {
                if ($_.Contains("SurfaceView[$Package/") -and $_ -match '([0-9a-f]+ SurfaceView\[[^\]]+\]\(BLAST\)#\d+)') { $Matches[1] } } |
                Select-Object -Last 1
            if ($layer) {
                $times = @(& $Adb shell "dumpsys SurfaceFlinger --latency '$layer'" | Select-Object -Skip 1 |
                    ForEach-Object { $p = $_ -split '\s+'; if ($p.Count -ge 2 -and $p[1] -match '^\d+$' -and $p[1].Length -lt 19 -and [int64]$p[1] -gt 0) { [int64]$p[1] } })
                if ($times.Count -gt 10) {
                    $span = ($times[-1] - $times[0]) / 1e9
                    if ($span -gt 0) { $f = [double]("{0:F1}" -f (($times.Count - 1) / $span)); $fps += $f; Write-Host ("  {0,3} s: {1} fps" -f $t, $f) }
                }
            }
            # Screenshots 10 s after Play, then every 30 s (3 at most): 18, 48, 78 s.
            if ($shots -lt 3 -and (($t - 8) % 30) -eq 10) {
                $shots++; Invoke-Adb @("exec-out", "screencap", "-p") (Join-Path $OutDir "screen-$shots.png") | Out-Null
            }
            Start-Sleep -Seconds 10; $t += 10
        }
        $gamePid = ((& $Adb shell pidof "$($Package):game") -join "").Trim()
        $log = Join-Path $OutDir "logcat.txt"
        if ($gamePid) { Invoke-Adb @("logcat", "-d", "-T", $sinceArg, "--pid=$gamePid") $log | Out-Null }
        else { Write-Host "NOTE: the game process is not running anymore (crashed or closed); saving the crash log."; Invoke-Adb @("logcat", "-d", "-T", $sinceArg) $log | Out-Null }
        Invoke-Adb @("logcat", "-d", "-b", "crash", "-T", $sinceArg) (Join-Path $OutDir "crash.txt") | Out-Null
        $st = $fps | Measure-Object -Minimum -Average -Maximum
        # SurfaceFlinger counts SCREEN updates (the app presents every vsync even when the game is
        # slower), so it is labelled "screen". The game's real speed is the runtime's own [FPS] line,
        # logged every second while the FPS counter is on (pad menu > Display > FPS counter).
        $summary = if ($fps.Count) { "screen fps min {0}, average {1:F1}, max {2} ({3} samples)" -f $st.Minimum, $st.Average, $st.Maximum, $fps.Count } else { "no frame timing (the game may not have drawn anything)" }
        $gameFps = @(Get-Content $log -ErrorAction SilentlyContinue | ForEach-Object { if ($_ -match '\[FPS\] game: ([0-9.]+) fps') { [double]$Matches[1] } })
        if ($gameFps.Count -gt 3) { $gameFps = $gameFps[2..($gameFps.Count - 1)] }   # skip the start-up seconds
        if ($gameFps.Count) {
            $gs = $gameFps | Measure-Object -Minimum -Average -Maximum
            $summary = ("GAME fps min {0}, average {1:F1}, max {2} ({3} samples); " -f $gs.Minimum, $gs.Average, $gs.Maximum, $gameFps.Count) + $summary
        } else {
            $summary = "game fps unknown (turn on the FPS counter in the pad menu to log it); " + $summary
        }
        if (-not $gamePid) { $summary = "game process ended during the test; " + $summary }
        Set-Content (Join-Path $OutDir "summary.txt") $summary
        Write-Host "$Package : $summary. Screenshots and log in $OutDir"
    }
    default { Write-Host "FAIL: unknown action '$Action'"; exit 1 }
}
exit 0
