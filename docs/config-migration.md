# 配置 schema v3 与旧版迁移说明

## 1. 版本与结构

- 当前配置版本：`version = 3`（`kCurrentConfigVersion = 3`）。
- 兼容读取：无 version（视为 v1）、`version = 1`、`version = 2`；更高版本继续只读保护，绝不覆盖。
- v3 新增：
  - `customs[].parent`：`""`（根）、`"cat:<N>"`（原生分类）、`"custom:<id>"`（自定义分类）；缺省 `""`。
  - `appOrder`：`{ "<groupKey>": ["应用显示名", ...] }`，可选；记录任意分类（原生或自定义）内的应用显示顺序。
- 保留字段：`customs[].{id,name,apps}`、`renames`、`icons`、`appDest` 原语义不变；`customs` 向量顺序同时表示同级子分类顺序。
- 数量/长度上限：自定义节点 ≤ 512；树深 ≤ 256（`kMaxCategoryDepth`，防递归/栈溢出）；单分类应用 ≤ 500；键长 ≤ 128；名称 ≤ 256 字符。

示例：

```json
{
  "version": 3,
  "customs": [
    { "id": "c1", "name": "开发", "parent": "", "apps": ["VS Code"] },
    { "id": "c2", "name": "AI", "parent": "custom:c1", "apps": ["Terminal"] }
  ],
  "appOrder": { "cat:1": ["Excel", "Word"], "custom:c2": ["Terminal"] },
  "renames": { "cat:1": "高效工作" },
  "icons": { "custom:c1": { "path": "", "glyph": "\uE734" } },
  "appDest": { "Terminal": "custom:c2", "Word": "cat:1" }
}
```

## 2. 迁移规则（v1/v2 → v3）

1. 读到旧版本配置时先创建一次性备份 `config.json.v<旧版本>.bak`（例如 `config.json.v2.bak`；已存在则不覆盖，保护最初原始文件）。
2. 所有旧自定义分类按 `parent = ""` 载入（与原行为一致：全部为根级分类）。
3. 旧 `customs[].apps`、`renames`、`icons`、`appDest` 原样保留；不删除用户配置。
4. 载入后执行 `NormalizeCategoryTree`：
   - 丢弃非法/重复 ID 或空名称节点（日志记录）；
   - 不存在/非法父节点 → 移到根目录并记录 warning；
   - 检测并断开环（移到根目录并记录）；
   - 超过最大深度 → 移到根目录并记录；
   - 清理无效 `appOrder`/`icons` 键与重复应用条目。
5. 未知顶层字段不会被“静默删除”：载入时逐个记录字段名（`[cfg] unknown top-level field ... preserved in backup when migrating`），并保留在 `.v<旧>.bak` 备份中；当前 schema 不写回未知字段。
6. 迁移在内存中完成，用户首次修改配置/第一次保存时以 v3 原子写回；若写回失败，原文件仍保留。重复启动/重复加载结果幂等，不会反复改变树结构。
7. 回滚：将 `config.json.v<旧>.bak` 覆盖回 `config.json` 即可恢复迁移前内容（旧 DLL 可继续读取 v2/v1）。

## 3. 迁移测试覆盖

- `tests/unit_tests.cpp`：v1 配置迁移（parent 为空、apps 保留）；v2 配置迁移（backup、parent 为空、serialize v3）；v3 重载稳定；未来版本 v99 只读且原文件逐字节保留；损坏配置备份。
- 树模型测试：100 层树序列化/反序列化往返（parent/ apps/ appOrder 保留）、异常父节点/环/重复 ID 修复幂等、失败操作不留下半更新。

## 4. 已知限制

- `appDest` 仍以应用显示名为主键（同名应用冲突限制沿用旧版本，不在本次 schema 重构范围内）。
- 自定义分类 ID 仍由 UI 生成 `c<时间戳><计数>`，合法字符 `[A-Za-z0-9_-]`，长度 ≤ 64。
- 未知字段仅保留在迁移前备份，不再写回 v3 文件。
