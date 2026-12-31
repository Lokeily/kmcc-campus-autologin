#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'src\security-helpers.ps1')

function Assert-True([bool]$condition, [string]$message) {
    if (-not $condition) { throw $message }
}
function Assert-Throws([scriptblock]$action, [string]$message) {
    $threw = $false
    try { & $action | Out-Null } catch { $threw = $true }
    Assert-True $threw $message
}

# Parse real runtime source without executing the GUI, authentication, or installer.
foreach ($name in @('security-helpers.ps1','client-helpers.ps1','setup-task.ps1','setup-wizard.ps1','ui-wizard.ps1','notification-helpers.ps1','campus-autologin.ps1')) {
    $tokens = $null
    $errors = $null
    [void][Management.Automation.Language.Parser]::ParseFile((Join-Path $root "src\$name"), [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) { $errors | ForEach-Object { Write-Output ("Parse error line "+$_.Extent.StartLineNumber+": "+$_.Message) } }
    Assert-True ($errors.Count -eq 0) "Invalid PowerShell syntax: $name"
}

# Credential round-trip with real Windows DPAPI and a synthetic password.
$secret = 'offline-regression-marker'
$encoded = Protect-CampusPassword $secret
Assert-True ($encoded.StartsWith('dpapi:') -and $encoded -notlike "*$secret*") 'Password was not protected'
$encrypted = [Convert]::FromBase64String($encoded.Substring(6))
$decoded = [Security.Cryptography.ProtectedData]::Unprotect($encrypted, $null, [Security.Cryptography.DataProtectionScope]::LocalMachine)
Assert-True ([Text.Encoding]::UTF8.GetString($decoded) -ceq $secret) 'DPAPI round trip failed'
Assert-Throws { Protect-CampusPassword '' } 'Empty password did not fail'
& {
    function Invoke-CampusDpapiProtect([byte[]]$bytes) { throw 'Simulated Windows protection failure' }
    Assert-Throws { Protect-CampusPassword $secret } 'DPAPI failure did not abort'
}

# Synthetic protected deployment in an isolated temp folder only.
$tmp = Join-Path $env:RUNNER_TEMP ('kmcc-security-' + [guid]::NewGuid().ToString('N'))
try {
    Set-CampusSecureDirectory $tmp
    Assert-CampusSecureAcl $tmp
    Set-CampusSecureDirectory $tmp # existing directory remains compatible
    $pkg = Join-Path $tmp 'package'
    Set-CampusSecureDirectory $pkg
    $sample = Join-Path $pkg 'source.txt'
    Set-Content -LiteralPath $sample -Value 'offline fixture' -Encoding ASCII
    Add-CampusSecureFile $sample
    Assert-CampusSecureAcl $sample
    # Validation must reject an unexpected access rule. No application task is created.
    $acl = Get-Acl -LiteralPath $sample
    $users = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-545')
    $acl.SetAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
        $users, [Security.AccessControl.FileSystemRights]::Modify, [Security.AccessControl.AccessControlType]::Allow))
    Set-Acl -LiteralPath $sample -AclObject $acl
    Assert-Throws { Assert-CampusSecureAcl $sample } 'Unexpected write access was not rejected'
    Add-CampusSecureFile $sample

    # Execute the actual deployment stage against an isolated root, never a task.
    $deployRoot = Join-Path $tmp 'deployed'
    $sourceDir = Join-Path $root 'src'
    $deployed = Install-CampusSecurePackage $sourceDir $deployRoot
    Assert-CampusSecureAcl $deployRoot
    Assert-CampusSecureAcl $deployed
    foreach ($name in @('campus-autologin.ps1','toast.ps1','setup-task.ps1','uninstall.ps1',
        'elevate.ps1','install-admin.bat','security-helpers.ps1','notification-helpers.ps1')) {
        $sourceHash = (Get-FileHash -LiteralPath (Join-Path $sourceDir $name) -Algorithm SHA256).Hash
        $target = Join-Path $deployed $name
        Assert-CampusSecureAcl $target
        Assert-True ((Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash -eq $sourceHash) "Deployment bytes differ: $name"
    }
    $pointer = Join-Path $deployed 'data-path.txt'
    Assert-CampusSecureAcl $pointer
    Assert-True ((Get-Content -LiteralPath $pointer -Raw).Trim() -ceq $sourceDir) 'Deployment pointer incorrect'
    $emptySource = Join-Path $tmp 'empty-source'
    New-Item -ItemType Directory -Path $emptySource | Out-Null
    $failedRoot = Join-Path $tmp 'failed-deployment'
    Assert-Throws { Install-CampusSecurePackage $emptySource $failedRoot } 'Incomplete source accepted'
    Assert-True (-not (Test-Path -LiteralPath $failedRoot)) 'Incomplete source touched target'

    # Release verifier: purely local metadata and bytes, no download or execution.
    $artifact = Join-Path $pkg 'fixture.bin'
    [IO.File]::WriteAllBytes($artifact, [byte[]]@(1,2,3,4))
    $digest = (Get-FileHash -LiteralPath $artifact -Algorithm SHA256).Hash
    $tag = 'v1.2.3'
    $raw = [pscustomobject]@{
        name='KMCC-Campus-AutoConnect.exe'
        browser_download_url='https://github.com/Lokeily/kmcc-campus-autologin/releases/download/v1.2.3/KMCC-Campus-AutoConnect.exe'
        digest=('sha256:' + $digest)
        size=4
    }
    $release = [pscustomobject]@{ tag_name=$tag; assets=@($raw) }
    $asset = Get-CampusVerifiedAsset $release
    Assert-True ($null -ne $asset) 'Trusted fixture metadata rejected'
    Assert-True (Test-CampusAssetFile $artifact $asset) 'Matching bytes rejected'
    [IO.File]::WriteAllBytes($artifact, [byte[]]@(4,3,2,1))
    Assert-True (-not (Test-CampusAssetFile $artifact $asset)) 'Wrong digest accepted'
    [IO.File]::WriteAllBytes($artifact, [byte[]]@(1,2,3))
    Assert-True (-not (Test-CampusAssetFile $artifact $asset)) 'Wrong size accepted'
    $raw.digest = $null
    Assert-True ($null -eq (Get-CampusVerifiedAsset $release)) 'Missing metadata digest accepted'
    $raw.digest = 'sha256:' + $digest
    $raw.browser_download_url = 'https://example.invalid/KMCC-Campus-AutoConnect.exe'
    Assert-True ($null -eq (Get-CampusVerifiedAsset $release)) 'Unexpected origin accepted'
    $raw.browser_download_url = $asset.Url
    $release.tag_name = 'v1.2.4'
    Assert-True ($null -eq (Get-CampusVerifiedAsset $release)) 'Wrong version URL accepted'
} finally {
    Remove-Item -LiteralPath $tmp -Force -Recurse -ErrorAction SilentlyContinue
}
Write-Output 'Security helpers: syntax, Windows DPAPI round-trip/failure, actual ACL checks, and release integrity fixtures passed.'
