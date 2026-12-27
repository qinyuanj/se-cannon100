local constants = require("common.m0.constants")
local registry = require("server.rules.session_registry")
local combat = require("common.m1.combat_protocol")
local profile_schema = require("server.rules.profile_schema")
local kill_settlement = require("server.rules.kill_settlement")
local kill_coordinator = require("server.host.kill_coordinator")
local progression = require("server.host.progression")
local scene = require("common.m1.scene_config").get_scene()
local fixture = require("tests.support.combat_runtime_fixture")
local backend = require("tests.support.datastore_fixture")

local scopeSeq = 0

local function start_two()
  scopeSeq = scopeSeq + 1
  local dataStoreName = "se_cannon100_m1_kill_it"
  local testScope = "m1_kill_it_scope_" .. scopeSeq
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
        return "kill-it-guid-" .. guidSeq
      end,
    },
    print = function() end,
  }, { __index = _G })
  local datastore_bridge = assert(loadfile("server/host/datastore_bridge.lua", "t", env))()
  local bridge = datastore_bridge.new({
    storage = backendFixture:open_handle(dataStoreName, testScope, "world"),
    mapId = "m1_kill_it_map",
    environment = "studio_test",
    dataStoreName = dataStoreName,
    testScope = testScope,
    testAccountAlias = "kill_it_alpha",
    leaseTtlSeconds = 300,
  })
  local service = progression.new(bridge)
  bus = fixture.start({
    combat = { scene = scene, sweep = function() end },
    progression = service,
    requiresRecovery = function() return true end,
  }, {})

  function bus:session(accountKey)
    return registry.get_session(self.server.registry, accountKey or "alpha")
  end

  function bus:profile(accountKey)
    local lease = bridge.store:get_active_lease(accountKey or "alpha")
    return lease and lease.profile or nil
  end

  function bus:drain()
    for _ = 1, 30 do
      if #tasks == 0 then
        self:step(0)
        if #tasks == 0 then return end
      else
        local batch = {}
        while #tasks > 0 do batch[#batch + 1] = table.remove(tasks, 1) end
        for _, fn in ipairs(batch) do fn() end
      end
    end
  end

  -- 逐个跑队列任务，直到 predicate 为真；用于把流程精确停在某个步骤断点。
  function bus:drain_until(predicate, maxSteps)
    for _ = 1, maxSteps or 400 do
      if predicate() then return true end
      if #tasks == 0 then
        self:step(0)
        if #tasks == 0 then break end
      else
        local fn = table.remove(tasks, 1)
        fn()
      end
    end
    return predicate()
  end

  function bus:drop_pending_tasks()
    while #tasks > 0 do table.remove(tasks, 1) end
  end

  local function recover(accountKey, entryId, actorKind, seed)
    local acc = bridge.store:acquire_entry({
      accountKey = accountKey, entryId = entryId, actorKind = actorKind,
      ownerId = "owner_" .. accountKey, testAccountAlias = accountKey,
    }, bus.now)
    assert.is_true(acc.ok, tostring(acc.reason))
    if seed then
      acc = bridge.store:apply_account_mutation({
        accountKey = accountKey, entryId = entryId,
        mutator = function(draft)
          seed(draft)
          return true
        end,
      }, bus.now)
      assert.is_true(acc.ok)
    end
    local recovered = bus.server:complete_recovery(accountKey, acc.sessionProfileData)
    assert.is_truthy(recovered)
  end

  recover("alpha", bus:session("alpha").entryId, constants.ACTOR_KINDS.PLAYER, function(draft)
    draft.growth = { level = 1, xpQuarters = 0, skills = { 10 }, choices = {} }
    draft.wallet.beriBalance = 200
  end)
  bus.server:register_bot({ accountKey = "bravo", requiresRecovery = true })
  recover("bravo", bus:session("bravo").entryId, constants.ACTOR_KINDS.LOCAL_BOT, function(draft)
    draft.growth = { level = 1, xpQuarters = 0, skills = { 10 }, choices = {} }
    draft.wallet.beriBalance = 0
  end)
  bus:drain()

  bus.bridge, bus.service, bus.backendFixture = bridge, service, backendFixture
  return bus
end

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

-- 复用真实弹道把 victim 打到 40 血后由 shooter 击沉。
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

-- 模拟同一物理步内按先后发生的沉船事件（battle.sink_ship 已写 death）。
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
  -- 与 runtime.resolve_battle 一致：先把战斗克隆体的 combat 同步回注册表再派发 sunk。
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
  it("两次击沉四步到账：50 经验/60 贝里、累计赏金 120、升 2 级与赏格 105，回执确认且防重", function()
    local bus = start_two()
    local deathId1 = shoot_sink(bus, "alpha", "bravo", "first")
    bus:drain()

    local alphaProfile = bus:profile("alpha")
    local bravoProfile = bus:profile("bravo")
    assert.is_not_nil(bravoProfile.pendingDeath)
    assert.are.equal(deathId1, bravoProfile.pendingDeath.deathId)
    -- 对手击沉不额外产生独立 death_freeze 操作记录，只有合并的 kill_death_confirm。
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

    -- 乙普通复活后再次击沉：甲累计 120 赏金、升 2 级、两连杀赏格 70×1.5=105。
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

    -- 宝箱不计入赏金：复用既有 credit_reward 通道也不改变 bountyEarned。
    bus.service:credit_reward(bus.server, bus:session("alpha"), {
      eventType = "chest", businessId = "chest_after_kill", xpQuarters = 0, beri = 100,
    })
    bus:drain()
    assert.are.equal(420, bus:profile("alpha").wallet.beriBalance)
    assert.are.equal(120, bus:session("alpha").combat.bountyEarned)

    -- 再次核对与重推均不重复加账。
    bus.service:reconcile_kills(bus.server, bus:session("alpha"))
    bus.service:reconcile_kills(bus.server, bus:session("bravo"))
    bus:drain()
    assert.are.equal(420, bus:profile("alpha").wallet.beriBalance)
    assert.are.equal(120, bus:session("alpha").combat.bountyEarned)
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

    -- 第 1 击：甲沉乙；紧接着第 2 击：乙的在途弹沉甲（同一物理步先后）。
    emit_sunk(bus, bravo, alpha, 1)
    emit_sunk(bus, alpha, bravo, 2)
    assert.are.equal(2, bus:session("alpha").combat.streak)
    bus:drain()

    local alphaProfile, bravoProfile = bus:profile("alpha"), bus:profile("bravo")
    -- 甲死时连杀已含前一击（2 连杀 → 赏格 90）。
    assert.is_not_nil(alphaProfile.pendingDeath)
    assert.are.equal(90, alphaProfile.pendingDeath.frozenBounty)
    assert.is_not_nil(bravoProfile.pendingDeath)
    assert.are.equal(60, bravoProfile.pendingDeath.frozenBounty)

    -- 甲击沉乙（hitOrder 1）早于甲自身阵亡（hitOrder 2）：赏金与经验立即入账并进惩罚快照。
    assert.are.equal(260, alphaProfile.wallet.beriBalance)
    assert.are.equal(200, alphaProfile.growth.xpQuarters)
    assert.are.equal(200, alphaProfile.pendingDeath.growthSnapshot.xpQuarters)
    -- 乙击沉甲（hitOrder 2）晚于乙自身阵亡（hitOrder 1）：奖励延期到复活惩罚后。
    assert.are.equal(0, bravoProfile.wallet.beriBalance)
    assert.are.equal(0, bravoProfile.growth.xpQuarters)
    assert.are.equal(1, #bravoProfile.pendingDeath.postDeathRewards)

    bus:step(16)
    bus:drain()
    assert.is_true(settle_both(bus))

    alphaProfile, bravoProfile = bus:profile("alpha"), bus:profile("bravo")
    assert.are.equal(260, alphaProfile.wallet.beriBalance)
    assert.are.equal(0, alphaProfile.growth.xpQuarters)
    -- 乙击沉的是 2 连杀甲（冻结赏格 90），延迟入账后钱包与赏金均为 90。
    assert.are.equal(90, bravoProfile.wallet.beriBalance)
    assert.are.equal(200, bravoProfile.growth.xpQuarters)
    -- 本局复活延续已得赏金计数。
    assert.are.equal(60, bus:session("alpha").combat.bountyEarned)
    assert.are.equal(90, bus:session("bravo").combat.bountyEarned)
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

    -- 未过退避窗口的连续 step 不得重试同一故障写。
    for _ = 1, 5 do
      bus:step(0)
      bus:drain()
    end
    assert.are.equal(attemptsAfterFirst, update_attempts(bus.backendFixture, alphaKey))

    -- 即便时间越过乙的复活倒计时，第 2 步 pendingDeath 未落盘前乙也不得复活。
    bus:step(20)
    bus:drain()
    assert.is_nil(bus:profile("bravo").pendingDeath)
    assert.are.equal(0, #bus:profile("bravo").deathHistory)
    assert.is_truthy(bus:session("bravo").combat.death)

    -- 故障队列耗尽后重试成功，四步自动补齐并只入账一次。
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

    -- 重启后的全新协调器实例（无任何内存 flow），由甲侧 reconcile 接口驱动。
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
    -- 线索已落盘、第 3 步尚未写入：此时给甲键注入一次写后丢回包故障。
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

    -- 未持有主档租约的本地机器人击沉乙：乙独立冻结死亡并正常复活，无四步流程。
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
