# se-cannon100

蛋仔派对世界版（SE）《百人海战大乱斗》的地图 Lua 仓库。工程环境、宿主绑定与命令见 `README.md`，当前里程碑、实测范围与待验项见 `docs/roadmap.md`。

## 验证

- `lua tools/cli.lua --help` 与 `lua tools/cli.lua <子命令> --help` 是命令与参数的单一真源。
- 日常玩法开发运行 `lua tools/cli.lua test fast --compact`。完整玩法回归用 `test game`。改动工具、探针或工程配置时运行 `test tools`。CI 用 `test full` 覆盖玩法与工具。
- 提交前在仓库根运行 `lua tools/cli.lua test fast --compact` 和 `lua tools/cli.lua emmylua`。语法用 `luac -p`、lint 用 `luacheck . --no-color --codes`，都要零报错。
- 这些只证明语法、lint、离线测试与诊断基线通过；不代表编辑器试玩、地图可运行或玩法验收。没有实际做过的验证不要写进回复、文档或提交信息。
- 增加或移动 Lua 文件，或改 `.luacheckrc` / `.busted` / 工作流 / 结构守卫后，重跑受影响的检查；只有有意改变契约时才改守卫与锚点。

## 边界

- `common/` 是零引擎依赖的纯 Lua，不 require `client/` 或 `server/`；`client/` 与 `server/` 互不 require。具体分层与结构由 `tests/` 的机械契约检查。
- `common/packages/spoke/` 是上游 `spoke` 提交 `0538aeb09c608bc9944808d8cfb98fcfc32ec4a1`（短写 `0538aeb`）的 35 文件只读镜像。只经 `common.packages.spoke.api` 导入，不深层引用内部模块；升级只能整体替换镜像并同步 `docs/spoke_vendor_manifest.json`。
- `EggyAPI.lua` 与 `data/` 只来自本仓当前绑定的这张地图宿主（`lua tools/cli.lua sync`），不带入其他地图的配置、内部路径或历史。`EggyEditorAPI.lua` 是可选宿主产物，被 gitignore，lint 与 EmmyLua 都忽略它。
- 宿主路径按 `EGGY_WORKSPACE` 环境变量 > 仓库根 `.eggy-workspace` 解析，必须是绝对路径，没有隐式默认宿主。`.eggy-workspace` 已被 gitignore；文档、issue 与提交只用占位路径 `D:/path/to/LuaSource_<你的地图名>`，不写本机真实路径。
- 三端顶层的 `_trigger/` 是编辑器触发生成目录，归编辑器所有：`deploy` 不复制、不覆盖、不删除，`deploy --clean` 也不清理它。
- `deploy` / `sync` 缺省 dry-run、零写入；落盘要 `--apply`；计划含删除时必须同时给 `--allow-delete`。不要放宽这些默认值。
- 思考、回复、注释与文档用中文；标识符、路径与命令保留英文。

## Agent skills

### Issue tracker

GitHub Issues on `qinyuanj/se-cannon100` (via `gh` CLI). See `docs/agents/issue-tracker.md`.

### Triage labels

Default five canonical roles (`needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, `wontfix`). See `docs/agents/triage-labels.md`.

### Domain docs

Single-context. `GLOSSARY.md` and `docs/adr/` are created lazily only when a real term or decision is settled; do not pre-create them. See `docs/agents/domain.md`.

## 编辑器与验收

- 试玩、截图、EUI、引擎向量或长任务接手，先读 [SE 试玩与实机验收](docs/playtest.md)。
- 迁移资产、重开地图、清理临时实例或回同步模型，先读[搬迁与故障处理](docs/assets-and-map.md#混合搬迁流水线与保底重组)。
