param(
    [string]$RepoRoot = ''
)
# Offline full-chain release verification:
# VERSION <-> release/release.json <-> dist binaries/SHA256SUMS <-> expected_dll_hash.h
# <-> signed release-manifest.json/.sig <-> public key <-> dist ZIP contents
# <-> generated bootstrap <-> README pinned bootstrap URL + SHA-256.
# Exits 0 only if every check passes.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'security-common.ps1')
. (Join-Path $PSScriptRoot 'release_trust.ps1')
if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent $PSScriptRoot }

$fail = 0
function Check([bool]$cond, [string]$name) {
    if ($cond) { Write-Output ("[OK]   " + $name) }
    else { Write-Output ("[FAIL] " + $name); $script:fail++ }
}
function Get-ZipEntrySha256($archive, [string]$name) {
    $e = $archive.GetEntry($name)
    if ($null -eq $e) { return $null }
    $s = $e.Open()
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        return ([System.BitConverter]::ToString($sha.ComputeHash($s)) -replace '-', '').ToLowerInvariant()
    } finally { $s.Dispose(); $sha.Dispose() }
}
function Read-ZipEntryText($archive, [string]$name) {
    $e = $archive.GetEntry($name)
    if ($null -eq $e) { return $null }
    $s = $e.Open()
    $r = New-Object System.IO.StreamReader($s, [System.Text.Encoding]::UTF8)
    try { return $r.ReadToEnd() } finally { $r.Dispose(); $s.Dispose() }
}

$versionPath = Join-Path $RepoRoot 'VERSION'
$releaseJsonPath = Join-Path $RepoRoot 'release\release.json'
$keyInfoPath = Join-Path $RepoRoot 'release\key-info.json'
$pubPath = Join-Path $RepoRoot 'release\public-key.xml'
$dist = Join-Path $RepoRoot 'dist'
$sums = Join-Path $dist 'SHA256SUMS.txt'
$dll = Join-Path $dist 'w11cat.dll'
$watch = Join-Path $dist 'w11cat-watch.exe'
$bootstrap = Join-Path $dist 'bootstrap.ps1'
$manifestPath = Join-Path $dist 'release-manifest.json'
$sigPath = Join-Path $dist 'release-manifest.sig'
$manifestRawText = [System.IO.File]::ReadAllText($manifestPath, [System.Text.Encoding]::UTF8)
Check (-not $manifestRawText.Contains("`r")) 'release-manifest.json uses canonical LF bytes (no CRLF normalization)'
$releaseRawText = [System.IO.File]::ReadAllText($releaseJsonPath, [System.Text.Encoding]::UTF8)
Check (-not $releaseRawText.Contains("`r")) 'release/release.json uses canonical LF bytes (no CRLF normalization)'

$missing = @()
foreach ($p in @($versionPath, $releaseJsonPath, $keyInfoPath, $pubPath, $sums, $dll, $watch, $bootstrap, $manifestPath, $sigPath)) {
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { $missing += $p }
}
if ($missing.Count -gt 0) {
    foreach ($m in $missing) { Write-Output ("VERIFY_FAIL missing " + $m) }
    exit 1
}

$version = ([System.IO.File]::ReadAllText($versionPath, [System.Text.Encoding]::UTF8)).Trim()
Check ($version -match '^[0-9]+\.[0-9]+\.[0-9]+$') ("VERSION format valid (" + $version + ")")
$meta = [System.IO.File]::ReadAllText($releaseJsonPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
$keyInfo = [System.IO.File]::ReadAllText($keyInfoPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
$pubXml = ([System.IO.File]::ReadAllText($pubPath, [System.Text.Encoding]::UTF8)).Trim()

Check ([string]$meta.product -eq 'w11cat') 'release.json product=w11cat'
Check ([string]$meta.version -eq $version) 'release.json version matches VERSION'
Check ([string]$meta.sourceCommit -match '^[0-9a-f]{40}$') 'release.json sourceCommit is a 40-hex commit'
Check ([string]$meta.sourceTreeClean -eq 'True') 'release.json records a clean formal source tree build'
Check ($null -eq $meta.PSObject.Properties['releaseTag']) 'release.json has no GitHub Release tag semantics'

$dllSha = Get-FileSha256Hex -Path $dll
$watchSha = Get-FileSha256Hex -Path $watch
$bootSha = Get-FileSha256Hex -Path $bootstrap
$sumDll = Get-ExpectedHashFromSums -SumsPath $sums -FileName 'w11cat.dll'
$sumWatch = Get-ExpectedHashFromSums -SumsPath $sums -FileName 'w11cat-watch.exe'
$sumBoot = Get-ExpectedHashFromSums -SumsPath $sums -FileName 'bootstrap.ps1'
Check ($dllSha -eq $sumDll) 'dist/w11cat.dll matches dist/SHA256SUMS.txt'
Check ($watchSha -eq $sumWatch) 'dist/w11cat-watch.exe matches dist/SHA256SUMS.txt'
Check ($bootSha -eq $sumBoot) 'dist/bootstrap.ps1 matches dist/SHA256SUMS.txt'
Check ($dllSha -eq [string]$meta.artifacts.'w11cat.dll'.sha256) 'release.json DLL hash matches dist artifact'
Check ([int64]$meta.artifacts.'w11cat.dll'.size -eq (Get-Item -LiteralPath $dll).Length) 'release.json DLL size matches dist artifact'
Check ($watchSha -eq [string]$meta.artifacts.'w11cat-watch.exe'.sha256) 'release.json watcher hash matches dist artifact'
Check ([int64]$meta.artifacts.'w11cat-watch.exe'.size -eq (Get-Item -LiteralPath $watch).Length) 'release.json watcher size matches dist artifact'
Check ([string]$meta.requiresDllSha256 -eq $dllSha) 'release.json requiresDllSha256 matches dist DLL'

$hdr = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'src\w11cat\watch\expected_dll_hash.h'), [System.Text.Encoding]::UTF8)
Check ($hdr -match [regex]::Escape($dllSha)) 'watcher embedded expected DLL hash matches dist artifact'

$pubSha = Get-FileSha256Hex -Path $pubPath
Check ([string]$keyInfo.publicKeySha256 -eq $pubSha) 'release/key-info.json public key fingerprint matches release/public-key.xml'
Check ([string]$meta.distribution.keyId -eq [string]$keyInfo.keyId) 'release.json distribution keyId matches key-info.json'
Check ([string]$meta.distribution.bootstrapSha256 -eq $bootSha) 'release.json bootstrap hash matches dist/bootstrap.ps1'
Check ($pubXml -notmatch '<D>|<P>|<Q>' ) 'public key contains no private components'

$sigCheck = Test-W11CatManifestSignature -ManifestPath $manifestPath -SignaturePath $sigPath -PublicKeyXml $pubXml
Check ($sigCheck.Ok) ("release manifest signature: " + $sigCheck.Reason)
$manifest = [System.IO.File]::ReadAllText($manifestPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
$probs = @(Get-W11CatManifestProblems -Manifest $manifest -ExpectedVersion $version -ExpectedSourceCommit ([string]$meta.sourceCommit) -ExpectedKeyId ([string]$keyInfo.keyId))
Check ($probs.Count -eq 0) ("manifest field binding: " + $(if ($probs.Count -eq 0) { 'OK' } else { $probs -join '; ' }))
Check ([string]$manifest.keyId -eq [string]$keyInfo.keyId) 'manifest keyId matches release key'
Check ([int64]$manifest.artifacts.'w11cat.dll'.size -eq (Get-Item -LiteralPath $dll).Length -and [string]$manifest.artifacts.'w11cat.dll'.sha256 -eq $dllSha) 'manifest DLL hash/size matches dist artifact'
Check ([int64]$manifest.artifacts.'w11cat-watch.exe'.size -eq (Get-Item -LiteralPath $watch).Length -and [string]$manifest.artifacts.'w11cat-watch.exe'.sha256 -eq $watchSha) 'manifest watcher hash/size matches dist artifact'

# distribution sources: no plain http / third-party proxies, fixed GitHub raw tag last
$sources = @($meta.distribution.sources)
Check ($sources.Count -ge 1) 'release.json lists at least one distribution source'
$badSource = $false
foreach ($s in $sources) {
    if ([string]$s -notmatch '^https://') { $badSource = $true }
}
Check (-not $badSource) 'all distribution sources are https'
$tag = 'v' + $version
$expectedGithub = 'https://raw.githubusercontent.com/ium9khbep8834-maker/w11cat-next/' + $tag + '/dist'
$expectedGithubApi = 'https://api.github.com/repos/ium9khbep8834-maker/w11cat-next/contents/dist'
Check ($sources.Count -ge 2) 'release.json lists GitHub raw + API fixed-version sources'
Check ([string]$sources[$sources.Count - 2] -eq $expectedGithub) 'second-to-last source is the fixed-version GitHub raw path'
Check ([string]$sources[$sources.Count - 1] -eq $expectedGithubApi) 'last source is the fixed-version GitHub API raw fallback'
Check (@($meta.distribution.mirrors).Count -eq ($sources.Count - 2)) 'mirror list count matches configured mirrors (0 mirrors now)'

# ZIP
$zipName = 'w11cat-' + $version + '.zip'
$zipPath = Join-Path $dist $zipName
Check (Test-Path -LiteralPath $zipPath -PathType Leaf) ("dist archive present: " + $zipName)
if (Test-Path -LiteralPath $zipPath -PathType Leaf) {
    $zipSha = Get-FileSha256Hex -Path $zipPath
    $zipSize = (Get-Item -LiteralPath $zipPath).Length
    Check ([string]$manifest.artifacts.zip.name -eq $zipName) 'manifest zip name matches VERSION'
    Check ([int64]$manifest.artifacts.zip.size -eq $zipSize) 'manifest zip size matches dist archive'
    Check ([string]$manifest.artifacts.zip.sha256 -eq $zipSha) 'manifest zip SHA-256 matches dist archive'
    Write-Output ("       archive SHA-256: " + $zipSha + "  size: " + $zipSize)

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [System.IO.Compression.ZipFile]::OpenRead((Resolve-Path -LiteralPath $zipPath).Path)
    try {
        $rootName = 'w11cat-' + $version
        $rootPrefix = $rootName + '/'
        $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $badEntry = ''
        $total = [int64]0
        $entryCount = 0
        foreach ($e in $archive.Entries) {
            $entryCount++
            $name = $e.FullName
            if ($entryCount -gt 500) { $badEntry = 'entry count > 500'; break }
            if (-not (Test-W11CatZipEntryNameSafe -Name $name)) { $badEntry = 'unsafe name: ' + $name; break }
            if (-not $name.StartsWith($rootPrefix, [System.StringComparison]::OrdinalIgnoreCase)) { $badEntry = 'outside root: ' + $name; break }
            if (-not $seen.Add($name)) { $badEntry = 'duplicate: ' + $name; break }
            if ((($e.ExternalAttributes -shr 16) -band 0xF000) -eq 0xA000) { $badEntry = 'symlink: ' + $name; break }
            if ($e.Length -lt 0 -or $e.Length -gt 16777216) { $badEntry = 'entry too large: ' + $name; break }
            $total += $e.Length
            if ($total -gt 67108864) { $badEntry = 'archive too large'; break }
        }
        Check ($badEntry -eq '') ("ZIP structure safe (" + $entryCount + " entries)" + $(if ($badEntry) { ': ' + $badEntry } else { '' }))
        $req = @('README.md', 'VERSION', 'tools/install.ps1', 'tools/security-common.ps1', 'tools/uninstall.ps1', 'dist/w11cat.dll', 'dist/w11cat-watch.exe', 'dist/SHA256SUMS.txt', 'dist/bootstrap.ps1', 'release/release.json')
        $missingReq = @()
        foreach ($r in $req) {
            if ($null -eq $archive.GetEntry($rootPrefix + $r)) { $missingReq += $r }
        }
        Check ($missingReq.Count -eq 0) ("ZIP contains required fixed paths" + $(if ($missingReq.Count -gt 0) { ': missing ' + ($missingReq -join ', ') } else { '' }))
        if ($missingReq.Count -eq 0) {
            Check ((Get-ZipEntrySha256 $archive ($rootPrefix + 'dist/w11cat.dll')) -eq $dllSha) 'ZIP dist/w11cat.dll matches dist artifact'
            Check ((Get-ZipEntrySha256 $archive ($rootPrefix + 'dist/w11cat-watch.exe')) -eq $watchSha) 'ZIP dist/w11cat-watch.exe matches dist artifact'
            Check ((Get-ZipEntrySha256 $archive ($rootPrefix + 'dist/SHA256SUMS.txt')) -eq (Get-FileSha256Hex -Path $sums)) 'ZIP dist/SHA256SUMS.txt matches dist manifest'
            Check ((Get-ZipEntrySha256 $archive ($rootPrefix + 'dist/bootstrap.ps1')) -eq $bootSha) 'ZIP dist/bootstrap.ps1 matches dist bootstrap'
            Check ((Get-ZipEntrySha256 $archive ($rootPrefix + 'release/release.json')) -eq (Get-FileSha256Hex -Path $releaseJsonPath)) 'ZIP release/release.json matches release metadata'
            Check (((Read-ZipEntryText $archive ($rootPrefix + 'VERSION')).Trim()) -eq $version) 'ZIP VERSION matches release version'
            $zipRel = (Read-ZipEntryText $archive ($rootPrefix + 'release/release.json')) | ConvertFrom-Json
            Check ([string]$zipRel.version -eq $version -and [string]$zipRel.sourceCommit -eq [string]$meta.sourceCommit) 'ZIP release.json version/sourceCommit match release metadata'
        }
    } finally { $archive.Dispose() }
}

# bootstrap regenerated from template + metadata must be byte-identical
$tmpBoot = Join-Path ([System.IO.Path]::GetTempPath()) ('w11cat_verify_boot_' + [Guid]::NewGuid().ToString('N') + '.ps1')
try {
    $srcList = @($meta.distribution.sources)
    $null = & (Join-Path $PSScriptRoot 'make_bootstrap.ps1') -Version $version -SourceCommit ([string]$meta.sourceCommit) -PublicKeyPath $pubPath -KeyId ([string]$meta.distribution.keyId) -Sources $srcList -OutPath $tmpBoot
    Check ((Get-FileSha256Hex -Path $tmpBoot) -eq $bootSha) 'dist/bootstrap.ps1 matches generated template + release metadata'
} finally {
    if (Test-Path -LiteralPath $tmpBoot) { Remove-Item -LiteralPath $tmpBoot -Force -ErrorAction SilentlyContinue }
}

# README one-liner pins the exact bootstrap URL + SHA-256 and avoids unverified execution
$readmePath = Join-Path $RepoRoot 'README.md'
if (Test-Path -LiteralPath $readmePath -PathType Leaf) {
    $readme = [System.IO.File]::ReadAllText($readmePath, [System.Text.Encoding]::UTF8)
    $cmdLine = (($readme -split "\r?\n") | Where-Object { $_ -like 'powershell -NoProfile -ExecutionPolicy Bypass -Command "*' } | Select-Object -First 1)
    Check ($null -ne $cmdLine) 'README contains a one-line PowerShell install command'
    if ($cmdLine) {
        $bootUrl = 'https://raw.githubusercontent.com/ium9khbep8834-maker/w11cat-next/' + $tag + '/dist/bootstrap.ps1'
        $bootApiUrl = 'https://api.github.com/repos/ium9khbep8834-maker/w11cat-next/contents/dist/bootstrap.ps1?ref=' + $tag
        Check ($cmdLine.Contains("`$bootUrl='" + $bootUrl + "'")) 'README install command pins the fixed-version bootstrap URL'
        Check ($cmdLine.Contains("`$bootApi='" + $bootApiUrl + "'")) 'README install command pins the fixed-version GitHub API fallback URL'
        Check ($cmdLine.Contains("`$bootSha='" + $bootSha + "'")) 'README install command pins the exact bootstrap SHA-256'
        Check ($cmdLine -notmatch '(?i)invoke-expression|\biex\b') 'README install command does not use Invoke-Expression'
        Check ($cmdLine -notmatch '(?i)releases/download|/raw/master/|/master/') 'README install command does not use GitHub Release or floating master'
    }
    Check ($readme -match ('版本：' + [regex]::Escape($version))) 'README displayed version matches VERSION'
} else {
    Write-Output '[FAIL] README.md missing'; $script:fail++
}

if ($fail -ne 0) { Write-Output ("VERIFY_FAIL count=" + $fail); exit 1 }
Write-Output 'VERIFY_OK'
exit 0
