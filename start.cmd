@echo off
cd /d "%~dp0"
where node >nul 2>&1
if errorlevel 1 (
  echo Please install Node.js 24 from https://nodejs.org/ and reopen this file.
  pause
  exit /b 1
)
node proxy.js 28317
if errorlevel 1 pause
