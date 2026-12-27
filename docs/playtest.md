# SE 试玩与实机验收

在仓库根用 PowerShell 7 执行。`$CLI` 指 `editor-cli`。先用 `editor-instances list` 确认本图的精确地图名、进程 ID 或 HTTP 端口。试玩前用 `code diff --workspace <宿主目录>` 核对在线版本。探针由 CLI 临时注入，运行时模块来自地图。

```powershell
pwsh -File tools/e2e/m0_smoke.ps1 -EditorInstance 百人海战大乱斗
pwsh -File tools/e2e/m0_smoke.ps1 -EditorInstance 百人海战大乱斗 -Assets -OutDir tmp/m0-assets
pwsh -File tools/e2e/m0_smoke.ps1 -EditorInstance 百人海战大乱斗 -Voyage -OutDir tmp/m0-voyage
```

- **默认冒烟**核对双端首包、航次、战舰 Lv1 子件、商店关键控件、截图帧和会话错误。目视检查同目录的 `m0_smoke.png`，确认文字可读、比例正确、船体与角色在画面中。脚本自启的试玩会在退出时停止，`-KeepPlaying` 可保留现场。复用已有试玩时由发起者结束。
- **`-Assets`** 逐项加载清单。船体核对普通和十杀尺寸下的四向运动、镜像、挂点、装饰碰撞和回收。弹体核对网格、转向和碰撞开关。岛礁核对旋转后子件、碰撞数量、横向树干射线和穿冠射线。每项独立注入并回收临时实例。`runtime` 记录本轮实测，`gaps` 来自清单。
- **证据汇总**默认扫描 `tmp/asset-previews`，可用 `-PreviewDir` 指定目录。按[命名规范](asset-official-selection.md#65-文件命名与存放路径约定)核对 PNG 文件头和宽高。可用 `-ReopenDir` 指向对应批次的历史回执目录，其中 `sessions.json` 记录不同的 `oldPid`、`newPid` 及 `cleanBefore`、`cleanAfter`，`saved.json` 和 `reopened.json` 的 `prefabs` 按 URI 映射名称。缺少回执时 `reopen` 标为 `pending`。图像或重开证据缺失时 `assets.evidence_complete` 为假。美术验收按[资产流程](assets-and-map.md#混合搬迁流水线与保底重组)审图。
- **`-Voyage`** 使用正常键盘输入，要求单人单船、位于东港泊位的新航次。从西北门出港，沿岛西侧抵达北检查点，依次经过东、南、西，再回北岸。完成绕岛会按正常记账链路增加测试进度。重复完整试航需重开试玩。

## M1 一岛一港复跑

### 布景与回退

指定当前绑定的 SE 草稿进程 `$target`，确认空闲编辑态。已有样板可直接执行 `Check`。首次布景选新的回执目录，复跑和回退沿用首次目录。脚本按父级、名称与类型重新查找对象。保存、重开均由操作者单独执行。见[实测差集和尺寸](assets-and-map.md#m1-一岛一港编辑态回执)。

```powershell
$sceneDir = "tmp/m1-scene"
pwsh -NoProfile -File tools/e2e/m1_scene.ps1 -EditorInstance $target -Action Check -OutDir $sceneDir
```

1. **首次布景** 在已保存的 M0 原场景执行 `Apply`。脚本确认东港和岛下 AG5 均不存在，再将原图全量清单、位姿和地图编号写入 `before.json`。新增子树后先写 `created.json`，再按每个子件相对树底的标定位姿布景。留存 `Apply.json`，核对 `rootDiff` 仅增加 `Folder|harbor_east`、`prefabDiff` 为空。
2. **幂等与回退** 植树中断可在原目录重跑 `Apply`。脚本先核对新增子树的层级、名称和类型，再对齐每件的坐标、旋转和缩放。重复布景与上次成功回执有差异时写入 `Apply-mismatch.json`。回退时指定原目录执行 `Rollback`，脚本复查原图基线、创建记录和成功布景的子树全量清单，删除本批 `harbor_east` 与 `海岛2/AG5`，恢复原岛、树干、水面和出生点。核对 `Rollback.json` 和原图全量清单后再保存。
3. **保存重开** 布景核对通过后，对已确认的目标执行 `map save`、`map dirty`，记录 `dirty=false` 后执行 `map reopen`。旧进程退出且重开失败时，按[草稿重开流程](assets-and-map.md#混合搬迁流水线与保底重组)从已登录启动器重试。核对新进程、绑定、SE、空闲状态和代码差异，更新 `$target` 再执行 `Check`。同目录有 `Apply.json` 时，`Check.json` 的 `applyDiff` 逐项统计 `roots`、`prefabs`、`poses`、`checks` 和 `objects` 差集，五项应为 0，且 `dirty=false`。

历史 `Apply.json` 缺少 `objects` 时，脚本读取同目录保存前的 `built-*.txt` 分页。仅有旧四项时，`Check` 标记 `objectsCompared=false`。历史布景复跑与回退还需要原图 `original.json` 的 `objects` 或 `original.txt`，用于确认新增子树归属。

### 游戏态射线、门线和绕岛

在已核对部署的本图正常入口启动 PC 试玩，确认 `playing`、双端就绪。以下命令使用同一进程。服务端探针只查询场景，回执含 `session` 与 `run`，采集时与当前会话双端日志对齐。

```powershell
& $CLI --editor-instance $target --json --timeout 60 exec --platform server --file tools/e2e/m1_scene_probe.lua --exec-timeout 55
pwsh -NoProfile -File tools/e2e/m0_smoke.ps1 -EditorInstance $target -Voyage -OutDir tmp/m1-voyage
```

- [服务端探针](../tools/e2e/m1_scene_probe.lua)按固定炮口投影，以最多 0.25 米的水平步长分段检查基准炮弹道。确认 `sync_eval` 成功、结果完整，`M1_SCENE` 含 `shot1=clear`、`shot2=clear`、`shot3=06_椰子树76_树干_…`、`crowns=8` 和 `ok=true`。北岸和西礁应命中，四门各扫中线与两条偏移一个船体半径的船道，回执应含 `gates=4 lanes=3 radius=2.5`。
- [绕岛冒烟](../tools/e2e/m0_voyage.ps1)读取[出港折点与四检查点](../common/m0/route_config.lua)。`summary.json` 中 `voyage.samples` 记录入场与航次、双端船位、角色甲板误差和客户端右舷中炮与前炮误差（均小于 0.005 米）。出港段 `passed=0`，四点依次为 1 至 4。回北侧后按球扫测得的船心行程冲岸，停船余量应在 −0.02 至 0.4 米之间。返回北检查点后，记账编号 `op` 应与本次完成时相同，双端进度均为 `initial_progress + 1`。目视复核 `m0_smoke.png`、`voyage_checkpoint_0.png` 和 `voyage_shore.png`。
- **正式重进** 由发起者停止试玩并等到空闲。用同一隔离身份执行 `pwsh -NoProfile -File tools/e2e/m0_smoke.ps1 -EditorInstance $target -OutDir tmp/m1-reentry`。核对新会话和新入场、出船编号，以及服务端玩家的 `progress` 与客户端 `snapProgress` 均等于上次绕岛后的进度。

### 双端同步

单人 PC 试玩正常出船并完成首次区域订阅后，停在东港内，执行 `pwsh -NoProfile -File tools/e2e/m1_sync.ps1 -EditorInstance $target`。探针先核对绑定的项目编号和在线代码，随后在同一试玩会话检查两端的协议、构建标记、监听次数、操作回执和区域补发。查看 `tmp/m1-sync` 内本轮 JSON 的 `preflight.projectID`、`preflight.codeDiff`、`samples` 与 `passed`。应收到一次 `in_harbor` 拒绝，模拟漏发的区域请求应按原编号补发一次。

### 双船实弹复跑

从空闲编辑态启动单人 PC 试玩。先在港内检查同步，再从东港西侧泊位穿西北门。每次松键后等船停稳。下列按键时长单位为毫秒。

```powershell
pwsh -NoProfile -File tools/e2e/m0_smoke.ps1 -EditorInstance $target -KeepPlaying -OutDir tmp/m1-combat
pwsh -NoProfile -File tools/e2e/m1_sync.ps1 -EditorInstance $target -OutDir tmp/m1-combat/sync
$pc = @('--editor-instance', $target, '--json')
foreach ($step in 'W 665','D 1265','W 465','D 465','W 465','D 2070') {
	$key, $ms = $step.Split(' ')
	& $CLI @pc input key $key --hold-ms $ms
	Start-Sleep -Milliseconds 200
}
& $CLI @pc exec --platform server --file tools/e2e/voyage_probe.lua
& $CLI @pc exec --platform client --file tools/e2e/m1_weapon_probe.lua
```

核对船心距[第六个折点](../common/m0/route_config.lua) `(164.5, 39)` 小于 4 米，船头朝北。`W`、`S` 调整 X，`A`、`D` 调整 Z，最后按 `D`。按[手势探针](../tools/e2e/testspec_weapon_controls.md#pc-复跑示例)的 `cannon_px` 和 `torpedo_px` 替换下方点按坐标。示例画面为 1185×889。

[实弹探针](../tools/e2e/m1_combat_probe.lua)在船头前方 30.65 米放置一艘临时靶船。确认服务端返回 `target`，客户端收到两艘船的区域对象后，连续点两次火炮。等三发都结算后再点鱼雷。重复执行同一端的探针可回读结果。

```powershell
$probe = 'tools/e2e/m1_combat_probe.lua'
& $CLI @pc exec --platform server --file $probe
& $CLI @pc exec --platform client --file $probe
& $CLI @pc input touch 1009 718 --phase tap
& $CLI @pc input touch 1009 718 --phase tap
Start-Sleep -Seconds 2
& $CLI @pc exec --platform client --file $probe
& $CLI @pc exec --platform server --file $probe
& $CLI @pc input touch 875 741 --phase tap
Start-Sleep -Seconds 2
& $CLI @pc exec --platform client --file $probe
& $CLI @pc exec --platform server --file $probe
```

按齐射号和弹序核对命中。双端应先读到靶船生命 420，再读到 320。结束或中断时执行下列命令，断开临时监听并移除靶船。

```powershell
$session = & $CLI @pc status | ConvertFrom-Json
foreach ($side in 'client','server') {
	& $CLI @pc exec --platform $side "local p = require('${side}.main').combatProbe return p and p.stop()"
}
& $CLI @pc exec --platform client "local p = require('client.main').weaponProbe return p and p.stop()"
& $CLI @pc play stop --wait-idle
& $CLI @pc log trace --play-session $session.play_session --log-path $session.log_file
```

## M1 双船交火、主档和 M2 成长复跑

从已绑定的空闲 SE 编辑器启动。使用单人 PC，默认霰弹，满血停在东港。脚本用正式按钮发射，临时启动一名有独立泊位的 Studio 机器人。重跑时换一个空的回执目录。

```powershell
$target = "百人海战大乱斗"
pwsh -NoProfile -File tools/e2e/m0_smoke.ps1 -EditorInstance $target -Duel -Growth -Hulls -OutDir tmp/m1-m2
```

三个开关可以单独运行。`-Voyage` 和 `-Duel` 都从新航次出发，分局执行。检查 `summary.json` 的 `preflight`、`phase`、`all_passed` 和 `exitCheck`。脚本自行启停时，退出记录应为 `FRESH_COMPLETE`、零错误、零警告、`dirty=false`，三类代码差异均为 0。

| 开关 | 复核位置 | 通过条件 |
| --- | --- | --- |
| [双船交火](../tools/e2e/m1_duel.ps1) `-Duel` | `duel.drag`、`duel.samples`、`duel.damageView`、`duel.cleared` 和同目录截图 | 同一次拖瞄中 `leftFrames` 与 `rightFrames` 均大于 0，舷侧文字和落点同步。港内禁攻、取消、门线拦截、还击、同号重放和冲刺通过。双方霰弹各中两发，鱼雷再扣 100。清场后只余玩家一船。 |
| [主档与成长](../tools/e2e/m1_growth.ps1) `-Growth` | `growth.M1_PROFILE_PROBE`、`growth.M2_GROWTH`、`growth.preview` | 每轮使用独立 DataStore 测试键。先迁移 M0 旧档，再从另一个新档运行 M1 账本、M2 选卡买帆、降阶、重进和重学。 |
| [舰体外观](../tools/e2e/m2_hulls.ps1) `-Hulls` | `hulls.results`、`hulls.pending`、`hulls.crossChecks` | 7 阶各测基础舰、前进梅丽号、飞翔的荷兰人号和努力号。普通尺寸走选卡升阶，十杀尺寸按体积倍率 1.5 构造，走阵亡降阶。共 56 个状态，逐例校验预设、四向跟随、炮雷发数及解绑。 |

### M1-A7、A8、B1 与 M2 隔离档实测

协议 4。本机回执根目录为 `tmp/swarm-ed764a6/`。构建 `m1-a7-b1-r14` 的 PC 会话 `67d4319` 通过三个开关，见 `combined-r14/`。构建 `m1-a7-b1-r15` 的会话 `0212008` 复验双船、旧档商店快照与成长，见 `duel-growth-r17/`。两局 `all_passed=true`，退出日志完整，错误、警告与三类代码差异均为 0，地图 `dirty=false`。

- **分泊与拖瞄**　会话 `0212008` 中两艘船在东港相距 12 米。玩家出港后边拖瞄边转向，航行 4.002 米。左舷 17 帧、右舷 319 帧的可见标记与落点水平偏差小于 0.002 米。门线挡下鱼雷后，玩家返回试射点。脚本核对停船朝向，必要时短按 `D` 向北纠偏。机器人驶至玩家前方 30.6546 米。见[拖瞄落点](m1-playtest/duel-aiming.png)。
- **双船交火**　玩家和机器人各发三炮，对方生命均为 500 → 460 → 420。还击重放沿用原齐射号。玩家再发鱼雷，机器人生命降到 320。七发弹体均有屏内网格采样，五次扣血各显示一次。全局共生成和移除 13 发弹体，清场后附近血条、飘字与特效均为 0。见[三炮齐射](m1-playtest/duel-salvo.png)、[装填提示与分列伤害](m1-playtest/duel-reload.png)、[回收后画面](m1-playtest/duel-cleanup.png)。
- **迟到补现**　客户端探针构造已飞行 0.5 秒的齐射，仅第 2、3 发从 40% 进度出现。炮口火光、重复飘字和旧回执新增弹体均为 0。三处试射点由服务端场景探针另验，两处畅通，一处命中树干，八处树冠可穿过。
- **界面资源**　火炮、鱼雷用 `icon_accessory_14` 和 `icon_accessory_20`，落点用 `icon_goods_auto_aim`。炮口、爆炸、水花、鱼雷尾迹、船尾航迹与护盾分别使用官方特效 2273、1288、2638、500、2246、3290。见[官方资源目录](../common/assets/official_catalog.lua)。
- **旧档迁移**　主档格式 1 → 2。释放租约、重建存储句柄后，进度 7、钻石 275、永久自瞄、关闭偏好、两份钻石商品记录和未知字段均保留。两轮领奖、重复投递、买弹和装配后读回 500 万贝里、50 经验、实心弹。服务端用隔离档生成商店快照，回执为 `M1_PROFILE_SHOP valid=true autoAim=1 packs=2 diamond=275`。实际商品交付另验。
- **隔离交接**　`source=m1_ledger rewards=simulated`。按宝箱第 2 行、买实心弹和两次击沉逐笔入账，余额依次为 300、200、260、320 万贝里。学完 10、19 后为 2 级、0/150 经验。M2 连读两次再重放旧奖励，修订号均为 10。海上争宝、击沉和复活由探针提供事件或直接调用规则，正式主线及换边交接见[准出条件](roadmap.md#双人争宝与反杀验收)。
- **重进建船**　两笔 25% 宝箱经验使本级经验依次为 37.5、75，累计 175。升 3 级选 27 后花 300 万贝里买前桅横帆，余额 20。重放购买仍为修订号 15。降阶和重学后各从读回的隔离档建船，按 0.1 秒位移测得航速分别为 10 和 13，单舷发数分别为 3 和 4，每发伤害 80，装填 5 秒。恢复后的 2 阶船生命上限 700，与客户端预览一致。
- **外观与回收**　单舷炮数依次为 3、4、8、10、10、12、18，单轮雷数为 1、1、1、1、2、2、2。21 次同外观换船、21 次阵亡、14 次实体销毁均已解绑。四向枢轴误差按六位小数记录均为 0，临时船体残留数为 0。此项检查客户端预设和弹道采样，十杀触发与放大后的服务端碰撞另验。

## M1-A5、A6 实弹与航行实测

基线 `28b776f` 的 PC 会话 `96fa4c8` 已驶出西北门。正常入口的火炮和鱼雷均返回 `hook=nil accepted=false reason=weapon_unhandled`。修复版使用协议 3。以下目录均相对于本机回执根目录 `tmp/m1-combat-28b776f-01a2b51c/`。

### m1-a6-r3 复跑

PC 会话 `11fc54e`，运行回执在 `r3/`。退出时 `closed-trace.json` 为 `FRESH_COMPLETE`，错误与警告均为 0。地图回到空闲编辑态，`dirty=false`，三类代码差异均为 0。

- **分泊与出港**　`dual-berths.json` 记录两船出生点为 `(181.5, 0)` 和 `(193.5, 0)`，相距 12 米。移除分泊测试船后，港内同步 `c08e832e` 通过。玩家经西北门驶至 `(164.493, 38.997)`，再放置靶船。
- **正式按钮**　对照 `gesture-check.json`、`receipts.json` 和 `result-client.json`、`result-server.json`。三次点按各提交一次。`op:2` 发射三炮，前两发使靶船生命 500 → 460 → 420，第三发无受击目标。火炮装填 6 秒，`op:3` 返回 `cooldown`。`op:4` 单管鱼雷使生命降至 320，半径 2.5 米，装填 10 秒。
- **反击与近射**　探针让靶船按同号请求开炮两次，仅产生一轮齐射，玩家本人快照和区域对象均为 420。将靶船移到正前方 11 米，`near.png` 中可见粉色简化 `WorldUnit`。火炮从 `(1009, 718)` 按下，在 `(1048, 718)` 松手，射程比例 0.4219。两次近射之间在取消区松手一次，操作号仍为 `op:5`。靶船生命 320 → 200 → 80，鱼雷将其击沉。`death-server.json` 记录船体与控制器已回收。撤探针后仅余玩家泊位，在途弹清空。
- **回港**　玩家原路返回东港，双端生命恢复到 500。正式点按火炮和鱼雷均返回 `in_harbor`。见 `port-heal.json`、`port-client.json` 和 `port-receipts.json`。
- **转向擦舷**　服务端探针用两船会话副本和实际场景扫掠回放[射程末端用例](../tests/unit/se_cannon100/m1_combat_test.lua)。最后 1/64 秒，靶船航向从 359° 转到 0°。`turn-endpoint.json` 记录横向偏移 1.70 米时鱼雷在终点相切，生命降至 400。偏移 1.71 米时鱼雷耗尽射程，生命仍为 500。

### m1-a6-r2 边界与绕岛回归

- **港内同步**　会话 `1122127` 的 `r2/sync/f55e905b212e4e199297393eb3290af2.json` 记录双端各监听一次。`op:1` 返回 `in_harbor`，同号补发的 `req:3` 各收一次，本人版本 3 → 4。出港后正式点按复现两发命中、一发落空，鱼雷命中后双端靶船生命均为 320。
- **航行与步进**　`r2/phase-trace.json` 记录同一步先移动，物理步后回读船位、判绕岛、结算旧弹、受理新开火，最后心跳发包。绕岛和船体读数一致。四门各出入一次，回读位姿差均为 0.00000 米，迎面会船中心距 4.999999 米。输入补发间隔 0.15 秒，超时停船阈值 0.5 秒。另在离线环境交换两船注册顺序，以 24 个航向、3 种横向偏移各跑 20 步。`ship-order.json` 记录 1,440 步的最大坐标差为 0，最小中心距 5 米。
- **探针布置的边界场景**　旧快照只传生命 485 和装填，生命上限沿用 500。船心压线时禁攻，生命恢复到 495。炮弹与鱼雷在门线终止，爆炸半径为 0。西南、东南试射的首发各直击一次临时宝箱，遮挡点先撞树干，宝箱留在场上。鱼雷触岛岸终止。见 `r2/gate-server-hits.json`、`chest-*-server-hits.json`、`island-server-hits.json`。
- **阵亡与离场**　`r2/death-server-hits.json` 和 `death-state.json` 记录首次归零后船体已回收，已发射的弹仍能命中。`departure-release.json` 记录正式离场时余弹、船体和控制器一并回收。
- **绕岛与重进**　`voyage/` 会话 `731484e` 通过四个检查点，冲岸余量 0.080 米，进度 9 → 10。`reentry/` 会话 `d3c4844` 用同一账号取得新入场和新航次，双端读回 10。三局修复版的 `closed-trace.json` 均为 `FRESH_COMPLETE`，错误与警告均为 0。

## M1-A1～A4 整合实测

### 2026-12-26（UTC）绕岛与重进

在 `39bd96f` 用本图 SE 正常入口单人 PC 试玩，协议 3，构建 `m1-a4-r2`。两轮 `summary.json` 均为 `all_passed=true`，双端游戏错误计数和会话 `log trace` 错误数均为 0。六张原图来自 `screenshot game`。

| 会话与目录 | 客户端 run | 服务端 run |
|---|---|---|
| `052b879` · `voyage/` | `cli-4e0c1268-4a95-44f8-b4e1-14875f2bc520` | `srv-7f752b4b-6846-4ce6-86f0-5868ec19a639` |
| `e6a4060` · `reentry-final/` | `cli-4ef55ca6-9940-453f-9863-b4650304b312` | `srv-3c3cb3a9-3280-48d6-84fd-0b303f2a091a` |

在 `tmp/m1-a1-a4-1226/` 的对应目录查 `events_<会话>.txt` 和 `trace_<会话>.json`。`entry:1`、`voyage:1` 以当轮服务端 run 为前缀，`op`、`req` 以客户端 run 为前缀。复跑时给重进冒烟加 `-KeepPlaying`，沿用该会话检查同步和手势。

- **#24 场景**　`scene-final/Check.json` 核对了 503 个对象，五项差集均为 0，`dirty=false`。`scene_0.json` 前两条弹道畅通，第三条命中 `06_椰子树76_树干_3`。穿冠 8 处，北岸和西礁均命中，四门各三条船道球扫通过。
- **#24、#27 绕岛与重进**　[东港出船](m1-playtest/m0_smoke.png)后用 WASD 经西北门绕岛，北、东、南、西依次计入 1～4。20 次采样中，双端甲板、客户端右舷中炮和前炮的最大误差分别为 0.000008、0.000003、0.001001 米。[北岸停船](m1-playtest/voyage_shore.png)余量 0.080 米，返回北点仍为同一笔记账，双端进度 7 → 8。`compared.json` 确认同一隔离身份[正式重进](m1-playtest/reentry.png)后入场与出船编号更新，单船、商店就绪，双端读回 8。
- **#25、#27 齐射同步**　临时注入齐射，`interop_3.json` 只收到在途弹 1、3。按原发射时刻回放，0.5 秒时各行进 10 米，间距 1.094 米。`hits_3.json`、`hits_4.json` 记录直接结算和先查后结算，两轮各收一包命中，弹序均为 1、2、3，区域版本依次 4～7，齐射清空，探针已撤。离线用例覆盖[战舰属性](../tests/unit/se_cannon100/m1_ship_stats_test.lua)、[换装快照](../tests/unit/se_cannon100/m1_weapons_test.lua)和[弹道边界](../tests/unit/se_cannon100/m1_ballistics_test.lua)。
- **#26 操船与瞄准**　[按住](m1-playtest/held.png)、[拖动](m1-playtest/drag.png)、[取消](m1-playtest/cancel.png)均使用正式控件。W、S 分别叠加火炮、鱼雷拖动，两种释放顺序各提交一次。摇杆单独滑动。见[手势复跑、事件与探针补读](../tools/e2e/testspec_weapon_controls.md)。
- **#27 双端回执**　`sync/` 运行 `9df04a7caa9c4c2687527324134cbf08` 的三类代码差异均为 0。双端各监听一次，`op:1` 和模拟漏发后同号补发的 `req:3` 各收一次，本人版本 3 → 4，`pending=false`。`resub` 模拟断连并移除临时对象，点商店重试后同船代次 1 → 2，双端区域版本回到 1，旧对象消失。正常入口明确返回 `weapon_unhandled`，实弹与掉血归 #29。

### 2026-12-27（UTC）CUA 与双端复核

基线 `557464b`（`510f7e3`），修复版 `8cebccc`（`eb84b27`、重进 `e81c412`）。回执根目录为 `tmp/m1-a1-a4-1226/`，按 `cua-<会话>/start.json` 对齐双端运行编号。三局均已停止，同目录 `trace_<会话>-closed.json` 均为 `FRESH_COMPLETE`、`errorCount=0`。

- **#24 场景**　试玩前 `scene-cua-1227/Check.json` 与退出后 `scene-after-cua/Check.json` 的 503 个对象逐项相同，两次五类差集均为 0，`dirty=false`。修复版两局服务端 `scene-now.json` 均为 `ok=true`。前两条弹道畅通，第三条命中 `06_椰子树76_树干_3`。穿冠 8 处，北岸、西礁均命中，四门各三条船道通过半径 2.5 米的球扫。
- **#24、#27 绕岛与重进**　`cua-eb84b27/voyage/summary.json` 共 20 次采样。北、东、南、西依次计入 1～4，双端进度仅在西检查点由 8 升至 9。北岸停船余量 0.080 米，返回北点仍为同一笔记账。`cua-reentry/summary.json` 与同目录 `compared.json` 确认 `e81c412` 入场、出船编号均已更新，单船、商店就绪，双端读回 9。重进冒烟与 `sync/` 均记录 `8cebccc`，同局 `cua-e81c412/summary.json` 的 `d6bf26d` 仅有离线测试差异。
- **#26 操船与瞄准**　基线按住武器切到计算器，切回后旧松手误发。`eb84b27` 的火炮和鱼雷均在 `WindowFocusReleased` 时清空预览，旧松手无提交，CUA 首次重按各提交一次。`e81c412` 先松武器和先停移动均只提交一次。持续按 W 拖动火炮期间航行 43.999 米，截图显示[瞄准 32%](m1-playtest/sailing-aim.png)。真实触屏双指和同号重按后旧松手乱序待验。见[CUA 复跑与分局回执](../tools/e2e/testspec_weapon_controls.md#七cua-复跑与实测)。
- **#27 双端回执**　修复版两局 `sync/` 均通过，三类代码差异均为 0，协议 3，构建 `m1-a4-r2`。双端各监听一次，`op:1` 和漏发后同号补发的 `req:3` 各收一次，本人版本 3 → 4，`pending=false`。正常入口的有效武器意图在客户端和服务端均查到同号 `weapon_unhandled`，实弹与伤害归 #29。

## 长任务交接

默认检查点为 `tmp/m0-smoke/summary.json`。分批执行时为各批指定独立 `-OutDir`。每个资产与每个航行采样点完成后更新摘要。

1. 接手先核对 `updated_at`、`git_head`、`worktree_dirty` 与当前检出。检查 `map_id`、`editor_state`、`play_session` 和实时 `status --json`，确认宿主代码差异。
2. 按 `requested`、`phase`、`assets.pending`、`voyage.samples` 和 `error` 确认停点。切换了实例或航次时重新采集该轮证据。绕岛检查若在记账后失败，重试前先回读进度。
3. 清理临时目录前，将待上传的商店母图、成品图与验收回执一起归档。

`all_passed` 覆盖本轮请求的自动化检查，退出码 0 表示通过。保存与重开需要单独执行并提供回执。运行中断时查最后写入的阶段和错误。

## 试玩、截图与分辨率

- `play start` / `play restart` 成功只确认启动请求已提交。轮询 `$CLI status --json` 至 `in_game_runtime=true` 且 `editor_state=playing`，再等约 3 秒让 Lua `space` 就绪。加载期间 `in_game_runtime` 可能已为真，此时 `exec` 会报 `game VM not ready`。
- `play stop` 成功后必须轮询到 `edit_mode=true`、`in_game_runtime=false`、`editor_state=idle`，再执行下一次编辑或启动。`play_session` 可能保留最近一次试玩会话 ID，不能用它是否为空判断当前是否在试玩。
- 预览分辨率只能在编辑模式切换，启动试玩后无法更改。多分辨率验收按「编辑模式切分辨率 → `play start` → `screenshot game` → `play stop` 回编辑模式」循环。
- `screenshot game` 要求编辑器窗口在前台且非最小化，否则触发 `FRAME_NEAR_BLACK`。

## 向量与颜色

- 传给引擎 API 与 EUI 节点属性的向量和颜色使用 `Vector2.New` / `Vector3.New` / `Color.New`；纯 Lua 离线配置表可保留 `{ r, g, b, a }` 并在边界适配器统一转换。

## EUI

- 销毁 `EUISceneNode`：先设子 label 与 root `Visible = false`，再 `RemoveFromParent()` 并显式调用 `Destroy()`。只调 `RemoveFromParent() + Release()` 会让 3D 头顶文本永久残留浮空，不随玩家阵亡消失。
- `EggyUnit:SetScale` 必须传 `Vector3.New(s, s, s)`，不要传三个数字，否则运行时报 `attempt to index a number value (local 'scale')`，体型缩放失效。
