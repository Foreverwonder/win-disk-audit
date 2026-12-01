@echo off
title WorkBuddy Sandbox Log Cleanup
setlocal
set "PS1=%~dp0clean-sandbox-logs.ps1"
if not exist "%PS1%" (
    echo [ERROR] Missing file: %PS1%
    pause
    exit /b 1
)
powershell -NoProfile -ExecutionPolicy Bypass -File "%PS1%"
