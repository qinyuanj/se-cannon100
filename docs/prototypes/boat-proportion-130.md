# 甲板船人比例参考与现状对照归档（#130）

- **对应票据**：[se-cannon100#130](https://github.com/qinyuanj/se-cannon100/issues/130)
- **关联父单**：[M4-D1 试玩者主观体验签收](https://github.com/qinyuanj/se-cannon100/issues/88)
- **拆分来源**：[se-cannon100#129](https://github.com/qinyuanj/se-cannon100/issues/129)（原定案 4A）
- **归档日期**：2026-12-30
- **用途**：留存 #130 甲板船人比例纯表现层调整的现状问题截图与目标比例参考图，作为 `EggyUnit.Scale` 调优、跟随相机微调及 17 艘船实拍验收的视觉对照基准。

## 定案规格摘要（4A，纯表现层）

- 缩小甲板角色 `EggyUnit.Scale`（原建议 `0.60–0.70`，具体以参考图及 Lv1 / Lv7 十杀实拍定值），并按需微拉近跟随相机（当前 `CAMERA_FOLLOW_DISTANCE_METERS = 24`）。
- 不改服务端权威碰撞与玩法数值（`SHIP_HULL_SIZE`、`SHIP_COLLISION_RADIUS` 及 25m/60m 武器基线），保住 16 道港门净宽、双满阶船交会与百船泊位基线。
- 复核 17 艘船（7 阶基础 + 10 皮肤）与十杀放大态：人物落点不悬空/不陷甲板，头顶称号位置正常。

## 归档截图清单

### 1. 现状问题截图：甲板角色偏大
![现状问题：人物相对1阶小木船偏大](boat-proportion-130/feedback-01-boat-proportion.png)

- **问题表现**：1 阶小木船上蛋仔宽度几乎占满船尾甲板宽度，角色头顶接近帆顶，整体观感偏向“人大船小”。

### 2. 目标比例参考图：船显大、人显小
![比例参考图：船显大、人显小](boat-proportion-130/reference-01-boat-proportion.png)

- **视觉对照要点**：
  - 蛋仔站位在船尾舵位附近，角色横向宽度约占船尾甲板宽度的 `1/3`，左右留出明显甲板与舷墙余量。
  - 蛋仔整体高度位于主帆下横桁之下，不遮挡帆面与前方视野；船体（船身 + 桅杆帆面 + 舷侧火炮）为清晰视觉主体，同时角色轮廓仍可辨认。
  - 跟随镜头保持后上方追尾视角，船体居中偏下稳固呈现，兼顾前方海面交战与敌船视野。

## 代码索引

- `client/host/ship_presentation.lua`
- `common/assets/migrated_manifest.lua`
- `common/domain/ship_stats.lua`
