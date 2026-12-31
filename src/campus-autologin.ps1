#Requires -Version 5.1
<#
  校园网无感上网助手 (Dr.COM 通用版)
  低开销 / 秒级抢占 / 离家静默 / 配置热重载 / 多探测目标 / WiFi兜底
  - 校园网内: 进桌面即连 + 秒级发现 + 被踢秒级抢回
  - 校园网外: 完全静默, 5分钟才醒一次, 不登录不刷日志
  - 全程无窗口无弹窗
  配置: 同目录 config.json (由 setup-wizard.bat 生成; 运行中修改自动热重载)
  日志: 同目录 campus-autologin.log
#>
param([switch]$Once, [switch]$ForceLogin, [switch]$Status)

$ErrorActionPreference = 'SilentlyContinue'
$ProgressPreference    = 'SilentlyContinue'
try{. (Join-Path $PSScriptRoot 'notification-helpers.ps1')}catch{}

# ---- 数据目录解析 ----
# 安全架构: 可执行脚本装在 %ProgramData%\CampusAutoLogin (ACL: 普通用户只读, 防提权),
# 而配置/日志/状态(用户需读写, SYSTEM 也需读写)留在 %LOCALAPPDATA%\CampusAutoLogin。
# SYSTEM 运行时的 $env:LOCALAPPDATA 指向 systemprofile, 因此由部署脚本写入 data-path.txt 指明真实数据目录。
# 无 data-path.txt(旧版/单目录部署) -> 数据与脚本同目录, 行为与旧版完全一致。
$Script:ScriptDir = $PSScriptRoot
$script:DataDir = $PSScriptRoot
try {
    $ptr = Join-Path $PSScriptRoot 'data-path.txt'
    if (Test-Path $ptr) {
        $p = (Get-Content $ptr -Raw -ErrorAction Stop).Trim()
        if ($p -and (Test-Path $p)) { $script:DataDir = $p }
    }
} catch { }
$Script:LogPath       = Join-Path $script:DataDir 'campus-autologin.log'
$Script:StatePath     = Join-Path $script:DataDir 'runtime-state.json'
$Script:PausePath     = Join-Path $script:DataDir 'pause.flag'   # 向导"暂停自动联网"开关文件(用户可写, 最长12小时)
$Script:LogMaxBytes   = 1048576
$cfgPath = Join-Path $script:DataDir 'config.json'
$script:cfg = $null
$script:cfgStamp = $null

# 密码解密: config.json 中密码以 'dpapi:' 前缀存储(LocalMachine 作用域, 绑定本机)
# 旧版明文密码无前缀, 原样返回(向后兼容); 解密失败(换了电脑/损坏)返回空 -> 提示重新输入
function ConvertFrom-StoredPassword([string]$raw) {
    if ([string]::IsNullOrEmpty($raw)) { return '' }
    if (-not $raw.StartsWith('dpapi:')) { return $raw }
    try {
        Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue
        $bytes = [Convert]::FromBase64String($raw.Substring(6))
        $dec = [System.Security.Cryptography.ProtectedData]::Unprotect($bytes, $null, [System.Security.Cryptography.DataProtectionScope]::LocalMachine)
        return [Text.Encoding]::UTF8.GetString($dec)
    } catch {
        Write-Log '[!] 密码无法解密(配置来自其他电脑或已损坏), 请在向导中重新输入密码'
        return ''
    }
}

function Write-Log {
    param([string]$Message)
    try {
        $ts   = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
        $line = "[$ts] $Message"
        if (Test-Path $Script:LogPath) {
            $item = Get-Item $Script:LogPath
            if ($item.Length -gt $Script:LogMaxBytes) {
                $backup = $Script:LogPath + '.old'
                if (Test-Path $backup) { Remove-Item $backup -Force }
                Move-Item $Script:LogPath $backup -Force
            }
        }
        Add-Content -Path $Script:LogPath -Value $line -Encoding UTF8
    } catch { }
}

# 取配置项: 键存在(含空值)用配置值, 否则用默认值
function Get-Cfg {
    param([string]$Key, $Default)
    if ($null -ne $script:cfg) {
        $p = $script:cfg.PSObject.Properties[$Key]
        if ($null -ne $p -and $null -ne $p.Value) { return $p.Value }
    }
    return $Default
}

# 加载配置。成功返回 $true; 文件缺失/格式错误返回 $false(保留原配置不覆盖)
function Import-Config {
    param([switch]$Initial)
    $stamp = $null
    if (Test-Path $cfgPath) {
        try { $stamp = (Get-Item $cfgPath -ErrorAction Stop).LastWriteTimeUtc.Ticks } catch { }
    }
    if ($null -eq $stamp) {
        if ($Initial -and $null -eq $script:cfg) { Write-Log '[X] 未找到 config.json, 使用内置默认配置' }
        return $false
    }
    $parsed = $null
    try { $parsed = (Get-Content -Path $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { }
    if ($null -eq $parsed) {
        Write-Log '[X] config.json 格式错误, 继续使用原配置'
        $script:cfgStamp = $stamp    # 避免每轮重复告警
        return $false
    }
    # 字段解析整体包裹: 先全部解析到临时表, 全部成功才原子提交。
    # 直接逐个赋值的话, 中途类型异常(如手改配置)会把半套新配置留在变量里造成新旧混用
    $prevCfg = $script:cfg; $prevStamp = $script:cfgStamp
    try {
        $script:cfg = $parsed

        $new = [ordered]@{}
        $new.PortalUrl      = [string](Get-Cfg 'PortalUrl' 'http://172.26.3.3/0.htm')
        $new.Username       = [string](Get-Cfg 'Account' '')
        $new.AccountSuffix  = [string](Get-Cfg 'AccountSuffix' '')   # 个别学校账号需后缀(如 ,0)
        $new.Password       = ConvertFrom-StoredPassword ([string](Get-Cfg 'Password' ''))
        $new.PasswordMode   = ([string](Get-Cfg 'PasswordMode' 'md5')).ToLowerInvariant()
        $new.AuthPid        = [string](Get-Cfg 'AuthPid' '2')
        $new.Calg           = [string](Get-Cfg 'Calg' '12345678')

        $new.CampusIpRegex  = [string](Get-Cfg 'CampusIpRegex' '')
        $new.CampusWifiSsid = [string](Get-Cfg 'CampusWifiSsid' '')  # 开机WiFi兜底重连用
        $hostsCfg = Get-Cfg 'ProbeHosts' $null
        if ($hostsCfg -is [array] -and $hostsCfg.Count -gt 0) {
            $new.ProbeHosts = @($hostsCfg | ForEach-Object { [string]$_ } | Where-Object { $_ })
        } else {
            $legacy = [string](Get-Cfg 'ProbeHost' '223.5.5.5')
            $new.ProbeHosts = @($legacy, '114.114.114.114') | Select-Object -Unique
        }
        $new.ProbePort      = [int](Get-Cfg 'ProbePort' 53)
        $new.ProbeTimeoutMs = [int](Get-Cfg 'ProbeTimeoutMs' 350)

        $new.LoginR1        = [string](Get-Cfg 'R1' '0')
        $new.LoginR2        = [string](Get-Cfg 'R2' '1')
        $new.LoginPara      = [string](Get-Cfg 'Para' '00')
        $new.LoginMK        = [string](Get-Cfg 'MKKey' '123456')

        $new.OnlineCheckSec = [double](Get-Cfg 'OnlineCheckSec' 0.2)
        $new.PosRefreshSec  = [int](Get-Cfg 'PosRefreshSec' 60)
        $new.AwaySleepSec   = [int](Get-Cfg 'AwaySleepSec' 300)
        $new.BootWaitSec    = [int](Get-Cfg 'BootWaitSec' 120)
        $new.MaxFastRetry   = [int](Get-Cfg 'MaxFastRetry' 8)
        $new.FastRetryGap   = [double](Get-Cfg 'FastRetryGap' 0.5)
        $new.BackoffBase    = [int](Get-Cfg 'BackoffBase' 10)
        $new.CredBackoffSec = [int](Get-Cfg 'CredBackoffSec' 300)  # 账号/密码错误时暂停秒数(防连续失败触发网关锁号)
        $new.BootWifiAlways = ((Get-Cfg 'BootWifiAlwaysConnect' $true) -in @($true, 'True', 'true', '1'))  # 开机是否总是重连校园WiFi(true=焊死, false=智能决策)
        $new.StartupNotify = ((Get-Cfg 'StartupNotify' $false) -in @($true,'True','true','1'))
        $new.BackoffMax     = [int](Get-Cfg 'BackoffMax' 60)

        # 门户内容指纹与离校容忍度
        $new.PortalFingerprint = [string](Get-Cfg 'PortalFingerprint' 'DDDDD|0MKKey|drcom|Drcom|Dr\.COM')
        $new.FPMissTolerance   = [int](Get-Cfg 'FPMissTolerance' 2)
        if ($new.FPMissTolerance -lt 1) { $new.FPMissTolerance = 1 }

        $new.PortalHost = '172.26.3.3'
        $new.PortalPort = 80
        try {
            $u = [Uri]$new.PortalUrl
            if ($u.Host) { $new.PortalHost = $u.Host }
            if (-not $u.IsDefaultPort -and $u.Port -gt 0) { $new.PortalPort = $u.Port }
        } catch { }

        # 全部字段解析成功, 原子提交到运行变量
        foreach ($p in $new.GetEnumerator()) {
            Set-Variable -Scope Script -Name $p.Key -Value $p.Value -Force
        }
        $script:cfgStamp = $stamp
    } catch {
        $script:cfg = $prevCfg; $script:cfgStamp = $prevStamp
        Write-Log "[X] 配置字段类型异常($($_.Exception.Message)), 继续使用原配置"
        return $false
    }
    return $true
}
# 首次加载前的兜底默认值: config.json 缺失或解析失败时保证所有变量有合法值
# (否则 $null 变量会绕过 "-ne ''" 判断闯进指纹分支, 误判在校并反复发送登录请求)
$Script:PortalUrl      = 'http://172.26.3.3/0.htm'
$Script:Username       = ''
$Script:StartupNotify = $false
$Script:AccountSuffix  = ''
$Script:Password       = ''
$Script:PasswordMode   = 'md5'
$Script:AuthPid        = '2'
$Script:Calg           = '12345678'
$Script:CampusIpRegex  = ''
$Script:CampusWifiSsid = ''
$Script:ProbeHosts     = @('223.5.5.5','114.114.114.114')   # 杨林实测: 223/114 均 8/8 稳定; 119.29.29.29 仅 2/8 已剔除
$Script:ProbePort      = 53
$Script:ProbeTimeoutMs = 350   # 实测 223/114 最大 56ms, 350ms 有 6 倍余量(原 500ms 偏保守)
$Script:LoginR1        = '0'
$Script:LoginR2        = '1'
$Script:LoginPara      = '00'
$Script:LoginMK        = '123456'
$Script:OnlineCheckSec = 0.2
$Script:PosRefreshSec  = 60
$Script:AwaySleepSec   = 300
$Script:BootWaitSec    = 120
$Script:MaxFastRetry   = 8
$Script:FastRetryGap   = 0.5
$Script:BackoffBase    = 10
$Script:CredBackoffSec = 300
$Script:BootWifiAlways = $true
$Script:BackoffMax     = 60
$Script:PortalFingerprint = 'DDDDD|0MKKey|drcom|Drcom|Dr\.COM'
$Script:FPMissTolerance   = 2
$Script:PortalHost = '172.26.3.3'
$Script:PortalPort = 80
Import-Config -Initial | Out-Null

# 配置是否变更(节流: 最多每秒检查一次, 高频巡检时不反复访问文件)
$script:lastCfgCheck = [datetime]::MinValue
function Test-ConfigChanged {
    if (((Get-Date) - $script:lastCfgCheck).TotalMilliseconds -lt 1000) { return $false }
    $script:lastCfgCheck = Get-Date
    if (-not (Test-Path $cfgPath)) { return $false }
    try { $stamp = (Get-Item $cfgPath -ErrorAction Stop).LastWriteTimeUtc.Ticks } catch { return $false }
    if ($null -eq $script:cfgStamp) { return $true }
    return ($stamp -ne $script:cfgStamp)
}

# 单实例
$createdNew = $false
$mutex = New-Object System.Threading.Mutex($true, 'CampusAutoLogin_SingleInstance', [ref]$createdNew)
if (-not $createdNew) {
    if ($Status) { 'RUNNING' } else { Write-Log '已有实例在运行，本次退出' }
    $mutex.Dispose(); exit 0
}
if ($Status) { 'STOPPED'; $mutex.Dispose(); exit 0 }

# 读取本机 IPv4 地址(纯 .NET, 约 9ms; 比 Get-NetIPAddress 的 300ms+ 快 30 倍)
function Get-LocalIPv4 {
    $out = @()
    try {
        foreach ($nic in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($nic.OperationalStatus -ne 'Up') { continue }
            if ($nic.NetworkInterfaceType -eq 'Loopback') { continue }
            try {
                foreach ($ua in $nic.GetIPProperties().UnicastAddresses) {
                    if ($ua.Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
                        $out += $ua.Address.IPAddressToString
                    }
                }
            } catch { }
        }
    } catch { }
    return $out
}

# 取已登录进桌面的交互用户名 (query user 优先; 环境无 query 时用 CIM 兜底)
function Get-ActiveUserName {
    try {
        foreach ($line in @(query user 2>&1)) {
            if ($line -match '^\s*>?(\S+)\s+\d+\s+\d+\s+\d+\s+(Active|活动)') { return $Matches[1] }
        }
    } catch { }
    try {
        $u = [string](Get-CimInstance Win32_ComputerSystem -ErrorAction Stop | Select-Object -ExpandProperty UserName)
        if ($u) { return $u.Split('\')[-1] }
    } catch { }
    return $null
}

# 是否有人已登录进桌面(用户名拿不到时用 explorer 进程存在性兜底)
function Test-UserDesktop {
    if (Get-ActiveUserName) { return $true }
    try { return (@(Get-Process explorer -ErrorAction SilentlyContinue).Count -gt 0) } catch { return $false }
}

# 账号/密码错误弹窗。返回 $true=提示已成功展示, $false=未能展示(调用方稍后重试)
# 关键: 计划任务以 SYSTEM 运行在 session 0, 直接 MessageBox 用户根本看不到。
#       若当前有交互登录用户, 用一次性交互计划任务(/IT)把弹窗投递到用户桌面(SYSTEM 创建任务无需密码);
#       投递失败或无人登录则退回直接 MessageBox(主程序被手动交互运行时可见), 再失败返回 $false。
# 连接状态提示(toast): 右下角缓慢升起, 10秒自动关, 点击可关
# 参数经 base64 编码避免引号转义; 通过一次性交互任务(/IT)投递到已登录用户桌面
# 连接状态提示(toast): 右下角缓慢升起, 10秒自动关, 点击可关
# 提示内容写入 JSON 请求文件, 启动命令为纯 ASCII — 彻底避开跨会话中文参数编码问题
function Show-ToastNotification([string]$title, [string]$msg, [string]$kind) {
    try {
        $ts = Join-Path $PSScriptRoot 'toast.ps1'
        if (-not (Test-Path $ts)) { return $false }
        $req = Join-Path $script:DataDir 'toast-request.json'   # 数据文件放数据目录(用户身份运行的 toast 需删除权限)
        @{ Title = $title; Message = $msg; Kind = $kind; DurationMs = 10000 } |
            ConvertTo-Json -Compress | Set-Content -Path $req -Encoding UTF8
        # 纯 ASCII 命令行: 路径无中文时直接传; 有中文则用短 8.3 路径
        $tsArg = $ts
        if ($ts -match '[^\x00-\x7F]') {
            $short = $ts
            try {
                $fso = New-Object -ComObject Scripting.FileSystemObject
                $short = $fso.GetFile($ts).ShortPath
            } catch { }
            $tsArg = $short
        }
        # 用 VBS 包装启动(真正无窗口): Win11 Windows Terminal 下 -WindowStyle Hidden 不可靠, 仍会弹黑框
        # WScript.Shell.Run(..., 0, False) = 隐藏窗口 + 不等待, 进程完全不可见
        $vbs = Join-Path $script:DataDir 'toast-launch.vbs'
        $vbsCmd = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "' + $tsArg + '" -RequestFile "' + $req + '"'
        $vbsBody = 'Set ws = CreateObject("WScript.Shell")' + "`r`n" + 'ws.Run "' + $vbsCmd.Replace('"', '""') + '", 0, False'
        [System.IO.File]::WriteAllText($vbs, $vbsBody, [System.Text.Encoding]::Unicode)
        $cmd = 'wscript.exe //B //Nologo "' + $vbs + '"'

        # 只投递到"已输入密码进入桌面"的 Active 会话
        $user = Get-ActiveUserName
        if ($user) {
            try {
                $runAt = (Get-Date).AddMinutes(1).ToString('HH:mm')
                $null = & schtasks.exe /Create /F /TN 'CampusAutoLogin_Toast' /SC ONCE /ST $runAt /RU $user /IT /TR "$cmd" 2>&1
                if ($LASTEXITCODE -eq 0) {
                    $null = & schtasks.exe /Run /TN 'CampusAutoLogin_Toast' 2>&1
                    Start-Sleep -Milliseconds 1500
                    $null = & schtasks.exe /Delete /F /TN 'CampusAutoLogin_Toast' 2>&1
                    Write-Log "[*] 已推送连接状态提示: $title"
                    return $true
                }
            } catch { }
        }
        # 兜底: 当前进程本身就在交互会话(非 SYSTEM)时直接弹
        try {
            if ([System.Diagnostics.Process]::GetCurrentProcess().SessionId -gt 0) {
                $psi = New-Object System.Diagnostics.ProcessStartInfo
                $psi.FileName = 'powershell.exe'
                $psi.Arguments = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $ts + '" -RequestFile "' + $req + '"'
                $psi.UseShellExecute = $false
                $psi.CreateNoWindow = $true
                [void][System.Diagnostics.Process]::Start($psi)
                Write-Log "[*] 已在当前交互会话推送提示: $title"
                return $true
            }
        } catch { }
        Write-Log "· 尚无用户登录进桌面, 提示延后: $title"
        return $false
    } catch { return $false }
}

function Flush-PendingToast {
    if ($null -eq $script:pendingToast) { return }
    if (-not (Test-UserDesktop)) { return }   # 还在登录界面/锁屏: 保留待发, 下次再试
    $pt = $script:pendingToast
    if (-not (Show-ToastNotification $pt.Title $pt.Msg $pt.Kind)) {
        # 推送失败(一次性任务创建受限等): 保留待发继续重试, 超过 20 次才放弃
        $script:pendingToastTries = [int]$script:pendingToastTries + 1
        if ($script:pendingToastTries -ge 20) {
            $script:pendingToast = $null
            Write-Log "[!] 状态提示多次推送失败, 放弃: $($pt.Title)"
        }
        return
    }
    $script:pendingToast = $null
    $script:pendingToastTries = 0
}

# 排队发送提示: 用户已进桌面则立即推; 未登录则挂起到登录后(Flush-PendingToast 负责重试)
function Queue-Toast([string]$title, [string]$msg, [string]$kind) {
    if (Show-ToastNotification $title $msg $kind) { return }
    $script:pendingToast = @{ Title = $title; Msg = $msg; Kind = $kind }
    Write-Log "[*] 提示待用户登录进桌面后推送: $title"
}

function Show-CredentialAlert([string]$msga) {
    # msga 经 base64 传递给弹窗进程, 避免任何引号转义问题
    $b64msg = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]$msga))
    if ([string]$msga -eq '未配置账号') {
        $b64txt = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("尚未配置上网账号，无法自动认证。`n`n请打开安装向导，填好账号密码后重新一键安装。"))
    } else {
        $b64txt = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("账号或密码错误，网关已拒绝认证。`n`n自动登录已暂停，避免账号被网关锁定。`n请重新打开本软件，核对账号密码后重新一键安装，安装后程序会自动用新配置重试。"))
    }
    $b64ttl = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('KMCC 登录失败'))
    $inner  = 'Add-Type -AssemblyName System.Windows.Forms; $m=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(@B64@)); $t=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(@TXT@)); [void][System.Windows.Forms.MessageBox]::Show($t+"`n`n网关提示: "+$m, [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(@TTL@)),0,48)'
    $cmd    = $inner.Replace('@B64@', "'$b64msg'").Replace('@TXT@', "'$b64txt'").Replace('@TTL@', "'$b64ttl'")
    $enc    = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))

    $user = $null
    try { $user = [string](Get-CimInstance Win32_ComputerSystem -ErrorAction Stop | Select-Object -ExpandProperty UserName) } catch { }
    if ($user) {
        try {
            $runAt = (Get-Date).AddMinutes(1).ToString('HH:mm')
            $vbs2 = Join-Path $script:DataDir 'credalert-launch.vbs'
            $vbsCmd2 = 'powershell.exe -NoProfile -WindowStyle Hidden -EncodedCommand ' + $enc
            $vbsBody2 = 'Set ws = CreateObject("WScript.Shell")' + "`r`n" + 'ws.Run "' + $vbsCmd2 + '", 0, False'
            [System.IO.File]::WriteAllText($vbs2, $vbsBody2, [System.Text.Encoding]::Unicode)
            $popup = 'wscript.exe //B //Nologo "' + $vbs2 + '"'
            $null = & schtasks.exe /Create /F /TN 'CampusAutoLogin_CredAlert' /SC ONCE /ST $runAt /RU $user /IT /TR "$popup" 2>&1
            if ($LASTEXITCODE -eq 0) {
                $null = & schtasks.exe /Run /TN 'CampusAutoLogin_CredAlert' 2>&1
                Start-Sleep -Seconds 2
                $null = & schtasks.exe /Delete /F /TN 'CampusAutoLogin_CredAlert' 2>&1
                Write-Log '[*] 已向交互会话投递账号/密码错误提示'
                return $true
            }
        } catch { }
    }
    try {
        Start-Process powershell -ArgumentList "-NoProfile -WindowStyle Hidden -EncodedCommand $enc" -WindowStyle Hidden
        Write-Log '[*] 已弹出账号/密码错误提示窗口(本会话)'
        return $true
    } catch {
        Write-Log "[!] 弹窗失败(后台任务无交互桌面?): $($_.Exception.Message)"
        return $false
    }
}

# 门户内容指纹校验: GET 登录页并匹配 Dr.COM 特征字段
# 场景: 海源等 192.168.x 校园网与家庭路由器网段重叠时, 仅凭 IP 无法区分在校/在家
# 家中即便有设备占用门户 IP, 也不会返回 Dr.COM 认证页内容 -> 指纹必不匹配
function Test-PortalFingerprint {
    try {
        $req = [System.Net.HttpWebRequest]::Create($Script:PortalUrl)
        $req.Method      = 'GET'
        $req.Timeout     = 2500
        $req.ReadWriteTimeout = 2500
        $req.Proxy       = $null
        $req.KeepAlive   = $false
        $resp = $req.GetResponse()
        $sr   = New-Object System.IO.StreamReader -ArgumentList $resp.GetResponseStream(),([System.Text.Encoding]::GetEncoding('GB18030'))
        $html = $sr.ReadToEnd()
        $sr.Close(); $resp.Close()
        if ($html -match $Script:PortalFingerprint) { return $true }
    } catch { }
    return $false
}

# 真正的校园网位置判定(轻量版)
# 逻辑: 网段正则 -> (配置了指纹时)内容二次确认, 连续失败 FPMissTolerance 次才改判离校
function Test-OnCampusNow {
    if ($Script:CampusIpRegex -ne '') {
        $ipMatch = $false
        foreach ($ip in (Get-LocalIPv4)) {
            if ($ip -match $Script:CampusIpRegex) { $ipMatch = $true; break }
        }
        if (-not $ipMatch) { return $false }
        if ($Script:PortalFingerprint -ne '') {
            if (Test-PortalFingerprint) {
                $script:fpMissStreak = 0
                return $true
            }
            # 指纹失败时用公网连通性区分两种场景:
            #   公网不通 -> 在校且掉线(门户页失败只是抽风), 必须保持在校去登录
            #   公网通   -> 同网段在家场景(家里路由器也给网), 才判离校
            if (-not (Test-FastOnline)) {
                $script:fpMissStreak = 0
                Write-Log '门户指纹校验失败且公网不通, 判定在校掉线, 走登录流程'
                return $true
            }
            $script:fpMissStreak++
            if ($script:fpMissStreak -lt $Script:FPMissTolerance) {
                Write-Log "门户指纹校验未通过($script:fpMissStreak/$($Script:FPMissTolerance)), 暂保持在校判定"
                return $true
            }
            Write-Log '门户指纹连续多次不匹配且公网可达, 判定已离开校园网(同网段但无Dr.COM认证页)'
            return $false
        }
        return $true
    }
    return (Test-PortalReachable)
}

# 轻量门户探测(TCP, 毫秒级)
function Test-PortalReachable {
    try {
        $tcp = New-Object System.Net.Sockets.TcpClient
        $iar = $tcp.BeginConnect($Script:PortalHost, $Script:PortalPort, $null, $null)
        $ok = $iar.AsyncWaitHandle.WaitOne($Script:ProbeTimeoutMs)
        $tcp.Close()
        return $ok
    } catch { return $false }
}

# 单目标 TCP 探测
function Test-TcpOnce([string]$hostName) {
    $tcp = $null
    try {
        $tcp = New-Object System.Net.Sockets.TcpClient
        $iar = $tcp.BeginConnect($hostName, $Script:ProbePort, $null, $null)
        $ok = $iar.AsyncWaitHandle.WaitOne($Script:ProbeTimeoutMs) -and $tcp.Connected
        return $ok
    } catch { return $false }
    finally { if ($tcp) { try { $tcp.Close() } catch { } } }
}

# 极轻量公网探测: 主目标优先(在线时 30ms 级), 主目标失败才并发探测其余(最坏只等一个超时)
function Test-FastOnline {
    $list = @($Script:ProbeHosts | Where-Object { $_ })
    if ($list.Count -eq 0) { return $false }
    if ($list.Count -eq 1) { return (Test-TcpOnce ([string]$list[0])) }

    # 全部目标并发探测(此前主目标串行优先: 主目标挂掉要白等 500ms 才测备目标, 最坏 1s 才判掉线)
    # 并发后最坏 500ms; 正常时同样毫秒级返回最快目标, 无副作用
    $jobs = @()
    foreach ($h in $list) {
        try {
            $c = New-Object System.Net.Sockets.TcpClient
            $ia = $c.BeginConnect([string]$h, $Script:ProbePort, $null, $null)
            $jobs += [pscustomobject]@{ Tcp = $c; Wait = $ia.AsyncWaitHandle }
        } catch { }
    }
    if ($jobs.Count -eq 0) { return $false }

    $ok = $false
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $pending = @($jobs)
    while ($pending.Count -gt 0) {
        $left = $Script:ProbeTimeoutMs - [int]$sw.ElapsedMilliseconds
        if ($left -le 0) { break }
        $waits = [System.Threading.WaitHandle[]]@($pending | ForEach-Object { $_.Wait })
        $idx = [System.Threading.WaitHandle]::WaitAny($waits, $left)
        if ($idx -lt 0) { break }
        $hit = $pending[$idx]
        try { if ($hit.Tcp.Connected) { $ok = $true; break } } catch { }
        $pending = @($pending | Where-Object { $_ -ne $hit })
    }
    foreach ($j in $jobs) { try { $j.Tcp.Close() } catch { } }
    return $ok
}

# 严格确认能上网(HTTP) - 仅登录后确认一次, 平时不跑
function Test-RealOnline {
    foreach ($u in @('https://www.baidu.com/robots.txt','http://www.baidu.com/robots.txt')) {
        try {
            $r = Invoke-WebRequest -Uri $u -TimeoutSec 3 -UseBasicParsing -MaximumRedirection 5
            $c = [string]$r.Content
            if ($c -match ('DDDDD|0MKKey|Dr\.COM|' + [regex]::Escape($Script:PortalHost))) { continue }
            return $true
        } catch { continue }
    }
    return $false
}

# 开机宽限期内: WiFi没自动连上时兜底重连校园WiFi
# 读取当前连接的 WiFi SSID(netsh 解析; 有线/无WiFi 返回空)
function Get-CurrentWifiSsid {
    try {
        $out = & netsh wlan show interfaces 2>$null
        if ($out) {
            $hit = $out | Select-String '^\s*SSID\s*:\s*(.+)$' | Select-Object -First 1
            if ($hit) { return $hit.Matches[0].Groups[1].Value.Trim() }
        }
    } catch { }
    return ''
}
# 运行状态持久化: 供下次开机做网络决策(关机前连的什么, 开机就尊重什么)
function Save-RuntimeState([string]$ssid) {
    try {
        $avg = 0
        if ($script:statGrabN -gt 0) { $avg = [int]($script:statGrabSum / $script:statGrabN) }
        @{
            LastWifiSsid = $ssid
            UpdatedAt    = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
            DropsToday   = [int]$script:statDrops
            AvgGrabMs    = $avg
            StatsDay     = (Get-Date -Format 'yyyy-MM-dd')
            StartupNotification = $script:startupEvent
        } | ConvertTo-Json -Compress | Set-Content -Path $Script:StatePath -Encoding UTF8
    } catch { }
}
function Get-LastWifiSsid {
    try {
        if (Test-Path $Script:StatePath) {
            return [string]((Get-Content $Script:StatePath -Raw -Encoding UTF8 | ConvertFrom-Json).LastWifiSsid)
        }
    } catch { }
    return ''
}

# 检测校园WiFi是否在扫描范围内(用于强制自动连接)
function Test-CampusWifiInRange {
    if (-not $Script:CampusWifiSsid) { return $false }
    try {
        $out = & netsh wlan show networks 2>$null | Out-String
        return ($out -match [regex]::Escape($Script:CampusWifiSsid))
    } catch { return $false }
}

function Try-ConnectCampusWifi {
    if (-not $Script:CampusWifiSsid) { return }
    try {
        & netsh wlan connect name="$($Script:CampusWifiSsid)" | Out-Null
        Write-Log "已尝试重连校园WiFi: $($Script:CampusWifiSsid)"
    } catch { }
}

# 提交密码: md5 变换模式(多数 Dr.COM) 或 明文模式
function Get-SubmitPassword {
    if ($Script:PasswordMode -eq 'plain') { return $Script:Password }
    $src = $Script:AuthPid + $Script:Password + $Script:Calg
    $md5 = [System.Security.Cryptography.MD5]::Create()
    try {
        $bytes = [System.Text.Encoding]::ASCII.GetBytes($src)
        $hash  = ([BitConverter]::ToString($md5.ComputeHash($bytes))).Replace('-', '').ToLowerInvariant()
    } finally { $md5.Dispose() }
    return $hash + $Script:Calg + $Script:AuthPid
}

# 提交登录; -Quick = 抢回模式(只验TCP, 跳过HTTP严格确认, 最快恢复)
function Invoke-CampusLogin([switch]$Quick) {
    $Script:LastStartupEvidence=''
    if (-not $Script:Username) {
        $Script:LastDenyKind = 'credential'
        $Script:LastMsga = '未配置账号'
        Write-Log '[X] 未配置账号, 请先运行 setup-wizard.bat 完成配置'
        return $false
    }
    $upass = Get-SubmitPassword
    $acct  = $Script:Username + $Script:AccountSuffix
    $body  = "DDDDD=$acct&upass=$upass&R1=$($Script:LoginR1)&R2=$($Script:LoginR2)&para=$($Script:LoginPara)&0MKKey=$($Script:LoginMK)&v6ip="
    try {
        # HttpWebRequest 直连: 比 Invoke-WebRequest 稳定快约 100~400ms, 可设超时/绕代理
        $req = [System.Net.HttpWebRequest]::Create($Script:PortalUrl)
        $req.Method = 'POST'
        $req.ContentType = 'application/x-www-form-urlencoded'
        $req.Referer = $Script:PortalUrl
        $req.UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)'
        # 抢回模式(Quick)门户响应通常 <100ms, 3s 足够; 缩短超时让极端情况抢回更快返回
        $loginTimeout = if ($Quick) { 3000 } else { 5000 }
        $req.Timeout = $loginTimeout
        $req.ReadWriteTimeout = $loginTimeout
        $req.Proxy = $null
        $req.KeepAlive = $false
        $bytes = [System.Text.Encoding]::ASCII.GetBytes($body)
        $req.ContentLength = $bytes.Length
        $st = $req.GetRequestStream()
        $st.Write($bytes, 0, $bytes.Length)
        $st.Close()
        $resp = $req.GetResponse()
        $sr = New-Object System.IO.StreamReader -ArgumentList $resp.GetResponseStream(),([System.Text.Encoding]::GetEncoding('GB18030'))
        $text = $sr.ReadToEnd()
        $responseUri=$resp.ResponseUri;$responseCode=[int]$resp.StatusCode
        $sr.Close(); $resp.Close()
        $msga = ''; $hasMsg=$false
        if ($text -match "msga='([^']*)'") { $msga = $Matches[1];$hasMsg=$true }
        if($Script:StartupNotify){
            # Same-origin successful response and explicit positive evidence only.
            try {
                $configured=[uri]$Script:PortalUrl
                $same=($responseCode -ge 200 -and $responseCode -lt 300 -and $responseUri.Host -ceq $configured.Host -and $responseUri.Port -eq $configured.Port -and $responseUri.Scheme -ceq $configured.Scheme)
                $title='';if($text -match '(?i)<title[^>]*>\s*([^<>]{1,80})\s*</title>'){$title=$Matches[1]}
                $Script:LastStartupEvidence=Get-CampusNoticeEvidence $same $hasMsg $msga $title
            }catch{}
        }
        # 网关返回 online 类提示(如 clientip online / ip already online) = 该 IP 已认证在线,
        # 不是失败。视作成功, 避免误判拒绝而反复重试。
        if ($msga -ne '' -and $msga -match 'online|已在线|already') {
            $Script:LastDenyKind = $null
            $Script:LastMsga = ''
            Write-Log "网关提示已在线($msga), 视为登录成功"
            return $true
        }
        if ($msga -ne '') {   # msga 非空即网关拒绝(纯中文提示如'用户或密码不对'不含英文关键字)
            # 失败分类: credential=账号/密码错误(确定性,重试无用且可能撞锁号)
            #           gateway=其他网关拒绝(如人数/时段/余额,视策略而定)
            if ($msga -match '密码|口令|password|用户名|用户不存在|账号|帐号|账户|id错误') {
                $Script:LastDenyKind = 'credential'
            } else {
                $Script:LastDenyKind = 'gateway'
            }
            $Script:LastMsga = $msga
            Write-Log "登录被网关拒绝[$($Script:LastDenyKind)] msga=$msga"
            return $false
        }
    } catch {
        # 超时可能是"网关已处理但响应慢": 先验 TCP, 通了即视为成功
        # (否则会误判失败并重复提交登录, 多余请求可能触发网关限流)
        if ($Quick -and (Test-FastOnline)) {
            $Script:LastDenyKind = $null
            $Script:LastMsga = ''
            Write-Log '登录响应超时但网络已连通, 视为登录成功'
            return $true
        }
        $Script:LastDenyKind = 'network'
        $Script:LastMsga = ''
        Write-Log "登录请求异常: $($_.Exception.Message)"
        return $false
    }
    # 网关已接受: 清除失败分类标记
    $Script:LastDenyKind = $null
    $Script:LastMsga = ''
    # 30ms 后立即确认联网
    Start-Sleep -Milliseconds 30
    if ($Quick) {
        # 抢回模式: 未认证时 TCP 不通, 验 TCP 已足够; 省掉 HTTP 确认的约 180ms
        for ($i = 0; $i -lt 4; $i++) {
            if (Test-FastOnline) { return $true }
            Start-Sleep -Milliseconds 80
        }
        return $false
    }
    # 完整模式(首次登录/强制登录): TCP 通后再做 HTTP 严格确认, 防门户劫持
    for ($i = 0; $i -lt 3; $i++) {
        if (Test-FastOnline) {
            if (Test-RealOnline) { return $true }
        }
        if ($i -lt 2) { Start-Sleep -Milliseconds 150 }
    }
    return $false
}

Write-Log '=== KMCC校园网无感连接 启动 (热重载/WiFi兜底) ==='

if ($ForceLogin) {
    Write-Log '强制登录模式'
    if (Invoke-CampusLogin) { Write-Log '强制登录成功' } else { Write-Log '强制登录失败' }
    $mutex.Dispose(); exit 0
}
if ($Once) {
    Write-Log '单次检测模式'
    $onCampus = Test-OnCampusNow
    Write-Log "位置判定: $(if($onCampus){'学校'}else{'校外/家里'})"
    if (Test-FastOnline -and Test-RealOnline) { Write-Log '当前已在线' }
    elseif ($onCampus) {
        Write-Log '在校且离线，尝试登录一次'
        if (Invoke-CampusLogin) { Write-Log '单次登录成功' } else { Write-Log '单次登录失败' }
    } else { Write-Log '校外，按静默策略不登录' }
    $mutex.Dispose(); exit 0
}

# 位置缓存
$onCampus = $null
$posCheckedAt = [datetime]::MinValue
function Refresh-Position {
    $script:onCampus = Test-OnCampusNow
    $script:posCheckedAt = Get-Date
}
Refresh-Position

$consecutiveFails = 0
$script:fpMissStreak = 0
# 掉线统计(今日): 掉线次数 / 抢回总耗时 / 抢回次数; 跨天自动归零
$script:statDay = (Get-Date).Date
$script:statDrops = 0
$script:statGrabSum = 0
$script:statGrabN = 0
$script:startupNoticeRecorded=$false
$script:startupEvent=$null
$script:bootStamp=try{Get-CampusBootStamp}catch{''}
$script:pendingToast = $null
$script:pendingToastTries = 0
$script:nextFlushToast = [datetime]::MinValue
# 守护启动瞬间是否已有用户登录(重载/重装场景): 有则不打扰, 不推开机连接提示
$script:sessionAtStart = Test-UserDesktop
$script:credAlerted = $false
$Script:LastDenyKind = $null
$Script:LastMsga = ''
$wasOnline = $null
$nextRealCheck = [datetime]::MinValue   # 下一次真实HTTP确认时间(防假在线)
$lastAway = $null
$gwMissStreak = 0
$nextWifiTry = [datetime]::MinValue
$bootGraceUntil = (Get-Date).AddSeconds($Script:BootWaitSec)
$nextWifiLog = [datetime]::MinValue
$script:respectedUserWifi = $false
$script:paused = $false
$script:nextPauseCheck = [datetime]::MinValue

while ($true) {
    try {
        # 配置热重载: 改完 config.json 立即生效, 不用重启任务
        if (Test-ConfigChanged) {
            if (Import-Config) {
                Write-Log '配置已更新, 热重载生效'
                $script:credAlerted = $false   # 用户改了配置, 允许重新提示
                if($script:startupEvent){$script:startupEvent=$null;Save-RuntimeState (Get-CurrentWifiSsid)}
                Refresh-Position
                $nextWifiTry = [datetime]::MinValue
            }
        }

        # WiFi 状态持久化 + 存活心跳: 每 60 秒写一次 runtime-state.json
        # (向导用"状态文件更新时间"判断守护是否活着, 无需管理员权限)
        if ((Get-Date) -ge $nextWifiLog) {
            $cur = Get-CurrentWifiSsid
            Save-RuntimeState $cur
            $nextWifiLog = (Get-Date).AddSeconds(60)
        }

        # 待发状态提示: 用户进入桌面后推送(每 5 秒检查一次)
        if ((Get-Date) -ge $script:nextFlushToast) {
            $script:nextFlushToast = (Get-Date).AddSeconds(5)
            Flush-PendingToast
        }

        # 暂停开关: 向导写入 pause.flag 后不登录不抢回; 12小时自动恢复(防学生忘记恢复导致断网)
        # 节流: 每2秒查一次标志文件, 不影响在线巡检节奏
        if ((Get-Date) -ge $script:nextPauseCheck) {
            $script:nextPauseCheck = (Get-Date).AddSeconds(2)
            if (Test-Path $Script:PausePath) {
                $pausedAt = $null
                try { $pausedAt = [datetime]((Get-Content $Script:PausePath -Raw -Encoding UTF8 | ConvertFrom-Json).PausedAt) } catch { }
                if ($null -ne $pausedAt -and ((Get-Date) - $pausedAt).TotalHours -lt 12) {
                    if (-not $script:paused) { Write-Log '[*] 自动联网已暂停(来自向导): 期间不登录不抢回, 12小时后自动恢复'; $script:paused = $true }
                } else {
                    Remove-Item $Script:PausePath -Force -ErrorAction SilentlyContinue
                    if ($script:paused) { Write-Log '[*] 暂停已超过12小时, 自动恢复自动联网'; $script:paused = $false }
                    else { Write-Log '[*] 检测到过期的暂停标志(超过12小时), 已自动恢复联网'; $script:paused = $false }
                }
            } elseif ($script:paused) {
                $script:paused = $false
                Write-Log '[*] 自动联网已恢复(来自向导): 数秒内回到看护状态'
            }
        }
        if ($script:paused) { if($script:startupEvent){$script:startupEvent=$null;Save-RuntimeState (Get-CurrentWifiSsid)};Start-Sleep -Seconds 2; continue }

        $inBootGrace = (Get-Date) -lt $bootGraceUntil

        # 位置刷新：开机宽限期内每轮都刷新(网卡可能正在连)；平时按缓存间隔或网关连续不通时刷新
        $needRefresh = $inBootGrace -or ((Get-Date) - $posCheckedAt).TotalSeconds -ge $Script:PosRefreshSec -or $gwMissStreak -ge 3
        if ($needRefresh) { Refresh-Position; $gwMissStreak = 0 }



        if ($lastAway -ne (-not $onCampus)) {
            if ($onCampus) { Write-Log '>> 检测到校园网: 秒级抢占模式' }
            else { Write-Log '<< 非校园网: 静默模式' }
            $lastAway = -not $onCampus
            $consecutiveFails = 0
            $wasOnline = $null
        }

        # 开机宽限期: 网卡刚就绪但IP还没匹配时, 门户可达也算在校(门户仅内网可达), 立即开始认证
        if (-not $onCampus -and $inBootGrace -and (Test-PortalReachable)) {
            $onCampus = $true
            $posCheckedAt = Get-Date
            Write-Log '开机: 门户可达, 立即开始认证'
        }

        if (-not $onCampus) {
            if($script:startupEvent){$script:startupEvent=$null;Save-RuntimeState (Get-CurrentWifiSsid)}
            if ($inBootGrace) {
                # 开机宽限期: 若校园WiFi没自动连上, 兜底主动连一次(每30秒最多一次)
                if ($Script:CampusWifiSsid -and (Get-Date) -ge $nextWifiTry) {
                    # 尊重上次使用的网络, 避免与 Windows 自动重连拉锯横跳:
                    #   关机前连的是校园WiFi -> 兜底重连校园WiFi
                    #   关机前连的是其他网络 -> 保留 Windows 正常决策
                    #   状态文件缺失(首次安装) -> 保守兜底
                    if ($Script:BootWifiAlways) {
                        # 用户勾选: 无论关机前连什么, 开机都重连校园WiFi(稳定优先)
                        Try-ConnectCampusWifi
                    } else {
                        # 智能决策: 关机前连的是校园WiFi才兜底; 连个人WiFi则尊重Windows, 连上校园网后照常自动登录
                        $last = Get-LastWifiSsid
                        if (-not (Test-Path $Script:StatePath) -or $last -eq $Script:CampusWifiSsid) {
                            Try-ConnectCampusWifi
                        } elseif (-not $script:respectedUserWifi) {
                            Write-Log "开机: 上次连接为 '$last'(非校园WiFi), 保留系统网络决策"
                            $script:respectedUserWifi = $true
                        }
                    }
                    $nextWifiTry = (Get-Date).AddSeconds(30)
                }
                Start-Sleep -Milliseconds 200
            } else {
                # 强制自动连接: 非在校时也定期扫描, 检测到校园WiFi在范围内就强制连接
                # (解决: 从外面回来/WiFi断了之后守护不再重连的问题)
                if ($Script:BootWifiAlways -and $Script:CampusWifiSsid -and (Get-Date) -ge $nextWifiTry) {
                    if (Test-CampusWifiInRange) {
                        Write-Log "检测到校园网WiFi '$($Script:CampusWifiSsid)' 在范围内, 强制自动连接"
                        Try-ConnectCampusWifi
                    }
                    $nextWifiTry = (Get-Date).AddSeconds(20)
                }
                Start-Sleep -Seconds ([Math]::Min($Script:AwaySleepSec, 20))
            }
            continue
        }

        if (Test-FastOnline) {
            # 定期真实确认(每60秒): 防"TCP通但HTTP被劫持/不可达"的假在线
            $realOk = $true
            if ((Get-Date) -ge $nextRealCheck) {
                $nextRealCheck = (Get-Date).AddSeconds(60)
                if (-not (Test-RealOnline)) {
                    Write-Log '探测通但HTTP不可达(疑似假在线/被劫持), 进入登录流程'
                    $realOk = $false
                }
            }
            if ($realOk) {
                if ($null -eq $wasOnline -or -not $wasOnline) { Write-Log '网络在线' }
                $wasOnline = $true
                $consecutiveFails = 0
                Start-Sleep -Milliseconds ([int]($Script:OnlineCheckSec * 1000))
                continue
            }
            # 假在线: 不 continue, 继续往下走掉线处理(门户探测 -> 登录)
        }

        # 首次公网探测失败: 先探门户(内网仅 10ms)。
        #   门户通 = 人在校内网但未认证(最强信号) -> 直接抢回, 省掉一次 350ms 公网重测
        #   门户不通 = 不在校 / 真断网 -> 再重测一次公网排除丢包抖动, 仍失败则等待
        if (-not (Test-PortalReachable)) {
            if (Test-FastOnline) {
                Start-Sleep -Milliseconds ([int]($Script:OnlineCheckSec * 1000))
                continue
            }
            $gwMissStreak++
            Start-Sleep -Seconds 3
            continue
        }

        if ($null -eq $wasOnline -or $wasOnline) {
            Write-Log '检测到断网/被踢，秒级抢回'
            $wasOnline = $false
        }
        $success = $false
        $swGrab = [System.Diagnostics.Stopwatch]::StartNew()
        for ($attempt = 1; $attempt -le $Script:MaxFastRetry -and -not $success; $attempt++) {
            Write-Log "抢回 $attempt/$($Script:MaxFastRetry)"
            $success = Invoke-CampusLogin -Quick
            # 账号/密码被网关明确拒绝时立即停止抢回: 重试无用且连发请求会触发网关锁号
            if (-not $success -and $Script:LastDenyKind -eq 'credential') { break }
            if (-not $success -and $attempt -lt $Script:MaxFastRetry) {
                # 网络类错误(连接失败, 常发生在网络刚就绪瞬间): 若网络已通立即重试(省 500ms),
                # 未通则按 FastRetryGap 等待
                if ($Script:LastDenyKind -eq 'network' -and (Test-FastOnline)) {
                    # 网络已就绪, 直接重试
                } else {
                    Start-Sleep -Milliseconds ([int]($Script:FastRetryGap * 1000))
                }
            }
        }
        if ($success) {
            $grabMs = [int]$swGrab.ElapsedMilliseconds
            Write-Log "抢回成功 (耗时 ${grabMs}ms)"
            if ((Get-Date).Date -ne $script:statDay) { $script:statDay = (Get-Date).Date; $script:statDrops = 0; $script:statGrabSum = 0; $script:statGrabN = 0 }
            $script:statDrops++
            $script:statGrabSum += $grabMs
            $script:statGrabN++
            $consecutiveFails = 0
            $wasOnline = $true
            # Startup success notice is evidence-only. The normal user-session notifier
            # independently verifies the matching campus adapter and HTTPS reachability.
            # Never deliver "success" from the legacy SYSTEM interactive-task path.
            if(-not $script:startupNoticeRecorded -and $Script:StartupNotify){
                try{
                    if(Test-CampusStartupCandidate $script:bootStamp $Script:LastStartupEvidence $true ([bool]$onCampus)){
                        $adapter=Get-CampusNoticeAdapter $Script:PortalUrl $Script:CampusWifiSsid
                        if($adapter){
                            $script:startupEvent=@{Boot=$script:bootStamp;At=[datetime]::UtcNow.ToString('o');Evidence=$Script:LastStartupEvidence;Adapter=$adapter.Adapter;Fingerprint=$adapter.Fingerprint}
                            $script:startupNoticeRecorded=$true
                            Save-RuntimeState (Get-CurrentWifiSsid)
                            Write-Log '[*] 已记录本次开机门户验证结果；用户会话仍需独立验证公网后才通知。'
                        }
                    }
                }catch{}
            }
        } else {
            if($script:startupEvent){$script:startupEvent=$null;Save-RuntimeState (Get-CurrentWifiSsid)}
            $consecutiveFails++
            if ($Script:LastDenyKind -eq 'credential') {
                # 账号/密码错误: 弹窗告知用户(弹不出则稍后重试), 之后长退避等待修正(防撞锁号)
                if (-not $script:credAlerted) {
                    Write-Log "[!] 账号或密码错误(msga=$($Script:LastMsga)), 自动登录暂停 ${Script:CredBackoffSec}s, 请在设置界面修正后保存"
                    if (Show-CredentialAlert $Script:LastMsga) { $script:credAlerted = $true }
                    # 同时排队状态提示(若弹窗因会话原因未送达, toast 是第二道提示; 未登录则等登录后推送)
                    Queue-Toast '账号或密码错误' "网关已拒绝认证，自动登录已暂停`n请打开软件核对账号密码后重新一键安装" 'err'
                } else {
                    Write-Log "账号或密码错误未修正, 继续等待 (第 $consecutiveFails 次)"
                }
                # 分段等待: 用户改完密码保存后立即生效, 不必等满整个退避期
                $waitUntil = (Get-Date).AddSeconds($Script:CredBackoffSec)
                while ((Get-Date) -lt $waitUntil) {
                    Start-Sleep -Seconds 1
                    if (Test-ConfigChanged) { break }   # 配置已更新 -> 立即用新密码重试
                }
            } else {
                # 网络波动/网关临时拒绝: 原退避策略
                $backoff = [Math]::Min($Script:BackoffBase * $consecutiveFails, $Script:BackoffMax)
                Write-Log "连续 $consecutiveFails 次抢回失败[$(if($Script:LastDenyKind){$Script:LastDenyKind}else{'网络'})](名额可能被占)，退避 ${backoff}s"
                # 连续失败 3 次以上: 推送一次连接异常提示(告知可能原因与操作)
                if ($consecutiveFails -eq 3) {
                    $hint = if ($Script:LastDenyKind -eq 'gateway') { '网关拒绝了登录（可能设备数已满或账号异常）' } else { '网络连接异常，请确认已连接校园网 WiFi 或网线' }
                    Queue-Toast '校园网连接失败' "$hint`n程序仍在自动重试，也可打开软件查看诊断" 'warn'
                }
                Start-Sleep -Seconds $backoff
            }
        }
    } catch {
        Write-Log "循环异常: $($_.Exception.Message)"
        # 异常退避: 防止持续异常导致每秒数百次空转刷日志(长时间运行稳定性)
        Start-Sleep -Seconds 2
    }
}

$mutex.Dispose()
