# -*- coding: utf-8 -*-
"""
打包脚本: 从 src/ 生成 dist/ 下的两个安装包
  - 校园网助手-一键安装.bat  (单文件, 内嵌全部脚本)
  - 校园网助手-安装版.exe    (IExpress 自解压 + 图形向导)
用法: python tools/build.py
"""
import argparse, atexit, os, io, shutil, zipfile, base64, json, subprocess, tempfile, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC  = os.path.join(ROOT, 'src')
parser = argparse.ArgumentParser(description='Build KMCC installer archives')
parser.add_argument('--bat-only', action='store_true', help='Build only the BAT/ZIP package (also works outside Windows)')
parser.add_argument('--output-dir', default=os.path.join(ROOT, 'dist'), help='Output directory (default: dist)')
args = parser.parse_args()
OUT = os.path.abspath(args.output_dir)
iexpress = os.path.join(os.environ.get('SystemRoot', r'C:\Windows'), 'System32', 'iexpress.exe')
if not args.bat_only and (os.name != 'nt' or not os.path.isfile(iexpress)):
    parser.error('EXE build requires Windows with iexpress.exe; use --bat-only for BAT/ZIP only')
TMP = tempfile.mkdtemp(prefix='kmcc-pkgbuild-')
atexit.register(shutil.rmtree, TMP, ignore_errors=True)
STAGE = os.path.join(TMP, 'staged')
os.makedirs(STAGE)

# Stable archive metadata: repeated BAT/ZIP builds from identical inputs are identical.
def archive_write(zf, name, data):
    info = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
    info.compress_type = zipfile.ZIP_DEFLATED
    info.create_system = 3
    info.external_attr = 0o100644 << 16
    zf.writestr(info, data)

def publish(*paths):
    os.makedirs(OUT, exist_ok=True)
    for path in paths:
        shutil.copy2(path, os.path.join(OUT, os.path.basename(path)))

# 发布包只保留运行必需组件(命令行向导/调试工具不再打包, 源码仍在仓库)
CORE = [
    'campus-autologin.ps1',
    'setup-task.ps1',
    'uninstall.ps1',
    'elevate.ps1', 'install-admin.bat',
    'ui-wizard.ps1', 'toast.ps1', 'security-helpers.ps1', 'client-helpers.ps1', 'client-glass.ps1', 'brand.png', 'brand.ico', 'notification-helpers.ps1', 'webpay_yanglin.png', 'webpay_haiyuan.png',
    u'使用说明.txt',
]

BLANK_CFG = {
    "PortalUrl": "", "Account": "", "Password": "",
    "PasswordMode": "md5", "AuthPid": "2", "Calg": "12345678",
    "AccountSuffix": "", "CampusWifiSsid": "", "CampusIpRegex": "",
    "ProbeHosts": ["223.5.5.5", "114.114.114.114", "119.29.29.29"],
    "BootWifiAlwaysConnect": True,
    "StartupNotify": False,
    "ProbePort": 53, "ProbeTimeoutMs": 600,
    "OnlineCheckSec": 0.3, "FastRetryGap": 0.3,
}

payload = {}
for name in CORE:
    p = os.path.join(SRC, name)
    if not os.path.exists(p):
        raise SystemExit('MISSING: ' + p)
    payload[name] = open(p, 'rb').read()
payload['config.json'] = json.dumps(BLANK_CFG, ensure_ascii=False, indent=2).encode('utf-8')

# ---------- 1) 单文件 .bat ----------
buf = io.BytesIO()
with zipfile.ZipFile(buf, 'w', zipfile.ZIP_DEFLATED) as zf:
    for name, data in payload.items():
        archive_write(zf, name, data)
b64zip = base64.b64encode(buf.getvalue()).decode('ascii')

ps_bat = (
    '& { '
    "$src=$env:CAMPUS_PKG_SOURCE; "
    "$raw=[IO.File]::ReadAllText($src); "
    "$tag='::'+'PAY'+'DATA::'; $endtag='::'+'END'+'PAYLOAD::'; "
    "$m=[regex]::Match($raw,'(?s)'+[regex]::Escape($tag)+'(.*?)'+[regex]::Escape($endtag)); "
    "if(-not $m.Success){ Write-Host 'ERROR: package data missing'; exit 1 }; "
    "$b64=($m.Groups[1].Value -replace '\\s',''); "
    "$zip=[IO.Path]::Combine($env:TEMP,('campus_install_'+[guid]::NewGuid().ToString('N')+'.zip')); "
    "[IO.File]::WriteAllBytes($zip,[Convert]::FromBase64String($b64)); "
    "$dir=[Environment]::GetEnvironmentVariable('CAMPUS_INSTALL_DIR'); "
    "if(-not $dir){ $dir=[IO.Path]::Combine($env:LOCALAPPDATA,'CampusAutoLogin') }; "
    "$stage=[IO.Path]::Combine($env:TEMP,'campus_stage_'+[guid]::NewGuid().ToString('N')); "
    "Add-Type -AssemblyName System.IO.Compression.FileSystem; "
    "[IO.Compression.ZipFile]::ExtractToDirectory($zip,$stage); "
    "Remove-Item $zip -Force -ErrorAction SilentlyContinue; "
    "if(-not (Test-Path ([IO.Path]::Combine($stage,'campus-autologin.ps1')))){ Write-Host 'ERROR: extract failed'; exit 1 }; "
    "$cfgOld=[IO.Path]::Combine($dir,'config.json'); "
    "if(Test-Path $cfgOld){ Copy-Item -LiteralPath $cfgOld -Destination ([IO.Path]::Combine($stage,'config.json')) -Force }; "
    "$backup=$null; "
    "if(Test-Path $dir){ $backup=[IO.Path]::Combine($env:TEMP,'campus_backup_'+[guid]::NewGuid().ToString('N')); Move-Item -LiteralPath $dir -Destination $backup -Force }; "
    "Move-Item -LiteralPath $stage -Destination $dir -Force; "
    "if(-not (Test-Path ([IO.Path]::Combine($dir,'campus-autologin.ps1')))){ "
    "Write-Host 'ERROR: install failed, rolling back'; "
    "if($backup){ Move-Item -LiteralPath $backup -Destination $dir -Force }; exit 1 }; "
    "if($backup){ Remove-Item -LiteralPath $backup -Recurse -Force -ErrorAction SilentlyContinue }; "
    "Write-Host 'Installed OK'; "
    "if($env:CAMPUS_PKG_MODE -ne 'test'){ "
    "$q=[char]34; $launcher=[IO.Path]::Combine($dir,'ui-wizard.ps1'); "
    "if(-not (Test-Path -LiteralPath $launcher)){ Write-Host 'ERROR: launcher missing'; exit 1 }; "
    "$launchArgs='-NoProfile -ExecutionPolicy Bypass -File '+$q+$launcher+$q+' -InstallDir '+$q+$dir+$q; "
    "Start-Process -FilePath 'powershell.exe' -ArgumentList $launchArgs } "
    '}'
)
bat_text = (
    '@echo off\r\n'
    'setlocal\r\n'
    'set "CAMPUS_PKG_SOURCE=%~f0"\r\n'
    'set "CAMPUS_PKG_MODE=%~1"\r\n'
    'title Campus Network Auto Login - Installer\r\n'
    'powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "' + ps_bat + '"\r\n'
    'exit /b\r\n'
    '::PAYDATA::\r\n' + b64zip + '\r\n::ENDPAYLOAD::\r\n'
)
bat_path = os.path.join(STAGE, u'KMCC校园网无感连接-一键安装.bat')
open(bat_path, 'wb').write(bat_text.encode('ascii'))

zip_path = os.path.join(STAGE, u'KMCC校园网无感连接-一键安装.zip')
with zipfile.ZipFile(zip_path, 'w', zipfile.ZIP_DEFLATED) as z:
    archive_write(z, u'KMCC校园网无感连接-一键安装.bat', open(bat_path, 'rb').read())

if args.bat_only:
    publish(bat_path, zip_path)
    print('BAT/ZIP OK; EXE intentionally skipped (--bat-only)')
    print('Credentials embedded: NONE (blank template)')
    raise SystemExit(0)

# ---------- 2) 图形版 .exe ----------
frameworks = [os.path.join(os.environ.get('SystemRoot', r'C:\Windows'), 'Microsoft.NET', x, 'v4.0.30319') for x in ('Framework64', 'Framework')]
csc = next((os.path.join(f, 'csc.exe') for f in frameworks if os.path.isfile(os.path.join(f, 'csc.exe'))), None)
if not csc:
    raise SystemExit('Windows .NET Framework compiler required for the user-session startup notifier')
notice = os.path.join(TMP, 'startup-notifier.exe')
notice_src = os.path.join(ROOT, 'tools', 'startup-notifier.cs')
subprocess.run([csc, '/nologo', '/target:winexe', '/optimize+', '/codepage:65001', '/out:'+notice,
                '/win32icon:'+os.path.join(SRC,'brand.ico'),
                '/reference:System.dll,System.Core.dll,System.Drawing.dll,System.Windows.Forms.dll,System.Management.dll,System.Web.Extensions.dll',
                notice_src], check=True, timeout=60)
with open(notice,'rb') as f:
    payload['startup-notifier.exe'] = f.read()
subprocess.run([notice,'--self-test'], check=True, timeout=20)
d = {}
for name, data in payload.items():
    d[name] = base64.b64encode(data).decode('ascii')
open(os.path.join(TMP, 'payload.dat'), 'w', encoding='ascii').write(json.dumps(d, ensure_ascii=True))

run_ps1 = r"""$ErrorActionPreference = 'Stop'
$log = Join-Path $env:TEMP 'campus_install_trace.txt'
"[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] run.ps1 start" | Set-Content $log -Encoding UTF8

$dir = $PSScriptRoot
$obj = (Get-Content -Raw (Join-Path $dir 'payload.dat')) | ConvertFrom-Json
$unpack = Join-Path $env:TEMP ('kmcc_unpack_'+[guid]::NewGuid().ToString('N'))
New-Item $unpack -ItemType Directory -Force | Out-Null
try {
foreach ($p in $obj.PSObject.Properties) {
    $b = [Convert]::FromBase64String($p.Value)
    [IO.File]::WriteAllBytes((Join-Path $unpack $p.Name), $b)
}
$inst = Join-Path $env:LOCALAPPDATA 'CampusAutoLogin'
New-Item $inst -ItemType Directory -Force | Out-Null
# Opening the user interface must not stop or reconfigure the running connection.
# Privileged deployment remains the explicit Save and Enable action only.
Get-ChildItem $unpack -File | Where-Object { $_.Name -ne 'config.json' } | Copy-Item -Destination $inst -Force
if (-not (Test-Path (Join-Path $inst 'config.json'))) {
    Copy-Item (Join-Path $unpack 'config.json') $inst -Force
}
} finally { Remove-Item -LiteralPath $unpack -Recurse -Force -ErrorAction SilentlyContinue }
Add-Content $log 'files copied'
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = 'powershell.exe'
$psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $inst 'ui-wizard.ps1') + '" -InstallDir "' + $inst + '"'
$psi.UseShellExecute = $false
$psi.CreateNoWindow = $true
try {
    $proc = [System.Diagnostics.Process]::Start($psi)
    Add-Content $log ("started ui PID=" + $proc.Id + " args=" + $psi.Arguments)
} catch {
    Add-Content $log ("START FAILED: " + $_.Exception.Message)
    try {
        Add-Type -AssemblyName System.Windows.Forms
        [System.Windows.Forms.MessageBox]::Show("The software launcher failed to start, please take a screenshot of this window and report it to the developer.`n`nDetails: " + $_.Exception.Message, 'KMCC Launcher Error', 'OK', 'Error') | Out-Null
    } catch { }
}
"""
open(os.path.join(TMP, 'run.ps1'), 'wb').write(b'\xef\xbb\xbf' + run_ps1.replace('\n', '\r\n').encode('utf-8'))

# wscript 隐藏垫片: IExpress 直接拉起 powershell 会闪现控制台黑框,
# 改由 wscript(GUI 宿主, 无控制台)以隐藏窗口同步拉起 run.ps1 —— 点开就进软件
invis_vbs = (
    'Set sh = CreateObject("WScript.Shell")\r\n'
    'Set fso = CreateObject("Scripting.FileSystemObject")\r\n'
    'dir = fso.GetParentFolderName(WScript.ScriptFullName)\r\n'
    'cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & dir & "\\run.ps1"""\r\n'
    'sh.Run cmd, 0, True\r\n'
)
open(os.path.join(TMP, 'invis.vbs'), 'wb').write(invis_vbs.encode('ascii'))

sed = '''[Version]
Class=IEXPRESS
SEDVersion=3
[Options]
PackagePurpose=InstallApp
ShowInstallProgramWindow=0
HideExtractAnimation=1
UseLongFileName=1
InsideCompressed=0
CAB_FixedSize=0
CAB_ResvCodeSigning=0
RebootMode=N
InstallPrompt=%InstallPrompt%
DisplayLicense=%DisplayLicense%
FinishMessage=%FinishMessage%
TargetName=%TargetName%
FriendlyName=%FriendlyName%
AppLaunched=%AppLaunched%
PostInstallCmd=%PostInstallCmd%
AdminQuietInstCmd=%AdminQuietInstCmd%
UserQuietInstCmd=%UserQuietInstCmd%
SourceFiles=SourceFiles
[Strings]
InstallPrompt=
DisplayLicense=
FinishMessage=
TargetName=''' + os.path.join(TMP, 'campus_gui.exe') + '''
FriendlyName=KMCC校园网无感连接
AppLaunched=wscript.exe invis.vbs
PostInstallCmd=<None>
AdminQuietInstCmd=
UserQuietInstCmd=
FILE0="payload.dat"
FILE1="run.ps1"
FILE2="invis.vbs"
[SourceFiles]
SourceFiles0=''' + TMP + '\\' + '''
[SourceFiles0]
%FILE0%=
%FILE1%=
%FILE2%=
'''
open(os.path.join(TMP, 'gui.sed'), 'w', encoding='utf-8').write(sed)

# 防坑: 先删旧 exe, 否则 iexpress 失败时会静默复制上一次的旧包(发布旧版本!)
exe_tmp = os.path.join(TMP, 'campus_gui.exe')
if os.path.exists(exe_tmp):
    os.remove(exe_tmp)
build_start = time.time()
subprocess.run([iexpress, '/N', '/Q', os.path.join(TMP, 'gui.sed')], check=True, timeout=120)
time.sleep(3)
if os.path.exists(exe_tmp) and os.path.getmtime(exe_tmp) >= build_start - 5:
    from brand_exe import set_icon
    set_icon(exe_tmp, os.path.join(SRC, 'brand.ico'))
    exe_path = os.path.join(STAGE, u'KMCC校园网无感连接-安装版.exe')
    shutil.copy2(exe_tmp, exe_path)
    publish(bat_path, zip_path, exe_path)
    print('EXE OK:', os.path.getsize(exe_tmp))
else:
    raise SystemExit('EXE FAILED: iexpress 未生成新包，原输出目录未更新')

print('BAT OK:', os.path.getsize(bat_path))
print('ZIP OK:', os.path.getsize(zip_path))
print('Credentials embedded: NONE (blank template)')
