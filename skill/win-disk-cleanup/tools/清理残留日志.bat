@echo off
setlocal
set "LOGDIR=C:\Users\<USER>\.workbuddy\logs"
set "ACCT=<USER>"

echo ============================================================
echo   WorkBuddy expired log cleanup
echo ============================================================
echo.
echo   Why these folders are undeletable:
echo   WorkBuddy puts a "Deny Delete" ACL on every date-named log
echo   folder. Deny beats Allow in Windows, so even Administrator
echo   gets "Access is denied". This script removes that deny first.
echo.
echo   Close WorkBuddy completely first (tray icon too).
echo.
pause

echo.
echo --- Folders found ---
dir /b /ad "%LOGDIR%\*.expired-*" 2>nul
echo.

echo --- Step 1: removing Deny-Delete ACL ---
for /d %%i in ("%LOGDIR%\*.expired-*") do (
  echo   acl: %%~nxi
  icacls "%%i" /remove:d %ACCT% /T /C /Q >nul 2>&1
)

echo.
echo --- Step 2: deleting ---
for /d %%i in ("%LOGDIR%\*.expired-*") do (
  echo   del: %%~nxi
  rd /s /q "%%i" 2>nul
)

echo.
echo --- Result ---
set /a CNT=0
for /d %%i in ("%LOGDIR%\*.expired-*") do set /a CNT+=1
if "%CNT%"=="0" (
  echo   CLEARED - no expired folder left
) else (
  echo   %CNT% folder^(s^) still there. Something still holds them.
  echo   Try again after a reboot, or run from Safe Mode.
)
echo.
pause
