#Requires -Version 5.1
param([Parameter(Mandatory)][string]$PackagePath,[Parameter(Mandatory)][string]$OutputDir)
$ErrorActionPreference='Stop'
# On a disposable Windows runner only; never use the calling user's files/account.
if ($env:GITHUB_ACTIONS -ne 'true' -or -not $env:RUNNER_TEMP) { throw 'This test requires the isolated Windows Actions runner.' }
$root=Join-Path $env:RUNNER_TEMP ('kmcc-entry-'+[guid]::NewGuid().ToString('N'))
$local=Join-Path $root 'local';$temp=Join-Path $root 'temp'
[void][IO.Directory]::CreateDirectory($local);[void][IO.Directory]::CreateDirectory($temp)
$psi=New-Object Diagnostics.ProcessStartInfo
$psi.FileName=(Get-Item -LiteralPath $PackagePath).FullName
$psi.UseShellExecute=$false;$psi.WorkingDirectory=$root
foreach($key in @('TEMP','TMP')){$psi.EnvironmentVariables[$key]=$temp}
$psi.EnvironmentVariables['LOCALAPPDATA']=$local
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class KmccPreviewExit {
    [DllImport("kernel32.dll",SetLastError=true)]
    public static extern bool GetExitCodeProcess(IntPtr handle,out UInt32 code);
}
'@
$exe=$null;$ui=$null
$noticeLink=Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::Startup)) 'KMCC-Startup-Notification.lnk'
$noticeBefore=Test-Path -LiteralPath $noticeLink
try {
    $exe=[Diagnostics.Process]::Start($psi)
    $deadline=(Get-Date).AddSeconds(65);$trace=Join-Path $temp 'campus_install_trace.txt'
    do {
        $line=if(Test-Path -LiteralPath $trace){[IO.File]::ReadAllText($trace)}else{''}
        if($line -match 'started ui PID=(\d+)'){
            $ui=Get-Process -Id ([int]$Matches[1]) -ErrorAction SilentlyContinue
            if($ui){$ui.Refresh();if($ui.MainWindowHandle -ne [IntPtr]::Zero -and $ui.MainWindowTitle -like '*KMCC*'){break}}
        }
        Start-Sleep -Milliseconds 200
    }while((Get-Date) -lt $deadline)
    if(-not $ui -or $ui.MainWindowHandle -eq [IntPtr]::Zero -or $ui.MainWindowTitle -notlike '*KMCC*'){throw 'Double-click entry did not open the expected visible native client.'}
    $data=Join-Path $local 'CampusAutoLogin'
    $cfg=Get-Content -LiteralPath (Join-Path $data 'config.json') -Raw -Encoding UTF8|ConvertFrom-Json
    if($cfg.Account -or $cfg.Password -or $cfg.PortalUrl){throw 'Entry unexpectedly populated private settings'}
    if(Get-ScheduledTask -TaskName 'CampusAutoLogin' -ErrorAction SilentlyContinue){throw 'Opening installer registered a task without consent.'}
    if((Test-Path -LiteralPath $noticeLink) -ne $noticeBefore -or (Test-Path -LiteralPath (Join-Path $data 'startup-notify.enabled'))){throw 'Opening installer enabled startup notification without consent.'}
    # Hold a process handle before close; Get-Process does not retain exit codes on all PS 5.1 hosts.
    $handle=$ui.Handle
    if(-not $ui.CloseMainWindow()){throw 'Cannot close client window'}
    if(-not $ui.WaitForExit(12000)){throw 'Client did not exit after closing its native window'}
    [UInt32]$code=259
    if(-not [KmccPreviewExit]::GetExitCodeProcess($handle,[ref]$code) -or $code -ne 0){throw "Cannot verify clean native client exit: $code"}
    $boot=Get-Content -LiteralPath (Join-Path $temp 'campus_ui_boot.txt') -Raw
    if($boot -notmatch 'main-exit' -or $boot -match 'LOAD-ERROR|loop-error'){throw 'Application did not finish its normal close path'}

    [void][IO.Directory]::CreateDirectory($OutputDir)
    @{PackageEntryOpened=$true;VisibleNativeWindow=$true;CleanExit=$true;BlankCredentials=$true;RegisteredTask=$false;StartupNotifierOptInOnly=$true;LoginAttempted=$false} |
        ConvertTo-Json|Set-Content -LiteralPath (Join-Path $OutputDir 'real-entry.json') -Encoding UTF8
}finally{
    if($ui -and -not $ui.HasExited){$ui.Kill()}
    if($exe -and -not $exe.HasExited){[void]$exe.WaitForExit(5000)}
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

