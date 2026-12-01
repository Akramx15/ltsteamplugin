@echo off
setlocal DisableDelayedExpansion
set "JOB_FILE=%~1"
if not defined JOB_FILE exit /b 2
if not exist "%JOB_FILE%" exit /b 2

set "URL="
set "DEST="
set "EXTRACT="
set "STATE="
set "ERR_LOG="
set "FALLBACK_URL="

for /f "usebackq delims=" %%A in ("%JOB_FILE%") do (
    if not defined URL (
        set "URL=%%A"
    ) else if not defined DEST (
        set "DEST=%%A"
    ) else if not defined EXTRACT (
        set "EXTRACT=%%A"
    ) else if not defined STATE (
        set "STATE=%%A"
    ) else if not defined ERR_LOG (
        set "ERR_LOG=%%A"
    ) else if not defined FALLBACK_URL (
        set "FALLBACK_URL=%%A"
    )
)

if not defined URL exit /b 3
if not defined DEST exit /b 3
if not defined EXTRACT exit /b 3
if not defined STATE exit /b 3
if not defined ERR_LOG exit /b 3

setlocal EnableDelayedExpansion
title Akram's Downloader
if not exist "!EXTRACT!" mkdir "!EXTRACT!" 2>nul

echo {"status":"downloading"}>"!STATE!"
echo Akram's is downloading the requested files...
echo Please keep this window open until it closes automatically.

"%SystemRoot%\System32\curl.exe" -fSL --connect-timeout 15 --max-time 180 -A "discord(dot)gg/luatools" "!URL!" -o "!DEST!" 2>"!ERR_LOG!"
set "RC=!ERRORLEVEL!"
if not "!RC!"=="0" if defined FALLBACK_URL (
    echo Direct download failed ^(code !RC!^), retrying via GitHub mirror...
    "%SystemRoot%\System32\curl.exe" -fSL --connect-timeout 15 --max-time 180 -A "discord(dot)gg/luatools" "!FALLBACK_URL!" -o "!DEST!" 2>>"!ERR_LOG!"
    set "RC=!ERRORLEVEL!"
)
if not "!RC!"=="0" (
    echo {"status":"failed","stage":"download","code":!RC!}>"!STATE!"
    echo.
    echo ERROR: Download failed ^(code !RC!^).
    exit /b !RC!
)

echo {"status":"extracting"}>"!STATE!"
echo.
echo Extracting files...
"%SystemRoot%\System32\tar.exe" -xf "!DEST!" -C "!EXTRACT!" 2>>"!ERR_LOG!"
set "RC=!ERRORLEVEL!"
if not "!RC!"=="0" (
    echo {"status":"failed","stage":"extract","code":!RC!}>"!STATE!"
    echo.
    echo ERROR: Extraction failed ^(code !RC!^).
    exit /b !RC!
)

echo {"status":"extracted"}>"!STATE!"
exit /b 0
