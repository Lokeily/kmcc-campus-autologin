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

# 检查权限通过后才部署；任一权限/文件校验失败即终止，不注册未验证的任务。
$previousErrorAction = $ErrorActionPreference
try {
    $ErrorActionPreference = 'Stop'
    . (Join-Path $PSScriptRoot 'security-helpers.ps1')
    $commonData = [Environment]::GetFolderPath([Environment+SpecialFolder]::CommonApplicationData)
    if (-not $commonData) { throw '系统安装目录不可用。' }
    $root = Join-Path $commonData 'CampusAutoLogin'
    $installFiles = @('campus-autologin.ps1', 'toast.ps1', 'setup-task.ps1', 'uninstall.ps1', 'elevate.ps1', 'install-admin.bat', 'security-helpers.ps1')
    foreach ($f in $installFiles) {
        if (-not (Test-Path -LiteralPath (Join-Path $dir $f) -PathType Leaf)) { throw '安装文件不完整，请重新解包。' }
    }
    # 使用独立的新目录，全部文件与权限确认后才切换任务；原目录不在失败时被覆盖。
    Set-CampusSecureDirectory $root
    $secDir = Join-Path $root ('package-' + [guid]::NewGuid().ToString('N'))
    Set-CampusSecureDirectory $secDir
    foreach ($f in $installFiles) {
        $target = Join-Path $secDir $f
        Copy-Item -LiteralPath (Join-Path $dir $f) -Destination $target -ErrorAction Stop
        Add-CampusSecureFile $target
    }
    $pointer = Join-Path $secDir 'data-path.txt'
    Set-Content -LiteralPath $pointer -Value $dir -Encoding UTF8 -ErrorAction Stop
    Add-CampusSecureFile $pointer
    Assert-CampusSecureAcl $secDir
    foreach ($f in ($installFiles + 'data-path.txt')) {
        Assert-CampusSecureAcl (Join-Path $secDir $f)
    }
    $script = Join-Path $secDir 'campus-autologin.ps1'
    Log '[OK] 系统安装目录与文件权限已确认。'
} catch {
    Log '[X] 未能安全部署到系统目录，安装已取消。请以管理员身份重新运行完整安装包。'
    exit 1
} finally {
    $ErrorActionPreference = $previousErrorAction
}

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
    $actionArgs = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $script + '"'
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $actionArgs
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
    exit 1
}

# 验证任务是否真的创建成功
Start-Sleep -Milliseconds 500
$check = Get-ScheduledTask -TaskName 'CampusAutoLogin' -ErrorAction SilentlyContinue
if ($check -and @($check.Actions).Count -eq 1 -and
    $check.Actions[0].Execute -eq 'powershell.exe' -and $check.Actions[0].Arguments -ceq $actionArgs -and
    [string]$check.Principal.UserId -in @('SYSTEM','NT AUTHORITY\SYSTEM','S-1-5-18')) {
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
