# Security helper tests (Windows PowerShell 5.1 compatible, ASCII output).
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'tools\security-common.ps1')

$script:pass = 0
$script:fail = 0
function Check([bool]$cond, [string]$name) {
    if ($cond) { $script:pass++; Write-Output ("PASS: " + $name) }
    else { $script:fail++; Write-Output ("FAIL: " + $name) }
}
function MakeTestZip([string]$path, [string[]]$entries) {
    $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::CreateNew)
    try {
        $zip = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Create)
        try {
            foreach ($name in $entries) {
                $e = $zip.CreateEntry($name)
                $w = New-Object System.IO.StreamWriter($e.Open())
                $w.Write("test")
                $w.Dispose()
            }
        } finally { $zip.Dispose() }
    } finally { $fs.Dispose() }
}

$tmp = New-SecureTempDir -Prefix 'w11cat_sectest'
try {
    # ---- hash / manifest ----
    $f = Join-Path $tmp 'data.bin'
    [IO.File]::WriteAllBytes($f, [byte[]](1,2,3,4,5))
    $h = Get-FileSha256Hex -Path $f
    Check ($h -match '^[0-9a-f]{64}$') 'sha256 format'
    Check (Test-FileSha256 -Path $f -ExpectedSha256 $h) 'sha256 match'
    Check (-not (Test-FileSha256 -Path $f -ExpectedSha256 ('0' * 64))) 'sha256 mismatch detected'
    $threw = $false
    try { Assert-FileSha256 -Path $f -ExpectedSha256 ('0' * 64) | Out-Null } catch { $threw = $true }
    Check $threw 'Assert-FileSha256 throws on mismatch'
    $sums = Join-Path $tmp 'SHA256SUMS.txt'
    [IO.File]::WriteAllText($sums, ("# comment`n" + $h + " *data.bin`n" + ('f' * 64) + "  other.zip`n"))
    Check ((Get-ExpectedHashFromSums -SumsPath $sums -FileName 'data.bin') -eq $h) 'manifest lookup by name'

    # ---- path validation ----
    Check ((Resolve-SafeLocalPath -Path 'C:\Windows\win.ini') -eq 'C:\Windows\win.ini') 'safe local path accepted'
    Check ($null -eq (Resolve-SafeLocalPath -Path 'C:\a\..\b')) 'traversal path rejected'
    Check ($null -eq (Resolve-SafeLocalPath -Path 'relative\file')) 'relative path rejected'
    Check ($null -eq (Resolve-SafeLocalPath -Path '\\server\share\x')) 'UNC path rejected'
    Check ($null -eq (Resolve-SafeLocalPath -Path '\\?\C:\x')) 'device path rejected'
    Check ($null -eq (Resolve-SafeLocalPath -Path 'C:\dir\NUL')) 'reserved device name rejected'
    Check ($null -eq (Resolve-SafeLocalPath -Path 'C:\dir\file:ads')) 'ADS path rejected'
    Check ($null -eq (Resolve-SafeLocalPath -Path ('C:\dir\a' + [char]9 + 'b'))) 'control char path rejected'

    # ---- zip safety ----
    Check (Test-ArchiveEntryNameSafe -Name 'w11cat-1.0.1/tools/install.ps1') 'zip entry valid'
    Check (-not (Test-ArchiveEntryNameSafe -Name '../evil.txt')) 'zip entry traversal rejected'
    Check (-not (Test-ArchiveEntryNameSafe -Name '/abs/evil.txt')) 'zip entry absolute rejected'
    Check (-not (Test-ArchiveEntryNameSafe -Name 'C:/evil.txt')) 'zip entry drive rejected'
    Check (-not (Test-ArchiveEntryNameSafe -Name 'foo\bar.txt')) 'zip entry backslash rejected'
    Check (-not (Test-ArchiveEntryNameSafe -Name 'a/b/../c')) 'zip entry inner traversal rejected'

    $goodZip = Join-Path $tmp 'good.zip'
    MakeTestZip -path $goodZip -entries @('w11cat-1.0.1/tools/install.ps1', 'w11cat-1.0.1/dist/w11cat.dll')
    $goodDest = Join-Path $tmp 'good_out'
    $info = Expand-SafeZipArchive -ZipPath $goodZip -DestDir $goodDest
    Check ($info.EntryCount -eq 2 -and (Test-Path -LiteralPath (Join-Path $goodDest 'w11cat-1.0.1\tools\install.ps1'))) 'safe zip extraction works'

    foreach ($badEntry in @('../evil.txt', '/abs.txt', 'w11cat-1.0.1/../../evil.txt', 'foo\bar.txt', 'C:/evil.txt')) {
        $bz = Join-Path $tmp ('bad_' + [Guid]::NewGuid().ToString('N') + '.zip')
        MakeTestZip -path $bz -entries @($badEntry)
        $rejected = $false
        try { Assert-SafeZipArchive -ZipPath $bz -DestDir (Join-Path $tmp 'bad_out') | Out-Null } catch { $rejected = $true }
        Check $rejected ("zip rejected invalid entry: " + $badEntry)
    }
    $smallLimitRejected = $false
    try { Assert-SafeZipArchive -ZipPath $goodZip -DestDir (Join-Path $tmp 'bad_out2') -MaxTotalBytes 3 | Out-Null } catch { $smallLimitRejected = $true }
    Check $smallLimitRejected 'zip uncompressed size limit enforced'

    # ---- scheduled task ownership ----
    $ownedTask = [pscustomobject]@{
        TaskName = 'w11cat'
        Description = 'w11cat managed'
        Actions = @([pscustomobject]@{ Execute = 'C:\Users\me\AppData\Local\w11cat\w11cat-watch.exe'; Arguments = '--dll "C:\Users\me\AppData\Local\w11cat\w11cat.dll"' })
    }
    Check (Test-W11CatTaskOwned -Task $ownedTask) 'owned task recognized (watcher exe)'
    $ownedLegacy = [pscustomobject]@{
        TaskName = 'w11cat'
        Description = 'w11cat'
        Actions = @([pscustomobject]@{ Execute = 'powershell.exe'; Arguments = '-File "C:\Users\me\AppData\Local\w11cat\watch.ps1" -DllPath "C:\x\w11cat.dll"' })
    }
    Check (Test-W11CatTaskOwned -Task $ownedLegacy) 'owned task recognized (legacy ps1)'
    $foreignTask = [pscustomobject]@{
        TaskName = 'w11cat'
        Description = 'some other software'
        Actions = @([pscustomobject]@{ Execute = 'C:\Other\service.exe'; Arguments = '--run' })
    }
    Check (-not (Test-W11CatTaskOwned -Task $foreignTask)) 'foreign task rejected'
    $weirdWatch = [pscustomobject]@{
        TaskName = 'w11cat'
        Description = 'w11cat'
        Actions = @([pscustomobject]@{ Execute = 'C:\Other\w11cat-watch.exe'; Arguments = '--dll C:\Other\w11cat.dll' })
    }
    Check (-not (Test-W11CatTaskOwned -Task $weirdWatch)) 'unrelated same-named watcher outside w11cat directory rejected'
    $managedTask = [pscustomobject]@{
        TaskName = 'w11cat'
        Description = 'w11cat managed [w11cat-managed]'
        Actions = @([pscustomobject]@{ Execute = 'D:\CustomDir\w11cat-watch.exe'; Arguments = '--dll "D:\CustomDir\w11cat.dll"' })
    }
    Check (Test-W11CatTaskOwned -Task $managedTask) 'managed custom-dir task recognized'

    # ---- install directory marker ----
    $idir = Join-Path $tmp 'install_dir'
    New-Item -ItemType Directory -Force -Path $idir | Out-Null
    Check (-not (Test-InstallDirOwned -InstallDir $idir)) 'missing marker not owned'
    [IO.File]::WriteAllText((Join-Path $idir 'install.json'), (@{ product = 'w11cat'; installDir = $idir } | ConvertTo-Json))
    Check (Test-InstallDirOwned -InstallDir $idir) 'valid marker owned'
    [IO.File]::WriteAllText((Join-Path $idir 'install.json'), (@{ product = 'other'; installDir = $idir } | ConvertTo-Json))
    Check (-not (Test-InstallDirOwned -InstallDir $idir)) 'foreign marker rejected'

    # ---- signature policy ----
    $unsigned = [pscustomobject]@{ Status = 'NotSigned'; IsSigned = $false; SignerSubject = ''; SignerThumbprint = '' }
    Check (Test-SignaturePolicy -Signature $unsigned -Required $false).Ok 'signature not required passes (unsigned mode)'
    Check (-not (Test-SignaturePolicy -Signature $unsigned -Required $true).Ok) 'required signature rejects unsigned'
    $validSig = [pscustomobject]@{ Status = 'Valid'; IsSigned = $true; SignerSubject = 'CN=w11cat Test Publisher'; SignerThumbprint = ('AB' * 20) }
    Check (Test-SignaturePolicy -Signature $validSig -Required $true -ExpectedSubject 'w11cat Test Publisher' -ExpectedThumbprint ('ab' * 20)).Ok 'valid signature + publisher accepted'
    Check (-not (Test-SignaturePolicy -Signature $validSig -Required $true -ExpectedSubject 'Other Publisher').Ok) 'wrong publisher rejected'
    Check (-not (Test-SignaturePolicy -Signature $validSig -Required $true -ExpectedThumbprint ('CD' * 20)).Ok) 'wrong thumbprint rejected'
    $badStatus = [pscustomobject]@{ Status = 'HashMismatch'; IsSigned = $true; SignerSubject = 'CN=w11cat Test Publisher'; SignerThumbprint = ('AB' * 20) }
    Check (-not (Test-SignaturePolicy -Signature $badStatus -Required $true -ExpectedSubject 'w11cat Test Publisher').Ok) 'invalid signature status rejected'
    $realInfo = Get-AuthenticodeInfo -Path (Join-Path (Split-Path -Parent $PSScriptRoot) 'dist\w11cat.dll')
    Check ($realInfo.Status -eq 'NotSigned' -and -not $realInfo.IsSigned) 'unsigned dist binary correctly reported NotSigned'

    # ---- ACL check/hardening ----
    $aclDir = Join-Path $tmp 'acl_dir'
    New-Item -ItemType Directory -Force -Path $aclDir | Out-Null
    $usersSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-545')
    $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($usersSid, [System.Security.AccessControl.FileSystemRights]::WriteData, [System.Security.AccessControl.AccessControlType]::Allow)
    $acl = Get-Acl -LiteralPath $aclDir
    $acl.AddAccessRule($rule)
    Set-Acl -LiteralPath $aclDir -AclObject $acl
    $probs = @(Get-InstallDirectoryAclProblems -Path $aclDir)
    Check ($probs.Count -gt 0) 'broad write ACL detected'
    $res = Protect-InstallDirectory -Path $aclDir
    $probs2 = @(Get-InstallDirectoryAclProblems -Path $aclDir)
    Check ($res.Changed -and $probs2.Count -eq 0) 'ACL hardened without broad write'

    Write-Output ("SECURITY_TESTS pass=" + $script:pass + " fail=" + $script:fail)
} finally {
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}
if ($script:fail -ne 0) { exit 1 }
exit 0
