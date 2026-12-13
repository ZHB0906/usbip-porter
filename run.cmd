@echo off
rem UsbipPorter 启动器：双击 = 打开菜单；也可带参数，例如
rem   run.cmd -Action list
rem   run.cmd -Action auto
rem   run.cmd -Action attach -VidPid 30fa:1701
rem   run.cmd -Action install-task     （开机自动挂载 + 掉线自愈）
rem   run.cmd -Action task-status
rem   run.cmd -Action remove-task
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0usbip-porter.ps1" %*
if "%~1"=="" pause
