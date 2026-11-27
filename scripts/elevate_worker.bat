@echo off
rem Manual use: double-click to update all administrator apps from the last scan,
rem or pass package ids:  elevate_worker.bat Git.Git PuTTY.PuTTY
setlocal
title Winget Pulse - administrator update
set "WP_SELF=%~f0"
set "WP_STAGE="
set "WP_TARGET="
rem cmd splits arguments at spaces AND commas, so collect all of them.
:args
if "%~1"=="" goto ready
if /i "%~1"=="elevated" (set "WP_STAGE=elevated") else (set "WP_TARGET=%WP_TARGET%,%~1")
shift /1
goto args
:ready
if defined WP_TARGET (set "WP_TARGET=%WP_TARGET:~1%") else (set "WP_TARGET=ALL_ADMIN")
fltmc >nul 2>&1
if not errorlevel 1 goto run
if defined WP_STAGE goto run
echo Requesting administrator permission. Click YES in the Windows prompt...
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath $env:ComSpec -ArgumentList ('/c \"\"' + $env:WP_SELF + '\" elevated \"' + $env:WP_TARGET + '\"\"') -Verb RunAs"
exit /b
:run
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0update_worker.ps1" -Target "%WP_TARGET%"
