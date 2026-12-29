local constants = require("common.core.constants")
local registry = require("server.rules.session_registry")
local combat = require("common.protocol.combat_protocol")
local profile_schema = require("server.rules.profile_schema")
local kill_settlement = require("server.rules.kill_settlement")
local kill_coordinator = require("server.host.kill_coordinator")
local start_two = require("tests.support.kill_runtime_fixture")

local function update_attempts(backendFixture, storageKey)
  local count = 0
  for _, call in ipairs(backendFixture.calls) do
    if call.op == "update" and call.storageKey == storageKey then count = count + 1 end
  end
  return count
end

local function storage_key(accountKey, actorKind)
  return profile_schema.build_storage_key(accountKey, actorKind)
end

local function shoot_sink(bus, shooterKey, victimKey, tag)
  local shooter = bus:session(shooterKey)
  local victim = bus:session(victimKey)
  bus.server:update_ship_pose(shooterKey, { x = 0, y = 0.5, z = 25 }, 180)
  bus.server:update_ship_pose(victimKey, { x = 0, y = 0.5, z = 0 }, 0)
  bus.server:update_combat_state(shooter, { hp = shooter.combat.hp, cooldowns = {} })
  bus.server:update_combat_state(victim, { hp = 40, cooldowns = {} })
  bus:step(0)
  local msg = assert(combat.build_weapon_intent(shooter.entryId, shooter.voyageId, "kill_it_" .. tag, {
    weapon = "cannon", aimMode = "tap", direction = { x = 0, z = -1 }, rangeFraction = 1,
  }))
  assert.is_true(bus.server:submit_weapon_intent(shooter, msg).message.accepted)
  bus:step(1.25)
  local current = bus:session(victimKey)
  return assert(current.combat.death and current.combat.death.id)
end

local function emit_sunk(bus, victim, attacker, hitOrder, cause)
  victim = bus:session(victim.accountKey)
  victim.combat.hp = 0
  victim.combat.death = { id = victim.voyageId .. ":death", reviveAt = bus.now + 15 }
  local event = {
    victim = victim, time = bus.now, cause = cause or "projectile", hitOrder = hitOrder,
  }
  if attacker then
    event.attacker = attacker.accountKey
    event.attackerEntryId = attacker.entryId
    event.attackerVoyageId = attacker.voyageId
  end
  bus.server:update_combat_state(victim, victim.combat)
  bus.service.revival:sunk(bus.server, event)
end

local function settle_both(bus)
  for _ = 1, 30 do
    bus:step(1)
    bus:drain()
    if not bus:profile("alpha").pendingDeath and not bus:profile("bravo").pendingDeath then
      return true
    end
  end
  return not bus:profile("alpha").pendingDeath and not bus:profile("bravo").pendingDeath
end

describe("#36 击沉四步协调器", function()
  it("满级第十杀同步扩大航次外观，待选不丢且仍可领赏", function()
    local bus = start_two(function(draft)
      draft.growth = { level = 32, xpQuarters = 0, skills = { 10 }, choices = { 1, 2, 6 } }
    end)
    local alpha = bus:session()
    registry.update_kill_state(bus.server.registry, "alpha", alpha.entryId, { streak = 9 }, bus.now)
    shoot_sink(bus, "alpha", "bravo", "tenth")
    bus:drain()
    local snapshot = bus.client.syncState.currentSnapshot
    assert.are.equal(alpha.voyageId, snapshot.voyageId)
    assert.are.equal(10, snapshot.combat.streak)
    assert.is_true(bus.client.syncState.area.objects[alpha.voyageId].tenKillScaled)
    assert.are.same({ 32, 0, 31, 1300 }, {
      snapshot.combat.growth.level, snapshot.combat.growth.experience, snapshot.combat.growth.pendingChoices,
      snapshot.combat.growth.balance,
    })
    assert.are.equal(1100, snapshot.combat.bountyEarned)
    assert.are.same({ 1, 2, 6 }, bus:profile().growth.choices)
  end)

  it("两次击沉四步到账：50 经验/60 贝里、累计赏金 120、升 2 级与赏格 105，回执确认且防重", function()
    local bus = start_two()
    local deathId1 = shoot_sink(bus, "alpha", "bravo", "first")
    bus:drain()

    local alphaProfile = bus:profile("alpha")
    local bravoProfile = bus:profile("bravo")
    assert.is_not_nil(bravoProfile.pendingDeath)
    assert.are.equal(deathId1, bravoProfile.pendingDeath.deathId)
    assert.is_nil(bravoProfile.processedOps[profile_schema.make_event_op_id("death_freeze", deathId1)])
    assert.is_truthy(bravoProfile.processedOps[profile_schema.make_event_op_id("kill_death_confirm", deathId1)])
    assert.are.equal(1, #bravoProfile.reconciliation.outgoingDeaths)
    assert.are.equal(kill_settlement.OUTGOING.CONFIRMED, bravoProfile.reconciliation.outgoingDeaths[1].status)

    assert.are.equal(260, alphaProfile.wallet.beriBalance)
    assert.are.equal(200, alphaProfile.growth.xpQuarters)
    assert.is_true(combat.valid_state(bus:session("alpha").combat))
    assert.are.same({
      deathId = deathId1, status = "confirmed", beri = 60, xpQuarters = 200,
    }, bus:session("alpha").combat.killReward)
    assert.are.equal(1, bus:session("alpha").combat.streak)
    assert.are.equal(60, bus:session("alpha").combat.bounty)
    assert.are.equal(60, bus:session("alpha").combat.bountyEarned)

    assert.is_true(settle_both(bus))
    bus:step(6)
    local deathId2 = shoot_sink(bus, "alpha", "bravo", "second")
    assert.are_not.equal(deathId1, deathId2)
    bus:drain()

    alphaProfile = bus:profile("alpha")
    assert.are.equal(320, alphaProfile.wallet.beriBalance)
    assert.are.equal(2, alphaProfile.growth.level)
    assert.are.equal(120, bus:session("alpha").combat.bountyEarned)
    assert.are.equal(2, bus:session("alpha").combat.streak)
    assert.are.equal(105, bus:session("alpha").combat.bounty)
    assert.are.equal(deathId2, bus:session("alpha").combat.killReward.deathId)
    assert.are.equal("confirmed", bus:session("alpha").combat.killReward.status)

    bus.service:credit_reward(bus.server, bus:session("alpha"), {
      eventType = "chest", businessId = "chest_after_kill", xpQuarters = 0, beri = 100,
    })
    bus:drain()
    assert.are.equal(420, bus:profile("alpha").wallet.beriBalance)
    assert.are.equal(120, bus:session("alpha").combat.bountyEarned)

    bus.service:reconcile_kills(bus.server, bus:session("alpha"))
    bus.service:reconcile_kills(bus.server, bus:session("bravo"))
    bus:drain()
    assert.are.equal(420, bus:profile("alpha").wallet.beriBalance)
    assert.are.equal(120, bus:session("alpha").combat.bountyEarned)
  end)

  it("同服击沉、确认、入账与回执复用本机租约快照，零显式 GetAsync 且重放不重复发奖", function()
    local bus = start_two()
    local store = bus.bridge.store
    local originalRead = store.read_account_profile
    local explicitReads = 0
    function store:read_account_profile(params)
      explicitReads = explicitReads + 1
      return originalRead(self, params)
    end
    local deathId = shoot_sink(bus, "alpha", "bravo", "zero_explicit_read")
    bus:drain()
    assert.are.equal(0, explicitReads, "双档均在本机租约内时击沉四步不应再发显式 GetAsync")
    assert.are.equal(260, bus:profile("alpha").wallet.beriBalance)
    assert.are.equal(200, bus:profile("alpha").growth.xpQuarters)
    assert.are.equal(1, #bus:profile("alpha").reconciliation.incomingKills)
    assert.are.equal(kill_settlement.OUTGOING.CONFIRMED,
      bus:profile("bravo").reconciliation.outgoingDeaths[1].status)
    assert.are.same({ deathId = deathId, status = "confirmed", beri = 60, xpQuarters = 200 },
      bus:session("alpha").combat.killReward)

    bus.service:reconcile_kills(bus.server, bus:session("alpha"))
    bus.service:reconcile_kills(bus.server, bus:session("bravo"))
    bus:drain()
    assert.are.equal(0, explicitReads)
    assert.are.equal(260, bus:profile("alpha").wallet.beriBalance)
    assert.are.equal(200, bus:profile("alpha").growth.xpQuarters)
  end)

  it("入账写回包丢失且回读受限时，回执核查会改走无缓存权威读", function()
    local bus = start_two()
    local store = bus.bridge.store
    local deathId = shoot_sink(bus, "alpha", "bravo", "receipt_lost_reply")
    local credit = bus.service.ledger.credit_kill_reward
    local injected = false
    function bus.service.ledger:credit_kill_reward(params, now)
      if not injected then
        injected = true
        bus.backendFixture:queue_update_fault("alpha", { kind = "unknown_after_commit" })
        bus.backendFixture:queue_get_fault("alpha", { message = "311 NormalReadSpaceThrottle" })
      end
      local result = credit(self, params, now)
      assert.is_false(result.ok)
      return result
    end
    assert.is_true(bus:drain_until(function() return injected end))
    bus:drop_pending_tasks()
    bus.service.revival.kills = kill_coordinator.new(bus.service)
    local coordinator = kill_coordinator.new(bus.service)
    coordinator:reconcile_session(bus.server, bus:session("bravo"))
    bus:drain()
    assert.are.equal(200, bus:profile("alpha").wallet.beriBalance)
    bus:step(10)
    coordinator:step(bus.server, bus.now)
    bus:drain()
    local saved = store:read_account_profile(bus:session("bravo")).record
    local outgoing = kill_settlement.find_record(saved.reconciliation.outgoingDeaths, deathId)
    assert.are.equal(kill_settlement.OUTGOING.CONFIRMED, outgoing.status)
    local reads = 0
    for _, call in ipairs(bus.backendFixture.calls) do
      if call.op == "get" and call.storageKey == "alpha" then
        assert.is_false(call.useCache)
        reads = reads + 1
      end
    end
    assert.is_true(reads >= 3)
  end)

  it("多个在途击沉重试按账号、阵亡编号与操作确定性错峰，不落在固定整秒", function()
    local bus = start_two()
    local store = bus.bridge.store
    local originalApply = store.apply_account_mutation
    function store:apply_account_mutation(params, now)
      if params.opType == "kill_clue" then
        return { ok = false, reason = "retry_busy" }
      end
      return originalApply(self, params, now)
    end
    local attacker = bus:session("alpha")
    local seenDelays, uniqueDelays = {}, 0
    for index = 1, 8 do
      local accountKey = "victim_" .. ((index * 7919) % 100000)
      local entryId = "fake-entry-" .. index
      local voyageId = "fake-voyage-" .. index
      local deathId = "death_" .. ((index * 104729) % 1000000)
      local acquired = store:acquire_entry({
        accountKey = accountKey,
        entryId = entryId,
        actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
        ownerId = "owner_" .. accountKey,
        testAccountAlias = accountKey,
      }, bus.now)
      assert.is_true(acquired.ok)
      bus.service.revival:sunk(bus.server, {
        victim = {
          accountKey = accountKey,
          entryId = entryId,
          voyageId = voyageId,
          actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
          combat = { growth = { level = 1 }, streak = 0, death = { id = deathId, reviveAt = bus.now + 15 } },
        },
        time = bus.now,
        cause = "projectile",
        attacker = attacker.accountKey,
        attackerEntryId = attacker.entryId,
        attackerVoyageId = attacker.voyageId,
        hitOrder = 100 + index,
      })
      bus:drain()
      local flow = assert(bus.service.revival.kills:find_flow(deathId))
      local delay = flow.retryAt - bus.now
      assert.is_true(delay >= 0.5 and delay < 1, "重试延迟必须错峰且不超过原固定 1 秒上界")
      local rounded = string.format("%.6f", delay)
      if not seenDelays[rounded] then
        seenDelays[rounded] = true
        uniqueDelays = uniqueDelays + 1
      end
    end
    assert.is_true(uniqueDelays >= 4, "不同账号与阵亡编号应产生多个确定性退避相位")
  end)

  it("击沉 2 级两连杀目标给 75 经验与 105 赏金，目标赏格随后变化不改写冻结记录", function()
    local bus = start_two()
    local bravo = bus:session("bravo")
    local updated = bus.bridge.store:apply_account_mutation({
      accountKey = "bravo", entryId = bravo.entryId,
      mutator = function(draft)
        draft.growth = { level = 2, xpQuarters = 0, skills = { 10 }, choices = {} }
        return true
      end,
    }, bus.now)
    bus.server:apply_profile(bravo, updated.sessionProfileData)
    registry.update_kill_state(bus.server.registry, "bravo", bravo.entryId, { streak = 2 }, bus.now)

    local deathId = shoot_sink(bus, "alpha", "bravo", "lv2")
    assert.is_not_nil(deathId)
    bus:drain()
    local incoming = bus:profile("alpha").reconciliation.incomingKills[1]
    assert.are.equal(105, incoming.beri)
    assert.are.equal(300, incoming.xpQuarters)
    assert.are.equal(2, incoming.victimLevel)
    assert.are.equal(2, incoming.victimStreak)
    assert.are.equal(300, bus:profile("alpha").growth.xpQuarters)
    assert.are.equal(105, bus:session("alpha").combat.bountyEarned)
  end)

  it("同一步互杀按先后区分：A 先杀 B 的连杀计入 A 冻结赏格，甲前/乙后收益各归其位", function()
    local bus = start_two()
    local alpha, bravo = bus:session("alpha"), bus:session("bravo")
    registry.update_kill_state(bus.server.registry, "alpha", alpha.entryId, { streak = 1 }, bus.now)

    emit_sunk(bus, bravo, alpha, 1)
    emit_sunk(bus, alpha, bravo, 2)
    assert.are.equal(2, bus:session("alpha").combat.streak)
    bus:drain()

    local alphaProfile, bravoProfile = bus:profile("alpha"), bus:profile("bravo")
    assert.is_not_nil(alphaProfile.pendingDeath)
    assert.are.equal(90, alphaProfile.pendingDeath.frozenBounty)
    assert.is_not_nil(bravoProfile.pendingDeath)
    assert.are.equal(60, bravoProfile.pendingDeath.frozenBounty)

    assert.are.equal(260, alphaProfile.wallet.beriBalance)
    assert.are.equal(200, alphaProfile.growth.xpQuarters)
    assert.are.equal(200, alphaProfile.pendingDeath.growthSnapshot.xpQuarters)
    assert.are.equal(0, bravoProfile.wallet.beriBalance)
    assert.are.equal(0, bravoProfile.growth.xpQuarters)
    assert.are.equal(1, #bravoProfile.pendingDeath.postDeathRewards)

    bus:step(16)
    bus:drain()
    assert.is_true(settle_both(bus))

    alphaProfile, bravoProfile = bus:profile("alpha"), bus:profile("bravo")
    assert.are.equal(260, alphaProfile.wallet.beriBalance)
    assert.are.equal(0, alphaProfile.growth.xpQuarters)
    assert.are.equal(90, bravoProfile.wallet.beriBalance)
    assert.are.equal(200, bravoProfile.growth.xpQuarters)
    assert.are.equal(60, bus:session("alpha").combat.bountyEarned)
    assert.are.equal(90, bus:session("bravo").combat.bountyEarned)
  end)

  it("击沉线索写遇 311 等共享冷却结束才重试", function()
    local bus = start_two()
    local alphaKey = storage_key("alpha", constants.ACTOR_KINDS.PLAYER)
    bus.backendFixture:queue_update_fault(alphaKey, { kind = "before_transform_error", message = "311" })
    shoot_sink(bus, "alpha", "bravo", "clue_311")
    bus:drain()
    local calls = update_attempts(bus.backendFixture, alphaKey)
    bus:step(1)
    bus:drain()
    assert.are.equal(calls, update_attempts(bus.backendFixture, alphaKey))
    bus:step(2)
    bus:drain()
    assert.are.equal(260, bus:profile("alpha").wallet.beriBalance)
  end)

  it("第 1 步写失败按退避重试不每帧重打，等线索期间乙不提前复活，恢复后四步补齐", function()
    local bus = start_two()
    local alphaKey = storage_key("alpha", constants.ACTOR_KINDS.PLAYER)
    for _ = 1, 10 do
      bus.backendFixture:queue_update_fault(alphaKey, { kind = "unknown_not_committed" })
    end

    local deathId = shoot_sink(bus, "alpha", "bravo", "clue_fault")
    bus:drain()
    assert.is_nil(bus:profile("alpha").reconciliation.incomingKills[1])
    assert.is_nil(bus:profile("bravo").pendingDeath)
    local attemptsAfterFirst = update_attempts(bus.backendFixture, alphaKey)

    for _ = 1, 5 do
      bus:step(0)
      bus:drain()
    end
    assert.are.equal(attemptsAfterFirst, update_attempts(bus.backendFixture, alphaKey))

    bus:step(20)
    bus:drain()
    assert.is_nil(bus:profile("bravo").pendingDeath)
    assert.are.equal(0, #bus:profile("bravo").deathHistory)
    assert.is_truthy(bus:session("bravo").combat.death)

    bus.backendFixture.updateFaults[alphaKey] = {}
    for _ = 1, 8 do
      bus:step(3)
      bus:drain()
    end
    assert.are.equal(260, bus:profile("alpha").wallet.beriBalance)
    assert.are.equal(200, bus:profile("alpha").growth.xpQuarters)
    assert.is_not_nil(bus:profile("bravo").reconciliation.outgoingDeaths)
    assert.are.equal(kill_settlement.OUTGOING.CONFIRMED,
      bus:profile("bravo").reconciliation.outgoingDeaths[1].status)
    assert.is_not_nil(deathId)
  end)

  it("第三步暂时失败时退避，物理帧不重复回读乙档", function()
    local bus = start_two()
    local store = bus.bridge.store
    local read, apply = store.read_account_profile, store.apply_account_mutation
    local reads, writes = 0, 0
    function store:read_account_profile(params)
      reads = reads + 1
      return read(self, params)
    end
    function store:apply_account_mutation(params, now)
      if params.opType == "kill_credit" then
        writes = writes + 1
        if writes == 1 then return { ok = false, reason = "busy" } end
      end
      return apply(self, params, now)
    end
    shoot_sink(bus, "alpha", "bravo", "cooloff")
    assert.is_true(bus:drain_until(function() return writes == 1 end))
    local before = reads
    for _ = 1, 10 do
      bus:step(0.01)
      bus:drain()
    end
    assert.are.equal(before, reads)
    assert.are.equal(1, writes)
    bus:step(2)
    bus:drain()
    assert.are.equal(2, writes)
    assert.are.equal(260, bus:profile("alpha").wallet.beriBalance)
  end)

  it("只留击沉线索时乙已换代，旧请求不能把阵亡写到新船", function()
    local bus = start_two()
    local previous = bus:session("bravo")
    shoot_sink(bus, "alpha", "bravo", "retired")
    assert.is_true(bus:drain_until(function()
      return #bus:profile("alpha").reconciliation.incomingKills == 1
    end))
    bus.server:remove_bot("bravo")
    local store = bus.bridge.store
    assert.is_true(store:release_entry(previous, bus.now).ok)
    local replacement = bus.server:register_bot({ accountKey = "bravo", requiresRecovery = true }).session
    local acquired = store:acquire_entry({
      accountKey = "bravo", entryId = replacement.entryId, actorKind = replacement.actorKind,
      ownerId = "next", testAccountAlias = "bravo",
    }, bus.now)
    assert.is_true(acquired.ok)
    bus.server:complete_recovery("bravo", acquired.sessionProfileData)
    bus:drain()
    bus:step(2)
    bus:drain()
    assert.is_nil(bus:profile("bravo").pendingDeath)
    assert.are.equal(0, #bus:profile("bravo").reconciliation.outgoingDeaths)
    assert.are.equal("cancelled", bus:profile("alpha").reconciliation.incomingKills[1].status)
    assert.are.equal(200, bus:profile("alpha").wallet.beriBalance)
    assert.are.equal(0, bus:session("alpha").combat.streak)
    assert.is_nil(bus:session("alpha").combat.killReward)
  end)

  it("受害方无法确认时权威回读有上限，保留原线索并停止本局轮询", function()
    local bus = start_two()
    local store = bus.bridge.store
    local deathId = shoot_sink(bus, "alpha", "bravo", "bounded_confirm")
    assert.is_true(bus:drain_until(function()
      local lease = store:get_active_lease("alpha")
      return lease and kill_settlement.find_record(lease.profile.reconciliation.incomingKills, deathId) ~= nil
    end))
    bus:drop_pending_tasks()
    -- 模拟本机已无乙的确认快照：每次都只能走权威回读，且乙档始终没有可核对的确认记录。
    store.activeLeases["bravo"] = nil

    local reads = 0
    local read = store.read_account_profile
    function store:read_account_profile(params)
      if params.accountKey == "bravo" then reads = reads + 1 end
      return read(self, params)
    end
    local coordinator = kill_coordinator.new(bus.service)
    bus.service.revival.kills = coordinator
    coordinator:reconcile_session(bus.server, bus:session("alpha"))
    bus:drain()
    for _ = 1, 100 do
      bus.now = bus.now + 1
      coordinator:step(bus.server, bus.now)
      bus:drain()
    end

    assert.are.equal(6, reads)
    assert.is_nil(coordinator:find_flow(deathId))
    assert.are.equal(200, bus:profile("alpha").wallet.beriBalance)
    local saved = read(store, { accountKey = "alpha" }).record
    local clue = assert(kill_settlement.find_record(saved.reconciliation.incomingKills, deathId))
    assert.are.equal(kill_settlement.INCOMING.CLUE_PENDING, clue.status)
  end)

  it("第 1 步后中断并丢失协调器内存，凭持久线索经 reconcile_kills 恢复且 reviveAt 不漂移", function()
    local bus = start_two()
    local deathId = shoot_sink(bus, "alpha", "bravo", "breakpoint")
    local reached = bus:drain_until(function()
      local profile = bus:profile("alpha")
      return profile and profile.reconciliation.incomingKills[1] ~= nil
    end)
    assert.is_true(reached)
    bus:drop_pending_tasks()

    assert.are.equal(200, bus:profile("alpha").wallet.beriBalance)
    assert.is_nil(bus:profile("bravo").pendingDeath)
    local originalReviveAt = bus:session("bravo").combat.death.reviveAt

    bus.service.revival.kills = kill_coordinator.new(bus.service)
    bus.service:reconcile_kills(bus.server, bus:session("alpha"))
    bus:drain()

    local alphaProfile, bravoProfile = bus:profile("alpha"), bus:profile("bravo")
    assert.is_not_nil(bravoProfile.pendingDeath)
    assert.are.equal(deathId, bravoProfile.pendingDeath.deathId)
    assert.are.equal(originalReviveAt, bravoProfile.pendingDeath.reviveAtSeconds)
    assert.are.equal(260, alphaProfile.wallet.beriBalance)
    assert.are.equal(200, alphaProfile.growth.xpQuarters)
    assert.are.equal(kill_settlement.OUTGOING.CONFIRMED, bravoProfile.reconciliation.outgoingDeaths[1].status)
    assert.are.equal(60, bus:session("alpha").combat.bountyEarned)
  end)

  it("第 3 步写后丢回包只入账一次，本局补推 confirmed 与 earned 并补齐第 4 步回执", function()
    local bus = start_two()
    local deathId = shoot_sink(bus, "alpha", "bravo", "credit_lost_reply")
    local alphaKey = storage_key("alpha", constants.ACTOR_KINDS.PLAYER)
    local reached = bus:drain_until(function()
      return bus:profile("alpha").reconciliation.incomingKills[1] ~= nil
    end)
    assert.is_true(reached)
    bus.backendFixture:queue_update_fault(alphaKey, { kind = "unknown_after_commit" })
    bus:drain()
    for _ = 1, 5 do
      bus:step(3)
      bus:drain()
    end

    local alphaProfile = bus:profile("alpha")
    assert.are.equal(260, alphaProfile.wallet.beriBalance)
    assert.are.equal(200, alphaProfile.growth.xpQuarters)
    assert.are.equal(60, bus:session("alpha").combat.bountyEarned)
    assert.are.same({
      deathId = deathId, status = "confirmed", beri = 60, xpQuarters = 200,
    }, bus:session("alpha").combat.killReward)
    assert.are.equal(kill_settlement.OUTGOING.CONFIRMED,
      bus:profile("bravo").reconciliation.outgoingDeaths[1].status)
  end)

  it("credit 落盘后模拟回包丢失：lease 已 credited 时同步补刷客户端余额经验与 confirmed", function()
    local bus = start_two()
    local deathId = shoot_sink(bus, "alpha", "bravo", "credit_callback_lost")
    local origCredit = bus.service.ledger.credit_kill_reward
    local injected = false
    bus.service.ledger.credit_kill_reward = function(self, params, now)
      local result = origCredit(self, params, now)
      if not injected and params.deathId == deathId and result.ok then
        local lease = bus.bridge.store:get_active_lease("alpha")
        local entry = lease and kill_settlement.find_record(lease.profile.reconciliation.incomingKills, deathId)
        if entry and entry.status == kill_settlement.INCOMING.CREDITED then
          injected = true
          return { ok = false, reason = "lost_reply_after_commit" }
        end
      end
      return result
    end
    bus:drain()
    assert.is_true(injected)
    assert.is_equal(260, bus:profile("alpha").wallet.beriBalance)
    local view = bus:session("alpha").combat
    assert.are.equal(260, view.growth.balance)
    assert.are.equal(50, view.growth.experience)
    assert.are.equal(60, view.bountyEarned)
    assert.are.same({
      deathId = deathId, status = "confirmed", beri = 60, xpQuarters = 200,
    }, view.killReward)
  end)

  it("自损与无合法持档击沉方走独立 death_freeze，不产生对手击沉线索与回执", function()
    local bus = start_two()
    local alpha = bus:session("alpha")
    local selfDeathId = alpha.voyageId .. ":ram_death"
    alpha.combat.hp = 0
    alpha.combat.death = { id = selfDeathId, reviveAt = bus.now + 15 }
    bus.server:update_combat_state(alpha, alpha.combat)
    bus.service.revival:sunk(bus.server, {
      victim = alpha, time = bus.now, cause = "ram_self", selfInflicted = true,
    })
    bus:drain()
    local alphaProfile = bus:profile("alpha")
    assert.is_not_nil(alphaProfile.pendingDeath)
    assert.are.equal(selfDeathId, alphaProfile.pendingDeath.deathId)
    assert.is_truthy(alphaProfile.processedOps[profile_schema.make_event_op_id("death_freeze", selfDeathId)])
    assert.are.equal(0, #alphaProfile.reconciliation.outgoingDeaths)
    assert.are.equal(0, #alphaProfile.reconciliation.incomingKills)
    assert.is_nil(bus:session("alpha").combat.killReward)
    assert.is_nil(bus.service.revival.kills:find_flow(selfDeathId))

    local bus2 = start_two()
    bus2.server:register_bot({ accountKey = "unleased_bot" })
    local deathId = shoot_sink(bus2, "unleased_bot", "bravo", "no_lease_killer")
    bus2:drain()
    local bravoProfile = bus2:profile("bravo")
    assert.is_not_nil(bravoProfile.pendingDeath)
    assert.are.equal(deathId, bravoProfile.pendingDeath.deathId)
    assert.is_truthy(bravoProfile.processedOps[profile_schema.make_event_op_id("death_freeze", deathId)])
    assert.are.equal(0, #bravoProfile.reconciliation.outgoingDeaths)
    assert.is_nil(bus2.service.revival.kills:find_flow(deathId))
    assert.is_nil(bus2:session("unleased_bot").combat.killReward)
  end)
end)
