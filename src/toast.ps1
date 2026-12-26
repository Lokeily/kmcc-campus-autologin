#Requires -Version 5.1
<#
  连接状态提示窗 (Toast)
  - 屏幕右下角缓慢升起(缓动动画)
  - 约 10 秒后自动关闭; 点击任意位置立即关闭
  - 顶部细进度条显示剩余时间
  参数:
    -Title      标题文字
    -Message    正文
    -Kind       ok(绿) / warn(橙) / err(红)
    -DurationMs 显示时长(毫秒), 默认 10000
  由守护进程通过一次性交互计划任务投递到用户桌面(见 campus-autologin.ps1 Show-ToastNotification)
#>
param(
    [string]$Title = '',
    [string]$Message = '',
    [string]$Kind = 'ok',
    [int]$DurationMs = 10000,
    [string]$RequestFile = ''
)

$ErrorActionPreference = 'SilentlyContinue'
# 优先从守护写入的 JSON 请求文件读取(彻底避开跨会话中文参数编码问题)
if ($RequestFile -and (Test-Path $RequestFile)) {
    try {
        $req = Get-Content $RequestFile -Raw -Encoding UTF8 | ConvertFrom-Json
        $Title = [string]$req.Title
        $Message = [string]$req.Message
        $Kind = [string]$req.Kind
        if ($req.DurationMs) { $DurationMs = [int]$req.DurationMs }
        Remove-Item $RequestFile -Force -ErrorAction SilentlyContinue
    } catch { }
}
if (-not $Title) { $Title = '校园网已连接' }
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# 不抢焦点窗口: ShowWithoutActivation + WS_EX_NOACTIVATE (弹出时不打断用户正在做的事)
Add-Type -TypeDefinition @'
using System;
using System.Windows.Forms;
public class KmccToastForm : Form {
    protected override bool ShowWithoutActivation { get { return true; } }
    protected override CreateParams CreateParams {
        get { var cp = base.CreateParams; cp.ExStyle |= 0x08000000; return cp; }
    }
}
'@ -ReferencedAssemblies System.Windows.Forms, System.Drawing -WarningAction SilentlyContinue | Out-Null

# 单实例: 已有 Toast 在显示则静默退出, 避免叠窗
$createdNew = $false
$mtx = New-Object System.Threading.Mutex($true, 'Local\KMCC_Toast_SingleInstance', [ref]$createdNew)
if (-not $createdNew) { exit 0 }

# DPI 感知: 使用全物理像素坐标, 避免 WorkingArea 与窗口渲染坐标系不一致
# (不感知 DPI 时任务栏上方定位会偏移, 卡片压住任务栏)
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class KmccDpi {
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern uint GetDpiForSystem();
}
'@ | Out-Null
[void][KmccDpi]::SetProcessDPIAware()
$sysDpi = 96
try {
    $sysDpi = [int][KmccDpi]::GetDpiForSystem()
    if ($sysDpi -lt 96) { $sysDpi = 96 }
    if ($sysDpi -gt 384) { $sysDpi = 384 }
} catch { }
$dpi = $sysDpi / 96.0
function S([double]$v) { return [int][Math]::Round($v * $dpi) }

# ---- 配色 ----
switch ($Kind) {
    'warn' { $accent = [System.Drawing.Color]::FromArgb(217, 130, 15); $icon = '!' }
    'err'  { $accent = [System.Drawing.Color]::FromArgb(229, 72, 77);  $icon = '✕' }
    default { $accent = [System.Drawing.Color]::FromArgb(46, 168, 104); $icon = '✓' }
}
$bg      = [System.Drawing.Color]::FromArgb(30, 30, 34)
$fgTitle = [System.Drawing.Color]::FromArgb(245, 246, 248)
$fgBody  = [System.Drawing.Color]::FromArgb(168, 175, 188)
$track   = [System.Drawing.Color]::FromArgb(52, 54, 60)

$W = S 384
$H = S 118
$radius = S 14

# ---- 窗体 ----
$form = New-Object KmccToastForm
$form.Text = $Title
$form.FormBorderStyle = 'None'
$form.StartPosition = 'Manual'
$form.ShowInTaskbar = $false
$form.TopMost = $true
$form.BackColor = $bg
$form.Width = $W
$form.Height = $H
$form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
$form.DoubleBuffered = $true
$form.Opacity = 0

# 圆角区域
function Set-Round($ctrl, [int]$r) {
    try {
        $p = New-Object System.Drawing.Drawing2D.GraphicsPath
        $w = $ctrl.Width; $h = $ctrl.Height
        $d = $r * 2
        $p.AddArc(0, 0, $d, $d, 180, 90)
        $p.AddArc($w - $d - 1, 0, $d, $d, 270, 90)
        $p.AddArc($w - $d - 1, $h - $d - 1, $d, $d, 0, 90)
        $p.AddArc(0, $h - $d - 1, $d, $d, 90, 90)
        $p.CloseFigure()
        $ctrl.Region = New-Object System.Drawing.Region($p)
        $p.Dispose()
    } catch { }
}
Set-Round $form $radius

# ---- 左侧状态圆 + 符号 ----
$ico = New-Object System.Windows.Forms.Label
$ico.Text = $icon
$ico.TextAlign = 'MiddleCenter'
$ico.BackColor = $accent
$ico.ForeColor = [System.Drawing.Color]::White
$ico.Font = [System.Drawing.Font]::new('Segoe UI', [single](S 16), [System.Drawing.FontStyle]::Bold, [System.Drawing.GraphicsUnit]::Pixel)
$ico.Left = S 20; $ico.Top = S 26; $ico.Width = S 44; $ico.Height = S 44
$form.Controls.Add($ico)
Set-Round $ico (S 22)

# ---- 标题 ----
$lblTitle = New-Object System.Windows.Forms.Label
$lblTitle.Text = $Title
$lblTitle.AutoSize = $false
$lblTitle.Left = S 80; $lblTitle.Top = S 22; $lblTitle.Width = ($W - (S 104)); $lblTitle.Height = S 30
$lblTitle.ForeColor = $fgTitle
$lblTitle.Font = [System.Drawing.Font]::new('Microsoft YaHei UI', [single](S 14), [System.Drawing.FontStyle]::Bold, [System.Drawing.GraphicsUnit]::Pixel)
$lblTitle.UseCompatibleTextRendering = $true
$lblTitle.TextAlign = 'MiddleLeft'
$form.Controls.Add($lblTitle)

# ---- 正文(自动换行, 最多两行) ----
$lblMsg = New-Object System.Windows.Forms.Label
$lblMsg.Text = $Message
$lblMsg.AutoSize = $false
$lblMsg.Left = S 80; $lblMsg.Top = S 54; $lblMsg.Width = ($W - (S 104)); $lblMsg.Height = S 46
$lblMsg.ForeColor = $fgBody
$lblMsg.Font = [System.Drawing.Font]::new('Microsoft YaHei UI', [single](S 11), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
$lblMsg.UseCompatibleTextRendering = $true
$form.Controls.Add($lblMsg)

# ---- 顶部进度条(剩余时间) ----
$bar = New-Object System.Windows.Forms.Panel
$bar.BackColor = $accent
$bar.Left = S 18; $bar.Top = S 4; $bar.Height = S 3
$bar.Width = ($W - (S 36))
$form.Controls.Add($bar)

# ---- 点击任意位置关闭 ----
$close = { try { $form.Close() } catch { } }
$form.Add_Click($close)
$ico.Add_Click($close)
$lblTitle.Add_Click($close)
$lblMsg.Add_Click($close)

# ---- 定位: 右下角, 从屏幕下方缓慢升起 ----
$wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
$targetTop = $wa.Bottom - $H - (S 18)
$startTop  = $wa.Bottom + (S 8)
$form.Left = $wa.Right - $W - (S 18)
$form.Top  = $startTop

# ---- 升起动画: ease-out cubic, 约 480ms (同步淡入 0 -> 0.97) ----
$steps = 30
$script:animStep = 0
$anim = New-Object System.Windows.Forms.Timer
$anim.Interval = 16
$anim.Add_Tick({
    $script:animStep++
    $p = [Math]::Min(1.0, $script:animStep / $steps)
    $eased = 1.0 - [Math]::Pow(1.0 - $p, 3)
    $form.Top = [int]($startTop - ($startTop - $targetTop) * $eased)
    $form.Opacity = [Math]::Min(0.97, 0.1 + 0.87 * $eased)
    if ($p -ge 1.0) { $anim.Stop(); $form.Top = $targetTop; $form.Opacity = 0.97 }
})

# ---- 进度条递减(显示剩余时间) ----
$barTimer = New-Object System.Windows.Forms.Timer
$barTimer.Interval = 100
$barTimer.Add_Tick({
    $leftMs = $DurationMs - ([int]([DateTime]::Now - $script:shownAt).TotalMilliseconds)
    $ratio = [Math]::Max(0.0, [Math]::Min(1.0, $leftMs / [double]$DurationMs))
    $bar.Width = [int](($W - (S 36)) * $ratio)
})

# ---- 自动关闭 ----
$auto = New-Object System.Windows.Forms.Timer
$auto.Interval = [Math]::Max(1500, $DurationMs)
$auto.Add_Tick({ try { $auto.Stop(); $form.Close() } catch { } })

$form.Add_Shown({
    $script:shownAt = [DateTime]::Now
    $anim.Start()
    $barTimer.Start()
    $auto.Start()
})

[void]$form.ShowDialog()
