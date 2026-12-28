-- 单人 PC 与同服机器人。只在 Studio 隔离档上布置射位、控制故障并记录两次写入之间的状态。
local run = game:GetService("RunService")
assert(run:IsStudio() and (run:IsServer() or run:IsClient()), "仅限 SE 试玩")
local server = run:IsServer()
local main = require(server and "server.main" or "client.main")
if main.contestProbe then return main.contestProbe.read() end

local world = game:GetService("World")
local runtime = main.runtime
local probe = { pc_side = "A", bot_side = "B" }
local botId = "contest"
local botKey = "bot_" .. botId

function probe.set_player_side(side)
  assert(side == "A" or side == "B", "playerSide 只能是 A 或 B")
  probe.pc_side = side
  probe.bot_side = side == "A" and "B" or "A"
  return table.concat({ "M1_SIDES", "pcSide=" .. probe.pc_side, "botSide=" .. probe.bot_side }, " ")
end

local function session(side)
  if not server then return assert(runtime.syncState.currentSnapshot) end
  if side == "B" then return runtime.registry.sessionsByAccount[botKey] end
  local found
  for _, actor in pairs(runtime.registry.sessionsByAccount) do
    if actor.actorKind == "player" then
      assert(not found, "只支持单人 PC")
      found = actor
    end
  end
  return assert(found, "请等玩家入场")
end

local function role_session(role)
  assert(role == "A" or role == "B", "未知角色侧 " .. tostring(role))
  if role == probe.pc_side then return session("A") end
  return session("B")
end

local function record_status(record)
  if not record then return "none" end
  return table.concat({ record.deathId, record.status, record.beri or "-", record.xpQuarters or "-" }, "/")
end

local function profile_fields(profile, add)
  local reconciliation = profile.reconciliation
  local incoming, outgoing = reconciliation.incomingKills, reconciliation.outgoingDeaths
  local last = profile.deathHistory[#profile.deathHistory]
  local pending, spawn = profile.pendingDeath, profile.revivalSpawn
  add("revision", profile.revision)
  add("balance", profile.wallet.beriBalance)
  add("diamonds", profile.wallet.diamondBalance)
  add("level", profile.growth.level)
  add("xp", profile.growth.xpQuarters / 4)
  add("skills", table.concat(profile.growth.skills, ","))
  add("owned", table.concat(profile.equipment.owned, ","))
  add("incoming", record_status(incoming[#incoming]))
  add("outgoing", record_status(outgoing[#outgoing]))
  add("inCount", #incoming)
  add("outCount", #outgoing)
  add("history", #profile.deathHistory)
  add("lastDeath", last and last.deathId)
  add("route", last and last.settlementMode)
  add("removed", last and last.removedSkill)
  add("order", pending and pending.hitOrder or last and last.hitOrder)
  add("frozen", pending and pending.frozenBounty)
  add("deferred", pending and #pending.postDeathRewards)
  add("frozenAt", pending and pending.frozenAtSeconds)
  add("spawned", spawn and spawn.firstSpawnAtSeconds)
  add("shieldDuration", spawn and spawn.spawnedConfirmed and spawn.shieldUntilSeconds - spawn.firstSpawnAtSeconds)
end

local function state_fields(current, add)
  local state = current.combat
  add("entry", current.entryId)
  add("voyage", current.voyageId)
  add("version", current.snapshotVersion)
  if not state then return end
  local reward, pickup, death = state.killReward, state.pickup, state.death
  add("hp", state.hp)
  add("maxHp", state.maxHp)
  add("ammo", state.ammoId)
  add("streak", state.streak)
  add("bounty", state.bounty)
  add("earned", state.bountyEarned)
  add("reward", record_status(reward))
  add("death", death and death.id)
  add("reviveAt", death and death.reviveAt)
  add("paused", death and death.paused)
  add("remaining", death and math.max(death.paused and 1 or 0, death.reviveAt - (main.gmClock and main.gmClock.now() or world:GetServerTime())))
  add("shield", state.shieldUntil)
  add("boost", state.boostUntil)
  add("sprint", state.sprintUntil)
  add("storm", state.stormUntil)
  add("rain", state.rainUntil)
  add("seal", state.sealedUntil)
  add("pickupId", pickup and pickup.id)
  add("row", pickup and pickup.row)
  add("xpQuarters", pickup and pickup.xpQuarters)
  add("pickupAt", pickup and pickup.at)
  add("status", pickup and pickup.status)
  add("moved", pickup and pickup.moved)
  add("wallet", state.growth and state.growth.balance)
  add("progress", state.growth and state.growth.experience)
  add("goal", state.growth and require("common.domain.growth").level_info(state.growth.level).xpToNext)
  add("diamondView", current.entitlements and current.entitlements.diamondBalance)
  add("cannon", state.cooldowns.cannon)
  add("torpedo", state.cooldowns.torpedo)
  local ship = require("common.domain.ship_stats").resolve(state)
  add("reload", require("common.domain.weapons").cooldown("cannon", ship.level, ship.learned))
  add("chosen", state.growth and table.concat(state.growth.skills, ","))
  add("choices", state.growth and table.concat(state.growth.choices, ","))
end

local function read_snapshot(current, roleLabel)
  local fields = { "M1_CONTEST", "run=" .. runtime.banner.runId }
  local function add(key, value) fields[#fields + 1] = key .. "=" .. tostring(value) end
  add("time", (main.gmClock and main.gmClock.now() or world:GetServerTime()))
  if roleLabel then add("role", roleLabel) end
  add("pcSide", probe.pc_side)
  add("botSide", probe.bot_side)
  add("present", current ~= nil)
  if current then state_fields(current, add) end
  local objects = server and runtime.areaState.objects or runtime.syncState.area.objects
  local bottles, salvos = 0, 0
  for _, object in pairs(objects) do
    if object.item == "chest" then add("chest", object.id) end
    if object.item == "bottle" then bottles = bottles + 1 end
    if object.kind == "salvo" then salvos = salvos + 1 end
  end
  add("bottles", bottles)
  add("salvos", salvos)
  if server then
    add("bodies", #main.shipBody:list_ship_poses())
    add("occupied", runtime.registry.occupiedCapacity)
    add("scope", main.profileBridge.isolation.testScope)
    add("clean", probe.clean)
    add("failedSpawn", probe.failedSpawn)
    local pickups = runtime.pickups
    if pickups then
      add("respawn", pickups.sites[1].respawnAt)
      add("chestAt", pickups.sites[1].activeFrom)
      add("bottleAt", pickups.nextBottleAt)
      add("batch", pickups.bottleSeq)
    end
    if current then
      local unit = main.shipBody:get_ship_unit(current.accountKey)
      local pose = unit and unit:GetPivot().Position
      add("hull", unit ~= nil)
      add("x", pose and pose.x)
      add("z", pose and pose.z)
      add("heading", current.shipHeadingDeg)
      local ship = main.shipBody:get_ship_pose(current.accountKey)
      add("inputSeq", ship and ship.lastInputSeq)
      add("moving", ship and ship.isMoving)
      if probe.story then
        local operations = {}
        for id, receipt in pairs(current.weaponReceipts) do
          if receipt and receipt.accepted then operations[#operations + 1] = id end
        end
        table.sort(operations)
        add("operations", table.concat(operations, ","))
      end
      local effects = runtime.effectsByAccount[current.accountKey]
      if effects then
        add("speed", require("server.rules.continuous_effects").speed_multiplier(
          effects, current.combat, (main.gmClock and main.gmClock.now() or world:GetServerTime())))
        add("reviveShield", effects.shieldReviveUntil)
        add("bottleShield", effects.shieldBottleUntil)
      end
      local lease = main.profileStore:get_active_lease(current.accountKey)
      if lease then profile_fields(lease.profile, add) end
    end
  else
    local bars, ships = 0, 0
    for _, visual in pairs(main.combatHud.vfx.shipVisuals) do
      if visual.barNode then bars = bars + 1 end
      if visual.hull then ships = ships + 1 end
    end
    add("bars", bars)
    add("ships", ships)
    add("controllable", current.controllable)
    add("claim", probe.lastClaim)
    add("reason", runtime.syncStats.reason)
    add("operation", runtime.syncStats.operationId)
    local presenter = main.rewardPresenter
    local models, notice = presenter:get_models(), presenter:get_notice()
    local count = 0
    for _, model in ipairs(models) do
      if model.item == "chest" then add("chestModel", model.id) else count = count + 1 end
    end
    add("bottleModels", count)
    add("notice", notice and notice.text:gsub("%s+", "_"))
    add("rainFx", presenter.rainUnit ~= nil)
    add("rewardPanel", presenter.panelNode and presenter.panelNode.Visible)
    add("listeners", runtime.syncStats.listeners)
    add("ownVisual", main.combatHud.vfx.shipVisuals[current.voyageId] ~= nil)
  end
  return table.concat(fields, " ")
end

function probe.read(side)
  return read_snapshot(session(side))
end

function probe.island_mark(heading, state)
  local center = require("common.domain.scene_config").get_scene().island.chest
  local pose = { headingDeg = heading, position = { x = 0, y = 0, z = 0 } }
  local stats = require("common.domain.ship_stats").resolve(state)
  local shot = require("common.domain.ballistics").project(stats, pose, { weapon = "cannon", aimMode = "tap" }, 0)
  local angle = math.rad(heading)
  local dx, dz = math.sin(angle), math.cos(angle)
  -- 满程前 1.75 米时炮弹下降到箱体高度。
  local range, origin = shot.range - 1.75, shot.salvo.origin
  return { x = center.x - origin.x - range * dx, z = center.z - origin.z - range * dz, dx = dx, dz = dz }
end

function probe.claim_status(id)
  local objects = server and runtime.areaState.objects or runtime.syncState.area.objects
  local fields = { "M1_COLLECTED", "id=" .. id, "inArea=" .. tostring(objects[id] ~= nil) }
  if server then
    local active = runtime.pickups.bottles[id] ~= nil
    for _, site in ipairs(runtime.pickups.sites) do
      if site.active and site.object.id == id then active = true end
    end
    fields[#fields + 1] = "inPool=" .. tostring(active)
  else
    local visible = false
    for _, model in ipairs(main.rewardPresenter:get_models()) do
      if model.id == id then visible = true end
    end
    fields[#fields + 1] = "model=" .. tostring(visible)
    fields[#fields + 1] = "claims=" .. tostring(probe.claimCounts[id] or 0)
  end
  return table.concat(fields, " ")
end

if not server then
  probe.claimCounts = {}
  local previous = runtime.hooks.onPickupClaim
  local function watch(instance, claim)
    probe.claimCounts[claim.id] = (probe.claimCounts[claim.id] or 0) + 1
    probe.lastClaim = claim.id .. "/" .. claim.voyageId
    if previous then previous(instance, claim) end
  end
  runtime.hooks.onPickupClaim = watch

  function probe.remember()
    local active = session()
    probe.oldControl = assert(main.m1Helm.lastControl, "先操船再记录旧航次输入")
    assert(probe.oldControl.voyageId == active.voyageId, "操船输入与当前航次不符")
    return active.voyageId
  end

  function probe.replay_control()
    runtime:send_message(assert(probe.oldControl))
    return tostring(probe.oldControl.inputSeq)
  end

  local purchaseObserver
  function probe.replay_purchase()
    local request = assert(main.shopProbe.lastPurchase, "先用配件商店购买实心弹")
    local receiptType = require("common.core.constants").MESSAGE_TYPES.SHIP_ACTION_RECEIPT
    probe.purchaseReply = "pending"
    purchaseObserver = runtime.remoteEvent.OnClientEvent:Connect(function(message)
      if type(message) == "table" and message.type == receiptType and message.operationId == request.operationId
        and message.action == "purchase_ammo" and message.accepted and message.ammoId == request.ammoId then
        probe.purchaseReply = message.operationId
        purchaseObserver:Disconnect()
        purchaseObserver = nil
      end
    end)
    runtime:send_message(request)
    return request.operationId
  end

  function probe.stop()
    if purchaseObserver then purchaseObserver:Disconnect() end
    if probe.story then probe.story.stop() end
    if runtime.hooks.onPickupClaim == watch then runtime.hooks.onPickupClaim = previous end
    main.contestProbe = nil
    return "stopped"
  end
  main.contestProbe = probe
  return probe.read()
end

local scope = main.profileBridge.isolation.testScope
assert(scope and scope:match("^m1_contest_%w+$") and not scope:match("^m1_contest_gm"), "请先绑定争夺验收域")
assert(session().voyageId and not session("B"), "需先出船并留一个空泊位")
local runner = require("server.host.bot_runner").new({
  runtime = runtime, shipBody = main.shipBody, profileBridge = main.profileBridge, routeTracker = main.routeTracker,
}, { testEnabled = true })
local joined = runner:spawn_bot(botId, { displayName = "试航乙" })
assert(joined.ok and joined.identity.accountKey == botKey, joined.reason or "机器人入场失败")

probe.runner, probe.botId, probe.session = runner, botId, session
probe.role_session = role_session
function probe.role_read(role)
  return read_snapshot(role_session(role), role)
end
local store = main.profileStore
local area = require("server.rules.area_sync")
local sea = runtime.pickups
local combat_protocol = require("common.protocol.combat_protocol")
local originalMutation = store.apply_account_mutation
local override = rawget(store, "apply_account_mutation")
local originalRng = main.progression.ledger.rng
local draws = { 2, 3, 6 }
main.progression.ledger.rng = function(first, last) return math.min(draws[first] or first, last) end
local writes = {}
local fault, loseReply
local function observe_write(self, params, now)
  local step = params.opType or "-"
  local account = params.accountKey == botKey and probe.bot_side or probe.pc_side
  local function log(status, profile)
    writes[#writes + 1] = table.concat({
      account, step, tostring(params.opId), status, profile and profile.revision or "-",
      profile and profile.wallet.beriBalance or "-", profile and profile.growth.xpQuarters or "-",
    }, " ")
  end
  if fault == step and not loseReply then
    log("interrupted")
    return { ok = false, status = "unknown", reason = "test_interruption" }
  end
  local result = originalMutation(self, params, now)
  if fault == step and loseReply and result.ok then
    fault, loseReply = nil, nil
    log("reply_lost", result.profile)
    return { ok = false, status = "unknown", reason = "test_reply_lost" }
  end
  local status = result.ok and (result.idempotentReplay and "replay" or "committed") or result.reason
  log(status or "failed", result.profile)
  return result
end
store.apply_account_mutation = observe_write

function probe.interrupt(step, afterWrite)
  assert(not step or step:match("^kill_"), "仅注入击沉结算故障")
  fault, loseReply = step, afterWrite
  return step or "resumed"
end

function probe.writes(first)
  return table.concat(writes, "\n", first or 1)
end

local botActionSeq = 0
local botPayloads = {}
local function submit_bot_payload(payload)
  local result = runner:submit_weapon(botId, nil, { payload = payload })
  return table.concat({
    "M1_BOT_ACTION",
    "action=" .. tostring(payload.action),
    "op=" .. tostring(payload.operationId),
    "result=" .. tostring(result.action),
    "accepted=" .. tostring(result.accepted),
    "reason=" .. tostring(result.reason or "nil"):gsub("%s+", "_"),
  }, " ")
end

function probe.bot_action(action, operationId)
  local actor = assert(session("B"), "机器人未入场")
  local intent = { action = action }
  if action == "purchase_ammo" or action == "select_ammo" then
    intent.ammoId = 2
  elseif action == "choose_skill" then
    local learned = actor.combat and actor.combat.growth and actor.combat.growth.skills or {}
    intent.skillId = 19
    intent.choiceNumber = #learned + 1
  else
    error("不支持的机器人动作 " .. tostring(action))
  end
  botActionSeq = botActionSeq + 1
  local opId = operationId or ("contest_" .. action .. "_" .. tostring(botActionSeq))
  local payload, buildReason = combat_protocol.build_ship_action(
    actor.entryId, actor.voyageId, opId, intent, actor.connectionEpoch)
  assert(payload, buildReason or "机器人动作构造失败")
  botPayloads[action] = payload
  return submit_bot_payload(payload)
end

function probe.replay_bot_action(action)
  local payload = assert(botPayloads[action], "请先执行该机器人动作 " .. tostring(action))
  return submit_bot_payload(payload)
end

function probe.verify()
  probe.fresh = "pending"
  game:GetService("Task"):Spawn(function()
    local lines = {}
    for _, side in ipairs({ "A", "B" }) do
      local current = assert(role_session(side))
      local result = store:read_account_profile(current)
      local fields = { side, "pc=" .. tostring(current.accountKey ~= botKey) }
      if result.ok and result.record then
        local profile = result.record
        local function add(key, value) fields[#fields + 1] = key .. "=" .. tostring(value) end
        profile_fields(profile, add)
        add("schema", profile.schemaVersion)
        add("growthXpQuarters", profile.growth.xpQuarters)
        add("ammo", profile.equipment.ammoId)
        add("choices", #profile.growth.choices)
        add("autoOwned", profile.entitlements.autoAimOwned)
        add("autoEnabled", profile.entitlements.autoAimEnabled)
        for i, death in ipairs(profile.deathHistory) do
          add("death" .. i, table.concat({ death.deathId, death.settlementMode, death.newVoyageId }, "/"))
        end
        for i, debit in ipairs(profile.reconciliation.outgoingDeaths) do
          add("debit" .. i, record_status(debit))
        end
        for i, credit in ipairs(profile.reconciliation.incomingKills) do
          add("credit" .. i, record_status(credit))
        end
      else
        fields[#fields + 1] = "failed=" .. tostring(result.reason)
      end
      lines[#lines + 1] = table.concat(fields, " ")
    end
    probe.fresh = table.concat(lines, "\n")
  end)
  return probe.fresh
end

-- 历史调试脚本会直接改动局内状态。统一验收域只允许正式航行、交火与领奖。
local function require_debug_scope()
  local token = scope:match("^m1_contest_([0-9a-f]+)$")
  assert(not token or #token ~= 12, "统一验收局禁止直接改动船、奖励和泊位")
end

function probe.place(side, x, z, heading)
  require_debug_scope()
  local current = assert(session(side))
  local unit = assert(main.shipBody:get_ship_unit(current.accountKey))
  local angle = math.rad(heading)
  unit:PivotTo(CFrame.LookAlong(Vector3.New(x, current.shipPosition.y, z),
    Vector3.New(math.sin(angle), 0, math.cos(angle)), Vector3.New(0, 1, 0)))
  return current.voyageId
end

function probe.duel()
  probe.place("A", 120, 60, 270)
  return probe.place("B", 89.35, 60, 90)
end

function probe.island(swap)
  for _, side in ipairs({ "A", "B" }) do
    local heading = (side == "A") ~= (swap == true) and 45 or -45
    local point = probe.island_mark(heading, session(side).combat)
    probe.place(side, point.x, point.z, heading)
  end
  return probe.read()
end

function probe.roll(pool, value)
  require("server.rules.pickups").set_roll(sea, pool, value)
  return pool .. "=" .. tostring(value)
end

-- 只移动一只已经刷出的瓶子，归属仍由下一步的真实船体接触决定。
function probe.bottle(side, roll, dx, dz)
  require_debug_scope()
  local first
  for _, record in pairs(sea.bottles) do
    if not first or record.object.batch < first.batch then first = record.object end
  end
  assert(first, "请等下一次刷新")
  local pos = assert(session(side).shipPosition)
  first.position = { x = pos.x + (dx or 0), y = first.position.y, z = pos.z + (dz or 0) }
  probe.roll("bottle", roll)
  assert(area.publish(runtime.areaState, first))
  sea.bottles[first.id].object = runtime.areaState.objects[first.id]
  return first.id
end

function probe.drift(blocked)
  require_debug_scope()
  local other = assert(session("B").shipPosition)
  sea.driftCandidates = {
    { x = 150, z = 150 }, { x = 187.5, z = 0 }, { x = 300, z = 262.5 },
    { x = other.x, z = other.z },
  }
  if not blocked then table.insert(sea.driftCandidates, { x = 60, z = 100 }) end
  return probe.bottle("A", 81)
end

function probe.hp(side, amount)
  require_debug_scope()
  local current = session(side)
  assert(amount > 0 and amount <= current.combat.maxHp and not current.combat.death)
  local state = require("common.protocol.combat_protocol").copy(current.combat)
  state.hp = amount
  assert(runtime:update_combat_state(current, state))
  return probe.read(side)
end

function probe.fund_shop()
  require_debug_scope()
  local player = session()
  main.progression:credit_reward(runtime, player, {
    eventType = "contest_start", businessId = "shop_begin", beri = 150,
  })
  return player.entryId
end

local spawnHook, capacities
function probe.hold_berths()
  require_debug_scope()
  assert(session().combat.death and not capacities, "需先阵亡，且尚未占泊")
  capacities = {}
  for _, point in ipairs(runtime.registry.spawnPoints) do
    capacities[point] = point.capacity
    point.capacity = 0
  end
  return "occupied"
end

function probe.release_berths(failFirst)
  assert(capacities, "请先占泊")
  for point, capacity in pairs(capacities) do point.capacity = capacity end
  capacities = nil
  if failFirst then
    local accountKey = session().accountKey
    spawnHook = assert(runtime.hooks.onSessionSpawned)
    runtime.hooks.onSessionSpawned = function(instance, current, player)
      if current.accountKey ~= accountKey then return spawnHook(instance, current, player) end
      runtime.hooks.onSessionSpawned = spawnHook
      spawnHook = nil
      probe.failedSpawn = (main.gmClock and main.gmClock.now() or world:GetServerTime())
      return false
    end
  end
  return "released"
end

local ammoWatch
function probe.watch_switch()
  assert(not ammoWatch, "已开始观察在途切弹")
  local pc = session("A")
  local target = assert(session("B"))
  assert(pc.combat.ammoId == 1 and target.combat.hp == 500, "切弹前需要霰弹和满血靶船")
  probe.ammoSwitch = "waiting"
  ammoWatch = run.Heartbeat:Connect(function()
    if pc.combat.ammoId ~= 2 then return end
    ammoWatch:Disconnect()
    ammoWatch = nil
    probe.ammoSwitch = "missed"
    for id, shot in pairs(runtime.areaState.shotsBySalvo) do
      local salvo = runtime.areaState.objects[id]
      if salvo and salvo.voyageId == pc.voyageId and salvo.weapon == "cannon" then
        probe.ammoSwitch = string.format(
          "M1_SWITCH id=%s ammo=%s damage=%s count=%d current=%d hp=%s fired=%.6f switched=%.6f ready=%.6f",
          id, salvo.ammo, tostring(shot.damage), #salvo.inFlight, pc.combat.ammoId, tostring(target.combat.hp),
          salvo.firedAt, (main.gmClock and main.gmClock.now() or world:GetServerTime()), pc.combat.cooldowns.cannon)
      end
    end
  end)
  return "ready"
end

function probe.fire(weapon)
  local result = runner:submit_weapon(botId, { weapon = weapon or "cannon", aimMode = "tap" })
  if result.accepted then probe.lastShot = result.payload end
  return result.accepted and result.message.salvo.id or result.reason
end

function probe.replay()
  local result = runner:replay_weapon(botId, assert(probe.lastShot))
  return result.action
end

function probe.stop()
  if probe.story then probe.story.stop() end
  fault = nil
  if ammoWatch then ammoWatch:Disconnect() end
  if capacities then probe.release_berths() end
  if spawnHook then runtime.hooks.onSessionSpawned = spawnHook end
  if sea then
    sea.driftCandidates = nil
    probe.roll("chest")
    probe.roll("bottle")
  end
  if store.apply_account_mutation == observe_write then store.apply_account_mutation = override end
  main.progression.ledger.rng = originalRng
  if not probe.stopping then
    probe.stopping = true
    runner:destroy_bot(botId, function(done)
      probe.clean = done.ok and done.residual and done.residual.isClean
    end)
  end
  local report = probe.read()
  if probe.clean then main.contestProbe = nil end
  return report
end

main.contestProbe = probe
return probe.read()
