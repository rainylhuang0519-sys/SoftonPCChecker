@echo off
cd /d "%~dp0"
if not exist "%~dp0check.ps1" (
  echo Please extract the whole ZIP first, then run this file again.
  pause
  exit /b 1
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0check.ps1"
pause
