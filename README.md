# se-cannon100

蛋仔派对世界版（SE）《百人海战大乱斗》的地图 Lua 工程仓库。

**M0 探路批已通过绑定宿主 PC 试玩。** 双端入口已接通入场与出船、快照、操控、主档租约、本地机器人和两件样品的隔离记账。战舰 Lv1 已完成绕海岛2 航行。17 艘战舰、3 种弹体和 3 套岛礁已迁入。真实购买和平台回调待配置商品后验收。详见[试玩记录](docs/roadmap.md#交付原则与现状边界)和[资产验收](docs/assets-and-map.md#三批重开与-pc-试玩记录)。

## 环境与依赖（Windows）

全部命令在仓库根用 PowerShell 或 Git Bash 运行。

- **Windows** 与 Git。
- **Lua 5.4**：`lua -v` 应为 5.4.x，且 `lua` 与 `luac` 来自同一安装；CI 固定 5.4.6。
- **LuaRocks 包**：`busted`、`luafilesystem`（`require("lfs")`）、`dkjson`、`luacheck`。与 CI 相同的安装命令：

  ```sh
  luarocks install busted 2.3.0-1
  luarocks install luafilesystem 1.9.0-1
  luarocks install dkjson 2.11-1
  luarocks install luacheck 1.2.0-1
  ```

  CI 用 hererocks 安装 Lua 5.4.6 与 LuaRocks 3.12.2，完整步骤见 `.github/actions/setup-toolchain/action.yml` 与 `.github/workflows/test.yml`。
- **`emmylua_check` 0.25.1**（只有 `lua tools/cli.lua emmylua` 需要）：从 [emmylua-analyzer-rust 0.25.1](https://github.com/EmmyLuaLs/emmylua-analyzer-rust/releases/tag/0.25.1) 下载 `emmylua_check-win32-x64.zip`，解压后把 `emmylua_check.exe` 所在目录加入 PATH；或 `cargo install emmylua_check --version 0.25.1 --locked`。版本不符时 `emmylua` 以退出码 3 报错。
- **外部工具（按需）**：`editor-cli`（`editor`、`screenshot` 的 editor-cli 后端、`deploy --apply` 的编辑器收尾），`curl`（`docs sync`），`pwsh`（`screenshot`）。缺失时对应命令以退出码 3 报「外部工具不可用」。

## 宿主绑定：`.eggy-workspace`

`deploy` 与 `sync` 只作用于**本仓当前这张地图**的 SE 编辑器宿主目录，地址必须显式给出：

1. 环境变量 `EGGY_WORKSPACE` 优先；
2. 否则读仓库根 `.eggy-workspace`（已 gitignore，不入库）中第一行非空、非 `#` 的内容；
3. 都没有就报错。没有隐式默认宿主；值必须是绝对路径。

`.eggy-workspace` 的内容只写一行占位示例所示的绝对路径：

```text
D:/path/to/LuaSource_<你的地图名>
```

临时覆盖（PowerShell）：

```powershell
$env:EGGY_WORKSPACE = 'D:/path/to/LuaSource_<你的地图名>'
lua tools/cli.lua deploy
```

- 文档、issue 与提交里只用占位路径；不要写真实本机路径、用户名或私有目录。
- `EggyAPI.lua` 与 `data/` 只来自本图绑定宿主的 `sync`，不引入其他地图的配置或内部路径。`EggyEditorAPI.lua` 是可选宿主产物，已被 gitignore，lint 与 EmmyLua 也忽略它。

## 命令

`lua tools/cli.lua --help` 列出全部 10 个子命令；`lua tools/cli.lua <子命令> --help` 是各自参数与退出码的单一真源。所有子命令都在仓库根执行。

| 子命令 | 用途 |
| --- | --- |
| `test` | 用 busted 按车道跑测试，缺省 `fast`。 |
| `deploy` | 预览 / 把仓库 `client/` `common/` `server/` 的 `.lua` 镜像到编辑器宿主。 |
| `sync` | 预览 / 把本图宿主的 `EggyAPI.lua`、可选的 `EggyEditorAPI.lua` 与 `data/` 回同步进仓库。 |
| `docs` | 同步并离线检索 SE 官方手册缓存；从 `EggyAPI.lua` 查类型存根。 |
| `editor` | 经 editor-cli 管理编辑器与地图，导出绑定宿主的模型预设映射。 |
| `screenshot` | 抓编辑器 / 游戏画面存 PNG。 |
| `emmylua` | `emmylua_check` 0.25.1 诊断门禁。 |
| `arch-parity` | 核验纯 Lua 架构扫描器与 `uml-viewer ir` 的图口径一致性。 |
| `git-hook-init` | 安装 / 升级本地 pre-commit。 |
| `worktree-init` | 为新 worktree 补齐可跑 `test full` 的本地 hook 安装。 |

退出码：`0` 成功；`1` 业务失败（含测试失败）；`2` 用法错误；`3` 外部工具不可用。

### 测试与门禁

测试金字塔五层划分、目录归位、改动域触发矩阵与实机 E2E 边界以 [测试金字塔与门禁规范](docs/testing-pyramid.md) 为单一真源。

```sh
pwsh -NoProfile -File tools/check.ps1                    # 提交前门禁（10 个默认页增量并行）
pwsh -NoProfile -File tools/check.ps1 -Tier l0,l1        # 按金字塔层级筛选运行（可与 -Fresh 组合）
pwsh -NoProfile -File tools/check.ps1 -All               # 补跑 5 个慢页（LoadProbes/Transport/Revive/Growth/RepairMatrix）
pwsh -NoProfile -File tools/check.ps1 -Fresh             # 里程碑收口全量冷跑 15 页（PR CI 按层级分作业跑 -Tier <tier> -Fresh）
pwsh -NoProfile -File tools/check.ps1 -Page Contracts,Lint # 定向并行跑指定 Gate 页（日常勿加 -Fresh）
lua tools/cli.lua test                        # 缺省 fast
lua tools/cli.lua test fast --compact         # L0 契约+语法/Lint + L1 纯规则单测
pwsh -NoProfile -File tools/check_gameplay.ps1 -SelfTest # TLA+ 模型和两个门禁负例
pwsh -NoProfile -File tools/check_mutations.ps1         # 三项定向变异
lua tools/cli.lua test game --compact         # 完整玩法回归（含 integration 与 slow 矩阵）
lua tools/cli.lua test tools --compact        # 工具与工程检查（cli/probes/load/slow 传输）
lua tools/cli.lua test full --compact
lua tools/cli.lua test full --tracked-only --compact
lua tools/cli.lua test fast --compact -- --filter=<用例名>
lua tools/cli.lua emmylua
```

- **统一入口**：[check.ps1](tools/check.ps1) 用 [AgNesse](https://github.com/unclebob/agnesse) 并行执行 `tools/agnesse/AgNesseRoot/Gates/` 的 15 个分级页面，每页在 frontmatter `tags` 中声明唯一金字塔层级（`l0`、`l1`、`l2`、`l2.5`、`l3`，其中 `l3` 同步标 `slow`），并写明最小输入闭包（支持 `:(exclude)<path>`）、一条命令与期望退出码。每个测试文件只归一页，且玩法测试目录禁止反向依赖 `tools/`，均由 [仓库契约](tests/native/repo_contracts_test.lua) 守卫。页面缺失、无断言、异常或退出码不符都算失败，日志在 `tmp/agnesse/<运行号>/`。
- **结果复用**：页面通过后按命令、工具版本和 `inputs` 文件内容记回执，存主检出的 `.toolcache/receipts/`，全部一致时显示「未变」。失败不记回执。Luacheck 与 TLC 另按单文件源码、模型和 Lua 导出表复用，存 `tmp/`。`-Fresh` 忽略以上全部。
- **门禁依赖**：需要 PowerShell 7 与 PATH 中的 Python 3。AgNesse 固定到 `tools/check.ps1` 里的 master commit，首次运行时从源码构建到主检出的 `.toolcache/`，各 worktree 共用。未设 `JAVA_HOME_21_X64` 时下载并校验 Temurin JDK 21（约 205 MB）。升级时改 `agnesseCommit`。
- **L0 静态与契约**：[repo_contracts_test.lua](tests/native/repo_contracts_test.lua)（`Contracts` 页）核验架构分层、目录与编码契约；[lint_test.lua](tests/native/lint_test.lua)（`Lint` 页）编译加载全仓 `.lua` 并按 `.luacheckrc` 要求 Luacheck 零告警；`emmylua`（`Emmy` 页）用 `emmylua_check` 0.25.1 扫描三端，超出 `tools/emmylua_baseline.txt` 即失败。
- **L1/L2 车道**：`fast` 跑 L1 纯规则单测（`tests/unit/se_cannon100/`）加 `Contracts` 与 `Lint`；`game` 在 `fast` 上加跑 `integration/`（宿主集成）与 `slow/`（矩阵/枚举）；`tools` 跑 `tests/native/` 下的契约、Lint、`cli/`、`probes/`、`load/` 与 `slow/` 传输集成；`full` 合并 `game` 与 `tools`，裸跑 `busted` 亦使用此档。`--compact` 通过时只输出末行汇总，失败时保留完整详情；`--` 之后的参数原样追加给 busted。
- **TLA+ 与定向变异**：`Gameplay` 用 Java 21 运行 [TLC](tools/check_gameplay.ps1)（首次自动下载并校验 `tla2tools.jar`，反例在 `tmp/tlc/<运行号>/`）；`Mutations` 在临时副本中分别破坏 `ship_control` 的重复输入与过期连接守卫、`profile_store` 的账本重放守卫，要求杀除率 100%。
- CI（`.github/workflows/test.yml`，`windows-latest`，权限 `contents: read`，共享复合动作 `.github/actions/setup-toolchain/action.yml`）按 `fast-gate (L0+L1) → L2 ∥ L2.5 ∥ L3` 分 2 波 4 作业分别执行 `./tools/check.ps1 -Tier <tier> -Fresh`，覆盖全部 15 个门禁页。
- 这些门禁全是静态 / 离线检查，不启动编辑器、不试玩、也不验证玩法运行时；全部通过不代表地图可玩。

新增测试夹具或依赖外部资料时，用 `--tracked-only` 在临时目录中测试当前 Git 索引。先暂存需要验证的修改，工作区中尚未暂存的修改和被忽略的本地资料不参与该轮检查。

实机冒烟、全量装配、绕岛输入和分批验收回执见 [SE 试玩与实机验收](docs/playtest.md)。

### deploy / sync：缺省 dry-run

```sh
lua tools/cli.lua deploy                          # 只打印计划：不写宿主，不连编辑器
lua tools/cli.lua deploy --apply                  # 应用新增 / 修改
lua tools/cli.lua deploy --apply --allow-delete   # 计划含删除时必须同时给出
lua tools/cli.lua deploy --clean --apply --allow-delete
lua tools/cli.lua sync                            # 只打印计划
lua tools/cli.lua sync --apply --allow-delete
```

- 不加 `--apply` 一律 dry-run、零写入。计划里有删除时，必须同时给 `--apply` 与 `--allow-delete`，否则预检失败且零写入。
- `deploy --apply` 按计划先删后写，写完逐字节复核宿主与仓库一致，再做编辑器收尾，并输出 `editor_verified=true`，或 `editor_verified=false reason=<原因>`（例如 editor-cli 缺失、地图未打开）。`editor_verified=false` 不是试玩通过。
- `deploy --clean` 只清理仓库拥有的宿主三端条目，不复制、不做编辑器收尾，同样受 `--apply` / `--allow-delete` 保护。
- 三端顶层的 `_trigger/` 视为编辑器触发生成目录：普通 `deploy` 不复制、不覆盖、不删除，`deploy --clean` 也不清理它。
- `sync` 把文本的 CRLF / CR 归一为 LF，二进制不变；内容未变的文件不重写；全部源读取成功后才落盘；`data/.gitkeep` 是仓库元数据，不参与比较或删除；`eggy.json` 与三端 `packages/` 不回灌。

### docs、editor、screenshot

```sh
lua tools/cli.lua docs sync
lua tools/cli.lua docs sync api <类型名或官方 URL>
lua tools/cli.lua docs search <查询>
lua tools/cli.lua docs get <文档键>
lua tools/cli.lua docs stub <类型名|类型.成员|类型:成员>
lua tools/cli.lua editor status
lua tools/cli.lua editor open --map <id|目录>
lua tools/cli.lua editor export-model-prefabs
lua tools/cli.lua screenshot --info
```

- `docs` 的缓存位于 gitignored 的 `.toolcache/se-manual/`，只在显式 `docs sync` 时刷新；任一下载或解析失败时保留旧缓存。`docs stub` 离线读仓库根 `EggyAPI.lua`。
- `editor open` 省略 `--map` 时取 map_ledger 中最近更新的 SE 地图。`editor export-model-prefabs` 使用本仓绑定的宿主，默认只预览。加 `--apply` 写入宿主后，再按[重开与回同步步骤](docs/assets-and-map.md#混合搬迁流水线与保底重组)执行 `sync`。
- `screenshot` 成功时 stdout 只输出 PNG 的绝对路径（缺省 `tmp/screenshot-<时间>.png`）；缺省后台 PrintWindow，`--backend auto|editor-cli` 等选项见 `screenshot --help`。`screenshot game` 要求编辑器窗口在前台且非最小化。
- 以上只是命令说明，不是已经执行过的编辑器验证。

### 本地钩子

```sh
lua tools/cli.lua git-hook-init
lua tools/cli.lua worktree-init
```

两条都幂等，安装 / 升级同一个 pre-commit：运行 `tools/check.ps1`；已有他人的不同 hook 时拒绝覆盖。`--root <检出根>` 可指定目标（缺省为当前仓库 / 当前目录）。

## 目录

- `client/`、`server/`：客户端与服务端入口及分层代码——`rules/` 存放扁平组织的零引擎依赖纯 Lua 规则与视图投影，`host/` 与 `main.lua` 为轻薄的 SE 引擎适配与组合根。
- `common/`：三端共享纯 Lua，按单向依赖分为 `common/assets/` 与 `common/core/`（L0 零出度基座）、`common/domain/`（L1 领域模型与海域几何）、`common/protocol/`（L2 双端消息契约）；`common/packages/spoke/` 是上游 `spoke` 提交 `dacaae8c5143f763a03af85d22b4f9c4df1f3a01`（短写 `dacaae8`）的只读镜像，共 35 个文件，逐文件校验见 `docs/spoke_vendor_manifest.json`。只经 `common.packages.spoke.api` 导入，不深层引用内部模块。
- `tools/arch_policy/`：可执行架构契约单一真源（`levels.edn` 与 `policy.json`），驱动仓库根 `policy.edn` 投影校验、单向依赖、显式禁向与全父视图投影环守卫（决策见 `docs/adr/0008-clean-architecture-layering.md`）。
- `data/`、`EggyAPI.lua`：本图绑定宿主回同步的数据与 API 存根；`EggyEditorAPI.lua` 可选且被 gitignore。
- `tools/`：CLI 与工具；`tests/`：busted 测试；`docs/`：文档与 manifest；`.github/workflows/test.yml`：只读 CI。
- 编码与审查标准见 `CODING_STANDARD.md`；agent 专用指引在 `docs/agents/`。
