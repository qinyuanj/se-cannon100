local constants = require("common.core.constants")
local combat = require("common.protocol.combat_protocol")
local ship_stats = require("common.domain.ship_stats")
local weapons = require("common.domain.weapons")
local profile_schema = require("server.rules.profile_schema")
local profile_store = require("server.rules.profile_store")
local start_two = require("tests.support.kill_runtime_fixture")

local function contains(values, target)
  for _, value in ipairs(values) do
    if value == target then
      return true
    end
  end
  return false
end

local function start_handoff_runtime()
  local bus = start_two(function(profile)
    if profile.accountKey == "alpha" then
      profile.equipment.owned = { 1, 2, 6, 14, 20 }
      profile.equipment.ammoId = 2
    else
      profile.wallet.beriBalance = 50
    end
  end)
  local draws = { 6, 2, 3 }
  local function fixed_rng(minimum, maximum)
    local value = table.remove(draws, 1)
    assert(value and value >= minimum and value <= maximum, "候选抽卡越界")
    return value
  end
  bus.service.ledger.rng = fixed_rng
  bus.server.hooks.onShipSunk = function(_, event)
    bus.sunkAt = event.time
  end
  return bus
end

local function enable_recovery_hooks(bus)
  bus.server.hooks.onSessionCleanup = bus.saveOnCleanup
  bus.server.hooks.onPlayerJoined = function(runtime, player, session)
    if session and session.recoveryStatus == constants.RECOVERY_STATUS.RECOVERING then
      bus.bridge:start_recovery(runtime, player, session)
    end
  end
end

local function fire_cannon(bus, shooterKey, victimKey, operationId)
  local alphaAtZero = shooterKey == "alpha"
  local shooterPose = alphaAtZero and { x = 0, y = 0.5, z = 0 } or { x = 0, y = 0.5, z = 25 }
  local victimPose = alphaAtZero and { x = 0, y = 0.5, z = 25 } or { x = 0, y = 0.5, z = 0 }
  local shooterHeading = alphaAtZero and 0 or 180
  local victimHeading = alphaAtZero and 180 or 0
  local shooter = bus:session(shooterKey)
  local victim = bus:session(victimKey)
  bus.server:update_ship_pose(shooterKey, shooterPose, shooterHeading)
  bus.server:update_ship_pose(victimKey, victimPose, victimHeading)
  bus.server:update_combat_state(shooter, { hp = shooter.combat.hp, cooldowns = {} })
  bus.server:update_combat_state(victim, { hp = 40, cooldowns = {} })
  bus:step(0)

  local shooterNow = bus:session(shooterKey)
  local intent = assert(combat.build_weapon_intent(
    shooterNow.entryId,
    shooterNow.voyageId,
    operationId,
    {
      weapon = "cannon",
      aimMode = "tap",
      direction = { x = 0, z = alphaAtZero and 1 or -1 },
      rangeFraction = 1,
    },
    shooterNow.connectionEpoch
  ))
  local receipt = bus.server:submit_weapon_intent(shooterNow, intent)
  assert.are.equal("receipt", receipt.action)
  assert.is_true(receipt.message.accepted, receipt.message.reason)
  bus:step(1.25)
  return assert(bus:session(victimKey).combat.death)
end

local function settle_death(bus, deathId)
  assert.is_true(bus:drain_until(function()
    return bus.service.revival.kills:find_flow(deathId) == nil
  end), "击沉四步结算未在预期帧内完成: " .. tostring(deathId))
end

local function revive_account(bus, accountKey)
  local dead = bus:session(accountKey)
  local death = assert(dead.combat.death)
  local remaining = death.reviveAt - bus.now
  assert.is_true(remaining >= 0)
  bus:step(remaining)
  bus:drain()
  assert.is_true(bus:drain_until(function()
    local profile = bus:profile(accountKey)
    local current = bus:session(accountKey)
    return profile ~= nil and current ~= nil and current.voyageId ~= dead.voyageId
      and profile.pendingDeath == nil
  end), accountKey .. " 未完成普通复活")
  return bus:session(accountKey)
end

local function build_step7(bus)
  for index = 1, 2 do
    local death = fire_cannon(bus, "alpha", "bravo", "step7:kill:" .. tostring(index))
    settle_death(bus, death.id)
    local alpha = bus:profile("alpha")
    local bravo = bus:profile("bravo")
    local incoming = assert(alpha.reconciliation.incomingKills[index])
    local outgoing = assert(bravo.reconciliation.outgoingDeaths[index])
    assert.are.same({ death.id, "credited", 60, 200 }, {
      incoming.deathId, incoming.status, incoming.beri, incoming.xpQuarters,
    })
    assert.are.same({ death.id, "confirmed", 60, 200 }, {
      outgoing.deathId, outgoing.status, outgoing.beri, outgoing.xpQuarters,
    })
    revive_account(bus, "bravo")
    bus:step(5)
    bus:drain()
  end
  local alphaBeforeChoice = bus:session("alpha")
  local chosen = bus.service.ledger:choose_skill({
    accountKey = "alpha",
    entryId = alphaBeforeChoice.entryId,
    businessId = "step7:choose19",
    choiceNumber = 2,
    skillId = 19,
  }, bus.now)
  assert.is_true(chosen.ok, chosen.reason or "学习 19 失败")
  bus.server:apply_profile(alphaBeforeChoice, chosen.sessionProfileData)
  bus:step(0)
  bus:drain()

  local alphaProfile = bus:profile("alpha")
  local bravoProfile = bus:profile("bravo")
  local alphaSession = bus:session("alpha")
  local bravoSession = bus:session("bravo")
  assert.are.same({ 2, 0, { 10, 19 }, {} }, {
    alphaProfile.growth.level,
    alphaProfile.growth.xpQuarters,
    alphaProfile.growth.skills,
    alphaProfile.growth.choices,
  })
  assert.are.same({ 320, 2, true }, {
    alphaProfile.wallet.beriBalance,
    alphaProfile.equipment.ammoId,
    contains(alphaProfile.equipment.owned, 2),
  })
  local expected = { kills = 2, deaths = 0, bestStreak = 2, maxBounty = 105, bountyEarned = 120 }
  assert.are.same(expected, alphaProfile.statistics.history)
  assert.are.same(expected, alphaProfile.statistics.entry)
  assert.are.same({ 2, 0, 600, 600, 2, 120, 105 }, {
    alphaSession.combat.growth.level,
    alphaSession.combat.growth.experience,
    alphaSession.combat.hp,
    alphaSession.combat.maxHp,
    alphaSession.combat.streak,
    alphaSession.combat.bountyEarned,
    alphaSession.combat.bounty,
  })
  assert.are.same({ 1, 0, { 10 }, 50, 2 }, {
    bravoProfile.growth.level,
    bravoProfile.growth.xpQuarters,
    bravoProfile.growth.skills,
    bravoProfile.wallet.beriBalance,
    #bravoProfile.deathHistory,
  })
  assert.are.equal(2, #bravoProfile.reconciliation.outgoingDeaths)
  assert.are.equal(0, #alphaProfile.deathHistory)
  assert.is_true(combat.valid_state(alphaSession.combat))
  assert.is_true(combat.valid_state(bravoSession.combat))
  return bus
end

local function assert_normal_respawn(bus, previous, deathId, bountyEarned)
  local profile = bus:profile("alpha")
  local current = bus:session("alpha")
  assert.are.equal(previous.entryId, current.entryId)
  assert.are_not.equal(previous.voyageId, current.voyageId)
  assert.are.same({ 1, 0, { 10 }, {} }, {
    profile.growth.level, profile.growth.xpQuarters, profile.growth.skills, profile.growth.choices,
  })
  assert.are.same({ 320, 2, true }, {
    profile.wallet.beriBalance,
    profile.equipment.ammoId,
    contains(profile.equipment.owned, 2),
  })
  assert.is_nil(profile.pendingDeath)
  assert.are.equal(1, #profile.deathHistory)
  local history = profile.deathHistory[1]
  assert.are.same({
    deathId, "normal", 19, previous.voyageId, current.voyageId, 0, 0,
  }, {
    history.deathId,
    history.settlementMode,
    history.removedSkill,
    history.previousVoyageId,
    history.newVoyageId,
    history.beriDelta,
    history.xpQuartersDelta,
  })
  assert.are.equal("normal", history.route)
  assert.is_true(profile.revivalSpawn.spawnedConfirmed)
  assert.are.equal(deathId, profile.revivalSpawn.deathId)
  assert.are.equal(current.voyageId, profile.revivalSpawn.voyageId)
  assert.are.equal(5, profile.revivalSpawn.shieldDurationSeconds)
  assert.is_near(5, current.combat.shieldUntil - profile.revivalSpawn.firstSpawnAtSeconds, 1e-6)

  local live = current.combat
  assert.are.equal(1, live.growth.level)
  assert.are.equal(0, live.growth.experience)
  assert.are.same({ 10 }, live.growth.skills)
  assert.are.equal(320, live.growth.balance)
  assert.are.same({ 2, 500, 500, 0, 60, bountyEarned }, {
    live.ammoId,
    live.hp,
    live.maxHp,
    live.streak,
    live.bounty,
    live.bountyEarned,
  })
  assert.is_nil(live.death)
  assert.is_nil(live.cooldowns.cannon)
  local stats = ship_stats.resolve(live)
  assert.are.equal(6, weapons.cooldown("cannon", stats.level, stats.learned))
  assert.are.equal(2, #profile.reconciliation.incomingKills)
  assert.are.equal(1, #profile.reconciliation.outgoingDeaths)
end

local function counter_kill(bus, expected)
  local victim = bus:session("alpha")
  local death = fire_cannon(bus, "bravo", "alpha", "reverse")
  settle_death(bus, death.id)
  local alpha, bravo = bus:profile("alpha"), bus:profile("bravo")
  local pending = assert(alpha.pendingDeath)
  local frozen = pending.growthSnapshot
  assert.are.same({ death.id, "pending", 2, 0, { 10, 19 }, expected.bounty }, {
    pending.deathId, pending.status, frozen.level, frozen.xpQuarters, frozen.skills, pending.frozenBounty,
  })
  assert.are.equal(bus.sunkAt + 20, death.reviveAt)
  assert.are.equal(death.reviveAt, pending.reviveAtSeconds)
  assert.are.equal(pending.reviveAtSeconds - pending.frozenAtSeconds, pending.remainingSeconds)
  assert.is_true(pending.frozenAtSeconds >= bus.sunkAt and pending.frozenAtSeconds <= bus.now)
  assert.is_true(pending.remainingSeconds > 19 and pending.remainingSeconds <= 20)
  assert.are.equal(320, alpha.wallet.beriBalance)
  assert.are.equal(1, #bravo.reconciliation.incomingKills)
  local credit = bravo.reconciliation.incomingKills[1]
  assert.are.same({ death.id, "credited", expected.bounty, 300, 2, expected.streak }, {
    credit.deathId, credit.status, credit.beri, credit.xpQuarters, credit.victimLevel, credit.victimStreak,
  })
  assert.are.equal(1, #alpha.reconciliation.outgoingDeaths)
  local debit = alpha.reconciliation.outgoingDeaths[1]
  assert.are.same({ death.id, "confirmed", expected.bounty, 300 }, {
    debit.deathId, debit.status, debit.beri, debit.xpQuarters,
  })
  assert.are.same({ 1, 300, expected.balance, 2 }, {
    bravo.growth.level, bravo.growth.xpQuarters, bravo.wallet.beriBalance, #bravo.deathHistory,
  })
  assert.are.equal(75, bus:session("bravo").combat.growth.experience)
  revive_account(bus, "alpha")
  assert_normal_respawn(bus, victim, death.id, expected.earned)
  assert.are.equal(expected.balance, bus:profile("bravo").wallet.beriBalance)
  assert.are.equal(75, bus:session("bravo").combat.growth.experience)
end

describe("M1-C3 反杀与 M2 交接", function()
  it("第 7 步两连杀后立即反杀，冻结 105，乙得 75 经验与 155 万贝里", function()
    local bus = build_step7(start_handoff_runtime())
    counter_kill(bus, { bounty = 105, balance = 155, streak = 2, earned = 120 })
  end)

  it("第 8 步正式离场重进保留成长与实心弹并清连杀，再出港反杀冻结 70，乙最终 120 万贝里", function()
    local bus = build_step7(start_handoff_runtime())
    enable_recovery_hooks(bus)
    local step7Alpha = bus:session("alpha")
    local oldVoyageId = step7Alpha.voyageId
    assert.is_not_nil(bus.server.areaState.objects[oldVoyageId])

    bus.players.PlayerRemoving:emit(bus.player)
    assert.is_true(bus:drain_until(function()
      return bus:session("alpha") == nil and bus.bridge.store:get_active_lease("alpha") == nil
    end), "甲正式离场后未释放会话与租约")
    assert.is_nil(bus.server.areaState.objects[oldVoyageId])
    assert.is_not_nil(bus.bridge.store:read_account_profile({ accountKey = "alpha" }).record)

    bus.players.PlayerAdded:emit(bus.player)
    assert.is_true(bus:drain_until(function()
      local current = bus:session("alpha")
      return current ~= nil and current.voyageId ~= nil
        and current.recoveryStatus == constants.RECOVERY_STATUS.READY
        and bus.bridge.store:get_active_lease("alpha") ~= nil
    end), "甲正式重进后未完成恢复出港")

    local rejoined = bus:session("alpha")
    assert.are_not.equal(step7Alpha.entryId, rejoined.entryId)
    assert.are_not.equal(step7Alpha.voyageId, rejoined.voyageId)
    local profile = bus:profile("alpha")
    assert.are.same({ 2, 0, { 10, 19 }, {} }, {
      profile.growth.level,
      profile.growth.xpQuarters,
      profile.growth.skills,
      profile.growth.choices,
    })
    assert.are.same({ 320, 2, true }, {
      profile.wallet.beriBalance,
      profile.equipment.ammoId,
      contains(profile.equipment.owned, 2),
    })
    assert.are.equal(2, #profile.reconciliation.incomingKills)
    assert.are.equal(0, #profile.deathHistory)
    assert.is_nil(profile.pendingDeath)
    assert.are.same({ kills = 2, deaths = 0, bestStreak = 2, maxBounty = 105, bountyEarned = 120 },
      profile.statistics.history)
    assert.are.same({ kills = 0, deaths = 0, bestStreak = 0, maxBounty = 70, bountyEarned = 0 },
      profile.statistics.entry)
    local combatAfterReentry = rejoined.combat
    assert.are.same({ 2, 0, { 10, 19 }, 320, 2, 600, 600, 0, 70, 0 }, {
      combatAfterReentry.growth.level,
      combatAfterReentry.growth.experience,
      combatAfterReentry.growth.skills,
      combatAfterReentry.growth.balance,
      combatAfterReentry.ammoId,
      combatAfterReentry.hp,
      combatAfterReentry.maxHp,
      combatAfterReentry.streak,
      combatAfterReentry.bounty,
      combatAfterReentry.bountyEarned,
    })
    assert.is_nil(combatAfterReentry.cooldowns.cannon)
    assert.are.same({ 1, 0, { 10 }, 50, 2 }, {
      bus:profile("bravo").growth.level,
      bus:profile("bravo").growth.xpQuarters,
      bus:profile("bravo").growth.skills,
      bus:profile("bravo").wallet.beriBalance,
      #bus:profile("bravo").deathHistory,
    })

    counter_kill(bus, { bounty = 70, balance = 120, streak = 0, earned = 0 })
  end)

  it("无统计字段的旧档按已确认击沉、阵亡和待处理记录恢复原值", function()
    local bus = build_step7(start_handoff_runtime())
    local old = bus:profile("alpha")
    old.statistics, old.lease.entryId = nil, nil
    for _, item in ipairs(old.reconciliation.incomingKills) do item.killerLevel = nil end
    local migrated = assert(profile_schema.upgrade_profile(old))
    assert.are.same({ kills = 2, deaths = 0, bestStreak = 2, maxBounty = 105, bountyEarned = 120 },
      migrated.statistics.history)
    local victim = bus:profile("bravo")
    victim.statistics, victim.lease.entryId = nil, nil
    migrated = assert(profile_schema.upgrade_profile(victim))
    assert.are.equal(2, migrated.statistics.history.deaths)
    assert.are.same(migrated, profile_schema.upgrade_profile(migrated))
  end)

  it("第 7 步存档离场后，同隔离域的 M2 存储连续冷读两档两次一致且可接管甲档", function()
    local bus = build_step7(start_handoff_runtime())
    enable_recovery_hooks(bus)
    bus.players.PlayerRemoving:emit(bus.player)
    bus.server:remove_bot("bravo")
    assert.is_true(bus:drain_until(function()
      return bus:session("alpha") == nil and bus:session("bravo") == nil
        and bus.bridge.store:get_active_lease("alpha") == nil
        and bus.bridge.store:get_active_lease("bravo") == nil
    end), "封存前未释放双档租约")

    local isolation = bus.bridge.isolation
    local storage = bus.backendFixture:open_handle(
      isolation.dataStoreName, isolation.testScope, "m2-handoff-reader"
    )
    local m2Store = profile_store.new({
      storage = storage,
      isolation = isolation,
      leaseTtlSeconds = 300,
    })
    local versionBefore = bus.backendFixture.versionSeq
    local alphaFirst = m2Store:read_account_profile({ accountKey = "alpha" })
    local alphaSecond = m2Store:read_account_profile({ accountKey = "alpha" })
    local bravoFirst = m2Store:read_account_profile({
      accountKey = "bravo",
      actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
    })
    local bravoSecond = m2Store:read_account_profile({
      accountKey = "bravo",
      actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
    })
    assert.is_true(alphaFirst.ok and alphaFirst.found)
    assert.is_true(alphaSecond.ok and alphaSecond.found)
    assert.is_true(bravoFirst.ok and bravoFirst.found)
    assert.is_true(bravoSecond.ok and bravoSecond.found)
    assert.are.equal(versionBefore, bus.backendFixture.versionSeq)
    assert.are.same(alphaFirst.record, alphaSecond.record)
    assert.are.same(bravoFirst.record, bravoSecond.record)
    assert.are.equal(profile_schema.SCHEMA_VERSION, alphaFirst.record.schemaVersion)

    local alpha = alphaSecond.record
    assert.are.same({ 2, 0, { 10, 19 }, {}, 320 }, {
      alpha.growth.level,
      alpha.growth.xpQuarters,
      alpha.growth.skills,
      alpha.growth.choices,
      alpha.wallet.beriBalance,
    })
    assert.are.same({ 2, { 1, 2, 6, 14, 20 } }, {
      alpha.equipment.ammoId,
      alpha.equipment.owned,
    })
    assert.are.equal(2, #alpha.reconciliation.incomingKills)
    assert.are.equal(0, #alpha.deathHistory)
    assert.is_nil(alpha.pendingDeath)
    assert.is_false(alpha.entitlements.autoAimOwned)
    assert.is_false(alpha.entitlements.autoAimEnabled)
    assert.are.same(alphaFirst.record.entitlements, alphaSecond.record.entitlements)
    assert.are.same(alphaFirst.record.growth, alphaSecond.record.growth)
    assert.are.same(alphaFirst.record.wallet, alphaSecond.record.wallet)

    local bravo = bravoSecond.record
    assert.are.same({ 1, 0, { 10 }, {}, 50, 2 }, {
      bravo.growth.level,
      bravo.growth.xpQuarters,
      bravo.growth.skills,
      bravo.growth.choices,
      bravo.wallet.beriBalance,
      #bravo.deathHistory,
    })
    assert.are.equal(2, #bravo.reconciliation.outgoingDeaths)
    for index = 1, 2 do
      local credit, debit = alpha.reconciliation.incomingKills[index], bravo.reconciliation.outgoingDeaths[index]
      assert.are.same({ "credited", "confirmed", credit.deathId, credit.deathId }, {
        credit.status, debit.status, debit.deathId, bravo.deathHistory[index].deathId,
      })
    end

    local acquired = m2Store:acquire_entry({
      accountKey = "alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "m2-handoff-entry-alpha",
      ownerId = "m2-handoff-owner-alpha",
      testAccountAlias = "alpha",
    }, bus.now)
    assert.is_true(acquired.ok, acquired.reason or acquired.state)
    assert.are.same(alpha.growth, acquired.profile.growth)
    assert.are.same(alpha.equipment, acquired.profile.equipment)
    assert.are.same(alpha.wallet, acquired.profile.wallet)
    assert.are.same(alpha.entitlements, acquired.profile.entitlements)
    local liveRead = m2Store:read_account_profile({ accountKey = "alpha" })
    assert.is_true(liveRead.ok and liveRead.found)
    assert.are.same(acquired.profile, liveRead.record)
    assert.is_true(m2Store:release_entry({
      accountKey = "alpha",
      entryId = "m2-handoff-entry-alpha",
    }, bus.now).ok)
  end)
end)
