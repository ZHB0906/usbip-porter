#Requires -Version 5.1
<#
.SYNOPSIS
    UsbipPorter —— USB/IP 便携客户端（免安装，可整体拷贝迁移）。

.DESCRIPTION
    把悟空派（或任意 Linux usbip 服务端）上的 USB 设备挂载到本机 Windows。
    - 脚本只依赖同目录下的 usbip.exe / libusbip.dll，不写注册表、不留安装痕迹；
    - 唯一例外：VHCI 内核驱动是系统级组件，首次使用需安装一次
      （自动调用 driver\USBip-setup-x64.exe 静默安装）。

.PARAMETER Action
    操作类型：menu(默认) / list / attach / detach / auto / driver / install-task / remove-task / task-status
    - menu         : 交互式菜单
    - list         : 列出远端服务器上可挂载的设备
    - attach       : 挂载指定设备，需要 -BusId（也可 -VidPid 如 30fa:1701）
    - detach       : 卸载指定端口，需要 -Port
    - auto         : 按 config.json 里 Devices 的 VidPid 自动挂载所有匹配设备
    - watch        : 常驻看守，每 15 秒自检并重挂掉线设备（计划任务用的就是它）
    - driver       : 仅检查/安装驱动
    - install-task : 安装「登录时自动挂载」计划任务（管理员，免 UAC）
    - remove-task  : 删除该计划任务
    - task-status  : 查看计划任务状态

.PARAMETER Retries
    auto 模式下单个设备的失败重试次数（每次间隔 10 秒）。
    开机时网络可能还没就绪，计划任务用 -Retries 12 兜底（约 2 分钟）。

.PARAMETER BusId
    远端 busid，例如 6-1（从 list 命令输出的第一列获取）。

.PARAMETER VidPid
    用 VID:PID 代替 busid 指定设备，例如 30fa:1701。

.PARAMETER Port
    本机已导入的端口号，从 usbip port 输出里获取，例如 1。
#>
[CmdletBinding()]
param(
    [ValidateSet('menu', 'list', 'attach', 'detach', 'auto', 'watch', 'driver', 'install-task', 'remove-task', 'task-status')]
    [string]$Action = 'menu',
    [string]$BusId,
    [string]$VidPid,
    [int]$Port = 0,
    [int]$Retries = 0
)

$ErrorActionPreference = 'Continue'
$ScriptPath = $MyInvocation.MyCommand.Path
$ScriptDir = Split-Path -Parent $ScriptPath
$UsbipExe = Join-Path $ScriptDir 'usbip.exe'
$CfgPath = Join-Path $ScriptDir 'config.json'
$DriverSetup = Join-Path $ScriptDir 'driver\USBip-setup-x64.exe'

# ------------------------------------------------------------------
# 配置读写
# ------------------------------------------------------------------

function Get-Config {
    # 读取 config.json；文件不存在时返回内置默认值
    $default = [pscustomobject]@{
        Server  = '192.168.43.192'
        TcpPort = 3240
        Devices = @()
    }
    if (-not (Test-Path $CfgPath)) { return $default }
    try {
        $raw = Get-Content $CfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $raw.Server) { $raw | Add-Member -NotePropertyName Server -NotePropertyValue '192.168.43.192' -Force }
        if (-not $raw.TcpPort) { $raw | Add-Member -NotePropertyName TcpPort -NotePropertyValue 3240 -Force }
        return $raw
    } catch {
        Write-Host "配置文件解析失败，使用默认值：$($_.Exception.Message)" -ForegroundColor Yellow
        return $default
    }
}

function Save-Config($cfg) {
    $cfg | ConvertTo-Json -Depth 5 | Set-Content -Path $CfgPath -Encoding UTF8
}

function Write-Log {
    # 追加一行带时间戳的日志到 logs\usbip-porter.log（计划任务排错用）
    param([string]$Message)
    try {
        $logDir = Join-Path $ScriptDir 'logs'
        if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
        $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
        Add-Content -Path (Join-Path $logDir 'usbip-porter.log') -Value $line -Encoding UTF8
    } catch { }
}

# ------------------------------------------------------------------
# 远程登录（用于修改板上 WiFi）
# ------------------------------------------------------------------

function Get-SshArgs {
    # 生成基础 SSH 参数数组：超时 5 秒、首次自动接受主机指纹
    # config.json 可选字段：SshUser（默认 root）、SshKey（私钥路径，留空则交互输密码）
    param([switch]$Tty)
    $cfg = Get-Config
    $sshExe = (Get-Command ssh.exe -ErrorAction SilentlyContinue).Source
    if (-not $sshExe) {
        $cand = Join-Path $env:SystemRoot 'System32\OpenSSH\ssh.exe'
        if (Test-Path $cand) { $sshExe = $cand }
    }
    if (-not $sshExe) { return $null }
    $list = @('-o', 'ConnectTimeout=5', '-o', 'StrictHostKeyChecking=accept-new', '-o', 'PreferredAuthentications=password,publickey')
    # 私钥优先级：config.json 的 SshKey > 用户目录下约定名 wukongpi > 无（改为交互输密码）
    $keyPath = $cfg.SshKey
    if (-not $keyPath) {
        $guess = Join-Path $env:USERPROFILE '.ssh\wukongpi'
        if (Test-Path $guess) { $keyPath = $guess }
    }
    if ($keyPath -and (Test-Path $keyPath)) { $list += @('-i', $keyPath) }
    if ($Tty) { $list += '-t' }
    $user = if ($cfg.SshUser) { $cfg.SshUser } else { 'root' }
    $list += ('{0}@{1}' -f $user, $cfg.Server)
    return , @{ Exe = $sshExe; Args = $list }
}

function Invoke-BoardCommand {
    # 在悟空派上执行一条命令，返回是否成功（输出直接打到控制台）
    param([string]$Command, [switch]$Tty)
    $s = Get-SshArgs -Tty:$Tty
    if ($null -eq $s) {
        Write-Host '本机没有 ssh 客户端（Windows 10 1809+ 自带），无法远程操作。' -ForegroundColor Red
        return $false
    }
    Write-Host ("执行：ssh {0} `"{1}`"" -f ($s.Args[-1]), $Command) -ForegroundColor DarkGray
    & $s.Exe @($s.Args + $Command)
    return ($LASTEXITCODE -eq 0)
}

function Set-BoardWifi {
    # 修改板上 WiFi：调用板子里的 /usr/local/sbin/wifi-set.sh
    # PS 单引号字符串用 '' 转义单引号，避免 SSID/密码里的特殊字符破坏参数
    $ssid = Read-Host 'WiFi 名称(SSID，留空退出)'
    if ([string]::IsNullOrWhiteSpace($ssid)) { return }
    $ssid = $ssid.Trim()

    $sec = Read-Host '是否加密 [Y/n]'
    $pass = ''
    if ($sec -notmatch '^[nN]') { $pass = Read-Host 'WiFi 密码' }

    $mode = Read-Host 'IP 获取方式 1)DHCP 2)静态 [1]'
    $extra = ''
    if ($mode -eq '2') {
        $addr = Read-Host '静态地址(如 192.168.1.50/24)'
        $gw   = Read-Host '网关(如 192.168.1.1)'
        $dns  = Read-Host 'DNS(回车默认 223.5.5.5)'
        if (-not $dns) { $dns = '223.5.5.5' }
        $extra = " -m static -a '$addr' -g '$gw' -d '$dns'"
    }

    $cmd = "wifi-set.sh -s '$($ssid -replace "'", "''")'"
    if ($pass) { $cmd += " -p '$($pass -replace "'", "''")'" }
    $cmd += $extra

    Write-Host '提示：连接会立即切换，本机 usbip 通道会断开几秒。' -ForegroundColor Yellow
    if (Invoke-BoardCommand -Command $cmd) {
        Write-Host '已下发，约 5 秒后在新网络上生效。' -ForegroundColor Green
        if ($mode -eq '2' -and $addr) {
            $newIp = ($addr -split '/')[0]
            $cfg = Get-Config
            $old = $cfg.Server
            $cfg.Server = $newIp
            Save-Config $cfg
            Write-Host ("服务器地址已从 {0} 更新为 {1}" -f $old, $newIp) -ForegroundColor Green
        }
    }
}

# ------------------------------------------------------------------
# 开机自动挂载（计划任务）
# ------------------------------------------------------------------

$TaskName = 'UsbipPorterAutoAttach'

function Get-AutoTask {
    return (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue)
}

function Install-AutoTask {
    # 注册「用户登录后自动执行 -Action auto」的计划任务
    # 用 Highest 权限 + 登录触发，既不弹 UAC 也能拿到管理员能力
    if (-not (Test-Admin)) {
        Write-Host '注册计划任务需要管理员权限，正在提权...' -ForegroundColor Yellow
        $code = Invoke-Elevated '-Action install-task'
        return ($code -eq 0)
    }
    $ps = (Get-Command powershell.exe).Source
    # 常驻看守模式：登录后延迟 30 秒启动，之后每 15 秒自检一次，掉线自动重挂
    $argLine = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Action watch' -f $ScriptPath
    $act = New-ScheduledTaskAction -Execute $ps -Argument $argLine
    $trg = New-ScheduledTaskTrigger -AtLogOn -User ('{0}\{1}' -f $env:USERDOMAIN, $env:USERNAME)
    $trg.Delay = 'PT30S'
    $set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
    $pri = New-ScheduledTaskPrincipal -UserId ('{0}\{1}' -f $env:USERDOMAIN, $env:USERNAME) `
        -RunLevel Highest -LogonType Interactive
    try {
        Register-ScheduledTask -TaskName $TaskName -Action $act -Trigger $trg `
            -Settings $set -Principal $pri -Force -ErrorAction Stop | Out-Null
        Write-Host '已安装计划任务：登录后 30 秒自动挂载 config.json 中的设备。' -ForegroundColor Green
        Write-Log 'install-task 成功'
        return $true
    } catch {
        Write-Host ("注册失败：{0}" -f $_.Exception.Message) -ForegroundColor Red
        return $false
    }
}

function Remove-AutoTask {
    if (-not (Test-Admin)) {
        $code = Invoke-Elevated '-Action remove-task'
        return ($code -eq 0)
    }
    if (-not (Get-AutoTask)) { Write-Host '计划任务不存在。' -ForegroundColor Yellow; return $true }
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Host '已删除计划任务。' -ForegroundColor Green
    return $true
}

function Show-TaskStatus {
    $t = Get-AutoTask
    if (-not $t) { Write-Host '未安装开机自动挂载计划任务。' -ForegroundColor Yellow; return }
    $info = Get-ScheduledTaskInfo -TaskName $TaskName
    Write-Host '开机自动挂载：已安装' -ForegroundColor Green
    Write-Host ("  状态：{0}   上次运行：{1}   结果：{2}" -f $t.State, $info.LastRunTime, $info.LastTaskResult)
}

# ------------------------------------------------------------------
# 权限与驱动
# ------------------------------------------------------------------

function Test-Admin {
    # 判断当前进程是否已是管理员
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]$id).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-Elevated {
    # 以管理员身份重新启动自己，并把当前参数原样带过去（attach 必须提权）
    param([string]$ExtraArgs)
    $argList = "-NoProfile -ExecutionPolicy Bypass -File `"$ScriptPath`" $ExtraArgs"
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -Verb RunAs -Wait -PassThru
    return $p.ExitCode
}

function Test-Driver {
    # 检查 VHCI 虚拟主控驱动是否已安装（存在即视为就绪）
    $dev = Get-PnpDevice -ErrorAction SilentlyContinue |
        Where-Object { $_.FriendlyName -match 'USBip.*Emulated Host Controller' }
    return ($null -ne $dev)
}

function Install-Driver {
    # 静默安装官方签名驱动；需要管理员权限
    if (-not (Test-Path $DriverSetup)) {
        Write-Host "找不到驱动安装包：$DriverSetup" -ForegroundColor Red
        return $false
    }
    if (-not (Test-Admin)) {
        Write-Host "安装驱动需要管理员权限，正在提权..." -ForegroundColor Yellow
        $code = Invoke-Elevated "-Action driver"
        return ($code -eq 0)
    }
    Write-Host "正在安装 VHCI 驱动（约 30 秒）..." -ForegroundColor Cyan
    $p = Start-Process -FilePath $DriverSetup -Wait -PassThru `
        -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART'
    Start-Sleep -Seconds 2
    if (Test-Driver) {
        Write-Host "驱动安装成功。" -ForegroundColor Green
        return $true
    }
    Write-Host "驱动安装后仍未检测到设备，安装器返回码：$($p.ExitCode)" -ForegroundColor Red
    return $false
}

function Assert-Driver {
    # 挂载前置条件检查：驱动缺失则尝试安装
    if (Test-Driver) { return $true }
    Write-Host "未检测到 USBip VHCI 驱动，需要先安装。" -ForegroundColor Yellow
    return (Install-Driver)
}

# ------------------------------------------------------------------
# usbip 命令封装
# ------------------------------------------------------------------

function Invoke-Usbip {
    # 调用同目录 usbip.exe；返回 stdout+stderr 的文本数组
    # 注意：参数名不能叫 $Args，它是 PowerShell 自动变量，会被覆盖成空
    param([string[]]$ArgumentList, [switch]$AllowFail)
    $out = & $UsbipExe @ArgumentList 2>&1
    if (-not $AllowFail -and $LASTEXITCODE -ne 0) {
        throw ("usbip " + ($ArgumentList -join ' ') + " 失败：`n" + ($out -join "`n"))
    }
    return $out
}

function Get-RemoteDevices {
    # 解析远端设备列表，返回 [pscustomobject] 数组：BusId / Desc / VidPid
    $cfg = Get-Config
    $lines = Invoke-Usbip -ArgumentList @('list', '-r', $cfg.Server) -AllowFail
    $res = @()
    foreach ($line in $lines) {
        $m = [regex]::Match($line, '^\s+(\d+-\d+(\.\d+)?)\s*:\s*(.+?)\s*\(([0-9a-fA-F]{4}:[0-9a-fA-F]{4})\)')
        if ($m.Success) {
            $res += [pscustomobject]@{
                BusId = $m.Groups[1].Value
                Desc  = $m.Groups[3].Value.Trim()
                VidPid = $m.Groups[4].Value.ToLower()
            }
        }
    }
    return $res
}

function Get-LocalPorts {
    # 解析本机已导入的端口，返回 [pscustomobject] 数组：Port / Desc / BusId / Server
    $lines = Invoke-Usbip -ArgumentList @('port') -AllowFail
    $res = @()
    $cur = $null
    foreach ($line in $lines) {
        $mp = [regex]::Match($line, '^Port\s+(\d+):\s*(.*)$')
        if ($mp.Success) {
            $cur = [pscustomobject]@{
                Port = [int]$mp.Groups[1].Value
                Desc = $mp.Groups[2].Value.Trim()
                BusId = ''
                Server = ''
            }
            $res += $cur
            continue
        }
        $mu = [regex]::Match($line, '->\s*usbip://([^:]+):(\d+)/(\S+)')
        if ($mu.Success -and $null -ne $cur) {
            $cur.Server = $mu.Groups[1].Value
            $cur.BusId = $mu.Groups[3].Value
        }
    }
    return $res
}

function Show-RemoteDevices {
    # 打印远端设备列表并返回数组
    $cfg = Get-Config
    Write-Host "`n服务器 $($cfg.Server):$($cfg.TcpPort) 上可挂载的设备：" -ForegroundColor Cyan
    $devs = Get-RemoteDevices
    if ($devs.Count -eq 0) {
        Write-Host "  (无，请确认板子已插设备且 usbipd 已启动)" -ForegroundColor DarkGray
        return $devs
    }
    $i = 1
    foreach ($d in $devs) {
        Write-Host ("  [{0}] {1,-8} {2}  ({3})" -f $i, $d.BusId, $d.Desc, $d.VidPid)
        $i++
    }
    return $devs
}

function Show-LocalPorts {
    $ports = Get-LocalPorts
    Write-Host "`n本机已挂载的设备：" -ForegroundColor Cyan
    if ($ports.Count -eq 0) {
        Write-Host "  (无)" -ForegroundColor DarkGray
        return $ports
    }
    foreach ($p in $ports) {
        Write-Host ("  port {0,-3} <- {1}/{2}  {3}" -f $p.Port, $p.Server, $p.BusId, $p.Desc)
    }
    return $ports
}

function Mount-Device {
    # 挂载：需要管理员权限；已挂载的设备会被跳过
    param([string]$TargetBusId, [string]$TargetVidPid)

    if (-not (Assert-Driver)) { return $false }

    if (-not (Test-Admin)) {
        $extra = "-Action attach"
        if ($TargetBusId) { $extra += " -BusId $TargetBusId" }
        if ($TargetVidPid) { $extra += " -VidPid $TargetVidPid" }
        $code = Invoke-Elevated $extra
        return ($code -eq 0)
    }

    $cfg = Get-Config
    if (-not $TargetBusId) {
        $devs = Get-RemoteDevices
        if ($TargetVidPid) {
            $hit = $devs | Where-Object { $_.VidPid -eq $TargetVidPid.ToLower() } | Select-Object -First 1
            if (-not $hit) { Write-Host "远端没有 $TargetVidPid 设备。" -ForegroundColor Red; return $false }
            $TargetBusId = $hit.BusId
        } elseif ($devs.Count -eq 1) {
            $TargetBusId = $devs[0].BusId
        } else {
            Write-Host "请用 -BusId 指定要挂载的设备。" -ForegroundColor Yellow
            return $false
        }
    }

    $already = Get-LocalPorts | Where-Object { $_.BusId -eq $TargetBusId -and $_.Server -eq $cfg.Server }
    if ($already) {
        Write-Host "$TargetBusId 已挂载在 port $($already.Port)，跳过。" -ForegroundColor Green
        return $true
    }

    Write-Host "正在挂载 $TargetBusId ..." -ForegroundColor Cyan
    $out = Invoke-Usbip -ArgumentList @('attach', '-r', $cfg.Server, '-b', $TargetBusId) -AllowFail
    Write-Host ($out -join "`n")
    $ok = ($out -join "`n") -match 'successfully attached'
    if ($ok) { Write-Host "挂载成功。" -ForegroundColor Green } else { Write-Host "挂载失败。" -ForegroundColor Red }
    return $ok
}

function Unmount-Device {
    param([int]$TargetPort)
    if ($TargetPort -le 0) {
        Write-Host "请用 -Port 指定端口号。" -ForegroundColor Yellow
        return $false
    }
    $out = Invoke-Usbip -ArgumentList @('detach', '-p', "$TargetPort") -AllowFail
    Write-Host ($out -join "`n")
    return (($out -join "`n") -match 'successfully detached')
}

# ------------------------------------------------------------------
# 交互菜单
# ------------------------------------------------------------------

function Show-Menu {
    while ($true) {
        $cfg = Get-Config
        Write-Host ''
        Write-Host '================ UsbipPorter ================' -ForegroundColor Cyan
        Write-Host (" 服务器：{0}:{1}   驱动：{2}" -f $cfg.Server, $cfg.TcpPort, $(if (Test-Driver) { '已安装' } else { '未安装' }))
        Write-Host '  1) 列出远端设备'
        Write-Host '  2) 挂载设备'
        Write-Host '  3) 卸载设备'
        Write-Host '  4) 修改服务器地址'
        Write-Host '  5) 按配置自动挂载'
        Write-Host '  6) 检查/安装驱动'
        Write-Host '  7) 打开图形界面 (wusbip)'
        Write-Host '  8) 修改悟空派 WiFi'
        Write-Host '  9) 开机自动挂载＋掉线自愈（安装/卸载/查看）'
        Write-Host '  0) 退出'
        Write-Host '============================================' -ForegroundColor Cyan
        $choice = Read-Host '请选择'
        switch ($choice) {
            '1' { Show-RemoteDevices | Out-Null; Show-LocalPorts | Out-Null }
            '2' {
                $devs = Show-RemoteDevices
                if ($devs.Count -gt 0) {
                    $pick = Read-Host '输入序号或 busid（如 1 或 6-1）'
                    $target = $pick
                    if ($pick -match '^\d+$' -and [int]$pick -ge 1 -and [int]$pick -le $devs.Count) {
                        $target = $devs[[int]$pick - 1].BusId
                    }
                    Mount-Device -TargetBusId $target | Out-Null
                }
            }
            '3' {
                $ports = Show-LocalPorts
                if ($ports.Count -gt 0) {
                    $pn = Read-Host '输入要卸载的 port 号'
                    Unmount-Device -TargetPort ([int]$pn) | Out-Null
                }
            }
            '4' {
                $s = Read-Host "新的服务器地址（当前 $($cfg.Server)）"
                if ($s) { $cfg.Server = $s.Trim(); Save-Config $cfg; Write-Host '已保存。' -ForegroundColor Green }
            }
            '5' {
                if (-not $cfg.Devices -or $cfg.Devices.Count -eq 0) {
                    Write-Host 'config.json 里没有 Devices 配置。' -ForegroundColor Yellow
                } else {
                    foreach ($d in $cfg.Devices) {
                        Write-Host ("-> {0} ({1})" -f $d.Name, $d.VidPid)
                        Mount-Device -TargetVidPid $d.VidPid | Out-Null
                    }
                }
            }
            '6' { if (Test-Driver) { Write-Host '驱动已安装。' -ForegroundColor Green } else { Install-Driver | Out-Null } }
            '7' {
                $gui = Join-Path $ScriptDir 'wusbip.exe'
                if (Test-Path $gui) { Start-Process $gui } else { Write-Host '缺少 wusbip.exe' -ForegroundColor Red }
            }
            '8' { Set-BoardWifi }
            '9' {
                Show-TaskStatus
                Write-Host '  1) 安装   2) 卸载   0) 返回'
                $sub = Read-Host '请选择'
                if ($sub -eq '1') { Install-AutoTask | Out-Null }
                elseif ($sub -eq '2') { Remove-AutoTask | Out-Null }
            }
            '0' { return }
            default { Write-Host '无效选项。' -ForegroundColor Yellow }
        }
    }
}

# ------------------------------------------------------------------
# 入口
# ------------------------------------------------------------------

if (-not (Test-Path $UsbipExe)) {
    Write-Host "缺少 usbip.exe，请确认整个文件夹被完整拷贝。" -ForegroundColor Red
    exit 1
}

switch ($Action) {
    'list'   { Show-RemoteDevices | Out-Null; Show-LocalPorts | Out-Null; exit 0 }
    'attach' {
        $ok = Mount-Device -TargetBusId $BusId -TargetVidPid $VidPid
        if ($ok) { exit 0 } else { exit 1 }
    }
    'detach' {
        $ok = Unmount-Device -TargetPort $Port
        if ($ok) { exit 0 } else { exit 1 }
    }
    'auto' {
        # 开机场景：网络可能还没就绪，按 -Retries 次数重试（每次间隔 10 秒）
        $cfg = Get-Config
        Write-Log ('auto 开始：server={0} 设备数={1} 重试={2}' -f $cfg.Server, $cfg.Devices.Count, $Retries)
        Write-Log ('环境：admin={0} driver={1}' -f (Test-Admin), (Test-Driver))
        $fail = 0
        foreach ($d in $cfg.Devices) {
            $ok = $false
            for ($i = 0; $i -le $Retries; $i++) {
                if ($i -gt 0) { Start-Sleep -Seconds 10 }
                Write-Host ("-> {0} ({1})" -f $d.Name, $d.VidPid)
                if (Mount-Device -TargetVidPid $d.VidPid) { $ok = $true; break }
                if ($i -lt $Retries) { Write-Host ("   第 {0} 次失败，10 秒后重试" -f ($i + 1)) -ForegroundColor Yellow }
            }
            Write-Log ('{0} ({1}) -> {2}' -f $d.Name, $d.VidPid, $(if ($ok) { 'ok' } else { 'fail' }))
            if (-not $ok) { $fail++ }
        }
        Write-Log ('auto 结束：失败 {0} 个' -f $fail)
        if ($fail -eq 0) { exit 0 } else { exit 1 }
    }
    'watch' {
        # 常驻看守：每 15 秒检查本地端口，设备掉线就重挂
        # 注意：设备一旦被挂载，就会从服务端「可挂载列表」里消失，
        #       所以判断"是否在线"只能看本机 usbip port，不能查远端列表。
        $cfg = Get-Config
        Write-Log ('watch 启动：server={0} 设备数={1} admin={2}' -f $cfg.Server, $cfg.Devices.Count, (Test-Admin))
        $busMap = @{}   # vidpid -> 最近一次成功挂载的 busid
        $lastMsg = @{}
        while ($true) {
            $ports = Get-LocalPorts
            foreach ($d in $cfg.Devices) {
                $vid = $d.VidPid.ToLower()
                $busid = $busMap[$vid]
                if ($busid -and ($ports | Where-Object { $_.BusId -eq $busid })) {
                    if ($lastMsg[$vid] -ne 'online') {
                        Write-Log ('{0} ({1}) 在线' -f $d.Name, $busid)
                        $lastMsg[$vid] = 'online'
                    }
                    continue
                }
                $hit = (Get-RemoteDevices) | Where-Object { $_.VidPid -eq $vid } | Select-Object -First 1
                if (-not $hit) {
                    # 服务端可能还握着上一次的会话，等它超时释放后再试
                    if ($lastMsg[$vid] -ne 'wait') {
                        Write-Log ('{0} ({1}) 暂不可用，15 秒后重试' -f $d.Name, $d.VidPid)
                        $lastMsg[$vid] = 'wait'
                    }
                    continue
                }
                Write-Host ("挂载 {0} ({1}) ..." -f $d.Name, $hit.BusId)
                $ok = Mount-Device -TargetBusId $hit.BusId
                Write-Log ('{0} ({1}) 挂载 -> {2}' -f $d.Name, $hit.BusId, $(if ($ok) { 'ok' } else { 'fail' }))
                if ($ok) { $busMap[$vid] = $hit.BusId; $lastMsg[$vid] = 'online' }
                else { $lastMsg[$vid] = 'retry' }
            }
            Start-Sleep -Seconds 15
        }
    }
    'install-task' { if (Install-AutoTask) { exit 0 } else { exit 1 } }
    'remove-task'  { if (Remove-AutoTask)  { exit 0 } else { exit 1 } }
    'task-status'  { Show-TaskStatus; exit 0 }
    'driver' {
        if (Test-Driver) { Write-Host '驱动已安装。' -ForegroundColor Green; exit 0 }
        if (Install-Driver) { exit 0 } else { exit 1 }
    }
    default { Show-Menu }
}
