# se-cannon100

蛋仔派对世界版（SE）《百人海战大乱斗》的地图 Lua 仓库。工程环境、宿主绑定与命令见 `README.md`，当前里程碑、实测范围与待验项见 `docs/roadmap.md`，编写代码与测试、删改契约守卫或执行代码审查时读 `CODING_STANDARD.md`。

## 验证

- 测试金字塔分层、目录归位、门禁触发时机与实机 E2E 边界的单一真源见 `docs/testing-pyramid.md`；CLI 命令与参数的单一真源为 `lua tools/cli.lua --help` 与 `lua tools/cli.lua <子命令> --help`。
- 日常 Inner Loop 运行 `lua tools/cli.lua test fast --compact`（L0 仓库机械契约与语法/Luacheck + L1 纯规则单测）。完整玩法回归运行 `lua tools/cli.lua test game`。改动工具、探针或工程配置时运行 `lua tools/cli.lua test tools`。CI（`.github/workflows/test.yml`）按 `fast-gate (L0+L1) → L2 ∥ L2.5 ∥ L3` 分 2 波 4 作业运行 `tools/check.ps1 -Tier <tier> -Fresh`，覆盖全部 15 个门禁页（含 TLA+、定向变异与重型慢页）；本地全量冷跑可运行 `tools/check.ps1 -Fresh`。
- 提交前在仓库根运行 `pwsh -NoProfile -File tools/check.ps1`，经 AgNesse 并行执行 10 个默认页，输入未变的页面复用上次通过的结果，全部须通过。pre-commit 运行同一命令，安装后无需再手工重跑。日常定向联跑多页用 `tools/check.ps1 -Page Contracts,Lint,E2EProbes`（单次 JVM 并行），不要循环调用或加 `-Fresh`；`-Fresh` 仅用于 CI 与里程碑收口。
- 缺省跳过的 5 个 `slow` 页（`l3`）为 `LoadProbes`、`Transport`、`Revive`、`Growth`、`RepairMatrix`。改动复活/存档/补发、技能成长表、百船压测探针或 CLI/Git 传输工具时，补跑 `tools/check.ps1 -All`、`-Tier l3` 或单页 `-Page <页名>`。前置依赖与参数见 `README.md` 与 `docs/testing-pyramid.md`。
- 以上门禁只证明静态、离线测试、模型检查与诊断基线通过，不代表编辑器试玩、地图可运行或玩法验收。未实际执行的验证不得写进回复、文档或提交信息。
- 增加或移动 Lua 文件，或修改 `.luacheckrc`、`.busted`、工作流或结构守卫后，重跑受影响的检查。只有有意变更契约时才改守卫与锚点。

## 边界

- `common/` 是零引擎依赖的纯 Lua，不 require `client/`、`server/`、`EggyAPI` 或 `EggyEditorAPI`。`client/` 与 `server/` 互不 require。三端都禁止调用 SE 沙箱裁剪库（`os`、`io`、`package`、`debug`）和导入 `tools/` 下的模块。静态检查的覆盖范围见 `tests/native/repo_contracts_test.lua`。
- `common/packages/spoke/` 是上游 `spoke` 的只读镜像，来源提交与文件清单以 `docs/spoke_vendor_manifest.json` 为准。只经 `common.packages.spoke.api` 导入，不深层引用内部模块，也不做本地修补。升级只能整体替换镜像并同步清单。
- `EggyAPI.lua` 与 `data/` 只来自当前**绑定宿主**（经 `lua tools/cli.lua sync` 获取），不混入其他地图的配置、路径或历史。`EggyEditorAPI.lua` 是可选宿主产物，已被 gitignore，lint 与 EmmyLua 均忽略它。
- **宿主目录**按 `EGGY_WORKSPACE` 环境变量优先于仓库根 `.eggy-workspace` 解析，必须是绝对路径，没有隐式默认宿主。`.eggy-workspace` 已被 gitignore。文档、issue 与提交统一使用占位路径 `D:/path/to/LuaSource_<你的地图名>`，不写本机真实路径。
- 三端顶层的 `_trigger/` 是**触发器目录**，归编辑器维护。`deploy` 不复制、不覆盖、不删除，`deploy --clean` 也不清理它。
- `deploy` 与 `sync` 缺省 dry-run 且零写入。落盘必须显式传 `--apply`，计划含删除时必须同时传 `--allow-delete`。新增宿主工具沿用相同安全默认值，不放宽既有守卫。
- 思考、回复、注释与文档用中文。标识符、路径与命令保留英文。

## 代理协作文档

- **问题跟踪**：GitHub Issues 托管在 `qinyuanj/se-cannon100`，通过 `gh` CLI 操作，见 `docs/agents/issue-tracker.md`。
- **分诊标签**：使用五个规范角色标签（`needs-triage`、`needs-info`、`ready-for-agent`、`ready-for-human`、`wontfix`），见 `docs/agents/triage-labels.md`。
- **领域文档**：单上下文仓库。`GLOSSARY.md` 与 `docs/adr/` 现已存在，只在术语或架构决策落定时增量维护，不为未决概念预写占位条目或草稿 ADR，见 `docs/agents/domain.md`。

## 编辑器与验收

- 试玩、截图、EUI、引擎向量或长任务接手，先读 [SE 试玩与实机验收](docs/playtest.md)。
- 迁移资产、重开地图、清理临时实例或回同步模型，先读[搬迁与故障处理](docs/assets-and-map.md#混合搬迁流水线与保底重组)。
