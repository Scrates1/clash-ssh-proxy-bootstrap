@echo off
if /I "%~1"=="--smoke-test" goto :smoke
start "" wscript.exe //Nologo "%~dp0Open-ProxyManager.vbs" %*
exit /b 0
:smoke
cscript.exe //B //Nologo "%~dp0Open-ProxyManager.vbs" %*
exit /b %ERRORLEVEL%
