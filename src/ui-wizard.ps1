#Requires -Version 5.1
<#
  KMCC校园网无感连接 - 图形配置向导
  支持昆明城市学院多校区; 同 Dr.COM 服务商其他学校可切换校区或自动探测。
  支持高 DPI 清晰显示; 只需填账号密码, 其余自动检测。
#>
param([string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'CampusAutoLogin'))

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'security-helpers.ps1')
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

$cfgPath = Join-Path $InstallDir 'config.json'
$pauseFlagPath = Join-Path $InstallDir 'pause.flag'
$daemonLogPath = Join-Path $InstallDir 'campus-autologin.log'
$AppVersion = 'v1.2.2'

# ===== 缩放: 按屏幕可用空间自适应(目标占 82% 高), 限制在 0.85~1.25 之间 =====
$script:DesignW = 520
$script:DesignH = 700
$script:DPI = 1.05
try {
    $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $target = [Math]::Min(($wa.Height * 0.74) / $script:DesignH, ($wa.Width * 0.85) / $script:DesignW)
    if ($target -gt 0) { $script:DPI = $target }
} catch { }
if ($script:DPI -gt 1.25) { $script:DPI = 1.25 }
if ($script:DPI -lt 0.85) { $script:DPI = 0.85 }
try { Add-Content $bootLog '2-dpi-ok' } catch { }
function S([double]$v)  { return [int][Math]::Round($v * $script:DPI) }
$script:FontScale = 2.0
function FS([double]$v) { return [single]($v * $script:FontScale) }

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
$C_BG      = [System.Drawing.Color]::FromArgb(246, 248, 251)
$C_TEXT    = [System.Drawing.Color]::FromArgb(32, 36, 44)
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
$C_DIM     = [System.Drawing.Color]::FromArgb(132, 139, 152)
$FF_UI     = New-Object System.Drawing.FontFamily -ArgumentList 'Microsoft YaHei'
$FF_MONO   = New-Object System.Drawing.FontFamily -ArgumentList 'Consolas'

function Set-RoundRegion($ctrl, [int]$r) {
    $path = [System.Drawing.Drawing2D.GraphicsPath]::new()
    $w = $ctrl.Width; $h = $ctrl.Height
    $path.AddArc(0, 0, $r, $r, 180, 90)
    $path.AddArc($w - $r, 0, $r, $r, 270, 90)
    $path.AddArc($w - $r, $h - $r, $r, $r, 0, 90)
    $path.AddArc(0, $h - $r, $r, $r, 90, 90)
    $path.CloseFigure()
    $ctrl.Region = [System.Drawing.Region]::new($path)
}

# ================= 窗口 =================
$form = New-Object System.Windows.Forms.Form
$form.Text = 'KMCC校园网无感连接'
$form.Width = (S 520)
$form.Height = (S 852)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'None'
$form.BackColor = $C_BG
$form.Font = [System.Drawing.Font]::new($FF_UI, (FS 10), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
$form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
try { Add-Content $bootLog '3-form-created' } catch { }

$W = $form.ClientSize.Width

# ---- 渐变头部(标题/副标题/关闭按钮全部绘制在渐变上, 无独立色块) ----
$script:closeHover = $false
$header = New-Object System.Windows.Forms.Panel
$header.Dock = [System.Windows.Forms.DockStyle]::Top
$header.Height = (S 110)
$header.Add_Paint({
    param($s, $e)
    $g = $e.Graphics
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
    $rect = [System.Drawing.Rectangle]::new(0, 0, $s.Width, $s.Height)
    $brush = [System.Drawing.Drawing2D.LinearGradientBrush]::new($rect, [System.Drawing.Color]::FromArgb(26, 72, 146), [System.Drawing.Color]::FromArgb(16, 118, 212), [single]0)
    $g.FillRectangle($brush, $rect)
    $brush.Dispose()
    $fTitle = [System.Drawing.Font]::new($FF_UI, (FS 15), [System.Drawing.FontStyle]::Bold, [System.Drawing.GraphicsUnit]::Pixel)
    $fSub   = [System.Drawing.Font]::new($FF_UI, (FS 10), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
    $bWhite = New-Object System.Drawing.SolidBrush -ArgumentList ([System.Drawing.Color]::White)
    $bSub   = New-Object System.Drawing.SolidBrush -ArgumentList ([System.Drawing.Color]::FromArgb(210, 230, 252))
    $g.DrawString('KMCC校园网无感连接', $fTitle, $bWhite, [single](S 28), [single](S 16))
    $g.DrawString('昆明城市学院 · 开机自动认证 · 多校区支持', $fSub, $bSub, [single](S 30), [single](S 62))
    $fTitle.Dispose(); $fSub.Dispose(); $bWhite.Dispose(); $bSub.Dispose()
    $bx = $s.Width - (S 30) - (S 24); $by = (S 12); $bw = (S 24)
    if ($script:closeHover) {
        $hb = New-Object System.Drawing.SolidBrush -ArgumentList ([System.Drawing.Color]::FromArgb(206, 66, 66))
        $g.FillEllipse($hb, $bx, $by, $bw, $bw)
        $hb.Dispose()
    }
    $pen = New-Object System.Drawing.Pen -ArgumentList ([System.Drawing.Color]::FromArgb(238, 246, 255)),([single](S 1.8))
    $m = (S 7)
    $g.DrawLine($pen, ($bx + $m), ($by + $m), ($bx + $bw - $m), ($by + $bw - $m))
    $g.DrawLine($pen, ($bx + $bw - $m), ($by + $m), ($bx + $m), ($by + $bw - $m))
    $pen.Dispose()
})
$form.Controls.Add($header)

$script:dragOffset = $null
$header.Add_MouseDown({
    param($s, $e)
    if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) { $script:dragOffset = $e.Location }
})
$header.Add_MouseMove({
    param($s, $e)
    $bx = $s.Width - (S 30) - (S 24)
    $hover = ($e.X -ge $bx -and $e.X -le ($bx + (S 24)) -and $e.Y -ge (S 12) -and $e.Y -le ((S 12) + (S 24)))
    if ($hover -ne $script:closeHover) {
        $script:closeHover = $hover
        $s.Cursor = if ($hover) { [System.Windows.Forms.Cursors]::Hand } else { [System.Windows.Forms.Cursors]::Default }
        $s.Invalidate()
    }
    if ($null -ne $script:dragOffset) {
        $form.Left = $form.Left + $e.X - $script:dragOffset.X
        $form.Top = $form.Top + $e.Y - $script:dragOffset.Y
    }
})
$header.Add_MouseUp({ $script:dragOffset = $null })
$header.Add_MouseClick({
    param($s, $e)
    $bx = $s.Width - (S 30) - (S 24)
    if ($e.X -ge $bx -and $e.X -le ($bx + (S 24)) -and $e.Y -ge (S 12) -and $e.Y -le ((S 12) + (S 24))) { $form.Close() }
})

# ---- 输入区 ----
function New-Field([string]$caption, [int]$y, [string]$value, [bool]$isPwd, [bool]$showEye = $false) {
    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = $caption
    $lbl.Left = (S 30); $lbl.Top = $y; $lbl.Width = (S 280); $lbl.Height = (S 30); $lbl.TextAlign = 'MiddleLeft'
    $lbl.Font = [System.Drawing.Font]::new($FF_UI, (FS 10), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
    $lbl.ForeColor = $C_MUTED
    $form.Controls.Add($lbl)

    $wrap = New-Object System.Windows.Forms.Panel
    $wrap.Left = (S 26); $wrap.Top = ($y + (S 28)); $wrap.Width = ($W - (S 52)); $wrap.Height = (S 46)
    $wrap.BackColor = [System.Drawing.Color]::FromArgb(238, 242, 248)
    $rpad = if ($showEye) { 48 } else { 14 }
    $wrap.Padding = New-Object System.Windows.Forms.Padding -ArgumentList (S 14),(S 11),(S $rpad),0
    # 圆角裁切(不改尺寸/内边距) + 聚焦时边框变蓝
    Set-RoundRegion $wrap (S 12)
    # 填充式: 不绘制边框(圆角 Region + 底色区分), 避免矩形边框在圆角处断线
    $form.Controls.Add($wrap)

    $tb = New-Object System.Windows.Forms.TextBox
    $tb.BorderStyle = 'None'
    $tb.Dock = 'Fill'
    $tb.Text = $value
    $tb.Font = [System.Drawing.Font]::new($FF_UI, (FS 12), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
    $tb.BackColor = [System.Drawing.Color]::FromArgb(238, 242, 248)
    $tb.ForeColor = $C_TEXT
    if ($isPwd) { $tb.UseSystemPasswordChar = $true }
    $wrap.Controls.Add($tb)
    $tb.Tag = $wrap
    $tb.Add_Enter({ $w = $this.Tag; if ($w) { $w.BackColor = [System.Drawing.Color]::FromArgb(222, 236, 255) }; $this.BackColor = [System.Drawing.Color]::FromArgb(222, 236, 255) })
    $tb.Add_Leave({ $w = $this.Tag; if ($w) { $w.BackColor = [System.Drawing.Color]::FromArgb(238, 242, 248) }; $this.BackColor = [System.Drawing.Color]::FromArgb(238, 242, 248) })

    if ($showEye) {
        $script:pwdVisible = $false
        $eye = New-Object System.Windows.Forms.Panel
        $eye.Left = $wrap.Width - (S 44); $eye.Top = (S 6)
        $eye.Width = (S 34); $eye.Height = (S 34)
        $eye.BackColor = [System.Drawing.Color]::FromArgb(238, 242, 248)
        $eye.Cursor = 'Hand'
        $eye.Add_Paint({
            param($s, $e)
            $g = $e.Graphics
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $col = [System.Drawing.Color]::FromArgb(118, 126, 142)
            $pen = New-Object System.Drawing.Pen -ArgumentList $col,([single](S 1.5))
            $br  = New-Object System.Drawing.SolidBrush -ArgumentList $col
            $cx = [double]$s.Width / 2.0
            $cy = [double]$s.Height / 2.0
            $ew = [double](S 18); $eh = [double](S 10)
            $g.DrawEllipse($pen, ($cx - $ew/2), ($cy - $eh/2), $ew, $eh)
            $pr = [double](S 3)
            $g.FillEllipse($br, ($cx - $pr), ($cy - $pr), ($pr*2), ($pr*2))
            if (-not $script:pwdVisible) {
                $g.DrawLine($pen, ($cx - $ew/2), ($cy + $eh/2), ($cx + $ew/2), ($cy - $eh/2))
            }
            $pen.Dispose(); $br.Dispose()
        })
        $eye.Add_Click({
            $script:pwdVisible = -not $script:pwdVisible
            $tb.UseSystemPasswordChar = -not $script:pwdVisible
            $eye.Invalidate()
        }.GetNewClosure())
        $wrap.Controls.Add($eye)
        $eye.BringToFront()
    }
    return $tb
}

$tbUser = New-Field '上网账号' (S 110) $existing['Account'] $false $false
$pwdEcho = Unprotect-Pwd ([string]$existing['Password'])
$tbPwd  = New-Field '上网密码' (S 190) $pwdEcho $true $true
$script:pwdUndecryptable = ($existing.ContainsKey('Password') -and -not [string]::IsNullOrEmpty([string]$existing['Password']) -and [string]::IsNullOrEmpty($pwdEcho))

# ---- 主按钮 ----
$btnInstall = New-Object System.Windows.Forms.Button
$btnInstall.Text = '一 键 安 装'
$campusWrapY = (S 264); $otherY = (S 460); $otherTipY = (S 506); $chkAlwaysY = (S 314); $chkTipY = (S 346)
# ---- 校区选择 ----
$lblCampus = New-Object System.Windows.Forms.Label
$lblCampus.Text = '校区'
$lblCampus.Left = (S 30); $lblCampus.Top = (S 236); $lblCampus.Width = (S 280); $lblCampus.Height = (S 30)
$lblCampus.TextAlign = 'MiddleLeft'
$lblCampus.Font = [System.Drawing.Font]::new($FF_UI, (FS 11), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
$lblCampus.UseCompatibleTextRendering = $true
$form.Controls.Add($lblCampus)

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
    elseif ($existing['SchoolName'] -and $existing['SchoolName'] -ne '自定义学校') {
        # 未收录的校区: 选其他并回填门户
        $cbCampus.SelectedIndex = 2
    }
}
$form.Controls.Add($cbCampus)

$tbOther = New-Object System.Windows.Forms.TextBox
$tbOther.Left = (S 26); $tbOther.Top = ($otherY); $tbOther.Width = ($W - (S 52)); $tbOther.Height = (S 40)
$tbOther.BorderStyle = 'FixedSingle'
$tbOther.Visible = $false
$tbOther.Font = [System.Drawing.Font]::new($FF_UI, (FS 11), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
$form.Controls.Add($tbOther)

$lblOtherTip = New-Object System.Windows.Forms.Label
$lblOtherTip.Text = '填写认证页完整网址，如 http://192.168.0.2/0.htm'
$lblOtherTip.Left = (S 30); $lblOtherTip.Top = ($otherTipY); $lblOtherTip.Width = (S 400); $lblOtherTip.Height = (S 22)
$lblOtherTip.Visible = $false
$lblOtherTip.ForeColor = $C_DIM
$lblOtherTip.Font = [System.Drawing.Font]::new($FF_UI, (FS 9), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
$lblOtherTip.UseCompatibleTextRendering = $true
$form.Controls.Add($lblOtherTip)

# ---- 开机WiFi策略: 让用户明确勾选与不勾选的效果 ----
$chkAlways = New-Object System.Windows.Forms.CheckBox
$chkAlways.Text = '检测到校园网自动连接（强制）'
$chkAlways.Left = (S 26); $chkAlways.Top = ($chkAlwaysY); $chkAlways.Width = ($W - (S 52)); $chkAlways.Height = (S 24)
$chkAlways.Checked = $true
$chkAlways.Font = [System.Drawing.Font]::new($FF_UI, (FS 11), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
$chkAlways.UseCompatibleTextRendering = $true
$chkAlways.ForeColor = $C_TEXT
$chkAlways.Cursor = 'Hand'
$form.Controls.Add($chkAlways)

$lblAlwaysTip = New-Object System.Windows.Forms.Label
$lblAlwaysTip.Text = "勾选后：检测到校园网在范围内就强制自动连接并完成认证（开机、WiFi断了、从外面回来都会自动连）`n不勾选：按关机前的网络智能决策——上次连什么就恢复什么（适合宿舍另有个人热点 / 路由器的同学）"
$lblAlwaysTip.Left = (S 30); $lblAlwaysTip.Top = ($chkTipY); $lblAlwaysTip.Width = ($W - (S 60)); $lblAlwaysTip.Height = (S 100)
$lblAlwaysTip.ForeColor = $C_DIM
$lblAlwaysTip.Font = [System.Drawing.Font]::new($FF_UI, (FS 9), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
$lblAlwaysTip.UseCompatibleTextRendering = $true
$form.Controls.Add($lblAlwaysTip)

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

# 窗口高度自适应: 小屏(如 1366x768)时窗口不超出工作区, 优先压缩日志区
function Fit-Window {
    try {
        $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
        $isOther = ($cbCampus.SelectedIndex -eq 2)
        $designH = if ($isOther) { (S 936) } else { (S 852) }
        $designLogH = (S 150)
        $avail = [int]($wa.Height - (S 12))
        if ($designH -gt $avail) {
            $form.Height = $avail
            $cut = $designH - $avail
            $newLogH = [Math]::Max((S 56), $designLogH - $cut)
            try { $rtb.Height = $newLogH } catch { }
            try { $lblVer.Top = [int]($form.ClientSize.Height - (S 26)) } catch { }
        } else {
            $form.Height = $designH
            try { $rtb.Height = $designLogH } catch { }
            try { $lblVer.Top = if ($isOther) { (S 906) } else { (S 822) } } catch { }
        }
    } catch { }
}

$cbCampus.Add_SelectedIndexChanged({
    if ($form.IsDisposed) { return }
    $isOther = ($cbCampus.SelectedIndex -eq 2)
    $tbOther.Visible = $isOther
    $lblOtherTip.Visible = $isOther
    if ($isOther) {
        $btnInstall.Top = (S 536)
        $lblVer.Top     = (S 906)
        $form.Height    = (S 936)
    } else {
        $btnInstall.Top = (S 454)
        $lblVer.Top     = (S 822)
        $form.Height    = (S 852)
    }
    # 胶囊容器与日志框之间保留空隙, 避免融入日志框
    $pY = (S 524); if ($isOther) { $pY = (S 608) }
    try { $chipPanel.Top = $pY } catch { }
    $rtbTop = (S 620); if ($isOther) { $rtbTop = (S 704) }
    try { $rtb.Top = $rtbTop } catch { }
    Fit-Window
})

$btnInstall.Left = (S 26); $btnInstall.Top = (S 454); $btnInstall.Width = ($W - (S 52)); $btnInstall.Height = (S 48)

$progress = New-Object System.Windows.Forms.ProgressBar
$progress.Style = 'Blocks'
$progress.Value = 0
$progress.Left = (S 26); $progress.Top = (S 512); $progress.Width = ($W - (S 52)); $progress.Height = (S 8)
$progress.Visible = $false
$form.Controls.Add($progress)

# 步骤化进度: 每个安装阶段推进百分比, 当前步骤写在安装按钮上, 让用户看得见装到哪一步
function Set-Step([int]$pct, [string]$stepText) {
    if ($form.IsDisposed) { return }
    try {
        $script:stepPct = [Math]::Min([Math]::Max(0, $pct), 100)
        $script:progTarget = $script:stepPct   # 由 progTimer 平滑爬升
        if ($stepText) { $btnInstall.Text = $stepText }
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
    $progress.Value = 5
    $progress.Visible = $true
    $btnInstall.Text = '准备安装...'
    $btnInstall.Enabled = $false
    # 安装期间锁定输入, 防止中途切换校区/改配置造成界面与实际配置不一致
    foreach ($c in @($tbUser, $tbPwd, $cbCampus, $chkAlways, $tbOther, $chipDaemon, $chipNet, $btnPause, $btnUninstall)) { try { $c.Enabled = $false } catch { } }
}
function Stop-Progress  {
    if ($form.IsDisposed) { return }
    try { $script:progTarget = 0; $script:progTimer.Stop() } catch { }
    $script:stepPct = 0
    $progress.Value = 0
    $progress.Visible = $false
    $btnInstall.Text = '一 键 安 装'
    $btnInstall.Enabled = $true
    foreach ($c in @($tbUser, $tbPwd, $cbCampus, $chkAlways, $tbOther, $chipDaemon, $chipNet, $btnPause, $btnUninstall)) { try { $c.Enabled = $true } catch { } }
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
$form.Controls.Add($btnInstall)
# 回车键 = 一键安装(填完账号密码直接回车即可), 按钮禁用时 Enter 自动失效
$form.AcceptButton = $btnInstall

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
$form.Controls.Add($chipPanel)
try { Set-RoundRegion $chipPanel (S 16) } catch { }

function New-Chip([string]$text, [System.Drawing.Color]$fg, [System.Drawing.Color]$bg, [int]$ix) {
    $c = New-Object System.Windows.Forms.Button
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
        return (((Get-Date) - [datetime]$j.UpdatedAt).TotalMinutes -lt 7)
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

function Test-PortalQuick {
    try {
        $cpath = Join-Path $InstallDir 'config.json'
        if (-not (Test-Path $cpath)) { return $null }
        $u = [Uri]([string]((Get-Content $cpath -Raw -Encoding UTF8 | ConvertFrom-Json).PortalUrl))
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
    $c.ForeColor = $fg
    $c.BackColor = $bg
    Set-RoundRegion $c ([int]($c.Height / 2))
}

# 容器整体居中; 胶囊坐标在创建时已写死, 此处仅需保证容器位置
function Reposition-Chips {
    if ($form.IsDisposed) { return }
    try {
        $chipPanel.Left = [int](($form.ClientSize.Width - $chipPanel.Width) / 2)
        Set-RoundRegion $chipPanel (S 16)
    } catch { }
}

# 静默刷新两颗状态胶囊 (不写日志; 安装进行中跳过, 避免探测卡 UI)
function Update-Chips {
    if ($form.IsDisposed) { return }
    if (-not $btnInstall.Enabled) { return }
    try {
        $d = Get-DaemonStatus
        if ($d.Paused) { Set-Chip $chipDaemon '守护 已暂停' $cOrangeFg $cOrangeBg }
        elseif ($d.Alive) { Set-Chip $chipDaemon '守护 运行中' $cGreenFg $cGreenBg }
        elseif ($d.TaskKnown) { Set-Chip $chipDaemon '守护 未活动' $cOrangeFg $cOrangeBg }
        else { Set-Chip $chipDaemon '守护 未安装' $cGrayFg $cGrayBg }

        $script:lastNetOk = Test-NetQuick
        if ($lastNetOk) {
            Set-Chip $chipNet '网络 已连通' $cGreenFg $cGreenBg
            $script:lastPortalOk = $null
        } else {
            $script:lastPortalOk = Test-PortalQuick
            if ($null -eq $lastPortalOk) { Set-Chip $chipNet '网络 未知' $cGrayFg $cGrayBg }
            elseif ($lastPortalOk) { Set-Chip $chipNet '网络 未认证' $cOrangeFg $cOrangeBg }
            else { Set-Chip $chipNet '网络 不通' $cRedFg $cRedBg }
        }
        Update-PauseButton
        Reposition-Chips
    } catch { }
}

# 按当前标志文件刷新暂停按钮文字
function Update-PauseButton {
    if ($form.IsDisposed) { return }
    try { $btnPause.Text = if (Test-Path $pauseFlagPath) { '恢复联网' } else { '暂停联网' } } catch { }
    Reposition-Chips
}

$rtb = New-Object System.Windows.Forms.RichTextBox
$rtb.Left = (S 26); $rtb.Top = (S 620); $rtb.Width = ($W - (S 52)); $rtb.Height = (S 150)
$rtb.ReadOnly = $true
$rtb.BackColor = $C_LOG_BG
$rtb.ForeColor = [System.Drawing.Color]::FromArgb(206, 212, 224)
$rtb.BorderStyle = 'None'
$rtb.Font = [System.Drawing.Font]::new($FF_MONO, (FS 10), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
$rtb.ScrollBars = 'Vertical'
$form.Controls.Add($rtb)
Set-RoundRegion $rtb (S 8)

# ---- 右键菜单: 导出诊断包(脱敏日志 + 配置摘要 + 系统信息), 便于反馈问题 ----
$rtbMenu = New-Object System.Windows.Forms.ContextMenuStrip
$miExport = New-Object System.Windows.Forms.ToolStripMenuItem
$miExport.Text = '导出诊断包（反馈问题用）'
$miExport.Add_Click({
    if ($form.IsDisposed) { return }
    try {
        $dlg = New-Object System.Windows.Forms.SaveFileDialog
        $dlg.FileName = "KMCC诊断包_$(Get-Date -Format 'yyyyMMdd_HHmm').zip"
        $dlg.Filter = 'ZIP 压缩包|*.zip'
        if ($dlg.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }
        $tmp = Join-Path $env:TEMP ('kmcc_diag_' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null
        $acct = [string]$existing['Account']
        $logp = Join-Path $InstallDir 'campus-autologin.log'
        if (Test-Path $logp) {
            $content = Get-Content $logp -Raw -Encoding UTF8
            if ($acct) { $content = $content.Replace($acct, '***') }
            Set-Content -Path (Join-Path $tmp 'campus-autologin.log') -Value $content -Encoding UTF8
        }
        if (Test-Path $cfgPath) {
            try {
                $c = Get-Content $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($c.Account) { $c.Account = '***' }
                if ($c.Password) { $c.Password = 'dpapi:***' }
                $c | ConvertTo-Json | Set-Content -Path (Join-Path $tmp 'config-summary.json') -Encoding UTF8
            } catch { }
        }
        $sp = Join-Path $InstallDir 'runtime-state.json'
        if (Test-Path $sp) { Copy-Item $sp (Join-Path $tmp 'runtime-state.json') -Force }
        $sys = @(
            '导出时间: ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'),
            '软件版本: ' + $AppVersion,
            '系统版本: ' + [Environment]::OSVersion.VersionString,
            'PowerShell: ' + $PSVersionTable.PSVersion,
            '安装目录: ' + $InstallDir
        ) -join "`r`n"
        Set-Content -Path (Join-Path $tmp 'system.txt') -Value $sys -Encoding UTF8
        Compress-Archive -Path (Join-Path $tmp '*') -DestinationPath $dlg.FileName -Force
        Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
        Log "✓ 诊断包已导出: $($dlg.FileName)" 'ok'
        Log '  可直接把这个 zip 发给开发者定位问题（账号与密码已脱敏）' 'info'
    } catch {
        if (-not $form.IsDisposed) { Log "✗ 导出失败: $($_.Exception.Message)" 'err' }
    }
})
[void]$rtbMenu.Items.Add($miExport)
$rtb.ContextMenuStrip = $rtbMenu

# ---- 底部 ----
$lblVer = New-Object System.Windows.Forms.Label
$lblVer.Text = "$AppVersion  ·  Dr.COM  ·  Win10/11"
$lblVer.Left = (S 26); $lblVer.Top = (S 822); $lblVer.Width = ($W - (S 52)); $lblVer.Height = (S 22)
$lblVer.Font = [System.Drawing.Font]::new($FF_UI, (FS 9), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
$lblVer.UseCompatibleTextRendering = $true
$lblVer.ForeColor = $C_DIM
$lblVer.TextAlign = 'MiddleCenter'
$form.Controls.Add($lblVer)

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
        $wc = New-Object System.Net.WebClient
        $wc.Headers.Add('User-Agent', 'KMCC-Updater')
        $wc.Headers.Add('Accept', 'application/vnd.github+json')
        $wc.Proxy = $null
        # 关键: DownloadString 在 PS5.1 会按系统 GBK 解码 UTF-8 响应, 中文 release 内容变乱码导致 JSON 解析失败
        #       改用 DownloadData 拿字节流, 显式 UTF-8 解码
        $script:updateTask = $wc.DownloadDataTaskAsync("https://api.github.com/repos/$updateRepo/releases/latest")
    } catch { $script:updateDone = $true }
}

# 由定时器轮询异步结果: 有新版则提示(每个版本只提示一次)
function Test-UpdateResult {
    if ($script:updateDone) { return }
    if ($null -eq $script:updateTask) { return }
    if (-not $script:updateTask.IsCompleted) { return }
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
        Set-Step 50 '下载新版本...'
        Start-Progress
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $wc = New-Object System.Net.WebClient
        $wc.Headers.Add('User-Agent', 'KMCC-Updater')
        $wc.Proxy = $null
        $dl = $wc.DownloadFileTaskAsync($asset.Url, $tmp)
        while (-not $dl.IsCompleted) {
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
        if (-not $form.IsDisposed) { $form.Close() }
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
    try {
        $color = switch ($level) {
            'ok'   { $C_OK }
            'warn' { $C_WARN }
            'err'  { $C_ERR }
            'info' { $C_INFO }
            default { [System.Drawing.Color]::FromArgb(196, 202, 214) }
        }
        $rtb.SelectionStart = $rtb.TextLength
        $rtb.SelectionColor = $C_DIM
        $rtb.AppendText("[$(Get-Date -Format 'HH:mm:ss')] ")
        $rtb.SelectionColor = $color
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
    $script:installStart = [DateTime]::Now
    $user = $tbUser.Text.Trim()
    $pwd = $tbPwd.Text
    if (-not $user) { Log '请填写上网账号' 'err'; return }
    if (-not $pwd) { Log '请填写上网密码' 'err'; return }
    $btnInstall.Enabled = $false
    $btnInstall.Text = '安 装 中 ...'
    $btnInstall.BackColor = [System.Drawing.Color]::FromArgb(148, 162, 182)
    Start-Progress
    # 重新安装 = 明确要求恢复联网, 清掉可能存在的暂停标志
    Remove-Item $pauseFlagPath -Force -ErrorAction SilentlyContinue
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
        Log '开始安装' 'info'
        Set-Step 10 '探测门户地址...'

        # 1. 门户: 其他=手填 > 预设 > 自动探测
        $portal = ''
        if ($isOther) { $portal = $tbOther.Text.Trim() }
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
        if ($portal -notmatch '^https?://') { $portal = 'http://' + $portal }
        Log "✓ 门户地址  $portal" 'ok'

        # 2. WiFi: 仅"当前在校(门户可达)"时才采用自动识别的SSID
        #    否则用户在家/宿舍连个人WiFi安装时, 会把个人WiFi名误写成"校园WiFi"(导致开机兜底连错网)
        $ssid = Get-CurrentWifiSsid
        if ($ssid -and $ssid -ne $preset.Wifi) {
            $portalOkNow = Test-PortalQuick
            if (-not $portalOkNow) {
                Log "· 当前连接的是「$ssid」(非校园网环境), 校园WiFi名使用校区预设值" 'info'
                $ssid = $preset.Wifi
            }
        }
        if (-not $ssid) { $ssid = $preset.Wifi }
        if ($ssid) { Log "✓ 校园WiFi  $ssid（检测到即强制自动连接）" 'ok' }
        else { Log '· 未检测到无线连接（可能是有线网）' }

        # 3. 认证方式: 自动探测 > 预设
        Set-Step 25 '识别认证参数...'
        Log '→ 正在识别认证方式 ...'
        $ap = Detect-AuthParams $portal
        if (-not $ap.Ok) {
            $ap.Mode = $preset.Mode; $ap.Pid = $preset.Pid; $ap.Calg = $preset.Calg
            Log '· 未读到参数，使用预设值' 'warn'
        } else {
            Log "✓ 认证方式  $($ap.Mode)  (pid=$($ap.Pid), calg=$($ap.Calg))" 'ok'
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
        if ($ipRegex) { Log "✓ 校园网段  $ipRegex" 'ok' }
        else { Log '· 未取到 IP，按门户可达判断' }

        # 4.5 探测目标自动优选(实测延迟, 换网络环境自适应)
        Set-Step 38 '优选探测目标...'
        Log '→ 正在实测各探测目标延迟 ...'
        $probeSel = Select-BestProbeHosts
        Log "✓ 探测目标  $($probeSel.Detail)" 'ok'

        # 5. 写配置
        Set-Step 40 '写入配置...'
        if (-not (Test-Path $InstallDir)) { New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null }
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
        $cfg | ConvertTo-Json | Set-Content -Path $cfgPath -Encoding UTF8
        # 刷新内存中的配置回显(供诊断包脱敏、后续操作使用)
        $existing['Account'] = $user
        $existing['Password'] = $cfg['Password']
        $existing['PortalUrl'] = $portal
        $existing['SchoolName'] = $preset.Name
        Log '✓ 配置已写入' 'ok'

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
                Log '✗ 已取消管理员授权（UAC 点了否），安装中止' 'err'
                return
            }
        }
        # 轮询等待提权脚本结束, 期间 DoEvents 保持界面响应, 进度条 55%→85% 缓慢推进
        while (-not $p.HasExited) {
            [System.Windows.Forms.Application]::DoEvents()
            if ($script:stepPct -lt 85) { Set-Step ($script:stepPct + 1) $null }
            Start-Sleep -Milliseconds 150
        }
        # 等待期间窗口可能已被用户关闭: 安装子进程会独立完成, 界面流程到此为止
        if ($form.IsDisposed) { return }
        if ($p.ExitCode -ne 0) {
            Log '✗ 开机任务安装失败（详见安装目录 install-log.txt）' 'err'
            Log '  可截图 install-log.txt 内容反馈' 'warn'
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
            Log "✓ 安装完成，网络已连通（总耗时 ${elapsed} 秒）" 'ok'
            Log '  提示: 以后修改密码后重新打开本软件一键安装即可, 配置自动保留' 'ok'
            Log '  掉线后约 0.45 秒自动重连，游戏不断线' 'ok'
            if (-not $form.IsDisposed) {
                [System.Windows.Forms.MessageBox]::Show("安装完成！`n`n开机自动联网，掉线约 0.45 秒自动重连。`n建议重启一次验证。`n`n小提示：以后如果修改了校园网密码，再次打开本软件，输入新密码后点一键安装即可——安装会自动停掉并替换旧版本，你的其他配置会原样保留。", '完成', 'OK', 'Information') | Out-Null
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
                Log '⚠ 已安装，但暂时未能上网' 'warn'
                Log '  门户可达、公网不通 → 多半是账号或密码不对，或设备数已满' 'warn'
                Log '  核对账号密码后重新"一键安装"；密码错误时会有弹窗提示' 'warn'
            } else {
                Log '⚠ 已安装，但当前未检测到校园网' 'warn'
                Log '  请先连上校园网 WiFi（或插网线），再打开本软件重新"一键安装"' 'warn'
            }
        }
    } catch {
        if (-not $form.IsDisposed) { Log "✗ 出错: $($_.Exception.Message)" 'err' }
    } finally {
        if (-not $form.IsDisposed) {
            Stop-Progress
            Update-Chips   # 安装结束后立即刷新状态胶囊, 不等 20 秒定时器
        }
    }
})

# ---- 守护胶囊点击: 弹出状态详情 (任务/心跳/上次运行/最近日志) ----
$chipDaemon.Add_Click({
    if ($form.IsDisposed) { return }
    try {
        Update-Chips
        $d = Get-DaemonStatus
        $st = if ($d.Paused) { '已暂停 (点"恢复联网"结束, 12小时后自动恢复)' }
              elseif ($d.Alive) { '运行中 ✓ (心跳: ' + $d.Heartbeat + ')' }
              elseif ($d.TaskKnown) { '已注册但未活动 — 守护进程可能被手动关闭, 点"一键安装"重新启动' }
              else { '未安装 — 填好账号密码点"一键安装"即可' }
        $lines = @('● 运行状态: ' + $st)
        # 守护活着/暂停中 = 任务链路必然存在; 只有守护不活动且查询确认无任务才报未注册
        # (计划任务查询在非管理员/受限环境下有盲区, 查询失败不能当作未注册的证据)
        $taskTxt = if ($d.TaskKnown) { '已注册' + $(if ($d.TaskState) { ' (状态: ' + $d.TaskState + ')' }) }
                   elseif ($d.Alive) { '已注册 ✓ (守护运行中)' }
                   elseif ($d.Paused) { '已注册 (守护已暂停)' }
                   else { '未注册' }
        $lines += '● 开机任务: ' + $taskTxt
        if ($d.LastRun) { $lines += '● 上次运行: ' + $d.LastRun + '   结果码: ' + $d.LastResult + ' ' + $d.LastTag }
        # 今日连接质量(守护心跳写入)
        try {
            $sp2 = Join-Path $InstallDir 'runtime-state.json'
            if (Test-Path $sp2) {
                $sj = Get-Content $sp2 -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($null -ne $sj.DropsToday) {
                    $avgTxt = if ([int]$sj.AvgGrabMs -gt 0) { "平均抢回 $($sj.AvgGrabMs)ms" } else { '暂无抢回记录' }
                    $lines += '● 今日掉线: ' + [int]$sj.DropsToday + ' 次   ' + $avgTxt
                }
            }
        } catch { }
        $tail = Get-Content (Join-Path $InstallDir 'campus-autologin.log') -Tail 5 -Encoding UTF8 -ErrorAction SilentlyContinue
        if ($tail) { $lines += ''; $lines += '—— 守护日志最近 5 行 ——'; $lines += @($tail) }
        [System.Windows.Forms.MessageBox]::Show(($lines -join "`r`n"), '守护状态详情', 'OK', 'Information') | Out-Null
    } catch { }
})

# ---- 网络胶囊点击: 弹出网络诊断 ----
$chipNet.Add_Click({
    if ($form.IsDisposed) { return }
    try {
        Update-Chips
        $net = if ($null -ne $script:lastNetOk) { $lastNetOk } else { Test-NetQuick }
        $por = $script:lastPortalOk
        $portalAddr = ''
        try {
            $cpath = Join-Path $InstallDir 'config.json'
            if (Test-Path $cpath) { $portalAddr = [string]((Get-Content $cpath -Raw -Encoding UTF8 | ConvertFrom-Json).PortalUrl) }
        } catch { }
        $lines = @()
        $lines += '● 公网探测 (223.5.5.5:53): ' + $(if ($net) { '通 ✓' } else { '不通 ✗' })
        if ($portalAddr) { $lines += '● 门户探测 (' + $portalAddr + '): ' + $(if ($null -ne $por -and $por) { '通 ✓' } elseif ($null -ne $por) { '不通 ✗' } else { '未测' }) }
        if ($net) { $lines += ''; $lines += '结论: 已联网, 一切正常' }
        elseif ($null -ne $por -and $por) { $lines += ''; $lines += '结论: 门户可达但上不了网 → 多半是账号密码不对或设备数已满, 核对后重新"一键安装"' }
        else { $lines += ''; $lines += '结论: 未连上校园网 → 请先连接校园网 WiFi 或网线' }
        [System.Windows.Forms.MessageBox]::Show(($lines -join "`r`n"), '网络诊断', 'OK', 'Information') | Out-Null
    } catch { }
})

# ---- 暂停/恢复自动联网 (写标志文件, 无需管理员; 守护进程2秒内响应) ----
$btnPause.Add_Click({
    if ($form.IsDisposed) { return }
    try {
        if (Test-Path $pauseFlagPath) {
            Remove-Item $pauseFlagPath -Force -ErrorAction SilentlyContinue
            Log '✓ 已恢复自动联网：守护进程数秒内回到看护状态' 'ok'
        } else {
            if (-not (Test-Path $InstallDir)) { New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null }
            @{ PausedAt = (Get-Date -Format 'o') } | ConvertTo-Json | Set-Content -Path $pauseFlagPath -Encoding UTF8
            Log '⏸ 已暂停自动联网：不再登录/抢回，12小时后自动恢复（防忘记）' 'warn'
            Log '  随时点"恢复联网"结束暂停'
        }
        Update-PauseButton
        Update-Chips
    } catch { Log "✗ 操作失败: $($_.Exception.Message)" 'err' }
})

# ---- 一键卸载 (确认 → 提权运行 uninstall.ps1 → 报告结果) ----
$btnUninstall.Add_Click({
    if ($form.IsDisposed) { return }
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
            if ($script:stepPct -lt 85) { Set-Step ($script:stepPct + 1) $null }
            Start-Sleep -Milliseconds 150
        }
        if ($form.IsDisposed) { return }
        if ($p.ExitCode -eq 0) {
            Set-Step 100 '卸载完成 ✓'
            Log '✓ 已彻底卸载：开机任务 / 守护进程 / 启动项 / 程序文件 / 账号密码配置 全部清除' 'ok'
            Log '  感谢使用，再见！' 'ok'
            [System.Windows.Forms.MessageBox]::Show('已彻底卸载完成，感谢使用！', '卸载完成', 'OK', 'Information') | Out-Null
            $form.Close()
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
Log '填好账号密码后点"一键安装"即可。顶部胶囊实时显示守护与网络状态, 点击可看详情'
if ($script:pwdUndecryptable) {
    Log '⚠ 检测到配置文件来自其他电脑(密码已加密绑定本机), 请重新输入上网密码后一键安装' 'warn'
}

try { Add-Content $bootLog '4-before-show' } catch { }
$form.WindowState = [System.Windows.Forms.FormWindowState]::Normal
$form.ShowInTaskbar = $true
# ---- 窗口视觉: 圆角 + 系统阴影 + 淡入(不改变任何布局尺寸) ----
try {
    Set-RoundRegion $form (S 14)
    Add-Type -TypeDefinition 'using System;using System.Runtime.InteropServices;public class DwmShadow{[StructLayout(LayoutKind.Sequential)]public struct MARGINS{public int cxLeftWidth;public int cxRightWidth;public int cyTopHeight;public int cyBottomHeight;}[DllImport("dwmapi.dll")]public static extern int DwmExtendFrameIntoClientArea(IntPtr hwnd, ref MARGINS m);}' -ErrorAction SilentlyContinue
    $m = New-Object DwmShadow+MARGINS
    $m.cxLeftWidth = 1; $m.cxRightWidth = 1; $m.cyTopHeight = 1; $m.cyBottomHeight = 1
    [void][DwmShadow]::DwmExtendFrameIntoClientArea($form.Handle, [ref]$m)
} catch { }
# ---- 人体工学: Tab 键顺序 ----
try {
    $tbUser.TabIndex = 0; $tbPwd.TabIndex = 1; $cbCampus.TabIndex = 2
    $tbOther.TabIndex = 3; $chkAlways.TabIndex = 4; $btnInstall.TabIndex = 5
    $btnPause.TabIndex = 6; $btnUninstall.TabIndex = 7
} catch { }
Fit-Window
$form.Add_Shown({
    try { if ($tbUser.Text) { $tbPwd.Focus() } else { $tbUser.Focus() } } catch { }
})
$form.Opacity = 0.02
$form.Show()
$script:fadeTimer = New-Object System.Windows.Forms.Timer
$script:fadeTimer.Interval = 16
$script:fadeTimer.Add_Tick({
    if ($form.IsDisposed) { $script:fadeTimer.Stop(); return }
    $form.Opacity = [Math]::Min(1.0, $form.Opacity + 0.10)
    if ($form.Opacity -ge 1.0) { $script:fadeTimer.Stop() }
})
$script:fadeGuard = New-Object System.Windows.Forms.Timer
$script:fadeGuard.Interval = 2500
$script:fadeGuard.Add_Tick({ if (-not $form.IsDisposed) { $form.Opacity = 1.0 }; $script:fadeTimer.Stop(); $script:fadeGuard.Stop() })
$script:fadeTimer.Start()
$script:fadeGuard.Start()
$form.Activate()
$form.BringToFront()
try { Add-Content $bootLog ('5-shown visible=' + $form.Visible) } catch { }

# ---- 启动后: 大版本提示(0.9s) + 异步检查更新(1.5s) + 结果轮询定时器 ----
$script:startupTimer = New-Object System.Windows.Forms.Timer
$script:startupTimer.Interval = 900
$script:startupTimer.Add_Tick({
    $script:startupTimer.Stop()
    if ($form.IsDisposed) { return }
    Show-WhatIsNew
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
while ($form.Visible) {
    try {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 40
    } catch {
        try { Add-Content $bootLog ('loop-error: ' + $_.Exception.GetType().Name + ' ' + $_.Exception.Message) } catch { }
        break
    }
}
try { Add-Content $bootLog ('main-exit disposed=' + $form.IsDisposed + ' visible=' + $form.Visible) } catch { }
