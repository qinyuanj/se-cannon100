# 测试金字塔与门禁规范

本文是 `se-cannon100` 测试分层、门禁触发时机、目录归位与实机 E2E 触发边界的**单一真源**。所有本地 `pre-commit`、`.busted` 车道、AgNesse Gate 页面与 PR CI 均按本规范对齐，并由 [repo_contracts_test.lua](../tests/native/repo_contracts_test.lua) 机械守卫。

## 1. 五层测试金字塔总览

| 层级 | 拦截目标 | 物理位置 / 工具 | AgNesse Gate 页 | `.busted` 车道 | 触发时机 | 典型耗时预算 |
| --- | --- | --- | --- | --- | --- | --- |
| **L0 静态与契约** | LF/BOM/换行、目录边界、架构单向依赖、spoke 清单、Lua 语法、Luacheck 零告警、EmmyLua 基线 | `tests/native/repo_contracts_test.lua`、`tests/native/lint_test.lua`、`lua tools/cli.lua emmylua` | `Contracts`、`Lint`、`Emmy`（默认，标 `l0`） | `fast` 含 `Contracts`+`Lint` | Inner Loop + `pre-commit` + CI（`fast-gate`） | 热缓存合计 ≤ 10s |
| **L1 纯规则与轻工具** | 零引擎依赖纯规则、协议编解码、视图投影、CLI/工程工具单测 | `tests/unit/se_cannon100/*.lua`、`tests/native/cli/*_test.lua` | `UnitRules`、`CliTools`（默认，标 `l1`） | `fast` 含 `UnitRules`；`tools` 含 `CliTools` | Inner Loop + `pre-commit` + CI（`fast-gate`） | `test fast` ≤ 18s；`CliTools` ~17s |
| **L2 离线宿主集成与守卫** | 双端宿主场景替身、百船客户端、77 组外观、24 项商品集成、轻量 E2E 探针、快速矩阵/机器人、三项定向变异 | `tests/unit/se_cannon100/integration/*_test.lua`、`tests/native/probes/*_test.lua`、`FastMatrices`、`tools/check_mutations.ps1` | `UnitHost`、`E2EProbes`、`FastMatrices`、`Mutations`（默认，标 `l2`） | `game` 含 `integration`+`slow`；`tools` 含 `probes` | `pre-commit` + CI（`l2-integration`） | 单页 3–30s，本地 `pre-commit` 关键路径目标 ≤ 30s |
| **L2.5 形式化模型** | 入场围栏、争宝、反杀状态机并发交错不变量（TLC + 负例自测） | `tests/tla/*`、`tools/check_gameplay.ps1` | `Gameplay`（默认，标 `l2.5`，含 TLC 二级缓存） | — | `pre-commit` + CI（`l2-5-formal`） | 导出表未变 ~5s；冷跑 ~27s |
| **L3 重型离线矩阵与传输** | 百船压测探针与日志解析、真实 Git/Hook/索引传输、720 组复活重放、209,764 选卡状态枚举、300 钻石 720 组补发重放 | `tests/native/load/*_test.lua`、`tests/native/slow/*_test.lua`、`m2_revive_matrix_test.lua`、`m2_offline_enumeration_test.lua`、`m4_repair_matrix_test.lua` | `LoadProbes`、`Transport`、`Revive`、`Growth`、`RepairMatrix`（均标 `l3` 与 `slow`） | `game`/`tools`/`full` | PR CI（`l3-slow`）+ 本地按需 `-All` / `-Tier l3` / `-Page` | 单页 16–75s |
| **L4 Studio PC E2E** | 真实引擎物理/射线/碰撞、EUI 渲染与分辨率遮挡、DataStore 真实配额、手感签核 | `tools/e2e/*.ps1` + `*_probe.lua` | —（离线门禁不运行编辑器） | — | 按下方改动域矩阵与里程碑收口触发 | 分钟级～小时级 |

### PR CI 分层拓扑

`.github/workflows/test.yml` 将离线五层组织为 2 级波次、4 个 GitHub Actions 作业，共享复合动作 `.github/actions/setup-toolchain/action.yml`，并由 Gate 页 frontmatter 的 `"tags"` 作为分层单一真源：

```text
fast-gate (L0+L1) -> l2-integration (L2)
                  -> l2-5-formal    (L2.5)
                  -> l3-slow        (L3)
```

首波 `fast-gate` 在同一 runner 内并行执行 `./tools/check.ps1 -Tier l0,l1 -Fresh`，静态契约或纯规则失败时快速止损；通过后并行拉起 `L2`、`L2.5` 与 `L3`，将 Windows runner 冷启次数从 4 级串行压减为 2 级。

## 2. 常用命令与职责边界

```sh
lua tools/cli.lua test fast --compact              # Inner Loop：L0(Contracts+Lint) + L1(UnitRules)
lua tools/cli.lua test fast -- --filter=<名>       # 定向单测迭代
pwsh -NoProfile -File tools/check.ps1              # pre-commit 同款：10 个默认页并行增量检查（≤ 30s 预算）
pwsh -NoProfile -File tools/check.ps1 -Tier l0,l1  # 按金字塔层级筛选运行（支持 l0/l1/l2/l2.5/l3，可与 -Fresh 组合）
pwsh -NoProfile -File tools/check.ps1 -All         # 补跑 5 个 slow 页（LoadProbes/Transport/Revive/Growth/RepairMatrix）
pwsh -NoProfile -File tools/check.ps1 -Page <页1,页2> # 定向并行跑指定 Gate 页（不可与 -Tier/-All 同用；日常勿加 -Fresh）
pwsh -NoProfile -File tools/check.ps1 -Fresh       # 里程碑收口：15 页全量冷跑，忽略全部回执与二级缓存
lua tools/cli.lua test game --compact              # 全玩法回归（含 integration 与 slow 矩阵）
lua tools/cli.lua test tools --compact             # 全工程工具与探针回归（含 load 与 slow 传输）
```

- **10 个默认页（`pre-commit` 必跑）**：`Contracts`、`Lint`、`Emmy`、`UnitRules`、`UnitHost`、`CliTools`、`E2EProbes`、`FastMatrices`、`Mutations`、`Gameplay`。
- **5 个 `slow` 页（标 `l3` 与 `slow`；PR CI 的 `l3-slow` 强制，本地改到对应域时补跑 `-All`、`-Tier l3` 或 `-Page`）**：`LoadProbes`、`Transport`、`Revive`、`Growth`、`RepairMatrix`。
- 以上 L0–L3 均为静态/离线检查，全部通过不代表编辑器可玩；实机验证以第 3 节矩阵与 [SE 试玩与实机验收](playtest.md) 为准。

## 3. 改动域 → 必跑离线层与 Studio E2E 触发矩阵

| 改动域 | Inner Loop 必跑 | 提交前必补的 L3 慢页（`-Page` / `-All`） | 必跑的 Studio PC E2E（L4） |
| --- | --- | --- | --- |
| 仅改 `docs/`、`README.md`、`CODING_STANDARD.md` | `check.ps1 -Page Contracts` | 无（仅改 `AGENTS.md` 时补跑 `-Page Transport`） | 无 |
| `common/`、`server/rules/` 纯规则与协议 | `cli test fast --compact` | 改复活/存档补 `-Page Revive`；改补发/账本修复补 `-Page RepairMatrix`；改技能/成长表补 `-Page Growth` | 纯数学/协议调整零强制；涉及碰撞/航线/新协议字段时跑对应验收子场景 |
| `client/rules/` 视图投影与输入映射 | `cli test fast --compact` | 无 | 改摇杆/手势映射跑 `m0_smoke -Duel` 或手势探针 |
| `client/host/`、`client/main.lua`（EUI、渲染、HUD） | `cli test fast --compact` + `check.ps1 -Page UnitHost` | 改客户端负载相关补 `-Page LoadProbes` | 必跑 `m0_smoke`（含截图目视检查）或 `m3_ui_playtest` 对应界面验收 |
| `server/host/`、`server/main.lua`（运行时、主档桥、机器人） | `cli test fast --compact` + `check.ps1 -Page UnitHost` | 改百船/机器人调度补 `-Page LoadProbes`；改主档租约/复活补 `-Page Revive`；改补发重放补 `-Page RepairMatrix` | 必跑受影响的 `m1_acceptance -Only <场景>`、`m0_smoke -Growth` 或 `m2_pressure` |
| 场景预设、岛港坐标、航线与碰撞 | `cli test fast --compact` + `check.ps1 -Page E2EProbes` | 无 | 必跑 `m1_scene`/`m3_scene` + `m0_smoke -Voyage`（保存重开后核对 `Check`） |
| `tools/`（CLI、`deploy`/`sync`/`git_hooks`/`test_snapshot`） | `check.ps1 -Page CliTools` | 必跑 `-Page Transport` | 仅改部署收尾/编辑器 CLI 时跑 `editor status` 与 `deploy` dry-run/实测 |
| `tools/e2e/`（探针与编排脚本） | `check.ps1 -Page E2EProbes` | 改 `m2_load_*`/`m2_studio_frames` 必跑 `-Page LoadProbes` | 实机复跑对应探针剧本并核对 `closed-trace.json` |
| **里程碑收口 / 发布前（M0–M4）** | `check.ps1 -Fresh` | 全部 15 页冷跑通过 | 按 [交付路线与验收指南](roadmap.md) 执行该里程碑完整 PC 试玩清单与人工手感签核 |

## 4. 新增测试归位与 `inputs` 维护纪律

1. **目录即层级（机械守卫）**：
   - `tests/unit/se_cannon100/`：仅放 L1 轻快纯规则/视图单测（目标单文件 < 1s），**严禁** `require("tools.*")` 或 `loadfile`/`dofile` 引用 `tools/`（由 `repo_contracts_test.lua` 拦截）。
   - `tests/unit/se_cannon100/integration/`：放多模块宿主场景替身、全外观枚举、百船客户端、多账号存储集成等 L2 重型玩法测试（单文件 ≥ 2.5s 或强依赖 `client/host` / `server/host` 全量组装）。
   - `tests/unit/se_cannon100/slow/`：放状态空间枚举与全排列重放矩阵；极快矩阵（< 3s）归入默认 `FastMatrices`，超过 10s 的枚举/矩阵单独建 `slow` Gate 页（如 `Revive`、`Growth`、`RepairMatrix`）。
   - `tests/native/cli/`：CLI 与离线工程工具单测（与业务代码和 E2E 探针解耦）。
   - `tests/native/probes/`：轻量 E2E 探针离线单测。
   - `tests/native/load/`：高耗时压测探针测试（归属 `LoadProbes` 慢页）。
   - `tests/native/slow/`：真实 Git/子进程/文件系统传输集成测试（归属 `Transport` 慢页）。
2. **Gate 覆盖与 `inputs` 最小闭包原则**：
   - 每个 `tests/**/*_test.lua` 必须恰好归属 **1 个** AgNesse Gate 页，且不能被该页 `inputs` 遗漏或排除（`repo_contracts_test.lua` 强制校验）。
   - 每个 Gate 页的 JSON frontmatter `"tags"` 必须恰好声明 **1 个**合法层级标签（`l0`、`l1`、`l2`、`l2.5`、`l3`），且 `"slow"` 标签必须当且仅当层级为 `l3` 时存在；PR CI 依赖图与 Gate 层级标签由 `repo_contracts_test.lua` 机械守卫。
   - 禁止在新增页面使用 `inputs | .`；子目录隔离优先使用 `:(exclude)<path>`（`gates.py` 校验排除路径存在后透传给 `git ls-files`），避免手写脆弱的长文件名列表。
   - 避免把 < 2s 的微测拆成过多独立 Gate 页（每页均产生 Slim 进程与 SHA-256 缓存校验开销），优先归入同域同层页面。
