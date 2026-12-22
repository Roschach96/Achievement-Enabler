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
#   -Mode Validate  -OutDir <root>\<version> -Version <version> -Sha256 <hex>
#       Exit 0 only if the cached install was validated by AE for exactly this
#       version + archive SHA-256 and is still intact, 1 otherwise.
#
#   -Mode FindCached -Root <...\gse_fork_tools> -ResultCmd <file.cmd>
#       Offline scan. Writes set "OP_GSE_CACHED=<version>" for the newest usable
#       install. Installs without a marker (extracted by hand with the offline
#       guide) only need generate_emu_config.exe and a non-empty _internal\.
#
#   -Mode Download  -Url <url> -Version <version> -Sha256 <hex> -OutDir <dir>
#       Downloads the zip, verifies its SHA-256, and extracts it (flat layout)
#       into <OutDir>\generate_emu_config\. An existing install is only replaced
#       once the new one is ready. IDs from existing top_owners_ids.txt lists
#       are merged into the new one. Exits 1 on any failure.
#
# Marker: <version>\ae_validated.json = version, archive SHA-256, SHA-256 of
# generate_emu_config.exe, and the size of every file in the archive.
# top_owners_ids.txt is left out - AE changes it on purpose.

param(
    [Parameter(Mandatory)] [ValidateSet('Check', 'Validate', 'FindCached', 'Download')] [string]$Mode,
    [string]$ManifestUrl,
    [string]$ResultCmd,
    [string]$Url,
    [string]$Version,
    [string]$Root,
    [string]$Sha256,
    [string]$OutDir
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$headers = @{ 'User-Agent' = 'AchievementEnablerSetup' }

$markerName = 'ae_validated.json'
$listName   = 'top_owners_ids.txt'

# Returns '' if the install in <TagDir> is usable, otherwise the reason it isn't.
# Without -ExpectVersion/-ExpectSha a missing marker is accepted.
function Get-InstallProblem([string]$TagDir, [string]$ExpectVersion, [string]$ExpectSha) {
    try {
        $gec = Join-Path $TagDir 'generate_emu_config'
        $exe = Join-Path $gec 'generate_emu_config.exe'
        $int = Join-Path $gec '_internal'
        if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { return 'generate_emu_config.exe is missing' }
        if ((Get-Item -LiteralPath $exe -Force).Length -eq 0)  { return 'generate_emu_config.exe is empty' }
        if (-not (Test-Path -LiteralPath $int -PathType Container)) { return '_internal folder is missing' }
        if (-not (Get-ChildItem -LiteralPath $int -Recurse -File -Force | Select-Object -First 1)) { return '_internal folder is empty' }

        $marker = Join-Path $TagDir $markerName
        if (-not (Test-Path -LiteralPath $marker)) {
            if ($ExpectVersion -or $ExpectSha) { return 'not validated by Achievement Enabler yet' }
            return ''
        }
        $m = [IO.File]::ReadAllText($marker) | ConvertFrom-Json
        if (-not $m.exe_sha256 -or -not $m.files) { return 'validation marker is damaged' }
        if ($ExpectVersion -and [string]$m.version -ne $ExpectVersion)   { return 'version differs from the validated one' }
        if ($ExpectSha -and [string]$m.zip_sha256 -ne $ExpectSha.Trim()) { return 'archive SHA-256 differs from the validated one' }
        foreach ($f in $m.files) {
            $fi = New-Object IO.FileInfo (Join-Path $gec $f.path)
            if (-not $fi.Exists)            { return ('{0} is missing' -f $f.path) }
            if ($fi.Length -ne [long]$f.size) { return ('{0} has a wrong size' -f $f.path) }
        }
        if ((Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash -ne [string]$m.exe_sha256) { return 'generate_emu_config.exe SHA-256 mismatch' }
        return ''
    } catch {
        return ('validation failed: ' + $_.Exception.Message)
    }
}

if ($Mode -eq 'Validate') {
    if (-not (Test-Path -LiteralPath $OutDir)) { exit 1 }
    $problem = Get-InstallProblem $OutDir $Version $Sha256
    if (-not $problem) { exit 0 }
    Write-Host ('[WARN] Cached GSE Tools {0} will be downloaded again: {1}.' -f $Version, $problem)
    exit 1
}

if ($Mode -eq 'FindCached') {
    if (-not (Test-Path -LiteralPath $Root)) { exit 1 }
    foreach ($d in @(Get-ChildItem -LiteralPath $Root -Directory | Sort-Object LastWriteTime -Descending)) {
        $problem = Get-InstallProblem $d.FullName '' ''
        if ($problem) {
            Write-Host ('[WARN] Cached GSE Tools {0} is not usable: {1}.' -f $d.Name, $problem)
            continue
        }
        $q = [char]34
        [IO.File]::WriteAllLines($ResultCmd, @('set ' + $q + 'OP_GSE_CACHED=' + $d.Name + $q), [Text.Encoding]::ASCII)
        exit 0
    }
    exit 1
}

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
$zip    = Join-Path $OutDir 'schema_parse.zip.download'
$dest   = Join-Path $OutDir 'generate_emu_config'
$tmpX   = Join-Path $OutDir 'generate_emu_config.extracting'
$marker = Join-Path $OutDir $markerName
try {
    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
    if (Test-Path -LiteralPath $tmpX) { Remove-Item -LiteralPath $tmpX -Recurse -Force }

    Invoke-WebRequest -UseBasicParsing -Headers $headers -Uri $Url -OutFile $zip
    if (-not (Test-Path -LiteralPath $zip) -or (Get-Item -LiteralPath $zip).Length -eq 0) { throw 'Downloaded file is empty.' }

    $sha = $Sha256.Trim().ToLowerInvariant()
    $got = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($got -ne $sha) {
        throw ('SHA-256 mismatch (expected {0}, got {1}).' -f $sha, $got)
    }
    Write-Host '[INFO] schema_parse.zip SHA-256 verified.'

    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    # File list comes from the archive, so anything an antivirus removes
    # during extraction is noticed too.
    $za = [IO.Compression.ZipFile]::OpenRead($zip)
    try {
        $files = @(foreach ($e in $za.Entries) {
            if ($e.Name -and $e.FullName -ne $listName) { [pscustomobject]@{ path = $e.FullName.Replace('/', '\'); size = $e.Length } }
        })
    } finally { $za.Dispose() }
    [IO.Compression.ZipFile]::ExtractToDirectory($zip, $tmpX)

    $newExe = Join-Path $tmpX 'generate_emu_config.exe'
    if (-not (Test-Path -LiteralPath $newExe)) {
        throw 'generate_emu_config.exe is missing after extraction (not at the root of schema_parse.zip, or removed by your antivirus).'
    }
    $info = [pscustomobject]@{
        version    = $Version
        zip_sha256 = $sha
        exe_sha256 = (Get-FileHash -LiteralPath $newExe -Algorithm SHA256).Hash.ToLowerInvariant()
        files      = $files
    }

    # Keep the IDs of every existing list (this version's and older ones).
    $newList = Join-Path $tmpX $listName
    $lists   = @($newList) + @(Get-ChildItem -LiteralPath (Split-Path -Parent $OutDir) -Directory |
                 ForEach-Object { Join-Path $_.FullName ('generate_emu_config\' + $listName) })
    $ids = @($lists | Where-Object { Test-Path -LiteralPath $_ } | ForEach-Object { [IO.File]::ReadAllLines($_) } |
             ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^[0-9]{17}$' } | Select-Object -Unique)
    if ($ids.Count) { [IO.File]::WriteAllText($newList, ($ids -join "`n") + "`n", [Text.Encoding]::ASCII) }

    Remove-Item -LiteralPath $marker -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Recurse -Force }
    Move-Item -LiteralPath $tmpX -Destination $dest
    [IO.File]::WriteAllText($marker, ($info | ConvertTo-Json -Depth 4 -Compress))

    $problem = Get-InstallProblem $OutDir $Version $sha
    if ($problem) { throw ($problem + ' right after installing - add ' + $env:SystemDrive + '\steamcmd to your antivirus exceptions.') }
    Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
    exit 0
} catch {
    Write-Host ('[ERROR] schema_parse download failed: ' + $_.Exception.Message)
    Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $tmpX -Recurse -Force -ErrorAction SilentlyContinue
    exit 1
}
