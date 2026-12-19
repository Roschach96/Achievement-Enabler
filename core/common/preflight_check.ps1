# core\common\preflight_check.ps1
#
# Setup checklist shown at the start of every run, so a user sees everything
# that is missing/wrong BEFORE the pipeline starts failing halfway through.
#
#   [ OK ] fine
#   [WARN] works, but something will be skipped / may break for some games
#   [FAIL] the run cannot succeed - fix and rerun
#
# Reads:  -GameFolder, -StateDir, -CoreRoot, -AdaptersRoot
# Exit:   0 = no FAIL items, 1 = at least one FAIL

param(
    [Parameter(Mandatory)][string]$GameFolder,
    [Parameter(Mandatory)][string]$StateDir,
    [Parameter(Mandatory)][string]$CoreRoot,
    [Parameter(Mandatory)][string]$AdaptersRoot
)

$script:fails = 0
$script:warns = 0
function Ok([string]$msg)   { Write-Host "  [ OK ] $msg" -ForegroundColor Green }
function Warn([string]$msg) { Write-Host "  [WARN] $msg" -ForegroundColor Yellow; $script:warns++ }
function Fail([string]$msg) { Write-Host "  [FAIL] $msg" -ForegroundColor Red; $script:fails++ }
function Hint([string]$msg) { Write-Host "         $msg" }

function Test-Writable([string]$dir) {
    try {
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop | Out-Null }
        $probe = Join-Path $dir ("_ae_write_test_{0}.tmp" -f [guid]::NewGuid().ToString('N'))
        [System.IO.File]::WriteAllText($probe, 'x')
        Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
        return $true
    } catch { return $false }
}

function Test-UnderRoot([string]$path, [string[]]$roots) {
    foreach ($r in $roots) {
        if ($r -and $path.StartsWith($r.TrimEnd('\') + '\', [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

$coreFull     = (Resolve-Path -LiteralPath $CoreRoot -ErrorAction SilentlyContinue).Path
$adaptersFull = (Resolve-Path -LiteralPath $AdaptersRoot -ErrorAction SilentlyContinue).Path

Write-Host ""
Write-Host "Setup check"
Write-Host "-----------"

# 1. AE package complete
$adapterJsons = @(Get-ChildItem -LiteralPath $AdaptersRoot -Filter adapter.json -Recurse -File -ErrorAction SilentlyContinue)
$requiredCore = @('select_adapter.ps1', 'download_helpers.bat', 'check_update.py')
$missingCore  = @($requiredCore | Where-Object { -not (Test-Path -LiteralPath (Join-Path $CoreRoot "common\$_")) })
if ($adapterJsons.Count -eq 0 -or $missingCore.Count -gt 0) {
    Fail "Achievement Enabler files are incomplete (core\ or adapters\ missing)."
    if ($missingCore.Count -gt 0) { Hint "Missing: core\common\$($missingCore -join ', core\common\')" }
    Hint "Extract the WHOLE release zip into the game folder, keeping the core\ and adapters\ folders next to the .bat."
} else {
    Ok "AE files complete ($($adapterJsons.Count) adapters)."
}

# 1b. Third-party adapter files (not part of AE - the user keeps them in
#     <StateDir>\adapters\<id>\, sync_thirdparty_adapters.ps1 copies them in;
#     files already in adapters\<id>\ next to the .bat still count).
#     Only a WARN: each set is needed only for its own platform.
$tpRoot = Join-Path $StateDir 'adapters'
$tpMissing = @()
foreach ($j in $adapterJsons) {
    try { $meta = Get-Content -LiteralPath $j.FullName -Raw | ConvertFrom-Json } catch { continue }
    $want = @($meta.thirdparty_files) | Where-Object { $_ }
    if (-not $want) { continue }
    $miss = @($want | Where-Object {
        $top = ($_ -split '[\\/]')[0]
        if ($top -match '[\*\?]') {
            -not (Get-ChildItem -LiteralPath $j.DirectoryName -Directory -Filter $top -ErrorAction SilentlyContinue | Select-Object -First 1)
        } else {
            -not (Test-Path -LiteralPath (Join-Path $j.DirectoryName $_))
        }
    })
    if ($miss.Count -gt 0) { $tpMissing += "$($meta.id): $($miss -join ', ')" }
}
if ($tpMissing.Count -eq 0) {
    Ok "Third-party adapter files found."
} else {
    Warn "Third-party adapter files missing (only needed for that platform):"
    foreach ($m in $tpMissing) { Hint "- $m" }
    Hint "Get them from the forum (see the README) and put them in: $tpRoot\<adapter id>\"
    Hint "(adapters\<adapter id>\ next to the .bat still works too)."
}

# 2. Path characters that break cmd.exe (delayed expansion eats '!', so
#    check the real working directory, not the already-mangled -GameFolder)
$realFolder = (Get-Location).Path
if ($realFolder -match '!' -or $GameFolder -match '!') {
    Fail "Game folder path contains '!': $realFolder"
    Hint "cmd.exe cannot handle '!' here. Rename the folder (remove the '!') and rerun."
} elseif ($GameFolder -match '[%^&]') {
    Warn "Game folder path contains % ^ or & - some steps may misbehave: $GameFolder"
    Hint "If anything fails, rename the folder to remove those characters."
} else {
    Ok "Game folder path: $GameFolder"
}

# 3. Is this actually a game root?
$gameExes = @(Get-ChildItem -LiteralPath $GameFolder -Recurse -Depth 4 -Filter *.exe -File -Force -ErrorAction SilentlyContinue |
    Where-Object { -not (Test-UnderRoot $_.FullName @($coreFull, $adaptersFull)) } |
    Select-Object -First 1)
if ($gameExes.Count -eq 0) {
    Fail "No game .exe found in this folder."
    Hint "Copy _Achievement_Enabler.bat + core\ + adapters\ into the game's ROOT folder (where the game is installed) and run it there."
} else {
    Ok "Game executable(s) found."
}

# 4. Protected location
$protected = @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:windir) | Where-Object { $_ }
if (Test-UnderRoot $GameFolder $protected) {
    Warn "Game is inside a protected Windows folder (Program Files / Windows)."
    Hint "Files may fail to copy/rename without admin rights. Run as administrator or move the game elsewhere."
}

# 5. Write access
if (Test-Writable $GameFolder) { Ok "Game folder is writable." }
else {
    Fail "Cannot write to the game folder."
    Hint "Run the .bat as administrator, or check the folder's permissions / read-only state."
}

$steamcmdDir = Join-Path $env:SystemDrive 'steamcmd'
if (Test-Writable $steamcmdDir) { Ok "Cache folder is writable: $steamcmdDir" }
else {
    Fail "Cannot write to $steamcmdDir (tool/emulator cache)."
    Hint "Create it manually and give your user write access, or run as administrator."
}

# 6. PowerShell version
$psv = $PSVersionTable.PSVersion
if ($psv.Major -lt 5 -or ($psv.Major -eq 5 -and $psv.Minor -lt 1)) {
    Warn "PowerShell $psv is old - 5.1 or newer is recommended."
    Hint "Install Windows Management Framework 5.1 or update Windows."
}

# 7. Python (update check + EA adapter). Reject the Microsoft Store stub.
$pyOk = $false
foreach ($cmd in @('py', 'python')) {
    $c = Get-Command $cmd -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $c) { continue }
    if ($c.Source -match '\\WindowsApps\\') {
        # Store alias: only counts if a real Python sits behind it.
        try { $v = & $c.Source --version 2>&1 } catch { $v = $null }
        if ("$v" -notmatch 'Python \d') { continue }
    }
    $pyOk = $true
    $ver = try { (& $c.Source --version 2>&1) -join ' ' } catch { $cmd }
    Ok "Python found ($ver)."
    break
}
if (-not $pyOk) {
    Warn "Python not found on PATH."
    Hint "Needed for the update check and for EA/Origin games. Install from https://www.python.org/downloads/"
    Hint "and tick 'Add python.exe to PATH' (the Microsoft Store shortcut alone is not enough)."
}

# 8. Internet / GitHub
$netOk = $false
try {
    $req = [System.Net.WebRequest]::Create('https://api.github.com')
    $req.Method = 'HEAD'; $req.Timeout = 6000; $req.UserAgent = 'AchievementEnabler'
    $resp = $req.GetResponse(); $resp.Close(); $netOk = $true
} catch {
    # Any HTTP answer (even 403 rate-limit) means the host is reachable.
    $e = $_.Exception
    while ($e -and -not ($e -is [System.Net.WebException])) { $e = $e.InnerException }
    if ($e -and $e.Response) { $netOk = $true }
}
if ($netOk) { Ok "GitHub is reachable." }
else {
    Warn "Cannot reach GitHub."
    Hint "Emulator/tool downloads and the update check will fail unless they are already cached."
    Hint "Check your connection, proxy, DNS blocker or firewall."
}

# (dummy_account.txt is checked in the .bat after adapter selection -
#  only Steam-schema adapters need it.)

# 9. Achievement tracker
$hasJoker = Test-Path -LiteralPath (Join-Path $env:APPDATA 'Achievements')
$hasAW    = Test-Path -LiteralPath (Join-Path $env:APPDATA 'Achievement Watcher')
if ($hasJoker) { Ok "Achievements (Jokerverse) app detected." }
elseif ($hasAW) {
    Warn "Only Achievement Watcher detected - it supports Steam/Ubisoft only and is no longer maintained."
    Hint "For GOG/Epic/EA games install the Achievements app: https://github.com/PSerban93/Achievements/releases/latest"
} else {
    Warn "No achievement tracker app detected (Achievements / Achievement Watcher)."
    Hint "Unlocks still save, but you get no pop-ups or list. Recommended: https://github.com/PSerban93/Achievements/releases/latest"
    Hint "(If it is installed, launch it once so it creates its %AppData% folder.)"
}

# 10. Leftovers from an interrupted run
$stale = @(Get-ChildItem -LiteralPath $GameFolder -File -Filter '_ae_*.cmd' -Force -ErrorAction SilentlyContinue)
if ($stale.Count -gt 0) {
    $stale | Remove-Item -Force -ErrorAction SilentlyContinue
    Warn "Removed $($stale.Count) leftover temp file(s) from a previous interrupted run."
}

Write-Host "-----------"
if ($script:fails -gt 0) {
    Write-Host "[ERROR] $($script:fails) required item(s) failed - fix them and rerun." -ForegroundColor Red
    exit 1
}
if ($script:warns -gt 0) { Write-Host "[INFO] Setup check passed with $($script:warns) warning(s)." }
else { Write-Host "[INFO] Setup check passed." }
exit 0
