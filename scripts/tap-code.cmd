@echo off
setlocal
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0tap-code.ps1" %*
exit /b %ERRORLEVEL%
