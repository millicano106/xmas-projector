@echo off
rem Double-click while logged in as the guest user. Installs and starts the projector player.
rem Keep this file next to XmasProjector.ps1. Add -Uninstall to remove.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0XmasProjector.ps1" %*
