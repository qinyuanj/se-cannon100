-- 隔离档中固定购弹本金、射位、余血和单发炮数。命中、阵亡和双档写入走正式流程。
local run = game:GetService("RunService")
assert(run:IsServer() and run:IsStudio(), "仅限 SE 服务端试玩")
local main = require("server.main")
assert((main.profileBridge.isolation.testScope or ""):match("^m1_contest_%w+$"), "请使用隔离档")
local contest = assert(main.contestProbe, "请先加载争夺探针")
if main.mutualProbe then return main.mutualProbe.read() end

local combat = require("common.m1.combat_protocol")
local stats = require("common.m2.ship_stats")
local world = game:GetService("World")
local runtime = main.runtime
local probe, trace = {}, {}
local function record(key, value)
  trace[#trace + 1] = key .. "=" .. tostring(value)
end

function probe.read()
  return "M1_MUTUAL run=" .. runtime.banner.runId .. " " .. table.concat(trace, " ")
end

local function equip(actor, action, side)
  local payload = assert(combat.build_ship_action(actor.entryId, actor.voyageId,
    "mutual:" .. side .. ":" .. action, { action = action, ammoId = 2 }, actor.connectionEpoch))
  local result = runtime:submit_weapon_intent(actor, payload)
  record(side .. action, result.reason or result.action)
end

function probe.prepare()
  assert(not probe.prepared, "请先核对该轮购弹回执")
  for _, side in ipairs({ "A", "B" }) do
    local actor = contest.session(side)
    local growth = actor.combat.growth
    assert(growth.level == 1 and growth.experience == 0 and growth.balance == 0
      and growth.skills[1] == 10 and actor.combat.ammoId == 1 and not actor.combat.death, "需要全新双档")
  end
  probe.prepared = true
  for _, side in ipairs({ "A", "B" }) do
    local actor = contest.session(side)
    main.progression:credit_reward(runtime, actor, {
      eventType = "contest_start", businessId = "mutual_setup", beri = 100,
    }, function(result)
      record(side .. "funded", result.ok)
      if result.ok then
        equip(actor, "purchase_ammo", side)
        equip(actor, "select_ammo", side)
      end
    end)
  end
  return probe.read()
end

local fire, sunk = runtime.hooks.onWeaponIntent, runtime.hooks.onShipSunk
local replyAt, leaveAt, opponentSalvo, step
local function single_gun() return 1 end

local function launch(instance, actor, intent, now)
  if intent.weapon ~= "cannon" then return fire(instance, actor, intent, now) end
  local normalCount = stats.cannon_count
  stats.cannon_count = single_gun
  local ok, result = pcall(fire, instance, actor, intent, now)
  stats.cannon_count = normalCount
  assert(ok, result)
  local side = actor.actorKind == "player" and "A" or "B"
  if result.salvo then
    local salvo = result.salvo
    record(side .. "Op", intent.operationId)
    record(side .. "Salvo", salvo.id)
    record(side .. "Count", #salvo.inFlight)
    record(side .. "Ammo", salvo.ammo)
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
      and actor.combat.ammoId == 2 and not actor.combat.death, "请先等待购弹、切弹和扣款")
  end
  contest.place("A", 120, 60, 270)
  contest.place("B", 95, 61.6, 90)
  contest.hp("A", 80)
  contest.hp("B", 80)
  probe.leave = leave
  runtime.hooks.onWeaponIntent, runtime.hooks.onShipSunk = launch, on_sunk
  step = run.PreSimulation:Connect(function()
    local now = world:GetServerTime()
    if replyAt and now >= replyAt then
      replyAt = nil
      record("reply", contest.fire())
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
