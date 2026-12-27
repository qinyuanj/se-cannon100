local constants = require("common.m0.constants")
local registry = require("server.rules.session_registry")
local combat = require("common.m1.combat_protocol")
local kill_settlement = require("server.rules.kill_settlement")
local kill_coordinator = require("server.host.kill_coordinator")
local progression = require("server.host.progression")
local scene = require("common.m1.scene_config").get_scene()
local fixture = require("tests.support.combat_runtime_fixture")
local backend = require("tests.support.datastore_fixture")

local scopeSeq = 0

local function start_mutual()
  scopeSeq = scopeSeq + 1
  local dataStoreName = "se_cannon100_m1_mutual"
  local testScope = "m1_mutual_scope_" .. scopeSeq
  local backendFixture = backend.new()
  local bus
  local tasks = {}
  local guidSeq = 0
  local services = {
    World = { GetServerTime = function() return bus.now end },
    Task = { Spawn = function(_, fn) tasks[#tasks + 1] = fn end },
    RunService = { IsStudio = function() return true end },
  }
  local env = setmetatable({
    game = {
      GetService = function(_, name) return services[name] end,
      GenerateGUID = function()
        guidSeq = guidSeq + 1
        return "mutual-guid-" .. guidSeq
      end,
    },
    print = function() end,
  }, { __index = _G })
  local datastore_bridge = assert(loadfile("server/host/datastore_bridge.lua", "t", env))()
  local bridge = datastore_bridge.new({
    storage = backendFixture:open_handle(dataStoreName, testScope, "world"),
    mapId = "m1_mutual_map",
    environment = "studio_test",
    dataStoreName = dataStoreName,
    testScope = testScope,
    testAccountAlias = "mutual_alpha",
    leaseTtlSeconds = 300,
  })
  local service = progression.new(bridge)
  local hooks = {
    combat = { scene = scene, sweep = function() end },
    progression = service,
    requiresRecovery = function() return true end,
  }
  bus = fixture.start(hooks, {})

  function bus:session(accountKey)
    return registry.get_session(self.server.registry, accountKey)
  end

  function bus:profile(accountKey)
    local lease = bridge.store:get_active_lease(accountKey)
    return lease and lease.profile or nil
  end

  function bus:has_tasks()
    return #tasks > 0
  end

  function bus:run_task()
    if #tasks > 0 then
      table.remove(tasks, 1)()
      return true
    end
    self:step(0)
    return false
  end

  function bus:drain_until(predicate, maxLoops)
    for _ = 1, maxLoops or 1000 do
      if predicate() then return true end
      if #tasks == 0 then
        self:step(0)
        if #tasks == 0 then return predicate() end
      end
      table.remove(tasks, 1)()
    end
    return predicate()
  end

  local function recover(accountKey, entryId, actorKind, seed)
    local acquired = bridge.store:acquire_entry({
      accountKey = accountKey,
      entryId = entryId,
      actorKind = actorKind,
      ownerId = "owner_" .. accountKey,
      testAccountAlias = accountKey,
    }, bus.now)
    assert.is_true(acquired.ok, tostring(acquired.reason))
    local seeded = bridge.store:apply_account_mutation({
      accountKey = accountKey,
      entryId = entryId,
      mutator = function(draft)
        draft.growth = { level = 1, xpQuarters = 0, skills = { 10 }, choices = {} }
        draft.equipment.owned = { 1, 2, 6, 14, 20 }
        draft.equipment.ammoId = 2
        draft.wallet.beriBalance = 0
        if seed then seed(draft) end
        return true
      end,
    }, bus.now)
    assert.is_true(seeded.ok, tostring(seeded.reason))
    local recovered = bus.server:complete_recovery(accountKey, seeded.sessionProfileData)
    assert.is_truthy(recovered)
  end

  recover("alpha", bus:session("alpha").entryId, constants.ACTOR_KINDS.PLAYER)
  bus.server:register_bot({ accountKey = "bravo", requiresRecovery = true })
  recover("bravo", bus:session("bravo").entryId, constants.ACTOR_KINDS.LOCAL_BOT)
  assert.is_true(bus:drain_until(function()
    local alpha, bravo = bus:session("alpha"), bus:session("bravo")
    return alpha and bravo and alpha.combat and bravo.combat
      and alpha.combat.ammoId == 2 and bravo.combat.ammoId == 2
  end))

  bus.bridge, bus.service, bus.backendFixture, bus.tasks = bridge, service, backendFixture, tasks
  return bus
end

local function solid_aim(direction)
  return {
    weapon = "cannon",
    aimMode = "tap",
    direction = direction,
    rangeFraction = 1,
  }
end

local function fire_at_each_other(bus)
  local alpha, bravo = bus:session("alpha"), bus:session("bravo")
  bus.server:update_ship_pose("alpha", { x = 0, y = 0.5, z = 0 }, 0)
  bus.server:update_ship_pose("bravo", { x = 0, y = 0.5, z = 25 }, 180)
  bus.server:update_combat_state(alpha, { hp = 80, cooldowns = {} })
  bus.server:update_combat_state(bravo, { hp = 80, cooldowns = {} })
  bus:step(0)
  local alphaMessage = assert(combat.build_weapon_intent(
    alpha.entryId, alpha.voyageId, "mutual_alpha_fire", solid_aim({ x = 0, z = 1 }),
    alpha.connectionEpoch
  ))
  assert.is_true(bus.server:submit_weapon_intent(alpha, alphaMessage).message.accepted)
  bus:step(0.2)
  local bravoMessage = assert(combat.build_weapon_intent(
    bravo.entryId, bravo.voyageId, "mutual_bravo_fire", solid_aim({ x = 0, z = -1 }),
    bravo.connectionEpoch
  ))
  assert.is_true(bus.server:submit_weapon_intent(bravo, bravoMessage).message.accepted)
  bus:step(1.05)
  assert.is_nil(bus:session("alpha").combat.death)
  local bravoDeath = assert(bus:session("bravo").combat.death)
  bus:step(0.2)
  local alphaDeath = assert(bus:session("alpha").combat.death)
  return alphaDeath, bravoDeath
end

local function settle_flows(bus, alphaDeath, bravoDeath)
  return bus:drain_until(function()
    local alphaProfile, bravoProfile = bus:profile("alpha"), bus:profile("bravo")
    if not alphaProfile or not bravoProfile then return false end
    local alphaIncoming = kill_settlement.find_record(
      alphaProfile.reconciliation.incomingKills, bravoDeath.id
    )
    local bravoIncoming = kill_settlement.find_record(
      bravoProfile.reconciliation.incomingKills, alphaDeath.id
    )
    local alphaOutgoing = kill_settlement.find_record(
      alphaProfile.reconciliation.outgoingDeaths, alphaDeath.id
    )
    local bravoOutgoing = kill_settlement.find_record(
      bravoProfile.reconciliation.outgoingDeaths, bravoDeath.id
    )
    return alphaIncoming and alphaIncoming.status == kill_settlement.INCOMING.CREDITED
      and bravoIncoming and bravoIncoming.status == kill_settlement.INCOMING.CREDITED
      and alphaOutgoing and alphaOutgoing.status == kill_settlement.OUTGOING.CONFIRMED
      and bravoOutgoing and bravoOutgoing.status == kill_settlement.OUTGOING.CONFIRMED
      and not next(bus.service.revival.kills.flows)
  end, 1000)
end

local function revive_both(bus, alphaDeath, bravoDeath)
  bus:step(16)
  return bus:drain_until(function()
    local alphaProfile, bravoProfile = bus:profile("alpha"), bus:profile("bravo")
    local alpha, bravo = bus:session("alpha"), bus:session("bravo")
    return alpha and bravo
      and alphaProfile and bravoProfile
      and not alphaProfile.pendingDeath and not bravoProfile.pendingDeath
      and alpha.voyageId ~= alphaDeath.id:gsub(":death$", "")
      and bravo.voyageId ~= bravoDeath.id:gsub(":death$", "")
      and alphaProfile.revivalSpawn and alphaProfile.revivalSpawn.spawnedConfirmed
      and bravoProfile.revivalSpawn and bravoProfile.revivalSpawn.spawnedConfirmed
  end, 3000)
end

local function advance_when_idle(bus, seconds)
  local guard = 0
  while bus:has_tasks() and guard < 1000 do
    assert.is_true(bus:run_task())
    guard = guard + 1
  end
  bus:step(seconds or constants.SYNC_RETRY_INTERVAL_SECONDS)
end

describe("M1-C2 互杀、双档恢复与余弹清理", function()
  it("两账号 80 生命与实心弹互杀：乙先沉、余弹后沉甲，普通复活各得 60", function()
    local bus = start_mutual()
    local alphaDeath, bravoDeath = fire_at_each_other(bus)
    assert.is_true(settle_flows(bus, alphaDeath, bravoDeath))

    local alphaProfile, bravoProfile = bus:profile("alpha"), bus:profile("bravo")
    assert.are.equal(60, alphaProfile.wallet.beriBalance)
    assert.are.equal(0, bravoProfile.wallet.beriBalance)
    assert.are.equal(200, alphaProfile.growth.xpQuarters)
    assert.are.equal(0, bravoProfile.growth.xpQuarters)
    assert.are.equal(1, #bravoProfile.pendingDeath.postDeathRewards)
    assert.are.equal(60, bravoProfile.pendingDeath.postDeathRewards[1].beri)
    assert.is_true(bravoProfile.pendingDeath.hitOrder < alphaProfile.pendingDeath.hitOrder)
    assert.are.equal(bravoProfile.pendingDeath.hitOrder,
      alphaProfile.reconciliation.incomingKills[1].hitOrder)
    assert.are.equal(alphaProfile.pendingDeath.hitOrder,
      bravoProfile.pendingDeath.postDeathRewards[1].hitOrder)

    assert.is_true(revive_both(bus, alphaDeath, bravoDeath))
    alphaProfile, bravoProfile = bus:profile("alpha"), bus:profile("bravo")
    assert.are.same({ 1, 0, 60 }, {
      alphaProfile.growth.level, alphaProfile.growth.xpQuarters, alphaProfile.wallet.beriBalance,
    })
    assert.are.same({ 1, 200, 60 }, {
      bravoProfile.growth.level, bravoProfile.growth.xpQuarters, bravoProfile.wallet.beriBalance,
    })
    assert.are.same({ 0, 60 }, {
      bus:session("alpha").combat.growth.experience, bus:session("alpha").combat.growth.balance,
    })
    assert.are.same({ 50, 60 }, {
      bus:session("bravo").combat.growth.experience, bus:session("bravo").combat.growth.balance,
    })
    assert.are.equal(1, #alphaProfile.deathHistory)
    assert.are.equal(1, #bravoProfile.deathHistory)
    assert.are.equal(alphaDeath.id, alphaProfile.deathHistory[1].deathId)
    assert.are.equal(bravoDeath.id, bravoProfile.deathHistory[1].deathId)
  end)

  it("双方登记、确认、到账、回执写后丢回包都只交付一次并补齐最终回执", function()
    local bus = start_mutual()
    local store = bus.bridge.store
    local original = store.apply_business_event
    local injected = {}
    local stageTypes = {
      kill_settlement.EVENT_TYPE.CLUE,
      kill_settlement.EVENT_TYPE.CONFIRM,
      kill_settlement.EVENT_TYPE.CREDIT,
      kill_settlement.EVENT_TYPE.RECEIPT,
    }
    local wanted = {}
    for _, accountKey in ipairs({ "alpha", "bravo" }) do
      for _, eventType in ipairs(stageTypes) do
        wanted[accountKey .. ":" .. eventType] = true
      end
    end
    function store:apply_business_event(params, now)
      local applied = original(self, params, now)
      local key = params.accountKey .. ":" .. params.eventType
      if wanted[key] and not injected[key] and applied.ok then
        -- apply_business_event 将 eventType 归一到 opType，由 ledger 调用时仍保留入参。
        injected[key] = true
        return { ok = false, reason = "lost_reply_after_commit" }
      end
      return applied
    end

    local alphaDeath, bravoDeath = fire_at_each_other(bus)
    local completed = false
    for _ = 1, 40 do
      if settle_flows(bus, alphaDeath, bravoDeath) then
        completed = true
        break
      end
      advance_when_idle(bus)
    end
    assert.is_true(completed)
    for key in pairs(wanted) do
      assert.is_true(injected[key] == true, key)
    end
    local alphaProfile, bravoProfile = bus:profile("alpha"), bus:profile("bravo")
    assert.are.equal(60, alphaProfile.wallet.beriBalance)
    assert.are.equal(0, bravoProfile.wallet.beriBalance)
    assert.are.equal(60, bravoProfile.pendingDeath.postDeathRewards[1].beri)
    assert.is_true(revive_both(bus, alphaDeath, bravoDeath))
    assert.are.equal(0, bus:profile("alpha").growth.xpQuarters)
    assert.are.equal(200, bus:profile("bravo").growth.xpQuarters)
    assert.are.equal(60, bus:profile("alpha").wallet.beriBalance)
    assert.are.equal(60, bus:profile("bravo").wallet.beriBalance)
  end)

  it("确认后只由阵亡方重进会继续到账，到账后只由击沉方重进会补齐回执", function()
    for _, blockedStage in ipairs({ "confirm_done", "receipt_pending" }) do
      local bus = start_mutual()
      local store = bus.bridge.store
      local original = store.apply_business_event
      local blocked = true
      local blockedType = blockedStage == "confirm_done"
        and kill_settlement.EVENT_TYPE.CREDIT
        or kill_settlement.EVENT_TYPE.RECEIPT
      function store:apply_business_event(params, now)
        if blocked and params.eventType == blockedType then
          return { ok = false, reason = "temporarily_blocked" }
        end
        return original(self, params, now)
      end

      local alpha = bus:session("alpha")
      local bravo = bus:session("bravo")
      bus.server:update_ship_pose("alpha", { x = 0, y = 0.5, z = 0 }, 0)
      bus.server:update_ship_pose("bravo", { x = 0, y = 0.5, z = 25 }, 180)
      bus.server:update_combat_state(alpha, { hp = 80, cooldowns = {} })
      bus.server:update_combat_state(bravo, { hp = 80, cooldowns = {} })
      bus:step(0)
      local message = assert(combat.build_weapon_intent(
        alpha.entryId, alpha.voyageId, "single_kill_" .. blockedStage, solid_aim({ x = 0, z = 1 }),
        alpha.connectionEpoch
      ))
      assert.is_true(bus.server:submit_weapon_intent(alpha, message).message.accepted)
      bus:step(1.25)
      local death = assert(bus:session("bravo").combat.death)
      local reached = bus:drain_until(function()
        local alphaProfile, bravoProfile = bus:profile("alpha"), bus:profile("bravo")
        local clue = kill_settlement.find_record(alphaProfile.reconciliation.incomingKills, death.id)
        local outgoing = kill_settlement.find_record(bravoProfile.reconciliation.outgoingDeaths, death.id)
        if not clue or not outgoing then return false end
        if blockedStage == "confirm_done" then
          return clue.status == kill_settlement.INCOMING.CLUE_PENDING
            and outgoing.status == kill_settlement.OUTGOING.PENDING
        end
        return clue.status == kill_settlement.INCOMING.CREDITED
          and outgoing.status == kill_settlement.OUTGOING.PENDING
      end, 1000)
      assert.is_true(reached, blockedStage)

      while #bus.tasks > 0 do table.remove(bus.tasks, 1) end
      bus.service.revival.kills = kill_coordinator.new(bus.service)
      local rejoining = blockedStage == "confirm_done" and "bravo" or "alpha"
      bus.service:reconcile_kills(bus.server, bus:session(rejoining))
      blocked = false
      local finished = false
      for _ = 1, 20 do
        local alphaProfile, bravoProfile = bus:profile("alpha"), bus:profile("bravo")
        local clue = kill_settlement.find_record(alphaProfile.reconciliation.incomingKills, death.id)
        local outgoing = kill_settlement.find_record(bravoProfile.reconciliation.outgoingDeaths, death.id)
        if clue and clue.status == kill_settlement.INCOMING.CREDITED
          and outgoing and outgoing.status == kill_settlement.OUTGOING.CONFIRMED then
          finished = true
          break
        end
        advance_when_idle(bus)
      end
      assert.is_true(finished, blockedStage)
      assert.are.equal(60, bus:profile("alpha").wallet.beriBalance, blockedStage)
      assert.are.equal(200, bus:profile("alpha").growth.xpQuarters, blockedStage)
    end
  end)

  it("登记、确认、到账、回执任一写后丢回执并丢失协调器内存，单侧重进仍补齐且不重复", function()
    local stages = {
      {
        name = "register",
        eventType = kill_settlement.EVENT_TYPE.CLUE,
        accountKey = "alpha",
        rejoining = "alpha",
        reached = function(clue, outgoing)
          return clue and clue.status == kill_settlement.INCOMING.CLUE_PENDING
            and not outgoing
        end,
      },
      {
        name = "confirm",
        eventType = kill_settlement.EVENT_TYPE.CONFIRM,
        accountKey = "bravo",
        rejoining = "bravo",
        reached = function(clue, outgoing)
          return clue and clue.status == kill_settlement.INCOMING.CLUE_PENDING
            and outgoing and outgoing.status == kill_settlement.OUTGOING.PENDING
        end,
      },
      {
        name = "credit",
        eventType = kill_settlement.EVENT_TYPE.CREDIT,
        accountKey = "alpha",
        rejoining = "alpha",
        reached = function(clue, outgoing)
          return clue and clue.status == kill_settlement.INCOMING.CREDITED
            and outgoing and outgoing.status == kill_settlement.OUTGOING.PENDING
        end,
      },
      {
        name = "receipt",
        eventType = kill_settlement.EVENT_TYPE.RECEIPT,
        accountKey = "bravo",
        rejoining = "bravo",
        reached = function(clue, outgoing)
          return clue and clue.status == kill_settlement.INCOMING.CREDITED
            and outgoing and outgoing.status == kill_settlement.OUTGOING.CONFIRMED
        end,
      },
    }

    for _, stage in ipairs(stages) do
      local bus = start_mutual()
      local store = bus.bridge.store
      local original = store.apply_business_event
      local injected = false
      function store:apply_business_event(params, now)
        local applied = original(self, params, now)
        if not injected and applied.ok and params.accountKey == stage.accountKey
          and params.eventType == stage.eventType then
          injected = true
          return { ok = false, reason = "lost_reply_after_commit" }
        end
        return applied
      end

      local alpha, bravo = bus:session("alpha"), bus:session("bravo")
      bus.server:update_ship_pose("alpha", { x = 0, y = 0.5, z = 0 }, 0)
      bus.server:update_ship_pose("bravo", { x = 0, y = 0.5, z = 25 }, 180)
      bus.server:update_combat_state(alpha, { hp = 80, cooldowns = {} })
      bus.server:update_combat_state(bravo, { hp = 80, cooldowns = {} })
      bus:step(0)
      local message = assert(combat.build_weapon_intent(
        alpha.entryId, alpha.voyageId, "lost_reset_" .. stage.name,
        solid_aim({ x = 0, z = 1 }), alpha.connectionEpoch
      ))
      assert.is_true(bus.server:submit_weapon_intent(alpha, message).message.accepted)
      bus:step(1.25)
      local death = assert(bus:session("bravo").combat.death)
      local reached = bus:drain_until(function()
        local alphaProfile, bravoProfile = bus:profile("alpha"), bus:profile("bravo")
        local clue = kill_settlement.find_record(alphaProfile.reconciliation.incomingKills, death.id)
        local outgoing = kill_settlement.find_record(
          bravoProfile.reconciliation.outgoingDeaths, death.id
        )
        return injected and stage.reached(clue, outgoing)
      end, 1000)
      assert.is_true(reached, stage.name)

      while #bus.tasks > 0 do table.remove(bus.tasks, 1) end
      bus.service.revival.kills = kill_coordinator.new(bus.service)
      bus.service:reconcile_kills(bus.server, bus:session(stage.rejoining))
      local finished = false
      for _ = 1, 20 do
        local alphaProfile, bravoProfile = bus:profile("alpha"), bus:profile("bravo")
        local clue = kill_settlement.find_record(alphaProfile.reconciliation.incomingKills, death.id)
        local outgoing = kill_settlement.find_record(
          bravoProfile.reconciliation.outgoingDeaths, death.id
        )
        if clue and clue.status == kill_settlement.INCOMING.CREDITED
          and clue.creditedAtSeconds ~= nil and outgoing
          and outgoing.status == kill_settlement.OUTGOING.CONFIRMED
          and outgoing.receiptConfirmedAtSeconds ~= nil
          and not next(bus.service.revival.kills.flows) then
          finished = true
          break
        end
        advance_when_idle(bus)
      end
      assert.is_true(finished, stage.name)
      assert.are.equal(60, bus:profile("alpha").wallet.beriBalance, stage.name)
      assert.are.equal(200, bus:profile("alpha").growth.xpQuarters, stage.name)
      bus.service:reconcile_kills(bus.server, bus:session("alpha"))
      bus.service:reconcile_kills(bus.server, bus:session("bravo"))
      assert.are.equal(60, bus:profile("alpha").wallet.beriBalance, stage.name)
      assert.are.equal(200, bus:profile("alpha").growth.xpQuarters, stage.name)
    end
  end)

  it("已完成旧记录重复对账和重复交付不重复入账，乙正式离场回收在途弹", function()
    local bus = start_mutual()
    local alphaDeath, bravoDeath = fire_at_each_other(bus)
    assert.is_true(settle_flows(bus, alphaDeath, bravoDeath))
    local alphaProfile, bravoProfile = bus:profile("alpha"), bus:profile("bravo")
    local alphaClue = assert(kill_settlement.find_record(
      alphaProfile.reconciliation.incomingKills, bravoDeath.id
    ))
    local bravoOutgoing = assert(kill_settlement.find_record(
      bravoProfile.reconciliation.outgoingDeaths, bravoDeath.id
    ))
    local creditParams = kill_settlement.incident(alphaClue)
    creditParams.accountKey = "alpha"
    creditParams.entryId = bus:session("alpha").entryId
    creditParams.businessId = bravoDeath.id
    local duplicateCredit = bus.service.ledger:credit_kill_reward(creditParams, bus.now + 1)
    assert.is_true(duplicateCredit.ok)
    assert.is_false(duplicateCredit.mutated)
    local duplicateReceipt = bus.service.ledger:confirm_kill_receipt({
      accountKey = "bravo", entryId = bus:session("bravo").entryId, deathId = bravoDeath.id,
      killerAccountKey = "alpha",
    }, bus.now + 1)
    assert.is_true(duplicateReceipt.ok)
    assert.is_false(duplicateReceipt.mutated)
    assert.are.equal(60, bus:profile("alpha").wallet.beriBalance)
    assert.are.equal(0, bus:profile("bravo").wallet.beriBalance)
    assert.are.equal(60, bus:profile("bravo").pendingDeath.postDeathRewards[1].beri)
    bus.service:reconcile_kills(bus.server, bus:session("alpha"))
    bus.service:reconcile_kills(bus.server, bus:session("bravo"))
    assert.are.equal(0, #bus.tasks)
    assert.are.equal(60, bus:profile("alpha").wallet.beriBalance)
    assert.are.equal(0, bus:profile("bravo").wallet.beriBalance)
    assert.are.equal(kill_settlement.OUTGOING.CONFIRMED, bravoOutgoing.status)

    local leaveBus = start_mutual()
    local alpha, bravo = leaveBus:session("alpha"), leaveBus:session("bravo")
    leaveBus.server:update_ship_pose("alpha", { x = 0, y = 0.5, z = 0 }, 0)
    leaveBus.server:update_ship_pose("bravo", { x = 0, y = 0.5, z = 25 }, 180)
    leaveBus.server:update_combat_state(alpha, { hp = 80, cooldowns = {} })
    leaveBus.server:update_combat_state(bravo, { hp = 80, cooldowns = {} })
    leaveBus:step(0)
    local message = assert(combat.build_weapon_intent(
      bravo.entryId, bravo.voyageId, "leave_midair", solid_aim({ x = 0, z = -1 }),
      bravo.connectionEpoch
    ))
    assert.is_true(leaveBus.server:submit_weapon_intent(bravo, message).message.accepted)
    local has_bravo_shot = false
    for id, object in pairs(leaveBus.server.areaState.objects) do
      local shot = leaveBus.server.areaState.shotsBySalvo[id]
      if object.voyageId == bravo.voyageId or (shot and shot.entryId == bravo.entryId) then
        has_bravo_shot = true
      end
    end
    assert.is_true(has_bravo_shot)
    assert.are.equal("cleanup_ship", leaveBus.server:remove_bot("bravo").action)
    assert.is_true(leaveBus:drain_until(function()
      for id, object in pairs(leaveBus.server.areaState.objects) do
        local shot = leaveBus.server.areaState.shotsBySalvo[id]
        if object.voyageId == bravo.voyageId or (shot and shot.entryId == bravo.entryId) then
          return false
        end
      end
      return true
    end, 100))
    leaveBus:step(1.5)
    assert.is_nil(leaveBus:session("bravo"))
    assert.are.equal(80, leaveBus:session("alpha").combat.hp)
    assert.is_nil(leaveBus:session("alpha").combat.death)
  end)
end)
