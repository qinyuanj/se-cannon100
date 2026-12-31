local area = require("server.rules.area_sync")
local battle = require("server.rules.battle")
local effects = require("server.rules.continuous_effects")
local combat_protocol = require("common.protocol.combat_protocol")
local ship_stats = require("common.domain.ship_stats")
local scene = require("common.domain.scene_config").get_scene()

local function copy(value)
  if type(value) ~= "table" then return value end
  local result = {}
  for key, item in pairs(value) do result[key] = copy(item) end
  return result
end

local function make_session(accountKey, x, z, headingDeg, options)
  options = options or {}
  local skills = copy(options.skills or {})
  local growth = options.growth or {
    level = options.level or 1,
    experience = 0,
    balance = 0,
    skills = skills,
    choices = {},
  }
  local equipment = options.equipment and copy(options.equipment) or nil
  local stats = ship_stats.resolve({
    growth = growth,
    equipment = equipment,
    skinKey = options.skinKey,
  })
  return {
    accountKey = accountKey,
    entryId = "entry-" .. accountKey,
    voyageId = "voyage-" .. accountKey,
    runId = "run",
    combat = {
      cooldowns = copy(options.cooldowns or {}),
      hp = options.hp or stats.maxHp,
      maxHp = options.maxHp or stats.maxHp,
      ownedAmmo = copy(options.ownedAmmo or { 1, 2, 3, 4, 5 }),
      ammoId = options.ammoId or 1,
      growth = copy(growth),
      equipment = equipment,
      skinKey = options.skinKey,
      skin = stats.skinKey,
      hullTier = stats.hullTier,
      sealedUntil = options.sealedUntil,
      shieldUntil = options.shieldUntil,
      sprintUntil = options.sprintUntil,
    },
    shipPosition = { x = x, y = 0, z = z },
    shipHeadingDeg = headingDeg or 0,
  }
end

local function fresh()
  return battle.new({ scene = scene, sweep = function() end }), area.new(100)
end

local function step(state, sessions, field, now, repairs)
  local frame = battle.advance(state, sessions, field, now, repairs)
  for _, impact in ipairs(frame.impacts) do
    area.finish_shot(field, impact.shot.salvo.id, impact.index, impact)
  end
  return frame
end

local function set_pose(session, x, z, headingDeg)
  session.shipPosition = { x = x, y = 0, z = z }
  if headingDeg ~= nil then session.shipHeadingDeg = headingDeg end
end

local function fire_one(state, field, shooter, ammoId, target, now)
  shooter.combat.ammoId = ammoId
  shooter.combat.cooldowns = shooter.combat.cooldowns or {}
  shooter.combat.cooldowns.cannon = nil
  local result = battle.fire(state, shooter, {
    weapon = "cannon",
    aimMode = "drag",
    target = copy(target),
  }, now)
  assert.is_true(result.accepted, result.reason)
  result.shot.salvo.inFlight = { 1 }
  assert.is_true(area.publish(field, result.salvo, result.shot))
  return result
end

local function add_zero_time_shot(state, field, shooter, ammoId, targetSession, firedAt)
  state.sequence = state.sequence + 1
  local position = copy(targetSession.shipPosition)
  local id = shooter.runId .. ":manual:" .. state.sequence
  local radius = ammoId == 4 and 2 or (ammoId == 3 or ammoId == 5) and 1.5 or 3
  local damage = ({ 40, 80, 30, 70, 80 })[ammoId]
  local salvo = {
    kind = "salvo",
    id = id,
    voyageId = shooter.voyageId,
    firedAt = firedAt,
    weapon = "cannon",
    ammo = ({ "grape", "solid", "chain", "explosive", "incendiary" })[ammoId],
    side = "right",
    shipPosition = copy(position),
    shipHeadingDeg = shooter.shipHeadingDeg or 0,
    hullTier = shooter.combat.hullTier or 1,
    scale = 1,
    origin = copy(position),
    target = copy(position),
    duration = 0,
    inFlight = { 1 },
    radius = radius,
  }
  local shot = {
    accountKey = shooter.accountKey,
    entryId = shooter.entryId,
    weapon = "cannon",
    weaponId = 14,
    pounds = 6,
    ammo = salvo.ammo,
    ammoId = ammoId,
    count = 1,
    range = 25,
    speed = 20,
    arcHeight = 4,
    damage = damage,
    radius = radius,
    cooldown = 6,
    firedAt = firedAt,
    readyAt = firedAt + 6,
    hullTier = shooter.combat.hullTier or 1,
    skinKey = shooter.combat.skinKey,
    requestedDistance = 0,
    salvo = salvo,
    sequence = state.sequence,
  }
  field.objects[id] = combat_protocol.copy(salvo)
  field.shotsBySalvo[id] = shot
  return shot
end

local function seed_damage_effects(state, target, appliedAt, chainCount, igniteCount, tickDamage)
  local bucket = state.effects.byAccount[target.accountKey]
  assert.is_not_nil(bucket)
  for index = 1, chainCount or 0 do
    assert.is_not_nil(effects.add_chain(bucket, {
      accountKey = "seeded-chain-" .. index,
      entryId = "seeded-entry-" .. index,
      voyageId = "seeded-voyage-" .. index,
      salvoId = "seeded-salvo-" .. index,
      shotIndex = index,
    }, appliedAt))
  end
  for index = 1, igniteCount or 0 do
    assert.is_not_nil(effects.add_ignite(bucket, {
      accountKey = "seeded-burn-" .. index,
      entryId = "seeded-entry-" .. index,
      voyageId = "seeded-voyage-" .. index,
      salvoId = "seeded-salvo-" .. index,
      shotIndex = index,
    }, appliedAt, tickDamage or 5))
  end
  bucket.manageCombatFields = true
  target.combat.chainStacks = effects.chain_stacks(bucket)
  target.combat.igniteStacks = effects.ignite_stacks(bucket)
  return bucket
end

local function ram_case(angleDeg, firstOptions, secondOptions, firstEnd, secondEnd)
  local state, field = fresh()
  local first = make_session("a", 0, 0, 0, firstOptions)
  local radians = math.rad(angleDeg)
  local second = make_session("b", 6 * math.sin(radians), 6 * math.cos(radians), 180, secondOptions)
  local sessions = { first, second }
  step(state, sessions, field, 0)
  set_pose(first, firstEnd.x, firstEnd.z, firstEnd.headingDeg)
  set_pose(second, secondEnd.x, secondEnd.z, secondEnd.headingDeg)
  local frame = step(state, sessions, field, 1)
  return {
    rams = frame.rams,
    sunk = frame.sunk,
    changes = frame.changes,
    first = first,
    second = second,
    state = state,
    field = field,
    sessions = sessions,
  }
end

describe("M2 持续效果与撞击实弹结算", function()
  it("真实发射链弹锁三弹快照，逐次叠至三层并阻止第四枚刷新计时", function()
    local state, field = fresh()
    local shooter = make_session("shooter", 0, 0, 0)
    local target = make_session("target", 0, 10, 180)
    step(state, { shooter, target }, field, 0)
    local first = fire_one(state, field, shooter, 3, target.shipPosition, 0)
    assert.are.same({ "chain", 30, 1.5 }, { first.shot.ammo, first.shot.damage, first.shot.radius })
    local frame = step(state, { shooter, target }, field, 1)
    local hitTime = frame.impacts[1].time
    assert.are.equal(470, target.combat.hp)
    assert.are.equal(1, target.combat.chainStacks)
    assert.is_nil(target.combat.speedMultiplier)
    assert.is_near(0.8, battle.speed_multiplier(state, target, hitTime), 1e-12)
    local bucket = state.effects.byAccount.target
    assert.are.equal(1, #bucket.chain)
    assert.are.equal(first.salvo.id, bucket.chain[1].salvoId)
    assert.are.equal(1, bucket.chain[1].shotIndex)
    assert.are.equal(hitTime + 10, bucket.chain[1].expiresAt)

    for _ = 1, 2 do
      fire_one(state, field, shooter, 3, target.shipPosition, 1)
    end
    step(state, { shooter, target }, field, 2)
    assert.are.equal(410, target.combat.hp)
    assert.are.equal(3, target.combat.chainStacks)
    assert.are.equal(3, #bucket.chain)
    assert.is_near(0.4, battle.speed_multiplier(state, target, 1), 1e-12)
    local expiries = { bucket.chain[1].expiresAt, bucket.chain[2].expiresAt, bucket.chain[3].expiresAt }
    fire_one(state, field, shooter, 3, target.shipPosition, 2)
    step(state, { shooter, target }, field, 3)
    assert.are.equal(380, target.combat.hp)
    assert.are.equal(3, target.combat.chainStacks)
    for index = 1, 3 do
      assert.are.equal(expiries[index], bucket.chain[index].expiresAt)
    end

    target.combat.sprintUntil = 5
    step(state, { shooter, target }, field, 3)
    assert.is_near(1.4, battle.speed_multiplier(state, target, 3), 1e-12)
    assert.is_nil(target.combat.speedMultiplier)
    local firstExpired = step(state, { shooter, target }, field, expiries[1])
    assert.are.equal(2, target.combat.chainStacks)
    assert.is_near(0.6, battle.speed_multiplier(state, target, expiries[1]), 1e-12)
    assert.is_nil(target.combat.speedMultiplier)
    local changed = {}
    for _, session in ipairs(firstExpired.changes) do changed[session.accountKey] = true end
    assert.is_true(changed.target)
    local allExpired = step(state, { shooter, target }, field, expiries[3] + 1e-6)
    assert.are.equal(0, target.combat.chainStacks)
    assert.is_near(1, battle.speed_multiplier(state, target, expiries[3] + 1e-6), 1e-12)
    local allChanged = {}
    for _, session in ipairs(allExpired.changes) do allChanged[session.accountKey] = true end
    assert.is_true(allChanged.target)
  end)

  it("真实发射爆破弹保留半径 2，边界内受击、外侧一厘米落空", function()
    local state, field = fresh()
    local shooter = make_session("shooter", 0, 0, 0)
    local nearTarget = make_session("near", 1.1, 15.347, 0)
    local farTarget = make_session("far", 1.1, 15.357, 0)
    local sessions = { shooter, nearTarget, farTarget }
    step(state, sessions, field, 0)
    shooter.combat.ammoId = 4
    local result = battle.fire(state, shooter, {
      weapon = "cannon",
      aimMode = "drag",
      direction = { x = 0, z = 1 },
      rangeFraction = 0.4,
    }, 0)
    assert.is_true(result.accepted, result.reason)
    assert.are.same({ "explosive", 70, 2 }, {
      result.shot.ammo, result.shot.damage, result.shot.radius,
    })
    result.shot.salvo.inFlight = { 1 }
    area.publish(field, result.salvo, result.shot)
    local frame = step(state, sessions, field, 1)
    assert.are.equal(1, #frame.impacts)
    assert.are.equal("range", frame.impacts[1].kind)
    assert.are.equal(2, frame.impacts[1].radius)
    assert.are.equal(430, nearTarget.combat.hp)
    assert.are.equal(500, farTarget.combat.hp)
  end)

  it("燃烧弹保存发射皮肤，逐秒十跳累计后移除且致死跳归该层来源", function()
    local state, field = fresh()
    local shooter = make_session("shooter", 0, 0, 0, {
      skinKey = "skin_08",
      equipment = { owned = { 19 } },
    })
    local target = make_session("target", 0, 10, 180)
    local sessions = { shooter, target }
    step(state, sessions, field, 0)
    local fired = fire_one(state, field, shooter, 5, target.shipPosition, 0)
    assert.are.same({ "incendiary", 160, 1.5, "skin_08" }, {
      fired.shot.ammo, fired.shot.damage, fired.shot.radius, fired.shot.skinKey,
    })
    local frame = step(state, sessions, field, 1)
    local hitTime = frame.impacts[1].time
    assert.are.equal(340, target.combat.hp)
    local bucket = state.effects.byAccount.target
    assert.are.equal(25, bucket.ignite[1].damage)
    for tickIndex = 1, 10 do
      local tickFrame = step(state, sessions, field, hitTime + tickIndex)
      assert.are.equal(1, #tickFrame.ticks)
      assert.is_near(hitTime + tickIndex, tickFrame.ticks[1].time, 1e-9)
      assert.are.equal(tickIndex < 10 and 1 or 0, target.combat.igniteStacks)
    end
    assert.are.equal(90, target.combat.hp)
    assert.are.equal(0, #bucket.ignite)

    local lethalState, lethalField = fresh()
    local lethalShooter = make_session("shooter", 0, 0, 0, {
      skinKey = "skin_08",
      equipment = { owned = { 19 } },
    })
    local lethalTarget = make_session("target", 0, 10, 180, { hp = 260 })
    local lethalSessions = { lethalShooter, lethalTarget }
    step(lethalState, lethalSessions, lethalField, 0)
    local lethalShot = fire_one(lethalState, lethalField, lethalShooter, 5, lethalTarget.shipPosition, 0)
    local hitFrame = step(lethalState, lethalSessions, lethalField, 1)
    local lethalHitTime = hitFrame.impacts[1].time
    local deathFrame = step(lethalState, lethalSessions, lethalField, lethalHitTime + 5)
    assert.are.equal(0, lethalTarget.combat.hp)
    assert.are.equal(1, #deathFrame.sunk)
    local death = deathFrame.sunk[1]
    assert.are.equal(lethalTarget, death.victim)
    assert.are.equal("shooter", death.attacker)
    assert.are.equal("entry-shooter", death.attackerEntryId)
    assert.are.equal(lethalShot.salvo.id, death.salvoId)
    assert.are.equal(1, death.shotIndex)
    assert.are.equal("ignite", death.cause)
    assert.is_near(lethalHitTime + 4, death.time, 1e-9)
  end)

  it("护盾期间已有点燃照常计时但跳过跳伤，到期后恢复跳伤且新负面上盾期间不落地", function()
    local state, field = fresh()
    local shooter = make_session("shooter", 0, 0, 0)
    local target = make_session("target", 0, 10, 180)
    local sessions = { shooter, target }
    step(state, sessions, field, 0)
    fire_one(state, field, shooter, 5, target.shipPosition, 0)
    local frame = step(state, sessions, field, 1)
    local hitTime = frame.impacts[1].time
    target.combat.shieldUntil = hitTime + 2.51
    local skipped = step(state, sessions, field, hitTime + 3.51)
    assert.are.equal(3, #skipped.ticks)
    assert.is_true(skipped.ticks[1].skippedShield)
    assert.is_true(skipped.ticks[2].skippedShield)
    assert.is_false(skipped.ticks[3].skippedShield)
    assert.are.equal(415, target.combat.hp)
    assert.are.equal(1, target.combat.igniteStacks)
    step(state, sessions, field, hitTime + 10.51)
    assert.are.equal(380, target.combat.hp)
    assert.are.equal(0, target.combat.igniteStacks)

    local shieldedState, shieldedField = fresh()
    local shieldedShooter = make_session("shooter", 0, 0, 0)
    local shieldedTarget = make_session("target", 0, 10, 180, { shieldUntil = 10 })
    local shieldedSessions = { shieldedShooter, shieldedTarget }
    step(shieldedState, shieldedSessions, shieldedField, 0)
    fire_one(shieldedState, shieldedField, shieldedShooter, 5, shieldedTarget.shipPosition, 0)
    local shieldedFrame = step(shieldedState, shieldedSessions, shieldedField, 1)
    assert.are.equal(1, #shieldedFrame.impacts)
    assert.are.equal(500, shieldedTarget.combat.hp)
    assert.is_nil(shieldedTarget.combat.igniteStacks)
    assert.are.equal(0, #shieldedState.effects.byAccount.target.ignite)
    add_zero_time_shot(shieldedState, shieldedField, shieldedShooter, 5, shieldedTarget, 10)
    step(shieldedState, shieldedSessions, shieldedField, 10)
    assert.are.equal(420, shieldedTarget.combat.hp)
    assert.are.equal(1, shieldedTarget.combat.igniteStacks)
    assert.are.equal(1, #shieldedState.effects.byAccount.target.ignite)
  end)

  it("满层点燃与新命中同刻仅结算直伤，第 10 跳先腾槽且链弹到期同刻可被新命中补层", function()
    local state, field = fresh()
    local shooter = make_session("shooter", 0, 0, 0)
    local target = make_session("target", 0, 10, 180, { level = 6 })
    local sessions = { shooter, target }
    step(state, sessions, field, 0)
    local bucket = seed_damage_effects(state, target, 0, 3, 10, 5)
    assert.are.equal(1000, target.combat.hp)
    assert.are.same({ 3, 10 }, { target.combat.chainStacks, target.combat.igniteStacks })
    add_zero_time_shot(state, field, shooter, 5, target, 1)
    local fullFrame = step(state, sessions, field, 1)
    assert.are.equal(10, #fullFrame.ticks)
    assert.are.equal(870, target.combat.hp)
    assert.are.equal(10, target.combat.igniteStacks)
    assert.are.equal(10, #bucket.ignite)
    for index = 1, 10 do
      assert.are.equal(2, bucket.ignite[index].nextTickAt)
      assert.are.equal("seeded-salvo-" .. index, bucket.ignite[index].salvoId)
    end

    local chainShot = add_zero_time_shot(state, field, shooter, 3, target, 10)
    local fireShot = add_zero_time_shot(state, field, shooter, 5, target, 10)
    local turnover = step(state, sessions, field, 10)
    assert.are.equal(90, #turnover.ticks)
    assert.are.equal(310, target.combat.hp)
    assert.are.equal(1, target.combat.chainStacks)
    assert.are.equal(1, target.combat.igniteStacks)
    assert.are.equal(1, #bucket.chain)
    assert.are.equal(1, #bucket.ignite)
    assert.are.equal(chainShot.salvo.id, bucket.chain[1].salvoId)
    assert.are.equal(fireShot.salvo.id, bucket.ignite[1].salvoId)
    assert.are.equal(10, bucket.ignite[1].appliedAt)
    assert.is_near(0.8, battle.speed_multiplier(state, target, 10), 1e-12)
  end)

  it("同刻先损管清除与回血，再到新命中；恢复持续期间允许新层并继续跳血", function()
    local state, field = fresh()
    local shooter = make_session("shooter", 0, 0, 0)
    local target = make_session("target", 0, 10, 180, { skills = { 10 } })
    local sessions = { shooter, target }
    step(state, sessions, field, 0)
    fire_one(state, field, shooter, 3, target.shipPosition, 0)
    fire_one(state, field, shooter, 5, target.shipPosition, 0)
    local initial = step(state, sessions, field, 1)
    local hitTime = initial.impacts[1].time
    assert.are.same({ 1, 1 }, { target.combat.chainStacks, target.combat.igniteStacks })
    target.combat.hp = 100
    local sameTime = hitTime + 1
    local newShot = add_zero_time_shot(state, field, shooter, 5, target, sameTime)
    local frame = step(state, sessions, field, sameTime, {
      { accountKey = "target", operationId = "repair-1" },
    })
    local result = frame.repairs.target["repair-1"]
    assert.is_true(result.accepted)
    assert.are.equal(sameTime + 60, result.cooldownUntil)
    assert.are.equal(sameTime + 9, result.repairUntil)
    assert.are.equal(1, result.clearedChainStacks)
    assert.are.equal(1, result.clearedIgniteStacks)
    assert.are.equal(30, target.combat.hp)
    assert.are.same({ 0, 1 }, { target.combat.chainStacks, target.combat.igniteStacks })
    assert.is_nil(target.combat.speedMultiplier)
    assert.are.equal(0, #frame.ticks)
    local bucket = state.effects.byAccount.target
    assert.are.equal(1, #bucket.ignite)
    assert.are.equal(newShot.salvo.id, bucket.ignite[1].salvoId)
    assert.are.equal(sameTime, bucket.ignite[1].appliedAt)
    assert.is_not_nil(bucket.repair)
    local changed
    for _, session in ipairs(frame.changes) do
      if session == target then changed = session end
    end
    assert.is_not_nil(changed)

    local oneSecond = step(state, sessions, field, sameTime + 1)
    assert.are.equal(1, #oneSecond.ticks)
    assert.are.equal(35, target.combat.hp)
    step(state, sessions, field, sameTime + 9)
    assert.are.equal(75, target.combat.hp)
    assert.is_nil(state.effects.byAccount.target.repair)
    local lastTick = step(state, sessions, field, sameTime + 10)
    assert.are.equal(1, #lastTick.ticks)
    assert.are.equal(70, target.combat.hp)
    assert.are.equal(0, target.combat.igniteStacks)
  end)

  it("损管无技能、封印与冷却均拒绝且不扣血回血", function()
    local state, field = fresh()
    local noSkill = make_session("noSkill", 0, 0, 0, { hp = 300 })
    step(state, { noSkill }, field, 0)
    local first = step(state, { noSkill }, field, 1, {
      { accountKey = "noSkill", operationId = "op-1" },
    })
    assert.are.equal("repair_locked", first.repairs.noSkill["op-1"].reason)
    assert.are.equal(300, noSkill.combat.hp)

    local sealed = make_session("sealed", 0, 0, 0, {
      hp = 300,
      skills = { 10 },
      sealedUntil = 5,
      cooldowns = { repair = 20 },
    })
    local sealedFrame = step(state, { sealed }, field, 2, {
      { accountKey = "sealed", operationId = "op-2" },
    })
    assert.are.equal("sealed", sealedFrame.repairs.sealed["op-2"].reason)
    sealed.combat.sealedUntil = 1
    local cooldownFrame = step(state, { sealed }, field, 2, {
      { accountKey = "sealed", operationId = "op-3" },
    })
    assert.are.equal("cooldown", cooldownFrame.repairs.sealed["op-3"].reason)
    assert.are.equal(20, cooldownFrame.repairs.sealed["op-3"].cooldownUntil)
    assert.are.equal(300, sealed.combat.hp)
  end)

  it("ship_action 可直接损管，清除伤害效果并写入修复截止与冷却", function()
    local state, field = fresh()
    local target = make_session("target", 0, 0, 0, { hp = 300, skills = { 10 } })
    step(state, { target }, field, 0)
    seed_damage_effects(state, target, 0, 2, 2, 5)
    local result = battle.ship_action(state, target, { action = "repair" }, 1)
    assert.is_true(result.accepted)
    assert.are.equal(61, result.cooldownUntil)
    assert.are.equal(10, result.repairUntil)
    assert.are.equal(310, result.hp)
    assert.are.equal(2, result.clearedChainStacks)
    assert.are.equal(2, result.clearedIgniteStacks)
    assert.are.same({ 0, 0 }, { target.combat.chainStacks, target.combat.igniteStacks })
    assert.are.equal(10, target.combat.repairUntil)
    assert.are.equal(61, target.combat.cooldowns.repair)
  end)

  it("船心压线入港同刻先清链弹与点燃，到点跳伤不再结算", function()
    local state, field = fresh()
    local target = make_session("target", 150, 0, 0, { hp = 300 })
    step(state, { target }, field, 0)
    seed_damage_effects(state, target, 0, 1, 1, 25)
    set_pose(target, 160.5, 0, 0)
    local frame = step(state, { target }, field, 1)
    assert.are.equal(300, target.combat.hp)
    assert.are.equal(0, #frame.ticks)
    assert.are.same({ 0, 0 }, { target.combat.chainStacks, target.combat.igniteStacks })
    assert.is_nil(target.combat.speedMultiplier)
    local changed
    for _, session in ipairs(frame.changes) do
      if session == target then changed = session end
    end
    assert.is_not_nil(changed)
  end)

  it("撞击以船头左右六十度为界，单边命中仍结算对外与自损", function()
    local inside = ram_case(
      60,
      { skills = { 1 }, level = 6 },
      { level = 6 },
      { x = 0, z = 0, headingDeg = 0 },
      { x = 5 * math.sin(math.rad(60)), z = 5 * math.cos(math.rad(60)), headingDeg = 180 }
    )
    assert.are.equal(1, #inside.rams)
    local contact = assert(inside.rams[1].position)
    assert.is_near(5 * math.sin(math.rad(60)) * 0.5, contact.x, 1e-6)
    assert.is_near(5 * math.cos(math.rad(60)) * 0.5, contact.z, 1e-6)
    assert.are.same({ 400, 300 }, {
      inside.rams[1].outgoing[1].damage, inside.rams[1].outgoing[1].selfDamage,
    })
    assert.are.equal(600, inside.second.combat.hp)
    assert.are.equal(700, inside.first.combat.hp)
    assert.is_near(1.6, inside.first.combat.stunnedUntil, 1e-9)
    assert.is_near(1.6, inside.second.combat.stunnedUntil, 1e-9)
    assert.is_near(3, inside.first.combat.cooldowns.ram, 1e-9)
    assert.is_nil(inside.second.combat.cooldowns.ram)

    local outside = ram_case(
      60.1,
      { skills = { 1 }, level = 6 },
      { level = 6 },
      { x = 0, z = 0, headingDeg = 0 },
      { x = 5 * math.sin(math.rad(60.1)), z = 5 * math.cos(math.rad(60.1)), headingDeg = 180 }
    )
    assert.are.equal(0, #outside.rams)
    assert.are.equal(1000, outside.first.combat.hp)
    assert.are.equal(1000, outside.second.combat.hp)
    assert.is_nil(outside.first.combat.stunnedUntil)
    assert.is_nil(outside.first.combat.cooldowns.ram)
  end)

  it("SE 推开两船后船心相距 5.000000657 米算接触，一毫米外不触发", function()
    local state, field = fresh()
    local first = make_session("a", 164.488357543945, 68.153792785645, 359.98876470, {
      level = 2, skills = { 10, 1 }, hp = 490,
    })
    local second = make_session("b", 164.485794067383, 73.154792785645, 179.98876470, { hp = 300 })
    local sessions = { first, second }
    assert.are.equal(0, #step(state, sessions, field, 0).rams)

    set_pose(first, 164.488357543945, 68.154792785645, 359.98876470)
    local hit = step(state, sessions, field, 1)
    assert.are.equal(1, #hit.rams)
    assert.are.equal(1, hit.rams[1].time)
    assert.are.equal(310, first.combat.hp)
    assert.are.equal(60, second.combat.hp)
    assert.are.equal(0, #step(state, sessions, field, 4).rams)
  end)

  it("双方技能齐备时先同时扣对外伤害再扣自损，约零点六秒停顿和两秒冷却", function()
    local result = ram_case(
      0,
      { skills = { 1 }, level = 6 },
      { skills = { 1 }, level = 6 },
      { x = 0, z = 1, headingDeg = 0 },
      { x = 0, z = 5, headingDeg = 180 }
    )
    assert.are.equal(1, #result.rams)
    assert.are.equal(2, #result.rams[1].outgoing)
    assert.is_near(0.5, result.rams[1].time, 1e-9)
    assert.are.equal(300, result.first.combat.hp)
    assert.are.equal(300, result.second.combat.hp)
    assert.is_near(1.1, result.first.combat.stunnedUntil, 1e-9)
    assert.is_near(1.1, result.second.combat.stunnedUntil, 1e-9)
    assert.is_near(2.5, result.first.combat.cooldowns.ram, 1e-9)
    assert.is_near(2.5, result.second.combat.cooldowns.ram, 1e-9)
    assert.is_true(battle.is_stunned(result.first, 1.09))
    assert.is_false(battle.is_stunned(result.first, 1.1))
  end)

  it("连续贴合跨过冷却不重复撞击，分离后再次接触才可重撞且同帧连撞截止", function()
    local state, field = fresh()
    local first = make_session("a", 0, 0, 0, { skills = { 1 }, level = 6 })
    local second = make_session("b", 0, 6, 180, { skills = { 1 }, level = 6 })
    local sessions = { first, second }
    step(state, sessions, field, 0)
    set_pose(first, 0, 1, 0)
    set_pose(second, 0, 5, 180)
    local firstHit = step(state, sessions, field, 1)
    assert.are.equal(1, #firstHit.rams)
    assert.are.equal(300, first.combat.hp)
    local held = step(state, sessions, field, 4)
    assert.are.equal(0, #held.rams)
    assert.are.equal(300, first.combat.hp)
    set_pose(first, 0, 0, 0)
    set_pose(second, 0, 8, 180)
    step(state, sessions, field, 5)
    set_pose(first, 0, 0, 0)
    set_pose(second, 0, 4.8, 180)
    local secondHit = step(state, sessions, field, 6)
    assert.are.equal(1, #secondHit.rams)
    assert.are.equal(0, first.combat.hp)
    assert.are.equal(0, second.combat.hp)
    assert.are.equal(2, #secondHit.sunk)

    local multiState, multiField = fresh()
    local center = make_session("center", 0, 0, 0, { skills = { 1 }, level = 6 })
    local north = make_session("north", 0, 6, 180, { skills = { 1 }, level = 6 })
    local east = make_session("east", 6, 0, 270, { skills = { 1 }, level = 6 })
    local multiSessions = { center, north, east }
    step(multiState, multiSessions, multiField, 0)
    set_pose(center, 0, 0, 0)
    set_pose(north, 0, 5, 180)
    set_pose(east, 5, 0, 270)
    local cutoff = step(multiState, multiSessions, multiField, 1)
    assert.are.equal(1, #cutoff.rams)
    assert.are.equal(300, center.combat.hp)
    assert.are.equal(300, north.combat.hp)
    assert.are.equal(1000, east.combat.hp)
  end)

  it("自损致死无击沉奖励，对手致命伤归对手；爆破撞角按最大生命向下取整", function()
    local selfState, selfField = fresh()
    local selfVictim = make_session("a", 0, 0, 0, { skills = { 1 }, hp = 100 })
    local bystander = make_session("b", 0, 6, 180, { hp = 500 })
    local selfSessions = { selfVictim, bystander }
    step(selfState, selfSessions, selfField, 0)
    set_pose(selfVictim, 0, 1, 0)
    set_pose(bystander, 0, 5, 180)
    local selfFrame = step(selfState, selfSessions, selfField, 1)
    assert.are.equal(0, selfVictim.combat.hp)
    assert.are.equal(300, bystander.combat.hp)
    assert.are.equal(1, #selfFrame.sunk)
    assert.are.equal(selfVictim, selfFrame.sunk[1].victim)
    assert.is_nil(selfFrame.sunk[1].attacker)
    assert.is_true(selfFrame.sunk[1].selfInflicted)
    assert.are.equal("ram_self", selfFrame.sunk[1].cause)

    local opponentFrame = ram_case(
      0,
      { skills = { 1 }, hp = 100 },
      { skills = { 1 }, hp = 500 },
      { x = 0, z = 1, headingDeg = 0 },
      { x = 0, z = 5, headingDeg = 180 }
    )
    assert.are.equal(0, opponentFrame.first.combat.hp)
    assert.are.equal(150, opponentFrame.second.combat.hp)
    assert.are.equal(1, #opponentFrame.sunk)
    assert.are.equal(opponentFrame.first, opponentFrame.sunk[1].victim)
    assert.are.equal("b", opponentFrame.sunk[1].attacker)
    assert.are.equal("entry-b", opponentFrame.sunk[1].attackerEntryId)
    assert.are.equal("ram", opponentFrame.sunk[1].cause)
    assert.is_nil(opponentFrame.sunk[1].selfInflicted)

    local skills = { 1, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32 }
    local armored = ram_case(
      0,
      {
        skills = skills,
        level = 32,
        equipment = { owned = { 6, 13, 14, 20, 28 } },
        skinKey = "skin_09",
        hp = 6450,
        maxHp = 6450,
      },
      { hp = 5000, maxHp = 5000 },
      { x = 0, z = 1, headingDeg = 0 },
      { x = 0, z = 5, headingDeg = 180 }
    )
    assert.are.same({ 5160, 645 }, {
      armored.rams[1].outgoing[1].damage, armored.rams[1].outgoing[1].selfDamage,
    })
    assert.are.equal(0, armored.second.combat.hp)
    assert.are.equal(5805, armored.first.combat.hp)
    assert.are.equal(1, #armored.sunk)
    assert.are.equal("a", armored.sunk[1].attacker)
    assert.are.equal("ram", armored.sunk[1].cause)
  end)

  it("护盾免疫敌方撞击，持盾方可对外撞击且免自损", function()
    local shieldedTarget = ram_case(
      0,
      { skills = { 1 }, level = 6 },
      { level = 6, shieldUntil = 10 },
      { x = 0, z = 1, headingDeg = 0 },
      { x = 0, z = 5, headingDeg = 180 }
    )
    assert.are.equal(0, #shieldedTarget.rams)
    assert.are.equal(1000, shieldedTarget.first.combat.hp)
    assert.are.equal(1000, shieldedTarget.second.combat.hp)

    local shieldedAttacker = ram_case(
      0,
      { skills = { 1 }, level = 6, shieldUntil = 10 },
      { level = 6 },
      { x = 0, z = 1, headingDeg = 0 },
      { x = 0, z = 5, headingDeg = 180 }
    )
    assert.are.equal(1, #shieldedAttacker.rams)
    assert.are.equal(1000, shieldedAttacker.first.combat.hp)
    assert.are.equal(600, shieldedAttacker.second.combat.hp)
  end)
end)
