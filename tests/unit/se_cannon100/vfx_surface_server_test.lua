local area = require("server.rules.area_sync")
local battle = require("server.rules.battle")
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
  local growth = options.growth or { level = options.level or 1, experience = 0, balance = 0, skills = {}, choices = {} }
  local stats = ship_stats.resolve({
    growth = growth, equipment = options.equipment and copy(options.equipment), skinKey = options.skinKey,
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
      growth = growth,
      equipment = options.equipment and copy(options.equipment) or nil,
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

local function fresh(sweep)
  return battle.new({ scene = scene, sweep = sweep or function() end }), area.new(100)
end

local function step(state, sessions, field, now, repairs)
  local frame = battle.advance(state, sessions, field, now, repairs)
  frame.hits = {}
  for _, impact in ipairs(frame.impacts) do
    local first = impact.victims and impact.victims[1]
    if first then
      impact.targetVoyageId, impact.hp, impact.deathId = first.targetVoyageId, first.hp, first.deathId
    end
    local ok, hit = area.finish_shot(field, impact.shot.salvo.id, impact.index, impact)
    assert.is_true(ok)
    frame.hits[#frame.hits + 1] = hit
  end
  return frame
end

local function fire_at(state, field, shooter, ammoId, target, now)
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

describe("服务端命中表面权威映射", function()
  it("射程终点映射为 water，命中不填伤害受害者", function()
    local state, field = fresh()
    local shooter = make_session("shooter", 0, 0, 0)
    local sessions = { shooter }
    step(state, sessions, field, 0)
    fire_at(state, field, shooter, 2, { x = 0, y = 0, z = 15 }, 0)
    local frame = step(state, sessions, field, 1)
    assert.are.equal(1, #frame.impacts)
    local impact = frame.impacts[1]
    assert.are.equal("range", impact.kind)
    assert.are.equal("water", impact.surface)
    assert.is_nil(impact.targetVoyageId)
    assert.is_nil(impact.hp)
    assert.is_nil(impact.deathId)
    assert.is_nil(impact.shieldedVoyageId)
    local hit = frame.hits[1]
    assert.are.equal("water", hit.surface)
    assert.is_nil(hit.targetVoyageId)
  end)

  it("直击与爆炸波及受盾保护战舰且无扣血受害者时输出 shield 与 shieldedVoyageId", function()
    local state, field = fresh()
    local shooter = make_session("shooter", 0, 0, 0)
    local target = make_session("target", 0, 10, 180, { shieldUntil = 10 })
    local sessions = { shooter, target }
    step(state, sessions, field, 0)
    fire_at(state, field, shooter, 2, target.shipPosition, 0)
    local frame = step(state, sessions, field, 1)
    assert.are.equal(1, #frame.impacts)
    local impact = frame.impacts[1]
    assert.are.equal("ship", impact.kind)
    assert.are.equal("shield", impact.surface)
    assert.are.equal(target.voyageId, impact.shieldedVoyageId)
    assert.is_nil(impact.targetVoyageId)
    assert.is_nil(impact.hp)
    assert.is_nil(impact.deathId)
    assert.are.equal(500, target.combat.hp)
    local hit = frame.hits[1]
    assert.are.equal("shield", hit.surface)
    assert.are.equal(target.voyageId, hit.shieldedVoyageId)
    assert.is_nil(hit.targetVoyageId)

    local splashState, splashField = fresh()
    local splashShooter = make_session("shooter", 0, 0, 0)
    local splashTarget = make_session("target", 1.1, 15.347, 0, { shieldUntil = 10 })
    local splashSessions = { splashShooter, splashTarget }
    step(splashState, splashSessions, splashField, 0)
    splashShooter.combat.ammoId = 4
    local fired = battle.fire(splashState, splashShooter, {
      weapon = "cannon", aimMode = "drag", direction = { x = 0, z = 1 }, rangeFraction = 0.4,
    }, 0)
    assert.is_true(fired.accepted, fired.reason)
    fired.shot.salvo.inFlight = { 1 }
    area.publish(splashField, fired.salvo, fired.shot)
    local splashFrame = step(splashState, splashSessions, splashField, 1)
    assert.are.equal(1, #splashFrame.impacts)
    assert.are.equal("range", splashFrame.impacts[1].kind)
    assert.are.equal("shield", splashFrame.impacts[1].surface)
    assert.are.equal(splashTarget.voyageId, splashFrame.impacts[1].shieldedVoyageId)
    assert.is_nil(splashFrame.impacts[1].targetVoyageId)
    assert.are.equal(500, splashTarget.combat.hp)
  end)

  it("实际扣血受害者存在时保留 targetVoyageId/hp/deathId 并输出 ship 表面", function()
    local state, field = fresh()
    local shooter = make_session("shooter", 0, 0, 0)
    local target = make_session("target", 1.1, 15.347, 0)
    local sessions = { shooter, target }
    step(state, sessions, field, 0)
    shooter.combat.ammoId = 4
    local fired = battle.fire(state, shooter, {
      weapon = "cannon", aimMode = "drag", direction = { x = 0, z = 1 }, rangeFraction = 0.4,
    }, 0)
    assert.is_true(fired.accepted, fired.reason)
    fired.shot.salvo.inFlight = { 1 }
    area.publish(field, fired.salvo, fired.shot)
    local frame = step(state, sessions, field, 1)
    assert.are.equal(1, #frame.impacts)
    local impact = frame.impacts[1]
    assert.are.equal("range", impact.kind)
    assert.are.equal(430, target.combat.hp)
    local hit = frame.hits[1]
    assert.are.equal("ship", hit.surface)
    assert.are.equal(target.voyageId, hit.targetVoyageId)
    assert.are.equal(430, hit.hp)
    assert.is_nil(hit.shieldedVoyageId)
  end)

  it("港内禁攻保护归入 gate，树干/港门/边界碰撞原样透传", function()
    local harborState, harborField = fresh()
    local harborShooter = make_session("shooter", 166, 20, 90)
    local harborTarget = make_session("target", 172, 20, 0)
    local harborSessions = { harborShooter, harborTarget }
    step(harborState, harborSessions, harborField, 0)
    fire_at(harborState, harborField, harborShooter, 4, { x = 171, y = 0, z = 20 }, 0)
    local harborFrame = step(harborState, harborSessions, harborField, 1)
    assert.are.equal(1, #harborFrame.impacts)
    assert.are.equal("range", harborFrame.impacts[1].kind)
    assert.are.equal("gate", harborFrame.impacts[1].surface)
    assert.is_nil(harborFrame.impacts[1].targetVoyageId)
    assert.is_nil(harborFrame.impacts[1].shieldedVoyageId)
    assert.are.equal(500, harborTarget.combat.hp)
    assert.are.equal("gate", harborFrame.hits[1].surface)

    local terrainState, terrainField = fresh(function(from, to)
      if from.z < 5 and to.z >= 5 then
        return (5 - from.z) / (to.z - from.z), "island"
      end
    end)
    local terrainShooter = make_session("shooter", 0, 0, 0)
    local terrainSessions = { terrainShooter }
    step(terrainState, terrainSessions, terrainField, 0)
    fire_at(terrainState, terrainField, terrainShooter, 2, { x = 0, y = 0, z = 20 }, 0)
    local terrainFrame = step(terrainState, terrainSessions, terrainField, 1)
    assert.are.equal(1, #terrainFrame.impacts)
    assert.are.equal("terrain", terrainFrame.impacts[1].kind)
    assert.are.equal("terrain", terrainFrame.impacts[1].surface)
    assert.are.equal("terrain", terrainFrame.hits[1].surface)
    assert.is_nil(terrainFrame.impacts[1].targetVoyageId)

    local gateState, gateField = fresh()
    local gateShooter = make_session("shooter", 170, 32, 0)
    local gateSessions = { gateShooter }
    step(gateState, gateSessions, gateField, 0)
    fire_at(gateState, gateField, gateShooter, 2, { x = 170, y = 0, z = 10 }, 0)
    local gateFrame = step(gateState, gateSessions, gateField, 1)
    assert.are.equal(1, #gateFrame.impacts)
    assert.are.equal("gate", gateFrame.impacts[1].kind)
    assert.are.equal("gate", gateFrame.impacts[1].surface)
    assert.are.equal("gate", gateFrame.hits[1].surface)

    local boundaryState, boundaryField = fresh()
    local boundaryShooter = make_session("shooter", 0, 250, 0)
    local boundarySessions = { boundaryShooter }
    step(boundaryState, boundarySessions, boundaryField, 0)
    fire_at(boundaryState, boundaryField, boundaryShooter, 2, { x = 0, y = 0, z = 270 }, 0)
    local boundaryFrame = step(boundaryState, boundarySessions, boundaryField, 1)
    assert.are.equal(1, #boundaryFrame.impacts)
    assert.are.equal("boundary", boundaryFrame.impacts[1].kind)
    assert.are.equal("boundary", boundaryFrame.impacts[1].surface)
    assert.are.equal("boundary", boundaryFrame.hits[1].surface)
    assert.is_nil(boundaryFrame.impacts[1].targetVoyageId)
  end)
end)
