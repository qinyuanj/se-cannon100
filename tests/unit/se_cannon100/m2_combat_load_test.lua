local area = require("server.rules.area_sync")
local ballistics = require("common.domain.ballistics")
local battle = require("server.rules.battle")
local combat_geometry = require("server.rules.combat_geometry")
local pickups = require("server.rules.pickups")
local projectile = require("server.rules.projectile")
local combat_regression = require("tests.support.m2_combat_regression")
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
  local growth = options.growth or {
    level = options.level or 1,
    experience = 0,
    balance = 0,
    skills = copy(options.skills or {}),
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
      skinKey = options.skinKey,
      skin = stats.skinKey,
      hullTier = options.hullTier or stats.hullTier,
      sealedUntil = options.sealedUntil,
      shieldUntil = options.shieldUntil,
      sprintUntil = options.sprintUntil,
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
    nearTerrain = options.nearTerrain,
  }
  if options.pickups ~= false then
    settings.pickups = options.pickups or {
      idPrefix = options.idPrefix or "probe:1",
      random = options.random or function(low) return low end,
    }
  end
  return battle.new(settings), area.new(1000)
end

local function finish_frame(state, sessions, field, now)
  local frame = battle.advance(state, sessions, field, now)
  for _, impact in ipairs(frame.impacts) do
    area.finish_shot(field, impact.shot.salvo.id, impact.index, impact)
    if impact.kind == "chest" and field.objects[impact.target.id] == impact.target then
      area.remove(field, impact.target.id)
    end
  end
  return frame
end

local function add_shot(state, field, shooter, origin, target, firedAt, duration, options)
  options = options or {}
  state.sequence = state.sequence + 1
  local id = shooter.runId .. ":manual:" .. state.sequence
  local inFlight = copy(options.inFlight or { 1 })
  local salvo = {
    kind = "salvo",
    id = id,
    voyageId = shooter.voyageId,
    firedAt = firedAt,
    weapon = options.weapon or "cannon",
    ammo = options.ammo or "solid",
    side = "right",
    shipPosition = copy(shooter.shipPosition),
    shipHeadingDeg = options.shipHeadingDeg or shooter.shipHeadingDeg or 0,
    hullTier = options.hullTier or shooter.combat.hullTier or 1,
    scale = options.scale or 1,
    origin = copy(origin),
    target = copy(target),
    duration = duration or 0,
    inFlight = inFlight,
    radius = options.radius or 1,
  }
  local shot = {
    accountKey = shooter.accountKey,
    entryId = shooter.entryId,
    weapon = salvo.weapon,
    weaponId = 14,
    pounds = 6,
    ammo = salvo.ammo,
    ammoId = options.ammoId or 2,
    count = #inFlight,
    range = options.range or 25,
    speed = options.speed or 20,
    arcHeight = 0,
    damage = options.damage or 40,
    radius = salvo.radius,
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

local function move_bottle(record, x, z)
  record.object.position = { x = x, y = scene.sea.y, z = z }
end

describe("M2 交火负载：布局缓存、弹道裁剪与局部重算", function()
  it("满阶百舰齐射的逐发命中、击沉与回收摘要与优化前基线逐位一致", function()
    local result = combat_regression.run()
    assert.are.equal(200, result.accepted)
    assert.are.equal(2000, result.firedShots)
    assert.are.equal(2000, result.impacts)
    assert.are.same({ ship = 2000 }, result.kinds)
    assert.are.equal(1000, result.hitEvents)
    assert.are.equal(1000, result.victimHits)
    assert.are.equal(100, result.sunk)
    assert.are.equal(0, result.alive)
    assert.are.equal(2000, result.recovered)
    assert.are.equal(0, result.recoverFailures)
    assert.are.equal(0, result.remainingShots)
    assert.are.equal(0, result.remainingObjects)
    assert.are.equal(0, result.cachedLayouts)
    assert.are.equal(5100, result.ledgerLines)
    -- 黄金摘要由同一场景在冻结基线 fcc24bd 上运行得到，当前优化实现须逐位复现。
    assert.are.equal("cf0f5f27b65fd73c", result.outcomeHash)
  end)

  it("齐射布局跨帧与帧内重算只求一次偏移，并与原函数逐分量一致", function()
    local original = ballistics.projectile_offset
    local multiShotCalls = {}
    ballistics.projectile_offset = function(salvo, index)
      if index ~= 1 then
        multiShotCalls[salvo.id] = (multiShotCalls[salvo.id] or 0) + 1
      end
      return original(salvo, index)
    end
    local ok, err = pcall(function()
      local state, field = fresh({
        pickups = false,
        sweep = function(from, to)
          local wallZ = 30
          if from.z < wallZ and to.z >= wallZ then return (wallZ - from.z) / (to.z - from.z), "墙" end
        end,
      })
      local shooter = make_session("alpha", 0, 0, 0, { hullTier = 7 })
      local sessions = { shooter }
      battle.advance(state, sessions, field, 0)
      local cannon = add_shot(
        state, field, shooter, { x = 0, y = 0, z = 0 }, { x = 0, y = 0, z = 40 }, 0, 1,
        { hullTier = 7, inFlight = { 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18 } }
      )
      cannon.salvo.shipHeadingDeg = 30
      local torpedo = add_shot(
        state, field, shooter, { x = 0, y = 0, z = 0 }, { x = 0, y = 0, z = 40 }, 0, 1,
        { weapon = "torpedo", hullTier = 7, inFlight = { 1, 2 } }
      )
      torpedo.salvo.shipHeadingDeg = 30
      multiShotCalls = {}
      battle.advance(state, sessions, field, 0.1)
      battle.advance(state, sessions, field, 0.2)
      battle.advance(state, sessions, field, 0.3)
      assert.are.equal(17, multiShotCalls[cannon.salvo.id])
      assert.are.equal(1, multiShotCalls[torpedo.salvo.id])
      local layout = assert(state.layouts[cannon])
      for index = 1, 18 do
        local expectedX, expectedY, expectedZ = original(cannon.salvo, index)
        assert.are.equal(expectedX, layout.offsets[index].x)
        assert.are.equal(expectedY, layout.offsets[index].y)
        assert.are.equal(expectedZ, layout.offsets[index].z)
      end
      local torpedoLayout = assert(state.layouts[torpedo])
      for index = 1, 2 do
        local expectedX, expectedY, expectedZ = original(torpedo.salvo, index)
        assert.are.equal(expectedX, torpedoLayout.offsets[index].x)
        assert.are.equal(expectedY, torpedoLayout.offsets[index].y)
        assert.are.equal(expectedZ, torpedoLayout.offsets[index].z)
      end
      area.remove(field, cannon.salvo.id)
      local impacts = {}
      for step = 4, 10 do
        local frame = finish_frame(state, sessions, field, step / 10)
        for _, impact in ipairs(frame.impacts) do
          assert.are.equal(torpedo.salvo.id, impact.shot.salvo.id)
          assert.are.equal("terrain", impact.kind)
          assert.is_near(30, impact.position.z, 1e-6)
          assert.is_nil(impacts[impact.index])
          impacts[impact.index] = impact
        end
      end
      assert.is_not_nil(impacts[1])
      assert.is_not_nil(impacts[2])
      assert.is_nil(field.objects[cannon.salvo.id])
      assert.is_nil(field.objects[torpedo.salvo.id])
      assert.is_nil(next(field.shotsBySalvo))
      assert.is_nil(next(state.layouts))
    end)
    ballistics.projectile_offset = original
    if not ok then error(err) end
  end)

  it("百船每步只计算一次港区区间，进出港与损管结果不重复求解", function()
    local original = combat_geometry.harbor_interval
    local calls = 0
    combat_geometry.harbor_interval = function(...)
      calls = calls + 1
      return original(...)
    end
    local ok, err = pcall(function()
      local state, field = fresh({ pickups = false })
      local sessions = {}
      for index = 1, 100 do
        sessions[index] = make_session("alpha" .. index, -200 + index * 4, 0, 0)
      end
      battle.advance(state, sessions, field, 0.1)
      assert.are.equal(100, calls)
      battle.advance(state, sessions, field, 0.2)
      assert.are.equal(200, calls)
    end)
    combat_geometry.harbor_interval = original
    if not ok then error(err) end
  end)

  it("高空步按收紧 minY 跳过地形扫掠，下降段仍逐发命中墙顶", function()
    local wallHeight = 0.15
    local casts = 0
    local function sweep(from, to, radius)
      casts = casts + 1
      local contactY = wallHeight + radius
      if from.y >= contactY and to.y < contactY then
        return (from.y - contactY) / (from.y - to.y), "低墙"
      end
      return nil
    end
    local state, field = fresh({
      pickups = false,
      sweep = sweep,
      nearTerrain = function(_minX, _maxX, _minZ, _maxZ, minY)
        return minY <= wallHeight
      end,
    })
    local shooter = make_session("alpha", 0, 0, 0)
    local sessions = { shooter }
    battle.advance(state, sessions, field, 0)
    add_shot(
      state, field, shooter, { x = 0, y = 0, z = 0 }, { x = 0, y = 0, z = 40 }, 0, 2,
      { speed = 20, inFlight = { 1, 2, 3 } }
    )
    battle.advance(state, sessions, field, 0.6)
    casts = 0
    local high = battle.advance(state, sessions, field, 0.9)
    assert.are.equal(0, casts)
    assert.are.equal(0, #high.impacts)
    local descent = battle.advance(state, sessions, field, 2)
    assert.is_true(casts > 0)
    local terrain = {}
    for _, impact in ipairs(descent.impacts) do
      if impact.kind == "terrain" then terrain[#terrain + 1] = impact end
    end
    assert.are.equal(3, #terrain)
    for _, impact in ipairs(terrain) do
      assert.is_near(0.25, impact.position.y, 1e-6)
    end
  end)

  it("同刻开箱只重判被宝箱截住的弹，远处在途弹保持原事件顺序", function()
    local original = projectile.trace
    local traces = {}
    projectile.trace = function(frame, shot, index, ignoreChests)
      local id = shot.salvo.id
      traces[id] = (traces[id] or 0) + 1
      return original(frame, shot, index, ignoreChests)
    end
    local ok, err = pcall(function()
      local state, field = fresh()
      local chestShooter = make_session("alpha", 100, 100, 0)
      local rangeShooter = make_session("bravo", 0, 0, 0)
      local shipShooter = make_session("charlie", 50, 0, 0)
      local victim = make_session("victim", 50, 25, 0)
      local sessions = { chestShooter, rangeShooter, shipShooter, victim }
      finish_frame(state, sessions, field, 0)
      pickups.set_roll(state.pickups, "chest", 1)
      local chestShot = zero_shot(state, field, chestShooter, scene.island.chest, 0.05)
      local rangeShot = add_shot(
        state, field, rangeShooter, { x = 0, y = 0, z = 0 }, { x = 0, y = 0, z = 20 }, 0, 0.2
      )
      local shipShot = add_shot(
        state, field, shipShooter, { x = 50, y = 0, z = 0 }, { x = 50, y = 0, z = 25 }, 0, 0.3
      )
      local frame = finish_frame(state, sessions, field, 2)
      local kinds = {}
      for _, impact in ipairs(frame.impacts) do kinds[#kinds + 1] = impact.kind end
      assert.are.same({ "chest", "range", "ship" }, kinds)
      assert.are.equal(1, #frame.pickups)
      assert.are.equal(chestShooter, frame.pickups[1].session)
      assert.are.same({ row = 2, beri = 300 }, frame.pickups[1].reward)
      assert.are.equal(460, victim.combat.hp)
      assert.are.equal(1, traces[chestShot.salvo.id])
      assert.are.equal(1, traces[rangeShot.salvo.id])
      assert.are.equal(1, traces[shipShot.salvo.id])
    end)
    projectile.trace = original
    if not ok then error(err) end
  end)

  it("同刻并列开箱只奖一船，其余同刻弹改忽略宝箱后命中舰船", function()
    local state, field = fresh()
    local alpha = make_session("alpha", 100, 100, 0)
    local beta = make_session("beta", 100, 110, 0)
    local gamma = make_session("gamma", 100, 120, 0)
    local victim = make_session("victim", scene.island.chest.x, scene.island.chest.z, 0)
    local sessions = { alpha, beta, gamma, victim }
    finish_frame(state, sessions, field, 0)
    pickups.set_roll(state.pickups, "chest", 1)
    local point = { x = scene.island.chest.x, y = 0.7, z = scene.island.chest.z }
    zero_shot(state, field, alpha, point, 0.5)
    zero_shot(state, field, beta, point, 0.5)
    zero_shot(state, field, gamma, point, 0.5)
    local frame = finish_frame(state, sessions, field, 1)
    assert.are.equal(1, #frame.pickups)
    assert.are.equal(alpha, frame.pickups[1].session)
    -- 命中宝箱的炮弹同样按溅射结算附近舰船，因此共扣除三发 40 伤害。
    assert.are.equal(380, victim.combat.hp)
    local chestCount, shipCount = 0, 0
    for _, impact in ipairs(frame.impacts) do
      if impact.kind == "chest" then chestCount = chestCount + 1 end
      if impact.kind == "ship" then shipCount = shipCount + 1 end
    end
    assert.are.equal(1, chestCount)
    assert.are.equal(2, shipCount)
  end)

  it("两箱同刻重叠时落败弹重判后仍可开启另一只箱", function()
    local twoChests = copy(scene)
    twoChests.islands = {
      { id = "west", x = 150, z = 150, radius = 24, chest = { x = 150, y = 1.2, z = 150 } },
      { id = "east", x = 150, z = 150, radius = 24, chest = { x = 150.2, y = 1.2, z = 150 } },
    }
    local state, field = fresh({ scene = twoChests })
    local alpha = make_session("alpha", 100, 100, 0)
    local beta = make_session("beta", 100, 110, 0)
    local sessions = { alpha, beta }
    local first = finish_frame(state, sessions, field, 0)
    assert.are.equal(2, #first.chests)
    pickups.set_roll(state.pickups, "chest", 1)
    local point = { x = 150.1, y = 1.2, z = 150 }
    zero_shot(state, field, alpha, point, 0.5)
    zero_shot(state, field, beta, point, 0.5)
    local frame = finish_frame(state, sessions, field, 1)
    assert.are.equal(2, #frame.pickups)
    assert.are.equal(alpha, frame.pickups[1].session)
    assert.are.equal(beta, frame.pickups[2].session)
    assert.are.equal("probe:1:chest:1:1", frame.pickups[1].object.id)
    assert.are.equal("probe:1:chest:2:1", frame.pickups[2].object.id)
  end)

  it("无资格攻击者改忽略宝箱后重判命中舰船，宝箱仍保持激活", function()
    local state, field = fresh()
    local alpha = make_session("alpha", 100, 100, 0)
    local victim = make_session("victim", scene.island.chest.x, scene.island.chest.z, 0)
    finish_frame(state, { alpha, victim }, field, 0)
    pickups.set_roll(state.pickups, "chest", 1)
    local point = { x = scene.island.chest.x, y = 0.7, z = scene.island.chest.z }
    zero_shot(state, field, alpha, point, 0.5)
    local returned = make_session("alpha", 100, 0, 0)
    returned.entryId, returned.voyageId = "entry-new", "voyage-new"
    local frame = finish_frame(state, { returned, victim }, field, 1)
    assert.are.equal(0, #frame.pickups)
    assert.is_true(state.pickups.sites[1].active)
    assert.are.equal(460, victim.combat.hp)
    assert.are.equal(1, #frame.impacts)
    assert.are.equal("ship", frame.impacts[1].kind)
  end)

  it("宝箱定时重生后全量重判在途弹，新箱截住直飞穿箱位的弹", function()
    local state, field = fresh()
    local opener = make_session("alpha", 0, 0, 0)
    local crosser = make_session("beta", 10, 0, 0)
    local sessions = { opener, crosser }
    finish_frame(state, sessions, field, 0)
    pickups.set_roll(state.pickups, "chest", 1)
    zero_shot(state, field, opener, scene.island.chest, 0.5)
    local opened = finish_frame(state, sessions, field, 1)
    assert.are.equal(1, #opened.pickups)
    assert.are.equal(180.5, state.pickups.sites[1].respawnAt)
    pickups.set_roll(state.pickups, "chest", 20)
    local chest = scene.island.chest
    add_shot(
      state, field, crosser,
      { x = chest.x - 0.6, y = chest.y, z = chest.z },
      { x = chest.x + 19.4, y = chest.y, z = chest.z },
      180.5, 1, { speed = 20 }
    )
    local frame = finish_frame(state, sessions, field, 180.6)
    assert.are.equal(0, #frame.chests)
    assert.is_false(state.pickups.sites[1].active)
    assert.are.equal(1, #frame.pickups)
    assert.are.equal(crosser, frame.pickups[1].session)
    assert.are.same({ row = 2, beri = 300 }, frame.pickups[1].reward)
    local chestImpact
    for _, impact in ipairs(frame.impacts) do
      if impact.kind == "chest" then chestImpact = impact end
    end
    assert.is_not_nil(chestImpact)
    assert.are.equal("probe:1:chest:1:2", chestImpact.target.id)
  end)

  it("迷航漂移当帧全量重判在途弹，旧位置射击不再命中已瞬移的船", function()
    local state, field = fresh()
    local teleporter = make_session("alpha", 40, 0, 0)
    local observer = make_session("beta", 100, 0, 0)
    local sessions = { teleporter, observer }
    finish_frame(state, sessions, field, 0)
    finish_frame(state, sessions, field, 5)
    local _, bottle = next(state.pickups.bottles)
    assert.is_not_nil(bottle)
    move_bottle(bottle, 40, 0)
    pickups.set_roll(state.pickups, "bottle", 81)
    state.pickups.driftCandidates = { { x = 0, y = 0, z = 0 } }
    add_shot(
      state, field, observer, { x = 90, y = 0, z = 0 }, { x = 40, y = 0, z = 0 }, 5, 1.5,
      { speed = 20 }
    )
    local frame = finish_frame(state, sessions, field, 6.5)
    assert.are.equal(1, #frame.pickups)
    assert.are.same({ row = 17, effect = "drift" }, frame.pickups[1].reward)
    assert.are.same({ x = 0, y = 0, z = 0 }, teleporter.shipPosition)
    assert.are.equal(500, teleporter.combat.hp)
    assert.are.equal(1, #frame.impacts)
    assert.are.equal("range", frame.impacts[1].kind)
  end)
end)
