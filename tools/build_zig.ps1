param(
    [string]$OutName = 'w11cat',
    [switch]$RecompileMinHook,
    [string]$ZigPath = '',
    [string]$SdkVersion = '',
    [switch]$UpdateDist
)
# 使用 zig(0.15.x) 构建 w11cat.dll 与 w11cat-watch.exe，无需 Visual Studio。
# 两阶段构建：先编译 DLL → 计算 SHA-256 并写入 src/w11cat/watch/expected_dll_hash.h →
# 再编译 watcher（内嵌期望哈希，注入前强制校验）。-UpdateDist 会把产物与
# dist/SHA256SUMS.txt 一并写入 dist/。
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$build = Join-Path $root 'build'
$obj = Join-Path $build 'zobj'
$zlib = Join-Path $build 'zlib'
$mh = Join-Path $root 'third_party\minhook'
$inc = Join-Path $root 'src\w11cat\patches'
New-Item -ItemType Directory -Force -Path $build, $obj, $zlib | Out-Null
. (Join-Path $PSScriptRoot 'security-common.ps1')

if (-not $ZigPath) {
    $cmd = Get-Command zig -ErrorAction SilentlyContinue
    if ($cmd) { $ZigPath = $cmd.Source }
    elseif (Test-Path 'C:\zig\zig.exe') { $ZigPath = 'C:\zig\zig.exe' }
    else { throw 'zig not found: install zig 0.15.x and add it to PATH, or pass -ZigPath' }
}
Write-Output "zig: $ZigPath"

# Single source of truth for the product version (repo root VERSION).
$versionFile = Join-Path $root 'VERSION'
if (-not (Test-Path -LiteralPath $versionFile -PathType Leaf)) { throw 'VERSION file missing' }
$productVersion = ([System.IO.File]::ReadAllText($versionFile, [System.Text.Encoding]::UTF8)).Trim()
if ($productVersion -notmatch '^[0-9]+\.[0-9]+\.[0-9]+$') { throw "VERSION has invalid format: $productVersion" }
$versionHeader = Join-Path $build 'version_gen.h'
$versionHeaderText = @(
    '// Generated from repo root VERSION by tools/build_zig.ps1. Do not edit.'
    '#pragma once'
    ('#define W11CAT_PRODUCT_VERSION L"' + $productVersion + '"')
) -join "`n"
[System.IO.File]::WriteAllText($versionHeader, $versionHeaderText + "`n", (New-Object System.Text.UTF8Encoding($false)))
Write-Output "version: $productVersion"

$kits = 'C:\Program Files (x86)\Windows Kits\10'
if (-not $SdkVersion) {
    $SdkVersion = Get-ChildItem "$kits\Include" -Directory -ErrorAction SilentlyContinue |
        Where-Object { Test-Path (Join-Path $_.FullName 'cppwinrt\winrt\base.h') } |
        Sort-Object Name -Descending | Select-Object -First 1 -ExpandProperty Name
}
if (-not $SdkVersion) { throw "Windows SDK with cppwinrt headers not found under $kits\Include" }
$sdkInc = "$kits\Include\$SdkVersion"
$sdkLib = "$kits\Lib\$SdkVersion\um\x64"
Write-Output "sdk: $SdkVersion"

$env:ZIG_GLOBAL_CACHE_DIR = Join-Path $build 'zig-cache'
$env:ZIG_LOCAL_CACHE_DIR = Join-Path $build 'zig-cache'

# 原生程序在 Windows PowerShell 5.1 下用 2>&1 捕获 stderr 时不能启用 Stop（否则警告会被当成终止错误）
function Invoke-Zig {
    param([string[]]$ZigArgs, [string]$LogPath)
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = @()
    try {
        $out = & $ZigPath @ZigArgs 2>&1 | ForEach-Object { $_.ToString() }
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $old
    }
    if ($LogPath) { $out | Set-Content -LiteralPath $LogPath -Encoding UTF8 }
    return [pscustomobject]@{ ExitCode = $code; Output = $out }
}

if ($RecompileMinHook -or -not (Test-Path (Join-Path $obj 'hook.obj'))) {
    foreach ($f in @('buffer.c', 'hook.c', 'trampoline.c', 'hde\hde32.c', 'hde\hde64.c')) {
        $name = [IO.Path]::GetFileNameWithoutExtension($f)
        $r = Invoke-Zig -ZigArgs @('cc', '-target', 'x86_64-windows-gnu', '-O2', '-fms-extensions', '-DUNICODE', '-D_UNICODE',
            '-I', (Join-Path $mh 'include'), '-I', (Join-Path $mh 'src'),
            '-c', (Join-Path $mh "src\$f"), '-o', (Join-Path $obj "$name.obj")) -LogPath $null
        if ($r.ExitCode -ne 0) { throw "MinHook compile failed: $f`n$($r.Output -join "`n")" }
    }
}

$uuidLib = Join-Path $zlib 'libuuid.a'
if (-not (Test-Path $uuidLib)) {
    $r = Invoke-Zig -ZigArgs @('ar', 'rcs', $uuidLib) -LogPath $null
    if ($r.ExitCode -ne 0) { throw 'failed to create placeholder libuuid.a' }
}

$out = Join-Path $build "$OutName.dll"
$log = Join-Path $build "${OutName}_zig_build.log"
$dllSources = @(
    (Join-Path $root 'src\w11cat\core\log.cpp'),
    (Join-Path $root 'src\w11cat\core\perf.cpp'),
    (Join-Path $root 'src\w11cat\platform\file_utils.cpp'),
    (Join-Path $root 'src\w11cat\platform\winrt_class.cpp'),
    (Join-Path $root 'src\w11cat\model\json.cpp'),
    (Join-Path $root 'src\w11cat\model\app_registry.cpp'),
    (Join-Path $root 'src\w11cat\model\category_model.cpp'),
    (Join-Path $root 'src\w11cat\model\category_tree.cpp'),
    (Join-Path $root 'src\w11cat\model\card_layout.cpp'),
    (Join-Path $root 'src\w11cat\storage\config_store.cpp'),
    (Join-Path $root 'src\w11cat\ui\image_loader.cpp'),
    (Join-Path $root 'src\w11cat\ui\category_card_sync.cpp'),
    (Join-Path $root 'src\w11cat\w11cat.cpp')
)
$args = @(
    'c++', '-target', 'x86_64-windows-gnu', '-std=c++20', '-O2', '-shared',
    '-DUNICODE', '-D_UNICODE', '-fms-extensions',
    '-Wno-nonportable-include-path', '-Wno-ignored-attributes', '-Wno-unknown-attributes',
    '-Wno-unused-parameter', '-Wno-unused-variable', '-Wno-sign-compare', '-Wno-missing-field-initializers',
    '-I', $inc, '-I', (Join-Path $root 'src\w11cat'), '-I', $build, '-I', (Join-Path $mh 'include'), '-I', (Join-Path $sdkInc 'cppwinrt'),
    '-L', $zlib
)
$args += $dllSources
$args += @(
    (Join-Path $obj 'buffer.obj'), (Join-Path $obj 'hde32.obj'), (Join-Path $obj 'hde64.obj'),
    (Join-Path $obj 'hook.obj'), (Join-Path $obj 'trampoline.obj'),
    (Join-Path $sdkLib 'windowsapp.lib'), (Join-Path $sdkLib 'user32.lib'),
    (Join-Path $sdkLib 'windowscodecs.lib'), (Join-Path $sdkLib 'ole32.lib'), (Join-Path $sdkLib 'shell32.lib'),
    '-o', $out
)
$r1 = Invoke-Zig -ZigArgs $args -LogPath $log
$r1.Output | Where-Object { $_ -match 'error' } | Select-Object -First 20 | ForEach-Object { Write-Output $_ }
if ($r1.ExitCode -ne 0 -or -not (Test-Path $out)) { throw "zig build failed (exit=$($r1.ExitCode)), see $log" }
Write-Output ("ZIG_BUILD_OK {0} ({1} bytes)" -f $out, (Get-Item $out).Length)

# 生成 watcher 内嵌的 DLL 期望哈希头文件
$dllHash = Get-FileSha256Hex -Path $out
$hashHeader = Join-Path $root 'src\w11cat\watch\expected_dll_hash.h'
$hashHeaderText = @(
    '// Generated/updated by tools/build_zig.ps1. Watcher embeds the SHA-256 of'
    '// the exact w11cat.dll it is allowed to inject; a mismatch refuses injection.'
    '#pragma once'
    ('#define W11CAT_EXPECTED_DLL_SHA256 L"' + $dllHash + '"')
) -join "`n"
[IO.File]::WriteAllText($hashHeader, $hashHeaderText + "`n", (New-Object System.Text.UTF8Encoding($false)))
Write-Output ("DLL_SHA256 {0}" -f $dllHash)

# ---- 无窗口 watcher（GUI 子系统，登录自启不弹任何窗口）----
$watchSrc = Join-Path $root 'src\w11cat\watch\w11cat_watch.cpp'
if (Test-Path $watchSrc) {
    $watchOut = Join-Path $build 'w11cat-watch.exe'
    $watchLog = Join-Path $build 'watch_build.log'
    $watchArgs = @('c++', '-target', 'x86_64-windows-gnu', '-std=c++20', '-O2', '-municode', '-DUNICODE', '-D_UNICODE',
        '-I', (Join-Path $root 'src\w11cat\watch'),
        $watchSrc, '-o', $watchOut, '-Wl,--subsystem,windows', '-lshell32', '-luser32')
    $r2 = Invoke-Zig -ZigArgs $watchArgs -LogPath $watchLog
    if ($r2.ExitCode -ne 0 -or -not (Test-Path $watchOut)) {
        $r2.Output | Select-Object -First 20 | ForEach-Object { Write-Output $_ }
        throw "watch build failed, see $watchLog"
    }
    Write-Output ("WATCH_BUILD_OK {0} ({1} bytes)" -f $watchOut, (Get-Item $watchOut).Length)
}

if ($UpdateDist) {
    $dist = Join-Path $root 'dist'
    New-Item -ItemType Directory -Force -Path $dist | Out-Null
    Copy-Item -LiteralPath $out -Destination (Join-Path $dist 'w11cat.dll') -Force
    Copy-Item -LiteralPath (Join-Path $build 'w11cat-watch.exe') -Destination (Join-Path $dist 'w11cat-watch.exe') -Force
    $watchHash = Get-FileSha256Hex -Path (Join-Path $dist 'w11cat-watch.exe')
    $sums = @(
        ($dllHash + ' *w11cat.dll')
        ($watchHash + ' *w11cat-watch.exe')
    ) -join "`n"
    [IO.File]::WriteAllText((Join-Path $dist 'SHA256SUMS.txt'), $sums + "`n", (New-Object System.Text.UTF8Encoding($false)))
    Write-Output ("DIST_UPDATED w11cat.dll={0} w11cat-watch.exe={1}" -f $dllHash, $watchHash)
}
