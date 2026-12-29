# 独立视觉层容器与 #106 静态优化及场景校验集成契约调研

- **对应工单**：`#114`（父决策地图：`#112`）
- **关联工单**：`#106`（含 `#108`、`#109`、`#110`、`#111`）
- **调研范围**：纯只读查证仓库一手源码、场景回执与 GitHub 工单契约，不修改编辑器场景或业务代码
- **一手来源**：
  - 编辑态布景与校验：`tools/e2e/m3_scene.lua`、`tools/e2e/m3_scene.ps1`、`tools/e2e/m1_scene.lua`、`tools/e2e/m1_scene.ps1`、`tools/e2e/m1_scene_probe.lua`、`tools/e2e/world_asset_probe.lua`
  - 海图与资产真源：`common/domain/sea_map.lua`、`common/domain/scene_config.lua`、`common/assets/official_catalog.lua`、`common/assets/migrated_manifest.lua`、`common/core/constants.lua`
  - 运行时与物理查询：`client/host/reward_presenter.lua`、`client/rules/reward_view.lua`、`client/host/runtime.lua`、`client/rules/sync_client.lua`、`client/main.lua`、`client/host/combat_hud.lua`、`client/host/combat_vfx.lua`、`server/host/runtime.lua`、`server/host/projectile_cast.lua`、`server/rules/pickups.lua`、`server/rules/area_sync.lua`
  - 仓库契约与测试：`tests/native/repo_contracts_test.lua`、`policy.edn`、`tests/native/probes/m3_scene_test.lua`、`tests/native/probes/m1_scene_test.lua`、`tests/support/scene_editor_fixture.lua`、`tests/unit/se_cannon100/m1_reward_view_test.lua`、`tests/unit/se_cannon100/integration/m3_client_presentation_test.lua`、`tests/unit/se_cannon100/official_catalog_test.lua`、`tools/agnesse/AgNesseRoot/Gates/{Contracts,UnitRules,UnitHost,E2EProbes}.md`
  - 场景回执与引擎规范：`docs/m3-scene-receipt.json`、`docs/m1-scene-receipt.json`、`docs/assets-and-map.md`、`EggyAPI.lua`、`.agents/skills/eggy-se-perf/references/static-optimization.md`、`#106`/`#108`/`#109`/`#110`/`#111`/`#112`

## 结论速览

| 调研主题 | 核心架构契约结论 | 关键硬红线 |
| --- | --- | --- |
| 1. 独立无碰撞视觉容器 | 在 `World` 顶层建立唯一独立 `Folder` `sea_visual_layer`，内部分 `harbor_markers` / `island_landmarks` / `sea_boundaries` / `proto_ab` 子组，优先使用 `RenderUnit`，以 `VisualLayerOwner` + `VisualLayerKey` 标识归属并支持整棵一键回滚 | 严禁塞入四港 `Folder`（硬锁 `8` 子件）、`sea_environment`（`#108` 硬锁 `22` 件）或 `海岛2`/`AG5`/`AH9_*`；节点禁用碰撞与查询，命名不含 `_树干_`/`_绿地岩石`/`_海岛石头`；`#110` 静态优化按「核心基线桶 `394 + 649` + 扩展视觉桶全量 `true`」双口径校验 |
| 2. 岛心碎花草减噪兼容性 | 首选对目标杂色碎花草执行**纯隐藏（`ModelVisible = false` + `CastShadow = false`）**；严禁删除，也不建议直接对 `海岛2` 直接子花草执行位移/下沉 | 严禁删除节点（会破坏 `355` 无碰撞装饰计数、`1,034` `PresetLink`、`#base:GetDescendants() == 84` 与 `m1_scene.lua` 具名查找）；严禁隐藏或删改 8 棵树冠（触发 `m3_scene.lua:291` `缺少对应树冠` 断言） |
| 3. 客户端动态特效接入点 | 宝箱垂直光柱与漂流瓶贴水水圈零协议改动，完全收敛于 L4 宿主壳层 `client/host/reward_presenter.lua`，以 `model.beaconUnit` 1:1 强绑定至 `self.models[key]`，生老病死全部收口于 `_create_model` / `set_model_position` / `_destroy_model` | 必须先建主模型再 `safe_call` 建伴生特效；更新 `tests/unit/se_cannon100/m1_reward_view_test.lua` 中既有 `EffectUnit`/`RenderUnit` 计数断言并补齐 7 项生命周期防孤儿用例；若新增 `official_catalog` 条目须同步更新 `official_catalog_csv_index.csv` |

---

## 一、独立无碰撞视觉容器契约（`sea_visual_layer`）

### 1.1 现图场景树基线与全部既有校验硬约束

基于 `docs/m3-scene-receipt.json:7-22`、`docs/assets-and-map.md:209-225` 与 `#106` 实测数据，当前五岛四港场景基线为：

- **顶层根节点**：`16` 个（原图 `9` 根 + M3 扩建 `7` 根：`中央宝箱岛`、`左上宝箱岛`、`左下宝箱岛`、`右下宝箱岛`、`harbor_north`、`harbor_south`、`harbor_west`）。
- **对象与预设总量**：全图递归 `2,126` 节点（`World:GetDescendants()` 为 `2,127`，多 `1` 个引擎内置 `EditEgg`），其中 `WorldUnit = 1,005`（`649` 静态碰撞体 + `355` 无碰撞装饰 + `1` `大地板`）、`RenderUnit = 23`（`16` 道港门电墙 + `6` 块 `sea_environment` 海床浅滩 + `1` `绕岛试航水面`）、`SpawnLocationUnit = 2`、`SkinUnit = 1`、`PresetLink = 1,034`；图内预设 `92` 个。

逐条核对四个核心脚本与双端运行时的硬约束，可确定**哪些容器绝对不可挂载新布景、以及为什么必须独立建顶层 `Folder`**：

| 既有文件与行号 | 强制校验内容 | 对视觉层挂载的约束含义 |
| --- | --- | --- |
| `tools/e2e/m3_scene.lua:79-99` | `scene.inspect()` 仅按海图 9 个站点名查找根，要求样板存在、M3 7 根带 `M3SceneSite` 属性 | **不阻止** `World` 顶层新增独立 `Folder`，只要不与 9 个岛港根重名 |
| `tools/e2e/m3_scene.lua:358-373` | `check_port()` 硬锁 `assert(#root:GetChildren() == 8, site.id .. " 固定件数量异常")`，逐项校验 4 环礁 + 4 电墙 | **严禁**将港门灯柱、木桩、港灯挂进任意 `harbor_*` `Folder` |
| `tools/e2e/m3_scene.lua:204-212, 269-299` | `terrain()` 遍历岛/港根全部 `GetDescendants()` 中的 `WorldUnit`，`scene.collision()` 按 `_树干_([1-5])$`、`_绿地岩石`、`_海岛石头` 判定物理开关 | 新增节点若误入岛港子树且命名撞关键字或开启碰撞，会立刻触发碰撞体断言 |
| `tools/e2e/m3_scene.lua:389` | `assert(#boxes == 5 * 45 + 4 * 106, "碰撞体总数异常")`（硬锁 `649` 个） | 全图物理碰撞体总数硬锁 `649`，新视觉件必须零碰撞 |
| `tools/e2e/m1_scene.lua:446-447` | `assert(seaEnv, ...)` 与 `assert(#seaEnv:GetChildren() == 1 + #SEA_ENV_SHOALS, "海底浅滩件数量异常")`（现 `6` 件，`#108` 扩为 `22` 件） | **严禁**将新布景塞入 `sea_environment` |
| `tools/e2e/m1_scene.lua:124-132, 561-571` | `originals()` 序列化 `海岛2` 与 `海岛2/树干碰撞` 下全部 `WorldUnit` 位姿；`rollback()` 硬锁 `#base:GetDescendants() == 84` 与 `AH9_1..4` 子孙数 `84/86` | **严禁**将中央岛/东北岛地标或花草替换件挂入 `海岛2`、`海岛2/AG5` 或任意环礁 `ModelUnit` 下 |
| `tools/e2e/m1_scene.lua:110-117`、`server/host/runtime.lua:26-31` | 全树扫描 `SpawnLocationUnit`，要求 `#spawns == 2` 且 `Capacity == 1` | `sea_visual_layer` 内严禁包含任何 `SpawnLocationUnit` |
| `server/host/projectile_cast.lua:27-36`、`client/host/combat_hud.lua:847-853` | 服务端弹道与客户端瞄准当前按 `scene.islands` / `scene.harbors` 显式构造 `Include` 根列表 | 顶层独立 `Folder` 不会被 `Include` 过滤器误抓；但注意 `#109` 计划把客户端瞄准评估改为 `Exclude` 过滤 |
| `server/host/ship_body.lua:123` | 服务端船体沿岸避障 `Spherecast` 使用 `Exclude`（仅排除船体与角色） | **极关键**：`World` 下任意新视觉件若误开 `CanCollide`/`PhysicsActive` 会直接撞船；若误开 `CanQuery` 会在 `#109` 改用 `Exclude` 后误截客户端瞄准射线 |
| `tools/e2e/m3_scene.ps1:135-138, 155-165` | `-Action Check` 仅调用 `scene.check()`；`-Action Snapshot/Verify` 额外按 `$now.roots.Count == $before.roots.Count + 7` 与 `$expected` 校验 M3 首次扩建差集 | M3 扩建期的旧 `Before.json` 差集对比脚本只适用于扩建收口；后续视觉批须基于自身独立的基线/回执脚本运行，而 `m3_scene.ps1 -Action Check` 可零改动直接复跑通过 |

### 1.2 推荐容器架构、命名与属性契约

在 `World` 顶层创建唯一独立无碰撞视觉容器 `sea_visual_layer`（类型 `Folder`），与既有 `sea_environment`（负责海底底板 + 21 块水下浅滩）职责正交、互不污染：

```text
World
├── (原图 9 根：含 大地板、绕岛试航水面、海岛2、2×出生点、harbor_east、sea_environment 等，零删除)
├── (M3 扩建 7 根：4 座宝箱岛 + 3 座避风港，零改结构)
└── sea_visual_layer (Folder)
    │   Attributes:
    │     VisualLayerOwner  = "sea_visual_layer"
    │     VisualLayerSchema = "v1"
    │     VisualLayerBatch  = "<ticket_id_or_phase>"   # 如 "proto_115" / "full_map_v1"
    ├── harbor_markers (Folder)                        # 港门灯柱、港岸木桩、暖色港灯
    │   ├── harbor_east_gate_1_pillar_a (RenderUnit)
    │   ├── harbor_east_gate_1_pillar_b (RenderUnit)
    │   ├── harbor_east_dock_post_1 (RenderUnit)
    │   └── harbor_east_lantern_1 (RenderUnit)
    ├── island_landmarks (Folder)                      # 中央岛/外岛大轮廓石拱、礁峰地标
    │   └── island_center_landmark_arch (RenderUnit / ModelUnit)
    ├── sea_boundaries (Folder)                        # 海域外边界浮标与远景标识
    │   └── boundary_east_buoy_1 (RenderUnit)
    └── proto_ab (Folder, 可选：仅样板 A/B 原型验证期启用，验收完毕整组清除)
```

**节点类型与物理开关硬契约**：

1. **首选 `RenderUnit`**（与 `tools/e2e/m1_scene.lua:347-361` 的 `sea_environment` 和 `tools/e2e/m3_scene.lua:347-350` 的港门电墙一致）：纯渲染节点原生无刚体属性（`BodyType`/`PhysicsMeshId`/`PhysicsActive`/`CanCollide`/`CanQuery` 均为 `nil`），从根源杜绝物理碰撞与空间查询污染。
2. **回退使用 `ModelUnit` / `WorldUnit` 时**：若所选官方预设/资产必须经 `World:CreateAsset` 实例化为 `ModelUnit` + `WorldUnit` 子树，入库前必须递归遍历全部后代 `WorldUnit` 强制写入并回读：
   - `PhysicsActive = false`
   - `CanCollide = false`
   - `CanQuery = false`
   - `CanTouch = false`
   - `CastShadow = false`（除非特定地标在 A/B 实测中明确需要投影并单独白名单放行）
3. **命名与类型黑名单**：
   - 严禁包含 `_树干_`、`_绿地岩石`、`_海岛石头`、`出生点`（避免触碰 `m3_scene.lua:206-207` 与各类探针的正则匹配）。
   - 严禁与 16 个既有顶层根同名。
   - 严禁包含 `SpawnLocationUnit` 或带运行时脚本逻辑的触发器节点。

### 1.3 归属标记、幂等增删与一键回滚约定

沿用 `tools/e2e/m3_scene.lua:79-108` 的属性归属守卫（`M3SceneSite`）与 `tools/e2e/m1_scene.lua:152-164` 的容差原位复校模式：

1. **归属标记（Ownership Attributes）**：
   - 容器根 `sea_visual_layer` 写入 `VisualLayerOwner = "sea_visual_layer"` 与 `VisualLayerBatch`。
   - 每个子分组 `Folder` 及直接视觉件写入 `VisualLayerKey = "<group>/<name>"`。
2. **`inspect`（只读核查）**：
   - 查找 `World` 下同名子节点（唯一性检查，重复或类型非 `Folder` 直接报错）。
   - 不存在返回 `"missing"`；存在但 `GetAttribute("VisualLayerOwner") ~= "sea_visual_layer"` 立即报错终止，绝不覆写或删除无本契约归属的同名人工目录。
3. **`place`（幂等落位）**：
   - 按 `group` → `name` 唯一查找：缺失则创建并打 `VisualLayerKey` 标记；已存在则原地复校 `RenderMeshId`/`SkinId`/位姿/颜色/物理关闭标志（位置与缩放差值小于 `0.005`、旋转四元数点积 `>= 0.999999` 时跳过写入，对齐 `tools/e2e/m1_scene.lua:7-8, 152-164`）。
   - 清理同组内已从配置移除的带 `VisualLayerKey` 旧件（仅删除带本单归属标记的对象），保证配置变更后重跑无残留。
4. **`rollback`（一键回滚）**：
   - **全量回滚**：核验 `sea_visual_layer` 为 `Folder` 且 `GetAttribute("VisualLayerOwner") == "sea_visual_layer"`，再遍历其后代确认零 `SpawnLocationUnit` 后，调用 `sea_visual_layer:Destroy()`，一次性无痕移除全部视觉层布景，零触碰其余 16 个根节点。
   - **原型局部回滚**：样板 A/B 期间也可仅销毁 `sea_visual_layer/proto_ab`（或单个子分组），方便快速切换对照方案。

### 1.4 与 `#108` 电墙修缝 / 16 块浅滩及 `#110` 静态优化的零冲突集成

- **与 `#108` 的边界隔离与空间避让**：
  - `#108` 的写操作严格收敛在三处：① `大地板`（关物理/阴影与下沉）、② `sea_environment`（新增 16 块纯渲染浅滩，总数 `6 → 22`）、③ 四港 `Folder` 内 16 道 `harbor_*_gate_*`（靠 `reef_1`/`reef_3` 端头延展 `1.5~2` 单位锚入环礁内部）。
  - 三处写范围与 `sea_visual_layer` **零节点重叠**。
  - **空间协同点**：港门灯柱/木桩布点在 `harbor_markers` 下使用世界坐标（由 `common/domain/sea_map.lua` 港心与门线端点计算得出）。设计东港样板时，靠 `reef_1`/`reef_3` 一侧的灯柱必须预留 `#108` 电墙端头向环礁内延展 `1.5~2 m` 的锚固空间，且视觉轮廓不得探入实测可通航门宽（`g1/g3 = 22.800 m`、`g2/g4 = 20.123~20.410 m`，双船扫球需 `12.647 m`，见 `#106`），避免虽然物理无碰撞却给玩家制造“门洞变窄”的视觉误导。
- **与 `#110` 两阶段 `IsStaticOptimization` 的集成与计数口径**：
  - 按 `.agents/skills/eggy-se-perf/references/static-optimization.md`，`IsStaticOptimization = true` 沿父子树**向下级联**至所有可静态化子孙（`WorldUnit` / `RenderUnit` 等 `editable: true` 类型），而设为 `false` 会**向上级联**所有祖先；静态化后物体在运行时不再作为完整 Unit 进入父子树，脚本无法按名查找或修改。
  - `sea_visual_layer` 下全部静态布景均无需运行时脚本读取或移动，天然满足 `IsStaticOptimization = true` 条件，且应逐项回读验证（尤其对包含 `SkinUnit` 的子件，确认级联一致）。
  - **避免破坏 `#110` 固定计数的双桶口径约定**：
    1. **核心基线桶（`#110` 既有验收硬锁，不变）**：
       - 一阶段纯视觉：`355` 岛港无碰撞装饰 + `16` 门电墙 + `22` `sea_environment` 海床浅滩 + `1` `绕岛试航水面` = **`394`** 个；
       - 二阶段静态障碍：`49` 岩石 + `600` 隐藏树干 = **`649`** 个；
       - 静态优化黑名单：`2` 个 `SpawnLocationUnit` 恒为 `IsStaticOptimization = false` 且 `CanQuery = false`。
    2. **扩展视觉桶（`sea_visual_layer` 动态存在时并入第一阶段同类规则）**：
       - 若场景中不存在 `sea_visual_layer`（例如 `#110` 在视觉层全图铺开前独立验收），扩展桶计数为 `0`，核心桶 `394 / 649 / 黑名单 2` 精确吻合。
       - 若存在 `sea_visual_layer`，其下全部可静态化渲染/装饰叶节点（计为 `N`）统一置为 `IsStaticOptimization = true` 并逐项回读，校验输出明确分为 `core_visual=394`、`visual_layer=N`、`core_obstacles=649`、`spawn_blacklist=2`，既无缝纳入静态优化保障，又不会因为 `N > 0` 触发 `#110` 的固定总数误报。

---

## 二、岛心碎花草减噪兼容性（`海岛2` / `海岛2/AG5`）

### 2.1 `海岛2` 与 `AG5` 内部组织结构及全图精确计数拆解

综合 `docs/assets-and-map.md:103, 143-147, 204, 220`、`tools/e2e/m1_scene.lua:181-304, 561, 566`、`tools/e2e/m3_scene.lua:204-212, 269-299, 389`、`docs/m3-scene-receipt.json:74-78` 与 `#106`，五岛四港场景中全部无碰撞装饰件与 `PresetLink` 的精确结构如下：

1. **单座宝箱岛（以样板 `海岛2` 为例，其余 4 座岛为同结构克隆）**：
   - **上层 `海岛2`（来源 `island_2` / `组件组421`，`12` 美术 `WorldUnit` + `树干碰撞` `15` 段）**：
     - 阻挡岩石（`4` 件，`PhysicsActive/CanCollide/CanQuery = true`）：`03_绿地岩石458`、`04_绿地岩石561`、`07_绿地岩石230`、`09_绿地岩石457`（`tools/e2e/m1_scene.lua:292-295`）。
     - 无碰撞树冠（`3` 件，与 `海岛2/树干碰撞` 下 `15` 段树干同名配对）：`01_棕榈树33`、`05_棕榈树34_1`、`10_棕榈树34`（`tools/e2e/m1_scene.lua:181-203`）。
     - **无碰撞花草灌木（`5` 件，位于岛心半径 `4.2~6.9 m` 周围）**（`tools/e2e/m1_scene.lua:296-300`）：
       - `02_灌木0`：相对岛心 `(+4.2, 0.35, +4.5)`，缩放 `0.43`
       - `06_灌木1`：相对岛心 `(-5.0, 0.34, +4.7)`，缩放 `0.42`
       - `08_玫瑰花丛1`：相对岛心 `(+4.6, 0.38, -4.4)`，缩放 `0.48`（宝箱南偏东）
       - `11_三叶草0`：相对岛心 `(-4.2, 0.38, -4.5)`，缩放 `0.48`（宝箱南偏西）
       - `12_玫瑰花丛0`：相对岛心 `(-2.2, 0.38, +4.7)`，缩放 `0.42`（宝箱北偏西）
   - **内嵌 `海岛2/AG5`（来源 `island_460` / `组件组460`，`16` 美术 `WorldUnit` + `树干碰撞` `25` 段 = `42` 实体/容器节点 + `42` 个 `PresetLink` = `84` 个后代，`tools/e2e/m1_scene.lua:561`）**：
     - 阻挡岩石（`1` 件）：主岛石 `*_海岛石头*`（`tools/e2e/m3_scene.lua:207`）。
     - 无碰撞树冠（`5` 件，与 `AG5/树干碰撞` 下 `25` 段树干同名配对）：`05_棕榈树3205`、`10_椰子树77`、`12_棕榈树3204`、`06_椰子树76`、`09_椰子树78`（`tools/e2e/m1_scene.lua:204-243`）。
     - **无碰撞草丛与独立树冠装饰（`10` 件）**：其中 `tools/e2e/m1_scene.lua:283-286` 显式调位的 4 株草丛为 `03_高草丛643` `(-4.9, 0.42, -1.8)`、`01_尖草丛143` `(+6.4, 0.34, -3.9)`、`07_尖草丛139` `(+4.8, 0.36, -5.6)`、`11_尖草丛141` `(+5.4, 0.35, -5.3)`；其余 `6` 件保留组件组 `460` 原始相对坐标（含贴近岛心宝箱南侧的碎花草/草丛；其精确子件名与相对偏移在仓库源码中未逐一展开，须在下游原型票据进入编辑态后用 `editor-unit` 只读枚举确认）。
2. **全图计数闭环验证（与 `docs/m3-scene-receipt.json:74-78` 及 `#106` 完全吻合）**：
   - **5 座宝箱岛**：每岛 `5` 岩石 + `40` 树干 + `23` 无碰撞 `WorldUnit`（`8` 树冠 + `15` 花草装饰）→ 合计 `25` 岩石、`200` 树干、`115` 无碰撞装饰。
   - **4 座避风港**（每港 2×`组件组460` + 2×`组件组431`，后代各 `84`/`86`，见 `tools/e2e/m1_scene.lua:566`）：每港 `6` 岩石 + `100` 树干 + `60` 无碰撞 `WorldUnit`（`20` 树冠 + `40` 装饰）→ 合计 `24` 岩石、`400` 树干、`240` 无碰撞装饰。
   - **全图总计**：`49` 岩石 + `600` 树干 = **`649` 碰撞体**（`tools/e2e/m3_scene.lua:389`）；`115 + 240` = **`355` 无碰撞装饰件**（`docs/m3-scene-receipt.json:78`）；`649 + 355 + 1 (大地板)` = **`1,005` `WorldUnit`**（`#106`）；且几乎每个从预设实例化的 `WorldUnit` / `ModelUnit` 子件均自带 `1` 个 `PresetLink` 子节点（全图合计 **`1,034` 个 `PresetLink`**，`#106` 明确不批量清理且经核查零断链）。

### 2.2 既有校验断言与 `#106` / `#110` 契约敏感点

逐条检查各校验脚本对花草节点的实际读取方式：

1. **`tools/e2e/m3_scene.lua` 的 `terrain()` 与 `check_island()`（L269-299, L313-343）**：
   - 遍历 `root:GetDescendants()` 中的所有 `WorldUnit`：凡未匹配 `_树干_([1-5])$` / `_绿地岩石` / `_海岛石头` 者，要求 `PhysicsActive = CanCollide = CanQuery = false`（`m3_scene.lua:206-211`），随后记入 `crowns[unit.Name] = true` 并自增 `decor = decor + 1`（`m3_scene.lua:282-284`）。
   - **硬断言范围**：仅校验每棵树的 5 段树干都能在 `crowns` 表里找到同名树冠（`assert(crowns[name], "缺少对应树冠 " .. name)`，`m3_scene.lua:291`），以及 `rockCount == rocks`、`count == trees`、`#stems == trees * 5`（`m3_scene.lua:297`）。
   - **`ModelVisible` 敏感度**：`scene.collision()` **只对 `stem`（树干）检查 `ModelVisible == false`**（`m3_scene.lua:229`），**完全不检查非碰撞装饰件的 `ModelVisible`**！
   - **`decor` 输出行**：`terrain()` 不对 `decor` 做固定数值断言，但 `check_island()` 会把 `decor=%d` 写入回报行（`m3_scene.lua:330`）；只要不删节点，每岛 `decor=23` 完全不变。
2. **`tools/e2e/m1_scene.lua` 的位姿基线与回退断言（L124-140, L283-300, L559-571, L606）**：
   - `build_island()` 直接按名移动 `AG5` 下 4 株草丛（`03_高草丛643`、`01_尖草丛143`、`07_尖草丛139`、`11_尖草丛141`）和 `海岛2` 下 5 株花草（`02_灌木0`、`06_灌木1`、`08_玫瑰花丛1`、`11_三叶草0`、`12_玫瑰花丛0`），其中 `海岛2` 下 5 株使用 `assert(root:FindFirstChild(name), name)`（`m1_scene.lua:288`）——删除即崩溃。
   - `originals()` 将 `海岛2` 直接子 `WorldUnit`（含全部 5 株花草）的 10 元位姿写入 `poses`（`m1_scene.lua:124-140`）——**移动、下沉或缩放这 5 株花草会直接破坏 `m1_scene.ps1` 和 `m3_scene.ps1` 的 `poses` 31 项基线**！
   - `rollback()` 硬锁 `assert(#base:GetDescendants() == 84, "AG5 子树已变化")`（`m1_scene.lua:561`）——删除 `AG5` 下任意 1 株花草（连带其 `PresetLink`）会使后代从 `84` 降为 `82`，直接破坏 `m1_scene` 回退契约。
   - `inventory()`（`m1_scene.lua:584-614`）会导出每个 `WorldUnit` 的 `ModelVisible` 字段。
3. **`#106` / `#110` 静态优化与 `PresetLink` 契约**：
   - `#106` 明确将 `1,034` 个 `PresetLink` 列为不清理基线；`#110` 第一阶段硬锁 `355` 个岛港无碰撞装饰件。
   - 删除节点会导致 `355` 与 `1,034` 同步缩水，造成跨工单计数漂移与潜在 `PresetLink` 差异审计告警。

### 2.3 三种减噪方案对比与安全结论

| 维度 | 方案 A：隐藏（`ModelVisible = false` + `CastShadow = false`）【推荐首选】 | 方案 B：缩小 / 下沉至海床下（如 `Y = -5`）【仅作兜底备选】 | 方案 C：直接删除花草节点【严禁采用】 |
| --- | --- | --- | --- |
| `m3_scene.lua` `terrain` / `decor` | 100% 通过，`decor = 23` 不变 | 100% 通过，`decor = 23` 不变 | 改变 `decor` 输出行；若误碰树冠直接断言失败 |
| `m1_scene.lua` `poses`（31 项） | **完全不变**（零位移、零缩放变动） | **破坏 `poses` 基线**（若触及 `海岛2` 5 株直接子花草）；重跑 `m1_scene` 会拉回 4 株 `AG5` 草丛 | `assert(FindFirstChild)` 直接报错 |
| `#base:GetDescendants() == 84` | **完全不变（84）** | 完全不变（84） | **破坏（每删 1 株少 2 节点）** |
| `#106` `1,034` `PresetLink` 与 `#110` `355` 计数 | **完全不变（`1,034` / `355`）**，零断链 | 完全不变（`1,034` / `355`） | **破坏两项基线计数** |
| 渲染开销与视觉风险 | 零绘制、零阴影，无穿底露头风险 | 仍保留可见网格提交，须严防下沉不足时穿出浅滩或岩石侧面 | 不可逆丢失预设原位姿 |
| 幂等与一键回滚 | 极简：按减噪清单设 `ModelVisible = true` 即完整复原 | 需持久化原始位姿快照才能还原 | 不可按属性原地回滚，只能重克隆整岛 |

**最终安全结论与操作边界**：

1. **首选纯隐藏（`ModelVisible = false`、`CastShadow = false`）**：仅作用于经编辑态实查确认位于宝箱南侧及岛心噪点区的**非树冠花草灌木 `WorldUnit`**。此举零删除、零位移、零 `PresetLink` 变动，完全兼容 `m3_scene.lua`、`m1_scene.lua` `poses`、`#base:GetDescendants() == 84` 与 `#110` 的 `355 / 394` 计数口径。
2. **严禁触碰清单（硬黑名单）**：
   - 每岛 **8 棵树冠**（`01_棕榈树33`、`05_棕榈树34_1`、`10_棕榈树34`、`05_棕榈树3205`、`10_椰子树77`、`12_棕榈树3204`、`06_椰子树76`、`09_椰子树78`）：隐藏会导致树干无冠穿帮，删除直接触发 `m3_scene.lua:291` 失败；
   - 每岛 **5 块岩石**（4 块 `*_绿地岩石*` + 1 块 `*_海岛石头*`）与 **40 段隐藏树干**（`*_树干_[1-5]`）。
3. **两项必须留意的验证细节**：
   - **静态化 + 隐藏组合实机复核**：`#110` 第一阶段会将全部 `355` 个无碰撞装饰件设为 `IsStaticOptimization = true`。已知 600 段树干同样是 `ModelVisible = false` + `#110` 二阶段静态化，但仍建议在东港/东北岛样板原型短试玩中实拍确认“装饰件 `ModelVisible = false` 且 `IsStaticOptimization = true` 时在运行态确实不可见”；若引擎对带皮肤装饰件静态化后忽略 `ModelVisible = false`，则仅对 `AG5` 下未纳入 `m1_scene.lua` 31 项 `poses` 的非具名碎花草降级采用方案 B（下沉至 `Y = -5` 并在脚本中登记原位姿以支持回滚）。
   - **全量 `inventory` 快照更新**：`tools/e2e/m1_scene.lua:606` 的全图对象清单包含 `ModelVisible` 列，因此隐藏花草后需将其作为本轮视觉批的显式属性变更记录到新基线，保存重开后仍保证 `Snapshot`/`Verify` 零差异。

---

## 三、客户端动态特效接入点（`client/host/reward_presenter.lua`）

### 3.1 分层边界与零协议改动链路

- **架构层级**：`client/host/reward_presenter.lua` 位于 L4 宿主壳层（`policy.edn:8`），当前仅 `require` `common.assets.official_catalog`（L0）与 `client.rules.reward_view`（L3），完全符合三端六层单向依赖（`tests/native/repo_contracts_test.lua:142-159`）。
- **零协议改动数据流**：
  - 服务端视野半径固定为 `constants.AREA_VIEW_DISTANCE = 100`（`common/core/constants.lua:9`，由 `server/host/runtime.lua:77` 传给 `area.new`）。
  - `server/rules/area_sync.lua:138-145, 224-240` 按水平距离 `dx^2 + dz^2 <= 100^2` 裁剪可见对象：进入视野或对象新建/更新时放入 `objects[id]`，移出视野或被拾取/击碎后写入 `removed`。
  - **宝箱对象载荷**（`server/rules/pickups.lua:30-38`、`common/domain/sea_map.lua:12, 300`）：`{ kind = "pickup", id = "<prefix>:chest:<siteIndex>:<batch>", item = "chest", batch = <int>, position = { x, y = 1.2, z } }`（五岛固定箱心 `y = 1.2`，被击碎后移除，`180 s` 后以新 `batch` 重刷）。
  - **漂流瓶对象载荷**（`server/rules/pickups.lua:11-14, 158-166`）：`{ kind = "pickup", id = "<prefix>:bottle:<batch>", item = "bottle", batch = <int>, position = { x, y = 0, z } }`（海面 `y = 0`，全图上限 `50` 只、每 `5 s` 补刷 `1` 只）。
  - 客户端 `client/rules/sync_client.lua:249-280` 维护完整镜像 `state.area.objects`；`client/host/runtime.lua:142-148` 派发 `onAreaChanged(instance, res.area.objects, hit, first, last)`；`reward_presenter.compose_runtime_hooks`（`client/host/reward_presenter.lua:617-620`）仅在 `last ~= false` 时触发 `presenter:on_area_changed`，避免同包多次 `hit` 重复同步模型。

### 3.2 `reward_presenter.lua` 中 `models` 全生命周期路径梳理

| 生命周期阶段 | 触发入口（精确行号） | 内部调用链与当前行为 |
| --- | --- | --- |
| 1. 构造初始化 | `reward_presenter.new`（L87-113） | 纯内存初始化 `models = {}`，零引擎节点创建 |
| 2. AOI 进入 / 首次创建 | `on_area_changed`（L522-530）或 `on_snapshot`（L514-515）→ `_sync_models`（L420-448）→ `_create_model`（L391-418） | 筛选 `kind == "pickup"` 且 `item` 为 `"chest"` / `"bottle"` 的合法对象；创建 `RenderUnit`（`Name = "pickup_" .. PICKUP_LABEL[item] .. "_" .. id`，`Position = (x, y + 0.15, z)`，`Scale` 宝箱 `1.0` / 漂流瓶 `0.12`，`CanCollide`/`CanQuery`/`CanTouch`/`PhysicsActive` 全 `false`），写入 `self.models[key]` |
| 3. 幂等复现与位置更新 | `_sync_models`（L430-441）→ `set_model_position`（L80-85） | 若 `object.item == model.item and object.batch == model.batch` 则复用既有句柄；仅在 `old.x/y/z ~= object.position.x/y/z` 时更新 `model.unit.Position` 与 `model.position` |
| 4. 批次换新 / 类型变化 | `_sync_models`（L432-433, L442-447） | `object.item ~= model.item or object.batch ~= model.batch` 时先调用 `_destroy_model(key)` 销毁旧实例，再调用 `_create_model(object)` 重建 |
| 5. AOI 移出 / 拾取消失 | `_sync_models`（L431-433）→ `_destroy_model`（L380-385） | `active[key] == nil` 时立即从 `self.models` 移除并 `destroy_unit(model.unit)`（`Visible = false` → `RemoveFromParent()` → `Destroy()`，见 L64-69） |
| 6. 死亡退场与复活重建 | `on_snapshot`（L511-516） | `result.dead` 为真时调用 `_clear_transient()`（L157-161 → `_clear_models()` 清空全部模型与暴雨）；复活后非死亡快照直接按 `syncState.area.objects` 调 `_sync_models` 重建 |
| 7. 切 scope（重连 / 换入场 / 换航次） | `_check_scope`（L132-145）与 `on_snapshot`（L510） | `entryId|voyageId|connectionEpoch|characterId` 拼接键变化，或 `result.entryChanged or result.voyageChanged` 时立即调用 `_clear_transient()` 清空全部模型 |
| 8. 角色移除与角色重建 | `on_character_removing`（L552-557）与 `_resume_for_character`（L147-155） | 角色移除时置 `pausedForCharacter = true` 并 `_clear_transient()`；后续任意 `on_snapshot`/`on_area_changed`/`on_pickup_claim`/`tick` 检测到 `syncState.characterId ~= nil` 即解除暂停并按 `syncState.area.objects` 调 `_sync_models` 恢复 |
| 9. UI 根意外销毁 vs 显式 `destroy_ui` | `_ensure_ui` 中 `root.Destroying`（L216-223） vs `destroy_ui`（L266-275） | **注意区分**：`root.Destroying` 会调用 `_clear_transient()`（清空 `models`）；而显式 `destroy_ui()` 仅销毁 EUI 节点和信号连接、**不清理 `models`**（因 `_ensure_ui` 重建 UI 前会先调 `destroy_ui()`） |
| 10. 停机彻底清理 | `stop`（L601-608） | 置 `self.stopped = true` → `_clear_transient()` → `destroy_ui()` → 清空引用 |

### 3.3 宝箱垂直光柱与漂流瓶贴水水圈的精确接入点与孤儿特效防线

为确保零孤儿特效且不增加平行状态机，**伴生表现节点必须与 `self.models[key]` 1:1 强绑定**（在每条 `model` 记录中新增 `beaconUnit` 与 `beaconName`/`beaconUri` 字段），全部生老病死收口于以下 **3 个单一控制点**：

1. **接入点 1：创建与资源解析 — `_create_model(object)`（`client/host/reward_presenter.lua:391-418`）**
   - **配置来源**：在 `common/assets/official_catalog.lua` 中登记经 SE 官方资产库实查与样板 A/B 选定的光柱（如 `official_catalog.lua:149` 备选 `official://effect/158` 或实测更优的垂直光柱特效/半透明 `RenderUnit`）与漂流瓶水圈条目，按 `object.item`（`"chest"` / `"bottle"`）查表读取 `assetUri`，严禁硬编码未登记 URI。
   - **创建顺序（防半初始化孤儿）**：
     1. 必须先创建主模型 `unit`；若 `unit == nil` 直接返回 `nil`，绝不提前创建伴生节点。
     2. 再用 `safe_call` 创建伴生节点 `beaconUnit`（宝箱命名 `fx_宝箱光柱_<id>`，漂流瓶命名 `fx_漂流瓶水圈_<id>`）：
        - 若为 `EffectUnit`：设置 `EffectId`、`Position`、`Scale`、`ForceLoop = true`（`EggyAPI.lua:7154`：开启后强制循环播放），`Parent = self.world`。
        - 若为纯 `RenderUnit`（例如半透明贴水圆环/光柱网格）：强制 `CanCollide = false`、`CanQuery = false`、`CanTouch = false`、`PhysicsActive = false`、`CastShadow = false`，`Parent = self.world`。
     3. **高度偏移契约**：
        - 宝箱 `object.position.y = 1.2`（岛心上方 `1.2 m`），垂直光柱基准按 `object.position.y + CHEST_BEACON_Y_OFFSET`（待实机 A/B 确认枢轴，贴箱心或底面）；
        - 漂流瓶 `object.position.y = 0`（海面标高 `0`，深水 2.0 渲染顶面 `0.005`，见 `tools/e2e/m1_scene.lua:18`），贴水水圈必须设 `BOTTLE_RING_Y_OFFSET >= 0.02~0.05` 防止与海面 Z-fighting。
     4. **失败降级隔离**：伴生节点创建返回 `nil` 时，主体宝箱/漂流瓶仍正常返回并显示，不中断主玩法拾取。
     5. **停机竞态守卫**：若创建过程中 `self.stopped` 变为 `true`，立刻销毁刚创建的 `unit` 与 `beaconUnit` 并返回 `nil`。
2. **接入点 2：位姿同步 — `set_model_position(model, position)`（`client/host/reward_presenter.lua:80-85`）**
   - 在更新 `model.unit.Position` 的同一函数内，若 `model.beaconUnit` 存在，同步写入 `model.beaconUnit.Position = Vector3.New(position.x, position.y + beaconYOffset, position.z)`。保证对象移动修正时，主模型与光柱/水圈零脱节。
3. **接入点 3：统一销毁 — `_destroy_model(key)`（`client/host/reward_presenter.lua:380-385`）**
   - 先执行 `self.models[key] = nil`，再依次调用 `destroy_unit(model.unit)` 与 `destroy_unit(model.beaconUnit)`（均执行 `Visible = false` → `RemoveFromParent()` → `Destroy()`）。
   - **天然覆盖全部 7 条退场与防孤儿路径**：因为 `_clear_models()`（L387-389）循环调用 `_destroy_model(key)`，而 `_clear_transient()`（L157-161）调用 `_clear_models()`，所以只需收口在 `_destroy_model` 就能一次性封死以下全部孤儿来源：
     - AOI 离开 `100 m` 视野 / 宝箱被击碎 / 漂流瓶被拾取；
     - 同 ID 换 `batch` 或换 `item` 重建；
     - 玩家死亡（`on_snapshot` `result.dead`）；
     - 切 scope（`entryId`/`voyageId`/`connectionEpoch`/`characterId` 任一变更）；
     - 角色移除（`on_character_removing`）；
     - UI 根意外销毁（`root.Destroying`）；
     - 客户端停机（`stop()`）。
4. **额外性能与可观测性护栏**：
   - **禁止每帧重建**：`tick()`（L559-572）仅推进提示队列与暴雨跟踪，严禁在 `tick()` 中每帧重建或无条件 `Restart()` 拾取伴生特效；视野内最多 `5` 宝箱 + 最多 `50` 漂流瓶（`server/rules/pickups.lua:12`，实际 `100 m` 半径内通常为个位数），每个拾取对象严格上限 `1` 个伴生节点。
   - **`Destroy` 失败兜底（可选增强）**：参照 `client/host/combat_vfx.lua:80-90` 的 `pendingDestroy` 机制，如实机压测发现偶发 `Destroy()` 异常，可在 `reward_presenter` 中记录销毁失败句柄并在 `tick()` 补删。
   - **`get_models()` 向后兼容扩展（L574-583）**：既有实机探针 `tools/e2e/m1_contest_probe.lua:187-191, 229-231` 仅读取 `model.id` 与 `model.item`；在 `get_models()` 返回条目中保留全部旧字段并追加 `beaconUnitName`、`beaconUri` 两个只读观测字段，既不破坏探针，又方便单测与实机自检断言。

### 3.4 需同步覆盖的离线测试文件、门禁页与断言点

| 归属门禁页 | 测试文件 | 既有耦合点（避坑必看） | 必须同步更新 / 新增的断言 |
| --- | --- | --- | --- |
| **`UnitRules`**（`tools/agnesse/AgNesseRoot/Gates/UnitRules.md`） | `tests/unit/se_cannon100/m1_reward_view_test.lua`（**注意：当前全部 `reward_presenter` 宿主测试均在此文件 L422-942，而非 `integration/` 目录**） | **高危计数冲突点**：现有用例直接按节点 `Kind` 统计总数——`RenderUnit` 计数见 L557-558、L578-579、L587；`EffectUnit` 计数见 L670-671、L711、L720、L722、L744-745、L762-763、L773-774、L790-791、L797、L804-805、L809-810（其中 L720 在复活重建 `chest_a` 后断言 `alive_count("EffectUnit") == 0`！） | 1. 拆分辅助统计：区分主体拾取模型（`pickup_*`）、暴雨（`fx_奖励暴雨`）与伴生特效（`fx_宝箱光柱_*` / `fx_漂流瓶水圈_*`），避免新伴生节点误伤既有暴雨断言；<br>2. 新增 7 项核心断言：① 宝箱→光柱、漂流瓶→水圈各自创建及 `Y` 偏移/属性正确；② 重复同包 `onAreaChanged` 零重复创建；③ 坐标更新时伴生节点跟随移动且不重建；④ `batch`/`item` 变更时旧伴生 `_destroyed == true`、新伴生重建；⑤ AOI 移出与拾取消失零孤儿；⑥ 死亡、切 scope（`entryId`/`voyageId`/`connectionEpoch`）、`onCharacterRemoving`、`rootNode.Destroying`、`stop()` 五路径全清零且复活/角色重建自动恢复；⑦ 伴生 `CreateUnit` 失败返回 `nil` 时主模型不受影响 |
| **`UnitRules`** | `tests/unit/se_cannon100/official_catalog_test.lua` + `tests/fixtures/se_cannon100/official_catalog_csv_index.csv` | `official_catalog_test.lua:5, 57-85` 强制校验 `common/assets/official_catalog.lua` 中每条 `official://` 资源的 `csvRef` 与 `data/OfficialAsset.lua` 一致 | 若新增宝箱光柱 / 漂流瓶水圈目录项，必须同步补齐 `official_catalog_csv_index.csv` 交叉索引并确保全套目录契约测试通过 |
| **`UnitHost`**（`tools/agnesse/AgNesseRoot/Gates/UnitHost.md`） | `tests/unit/se_cannon100/integration/m3_client_presentation_test.lua`（基于 `tests/support/combat_scene.lua` 挂载完整 `client/main.lua`） | 当前 `integration/` 下无直接断言 `main.rewardPresenter` 伴生特效的用例 | 补齐 1 条客户端完整装配冒烟用例：通过 `s.runtime.hooks.onAreaChanged` 推入宝箱与漂流瓶，验证经 `client/main.lua` 组合钩子后 `main.rewardPresenter:get_models()` 与 `s.world` 中伴生特效随 AOI 进出与 `s.runtime:stop()` 完整回收 |
| **`Contracts` / `Lint` / `Emmy`** | `tests/native/repo_contracts_test.lua`、`tests/native/lint_test.lua`、`tools/emmylua.lua` | L4 宿主层单向依赖、LF/无 BOM/末尾换行、`policy.edn` 分层守卫 | 代码改动后运行 `lua tools/cli.lua test fast --compact`、`lua tools/cli.lua test game` 与 `pwsh -NoProfile -File tools/check.ps1` |

---

## 四、给下游 4 个样板原型票据的工程护栏清单

1. **场景容器护栏（所有编辑态视觉原型共用）**：
   - 所有新增静态视觉件统一放进顶层独立 `Folder` `sea_visual_layer`（原型期放 `sea_visual_layer/proto_ab`），打 `VisualLayerOwner` / `VisualLayerKey` 属性，支持一键回滚。
   - 严禁向 `harbor_*`（硬锁 `8` 子件）、`sea_environment`（`#108` 硬锁 `22` 件）、`海岛2`/`AG5`/`AH9_*` 下塞入任何新节点；严禁删除原图 `9` 根；严禁移动五岛四港坐标；全图碰撞体硬锁 `649` 个。
   - 所有新节点优先 `RenderUnit`；若用 `ModelUnit`/`WorldUnit` 须递归关闭 `PhysicsActive`/`CanCollide`/`CanQuery`/`CanTouch`（防止被 `server/host/ship_body.lua` 撞船或在 `#109` 后误截客户端瞄准射线），命名不含 `_树干_`/`_绿地岩石`/`_海岛石头`/`出生点`。
2. **与 `#108` / `#110` 协同护栏**：
   - 东港港门灯柱/木桩/港灯原型须为 `#108` 电墙靠 `reef_1`/`reef_3` 端头延展 `1.5~2 m` 预留锚固空间，且视觉轮廓不得侵入实测门洞净宽。
   - 正式纳入 `#110` 第一阶段静态优化时，采用「核心基线桶 `394 + 649` + 扩展视觉桶 `sea_visual_layer` 全量 `IsStaticOptimization = true`」双口径校验，不污染 `#110` 既有核心计数，且 `2` 个 `SpawnLocationUnit` 永远停留在黑名单（`IsStaticOptimization = false`、`CanQuery = false`）。
3. **东北岛宝箱与岛心花草减噪原型护栏**：
   - 严禁删除任何花草节点；严禁隐藏或删改 8 棵树冠、5 块岩石、40 段树干。
   - 进入编辑态先只读枚举 `海岛2` 与 `海岛2/AG5` 下贴近宝箱南侧的杂色碎花草具体名称，首选 `ModelVisible = false` + `CastShadow = false` 隐藏；在原型试玩中同步复核 `ModelVisible = false` + `IsStaticOptimization = true` 组合在运行态确实不可见。
4. **客户端宝箱光柱 / 漂流瓶水圈原型护栏**：
   - 零协议改动，复用 `AREA_VIEW_DISTANCE = 100 m`，全部改动收敛在 `client/host/reward_presenter.lua` 与 `common/assets/official_catalog.lua`（含 `official_catalog_csv_index.csv`）。
   - 伴生节点 1:1 挂在 `self.models[key].beaconUnit`，严格收口于 `_create_model` / `set_model_position` / `_destroy_model`，并同步更新 `m1_reward_view_test.lua` 与 `m3_client_presentation_test.lua` 覆盖全部 7 条退场防孤儿路径。
