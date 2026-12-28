local constants = require("common.core.constants")
local ship_stats = require("common.domain.ship_stats")
local weapons = require("common.domain.weapons")
local skill_view = require("client.rules.skill_view")
local profile_store = require("server.rules.profile_store")
local growth_ledger = require("server.rules.growth_ledger")
local datastore_fixture = require("tests.support.datastore_fixture")

local DATASTORE_NAME = "se_cannon100_m1_skill_test"
local TEST_SCOPE = "m1_skill_scope"

local function open_store(backend, writerTag)
  return profile_store.new({
    storage = backend:open_handle(DATASTORE_NAME, TEST_SCOPE, writerTag),
    isolation = {
      mapId = "m1_skill_test_map",
      environment = "studio_test",
      dataStoreName = DATASTORE_NAME,
      testScope = TEST_SCOPE,
      testAccountAlias = "test_alpha",
    },
    leaseTtlSeconds = 60,
  })
end

local function acquire(store, accountKey, entryId, ownerId, nowSeconds)
  return store:acquire_entry({
    accountKey = accountKey,
    actorKind = constants.ACTOR_KINDS.PLAYER,
    entryId = entryId,
    ownerId = ownerId,
    testAccountAlias = "test_alpha",
  }, nowSeconds)
end

local function scripted_rng(skills, dealLevel, targetHand)
  local growth = require("common.domain.growth")
  local pool, desired = {}, {}
  for _, id in ipairs(growth.legal_skills(skills, dealLevel)) do
    if not growth.skill_info(id).mustOffer then
      pool[#pool + 1] = id
    end
  end
  for _, id in ipairs(targetHand) do
    if not growth.skill_info(id).mustOffer then
      desired[#desired + 1] = id
    end
  end
  local swaps = {}
  for index = 1, #desired do
    local found
    for position = index, #pool do
      if pool[position] == desired[index] then
        found = position
        break
      end
    end
    assert(found, "目标牌不在洗牌池中")
    pool[index], pool[found] = pool[found], pool[index]
    swaps[index] = found
  end
  local cursor = 0
  return function(minimum, maximum)
    cursor = cursor + 1
    assert(cursor <= #swaps, "deal 调用了超出预期的随机次数")
    local value = swaps[cursor]
    assert(value >= minimum and value <= maximum)
    return value
  end
end

local function snapshot_from_profile(profile, entryId)
  local value = profile.growth
  local resolved = ship_stats.resolve(profile)
  return {
    entryId = entryId,
    voyageId = "voyage-" .. entryId,
    connectionEpoch = 1,
    snapshotVersion = 1,
    recoveryStatus = constants.RECOVERY_STATUS.READY,
    controllable = true,
    combat = {
      hp = resolved.maxHp,
      maxHp = resolved.maxHp,
      cooldowns = {},
      growth = {
        level = value.level,
        experience = value.xpQuarters / 4,
        balance = profile.wallet.beriBalance,
        skills = value.skills,
        choices = value.choices,
        pendingChoices = value.level - #value.skills,
      },
    },
  }
end

describe("M1 选卡与真实主档、恢复和属性结算", function()
  it("真实 ledger 选卡升级后拒绝旧候选，恢复回读保留成长与余额，技能改变火炮和损管属性", function()
    local backend = datastore_fixture.new()
    local store = open_store(backend, "skill-a")
    local account, entry = "u_skill_a", "entry-skill-a"
    assert.is_true(acquire(store, account, entry, "owner-a", 100).ok)
    local ledger = growth_ledger.new({ profileStore = store, maxLevel = 2 })

    local first = ledger:choose_skill({
      accountKey = account, entryId = entry, businessId = "pick-1", choiceNumber = 1, skillId = 10,
    }, 101)
    assert.is_true(first.ok)
    assert.are.same({ 10 }, first.profile.growth.skills)
    local baseStats = ship_stats.resolve(first.profile)
    assert.are.same({ heal = 10, ticks = 10, cooldown = 60 }, baseStats.repair)
    assert.are.equal(6, weapons.snapshot(baseStats, "cannon", 0).cooldown)

    ledger.rng = scripted_rng({ 10 }, 2, { 6, 19, 23 })
    local rewarded = ledger:credit_reward({
      accountKey = account, entryId = entry, eventType = "test_reward", businessId = "xp-1",
      xpQuarters = 1000, beri = 320,
    }, 102)
    assert.is_true(rewarded.ok)
    assert.are.same({
      level = 2, xpQuarters = 600, skills = { 10 }, choices = { 6, 19, 23 },
    }, rewarded.profile.growth)
    assert.are.equal(320, rewarded.profile.wallet.beriBalance)

    local oldNumber = ledger:choose_skill({
      accountKey = account, entryId = entry, businessId = "old-number", choiceNumber = 1, skillId = 1,
    }, 103)
    assert.is_false(oldNumber.ok)
    assert.are.equal("stale_choice", oldNumber.reason)
    local oldSkill = ledger:choose_skill({
      accountKey = account, entryId = entry, businessId = "old-skill", choiceNumber = 2, skillId = 10,
    }, 104)
    assert.is_false(oldSkill.ok)
    assert.are.equal("hidden_choice", oldSkill.reason)
    local oldCandidate = ledger:choose_skill({
      accountKey = account, entryId = entry, businessId = "old-candidate", choiceNumber = 2, skillId = 1,
    }, 105)
    assert.is_false(oldCandidate.ok)
    assert.are.equal("hidden_choice", oldCandidate.reason)

    ledger.rng = function(minimum) return minimum end
    local second = ledger:choose_skill({
      accountKey = account, entryId = entry, businessId = "pick-2", choiceNumber = 2, skillId = 19,
    }, 106)
    assert.is_true(second.ok)
    assert.are.same({ 10, 19 }, second.profile.growth.skills)
    assert.are.same({}, second.profile.growth.choices)
    local upgradedStats = ship_stats.resolve(second.profile)
    assert.are.equal(5, weapons.snapshot(upgradedStats, "cannon", 0).cooldown)
    assert.are.same({ heal = 10, ticks = 10, cooldown = 60 }, upgradedStats.repair)
    local duplicate = ledger:choose_skill({
      accountKey = account, entryId = entry, businessId = "pick-3", choiceNumber = 3, skillId = 23,
    }, 107)
    assert.is_false(duplicate.ok)
    assert.are.equal("no_pending_choice", duplicate.reason)

    assert.is_true(store:release_entry({ accountKey = account, entryId = entry }, 108).ok)
    local recoveredStore = open_store(backend, "skill-b")
    local recovered = acquire(recoveredStore, account, "entry-skill-b", "owner-b", 109)
    assert.is_true(recovered.ok)
    assert.are.same(second.profile.growth.skills, recovered.profile.growth.skills)
    assert.are.equal(3, recovered.profile.growth.level)
    assert.are.equal(0, recovered.profile.growth.xpQuarters)
    assert.are.equal(27, recovered.profile.growth.choices[3])
    assert.are.equal(320, recovered.profile.wallet.beriBalance)

    local viewState = skill_view.new()
    skill_view.apply_snapshot(viewState, snapshot_from_profile(recovered.profile, "entry-skill-b"), 110)
    local view = skill_view.project(viewState, 110)
    assert.is_true(view.ready)
    assert.is_true(view.open)
    assert.is_true(view.canRepair)
    assert.are.equal("0/200", view.experienceLabel)
    assert.are.equal("已学技能：损坏管制 → 炮弹填装 I", view.learnedLabel)
    assert.matches("炮 5s", view.passiveLabel, 1, true)
    assert.are.equal(320, view.balance)
  end)

  it("真实 ledger 的首选撞击、舰体强化分支分别改变撞击伤害与最大生命，并投影到面板视图", function()
    local backend = datastore_fixture.new()
    local store = open_store(backend, "hull-a")

    local ramAccount, ramEntry = "u_skill_ram", "entry-ram"
    assert.is_true(acquire(store, ramAccount, ramEntry, "owner-ram", 200).ok)
    local ramLedger = growth_ledger.new({ profileStore = store, maxLevel = 2 })
    local pickedRam = ramLedger:choose_skill({
      accountKey = ramAccount, entryId = ramEntry, businessId = "ram-1", choiceNumber = 1, skillId = 1,
    }, 201)
    assert.is_true(pickedRam.ok)
    assert.are.same(
      { damage = 200, selfDamage = 150, cooldown = 2 },
      ship_stats.resolve(pickedRam.profile).ram
    )
    assert.is_true(store:release_entry({ accountKey = ramAccount, entryId = ramEntry }, 202).ok)

    local account, entry = "u_skill_hull", "entry-hull"
    assert.is_true(acquire(store, account, entry, "owner-hull", 210).ok)
    local ledger = growth_ledger.new({ profileStore = store, maxLevel = 2 })
    local pickedHull = ledger:choose_skill({
      accountKey = account, entryId = entry, businessId = "hull-1", choiceNumber = 1, skillId = 23,
    }, 211)
    assert.is_true(pickedHull.ok)
    local firstStats = ship_stats.resolve(pickedHull.profile)
    assert.are.equal(10, firstStats.reinforcement)
    assert.are.equal(550, firstStats.maxHp)

    ledger.rng = scripted_rng({ 23 }, 2, { 10, 19, 24 })
    local rewarded = ledger:credit_reward({
      accountKey = account, entryId = entry, eventType = "test_reward", businessId = "hull-xp",
      xpQuarters = 1000, beri = 80,
    }, 212)
    assert.is_true(rewarded.ok)
    assert.are.same({ 10, 19, 24 }, rewarded.profile.growth.choices)
    local pickedSecond = ledger:choose_skill({
      accountKey = account, entryId = entry, businessId = "hull-2", choiceNumber = 2, skillId = 24,
    }, 213)
    assert.is_true(pickedSecond.ok)
    local secondStats = ship_stats.resolve(pickedSecond.profile)
    assert.are.equal(20, secondStats.reinforcement)
    assert.are.equal(720, secondStats.maxHp)

    local viewState = skill_view.new()
    local snapshot = snapshot_from_profile(pickedSecond.profile, entry)
    assert.are.equal(720, snapshot.combat.maxHp)
    assert.are.equal(150, snapshot.combat.growth.experience)
    assert.are.equal(80, snapshot.combat.growth.balance)
    skill_view.apply_snapshot(viewState, snapshot, 214)
    local view = skill_view.project(viewState, 214)
    assert.are.equal("已学技能：舰体强化 I → 舰体强化 II", view.learnedLabel)
    assert.matches("最大生命", skill_view.skill_meta(24).description, 1, true)
  end)
end)
