# KMCC校园网无感连接 · Mac / Android 版本可行性评估报告

> 评估日期：2026-12-06
> 评估对象：现有 Windows 版 v1.1.5（PowerShell + WinForms，2441 行核心代码）
> 结论摘要：**两个平台技术上均可行，难度中等。Mac 版难度低于 Android 版，建议先做 Mac 再攻 Android。**

---

## 一、总体难度评级

| 平台 | 难度 | 工作量估算（单人） | 主要风险 |
|---|---|---|---|
| **macOS** | ⭐⭐⭐☆☆（中等） | 2~3 周 | 代码签名/公证（Apple 开发者账号 $99/年） |
| **Android** | ⭐⭐⭐⭐☆（中偏高） | 2~3 周 | 厂商后台杀进程、Doze 模式、保活适配 |
| iOS（未要求，仅提示） | ⭐⭐⭐⭐⭐（高） | 不建议 | 无后台常驻能力，架构性不可行 |

**关键判断：核心协议层 100% 可移植，平台差异集中在"守护进程 + UI + 自启"三块。**

---

## 二、现有代码可移植性拆解

### ✅ 可直接移植（约 60~70% 逻辑量）

| 模块 | 现有实现 | 移植方式 |
|---|---|---|
| Dr.COM 认证协议 | HTTP POST 表单 + `msga` 正则解析 | 任意语言重写，逻辑不变（Go/Swift/Kotlin 各 30~50 行） |
| 密码 MD5 变换 | `MD5(pid+密码+calg) + calg + pid` | 标准 MD5，全平台一致 |
| 认证参数自动探测 | 抓门户页 + JS 正则提取 `pid`/`calg` | 纯字符串处理，直接复用正则 |
| 密码错误分类 | `msga` 关键词匹配 | 直接复用 |
| 三层位置判定 | IP 网段 → 门户指纹 → 公网仲裁 | 逻辑可复用，网卡枚举 API 需替换 |
| 退避/重试策略 | 秒级抢回 + 指数退避 + 300s 防锁号 | 策略参数直接搬 |
| 门户自动探测 | 多候选地址并发探测 | 直接复用 |

### ⚠️ 必须按平台重写（约 30~40%）

| 模块 | Windows 实现 | macOS 替代 | Android 替代 |
|---|---|---|---|
| 守护进程 | SYSTEM 计划任务 + PowerShell 常驻 | launchd LaunchAgent | 前台服务 Foreground Service |
| 开机自启 | 计划任务 AtStartup | LaunchAgent RunAtLoad | BOOT_COMPLETED 广播 |
| WiFi SSID 读取 | `netsh wlan show interfaces` | CoreWLAN（需定位权限） | WifiManager（需定位权限） |
| 本机 IP 枚举 | .NET NetworkInterface | `getifaddrs` / NWPathMonitor | ConnectivityManager |
| UI | WinForms 自绘 | SwiftUI 菜单栏应用 | Kotlin + Compose / 通知栏 |
| 单实例锁 | Named Mutex | 文件锁 flock | 单例 Service 天然保证 |
| 静默启动 | VBS shim | 原生无此问题 | 无控制台概念 |

---

## 三、macOS 方案评估

### 推荐技术路线：**Go 核心 + SwiftUI 壳**（或纯 Swift）

**方案 A：纯 Swift（推荐原生体验）**
- 菜单栏常驻应用（NSStatusItem）+ 设置窗口（SwiftUI）
- 守护逻辑：launchd 托管的后台进程，或用 App 内 Timer（菜单栏应用常驻即可）
- 认证：URLSession POST
- WiFi 判定：CoreWLAN 读 SSID（macOS 14+ 需用户授权"定位服务"）
- 分发：`.dmg` + Apple 开发者签名公证（否则 Gatekeeper 拦截，用户需右键打开）
- **优点**：体验最好、最省电；**缺点**：Swift 学习/开发成本，需 $99/年开发者账号

**方案 B：Go 重写核心 + 轻量 UI**
- 核心逻辑（协议/判定/退避）用 Go 写一次，未来可同时服务 Windows/Mac/Linux
- Mac UI：Go + Wails（WebView）或独立 SwiftUI 前端
- 守护：launchd 跑 Go 二进制
- **优点**：核心逻辑一次编写三平台复用，长期维护成本最低；**缺点**：初期架构投入大

**难点清单**
1. **代码签名公证**：未签名应用首次打开被 Gatekeeper 拦（"无法验证开发者"），需引导用户右键打开或做公证（需开发者账号）
2. **WiFi SSID 权限**：macOS 14 Sonoma 起读取 SSID 需要定位权限，用户可能拒绝（可降级用 IP 判定，不影响主流程）
3. **电量优化**：macOS 对后台定时器有 App Nap 限制，0.1 秒巡检需用 `ProcessInfo.beginActivity` 或降频到 1~2 秒（笔记本续航优先）
4. **协议验证**：需在真实校园网环境验证 Mac 上的 POST 行为（理论上无差异，但 GB18030 解码需显式指定）

**工作量拆解**：协议核心 3~4 天 + 菜单栏 UI 4~5 天 + launchd/权限 2~3 天 + 打包公证 2~3 天 + 真机测试 3~5 天 ≈ **2~3 周**

---

## 四、Android 方案评估

### 推荐技术路线：**Kotlin + 前台服务（Foreground Service）**

**架构设计**
```
MainActivity（配置界面：账号/密码/校区）
   ↓
ForegroundService（常驻通知栏，守护核心）
   ├─ NetworkCallback 监听 WiFi 连接/断开
   ├─ 位置判定（IP 网段 / SSID / 门户可达）
   ├─ OkHttp 认证 POST（复用 Windows 版协议）
   └─ 断线重试（指数退避）
   ↓
BOOT_COMPLETED 广播 → 开机自动启动服务
```

**难点清单（这是 Android 比 Mac 难的核心原因）**

1. **后台存活**（最大挑战）
   - Android 8+ 后台服务限制 → 必须前台服务（常驻通知，用户可见）
   - Doze 模式 / 应用待机 → 需申请电池优化白名单（`REQUEST_IGNORE_BATTERY_OPTIMIZATIONS`）
   - **国产 ROM 杀后台**（小米/华为/OPPO/vivo）：需引导用户手动加白名单（自启动管理、省电策略），每家路径不同——这是 Android 生态的结构性问题
2. **WiFi 权限链**：Android 10+ 读 SSID 需要定位权限；Android 13+ 需 `NEARBY_WIFI_DEVICES` 权限
3. **Captive Portal 冲突**：Android 系统自带的"登录网络"检测可能和我们的认证打架，需要处理
4. **电量**：0.1 秒巡检在手机上不可接受（耗电），需调整为 2~5 秒巡检 + 网络事件驱动（NetworkCallback 比轮询更省电）
5. **保活策略必须透明**：前台服务通知栏常驻是"正道"，避免使用黑产保活手段（违反商店政策）

**优势**：Android 的 `NetworkCallback` 事件驱动模型比 Windows 轮询更适合"连上校园 WiFi 立即认证"的场景，理论上体验更顺滑。

**工作量拆解**：协议核心 2~3 天 + Service/网络监听 4~5 天 + UI（Compose）3~4 天 + 保活适配/各 ROM 测试 5~7 天 + 真机测试 3~5 天 ≈ **2.5~3.5 周**

**分发方式建议**：直接发 APK 侧载（同学之间传），**不上 Google Play**（避免隐私政策审核 + 校园网工具类应用审核风险）。需要引导用户"允许安装未知来源"。

---

## 五、风险清单（按严重度排序）

| # | 风险 | 影响平台 | 应对 |
|---|---|---|---|
| 1 | 国产 ROM 杀后台导致守护失效 | Android | 首次启动引导加白名单 + 前台服务通知常驻 + 状态自检（被杀后用户能看到） |
| 2 | Apple 开发者账号成本/公证流程 | macOS | 先做未签名版（引导右键打开），用户量起来后再公证 |
| 3 | 校园网协议在各校区存在差异 | 双平台 | 复用现有"自动探测门户+参数"逻辑，降低硬编码 |
| 4 | 手机耗电投诉 | Android | 事件驱动替代轮询；巡检间隔 2~5 秒；提供"仅充电时守护"选项 |
| 5 | 定位权限被拒导致 SSID 不可读 | 双平台 | 降级方案：仅用 IP 网段 + 门户可达判定（现有三层判定的前两层） |
| 6 | 维护三套代码成本 | 长期 | 建议 Go 共享核心（方案 B），协议/判定逻辑单点维护 |

---

## 六、推荐实施路线

### 阶段一：macOS（2~3 周）
1. 用 Swift 实现协议核心（复用现有正则/参数/退避策略）
2. 菜单栏 UI + launchd 守护
3. 真机在杨林/海源校区验证认证流程
4. 打 dmg 分发（先不公证，附打开指引）

### 阶段二：Android（2.5~3.5 周）
1. Kotlin 前台服务 + NetworkCallback 事件驱动
2. 复用协议核心 + 三层判定（SSID 不可用时降级）
3. 保活适配（电池白名单引导页）
4. 出 APK 侧载分发

### 阶段三（可选，长期）：Go 核心重构
- 把协议/判定/退避抽成 Go 库，三平台（含现有 Windows 版）共用
- 现有 Windows 版可保留 PowerShell UI，仅替换核心为 Go 二进制

---

## 七、成本汇总

| 项目 | 成本 |
|---|---|
| macOS 开发 | 2~3 周（含真机测试） |
| Android 开发 | 2.5~3.5 周 |
| Apple 开发者账号（公证用，可选） | $99/年 |
| Android 分发 | 免费（APK 侧载） |
| 长期维护 | 三套代码 ≈ 2~3 倍维护量；Go 共享核心可降至 1.5 倍 |

**一句话结论**：技术上没有不可逾越的障碍，核心协议是标准的 HTTP + MD5，移植风险主要在**平台的守护机制和权限体系**上。Mac 版先做（2~3 周可出可用版），Android 版紧随其后（主要精力花在保活适配上）。如果长期要做三平台，建议直接上 Go 共享核心架构。
