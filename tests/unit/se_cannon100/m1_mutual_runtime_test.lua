local start_two = require("tests.support.kill_runtime_fixture")
local combat = require("common.protocol.combat_protocol")
local profile_schema = require("server.rules.profile_schema")
local kill_settlement = require("server.rules.kill_settlement")
local kill_coordinator = require("server.host.kill_coordinator")

local function start_mutual()
  local bus = start_two(function(profile)
    profile.equipment.owned = { 1, 2, 6, 14, 20 }
    profile.equipment.ammoId = 2
    profile.wallet.beriBalance = 0
  end)
  bus.server.hooks.onSessionCleanup = bus.saveOnCleanup
  bus.server:update_ship_pose("alpha", { x = 0, y = 0.5, z = 0 }, 0)
  bus.server:update_ship_pose("bravo", { x = 0, y = 0.5, z = 25 }, 180)
  for _, key in ipairs({ "alpha", "bravo" }) do
    bus.server:update_combat_state(bus:session(key), { hp = 80, cooldowns = {} })
  end
  bus:step(0)
  return bus
end

local function fire(bus, key)
  local ship = bus:session(key)
  local intent = assert(combat.build_weapon_intent(ship.entryId, ship.voyageId, "solid_" .. key,
    { weapon = "cannon", aimMode = "tap", direction = { x = 0, z = key == "alpha" and 1 or -1 }, rangeFraction = 1 },
    ship.connectionEpoch))
  local result = bus.server:submit_weapon_intent(ship, intent)
  assert.is_true(result.message.accepted)
  assert.are.equal("solid", result.message.salvo.ammo)
  return result.message.salvo.id
end

local function exchange(bus)
  fire(bus, "alpha")
  bus:step(0.2)
  local salvo = fire(bus, "bravo")
  bus:step(1.05)
  assert.is_nil(bus:session("alpha").combat.death)
  local first = assert(bus:session("bravo").combat.death)
  return first, salvo
end

local function confirm_both(bus)
  local bravoDeath = exchange(bus)
  bus:step(0.2)
  local alphaDeath = assert(bus:session("alpha").combat.death)
  bus:drain()
  for _ = 1, 4 do
    if not next(bus.service.revival.kills.flows) then break end
    bus:step(1)
    bus:drain()
  end
  assert.is_nil(next(bus.service.revival.kills.flows))
  for _, key in ipairs({ "alpha", "bravo" }) do
    local records = bus:profile(key).reconciliation
    assert.are.equal("credited", records.incomingKills[1].status)
    assert.are.equal("confirmed", records.outgoingDeaths[1].status)
  end
  return alphaDeath, bravoDeath
end

local function revive_both(bus)
  bus:step(16)
  bus:drain()
  for _, key in ipairs({ "alpha", "bravo" }) do
    local record = bus:profile(key)
    assert.is_true(record.revivalSpawn.spawnedConfirmed)
    assert.is_nil(record.pendingDeath)
    assert.are.equal(record.revivalSpawn.voyageId, bus:session(key).voyageId)
    assert.are.equal(60, record.wallet.beriBalance)
  end
end

local function replay_both_ledgers(bus)
  local before = {}
  for _, key in ipairs({ "alpha", "bravo" }) do
    local lease = assert(bus.bridge.store:get_active_lease(key))
    assert.is_true(bus.bridge.store:release_entry({
      accountKey = key,
      entryId = lease.entryId,
    }, bus.now).ok)
    local acquired = bus.bridge.store:acquire_entry({
      accountKey = key,
      entryId = "rejoined-" .. key,
      actorKind = lease.actorKind,
      ownerId = "rejoined-owner-" .. key,
      testAccountAlias = key,
    }, bus.now + 1)
    assert.is_true(acquired.ok, acquired.reason)
    before[key] = profile_schema.deep_copy(acquired.profile)
  end

  for _, key in ipairs({ "alpha", "bravo" }) do
    local lease = assert(bus.bridge.store:get_active_lease(key))
    local profile = lease.profile
    local actions = {
      { method = "register_kill_clue", event = kill_settlement.INCOMING.CREDITED,
        record = assert(profile.reconciliation.incomingKills[1]) },
      { method = "credit_kill_reward", event = kill_settlement.INCOMING.CREDITED,
        record = assert(profile.reconciliation.incomingKills[1]) },
      { method = "confirm_kill_death", event = kill_settlement.OUTGOING.CONFIRMED,
        record = assert(profile.reconciliation.outgoingDeaths[1]) },
      { method = "confirm_kill_receipt", event = kill_settlement.OUTGOING.CONFIRMED,
        record = assert(profile.reconciliation.outgoingDeaths[1]) },
    }
    for _, action in ipairs(actions) do
      assert.are.equal(action.event, action.record.status)
      local replay = kill_settlement.incident(action.record)
      replay.accountKey, replay.entryId = key, lease.entryId
      local result = bus.service.ledger[action.method](bus.service.ledger, replay, bus.now + 1)
      assert.is_true(result.ok, key .. ":" .. action.method .. ":" .. tostring(result.reason))
      assert.is_true(result.idempotentReplay, key .. ":" .. action.method)
      assert.is_false(result.mutated, key .. ":" .. action.method)
      assert.are.equal(before[key].revision, result.revision, key .. ":" .. action.method)
    end
    assert.are.same(before[key], bus.bridge.store:get_active_lease(key).profile)
  end
  assert.are.same({ 1, 0, 60, 60, 200 }, {
    bus:profile("alpha").growth.level,
    bus:profile("alpha").growth.xpQuarters,
    bus:profile("alpha").wallet.beriBalance,
    bus:profile("bravo").wallet.beriBalance,
    bus:profile("bravo").growth.xpQuarters,
  })
end

describe("M1-C2 互杀、双档恢复与余弹清理", function()
  it("普通复活后双方换代重放全部八笔操作，原双档逐字段保持一致", function()
    local bus = start_mutual()
    confirm_both(bus)
    revive_both(bus)
    replay_both_ledgers(bus)
  end)

  it("乙先沉后由余弹反杀，普通复活后各得 60，只有乙保留 50 经验", function()
    local bus = start_mutual()
    local alphaDeath, bravoDeath = confirm_both(bus)
    local alphaProfile, bravoProfile = bus:profile("alpha"), bus:profile("bravo")
    assert.are.equal(60, alphaProfile.wallet.beriBalance)
    assert.are.equal(0, bravoProfile.wallet.beriBalance)
    assert.are.equal(200, alphaProfile.growth.xpQuarters)
    assert.are.equal(0, bravoProfile.growth.xpQuarters)
    assert.are.equal(1, #bravoProfile.pendingDeath.postDeathRewards)
    assert.are.equal(60, bravoProfile.pendingDeath.postDeathRewards[1].beri)
    assert.are.equal(0, bravoProfile.statistics.entry.bountyEarned)
    assert.are.equal(0, bravoProfile.statistics.history.bountyEarned)
    assert.are.equal(0, bus:session("bravo").combat.bountyEarned)
    assert.is_true(bravoProfile.pendingDeath.hitOrder < alphaProfile.pendingDeath.hitOrder)
    assert.are.equal(bravoProfile.pendingDeath.hitOrder,
      alphaProfile.reconciliation.incomingKills[1].hitOrder)
    assert.are.equal(alphaProfile.pendingDeath.hitOrder,
      bravoProfile.pendingDeath.postDeathRewards[1].hitOrder)

    revive_both(bus)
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
    assert.are.equal(60, bravoProfile.statistics.entry.bountyEarned)
    assert.are.equal(60, bravoProfile.statistics.history.bountyEarned)
    assert.are.equal(60, bus:session("bravo").combat.bountyEarned)
    assert.are.equal(alphaDeath.id, alphaProfile.deathHistory[1].deathId)
    assert.are.equal(bravoDeath.id, bravoProfile.deathHistory[1].deathId)
  end)

  it("双方登记、确认、到账、回执共八笔提交均丢一次回包，仍各交付一次", function()
    local bus = start_mutual()
    local store = bus.bridge.store
    local original = store.apply_business_event
    local loseReply = { kill_clue = true, kill_death_confirm = true, kill_credit = true, kill_receipt = true }
    local lost = {}
    function store:apply_business_event(params, now)
      local applied = original(self, params, now)
      local key = params.accountKey .. ":" .. params.eventType
      if applied.ok and loseReply[params.eventType] and not lost[key] then
        lost[key] = true
        return { ok = false, reason = "lost_reply_after_commit" }
      end
      return applied
    end
    confirm_both(bus)
    for _, account in ipairs({ "alpha", "bravo" }) do
      for _, event in ipairs({ "kill_clue", "kill_death_confirm", "kill_credit", "kill_receipt" }) do
        assert.is_true(lost[account .. ":" .. event], account .. ":" .. event)
      end
    end
    revive_both(bus)
    assert.are.equal(0, bus:profile("alpha").growth.xpQuarters)
    assert.are.equal(200, bus:profile("bravo").growth.xpQuarters)
  end)

  it("失联接回只占原泊位，正式离场换服另起航次、沿用护盾截止并拒绝旧输入", function()
    local registry = require("server.rules.session_registry")
    local bus = start_mutual()
    local first = bus:session("alpha")
    local _, salvo = exchange(bus)
    assert.is_truthy(salvo)
    bus.player.LoseClient:emit()
    bus.player.OnRelay:emit()
    local connected = bus:session("alpha")
    assert.are.same({ first.entryId, first.voyageId, 1, 2 }, {
      connected.entryId, connected.voyageId, connected.combat.streak,
      registry.get_occupied_capacity(bus.server.registry),
    })
    bus.player.LoseClient:emit()
    bus:step(0.2)
    bus:drain()
    local death = bus:session("alpha").combat.death
    bus.player.OnRelay:emit()
    bus:drain()
    assert.are.equal(death.id, bus.client.syncState.currentSnapshot.combat.death.id)
    revive_both(bus)
    local old = bus:session("alpha")
    local deadline = old.combat.shieldUntil
    bus.player.LoseClient:emit()
    bus.player.OnRelay:emit()
    bus:drain()
    assert.are.equal(old.voyageId, bus:session("alpha").voyageId)
    assert.are.equal(deadline, bus:session("alpha").combat.shieldUntil)
    local request = assert(combat.build_weapon_intent(old.entryId, old.voyageId, "late", {
      weapon = "cannon", aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1,
    }, old.connectionEpoch))
    bus.players.PlayerRemoving:emit(bus.player)
    bus:drain()
    local nextBus = start_two(nil, bus, bus.now + 1)
    local snapshot = nextBus.client.syncState.currentSnapshot
    assert.are_not.equal(old.entryId, snapshot.entryId)
    assert.are_not.equal(old.voyageId, snapshot.voyageId)
    assert.are.same({ deadline, 1, 0 }, {
      snapshot.combat.shieldUntil,
      registry.get_occupied_capacity(nextBus.server.registry), snapshot.combat.streak,
    })
    nextBus.remote:FireServer(request)
    nextBus:step(0)
    assert.is_nil(nextBus:session("alpha").combat.cooldowns.cannon)
    assert.are.equal(1, #nextBus:profile("alpha").deathHistory)
  end)

  it("确认待发后立即关服，跨账号回读、入账与回执均在双方释放前完成", function()
    local bus = start_mutual()
    fire(bus, "alpha")
    bus:step(1.25)
    local death = bus:session("bravo").combat.death
    assert.is_true(bus:drain_until(function()
      return bus:profile("bravo").pendingDeath ~= nil
    end))
    assert.are.equal(0, bus:profile("alpha").wallet.beriBalance)
    bus:close()
    local store = bus.bridge.store
    local killer = store:read_account_profile(bus:session("alpha")).record
    local victim = store:read_account_profile(bus:session("bravo")).record
    assert.are.same({ 60, 200 }, { killer.wallet.beriBalance, killer.growth.xpQuarters })
    assert.are.equal(death.id, victim.pendingDeath.deathId)
    assert.are.equal("confirmed", victim.reconciliation.outgoingDeaths[1].status)
    assert.is_nil(killer.lease.ownerId)
    assert.is_nil(victim.lease.ownerId)
    assert.are.equal(0, #store:list_unresolved_saves())
  end)

  it("五断点丢弃旧服与全部消息，甲独自换服三次只凭乙的确认领一次，乙后上线补回执", function()
    for cut = 0, 4 do
      local bus = start_mutual()
      fire(bus, "alpha")
      bus:step(1.25)
      local id = bus:session("bravo").combat.death.id
      local original = bus:session("alpha").entryId
      local function stage()
        local incoming = bus:profile("alpha").reconciliation.incomingKills[1]
        local outgoing = bus:profile("bravo").reconciliation.outgoingDeaths[1]
        if outgoing and outgoing.status == "confirmed" then return 4 end
        if incoming and incoming.status == "credited" then return 3 end
        if outgoing then return 2 end
        if incoming then return 1 end
        return 0
      end
      assert.is_true(bus:drain_until(function() return stage() == cut end), tostring(cut))
      bus:drop_pending_tasks()
      local confirmed = cut >= 2
      for _ = 1, 3 do
        bus = start_two(nil, bus, bus.now + 301)
        local account = bus:session("alpha")
        assert.are_not.equal(original, account.entryId)
        local record = bus.bridge.store:read_account_profile(account).record
        local view = bus.client.syncState.currentSnapshot.combat
        assert.are.same({ confirmed and 200 or 0, confirmed and 60 or 0, 0, 0 }, {
          record.growth.xpQuarters, record.wallet.beriBalance, view.streak, view.bountyEarned,
        })
        assert.are.same({ confirmed and 50 or 0, confirmed and 60 or 0 }, {
          view.growth.experience, view.growth.balance,
        })
        assert.are.equal(2, view.ammoId)
        assert.are.equal(confirmed and 1 or 0, record.statistics.history.kills)
        assert.are.equal(confirmed and 60 or 0, record.statistics.history.bountyEarned)
        assert.are.equal(0, record.statistics.entry.kills)
        assert.are.equal(confirmed and 1 or 0, record.statistics.history.bestStreak)
      end
      local victim = bus.server:register_bot({ accountKey = "bravo", requiresRecovery = true }).session
      bus.bridge:start_recovery(bus.server, nil, victim)
      bus:drain()
      local saved = bus.bridge.store:read_account_profile(victim).record
      assert.are.equal(confirmed and 1 or 0, saved.statistics.history.deaths)
      assert.are.equal(confirmed and 1 or 0, #saved.reconciliation.outgoingDeaths)
      if confirmed then
        local outgoing = saved.reconciliation.outgoingDeaths[1]
        assert.are.same({ id, "confirmed" }, { outgoing.deathId, outgoing.status })
        assert.are.equal(id, (saved.pendingDeath or saved.deathHistory[1]).deathId)
        bus:step(16)
        bus:drain()
        local restored = bus.bridge.store:read_account_profile(victim).record
        assert.are.equal(1, #restored.deathHistory)
        assert.are.equal(1, restored.statistics.history.deaths)
        assert.are.equal(0, restored.statistics.entry.deaths)
        assert.are.equal(60, restored.statistics.entry.maxBounty)
      end
    end
  end)

  it("任一提交后中断时，单侧重新核对可以补齐回执，重复交付保持幂等", function()
    local cuts = {
      { event = "kill_clue", rejoin = "alpha" },
      { event = "kill_death_confirm", rejoin = "bravo" },
      { event = "kill_credit", rejoin = "alpha" },
      { event = "kill_receipt", rejoin = "bravo" },
    }
    for _, cut in ipairs(cuts) do
      local bus = start_mutual()
      local store = bus.bridge.store
      local original, interrupted = store.apply_business_event, false
      function store:apply_business_event(params, now)
        local result = original(self, params, now)
        if result.ok and not interrupted and params.eventType == cut.event then
          interrupted = true
          return { ok = false, reason = "lost_reply_after_commit" }
        end
        return result
      end
      fire(bus, "alpha")
      bus:step(1.25)
      local death = assert(bus:session("bravo").combat.death)
      assert.is_true(bus:drain_until(function() return interrupted end), cut.event)
      bus:drop_pending_tasks()
      bus.service.revival.kills = kill_coordinator.new(bus.service)
      bus.service:reconcile_kills(bus.server, bus:session(cut.rejoin))
      bus:drain()
      local killer, victim = bus:profile("alpha"), bus:profile("bravo")
      local clue = assert(kill_settlement.find_record(killer.reconciliation.incomingKills, death.id))
      local outgoing = assert(kill_settlement.find_record(victim.reconciliation.outgoingDeaths, death.id))
      assert.are.equal("credited", clue.status, cut.event)
      assert.are.equal("confirmed", outgoing.status, cut.event)
      assert.is_nil(next(bus.service.revival.kills.flows))
      local replay = kill_settlement.incident(clue)
      replay.accountKey, replay.entryId = "alpha", bus:session("alpha").entryId
      local paid = bus.service.ledger:credit_kill_reward(replay, bus.now)
      replay.accountKey, replay.entryId = "bravo", bus:session("bravo").entryId
      local receipt = bus.service.ledger:confirm_kill_receipt(replay, bus.now)
      assert.are.same({ true, false, true, false }, { paid.ok, paid.mutated, receipt.ok, receipt.mutated })
      bus.service:reconcile_kills(bus.server, bus:session("alpha"))
      bus.service:reconcile_kills(bus.server, bus:session("bravo"))
      bus:drain()
      assert.are.equal(60, bus:profile("alpha").wallet.beriBalance)
      assert.are.equal(200, bus:profile("alpha").growth.xpQuarters)
      assert.are.equal(1, #bus:profile("bravo").reconciliation.outgoingDeaths)
    end
  end)

  it("乙沉船后立即离场，回收余弹并在释放租约前按原编号确认阵亡", function()
    local bus = start_mutual()
    local first, salvo = exchange(bus)
    local area = bus.server.areaState
    assert.is_not_nil(area.shotsBySalvo[salvo])
    local departed = bus:session("bravo")
    assert.are.equal("cleanup_ship", bus.server:remove_bot("bravo").action)
    assert.is_nil(area.objects[salvo])
    assert.is_nil(area.shotsBySalvo[salvo])
    bus:drain()
    bus:step(1.5)
    bus:drain()
    assert.is_nil(bus:session("bravo"))
    assert.is_nil(bus:profile("bravo"))
    assert.are.equal(80, bus:session("alpha").combat.hp)
    assert.is_nil(bus:session("alpha").combat.death)
    local saved = bus.bridge.store:read_account_profile(departed).record
    assert.is_not_nil(saved.pendingDeath)
    assert.are.equal(first.id, saved.pendingDeath.deathId)
    assert.is_true(saved.pendingDeath.pauseReasons.offline)
    assert.are.equal(first.id, saved.reconciliation.outgoingDeaths[1].deathId)
    assert.are.equal(60, bus:profile("alpha").wallet.beriBalance)
    assert.are.equal(200, bus:profile("alpha").growth.xpQuarters)
  end)

  it("击沉方续租限流，阵亡方立即离场仍由击沉方补登记并只领一次", function()
    local bus = start_mutual()
    local store = bus.bridge.store
    bus.now = bus.now + 10
    bus.backendFixture:queue_update_fault("alpha", { kind = "before_transform_error", message = "311" })
    bus.backendFixture:queue_get_fault("alpha", { message = "311" })
    assert.is_false(store:renew_lease("alpha", bus:session("alpha").entryId, bus.now).ok)
    local death = exchange(bus)
    local departed = bus:session("bravo")
    bus.server:remove_bot("bravo")
    bus:drain()
    bus:step(1.5)
    bus:drain()
    local saved = store:read_account_profile(departed).record
    assert.is_nil(saved.lease.ownerId)
    assert.are.equal(death.id, saved.reconciliation.outgoingDeaths[1].deathId)
    local incoming = bus:profile("alpha").reconciliation.incomingKills
    assert.are.equal(1, #incoming)
    assert.are.equal(death.id, incoming[1].deathId)
    assert.are.equal(60, bus:profile("alpha").wallet.beriBalance)
    assert.are.equal(0, #store:list_unresolved_saves())
  end)

  it("实船创建后的确认首次失败，离场补写沿用首次建船时刻和护盾截止", function()
    local bus = start_mutual()
    local store = bus.bridge.store
    local original, failed = store.apply_account_mutation, false
    function store:apply_account_mutation(params, now)
      if params.accountKey == "bravo" and params.opType == "revive_spawn_confirm" and not failed then
        failed = true
        return { ok = false, reason = "unavailable" }
      end
      return original(self, params, now)
    end
    fire(bus, "alpha")
    bus:step(1.25)
    bus:drain()
    bus:step(16)
    bus:drain()
    local departed, createdAt = bus:session("bravo"), bus.now
    assert.is_true(failed)
    assert.is_nil(departed.combat.death)
    assert.is_false(bus:profile("bravo").revivalSpawn.spawnedConfirmed)
    bus:step(0.5)
    bus.server:remove_bot("bravo")
    bus:drain()
    local saved = store:read_account_profile(departed).record
    assert.is_true(saved.revivalSpawn.spawnedConfirmed)
    assert.are.equal(departed.voyageId, saved.revivalSpawn.voyageId)
    assert.are.equal(createdAt, saved.revivalSpawn.firstSpawnAtSeconds)
    assert.are.equal(createdAt + 5, saved.revivalSpawn.shieldUntilSeconds)
    assert.are.equal(1, #saved.deathHistory)
  end)

  it("双方同刻离场且首轮登记失败，重进仍按原阵亡和命中顺序结算", function()
    local bus = start_mutual()
    local store = bus.bridge.store
    local original, failed = store.apply_business_event, {}
    function store:apply_business_event(params, now)
      if params.eventType == "kill_clue" and not failed[params.accountKey] then
        failed[params.accountKey] = true
        return { ok = false, reason = "unavailable" }
      end
      return original(self, params, now)
    end
    local bravoDeath = exchange(bus)
    bus:step(0.2)
    local alpha, bravo = bus:session("alpha"), bus:session("bravo")
    local alphaDeath = assert(alpha.combat.death)
    bus.client:stop()
    bus.players.PlayerRemoving:emit(bus.player)
    bus.server:remove_bot("bravo")
    bus:drain()
    assert.are.same({ alpha = true, bravo = true }, failed)
    assert.is_nil(next(bus.bridge.inFlightSaveTasks))
    assert.are.equal(0, #store:list_pending_save_tasks())

    local function recover(previous, death)
      local saved = store:read_account_profile(previous).record
      assert.are.equal(death.id, saved.pendingDeath.deathId)
      assert.is_true(saved.pendingDeath.pauseReasons.offline)
      assert.is_nil(saved.lease.ownerId)
      assert.are.equal(1, #saved.reconciliation.incomingKills)
      assert.are.equal(1, #saved.reconciliation.outgoingDeaths)
      local nextEntry = bus:session(previous.accountKey).entryId
      assert.are_not.equal(previous.entryId, nextEntry)
      local acquired = store:acquire_entry({
        accountKey = previous.accountKey, entryId = nextEntry, actorKind = previous.actorKind,
        ownerId = "reenter_" .. previous.accountKey, testAccountAlias = previous.accountKey,
      }, bus.now)
      assert.is_true(acquired.ok, acquired.reason)
      local result = bus.server:complete_recovery(previous.accountKey, acquired.sessionProfileData)
      assert.are.equal("pending_death", result.action)
      assert.are.equal(death.id, result.session.combat.death.id)
    end
    bus.service.revival.kills = kill_coordinator.new(bus.service)
    bus:step(30)
    bus.players.PlayerAdded:emit(bus.player)
    bus.server:register_bot({ accountKey = "bravo", requiresRecovery = true })
    recover(alpha, alphaDeath)
    recover(bravo, bravoDeath)
    bus:drain()
    for _, key in ipairs({ "alpha", "bravo" }) do
      local current = bus:profile(key)
      assert.are.equal(1, current.pendingDeath.remainingSeconds)
      assert.is_not_true(current.pendingDeath.pauseReasons.offline)
    end
    revive_both(bus)
    for _, key in ipairs({ "alpha", "bravo" }) do
      assert.are.equal("credited", bus:profile(key).reconciliation.incomingKills[1].status)
      assert.are.equal("confirmed", bus:profile(key).reconciliation.outgoingDeaths[1].status)
    end
    assert.are.equal(0, bus:profile("alpha").growth.xpQuarters)
    assert.are.equal(200, bus:profile("bravo").growth.xpQuarters)
  end)
end)
