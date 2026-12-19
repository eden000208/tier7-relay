@echo off
chcp 65001 >nul
pushd "%~dp0"
title Tier7 - Diagnostics
echo ==========================================
echo   Tier7 - generate diagnostic report
echo ==========================================
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0kernel\diag.ps1"
set "RC=%ERRORLEVEL%"
echo.
if not "%RC%"=="0" echo [x] Diagnostics failed or incomplete. Exit code: %RC%
echo.
pause
popd
exit /b %RC%
