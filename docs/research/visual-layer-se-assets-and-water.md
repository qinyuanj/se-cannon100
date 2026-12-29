# SE 官方场景视觉资产与水体/大气雾编辑态可调参数调研

本文基于蛋仔派对世界版（SE，状态同步）一手权威来源，逐项核实 GitHub Issue #113（父地图 #112）提出的四项场景视觉能力与官方资产问题，为下游视觉原型与场景改造提供可验证的 URI、属性边界与踩坑清单。

## 一手来源与编号口径

本次调研仅采信以下一手源，未操作或修改绑定宿主地图：

1. **仓内工程导出与 API 定义**：`data/OfficialAsset.lua`（含 `--Duplicated Names!` 注释段）、`EggyAPI.lua`、`common/assets/official_catalog.lua`、`common/domain/sea_map.lua`、`common/domain/scene_config.lua`。
2. **仓内现行场景与客户端源码**：`tools/e2e/m1_scene.lua`、`tools/e2e/m1_scene.ps1`、`tools/e2e/m3_scene.lua`、`tools/e2e/m3_scene.ps1`、`client/host/combat_vfx.lua`、`client/host/reward_presenter.lua`、`docs/asset-official-selection.md`、`docs/assets-and-map.md`。
3. **官方 manual 资产目录镜像与团队实机沉淀**：`.teamai/docs/eggy-se/assets/{model,worldunit,renderunit,effectunit}.csv`、`.teamai/docs/eggy-se/assets.md`、`runtime-api-pitfalls.md`、`scene-building-and-3d-geometry.md`、`performance-and-pooling.md`。
4. **SE 云端官方文档检索**：`editor-cli docs search --docset <asset|editor-api|game-api|manual>`。

> **编号隔离与尺寸口径红线**
> - **两代编号严禁混用**：`data/OfficialAsset.lua` 提供运行时/编辑态 `RenderMeshId`/`EffectId` 使用的 `official://mesh/<id>` 与 `official://effect/<id>`；`.teamai/docs/eggy-se/assets/{worldunit,renderunit}.csv` 及 `--docset asset` 提供 `official://preset/<id>`（带 `ModelPrefabId` 指向 `official://mesh/<id>`）。下文仅在两侧 ID 精确匹配时才标注交叉核验，严禁按中文名猜拼 URI 或互换编号。
> - **包围盒数值 2 倍口径差**：交叉比对发现，`.teamai/docs/eggy-se/assets/worldunit.csv` 的「模型尺寸（包围盒半长）」列数值恰为 `--docset asset`（`WorldUnit.xlsx`）同名列数值的一半（例如 `100305 木箱` 在 CSV 中为 `(0.5, 0.5, 0.5)`，在 `WorldUnit.xlsx` 中为 `(1.00, 1.00, 1.00)`；`101704 海盗码头柱` 为 `(1.0, 2.5, 1.0)` vs `(2.00, 5.00, 2.00)`）。下游摆放一律以编辑器内 `Scale = (1, 1, 1)` 实测 `Size` 与 `1×1×1` 方块尺为准。
> - **名实不符与缩略图串图警示**：官方资产库存在多处中文名与实际外观不符或 `model.csv` 缩略图串图条目（如 `official://mesh/250173`「新深水（修复）」在 `model.csv` 被 AI 描述为灌木丛，但实机是深水 2.0 渲染件）。下文已逐条标注核验结果。

---

## 一、避风港门墙（`50258`）可调属性与候选光幕/门顶光效

### 1.1 `official://mesh/50258`（`s10_电墙小`）现状与斜俯视角水面黑带根因线索

- **一手资产核实**：
  - `data/OfficialAsset.lua#L4962`：`["s10_电墙小"] = "official://mesh/50258"`。
  - `.teamai/docs/eggy-se/assets/model.csv#L182`：浅青色半透明竖直水墙，竖长矩形面板上带有水波纹与焦散光影，表面分布流动高光与扩散圆形涟漪。未收录于 `worldunit.csv` / `renderunit.csv`。
  - `tools/e2e/m1_scene.lua#L311-L334`：原生横向跨度 10、纵向跨度 20，绕 X 轴旋转 `-90°` 立起后水幕高 `6.4`（中心 `Y = 3.2`，缩放 `Vector3(span/10, 1, 0.32)`），以独立 `RenderUnit` 创建，显式设置了 `RenderMeshId = "official://mesh/50258"` 与 `SkinId = "official://skin/50258_0"`，其余 12 道门由 `tools/e2e/m3_scene.lua#L118-L137` 从东港克隆并复校旋转四元数。
- **核心发现：16 道港门均未关闭 `CastShadow`**：
  - `editor-cli docs search --docset editor-api`（`RenderUnit.CastShadow`）明确给出：`RenderUnit.CastShadow` 类型 `Bool`，**默认值为 `true`**。
  - 对照 `tools/e2e/m1_scene.lua`：`build_berths()` 为水面（`绕岛试航水面`，L385）、海底（`seabed_deep`）与浅滩（`shoal_*`，L365）均显式写了 `unit:SetProperty("CastShadow", false)`，但 `build_harbor()`（L323-L334）创建 `harbor_east_gate_1..4` 时**遗漏了 `CastShadow = false`**，导致 16 道高 6.4m、跨度 25.456m 的竖直门墙在主光源（`Lighting.Orientation` 默认 `[45, -45, 0]`）下向深蓝水面持续投射整条带状阴影，是斜俯视角水面黑带的首要直接成因。

### 1.2 `RenderUnit` 与 `SkinUnit` 暴露的全部视觉可调属性

结合 `EggyAPI.lua#L6373-L6400`、`EggyAPI.lua#L8360-L8404`、`EggyAPI.lua#L8569-L8604`、`EggyAPI.lua#L1181-L1281` 与 `--docset editor-api`（`RenderUnit` / `SkinUnit` / `MaterialParam`），`50258` 所在 `RenderUnit` 及可选挂载子 `SkinUnit` 支持以下调优杠杆：

| 调控维度 | 归属对象与属性 | 类型 / 范围 / 默认值 | 一手说明与调优用途 |
| --- | --- | --- | --- |
| **消除阴影黑带** | `RenderUnit.CastShadow` | `Bool`，默认 `true` | 设为 `false` 立即关闭门墙投射阴影；启用自定义外观时不生效（当前为官方 Mesh，生效） |
| **整体透明度** | `RenderUnit.ModelAlpha` | `Float` `[0, 1]`，默认 `1` | 调节门墙整体不透明度（0 全透明、1 不透明）；需配有效 `SkinId`（已设 `official://skin/50258_0`） |
| **染色** | `RenderUnit.ModelColor1` | `Color3` | 仅建议写 `ModelColor1`；依据 `.teamai/docs/eggy-se/runtime-api-pitfalls.md` 第 2.1 节，运行时 `UseSkinList=false` 的 `RenderUnit` 写 `ModelColor2~4` 会触发默认皮肤重载并把槽 1 复原 |
| **高度/尺度压缩** | `RenderUnit.Scale` / `Position` | `Vector3` | 现为 `(span/10, 1, 0.32)`、中心 `Y = 3.2`（高 `6.4`）；下调 `Scale.z`（立起后对应竖直高度）与 `Position.y` 可直接压矮门墙视觉体量，同时不影响服务端全高度几何门线拦截 |
| **半透明排序偏置** | `RenderUnit.TransparentRenderBias` + `OcclusionType` | `Int [-15, 16]`（默认 `0`）；`OcclusionType` 默认 `3`（不处理） | **重要限制**（`EggyAPI.lua#L8375`）：`TransparentRenderBias` 仅影响半透明物体，且**仅当 `OcclusionType` 为 `0`（组件半透明）/ `1`（镜头前推）/ `2`（玩家虚影）时生效**；默认 `3`（不处理）时该偏置无效 |
| **材质级覆盖（需挂子 `SkinUnit`）** | `SkinUnit.MaterialParam` → `MaterialAlpha`、`MaterialTransparentMode`、`MaterialCullMode`、`MaterialEmissiveIntensity1`、`MaterialEmissiveColor`、`MaterialEnableBorder`、`MaterialBorderColor/Intensity/Scale`、`MaterialFlowSpeed` | `MaterialTransparentMode`: `-1` 未设 / `1` 不透明 / `2` 半透明混合 / `3` 镂空裁切；`MaterialCullMode`: `-1` 未设 / `0` 不剔除 / `1` 正面剔除 / `2` 背面剔除 | 若仅设 `CastShadow = false` 后斜俯视角仍出现深度写入/双面叠黑或水幕偏暗，可参照 `m1_scene.lua#L386-L400` 挂 `SkinUnit`（`SkinId = "official://skin/50258_0"`）并覆盖 `MaterialParam` 的透明模式、剔除模式与自发光/边缘光；具体哪些通道被 `50258_0` Shader 消费需在编辑器实测确认 |

> **契约联动提醒**：`tools/e2e/m1_scene.lua#L514-L537` 与 `tools/e2e/m3_scene.lua#L359-L374` 的 `check_gate`/`check_wall` 当前严格断言门墙的 `Position.y == 3.2`、`Scale.z == 0.32` 与 `RenderMeshId == official://mesh/50258`，且 `m1_scene.lua#L569` 校验 `#child:GetChildren() == 0`。如原型决定调矮门墙、更换网格或挂载子 `SkinUnit`，必须同步更新两处场景校验脚本。

### 1.3 备选门墙网格（`54479`/`54193`/`54192`）与门顶特效（`4174`/`286`）核实

| 资产 URI | 官方名称 | 一手来源 | 外观与属性核实结论 |
| --- | --- | --- | --- |
| `official://mesh/54479` | `青色竖向光幕` | `data/OfficialAsset.lua#L7657` | 存在于 `OfficialAsset.lua` 的 `54xxx` 光效贴片/光幕号段；**未收录于 `model.csv`/`worldunit.csv`/`renderunit.csv` 与 `--docset asset`**，无一手包围盒与外观文字描述，**待编辑器内实机摆放核对** |
| `official://mesh/54193` | `浅蓝拱形光墙` | `data/OfficialAsset.lua#L6460` | 同上，仅见于 `OfficialAsset.lua`，无 CSV/docset 描述与尺寸，**待编辑器内实机核对** |
| `official://mesh/54192` | `浅蓝波浪水幕` | `data/OfficialAsset.lua#L6462` | 同上，仅见于 `OfficialAsset.lua`，无 CSV/docset 描述与尺寸，**待编辑器内实机核对** |
| （同号段补充）`official://mesh/54475` / `54472` | `青色横向光条框` / `青色细光带` | `data/OfficialAsset.lua#L7649, L7662` | 若门顶仅需细横条光带而非整面水墙，可与上述三项一并在编辑器内试摆比选（无 CSV 描述） |
| `official://effect/4174` | `方形传送门` | `data/OfficialAsset.lua#L311`；`effectunit.csv#L745`；`--docset asset`（`EffectUnit.xlsx` `official://preset/4174`） | **双源一致**：双层霓虹容器形发光门框，外层为浅蓝色发光轮廓带柔和光晕，内层为深蓝色填充、中间带矩形开口；偏现代霓虹科技风，且内层带深蓝填充，跨度 `25.456m` 下需实测非均匀缩放是否拉伸失真 |
| `official://effect/286` | `传送门2` | `data/OfficialAsset.lua#L29`；`effectunit.csv#L65` | **双源一致**：莹亮天蓝色垂直竖立的**椭圆形**能量体，由内向外扩散多层深浅交替光波与科幻粒子光晕；因轮廓为椭圆能量面，更偏传送门而非狭长港口门顶横梁，叠加前需编辑器实拍对比 |

---
## 二、新增布景官方资产候选清单（6 大类）

本节在 `data/OfficialAsset.lua`（含 `--Duplicated Names!` 注释段）、`.teamai/docs/eggy-se/assets/{model,worldunit,renderunit,effectunit}.csv` 与 `editor-cli docs search --docset asset` 中逐类普查并交叉复核。`RenderUnit` 静态纯表现件应使用 `official://mesh/<id>`（并同步设对应默认 `SkinId`，如 `official://skin/<id>_0`，关闭 `CastShadow` 按需设定）；若需编辑器直接拖拽预设则可对照同表中的 `official://preset/<id>`。

> 注：表中 `CSV halfSize` 摘自 `.teamai/docs/eggy-se/assets/worldunit.csv`（或 `renderunit.csv`）原始列，所有尺寸与默认皮肤仍须在编辑器内以 `Scale=(1,1,1)` 实测复核。

### 2.1 港门灯柱

| 推荐度 | `official://mesh` URI（`OfficialAsset.lua`） | 交叉 `preset`（`worldunit.csv` / `--docset asset`） | 官方名（OA / CSV） | 外观描述与适配评估 |
| --- | --- | --- | --- | --- |
| **首选** | `official://mesh/55714`（L4864） | `official://preset/100089`（L32，halfSize `(0.5, 2.75, 1.25)`） | `S12路灯b` / `森林路灯架` | 浅棕色复古木纹柱，带圆形底座、分段柱身与顶部弯曲挂灯臂；与下方 `55709 闪闪油灯` 组合极契合海盗港门木质灯柱 |
| **备选** | `official://mesh/57196`（L7124） | `official://preset/102401`（L739，halfSize `(1.25, 3.0, 0.25)`） | `第五人格_路灯` / `哥特路灯` | 细长黑色金属复古柱身，向上分三灯头配黄色半透明倒锥灯罩，自带暖黄灯罩形态，适合直接立于港门两侧 |
| 备选 | `official://mesh/56709`（L6493） | `official://preset/101704`（L629，halfSize `(1.0, 2.5, 1.0)`） | `海盗码头柱` / `海盗码头柱` | 浅棕木纹圆柱、深棕圆盖、红棕方形底座；自带海盗码头主题，顶部平圆面可直接承托油灯/灯笼作为矮灯柱 |
| 备选 | `official://mesh/55994`（L5309） | `official://preset/100655`（L311，halfSize `(1.25, 4.5, 2.5)`） | `中式灯笼架1` / `中式灯笼架1` | 深红立柱带顶部横梁与灰石基座，偏中式；若整体走欧美海盗木港风需注意风格一致性 |
| 备选 | `official://mesh/40700`（L5626） | `official://preset/103263`（L869，halfSize `(0.5, 3.0, 0.5)`） | `圆路灯` / `圆路灯` | 黑色细长金属柱体配圆形底座，造型偏现代简约 |
| **缺口** | — | — | 传统航海「灯塔」单件 | **未在一手目录中查得纯航海灯塔成品**（`renderunit.csv#L113` 仅有卡通蛋糕混合款 `200049 迷失高塔`，其 `meshId=8000116` 不在 `OfficialAsset.lua`），待编辑器内搜索确认或用灯柱+灯笼组合 |

### 2.2 木桩（系船柱 / 码头桩 / 木栅栏）

| 推荐度 | `official://mesh` URI（`OfficialAsset.lua`） | 交叉 `preset`（`worldunit.csv`） | 官方名（OA / CSV） | 外观描述与适配评估 |
| --- | --- | --- | --- | --- |
| **首选** | `official://mesh/57068`（L7022） | `official://preset/102289`（L724，halfSize `(0.25, 2.0, 0.5)`） | `破旧木条1` / `破旧木条1` | **CSV 明确描述为「浅棕色木质木桩造型，呈柱状，顶部尖锐为斜切面，底部平整，实木木纹清晰」**，最贴合海边礁岸单根木桩；同组 `57069`（`破旧木条2`，顶部 V 形缺口）与 `57070`（`破旧木条3`，平顶方木柱）可混排去重复感 |
| **首选** | `official://mesh/56709`（L6493） | `official://preset/101704`（L629，halfSize `(1.0, 2.5, 1.0)`） | `海盗码头柱` / `海盗码头柱` | 海盗主题浅棕木纹圆柱带深棕圆顶盖与方底座，缩放后天然作为粗壮码头系船桩 |
| 搭配件 | `official://mesh/56710`（L6494） | `official://preset/101705`（L630，halfSize `(2.0, 1.75, 5.0)`） | `海盗码头系缆器` / `海盗码头系缆器` | 海盗主题浅棕与米白木质系缆滚轮组件，适合点缀泊位岸沿 |
| 搭配件 | `official://mesh/57539`（L5508） | `official://preset/102950`（L810，halfSize `(1.0, 1.75, 5.0)`） | `原木围栏` / `圆木围栏` | 两根棕色圆柱立柱支撑两根水平原木横梁，立柱带灰方基座 |
| 搭配件 | `official://mesh/250150`（L6589） | `official://preset/100739`（L325，halfSize `(0.375, 1.0, 3.0)`） | `炸弹人_围栏` / `木质栅栏` | 暖棕五根倾斜竖木条配两横条，卡通海岛风匹配度高 |
| 备选 | `official://mesh/7000205`（L6161） | `official://preset/1204107`（halfSize `(1.0, 5.0, 1.0)`） | `木柱` / `方形柱子` | 浅棕色垂直方木柱，上下带方形基座，适合较高结构木柱 |

### 2.3 暖色港灯 / 灯笼（含配套光源与火苗）

| 推荐度 | `official://mesh` / `effect` / Unit（来源） | 交叉 `preset`（`worldunit.csv`） | 官方名（OA / CSV） | 外观描述与适配评估 |
| --- | --- | --- | --- | --- |
| **首选** | `official://mesh/55709`（`OfficialAsset.lua#L7594`） | `official://preset/100084`（L27，halfSize `(0.75, 0.75, 0.75)`） | `闪闪油灯` / `闪闪油灯` | 复古金色提环灯笼，内嵌透明球体与暖黄色火焰，双源描述完全一致，最契合海盗港门暖色提灯 |
| **首选** | `official://mesh/7000091`（`OfficialAsset.lua#L5631`） | `official://preset/1504203`（L1666，halfSize `(0.25, 0.5, 0.25)`） | `地灯` / `地灯` | 复古尖顶灯笼造型，浅灰六边形底座配淡黄色灯罩，体量小巧，可直接置于 `56709 海盗码头柱` 顶端或岸石边 |
| 备选 | `official://mesh/7000257`（`OfficialAsset.lua#L5664`） | `official://preset/1204159`（L1298，halfSize `(0.5, 1.0, 1.0)`） | `壁灯` / `神奇壁灯` | 复古欧式深灰弯曲金属支架 + 透暖黄光晕方形灯罩，适合侧挂灯柱 |
| 备选 | `official://mesh/55929` / `55930` / `55931`（L5305-L5307） | `official://preset/100558` / `100559` / `100560` | `中式灯笼1/2/3` | 橙红色圆形/瓜棱/圆柱灯笼（偏中式节日风） |
| 备选 | `official://mesh/55468`（`OfficialAsset.lua#L6572`） | `official://preset/1504228`（L1671，halfSize `(1.0, 1.0, 1.0)`） | `火盆` / `水墨风火盆` | 深棕三腿圆形盆体内置木柴，可配火苗特效 `official://effect/552`（`OfficialAsset.lua#L774`，`蜡烛火苗-万圣节`，橙黄卡通火焰）作为港岸篝火/航标火盆 |
| **配套自发光体** | `SimplePointLight`（`EggyAPI.lua#L8507` / `--docset editor-api`） | 引擎原生 Unit | 点状装饰自发光体 | **推荐优先试用**：自身呈现暖色亮球（`Color = Color3.FromRGB(255, 210, 120)`、`Brightness`、`Radius`、`AttenuationEnable`、`Shadows`），**不照亮周围物体**，性能远优于实时真光源 |
| **配套真光源** | `DynamicPointLight`（`EggyAPI.lua#L6698`） | 引擎原生 Unit | 动态点光源 | 真实照亮周围礁石/水面并可投射阴影（`Color`、`Intensity`、`Range`、`EnableShadow`、`FogClamp`、`Priority`）；4 港若放多盏实时真光源须检查 `LightingService.MultiLightEnabled` 及百人同屏 GPU 开销 |

### 2.4 小木箱（含配套木桶）

| 推荐度 | `official://mesh` URI（`OfficialAsset.lua`） | 交叉 `preset`（`worldunit.csv`） | 官方名（OA / CSV） | 外观描述与适配评估 |
| --- | --- | --- | --- | --- |
| **首选** | `official://mesh/57189`（L7446） | `official://preset/102392`（L737，halfSize `(1.0, 0.5, 1.25)`） | `货物板条箱` / `货物板条箱` | **双源一致**：浅木色横向木板拼接开口货箱，边缘带金属铆钉与轻微做旧，码头补给感极强 |
| **首选** | `official://mesh/55826`（L7136，`[DUP]` 注释段） | `official://preset/100312`（L142，halfSize `(1.5, 1.25, 2.0)`） | `箱子` / `箱子` | **双源一致**（位于 `OfficialAsset.lua` `--Duplicated Names!` 段）：复古方正深棕木箱，带铜扣与金属铆钉 |
| **首选** | `official://mesh/55459`（L5675） | `official://preset/1504219`（L1669，halfSize `(1.5, 1.25, 2.25)`） | `大木箱` / `水墨风木箱` | **双源一致**：长方体深浅棕木纹带盖箱，正面金色金属扣、侧面金色拉环，等比缩小即可作中小型码头箱 |
| **待实机复核** | `official://mesh/55819`（L6166） | `official://preset/100305`（L136，halfSize `(0.5, 0.5, 0.5)`） | `木箱` / `木箱` | **名实/串图警示**：`worldunit.csv#L136` 与 `--docset asset`（`WorldUnit.xlsx#100305`）均描述为「暖棕色立方体木箱，正面斜向交叉木条」，但 `model.csv` 对应行被 AI 描述为珊瑚粉秋千。必须先在编辑器内放一件核验实际网格 |
| 配套件 | `official://mesh/55078`（L6162） | `official://preset/1502940`（L1604，halfSize `(1.25, 1.25, 1.25)`） | `木桶` / `木桶` | **双源一致**：浅木棕圆柱木桶配三道深灰桶箍，与上述木箱成组堆叠极富港口层次 |
| 配套件 | `official://mesh/57179`（L7447） | `official://preset/102374`（L729，halfSize `(1.0, 0.25, 1.25)`） | `货物矮箱` / `苹果货箱` | **双源一致**：浅木色矮托盘内装红黄苹果，适合岸边补给点色彩点缀 |

### 2.5 中央岛高轮廓石拱 / 礁峰

> **缺口说明**：在 `data/OfficialAsset.lua`、`.teamai/docs/eggy-se/assets/*.csv` 与 `--docset asset` 中，**未查得「天然海蚀石拱」单件官方成品**。下表将可用候选拆分为「高轮廓自然礁峰/山石」与「人工砖石拱门」两类，并列出需避开的串图条目；天然海蚀石拱建议在原型中用高轮廓山石倾斜拼合或直接用建筑石拱加植被遮边验证。

| 子类 | `official://mesh` URI（`OfficialAsset.lua`） | 交叉 `preset`（`worldunit.csv`） | 官方名（OA / CSV） | 外观描述与适配评估 |
| --- | --- | --- | --- | --- |
| **高轮廓礁峰（首选）** | `official://mesh/7000099`（L6474） | `official://preset/1204001`（L1422，halfSize `(10.5, 11.0, 10.5)`） | `海岛山体2` / `海岛山体2` | **双源一致**：岩石灰与黄褐色不规则锥形高大山峰，布满风化岩层断口与沟壑，天然适合中央宝箱岛高轮廓主峰地标（需关闭装饰碰撞或独立避开 8 树位与甲/乙炮弹弧线） |
| 礁峰/孔洞石 | `official://mesh/55932`（L5248） | `official://preset/100561`（L252，halfSize `(2.5, 4.0, 2.5)`） | `中式假山石1` / `中式假山石1` | **双源一致**：竖立不规则天然岩石，**右侧自带通透天然孔洞**与风化沟壑；原色偏纯白，可尝试 `ModelColor1` 染成岛岩灰褐或作石拱底座 |
| 礁峰 | `official://mesh/57005`（L6487） | `official://preset/102188`（L684，halfSize `(5.5, 6.0, 7.5)`） | `海底礁石` / `海底礁石` | **双源一致**：上宽下窄倒梯形高耸层理礁石；原色偏青蓝粉紫奇幻色调，使用前须在编辑器验证 `ModelColor1` 或更换岩皮能否收敛为自然灰褐色 |
| 礁石立块 | `official://mesh/55308`（L5757） | `official://preset/103271`（L876，halfSize `(1.78, 5.0, 2.915)`） | `山石A` / `山石` | **双源一致**：灰石灰低模切面瘦高岩块，适合成对倾斜拼合“V/拱形”礁峰剪影 |
| 绿地岩块 | `official://mesh/250167` / `250169` / `250170`（L5763, L5765, L5766）；`57022`（L5758） | `101340` / `101342` / `101343` / `102227` | `岩石1/3/4`、`岩石01` | **双源一致**：草绿顶面配浅米/岩灰侧面，与现有海岛2 绿地岩石画风无缝融合 |
| 人工石拱（备选） | `official://mesh/55695`（`OfficialAsset.lua` 存在，见 `worldunit.csv#L13`） | `official://preset/100070`（L13，halfSize `(2.0, 3.5, 3.0)`） | `蘑菇屋_门框` / `蘑菇屋门框` | **双源一致**：暖棕色砖石半圆拱门，立柱带基座，砖缝纹理清晰 |
| 人工石拱（备选） | `official://mesh/7000049`（见 `worldunit.csv#L1281`） | `official://preset/1504142`（L1281，halfSize `(0.75, 4.5, 4.0)`） | `院门` / `院门` | 浅灰粗糙石质拱门，缠绕深绿藤蔓与少量粉花，天然贴合海岛遗迹拱门气质 |
| 高大石拱（仅 preset） | **不在 `OfficialAsset.lua`**（`meshId=7000613`） | `official://preset/101739`（`--docset asset` `WorldUnit.xlsx`，半长 `(3.00, 35.00, 16.00)`） | — / `哥特门框` | 浅米色石材高大尖拱门；因 `7000613` 未入 `OfficialAsset.lua`，需经 `World:CreateAsset("official://preset/101739", ...)` 实测（类似 #18 找回 `101735`/`101737`/`101738` 路径） |
| **排雷（勿盲选）** | `57023~57026`、`250168`、`250171`、`55483~55484`、`55933`、`7000101~7000103` | 对应 `草地岩石2~5`、`绿地岩石2/5`、`小山石01/02`、`海岛石头1~3` | 名称含石但 CSV 严重串图 | 上述条目在 `model.csv` / `worldunit.csv` 的 AI 外观描述均为木箱、滚筒、糖果平台、宫灯、树木、花盆等无关物件，使用前必须编辑器实机目检（其中现图海岛2 已验证可用的仅是原图搬迁后的岛礁组合件） |

### 2.6 红白边界浮标

> **缺口说明**：在 `data/OfficialAsset.lua`、`.teamai/docs/eggy-se/assets/*.csv` 与 `--docset asset` 中，**未查得标准航海「红白边界浮标 / 灯浮」单件成品**（无 `浮标`/`航标`/`灯浮` 命名或对应外观条目）。以下提供两类已核实落地方案供原型比选，另需在编辑器官方资源库按「海/泳池/码头」分类目检是否存在未入 CSV 的近期新增件：

| 方案类型 | `official://mesh` URI（`OfficialAsset.lua`） | 交叉 `preset`（`worldunit.csv`） | 官方名（OA / CSV） | 外观描述与适配评估 |
| --- | --- | --- | --- | --- |
| **替代单件 A（红白圆锥）** | `official://mesh/57704`（L4916） | `official://preset/103196`（L848，halfSize `(0.5, 0.75, 0.5)`） | `UGC_路锥` / `路锥` | **双源一致**：红-白-红环带圆锥体 + 黑色六边形底座；底面微沉水面以下即可形成醒目的红白锥形海面浮标，辨识度高 |
| **替代单件 B（红白斜纹柱）** | `official://mesh/58150`（见 `worldunit.csv#L986` `s24赛季_糖棒`） | `official://preset/103974`（L986，halfSize `(0.5, 5.0, 0.5)`） | `s24赛季_糖棒` / `糖棒` | **双源一致**：细长圆柱带均匀 45° 红白斜条纹；裁短竖插水面作边界标杆，顶部可叠加灯球 |
| 替代单件 C（红白屏障） | `official://mesh/57701`（L4917） | `official://preset/103193`（L845，halfSize `(1.0, 1.375, 2.5)`） | `UGC_路障` / `路障` | **双源一致**：长方形 45° 红白斜条纹屏障，更像陆地路障而非浮标，仅作备选 |
| 待核验单件 D | `official://mesh/54604`（L7214） | 无 CSV 记录 | `红白条纹光柱` | 仅见于 `OfficialAsset.lua` `54xxx` 光效贴片段，无描述与尺寸，**待编辑器内实测形态** |
| 辅助发光顶件 | `official://mesh/56493`（L7439） | `official://preset/101421`（L555，halfSize `(2.5, 2.0, 2.5)`） | `警示灯` / `警示灯` | 圆柱分层结构，中段亮黄发光，可配合下方基础几何体作浮标顶灯 |
| **推荐保底：基础几何拼装（100% 可控）** | `official://mesh/59273`（`ugc_圆柱`，L5190）、`59271`（`ugc_圆锥`，L5192）、`59269`（`ugc_圆环`，L5191）、`59274`（`ugc_球体`，L5203） | 均已收于 `OfficialAsset.lua` 及 `model.csv` | 基础几何套件 | 用 3~4 个关闭碰撞与 `CastShadow=false` 的 `RenderUnit`（绑默认 `SkinId` 如 `official://skin/59273_0` 并单写 `ModelColor1`）叠拼「红底浮筒 + 白腰环 + 红锥帽 + 顶部 `SimplePointLight` 暖白/红点光」，可保存为本图 `ModelUnit` 预设沿 `X = ±300` / `Z = ±262.5` 等距布设，无风格违和感且不依赖未查得的成品资产 |

---
## 三、动态运行态特效挂载能力（宝箱 `158` 与漂流瓶水圈 `2246`/`3556`/`2171`）

### 3.1 四项候选特效一手核验

| 资产 URI | 官方名称 | 一手来源 | 外观描述与适配评估 |
| --- | --- | --- | --- |
| `official://effect/158` | `光1-宝箱` | `data/OfficialAsset.lua#L42`；`effectunit.csv#L47`；`--docset asset`（`EffectUnit.xlsx#158`） | **双源一致**：圆形暖黄色中心发光光源，边缘柔和衰减；同系列另有 `official://effect/159`（`光2-宝箱`，`OfficialAsset.lua#L48`，橙黄立方体发光粒子），可作对比项 |
| `official://effect/2246` | `水面波动-小` | `data/OfficialAsset.lua#L441`；`effectunit.csv#L392`；`--docset asset`（`EffectUnit.xlsx#2246`） | **双源一致且已在仓内使用**：深蓝底圆形多层浅蓝同心圆波纹带柔和光晕；`common/assets/official_catalog.lua#L221` 已将其选配为 `vfx_ship_wake`（船体航迹），`client/host/combat_vfx.lua#L516` 按 `Scale = 1.1` 运行时实机挂载。漂流瓶复用时建议压低 `Scale`（如 `0.4~0.7`）与船尾航迹做视觉层级区分 |
| `official://effect/3556` | `水浪` | `data/OfficialAsset.lua#L421`；`effectunit.csv#L684`；`--docset asset`（`EffectUnit.xlsx#3556`） | **双源一致**：浅蓝扁平椭圆形光晕带轻微水晶透明感与细碎光点，比 `2246` 更扁平柔和，适合做漂流瓶周边低存在感水圈候选 |
| `official://effect/2171` | `水波扩散` | `data/OfficialAsset.lua#L414`；`effectunit.csv#L329`；`--docset asset`（`EffectUnit.xlsx#2171`） | **名实/风格警示**：`effectunit.csv#L329` 描述为「深蓝椭圆形图标，**中心有地球大陆轮廓**，科技感强烈」，与海面自然水波偏差较大，优先级应排在 `2246` 与 `3556` 之后 |

### 3.2 客户端运行时 `EffectUnit` 全生命周期真实 API 与约束

综合 `EggyAPI.lua#L7144-L7241`、`editor-cli docs search --docset game-api`（`EffectUnit` / `EffectUnit.SetBindData` / `EffectUnit.SetDuration` / `EffectUnit.SetColor`）、`client/host/combat_vfx.lua#L294-L355`、`client/host/reward_presenter.lua#L430-L530` 及 `.teamai/docs/eggy-se/performance-and-pooling.md` 第 4.1 节，真实约束如下：

1. **创建与常驻循环**
   - 经 `world:CreateUnit("EffectUnit", { EffectId = uri, Position = Vector3.New(...), Scale = Vector3.New(s, s, s), Duration = 0, ForceLoop = true, Name = ... })` 创建，再设 `fx.Parent = world`（见 `combat_vfx.lua#L299-L315`、`reward_presenter.lua#L521-L530`）。
   - **必须设 `Duration = 0`（或 `<= 0`）**：`EggyAPI.lua#L7149` 与 `performance-and-pooling.md` 第 4.1 节均证实，`Duration > 0` 是引擎节点存活倒计时，到期后引擎会**直接从 `World` 销毁整个 `EffectUnit` 节点**（`combat_vfx.lua#L302` 亦明确注释该限制）。宝箱与漂流瓶光效生命周期由快照与区域同步对象驱动，因此须 `Duration = 0` + `ForceLoop = true`，由客户端显式控制销毁。
   - **静音自带音效**：若所选特效内含未受控音效，创建后须配合 `IsMute = true` 或 `:RemoveSound()`（注意 `IsMute` 仅支持运行时设置，写回 `false` 不会自动恢复音量，须用 `Volume` 恢复）。
   - **`ForceLoop` 单向限制**：运行期把 `ForceLoop` 由 `true` 改为 `false` 不会恢复资源原始 loop；已播放完毕的一次性实例改 `ForceLoop` 无效。

2. **挂接与跟随（三种模式对比）**
   - **模式 A：独立挂 `world` 并随 `reward_presenter.lua` 同步坐标（推荐，零引擎挂点风险）**
     - 宝箱与漂流瓶在 `reward_presenter.lua#L458-L489` 中均按 `area.objects` 维护 `self.models[key]`（`RenderUnit`），位置几乎静态（宝箱固定在 5 岛心、漂流瓶仅刷新/销毁）。将 `EffectUnit` 直接挂在 `self.world` 下、与 `model.unit` 成对存入 `model.fx`，在 `_create_model` / `set_model_position` / `_destroy_model` 中同步创建、移动与销毁，与 `combat_vfx.lua` 的 `shieldFx`/`wakeFx` 及 `reward_presenter.lua` 的 `rainUnit` 完全同构。
   - **模式 B：父跟随模式（`fx.Parent = model.unit`）**
     - `EggyAPI.lua#L7144, L7156-L7161`：当 `Parent` 为 `BasePart`（含 `RenderUnit`）或 `Attachment` 子类时，`EffectUnit` 自动进入父跟随模式——位置与旋转由 `Parent` 驱动，**`SetPosition`/`SetRotation`/`MoveTo` 会被引擎静默忽略**，且读取 `Position`/`Rotation` 返回旧值。
     - 若需相对偏移（如宝箱光效上移或漂流瓶水圈贴水面 `Y = 0.05`），必须写 `fx.PivotLocalOffset = Vector3.New(0, dy, 0)` 与 `fx.PivotLocalRotation`；`Scale` 则始终独立，不受父 `RenderUnit` 缩放（例如漂流瓶 `PICKUP_SCALE.bottle = 0.12`）连带缩小，可避免 `0.12` 缩放把水圈压没。
   - **模式 C：`SetBindData(otherUnit, socket, offset, bindType)`（不推荐用于纯 `RenderUnit` 拾取物）**
     - 枚举 `Enums.EffectBindType` 支持 `POS (1)`、`POS_ROT (3)`、`POS_SCALE (5)`，绑定优先级高于父跟随。但 **`--docset game-api`（`EffectUnit.SetBindData`）官方补充实测提示**：「当前运行包的挂点绑定表现依赖特效资源和有效 socket；实测存在调用后仍停在固定位置的情况。绑定不可用时优先改用 Parent/Attachment 跟随」。

3. **缩放与异步解析期竞态坑**
   - `EffectUnit` 支持属性直写 `fx.Scale = Vector3.New(sx, sy, sz)` 与 `fx:SetScale(Vector3.New(sx, sy, sz))`。
   - **关键限制（`EggyAPI.lua#L7145`）**：在 `EffectUnit` 创建后、资源路径解析就绪前的极短时段内（**无论 `AsyncLoad` 是否开启**），仅有 `Visible`、`Volume`、`PlayRate`、`ForceLoop` 与自定义颜色会被自动缓存应用，**`Scale` 与 `IsMute` 在此时段内的修改可能被静默忽略**。因此在 `CreateUnit` 初始化表中传入 `Scale` 后，若实机发现偶发缩放未生效，须在创建后延时/次帧兜底复写一次 `Scale`（或采用池化复用已就绪实例）。

4. **透明度调节（核心引擎缺口）**
   - 核对 `EggyAPI.lua#L7144-L7241` 与 `--docset game-api` 全量属性表：**`EffectUnit` 不存在 `ModelAlpha`、`Opacity` 或 `Transparency` 属性**，无法像 `RenderUnit` 或 `EUINode` 一样独立调整整体不透明度。
   - 仅提供颜色覆盖通道：`EnableColor = true` 配合 `DiffuseColor`（`Color`，含 `r, g, b, a` 四分量）、`ColorStrength`（`Int [0, 100]`）与 `BlendFactor`（`Float [0, 1]`），或一步调用 `fx:SetColor(Color.New(r, g, b, a), strength, blendFactor)`。
   - **约束**：① 仅 `efx` 类特效支持染色（`sfx` 忽略）；② `DiffuseColor.a` 是否真实衰减粒子可见度取决于目标 `.efx` 资产的内部混合模式（叠加混合 Add 材质通常不按 Alpha 淡出，而是受 RGB 亮度/`ColorStrength` 影响），**不能假设改 `a` 等价于调节整体透明度**；③ 降低宝箱/漂流瓶特效干扰度应优先通过调小 `Scale`、压低 `ColorStrength` 或改选低亮度资源，并在实机预览验收。

5. **彻底销毁与回收约束（50 漂流瓶并发安全）**
   - 参照 `client/host/combat_vfx.lua#L77-L90`、`L342-L355`、`L1294-L1301` 与 `client/host/reward_presenter.lua#L62-L67`、`L429-L433`、`L505-L510`：
     - **标准销毁四步**：`Visible = false` → （若用过绑定先 `ClearBindData()`）→ `RemoveFromParent()` / `Parent = nil` → `Destroy()`；若 `Destroy()` 抛错，纳入类似 `combat_vfx.lua` 的 `pendingDestroy` 表在后续心跳重试并在 `stop()` 做有界重试，防止漂流瓶离场/拾取后粒子滞留水面。
     - **对象池注意**：若对 50 只漂流瓶水圈做池化复用（类似 `combat_vfx.lua#L326-L355` 的 `idle` 队列），必须保持 `Duration = 0`、回收时 `Visible = false`（且复用前按 `performance-and-pooling.md` 第 4.1 节探活 `Parent ~= nil`），复出时写 `Position` + `Visible = true` + `:Restart()`；**但注意若带拖尾类粒子禁池化复用，防止跨屏拉丝**（水波原地扩散类 `2246`/`3556` 可实机验证无拖尾后再池化）。
     - **全出口同步清理**：`reward_presenter.lua` 的 `_destroy_model`、`_clear_models`、`on_character_removing`、`_check_scope`（换局/换船/重连）与 `stop()` 均须同步销毁附着特效，单测应断言拾取/阵亡/停局后残留特效为 `0`。

---

## 四、深蓝水体、`sea_environment` 浅滩与环境光照 / 大气雾可调能力

### 4.1 当前深蓝水体（`绕岛试航水面` / `SkinUnit|水体材质`）

#### 现行基线（`tools/e2e/m1_scene.lua#L17-L68, L338-L444`）

- **载体结构**：场景根 `RenderUnit`「`绕岛试航水面`」（`RenderMeshId = "official://mesh/250173"`，`SkinId = "official://skin/250173_12"`，覆盖海域 `600 × 525`，水厚 `depth = 4`，中心 `Y = -1.995` 使顶面齐平 `Y = 0.005`，`ModelAlpha = 1`，`CastShadow = false`）下挂载子 `SkinUnit`「`水体材质`」（`SkinId = "official://skin/250173_12"`）。
- **四区染色（`ModelColor1..4`）**：`RGB(8, 54, 96)`（深水主色）、`RGB(24, 134, 158)`（浅水过渡色）、`RGB(142, 190, 245)`（反射/高光色）、`RGB(242, 248, 255)`（浮沫/白浪色）。
- **已配置并纳入校验的 `MaterialParam`（22 项，其中 11 项受 `materialCheckKeys` 硬断言）**：

| 参数名 | 当前基线值 | `manual` 文档合法范围 | 含义（`EggyAPI.lua#L1181-L1281` & `--docset manual`） |
| --- | ---: | --- | --- |
| `MaterialDepthScale` | `0.38` | `[0, 1]` | 水体视觉深度，影响深浅区域过渡与颜色变化（**已断言**） |
| `MaterialDepthContrast` | `0.58` | `[0, 1]` | 水体深浅区域颜色过渡平滑度（**已断言**） |
| `MaterialOpacityMax` | `0.90` | `Float`（`[0, 1]`） | 水体最大不透明度；越小越清澈透出海底浅滩（**已断言**） |
| `MaterialRippleDensity` | `1.15` | `[0, 1]`（注：基线 `1.15` 超出文档标称上限，需留意引擎实际钳位） | 水面波浪整体密集程度 |
| `MaterialReflectStrength` | `0.68` | `[0, 1]` | 水面环境反射强度（**已断言**） |
| `MaterialReflectScope` | `0.65` | `[0, 1]` | 水面反射范围/模糊程度 |
| `MaterialWaveLightScale` | `1.2` | `[0, 5]` | 水面波光大小（**已断言**） |
| `MaterialWaveLightDensity` | `0.45` | `[0, 1]` | 水面波光密集程度（**已断言**） |
| `MaterialWaveLightScope` | `0.55` | `[0, 1]` | 水面波光覆盖范围（**已断言**） |
| `MaterialFoamWidth` | `1.15` | `[0, 5]` | 岸边浮沫覆盖宽度（**已断言**） |
| `MaterialFoamStep` | `0.58` | `[0, 1]` | 岸边浮沫与水面过渡平滑度（**已断言**） |
| `MaterialFoamStrength` | `0.65` | `[0, 1]` | 岸边浮沫扰动幅度（**已断言**） |
| `MaterialFoamSpeed` | `2.4` | `[0, 20]` | 水面浮沫扰动动画速度 |
| `MaterialFoamEmis` | `0.10` | `[0, 1]` | 岸边浮沫自发光亮度 |
| `MaterialEdgeWeaken` | `0.50` | `[0, 1]` | 靠近岸边时波浪起伏弱化程度 |
| `MaterialEdgeWidth` | `0.45` | `[0, 1]` | 岸边波浪弱化影响范围 |
| `MaterialSFoamType` / `Brightness` / `Contrast` / `Tiling` | `0.0` / `0.0` / `0.0` / `1.0` | Type `[0,1]`、Brightness `[0,1]`、Contrast `[-1,1]`、Tiling `[0,3]` | 开阔水面浮沫（当前关闭，调高 `Brightness` 可增加大洋表面白沫肌理） |
| `MaterialEnableTiling` | `true` | `Bool` | 开启三面映射纹理（**已断言**） |
| `MaterialEnableRipples` | `false` | `Bool` | 是否开启水面涟漪效果 |

#### 引擎已暴露但现行基线尚未使用的水体 `MaterialParam`（`EggyAPI.lua#L1181-L1281` & `--docset manual`）

- **整体波浪与水体物理感**：`MaterialWaterIntensityX`（波浪整体起伏强度 `[0, 1]`）、`MaterialWaterIntensityY`（波浪朝向度 `[0, 360]`）、`MaterialWaterIntensityZ`（水体金属度 `[0, 1]`）、`MaterialWaterIntensityW`（水体自发光强度 `[0, 1]`）。
- **双组波纹细控**：第一组 `MaterialWaveformParmX/Y/Z/W`（起伏 `[-10, 10]`、密度 `[0, 30]`、速度 `[0, 360]`、朝向）与第二组 `MaterialDisturbanceParmX/Y/Z/W`（起伏、密度、速度、朝向）。
- **波光动画与涟漪细控**：`MaterialWaveLightSpeed`、`MaterialWaveLightStrength`；开启 `MaterialEnableRipples = true` 后可调 `MaterialRipplesScale` `[0, 5]`、`MaterialRipplesScope` `[0, 2]`、`MaterialRipplesIntensity` `[0, 10]`。
- **流动与噪声速度**：`MaterialFlowSpeed`、`MaterialNoiseSpeed`、`MaterialUVtilingX`、`MaterialUVtilingY` `[0, 10]`。
- **限制**：`MaterialParam` 中并非全部 100 个字段都会被 `250173_12` 深水 2.0 Shader 消费（例如云层/贴花类参数无效），且任何修改现行 11 个 `materialCheckKeys` 的原型改动，必须同步更新 `tools/e2e/m1_scene.lua` 契约表，否则 `m1_scene.ps1 -Action Check` 与 `m3_scene.ps1 -Action Verify` 会断言失败。

### 4.2 `sea_environment` 海底与浅滩渲染件

- **现行组成（`tools/e2e/m1_scene.lua#L69-L88, L354-L367`）**：
  - 容器 `Folder`「`sea_environment`」，下含：
    1. `seabed_deep`（`RenderUnit`）：`official://mesh/20201038`（`ugc_方块2.0`）+ `official://skin/20201038_0`，`Y = -4.3`，厚 `0.5`，比海面各边外扩 `margin = 20`，`ModelColor1 = RGB(8, 24, 42)`，`CastShadow = false`。
    2. 5 块浅滩 `shoal_*`（`RenderUnit`）：`official://mesh/59275`（`ugc_半球`）+ `official://skin/59275_0`，`Y = -3.9`，`CastShadow = false`：
       - `shoal_island_ag5`：`(150, -3.9, 150)`，`Scale = (14.667, 2.067, 14.667)`，`RGB(162, 154, 118)`；
       - `shoal_harbor_1..4`：东港四礁周围，`Scale = (10.0, 2.033, 10.0)`，`RGB(150, 144, 112)`。
- **关键现状缺口（全图未覆盖）**：`tools/e2e/m3_scene.lua` 扩建了中央、左上、左下、右下 4 岛与北、南、西 3 港，但**未同步扩展 `sea_environment` 浅滩**；当前全图仅 AG5 与东港有浅滩渐变，其余 4 岛与 3 港（共需补 4 岛 + 12 港礁 = 16 块浅滩）在深水 2.0 下均直接落到 `seabed_deep` 深色底板，缺少近岸青绿浅滩过渡！
- **可调属性与限制**：
  - 浅滩 `RenderUnit` 可调 `Position.y` 与 `Scale.y`（抬高半球顶面靠近水面 `Y = 0` 会直接触发深水 2.0 深度缓冲区过渡，增强近岸浅蓝绿渐变与 `MaterialFoamWidth` 岸边白沫宽度）、水平 `Scale.x/z`（调整浅滩外扩半径）、`ModelColor1`（暖沙色 vs 浅青绿底色）、`ModelAlpha`、`CastShadow = false`；亦可挂子 `SkinUnit` 覆写粗糙度/自发光。
  - **契约限制**：`tools/e2e/m1_scene.lua#L447` 硬断言 `#seaEnv:GetChildren() == 1 + #SEA_ENV_SHOALS`（当前为 `6`），并逐一核对名称、网格、位置与缩放；扩建其余 4 岛 3 港浅滩时须同步更新该契约校验（或将 M3 浅滩单独归入受管容器/更新 `m1_scene.lua`）。

### 4.3 SE 环境光照（`Lighting`）、远景大气雾（`Fog`）与天空/后处理能力边界

#### （1）编辑态 `Lighting` vs 运行时 `LightingService` 对照

依据 `--docset editor-api`（`Lighting`）与 `EggyAPI.lua#L4911-L4934`（`LightingService`）：

| 属性 / 接口 | 编辑态 `editor:GetService("Lighting")` | 运行时 `game:GetService("LightingService")` | 范围 / 默认值 / 现行基线 |
| --- | :---: | :---: | --- |
| `AmbientColor` | 支持（**读回为打包整数 `0xRRGGBB`**，写入接受整数或 `Color3`） | 支持（`Color`） | 默认 `Color3.FromRGB(104, 104, 104)` |
| `AmbientIntensity` | 支持 | 支持 | `[0, 2]`，默认 `1.0`；现行基线 **`0.35`**（`m1_scene.lua#L15`） |
| `Color`（主光源色） | 支持（**读回为打包整数 `0xRRGGBB`**，写入接受整数或 `Color`） | 支持（`Color`） | 默认白光 |
| `Intensity`（主光强） | 支持 | 支持 | `[0, 8]`，默认 `2.0`；现行基线 **`1.60`**（`m1_scene.lua#L14`） |
| `Orientation`（主光朝向） | 支持（`Vector3`） | 支持（`Vector3`） | 默认 `[45, -45, 0]` |
| `FilmicTonemapEnabled` | 支持（`Bool`） | 支持（`Bool`） | 默认 `false`；现行基线 **`true`**（`m1_scene.lua#L13`） |
| `EnvironmentMap` | 支持（`String`） | 支持（`String`） | 默认 `"official://cube/28"`（影响水面与金属反射！） |
| `ShadowFade` | 支持（`Float`） | 支持（`Float`） | `[0, 1]` |
| `SkyBackground` + `GetSkyBackgrounds()` | **仅编辑态文档列出**（官方天空预设整型 ID） | 运行时通过子 `Sky`/`PresetSky`/`GradientSky` 控制 | — |
| `ShadowMode` / `ShadowDistance` / `SoftShadowWidth` | **编辑态 `Lighting` 文档未列出**（待编辑态探针确认） | 支持（`ShadowDistance` `[0, 9999]`，`0` 关阴影） | 运行时可调阴影距离与柔和度 |
| `MultiLight*`（6 项多光源参数） | **编辑态 `Lighting` 文档未列出** | 支持 | 放置大量 `DynamicPointLight` 时需开启 `MultiLightEnabled` |

#### （2）大气雾与高度雾（`Fog` Unit）全量可调参数与硬约束

依据 `EggyAPI.lua#L7449-L7466`、`--docset editor-api`（`Fog`）、`--docset game-api`（`Fog`）与 `--docset manual`（`Fog` / `天空盒与滤镜`）：

| 分组 | 属性名 | 类型 | 默认值 | 合法范围 | 作用与海域调优说明 |
| --- | --- | --- | --- | --- | --- |
| 开关 | `Enabled` | `Bool` | `false` | `true/false` | 必须设为 `true` |
| **大气雾（远景雾）** | `AtmosphericColor` | `Color` | **`Color.New(0,0,0,255)`** | RGBA `0~255` | **核心陷阱：默认纯黑几乎不可见**，须设为海天过渡色（如浅灰蓝 `Color.New(170, 205, 235, 255)`） |
| | `AtmosphericBrightness` | `Float` | `1.0` | `[0, 10]` | 大气雾亮度倍率 |
| | `AtmosphericDensity` | `Float` | `1.0` | `[0, 100]` | 大气雾浓度（官方建议调到 `5+` 配合小起距先验证可见性，再回落至柔和远景雾） |
| | `AtmosphericStartDistance` | `Float` | `100.0` | **`[-50, 500]`** | 开始起雾距离；全图宽 `600m`，可设为 `120~220` 保持近中景通透 |
| | `AtmosphericEndDistance` | `Float` | `1000.0` | **`[0, 1000]`** | 完全雾化距离；设为 `550~850` 可让海域外缘与天际柔和融合 |
| **高度雾** | `HeightFogColor` | `Color` | `Color.New(0,0,0,255)` | RGBA `0~255` | 贴近海面垂直雾层颜色（默认纯黑） |
| | `HeightFogDensity` | `Float` | `0.0` | `[0, 100]` | 高度雾浓度（默认关闭） |
| | `HeightFogBeginHeight` / `EndHeight` | `Float` | `0.0` / `0.0` | `[-500, 500]` | 高度雾起止世界 Y 高度 |
| **太阳散射** | `SunInscatterColor` | `Color` | `Color.New(0,0,0,255)` | RGBA `0~255` | 逆光方向阳光大气散射色调 |
| | `SunInscatterExponent` | `Float` | `1.0` | `[1, 64]` | 散射光斑收束度 |
| | `SunInscatterStartDistance` | `Float` | `0.0` | `[0, 1500]` | 散射起始距离 |
| | `SunInscatterBrightness` | `Float` | `0.0` | `[0, 10]` | 散射亮度 |
| | `SunInscatterAtmosphericBlend` | `Float` | `0.0` | `[0, 1]` | 散射受大气雾影响权重 |

#### （3）天空与后处理联动及编辑态关键限制

1. **挂载层级硬约束**：`Fog`、天空（`Sky` / `GradientSky` / `QuadGradientSky` / `PresetSky`）、`Clouds`、`CelestialBody`、`BloomEffect`、`ColorGradingEffect`、`DepthOfFieldEffect` **必须作为子节点挂载到 `LightingService` 下才生效**（见 `--docset game-api` 与 `--docset manual`《天空盒与滤镜》）。
2. **天空受雾联动（关键！）**：`BaseSky.AffectedByFog`（`EggyAPI.lua#L6447`、`--docset editor-api`）**默认值为 `false`**，`Clouds.AffectedByFog` 与 `CelestialBody.AffectedByFog` 同样独立可控。若不把当前天空的 `AffectedByFog` 设为 `true`，远景水面与岛礁起雾后，海平线处会与未受雾的天空盒形成生硬色阶断层。
3. **后处理画质边界**：`--docset manual`《天空盒与滤镜》注明，**`BloomEffect`（泛光）仅在高清画质模式生效**，中低画质端不可依赖泛光撑起港灯或宝箱的视觉辨识度；`ColorGradingEffect`（色温 `[-2, 2]`、色调 `[-2, 2]`、饱和度 `[0, 3]`、对比度 `[0, 3]` 及高光/中间调/阴影独立染色）可用于统一画面冷暖调。
4. **编辑态脚本挂载 `Fog` 的未决边界（待实测）**：虽然 `--docset editor-api` 完整暴露了 `Fog`/`BaseSky`/`BloomEffect`/`ColorGradingEffect` 全部属性，但其全部示例代码均写为 `-- @runtime client` + `game:GetService("LightingService")`；`editor:GetService("Lighting")` 在编辑态是否直接支持 `fog:SetParent(editor:GetService("Lighting"))` 并保存持久化，**未在一手文档中查得明确证实**。下游原型需在空闲编辑态用最小只读/可撤销探针验证：① `editor:GetService("Lighting")` 是否存在 `GetChildren()` 及现存子节点（如已有天空/雾效）；② `world:CreateUnit("Fog", ...)` 能否直接 `SetParent` 到编辑态 `Lighting` 服务，或需在编辑器「环境/天空盒与滤镜」面板先添加 `Fog` 节点再由脚本调参。

---

## 五、未查得缺口与下游原型票据建议

### 5.1 未在一手目录/文档中查得的明确缺口（5 项，严禁猜拼）

1. **门墙备选网格 `54479` / `54193` / `54192`（及 `54475`/`54472`、`54604`）的外观与尺寸**：仅在 `data/OfficialAsset.lua` 存在 URI，未收录于 `.teamai` CSV 与 `--docset asset`，须在编辑器内以 `Scale=(1,1,1)` 摆放实拍确认。
2. **标准航海「红白边界浮标」与传统「航海灯塔」单件**：一手目录与云端 `--docset asset` 均未查得精确成品；浮标建议优先采用 `57704 UGC_路锥` 沉底方案或 `59273/59271/59269/59274` 基础几何拼装预设，并顺手在编辑器内按分类目检是否有近期新增件。
3. **天然「海蚀石拱」单件**：一手目录无海蚀石拱单件；建议原型对比「`7000099 海岛山体2` + `55308 山石A` 拼合礁峰/石拱」与「`55695 蘑菇屋_门框` / `7000049 院门` / `official://preset/101739 哥特门框` 建筑拱门」效果。
4. **`official://mesh/55819`（`木箱`）名实核验**：`worldunit.csv#100305` 与 `model.csv` 描述冲突，实摆前不可直接采用；建议优先使用双源一致的 `57189 货物板条箱`、`55826 箱子 [DUP]`、`55459 大木箱` 与 `55078 木桶`。
5. **编辑态脚本创建/挂载 `Fog` 与 `Sky.AffectedByFog` 的持久化路径**：待最小编辑态探针验证 `editor:GetService("Lighting")` 子节点读写能力，及 `Lighting.ShadowMode` / `ShadowDistance` 在编辑态是否可读。

### 5.2 给下游视觉原型与实现票据的落地建议

1. **先用零风险一步验证消除港门黑带**：原型第一步先在东港 4 门对现有 `50258` 设 `CastShadow = false`（并对比压矮 `Scale.z` / `ModelAlpha` 与挂 `SkinUnit` 覆写 `MaterialParam`），再同机位对比 `54479`/`54193`/`54192` 与 `4174`/`286`，以最小改动确认根因。
2. **港门布景组合优先采用海盗/复古同画风套件**：`55714 森林路灯架` + `55709 闪闪油灯`（或 `57196 哥特路灯`）+ `56709 海盗码头柱` + `57068 破旧木条1` + `57189 货物板条箱`/`55826 箱子`/`55078 木桶` + `SimplePointLight` 暖光球；全部新增布景须为纯 `RenderUnit`（关闭碰撞与查询），严禁侵入 `m3_scene.lua` 测得的 `10.061m` 门洞净宽与 15 条宝箱试射弧线。
3. **动态拾取物特效直接走 `reward_presenter.lua` 托管 + `Duration = 0`**：宝箱主选 `official://effect/158`，漂流瓶水圈优先实测 `official://effect/3556`（低存在感柔和）与 `2246`（注意与船尾 `vfx_ship_wake` 做尺度区分），跳过含地球轮廓的 `2171`；由于 `EffectUnit` 无整体透明度属性，原型须实测 `Scale` 与 `SetColor` 的观感并严格覆写全生命周期销毁与资源解析期 `Scale` 兜底。
4. **全图浅滩补齐与大气雾联动注意契约同步**：
   - 将 `sea_environment` 浅滩从 M1 的 5 块补齐至 M3 全图 5 岛 4 港（共 21 块浅滩 + 1 块海底），并微调 `MaterialOpacityMax` / `MaterialDepthScale` / `MaterialFoamWidth`；
   - 启用 `Fog` 时务必同时设置非黑 `AtmosphericColor`、开启 `Sky.AffectedByFog = true` 并核对 `EnvironmentMap` 与远景海平线色差；
   - 任何涉及 `WATER_CONTRACT`、`SEA_LIGHTING`、`sea_environment` 子件数或港门 `50258` 位姿/子件的正式改动，必须同步更新 `tools/e2e/m1_scene.lua` 与 `tools/e2e/m3_scene.lua` 校验契约，防止验收回归报错。
