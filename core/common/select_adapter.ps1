# select_adapter.ps1
#
# Emulator-agnostic adapter picker. Scans every adapters\*\adapter.json and
# figures out which one applies to THIS game folder by searching for
# adapter-specific loader DLLs, or by checking for a fixed marker file at a
# known relative path. Adding a new emulator later never requires touching
# this file - just drop a new adapters\<id>\adapter.json with its own
# detect.loader_dll_names and/or detect.marker_files.
#
# Detection rule per adapter (from adapter.json's "detect" object):
#   loader_dll_names: []          + is_default: true   -> fallback adapter,
#                                                          used when nothing
#                                                          else matches
#   loader_dll_names: [...]       + is_default: false   -> selected
#                                                          automatically when
#                                                          any of those file
#                                                          names is found
#                                                          anywhere in the
#                                                          game folder
#   marker_files: [...]           + is_default: false   -> selected
#                                                          automatically when
#                                                          ANY of those exact
#                                                          relative paths
#                                                          (from the game
#                                                          root) exists - NOT
#                                                          a recursive search,
#                                                          just Test-Path at
#                                                          that fixed
#                                                          location. Used for
#                                                          ea_origin_emulator's
#                                                          ".\__Installer\
#                                                          installerdata.xml"
#                                                          check, since EA/
#                                                          Origin games don't
#                                                          have a loader DLL
#                                                          to search for.
# An adapter can supply either or both of loader_dll_names / marker_files;
# a hit on either one counts as a match for that adapter.
#
# The DLL search always excludes the script's own folders (core\, adapters\) -
# adapter template assets (e.g. adapters\ubisoft_uplay_r2\GoldbergUplayR2-*) live
# inside adapters\, so excluding that root wholesale also keeps the template
# DLLs from causing a false-positive match on their own account. marker_files
# checks a single fixed path directly, so no exclusion logic applies to them.
#
# Reads:  -AdaptersRoot, -CoreRoot, -GameFolder
# Writes: _ae_adapter.cmd (set AE_ADAPTER_ID / AE_ADAPTER_NAME / AE_ADAPTER_DIR / AE_ASSETS_DIR)

param(
    [Parameter(Mandatory)]
    [string]$AdaptersRoot,

    [Parameter(Mandatory)]
    [string]$CoreRoot,

    [Parameter(Mandatory)]
    [string]$GameFolder
)

function Write-Selection([string]$id, [string]$name, [string]$dir, [string]$assetsDir) {
    $lines = @(
        "set `"AE_ADAPTER_ID=$id`"",
        "set `"AE_ADAPTER_NAME=$name`"",
        "set `"AE_ADAPTER_DIR=$dir`"",
        "set `"AE_ASSETS_DIR=$assetsDir`""
    )
    [System.IO.File]::WriteAllLines((Join-Path $GameFolder "_ae_adapter.cmd"), $lines, [System.Text.Encoding]::ASCII)
}

function Resolve-AssetsDir([string]$adapterDir, [string]$glob) {
    if (-not $glob) { return "" }
    $found = Get-ChildItem -LiteralPath $adapterDir -Directory -Filter $glob -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($found) { return $found.FullName }
    return ""
}

# ── Load every adapter.json ────────────────────────────────────────────────
$adapterDirs = Get-ChildItem -LiteralPath $AdaptersRoot -Directory -ErrorAction SilentlyContinue | Sort-Object Name

$adapters = @()
foreach ($dir in $adapterDirs) {
    $metaPath = Join-Path $dir.FullName "adapter.json"
    if (-not (Test-Path -LiteralPath $metaPath)) { continue }
    try {
        $meta = Get-Content -LiteralPath $metaPath -Raw | ConvertFrom-Json
    } catch {
        Write-Host "[WARN] Skipping adapter with invalid adapter.json: $metaPath"
        continue
    }
    $loaderNames = @()
    if ($meta.detect -and $meta.detect.loader_dll_names) { $loaderNames = @($meta.detect.loader_dll_names) }
    $markerFiles = @()
    if ($meta.detect -and $meta.detect.marker_files) { $markerFiles = @($meta.detect.marker_files) }
    $isDefault = $meta.detect -and $meta.detect.is_default -eq $true

    $adapters += [PSCustomObject]@{
        Id            = $meta.id
        Name          = $meta.name
        Priority      = if ($meta.priority) { [int]$meta.priority } else { 999 }
        LoaderNames   = $loaderNames
        MarkerFiles   = $markerFiles
        IsDefault     = $isDefault
        AssetsGlob    = $meta.assets_folder_glob
        Dir           = $dir.FullName
    }
}

if ($adapters.Count -eq 0) {
    Write-Host "[ERROR] No adapters found under: $AdaptersRoot"
    exit 1
}

# ── Build the exclusion list: just the script's own folders. Adapter assets
# (e.g. GoldbergUplayR2-*) now live inside adapters\<id>\, which is already
# covered by excluding $AdaptersRoot wholesale - no per-adapter exclusion needed.
# (marker_files checks don't use this - they Test-Path a single known
# location under $GameFolder, which is never inside core\ or adapters\.)
$excludeRoots = @(
    (Resolve-Path -LiteralPath $CoreRoot -ErrorAction SilentlyContinue).Path,
    (Resolve-Path -LiteralPath $AdaptersRoot -ErrorAction SilentlyContinue).Path
) | Where-Object { $_ }

function Test-Excluded([string]$fullPath) {
    foreach ($root in $excludeRoots) {
        if ($fullPath.Equals($root, [System.StringComparison]::OrdinalIgnoreCase) -or
            $fullPath.StartsWith($root + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    return $false
}

# ── Search the game folder for each adapter's loader DLL names or marker files ──
$adapterHits = @()
foreach ($a in $adapters) {
    if ($a.LoaderNames.Count -eq 0 -and $a.MarkerFiles.Count -eq 0) { continue }

    $hitDescription = $null

    foreach ($dllName in $a.LoaderNames) {
        $found = Get-ChildItem -LiteralPath $GameFolder -Recurse -File -Filter $dllName -Force -ErrorAction SilentlyContinue |
            Where-Object { -not (Test-Excluded $_.FullName) } |
            Select-Object -First 1
        if ($found) { $hitDescription = $found.FullName; break }
    }

    if (-not $hitDescription) {
        foreach ($relPath in $a.MarkerFiles) {
            $candidate = Join-Path $GameFolder $relPath
            if (Test-Path -LiteralPath $candidate) { $hitDescription = $candidate; break }
        }
    }

    if ($hitDescription) {
        Write-Host "[INFO] Found $hitDescription for adapter '$($a.Name)'."
        $adapterHits += [PSCustomObject]@{ Adapter = $a; AssetsDir = (Resolve-AssetsDir $a.Dir $a.AssetsGlob) }
    }
}

# ── Platform hints shared by the tie-breakers below ────────────────────────
# steam_coldclient is the default adapter (no loader_dll_names), so a Steam
# API DLL never shows up as a "match" above - report it explicitly so the
# user sees every platform DLL the game ships.
$steamDefault = @($adapters | Where-Object { $_.IsDefault }) | Select-Object -First 1
$steamApi = $null
foreach ($n in @('steam_api64.dll','steam_api.dll')) {
    $steamApi = Get-ChildItem -LiteralPath $GameFolder -Recurse -File -Filter $n -Force -ErrorAction SilentlyContinue |
        Where-Object { -not (Test-Excluded $_.FullName) } |
        Select-Object -First 1
    if ($steamApi) { break }
}
if ($steamApi -and $steamDefault) {
    Write-Host "[INFO] Found $($steamApi.FullName) for adapter '$($steamDefault.Name)'."
}
# GOG installs always have goggame-*.info in the game root; Steam/Epic builds
# that merely bundle Galaxy64.dll (cross-progression) don't.
$gogInfo = Get-ChildItem -LiteralPath $GameFolder -File -Filter 'goggame-*.info' -Force -ErrorAction SilentlyContinue |
    Select-Object -First 1
if ($gogInfo) { Write-Host "[INFO] Found $($gogInfo.FullName) - this is a GOG install." }

function Select-Steam([string]$reason) {
    Write-Host "[INFO] $reason - using '$($steamDefault.Name)'."
    Write-Selection $steamDefault.Id $steamDefault.Name $steamDefault.Dir (Resolve-AssetsDir $steamDefault.Dir $steamDefault.AssetsGlob)
    exit 0
}

$matchIds = @($adapterHits | ForEach-Object { $_.Adapter.Id })
$gogMatch = $adapterHits | Where-Object { $_.Adapter.Id -eq 'gog_universelan' } | Select-Object -First 1

# GOG build: goggame-*.info + Galaxy DLL wins over any EOSSDK / steam_api
# leftovers (e.g. Blasphemous GOG ships all three).
if ($gogMatch -and $gogInfo) {
    if ($adapterHits.Count -gt 1 -or $steamApi) {
        Write-Host "[INFO] goggame-*.info present - other platform DLLs are secondary (multiplayer/cross-progression)."
    }
    Write-Host "[INFO] Auto-detected adapter '$($gogMatch.Adapter.Name)'."
    Write-Selection $gogMatch.Adapter.Id $gogMatch.Adapter.Name $gogMatch.Adapter.Dir $gogMatch.AssetsDir
    exit 0
}

# Steam build: steam_api present, no goggame-*.info, and the only other hits
# are Galaxy (cross-progression) / EOSSDK (multiplayer) DLLs.
if ($steamDefault -and $steamApi -and -not $gogInfo -and $adapterHits.Count -ge 1) {
    $others = @($matchIds | Where-Object { $_ -notin @('gog_universelan','epic_nemirtingas_epic_emulator') })
    if ($others.Count -eq 0) {
        Select-Steam "$($steamApi.Name) present and no goggame-*.info - Galaxy/EOSSDK DLLs are likely cross-progression/multiplayer only"
    }
}

if ($adapterHits.Count -eq 1) {
    $m = $adapterHits[0]
    Write-Host "[INFO] Auto-detected adapter '$($m.Adapter.Name)'."
    Write-Selection $m.Adapter.Id $m.Adapter.Name $m.Adapter.Dir $m.AssetsDir
    exit 0
}

if ($adapterHits.Count -eq 0) {
    # @(...) forces an array even when Where-Object matches exactly one item -
    # otherwise PowerShell "unwraps" a single match to a bare object with no
    # .Count property, and the -eq 1 check below silently never fires.
    $defaults = @($adapters | Where-Object { $_.IsDefault })
    if ($defaults.Count -eq 1) {
        $d = $defaults[0]
        Write-Host "[INFO] No emulator-specific loader DLL or marker file found in the game folder - using default adapter '$($d.Name)'."
        Write-Selection $d.Id $d.Name $d.Dir (Resolve-AssetsDir $d.Dir $d.AssetsGlob)
        exit 0
    }
}

# ── Ambiguous (0 or >1 default candidates, or multiple matches) - ask ──────
Write-Host ""
Write-Host "Could not unambiguously auto-detect which emulator adapter applies. Select one:"
Write-Host ""
$ordered = @($adapters | Sort-Object Priority)
for ($i = 0; $i -lt $ordered.Count; $i++) {
    $tag = ""
    if ($ordered[$i].Id -in $matchIds -or ($ordered[$i].IsDefault -and $steamApi)) { $tag = "   <- detected" }
    Write-Host "  $($i+1)) $($ordered[$i].Name)$tag"
}
Write-Host ""
do { [string]$c = Read-Host "Select adapter (1-$($ordered.Count))" }
while ($c -notmatch '^\d+$' -or [int]$c -lt 1 -or [int]$c -gt $ordered.Count)
$chosen = $ordered[[int]$c - 1]

$chosenAssets = ""
$m = $adapterHits | Where-Object { $_.Adapter.Id -eq $chosen.Id } | Select-Object -First 1
if ($m) { $chosenAssets = $m.AssetsDir } else { $chosenAssets = Resolve-AssetsDir $chosen.Dir $chosen.AssetsGlob }

Write-Selection $chosen.Id $chosen.Name $chosen.Dir $chosenAssets
exit 0
