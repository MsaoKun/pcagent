@echo off
rem pcagent GUI launcher
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -STA -File "%~dp0pcagent-gui.ps1"
