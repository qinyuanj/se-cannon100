----------------------------- MODULE EntryFence -----------------------------
EXTENDS Naturals, Sequences, LuaEntry

\* 一名玩家、一艘当前船和一个操作号。旧入场、旧航次、旧连接分别迟到，
\* 断线后在同船重连。包的重复次数不受限，状态等价时 TLC 只访问一次。
VARIABLES slot, commits, last

Init == /\ slot = "empty"
        /\ commits = 0
        /\ last = [slot |-> slot, source |-> "current", event |-> "init",
                   response |-> "init", after |-> slot, effect |-> FALSE]

Next == \E t \in Transitions :
          /\ slot = t.slot
          /\ slot' = t.after
          /\ commits' = IF t.event = "finish" /\ t.effect THEN commits + 1 ELSE commits
          /\ last' = t

\* 先验身份，再取回执。迟到完成回调只有拒绝语义，入口才精分原因。
StaleHasNoEffect ==
  last.source # "current" =>
    /\ slot = last.slot
    /\ ~last.effect
    /\ IF last.event = "finish"
          THEN last.response \in {"stale_connection", "stale_voyage"}
          ELSE last.response = "stale_" \o last.source

CurrentRequest ==
  last.source = "current" =>
    CASE last.event = "begin" ->
            /\ ~last.effect
            /\ CASE last.slot = "empty" -> last.response = "started" /\ slot = "pending"
                 [] last.slot = "pending" -> last.response = "pending" /\ slot = "pending"
                 [] last.slot = "done" -> last.response = "replay" /\ slot = "done"
      [] last.event = "finish" ->
            IF last.slot = "pending"
            THEN last.response = "receipt" /\ last.effect /\ slot = "done"
            ELSE last.response = "stale_connection" /\ ~last.effect /\ slot = last.slot
      [] last.event = "steer" -> last.effect /\ last.response = "moving" /\ slot = last.slot
      [] last.event = "reconnect" ->
            /\ last.response = "reconnected"
            /\ slot = IF last.slot = "done" THEN "done" ELSE "empty"
      [] last.event = "init" -> TRUE

SingleReceipt == commits = (IF slot = "done" THEN 1 ELSE 0)
=============================================================================
