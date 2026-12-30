# 五岛四港独立静态视觉层、双桶静态优化契约与客户端动态信标

M3 五岛四港场景在完成物理消雷与两阶段静态优化（#106）后，具备稳定的 649 个静态碰撞体、16 道双船可通行门洞、20 条净空航线与 15 条校准炮弧，但仍存在海面高频白噪、逻辑边界处海面硬切、港门阴影黑带、四港与五岛同质化、远距缺乏主地标以及宝箱/漂流瓶远距辨识度偏低等视觉可读性问题。本决策确立在不触碰既有碰撞拓扑、海图坐标与服务端同步协议的前提下，完成静态视觉层落地与动态拾取信标闭环的架构边界。

核心架构决策如下：

- **顶层独立静态视觉容器 `World/sea_visual_layer`**：所有新增静态布景统一收敛于唯一顶层 `Folder` `World/sea_visual_layer`（按 `harbor_markers`、`island_landmarks`、`sea_boundaries` 三个顶层分组组织），根挂 `VisualLayerOwner`、`VisualLayerSchema`、`VisualLayerBatch`，子分组与全部 493 个叶 `RenderUnit` 挂 `VisualLayerOwner`、`VisualLayerKey` 与 `VisualLayerBatch`。节点一律无物理/查询/触碰字段、关闭 `CastShadow`、开启 `IsStaticOptimization = true`，命名禁止包含 `_树干_`、`_绿地岩石`、`_海岛石头`、`出生点`，由 [m3_visual_layer.ps1](../../tools/e2e/m3_visual_layer.ps1) 提供缺省零写入 `Plan`、显式 `-Apply` 幂等落盘、只读 `Check` 与带归属/批次校验的无痕 `Rollback`（支持整棵与 `-Group`/`-Batch` 局部回滚，删除均须 `-Apply -AllowDelete`）。
- **双桶静态优化契约**：[m3_scene.lua](../../tools/e2e/m3_scene.lua) 的 `static_optimize` 升级为双桶逐件回读。核心基线桶硬锁不变（一阶段 394 纯视觉 + 二阶段 649 静态障碍 + 黑名单 2 出生点 + `大地板` 非静态）；当 `World/sea_visual_layer` 存在时，其归属校验与全部叶节点及伴随 `SkinUnit` 纳入独立扩展视觉桶全量静态化，避免新布景污染核心 394 计数或漏开静态合批。
- **五岛碎花草 `LIGHT` 纯隐藏**：五座宝箱岛宝箱正南共 20 株碎花草仅设置 `ModelVisible = false` 与 `CastShadow = false`，保留节点、`IsStaticOptimization = true` 与既有 `AG5` 84 后代及 355 非碰撞装饰计数，实现零删减噪且可无痕回滚（编辑态静态缓存延迟刷新，运行态实测 100% 不可见）。
- **`Water-B` 降噪、柔浅滩、外海延伸与大气雾双保险**：采用 `Water-B` 降噪水体与 21 块柔和浅滩调色（几何位姿不变）；纯视觉外海与深海床受 SE 引擎实测单个 `RenderUnit` 单轴 `Scale` 硬上限 `1000 m` 钳位至 `(1000, 4, 1000)` / `(1000, 0.5, 1000)`（覆盖 `±500 m`，`common/domain/sea_map.lua` 逻辑海域 `[-300, 300] × [-262.5, 262.5]` 不变）；编辑态在 `Lighting` 下持久化 `sea_atmospheric_fog`（`Start=150 m`, `End=480 m`, `Density=6.0`），并由客户端 [sea_fog_fallback.lua](../../client/host/sea_fog_fallback.lua) 在启动时幂等复核（编辑态已持久化则 `reused` 原样复用，缺失时自动补齐）。
- **零协议改动的客户端动态拾取信标**：[reward_presenter.lua](../../client/host/reward_presenter.lua) 在现有 `AREA_VIEW_DISTANCE = 100 m` 区域同步链路内，以 `models[key].beaconUnit` 与宝箱/漂流瓶模型保持 1:1 同步创建与销毁（宝箱垂直光柱 `official://mesh/54531` 击破即灭、刷新重亮；漂流瓶贴水单环水圈 `official://mesh/59269` 随拾取/移除零孤儿清理），不新增服务端协议字段或远程事件。

## Considered Options

- **将港门灯柱、港岸道具、石拱与浮标直接挂载进既有 `harbor_*`、`sea_environment` 或五岛 `ModelUnit`**：会导致每港直接子节点突破 8 个、`sea_environment` 突破 22 个、`AG5` 后代偏离 84、核心视觉静态基线 394 失效，且无法按批次独立回滚。
- **删除五岛碎花草节点或下沉位移**：破坏既有预设引用与 `poses`/装饰数量守卫，增加回滚复杂度与误删风险。
- **仅靠大气雾而不做纯视觉外海延伸**：实机 A/B（#115）证伪，玩家在 `X = 270 m`（距边界仅 `30 m`）仍直视海面几何断崖，必须配合外海延伸与稀疏红白浮标。
- **扩展服务端协议全图推送宝箱光柱状态或采用高粒子特效/29.5 m 巨峰地标**：引入协议版本升级与跨端状态同步负担；高粒子特效与巨型地标在混战可读性与绕岛遮挡实机 A/B（#117、#118）中被淘汰。

## Consequences

- `World/sea_visual_layer` 成为后续所有纯静态视觉布景的唯一合法容器，新增件须经双桶静态优化契约与 `m3_scene.ps1 -Action Check` 守门；核心 649 碰撞体、16 门净宽、20 条航线与 15 条炮弧守卫继续零妥协生效。
- 场景回执 [m3-scene-receipt.json](../m3-scene-receipt.json)、[assets-and-map.md](../assets-and-map.md) 与 [release_manifest.lua](../../common/domain/release_manifest.lua) 同步冻结至 `17` 根 / `2,730` 对象的新发布基线，作为 M4 实机验收（#86 `M4-C1`）的冻结候选场景版本。
- 宝箱垂直光柱与漂流瓶单环水圈受限于既有 `100 m` 区域视野，100 m 以外的宏观定向由中央岛 `17.5 m` `32°` 海蚀石拱、五岛轮廓与四港 `CB_accent` 方位色承担。
