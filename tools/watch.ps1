param(
    [string]$DllPath = "",
    [int]$IntervalMs = 300,
    [int]$MaxSeconds = 0,
    [switch]$DevUnsafe
)
# Resident follower injector (PowerShell fallback). Polls StartMenuExperienceHost
# and injects the verified DLL through security-common.ps1.
$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot 'security-common.ps1')

$root = Split-Path -Parent $PSScriptRoot
if (-not $DllPath) {
    $DllPath = Join-Path $root 'dist\w11cat.dll'
    if (-not (Test-Path -LiteralPath $DllPath)) { $DllPath = Join-Path $PSScriptRoot 'w11cat.dll' }
}
$DllPath = Resolve-SafeLocalPath -Path $DllPath -MustExist
if (-not $DllPath) { throw "DLL not found or unsafe path" }

$allowed = $false
$ownCopy = Join-Path $PSScriptRoot 'w11cat.dll'
if ($DllPath -ieq [System.IO.Path]::GetFullPath($ownCopy)) { $allowed = $true }
$repoDist = [System.IO.Path]::GetFullPath((Join-Path $root 'dist')).TrimEnd('\') + '\'
if ($DllPath.StartsWith($repoDist, [System.StringComparison]::OrdinalIgnoreCase)) { $allowed = $true }
if (-not $allowed) {
    if (-not $DevUnsafe) { throw "Refusing DLL outside expected install/source directories: $DllPath" }
    Write-Warning "DEV MODE: custom DLL path accepted: $DllPath"
}

$expected = Resolve-DllExpectedHash -DllPath $DllPath -RepoRoot $root
if (-not $expected -or $expected -notmatch '^[0-9a-fA-F]{64}$') {
    throw "Missing trusted expected SHA-256 for $DllPath (SHA256SUMS.txt not found or invalid)"
}
$expected = $expected.ToLowerInvariant()

Initialize-W11InjectorType

$logDir = Join-Path $PSScriptRoot 'logs'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$logFile = Join-Path $logDir 'watch.log'
function WLog([string]$msg) {
    try { Add-Content -LiteralPath $logFile -Encoding UTF8 -Value ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss.fff'), $msg) } catch {}
}
WLog ("watcher start pid=$PID dll=$DllPath expectedSha256=$expected")

$done = @{}
$start = Get-Date
$loop = 0
$failCount = 0
while ($true) {
    if ($MaxSeconds -gt 0 -and ((Get-Date) - $start).TotalSeconds -gt $MaxSeconds) { break }
    $loop++
    [void][W11CatInjector]::CleanupPending()
    $live = @{}
    foreach ($p in @(Get-Process StartMenuExperienceHost -ErrorAction SilentlyContinue)) {
        $id = [int]$p.Id
        $live[$id] = $true
        $needInject = -not $done.ContainsKey($id)
        if (-not $needInject -and ($loop % 10) -eq 0) {
            try { $needInject = -not [bool]($p.Modules | Where-Object { $_.ModuleName -eq 'w11cat.dll' }) } catch { $needInject = $false }
        }
        if (-not $needInject) { continue }
        $r = [W11CatInjector]::InjectVerified([uint32]$id, $DllPath, $expected)
        if ($r -like 'OK*') {
            $done[$id] = $true
            $failCount = 0
            WLog ("injected pid=" + $id + " " + $r)
        } else {
            $failCount++
            if ($failCount -le 3 -or ($failCount % 100) -eq 0) { WLog ("inject FAILED pid=" + $id + " " + $r + " (try " + $failCount + ")") }
        }
    }
    foreach ($k in @($done.Keys)) { if (-not $live.ContainsKey($k)) { $done.Remove($k) } }
    Start-Sleep -Milliseconds $IntervalMs
}
