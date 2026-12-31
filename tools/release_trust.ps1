# Shared RSA release-manifest verification helpers (PowerShell 5.1 / .NET Framework 4.x).
# The private signing key never lives in this repository; only the public key XML does.

function ConvertFrom-W11CatRsaPublicKeyXml {
    param([Parameter(Mandatory=$true)][string]$PublicKeyXml)
    if ([string]::IsNullOrWhiteSpace($PublicKeyXml)) { throw 'public key XML is empty' }
    try { [xml]$doc = $PublicKeyXml } catch { throw 'public key XML is not valid XML' }
    $mod = [string]$doc.RSAKeyValue.Modulus
    $exp = [string]$doc.RSAKeyValue.Exponent
    if ([string]::IsNullOrWhiteSpace($mod) -or [string]::IsNullOrWhiteSpace($exp)) {
        throw 'public key XML missing Modulus/Exponent'
    }
    $p = New-Object System.Security.Cryptography.RSAParameters
    $p.Modulus = [Convert]::FromBase64String($mod)
    $p.Exponent = [Convert]::FromBase64String($exp)
    return $p
}

function ConvertFrom-W11CatRsaPrivateKeyXml {
    param([Parameter(Mandatory=$true)][string]$PrivateKeyXml)
    try { [xml]$doc = $PrivateKeyXml } catch { throw 'private key XML is not valid XML' }
    $n = $doc.RSAKeyValue
    if ($null -eq $n -or [string]::IsNullOrWhiteSpace([string]$n.Modulus)) { throw 'private key XML invalid' }
    $p = New-Object System.Security.Cryptography.RSAParameters
    foreach ($pair in @(
        @('Modulus', 'Modulus'), @('Exponent', 'Exponent'), @('D', 'D'), @('P', 'P'), @('Q', 'Q'),
        @('DP', 'DP'), @('DQ', 'DQ'), @('InverseQ', 'InverseQ'))) {
        $val = [string]$n.($pair[0])
        if ([string]::IsNullOrWhiteSpace($val)) { throw ("private key XML missing " + $pair[0]) }
        $p.($pair[1]) = [Convert]::FromBase64String($val)
    }
    return $p
}

function Test-W11CatRsaSignature {
    param(
        [Parameter(Mandatory=$true)][string]$PublicKeyXml,
        [Parameter(Mandatory=$true)][AllowEmptyCollection()][byte[]]$Bytes,
        [Parameter(Mandatory=$true)][AllowEmptyString()][string]$SignatureBase64
    )
    if ([string]::IsNullOrWhiteSpace($SignatureBase64)) { return $false }
    $rsa = $null
    try {
        $p = ConvertFrom-W11CatRsaPublicKeyXml -PublicKeyXml $PublicKeyXml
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

function Test-W11CatManifestSignature {
    param(
        [Parameter(Mandatory=$true)][string]$ManifestPath,
        [Parameter(Mandatory=$true)][string]$SignaturePath,
        [Parameter(Mandatory=$true)][string]$PublicKeyXml
    )
    if (-not (Test-Path -LiteralPath $ManifestPath -PathType Leaf)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'manifest file missing' }
    }
    if (-not (Test-Path -LiteralPath $SignaturePath -PathType Leaf)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'signature file missing' }
    }
    try {
        $bytes = [System.IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $ManifestPath).Path)
        $sigText = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $SignaturePath).Path, [System.Text.Encoding]::ASCII).Trim()
        if (-not (Test-W11CatRsaSignature -PublicKeyXml $PublicKeyXml -Bytes $bytes -SignatureBase64 $sigText)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'manifest signature invalid' }
        }
        return [pscustomobject]@{ Ok = $true; Reason = 'manifest signature valid'; ManifestBytes = $bytes }
    } catch {
        return [pscustomobject]@{ Ok = $false; Reason = ('manifest signature check failed: ' + $_.Exception.Message) }
    }
}

function Get-W11CatManifestProblems {
    param(
        [Parameter(Mandatory=$true)][AllowNull()]$Manifest,
        [Parameter(Mandatory=$true)][string]$ExpectedVersion,
        [Parameter(Mandatory=$true)][string]$ExpectedSourceCommit,
        [string]$ExpectedKeyId = ''
    )
    $problems = New-Object System.Collections.ArrayList
    if ($null -eq $Manifest) { [void]$problems.Add('manifest is null'); return @($problems.ToArray()) }
    if ([string]$Manifest.formatVersion -ne '1') { [void]$problems.Add('manifest formatVersion must be 1') }
    if ([string]$Manifest.product -ne 'w11cat') { [void]$problems.Add('manifest product must be w11cat') }
    if ([string]$Manifest.version -ne $ExpectedVersion) { [void]$problems.Add(('manifest version mismatch: ' + [string]$Manifest.version)) }
    $sc = [string]$Manifest.sourceCommit
    if ($sc -notmatch '^[0-9a-f]{40}$') { [void]$problems.Add(('manifest sourceCommit is not a 40-hex commit: ' + $sc)) }
    elseif ($sc -ne $ExpectedSourceCommit) { [void]$problems.Add(('manifest sourceCommit mismatch: ' + $sc)) }
    if ($ExpectedKeyId -and ([string]$Manifest.keyId -ne $ExpectedKeyId)) {
        [void]$problems.Add(('manifest keyId mismatch: ' + [string]$Manifest.keyId))
    }
    $zipName = 'w11cat-' + $ExpectedVersion + '.zip'
    $art = $Manifest.artifacts
    if ($null -eq $art) {
        [void]$problems.Add('manifest artifacts missing')
    } else {
        $z = $art.zip
        if ($null -eq $z) { [void]$problems.Add('manifest artifacts.zip missing') }
        else {
            if ([string]$z.name -ne $zipName) { [void]$problems.Add(('manifest zip name mismatch: ' + [string]$z.name)) }
            if (([string]$z.sha256) -notmatch '^[0-9a-f]{64}$') { [void]$problems.Add('manifest zip sha256 invalid') }
            if ([int64]$z.size -le 0) { [void]$problems.Add('manifest zip size invalid') }
        }
        foreach ($bin in @('w11cat.dll', 'w11cat-watch.exe')) {
            $b = $art.$bin
            if ($null -eq $b) { [void]$problems.Add(('manifest artifact missing: ' + $bin)) }
            else {
                if (([string]$b.sha256) -notmatch '^[0-9a-f]{64}$') { [void]$problems.Add(('manifest ' + $bin + ' sha256 invalid')) }
                if ([int64]$b.size -le 0) { [void]$problems.Add(('manifest ' + $bin + ' size invalid')) }
            }
        }
    }
    return @($problems.ToArray())
}

function Test-W11CatZipEntryNameSafe {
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
