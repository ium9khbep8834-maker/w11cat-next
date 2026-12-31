param(
    [Parameter(Mandatory=$true)][string]$Version,
    [Parameter(Mandatory=$true)][string]$SourceCommit,
    [Parameter(Mandatory=$true)][string]$PublicKeyPath,
    [string]$KeyId = 'w11cat-release-2026-rsa2048',
    [string[]]$Sources = @(),
    [Parameter(Mandatory=$true)][string]$OutPath
)
# Generates dist/bootstrap.ps1 from tools/bootstrap.template.ps1 by injecting the
# release constants (embedded public key, key id, expected version/source commit,
# ordered download sources: mirrors first, GitHub fixed-version fallback last).
$ErrorActionPreference = 'Stop'
if ($Version -notmatch '^[0-9]+\.[0-9]+\.[0-9]+$') { throw ('invalid version: ' + $Version) }
if ($SourceCommit -notmatch '^[0-9a-f]{40}$') { throw ('invalid source commit (need 40 lowercase hex): ' + $SourceCommit) }
if ($KeyId -notmatch '^[A-Za-z0-9._-]+$') { throw ('invalid key id: ' + $KeyId) }
if ($Sources.Count -lt 1) { throw 'At least one download source is required' }
foreach ($s in $Sources) {
    if ([string]::IsNullOrWhiteSpace($s)) { throw 'Empty download source' }
    if (-not ($s.StartsWith('https://') -or $s.StartsWith('file:///'))) { throw ('Unsupported source scheme (https/file only): ' + $s) }
    if ($s -match "'") { throw ('Source contains quote: ' + $s) }
}
$root = Split-Path -Parent $PSScriptRoot
$templatePath = Join-Path $PSScriptRoot 'bootstrap.template.ps1'
if (-not (Test-Path -LiteralPath $templatePath -PathType Leaf)) { throw ('template missing: ' + $templatePath) }
if (-not (Test-Path -LiteralPath $PublicKeyPath -PathType Leaf)) { throw ('public key missing: ' + $PublicKeyPath) }
$template = [System.IO.File]::ReadAllText($templatePath, [System.Text.Encoding]::UTF8)
$pubXml = ([System.IO.File]::ReadAllText($PublicKeyPath, [System.Text.Encoding]::UTF8)).Trim()
if ($pubXml -notmatch '<RSAKeyValue>') { throw 'public key XML invalid' }
$pubB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($pubXml))
$sourcesPs = '@(' + (($Sources | ForEach-Object { "'" + $_ + "'" }) -join ', ') + ')'
$out = $template
$out = $out.Replace('__W11CAT_VERSION__', $Version)
$out = $out.Replace('__W11CAT_SOURCE_COMMIT__', $SourceCommit)
$out = $out.Replace('__W11CAT_KEY_ID__', $KeyId)
$out = $out.Replace('__W11CAT_PUBLIC_KEY_B64__', $pubB64)
$out = $out.Replace('__W11CAT_SOURCES_PS__', $sourcesPs)
if ($out -match '__W11CAT_[A-Z0-9_]+__') { throw 'unreplaced placeholder remains in generated bootstrap' }
$fullOut = [System.IO.Path]::GetFullPath($OutPath)
$dir = Split-Path -Parent $fullOut
if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
[System.IO.File]::WriteAllText($fullOut, $out, (New-Object System.Text.UTF8Encoding($true)))
Write-Output ('BOOTSTRAP_WRITTEN ' + $fullOut + ' sha256=' + (Get-FileHash -LiteralPath $fullOut -Algorithm SHA256).Hash.ToLowerInvariant())
