#Requires -Version 5.1
<#
  KMCC校园网无感连接 - 图形配置向导
  支持昆明城市学院多校区; 同 Dr.COM 服务商其他学校可切换校区或自动探测。
  支持高 DPI 清晰显示; 只需填账号密码, 其余自动检测。
#>
param([string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'CampusAutoLogin'))

$ErrorActionPreference = 'Stop'
$bootLog = Join-Path $env:TEMP 'campus_ui_boot.txt'
try { "[$(Get-Date -Format 'HH:mm:ss')] 1-boot" | Set-Content $bootLog -Encoding UTF8 } catch { }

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
$AppVersion = 'v1.1.5'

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
$C_PRIMARY = [System.Drawing.Color]::FromArgb(0, 118, 214)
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
    $wrap.BackColor = [System.Drawing.Color]::White
    $rpad = if ($showEye) { 48 } else { 14 }
    $wrap.Padding = New-Object System.Windows.Forms.Padding -ArgumentList (S 14),(S 11),(S $rpad),0
    $wrap.Add_Paint({
        param($s, $e)
        $pen = New-Object System.Drawing.Pen -ArgumentList $C_LINE,1
        $e.Graphics.DrawRectangle($pen, 0, 0, $s.Width - 1, $s.Height - 1)
        $pen.Dispose()
    })
    $form.Controls.Add($wrap)

    $tb = New-Object System.Windows.Forms.TextBox
    $tb.BorderStyle = 'None'
    $tb.Dock = 'Fill'
    $tb.Text = $value
    $tb.Font = [System.Drawing.Font]::new($FF_UI, (FS 12), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
    $tb.BackColor = [System.Drawing.Color]::White
    $tb.ForeColor = $C_TEXT
    if ($isPwd) { $tb.UseSystemPasswordChar = $true }
    $wrap.Controls.Add($tb)

    if ($showEye) {
        $script:pwdVisible = $false
        $eye = New-Object System.Windows.Forms.Panel
        $eye.Left = $wrap.Width - (S 44); $eye.Top = (S 6)
        $eye.Width = (S 34); $eye.Height = (S 34)
        $eye.BackColor = [System.Drawing.Color]::White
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
$tbPwd  = New-Field '上网密码' (S 190) $existing['Password'] $true $true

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
$chkAlways.Text = '开机自动重连校园网'
$chkAlways.Left = (S 26); $chkAlways.Top = ($chkAlwaysY); $chkAlways.Width = ($W - (S 52)); $chkAlways.Height = (S 24)
$chkAlways.Checked = $true
$chkAlways.Font = [System.Drawing.Font]::new($FF_UI, (FS 11), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
$chkAlways.UseCompatibleTextRendering = $true
$chkAlways.ForeColor = $C_TEXT
$chkAlways.Cursor = 'Hand'
$form.Controls.Add($chkAlways)

$lblAlwaysTip = New-Object System.Windows.Forms.Label
$lblAlwaysTip.Text = "勾选后：每次开机都自动重连校园网并完成认证，稳定不掉线`n不勾选：按关机前的网络智能决策——上次连什么就恢复什么（适合宿舍另有个人热点 / 路由器的同学）"
$lblAlwaysTip.Left = (S 30); $lblAlwaysTip.Top = ($chkTipY); $lblAlwaysTip.Width = ($W - (S 60)); $lblAlwaysTip.Height = (S 100)
$lblAlwaysTip.ForeColor = $C_DIM
$lblAlwaysTip.Font = [System.Drawing.Font]::new($FF_UI, (FS 9), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
$lblAlwaysTip.UseCompatibleTextRendering = $true
$form.Controls.Add($lblAlwaysTip)

# 回显: 已有配置中的开机策略
if ($existing.ContainsKey('BootWifiAlwaysConnect')) {
    $chkAlways.Checked = (($existing['BootWifiAlwaysConnect'] -eq 'True') -or ($existing['BootWifiAlwaysConnect'] -eq 'true'))
}

# 初始回显: 若选中"其他", 同步输入框内容与可见性
if ($cbCampus.SelectedIndex -eq 2) {
    $tbOther.Text = [string]$existing['PortalUrl']
    $tbOther.Visible = $true
    $lblOtherTip.Visible = $true
}

$cbCampus.Add_SelectedIndexChanged({
    if ($form.IsDisposed) { return }
    $isOther = ($cbCampus.SelectedIndex -eq 2)
    $tbOther.Visible = $isOther
    $lblOtherTip.Visible = $isOther
    if ($isOther) {
        $btnInstall.Top  = (S 536)
        $lblLog.Top      = (S 636)
        $rtb.Top         = (S 666)
        $lblVer.Top      = (S 906)
        $form.Height     = (S 936)
    } else {
        $btnInstall.Top  = (S 454)
        $lblLog.Top      = (S 552)
        $rtb.Top         = (S 582)
        $lblVer.Top      = (S 822)
        $form.Height     = (S 852)
    }
    $btnCheck.Top = $lblLog.Top
    $btnPause.Top = $lblLog.Top
    $btnUninstall.Top = $lblLog.Top
})

$btnInstall.Left = (S 26); $btnInstall.Top = (S 454); $btnInstall.Width = ($W - (S 52)); $btnInstall.Height = (S 48)

$progress = New-Object System.Windows.Forms.ProgressBar
$progress.Style = 'Marquee'
$progress.MarqueeAnimationSpeed = 25
$progress.Left = (S 26); $progress.Top = (S 512); $progress.Width = ($W - (S 52)); $progress.Height = (S 8)
$progress.Visible = $false
$form.Controls.Add($progress)

function Start-Progress {
    if ($form.IsDisposed) { return }
    $script:progress.Visible = $true
    $script:btnInstall.Enabled = $false
    # 安装期间锁定输入, 防止中途切换校区/改配置造成界面与实际配置不一致
    foreach ($c in @($tbUser, $tbPwd, $cbCampus, $chkAlways, $tbOther, $btnCheck, $btnPause, $btnUninstall)) { try { $c.Enabled = $false } catch { } }
}
function Stop-Progress  {
    if ($form.IsDisposed) { return }
    $script:progress.Visible = $false
    $script:btnInstall.Enabled = $true
    foreach ($c in @($tbUser, $tbPwd, $cbCampus, $chkAlways, $tbOther, $btnCheck, $btnPause, $btnUninstall)) { try { $c.Enabled = $true } catch { } }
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

# ---- 日志区 ----
$lblLog = New-Object System.Windows.Forms.Label
$lblLog.Text = '运行日志'
$lblLog.Left = (S 30); $lblLog.Top = (S 552); $lblLog.Width = (S 70); $lblLog.Height = (S 30); $lblLog.TextAlign = 'MiddleLeft'
$lblLog.Font = [System.Drawing.Font]::new($FF_UI, (FS 10), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
$lblLog.UseCompatibleTextRendering = $true
$lblLog.ForeColor = $C_MUTED
$form.Controls.Add($lblLog)

# ---- 状态/暂停/卸载按钮 (与"运行日志"同一行靠右; 卸载为红色以示破坏性) ----
function New-LinkButton([string]$text, [System.Drawing.Color]$fore, [int]$rightOffset) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text
    $b.FlatStyle = 'Flat'
    $b.FlatAppearance.BorderSize = 0
    $b.BackColor = $C_BG
    $b.ForeColor = $fore
    $b.Font = [System.Drawing.Font]::new($FF_UI, (FS 10), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
    $b.UseCompatibleTextRendering = $true
    $b.Cursor = 'Hand'
    $b.Size = New-Object System.Drawing.Size -ArgumentList ((S 85), (S 26))
    $b.Top = $lblLog.Top
    $b.Left = $W - (S 26) - (S 85) - $rightOffset
    $b.TextAlign = 'MiddleRight'
    $form.Controls.Add($b)
    return $b
}
$btnCheck      = New-LinkButton '检查状态' $C_PRIMARY ((S 85) + (S 10) + (S 85) + (S 10))
$btnPause      = New-LinkButton '暂停联网' $C_PRIMARY ((S 85) + (S 10))
$btnUninstall  = New-LinkButton '一键卸载' ([System.Drawing.Color]::FromArgb(200, 60, 60)) 0

# 按当前标志文件刷新暂停按钮文字
function Update-PauseButton {
    if ($form.IsDisposed) { return }
    try { $btnPause.Text = if (Test-Path $pauseFlagPath) { '恢复联网' } else { '暂停联网' } } catch { }
}

$rtb = New-Object System.Windows.Forms.RichTextBox
$rtb.Left = (S 26); $rtb.Top = (S 582); $rtb.Width = ($W - (S 52)); $rtb.Height = (S 170)
$rtb.ReadOnly = $true
$rtb.BackColor = $C_LOG_BG
$rtb.ForeColor = [System.Drawing.Color]::FromArgb(206, 212, 224)
$rtb.BorderStyle = 'None'
$rtb.Font = [System.Drawing.Font]::new($FF_MONO, (FS 10), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
$rtb.ScrollBars = 'Vertical'
$form.Controls.Add($rtb)
Set-RoundRegion $rtb (S 8)

# ---- 底部 ----
$lblVer = New-Object System.Windows.Forms.Label
$lblVer.Text = "$AppVersion  ·  Dr.COM  ·  Win10/11"
$lblVer.Left = (S 26); $lblVer.Top = (S 822); $lblVer.Width = ($W - (S 52)); $lblVer.Height = (S 22)
$lblVer.Font = [System.Drawing.Font]::new($FF_UI, (FS 9), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
$lblVer.UseCompatibleTextRendering = $true
$lblVer.ForeColor = $C_DIM
$lblVer.TextAlign = 'MiddleCenter'
$form.Controls.Add($lblVer)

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
        try { [System.Windows.Forms.Application]::DoEvents() } catch { }
    } catch { }
}

# ================= 一键安装 =================
$btnInstall.Add_Click({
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

        # 2. WiFi: 自动识别 > 预设
        $ssid = Get-CurrentWifiSsid
        if (-not $ssid) { $ssid = $preset.Wifi }
        if ($ssid) { Log "✓ 校园WiFi  $ssid（开机自动重连）" 'ok' }
        else { Log '· 未检测到无线连接（可能是有线网）' }

        # 3. 认证方式: 自动探测 > 预设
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

        # 5. 写配置
        if (-not (Test-Path $InstallDir)) { New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null }
        $cfg = [ordered]@{
            SchoolName     = $preset.Name
            PortalUrl      = $portal
            Account        = $user
            Password       = $pwd
            PasswordMode   = $ap.Mode
            AuthPid        = $ap.Pid
            Calg           = $ap.Calg
            AccountSuffix  = ''
            CampusWifiSsid = $ssid
            BootWifiAlwaysConnect = $chkAlways.Checked
            CampusIpRegex  = $ipRegex
            ProbeHosts     = @('223.5.5.5','114.114.114.114','119.29.29.29')
            ProbePort      = 53
            ProbeTimeoutMs = 500
            OnlineCheckSec = 0.2
            FastRetryGap   = 0.3
        }
        $cfg | ConvertTo-Json | Set-Content -Path $cfgPath -Encoding UTF8
        Log '✓ 配置已写入' 'ok'

        # 6. 安装自启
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
        # 轮询等待提权脚本结束, 期间 DoEvents 保持界面响应(进度条持续流动)
        while (-not $p.HasExited) {
            [System.Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 150
        }
        # 等待期间窗口可能已被用户关闭: 安装子进程会独立完成, 界面流程到此为止
        if ($form.IsDisposed) { return }
        if ($p.ExitCode -ne 0) {
            Log '✗ 开机任务安装失败（详见安装目录 install-log.txt）' 'err'
            Log '  可截图 install-log.txt 内容反馈' 'warn'
            return
        }

        # 7. 验证 (等待期用 DoEvents 保持界面响应, 进度条持续流动)
        Log '→ 正在验证联网 ...'
        for ($wv = 0; $wv -lt 50; $wv++) {
            [System.Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 100
        }
        $netOk = $false
        try {
            $tcp = New-Object System.Net.Sockets.TcpClient
            $iar = $tcp.BeginConnect('223.5.5.5', 53, $null, $null)
            $netOk = $iar.AsyncWaitHandle.WaitOne(1500) -and $tcp.Connected
            $tcp.Close()
        } catch { }
        if ($netOk) {
            Log '✓ 安装完成，网络已连通' 'ok'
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
            $btnInstall.Enabled = $true
            $btnInstall.Text = '一 键 安 装'
            $btnInstall.BackColor = $C_PRIMARY
        }
    }
})

# ---- 检查运行状态 (读任务状态+守护日志, 无需管理员) ----
$btnCheck.Add_Click({
    if ($form.IsDisposed) { return }
    try {
        Log '→ 正在检查运行状态 ...'
        $t = Get-ScheduledTask -TaskName 'CampusAutoLogin' -ErrorAction SilentlyContinue
        if ($null -eq $t) {
            Log '· 开机任务: 未安装——填好账号密码点"一键安装"即可' 'warn'
        } else {
            Log ("✓ 开机任务存在: State=" + $t.State) 'ok'
            if ($t.State -eq 'Running') { Log '✓ 守护进程运行中，校园网由它自动看护' 'ok' }
            else { Log '· 守护进程当前未运行（开机时自动拉起；点"一键安装"可立即启动）' 'warn' }
            try {
                $info = Get-ScheduledTaskInfo -TaskName 'CampusAutoLogin' -ErrorAction Stop
                $last = if ($info.LastRunTime -and $info.LastRunTime.Year -gt 2000) { $info.LastRunTime.ToString('MM-dd HH:mm') } else { '尚未运行过' }
                $res = [int]$info.LastTaskResult
                $tag = if ($res -eq 0) { '(正常)' } elseif ($res -eq 267009) { '(运行中)' } else { '(异常, 可截图反馈)' }
                Log ('  上次运行: ' + $last + '   结果码: ' + $res + ' ' + $tag)
            } catch { }
        }
        if (Test-Path $pauseFlagPath) {
            Log '⚠ 当前处于【暂停】状态：不会自动联网；点"恢复自动联网"结束（12小时后也会自动恢复）' 'warn'
        }
        if (Test-Path $daemonLogPath) {
            Log '--- 守护日志最近 3 行 ---'
            Get-Content $daemonLogPath -Tail 3 -Encoding UTF8 | ForEach-Object { if ($_) { Log ('  ' + $_) } }
        } else {
            Log '· 暂无守护日志（安装后生成）'
        }
        Update-PauseButton
    } catch { Log "✗ 状态检查失败: $($_.Exception.Message)" 'err' }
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
            Log '  随时点"恢复自动联网"结束暂停'
        }
        Update-PauseButton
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
        if (-not $form.IsDisposed) { Stop-Progress }
    }
})

Log "欢迎使用 KMCC校园网无感连接 $AppVersion" 'info'
Log '填好账号密码后点"一键安装"即可'

# ---- 打开即告知当前守护/暂停状态 (纯本地读取, 秒回) ----
try {
    $t0 = Get-ScheduledTask -TaskName 'CampusAutoLogin' -ErrorAction SilentlyContinue
    if ($null -eq $t0) { Log '当前守护: 未安装——填好账号密码点"一键安装"即可' }
    elseif ($t0.State -eq 'Running') { Log '当前守护: 运行中，校园网正在被自动看护' 'ok' }
    else { Log '当前守护: 已安装但未运行（开机自动拉起，或点"一键安装"立即启动）' 'warn' }
    if (Test-Path $pauseFlagPath) { Log '当前状态: 【暂停】中——不会自动联网，点"恢复自动联网"结束' 'warn' }
} catch { }

try { Add-Content $bootLog '4-before-show' } catch { }
$form.WindowState = [System.Windows.Forms.FormWindowState]::Normal
$form.ShowInTaskbar = $true
$form.Show()
$form.Activate()
$form.BringToFront()
try { Add-Content $bootLog ('5-shown visible=' + $form.Visible) } catch { }
while ($form.Visible) {
    [System.Windows.Forms.Application]::DoEvents()
    Start-Sleep -Milliseconds 40
}
