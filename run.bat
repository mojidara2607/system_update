@echo off
setlocal
title Winget Pulse - Windows Package Update Manager
echo ====================================================================
echo        WINGET PULSE - UNIVERSAL WINDOWS UPDATE MANAGER
echo ====================================================================
echo.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\start.ps1" %*
if errorlevel 1 (
    echo.
    echo Winget Pulse stopped with an error.
    pause
)
