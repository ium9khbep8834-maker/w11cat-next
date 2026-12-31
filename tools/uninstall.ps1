param(
    [string]$InstallDir = "",
    [switch]$Unattended,
    [switch]$KeepData,
    # Optional injection points (default null = production behavior); used by automated tests.
    [scriptblock]$WatcherProcessQuery = $null,
    [scriptblock]$LegacyProcessQuery = $null,
    [scriptblock]$WatcherStopAction = $null,
    [scriptblock]$LegacyStopAction = $null,
    [scriptblock]$BackupEnumerator = $null,
    [switch]$SkipSystemIntegration
)
# ============================================================
#  w11cat 卸载（安全加固版）
#  · 只删除属于 w11cat 的计划任务 / 快捷方式 / 进程 / 文件
#  · 不会无条件删除同名任务或整目录（必须通过 install.json 等身份校验）
#  · 卸载前先确认两类 watcher 均已安全停止；无法确认时中止，不做任何破坏性清理
# ============================================================
$ErrorActionPreference = 'Continue'
try { $Host.UI.RawUI.WindowTitle = 'w11cat 卸载程序' } catch {}
. (Join-Path $PSScriptRoot 'security-common.ps1')

$C_TITLE = 'Cyan'; $C_OK = 'Green'; $C_WARN = 'Yellow'; $C_ERR = 'Red'; $C_DIM = 'DarkGray'
function Line([string]$t = '', [string]$c = 'Gray') { Write-Host $t -ForegroundColor $c }
function Rule([string]$c = 'DarkCyan') { Line ('─' * 66) $c }
function Step([int]$n, [string]$t) { Write-Host ''; Write-Host ("  [{0}] {1}" -f $n, $t) -ForegroundColor $C_TITLE }
function Ok([string]$t) { Write-Host ("      ✓ " + $t) -ForegroundColor $C_OK }
function Warn([string]$t) { Write-Host ("      ! " + $t) -ForegroundColor $C_WARN }

function Remove-OwnFile([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $true }
    for ($i = 0; $i -lt 12; $i++) {
        try { Remove-Item -LiteralPath $Path -Force -ErrorAction Stop; return $true } catch { Start-Sleep -Milliseconds 200 }
    }
    return $false
}

$uninstallLog = Join-Path $env:LOCALAPPDATA 'w11cat-uninstall.log'
function ULog([string]$msg) {
    try {
        $line = '[' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '] ' + $msg + [Environment]::NewLine
        [System.IO.File]::AppendAllText($uninstallLog, $line, (New-Object System.Text.UTF8Encoding($false)))
    } catch {}
}

if (-not $InstallDir) { $InstallDir = Join-Path $env:LOCALAPPDATA 'w11cat' }
$resolved = Resolve-SafeLocalPath -Path $InstallDir
if (-not $resolved) {
    Write-Host ("卸载终止：安装目录路径非法：" + $InstallDir) -ForegroundColor $C_ERR
    exit 1
}
$InstallDir = $resolved
$dataDir = Join-Path $env:LOCALAPPDATA 'Win11StartCategoryStudio'

try { Clear-Host } catch {}
Line ''; Line '  ╔══════════════════════════════════════════════════════════════╗' 'Cyan'
Line '  ║            w11cat · 开始菜单分类管理  卸载程序               ║' 'Cyan'
Line '  ╚══════════════════════════════════════════════════════════════╝' 'Cyan'
ULog ("uninstall start installDir=" + $InstallDir)
$installedVersion = ''
try {
    $mk = Read-InstallMarker -InstallDir $InstallDir
    if ($null -ne $mk -and [string]$mk.version) { $installedVersion = [string]$mk.version }
} catch {}
if ($installedVersion) { Line ('        已安装版本：v' + $installedVersion) 'DarkGray' }

# ---------- 1. 停止常驻进程（卸载前闸门：任何破坏性清理之前） ----------
# 只有经身份确认属于本安装的 watcher 才会被结束；枚举/复核/停止请求/退出确认失败
# 或 PID 被复用时不得继续，立即中止并返回非零退出码（不删除程序文件/事务备份/用户配置）。
Step 1 '确认常驻跟随进程已停止（卸载前闸门）'
$gateFailed = $false
$gateReasons = New-Object System.Collections.ArrayList
$wGate = Invoke-W11CatPreDeployWatcherStop -InstallDir $InstallDir -ProcessQuery $WatcherProcessQuery -StopAction $WatcherStopAction
$wStop = $wGate.Stop
foreach ($s in @($wStop.Stopped)) {
    Ok ("已结束本安装的 watcher 进程（pid=" + $s.Pid + "，依据 " + $s.Evidence + "）")
    ULog ("stopped watcher pid=" + $s.Pid + " evidence=" + $s.Evidence)
}
foreach ($u in @($wStop.Unknown)) {
    Warn ("发现无法确认归属的 w11cat-watch 进程（pid=" + $u.Pid + "），已保留不结束")
    ULog ("kept unconfirmed w11cat-watch pid=" + $u.Pid + " exe=" + $u.Exe + " reason=" + $u.Reason)
}
foreach ($f in @($wStop.Failed)) { Warn ("结束 C++ watcher 失败：" + $f); ULog ("stop watcher failed: " + $f) }
if (-not $wGate.Ok) {
    $gateFailed = $true
    foreach ($b in @($wGate.Blocking)) { [void]$gateReasons.Add("watcher: " + $b) }
}

$lGate = Invoke-W11CatPreDeployLegacyWatcherStop -InstallDir $InstallDir -ProcessQuery $LegacyProcessQuery -StopAction $LegacyStopAction
$lStop = $lGate.Stop
foreach ($s in @($lStop.Stopped)) {
    Ok ("已结束旧版 PowerShell watcher 进程（pid=" + $s.Pid + "，依据 " + $s.Evidence + "）")
    ULog ("stopped legacy watcher pid=" + $s.Pid + " evidence=" + $s.Evidence)
}
foreach ($sk in @($lStop.Skipped)) {
    ULog ("legacy watcher skipped pid=" + $sk.Pid + " reason=" + $sk.Reason)
}
foreach ($f in @($lStop.Failed)) { Warn ("结束旧版 PowerShell watcher 失败：" + $f); ULog ("stop legacy watcher failed: " + $f) }
if (-not $lGate.Ok) {
    $gateFailed = $true
    foreach ($b in @($lGate.Blocking)) { [void]$gateReasons.Add("legacy: " + $b) }
}

if ($gateFailed) {
    foreach ($r in @($gateReasons)) { ULog ("watcher stop gate FAILED: " + $r) }
    Line ''
    Rule 'DarkCyan'
    Warn '卸载已中止：无法确认本安装的 watcher 已停止，未删除程序文件、事务备份或用户配置'
    Rule 'DarkCyan'
    Line ("  卸载日志：" + $uninstallLog) 'Gray'
    Line ''
    ULog 'uninstall aborted: watcher stop not confirmed, no destructive cleanup performed'
    exit 1
}
$killed = @($wStop.Stopped).Count + @($lStop.Stopped).Count
if ($killed -gt 0) { Ok ("已结束 " + $killed + " 个本安装的 watcher 进程"); ULog ("stopped watchers=" + $killed) }
else { Line '      · 没有正在运行的本安装 watcher' $C_DIM }

# ---------- 2. 停止自启 ----------
Step 2 '移除开机自启'
if ($SkipSystemIntegration) {
    Line '      · 测试隔离：跳过计划任务/启动快捷方式清理' $C_DIM
    ULog 'skipped autostart cleanup (test isolation)'
} else {
    $task = Get-ScheduledTask -TaskName 'w11cat' -ErrorAction SilentlyContinue
    if ($task) {
        if (Test-W11CatTaskOwned -Task $task) {
            try {
                Unregister-ScheduledTask -TaskName 'w11cat' -Confirm:$false -ErrorAction Stop
                Ok '已删除属于 w11cat 的计划任务'
                ULog 'removed owned scheduled task w11cat'
            } catch {
                Warn ("删除计划任务失败：" + $_.Exception.Message + "（任务仍会保留；请以管理员身份重跑卸载以移除 w11cat）")
                ULog ("failed to remove task: " + $_.Exception.Message)
            }
        } else {
            Warn '发现同名计划任务但并非 w11cat 创建，已拒绝删除'
            ULog 'refused to delete foreign scheduled task w11cat'
        }
    } else { Line '      · 未发现计划任务（可能已移除）' $C_DIM }

    $lnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'w11cat.lnk'
    if (Test-Path -LiteralPath $lnk) {
        $removeLnk = $false
        try {
            $ws = New-Object -ComObject WScript.Shell
            $sc = $ws.CreateShortcut($lnk)
            $target = [string]$sc.TargetPath
            $argsText = [string]$sc.Arguments
            if ($argsText -match [regex]::Escape($InstallDir) -and ($argsText -match '(?i)watch\.ps1' -or $argsText -match '(?i)w11cat')) { $removeLnk = $true }
            if ([System.IO.Path]::GetFileName($target) -ieq 'w11cat-watch.exe') { $removeLnk = $true }
        } catch {}
        if ($removeLnk) { Remove-Item -LiteralPath $lnk -Force -ErrorAction SilentlyContinue; Ok '已删除启动目录快捷方式'; ULog 'removed own startup shortcut' }
        else { Warn '启动目录存在 w11cat.lnk，但目标不是本 w11cat，已保留'; ULog 'kept foreign startup shortcut' }
    }
}

# ---------- 3. 卸载注入 ----------
Step 3 '卸载开始菜单中的注入模块'
if ($SkipSystemIntegration) {
    Line '      · 测试隔离：跳过宿主进程处理' $C_DIM
    ULog 'skipped injected host stop (test isolation)'
} else {
    $any = $false
    foreach ($h in @(Get-Process -Name 'StartMenuExperienceHost' -ErrorAction SilentlyContinue)) {
        $has = $false
        try { $has = [bool]($h.Modules | Where-Object { $_.ModuleName -eq 'w11cat.dll' }) } catch {}
        if ($has) {
            try { Stop-Process -Id $h.Id -Force -ErrorAction Stop; Ok ("已结束已注入宿主 pid=" + $h.Id + "（下次打开开始菜单为纯原生）"); $any = $true; ULog ("stopped injected host pid=" + $h.Id) }
            catch { Warn ("无法结束 pid=" + $h.Id) }
        }
    }
    if (-not $any) { Line '      · 未发现加载了 w11cat 的宿主' $C_DIM }
}

# ---------- 4. 清理数据（仅删除 w11cat 自己的文件） ----------
Step 4 '清理配置与日志'
$dataOutcome = '未处理'
if ($SkipSystemIntegration) {
    Line '      · 测试隔离：跳过配置/日志清理' $C_DIM
    ULog 'skipped config/log cleanup (test isolation)'
} else {
    $del = $false
    if (-not $Unattended) {
        Line ("      配置与日志目录：" + $dataDir) 'White'
        Line '        [1] 删除（恢复完全干净的原生状态）   [2] 保留（以后重装可直接沿用）' $C_DIM
        do { $sel = Read-Host '      请输入 1 或 2' } while ($sel -notin @('1', '2'))
        $del = ($sel -eq '1')
    } else { $del = (-not $KeepData) }
    if ($del) {
        foreach ($name in @('config.json', 'settings.json')) {
            [void](Remove-OwnFile -Path (Join-Path $dataDir $name))
        }
        foreach ($name in @('w11cat.log', 'w11cat.log.old')) {
            [void](Remove-OwnFile -Path (Join-Path $dataDir ('logs\' + $name)))
        }
        foreach ($d in @((Join-Path $dataDir 'logs'), $dataDir)) {
            if (Test-Path -LiteralPath $d -PathType Container) {
                try { if (@(Get-ChildItem -LiteralPath $d -Force -ErrorAction SilentlyContinue).Count -eq 0) { Remove-Item -LiteralPath $d -Force -ErrorAction SilentlyContinue } } catch {}
            }
        }
        Ok '已删除 w11cat 的配置与日志文件'
        ULog 'removed config/log files'
        $dataOutcome = '已删除配置与日志'
    } elseif (Test-Path -LiteralPath $dataDir) { Line '      · 已保留配置与日志' $C_DIM; $dataOutcome = '已保留配置与日志（重装可沿用）' }
}

# ---------- 5. 删除程序文件（身份校验后只删本程序文件） ----------
Step 5 '删除程序文件'
# 5a. 先审查安装事务：卸载不得销毁未完成升级/回滚所需的唯一备份。
#     Committed 需复核已部署文件与事务记录 newSha 一致；未完成事务先回滚；
#     回滚失败 / 状态不可读 / 备份枚举失败 / 部署状态不一致 => 保留全部文件与备份并跳过程序文件删除。
$txnGuard = Invoke-W11CatUninstallTxnGuard -InstallDir $InstallDir -BackupEnumerator $BackupEnumerator
foreach ($a in @($txnGuard.Actions)) { Ok ("安装事务：" + $a); ULog ("txn guard: " + $a) }
foreach ($tw in @($txnGuard.Warnings)) { Warn ("安装事务：" + $tw); ULog ("txn guard warning: " + $tw) }
$txnBlocked = -not $txnGuard.Ok
if ($txnBlocked) { foreach ($te in @($txnGuard.Errors)) { Warn ("安装事务未能确认或恢复：" + $te); ULog ("txn guard FAILED: " + $te) } }
$owned = Test-InstallDirOwned -InstallDir $InstallDir
if (-not $owned) {
    $legacyOwned = (Test-Path -LiteralPath (Join-Path $InstallDir 'w11cat.dll')) -and
                   (Test-Path -LiteralPath (Join-Path $InstallDir 'w11cat-watch.exe')) -and
                   (Test-Path -LiteralPath (Join-Path $InstallDir 'uninstall.ps1'))
    $owned = $legacyOwned
}
if (Test-Path -LiteralPath $InstallDir) {
    if ($txnBlocked) {
        Warn '安装事务状态无法确认或回滚失败：为保护唯一备份，已跳过程序文件删除，安装目录与备份保持原样'
        ULog 'skipped file deletion due to unresolved transaction state'
    } elseif (-not $owned) {
        Warn '安装目录缺少 w11cat 身份标记且不是已知旧版布局，已拒绝删除该目录'
        ULog 'refused to delete directory without ownership marker'
    } else {
        $ownFiles = @('w11cat.dll', 'w11cat-watch.exe', 'watch.ps1', 'uninstall.ps1', 'security-common.ps1', 'SHA256SUMS.txt', 'release.json', 'install.json', 'watch.state')
        $removed = 0
        $failedFiles = @()
        foreach ($name in $ownFiles) {
            $p = Join-Path $InstallDir $name
            if (Test-Path -LiteralPath $p -PathType Leaf) {
                if (Remove-OwnFile -Path $p) { $removed++ } else { $failedFiles += $name }
            }
        }
        $logsDir = Join-Path $InstallDir 'logs'
        foreach ($name in @('install.log', 'watch.log', 'w11cat.log', 'w11cat.log.old', 'watch.log.old')) {
            $p = Join-Path $logsDir $name
            if (Test-Path -LiteralPath $p -PathType Leaf) {
                if (Remove-OwnFile -Path $p) { $removed++ } else { $failedFiles += ('logs\' + $name) }
            }
        }
        if ($failedFiles.Count -gt 0) { Warn ("以下文件仍被占用，未能删除：" + ($failedFiles -join ', ')); ULog ("failed to remove files: " + ($failedFiles -join ', ')) }
        if (Test-Path -LiteralPath $logsDir -PathType Container) {
            try { if (@(Get-ChildItem -LiteralPath $logsDir -Force -ErrorAction SilentlyContinue).Count -eq 0) { Remove-Item -LiteralPath $logsDir -Force -ErrorAction SilentlyContinue } } catch {}
        }
        # 事务目录（.txn）已在 5a 由事务守卫按状态逐项校验/回滚/清理，这里不再无条件删除。
        # 旧版遗留的 .backup-* / .stage-*：仅当归属被证明（自洽快照或与当前安装可信哈希一致）才删除，否则保留
        foreach ($d in @(Get-ChildItem -LiteralPath $InstallDir -Force -ErrorAction SilentlyContinue | Where-Object { $_.PSIsContainer -and ($_.Name -like '.stage-*' -or $_.Name -like '.backup-*') })) {
            if (-not (Test-W11CatOwnedResidueDir -Dir $d.FullName -InstallDir $InstallDir)) { Warn ("保留归属未确认的目录：" + $d.Name); ULog ("kept unproven residue: " + $d.Name); continue }
            try { Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction Stop } catch { Warn ("旧备份目录被占用，已保留：" + $d.Name) }
        }
        if (Test-Path -LiteralPath $InstallDir -PathType Container) {
            $left = @(Get-ChildItem -LiteralPath $InstallDir -Force -ErrorAction SilentlyContinue)
            if ($left.Count -eq 0) {
                Remove-Item -LiteralPath $InstallDir -Force -ErrorAction SilentlyContinue
                Ok ("已删除：" + $InstallDir)
            } else {
                Warn ("已删除 w11cat 文件，但目录中还有其它文件，已保留目录：" + $InstallDir)
            }
        }
        ULog ("removed own files=" + $removed)
    }
} else { Line '      · 安装目录不存在' $C_DIM }

Line ''
Rule 'DarkCyan'
if ($txnBlocked) {
    Warn '卸载未完全完成：安装事务状态未能确认或回滚失败，文件与备份已保留（详见上方与卸载日志）'
    Rule 'DarkCyan'
    Line ("  卸载日志：" + $uninstallLog) 'Gray'
    Line ''
    ULog 'uninstall aborted: unresolved transaction state, files kept'
    exit 1
}
Line '  卸载完成，开始菜单已恢复原生' $C_OK
Rule 'DarkCyan'
if ($installedVersion) { Line ('  已卸载版本：v' + $installedVersion) 'Gray' }
Line ('  用户数据：' + $dataOutcome) 'Gray'
Line '  按 Win 打开开始菜单即可确认（不再有自定义右键菜单）' 'Gray'
Line ("  卸载日志：" + $uninstallLog) 'Gray'
Line ''
ULog 'uninstall done'
