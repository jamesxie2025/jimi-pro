@echo off
chcp 65001 >nul
powershell -NoProfile -ExecutionPolicy Bypass -Command "if (Test-Path '%~dp0run.ps1') { try { Unblock-File -Path '%~dp0run.ps1' -ErrorAction SilentlyContinue } catch {} }" >nul 2>&1
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0run.ps1" %*
set "EXIT_CODE=%ERRORLEVEL%"
echo.
if not "%EXIT_CODE%"=="0" (
    echo [ERROR] Exit code: %EXIT_CODE%  (Full log: %~dp0install.log)
) else (
    echo [OK] Full log saved: %~dp0install.log
)
pause
exit /b %EXIT_CODE%
