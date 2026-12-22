@echo off
REM download_helpers.bat
REM
REM Shared subroutines called from AchievementEnabler.bat as a normal batch
REM invocation with a mode name as the first argument - NOT via the
REM "call file.bat :Label" cross-file label-jump trick, which is unreliable
REM when the calling path contains spaces:
REM
REM   call "core\common\download_helpers.bat" FetchCoreTools GameFolder CacheDir
REM
REM No setlocal here on purpose: FetchCoreTools sets GBE_TAG/GSE_TAG/etc.
REM in the CALLER's environment, exactly like the original monolithic scripts did.

set "DH_MODE=%~1"
if /I "%DH_MODE%"=="FetchCoreTools" goto :FetchCoreTools
if /I "%DH_MODE%"=="FetchSelfUpdate" goto :FetchSelfUpdate
echo [ERROR] download_helpers.bat: unknown mode "%DH_MODE%"
exit /b 1

REM :DownloadGitHubAsset is an internal-only helper used by :FetchCoreTools
REM (plain same-file "call :DownloadGitHubAsset arg1 arg2 arg3 arg4") - it is
REM NOT reachable through the external mode dispatch above, so its %~1-%~4
REM below are unshifted.
:DownloadGitHubAsset
set "DL_OWNER=%~1"
set "DL_REPO=%~2"
set "DL_ASSET=%~3"
set "DL_CACHE_ROOT=%~4"
set "DL_RESULT_CMD=%TEMP%\gbe_download_result_%RANDOM%.cmd"
set "DL_SELECTED_PATH="
powershell -NoProfile -ExecutionPolicy Bypass -Command "$ErrorActionPreference = 'Stop'; $progressPreference = 'silentlyContinue'; $headers = @{ 'User-Agent' = 'AchievementEnablerSetup' }; $owner = $env:DL_OWNER; $repo = $env:DL_REPO; $asset = $env:DL_ASSET; $root = $env:DL_CACHE_ROOT; $resultCmd = $env:DL_RESULT_CMD; $repoDir = Join-Path $root $repo; if (-not (Test-Path -LiteralPath $repoDir)) { New-Item -ItemType Directory -Path $repoDir -Force | Out-Null }; function Set-Selected($path) { $q = [char]34; Set-Content -LiteralPath $resultCmd -Value ('set ' + $q + 'DL_SELECTED_PATH=' + $path + $q) -Encoding ASCII }; function Get-ReleasePath($release) { $tag = if ($release.tag_name) { [string]$release.tag_name } else { [string]$release.name }; $safeTag = ($tag.Split([IO.Path]::GetInvalidFileNameChars()) -join '_'); Join-Path (Join-Path $repoDir $safeTag) $asset }; function Try-Asset($release, $label) { $tagName = if ($release.tag_name) { [string]$release.tag_name } else { [string]$release.name }; $assetInfo = $release.assets | Where-Object { $_.name -eq $asset } | Select-Object -First 1; if (-not $assetInfo) { Write-Host ('[WARN] Asset {0} not found in {1} release {2}.' -f $asset, $label, $tagName); return $false }; $out = Get-ReleasePath $release; $outDir = Split-Path -Parent $out; $tmp = $out + '.download'; if (-not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }; Write-Host ('[INFO] Downloading {0} from {1} release {2}...' -f $asset, $label, $tagName); Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue; try { Invoke-WebRequest -Headers $headers -Uri $assetInfo.browser_download_url -OutFile $tmp; if ((Test-Path -LiteralPath $tmp) -and ((Get-Item -LiteralPath $tmp).Length -gt 0)) { Move-Item -LiteralPath $tmp -Destination $out -Force; Set-Selected $out; Get-ChildItem -LiteralPath $repoDir -Directory | Sort-Object LastWriteTime -Descending | Select-Object -Skip 1 | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue; Write-Host ('[INFO] Removed old cached version: {0}' -f $_.Name) }; return $true } } catch { Write-Host ('[WARN] {0} release download failed: {1}' -f $label, $_.Exception.Message) }; Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue; return $false }; try { $latest = Invoke-RestMethod -Headers $headers -Uri ('https://api.github.com/repos/{0}/{1}/releases/latest' -f $owner, $repo); if (Try-Asset $latest 'latest') { exit 0 }; $all = @(Invoke-RestMethod -Headers $headers -Uri ('https://api.github.com/repos/{0}/{1}/releases?per_page=10' -f $owner, $repo)); foreach ($release in $all) { if ($release.id -eq $latest.id) { continue }; if (Try-Asset $release 'previous') { exit 0 } } } catch { Write-Host ('[WARN] GitHub release lookup failed: {0}' -f $_.Exception.Message) }; $cached = Get-ChildItem -LiteralPath $repoDir -Filter $asset -Recurse -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1; if ($cached) { Write-Host ('[WARN] GitHub download failed. Using cached backup: {0}' -f $cached.FullName); Set-Selected $cached.FullName; exit 0 }; Write-Host ('[ERROR] Failed to download {0} from GitHub and no cached backup exists.' -f $asset); exit 1"
set "DL_ERROR=%errorlevel%"
if exist "%DL_RESULT_CMD%" (
    call "%DL_RESULT_CMD%"
    del "%DL_RESULT_CMD%" >nul 2>&1
)
set "DL_OWNER="
set "DL_REPO="
set "DL_ASSET="
set "DL_CACHE_ROOT="
set "DL_RESULT_CMD="
exit /b %DL_ERROR%

REM ==========================================================================
REM :FetchCoreTools  <GameFolder>  <CacheDir>
REM
REM Downloads/extracts GBE Fork ("release\", GitHub) and GSE Tools
REM ("generate_emu_config\", CHESIRE's fork via schema_parse - see GSE_MANIFEST_URL)
REM into <GameFolder>, using <CacheDir> as the persistent download cache.
REM Both adapters (Goldberg and Uplay R2) consume these same two folders, so
REM this only needs to run once regardless of which adapter is selected.
REM
REM Sets on return: GBE_TAG, GSE_TAG, and errorlevel (0 = ok, 1 = fatal).
REM ==========================================================================
:FetchCoreTools
set "FCT_GAME_FOLDER=%~2"
set "FCT_CACHE_DIR=%~3"
REM CHESIRE's generate_emu_config fork, published by JokerVerse as schema_parse.zip.
REM Fixed URL; each update gets a new version + SHA-256 in this manifest.
set "GSE_MANIFEST_URL=https://github.com/PSerban93/Achievements/raw/main/tools/schema_parse.version.json"
set "GSE_PAGE_URL=https://github.com/PSerban93/Achievements/tree/main/tools"

if not exist "%FCT_CACHE_DIR%" (
    mkdir "%FCT_CACHE_DIR%"
    if errorlevel 1 (
        echo [ERROR] Failed to create GitHub download cache: %FCT_CACHE_DIR%
        exit /b 1
    )
)

echo Checking for updates...
set "GBE_SKIP_DL=0"
set "GSE_SKIP_DL=0"
set "GBE_SKIP_EX=0"
set "GSE_SKIP_EX=0"
set "GBE_TAG="
set "GSE_TAG="
set "GBE_UNREACHABLE=0"
set "GSE_UNREACHABLE=0"

set "GBE_CACHE_DIR=%FCT_CACHE_DIR%"
powershell -NoProfile -ExecutionPolicy Bypass -Command "$h=@{'User-Agent'='AchievementEnablerSetup'}; $lines=@(); function Get-LatestTag($owner,$repo) { try { $r=Invoke-RestMethod -Headers $h -TimeoutSec 15 -Uri ('https://api.github.com/repos/{0}/{1}/releases/latest' -f $owner,$repo); $t=if($r.tag_name){$r.tag_name}else{$r.name}; return $t.Split([IO.Path]::GetInvalidFileNameChars()) -join '_' } catch { return $null } }; function Test-CachedTag($root,$repo,$tag,$extractedName) { if(-not $tag){return $false}; $d=Join-Path $root (Join-Path $repo $tag); $extracted=Join-Path $d $extractedName; if(-not(Test-Path -LiteralPath $extracted)){return $false}; return [bool](Get-ChildItem -LiteralPath $extracted -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1) }; $gbeLatest=Get-LatestTag 'Detanup01' 'gbe_fork'; $gbeOk=((Test-CachedTag $env:GBE_CACHE_DIR 'gbe_fork' $gbeLatest 'vs22\release') -and (Test-CachedTag $env:GBE_CACHE_DIR 'gbe_fork' $gbeLatest 'vs26\release')); Write-Host ('[INFO] GBE Fork  - latest: {0}  cached: {1}' -f $(if($gbeLatest){$gbeLatest}else{'unknown'}),$(if($gbeOk){'yes'}else{'no'})); if($gbeOk){$lines+='set GBE_SKIP_DL=1'; $lines+='set GBE_SKIP_EX=1'; $lines+=('set GBE_TAG='+$gbeLatest); $lines+=('set GBE_TAG_VS22='+$gbeLatest); $lines+=('set GBE_TAG_VS26='+$gbeLatest)}; if(-not $gbeLatest){$lines+='set GBE_UNREACHABLE=1'}; if($lines){[System.IO.File]::WriteAllLines($env:TEMP+'\gbe_skip.cmd',$lines,[System.Text.Encoding]::ASCII)}"

if exist "%TEMP%\gbe_skip.cmd" (
    call "%TEMP%\gbe_skip.cmd"
    del "%TEMP%\gbe_skip.cmd" >nul 2>&1
)

REM GSE Tools: "version" from schema_parse.version.json is the tag (opaque,
REM incl. its revision suffix) - cached as <CacheDir>\gse_fork_tools\<version>\.
set "GSE_LATEST="
set "GSE_ZIP_URL="
set "GSE_ZIP_SHA256="
set "GSE_CHECK_CMD=%TEMP%\ae_gse_check_%RANDOM%.cmd"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0schema_parse_gse.ps1" -Mode Check -ManifestUrl "%GSE_MANIFEST_URL%" -ResultCmd "%GSE_CHECK_CMD%"
if exist "%GSE_CHECK_CMD%" call "%GSE_CHECK_CMD%"
del "%GSE_CHECK_CMD%" >nul 2>&1
set "GSE_CHECK_CMD="
if not defined GSE_LATEST (
    echo [INFO] GSE Tools - latest: unknown  cached: no
    set "GSE_UNREACHABLE=1"
    goto :fct_gse_checked
)
set "GSE_TAG=%GSE_LATEST%"
set "GSE_CACHED_TXT=no"
REM Cached = generate_emu_config.exe + _internal\ intact, and version + SHA-256
REM match the install AE validated (see schema_parse_gse.ps1).
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0schema_parse_gse.ps1" -Mode Validate -OutDir "%FCT_CACHE_DIR%\gse_fork_tools\%GSE_LATEST%" -Version "%GSE_LATEST%" -Sha256 "%GSE_ZIP_SHA256%"
if not errorlevel 1 set "GSE_CACHED_TXT=yes"
if "%GSE_CACHED_TXT%"=="yes" set "GSE_SKIP_DL=1"
if "%GSE_CACHED_TXT%"=="yes" set "GSE_SKIP_EX=1"
echo [INFO] GSE Tools - latest: %GSE_LATEST%  cached: %GSE_CACHED_TXT%
:fct_gse_checked

if exist "%FCT_CACHE_DIR%\MissingLoader.txt" (
    echo [WARN] MissingLoader.txt found - forcing GBE Fork re-download/re-extract regardless of cached version.
    set "GBE_SKIP_DL=0"
    set "GBE_SKIP_EX=0"
)

set "FCT_UNREACHABLE=0"
if "%GBE_UNREACHABLE%"=="1" set "FCT_UNREACHABLE=1"
if "%GSE_UNREACHABLE%"=="1" set "FCT_UNREACHABLE=1"
if "%FCT_UNREACHABLE%"=="1" (
    call :OfflinePrompt
    if errorlevel 1 exit /b 1
)

if "%GBE_SKIP_DL%"=="1" echo [INFO] GBE Fork is up to date and already cached - skipping.
if "%GSE_SKIP_DL%"=="1" echo [INFO] GSE Tools is up to date and already cached - skipping.

set "SEVENZR_PATH="
REM 7zr is only needed for GBE Fork - schema_parse is a .zip.
if "%GBE_SKIP_EX%"=="1" goto :fct_skip_7zr
echo Downloading 7zr.exe...
call :DownloadGitHubAsset "ip7z" "7zip" "7zr.exe" "%FCT_CACHE_DIR%"
if errorlevel 1 (
    echo [ERROR] Failed to download 7zr.exe and no cached backup exists
    exit /b 1
)
set "SEVENZR_PATH=%DL_SELECTED_PATH%"
:fct_skip_7zr

if "%GBE_SKIP_DL%"=="0" (
    echo Downloading GBE Fork archive ^(VS2022 build^)...
    call :DownloadGitHubAsset "Detanup01" "gbe_fork" "emu-win-release-vs22.7z" "%FCT_CACHE_DIR%"
    if errorlevel 1 (
        echo [ERROR] Failed to download GBE Fork VS2022 archive and no cached backup exists
        exit /b 1
    )
    call set "GBE_ARCHIVE_PATH=%%DL_SELECTED_PATH%%"
    set "GBE_VARIANT=vs22"
    call :ExtractGbe
    if errorlevel 1 ( exit /b 1 )
    echo Downloading GBE Fork archive ^(VS2026 build^)...
    call :DownloadGitHubAsset "Detanup01" "gbe_fork" "emu-win-release-vs26.7z" "%FCT_CACHE_DIR%"
    if errorlevel 1 (
        echo [ERROR] Failed to download GBE Fork VS2026 archive and no cached backup exists
        exit /b 1
    )
    call set "GBE_ARCHIVE_PATH=%%DL_SELECTED_PATH%%"
    set "GBE_VARIANT=vs26"
    call :ExtractGbe
    if errorlevel 1 ( exit /b 1 )
) else (
    echo [INFO] GBE Fork already extracted - using cached files.
)
echo Selecting GBE Fork build based on Windows version...
set "GBE_SELECTED_VARIANT=vs22"
set "GBE_SELECT_CMD=%TEMP%\gbe_select.cmd"
del "%GBE_SELECT_CMD%" >nul 2>&1
powershell -NoProfile -ExecutionPolicy Bypass -Command "$v='vs22'; try { $k=Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop; $m=$k.CurrentMajorVersionNumber; if($null -eq $m){ $m=[Environment]::OSVersion.Version.Major }; if([int]$m -ge 10){ $v='vs26' } } catch { $v='vs22' }; $q=[char]34; Set-Content -LiteralPath $env:GBE_SELECT_CMD -Value ('set '+$q+'GBE_SELECTED_VARIANT='+$v+$q) -Encoding ASCII"
if exist "%GBE_SELECT_CMD%" (
    call "%GBE_SELECT_CMD%"
    del "%GBE_SELECT_CMD%" >nul 2>&1
)
if /I "%GBE_SELECTED_VARIANT%"=="vs26" (
    echo [INFO] Windows 10/11 detected - using VS2026 build.
) else (
    echo [INFO] Windows 10/11 not detected ^(or check failed^) - using VS2022 build.
)
set "GBE_SEL_TAG=%GBE_TAG_VS22%"
if /I "%GBE_SELECTED_VARIANT%"=="vs26" set "GBE_SEL_TAG=%GBE_TAG_VS26%"
set "GBE_TAG=%GBE_SEL_TAG%"
echo Copying GBE Fork files to game folder...
xcopy "%FCT_CACHE_DIR%\gbe_fork\%GBE_SEL_TAG%\%GBE_SELECTED_VARIANT%\release" "%FCT_GAME_FOLDER%\release\" /E /I /Y /Q

if "%GSE_SKIP_DL%"=="1" echo [INFO] GSE Tools already extracted - using cached files.
if "%GSE_SKIP_DL%"=="0" call :FetchGse
if "%GSE_SKIP_DL%"=="0" if errorlevel 1 exit /b 1
echo Copying GSE Tools files to game folder...
xcopy "%FCT_CACHE_DIR%\gse_fork_tools\%GSE_TAG%\generate_emu_config" "%FCT_GAME_FOLDER%\generate_emu_config\" /E /I /Y /Q
if not exist "%FCT_GAME_FOLDER%\generate_emu_config\generate_emu_config.exe" echo [WARN] generate_emu_config.exe is missing from the game folder - your antivirus may have removed it. Add the game folder to its exceptions.

set "MISSING_LOADER="
dir /S /B "%FCT_CACHE_DIR%\gbe_fork\steamclient_loader_x64.exe" >nul 2>&1
if errorlevel 1 set "MISSING_LOADER=%MISSING_LOADER% steamclient_loader_x64.exe"
dir /S /B "%FCT_CACHE_DIR%\gbe_fork\steamclient_loader_x86.exe" >nul 2>&1
if errorlevel 1 set "MISSING_LOADER=%MISSING_LOADER% steamclient_loader_x86.exe"
if defined MISSING_LOADER (
    echo.>"%FCT_CACHE_DIR%\MissingLoader.txt"
    echo [ERROR] Missing component^(s^):%MISSING_LOADER%
    echo [ERROR] Add %SystemDrive%\steamcmd to your Antivirus exception list, then rerun this script.
    exit /b 1
) else (
    if exist "%FCT_CACHE_DIR%\MissingLoader.txt" del /Q "%FCT_CACHE_DIR%\MissingLoader.txt"
)

echo GitHub download cache kept at %FCT_CACHE_DIR%
exit /b 0

REM :ExtractGbe is an internal-only helper used by :FetchCoreTools,
REM called via plain same-file "call :Label" (not reachable through the
REM external mode dispatch at the top). It runs as its own batch statement,
REM so %GBE_ARCHIVE_PATH% / %DL_SELECTED_PATH% etc. are expanded fresh at
REM execution time - avoiding the classic "()-block expands all %VAR% once,
REM before any command inside it runs" trap that caused an empty archive
REM path to be passed to 7-Zip when this logic lived inline inside the
REM if(...) ( ... ) block above.
:ExtractGbe
for %%P in ("%GBE_ARCHIVE_PATH%\..") do set "GBE_TAG=%%~nxP"
if /I "%GBE_VARIANT%"=="vs22" set "GBE_TAG_VS22=%GBE_TAG%"
if /I "%GBE_VARIANT%"=="vs26" set "GBE_TAG_VS26=%GBE_TAG%"
echo Extracting GBE Fork ^(%GBE_VARIANT%^) to cache...
"%SEVENZR_PATH%" x -y "%GBE_ARCHIVE_PATH%" -o"%FCT_CACHE_DIR%\gbe_fork\%GBE_TAG%\%GBE_VARIANT%"
if errorlevel 1 (
    echo [ERROR] Extraction failed
    exit /b 1
)
del "%GBE_ARCHIVE_PATH%" >nul 2>&1
exit /b 0

REM :FetchGse - internal-only. Downloads schema_parse.zip, verifies its
REM SHA-256 and extracts it into <CacheDir>\gse_fork_tools\<GSE_TAG>\generate_emu_config\
REM (all done by schema_parse_gse.ps1 - no 7zr needed).
REM Download/verify failure -> falls back to the newest valid cached tag, if any.
:FetchGse
echo Downloading GSE Tools ^(CHESIRE's generate_emu_config, schema_parse %GSE_TAG%^)...
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0schema_parse_gse.ps1" -Mode Download -Url "%GSE_ZIP_URL%" -Version "%GSE_TAG%" -Sha256 "%GSE_ZIP_SHA256%" -OutDir "%FCT_CACHE_DIR%\gse_fork_tools\%GSE_TAG%"
if errorlevel 1 goto :fg_failed
REM New version is in place - drop every other gse_fork_tools\<tag>\ folder
REM (incl. the old Pixeldrain YYYY_MM_DD and GitHub 2026_02_16 ones).
for /d %%D in ("%FCT_CACHE_DIR%\gse_fork_tools\*") do if /I not "%%~nxD"=="%GSE_TAG%" (
    rmdir /S /Q "%%D" >nul 2>&1
    echo [INFO] Removed old cached version: %%~nxD
)
exit /b 0
:fg_failed
call :FindCachedTags
if not defined OP_GSE_CACHED (
    echo [ERROR] Failed to download GSE Tools ^(schema_parse^) and no cached copy exists
    exit /b 1
)
echo [WARN] schema_parse download failed. Using cached GSE Tools %OP_GSE_CACHED%.
set "GSE_TAG=%OP_GSE_CACHED%"
exit /b 0

REM ==========================================================================
REM :OfflinePrompt / :FindCachedTags / :OfflineGuide - internal-only helpers
REM used by :FetchCoreTools when the GitHub "latest release" lookup failed
REM for GBE Fork and/or GSE Tools (GBE_UNREACHABLE / GSE_UNREACHABLE = 1).
REM
REM   cached copy found -> 1 use cached, 2 open GitHub + guide, 3 exit
REM   no cached copy    -> 1 open GitHub + guide, 2 exit
REM
REM After the guide the user can re-check the cache; a valid copy found then
REM is used straight away. Returns errorlevel 1 if the user chose to exit.
REM ==========================================================================
:OfflinePrompt
set "OP_AFTER_GUIDE=0"
echo.
if "%GBE_UNREACHABLE%"=="1" echo [WARN] Could not reach GitHub to check the latest GBE Fork release.
if "%GSE_UNREACHABLE%"=="1" echo [WARN] Could not read schema_parse.version.json to check the latest GSE Tools version.
:op_recheck
call :FindCachedTags
set "OP_CACHE_OK=1"
if "%GBE_UNREACHABLE%"=="1" if not defined OP_GBE_CACHED set "OP_CACHE_OK=0"
if "%GSE_UNREACHABLE%"=="1" if not defined OP_GSE_CACHED set "OP_CACHE_OK=0"
echo.
if "%OP_CACHE_OK%"=="1" goto :op_have_cache
if "%OP_AFTER_GUIDE%"=="1" echo [WARN] Still no valid cached copy found - check the folder layout in the guide.
echo No usable cached version was found.
echo   1. Open the download page(s) with an install guide
echo   2. Exit
choice /C 12 /N /M "Select an option (1-2): "
if errorlevel 2 goto :op_exit
goto :op_github

:op_have_cache
if "%GBE_UNREACHABLE%"=="1" echo [INFO] Cached GBE Fork found:  %OP_GBE_CACHED%
if "%GSE_UNREACHABLE%"=="1" echo [INFO] Cached GSE Tools found: %OP_GSE_CACHED%
if "%OP_AFTER_GUIDE%"=="1" goto :op_use_cache
echo   1. Use the cached version
echo   2. Open the download page(s) with an install guide
echo   3. Exit
choice /C 123 /N /M "Select an option (1-3): "
if errorlevel 3 goto :op_exit
if errorlevel 2 goto :op_github

:op_use_cache
if not "%GBE_UNREACHABLE%"=="1" goto :op_use_gse
set "GBE_SKIP_DL=1"
set "GBE_SKIP_EX=1"
set "GBE_TAG=%OP_GBE_CACHED%"
set "GBE_TAG_VS22=%OP_GBE_CACHED%"
set "GBE_TAG_VS26=%OP_GBE_CACHED%"
echo [INFO] Using cached GBE Fork %OP_GBE_CACHED%.
:op_use_gse
if not "%GSE_UNREACHABLE%"=="1" exit /b 0
set "GSE_SKIP_DL=1"
set "GSE_SKIP_EX=1"
set "GSE_TAG=%OP_GSE_CACHED%"
echo [INFO] Using cached GSE Tools %OP_GSE_CACHED%.
exit /b 0

:op_github
if "%GBE_UNREACHABLE%"=="1" start "" "https://github.com/Detanup01/gbe_fork/releases/latest"
if "%GSE_UNREACHABLE%"=="1" start "" "%GSE_PAGE_URL%"
call :OfflineGuide
set "OP_AFTER_GUIDE=1"
echo   1. Re-check the cache (after extracting the files)
echo   2. Exit
choice /C 12 /N /M "Select an option (1-2): "
if errorlevel 2 goto :op_exit
goto :op_recheck

:op_exit
echo [INFO] Exiting at user request.
exit /b 1

REM Offline cache scan: newest tag folder (by LastWriteTime) whose expected
REM sub-folders exist and contain files (GBE Fork, same rule as Test-CachedTag
REM above) or that passes schema_parse_gse.ps1 -Mode FindCached (GSE Tools).
REM Sets OP_GBE_CACHED / OP_GSE_CACHED (empty if none).
:FindCachedTags
set "OP_GBE_CACHED="
set "OP_GSE_CACHED="
set "OP_CMD=%TEMP%\ae_cached_tags_%RANDOM%.cmd"
powershell -NoProfile -ExecutionPolicy Bypass -Command "$root=$env:FCT_CACHE_DIR; $q=[char]34; function Test-Sub($repo,$tag,$sub) { $p=Join-Path (Join-Path (Join-Path $root $repo) $tag) $sub; if(-not(Test-Path -LiteralPath $p)){return $false}; return [bool](Get-ChildItem -LiteralPath $p -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1) }; function Get-Newest($repo,$subs) { $b=Join-Path $root $repo; if(-not(Test-Path -LiteralPath $b)){return $null}; foreach($d in @(Get-ChildItem -LiteralPath $b -Directory -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)) { $ok=$true; foreach($s in $subs){ if(-not(Test-Sub $repo $d.Name $s)){$ok=$false; break} }; if($ok){return $d.Name} }; return $null }; $l=@(); $g=Get-Newest 'gbe_fork' @('vs22\release','vs26\release'); if($g){$l+=('set '+$q+'OP_GBE_CACHED='+$g+$q)}; if($l){[System.IO.File]::WriteAllLines($env:OP_CMD,$l,[System.Text.Encoding]::ASCII)}"
if exist "%OP_CMD%" call "%OP_CMD%"
del "%OP_CMD%" >nul 2>&1
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0schema_parse_gse.ps1" -Mode FindCached -Root "%FCT_CACHE_DIR%\gse_fork_tools" -ResultCmd "%OP_CMD%"
if exist "%OP_CMD%" call "%OP_CMD%"
del "%OP_CMD%" >nul 2>&1
set "OP_CMD="
exit /b 0

REM Step-by-step manual install guide matching the layout :ExtractGbe /
REM schema_parse_gse.ps1 produce. Only shows the section(s) for unreachable tools.
:OfflineGuide
set "OG_7ZR="
for /f "delims=" %%F in ('dir /S /B "%FCT_CACHE_DIR%\7zip\7zr.exe" 2^>nul') do set "OG_7ZR=%%F"
echo.
echo ==========================================================================
echo  MANUAL INSTALL GUIDE - match Achievement Enabler's cache layout
echo ==========================================================================
echo  Cache folder:  %FCT_CACHE_DIR%
echo  [TAG] below = the release tag shown at the top of the GitHub release
echo  page, e.g. release-2026_09_27. Characters not allowed in folder names
echo  must be replaced with _ .
echo.
echo  Tip: add %SystemDrive%\steamcmd to your antivirus exceptions BEFORE
echo  extracting, or the steamclient loader files may get quarantined.
echo.
if defined OG_7ZR echo  To extract .7z files you can use 7-Zip, or the cached 7zr.exe:
if defined OG_7ZR echo    "%OG_7ZR%" x "ARCHIVE.7z" -o"TARGET FOLDER"
if not defined OG_7ZR echo  To extract .7z files you need 7-Zip: https://www.7-zip.org/
echo.
if not "%GBE_UNREACHABLE%"=="1" goto :og_gse
echo  --- GBE Fork  [github.com/Detanup01/gbe_fork] -------------------------
echo   1. Under "Assets", download BOTH:
echo        emu-win-release-vs22.7z
echo        emu-win-release-vs26.7z
echo   2. Create these two folders:
echo        %FCT_CACHE_DIR%\gbe_fork\[TAG]\vs22
echo        %FCT_CACHE_DIR%\gbe_fork\[TAG]\vs26
echo   3. Extract emu-win-release-vs22.7z into the vs22 folder,
echo      and emu-win-release-vs26.7z into the vs26 folder.
echo   4. Check the result - it must look exactly like this:
echo        ...\gbe_fork\[TAG]\vs22\release\regular\x64\
echo        ...\gbe_fork\[TAG]\vs22\release\steamclient_experimental\
echo        ...\gbe_fork\[TAG]\vs26\release\regular\x64\
echo      NOT ...\vs22\release\release\  and NOT ...\vs22\emu-win-release-vs22\release\
echo.
:og_gse
if not "%GSE_UNREACHABLE%"=="1" goto :og_end
echo  --- GSE Tools  [PSerban93/Achievements tools - CHESIRE's fork] --------
echo   1. Download schema_parse.zip and open schema_parse.version.json.
echo   2. Create this folder, [VERSION] = the "version" value exactly
echo      as written in the .json ^(e.g. 2026-12-20.1^):
echo        %FCT_CACHE_DIR%\gse_fork_tools\[VERSION]\generate_emu_config
echo   3. Extract schema_parse.zip into that generate_emu_config folder.
echo   4. Check the result - it must look exactly like this:
echo        ...\gse_fork_tools\[VERSION]\generate_emu_config\generate_emu_config.exe
echo        ...\gse_fork_tools\[VERSION]\generate_emu_config\_internal\
echo      NOT ...\generate_emu_config\schema_parse\generate_emu_config.exe
echo.
:og_end
echo  When done, come back here and press 1 to re-check.
echo ==========================================================================
echo.
set "OG_7ZR="
exit /b 0

REM ==========================================================================
REM :FetchSelfUpdate  <Tag>  <AE_STATE_DIR>  <BackupFolder>
REM
REM Downloads the project's own release .exe (or its zip if it has none) (Roschach96/Achievement-Enabler,
REM tag <Tag>) into <AE_STATE_DIR>\<Tag>\, extracts it there, then mirrors
REM that extracted folder into <BackupFolder>. <AE_STATE_DIR>\<Tag>\ is what
REM the orchestrator's update check treats as "the currently installed
REM version" from then on - same idea as the GBE Fork / GSE Tools caches
REM above, just for the project's own release instead of a dependency's.
REM
REM Sets on return: errorlevel (0 = ok, 1 = fatal).
REM ==========================================================================
:FetchSelfUpdate
set "FSU_TAG=%~2"
set "FSU_STATE_DIR=%~3"
set "FSU_BACKUP_DIR=%~4"

if not defined FSU_TAG (
    echo [ERROR] FetchSelfUpdate: no tag given
    exit /b 1
)

set "FSU_TAG_DIR=%FSU_STATE_DIR%\%FSU_TAG%"
if not exist "%FSU_TAG_DIR%" md "%FSU_TAG_DIR%" >nul 2>&1

set "FSU_ZIP=%FSU_TAG_DIR%\source.zip"
set "FSU_UNZIP=%FSU_TAG_DIR%\_unzip"
set "FSU_PS1=%TEMP%\ae_fetch_self_update.ps1"

REM Written line-by-line with individual >> appends (no enclosing parens)
REM so cmd.exe's block parser never has to deal with PowerShell's own
REM parens/braces at all - only the .ps1 file interprets those.
del "%FSU_PS1%" >nul 2>&1
>>"%FSU_PS1%" echo $ErrorActionPreference = 'Stop'
>>"%FSU_PS1%" echo $progressPreference = 'silentlyContinue'
>>"%FSU_PS1%" echo $h = @{'User-Agent'='AchievementEnablerSetup'}
>>"%FSU_PS1%" echo try {
>>"%FSU_PS1%" echo     $rel = Invoke-RestMethod -Headers $h -Uri (('https://api.github.com/repos/Roschach96/Achievement-Enabler/releases/tags/{0}') -f $env:FSU_TAG)
>>"%FSU_PS1%" echo     $exe = $rel.assets ^| Where-Object { $_.name -like '*.exe' } ^| Select-Object -First 1
>>"%FSU_PS1%" echo     if ($exe) {
>>"%FSU_PS1%" echo         New-Item -ItemType Directory -Force -Path $env:FSU_UNZIP ^| Out-Null
>>"%FSU_PS1%" echo         Invoke-WebRequest -Headers $h -Uri $exe.browser_download_url -OutFile (Join-Path $env:FSU_UNZIP $exe.name)
>>"%FSU_PS1%" echo         exit 0
>>"%FSU_PS1%" echo     }
>>"%FSU_PS1%" echo     $asset = $rel.assets ^| Where-Object { $_.name -like '*.zip' } ^| Select-Object -First 1
>>"%FSU_PS1%" echo     $uri = if ($asset) { $asset.browser_download_url } else { $rel.zipball_url }
>>"%FSU_PS1%" echo     Invoke-WebRequest -Headers $h -Uri $uri -OutFile $env:FSU_ZIP
>>"%FSU_PS1%" echo     Expand-Archive -LiteralPath $env:FSU_ZIP -DestinationPath $env:FSU_UNZIP -Force
>>"%FSU_PS1%" echo } catch {
>>"%FSU_PS1%" echo     Write-Host ('[ERROR] ' + $_.Exception.Message)
>>"%FSU_PS1%" echo     exit 1
>>"%FSU_PS1%" echo }

echo Downloading Achievement Enabler %FSU_TAG%...
powershell -NoProfile -ExecutionPolicy Bypass -File "%FSU_PS1%"
if errorlevel 1 (
    del "%FSU_PS1%" >nul 2>&1
    echo [ERROR] Failed to download or extract release %FSU_TAG%
    exit /b 1
)
del "%FSU_PS1%" >nul 2>&1
del "%FSU_ZIP%" >nul 2>&1

REM Handle both possible zip shapes: a release asset zip usually has files
REM directly at its root; GitHub's auto-generated source zipball wraps
REM everything in a single "Achievement-Enabler-<tag>" folder instead.
set "FSU_WRAPPER="
set "FSU_ENTRY_COUNT="
for /f "delims=" %%C in ('dir /B "%FSU_UNZIP%" 2^>nul ^| find /C /V ""') do set "FSU_ENTRY_COUNT=%%C"
if "%FSU_ENTRY_COUNT%"=="1" (
    for /d %%D in ("%FSU_UNZIP%\*") do set "FSU_WRAPPER=%%D"
)
if defined FSU_WRAPPER (
    xcopy "%FSU_WRAPPER%" "%FSU_TAG_DIR%\" /E /I /Y /Q >nul
) else (
    xcopy "%FSU_UNZIP%" "%FSU_TAG_DIR%\" /E /I /Y /Q >nul
)
rmdir /S /Q "%FSU_UNZIP%" >nul 2>&1

if not defined FSU_BACKUP_DIR goto :fsu_skip_backup_copy
if not exist "%FSU_BACKUP_DIR%" md "%FSU_BACKUP_DIR%" >nul 2>&1
echo Copying to Backup folder: %FSU_BACKUP_DIR%
xcopy "%FSU_TAG_DIR%" "%FSU_BACKUP_DIR%\" /E /I /Y /Q >nul
if errorlevel 1 (
    echo [ERROR] Copy to Backup folder failed
    exit /b 1
)
del /S /Q "%FSU_BACKUP_DIR%\dummy_account.txt.example" >nul 2>&1
del /Q "%FSU_BACKUP_DIR%\LICENSE" >nul 2>&1
rmdir /S /Q "%FSU_BACKUP_DIR%\.github" >nul 2>&1
goto :fsu_backup_copy_done
:fsu_skip_backup_copy
echo [WARN] No Backup folder set - skipping copy step.
:fsu_backup_copy_done

REM Only now that the new version is fully extracted (and copied to the
REM Backup folder, if one is set) do we remove older %FSU_STATE_DIR%\<tag>
REM folders, so a failed download/extract/copy never leaves zero versions
REM on disk.
for /d %%D in ("%FSU_STATE_DIR%\*") do (
    if /I not "%%~nxD"=="%FSU_TAG%" rmdir /S /Q "%%D" >nul 2>&1
)
exit /b 0