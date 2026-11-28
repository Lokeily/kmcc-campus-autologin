#Requires -Version 5.1
<# 状态检查 - 自提权运行，把任务与进程状态写入 status-log.txt #>
$ErrorActionPreference = 'Continue'
$dir = $PSScriptRoot
$log = Join-Path $dir 'status-log.txt'

function Log([string]$m) {
    $line = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $m"
    Write-Host $m
    try { Add-Content -Path $log -Value $line -Encoding UTF8 } catch {}
}

# 非管理员则提权重启
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$pr = New-Object Security.Principal.WindowsPrincipal($id)
if (-not $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $self = '"' + $PSCommandPath + '"'
    Start-Process -FilePath 'powershell.exe' -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File ' + $self) -Verb RunAs
    Start-Sleep -Seconds 3
    exit
}

Set-Content -Path $log -Value '=== 状态检查 ===' -Encoding UTF8
Log '=== 校园网助手状态检查 ==='

$t = Get-ScheduledTask -TaskName 'CampusAutoLogin' -ErrorAction SilentlyContinue
if ($t) {
    $info = Get-ScheduledTaskInfo -TaskName 'CampusAutoLogin'
    Log "[OK] 系统级任务存在: State=$($t.State) User=$($t.Principal.UserId) RunLevel=$($t.Principal.RunLevel)"
    Log "     上次运行=$($info.LastRunTime) 结果码=$($info.LastTaskResult) (0=成功)"
    Log "     触发器=$($t.Triggers[0].CimClass.CimClassName)"
} else {
    Log '[X] 系统级任务不存在'
}

$procs = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like '*campus-autologin.ps1*' -and $_.CommandLine -notlike '*-Once*' })
Log "守护进程数: $($procs.Count)"
foreach ($p in $procs) {
    $o = Invoke-CimMethod -InputObject $p -MethodName GetOwner
    Log "     PID=$($p.ProcessId) User=$($o.User)"
}

Log '=== 检查结束 ==='
Write-Host ''
Write-Host '（窗口将在 15 秒后关闭，结果已存 status-log.txt）'
Start-Sleep -Seconds 15
