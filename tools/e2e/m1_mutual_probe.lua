-- 仅记录正式三发齐射、阵亡和离场清理；购弹、航行、伤害和双档写入均走正式流程。
local run = game:GetService("RunService")
assert(run:IsServer() and run:IsStudio(), "仅限 SE 服务端试玩")
local main = require("server.main")
assert((main.profileBridge.isolation.testScope or ""):match("^m1_contest_%w+$"), "请使用隔离档")
local contest = assert(main.contestProbe, "请先加载争夺探针")
if main.mutualProbe then return main.mutualProbe.read() end

local world = game:GetService("World")
local runtime = main.runtime
local probe, trace = {}, {}
local function record(key, value)
  trace[#trace + 1] = key .. "=" .. tostring(value)
end

function probe.read()
  return "M1_MUTUAL run=" .. runtime.banner.runId .. " " .. table.concat(trace, " ")
end

local fire, sunk = runtime.hooks.onWeaponIntent, runtime.hooks.onShipSunk
local replyAt, leaveAt, opponentSalvo, step

local function launch(instance, actor, intent, now)
  local result = fire(instance, actor, intent, now)
  if intent.weapon ~= "cannon" then return result end
  local side = actor.actorKind == "player" and "A" or "B"
  if result.salvo then
    local salvo = result.salvo
    record(side .. "Op", intent.operationId)
    record(side .. "Salvo", salvo.id)
    record(side .. "Count", #salvo.inFlight)
    record(side .. "Ammo", salvo.ammo)
    record(side .. "Damage", result.shot and result.shot.damage or "nil")
    record(side .. "At", salvo.firedAt)
    if side == "A" then
      replyAt = now + 0.25
    else
      opponentSalvo = salvo.id
    end
  else
    record(side .. "Reason", result.reason)
  end
  return result
end

local function on_sunk(instance, event)
  local side = event.victim.actorKind == "player" and "A" or "B"
  record(side .. "Death", event.victim.combat.death.id)
  record(side .. "SunkAt", event.time)
  if side == "B" and probe.leave then leaveAt = event.time end
  if sunk then sunk(instance, event) end
end

function probe.arm(leave)
  assert(not step, "本轮已就绪")
  for _, side in ipairs({ "A", "B" }) do
    local actor = contest.session(side)
    local growth = actor.combat.growth
    assert(growth.level == 1 and growth.experience == 0 and growth.balance == 0
      and growth.skills[1] == 10 and actor.combat.ammoId == 2 and actor.combat.hp == 80
      and not actor.combat.death, "请先用正式流程购弹、切成实心弹并将双方打到 80 生命")
  end
  probe.leave = leave
  runtime.hooks.onWeaponIntent, runtime.hooks.onShipSunk = launch, on_sunk
  step = run.PreSimulation:Connect(function()
    local now = world:GetServerTime()
    if replyAt and now >= replyAt then
      replyAt = nil
      record("reply", contest.fire("cannon"))
    end
    if leaveAt then
      leaveAt = nil
      local field = runtime.areaState
      record("beforeLeave", field.objects[opponentSalvo] ~= nil)
      record("leaveAt", now)
      contest.stop()
      record("cleared", not field.objects[opponentSalvo] and not field.shotsBySalvo[opponentSalvo])
    end
  end)
  return probe.read()
end

function probe.replay_ledger()
  local settlement = require("server.rules.kill_settlement")
  local function repeat_write(actor, entry, method)
    local params = settlement.incident(entry)
    params.accountKey, params.entryId = actor.accountKey, actor.entryId
    params.businessId = entry.deathId
    main.profileBridge:enqueue_write(runtime, params, function(_, fields, now)
      local ledger = main.progression.ledger
      return ledger[method](ledger, fields, now)
    end)
  end
  for _, side in ipairs({ "A", "B" }) do
    local actor = contest.session(side)
    local records = main.profileStore:get_active_lease(actor.accountKey).profile.reconciliation
    local incoming, outgoing = records.incomingKills[1], records.outgoingDeaths[1]
    assert(#records.incomingKills == 1 and #records.outgoingDeaths == 1
      and incoming.status == "credited" and outgoing.status == "confirmed", "等待双方结清")
    repeat_write(actor, incoming, "credit_kill_reward")
    repeat_write(actor, outgoing, "confirm_kill_receipt")
  end
  return "queued"
end

function probe.stop()
  if step then step:Disconnect() end
  if runtime.hooks.onWeaponIntent == launch then runtime.hooks.onWeaponIntent = fire end
  if runtime.hooks.onShipSunk == on_sunk then runtime.hooks.onShipSunk = sunk end
  main.mutualProbe = nil
  return probe.read()
end

main.mutualProbe = probe
return probe.read()
