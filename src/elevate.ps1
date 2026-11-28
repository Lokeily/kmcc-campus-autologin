#Requires -Version 5.1
<# 自提权入口：由 install-admin.bat 调用；若非管理员则弹 UAC 重新以管理员身份运行安装脚本 #>
$ErrorActionPreference = 'SilentlyContinue'

$setup = Join-Path $PSScriptRoot 'setup-task.ps1'
if (-not (Test-Path $setup)) {
    Write-Host "[X] 找不到安装脚本: $setup"
    Start-Sleep -Seconds 5
    exit 1
}

$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$pr = New-Object Security.Principal.WindowsPrincipal($id)
if ($pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    # 已是管理员，直接安装
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $setup
} else {
    # 非管理员，弹 UAC 提权运行（窗口执行完保留，方便看结果）
    $argList = '-NoProfile -ExecutionPolicy Bypass -NoExit -File "' + $setup + '"'
    try {
        Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -Verb RunAs -ErrorAction Stop
        Write-Host '[OK] 已弹出管理员授权窗口，请在弹窗中点击"是"。'
    } catch {
        Write-Host "[X] 自动提权失败: $($_.Exception.Message)"
        Write-Host '请手动：右键 install-admin.bat -> 以管理员身份运行'
    }
    Start-Sleep -Seconds 5
}
