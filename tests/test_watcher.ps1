# Watcher integrity/path verification tests (uses real built dist binaries).
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$watchSrc = Join-Path $root 'dist\w11cat-watch.exe'
$dllSrc = Join-Path $root 'dist\w11cat.dll'
$sums = Join-Path $root 'dist\SHA256SUMS.txt'
foreach ($p in @($watchSrc, $dllSrc, $sums)) { if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { throw "missing dist file: $p (run tools/build_zig.ps1 -UpdateDist)" } }
. (Join-Path $root 'tools\security-common.ps1')
$expDll = Get-ExpectedHashFromSums -SumsPath $sums -FileName 'w11cat.dll'
$actualDll = Get-FileSha256Hex -Path $dllSrc
if ($actualDll -ne $expDll) { throw 'dist/w11cat.dll does not match dist/SHA256SUMS.txt' }

$script:pass = 0; $script:fail = 0
function Check([bool]$cond, [string]$name) {
    if ($cond) { $script:pass++; Write-Output ("PASS: " + $name) } else { $script:fail++; Write-Output ("FAIL: " + $name) }
}
function RunWatcher([string]$exe, [string[]]$argsList) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.Arguments = (($argsList | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    [void]$p.Start()
    if (-not $p.WaitForExit(15000)) { try { $p.Kill() } catch {}; return -999 }
    return $p.ExitCode
}

$tmp = New-SecureTempDir -Prefix 'w11cat_watchtest'
try {
    $w = Join-Path $tmp 'w11cat-watch.exe'
    $d = Join-Path $tmp 'w11cat.dll'
    Copy-Item -LiteralPath $watchSrc -Destination $w -Force
    Copy-Item -LiteralPath $dllSrc -Destination $d -Force
    Check ((RunWatcher $w @('--verify-only')) -eq 0) 'watcher accepts verified DLL in own directory'
    Check ((RunWatcher $w @('--verify-only', '--dll', 'C:\Windows\System32\kernel32.dll')) -eq 2) 'watcher rejects DLL outside own directory'
    $bytes = [IO.File]::ReadAllBytes($d)
    $bytes[128] = $bytes[128] -bxor 0xFF
    [IO.File]::WriteAllBytes($d, $bytes)
    Check ((RunWatcher $w @('--verify-only')) -eq 2) 'watcher rejects tampered DLL (SHA-256 mismatch)'
    $otherDir = Join-Path $tmp 'other'
    New-Item -ItemType Directory -Force -Path $otherDir | Out-Null
    Copy-Item -LiteralPath $dllSrc -Destination (Join-Path $otherDir 'w11cat.dll') -Force
    Check ((RunWatcher $w @('--verify-only', '--dll', (Join-Path $otherDir 'w11cat.dll'))) -eq 2) 'watcher rejects same-name DLL from wrong path'
} finally {
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}
Write-Output ("WATCHER_TESTS pass=" + $script:pass + " fail=" + $script:fail)
if ($script:fail -ne 0) { exit 1 }
exit 0
