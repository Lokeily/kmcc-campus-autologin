#Requires -Version 5.1
<#
  系统级自启安装脚本 - 由 install-admin.bat / elevate.ps1 以管理员身份调用
  全程写 install-log.txt，任何一步失败都留痕，窗口结束前暂停。
  -Quiet: 由图形向导调用时使用, 不弹控制台输出、结尾不停留, 并以退出码报告成败(0=成功 1=失败)
#>
param([switch]$Quiet)

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'

$dir    = $PSScriptRoot
$log    = Join-Path $dir 'install-log.txt'

# ===== 安全加固: 可执行脚本部署到 %ProgramData%\CampusAutoLogin 并设只读 =====
# 原因: 任务以 SYSTEM 运行, 若脚本放在用户可写的 %LOCALAPPDATA%, 普通用户可替换脚本
#       => 下次任务触发即以 SYSTEM 执行任意代码(本地提权漏洞)。故脚本必须放管理员拥有的目录。
# 数据(config/日志/状态/pause)仍留在用户目录(用户与 SYSTEM 都需读写), 由 data-path.txt 指路。
$secDir = Join-Path $env:ProgramData 'CampusAutoLogin'
try {
    if (-not (Test-Path $secDir)) { New-Item -ItemType Directory -Path $secDir -Force | Out-Null }
    foreach ($f in @('campus-autologin.ps1', 'toast.ps1', 'setup-task.ps1', 'uninstall.ps1', 'elevate.ps1', 'install-admin.bat')) {
        $src = Join-Path $dir $f
        if (Test-Path $src) { Copy-Item $src (Join-Path $secDir $f) -Force -ErrorAction Stop }
    }
    # 数据目录指针(纯文本, 只读): 告诉以 SYSTEM 运行的守护真实数据在哪
    Set-Content -Path (Join-Path $secDir 'data-path.txt') -Value $dir -Encoding UTF8 -ErrorAction Stop
    # ACL: 移除继承, 管理员/SYSTEM 完全控制, 普通用户仅读+执行(无法篡改脚本)
    $null = & icacls.exe $secDir /inheritance:r /grant:r 'Administrators:(OI)(CI)F' 'SYSTEM:(OI)(CI)F' 'Users:(OI)(CI)RX' 2>&1
    Log "    脚本部署到: $secDir (Users 只读)"
} catch {
    Log "    [!] 部署到 ProgramData 失败: $($_.Exception.Message)"
    Log '    [!] 回退到用户目录运行(功能可用, 但存在提权风险, 建议以管理员重装)'
    $secDir = $dir
}

$script = Join-Path $secDir 'campus-autologin.ps1'

function Log([string]$m) {
    $line = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $m"
    if (-not $Quiet) { Write-Host $m }
    try { Add-Content -Path $log -Value $line -Encoding UTF8 } catch {}
}

Set-Content -Path $log -Value '=== 安装日志 ===' -Encoding UTF8
Log '安装脚本开始'

# 权限检查
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$pr = New-Object Security.Principal.WindowsPrincipal($id)
$isAdmin = $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
Log "管理员权限 = $isAdmin"
if (-not $isAdmin) { Log '[X] 非管理员，终止'; exit 1 }

if (-not (Test-Path $script)) { Log "[X] 找不到主程序 $script"; exit 1 }
Log "主程序存在: $script"

# 先清理可能存在的旧任务
$existing = Get-ScheduledTask -TaskName 'CampusAutoLogin' -ErrorAction SilentlyContinue
if ($existing) {
    Unregister-ScheduledTask -TaskName 'CampusAutoLogin' -Confirm:$false -ErrorAction SilentlyContinue
    Log '[*] 已清理旧任务'
}

# 结束残留的旧守护进程: 否则旧代码占着单实例锁, 新进程启动后会立即退出, 导致更新不生效
$oldProcs = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue | Where-Object {
    $_.CommandLine -like '*campus-autologin.ps1*' -and
    $_.CommandLine -notlike '*-Once*' -and
    $_.CommandLine -notlike '*-ForceLogin*' -and
    $_.CommandLine -notlike '*-Status*'
})
if ($oldProcs.Count -gt 0) {
    foreach ($p in $oldProcs) {
        try {
            Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop
            Log "[*] 已结束旧守护进程 PID=$($p.ProcessId)"
        } catch {
            Log "[!] 结束 PID=$($p.ProcessId) 失败: $($_.Exception.Message)"
        }
    }
    # 确认旧进程真的全部退出, 否则单实例锁仍会挡住新进程
    $gone = $false
    for ($i = 0; $i -lt 30; $i++) {
        Start-Sleep -Milliseconds 100
        $still = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue | Where-Object {
            $_.CommandLine -like '*campus-autologin.ps1*' -and
            $_.CommandLine -notlike '*-Once*' -and
            $_.CommandLine -notlike '*-ForceLogin*' -and
            $_.CommandLine -notlike '*-Status*'
        })
        if ($still.Count -eq 0) { $gone = $true; break }
        foreach ($s in $still) { try { Stop-Process -Id $s.ProcessId -Force -ErrorAction SilentlyContinue } catch { } }
    }
    if ($gone) { Log '[*] 旧进程已全部退出' } else { Log '[!] 仍有旧进程残留' }

# 清理旧版遗留的冗余组件(命令行向导/调试工具, 新发布包不再包含)
$obsolete = @('setup-wizard.ps1','setup-wizard.bat','reload.ps1','reload.bat','check-status.ps1','check-status.bat')
$removedN = 0
foreach ($f in $obsolete) {
    $fp = Join-Path $dir $f
    if (Test-Path $fp) { Remove-Item $fp -Force -ErrorAction SilentlyContinue; if (-not (Test-Path $fp)) { $removedN++ } }
}
if ($removedN -gt 0) { Log "[*] 已清理旧版冗余组件 $removedN 个" }
} else {
    Log '[*] 无残留守护进程'
}

# 创建任务
Log '[*] 正在注册系统级任务 ...'
try {
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $script + '"')
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero)
    $settings.RestartCount = 3
    $settings.RestartInterval = 'PT1M'

    $result = Register-ScheduledTask -TaskName 'CampusAutoLogin' -Action $action -Trigger $trigger `
        -Principal $principal -Settings $settings -Force -ErrorAction Stop 2>&1
    Log "Register 返回: $result"
} catch {
    Log "[X] 注册异常: $($_.Exception.Message)"
}

# 验证任务是否真的创建成功
Start-Sleep -Milliseconds 500
$check = Get-ScheduledTask -TaskName 'CampusAutoLogin' -ErrorAction SilentlyContinue
if ($check) {
    Log "[OK] 任务已确认存在: State=$($check.State) User=$($check.Principal.UserId)"
    # 移除启动文件夹里的用户级 VBS，避免重复
    $startupVbs = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup\CampusAutoLogin.vbs'
    if (Test-Path $startupVbs) {
        Remove-Item $startupVbs -Force -ErrorAction SilentlyContinue
        Log '[*] 已移除旧的用户级启动项'
    }
    Log '[*] 启动任务并验证新守护进程 ...'
    Start-ScheduledTask -TaskName 'CampusAutoLogin' -ErrorAction SilentlyContinue
    $newPid = $null
    for ($i = 0; $i -lt 30; $i++) {
        Start-Sleep -Milliseconds 300
        $now = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue | Where-Object {
            $_.CommandLine -like '*campus-autologin.ps1*' -and
            $_.CommandLine -notlike '*-Once*' -and
            $_.CommandLine -notlike '*-ForceLogin*' -and
            $_.CommandLine -notlike '*-Status*'
        })
        if ($now.Count -gt 0) { $newPid = $now[0].ProcessId; break }
    }
    if ($newPid) {
        Log "[OK] 新守护进程已启动 PID=$newPid"
    } else {
        Log '[!] 新进程未启动, 再次触发任务 ...'
        Start-ScheduledTask -TaskName 'CampusAutoLogin' -ErrorAction SilentlyContinue
        for ($i = 0; $i -lt 30; $i++) {
            Start-Sleep -Milliseconds 300
            $now = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue | Where-Object {
                $_.CommandLine -like '*campus-autologin.ps1*' -and
                $_.CommandLine -notlike '*-Once*' -and
                $_.CommandLine -notlike '*-ForceLogin*' -and
                $_.CommandLine -notlike '*-Status*'
            })
            if ($now.Count -gt 0) { $newPid = $now[0].ProcessId; break }
        }
        if ($newPid) {
            Log "[OK] 重试后新进程已启动 PID=$newPid"
        } else {
            Log '[X] 新进程仍未启动, 请把本日志发给助手'
            if ($Quiet) { exit 1 }
        }
    }
} else {
    Log '[X] 任务创建失败（不存在）。请把本日志内容发给助手。'
    exit 1
}

Log '=== 安装脚本结束 ==='
if ($Quiet) { exit 0 }
Write-Host ''
Write-Host '（窗口将在 20 秒后关闭，请查看上面的结果 / install-log.txt）'
Start-Sleep -Seconds 20
exit 0
