@echo off
setlocal
set "ACTION=AutostartOff"
set "DRY="
for %%A in (%*) do (
  if /i not "%%~A"=="--check" if /i not "%%~A"=="--noPause" if /i not "%%~A"=="--dry" goto :invalid_args
  if /i "%%~A"=="--check" set "ACTION=Status"
  if /i "%%~A"=="--dry" set "DRY=-DryRun"
)
rem Direct call, not conhost --headless: on this Windows build the conhost wrapper returned
rem in ~80 ms without running or waiting for the child (measured 2026-11-13).
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%~dp0tools\Network.ps1" -Action %ACTION% %DRY%
exit /b %errorlevel%

:invalid_args
exit /b 2
