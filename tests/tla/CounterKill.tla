---------------------------- MODULE CounterKill ----------------------------
\* 两条反杀与阵亡结算主线模型（对照生产 Lua，非理想化抽象）：
\* - battle.lua:684 sink_ship（重复致死命中返回原 death.id）、:699 reviveAt = time + 10 + 5*level（2 级 = +20 秒）
\* - kill_settlement.lua 与 kill_coordinator.lua：clue -> confirm -> credit -> receipt 四步账本，
\*   写失败按 retryAt = now + 1 退避重试；frozenBounty / beri / reviveAt 冻结后不随重试改变
\* - growth_ledger.lua：credit_kill_reward 靠 clue.status = "credited" 防重，同事务入账赏格与 300 个 1/4 经验（75 XP）；
\*   confirm_kill_death 未冻结时同事务 record_pending_death，与账本侧独立冻结并发共用 pendingDeath
\* - revival.lua 与 revival_flow.lua：MIN_HOLD_SECONDS = 1；暂停期不改 reviveAt 原值，
\*   恢复时按当时 max(1, reviveAt - now) 钳制剩余并顺延 reviveAt = now + remaining；普通结算在 mutator 内复核未暂停且到期才扣阶
\*   （2->1 级、移除末位技能 19、经验清零），随后 runtime:respawn 与 confirm_spawn 确认出船
\* - profile_store.lua：UNKNOWN 写结果抽象为 noCommit（未落盘）与 noReply（已落盘但回包失败且未回读恢复）。
\*   重试与重放均重调领域 mutator，由 status / pend / shop 守卫保证幂等（对应领域防重，不另建 processedOps 表）。
\*
\* 第 7 步起点：甲 2 级 0/150 XP、技能 {10,19}、实心弹 ammoId=2、320 万贝里、连杀 2（赏格 105），本局赏金 120；
\* 第 8 步正式离场重进分支：连杀清零故赏格 70，甲保留 320 与装备。乙起始 50 万贝里，期望余额 155 / 120。
\* 时间抽象：时钟只跳到重试到期、未暂停复活截止或截止前 1 秒里程碑（暂停期只跳重试时刻），不穷举每秒。
\* 模型范围：普通复活与四步账本主线，不含付费复活、乙也被击沉的互杀全链、真实 DataStore 网络层冲突次数。

EXTENDS Integers, Sequences

CONSTANTS T0, MaxNow, FaultLimit, OpenLimit

Nil == [nilSentinel |-> TRUE]   \* record 哨兵，避免 TLC 对 record 与标量判等报错
WriteFaults == {"ok", "noCommit", "noReply"}
Max1(x) == IF x > 1 THEN x ELSE 1

\* 每次写入持久档的抽象：bizOk=FALSE 为领域拒绝（不写档）；ok=FALSE 对调用方均表现为失败并触发退避/重试
ApplyWrite(prof, nextProf, bizOk, fault) ==
  IF ~bizOk \/ fault = "noCommit"
  THEN [prof |-> prof, ok |-> FALSE]
  ELSE [prof |-> nextProf, ok |-> (fault = "ok")]

FreezePend(bounty, reviveAt) == [bounty |-> bounty, reviveAt |-> reviveAt, shop |-> FALSE]

\* confirm_kill_death：out 已存在则幂等空操作；首次确认在未冻结 pend 时一并冻结甲的死亡快照
MutConfirmA(prof, bounty, reviveAt) ==
  IF prof.out # 0 THEN prof
  ELSE [prof EXCEPT !.out = 1,
                    !.pend = IF prof.pend = Nil /\ prof.settled = 0
                             THEN FreezePend(bounty, reviveAt) ELSE prof.pend]

\* 账本侧 record_pending_death：已存在 pend 或已有死亡史（settled=1）时不重复冻结
MutFreezeA(prof, bounty, reviveAt) ==
  IF prof.pend # Nil \/ prof.settled = 1 THEN prof
  ELSE [prof EXCEPT !.pend = FreezePend(bounty, reviveAt)]

\* credit_kill_reward 防重复发奖核心守卫：clue.status = "credited"（此处 clue=2）再次进入为空操作
MutCreditB(prof, bounty) ==
  IF prof.clue # 1 THEN prof
  ELSE [prof EXCEPT !.beri = @ + bounty, !.xpQ = @ + 300, !.clue = 2]

\* set_pause：暂停不改 reviveAt 原值；恢复在清除暂停标记前按当时 max(1, reviveAt-now) 钳制剩余并顺延 reviveAt
MutPause(prof, openShop, nowSec) ==
  LET p == prof.pend
  IN IF p.shop = openShop THEN prof
     ELSE IF openShop THEN [prof EXCEPT !.pend.shop = TRUE]
     ELSE [prof EXCEPT !.pend.reviveAt = nowSec + Max1(p.reviveAt - nowSec), !.pend.shop = FALSE]

\* revival.settle：mutator 内复核未暂停且到期；等级 2->1 并移除末位技能 19，写 spawn 待建船确认
MutSettle(prof, nowSec) ==
  LET p == prof.pend
  IN IF p.shop \/ p.reviveAt > nowSec THEN [next |-> prof, bizOk |-> FALSE]
     ELSE [next |-> [prof EXCEPT !.level = 1, !.skills = SubSeq(prof.skills, 1, Len(prof.skills) - 1),
                                     !.pend = Nil, !.settled = 1,
                                     !.settleReviveAt = p.reviveAt, !.spawn = 1],
           bizOk |-> TRUE]

VARIABLES now, rejoined, aAlive, killTime, aStore, bStore,
          flowStep, flowRetryAt, pauseQueue, pauseRetryAt, faultBudget, openBudget

ExpectedBounty == IF rejoined THEN 70 ELSE 105
ExpectedBeriB == IF rejoined THEN 120 ELSE 155

vars == <<now, rejoined, aAlive, killTime, aStore, bStore,
          flowStep, flowRetryAt, pauseQueue, pauseRetryAt, faultBudget, openBudget>>

Init ==
  /\ now = T0 /\ rejoined = FALSE /\ aAlive = TRUE /\ killTime = 0
  /\ aStore = [level |-> 2, xpQ |-> 0, skills |-> <<10, 19>>, beri |-> 320, ammo |-> 2,
               pend |-> Nil, out |-> 0, settled |-> 0, spawn |-> 0, settleReviveAt |-> 0]
  /\ bStore = [beri |-> 50, xpQ |-> 0, clue |-> 0, bounty |-> 0]
  /\ flowStep = 0 /\ flowRetryAt = 0 /\ pauseQueue = <<>> /\ pauseRetryAt = 0
  /\ faultBudget = FaultLimit /\ openBudget = OpenLimit

\* 两条反杀分支之一：正式离场重进后再被乙反杀（仅允许在首次击沉前离场重进）
LeaveAndRejoin ==
  /\ aAlive /\ killTime = 0 /\ ~rejoined
  /\ rejoined' = TRUE
  /\ UNCHANGED <<now, aAlive, killTime, aStore, bStore, flowStep, flowRetryAt,
                 pauseQueue, pauseRetryAt, faultBudget, openBudget>>

\* 乙首次致命命中：冻结赏格（2 级、连杀 2 -> 105，或重进后连杀 0 -> 70）与 20 秒普通复活截止
BravoLethalHit ==
  /\ aAlive /\ killTime = 0
  /\ aAlive' = FALSE /\ killTime' = now /\ flowStep' = 1
  /\ UNCHANGED <<now, rejoined, aStore, bStore, flowRetryAt, pauseQueue, pauseRetryAt, faultBudget, openBudget>>

\* 四步账本协调器单步推进；写失败不跨步，按 now+1 退避后重放当前步 mutator。
\* Lua 对 credit 写失败会先 verify_killer_credit 再决定跳步或重试；此处显式重放 credit 以直接压测账本防重兜底。
FlowWrite(step, fault) ==
  IF step = 1 THEN
    LET r == ApplyWrite(bStore, [bStore EXCEPT !.clue = 1, !.bounty = ExpectedBounty], TRUE, fault)
    IN [a |-> aStore, b |-> r.prof, ok |-> r.ok, nextStep |-> 2]
  ELSE IF step = 2 THEN
    LET r == ApplyWrite(aStore, MutConfirmA(aStore, ExpectedBounty, killTime + 20), TRUE, fault)
    IN [a |-> r.prof, b |-> bStore, ok |-> r.ok, nextStep |-> 3]
  ELSE IF step = 3 THEN
    LET r == ApplyWrite(bStore, MutCreditB(bStore, ExpectedBounty), TRUE, fault)
    IN [a |-> aStore, b |-> r.prof, ok |-> r.ok, nextStep |-> 4]
  ELSE
    LET r == ApplyWrite(aStore, [aStore EXCEPT !.out = 2], TRUE, fault)
    IN [a |-> r.prof, b |-> bStore, ok |-> r.ok, nextStep |-> 0]

AdvanceFlow ==
  /\ flowStep > 0 /\ now >= flowRetryAt
  /\ \E fault \in WriteFaults:
       (fault = "ok" \/ faultBudget > 0)
       /\ LET s == FlowWrite(flowStep, fault)
          IN /\ aStore' = s.a /\ bStore' = s.b
             /\ flowStep' = IF s.ok THEN s.nextStep ELSE flowStep
             /\ flowRetryAt' = IF s.ok THEN 0 ELSE now + 1
             /\ faultBudget' = IF fault = "ok" THEN faultBudget ELSE faultBudget - 1
             /\ UNCHANGED <<now, rejoined, aAlive, killTime, pauseQueue, pauseRetryAt, openBudget>>

\* 致死冻结并发：账本侧独立冻结与协调器 confirm 竞争同一 pendingDeath（失败受 faultBudget 约束）
ConcurrentFreeze ==
  /\ killTime # 0 /\ ~aAlive /\ aStore.pend = Nil /\ aStore.settled = 0
  /\ \E fault \in WriteFaults:
       (fault = "ok" \/ faultBudget > 0)
       /\ LET r == ApplyWrite(aStore, MutFreezeA(aStore, ExpectedBounty, killTime + 20), TRUE, fault)
          IN /\ aStore' = r.prof
             /\ faultBudget' = IF fault = "ok" THEN faultBudget ELSE faultBudget - 1
             /\ UNCHANGED <<now, rejoined, aAlive, killTime, bStore, flowStep, flowRetryAt,
                            pauseQueue, pauseRetryAt, openBudget>>

\* 阵亡期商店开关意图入队（仅 shop 白名单；openBudget 只限环境开启次数，关店不受预算限）
QueueShopOpen ==
  /\ openBudget > 0 /\ ~aAlive /\ aStore.pend # Nil /\ Len(pauseQueue) < 2
  /\ pauseQueue' = Append(pauseQueue, TRUE) /\ openBudget' = openBudget - 1
  /\ UNCHANGED <<now, rejoined, aAlive, killTime, aStore, bStore, flowStep, flowRetryAt,
                 pauseRetryAt, faultBudget>>

QueueShopClose ==
  /\ ~aAlive /\ aStore.pend # Nil /\ aStore.pend.shop /\ Len(pauseQueue) < 2
  /\ pauseQueue' = Append(pauseQueue, FALSE)
  /\ UNCHANGED <<now, rejoined, aAlive, killTime, aStore, bStore, flowStep, flowRetryAt,
                 pauseRetryAt, faultBudget, openBudget>>

\* 队首暂停写入档：成功（含重试命中已生效状态的幂等空操作）才出队，失败保留队首并退避 1 秒
FlushPause ==
  /\ Len(pauseQueue) > 0 /\ ~aAlive /\ aStore.pend # Nil /\ now >= pauseRetryAt
  /\ \E fault \in WriteFaults:
       (fault = "ok" \/ faultBudget > 0)
       /\ LET r == ApplyWrite(aStore, MutPause(aStore, pauseQueue[1], now), TRUE, fault)
          IN /\ aStore' = r.prof
             /\ pauseQueue' = IF r.ok THEN Tail(pauseQueue) ELSE pauseQueue
             /\ pauseRetryAt' = IF r.ok THEN 0 ELSE now + 1
             /\ faultBudget' = IF fault = "ok" THEN faultBudget ELSE faultBudget - 1
             /\ UNCHANGED <<now, rejoined, aAlive, killTime, bStore, flowStep, flowRetryAt, openBudget>>

\* revival_flow 普通复活：pause 队列清空时最后一次成功写已把 pend 同步到会话，故直接核验 pend 未暂停且到期
NormalSettle ==
  /\ ~aAlive /\ aStore.pend # Nil /\ pauseQueue = <<>>
  /\ ~aStore.pend.shop /\ now >= aStore.pend.reviveAt
  /\ \E fault \in WriteFaults:
       (fault = "ok" \/ faultBudget > 0)
       /\ LET m == MutSettle(aStore, now)
              r == ApplyWrite(aStore, m.next, m.bizOk, fault)
          IN /\ aStore' = r.prof
             /\ faultBudget' = IF fault = "ok" THEN faultBudget ELSE faultBudget - 1
             /\ UNCHANGED <<now, rejoined, aAlive, killTime, bStore, flowStep, flowRetryAt,
                            pauseQueue, pauseRetryAt, openBudget>>

TrySpawn ==
  /\ ~aAlive /\ aStore.spawn = 1
  /\ aAlive' = TRUE
  /\ UNCHANGED <<now, rejoined, killTime, aStore, bStore, flowStep, flowRetryAt,
                 pauseQueue, pauseRetryAt, faultBudget, openBudget>>

ConfirmSpawn ==
  /\ aAlive /\ aStore.spawn = 1
  /\ \E fault \in WriteFaults:
       (fault = "ok" \/ faultBudget > 0)
       /\ LET r == ApplyWrite(aStore, [aStore EXCEPT !.spawn = 2], TRUE, fault)
          IN /\ aStore' = r.prof
             /\ faultBudget' = IF fault = "ok" THEN faultBudget ELSE faultBudget - 1
             /\ UNCHANGED <<now, rejoined, aAlive, killTime, bStore, flowStep, flowRetryAt,
                            pauseQueue, pauseRetryAt, openBudget>>

\* 有限时间抽象：只跳到仍生效的重试时刻或未暂停复活截止（及前 1 秒），不穷举每秒
AdvanceClock ==
  /\ killTime # 0
  /\ LET cands == (IF flowStep > 0 /\ flowRetryAt > now THEN {flowRetryAt} ELSE {})
                \cup (IF pauseQueue /= <<>> /\ pauseRetryAt > now THEN {pauseRetryAt} ELSE {})
                \cup (IF aStore.pend # Nil /\ ~aStore.pend.shop
                      THEN (IF aStore.pend.reviveAt - 1 > now THEN {aStore.pend.reviveAt - 1} ELSE {})
                           \cup (IF aStore.pend.reviveAt > now THEN {aStore.pend.reviveAt} ELSE {})
                      ELSE {})
     IN /\ now' \in {t \in cands : t <= MaxNow}
        /\ UNCHANGED <<rejoined, aAlive, killTime, aStore, bStore, flowStep, flowRetryAt,
                       pauseQueue, pauseRetryAt, faultBudget, openBudget>>

Sunk == killTime # 0

\* 末态谓词：仅用于性质与临时见证，绝不出现在动作守卫中
FullSettledAlpha ==
  /\ aAlive /\ aStore.settled = 1 /\ aStore.spawn = 2 /\ aStore.pend = Nil
  /\ aStore.level = 1 /\ aStore.xpQ = 0 /\ aStore.skills = <<10>>
  /\ aStore.beri = 320 /\ aStore.ammo = 2

FullSettledOK ==
  /\ FullSettledAlpha
  /\ bStore.clue = 2 /\ bStore.beri = ExpectedBeriB /\ bStore.xpQ = 300 /\ bStore.xpQ \div 4 = 75
  /\ aStore.out = 2 /\ flowStep = 0 /\ pauseQueue = <<>>

\* 临时见证不变量（正式 cfg 不启用）：取反后 TLC 反例即一条到达完整末态的最短具体回执路径
ReachabilityWitnessInv == ~FullSettledOK

\* 安全不变量（不作为任何动作守卫）
WalletCreditInv ==   \* 乙仅获一次 75 XP（300 个 1/4 经验）与 155/120 赏格；甲始终保留 320 与实心弹
  /\ aStore.beri = 320 /\ aStore.ammo = 2
  /\ bStore.beri = (IF bStore.clue = 2 THEN ExpectedBeriB ELSE 50)
  /\ bStore.xpQ = (IF bStore.clue = 2 THEN 300 ELSE 0)
  /\ bStore.clue \in {0, 1, 2}

FreezeIdentityInv ==   \* 冻结赏格 105/70 与冻结快照不被并发冻结、重试或暂停改写
  /\ IF bStore.clue # 0 THEN bStore.bounty = ExpectedBounty ELSE TRUE
  /\ IF aStore.pend # Nil
     THEN /\ aStore.pend.bounty = ExpectedBounty
          /\ aStore.pend.reviveAt >= killTime + 20
     ELSE TRUE

RevivePenaltyInv ==   \* 只普通结算一次：2 级 {10,19} 掉回 1 级 {10}、0 经验，且不早于 20 秒截止、不在暂停中结算
  /\ IF aStore.settled = 0
     THEN /\ aStore.level = 2 /\ aStore.skills = <<10, 19>> /\ aStore.spawn = 0
     ELSE /\ aStore.level = 1 /\ aStore.skills = <<10>> /\ aStore.xpQ = 0 /\ aStore.pend = Nil
          /\ aStore.settleReviveAt >= killTime + 20

SpawnedAlphaInv == aStore.spawn = 2 => FullSettledAlpha

Next ==
  LeaveAndRejoin \/ BravoLethalHit \/ AdvanceFlow \/ ConcurrentFreeze
  \/ QueueShopOpen \/ QueueShopClose \/ FlushPause \/ NormalSettle
  \/ TrySpawn \/ ConfirmSpawn \/ AdvanceClock

\* 终态允许 stutter（不含 UNCHANGED 动作分句，由 CHECK_DEADLOCK FALSE 配合性质兜底）
Spec ==
  Init /\ [][Next]_vars
       /\ WF_vars(AdvanceFlow) /\ WF_vars(FlushPause) /\ WF_vars(QueueShopClose)
       /\ WF_vars(NormalSettle) /\ WF_vars(TrySpawn) /\ WF_vars(ConfirmSpawn) /\ WF_vars(AdvanceClock)

FullProgress == Sunk ~> FullSettledOK

=============================================================================
