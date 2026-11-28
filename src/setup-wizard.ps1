#Requires -Version 5.1
<#
  KMCC杨林校园网无感连接 - 极简配置向导 (命令行版)
  针对昆明城市学院杨林校区 (Dr.COM) 优化, 同服务商的其他校区亦可使用。
  只需输入账号和密码; 门户/WiFi/认证参数/网段 全部自动检测。
#>
$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'
try { $host.UI.RawUI.WindowTitle = 'KMCC杨林校园网无感连接' } catch { }

$dir         = $PSScriptRoot
$mainScript  = Join-Path $dir 'campus-autologin.ps1'
$setupScript = Join-Path $dir 'setup-task.ps1'
$cfgPath     = Join-Path $dir 'config.json'

function Show([string]$m) { Write-Host $m }
function Hr { Show ('-' * 56) }

# ================= 自动检测 =================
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

function Get-CurrentWifiSsid {
    try {
        $raw = netsh wlan show interfaces 2>&1 | Out-String
        $m = [regex]::Match($raw, '(?m)^\s*SSID\s*:\s*(.+?)\s*$')
        if ($m.Success) { return $m.Groups[1].Value.Trim() }
    } catch { }
    return ''
}

function Find-PortalUrl {
    if ($existing['PortalUrl']) { return $existing['PortalUrl'] }
    foreach ($u in @('http://www.baidu.com', 'http://connect.rom.miui.com/generate_204', 'http://1.1.1.1', 'http://www.qq.com')) {
        try {
            $req = [System.Net.HttpWebRequest]::Create($u)
            $req.AllowAutoRedirect = $false
            $req.Timeout = 2500
            $req.Proxy = $null
            $req.UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)'
            $resp = $null
            try { $resp = $req.GetResponse() } catch [System.Net.WebException] { $resp = $_.Exception.Response }
            if ($resp) {
                $loc = [string]$resp.Headers['Location']
                $resp.Close()
                if ($loc) {
                    try {
                        $lu = [Uri]$loc
                        if ($lu.Host) { return "http://$($lu.Host)/0.htm" }
                    } catch { }
                }
            }
        } catch { }
    }
    try {
        $gw = (Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
               Sort-Object RouteMetric | Select-Object -First 1).NextHop
        if ($gw -and $gw -ne '0.0.0.0') {
            $candidate = "http://$gw/0.htm"
            try {
                $wc2 = New-Object System.Net.WebClient
                $wc2.Proxy = $null
                $wc2.Headers.Add('User-Agent', 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)')
                $b2 = $wc2.DownloadData($candidate)
                $t2 = [System.Text.Encoding]::GetEncoding('GB18030').GetString($b2)
                if ($t2 -match 'DDDDD|0MKKey|Dr\.COM') { return $candidate }
            } catch { }
        }
    } catch { }
    return $null
}

function Detect-AuthParams([string]$portal) {
    $res = [pscustomobject]@{ Mode = 'md5'; Pid = '2'; Calg = '12345678'; Ok = $false }
    try {
        $wc = New-Object System.Net.WebClient
        $wc.Proxy = $null
        $wc.Headers.Add('User-Agent', 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)')
        $bytes = $wc.DownloadData($portal)
        $text = $null
        try { $text = (New-Object System.Text.UTF8Encoding -ArgumentList $false,$true).GetString($bytes) }
        catch { $text = [System.Text.Encoding]::GetEncoding('GB18030').GetString($bytes) }
        $all = $text
        $refs = [regex]::Matches($text, 'src\s*=\s*["'']([^"'']+\.js)["'']') |
                ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique -First 8
        foreach ($js in $refs) {
            try {
                $base = New-Object Uri -ArgumentList $portal
                $ju = (New-Object Uri -ArgumentList $base,$js).AbsoluteUri
                $jb = $wc.DownloadData($ju)
                $jt = $null
                try { $jt = (New-Object System.Text.UTF8Encoding -ArgumentList $false,$true).GetString($jb) }
                catch { $jt = [System.Text.Encoding]::GetEncoding('GB18030').GetString($jb) }
                $all += "`n" + $jt
            } catch { }
        }
        $isMd5 = ($all -match '(?i)md5|xproc')
        $pv = $null; $cv = $null
        if ($all -match '\bpid\s*=\s*["'']?([0-9A-Za-z]{1,10})["'']?') { $pv = $Matches[1] }
        if ($all -match '\bcalg\s*=\s*["'']?([0-9A-Za-z]{1,16})["'']?') { $cv = $Matches[1] }
        $res.Mode = if ($isMd5) { 'md5' } else { 'plain' }
        if ($pv) { $res.Pid = $pv }
        if ($cv) { $res.Calg = $cv }
        $res.Ok = $true
    } catch { }
    return $res
}

function Guess-CampusRegex([string]$ip) {
    if ($ip -match '^172\.(1[6-9]|2[0-9]|3[01])\.') { return '^172\.(1[6-9]|2[0-9]|3[01])\.' }
    if ($ip -match '^10\.') { return '^10\.' }
    if ($ip -match '^192\.168\.') { return '^192\.168\.' }
    if ($ip -match '^(\d{1,3}\.\d{1,3}\.\d{1,3})\.') { return '^' + ($Matches[1] -replace '\.', '\.') + '\.' }
    return ''
}

# ================= 主流程 =================
$existing = @{}
if (Test-Path $cfgPath) {
    try {
        $c = Get-Content $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($p in $c.PSObject.Properties) { $existing[$p.Name] = [string]$p.Value }
    } catch { }
}

Show ''
Show '============================================'
Show '   KMCC杨林校园网无感连接 - 一键配置'
Show '============================================'
Show '只需输入账号和密码，其余全部自动检测。'
Show ''
if (-not (Test-Path $mainScript)) { Show "[X] 找不到主程序: $mainScript"; Read-Host '回车退出' | Out-Null; exit 1 }

# 1. 门户地址
Show '[1/3] 正在检测门户地址 ...'
$portal = $null
if ($existing['PortalUrl']) { $portal = $existing['PortalUrl'] }
else { $portal = Find-PortalUrl }
if ($portal) {
    Show "  [OK] 已找到: $portal"
} else {
    Show '  [!] 未能自动找到门户地址'
    Show '      请打开浏览器，把连上校园网后弹出的认证页地址抄下来 (形如 http://172.26.3.3/0.htm)'
    while ($true) {
        $in = (Read-Host '  门户地址 (输入 q 退出)').Trim()
        if ($in -eq 'q') { exit 0 }
        if (-not $in) { Show '  不能为空'; continue }
        if ($in -notmatch '^https?://') { $in = 'http://' + $in }
        $portal = $in
        break
    }
}
Hr

# 2. 账号密码
Show '[2/3] 请输入账号和密码'
$acct = (Read-Host '  上网账号').Trim()
$sec = Read-Host '  上网密码' -AsSecureString
$pwd = [Runtime.InteropServices.Marshal]::PtrToStringAuto(
           [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
if (-not $acct -or -not $pwd) { Show '[X] 账号或密码为空，退出'; Read-Host '回车退出' | Out-Null; exit 1 }
Hr

# 3. 自动识别
Show '[3/3] 正在识别认证方式 / WiFi / 网段 ...'
$ap = Detect-AuthParams $portal
if ($ap.Ok) { Show "  [OK] 认证方式: $($ap.Mode) (pid=$($ap.Pid), calg=$($ap.Calg))" }
else { Show '  [!] 未读到认证参数，用默认 MD5 (登录失败会自动换方式)' }
$ssid = Get-CurrentWifiSsid
if ($ssid) { Show "  [OK] 校园WiFi: $ssid (开机自动重连)" } else { Show '  [-] 未检测到无线连接' }
$myIp = @(Get-LocalIPv4) | Select-Object -First 1
$ipRegex = Guess-CampusRegex $myIp
if ($ipRegex) { Show "  [OK] 校园网段: $ipRegex" } else { Show '  [-] 未取到IP，按门户可达判断' }
Hr

# 写配置
$cfg = [ordered]@{
    PortalUrl      = $portal
    Account        = $acct
    Password       = $pwd
    PasswordMode   = $ap.Mode
    AuthPid        = $ap.Pid
    Calg           = $ap.Calg
    AccountSuffix  = ''
    CampusWifiSsid = $ssid
    CampusIpRegex  = $ipRegex
    ProbeHosts     = @('223.5.5.5','114.114.114.114','119.29.29.29')
    ProbePort      = 53
    ProbeTimeoutMs = 500
    OnlineCheckSec = 0.2
    FastRetryGap   = 0.3
}
$cfg | ConvertTo-Json | Set-Content -Path $cfgPath -Encoding UTF8
Show "[OK] 配置已写入: $cfgPath"
Hr

# 安装
Show '安装开机自启:'
Show '  1 = 系统级开机任务 (推荐: 开机登录前就联网, 需管理员授权)'
Show '  2 = 用户级启动项 (无需管理员: 进桌面后联网)'
Show '  3 = 暂不安装'
$choice = (Read-Host '选择 (回车=1)').Trim()
if (-not $choice) { $choice = '1' }

if ($choice -eq '2') {
    $startupDir = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup'
    $vbsPath = Join-Path $startupDir 'CampusAutoLogin.vbs'
    $vbs = 'Set shell = CreateObject("Wscript.Shell")' + "`r`n" +
           'shell.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ""' +
           $mainScript + '""", 0, False'
    Set-Content -Path $vbsPath -Value $vbs -Encoding Default
    Show "[OK] 启动项已安装: $vbsPath"
} elseif ($choice -eq '3') {
    Show '[*] 已跳过安装。之后可双击 reload.bat 启用。'
} else {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    if ($pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $setupScript
    } else {
        try {
            Start-Process -FilePath 'powershell.exe' -Verb RunAs -ErrorAction Stop `
                -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -NoExit -File "' + $setupScript + '"')
            Show '[OK] 已弹出管理员授权窗口, 请点击"是"完成安装。'
        } catch {
            Show "[X] 提权失败: $($_.Exception.Message)"
            Show '    可重新运行选 2 (用户级启动项), 或右键 install-admin.bat 以管理员运行。'
        }
    }
}

Hr
Show '完成! 以后开机/掉线都会自动联网, 无需任何操作。'
Show ''
Show '                    —— KMCC杨林校园网无感连接  by @Lokeily'
Read-Host '按回车退出' | Out-Null
