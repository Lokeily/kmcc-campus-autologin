#Requires -Version 5.1
# Startup notification evidence is local, short-lived, and independent of login retries.
# No credentials, raw portal responses, or destination commands are stored.
function Get-CampusBootStamp {
    try {
        $os=Get-CimInstance Win32_OperatingSystem -Property LastBootUpTime -ErrorAction Stop
        return ([datetime]$os.LastBootUpTime).ToUniversalTime().ToString('yyyyMMddHHmmss',[Globalization.CultureInfo]::InvariantCulture)
    } catch { return '' }
}
function Get-CampusNoticeEvidence([bool]$SamePortal,[bool]$HasMessage,[string]$Message,[string]$Title){
    if(-not $SamePortal){return ''}
    if($Message -match '(?i)拒绝|失败|错误|not\s+online|offline|denied|failure|wrong|invalid'){return ''}
    if($HasMessage -and $Message.Trim() -match '(?i)^(?:clientip online|ip already online|already online|已在线)[.!。！]?$'){return 'ConfirmedOnline'}
    if($HasMessage -and $Message.Trim() -match '(?i)^(?:login success(?:ful)?|认证成功|登录成功)[.!。！]?$'){return 'Accepted'}
    # A successful same-origin response must contain an explicitly positive response
    # title (not arbitrary HTML) and no denial. No marker means no notification.
    if(-not $Message -and $Title.Trim() -match '(?i)^(?:login success(?:ful)?|认证成功|登录成功)[.!。！]?$'){return 'Accepted'}
    return ''
}
function Test-CampusStartupCandidate([string]$Boot,[string]$Evidence,[bool]$Enabled,[bool]$OnCampus,[datetime]$NowUtc=[datetime]::UtcNow) {
    if(-not $Enabled -or -not $OnCampus -or $Evidence -notin @('Accepted','ConfirmedOnline')){return $false}
    $dt=[datetime]::MinValue
    if(-not [datetime]::TryParseExact($Boot,'yyyyMMddHHmmss',[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::AssumeUniversal,[ref]$dt)){return $false}
    $age=($NowUtc.ToUniversalTime()-$dt.ToUniversalTime()).TotalMinutes
    return ($age -ge 0 -and $age -le 5)
}
function Get-CampusNoticeAdapter([string]$Portal,[string]$Wifi){
    try{
        $ip=$null;$hostName=([uri]$Portal).Host;$idx=0
        if([Net.IPAddress]::TryParse($hostName,[ref]$ip)){
            $route=@(Find-NetRoute -RemoteIPAddress $ip.ToString() -ErrorAction Stop | Where-Object {$_.DestinationPrefix -and $_.InterfaceIndex} | Select-Object -First 1)
            if($route.Count){$idx=[int]$route[0].InterfaceIndex}
        } elseif($Wifi){
            $profiles=@(Get-NetConnectionProfile -ErrorAction Stop|Where-Object {$_.Name -ceq $Wifi})
            if($profiles.Count -eq 1){$idx=[int]$profiles[0].InterfaceIndex}
        }
        if($idx -le 0){return $null}
        foreach($nic in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()){
            if($nic.OperationalStatus -ne 'Up' -or $nic.NetworkInterfaceType -eq 'Loopback'){continue}
            $props=$nic.GetIPProperties()
            try{if($props.GetIPv4Properties().Index -ne $idx){continue}}catch{continue}
            $ips=[string[]]@($props.UnicastAddresses|Where-Object {$_.Address.AddressFamily -eq 'InterNetwork' -and $_.Address.ToString() -notmatch '^169\.254\.'}|ForEach-Object {$_.Address.ToString()})
            $gws=[string[]]@($props.GatewayAddresses|Where-Object {$_.Address.AddressFamily -eq 'InterNetwork'}|ForEach-Object {$_.Address.ToString()})
            if(-not $ips.Count -or -not $gws.Count){return $null}
            [Array]::Sort($ips,[StringComparer]::Ordinal);[Array]::Sort($gws,[StringComparer]::Ordinal)
            $fingerprint=$nic.Id.ToUpperInvariant()+'|'+($ips -join ',')+'|'+($gws -join ',')
            $sha=[Security.Cryptography.SHA256]::Create()
            try{$hash=([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($fingerprint)))).Replace('-','')}finally{$sha.Dispose()}
            return [pscustomobject]@{Adapter=$nic.Id.ToUpperInvariant();Fingerprint=$hash}
        }
    }catch{}
    return $null
}
# Current user's Startup shortcut; no service or scheduled task and no policy override.
function Set-CampusStartupNotifier([string]$InstallDir,[bool]$Enabled,[string]$StartupDir=[Environment]::GetFolderPath([Environment+SpecialFolder]::Startup)){
    if(-not $StartupDir -or -not (Test-Path -LiteralPath $StartupDir -PathType Container)){throw '无法访问当前用户启动项。'}
    $link=Join-Path $StartupDir 'KMCC-Startup-Notification.lnk'
    $marker=Join-Path $InstallDir 'startup-notify.enabled'
    if(-not $Enabled){
        if(Test-Path -LiteralPath $marker){Remove-Item -LiteralPath $marker -Force -ErrorAction Stop}
        if(Test-Path -LiteralPath $link){Remove-Item -LiteralPath $link -Force -ErrorAction Stop}
        return
    }
    $target=Join-Path $InstallDir 'startup-notifier.exe'
    if(-not (Test-Path -LiteralPath $target -PathType Leaf)){throw '当前安装包不包含 Windows 通知器。'}
    $shell=New-Object -ComObject WScript.Shell
    try{
        $shortcut=$shell.CreateShortcut($link)
        $shortcut.TargetPath=$target;$shortcut.WorkingDirectory=$InstallDir;$shortcut.Description='校园网开机连接结果通知'
        $shortcut.Save()
        if(-not (Test-Path -LiteralPath $link -PathType Leaf)){throw '未能创建当前用户通知启动项。'}
        [IO.File]::WriteAllText($marker,'enabled',[Text.Encoding]::ASCII)
    }finally{if($shortcut){[void][Runtime.InteropServices.Marshal]::ReleaseComObject($shortcut)};if($shell){[void][Runtime.InteropServices.Marshal]::ReleaseComObject($shell)}}
}
