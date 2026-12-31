#Requires -Version 5.1
# UI input, local status and privacy-safe diagnostics. Importing performs no I/O.
function Get-CampusInputValidation([string]$Account, [string]$Password, [string]$Portal, [switch]$RequirePortal) {
    if ([string]::IsNullOrWhiteSpace($Account) -or $Account.Length -gt 512 -or $Account -match '[\x00-\x1f\x7f]') {
        return [pscustomobject]@{ Valid=$false; Field='Account'; Message='请输入有效的上网账号。'; Portal='' }
    }
    if ([string]::IsNullOrEmpty($Password) -or $Password.Length -gt 512 -or $Password -match '[\x00-\x1f\x7f]') {
        return [pscustomobject]@{ Valid=$false; Field='Password'; Message='请输入有效的上网密码。'; Portal='' }
    }
    if ([string]::IsNullOrWhiteSpace($Portal)) {
        if ($RequirePortal) { return [pscustomobject]@{ Valid=$false; Field='Portal'; Message='请填写并核对本校认证页地址。'; Portal='' } }
        return [pscustomobject]@{ Valid=$true; Field=''; Message=''; Portal='' }
    }
    $candidate = $Portal.Trim()
    if ($candidate -notmatch '^[A-Za-z][A-Za-z0-9+.-]*://') { $candidate = 'http://' + $candidate }
    $uri = $null
    if ($candidate.Length -gt 2048 -or $candidate -match '[\s\x00-\x1f\x7f]' -or
        -not [Uri]::TryCreate($candidate, [UriKind]::Absolute, [ref]$uri) -or
        $uri.Scheme -notin @('http','https') -or -not $uri.Host -or $uri.UserInfo -or $uri.Fragment) {
        return [pscustomobject]@{ Valid=$false; Field='Portal'; Message='认证页地址需要是有效的 HTTP 或 HTTPS 地址，且不能包含凭据信息。'; Portal='' }
    }
    return [pscustomobject]@{ Valid=$true; Field=''; Message=''; Portal=$candidate }
}

function Get-CampusLocalMetrics([string]$InstallDir, [datetime]$Now = (Get-Date)) {
    $result = [pscustomobject]@{
        HasConfig=(Test-Path -LiteralPath (Join-Path $InstallDir 'config.json') -PathType Leaf)
        Configured=$false; Alive=$false; Heartbeat='暂无记录'; Paused=$false; PauseRemaining=''; Drops=$null; AvgMs=$null
    }
    if($result.HasConfig){
        try {
            $cfg=Get-Content -LiteralPath (Join-Path $InstallDir 'config.json') -Raw -Encoding UTF8|ConvertFrom-Json
            $result.Configured=(-not [string]::IsNullOrWhiteSpace([string]$cfg.Account) -and -not [string]::IsNullOrWhiteSpace([string]$cfg.PortalUrl))
        } catch { }
    }
    try {
        $pausePath = Join-Path $InstallDir 'pause.flag'
        if (Test-Path -LiteralPath $pausePath -PathType Leaf) {
            $age = ($Now - [datetime]((Get-Content -LiteralPath $pausePath -Raw -Encoding UTF8 | ConvertFrom-Json).PausedAt)).TotalHours
            if ($age -ge 0 -and $age -lt 12) { $result.Paused=$true; $result.PauseRemaining=([Math]::Ceiling(12-$age)).ToString() + ' 小时内自动恢复' }
        }
    } catch { }
    try {
        $state = Join-Path $InstallDir 'runtime-state.json'
        if (-not (Test-Path -LiteralPath $state -PathType Leaf)) { return $result }
        $j = Get-Content -LiteralPath $state -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($j.UpdatedAt) {
            $age = ($Now - [datetime]$j.UpdatedAt).TotalMinutes
            if ($age -ge 0) {
                $result.Alive = ($age -lt 7)
                $result.Heartbeat = if ($age -lt 1) { '刚刚' } elseif ($age -lt 1440) { "$([Math]::Floor($age)) 分钟前" } else { '超过一天' }
            }
        }
        if ($j.UpdatedAt -and $age -ge 0 -and ([datetime]$j.UpdatedAt).Date -eq $Now.Date -and [string]$j.StatsDay -eq $Now.ToString('yyyy-MM-dd')) {
            $d = 0; $a = 0
            if ([int]::TryParse([string]$j.DropsToday, [ref]$d) -and $d -ge 0 -and $d -le 1000000) { $result.Drops = $d }
            if ([int]::TryParse([string]$j.AvgGrabMs, [ref]$a) -and $a -gt 0 -and $a -le 3600000) { $result.AvgMs = $a }
        }
    } catch { }
    return $result
}

function Get-CampusDiagnosticText([string]$InstallDir, [string]$Version, [string]$NetworkLabel = '尚未检测', [datetime]$Now = (Get-Date)) {
    $m = Get-CampusLocalMetrics $InstallDir $Now
    $safeNetwork = if ($NetworkLabel -in @('公网探测可达','公网可达','门户可达，公网待确认','门户可达，公网不可达','未检测到连通','状态未知','尚未检测','离线预览')) { $NetworkLabel } else { '状态未知' }
    $summary = @(
        'KMCC 客户端诊断摘要（本地生成，未上传）',
        "软件版本：$Version",
        "系统版本：$([Environment]::OSVersion.VersionString)",
        "配置文件：$(if ($m.Configured) {'已有设置（不包含内容）'} elseif($m.HasConfig) {'文件存在，尚未配置'}else {'未配置'})",
        "守护心跳：$($m.Heartbeat)",
        "自动联网：$(if ($m.Paused) {'暂停'} elseif ($m.Alive) {'守护有心跳'} else {'状态待确认'})",
        "网络检测：$safeNetwork",
        "今日掉线：$(if ($null -eq $m.Drops) {'暂无数据'} else {$m.Drops})",
        "平均重连：$(if ($null -eq $m.AvgMs) {'暂无数据'} else {$m.AvgMs.ToString()+' ms'})"
    )
    # Count predefined categories from the recent log only; never export its raw text.
    $log = Join-Path $InstallDir 'campus-autologin.log'
    $counts = [ordered]@{ '认证被拒绝'=0; '网络异常'=0; '重连成功'=0; '配置已更新'=0 }
    try {
        if (Test-Path -LiteralPath $log -PathType Leaf) {
            foreach ($line in @(Get-Content -LiteralPath $log -Tail 100 -Encoding UTF8 -ErrorAction Stop)) {
                if ($line -match '登录被网关拒绝|账号或密码错误') { $counts['认证被拒绝']++ }
                elseif ($line -match '登录请求异常|循环异常|检测到断网') { $counts['网络异常']++ }
                elseif ($line -match '抢回成功|连接成功') { $counts['重连成功']++ }
                elseif ($line -match '配置已更新') { $counts['配置已更新']++ }
            }
        }
    } catch { }
    $summary += '最近最多 100 行守护日志（只统计事件类型，不含原文）：'
    foreach ($key in $counts.Keys) { $summary += "  ${key}：$($counts[$key])" }
    $summary += '隐私：未导出配置内容或原始日志、账号、密码、地址、设备名、WiFi 名称或安装路径。'
    return ($summary -join "`r`n")
}

function Test-CampusTcpStatus([string]$HostName, [int]$Port, [int]$TimeoutMs = 600) {
    $client = [Net.Sockets.TcpClient]::new()
    $wait = $null
    try {
        $ar = $client.BeginConnect($HostName, $Port, $null, $null)
        $wait = $ar.AsyncWaitHandle
        if (-not $wait.WaitOne($TimeoutMs)) { return $false }
        $client.EndConnect($ar)
        return $client.Connected
    } catch { return $false }
    finally { if ($wait) { $wait.Dispose() }; $client.Dispose() }
}

# Only normal read-only TCP checks. This function never submits authentication.
function Invoke-CampusBackgroundProbe([string]$InstallDir) {
    $net = Test-CampusTcpStatus '223.5.5.5' 53
    $portal = $null
    if (-not $net) {
        try {
            $configPath = Join-Path $InstallDir 'config.json'
            if (Test-Path -LiteralPath $configPath -PathType Leaf) {
                $url = [string]((Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json).PortalUrl)
                $uri = $null
                if ([Uri]::TryCreate($url, [UriKind]::Absolute, [ref]$uri) -and $uri.Scheme -in @('http','https') -and $uri.Host -and -not $uri.UserInfo) {
                    $portal = Test-CampusTcpStatus $uri.Host $uri.Port
                }
            }
        } catch { }
    }
    $label = if ($net) { '公网探测可达' } elseif ($portal -eq $true) { '门户可达，公网待确认' } elseif ($portal -eq $false) { '未检测到连通' } else { '状态未知' }
    return [pscustomobject]@{ Net=$net; Portal=$portal; Label=$label; CheckedAt=(Get-Date -Format 'HH:mm:ss') }
}

# Atomic config save: only protected credentials, previous config remains if writing fails.
function Save-CampusClientConfig([string]$Path, $Config) {
    if ([string]$Config.Password -notmatch '^dpapi:[A-Za-z0-9+/=]+$') { throw '密码尚未受到保护，配置未保存。' }
    $dir=Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { New-Item -ItemType Directory -Path $dir -ErrorAction Stop | Out-Null }
    $temp=Join-Path $dir ('config-'+[guid]::NewGuid().ToString('N')+'.tmp')
    try {
        $Config | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $temp -Encoding UTF8 -ErrorAction Stop
        if (Test-Path -LiteralPath $Path -PathType Leaf) { [IO.File]::Replace($temp,$Path,[System.Management.Automation.Language.NullString]::Value) }
        else { [IO.File]::Move($temp,$Path) }
    } finally {
        if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue }
    }
}

# Deployment and user settings are separate. Do not mutate either file on
# cancellation or uncertain/failed elevated setup. The caller must have verified
# the existing setup-task process returned success before committing.
function Complete-CampusClientSetup([string]$InstallDir, $Config, [bool]$DeploymentVerified) {
    if (-not $DeploymentVerified) {
        return [pscustomobject]@{ Committed=$false; PauseCleared=$false }
    }
    Save-CampusClientConfig (Join-Path $InstallDir 'config.json') $Config
    # Only after successful atomic save: the user's explicit enable action may
    # clear an existing pause. If removal fails, report that fact independently.
    $pause=Join-Path $InstallDir 'pause.flag'
    try {
        if (Test-Path -LiteralPath $pause) { Remove-Item -LiteralPath $pause -Force -ErrorAction Stop }
        $cleared=-not (Test-Path -LiteralPath $pause -ErrorAction Stop)
    } catch { $cleared=$false }
    return [pscustomobject]@{ Committed=$true; PauseCleared=$cleared }
}

# Read-only preparation routines used on a separate UI worker. No credentials are passed.
function Detect-AuthParams([string]$portal) {
    $res = [pscustomobject]@{ Mode = 'md5'; Pid = '2'; Calg = '12345678'; Ok = $false }
    try {
        $wc = New-Object CampusTimedWebClient
        $wc.Proxy = $null
        $wc.Headers.Add('User-Agent', 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)')
        $bytes = $wc.DownloadData($portal)
        $text = $null
        try { $text = (New-Object System.Text.UTF8Encoding -ArgumentList $false,$true).GetString($bytes) }
        catch { $text = [System.Text.Encoding]::GetEncoding('GB18030').GetString($bytes) }
        $all = $text
        $refs = [regex]::Matches($text, 'src\s*=\s*["'']([^"'']+\.js)["'']') |
                ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique -First 8
        foreach ($js in $refs) {
            try {
                $base = New-Object Uri -ArgumentList $portal
                $ju = (New-Object Uri -ArgumentList $base,$js).AbsoluteUri
                $jb = $wc.DownloadData($ju)
                $jt = $null
                try { $jt = (New-Object System.Text.UTF8Encoding -ArgumentList $false,$true).GetString($jb) }
                catch { $jt = [System.Text.Encoding]::GetEncoding('GB18030').GetString($jb) }
                $all += "`n" + $jt
            } catch { }
        }
        $isMd5 = ($all -match '(?i)md5|xproc')
        $pv = $null; $cv = $null
        if ($all -match '\bpid\s*=\s*["'']?([0-9A-Za-z]{1,10})["'']?') { $pv = $Matches[1] }
        if ($all -match '\bcalg\s*=\s*["'']?([0-9A-Za-z]{1,16})["'']?') { $cv = $Matches[1] }
        $res.Mode = if ($isMd5) { 'md5' } else { 'plain' }
        if ($pv) { $res.Pid = $pv }
        if ($cv) { $res.Calg = $cv }
        $res.Ok = $true
    } catch { } finally { if($wc){$wc.Dispose()} }
    return $res
}

# 探测目标自动优选: 实测各候选 DNS 的 TCP:53 延迟, 选最快且 3/3 成功的两个
# 换学校/换网络环境时自动适配, 不再写死固定目标
function Select-BestProbeHosts {
    $candidates = @('223.5.5.5', '114.114.114.114', '8.8.8.8', '119.29.29.29', '9.9.9.9')
    $results = @()
    foreach ($h in $candidates) {
        $ok = 0; $sum = 0.0
        for ($i = 0; $i -lt 3; $i++) {
            try {
                $sw = [System.Diagnostics.Stopwatch]::StartNew()
                if(Test-CampusTcpStatus $h 53 700){$ok++;$sum+=$sw.Elapsed.TotalMilliseconds}
                $sw.Stop()
            } catch { }
            Start-Sleep -Milliseconds 50
        }
        if ($ok -ge 3) { $results += [pscustomobject]@{ Host = $h; Avg = [int]($sum / 3) } }
    }
    $best = @($results | Sort-Object Avg | Select-Object -First 2)
    if ($best.Count -ge 2) {
        return @{ Hosts = @($best | ForEach-Object { $_.Host }); Detail = (($best | ForEach-Object { "$($_.Host)($($_.Avg)ms)" }) -join ', ') }
    }
    return @{ Hosts = @('223.5.5.5', '114.114.114.114'); Detail = '223.5.5.5, 114.114.114.114 (默认)' }
}

# Only school-published fixed entry points; do not send app-stored credentials or
# discover/guess private account APIs. User completes all actions in their browser.
function Get-CampusOfficialAccountLinks([string]$campus) {
    switch -CaseSensitive ($campus) {
        'Yanglin' { return [pscustomobject]@{ Campus='杨林校区'; Account='https://ylwf.ynnubs.com/Self/login/?302=LI'; Recharge='http://ylwf.ynnubs.com/WebPay'; Legacy='http://ylwf.ynnubs.com/Self/dashboard'; Qr='webpay_yanglin.png' } }
        'Haiyuan' { return [pscustomobject]@{ Campus='海源校区'; Account='https://hywf.ynnubs.com/Self/login/?302=LI'; Recharge='http://hywf.ynnubs.com/WebPay'; Legacy=''; Qr='webpay_haiyuan.png' } }
        default { return $null }
    }
}
