# Offline tests for release manifest signing/verification helpers and sign_release.ps1.
$ErrorActionPreference = 'Stop'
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
    try { return [pscustomobject]@{ Private = $rsa.ToXmlString($true); Public = $rsa.ToXmlString($false) } }
    finally { $rsa.Dispose() }
}
function Sign-Bytes([byte[]]$bytes, [string]$privXml) {
    $p = ConvertFrom-W11CatRsaPrivateKeyXml -PrivateKeyXml $privXml
    $rsa = [System.Security.Cryptography.RSA]::Create()
    try {
        $rsa.ImportParameters($p)
        return [Convert]::ToBase64String($rsa.SignData($bytes, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1))
    } finally { $rsa.Dispose() }
}
function New-ValidManifest {
    $art = [ordered]@{
        zip = [ordered]@{ name = 'w11cat-1.1.0.zip'; size = 100; sha256 = ('a' * 64) }
        'w11cat.dll' = [ordered]@{ size = 10; sha256 = ('b' * 64) }
        'w11cat-watch.exe' = [ordered]@{ size = 20; sha256 = ('c' * 64) }
    }
    return [pscustomobject]@{
        formatVersion = 1; product = 'w11cat'; version = '1.1.0'; sourceCommit = ('d' * 40)
        keyId = 'test-key'; artifacts = [pscustomobject]$art
    }
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) ('w11cat_trusttest_' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
try {
    $k1 = New-KeyPairXml
    $k2 = New-KeyPairXml
    $bytes = [Text.Encoding]::UTF8.GetBytes('w11cat manifest payload')

    # RSA signature basics
    $sig = Sign-Bytes $bytes $k1.Private
    Check (Test-W11CatRsaSignature -PublicKeyXml $k1.Public -Bytes $bytes -SignatureBase64 $sig) 'RSA signature verifies with matching public key'
    Check (-not (Test-W11CatRsaSignature -PublicKeyXml $k2.Public -Bytes $bytes -SignatureBase64 $sig)) 'RSA signature rejected with wrong public key'
    $badBytes = [byte[]]$bytes.Clone(); $badBytes[0] = $badBytes[0] -bxor 0xFF
    Check (-not (Test-W11CatRsaSignature -PublicKeyXml $k1.Public -Bytes $badBytes -SignatureBase64 $sig)) 'RSA signature rejected after payload tamper'
    Check (-not (Test-W11CatRsaSignature -PublicKeyXml $k1.Public -Bytes $bytes -SignatureBase64 ($sig.Substring(0, 20)))) 'truncated RSA signature rejected'
    Check (-not (Test-W11CatRsaSignature -PublicKeyXml $k1.Public -Bytes $bytes -SignatureBase64 '')) 'empty RSA signature rejected'
    Check (-not (Test-W11CatRsaSignature -PublicKeyXml '<bad/>' -Bytes $bytes -SignatureBase64 $sig)) 'malformed public key rejected safely'

    # Manifest signature files
    $mPath = Join-Path $tmp 'manifest.json'
    $sPath = Join-Path $tmp 'manifest.sig'
    [IO.File]::WriteAllBytes($mPath, $bytes)
    [IO.File]::WriteAllText($sPath, $sig + "`n", (New-Object Text.UTF8Encoding($false)))
    $r = Test-W11CatManifestSignature -ManifestPath $mPath -SignaturePath $sPath -PublicKeyXml $k1.Public
    Check ($r.Ok) 'manifest signature file verifies'
    $r = Test-W11CatManifestSignature -ManifestPath $mPath -SignaturePath $sPath -PublicKeyXml $k2.Public
    Check (-not $r.Ok) 'manifest signature file rejected with wrong key'
    [IO.File]::WriteAllText($sPath, (Sign-Bytes $bytes $k2.Private), (New-Object Text.UTF8Encoding($false)))
    $r = Test-W11CatManifestSignature -ManifestPath $mPath -SignaturePath $sPath -PublicKeyXml $k1.Public
    Check (-not $r.Ok) 'manifest signed with key2 fails against key1'
    [IO.File]::WriteAllText($sPath, $sig, (New-Object Text.UTF8Encoding($false)))
    $tampered = [byte[]]$bytes.Clone(); $tampered[1] = 0x20
    [IO.File]::WriteAllBytes($mPath, $tampered)
    $r = Test-W11CatManifestSignature -ManifestPath $mPath -SignaturePath $sPath -PublicKeyXml $k1.Public
    Check (-not $r.Ok) 'tampered manifest file rejected'
    Check (-not (Test-W11CatManifestSignature -ManifestPath (Join-Path $tmp 'nope.json') -SignaturePath $sPath -PublicKeyXml $k1.Public).Ok) 'missing manifest rejected'
    Check (-not (Test-W11CatManifestSignature -ManifestPath $mPath -SignaturePath (Join-Path $tmp 'nope.sig') -PublicKeyXml $k1.Public).Ok) 'missing signature rejected'

    # Manifest field binding
    $m = New-ValidManifest
    Check (@(Get-W11CatManifestProblems -Manifest $m -ExpectedVersion '1.1.0' -ExpectedSourceCommit ('d' * 40) -ExpectedKeyId 'test-key').Count -eq 0) 'valid manifest passes field checks'
    $m2 = New-ValidManifest; $m2.version = '9.9.9'
    Check (@(Get-W11CatManifestProblems -Manifest $m2 -ExpectedVersion '1.1.0' -ExpectedSourceCommit ('d' * 40)).Count -gt 0) 'version mismatch rejected'
    $m2 = New-ValidManifest; $m2.sourceCommit = ('e' * 40)
    Check (@(Get-W11CatManifestProblems -Manifest $m2 -ExpectedVersion '1.1.0' -ExpectedSourceCommit ('d' * 40)).Count -gt 0) 'sourceCommit mismatch rejected'
    $m2 = New-ValidManifest; $m2.sourceCommit = 'not-a-commit'
    Check (@(Get-W11CatManifestProblems -Manifest $m2 -ExpectedVersion '1.1.0' -ExpectedSourceCommit 'not-a-commit').Count -gt 0) 'non-hex sourceCommit rejected'
    $m2 = New-ValidManifest; $m2.keyId = 'other'
    Check (@(Get-W11CatManifestProblems -Manifest $m2 -ExpectedVersion '1.1.0' -ExpectedSourceCommit ('d' * 40) -ExpectedKeyId 'test-key').Count -gt 0) 'keyId mismatch rejected'
    $m2 = New-ValidManifest; $m2.product = 'other'
    Check (@(Get-W11CatManifestProblems -Manifest $m2 -ExpectedVersion '1.1.0' -ExpectedSourceCommit ('d' * 40)).Count -gt 0) 'product mismatch rejected'
    $m2 = New-ValidManifest; $m2.formatVersion = 2
    Check (@(Get-W11CatManifestProblems -Manifest $m2 -ExpectedVersion '1.1.0' -ExpectedSourceCommit ('d' * 40)).Count -gt 0) 'formatVersion mismatch rejected'
    $m2 = New-ValidManifest; $m2.artifacts.zip.name = 'w11cat-0.0.1.zip'
    Check (@(Get-W11CatManifestProblems -Manifest $m2 -ExpectedVersion '1.1.0' -ExpectedSourceCommit ('d' * 40)).Count -gt 0) 'zip name mismatch rejected'
    $m2 = New-ValidManifest; $m2.artifacts.zip.sha256 = '1234'
    Check (@(Get-W11CatManifestProblems -Manifest $m2 -ExpectedVersion '1.1.0' -ExpectedSourceCommit ('d' * 40)).Count -gt 0) 'invalid zip sha256 rejected'
    $m2 = New-ValidManifest; $m2.artifacts.zip.size = 0
    Check (@(Get-W11CatManifestProblems -Manifest $m2 -ExpectedVersion '1.1.0' -ExpectedSourceCommit ('d' * 40)).Count -gt 0) 'invalid zip size rejected'
    $m2 = New-ValidManifest; $m2.artifacts.PSObject.Properties.Remove('w11cat.dll')
    Check (@(Get-W11CatManifestProblems -Manifest $m2 -ExpectedVersion '1.1.0' -ExpectedSourceCommit ('d' * 40)).Count -gt 0) 'missing DLL artifact rejected'
    Check (@(Get-W11CatManifestProblems -Manifest $null -ExpectedVersion '1.1.0' -ExpectedSourceCommit ('d' * 40)).Count -gt 0) 'null manifest rejected'

    # Public key metadata consistency
    $pubTracked = Join-Path $root 'release\public-key.xml'
    $keyInfo = [IO.File]::ReadAllText((Join-Path $root 'release\key-info.json'), [Text.Encoding]::UTF8) | ConvertFrom-Json
    $pubSha = (Get-FileHash -LiteralPath $pubTracked -Algorithm SHA256).Hash.ToLowerInvariant()
    Check ([string]$keyInfo.publicKeySha256 -eq $pubSha) 'release/key-info.json public key fingerprint matches release/public-key.xml'
    Check ([string]$keyInfo.keyId -eq 'w11cat-release-2026-rsa2048') 'release keyId is recorded'
    Check ([System.IO.File]::ReadAllText($pubTracked, [Text.Encoding]::UTF8).Trim() -notmatch 'PRIVATE|<D>') 'tracked public key contains no private components'

    # sign_release.ps1 end-to-end with temporary key outside repo
    $privPath = Join-Path $tmp 'temp.private.xml'
    $pubPath = Join-Path $tmp 'temp.public.xml'
    [IO.File]::WriteAllText($privPath, $k1.Private, (New-Object Text.UTF8Encoding($false)))
    [IO.File]::WriteAllText($pubPath, $k1.Public, (New-Object Text.UTF8Encoding($false)))
    $manPath = Join-Path $tmp 'signme.json'
    $outSig = Join-Path $tmp 'signme.sig'
    [IO.File]::WriteAllText($manPath, '{"formatVersion":1}', (New-Object Text.UTF8Encoding($false)))
    $signScript = Join-Path $root 'tools\sign_release.ps1'
    $signOut = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $signScript -ManifestPath $manPath -SignaturePath $outSig -KeyPath $privPath -PublicKeyPath $pubPath 2>&1
    Check ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $outSig)) 'sign_release.ps1 signs a manifest with an external test key'
    $sigText = [IO.File]::ReadAllText($outSig, [Text.Encoding]::ASCII).Trim()
    Check (Test-W11CatRsaSignature -PublicKeyXml $k1.Public -Bytes ([IO.File]::ReadAllBytes($manPath)) -SignatureBase64 $sigText) 'sign_release.ps1 output verifies with the matching public key'

    # signing with a key that does not match release/public-key.xml fails
    function Invoke-Child([string]$Exe, [string[]]$ChildArgs) {
        $old = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $out = & $Exe @ChildArgs 2>&1
            $code = $LASTEXITCODE
        } finally { $ErrorActionPreference = $old }
        return [pscustomobject]@{ Code = $code; Output = (($out | ForEach-Object { [string]$_ }) -join "`n") }
    }
    $outSig2 = Join-Path $tmp 'signme2.sig'
    $outBad = Invoke-Child 'powershell.exe' @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $signScript, '-ManifestPath', $manPath, '-SignaturePath', $outSig2, '-KeyPath', $privPath)
    Check ($outBad.Code -ne 0 -and -not (Test-Path -LiteralPath $outSig2)) 'sign_release.ps1 refuses a key that does not match release/public-key.xml'

    # a private key path inside the repository is refused
    $outBad2 = Invoke-Child 'powershell.exe' @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $signScript, '-ManifestPath', $manPath, '-SignaturePath', (Join-Path $tmp 'signme3.sig'), '-KeyPath', (Join-Path $root 'VERSION'))
    Check ($outBad2.Code -ne 0) 'sign_release.ps1 refuses any key path inside the repository'

    # make_bootstrap rejects unsupported schemes / invalid commit / leftover placeholders
    $mk = Join-Path $root 'tools\make_bootstrap.ps1'
    $badOut = Invoke-Child 'powershell.exe' @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $mk, '-Version', '1.1.0', '-SourceCommit', ('a' * 40), '-PublicKeyPath', $pubPath, '-KeyId', 'test-key', '-Sources', 'http://example.invalid', '-OutPath', (Join-Path $tmp 'b1.ps1'))
    Check ($badOut.Code -ne 0) 'make_bootstrap.ps1 rejects plain http sources'
    $badOut = Invoke-Child 'powershell.exe' @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $mk, '-Version', '1.1.0', '-SourceCommit', 'short', '-PublicKeyPath', $pubPath, '-KeyId', 'test-key', '-Sources', 'https://example.invalid', '-OutPath', (Join-Path $tmp 'b2.ps1'))
    Check ($badOut.Code -ne 0) 'make_bootstrap.ps1 rejects invalid source commit'
    $goodBoot = Join-Path $tmp 'b3.ps1'
    $okOut = Invoke-Child 'powershell.exe' @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $mk, '-Version', '1.1.0', '-SourceCommit', ('a' * 40), '-PublicKeyPath', $pubPath, '-KeyId', 'test-key', '-Sources', 'https://example.invalid/dist', '-OutPath', $goodBoot)
    Check ($okOut.Code -eq 0 -and (Test-Path -LiteralPath $goodBoot)) 'make_bootstrap.ps1 generates a bootstrap'
    $bootText = [IO.File]::ReadAllText($goodBoot, [Text.Encoding]::UTF8)
    Check ($bootText -notmatch '__W11CAT_[A-Z0-9_]+__') 'generated bootstrap has no unreplaced placeholders'
    Check ($bootText -match [regex]::Escape([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($k1.Public.Trim())))) 'generated bootstrap embeds the public key'
    $tokens = $null; $errs = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($goodBoot, [ref]$tokens, [ref]$errs)
    Check ($null -eq $errs -or $errs.Count -eq 0) 'generated bootstrap parses cleanly'

    Write-Output ("RELEASE_TRUST_TESTS pass=" + $script:pass + " fail=" + $script:fail)
} finally {
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}
if ($script:fail -ne 0) { exit 1 }
exit 0
