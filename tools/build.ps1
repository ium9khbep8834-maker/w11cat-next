param(
    [Parameter(Mandatory=$true)][string]$OutName,
    [Parameter(Mandatory=$true)][string[]]$Sources,
    [string]$ExtraArgs = "",
    [string]$MsvcDir = "",
    [string]$SdkVersion = "10.0.22621.0",
    [switch]$Exe
)
# Optional MSVC build helper (legacy alternative to tools/build_zig.ps1).
# Requires Visual Studio Build Tools (cl.exe). Point -MsvcDir at the MSVC
# toolset directory (e.g. <VS>\VC\Tools\MSVC\14.44.35207) or set W11CAT_MSVC_DIR.
# Build output goes to <repo>\build.
$ErrorActionPreference = 'Stop'
if (-not $MsvcDir) { $MsvcDir = $env:W11CAT_MSVC_DIR }
if (-not $MsvcDir -or -not (Test-Path -LiteralPath $MsvcDir -PathType Container)) {
    throw 'MSVC toolset not found: pass -MsvcDir <...\VC\Tools\MSVC\<version>> or set W11CAT_MSVC_DIR (preferred build: tools/build_zig.ps1)'
}
$root = Split-Path -Parent $PSScriptRoot
$outDir = Join-Path $root 'build'
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
$msvc = $MsvcDir
$sdkInc = "C:\Program Files (x86)\Windows Kits\10\Include\$SdkVersion"
$sdkLib = "C:\Program Files (x86)\Windows Kits\10\Lib\$SdkVersion"
if (-not (Test-Path -LiteralPath (Join-Path $sdkInc 'cppwinrt\winrt\base.h'))) {
    throw "Windows SDK $SdkVersion with cppwinrt headers not found under $sdkInc"
}
$env:INCLUDE = "$msvc\include;$sdkInc\ucrt;$sdkInc\shared;$sdkInc\um;$sdkInc\winrt;$sdkInc\cppwinrt"
$env:LIB = "$msvc\lib\x64;$sdkLib\ucrt\x64;$sdkLib\um\x64"
$env:PATH = "$msvc\bin\Hostx64\x64;$env:PATH"
$outPath = Join-Path $outDir ($OutName + $(if ($Exe) { '.exe' } else { '.dll' }))
$clArgs = @('/nologo', '/std:c++20', '/EHsc', '/O2', '/DUNICODE', '/D_UNICODE', '/utf-8', '/W3', '/wd4100', '/wd4244', '/wd4267', '/wd4996', "/Fo$outDir\\", "/Fe$outPath")
if ($Exe) { $clArgs += '/MT' } else { $clArgs += @('/LD', '/MT') }
if ($ExtraArgs) { $clArgs += ($ExtraArgs -split '\s+') }
$clArgs += $Sources
$clArgs += @('/link', "/OUT:$outPath")
$fullLog = Join-Path $outDir ($OutName + '_build.log')
& cl.exe @clArgs 2>&1 | ForEach-Object { $_ } | Set-Content -Path $fullLog -Encoding UTF8
Get-Content -Path $fullLog -Encoding UTF8 | Select-Object -Last 25
if ($LASTEXITCODE -ne 0) { Write-Output "BUILD_FAILED exit=$LASTEXITCODE"; exit 1 }
Write-Output "BUILD_OK $outPath ($((Get-Item $outPath).Length) bytes)"
