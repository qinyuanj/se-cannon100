local ship_stats = require("common.domain.ship_stats")
local ballistics = require("common.domain.ballistics")

local function point(x, y, z)
  return { x = x, y = y, z = z }
end

local function pose(headingDeg)
  return {
    accountKey = "player", entryId = "current", voyageId = "ship",
    position = point(0, 0, 0), headingDeg = headingDeg,
  }
end

local function tap(weapon)
  return { weapon = weapon, aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1 }
end

local function near(expected, actual)
  assert.is_near(expected.x, actual.x, 1e-8)
  assert.is_near(expected.y, actual.y, 1e-8)
  assert.is_near(expected.z, actual.z, 1e-8)
end

describe("M1 齐射投射与回放", function()
  it("点按从右舷前炮打满射程，按发射位姿生成可回放的整轮参数", function()
    local ship = pose(0)
    local shot = ballistics.project(ship_stats.resolve({}), ship, tap("cannon"), 10, "first")
    ship.position.x = 80
    ship.headingDeg = 180
    ship.voyageId = "next"
    assert.are.same({ "player", "current", 40, 16 }, { shot.accountKey, shot.entryId, shot.damage, shot.readyAt })
    assert.are.same({
      kind = "salvo", id = "first", voyageId = "ship", firedAt = 10,
      weapon = "cannon", ammo = "grape", side = "right", hullTier = 1, scale = 1,
      shipPosition = point(0, 0, 0), shipHeadingDeg = 0,
      origin = point(1.1, 0.32, 0.547), target = point(1.1, 0, 25.547),
      duration = 1.25, inFlight = { 1, 2, 3 }, radius = 3,
    }, shot.salvo)
  end)

  it("满程从服务端发射时刻采样，0.5 秒补现至四成，越界钳到首末点", function()
    local salvo = ballistics.project(ship_stats.resolve({}), pose(0), tap("cannon"), 5).salvo
    near(point(1.1, 0.32, 0.547), ballistics.sample(salvo, 1, 4))
    near(point(1.1, 4.032, 10.547), ballistics.sample(salvo, 1, 5.5))
    near(point(1.1, 4.16, 13.047), ballistics.sample(salvo, 1, 5.625))
    near(point(1.1, 0, 25.547), ballistics.sample(salvo, 1, 7))
    near(point(1.1, 0.32, 0.547), ballistics.sample(salvo, 1, 5))
  end)

  it("四向船头左右舷各从前炮向外近射 2 米，拖动距离由射程比例决定", function()
    for _, row in ipairs({
      { 0,   "right",  1,  0,  1.1,  0.547,    3.1,  0.547 },
      { 0,   "left",  -1,  0, -1.1,  0.547,   -3.1,  0.547 },
      { 90,  "right",  0, -1,  0.547,   -1.1,  0.547,   -3.1 },
      { 90,  "left",   0,  1,  0.547,    1.1,  0.547,    3.1 },
      { 180, "right", -1,  0, -1.1, -0.547,   -3.1, -0.547 },
      { 180, "left",   1,  0,  1.1, -0.547,    3.1, -0.547 },
      { 270, "right",  0,  1, -0.547,    1.1, -0.547,    3.1 },
      { 270, "left",   0, -1, -0.547,   -1.1, -0.547,   -3.1 },
    }) do
      local aim = { weapon = "cannon", aimMode = "drag", direction = { x = row[3], z = row[4] }, rangeFraction = 0.08 }
      local salvo = ballistics.project(ship_stats.resolve({}), pose(row[1]), aim, 5).salvo
      assert.are.equal(row[2], salvo.side)
      near(point(row[5], 0.32, row[6]), salvo.origin)
      near(point(row[7], 0, row[8]), salvo.target)
      assert.is_near(0.1, salvo.duration, 1e-8)
    end
  end)

  it("右舷中炮对齐美术挂点，转向后左舷各弹平行，补发保留原弹序号", function()
    local ship = ship_stats.resolve({})
    local right = ballistics.project(ship, pose(0), tap("cannon"), 0).salvo
    near(point(1.1, 0.32, 0), ballistics.sample(right, 2, 0))
    near(point(1.1, 0.32, -0.547), ballistics.sample(right, 3, 0))
    local aim = { weapon = "cannon", aimMode = "drag", direction = { x = 0, z = 1 }, rangeFraction = 1 }
    local left = ballistics.project(ship, pose(90), aim, 0).salvo
    near(point(0.547, 0.32, 1.1), ballistics.sample(left, 1, 0))
    near(point(0, 4.16, 13.6), ballistics.sample(left, 2, 0.625))
    left.inFlight = { 3 }
    near(point(-0.547, 0.32, 1.1), ballistics.sample(left, 3, 0))
    near(point(-0.547, 4.16, 13.6), ballistics.sample(left, 3, 0.625))
    near(point(-0.547, 0, 26.1), ballistics.sample(left, 3, 1.25))
  end)

  it("从甲乙两处基准炮口瞄准高处宝箱，水平 21.21 米约 1.06 秒到达", function()
    local ship = ship_stats.resolve({})
    for _, row in ipairs({ { -16.1, -15, "right" }, { 16.1, 15, "left" } }) do
      local source = pose(0)
      source.position = point(row[1], 0, -15.547)
      local aim = { weapon = "cannon", aimMode = "drag", target = point(0, 2, 0) }
      local salvo = ballistics.project(ship, source, aim, 8).salvo
      aim.target.y = 20
      assert.are.equal(row[3], salvo.side)
      near(point(row[2], 0.32, -15), salvo.origin)
      assert.is_near(1.060660172, salvo.duration, 1e-8)
      near(point(row[2] / 2, 5.16, -7.5), ballistics.sample(salvo, 1, 8.530330086))
      near(point(0, 2, 0), ballistics.sample(salvo, 1, 9.061))
      near(point(0, 2, -1.094), ballistics.sample(salvo, 3, 9.061))
    end
  end)

  it("三处固定试射坐标是基准炮口的投影，船心按左右舷反向退让", function()
    local island = require("common.domain.scene_config").get_scene().island
    local ship = ship_stats.resolve({})
    for i, center in ipairs({ { 133.9, 134.453 }, { 166.1, 134.453 }, { 138.9, 129.453 } }) do
      local source = pose(0)
      source.position = point(center[1], 0, center[2])
      local aim = { weapon = "cannon", aimMode = "drag", target = island.chest }
      local salvo = ballistics.project(ship, source, aim, 0).salvo
      near(point(island.shots[i].x, 0.32, island.shots[i].z), salvo.origin)
      near(point(150, 1.2, 150), salvo.target)
    end
  end)

  it("零水平距离在发射时直接到目标高度，旋转误差和拖动比例零均不产生虚假弧线", function()
    local ship = ship_stats.resolve({})
    local aim = { weapon = "cannon", aimMode = "drag", target = point(-1.1, 2, -0.547) }
    local salvo = ballistics.project(ship, pose(180), aim, 3).salvo
    assert.are.equal(0, salvo.duration)
    near(point(-1.1, 0.32, -0.547), ballistics.sample(salvo, 1, 2))
    near(point(-1.1, 2, -0.547), ballistics.sample(salvo, 1, 3))
    near(point(-1.1, 2, 0.547), ballistics.sample(salvo, 3, 4))
    local zero = { weapon = "cannon", aimMode = "drag", direction = { x = -1, z = 0 }, rangeFraction = 0 }
    local close = ballistics.project(ship, pose(0), zero, 3).salvo
    assert.are.equal(0, close.duration)
    near(point(-1.1, 0, 0.547), ballistics.sample(close, 1, 3))
  end)

  it("正前正后固定取右舷，超射程按基准炮到目标的水平距离截断", function()
    local ship = ship_stats.resolve({})
    for _, row in ipairs({ { 0, 0, 1 }, { 90, 1, 0 }, { 180, 0, -1 }, { 270, -1, 0 } }) do
      for _, sign in ipairs({ -1, 1 }) do
        local aim = { weapon = "cannon", aimMode = "drag", target = point(row[2] * sign * 40, 0, row[3] * sign * 40) }
        local salvo = ballistics.project(ship, pose(row[1]), aim, 3).salvo
        assert.are.equal("right", salvo.side)
        assert.are.equal(1.25, salvo.duration)
      end
    end
    local far = { weapon = "cannon", aimMode = "drag", target = point(31.1, 0, 40.547) }
    local shot = ballistics.project(ship, pose(0), far, 4)
    assert.is_near(50, shot.requestedDistance, 1e-8)
    near(point(16.1, 0, 20.547), shot.salvo.target)
  end)

  it("鱼雷从船心水线下沿船头直行 60 米，拖动目标的高度不改变深度", function()
    local ship = ship_stats.resolve({})
    local source = pose(90)
    source.position = point(5, 3, -2)
    local salvo = ballistics.project(ship, source, tap("torpedo"), 1).salvo
    assert.are.equal("bow", salvo.side)
    assert.are.same({ 1 }, salvo.inFlight)
    assert.are.equal(3, salvo.duration)
    near(point(5, 2.5, -2), salvo.origin)
    near(point(35, 2.5, -2), ballistics.sample(salvo, 1, 2.5))
    near(point(65, 2.5, -2), salvo.target)
    local aim = { weapon = "torpedo", aimMode = "drag", target = point(5, 50, 18) }
    local aimed = ballistics.project(ship, source, aim, 2).salvo
    assert.are.equal(1, aimed.duration)
    near(point(5, 2.5, 18), aimed.target)
  end)

  it("七阶三层炮从船头到船尾依次编号，十杀缩放炮位，弹速和射程不变", function()
    local ship = ship_stats.resolve({ level = 18, skills = { 27, 28, 29, 30, 31, 32 } })
    local source = pose(0)
    source.scale = 1.1447142425533319
    local salvo = ballistics.project(ship, source, tap("cannon"), 0).salvo
    assert.are.equal(18, #salvo.inFlight)
    assert.are.equal(1.25, salvo.duration)
    -- 七阶基础舰横距 1.121 米，十杀每轴缩放 ∛1.5。
    near(point(1.2832246659, 0.3731768431, 1.5653967267), salvo.origin)
    near(point(1.2832246659, 0.9455339643, 1.5653967267), ballistics.sample(salvo, 7, 0))
    near(point(1.2832246659, 1.5178910856, -1.5653967267), ballistics.sample(salvo, 18, 0))
    near(point(1.2832246659, 1.1447142426, 23.4346032733), ballistics.sample(salvo, 18, 1.25))
  end)

  it("五阶左右双管随船旋转，换肤的鱼雷伤害独立于水下平行轨迹", function()
    local profile = { level = 12, skills = { 27, 28, 29, 30 } }
    local source = pose(270)
    local shot = ballistics.project(ship_stats.resolve(profile), source, tap("torpedo"), 0)
    profile.skinKey = "skin_07"
    local changed = ballistics.project(ship_stats.resolve(profile), source, tap("torpedo"), 0)
    assert.are.same({ 100, 120 }, { shot.damage, changed.damage })
    assert.are.same(shot.salvo, changed.salvo)
    assert.are.same({ 1, 2 }, shot.salvo.inFlight)
    near(point(0, -0.5, 0.5), shot.salvo.origin)
    near(point(0, -0.5, -0.5), ballistics.sample(shot.salvo, 2, 0))
    near(point(-60, -0.5, 0.5), shot.salvo.target)
    near(point(-60, -0.5, -0.5), ballistics.sample(shot.salvo, 2, 3))
  end)

  it("各皮肤复用同阶炮位，拖动方向带微小长度误差时仍按比例射击，旧快照可独立回放", function()
    local profile = { level = 2, skills = { 10 }, ammoId = 2 }
    local source = pose(0)
    local aim = { weapon = "cannon", aimMode = "drag", direction = { x = 1.0002, z = 0 }, rangeFraction = 1 }
    local first = ballistics.project(ship_stats.resolve(profile), source, aim, 7)
    for id = 1, 10 do
      profile.skinKey = string.format("skin_%02d", id)
      local changed = ballistics.project(ship_stats.resolve(profile), source, aim, 7)
      assert.are.same(first.salvo, changed.salvo)
    end
    profile.ammoId = 1
    profile.skills[2] = 19
    local nextShot = ballistics.project(ship_stats.resolve(profile), source, aim, 13)
    assert.are.same({ 40, 18 }, { nextShot.damage, nextShot.readyAt })
    assert.are.same({ 80, 13, "solid" }, { first.damage, first.readyAt, first.salvo.ammo })
    near(point(26.1, 0, 0.547), ballistics.sample(first.salvo, 1, 8.25))
    near(point(13.6, 4.16, -0.547), ballistics.sample(first.salvo, 3, 7.625))
  end)

  it("拖动缺少有效方向或射程比例越界时不投射", function()
    local ship = ship_stats.resolve({})
    local aim = { weapon = "cannon", aimMode = "drag", direction = { x = 0, z = 0 }, rangeFraction = 1 }
    assert.is_nil(ballistics.project(ship, pose(0), aim, 1))
    aim.direction = { x = 1, z = 0 }
    aim.rangeFraction = -0.1
    assert.is_nil(ballistics.project(ship, pose(0), aim, 1))
    aim.rangeFraction = 1.1
    assert.is_nil(ballistics.project(ship, pose(0), aim, 1))
    aim.rangeFraction = 1
    aim.direction = nil
    assert.is_nil(ballistics.project(ship, pose(0), aim, 1))
  end)
end)
