#Requires -Version 5.1
<# 最终修复：重启 SYSTEM 任务以加载修好 Int32 bug 的主程序；自提权 #>
$ErrorActionPreference = 'Continue'
$dir = $PSScriptRoot
$log = Join-Path $dir 'reload-log.txt'
function Log([string]$m){ $line="[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $m"; Write-Host $m; try{Add-Content -Path $log -Value $line -Encoding UTF8}catch{} }

$id=[Security.Principal.WindowsIdentity]::GetCurrent()
$pr=New-Object Security.Principal.WindowsPrincipal($id)
if(-not $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){
    $self='"'+$PSCommandPath+'"'
    Start-Process -FilePath 'powershell.exe' -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File '+$self) -Verb RunAs
    Start-Sleep -Seconds 3
    exit
}

Set-Content -Path $log -Value '=== 重载主程序 ===' -Encoding UTF8
Log '=== 重启守护任务加载最新主程序 ==='
try {
    Stop-ScheduledTask -TaskName 'CampusAutoLogin' -ErrorAction SilentlyContinue
    # 关键: 结束残留旧进程。否则旧代码占着单实例锁, 新进程启动后会立即退出, 更新不生效
    $oldProcs = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue | Where-Object {
        $_.CommandLine -like '*campus-autologin.ps1*' -and
        $_.CommandLine -notlike '*-Once*' -and
        $_.CommandLine -notlike '*-ForceLogin*' -and
        $_.CommandLine -notlike '*-Status*'
    })
    foreach ($p in $oldProcs) {
        try { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop; Log "  已结束旧守护进程 PID=$($p.ProcessId)" } catch { Log "  [!] 结束 PID=$($p.ProcessId) 失败" }
    }
    Start-Sleep -Milliseconds 800
    Start-ScheduledTask -TaskName 'CampusAutoLogin' -ErrorAction Stop
    Start-Sleep -Seconds 2
    $st=Get-ScheduledTask -TaskName 'CampusAutoLogin'
    Log "[OK] 任务已重启: State=$($st.State)"
    $p=@(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like '*campus-autologin.ps1*' -and $_.CommandLine -notlike '*-Once*' })
    Log "守护进程数: $($p.Count)"
    foreach($x in $p){ $o=Invoke-CimMethod -InputObject $x -MethodName GetOwner; Log "  PID=$($x.ProcessId) User=$($o.User)" }
} catch { Log "[X] 重载失败: $($_.Exception.Message)" }
Log '=== 结束 ==='
Write-Host ''
Write-Host '（窗口将在 12 秒后关闭）'
Start-Sleep -Seconds 12
