# core\common\run_gec.ps1
#
# Runs CHESIRE's generate_emu_config -aw <appid> from the CURRENT directory
# (the caller pushd's into generate_emu_config) and watches its phases.
#
# Its console output is captured to a temp file, echoed live, and parsed:
#   [CM] connect: start ...          -> connecting
#   [CM] secure_channel: ok ...      -> connected
#   *** generating info for app id   -> logged in + product info ready
#   ### done for app id              -> schema ready
# output\<appid> appearing also counts as "product info ready" (fallback in
# case the tool's output is buffered and the lines arrive late).
#
# Budgets:
#   LoginTimeoutSec - MAX allowance from start until product info is ready
#                     (connect + auth + product info). Moves on immediately
#                     when reached, never waits the full time on success.
#   TotalTimeoutSec - separate generation budget, counted from the moment
#                     product info was ready.
#
# Exit codes:
#   0 - finished after product info was ready (normal)
#   3 - did not reach product info within LoginTimeoutSec (killed)
#   4 - generation exceeded TotalTimeoutSec (killed)
#   5 - exited on its own before product info was ready (definitive failure,
#       e.g. "Steam is down" answered with n)

param(
    [Parameter(Mandatory = $true)][string]$AppId,
    [int]$LoginTimeoutSec = 90,
    [int]$TotalTimeoutSec = 600
)

$workDir = (Get-Location).Path
$outDir  = Join-Path $workDir "output\$AppId"
$logFile = Join-Path $env:TEMP "ae_gec_console_$AppId.txt"
if (Test-Path -LiteralPath $logFile) { Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue }

# Best effort: unbuffered UTF-8 output from the Python tool when redirected.
$env:PYTHONUNBUFFERED = '1'
$env:PYTHONIOENCODING = 'utf-8'
$env:PYTHONUTF8       = '1'

$cmdLine = '/c "echo n| generate_emu_config -aw ' + $AppId + ' >"' + $logFile + '" 2>&1"'
$p = Start-Process -FilePath $env:ComSpec -ArgumentList $cmdLine -WorkingDirectory $workDir -NoNewWindow -PassThru

$start    = [DateTime]::UtcNow
$phase    = 'starting'
$tConn    = $null; $tSecure = $null; $tReady = $null; $tDone = $null
$readyAt  = $null
$reader   = $null
$pending  = ''

function Elapsed { [math]::Round(([DateTime]::UtcNow - $script:start).TotalSeconds, 1) }

function Handle-Line([string]$line) {
    [Console]::Out.WriteLine($line)
    if     ($line -match '^\[CM\] connect: start')                { if (-not $script:tConn)   { $script:tConn   = Elapsed }; if ($script:phase -eq 'starting') { $script:phase = 'connecting' } }
    elseif ($line -match '^\[CM\] secure_channel: ok')            { if (-not $script:tSecure) { $script:tSecure = Elapsed }; if ($script:phase -in 'starting','connecting') { $script:phase = 'connected' } }
    elseif ($line -match 'generating info for app id')            { Set-Ready }
    elseif ($line -match '#+ done for app id')                    { if (-not $script:tDone)   { $script:tDone   = Elapsed }; $script:phase = 'schema-ready' }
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
    [Console]::Out.WriteLine(('[INFO] generate_emu_config timings: connect {0}, secure channel {1}, product info {2}, done {3}, total {4}s' -f
        (& $fmt $tConn), (& $fmt $tSecure), (& $fmt $tReady), (& $fmt $tDone), (Elapsed)))
}

function Stop-Gec { taskkill /T /F /PID $p.Id 2>&1 | Out-Null }

$code = 0
while (-not $p.HasExited) {
    Pump-Output
    if (-not $readyAt -and (Test-Path -LiteralPath $outDir)) { Set-Ready }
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
if ($code -eq 0 -and -not $readyAt -and (Test-Path -LiteralPath $outDir)) { Set-Ready }
if ($code -eq 0 -and -not $readyAt) { $code = 5 }
if ($reader) { $reader.Close() }
Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue

Write-Timings
switch ($code) {
    3 { [Console]::Out.WriteLine(''); [Console]::Out.WriteLine("[WARN] generate_emu_config was still at phase '$phase' after $LoginTimeoutSec seconds - stopped it, using the fallback sources instead.") }
    4 { [Console]::Out.WriteLine(''); [Console]::Out.WriteLine("[WARN] generate_emu_config did not finish generating within $TotalTimeoutSec seconds - stopped it, using the fallback sources instead.") }
    5 { [Console]::Out.WriteLine(''); [Console]::Out.WriteLine("[WARN] generate_emu_config exited at phase '$phase' before getting product info - using the fallback sources instead.") }
}
exit $code
