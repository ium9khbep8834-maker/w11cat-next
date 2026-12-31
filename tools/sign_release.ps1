param(
    [Parameter(Mandatory=$true)][string]$ManifestPath,
    [Parameter(Mandatory=$true)][string]$SignaturePath,
    [string]$KeyPath = '',
    [string]$PublicKeyPath = ''
)
# Signs a release manifest with the offline RSA private key (PKCS#1 v1.5 + SHA-256).
# The private key MUST stay outside the repository; it is never copied, printed or
# embedded in build outputs.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'release_trust.ps1')
$root = Split-Path -Parent $PSScriptRoot

if (-not $KeyPath) { $KeyPath = [Environment]::GetEnvironmentVariable('W11CAT_SIGNING_KEY') }
if (-not $KeyPath) { throw 'Signing key path required: pass -KeyPath or set W11CAT_SIGNING_KEY (private key stays outside the repository).' }
$fullKey = [System.IO.Path]::GetFullPath($KeyPath)
$repoPrefix = [System.IO.Path]::GetFullPath($root).TrimEnd('\') + '\'
if ($fullKey.StartsWith($repoPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw 'Refusing to use a private signing key located inside the repository.'
}
if (-not (Test-Path -LiteralPath $fullKey -PathType Leaf)) { throw ('Signing key not found: ' + $fullKey) }
if (-not (Test-Path -LiteralPath $ManifestPath -PathType Leaf)) { throw ('Manifest not found: ' + $ManifestPath) }
if (-not $PublicKeyPath) { $PublicKeyPath = Join-Path $root 'release\public-key.xml' }
if (-not (Test-Path -LiteralPath $PublicKeyPath -PathType Leaf)) { throw ('Public key not found: ' + $PublicKeyPath) }

$pubXml = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $PublicKeyPath).Path, [System.Text.Encoding]::UTF8).Trim()
$privXml = [System.IO.File]::ReadAllText($fullKey, [System.Text.Encoding]::UTF8).Trim()
$privParams = ConvertFrom-W11CatRsaPrivateKeyXml -PrivateKeyXml $privXml
$pubParams = ConvertFrom-W11CatRsaPublicKeyXml -PublicKeyXml $pubXml
function Same-Bytes([byte[]]$a, [byte[]]$b) {
    if ($null -eq $a -or $null -eq $b -or $a.Length -ne $b.Length) { return $false }
    for ($i = 0; $i -lt $a.Length; $i++) { if ($a[$i] -ne $b[$i]) { return $false } }
    return $true
}
if (-not ((Same-Bytes $privParams.Modulus $pubParams.Modulus) -and (Same-Bytes $privParams.Exponent $pubParams.Exponent))) {
    throw 'Private key does not match release/public-key.xml'
}

$bytes = [System.IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $ManifestPath).Path)
$rsa = [System.Security.Cryptography.RSA]::Create()
try {
    $rsa.ImportParameters($privParams)
    $sig = $rsa.SignData($bytes, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
} finally {
    $rsa.Dispose()
}
$sigText = [Convert]::ToBase64String($sig)
$sigOut = [System.IO.Path]::GetFullPath($SignaturePath)
[System.IO.File]::WriteAllText($sigOut, $sigText + "`n", (New-Object System.Text.UTF8Encoding($false)))
if (-not (Test-W11CatRsaSignature -PublicKeyXml $pubXml -Bytes $bytes -SignatureBase64 $sigText)) {
    throw 'Self-check failed: generated signature does not verify with release/public-key.xml'
}
Write-Output ('MANIFEST_SIGNED ' + $sigOut + ' bytes=' + $bytes.Length + ' key=' + $fullKey)
