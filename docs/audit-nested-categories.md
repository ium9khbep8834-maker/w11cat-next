# 嵌套分类系统根因审计与重构设计

日期：2026-12-31  
审计对象：`F:\win11cat` 旧仓库 `7cbd4c9`（基于阶段 6 v1.1.0）  
审计方式：Win11 26300 实机运行 v1.1.0 + 代码路径逐层核对（`w11cat.cpp`、`model/category_model.*`、`storage/config_store.*`、`ui/category_card_sync.*`、原生 Start Menu Group/Suite 对象机制）

## 1. 结论摘要

当前分类系统**不是树，而是单层扁平列表**：

- `CustomCategory` 只有 `id / name / apps` 三个字段，没有 `parent`、没有子节点顺序、没有深度概念。
- 所有自定义分类都被 `ApplyPass` 直接 `Append` 到原生 `CategorizedGroups` 向量，全部是根级卡片；原生类别 `cat:N` 也只能位于根级。
- 配置里每个应用只有一个扁平目标键（`appDest[appName] = "custom:<id>" | "cat:<N>" | "none"`），没有"分类路径"。
- UI 没有任何"进入子分类"的页面/面板：`OnCategoryOpened` 只展开当前原生组的磁贴，不能渲染子分类；管理模式只有针对根级卡片的扁平右键菜单。
- 因此"分类内创建分类"不是某个按钮坏了，而是**数据模型、操作接口、配置 schema、持久化迁移、UI 导航与原生对象适配五个层面都没有树形概念**。任何只补一个菜单项或特殊判断的改法都无法支持多层、跨层移动、子树删除和无孤儿保证。

## 2. 现有实现盘点

### 2.1 数据模型（`storage/config_store.h` / `model/category_model.*`）

```cpp
struct CustomCategory {
    std::wstring id;                 // 稳定 ID
    std::wstring name;
    std::vector<std::wstring> apps;  // 该分类内应用显示名（有序）
};
struct Config {
    std::vector<CustomCategory> customs;          // 扁平列表，顺序即根卡片顺序
    std::map<std::wstring,std::wstring> renames;  // 仅 cat:N 使用
    std::map<std::wstring,std::pair<std::wstring,std::wstring>> icons;
    std::map<std::wstring,std::wstring> appDest;  // appName -> 单层目标 key / "none"
};
constexpr int kCurrentConfigVersion = 2;
```

- 解析：`ParseConfigFields` 只读 `customs[].{id,name,apps}`，上限 64 个自定义分类；无父节点、无环检测、无层级。
- 归属计算：`EffectiveDestKey` = `appDest` 非空且规范化有效 → 否则第一个包含该名称的 custom → 否则 `cat:<nativeCat>`；`NormalizeDest` 只认 `cat:<N>` 或已存在的一级 `custom:<id>`，不处理树路径/祖先。
- 配置变更：`ConfigCreateCustom` 直接 `push_back` 到根列表；`ConfigDeleteCustom` 删除单个 custom 并清掉指向它的 `appDest`（应用"恢复原生"）和 icon；无"提升子节点/递归删除"策略；无移动分类函数；无分类排序函数；无应用顺序 API（顺序只由 `customs[].apps` 附带排序，且只是该分类内的显式顺序）。
- `DisplayNameForGroup`/`ListCategories` 均只按单层键工作；无路径拼接、无祖先/后代判断。

### 2.2 原生分组与 `ApplyPass`

`w11cat.cpp`：

- 每个一级原生类别来自 `CategorizedGroups` 里的 `StartMenu.AllAppsGroupViewModel`（`CategoryId >= 0`）。
- 每个 `cfg.customs` 都经原生工厂 `CreateGroup(name, appIds)` 创建一个新的 `AllAppsGroupViewModel` 并 `vec.Append(grp)`（`ApplyPass` 第 3 步），因此**所有自定义分类都是根卡片**；`g_customGroups`/`g_customPtrToKey` 是 `key -> 原生组对象` 的一级映射。
- 第 2 步"删除自定义组"仅以 `FindCustomByKey` 判断是否存在，无法表达"降为子分类但保留内部应用"。
- 原生组应用同步：`SetGroupApps` 把普通磁贴映射为 `AppId`、Suite/文件夹等嵌套对象作为不透明项保留；只能表达"应用磁贴 + 不透明原生 Suite"，没有"子分类卡片"这一项类型，`AllAppsGroupViewModel` 也不能作为 `IAllAppsItemViewModel` 放进展开面板。
- 应用注册表观测（`AppRegistry`）来自两类来源：原生组普通磁贴、`g_customGroups` 里自定义组的普通磁贴。若某应用被移动到嵌套分类后不再出现在任何原生/自定义组中，会被 `AppRegistry` 判定为 absent 并最终 prune；因此**嵌套分类必须仍以某种"隐藏原生组"维持其应用 VM 观测**，不能简单从内存中移除。

### 2.3 UI 入口（对话框/菜单）

- `ShowNewCategoryDialog()` 没有父分类参数，创建始终调用 `CreateCustomCategory(nn)` → `ConfigCreateCustom(g_cfg,id,name)`（根级）。
- `AppendCategoryActions` 对任意卡片追加的 `新建分类…` 同样调用 `ShowNewCategoryDialog()`（根级）；没有"进入子分类/返回父级/路径"界面。
- 右键磁贴的 `AppendMoveTargetItems` 遍历 `ListCategories()`（全根级、混合原生与 custom 的扁平列表），目标名字并列显示，无层级/同名区分；"移回根目录"只能靠移动到某个原生类别（或清空自定义归属），没有显式根/恢复语义。
- `ShowDeleteDialog` 文案固定"应用将恢复到系统原有分类"；没有子分类概念，故没有提升/递归策略可选择。
- `ShowCardMenu` 只根据卡片（根级组）弹出；二级分类没有卡片，自然没有入口。
- 原生 `OnCategoryOpened` 展开面板只消费本组 `Apps` 的 tile VM（包括原生 Suite/文件夹），不消费 `AllAppsGroupViewModel`，无法直接显示子分类卡片。

## 3. 场景复现与根因定位

### 场景 A：A 内创建 B，B 内放应用并管理

- 现状：在分类 A 卡片右键 → `新建分类…` → 实际调用 `ShowNewCategoryDialog()` 创建的是**根级**分类 B（`ConfigCreateCustom` 无 parent）；`ApplyPass` 将 B 也 `Append` 到 `CategorizedGroups`，开始菜单出现第二张根卡片而不是 A 的子分类。
- 结果：B 不位于 A 内；不存在进入 B 的层级 UI；管理 B 内应用时只能按根卡片方式操作，无法体现父子路径或与 A 的嵌套关系。
- 根因：数据模型无 parent；操作接口无 parent 参数；UI 无树浏览；原生组一律根级物化。

### 场景 B：A → B → C → D 多层

- 现状：`Config` 只允许单层 `customs[]`；没有 parent/children；`BuildDesiredState` 把所有 custom 当同级计划；`ApplyPass` 全部追加为根卡片；`ListCategories` 返回扁平列表。
- 结果：无法创建或持久化 C/D 层级；即使手工写入未知字段也会被 v2 解析忽略并在下次保存丢失；UI 没有路径/返回/子分类容器。
- 根因：模型、schema、原生物化、UI 全链路缺少层级。

### 场景 C：分类内部创建新分类

- 现状：入口只存在于根级卡片菜单和空白区菜单；两者都创建根级分类。没有"在当前分类内创建"的入口或语义；在分类内部视角（原生展开面板）没有右键新建分类能力。
- 根因：`ShowNewCategoryDialog`/`ConfigCreateCustom` 无父级上下文；无浏览/导航容器承载"当前分类"状态。

### 场景 D：应用 根 → A → B → C → 根

- 现状：`appDest` 只支持"当前 key"单值；单层 A/B 之间移动可用，但不存在 B→C 的嵌套节点；从自定义分类移回根只能通过移动到某个原生分类（或清空 override 回到原生的隐式行为），没有显式"恢复到系统原分类/根"操作；应用排序对原生分类不可配置（原生按注册表顺序），仅自定义可通过 `apps` 显式顺序但无 UI 上下移动。
- 根因：单层目标键 + 无树操作 API + 无应用顺序配置 + 无完整目标选择器（含路径/根）。

### 场景 E：删除中间层分类

- 现状：`ConfigDeleteCustom` 只删除当前 key：移除自身 custom、删除 `appDest == key`（这些应用恢复原生）、删除自身 icon。由于没有 children，无法讨论子分类；若将来简单加 parent 后再删中间层，子分类会变成 parent 指向不存在节点的孤儿；直接递归删又可能默默丢应用/配置。
- 根因：缺少明确的删除策略（提升到父级 vs 递归删除）和树一致性校验；无孤儿/环检测。

## 4. 根因分层归纳

| 层面 | 缺陷 | 影响 |
|---|---|---|
| 数据模型 | `CustomCategory` 无 `parent`/排序；Config 无树；单一扁平 `appDest` 无路径 | 无法表示任意深度、同名不同父、移动子树、稳定路径 |
| 操作接口 | 仅 create(root)/delete(flat)/add-remove-rename；无 `CreateSub`/`MoveCategory`/`DeletePolicy`/`MoveAppToRoot`/`Reorder` | 任何 UI 都只能做单层操作 |
| 持久化 | schema v2 扁平、无迁移备份、未知字段静默丢弃、无树校验/深度保护/环检测 | 旧配置迁移与深层树数据完整性无保障 |
| UI/交互 | 只有根卡片菜单与原生展开面板；无导航/路径/返回/子分类列表/管理页 | 用户无法进入子分类或在其内管理应用 |
| 原生适配 | 所有 custom 直接 Append 为根组；原生展开只渲染 tile；隐藏节点会丢 AppRegistry 观测 | 树节点没有可用的原生表现；直接隐藏会导致应用被 prune |

## 5. 重构设计（阶段 C/D/E 实施依据）

### 5.1 数据模型（schema v3）

在 `CustomCategory` 增加 `std::wstring parent`（`""` 根、`"cat:<N>"` 原生分类、`"custom:<id>"` 自定义分类）；`Config` 增加 `appOrder`（`map<groupKey, vector<appName>>`，用于任意分类的应用显式顺序）；`customs` 向量顺序同时作为同级子分类顺序。**唯一权威关系**：父子关系只存 `parent` 指针，children 每次由 `customs` 顺序派生，不维护第二套 children 列表。

新增纯模块 `model/category_tree.h/.cpp`（不依赖 WinRT，纳入离线和 DLL 构建）：

- `kMaxCategoryDepth = 256`（安全上限；1/2/5/10/50/100 层正常，超过返回明确错误而不递归爆栈；遍历一律用显式栈/队列迭代）。
- `ValidateTree(cfg)`：检查重复 ID、非法 ID/name、非法 parent、父节点不存在、自指、环、超深；返回问题列表，不修改输入。
- `NormalizeTree(cfg)`：幂等修复——重复/非法 ID 丢弃并记录日志；未知父/祖先不存在/环的节点移动到根（保留原数据并输出明确 warning）；同一节点的子节点顺序保持 `customs` 中相对顺序。
- 查询：`RootKey()`（空串代表根）、`IsRoot(parent)`、`ParentOf(cfg,key)`、`ChildrenOf(cfg,parent)`（含根级顺序，根级 = 原生类别 + parent=="" 的 custom；原生类别只读）、`PathKeys(cfg,key)`、`PathLabels(cfg,key)`、`IsDescendant`、`DepthOf`、`AllCategoryTargets(cfg, includeRoot)`（带路径标签的扁平目标列表，供移动应用 ComboBox）。
- 写操作（全部先完整校验，失败不修改 cfg；成功返回结构化结果）：
  - `CreateCustomUnder(cfg,id,name,parent)`：父必须为根/现有分类；重名同父自动加后缀或拒绝（由调用方决定；模型保证 sibling 唯一显示名可选）；ID 唯一。
  - `RenameCustom(cfg,key,newName)`：只改 name，ID/key 不变。
  - `MoveCustom(cfg,key,newParent)`：目标合法（根或现有分类、非自身、非后代），禁止形成环；仅改 parent 并按目标兄弟末尾定位 `customs` 顺序；子树完整保留；失败返回错误且不产生半更新。
  - `ReorderCustomAmongSiblings(cfg,key,delta)`：在同父子序列内调整顺序。
  - `DeleteCustomPromote(cfg,key)`：把直接子分类的 parent 改为被删节点的 parent（保持子树），把直接应用归到父级（父为 custom 则追加到父 apps/设置 appDest；父为 cat:N 设置 appDest=cat:N；父为根则清除 appDest 恢复原生）；删除自身 custom/icon/renames? (custom 无 rename)；无孤儿。
  - `DeleteCustomRecursive(cfg,key)`：迭代收集整棵子树，删除全部节点；所有归属这些节点的应用清除 override 恢复原生；清理对应 icons/appOrder；记录删除数量。
  - `RestoreAppToRoot(cfg,app)`：清除所有 custom.apps 与 appDest（回到系统原分类）；`MoveAppToCategory(cfg,reg,app,targetKey)` 统一处理 custom 目标（追加到目标 apps + appDest）、原生目标（按现有规则 own native 清除 override，否则设置 appDest）、`none`；保证一个应用只在一个目标、无重复成员。
  - `MoveAppInCategory(cfg,app,key,delta)`：对 custom 调整 `c.apps`；对任意分类同步 `appOrder[key]`，实现上移/下移；越界为 no-op。
- 一致性不变量：每个节点最多一个父；无环；每个应用至多一个有效目标；node ID 唯一；移动保留子树；重命名不改 ID；序列化往返等价；失败原子；删除无孤儿；同名不覆盖。

### 5.2 配置迁移（`storage/config_store.*`）

- `kCurrentConfigVersion = 3`；v1/v2 配置读入视为所有 custom `parent=""`、无 `appOrder`，保留现有 `customs/apps/renames/icons/appDest`；`appDest` 指向有效 custom key 可继续工作；清除无效/悬空引用时先记录日志。
- 解析 v3：`customs[]` 新增可选 `parent`（缺省 `""`）、新增可选 `appOrder` 对象；严格键/长度/数量上限（custom 节点上限提高，例如 512；深度 256；appOrder 条目上限与 appDest 同量级）；载入后调用 `NormalizeTree`。
- 迁移备份：`LoadConfigLocked` 发现 `version < 3` 时，在首次迁移加载前创建一次性备份 `config.json.v<old>.bak`（不覆盖已有备份），日志记录 `migrated v2 -> v3`、修复/丢弃的异常节点、未知顶层字段名（明确日志，不静默）；原文件在用户首次配置变更保存前保持不变（原子写 + 失败保留原文件），多次启动迁移结果幂等。
- 保存：原子写入 v3（临时文件 + 替换），保留既有权限/失败保护；`config.json.corrupt.bak` 与只读模式（更高版本）行为保持。
- 新字段 `appOrder` 仅保存非空顺序；反序列化时校验 group key 合法、app 名长度/重复。

### 5.3 原生 Start Menu 适配

- **根级物化**：只有 `parent==""` 的 custom 与原生类别显示为开始菜单根卡片；嵌套 custom 不进入 `CategorizedGroups` 可见部分（从根卡片向量移除/不追加）。
- **观测保持**：为每个 custom 节点（含嵌套）维护原生 `AllAppsGroupViewModel` 对象作为应用 VM 容器，但仅根级节点 `Append` 到 `CategorizedGroups`；嵌套节点作为"隐藏组"仅由 `g_customGroups` 持有并参与 `ApplyPass` 观测与 `SetGroupApps` 同步。这样移动应用进嵌套分类后不会从 `AppRegistry` 消失，移回根级时直接恢复卡片。
- **宿主重建**：当 `CategorizedGroups` 向量指针变化（原生宿主重建）时清理旧自定义组缓存并按新向量重建所有节点（根的追加到新向量，嵌套的保持隐藏）。
- **卡片预览**：`BuildDesiredState` 仍为所有节点生成计划（嵌套节点保留 appIds/顺序供浏览器与隐藏组使用）；`dirtyKeys` 覆盖根级与涉及归属变化的节点；嵌套节点无卡片，不触发 `UpdateCard/SyncCardItems`；根级卡片 4 槽/Suite/文件夹/overflow 逻辑保持阶段 4/5 行为不变。
- **应用顺序**：原生/自定义组 `SetGroupApps` 使用模型给出的顺序（custom 用 `c.apps`，native 用 `appOrder` 优先 + 注册表顺序兜底）。

### 5.4 UI 交互（适配方案）

原生展开面板无法承载子分类卡片（只消费 tile/Suite 项），采用"原生根卡片 + w11cat 分类管理面板"的适配方案（Panel 使用宿主进程内原生 XAML `ContentDialog`，真实显示在开始菜单窗口内）：

- 入口：
  - 根卡片右键菜单新增「管理此分类（子分类 / 应用）…」；
  - 空白区域右键菜单新增「分类管理…」（从根视图打开）；
  - 保留原有「打开分类」原生展开（显示本分类直接应用/原生 Suite）。
- 面板结构（单 ContentDialog 内动态重绘，不开启嵌套 ContentDialog）：
  - 路径栏：`全部 › A › B › C`；根可进入任意根级分类；子分类行点击进入，提供"返回上一级"；
  - 当前分类操作（仅 custom 节点）：重命名、图标、移动到其他父级（候选排除自身及后代）、同级上移/下移、删除（两种明确策略：默认"删除此分类并提升子分类与应用到父级"；勾选"递归删除整个子树（应用恢复到系统分类）"后执行递归删除；两步确认）；
  - 子分类区：列出直接子分类（名称 + 子分类数/应用数），点击进入；内联输入框 + 「新建子分类」按钮（父级 = 当前节点，创建后立即刷新列表）；子分类同名自动加序号；
  - 应用区：列出当前分类直接应用（按配置顺序），每行提供上移/下移/移出；下方「添加应用」ComboBox 列出不在本分类的应用；「移动应用」区域选择本分类应用 + 目标分类（带完整路径）或「恢复到系统原分类（根）」执行跨层移动；
  - 根视图：列出原生分类与根级自定义分类；可内联创建根级分类；点击进入任意节点。
- 右键磁贴的 `AppendMoveTargetItems` 改为使用带路径的目标列表并追加「恢复到系统原分类（根）」，避免同名/多层歧义；目标列表不包含当前分类。
- 所有写操作走 `category_tree` 纯函数 + `SaveConfigLocked` + `CommitChange`；失败时日志 + UI 顶部/提示显示失败原因，不修改状态。

### 5.5 删除策略语义

- **提升策略（默认）**：删除节点 X，X 的子分类保持完整子树并改挂到 X 的父级（父子顺序插回原位置附近/末尾）；X 的直接应用归属改到父级（父为 custom 则移入父 apps；父为 native 则设置 appDest=父 key；父为根则恢复原生）；删除 X 的 icon/appOrder；子分类 icon/order 保留。
- **递归策略（显式勾选）**：删除 X 及全部后代；这些节点上的所有应用恢复原生归属；清理所有被删节点 icon/appOrder/renames；操作前校验，失败不修改（内存先在副本上执行后 swap，或校验通过再提交）。

### 5.6 风险与回滚

- 风险点：隐藏原生组对象在宿主重建后的生命周期；浏览器面板动态重绘和对话框生命周期；旧配置迁移数据丢失；同名应用仍以显示名为主键的既有局限；原生根卡片顺序与隐藏组移除。
- 回滚：所有模型/配置改动在独立提交；`config.json.v2.bak` 保留迁移前原始配置；DLL 保持旧版事务安装可回滚；若新 UI 异常，可回退到旧 DLL/旧 release 并保留配置备份。
- 不在本重构中修改：Hook RVA/ABI/调用约定/MinHook；watcher/安装事务/卸载逻辑；原生 Suite/文件夹内部语义；配置只读保护与更高版本不覆盖策略。

## 6. 测试计划（对应阶段 C–F）

- 单元：树创建/子分类/多层/重命名/移动/应用添加移除跨层移动/删除提升/递归删除/同名/重复 ID/无效父/自环/深层 1/2/5/10/50/100 层/超深拒绝/序列化往返/迁移 v1/v2→v3/失败回滚/随机树操作不变量。
- 原生/集成：只根级 visible、隐藏组维持观测、嵌套应用不被 prune、移回根恢复卡片、删除/移动后无残留旧卡片、卡片槽位与 Suite/overflow 回归。
- 实机：根创建、分类内创建子分类、多层添加/管理应用、跨层移动应用与分类、重命名、提升/递归删除、宿主/Explorer 重启、100 次开关、原有 Steam 嵌套与右键原生菜单回归。

## 7. 阶段 C–F 实现与实机验证结果

### 7.1 已实现（对应提交）

- **阶段 C** `787d6f0`：`model/category_tree.*` 纯树模型；`CustomCategory::parent` + `Config::appOrder`；schema v3；v1/v2 迁移与一次性 `.v<old>.bak` 备份；树环/孤儿/超深/重复修复；读写校验。
- **阶段 D/E** `29870fc`：w11cat 分类管理面板（内容见下）；只把根级自定义分类作为原生可见卡片，嵌套节点以隐藏原生 `AllAppsGroupViewModel` 保留应用 VM 观测；`ApplyPass` 支持根/隐藏组创建、提升与隐藏；`ListCategories`/移动菜单改用带路径的目标列表并新增"恢复到系统原分类（根）"。
- **阶段 E/F 修复** `e090a4a`：修复隐藏组迭代器在"提升为根"路径中误复用下一节点的严重缺陷（曾导致自定义卡片空白和应用被 prune）；`NormalizeCategoryTree` 清理指向缺失节点的 `appDest`；重命名/删除/移动菜单入口与日志完善。

### 7.2 分类管理面板功能（真实开始菜单内原生 ContentDialog）

入口：根卡片右键「管理此分类（子分类 / 应用）…」；空白区域右键「分类管理（子分类 / 应用）…」。

- 路径栏：`当前位置：全部 › A › B › …`，支持「返回上一级」「回到根目录」。
- 根视图：列出原生分类与根级自定义分类（显示子分类数/应用数），可创建根级分类。
- 当前分类：
  - 重命名、图标（路径 + 符号）、同级上移/下移；
  - 自定义分类：移动到任意合法父级（排除自身与后代）、删除（两步确认；默认提升子分类/应用，勾选递归删除整棵子树并恢复应用）；
  - 子分类列表：点击进入；内联输入框「新建子分类」（父级固定为当前分类，同名自动加序号）；创建后立即出现在列表且重启保持；
  - 本分类应用：按顺序列出，↑/↓ 调整顺序，移出；「添加应用」ComboBox + 按钮；「移动应用」选择本分类应用 + 目标分类（完整路径）或「恢复到系统原分类（根）」。
- 原生根卡片、卡片 4 槽/Suite/文件夹/overflow 保持不变；嵌套分类不出现在根网格（不会误建根卡片）。

### 7.3 实机验证（Win11 26300 / StartMenu.dll 2610.22004.400.0 / 非管理员 / 100% DPI）

测试配置：既有根分类 `ai`、`娱乐`；在 `ai` 内创建 `SubAI`，在 `SubAI` 内创建 `Sub2`，在 `SubAI` 内添加应用 `Excel`。日志与截图证据（`build/s7-*.png`，未入库）确认：

1. **分类内创建子分类**：在 `ai` 管理面板输入 `SubAI` 点击新建子分类 → 日志 `[cfg] CreateCustom 'SubAI' id=... parent=custom:<ai>`、`[apply] created hidden custom group 'SubAI' ... apps=0`；根卡片数量不变；面板路径更新为 `全部 › ai`，子分类列表出现 `SubAI（子分类 0 · 应用 0）`。
2. **进入子分类与再嵌套**：进入 `SubAI` 后创建 `Sub2` → `parent=custom:<SubAI>`、隐藏组创建；面包屑 `全部 › ai › SubAI`，子分类列表显示 `Sub2`。
3. **嵌套分类内添加/管理应用**：在 `SubAI` 面板选择 `Excel` 点击「添加到此分类」→ 配置 `SubAI.apps=["Excel"]`、`appDest.Excel="custom:<SubAI>"`；日志 `native cat=13 '高效工作' apps 9 -> 8`、`refresh custom group 'SubAI' -> 1 apps`、`[card] sync key=cat:13 ... desired=8`；根 `ai` 卡片仍正常显示 6 个应用（隐藏子分类不占槽位），`SubAI` 面板「本分类应用 (1) Excel」。
4. **隐藏应用观测**：移动后状态 `apps=50` 保持，未发生应用被 prune；`CoreWindow` 隐藏/重新打开后依然 50。
5. **宿主重启/Explorer 重启**：新宿主 `created visible custom group 'ai' apps=6`、`created visible custom group '娱乐' apps=1`、`created hidden custom group 'SubAI' apps=1`、`created hidden custom group 'Sub2' apps=0`，`apps=50` 保持；卡片正常显示、无空白（`build/s7-after-fix.png`）。
6. **分类跨层移动**：在 `SubAI` 面板保持父级目标「全部（根目录）」点击「移动分类到此」→ 日志 `created visible custom group 'SubAI' ... apps=1`，配置 `SubAI.parent=""`，`Sub2.parent` 仍为 `custom:<SubAI>`、`Excel` 归属仍为 `SubAI`；子树与应用保留；根视图中出现 `SubAI` 卡片。
7. **删除提升**：在 `SubAI` 面板点击「删除当前分类…」→ 出现确认条，点击「确认删除」→ 日志 `[cfg] DeleteCustom ... recursive=0 promoted children=1 appsMoved=1`；`SubAI` 删除，`Sub2.parent=""` 提升为根级自定义分类，`Excel` 从自定义归属移除并恢复到系统原分类（`native cat=13 apps 8 -> 9`、`appDest` 无 Excel）；`Sub2` 保留；根视图卡片与配置一致。
8. **按钮/输入真实交互**：上述操作均通过 `SendInput` 鼠标点击/键入在真实开始菜单窗口中完成；面板为真实 XAML ContentDialog，截图显示路径、子分类、应用与管理控件正常渲染（`s7-browser2.png`、`s7-created.png`、`s7-subai-added.png`、`s7-sub2.png`、`s7-del-confirm.png` 等）。
9. **压力与回归**：修复后重新安装，使用任务栏开始按钮点击完成 100 次打开/关闭：`elapsed=71.4s failOpen=0 failClose=0 hostOk=True logBad=0`；StartMenuExperienceHost 重启与 Explorer 重启后自动注入 `injected=True running=True`；`apps=50`、日志无 `card sync failed` / `stack failed` / `unknown exception`。
10. **自动化测试**：`UNIT_TESTS pass=546 fail=0`（新增树模型/深层/迁移/随机不变量测试约 168 项）、`SECURITY 43 / RELEASE_TRUST 37 / WATCHER 4 / BOOTSTRAP 50 / INSTALL 417 / LIFECYCLE PASS / ALL_TESTS_PASSED`。

### 7.4 剩余限制

- 分类管理面板是原生 Start Menu 展开面板的适配层（原生展开只渲染 tile/Suite，不能渲染子分类 VM）；多层嵌套的导航与子分类管理在面板内完成，未改变原生根卡片/展开语义。
- 浏览器「移动应用」与「递归删除」按钮逻辑由单元测试覆盖模型；UI 点击已实测创建/添加/分类移动/提升删除/重命名路径；递归删除与移动应用按钮的实机逐项点击验证建议在最终 1.0.0 阶段补测截图。
- 原生 `StartMenu.dll` 其它版本、DPI、多显示器仍未验证。
