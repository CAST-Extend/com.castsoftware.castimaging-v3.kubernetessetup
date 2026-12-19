@echo off
REM =========================================================================
REM Imaging Kubernetes in-cluster backup report - Windows version of InClusterBackupReport.sh
REM =========================================================================
REM Same options as the bash version (see README.md).
REM The logic is in lib\InClusterBackupReport.ps1 (Windows PowerShell 5.1 or later);
REM only kubectl is required. Usage: InClusterBackupReport.bat ^<namespace^> [options]
REM =========================================================================
setlocal
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0lib\InClusterBackupReport.ps1" %*
exit /b %ERRORLEVEL%
