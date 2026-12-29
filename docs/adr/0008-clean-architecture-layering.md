# 三端六层单向 Clean Architecture 与可执行架构守卫

`se-cannon100` 是三端物理隔离（`client/`、`common/`、`server/`）的 SE 状态同步海战地图仓库。早期按里程碑时间轴建目录（`common/m0..m3`、`client/rules/m3`、`server/rules/m3..m4`）导致 `common.{m0,m1,m2}` 形成命名空间投影环（11 条因果边）、保留了 M1 过渡重导出壳，且 `client/rules/` 通过 `pcall(require, "data.CustomAsset")` 直接耦合宿主回同步表。

本仓收敛为三端共用的六层内向外单向依赖模型，并拆除全部里程碑子目录与 M1 过渡壳：

- **L0（共享基座）**：`common.assets`、`common.core`（零出度基座与手工资产清单，彼此互禁）。
- **L1（共享领域层）**：`common.domain`（双端共享战斗、成长、配件、海域几何与业务目录规则）。
- **L2（共享协议层）**：`common.protocol`（双端消息构造与载荷校验）。
- **L3（端内纯规则层）**：`client.rules`、`server.rules`（扁平组织，零引擎全局，不读 `data.*` 与 `spoke`）。
- **L4（宿主壳层）**：`client.host`、`server.host`（SE 引擎适配、UI 呈现、存储、物理与外部依赖适配；`:common.packages.spoke` 与 `:data` 锚定于本层）。
- **L5（组合根）**：`client.main`、`server.main`（极薄入口，只装配宿主壳层与共享配置，不直连端内纯规则层）。

层序与边界由 `tools/arch_policy/levels.edn` 与 `tools/arch_policy/policy.json` 作为单一真源，经编译校验驱动 `policy.edn` 投影防漂移、全父命名空间视图投影环检测（Tarjan SCC）、R1 至 R6 显式禁向规则、沙箱与引擎全局守卫，以及全覆盖负向合成图测试（`tests/native/cli/arch_policy_test.lua`）。本地可通过 `lua tools/cli.lua arch-parity` 复核纯 Lua 扫描器与 `uml-viewer ir` 的逐项集合等价性。

## Considered Options

- **保留里程碑目录，仅在 `policy.edn` 单文件点名排层**：零文件搬迁，但无法消除 `parent:common` 中的 `{m0, m1, m2}` 投影环，且历史提交持续向时间轴目录增量写入，配置维护债随新文件线性增长。
- **按端错开子层秩（`server` 与 `client` 分占不同 rank）**：一维整数偏序在数学上无法双向拦截无上下游关系的跨端互引，且 `uml-viewer scene` 会将一端压在另一端上方制造虚假上下游视觉关系，画布高度与边交叉显著恶化。
- **按业务域拆分 `server/rules/` 子目录或引入六边形 `ports` 层**：实测按业务域拆 `server/rules/` 会在 `session_registry` 与 `island_route`/`berth_allocator` 之间自造 `{account, sea}` 投影环；端内再拆 `domain`/`usecases` 与单实现 `ports` 目录会引爆双端环并违背 `CODING_STANDARD.md`「按需建模与零死状态」。

## Consequences

- `common/m0..m3`、`client/rules/m3`、`server/rules/m3..m4` 及 M1 过渡壳移除，`client/rules/` 仅经参数注入接收宿主提供的自定义图标表，不再调用 `pcall(require, "data.CustomAsset")`。
- `policy.edn` 必须与 `tools/arch_policy/` 保持投影一致，并排除 `packages` 与 `_trigger` 目录，显式声明 `:foreign [:common.packages.spoke.api :data.CustomAsset]`；任何反向边、跨端互引、未分类模块、投影环、动态 `require` 或 `policy.edn` 漂移均在 `test fast` 与 `tools/check.ps1` 阻断。
- 架构守卫零豁免启动；未来如确需调整分层或新增外部门面，须先更新 `tools/arch_policy/` 真源与本 ADR，再同步 `policy.edn` 与负向测试。
