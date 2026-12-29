# 原型归档：海面降噪、浅滩柔和与海域硬边雾化/浮标 A/B（#115）

- **归属决策地图**：[#112 视觉层场景设计落地决策地图（基于 dry run 报告 v5）](https://github.com/qinyuanj/se-cannon100/issues/112)
- **对应票据**：[#115 隔离样板原型：海面降噪、浅滩柔和与海域硬边雾化/浮标 A/B](https://github.com/qinyuanj/se-cannon100/issues/115)
- **性质**：一次性（throwaway）实机 A/B 原型与维护者签收定案记录，**不合入 `main`**，仅作下游正式实现工单的一手依据。

## 1. 维护者最终拍板规格

### 1.1 变量 1：海面降噪与浅滩柔和 —— 采纳 `Water-B`（深蓝沉稳降噪 -35% + 柔浅滩）

- **目标节点**：`World/绕岛试航水面/水体材质`（`SkinUnit`，`SkinId = "official://skin/250173_12"`）与 `World/sea_environment/shoal_*`（保持 `#108` 全图 21 块浅滩几何位置与缩放不变，零碰撞）。
- **水体四区染色（`ModelColor1..4`）**：
  - `ModelColor1`（深水主色）：`RGB(10, 56, 98)`（基线 `8, 54, 96`）
  - `ModelColor2`（浅水过渡）：`RGB(26, 118, 142)`（基线 `24, 134, 158`）
  - `ModelColor3`（反射高光）：`RGB(96, 138, 182)`（基线 `142, 190, 245`）
  - `ModelColor4`（浮沫白浪）：`RGB(178, 206, 228)`（基线 `242, 248, 255`）
- **水体 `MaterialParam` 定案**：
  - `MaterialDepthScale = 0.44`（基线 `0.38`）
  - `MaterialDepthContrast = 0.42`（基线 `0.58`，消除浅滩贴边锐利感）
  - `MaterialOpacityMax = 0.88`（基线 `0.90`）
  - `MaterialRippleDensity = 0.55`（基线 `1.15` 超标，修正为舒适区间消除中远景搓衣板横纹白噪）
  - `MaterialReflectStrength = 0.42`（基线 `0.68`，降 38%）
  - `MaterialReflectScope = 0.48`（基线 `0.65`）
  - `MaterialWaveLightScale = 0.90`（基线 `1.20`）
  - `MaterialWaveLightDensity = 0.28`（基线 `0.45`，降 38%）
  - `MaterialWaveLightScope = 0.36`（基线 `0.55`）
  - `MaterialFoamWidth = 0.85`（基线 `1.15`）
  - `MaterialFoamStep = 0.72`（基线 `0.58`）
  - `MaterialFoamStrength = 0.42`（基线 `0.65`）
  - `MaterialFoamSpeed = 2.0`（基线 `2.4`）
  - `MaterialFoamEmis = 0.04`（基线 `0.10`）
  - `MaterialEdgeWeaken = 0.65`（基线 `0.50`）
  - `MaterialEdgeWidth = 0.58`（基线 `0.45`）
  - 其余开关保持基线：`MaterialSFoamType = 0.0`、`MaterialSFoamBrightness = 0.0`、`MaterialSFoamContrast = 0.0`、`MaterialSFoamTiling = 1.0`、`MaterialEnableTiling = true`、`MaterialEnableRipples = false`。
- **浅滩色值柔和（全图 21 块浅滩几何不变）**：
  - 五岛浅滩 `shoal_island_*`：`ModelColor1 = RGB(118, 134, 126)`（基线暖黄沙 `162, 154, 118`）
  - 四港 16 礁浅滩 `shoal_harbor_*`：`ModelColor1 = RGB(110, 126, 120)`（基线暖黄沙 `150, 144, 112`）
- **契约同步提示**：正式落地修改 `WATER_CONTRACT` 与浅滩色值时，须同步更新 `tools/e2e/m1_scene.lua` / `tools/e2e/m3_scene.lua` 校验基线。

### 1.2 变量 2：海域硬边消除与边界提示 —— 采纳 `Combo-CB`（纯视觉外海延伸 + 大气雾 + 65 m 稀疏基础几何红白浮标）

- **关键实机证伪**：对比 `E0`（现状）与 `EA`（不延伸水体 + 纯大气雾），玩家在 `X = 270 m`（距东边界仅 `30 m`）时，水体 `600×525` 的几何断崖无法靠大气雾遮盖，必须配合**纯视觉外海延伸**。
- **纯视觉外海延伸（零物理/逻辑改动）**：
  - 保持 `common/domain/sea_map.lua` 的逻辑/物理可航行边界 `[-300, 300] × [-262.5, 262.5]` 完全不变；
  - 将纯视觉 `绕岛试航水面` 缩放外扩至 `(1600, 4, 1525)`（每边延伸 `500 m`），`sea_environment/seabed_deep` 同步外扩至 `(1620, 0.5, 1545)`，`CastShadow = false`、`IsStaticOptimization = true`。
- **远景大气雾（`Lighting` 子节点 `Fog`）**：
  - 已实测确认编辑态支持 `world:CreateUnit("Fog")` 后 `fog:SetParent(editor:GetService("Lighting"))` 并正常读写属性。
  - 参数基准：`Enabled = true`、`AtmosphericColor = Color.New(182, 212, 234, 255)`（贴合 `SkyBackground = 205` 天际线）、`AtmosphericBrightness = 1.0`、`AtmosphericDensity = 6.0`（若后期合图希望 180~260 m 远岛更清透，允许在 `4.5~6.0` / `Start 150~175` 间微调）、`AtmosphericStartDistance = 150.0`、`AtmosphericEndDistance = 480.0`、`HeightFogDensity = 0.0`。
- **边界浮标规格（每 `65 m` 稀疏布设，归入 `World/sea_visual_layer/sea_boundaries`）**：
  - 淘汰 `official://mesh/57704`（`UGC_路锥` 默认皮肤实测为纯灰白素模，无红白环带）；
  - 采用**基础几何拼装红白航海浮标**（4 个纯无碰撞 `RenderUnit`，`CastShadow = false`，纳入 `#110` 扩展视觉桶 `IsStaticOptimization = true`，水上总高约 `3.5 m`、底径 `2.25 m`，已用 `1×1×1 m` 标准方块尺同框标定）：
    1. 红底浮筒：`official://mesh/59273` + `official://skin/59273_0`，`Y = -0.45`，`Scale = (0.75, 0.45, 0.75)`，`RGB(210, 52, 48)`
    2. 白腰环：`official://mesh/59273` + `official://skin/59273_0`，`Y = 0.90`，`Scale = (0.56, 0.35, 0.56)`，`RGB(242, 244, 248)`
    3. 红锥帽：`official://mesh/59271` + `official://skin/59271_0`，`Y = 1.95`，`Scale = (0.52, 0.42, 0.52)`，`RGB(210, 52, 48)`
    4. 暖黄顶球：`official://mesh/59274` + `official://skin/59274_0`，`Y = 3.15`，`Scale = (0.18, 0.18, 0.18)`，`RGB(255, 226, 128)`
  - 布设边界：沿可航行边界内缩 `3 m`（`X = ±297`、`Z = ±259.5`）按约 `65 m` 间距稀疏布设，全图约 34 枚（136 个纯静态 `RenderUnit`），无栅栏噪点。

## 2. 本轮实测范围与移交验证项

- **已实测**：
  - SE 绑定草稿《百人海战大乱斗》（含 `#108` 22 件 `sea_environment` 与静态优化基线）编辑态 5 固定玩家视角机位（1280×720）共 32 张 A/B 原图；
  - `1×1×1 m` 方块尺浮标标定；
  - 编辑态 `Lighting` 直挂 `Fog` 创建与属性读写；
  - 全量临时样板回滚核验（`roots=16`、`has_visual=false`、`lch=0`、水面 `600×4×525`、海床 `620×0.5×545`、`ripple=1.15`、`reflect=0.68`、`sea_env=22`）。
- **未在本轮执行、移交下游实测验证项**：
  1. `Lighting/Fog` 编辑态**保存地图并关闭重开后的持久化核验**（若引擎不持久化该节点，改由客户端启动时在 `LightingService` 兜底创建同参数 `Fog`）；
  2. 结合 Lv1 / Lv7 十杀实船的**试玩运行态帧率对照**（移交下游 `#117` 与 `#119` 合并验证，确保 `1600×1525` 纯视觉外海 + `Fog` + 稀疏浮标在试玩态零帧率回退）。
