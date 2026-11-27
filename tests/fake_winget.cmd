@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0fake_winget.ps1" %*
exit /b %errorlevel%
