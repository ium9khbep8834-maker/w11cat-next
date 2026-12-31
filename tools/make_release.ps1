param(
    [string]$SourceCommit = '',
    [string]$OutDir = '',
    [switch]$UpdateDist,
    [switch]$Final,
    [string]$SigningKeyPath = '',
    [string]$KeyId = '',
    [string[]]$MirrorSources = @(),
    [string]$PublicKeyPath = '',
    [switch]$SkipSign
)
# Builds the unified release metadata (release/release.json), dist/bootstrap.ps1,
# deterministic package ZIP, dist/release-manifest.json + .sig and SHA256SUMS.
# -Final enforces a clean source tree matching -SourceCommit and a real offline
# signature (private key outside the repository) before writing distribution files.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'security-common.ps1')
. (Join-Path $PSScriptRoot 'release_trust.ps1')

$root = Split-Path -Parent $PSScriptRoot
$dist = Join-Path $root 'dist'
$releaseDir = Join-Path $root 'release'
if (-not $OutDir) { $OutDir = Join-Path $root 'build\release' }
New-Item -ItemType Directory -Force -Path $releaseDir, $dist, $OutDir | Out-Null

$versionFile = Join-Path $root 'VERSION'
if (-not (Test-Path -LiteralPath $versionFile -PathType Leaf)) { throw 'VERSION file missing' }
$Version = ([System.IO.File]::ReadAllText($versionFile, [System.Text.Encoding]::UTF8)).Trim()
if ($Version -notmatch '^[0-9]+\.[0-9]+\.[0-9]+$') { throw "VERSION has invalid format: $Version" }

$git = Get-Command git -ErrorAction SilentlyContinue
if (-not $git) { throw 'git is required to build release metadata (source commit binding)' }
if (-not $SourceCommit) {
    $SourceCommit = (& git -C $root rev-parse HEAD 2>$null | Select-Object -First 1)
}
if ([string]::IsNullOrWhiteSpace($SourceCommit) -or $SourceCommit -notmatch '^[0-9a-f]{40}$') {
    throw "valid -SourceCommit (40 lowercase hex) is required; got: $SourceCommit"
}
if ($Final) {
    $dirtySource = @(& git -C $root status --porcelain -- src tools tests VERSION 2>$null)
    if ($dirtySource.Count -gt 0) {
        throw ("formal build requires clean source paths (src/tools/tests/VERSION); dirty:`n" + ($dirtySource -join "`n"))
    }
    & git -C $root diff --quiet $SourceCommit -- src tools tests VERSION
    if ($LASTEXITCODE -ne 0) {
        throw "formal build: working tree source paths differ from SourceCommit $SourceCommit"
    }
    $commitVersion = ([string](& git -C $root show ($SourceCommit + ':VERSION') 2>$null | Select-Object -First 1)).Trim()
    if ($commitVersion -ne $Version) { throw "formal build: VERSION at $SourceCommit ($commitVersion) != working VERSION ($Version)" }
}

$dll = Join-Path $dist 'w11cat.dll'
$watch = Join-Path $dist 'w11cat-watch.exe'
$buildDll = Join-Path $root 'build\w11cat.dll'
$buildWatch = Join-Path $root 'build\w11cat-watch.exe'
if ($UpdateDist) {
    foreach ($p in @($buildDll, $buildWatch)) {
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { throw "missing build output: $p (run tools/build_zig.ps1 first)" }
    }
    Copy-Item -LiteralPath $buildDll -Destination $dll -Force
    Copy-Item -LiteralPath $buildWatch -Destination $watch -Force
    Write-Output 'DIST_BINARIES_UPDATED'
}
foreach ($p in @($dll, $watch)) {
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { throw "Missing dist artifact: $p" }
}
$dllSha = Get-FileSha256Hex -Path $dll
$watchSha = Get-FileSha256Hex -Path $watch
$dllSize = (Get-Item -LiteralPath $dll).Length
$watchSize = (Get-Item -LiteralPath $watch).Length

$hashHeader = Join-Path $root 'src\w11cat\watch\expected_dll_hash.h'
if (-not (Test-Path -LiteralPath $hashHeader -PathType Leaf)) { throw 'expected_dll_hash.h missing' }
$hdrText = [System.IO.File]::ReadAllText($hashHeader, [System.Text.Encoding]::UTF8)
if ($hdrText -notmatch [regex]::Escape($dllSha)) {
    throw 'watcher embedded expected DLL hash (expected_dll_hash.h) does not match dist/w11cat.dll; rebuild watcher first'
}
if ($Final) {
    if ((Get-FileSha256Hex -Path $buildDll) -ne $dllSha) { throw 'formal build: build/w11cat.dll differs from dist/w11cat.dll' }
    if ((Get-FileSha256Hex -Path $buildWatch) -ne $watchSha) { throw 'formal build: build/w11cat-watch.exe differs from dist/w11cat-watch.exe' }
}

# ---- toolchain / dependency metadata ----
$zigVersion = ''
try {
    $zig = if (Get-Command zig -ErrorAction SilentlyContinue) { (Get-Command zig).Source } elseif (Test-Path 'C:\zig\zig.exe') { 'C:\zig\zig.exe' } else { '' }
    if ($zig) { $zigVersion = (& $zig version 2>$null | Select-Object -First 1) }
} catch {}
$sdkVersion = ''
$kits = 'C:\Program Files (x86)\Windows Kits\10\Include'
if (Test-Path -LiteralPath $kits) {
    $sdkVersion = (Get-ChildItem -LiteralPath $kits -Directory -ErrorAction SilentlyContinue |
        Where-Object { Test-Path (Join-Path $_.FullName 'cppwinrt\winrt\base.h') } |
        Sort-Object Name -Descending | Select-Object -First 1 -ExpandProperty Name)
}
$mhFiles = Get-ChildItem -LiteralPath (Join-Path $root 'third_party\minhook') -Recurse -File | Sort-Object FullName
$mhSha = [System.Security.Cryptography.SHA256]::Create()
try {
    $mhParts = @()
    foreach ($mf in $mhFiles) {
        $rel = $mf.FullName.Substring($root.Length + 1).Replace('\', '/')
        $mhParts += ($rel + '=' + (Get-FileSha256Hex -Path $mf.FullName))
    }
    $mhDigest = ([System.BitConverter]::ToString($mhSha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes(($mhParts -join "`n")))) -replace '-', '').ToLowerInvariant()
} finally { $mhSha.Dispose() }

# ---- bootstrap + distribution sources ----
$keyInfo = [System.IO.File]::ReadAllText((Join-Path $releaseDir 'key-info.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
if (-not $KeyId) { $KeyId = [string]$keyInfo.keyId }
if (-not $PublicKeyPath) { $PublicKeyPath = Join-Path $releaseDir 'public-key.xml' }
foreach ($src in @($MirrorSources)) {
    $s = ([string]$src).Trim()
    if (-not $s.StartsWith('https://')) { throw ("mirror source must be https:// (no plain http/unknown proxies): " + $s) }
}
$tag = 'v' + $Version
$githubSource = 'https://raw.githubusercontent.com/ium9khbep8834-maker/w11cat-next/' + $tag + '/dist'
$githubApiSource = 'https://api.github.com/repos/ium9khbep8834-maker/w11cat-next/contents/dist'
$sources = @()
foreach ($src in @($MirrorSources)) { $sources += ([string]$src).Trim().TrimEnd('/') }
$sources += $githubSource
$sources += $githubApiSource
$bootstrapPath = Join-Path $dist 'bootstrap.ps1'
$null = & (Join-Path $PSScriptRoot 'make_bootstrap.ps1') -Version $Version -SourceCommit $SourceCommit -PublicKeyPath $PublicKeyPath -KeyId $KeyId -Sources $sources -OutPath $bootstrapPath
if (-not (Test-Path -LiteralPath $bootstrapPath -PathType Leaf)) { throw 'bootstrap generation failed' }
$bootstrapSha = Get-FileSha256Hex -Path $bootstrapPath

# dist/SHA256SUMS.txt contains only files that are also inside the ZIP (no hash cycles).
$sumsText = @(
    ($dllSha + ' *w11cat.dll'),
    ($watchSha + ' *w11cat-watch.exe'),
    ($bootstrapSha + ' *bootstrap.ps1')
) -join "`n"
[System.IO.File]::WriteAllText((Join-Path $dist 'SHA256SUMS.txt'), $sumsText + "`n", (New-Object System.Text.UTF8Encoding($false)))

# ---- release/release.json (local build metadata; not a GitHub Release descriptor) ----
$builtAt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
$meta = [ordered]@{
    product = 'w11cat'
    version = $Version
    sourceCommit = $SourceCommit
    builtAtUtc = $builtAt
    buildConfiguration = 'Release'
    sourceTreeClean = [bool]$Final
    buildArgs = '-target x86_64-windows-gnu -std=c++20 -O2 -shared -DUNICODE -D_UNICODE (see tools/build_zig.ps1)'
    toolchain = [ordered]@{
        zig = $zigVersion
        windowsSdk = $(if ($sdkVersion) { $sdkVersion } else { 'unknown' })
        cppwinrt = 'Windows SDK cppwinrt headers'
        minhook = [ordered]@{
            version = 'vendored snapshot'
            filesDigestSha256 = $mhDigest
        }
    }
    artifacts = [ordered]@{
        'w11cat.dll' = [ordered]@{ sha256 = $dllSha; size = $dllSize }
        'w11cat-watch.exe' = [ordered]@{ sha256 = $watchSha; size = $watchSize }
    }
    signature = [ordered]@{
        signed = $false
        required = $false
        status = 'NotSigned'
        kind = 'Authenticode'
        note = 'Binaries are not Authenticode-signed. Independent release authenticity comes from the offline RSA-signed release manifest (release-manifest.json/.sig); SHA-256 alone is integrity only.'
    }
    distribution = [ordered]@{
        mode = 'fixed-version-raw'
        tag = $tag
        bootstrap = 'dist/bootstrap.ps1'
        bootstrapSha256 = $bootstrapSha
        sources = @($sources)
        mirrors = @($MirrorSources)
        keyId = $KeyId
    }
    requiresDllSha256 = $dllSha
}
$releaseJsonText = (($meta | ConvertTo-Json -Depth 8).Replace("`r`n", "`n")) + "`n"
[System.IO.File]::WriteAllText((Join-Path $releaseDir 'release.json'), $releaseJsonText, (New-Object System.Text.UTF8Encoding($false)))

# ---- deterministic package ZIP ----
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$stageRootName = "w11cat-$Version"
$zipPath = Join-Path $OutDir ("$stageRootName.zip")
if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
$tracked = @(& git -C $root ls-files 2>$null)
if ($tracked.Count -eq 0) { throw 'No tracked files (git ls-files returned empty)' }
$includePattern = '^(README\.md|SECURITY\.md|LICENSE|VERSION|release/(release\.json|public-key\.xml|key-info\.json)|dist/(w11cat\.dll|w11cat-watch\.exe|SHA256SUMS\.txt|bootstrap\.ps1)|src/|tests/|third_party/|tools/)'
$fileSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
foreach ($rel in $tracked) {
    if ($rel -notmatch $includePattern) { continue }
    $full = Join-Path $root ($rel -replace '/', '\')
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
    [void]$fileSet.Add($rel)
}
foreach ($must in @('README.md', 'VERSION', 'dist/SHA256SUMS.txt', 'dist/bootstrap.ps1', 'dist/w11cat.dll', 'dist/w11cat-watch.exe', 'release/release.json', 'tools/install.ps1')) {
    $full = Join-Path $root ($must -replace '/', '\')
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { throw ("required package file missing: " + $must) }
    [void]$fileSet.Add($must)
}
$sorted = @($fileSet | Sort-Object)
$fixedTime = [DateTimeOffset]::new(2026, 1, 1, 0, 0, 0, [TimeSpan]::Zero)
$fs = [System.IO.File]::Open($zipPath, [System.IO.FileMode]::CreateNew)
try {
    $zip = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($rel in $sorted) {
            $full = Join-Path $root ($rel -replace '/', '\')
            if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
            $entryName = "$stageRootName/$rel"
            $entry = $zip.CreateEntry($entryName, [System.IO.Compression.CompressionLevel]::Optimal)
            $entry.LastWriteTime = $fixedTime
            $outStream = $entry.Open()
            try {
                $inStream = [System.IO.File]::OpenRead($full)
                try { $inStream.CopyTo($outStream) } finally { $inStream.Dispose() }
            } finally { $outStream.Dispose() }
        }
    } finally { $zip.Dispose() }
} finally { $fs.Dispose() }

$zipSha = Get-FileSha256Hex -Path $zipPath
$zipSize = (Get-Item -LiteralPath $zipPath).Length
$distZipPath = Join-Path $dist ("$stageRootName.zip")
Copy-Item -LiteralPath $zipPath -Destination $distZipPath -Force

# ---- signed release manifest (TLS-independent authenticity anchor) ----
if ($Final -and $SkipSign) { throw 'formal build requires a signed manifest (-SkipSign is not allowed with -Final)' }
if (-not $SigningKeyPath) { $SigningKeyPath = [Environment]::GetEnvironmentVariable('W11CAT_SIGNING_KEY') }
if (-not $SkipSign -and -not $SigningKeyPath) { throw 'signing key required: pass -SigningKeyPath or set W11CAT_SIGNING_KEY (private key outside repo)' }

$manifest = [ordered]@{
    formatVersion = 1
    product = 'w11cat'
    version = $Version
    sourceCommit = $SourceCommit
    keyId = $KeyId
    buildId = $builtAt
    buildConfig = 'Release|x86_64-windows-gnu|cppwinrt|-O2'
    toolchain = [ordered]@{
        zig = $zigVersion
        windowsSdk = $(if ($sdkVersion) { $sdkVersion } else { 'unknown' })
    }
    artifacts = [ordered]@{
        zip = [ordered]@{ name = "$stageRootName.zip"; size = $zipSize; sha256 = $zipSha }
        'w11cat.dll' = [ordered]@{ size = $dllSize; sha256 = $dllSha }
        'w11cat-watch.exe' = [ordered]@{ size = $watchSize; sha256 = $watchSha }
    }
}
$manifestPath = Join-Path $dist 'release-manifest.json'
$sigPath = Join-Path $dist 'release-manifest.sig'
if (Test-Path -LiteralPath $sigPath) { Remove-Item -LiteralPath $sigPath -Force }
$manifestText = (($manifest | ConvertTo-Json -Depth 8).Replace("`r`n", "`n")) + "`n"
if ($manifestText.Contains("`r")) { throw 'manifest contains CR bytes; signed artifact must be canonical LF' }
[System.IO.File]::WriteAllText($manifestPath, $manifestText, (New-Object System.Text.UTF8Encoding($false)))
if (-not $SkipSign) {
    $signOut = & (Join-Path $PSScriptRoot 'sign_release.ps1') -ManifestPath $manifestPath -SignaturePath $sigPath -KeyPath $SigningKeyPath -PublicKeyPath $PublicKeyPath
    Write-Output ('MANIFEST_SIGNED_STAGE ' + $signOut)
    $pubXml = ([System.IO.File]::ReadAllText($PublicKeyPath, [System.Text.Encoding]::UTF8)).Trim()
    $sigCheck = Test-W11CatManifestSignature -ManifestPath $manifestPath -SignaturePath $sigPath -PublicKeyXml $pubXml
    if (-not $sigCheck.Ok) { throw ('manifest signature self-check failed: ' + $sigCheck.Reason) }
    $mObj = [System.IO.File]::ReadAllText($manifestPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    $probs = @(Get-W11CatManifestProblems -Manifest $mObj -ExpectedVersion $Version -ExpectedSourceCommit $SourceCommit -ExpectedKeyId $KeyId)
    if ($probs.Count -gt 0) { throw ('manifest self-check failed: ' + ($probs -join '; ')) }
}
$finalZip = Join-Path $OutDir ("$stageRootName.zip")
if ([System.IO.Path]::GetFullPath($zipPath) -ne [System.IO.Path]::GetFullPath($finalZip)) {
    Copy-Item -LiteralPath $zipPath -Destination $finalZip -Force
}
Copy-Item -LiteralPath $manifestPath -Destination (Join-Path $OutDir 'release-manifest.json') -Force
if (Test-Path -LiteralPath $sigPath) { Copy-Item -LiteralPath $sigPath -Destination (Join-Path $OutDir 'release-manifest.sig') -Force }
Copy-Item -LiteralPath (Join-Path $dist 'SHA256SUMS.txt') -Destination (Join-Path $OutDir 'SHA256SUMS.txt') -Force
Copy-Item -LiteralPath (Join-Path $releaseDir 'release.json') -Destination (Join-Path $OutDir 'release.json') -Force
Copy-Item -LiteralPath $bootstrapPath -Destination (Join-Path $OutDir 'bootstrap.ps1') -Force

Write-Output ('RELEASE_VERSION ' + $Version)
Write-Output ('RELEASE_SOURCE_COMMIT ' + $SourceCommit)
Write-Output ('DLL_SHA256 ' + $dllSha)
Write-Output ('WATCH_SHA256 ' + $watchSha)
Write-Output ('BOOTSTRAP_SHA256 ' + $bootstrapSha)
Write-Output ('RELEASE_ZIP ' + $zipPath)
Write-Output ('RELEASE_ZIP_SHA256 ' + $zipSha)
Write-Output ('RELEASE_ZIP_SIZE ' + $zipSize)
if ($SkipSign) { Write-Output 'MANIFEST_UNSIGNED_DEV_ONLY' }
else { Write-Output ('MANIFEST_SIG ' + (Join-Path $OutDir 'release-manifest.sig')) }
