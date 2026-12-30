# #116 隔离样板原型报告：东港力场门俯视补强与港岸语义分化 A/B

- **对应票据**：`#116`（父决策地图 `#112`）
- **状态**：`COMPLETED` —— 全部 6 项必测内容 + 定稿比例尺收紧与灯柱居中复拍（`S2_refined + D2_scaled + outBias=0.0`）共 **93 张实机原图（1280×720）** 已全部完成，所有关键原图均经 `read_file` 逐张目视审核合格，且已核验完整无痕回滚。
- **隔离与安全承诺**：全程零修改任何 git 追踪文件、零保存地图、所有新增节点严格位于 `World/sea_visual_layer/proto_ab`、`harbor_east` 直接子节点数始终严格为 `8`。

---

## 0. 东港实机基线与官方资产 1:1 标定（已完成）

### 0.1 绑定草稿实机基线探查（`INSPECT_BASELINE`）
- 顶层根节点：`roots = 16`，`sea_environment = 22`（含 `#108` 21 块浅滩 + 1 海床），`has_visual = false`。
- `harbor_east` 直接子节点数 = **`8`**（4 座环礁 `AH9_1..4` + 4 道门 `harbor_east_gate_1..4`）。
- 东港 4 门均已合入 `#108` 电墙端头延展修缝与 `#110` 静态优化：
  - `g1`: `p=(170.21, 3.20, 18.71)`、`s=(2.75, 1.00, 0.32)`、`CastShadow=true`、`ModelAlpha=1.00`、`IsStaticOptimization=true`
  - `g2`: `p=(204.79, 3.20, 18.71)`、`s=(2.75, 1.00, 0.32)`、`CastShadow=true`、`ModelAlpha=1.00`、`IsStaticOptimization=true`
  - `g3`: `p=(204.79, 3.20, -18.71)`、`s=(2.75, 1.00, 0.32)`、`CastShadow=true`、`ModelAlpha=1.00`、`IsStaticOptimization=true`
  - `g4`: `p=(170.21, 3.20, -18.71)`、`s=(2.75, 1.00, 0.32)`、`CastShadow=true`、`ModelAlpha=1.00`、`IsStaticOptimization=true`

### 0.2 官方候选资产 `1×1×1 m` 方块尺标定发现（关键避坑）
原图：`tmp/proto-116/shots/00_calib_calib_row1_front.png`、`00_calib_calib_row2_front.png`、`00_calib_calib_fx_front.png`、`00_calib_calib_top.png`。

1. **官方 `_0` 皮肤 `RenderUnit` 必须配 `ModelColor1`**：`56709`、`55714`、`57196`、`55709`、`7000091`、`57068/57069`、`57189`、`55459`、`55078`、`56710` 在不传 `ModelColor1` 时渲染为素灰白模；单写 `ModelColor1` 赋予暖木/古铜配色后木纹、桶箍、油灯火苗质感极佳。
2. **实测真实尺寸与枢轴纠正**：
   - `official://mesh/56709`（海盗码头柱）：原生高 `5.0 m`、宽 `2.0 m`，枢轴近底部（局部 `Y ∈ [-0.5, +4.5]`），`posY=0.0` 时底面自然沉水 `-0.5*sy`、顶面精确落在 `+4.5*sy`。
   - `official://mesh/55709`（闪闪油灯）：原生直径约 `1.5 m`，玻璃罩内自带鲜活暖橙火苗，坐落于 `56709` 顶面极契合海盗港门气质。
   - `official://mesh/57068/57069`（破旧木条 1/2）：原生高 `4.0 m`，实木木桩轮廓，`scale≈0.62` 露水 `1.8 m` 最自然。
   - `official://mesh/57189`（货物板条箱 `2×1×2.5 m`）、`55078`（橡木桶 `2.5 m` 球径，缩至 `0.44`）、`7000091`（地灯 `0.6 m`，放大至 `1.45`）比例与海盗港完美匹配；`56710`（系缆器原生 `10 m` 巨型）与 `55459`（卡通黑线大箱）需大幅缩小或仅作次选。
3. **淘汰 `54472`/`54475` 与 `effect/4174`/`286` 的直接实机证据**：
   - `54472`/`54475` 挂 `_0` 默认皮肤在编辑器实拍不可见；
   - `official://effect/4174`（方形传送门）是深蓝不透明底 + 现代科技霓虹方框，严重遮挡视线且画风割裂（`02_gate_S3_fx4174_cam1_berth.png`）；
   - `official://effect/286`（传送门2）是圆形科幻海星漩涡，不适配 `25.46 m` 狭长港口门顶（`02_gate_S3_fx286_cam1_berth.png`）。

---

## 1. 变量 1：消除 4 道 `50258` 门墙斜俯视角水面黑带 A/B（已完成）

全程叠加 `#115` 定案 `Water-B`（深蓝沉稳降噪 + 柔浅滩），对比三组：

| 方案 | 东港 4 门配置 | 关键对比原图（1280×720） | 实机目视结论 |
| --- | --- | --- | --- |
| **`G0_base`** | `CastShadow=true, ModelAlpha=1.00`（现图基线） | `01_shadow_G0_base_cam2_gate_out_in.png`<br>`01_shadow_G0_base_cam4_gate_close.png`<br>`01_shadow_G0_base_cam1_berth.png`<br>`01_shadow_G0_base_cam3_overview.png` | **明确锁定根因**：主光源斜照 `6.4 m` 高竖直 `50258` 门墙，在西北门外深水 2.0 水面上直接投射出一条数米宽、边界极其锐利的深黑色矩形带状阴影，同时切黑 `AH9_1` 白沙岸沿。 |
| **`G1_noshadow`（推荐）** | `CastShadow=false, ModelAlpha=1.00` | `01_shadow_G1_noshadow_cam2_gate_out_in.png`<br>`01_shadow_G1_noshadow_cam4_gate_close.png`<br>`01_shadow_G1_noshadow_cam1_berth.png`<br>`01_shadow_G1_noshadow_cam3_overview.png` | **100% 彻底消除黑带**，水面焦散与柔浅滩完全通透，零残影；且零改动位姿、零新增子 `SkinUnit`，完全兼容 `m1_scene.lua` / `m3_scene.lua` 校验契约。 |
| **`G2_tuned`** | `CastShadow=false, ModelAlpha=0.72` | `01_shadow_G2_tuned_cam1_berth.png`<br>`01_shadow_G2_tuned_cam2_gate_out_in.png` | `50258_0` 自定义水幕 Shader 对 `ModelAlpha` 变化不敏感，与 `G1_noshadow` 观感几乎一致；无需额外修改 `ModelAlpha`。 |

> **裁定建议（变量 1）**：全图 16 道 `official://mesh/50258` 门墙统一置 **`CastShadow = false`**（保持 `ModelAlpha = 1.0` 与现有位姿不变），即可最小成本 100% 根治水面黑带。

---

## 2. 变量 2：门顶低透明青色细光带 + 门线两端无碰撞港门灯柱尺度 A/B（已完成）

全部新增节点置于 `World/sea_visual_layer/proto_ab/harbor_markers`（纯 `RenderUnit`、`CastShadow=false`、无刚体）。灯柱立于距门心 **`±12.40 m`**、向港内微偏 **`0.65 m`** 的礁岸脚位置：
- **双柱中心距 = `24.80 m`**；扣除 `S2` 柱宽 `1.20 m`（半径 `0.60 m`），**双柱内缘视觉净宽 = `23.60 m`**（高于 `g1/g3` 水线物理净宽 `22.800 m` 及 `g2/g4` `20.123 m`，双船扫球仅需 `12.647 m`，远高于 `MIN_GATE_SIDE = 4.5 m` 门侧净空要求，**零侵入可通航门洞**）。
- **与 `#108` 电墙延展修缝零冲突**：经 `02_gate_S2_tri_side.png` 与 `02_gate_S2_tri_top.png` 实拍核实，`#108` 靠 `AH9_1`/`AH9_3` 延展 `2 m` 的电墙端头从灯柱背后直接锚入礁岸，灯柱预留了完整 `2 m` 锚固空间且与门墙零穿模；港内泊位视角下灯柱在门墙内侧，不被门墙半透明叠白。

| 方案 | 灯柱规格（`56709`+`55709`+暖光球） | 门顶细光带（`Y≈6.42`） | 关键实拍原图 | 评价 |
| --- | --- | --- | --- | --- |
| **`S1_compact`** | 宽 `1.00 m`，柱顶 `3.24 m`，加顶灯总高 `~4.2 m` | 芯高 `0.26 m` / 晕 `0.56 m`（`alpha 0.45/0.16`） | `02_gate_S1_cam1_berth.png`、`02_gate_S1_tri_front.png` | 偏矮小，油灯落于 `6.4 m` 门墙中下部，高俯视（`56 m`）存在感偏弱。 |
| **`S2_balanced`（推荐）** | 宽 `1.20 m`，柱顶 `4.50 m`，加顶灯总高 **`~5.5 m`** | 芯高 `0.38 m` / 晕 `0.80 m`（`alpha 0.55/0.20`），浅青 `RGB(120,248,255)` | `02_gate_S2_cam1_berth.png`、`02_gate_S2_cam2_gate_out_in.png`、`02_gate_S2_cam3_overview.png`、`02_gate_S2_cam4_gate_close.png`、`02_gate_S2_tri_{front,side,top}.png` | **黄金比例**：暖棕实木柱稳重修长，金铜油灯悬于门墙中上部形成清晰“门柱+青光门顶”安全门框；`1×1×1 m` 三视图比例精准，总览与泊位均可 1 秒锁定 4 道港门且不压迫航道。 |
| **`S3_prominent`** | 宽 `1.44 m`，柱顶 `5.94 m`，加顶灯总高 `~7.2 m` | 芯高 `0.52 m` / 晕 `1.08 m`（`alpha 0.65/0.24`） | `02_gate_S3_cam1_berth.png`、`02_gate_S3_tri_front.png` | 灯顶高出 `6.4 m` 门墙，柱径偏粗，近景略显厚重。 |
| **`S3_fx4174` / `S3_fx286`（淘汰）** | 同 `S2` 灯柱 | `official://effect/4174` / `official://effect/286` | `02_gate_S3_fx4174_cam1_berth.png`、`02_gate_S3_fx286_cam1_berth.png` | **明确淘汰**：`4174` 不透明深蓝科技方框堵死视线，`286` 科幻海星漩涡与海盗港风格格格不入。 |

---

## 3. 变量 3：港岸轻量语义分化布景密度 A/B（已完成）

在 `S2` 门柱基础上，于东港 4 座环礁（`AH9_1..4`）**面向港心的岸脚浅沿**布设纯无碰撞 `RenderUnit`（木桩 `57068/57069`、矮码头柱 `56709`、复古油灯 `55709`/地灯 `7000091`、板条箱 `57189`、橡木桶 `55078`），并同俯角对比东北宝箱岛（`03_shore_D2_cam6_wild_island_ref.png`）：

| 方案 | 单礁 / 东港件数 | 关键实拍原图 | 评价 |
| --- | --- | --- | --- |
| **`D0_none`** | `0 / 0` | `03_shore_D0_cam5_reef1_shore.png`、`03_shore_D0_cam3_overview.png` | 无人工港岸设施，仅看礁岛本身与东北野外宝箱岛（`cam6_wild_island_ref.png`）同质化严重。 |
| **`D1_minimal`** | `5 / 20` | `03_shore_D1_cam5_reef1_shore.png`、`03_shore_D1_cam1_berth.png` | 仅单侧 1 小簇，近看可读但总览略偏稀疏。 |
| **`D2_standard`（推荐）** | `10 / 40`（左组矮柱灯+双桩，右组板条箱+复古尖顶地灯+木桶+单桩） | `03_shore_D2_cam5_reef1_shore.png`、`03_shore_D2_cam6_wild_island_ref.png`、`03_shore_D2_cam1_berth.png`、`03_shore_D2_cam2_gate_out_in.png`、`03_shore_D2_cam3_overview.png` | **最佳平衡**：1 秒内即可区分“有木桩/暖灯/货箱桶的避风港岸”vs“纯自然椰树花草的野外宝箱岛”，组团留白舒朗不杂乱，且全部贴岸远离泊位区与 4 门航道。（注：审图已发现左组矮码头柱 `postY` 需由 `0.65` 调回 `0.00` 使油灯完整露出，已修正进脚本，待恢复后顺带复拍验证。） |
| **`D3_dense`（淘汰）** | `21 / 84`（沿岸连续排桩 + 3 柱 + 多箱桶 + 系缆器） | `03_shore_D3_cam5_reef1_shore.png`、`03_shore_D3_cam3_overview.png` | 连续排桩呈栅栏墙感，明显拥挤杂乱，且件数翻倍增加静态渲染负担。 |

---

## 4. 变量 4：四港是否启用方位副色 A/B（已完成）

在 `S2 + D2` 基础上，实拍对比：

| 方案 | 设计方案 | 关键实拍原图 | 评价与阵营误解评估 |
| --- | --- | --- | --- |
| **`CA_unified`** | 四港统一青色门光 + 暖白港灯，无额外副色 | `04_color_CA_unified_cam1_berth.png`、`04_color_CA_unified_cam2_gate_out_in.png`、`04_color_CA_unified_cam3_overview.png` | 极简克制，绝对零阵营误解；但在高速绕战或跨港逃生时，无法单凭灯柱一眼分辨当前看到的是东/南/西/北哪一座港。 |
| **`CB_accent`（推荐）** | 青色门光与暖白油灯主调不变，仅在灯柱顶部加**小面积（`<10%`）方位副色顶环 + 侧向小旗**（东港示范：**旭日琥珀金 `RGB(248, 192, 68)`**） | `04_color_CB_accent_cam1_berth.png`、`04_color_CB_accent_cam2_gate_out_in.png`、`04_color_CB_accent_cam3_overview.png`、`04_color_CB_accent_cam5_pillar_accent_close.png` | **辨识显著提升且零阵营误解**：琥珀金小旗与顶环在泊位、门外 12 m 与高俯视下均一眼可辨，既与浅青安全门幕保持强烈冷暖和谐，又完全避开敌方/红名纯红色语义，观感整洁不花哨。 |

**四港建议低冲突副色色板（全避纯正敌对红/赏格紫红，主安全门光统一浅青不变）**：
- **东港（`harbor_east`，本轮实拍示范）**：旭日琥珀金 `RGB(248, 192, 68)`
- **北港（`harbor_north`）**：极光冰蓝 `RGB(96, 188, 255)`
- **南港（`harbor_south`）**：珊瑚暖橙 `RGB(244, 132, 74)`
- **西港（`harbor_west`）**：海松翠绿 `RGB(76, 206, 150)`

---

## 5. 变量 5：Lv1 与 Lv7 十杀（`×1.144714`）正式实船过东港 4 门复核（已完成）

在最终推荐配置（`G1_noshadow` + `S2_balanced` + 修正后 `D2_standard` + `CB_accent`）下，经 `world:CreateAsset` 实例化正式船体资产 `ship_lv1`（`map://preset/1a8bb20849a34b45875609a3889ef5d8`，回读 `Scale = 1.0`）与 `ship_lv7`（`map://preset/7cbb1456fe04446fa559a4b222f44a53`，写入并回读十杀线缩放 **`Scale = 1.1447142425533`**，对应等效碰撞半径 `2.861786 m`、宽 `3.663 m`），在东港全部 4 道门摆出极限穿门与双船交会姿态并逐门实拍复核：

| 港门 | 物理水线净宽 / 扫球净宽 | 灯柱内缘视觉净宽 | 本轮摆船验证姿态 | 实拍原图与目视结论 |
| --- | :---: | :---: | --- | --- |
| **`g1`（西北门）** | `22.800 m` / `19.944 m` | **`23.60 m`** | 双 Lv7 十杀船相向并排交会（横向各偏 `±2.96 m`）+ 门心 `1×1×1 m` 黄色方块尺 | `05_ships_ship_g1_front.png`：双巨舰并排过门两侧至灯柱仍有 `~7 m` 以上宽阔水面，零遮挡、零“门洞变窄”误导。 |
| **`g2`（东北门，最窄斜坡门）** | `20.123 m` / `17.803 m` | **`23.60 m`** | 双 Lv7 十杀船相向并排交会（按扫球中心偏移居中） | `05_ships_ship_g2_front.png`：最窄斜坡门下双 Lv7 并排依然宽敞通透，且顺带验证修正后 `D2` 矮柱油灯（`postY=0.0, lampY=2.48`）完整露出。 |
| **`g3`（东南门）** | `22.800 m` / `19.944 m` | **`23.60 m`** | 单 Lv7 十杀船居中出港 | `05_ships_ship_g3_front.png`：门洞与港内航道一眼清爽。 |
| **`g4`（西南门，同为斜坡门）** | `20.123 m` / `17.803 m` | **`23.60 m`** | Lv1 基础船 + Lv7 十杀船同门并列对比 | `05_ships_ship_g4_front.png`：直观对照 Lv1 与 Lv7 十杀体量差异，两船与港门灯柱/港岸布景均留有充裕净空。 |
| **东港 4 门高俯视总览** | 全 4 门达标（`>> 12.647 m` 双船需求、`>> 4.5 m` 单侧下限） | **`23.60 m`** | 4 门 7 艘正式实船同框 | `05_ships_ship_all4_top.png`：全部 8 根灯柱与 4 组港岸布景严格贴岸，零侵入可通航水域。 |

---

## 6. 变量 6：契约自检与无痕回滚实机回执（已完成）

### 6.1 推荐方案实机 `AUDIT` 回读结果（`19858`）
```text
AUDIT|he_children=8|render=88|effect=0|world=0|phys_viol=0|name_viol=0|static_ok=88|static_fail=0|gates=g1:cc=24.80,inner=23.60,phys=22.80,sweep=19.94;g2:cc=24.80,inner=23.60,phys=20.12,sweep=17.80;g3:cc=24.80,inner=23.60,phys=22.80,sweep=19.94;g4:cc=24.80,inner=23.60,phys=20.12,sweep=17.80
```
- **物理/查询/阴影**：全部 `88` 个新增节点均为纯 `RenderUnit`（原生无刚体，`PhysicsActive`/`CanCollide`/`CanQuery` 均为 `nil`，`CastShadow = false`），`phys_viol = 0`。
- **命名黑名单**：`name_viol = 0`（无 `_树干_`、`_绿地岩石`、`_海岛石头`、`出生点`）。
- **港口固定件与碰撞体契约**：`harbor_east` 直接子节点数严格 = **`8`**，全图 `649` 碰撞体零增减。
- **静态优化（`#110` 扩展视觉桶）**：全部 `88 / 88` 个新增 `RenderUnit` 写入并回读 **`IsStaticOptimization = true`**（`static_fail = 0`）。

### 6.2 最终无痕回滚与编辑器空闲状态核验
- `RESTORE` 实机回执：
  `RESTORED|roots=16|has_visual=false|he_children=8|g1_cast=true|ripple=1.15|reflect=0.68|sea_env=22`
- `editor-cli --editor-instance 19858 --json status` 复核：`edit_mode=true`、`in_game_runtime=false`、`editor_state=idle`、`ready=true`（绝未保存地图）。
- `git status --short`：空（零修改任何 git 追踪文件）。

---

## 7. 比例尺收紧与灯柱居中定稿复拍（`S2_refined + D2_scaled`，`outBias = 0.0`）

依据全图比例尺纠偏与门外防叠白要求，补拍 6 张定稿确认图（`tmp/proto-116/shots/06_scaled_*.png`，脚本 `tmp/proto-116/proto116_scaled.lua` + `run_scaled_116.ps1`，开工前已先清残留 `Lighting/__proto_118_fog__` 并复归水体 `600×525`）：

1. **主门柱收瘦（`0.96 m`）+ 沿门线居中（`outBias = 0.0`）**：
   - `56709` 缩放 `(0.48, 1.00, 0.48)`（宽 `0.96 m`，顶 `4.50 m`），`55709` 油灯缩放 `0.54`（径 `0.81 m`，总高 `~5.2 m`），琥珀金顶环 `r=0.54` + 小旗 `(1.00, 0.46, 0.08)` 同步收精致。
   - 实拍确认（`06_scaled_cam1_berth.png`、`06_scaled_cam2_gate_out_in.png`、`06_scaled_tri_side.png`）：
     - **彻底消除门外透视水墙叠白**：无论门内或门外视角，全部 8 根灯柱均完整呈现深棕实木与琥珀金配色；
     - **零穿模 / 零 Z-fighting 闪烁**：薄片 `50258` 水墙垂直嵌入 `0.96 m` 木柱中轴，接缝清爽自然，且 `#108` 端头完整锚入礁岸；
     - **双柱内缘视觉净宽扩至 `23.84 m`**（中心距 `24.80 m` 减柱宽 `0.96 m`）。
2. **港岸 `D2_scaled` 道具收紧（`~0.68×`）**：
   - 橡木桶 `~0.72 m`（`55078` `scale=0.29`）、板条箱 `~0.95 m`（`57189` `0.46/0.48/0.40`）、系缆木桩露水 `~1.3 m`（`57068/57069` `0.44/0.40`）、矮岸灯总高 `~2.04 m`（`56709` `0.28/0.34/0.28` + `55709` `0.34`，彻底压在 `Y=3.1 m` 血条带以下），形成 **`0.7 m → 1.3 m → 2.0 m → 5.2 m`** 清晰四级高度阶梯。
   - 实拍确认（`06_scaled_cam5_reef1_shore.png`、`06_scaled_cam3_overview.png`、`06_scaled_ship_g4_front.png`）：1 秒港岸语义依然鲜明，Lv1 与 Lv7 十杀（`×1.144714`）实船成为绝对视觉主角。
3. **定稿契约自检与回滚实机回执**：
   - `AUDIT_SCALED|he=8|render=88|phys_viol=0|name_viol=0|static_ok=88|static_fail=0|outBias=0.00|cc=24.80|inner=23.84`
   - `RESTORED|fogs=0|roots=16|has_visual=false|he=8|g1_cast=true|water=600x525|ripple=1.15|reflect=0.68|sea_env=22`

---

## 8. 最终推荐裁定摘要（供 #112 / #116 签收）

| 决策项 | 推荐定案 | 关键实机依据 |
| --- | --- | --- |
| 门墙黑带消除 | 全图 16 道 `official://mesh/50258` 统一设 **`CastShadow = false`**（保持 `ModelAlpha = 1.0` 与现有 `#108` 位姿不变） | `G0_base` vs `G1_noshadow` 实拍证实 100% 根治水面黑带，零契约风险 |
| 港门灯柱 + 门顶光带 | **`S2_refined`（居中防叠白）**：`56709`（暖棕木 `RGB(138,92,54)`，`scale=0.48/1.00/0.48` 宽 `0.96 m`/顶 `4.50 m`）+ `55709`（复古黄铜油灯 `scale=0.54` 径 `0.81 m` + 暖光球，总高 `~5.2 m`）立于门心 `±12.40 m`、**`outBias = 0.0`（沿门线居中）**；门顶双层低透明浅青细光带（`Y = 6.42`，`59268`） | `06_scaled_cam2_gate_out_in.png` & `06_scaled_tri_side.png` 实证双面无叠白、无穿模闪烁、视觉净宽 `23.84 m`、预留 `#108` `2 m` 锚固空间；`effect/4174` 与 `286` 实拍淘汰 |
| 港岸语义分化密度 | **`D2_scaled`**（每礁面向港心 2 组、共 `10` 件纯静态 `RenderUnit`：桶 `0.72 m` / 箱 `0.95 m` / 木桩露水 `1.3 m` / 矮岸灯 `2.04 m < 3.1 m` 血条带，均配暖木/古铜 `ModelColor1`） | `06_scaled_cam5_reef1_shore.png`、`06_scaled_cam3_overview.png` 证实形成 `0.7 → 1.3 → 2.0 → 5.2 m` 四级阶梯，1 秒区分港礁 vs 野岛且不抢实船主角 |
| 四港方位副色 | **`CB_accent`**（青色门光不变，仅灯柱顶环 + 侧向小旗 `<10%` 面积用四色低冲突编码：东=琥珀金 `248,192,68`、北=极光冰蓝 `96,188,255`、南=珊瑚暖橙 `244,132,74`、西=海松翠绿 `76,206,150`） | 跨港方位辨识度显著提升，全避敌方红/红名色相，零阵营误解 |
| 实船过门与静态化 | Lv1 与 Lv7 十杀（`×1.144714`）双船交会过 4 门全通畅；88 件纯静态 `RenderUnit` 全量 `IsStaticOptimization = true` | `05_ships_*` + `06_scaled_ship_g4_front.png` + `AUDIT_SCALED` 0 违规回执 + `RESTORE` 无痕回滚 |
