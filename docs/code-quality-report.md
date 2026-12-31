# w11cat 代码治理报告（阶段 0–6 完成）

> 本文件按任务书「实施顺序与每阶段交付」逐阶段记录：源码盘点 → 安装/进程治理 → 模型接入 → 分层 → 性能 → 安装产品化。每个阶段的代码改动与其文档在同一批提交里更新；未完成的阶段不会写成已完成。

## 0. 基线

- 起点提交：`28c6b63`（tag `v1.0.1`，与 GitHub `origin/master` 一致）
- 构建：zig 0.15.2 + Windows SDK 10.0.22621.0（`tools/build_zig.ps1`；`tools/build.ps1` 为可选 MSVC 备用脚本）
- 阶段 0 时的测试基线：unit 245 / security 43 / watcher 4 / bootstrap 6 + lifecycle PASS（`tests/run_tests.ps1` → `ALL_TESTS_PASSED`）

## 1. 阶段 0：源码盘点（2026-12-30）

### 1.1 正式构建实际使用的文件

DLL（`tools/build_zig.ps1` 的 `$dllSources` + MinHook 目标文件）：

| 文件 | 职责 |
|---|---|
| `src/w11cat/w11cat.cpp`（~2900 行） | Hook 安装/回调、数据引擎（扫描/应用分类）、视觉层、配置变更操作、对话框、右键菜单、UI 线程调度、worker 生命周期 |
| `src/w11cat/core/log.cpp` | 限频日志文件（SRWLOCK、轮转） |
| `src/w11cat/platform/file_utils.cpp` | 路径规范化 `SafeLocalPath`、UTF-8/16 转换、`IsValidUtf8`、原子写/分块读 |
| `src/w11cat/model/json.cpp` | 有界严格 JSON 解析与转义 |
| `src/w11cat/storage/config_store.cpp` | 配置 schema v2、版本迁移、只读保护、损坏备份、序列化 |
| `src/w11cat/ui/image_loader.cpp` | WIC 图标解码（大小/尺寸/像素上限 + 缓存） |
| `src/w11cat/rva_table.h`、`image_limits.h`、`runtime/lifecycle_core.h` | 头文件：RVA 与机器码签名、图像限制、生命周期纯决策 |
| `third_party/minhook/src/*` | 静态编译的 MinHook（BSD-2） |

watcher（`w11cat-watch.exe`）：`watch/w11cat_watch.cpp` + `sha256.h`、`inject_policy.h`、`expected_dll_hash.h`（由构建生成内嵌哈希）。

**存在但阶段 0 时未进入生产 DLL 的模块**：`model/app_registry.cpp`、`model/category_model.cpp` —— 仅被 `tests/run_tests.ps1` 编译进 `unit_tests.exe`；`w11cat.cpp` 不引用它们。这是阶段 2/3 要解决的核心问题。

### 1.2 正式构建不使用的工具分类

| 类别 | 文件 |
|---|---|
| 正式构建/发布 | `build_zig.ps1`、`make_release.ps1`、`verify_release.ps1`、`install.ps1`、`uninstall.ps1`、`security-common.ps1`（公共库） |
| 开发辅助（随安装包部署但仅作旧版回退） | `watch.ps1`（旧 PowerShell watcher；1.0.1 起仅旧快捷方式使用）、`ui.ps1`（SendInput 自动化，安装脚本不再调用） |
| 开发辅助（仓库内） | `inject.ps1`、`cycle.ps1`、`shot.ps1`、`shotstart.ps1`、`startstate.ps1`、`cropshot.ps1`、`watch.ps1` |
| 研究/反汇编辅助 | `disasm.py`、`pdb_dl.py`、`pdb_symbols.py`、`symdb.py`、`syms.py` |
| 备选构建 | `build.ps1`（MSVC，需 `-MsvcDir` 或 `W11CAT_MSVC_DIR`） |
| 测试 | `tests/run_tests.ps1`、`unit_tests.cpp`、`lifecycle_test.cpp`、`test_security.ps1`、`test_watcher.ps1`、`test_bootstrap.ps1`、`test_install.ps1` |

### 1.3 `w11cat.cpp` 全局状态与访问线程（阶段 0 现状）

| 状态 | 所属 | 访问线程 | 保护 |
|---|---|---|---|
| `g_cfg`、`g_cfgPath`、`g_configReadOnly` | 配置 | UI 线程写、Hook 回调读 | `g_cfgMu`（recursive_mutex） |
| `g_apps` `map<wstring, AppReg{name, nativeCat, vm}>`、`g_appOrder` | 旧应用注册表 | UI 线程（`ApplyPass` 写） | 实际在 `g_cfgMu` 下访问（ApplyPass / SyncCardItems / 菜单点击） |
| `g_nativeNames` | 原生分类名缓存 | UI 线程 | `g_cfgMu` |
| `g_customGroups`、`g_customPtrToKey`、`g_ccImplByKey`、`g_implByInner` | 自定义分组 WinRT 对象/ABI 映射 | UI 线程 | `g_cfgMu` |
| `g_dirtyKeys` | 视觉层需要接管的卡片键集合 | UI 线程 | `g_cfgMu` |
| `g_uiTask` + `g_taskMu` + `g_uiSeq` | UI 任务单槽 | worker 投递、UI 线程执行 | `g_taskMu`，`g_uiSeq` 串行化投递 |
| `g_state`、`g_hookActive`、`g_stopEvent`、`g_workerThread`、`g_lifeMu`、`g_mhInitialized` | DLL 生命周期 | DllMain/worker/卸载线程 | atomic + `g_lifeMu` |
| `g_menuVisible`、`g_coreHwnd`、`g_pendingDialogOp`、`g_pendingPickOp`、`g_dialogHiding`、`g_pickerBusy`、`g_smokeApplied`、`g_nativeMenuMu` | UI/菜单/对话框 | UI 线程（`g_nativeMenuMu` 串行化原生菜单） | 部分 atomic |
| `g_supportedVersion`、`g_base`、`g_startMenuSize`、RVA 函数指针 | 运行时地址 | 初始化一次后只读 | 无 |
| `g_dirty`、`g_lastApplyMs`、`g_lastSummary` | 调度/日志 | 多线程 | atomic |

### 1.4 重复实现与旧逻辑清单（阶段 0 确认仍在生产路径运行）

| 重复/旧实现（位置） | 新模型中的对应物 | 状态 |
|---|---|---|
| `EffectiveDest(appName)`（w11cat.cpp:443） | `category_model::EffectiveDestByName` / `EffectiveDestKey` | 并存，旧实现被 ApplyPass/DesiredAppsForCustom/菜单/对话框调用 |
| `DesiredAppsForCustom(c)`、`DesiredNamesFor(key)`、dirtyKeys 计算（ApplyPass:663-687） | `category_model::BuildDesiredState`（输出 `customGroups/nativeGroups/dirtyKeys/nativeChanges`） | 并存 |
| `CurrentDisplayNameFor(key)`（746） | `category_model::DisplayNameForGroup` | 并存（UpdateCard 里还有一份内联等价逻辑） |
| `AddAppToCategory` / `RemoveAppFromCategory` / `CreateCustomCategory` / `DeleteCustomCategory`（1028-1095） | `category_model::ConfigAddAppToCategory` / `ConfigRemoveAppFromCategory` / `ConfigCreateCustom` / `ConfigDeleteCustom`（另有 `ConfigMigrateAppRename`、`PruneConfigReferences` 尚无调用点） | 并存 |
| `g_apps`/`g_appOrder` 的手工注册/改名跟随/剪枝（ApplyPass:630-641） | `model/app_registry.h` 的 `AppRegistry::Update`（vmKey→名称+原生分类→名称 三级匹配、同名不合并、连续 3 轮缺席剪枝） | 并存；新模型只被单测调用 |
| `GetDisplayName_Hook` 与 `GetZoomedName_Hook`（362 起） | 共用 `DisplayNameFor` 回调逻辑 | 待阶段 5 合并 |
| 文本日志 `[scan]`/`[state]` 计数引用 `g_apps.size()`/`g_appOrder.size()` | `AppRegistry::PresentCount()/PresentOrder()` | 随阶段 2 迁移 |

### 1.5 主要风险（对应任务书）

1. 安装器在阶段 0（v1.0.1）会在开始时无条件清理 `.backup-*`/`.stage-*`，没有事务状态与中断恢复；无法确认归属的 watcher 会被当作本项目进程结束（按名称推断）。
2. 模型层（AppRegistry / CategoryModel）未进入生产 DLL；分类归属存在两套逻辑。
3. `ApplyPass` 在一个 `g_cfgMu` 递归锁内完成原生读取、注册表更新、期望计算与 WinRT 集合修改。
4. `g_uiTask` 为单任务槽，依赖 `g_uiSeq` 串行化；超时后的任务与卸载之间的所有权关系未形式化。
5. `image_loader` 缓存到上限后整体清空（非 LRU）。
6. 安装入口依赖 GitHub Release 资产 + 同源 SHA256SUMS（无独立信任锚），无镜像/备用源机制。
7. 版本号散落在 README、install.ps1、make_release.ps1、tests、release.json。

## 2. 阶段 1：安装升级与进程管理（2026-12-30）

### 2.1 修改文件清单

- `tools/security-common.ps1`：新增安装事务与进程身份库
  - `New-W11CatTransaction` / `Read-W11CatTxState` / `Write-W11CatTxState` / `Set-W11CatTxPhase` / `Remove-W11CatEmptyTxnRoot`
  - `Invoke-W11CatFileDeploy`：`Preparing → Staging → BackingUp → Deploying → Verifying → Committed`；任一阶段失败 → `Invoke-W11CatTxRollback` 回滚到逐文件旧内容；回滚失败保留事务目录（`Failed`）供下次重试
  - `Invoke-W11CatTransactionRecovery`：下次安装开始时处理遗留事务：`Committed` 仅清理备份（被占用则延后、不阻塞）；`Preparing/Staging` 直接丢弃（未触碰安装文件）；`BackingUp/Deploying/Verifying/RolledBack/Failed` 回滚旧版本；状态不可读或回滚失败 → 停止安装并保留备份
  - `Get-W11CatWatcherInfo` / `Stop-W11CatWatchers` / `Wait-W11CatWatcherReady`：watcher 归属三要素（pid + 规范化可执行路径 + 进程创建时间）；`watch.state` 诊断文件；无法确认一律保留并记录
  - `Test-W11CatOwnedResidueDir` / `Remove-W11CatLegacyResidue`：旧版 `.backup-*`/`.stage-*` 仅在确属 w11cat 且新版本已提交后清理
- `src/w11cat/watch/w11cat_watch.cpp`
  - 单例互斥体由全局 `Local\w11cat_watch_singleton` 改为按安装目录派生的 `Local\w11cat_watch_<FNV64(规范目录)>`（同目录仍单实例，不同安装/会话互不阻塞）
  - 写入 `watch.state`（`pid/exe/dll/dll_sha256/started_utc/updated_utc/injected_pid`），启动时与注入成功后更新；安装器据此确认“本次安装的 watcher 已启动”
- `tools/install.ps1`
  - 开始安装不再删除任何 `.backup-*`/`.stage-*`；仅在“非 w11cat 目录”判断时识别自有残留
  - Step 5：按身份结束本安装 watcher（`Stop-W11CatWatchers`）；执行 `Invoke-W11CatTransactionRecovery`；`Invoke-W11CatFileDeploy` 事务部署（暂存校验、逐文件备份、部署、回读校验、ACL/身份标记/产物哈希复核）；提交后才清理旧残留
  - Step 7：`Start-Process -PassThru` 后 `Wait-W11CatWatcherReady`，记录 pid / exe / `watch.state` 中的 DLL 哈希并核对；不再用“同名进程存在”或发送 Win 键判定成功
- `tools/uninstall.ps1`：结束 watcher 改用 `Stop-W11CatWatchers`（只结束已确认归属的，其余保留并记录）；清理自有 `.txn` 与确认归属的旧 `.backup-*`/`.stage-*`；`watch.state` 列入自有文件
- `tests/test_install.ps1`（新增，接入 `tests/run_tests.ps1`）：40 项断言

### 2.2 升级与恢复状态说明

- 事务目录：`<InstallDir>/.txn/<UTC 时间戳>-<随机>/`，内含 `state.json`、`new/`（暂存新文件）、`old/`（旧文件备份）。
- `state.json` 记录：`schema/stamp/version/sourceCommit/phase/error/startedUtc/updatedUtc/files[]`，每个文件记录 `name/existed/preSha/newSha`。
- 回滚判定：`existed=true` → 从 `old/` 复制回目标并校验 `preSha`；`existed=false` → 仅当目标内容等于 `newSha` 时删除（若内容异常则保留并报错）。
- 异常中断恢复矩阵（均有测试）：

| 中断时阶段 | 下次安装动作 | 结果 |
|---|---|---|
| Preparing / Staging | 丢弃事务目录 | 安装目录未改动 |
| BackingUp（部分旧文件已移入 old/） | 回滚 | 已移动的恢复，未移动的保持 |
| Deploying（旧已备份、新部分写入） | 回滚 + 删除仅新增的文件 | 恢复旧版本 |
| Committed（旧备份未清理） | 仅清理备份目录 | 已部署的新版本不动 |
| 状态文件损坏 / 回滚缺备份 | **停止安装**，保留事务目录并报出文件 | 不覆盖任何文件 |

### 2.3 测试

- `tests/test_install.ps1`：deploy 成功；校验失败回滚（逐文件哈希比对旧内容）；BackingUp/Deploying/Committed 三种中断恢复；状态损坏停止并保留备份；回滚缺备份停止并指出文件；legacy 残留只删自有；真实 watcher（dist 二进制）在临时目录启动 → `watch.state` 生成 → `Wait-W11CatWatcherReady` 确认 → 其他安装目录不认领该进程（`Unknown`）→ `Stop-W11CatWatchers` 结束并确认退出。
- 实机（本机，非管理员会话）：升级安装两次、重复安装、失败前置场景验证：
  - 安装日志：`stopped watcher pid=16584 evidence=path`；`watcher started pid=16092 exe=...\w11cat-watch.exe dllSha=56d30945...`；`install done watcherPid=16092 watcherOk=True injected=1`。
  - 旧版（1.0.1 之前）遗留的、进程路径不可读且无 `watch.state` 的 watcher（pid 18160）按规则**保留不结束**并记录 `kept unconfirmed w11cat-watch pid=18160`；它锁住的旧备份事务在后续安装中显示为 `cleanup deferred`，不阻塞安装。
  - 重复安装：恢复阶段识别既有 `Committed` 事务，已提交部署不受影响。

### 2.4 阶段 1 未覆盖/如实说明

- 真实“断电/杀进程”式中断通过手工构造事务目录与失败注入模拟，未做真实断电测试。
- 非管理员会话无法删除登录计划任务（Windows 权限限制），卸载提示以管理员身份重跑；安装器复用已指向本安装的任务。
- 旧版遗留 watcher 若进程路径不可读且无 `watch.state`，按规则不结束；新版 watcher 使用按目录互斥，不受其阻塞。

## 2.5 阶段 1 补充审查修复（评审后）

评审提出的 7 个边界问题（卸载事务保护、watcher 停止确认、互斥体错误处理、遗留目录归属、Committed 恢复验证、状态文件写入、测试交付）的修复记录、新增测试与实机结果见 [docs/audit-stage1-supplement.md](audit-stage1-supplement.md)。

- 测试计数更新：C++ 单测 245 → **250**；`tests/test_install.ps1` 40 → **97**；其余套件不变。
- 本轮未改动的模块：AppRegistry / CategoryModel / `w11cat.cpp` / 安装下载与信任链。

## 3. 阶段 2：AppRegistry 生产接入（已完成，2026-12-30）

### 3.1 唯一注册表与数据流

- 正式 DLL 引入 `#include "model/app_registry.h"`，使用 `AppRegistry g_appRegistry` 与 `std::map<AppId, wf::IInspectable> g_appVms`；两者与配置/分类状态一样由 `g_cfgMu` 保护。
- `g_appRegistry` 是应用显示名称、原生分类、身份、`present` 状态与顺序的唯一数据源；`g_appVms` 仅保存当前快照中 `AppId -> WinRT VM` 强引用，不再保存名称/原生分类/顺序。
- `ApplyPass` 数据流：
  1. 严格枚举 `CategorizedGroups` 原生分类、每个分类的 `CategoryId`、`g_getApps` 返回的 `IVector<IInspectable>` 及各磁贴的显示名称与 VM ABI；同时枚举本 DLL 已创建自定义分组中的磁贴（这些应用已从原生分组的 Apps 集合移出，必须作为当前存活应用观察，否则连续完整快照会误剪枝）。
  2. 构造 `AppSnapshot { AppObservation{name, nativeCat, vmKey} }` 与严格平行的 `obsVms`；`vmKey` 仅用当前 VM ABI 地址作当轮匹配键，不作为永久 AppId。
  3. 完整性校验全部通过（原生分类存在且非空、观察列表非空、无枚举异常、无不可读磁贴身份）后调用 `g_appRegistry.Update(snapshot)`；不完整快照记录 `[apply] incomplete snapshot (...)` 并直接返回，不调用 Update、不推进缺席计数、不替换 `g_appVms`、不执行分类同步。
  4. 校验 `observationIds.size()` 与 `snapshot.apps.size()`/`obsVms.size()` 一致，按 `observationIds[i]` 建立候选 `AppId -> VM` 映射并逐项验证（AppId 非 0、存在且 present、无重复 AppId、VM 非空且 ABI 与 `vmKey` 一致），验证通过后才 `g_appVms.swap(newVms)`。
  5. 将每个原生分类快照的观察索引转换为 `AppId` 列表；按 `PresentOrder()` 计算原生分类期望 AppId、按配置名称顺序 + `PresentOrder()` 补齐计算自定义分类期望 AppId；`SetGroupApps`/`CreateGroup`/`SyncCardItems`/`ReadGroupApps` 全部按 AppId 查找当前 VM。
- 旧 `struct AppReg`、`g_apps`、`g_appOrder` 及按名称查 VM 的逻辑已从 `w11cat.cpp` 彻底移除；`FindByNameFirst` 不在生产代码直接使用，改为本地 `FindPresentAppByNameFirstLocked` 等辅助函数（仅从 `PresentOrder()` 且 `present` 的记录中选择，支持旧菜单只知名称时的首实例兼容回退）。

### 3.2 改动文件

- `src/w11cat/w11cat.cpp`：接入 AppRegistry；重写数据引擎与 `ApplyPass` 完整快照采集/更新/VM 映射校验；迁移 `EffectiveDest*`、`DesiredAppsForCustom`（现 `DesiredAppIdsForCustomLocked`）、原生/自定义期望列表、`ReadGroupApps`、`SetGroupApps`、`CreateGroup`、`SyncCardItems`、`ShowAddAppsDialog`、`ShowRemoveAppsDialog`、`AddAppToCategory`、`HandleGridCtx`、`LogStateSummary`、`ResetRuntimeStateForInit`；保留 `keepFolders` 文件夹槽位处理与卡片 overflow stack 对象复用。
- `tools/build_zig.ps1`：正式 `$dllSources` 加入 `src/w11cat/model/app_registry.cpp`；**未加入** `category_model.cpp`。
- `src/w11cat/watch/expected_dll_hash.h`：由两阶段构建脚本重新生成，包含新 DLL 的 SHA-256（watcher 内嵌哈希同步更新，注入策略/ABI 未改）。
- `tests/unit_tests.cpp`：`TestAppRegistry` 扩充 21 项断言（见 3.4）。
- `docs/audit-stage2.md`：阶段 2 审查与实机验证记录。

### 3.3 兼容语义与阶段边界

- 配置 schema v2 未改，仍以显示名称作为 `appDest` / 自定义成员键；同名应用拥有不同 AppId 与独立 VM 引用，但显式名称配置作用于所有同名实例；无显式配置时原生分类回退按每个 `AppEntry.nativeCat` 分别计算。
- 自定义分类列表：按配置名称顺序收集所有当前存在的同名 AppId，同一 AppId 只加一次，再按 `PresentOrder()` 补齐其他匹配项；原生分类列表严格按 `PresentOrder()`，不按 `std::map<AppId>` 数值顺序。
- 对话框 `添加应用/移除应用` 按显示名称去重展示；旧菜单/上下文路径只知名称时使用第一个当前存在的同名实例兼容回退，不读取已缺席记录。
- `RegistryUpdate.renamed`、`removedNames`、新增/当前/剪枝数量只写日志做诊断；**未**调用 `ConfigMigrateAppRename` / `PruneConfigReferences`，也未编译/链接 `category_model.cpp`；剪枝不修改配置文件，后续由阶段 3 决定消费方式。

### 3.4 测试与验证

- `TestAppRegistry` 原有场景保持通过，新增 21 项断言覆盖：连续相同完整快照 AppId/顺序稳定、VM 重建保持 AppId、同 VM 改名事件、跨原生分类移动、同名应用跨分类独立 AppId/按实例原生回退与显式名称配置兼容、`vmKey==0` 名称+分类回退、缺席 1/2 轮重新出现计数清零且身份保留、连续三轮剪枝阈值、Clear 后重新扫描无旧状态残留、`observationIds` 与输入观察一一对应（含重名/`vmKey=0`）。
- 全套测试：`UNIT_TESTS pass=271 fail=0`、`SECURITY_TESTS pass=43 fail=0`、`WATCHER_TESTS pass=4 fail=0`、`BOOTSTRAP_TESTS pass=6 fail=0`、`INSTALL_TESTS pass=407 fail=0`、`LIFECYCLE_TEST PASS cycles=3 immediate=1`、`ALL_TESTS_PASSED`。
- 实机（目标 Win11 26300）使用本地临时测试包（新 DLL/watcher 与匹配哈希，未提交临时元数据）验证并通过：注入、原生分类卡片/列表、移入/移出自定义分类并重开保持、展开顺序、右键菜单、新建/重命名/删除/添加应用、overflow stack 与卡片预览、连续扫描 `apps=50 live=50 pruned=0`；测试后已卸载临时包并恢复原始配置与官方安装。详见 `docs/audit-stage2.md`。

### 3.5 遗留边界（阶段 3 待办）

- 同名真实应用样本在当前机器不存在，实机重名实例合并防护未覆盖（由模型测试与代码路径验证）。
- 不完整快照的各故障分支（分类 ID 读取失败、应用集合读取失败、磁贴名称不可读等）通过代码审阅与日志路径确认，未在真实宿主上注入故障强制触发。
- 重命名/剪枝事件的配置迁移与清理、CategoryModel 生产接入、UI/生命周期其他重复实现合并留待阶段 3+；本阶段未更新 `dist/`、`release/release.json`、README 或 Release 自动化，旧发布包校验与旧 dist 仍对应上一版二进制。

## 4. 阶段 3：CategoryModel 生产接入（已完成，2026-12-31）

### 4.1 模型边界与生产调用链

- 审查确认 `category_model.h/.cpp` 为无状态、WinRT-free 的纯模型：`EffectiveDestKey`/`EffectiveDestByName`/`DisplayNameForGroup`/`BuildDesiredState`/`AppListsEqual` 及配置变更纯函数；应用身份使用 `AppId`，仅在读取 schema v2 配置键与生成显示名时使用名称。
- 正式 DLL 编译源加入 `model/category_model.cpp`（不加入其他未验证模型）。`ApplyPass` 唯一入口：
  1. 阶段 2 完整快照采集与不完整快照保护保持不变；不完整快照不调用模型、不更新注册表/VM、不同步分组。
  2. 使用临时 `AppRegistry trial = g_appRegistry` 调用 `Update`，基于 `trial` 校验 `observationIds` 与 `AppId→VM` 映射；校验失败不提交注册表/VM，避免模型读到不一致状态；通过后一次性提交 `g_appRegistry = trial` 与 `g_appVms.swap(newVms)`。
  3. 构造 `NativeGroupSnapshot` 列表调用一次 `BuildDesiredState(g_cfg, g_appRegistry, nativeSnaps)`；`g_dirtyKeys` 直接使用其 `dirtyKeys`；原生分组按 `GroupPlan` + `AppListsEqual` 决定是否 `SetGroupApps(..., true)`（保留文件夹槽位）；自定义分组按 `desiredState.customGroups`（与 `cfg.customs` 同序）创建或比较 `(AppId, VM ABI)` 后增量同步。
  4. `DesiredAppIdsFor`/`SyncCardItems` 通过 `DesiredAppIdsForLocked` 调用 `BuildDesiredState`（单分组计划）取得期望 AppId 列表；`CurrentDisplayNameFor`/`UpdateCard` 使用 `DisplayNameForGroup`。
  5. `AddAppToCategory`/`RemoveAppFromCategory`/`CreateCustomCategory`/`DeleteCustomCategory` 改用 `ConfigAddAppToCategory`/`ConfigRemoveAppFromCategory`/`ConfigCreateCustom`/`ConfigDeleteCustom`；`ApplyRename`/`ApplyIcon` 未改。名称目的地查询（添加/移除应用对话框、原生菜单上下文）使用 `EffectiveDestByName`。
  6. 删除生产内联重复实现：`EffectiveDestForEntryLocked`、`EffectiveDestByNameLocked`、`DesiredAppIdsForCustomLocked`、`DesiredAppIdsForNativeLocked`、`FindPresentAppByNameFirstLocked`、`FindPresentAppsByNameLocked`。
- 线程安全：模型无状态，全部调用位于现有 `g_cfgMu` 递归锁内；注册表/VM 提交先于模型计算，失败的快照/映射不改变任何分类状态。
- 模型修复（生产接入暴露）：`EffectiveDestByName` 与 `ConfigAddAppToCategory` 改为只选择 `present` 同名实例（对齐阶段 2 规则，不再使用可能命中缺席记录的 `FindByNameFirst`）；`EffectiveDestByName` 遇到无效 `appDest` 时继续检查自定义成员归属。无效/过期 `appDest` 现统一规范化为空并回退下一优先级（较原生产直接使用原值更安全，已在测试固定）。

### 4.2 配置兼容性结论

- schema v2 未改（`appDest`/`customs[].apps` 仍以显示名称为键，`renames`/`icons` 不变，配置路径/序列化不变）。
- `ConfigMigrateAppRename` 与 `PruneConfigReferences` **未接入生产**：名称键下的自动改名存在同名/链式歧义，自动剪枝会在应用临时消失或卸载重装时误删用户配置；二者当前仅保留模型与单测，生产对 `RegistryUpdate.renamed/removedNames` 仅写诊断日志。后续若接入须单独设计冲突/备份策略。

### 4.3 改动文件

- `src/w11cat/model/category_model.cpp`：present-first 名称回退与无效 `appDest` 回退修复。
- `src/w11cat/w11cat.cpp`：CategoryModel 接入、临时注册表提交、重复实现删除。
- `tools/build_zig.ps1`：`$dllSources` 加入 `model/category_model.cpp`。
- `src/w11cat/watch/expected_dll_hash.h`：构建脚本自动更新为 `23d28154…252dd5cb`（watcher 因内嵌哈希变化重建，注入逻辑/ABI 未改）。
- `tests/unit_tests.cpp`：新增 `TestCategoryModelIntegration` 62 项断言。
- 文档：`docs/audit-stage3.md`、本节。

### 4.4 测试与实机验证

- `tests/run_tests.ps1`：`UNIT_TESTS pass=333 fail=0`（阶段 2 271，新增 62）、`SECURITY_TESTS pass=43 fail=0`、`WATCHER_TESTS pass=4 fail=0`、`BOOTSTRAP_TESTS pass=6 fail=0`、`INSTALL_TESTS pass=407 fail=0`、`LIFECYCLE_TEST PASS cycles=3 immediate=1`、`ALL_TESTS_PASSED`（exit 0）。
- 构建：`ZIG_BUILD_OK` DLL 830976 字节 `23d281544559f606d33e9b02d7df93ebf5d0ad2d1f17aea5282df517252dd5cb`；watcher 439808 字节 `562da3ae3c0d1343fab28dafee76c926b50d5aed54b99bfd6ebdea3e2aa2ed56`。
- `tools/verify_release.ps1`：1 项失败（watcher 内嵌哈希 vs 未更新的 `dist/`），因本阶段不更新 dist/release 且不伪造哈希；留待发布阶段统一刷新。
- 实机（Win11 26300，非管理员）使用本地临时包验证：新 DLL 注入、完整快照 50 应用、5 原生 + 2 自定义分类卡片与预览/overflow stack、移出自定义分类、移除应用、新建/重命名/删除自定义分类、关闭重开保持、连续扫描 `apps=50 live=50` 与 `nativeChanges=0`；右键菜单及原生「以管理员身份运行」等应用自带项显示正常（未执行实际提权启动）。测试后卸载临时包、恢复原始配置备份并重装官方 v1.0.1，临时文件已清理。

### 4.5 遗留边界

- 同名真实应用样本未实机覆盖（模型测试与映射校验覆盖）；不完整快照除初始 AllApps 指针不可用外未做真实故障注入；未重复展开分类截图与文件夹槽位验证（逻辑未改）；管理员启动未实际执行；改名/剪枝配置迁移未接入；`dist/`/`release.json`/README/Release 未更新，等待后续发布阶段。

## 5. 阶段 4：分类卡片槽位修复与核心 DLL 分层治理（进行中）

### 5.1 P0：分类卡片空白槽位与嵌套项目排列修复

- **根因**：原生 `group.Apps` 混有普通 `AllAppsTileViewModel` 与嵌套 `AllAppsSuiteViewModel`（套件/文件夹/组合项）；卡片预览中嵌套项表现为 `AllAppsSuiteTileViewModel`，>4 个有效项时第 4 槽是原生嵌套 `IObservableVector` 堆叠对象。旧 `IsTileClass` 不识别 `AllAppsSuiteViewModel`；`SetGroupApps(keepFolders)` 把嵌套项统一挪到最前；`SyncCardItems` 仅按普通 AppId 列表重建槽位，丢弃直接槽位中的 SuiteTile，且未更新原生堆叠内部项，导致含嵌套项的脏卡片少槽位/空白/堆叠内容陈旧。
- **修复**：新增 WinRT-free 纯模块 `model/card_layout.{h,cpp}`：
  - `MergeDesiredItems` 按期望 AppId 顺序合并普通磁贴，并将嵌套项按原间隔位置保留（不拆散、不扁平化、不丢失）；
  - `PlanCardLayout` 以「普通磁贴 + 嵌套项」有效项数计算槽位：≤4 项直接占槽，>4 项时前 3 项 + 原生堆叠对象（内部最多 4 项），无可用堆叠时退化为前 4 项。
  - `SetGroupApps` 改用合并规则并保持增量 diff；`SyncCardItems` 解析当前预览（展开堆叠内部项）→ 计划 → 复用并重写原生堆叠内容 → diff 更新顶层 ItemsSource；新增按卡片键的原生堆叠对象缓存并在 `ResetRuntimeStateForInit` 清空；未登记普通磁贴明确计数丢弃，不保留空槽。
  - 诊断日志变化时才输出：`[apply] native cat=.. items=.. apps=.. nested=..`、`[apply] group ... synced -> N items (a apps, n nested)`、`[card] sync key=... top=.. nested=.. overflow=.. overflowItems=.. (desired=..)`。
- **改动文件**：`src/w11cat/model/card_layout.h/.cpp`（新增）、`src/w11cat/w11cat.cpp`、`tools/build_zig.ps1`、`tests/run_tests.ps1`、`tests/unit_tests.cpp`（新增 `TestCardLayout` 24 项断言）、`src/w11cat/watch/expected_dll_hash.h`（构建自动更新）、`docs/audit-stage4.md`。
- **测试**：`UNIT_TESTS pass=357 fail=0`（+24）、`SECURITY_TESTS pass=43`、`WATCHER_TESTS pass=4`、`BOOTSTRAP_TESTS pass=6`、`INSTALL_TESTS pass=407`、`LIFECYCLE_TEST PASS`、`ALL_TESTS_PASSED`。
- **构建**：DLL `843264` 字节，SHA-256 `b0356e5ddc3282b8eda73e35c512b0b6a030bd53357a28e2a03227e44b9aafea`；watcher 随内嵌哈希重建（逻辑/ABI 未改）；`verify_release.ps1` 仍为阶段边界下 1 项预期失败（dist 未更新）。
- **实机**：Win11 26300 / StartMenu.dll 2610.22004.400.0：修复前 `开发人员工具`/`其他`/`娱乐(原生)`/`ai` 缺失嵌套槽位或空白；修复后上述卡片 4 槽紧凑（开发人员工具=2 应用+套件磁贴+堆叠；其他=3+堆叠4；娱乐=Game Bar+Steam 文件夹板+UU远程+堆叠；ai=3+堆叠）；打开原生「娱乐」内部显示正常（Game Bar 带子标签、Steam 文件夹板），点击 Steam 可进入并显示 Steam / Steam Support Center；右键移动 DeepSeek 出 ai 后堆叠与分组同步更新无空白/重复；未改动的分类不触碰。细节与未覆盖项见 `docs/audit-stage4.md`。

### 5.2 核心 DLL 分层子阶段 1：Platform 类型辅助与纯类规则

- 新增 `platform/winrt_class.{h,cpp}`（`ClassOfAbi`/`ClassOfObj`，仅依赖 WinRT Foundation，无状态）与 `model/startmenu_classes.h`（`IsTileClass`/`IsOverflowStackClass` 纯内联规则，离线可测）。
- `w11cat.cpp` 移除内联重复定义并以 using/命名空间调用；`SyncCardItems` 堆叠判断改用 `w11sm::IsOverflowStackClass`；依赖方向 `w11cat.cpp → platform/model`，无反向依赖/环。
- 构建源加入 `platform/winrt_class.cpp`；单测新增 `TestStartMenuClasses` 8 项 → `UNIT_TESTS pass=365 fail=0`，其余 security 43 / watcher 4 / bootstrap 6 / install 407 / lifecycle PASS；DLL `844288` 字节 `b38b58e656d1e0be805d69b9f5494812649bbb4913cd1344f7cf188ebcb930f0`；实机冒烟通过，无回归。

### 5.3 核心 DLL 分层子阶段 2：卡片同步模块（ui/category_card_sync）

- 新增 `ui/category_card_sync.{h,cpp}`：`CardSyncSnapshot`/`CardSnapshotProvider`/`SyncCardItems`/`ResetCardSyncState`；内部拥有原生堆叠对象缓存（`std::mutex` 保护）。
- `w11cat.cpp` 移除 `ClearVector`/`RewriteVectorItems`/`SyncCardItems` 与 `g_cardStackCache`，改为 `CollectCardSyncSnapshot`（`g_cfgMu` 内采集快照）+ `w11ui::SyncCardItems` 调用；`ResetRuntimeStateForInit` 调用 `w11ui::ResetCardSyncState()`。
- 依赖：`w11cat → ui/category_card_sync → model/card_layout + model/startmenu_classes + platform/winrt_class + core/log + model/app_registry`，无反向依赖/环；数据所有权仍在 `w11cat.cpp` 的 `g_cfg`/`g_appRegistry`/`g_appVms`/`g_dirtyKeys`（`g_cfgMu`），UI 模块仅操作 WinRT ItemsSource。
- 测试：`UNIT_TESTS pass=365`、security 43、watcher 4、bootstrap 6、install 407、lifecycle PASS、`ALL_TESTS_PASSED`；最终构建 DLL `846336` 字节 `05a593acc524fd6f955612af1ad808e2b523625d9df6f793593edc3faa7c8022`，watcher `439808` 字节 `2b77cce2b99c0dd8cd95edc37c1eeaf02e0e885dc910fd46334466d4ae3c9883`；实机冒烟通过（原生卡片同步日志一致、布局紧凑、自定义卡片堆叠板重新打开后完整显示、无失败日志）。`verify_release.ps1` 仍 1 项预期失败（dist 未更新，不伪造）。
- 阶段 4 提交：P0 `732b0a7`；分层 1 `7e83e67`；分层 2 见 HEAD。

## 6. 阶段 5：性能优化与长期运行稳定性治理（进行中）

### 6.1 阶段 5.0：现状审查与基线测量

- 新增默认关闭的可控诊断模块 `core/perf_stats.h`、`core/perf.h/.cpp`（通过 `<dataDir>\perf.enable` 开关、`perf.reset`/`perf.dump` 控制，QPC 单调计时，聚合样本与资源计数；不写逐条日志，不改变默认生产调度）。
- 在 `w11cat.cpp`、`ui/category_card_sync.cpp`、`platform/winrt_class.cpp`、`ui/image_loader.cpp` 加入仅启用时生效的诊断打点；单元测试新增 `TestPerfStats` 13 项 → `UNIT_TESTS pass=378 fail=0`，其余 `SECURITY 43 / WATCHER 4 / BOOTSTRAP 6 / INSTALL 407 / LIFECYCLE PASS / ALL_TESTS_PASSED`。
- 基线（Win11 26300 / StartMenu.dll 2610.22004.400.0，菜单可见稳态 60s）：`tick.total` 230 次，avg 3.70ms、P99 4.52ms、max 4.95ms（UI 忙碌约 1.42% 单核）；`visual.total` 786.3ms/min；`updateCard.tree` 275.9ms/min（79,120 节点/min，49.1 节点/卡，占 `updateCard` 70.7%）；脏卡同步 1150 次/min 全部无写入；`desired.card` 1150 次 47.2ms/min；`winrt.class_obj` 97,716 次/min 55.9ms/min；`apply.total` 57 次/min 19.85ms/min。
- 资源基线：启动后隐藏 Private 88.0MB / WS 117.9MB / Handles 1198 / Threads 88 / GDI 1；可见稳态 86.7MB / 117.6MB / 988 / 28 / 1；使用右键菜单后 95.2MB / 129.8MB / 1034 / 24 / 44，关闭菜单 15s 后保持约 95.0MB / 129.5MB / 1031 / 23 / 44（待长时浸泡判定有界缓存或泄漏）。
- 审查发现的主要稳定性风险：堆叠读取失败后继续部分结果（R1）、顶层 ItemsSource 清空重建异常不安全（R2）、堆叠 try_as 失败误判无堆叠（R3）、stack 缓存生命周期（R4）、重复初始化窗口事件 token 未撤销（R5）、Reset 跨线程清理 XAML 对象（R6）、GDI/内存未回落（R11）等，详见 [docs/audit-stage5.md](audit-stage5.md)；5.1 优先优化实测最大的 `UpdateCard` 视觉树扫描（P1），5.2 处理 R1~R3 等异常恢复与生命周期问题。
- 阶段 5.0 诊断与基线提交见阶段 5 最终提交清单（最终报告中填写 SHA）；`dist/`/`release/` 未更新、未伪造发布哈希。

### 6.2 阶段 5.1：首项性能优化（卡片视觉树弱引用缓存）

- 选择 5.0 实测最大热点 `updateCard.tree`（275.93ms/min，79,120 节点/min）；新增 `WeakUiRef` + `CardTreeCacheEntry`（card/label/badge/rootGrid 弱引用，无强引用泄漏），按分类 key 缓存；每 tick 校验 card ABI 与元素挂载关系（`GetParent` 链），`ApplyTpl_Hook` 按 key 失效、`ResetRuntimeStateForInit` 清空；仅在字体/可见性变化时写 UI。
- 可见稳态 60s 前后对比：`tick.total` 850.58→560.91ms（-34.0%，avg 3698→2428µs，P99 4519→3046µs），`visual.total` 786.28→499.32ms（-36.5%），`updateCard` avg 242.46→70.60µs（-70.9%），`updateCard.tree` 275.93→0ms（缓存命中 1617/1617，节点访问 79,120→0）；稳态仍无写入（`card.changed=0`、`itemsWrite=0`、`group.set=0`）。
- 实机：卡片 4 槽/嵌套/overflow 显示一致；重命名 `ai`→`2ai` 在 100% 缓存命中下正确更新标签；宿主重建窗口出现 6 次 miss/invalid 后缓存自动重建，画面正常。
- 构建：DLL 962560 字节 `4ba1b2e88e980dfbfc9067afa734260d0a7697422ad16fd8e22460bbfd2110c1`；watcher 439808 字节 `b88e0482c465a22ba35619ee425d2ea5401e168cb9defb590d262625670b4b7e`；测试 378/43/4/6/407/lifecycle PASS / `ALL_TESTS_PASSED`。细节见 [docs/audit-stage5.md](audit-stage5.md) 第二节。

### 6.3 阶段 5.2：卡片同步异常恢复与生命周期修复

- R1/R2/R3/R4：`ui/category_card_sync.cpp` 堆叠读取失败（异常或非向量）立即放弃本次更新并保留旧状态；堆叠对象无法访问不再把 >4 项退化；顶层 ItemsSource 与堆叠内部项改为增量 `SyncVectorItems`（ABI 比较、增删移动、异常增量回滚，不整体清空），顶层失败时回滚堆叠内容；`ForgetCardSyncKey` 在删除自定义分类时清理堆叠缓存。
- 构建：DLL 966656 字节 `0d0a18f3bffdeeeca02d57938df023c6b8a101974b1763ad9a6835afc8cfed1c`；watcher 439808 字节 `ee67e8d3bb6ac88c524f5ad366df21e4815e49cbc4f4293df5c5928dd43f43b0`；测试 378/43/4/6/407/lifecycle PASS。
- 实机移动 `DeepSeek Harness` 成功，`card.changed=2`、`card.unchanged=1428`、无 fail/异常；`card.itemsWrite` 从 1953µs/次 降至 avg 619µs、max 758µs。
- R5：`w11cat.cpp` 保存窗口/CoreWindow 事件 token，新增 `RevokeWindowEventsOnThread` 在卸载 UI 清理时撤销并释放引用；`ResetRuntimeStateForInit` 不再直接清标志，避免同进程重初始化重复注册。构建 DLL 967680 字节 `e1fc32d35910de90ae601c0503cb01681a8b51f8c48c099e6209eee677e23f7b`，watcher `80beae631b3fc2a1ba493e6bf4ed01f78207e31290590e10f4ba0ca1a557c2c5`；测试 378/43/4/6/407/lifecycle PASS；实机安装后窗口事件正常注册、开合与卡片正常。R6 与 R11 留待 5.3 验证/说明。

### 6.4 阶段 5.3：压力、启动竞态修复与兼容性

- 重复开关 100 次：41.85s，打开/关闭失败 0/0，宿主持久存活且模块加载，日志坏行 0，卡片修正日志 241、分组重建 160；结束后卡片紧凑无空白。
- 资源归因：100 次开关后宿主 Private +~43MB；空自定义配置（dirty=0、无卡片/分组修改）同样 +45MB；停止 watcher 的纯原生宿主（未加载 `w11cat.dll`）同样由 88.9→131.8MB（+43MB），证明增长来自 Windows 11 26300 原生开始菜单宿主而非插件；关闭菜单后 20s 不回落。
- 分类/配置压力：11 组配置（移动、增减、嵌套/overflow 8 应用大组、两自定义大组、重命名、删除且 appDest 残留引用、恢复原始）每轮重启宿主检查注入/配置加载/完整快照/卡片同步；发现真实启动竞态：Toolhelp 偶发读到 `StartMenu.dll modBaseSize=0` → `supported=0` → 跳过全部 Hook。修复 `QueryStartMenuModuleSizeOnce`（`K32GetModuleInformation` 兜底）+ `ProbeStartMenuModuleInfo` 重试（20×25ms），提交 `2eb0187`；修复后多次 11 轮压力通过（`started=11 failed=0 badLines=0`），`supported=0` 不再复现。启动早期 AllApps/分类尚未就绪导致的 `incomplete snapshot` 按既有保护安全跳过并在约 1s 内恢复，不当作应用消失。
- 宿主重启（多次）/Explorer 重启：新宿主成功注入（`w11cat.dll` loads）、`[life] running`、窗口事件安装、配置/卡片/嵌套显示正常；宿主重启后进程内存回到约 89MB 基线。
- 30 分钟浸泡（30 轮交替打开菜单/点击「其他」卡片展开/收起/关闭）：操作失败 0、坏日志 0、`card.changed=93`、`card.unchanged=11392`、`treeCacheHit=15834`、`treeCacheMiss=Invalid=210`、`exceptions.unknown=0`、`card.fail.*=0`；`cache.stack=4`、`dirty=5`、`registry=50` 恒定；Private 89.3→95.3(5m)→104.6(15m)→111.4(25m)→114.1MB(30m)，Handles 957→1004、Threads 20→32、GDI 15 恒定、USER 33→44；增长逐段放缓且与宿主重建/打开分类弹层相关，未发现插件自有容器/句柄无界增长，宿主未回落内存列为已知系统限制。
- 兼容性实测算子：Build 26300、StartMenu.dll 2610.22004.400.0、100% DPI（96）、单活动屏幕 1680×1050、非管理员；125%/150% DPI、多显示器、其他 Windows build、管理员会话、真实 XAML 同进程卸载撤销未验证（不泛化兼容）。

### 6.5 阶段 5.4：最终验收

- 全量测试：`UNIT_TESTS pass=378 fail=0`（+13）、`SECURITY_TESTS pass=43`、`WATCHER_TESTS pass=4`、`BOOTSTRAP_TESTS pass=6`、`INSTALL_TESTS pass=407`、`LIFECYCLE_TEST PASS cycles=3 immediate=1`、`ALL_TESTS_PASSED`。
- 最终正式构建：DLL 967680 字节 SHA-256 `c4a8caf0300af44a3b0edda5db81c8a0969e0f3d9e37f49ed77c9ab83a7e46d9`；watcher 439808 字节 SHA-256 `490243efd85a6ae4f1e072a52df971cbe30c0921324ef4d507cd42480d3622ca`；`expected_dll_hash.h` 一致。
- `verify_release.ps1`：1 项预期失败（watcher 内嵌新哈希 vs 未更新的 dist）；未更新 `dist/`/`release/`、未伪造哈希。
- 阶段 5 提交：`d5dfe07`（5.0 诊断/基线）、`0affbd6`（5.1 树缓存）、`ade25e7`（5.2-A 卡片异常恢复）、`f09faf9`（5.2-B 窗口事件撤销）、`2eb0187`（5.3 启动竞态修复）、最终文档提交见 HEAD；推送 `origin/master` 并以 `git ls-remote` 核验一致。GitHub Actions 未配置/未运行，不宣称通过。
- 完整报告见 [docs/audit-stage5.md](audit-stage5.md)。


## 7. 阶段 6：安装产品化、可信分发与工程收尾（2026-12-31）

### 7.1 安装链路与可信分发

- 放弃 GitHub Release 安装路径：README 一键命令（CMD 粘贴）从固定 tag `v1.1.0` 下载 `dist/bootstrap.ps1`（GitHub raw 主备用、GitHub 官方 Contents API 次级备用），校验命令内嵌的固定 SHA-256 后以文件方式执行（不使用表达式求值执行远程内容）。
- 新增离线 RSA-2048（PKCS#1 v1.5 + SHA-256）签名发布清单：`dist/release-manifest.json/.sig`，签名覆盖版本、源码提交、ZIP 名称/大小/SHA-256、DLL/watcher 大小/SHA-256、keyId；私钥保存在仓库外维护者目录（不入库/不分发/不入 CI），`tools/sign_release.ps1` 拒绝仓库内密钥并核对 `release/public-key.xml`；公钥指纹 `c3c955d1…`，keyId `w11cat-release-2026-rsa2048`。
- `dist/bootstrap.ps1` 由 `tools/bootstrap.template.ps1` + `tools/make_bootstrap.ps1` 生成，内置公钥、keyId、期望版本 `1.1.0`、源码提交 `5c3416a…` 与源列表；先验清单签名（失败关闭），再校验字段（产品/版本/提交/keyId/ZIP 名/大小/哈希/二进制哈希），再下载 ZIP 校验大小/SHA-256，再安全解压（条目/单文件/总大小上限、拒绝路径穿越/绝对路径/盘符/反斜杠/符号链接/根目录外条目），再核对解压 DLL/watcher/`release.json`，最后仅执行固定路径 `w11cat-1.1.0\tools\install.ps1`。
- 多源失败切换：顺序为已配置国内镜像（**当前 0 个，未部署**）→ GitHub raw → GitHub Contents API；每源最多 2 次；签名/字段/大小/哈希/结构/产物任一失败仅换源，不降校验；全部失败停止并清理临时目录。拒绝明文 HTTP、未知代理与 TLS 降级。

### 7.2 版本/元数据/分发产物统一

- 仓库根 `VERSION=1.1.0` 为唯一版本来源：`build_zig.ps1` 生成 `build/version_gen.h` 供 DLL 日志输出 `w11cat v1.1.0 attach`（无新增导出/无 ABI 改动）；`install.ps1` 读取包内 `VERSION` 并校验 `release/release.json`；`make_release.ps1` 从 `VERSION` 生成清单/ZIP/元数据；`verify_release.ps1` 校验 README 展示版本。
- `release/release.json` 移除 GitHub Release 语义（`releaseTag`），记录 `sourceCommit`、`sourceTreeClean`、工具链、DLL/watcher 哈希、`distribution`（模式/tag/bootstrap 哈希/源/镜像/keyId）；`signature` 仅描述 Authenticode 未签名状态，不混淆离线清单签名。
- `tools/make_release.ps1`：`-Final` 强制源码路径（src/tools/tests/VERSION）工作树干净且与 `-SourceCommit` 一致、build 与 dist 一致、`expected_dll_hash.h` 一致，并强制真实签名；生成确定 ZIP（固定时间戳）并同步到 `dist/`、`SHA256SUMS.txt`、`release.json`、bootstrap、签名清单。
- 修复发布产物 CRLF 缺陷：PowerShell `ConvertTo-Json` 的 CRLF 被 git 归一化为 LF，导致提交/远端清单与本地签名输入不一致；改为规范 LF、`gitattributes` 的 `-text` 与 `verify_release.ps1` 无 CR 检查。修复后远端 `v1.1.0` 的 bootstrap/清单/签名/ZIP 哈希与本地一致且远端签名验证有效。
- `tools/verify_release.ps1` 全链校验通过 `VERIFY_OK`（替代旧版仅 dist 校验），未删除检查项或伪造哈希。

### 7.3 安装/升级/卸载体验与安全

- 新增 `Compare-W11CatVersion` / `Get-W11CatInstallTransition` 纯函数：全新安装/升级/同版本重装/降级判定；安装器默认阻止降级（需显式 `-AllowDowngrade`），升级/重装保留用户配置。
- 安装器输出安装摘要（版本、安装目录、下载源、SHA-256 与源码提交、注入器/注入结果、日志与卸载入口）；bootstrap 传入已验证源；卸载输出已安装版本与数据保留/删除结果。
- 阶段 1 事务恢复/回滚、watcher 身份停止、不可确认归属文件/进程不误删等机制保持不变。
- 测试基线提升：`UNIT 378 / SECURITY 43 / RELEASE_TRUST 37 / WATCHER 4 / BOOTSTRAP 42 / INSTALL 417 / LIFECYCLE PASS / ALL_TESTS_PASSED`；新增 `test_release_trust.ps1` 37 项、重写 `test_bootstrap.ps1` 42 项（签名/字段/篡改/密钥/大小/哈希/路径穿越/额外脚本不执行/产物不符/多源切换/失败清理/退出码透传）。

### 7.4 最终构建与实机验证

- 最终源码提交 `5c3416a7c79ec6a533f8315f8049b888666b8d27`；最终分发提交/标签 `v1.1.0` = `7b00121d4c769fc990377d5baa23531adcc638d3`。
- DLL 967680B `82e6997e…`；watcher 439808B `505d1967…`（连续两次构建哈希一致）；ZIP 860235B `cd54a22d…`；bootstrap 16886B `eb5d054c…`；清单 1292B `ccfeba89…`；签名 345B `03f20360…`；`expected_dll_hash.h` 与 dist/ZIP 内 DLL 一致。
- 实机（Win11 26300 / StartMenu 2610.22004.400.0 / 100% DPI 单屏 / 非管理员）：本地可信 bootstrap 完成 1.0.1→1.1.0 升级、同版本重装、默认降级阻断、`-Unattended -KeepData` 卸载（配置保留）、重装；100 次开关 46.5s `failOpen=0 failClose=0 logBad=0`；StartMenu 宿主与 Explorer 重启后自动注入；README 原样命令经 cmd 实际执行成功（本环境 raw TLS 被阻断→自动切换 GitHub API 备用源，校验 hash/签名/ZIP 后安装 v1.1.0，sourceCommit 与产物一致，watcher 启动并注入）；用户配置全过程保留/未改动。
- 已知限制：国内镜像未部署（外部依赖）；GitHub raw 在当前网络被阻断，仅 API 备用实测（未认证 60 次/小时/IP，Contents 文件约 1MB 上限，当前 ZIP 860KB 接近上限）；GitHub Actions 因令牌缺 `workflow` scope 未启用（工作流副本 `ci/github-workflows/ci.yml`，无实际 Actions 运行记录）；未做 Authenticode 签名；125%/150% DPI、多显示器、其他 Windows build 未验证。
- 详细报告：[docs/audit-stage6.md](audit-stage6.md)。阶段 6 提交：`54fd184`、`1532da5`、`050dfaf`、`96cb0a1`、`7a8e2b3`、`a94f965`、`5b8ccdb`、`ccd601d`、`f44b5cd`、`bb15946`、`a5e4774`、`ba8c9bc`、`9bc1ffd`、`5c3416a`、`f090417`、`7b00121` 及最终文档提交；远端 `origin/master` 与 `v1.1.0` 已推送并核验。
