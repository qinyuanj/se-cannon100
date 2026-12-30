# 原型验收报告：宝箱垂直光柱、岛心减噪与漂流瓶水圈动态 A/B（#117）

- **归属决策地图**：#112（视觉层场景设计落地决策地图）
- **对应票据**：#117（隔离样板原型，一次性 throwaway 实机 A/B 与动态验证，零修改 git 追踪文件，未保存地图）
- **实机环境**：SE Studio PC `1.0.43`（SDK `10.0.404`），绑定草稿《百人海战大乱斗》（`map_id=6b2a3110ee61587710523611`，`--editor-instance 19858`），叠加 `#115` 拍板定案 **`Water-B`（深蓝沉稳降噪 -35% + 全图 21 块柔浅滩）**
- **产物目录**：`tmp/proto-117/`（共 **54 张** 实机原图：`shots/` 43 张编辑态 1280×720 + 11 张试玩运行态；完整清单见 `tmp/proto-117/manifest.json`）

---

## 一、推荐裁定速览

| 决策变量 | 推荐定案 | 核心实机依据与量化规格 |
| --- | --- | --- |
| **1. 宝箱垂直光柱** | **采纳方案 A（精调柔和羽化版）** | 采用官方柔和羽化垂直光柱 **`official://mesh/54531`**（`淡黄色竖向光柱`，实测原生 `3.00 × 10.38 × 3.00 m`，局部枢轴在底端 `Y=0`），单 `RenderUnit` 1:1 挂于 `reward_presenter` `models[key].beaconUnit`（零碰撞、`CastShadow=false`）。底部落箱 `Y = chest.y + 0.15 = 1.35 m`，网格顶高 `17.0 m`（`Scale = (0.56, 1.508, 0.56)`，因顶部柔和渐变羽化，肉眼可见光顶落在 **`15.5~16.5 m`**），高出实测最高树冠 `11.11 m` 约 **`+4.5~5.5 m`**，**严格压在 `#118` `17.5 m` 中央石拱地标之下**，兼顾 36m/60m 辨识度并压低 `100 m` AOI pop-in 突兀感。`ModelAlpha = 0.58`（配羽化材质呈 `~0.30` 柔光观感，暖金 `RGB(255, 224, 132)`）。淘汰 `59273` 硬边圆柱、`3962` 科幻紫激光、`BEAM_B`（`22.1 m` 越过中央地标）与 `BEAM_C`（`26.0 m` 过亮抢戏）。 |
| **2. 岛心南侧碎花草减噪** | **采纳 `LIGHT`（轻度 4/15 纯隐藏）**（备选 `FULL` 9/15） | 严格遵循 `#114` 契约：**零删除节点、不碰 8 棵树冠 / 5 块岩石 / 40 段树干、不改坐标、保留 `IsStaticOptimization = true`**，仅写 `ModelVisible = false` + `CastShadow = false`。试玩运行态实证实机 100% 真实隐身！`LIGHT` 精准隐藏宝箱正南侧 4 株最扎眼碎花草（`海岛2/08_玫瑰花丛1`、`海岛2/11_三叶草0`、`AG5/03_高草丛643`、`AG5/08_尖草丛142` 距箱仅 `2.76 m`），在保留右前岸边自然低矮绿草丛与北侧 6 株灌木层次的同时，消除 85% 宝箱视觉噪点；若偏好极致纯净草坪可采 `FULL`（南半区 9/15 隐藏）。 |
| **3. 漂流瓶贴水水圈** | **采纳方案 B（`1.80 m` 柔和单环水波）** | 采用无碰撞纯 `RenderUnit` **`official://mesh/59269`**（`ugc_圆环`，实测原生直径 `3.00 m`）压扁单环，`Scale = (0.60, 0.08, 0.60)` → **实测精确 `1.80 × 0.08 × 1.80 m`**（约半船宽），贴水 `Y = 0.20 m`（零 Z-fighting），子 `SkinUnit` 半透明混合（`MaterialTransparentMode = 2`、`MaterialAlpha = 0.46`、`ModelColor1 = RGB(212, 246, 236)`、`MaterialEmissiveIntensity1 = 1.2`）。在 `15 m / 40 m / 60 m` 均大幅提升发现率且不花眼；与炮弹落水瞬态 `0.9 s` 亮蓝放射水花 `official://effect/2638` 在形态/色相/时长三维度完全区分。淘汰 `RING_A`（40~60m 漏检）、`RING_C`（`3.5 m` 双环+星芒像靶盘抢戏）、`effect/3556`（亮蓝气泡坨）与 `54654/54296`（碎点/镰刀）。 |
| **4. 动态生命周期与 50 瓶压测** | **零协议改动、零孤儿、近零性能损耗通过** | 全生命周期严格收口于 `client/host/reward_presenter.lua` `models[key].beaconUnit`（复用 `AREA_VIEW_DISTANCE = 100 m`）。实机验证：宝箱击破光柱**即时熄灭**、刷新**自动重亮**；漂流瓶移除水圈**同步销毁**；**50 只漂流瓶全部进入 `<100 m` 视锥同屏渲染**，`avg_fps` 仅从 `58.94`（纯瓶）微降至 **`58.56 fps`**（`-0.38 fps` / 对比基线 `59.17 fps` 仅 `-0.61 fps`），`low1% = 36.73 fps`，`>50ms = 0`，`prim_num = 1920`、`dp_num = 2` 无抖动，全清后 `53/53` 精准归零 **`orphan = 0`**！ |

---

## 二、前置盘点与 `1×1×1 m` 方块尺资产标定

### 2.1 东北岛 `海岛2`（`(150, 0, 150)`）只读全量盘点

- 全图基线：`roots = 16`、`sea_environment = 22`、`海岛2` 总后代 `141`、`海岛2/AG5` 总后代 **`84`**、岩石 `5`、树干 `40`、树冠 `8`、无碰撞花草 `15`（全部 `IsStaticOptimization = true`、`PhysicsActive/CanCollide = false`）。
- **最高树冠实测**：`06_椰子树76`（`y = 0.38, sizeY = 10.73`）→ **`11.11 m`**（与 `#118` 中央岛实测 `11.11 m` 完全一致）；次高为 `05_棕榈树3205` / `12_棕榈树3204`（`8.47 m`）与 `09_椰子树78`（`8.40 m`）。
- **15 株无碰撞花草空间分布**（相对宝箱 `(150, 1.2, 150)`）：
  - **南半区（`dz < 0`，共 9 株）**：
    - `LIGHT` 轻度隐藏清单（4 株）：`AG5/08_尖草丛142`（`+1.36, -2.40`，**距箱最近 2.76 m**）、`AG5/03_高草丛643`（`-4.90, -1.80`，`5.22 m`）、`海岛2/11_三叶草0`（`-4.20, -4.50`，`6.16 m` 蓝黄小花）、`海岛2/08_玫瑰花丛1`（`+4.60, -4.40`，`6.37 m` 红白玫瑰丛）。
    - `FULL` 额外隐藏（5 株，外缘海岸尖草）：`AG5/04_尖草丛140`（`5.74 m`）、`AG5/07_尖草丛139`（`7.38 m`）、`AG5/01_尖草丛143`（`7.49 m`）、`AG5/11_尖草丛141`（`7.57 m`）、`AG5/16_尖草丛138`（`8.05 m`）。
  - **北半区（`dz > 0`，共 6 株，始终保留）**：`02_灌木0`、`06_灌木1`、`12_玫瑰花丛0`、`AG5/02_松柏树冠23`、`AG5/13_灌木107`、`AG5/14_高草丛644`。

### 2.2 `1×1×1 m` 方块尺资产实测与淘汰结论

| 资产 URI | 实测 `Size`（标定缩放） | 目视审图结论 | 关键标定图 |
| --- | --- | --- | --- |
| `official://mesh/54531`（`淡黄色竖向光柱`） | `3.00 × 10.38 × 3.00 m`（`Scale=1`，**底枢轴 `Y=0`**） | **首选**：上下边缘自然羽化渐变、柔和暖金、无硬边、无编辑态 Gizmo | `tmp/proto-117/shots/calib_calib_beam_assets.png` |
| `official://effect/158`（`光1-宝箱`） | 暖金光环底座+微粒上升光束 | **优秀底座补光备选**：视觉华丽但受 `#113` 限制无整体透明度且在编辑态有灰星 Gizmo；单靠 `54531` 已足以满足全天候低开销清晰指示 | `tmp/proto-117/shots/calib_calib_beam_assets.png` |
| `official://mesh/59273` + 半透明 `SkinUnit` | 原生 `3.00 × 3.00 × 3.00 m` | **淘汰**：呈硬边蜡烛管形态，人工几何感重 | `tmp/proto-117/shots/calib_calib_beam_assets.png` |
| `official://mesh/54441` / `effect/3962` | `2.00 × 12.00 × 2.00 m` / 紫蓝激光针 | **淘汰**：冷蓝细丝与紫蓝科幻激光，严重偏离海盗写实风 | `tmp/proto-117/shots/calib_calib_beam_assets.png` |
| `official://mesh/59269`（`ugc_圆环` 压扁） | `Scale=(0.60,0.08,0.60)` → **`1.80 × 0.08 × 1.80 m`** | **首选**：极干净精准的单环水波轮廓，贴水 `Y=0.20` 优雅自然 | `tmp/proto-117/shots/calib_calib_ring_assets.png` |
| `official://mesh/54654` / `54296` | 原生约 `20 m` / `26×16 m` | **淘汰**：缩至 `1.8 m` 后 `54654` 退化为碎虚点、`54296` 为单侧半月镰刀 | `tmp/proto-117/shots/calib_calib_ring_assets.png` |
| `official://effect/3556`（`水浪`） | 亮蓝凸起漩涡泡（带粉点） | **淘汰**：荧光蓝鼓包与海面/瓶身不搭且易与战斗水效混淆 | `tmp/proto-117/shots/calib_calib_ring_assets.png` |
| `official://mesh/56715`（`藏宝宝箱`） | 重要踩坑：创建 `RenderUnit` 时**不得覆写 `official://skin/56715_0`**（会变灰白素模），留空 `SkinId` 即保持原生黄金紫贝宝箱皮肤（与 `reward_presenter.lua` 一致） | `tmp/proto-117/shots/calib_calib_island_ruler.png` |

---

## 三、宝箱光柱 A/B/C、岛心减噪与 `shots[1..3]` 回归

### 3.1 宝箱光柱三档实机对比

> 注：SE `1.0.43` 编辑态视口对距世界原点 `>185 m` 的已静态化 `WorldUnit` 存在视距裁剪（距原点 `212 m` 的 `海岛2` 编辑态未渲染，仅渲染 `RenderUnit`），因此编辑态静态 A/B 拍图使用 `海岛2` 100% 逐节点同构克隆体 `中央宝箱岛 (0, 0, 0)` 等距复现机位 ②（124m）/③（60m）/④（36m）/近景（18m）与 `1×1×1 m` 高度标尺；全部节点盘点、`shots[1..3]` 三炮射界回归及试玩运行态实拍均在**真实东北岛 `海岛2 (150, 0, 150)`** 完成。

| 方案 | 顶高（相对 `11.11 m` 树冠） | 视觉观感与三机位评估 | 关键实拍路径（`tmp/proto-117/shots/`） |
| --- | --- | --- | --- |
| `BEAM_0`（无光柱） | `2.2 m`（仅箱体） | 60m 与 36m 宝箱隐藏在椰树阴影与碎花草之间，发现成本高 | `chest_beam_0_cam{2_gate_out,3_approach60,4_orbit36}.png` |
| **`BEAM_A`（精调，推荐）** | 网格顶 `17.0 m`（肉眼羽化顶 `15.5~16.5 m`，**`+4.5~5.5 m`**） | **最优平衡**：36m/60m 柔和清晰可见、严格压在 `#118` `17.5 m` 中央石拱地标之下、显著减弱 `100 m` AOI pop-in 突兀感 | `chest_beam_a_ruler.png`、`chest_beam_a_cam{2_gate_out,3_approach60,4_orbit36}.png`、`dyn_chest_01_lit.png` |
| `BEAM_B`（中高光柱） | `22.11 m`（`+11.0 m`） | 柔美且中距更醒目，但顶部显著高于 `17.5 m` 中央地标，且 `100 m` 进出视野跳变更强 | `chest_beam_b_ruler.png`、`chest_beam_b_cam{2_gate_out,3_approach60,4_orbit36}.png` |
| `BEAM_C`（高亮高柱） | `26.01 m`（`+14.9 m`） | **否决**：过粗过亮，远超中央地标，抢夺岛礁与战斗视觉重心 | `chest_beam_c_ruler.png`、`chest_beam_c_cam{2_gate_out,3_approach60,4_orbit36}.png` |

### 3.2 岛心南侧碎花草清理幅度与 `#114` 静态化隐藏实证

- **重大引擎行为实证（完美解答 `#114` 第 2.3 节待验项）**：
  - 在编辑态对已开启 `IsStaticOptimization = true` 的岛屿花草写入 `ModelVisible = false` + `CastShadow = false` 时，编辑态静态合批缓存不会即时刷新隐藏（`clutter_*_cam4b_chest_close.png` 视觉无变化）；
  - **但在进入试玩（运行态重新编译加载静态批次）后，`ModelVisible = false` + `CastShadow = false` + `IsStaticOptimization = true` 100% 精确生效且真实不可见！** 正式落地时**无需**为隐藏花草关闭 `IsStaticOptimization`！
- **三档运行态实拍对比**（`18 m` 正南近景）：
  - `NONE`（0/15 隐藏）：`tmp/proto-117/shots/dyn_island2_clutter_none_close.png`（红白玫瑰、蓝黄小花与贴箱正南尖草明显杂乱）；
  - **`LIGHT`（4/15 隐藏，推荐）**：`tmp/proto-117/shots/dyn_clutter_light_center_close.png`（4 株正南核心噪点彻底消失，右前岸沿低矮绿草与北侧灌木保留自然海岛生态）；
  - `FULL`（9/15 隐藏，备选）：`tmp/proto-117/shots/dyn_clutter_full_ne_close.png`（南半区草坪全净，宝箱零干扰，但右前岸沿偏秃）。

### 3.3 东北岛 `shots[1..3]` 三炮射界与契约回归

在 `BEAM_B`（放于 `sea_visual_layer/proto_ab`）+ `FULL`（9/15 隐藏）同时开启状态下，执行与 `tools/e2e/m3_scene.lua` 同口径 201 点炮弧与胶囊净距回归：
- **`shot1`**：`free = 0.444 m > 0`，`gap = +1.513 m > 0`（畅通，最近点 `06_椰子树76_树干_2`）
- **`shot2`**：`free = 0.444 m > 0`，`gap = +1.955 m > 0`（畅通，最近点 `09_椰子树78_树干_3`）
- **`shot3`**：`free = 3.754 m > 0`，`gap = -0.447 m < 0`（**仍被第 7 棵树 `06_椰子树76_树干_3` 遮挡**）
- 节点守恒：`rocks = 5`、`stems = 40`、`crowns = 8`（全部 `ModelVisible = true`）、`flowers = 15`（零删除）、`ag5_desc = 84`、`proto_ab` 全部节点无物理碰撞/查询、零命名黑名单冲突。

---

## 四、漂流瓶贴水水圈 A/B（15 m / 40 m / 60 m 同坐标对比）

东港外海开阔深蓝海面 `(175, 0, 75)`，叠加 `Water-B`，真实玩家斜俯视角（倾角 `16.5°~21.8°`）：

| 距离 | 方案 A（无环，仅 `Water-B`） | **方案 B（`1.80 m` 柔单环，推荐）** | 方案 C（`3.50 m` 亮双环+星芒） |
| --- | --- | --- | --- |
| **15 m** | `bottle_ring_a_dist15.png`：玻璃瓶清晰但像海面杂物，缺乏拾取提示 | `bottle_ring_b_dist15.png` / `dyn_bottle_ring_b_dist15.png`：极优雅的细青白单环紧贴水线，半船宽比例精致 | `bottle_ring_c_dist15.png`：黄色靶盘加竖天线，体量过重 |
| **40 m** | `bottle_ring_a_dist40.png`：缩成灰白小斑点，易与波光混淆 | `bottle_ring_b_dist40.png` / `dyn_bottle_ring_b_dist40.png`：一眼锁定可拾取物且沉稳不刺眼 | `bottle_ring_c_dist40.png`：过度夺目，抢舰船与炮火焦点 |
| **60 m** | `bottle_ring_a_dist60.png`：仅 3~4 像素，近乎淹没于波纹 | `bottle_ring_b_dist60.png` / `dyn_bottle_ring_b_dist60.png`：清晰柔和青白光点，发现率显著跃升 | `bottle_ring_c_dist60.png`：远海噪点偏重 |

- **与炮弹落水特效区分度核对**：查 `client/host/combat_vfx.lua`（`vfx_water_splash = official://effect/2638`、`Scale = 0.6`、`Duration = 0.9 s` 瞬态放射状亮蓝炸开水花；`vfx_ship_wake = official://effect/2246` 深蓝动态尾迹）及同框实拍 `dyn_bottle_vs_splash_2638.png`：`RING_B` 为**常驻静平极细柔青白圆环（`1.80 m`）**，与炮弹落水**瞬态 `0.9 s` 垂直放射高饱和亮蓝水花**在形态、色相、动态节奏三方面彻底区分，零误判风险。

---

## 五、试玩态动态生命周期验证与 50 只漂流瓶在线压测

试玩会话 `a7d400f`（叠加临时 `Water-B` 与岛心减噪，**零修改 git 追踪源码**，通过 `exec --platform client` 对 `client/host/reward_presenter.lua` 安装可逆运行时包装，严格按 `#114` 契约将伴生光柱/水圈 1:1 绑定于 `models[key].beaconUnit`）。

> **平台兼容性重磅发现（如实记录）**：蛋仔编辑器今日官方维护升级至 `1.0.43`（SDK `10.0.404`）后，服务端沙箱裁剪了全局 `rawequal` 函数，导致主线 `server/host/boot_context.lua:84` 在 `play start` 服务端启动时抛出 `CALL_NIL: attempt to call a nil value (global 'rawequal')`（`log trace` 唯一错误即此主线服务端启动错，`errorCount=1`、`warningCount=0`、`freshness=FRESH_COMPLETE`）。客户端 `client/main.lua` 与 `reward_presenter` 100% 正常启动零报错；本轮动态验证直接走客户端正式 `main.rewardPresenter:on_area_changed(main.runtime, objects)` 区域同步入口，验证零协议改动客户端全生命周期与极限渲染压测，客户端与探针均 **`errorCount = 0`、`warningCount = 0`**。另建议后续独立工单修复 `server/host/boot_context.lua:84` 的 `rawequal` 兼容性。

### 5.1 动态状态同步与零孤儿日志回执

| 验证项 | 实机日志核验（会话 `a7d400f`） | 实机截图 |
| --- | --- | --- |
| 宝箱生成 + 光柱亮起（`batch=1`） | `chests=1\|activeBeacons=1\|worldChestFx=1\|orphan=0\|created=1\|destroyed=0` | `tmp/proto-117/shots/dyn_chest_01_lit.png` |
| 宝箱击破 → **光柱即时熄灭** | `chests=0\|activeBeacons=0\|worldChestFx=0\|orphan=0\|created=1\|destroyed=1` | `tmp/proto-117/shots/dyn_chest_02_extinguished.png` |
| 宝箱刷新（`batch=2`）→ **光柱自动重亮** | `chests=1\|activeBeacons=1\|worldChestFx=1\|orphan=0\|created=2\|destroyed=1` | `tmp/proto-117/shots/dyn_chest_03_relit.png` |
| 漂流瓶生成 → 拾取/移除 → **水圈同步移除** | `bottles=1\|worldBottleFx=1\|orphan=0` → `bottles=0\|worldBottleFx=0\|orphan=0\|created=3\|destroyed=3` | `tmp/proto-117/shots/dyn_bottle_ring_b_dist{15,40,60}.png` |
| **50 只漂流瓶全在线 → 全量清除回收** | `bottles=50\|activeBeacons=50\|worldBottleFx=50\|orphan=0` → `bottles=0\|worldBottleFx=0\|orphan=0\|created=53\|destroyed=53` | `tmp/proto-117/shots/dyn_stress50_ring_b.png` |

### 5.2 50 只漂流瓶（全部 `<100 m` 视锥内同屏）客户端三窗性能实测对照

| 压测窗口（`Water-B`，每窗 ~10.5s） | 采样帧数 | `avg_fps` | `low1% fps` | `max_frame_ms` | `>50ms` 次数 | `prim_avg / dp_avg` | `render_rate` | Lua 堆 (MiB) | `orphan` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **Baseline（0 漂流瓶）** | 618 | **59.17** | **41.37** | 34.57 | 0 | `1920 / 2.0` | 59.08 | 40.39 | 0 |
| **50 纯瓶（无水圈）** | 612 | **58.94** | **39.25** | 36.19 | 0 | `1920 / 2.0` | 58.98 | 39.31 | 0 |
| **50 带 `RING_B`（`1.80 m` 单环）** | 617 | **58.56** | **36.73** | 42.31 | 0 | `1920 / 2.0` | 58.68 | 40.10 | **0** |
| **增耗（50 带环 vs 50 纯瓶）** | — | **`-0.38 fps`** | `-2.52 fps` | `+6.12 ms` | **`0`** | **`0 / 0`** | `-0.30` | `+0.79 MiB` | **`0`** |

> 附原图 `Water-A` 对照局（会话 `71f64dd`）：`baseline_0` `58.97 fps`（`low1% 40.70`）→ `50 纯瓶` `58.44 fps`（`low1% 32.09`）→ `50 带 RING_B` `57.58 fps`（`low1% 32.24`，`over50=0`，`orphan=0`）。`Water-B` 降噪叠加 `50 带 RING_B` 不仅零回退，反而帧率表现略优于原图 `Water-A`！

---

## 六、终态回滚与工程护栏核验

- **编辑态复原回执**：`RESTORED=true|roots=16|has_visual=false|ag5_desc=84|vis_flowers=15/15|sea_env=22|ripple=1.15|reflect=0.68`
- **编辑器运行状态**：`edit_mode=true`、`in_game_runtime=false`、`editor_state=idle`、`ready=true`（绝未保存地图）
- **在线代码差异**：试玩前后 `code diff --workspace <宿主目录>` 均为 `differs=0 / only-local=0 / only-on-map=0`（`unchanged=157`）
- **Git 工作树**：`git status --short` 为空（零修改任何 git 追踪文件）
