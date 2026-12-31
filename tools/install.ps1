param(
    [string]$InstallDir = "",
    [string]$DllSource = "",
    [string]$LogDir = "",
    [switch]$NoLog,
    [switch]$Interactive,
    [switch]$AllowDowngrade,
    [string]$PackageSource = ""
)
# ============================================================
#  w11cat 一键部署（安全加固版）
#  · 默认全自动：程序装到 %LOCALAPPDATA%\w11cat，日志默认开启，
#    注册登录自启计划任务并立即注入当前开始菜单 —— 不需要任何交互
#  · 校验来源：release/release.json + dist/SHA256SUMS.txt（DLL/watcher 全量 SHA-256）
#  · 安装目录 ACL 检查/收紧、事务性文件替换（失败回滚）、计划任务所有权检查
# ============================================================
$ErrorActionPreference = 'Stop'
try { $Host.UI.RawUI.WindowTitle = 'w11cat 安装程序' } catch {}
. (Join-Path $PSScriptRoot 'security-common.ps1')

$Unattended = -not $Interactive
$C_TITLE = 'Cyan'; $C_OK = 'Green'; $C_WARN = 'Yellow'; $C_ERR = 'Red'; $C_DIM = 'DarkGray'
function Line([string]$t = '', [string]$c = 'Gray') { Write-Host $t -ForegroundColor $c }
function Rule([string]$c = 'DarkCyan') { Line ('─' * 66) $c }
function Step([int]$n, [string]$t) { Write-Host ''; Write-Host ("  [{0}] {1}" -f $n, $t) -ForegroundColor $C_TITLE }
function Ok([string]$t) { Write-Host ("      ✓ " + $t) -ForegroundColor $C_OK }
function Warn([string]$t) { Write-Host ("      ! " + $t) -ForegroundColor $C_WARN }
function Fail([string]$t) { Write-Host ("      ✗ " + $t) -ForegroundColor $C_ERR }

$repo = Split-Path -Parent $PSScriptRoot
if (-not $DllSource) { $DllSource = Join-Path $repo 'dist\w11cat.dll' }
$watchSource = Join-Path $repo 'dist\w11cat-watch.exe'
$sumsSource = Join-Path $repo 'dist\SHA256SUMS.txt'
$releaseJsonPath = Join-Path $repo 'release\release.json'
$versionFile = Join-Path $repo 'VERSION'
if (-not (Test-Path -LiteralPath $versionFile -PathType Leaf)) { Fail ('安装包缺少 VERSION 文件：' + $versionFile); exit 1 }
$version = ([System.IO.File]::ReadAllText($versionFile, [System.Text.Encoding]::UTF8)).Trim()
if ($version -notmatch '^[0-9]+\.[0-9]+\.[0-9]+$') { Fail ('VERSION 文件格式非法：' + $version); exit 1 }
$sourceCommit = ''
if (-not $InstallDir) { $InstallDir = Join-Path $env:LOCALAPPDATA 'w11cat' }
$installLogDir = ''

try { Clear-Host } catch {}
Line ''; Line '  ╔══════════════════════════════════════════════════════════════╗' 'Cyan'
Line '  ║            w11cat · 开始菜单分类管理  安装程序               ║' 'Cyan'
Line '  ║      原生分类卡片保留 · 右键改名/换图标/增删应用/自定义分类  ║' 'DarkCyan'
Line '  ╚══════════════════════════════════════════════════════════════╝' 'Cyan'
Line ('        版本 ' + $version + '   ·   ' + (Get-Date -Format 'yyyy-MM-dd HH:mm') + '   ·   ' + $(if ($Unattended) { '全自动安装' } else { '交互安装' })) $C_DIM
if ($PackageSource) { Line ('        下载源 ' + $PackageSource) $C_DIM } else { Line '        安装包：本地目录' $C_DIM }

try {
    # ---------- 1. 来源完整性 / 签名策略 / 环境检查 ----------
    Step 1 '检查安装来源与系统环境'
    if (-not (Test-Path -LiteralPath $DllSource -PathType Leaf)) { throw "找不到 DLL：$DllSource" }
    if (-not (Test-Path -LiteralPath $watchSource -PathType Leaf)) { throw "找不到 watcher：$watchSource" }
    if (-not (Test-Path -LiteralPath $sumsSource -PathType Leaf)) { throw "缺少发布哈希清单：$sumsSource（拒绝无清单安装）" }
    if (-not (Test-Path -LiteralPath $releaseJsonPath -PathType Leaf)) { throw "缺少发布元数据：$releaseJsonPath（拒绝无可追溯来源安装）" }

    $release = [System.IO.File]::ReadAllText($releaseJsonPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    if ([string]$release.product -ne 'w11cat') { throw 'release.json product mismatch' }
    if ([string]$release.version -ne $version) { throw ("release.json version mismatch: " + [string]$release.version) }
    $sourceCommit = [string]$release.sourceCommit
    if ($sourceCommit -notmatch '^[0-9a-f]{40}$') { throw ('release.json sourceCommit 非法（需要 40 位提交哈希）：' + $sourceCommit) }
    $expectedDll = Get-ExpectedHashFromSums -SumsPath $sumsSource -FileName 'w11cat.dll'
    $expectedWatch = Get-ExpectedHashFromSums -SumsPath $sumsSource -FileName 'w11cat-watch.exe'
    if (-not $expectedDll -or -not $expectedWatch) { throw 'SHA256SUMS.txt 缺少 w11cat.dll 或 w11cat-watch.exe 的哈希' }
    $actualDll = Assert-FileSha256 -Path $DllSource -ExpectedSha256 $expectedDll -Label 'w11cat.dll'
    $actualWatch = Assert-FileSha256 -Path $watchSource -ExpectedSha256 $expectedWatch -Label 'w11cat-watch.exe'
    Ok ("DLL SHA-256 校验通过：" + $actualDll)
    Ok ("Watcher SHA-256 校验通过：" + $actualWatch)
    Ok ("发布元数据：v" + $version + "  sourceCommit=" + $sourceCommit)

    $sigPolicy = $release.signature
    $sigInfo = Get-AuthenticodeInfo -Path $DllSource
    $sigCheck = Test-SignaturePolicy -Signature $sigInfo -Required ([bool]$sigPolicy.required) -ExpectedSubject ([string]$sigPolicy.publisherSubject) -ExpectedThumbprint ([string]$sigPolicy.publisherThumbprint)
    if (-not $sigCheck.Ok) { throw ("发布签名校验失败：" + $sigCheck.Reason) }
    if ($sigInfo.IsSigned) {
        Ok ("Authenticode 签名：Valid/PolicyOK signer=" + $sigInfo.SignerSubject)
    } else {
        Warn '签名状态：未签名（unsigned release，未配置受信任代码签名证书；完整性由发布清单 SHA-256 保证）'
    }

    $os = Get-CimInstance Win32_OperatingSystem
    $build = [int](Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').CurrentBuildNumber
    Line ("      · 系统：" + $os.Caption + "  Build " + $build) $C_DIM
    if ($build -lt 22000) { throw '仅支持 Windows 11（Build 22000 及以上）' }
    $smDll = Get-ChildItem 'C:\Windows\SystemApps\MicrosoftWindows.Client.Core_*\StartMenu.dll' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($smDll) {
        $ver = (Get-Item $smDll.FullName).VersionInfo.FileVersion
        Line ("      · StartMenu.dll 版本：" + $ver) $C_DIM
        if ($ver -notlike '2610.*') { Warn '该项目仅在 2610.22004.400.0 上验证；版本不符时 Hook 会自动跳过，不会崩溃' }
    } else { Warn '未找到 StartMenu.dll，注入可能无效' }

    # ---------- 2. 安装目录与 ACL ----------
    Step 2 '安装目录与访问权限'
    if (-not $Unattended) {
        Line ("      默认：" + $InstallDir) 'White'
        $ans = Read-Host '      回车使用默认目录，或输入其它绝对路径'
        if ($ans.Trim()) { $InstallDir = $ans.Trim().Trim('"') }
    }
    $resolvedInstallDir = Resolve-SafeLocalPath -Path $InstallDir
    if (-not $resolvedInstallDir) { throw ("安装目录必须是本机绝对路径且不含 .. 等非法片段：" + $InstallDir) }
    $InstallDir = $resolvedInstallDir
    $existingMarker = $null
    $installTransition = $null
    if (Test-Path -LiteralPath $InstallDir) {
        if (-not (Test-Path -LiteralPath $InstallDir -PathType Container)) { throw "安装目录路径已被文件占用：$InstallDir" }
        $existingMarker = Read-InstallMarker -InstallDir $InstallDir
        if ($null -ne $existingMarker) {
            if (-not (Test-InstallDirOwned -InstallDir $InstallDir)) { throw "安装目录的 install.json 校验不通过，拒绝覆盖：$InstallDir" }
        } else {
            $existingItems = @(Get-ChildItem -LiteralPath $InstallDir -Force -ErrorAction SilentlyContinue)
            if ($existingItems.Count -gt 0) {
                $isLegacy = (Test-Path -LiteralPath (Join-Path $InstallDir 'w11cat.dll')) -and (Test-Path -LiteralPath (Join-Path $InstallDir 'w11cat-watch.exe'))
                # 目录可能残留自上一次 w11cat 安装（logs / 事务目录）；只认可属于 w11cat 的残留，绝不触碰未知文件
                $onlyOwnResidue = $true
                foreach ($it in $existingItems) {
                    $okItem = $false
                    if ($it.PSIsContainer) {
                        if ($it.Name -eq 'logs' -or $it.Name -eq '.txn') { $okItem = $true }
                        elseif ($it.Name -like '.backup-*' -or $it.Name -like '.stage-*') { $okItem = (Test-W11CatOwnedResidueDir -Dir $it.FullName -InstallDir $InstallDir) }
                    }
                    if (-not $okItem) { $onlyOwnResidue = $false; break }
                }
                if (-not ($isLegacy -or $onlyOwnResidue)) { throw "目标目录非空且不是 w11cat 安装目录，拒绝覆盖：$InstallDir" }
            }
        }
    } else {
        New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
    }
    if ($null -ne $existingMarker) {
        $installedVersion = [string]$existingMarker.version
        $installTransition = Get-W11CatInstallTransition -InstalledVersion $installedVersion -TargetVersion $version
        if ($installTransition.Kind -eq 'Downgrade' -and -not $AllowDowngrade) {
            throw ("检测到已安装更高版本 v" + $installedVersion + "，当前安装包为 v" + $version + "；默认阻止降级。如确需降级请显式加 -AllowDowngrade（风险自担，用户配置会保留）。")
        }
        if ($installTransition.Kind -eq 'Downgrade' -and $AllowDowngrade) {
            Warn ("已显式允许降级：v" + $installedVersion + " -> v" + $version)
        } elseif ($installTransition.Kind -eq 'Upgrade') {
            Ok ("检测到旧版本 v" + $installedVersion + "，将升级到 v" + $version + "（用户配置保留）")
        } elseif ($installTransition.Kind -eq 'Reinstall') {
            Ok ("检测到同版本 v" + $version + "，执行同版本重装（保留用户配置）")
        } else {
            Line ("      · 既有安装版本不可比较（'" + $installedVersion + "'），按升级流程继续") $C_DIM
        }
        Write-InstallLog -Dir (Join-Path $InstallDir 'logs') -Message ("existing install version=" + $installedVersion + " target=" + $version + " transition=" + $installTransition.Kind)
    }
    $aclResult = Protect-InstallDirectory -Path $InstallDir
    if ($aclResult.Changed) { Ok '安装目录存在宽泛写入权限，已收紧为当前用户/SYSTEM/Administrators' }
    else { Ok '安装目录 ACL 检查通过（无其他用户可写权限）' }
    $installLogDir = Join-Path $InstallDir 'logs'
    Write-InstallLog -Dir $installLogDir -Message ("install start version=" + $version + " commit=" + $sourceCommit + " target=" + $InstallDir + " source=" + $(if ($PackageSource) { $PackageSource } else { 'local-package' }))

    # ---------- 3. 计划任务所有权预检查 ----------
    Step 3 '检查已有计划任务'
    $taskName = 'w11cat'
    $existingTask = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    if ($existingTask) {
        if (-not (Test-W11CatTaskOwned -Task $existingTask)) {
            throw "已存在同名计划任务 '$taskName'，但它不是 w11cat 创建的；为安全起见拒绝删除/覆盖"
        }
        Ok '检测到既有 w11cat 计划任务（属于 w11cat，可安全更新）'
    } else {
        Line '      · 未发现同名计划任务' $C_DIM
    }

    # ---------- 4. 日志设置 ----------
    Step 4 '日志设置'
    $logEnabled = -not $NoLog
    if (-not $Unattended -and -not $NoLog) {
        Line '      是否开启运行日志？（便于排查问题，只写很小的文本文件）' 'White'
        Line '        [1] 开启（推荐，默认）      [2] 不开启' $C_DIM
        $sel = Read-Host '      直接回车 = 开启'
        if ($sel.Trim() -eq '2') { $logEnabled = $false }
    }
    $finalLogDir = $installLogDir
    if ($logEnabled) {
        if (-not $LogDir) { $LogDir = Join-Path $InstallDir 'logs' }
        if (-not $Unattended) {
            Line ("      日志目录（回车使用默认：" + $LogDir + "）") 'White'
            $ans = Read-Host '      日志目录'
            if ($ans.Trim()) { $LogDir = $ans.Trim().Trim('"') }
        }
        $resolvedLogDir = Resolve-SafeLocalPath -Path $LogDir
        if (-not $resolvedLogDir) { throw ("日志目录必须是本机绝对路径且合法：" + $LogDir) }
        $finalLogDir = $resolvedLogDir
        New-Item -ItemType Directory -Force -Path $finalLogDir | Out-Null
        Ok ("日志已开启：" + (Join-Path $finalLogDir 'w11cat.log'))
        Line ("      · 超过 4MB 自动轮转为 w11cat.log.old") $C_DIM
    } else {
        Ok '日志已关闭（不产生任何日志文件）'
    }

    # ---------- 5. 部署文件（事务性替换） ----------
    Step 5 '部署文件（事务性替换，失败自动回滚）'
    # 5a. 只结束经身份确认属于本安装的 watcher（路径 / 本目录 watch.state + 进程启动时间）；
    #     无法确认归属的同名进程一律保留并记录，不再按进程名推断。
    $wGate = Invoke-W11CatPreDeployWatcherStop -InstallDir $InstallDir
    $wStop = $wGate.Stop
    foreach ($s in @($wStop.Stopped)) {
        Ok ("已结束本安装的 watcher 进程（pid=" + $s.Pid + "，依据 " + $s.Evidence + "）")
        Write-InstallLog -Dir $installLogDir -Message ("stopped watcher pid=" + $s.Pid + " evidence=" + $s.Evidence)
    }
    foreach ($f in @($wStop.Failed)) { Warn ("结束 watcher 失败：" + $f); Write-InstallLog -Dir $installLogDir -Message ("stop watcher failed: " + $f) }
    if (-not $wGate.Ok) {
        # 本安装的 watcher 未能确认退出（结束失败/超时仍存活/进程查询失败）：停止文件部署，
        # 避免在旧注入器仍运行时替换其文件。
        $msg = "无法确认本安装的 watcher 已退出，已停止文件部署（不会在旧注入器仍运行时替换文件）：" + (@($wGate.Blocking) -join '；')
        Write-InstallLog -Dir $installLogDir -Message ("install ABORTED: watcher stop not confirmed: " + (@($wGate.Blocking) -join ' | '))
        throw $msg
    }
    foreach ($u in @($wStop.Unknown)) {
        Warn ("发现无法确认归属的 w11cat-watch 进程（pid=" + $u.Pid + "），已保留不结束")
        Write-InstallLog -Dir $installLogDir -Message ("kept unconfirmed w11cat-watch pid=" + $u.Pid + " reason=" + $u.Reason)
    }
    # 旧版 watch.ps1 由 PowerShell 拉起：按完整命令行里本安装 watch.ps1 路径确认归属；
    # 结束前复核 PID+创建时间避免 PID 复用误杀，停止请求失败不计数，停止后轮询确认退出；
    # 枚举/复核/退出确认失败或超时仍存活时在文件部署前中止安装。
    $lGate = Invoke-W11CatPreDeployLegacyWatcherStop -InstallDir $InstallDir
    $lStop = $lGate.Stop
    foreach ($s in @($lStop.Stopped)) {
        Ok ("已结束旧版 PowerShell watcher 进程（pid=" + $s.Pid + "，依据 " + $s.Evidence + "）")
        Write-InstallLog -Dir $installLogDir -Message ("stopped legacy watcher pid=" + $s.Pid + " evidence=" + $s.Evidence)
    }
    foreach ($sk in @($lStop.Skipped)) {
        Write-InstallLog -Dir $installLogDir -Message ("legacy watcher skipped pid=" + $sk.Pid + " reason=" + $sk.Reason)
    }
    foreach ($f in @($lStop.Failed)) { Warn ("结束旧版 PowerShell watcher 失败：" + $f); Write-InstallLog -Dir $installLogDir -Message ("stop legacy watcher failed: " + $f) }
    if (-not $lGate.Ok) {
        $lMsg = "无法确认旧版 PowerShell watcher 已退出，已停止文件部署：" + (@($lGate.Blocking) -join '；')
        Write-InstallLog -Dir $installLogDir -Message ("install ABORTED: legacy watcher stop not confirmed: " + (@($lGate.Blocking) -join ' | '))
        throw $lMsg
    }
    $legacyStopped = @($lStop.Stopped).Count
    if ($legacyStopped -gt 0) { Ok ("已结束 " + $legacyStopped + " 个旧版 PowerShell watcher 进程") }

    # 只结束确实加载了 w11cat.dll 的开始菜单宿主（用于完成旧版本替换），不无条件结束系统进程
    $hostStopped = 0
    foreach ($h in @(Get-Process -Name 'StartMenuExperienceHost' -ErrorAction SilentlyContinue)) {
        try {
            $hasOld = [bool]($h.Modules | Where-Object { $_.ModuleName -eq 'w11cat.dll' })
            if ($hasOld) { Stop-Process -Id $h.Id -Force -ErrorAction SilentlyContinue; $hostStopped++ }
        } catch {}
    }
    if ($hostStopped -gt 0) { Ok ("已结束 " + $hostStopped + " 个已加载旧版 w11cat.dll 的宿主进程") }
    Start-Sleep -Milliseconds 500

    # 5b. 恢复上一次中断的安装事务（回滚旧版本 / 清理已提交事务）；无法安全恢复时停止，不覆盖任何文件
    $recovery = Invoke-W11CatTransactionRecovery -InstallDir $InstallDir
    foreach ($a in @($recovery.Actions)) { Ok ("安装事务恢复：" + $a); Write-InstallLog -Dir $installLogDir -Message ("txn recovery: " + $a) }
    if (-not $recovery.Ok) {
        foreach ($e in @($recovery.Errors)) { Write-InstallLog -Dir $installLogDir -Message ("txn recovery FAILED: " + $e) }
        throw ("检测到上次未完成的安装且无法安全恢复，已停止并保留备份：" + ($recovery.Errors -join ' | ') + "。备份位于 " + (Join-Path $InstallDir '.txn') + " ，请勿手动删除，处理后重试。")
    }

    # 5c. 准备部署清单与安装身份标记，然后执行事务部署（Preparing→Staging→BackingUp→Deploying→Verifying→Committed）
    $deployList = @(
        @{ Name = 'w11cat.dll'; Src = $DllSource },
        @{ Name = 'w11cat-watch.exe'; Src = $watchSource },
        @{ Name = 'watch.ps1'; Src = (Join-Path $PSScriptRoot 'watch.ps1') },
        @{ Name = 'uninstall.ps1'; Src = (Join-Path $PSScriptRoot 'uninstall.ps1') },
        @{ Name = 'security-common.ps1'; Src = (Join-Path $PSScriptRoot 'security-common.ps1') },
        @{ Name = 'SHA256SUMS.txt'; Src = $sumsSource },
        @{ Name = 'release.json'; Src = $releaseJsonPath }
    )
    $markerDir = Join-Path $installLogDir ('.marker-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $markerDir | Out-Null
    try {
        $filesMap = [ordered]@{}
        $hashesMap = @{}
        foreach ($f in $deployList) {
            if (-not (Test-Path -LiteralPath $f.Src -PathType Leaf)) { throw ("缺少安装文件：" + $f.Name) }
            $filesMap[$f.Name] = $f.Src
        }
        $hashesMap['w11cat.dll'] = $expectedDll
        $hashesMap['w11cat-watch.exe'] = $expectedWatch
        # Record SHA-256 for every deployed file so future residue/snapshot checks can
        # prove ownership of scripts/manifests too (old markers only had the binaries).
        $artifactHashes = [ordered]@{}
        foreach ($f in $deployList) {
            $artifactHashes[$f.Name] = @{ sha256 = (Get-FileSha256Hex -Path $f.Src) }
        }
        $markerObj = [ordered]@{
            product = 'w11cat'
            version = $version
            installDir = $InstallDir
            installedAt = (Get-Date).ToString('o')
            sourceCommit = $sourceCommit
            artifacts = $artifactHashes
        }
        $markerPath = Join-Path $markerDir 'install.json'
        [System.IO.File]::WriteAllText($markerPath, ($markerObj | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
        $filesMap['install.json'] = $markerPath

        $verifyFiles = {
            $aclProblems = @()
            foreach ($fname in @('w11cat.dll', 'w11cat-watch.exe', 'watch.ps1', 'uninstall.ps1', 'security-common.ps1')) {
                $aclProblems += @(Get-InstallDirectoryAclProblems -Path (Join-Path $InstallDir $fname))
            }
            if ($aclProblems.Count -gt 0) { throw ("部署文件 ACL 检查失败：" + ($aclProblems -join '; ')) }
            if (-not (Test-InstallDirOwned -InstallDir $InstallDir)) { throw '安装身份标记校验失败（install.json）' }
            if (-not (Test-FileSha256 -Path (Join-Path $InstallDir 'w11cat.dll') -ExpectedSha256 $expectedDll)) { throw 'w11cat.dll 部署后哈希不一致' }
            if (-not (Test-FileSha256 -Path (Join-Path $InstallDir 'w11cat-watch.exe') -ExpectedSha256 $expectedWatch)) { throw 'w11cat-watch.exe 部署后哈希不一致' }
        }
        $dep = Invoke-W11CatFileDeploy -InstallDir $InstallDir -Files $filesMap -Hashes $hashesMap -PostVerify $verifyFiles -Version $version -SourceCommit $sourceCommit
        if (-not $dep.Ok) {
            $rbText = ''
            if ($dep.Rollback) {
                if ($dep.Rollback.Ok) { $rbText = "；已回滚到旧版本" }
                else { $rbText = "；回滚失败，失败文件：" + ($dep.Rollback.Failed -join '；') + "；备份保留于 " + $dep.TxDir }
            }
            Write-InstallLog -Dir $installLogDir -Message ("deploy FAILED: " + $dep.Error + $rbText)
            throw ("文件部署失败：" + $dep.Error + $rbText)
        }
        if ($dep.TxDir) { Warn ("新版本已部署并验证通过，但旧备份尚未清理（将在下次安装时清理）：" + $dep.TxDir) }
        # 只有新版本提交且验证通过后，才清理旧版遗留的 .backup-* / .stage-*（仅限确属 w11cat 且未被占用的）
        $res = Remove-W11CatLegacyResidue -InstallDir $InstallDir
        foreach ($r in @($res.Removed)) { Write-InstallLog -Dir $installLogDir -Message ("removed legacy residue: " + $r) }
        foreach ($k in @($res.Kept)) { Warn ("保留旧备份目录：" + $k); Write-InstallLog -Dir $installLogDir -Message ("kept residue: " + $k) }
        Ok ("主程序：" + (Join-Path $InstallDir 'w11cat.dll'))
        Ok ("跟随注入器：" + (Join-Path $InstallDir 'w11cat-watch.exe') + "（无窗口）")
        Write-InstallLog -Dir $installLogDir -Message ("deployed version=" + $version + " dllSha=" + $expectedDll)
    } finally {
        if (Test-Path -LiteralPath $markerDir) { Remove-Item -LiteralPath $markerDir -Recurse -Force -ErrorAction SilentlyContinue }
    }

    # ---------- 6. 注册登录自启 ----------
    Step 6 '注册登录自启（永久常驻）'
    $targetDll = Join-Path $InstallDir 'w11cat.dll'
    $watchExe = Join-Path $InstallDir 'w11cat-watch.exe'
    $isAdmin = $false
    try { $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) } catch {}
    $lnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'w11cat.lnk'
    $taskOk = $false
    $taskPointsHere = $false
    if ($existingTask) {
        try {
            $act0 = @($existingTask.Actions) | Select-Object -First 1
            if ($act0 -and $act0.Execute -and ([string]$act0.Execute -ieq $watchExe) -and ([string]$act0.Arguments).IndexOf($targetDll, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { $taskPointsHere = $true }
        } catch {}
    }
    if ($existingTask -and $taskPointsHere -and (-not $isAdmin)) {
        # Non-elevated session cannot modify the task; the existing owned task already
        # points at this installation, so keep it instead of creating a duplicate launcher.
        Ok ("既有计划任务已指向本安装，保留不变（当前为非管理员会话，无需重建）：" + $taskName)
        $taskOk = $true
        Write-InstallLog -Dir $installLogDir -Message ("task kept (non-elevated) action=" + $watchExe)
    } else {
        if ($existingTask) {
            try { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction Stop }
            catch { Warn ("无法移除旧计划任务：" + $_.Exception.Message) }
        }
        $action = New-ScheduledTaskAction -Execute $watchExe -Argument ("--dll `"$targetDll`"") -WorkingDirectory $InstallDir
        $triggerLogon = New-ScheduledTaskTrigger -AtLogOn
        $triggerLogon.Delay = 'PT45S'
        $triggers = @($triggerLogon)
        try {
            $daily = New-ScheduledTaskTrigger -Daily -At (Get-Date).Date
            $daily.Repetition = (New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 3) -RepetitionDuration (New-TimeSpan -Days 1)).Repetition
            $triggers += $daily
        } catch {
            Warn ("周期自检触发器设置失败（不影响登录自启）：" + $_.Exception.Message)
        }
        $set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
        try {
            Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $triggers -Settings $set -Description 'w11cat：开始菜单分类管理（跟随注入）[w11cat-managed]' -Force | Out-Null
            Ok ("计划任务已注册：" + $taskName + "（登录 45 秒后自启，每 3 分钟自检复活，开始菜单重启后自动补注入）")
            Write-InstallLog -Dir $installLogDir -Message ("task registered action=" + $watchExe)
            $taskOk = $true
        } catch {
            Warn ("计划任务注册失败（" + $_.Exception.Message + "）；改用启动目录快捷方式（直接启动 w11cat-watch.exe，不经过 PowerShell）")
        }
    }
    if ($taskOk) {
        # Remove a leftover w11cat startup shortcut from earlier versions/fallbacks to avoid double launchers.
        if (Test-Path -LiteralPath $lnk) {
            try {
                $ws = New-Object -ComObject WScript.Shell
                $s = $ws.CreateShortcut($lnk)
                $t = [string]$s.TargetPath; $a = [string]$s.Arguments
                $ownedLnk = ($t -match '(?i)w11cat') -or (($t -match '(?i)powershell') -and ($a -match [regex]::Escape($InstallDir)))
                if ($ownedLnk) { Remove-Item -LiteralPath $lnk -Force -ErrorAction SilentlyContinue; Ok '已清理旧的启动目录快捷方式（计划任务已接管自启）' }
            } catch {}
        }
    } else {
        try {
            $ws = New-Object -ComObject WScript.Shell
            $s = $ws.CreateShortcut($lnk)
            $s.TargetPath = $watchExe
            $s.Arguments = '--dll "' + $targetDll + '"'
            $s.WorkingDirectory = $InstallDir
            $s.Description = 'w11cat 跟随注入器'
            $s.WindowStyle = 7
            $s.Save()
            Ok ("已创建启动快捷方式（直接运行无窗口注入器）：" + $lnk)
            Write-InstallLog -Dir $installLogDir -Message ("startup shortcut action=" + $watchExe)
        } catch {
            Warn ("创建启动快捷方式失败：" + $_.Exception.Message + "；下次登录后需手动运行 " + $watchExe)
        }
    }

    # ---------- 7. 立即启动并确认注入器 + 注入结果 ----------
    # 注：watch.state 仅用于确认“本次安装对应的注入器进程已启动”这一诊断目的；
    #     DLL 完整性仍由部署前清单哈希 + watcher 内嵌 expected_dll_hash 校验，不依赖状态文件。
    Step 7 '立即启动并注入'
    $started = $null
    try { $started = Start-Process -FilePath $watchExe -ArgumentList ('--dll "' + $targetDll + '"') -WindowStyle Hidden -PassThru }
    catch { Warn ("启动注入器失败：" + $_.Exception.Message) }
    $watchOk = $false
    $watchPid = 0
    if ($started) {
        $watchPid = [int]$started.Id
        $ready = Wait-W11CatWatcherReady -InstallDir $InstallDir -ProcessId $watchPid -TimeoutSeconds 10
        if ($ready.Ok) {
            if ($ready.DllSha256 -and ($ready.DllSha256 -ne $expectedDll)) {
                Warn ("注入器报告的 DLL 哈希与本次安装不一致：" + $ready.DllSha256)
                Write-InstallLog -Dir $installLogDir -Message ("watcher hash mismatch pid=" + $watchPid + " stateSha=" + $ready.DllSha256)
            } else {
                $watchOk = $true
                Ok ("注入器已启动并确认运行（pid=" + $watchPid + "，dll 哈希与本次安装一致）")
                Write-InstallLog -Dir $installLogDir -Message ("watcher started pid=" + $watchPid + " exe=" + $ready.Exe + " dllSha=" + $ready.DllSha256)
            }
        } else {
            Warn ("注入器未能确认启动：" + $ready.Reason)
            Write-InstallLog -Dir $installLogDir -Message ("watcher start NOT confirmed pid=" + $watchPid + " reason=" + $ready.Reason)
        }
    }
    $injected = 0
    foreach ($h in @(Get-Process -Name 'StartMenuExperienceHost' -ErrorAction SilentlyContinue)) {
        try { if ([bool]($h.Modules | Where-Object { $_.ModuleName -eq 'w11cat.dll' })) { $injected++ } } catch {}
    }
    if ($injected -eq 0 -and $watchOk) {
        for ($w = 0; $w -lt 12 -and $injected -eq 0; $w++) {
            Start-Sleep -Milliseconds 250
            foreach ($h in @(Get-Process -Name 'StartMenuExperienceHost' -ErrorAction SilentlyContinue)) {
                try { if ([bool]($h.Modules | Where-Object { $_.ModuleName -eq 'w11cat.dll' })) { $injected++ } } catch {}
            }
        }
    }
    if ($injected -gt 0) { Ok ("已注入开始菜单宿主（" + $injected + " 个进程）") }
    elseif ($watchOk) { Warn '开始菜单宿主当前未运行或尚未注入；宿主启动后注入器会自动补注入' }
    else { Warn '注入器未确认运行，注入未完成；请查看 watch.log / watch.state 排查' }
    Write-InstallLog -Dir $installLogDir -Message ("install done watcherPid=" + $watchPid + " watcherOk=" + $watchOk + " injected=" + $injected)

    # ---------- 完成 ----------
    Line ''
    Rule 'DarkCyan'
    Line '  安装完成' $C_OK
    Rule 'DarkCyan'
    Line '  安装摘要：' 'White'
    Line ('    版本：v' + $version + '    安装目录：' + $InstallDir) 'Gray'
    Line ('    下载源：' + $(if ($PackageSource) { $PackageSource } else { '本地安装包' })) 'Gray'
    Line ('    文件校验：通过（SHA-256；源码提交 ' + $sourceCommit + '）') 'Gray'
    Line ('    注入器：' + $(if ($watchOk) { '已启动并确认运行（pid=' + $watchPid + '）' } else { '未确认运行，请查看日志' })) 'Gray'
    Line ('    开始菜单注入：' + $(if ($injected -gt 0) { '成功（' + $injected + ' 个宿主进程）' } else { '当前未检测到已注入宿主（打开开始菜单后自动补注入）' })) 'Gray'
    Line '  怎么用：' 'White'
    Line '    1. 按 Win 打开开始菜单，右下角切到「视图：类别」' 'Gray'
    Line '    2. 右键分类卡片（或卡片里的磁贴）' 'Gray'
    Line '    3. 菜单里可以改名、换图标、添加/移除应用、移动应用、新建/删除分类' 'Gray'
    Line ''
    Line '  卸载：' 'White'
    Line ("    powershell -ExecutionPolicy Bypass -File `"" + (Join-Path $InstallDir 'uninstall.ps1') + "`"") 'Gray'
    Line '  日志：' 'White'
    if ($logEnabled) { Line ("    " + (Join-Path $finalLogDir 'w11cat.log')) 'Gray' }
    else { Line '    日志已关闭（重跑安装可开启）' 'Gray' }
    Line ''
} catch {
    Fail ("安装终止：" + $_.Exception.Message)
    if ($installLogDir) {
        Write-InstallLog -Dir $installLogDir -Message ("install FAILED: " + $_.Exception.Message)
        Line ("      安装日志：" + (Join-Path $installLogDir 'install.log')) 'Gray'
    }
    Line '      未完成的文件部署已回滚（如有）；用户配置未改动。处理后可直接重跑安装命令。' 'Gray'
    exit 1
}
