@echo off
rem Direct call, not conhost --headless: on this Windows build the conhost wrapper returned
rem in ~80 ms without running or waiting for the child (measured 2026-11-13).
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%~dp0tools\Set-MihomoSystemProxy.ps1"
exit /b %errorlevel%
