@echo off
REM =========================================================================
REM Imaging Kubernetes in-cluster restore - Windows version of InClusterRestore.sh
REM =========================================================================
REM Same options as the bash version (see README.md).
REM The logic is in lib\InClusterRestore.ps1 (Windows PowerShell 5.1 or later);
REM only kubectl is required. Usage: InClusterRestore.bat ^<namespace^> [options]
REM =========================================================================
setlocal
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0lib\InClusterRestore.ps1" %*
exit /b %ERRORLEVEL%
