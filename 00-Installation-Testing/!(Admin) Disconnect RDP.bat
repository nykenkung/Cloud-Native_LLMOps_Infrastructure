@echo off
net session >nul 2>&1 || (powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs" & exit /b)
for /f "tokens=1" %%s in ('query session ^| findstr /b ">"') do set "SESS=%%s"
if /i not "%SESS:~1%"=="console" (%windir%\System32\tscon.exe %SESS:~1% /dest:console || pause)