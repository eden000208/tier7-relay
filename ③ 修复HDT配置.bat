@echo off
chcp 65001 >nul
pushd "%~dp0"
title Tier7 - Repair HDT config
echo ==========================================
echo   Tier7 - point HDT at the local kernel
echo ==========================================
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0kernel\repair-hdt.ps1" -NoPause
set "RC=%ERRORLEVEL%"
echo.
if not "%RC%"=="0" echo [x] Repair failed. See messages above and kernel\log.txt
echo.
pause
popd
exit /b %RC%
