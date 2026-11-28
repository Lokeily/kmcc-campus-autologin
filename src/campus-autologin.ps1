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

$Script:LogPath       = Join-Path $PSScriptRoot 'campus-autologin.log'
$Script:LogMaxBytes   = 1048576
$cfgPath = Join-Path $PSScriptRoot 'config.json'
$script:cfg = $null
$script:cfgStamp = $null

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
    $script:cfg = $parsed
    $script:cfgStamp = $stamp

    $Script:PortalUrl     = [string](Get-Cfg 'PortalUrl' 'http://172.26.3.3/0.htm')
    $Script:Username      = [string](Get-Cfg 'Account' '')
    $Script:AccountSuffix = [string](Get-Cfg 'AccountSuffix' '')   # 个别学校账号需后缀(如 ,0)
    $Script:Password      = [string](Get-Cfg 'Password' '')
    $Script:PasswordMode  = ([string](Get-Cfg 'PasswordMode' 'md5')).ToLowerInvariant()
    $Script:AuthPid       = [string](Get-Cfg 'AuthPid' '2')
    $Script:Calg          = [string](Get-Cfg 'Calg' '12345678')

    $Script:CampusIpRegex = [string](Get-Cfg 'CampusIpRegex' '')
    $Script:CampusWifiSsid = [string](Get-Cfg 'CampusWifiSsid' '')  # 开机WiFi兜底重连用
    $hostsCfg = Get-Cfg 'ProbeHosts' $null
    if ($hostsCfg -is [array] -and $hostsCfg.Count -gt 0) {
        $Script:ProbeHosts = @($hostsCfg | ForEach-Object { [string]$_ } | Where-Object { $_ })
    } else {
        $legacy = [string](Get-Cfg 'ProbeHost' '223.5.5.5')
        $Script:ProbeHosts = @($legacy, '119.29.29.29', '114.114.114.114') | Select-Object -Unique
    }
    $Script:ProbePort     = [int](Get-Cfg 'ProbePort' 53)
    $Script:ProbeTimeoutMs= [int](Get-Cfg 'ProbeTimeoutMs' 500)

    $Script:LoginR1   = [string](Get-Cfg 'R1' '0')
    $Script:LoginR2   = [string](Get-Cfg 'R2' '1')
    $Script:LoginPara = [string](Get-Cfg 'Para' '00')
    $Script:LoginMK   = [string](Get-Cfg 'MKKey' '123456')

    $Script:OnlineCheckSec= [double](Get-Cfg 'OnlineCheckSec' 0.2)
    $Script:PosRefreshSec = [int](Get-Cfg 'PosRefreshSec' 60)
    $Script:AwaySleepSec  = [int](Get-Cfg 'AwaySleepSec' 300)
    $Script:BootWaitSec   = [int](Get-Cfg 'BootWaitSec' 120)
    $Script:MaxFastRetry  = [int](Get-Cfg 'MaxFastRetry' 8)
    $Script:FastRetryGap  = [double](Get-Cfg 'FastRetryGap' 0.5)
    $Script:BackoffBase   = [int](Get-Cfg 'BackoffBase' 10)
    $Script:BackoffMax    = [int](Get-Cfg 'BackoffMax' 60)

    $Script:PortalHost = '172.26.3.3'
    $Script:PortalPort = 80
    try {
        $u = [Uri]$Script:PortalUrl
        if ($u.Host) { $Script:PortalHost = $u.Host }
        if (-not $u.IsDefaultPort -and $u.Port -gt 0) { $Script:PortalPort = $u.Port }
    } catch { }
    return $true
}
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

# 真正的校园网位置判定(轻量版)
function Test-OnCampusNow {
    if ($Script:CampusIpRegex -ne '') {
        foreach ($ip in (Get-LocalIPv4)) {
            if ($ip -match $Script:CampusIpRegex) { return $true }
        }
        return $false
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
    if (Test-TcpOnce ([string]$list[0])) { return $true }
    if ($list.Count -eq 1) { return $false }

    $jobs = @()
    foreach ($h in ($list | Select-Object -Skip 1)) {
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
    if (-not $Script:Username) {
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
        $req.Timeout = 8000
        $req.ReadWriteTimeout = 8000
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
        $sr.Close(); $resp.Close()
        $msga = ''
        if ($text -match "msga='([^']*)'") { $msga = $Matches[1] }
        if ($msga -match 'error|fail|invalid|人数|限制|超') {
            Write-Log "登录被网关拒绝 msga=$msga"
            return $false
        }
    } catch {
        Write-Log "登录请求异常: $($_.Exception.Message)"
        return $false
    }
    # 网关已接受: 30ms 后立即确认联网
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

Write-Log '=== KMCC杨林校园网无感连接 启动 (热重载/WiFi兜底) ==='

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
$wasOnline = $null
$lastAway = $null
$gwMissStreak = 0
$nextWifiTry = [datetime]::MinValue
$bootGraceUntil = (Get-Date).AddSeconds($Script:BootWaitSec)

while ($true) {
    try {
        # 配置热重载: 改完 config.json 立即生效, 不用重启任务
        if (Test-ConfigChanged) {
            if (Import-Config) {
                Write-Log '配置已更新, 热重载生效'
                Refresh-Position
                $nextWifiTry = [datetime]::MinValue
            }
        }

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
            if ($inBootGrace) {
                # 开机宽限期: 若校园WiFi没自动连上, 兜底主动连一次(每30秒最多一次)
                if ($Script:CampusWifiSsid -and (Get-Date) -ge $nextWifiTry) {
                    Try-ConnectCampusWifi
                    $nextWifiTry = (Get-Date).AddSeconds(30)
                }
                Start-Sleep -Milliseconds 200
            } else {
                Start-Sleep -Seconds $Script:AwaySleepSec
            }
            continue
        }

        if (Test-FastOnline) {
            if ($null -eq $wasOnline -or -not $wasOnline) { Write-Log '网络在线' }
            $wasOnline = $true
            $consecutiveFails = 0
            Start-Sleep -Milliseconds ([int]($Script:OnlineCheckSec * 1000))
            continue
        }

        # 首次探测失败: 立即重测一次(不等待), 排除单次丢包抖动
        if (Test-FastOnline) {
            Start-Sleep -Milliseconds ([int]($Script:OnlineCheckSec * 1000))
            continue
        }

        if (-not (Test-PortalReachable)) {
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
            if (-not $success -and $attempt -lt $Script:MaxFastRetry) {
                Start-Sleep -Milliseconds ([int]($Script:FastRetryGap * 1000))
            }
        }
        if ($success) {
            Write-Log "抢回成功 (耗时 $([int]$swGrab.ElapsedMilliseconds)ms)"
            $consecutiveFails = 0
            $wasOnline = $true
        } else {
            $consecutiveFails++
            $backoff = [Math]::Min($Script:BackoffBase * $consecutiveFails, $Script:BackoffMax)
            Write-Log "连续 $consecutiveFails 次抢回失败(名额可能被占)，退避 ${backoff}s"
            Start-Sleep -Seconds $backoff
        }
    } catch {
        Write-Log "循环异常: $($_.Exception.Message)"
    }
}

$mutex.Dispose()
