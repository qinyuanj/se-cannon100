local route_config = require("common.domain.route_config")
local scene_config = require("common.domain.scene_config")
local autonomous_bot = require("server.rules.autonomous_bot")

local scene = scene_config.get_scene()
local approach = route_config.get_approach()

local function distance(a, b)
  return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

local function segment_distance(point, a, b)
  local dx, dz = b.x - a.x, b.z - a.z
  local lengthSquared = dx * dx + dz * dz
  local ratio = 0
  if lengthSquared > 0 then
    ratio = math.max(0, math.min(1, ((point.x - a.x) * dx + (point.z - a.z) * dz) / lengthSquared))
  end
  local x, z = a.x + dx * ratio, a.z + dz * ratio
  return math.sqrt((point.x - x) ^ 2 + (point.z - z) ^ 2)
end

local function assert_segments_clear(points, obstacles, firstPair)
  for index = firstPair, #points - 1 do
    for _, obstacle in ipairs(obstacles) do
      local gap = segment_distance(obstacle, points[index], points[index + 1])
      assert.is_true(
        gap >= obstacle.radius - 1e-6,
        string.format("segment %d->%d crosses %s: %.4f < %.4f", index, index + 1,
          obstacle.name, gap, obstacle.radius)
      )
    end
  end
end

local function ready_combat(cooldown)
  return {
    hp = 500,
    maxHp = 500,
    cooldowns = { cannon = cooldown or 0 },
    growth = { level = 1, experience = 0, balance = 0, skills = { 10 }, choices = {} },
  }
end

local function pose_at(x, z, headingDeg, baseSpeed)
  return {
    position = { x = x, y = 0, z = z },
    headingDeg = headingDeg or 0,
    baseSpeed = baseSpeed or 10,
    isMoving = false,
  }
end

local function chest_object(id, position)
  return {
    kind = "pickup",
    id = id or "test:chest:1:1",
    item = "chest",
    batch = 1,
    position = position or { x = 150, y = 1.2, z = 150 },
  }
end

local function bottle_object(id, x, z)
  return {
    kind = "pickup",
    id = id or "test:bottle:1",
    item = "bottle",
    batch = 1,
    position = { x = x or 180, y = 0, z = z or 100 },
  }
end

local function snapshot(fields)
  local value = {
    scene = scene,
    pose = fields.pose,
    combat = fields.combat or ready_combat(),
    voyageId = fields.voyageId or "voyage-bot",
    objects = fields.objects or {},
    enemies = fields.enemies or {},
    now = fields.now or 0,
  }
  return value
end

describe("server.rules.autonomous_bot 射界与航线", function()
  it("基准炮口反推船心后仅保留甲乙两处畅通射位，穿树干的遮挡点被排除", function()
    local candidates = autonomous_bot.safe_shot_candidates(scene, ready_combat(0), 0)
    assert.are.equal(2, #candidates)
    assert.are.equal("1:right", candidates[1].key)
    assert.are.equal("2:left", candidates[2].key)
    assert.is_near(133.9, candidates[1].center.x, 1e-6)
    assert.is_near(134.453, candidates[1].center.z, 1e-6)
    assert.is_near(166.1, candidates[2].center.x, 1e-6)
    assert.is_near(134.453, candidates[2].center.z, 1e-6)
    assert.are.equal(0, candidates[1].headingDeg)
    assert.are.equal(0, candidates[2].headingDeg)
    assert.is_true(candidates[1].clearance > 2.12)
    assert.is_true(candidates[2].clearance > 2.12)
    for _, candidate in ipairs(candidates) do
      assert.are_not.equal(3, candidate.shotIndex)
    end
  end)

  it("从港口安全圈内侧出发先沿径向出圈，离圈后的折线不切入岛岸或港口安全圈", function()
    local start = { x = approach[5].x, z = approach[5].z }
    local goal = { x = 166.1, z = 124.453 }
    local route, reason = autonomous_bot.plan_route(start, goal, scene)
    assert.is_nil(reason)
    assert.is_true(#route >= 2)
    assert.is_near(goal.x, route[#route].x, 1e-6)
    assert.is_near(goal.z, route[#route].z, 1e-6)
    local harborObstacle
    for _, obstacle in ipairs(autonomous_bot.build_obstacles(scene)) do
      if obstacle.name == "harbor" then
        harborObstacle = obstacle
      end
    end
    local expectedRing = harborObstacle.radius / math.cos(math.pi / autonomous_bot.LIMITS.RING_NODE_COUNT)
      + 0.05
    assert.is_near(expectedRing, distance(route[1], harborObstacle), 1e-6)
    local radialLength = distance(start, harborObstacle)
    assert.is_near(
      (start.x - harborObstacle.x) / radialLength,
      (route[1].x - harborObstacle.x) / expectedRing,
      1e-6
    )
    assert.is_near(
      (start.z - harborObstacle.z) / radialLength,
      (route[1].z - harborObstacle.z) / expectedRing,
      1e-6
    )
    local points = {}
    for _, waypoint in ipairs(route) do
      points[#points + 1] = waypoint
    end
    assert_segments_clear(points, autonomous_bot.build_obstacles(scene), 1)
  end)

  it("穿过西北门后直接从 sixth 检查点驶向宝箱射位预备点，不绕行 A8 后续检查点", function()
    local start = { x = approach[6].x, z = approach[6].z }
    local goal = { x = 166.1, z = 124.453 }
    local route, reason = autonomous_bot.plan_route(start, goal, scene)
    assert.is_nil(reason)
    assert.are.equal(1, #route)
    assert.is_near(goal.x, route[1].x, 1e-6)
    assert.is_near(goal.z, route[1].z, 1e-6)
    assert_segments_clear({ start, route[1] }, autonomous_bot.build_obstacles(scene), 1)
  end)

  it("从岛内射位离开时先沿径向退出安全圈，再绕开两处障碍驶向远侧漂流瓶", function()
    local start = { x = 166.1, z = 134.453 }
    local goal = { x = 200, z = -50 }
    local route, reason = autonomous_bot.plan_route(start, goal, scene)
    assert.is_nil(reason)
    assert.is_true(#route >= 2)
    local first = route[1]
    local islandRadius = autonomous_bot.LIMITS.ISLAND_NAV_RADIUS_METERS
    local expectedRing = islandRadius / math.cos(math.pi / autonomous_bot.LIMITS.RING_NODE_COUNT) + 0.05
    assert.is_near(expectedRing, distance(first, scene.island.center), 1e-6)
    local radialX = (start.x - scene.island.center.x) / distance(start, scene.island.center)
    local radialZ = (start.z - scene.island.center.z) / distance(start, scene.island.center)
    assert.is_near(radialX, (first.x - scene.island.center.x) / expectedRing, 1e-6)
    assert.is_near(radialZ, (first.z - scene.island.center.z) / expectedRing, 1e-6)
    assert.is_near(goal.x, route[#route].x, 1e-6)
    assert.is_near(goal.z, route[#route].z, 1e-6)
    local points = { first }
    for index = 2, #route do
      points[#points + 1] = route[index]
    end
    assert_segments_clear(points, autonomous_bot.build_obstacles(scene), 1)
  end)
end)

describe("server.rules.autonomous_bot 行为状态机", function()
  it("依次覆盖出港、直击宝箱、拾瓶、追击交火、阵亡等待与普通复活后再出港", function()
    local state = autonomous_bot.new()
    local now = 10
    local objects = { [chest_object().id] = chest_object() }
    local current = snapshot({
      now = now,
      pose = pose_at(193.5, 0, 0),
      objects = objects,
    })

    local plan = autonomous_bot.step(state, current, now)
    assert.are.equal("departing", plan.phase)
    assert.are.equal("turn", plan.action)
    assert.are.equal("east_berth_bypass", plan.reason)
    assert.are.equal(0, plan.dirX)
    assert.are.equal(1, plan.dirZ)
    current.pose = pose_at(193.5, approach[2].z, 0)
    plan = autonomous_bot.step(state, current, now + 0.5)
    assert.are.equal("departing", plan.phase)
    assert.is_true(plan.dirX < 0)
    assert.is_near(0, plan.dirZ, 1e-6)
    for leg = 2, autonomous_bot.LIMITS.DEPART_LEG_COUNT do
      current.pose = pose_at(approach[leg].x, approach[leg].z, 0)
      plan = autonomous_bot.step(state, current, now + leg)
    end
    assert.are.equal("sailing_chest", plan.phase)
    assert.are.equal("chest", plan.targetKind)
    assert.are.equal(chest_object().id, plan.targetId)
    assert.are.equal(2, plan.shotIndex)
    assert.are.equal("left", plan.shotSide)
    assert.are.equal("turn", plan.action)

    current.now = 20
    current.pose = pose_at(166.1, 124.453, 0)
    plan = autonomous_bot.step(state, current, 20)
    assert.are.equal("aligning_chest", plan.phase)
    assert.are.equal("turn", plan.action)
    assert.are.equal(0, plan.dirX)
    assert.are.equal(1, plan.dirZ)
    assert.is_near(10, plan.remaining, 1e-6)

    current.now = 21
    current.pose = pose_at(166.1, 134.453, 0)
    plan = autonomous_bot.step(state, current, 21)
    assert.are.equal("firing_chest", plan.phase)
    assert.are.equal("fire", plan.action)
    assert.are.equal("cannon", plan.intent.weapon)
    assert.are.equal("drag", plan.intent.aimMode)
    assert.are.same({ x = 150, y = 1.2, z = 150 }, plan.intent.target)

    current.combat.cooldowns.cannon = 27
    plan = autonomous_bot.step(state, current, 22)
    assert.are.equal("reloading_chest", plan.phase)
    assert.are.equal("stop", plan.action)
    assert.are.equal("cooldown", plan.reason)
    assert.is_near(5, plan.cooldownRemaining, 1e-6)

    objects = { [bottle_object().id] = bottle_object("test:bottle:1", 180, 100) }
    current.objects = objects
    current.now = 23
    plan = autonomous_bot.step(state, current, 23)
    assert.are.equal("sailing_bottle", plan.phase)
    assert.are.equal("bottle", plan.targetKind)
    assert.are.equal("turn", plan.action)

    current.enemies = {
      {
        voyageId = "voyage-player",
        position = { x = 180, y = 0, z = 118 },
        headingDeg = 0,
        hp = 500,
        isMoving = false,
      },
    }
    current.now = 28
    current.combat.cooldowns.cannon = 0
    plan = autonomous_bot.step(state, current, 28)
    assert.are.equal("chasing_enemy", plan.phase)
    assert.are.equal("enemy", plan.targetKind)
    assert.are.equal("voyage-player", plan.targetId)

    current.enemies[1].position = { x = 174, y = 0, z = 134 }
    plan = autonomous_bot.step(state, current, 29)
    assert.are.equal("firing_enemy", plan.phase)
    assert.are.equal("fire", plan.action)
    assert.are.equal("enemy", plan.targetKind)
    assert.are.equal(0, plan.intent.target.y)

    current.combat.hp = 0
    current.combat.death = { id = "death-1", reviveAt = 44 }
    current.now = 30
    plan = autonomous_bot.step(state, current, 30)
    assert.are.equal("dead_waiting", plan.phase)
    assert.are.equal("wait", plan.action)
    assert.are.equal("waiting_normal_revival", plan.reason)
    assert.are.equal("death-1", plan.deathId)
    assert.are.equal(1, state.deathCount)
    assert.is_true(state.pendingRespawn)

    current.voyageId = "voyage-bot-2"
    current.combat = ready_combat()
    current.enemies = {}
    current.objects = objects
    current.pose = pose_at(193.5, 0, 0)
    current.now = 45
    plan = autonomous_bot.step(state, current, 45)
    assert.are.equal("departing", plan.phase)
    assert.are.equal("turn", plan.action)
    assert.are.equal("voyage-bot-2", plan.voyageId)
    assert.are.equal(1, state.respawnCount)
    assert.are.equal(2, state.spawnCount)
    assert.is_false(state.pendingRespawn)
  end)

  it("自主对位时先消除横向误差，不能以偏出射位的航线直行", function()
    local chest = chest_object()
    local current = snapshot({ pose = pose_at(166.18, 124.453, 0), objects = { [chest.id] = chest } })
    local plan = autonomous_bot.step(autonomous_bot.new(), current, 1)
    assert.are.equal("turn", plan.action)
    assert.is_true(plan.dirX < 0)
  end)

  it("自主追击遇护盾先解除锁定，护盾截止时再开火", function()
    local state = autonomous_bot.new()
    local enemy = { voyageId = "target", hp = 500, position = { x = 120, y = 0, z = 100 } }
    local current = snapshot({ pose = pose_at(110, 100, 90), enemies = { enemy } })
    assert.are.equal("fire", autonomous_bot.step(state, current, 1).action)
    enemy.shieldUntil = 8
    assert.are_not.equal("fire", autonomous_bot.step(state, current, 7.99).action)
    assert.is_nil(state.enemyVoyageId)
    assert.are.equal("fire", autonomous_bot.step(state, current, 8).action)
  end)

  it("首次技能尚未选定时只等待，不提交操控或开火", function()
    local state = autonomous_bot.new()
    local current = snapshot({
      pose = pose_at(193.5, 0, 0),
      combat = {
        hp = 500,
        maxHp = 500,
        cooldowns = { cannon = 0 },
        growth = { level = 1, experience = 0, balance = 0, skills = {}, choices = { 2, 6, 19 } },
      },
    })
    local plan = autonomous_bot.step(state, current, 1)
    assert.are.equal("awaiting_skill", plan.phase)
    assert.are.equal("wait", plan.action)
    assert.are.equal("first_choice_pending", plan.reason)
    assert.is_nil(plan.intent)
  end)

  it("交战半径设为零时保持寻宝拾瓶，港内玩家船不作为可攻击目标", function()
    local state = autonomous_bot.new({ engageRadius = 0 })
    local bottle = bottle_object("test:bottle:2", 180, 100)
    local current = snapshot({
      pose = pose_at(166.1, 134.453, 0),
      objects = { [bottle.id] = bottle },
      enemies = {
        {
          voyageId = "voyage-player",
          position = { x = 170, y = 0, z = 130 },
          headingDeg = 0,
          hp = 500,
          isMoving = false,
        },
      },
    })
    local plan = autonomous_bot.step(state, current, 1)
    assert.are.equal("sailing_bottle", plan.phase)
    assert.are.equal("bottle", plan.targetKind)

    autonomous_bot.set_options(state, { engageRadius = 70 })
    current.enemies[1].position = { x = 187.5, y = 0, z = 0 }
    plan = autonomous_bot.step(state, current, 2)
    assert.are.equal("sailing_bottle", plan.phase)
    assert.is_nil(state.enemyVoyageId)
  end)
end)
