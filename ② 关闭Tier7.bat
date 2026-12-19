@echo off
chcp 65001 >nul
pushd "%~dp0"
title Tier7 - Stop
echo ==========================================
echo   Tier7 - stop kernel and watchdog
echo ==========================================
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0kernel\stop.ps1" -NoPause
set "RC=%ERRORLEVEL%"
echo.
if not "%RC%"=="0" echo [x] Something is still holding the port. See messages above.
echo.
pause
popd
exit /b %RC%
