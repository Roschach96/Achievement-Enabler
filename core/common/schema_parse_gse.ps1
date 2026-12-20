# schema_parse_gse.ps1
#
# GSE Tools source: CHESIRE's generate_emu_config (Windows build), published
# by JokerVerse as schema_parse.zip in PSerban93/Achievements (tools\).
# The manifest URL is fixed; every archive update gets a new "version" and
# "sha256" there. The version is an opaque identifier (incl. its revision
# suffix) - it is only compared for equality and used as the cache folder name.
#
#   -Mode Check     -ManifestUrl <url> -ResultCmd <file.cmd>
#       Reads schema_parse.version.json and writes to <ResultCmd>:
#         set "GSE_LATEST=<version>"
#         set "GSE_ZIP_URL=<url>"
#         set "GSE_ZIP_SHA256=<sha256>"
#       Exit 1 (and no file) if the manifest is unreachable or invalid.
#
#   -Mode Download  -Url <url> -Sha256 <hex> -OutDir <dir>
#       Downloads the zip, verifies its SHA-256, and extracts it (flat layout)
#       into <OutDir>\generate_emu_config\. The zip is deleted afterwards.
#       On any failure <OutDir> is removed again and the script exits 1.

param(
    [Parameter(Mandatory)] [ValidateSet('Check', 'Download')] [string]$Mode,
    [string]$ManifestUrl,
    [string]$ResultCmd,
    [string]$Url,
    [string]$Sha256,
    [string]$OutDir
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$headers = @{ 'User-Agent' = 'AchievementEnablerSetup' }

if ($Mode -eq 'Check') {
    try {
        # raw.githubusercontent.com serves .json as text/plain - parse it explicitly.
        $resp = Invoke-WebRequest -UseBasicParsing -Headers $headers -TimeoutSec 15 -Uri $ManifestUrl
        $m = [string]$resp.Content | ConvertFrom-Json
        $ver = [string]$m.version
        $url = [string]$m.url
        $sha = ([string]$m.sha256).Trim().ToLowerInvariant()
        if (-not $ver) { throw 'Manifest has no version.' }
        if (-not $url) { throw 'Manifest has no url.' }
        if ($sha -notmatch '^[0-9a-f]{64}$') { throw 'Manifest has no valid sha256.' }
        # Opaque, but it becomes a folder name and a cmd "set" value.
        if ($ver.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0 -or $ver -match '[%!^&|<>"]' -or $ver -match '^\.+$') {
            throw ('Version "{0}" is not usable as a folder name.' -f $ver)
        }
        if ($url -match '[%!^&|<>"]') { throw 'Manifest url contains unsupported characters.' }
        $q = [char]34
        [IO.File]::WriteAllLines($ResultCmd, @(
            ('set ' + $q + 'GSE_LATEST=' + $ver + $q),
            ('set ' + $q + 'GSE_ZIP_URL=' + $url + $q),
            ('set ' + $q + 'GSE_ZIP_SHA256=' + $sha + $q)
        ), [Text.Encoding]::ASCII)
        exit 0
    } catch {
        Write-Host ('[WARN] schema_parse version lookup failed: ' + $_.Exception.Message)
        exit 1
    }
}

# --- Download + verify + extract ---------------------------------------------
$zip  = Join-Path $OutDir 'schema_parse.zip.download'
$dest = Join-Path $OutDir 'generate_emu_config'
$tmpX = Join-Path $OutDir 'generate_emu_config.extracting'
try {
    if (Test-Path -LiteralPath $OutDir) { Remove-Item -LiteralPath $OutDir -Recurse -Force }
    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null

    Invoke-WebRequest -UseBasicParsing -Headers $headers -Uri $Url -OutFile $zip
    if (-not (Test-Path -LiteralPath $zip) -or (Get-Item -LiteralPath $zip).Length -eq 0) { throw 'Downloaded file is empty.' }

    $got = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($got -ne $Sha256.Trim().ToLowerInvariant()) {
        throw ('SHA-256 mismatch (expected {0}, got {1}).' -f $Sha256, $got)
    }
    Write-Host '[INFO] schema_parse.zip SHA-256 verified.'

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory($zip, $tmpX)
    if (-not (Test-Path -LiteralPath (Join-Path $tmpX 'generate_emu_config.exe'))) {
        throw 'generate_emu_config.exe not found at the root of schema_parse.zip.'
    }
    Move-Item -LiteralPath $tmpX -Destination $dest
    Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
    exit 0
} catch {
    Write-Host ('[ERROR] schema_parse download failed: ' + $_.Exception.Message)
    Remove-Item -LiteralPath $OutDir -Recurse -Force -ErrorAction SilentlyContinue
    exit 1
}
