# End-to-end tests of the generated trusted bootstrap (file:// mock sources):
# signature verification, manifest binding, ZIP safety, failover, no execution of
# unverified content and temp cleanup.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'tools\release_trust.ps1')

$script:pass = 0
$script:fail = 0
function Check([bool]$cond, [string]$name) {
    if ($cond) { $script:pass++; Write-Output ("PASS: " + $name) }
    else { $script:fail++; Write-Output ("FAIL: " + $name) }
}
function New-KeyPairXml {
    $rsa = [System.Security.Cryptography.RSA]::Create(2048)
    try {
        return [pscustomobject]@{ Private = $rsa.ToXmlString($true); Public = $rsa.ToXmlString($false) }
    } finally { $rsa.Dispose() }
}
function Get-BytesSha256([byte[]]$b) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash($b)) -replace '-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}
function Sign-Bytes([byte[]]$bytes, [string]$privXml) {
    $p = ConvertFrom-W11CatRsaPrivateKeyXml -PrivateKeyXml $privXml
    $rsa = [System.Security.Cryptography.RSA]::Create()
    try {
        $rsa.ImportParameters($p)
        $sig = $rsa.SignData($bytes, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
        return [Convert]::ToBase64String($sig)
    } finally { $rsa.Dispose() }
}
function Write-Zip([string]$path, [System.Collections.Specialized.OrderedDictionary]$entries) {
    $fs = [IO.File]::Open($path, [IO.FileMode]::CreateNew)
    try {
        $zip = New-Object IO.Compression.ZipArchive($fs, [IO.Compression.ZipArchiveMode]::Create)
        try {
            foreach ($k in $entries.Keys) {
                $e = $zip.CreateEntry([string]$k)
                $s = $e.Open()
                try {
                    $bytes = [Text.Encoding]::UTF8.GetBytes([string]$entries[$k])
                    $s.Write($bytes, 0, $bytes.Length)
                } finally { $s.Dispose() }
            }
        } finally { $zip.Dispose() }
    } finally { $fs.Dispose() }
}
function New-MockInstallerText([string]$marker, [int]$exitCode) {
    $esc = $marker.Replace("'", "''")
    return ("`$ErrorActionPreference='Stop'`r`nSet-Content -LiteralPath '" + $esc + "' -Value 'ran' -Encoding ASCII`r`nexit " + $exitCode + "`r`n")
}
function New-MockRelease {
    param(
        [string]$Dir,
        [string]$Version,
        [string]$SourceCommit,
        [string]$MarkerPath,
        [string]$SignPrivXml,
        [string]$ManifestPrivXml = '',
        [hashtable]$Override = @{},
        [hashtable]$ExtraEntries = @{},
        [switch]$SkipSig,
        [switch]$TamperAfterSign,
        [int]$InstallerExit = 0
    )
    New-Item -ItemType Directory -Force -Path $Dir | Out-Null
    $rootName = 'w11cat-' + $Version
    $dllText = if ($Override.ContainsKey('ZipDllText')) { [string]$Override['ZipDllText'] } else { 'dll-' + $Version + '-bytes' }
    $watchText = 'watch-' + $Version + '-bytes'
    $dllSha = Get-BytesSha256 ([Text.Encoding]::UTF8.GetBytes($dllText))
    $watchSha = Get-BytesSha256 ([Text.Encoding]::UTF8.GetBytes($watchText))
    $dllSize = [Text.Encoding]::UTF8.GetBytes($dllText).Length
    $watchSize = [Text.Encoding]::UTF8.GetBytes($watchText).Length
    $relObj = [ordered]@{
        product = 'w11cat'; version = $Version; sourceCommit = $SourceCommit
        artifacts = [ordered]@{
            'w11cat.dll' = [ordered]@{ sha256 = $(if ($Override.ContainsKey('ReleaseDllSha')) { [string]$Override['ReleaseDllSha'] } else { $dllSha }); size = $dllSize }
            'w11cat-watch.exe' = [ordered]@{ sha256 = $watchSha; size = $watchSize }
        }
    }
    $entries = New-Object System.Collections.Specialized.OrderedDictionary
    $entries['w11cat-' + $Version + '/README.md'] = 'mock package'
    $entries['w11cat-' + $Version + '/tools/install.ps1'] = (New-MockInstallerText $MarkerPath $InstallerExit)
    $entries['w11cat-' + $Version + '/dist/w11cat.dll'] = $dllText
    $entries['w11cat-' + $Version + '/dist/w11cat-watch.exe'] = $watchText
    $entries['w11cat-' + $Version + '/release/release.json'] = ($relObj | ConvertTo-Json -Depth 6)
    foreach ($k in $ExtraEntries.Keys) { $entries[[string]$k] = [string]$ExtraEntries[$k] }
    $zipName = 'w11cat-' + $Version + '.zip'
    $zipPath = Join-Path $Dir $zipName
    Write-Zip -path $zipPath -entries $entries
    $zipBytes = [IO.File]::ReadAllBytes($zipPath)
    $zipSha = Get-BytesSha256 $zipBytes
    $zipSize = [int64]$zipBytes.Length
    $m = [ordered]@{
        formatVersion = 1
        product = 'w11cat'
        version = $Version
        sourceCommit = $SourceCommit
        keyId = 'test-release-key'
        buildId = 'test-build'
        buildConfig = 'test'
        toolchain = [ordered]@{ zig = '0.15.2'; windowsSdk = '10.0.22621.0' }
        artifacts = [ordered]@{
            zip = [ordered]@{ name = $zipName; size = $zipSize; sha256 = $zipSha }
            'w11cat.dll' = [ordered]@{ size = $dllSize; sha256 = $dllSha }
            'w11cat-watch.exe' = [ordered]@{ size = $watchSize; sha256 = $watchSha }
        }
    }
    if ($Override.ContainsKey('ManifestVersion')) { $m.version = [string]$Override['ManifestVersion'] }
    if ($Override.ContainsKey('ManifestSourceCommit')) { $m.sourceCommit = [string]$Override['ManifestSourceCommit'] }
    if ($Override.ContainsKey('ManifestProduct')) { $m.product = [string]$Override['ManifestProduct'] }
    if ($Override.ContainsKey('ManifestFormatVersion')) { $m.formatVersion = $Override['ManifestFormatVersion'] }
    if ($Override.ContainsKey('ManifestKeyId')) { $m.keyId = [string]$Override['ManifestKeyId'] }
    if ($Override.ContainsKey('ManifestZipSize')) { $m.artifacts.zip.size = [int64]$Override['ManifestZipSize'] }
    if ($Override.ContainsKey('ManifestZipSha')) { $m.artifacts.zip.sha256 = [string]$Override['ManifestZipSha'] }
    if ($Override.ContainsKey('ManifestDllSha')) { $m.artifacts.'w11cat.dll'.sha256 = [string]$Override['ManifestDllSha'] }
    if ($Override.ContainsKey('ManifestZipName')) { $m.artifacts.zip.name = [string]$Override['ManifestZipName'] }
    $manifestPath = Join-Path $Dir 'release-manifest.json'
    $manifestBytes = [Text.Encoding]::UTF8.GetBytes(($m | ConvertTo-Json -Depth 8) + "`n")
    [IO.File]::WriteAllBytes($manifestPath, $manifestBytes)
    if (-not $SkipSig) {
        $priv = if ($ManifestPrivXml) { $ManifestPrivXml } else { $SignPrivXml }
        $sig = Sign-Bytes $manifestBytes $priv
        if ($TamperAfterSign) {
            $tampered = [Text.Encoding]::UTF8.GetBytes((($m | ConvertTo-Json -Depth 8) + "`n").Replace('test-build', 'tampered-build'))
            [IO.File]::WriteAllBytes($manifestPath, $tampered)
        }
        [IO.File]::WriteAllText((Join-Path $Dir 'release-manifest.sig'), $sig + "`n", (New-Object Text.UTF8Encoding($false)))
    }
    return [pscustomobject]@{ Dir = $Dir; ZipPath = $zipPath; ManifestPath = $manifestPath; RootName = $rootName }
}
function New-TestBootstrap {
    param([string]$OutPath, [string]$Version, [string]$SourceCommit, [string]$PubXmlPath, [string[]]$Sources, [string]$KeyId = 'test-release-key')
    $out = & (Join-Path $root 'tools\make_bootstrap.ps1') -Version $Version -SourceCommit $SourceCommit -PublicKeyPath $PubXmlPath -KeyId $KeyId -Sources $Sources -OutPath $OutPath
    if ($LASTEXITCODE -ne 0 -and $null -ne $LASTEXITCODE) { throw 'make_bootstrap failed' }
    if (-not (Test-Path -LiteralPath $OutPath -PathType Leaf)) { throw 'bootstrap not generated' }
}
function Invoke-Boot {
    param([string]$BootPath, [string]$RunDir)
    New-Item -ItemType Directory -Force -Path $RunDir | Out-Null
    $tempRoot = Join-Path $RunDir 'temp'
    New-Item -ItemType Directory -Force -Path $tempRoot | Out-Null
    $outFile = Join-Path $RunDir 'out.txt'
    $errFile = Join-Path $RunDir 'err.txt'
    if (Test-Path -LiteralPath $outFile) { Remove-Item -LiteralPath $outFile -Force }
    if (Test-Path -LiteralPath $errFile) { Remove-Item -LiteralPath $errFile -Force }
    $oldT = $env:TEMP; $oldM = $env:TMP
    $env:TEMP = $tempRoot; $env:TMP = $tempRoot
    try {
        $p = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $BootPath) -Wait -PassThru -NoNewWindow -RedirectStandardOutput $outFile -RedirectStandardError $errFile
    } finally {
        $env:TEMP = $oldT; $env:TMP = $oldM
    }
    $out = ''
    if (Test-Path -LiteralPath $outFile) { $out += [IO.File]::ReadAllText($outFile, [Text.Encoding]::UTF8) }
    if (Test-Path -LiteralPath $errFile) { $out += [IO.File]::ReadAllText($errFile, [Text.Encoding]::UTF8) }
    $left = @(Get-ChildItem -LiteralPath $tempRoot -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'w11cat-boot-*' }).Count
    return [pscustomobject]@{ ExitCode = $p.ExitCode; Output = $out; Leftover = $left }
}
function Dir-Url([string]$dir) { return 'file:///' + ($dir -replace '\\', '/') }

$tmp = Join-Path ([IO.Path]::GetTempPath()) ('w11cat_boottest_' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
try {
    $ver = '1.1.0'
    $commit = ('a' * 40)
    $commit2 = ('b' * 40)
    $k1 = New-KeyPairXml
    $k2 = New-KeyPairXml
    $pub1Path = Join-Path $tmp 'pub1.xml'
    [IO.File]::WriteAllText($pub1Path, $k1.Public, (New-Object Text.UTF8Encoding($false)))
    $bootSrcDir = Join-Path $tmp 'boot'
    New-Item -ItemType Directory -Force -Path $bootSrcDir | Out-Null
    $bootMain = Join-Path $bootSrcDir 'boot-main.ps1'
    # Placeholder sources are filled per source dir by generating a distinct bootstrap.
    $scn = Join-Path $tmp 'scenarios'
    New-Item -ItemType Directory -Force -Path $scn | Out-Null
    $runBase = Join-Path $tmp 'runs'
    New-Item -ItemType Directory -Force -Path $runBase | Out-Null
    $bootCache = @{}
    function Get-Boot([string[]]$Sources, [string]$Key = '') {
        $id = ($Sources -join '|')
        if ($bootCache.ContainsKey($id)) { return $bootCache[$id] }
        $bp = Join-Path $bootSrcDir ('boot_' + $bootCache.Count + '.ps1')
        New-TestBootstrap -OutPath $bp -Version $ver -SourceCommit $commit -PubXmlPath $pub1Path -Sources $Sources
        $bootCache[$id] = $bp
        return $bp
    }
    # Build one mock release per scenario with its own installer marker baked in.
    function Build-And-Run {
        param([string]$Name, [hashtable]$Override = @{}, [hashtable]$ExtraEntries = @{}, [switch]$SkipSig, [switch]$TamperAfterSign, [string]$ManifestPrivXml = '', [switch]$NoSource, [int]$InstallerExit = 0, [switch]$DuplicateSource)
        $base = Join-Path $scn $Name
        New-Item -ItemType Directory -Force -Path $base | Out-Null
        $marker = Join-Path $base 'installer-ran.txt'
        $src = Join-Path $base 'source'
        $rel = New-MockRelease -Dir $src -Version $ver -SourceCommit $commit -MarkerPath $marker -SignPrivXml $k1.Private -ManifestPrivXml $ManifestPrivXml -Override $Override -ExtraEntries $ExtraEntries -SkipSig:$SkipSig -TamperAfterSign:$TamperAfterSign -InstallerExit $InstallerExit
        $sources = @((Dir-Url $src))
        if ($NoSource) { $sources = @((Dir-Url (Join-Path $base 'missing-dir'))) }
        $boot = Get-Boot -Sources $sources
        $r = Invoke-Boot -BootPath $boot -RunDir (Join-Path $base 'run')
        return [pscustomobject]@{ Result = $r; Marker = $marker; Base = $base; Release = $rel }
    }

    # 1 valid release
    $t = Build-And-Run -Name 'valid'
    Check ($t.Result.ExitCode -eq 0) 'valid release: bootstrap exits 0'
    Check (Test-Path -LiteralPath $t.Marker) 'valid release: fixed tools/install.ps1 executed'
    Check ($t.Result.Output -match '发布清单签名验证通过') 'valid release: signature verification reported'
    Check ($t.Result.Output -match '安装包大小与 SHA-256 验证通过') 'valid release: zip size/SHA-256 verified'
    Check ($t.Result.Leftover -eq 0) 'valid release: bootstrap temp cleaned up'

    # 2 tampered zip bytes
    $base2 = Join-Path $scn 'zip-tamper2'
    New-Item -ItemType Directory -Force -Path $base2 | Out-Null
    $marker2 = Join-Path $base2 'installer-ran.txt'
    $src2 = Join-Path $base2 'source'
    $rel2 = New-MockRelease -Dir $src2 -Version $ver -SourceCommit $commit -MarkerPath $marker2 -SignPrivXml $k1.Private
    $zb = [IO.File]::ReadAllBytes($rel2.ZipPath)
    $zb[$zb.Length - 1] = $zb[$zb.Length - 1] -bxor 0xFF
    [IO.File]::WriteAllBytes($rel2.ZipPath, $zb)
    $r = Invoke-Boot -BootPath (Get-Boot -Sources @((Dir-Url $src2))) -RunDir (Join-Path $base2 'run')
    Check ($r.ExitCode -ne 0 -and -not (Test-Path -LiteralPath $marker2)) 'tampered ZIP: rejected, installer not executed'
    Check ($r.Output -match 'SHA-256 校验失败') 'tampered ZIP: SHA-256 mismatch reported'
    Check ($r.Leftover -eq 0) 'tampered ZIP: temp cleaned up'

    # 3 manifest tampered after signing
    $t = Build-And-Run -Name 'manifest-tamper' -TamperAfterSign
    Check ($t.Result.ExitCode -ne 0 -and -not (Test-Path -LiteralPath $t.Marker)) 'tampered manifest: signature failure blocks install'
    Check ($t.Result.Output -match '签名校验失败') 'tampered manifest: signature failure reported'

    # 4 signed by wrong key
    $t = Build-And-Run -Name 'wrong-key' -ManifestPrivXml $k2.Private
    Check ($t.Result.ExitCode -ne 0 -and -not (Test-Path -LiteralPath $t.Marker)) 'wrong signing key: signature failure blocks install'
    Check ($t.Result.Output -match '签名校验失败') 'wrong signing key: reported as signature failure'

    # 5 missing signature file
    $t = Build-And-Run -Name 'missing-sig' -SkipSig
    Check ($t.Result.ExitCode -ne 0 -and -not (Test-Path -LiteralPath $t.Marker)) 'missing signature: blocks install'

    # 6 wrong version in validly signed manifest
    $t = Build-And-Run -Name 'wrong-version' -Override @{ ManifestVersion = '9.9.9' }
    Check ($t.Result.ExitCode -ne 0 -and -not (Test-Path -LiteralPath $t.Marker)) 'wrong version: rejected before download/install'
    Check ($t.Result.Output -match 'version mismatch') 'wrong version: field mismatch reported'

    # 7 wrong source commit
    $t = Build-And-Run -Name 'wrong-commit' -Override @{ ManifestSourceCommit = $commit2 }
    Check ($t.Result.ExitCode -ne 0 -and -not (Test-Path -LiteralPath $t.Marker)) 'wrong sourceCommit: rejected'
    Check ($t.Result.Output -match 'sourceCommit mismatch') 'wrong sourceCommit: field mismatch reported'

    # 8 wrong keyId
    $t = Build-And-Run -Name 'wrong-keyid' -Override @{ ManifestKeyId = 'other-key' }
    Check ($t.Result.ExitCode -ne 0 -and -not (Test-Path -LiteralPath $t.Marker)) 'wrong keyId: rejected'

    # 9 wrong product
    $t = Build-And-Run -Name 'wrong-product' -Override @{ ManifestProduct = 'other' }
    Check ($t.Result.ExitCode -ne 0 -and -not (Test-Path -LiteralPath $t.Marker)) 'wrong product: rejected'

    # 10 wrong formatVersion
    $t = Build-And-Run -Name 'wrong-format' -Override @{ ManifestFormatVersion = 2 }
    Check ($t.Result.ExitCode -ne 0 -and -not (Test-Path -LiteralPath $t.Marker)) 'wrong manifest formatVersion: rejected'

    # 11 zip size mismatch (signed manifest claims different size)
    $t = Build-And-Run -Name 'size-mismatch' -Override @{ ManifestZipSize = 12345 }
    Check ($t.Result.ExitCode -ne 0 -and -not (Test-Path -LiteralPath $t.Marker)) 'wrong ZIP size: rejected'
    Check ($t.Result.Output -match '大小不匹配') 'wrong ZIP size: reported'

    # 12 zip sha mismatch (signed manifest claims different hash, size unchanged)
    $t = Build-And-Run -Name 'sha-mismatch' -Override @{ ManifestZipSha = ('0' * 64) }
    Check ($t.Result.ExitCode -ne 0 -and -not (Test-Path -LiteralPath $t.Marker)) 'wrong ZIP SHA-256: rejected'

    # 13 ZIP path traversal (valid signature/hash over malicious zip)
    $t = Build-And-Run -Name 'traversal' -ExtraEntries @{ ('w11cat-' + $ver + '/../evil.txt') = 'evil' }
    Check ($t.Result.ExitCode -ne 0 -and -not (Test-Path -LiteralPath $t.Marker)) 'ZIP traversal entry: rejected before extraction'
    Check ($t.Result.Leftover -eq 0) 'ZIP traversal: temp cleaned up'

    # 14 ZIP absolute path entry
    $t = Build-And-Run -Name 'absolute' -ExtraEntries @{ '/abs-evil.txt' = 'evil' }
    Check ($t.Result.ExitCode -ne 0 -and -not (Test-Path -LiteralPath $t.Marker)) 'ZIP absolute path entry: rejected'

    # 15 ZIP backslash entry
    $t = Build-And-Run -Name 'backslash' -ExtraEntries @{ ('w11cat-' + $ver + '\evil.txt') = 'evil' }
    Check ($t.Result.ExitCode -ne 0 -and -not (Test-Path -LiteralPath $t.Marker)) 'ZIP backslash entry: rejected'

    # 16 ZIP entry outside expected root (sibling prefix)
    $t = Build-And-Run -Name 'other-root' -ExtraEntries @{ 'w11cat-1.1.0-extra/evil.txt' = 'evil' }
    Check ($t.Result.ExitCode -ne 0 -and -not (Test-Path -LiteralPath $t.Marker)) 'ZIP entry outside expected root: rejected'

    # 17 missing fixed install.ps1
    $base17 = Join-Path $scn 'missing-installer'
    New-Item -ItemType Directory -Force -Path $base17 | Out-Null
    $marker17 = Join-Path $base17 'installer-ran.txt'
    $src17 = Join-Path $base17 'source'
    New-Item -ItemType Directory -Force -Path $src17 | Out-Null
    $zip17 = Join-Path $src17 ('w11cat-' + $ver + '.zip')
    $entries17 = New-Object System.Collections.Specialized.OrderedDictionary
    $entries17['w11cat-' + $ver + '/README.md'] = 'no installer'
    Write-Zip -path $zip17 -entries $entries17
    # build manifest around this zip using New-MockRelease machinery is simpler: use ExtraEntries not possible to omit; craft manually.
    $zBytes17 = [IO.File]::ReadAllBytes($zip17)
    $m17 = [ordered]@{
        formatVersion = 1; product = 'w11cat'; version = $ver; sourceCommit = $commit; keyId = 'test-release-key'
        artifacts = [ordered]@{
            zip = [ordered]@{ name = ('w11cat-' + $ver + '.zip'); size = [int64]$zBytes17.Length; sha256 = (Get-BytesSha256 $zBytes17) }
            'w11cat.dll' = [ordered]@{ size = 9; sha256 = ('1' * 64) }
            'w11cat-watch.exe' = [ordered]@{ size = 9; sha256 = ('2' * 64) }
        }
    }
    $mBytes17 = [Text.Encoding]::UTF8.GetBytes(($m17 | ConvertTo-Json -Depth 8) + "`n")
    [IO.File]::WriteAllBytes((Join-Path $src17 'release-manifest.json'), $mBytes17)
    [IO.File]::WriteAllText((Join-Path $src17 'release-manifest.sig'), (Sign-Bytes $mBytes17 $k1.Private) + "`n", (New-Object Text.UTF8Encoding($false)))
    $r17 = Invoke-Boot -BootPath (Get-Boot -Sources @((Dir-Url $src17))) -RunDir (Join-Path $base17 'run')
    Check ($r17.ExitCode -ne 0 -and -not (Test-Path -LiteralPath $marker17)) 'missing fixed tools/install.ps1: rejected'

    # 18 extra scripts inside ZIP are not executed
    $t = Build-And-Run -Name 'extra-scripts' -ExtraEntries @{
        ('w11cat-' + $ver + '/tools/evil.ps1') = ("Set-Content -LiteralPath '" + (Join-Path $scn 'extra-scripts\evil1.txt').Replace("'", "''") + "' -Value 'ran'`n")
        ('w11cat-' + $ver + '/evil.ps1') = ("Set-Content -LiteralPath '" + (Join-Path $scn 'extra-scripts\evil2.txt').Replace("'", "''") + "' -Value 'ran'`n")
    }
    Check ($t.Result.ExitCode -eq 0 -and (Test-Path -LiteralPath $t.Marker)) 'extra scripts: valid package still installs via fixed path'
    Check (-not (Test-Path -LiteralPath (Join-Path $scn 'extra-scripts\evil1.txt')) -and -not (Test-Path -LiteralPath (Join-Path $scn 'extra-scripts\evil2.txt'))) 'extra scripts: unknown ZIP scripts are not executed'

    # 19 extracted DLL hash mismatch vs signed manifest (zip hash is valid)
    $t = Build-And-Run -Name 'dll-mismatch' -Override @{ ZipDllText = 'other-dll-bytes'; ManifestDllSha = ('3' * 64) }
    Check ($t.Result.ExitCode -ne 0 -and -not (Test-Path -LiteralPath $t.Marker)) 'extracted DLL hash mismatch vs manifest: rejected'

    # 20 release.json mismatch inside zip (valid zip hash/signature, but release.json differs from manifest)
    $t = Build-And-Run -Name 'release-json-mismatch' -Override @{ ReleaseDllSha = ('4' * 64) }
    Check ($t.Result.ExitCode -ne 0 -and -not (Test-Path -LiteralPath $t.Marker)) 'release.json vs manifest mismatch: rejected'

    # 21 failover: mirror missing -> second source installs
    $base21 = Join-Path $scn 'failover'
    New-Item -ItemType Directory -Force -Path $base21 | Out-Null
    $marker21 = Join-Path $base21 'installer-ran.txt'
    $src21 = Join-Path $base21 'good-source'
    $rel21 = New-MockRelease -Dir $src21 -Version $ver -SourceCommit $commit -MarkerPath $marker21 -SignPrivXml $k1.Private
    $boot21 = Get-Boot -Sources @((Dir-Url (Join-Path $base21 'mirror-down')), (Dir-Url $src21))
    $r21 = Invoke-Boot -BootPath $boot21 -RunDir (Join-Path $base21 'run')
    Check ($r21.ExitCode -eq 0 -and (Test-Path -LiteralPath $marker21)) 'source failover: unavailable mirror falls back to next source'
    Check ($r21.Output -match '下载源验证通过：' -and $r21.Output -match 'good-source') 'source failover: successful source reported'

    # 22 failover: primary has tampered manifest + wrong version; fallback good
    $base22 = Join-Path $scn 'failover-badprimary'
    New-Item -ItemType Directory -Force -Path $base22 | Out-Null
    $marker22 = Join-Path $base22 'installer-ran.txt'
    $src22a = Join-Path $base22 'mirror'
    $src22b = Join-Path $base22 'github'
    $null = New-MockRelease -Dir $src22a -Version $ver -SourceCommit $commit -MarkerPath $marker22 -SignPrivXml $k1.Private -Override @{ ManifestVersion = '0.9.0' }
    $null = New-MockRelease -Dir $src22b -Version $ver -SourceCommit $commit -MarkerPath $marker22 -SignPrivXml $k1.Private
    $boot22 = Get-Boot -Sources @((Dir-Url $src22a), (Dir-Url $src22b))
    $r22 = Invoke-Boot -BootPath $boot22 -RunDir (Join-Path $base22 'run')
    Check ($r22.ExitCode -eq 0 -and (Test-Path -LiteralPath $marker22)) 'source failover: wrong-version mirror falls back to valid source'
    Check ($r22.Output -match 'github') 'source failover: fallback source reported'

    # 23 all sources fail -> stop, cleanup
    $base23 = Join-Path $scn 'all-fail'
    New-Item -ItemType Directory -Force -Path $base23 | Out-Null
    $boot23 = Get-Boot -Sources @((Dir-Url (Join-Path $base23 'a')), (Dir-Url (Join-Path $base23 'b')))
    $r23 = Invoke-Boot -BootPath $boot23 -RunDir (Join-Path $base23 'run')
    Check ($r23.ExitCode -ne 0) 'all sources fail: bootstrap exits non-zero'
    Check ($r23.Output -match '所有下载源均未通过验证') 'all sources fail: clear error reported'
    Check ($r23.Leftover -eq 0) 'all sources fail: temp cleaned up'

    # 24 installer failure exit code propagation
    $t = Build-And-Run -Name 'installer-fail' -InstallerExit 7
    Check ($t.Result.ExitCode -eq 7) 'installer failure: exit code propagated'
    Check ($t.Result.Leftover -eq 0) 'installer failure: temp cleaned up'

    # 25 oversized manifest (>64KB cap) rejected before parsing
    $base25 = Join-Path $scn 'oversize-manifest'
    New-Item -ItemType Directory -Force -Path $base25 | Out-Null
    $marker25 = Join-Path $base25 'installer-ran.txt'
    $src25 = Join-Path $base25 'source'
    $null = New-MockRelease -Dir $src25 -Version $ver -SourceCommit $commit -MarkerPath $marker25 -SignPrivXml $k1.Private
    [IO.File]::WriteAllText((Join-Path $src25 'release-manifest.json'), ('{' + (' ' * 70000) + '}'), (New-Object Text.UTF8Encoding($false)))
    $r25 = Invoke-Boot -BootPath (Get-Boot -Sources @((Dir-Url $src25))) -RunDir (Join-Path $base25 'run')
    Check ($r25.ExitCode -ne 0 -and -not (Test-Path -LiteralPath $marker25)) 'oversized manifest: rejected before install'
    Check ($r25.Output -match '无法下载 release-manifest\.json') 'oversized manifest: size cap reported'
    Check ($r25.Leftover -eq 0) 'oversized manifest: temp cleaned up'

    # 26 oversized signature (>4KB cap) rejected
    $base26 = Join-Path $scn 'oversize-sig'
    New-Item -ItemType Directory -Force -Path $base26 | Out-Null
    $marker26 = Join-Path $base26 'installer-ran.txt'
    $src26 = Join-Path $base26 'source'
    $null = New-MockRelease -Dir $src26 -Version $ver -SourceCommit $commit -MarkerPath $marker26 -SignPrivXml $k1.Private
    [IO.File]::WriteAllText((Join-Path $src26 'release-manifest.sig'), ('A' * 5000), (New-Object Text.UTF8Encoding($false)))
    $r26 = Invoke-Boot -BootPath (Get-Boot -Sources @((Dir-Url $src26))) -RunDir (Join-Path $base26 'run')
    Check ($r26.ExitCode -ne 0 -and -not (Test-Path -LiteralPath $marker26)) 'oversized signature: rejected before install'
    Check ($r26.Output -match '无法下载 release-manifest\.sig') 'oversized signature: size cap reported'

    # 27 ZIP larger than the signed expected size is capped during download
    $base27 = Join-Path $scn 'zip-over-cap'
    New-Item -ItemType Directory -Force -Path $base27 | Out-Null
    $marker27 = Join-Path $base27 'installer-ran.txt'
    $src27 = Join-Path $base27 'source'
    $rel27 = New-MockRelease -Dir $src27 -Version $ver -SourceCommit $commit -MarkerPath $marker27 -SignPrivXml $k1.Private
    $m27Path = Join-Path $src27 'release-manifest.json'
    $m27Text = [IO.File]::ReadAllText($m27Path, [Text.Encoding]::UTF8)
    $m27 = $m27Text | ConvertFrom-Json
    $actual27 = (Get-Item -LiteralPath $rel27.ZipPath).Length
    $m27.artifacts.zip.size = [int64]($actual27 - 16)
    $m27Bytes = [Text.Encoding]::UTF8.GetBytes((($m27 | ConvertTo-Json -Depth 8) + "`n"))
    [IO.File]::WriteAllBytes($m27Path, $m27Bytes)
    [IO.File]::WriteAllText((Join-Path $src27 'release-manifest.sig'), (Sign-Bytes $m27Bytes $k1.Private) + "`n", (New-Object Text.UTF8Encoding($false)))
    $r27 = Invoke-Boot -BootPath (Get-Boot -Sources @((Dir-Url $src27))) -RunDir (Join-Path $base27 'run')
    Check ($r27.ExitCode -ne 0 -and -not (Test-Path -LiteralPath $marker27)) 'ZIP over signed size cap: rejected before install'
    Check ($r27.Output -match '文件大小超过限制') 'ZIP over signed size cap: size limit reported'
    Check ($r27.Leftover -eq 0) 'ZIP over signed size cap: temp cleaned up'

    Write-Output ("BOOTSTRAP_TESTS pass=" + $script:pass + " fail=" + $script:fail)
} finally {
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}
if ($script:fail -ne 0) { exit 1 }
exit 0
