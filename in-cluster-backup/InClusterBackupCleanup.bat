@echo off
REM =========================================================================
REM Imaging Kubernetes in-cluster backup cleanup - Windows version of InClusterBackupCleanup.sh
REM =========================================================================
REM Same options as the bash version (see README.md).
REM The logic is in lib\InClusterBackupCleanup.ps1 (Windows PowerShell 5.1 or later);
REM only kubectl is required. Usage: InClusterBackupCleanup.bat ^<namespace^> [options]
REM =========================================================================
setlocal
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0lib\InClusterBackupCleanup.ps1" %*
exit /b %ERRORLEVEL%
