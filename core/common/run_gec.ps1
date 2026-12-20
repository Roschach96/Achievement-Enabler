# core\common\run_gec.ps1
#
# Runs CHESIRE's generate_emu_config -aw <appid> from the CURRENT directory
# (the caller pushd's into generate_emu_config) and watches its phases.
#
# Its console output is captured to a temp file, echoed live, and parsed:
#   [CM] connect: start ...          -> connecting
#   [CM] secure_channel: ok ...      -> connected
#   *** generating info for app id   -> product info REQUESTED (printed before
#                                       get_product_info() runs, so it does
#                                       NOT mean the info has arrived)
#   ### done for app id              -> schema ready
#   [X] app id <appid> has not achievements
#                                    -> game identified, but no schema found
#                                       (the fallbacks still run and confirm)
# Product info counts as READY only when it is confirmed on disk:
#   - a valid, freshly written output\<appid>\info\product_info.json (written
#     after get_product_info() succeeded) or ...\info\app_details.json
#   - or freshly written generator output under output\<appid>\steam_settings
#   - or the "done for app id" line.
#
# Login: the generator runs with -conlog, which appends JSON lines to
# connection_log.txt in its folder ({"stage":"login","result":"ok"|...}).
# Only lines added during this run are read. A failed login is a definitive
# failure - AE stops waiting and goes to the fallbacks at once.
#
# Budgets:
#   LoginTimeoutSec - MAX allowance from start until product info is ready
#                     (connect + auth + product info). Moves on immediately
#                     when reached, never waits the full time on success.
#   TotalTimeoutSec - separate generation budget, counted from the moment
#                     product info was confirmed.
#
# After it exits, the generator's real exit code AND its achievements.json
# (core\common\check_ach_schema.ps1) decide the result.
#
# Exit codes:
#   0 - generator exited 0 after product info was ready (normal)
#   1 - generator exited non-zero, but left a usable achievements.json
#       (partial output, used as-is)
#   3 - did not reach product info within LoginTimeoutSec (killed)
#   4 - generation exceeded TotalTimeoutSec (killed)
#   5 - definitive failure before product info was ready: the generator
#       exited on its own (e.g. "Steam is down" answered with n) or
#       connection_log.txt reported a failed login
#   6 - generator exited non-zero after product info, no usable output
# 3-6 make the caller skip the SteamLadder retry and go to the fallbacks.

param(
    [Parameter(Mandatory = $true)][string]$AppId,
    [int]$LoginTimeoutSec = 90,
    [int]$TotalTimeoutSec = 600
)

. (Join-Path $PSScriptRoot 'check_ach_schema.ps1')

$workDir = (Get-Location).Path
$outDir  = Join-Path $workDir "output\$AppId"
$infoDir = Join-Path $outDir 'info'
$logFile = Join-Path $env:TEMP "ae_gec_console_$AppId.txt"
# -conlog appends to this file across runs - remember where this run starts.
$connLog    = Join-Path $workDir 'connection_log.txt'
$connLogPos = 0
if (Test-Path -LiteralPath $connLog) { $connLogPos = (Get-Item -LiteralPath $connLog).Length }
if (Test-Path -LiteralPath $logFile) { Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue }

# Best effort: unbuffered UTF-8 output from the Python tool when redirected.
$env:PYTHONUNBUFFERED = '1'
$env:PYTHONIOENCODING = 'utf-8'
$env:PYTHONUTF8       = '1'

$cmdLine = '/c "echo n| generate_emu_config -conlog -aw ' + $AppId + ' >"' + $logFile + '" 2>&1"'
$p = Start-Process -FilePath $env:ComSpec -ArgumentList $cmdLine -WorkingDirectory $workDir -NoNewWindow -PassThru
# Touch the handle now - without it .ExitCode is empty after the process ends.
$null = $p.Handle

$start    = [DateTime]::UtcNow
$phase    = 'starting'
$tConn    = $null; $tSecure = $null; $tLogin = $null; $tReq = $null; $tReady = $null; $tDone = $null
$loginFailed = $null   # set to the logged result when the login fails
$noSchema    = $false
$readyAt  = $null
$reader   = $null
$pending  = ''

function Elapsed { [math]::Round(([DateTime]::UtcNow - $script:start).TotalSeconds, 1) }

function Handle-Line([string]$line) {
    [Console]::Out.WriteLine($line)
    if     ($line -match '^\[CM\] connect: start')                { if (-not $script:tConn)   { $script:tConn   = Elapsed }; if ($script:phase -eq 'starting') { $script:phase = 'connecting' } }
    elseif ($line -match '^\[CM\] secure_channel: ok')            { if (-not $script:tSecure) { $script:tSecure = Elapsed }; if ($script:phase -in 'starting','connecting') { $script:phase = 'connected' } }
    elseif ($line -match 'generating info for app id')            { if (-not $script:tReq)    { $script:tReq    = Elapsed }; if (-not $script:readyAt) { $script:phase = 'product-info-requested' } }
    elseif ($line -match '^\[X\] app id \d+ has not achievements')  { $script:noSchema = $true }
    elseif ($line -match '#+ done for app id')                    { Set-Ready; if (-not $script:tDone) { $script:tDone = Elapsed }; $script:phase = 'schema-ready' }
}

# Product info confirmed on disk? Only files written during THIS run count.
$lastDiskCheck = [DateTime]::MinValue
function Test-ProductInfoOnDisk([switch]$Force) {
    if (-not $Force -and ([DateTime]::UtcNow - $script:lastDiskCheck).TotalMilliseconds -lt 1000) { return $false }
    $script:lastDiskCheck = [DateTime]::UtcNow
    if (-not (Test-Path -LiteralPath $outDir)) { return $false }
    $since = $script:start.AddSeconds(-2)
    foreach ($name in 'product_info.json', 'app_details.json') {
        $f = Get-Item -LiteralPath (Join-Path $infoDir $name) -ErrorAction SilentlyContinue
        if (-not $f -or $f.LastWriteTimeUtc -lt $since -or $f.Length -eq 0) { continue }
        try {
            $j = [IO.File]::ReadAllText($f.FullName, [Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
            if ($null -ne $j) { return $true }
        } catch { }   # still being written, or broken - check again later
    }
    $ss = Join-Path $outDir 'steam_settings'
    if (Test-Path -LiteralPath $ss) {
        $fresh = @(Get-ChildItem -LiteralPath $ss -Recurse -File -ErrorAction SilentlyContinue |
                   Where-Object { $_.LastWriteTimeUtc -ge $since -and $_.Length -gt 0 } | Select-Object -First 1)
        if ($fresh.Count) { return $true }
    }
    return $false
}

# New connection_log.txt lines since this run started (-conlog).
$connPending = ''
function Read-ConnLog {
    if (-not (Test-Path -LiteralPath $connLog)) { return }
    try {
        $fs = [IO.File]::Open($connLog, 'Open', 'Read', 'ReadWrite,Delete')
        try {
            if ($fs.Length -lt $script:connLogPos) { $script:connLogPos = 0 }   # file was replaced
            if ($fs.Length -eq $script:connLogPos) { return }
            [void]$fs.Seek($script:connLogPos, 'Begin')
            $sr = New-Object IO.StreamReader($fs, (New-Object Text.UTF8Encoding($false)))
            $chunk = $sr.ReadToEnd()
            $script:connLogPos = $fs.Length
        } finally { $fs.Close() }
    } catch { return }
    $script:connPending += $chunk
    $parts = $script:connPending -split "`r?`n"
    $script:connPending = $parts[-1]
    if ($parts.Count -lt 2) { return }
    foreach ($l in $parts[0..($parts.Count - 2)]) {
        if (-not $l.Trim()) { continue }
        try { $e = $l | ConvertFrom-Json -ErrorAction Stop } catch { continue }
        if ($e.stage -ne 'login') { continue }
        if ($e.result -eq 'ok') {
            if (-not $script:tLogin) { $script:tLogin = Elapsed }
            if ($script:phase -in 'starting','connecting','connected') { $script:phase = 'logged-in' }
        } elseif ($e.result -and $e.result -ne 'start') {
            $script:loginFailed = [string]$e.result
        }
    }
}

function Set-Ready {
    if (-not $script:readyAt) {
        $script:readyAt = [DateTime]::UtcNow
        $script:tReady  = Elapsed
        $script:phase   = 'product-info-ready'
    }
}

function Pump-Output([switch]$Final) {
    if (-not $script:reader) {
        if (-not (Test-Path -LiteralPath $logFile)) { return }
        try {
            $fs = [IO.File]::Open($logFile, 'Open', 'Read', 'ReadWrite,Delete')
            $script:reader = New-Object IO.StreamReader($fs, (New-Object Text.UTF8Encoding($false)))
        } catch { return }
    }
    $chunk = $script:reader.ReadToEnd()
    if ($chunk) { $script:pending += $chunk }
    $parts = $script:pending -split "`r?`n"
    $last  = $parts.Count - 1
    for ($i = 0; $i -lt $last; $i++) { Handle-Line $parts[$i] }
    $script:pending = $parts[$last]
    if ($Final -and $script:pending) { Handle-Line $script:pending; $script:pending = '' }
}

function Write-Timings {
    $fmt = { param($v) if ($null -ne $v) { "$($v)s" } else { '-' } }
    [Console]::Out.WriteLine(('[INFO] generate_emu_config timings: connect {0}, secure channel {1}, login {2}, product info requested {3}, confirmed {4}, done {5}, total {6}s' -f
        (& $fmt $tConn), (& $fmt $tSecure), (& $fmt $tLogin), (& $fmt $tReq), (& $fmt $tReady), (& $fmt $tDone), (Elapsed)))
}

function Stop-Gec { taskkill /T /F /PID $p.Id 2>&1 | Out-Null }

$code = 0
while (-not $p.HasExited) {
    Pump-Output
    Read-ConnLog
    if (-not $readyAt -and (Test-ProductInfoOnDisk)) { Set-Ready }
    if (-not $readyAt -and $loginFailed) {
        Stop-Gec; $code = 5; break
    }
    $now = [DateTime]::UtcNow
    if (-not $readyAt -and ($now - $start).TotalSeconds -ge $LoginTimeoutSec) {
        Stop-Gec; $code = 3; break
    }
    if ($readyAt -and ($now - $readyAt).TotalSeconds -ge $TotalTimeoutSec) {
        Stop-Gec; $code = 4; break
    }
    Start-Sleep -Milliseconds 250
}
Start-Sleep -Milliseconds 200
Pump-Output -Final
Read-ConnLog
if ($code -eq 0 -and -not $readyAt -and (Test-ProductInfoOnDisk -Force)) { Set-Ready }
if ($reader) { $reader.Close() }
Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue

# Real generator exit code (cmd /c passes on the right side of the pipe).
$gecExit = $null
if ($code -eq 0) { try { $p.WaitForExit(); $gecExit = $p.ExitCode } catch { } }
$schema = Test-AchSchema (Join-Path $outDir 'steam_settings\achievements.json')

if ($code -eq 0) {
    if (-not $readyAt) {
        $code = if ($schema.Status -eq 'ok') { 1 } else { 5 }
    } elseif ($gecExit -ne 0) {
        $code = if ($schema.Status -eq 'ok') { 1 } else { 6 }
    }
}

Write-Timings
if ($noSchema) { [Console]::Out.WriteLine("[INFO] generate_emu_config found the game but no achievement schema - the fallback sources will check it.") }
$exitTxt = if ($null -ne $gecExit) { $gecExit } else { 'unknown' }
switch ($code) {
    1 { [Console]::Out.WriteLine(''); [Console]::Out.WriteLine("[WARN] generate_emu_config exited with code $exitTxt, but its achievements.json is usable ($($schema.Count) achievements) - keeping that output.") }
    3 { [Console]::Out.WriteLine(''); [Console]::Out.WriteLine("[WARN] generate_emu_config was still at phase '$phase' after $LoginTimeoutSec seconds - stopped it, using the fallback sources instead.") }
    4 { [Console]::Out.WriteLine(''); [Console]::Out.WriteLine("[WARN] generate_emu_config did not finish generating within $TotalTimeoutSec seconds - stopped it, using the fallback sources instead.") }
    5 { [Console]::Out.WriteLine('')
        if ($loginFailed) { [Console]::Out.WriteLine("[WARN] Steam login failed (connection_log.txt: '$loginFailed') - stopped generate_emu_config, using the fallback sources instead.") }
        else { [Console]::Out.WriteLine("[WARN] generate_emu_config exited (code $exitTxt) at phase '$phase' before product info was confirmed - using the fallback sources instead.") } }
    6 { [Console]::Out.WriteLine(''); [Console]::Out.WriteLine("[WARN] generate_emu_config failed with code $exitTxt after getting product info and left no usable achievements.json - using the fallback sources instead.") }
}
exit $code
