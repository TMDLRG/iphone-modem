@echo off
rem Like "Start Modem.cmd", but also carries UDP (video calls, QUIC, games)
rem through the iPhone. Needs a Modem app with UDP support; with an older app
rem UDP simply stays off. To go back, close this window and use "Start Modem.cmd".
setlocal
cd /d "%~dp0windows"
if not exist ModemBridge.exe goto setup
if not exist tools\tun2socks.exe goto setup
if not exist tools\wintun.dll goto setup
goto run

:setup
echo Running first-time setup...
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0windows\setup.ps1"
if errorlevel 1 goto failed

:run
ModemBridge.exe --mode full --udp
if errorlevel 1 pause
exit /b

:failed
echo Setup failed. See the messages above.
pause
exit /b 1
