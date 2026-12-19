@echo off
chcp 65001 >nul
pushd "%~dp0"
start "" powershell -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "%~dp0kernel\open.ps1"
popd
exit /b 0
