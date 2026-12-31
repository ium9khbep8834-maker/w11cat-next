# w11cat trusted installer bootstrap.
# This file is generated from tools/bootstrap.template.ps1 by tools/make_bootstrap.ps1.
# It verifies a signed release manifest with the embedded public key, verifies the
# ZIP size/SHA-256, expands it safely, checks the extracted artifacts, and only then
# runs the fixed path tools\install.ps1 from the verified package.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}

$ScriptVersion = '1.0.0'
$ExpectedSourceCommit = '5a8b824298e729f85588a6d3530cb595ee1c0c3e'
$ExpectedKeyId = 'w11cat-release-2026-rsa2048'
$PublicKeyB64 = 'PFJTQUtleVZhbHVlPjxNb2R1bHVzPnhkWDRLa1VQcXFMSHhSUDlKOGhTWm1jY2RJNkdnS2NVUlA0QlJlR1VWZEo4dDZMUDFQTGJIOU1qODNCbHVXU0dUL1MyQ2wxMDhyZG8weWRZUDdGdGo3elErNlRIZG1TLzh0SkErTk4yRW5WT21lVjVyOW5vcHhycURoblU1YUIxSkpVa3BWZVRIaTNrR3dORFo0Vk9LV1N0OUNRWEtIREdwd2pBOEhmQ1ZjN3NyQWdMTkNya3BIUzc0bGZ4VjBRdk9LalJWcFI2aVJKd2cwTWdiOE1va0I0d1hTaGNQOW5kMnZQbDk2WjdoWUxGREZ5a0ZyaklxNCsveHUwbHpvU1VIS2hGbzk1Y3FqTmtDd1VQd2dSL0xEbTBDVEk1dHVLYnN0TTJvWnlMb3l5clNrTTdubGJBQ0NjUlB5Nm1qc1kwRFIyU0llZjI0MWVQdTI4N3o4cTZrUT09PC9Nb2R1bHVzPjxFeHBvbmVudD5BUUFCPC9FeHBvbmVudD48L1JTQUtleVZhbHVlPg=='
$Sources = @('https://raw.githubusercontent.com/ium9khbep8834-maker/w11cat-next/v1.0.0/dist', 'https://api.github.com/repos/ium9khbep8834-maker/w11cat-next/contents/dist')

function Write-Info([string]$t) { Write-Host ('  ' + $t) -ForegroundColor Gray }
function Write-Ok([string]$t) { Write-Host ('  ✓ ' + $t) -ForegroundColor Green }
function Write-Warn([string]$t) { Write-Host ('  ! ' + $t) -ForegroundColor Yellow }
function Write-Fail([string]$t) { Write-Host ('  ✗ ' + $t) -ForegroundColor Red }

function Get-Sha256Hex {
    param([Parameter(Mandatory=$true)][string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = $null
    try {
        $fs = [System.IO.File]::OpenRead($Path)
        $h = $sha.ComputeHash($fs)
        return ([System.BitConverter]::ToString($h) -replace '-', '').ToLowerInvariant()
    } finally {
        if ($fs) { $fs.Dispose() }
        $sha.Dispose()
    }
}

function Download-File {
    param([string]$Url, [string]$Dest, [int]$MaxTimeSec, [int64]$MaxBytes)
    if (Test-Path -LiteralPath $Dest) { Remove-Item -LiteralPath $Dest -Force -ErrorAction SilentlyContinue }
    $script:LastDownloadError = ''
    try {
        if ($MaxBytes -le 0) { $script:LastDownloadError = 'invalid size limit'; return $false }
        if ($Url.StartsWith('file:///')) {
            $uri = New-Object System.Uri($Url)
            $local = $uri.LocalPath
            if (-not (Test-Path -LiteralPath $local -PathType Leaf)) { $script:LastDownloadError = 'local file not found'; return $false }
            $info = Get-Item -LiteralPath $local
            if ($info.Length -gt $MaxBytes) { $script:LastDownloadError = ('文件大小超过限制（' + $MaxBytes + ' 字节）'); return $false }
            $in = [System.IO.File]::OpenRead($local)
            $out = $null
            try {
                $out = [System.IO.File]::Open($Dest, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
                $buf = New-Object byte[] 65536
                [int64]$total = 0
                while (($n = $in.Read($buf, 0, $buf.Length)) -gt 0) {
                    $total += $n
                    if ($total -gt $MaxBytes) { throw ('文件大小超过限制（' + $MaxBytes + ' 字节）') }
                    $out.Write($buf, 0, $n)
                }
            } finally {
                if ($out) { $out.Dispose() }
                $in.Dispose()
            }
            return $true
        }
        if (-not $Url.StartsWith('https://')) { $script:LastDownloadError = 'unsupported URL scheme'; return $false }
        $extraHeaders = @()
        if ($Url.StartsWith('https://api.github.com/')) {
            $sep = '?'
            if ($Url.Contains('?')) { $sep = '&' }
            $Url = $Url + $sep + 'ref=v' + $ScriptVersion
            $extraHeaders = @('Accept', 'application/vnd.github.raw')
        }
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.Method = 'GET'
        $req.Timeout = $MaxTimeSec * 1000
        $req.ReadWriteTimeout = $MaxTimeSec * 1000
        $req.AllowAutoRedirect = $true
        $req.MaximumAutomaticRedirections = 3
        $req.UserAgent = 'w11cat-installer'
        if ($extraHeaders.Count -ge 2) { $req.Accept = $extraHeaders[1] }
        $resp = $null
        try {
            $resp = [System.Net.HttpWebResponse]$req.GetResponse()
        } catch [System.Net.WebException] {
            $r = $_.Exception.Response
            if ($r) { try { $r.Close() } catch {} }
            $script:LastDownloadError = $_.Exception.Message
            return $false
        }
        try {
            if ($resp.ResponseUri.Scheme -ne 'https') { $script:LastDownloadError = 'redirect downgraded away from https'; return $false }
            $cl = $resp.ContentLength
            if ($cl -ge 0 -and $cl -gt $MaxBytes) { $script:LastDownloadError = ('文件大小超过限制（' + $MaxBytes + ' 字节）'); return $false }
            $stream = $resp.GetResponseStream()
            $out = $null
            try {
                $out = [System.IO.File]::Open($Dest, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
                $buf = New-Object byte[] 65536
                [int64]$total = 0
                while (($n = $stream.Read($buf, 0, $buf.Length)) -gt 0) {
                    $total += $n
                    if ($total -gt $MaxBytes) { throw ('文件大小超过限制（' + $MaxBytes + ' 字节）') }
                    $out.Write($buf, 0, $n)
                }
                if ($cl -ge 0 -and $total -ne $cl) { throw '下载不完整（连接提前中断）' }
            } finally {
                if ($out) { $out.Dispose() }
                $stream.Dispose()
            }
            return $true
        } finally {
            $resp.Close()
        }
    } catch {
        $script:LastDownloadError = $_.Exception.Message
        if (Test-Path -LiteralPath $Dest) { Remove-Item -LiteralPath $Dest -Force -ErrorAction SilentlyContinue }
        return $false
    }
}

function ConvertFrom-PublicKeyXml {
    param([string]$Xml)
    if ([string]::IsNullOrWhiteSpace($Xml)) { throw 'public key empty' }
    try { [xml]$doc = $Xml } catch { throw 'public key XML invalid' }
    $mod = [string]$doc.RSAKeyValue.Modulus
    $exp = [string]$doc.RSAKeyValue.Exponent
    if ([string]::IsNullOrWhiteSpace($mod) -or [string]::IsNullOrWhiteSpace($exp)) { throw 'public key XML missing fields' }
    $p = New-Object System.Security.Cryptography.RSAParameters
    $p.Modulus = [Convert]::FromBase64String($mod)
    $p.Exponent = [Convert]::FromBase64String($exp)
    return $p
}

function Test-RsaSignature {
    param([string]$PublicKeyXml, [byte[]]$Bytes, [string]$SignatureBase64)
    if ([string]::IsNullOrWhiteSpace($SignatureBase64)) { return $false }
    $rsa = $null
    try {
        $p = ConvertFrom-PublicKeyXml -Xml $PublicKeyXml
        $sig = [Convert]::FromBase64String($SignatureBase64.Trim())
        if ($sig.Length -le 0 -or $sig.Length -ne $p.Modulus.Length) { return $false }
        $rsa = [System.Security.Cryptography.RSA]::Create()
        $rsa.ImportParameters($p)
        return $rsa.VerifyData($Bytes, $sig, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
    } catch {
        return $false
    } finally {
        if ($rsa) { $rsa.Dispose() }
    }
}

function Get-ManifestProblems {
    param($Manifest)
    $problems = New-Object System.Collections.ArrayList
    if ($null -eq $Manifest) { [void]$problems.Add('manifest is null'); return @($problems.ToArray()) }
    if ([string]$Manifest.formatVersion -ne '1') { [void]$problems.Add('formatVersion != 1') }
    if ([string]$Manifest.product -ne 'w11cat') { [void]$problems.Add('product != w11cat') }
    if ([string]$Manifest.version -ne $ScriptVersion) { [void]$problems.Add(('version mismatch: ' + [string]$Manifest.version)) }
    $sc = [string]$Manifest.sourceCommit
    if ($sc -notmatch '^[0-9a-f]{40}$') { [void]$problems.Add('sourceCommit is not a 40-hex commit') }
    elseif ($sc -ne $ExpectedSourceCommit) { [void]$problems.Add(('sourceCommit mismatch: ' + $sc)) }
    if ([string]$Manifest.keyId -ne $ExpectedKeyId) { [void]$problems.Add(('keyId mismatch: ' + [string]$Manifest.keyId)) }
    $zipName = 'w11cat-' + $ScriptVersion + '.zip'
    $art = $Manifest.artifacts
    if ($null -eq $art) { [void]$problems.Add('artifacts missing'); return @($problems.ToArray()) }
    $z = $art.zip
    if ($null -eq $z) { [void]$problems.Add('artifacts.zip missing') }
    else {
        if ([string]$z.name -ne $zipName) { [void]$problems.Add(('zip name mismatch: ' + [string]$z.name)) }
        if (([string]$z.sha256) -notmatch '^[0-9a-f]{64}$') { [void]$problems.Add('zip sha256 invalid') }
        if ([int64]$z.size -le 0) { [void]$problems.Add('zip size invalid') }
    }
    foreach ($bin in @('w11cat.dll', 'w11cat-watch.exe')) {
        $b = $art.$bin
        if ($null -eq $b) { [void]$problems.Add(('artifact missing: ' + $bin)) }
        else {
            if (([string]$b.sha256) -notmatch '^[0-9a-f]{64}$') { [void]$problems.Add(($bin + ' sha256 invalid')) }
            if ([int64]$b.size -le 0) { [void]$problems.Add(($bin + ' size invalid')) }
        }
    }
    return @($problems.ToArray())
}

function Test-ZipEntryNameSafe {
    param([string]$Name)
    if ([string]::IsNullOrEmpty($Name)) { return $false }
    if ($Name.Length -gt 1024) { return $false }
    if ($Name -match '[\x00-\x1F]') { return $false }
    if ($Name.Contains('\')) { return $false }
    if ($Name.Contains(':')) { return $false }
    if ($Name.StartsWith('/')) { return $false }
    if ($Name -match '^[A-Za-z]:') { return $false }
    foreach ($seg in $Name.Split('/')) {
        if ($seg -eq '..' -or $seg -eq '.') { return $false }
    }
    return $true
}

function Expand-SafeZip {
    param([string]$ZipPath, [string]$DestDir, [string]$ExpectedRoot)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zipFull = [System.IO.Path]::GetFullPath($ZipPath)
    $destFull = [System.IO.Path]::GetFullPath($DestDir)
    if (-not (Test-Path -LiteralPath $destFull)) { New-Item -ItemType Directory -Force -Path $destFull | Out-Null }
    $destRoot = $destFull.TrimEnd('\') + '\'
    $rootPrefix = $ExpectedRoot.TrimEnd('/') + '/'
    $archive = [System.IO.Compression.ZipFile]::OpenRead($zipFull)
    try {
        $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $count = 0
        $total = [int64]0
        foreach ($e in $archive.Entries) {
            $count++
            if ($count -gt 500) { throw 'ZIP 条目数量超过限制（500）' }
            $name = $e.FullName
            if (-not (Test-ZipEntryNameSafe -Name $name)) { throw ('ZIP 包含非法条目：' + $name) }
            if (-not $name.StartsWith($rootPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw ('ZIP 包含非预期根路径条目：' + $name)
            }
            if (-not $seen.Add($name)) { throw ('ZIP 包含重复条目：' + $name) }
            $mode = (($e.ExternalAttributes -shr 16) -band 0xF000)
            if ($mode -eq 0xA000) { throw ('ZIP 包含符号链接：' + $name) }
            if ($e.Length -lt 0 -or $e.Length -gt 16777216) { throw ('ZIP 单条目大小超限：' + $name) }
            $total += $e.Length
            if ($total -gt 67108864) { throw 'ZIP 解压总大小超过限制（64MB）' }
            $target = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($destRoot, $name))
            if (-not $target.StartsWith($destRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw ('ZIP 路径穿越：' + $name)
            }
        }
    } finally {
        $archive.Dispose()
    }
    [System.IO.Compression.ZipFile]::ExtractToDirectory($zipFull, $destFull)
}

$WorkDir = Join-Path ([System.IO.Path]::GetTempPath()) ('w11cat-boot-' + [Guid]::NewGuid().ToString('N'))
$ExitCode = 1
try {
    Write-Host ''
    Write-Host ('  w11cat ' + $ScriptVersion + ' · 安装引导') -ForegroundColor Cyan
    Write-Host ('  源码提交：' + $ExpectedSourceCommit) -ForegroundColor DarkGray
    Write-Host ''
    $pubXml = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($PublicKeyB64))
    New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null

    $verified = $null
    $sourceErrors = New-Object System.Collections.ArrayList
    for ($si = 0; $si -lt $Sources.Count; $si++) {
        $src = ([string]$Sources[$si]).Trim()
        if ([string]::IsNullOrEmpty($src)) { continue }
        if (-not ($src.StartsWith('https://') -or $src.StartsWith('file:///'))) {
            [void]$sourceErrors.Add(($src + ' -> 不支持的下载源协议'))
            continue
        }
        $src = $src.TrimEnd('/')
        $sdir = Join-Path $WorkDir ('src' + $si)
        New-Item -ItemType Directory -Force -Path $sdir | Out-Null
        $ok = $false
        $lastErr = ''
        for ($attempt = 1; $attempt -le 2 -and -not $ok; $attempt++) {
            try {
                if ($attempt -eq 1) { Write-Info ('下载源 ' + ($si + 1) + '/' + $Sources.Count + '：' + $src) }
                else { Write-Info ('重试下载源 ' + ($si + 1) + '/' + $Sources.Count + '：' + $src) }
                $mPath = Join-Path $sdir 'release-manifest.json'
                $sigPath = Join-Path $sdir 'release-manifest.sig'
                if (-not (Download-File -Url ($src + '/release-manifest.json') -Dest $mPath -MaxTimeSec 45 -MaxBytes 65536)) { throw ('无法下载 release-manifest.json：' + $script:LastDownloadError) }
                if (-not (Download-File -Url ($src + '/release-manifest.sig') -Dest $sigPath -MaxTimeSec 30 -MaxBytes 4096)) { throw ('无法下载 release-manifest.sig：' + $script:LastDownloadError) }
                $mBytes = [System.IO.File]::ReadAllBytes($mPath)
                $sigText = [System.IO.File]::ReadAllText($sigPath, [System.Text.Encoding]::ASCII).Trim()
                if (-not (Test-RsaSignature -PublicKeyXml $pubXml -Bytes $mBytes -SignatureBase64 $sigText)) {
                    throw ('发布清单签名校验失败（keyId=' + $ExpectedKeyId + '）')
                }
                $m = [System.IO.File]::ReadAllText($mPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
                $probs = @(Get-ManifestProblems -Manifest $m)
                if ($probs.Count -gt 0) { throw ('发布清单字段校验失败：' + ($probs -join '; ')) }
                $zipName = [string]$m.artifacts.zip.name
                $zPath = Join-Path $sdir $zipName
                $zipExpectedSize = [int64]$m.artifacts.zip.size
                if (-not (Download-File -Url ($src + '/' + $zipName) -Dest $zPath -MaxTimeSec 300 -MaxBytes $zipExpectedSize)) { throw ('无法下载 ' + $zipName + '：' + $script:LastDownloadError) }
                $zSize = (Get-Item -LiteralPath $zPath).Length
                if ($zSize -ne [int64]$m.artifacts.zip.size) {
                    throw ('安装包大小不匹配：期望 ' + [string]$m.artifacts.zip.size + '，实际 ' + $zSize)
                }
                $zSha = Get-Sha256Hex -Path $zPath
                if ($zSha -ne [string]$m.artifacts.zip.sha256) {
                    throw ('安装包 SHA-256 校验失败：期望 ' + [string]$m.artifacts.zip.sha256 + '，实际 ' + $zSha)
                }
                $extractDir = Join-Path $sdir 'extracted'
                if (Test-Path -LiteralPath $extractDir) { Remove-Item -LiteralPath $extractDir -Recurse -Force }
                Expand-SafeZip -ZipPath $zPath -DestDir $extractDir -ExpectedRoot ('w11cat-' + $ScriptVersion)
                $pkgRoot = Join-Path $extractDir ('w11cat-' + $ScriptVersion)
                $installer = Join-Path $pkgRoot 'tools\install.ps1'
                if (-not (Test-Path -LiteralPath $installer -PathType Leaf)) {
                    throw '安装包缺少固定路径 w11cat-<版本>\tools\install.ps1'
                }
                foreach ($bin in @('w11cat.dll', 'w11cat-watch.exe')) {
                    $bp = Join-Path $pkgRoot ('dist\' + $bin)
                    if (-not (Test-Path -LiteralPath $bp -PathType Leaf)) { throw ('安装包缺少 dist\' + $bin) }
                    if ((Get-Item -LiteralPath $bp).Length -ne [int64]$m.artifacts.$bin.size) { throw ('安装包内 ' + $bin + ' 大小与清单不一致') }
                    if ((Get-Sha256Hex -Path $bp) -ne [string]$m.artifacts.$bin.sha256) { throw ('安装包内 ' + $bin + ' SHA-256 与清单不一致') }
                }
                $relPath = Join-Path $pkgRoot 'release\release.json'
                if (-not (Test-Path -LiteralPath $relPath -PathType Leaf)) { throw '安装包缺少 release\release.json' }
                $rel = [System.IO.File]::ReadAllText($relPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
                if ([string]$rel.version -ne $ScriptVersion) { throw ('release.json 版本不一致：' + [string]$rel.version) }
                if ([string]$rel.sourceCommit -ne $ExpectedSourceCommit) { throw ('release.json 源码提交不一致：' + [string]$rel.sourceCommit) }
                foreach ($bin in @('w11cat.dll', 'w11cat-watch.exe')) {
                    if ([string]$rel.artifacts.$bin.sha256 -ne [string]$m.artifacts.$bin.sha256) {
                        throw ('release.json 与清单的 ' + $bin + ' 哈希不一致')
                    }
                }
                $verified = [pscustomobject]@{
                    Source = $src
                    ZipPath = $zPath
                    ZipSha = $zSha
                    ZipSize = [int64]$zSize
                    Installer = $installer
                    Manifest = $m
                }
                $ok = $true
            } catch {
                $lastErr = $_.Exception.Message
            }
        }
        if (-not $ok) {
            [void]$sourceErrors.Add(($src + ' -> ' + $lastErr))
            Write-Warn ('该下载源未通过验证：' + $lastErr)
        }
        if ($ok) { break }
    }

    if ($null -eq $verified) {
        $detail = (@($sourceErrors) -join '；')
        throw ('所有下载源均未通过验证，安装已终止。' + $detail)
    }

    Write-Ok ('下载源验证通过：' + $verified.Source)
    Write-Ok ('发布清单签名验证通过：keyId=' + $ExpectedKeyId + '，版本 ' + $ScriptVersion + '，源码提交 ' + $ExpectedSourceCommit)
    Write-Ok ('安装包大小与 SHA-256 验证通过：' + $verified.ZipSha)
    Write-Ok '安装包内 DLL / watcher 哈希与签名清单一致'
    Write-Host ''
    Write-Info '正在启动安装程序（固定路径 tools\install.ps1）...'
    Write-Host ''
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $verified.Installer -PackageSource $verified.Source
    $code = $LASTEXITCODE
    if ($null -eq $code) { $code = 0 }
    $ExitCode = [int]$code
    if ($ExitCode -ne 0) {
        Write-Fail ('安装程序未成功完成（退出码 ' + $ExitCode + '）。未修改系统的安装目录以外的内容；详见上方输出与日志。')
    }
} catch {
    Write-Fail ('安装已终止：' + $_.Exception.Message)
    Write-Host '  系统安装目录未被修改；临时文件将自动清理。请检查网络后重试，或查看 README「常见问题」。' -ForegroundColor Yellow
    $ExitCode = 1
} finally {
    for ($i = 0; $i -lt 3 -and (Test-Path -LiteralPath $WorkDir); $i++) {
        try { Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction Stop } catch { Start-Sleep -Milliseconds 200 }
    }
}
exit $ExitCode
