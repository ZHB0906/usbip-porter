@echo off
rem UsbipPorter launcher
rem
rem Double click        : open interactive menu
rem run.cmd -Action list
rem run.cmd -Action attach -VidPid 30fa:1701
rem run.cmd -Action install-task     (auto attach at logon + self heal)
rem run.cmd -Action task-status
rem run.cmd -Action remove-task
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0usbip-porter.ps1" %*
if "%~1"=="" pause
