@echo off
REM =========================================================================
REM Imaging Kubernetes in-cluster backup - Windows version of InClusterBackup.sh
REM =========================================================================
REM Same options as the bash version (see README.md).
REM The logic is in lib\InClusterBackup.ps1 (Windows PowerShell 5.1 or later);
REM only kubectl is required. Usage: InClusterBackup.bat ^<namespace^> [options]
REM =========================================================================
setlocal
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0lib\InClusterBackup.ps1" %*
exit /b %ERRORLEVEL%
