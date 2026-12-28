------------------------------ MODULE ChestRace ------------------------------
(***************************************************************************)
(* 宝箱争夺与刷新：对照 server/rules/pickups.lua 与 battle.lua 的有限抽象。 *)
(* - 命中时间只取开启时刻和其后 1 秒，不在 180 秒内逐 tick 枚举。          *)
(* - 同刻处理收集最早时刻的全部射手，再按 winner_by_batch 的账号排序与批次 *)
(*   轮换选出唯一赢家；更早命中只留下唯一赢家。                             *)
(* - find_chest_site 只在站点 active 且批次身份一致时接受领取，旧批次迟到  *)
(*   命中只能被丢弃。                                                       *)
(* - claim_chest 以命中时刻加 180 秒建立 respawnAt；到期事件才生成下一批。 *)
(* - pickup_flow 与 profile_store 共用业务编号重试，processedOps 拒绝重放。 *)
(* - GM 只把空等时钟快进到到期前一刻，不直接改站点；正式到期事件再刷新。  *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS Accounts, Batches, FirstOpen, RespawnSeconds

NoWrite == "NONE"
Pending == "PENDING"
RetryDue == "RETRY"
Confirmed == "CONFIRMED"

Scenarios == {"TieRotation", "AFirst", "BFirst", "RetryLate", "GmWait"}
WriteStates == {NoWrite, Pending, RetryDue, Confirmed}

VARIABLES
  scenario, now, batch, active, openAt, respawnAt,
  hits, claimAt, claimants, claimCount,
  writeState, opDone, credits, creditedTo,
  staleUsed, staleIgnored, retried, gmFastForwarded

vars == <<
  scenario, now, batch, active, openAt, respawnAt,
  hits, claimAt, claimants, claimCount,
  writeState, opDone, credits, creditedTo,
  staleUsed, staleIgnored, retried, gmFastForwarded
>>

-----------------------------------------------------------------------------
(* 与 pickups.winner_by_batch 一致：去重、按账号稳定排序，再按批次轮换。    *)
-----------------------------------------------------------------------------
WinnerFor(b, eligible) ==
  IF Cardinality(eligible) = 1
  THEN CHOOSE account \in eligible : TRUE
  ELSE IF b % 2 = 1 THEN "A" ELSE "B"

ClaimOwner(b) == CHOOSE account \in claimants[b] : TRUE

PendingShooters(b) == {account \in Accounts : hits[b][account] > 0}

EarliestHit(b) ==
  CHOOSE t \in {hits[b][account] : account \in PendingShooters(b)} :
    \A account \in PendingShooters(b) : t <= hits[b][account]

EarliestShooters(b) ==
  {account \in PendingShooters(b) : hits[b][account] = EarliestHit(b)}

ClearShooters(b, shooters) ==
  [i \in Batches |->
    IF i = b
    THEN [account \in Accounts |->
            IF account \in shooters THEN 0 ELSE hits[b][account]]
    ELSE hits[i]]

ClearBatch(b) ==
  [i \in Batches |->
    IF i = b THEN [account \in Accounts |-> 0] ELSE hits[i]]

-----------------------------------------------------------------------------
(* 初态：第一批开启；其余批次与奖励写入尚未发生。                           *)
-----------------------------------------------------------------------------
Init ==
  /\ scenario \in Scenarios
  /\ now = FirstOpen
  /\ batch = 1
  /\ active = TRUE
  /\ openAt = [b \in Batches |-> IF b = 1 THEN FirstOpen ELSE 0]
  /\ respawnAt = 0
  /\ hits = [b \in Batches |-> [account \in Accounts |-> 0]]
  /\ claimAt = [b \in Batches |-> 0]
  /\ claimants = [b \in Batches |-> {}]
  /\ claimCount = [b \in Batches |-> 0]
  /\ writeState = [b \in Batches |-> NoWrite]
  /\ opDone = [b \in Batches |-> FALSE]
  /\ credits = [b \in Batches |-> 0]
  /\ creditedTo = [b \in Batches |-> {}]
  /\ staleUsed = [b \in Batches |-> [account \in Accounts |-> FALSE]]
  /\ staleIgnored = [b \in Batches |-> FALSE]
  /\ retried = [b \in Batches |-> FALSE]
  /\ gmFastForwarded = FALSE

-----------------------------------------------------------------------------
(* 双船命中：同刻对射在 TLA 中一次落齐；先后对射固定早期与晚 1 秒的时刻。 *)
-----------------------------------------------------------------------------
FireVolley(b) ==
  /\ b = batch
  /\ active
  /\ \A account \in Accounts : hits[b][account] = 0
  /\ hits' =
       [hits EXCEPT ![b] =
         IF scenario = "GmWait"
         THEN [account \in Accounts |->
                 IF account = "A" THEN openAt[b] ELSE 0]
         ELSE IF scenario \in {"TieRotation", "RetryLate"}
              THEN [account \in Accounts |-> openAt[b]]
              ELSE [account \in Accounts |->
                      IF (scenario = "AFirst" /\ account = "A")
                         \/ (scenario = "BFirst" /\ account = "B")
                      THEN openAt[b]
                      ELSE openAt[b] + 1]]
  /\ UNCHANGED <<scenario, now, batch, active, openAt, respawnAt,
                 claimAt, claimants, claimCount, writeState, opDone, credits,
                 creditedTo, staleUsed, staleIgnored, retried,
                 gmFastForwarded>>

-----------------------------------------------------------------------------
(* 当前批次最早有效命中触发 claim_chest；同刻赢家按真实规则确定。           *)
-----------------------------------------------------------------------------
ClaimEarliest(b) ==
  LET t == EarliestHit(b)
      eligible == EarliestShooters(b)
      winner == WinnerFor(b, eligible)
  IN
    /\ active
    /\ b = batch
    /\ PendingShooters(b) /= {}
    /\ hits' = ClearShooters(b, eligible)
    /\ claimAt' = [claimAt EXCEPT ![b] = t]
    /\ claimants' = [claimants EXCEPT ![b] = claimants[b] \cup {winner}]
    /\ claimCount' = [claimCount EXCEPT ![b] = claimCount[b] + 1]
    /\ active' = FALSE
    /\ respawnAt' = t + RespawnSeconds
    /\ now' = IF now < t THEN t ELSE now
    /\ writeState' = [writeState EXCEPT ![b] = Pending]
    /\ UNCHANGED <<scenario, batch, openAt, opDone, credits, creditedTo,
                   staleUsed, staleIgnored, retried, gmFastForwarded>>

(* 已消失、非当前或旧批次的命中由 find_chest_site/chest_active 拒绝。       *)
DiscardStale(b) ==
  LET t == EarliestHit(b)
  IN
    /\ PendingShooters(b) /= {}
    /\ (b /= batch \/ ~active)
    /\ hits' = ClearBatch(b)
    /\ staleIgnored' = [staleIgnored EXCEPT ![b] = TRUE]
    /\ now' = IF now < t THEN t ELSE now
    /\ UNCHANGED <<scenario, batch, active, openAt, respawnAt, claimAt,
                   claimants, claimCount, writeState, opDone, credits,
                   creditedTo, staleUsed, retried, gmFastForwarded>>

-----------------------------------------------------------------------------
(* 旧批次迟到：目标仍是旧 id/batch；下一批已开启也不得命中新宝箱。           *)
-----------------------------------------------------------------------------
StaleHit(b, account) ==
  /\ scenario = "RetryLate"
  /\ b < batch
  /\ claimCount[b] > 0
  /\ hits[b][account] = 0
  /\ ~staleUsed[b][account]
  /\ hits' = [hits EXCEPT ![b] =
                [hits[b] EXCEPT ![account] = now]]
  /\ staleUsed' = [staleUsed EXCEPT ![b] =
                    [staleUsed[b] EXCEPT ![account] = TRUE]]
  /\ UNCHANGED <<scenario, now, batch, active, openAt, respawnAt, claimAt,
                 claimants, claimCount, writeState, opDone, credits,
                 creditedTo, staleIgnored, retried, gmFastForwarded>>

-----------------------------------------------------------------------------
(* 正式到期：battle.advance 在 respawnAt 事件上创建下一批，activeFrom 为   *)
(* 精确截止时刻。普通路径可把等待直接落到截止时刻；GM 场景必须先空等快进。 *)
-----------------------------------------------------------------------------
AdvanceToDeadline ==
  /\ batch = 1
  /\ ~active
  /\ respawnAt > 0
  /\ \A account \in Accounts : hits[1][account] = 0
  /\ IF scenario = "GmWait"
     THEN (now = respawnAt - 1 /\ gmFastForwarded)
     ELSE now < respawnAt
  /\ now' = respawnAt
  /\ batch' = 2
  /\ active' = TRUE
  /\ openAt' = [openAt EXCEPT ![2] = respawnAt]
  /\ respawnAt' = 0
  /\ UNCHANGED <<scenario, hits, claimAt, claimants, claimCount, writeState,
                 opDone, credits, creditedTo, staleUsed, staleIgnored,
                 retried, gmFastForwarded>>

(* GM 不触碰 pickups.sites；只有奖励已确认且没有在途命中时才快进空等。      *)
GmFastForwardIdle ==
  /\ scenario = "GmWait"
  /\ batch = 1
  /\ ~active
  /\ respawnAt > 0
  /\ now < respawnAt - 1
  /\ \A account \in Accounts : hits[1][account] = 0
  /\ writeState[1] = Confirmed
  /\ now' = respawnAt - 1
  /\ gmFastForwarded' = TRUE
  /\ UNCHANGED <<scenario, batch, active, openAt, respawnAt, hits, claimAt,
                 claimants, claimCount, writeState, opDone, credits,
                 creditedTo, staleUsed, staleIgnored, retried>>

-----------------------------------------------------------------------------
(* 奖励账本：首次提交可能成功、结果未知但已提交，或提交前失败。重试沿用  *)
(* 同一业务编号；opDone 等价于 profile.processedOps["pickup:" .. id]。      *)
-----------------------------------------------------------------------------
CreditOutcomes ==
  IF scenario = "RetryLate"
  THEN {"UnknownCommitted", "FailedBeforeCommit"}
  ELSE {"Success"}

CreditAttempt(b, outcome) ==
  LET committed == outcome /= "FailedBeforeCommit"
      already == opDone[b]
      addCredit == committed /\ ~already
  IN
    /\ writeState[b] = Pending
    /\ outcome \in CreditOutcomes
    /\ credits' = [credits EXCEPT ![b] =
                    IF addCredit THEN credits[b] + 1 ELSE credits[b]]
    /\ creditedTo' = [creditedTo EXCEPT ![b] =
                       IF addCredit THEN creditedTo[b] \cup {ClaimOwner(b)}
                       ELSE creditedTo[b]]
    /\ opDone' = [opDone EXCEPT ![b] = already \/ committed]
    /\ writeState' = [writeState EXCEPT ![b] =
                       IF outcome = "Success" THEN Confirmed ELSE RetryDue]
    /\ UNCHANGED <<scenario, now, batch, active, openAt, respawnAt, hits,
                   claimAt, claimants, claimCount, staleUsed, staleIgnored,
                   retried, gmFastForwarded>>

(* 关键防重：重试提交前核对 processedOps，已提交则只确认回执，不再入账。    *)
RetryCredit(b) ==
  LET already == opDone[b]
  IN
    /\ writeState[b] = RetryDue
    /\ credits' = [credits EXCEPT ![b] =
                    IF already THEN credits[b] ELSE credits[b] + 1]
    /\ creditedTo' = [creditedTo EXCEPT ![b] =
                       IF already THEN creditedTo[b]
                       ELSE creditedTo[b] \cup {ClaimOwner(b)}]
    /\ opDone' = [opDone EXCEPT ![b] = TRUE]
    /\ writeState' = [writeState EXCEPT ![b] = Confirmed]
    /\ retried' = [retried EXCEPT ![b] = TRUE]
    /\ UNCHANGED <<scenario, now, batch, active, openAt, respawnAt, hits,
                   claimAt, claimants, claimCount, staleUsed, staleIgnored,
                   gmFastForwarded>>

Next ==
  \/ \E b \in Batches : FireVolley(b)
  \/ \E b \in Batches : ClaimEarliest(b)
  \/ \E b \in Batches : DiscardStale(b)
  \/ \E b \in Batches : \E account \in Accounts : StaleHit(b, account)
  \/ AdvanceToDeadline
  \/ GmFastForwardIdle
  \/ \E b \in Batches : \E outcome \in {"Success", "UnknownCommitted", "FailedBeforeCommit"} :
       CreditAttempt(b, outcome)
  \/ \E b \in Batches : RetryCredit(b)

Spec == Init /\ [][Next]_vars /\ WF_vars(Next)

-----------------------------------------------------------------------------
(* 安全性质：每批唯一赢家、入账至多一次、下一批绝不提前开启或领取。         *)
-----------------------------------------------------------------------------
TypeOK ==
  /\ scenario \in Scenarios
  /\ now \in Nat
  /\ batch \in Batches
  /\ active \in {TRUE, FALSE}
  /\ openAt \in [Batches -> Nat]
  /\ respawnAt \in Nat
  /\ hits \in [Batches -> [Accounts -> Nat]]
  /\ claimAt \in [Batches -> Nat]
  /\ claimants \in [Batches -> SUBSET Accounts]
  /\ claimCount \in [Batches -> Nat]
  /\ writeState \in [Batches -> WriteStates]
  /\ opDone \in [Batches -> {TRUE, FALSE}]
  /\ credits \in [Batches -> Nat]
  /\ creditedTo \in [Batches -> SUBSET Accounts]
  /\ staleUsed \in [Batches -> [Accounts -> {TRUE, FALSE}]]
  /\ staleIgnored \in [Batches -> {TRUE, FALSE}]
  /\ retried \in [Batches -> {TRUE, FALSE}]
  /\ gmFastForwarded \in {TRUE, FALSE}

UniqueWinnerPerBatch ==
  \A b \in Batches :
    claimCount[b] <= 1 /\ Cardinality(claimants[b]) <= 1

NoDuplicateReward ==
  \A b \in Batches :
    /\ credits[b] <= 1
    /\ Cardinality(creditedTo[b]) <= 1
    /\ creditedTo[b] \subseteq claimants[b]
    /\ (credits[b] > 0 => claimCount[b] = 1)
    /\ (writeState[b] /= NoWrite => claimCount[b] = 1)
    /\ (credits[b] > 0 <=> opDone[b])

NoEarlyClaim ==
  /\ (batch = 1 => openAt[2] = 0)
  /\ (batch = 2 =>
       /\ claimCount[1] = 1
       /\ openAt[2] = claimAt[1] + RespawnSeconds
       /\ now >= openAt[2])
  /\ (claimAt[1] = 0 \/ claimAt[1] \in {FirstOpen, FirstOpen + 1})
  /\ (claimAt[2] = 0 \/
       (/\ claimCount[1] = 1
        /\ claimAt[2] >= claimAt[1] + RespawnSeconds
        /\ claimAt[2] >= openAt[2]
        /\ claimAt[2] <= openAt[2] + 1))

-----------------------------------------------------------------------------
(* 末态与可达性：所有场景都在有限步骤后完成两批入账；固定场景覆盖关键路径。 *)
-----------------------------------------------------------------------------
Done ==
  /\ batch = 2
  /\ ~active
  /\ \A b \in Batches : claimCount[b] = 1 /\ writeState[b] = Confirmed
  /\ \A account \in Accounts : hits[2][account] = 0

ScenarioDone ==
  /\ Done
  /\ (scenario /= "AFirst" \/ \A b \in Batches : staleIgnored[b])
  /\ (scenario /= "BFirst" \/ \A b \in Batches : staleIgnored[b])
  /\ (scenario /= "GmWait" \/ gmFastForwarded)
  /\ (scenario /= "RetryLate" \/
       (staleIgnored[1] /\ \A b \in Batches : retried[b]))

Progress == <>ScenarioDone

TieRotationReachable ==
  (scenario = "TieRotation") =>
    <>(ScenarioDone /\ claimants[1] = {"A"} /\ claimants[2] = {"B"})

AFirstReachable ==
  (scenario = "AFirst") =>
    <>(ScenarioDone /\ claimants[1] = {"A"} /\ claimants[2] = {"A"})

BFirstReachable ==
  (scenario = "BFirst") =>
    <>(ScenarioDone /\ claimants[1] = {"B"} /\ claimants[2] = {"B"})

RetryAndLateReachable ==
  (scenario = "RetryLate") =>
    <>(ScenarioDone /\ retried[1] /\ retried[2] /\ staleIgnored[1])

GmRefreshReachable ==
  (scenario = "GmWait") =>
    <>(ScenarioDone
       /\ gmFastForwarded
       /\ openAt[2] = claimAt[1] + RespawnSeconds)

=============================================================================
