# se-cannon100

蛋仔派对世界版（SE）《百人海战大乱斗》的地图 Lua 仓库。当前处于 M0 阶段：已落地双端入口（`client/main.lua`、`server/main.lua`）、共享协议与目录配置、船体操控与外观挂接、账号主档与租约、绕岛测试航线、两件样品商品（`auto_aim` 与 `diamond_100`）账本与最小入口、以及 Studio 本地机器人演练链路；M0 试玩范围和平台待测项见 `docs/roadmap.md`，资产实测记录见 `docs/assets-and-map.md`。环境、宿主绑定与 9 个命令见 `README.md`。

## 验证

- `lua tools/cli.lua --help` 与 `lua tools/cli.lua <子命令> --help` 是命令与参数的单一真源。
- 提交前在仓库根运行 `lua tools/cli.lua test fast --compact` 和 `lua tools/cli.lua emmylua`；较完整的门禁是 `lua tools/cli.lua test full --compact`。语法用 `luac -p`、lint 用 `luacheck . --no-color --codes`，都要零报错。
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

## 编辑器与 UI 开发补充约定

以下是 SE 的通用踩坑（2026-12-16 本地实践记录）。操作编辑器试玩或扩展 UI 时按此执行。`$CLI` 指 editor-cli。

### 试玩、截图与分辨率

- `play start` / `play restart` 成功只确认启动请求已提交。轮询 `$CLI status --json` 至 `in_game_runtime=true` 且 `editor_state=playing`，再等约 3 秒让 Lua `space` 就绪。加载期间 `in_game_runtime` 可能已为真，此时 `exec` 会报 `game VM not ready`。
- `play stop` 成功后必须轮询到 `edit_mode=true`、`in_game_runtime=false`、`editor_state=idle`，再执行下一次编辑或启动。`play_session` 可能保留最近一次试玩会话 ID，不能用它是否为空判断当前是否在试玩。
- 预览分辨率只能在编辑模式切换，启动试玩后无法更改。多分辨率验收按「编辑模式切分辨率 → `play start` → `screenshot game` → `play stop` 回编辑模式」循环。
- `screenshot game` 要求编辑器窗口在前台且非最小化，否则触发 `FRAME_NEAR_BLACK`。

### 向量与颜色

- 传给引擎 API 与 EUI 节点属性的向量和颜色使用 `Vector2.New` / `Vector3.New` / `Color.New`；纯 Lua 离线配置表可保留 `{ r, g, b, a }` 并在边界适配器统一转换。

### EUI

- 销毁 `EUISceneNode`：先设子 label 与 root `Visible = false`，再 `RemoveFromParent()` 并显式调用 `Destroy()`。只调 `RemoveFromParent() + Release()` 会让 3D 头顶文本永久残留浮空，不随玩家阵亡消失。
- `EggyUnit:SetScale` 必须传 `Vector3.New(s, s, s)`，不要传三个数字，否则运行时报 `attempt to index a number value (local 'scale')`，体型缩放失效。
