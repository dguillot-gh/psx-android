param(
    [Parameter(Mandatory=$true)][string]$GameName,
    [Parameter(Mandatory=$true)][string]$PackageId,
    [Parameter(Mandatory=$true)][string]$GameId,
    [Parameter(Mandatory=$true)][string]$Title,
    [switch]$AnalogSticks,
    [Parameter(Mandatory=$true)][string]$OutDir
)
$ErrorActionPreference = "Stop"

# Constrained Language Mode safe (PCs with an app-control policy, 2026-11-04): no .NET method calls,
# no script-block [regex]::Replace; only cmdlets and the -replace / -like operators.
$template = (Resolve-Path (Join-Path $PSScriptRoot "..\template\android")).Path
New-Item -ItemType Directory -Force $OutDir | Out-Null
$dest = Join-Path (Resolve-Path $OutDir).Path "android"
if ("$dest\" -like "$template\*") { throw "OutDir must not be inside the template" }

New-Item -ItemType Directory -Force $dest | Out-Null
robocopy $template $dest /E /R:1 /W:1 /XD build .cxx .gradle /XF local.properties /NFL /NDL /NJH /NJS | Out-Null
if ($LASTEXITCODE -ge 8) { throw "robocopy failed ($LASTEXITCODE)" }

$old = 'com\.psxrecomp\.tomba'
$textExt = ".gradle", ".xml", ".properties", ".java", ".kts", ".txt"
Get-ChildItem $dest -Recurse -File |
    Where-Object { $textExt -contains $_.Extension -and $_.Name -ne "game.toml.in" } |
    ForEach-Object {
        $c = Get-Content $_.FullName -Raw
        if ($c -match $old) { Set-Content $_.FullName ($c -replace $old, $PackageId) -NoNewline }
    }

$values = Join-Path $dest "app\src\main\res\values"
function Set-StringRes([string]$file, [string]$name, [string]$value) {
    $c = Get-Content $file -Raw
    # XML-escape the value (& first), then double any $ so -replace takes it literally. $name is one of
    # this script's own resource names (letters and _), so it needs no regex escaping.
    $esc = $value -replace '&', '&amp;' -replace '<', '&lt;' -replace '>', '&gt;' -replace '"', '&quot;' -replace "'", '&apos;'
    $lit = $esc -replace '\$', '$$$$'
    $pat = '(<string\s+name="' + $name + '"[^>]*>)[^<]*(</string>)'
    if ($c -notmatch $pat) { throw "string '$name' not found in $file" }
    $new = $c -replace $pat, ('${1}' + $lit + '${2}')
    Set-Content $file $new -NoNewline
}
$strings = Join-Path $values "strings.xml"
Set-StringRes $strings "app_name" $Title
Set-StringRes $strings "psx_game_title" $Title
Set-StringRes $strings "psx_game_id" $GameId

$bools = Join-Path $values "bools.xml"
$b = Get-Content $bools -Raw
$val = if ($AnalogSticks) { "true" } else { "false" }
$pat = '(<bool\s+name="psx_analog_sticks"[^>]*>)\s*(true|false)\s*(</bool>)'
if ($b -notmatch $pat) { throw "psx_analog_sticks not found in bools.xml" }
Set-Content $bools ($b -replace $pat, ('${1}' + $val + '${3}')) -NoNewline

Write-Host "Created $dest"
exit 0
