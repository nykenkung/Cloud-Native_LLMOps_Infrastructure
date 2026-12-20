@echo off
net session >nul 2>&1
if %errorlevel% neq 0 (
    powershell -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b)

:loop
wsl -l -v
wsl --mount --vhd D:\WSL_Ubuntu-24.04\WSL_Models.vhdx --name models
wsl -d Ubuntu-24.04 --exec sleep infinity
wsl --shutdown
timeout /t 5 /nobreak >nul
goto loop