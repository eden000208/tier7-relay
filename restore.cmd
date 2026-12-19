@echo off
cd /d "%~dp0"
powershell.exe -NoProfile -File "%~dp0hdt.ps1" -Restore
if errorlevel 1 pause
