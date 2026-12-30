# 试玩反馈与现有 HUD 原型归档（#129）

- **对应票据**：[se-cannon100#129](https://github.com/qinyuanj/se-cannon100/issues/129)
- **关联父单**：[M4-D1 试玩者主观体验签收](https://github.com/qinyuanj/se-cannon100/issues/88)
- **归档日期**：2026-12-30
- **用途**：保留试玩反馈原图与现有 HUD 原型基线截图，作为 #129 推荐定案（1A / 2A / 3B / 4A）的对照依据。

## 推荐定案摘要

1. **执行节奏（1A）**：先在 SE Studio 产出新版 HUD 实机原型截图（1920×1080 + 手机/窄屏比例，覆盖正常/选中/冷却态），确认后再落正式代码与门禁。
2. **去双层套圈（2A，方案 Y 基调）**：去掉重复底球、厚装饰环与高光罩；将官方 `14xxx` 圆图主体放大到按钮 `90%–100%`，仅选中态/主攻击键加细金边或外发光；文字压底边不遮图；修正原型错配/占位图标。
3. **右手弧形键位（3B）**：右下最大=开炮，正上方=鱼雷，最上方=索敌/自瞄；左侧弧线仅保留损管、冲刺两个可点击圆键；被动撞击降级为只读状态角标（非按钮）；重算拖瞄取消区，避免与攻击键重叠。
4. **船人比例（4A，纯表现层）**：缩小甲板角色 `EggyUnit.Scale`（建议 `0.60–0.70`）并按需微拉近跟随相机；不改服务端权威碰撞盒（`SHIP_HULL_SIZE`/`SHIP_COLLISION_RADIUS`）与 16 道港门净宽基线。

## 归档截图清单

### 1. 反馈参考 1：人物与船只比例
![反馈参考1：人物与船只比例](ui-feedback-129/feedback-01-boat-proportion.png)

### 2. 反馈参考 2：右手弧形键位参考图
![反馈参考2：右手弧形键位](ui-feedback-129/feedback-02-rhs-layout.png)

### 3. 现有原型方案 Y（海盗木船 · 双环套图问题）
![现有原型方案 Y](ui-feedback-129/proto-concept-y-pirate.png)

### 4. 现有原型方案 X（无框通透）
![现有原型方案 X](ui-feedback-129/proto-concept-x-floating.png)

### 5. 现网实机 HUD 基线（exp_a）
![现网实机 HUD 基线](ui-feedback-129/proto-exp-a-current.png)

### 6. 官方 UI 图标图鉴（说明 14xxx 图标自带圆环）
![官方 UI 图标图鉴](ui-feedback-129/gallery-official-ui.png)

## 代码与原型索引

- HUD 布局真源：`client/rules/hud_layout.lua`
- HUD / 控件装配：`client/host/sea_hud.lua`、`client/host/combat_hud.lua`、`client/host/hud_widgets.lua`、`client/host/weapon_controls.lua`
- 船体与角色表现：`client/host/ship_presentation.lua`、`server/host/ship_body.lua`、`common/assets/migrated_manifest.lua`、`common/domain/ship_stats.lua`、`common/core/constants.lua`
- 图标真源：`common/assets/official_catalog.lua`
- 现有原型脚本（未追踪验证目录）：`tmp/ui-proto/concept_y_pirate.lua`、`tmp/ui-proto/concept_x_floating.lua`
