param(
    [string]$ZigPath = '',
    [string]$SdkVersion = ''
)
# Runs the offline security/unit test suite. Requires zig 0.15.x + Windows SDK and
# a fresh build (run tools/build_zig.ps1 first; CI runs it before this script).
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$outDir = Join-Path $root 'build\tests'
New-Item -ItemType Directory -Force -Path $outDir | Out-Null

if (-not $ZigPath) {
    $cmd = Get-Command zig -ErrorAction SilentlyContinue
    if ($cmd) { $ZigPath = $cmd.Source }
    elseif (Test-Path 'C:\zig\zig.exe') { $ZigPath = 'C:\zig\zig.exe' }
    else { throw 'zig not found' }
}
$env:ZIG_GLOBAL_CACHE_DIR = Join-Path $root 'build\zig-cache'
$env:ZIG_LOCAL_CACHE_DIR = Join-Path $root 'build\zig-cache'

function Invoke-Zig {
    param([string[]]$ZigArgs)
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $ZigPath @ZigArgs 2>&1 | ForEach-Object { $_.ToString() }
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $old }
    if ($code -ne 0) { Write-Output ($out -join "`n"); throw "zig failed exit=$code" }
}

Write-Output '== compile unit_tests =='
$unitExe = Join-Path $outDir 'unit_tests.exe'
$srcRoot = Join-Path $root 'src\w11cat'
Invoke-Zig -ZigArgs @('c++', '-target', 'x86_64-windows-gnu', '-std=c++20', '-O2', '-I', $srcRoot,
    (Join-Path $root 'tests\unit_tests.cpp'),
    (Join-Path $srcRoot 'core\log.cpp'), (Join-Path $srcRoot 'platform\file_utils.cpp'),
    (Join-Path $srcRoot 'model\json.cpp'),     (Join-Path $srcRoot 'model\app_registry.cpp'),
    (Join-Path $srcRoot 'model\category_model.cpp'), (Join-Path $srcRoot 'model\category_tree.cpp'),
    (Join-Path $srcRoot 'model\card_layout.cpp'), (Join-Path $srcRoot 'storage\config_store.cpp'),
    '-o', $unitExe)
& $unitExe
if ($LASTEXITCODE -ne 0) { throw 'unit_tests failed' }

Write-Output '== test_security.ps1 =='
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'test_security.ps1')
if ($LASTEXITCODE -ne 0) { throw 'test_security failed' }

Write-Output '== test_release_trust.ps1 =='
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'test_release_trust.ps1')
if ($LASTEXITCODE -ne 0) { throw 'test_release_trust failed' }

Write-Output '== test_watcher.ps1 =='
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'test_watcher.ps1')
if ($LASTEXITCODE -ne 0) { throw 'test_watcher failed' }

Write-Output '== test_bootstrap.ps1 =='
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'test_bootstrap.ps1')
if ($LASTEXITCODE -ne 0) { throw 'test_bootstrap failed' }

Write-Output '== test_install.ps1 =='
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'test_install.ps1')
if ($LASTEXITCODE -ne 0) { throw 'test_install failed' }

Write-Output '== compile + run lifecycle_test =='
$dll = Join-Path $root 'build\w11cat.dll'
if (-not (Test-Path -LiteralPath $dll -PathType Leaf)) { throw "missing build\w11cat.dll (run tools/build_zig.ps1 first)" }
$lifeExe = Join-Path $outDir 'lifecycle_test.exe'
Invoke-Zig -ZigArgs @('c++', '-target', 'x86_64-windows-gnu', '-std=c++20', '-O2', '-municode',
    (Join-Path $root 'tests\lifecycle_test.cpp'), '-o', $lifeExe)
& $lifeExe $dll
if ($LASTEXITCODE -ne 0) { throw 'lifecycle_test failed' }

Write-Output 'ALL_TESTS_PASSED'
exit 0
