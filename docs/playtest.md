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

## #137/#144 VFX 对象池、父跟随与纯火球阶段实测（部分完成，2026-12-31）

本节记录 `integration/vfx-137`（含 #141、#142、#143 及 #144 部分验收修复）在绑定草稿《百人海战大乱斗》（SE Studio PC，编辑器/CLI 0.24.2）上的阶段性实机核对。实机在隔离 Snapshot 测试域 stage 中运行，使用服务端真实发射与结算链路，未伪造客户端命中参数；测试应用户要求提前停止，未完成的验收项见本节末尾，`#144` 保持开启。

### 已实测通过

- **EffectUnit 属性契约与修复验证**：实机确认 `EffectUnit.Rotation` 与 `PivotLocalRotation` 必须赋 `Quaternion`（旧实现 `CFrame.Angles` 导致属性写入报错并令客户端命中特效静默失败），颜色字段应为 `DiffuseColor`（类型 `Color`，与 `EnableColor` 配合）。改为 `Quaternion.FromEulerAngles`（参数单位弧度，已与 `EggyAPI.lua` 核对）与 `Color.New` 后，客户端命中特效恢复播放。`tools/e2e/m2_load_client.lua` 同步在 `M2_VIEW` 回执中补充 `peakActive`、`loopReused`、`loopCreated`、`loopReuseRate`、`p0HardDropped` 与 `statuses` 字段（`cleaned` 保持原有清场语义不变）。
- **D4-A 纯火球初步缩放与四类弹药自然命中**：`official://effect/1405` 非霰弹曲线定为 `clamp(0.58 + 0.14 * sqrt(radius), 0.60, 0.95) * distFactor`，`grape` 固定 `0.28 * distFactor`。固定机位下实心弹、爆破弹、鱼雷、霰弹均由服务端真实发射并命中靶船（飞行约 `1002–1035ms`，服务端 `surface="ship"`，靶船 HP 分别结算至 `260 / 290 / 400 / 380`），截图中无 `1288` 漫画字涂鸦，船体与头顶血条清晰可见。原始回执在本机忽略目录 `tmp/issue144/receipts/d4a_*_peak.json`，截图在 `tmp/issue144/shots/d4a_*_peak.png`。
- **漂流瓶盾自然链路**：靶船持有漂流瓶盾时本船实弹直击，服务端回报 `surface="shield"` 与 `shieldedVoyageId`、不填 `targetVoyageId/hp/deathId`（靶船 HP 保持 `500`），客户端 `shieldRipples` 计数增（回执累计 `12`）、`waterSplashes` 为 `0`、常驻水环 `official://effect/2728` 保持挂载。回执 `tmp/issue144/receipts/b_bottle_shield.json`，截图 `tmp/issue144/shots/b_bottle_shield.png`。

### 未完成的实机边界（#144 继续跟踪）

- D4-A 截图回执只记录 `play test` 步骤耗时，未记录截图引擎帧相对服务端命中的精确毫秒偏移，故严格的“命中后 `250~300ms` 峰值帧”时间标定与量化 `>=60%` 可见比例冷眼审图尚未闭环。
- 复活盾独立对比、港门/地形/宝箱/海面/边界五类非船表面实弹核对、燃烧/链弹/损管全周期、无畏撞击、大风暴仅本船暴雨、升级/购买音效去抖、十杀高速急转弯换肤（`skin_01/07/10`）均未完成本轮实机回执。
- `32 / 64 / 100` 满阶舰自瞄压测实机回执（最高活跃 `<= 96`、循环池复用率 `>= 90%`、P0 硬丢弃 `= 0`、清场后活跃/闲置/在途弹体/待销毁均为 `0`、日志零错误零警告）尚未执行。

## 地图百人规则配置修正与重开回读（#134）

2026-12-31 在 SE Studio PC 的绑定草稿《百人海战大乱斗》完成出生点容量修正、保存重开落盘核验与单实例正常入口启动核验。修改前解码编辑器落盘数据，`campspawn.max_player_count=2`，同阵营两处 `SpawnLocationUnit` 的 `capacity` 均为 `1`，`desc.min_play_num_new=1`；原始落盘备份见忽略目录 `tmp/issue134/campspawn.mm`、`tmp/issue134/desc.mm`，前后数值摘要见 `tmp/issue134/before-after.json`。

| 核验项 | 实测结果 | 原始回执 |
| --- | --- | --- |
| 编辑器内调整与重开回读 | 用 `editor-cli editor-unit set-property` 将两处 `SpawnLocationUnit.Capacity` 均设为 `50`，保存重开后逐项回读均为 `50`。 | `tmp/issue134/spawn-1-capacity.json`、`tmp/issue134/spawn-2-capacity.json`、`tmp/issue134/sea-spawn-capacity.png` |
| 保存 | 经编辑器保存按钮写入绑定草稿，保存进度条完成后标签页不带未保存星号；随后 `map reopen` 成功重开同一地图。 | `tmp/issue134/sea-editor-after-save.png`、`tmp/issue134/reopen-receipt.json` |
| 重开后落盘回读 | 解码重开后的 `campspawn.mm`：`max_player_count=100`，两处出生点 `capacity` 均为 `50`，位置分别为 `(181.5, 0, 0)`、`(193.5, 0, 0)`，预设均为 `official://preset/1`；`desc.mm` 的 `min_play_num_new=1` 保持不变。 | `tmp/issue134/saved-readback.json` |
| 重开后运行时启动日志 | 正常入口 `play start --wait-ready` 会话 `4ce75bb`，`ready=true`、`ready_runtime=client`；服务端日志 `12:27:45.812` 输出 `spawn_points=2 total_capacity=100`。`play stop --wait-idle` 返回 `idle=true`，`log trace` 为 `FRESH_COMPLETE`、`errorCount=0`、`warningCount=0`，退场后 `map dirty` 为 `dirty=false`。 | `tmp/issue134/play-start.json`、`tmp/issue134/runtime-spawn-log.json`、`tmp/issue134/play-stop.json`、`tmp/issue134/log-trace.json`、`tmp/issue134/post-stop-dirty.json` |

现场只改动了出生点容量并保存，`max_player_count` 即由 `2` 更新为 `100`，与两处容量合计一致；本次保存重开未单独修改其他规则字段。

**执行路径与截图边界。** 工单原设想由人工在「规则设置 -> 玩法规则」修改人数；本轮现场查看规则页签后未定位到独立的最大玩家数字段，实际通过受支持的 `editor-unit` 出生点 `Capacity` 属性完成调整，保存后 `max_player_count` 随容量合计更新。现有两张 PNG 只记录保存后编辑器状态与两处出生点选中态，不显示容量数值，也没有可视的属性面板或规则面板配置截图；数值证据为上述 `editor-cli` 回读 JSON 与落盘解码结果，配置界面的可视截图仍待补拍。

**未验范围。** 本轮未执行工单要求的 **2 名真实客户端、约 5 分钟定向联机剧本**。同房独立泊位与出船、互见船体/弹道/血条/名牌、互击沉后的五榜与广播一致、迟入或断线重连恢复、离房席位与主档租约释放均未获得双真人实测证据。会话 `4ce75bb` 只用于验证重开后的单实例正常入口与出生点启动日志，本地机器人、单人启动或离线规则测试均不计作真人联机验收；#134 的这些验收项仍待人工在双真实客户端补验。


## M4-C1 百船 600 秒持续交火实机（#86）

2026-12-31，SE Studio PC，编辑器/CLI 0.24.1（实例 `19857`、PID `19500`），绑定草稿《百人海战大乱斗》（地图 id `6b2a3110ee61587710523611`）。设备 Windows NT 10.0.26220.0、12 个逻辑处理器、34,247,663,616 字节内存。1 个实连 PC 观察端 + 100 名本地机器人 + 10 名候补，全部满阶，使用独立 Snapshot 隔离域 `m1_contest_loadm414ca3a3dda4b`；恢复提示为本地隔离快照，不代表真实 DataStore 跨次读回。

本轮在 `feat/m4-86-final` 执行。`summary.json` 如实记录 `git_head=879ac72`、`worktree_dirty=true`：运行使用的是 `879ac72` 工作树加上 [m4_soak600.ps1](../tools/e2e/m4_soak600.ps1) 与 [m4_soak600_probe.lua](../tools/e2e/m4_soak600_probe.lua) 的第二阶段修复，该修复随后提交为 `8d0d9f7`（运行代码树与 `8d0d9f7` 一致）；港门放行与 100 船集结回归检查点为 `879ac72`（见 [m4_soak600_probe_test.lua](../tests/native/probes/m4_soak600_probe_test.lua)）。单次执行 `pwsh -NoProfile -File tools/e2e/m4_soak600.ps1 -Apply -EditorInstance 19857 -OutDir tmp/m4-soak600-20261231-attempt-03`，未拼接前轮 `attempt-01`、`attempt-02` 样本。原始回执在本机忽略目录 `tmp/m4-soak600-20261231-attempt-03/`，含 `summary.json`、`play.log`、`closed-trace.json`、`segments/` 与 7 张 PNG。

**兼容边界与候选说明。** 临时 stage 相对宿主的部署计划为 `0 新增, 2 修改, 0 删除, 154 未变`：`server/main.lua` 写入隔离域、满阶初始化和 `TEST_GATE_MODE="test"`（摘要 `host_compat.test_gate_shim=true`，不含 Join 分支的拦人等待逻辑）；`server/host/boot_context.lua` 移除 `runService.IsStudio` 与 `world.GetServerTime` 两处 `type(...) == "function"` 守卫。摘要中 `host_type_guard_shim=false` 是标志位漏记（脚本只对另一处已不存在的守卫置位），实际改动以 2 文件部署差异为准；`rawequal_shim=false`，HEAD 已带 #124 的 `same_host_reference`。`M4_DIAG` 回读 `spawnPoints=2 desc=188 nowSpawns=2 ctxWorld=true isStudio=true host=studio localBot=true gateReason=nil`。因此这是临时 stage 兼容后的实机证据，**不是未修改候选的启动证明**；冻结玩法与仓库源码未改，退出后宿主已恢复。

### 集结与 60 段窗口

服务端运行 `srv-1de27850-b42e-4652-ba05-3588a4aa77f1`，客户端运行 `cli-1b5dc0b3-50b3-43e7-8c31-3a8bf247ceba`，试玩会话 `3206199`，协议 6，构建 `m1-c3-r2`，观察端 `aV4hRPE8g+TBOOTX`。

- **集结**：`spawned=100`、`departed=100`、`enabled=100`；`formed8=2.787`、`formed32=29.124`、`formed64=68.062`、`formed100=122.546`、`formed=130.964` 秒，`aim_wait=0.000`，`capacity=111`（`router_bot_slots_111`），候补入场 `10/10`、`reserveBlocked=none`。日志 `M4_SOAK FORMED formed=129.568 out=100 lanes=100`、`AIM requested=1 wait=0.000`、`READY formed=130.964 aimEnabled=100` 与 `BEGIN attempt=1 windowStart=1798661495.828 roster=100 capacity=111` 在同一 tick 内完成。
- **窗口**：`attempt=1`，`elapsed=601.332` 秒，按 60×10 秒切段；`segmentsClosed=60`、`segmentsOk=60`、`missingFire=0`、`missingHit=0`、`inactiveBots=0`、`interruptions=0`、`state=completed_pass`、`allSegmentsFireHit=true`。阶段日志依次为 `island_melee`（120.045 秒，`MELEE_ROW marked=15 targetZ=72`）、`harbor_auto_repair_ignite`（300.035 秒）、`staggered_revive`（480.062 秒），`WINDOW state=completed_pass attempt=1 seconds=600.024 missingFire=0 missingHit=0 inactive=0`。
- **分段与总账**：60/60 段均有受理开火与舰对舰命中；分段 `acceptedFires` 40～652（合计 5,196）、`rejectedFires` 全 0、`shipToShipHits` 87～7,703（合计 43,519）。整窗 `result` 总账为 `fires=5202`、`firesRejected=0`、`cannon=46962`、`torpedo=5186`、`shipHits=43608`、`selfHits=0`、`nonRosterHits=776`；逐段取自 soak 评测的段界切分，与探针整窗累计在边界处相差 6 发与 89 次命中。
- **100 名机器人**：`roster=100`、`activeRoster=100`、`operatedBots=100`、`firedBots=100`，`roster_summary.operated_and_fired_once=100/100`；每人受理开火 26～82 次、舰对舰命中 218～648 次、击沉 0～10 次，`inactiveBots=0`。
- **交火与成长/阵亡对账**：`kills=448`、`maxStreak=9`、`godlike=0`；`respawns=435`、`redepartures=564`、`gateIn=636`、`gateOut=664`；`reviveReq=441`、`reviveRejected=0`；`repairs=263`、`repairReq=263`、`repairRejected=0`；`igniteHits=9529`、`igniteTicks=10201`；`purchaseReq=178`、`selectReq=98`、`ammoOwned=98`、`ammoSelected=98`；`bottles=4`、`chests=0`、`outside=0`。

### 耗时、内存与清理

服务端 `stepN=9418`、`stepP95=52.190` ms、`stepMax=203.171` ms；`battleN=9682`、`battleP95=71.876` ms、`battleMax=319.263` ms。按段统计 `stepP95` 21.67～108.41 ms（均值 57.18）、`battleP95` 53.22～169.88 ms（均值 77.48）；整窗 P95 均高于 30 fps 的 33.3 ms 单帧预算，本轮记录为压测观测值而非性能达标。编辑器进程私有内存由首段 2,845.8 MiB 升至末段 3,317.5 MiB（全程 2,845.8～3,318.6 MiB）。

客户端整轮（`client_cleanup` 的 `total`）时长 737.014 秒、30,565 样本、`avg_fps=42.463`、`low1_fps=5.694`、`max_frame_ms=500.000`、`over_50ms_count=775`、`render_samples=706`、`render_fps_avg=42.425`、`render_fps_min=1.906`、`lua_kib=190160.4`（查询时读数，`lua_start_kib=49722.2`）。逐段 `avg_fps` 11.35～48.51、`low1_fps` 2.18～17.11、`max_frame_ms` 63.21～500.00、每 10 秒 `over_50ms_count` 4～24、Lua 堆 157.2～323.8 MiB；各段 `client.missing_fields` 均为空。

7 张 PNG 均 `valid=true`、`reason_code=FRAME_VALID`（`summary.json` 记录 SHA-256），采样于服务端第 2、6、16、22、34、51、59 段（`elapsed` 15.9、56.3、150.7、210.7、336.2、505.3、589.2 秒），依次为 `01-phase1-far.png`、`02-phase1-gate.png`、`03-phase2-melee.png`、`04-phase2-tree.png`、`05-phase3-auto-repair-ignite.png`、`06-phase4-staggered-revive.png`、`07-final-near.png`。**相机预设未生效**：7 张的 `camera` 字段均为 `M4_CAM error=...PivotTo...nil`；目视抽查确认画面来自默认跟随相机（01～04 含阵亡「普通复活」面板，05～07 为港内休整/近岛船群），并非预设远景、港门、树干遮挡视角，因此这 7 张只证明有效实拍帧与界面可见，不能作为远景或遮挡复核通过。

`exitCheck` 为 `FRESH_COMPLETE`、错误 0、警告 0、`dirty=false`、`passed=true`、代码差异 `differs/only-on-map/only-local=0/0/0`；入口 `logs` 的双端错误与警告计数均为 0、`complete=true`、`truncated=false`（`closed-trace.json` 的单次窗口回查受 `max-bytes` 限制标记 `truncated=true`、`windowComplete=false`，其 `freshness=FRESH_COMPLETE`、`hasRunBegin/hasRunEnd=true`、`summary.errorCount=0`、`warningCount=0`）。服务端 `cleaned=true`：`ships=1`、`units=1`、`occupied=1`、`inFlight=0`、`botLeases=0`、`listeners=0`、`pending=0`、`pendingAcquires=0`、`unresolved=0`、`writing=0`。恢复回执 `editor_verified=true`、`code_diff_total=0`；退出后编辑器处于 `idle`（`edit_mode=true`、`in_game_runtime=false`、`ready=true`），`map dirty=false`，`deploy` dry-run 为 `0 新增, 0 修改, 0 删除, 156 未变`。

**本轮缺口。** `all_passed=true` 是入口对退出、日志、清场、60 段开火命中与 100 名机器人操船开火的通过标记，不替代 #86 全部验收项：`godlike=0`、`maxStreak=9` 未实测十杀；`chests=0` 未实测宝箱争抢；7 张截图因 `PivotTo` 缺失未摆到预设机位，完整海域近远景、树干遮挡与 32/100 船混战关键帧的视觉层复核仍缺证。补齐这些缺口需单独安排实机复核。

### 主场复测 `main-02`（`124c404`，2026-12-31 单次 600 秒）

以下为另一次独立单次运行，不覆盖上文 `attempt-03` 历史记录。2026-12-31 08:21–08:34（+08:00）在绑定 SE Studio 实例 `19857`（PID `19500`、编辑器/CLI 0.24.1）执行 `feat/m4-86-final` 主场，候选 `git_head=124c404f1980a6869a6bd1548c4d5bdb7ff2e615`、`worktree_dirty=false`；命令 `pwsh -NoProfile -File tools/e2e/m4_soak600.ps1 -Apply -TestGate -EditorInstance 19857 -OutDir tmp/m4-soak600-20261231-main-02`。1 个实连 PC 观察端 + 100 名本地机器人 + 10 名候补（满阶），隔离 Snapshot 域 `m1_contest_loadm4b1c1a30cb629`；恢复使用 `local_snapshot_fallback`，不代表真实 DataStore 跨次读回。原始回执保留在忽略目录 `tmp/m4-soak600-20261231-main-02/`（`summary.json`、`play.log`、`closed-trace.json`、7 张 PNG 与四阶段 `code-diff-*`/`code-push-dry-run-*`），未拼接其他会话。

**隔离与候选边界。** 部署计划为 `0 新增, 1 修改, 0 删除, 155 未变`，仅临时 stage 修改 `server/main.lua` 以启用隔离域、满阶初始化与 `TEST_GATE_MODE="test"`（`host_compat`: `test_gate_shim=true`、`isolation_scope_stage_only=true`、`scope=temporary_stage_main_only`、`boot_context_untouched=true`、`boot_context_shim=false`）；未使用 `boot_context` shim，冻结玩法、仓库脚本、正式档及候选源码未改。这是显式隔离测试开关下的候选实机证据，不等同于无修改候选的启动证明。

**集结、窗口与百人。** 服务端 `srv-5dc30c6c-8ac8-4d07-a4e6-1e7bcdeaa38b`，客户端 `cli-11d3624d-9552-4db2-9e05-bf8a510e39e1`，试玩会话 `bea5c4c`，观察端 `aV4hRPE8g+TBOOTX`。`spawned/departed/enabled=100/100/100`，`formed8/32/64/100=2.796/29.130/68.068/122.560` 秒、`formed=132.920` 秒、`aim_wait=0.000`、`capacity=111`、候补 `10/10`、`reserveBlocked=none`。`attempt=1`，`WINDOW ... seconds=600.147 missingFire=0 missingHit=0 inactive=0`，`result elapsed=602.269`、`segmentsClosed/segmentsOk=60/60`、`allSegmentsFireHit=true`、`state=completed_pass`、`interruptions=0`。60 段每段均有受理开火与舰对舰命中：分段 `acceptedFires=41～646`（合计 5,118）、`rejectedFires=0`、`shipToShipHits=168～7,541`（合计 44,186）；整窗总账 `fires=5125`、`firesRejected=0`、`cannon=46962`、`torpedo=5032`、`shipHits=44215`、`selfHits=0`、`nonRosterHits=544`（段界切分与整窗累计差 7 发/29 次命中）。`roster=activeRoster=operatedBots=firedBots=100`，`roster_summary.operated_and_fired_once=100/100`，每人受理开火 2～83 次、舰对舰命中 20～714 次、击沉 0～9 次，`inactiveBots=0`。阶段日志依次为 `island_melee`（120.026 秒，`MELEE_ROW marked=15 targetZ=72`）、`harbor_auto_repair_ignite`（300.137 秒）、`staggered_revive`（480.008 秒）。

**四阶段业务字段。** 本轮联调字段全部出现在 60 段与 `result`，各段 `missing_fields` 均为空：争箱 `chests=1`、`chestContest=1`、`chestAttempts=1`、`chestState=done`，`bottles=3`；树干 `treeBlocks=1`、`treeAttempts=1`、`treeState=done`、`treeObstacle=static_terrain`、`treeProgress=0.697`；港门 `gateBlocks=1`、`gateAttempts=1`、`gateState=done`、`gateObstacle=harbor_south_gate_1`、`gateProgress=0.505`，`gateIn=609`、`gateOut=632`；阵亡复活 `kills=448`、`respawns=439`、`redepartures=532`、`reviveReq=443`、`reviveRejected=0`、`reviveAccepted=443`、`reviveRespawned=439`、`reviveRedeparted=364`（分段累计 `reviveAccepted=442`，与整窗差 1 属段界切分）；维修 `repairs=repairReq=265`、`repairRejected=0`；点燃 `igniteHits=9818`、`igniteTicks=10987`；采购 `purchaseReq=117`、`selectReq=96`、`ammoOwned=ammoSelected=96`、`outside=0`。

**十杀失败（真实缺口，`all_passed=false`）。** 日志有 `DUEL select ace=soak_002 victim=soak_010 elapsed=0.204` 与 `DUEL start ... elapsed=0.433`，但整窗未见 `DUEL done`/十杀闭环；收尾 `result` 为 `maxStreak=5`、`godlike=0`、`godlikeGateIn/Center/Out=0/0/0`、`duelState=running`、`duelReason=running`、`duelAceStreak=0`、`duelAceKills=0`，分段累计的三个 `godlikeGate*` 也均为 0。对局双方在窗口内均出现 `bot_reentered`（`soak_002` 至 `cycle=2`，`soak_010` 至 `cycle=2～7`，最终均以 `reason=cleaned` 回收），目标对局未在 600 秒内闭环。`summary.gaps` 只有 4 条且均指向同一链路：未触发十杀（`godlike=0`，`maxStreak=5`）、十杀船未实测过门入港（`godlikeGateIn=0`）、未实测进入港心（`godlikeCenter=0`）、未实测过门出港（`godlikeGateOut=0`）。这不是新增字段缺失或统计未接通，真实缺口是十杀对局未能收口；其余入口校验（分段、百人、退出、日志、清场、恢复、相机、代码审阅）均未产生 gap。下一步应在新鲜上下文修复十杀对局闭环后重跑，不得放宽门禁或注入结果。

**性能与资源。** 服务端整窗 `stepN=9192`、`stepP95=53.555` ms、`stepMax=207.440` ms；`battleN=9458`、`battleP95=76.287` ms、`battleMax=284.145` ms。60 段 `stepP95=24.091～119.194` ms（均值 61.081）、`battleP95=52.255～207.497` ms（均值 83.678）。客户端整轮（`M4_VIEW label=total`）740.049 秒、29,797 样本，`avg_fps=41.295`、`low1_fps=5.481`、`max_frame_ms=500.000`、`over_50ms_count=728`、`render_fps_avg=41.263`；逐段 `avg_fps=23.852～48.233`（均值 40.105）、`low1_fps=2.000～19.872`、`max_frame_ms=50.322～500.000`、`over_50ms_count=1～27`、各段 `client.missing_fields` 为空。编辑器私有内存 3,295.0～3,667.4 MiB（首段 3,334.6、末段 3,667.4）。整窗 `step/battle P95` 高于 30 fps 的 33.3 ms 单帧预算，属于压测观测且不能标为性能达标；`summary.perf_gaps` 为空不改变这一余量不足的事实。

**截图与目视限制。** 7 张 PNG 均 `valid=true`、`reason_code=FRAME_VALID`，采样于 `elapsed=14.341/55.521/151.085/210.735/335.617/506.404/588.146` 秒，依次为 `01-phase1-far.png`、`02-phase1-gate.png`、`03-phase2-melee.png`、`04-phase2-tree.png`、`05-phase3-auto-repair-ignite.png`、`06-phase4-staggered-revive.png`、`07-final-near.png`。7 张 `camera` 均 `M4_CAM ok=1 action=set` 且 `pos_err=0.0000`、`look_dot=1.000000`，`anchors_ok=true`、`camera_restore.ok=true`，上轮 `PivotTo` 设置失败未再出现。目视核对：`01-phase1-far`、`02-phase1-gate`、`03-phase2-melee` 中央被阵亡「普通复活」面板遮挡，只能看到周围港池、岛屿或局部海面；`04-phase2-tree` 无遮挡，显示中央岛与粗大树干近景；`05-phase3-auto-repair-ignite`、`06-phase4-staggered-revive`、`07-final-near` 为 HUD「港内休整·禁攻」下的海面、岛屿或泊船画面，未清楚呈现自动维修/点燃、复活瞬态或近景交火。故相机落点成功只证明有效实拍帧；无遮挡全海域远景、港门/中岛混战遮挡、维修点燃与复活瞬态的目视验收仍不完整，不能以 7 张均有效代替目视通过。

**退场、恢复与宿主核验。** `closed-trace.json`：`freshness.status=FRESH_COMPLETE`、`hasRunBegin/hasRunEnd=true`、`windowComplete/runWindowComplete=true`、`truncated=false`、`truncatedOrRotated=false`、`errors=0`、`warnings=0`；`exitCheck` 同为 `FRESH_COMPLETE`、错误/警告 0、`dirty=false`、`passed=true`、`codeDiff=0/0/0`；入口 `logs.complete=true`、`truncated=false`、双端 error/warning 计数均 0。清场 `cleaned=true`：`ships/units/occupied=1/1/1`、`inFlight=0`、`botLeases=0`、`listeners=0`、`pending=pendingAcquires=unresolved=writing=0`，`remaining=0.000`、`outside=0`。恢复回执 `editor_verified=true`、`code_diff_total=0`、`code_diff={differs:0,only-on-map:0,only-local:0,total:0,unchanged:158}`、`push_dry_run_reviewed=true`、`saved_after_restore=false`。收口时再次核验实例 `19857`：`status` 为 `editor_state=idle`、`edit_mode=true`、`in_game_runtime=false`、`ready=true`（`save_state_available=false` 时其 `dirty=null`，保存态以 `map dirty` 为准）；`map dirty` 为 `dirty=false`、`is_saving=false`；`code diff` 三类差异 0、`unchanged=158`；`code push --dry-run --show-diff` 的 `created/updated/deleted` 均为 0。

**真假缺口归类。** 真缺口：① 十杀对局未闭环，这是脚本 `all_passed=false` 与 4 条 `gaps` 的唯一指向；② 截图目视内容仍不足以覆盖无遮挡远景、港门/中岛混战、维修点燃与复活瞬态；③ 整窗帧耗 P95 高于 33.3 ms 单帧预算，属于性能余量不足的观测。已核清/非缺口：`chestContest`、`treeBlocks`、`gateBlocks`、`godlikeGateIn/Out/Center`、`reviveAccepted/Respawned/Redeparted` 均在 60 段与 `result` 中记录且 `missing_fields` 全空；100 名机器人均操作并受理开火；`camera` 的 `PivotTo` 问题消失且相机恢复成功；退场日志完整未截断、0 错误/警告、清场与宿主恢复干净。限定仍是满阶隔离 Snapshot + 显式 `-TestGate` 临时 stage，不覆盖正式/持久档或真实 DataStore；本轮不得记为通过。

### 十杀过门定向补充 `targeted-10`（2026-12-31 单次定向，独立于 600 秒主场）

2026-12-31 15:40–15:46（+08:00）在绑定 SE Studio 实例 `19857`（PID `13368`、编辑器/CLI 0.24.1）执行 `feat/m4-86-final` 的十杀补充场景：`pwsh -NoProfile -File tools/e2e/m4_soak600.ps1 -Apply -TargetedSupplement -TestGate -EditorInstance 19857 -OutDir tmp/m4-soak600-20261231-targeted-10`。`summary.json` 记录 `git_head=b3792e8`、`worktree_dirty=true`：运行使用的是 `b3792e8` 工作树加上随后随 #86 合入的探针修复（`aimRetries` 初始化、清理前快照榜单与阶段完成后补采末两张截图）。隔离 Snapshot 域 `m1_contest_loadm4d2cc53b53100`，临时 stage 仅修改 `server/main.lua`（`0 新增, 1 修改, 0 删除, 155 未变`），`boot_context` 未改、无 shim；服务端 `srv-84e529c2-d7e0-4caf-9a26-c3b31ccd2a5c`、客户端 `cli-051c70f6-cf08-40a7-a03a-2288041c380e`、试玩会话 `e308c9c`。原始回执保留在忽略目录 `tmp/m4-soak600-20261231-targeted-10/`。

- **定向十杀与过门**：`spawned/departed=17/17`，`roster_summary.operated_and_fired_once=17/17`；`kills=15`、`maxStreak=10`、`godlike=1`，`godlikeGateIn/Center/Out=1/1/1`，`targetedStage=done`，`targetedElapsed=74.979` 秒（`targetedTenthElapsed=44.659`、`targetedDoneElapsed=66.124`、`targetedTransitElapsed=21.465` 秒）。榜单与广播对账：`targetedBoardAceKills=10`、`targetedAceBoardStreak=10`、`targetedStreakBroadcastMax=10`、`targetedGodlikeBroadcasts=1`、`targetedBoardGodlikeBroadcasts=1`，ace 称号 `超神`，船称号累计 `海贼王,赏金收割王,纵横四海,制霸七武海,超神`。港内禁攻：`targetedHarborFireSubmits=0`、`targetedHarborFiresAccepted=0`、`targetedHarborAimBlocks=366`。
- **截图与清理**：7 张 PNG 均 `valid=true`、`camera_ok=true`、`reason_code=FRAME_VALID`（`T01-soften-far` 至 `T07-godlike-done-sea`）；目视抽查 T06、T07 分别显示港口闸门近景与海域岛屿全景，T01–T05 为有效实机画面。`exitCheck` 为 `FRESH_COMPLETE`、0 错误、0 警告、`dirty=false`、`passed=true`、代码差异 `differs/only-on-map/only-local=0/0/0`；`logs` 双端 error/warning 均为 0、`complete=true`；清场 `cleaned=true`（`ships/units=1/1`、`inFlight=0`、`listeners=0`）。恢复 `editor_verified=true`、`code_diff_total=0`，结束编辑器回到 `idle`。

**限定与性能余量。** `all_passed_scope=targeted_godlike_supplement_only_not_600s_main_soak`：本轮只证明 17 船十杀、榜单/广播与过门，不替代 600 秒百船主场（主场证据见上文 `main-02`）。客户端整轮 `duration_s=224.585`、`sample_count=12003`、`avg_fps=53.833`、`low1_fps=9.958`、`max_frame_ms=500.000`、`over_50ms_count=92`、`render_samples=220`；低帧与长帧仍高于 30 fps 单帧预算，不记为性能达标。

### 32/100 船混战副场实拍（2026-12-31，独立于 600 秒主场）

同一绑定宿主实例 `19857` 上另做满阶 `autoaim` 副场，候选 `003614e`（`worktree_dirty=false`），使用独立 Snapshot 隔离域与显式隔离测试开关（`TEST_GATE_MODE=test`、`LOCAL_BOT_AUTO_MODE=off`，`server/host/boot_context.lua` 保持仓库原样），每局 1 名实连玩家加本地机器人，未改冻结玩法与正式档。驱动为 `tmp/m4-86-sub/run-m3-capture.ps1`（`-EditorInstance 19857 -Size 32,100 -RunDir tmp/m4-86-sub/evidence-m3 -Apply`；32 补拍 `-Size 32 -RunDir tmp/m4-86-sub/evidence-m3b -Apply`），原始回执留存忽略目录 `tmp/m4-86-sub/evidence-m3/` 与 `tmp/m4-86-sub/evidence-m3b/`；每局含 `summary.json`、`closed-trace.json`、`play.log` 及 `c3_formed.png`、`c3_volley.png`、`c3_impact.png`、`c3_midFight.png`、`c3_cleared.png`。32 船首轮 20 秒阈值时编队已散，补拍仅把 `midFight` 阈值提前到 2 秒；最终 32 船使用 `tmp/m4-86-sub/evidence-m3b/32-autoaim-lv7-Snapshot-9458a63440c2/`，100 船使用 `tmp/m4-86-sub/evidence-m3/100-autoaim-lv7-Snapshot-e2bf111a8b8f/`。

| 档位（最终局） | 运行编号 | 集结 / 齐射 | 观察窗与命中 | 客户端 / 服务端帧耗 |
| --- | --- | --- | --- | --- |
| 32 船（`m3b`） | 服务端 `srv-2f65902e-4b42-4d7d-b8e6-398a7686c8f5`，客户端 `cli-db388f0d-2edd-48a7-8bff-add0776747fd`，会话 `0a5dc0d`，隔离域 `m1_contest_load9458a63440c2` | `formed=65.323` 秒；首发炮/雷 `576/64`、在途 `640`、提交 `22.086` ms | 窗 `60.024` 秒，窗内实发 `7,728`，收尾累计命中 `6,366`（观察时点 `6,200`）；复活 `64`、再出港 `42` | 客户端 `sailing/volley/autoAim` FPS `47.091/39.429/48.580`，`low1=4.134`，最长帧 `3,232 ms`，`>50 ms` 38 帧；autoAim 窗口 P95 `step/battle=5.318/15.035 ms` |
| 100 船（`m3`） | 服务端 `srv-1c45023b-6b77-4a2a-af9c-f3af619dfd39`，客户端 `cli-b9019f07-77c7-442b-8c80-96ec73cd216f`，会话 `cc87c79`，隔离域 `m1_contest_loade2bf111a8b8f` | `formed=224.431` 秒；首发炮/雷 `1,800/200`、在途 `2,000`、提交 `67.520` ms | 窗 `60.182` 秒，窗内实发 `17,866`，收尾累计命中 `23,006`（观察时点 `22,567`）；复活 `260`、再出港 `4` | 客户端 `sailing/volley/autoAim` FPS `32.018/28.298/25.672`，`low1=0.778`，最长帧 `12,891.314 ms`，`>50 ms` 127 帧；autoAim 窗口 P95 `step/battle=65.166/194.025 ms` |

**副场目视与缺口。** 两局各 5 张截图均 `valid=true`、`reason_code=FRAME_VALID`、`attempts=1`；原始尺寸在同局不同阶段亦波动于 `936×702～1345×1009`，不能当作固定视口。32 船 `formed` 仅见局部编队，`volley`/`impact` 有弹体、伤害数字与爆炸，`midFight` 有近船交火和 `-720` 飘字但同屏仅少数船、两船带蓝色护盾特效（与 `vfx_shield` 表现一致，不按截图故障）；不足以证明全部 32 船在视野内。100 船 `formed`/`volley` 编队标签与血条重叠，`midFight` 可见近岛多船与 `-720/-1120` 飘字，但标签、伤害与特效密集且部分船被边缘裁切，视觉噪声明显；同样不能证明全部 100 船无遮挡同屏。100 船 `autoAim` 帧率、P95 `battle` 与最长帧显著高于 32 船（约 `25.7` FPS 对 `48.6` FPS；P95 `194.0 ms` 对 `15.0 ms`），但窗口包含截图/主线程停顿且未做逐帧剖面，不能唯一归因；32 船首轮 `tmp/m4-86-sub/evidence-m3/32-autoaim-lv7-Snapshot-abb8de76dba7/` 的 autoAim FPS 为 `46.047`，与补拍 `48.580` 的差异表明单次采样有波动。

两局 `all_passed=true`，`exitCheck` 均为 `FRESH_COMPLETE`、0 错误、0 警告、`dirty=false`、代码差异 `differs/only-on-map/only-local=0/0/0`；清场后仅剩玩家船，客户端 `cleaned=true` 且 `spawned=removed`（32：`1,072/1,072`；100：`4,414/4,414`），远程船/弹体/飘字/特效/血条/护盾均为 0。恢复后宿主回到 `idle`、地图未脏，`push --dry-run --show-diff` 审阅 `created/updated/deleted=0/0/0`。**限定：** 这是独立 `autoaim` 副场（Snapshot 隔离、显式测试开关、1 实连 + 本地机器人），不同于上文 600 秒主场；不覆盖 600 秒 soak、五类恢复、正式/持久档、固定机位全海域或 `1920×1080` 原始像素，不能替代 #86 全项验收。

## M3 五岛四港视觉层与动态信标实机回归（#126）

2026-12-30 在 SE Studio PC 对已保存并重开的绑定草稿（含 #124 服务端 `rawequal` 修复、#125 客户端宝箱光柱/漂流瓶水圈/大气雾兜底、#126 五岛四港独立静态视觉层与双桶静态优化）执行单次正常入口 PC 试玩回归，会话 `99ce69a`，代码同步核验 `differs/only-local/only-on-map=0/0/0`（`unchanged=158`），本机原始回执与 12 张 `1185×889` 实拍原图留存忽略目录 `tmp/visual-126/live/`，脱敏汇总见 [M3 场景回执的 `visualLayer`](m3-scene-receipt.json)。

| 验收项 | 运行态实测与截图目视核查 | 截图证据 |
| --- | --- | --- |
| #124 起服健康与 #125 大气雾持久化 | 服务端 `boot_context` 与 `server.main` 零 `rawequal` 抛错正常起服；编辑态 `Lighting/sea_atmospheric_fog`（`Density=6.0`, `Start=150.0`, `End=480.0`）经保存重开 **100% 持久化**，客户端 `sea_fog_fallback.ensure()` 启动直接命中 `status=reused`，`LightingService` 下保持唯一启用态 `Fog` 节点。 | `05_boundary_buoy_fog.png` |
| 四港 `CB_accent` 方位副色与港门/港岸 | 东（旭日琥珀金）、北（极光冰蓝）、南（珊瑚暖橙）、西（海松翠绿）四港灯柱顶环与侧向小旗方位色区分清晰；16 道门墙关闭阴影黑带消除；双层门顶细光带居中且灯柱与门墙零穿模；16 礁 `D2_scaled` 矮岸灯/木桩/箱桶低矮清爽、柔和浅滩过渡自然。 | `01_harbor_east.png`、`02_harbor_north.png`、`03_harbor_south.png`、`04_harbor_west.png` |
| 收瘦边界浮标、外海延伸与大气雾 | 东边界收瘦 `2.7 m × 1.5 m` 红白航海浮标（4 件拼装）比例贴合无漂浮拼缝；`Water-B` 降噪水面清爽；受 SE 引擎单轴 `Scale` 硬上限 `1000 m` 约束外扩至 `±500 m` 的纯视觉外海配合编辑态持久化大气雾平滑融入天际线，无海面硬切。 | `05_boundary_buoy_fog.png` |
| 中央岛 `17.5 m` `32°` 石拱四向剪影 | 南近景及东/北/西三向远望剪影均衡通透，5 块石拱衔接自然、两脚与树干无穿模，拱洞正中不遮宝箱与弹道视野。 | `07_center_arch_south_chest.png`、`08_center_arch_east.png`、`09_center_arch_north.png`、`10_center_arch_west.png` |
| 五岛 `LIGHT` 碎花草运行态隐藏 | 运行态逐件回读五岛 20 株指定碎花草 `ModelVisible=false` 达成 `20/20`；南近景实拍确认宝箱正南草坪干净无遮挡，8 棵树冠保持可见。 | `07_center_arch_south_chest.png` |
| #125 宝箱垂直光柱与漂流瓶单环水圈 | 进入中央岛 100 m 视野后挂出 `fx_宝箱光柱_*`（`official://mesh/54531`），经服务端 `pickups.claim_chest` + `remove_area_object` 击破后光柱与宝箱即时同步销毁；经真实服务端刷新循环重发新批次后光柱自动重亮。视野内漂流瓶挂出 `fx_漂流瓶水圈_*`（`official://mesh/59269`）贴水单环清晰可辨，移除漂流瓶后水圈同步销毁、零孤儿残留。 | `06_bottle_ring.png`、`07_center_arch_south_chest.png`、`11_chest_destroyed_no_beam.png`、`12_chest_respawned_beam.png` |

- **退场状态**：恢复跟随相机并执行 `play stop --wait-idle` 回到空闲编辑态（`idle=true`）；会话 `99ce69a` 的 `log trace` 为 `FRESH_COMPLETE`（`hasRunBegin=true`、`hasRunEnd=true`、`windowComplete=true`、`errorCount=0`、`warningCount=0`）；退场后 `map dirty` 为 `dirty=false`，`code diff` 三类差异 `0/0/0`（`unchanged=158`）。

## M3 静态化后正常入口 PC 试玩（#111）

2026-12-29 在 SE Studio PC 用绑定草稿的已保存场景启动正常入口，实测集成提交 `42e6692`，单人会话 `cc8716b`。运行时探针未依赖隔离档或隔离玩家会话。原始记录和实拍位于主仓忽略目录 `tmp/spec106/live/clean/`，脱敏数据见 [M3 场景回执的 `livePlaytest`](m3-scene-receipt.json)。首轮注入的诊断脚本曾因引用不存在的模块产生一条错误，本节实测均取自 `cc8716b`。

| 项目 | 同局实测 | 原始回执 |
| --- | --- | --- |
| 中央岛西侧落体 | 在 `(-22, 2, 0)` 与开阔海面 `(-80, 2, 0)` 放置同规格动态刚体。创建后 1,291 毫秒回读，两者均到 `Y=-17.933`，触碰记录为空，两个刚体已销毁。前测的 `Y≈1.478` 托停未复现。 | `drop-start.json`、`drop-read.json` |
| 五岛炮弧与四港鱼雷 | 以正式 `projectile_cast` 逐段扫掠 15 条炮弧，每岛甲、乙畅通，遮挡点均在进度 0.69431 返回 `static_terrain`，命中位置与树干遮挡位相符。四港外海各一枚鱼雷由正式 `projectile.trace` 判为地形拦截，南北接触时球心为 `Z=±224.008`，东西为 `X=±223.773`。 | `projectile-probe.json` |
| 穿冠采样 | 根据重开回读坐标，在五岛 40 株树的冠位用正式投射下扫，半径 0.1 米，`Y=15` 至 `Y=-5`。40 条均到达下方地形命中位置，命中球心 `Y=0.053～8.809`。3 条回读为树干，37 条返回 `static_terrain`。后者只用坐标和进度判定，无法逐条独立识别命中物。 | `crown-probe.json` |
| 客户端拖瞄 | 键盘出港后，用 `SimulateSwipe` 操作正式火炮控件。准星采样由海面 `Y=0` 过渡到岛缘 `Y=1.053/1.639/1.637`，左右舷分别记录 271、56 帧。松手提交一次 `drag` 火炮意图，三发生成、三发回收。实拍可见「左舷 14m」标记贴近岛缘。 | `hud-preview-samples.txt`、`weapon-after-drag.json`、`drag-aiming-rock-raw.png` |
| 出生点和初始朝向 | 启动读到 2 个出生点，各 50 席，总容量 100。玩家在北港以 315° 出船，正式 `register_bot` 临时出船 8 次覆盖四港及不同港内泊位，均为 315°，移除 8 艘后占用回到 1。两处旧出生点读回摆角均为 315°，异角解耦和旧单港兼容由离线规则测试覆盖。 | `startup-spawn-log.txt`、`spawn-heading-probe.json` |

以七阶十杀船的等效半径 `r=2.861786` 米，在 `Y=0` 沿 16 门法线双向扫掠。表中左右以门线 `a→b` 为正方向，船心偏移从门心量起。水线物理净宽用半径 0.05 米的小球探测并补回直径。双船所需扫球净宽为 12.647142 米，包含两岸各 0.5 米和船间 0.2 米余量。16 门的实测等效净宽均达到该要求，逐门数据见 `sweep16.json`。

| 四港门组 | 水线物理净宽（米） | 可通行船心偏移（米） | 船心跨度（米） | 等效扫球净宽（米） | 超出双船需求（米） |
| --- | ---: | ---: | ---: | ---: | ---: |
| `g1` / `g3` | 22.800 | 左 7.169 / 右 7.051 | 14.220 | 19.944 | 7.297 |
| `g2` / `g4` | 20.123～20.410 | 左 4.655 / 右 7.424 | 12.079 | 17.803 | 5.156 |

用 `screenshot game --raw` 拍摄 7 张场景原图和 1 张拖瞄原图，均为 1345×1009。逐张目视核对中央岛俯视与西侧斜视、北港俯视、`reef_1` 和 `reef_3` 的斜视、北港 `g1` 和 `g2` 的门外视角。中央岛与北港的新浅滩过渡可见，抽查的电墙端头与礁岸接缝闭合，未见脱节空隙。

退出前卸载武器监听、恢复跟随相机，服务端确认临时刚体、机器人和在途弹残留均为 0。`play stop --wait-idle` 后回到空闲编辑态。`trace-closed.json` 为 `FRESH_COMPLETE`，错误和警告各 0。`map-dirty-after-stop.json` 为 `dirty=false`，`code-diff-after-stop.json` 三类差异均为 0。

待验范围包括静态化后的七阶十杀双船实船交会、未拍摄港门的逐门目视，以及无实例命中的逐株归因。

### 审查修复后的最终 PC 回归

上节实机数据只对应 `42e6692`。随后合入 `9271c8c`，调整客户端拖瞄射线的起点与初始化，并把含主线兼容改动的运行时提交 `d8b9b46` 部署到绑定宿主；部署回读 `editor_verified=true`、`unchanged=152`。2026-12-29 在同一绑定草稿另起正常入口单人 PC 会话 `d6073bf`，原始回执位于 `tmp/spec106/live-final/`，脱敏数据见回执的 `livePlaytest.followUpRegression`。

| 项目 | 最终运行时实测 |
| --- | --- |
| 自由落体 | `(-22, 2, 0)` 与 `(-80, 2, 0)` 两枚同规格动态刚体在 1,523 毫秒后均到 `Y=-26.827`，触碰记录均为空，临时刚体已销毁。原 `大地板` 四项物理、碰撞、触碰、阴影开关均为 `false`。 |
| 客户端拖瞄 | `SimulateSwipe` 过程中捕获 `active=cannon aimMode=drag rangeFraction=0.2804`。12 个 `preview=true` 样本中 9 个为海面 `Y=0`，3 个吸附岛岸，落点为 `(-25.067, 1.655, 190.934)` 与 `(-24.086, 1.679, 187.160)`。松手提交一次 `drag`，三发生成并全部回收。 |
| 静态弹道与净宽 | 正常入口读回 16 门，等效扫球净宽 `17.803～19.944`，超过双船需求 `12.647142`，最小余量 `5.156`。正式 `projectile_cast` 的 15 条炮弧为 `clear=10 terrain_hit=5`；四港外海鱼雷均由 `static_terrain` 拦截。 |
| 出生点与朝向 | 启动日志为 `spawn_points=2 total_capacity=100`。玩家在北港以 `315°` 出船，正式 `register_bot` 临时注册 8 艘覆盖四港及不同泊位，朝向全部为 `315°`；移除后临时船为 0、在场仍为 1。 |
| 退出 | 新会话 `d6073bf` 的 `log trace` 为 `FRESH_COMPLETE`，首尾标记齐全，`errorCount=0`、`warningCount=0`、`windowComplete=true`。停止试玩后为空闲编辑态，`dirty=false`，在线代码差异 `differs/only-local/only-on-map=0/0/0`、`unchanged=152`，客户端监听、服务端临时刚体、机器人和在途弹均无残留。 |

## M3 五岛四港集中试玩（#79）

2026-12-29，SE Studio PC，双端构建 `m1-c3-r2`，协议 6。后台 `editor-cli play start` 启动正常游戏入口。默认档核对双端入场、航次、画面和 `GetGoods()`。模拟交付、甲乙对局和实船用独立 Studio 持久档。部署前检查地图、空闲状态、代码差异和零删除计划，经 `lua tools/cli.lua deploy --apply` 复核 `editor_verified=true`。

原始回执在本机按提交与批次归档。用各局 `summary.json` 的会话、双端运行号及各探针批次号对齐 `play.log` 的 `BEGIN`、逐项 `CASE`、`RESULT`，退出另查 `closed-trace.json`。1920×1080 原图与 20 条航线沿途画面由 #104 跟踪。

### 海域、交火与拾取物

| 版本与回执 | 实测 |
| --- | --- |
| `06bcf28`，`m3_preflight` | 正常对局读到五岛四港。七阶十杀船半径球扫命中四港岩岸对照，16 门中线进出与两条偏移道通畅，20 条折线的 60 段通畅。双端回读原大地板 `ModelVisible=false`，客户端需等中央岛加载。 |
| `44b8dc3`，r5 双船交会 | 两艘七阶十杀船从门两侧各 12 米相向驶来。16 道门均在同一物理步反向越线，双方各驶离至少 9 米。北港首门第 36 步过线，横向偏移各 2.862 米，第 63 步驶离。全门组累计触岸 0 船步、船间接触 32 船步，双船清场通过。 |
| `640dc15`，r6 斜入折返 | 16 门均以 20 米/秒、偏离法线 14° 过线。用船体半径向邻礁球扫 1 米命中后，实船折返 2.47～4.85 米，再从原门驶出，触岸 0 船步。 |
| `640dc15`，r6 航线 | 20 条航线各经港心、门心、门外 12 米和距岛心 36 米处，80 个点按序到达。累计 4,343.20 米，最大偏差 0.350 米，触岸和船间接触均为 0。见 `boats/routes-summary.json`。逐段画面遮挡尚缺沿途截图。 |

`06bcf28` 的 r3 在本局海图上用受控射位、靶位和时钟跑服务端弹道与拾取规则。16 门均拦下 3 发高于水面 4 米的炮弹和深 0.5 米的鱼雷，拦截爆炸半径为 0。港外溅射时，压线靶剩 500 生命，外移 0.25 米的对照靶剩 380。五箱按 10 秒间隔击中，各在命中后 180 秒原位刷新。漂流瓶拒绝五岛四港的 9 个候选点，当局另有 3 个在场瓶位通过避障核验。

### 双体积外观与主屏

按[预检清单](../tools/e2e/m3_verify_probe.lua)逐项核对 7 阶 ×（基础舰 + 10 款皮肤）× 普通和十杀两种体积。三个独立会话合计覆盖 154 个装配状态，各局保留自己的终态和 `coverage.json`。

| 版本与批次 | 对齐本局运行号的外观回执 | 客户端终态 |
| --- | --- | --- |
| `06bcf28` r2 | 1～80 | 135 秒整组限时中断，缺终态 |
| `06bcf28` r3 | 81～146，至 `t7_skin_02_tenkill` | 下一项装配达到 1024 MB 内存上限，`FAIL`，退出日志有 1 条错误 |
| `44b8dc3` r4 | 147～154，`t7_skin_03_tenkill` 至 `t7_skin_10_tenkill` | 续段 `PASS`，双端预检有终态，32 图与 16 项主屏检查齐全 |

[分批预检](../tools/e2e/m3_verify.ps1)在准备与复核时传同一段 `-HullFrom`、`-HullTo` 和同一批 `-OutDir`。例如 r4 取 `-HullFrom 147 -HullTo 154`，8 项齐全时 `batch_passed=true`，整组 `preflight_passed=false`。默认范围为 1～154。

`fcf37ba` r8 另做客户端跨帧验证。用临时船承载正式外观，按模型及体积复用 34 次挂载，在 `AfterCameraUpdate` 连续两帧读取可见网格、倍率、视口内正深度投影与镜头遮挡。同一客户端运行号下 `m3_render` 的 154 个唯一编号与预检清单相符，普通、十杀各 77 个，最后一项为第 461～462 帧，`RESULT PASS clean=true`。另取 `hull1.png` 至 `hull3.png` 三张抽样画面。

### PC 画面与商品目录

`fcf37ba` 正常入口以 `GameViewService` 设置 1280×720，后台注入[主屏自测](../client/test/ui/m3_ui_playtest.lua)通过 16 项，`screenshot game --raw` 采集九张有效帧。实拍复核如下。

| 画面 | 结果 |
| --- | --- |
| `hud.png` | 赏格前五避开日志与系统购物车，货币栏避开性能浮层。五入口和五弹位齐全，霰弹选中。船顶称号红字金边，名字 20、称号 23，描边宽 2。 |
| `stats.png`、`history.png` | 模式按钮已移出系统日志范围，选中为金底、其余为浅蓝底。实时榜本人固定行 9/9 列有值，分隔线可见。历史榜展示贡献榜待核实提示，默认显示历史最大赏格。 |
| `activity.png` | 领取、待解锁、分享、刷新和关闭均可读。可领取为青色，禁用为灰蓝色，邀新显示统计同步提示。 |
| `gold.png`、`ships.png`、`accessory.png` | 金豆、战舰首页各 5 个付费按钮启用，配件页五种弹药价格及装备状态可见。 |
| `grid.png` | 32 个 `custom://` 图标均出图，移开初测时挡住首格的日志区，节点 URI 与清单逐项一致，撤除网格后无残留。早期 `AssetLoaded` 仅报 22 项，补采 `PreloadAsync` 后 32 个 URI 均有 `success`。 |

`GetGoods()` 运行时目录和价格分别匹配 24/24。24 件商品状态均为 `Pending=1`，各有一条 `product_id_unassigned` 提示。Studio 草稿预览下 `canOpenPanel=24/24`。实测时编辑器报告最大物理视口 1447×889，EUI 逻辑画布为 1920×1080。另开正常局用 `ScreenGui:TakeScreenshot()` 采集，PNG 原图同样为 1280×720。1920×1080 原始画面待在可容纳该尺寸的视口补拍。

### 32 级甲终结乙与隔离档对账

- **五榜与双广播**　`06bcf28` r3 的 `m3_duel` 用受控的成长、靶船和复活次数走服务端击沉与账本。甲 4 连杀，钱包 440 万贝里，乙 11 连杀且五榜第一。甲击沉乙，冻结赏格 12,100 万，先发终结 11 杀再发 5 连杀三倍赏格，甲获终结者与红名，钱包 12,540 万、本次赏金 12,340 万、自身赏格 3,300 万。广播核到服务端协议包。
- **免惩罚复活与重进**　乙当前连杀 0、最高 11、死亡 1、净击杀 10、赏格 1,100 万、体积倍率 1。甲领赏格与赏金榜，乙领击杀、净击杀和连杀榜。甲重进后本次击杀与赏金归零，钱包与累计赏金保留，乙历史最大赏格 12,100 万。原号重放额外入账与广播均为 0，清场通过。
- **邀新与免费购肤**　`44b8dc3` r4 邀 3 人回执已有 1、3 人档，邀 5 人写入前丢失 3 人档，多发 680 钻。修复后 `640dc15` r6 读回两档，累计奖励从 1,060 到 2,340 钻。另档模拟七日签到 4,300、分享 700、赞藏订 450。邀 3 人后余额 6,510，差 290 拒购。邀 5 人后余额 7,790，购千里阳光号扣 6,800，换回默认再装备，释放租约后冷读 `skin_02`、余 990 钻。
- **全目录模拟交付**　r6 的 `econ.log` 包含 24 条逐件 `DETAIL`。22 项共 2,961 金豆，2 项共 200 乐园币。实收 3,000 万贝里、12,100 钻、10 款皮肤、永久自瞄、两礼包及两类复活各 1 次。逆序 24 次、同价交错 19 次，审计 67 条，修订保持 25。独立返还档花 83,000 钻买齐十肤，同款模拟金豆交付后返至 83,000 钻，逆序重放 10 次后冷读余额相同。三个模拟档租约均已释放。

### 双端复验与平台缺口

`fcf37ba` 的 r8 在全新隔离档复验。按本局 `summary.json` 的 `duelLink.parent`、`parent` 和各端运行号筛选 `play.log`，`m3_duel`、`m3_free` 各有服务端与客户端的 `BEGIN` 和 `RESULT PASS`。

- **甲乙广播**　受控转发甲结算后的战斗快照与双广播到本局驾驶者，走正常客户端收包。双端版本 8，赏金 12,340 万、钱包 12,540 万，客户端显示 1.254 亿贝里，先终结 11 连杀，后播五杀三倍，结束恢复驾驶者快照。
- **签到购肤**　用活动结算规则模拟前六次签到、七次分享、赞藏订和邀新，初始余额 6,290。客户端触发第七日签到至 7,790，再点战舰商城第二行的 6,800 钻石按钮。主档、个人快照、商店和 HUD 均余 990，`skin_02` 已装备，生命从 500 升至 600。1185×889 的前后对照见 `beforePurchase.png`、`bought.png`、`sailing.png`。
- **退出**　正常局与 r8 均执行 `play stop` 回到 `idle`，日志 `FRESH_COMPLETE`，错误和警告各 0。恢复默认入口后 `editor_verified=true`，两份触发器哈希一致，视口恢复为 4:3、1185×889。

平台仍待核实贡献榜统计口径、订阅老玩家的同步查询、粉丝团 3 级以上映射。左侧系统商城入口在本局可见。实际发布后的商品可售、默认商城内逐项显隐、平台扣款和支付回调仍待验证。

### #104 视口物理上限核查与五岛四港 20 条航线目视验收

2026-12-29，针对 [#104](https://github.com/qinyuanj/se-cannon100/issues/104) 在绑定草稿《百人海战大乱斗》（基线 `059996a` + `e3cfdff` 工作树，空闲编辑态独占操作）完成物理视口可用性核查、最大 16:9 视口主屏回归与五岛四港全部 20 条航线关键视角实机截帧目视验收，原始回执留存本机 `tmp/m3-104-routes/`。

- **1920×1080 物理视口可用性实测（受硬件限制未闭环）**：当前宿主机为单显示器 `1920×1080`（工作区 `1872×1080`）。编辑态调用 `GameViewService:GetViewSize()` 返回当前 `4:3` 视口 `1345×1009`，允许范围 `320×240 .. 1447×1009`；切换至 `free` 后实测 `SetViewSize(1920, 1080)` 抛出引擎越界错误 `GAME_VIEW_SIZE_OUT_OF_RANGE: width must be 320..1447, height must be 240..1009`。结论：当前 1080p 单屏宿主机**物理无法开出 1920×1080 原始游戏视口**，不以放大截屏冒充；**1920×1080 原始像素截图及该分辨率下统计本人底行、活动弹窗、船顶称号与 32 张图标空图逐页目视复核仍待 2K/4K 宿主机补齐**。
- **最大 16:9 物理视口主屏回归**：在本机允许的最大 16:9 物理视口 `1447×813` 启动正常试玩会话 `477a549`，后台注入 [m3_ui_playtest.lua](../client/test/ui/m3_ui_playtest.lua) 通过全部 16 项节点与弹窗开合断言（`passed=16 failed=0`），留存主屏截图 `m3_ui_hud_max16x9.png`（实际 PNG 像素 `1280×719`）。目视复核主屏顶部 5 入口、左中赏格前五、右上货币与赏格卡、底部 5 弹种与血条/经验条、船顶红字金边称号及右下 5 键区布局无裁切；另记录两处非阻断视觉瑕疵供后续润色：① 港内亮色水面下，血条上方“港内禁攻，安全区”浅蓝字与“当前：霰弹”浅黄字对比度偏低；② 触发漂流瓶到账提示时，右上提示行与下方“本局赏金”存在轻度贴近/重叠。
- **五岛四港 20 条航线门口与近岛两点实机目视验收**：同会话 `477a549` 按 [m3_verify_probe.lua](../tools/e2e/m3_verify_probe.lua) 的 20 条航线清单（4 港 × 5 岛），逐条将玩家实船与正常跟随相机对齐至每条航线的**穿门视角**（`gate`：门心向门外 12 米推进 35% 处，面向目标岛航向）与**近岛环轨视角**（`island`：距目标岛心 36 米处，面向岛心），采集全部 40 张定点实机原图（`r01..r20_*_{gate,island}.png`）并分港拼接 4 张审图拼图（`contact_{north,south,west,east}.png`）逐条目视核查（注：本次为门口与近岛两定点静拍，未对航线中段开阔海面另行连续录帧）：

| 起点港 | 覆盖航线（5 条 / 10 帧） | 穿门视角目视核查 | 近岛视角目视核查 |
| --- | --- | --- | --- |
| 北避风港 | `r01`～`r05`（`gate_3` / `gate_4` → 5 岛） | 5 帧门洞净空宽阔，门侧礁岛与棕榈树位于航道外侧无侵入（`r01` 帧恰过半透明电墙门面） | 5 帧目标岛与岛心宝箱居中清晰，近岛水面通畅无穿模或遮挡 |
| 南避风港 | `r06`～`r10`（`gate_1` / `gate_2` → 5 岛） | 5 帧门洞与门外航道净空完整，两侧港礁界限清晰 | 5 帧目标岛、椰树与宝箱完整可见，近岛水面无异常遮挡 |
| 西避风港 | `r11`～`r15`（`gate_2` / `gate_3` → 5 岛） | 5 帧港门出港净空通畅，无树干/礁石凸入船道 | 5 帧目标岛与周边水面开阔清晰，无遮挡 |
| 东避风港 | `r16`～`r20`（`gate_1` / `gate_4` → 5 岛） | 5 帧港门与门外视野通畅无遮挡 | 5 帧目标岛与近岛水面清晰，`r19` 顺带实测触发海面漂流瓶自动拾取（+50 万贝里） |

- **退场与视口复原**：执行 `play stop --wait-idle` 后，`closed-trace.json` 为 `FRESH_COMPLETE`（0 错误、0 警告）；`GameViewService` 已恢复原 `4:3` 比例与 `1345×1009` 尺寸，编辑器回到空闲编辑态（`edit_mode=true`、`dirty=false`）。

## M3 五岛四港满阶实景压测（#80）

2026-12-29，SE Studio PC，编辑器 0.23.4，绑定草稿《百人海战大乱斗》（地图 id `6b2a3110ee61587710523611`）。全部组在同一台设备采集：Windows NT 10.0.26220.0、12 个逻辑处理器、34,247,663,616 字节内存。每组 1 个实连客户端，其余舰船为本地机器人；舰体为 7 阶满级（32 级、全部 32 项技能已学，炮冷却 2 秒、鱼雷冷却 6 秒，同舷 18 发炮与 2 枚鱼雷），使用独立 Snapshot 隔离域 `m1_contest_load<token>`。

编排入口 [m3_load.ps1](../tools/e2e/m3_load.ps1) 缺省只列计划，`-Apply` 才逐组部署隔离档、启动正常试玩、注入[服务端探针](../tools/e2e/m3_load_probe.lua)与客户端 `m2_load_client`、加载后观察 60 秒、停测并按 `FRESH_COMPLETE` 复核退出，最后恢复仓库版本。命令示例：

```powershell
pwsh -NoProfile -File tools/e2e/m3_load.ps1 -OutDir tmp/m3-load-r2 -Apply
pwsh -NoProfile -File tools/e2e/m3_load.ps1 -Size 64 -Scenario autoaim -OutDir tmp/m3-load-r2 -Resume -Apply
```

本轮按代表性抽样完成 **13/20 组**。8、32 档跑齐五个场景模式；64 档只跑负载最重的持续自瞄，100 档只跑同刻齐射与持续自瞄。未执行的 7 组为 64 档的分散航行、同港聚集、同刻齐射、反复进出，以及 100 档的分散航行、同港聚集、反复进出；本记录不声称 20 组全部完成。原始回执在本机 `tmp/m3-load-r2/` 按每组一个目录的 `summary.json` 归档，每组用会话号对齐 `play.log`、双端运行号与 `closed-trace.json`；入口每次调用的 `matrix.json` 只汇总该次调用处理的组并会被后续调用覆盖，不能当作 13 组总表。采集前确认没有其他压测或试玩会话占用绑定宿主，入口本身不提供跨进程锁。9 组采集于提交 `96148c5`，4 组采集于提交 `663df56`；两者只差 `m3_load.ps1` 的实连船移泊与集结判据（1 个文件，6 增 13 删），探针与玩法代码相同。各组部署自含前序未提交改动的工作树，差异与候选版本见 [M3 移交基线](m3-handoff.md#固定候选版本)。

**场景口径边界。** `gather` 在本探针中复用与 `volley`、`autoaim` 相同的公共外海集结航道（中央岛以北、北港以南的开阔水域、4 排乘 25 列），集结后停船观察。因此 8×gather、32×gather 实测的是全舰在公共外海集结区停船的基线，不是单港内或同一港口门口的聚集负载，不能作为严格「同港聚集」验收通过；严格同港聚集需先明确单港聚集定义或场景实现后补测。`volley`、`autoaim` 的首发同刻齐射也在这个集结区完成。

### 服务端耗时与实发

`step` 以 `ProfileBegin` 包住 `onSimulationStep`（含调度、操船与 `simulate`），`battle` 包住 `battle.advance`；每格依次为 P95 毫秒的 `step / battle`。窗内 P95 只取加载完成后的 60 秒稳定窗（`autoAim`、`observe` 或 `volley`），全程 P95 从启动船队计至停测。实发炮/雷按服务端接受的 salvo 在途弹数累加：同刻齐射行为观察窗起点一次性齐射的全量（观察窗内不再发射）；持续自瞄行为整批累计（含首发齐射、分批开启期间、60 秒观察窗与停测前收尾），括号内另列自瞄占比与观察窗内实发总量 `windowShots`。

| 档位×场景 | 会话 | 提交 | 设备/实连 | 实发炮/雷 | 观察窗 s | 窗内 P95 step/battle ms | 全程 P95 step/battle ms |
| --- | --- | --- | --- | --- | ---: | ---: | ---: |
| 8×scatter | 84acfe7 | `96148c5` | 本机/1 | 0/0 | 60.01 | 1.14 / 2.06 | 1.15 / 2.02 |
| 8×gather | 829048f | `96148c5` | 本机/1 | 0/0 | 60.01 | 0.22 / 0.70 | 0.95 / 0.68 |
| 8×volley | b4fc1cd | `96148c5` | 本机/1 | 144/16（在途 160） | 60.01 | 0.23 / 0.82 | 1.11 / 0.76 |
| 8×autoaim | 023d111 | `96148c5` | 本机/1 | 1,080/58（自瞄 936/42，窗内 978） | 60.01 | 0.67 / 0.92 | 1.04 / 0.89 |
| 8×reentry | eaf8b3f | `96148c5` | 本机/1 | 0/0 | 60.02 | 2.78 / 0.76 | 2.21 / 0.72 |
| 32×scatter | b8d22e0 | `96148c5` | 本机/1 | 0/0 | 60.02 | 4.54 / 6.95 | 4.62 / 6.74 |
| 32×gather | 1db3d59 | `96148c5` | 本机/1 | 0/0 | 60.02 | 0.92 / 2.54 | 3.71 / 2.43 |
| 32×volley | ddfbdd2 | `96148c5` | 本机/1 | 576/64（在途 640） | 60.02 | 0.96 / 3.15 | 3.63 / 2.73 |
| 32×autoaim | 71a1b65 | `96148c5` | 本机/1 | 10,062/686（自瞄 9,486/622，窗内 9,352） | 60.04 | 2.57 / 5.79 | 3.74 / 4.98 |
| 32×reentry | c891f4d | `663df56` | 本机/1 | 0/0 | 60.03 | 23.21 / 3.68 | 15.14 / 3.42 |
| 64×autoaim | b996169 | `663df56` | 本机/1 | 21,546/1,440（自瞄 20,394/1,312，窗内 20,210） | 60.02 | 7.69 / 11.40 | 8.54 / 9.64 |
| 100×volley | c46397a | `663df56` | 本机/1 | 1,800/200（在途 2,000） | 60.01 | 5.58 / 15.69 | 12.86 / 13.85 |
| 100×autoaim | 59a4ed7 | `663df56` | 本机/1 | 38,124/2,116（自瞄 36,324/1,916，窗内 35,662） | 60.03 | 18.70 / 23.83 | 15.30 / 19.34 |

补充计数：32×reentry 在观察窗内完成 187 次机器人反进出（`reentries`），8×reentry 为 23 次；两组均无炮雷发射。32×autoaim、64×autoaim、100×autoaim 的 `targetShips` 分别为 89、190、347，该字段统计观察窗内至少一次通过 `select_target` 找到合法目标的发起舰次（按发起舰 `voyageId` 去重），不等于开火舰数、命中数或被瞄准的目标舰数。三组复活 `respawns` 分别为 71、152、332，其中再出港 `redepartures` 分别为 51、106、108。持续自瞄的累计炮雷逐档为 8 艘 1,080/58、32 艘 10,062/686、64 艘 21,546/1,440、100 艘 38,124/2,116。13 组观察窗均在 60.01～60.04 秒之间。

### 客户端帧率、面数、延迟与清场

客户端探针在 `Heartbeat` 记录逐帧到达时间，并每秒采一次 `GetSceneProfileData()` 与 `GetNetworkPing()`。`fps` 为观察窗内 `Heartbeat` 帧数除以窗长；`low1% fps` 为最慢 1% 帧间隔均值（先对最慢间隔求和再取倒数）；`最大帧 ms` 为窗内最大帧间隔（含窗尾）；`>50 ms` 为超过 50 毫秒的帧间隔次数；`面数 prim/dp` 为 `prim_num/dp_num` 的每秒采样均值。Lua 堆为查询时 `collectgarbage("count")` 的读数（MiB），不是窗末冻结快照；它包含采样读取时刻的堆状态。延迟两列中，服务端为 `GetNetworkPing()` 的毫秒值（同机实测 0.000）；客户端 `GetNetworkPing()` 在 Studio 全部样本返回 nil（`ping_missing` 等于样本数），客户端侧网络 RTT 缺测，不能用服务端回环值代替。

| 档位×场景 | 会话 | fps 均值 | low1% fps | 最大帧 ms | >50 ms | prim_avg/dp_avg | Lua 堆 MiB | 服务端延迟 ms | 客户端延迟 |
| --- | --- | ---: | ---: | ---: | ---: | --- | ---: | ---: | --- |
| 8×scatter | 84acfe7 | 58.19 | 19.33 | 168 | 17 | 1,920/2 | 80.6 | 0.000 | 缺测 |
| 8×gather | 829048f | 58.60 | 22.31 | 80 | 13 | 1,920/2 | 88.4 | 0.000 | 缺测 |
| 8×volley | b4fc1cd | 58.61 | 21.29 | 81 | 16 | 1,920/2 | 78.2 | 0.000 | 缺测 |
| 8×autoaim | 023d111 | 58.17 | 16.98 | 140 | 21 | 1,920/2 | 84.9 | 0.000 | 缺测 |
| 8×reentry | eaf8b3f | 58.66 | 21.02 | 84 | 16 | 1,920/2 | 89.7 | 0.000 | 缺测 |
| 32×scatter | b8d22e0 | 57.80 | 15.73 | 141 | 22 | 1,920/2 | 99.2 | 0.000 | 缺测 |
| 32×gather | 1db3d59 | 58.76 | 22.93 | 88 | 10 | 1,920/2 | 86.6 | 0.000 | 缺测 |
| 32×volley | ddfbdd2 | 58.33 | 19.25 | 104 | 13 | 1,920/2 | 124.9 | 0.000 | 缺测 |
| 32×autoaim | 71a1b65 | 52.17 | 5.15 | 2,499 | 23 | 1,920/2 | 106.4 | 0.000 | 缺测 |
| 32×reentry | c891f4d | 54.66 | 7.97 | 588 | 17 | 1,920/2 | 128.6 | 0.000 | 缺测 |
| 64×autoaim | b996169 | 48.25 | 6.05 | 950 | 34 | 1,920/2 | 203.2 | 0.000 | 缺测 |
| 100×volley | c46397a | 50.48 | 9.86 | 241 | 28 | 1,920/2 | 290.7 | 0.000 | 缺测 |
| 100×autoaim | 59a4ed7 | 33.12 | 1.34 | 7,413 | 96 | 1,920/2 | 220.0 | 0.000 | 缺测 |

清场回收数在 `stop()` 后回读：13 组服务端全部为 `ships=1`、`units=1`、`occupied=1`、`botLeases=0`、`pending=0`、`unresolved=0`、`inFlight=0`、`listeners=0`，客户端 `cleaned=true` 且 `projectiles=0`、`effects=0`、`floats=0`、`idleCannon=0`、`idleTorpedo=0`、`idleShips=0`、`pendingDestroy=0`。即停测后仅余 1 艘实连船、1 个舰船实体与 1 个占用泊位，机器人与弹体无残留。客户端本次探针累计生成并移除的弹体数：8×autoaim 474/474、32×autoaim 2,144/2,144、64×autoaim 4,988/4,988、100×autoaim 6,864/6,864；同刻齐射为 8 艘 60/60、32 艘 160/160、100 艘 660/660；其余组为 0。100×autoaim 另记录命中回执 5,505 次、最大同屏飘字 34、伤害字 675、客户端包 984 个，100×volley 为命中 9 次、同屏飘字 9、包 113 个。全部 13 组退出 `FRESH_COMPLETE`，双端错误与警告各 0，地图 `dirty=false`，恢复仓库版本后代码差异 0。上述 `all_passed=true` 是入口脚本对退出、日志与清场等的通过标记，不表示每项指标已取得（客户端延迟即全组缺测），也不替代 M3 验收签收。

### 与理论发射量的差异

[路线图理论表](roadmap.md#m3-完整海域榜单与全量压测)假设 60 秒内每艘满阶船在冷却到点即满舷开火：炮每 2 秒一轮、双雷每 6 秒一轮。同刻齐射实测同刻实发与在途：8、32、100 艘来自 `volley` 场景，分别为 144/16（160）、576/64（640）、1,800/200（2,000）；64 艘来自 `64×autoaim` 的首发齐射，为 1,152/128（1,280），独立的 `64-volley` 未执行。四档数值逐档等于理论同刻量，说明正式发射与弹体登记能按满阶配置全额出弹。100 艘同刻齐射 100 舰提交耗时 29.43 毫秒，客户端在随后 60 秒窗口内 50.48 fps、最大帧 241 毫秒，未见持续自瞄那样的长卡顿。

持续自瞄与理论 60 秒满额差异明显：整批累计（含首发齐射与收尾，略多于 60 秒）炮/雷为 8 艘 1,080/58、32 艘 10,062/686、64 艘 21,546/1,440、100 艘 38,124/2,116，对照 60 秒理论 4,320/160、17,280/640、34,560/1,280、54,000/2,000。剔除首发齐射后的自瞄专属炮/雷 `autoCannon/autoTorpedo` 为 8 艘 936/42、32 艘 9,486/622、64 艘 20,394/1,312、100 艘 36,324/1,916，分别达成 60 秒理论的炮 21.7%/54.9%/59.0%/67.3%、雷 26.3%/97.2%/102.5%/95.8%。鱼雷在 32 艘以上接近满速，64 艘 1,312 略高于 1,280 是累计覆盖时长超过 60 秒所致，不能解读为超发；炮在各档均明显低于理论。观察窗内只存炮雷合计 `windowShots` 978、9,352、20,210、35,662，不含窗外的首批齐射与分批开启期发射，本轮没有窗内分武器实发数。差异不是引擎吞弹，而是理论模型与自瞄触发条件不同：自瞄仅在 `select_target` 找到射程内且弹道可达的敌舰时才发炮，正式初始炮冷却 2 秒但射程 25 米，鱼雷射程 60 米，且舰船被击沉后进港复活、再出港期间不发射。8 艘时曾找到可达目标的发起舰次仅 11、复活 6 次，可达目标不足使炮雷都远低于满额；32 艘以上初始编队密集，60 米内鱼雷几乎一直有可达目标，实发接近满速；炮受 25 米射程与击沉离场影响更大。100 艘组观察窗内有 347 个发起舰次曾找到可达目标、332 次复活，目标可达性被击沉与出港周期切断，理论值应视为连续满员且全员存活的上界，不能当作实景应达量。

卡顿集中在持续自瞄且随舰数放大。服务端 `step` P95 从 8 艘 0.67 毫秒、32 艘 2.57 毫秒、64 艘 7.69 毫秒升至 100 艘 18.70 毫秒，`battle` P95 从 0.92 升至 23.83 毫秒，低于 30 fps 的 33.3 毫秒单帧预算但已高于 60 fps 的 16.7 毫秒预算，并明显随在途弹与命中量增长；散开、聚集与 100 艘齐射的窗内 `step` P95 为 0.22～5.58 毫秒，往返航行 32 艘因频繁进出与存档操船升至 23.21 毫秒而 `battle` 仅 3.68 毫秒。客户端在 8 艘时接近 58 fps，32 艘持续自瞄 low1% 降到 5.15 fps、最大帧 2,499 毫秒，64 艘 48.25 fps、最大帧 950 毫秒、Lua 堆 203.2 MiB，100 艘降到 33.12 fps、low1% 1.34 fps、最大帧 7,413 毫秒、Lua 堆 220.0 MiB。所有组 `prim_avg` 固定 1,920、`dp_avg` 固定 2，场景面数采样没有变化，长帧与自瞄期间的弹体生成（100 艘 6,864 个）、命中回执（5,505 次）与飘字同屏峰值（34）同步出现；本轮未做逐帧耗时剖面，不能把这组相关性写成唯一根因。整改项与移交建议见 [M3 移交基线](m3-handoff.md#卡顿根因定位与整改项)。

## M2-A1 续档买帆与普通复活

2026-12-28，SE Studio 单人 PC 与一名本地机器人，协议 6，构建标记 `m1-c3-r2`。用 `Set-M1Stage` 只替换 Studio 存储域，`lua tools/cli.lua deploy` 预览后加 `--apply` 部署。准备局 `142418d` 和初测局 `1910836` 分别从已释放的 [M1 双人交接档](m1-handoff.md)复制两份主档到新隔离域。初测发现切换航次重新开店仍显示上次购买成功，修复后完整复跑。

复测会话 `d156854`，回执在本机 `tmp/m2-a1-t54/recheck/`。用 `editor-cli play start` 走正常入口，以 `exec --platform server` 注入 [争宝探针](../tools/e2e/m1_contest_probe.lua)安排对手和射位。两次升级各通过 `pickup_flow:claim` 提交两批第 10 行宝箱奖励，每批 75 经验。击沉前用探针将甲生命调至 40，由乙实际齐射。选卡、购物与操船使用 `input touch` 和 `input key`，画面来自 `screenshot game`。

| 回执 | 双端与主档结果 |
| --- | --- |
| `first-server.json`、`second-server.json` | 两次回读相同。甲修订 31，2 级 0/150、技能 10 和 19、实心弹、320 万贝里。乙修订 30、50 万贝里。甲两条入账与乙两条回执、两次普通复活逐一同号。 |
| `cards.png`、`steering-server.json`、`reopened-client.json` | 甲升至 3 级 0/200，收起选卡按 W 前进 5.33 米，再展开仍为 2、6、27。 |
| `beforebuy.png`、`bought.png`、`firstSail-server.json` | 选 27 后花 300 万贝里买前桅横帆，余 20。同一出船的控制器航速从 10 升至 13。 |
| `sunk.png`、`penalty-server.json`、`disabled.png` | 普通复活回到 2 级 0/150，600/600 生命，移除 27，航速 10。前桅横帆显示已持有、已停用，重新开店显示就绪。 |
| `restored.png`、`sailing-server.json`、`receipts-server.json` | 再选 27 后帆自动生效，航速 13，余额 20。两次提速后在开阔水面各按 W 500 毫秒，实船各前进 6.93 米。仅一笔买帆操作。 |

探针回收后仅余甲船。`play stop` 后三次会话的 `log trace` 均为 `FRESH_COMPLETE`，零错误、零警告。恢复试玩前宿主源码，`editor_verified=true`，`code diff` 三类差异均为零，地图空闲且 `dirty=false`。

## M2-A2 升阶与十杀缩放短测（#55）

2026-12-28，SE Studio PC 隔离档，实连 1 人与本地机器人 1 艘。沿用下文 `-Hulls` 的 28 组外观、56 个尺寸状态记录。本轮用争宝探针准备技能、连杀和射位，回执在本机 `tmp/m2-a2-t55/box/`。

- `cards.png`、`nine-server.json`、`ten-client.json`、`ten-server.json`。12 级点选 30，从四阶升至五阶，卡片显示单舷 10 炮、2 管鱼雷。九杀后齐射击沉对手，同航次 01 号皮肤根节点倍率变为 1.144714，甲板高度从 1.2 升至 1.37366 米。服务端碰撞盒从 3.2 × 1.9 × 6.694 放大至 3.663085 × 2.174957 × 7.662717 米。创建船体时指定方块碰撞网格，枢轴上移半高，三轴半长回读与预期一致。
- `gates.json`、`sailed.json`、`outside-server.json`。东港四门的中线与左右各偏 2.861786 米的射线均畅通，礁石对照命中。十杀船实际驶出一道门。
- `hpSkin-server.json`、`normalSkin-server.json`、`grazed-server.json`、`sunk-client.json`。09 号换回 01 号，生命从 1215/2430 变为 1080/2160，阶数和碰撞尺寸保持。侧偏 1.8 米射击后余 980 生命。沉没后远船十杀倍率为 1.144714。

停探针和试玩后，`closed-trace.json` 为 `FRESH_COMPLETE`，零错误、零警告。恢复原宿主源码后，`verified.json` 三类差异为零，`after.json` 显示地图干净。待集成验证连续升阶、换肤与过门长测、十杀复活后的双端尺寸复原，以及技能 28～32 正式图片发布并同步后的显示。本轮技能 30 使用官方回退图。

## M2 满阶四档负载（#62、#93、#94）

集成 #60 后，在仓库根绑定一岛一港样板，保持 SE Studio PC 已保存、编辑态空闲、窗口前台，`$target` 取本图实例 PID。先用独立 DataStore 复跑 #61 的 32 艘初始舰，再按 8、32、64、100 艘跑满阶。每行可独立执行，去掉 `-Apply` 只列计划。

```powershell
pwsh -NoProfile -File tools/e2e/m2_pressure.ps1 -EditorInstance $target -Size 32 -Initial -Persistent -Apply
pwsh -NoProfile -File tools/e2e/m2_pressure.ps1 -EditorInstance $target -Apply
```

[脚本](../tools/e2e/m2_pressure.ps1)逐局创建 `m1_contest_load<随机串>` 域，检查绑定和零删除计划，临时部署，退出后恢复默认入口。`-Size 32 -Persistent` 单测满阶 32 艘。省略 `-Persistent` 使用本局内存快照，适合单独测船弹负载。指定持久档时拒绝降级。每局实连 1 人，其余为本地机器人。满阶新档用正式经验和选卡规则生成 32 级七阶基础舰，标记新手礼包已展示，配件沿用初始配置。模拟权益仅用于开启自瞄。

在 `tmp/m2-load/<船数>-lv<阶数>-<存储>-<随机串>/` 按 `summary.json` 的运行号对齐截图、`play.log` 与 `closed-trace.json`，失败保留原目录，复跑另建新域。

- `c3.steps` 的 `formed` 查港外实船、实体与建档数。`volley` 查同一 `firedAt` 下逐航次受理、弹序和战场登记，含实连船。满阶每舰 18 炮、2 雷，百船须实收 1,800 炮、200 雷、在途 2,000。首轮收弹后再开自瞄。`fireMs` 为提交首轮耗时，`motion` 为调度与运动，`volley`、`battle`、`steady` 分别统计首轮、交火全程、全员开启自瞄后有效窗口内 `battle.advance` 的步数、P95 和最大毫秒数。
- `loadWindows` 记录各段客户端 Heartbeat、长帧、渲染帧率、Lua 堆及编辑器进程私有内存，边界含命令和截图开销。`c3.sailing` 查满阶转向，`c3.keyboard` 查齐射后 W 键，`c3.steering` 查稳定交火时 W、S 两次操船的位移与双端船位。8 艘在第 3、6 秒起检查，其他满阶档在第 15、45 秒起检查。每次按住 350 毫秒，要求客户端发出对应按键的新输入序号，服务端船位沿按键当帧的相机水平前向（S 取反）移动超过 0.1 米，双端横纵坐标偏差各不超过 0.1 米。
- 按齐射号、弹序、目标航次、剩余生命对读客户端和服务端。首轮 `impact.sample` 和自瞄 `autoImpact.latest` 各自通过服务端 `volleyMatched` 和 `autoMatched` 检查后，分别记入 `c3.volleyHit` 和 `c3.autoHit`。服务端 `hits` 按受害者累计，按自瞄齐射号拆分 `autoHits` 和首轮 `volleyHits`，客户端仅记录本机收到的命中、飘字和屏内采样。结合交火截图人工签核操船和命中可读性，截图错过飘字时另补画面。
- 满阶以退出后的 `loadFrameWindows` 为准。`duration_clock=Studio.log` 时，按同机 `play.log` 内的服务端 `M2_BOUND` 和客户端 `M2_FRAME` 毫秒戳复算，帧号必须从 1 连续到 `loadView.loggedFrames`。日志轮转时取旧文件中本局起点及新文件中本局余段，按同一会话复核完整性和双端运行号。航行、首轮、有效自瞄三段均需取得正帧率。客户端世界时钟的在线结果保留在 `loadWorldFrameWindows`。初始舰继续用世界时钟。
- 客户端真实帧率按服务端 `(startAt,endAt]` 逐窗统计。每个 `(phase,startAt,endAt)` 首次观察先判定，仅当已检测到时钟回退或可信序列已出现严格大于 `endAt` 的帧时才冻结；未越过右端时只返回临时 `uncovered`，不写冻结且不发布 FPS，后续新帧可将其从不完整重判为完整或终局缺证。一旦发布 FPS 或形成终局缺证，后续重复读取、不同 bounds 组合、窗外新帧或时钟回退都不再改写。仅首次 `World:GetServerTime()` 回退前连续非递减的采样构成可信帧序列；每次读取 bounds 也采样当前 `GetServerTime()` 并按同一最后观察值检测回退，不追加伪 Heartbeat 帧。回退后尚未冻结的 span 一律为 `clock_reversed` 且 `real_fps` 留空，即使数值落在旧前缀范围内。未回退时，窗内无帧为 `no_frames`，左边界无包围帧或右端尚未被严格大于 `endAt` 的可信帧越过为 `uncovered`，包围帧间隔超过 0.5 秒为 `boundary_stall`，否则为 `ok`。`MAX_FRAMES` 满后不再追加可信帧，但继续读取 `GetServerTime()` 并与最后观察值比较以检测首次回退。每个服务端 span 独立判定，相邻同 phase 窗也不拼接；同 phase 的所有 span 均无误才发布 `real_fps`，任一 span 缺证即留空。累计计数只含可信序列中可确定的帧，时长保留供诊断；单窗及多 span 错误都按 `clock_reversed`、`no_frames`、`uncovered`、`boundary_stall` 的固定优先级报告。
- 全员开启后按约 3 秒整窗采样，`windows` 每项依次为实秒、窗末存活舰数、窗内取得合法目标的舰数、自瞄实发增量、是否有效。窗末至少两舰存活且有索敌和发射才计入有效时间、战斗步与写入，其余整窗计入 `idleSeconds`。客户端指标覆盖整个阶段。取 `firing` 的 `steadyWrites × 60 / steadySeconds`。满阶从全员开启自瞄后采满至少 60 秒，初始舰复测至少 12 秒。`writeRate` 分列存储更新调用与非空返回速率，百船列出相对每分钟 1,100 次估算和 2,250 次额度的差值。建档 `created`、模拟解锁 `aimWrites`、停测后 `cleanupWrites` 另列。短窗、快照调用、单实连下的持久写入及百人线上额度分别解读，注明实际存活船数和击沉、复活频率差异。
- 单实连持久负载退出时采集 `summary.json` 的 `readStats`，清场失败也尝试保留回执。`budget` 记录全程对照，`periods` 分列冷启动、稳态与清场的固定窗和滚动窗峰值，阶段切换只切换归属，不重置整局滚动窗。`dispatches` 记录实际派发（含失败），`admission` 单列明确未派发、准入拒绝原因与排队等待，`retries` 只计派发失败后的真实重试，`throttle311` 与 `unknown` 分别记录 311 和未知结果回读、未决保存；`byStage` 继续分列显式读、更新内读、未知结果回读、重试和 311。全员启用自瞄后至停火的读调用（含续租）超过滚动 60 秒 100 次时，判定持久负载未通过。冷启动和清场峰值单独留档；并发准入本身不放宽这项预算。
- `stopRequested` 至 `cleared` 核对 `writeErrors`、`lastError`、日志 `M2_LOAD_WRITE` 及释放尝试、失败、重试。容量恢复 2、实连占 1，机器人租约、保存监听、待写、未决、在途弹归零。客户端弹体生成与移除配平，飘字、附近血条和特效回收。超时查看 `load` 和 `loadView` 末次采样。

各轮实测、缺证原因及覆盖范围见[满阶与持久档回执](m2-pressure.md)。线上同服百人、跨场景配额、移动端表现及人工手感签核另验。

## M2 初始舰四档负载（#61）

2026-12-28 在 SE Studio PC 一岛一港运行 `cf383e4`。每档实连 1 人，其余为本地机器人。复制三端到临时目录，用 [Set-M1Stage](../tools/e2e/m1_stage.ps1) 指定独立 `m1_contest_load<随机小写字母数字>` 域、关闭 Join，核对绑定、源码差异及零删除部署计划。临时入口仅在 Studio 使用本局隔离快照，默认入口关闭机器人。部署后逐档执行，结束恢复默认入口并复核地图。

```powershell
pwsh -NoProfile -File tools/e2e/m0_smoke.ps1 -EditorInstance $target -Scenario "Load$size" -TestScope $scope -OutDir $out
```

PC 选技能 10 后从西北门出港。每批机器人离港后复用两处物理泊位，经四门驶向港外网格。[船队](../server/host/bot_fleet.lua)在一次服务端调用内为每个航次提交两件武器，核对受理回执、相同 `firedAt`、在途弹与战场登记。随后模拟商品查询，经权益账本开启自瞄。下表时间取服务端世界时钟，负载从开始调度至请求清场，交火从首轮起算。命中累计两阶段的受击人次。

| 艘 | 负载 / 交火（秒） | 同刻炮 / 雷 | 后续自瞄炮 / 雷 | 命中 | 快照更新次数 |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 8 | 36.16 / 14.60 | 24 / 8 | 48 / 8 | 60 | 41 |
| 32 | 63.38 / 14.13 | 96 / 32 | 192 / 32 | 252 | 225 |
| 64 | 109.35 / 14.92 | 192 / 64 | 339 / 64 | 468 | 625 |
| 100 | 212.26 / 17.26 | 300 / 100 | 564 / 100 | 784 | 1,553 |

[探针](../tools/e2e/m2_load_probe.lua)分别采样全程操船与交火期间 `battle.advance` 耗时。客户端采样含玩家出港操舵、截图与清场。内存为编辑器进程私有内存与客户端 Lua 堆的起止值，单位 MiB。

| 艘 | 操船 / 战斗 P95（ms） | 采样秒 | 平均 / 最慢 1% FPS | 超 50 ms 帧 | 进程 | Lua 堆 |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 8 | 1.52 / 5.20 | 64.08 | 52.02 / 6.59 | 40 | 2,540 → 2,554 | 39.2 → 45.5 |
| 32 | 3.07 / 38.22 | 91.41 | 46.46 / 3.24 | 71 | 2,187 → 2,245 | 35.2 → 103.5 |
| 64 | 5.61 / 73.88 | 134.92 | 43.65 / 2.50 | 122 | 2,210 → 2,429 | 34.9 → 134.9 |
| 100 | 9.22 / 431.46 | 241.55 | 39.24 / 2.43 | 274 | 2,345 → 2,634 | 34.6 → 153.1 |

本机证据 `tmp/m2-t61/{8,32,64,100}-b/` 各有 `summary.json`、分阶段截图、`play.log` 和 `closed-trace.json`。四轮集结时船数、港外船数和船体实例数均与目标一致。清场后容量回到 2，实连玩家占 1 席，机器人租约、占位、航迹、保存监听、在途弹、待保存和未决保存均清零。32 艘档玩家沉没待复活，船体数为 0，其他档各剩玩家船 1 艘。退出日志完整，零错误、零警告，地图已保存，三端差异为零。合入 #54 后用 `3d52a9a` 复跑 `8-c`，仍为同刻 24 炮、8 雷，7 艘机器人清场，退出检查通过。

- 早期 `8-a` 的首轮只遍历 7 艘机器人，实连船到自瞄阶段才参战，故只发 21 炮、7 雷。修正后逐航次统计，同刻首轮包含玩家船。
- 持久隔离档 `32-a` 清场等待 90 秒超时，31 艘中 26 艘记录残留，具体原因待查。表内为本地快照 `update` 调用次数，含入场、续租及交火，截止清场前。#62 需复核持久档离场残留，以独立稳定窗口实测普通写入并对照每分钟 1,100 次估算和 2,250 次额度。
- 百船交火 17.26 秒仅采到 123 个战斗步，P95 升至 431.46 ms。后续分段采样弹道推进、碰撞查询和伤害结算，定位高耗时再复跑。#62 需为全部航次准备满阶舰与平行双雷，按每舰 18 炮、2 雷更新断言，复核百船同刻实发 1,800 炮、200 雷及拥挤区操船、命中可读性。线上百人实连与移动端另验。

## M1 统一验收

复查换边、反杀与续测档见[双人争宝交接](m1-handoff.md)。本轮跳过、模拟和延期的事项见[审阅清单](m1-backlog.md)。

使用空闲的世界版 SE 编辑器。在仓库根运行 [m1_acceptance.ps1](../tools/e2e/m1_acceptance.ps1)。首次调用列计划，加 `-Apply` 逐局运行，完整计划包含仓库门禁、25 局 PC 试玩和默认入口回归。

```powershell
$accept = "tools/e2e/m1_acceptance.ps1"
$target = "百人海战大乱斗"
$review = "tmp/m1-review"
pwsh -NoProfile -File $accept -EditorInstance $target -OutDir $review
pwsh -NoProfile -File $accept -EditorInstance $target -OutDir $review -Apply
pwsh -NoProfile -File $accept -OutDir $review -VerifyOnly
```

用 `-Only ShopBack -Apply` 单跑阵亡购物与重进等关联场景，每次选新目录。失败时看 `index.json` 的 `current` 和对应的 `summary.json`。候选提交、三端源码、探针和地图一致时，加 `-Apply -Resume` 续跑。中断在同档的第二场时，入口会另开新档重跑这组。脚本或候选变化后重采全套。

| 场景 | 操作和回执 |
| --- | --- |
| `Duel` | 从泊位出港，点按、拖动、取消、交火并核对弹道与生命。 |
| `Rejoin`、`Handoff` | PC 操甲完成争宝和重进。另起一次试玩，用同域真实存档复核甲乙两档两次。 |
| `Before`、`After` | 两个独立新档。PC 分别操甲、乙，在两连杀时和重进后反杀。 |
| `ShopBack`、`Mutual`、`Leave`、`Join` | 购弹与重发、切弹时旧弹伤害、双方互杀与写入中断、离场收弹、中途入视与第二批宝箱。 |
| `Skill1`、`Skill6`、`Skill10`、`Skill11`、`Skill15`、`Skill19`、`Skill23`、`Rewards` | 实际撞船、受击、击沉、升级选卡、拾瓶、开箱。每批宝箱间隔 180 秒。 |
| `AimBack`、`Gems` | 隔离档模拟商品查询，走权益账本和 EUI 开关，核对自动与手动射击、钻石限购和同号重放。 |
| `Legacy`、`VoyageBack`、`Default` | 隔离旧档兼容与模拟账本、实船绕岛及跨局读回、默认主档冒烟。 |

航行使用 WASD 或通过 [操舵探针](../tools/e2e/m1_helm_probe.lua) 给正式摇杆映射提供输入。机器人经 `bot_runner` 送舵向和武器请求。隔离验收可预定合法抽数、候选和随机落点，等引擎实际刷物、船体接触、命中、装填和复活。重发旧包、丢回包和暂存首包只检验异常恢复。

每局的 `summary.json` 记录会话、双端运行号、步骤、操船或争宝记录与截图；`play.log` 保留双端日志，`closed-trace.json` 记录退出检查，争宝局另有 `step7.json`。归档复核校验日志、截图哈希、会话与跨局存档关系。原始回执含本机信息，按项目约定在本机保留。

每局的 `metrics` 记录实际采样时长、Heartbeat 平均帧率、最慢 1% 帧率、超过 50 毫秒的帧数、渲染帧率、Lua 堆和编辑器进程私有内存起止值。采不到的字段在 `missing_fields` 列出。分档压测按同一口径另列船数、负载场景和连续时长。长稳时长以世界时钟为准，跳过的玩法等待时间单列。

试玩者在 `index.json` 的 `manualReview` 分别签收战斗节奏（`pacing`）、打击感（`impact`）和操作手感（`controls`）。初始值为 `pending`，人工确认后填写 `approved` 或 `changes_requested`。脚本只校验字段与取值。

## 玩法形式化验证

改动玩法时先在仓库根运行 `pwsh -NoProfile -File tools/check.ps1 -Page Gameplay`。Java 21 由入口准备，首次运行下载并校验 TLC 1.8.0。自测在临时目录中先拿掉模型，再破坏重复入账守卫，分别要求缺文件和 `WalletCreditInv` 反例导致非零退出。正常模型运行产生的 Lua 转移表、日志和失败轨迹保留在 `tmp/tlc/<运行号>/`。

| 模型 | 从生产规则读取 | 需要复验的玩家操作 |
| --- | --- | --- |
| [EntryFence](../tests/tla/EntryFence.tla) | [当前、过期入场、旧连接和旧航次的实际转移](../tests/tla/entry_rules.lua) | `After` 换边观察旧船清理和新船接管，`ShopBack` 核对同号重发 |
| [ChestRace](../tests/tla/ChestRace.tla) | [同刻命中赢家、重复与迟到领取、刷新间隔](../tests/tla/gameplay_rules.lua) | `Join` 中途入场观察下一批，`Rewards` 逐批核对拾取、到账和实际提示 |
| [CounterKill](../tests/tla/CounterKill.tla) | [两种赏格、经验和商店暂停下限](../tests/tla/gameplay_rules.lua) | `Before`、`After` 分别核对冻结、结算和普通复活，`Shop` 核对末秒暂停 |

TLC 枚举模型范围内的事件交错。发现反例时，按轨迹次序在 Lua 复现，再用右列场景复核实际输入、物理命中、主档和画面。地图碰撞、网络延迟、宿主回调和 EUI 都由实机验证。

### 验收快进

验收档只允许 [快进探针](../tools/e2e/gm_wait_probe.lua) 跳过空等。两船停稳、自动瞄准关闭、场上无在途弹，且只有一艘待复活船或已领宝箱等待刷新时，服务端按续租余量分段推进玩法时钟。客户端同步累计偏移。原有物理步负责刷新、复活和建船，存档里的死亡时间与截止时间保持原值。暂停购物仍须走关店流程。

用 `GM_WAIT` 的 `run`、`scope`、`death` 或 `batch` 对齐回执。实测跳过秒数记在 `skipped`。对照领取时刻和下一批 `activeFrom`，逻辑时间差须为 180 秒。对照击沉时刻和复活建船时刻，1 级须满 15 秒，2 级须满 20 秒。帧率、长稳时长使用实际采样时间。

## Studio 单人 GM 调试

需要快速复现某个配装、残血或冷却场景时，用 [gm.ps1](../tools/e2e/gm.ps1) 开独立调试局。启动时可以连做多项操作。

```powershell
$gm = "tools/e2e/gm.ps1"
pwsh -NoProfile -File $gm Start -FirstSkill 10 -Setup 'Warp;Speed 10;Give 2;Beri 500'
pwsh -NoProfile -File $gm Batch 'Ready;Build 10,19;Hp 300;Drop 15'
pwsh -NoProfile -File $gm Build '10,19'
pwsh -NoProfile -File $gm Hp 300
pwsh -NoProfile -File $gm Drop 15
pwsh -NoProfile -File $gm Status
pwsh -NoProfile -File $gm Stop
```

| 动作 | 用途 |
| --- | --- |
| `NextChest`、`NextRevive` | 分别推进到已领取宝箱的下一批、已冻结阵亡的末秒。 |
| `Ready`、`Speed 1..100` | 清空现有冷却，或按倍率换算现有及后续冷却。用 `Speed 1` 恢复正常速度。 |
| `Give 1..28`、`Beri 500`、`Drop 2..18` | 按编号发装备、增加万贝里或触发奖励表指定行。 |
| `Build '10,19'`、`Level 8`、`Hp 300` | 按前置顺序指定技能，或设 1 至 32 级自动补技能。改变等级或技能时回满血，再设当前生命。 |
| `Warp '120,60,270'`、`Status` | 停船后传入海域坐标 X、Z 与朝向。查位置、舰级、技能、弹种、余额和各项冷却。 |
| `Stop` | 退出当前调试会话、核对日志并恢复默认部署。中断后可再次执行。 |

[GM 探针](../tools/e2e/gm_probe.lua) 由工具临时载入 Studio 服务端，调试域为 `m1_contest_gm<12 位十六进制数>`。M1 验收拒收该域。发现问题后，退出调试局并在新验收档用玩家操作重现。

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
- **界面资源**　火炮、鱼雷用 `icon_accessory_14` 和 `icon_accessory_20`，落点用 `icon_goods_auto_aim`。炮口、爆炸、水花、鱼雷尾迹、船尾航迹与护盾分别使用官方特效 2273、1405、2638、500、2246、3290。见[官方资源目录](../common/assets/official_catalog.lua)。
- **旧档迁移**　主档格式 1 → 2。释放租约、重建存储句柄后，进度 7、钻石 275、永久自瞄、关闭偏好、两份钻石商品记录和未知字段均保留。两轮领奖、重复投递、买弹和装配后读回 500 万贝里、50 经验、实心弹。服务端用隔离档生成商店快照，回执为 `M1_PROFILE_SHOP valid=true autoAim=1 packs=2 diamond=275`。实际商品交付另验。
- **隔离交接**　`source=m1_ledger rewards=simulated`。按宝箱第 2 行、买实心弹和两次击沉逐笔入账，余额依次为 300、200、260、320 万贝里。学完 10、19 后为 2 级、0/150 经验。M2 连读两次再重放旧奖励，修订号均为 10。海上争宝、击沉和复活由探针提供事件或直接调用规则，正式主线及换边交接见[准出条件](roadmap.md#双人争宝与反杀验收)。
- **重进建船**　两笔 25% 宝箱经验使本级经验依次为 37.5、75，累计 175。升 3 级选 27 后花 300 万贝里买前桅横帆，余额 20。重放购买仍为修订号 15。降阶和重学后各从读回的隔离档建船，按 0.1 秒位移测得航速分别为 10 和 13，单舷发数分别为 3 和 4，每发伤害 80，装填 5 秒。恢复后的 2 阶船生命上限 700，与客户端预览一致。
- **外观与回收**　单舷炮数依次为 3、4、8、10、10、12、18，单轮雷数为 1、1、1、1、2、2、2。21 次同外观换船、21 次阵亡、14 次实体销毁均已解绑。四向枢轴误差按六位小数记录均为 0，临时船体残留数为 0。此项检查客户端预设和弹道采样，十杀触发与放大后的服务端碰撞另验。

### M1-B2、B4 与 M2 持续效果、三路复活

用单人 PC 和一艘临时靶船复跑。首次选卡和购物走正式按钮。[成长探针](../tools/e2e/m1_progression_probe.lua)只在 Studio 专用测试域提供造档、发奖励和靶船还击。

在 `server/main.lua` 临时设置独立的测试域。把 `sample01` 换成本轮的字母数字编号，重进沿用同一编号。先检查部署计划，应用后确认在线代码三类差异为 0。

```lua
local TEST_GATE_MODE = "test"
local storageScope = {
  mode = TEST_GATE_MODE,
  production = false,
  environment = "studio_test",
  testScope = "m1_progress_sample01",
  dataStoreName = "se_cannon100_m0_profiles",
  reason = "manual_isolated_scope",
}
```

```powershell
$target = "百人海战大乱斗"
pwsh -NoProfile -File tools/e2e/m0_smoke.ps1 -EditorInstance $target -FirstSkill 10 -KeepPlaying -OutDir tmp/m1-selection
& $CLI --editor-instance $target exec --platform server --file tools/e2e/m1_progression_probe.lua
& $CLI --editor-instance $target exec --platform client --file tools/e2e/m1_progression_probe.lua
& $CLI --editor-instance $target exec --platform client --file tools/e2e/m1_shop_probe.lua
```

1. 新档可选 `-FirstSkill 1`、`10` 或 `23`。在 `summary.json` 查 `first_skill.tapped` 和 `selected`。已有首选时直接读回。每次点按前重新查询客户端探针的 `*_px`，用 `input touch <x> <y> --phase tap`。
2. 服务端执行 `return require("server.main").progressProbe.reward("low")` 入账 99 万贝里。点购买后核对拒绝，再将参数改为 `"full"`，追加 201。等余额达到 300 再买实心弹，核对持有状态后手动切弹并关店。
3. 按[双船实弹复跑](#双船实弹复跑)的航线驶到试射点，注入双端交火探针。开店后用服务端的同一 `progressProbe` 调用 `counter(1, false)` 让靶船开火。关店后用 `reward("level")` 发 100 经验。收起选卡，操船开火，再展开选 19。
4. 每条复活路线从试射点开始。用 `prepare(8)` 准备隔离档，等 `write=confirmed`。用 `counter(1, true)` 触发阵亡，在等待期买弹。调用 `reward("inflight")` 模拟阵亡后的在途收益。关店后等倒计时结束或点一次主动复活，核对 `route`、`history`、`nowLeft`、`safeLeft`、`shieldDuration`、`entry` 和 `voyage`。
5. 每局结束前依次调用两端的 `combatProbe.stop()`、客户端的 `shopProbe.stop()` 和服务端的 `progressProbe.stop()`。执行 `play stop --wait-idle`，检查完整日志与地图状态。最后恢复默认入口（`TEST_GATE_MODE = runtime.DEFAULT_TEST_GATE_MODE` 与默认作用域解析）并重新部署。

协议 5。以下隔离档 PC 记录来自 `m1-b2-b4-m2-r2` 至 `r6`。本机回执根目录为 `tmp/swarm-b2-8145288/`。每局的 `steps.jsonl` 记录输入、回执和采样时间，`summary.json` 记录会话与退出检查。各局退出时均为 `FRESH_COMPLETE`，错误和警告均为 0，地图 `dirty=false`，三类代码差异均为 0。

| 构建和会话 | 复跑结果 | 证据 |
| --- | --- | --- |
| r2 `3cfcda7` | 港内选 10。海上受击后升到 2 级，生命从 420/500 变为 520/600，舰体仍为 1 阶。收起面板航行 1 米并开火。再打开选 19，下一轮炮装填从 6 秒变成 5 秒。 | [首选](m1-playtest/skill-first.png)、[升级](m1-playtest/skill-upgrade.png) |
| r2 `3cfcda7` | 链弹减速和点燃各叠 3 层。点损管清空两种效果，首次恢复后为 170，余下 9 次恢复后为 260。 | [效果层数](m1-playtest/skill-effects.png) |
| r2 `5b0e332` | 重进读到技能 10、19，余额 200，已装实心弹。用 8 级隔离档依次验立即、免惩罚、普通复活，各新增 1 条阵亡历史。 | [阵亡选择](m1-playtest/revival-routes.png) |
| r3 `63d380f`、`5e16dd3` | 1 级阵亡开店停在 1 秒，买实心弹后余额 150 降到 50。关店回港，旧船和外观均回收。另一次 2 级普通复活降为 1 级，生命 500，保留技能 10、实心弹和 320 万贝里。出港开火恢复 6 秒装填。 | [回港护盾](m1-playtest/revival-shield.png) |
| r3 `6e6c8e7` | 重进读回上一局阵亡购物的 50 万贝里和两种弹药。隔离候选实测技能 23、24 将上限分别提升至 550、720。技能 11 每跳恢复 15，技能 15 使损管冷却变为 53 秒。技能 2 将鱼雷速度提升到 22 米/秒，技能 6 将装填缩短为 9 秒。 | `r3-shop-reentry/steps.jsonl` |
| r4 `0c42c8d` | 开店期间生命从 500 降到 420。两船接触后玩家剩 270、靶船剩 300。贴住跨过冷却只触发一次，分离到 9.67 米再接触后分别剩 120、100。 | [开店受击](m1-playtest/ammo-under-fire.png)、[技能 1 撞击](m1-playtest/skill-ram.png) |
| r5 `edf11ae` | 余额 99 时拒购。补到 300 后 `op:3` 成交，原号重发和 `op:4` 再买均保留 200，持有列表为 `1,2`。切弹与关店后武器输入数为 0。 | [余额不足](m1-playtest/ammo-low.png)、[已购买](m1-playtest/ammo-owned.png) |
| r5 `edf11ae`、r6 `b9f8a93` | `op:8` 开炮，`op:9` 切弹时 3 发霰弹仍在飞行，装填截止均为 `1798364306.3742`。旧弹每发 40、半径 3 米，`op:10` 每发 80、半径 1 米，靶船生命依次为 500、380、140。重进双端均读回余额 200、持有 `1,2`、装配 2。 | `r5-controls/steps.jsonl`、`r6-reentry/readback.png` |

#### 默认主档回归

恢复默认入口后，r6 会话 `025ba96` 的霰弹命中回执为 `460.0` 和 `420.0`。原脚本按整数字符串匹配，误报了伤害或冷却异常。[双船检查](../tools/e2e/m1_duel.ps1)现按整行舰船记录和逐发目标匹配生命值，兼容小数部分为零的写法。错目标、错序号、`420.1` 和 `4200` 的反例均被拒绝。

会话 `f4b7ef7` 用 `-Duel -Growth -Hulls` 复跑，命中飘字 5 次，弹体生成和移除各 13 发。舰体验收到第 31 项时脚本中断。在同一会话核对原回执后续跑余下 25 项。56 个状态的编号各异，临时对象残留均为 0。三个开关全部通过，退出记录为 `FRESH_COMPLETE`，错误、警告、代码差异均为 0，`dirty=false`。见本机 `r6-combined/summary.json`。

#### 8 级复活对照

r2 会话 `5b0e332` 和 r6 会话 `b9f8a93` 均跑过三路。每路从 8 级 75/450 经验、150 万贝里、两类复活各 1 次开始。隔离档提供次数，靶船触发阵亡。等待期花 100 万贝里，探针模拟一笔 50 经验和 60 万贝里的在途收益。三路复活后均持实心弹、余额 110、满血，首次出船护盾 5 秒。平台扣款、真实跨服和双账号击沉收益另验。

| 路线 | 等级与经验 | 技能与候选 | 舰体与单舷发数 | 剩余次数（立即、免惩罚） |
| --- | --- | --- | --- | --- |
| 普通 | 7 级 50/400 | 移除 28，候选含 28 | 2 阶 4 发 | 1、1 |
| 立即 | 7 级 50/400 | 移除 28，候选含 28 | 2 阶 4 发 | 0、1 |
| 免惩罚 | 8 级 125/450 | 保留 7 项技能与候选 1、2、6 | 3 阶 8 发 | 1、0 |

r6 会话 `b9f8a93` 的立即复活请求为 `op:5`。结算后再为同一阵亡模拟交付 1 次立即复活。重放旧请求，回执仍为 0 次，当前主档为 1 次。重放前后修订号均为 34，历史只有 1 条，`mutated=false`。

#### 720 组离线重放

在仓库根用 PowerShell 7 执行。每组使用独立存储夹具，调用生产代码 `profile_store`、`growth_ledger` 和 `revival`。

```powershell
New-Item -ItemType Directory -Force tmp | Out-Null
@'
local replay = require("tests.support.m2_revive_replay")
local result = replay.run_all()
print(replay.format_summary(result))
local file = assert(io.open("tmp/revival-720.csv", "wb"))
assert(file:write(replay.format_csv_rows(result), "\n"))
assert(file:close())
assert(result.total == 720 and result.failed == 0)
'@ | lua -
```

普通到期、立即、免惩罚、开店买弹、在途收益共有 120 种顺序。每种在第 0 至 5 个事件后切换写入者。720 组全部通过，每组仅一条历史、一次结算，三路各 240 组。A 结算 540 组，B 结算 180 组。待结算时实际开店和关店共检查 432 次，C 接管后拒绝旧写入者 1,440 次。逐组结果见本机 `tmp/swarm-b2-8145288/revival-720.csv`。

## M1-B3、B5、B6 争宝、击沉与普通复活

### 隔离双档复跑

本节保留 B 阶段的调试步骤和历史回执。当前争宝、购物、击沉和奖励复跑以[统一验收](#m1-统一验收)为准。

单人 PC 走正常入口。甲是本地玩家，乙由[争夺探针](../tools/e2e/m1_contest_probe.lua)通过 `bot_runner` 入场。用独立的 Studio 测试域，在 `server/main.lua` 临时设置 `TEST_GATE_MODE = "test"` 与隔离 `storageScope`（`environment = "studio_test"`、`testScope = "m1_contest_sample01"`、`production = false`）。新场景换一个字母数字后缀，重进沿用原后缀。检查部署计划，应用后核对 `editor_verified=true`、地图和代码差异。

```powershell
$target = "百人海战大乱斗"
pwsh -NoProfile -File tools/e2e/m0_smoke.ps1 -EditorInstance $target -FirstSkill 10 -KeepPlaying -OutDir tmp/m1-contest
& $CLI --editor-instance $target exec --platform server --file tools/e2e/m1_contest_probe.lua
& $CLI --editor-instance $target exec --platform client --file tools/e2e/m1_contest_probe.lua
& $CLI --editor-instance $target exec --platform client --file tools/e2e/m1_weapon_probe.lua
& $CLI --editor-instance $target exec --platform client --file tools/e2e/m1_shop_probe.lua
```

以下调用在相应端用 `return require("server.main").contestProbe.read("B")` 这样的表达式执行，客户端改为 `client.main`。等乙 `hull=true`。区域对象只按视距下发。按当次探针的 `*_px` 点正式按钮。服务端 `writes()` 按提交顺序列出账号、类型、操作号、结果、修订号、万贝里和四分之一经验数。调用 `verify()` 后轮询 `fresh`，直到两档均返回。探针的 `roll("bottle", 61)` 可把移船途中碰到的瓶子固定为治疗，避免改变账面。

1. **争夺与刷新**　服务端 `duel()` 摆好相距 30.65 米的射位。等有瓶后用 `bottle("B", 1)` 把一只现有瓶移到乙的船体处。用 `roll("chest", 1)` 固定宝箱抽数，`island()` 让两船斜对岛心。点甲的鱼雷，核对宝箱仍在。甲点炮后立即让乙 `fire()`、`replay()`。核对 `claim`、`pickupId`、`chestModel` 和两档余额。用 `island(true)` 交换射位，等 `chestAt` 到上次 `pickupAt + 180` 再让乙先打。满 50 瓶时核对 `bottleAt=nil`，拾取后读回补瓶时间和新批号。
2. **击沉与断点**　在 `duel()` 射位用 `hp("B", 40)` 准备残血。先 `interrupt("kill_death_confirm")` 再点甲的炮，随后依次改拦 `kill_credit`、`kill_receipt`，每步回读两档，最后 `interrupt()` 放行。第二次出船等乙护盾结束再试 `interrupt("kill_credit", true)`，模拟写后丢回包。重放原请求，核对同一次阵亡与一次收益。客户端用 `remember()` 保存旧船输入，复活后 `replay_control()` 验证旧输入失效。
3. **购物与泊位**　独立新档先 `fund_shop()` 给甲 150 万贝里，`duel()`、`hp("A", 40)`、`fire()`、`replay()`。从阵亡面板开店，等剩余 1 秒买实心弹，客户端 `replay_purchase()`，关店并重进复核。另一次阵亡时先 `hold_berths()`，等惩罚已结算、`hull=false` 后 `release_berths(true)`。核对 `failedSpawn`、`spawned`、`shieldDuration` 和可操控船数。
4. **效果与经验**　`bottle("A", n)` 的第二个参数是 1～100 的抽数。用 41、51、61、91 依次验证复活盾重叠、冲刺加速、治疗和封印。两船在港外相距 30.65 米时用 `bottle("B", 71)`，再 `place("A", 181.5, 0, 270)` 测甲入港。调用 `duel()` 回到港外，再用 `drift(true)` 限定无解候选，`drift(false)` 加入合法落点。另以 2 级甲 `roll("chest", 91)` 连开两批，核对每次 150 个四分之一经验单位。
5. **退出**　依次调用客户端与服务端 `contestProbe.stop()`，等乙清理完成。停掉客户端 `shopProbe`、`weaponProbe`，执行 `play stop --wait-idle` 并核对日志、地图与代码。最后恢复默认入口并重新部署。

### 双档和画面回执

协议 6，构建 `m1-b3-b5-b6-r2` 至 `r6`。隔离档的每局操作、回读和截图放在本机 `tmp/swarm-b3-b6-6c0b5ba/<场景>/`。按 `steps.jsonl` 与 `summary.json` 中的会话对齐。射位、残血、抽数与写入中断由探针控制，武器、判定、入账和出船走运行时路径。

| 场景与会话 | 核对结果 | 画面 |
| --- | --- | --- |
| `double-write` · `6bc44fb` | 同一阵亡依次读到甲登记、乙待发、甲到账、乙确认。甲修订 7 → 8，余额 0 → 60，经验 0 → 50。乙待发和确认分别为修订 6、7。第二笔写后丢回包，最终甲 120 万贝里、2 级、两连杀。 | `double-write/steps.jsonl` |
| `return-kill` · `63e7e2d` | 2 级甲重进后连杀归零，乙反杀得 70 万贝里和 75 经验。另用两艘残血船同场发炮、发雷，故障挂起两笔收益，普通复活后放行。甲阵亡前的 50 经验清零，乙余雷的 50 经验保留，两档各增 60 万贝里。 | [待核对](m1-playtest/kill-pending.png)、[已到账](m1-playtest/kill-credit.png) |
| `shop-hold` · `ce69b26`、`shop-back` · `a70777a` | 阵亡开店跨过截止时刻仍停在 1 秒。买实心弹和原号重发后只扣 100 万贝里，关店后回港。重进仍持实心弹、余额 50、阵亡历史 1 条。第二次复活先等泊位，释放后首次建船失败，约 1.02 秒后成功，新船护盾从成功时起算 5 秒。 | [末秒购物](m1-playtest/respawn-shop.png)、[建船重试](m1-playtest/respawn-retry.png) |
| `island-a` · `c635cc2` | 甲得第 2 行 300 万贝里，乙得第 11 行 50。甲买弹、两次击沉后为 2 级 520/600，余额 320，赏金 120。乙反杀得 105 万贝里和 75 经验，余额 155。甲等 20 秒，原入场的出船号 1 → 5，满血 500，0/100，保留技能 10、实心弹和 320，移除 19，炮装填恢复 6 秒。 | [入账](m1-playtest/chest-credit.png)、[普通复活](m1-playtest/return-20.png) |
| 同局换位 | 宝箱从 `1798371915.9883` 命中到 `1798372095.9883` 刷新恰好 180 秒。乙先开新批得 300，甲保持 320。瓶第 60 批满 50 后暂停，拾取后视野内模型 7 → 6，第 61 批于 5 秒后补回。截图中是 r3 原尺寸漂流瓶，r4 起按实机视距缩放。 | [刷新](m1-playtest/chest-respawn.png)、[换边开箱](m1-playtest/chest-swap.png) |
| 同局效果 | 两盾取最晚截止。生命 355 → 455，冲刺加速同开倍率 2，中风暴降到 1，入港清除后回到 2。无解迷航保留 (120, 60)，有解到 (60, 100)。封印期炮、雷均拒绝，10 秒后开炮使乙 500 → 420。 | [护盾](m1-playtest/bottle-shield.png)、[风暴](m1-playtest/bottle-storm.png) |
| `chest-xp` · `d0fd9c7` | 双杀时赏格 105、本局赏金 120。2 级两批第 9 行宝箱各得 37.5，均用原批次重放，主档读回 75/150，累计经验 175。瓶子移至前方 8 米后可见，拾取生命符后 345/600 → 465/600，封印期冲刺、发雷和开炮均被拒绝。 | [双杀](m1-playtest/kill-streak.png)、[第二只经验箱](m1-playtest/chest-xp.png)、[漂流瓶](m1-playtest/bottle-ready.png)、[封印](m1-playtest/bottle-seal.png) |
| `gem-shop` · `3fa3c5a`、`gem-back` · `0331d54` | 抽数 76 命中第 7 行，宝箱入账 100 钻石，商店同步刷新。阵亡期购弹并重进后，回读钻石 100、万贝里 50、实心弹和一条阵亡史。再次等泊并重试建船，确认新船护盾 5 秒。封印到期后开炮，乙生命 600 → 520，风暴倍率 0.5，入港后为 1。 | [钻石到账](m1-playtest/chest-diamonds.png) |
| `gap-leave-r6` · `c8dbc2a` | 甲丢弃含乙拾瓶的区域版本 4，按已应用版本 3 补发。归属只显示一次。乙第 11 行奖励在线写入受阻 16 次，离场首次补写也受阻。恢复后原批次入账一次，释放租约，待写与未决均为 0。乙重进读回 50 万贝里。 | [补回对手归属](m1-playtest/recovered-claim.png) |
| 同局阵亡购物 | 甲先拾第 11、12 行，余额为 150 万贝里。乙击沉甲后获得 60 万贝里与 50 经验，余额 110。甲开店停在最后 1 秒，购弹、重发、关店。入场号仍为 1，出船号由 1 变为 4。主档只记一次阵亡，持有实心弹、余额 50，新船满血且护盾 5 秒。 | [满血回港](m1-playtest/new-hull.png) |

以上 9 局退出均为 `FRESH_COMPLETE`，错误和警告均为 0，地图 `dirty=false`，三类代码差异均为 0。恢复默认档并部署 `r6` 后，PC 冒烟会话 `e27dea1` 通过。`m1_sync.ps1` 的回执 `default-r6/sync/fa57a6be61834f629bee5f820039b7d2.json` 显示双端各一个监听，港内开火返回 `in_harbor`，同号补发各收一次，版本由 3 升至 4。该局退出同样通过。

丢包与写入中断使用隔离域内的临时注入，具体调用见本机 `gap-leave-r6/steps.jsonl`。离线用 [区域同步用例](../tests/unit/se_cannon100/combat_sync_test.lua) 复跑同号补发、超时和换船，用 [主档入口用例](../tests/unit/se_cannon100/integration/progression_runtime_test.lua) 复跑离场、关服与写后丢回包。补发只覆盖同一连接和航次最近 10 秒的可见领取，最多 64 条。离场补写耗尽关服等待时间后，主档服务按原操作号记录未决项。

两池 1～100 的全部取值与同刻争夺轮换见[拾取规则用例](../tests/unit/se_cannon100/m1_pickup_rules_test.lua)和[战斗用例](../tests/unit/se_cannon100/m1_pickup_battle_test.lua)。[击沉回归](../tests/unit/se_cannon100/m1_kill_coordinator_test.lua)覆盖断点和迟到补账。M2 三路复活重放 720 组全过，逐组记录在本机 `tmp/swarm-b3-b6-6c0b5ba/revival-720.csv`。

## M1-B7 自主机器人与七步剧本

### 争宝七步

在 [隔离双档复跑](#隔离双档复跑) 的新测试域部署。用未写过检查点的输出目录。开局会校验主档、入场与出船编号，任一步失败会保留最近一次通过的 `summary.json`。

```powershell
pwsh -NoProfile -File tools/e2e/m0_smoke.ps1 -EditorInstance "百人海战大乱斗" -Contest -OutDir tmp/m1-b7-story
```

[七步脚本](../tools/e2e/m1_contest.ps1) 点击首选、商店、武器和升级选项，用 WASD 驶离西北门。[航行探针](../tools/e2e/m1_story_probe.lua) 在后续航段给甲的客户端摇杆映射与乙的操船接口提供方向和油门，把第一只可控漂流瓶放在航线交点，固定奖励抽数，记录双方齐射与致命时刻。每一步留存甲、乙和 PC 快照、写入编号、余额前后值、截图和恢复条件。

第七步直接回读双档，单独写出 `step7.json`，内含两次阵亡编号和末步快照。留给 M2 的域在此退出并封存。两条反杀分支各用一个新域重跑。离场前分支加 `-KeepPlaying`，等脚本还原输入与抽数后在同一局继续。测完调用服务端 `contestProbe.stop()`，等 `clean=true` 后执行 `play stop --wait-idle`。离场后分支在新会话沿用它自己的域。中断后先按 `summary.json` 的 `phase`、`steps`、`deaths` 核对最后成功的操作和当前主档。仍在同局的未决请求沿用原号重试，重建七步换新域和新目录。

构建 `m1-b7-r1`，会话 `b559203`，回执目录 `tmp/swarm-b7-c2-40766e3/b7-story-b/`。两船首选 10，满血 500。乙先拾第 11 行得 50 万贝里，甲先开炮约 0.166 秒，领第 2 行宝箱 300 万贝里。PC 显示两次归属，宝箱模型回收，下一批在领取后 180 秒刷新。买弹原号重交后余额 200，切弹沿用原装填。两发霰弹使甲 500 → 460 → 420。

第一次击沉后甲 50/100、余额 260。第二次击沉后从 2、6、19 中选 19，甲升至 2 级、0/150、520/600、余额 320、赏金 120、连杀 2、赏格 105，火炮装填 5 秒。乙两次复活截止均为致命命中后 15 秒，新船护盾各 5 秒。回读甲修订 22，持实心弹、技能 10 和 19，已收两笔。乙修订 23，余额 50，两次阵亡和两笔已确认待发。清理后仅剩 PC 一船一泊位。退出 `FRESH_COMPLETE`，零错误、零警告，地图干净，三类代码差异为零。

### 自主模式

在全新隔离域将 `server/main.lua` 中的 `TEST_GATE_MODE` 设为 `"test"`（Studio 隔离作用域才会开放测试入口），保持 `LOCAL_BOT_AUTO_MODE = "autonomous"`。按隔离双档流程部署，用 `-FirstSkill 10 -KeepPlaying` 启动。在服务端加载 [自主探针](../tools/e2e/m1_autonomous_probe.lua)，它会接管主入口已创建的 `auto_1`。用 `return require("server.main").autonomousProbe.read()` 查看射位、目标、开火、受击与复活计数。

1. 调用 `passive()`，让玩家留在港内。查看机器人自动选 10、出港、开箱和拾瓶。可用 `require("server.rules.pickups").set_roll(require("server.main").runtime.pickups, "bottle", 1)` 固定下一次拾瓶奖励。核对 `sessionsByAccount.bot_auto_1.combat.pickup` 与 `growth.balance`。
2. 将玩家船驶到机器人 70 米内的开阔水域，调用 `engage(88)`。追击到 16 米内时，让玩家用火炮与鱼雷反击。实测把玩家船摆在机器人侧方约 38 米处，客户端按复制到的船体中心提交拖瞄请求，机器人自主寻路、瞄准、开火。
3. 核对 `sinks`、`respawns` 和新航次，调用 `stop()` 后轮询 `read()` 至 `residualClean=true`。退出试玩，恢复默认主档和 `TEST_GATE_MODE = runtime.DEFAULT_TEST_GATE_MODE` 并重新部署。

`tmp/swarm-b7-c2-40766e3/b7-auto-main/`（`ed80ef1`）与 `b7-auto-final/`（`016d612`）均完成出港、寻宝、拾瓶、追击和复活，退出 `FRESH_COMPLETE`，零错误、零警告，地图干净，三类代码差异为零。后者构建 `m1-b7-c1-r5`，第 2 行宝箱后余额 300，第 11 行漂流瓶后 350。交火中机器人生命 500 → 280 → 160 → 0，普通复活后 `voyage:3` 满血出港。航行中停用自主模式，`isMoving` 当场由真变假。清理后只剩 PC 的一船、一泊位、一份监听。见 `steps.jsonl`、`chase.png`、`wounded.png`、`sunk.png`。

## M1-C1 永久自瞄与两件样品

### 隔离档复跑

当前执行 `-Only AimBack` 和 `-Only Gems`。以下为 C1 的调试记录。

用[隔离双档复跑](#隔离双档复跑)的独立域和 `-KeepPlaying` 入口，依次加载双端 `m1_contest_probe.lua`、客户端 `m1_weapon_probe.lua` 和双端 [自瞄探针](../tools/e2e/m1_auto_aim_probe.lua)。在相应端用 `return require("server.main").autoAimProbe.read()` 或 `return require("client.main").autoAimProbe.read()` 读状态。写入和回读用服务端调用，每次等 `poll()` 结束再继续。

1. 在新档点 `toggle_px`，查看客户端 `trace()`。服务端 `inject_auto_aim()` 通过永久道具账本模拟持有，读回后再次点击开关。按当前屏幕回报的按钮中心操作。
2. 关闭时用 `place("A",120,60,270)` 与 `place("B",80,60,90)` 摆位，开启后查看 `trace(8)` 和乙的生命。移乙入港，等两件武器装填完。让目标在手动火炮送达当步进入射程，比较两条受理记录的 `now`。可在 [离线战斗用例](../tests/unit/se_cannon100/auto_aim_combat_test.lua) 重放同一步、等距目标、树干、门线与失联。
3. 关闭开关。依次 `diamond_step(1)`、`diamond_step(2)`，两次 `spend_diamonds(100,"c1_spend_1")`，再 `read_back()`。先停双端自瞄探针，随后按争夺流程清理并退出。沿用同一隔离域重进，重新挂探针并回读。
4. 另开全新域跑 `diamond_sequence()`。等 `pass=true`，查 `contestProbe.writes()` 的五笔累计入账、第六份拒绝和扣款记录。清理后恢复默认主档再部署。

### 实测回执

证据目录 `tmp/swarm-b7-c2-40766e3/`。构建 `m1-b7-c1-r2`、`r3`、`r4`。四局退出均为 `FRESH_COMPLETE`，零错误与警告，地图干净，三类代码差异为零。

| 会话 | 操作和结果 |
| --- | --- |
| `c1-aim-a` · `468688f` | 未持有点按返回 `entitlement_not_owned`，另发开启请求后服务端仍关闭。隔离解锁后 40 米仅发鱼雷，乙 500 → 400。用一次性监听在收到正式火炮点按的物理步回读前把乙置于 24 米处。时间 `1798379352.997` 同时受理手动炮 `op:2` 与自动雷，齐射号 2、3。下一轮自动炮在 6.006 秒后受理。目标持盾与甲被封印时均停火。关自瞄后领取两份，消费 100 并同号重放，主档剩 100。 |
| `c1-back` · `5d5839d` | 同域重新进场，永久自瞄仍持有、开关关闭、已记 2 份、余额 100。点核对后在客户端暂留一份商店同步，界面显示核对中，放行后恢复已拥有。 |
| `c1-gems` · `44053a2` | 累计 0、1、1、2、1、2 依次增加 0、100、0、100、0、0。累计至 5 份共 500 钻石，第 6 份返回 `limit_reached_blocked`，花完再读 6、5、2、1 均增加 0。主档与 PC 余额均为 0，已计份数 5。 |
| `c1-final` · `5779b19` | 重进用新客户端运行号的 `op:1` 开启。在 `1798380317.143` 同步受理手动炮 `op:2` 与自动雷，个人快照带回两份装填截止。`op:3` 再次关闭，余额 100。 |

两件样品使用隔离依据。[目录](../common/m0/catalog.lua)三套环境的 `rawId`、`productId`、`commodityId` 为空，`commodityInfos` 无映射。真实购买和回调待绑定后核对消耗方式、永久及单次限购、`CommodityNum`、跨局累计份数、`GoodsPurchaseCompleted` 与 `CommodityObtain` 的触发和携入标记。

## M1-C2 中途加入、在途弹互杀与断线重进

构建 `m1-c2-r5`，游戏代码 `f73cb0c`，协议 6。在 SE Studio 用一台 PC 和一名服务端机器人进行隔离档联测。中途加入、互杀、离场、购物各用一个独立域，重进沿用原域。失联和接回由探针触发游戏的连接处理方法，正式重进另开试玩会话。

### 中途加入复跑

从[统一验收](#m1-统一验收)选 `-Only Join`。脚本在临时部署副本开启自主机器人，暂存 PC 首包。等机器人按规则开箱到账后再让 PC 进入。两船驶到指定观察海域，PC 横穿视距边缘。比对同一齐射在服务端入视、客户端接收和首帧绘制时的进度。用[验收快进](#验收快进)推进到首批领取后的第 180 秒，核对正式刷新时刻与下一批模型。

### 互杀和接回复跑

选 `-Only Mutual` 或 `-Only Leave`。两船各从漂流瓶领 100 万贝里，互射一轮霰弹和三枚鱼雷，从 500 生命打到 80。双方买实心弹、重发购买并切弹，余额均为 0。甲点炮，乙约 0.25 秒后回击，两船均用 1 级的三发齐射。

- 互杀局按阵亡确认、到账前和到账后丢回包三个位置注入故障。复活后重放四笔旧账，对照修订和最终余额。
- 离场局在乙沉船后的下一物理步让乙离场，核对在途弹回收与乙的阵亡记录。
- C2 时的断线和接回步骤见提交 `8f9f5b1` 的本节。下表保存当时调试构建的观测。当前准出证据见[统一验收](#m1-统一验收)。

### 中途加入与双档回执

本机 `tmp/swarm-b7-c2-40766e3/c2-r5-*/` 保存各局 `summary.json`、`closed-trace.json` 和原图，九局隔离试玩另有 `steps.jsonl`。表中十局退出均为 `FRESH_COMPLETE`，错误、警告和三类代码差异均为零，地图干净。

| 目录后缀与会话 | 回读和画面 |
| --- | --- |
| `mid` · `abb461e` | 机器人领取 `:chest:1:1` 并到账后 PC 才登记。首次入场的区域中宝箱数为 0，归属为空。自领取起 180 秒后，区域对象与模型均为 `:chest:1:2`。见[首次入场](m1-playtest/c2-joined.png)、[第二批刷新](m1-playtest/c2-next-chest.png)。 |
| 同局 `salvo:2` | `1798386520.06` 开炮，满程 1.25 秒，0.497 秒后入视。服务端进度 39.79%，首枚弹首次绘制位置 39.99%。三发在飞，炮口闪光 0 次。落水后重拉两次，累计生成 3 枚、落水 3 次、残弹 0。 |
| `duel` · `4c1e2b7` | 双方 1 级、80 生命、零经验和余额，各一枚实心弹。乙于 `1798385666.4422` 沉没，余弹在 0.2645 秒后击沉甲。两档各得 60 万贝里。甲先击沉后受罚，复活后 0/100。乙先阵亡后击沉，复活后 50/100。各一条阵亡史、5 秒护盾。见[复活画面](m1-playtest/c2-mutual.png)。 |
| `back` · `28a70f3` | 互杀首笔到账写后丢回包。同域重进后两笔到账和两笔回执均返回 `replay`，前后修订号甲 20、乙 17。两个阵亡编号、断点和主档见[双档账本](m1-playtest/c2-ledger.json)。其中 `xp` 按经验计，写入日志末列按四分之一经验计。 |
| `leave` · `743fa0f` | 乙沉船 32 毫秒后离场。余弹及私有发射记录被回收，甲仍有 80 生命。同域重进读到甲 60 万贝里、50 经验，乙回执已确认。 |
| `relay` · `d6af811` | 原船失联时位移为 0，自瞄开火 0 次，受击 500 → 260。接回保留原船，恢复自瞄。再次失联后被击沉，接回时连接代次为 3，[阵亡面板](m1-playtest/c2-relay-death.png)显示 14 秒。等泊时已写入 `voyage:4`，尚未建船。 |
| `spawn` · `015f1a8`、`after` · `383ffd7` | 首次重进按原 `voyage:4` 建船，旧输入前后均为 `seq=0`、泊位 `(181.5,0)`。再次重进读回同一条记录，建船和护盾截止分别为 `1798386076.0168`、`1798386081.0168`。 |
| `shop` · `fd2d186`、`shop-back` · `05e3727` | 旧入场、旧代次及无代次包携带版本 2048，商店仍跟随本人入场，接回后版本 6、钻石 0。阵亡买弹 150 → 50 万贝里，重发只扣一次。[店内接回](m1-playtest/c2-relay-shop.png)仍为实心弹和 50 万贝里，重进读到同一装配及一条阵亡史。 |
| `default` · `8e173f9` | 恢复默认主档并关闭测试开关。正常入口双端入场、航次一致，首屏可见 500/500 生命与绕岛进度 10。 |

`duel` 的接回复测中，原连接最后序号 7，新连接从 1 起步，同船移动 4.67 米。重交旧控制包后船位与序号均保持。角色晚到与重建见[战斗 HUD 回归](../tests/unit/se_cannon100/integration/combat_hud_test.lua)，乱序、漏包与视距见[区域同步回归](../tests/unit/se_cannon100/combat_sync_test.lua)，双档八处断点见[互杀回归](../tests/unit/se_cannon100/m1_mutual_runtime_test.lua)。[三路复活](#720-组离线重放)重放 720 组全部通过，逐组记录在本机 `tmp/swarm-b7-c2-40766e3/c2-revival-720.csv`。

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
