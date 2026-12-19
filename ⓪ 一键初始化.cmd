@echo off
chcp 65001 >nul
pushd "%~dp0"
title Tier7 - Init
echo ==========================================
echo   Tier7 - one-time initialization
echo ==========================================
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0kernel\init.ps1"
set "RC=%ERRORLEVEL%"
echo.
if not "%RC%"=="0" goto failed
echo [OK] Initialization finished.
echo      Next step: double-click the launcher whose name starts with 1
goto done
:failed
echo [x] Initialization failed or incomplete. Exit code: %RC%
echo     Please see kernel\log.txt for the reason.
:done
echo.
pause
popd
exit /b %RC%
