# SE 官方表现选配与皮肤预览图截取规范

本文沉淀《百人海战大乱斗》不走原图搬迁的 SE 官方资产选配台账、待补美术缺口清单，以及供各批次船体迁移子任务（#14、#16、#17、#18）复用的统一船体三视图与 10 款战舰皮肤商店预览图截取规范。原图 3D 资产搬迁策略见 [assets-and-map.md](assets-and-map.md) 与 [ADR-0007](adr/0007-computer-use-asset-migration.md)，玩法与商品规格见 [game-spec.md](game-spec.md) 与 [monetization.md](monetization.md)。

## 1. 真源与编号口径

- **机器可读单一真源。** 全部 114 项选配条目与缺口记录统一维护于 [official_catalog.lua](../common/assets/official_catalog.lua)（零引擎依赖纯 Lua），机械格式校验与仓库官方资产表溯源由 [official_catalog_test.lua](../tests/unit/se_cannon100/official_catalog_test.lua) 强校验。本文侧重选配依据、视觉复核结论、缺口排期与拍摄标准，不逐行镜像 Lua 源码。
- **两代编号不混用。** 本仓存在两套官方检索源：① 宿主同步导出的 [OfficialAsset.lua](../data/OfficialAsset.lua)（`official://mesh|effect|audio|image/...`，含 `--Duplicated Names!` 同名注释段）；② `.teamai/docs/eggy-se/assets/*.csv` 与 `editor-cli docs search --docset asset`（提供 `WorldUnit`/`RenderUnit`/`EffectUnit` 的 `official://preset/...`、包围盒半长及 AI 外观描述）。严禁按显示名猜拼 URI，也禁止把 CSV 编号直接当作 `OfficialAsset.lua` 编号互换；仅在两侧编号与外观描述完成交叉复核后才登记 `csvRef`。
- **外观名实核验结论。** 实查 `image.csv` 与 `model.csv` 发现多处“名称与实际外观不符”的条目，选配时均以实际外观描述为准：
  - `official://image/11065` 名称为「对」，实际外观为三峰纯金宝石皇冠（适配榜首称号「海贼王」）；
  - `official://image/11061` 名称为「皇冠」，实际外观为金蓝胜利奖杯（适配「赏金收割王」）；
  - `official://image/14009` 名称为「望远镜」，实际外观为大口径喇叭炮口卡通火炮（适配 6 磅炮）；
  - `official://image/14098` 名称为「瞄准」，实际外观为闭眼卡通头像，已淘汰，改选外观为环形准星的 `official://image/15114`（「法术瞄准镜」）；
  - `official://mesh/50258` 名称为「s10_电墙小」，实际外观为浅青色半透明竖直水墙与焦散光影，高度契合避风港透明力场门。

### 覆盖总账一览

| 分类 (`category`) | 总计 | 已选配 (`selected`) | 待补缺口 (`gap`) | 缺口最晚里程碑分布 |
| --- | ---: | ---: | ---: | --- |
| 场景功能物件 (`scene_prop`) | 3 | 3 | 0 | — |
| 核心战斗特效 (`combat_vfx`) | 9 | 9 | 0 | — |
| 核心战斗与界面音效 (`combat_sfx`) | 5 | 5 | 0 | — |
| 32 项技能图标 (`ui_icon_skill`) | 32 | 27 | 5 | M2: 5 |
| 28 件配件图标 (`ui_icon_accessory`) | 28 | 13 | 15 | M2: 15 |
| 24 项商业化商品图标 (`ui_icon_goods`) | 24 | 14 | 10 | M1: 1，M2: 2，M3: 7 |
| 五榜与称号图标 (`ui_icon_leaderboard_title`) | 6 | 6 | 0 | — |
| 免费活动图标 (`ui_icon_activity`) | 7 | 5 | 2 | M3: 2 |
| **合计** | **114** | **82** | **32** | **M1: 1，M2: 22，M3: 9** |

## 2. 场景功能物件选配（3 项）

| 业务键 | 对象 | 主选官方资产 URI | 官方名称 | 来源与 CSV 复核 | 备选候选与场景装配要点 |
| --- | --- | --- | --- | --- | --- |
| `scene_island_chest` | 海岛宝箱 | `official://mesh/56715` | 藏宝宝箱 | `OfficialAsset.lua` / `model.csv#56715`（金黄复古圆拱宝箱，带海星贝壳装饰） | 备选预设 `official://preset/101772`、`official://preset/101773`，辅光特效 `official://effect/158`。5 座宝箱岛各放独立实例，**严禁并入海岛静态合批**，保证按岛位独立寻址、首枚有效直击炮弹开启及 180 秒原地刷新。 |
| `scene_drift_bottle` | 漂流瓶 | `official://mesh/55502` | s10_星云漂流瓶 | `OfficialAsset.lua` / `worldunit.csv#1504256`（`preset=55502`） | 备选 `official://preset/1504256`、`official://mesh/55887`（玻璃瓶）。全海域上限 50 只、每 5 秒刷新 1 只，服务端维护独立刷新批次号寻址，表现件关闭刚体阻挡防止撞偏战舰，摆放时按舰船尺度统一缩放。 |
| `scene_harbor_forcefield_gate` | 避风港透明力场门 | `official://mesh/50258` | s10_电墙小 | `OfficialAsset.lua` / `model.csv#50258`（浅青色半透明竖直水墙与焦散光影） | 光幕备选 `official://mesh/54479`（青色竖向光幕）、`54193`（浅蓝拱形光墙）、`54192`（浅蓝波浪水幕）；动态门框叠加候选 `official://effect/4174`（方形传送门）、`official://effect/286`（传送门2）。4 港 16 道门独立命名寻址（`harbor_<dir>_gate_<1..4>`）；表现面板关闭对船体的刚体阻挡碰撞以确保双船顺畅通航，服务端以门线全高度几何平面拦截一切炮弹与鱼雷。 |

## 3. 核心战斗特效（9 项）与音效（5 项）选配

### 战斗特效（9 项）

| 业务键 | 表现用途 | 主选官方 URI | 官方名称 | CSV 复核 | 备选与挂接要点 |
| --- | --- | --- | --- | --- | --- |
| `vfx_muzzle_flash` | 炮口火光 | `official://effect/2273` | 火光闪现 | `effectunit.csv#2273` | 备选 `2612`、`3985`；挂接齐射炮口点单次触发 |
| `vfx_hit_explosion` | 命中爆炸 | `official://effect/1288` | 爆炸-烈焰 | `effectunit.csv#1288` | 备选 `1405`、`2270`；爆破弹按爆炸半径比例缩放 |
| `vfx_water_splash` | 水花溅射 | `official://effect/2638` | 水花-炸开 | `effectunit.csv#2638` | 备选 `498`、`3402`；落水未命中或沉船溅水触发 |
| `vfx_torpedo_trail` | 鱼雷尾迹 | `official://effect/500` | 拖尾-小水滴 | `effectunit.csv#500` | 备选 `2508`、`2291`；挂接水下鱼雷尾部持续播放 |
| `vfx_ship_wake` | 船体航迹 | `official://effect/2246` | 水面波动-小 | `effectunit.csv#2246` | 备选 `3556`、`2171`；挂接船尾水线，随航速显隐 |
| `vfx_damage_control_heal` | 损管恢复 | `official://effect/2220` | 治愈光环 | `effectunit.csv#2220` | 备选 `2400`、`3292`；损管 10 次回血期间环绕船体 |
| `vfx_shield` | 护盾 | `official://effect/3290` | 护盾 | `effectunit.csv#3290` | 备选 `713`、`4645`；复活盾与漂流瓶无敌盾共用，随十杀倍率缩放 |
| `vfx_rain` | 大风暴暴雨 | `official://effect/1850` | 暴雨 | `effectunit.csv#1850` | 拾取者与被减速的舰船各播放 2 秒 |
| `vfx_burn_dot` | 点燃持续效果 | `official://effect/786` | 火焰1 | `effectunit.csv#786` | 备选 `2433`（DUP）、`2578`；挂接甲板中心，损管清层即停 |

### 战斗与界面音效（5 项）

| 业务键 | 表现用途 | 主选官方 URI | 官方名称 | CSV 复核 | 备选与触发要点 |
| --- | --- | --- | --- | --- | --- |
| `sfx_cannon_fire` | 开炮音效 | `official://audio/7601` | 榴弹炮射击音效 | `audio.csv#7601` | 备选 `5128`、`7602`；单轮齐射播放一次避免 18 发叠音爆音 |
| `sfx_cannon_hit` | 命中音效 | `official://audio/4881` | 爆炸 | `audio.csv#4881` | 备选 `10740`、`4879`；炮弹/鱼雷命中舰体或宝箱反馈 |
| `sfx_ship_sink` | 击沉音效 | `official://audio/5111` | 淘汰别人 | `audio.csv#5111` | 备选 `5331`；可叠加落水声 `official://audio/10734` |
| `sfx_level_up` | 升级音效 | `official://audio/4236` | 提升等级UI | `audio.csv#4236` | 备选 `5150`；玩家升级或舰体升阶提示 |
| `sfx_shop_purchase` | 购买音效 | `official://audio/3814` | 收到金币 | `audio.csv#3814` | 备选 `5061`、`12200`；三处商店确认到账后播放 |

## 4. 2D UI 图标选配策略（97 项）

完整 97 项逐条键名与 URI 详见单一真源 [official_catalog.lua](../common/assets/official_catalog.lua)，各组选配策略如下：

- **32 项技能（27 选配 / 5 缺口）：**
  - 基础与成长链：无畏撞击（`14180` 蓄力冲撞）、鱼雷加速 I～IV（`14198` 咸鱼强化 + 档位角标）、鱼雷填装 I～IV（`14199` 回溯强化 + 档位角标）、损坏管制（`14118` 维修）、损管强化 I～IV（`14141` 生命值增加 + 档位角标）、损管特训 I～IV（`14005` 扳手提升 + 档位角标）、炮弹填装 I～IV（`14084` 换弹加快 + 档位角标）、舰体强化 I～IV（`14132` 防御提升 + 档位角标）。
  - 舰体升级 27～32：27 双桅帆船命中外观为双桅木帆船侧影的 `12007`（下船）；28～32（双层甲板、三桅帆船、双管鱼雷、四桅帆船、三层甲板）官方库无分阶区分图，显式登记为 M2 缺口。
- **28 件配件（13 选配 / 15 缺口）：**
  - 弹药：霰弹 `14159`、实心弹 `14155`（DUP）、爆破弹 `14185`（DUP）、燃烧弹 `14181`（DUP）；链弹无双球铁链专图归 M2 缺口。
  - 装甲：橡木 `14151` → 熟铁 `15095` → 钢质 `15476` → 合金 `15820`，材质视觉逐级递进。
  - 鱼雷：咸鱼 `14054`（DUP）、金枪鱼 `12037`、旗鱼 `14056`、大白鲨 `14127`（机械鲨鱼火箭）；虎鲸无匹配图归 M2 缺口。
  - 火炮与船帆与撞角：6 磅炮选 `14009`（DUP，实为卡通大口径火炮）；12～48 磅炮（5 项）、4 档船帆（4 项）与 4 档撞角（4 项）均归 M2 缺口。
- **24 项商业化商品（14 选配 / 10 缺口）：**
  - 4 档万贝里包（`11044`、`11046`、`15445`、`15797`）、5 档钻石包（`14149`、`15109`、`16116`、`15573`、`16621`）、新手礼包（`11074`）、钻石战舰礼包（`14027`）、自瞄（`15114` 环形准星）、立即复活（`15897` 轮回新生）、免惩罚复活（`15112` 森之庇佑）。
  - `skin_01`～`skin_10` 共 10 款战舰皮肤商店预览图按 ADR-0007 统一由迁入船体按第 6 节规范截图生成，不以官方通用图标充数。
- **五榜与称号（6 选配 / 0 缺口）：** 赏格榜/海贼王（`11065` 三峰皇冠）、赏金榜/赏金收割王（`11061` 胜利奖杯）、击杀榜/纵横四海（`14186` 剑盾徽章）、净击杀榜/制霸七武海（`11152` 盾翼勋章）、连杀榜/超神（`11006` 缎带星芒勋章，备选 `21535`）、临时称号/称号终结者（`14012` 准星击败徽标）。
- **免费活动（5 选配 / 2 缺口）：** 每日分享（`10020` 三态按钮）、点赞（`17348` 二态按钮）、收藏（`11053` 金色五角星，备选 `10068`）、邀请首次进图（`12044` 牵手爱心）、粉丝团（`12068` 应援荧光棒）；七日签到小图标与订阅铃铛图标归 M3 缺口。

## 5. 待补美术缺口台账（32 项，最晚 M3 前补齐）

所有缺口项在 `official_catalog.lua` 中 `status = "gap"`、`assetUri = nil`，严禁捏造 URI；开发期可按需读取 `temporaryFallbackUri` 防止 UI 空框，但发布验收前须替换为真实成品。

| 补齐路径 | 涵盖业务键 | 数量 | 最晚交付里程碑 | 开发期临时占位 URI | 缺口原因与补齐方式 |
| --- | --- | ---: | --- | --- | --- |
| 船体迁移截图生成 (`hull_migration_preview_capture`) | `icon_goods_skin_07`（飞翔的荷兰人号） | 1 | M1 | `official://image/12007` | 已按第 6 节出图，待上传并登记图片 URI |
| 船体迁移截图生成 (`hull_migration_preview_capture`) | `icon_goods_skin_01`、`icon_goods_skin_10` | 2 | M2 | `official://image/12007` | 已按第 6 节出图，待上传并登记图片 URI |
| 船体迁移截图生成 (`hull_migration_preview_capture`) | `icon_goods_skin_02`～`06`、`08`、`09` | 7 | M3 | `official://image/12007` | 已按第 6 节出图，待上传并登记图片 URI |
| 定制 2D 图标上传 (`custom_2d_art_upload`) | `icon_skill_28`～`32`（3～7 阶舰体升阶） | 5 | M2 | `12007` / `14116` | 官方库缺分阶帆炮/甲板区分图；可由迁入基础舰 Lv3～Lv7 截剪影或专绘 |
| 定制 2D 图标上传 (`custom_2d_art_upload`) | `icon_accessory_03`（链弹） | 1 | M2 | `official://image/12002` | 官方库缺双球铁链弹专图（`12002` 外观为手铐） |
| 定制 2D 图标上传 (`custom_2d_art_upload`) | `icon_accessory_06`～`09`（4 档船帆） | 4 | M2 | `official://image/12007` | 官方库未收录独立横帆/三角帆 2D 图标 |
| 定制 2D 图标上传 (`custom_2d_art_upload`) | `icon_accessory_15`～`19`（12～48 磅炮） | 5 | M2 | `14009` / `14116` | 官方库缺 6 档口径递进船用火炮图标 |
| 定制 2D 图标上传 (`custom_2d_art_upload`) | `icon_accessory_24`（虎鲸鱼雷） | 1 | M2 | `official://image/14127` | 官方库缺虎鲸造型鱼雷图标 |
| 定制 2D 图标上传 (`custom_2d_art_upload`) | `icon_accessory_25`～`28`（4 档撞角） | 4 | M2 | `14015` / `15482` / `14180` | 官方库缺硬木/青铜/钢质/爆破船首撞角专图 |
| 定制 2D 图标上传 (`custom_2d_art_upload`) | `icon_activity_sign_in_7d`、`icon_activity_subscribe` | 2 | M3 | `31004` / `11041` | `31004` 为弹窗底图而非方形图标；官方库缺铃铛/订阅图标 |

## 6. 船体三视图与 10 款战舰皮肤商店预览图截取规范

本节适用于 #14（探路批）、#16（首批剩余）、#17（二批）和 #18（三批）。7 艘基础舰与 10 款战舰皮肤共用以下机位、标定和光照约定。

### 6.1 坐标系、原点与方块尺约定

- **朝向与原点。** 以**船心水线**为拍摄局部原点 `(0, 0, 0)`，`+Z` 为船头前向，`+Y` 竖直向上，`+X` 指向右舷。使用隔离拍摄点时，将船、标尺、注视点与机位一起平移到该点，记录世界坐标。
- **注视点 `target`。** 取实测船体可见外包围盒的竖直中点 `target = Vector3.New(0, hullVisibleCenterY, 0)`，确保吃水线、船身与桅顶在画面中竖直居中。
- **方块尺。** 用 `official://preset/106301` 的 `1×1×1` 方块。其 `Position` 在底面中心。正视与俯视时放在右舷外侧 `(halfWidth + 1.5, 0, 0)`，右视时移至船头前方 `(0, 0, halfLength + 1.5)`，避免遮住舷炮。方块下沿标示水线。**拍摄商店预览图前必须移除方块尺与一切辅助标尺。**

### 6.2 标准机位参数

`World:CaptureScreenshot` 不支持正交投影开关，也不自动按包围盒缩放距离。统一按船体可见外接球半径 `radius = visibleBoundsSize.Magnitude / 2` 与垂直视场角 `fov`（度）计算拍摄距离：

```text
distance = margin * radius / sin(math.rad(fov) / 2)
```

| 视图代号 | 用途 | 机位方向（相对 `target`） | Up 向量 | `FieldOfView` | `margin` | 分辨率 (`Width × Height`) | 方块尺 |
| --- | --- | --- | --- | ---: | ---: | --- | --- |
| `front` | 正视图（看船头宽度与水线） | `Vector3(0, 0, distance)` | `Vector3(0, 1, 0)` | `35°` | `1.30` | `1280 × 720` | 开启 |
| `side` | 右侧视图（看船长、桅高与吃水） | `Vector3(distance, 0, 0)` | `Vector3(0, 1, 0)` | `35°` | `1.30` | `1280 × 720` | 开启 |
| `top` | 俯视图（看对称性与舷炮排布） | `Vector3(0, distance, 0.001)` | `Vector3(0, 0, -1)` | `35°` | `1.30` | `1280 × 720` | 开启 |
| `shop_hero` | 商店 3/4 斜视主视角（右前上方，方位角 `+40°`、俯仰角 `+22°`） | `Vector3(0.596, 0.375, 0.710) * distance` | `Vector3(0, 1, 0)` | `42°` | `1.25` | `1024 × 1024` | **关闭** |

> 说明：
> - 三视图使用 `FOV = 35°` 配合较远距离减少透视畸变。俯视图 `Z` 偏移 `+0.001`，`up = Vector3(0, 0, -1)`。按此机位，船头 `+Z` 在俯视图朝下，在右侧视图朝右。
> - 商店主视角 `shop_hero` 单位方向 `(sin40°·cos22°, sin22°, cos40°·cos22°) ≈ (0.596, 0.375, 0.710)`，同步展示船首雕像、右舷炮列与风帆纵深；画面四周保留约 10%～12% 安全留白，适配战舰商城卡片（`512 × 512` 降采样成品）与详情框展示。

### 6.3 光照、背景与渲染一致性

- **固定拍摄点。** 在绑定宿主远离五岛四港的空旷水域中心建立隔离拍摄点（清空周边 150 编辑器单位内其他船只、岛礁、宝箱、漂流瓶与临时特效）。
- **固定昼间光照。** 锁定晴朗昼间天空与主方向光，关闭动态风暴、雨雾与夜间暗色滤镜；主光来自右前上方（与 `shop_hero` 机位呈约 30° 侧顺光），避免背光黑脸或过曝丢材质细节。
- **同批同基准。** 同一艘船修改标定前后对比，或 10 款战舰皮肤横向对比时，必须锁定相同光照、曝光、背景水域色、`FieldOfView` 与分辨率。

### 6.4 编辑态 `World:CaptureScreenshot` 通道约定

1. **前置空闲态检查。** 必须先经 `editor-cli status --json` 确认 `edit_mode = true`、`in_game_runtime = false`、`editor_state = idle`；如处于试玩态，先执行 `play stop` 轮询回空闲编辑态。
   用 `editor:GetService("GameViewService")` 读取并记录 `GetViewRatio()` 和 `GetViewSize()`。三视图先调用 `SetViewRatio("16:9")` 并回读尺寸，拍完恢复原比例。直接将 4∶3 视窗输出为 1280 × 720 会把方块正面拉成矩形。可经 `editor-cli screenshot view` 调用同一截图接口并读取帧校验结果。
2. **标准调用模板。** 编辑态脚本仅临时借用 `World:CaptureScreenshot(options)` 相机（截完自动恢复原视角，无需改 `CameraType`），**严禁把输出目录指向地图资源目录**：

```lua
-- @runtime editor
local world = editor:GetService("World")
assert(world.CurrentCamera ~= nil, "编辑态相机不可用")

local target = Vector3.New(0, hullVisibleCenterY, 0)
local fov = 42
local margin = 1.25
local distance = margin * radius / math.sin(math.rad(fov) / 2)
local eye = target + Vector3.New(0.596 * distance, 0.375 * distance, 0.710 * distance)

local shotPath = world:CaptureScreenshot({
  CFrame = CFrame.LookAt(eye, target),
  FieldOfView = fov,
  Width = 1024,
  Height = 1024,
  DirPath = "D:/path/to/shot-output/shop/skin_07", -- 替换为本机临时目录或 <repo_root>/tmp/asset-previews/...
})
assert(shotPath ~= nil, "CaptureScreenshot 返回 nil")
return shotPath
```

3. **编辑器叠加层边界（三视图 vs 商店成品图）。**
   - `World:CaptureScreenshot` 画面天然包含编辑器空间网格与调试 HUD，无内置关闭开关。
   - **三视图工程验收**直接使用 `World:CaptureScreenshot` 产出留证，审图时将网格与 HUD 识别为编辑器叠加层，尺寸判读以同框 `1×1×1` 方块尺为准。
   - **10 款皮肤商店上架成品图**须保证无网格、无调试 HUD 与无选中描边：若编辑态截图裁切区内含网格/HUD，应使用相同 `CFrame` / `FOV` 在试玩态隐藏全量 UI 后经 `editor-cli screenshot game` 抓取纯净画面，或对母图做统一去底/纯净海面合成后再降采样至 `512 × 512` 上传为自定义图片资产（`custom://<id>`）。
4. **抓完自证四步。** 每次拍摄后核验：① 返回路径非 `nil`；② 文件落盘存在且像素尺寸与 `Width × Height` 一致；③ 画面非黑屏/空图/静态旧帧（必要时复核两次截图字节摘要）；④ 在对应搬迁工单记录实际 `CFrame`、`FieldOfView`、`Width`、`Height` 与标定结果。

### 6.5 文件命名与存放路径约定

临时截图产物统一落入 gitignored 的仓库 `tmp/asset-previews/` 目录（或本机工作区外临时目录，**公开仓库文档、代码与工单严禁写入本机真实绝对路径**），文件名严格使用英文业务键与像素尺寸后缀，禁止中文文件名：

```text
tmp/asset-previews/
├── orthographic/
│   └── <ship_key>/
│       ├── <ship_key>_front_1280x720.png
│       ├── <ship_key>_side_1280x720.png
│       ├── <ship_key>_top_1280x720.png
│       └── <ship_key>_iso_1280x720.png        # 可选 3/4 检视图（含方块尺）
└── shop/
    └── <skin_key>/
        ├── <skin_key>_shop_hero_1024x1024.png # 无标尺标准母图
        └── <skin_key>_shop_card_512x512.png   # 上传为 SE 自定义图片的商店成品图
```

- `<ship_key>` 取值范围：基础舰 `ship_lv1`～`ship_lv7`，皮肤舰 `skin_01`～`skin_10`（与 [migrated_manifest.lua](../common/assets/migrated_manifest.lua)、[game-spec.md](game-spec.md) 及 [monetization.md](monetization.md) 完全对齐）。
- `<skin_key>` 取值范围：`skin_01`～`skin_10`。
- 上传为 SE 自定义图片后，须将实际返回的 `custom://<id>` 登记回资产清单，并将 [official_catalog.lua](../common/assets/official_catalog.lua) 中对应皮肤项的状态由缺口切换为已落地资产引用。

## 7. 验证记录

对照 [OfficialAsset.lua](../data/OfficialAsset.lua)、`.teamai/docs/eggy-se/assets/*.csv` 和 `editor-cli docs search --docset asset` 核查了 114 项需求。82 项已选配，32 项登记为缺口。[选配测试](../tests/unit/se_cannon100/official_catalog_test.lua)核对官方标识、类型与出处。场景物件、粒子尺寸和音效仍待对应玩法联调时逐项预览、实听。

保存重开后，用 `World:CaptureScreenshot` 为 17 艘船、3 种弹体和 3 套岛礁拍摄了 69 张带尺三视图。战舰Lv1 的水线近景中，船底低于方块下沿约 0.2 个编辑器长度单位。探路批人工审图通过后，已完成[样船与弹体 PC 试玩](assets-and-map.md#可驾驶战舰装配与-77-组外观规格)。

10 款皮肤在同一海面布景按右前上方机位单独拍摄。从 2560 × 1440 的编辑态画面中截取等效视场角 42° 的 1024 × 1024 区域，避开编辑器叠加层，生成 512 × 512 商店图。本地 `tmp/asset-previews/index.html` 汇总 69 张三视图、10 张母图和 10 张商店图。每款的相机位置、注视点、裁切区域及图片摘要见 `tmp/spec13-batches/<批次工单号>/<skin_key>/final_shop.photos.json`。

32 项缺口中，10 项已有本地皮肤预览图，仍待上传并登记平台返回的图片 URI。其余 22 项为待补图标。
