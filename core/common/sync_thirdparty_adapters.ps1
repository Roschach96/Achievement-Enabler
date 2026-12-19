# core\common\sync_thirdparty_adapters.ps1
#
# Third-party adapter files (steamstub DLLs, Uplay R1/R2 packs, Origin
# Emulator / Origin Unwrapper) are not part of AE - not on GitHub, not in
# Achievement_Enabler.exe. The user keeps them in ONE place:
#
#   %SystemDrive%\steamcmd\_AchievementEnabler\adapters\<adapter id>\...
#
# (same layout as AE's own adapters\ folder). At the start of every run this
# copies them into the running AE's adapters\<id>\ folders, so every adapter
# script finds them where it always did. That copy is removed again by the
# final cleanup together with the rest of adapters\.
#
# Lookup order: the settings folder first; anything it does not have is
# still used from adapters\<id>\ next to the .bat (the old location).
#
# Each adapter's adapter.json "thirdparty_files" says what belongs to it.
# A versioned pack folder (e.g. UplayR1-*) in the settings folder replaces
# any other matching pack folder in adapters\<id>\, so the settings folder's
# version is always the one used.
#
#   -StateDir     %AE_STATE_DIR%
#   -AdaptersRoot %ADAPTERS_ROOT%
#
# Always exits 0 - missing files are reported by preflight_check.ps1.

param(
    [Parameter(Mandatory)][string]$StateDir,
    [Parameter(Mandatory)][string]$AdaptersRoot
)

$srcRoot = Join-Path $StateDir 'adapters'
if (-not (Test-Path -LiteralPath $srcRoot -PathType Container)) { exit 0 }

$copied = 0
foreach ($srcAdapter in @(Get-ChildItem -LiteralPath $srcRoot -Directory -ErrorAction SilentlyContinue)) {
    $dstAdapter = Join-Path $AdaptersRoot $srcAdapter.Name
    $metaPath   = Join-Path $dstAdapter 'adapter.json'
    if (-not (Test-Path -LiteralPath $metaPath)) {
        Write-Host "[WARN] $($srcAdapter.FullName) does not match any adapter - check the folder name."
        continue
    }
    $globs = @()
    try { $globs = @((Get-Content -LiteralPath $metaPath -Raw | ConvertFrom-Json).thirdparty_files) | Where-Object { $_ } } catch { }

    # Versioned pack folders: keep only the newest one from the settings
    # folder, and drop every other matching folder from adapters\<id>\.
    $skipDirs = @()
    foreach ($g in $globs) {
        $top = ($g -split '[\\/]')[0]
        if ($top -notmatch '[\*\?]') { continue }
        $packs = @(Get-ChildItem -LiteralPath $srcAdapter.FullName -Directory -Filter $top -ErrorAction SilentlyContinue |
                   Sort-Object LastWriteTime -Descending)
        if ($packs.Count -eq 0) { continue }
        if ($packs.Count -gt 1) {
            Write-Host "[WARN] More than one '$top' folder in $($srcAdapter.FullName) - using the newest: $($packs[0].Name)"
            $skipDirs += @($packs | Select-Object -Skip 1 | ForEach-Object { $_.FullName })
        }
        Get-ChildItem -LiteralPath $dstAdapter -Directory -Filter $top -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -ne $packs[0].Name } |
            ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
    }

    foreach ($f in @(Get-ChildItem -LiteralPath $srcAdapter.FullName -Recurse -File -Force -ErrorAction SilentlyContinue)) {
        if ($skipDirs | Where-Object { $f.FullName.StartsWith($_ + '\', [StringComparison]::OrdinalIgnoreCase) }) { continue }
        $rel  = $f.FullName.Substring($srcAdapter.FullName.Length).TrimStart('\')
        $dest = Join-Path $dstAdapter $rel
        if ((Test-Path -LiteralPath $dest) -and ($d = Get-Item -LiteralPath $dest -Force) -and
            $d.Length -eq $f.Length -and $d.LastWriteTimeUtc -eq $f.LastWriteTimeUtc) { continue }
        try {
            $dir = Split-Path -Parent $dest
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            Copy-Item -LiteralPath $f.FullName -Destination $dest -Force
            $copied++
        } catch {
            Write-Host "[WARN] Could not copy $($f.FullName): $($_.Exception.Message)"
        }
    }
}
if ($copied -gt 0) { Write-Host "[INFO] Copied $copied third-party adapter file(s) from $srcRoot" }
exit 0
