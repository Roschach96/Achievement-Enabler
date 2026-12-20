@echo off
setlocal EnableDelayedExpansion
set "AE_VERSION=V6.5"

REM ============================================================================
REM DEBUG LOGGING TOGGLE
REM Change the very first line of this file from "@echo off" to "@echo on" to
REM turn on debug mode: the whole run (every batch command + all PowerShell
REM output) is teed to AE_log.txt next to this .bat, and AE_DEBUG=1 is exported
REM so the .ps1 steps can write their own logs too. Leave it as "@echo off" for
REM normal, quiet operation. Detection reads line 1 of this file, so it is
REM locale-independent (does not rely on the "ECHO is on/off" message).
REM ============================================================================
set "AE_DEBUG="
set "AE_SELF=%~f0"
set "AE_SELF_DIR=%~dp0"
for /f "usebackq delims=" %%L in ("%~f0") do set "AE_FIRSTLINE=%%L" & goto :ae_dbg_checked
:ae_dbg_checked
set "AE_FL=!AE_FIRSTLINE!"
echo/!AE_FL!| findstr /i /b /c:"@echo on" >nul && set "AE_DEBUG=1"

if defined AE_DEBUG if not defined AE_LOG_ACTIVE (
    set "AE_LOG_FILE=!AE_SELF_DIR!AE_log.txt"
    set "AE_LOG_ACTIVE=1"
    echo [DEBUG] Debug mode ON - logging this run to "!AE_LOG_FILE!"
    cmd /c ""!AE_SELF!" %*" 2>&1 | powershell -NoProfile -ExecutionPolicy Bypass -Command "$r=[Console]::In; $o=[Console]::Out; $w=New-Object IO.StreamWriter($env:AE_LOG_FILE,$false,(New-Object Text.UTF8Encoding($true))); $w.AutoFlush=$true; $b=New-Object char[] 4096; while(($n=$r.Read($b,0,$b.Length)) -gt 0){ $o.Write($b,0,$n); $o.Flush(); $w.Write($b,0,$n) }; $w.Close()"
    exit /b !errorlevel!
)

REM ============================================================================
REM AchievementEnabler.bat
REM
REM Single entry point that replaces the old separate Goldberg/ColdClient and
REM Uplay R2 semi-auto setup scripts. Shared steps (download tools, detect
REM AppID, fetch the Steam manifest, parse launch args, generate achievement
REM data, Achievement Watcher export, Jokerverse export, cleanup) run exactly
REM once here. Everything that differs between emulators lives in
REM adapters\<id>\ and is invoked through five fixed hooks:
REM
REM   find_paths.ps1                    - locate the game exe + loader DLL
REM   write_config.ps1                  - write the emulator's own config files
REM   modify_joker_json.ps1             - fill in the Jokerverse Achievements JSON
REM   generate_achievement_percentages.ps1 - global unlock % (shared call signature)
REM   make_shortcut.ps1                 - create the desktop shortcut
REM
REM The Steam-schema chain (dummy credentials, steam_appid.txt/Steam Store
REM AppID lookup, SteamCMD manifest fetch, generate_emu_config achievement
REM data) is Steam-only. It is skipped entirely whenever AE_STEAM_SCHEMA=0,
REM which is set right after adapter selection for any non-Steam adapter:
REM   - gog_universelan looks up its own GOG App ID (rootGameId) from goggame-*.info
REM     inside modify_joker_json.ps1
REM   - epic_nemirtingas_epic_emulator looks up its Epic namespace/sandboxId
REM     from egdata.app inside write_config.ps1
REM Both handle their own achievement data separately.
REM
REM To support a new emulator later: add adapters\<new_id>\ with those five
REM scripts, an adapter.json (id/name/priority/detect.asset_folder_glob), and
REM a GameSample.json. If it also has no Steam schema, add one line next to
REM the other AE_STEAM_SCHEMA=0 assignments below. Nothing else in this file
REM needs to change.
REM ============================================================================

set "TOOLS_DIR=%~dp0"
pushd "%TOOLS_DIR%"
if errorlevel 1 (
    echo [ERROR] Could not switch to script folder: !TOOLS_DIR!
    echo [ERROR] If the folder path contains "^!", rename it to remove that character.
    pause
    exit /b 1
)
set "gameFolder=%CD%"
set "CORE_DIR=%TOOLS_DIR%core"
set "COMMON_DIR=%CORE_DIR%\common"
set "ADAPTERS_ROOT=%TOOLS_DIR%adapters"

goto :main

REM --- Run generate_emu_config (CHESIRE's fork) with -aw. It writes its
REM     "output" folder relative to the CURRENT directory, so run it from inside
REM     generate_emu_config to keep output out of the game root.
:RunGec
REM     If Steam's login servers are down it asks "Steam is down. Keep
REM     retrying? [y/n]" - "n" is piped in so it never waits for the user.
REM     core\common\run_gec.ps1 runs it, echoes its output live and follows
REM     its phase lines ([CM] connect / secure_channel / generating info /
REM     done) and, through -conlog, connection_log.txt (login ok/failed - a
REM     failed login goes to the fallbacks at once). Product info only counts
REM     as ready once it is confirmed on disk (a fresh, valid
REM     output\<appid>\info\product_info.json or app_details.json) -
REM     "generating info" is printed before the request runs.
REM     GEC_LOGIN_TIMEOUT_SEC (90s) is the MAXIMUM allowance for connect +
REM     login + product info; AE moves on as soon as that phase is reached,
REM     and an early exit before it is taken immediately as a failure.
REM     Generation then gets its OWN budget, GEC_TOTAL_TIMEOUT_SEC (10 min),
REM     counted from when product info was confirmed. The generator's real
REM     exit code and its achievements.json decide the result: a non-zero
REM     exit with a usable schema keeps that output (errorlevel 1); a
REM     timeout, an early exit or a failed run with no usable schema
REM     (errorlevel 3-6) sets GEC_TIMED_OUT=1 and AE goes to the keyless
REM     fallbacks. A timings line is printed so the budgets can be tuned.
set "GEC_TIMED_OUT="
if not defined GEC_LOGIN_TIMEOUT_SEC set "GEC_LOGIN_TIMEOUT_SEC=90"
if not defined GEC_TOTAL_TIMEOUT_SEC set "GEC_TOTAL_TIMEOUT_SEC=600"
pushd generate_emu_config
REM A leftover output folder (e.g. from an aborted run) would look like a
REM successful login, so start clean.
if exist "output\%gameAppID%" rmdir /S /Q "output\%gameAppID%"
powershell -NoProfile -ExecutionPolicy Bypass -File "%COMMON_DIR%\run_gec.ps1" -AppId "%gameAppID%" -LoginTimeoutSec %GEC_LOGIN_TIMEOUT_SEC% -TotalTimeoutSec %GEC_TOTAL_TIMEOUT_SEC%
if errorlevel 3 set "GEC_TIMED_OUT=1"
popd
goto :eof

REM --- Validates !GEC_STEAM_SETTINGS!\achievements.json (core\common\
REM     check_ach_schema.ps1). Sets ACH_SCHEMA_OK=1 if it is a usable schema.
REM     A present but unusable file (empty, malformed, no valid entry) is
REM     renamed to achievements.json.invalid.
:CheckAchSchema
set "ACH_SCHEMA_OK=0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%COMMON_DIR%\check_ach_schema.ps1" -Path "%gameFolder%\!GEC_STEAM_SETTINGS!\achievements.json"
set "ACH_SCHEMA_RC=!errorlevel!"
if "!ACH_SCHEMA_RC!"=="0" set "ACH_SCHEMA_OK=1"
if "!ACH_SCHEMA_RC!"=="2" (
    move /Y "%gameFolder%\!GEC_STEAM_SETTINGS!\achievements.json" "%gameFolder%\!GEC_STEAM_SETTINGS!\achievements.json.invalid" >nul 2>&1
)
goto :eof

REM ============================================================================
:main
REM ============================================================================

echo ========================================
echo    Achievement Enabler
echo ========================================
echo.
echo This tool patches a game folder to enable achievements.
echo.

REM ========================================
REM Kick off the update check in the background - non-blocking.
REM Compares the hardcoded AE_VERSION against the GitHub release tags.
REM ========================================
set "AE_STATE_DIR=%SystemDrive%\steamcmd\_AchievementEnabler"
if not exist "%AE_STATE_DIR%" md "%AE_STATE_DIR%" >nul 2>&1

REM Migrate a legacy dummy_account.txt sitting next to the .bat into
REM %AE_STATE_DIR% (the only location read from now on).
if exist "%TOOLS_DIR%dummy_account.txt" (
    copy /Y "%TOOLS_DIR%dummy_account.txt" "%AE_STATE_DIR%\dummy_account.txt" >nul
    echo [INFO] Copied dummy_account.txt to %AE_STATE_DIR%
)

REM ========================================
REM Backup folder: where the updater copies the latest downloaded
REM release. Asked once, then cached in a config file.
REM ========================================
set "AE_BACKUP_CONFIG=%AE_STATE_DIR%\backup_folder.cfg"
set "AE_BACKUP_DIR="
if exist "%AE_BACKUP_CONFIG%" (
    for /f "usebackq delims=" %%B in ("%AE_BACKUP_CONFIG%") do set "AE_BACKUP_DIR=%%B"
)
if not defined AE_BACKUP_DIR (
    echo.
    set /p "AE_BACKUP_DIR=Enter the Backup folder for Achievement Enabler (used to keep/update your copy of the script): "
    if not defined AE_BACKUP_DIR (
        echo [ERROR] A Backup folder is required. Rerun the script and provide one.
        pause
        exit /b 1
    )
    call :SaveBackupDir
)
goto :after_backup_dir_setup

:SaveBackupDir
if not exist "!AE_BACKUP_DIR!" md "!AE_BACKUP_DIR!" >nul 2>&1
>"%AE_BACKUP_CONFIG%" echo !AE_BACKUP_DIR!
exit /b 0
:after_backup_dir_setup

set "UPDATE_RESULT_CMD=%AE_STATE_DIR%\ae_update_check_result.cmd"
set "UPDATE_CHANGELOG_FILE=%AE_STATE_DIR%\ae_update_changelog.txt"
set "UPDATE_LOG=%AE_STATE_DIR%\ae_update_check.log"
if exist "%UPDATE_RESULT_CMD%" del /Q "%UPDATE_RESULT_CMD%" >nul 2>&1
set "UPDATE_SKIP_FILE=%AE_STATE_DIR%\Achievement Enabler skipped versions.txt"

echo [INFO] Version: %AE_VERSION%
echo.

set "UC_PY="
set "UC_PY_ARG="
where py >nul 2>&1 && (set "UC_PY=py" & set "UC_PY_ARG=-3")
if not defined UC_PY (
    where python >nul 2>&1 && set "UC_PY=python"
)
set "UC_STARTED=0"

REM ========================================
REM Throttle: only run the update check if it has not run in the last
REM %UPDATE_CHECK_INTERVAL_HOURS% hours. The stamp file's last-write
REM time is the record of the previous check.
REM ========================================
set "UPDATE_CHECK_INTERVAL_HOURS=1"
set "UPDATE_STAMP_FILE=%AE_STATE_DIR%\last_update_check.txt"
set "UC_DUE=1"
if exist "%UPDATE_STAMP_FILE%" (
    for /f "delims=" %%A in ('powershell -NoProfile -Command "if([DateTime]::UtcNow -lt (Get-Item -LiteralPath '%UPDATE_STAMP_FILE%').LastWriteTimeUtc.AddHours(%UPDATE_CHECK_INTERVAL_HOURS%)){'0'}else{'1'}"') do set "UC_DUE=%%A"
)

if defined UC_PY if "%UC_DUE%"=="1" (
    echo.
    echo [INFO] Checking for Achievement Enabler updates...
    REM "call": under Achievement_Enabler.exe "py" is a .cmd shim, and a .cmd
    REM started without "call" would end this script instead of returning.
    call "%UC_PY%" %UC_PY_ARG% "%COMMON_DIR%\check_update.py" --current-tag "%AE_VERSION%" --result-file "%UPDATE_RESULT_CMD%" --changelog-file "%UPDATE_CHANGELOG_FILE%" --skip-file "%UPDATE_SKIP_FILE%" >"%UPDATE_LOG%" 2>&1
    set "UC_STARTED=1"
    >"%UPDATE_STAMP_FILE%" echo %DATE% %TIME%
)
if defined UC_PY if not "%UC_DUE%"=="1" echo [INFO] Skipping update check ^(last checked within %UPDATE_CHECK_INTERVAL_HOURS%h^).
set "UC_PY="
set "UC_PY_ARG="

REM ========================================
REM Collect the update-check result.
REM ========================================
if "%UC_STARTED%"=="1" (
    if exist "%UPDATE_RESULT_CMD%" (
        call "%UPDATE_RESULT_CMD%"
        del "%UPDATE_RESULT_CMD%" >nul 2>&1
    )
)
if defined UPDATE_AVAILABLE (
    echo.
    echo [UPDATE] !UPDATE_COUNT! release^(s^) newer than this script were found:
    if defined CHANGELOG_FILE if exist "!CHANGELOG_FILE!" (
        echo.
        type "!CHANGELOG_FILE!"
        echo -----------------------------
    )
    choice /C YNS /N /M "Download and update now? (Y)es, (N)o, or (S)kip these versions: "
    set "AE_UPDATE_CHOICE=!errorlevel!"
    if "!AE_UPDATE_CHOICE!"=="3" call :SkipUpdateVersions
    if "!AE_UPDATE_CHOICE!"=="1" call :ApplyUpdate
)

if not exist "%SystemDrive%\steamcmd" mkdir "%SystemDrive%\steamcmd"

REM ========================================
REM Third-party adapter files (steamstub DLLs, Uplay R1/R2 packs, Origin
REM Emulator / Unwrapper) are read from %AE_STATE_DIR%\adapters\<adapter id>\
REM first (never in the .exe or on GitHub) and copied into this run's
REM adapters\. Anything not there is still used from adapters\<adapter id>\
REM next to the .bat, as before.
REM ========================================
powershell -NoProfile -ExecutionPolicy Bypass -File "%COMMON_DIR%\sync_thirdparty_adapters.ps1" -StateDir "%AE_STATE_DIR%" -AdaptersRoot "%ADAPTERS_ROOT%"

REM ========================================
REM Setup checklist: AE files, third-party adapter files, path, write
REM access, Python, GitHub, tracker app. Exit 1 = at least one hard failure.
REM ========================================
powershell -NoProfile -ExecutionPolicy Bypass -File "%COMMON_DIR%\preflight_check.ps1" -GameFolder "%gameFolder%" -StateDir "%AE_STATE_DIR%" -CoreRoot "%CORE_DIR%" -AdaptersRoot "%ADAPTERS_ROOT%"
if errorlevel 1 (
    echo.
    pause
    exit /b 1
)
echo.

REM Defender exclusion check: 0 = OK, 1 = missing exclusions, 2 = unknown,
REM 3 = third-party AV (named on screen) -> 2/3 fall back to the one-time warning.
powershell -NoProfile -ExecutionPolicy Bypass -File "%COMMON_DIR%\check_defender_exclusions.ps1" -Paths "%SystemDrive%\steamcmd|%gameFolder%"
set "AE_AV_RC=%errorlevel%"
if "%AE_AV_RC%"=="1" (
    choice /C YN /N /M "Continue anyway? [Y/N]: "
    if errorlevel 2 exit /b 1
)
if %AE_AV_RC% GEQ 2 if not exist "%AE_STATE_DIR%\AntivirusWarningDisplayed.txt" (
    copy /b NUL "%AE_STATE_DIR%\AntivirusWarningDisplayed.txt" >nul
    echo.
    echo [WARNING] Please add %SystemDrive%\steamcmd and all folders that contain your games to your Antivirus exception list.
    echo [WARNING] This warning will not be displayed again.
    echo [WARNING] After the above steps, rerun the script.
    echo.
    pause
    exit /b 1
)
    echo.
REM ========================================
REM STEP 1: Pick an adapter (Goldberg / Uplay R2 / whatever else is installed)
REM ========================================
echo Detecting which emulator adapter applies to this game...
if exist "%gameFolder%\_ae_adapter.cmd" del /Q "%gameFolder%\_ae_adapter.cmd"
powershell -NoProfile -ExecutionPolicy Bypass -File "%COMMON_DIR%\select_adapter.ps1" -AdaptersRoot "%ADAPTERS_ROOT%" -CoreRoot "%CORE_DIR%" -GameFolder "%gameFolder%"
if not exist "%gameFolder%\_ae_adapter.cmd" (
    echo [ERROR] Could not determine an adapter to use. Aborting.
    pause
    exit /b 1
)
call "%gameFolder%\_ae_adapter.cmd"
del /Q "%gameFolder%\_ae_adapter.cmd"
echo [INFO] Using adapter: %AE_ADAPTER_NAME%  (id: %AE_ADAPTER_ID%)
echo.

REM ========================================
REM Non-Steam adapters (no Steam schema/manifest to fetch - they resolve
REM their own App ID and achievement data independently) are listed here
REM once. Every downstream Steam-only step gates on AE_STEAM_SCHEMA instead
REM of repeating an adapter-id check, so adding another non-Steam adapter
REM later only requires editing this one line.
REM ========================================
set "AE_STEAM_SCHEMA=1"
if "%AE_ADAPTER_ID%"=="gog_universelan" set "AE_STEAM_SCHEMA=0"
if "%AE_ADAPTER_ID%"=="epic_nemirtingas_epic_emulator" set "AE_STEAM_SCHEMA=0"
if "%AE_ADAPTER_ID%"=="ea_origin_emulator" set "AE_STEAM_SCHEMA=0"

REM ========================================
REM STEP 1a: Throwaway Steam credentials for generate_emu_config
REM Needed by every AE_STEAM_SCHEMA=1 adapter (Steam ColdClient, Uplay R1/R2).
REM GOG/Epic/EA skip it and need no dummy_account.txt. Runs right after
REM adapter selection so a missing file fails before any downloads.
REM ========================================
set "GSE_CFG_USERNAME="
set "GSE_CFG_PASSWORD="
if "%AE_STEAM_SCHEMA%"=="0" goto :skip_dummy_creds

set "dummyCredsFile=%AE_STATE_DIR%\dummy_account.txt"
if not exist "%dummyCredsFile%" (
    echo.
    echo [ERROR] dummy_account.txt not found: !dummyCredsFile!
    echo [ERROR] Create this file in %AE_STATE_DIR% with:
    echo         Line 1: a throwaway Steam account username
    echo         Line 2: a throwaway Steam account password
    echo.
    pause
    exit /b 1
)

REM --- Normalize line endings first (LF-only files break set /p), then read
REM --- creds with set /p so ! ^ % & " survive under EnableDelayedExpansion.
set "_credTmp=%TEMP%\ae_dummy_creds_%RANDOM%.txt"
more < "%dummyCredsFile%" > "%_credTmp%"
<"%_credTmp%" (
    set /p "GSE_CFG_USERNAME="
    set /p "GSE_CFG_PASSWORD="
)
del /Q "%_credTmp%" >nul 2>&1
:_ae_trimU
if defined GSE_CFG_USERNAME if "!GSE_CFG_USERNAME:~-1!"==" " (set "GSE_CFG_USERNAME=!GSE_CFG_USERNAME:~0,-1!" & goto _ae_trimU)
:_ae_trimP
if defined GSE_CFG_PASSWORD if "!GSE_CFG_PASSWORD:~-1!"==" " (set "GSE_CFG_PASSWORD=!GSE_CFG_PASSWORD:~0,-1!" & goto _ae_trimP)

if not defined GSE_CFG_USERNAME (
    echo [ERROR] Line 1 ^(username^) missing or empty in dummy_account.txt
    pause
    exit /b 1
)
if not defined GSE_CFG_PASSWORD (
    echo [ERROR] Line 2 ^(password^) missing or empty in dummy_account.txt
    pause
    exit /b 1
)
echo Dummy account environment variables are ready.
echo.
:skip_dummy_creds

REM ========================================
REM Warn early if nothing can track achievements for this adapter.
REM - steam_coldclient records unlocks itself -> never warns.
REM - Uplay R1/R2 can use Achievement Watcher OR the Achievements app.
REM - GOG/Epic/EA can only use the Achievements app (Achievement Watcher
REM   supports Steam + Uplay only).
REM ========================================
if /I "%AE_ADAPTER_ID%"=="steam_coldclient" goto :skip_tracker_warn
set "AE_HAS_TRACKER="
if exist "%AppData%\Achievements\" set "AE_HAS_TRACKER=1"
set "AE_AW_OK="
if "%AE_ADAPTER_ID%"=="ubisoft_uplay_r1" set "AE_AW_OK=1"
if "%AE_ADAPTER_ID%"=="ubisoft_uplay_r2" set "AE_AW_OK=1"
if defined AE_AW_OK if exist "%AppData%\Achievement Watcher\" set "AE_HAS_TRACKER=1"
if defined AE_HAS_TRACKER goto :skip_tracker_warn
echo [WARNING] No compatible achievement tracker was found for this game.
echo [WARNING] !AE_ADAPTER_NAME! does not track achievements on its own.
echo [WARNING] Unlocks will be saved to your machine but you will not get
echo [WARNING] achievement notifications and you will not be able to view
echo [WARNING] them until you install one of these applications:
echo.
echo [WARNING]   Achievements (Jokerverse) app  -  actively updated, recommended
echo [WARNING]     https://github.com/PSerban93/Achievements/releases/latest
if defined AE_AW_OK echo.
if defined AE_AW_OK echo [WARNING]   Achievement Watcher  -  NO LONGER MAINTAINED, use only if you prefer it
if defined AE_AW_OK echo [WARNING]     https://github.com/xan105/Achievement-Watcher/releases/latest
if not defined AE_AW_OK echo [WARNING]   (Achievement Watcher cannot track this platform)
echo.
if defined AE_AW_OK (
    choice /C AWB /N /M "Open a download page?  A = Achievements  W = Achievement Watcher  B = both: "
    if errorlevel 3 (
        start "" "https://github.com/PSerban93/Achievements/releases/latest"
        start "" "https://github.com/xan105/Achievement-Watcher/releases/latest"
    ) else if errorlevel 2 (
        start "" "https://github.com/xan105/Achievement-Watcher/releases/latest"
    ) else (
        start "" "https://github.com/PSerban93/Achievements/releases/latest"
    )
) else (
    choice /C YN /N /M "Open the Achievements app download page now? (Y/N): "
    if errorlevel 2 goto :tracker_warn_done
    start "" "https://github.com/PSerban93/Achievements/releases/latest"
)
:tracker_warn_done
echo.
pause
echo.
:skip_tracker_warn

REM ========================================
REM STEP 1b: Automatic crack-state pre-flight checks (no user prompt)
REM Search excludes core\ and adapters\ - our own shipped ubisoft_uplay_r2
REM asset pack contains template copies of uplay_r2.ini/upc_r2.ini, which
REM would otherwise always false-positive this check.
REM ========================================
if "%AE_ADAPTER_ID%"=="ubisoft_uplay_r2" (
    set "AE_CRACK_FOUND="
    for /f "delims=" %%F in ('dir /s /b uplay_r2.ini upc_r2.ini 2^>nul ^| findstr /I /V /C:"\adapters\" /C:"\core\"') do set "AE_CRACK_FOUND=1"
    if not defined AE_CRACK_FOUND (
        echo [ERROR] uplay_r2.ini / upc_r2.ini not found in the game folder.
        echo [ERROR] This Ubisoft game does not appear to be cracked yet.
        echo [ERROR] Please apply the crack files, then rerun this script.
        pause
        exit /b 1
    )
    echo [INFO] Crack files detected ^(uplay_r2.ini / upc_r2.ini^) - proceeding.
    echo.
)
if "%AE_ADAPTER_ID%"=="ubisoft_uplay_r1" (
    set "AE_CRACK_FOUND="
    for /f "delims=" %%F in ('dir /s /b uplay_r1.ini upc_r1.ini 2^>nul ^| findstr /I /V /C:"\adapters\" /C:"\core\"') do set "AE_CRACK_FOUND=1"
    if not defined AE_CRACK_FOUND (
        echo [ERROR] uplay_r1.ini / upc_r1.ini not found in the game folder.
        echo [ERROR] This Ubisoft game does not appear to be cracked yet.
        echo [ERROR] Please apply the crack files, then rerun this script.
        pause
        exit /b 1
    )
    echo [INFO] Crack files detected ^(uplay_r1.ini / upc_r1.ini^) - proceeding.
    echo.
)
set "VOICES38=0"
if "%AE_ADAPTER_ID%"=="steam_coldclient" (
    set "AE_VOICES38_FOUND="
    for /f "delims=" %%F in ('dir /s /b voices38.dll 2^>nul ^| findstr /I /V /C:"\adapters\" /C:"\core\"') do set "AE_VOICES38_FOUND=1"
    if defined AE_VOICES38_FOUND (
        echo [ERROR] voices38.dll found in the game folder.
        echo [ERROR] Please reinstall the game without applying the voices38 files, then rerun this script.
        pause
        exit /b 1
    )
    echo.
    echo Please select the Steam release you are using for this game:
    echo   1 - Clean Steam Files / RUNE Steam release
    echo   2 - voices38 Steam release
    echo   3 - Hypervisor Steam release
    echo.
    choice /C 123 /N /M "Select an option (1-3): "
    if errorlevel 3 (
        echo.
        echo [ACTION] Apply the Hypervisor files to the game folder now:
        echo [ACTION]   !gameFolder!
        echo.
        set /p "AE_HVE_DUMMY=Press Enter once the Hypervisor files are applied to continue..."
    ) else if errorlevel 2 (
        set "VOICES38=1"
    )
    echo.
)
REM --- RUNE: swap *.rne originals back in (cracked counterpart -> *.crk).
REM --- No-op when no .rne files exist, so plain Clean Steam Files are unaffected.
if "%AE_ADAPTER_ID%"=="steam_coldclient" if "%VOICES38%"=="0" (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%COMMON_DIR%\restore_rune_originals.ps1" -GameFolder "%gameFolder%"
    if errorlevel 1 (
        echo [ERROR] Could not restore all RUNE original files. Fix the warnings above, then rerun this script.
        pause
        exit /b 1
    )
)

REM ========================================
REM STEP 2: Download/extract shared tooling (GBE Fork release + GSE Tools)
REM Steam-only (Goldberg loader/generate_interfaces + generate_emu_config) -
REM skipped entirely for gog_universelan, which uses none of it.
REM ========================================
set "GBE_CACHE_DIR=%SystemDrive%\steamcmd\_GBE fork"
if "%AE_STEAM_SCHEMA%"=="0" goto :skip_core_tools
echo.
echo Fetching shared emulator tooling (GBE Fork + GSE Tools)...
call "%COMMON_DIR%\download_helpers.bat" FetchCoreTools "%gameFolder%" "%GBE_CACHE_DIR%"
if errorlevel 1 (
    echo [ERROR] Failed to fetch required tooling. Aborting.
    pause
    exit /b 1
)
echo.

:skip_core_tools

REM Every launch: enforce disable_lan_only=1 / offline=0 in the global
REM %AppData%\GSE Saves\settings\configs.main.ini (created from the cached
REM GBE Fork configs.main.EXAMPLE.ini if it doesn't exist yet), and delete
REM any configs.main.ini inside the game folder (except under _ColdClient).
powershell -NoProfile -ExecutionPolicy Bypass -File "%COMMON_DIR%\ensure_gse_global_settings.ps1" -CacheDir "%GBE_CACHE_DIR%" -Tag "%GBE_SEL_TAG%" -Variant "%GBE_SELECTED_VARIANT%" -GameFolder "%gameFolder%"

REM ========================================
REM STEP 4: Detect game name + Steam AppID
REM (Steam-only - gog_universelan gets its GOG App ID independently, inside
REM modify_joker_json.ps1, from the game's own goggame-*.info file.)
REM ========================================
for %%I in ("%gameFolder%") do set "gameName=%%~nxI"
echo [INFO] Game name set to folder name: %gameName%
echo.

set "gameAppID="
set "LAUNCH_ARGS="

if "%AE_STEAM_SCHEMA%"=="0" goto :skip_steam_appid

set "foundAppIDFile="
if exist "%gameFolder%\steam_appid.txt" (
    set "foundAppIDFile=%gameFolder%\steam_appid.txt"
)

if not defined foundAppIDFile (
    echo [INFO] Searching for steam_appid.txt near game executables...
    set "AE_GAME_FOLDER=%gameFolder%"
    for /f "delims=" %%F in ('powershell -NoProfile -Command ^
        "$found = $null;" ^
        "$exeDirs = Get-ChildItem -LiteralPath $env:AE_GAME_FOLDER -Filter '*.exe' -Recurse -Depth 4 -ErrorAction SilentlyContinue | Select-Object -ExpandProperty DirectoryName -Unique;" ^
        "$exeDirs = $exeDirs | Where-Object { $_ -notmatch 'release|generate_emu_config|parse_achievements_schema|parse_controller_vdf|_ColdClient|GoldbergUplayR2' };" ^
        "foreach ($dir in $exeDirs) {" ^
        "  $c = Join-Path $dir 'steam_appid.txt';" ^
        "  if (Test-Path $c) { $found = $c; break };" ^
        "  $sub = Get-ChildItem -Path $dir -Filter 'steam_appid.txt' -Depth 1 -ErrorAction SilentlyContinue | Select-Object -First 1;" ^
        "  if ($sub) { $found = $sub.FullName; break }" ^
        "};" ^
        "if (-not $found) {" ^
        "  $found = Get-ChildItem -LiteralPath $env:AE_GAME_FOLDER -Filter 'steam_appid.txt' -File -Recurse -Depth 3 -ErrorAction SilentlyContinue |" ^
        "    Where-Object { $_.DirectoryName -notmatch 'release|generate_emu_config|parse_achievements_schema|parse_controller_vdf|_ColdClient|GoldbergUplayR2' } |" ^
        "    Sort-Object { $_.FullName.Split('\').Count } | Select-Object -First 1 -ExpandProperty FullName" ^
        "};" ^
        "if ($found) { $found }"') do set "foundAppIDFile=%%F"
)

if defined foundAppIDFile (
    echo [INFO] Found steam_appid.txt at: !foundAppIDFile!
    set /p gameAppID=<"!foundAppIDFile!"
    for /f "tokens=* delims= " %%A in ("!gameAppID!") do set "gameAppID=%%A"
    echo [INFO] AppID detected: !gameAppID!
    echo.
) else (
    echo [INFO] No steam_appid.txt found - searching Steam Store for a matching AppID...
    echo.
    if exist "%gameFolder%\_ae_appid.cmd" del /Q "%gameFolder%\_ae_appid.cmd"
    powershell -NoProfile -ExecutionPolicy Bypass -File "%COMMON_DIR%\shared_find_appid.ps1" -GameName "%gameName%"
    if exist "%gameFolder%\_ae_appid.cmd" (
        call "%gameFolder%\_ae_appid.cmd"
        del /Q "%gameFolder%\_ae_appid.cmd"
    )
    if not defined gameAppID (
        echo.
        set /p gameAppID=Could not auto-detect an AppID - enter it manually:
        echo.
    )
)

REM ========================================
REM STEP 5: Fetch the Steam manifest, parse launch args
REM ========================================
set "manifestFile=%gameFolder%\%gameAppID%_manifest.txt"
set "steamcmdDir=%SystemDrive%\steamcmd"
set "steamcmdExe=%steamcmdDir%\steamcmd.exe"

if not exist "%steamcmdExe%" (
    echo Downloading SteamCMD...
    powershell -Command "$progressPreference = 'silentlyContinue'; Invoke-WebRequest -Uri 'https://steamcdn-a.akamaihd.net/client/installer/steamcmd.zip' -OutFile 'steamcmd.zip'"
    if errorlevel 1 ( echo [ERROR] Failed to download SteamCMD & pause & exit /b 1 )
    echo Extracting SteamCMD...
    powershell -Command "Expand-Archive -LiteralPath 'steamcmd.zip' -DestinationPath '%steamcmdDir%' -Force"
    if errorlevel 1 ( echo [ERROR] Extraction failed & pause & exit /b 1 )
    del /Q "steamcmd.zip" >nul 2>&1
) else (
    echo [INFO] SteamCMD already installed at %steamcmdDir% - skipping download.
)

echo [INFO] Fetching Steam manifest for AppID %gameAppID%...
powershell -NoProfile -Command "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8; $out = & $env:steamcmdExe +login anonymous +app_info_update 1 +app_info_print %gameAppID% +quit 2>&1; [System.IO.File]::WriteAllLines($env:manifestFile, $out, [System.Text.UTF8Encoding]::new($false))"

if exist "%manifestFile%" (
    echo [INFO] Parsing launch arguments from manifest...
    powershell -NoProfile -ExecutionPolicy Bypass -File "%COMMON_DIR%\shared_parse_launch_args.ps1" %gameAppID%
) else (
    echo [WARN] Manifest file not found - launch args will be skipped.
)
if exist "%gameFolder%\_ae_launch_args.cmd" (
    call "%gameFolder%\_ae_launch_args.cmd"
    del /Q "%gameFolder%\_ae_launch_args.cmd"
)
if "!LAUNCH_ARGS!"=="" (
    set "LAUNCH_ARGS=-pc-platform=Steam"
    echo [INFO] No launch arguments found - using fallback: -pc-platform=Steam
)
echo.
echo Steam AppID: %gameAppID%
echo.
:skip_steam_appid

REM ========================================
REM STEP 6: Adapter hook - find_paths.ps1
REM ========================================
echo Running %AE_ADAPTER_NAME% path detection...
set "AE_MANIFEST_FILE=%manifestFile%"
if exist "%gameFolder%\_ae_vars.cmd" del /Q "%gameFolder%\_ae_vars.cmd"
powershell -NoProfile -ExecutionPolicy Bypass -File "%AE_ADAPTER_DIR%\find_paths.ps1"
if not exist "%gameFolder%\_ae_vars.cmd" (
    echo [ERROR] !AE_ADAPTER_NAME! find_paths.ps1 did not produce _ae_vars.cmd
    pause
    exit /b 1
)
call "%gameFolder%\_ae_vars.cmd"
del /Q "%gameFolder%\_ae_vars.cmd"

if "%EXE_REL%"=="" (
    for %%F in ("%gameFolder%\*.exe") do (
        if not defined SELECTED_EXE set "SELECTED_EXE=%%~fF"
    )
) else (
    set "SELECTED_EXE=%gameFolder%\%EXE_REL%"
)

if "%DLL_FOLDER_REL%"=="" (
    set "destination=%gameFolder%"
) else (
    set "destination=%gameFolder%\%DLL_FOLDER_REL%"
)

for %%F in ("%SELECTED_EXE%") do set "processName=%%~nxF"

echo.

REM ========================================
REM STEP 7: (Goldberg-family only) generate_interfaces
REM Runs directly in cmd context - spawning this tool via PowerShell
REM Start-Process is known to crash it (0xC0000409), so it must NOT be
REM moved into an adapter's .ps1 file.
REM ========================================
set "AE_INTERFACES_GENERATED=0"
if "%AE_ADAPTER_ID%"=="steam_coldclient" (
if defined DLL_REL (
    if exist "%DLL_REL%" (
        set "GEN_INTERFACES_EXE="
        for /f "delims=" %%G in ('dir /s /b "release\generate_interfaces_x64.exe" 2^>nul') do if not defined GEN_INTERFACES_EXE set "GEN_INTERFACES_EXE=%%G"
        if defined GEN_INTERFACES_EXE (
            echo Running generate_interfaces...
            "!GEN_INTERFACES_EXE!" "%DLL_REL%"
            if exist "%gameFolder%\steam_interfaces.txt" set "AE_INTERFACES_GENERATED=1"
        ) else (
            echo [WARN] generate_interfaces_x64.exe not found anywhere under release\ - skipping steam_interfaces.txt.
        )
    )
)
)
echo.

REM ========================================
REM STEP 8: Update the SteamLadder top-owners cache in the background
REM (fallback achievement-percentage source when a game has no regular data -
REM Steam-only, skipped for gog_universelan, which never runs
REM generate_emu_config and has no use for this cache.)
REM ========================================
set "TOP_OWNERS_STARTED=0"
set "TOP_OWNERS_UPDATED="
if "%AE_STEAM_SCHEMA%"=="0" goto :skip_top_owners

set "TOP_OWNERS_RESULT_CMD=%AE_STATE_DIR%\ae_top_owners_result.cmd"
set "TOP_OWNERS_CACHE_FILE=%AE_STATE_DIR%\top_owners_ids.txt"
set "TOP_OWNERS_TEMP_FILE=%AE_STATE_DIR%\top_owners_ids.new.txt"
set "TOP_OWNERS_LOG=%AE_STATE_DIR%\ae_top_owners_update.log"
if exist "%TOP_OWNERS_RESULT_CMD%" del /Q "%TOP_OWNERS_RESULT_CMD%" >nul 2>&1
if exist "%TOP_OWNERS_TEMP_FILE%" del /Q "%TOP_OWNERS_TEMP_FILE%" >nul 2>&1
set "COMMON_SCRIPT=%COMMON_DIR%\update_top_owners.py"
echo [INFO] Refreshing the SteamLadder top-owners cache in the background...
set "PY_EXE="
set "PY_VER_ARG="
where py >nul 2>&1 && set "PY_EXE=py" && set "PY_VER_ARG=-3"
if not defined PY_EXE (
    where python >nul 2>&1 && set "PY_EXE=python"
)
if not defined PY_EXE (
    set "GSE_BASE_LIST_TAG="
    set "GSE_FORK_TOOLS_DIR_CHECK=%SystemDrive%\steamcmd\_GBE fork\gse_fork_tools"
    if exist "!GSE_FORK_TOOLS_DIR_CHECK!" (
        for /f "delims=" %%D in ('dir /b /ad /o-n "!GSE_FORK_TOOLS_DIR_CHECK!" 2^>nul') do (
            if not defined GSE_BASE_LIST_TAG set "GSE_BASE_LIST_TAG=%%D"
        )
    )
    echo [WARN] Python was not found.
    echo [WARN] Python is needed here to fetch the SteamLadder top-owners list,
    if defined GSE_BASE_LIST_TAG (
        echo [WARN] Without it, the script will use the base list from
        echo [WARN] gse_fork_tools instead, which only contains games up to
        echo [WARN] !GSE_BASE_LIST_TAG!.
    ) else (
        echo [WARN] Without it, the script will use the base list from
        echo [WARN] gse_fork_tools instead, which only contains games up to
        echo [WARN] whatever date that copy of gse_fork_tools was released.
    )
    echo [WARN] Install Python from https://www.python.org/downloads/ 
    echo [WARN] Be sure to select "Add python.exe to PATH" while installing,
    echo [WARN] then rerun the script to enable this feature.
    echo [WARN] Alternatively, you can follow this guide:
    echo [WARN] https://cs.rin.ru/forum/viewtopic.php?p=3491938#p3491938
    echo [WARN] Press Y to open that guide in your browser, or N to continue without it.
    choice /C YN /N >nul
    if not errorlevel 2 start "" "https://cs.rin.ru/forum/viewtopic.php?p=3491938#p3491938"
) else (
    set "TOP_OWNERS_PY=%PY_EXE%"
    set "TOP_OWNERS_PY_ARG=%PY_VER_ARG%"
    start "" /B powershell -NoProfile -ExecutionPolicy Bypass -EncodedCommand "JABhACAAPQAgAEAAKAApADsAIABpAGYAIAAoACQAZQBuAHYAOgBUAE8AUABfAE8AVwBOAEUAUgBTAF8AUABZAF8AQQBSAEcAKQAgAHsAIAAkAGEAIAArAD0AIAAkAGUAbgB2ADoAVABPAFAAXwBPAFcATgBFAFIAUwBfAFAAWQBfAEEAUgBHACAAfQA7ACAAJABhACAAKwA9ACAAQAAoACQAZQBuAHYAOgBDAE8ATQBNAE8ATgBfAFMAQwBSAEkAUABUACwAIAAnAC0ALQB0AHgAdAAtAG8AdQB0AHAAdQB0ACcALAAgACQAZQBuAHYAOgBUAE8AUABfAE8AVwBOAEUAUgBTAF8AVABFAE0AUABfAEYASQBMAEUAKQA7ACAAJgAgACQAZQBuAHYAOgBUAE8AUABfAE8AVwBOAEUAUgBTAF8AUABZACAAQABhADsAIAAkAGUAeABpAHQAQwBvAGQAZQAgAD0AIAAkAEwAQQBTAFQARQBYAEkAVABDAE8ARABFADsAIABpAGYAIAAoACQAZQB4AGkAdABDAG8AZABlACAALQBlAHEAIAAwACAALQBhAG4AZAAgACgAVABlAHMAdAAtAFAAYQB0AGgAIAAtAEwAaQB0AGUAcgBhAGwAUABhAHQAaAAgACQAZQBuAHYAOgBUAE8AUABfAE8AVwBOAEUAUgBTAF8AVABFAE0AUABfAEYASQBMAEUAKQApACAAewAgAE0AbwB2AGUALQBJAHQAZQBtACAALQBMAGkAdABlAHIAYQBsAFAAYQB0AGgAIAAkAGUAbgB2ADoAVABPAFAAXwBPAFcATgBFAFIAUwBfAFQARQBNAFAAXwBGAEkATABFACAALQBEAGUAcwB0AGkAbgBhAHQAaQBvAG4AIAAkAGUAbgB2ADoAVABPAFAAXwBPAFcATgBFAFIAUwBfAEMAQQBDAEgARQBfAEYASQBMAEUAIAAtAEYAbwByAGMAZQA7ACAAWwBJAE8ALgBGAGkAbABlAF0AOgA6AFcAcgBpAHQAZQBBAGwAbABUAGUAeAB0ACgAJABlAG4AdgA6AFQATwBQAF8ATwBXAE4ARQBSAFMAXwBSAEUAUwBVAEwAVABfAEMATQBEACwAIAAnAHMAZQB0ACAAVABPAFAAXwBPAFcATgBFAFIAUwBfAFUAUABEAEEAVABFAEQAPQAxACcALAAgAFsAVABlAHgAdAAuAEUAbgBjAG8AZABpAG4AZwBdADoAOgBBAFMAQwBJAEkAKQAgAH0AIABlAGwAcwBlACAAewAgAFsASQBPAC4ARgBpAGwAZQBdADoAOgBXAHIAaQB0AGUAQQBsAGwAVABlAHgAdAAoACQAZQBuAHYAOgBUAE8AUABfAE8AVwBOAEUAUgBTAF8AUgBFAFMAVQBMAFQAXwBDAE0ARAAsACAAJwBzAGUAdAAgAFQATwBQAF8ATwBXAE4ARQBSAFMAXwBVAFAARABBAFQARQBfAEYAQQBJAEwARQBEAD0AMQAnACwAIABbAFQAZQB4AHQALgBFAG4AYwBvAGQAaQBuAGcAXQA6ADoAQQBTAEMASQBJACkAIAB9AA==" >"%TOP_OWNERS_LOG%" 2>&1
    set "TOP_OWNERS_STARTED=1"
)
echo.
:skip_top_owners

REM ========================================
REM STEP 9: Generate achievement data (Steam-schema only - skipped for
REM gog_universelan, which has no Steam achievement schema to fetch and
REM handles achievements separately.)
REM ========================================
if "%AE_STEAM_SCHEMA%"=="0" goto :skip_gen_emu_config

REM generate_emu_config -aw output: generate_emu_config\output\<appid>
set "GEC_OUT_DIR=generate_emu_config\output\%gameAppID%"

call :RunGec
set "GEC_STEAM_SETTINGS=!GEC_OUT_DIR!\steam_settings"
REM A timed-out run means the Steam login is hanging - a second run with the
REM SteamLadder list would hang the same way, so go straight to the fallbacks.
if defined GEC_TIMED_OUT goto :gec_fallbacks

set "AE_ACHIEVEMENTS_MISSING=0"
call :CheckAchSchema
if not "!ACH_SCHEMA_OK!"=="1" set "AE_ACHIEVEMENTS_MISSING=1"

if "%AE_ACHIEVEMENTS_MISSING%"=="1" (
    echo [INFO] No achievement data found. Waiting up to 30 seconds for the SteamLadder fallback list...
    if "%TOP_OWNERS_STARTED%"=="1" (
        powershell -NoProfile -Command "$until = [DateTime]::UtcNow.AddSeconds(30); while (-not (Test-Path -LiteralPath $env:TOP_OWNERS_RESULT_CMD) -and [DateTime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 500 }; if (Test-Path -LiteralPath $env:TOP_OWNERS_RESULT_CMD) { exit 0 }; exit 1"
        if not errorlevel 1 if exist "%TOP_OWNERS_RESULT_CMD%" call "%TOP_OWNERS_RESULT_CMD%"
    )
) else (
    REM Achievements were already found - don't block the run for this.
    REM Grab the result only if it happens to be ready already; if not,
    REM it'll be picked up non-blocking at Step 14 near the end.
    if "%TOP_OWNERS_STARTED%"=="1" if exist "%TOP_OWNERS_RESULT_CMD%" call "%TOP_OWNERS_RESULT_CMD%"
)

    if defined TOP_OWNERS_UPDATED if exist "%TOP_OWNERS_CACHE_FILE%" (
        copy /Y "%TOP_OWNERS_CACHE_FILE%" "generate_emu_config\top_owners_ids.txt" >nul
        set "GSE_FORK_TOOLS_DIR=%SystemDrive%\steamcmd\_GBE fork\gse_fork_tools"
    if exist "!GSE_FORK_TOOLS_DIR!" (
        for /d %%D in ("!GSE_FORK_TOOLS_DIR!\*") do (
                if exist "%%D\generate_emu_config" copy /Y "%TOP_OWNERS_CACHE_FILE%" "%%D\generate_emu_config\top_owners_ids.txt" >nul 2>&1
            )
        )
    echo [INFO] SteamLadder top-owners cache refreshed.
)

if defined TOP_OWNERS_UPDATED (
    if "%AE_ACHIEVEMENTS_MISSING%"=="1" (
        echo [INFO] SteamLadder list is ready; retrying achievement generation with the fallback list.
        call :RunGec
    )
) else (
    if "%AE_ACHIEVEMENTS_MISSING%"=="1" echo [WARN] SteamLadder fallback list was not ready; continuing without it.
)

:gec_fallbacks
REM --- Keyless schema fallbacks when generate_emu_config still produced no
REM     achievements.json: Steam GetGameAchievements -> Steam Community
REM     embedded JSON -> SteamDB. Writes into the same GEC output folder, so
REM     every adapter picks it up unchanged. The schema is validated, not just
REM     checked for existence - an empty or broken file is moved aside as
REM     achievements.json.invalid so no adapter copies it.
REM     achievements_fallback.py exit codes: 0 = written, 1 = no source had
REM     data, 2 = Steam confirms the game has no achievements.
call :CheckAchSchema
if not "!ACH_SCHEMA_OK!"=="1" (
    if defined PY_EXE (
        echo [INFO] generate_emu_config gave no usable achievement schema - trying fallback sources...
        REM "call": under Achievement_Enabler.exe "py" is a .cmd shim - see the update check.
        call "%PY_EXE%" %PY_VER_ARG% "%COMMON_DIR%\achievements_fallback.py" "%gameAppID%" "%gameFolder%\!GEC_STEAM_SETTINGS!"
        set "ACH_FB_RC=!errorlevel!"
        if "!ACH_FB_RC!"=="2" echo [INFO] This game has no achievements - continuing without them.
        if "!ACH_FB_RC!"=="1" echo [WARN] No fallback source returned achievement data - continuing without achievements.
    ) else (
        echo [WARN] Python not found - achievement schema fallbacks skipped.
    )
)

REM Achievement Watcher schema: -aw ships it extracted under "Achievement Watcher\steam_cache\schema"
set "GEC_SCHEMA_SRC=!GEC_OUT_DIR!\Achievement Watcher\steam_cache\schema"
:skip_gen_emu_config
echo.

REM ========================================
REM STEP 10: Adapter hook - write_config.ps1
REM Every env var below is provided unconditionally; each adapter reads only
REM the subset it needs, so this block never has to branch on AE_ADAPTER_ID.
REM ========================================
echo Writing %AE_ADAPTER_NAME% configuration...
set "AE_GAME_FOLDER=%gameFolder%"
set "AE_GAME_NAME=%gameName%"
set "AE_GEC_OUT_DIR=%gameFolder%\!GEC_OUT_DIR!"
set "AE_APP_ID=%gameAppID%"
set "AE_LAUNCH_ARGS=%LAUNCH_ARGS%"
set "AE_APPDATA=%AppData%"
set "AE_APP_DATA=%AppData%"
set "AE_COLD_CLIENT_PATH=%gameFolder%\_ColdClient"
set "AE_LOADER_EXE=%LOADER_EXE%"
set "AE_EXE_PATH_RELATIVE=%ExePathRelative%"
set "AE_GBE_TAG=%GBE_TAG%"
set "AE_GBE_VARIANT=%GBE_SELECTED_VARIANT%"
set "AE_GBE_CACHE_DIR=%GBE_CACHE_DIR%"
set "AE_DLL_REL=%DLL_REL%"
set "AE_DESTINATION=%destination%"
set "AE_EXE_PATH=%SELECTED_EXE%"

if exist "%gameFolder%\_ae_final_exe.cmd" del /Q "%gameFolder%\_ae_final_exe.cmd"
if exist "%gameFolder%\_ae_missing_stubs.cmd" del /Q "%gameFolder%\_ae_missing_stubs.cmd"
powershell -NoProfile -ExecutionPolicy Bypass -File "%AE_ADAPTER_DIR%\write_config.ps1"
if errorlevel 1 (
    echo [WARN] !AE_ADAPTER_NAME! write_config.ps1 reported an error - check output above.
)
set "AE_FINAL_EXECUTABLE="
if exist "%gameFolder%\_ae_final_exe.cmd" (
    call "%gameFolder%\_ae_final_exe.cmd"
    del /Q "%gameFolder%\_ae_final_exe.cmd"
)
if not defined AE_FINAL_EXECUTABLE set "AE_FINAL_EXECUTABLE=%SELECTED_EXE%"

REM ========================================
REM STEP 10b: Pre-create the emulator save folder now, before the slower
REM Step 11/12 work, so Jokerverse has time to notice it and write its
REM config - shrinking modify_joker_json.ps1's later watch wait. Shared
REM across every adapter; -CreateFolderOnly makes the folder and exits.
REM ========================================
set "AE_EXECUTABLE=%AE_FINAL_EXECUTABLE%"
powershell -NoProfile -ExecutionPolicy Bypass -File "%AE_ADAPTER_DIR%\modify_joker_json.ps1" -CreateFolderOnly
if errorlevel 1 (
    echo [WARN] !AE_ADAPTER_NAME! save-folder pre-create reported an error - check output above.
)

set "AE_MISSING_STUBS="
if exist "%gameFolder%\_ae_missing_stubs.cmd" (
    call "%gameFolder%\_ae_missing_stubs.cmd"
    del /Q "%gameFolder%\_ae_missing_stubs.cmd"
)
if defined AE_MISSING_STUBS (
    echo.
    echo [WARNING] The following SteamStub-avoider DLL^(s^) are missing from:
    echo [WARNING]   %AE_STATE_DIR%\adapters\steam_coldclient\
    echo [WARNING]   ^(or .\adapters\steam_coldclient\ next to the .bat^)
    echo [WARNING]   %AE_MISSING_STUBS%
    echo [WARNING] Without them, some games protected by SteamStub
    echo [WARNING] may fail to launch correctly.
    echo [WARNING] Please add the missing file^(s^) to that folder, then rerun
    echo [WARNING] this script so they get copied into _ColdClient\extra_dlls.
    echo.
    pause
)
echo.

REM ========================================
REM STEP 11: Achievement Watcher export
REM Tracks Steam achievement caches, so this is skipped whenever AE_STEAM_SCHEMA=0 (GOG/Epic/EA)
REM ========================================
if "%AE_STEAM_SCHEMA%"=="0" goto :skip_acw
if not exist "%AppData%\Achievement Watcher\steam_cache\schema" (
    echo Achievement Watcher schema folder not found, skipping.
    goto :skip_acw
)
set "sourceSchemaRoot=!GEC_SCHEMA_SRC!"
set "targetSchemaRoot=%AppData%\Achievement Watcher\steam_cache\schema"
if not exist "%sourceSchemaRoot%" (
    echo Source schema folder not found: %sourceSchemaRoot%
    goto :skip_acw
)
for /D %%T in ("%targetSchemaRoot%\*") do (
    set "langFolder=%%~nxT"
    set "targetFolder=%%~fT"
    set "sourceFolder=%sourceSchemaRoot%\!langFolder!"
    if exist "!sourceFolder!" (
        copy /Y "!sourceFolder!\*.db" "!targetFolder!" >nul
    ) else (
        set "fallbackFolder=%sourceSchemaRoot%\english"
        if exist "!fallbackFolder!" (
            copy /Y "!fallbackFolder!\*.db" "!targetFolder!" >nul
        )
    )
)
echo Achievement Watcher schema files updated.
:skip_acw
echo.

REM ========================================
REM STEP 12: Jokerverse - launch the config-patch watcher
REM Jokerverse creates each game's config .json AND its achievement schema on
REM its own detection cycle now, so nothing is copied or generated here.
REM modify_joker_json.ps1 just ensures the emulator save folder exists (already
REM made once in STEP 10 via -CreateFolderOnly) and launches the shared detached
REM watcher, which patches executable/process_name into the config Jokerverse
REM eventually writes.
REM ========================================
if not exist "%AppData%\Achievements\" (
    echo Achievements app folder not found in AppData, skipping Jokerverse export.
    goto :skip_joker
)

set "AE_EXECUTABLE=%AE_FINAL_EXECUTABLE%"
set "AE_ARGUMENTS=%LAUNCH_ARGS%"
set "AE_PROCESS_NAME=%processName%"

powershell -NoProfile -ExecutionPolicy Bypass -File "%AE_ADAPTER_DIR%\modify_joker_json.ps1"
if errorlevel 1 (
    echo [WARN] !AE_ADAPTER_NAME! modify_joker_json.ps1 reported an error - check output above.
)

:skip_joker
echo.

REM ========================================
REM STEP 13: Desktop shortcut (adapter hook)
REM ========================================
echo Creating desktop shortcut...
set "AE_EXE_PATH=%SELECTED_EXE%"
set "AE_DESTINATION=%destination%"
for /f "delims=" %%T in ('powershell -NoProfile -Command "Get-Date -Format s"') do set "AE_SHORTCUT_SINCE=%%T"
powershell -NoProfile -ExecutionPolicy Bypass -File "%AE_ADAPTER_DIR%\make_shortcut.ps1"
REM Optional personal hook (gitignored, not part of the project): runs only
REM if shortcut_to_start.ps1 exists in %AE_STATE_DIR% or next to the .bat -
REM moves the new shortcut to the Start Menu and pins it.
set "AE_PERSONAL_HOOK="
if exist "%AE_STATE_DIR%\shortcut_to_start.ps1" set "AE_PERSONAL_HOOK=%AE_STATE_DIR%\shortcut_to_start.ps1"
if not defined AE_PERSONAL_HOOK if exist "%TOOLS_DIR%shortcut_to_start.ps1" set "AE_PERSONAL_HOOK=%TOOLS_DIR%shortcut_to_start.ps1"
if defined AE_PERSONAL_HOOK powershell -NoProfile -ExecutionPolicy Bypass -File "%AE_PERSONAL_HOOK%" -Since "%AE_SHORTCUT_SINCE%"
echo.

REM ========================================
REM STEP 13b: voices38 crack re-application window (steam_coldclient only)
REM Renames the loader DLL out of the way, waits for the user to (re)apply
REM the crack, then removes the crack files and restores the loader DLL.
REM ========================================
if "%VOICES38%"=="1" (
    for %%N in ("%DLL_REL%") do set "SelectedDllName=%%~nxN"
    if defined SelectedDllName (
        if exist "%destination%\!SelectedDllName!" ren "%destination%\!SelectedDllName!" "!SelectedDllName!.BAK"
        echo.
        echo [ACTION REQUIRED] Apply the crack files now.
        pause
        if exist "%destination%\!SelectedDllName!" del /Q "%destination%\!SelectedDllName!"
        if exist "%destination%\steam_settings" rmdir /S /Q "%destination%\steam_settings"
        if exist "%destination%\!SelectedDllName!.BAK" ren "%destination%\!SelectedDllName!.BAK" "!SelectedDllName!"
        echo [INFO] Loader restored from backup.
        echo.
    )
)

REM ========================================
REM STEP 14: Collect background SteamLadder top-owners result
REM ========================================
if not defined TOP_OWNERS_UPDATED if "%TOP_OWNERS_STARTED%"=="1" if exist "%TOP_OWNERS_RESULT_CMD%" (
    call "%TOP_OWNERS_RESULT_CMD%"
    if defined TOP_OWNERS_UPDATED if exist "%TOP_OWNERS_CACHE_FILE%" (
        copy /Y "%TOP_OWNERS_CACHE_FILE%" "generate_emu_config\top_owners_ids.txt" >nul
        set "GSE_FORK_TOOLS_DIR=%SystemDrive%\steamcmd\_GBE fork\gse_fork_tools"
        if exist "!GSE_FORK_TOOLS_DIR!" (
            for /d %%D in ("!GSE_FORK_TOOLS_DIR!\*") do (
                if exist "%%D\generate_emu_config" copy /Y "%TOP_OWNERS_CACHE_FILE%" "%%D\generate_emu_config\top_owners_ids.txt" >nul 2>&1
            )
        )
        echo [INFO] SteamLadder top-owners cache refreshed.
    )
)
goto :after_update_check

:SkipUpdateVersions
for %%D in ("!UPDATE_SKIP_FILE!") do if not exist "%%~dpD" md "%%~dpD" >nul 2>&1
for %%T in (!UPDATE_TAGS!) do >>"!UPDATE_SKIP_FILE!" echo %%T
echo [UPDATE] These versions will no longer be shown. Newer releases will still be checked.
exit /b 0

:ApplyUpdate
REM Newest tag is the first one in UPDATE_TAGS (latest-first order).
for /f "tokens=1" %%T in ("!UPDATE_TAGS!") do set "AE_NEW_TAG=%%T"
call "%COMMON_DIR%\download_helpers.bat" FetchSelfUpdate "!AE_NEW_TAG!" "!AE_STATE_DIR!" "!AE_BACKUP_DIR!"
if errorlevel 1 (
    echo [ERROR] Update download failed. Opening releases page instead.
    start "" "!REMOTE_URL!"
) else (
    echo [UPDATE] Updated to !AE_NEW_TAG! and copied to Backup folder: !AE_BACKUP_DIR!
)
exit /b 0
:after_update_check

REM ========================================
REM STEP 15: Final cleanup - only the patched game + shortcut should remain
REM ========================================
echo.
echo Cleaning up setup files and folders...

if exist "release"                                  rmdir /S /Q "release"
if exist "generate_emu_config"                      rmdir /S /Q "generate_emu_config"
if exist "output"                                   rmdir /S /Q "output"
if exist "parse_achievements_schema"                rmdir /S /Q "parse_achievements_schema"
if exist "parse_controller_vdf"                     rmdir /S /Q "parse_controller_vdf"

if exist "%gameAppID%_manifest.txt"                 del /Q "%gameAppID%_manifest.txt"
if exist "%gameAppID%_launch_args_debug.log"        del /Q "%gameAppID%_launch_args_debug.log"
if exist "_ae_deleted_cfg_dirs.txt"                 del /Q "_ae_deleted_cfg_dirs.txt"

if defined AE_ASSETS_DIR if exist "%AE_ASSETS_DIR%" rmdir /S /Q "%AE_ASSETS_DIR%"

if exist "dummy_account.txt"                        del /Q "dummy_account.txt"
if exist "%TOOLS_DIR%shortcut_to_start.ps1" del /Q "%TOOLS_DIR%shortcut_to_start.ps1"
if exist "README.md"                                del /Q "README.md"
if exist "%AE_STATE_DIR%\ae_top_owners_update.log"  del /Q "%AE_STATE_DIR%\ae_top_owners_update.log"
if exist "%AE_STATE_DIR%\ae_update_check.log"       del /Q "%AE_STATE_DIR%\ae_update_check.log"
if exist "%AE_STATE_DIR%\ae_top_owners_result.cmd"  del /Q "%AE_STATE_DIR%\ae_top_owners_result.cmd"

if exist "%CORE_DIR%"                               rmdir /S /Q "%CORE_DIR%"
if exist "%ADAPTERS_ROOT%"                          rmdir /S /Q "%ADAPTERS_ROOT%"

echo Cleanup complete.
echo.
echo ========================================
echo SETUP COMPLETE
echo ========================================
echo.
echo Launch the game from the desktop shortcut that was just created.
echo.

popd
pause

REM Self-delete last, once the summary has been shown.
del /Q "%~f0" >nul 2>&1