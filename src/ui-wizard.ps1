#Requires -Version 5.1
<#
  KMCC杨林校园网无感连接 - 图形配置向导
  针对昆明城市学院杨林校区优化; 同 Dr.COM 服务商其他校区可切换预设或自动探测。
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
$AppVersion = 'v1.1.0'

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
function FS([double]$v) { return [single]($v * $script:DPI) }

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
        Name    = '其他学校（自动探测）'
        Portal  = ''
        Wifi    = ''
        IpRegex = ''
        Pid     = '2'
        Calg    = '12345678'
        Mode    = 'md5'
    }
)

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
$form.Text = 'KMCC杨林校园网无感连接'
$form.Width = (S 520)
$form.Height = (S 700)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'None'
$form.BackColor = $C_BG
$form.Font = [System.Drawing.Font]::new($FF_UI, (FS 10))
$form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
Set-RoundRegion $form (S 14)
try { Add-Content $bootLog '3-form-created' } catch { }

$W = $form.ClientSize.Width

# ---- 渐变头部(文字与关闭按钮全部 Graphics 自绘, 避免 Label 透明渲染异常/裁切) ----
$header = New-Object System.Windows.Forms.Panel
$header.Left = 0; $header.Top = 0; $header.Width = $W; $header.Height = (S 104)
$header.Add_Paint({
    param($s, $e)
    $g = $e.Graphics
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
    $rect = [System.Drawing.Rectangle]::new(0, 0, $s.Width, $s.Height)
    $brush = [System.Drawing.Drawing2D.LinearGradientBrush]::new($rect, [System.Drawing.Color]::FromArgb(26, 72, 146), [System.Drawing.Color]::FromArgb(8, 140, 232), [single]15)
    $g.FillRectangle($brush, $rect)
    $brush.Dispose()
    $fTitle = [System.Drawing.Font]::new($FF_UI, (FS 15), [System.Drawing.FontStyle]::Bold)
    $fSub   = [System.Drawing.Font]::new($FF_UI, (FS 10))
    $bWhite = New-Object System.Drawing.SolidBrush -ArgumentList ([System.Drawing.Color]::White)
    $bSub   = New-Object System.Drawing.SolidBrush -ArgumentList ([System.Drawing.Color]::FromArgb(206, 226, 250))
    $g.DrawString('KMCC杨林校园网无感连接', $fTitle, $bWhite, [single](S 30), [single](S 12))
    $g.DrawString('昆明城市学院 · 杨林校区 · 开机自动认证', $fSub, $bSub, [single](S 32), [single](S 60))
    $fTitle.Dispose(); $fSub.Dispose(); $bWhite.Dispose(); $bSub.Dispose()
})
$form.Controls.Add($header)

# 关闭按钮(自绘 X, 不依赖字符渲染)
$btnClose = New-Object System.Windows.Forms.Panel
$btnClose.Left = ($W - (S 46)); $btnClose.Top = (S 12); $btnClose.Width = (S 30); $btnClose.Height = (S 30)
$btnClose.BackColor = [System.Drawing.Color]::FromArgb(30, 78, 152)
$btnClose.Cursor = 'Hand'
$btnClose.Add_Paint({
    param($s, $e)
    $g = $e.Graphics
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $pen = New-Object System.Drawing.Pen -ArgumentList ([System.Drawing.Color]::FromArgb(234, 242, 254)),([single](S 2))
    $m = (S 9)
    $g.DrawLine($pen, $m, $m, ($s.Width - $m), ($s.Height - $m))
    $g.DrawLine($pen, ($s.Width - $m), $m, $m, ($s.Height - $m))
    $pen.Dispose()
})
$btnClose.Add_MouseEnter({ $btnClose.BackColor = [System.Drawing.Color]::FromArgb(214, 66, 66); $btnClose.Invalidate() })
$btnClose.Add_MouseLeave({ $btnClose.BackColor = [System.Drawing.Color]::FromArgb(30, 78, 152); $btnClose.Invalidate() })
$btnClose.Add_Click({ $form.Close() })
$header.Controls.Add($btnClose)

$script:dragOffset = $null
$header.Add_MouseDown({
    param($s, $e)
    if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) { $script:dragOffset = $e.Location }
})
$header.Add_MouseMove({
    param($s, $e)
    if ($null -ne $script:dragOffset) {
        $form.Left = $form.Left + $e.X - $script:dragOffset.X
        $form.Top = $form.Top + $e.Y - $script:dragOffset.Y
    }
})
$header.Add_MouseUp({ $script:dragOffset = $null })

# ---- 输入区 ----
function New-Field([string]$caption, [int]$y, [string]$value, [bool]$isPwd) {
    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = $caption
    $lbl.Left = (S 30); $lbl.Top = $y; $lbl.Width = (S 280); $lbl.Height = (S 30); $lbl.TextAlign = 'MiddleLeft'
    $lbl.Font = [System.Drawing.Font]::new($FF_UI, (FS 10))
    $lbl.ForeColor = $C_MUTED
    $form.Controls.Add($lbl)

    $wrap = New-Object System.Windows.Forms.Panel
    $wrap.Left = (S 26); $wrap.Top = ($y + (S 28)); $wrap.Width = ($W - (S 52)); $wrap.Height = (S 46)
    $wrap.BackColor = [System.Drawing.Color]::White
    $wrap.Padding = New-Object System.Windows.Forms.Padding -ArgumentList (S 14),(S 11),(S 14),0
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
    $tb.Font = [System.Drawing.Font]::new($FF_UI, (FS 12))
    $tb.BackColor = [System.Drawing.Color]::White
    $tb.ForeColor = $C_TEXT
    if ($isPwd) { $tb.UseSystemPasswordChar = $true }
    $wrap.Controls.Add($tb)
    return $tb
}

$tbUser = New-Field '上网账号' (S 110) $existing['Account'] $false
$tbPwd  = New-Field '上网密码' (S 190) $existing['Password'] $true

# ---- 主按钮 ----
$btnInstall = New-Object System.Windows.Forms.Button
$btnInstall.Text = '一 键 安 装'
$btnInstall.Left = (S 26); $btnInstall.Top = (S 274); $btnInstall.Width = ($W - (S 52)); $btnInstall.Height = (S 48)
$btnInstall.FlatStyle = 'Flat'
$btnInstall.FlatAppearance.BorderSize = 0
$btnInstall.FlatAppearance.MouseOverBackColor = $C_PRIM_HO
$btnInstall.FlatAppearance.MouseDownBackColor = $C_PRIM_DN
$btnInstall.BackColor = $C_PRIMARY
$btnInstall.ForeColor = [System.Drawing.Color]::White
$btnInstall.Font = [System.Drawing.Font]::new($FF_UI, (FS 13), [System.Drawing.FontStyle]::Bold)
$btnInstall.UseCompatibleTextRendering = $true
$btnInstall.Cursor = 'Hand'
Set-RoundRegion $btnInstall (S 10)
$form.Controls.Add($btnInstall)

# ---- 日志区 ----
$lblLog = New-Object System.Windows.Forms.Label
$lblLog.Text = '运行日志'
$lblLog.Left = (S 30); $lblLog.Top = (S 334); $lblLog.Width = (S 280); $lblLog.Height = (S 30); $lblLog.TextAlign = 'MiddleLeft'
$lblLog.Font = [System.Drawing.Font]::new($FF_UI, (FS 10))
$lblLog.UseCompatibleTextRendering = $true
$lblLog.ForeColor = $C_MUTED
$form.Controls.Add($lblLog)

$rtb = New-Object System.Windows.Forms.RichTextBox
$rtb.Left = (S 26); $rtb.Top = (S 364); $rtb.Width = ($W - (S 52)); $rtb.Height = (S 170)
$rtb.ReadOnly = $true
$rtb.BackColor = $C_LOG_BG
$rtb.ForeColor = [System.Drawing.Color]::FromArgb(206, 212, 224)
$rtb.BorderStyle = 'None'
$rtb.Font = [System.Drawing.Font]::new($FF_MONO, (FS 10))
$rtb.ScrollBars = 'Vertical'
$form.Controls.Add($rtb)
Set-RoundRegion $rtb (S 8)

# ---- 高级设置(折叠) ----
$btnAdv = New-Object System.Windows.Forms.Button
$btnAdv.Text = '▸ 高级设置（切换学校 / 手动填门户）'
$btnAdv.Left = (S 26); $btnAdv.Top = (S 548); $btnAdv.Width = ($W - (S 52)); $btnAdv.Height = (S 30)
$btnAdv.FlatStyle = 'Flat'
$btnAdv.FlatAppearance.BorderSize = 0
$btnAdv.TextAlign = 'MiddleLeft'
$btnAdv.BackColor = $C_BG
$btnAdv.ForeColor = $C_MUTED
$btnAdv.Font = [System.Drawing.Font]::new($FF_UI, (FS 10))
$btnAdv.UseCompatibleTextRendering = $true
$btnAdv.Cursor = 'Hand'
$form.Controls.Add($btnAdv)

$pnlAdv = New-Object System.Windows.Forms.Panel
$pnlAdv.Left = (S 26); $pnlAdv.Top = (S 580); $pnlAdv.Width = ($W - (S 52)); $pnlAdv.Height = (S 84)
$pnlAdv.BackColor = $C_BG
$pnlAdv.Visible = $false
$form.Controls.Add($pnlAdv)

$lblPreset = New-Object System.Windows.Forms.Label
$lblPreset.Text = '学校预设'
$lblPreset.Left = 0; $lblPreset.Top = 0; $lblPreset.Width = (S 76); $lblPreset.Height = (S 24)
$lblPreset.Font = [System.Drawing.Font]::new($FF_UI, (FS 10))
$lblPreset.UseCompatibleTextRendering = $true
$lblPreset.ForeColor = $C_MUTED
$pnlAdv.Controls.Add($lblPreset)

$cbPreset = New-Object System.Windows.Forms.ComboBox
$cbPreset.Left = (S 80); $cbPreset.Top = 0; $cbPreset.Width = (S 300); $cbPreset.Height = (S 28)
$cbPreset.DropDownStyle = 'DropDownList'
$cbPreset.Font = [System.Drawing.Font]::new($FF_UI, (FS 10))
foreach ($p in $presets) { [void]$cbPreset.Items.Add($p.Name) }
$cbPreset.SelectedIndex = 0
$pnlAdv.Controls.Add($cbPreset)

$lblPortal = New-Object System.Windows.Forms.Label
$lblPortal.Text = '门户地址'
$lblPortal.Left = 0; $lblPortal.Top = (S 40); $lblPortal.Width = (S 76); $lblPortal.Height = (S 24)
$lblPortal.Font = [System.Drawing.Font]::new($FF_UI, (FS 10))
$lblPortal.UseCompatibleTextRendering = $true
$lblPortal.ForeColor = $C_MUTED
$pnlAdv.Controls.Add($lblPortal)

$tbPortal = New-Object System.Windows.Forms.TextBox
$tbPortal.Left = (S 80); $tbPortal.Top = (S 38); $tbPortal.Width = (S 300); $tbPortal.Height = (S 28)
$tbPortal.BorderStyle = 'FixedSingle'
$tbPortal.Font = [System.Drawing.Font]::new($FF_UI, (FS 10))
$pnlAdv.Controls.Add($tbPortal)

$lblTip = New-Object System.Windows.Forms.Label
$lblTip.Text = '留空 = 自动探测；也可从上方预设选择学校'
$lblTip.Left = (S 80); $lblTip.Top = (S 66); $lblTip.Width = (S 340); $lblTip.Height = (S 20)
$lblTip.ForeColor = $C_DIM
$lblTip.Font = [System.Drawing.Font]::new($FF_UI, (FS 9))
$lblTip.UseCompatibleTextRendering = $true
$pnlAdv.Controls.Add($lblTip)

$cbPreset.Add_SelectedIndexChanged({
    $p = $presets[$cbPreset.SelectedIndex]
    if ($p.Portal) { $tbPortal.Text = $p.Portal }
})

$btnAdv.Add_Click({
    $pnlAdv.Visible = -not $pnlAdv.Visible
    $btnAdv.Text = if ($pnlAdv.Visible) { '▾ 高级设置（切换学校 / 手动填门户）' } else { '▸ 高级设置（切换学校 / 手动填门户）' }
})

# ---- 底部 ----
$lblVer = New-Object System.Windows.Forms.Label
$lblVer.Text = "$AppVersion  ·  Dr.COM  ·  Win10/11"
$lblVer.Left = (S 26); $lblVer.Top = (S 670); $lblVer.Width = ($W - (S 52)); $lblVer.Height = (S 22)
$lblVer.Font = [System.Drawing.Font]::new($FF_UI, (FS 9))
$lblVer.UseCompatibleTextRendering = $true
$lblVer.ForeColor = $C_DIM
$lblVer.TextAlign = 'MiddleCenter'
$form.Controls.Add($lblVer)

# ---- 日志函数 ----
function Log([string]$msg, [string]$level) {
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
    [System.Windows.Forms.Application]::DoEvents()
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
    try {
        $preset = $presets[$cbPreset.SelectedIndex]
        Log '开始安装' 'info'

        # 1. 门户: 手填 > 预设 > 自动探测
        $portal = $tbPortal.Text.Trim()
        if (-not $portal) { $portal = $preset.Portal }
        if (-not $portal) {
            Log '→ 正在自动探测门户地址 ...'
            $portal = Find-PortalUrl
        }
        if (-not $portal) {
            Log '✗ 没能自动找到门户地址' 'warn'
            Log '  请展开"高级设置"，选择学校或粘贴认证页地址' 'warn'
            $pnlAdv.Visible = $true
            $btnAdv.Text = '▾ 高级设置（切换学校 / 手动填门户）'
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
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $setupTask | Out-Null
        } else {
            Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "' + $setupTask + '"') | Out-Null
        }

        # 7. 验证
        Log '→ 正在验证联网 ...'
        Start-Sleep -Seconds 5
        $netOk = $false
        try {
            $tcp = New-Object System.Net.Sockets.TcpClient
            $iar = $tcp.BeginConnect('223.5.5.5', 53, $null, $null)
            $netOk = $iar.AsyncWaitHandle.WaitOne(1500) -and $tcp.Connected
            $tcp.Close()
        } catch { }
        if ($netOk) {
            Log '✓ 安装完成，网络已连通' 'ok'
            Log '  掉线后约 0.45 秒自动重连，游戏不断线' 'ok'
            [System.Windows.Forms.MessageBox]::Show("安装完成！`n`n开机自动联网，掉线约 0.45 秒自动重连。`n建议重启一次验证。", '完成', 'OK', 'Information') | Out-Null
        } else {
            Log '⚠ 已安装，但当前未检测到联网' 'warn'
            Log '  请确认：已连校园网WiFi / 账号密码正确' 'warn'
        }
    } catch {
        Log "✗ 出错: $($_.Exception.Message)" 'err'
    } finally {
        $btnInstall.Enabled = $true
        $btnInstall.Text = '一 键 安 装'
        $btnInstall.BackColor = $C_PRIMARY
    }
})

Log "欢迎使用 KMCC杨林校园网无感连接 $AppVersion" 'info'
Log '填好账号密码后点"一键安装"即可'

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
