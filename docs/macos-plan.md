# macOS 版本规划

> 状态：规划中（尚未实现）
> 目标：在 macOS 上复刻「开机自动认证 + 0.45 秒断线重连」

---

## 一、可行性结论

**可行。** Dr.COM 的 Web 门户认证是纯 HTTP 协议（`POST 0.htm` + `DDDDD/upass` 表单），与操作系统无关。macOS 只要能发 HTTP 请求，就能完成认证。

真正需要重写的是**进程守护、开机自启、网络状态检测**这三部分（Windows 上是 SYSTEM 计划任务 + PowerShell，macOS 上是 launchd + Python/Shell）。

前提条件：

- 学校提供 **Web 门户认证**（而非仅客户端认证）。杨林校区是 Web 门户，满足。
- 部分学校 Dr.COM 强制使用客户端（如 `Dr.COM 客户端 for Mac`），此时 Web 门户可能被禁用，需要单独确认。

---

## 二、技术选型

| 方案 | 优点 | 缺点 | 结论 |
|---|---|---|---|
| **Python 3 + launchd** | 逻辑可直接移植自 PowerShell 版；跨版本稳定；开发快 | 需确认系统 Python 可用（macOS 12+ 需 `xcode-select --install`） | ✅ **推荐** |
| Swift + launchd | 原生、可打包成 .app、无运行时依赖 | 开发成本高；需签名/公证才能分发 | 后续可选 |
| Shell + curl + launchd | 零依赖 | 逻辑复杂（JSON 解析、MD5 变换）难维护 | ❌ 不推荐 |
| 快捷指令 / Automator | 用户友好 | 无法做高频轮询 | ❌ 不可行 |

**推荐路径**：先用 Python 3 实现核心（快速验证），稳定后再考虑用 Swift 包一层 .app。

---

## 三、架构设计

```
/usr/local/lib/kmcc-autologin/
├── autologin.py          # 主程序：守护 / 认证 / 断线重连
├── config.json           # 配置（与 Windows 版字段一致）
├── install.sh            # 安装 launchd 服务
├── uninstall.sh          # 卸载
└── status.sh             # 查看状态

~/Library/LaunchAgents/com.kmcc.autologin.plist   # 用户级（登录后启动）
/Library/LaunchDaemons/com.kmcc.autologin.plist   # 系统级（开机即启动，需 sudo）
```

### launchd 配置要点

```xml
<key>Label</key>            <string>com.kmcc.autologin</string>
<key>ProgramArguments</key> <array><string>/usr/bin/python3</string><string>/usr/local/lib/kmcc-autologin/autologin.py</string></array>
<key>RunAtLoad</key>        <true/>
<key>KeepAlive</key>        <true/>          <!-- 进程退出自动拉起 -->
<key>ThrottleInterval</key> <integer>5</integer>
<key>StandardOutPath</key>  <string>/tmp/kmcc-autologin.log</string>
```

`KeepAlive=true` 相当于 Windows 版的"任务自愈"，进程崩了 5 秒后自动重启。

---

## 四、核心逻辑移植映射

| 功能 | Windows 实现 | macOS 实现 |
|---|---|---|
| 认证请求 | `HttpWebRequest` POST | `urllib.request` / `requests` |
| 密码变换 | `MD5(pid+pwd+calg)+calg+pid` | 同（`hashlib.md5`） |
| 在线探测 | `TcpClient` 连 `223.5.5.5:53` | `socket.create_connection(('223.5.5.5', 53), timeout=0.5)` |
| 位置判定 | `NetworkInterface` 读 IPv4 | `socket` + `ifconfig` 解析 `en0` |
| WiFi 名 | `netsh wlan show interfaces` | `networksetup -getairportnetwork en0`（或 CoreWLAN） |
| 开机自启 | SYSTEM 计划任务 | LaunchDaemon（`/Library/LaunchDaemons`） |
| 配置热重载 | 文件时间戳轮询 | `os.stat().st_mtime` 轮询 |
| 单实例 | 命名 Mutex | `fcntl.flock` 文件锁 |
| 界面 | WinForms | 可选：Tkinter / 纯命令行（先用 CLI） |

---

## 五、实现步骤

1. **协议验证**（半天）
   在 Mac 上用 `curl` 手动 POST 一次，确认能登录成功、能拿到 `msga` 响应。

2. **核心脚本**（1~2 天）
   移植 `campus-autologin.ps1` 的逻辑到 `autologin.py`：
   配置加载 → 位置判定 → 在线探测 → 登录 → 秒级重连循环。

3. **launchd 集成**（半天）
   写 `install.sh` 生成 plist 并 `launchctl load`，验证开机自启。

4. **WiFi 兜底**（半天）
   `networksetup -setairportnetwork en0 <SSID>` 尝试重连。

5. **打包分发**（1 天）
   `install.sh` 一键安装；后续可选 Swift .app + 签名。

---

## 六、已知挑战

| 挑战 | 说明 | 应对 |
|---|---|---|
| **系统 Python 缺失** | macOS 12+ 不再自带 python3，需 Command Line Tools | 安装脚本检测并提示 `xcode-select --install`；或用 Swift 重写 |
| **`airport` 命令已废弃** | macOS 14 移除了 `/System/.../airport` | 改用 `networksetup` 或 CoreWLAN API |
| **Gatekeeper / 公证** | 分发 .app 需要 Apple 开发者签名（$99/年） | 先走脚本分发（不需要签名），.app 后续再说 |
| **权限** | LaunchDaemon 需要 sudo；用户级 LaunchAgent 不需要但登录后才启动 | 提供两种安装模式（同 Windows 版） |
| **学校仅支持客户端** | 部分学校 Web 门户被禁 | 安装前检测门户可达性，不可达则明确提示"本校不支持" |
| **认证参数差异** | 不同学校 pid/calg 不同 | 沿用自动探测（抓门户页 + JS 正则） |

---

## 七、优先级建议

如果要在 macOS 上先跑起来，**建议只做 CLI + LaunchDaemon**，不做 GUI：

- 配置文件手填一次（或复制 Windows 版的 `config.json`）
- 界面用 `status.sh` 看日志
- 这样 2~3 天可以出一个可用版本

GUI（Tkinter 或 Swift）作为第二阶段，因为 macOS 用户对"填个 json 文件"的接受度通常高于 Windows 用户。

---

## 八、与 Windows 版的配置兼容

`config.json` 字段完全一致，可以直接把 Windows 上的配置拷到 Mac 上用（除了 `CampusWifiSsid` 需要对应 Mac 上的 WiFi 名）。

```json
{
  "PortalUrl": "http://172.26.3.3/0.htm",
  "Account": "你的学号",
  "Password": "你的密码",
  "PasswordMode": "md5",
  "AuthPid": "2",
  "Calg": "12345678",
  "CampusIpRegex": "^172\\.(1[6-9]|2[0-9]|3[01])\\.",
  "OnlineCheckSec": 0.2,
  "FastRetryGap": 0.3
}
```

---

## 九、下一步

- [ ] 在 Mac 上验证 Web 门户可登录（协议确认）
- [ ] 移植 `autologin.py` 核心循环
- [ ] 写 `install.sh` + launchd plist
- [ ] 实测断线重连耗时（目标 ≤1 秒）
- [ ] 补充 macOS 使用文档

有 Mac 设备可以测试的话，可以开始动手。
