# UsbipPorter

便携式 **USB/IP** 客户端：把跑 Linux 的开发板（本项目在**悟空派 H3-Zero / Armbian** 上验证）插着的 USB 设备（鼠标、键盘、U 盘、烧录器、加密狗……）通过 WiFi/网线转发到 Windows，像本地插着一样使用。

整个工具就是**一个文件夹**，拷到任何 Windows 10/11 上双击即用；除首次安装 VHCI 驱动外不写注册表、不留安装痕迹。

## 特性

- **免安装、可迁移**：文件夹拷走即用，首次运行自动装微软签名的 VHCI 驱动
- **中文菜单**：列设备 / 挂载 / 卸载 / 改服务器地址，不用记命令
- **开机自动挂载**：计划任务登录后自动挂载，最高权限运行，不弹 UAC
- **掉线自愈**：看守模式每 15 秒自检，断线约 12 秒内自动重挂
- **远程改板子 WiFi**：菜单 8 直接切换悟空派的 WiFi，支持 DHCP / 静态 IP
- **日志可查**：`logs/usbip-porter.log` 记录每次挂载结果

## 工作原理

```
┌──────────────┐   USB 设备        
│  USB 鼠标/U盘 │──┐
└──────────────┘  │
                  ▼
        ┌──────────────────┐        TCP 3240        ┌─────────────────┐
        │  悟空派 (Linux)  │ ────────────────────▶ │ Windows (本工具) │
        │  usbipd 导出设备 │      WiFi / 有线       │ usbip.exe 挂载   │
        └──────────────────┘                        └─────────────────┘
                                                     设备管理器里出现
```

设备一旦被导出，就**不再属于板子**（板子自己用不了），由 Windows 端接管。

## 目录结构

```
usbip-porter/
├─ run.cmd                  启动器：双击打开菜单
├─ usbip-porter.ps1         主程序
├─ config.json              服务器地址、要自动挂载的设备、SSH 配置
├─ usbip.exe / *.dll        usbip 客户端（usbip-win2）
├─ wusbip.exe               官方图形界面（可选）
├─ driver/USBip-setup-x64.exe   驱动安装包（微软签名）
├─ board/wifi-set.sh        板端 WiFi 配置脚本（菜单 8 会调用它）
└─ logs/                    运行日志（不入库）
```

## 快速开始

### 一、板子（服务端）一次性配置

```bash
# 1. 安装 usbip 服务端
apt-get update && apt-get install -y usbip

# 2. 开机加载 usbip-host 模块
echo usbip-host > /etc/modules-load.d/usbip.conf
modprobe usbip-host

# 3. 启动 usbipd 并设为开机自启
systemctl enable --now usbipd

# 4. 插上设备后确认能被导出
usbip list -l
```

热插拔自动导出（可选，插上即导出）：

```bash
cat > /etc/udev/rules.d/90-usbip-autobind.rules <<'EOF'
ACTION=="add", SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", \
  RUN+="/bin/sh -c '/usr/sbin/usbip bind -b %k >/dev/null 2>>/var/log/usbip-autobind.log'"
EOF
udevadm control --reload-rules
```

想排除某些设备不导出（比如本机要自己用的鼠标），把它们写进 `/etc/usbip/deny.list`（`VID:PID` 一行一个）。

### 二、Windows（客户端）

1. 拷贝整个 `usbip-porter` 文件夹（或 `git clone`）到 Windows 10/11
2. 双击 `run.cmd`
3. 选 `4` 填写板子 IP（如 `192.168.43.192`）
4. 选 `2` 挂载设备 —— 首次会**自动装驱动**（UAC 点"是"），装完再点一次 UAC 完成挂载
5. 设备管理器里出现新设备，即挂载成功

> 想让某些设备每次开机自动挂载：把它们的 `VID:PID` 写进 `config.json` 的 `Devices`，然后选菜单 `9` → `1) 安装`。

## 菜单说明

| 选项 | 作用 |
|---|---|
| 1 | 列出远端可挂载设备 + 本机已挂载端口 |
| 2 | 挂载设备（输入序号或 busid，如 `1` / `6-1`） |
| 3 | 卸载设备（输入 port 号） |
| 4 | 修改服务器地址（写入 `config.json`） |
| 5 | 按 `config.json` 里的 `Devices` 逐个挂载 |
| 6 | 检查/安装 VHCI 驱动 |
| 7 | 打开官方图形界面 `wusbip.exe` |
| 8 | 修改悟空派 WiFi（调用板端 `wifi-set.sh`） |
| 9 | 开机自动挂载：安装 / 卸载 / 查看状态 |

## 命令行用法

```powershell
run.cmd                                        # 交互菜单
run.cmd -Action list                           # 列出设备
run.cmd -Action attach -BusId 6-1              # 按 busid 挂载
run.cmd -Action attach -VidPid 30fa:1701       # 按 VID:PID 挂载（自动找 busid）
run.cmd -Action detach -Port 1                 # 卸载 port 1
run.cmd -Action auto                           # 按 config.json 挂载一次
run.cmd -Action watch                          # 常驻看守（掉线自动重挂）
run.cmd -Action install-task                   # 安装开机自动挂载计划任务
run.cmd -Action task-status                    # 查看计划任务状态
run.cmd -Action remove-task                    # 删除计划任务
run.cmd -Action driver                         # 只检查/安装驱动
```

`config.json` 示例：

```json
{
  "Server":  "192.168.43.192",
  "TcpPort":  3240,
  "SshUser":  "root",
  "SshKey":  "",
  "Devices":  [
    { "Name": "鼠标", "VidPid": "30fa:1701" }
  ]
}
```

- `SshKey` 留空时：先找 `%USERPROFILE%\.ssh\wukongpi`，再没有就提示输密码（供菜单 8 改 WiFi 用）

## 修改板子 WiFi

需要先把 `board/wifi-set.sh` 放到板子的 `/usr/local/sbin/` 并加执行权限：

```bash
scp board/wifi-set.sh root@<板子IP>:/usr/local/sbin/
ssh root@<板子IP> "chmod +x /usr/local/sbin/wifi-set.sh"
```

之后在 Windows 菜单选 `8` 即可；选静态 IP 时会**自动把 `config.json` 的服务器地址改成新 IP**。

板子上也可以直接用：

```bash
wifi-set.sh                       # 交互式：扫描 → 选网络 → 输密码
wifi-set.sh -l                    # 列出已保存连接
wifi-set.sh -r                    # 扫描周边 WiFi
wifi-set.sh -s "SSID" -p "密码"    # 切换到某个 WiFi（DHCP）
wifi-set.sh -s "SSID" -p "密码" -m static -a 192.168.1.50/24 -g 192.168.1.1
```

## 常见问题

**Q：Windows 端 `list -r` 能看到设备，`attach` 报 `Device busy (already exported)`？**
说明板子上还残留着上一次的会话。在板子上 `systemctl restart usbipd` 后重试。

**Q：挂上后过一会儿自己掉了？**
用菜单 `9` 安装看守任务，它会在 15 秒内自动重挂；也可以手动 `run.cmd -Action watch`。

**Q：插的鼠标在板子上不能用了？**
正常。`usbip bind` 会把设备从板子内核里摘出来交给 Windows。想要板子自己用，执行 `usbip unbind -b <busid>` 并把 `VID:PID` 写进 `/etc/usbip/deny.list`。

**Q：`run.cmd` 窗口顶部出现 `'xxx' 不是内部或外部命令`？**
那是旧版本 `run.cmd`（中文注释 + LF 换行）被 cmd 误解析，更新到最新版即可。

**Q：换了 WiFi/路由器后连不上？**
板子的静态 IP 绑定在原连接上。用串口/HDMI 登录后执行：
`nmcli con mod "<连接名>" ipv4.method auto; nmcli con up "<连接名>"`。

**Q：能不能同时挂多个设备？**
可以，每个设备占一个 port。注意板子 USB 供电有限，U 盘/4G 模块等建议用**带电源的 USB HUB**。

## 说明

- 客户端基于 [usbip-win2](https://github.com/vadimgrn/usbip-win2)，驱动为微软硬件认证签名
- 仅支持 Windows 10 / 11 x64
- 同一设备同一时间只能被一台电脑挂载
