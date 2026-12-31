#Requires -Version 5.1
<#
  KMCC校园网无感连接 - 图形配置向导
  支持昆明城市学院多校区; 同 Dr.COM 服务商其他学校可切换校区或自动探测。
  支持高 DPI 清晰显示; 只需填账号密码, 其余自动检测。
#>
param([string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'CampusAutoLogin'), [string]$OfflineSmokeOutput = '')
$offlineSmoke = -not [string]::IsNullOrWhiteSpace($OfflineSmokeOutput)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'security-helpers.ps1')
. (Join-Path $PSScriptRoot 'client-helpers.ps1')
$bootLog = Join-Path $env:TEMP 'campus_ui_boot.txt'
try { "[$(Get-Date -Format 'HH:mm:ss')] 1-boot" | Set-Content $bootLog -Encoding UTF8 } catch { }
# 加载期崩溃陷阱: 任何致命错误都写入 boot 日志(行号+信息), 便于远程排障
trap {
    try { Add-Content -Path $bootLog -Value ('LOAD-ERROR line ' + $_.InvocationInfo.ScriptLineNumber + ': ' + $_.Exception.Message) } catch { }
    break
}

# ===== DPI 感知(必须在加载 WinForms 前调用, 否则高缩放屏幕位图拉伸会模糊) =====
try {
    Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;
public static class DpiAwareHelper {
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
}
'@ -ErrorAction Stop
    [void][DpiAwareHelper]::SetProcessDPIAware()
} catch { }

[void][System.Reflection.Assembly]::LoadWithPartialName('System.Windows.Forms')
[void][System.Reflection.Assembly]::LoadWithPartialName('System.Drawing')
[System.Windows.Forms.Application]::EnableVisualStyles()
. (Join-Path $PSScriptRoot 'client-glass.ps1')

$cfgPath = Join-Path $InstallDir 'config.json'
$pauseFlagPath = Join-Path $InstallDir 'pause.flag'
$daemonLogPath = Join-Path $InstallDir 'campus-autologin.log'
$AppVersion = 'v1.5.0'

# 布局使用可缩放尺寸，窄窗转为单栏并滚动，不再裁切控件。
$script:DPI = 1.0
try {
    $graphics=[System.Drawing.Graphics]::FromHwnd([IntPtr]::Zero)
    try{$script:DPI=[Math]::Max(1.0,[Math]::Min(3.0,$graphics.DpiX/96.0))}finally{$graphics.Dispose()}
} catch { }
try { Add-Content $bootLog '2-dpi-ok' } catch { }
function S([double]$v) { return [int][Math]::Round($v * $script:DPI) }
function FS([double]$v) { return [single]($v * 1.42 * $script:DPI) }

$existing = @{}
if (Test-Path $cfgPath) {
    try {
        $c = Get-Content $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($p in $c.PSObject.Properties) { $existing[$p.Name] = [string]$p.Value }
    } catch { }
}

# ===== 学校预设 =====
$presets = @(
    [pscustomobject]@{
        Name    = '昆明城市学院（杨林校区）'
        Portal  = 'http://172.26.3.3/0.htm'
        Wifi    = 'YNNUBS-WIFI'
        IpRegex = '^172\.(1[6-9]|2[0-9]|3[01])\.'
        Pid     = '2'
        Calg    = '12345678'
        Mode    = 'md5'
    },
    [pscustomobject]@{
        Name    = '昆明城市学院（海源校区）'
        Portal  = 'http://192.168.0.2/0.htm'
        Wifi    = ''
        IpRegex = '^192\.168\.0\.'
        Pid     = '2'
        Calg    = '12345678'
        Mode    = 'md5'
    }
)
# ================= 自动检测 =================
# 密码加解密(DPAPI LocalMachine: 绑定本机, 配置文件被拷走也无法解密)
function Unprotect-Pwd([string]$raw) {
    if ([string]::IsNullOrEmpty($raw)) { return '' }
    if (-not $raw.StartsWith('dpapi:')) { return $raw }   # 旧版明文
    try {
        Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue
        $bytes = [Convert]::FromBase64String($raw.Substring(6))
        $dec = [System.Security.Cryptography.ProtectedData]::Unprotect($bytes, $null, [System.Security.Cryptography.DataProtectionScope]::LocalMachine)
        return [Text.Encoding]::UTF8.GetString($dec)
    } catch { return '' }
}

function Get-LocalIPv4 {
    # 优先返回"有 IPv4 网关的网卡"的地址(真实出口), 排除虚拟网卡/未连接(169.254.*)干扰,
    # 否则装了 VMware/Hyper-V/WSL 的电脑第一个 IP 可能是虚拟适配器, 推导出错误的校园网段
    $out = @()
    $gw = @()
    try {
        foreach ($nic in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($nic.OperationalStatus -ne 'Up') { continue }
            if ($nic.NetworkInterfaceType -eq 'Loopback') { continue }
            try {
                $hasGw = $false
                foreach ($g in $nic.GetIPProperties().GatewayAddresses) {
                    if ($g.Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork -and $g.Address.IPAddressToString -ne '0.0.0.0') { $hasGw = $true; break }
                }
                foreach ($ua in $nic.GetIPProperties().UnicastAddresses) {
                    if ($ua.Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
                        $ip = $ua.Address.IPAddressToString
                        if ($ip -match '^169\.254\.') { continue }
                        $out += $ip
                        if ($hasGw) { $gw += $ip }
                    }
                }
            } catch { }
        }
    } catch { }
    if ($gw.Count -gt 0) { return $gw }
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
                    # 兼容相对路径重定向(如 Location: /0.htm)与绝对地址
                    try {
                        $base = [Uri]$u
                        $lu = New-Object Uri -ArgumentList $base, $loc
                        if ($lu.Host) { return "http://$($lu.Host)/0.htm" }
                    } catch {
                        try { $lu2 = [Uri]$loc; if ($lu2.Host) { return "http://$($lu2.Host)/0.htm" } } catch { }
                    }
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
                $wc2 = New-Object CampusTimedWebClient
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
        $wc = New-Object CampusTimedWebClient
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
    } catch { } finally { if($wc){$wc.Dispose()} }
    return $res
}

# 探测目标自动优选: 实测各候选 DNS 的 TCP:53 延迟, 选最快且 3/3 成功的两个
# 换学校/换网络环境时自动适配, 不再写死固定目标
function Select-BestProbeHosts {
    $candidates = @('223.5.5.5', '114.114.114.114', '8.8.8.8', '119.29.29.29', '9.9.9.9')
    $results = @()
    foreach ($h in $candidates) {
        $ok = 0; $sum = 0.0
        for ($i = 0; $i -lt 3; $i++) {
            try {
                $c = New-Object System.Net.Sockets.TcpClient
                $sw = [System.Diagnostics.Stopwatch]::StartNew()
                $iar = $c.BeginConnect($h, 53, $null, $null)
                if ($iar.AsyncWaitHandle.WaitOne(700) -and $c.Connected) { $ok++; $sum += $sw.Elapsed.TotalMilliseconds }
                $c.Close(); $sw.Stop()
            } catch { }
            Start-Sleep -Milliseconds 50
        }
        if ($ok -ge 3) { $results += [pscustomobject]@{ Host = $h; Avg = [int]($sum / 3) } }
    }
    $best = @($results | Sort-Object Avg | Select-Object -First 2)
    if ($best.Count -ge 2) {
        return @{ Hosts = @($best | ForEach-Object { $_.Host }); Detail = (($best | ForEach-Object { "$($_.Host)($($_.Avg)ms)" }) -join ', ') }
    }
    return @{ Hosts = @('223.5.5.5', '114.114.114.114'); Detail = '223.5.5.5, 114.114.114.114 (默认)' }
}


function Guess-CampusRegex([string]$ip) {
    if ($ip -match '^172\.(1[6-9]|2[0-9]|3[01])\.') { return '^172\.(1[6-9]|2[0-9]|3[01])\.' }
    if ($ip -match '^10\.') { return '^10\.' }
    if ($ip -match '^192\.168\.') { return '^192\.168\.' }
    if ($ip -match '^(\d{1,3}\.\d{1,3}\.\d{1,3})\.') { return '^' + ($Matches[1] -replace '\.', '\.') + '\.' }
    return ''
}

# ================= 调色板 =================
$C_BG      = [System.Drawing.Color]::FromArgb(235, 241, 249)
$C_TEXT    = [System.Drawing.Color]::FromArgb(19, 42, 70)
$C_MUTED   = [System.Drawing.Color]::FromArgb(110, 118, 134)
$C_LINE    = [System.Drawing.Color]::FromArgb(214, 220, 230)
$C_PRIMARY = [System.Drawing.Color]::FromArgb(0, 113, 227)
$C_PRIM_HO = [System.Drawing.Color]::FromArgb(0, 96, 178)
$C_PRIM_DN = [System.Drawing.Color]::FromArgb(0, 82, 156)
$C_LOG_BG  = [System.Drawing.Color]::FromArgb(22, 24, 29)
$C_OK      = [System.Drawing.Color]::FromArgb(86, 208, 138)
$C_WARN    = [System.Drawing.Color]::FromArgb(246, 186, 76)
$C_ERR     = [System.Drawing.Color]::FromArgb(246, 106, 106)
$C_INFO    = [System.Drawing.Color]::FromArgb(118, 178, 246)
$C_DIM     = [System.Drawing.Color]::FromArgb(92, 111, 135)
try { $FF_UI = New-Object System.Drawing.FontFamily -ArgumentList 'Microsoft YaHei' } catch { $FF_UI = [System.Drawing.FontFamily]::GenericSansSerif }
try { $FF_MONO = New-Object System.Drawing.FontFamily -ArgumentList 'Consolas' } catch { $FF_MONO = [System.Drawing.FontFamily]::GenericMonospace }

function Set-RoundRegion($ctrl, [int]$r) {
    if ($ctrl -is [CampusActionButton] -or $ctrl -is [CampusSignalSurface]) { $ctrl.Region=$null;return }
    if ($ctrl.Width -lt 2 -or $ctrl.Height -lt 2) { return }
    $r = [Math]::Max(2, [Math]::Min($r, [Math]::Min($ctrl.Width, $ctrl.Height)))
    $path = [System.Drawing.Drawing2D.GraphicsPath]::new()
    try {
        $w=$ctrl.Width; $h=$ctrl.Height
        $path.AddArc(0,0,$r,$r,180,90)
        $path.AddArc($w-$r,0,$r,$r,270,90)
        $path.AddArc($w-$r,$h-$r,$r,$r,0,90)
        $path.AddArc(0,$h-$r,$r,$r,90,90)
        $path.CloseFigure()
        $old = $ctrl.Region
        $ctrl.Region = [System.Drawing.Region]::new($path)
        if ($old) { $old.Dispose() }
    } finally { $path.Dispose() }
}
function New-UiLabel([string]$text, [double]$size=10, [bool]$bold=$false, $color=$C_TEXT) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text=$text; $l.AutoSize=$false; $l.ForeColor=$color
    $style = if ($bold) { [System.Drawing.FontStyle]::Bold } else { [System.Drawing.FontStyle]::Regular }
    $l.Font=[System.Drawing.Font]::new($FF_UI,(FS $size),$style,[System.Drawing.GraphicsUnit]::Pixel)
    $l.TextAlign='MiddleLeft'; $l.UseCompatibleTextRendering=$false
    return $l
}
function New-UiButton([string]$text, [bool]$primary=$false) {
    $b=New-Object CampusActionButton
    $b.Text=$text; $b.AccessibleName=$text; $b.FlatStyle='Flat'
    $b.FlatAppearance.BorderSize=0
    $b.Font=[System.Drawing.Font]::new($FF_UI,(FS 10),[System.Drawing.FontStyle]::Bold,[System.Drawing.GraphicsUnit]::Pixel)
    $b.BackColor=if ($primary) {$C_PRIMARY} else {[System.Drawing.Color]::FromArgb(232,241,253)}
    $b.ForeColor=if ($primary) {[System.Drawing.Color]::White} else {$C_PRIMARY}
    $b.Cursor='Hand'; $b.UseCompatibleTextRendering=$true
    return $b
}
$form = New-Object System.Windows.Forms.Form
$form.Text = 'KMCC 校园网 · 连接控制台'
try {
    $logoFile=Join-Path $PSScriptRoot 'brand.png'
    $logo=[System.Drawing.Image]::FromFile($logoFile)
    try{[CampusSignalSurface]::Brand=[System.Drawing.Bitmap]::new($logo)}finally{$logo.Dispose()}
    $form.Icon=[System.Drawing.Icon]::new((Join-Path $PSScriptRoot 'brand.ico'));$script:brandLoaded=$true
} catch { }
$form.StartPosition='CenterScreen'
$form.FormBorderStyle='Sizable'
$form.BackColor=$C_BG
$form.Font=[System.Drawing.Font]::new($FF_UI,(FS 10),[System.Drawing.FontStyle]::Regular,[System.Drawing.GraphicsUnit]::Pixel)
$form.AutoScaleMode='None'
$wa=[System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
$form.ClientSize=[System.Drawing.Size]::new([Math]::Min((S 1140),[Math]::Max(430,$wa.Width-30)),[Math]::Min((S 695),[Math]::Max(380,$wa.Height-64)))
$form.MinimumSize=[System.Drawing.Size]::new([Math]::Min((S 415),$wa.Width),[Math]::Min((S 380),$wa.Height-32))
$form.ShowInTaskbar=$true
try { Add-Content $bootLog '3-form-created' } catch { }
$W=(S 460)

$header=New-Object CampusSignalSurface
$header.Dock='None'; $header.Height=(S 92)
$header.BackColor=[System.Drawing.Color]::FromArgb(15,43,80)
$brand=New-UiLabel 'KMCC  校园网无感连接' 18 $true ([System.Drawing.Color]::White)
$brand.SetBounds((S 24),(S 8),(S 405),(S 42))
$brand.AccessibleName='KMCC 校园网无感连接'
$header.Controls.Add($brand)
$subtitle=New-UiLabel '连接控制台  /  昆明城市学院 · Windows' 10 $false ([System.Drawing.Color]::FromArgb(178,211,246))
$subtitle.SetBounds((S 26),(S 52),(S 405),(S 28))
$header.Controls.Add($subtitle)
$viewport=New-Object CampusViewport
$viewport.Dock='None'; $viewport.BackColor=$C_BG
$form.Controls.Add($viewport); $form.Controls.Add($header)
$canvas=New-Object System.Windows.Forms.Panel
$canvas.BackColor=$C_BG
$viewport.Bind($canvas)
$configCard=New-Object CampusSignalSurface
$configCard.BackColor=[System.Drawing.Color]::White
$statusCard=New-Object CampusSignalSurface
$statusCard.BackColor=[System.Drawing.Color]::White
$canvas.Controls.Add($configCard); $canvas.Controls.Add($statusCard)
$configTitle=New-UiLabel '账户与自动连接' 15 $true
$configSub=New-UiLabel '01  /  选择校区，填写自己的上网账号。' 10 $false $C_DIM
$configCard.Controls.Add($configTitle); $configCard.Controls.Add($configSub)
$script:fieldLabels=@{}
function New-Field([string]$caption, [int]$y, [string]$value, [bool]$isPwd, [bool]$showEye=$false) {
    $lbl=New-UiLabel $caption 10 $true $C_TEXT
    $lbl.SetBounds((S 20),$y,(S 300),(S 26)); $configCard.Controls.Add($lbl)
    $script:fieldLabels[$caption]=$lbl
    $wrap=New-Object System.Windows.Forms.Panel
    $wrap.SetBounds((S 20),($y+(S 26)),(S 360),(S 44))
    $wrap.BackColor=[System.Drawing.Color]::FromArgb(235,242,251)
    $right=if($showEye){64}else{12}
    $wrap.Padding=[System.Windows.Forms.Padding]::new((S 12),(S 10),(S $right),(S 6))
    $configCard.Controls.Add($wrap)
    $tb=New-Object System.Windows.Forms.TextBox
    $tb.Dock='Fill';$tb.BorderStyle='None';$tb.Text=$value
    $tb.MaxLength=512;$tb.AccessibleName=$caption
    $tb.Font=[System.Drawing.Font]::new($FF_UI,(FS 12),[System.Drawing.FontStyle]::Regular,[System.Drawing.GraphicsUnit]::Pixel)
    $tb.BackColor=$wrap.BackColor;$tb.ForeColor=$C_TEXT
    $tb.UseSystemPasswordChar=$isPwd
    $wrap.Controls.Add($tb); $tb.Tag=$wrap
    $tb.Add_Enter({if($script:airColors){$this.Parent.BackColor=$script:airColors.Line}})
    $tb.Add_Leave({if($script:airColors){$this.Parent.BackColor=$script:airColors.Tint}})
    if ($showEye) {
        $eye=New-UiButton '显示' $false
        $eye.SetBounds(($wrap.Width-(S 59)),(S 6),(S 52),(S 32))
        $eye.Anchor='Top, Right';$eye.AccessibleName='显示或隐藏密码';$eye.TabStop=$true
        $eye.Tag=$tb
        $eye.Add_Click({
            $field=$this.Tag; $field.UseSystemPasswordChar=-not $field.UseSystemPasswordChar
            $this.Text=if($field.UseSystemPasswordChar){'显示'}else{'隐藏'}
        })
        $wrap.Controls.Add($eye);$eye.BringToFront()
        $script:passwordToggle=$eye
    }
    return $tb
}
$tbUser=New-Field '上网账号' (S 164) $existing['Account'] $false $false
$pwdEcho=Unprotect-Pwd ([string]$existing['Password'])
$tbPwd=New-Field '上网密码' (S 244) $pwdEcho $true $true
$script:pwdUndecryptable=($existing.ContainsKey('Password') -and -not [string]::IsNullOrEmpty([string]$existing['Password']) -and [string]::IsNullOrEmpty($pwdEcho))

# ---- 主按钮 ----
$btnInstall = New-Object CampusActionButton
$btnInstall.Text = '保存并启用自动联网'
$campusWrapY = (S 264); $otherY = (S 460); $otherTipY = (S 506); $chkAlwaysY = (S 314); $chkTipY = (S 346)
# ---- 校区选择 ----
$lblCampus = New-Object System.Windows.Forms.Label
$lblCampus.Text = '校区'
$lblCampus.Left = (S 30); $lblCampus.Top = (S 236); $lblCampus.Width = (S 280); $lblCampus.Height = (S 30)
$lblCampus.TextAlign = 'MiddleLeft'
$lblCampus.Font = [System.Drawing.Font]::new($FF_UI, (FS 11), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
$lblCampus.UseCompatibleTextRendering = $true
$configCard.Controls.Add($lblCampus)

$cbCampus = New-Object System.Windows.Forms.ComboBox
$cbCampus.Left = (S 26); $cbCampus.Top = ($campusWrapY); $cbCampus.Width = ($W - (S 52)); $cbCampus.Height = (S 46)
$cbCampus.DropDownStyle = 'DropDownList'
$cbCampus.FlatStyle = 'Flat'
$cbCampus.BackColor = [System.Drawing.Color]::FromArgb(238, 242, 248)
$cbCampus.ForeColor = $C_TEXT
$cbCampus.Font = [System.Drawing.Font]::new($FF_UI, (FS 13), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
foreach ($p in $presets) { [void]$cbCampus.Items.Add($p.Name) }
[void]$cbCampus.Items.Add('其他学校（手动填门户地址）')
# 按已有配置回显校区: 防止重装时默认预设覆盖其他校区配置
$cbCampus.SelectedIndex = 0
if ($existing['PortalUrl']) {
    $matchIdx = -1
    for ($i = 0; $i -lt $presets.Count; $i++) {
        if ($presets[$i].Portal -eq $existing['PortalUrl']) { $matchIdx = $i; break }
    }
    if ($matchIdx -ge 0) { $cbCampus.SelectedIndex = $matchIdx }
    else {
        # 未收录的校区: 选其他并回填门户
        $cbCampus.SelectedIndex = 2
    }
}
$configCard.Controls.Add($cbCampus)

$tbOther = New-Object System.Windows.Forms.TextBox
$tbOther.Left = (S 26); $tbOther.Top = ($otherY); $tbOther.Width = ($W - (S 52)); $tbOther.Height = (S 40)
$tbOther.BorderStyle = 'FixedSingle'
$tbOther.Visible = $false
$tbOther.Font = [System.Drawing.Font]::new($FF_UI, (FS 11), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
$configCard.Controls.Add($tbOther)

$lblOtherTip = New-Object System.Windows.Forms.Label
$lblOtherTip.Text = '请填写并核对本校门户地址；不会沿用其他校区的地址。'
$lblOtherTip.Left = (S 30); $lblOtherTip.Top = ($otherTipY); $lblOtherTip.Width = (S 400); $lblOtherTip.Height = (S 22)
$lblOtherTip.Visible = $false
$lblOtherTip.ForeColor = $C_DIM
$lblOtherTip.Font = [System.Drawing.Font]::new($FF_UI, (FS 9), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
$lblOtherTip.UseCompatibleTextRendering = $true
$configCard.Controls.Add($lblOtherTip)

# ---- 开机WiFi策略: 让用户明确勾选与不勾选的效果 ----
$chkAlways = New-Object System.Windows.Forms.CheckBox
$chkAlways.Text = '发现校园网时主动自动连接'
$chkAlways.Left = (S 26); $chkAlways.Top = ($chkAlwaysY); $chkAlways.Width = ($W - (S 52)); $chkAlways.Height = (S 24)
$chkAlways.Checked = $true
$chkAlways.Font = [System.Drawing.Font]::new($FF_UI, (FS 11), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
$chkAlways.UseCompatibleTextRendering = $true
$chkAlways.ForeColor = $C_TEXT
$chkAlways.Cursor = 'Hand'
$configCard.Controls.Add($chkAlways)

$lblAlwaysTip = New-Object System.Windows.Forms.Label
$lblAlwaysTip.Text = "关闭此选项则尊重上次连接的网络，适合也使用个人热点或路由器的同学。自动认证仍按现有校园网规则工作。"
$lblAlwaysTip.Left = (S 30); $lblAlwaysTip.Top = ($chkTipY); $lblAlwaysTip.Width = ($W - (S 60)); $lblAlwaysTip.Height = (S 100)
$lblAlwaysTip.ForeColor = $C_DIM
$lblAlwaysTip.Font = [System.Drawing.Font]::new($FF_UI, (FS 9), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
$lblAlwaysTip.UseCompatibleTextRendering = $true
$configCard.Controls.Add($lblAlwaysTip)

# 回显: 已有配置中的开机策略
if ($existing.ContainsKey('BootWifiAlwaysConnect')) {
    # JSON 解析出来是布尔值, 用 -in 兼容 true/'True'/'true'/1
    $chkAlways.Checked = ($existing['BootWifiAlwaysConnect'] -in @($true, 'True', 'true', '1'))
}

# 初始回显: 若选中"其他", 同步输入框内容与可见性
if ($cbCampus.SelectedIndex -eq 2) {
    $tbOther.Text = [string]$existing['PortalUrl']
    $tbOther.Visible = $true
    $lblOtherTip.Visible = $true
}

# 控件尺寸在统一布局函数中处理，切换校区不会覆盖其他控件。
$cbCampus.Add_SelectedIndexChanged({
    if (-not $form.IsDisposed) { Fit-Window }
})

$btnInstall.Left = (S 26); $btnInstall.Top = (S 454); $btnInstall.Width = ($W - (S 52)); $btnInstall.Height = (S 48)

$progress = New-Object System.Windows.Forms.ProgressBar
$progress.Style = 'Blocks'
$progress.Value = 0
$progress.Left = (S 26); $progress.Top = (S 512); $progress.Width = ($W - (S 52)); $progress.Height = (S 8)
$progress.Visible = $false
$configCard.Controls.Add($progress)

# 步骤化进度: 每个安装阶段推进百分比, 当前步骤写在安装按钮上, 让用户看得见装到哪一步
function Set-Step([int]$pct, [string]$stepText) {
    if ($form.IsDisposed) { return }
    try {
        $script:stepPct = [Math]::Min([Math]::Max(0, $pct), 100)
        $script:progTarget = $script:stepPct   # 由 progTimer 平滑爬升
        if ($stepText) { $btnInstall.Text = $stepText; Set-OperationFeedback $stepText }
    } catch { }
}
# 进度条平滑驱动
$script:progTarget = 0
$script:progTimer = New-Object System.Windows.Forms.Timer
$script:progTimer.Interval = 16
$script:progTimer.Add_Tick({
    try {
        if ($progress.Value -lt $script:progTarget) {
            $progress.Value = [Math]::Min($script:progTarget, $progress.Value + 1)
        } elseif ($progress.Value -gt $script:progTarget) {
            $progress.Value = [Math]::Max($script:progTarget, $progress.Value - 3)
        }
    } catch { }
})

function Start-Progress {
    if ($form.IsDisposed) { return }
    $script:stepPct = 5
    $script:progTarget=5
    $script:progTimer.Start()
    $progress.Value = 5
    $progress.Visible = $true
    $btnInstall.Text = '准备安装...'
    $btnInstall.Enabled = $false
    # 安装期间锁定输入, 防止中途切换校区/改配置造成界面与实际配置不一致
    foreach ($c in @($tbUser, $tbPwd, $cbCampus, $chkAlways, $tbOther, $chipDaemon, $chipNet, $btnPause, $btnUninstall, $btnRefresh, $btnCopy, $btnExport, $script:passwordToggle)) { try { $c.Enabled = $false } catch { } }
}
function Stop-Progress  {
    if ($form.IsDisposed) { return }
    try { $script:progTarget = 0; $script:progTimer.Stop() } catch { }
    $script:stepPct = 0
    $progress.Value = 0
    $progress.Visible = $false
    $btnInstall.Text = '保存并启用自动联网'
    $btnInstall.BackColor=$C_PRIMARY
    $btnInstall.Enabled = $true
    if($script:airColors){Set-AirStyleButton $btnInstall $script:airColors.Accent $script:airColors.OnAccent}
    foreach ($c in @($tbUser, $tbPwd, $cbCampus, $chkAlways, $tbOther, $chipDaemon, $chipNet, $btnPause, $btnUninstall, $btnRefresh, $btnCopy, $btnExport, $script:passwordToggle)) { try { $c.Enabled = $true } catch { } }
}
$btnInstall.FlatStyle = 'Flat'
$btnInstall.FlatAppearance.BorderSize = 0
$btnInstall.FlatAppearance.MouseOverBackColor = $C_PRIM_HO
$btnInstall.FlatAppearance.MouseDownBackColor = $C_PRIM_DN
$btnInstall.BackColor = $C_PRIMARY
$btnInstall.ForeColor = [System.Drawing.Color]::White
$btnInstall.Font = [System.Drawing.Font]::new($FF_UI, (FS 13), [System.Drawing.FontStyle]::Bold, [System.Drawing.GraphicsUnit]::Pixel)
$btnInstall.UseCompatibleTextRendering = $true
$btnInstall.Cursor = 'Hand'
Set-RoundRegion $btnInstall (S 10)
$configCard.Controls.Add($btnInstall)
# 回车键 = 一键安装(填完账号密码直接回车即可), 按钮禁用时 Enter 自动失效
$form.AcceptButton = $null

# ---- 状态胶囊行 (守护 / 网络 / 暂停 / 卸载): Apple 风格极简胶囊, 每20秒自动刷新, 点击弹出详情 ----
$cGreenFg  = [System.Drawing.Color]::FromArgb(24, 128, 76)
$cGreenBg  = [System.Drawing.Color]::FromArgb(232, 246, 238)
$cOrangeFg = [System.Drawing.Color]::FromArgb(158, 96, 8)
$cOrangeBg = [System.Drawing.Color]::FromArgb(255, 244, 224)
$cRedFg    = [System.Drawing.Color]::FromArgb(196, 62, 48)
$cRedBg    = [System.Drawing.Color]::FromArgb(255, 236, 233)
$cGrayFg   = [System.Drawing.Color]::FromArgb(110, 110, 115)
$cGrayBg   = [System.Drawing.Color]::FromArgb(240, 240, 244)
$cBlueFg   = [System.Drawing.Color]::FromArgb(0, 113, 227)
$cBlueBg   = [System.Drawing.Color]::FromArgb(230, 240, 253)

# 胶囊容器: 浅灰圆角大框, 整体居中于窗口, 2×2 网格固定尺寸(确定性布局, 无 AutoSize 竞态)
$chipPanel = New-Object System.Windows.Forms.Panel
$chipPanel.BackColor = [System.Drawing.Color]::FromArgb(243, 243, 246)
$chipPanel.Left = (S 26); $chipPanel.Top = (S 524)
$chipPanel.Width = (S 334); $chipPanel.Height = (S 86)
$statusCard.Controls.Add($chipPanel)
try { Set-RoundRegion $chipPanel (S 16) } catch { }

function New-Chip([string]$text, [System.Drawing.Color]$fg, [System.Drawing.Color]$bg, [int]$ix) {
    $c = New-Object CampusActionButton
    $c.Text = $text
    $c.FlatStyle = 'Flat'
    $c.FlatAppearance.BorderSize = 0
    $c.FlatAppearance.MouseOverBackColor = $bg   # 悬停不变色, 安静优雅
    $c.BackColor = $bg
    $c.ForeColor = $fg
    $c.Font = [System.Drawing.Font]::new($FF_UI, (FS 10), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
    $c.UseCompatibleTextRendering = $true
    $c.TextAlign = 'MiddleCenter'
    $c.Size = New-Object System.Drawing.Size -ArgumentList ((S 150), (S 30))
    $c.Cursor = 'Hand'
    # 2×2 网格坐标在创建时写死(尺寸固定, 无时序依赖)
    $col = $ix % 2; $row = [Math]::Floor($ix / 2)
    $c.Left = $(if ($col -eq 0) { (S 12) } else { (S 172) })
    $c.Top = $(if ($row -eq 0) { (S 8) } else { (S 48) })
    $chipPanel.Controls.Add($c)
    Set-RoundRegion $c ([int]($c.Height / 2))
    return $c
}
$chipDaemon = New-Chip '守护 检测中…' $cGrayFg $cGrayBg 0
$chipNet    = New-Chip '网络 检测中…' $cGrayFg $cGrayBg 1
$btnPause   = New-Chip '暂停联网' $cBlueFg $cBlueBg 2
$btnUninstall = New-Chip '一键卸载' $cRedFg $cRedBg 3
# 胶囊容器布局由 Show 后的 Update-Chips → Reposition-Chips 完成(函数定义在下方, 此处不可提前调用)

# 心跳判活: runtime-state.json 由守护每 60 秒写一次, 7 分钟内有更新 = 守护活着 (免管理员, 绝对可靠)
function Test-DaemonAlive {
    try {
        $sp = Join-Path $InstallDir 'runtime-state.json'
        if (-not (Test-Path $sp)) { return $false }
        $j = Get-Content $sp -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $j.UpdatedAt) { return $false }
        $age=((Get-Date) - [datetime]$j.UpdatedAt).TotalMinutes
        return ($age -ge 0 -and $age -lt 7)
    } catch { return $false }
}

function Get-DaemonStatus {
    $d = @{ Paused = (Test-Path $pauseFlagPath); Alive = (Test-DaemonAlive); Heartbeat = ''; TaskKnown = $false; TaskState = ''; LastRun = ''; LastResult = ''; LastTag = '' }
    try {
        $sp = Join-Path $InstallDir 'runtime-state.json'
        if (Test-Path $sp) {
            $j = Get-Content $sp -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($j.UpdatedAt) {
                $min = [int]((Get-Date) - [datetime]$j.UpdatedAt).TotalMinutes
                $d.Heartbeat = $(if ($min -le 0) { '刚刚' } else { "$min 分钟前" })
            }
        }
    } catch { }
    try {
        $q = @(& schtasks.exe /Query /FO CSV /TN 'CampusAutoLogin' 2>$null)
        if ($LASTEXITCODE -eq 0 -and $q.Count -ge 2) {
            $d.TaskKnown = $true
            try {
                $row = ($q | ConvertFrom-Csv)[0]
                $d.TaskState = [string]($row.PSObject.Properties | Select-Object -Index 3).Value
            } catch { }
        }
    } catch { }
    try {
        $info = Get-ScheduledTaskInfo -TaskName 'CampusAutoLogin' -ErrorAction Stop
        if ($info.LastRunTime -and $info.LastRunTime.Year -gt 2000) { $d.LastRun = $info.LastRunTime.ToString('MM-dd HH:mm') }
        $d.LastResult = [string][int]$info.LastTaskResult
        $r = [int]$info.LastTaskResult
        $d.LastTag = $(if ($r -eq 0) { '(正常)' } elseif ($r -eq 267009) { '(运行中)' } else { '' })
    } catch { }
    return $d
}

function Test-NetQuick {
    try {
        $t = New-Object System.Net.Sockets.TcpClient
        $i = $t.BeginConnect('223.5.5.5', 53, $null, $null)
        $ok = $i.AsyncWaitHandle.WaitOne(450) -and $t.Connected
        $t.Close()
        return $ok
    } catch { return $false }
}

function Test-PortalQuick([string]$SelectedPortal) {
    try {
        if(-not $SelectedPortal){return $null}
        $u=[Uri]$SelectedPortal
        $t = New-Object System.Net.Sockets.TcpClient
        $i = $t.BeginConnect($u.Host, $u.Port, $null, $null)
        $ok = $i.AsyncWaitHandle.WaitOne(450) -and $t.Connected
        $t.Close()
        return $ok
    } catch { return $null }
}

# 网络探测缓存 (供详情弹窗复用, 避免重复探测)
$script:lastNetOk = $null
$script:lastPortalOk = $null

function Set-Chip([System.Windows.Forms.Button]$c, [string]$text, [System.Drawing.Color]$fg, [System.Drawing.Color]$bg) {
    $c.Text = $text
    $c.Tag=if($fg -eq $cGreenFg){'Success'}elseif($fg -eq $cOrangeFg){'Caution'}elseif($fg -eq $cRedFg){'Danger'}else{'Text'}
    Paint-ConnectionChip $c
    Set-RoundRegion $c ([int]($c.Height / 2))
}

function Paint-ConnectionChip($c){
    if(-not $script:airColors){return}
    $p=$script:airColors
    $ink=if($c.Tag -and $p.ContainsKey([string]$c.Tag)){$p[[string]$c.Tag]}else{$p.Text}
    $c.Glyph='Dot';$c.Leading=$true;Set-AirStyleButton $c $p.Tint $ink
}
$script:networkLabel = if ($offlineSmoke) {'离线预览'} else {'尚未检测'}
$script:networkChecked = ''
$script:probeWorker=$null
$script:probeHandle=$null
$script:probePollTimer=New-Object System.Windows.Forms.Timer
$script:probePollTimer.Interval=100
$script:probePollTimer.Add_Tick({
    if (-not $script:probeHandle -or -not $script:probeHandle.IsCompleted) { return }
    $script:probePollTimer.Stop()
    try {
        $result=@($script:probeWorker.EndInvoke($script:probeHandle)) | Select-Object -Last 1
        if ($result -and -not $form.IsDisposed -and $btnInstall.Enabled) {
            $script:networkLabel=[string]$result.Label
            $script:networkChecked=[string]$result.CheckedAt
            $script:lastNetOk=$result.Net
            $script:lastPortalOk=$result.Portal
            if ($result.Net) { Set-Chip $chipNet '公网探测可达' $cGreenFg $cGreenBg }
            elseif ($result.Portal -eq $true) { Set-Chip $chipNet '门户可达' $cOrangeFg $cOrangeBg }
            elseif ($result.Portal -eq $false) { Set-Chip $chipNet '探测未通过' $cRedFg $cRedBg }
            else { Set-Chip $chipNet '网络待确认' $cGrayFg $cGrayBg }
            $statusNote.Text="$script:networkLabel  ·  $script:networkChecked 更新"
        }
    } catch {
        if (-not $form.IsDisposed) { $statusNote.Text='未能完成探测，可点击刷新重试。' }
    } finally {
        if ($script:probeWorker) { $script:probeWorker.Dispose() }
        $script:probeWorker=$null;$script:probeHandle=$null
    }
})
function Update-PauseButton($m=$null) {
    if ($form.IsDisposed) { return }
    if(-not $m){$m=Get-CampusLocalMetrics $InstallDir}
    $btnUninstall.Enabled=[bool]($m.Alive -or $m.Configured)
    $btnPause.Enabled=[bool]($m.Paused -or $m.Alive -or $m.Configured)
    $btnPause.AccessibleDescription=if($btnPause.Enabled){'暂停或恢复已配置的守护'}else{'配置并启用后可用'}
    $btnPause.Text=if(-not $btnPause.Enabled){'启用后可暂停'}elseif($m.Paused){'恢复自动联网'}else{'暂停自动联网'}
}
function Update-Chips {
    if ($form.IsDisposed -or -not $btnInstall.Enabled) { return }
    $m=Get-CampusLocalMetrics $InstallDir
    Set-AirHero $m
    if ($m.Paused) { Set-Chip $chipDaemon '守护已暂停' $cOrangeFg $cOrangeBg }
    elseif ($m.Alive) { Set-Chip $chipDaemon '守护有心跳' $cGreenFg $cGreenBg }
    elseif ($m.Configured) { Set-Chip $chipDaemon '守护待确认' $cOrangeFg $cOrangeBg }
    else { Set-Chip $chipDaemon '尚未配置' $cGrayFg $cGrayBg }
    $metricDrops.Text=if($null -eq $m.Drops){'—'}else{[string]$m.Drops}
    $metricAvg.Text=if($null -eq $m.AvgMs){'—'}else{$m.AvgMs.ToString()+' ms'}
    $heartbeatLabel.Text=if($m.Paused){$m.PauseRemaining}else{'最后心跳：'+$m.Heartbeat}
    Update-PauseButton $m
    if ($offlineSmoke) {
        Set-Chip $chipNet '网络未探测' $cGrayFg $cGrayBg
        $statusNote.Text='离线验收 · 未执行校园网认证'
        return
    }
    if ($script:probeWorker) { return }
    try {
        $script:probeWorker=[PowerShell]::Create()
        [void]$script:probeWorker.AddScript('param($h,$d) . $h; Invoke-CampusBackgroundProbe $d').AddArgument((Join-Path $PSScriptRoot 'client-helpers.ps1')).AddArgument($InstallDir)
        $script:probeHandle=$script:probeWorker.BeginInvoke()
        $statusNote.Text='正在后台检测网络…'
        $script:probePollTimer.Start()
    } catch {
        if ($script:probeWorker) {$script:probeWorker.Dispose()}
        $script:probeWorker=$null;$script:probeHandle=$null
        $statusNote.Text='后台状态检测未启动，可刷新重试。'
    }
}

$rtb = New-Object System.Windows.Forms.RichTextBox
$rtb.Left = (S 26); $rtb.Top = (S 620); $rtb.Width = ($W - (S 52)); $rtb.Height = (S 150)
$rtb.ReadOnly = $true
$rtb.BackColor = $C_LOG_BG
$rtb.ForeColor = [System.Drawing.Color]::FromArgb(206, 212, 224)
$rtb.BorderStyle = 'None'
$rtb.Font = [System.Drawing.Font]::new($FF_MONO, (FS 10), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
$rtb.ScrollBars = 'Vertical'
$statusCard.Controls.Add($rtb)
Set-RoundRegion $rtb (S 8)

# 用户主动选择，导出内容只含白名单状态及事件数量。
function Get-DisplayedDiagnostic {
    return (Get-CampusDiagnosticText $InstallDir $AppVersion $script:networkLabel)
}
function Export-Diagnostic {
    if ($form.IsDisposed -or $offlineSmoke) { return }
    $tmp=$null
    try {
        $dlg=New-Object System.Windows.Forms.SaveFileDialog
        $dlg.FileName="KMCC诊断摘要_$(Get-Date -Format 'yyyyMMdd_HHmm').zip"
        $dlg.Filter='ZIP 压缩包|*.zip'
        if ($dlg.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }
        $tmp=Join-Path $env:TEMP ('kmcc_diag_'+[guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tmp -ErrorAction Stop | Out-Null
        Set-Content -LiteralPath (Join-Path $tmp 'diagnostics.txt') -Value (Get-DisplayedDiagnostic) -Encoding UTF8 -ErrorAction Stop
        Compress-Archive -LiteralPath (Join-Path $tmp 'diagnostics.txt') -DestinationPath $dlg.FileName -Force -ErrorAction Stop
        Log '诊断摘要已导出：只包含状态与事件数量，不包含账号、密码、地址或原始日志。' 'ok'
    } catch { Log '诊断导出失败，请检查保存位置后重试。' 'err' }
    finally { if($tmp){Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue} }
}
$statusTitle=New-UiLabel '连接概览' 15 $true
$statusSub=New-UiLabel '02  /  状态检测与日常管理' 10 $false $C_DIM
$statusNote=New-UiLabel '尚未检测' 10 $false $C_TEXT
$heartbeatLabel=New-UiLabel '最后心跳：暂无记录' 9 $false $C_DIM
$metricA=New-Object CampusSignalSurface
$metricB=New-Object CampusSignalSurface
foreach($m in @($metricA,$metricB)){$m.BackColor=[System.Drawing.Color]::FromArgb(239,246,253);$statusCard.Controls.Add($m)}
$metricLabelA=New-UiLabel '今日掉线次数' 9 $false $C_DIM
$metricLabelB=New-UiLabel '平均重连耗时' 9 $false $C_DIM
$metricDrops=New-UiLabel '—' 18 $true
$metricAvg=New-UiLabel '—' 18 $true
$metricA.Controls.Add($metricLabelA);$metricA.Controls.Add($metricDrops)
$metricB.Controls.Add($metricLabelB);$metricB.Controls.Add($metricAvg)
$btnRefresh=New-UiButton '刷新状态'
$btnCopy=New-UiButton '复制诊断'
$btnExport=New-UiButton '导出诊断'
$btnHelp=New-UiButton '使用帮助'
$activityTitle=New-UiLabel '操作记录' 11 $true
$lblVer=New-UiLabel "$AppVersion  ·  本地凭据保护  ·  Win10/11" 9 $false $C_DIM
$secureHint=New-UiLabel '凭据由 Windows 安全保护。启用开机任务时需一次管理员确认。' 9 $false $C_DIM
$configCard.Controls.Add($secureHint)
foreach($c in @($statusTitle,$statusSub,$statusNote,$heartbeatLabel,$btnRefresh,$btnCopy,$btnExport,$btnHelp,$activityTitle,$lblVer)){$statusCard.Controls.Add($c)}
$btnRefresh.Add_Click({Update-Chips})
$btnCopy.Add_Click({
    if($offlineSmoke){return}
    try{[System.Windows.Forms.Clipboard]::SetText((Get-DisplayedDiagnostic));Log '已复制隐私安全诊断摘要。' 'ok'}
    catch{Log '剪贴板暂不可用，可改用导出诊断。' 'warn'}
})
$btnExport.Add_Click({Export-Diagnostic})
$btnHelp.Add_Click({
    if($offlineSmoke){return}
    [void][System.Windows.Forms.MessageBox]::Show("1. 选择自己的校区，填写校园网账号和密码。`n2. 点击保存并启用自动联网，确认管理员提示。`n3. 平时可查看状态、暂停或恢复自动联网。`n4. 公网可达不等于已确认校园网认证；如异常，可刷新并复制诊断摘要。`n`n密码错误时请先核对账号，不要反复尝试。诊断不包含凭据或原始日志。",'使用帮助','OK','Information')
})

# The app is arranged by intent: observe, configure, diagnose.
$script:airPage='Overview';$script:appearance='System'
$appearanceFile=Join-Path $InstallDir 'appearance.json'
if(-not $offlineSmoke){
    try{$a=(Get-Content -LiteralPath $appearanceFile -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json).Theme;if($a -in @('System','Light','Dark')){$script:appearance=$a}}catch{}
}
$form.Text='校园网助手 · KMCC'
$brand.Text='校园网助手';$brand.Font=[System.Drawing.Font]::new($FF_UI,(FS 14),[System.Drawing.FontStyle]::Bold,[System.Drawing.GraphicsUnit]::Pixel)
$subtitle.Text='KMCC  ·  CONNECT';$subtitle.Font=[System.Drawing.Font]::new('Segoe UI',(FS 7.5),[System.Drawing.FontStyle]::Bold,[System.Drawing.GraphicsUnit]::Pixel)
$brandMark=New-Object CampusSignalSurface;$brandMark.Material='brand';$header.Controls.Add($brandMark)
$navBar=New-Object System.Windows.Forms.Panel;$header.Controls.Add($navBar)
$script:nav=@{}
foreach($d in @(@('Overview','概览'),@('Setup','连接设置'),@('Tools','诊断'))){
    $b=New-UiButton $d[1];$b.Tag=$d[0];$b.AccessibleName='导航：'+$d[1]
    $b.Add_Click({Switch-AirPage ([string]$this.Tag)})
    $navBar.Controls.Add($b);$script:nav[$d[0]]=$b
}
$themeButton=New-UiButton '外观：系统';$themeButton.AccessibleName='切换外观：系统、浅色或深色'
$themeButton.Add_Click({
    $script:appearance=switch($script:appearance){'System'{'Light'}'Light'{'Dark'}default{'System'}}
    if(-not $offlineSmoke){
        try{if(-not (Test-Path -LiteralPath $InstallDir)){[void](New-Item -ItemType Directory -Path $InstallDir -Force)}
            @{Theme=$script:appearance}|ConvertTo-Json|Set-Content -LiteralPath $appearanceFile -Encoding UTF8}catch{}
    }
    Apply-AirTheme
})
$themeButton.Glyph='Moon';$header.Controls.Add($themeButton)
$navSection=Add-AirLabel $header '工作区' 9 $true
$railFooter=Add-AirLabel $header 'KMCC  /  v1.5.0' 9 $true
$railNote=Add-AirLabel $header "本机客户端`r`nWindows 10 / 11" 9 $false
$pageKicker=Add-AirLabel $canvas '工作台' 9 $true
$pageTitle=Add-AirLabel $canvas '校园网概览' 24 $true
$pageSubtitle=Add-AirLabel $canvas '查看连接、守护与当天的联网记录。' 10.5 $false
$operationBand=New-Object System.Windows.Forms.Panel;$form.Controls.Add($operationBand)
$operationText=Add-AirLabel $operationBand '' 10 $true;$operationText.AccessibleName='当前操作结果'
$operationBand.Visible=$false
$assistCard=New-Object CampusSignalSurface;$canvas.Controls.Add($assistCard)
$assistMark=New-Object CampusSignalSurface;$assistMark.Material='brand';$assistCard.Controls.Add($assistMark)
$assistTitle=Add-AirLabel $assistCard '轻松连接' 14 $true
$assistText=Add-AirLabel $assistCard "1. 选择你的校区。`r`n2. 输入校园网账号及密码。`r`n3. 确认启用。`r`n`r`n不会上传凭据。" 10 $false
$assistHelp=New-UiButton '查看使用指南';$assistHelp.Add_Click({$btnHelp.PerformClick()});$assistHelp.TabIndex=0;$assistCard.Controls.Add($assistHelp)
$hero=New-Object CampusSignalSurface;$hero.Material='signal'
$canvas.Controls.Add($hero)
$heroEyebrow=Add-AirLabel $hero '你的连接 · CONNECTION' 9 $true
$heroTitle=Add-AirLabel $hero '准备好你的连接' 24 $true
$heroCopy=Add-AirLabel $hero '先选择校区，填写上网账号。' 10 $false
$heroAction=New-UiButton '配置连接'
$heroAction.Glyph='Arrow';$heroAction.Add_Click({Switch-AirPage 'Setup'});$hero.Controls.Add($heroAction)
$toolsCard=New-Object CampusSignalSurface;$canvas.Controls.Add($toolsCard)
$toolsTitle=Add-AirLabel $toolsCard '连接支持' 16 $true
$toolsSub=Add-AirLabel $toolsCard '检查工作状态；需要帮助时，分享不含账号和地址的摘要。' 10 $false
$toolsPrivacy=Add-AirLabel $toolsCard '诊断仅在本机生成。不会自动上传，亦不含原始日志。' 9 $false
$toolsRemove=Add-AirLabel $toolsCard '移除客户端及其配置' 10 $true
$toolsRemoveHint=Add-AirLabel $toolsCard '此操作需管理员确认。' 9 $false
foreach($c in @($rtb,$btnHelp,$btnCopy,$btnExport,$btnUninstall,$lblVer,$activityTitle)){$toolsCard.Controls.Add($c)}
$btnPause.Parent=$statusCard
$activityTitle.Text='本次操作'
$statusTitle.Text='连接检查';$statusSub.Text='今日记录'
$configTitle.Text='账户与网络';$configSub.Text='校区与凭据仅保存在这台电脑上。'
$lblCampus.Text='所在校区';$lblAlwaysTip.Text='如果也使用个人热点，建议关闭。关闭后仍可在校园网内自动认证。'
$secureHint.Text='保存时由 Windows 加密密码。首次启用需管理员确认。'
$btnUninstall.Text='卸载…';$btnHelp.Text='使用指南';$btnRefresh.Glyph='Refresh'
$script:fieldError=Add-AirLabel $configCard '' 9 $true
$script:fieldError.AccessibleName='设置校验结果'
$rtb.AccessibleName='本次操作记录';$rtb.TabStop=$true
$cbCampus.AccessibleName='所在校区';$tbOther.AccessibleName='自定义认证页地址'
$chkAlways.AccessibleName='发现校园网时主动自动连接'
$brand.TabStop=$false;$navBar.TabIndex=1;$themeButton.TabIndex=2;$viewport.TabIndex=1;$header.TabIndex=0
$heroAction.TabIndex=0;$hero.TabIndex=0;$statusCard.TabIndex=1;$btnRefresh.TabIndex=0;$chipPanel.TabIndex=1;$chipDaemon.TabIndex=0;$chipNet.TabIndex=1;$btnPause.TabIndex=2
$btnHelp.TabIndex=0;$btnCopy.TabIndex=1;$btnExport.TabIndex=2;$rtb.TabIndex=3;$btnUninstall.TabIndex=4;$assistCard.TabIndex=3
foreach($k in 'Overview','Setup','Tools'){$script:nav[$k].TabIndex=@('Overview','Setup','Tools').IndexOf($k)}
$tbUser.Parent.TabIndex=2;$tbPwd.Parent.TabIndex=3;$tbUser.TabIndex=0;$tbPwd.TabIndex=0;$script:passwordToggle.TabIndex=1
$tbUser.Add_TextChanged({$script:fieldError.Text=''});$tbPwd.Add_TextChanged({$script:fieldError.Text=''});$tbOther.Add_TextChanged({$script:fieldError.Text=''})
$form.KeyPreview=$true
$form.Add_KeyDown({
    param($sender,$eventArgs)
    if($eventArgs.Control -and $eventArgs.KeyCode -in @('D1','D2','D3')){
        $key=$eventArgs.KeyCode.ToString()
        $to=@{D1='Overview';D2='Setup';D3='Tools'}
        Switch-AirPage $to[$key]
        $eventArgs.Handled=$true;$eventArgs.SuppressKeyPress=$true
    }
})
function Paint-AirNavigation {
    if(-not $script:airColors){return}
    $p=$script:airColors
    foreach($key in @('Overview','Setup','Tools')){
        $btn=$script:nav[$key]
        if($script:airPage -eq $key){Set-AirStyleButton $btn $p.Card $p.Text;$btn.Selected=$true;$btn.AccessibleDescription='当前页'}else{Set-AirStyleButton $btn $p.Rail $p.Muted;$btn.Selected=$false;$btn.AccessibleDescription='切换到此页'}
    }
}
function Apply-AirTheme {
    $script:airTone=if(($offlineSmoke -and $script:forceContrast) -or [System.Windows.Forms.SystemInformation]::HighContrast){'Contrast'}elseif($script:appearance -eq 'System'){Get-AirSystemTone}else{$script:appearance}
    $p=Get-AirPalette $script:airTone;$script:airColors=$p
    $C_BG=$p.Bg;$script:C_TEXT=$p.Text;$script:C_DIM=$p.Muted;$script:C_PRIMARY=$p.Accent
    $form.BackColor=$p.Bg;$header.BackColor=$p.Rail;$viewport.BackColor=$p.Bg;$canvas.BackColor=$p.Bg;$header.Tone=$script:airTone;$header.Invalidate()
    $operationBand.BackColor=$p.Tint;$operationText.ForeColor=switch($script:operationLevel){'err'{$p.Danger};'warn'{$p.Caution};'ok'{$p.Success};default{$p.Text}}
    foreach($a in @($configCard,$statusCard,$toolsCard,$assistCard,$metricA,$metricB,$assistMark)){$a.Tone=$script:airTone;$a.Invalidate()}
    $brand.ForeColor=$p.Text;$subtitle.ForeColor=$p.Muted;$navBar.BackColor=$p.Rail
    $brand.BackColor=[System.Drawing.Color]::Transparent;$subtitle.BackColor=[System.Drawing.Color]::Transparent
    foreach($a in @($navSection,$railNote,$railFooter,$pageKicker,$pageSubtitle,$assistText)){$a.ForeColor=$p.Muted}
    foreach($a in @($pageTitle,$assistTitle)){$a.ForeColor=$p.Text}
    $assistCard.BackColor=$p.Card
    $brandMark.Tone=$script:airTone;$brandMark.Invalidate()
    $hero.Tone=$script:airTone;$hero.BackColor=if($script:airTone -eq 'Dark'){As-Color '#1B2540'}elseif($script:airTone -eq 'Contrast'){$p.Card}else{As-Color '#E9EFFF'};$hero.Invalidate()
    $heroTitle.ForeColor=$p.HeroInk;$heroCopy.ForeColor=$p.HeroMuted;$heroEyebrow.ForeColor=$p.HeroMuted
    foreach($x in @($configCard,$statusCard,$toolsCard)){$x.BackColor=$p.Card}
    foreach($x in @($configTitle,$statusTitle,$toolsTitle,$toolsRemove,$metricDrops,$metricAvg,$activityTitle,$lblCampus,$chkAlways,$statusNote)+@($script:fieldLabels.Values)){$x.ForeColor=$p.Text}
    foreach($x in @($configSub,$statusSub,$toolsSub,$toolsPrivacy,$toolsRemoveHint,$secureHint,$lblAlwaysTip,$lblOtherTip,$metricLabelA,$metricLabelB,$heartbeatLabel,$lblVer)){$x.ForeColor=$p.Muted}
    $script:fieldError.ForeColor=$p.Danger
    foreach($x in @($metricA,$metricB,$tbUser.Parent,$tbPwd.Parent,$chipPanel,$cbCampus,$tbOther,$tbUser,$tbPwd)){$x.BackColor=$p.Tint;$x.ForeColor=$p.Text}
    foreach($x in @($btnInstall,$heroAction)){Set-AirStyleButton $x $p.Accent $p.OnAccent}
    foreach($x in @($btnCopy,$btnExport,$btnHelp,$btnRefresh,$btnPause,$themeButton,$script:passwordToggle,$assistHelp)){Set-AirStyleButton $x $p.Tint $p.Link}
    Set-AirStyleButton $btnUninstall $p.Tint $p.Danger
    # Keep text, not colors alone, as the source of status. The chips use a neutral readable surface.
    $chipPanel.BackColor=$p.Card
    foreach($x in @($chipNet,$chipDaemon)){Paint-ConnectionChip $x}
    $themeButton.Text='外观：'+@{System='系统';Light='浅色';Dark='深色'}[$script:appearance]
    $rtb.BackColor=$p.Tint
    $rtb.ForeColor=$p.Text
    Paint-AirNavigation
}
function Set-AirHero($m){
    if($m.Paused){$hero.Status='Paused';$heroTitle.Text='已暂停自动联网';$heroCopy.Text='当前暂停守护。可以随时恢复。'}
    elseif($m.Alive){$hero.Status='Alive';$heroTitle.Text='守护正在运行';$heroCopy.Text='检测到本机守护心跳；公网状态见下方。'}
    elseif($m.Configured){$hero.Status='Pending';$heroTitle.Text='等待守护确认';$heroCopy.Text='已找到本机配置，暂未确认守护心跳。'}
    else{$hero.Status='Setup';$heroTitle.Text='准备好你的连接';$heroCopy.Text='设置一次，之后由守护负责尝试重连。'}
    $hero.Invalidate()
    $heroAction.Text=if($m.Configured){'管理连接'}else{'开始设置'}
}
function Switch-AirPage([string]$name){
    if($name -notin @('Overview','Setup','Tools') -or $form.IsDisposed){return}
    if(-not $btnInstall.Enabled -and $name -ne $script:airPage){return}
    $changing=$script:airPage -ne $name
    $script:airPage=$name
    $viewport.ScrollToTop()
    $form.AcceptButton=$null
    Paint-AirNavigation;Fit-Window
    if($form.Visible -and $changing){[void]$script:nav[$name].Focus()}
    $viewport.ScrollToTop()
}
function Set-OperationFeedback([string]$message,[string]$level='info'){
    $script:operationLevel=$level;$operationText.Text=$message
    if($script:airColors){
        $operationText.ForeColor=switch($level){'err'{$script:airColors.Danger};'warn'{$script:airColors.Caution};'ok'{$script:airColors.Success};default{$script:airColors.Text}}
    }
    Fit-Window
}
function Fit-Window {
    if($form.IsDisposed -or $script:layoutBusy){return}
    $script:layoutBusy=$true
    $oldWide=$script:isWideLayout
    $canvas.SuspendLayout();$configCard.SuspendLayout();$statusCard.SuspendLayout();$toolsCard.SuspendLayout()
    try{
        $wide=$form.ClientSize.Width -ge (S 800);$script:isWideLayout=$wide
        $rail=if($wide){S 214}else{0}
        $headH=if($wide){0}else{S 116}
        $fullW=$form.ClientSize.Width
        $fullH=$form.ClientSize.Height
        $bandH=if($operationText.Text){if($wide){S 44}else{S 70}}else{0}
        $available=[Math]::Max((S 270),$fullW-$rail)
        $width=[Math]::Max(1,$available-[System.Windows.Forms.SystemInformation]::VerticalScrollBarWidth-2)
        $pad=if($wide){S 29}else{S 17}
        $cw=[Math]::Min((S 940),$width-2*$pad)
        $left=[int](($width-$cw)/2)
        $inset=if($wide){S 25}else{S 18}
        $inner=$cw-2*$inset
        $header.Material=if($wide){'sidebar'}else{'paper'};$header.Invalidate()
        $header.SetBounds(0,0,($(if($wide){$rail}else{$fullW})),($(if($wide){$fullH}else{$headH})))
        $viewport.SetBounds($rail,$headH,$available,([Math]::Max(1,$fullH-$headH-$bandH)))
        $operationBand.Visible=$bandH -gt 0
        $operationBand.SetBounds(($rail+$pad),($fullH-$bandH),([Math]::Max(1,$available-$pad*2)),([Math]::Max(1,$bandH)))
        $operationText.SetBounds((S 10),0,([Math]::Max(1,$operationBand.Width-(S 20))),$operationBand.Height)
        if($wide){
            $brandMark.SetBounds((S 23),(S 23),(S 43),(S 43))
            $brand.SetBounds((S 77),(S 24),(S 124),(S 28))
            $subtitle.SetBounds((S 77),(S 51),(S 112),(S 16))
            $navSection.Visible=$true;$navSection.SetBounds((S 25),(S 102),(S 162),(S 21))
            $navBar.SetBounds((S 13),(S 130),($rail-(S 26)),(S 160))
            $i=0;foreach($k in 'Overview','Setup','Tools'){$b=$script:nav[$k];$b.Leading=$true;$b.Glyph=$k;$b.SetBounds(0,($i*(S 52)),$navBar.Width,(S 45));$i++}
            $themeButton.SetBounds((S 16),([Math]::Max((S 307),$fullH-(S 92))),($rail-(S 32)),(S 39))
            $themeButton.Leading=$true
            $railFooter.Visible=$fullH -ge (S 425)
            $railFooter.SetBounds((S 25),($fullH-(S 45)),($rail-(S 50)),(S 32))
            $railNote.Visible=$fullH -ge (S 530)
            $railNote.SetBounds((S 26),($fullH-(S 180)),($rail-(S 48)),(S 58))
        }else{
            $brandMark.SetBounds((S 17),(S 13),(S 34),(S 34))
            $brand.SetBounds((S 60),(S 11),(S 153),(S 28))
            $subtitle.SetBounds((S 61),(S 39),(S 138),(S 16))
            $navSection.Visible=$false;$railFooter.Visible=$false;$railNote.Visible=$false
            $themeButton.SetBounds(($fullW-(S 118)),(S 15),(S 101),(S 35));$themeButton.Leading=$false
            $navBar.SetBounds((S 17),(S 67),($fullW-(S 34)),(S 40));$seg=[int](($navBar.Width-(S 8))/3)
            $i=0;foreach($k in 'Overview','Setup','Tools'){$b=$script:nav[$k];$b.Leading=$false;$b.Glyph='';$b.SetBounds(((S 4)+$seg*$i),(S 2),$seg,(S 36));$i++}
        }
        $isOverview=$script:airPage -eq 'Overview';$isSetup=$script:airPage -eq 'Setup';$isTools=$script:airPage -eq 'Tools'
        $hero.Visible=$isOverview;$statusCard.Visible=$isOverview;$configCard.Visible=$isSetup;$toolsCard.Visible=$isTools
        $assistCard.Visible=$isSetup -and $wide -and $cw -ge (S 660)
        $pageKicker.Text='工作台  /  '+@{Overview='连接';Setup='设置';Tools='支持'}[$script:airPage]
        $pageTitle.Text=@{Overview='校园网概览';Setup='连接设置';Tools='诊断与维护'}[$script:airPage]
        $pageSubtitle.Text=@{Overview='查看连接、守护与当天的联网记录。';Setup='配置自己的校园网账号；仅在本机保存。';Tools='查看本次操作，导出安全的诊断摘要。'}[$script:airPage]
        $pageKicker.SetBounds($left,(S 12),$cw,(S 20))
        $pageTitle.SetBounds($left,(S 34),$cw,(S 46))
        $pageSubtitle.SetBounds($left,(S 83),$cw,(S 26))
        $y=S 122
        if($isOverview){
            $hh=if($wide){S 207}else{S 201}
            $hero.Compact=(-not $wide -or $cw -lt (S 570));$hero.SetBounds($left,$y,$cw,$hh)
            $tw=if($hero.Compact){$cw-2*$inset}else{[int]($cw*.65)}
            $heroEyebrow.SetBounds($inset,(S 20),$tw,(S 22))
            $heroTitle.SetBounds($inset,(S 50),$tw,(S 48))
            $heroCopy.SetBounds($inset,(S 102),$tw,(S 36))
            $heroAction.SetBounds($inset,(S 150),(S 145),(S 37))
            $y=$y+$hh+(S 17)
            $sh=if($wide){S 254}else{S 287}
            $statusCard.SetBounds($left,$y,$cw,$sh)
            $statusTitle.SetBounds($inset,(S 12),($inner-(S 114)),(S 34))
            $btnRefresh.SetBounds(($cw-$inset-(S 108)),(S 12),(S 108),(S 34))
            $chipPanel.SetBounds($inset,(S 56),$inner,(S 43))
            $half=[int](($inner-(S 12))/2)
            $chipDaemon.SetBounds(0,0,$half,(S 41));$chipNet.SetBounds(($half+(S 12)),0,$half,(S 41))
            $statusNote.SetBounds($inset,(S 103),$inner,(S 26));$heartbeatLabel.SetBounds($inset,(S 131),$inner,(S 22))
            $statusSub.Visible=$false
            $mw=if($wide){[int](($inner-(S 154))/2)}else{$half}
            $metricA.SetBounds($inset,(S 164),$mw,(S 73));$metricB.SetBounds(($inset+$mw+(S 12)),(S 164),$mw,(S 73))
            foreach($l in @($metricLabelA,$metricLabelB)){$l.SetBounds((S 13),(S 7),($mw-(S 25)),(S 22))}
            foreach($l in @($metricDrops,$metricAvg)){$l.SetBounds((S 13),(S 29),($mw-(S 25)),(S 34))}
            if($wide){$btnPause.SetBounds(($cw-$inset-(S 126)),(S 182),(S 126),(S 41))}
            else{$btnPause.SetBounds($inset,(S 243),$inner,(S 35))}
            $y+=$sh
        } elseif($isSetup){
            $scw=if($assistCard.Visible){$cw-(S 216)}else{$cw}
            $inner=$scw-2*$inset
            $isOther=$cbCampus.SelectedIndex -eq 2;$extra=if($isOther){S 69}else{0}
            $ch=(S 492)+$extra
            $configCard.SetBounds($left,$y,$scw,$ch)
            $configTitle.SetBounds($inset,(S 13),$inner,(S 34));$configSub.Visible=$false
            $lblCampus.SetBounds($inset,(S 54),$inner,(S 23));$cbCampus.SetBounds($inset,(S 80),$inner,(S 40))
            $tbOther.SetBounds($inset,(S 123),$inner,(S 34));$lblOtherTip.SetBounds($inset,(S 159),$inner,(S 27))
            $tbOther.Visible=$isOther;$lblOtherTip.Visible=$isOther
            $script:fieldLabels['上网账号'].SetBounds($inset,((S 126)+$extra),$inner,(S 23));$tbUser.Parent.SetBounds($inset,((S 153)+$extra),$inner,(S 39))
            $script:fieldLabels['上网密码'].SetBounds($inset,((S 202)+$extra),$inner,(S 23));$tbPwd.Parent.SetBounds($inset,((S 229)+$extra),$inner,(S 39))
            $chkAlways.SetBounds($inset,((S 279)+$extra),$inner,(S 26));$lblAlwaysTip.SetBounds($inset,((S 306)+$extra),$inner,(S 35))
            $script:fieldError.SetBounds($inset,((S 343)+$extra),$inner,(S 38))
            $btnInstall.SetBounds($inset,((S 384)+$extra),$inner,(S 43));$progress.SetBounds($inset,((S 432)+$extra),$inner,(S 5))
            $secureHint.SetBounds($inset,((S 442)+$extra),$inner,(S 36))
            if($assistCard.Visible){
                $assistCard.SetBounds(($left+$scw+(S 16)),$y,(S 200),(S 286))
                $assistMark.SetBounds((S 20),(S 20),(S 39),(S 39))
                $assistTitle.SetBounds((S 20),(S 70),(S 160),(S 32))
                $assistText.SetBounds((S 20),(S 108),(S 160),(S 108))
                $assistHelp.SetBounds((S 20),(S 228),(S 160),(S 38))
            }
            $y+=$ch
        }else{
            $th=if($wide){S 495}else{S 520};$toolsCard.SetBounds($left,$y,$cw,$th)
            $toolsTitle.SetBounds($inset,(S 12),($inner-(S 108)),(S 34));$btnHelp.SetBounds(($cw-$inset-(S 102)),(S 12),(S 102),(S 34))
            $toolsSub.SetBounds($inset,(S 47),$inner,(S 31))
            $bt=[int](($inner-(S 12))/2);$btnCopy.SetBounds($inset,(S 88),$bt,(S 42));$btnExport.SetBounds(($inset+$bt+(S 12)),(S 88),$bt,(S 42))
            $toolsPrivacy.SetBounds($inset,(S 137),$inner,(S 35));$activityTitle.SetBounds($inset,(S 182),$inner,(S 30))
            $rtb.SetBounds($inset,(S 216),$inner,(S 142));$lblVer.SetBounds($inset,(S 364),$inner,(S 24))
            $toolsRemove.SetBounds($inset,(S 408),($inner-(S 108)),(S 27));$toolsRemoveHint.SetBounds($inset,(S 439),($inner-(S 108)),(S 40))
            $btnUninstall.SetBounds(($cw-$inset-(S 98)),(S 431),(S 98),(S 38))
            $y+=$th
        }
        foreach($c in @($heroAction,$btnInstall,$btnRefresh,$btnCopy,$btnExport,$btnPause,$btnHelp,$btnUninstall,$chipDaemon,$chipNet,$metricA,$metricB,$tbUser.Parent,$tbPwd.Parent,$rtb)){Set-RoundRegion $c (S 12)}
        $viewport.SetExtent($width,($y+$pad),(S 20))
        if($oldWide -ne $wide){$viewport.ScrollToTop()}
    }finally{$toolsCard.ResumeLayout();$statusCard.ResumeLayout();$configCard.ResumeLayout();$canvas.ResumeLayout();$script:layoutBusy=$false}
}
Apply-AirTheme


# ================= 版本更新 =================
# 每次打开软件: 异步检查 GitHub Releases 最新版; 发现更新则提示并可一键更新
# 首次运行某个版本: 弹窗展示该版本更新要点(大版本提示)
$statePath = Join-Path $InstallDir 'ui-state.json'
$updateRepo = 'Lokeily/kmcc-campus-autologin'

function Get-UiState {
    try {
        if (Test-Path $statePath) { return (Get-Content $statePath -Raw -Encoding UTF8 | ConvertFrom-Json) }
    } catch { }
    return [pscustomobject]@{ LastSeenVersion = ''; SkippedVersion = '' }
}
function Save-UiState($st) {
    try {
        if (-not (Test-Path $InstallDir)) { New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null }
        $st | ConvertTo-Json | Set-Content -Path $statePath -Encoding UTF8
    } catch { }
}

# 远程版本是否比本地新 (v1.1.5 vs v1.2.0 逐段数字比较)
function Test-NewerVersion([string]$remote, [string]$local) {
    try {
        $r = @((($remote -replace '^[vV]', '') -split '[^0-9]+') | Where-Object { $_ -ne '' } | ForEach-Object { [int]$_ })
        $l = @((($local  -replace '^[vV]', '') -split '[^0-9]+') | Where-Object { $_ -ne '' } | ForEach-Object { [int]$_ })
        for ($i = 0; $i -lt [Math]::Max($r.Count, $l.Count); $i++) {
            $rv = if ($i -lt $r.Count) { $r[$i] } else { 0 }
            $lv = if ($i -lt $l.Count) { $l[$i] } else { 0 }
            if ($rv -gt $lv) { return $true }
            if ($rv -lt $lv) { return $false }
        }
    } catch { }
    return $false
}

# 各版本更新要点(大版本首次运行展示)
$changeLogs = @{
    'v1.4.0' = @('概览、连接设置、诊断三页分工','系统／浅色／深色外观与无动效信号材质','预览客户端不再主动结束原有守护任务')
    'v1.3.0' = @('双栏连接控制台，小屏自动切换滚动布局','实时状态后台检测、今日掉线与平均重连记录','隐私安全的诊断复制和导出、凭据及更新完整性保护')
    'v1.2.2' = @(
        '🎨 弹窗文案优化 — 连接成功提示更精炼（显示 WiFi 名与用时）；密码错误/连接失败提示改为两行更易读',
        '（升级后请重新点一次「一键安装」使新版本部署生效，账号密码自动保留）'
    )
    'v1.2.1' = @(
        '🖤 修复开机黑框 — 连接提示改用无窗口方式启动，开机不再弹出 PowerShell 黑窗；同时消除 Add-Type 警告',
        '（升级后请重新点一次「一键安装」使新版本部署生效，账号密码自动保留）'
    )
    'v1.2.0' = @(
        '⚠ 重要：升级后请重新点一次「一键安装」——新版本守护脚本部署到系统目录（安全加固），重新安装后生效，账号密码自动保留',
        '⚡ 强制自动连接 — 检测到校园网 WiFi 在范围内就强制连接：WiFi 断了、从外面回来、开机都能自动连回',
        '🔒 安全加固 — 守护脚本迁到 ProgramData 并设只读权限，堵住本地提权漏洞',
        '📶 网络适配优化 — 安装时实测各探测目标自动选最快最稳的；门户优先判定 + 假在线防护，抢回更快更准',
        '🎨 界面焕新 — 圆角窗口与阴影、填充式输入框（聚焦变色）、Tab 键顺序、启动自动聚焦密码框、小屏自适应',
        '🛠 多项修复 — 开机黑框、安装完成报错、已在线误判、设置回显等问题'
    )
    'v1.1.5' = @(
        '💊 状态胶囊面板 — 守护 / 网络状态一目了然，点击可看详情',
        '⏸ 暂停 / 恢复联网 — 一键让守护休息，12 小时后自动恢复',
        '🧹 一键卸载 — 彻底清理任务、进程、文件和账号密码配置',
        '🔔 连接提示（Toast）— 开机进桌面后右下角弹出，显示连接用时，10 秒自动关闭',
        '🔇 更安静的启动 — 双击不再闪现控制台黑框',
        '🛡 密码错误弹窗提醒 — 不再反复重试触发网关锁号',
        '🔄 软件内自动检查更新 — 有新版本时一键升级'
    )
}

# 首次运行当前版本: 展示更新要点
function Show-WhatIsNew {
    try {
        $st = Get-UiState
        if ([string]$st.LastSeenVersion -eq $AppVersion) { return }
        $st.LastSeenVersion = $AppVersion
        Save-UiState $st
        if (-not $changeLogs.ContainsKey($AppVersion)) { return }
        $body = ($changeLogs[$AppVersion] -join "`n")
        [void][System.Windows.Forms.MessageBox]::Show(
            "已更新到 $AppVersion`n`n本次更新内容：`n$body`n`n祝使用愉快！",
            '欢迎使用 KMCC校园网无感连接', 'OK', 'Information')
        Log "✨ 已更新到 $AppVersion（更新内容已展示）" 'ok'
    } catch { }
}

# 异步检查更新(不阻塞界面; 失败静默, 不影响正常使用)
$script:updateTask = $null
$script:updateDone = $false
function Start-UpdateCheck {
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $wc = New-Object CampusTimedWebClient
        $wc.Headers.Add('User-Agent', 'KMCC-Updater')
        $wc.Headers.Add('Accept', 'application/vnd.github+json')
        $wc.Proxy = $null
        # 关键: DownloadString 在 PS5.1 会按系统 GBK 解码 UTF-8 响应, 中文 release 内容变乱码导致 JSON 解析失败
        #       改用 DownloadData 拿字节流, 显式 UTF-8 解码
        $script:updateClient=$wc;$script:updateDeadline=(Get-Date).AddSeconds(20);$script:updateTask = $wc.DownloadDataTaskAsync("https://api.github.com/repos/$updateRepo/releases/latest")
    } catch { $script:updateDone = $true }
}

# 由定时器轮询异步结果: 有新版则提示(每个版本只提示一次)
function Test-UpdateResult {
    if ($script:updateDone -or -not $btnInstall.Enabled) { return }
    if ($null -eq $script:updateTask) { return }
    if (-not $script:updateTask.IsCompleted) {
        if((Get-Date) -gt $script:updateDeadline){
            try{$script:updateClient.CancelAsync();$script:updateClient.Dispose()}catch{}
            $script:updateDone=$true
        };return
    }
    if($script:updateClient){$script:updateClient.Dispose();$script:updateClient=$null}
    $script:updateDone = $true
    try {
        $rel = [Text.Encoding]::UTF8.GetString($script:updateTask.Result) | ConvertFrom-Json
        $tag = [string]$rel.tag_name
        if (-not $tag) { return }
        if (-not (Test-NewerVersion $tag $AppVersion)) {
            Log "· 已是最新版本 $AppVersion" 'info'
            return
        }
        $st = Get-UiState
        if ([string]$st.SkippedVersion -eq $tag) { Log "· 发现新版本 $tag（已选择稍后更新）" 'warn'; return }
        Log "🔔 发现新版本 $tag（当前 $AppVersion）" 'ok'
        $note = [string]$rel.body
        if ($note.Length -gt 500) {
            $cut = 500
            # 防切断 emoji 代理对(高位代理 0xD800-0xDBFF 后必须跟低位代理)
            if ([int]$note[$cut - 1] -ge 0xD800 -and [int]$note[$cut - 1] -le 0xDBFF) { $cut-- }
            $note = $note.Substring(0, $cut) + '…'
        }
        $asset = Get-CampusVerifiedAsset $rel
        $how = if ($asset) {
            '立即下载并校验安装包，校验成功后才启动？'
        } else {
            '本次发布缺少可核验的安装包摘要，不会自动运行。是否打开官方 Releases 页面手动下载？'
        }
        $ans = [System.Windows.Forms.MessageBox]::Show(
            "发现新版本 $tag（当前 $AppVersion）`n`n更新内容：`n$note`n`n$how",
            '发现新版本', 'YesNo', 'Question')
        if ($ans -eq [System.Windows.Forms.DialogResult]::Yes) {
            if ($asset) { Invoke-SelfUpdate $tag $asset }
            else { Open-CampusManualUpdate }
        } else {
            $st.SkippedVersion = $tag
            Save-UiState $st
            Log "· 已选择稍后更新到 $tag" 'info'
        }
    } catch {
        Log '· 更新检查未完成（网络不可用，不影响正常使用）' 'info'
    }
}

# 手动下载保持为用户主动选择的官方入口，不执行下载文件。
function Open-CampusManualUpdate {
    Start-Process -FilePath 'https://github.com/Lokeily/kmcc-campus-autologin/releases' -ErrorAction Stop
}

# 仅在官方发布提供可核验摘要时使用精确版本的资产地址，完整性校验通过后才运行。
function Invoke-SelfUpdate([string]$tag, $asset) {
    if ($form.IsDisposed -or -not $asset) { return }
    $tmp = Join-Path $env:TEMP ('KMCC_update_' + [guid]::NewGuid().ToString('N') + '.exe')
    $wc = $null
    $started = $false
    try {
        Log "→ 正在下载 $tag 安装包 ..." 'info'
        Start-Progress
        Set-Step 50 '下载新版本...'
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $wc = New-Object CampusTimedWebClient
        $wc.Headers.Add('User-Agent', 'KMCC-Updater')
        $wc.Proxy = $null
        $dl = $wc.DownloadFileTaskAsync($asset.Url, $tmp)
        $downloadDeadline=(Get-Date).AddMinutes(3)
        while (-not $dl.IsCompleted) {
            if((Get-Date) -gt $downloadDeadline){$wc.CancelAsync();throw '下载时间已超过三分钟。'}
            [System.Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 120
            if ($form.IsDisposed) {
                try { $wc.CancelAsync() } catch { }
                return
            }
        }
        if ($form.IsDisposed) { return }
        if ($dl.IsFaulted -or $dl.IsCanceled -or -not (Test-CampusAssetFile $tmp $asset)) {
            throw '安装包下载或完整性验证未通过；文件未启动。'
        }
        Log '✓ 安装包完整性已验证，正在启动新版安装程序（配置保留）...' 'ok'
        Set-Step 100 '正在启动安装...'
        Start-Process -FilePath $tmp -ErrorAction Stop
        $started = $true
        Start-Sleep -Milliseconds 800
        if (-not $form.IsDisposed) { $script:allowBusyClose=$true;$form.Close() }
    } catch {
        if (-not $form.IsDisposed) {
            Log '✗ 更新未完成，未启动未经验证的文件。可前往官方 GitHub Releases 手动下载。' 'err'
            Stop-Progress
            $manual = [System.Windows.Forms.MessageBox]::Show('自动更新未完成。是否打开官方 Releases 页面手动下载？',
                '更新提示','YesNo','Warning')
            if ($manual -eq [System.Windows.Forms.DialogResult]::Yes) { Open-CampusManualUpdate }
        }
    } finally {
        if ($wc) { $wc.Dispose() }
        if (-not $started) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

# ---- 日志函数 ----
# 安全写入: 窗口/日志框已被关闭释放时直接跳过, 否则后台流程在 DoEvents 泵到关闭消息后
# 继续对已 Dispose 的 RichTextBox 设置 SelectionStart 会触发 "无法访问已释放的对象" 崩溃
function Log([string]$msg, [string]$level) {
    if ($form.IsDisposed -or $rtb.IsDisposed) { return }
    if($level -eq 'err' -and $operationText){Set-OperationFeedback $msg 'err'}
    try {
        $color = switch ($level) {
            'ok'   { $C_OK }
            'warn' { $C_WARN }
            'err'  { $C_ERR }
            'info' { $C_INFO }
            default { [System.Drawing.Color]::FromArgb(196, 202, 214) }
        }
        $rtb.SelectionStart = $rtb.TextLength
        $rtb.SelectionColor = $script:airColors.Muted
        $rtb.AppendText("[$(Get-Date -Format 'HH:mm:ss')] ")
        $rtb.SelectionColor = switch($level){'ok'{$script:airColors.Success};'warn'{$script:airColors.Caution};'err'{$script:airColors.Danger};default{$script:airColors.Text}}
        $rtb.AppendText("$msg`r`n")
        $rtb.SelectionStart = $rtb.TextLength
        $rtb.ScrollToCaret()
        # 日志行数上限: 超过 600 行截掉前段, 防止长时间运行内存增长/滚动变卡
        if ($rtb.Lines.Count -gt 600) {
            $keep = ($rtb.Lines | Select-Object -Last 400) -join "`r`n"
            $rtb.Text = "[... 更早的日志已省略 ...]`r`n" + $keep
            $rtb.SelectionStart = $rtb.TextLength
            $rtb.ScrollToCaret()
        }
        try { [System.Windows.Forms.Application]::DoEvents() } catch { }
    } catch { }
}

# ================= 一键安装 =================
$btnInstall.Add_Click({
    if ($offlineSmoke -or -not $btnInstall.Enabled) { return }
    $script:installStart = [DateTime]::Now
    $user = $tbUser.Text.Trim()
    $pwd = $tbPwd.Text
    $requestedPortal=if($cbCampus.SelectedIndex -eq 2){$tbOther.Text}else{''}
    $validation=Get-CampusInputValidation $user $pwd $requestedPortal -RequirePortal:($cbCampus.SelectedIndex -eq 2)
    if (-not $validation.Valid) {
        $script:fieldError.Text=$validation.Message;Set-OperationFeedback $validation.Message 'err'
        Log $validation.Message 'err'
        switch($validation.Field){'Account'{$tbUser.Focus() | Out-Null};'Password'{$tbPwd.Focus() | Out-Null};'Portal'{$tbOther.Focus() | Out-Null}}
        return
    }
    $btnInstall.Enabled = $false
    $btnInstall.Text = '安 装 中 ...'
    $btnInstall.BackColor = [System.Drawing.Color]::FromArgb(148, 162, 182)
    Start-Progress
    try {
        $isOther = ($cbCampus.SelectedIndex -eq 2)
        if ($isOther) {
            $preset = [pscustomobject]@{
                Name    = '自定义学校'
                Portal  = ''
                Wifi    = ''
                IpRegex = ''
                Pid     = '2'
                Calg    = '12345678'
                Mode    = 'md5'
            }
        } else {
            $preset = $presets[$cbCampus.SelectedIndex]
        }
        $script:fieldError.Text=''
        Log '开始安装' 'info'
        Set-Step 10 '探测门户地址...'

        # 1. 门户: 其他=手填 > 预设 > 自动探测
        $portal = ''
        if ($isOther) { $portal = $validation.Portal }
        if (-not $portal) { $portal = $preset.Portal }
        if (-not $portal) {
            Log '→ 正在自动探测门户地址 ...'
            $portal = Find-PortalUrl
        }
        if (-not $portal) {
            Log '✗ 没能自动找到门户地址' 'warn'
            Log '  请在校区中选择"其他学校"，粘贴认证页地址' 'warn'
            $cbCampus.SelectedIndex = 2
            $tbOther.Visible = $true
            $lblOtherTip.Visible = $true
            return
        }
        $validatedPortal=Get-CampusInputValidation $user $pwd $portal -RequirePortal
        if(-not $validatedPortal.Valid){Log $validatedPortal.Message 'err';return}
        $portal=$validatedPortal.Portal
        Log '✓ 已选定认证页地址' 'ok'

        # 2. WiFi: 仅"当前在校(门户可达)"时才采用自动识别的SSID
        #    否则用户在家/宿舍连个人WiFi安装时, 会把个人WiFi名误写成"校园WiFi"(导致开机兜底连错网)
        $ssid = Get-CurrentWifiSsid
        if ($ssid -and $ssid -ne $preset.Wifi) {
            $portalOkNow = Test-PortalQuick $portal
            if (-not $portalOkNow) {
                Log '· 当前非校园网环境，使用校区网络预设' 'info'
                $ssid = $preset.Wifi
            }
        }
        if (-not $ssid) { $ssid = $preset.Wifi }
        if ($ssid) { Log '✓ 已识别校园 WiFi 预设' 'ok' }
        else { Log '· 未检测到无线连接（可能是有线网）' }

        # 3. 认证方式: 自动探测 > 预设
        Set-Step 25 '识别认证参数...'
        Log '→ 正在识别认证方式 ...'
        $ap = Detect-AuthParams $portal
        if (-not $ap.Ok) {
            $ap.Mode = $preset.Mode; $ap.Pid = $preset.Pid; $ap.Calg = $preset.Calg
            Log '· 未读到参数，使用预设值' 'warn'
        } else {
            Log '✓ 已识别认证参数' 'ok'
        }

        # 4. 网段: 自动推导 > 预设
        $myIp = @(Get-LocalIPv4) | Select-Object -First 1
        $ipRegex = Guess-CampusRegex $myIp
        if (-not $ipRegex) { $ipRegex = $preset.IpRegex }
        # 修复: 本机当前在线(已认证)时拿到的可能是普通网卡IP, 若与门户同段则用门户IP推导
        if ($portal -match '^https?://(\d+\.\d+\.\d+\.\d+)') {
            $portalIp = $Matches[1]
            if ($myIp -and ($myIp -notmatch '^172\.' -and $myIp -notmatch '^192\.168\.0\.')) {
                $pIp = Guess-CampusRegex $portalIp
                if ($pIp) { $ipRegex = $pIp; Log "· 网段按门户地址推导: $ipRegex" }
            }
        }
        if ($ipRegex) { Log '✓ 已确认校园网范围' 'ok' }
        else { Log '· 未取到 IP，按门户可达判断' }

        # 4.5 探测目标自动优选(实测延迟, 换网络环境自适应)
        Set-Step 38 '优选探测目标...'
        Log '→ 正在实测各探测目标延迟 ...'
        $probeSel = Select-BestProbeHosts
        Log '✓ 已优选连通性探测目标' 'ok'

        # 5. Prepare the protected config in memory only; cancellation must not
        # overwrite the old settings or remove the previous pause marker.
        Set-Step 40 '准备受保护配置...'
        $cfg = [ordered]@{
            SchoolName     = $preset.Name
            PortalUrl      = $portal
            Account        = $user
            Password       = (Protect-CampusPassword $pwd)
            PasswordMode   = $ap.Mode
            AuthPid        = $ap.Pid
            Calg           = $ap.Calg
            AccountSuffix  = $(if ($existing.ContainsKey('AccountSuffix')) { [string]$existing['AccountSuffix'] } else { '' })
            CampusWifiSsid = $ssid
            BootWifiAlwaysConnect = $chkAlways.Checked
            CampusIpRegex  = $ipRegex
            ProbeHosts     = @($probeSel.Hosts)
            ProbePort      = 53
            ProbeTimeoutMs = 350
            OnlineCheckSec = 0.2
            FastRetryGap   = 0.3
        }
        # 6. 安装自启
        Set-Step 55 '等待管理员确认...'
        Log '→ 正在安装开机自启（请在弹出的管理员窗口点"是"）...'
        $setupTask = Join-Path $InstallDir 'setup-task.ps1'
        $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        if ($isAdmin) {
            # 已是管理员: 隐藏窗口执行, 轮询等待期间持续泵消息, 窗口不冻结
            $p = Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -PassThru -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "' + $setupTask + '" -Quiet')
        } else {
            try {
                $p = Start-Process -FilePath 'powershell.exe' -Verb RunAs -PassThru -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "' + $setupTask + '" -Quiet')
            } catch {
                Log '✗ 管理员授权未完成，未保存新配置；旧配置与暂停状态保持原样。' 'err'
                return
            }
        }
        # 轮询等待提权脚本结束, 期间 DoEvents 保持界面响应, 进度条 55%→85% 缓慢推进
        while (-not $p.HasExited) {
            [System.Windows.Forms.Application]::DoEvents()

            Start-Sleep -Milliseconds 150
        }
        # 等待期间窗口可能已被用户关闭: 安装子进程会独立完成, 界面流程到此为止
        if ($form.IsDisposed) { return }
        if ($p.ExitCode -ne 0) {
            Log '✗ 守护部署失败或未确认。未保存新配置，旧配置及暂停状态保持原样；任务状态请检查诊断。' 'err'
            Log '  如需反馈，请优先导出诊断摘要，不要公开完整本地日志。' 'warn'
            return
        }

        # Existing daemon supports config hot reload, and will not authenticate
        # without an account. Only commit settings after verified deployment.
        try {
            $commit=Complete-CampusClientSetup $InstallDir $cfg ($p.ExitCode -eq 0)
        } catch {
            Log '✗ 守护部署已完成，但新配置保存失败；旧配置和原暂停状态未被替换。请重试保存。' 'err'
            return
        }
        if (-not $commit.Committed) { Log '✗ 部署结果未确认，未修改原配置。' 'err'; return }
        $existing['Account'] = $user
        $existing['Password'] = $cfg['Password']
        $existing['PortalUrl'] = $portal
        $existing['SchoolName'] = $preset.Name
        Log '✓ 新配置已安全保存' 'ok'
        if (-not $commit.PauseCleared) {
            Log '⚠ 配置已保存，但未能解除暂停。请检查本地权限并手动恢复。' 'warn';Set-OperationFeedback '配置已保存，守护仍暂停。请手动恢复。' 'warn'
            return
        }

        # 7. 验证 (等待期用 DoEvents 保持界面响应)
        Set-Step 92 '验证联网...'
        Log '→ 正在验证联网 ...'
        # 轮询等待联网: 一通就继续(通常 <1 秒), 最多等 6 秒 —— 比原来固定死等 5 秒更流畅
        $netOk = $false
        for ($wv = 0; $wv -lt 20; $wv++) {
            [System.Windows.Forms.Application]::DoEvents()
            try {
                $tcp = New-Object System.Net.Sockets.TcpClient
                $iar = $tcp.BeginConnect('223.5.5.5', 53, $null, $null)
                $netOk = ($iar.AsyncWaitHandle.WaitOne(900)) -and $tcp.Connected
                $tcp.Close()
            } catch { }
            if ($netOk) { break }
            Start-Sleep -Milliseconds 200
        }
        if ($netOk) {
            Set-Step 100 '安装完成 ✓'
            $elapsed = 0
            if ($script:installStart) { $elapsed = [int](([DateTime]::Now - $script:installStart).TotalSeconds) }
            Log "✓ 部署及配置保存完成，公网探测可达（总耗时 ${elapsed} 秒）" 'ok';Set-OperationFeedback '设置已保存；公网探测可达。' 'ok'
            Log '  提示: 以后修改密码后重新打开本软件一键安装即可, 配置自动保留' 'ok'
            Log '  后续掉线时守护将尝试重连，实际耗时取决于校园网络。' 'ok'
            if (-not $form.IsDisposed) {
                [System.Windows.Forms.MessageBox]::Show("安装完成！`n`n已启用自动联网守护。公网探测可达，实际认证状态请以校园门户为准。`n建议重启一次验证。`n`n小提示：以后如果修改了校园网密码，再次打开本软件，输入新密码后点一键安装即可——安装会自动停掉并替换旧版本，你的其他配置会原样保留。", '完成', 'OK', 'Information') | Out-Null
            }
        } else {
            # 精确诊断: 门户可达+公网不通 → 大概率账号/密码/设备数问题; 门户不可达 → 没连校园网
            $portalOk = $false
            try {
                $pu = [Uri]$portal
                $pt = New-Object System.Net.Sockets.TcpClient
                $piar = $pt.BeginConnect($pu.Host, $pu.Port, $null, $null)
                $portalOk = $piar.AsyncWaitHandle.WaitOne(1500) -and $pt.Connected
                $pt.Close()
            } catch { }
            if ($portalOk) {
                Log '⚠ 已安装，但暂时未能上网' 'warn';Set-OperationFeedback '配置已保存。门户可达，但公网待确认。' 'warn'
                Log '  已能访问门户，但本次公网探测未通过；不能据此判定密码错误。' 'warn'
                Log '  核对账号密码后重新"一键安装"；密码错误时会有弹窗提示' 'warn'
            } else {
                Log '⚠ 已保存配置，但本次门户探测未通过' 'warn';Set-OperationFeedback '配置已保存，本次连通探测未通过。' 'warn'
                Log '  请先连上校园网 WiFi（或插网线），再打开本软件重新"一键安装"' 'warn'
            }
        }
    } catch {
        if (-not $form.IsDisposed) { Log '✗ 安装未完成，请检查配置、管理员授权与本机安全设置后重试。' 'err' }
    } finally {
        if (-not $form.IsDisposed) {
            Stop-Progress
            Update-Chips
        }
    }
})

# 状态详情使用本地白名单摘要而非原始日志。
$chipDaemon.Add_Click({
    if($offlineSmoke -or $form.IsDisposed){return}
    [void][System.Windows.Forms.MessageBox]::Show((Get-DisplayedDiagnostic),'守护详情','OK','Information')
})
$chipNet.Add_Click({
    if($offlineSmoke -or $form.IsDisposed){return}
    $message=switch($script:networkLabel){
        '公网可达' {'当前公网探测可达，并不单独证明校园网认证成功。'}
        '门户可达，公网不可达' {'门户可达但公网未确认连通，建议先核对账号、设备配额与校区设置。'}
        '未检测到连通' {'未检测到门户或公网连通，先检查网络连接。'}
        default {'目前状态待确认，请点击刷新状态。'}
    }
    [void][System.Windows.Forms.MessageBox]::Show($message,'网络诊断','OK','Information')
})

# ---- 暂停/恢复自动联网 (写标志文件, 无需管理员; 守护进程2秒内响应) ----
$btnPause.Add_Click({
    if ($offlineSmoke -or -not $btnInstall.Enabled -or $form.IsDisposed) { return }
    try {
        if ((Get-CampusLocalMetrics $InstallDir).Paused) {
            Remove-Item $pauseFlagPath -Force -ErrorAction Stop
            Log '✓ 已恢复自动联网：守护进程数秒内回到看护状态' 'ok';Set-OperationFeedback '已请求恢复守护。稍后刷新查看状态。' 'ok'
        } else {
            if (-not (Test-Path $InstallDir)) { New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null }
            @{ PausedAt = (Get-Date -Format 'o') } | ConvertTo-Json | Set-Content -Path $pauseFlagPath -Encoding UTF8
            Log '⏸ 已暂停自动联网：不再登录/抢回，12小时后自动恢复（防忘记）' 'warn'
            Log '  随时点"恢复联网"结束暂停';Set-OperationFeedback '已暂停自动联网 · 12 小时内自动恢复。' 'ok'
        }
        Update-PauseButton
        Update-Chips
    } catch { Log '操作未完成，请检查程序数据目录后重试。' 'err' }
})

# ---- 一键卸载 (确认 → 提权运行 uninstall.ps1 → 报告结果) ----
$btnUninstall.Add_Click({
    if ($offlineSmoke -or $form.IsDisposed) { return }
    if (-not $btnInstall.Enabled) { return }   # 安装进行中不允许卸载
    $ans = [System.Windows.Forms.MessageBox]::Show(
        "将彻底卸载 KMCC校园网无感连接：`n`n· 删除开机自动联网任务，守护进程立即停止`n· 删除全部程序文件与运行日志`n· 删除本机保存的账号密码配置 (config.json)`n`n确定要卸载吗？",
        '确认卸载', 'YesNo', 'Warning')
    if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { Log '已取消卸载'; return }
    Start-Progress
    try {
        Set-Step 30 '正在卸载...'
        Log '→ 正在卸载（请在弹出的管理员窗口点"是"）...'
        $uScript = Join-Path $InstallDir 'uninstall.ps1'
        if (-not (Test-Path $uScript)) {
            Log '✗ 找不到卸载脚本：旧版本请先用新版覆盖安装一次，再点"一键卸载"' 'err'
            return
        }
        try {
            $p = Start-Process powershell.exe -Verb RunAs -PassThru -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "' + $uScript + '" -Quiet -Dir "' + $InstallDir + '"')
        } catch {
            Log '✗ 已取消管理员授权（UAC 点了否），卸载中止' 'err'
            return
        }
        while (-not $p.HasExited) {
            [System.Windows.Forms.Application]::DoEvents()

            Start-Sleep -Milliseconds 150
        }
        if ($form.IsDisposed) { return }
        if ($p.ExitCode -eq 0) {
            Set-Step 100 '卸载完成 ✓'
            Log '✓ 已彻底卸载：开机任务 / 守护进程 / 启动项 / 程序文件 / 账号密码配置 全部清除' 'ok'
            Log '  感谢使用，再见！' 'ok'
            [System.Windows.Forms.MessageBox]::Show('已彻底卸载完成，感谢使用！', '卸载完成', 'OK', 'Information') | Out-Null
            $script:allowBusyClose=$true;$form.Close()
        } else {
            Log '✗ 卸载未完全成功，详情见 %TEMP%\kmcc-uninstall-log.txt' 'err'
            Log '  可截图该日志内容反馈' 'warn'
        }
    } catch {
        if (-not $form.IsDisposed) { Log "✗ 卸载出错: $($_.Exception.Message)" 'err' }
    } finally {
        if (-not $form.IsDisposed) {
            Stop-Progress
            Update-Chips   # 卸载结束后立即刷新状态胶囊
        }
    }
})

Log "欢迎使用 KMCC校园网无感连接 $AppVersion" 'info'
Log '先选择校区并填写账号，再保存启用。连接概览显示状态；使用帮助和诊断工具始终可用。'
if ($script:pwdUndecryptable) {
    Log '⚠ 无法解密已保存的密码，请重新输入上网密码后保存。' 'warn';Set-OperationFeedback '已保存的密码无法解密。请在连接设置中重新输入。' 'warn'
}

try { Add-Content $bootLog '4-before-show' } catch { }
$form.AcceptButton=$null
$tbUser.TabIndex=0;$tbPwd.TabIndex=0;$cbCampus.TabIndex=0;$tbOther.TabIndex=1
$chkAlways.TabIndex=4;$btnInstall.TabIndex=5
$viewport.TrackKeyboard($canvas)
$form.Add_FormClosing({
    param($sender,$e)
    if(-not $btnInstall.Enabled -and -not $script:allowBusyClose){
        $e.Cancel=$true
        Set-OperationFeedback '正在处理，请等待当前操作完成。' 'warn'
    }
})
$form.Add_ClientSizeChanged({ if ($form.Visible) { Fit-Window } })
Fit-Window
$form.Add_Shown({ try{[void]$script:nav['Overview'].Focus()}catch{} })
$form.Add_Activated({if(-not $offlineSmoke -and ($script:appearance -eq 'System' -or [System.Windows.Forms.SystemInformation]::HighContrast -or $script:airTone -eq 'Contrast')){Apply-AirTheme}})
$form.Show()
[System.Windows.Forms.Application]::DoEvents()
Fit-Window
Update-Chips
try { Add-Content $bootLog ('5-shown visible=' + $form.Visible) } catch { }

if ($offlineSmoke) {
    try {
        New-Item -ItemType Directory -Path $OfflineSmokeOutput -Force | Out-Null
        function Assert-Smoke([bool]$ok,[string]$message){if(-not $ok){throw $message}}
        $captureModes=@{}
        function Save-UiRender([string]$name) {
            [System.Windows.Forms.Application]::DoEvents()
            $bitmap=[System.Drawing.Bitmap]::new($form.Width,$form.Height)
            try {
                $form.DrawToBitmap($bitmap,[System.Drawing.Rectangle]::new(0,0,$form.Width,$form.Height))
                $captureModes[$name]='WinForms.DrawToBitmap'
                # Prefer the real desktop frame if this isolated CI window has focus.
                # A desktop capture also preserves native RichEdit text and shaped regions.
                if($env:GITHUB_ACTIONS -eq 'true' -and [CampusSignalSurface]::GetForegroundWindow() -eq $form.Handle){
                    $screen=[System.Windows.Forms.Screen]::FromControl($form).Bounds
                    if($screen.Contains($form.Bounds)){
                        $desk=[System.Drawing.Bitmap]::new($form.ClientSize.Width,$form.ClientSize.Height)
                        try{
                            $dc=[System.Drawing.Graphics]::FromImage($desk)
                            try{$origin=$form.PointToScreen([System.Drawing.Point]::Empty);$dc.CopyFromScreen($origin.X,$origin.Y,0,0,$desk.Size)}finally{$dc.Dispose()}
                            # Reject blank/occluded frames: compare the known window background away from child controls.
                            $sample=$viewport.PointToScreen([System.Drawing.Point]::new(3,3))
                            $pixel=$desk.GetPixel(($sample.X-$origin.X),($sample.Y-$origin.Y))
                            if([Math]::Abs($pixel.R-$form.BackColor.R)+[Math]::Abs($pixel.G-$form.BackColor.G)+[Math]::Abs($pixel.B-$form.BackColor.B) -lt 16){
                                $bitmap.Dispose();$bitmap=$desk;$desk=$null;$captureModes[$name]='Windows desktop'
                            }
                        }catch{}finally{if($desk){$desk.Dispose()}}
                    }
                }
                $bitmap.Save((Join-Path $OfflineSmokeOutput $name),[System.Drawing.Imaging.ImageFormat]::Png)
            } finally {$bitmap.Dispose()}
        }
        Assert-Smoke $form.Visible 'Actual WinForms form did not show'
        $script:appearance='Light';Apply-AirTheme
        $form.Location=[System.Drawing.Point]::new(($wa.Left+7),($wa.Top+4));$form.ClientSize=[System.Drawing.Size]::new(([Math]::Min((S 1120),$wa.Width-40)),([Math]::Min((S 710),$wa.Height-54)))
        Switch-AirPage 'Overview'
        Assert-Smoke ($script:isWideLayout -and $hero.Visible -and $statusCard.Visible -and -not $configCard.Visible -and -not $toolsCard.Visible) 'Overview hierarchy'
        Assert-Smoke ($hero.Bottom -lt $statusCard.Top -and $navBar.Bottom -lt $themeButton.Top -and $viewport.Left -ge $header.Right) 'Wide layout overlap'
        Assert-Smoke ($btnRefresh.Enabled -and $heroAction.Enabled -and $null -eq $form.AcceptButton) 'Overview default action'
        Save-UiRender 'client-wide.png'
        $heroAction.PerformClick()
        Assert-Smoke ($script:airPage -eq 'Setup' -and $configCard.Visible -and $null -eq $form.AcceptButton) 'Setup route'
        Assert-Smoke ($tbUser.Parent.Bottom -lt $tbPwd.Parent.Top -and $btnInstall.Bottom -lt $configCard.Height) 'Setup fields clip'
        $cbCampus.SelectedIndex=2;Fit-Window
        Assert-Smoke ($tbOther.Visible -and $tbOther.Bottom -lt $tbUser.Parent.Top) 'Custom field overlap'
        $script:passwordToggle.PerformClick()
        Assert-Smoke (-not $tbPwd.UseSystemPasswordChar) 'Reveal button'
        $script:passwordToggle.PerformClick()
        Assert-Smoke $tbPwd.UseSystemPasswordChar 'Password mask'
        $cbCampus.SelectedIndex=0;Fit-Window
        Save-UiRender 'client-settings.png'
        $script:nav['Tools'].PerformClick()
        Assert-Smoke ($toolsCard.Visible -and -not $statusCard.Visible -and $btnUninstall.Visible -and -not $btnUninstall.Enabled -and $null -eq $form.AcceptButton) 'Tools route'
        $summary=Get-DisplayedDiagnostic
        Assert-Smoke ($summary -match '本地生成，未上传') 'Local diagnostics'
        Save-UiRender 'client-tools.png'
        $script:nav['Overview'].PerformClick()
        $themeButton.PerformClick()
        Assert-Smoke ($script:appearance -eq 'Dark' -and $script:airTone -in @('Dark','Contrast')) 'Theme switch'
        Save-UiRender 'client-dark.png'
        $form.ClientSize=[System.Drawing.Size]::new((S 485),(S 575));Fit-Window
        Assert-Smoke (-not $script:isWideLayout -and $navBar.Top -gt $brand.Bottom -and $btnPause.Bottom -lt $statusCard.Height) 'Narrow hierarchy'
        Assert-Smoke ($navBar.Bottom -le $header.ClientSize.Height -and $viewport.Top -ge $header.Bottom) 'Navigation clipped or covered by viewport'
        $navCenter=$form.PointToClient($navBar.PointToScreen([System.Drawing.Point]::new(12,10)))
        Assert-Smoke ($form.GetChildAtPoint($navCenter) -eq $header) 'Viewport occluded compact navigation'
        Assert-Smoke ($viewport.NeedsScroll) 'Scroll unreachable'
        $viewport.MoveBy((S 80));Assert-Smoke ($viewport.ScrollOffset -gt 0 -and $canvas.Top -lt 0) 'Vertical scroll does not move content'
        $viewport.ScrollToTop()
        [System.Windows.Forms.Application]::DoEvents()
        Assert-Smoke (-not $viewport.HorizontalScroll.Visible -and $canvas.Left -eq 0 -and $viewport.ScrollOffset -eq 0) 'Compact viewport must not scroll sideways'
        Save-UiRender 'client-compact.png'
        $script:nav['Setup'].PerformClick();$cbCampus.SelectedIndex=2;Fit-Window
        Assert-Smoke ($tbOther.Visible -and $cbCampus.Bottom -lt $tbOther.Top -and $script:fieldError.Bottom -lt $btnInstall.Top) 'Narrow setup clipping'
        $contrast=Get-AirPalette 'Contrast'
        Assert-Smoke ($contrast.Text -eq [System.Drawing.SystemColors]::WindowText) 'System color fallback'
        Assert-Smoke ($script:brandLoaded -and $null -ne [CampusSignalSurface]::Brand -and $form.Icon.Width -gt 0) 'Brand assets not loaded'
        [void]$tbPwd.Focus()
        [System.Windows.Forms.Application]::DoEvents()
        Assert-Smoke ($tbPwd.Focused -and ($viewport.PointToClient($tbPwd.PointToScreen([System.Drawing.Point]::Empty))).Y -ge 0) 'Keyboard focus reveal failed'
        $script:forceContrast=$true;Apply-AirTheme
        Assert-Smoke ($script:airTone -eq 'Contrast' -and $btnInstall.Contrast -and $heroTitle.ForeColor -eq [System.Drawing.SystemColors]::WindowText) 'High contrast rendering fallback'
        Save-UiRender 'client-contrast.png'
        $script:forceContrast=$false;Apply-AirTheme
        Start-Progress
        $form.Close()
        Assert-Smoke (-not $form.IsDisposed) 'Busy form allowed closing'
        Stop-Progress
        Set-OperationFeedback ''
        @{CaptureModes=$captureModes;GuiVisible=$true;WideLayout=$true;CompactLayout=$true;Overview=$true;Settings=$true;Diagnostics=$true;ThemeSwitch=$true;SystemContrastPalette=$true;HighContrastRendered=$true;KeyboardFocusReveal=$true;BusyCloseGuarded=$true;BrandLoaded=$true;CustomPortal=$true;PasswordToggle=$true;LocalDiagnostics=$true;NetworkAccess=$false;TaskRegistration=$false} |
            ConvertTo-Json | Set-Content -LiteralPath (Join-Path $OfflineSmokeOutput 'ui-smoke.json') -Encoding UTF8

        $form.Close()
        Write-Output 'Actual WinForms GUI offline smoke passed: wide, compact, custom portal, password mask, safe diagnostic summary.'
        exit 0
    } catch {
        Write-Error "UI smoke failed: $($_.Exception.Message)" -ErrorAction Continue
        $form.Close()
        exit 1
    }
}
# ---- 启动后: 大版本提示(0.9s) + 异步检查更新(1.5s) + 结果轮询定时器 ----
$script:startupTimer = New-Object System.Windows.Forms.Timer
$script:startupTimer.Interval = 900
$script:startupTimer.Add_Tick({
    $script:startupTimer.Stop()
    if ($form.IsDisposed) { return }
    $script:updateTimer.Start()
})
$script:updateTimer = New-Object System.Windows.Forms.Timer
$script:updateTimer.Interval = 1500
$script:updateTimer.Add_Tick({
    $script:updateTimer.Stop()
    if ($form.IsDisposed) { return }
    Start-UpdateCheck
    $script:updatePollTimer.Start()
})
$script:updatePollTimer = New-Object System.Windows.Forms.Timer
$script:updatePollTimer.Interval = 700
$script:updatePollTimer.Add_Tick({
    if ($form.IsDisposed) { $script:updatePollTimer.Stop(); return }
    Test-UpdateResult
    if ($script:updateDone) { $script:updatePollTimer.Stop() }
})
$script:startupTimer.Start()
# 状态胶囊首刷 + 每 20 秒自动刷新 (静默, 不写日志)
Update-Chips
$script:chipTimer = New-Object System.Windows.Forms.Timer
$script:chipTimer.Interval = 8000   # 8 秒刷新(原 20 秒太慢)
$script:chipTimer.Add_Tick({ Update-Chips })
$script:chipTimer.Start()
# Normal WinForms message pump sleeps when idle instead of waking every 40 ms.
$appContext=[System.Windows.Forms.ApplicationContext]::new($form)
try { [System.Windows.Forms.Application]::Run($appContext) }
finally { $appContext.Dispose() }
try { $script:chipTimer.Stop();$script:probePollTimer.Stop();$script:startupTimer.Stop();$script:updateTimer.Stop();$script:updatePollTimer.Stop();if($script:probeWorker){$script:probeWorker.Stop();$script:probeWorker.Dispose()};if($script:updateClient){$script:updateClient.CancelAsync();$script:updateClient.Dispose()};foreach($timer in @($script:chipTimer,$script:probePollTimer,$script:startupTimer,$script:updateTimer,$script:updatePollTimer,$script:progTimer)){if($timer){$timer.Dispose()}} } catch {}
try{if([CampusSignalSurface]::Brand){[CampusSignalSurface]::Brand.Dispose();[CampusSignalSurface]::Brand=$null}}catch{}
try { Add-Content $bootLog ('main-exit disposed=' + $form.IsDisposed + ' visible=' + $form.Visible) } catch { }
