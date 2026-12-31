param(
    [string]$DllPath = "",
    [switch]$RestartHost
)
# Local dev helper: restart the PowerShell follower watcher for this repo.
# Host restart is opt-in (-RestartHost) and only stops StartMenuExperienceHost
# processes that actually loaded w11cat.dll; it never kills unrelated processes.
$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot 'security-common.ps1')
$root = Split-Path -Parent $PSScriptRoot
if (-not $DllPath) { $DllPath = Join-Path $root 'dist\w11cat.dll' }
$DllPath = Resolve-SafeLocalPath -Path $DllPath -MustExist
if (-not $DllPath) { throw "DLL not found or unsafe path" }
$expected = Resolve-DllExpectedHash -DllPath $DllPath -RepoRoot $root
if (-not $expected) { throw "Missing dist\SHA256SUMS.txt expected hash" }
Assert-FileSha256 -Path $DllPath -ExpectedSha256 $expected | Out-Null

$watchCmd = Join-Path $PSScriptRoot 'watch.ps1'
Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -and ($_.CommandLine.IndexOf($watchCmd, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

if ($RestartHost) {
    foreach ($p in @(Get-Process StartMenuExperienceHost -ErrorAction SilentlyContinue)) {
        try {
            $has = [bool]($p.Modules | Where-Object { $_.ModuleName -eq 'w11cat.dll' })
            if ($has) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
        } catch {}
    }
    Start-Sleep -Milliseconds 900
}

$watchLog = Join-Path $root 'build\watch.log'
Remove-Item -LiteralPath $watchLog -ErrorAction SilentlyContinue
Start-Process powershell -WindowStyle Hidden -ArgumentList @(
    '-NoProfile', '-ExecutionPolicy', 'Bypass',
    '-File', $watchCmd,
    '-DllPath', $DllPath
)
Start-Sleep -Seconds 2
& (Join-Path $PSScriptRoot 'ui.ps1') win | Out-Null
Start-Sleep -Seconds 2
if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'logs\watch.log')) {
    Get-Content (Join-Path $PSScriptRoot 'logs\watch.log') -Encoding UTF8 -Tail 10
}
Write-Output 'cycle done'
