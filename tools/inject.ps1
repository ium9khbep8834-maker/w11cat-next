param(
    [string]$ProcessName = "StartMenuExperienceHost",
    [string]$DllPath = "",
    [string]$ExpectedSha256 = "",
    [switch]$DevUnsafe
)
# Inject w11cat.dll into an already running target process.
# Security: verifies local path policy, SHA-256 against release manifest,
# holds the DLL open with FILE_SHARE_READ during injection, uses minimal
# process rights, checks wait result / GetExitCodeThread / WriteProcessMemory,
# verifies the module actually loaded, and never frees remote memory while the
# remote thread may still be running.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'security-common.ps1')

$root = Split-Path -Parent $PSScriptRoot
if (-not $DllPath) { $DllPath = Join-Path $root 'dist\w11cat.dll' }
$DllPath = Resolve-SafeLocalPath -Path $DllPath -MustExist
if (-not $DllPath) { throw "DLL not found or unsafe path" }

$allowedRoots = @(
    ([System.IO.Path]::GetFullPath($root).TrimEnd('\') + '\'),
    ([System.IO.Path]::GetFullPath((Join-Path $env:LOCALAPPDATA 'w11cat')).TrimEnd('\') + '\')
)
$allowed = $false
foreach ($r in $allowedRoots) { if ($DllPath.StartsWith($r, [System.StringComparison]::OrdinalIgnoreCase)) { $allowed = $true } }
if (-not $allowed) {
    if (-not $DevUnsafe) { throw "Refusing DLL outside expected install/source directories: $DllPath (use -DevUnsafe only for local development)" }
    Write-Warning "DEV MODE: custom DLL path accepted: $DllPath"
}

if (-not $ExpectedSha256) { $ExpectedSha256 = Resolve-DllExpectedHash -DllPath $DllPath -RepoRoot $root }
if (-not $ExpectedSha256 -or $ExpectedSha256 -notmatch '^[0-9a-fA-F]{64}$') {
    throw "Missing trusted expected SHA-256 for $DllPath (manifest dist\SHA256SUMS.txt not found or invalid)"
}
$ExpectedSha256 = $ExpectedSha256.ToLowerInvariant()
Write-Output ("DLL: " + $DllPath)
Write-Output ("Expected SHA-256: " + $ExpectedSha256)

Initialize-W11InjectorType

$procs = @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue)
if ($procs.Count -eq 0) { Write-Output "process not found: $ProcessName"; exit 1 }
$failed = 0
foreach ($p in $procs) {
    $res = [W11CatInjector]::InjectVerified([uint32]$p.Id, $DllPath, $ExpectedSha256)
    Write-Output ("PID=" + $p.Id + " " + $res)
    if (-not $res.StartsWith('OK')) { $failed++ }
}
if ($failed -gt 0) { exit 1 }
exit 0
