@echo off
setlocal
set SCRIPT_DIR=%~dp0
set LOG=%SCRIPT_DIR%build-log.txt

echo === Ableton Silent Mode build started %DATE% %TIME% === > "%LOG%"

echo. >> "%LOG%"
echo --- Step 1: ensure ps2exe is installed --- >> "%LOG%"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT_DIR%Install-Ps2exe.ps1" >> "%LOG%" 2>&1

echo. >> "%LOG%"
echo --- Step 2: run Build-AbletonSilentMode.ps1 (combine modules + compile with ps2exe) --- >> "%LOG%"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT_DIR%Build-AbletonSilentMode.ps1" >> "%LOG%" 2>&1

echo. >> "%LOG%"
echo === BUILD_SCRIPT_DONE === >> "%LOG%"
