# M1 到 M2 交接

#41 M1-C3 的代码交接以 `8f9f5b16b4220b4504657a5dc75c18ab321e97ba` 为基线。本文说明实际主档和阵亡记录的形状、两种反杀分支留下的档案、M2 续读入口、8/32/64/100 艘负载参数与现有机器人启动边界。本轮只在独立工作树写入纯 Lua 离线测试和本文档，没有操作编辑器、宿主或远端，也没有实现 M2 负载。

## 证据状态

| 证据 | 状态 | 边界 |
| --- | --- | --- |
| 本轮 `tests/unit/se_cannon100/m1_c3_handoff_test.lua` | 离线实测通过 | 使用仓库的纯 Lua 宿主替身、正式炮击、击沉协调、离场恢复和 `profile_store`。不代替 PC 试玩、画面检查或真实 DataStore 回执。 |
| `docs/playtest.md` 的 M1-B7、M1-C1、M1-C2 记录 | 仓库已有实机记录 | 可引用其中七步末态、两件样品和互杀恢复结果。它们不是本轮重跑，也不构成本轮 M1-C3 全项已验收。 |
| `tools/e2e/m2_growth_probe.lua` | 仓库已有 M2 过渡探针 | 在隔离存储中自行用规则构造 M1 逐笔账本，再验证 M2 连读两次、旧奖励重放、升阶买帆和重进。不是读取 M1-B7 实际封存域后再交给正常玩法入口的完整续测。 |
| M1-C3 实机 | 待主线程执行并补回执 | PC 操作乙换边、第 7 与第 8 步两次反杀、四项专项、完整视觉清理和最终 M1 准出均不能由本轮离线结果代替。 |
| 8/32/64/100 艘负载 | 未实现、未运行 | 仓库当前没有分档加载器或批量满阶档案入口。下表是路线图目标参数，不是已通过的压测结果。 |

本轮离线命令与结果如下，均在本文交接基线的独立工作树根执行。

| 命令 | 结果 |
| --- | --- |
| `lua tools/cli.lua test fast --compact` | 535 成功，0 失败、错误或待定 |
| `lua tools/cli.lua test game --compact` | 548 成功，0 失败、错误或待定 |
| `lua tools/cli.lua test full --compact` | 707 成功，0 失败、错误或待定 |
| `lua tools/cli.lua emmylua` | 门禁通过，0 条基线外诊断 |
| `luac -p tests/unit/se_cannon100/m1_c3_handoff_test.lua` | 通过 |
| `luacheck . --no-color --codes` | 225 个文件，0 警告、0 错误 |
| `git diff --check` | 通过 |

本轮没有修改 `.ps1`，PowerShell Parser 核验不适用。

实机回执由主线程在实际完成后填写，本文不预填结果。

| 项目 | 待填内容 |
| --- | --- |
| 代码提交 | `<提交完整 SHA>` |
| 双端构建版本 | `<构建版本>` |
| 换边、离场前反杀、重进后反杀会话编号 | `<运行编号>` |
| 反杀与恢复归档目录 | `<归档路径>` |
| 换边归档目录 | `<归档路径>` |
| 四项专项归档目录 | `<归档路径>` |
| 分档负载构建、会话与归档目录 | `<运行编号>`、`<归档路径>` |

## 真实主档

主档定义在 [`profile_schema.lua`](../server/rules/profile_schema.lua)。当前 `SCHEMA_VERSION = 2`，M1 和 M2 读取同一个 `profile_store` 记录，不另建 M2 简化档。

```lua
{
  schemaVersion = 2,
  revision = 1, -- 每次实际提交递增，重复业务操作不递增
  accountKey = "alpha", -- 机器人正常带 bot_ 前缀
  actorKind = "player", -- 本地机器人为 "local_bot"
  storageKey = "alpha", -- 机器人沿用 bot_ 前缀，必要时编码为 enc_ 十六进制
  isolation = {
    mapId = "...", environment = "...", dataStoreName = "...",
    testScope = "...", testAccountAlias = "...",
  },
  lease = {
    ownerId = "...", -- 正常释放后可缺省
    epoch = 1,
    expiresAtSeconds = 0, -- 正常释放后为 0
    acquiredAtSeconds = 0, renewedAtSeconds = 0,
    releasedAtSeconds = nil, -- 正常释放时写入
  },
  testProgress = 0,
  processedOps = {
    [opId] = {
      opId = "...", opType = "...", appliedAtRevision = 2, appliedAtSeconds = 0,
      result = { --[[ 该业务事件已提交的回执；具体字段随事件变化 ]] },
    },
  },
  growth = { level = 2, xpQuarters = 0, skills = { 10, 19 }, choices = {} },
  wallet = { diamondBalance = 0, beriBalance = 320 }, -- 万贝里和钻石
  reviveCounts = { revive_now = 0, revive_safe = 0 },
  equipment = { owned = { 1, 2, 6, 14, 20 }, ammoId = 2 },
  deathHistory = {}, -- 只保存已结算阵亡，见下节
  reconciliation = {
    incomingKills = {}, -- 本档击沉别人后的线索和到账记录
    outgoingDeaths = {}, -- 本档阵亡后对收款人的确认和回执
  },
  entitlements = {
    autoAimOwned = false, autoAimEnabled = false,
    creditedCounts = {}, deliveryEvidence = {},
    pendingVerifications = {}, revocationRecords = {}, pendingReconcile = false,
  },
  pendingDeath = nil, -- 等待复活时存在，见下节
  revivalSpawn = nil, -- 最近一次已提交复活建船记录，成功后保留
}
```

`equipment.owned` 是有序、去重的物品编号序列，购买后按编号升序保存。默认拥有 `{ 1, 6, 14, 20 }`，花 100 万贝里购入实心弹 2 后为 `{ 1, 2, 6, 14, 20 }`，`ammoId = 2`。`processedOps` 是以操作编号为键的持久回执表，不能在新版本读档时丢弃。`equipment.skinKey`、`growth` 的未知元数据、`processedOps` 的结果及主档未知字段均不能因 M2 升级而清除。

SE 从 DataStore 读回的非空数组可能带 `__count`，数值整数可能是浮点形式。`profile_schema.upgrade_profile` 只在校验后归一化已知序列和整数字段，保留未知对象和未知字段。M2 必须继续经 `profile_store` 或同一 `upgrade_profile` 入口读档，不能自行假定 `__count` 不存在。

### 第 7 步的实际末态

下表是本轮离线路径确认的持久档和局内数值。仓库已有 M1-B7 实机结果见 [`playtest.md`](playtest.md#争宝七步)，两边的成长、余额、装备和账本数值一致。实机甲在升级前受过伤，因此当时 HUD 为 520/600，本轮离线从满血升级显示 600/600；生命是局内投影，不属于持久档差异。真实运行编号和归档由主线程在本文首表补填。

| 字段 | 甲，Lv2 并学会 19 | 乙，两次普通复活后 |
| --- | --- | --- |
| `growth` | `level=2, xpQuarters=0, skills={10,19}, choices={}`，即 0/150 经验 | `level=1, xpQuarters=0, skills={10}, choices={}` |
| `wallet.beriBalance` | 320 | 50 |
| `equipment` | `owned={1,2,6,14,20}, ammoId=2` | 默认装配，实心弹只由甲购买 |
| 当前局内战斗投影 | 本轮生命 600/600，连杀 2，本局累计赏金 120，当前赏格 105 | 已再次普通复活，仍为 1 级 |
| `deathHistory` | 空 | 两条 `normal` 已结算阵亡 |
| `reconciliation.incomingKills` | 两条 `credited`，各 60 万贝里和 75 经验 | 空 |
| `reconciliation.outgoingDeaths` | 空 | 两条 `confirmed`，各 60 万贝里和 75 经验 |
| `pendingDeath` | 本步结束时不存在 | 本步结束时不存在 |

`growth.xpQuarters` 以四分之一经验为单位，`xpQuarters = 300` 表示 75 经验。`combat.growth.experience` 和 `balance` 是服务端给会话的投影，持久档仍以 `growth.xpQuarters` 和 `wallet.beriBalance` 为准。连杀、当前赏格、本局累计赏金和当前生命是局内投影，不在主档另设独立字段；重新入场从主档重建。

封存给 M2 的干净续测域应取上表的第 7 步末态。本轮测试用正式炮击、击沉四步协调、两次真实普通复活和账本选卡构造该态。选卡由固定抽卡序列把二级候选固定为 `{2, 6, 19}`，没有改账或直接写余额。

## 阵亡与复活记录

裁定遵循 [ADR-0004](adr/0004-death-and-revival-settlement.md)。命中时冻结死亡时刻的成长、连杀与赏格，复活到点后按原 `deathId` 只结算一次惩罚，再计入等待中采购及阵亡后合法收益。

### `pendingDeath`

乙在致命命中后、复活前，或甲被反杀后，主档带有如下形状。甲的 `growthSnapshot` 为 2 级、`skills={10,19}`；乙为 1 级、`skills={10}`。

```lua
pendingDeath = {
  deathId = "<voyageId>:death", status = "pending", hitOrder = 1,
  voyageId = "<旧 voyageId>", entryId = "<当前 entryId>",
  level = 2, xpQuarters = 0, skills = { 10, 19 }, choices = {},
  growthSnapshot = { level = 2, xpQuarters = 0, skills = { 10, 19 }, choices = {} },
  frozenAtSeconds = 100.0, reviveAtSeconds = 119.935,
  remainingSeconds = 19.935, timerAnchorSeconds = 100.0,
  pauseReasons = {}, -- 死亡待结、商店或离线等暂停原因以布尔键保存
  frozenBounty = 105, -- 命中时按 victimLevel 与 victimStreak 冻结
  postDeathRewards = {}, -- 惩罚前暂存的阵亡后收益，复活时补入
}
```

普通复活的 20 秒从致命命中 `event.time` 起算，`battle.lua` 写 `death.reviveAt = event.time + 10 + 5 * level`，`revival_flow.lua` 把同一截止时间交给 `growth_ledger.lua` 的 `freeze_death`。`frozenAtSeconds` 是冻结写入实际提交时间，可能略晚于致命命中，因此 `reviveAtSeconds - frozenAtSeconds` 可以略小于 20 秒，不能把它当成另一个固定延迟。本轮测试同时核对命中时刻加 20 秒、账本截止时间完全一致、`remainingSeconds` 与两时间差一致，以及冻结时刻不早于命中且不晚于结算写入。甲为 2 级时得到 20 秒，乙为 1 级时为 15 秒。

等待期间商店暂停、写档后断线重进等路径会通过 `pauseReasons`、`pausedAtSeconds` 和 `timerAnchorSeconds` 续计。普通复活走 `normal`，需要倒计时到点且无暂停。M2 的 `revive_now` 与 `revive_safe` 沿用同一 `pendingDeath`，不是新建第二套阵亡状态。

### `deathHistory`

复活惩罚提交成功时，账本移除 `pendingDeath`、递增 `revision`、扣除付费复活次数（若有），并在 `deathHistory` 追加一条已结算记录。

| 字段 | 含义 |
| --- | --- |
| `deathId`, `hitOrder`, `entryId` | 原阵亡编号、服务端命中顺序和原入场编号 |
| `settlementMode`, `route` | 本次实际结算路线，自动到点的普通复活为 `normal` |
| `requestId`, `receiveSeq`, `opId`, `settledAtSeconds` | 客户端请求标识（自动普通复活可缺省）、接收顺序、复活事件操作号和提交时刻 |
| `previousVoyageId`, `newVoyageId` | 被击沉的旧船和已承诺的新出船编号 |
| `removedSkill`, `spentReviveCount` | 本次移除的技能编号，以及扣掉的付费复活次数 |
| `beriDelta`, `xpQuartersDelta` | 本次惩罚后从 `postDeathRewards` 补入的金额和经验，不是钱包总额或击杀收益 |

本轮甲在 2 级被反杀后走 `normal`，记录为 `removedSkill = 19`、`spentReviveCount = 0`、`beriDelta = 0`、`xpQuartersDelta = 0`，旧航次是甲被沉时的航次，新航次是普通复活后的航次。乙两次 1 级 `normal` 阵亡均无技能可降，`removedSkill` 缺省，同样不扣付费次数。

`deathHistory` 与 `reconciliation` 职责不同。`reconciliation` 保存击沉收益四步凭据，即使复活完成、原入场换代或阵亡已进入历史也必须保留。`processedOps` 保存事件回执，是换代重放仍返回幂等的依据。

### `revivalSpawn`

普通复活结算写入新航次后先留下 `revivalSpawn`，建船和首次护盾确认后变为已确认。甲在本轮两分支的形态相同。

```lua
revivalSpawn = {
  deathId = "<刚结算的 deathId>", voyageId = "<新 voyageId>",
  previousVoyageId = "<旧 voyageId>", settlementMode = "normal",
  committedAtSeconds = 120.0, spawnedConfirmed = true,
  shieldDurationSeconds = 5, firstSpawnAtSeconds = 120.0,
  shieldUntilSeconds = 125.0,
}
```

`firstSpawnAtSeconds` 实际建船时确定，不是复活结算承诺时。重进若读到未确认的 `revivalSpawn`，先用原 `voyageId` 完成建船，再确认原首次建船时刻和护盾截止，不能换新航次重发护盾。`revivalSpawn` 成功后保留到最后一次确认，回读要校验 `spawnedConfirmed` 和与当前航次的一致。

### 四步击沉账本与幂等

[`kill_settlement.lua`](../server/rules/kill_settlement.lua) 与 [`growth_ledger.lua`](../server/rules/growth_ledger.lua) 共同完成四步。

1. 击沉方甲登记 `kill_clue`，`reconciliation.incomingKills[deathId].status` 为 `clue_pending`，余额与经验不变。
2. 阵亡方乙确认 `kill_death_confirm`，`outgoingDeaths[deathId].status` 为 `reward_pending`，固定收款人、经验、赏金和命中顺序。此时乙已可被冻结惩罚。
3. 击沉方到账 `kill_credit`，甲的 `incomingKills` 变为 `credited`，余额与经验同次提交；若甲当时也已阵亡，则收益按冻结时点进入 `postDeathRewards`。
4. 阵亡方核对到账后写 `kill_receipt`，乙的 `outgoingDeaths` 变为 `confirmed` 并记 `receiptConfirmedAtSeconds`。

`incomingKills` 与 `outgoingDeaths` 的记录都冻结以下凭据：`deathId, killerAccountKey, killerEntryId, killerVoyageId, killerEpoch, killerActorKind, victimAccountKey, victimEntryId, victimVoyageId, victimEpoch, victimActorKind, victimLevel, victimStreak, frozenBounty, reviveAtSeconds, hitOrder, xpQuarters, beri`。状态字段之外的 `registeredAtSeconds`、`confirmedAtSeconds`、`receiptConfirmedAtSeconds`，以及取消线索的 `cancelReason`、`cancelledAtSeconds` 由对应步骤填写。重复提交由 `processedOps` 回放原回执，不重扣赏格、不加经验、不覆盖新持有者状态。

本轮新增用例先让甲乙以 80 生命、实心弹在途余弹互杀并完成复活，再释放双方旧租约、以新入场接管同一隔离域。新持有者依次重放双方各自的登记、确认、到账、回执共八笔，逐笔核对 `ok=true`、`idempotentReplay=true`、`mutated=false`，修订号、整份主档及余额经验均不变。甲最终 1 级、0 经验、60 万贝里，乙 1 级、75 经验、60 万贝里。这与仓库既有 M1-C2 双档实测断点记录互相补充，实机修订号仍以主线程补填的回执为准。

## 两条反杀分支

两分支都从第 7 步末态的独立域开始。乙攻击甲时甲为 2 级、两连杀，基础赏格 70，带两连杀为 `70 × 1.5 = 105` 万贝里。乙击沉甲获得甲当前等级对应的 75 经验，即 `xpQuarters = 300`，并得到冻结赏格。相对等级差不再另改本轮奖励计算。

| 项目 | 第 7 步在场时反杀，离场前 | 第 8 步正式离场重进后再交火 |
| --- | --- | --- |
| 甲被沉时状态 | 2 级、0/150 经验、技能 `{10,19}`、连杀 2 | 2 级、已从档恢复技能 `{10,19}`、实心弹和 320 万贝里，连杀清零 |
| 甲 `pendingDeath.frozenBounty` | 105 万贝里 | 70 万贝里 |
| 乙到账记录 | `incomingKills` 一条 `credited`，`beri=105`、`xpQuarters=300`、`victimLevel=2`、`victimStreak=2` | 同左，但 `beri=70`、`victimStreak=0` |
| 甲确认记录 | `outgoingDeaths` 一条 `confirmed`，与乙的 105 和 300 相同 | 同左，与乙的 70 和 300 相同 |
| 乙主档成长 | 1 级、`xpQuarters=300`，会话显示 75/100 经验 | 相同 |
| 乙主档余额、局内余额 | 最终均 155 万贝里 | 最终均 120 万贝里 |
| 甲等待时长 | 致命命中至 `death.reviveAt` 为 20 秒 | 相同 |
| 甲完成普通复活后的主档 | 1 级、0/100 经验、技能 `{10}`、320 万贝里、实心弹，`deathHistory` 新增一条移除 19 的 `normal` | 相同 |
| 甲完成普通复活后的会话 | 新航次、同入场、生命 500/500、连杀 0、赏格 60、火炮基础装填 6 秒 | 相同 |
| 甲 `bountyEarned` | 普通复活保留本局累计 120 | 第 8 步重进已清零，本次仍为 0 |
| 乙历史 | 仍为原来两次阵亡史，新增一条已确认给甲的 `incomingKills` | 相同 |

第 8 步的正式离场不是把甲直接改回初始档。本轮测试通过玩家 `PlayerRemoving` 保存并释放租约、移走旧航次船体，再经 `PlayerAdded` 异步恢复、重新分配入场及出船。新入场的 `entryId`、`voyageId` 都不同于第 7 步旧值，但持久主档仍为 2 级、`skills={10,19}`、`choices={}`、实心弹、待选卡已消费，320 万贝里、两笔已到账记录和 `deathHistory={}` 均保留。乙留海未离场，主档仍是 1 级、0 经验、50 万贝里、两条已确认阵亡史。重进后甲战斗投影为满血 600/600、实心弹、连杀 0、赏格 70、本局累计赏金 0，旧航次对象已从服务端对象表移除。旧船模型和头顶文字的真实客户端显示清理仍须实机核对。

第 7 步封存域、离场前反杀后的恢复域、离场重进反杀后的恢复域应分别留存。前者的甲仍是 2 级技能 `{10,19}` 的 M2 续测起点。后两者是“阵亡惩罚已实际执行”的续测起点，甲为 1 级且没有 19、带移除 19 的阵亡史。不能把第 7 步封存域的结果冒充反杀分支的阵亡记录，也不能用重跑覆盖第 7 步档案。

## M2 连续读入与现有过渡入口

本轮冷读用例先完成第 7 步并正式释放甲乙租约，再在同一 `DataStore` 集合和测试作用域上新建独立 `profile_store`，使用不同读取持有者。甲、乙各连续 `read_account_profile` 两次，全程存储版本不增长，同档两次回读一致，符合 `schemaVersion = 2`。甲保留 2 级、0/150、`{10,19}`、`choices={}`、320 万贝里、实心弹和两笔到账，`pendingDeath` 不存在，权益默认未持有自瞄。乙保留 1 级、`{10}`、50 万贝里和两条 `confirmed` 阵亡待发回执。新持有者再 `acquire_entry` 接管甲档，余额、成长、装备、权益与冷读一致，重新读取活动档也完全一致，最后正常释放。

这与路线图“同一旧档连续加载两次余额、候选与权益一致”对应。它证明离线存储适配、升级归一化、租约接管和账本保留了上述主档。真实宿主上的 M2 续读仍待主线程验收，尤其是从实际 M1-B7 隔离域读取而不是由 M2 探针重新造账。

仓库已有 [`m2_growth_probe.lua`](../tools/e2e/m2_growth_probe.lua)，实机入口是 `tools/e2e/m0_smoke.ps1 -Growth` 与双端探针。它在一个新随机键上直接调用完整成长账本，跑出 `source=m1_ledger rewards=simulated`，再验证读两次、旧奖励重放、升 3 级选 27、300 万贝里买 7 号帆、降级停用、重进和重学恢复，以及客户端属性预览。它可作为 M2 开发者复跑的过渡样例，证据口径见 [`playtest.md`](playtest.md)。当前正常 `progression.new` 同时持有 M1 2 级封顶账本与完整 32 级账本，按会话当前等级是否已超过 2 选择账本，M1 会话仍未接通 M2 完整选卡和商店。本轮没有改这层接线，也没有把过渡探针计作正式 M2 主档与规则交付。

## M2 负载分档目标与机器人入口

### 8/32/64/100 艘目标参数

[`roadmap.md`](roadmap.md#m2-成长战斗与跨服恢复) 要求在 M1 放行后即用样板开始 8、32、64、100 艘分档观察，与 M2 开发并行。M2 的初次负载报告至少验证百艘满阶同刻发射量。路线图的理论值假设每艘满阶同舷 18 发炮弹、双雷 2 发，炮每 2 秒一轮、双雷每 6 秒一轮，加载后观察 60 秒。

| 档位船数 | 同刻炮弹 | 同刻鱼雷 | 60 秒理论炮弹 | 60 秒理论鱼雷 |
| ---: | ---: | ---: | ---: | ---: |
| 8 | 144 | 16 | 4,320 | 160 |
| 32 | 576 | 64 | 17,280 | 640 |
| 64 | 1,152 | 128 | 34,560 | 1,280 |
| 100 | 1,800 | 200 | 54,000 | 2,000 |

当前仓库没有读取这四档船数、批量准备满阶档案或启动编队的加载器与配置模块，以上只是目标输入和理论工作量，不能当作已存在的 API。当前实机场景仍是 M1 一岛一港，宿主开工盘点为两个 `SpawnLocationUnit`，各 `Capacity = 1`。运行时从宿主读取容量，`session_registry` 按真实出生点容量分泊并拒绝满员，机器人也共用这套入场。因此绑定图维持两容量时连 8 艘都不能同时入场；扩容、批量档案、机器人编队和遥测属于后续实现，不在本次 M1 交接改动范围。

路线图区分两级压测。M2 初次分档观察面向当前一岛一港进度，先航行与齐射，再叠加持续自瞄，并产出统计原值。完整五岛四港的四档乘五场景共 20 组矩阵属于 M3，场景为分散航行、同港聚集、港外同刻齐射、持续自瞄、反复进出，每组加载后观察 60 秒。路线图还要求 M4 让 100 名机器人在完整图持续交火 600 秒并核对候补轮换，这也不是 M2 已有结果。服务端观测用性能查询与逻辑帧记录玩法耗时 P95，客户端采样场景与延迟并核对清场对象数，原始值随档位归档。辅助依据见 [`roadmap.md`](roadmap.md#交付路线与验收指南) 的并行压测节奏、M2 交付检查表、M3 矩阵和 M4 百船条目。

### 现有机器人启动链

正常服务器入口在 [`server/main.lua`](../server/main.lua)。默认 `LOCAL_BOT_TEST_ENABLED = false`，`LOCAL_BOT_AUTO_MODE = "autonomous"`。只有 `RunService:IsStudio()` 为真且把 `testEnabled` 显式打开，`local_bot.is_enabled` 才放行。主入口构造 `botRunner`，在 `onSimulationStep` 中保留原步进后调用 `botRunner:step(deltaTimeSim)`。自动模式默认只创建一个 `auto_1`，身份为账号 `bot_auto_1`，显示名 `M1自主机器人`，存储键保留 `bot_` 前缀。

仓库现有的实机复跑方法见 [`playtest.md` 的自主模式](playtest.md#m1-b7-自主机器人与七步剧本)。隔离试玩候选版本把 `LOCAL_BOT_TEST_ENABLED` 临时设为 `true`，以 `-FirstSkill 10 -KeepPlaying` 进入，再由主线程向服务端加载 [`tools/e2e/m1_autonomous_probe.lua`](../tools/e2e/m1_autonomous_probe.lua)。探针发现主入口已启动同一 `auto_1` 时直接接管，否则在确认账号未占用后自行建 runner 并包装步进。它的 `read()` 给出单行 `M1_AUTO` 状态，`passive()` 只把交战半径设为 0 便于观察复活，`engage(radius)` 恢复或调整追击，`stop()` 停止自主控制、清理自己的机器人和步进包装。测试结束须恢复 `LOCAL_BOT_TEST_ENABLED = false` 与默认主档再部署。本轮没有执行这些宿主操作。

`require("server.main").botRunner` 是现有服务端薄装配入口，底层经正式 runtime、shipBody、profileBridge 和 routeTracker 接入。关键方法如下，均在门控未开或状态不符时返回失败。

| 方法 | 当前用途与边界 |
| --- | --- |
| `new(deps, config)` | 由主入口或探针装配。`config.testEnabled=true` 仍需 Studio；`autoDrill`、`autoAutonomous`、`autonomousBotId` 等控制自动拉起。 |
| `spawn_bot(botId, options)` | 经正常入场、异步读档出船，可传 `displayName`、`testAccountAlias`。机器人账号和存储键隔离，不是客户端假玩家。 |
| `start_autonomous(botId, options)` | 给已入场的一个机器人启动自主决策。默认交战半径 70、脱离半径 90、开火距离 16，可由 `set_autonomous_options` 调整。runner 只保留一个活动自主记录，另一账号已在运行时返回 `autonomous_already_running`。 |
| `get_autonomous_status(botId)`、`stop_autonomous(reason)` | 读当前阶段、规划、开火、受击、击沉、复活计数，或停止控制。 |
| `choose_first_skill(botId)`、`submit_weapon`、`replay_weapon`、`submit_turn`、`submit_stop` | 经正式操控与武器协议提交机器人意图，首选默认 10。没有旁路改余额、经验或阵亡。 |
| `destroy_bot(botId, onComplete)`、`reenter_bot(botId, options)` | 走正常离场保存与租约释放，可等待 `pendingRelease` 再核对残留，并支持正式重进。 |
| `step(deltaTimeSim)`、`log_roster()`、`get_bot_status(botId)` | 推进自动控制、读编队和单个机器人状态。 |

现有自主探针只服务一个 `auto_1`，没有 8/32/64/100 批量入口、满阶测试档案生成入口或压测采样脚本。`spawn_bot` 的账号前缀和独立身份可以供后续编队复用，但 M2 必须自己补齐多机器人调度、档位配置、容量准备、遥测和清理，不应把单机器人实机回执写成百船压测。

## 交接检查

- 拿到第 7 步封存域后，M2 先只读验证 `schemaVersion`、成长、余额、装备、候选、两笔到账和权益，再验证连续两次读入与接管写回。保留 `processedOps`。
- 反杀分支另取域。核对 `pendingDeath`、`deathHistory`、双方 `reconciliation` 与普通复活后的 `revivalSpawn`，不要把冻结赏格 105 与重进后的 70、或旧 2 级档与降级后的 1 级档混为一份。
- M2 新规则继续用同 `deathId` 和同一账本四步，任何新暂停、付费复活、促销或跨服补发都必须保留已确认回执与冻结命中顺序。
- 分档负载和真实购买回调尚未交付。主线程补入真实构建、会话编号、归档路径和未过项后，再据 M1 准出清单决定是否进入 M2 放行。
