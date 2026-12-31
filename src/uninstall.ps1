#Requires -Version 5.1
<#
  KMCC校园网无感连接 - 一键卸载
  彻底清理: 开机计划任务 / 守护进程 / 用户级启动项 / 安装目录(含账号密码配置) / TEMP 遗留
  参数:
    -Quiet  静默模式(向导调用): 不弹控制台、不停留, 以退出码报告结果 (0=成功 1=未完全清理)
    -Dir    安装目录, 默认 %LOCALAPPDATA%\CampusAutoLogin
#>
param(
    [switch]$Quiet,
    [string]$Dir = (Join-Path $env:LOCALAPPDATA 'CampusAutoLogin')
)

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'

# 卸载日志放 TEMP(安装目录本身要被删掉)
$log = Join-Path $env:TEMP 'kmcc-uninstall-log.txt'

function Log([string]$m) {
    $line = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $m"
    if (-not $Quiet) { Write-Host $m }
    try { Add-Content -Path $log -Value $line -Encoding UTF8 } catch { }
}

Set-Content -Path $log -Value '=== 卸载日志 ===' -Encoding UTF8
Log '卸载开始'

# 权限检查: 删除 SYSTEM 级计划任务必须管理员(向导已提权调用)。
# 非管理员时不中断——守护进程/文件/启动项仍可清理, 只报告任务需要管理员
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$pr = New-Object Security.Principal.WindowsPrincipal($id)
$isAdmin = $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Log '[!] 当前非管理员: 开机计划任务将无法删除, 其余清理继续 (需管理员请从向导"一键卸载"进入)'
}

# 1) 删除计划任务 (主任务 + 密码提示一次性任务)
foreach ($tn in @('CampusAutoLogin', 'CampusAutoLogin_CredAlert', 'CampusAutoLogin_Toast')) {
    $t = Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue
    if ($t) {
        Unregister-ScheduledTask -TaskName $tn -Confirm:$false -ErrorAction SilentlyContinue
        if (Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue) {
            Log ("[!] 计划任务 $tn 删除失败(需管理员), 请手动执行: Unregister-ScheduledTask -TaskName $tn -Confirm:`$false")
        } else {
            Log "[*] 已删除计划任务 $tn"
        }
    }
}

# 2) 结束守护进程(所有形态: 守护/-Once/-ForceLogin/-Status 一并清)
function Get-DaemonProcs {
    @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -like '*campus-autologin.ps1*' })
}
$procs = Get-DaemonProcs
foreach ($p in $procs) {
    try { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop; Log "[*] 已结束守护进程 PID=$($p.ProcessId)" }
    catch { Log "[!] 结束 PID=$($p.ProcessId) 失败: $($_.Exception.Message)" }
}
# 确认全部退出(最多 3 秒), 有残留则反复补杀
for ($i = 0; $i -lt 15; $i++) {
    $left = Get-DaemonProcs
    if ($left.Count -eq 0) { break }
    foreach ($p in $left) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Milliseconds 200
}
if ($procs.Count -gt 0) {
    if ((Get-DaemonProcs).Count -eq 0) { Log '[*] 守护进程已全部退出' }
    else { Log '[!] 仍有守护进程残留(权限不足?), 文件可能无法全部删除' }
} else {
    Log '[*] 无运行中的守护进程'
}

# 3) 删除用户级启动项(旧版命令行向导可能装过)
$vbs = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup\CampusAutoLogin.vbs'
if (Test-Path $vbs) {
    Remove-Item -LiteralPath $vbs -Force -ErrorAction SilentlyContinue
    if (-not (Test-Path $vbs)) { Log '[*] 已删除用户级启动项 CampusAutoLogin.vbs' }
    else { Log '[!] 启动项 vbs 删除失败' }
}

# Signal and stop only this installation's user-session notifier, since Windows
# cannot delete an executable that is still running. No new task or service is involved.
try{
    $marker=Join-Path $Dir 'startup-notify.enabled'
    if(Test-Path -LiteralPath $marker){Remove-Item -LiteralPath $marker -Force -ErrorAction Stop}
    $noticeExe=[IO.Path]::GetFullPath((Join-Path $Dir 'startup-notifier.exe'))
    foreach($notice in @(Get-CimInstance Win32_Process -Filter "Name='startup-notifier.exe'" -ErrorAction SilentlyContinue)){
        if($notice.ExecutablePath -and [string]::Equals([IO.Path]::GetFullPath($notice.ExecutablePath),$noticeExe,[StringComparison]::OrdinalIgnoreCase)){
            Stop-Process -Id $notice.ProcessId -ErrorAction SilentlyContinue
        }
    }
    $noticeLink=Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::Startup)) 'KMCC-Startup-Notification.lnk'
    if(Test-Path -LiteralPath $noticeLink){Remove-Item -LiteralPath $noticeLink -Force -ErrorAction Stop}
}catch{Log '[!] 当前用户通知启动项未能完全移除'}
# 4a) 删除安全部署目录(%ProgramData%\CampusAutoLogin, 脚本副本+数据指针)
$secDir = Join-Path $env:ProgramData 'CampusAutoLogin'
if (Test-Path -LiteralPath $secDir) {
    Set-Location -Path $env:TEMP
    for ($i = 0; $i -lt 3; $i++) {
        Remove-Item -LiteralPath $secDir -Recurse -Force -ErrorAction SilentlyContinue
        if (-not (Test-Path -LiteralPath $secDir)) { break }
        Start-Sleep -Seconds 1
    }
    if (Test-Path -LiteralPath $secDir) {
        Log "[!] 安全部署目录未能完全删除: $secDir"
    } else {
        Log '[OK] 安全部署目录已删除'
    }
}

# 4) 删除安装目录(含 config.json 账号密码配置与全部日志)
#    先切走工作目录, 避免自身占用导致删除失败
Set-Location -Path $env:TEMP
if (Test-Path -LiteralPath $Dir) {
    $removed = $false
    for ($i = 0; $i -lt 3; $i++) {
        Remove-Item -LiteralPath $Dir -Recurse -Force -ErrorAction SilentlyContinue
        if (-not (Test-Path -LiteralPath $Dir)) { $removed = $true; break }
        Start-Sleep -Seconds 1
    }
    if ($removed) {
        Log '[OK] 安装目录已删除(含账号密码配置 config.json 与全部日志)'
    } else {
        Log '[!] 安装目录未能完全删除, 残留:'
        Get-ChildItem -LiteralPath $Dir -Recurse -Force -ErrorAction SilentlyContinue |
            Select-Object -First 8 | ForEach-Object { Log ('    ' + $_.FullName) }
    }
} else {
    Log '· 安装目录不存在(可能先前已卸载)'
}

# 5) 清理 TEMP 中的安装遗留
$leftovers = @(
    (Join-Path $env:TEMP 'campus_install_pkg.zip'),
    (Join-Path $env:TEMP '__campus_unpack'),
    (Join-Path $env:TEMP 'campus_ui_boot.txt')
)
$leftovers += @(Get-ChildItem $env:TEMP -Filter 'campus_stage_*' -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
$leftovers += @(Get-ChildItem $env:TEMP -Filter 'campus_backup_*' -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
$cleaned = 0
foreach ($p in $leftovers) {
    if (Test-Path -LiteralPath $p) {
        Remove-Item -LiteralPath $p -Recurse -Force -ErrorAction SilentlyContinue
        if (-not (Test-Path -LiteralPath $p)) { $cleaned++ }
    }
}
Log "[*] TEMP 遗留清理: 清除 $cleaned 项"

# 6) 终验: 两个任务都不存在 + 目录不存在
$t = Get-ScheduledTask -TaskName 'CampusAutoLogin' -ErrorAction SilentlyContinue
$tc = Get-ScheduledTask -TaskName 'CampusAutoLogin_CredAlert' -ErrorAction SilentlyContinue
$dirGone = (-not (Test-Path -LiteralPath $Dir))
if ($null -eq $t -and $null -eq $tc -and $dirGone) {
    Log '[OK] 卸载完成: 计划任务/守护进程/启动项/文件/账号密码配置 已彻底清理'
    if ($Quiet) { exit 0 }
} else {
    Log ('[X] 卸载未完全(主任务存在=' + ($null -ne $t) + ', 提示任务存在=' + ($null -ne $tc) + ', 目录残留=' + (-not $dirGone) + '), 详见上方记录')
    if ($Quiet) { exit 1 }
}

if (-not $Quiet) {
    Write-Host ''
    Write-Host '（窗口将在 15 秒后关闭）'
    Start-Sleep -Seconds 15
}
exit 0
