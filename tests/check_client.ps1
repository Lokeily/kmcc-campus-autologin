#Requires -Version 5.1
$ErrorActionPreference='Stop'
$repo=Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'src\client-helpers.ps1')
. (Join-Path $repo 'src\notification-helpers.ps1')
. (Join-Path $repo 'src\security-helpers.ps1')
function Assert-True([bool]$ok,[string]$msg){if(-not $ok){throw $msg}}
function Assert-Throws([scriptblock]$action,[string]$msg){
    $failed=$false
    try{&$action|Out-Null}catch{$failed=$true}
    Assert-True $failed $msg
}
$yl=Get-CampusOfficialAccountLinks 'Yanglin';$hy=Get-CampusOfficialAccountLinks 'Haiyuan'
Assert-True ($yl.Account -ceq 'https://ylwf.ynnubs.com/Self/login/?302=LI' -and $yl.Recharge -ceq 'http://ylwf.ynnubs.com/WebPay' -and $yl.Legacy -ceq 'http://ylwf.ynnubs.com/Self/dashboard') 'Yanglin official account links changed'
Assert-True ($hy.Account -ceq 'https://hywf.ynnubs.com/Self/login/?302=LI' -and $hy.Recharge -ceq 'http://hywf.ynnubs.com/WebPay' -and -not $hy.Legacy) 'Haiyuan official account links changed'
Assert-True ($null -eq (Get-CampusOfficialAccountLinks 'https://unknown.example.invalid/')) 'Unrecognized account center host accepted'
Assert-True ((Get-FileHash -Algorithm SHA256 (Join-Path $repo ('src\'+$yl.Qr))).Hash -ieq '03abfb2e0e79d050adb8cee6959e52c98d0eaa34e116cff095d5690101066fba') 'Yanglin QR does not match independently decoded source'
Assert-True ((Get-FileHash -Algorithm SHA256 (Join-Path $repo ('src\'+$hy.Qr))).Hash -ieq 'c69aabfe0c2c64e6d6ab15c251b026cebf4854261fdd154d6169324d959898a0') 'Haiyuan QR does not match independently decoded source'
Assert-True (Get-CampusInputValidation 'test-user' 'test-pass' '' ).Valid 'blank optional portal rejected'
Assert-True (Get-CampusInputValidation 'test-user' 'test-pass' '127.0.0.1/0.htm' -RequirePortal).Valid 'HTTP portal shorthand rejected'
Assert-True (-not (Get-CampusInputValidation '' 'test-pass' '').Valid) 'blank username accepted'
Assert-True (-not (Get-CampusInputValidation 'test-user' '' '').Valid) 'blank password accepted'
Assert-True (-not (Get-CampusInputValidation 'test-user' 'test-pass' 'file:///tmp/test').Valid) 'invalid scheme accepted'
Assert-True (-not (Get-CampusInputValidation 'test-user' 'test-pass' 'http://u:p@example.invalid/').Valid) 'userinfo accepted'
Assert-True (-not (Get-CampusInputValidation 'test-user' 'test-pass' '' -RequirePortal).Valid) 'missing required portal accepted'
$tmp=Join-Path $env:RUNNER_TEMP ('kmcc-client-fixture-'+[guid]::NewGuid().ToString('N'))
try{
    New-Item -ItemType Directory -Path $tmp|Out-Null
    $bootNow=[datetime]::UtcNow;$boot=$bootNow.AddMinutes(-2).ToString('yyyyMMddHHmmss')
    Assert-True ((Get-CampusNoticeEvidence $true $true '登录成功' '') -eq 'Accepted') 'Confirmed auth evidence rejected'
    Assert-True ((Get-CampusNoticeEvidence $true $true 'clientip online' '') -eq 'ConfirmedOnline') 'Online portal evidence rejected'
    Assert-True (-not (Get-CampusNoticeEvidence $true $true 'not online' '')) 'Negative portal response marked successful'
    Assert-True (-not (Get-CampusNoticeEvidence $true $false '' '')) 'TCP or blank unrelated response marked successful'
    Assert-True (-not (Get-CampusNoticeEvidence $false $true '登录成功' '')) 'Foreign origin marked successful'
    Assert-True (Test-CampusStartupCandidate $boot 'Accepted' $true $true $bootNow) 'Valid startup evidence rejected'
    Assert-True (-not (Test-CampusStartupCandidate $boot 'Accepted' $false $true $bootNow)) 'Opt-out ignored'
    Assert-True (-not (Test-CampusStartupCandidate $boot 'Accepted' $true $false $bootNow)) 'Non-campus notification allowed'
    Assert-True (-not (Test-CampusStartupCandidate $boot 'Accepted' $true $true $bootNow.AddMinutes(10))) 'Stale startup notice accepted'
    # Only a disposable folder: create and remove a real user-level shortcut without
    # ever writing the runner's Startup directory or executing the target.
    $fixtureStartup=Join-Path $tmp 'startup';$fixtureInstaller=Join-Path $tmp 'notification-bin'
    New-Item -ItemType Directory -Path $fixtureStartup,$fixtureInstaller|Out-Null
    [IO.File]::WriteAllBytes((Join-Path $fixtureInstaller 'startup-notifier.exe'),[byte[]](77,90))
    Set-CampusStartupNotifier $fixtureInstaller $true $fixtureStartup
    Assert-True ((Test-Path (Join-Path $fixtureStartup 'KMCC-Startup-Notification.lnk')) -and (Test-Path (Join-Path $fixtureInstaller 'startup-notify.enabled'))) 'Explicit user notice opt-in not staged'
    Set-CampusStartupNotifier $fixtureInstaller $false $fixtureStartup
    Assert-True (-not (Test-Path (Join-Path $fixtureStartup 'KMCC-Startup-Notification.lnk')) -and -not (Test-Path (Join-Path $fixtureInstaller 'startup-notify.enabled'))) 'Opt-out did not remove startup marker/shortcut'
    $now=Get-Date
    $empty=Get-CampusLocalMetrics $tmp $now
    Assert-True ($null -eq $empty.Drops -and -not $empty.Alive -and -not $empty.Configured) 'missing metrics made up'
    @{UpdatedAt=$now.AddMinutes(-1).ToString('o');StatsDay=$now.ToString('yyyy-MM-dd');DropsToday=2;AvgGrabMs=480;LastWifiSsid='PRIVATE-SSID-fixture'} |
        ConvertTo-Json | Set-Content -LiteralPath (Join-Path $tmp 'runtime-state.json')
    @{PausedAt=$now.AddHours(-2).ToString('o')} | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $tmp 'pause.flag')
    $metric=Get-CampusLocalMetrics $tmp $now
    Assert-True ($metric.Alive -and $metric.Paused -and $metric.Drops -eq 2 -and $metric.AvgMs -eq 480) 'metrics wrong'
    @{UpdatedAt=$now.AddMinutes(10).ToString('o');StatsDay=$now.AddDays(-1).ToString('yyyy-MM-dd');DropsToday=99;AvgGrabMs=900} |
        ConvertTo-Json | Set-Content -LiteralPath (Join-Path $tmp 'runtime-state.json')
    $metric=Get-CampusLocalMetrics $tmp $now
    Assert-True (-not $metric.Alive -and $null -eq $metric.Drops) 'future or stale metrics accepted'
    @{UpdatedAt=$now.AddMinutes(20).ToString('o');StatsDay=$now.ToString('yyyy-MM-dd');DropsToday=3;AvgGrabMs=440} |
        ConvertTo-Json | Set-Content -LiteralPath (Join-Path $tmp 'runtime-state.json')
    $badClock=Get-CampusLocalMetrics $tmp $now
    Assert-True (-not $badClock.Alive -and $null -eq $badClock.Drops -and $null -eq $badClock.AvgMs) 'Future heartbeat cannot establish current metrics'
    $cfg=Join-Path $tmp 'config.json'
    $password=Protect-CampusPassword 'PRIVATE-PASS-fixture'
    Save-CampusClientConfig $cfg @{Account='PRIVATE-USER-fixture';Password=$password;PortalUrl='http://private.example.invalid'}
    Assert-True (Get-CampusLocalMetrics $tmp $now).Configured 'saved user config not recognized'
    $before=Get-Content -LiteralPath $cfg -Raw
    Assert-Throws { Save-CampusClientConfig $cfg @{Account='x';Password='plain'} } 'plaintext password allowed'
    Assert-True ((Get-Content -LiteralPath $cfg -Raw) -ceq $before) 'failed save changed previous config'
    $pause=Join-Path $tmp 'pause.flag'
    $beforePause=Get-Content -LiteralPath $pause -Raw
    $cancelled=Complete-CampusClientSetup $tmp @{Account='cancelled';Password=$password} $false
    Assert-True (-not $cancelled.Committed) 'unverified deployment committed settings'
    Assert-True ((Get-Content -LiteralPath $cfg -Raw) -ceq $before) 'cancelled deployment changed previous config'
    Assert-True ((Get-Content -LiteralPath $pause -Raw) -ceq $beforePause) 'cancelled deployment changed pause state'
    Assert-Throws { Complete-CampusClientSetup $tmp @{Account='x';Password='plain'} $true } 'failed protected save accepted'
    Assert-True ((Get-Content -LiteralPath $cfg -Raw) -ceq $before) 'failed verified-deployment save changed previous config'
    Assert-True ((Get-Content -LiteralPath $pause -Raw) -ceq $beforePause) 'failed config save changed pause marker'
    $fresh=Join-Path $tmp 'fresh'
    $emptyCommit=Complete-CampusClientSetup $fresh @{Account='cancelled';Password=$password} $false
    Assert-True (-not $emptyCommit.Committed -and -not (Test-Path -LiteralPath $fresh)) 'first-run cancellation wrote files'
    $saved=Complete-CampusClientSetup $tmp @{Account='new';Password=$password} $true
    Assert-True ($saved.Committed -and $saved.PauseCleared -and -not (Test-Path -LiteralPath $pause)) 'successful deployment did not commit and enable'
    Assert-True ((Get-Content -LiteralPath $cfg -Raw | ConvertFrom-Json).Account -eq 'new') 'replacement config failed'
    '登录被网关拒绝 PRIVATE-USER-fixture PRIVATE-PASS-fixture http://private.example.invalid','重连成功 PRIVATE-SSID-fixture' |
        Set-Content -LiteralPath (Join-Path $tmp 'campus-autologin.log') -Encoding UTF8
    $text=Get-CampusDiagnosticText $tmp 'v1.3.0' '公网可达' $now
    Assert-True ($text -notmatch 'PRIVATE-|private\.example|http://|diag_fixture|dpapi:') 'diagnostic disclosed raw data'
    Assert-True ($text -match '认证被拒绝：1') 'diagnostic event count missing'
}finally{Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue}
Write-Output 'Client validation, local metrics, atomic protected config, and privacy-safe diagnostics passed offline.'
