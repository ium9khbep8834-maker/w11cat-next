# w11cat · 给 Windows 11 开始菜单装上分类树

w11cat 是一个运行在 Windows 11 开始菜单里的轻量扩展。它把“所有应用”里平铺的图标整理成可自定义的分类卡片，并且允许你在任何一个分类里继续创建子分类、放置应用、跨层移动和调整顺序。

当前版本：1.0.0

> 这是 w11cat 全新仓库的首个正式版本。旧的实验仓库不再作为安装来源。

## 界面预览

![w11cat 主界面：分类卡片直接显示在开始菜单中](docs/images/overview.png)

更多实机截图见下方「分类怎么用」以及 `docs/images/` 目录。

## 它能做什么

- 在开始菜单分类视图里显示自定义分类卡片，每张卡片可直接预览前几个应用。
- 分类支持任意层级的子分类：开发工具 → 前端 → 构建工具 → …，没有两层或三层的人为上限。
- 在分类内部新建子分类，创建后立刻出现在当前分类里，重启开始菜单后仍然保留。
- 任意层级的分类里都能管理应用：添加、移除、调整顺序、移动到其他分类，或恢复到系统原分类。
- 分类本身可以重命名、更换图标、跨层移动、调整同级顺序，移动时会完整保留它下面的所有子分类和应用。
- 删除分类有两种明确方式：默认把子分类和应用提升到上一级，也可以勾选递归删除整棵子树。
- 保留系统原生分类、原生应用文件夹和溢出堆叠，不会破坏系统自带的开始菜单内容。
- 配置从旧版结构自动迁移，迁移前备份原文件，异常配置会被修复并在日志里说明。

## 系统要求

- Windows 11 x64。
- 已在 **Windows 11 Build 26300 / StartMenu.dll 2610.22004.400.0** 实机验证。
- 其他 Windows 11 版本尚未逐一实测：启动时会检查系统 `StartMenu.dll` 版本，遇到未知版本会跳过功能注入，开始菜单保持原生状态，不会强行修改。
- 不需要安装 Python、Node.js、Git 或其他运行时。安装与卸载使用系统自带的 Windows PowerShell 5.1 或更高版本。

## 安装

在任意终端（Windows Terminal、PowerShell 或 CMD）中复制并执行下面这一整行：

```text
powershell -NoProfile -ExecutionPolicy Bypass -Command "$ErrorActionPreference='Stop';$ProgressPreference='SilentlyContinue';$bootUrl='https://raw.githubusercontent.com/ium9khbep8834-maker/w11cat-next/v1.0.0/dist/bootstrap.ps1';$bootApi='https://api.github.com/repos/ium9khbep8834-maker/w11cat-next/contents/dist/bootstrap.ps1?ref=v1.0.0';$bootSha='7efb3a426408c35578b2b1f55ed178d7605c690c2b680b6918b3e2bab792c0ff';$tmp=Join-Path ([IO.Path]::GetTempPath()) ('w11cat-boot-'+[Guid]::NewGuid().ToString('N'));New-Item -ItemType Directory -Force -Path $tmp|Out-Null;try{$b=Join-Path $tmp 'bootstrap.ps1';curl.exe -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 45 --max-filesize 262144 -o $b $bootUrl;if($LASTEXITCODE -ne 0){curl.exe -fsSL --proto '=https' --proto-redir '=https' -H 'Accept: application/vnd.github.raw' -H 'User-Agent: w11cat-installer' --connect-timeout 10 --max-time 45 --max-filesize 262144 -o $b $bootApi};if($LASTEXITCODE -ne 0){throw '无法下载安装引导脚本 bootstrap.ps1'};$h=(Get-FileHash -LiteralPath $b -Algorithm SHA256).Hash.ToLowerInvariant();if($h -ne $bootSha){throw ('引导脚本 SHA-256 校验失败：期望 '+$bootSha+' 实际 '+$h)};Write-Host ('安装引导 SHA-256 校验通过：'+$h);& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $b;$code=$LASTEXITCODE}finally{Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue};if($code -ne 0){exit $code}"
```

这条命令会做这些事：

1. 从固定版本 `v1.0.0` 下载 `bootstrap.ps1`，并核对命令里写死的 SHA-256；对不上立即停止。
2. 引导脚本用内置公钥验证发布清单签名，确认版本、源码提交和文件哈希都对应同一个正式构建。
3. 按顺序尝试下载源：已配置的国内镜像（**目前尚未部署**）→ GitHub raw → GitHub 官方 Contents API。某个来源失败时会换下一个，但不会降低任何校验要求。
4. 下载安装包 ZIP，核对大小和 SHA-256，安全解压后只执行包内固定路径的 `tools/install.ps1`。
5. 安装器把文件部署到 `%LOCALAPPDATA%\w11cat`，部署过程带回滚保护；完成后启动后台注入器并确认开始菜单宿主已加载插件。

安装完成后，按 `Win` 打开开始菜单，切到「类别」（分类）视图即可看到分类卡片。

### 安装时可能遇到的情况

- **下载很慢或失败**：当前网络可能无法直接访问 GitHub。命令已内置 GitHub Contents API 备用通道；如果两个通道都失败，会让你先解决网络问题，不会退回到未校验的下载地址。
- **SmartScreen 提示**：DLL 和 watcher 没有做商业 Authenticode 证书签名，Windows 可能提示“未知发布者”。请先核对安装命令中的引导脚本哈希与发布页一致，再选择允许。
- **需要管理员吗**：普通用户即可安装、升级、卸载；只有删除系统级计划任务等个别清理步骤在非管理员会话下会被跳过并给出提示。

## 分类怎么用

### 在开始菜单里查看分类

打开开始菜单，切换到「类别」视图。每个分类是一张原生磁贴卡片，卡片上直接显示该分类最前面的应用；需要时可点击卡片打开完整列表。

![根分类卡片与预览](docs/images/root-categories.png)

### 打开分类管理

在分类卡片上点右键，选择「管理此分类（子分类 / 应用）…」。在空白区域点右键，选择「分类管理（子分类 / 应用）…」，可以从根目录开始浏览。

管理面板会显示当前位置，例如：

```text
当前位置：全部 › 开发工具 › 前端
```

面板内可以返回上一级，也可以直接回到根目录。

![分类管理面板](docs/images/manager-root.png)

### 在分类里继续建子分类

进入任意分类后，页面下方有「新建子分类」输入框和按钮。输入名字并确认后，新分类会：

- 立刻出现在当前分类的子分类列表里；
- 在开始菜单的分类树中挂到当前分类下面，而不是跑回根目录；
- 重启 StartMenuExperienceHost 或 Explorer 后仍然存在；
- 可以继续进入，并在里面再创建下一层子分类。

![在当前分类里创建子分类](docs/images/create-subcategory.png)

### 多层嵌套

下面是一个三层嵌套的例子：

```text
全部
└── 开发工具
    └── 前端
        └── 构建工具
            ├── Vite
            └── esbuild
```

每一层都可以单独管理：重命名、移动整个分类（包含全部后代）、调整同级顺序或删除。路径栏会随当前所在位置更新。

![多层嵌套分类](docs/images/nested-levels.png)

### 在任意层级管理应用

打开任意分类后，「本分类应用」区域会列出直接放在当前分类里的应用：

- **添加应用**：在「添加应用」下拉框里选择一个还没有放进当前分类的应用，点击「添加」。
- **调整顺序**：每一行右侧有上移、下移和移出按钮；顺序会写回配置。
- **移除应用**：点击「移出」后，这个应用不再属于当前分类。
- **跨层移动**：在「移动应用」区域选择本分类中的某个应用，再选择带完整路径的目标分类，点击「移动」。
- **恢复系统归属**：目标选择「恢复到系统原分类（根）」，应用就回到系统原来的开始菜单分类。

![在嵌套分类里管理应用](docs/images/manage-apps.png)

### 移动分类

在分类设置里可以选择「移动到其他父级」，目标列表会排除当前分类自身以及它下面的所有后代，避免形成循环。移动后整棵子树都会跟着走：

```text
移动前：A › B › C › 应用列表
把 B 移到 D 下面之后：D › B › C › 应用列表
```

![移动分类并保留整棵子树](docs/images/move-category.png)

### 删除分类

删除自定义分类需要两步确认，并提供两种明确结果：

1. **默认**：把它的子分类提升到上一级，直接应用回到上一级；分类本身被删除，不会丢失里面的内容。
2. **勾选「递归删除整个子树」**：整棵子树一起删除，其中的应用恢复到系统原分类。

系统原生分类不能删除，只能重命名、换图标或往里面增减应用。

## 更新

重复执行上面的安装命令即可。安装器会读取已安装版本并按版本比较决定行为：

- 旧版本 → 新版本：升级，保留你的分类配置、图标和排序。
- 相同版本：重新部署并校验文件。
- 目标版本比当前低：默认阻止并提示，避免误把已有配置降级；如确实要降级，需要显式运行安装器并确认风险。

升级前会确认旧版 watcher 的归属并安全停止，不会误杀无关进程。

## 卸载

打开安装目录运行卸载脚本：

```powershell
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\w11cat\uninstall.ps1"
```

卸载会：

- 停止并移除 w11cat 的 watcher 和计划任务；
- 删除安装目录里的 DLL、watcher 和脚本；
- 默认保留 `%LOCALAPPDATA%\Win11StartCategoryStudio` 里的用户配置和图标，方便以后重新安装；
- 如果只想无交互卸载并保留数据，可加 `-Unattended -KeepData`。

如果卸载时有无法确认归属的进程或文件，卸载器会保留它们并在日志里说明，不会强删。

## 常见问题

**开始菜单没有出现分类卡片？**

先确认系统版本与 `StartMenu.dll` 版本是否在「系统要求」列出的已测范围内。打开日志 `%LOCALAPPDATA%\w11cat\logs\w11cat.log`，搜索 `StartMenu.dll version`：如果版本不是 `2610.22004.400.0`，插件会主动跳过注入以保护系统。

**安装命令报“无法下载安装引导脚本”？**

说明当前网络同时无法访问 GitHub raw 与 GitHub API。请检查代理、DNS 或稍后重试。命令不会改用未校验的第三方镜像。

**安装命令报 SHA-256 校验失败？**

引导脚本在下载过程中被改变或下载到了错误内容，安装已经停止。请确认复制的是 README 里的完整命令，尤其是 `$bootSha` 这一串。

**配置文件在哪里？**

用户配置、分类树、图标和日志位于：

```text
%LOCALAPPDATA%\Win11StartCategoryStudio
```

该目录中的 `config.json` 是当前分类树；旧版本配置迁移前会保留 `.bak` 备份。

**修改配置后开始菜单没立刻变化？**

分类变更会触发一次重新同步。若刚改完名称或移动位置，可以关闭再打开开始菜单；仍无变化时重启 `StartMenuExperienceHost`（任务管理器里结束它即可，系统会自动重启）。

**想反馈问题需要带什么？**

请附上：

- `winver` 显示的 Windows 版本；
- `%LOCALAPPDATA%\w11cat\logs\w11cat.log` 中最近一次启动和报错片段；
- 问题发生前的操作步骤，以及是否使用了多个显示器或非 100% 缩放。

## 已验证与未验证范围

**已实机验证：**

- Windows 11 Build 26300，`StartMenu.dll 2610.22004.400.0`，100% DPI，单显示器，普通用户会话；
- 分类树创建、子分类嵌套、应用添加/移除/跨层移动、分类移动与删除；
- 开始菜单的打开/关闭、StartMenuExperienceHost 重启、Explorer 重启；
- 安装、升级、卸载、重装，以及本 README 的一键安装命令。

**尚未逐一验证（请勿当作已支持）：**

- Windows 11 的其他 Build、家庭版/企业版/教育版；
- 125% / 150% 缩放、多显示器混合 DPI；
- 管理员会话下的安装与卸载；
- 国内下载镜像（目前没有部署真实镜像，安装会走 GitHub 备用源）；
- 32 位 Windows（项目面向 x64）。

## 项目文档

- [docs/audit-nested-categories.md](docs/audit-nested-categories.md)：嵌套分类的问题分析、树模型和实机验证记录
- [docs/config-migration.md](docs/config-migration.md)：配置 schema 与旧版迁移说明
- [docs/compatibility.md](docs/compatibility.md)：环境兼容性矩阵
- [docs/code-quality-report.md](docs/code-quality-report.md)：阶段治理与质量报告
- [SECURITY.md](SECURITY.md)：发布校验与安全问题反馈方式

## 许可

见 [LICENSE](LICENSE)。
