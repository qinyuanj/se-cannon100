local area = require("server.rules.area_sync")
local battle = require("server.rules.battle")
local continuous_effects = require("server.rules.continuous_effects")
local pickups = require("server.rules.pickups")
local pickup_sea = require("server.rules.pickup_sea")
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
  local stats = ship_stats.resolve({
    growth = growth,
    equipment = copy(options.equipment),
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
      equipment = copy(options.equipment),
      skin = stats.skinKey,
      hullTier = stats.hullTier,
      shieldUntil = options.shieldUntil,
      sprintUntil = options.sprintUntil,
      sealedUntil = options.sealedUntil,
      death = copy(options.death),
    },
    shipPosition = { x = x, y = 0, z = z },
    shipHeadingDeg = headingDeg or 0,
  }
end

local function fresh(options)
  options = options or {}
  local settings = {
    scene = options.scene or scene,
    sweep = options.sweep or function() end,
  }
  if options.pickups ~= false then
    settings.pickups = options.pickups or {
      idPrefix = options.idPrefix or "probe:1",
      random = options.random or function(low) return low end,
    }
  end
  return battle.new(settings), area.new(1000)
end

local function step(state, sessions, field, now, repairs)
  local frame = battle.advance(state, sessions, field, now, repairs)
  for _, impact in ipairs(frame.impacts) do
    area.finish_shot(field, impact.shot.salvo.id, impact.index, impact)
    if impact.kind == "chest" and field.objects[impact.target.id] == impact.target then
      area.remove(field, impact.target.id)
    end
  end
  return frame
end

local function set_pose(session, x, z, headingDeg)
  session.shipPosition = { x = x, y = 0, z = z }
  if headingDeg ~= nil then session.shipHeadingDeg = headingDeg end
end

local function fire_cannon(state, field, shooter, target, now, ammoId)
  shooter.combat.ammoId = ammoId or 2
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

local function add_shot(state, field, shooter, origin, target, firedAt, duration, options)
  options = options or {}
  state.sequence = state.sequence + 1
  local id = shooter.runId .. ":manual:" .. state.sequence
  local ammo = options.ammo or "solid"
  local radius = options.radius or (ammo == "grape" and 3 or ammo == "solid" and 1 or 1.5)
  local salvo = {
    kind = "salvo",
    id = id,
    voyageId = shooter.voyageId,
    firedAt = firedAt,
    weapon = options.weapon or "cannon",
    ammo = ammo,
    side = "right",
    shipPosition = copy(shooter.shipPosition),
    shipHeadingDeg = shooter.shipHeadingDeg or 0,
    hullTier = shooter.combat.hullTier or 1,
    scale = 1,
    origin = copy(origin),
    target = copy(target),
    duration = duration or 0,
    inFlight = { 1 },
    radius = radius,
  }
  local shot = {
    accountKey = shooter.accountKey,
    entryId = shooter.entryId,
    weapon = salvo.weapon,
    weaponId = 14,
    pounds = 6,
    ammo = salvo.ammo,
    ammoId = options.ammoId or 2,
    count = 1,
    range = 25,
    speed = options.speed or 20,
    arcHeight = 0,
    damage = options.damage or 40,
    radius = radius,
    cooldown = 6,
    firedAt = firedAt,
    readyAt = firedAt + 6,
    hullTier = salvo.hullTier,
    skinKey = shooter.combat.skinKey,
    requestedDistance = duration and duration > 0 and (options.speed or 20) * duration or 0,
    salvo = salvo,
    sequence = state.sequence,
  }
  assert.is_true(area.publish(field, salvo, shot))
  return shot
end

local function zero_shot(state, field, shooter, position, firedAt, options)
  return add_shot(state, field, shooter, position, position, firedAt, 0, options)
end

local function only_bottle(state)
  local id, record = next(state.pickups.bottles)
  assert.is_not_nil(id)
  return record
end

local function move_bottle(record, x, z)
  record.object.position = { x = x, y = scene.sea.y, z = z }
end

local function has_session(list, target)
  for _, session in ipairs(list) do
    if session == target then return true end
  end
  return false
end

local function count_kind(objects, kind, item)
  local count = 0
  for _, object in pairs(objects) do
    if object.kind == kind and (not item or object.item == item) then count = count + 1 end
  end
  return count
end

describe("M1 拾取战斗层：宝箱直击、并发与刷新", function()
  it("真实火炮直击宝箱得第 2 行，溅射、鱼雷与树干遮挡均无效", function()
    local state, field = fresh()
    local shooter = make_session("alpha", 127, 150, 90)
    step(state, { shooter }, field, 0)
    pickups.set_roll(state.pickups, "chest", 1)
    fire_cannon(state, field, shooter, scene.island.chest, 0)
    local frame = step(state, { shooter }, field, 3)
    assert.are.equal(1, #frame.pickups)
    local event = frame.pickups[1]
    assert.are.equal(shooter, event.session)
    assert.are.same({ row = 2, beri = 300 }, event.reward)
    assert.are.equal("probe:1:chest:1:1", event.object.id)
    assert.are.equal("chest", event.object.item)
    assert.are.equal(1, event.object.batch)
    assert.are.same(scene.island.chest, event.object.position)
    assert.is_true(math.type(event.eventOrder) == "integer")
    assert.are.equal(event.eventOrder, #frame.events)
    assert.are.equal("chest", frame.impacts[1].kind)
    assert.are.equal("chest", frame.impacts[1].surface)
    assert.is_nil(field.objects[event.object.id])
    assert.is_false(state.pickups.sites[1].active)

    local splashState, splashField = fresh()
    local splashShooter = make_session("alpha", 127, 150, 90)
    step(splashState, { splashShooter }, splashField, 0)
    pickups.set_roll(splashState.pickups, "chest", 1)
    fire_cannon(splashState, splashField, splashShooter, { x = 150, y = 0, z = 154 }, 0)
    local splashFrame = step(splashState, { splashShooter }, splashField, 3)
    assert.are.equal(0, #splashFrame.pickups)
    assert.are.equal("range", splashFrame.impacts[1].kind)
    assert.are.equal("water", splashFrame.impacts[1].surface)
    assert.is_true(splashState.pickups.sites[1].active)
    assert.is_not_nil(splashField.objects["probe:1:chest:1:1"])

    local treeState, treeField = fresh({
      sweep = function() return 0.2, "tree" end,
    })
    local treeShooter = make_session("alpha", 127, 150, 90)
    step(treeState, { treeShooter }, treeField, 0)
    pickups.set_roll(treeState.pickups, "chest", 1)
    fire_cannon(treeState, treeField, treeShooter, scene.island.chest, 0)
    local treeFrame = step(treeState, { treeShooter }, treeField, 3)
    assert.are.equal(0, #treeFrame.pickups)
    assert.are.equal("terrain", treeFrame.impacts[1].kind)
    assert.are.equal("terrain", treeFrame.impacts[1].surface)
    assert.is_true(treeState.pickups.sites[1].active)

    local torpedoState, torpedoField = fresh()
    local torpedoShooter = make_session("alpha", 127, 150, 90)
    step(torpedoState, { torpedoShooter }, torpedoField, 0)
    pickups.set_roll(torpedoState.pickups, "chest", 1)
    local launch = battle.fire(torpedoState, torpedoShooter, {
      weapon = "torpedo",
      aimMode = "drag",
      direction = { x = 1, z = 0 },
      rangeFraction = 1,
    }, 0)
    assert.is_true(launch.accepted, launch.reason)
    launch.shot.salvo.inFlight = { 1 }
    assert.is_true(area.publish(torpedoField, launch.salvo, launch.shot))
    local torpedoFrame = step(torpedoState, { torpedoShooter }, torpedoField, 5)
    assert.are.equal(0, #torpedoFrame.pickups)
    assert.is_true(torpedoState.pickups.sites[1].active)
  end)

  it("宝箱只奖最早有效直击；后发穿透已消失宝箱并命中舰船", function()
    for _, order in ipairs({ { "alpha", "beta" }, { "beta", "alpha" } }) do
      local state, field = fresh()
      local first = make_session(order[1], 100, 100, 0)
      local second = make_session(order[2], 100, 110, 0)
      local target = make_session("target", 165, 150, 90)
      local sessions = { first, second, target }
      step(state, sessions, field, 0)
      pickups.set_roll(state.pickups, "chest", 45)

      zero_shot(state, field, first, scene.island.chest, 0.02)
      add_shot(
        state,
        field,
        second,
        { x = 149, y = 0, z = 150 },
        { x = 165, y = 0, z = 150 },
        0,
        1.2,
        { damage = 80, speed = 20 }
      )
      local frame = step(state, sessions, field, 2)
      assert.are.equal(1, #frame.pickups, order[1])
      assert.are.equal(first, frame.pickups[1].session, order[1])
      assert.are.same({ row = 4, beri = 700 }, frame.pickups[1].reward)
      assert.are.equal(1, frame.pickups[1].object.batch)
      assert.are.equal(420, target.combat.hp)
      local passed
      for _, impact in ipairs(frame.impacts) do
        if impact.kind == "ship" and impact.target.session == target
          and impact.shot.accountKey == second.accountKey then
          passed = impact
        end
      end
      assert.is_not_nil(passed)

      local replay = step(state, sessions, field, 2)
      assert.are.equal(0, #replay.pickups)
      assert.are.equal(420, target.combat.hp)
    end
  end)

  it("完全同刻按刷新批次轮换，180 秒前不刷新、到点新批次可再开", function()
    local state, field = fresh()
    local alpha = make_session("alpha", 0, 0, 0)
    local beta = make_session("beta", 10, 0, 0)
    local sessions = { alpha, beta }
    step(state, sessions, field, 0)
    pickups.set_roll(state.pickups, "chest", 55)

    zero_shot(state, field, alpha, scene.island.chest, 0.5)
    zero_shot(state, field, beta, scene.island.chest, 0.5)
    local firstFrame = step(state, sessions, field, 1)
    assert.are.equal(1, #firstFrame.pickups)
    assert.are.equal(alpha, firstFrame.pickups[1].session)
    assert.are.same({ row = 5, beri = 1000 }, firstFrame.pickups[1].reward)
    assert.are.equal(0.5, firstFrame.pickups[1].time)
    assert.is_nil(field.objects["probe:1:chest:1:1"])

    local before = step(state, sessions, field, 180.499)
    assert.are.equal(0, #before.pickups)
    assert.are.equal(180.5, state.pickups.sites[1].respawnAt)
    assert.is_false(state.pickups.sites[1].active)
    assert.are.equal(0, #before.chests)

    local respawn = step(state, sessions, field, 180.5)
    assert.are.equal(1, #respawn.chests)
    assert.are.equal("probe:1:chest:1:2", respawn.chests[1].id)
    assert.are.equal(2, respawn.chests[1].batch)
    assert.are.same(respawn.chests[1], field.objects[respawn.chests[1].id])
    pickups.set_roll(state.pickups, "chest", 20)

    zero_shot(state, field, alpha, scene.island.chest, 181)
    zero_shot(state, field, beta, scene.island.chest, 181)
    local secondFrame = step(state, sessions, field, 182)
    assert.are.equal(1, #secondFrame.pickups)
    assert.are.equal(beta, secondFrame.pickups[1].session)
    assert.are.same({ row = 2, beri = 300 }, secondFrame.pickups[1].reward)
    assert.are.equal(2, secondFrame.pickups[1].object.batch)
  end)

  it("同刻另一发命中舰船不会被宝箱裁决吞掉", function()
    local state, field = fresh()
    local chestShooter = make_session("alpha", 100, 100, 0)
    local shipShooter = make_session("beta", 100, 110, 0)
    local victim = make_session("victim", 0, 0, 0)
    local sessions = { chestShooter, shipShooter, victim }
    step(state, sessions, field, 0)
    pickups.set_roll(state.pickups, "chest", 1)
    zero_shot(state, field, chestShooter, scene.island.chest, 0.5, { damage = 40 })
    zero_shot(state, field, shipShooter, victim.shipPosition, 0.5, { damage = 40 })
    local frame = step(state, sessions, field, 1)
    assert.are.equal(1, #frame.pickups)
    assert.are.equal(chestShooter, frame.pickups[1].session)
    assert.are.equal(460, victim.combat.hp)
    local shipHit
    for _, impact in ipairs(frame.impacts) do
      if impact.kind == "ship" and impact.target.session == victim then shipHit = impact end
    end
    assert.is_not_nil(shipHit)
  end)

  it("攻方离场或换船后不授奖，阵亡在途弹可延后开箱且 eventOrder 同源", function()
    local state, field = fresh()
    local shooter = make_session("alpha", 127, 150, 90)
    local other = make_session("beta", 100, 0, 0)
    step(state, { shooter, other }, field, 0)
    pickups.set_roll(state.pickups, "chest", 1)
    fire_cannon(state, field, shooter, scene.island.chest, 0)

    local returned = make_session("alpha", 100, 0, 0)
    returned.entryId, returned.voyageId = "entry-new", "voyage-new"
    local left = step(state, { returned, other }, field, 3)
    assert.are.equal(0, #left.pickups)
    assert.is_true(state.pickups.sites[1].active)
    assert.is_not_nil(field.objects["probe:1:chest:1:1"])
    assert.are.equal("range", left.impacts[1].kind)

    local deadState, deadField = fresh()
    local attacker = make_session("alpha", 127, 150, 90)
    local killer = make_session("beta", 100, 0, 0)
    local deadSessions = { attacker, killer }
    step(deadState, deadSessions, deadField, 0)
    pickups.set_roll(deadState.pickups, "chest", 1)
    fire_cannon(deadState, deadField, attacker, scene.island.chest, 0)
    zero_shot(deadState, deadField, killer, attacker.shipPosition, 0.2, { damage = 600 })
    local frame = step(deadState, deadSessions, deadField, 2)
    assert.are.equal(1, #frame.sunk)
    assert.are.equal(attacker, frame.sunk[1].victim)
    assert.are.equal("beta", frame.sunk[1].attacker)
    assert.are.equal(killer.voyageId, frame.sunk[1].attackerVoyageId)
    assert.are.equal(1, #frame.pickups)
    assert.are.equal(attacker, frame.pickups[1].session)
    assert.are.same({ row = 2, beri = 300 }, frame.pickups[1].reward)
    assert.is_true(math.type(frame.sunk[1].eventOrder) == "integer")
    assert.is_true(math.type(frame.pickups[1].eventOrder) == "integer")
    assert.is_true(frame.sunk[1].eventOrder < frame.pickups[1].eventOrder)
    assert.are.equal(#frame.events, frame.pickups[1].eventOrder)
  end)

  it("无 pickups 配置时保留原宝箱命中路径且不自动生成", function()
    local state, field = fresh({ pickups = false })
    local legacy = {
      kind = "pickup",
      id = "legacy:chest",
      item = "chest",
      batch = 1,
      position = copy(scene.island.chest),
    }
    assert.is_true(area.publish(field, legacy))
    local shooter = make_session("alpha", 0, 0, 0)
    local start = battle.advance(state, { shooter }, field, 0)
    assert.are.equal(1, #start.chests)
    assert.are.equal("legacy:chest", start.chests[1].id)
    zero_shot(state, field, shooter, scene.island.chest, 0.5)
    local frame = battle.advance(state, { shooter }, field, 1)
    assert.is_nil(state.pickups)
    assert.are.equal(0, #frame.pickups)
    assert.are.equal(1, #frame.impacts)
    assert.are.equal("chest", frame.impacts[1].kind)
    assert.are.equal("legacy:chest", frame.impacts[1].target.id)
    assert.are.equal(1, #frame.chests)
  end)
end)

describe("M1 拾取战斗层：瓶子生命周期、扫掠与六种效果", function()
  it("漂流瓶每 5 秒刷新到 50 只暂停，拾取后 5 秒补回一只", function()
    local state, field = fresh()
    step(state, {}, field, 0)
    local last
    for second = 5, 250, 5 do
      step(state, {}, field, second)
      assert.are.equal((second // 5), state.pickups.bottleCount)
      assert.are.equal(second <= 245 and second + 5 or nil, state.pickups.nextBottleAt)
      last = only_bottle(state)
      assert.is_true(pickup_sea.valid_bottle_position(
        state.pickups.obstacles, last.object.position, pickups.BOTTLE_RADIUS
      ))
    end
    assert.are.equal(50, count_kind(field.objects, "pickup", "bottle"))
    local paused = step(state, {}, field, 255)
    assert.are.equal(0, #paused.events)
    assert.are.equal(50, state.pickups.bottleCount)

    local chosen
    for _, record in pairs(state.pickups.bottles) do
      if not chosen or record.object.id < chosen.object.id then chosen = record end
    end
    move_bottle(chosen, 0, 0)
    local ship = make_session("alpha", 0, 0, 0)
    pickups.set_roll(state.pickups, "bottle", 1)
    local picked = step(state, { ship }, field, 256)
    assert.are.equal(1, #picked.pickups)
    assert.are.equal(chosen.object.id, picked.pickups[1].object.id)
    assert.are.same({ row = 11, beri = 50 }, picked.pickups[1].reward)
    assert.are.equal(49, state.pickups.bottleCount)
    assert.is_nil(field.objects[chosen.object.id])
    assert.is_near(255, picked.pickups[1].time, 1e-9)
    assert.is_near(260, state.pickups.nextBottleAt, 1e-9)

    local waiting = step(state, {}, field, 259.999)
    assert.are.equal(0, #waiting.events)
    assert.are.equal(49, state.pickups.bottleCount)
    step(state, {}, field, 260)
    assert.are.equal(50, state.pickups.bottleCount)
    assert.is_nil(state.pickups.nextBottleAt)
    assert.are.equal(50, count_kind(field.objects, "pickup", "bottle"))
  end)

  it("船体扫掠在到达船心前触瓶，同刻轮换只发一份奖励", function()
    local state, field = fresh()
    local alpha = make_session("alpha", -100, 0, 90)
    local beta = make_session("beta", -100, 0, 90)
    local sessions = { alpha, beta }
    step(state, sessions, field, 0)
    step(state, sessions, field, 5)
    local first = only_bottle(state)
    move_bottle(first, 0, 0)
    pickups.set_roll(state.pickups, "bottle", 20)
    set_pose(alpha, 0, 0, 90)
    set_pose(beta, 0, 0, 90)
    local frame = step(state, sessions, field, 6)
    assert.are.equal(1, #frame.pickups)
    assert.are.equal(alpha, frame.pickups[1].session)
    assert.are.same({ row = 11, beri = 50 }, frame.pickups[1].reward)
    assert.is_true(frame.pickups[1].time < 6 - 1e-4)
    assert.is_true(frame.pickups[1].time > frame.start)
    assert.is_nil(field.objects[first.object.id])
    assert.are.equal(0, state.pickups.bottleCount)

    step(state, sessions, field, 10)
    local second
    for _, record in pairs(state.pickups.bottles) do
      if record.object.id ~= first.object.id then second = record end
    end
    assert.is_not_nil(second)
    move_bottle(second, 10, 0)
    pickups.set_roll(state.pickups, "bottle", 25)
    set_pose(alpha, 10, 0, 90)
    set_pose(beta, 10, 0, 90)
    local nextFrame = step(state, sessions, field, 11)
    assert.are.equal(1, #nextFrame.pickups)
    assert.are.equal(beta, nextFrame.pickups[1].session)
    assert.are.equal(2, nextFrame.pickups[1].object.batch)
    assert.are.same({ row = 11, beri = 50 }, nextFrame.pickups[1].reward)
  end)

  it("无敌盾与复活盾独立计时，shieldUntil 取最晚且公开变化进 frame.changes", function()
    local state, field = fresh()
    local ship = make_session("alpha", 0, 0, 0, { shieldUntil = 10 })
    step(state, { ship }, field, 0)
    step(state, { ship }, field, 5)
    move_bottle(only_bottle(state), 0, 0)
    pickups.set_roll(state.pickups, "bottle", 41)
    local picked = step(state, { ship }, field, 6)
    assert.are.equal(1, #picked.pickups)
    assert.are.same({ row = 13, effect = "shield", duration = 10 }, picked.pickups[1].reward)
    local bucket = state.effects.byAccount.alpha
    assert.are.equal(15, ship.combat.shieldUntil)
    assert.are.equal(10, bucket.shieldReviveUntil)
    assert.are.equal(15, bucket.shieldBottleUntil)
    assert.is_true(has_session(picked.changes, ship))
    assert.is_true(continuous_effects.is_shielded(ship.combat, 10))
    assert.is_true(continuous_effects.is_shielded(ship.combat, 14.999))
    assert.is_false(continuous_effects.is_shielded(ship.combat, 15))

    ship.combat.shieldUntil = 25
    step(state, { ship }, field, 7)
    assert.are.equal(25, ship.combat.shieldUntil)
    assert.are.equal(25, bucket.shieldReviveUntil)
    assert.are.equal(15, bucket.shieldBottleUntil)

    step(state, { ship }, field, 10)
    move_bottle(only_bottle(state), 0, 0)
    pickups.set_roll(state.pickups, "bottle", 50)
    local refreshed = step(state, { ship }, field, 11)
    assert.are.equal(1, #refreshed.pickups)
    assert.are.equal(25, ship.combat.shieldUntil)
    assert.are.equal(25, bucket.shieldReviveUntil)
    assert.are.equal(20, bucket.shieldBottleUntil)
    assert.is_false(has_session(refreshed.changes, ship))
  end)

  it("加速符与冲刺各加 100% 只取一次，跨过期时刻按有效区间积分", function()
    local state, field = fresh()
    local ship = make_session("alpha", 0, 0, 0)
    step(state, { ship }, field, 0)
    step(state, { ship }, field, 5)
    move_bottle(only_bottle(state), 0, 0)
    pickups.set_roll(state.pickups, "bottle", 51)
    local picked = step(state, { ship }, field, 6)
    assert.are.same({ row = 14, effect = "speed_boost", duration = 10 }, picked.pickups[1].reward)
    assert.are.equal(15, ship.combat.boostUntil)
    local bucket = state.effects.byAccount.alpha
    assert.are.equal(5, bucket.boostStartedAt)
    assert.is_true(has_session(picked.changes, ship))
    assert.is_near(2, battle.speed_multiplier(state, ship, 6), 1e-12)
    assert.is_near(2, battle.speed_multiplier(state, ship, 14.999), 1e-12)
    assert.is_near(1, battle.speed_multiplier(state, ship, 15), 1e-12)

    local overlapCombat = { sprintUntil = 5, boostUntil = 8 }
    local overlapEffects = continuous_effects.new()
    overlapEffects.voyageId = ship.voyageId
    overlapEffects.boostStartedAt = 0
    assert.is_near(2, continuous_effects.speed_factor_at(overlapEffects, overlapCombat, ship, 1, 5), 1e-12)
    assert.is_near(2, continuous_effects.speed_factor_at(overlapEffects, overlapCombat, ship, 6, 5), 1e-12)
    assert.is_near(1, continuous_effects.speed_factor_at(overlapEffects, overlapCombat, ship, 8, 5), 1e-12)
    assert.is_near(17, continuous_effects.speed_integral(overlapEffects, overlapCombat, ship, 0, 9, 5), 1e-12)

    local combat = { sprintUntil = 5 }
    local effects = continuous_effects.new()
    effects.voyageId = ship.voyageId
    for index = 1, 3 do
      continuous_effects.add_chain(effects, { accountKey = "seed-" .. index }, 0)
    end
    assert.is_near(14, 10 * continuous_effects.speed_factor_at(effects, combat, ship, 1, 5), 1e-12)
    assert.is_near(14, 10 * continuous_effects.speed_factor_at(effects, combat, ship, 4.5, 5), 1e-12)
    combat.stormUntil = 10
    assert.is_near(7, 10 * continuous_effects.speed_factor_at(effects, combat, ship, 1, 5), 1e-12)
    assert.is_near(2, 10 * continuous_effects.speed_factor_at(effects, combat, ship, 5, 5), 1e-12)
    continuous_effects.clear_damage(effects)
    assert.is_near(10, 10 * continuous_effects.speed_factor_at(effects, combat, ship, 1, 5), 1e-12)
    assert.is_near(10, 10 * continuous_effects.speed_factor_at(effects, combat, ship, 10, 5), 1e-12)
    assert.is_near(2, continuous_effects.speed_integral(effects, combat, ship, 4, 7, 5), 1e-12)
  end)

  it("生命符立即回 20% 且满血封顶，已阵亡旧船不能领取", function()
    local state, field = fresh()
    local ship = make_session("alpha", 0, 0, 0, { hp = 100 })
    step(state, { ship }, field, 0)
    step(state, { ship }, field, 5)
    move_bottle(only_bottle(state), 0, 0)
    pickups.set_roll(state.pickups, "bottle", 61)
    local first = step(state, { ship }, field, 6)
    assert.are.same({ row = 15, effect = "heal", healPercent = 20 }, first.pickups[1].reward)
    assert.are.equal(200, ship.combat.hp)
    assert.is_true(has_session(first.changes, ship))

    ship.combat.hp = 490
    step(state, { ship }, field, 10)
    move_bottle(only_bottle(state), 0, 0)
    pickups.set_roll(state.pickups, "bottle", 61)
    local second = step(state, { ship }, field, 11)
    assert.are.equal(1, #second.pickups)
    assert.are.equal(500, ship.combat.hp)
    assert.is_true(has_session(second.changes, ship))

    local deadState, deadField = fresh()
    local dead = make_session("alpha", 0, 0, 0, {
      hp = 0,
      death = { id = "voyage-alpha:death", reviveAt = 100 },
    })
    step(deadState, { dead }, deadField, 0)
    step(deadState, {}, deadField, 5)
    local waiting = only_bottle(deadState)
    move_bottle(waiting, 0, 0)
    pickups.set_roll(deadState.pickups, "bottle", 61)
    local skipped = step(deadState, { dead }, deadField, 6)
    assert.are.equal(0, #skipped.pickups)
    assert.are.equal(0, dead.combat.hp)
    assert.is_true(pickups.bottle_active(deadState.pickups, waiting.object))
  end)

  it("大风暴只减速 50 米内港外无盾敌舰并播雨，入港清除减速", function()
    local state, field = fresh()
    local caster = make_session("alpha", 155, 0, 0)
    local inHarbor = make_session("beta", 170, 0, 0)
    local near = make_session("gamma", 120, 0, 0)
    local far = make_session("delta", 80, 0, 0)
    local shielded = make_session("epsilon", 152, 0, 0, { shieldUntil = 30 })
    local edge = make_session("zeta", 155, 50, 0)
    local beyond = make_session("eta", 155, 50.01, 0)
    local sessions = { caster, inHarbor, near, far, shielded, edge, beyond }
    step(state, sessions, field, 0)
    step(state, sessions, field, 5)
    move_bottle(only_bottle(state), 155, 0)
    pickups.set_roll(state.pickups, "bottle", 71)
    local frame = step(state, sessions, field, 6)
    assert.are.equal(1, #frame.pickups)
    local event = frame.pickups[1]
    assert.are.same({
      row = 16, effect = "storm", radius = 50, slowPercent = 50, duration = 10,
    }, event.reward)
    assert.are.equal(caster, event.session)
    assert.are.equal(7, caster.combat.rainUntil)
    assert.is_nil(caster.combat.stormUntil)
    assert.are.equal(2, #event.affected)
    assert.are.equal(near, event.affected[1])
    assert.are.equal(edge, event.affected[2])
    assert.are.equal(15, near.combat.stormUntil)
    assert.are.equal(7, near.combat.rainUntil)
    assert.are.equal(15, edge.combat.stormUntil)
    assert.are.equal(7, edge.combat.rainUntil)
    assert.is_nil(inHarbor.combat.stormUntil)
    assert.is_nil(inHarbor.combat.rainUntil)
    assert.is_nil(far.combat.stormUntil)
    assert.is_nil(far.combat.rainUntil)
    assert.is_nil(shielded.combat.stormUntil)
    assert.is_nil(shielded.combat.rainUntil)
    assert.is_nil(beyond.combat.stormUntil)
    assert.is_nil(beyond.combat.rainUntil)
    assert.is_true(has_session(frame.changes, caster))
    assert.is_true(has_session(frame.changes, near))
    assert.is_true(has_session(frame.changes, edge))
    assert.is_false(has_session(frame.changes, inHarbor))
    assert.is_false(has_session(frame.changes, far))
    assert.is_false(has_session(frame.changes, shielded))
    assert.is_false(has_session(frame.changes, beyond))
    assert.is_near(0.5, battle.speed_multiplier(state, near, 6), 1e-12)
    assert.is_near(1, battle.speed_multiplier(state, caster, 6), 1e-12)
    assert.is_near(1, battle.speed_multiplier(state, near, 15), 1e-12)

    set_pose(near, 170, 0, 0)
    local harborFrame = step(state, sessions, field, 7)
    assert.is_nil(near.combat.stormUntil)
    assert.are.equal(7, near.combat.rainUntil)
    assert.is_nil(state.effects.byAccount.gamma.stormStartedAt)
    assert.is_true(has_session(harborFrame.changes, near))
    assert.is_near(1, battle.speed_multiplier(state, near, 7), 1e-12)
  end)

  it("封印 10 秒禁止开炮、鱼雷、冲刺、损管与撞击，到期恢复", function()
    local state, field = fresh()
    local ship = make_session("alpha", 0, 0, 0, { hp = 200, skills = { 10 } })
    local other = make_session("beta", 100, 0, 0)
    step(state, { ship, other }, field, 0)
    step(state, { ship, other }, field, 5)
    move_bottle(only_bottle(state), 0, 0)
    pickups.set_roll(state.pickups, "bottle", 91)
    local picked = step(state, { ship, other }, field, 6)
    assert.are.same({ row = 18, effect = "seal", duration = 10 }, picked.pickups[1].reward)
    assert.are.equal(15, ship.combat.sealedUntil)
    assert.is_true(has_session(picked.changes, ship))
    assert.is_true(battle.ship_action(state, ship, { action = "select_ammo", ammoId = 2 }, 6).accepted)

    local cannon = { weapon = "cannon", aimMode = "drag", direction = { x = 0, z = 1 }, rangeFraction = 1 }
    local torpedo = { weapon = "torpedo", aimMode = "drag", direction = { x = 0, z = 1 }, rangeFraction = 1 }
    assert.are.equal("sealed", battle.fire(state, ship, cannon, 6).reason)
    assert.are.equal("sealed", battle.fire(state, ship, torpedo, 6).reason)
    assert.are.equal("sealed", battle.ship_action(state, ship, { action = "sprint" }, 6).reason)
    assert.are.equal("sealed", battle.ship_action(state, ship, { action = "repair" }, 6).reason)
    assert.are.equal(200, ship.combat.hp)
    assert.is_nil(ship.combat.cooldowns.sprint)
    assert.is_nil(ship.combat.cooldowns.repair)

    assert.is_true(battle.fire(state, ship, cannon, 15).accepted)
    assert.is_true(battle.fire(state, ship, torpedo, 15).accepted)
    local sprint = battle.ship_action(state, ship, { action = "sprint" }, 15)
    assert.is_true(sprint.accepted)
    assert.are.equal(20, sprint.sprintUntil)
    local repair = battle.ship_action(state, ship, { action = "repair" }, 15)
    assert.is_true(repair.accepted)
    assert.are.equal(210, ship.combat.hp)
  end)

  it("封印期间有撞击技能也不产生撞击与自损，到期后正常撞击", function()
    local state, field = fresh()
    local rammer = make_session("alpha", 0, 0, 0, { skills = { 1 } })
    local target = make_session("beta", 0, 6, 180)
    local sessions = { rammer, target }
    step(state, sessions, field, 0)
    step(state, sessions, field, 5)
    move_bottle(only_bottle(state), 0, 0)
    pickups.set_roll(state.pickups, "bottle", 91)
    local sealedFrame = step(state, sessions, field, 6)
    assert.are.equal(15, rammer.combat.sealedUntil)
    set_pose(rammer, 0, 1, 0)
    set_pose(target, 0, 5, 180)
    local frame = step(state, sessions, field, 7)
    assert.are.equal(0, #frame.rams)
    assert.are.equal(500, rammer.combat.hp)
    assert.are.equal(500, target.combat.hp)
    assert.is_nil(rammer.combat.stunnedUntil)
    assert.is_nil(rammer.combat.cooldowns.ram)
    assert.is_true(has_session(sealedFrame.changes, rammer))

    set_pose(rammer, 0, -10, 0)
    set_pose(target, 0, -4, 180)
    step(state, sessions, field, 8)
    assert.is_nil(state.ramContacts["voyage-alpha\0voyage-beta"])
    step(state, sessions, field, 15)
    set_pose(rammer, 0, 1, 0)
    set_pose(target, 0, 5, 180)
    local expired = step(state, sessions, field, 16)
    assert.are.equal(1, #expired.rams)
    assert.are.equal(300, target.combat.hp)
    assert.are.equal(350, rammer.combat.hp)
  end)

  it("迷航落点按双方实际受击盒留出十杀船余量", function()
    local state, field = fresh()
    local first = make_session("alpha", 40, 0, 270)
    local second = make_session("beta", 25, 0, 90)
    first.combat.streak, second.combat.streak = 10, 11
    local sessions = { first, second }
    step(state, sessions, field, 0)
    step(state, sessions, field, 5)
    move_bottle(only_bottle(state), 40, 0)
    pickups.set_roll(state.pickups, "bottle", 81)
    state.pickups.driftCandidates = { { x = 17.7, z = 0 }, { x = 17, z = 0 } }
    local frame = step(state, sessions, field, 6)
    assert.are.same({ x = 17, y = 0, z = 0 }, frame.pickups[1].destination)
  end)

  it("迷航跳过中间瓶与舰船、安全落点瞬移，无解留原地", function()
    local state, field = fresh()
    local teleporter = make_session("alpha", 200, 100, 270, { skills = { 1 } })
    local blocker = make_session("beta", 25, 0, 90, { skills = { 1 } })
    local observer = make_session("gamma", 100, 0, 100)
    local sessions = { teleporter, blocker, observer }
    step(state, sessions, field, 0)
    step(state, sessions, field, 5)
    local firstBottle = only_bottle(state)
    move_bottle(firstBottle, 40, 0)
    step(state, sessions, field, 10)
    local secondBottle
    for _, record in pairs(state.pickups.bottles) do
      if record.object.id ~= firstBottle.object.id then secondBottle = record end
    end
    assert.is_not_nil(secondBottle)
    move_bottle(secondBottle, 15, 0)
    pickups.set_roll(state.pickups, "bottle", 81)
    state.pickups.driftCandidates = {
      { x = 150, z = 150 },
      { x = 187.5, z = 0 },
      { x = 20, z = 0 },
      { x = 0, z = 0 },
    }
    set_pose(teleporter, 40, 0, 270)
    local frame = step(state, sessions, field, 11)
    assert.are.equal(1, #frame.pickups)
    local event = frame.pickups[1]
    assert.are.same({ row = 17, effect = "drift" }, event.reward)
    assert.are.same({ x = 0, y = 0, z = 0 }, event.destination)
    assert.are.same({ x = 0, y = 0, z = 0 }, teleporter.shipPosition)
    assert.is_true(has_session(frame.changes, teleporter))
    assert.is_true(pickups.bottle_active(state.pickups, secondBottle.object))
    assert.are.equal(0, #frame.rams)
    assert.are.equal(500, teleporter.combat.hp)
    assert.are.equal(500, blocker.combat.hp)
    assert.is_nil(teleporter.combat.stunnedUntil)
    assert.is_nil(blocker.combat.stunnedUntil)

    zero_shot(state, field, observer, { x = 0, y = 0, z = 0 }, 12, { damage = 40 })
    local hit = step(state, sessions, field, 12)
    assert.are.equal(460, teleporter.combat.hp)
    assert.are.equal(1, #hit.impacts)
    assert.are.equal("ship", hit.impacts[1].kind)
    zero_shot(state, field, observer, { x = 40, y = 0, z = 0 }, 13, { damage = 40 })
    local missed = step(state, sessions, field, 13)
    assert.are.equal(460, teleporter.combat.hp)
    assert.are.equal("range", missed.impacts[1].kind)

    local blockedState, blockedField = fresh()
    local stuck = make_session("alpha", 40, 0, 0)
    step(blockedState, { stuck }, blockedField, 0)
    step(blockedState, { stuck }, blockedField, 5)
    move_bottle(only_bottle(blockedState), 40, 0)
    pickups.set_roll(blockedState.pickups, "bottle", 81)
    blockedState.pickups.driftCandidates = {
      { x = 150, z = 150 },
      { x = 187.5, z = 0 },
    }
    local blocked = step(blockedState, { stuck }, blockedField, 6)
    assert.are.equal(1, #blocked.pickups)
    assert.are.same({ row = 17, effect = "drift" }, blocked.pickups[1].reward)
    assert.is_nil(blocked.pickups[1].destination)
    assert.are.same({ x = 40, y = 0, z = 0 }, stuck.shipPosition)
    assert.is_false(has_session(blocked.changes, stuck))
  end)

  it("迷航重排不会把同帧晚生成、位于已驶过轨迹上的瓶提前结算", function()
    local spawnPairs = {
      { 100, 100 }, { 100, 100 }, { 100, 100 }, { 10, 0 },
    }
    local calls = 0
    local function random(low, high)
      calls = calls + 1
      local pair = spawnPairs[(calls + 1) // 2] or { 100, 100 }
      local value = calls % 2 == 1 and pair[1] or pair[2]
      assert(value >= low and value <= high)
      return value
    end
    local state, field = fresh({ random = random })
    step(state, {}, field, 0)
    step(state, {}, field, 5)
    local firstBottle = only_bottle(state)
    move_bottle(firstBottle, 50, 0)
    local ship = make_session("alpha", 0, 0, 90)
    step(state, { ship }, field, 5)
    pickups.set_roll(state.pickups, "bottle", 81)
    state.pickups.driftCandidates = { { x = -200, z = 0 } }
    set_pose(ship, 100, 0, 90)

    local frame = step(state, { ship }, field, 100)
    assert.are.equal(1, #frame.pickups)
    assert.are.equal(firstBottle.object.id, frame.pickups[1].object.id)
    assert.are.same({ row = 17, effect = "drift" }, frame.pickups[1].reward)
    assert.are.same({ x = -200, y = 0, z = 0 }, frame.pickups[1].destination)
    local lateId = "probe:1:bottle:4"
    assert.is_not_nil(state.pickups.bottles[lateId])
    assert.is_not_nil(field.objects[lateId])
    assert.are.same({ x = -200, y = 0, z = 0 }, ship.shipPosition)
  end)
end)
