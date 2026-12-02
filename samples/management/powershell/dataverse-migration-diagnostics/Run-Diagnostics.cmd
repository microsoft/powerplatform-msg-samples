@echo off
setlocal
title Dataverse Migration Diagnostics

echo.
echo ======================================================================
echo   Dataverse Migration Diagnostics
echo   Read-only collector for Standard-to-Full migration planning
echo ======================================================================
echo.

rem Use Windows PowerShell's own modules even when this file is started from a PowerShell 7 window, which passes
rem PowerShell 7's module folders along (they break Get-FileHash and others in Windows PowerShell).
set "PSModulePath="

rem Files downloaded from the internet are marked as such; unblock this folder's own files so PowerShell runs them.
powershell.exe -NoLogo -NoProfile -Command "Get-ChildItem -LiteralPath '%~dp0.' -File | Unblock-File" >nul 2>&1

if /i "%~1"=="preflight" (
  echo Checking this computer. Nothing is collected and nothing is changed.
  echo.
  powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0Collect-DataverseMigrationDiagnostics.ps1" -Preflight %2 %3
  goto done
)

where pac >nul 2>&1
if errorlevel 1 (
  echo Microsoft Power Platform CLI ^(pac^) was not found.
  echo.
  echo Install it from https://aka.ms/PowerAppsCLI, create a PAC auth
  echo profile for the Dataverse environment, and run this file again.
  echo To check everything else on this computer, run: Run-Diagnostics.cmd preflight
  echo.
  pause
  exit /b 1
)

powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0Collect-DataverseMigrationDiagnostics.ps1"

:done
set "EXITCODE=%ERRORLEVEL%"
echo.
if "%EXITCODE%"=="3" (
  echo PowerShell is locked down on this computer ^(Constrained Language mode^). See the message above.
) else if "%EXITCODE%"=="4" (
  echo PowerShell is damaged on this computer. See the message above.
) else if not "%EXITCODE%"=="0" (
  echo The collector did not complete. Read the error above, then run: Run-Diagnostics.cmd preflight
  echo and read the preflight report it saves on your desktop. It says what to fix.
)
pause
exit /b %EXITCODE%