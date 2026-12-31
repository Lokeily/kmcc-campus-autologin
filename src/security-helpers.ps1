#Requires -Version 5.1
# Defensive helpers. Importing this file performs no filesystem or network operations.

function Invoke-CampusDpapiProtect([byte[]]$bytes) {
    Add-Type -AssemblyName System.Security -ErrorAction Stop
    return ,([Security.Cryptography.ProtectedData]::Protect(
        $bytes, $null, [Security.Cryptography.DataProtectionScope]::LocalMachine))
}

function Protect-CampusPassword([string]$plain) {
    if ([string]::IsNullOrEmpty($plain)) { throw '密码为空，不能保存配置。' }
    $bytes = [Text.Encoding]::UTF8.GetBytes($plain)
    try {
        $enc = Invoke-CampusDpapiProtect $bytes
        if (-not $enc -or $enc.Length -eq 0) { throw 'No protected data' }
        return 'dpapi:' + [Convert]::ToBase64String($enc)
    } catch {
        throw 'Windows 密码保护不可用，已取消保存。请检查系统后重试，原配置不会被明文覆盖。'
    } finally {
        [Array]::Clear($bytes, 0, $bytes.Length)
    }
}

function New-CampusSecurityDescriptor([switch]$Directory) {
    $admin = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
    $system = [Security.Principal.SecurityIdentifier]::new('S-1-5-18')
    $users = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-545')
    if ($Directory) {
        $acl = [Security.AccessControl.DirectorySecurity]::new()
        $inherit = [Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [Security.AccessControl.InheritanceFlags]::ObjectInherit
    } else {
        $acl = [Security.AccessControl.FileSecurity]::new()
        $inherit = [Security.AccessControl.InheritanceFlags]::None
    }
    $acl.SetOwner($admin)
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($identity in @($admin, $system, $users)) {
        $rights = if ($identity -eq $users) {
            [Security.AccessControl.FileSystemRights]::ReadAndExecute
        } else { [Security.AccessControl.FileSystemRights]::FullControl }
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            $identity, $rights, $inherit, [Security.AccessControl.PropagationFlags]::None,
            [Security.AccessControl.AccessControlType]::Allow))
    }
    return $acl
}

function Assert-CampusSecureAcl([string]$path) {
    $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw '安装路径不是普通文件或目录。'
    }
    $acl = Get-Acl -LiteralPath $path -ErrorAction Stop
    $owner = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
    if ($owner -notin @('S-1-5-32-544','S-1-5-18') -or -not $acl.AreAccessRulesProtected) {
        throw '未能确认安装路径的安全所有者及权限。'
    }
    $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
    if ($rules.Count -ne 3) { throw '安装路径权限不符合要求。' }
    $seen = @{}
    foreach ($rule in $rules) {
        $sid = $rule.IdentityReference.Value
        if ($rule.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow -or $seen.ContainsKey($sid)) {
            throw '安装路径权限不符合要求。'
        }
        $seen[$sid] = $true
        $inherit = if ($item.PSIsContainer) {
            [Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [Security.AccessControl.InheritanceFlags]::ObjectInherit
        } else { [Security.AccessControl.InheritanceFlags]::None }
        if ($rule.IsInherited -or $rule.InheritanceFlags -ne $inherit -or
            $rule.PropagationFlags -ne [Security.AccessControl.PropagationFlags]::None) {
            throw '安装路径权限继承规则不符合要求。'
        }
        $rights = [int]$rule.FileSystemRights
        if ($sid -in @('S-1-5-32-544','S-1-5-18')) {
            if ($rights -ne [int][Security.AccessControl.FileSystemRights]::FullControl) { throw '安装路径权限不符合要求。' }
        } elseif ($sid -eq 'S-1-5-32-545') {
            $read = [int][Security.AccessControl.FileSystemRights]::ReadAndExecute
            $allowed = $read -bor [int][Security.AccessControl.FileSystemRights]::Synchronize
            if (($rights -band $read) -ne $read -or ($rights -band (-bnot $allowed)) -ne 0) {
                throw '安装路径权限不符合要求。'
            }
        } else { throw '安装路径权限不符合要求。' }
    }
}

function Set-CampusSecureDirectory([string]$path) {
    $parent = Get-Item -LiteralPath (Split-Path -Parent $path) -Force -ErrorAction Stop
    if (-not $parent.PSIsContainer -or ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw '安装父目录不可用。'
    }
    $acl = New-CampusSecurityDescriptor -Directory
    if (Test-Path -LiteralPath $path) {
        $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
        if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw '安装目录不可用。'
        }
        Set-Acl -LiteralPath $path -AclObject $acl -ErrorAction Stop
    } else {
        # Windows PowerShell uses .NET Framework: create directory with ACL at creation.
        [void][IO.Directory]::CreateDirectory($path, $acl)
    }
    Assert-CampusSecureAcl $path
}

function Add-CampusSecureFile([string]$path) {
    $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
    if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw '安装文件不可用。'
    }
    Set-Acl -LiteralPath $path -AclObject (New-CampusSecurityDescriptor) -ErrorAction Stop
    Assert-CampusSecureAcl $path
}

# Deploy only the isolated, verified package. This function never registers or starts tasks.
function Install-CampusSecurePackage([string]$sourceDir, [string]$rootDir) {
    $installFiles = @('campus-autologin.ps1', 'toast.ps1', 'setup-task.ps1', 'uninstall.ps1',
        'elevate.ps1', 'install-admin.bat', 'security-helpers.ps1', 'notification-helpers.ps1')
    foreach ($f in $installFiles) {
        if (-not (Test-Path -LiteralPath (Join-Path $sourceDir $f) -PathType Leaf)) {
            throw '安装文件不完整，请重新解包。'
        }
    }
    Set-CampusSecureDirectory $rootDir
    $packageDir = Join-Path $rootDir ('package-' + [guid]::NewGuid().ToString('N'))
    Set-CampusSecureDirectory $packageDir
    foreach ($f in $installFiles) {
        $target = Join-Path $packageDir $f
        Copy-Item -LiteralPath (Join-Path $sourceDir $f) -Destination $target -ErrorAction Stop
        Add-CampusSecureFile $target
    }
    $pointer = Join-Path $packageDir 'data-path.txt'
    Set-Content -LiteralPath $pointer -Value $sourceDir -Encoding UTF8 -ErrorAction Stop
    Add-CampusSecureFile $pointer
    Assert-CampusSecureAcl $rootDir
    Assert-CampusSecureAcl $packageDir
    foreach ($f in ($installFiles + 'data-path.txt')) {
        Assert-CampusSecureAcl (Join-Path $packageDir $f)
    }
    return $packageDir
}

function Get-CampusVerifiedAsset($release) {
    $tag = [string]$release.tag_name
    if ($tag -notmatch '^[vV]?[0-9]+(?:\.[0-9]+){1,3}$') { return $null }
    $expectedUrl = 'https://github.com/Lokeily/kmcc-campus-autologin/releases/download/' + $tag + '/KMCC-Campus-AutoConnect.exe'
    $assets = @($release.assets | Where-Object { $_.name -ceq 'KMCC-Campus-AutoConnect.exe' })
    if ($assets.Count -ne 1) { return $null }
    $asset = $assets[0]
    if ([string]$asset.browser_download_url -cne $expectedUrl -or
        [string]$asset.digest -notmatch '^sha256:([a-fA-F0-9]{64})$') { return $null }
    $digest = $Matches[1]
    $size = [long]0
    if (-not [long]::TryParse([string]$asset.size, [ref]$size) -or $size -le 0 -or $size -gt 200MB) { return $null }
    return [pscustomobject]@{ Url=$expectedUrl; SHA256=$digest.ToUpperInvariant(); Size=$size }
}

function Test-CampusAssetFile([string]$path, $asset) {
    if (-not $asset -or -not (Test-Path -LiteralPath $path -PathType Leaf)) { return $false }
    try {
        $file = Get-Item -LiteralPath $path -Force -ErrorAction Stop
        if (($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or $file.Length -ne $asset.Size) { return $false }
        return (Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash -eq $asset.SHA256
    } catch { return $false }
}
