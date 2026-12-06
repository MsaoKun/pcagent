@echo off
rem pcagent key rotation (console version)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0rotate-key.ps1"
pause
