-- 服务端本地机器人自主决策状态机（纯 Lua，零引擎依赖）。
-- 只读取权威位姿、战斗状态与海域对象，输出操控或武器意图；不直接改血、瞬移、发奖或记账。
local constants = require("common.core.constants")
local route_config = require("common.domain.route_config")
local ballistics = require("common.domain.ballistics")
local combat_protocol = require("common.protocol.combat_protocol")
local geometry = require("server.rules.combat_geometry")
local ship_stats = require("common.domain.ship_stats")
local weapons = require("common.domain.weapons")
local continuous_effects = require("server.rules.continuous_effects")

local autonomous_bot = {}

autonomous_bot.PHASES = {
  WAITING = "waiting",
  AWAITING_SKILL = "awaiting_skill",
  DEPARTING = "departing",
  SAILING_CHEST = "sailing_chest",
  ALIGNING_CHEST = "aligning_chest",
  FIRING_CHEST = "firing_chest",
  RELOADING_CHEST = "reloading_chest",
  SAILING_BOTTLE = "sailing_bottle",
  CHASING_ENEMY = "chasing_enemy",
  FIRING_ENEMY = "firing_enemy",
  RELOADING_ENEMY = "reloading_enemy",
  HOLDING = "holding",
  DEAD_WAITING = "dead_waiting",
  CANCELLED = "cancelled",
}

autonomous_bot.DEFAULTS = {
  engageRadius = 70,
  disengageRadius = 90,
  fireRange = 16,
}

autonomous_bot.LIMITS = {
  -- get_approach()[5] 已穿出西北门；其后两点属于 A8 绕岛线，不用于争宝自主出港。
  DEPART_LEG_COUNT = 5,
  WAYPOINT_TOLERANCE_METERS = 0.25,
  DEPART_TOLERANCE_METERS = 0.25,
  SPOT_TOLERANCE_METERS = 0.05,
  STAGING_RUN_METERS = 10,
  NORTH_HEADING_TOLERANCE_DEG = 0.75,
  TREE_LANE_MIN_CLEARANCE_METERS = 1.5,
  RING_NODE_COUNT = 24,
  ISLAND_NAV_RADIUS_METERS = route_config.ISLAND_APPROX_RADIUS_METERS
    + constants.SHIP_COLLISION_RADIUS + 1.5,
  HARBOR_NAV_RADIUS_METERS = 33,
}

local EPSILON = 1e-9

local function finite(value)
  return type(value) == "number" and value == value
    and value ~= math.huge and value ~= -math.huge
end

local function point_valid(point)
  return type(point) == "table" and finite(point.x) and finite(point.z)
end

local function pose_valid(pose)
  return type(pose) == "table" and point_valid(pose.position) and finite(pose.headingDeg)
end

local function copy_point(point, fallbackY)
  return {
    x = point.x,
    y = finite(point.y) and point.y or (fallbackY or 0),
    z = point.z,
  }
end

local function distance_2d(first, second)
  local dx, dz = second.x - first.x, second.z - first.z
  return math.sqrt(dx * dx + dz * dz)
end

local function angle_delta(fromDeg, toDeg)
  local delta = (toDeg - fromDeg) % 360
  if delta > 180 then
    delta = delta - 360
  end
  return delta
end

local function clamp(value, minimum, maximum)
  return math.max(minimum, math.min(maximum, value))
end

-- 武器最大射程由当前绑定的 Lv1 火炮行决定；自主策略只使用默认火炮。
local function weapon_range_cap()
  local shot = weapons.snapshot(ship_stats.resolve({}), "cannon", 0)
  return shot and shot.range or 25
end

local function normalize_options(current, incoming)
  local source = type(incoming) == "table" and incoming or {}
  if finite(source.engageRadius) and source.engageRadius >= 0 then
    current.engageRadius = source.engageRadius
    current.disengageRadius = math.max(
      source.engageRadius * 1.25,
      source.engageRadius + 20
    )
  end
  if finite(source.disengageRadius) and source.disengageRadius >= current.engageRadius then
    current.disengageRadius = source.disengageRadius
  end
  if finite(source.fireRange) and source.fireRange > 0 then
    current.fireRange = math.min(source.fireRange, weapon_range_cap())
  end
  return current
end

function autonomous_bot.new(options)
  local resolved = normalize_options({
    engageRadius = autonomous_bot.DEFAULTS.engageRadius,
    disengageRadius = autonomous_bot.DEFAULTS.disengageRadius,
    fireRange = autonomous_bot.DEFAULTS.fireRange,
  }, options)
  return {
    phase = autonomous_bot.PHASES.WAITING,
    reason = nil,
    options = resolved,
    voyageId = nil,
    harborLeg = nil,
  harborDetour = nil,
    chestId = nil,
    stagedChestKey = nil,
    alignedChestKey = nil,
    bottleId = nil,
    enemyVoyageId = nil,
    deathId = nil,
    pendingRespawn = false,
    spawnCount = 0,
    respawnCount = 0,
    lastRespawnAtSeconds = nil,
    deathCount = 0,
    lastDeathAtSeconds = nil,
  }
end

function autonomous_bot.set_options(state, options)
  assert(type(state) == "table", "state required")
  return normalize_options(state.options, options)
end

function autonomous_bot.cancel(state, reason)
  if type(state) ~= "table" then
    return
  end
  state.phase = autonomous_bot.PHASES.CANCELLED
  state.reason = reason or "cancelled"
end

-- ---------------------------------------------------------------------------
-- 安全航线：只绕开岛岸与港口外环，不改变任何权威位置。
-- ---------------------------------------------------------------------------

local function harbor_center(harbor)
  if type(harbor) ~= "table" then
    return nil
  end
  if point_valid(harbor.center) then
    return harbor.center
  end
  local boundary = harbor.boundary
  if type(boundary) ~= "table" or #boundary == 0 then
    return nil
  end
  local x, z = 0, 0
  for index = 1, #boundary do
    x, z = x + boundary[index].x, z + boundary[index].z
  end
  return { x = x / #boundary, z = z / #boundary }
end

local function island_center(scene)
  local island = type(scene) == "table" and scene.island or nil
  if type(island) ~= "table" then
    return nil
  end
  if point_valid(island.center) then
    return island.center
  end
  if finite(island.x) and finite(island.z) then
    return { x = island.x, z = island.z }
  end
  return nil
end

function autonomous_bot.build_obstacles(scene)
  local obstacles = {}
  if scene and scene.harbors and scene.islands then
    for _, island in ipairs(scene.islands) do
      obstacles[#obstacles + 1] = { name = island.id, x = island.center.x, z = island.center.z,
        radius = autonomous_bot.LIMITS.ISLAND_NAV_RADIUS_METERS }
    end
    for _, harbor in ipairs(scene.harbors) do
      obstacles[#obstacles + 1] = { name = harbor.id, x = harbor.center.x, z = harbor.center.z,
        radius = autonomous_bot.LIMITS.HARBOR_NAV_RADIUS_METERS }
    end
    return obstacles
  end
  local island = island_center(scene)
  if island then
    obstacles[#obstacles + 1] = {
      name = "island",
      x = island.x,
      z = island.z,
      radius = autonomous_bot.LIMITS.ISLAND_NAV_RADIUS_METERS,
    }
  end
  local harbor = type(scene) == "table" and harbor_center(scene.harbor) or nil
  if harbor then
    obstacles[#obstacles + 1] = {
      name = "harbor",
      x = harbor.x,
      z = harbor.z,
      radius = autonomous_bot.LIMITS.HARBOR_NAV_RADIUS_METERS,
    }
  end
  return obstacles
end

local function point_segment_distance_squared(point, a, b)
  local dx, dz = b.x - a.x, b.z - a.z
  local lengthSquared = dx * dx + dz * dz
  local ratio = 0
  if lengthSquared > EPSILON * EPSILON then
    ratio = ((point.x - a.x) * dx + (point.z - a.z) * dz) / lengthSquared
    ratio = clamp(ratio, 0, 1)
  end
  local x, z = a.x + dx * ratio, a.z + dz * ratio
  return (point.x - x) ^ 2 + (point.z - z) ^ 2
end

local function segment_clear(a, b, obstacles)
  for index = 1, #obstacles do
    local obstacle = obstacles[index]
    local limit = math.max(0, obstacle.radius - 1e-6)
    if point_segment_distance_squared(obstacle, a, b) < limit * limit then
      return false
    end
  end
  return true
end

local function ring_radius(obstacle)
  local count = autonomous_bot.LIMITS.RING_NODE_COUNT
  return obstacle.radius / math.cos(math.pi / count) + 0.05
end

local function radial_anchor(obstacle, point, fallback)
  local dx, dz = point.x - obstacle.x, point.z - obstacle.z
  local length = math.sqrt(dx * dx + dz * dz)
  if length <= EPSILON then
    dx, dz = fallback.x - obstacle.x, fallback.z - obstacle.z
    length = math.sqrt(dx * dx + dz * dz)
  end
  if length <= EPSILON then
    dx, dz, length = 1, 0, 1
  end
  local radius = ring_radius(obstacle)
  return {
    x = obstacle.x + dx / length * radius,
    z = obstacle.z + dz / length * radius,
  }
end

local function containing_obstacle(point, obstacles)
  for index = 1, #obstacles do
    local obstacle = obstacles[index]
    if distance_2d(point, obstacle) < obstacle.radius - 1e-6 then
      return obstacle
    end
  end
  return nil
end

-- 在圆环离散节点与起终点间做最短路；相邻圆环节点的弦长始终在安全半径外。
function autonomous_bot.plan_route(start, goal, scene)
  if not point_valid(start) or not point_valid(goal) then
    return nil, "invalid_position"
  end
  local obstacles = autonomous_bot.build_obstacles(scene)
  local graphStart = copy_point(start, scene and scene.sea and scene.sea.y)
  local graphGoal = copy_point(goal, scene and scene.sea and scene.sea.y)
  local usesStartAnchor = false
  local usesGoalAnchor = false
  local startObstacle = containing_obstacle(start, obstacles)
  if startObstacle then
    graphStart = radial_anchor(startObstacle, start, goal)
    usesStartAnchor = true
  end
  local goalObstacle = containing_obstacle(goal, obstacles)
  if goalObstacle then
    graphGoal = radial_anchor(goalObstacle, goal, start)
    usesGoalAnchor = true
  end

  local nodes = { graphStart, graphGoal }
  local count = autonomous_bot.LIMITS.RING_NODE_COUNT
  for obstacleIndex = 1, #obstacles do
    local obstacle = obstacles[obstacleIndex]
    local radius = ring_radius(obstacle)
    for index = 0, count - 1 do
      local angle = 2 * math.pi * index / count
      nodes[#nodes + 1] = {
        x = obstacle.x + math.cos(angle) * radius,
        z = obstacle.z + math.sin(angle) * radius,
      }
    end
  end

  local best, previous, visited = {}, {}, {}
  for index = 1, #nodes do
    best[index] = math.huge
  end
  best[1] = 0
  for _ = 1, #nodes do
    local current, currentDistance = nil, math.huge
    for index = 1, #nodes do
      if not visited[index] and best[index] < currentDistance then
        current, currentDistance = index, best[index]
      end
    end
    if not current or current == 2 then
      break
    end
    visited[current] = true
    for candidate = 1, #nodes do
      if not visited[candidate] and candidate ~= current then
        local edge = distance_2d(nodes[current], nodes[candidate])
        if currentDistance + edge < best[candidate]
          and segment_clear(nodes[current], nodes[candidate], obstacles) then
          best[candidate] = currentDistance + edge
          previous[candidate] = current
        end
      end
    end
  end
  if best[2] == math.huge then
    return nil, "no_route"
  end

  local reversed = {}
  local cursor = 2
  while cursor do
    reversed[#reversed + 1] = cursor
    cursor = previous[cursor]
  end
  local indices = {}
  for index = #reversed, 1, -1 do
    indices[#indices + 1] = reversed[index]
  end

  local waypoints = {}
  local seaY = scene and scene.sea and finite(scene.sea.y) and scene.sea.y or 0
  local function append(point)
    local last = #waypoints > 0 and waypoints[#waypoints] or start
    if distance_2d(last, point) > 1e-6 then
      waypoints[#waypoints + 1] = { x = point.x, y = seaY, z = point.z }
    end
  end
  if usesStartAnchor then
    append(graphStart)
  end
  for index = 2, #indices do
    append(nodes[indices[index]])
  end
  if usesGoalAnchor then
    append(goal)
  end
  return waypoints
end

-- ---------------------------------------------------------------------------
-- 宝箱射位：以场景配置的基准炮口投影反推船心，并过滤穿过树干的射界。
-- ---------------------------------------------------------------------------

local function lane_clearance(shot, target, trees)
  local nearest = math.huge
  for index = 1, #trees do
    local tree = trees[index]
    local distance = math.sqrt(point_segment_distance_squared(tree, shot, target))
    if distance < nearest then
      nearest = distance
    end
  end
  return nearest
end

local function muzzle_offsets(combatState, nowSeconds)
  local ship = ship_stats.resolve(combatState or {})
  local originPose = { position = { x = 0, y = 0, z = 0 }, headingDeg = 0 }
  local right = ballistics.project(
    ship,
    originPose,
    { weapon = "cannon", aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1 },
    nowSeconds,
    "autonomous:right"
  )
  local left = ballistics.project(
    ship,
    originPose,
    { weapon = "cannon", aimMode = "drag", direction = { x = -1, z = 0 }, rangeFraction = 1 },
    nowSeconds,
    "autonomous:left"
  )
  if not right or not left then
    return nil
  end
  return {
    range = right.range,
    left = { x = left.salvo.origin.x, z = left.salvo.origin.z },
    right = { x = right.salvo.origin.x, z = right.salvo.origin.z },
  }
end

-- 返回所有经树干水平净距检查的射位；不把被遮挡的 shot3 当作候选。
function autonomous_bot.safe_shot_candidates(scene, combatState, nowSeconds)
  local island = type(scene) == "table" and scene.island or nil
  if type(island) ~= "table" or type(island.shots) ~= "table" or not point_valid(island.chest) then
    return {}
  end
  local offsets = muzzle_offsets(combatState, nowSeconds or 0)
  if not offsets then
    return {}
  end
  local center = island_center(scene)
  local trees = type(island.trees) == "table" and island.trees or {}
  local candidates = {}
  for shotIndex = 1, #island.shots do
    local shot = island.shots[shotIndex]
    if point_valid(shot) then
      local clearance = lane_clearance(shot, island.chest, trees)
      local range = distance_2d(shot, island.chest)
      if clearance >= autonomous_bot.LIMITS.TREE_LANE_MIN_CLEARANCE_METERS
        and range <= offsets.range + EPSILON then
        local bestSide, bestCenter, bestRadial = nil, nil, -1
        for _, side in ipairs({ "left", "right" }) do
          local offset = offsets[side]
          local shipCenter = {
            x = shot.x - offset.x,
            y = scene.sea and scene.sea.y or 0,
            z = shot.z - offset.z,
          }
          local radial = center and distance_2d(shipCenter, center) or 0
          if radial > bestRadial + EPSILON then
            bestSide, bestCenter, bestRadial = side, shipCenter, radial
          end
        end
        candidates[#candidates + 1] = {
          key = tostring(shotIndex) .. ":" .. tostring(bestSide),
          shotIndex = shotIndex,
          side = bestSide,
          center = bestCenter,
          headingDeg = 0,
          clearance = clearance,
          muzzleDistance = range,
        }
      end
    end
  end
  return candidates
end

-- ---------------------------------------------------------------------------
-- 决策与操控输出。
-- ---------------------------------------------------------------------------

local function base_plan(state, snapshot, phase, action, fields)
  local plan = fields or {}
  plan.phase = phase
  plan.action = action
  plan.voyageId = snapshot.voyageId
  plan.now = snapshot.now
  state.phase = phase
  state.reason = plan.reason
  return plan
end

local function target_fields(kind, id)
  return {
    targetKind = kind,
    targetId = id,
  }
end

local function merge(first, second)
  for key, value in pairs(second or {}) do
    first[key] = value
  end
  return first
end

local function turn_for(state, snapshot, waypoint, phase, fields)
  local pose = snapshot.pose
  local dx, dz = waypoint.x - pose.position.x, waypoint.z - pose.position.z
  local remaining = math.sqrt(dx * dx + dz * dz)
  local baseSpeed = finite(pose.baseSpeed) and pose.baseSpeed > 0
    and pose.baseSpeed or constants.SHIP_BASE_SPEED
  local maxStepDistance = baseSpeed * constants.SHIP_MAX_STEP_SECONDS
  local fieldsMerged = merge({
    dirX = dx / remaining,
    dirZ = dz / remaining,
    throttle = math.min(1, remaining / maxStepDistance),
    remaining = remaining,
    waypointX = waypoint.x,
    waypointZ = waypoint.z,
  }, fields)
  return base_plan(state, snapshot, phase, "turn", fieldsMerged)
end

local function drive_direct(state, snapshot, waypoint, phase, fields, tolerance)
  local remaining = distance_2d(snapshot.pose.position, waypoint)
  if remaining <= tolerance then
    return nil, remaining
  end
  return turn_for(state, snapshot, waypoint, phase, fields), remaining
end

local function navigate(state, snapshot, target, phase, fields, finalTolerance)
  local route, reason = autonomous_bot.plan_route(
    snapshot.pose.position,
    target,
    snapshot.scene
  )
  if not route then
    return nil, reason or "no_route"
  end
  local tolerance = finalTolerance or autonomous_bot.LIMITS.WAYPOINT_TOLERANCE_METERS
  for index = 1, #route do
    local waypoint = route[index]
    local limit = index == #route and tolerance
      or autonomous_bot.LIMITS.WAYPOINT_TOLERANCE_METERS
    local remaining = distance_2d(snapshot.pose.position, waypoint)
    if remaining > limit then
      local plan = turn_for(state, snapshot, waypoint, phase, merge(fields, {
        waypointIndex = index,
        waypointCount = #route,
        goalX = target.x,
        goalZ = target.z,
      }))
      return plan
    end
  end
  return nil, "arrived"
end

local function collect_objects(snapshot, item)
  local result = {}
  local objects = type(snapshot.objects) == "table" and snapshot.objects or {}
  for id, object in pairs(objects) do
    if type(object) == "table" and object.kind == "pickup" and object.item == item
      and point_valid(object.position) then
      result[#result + 1] = { object = object, id = tostring(object.id or id) }
    end
  end
  return result
end

local function nearest_object(items, origin, keepId)
  local chosen, chosenDistance = nil, math.huge
  for index = 1, #items do
    local item = items[index]
    if item.id == keepId then
      return item
    end
    local distance = distance_2d(origin, item.object.position)
    if distance < chosenDistance - EPSILON
      or (math.abs(distance - chosenDistance) <= EPSILON
        and (not chosen or item.id < chosen.id)) then
      chosen, chosenDistance = item, distance
    end
  end
  return chosen
end

local function enemy_list(snapshot)
  local scene = snapshot.scene
  local function attackable(enemy)
    return type(enemy) == "table" and (not enemy.voyageId or enemy.voyageId ~= snapshot.voyageId)
      and (enemy.hp or 1) > 0 and point_valid(enemy.position)
      and not continuous_effects.is_shielded(enemy, snapshot.now)
      and not (scene and geometry.in_harbor(scene, enemy.position))
  end
  if type(snapshot.enemies) == "table" then
    local list = {}
    for index = 1, #snapshot.enemies do
      local enemy = snapshot.enemies[index]
      if attackable(enemy) then
        list[#list + 1] = enemy
      end
    end
    return list
  end
  local list = {}
  local objects = type(snapshot.objects) == "table" and snapshot.objects or {}
  for id, object in pairs(objects) do
    if type(object) == "table" and object.kind == "ship" and id ~= snapshot.voyageId
      and (object.hp or 1) > 0 and point_valid(object.position) then
      local enemy = {
        voyageId = tostring(id),
        position = object.position,
        headingDeg = 0,
        hp = object.hp,
        shieldUntil = object.shieldUntil,
        isMoving = false,
      }
      if attackable(enemy) then
        list[#list + 1] = enemy
      end
    end
  end
  return list
end

local function select_enemy(state, snapshot)
  local enemies = enemy_list(snapshot)
  local options = state.options
  if options.engageRadius <= 0 or #enemies == 0 then
    state.enemyVoyageId = nil
    return nil, enemies
  end
  local origin = snapshot.pose.position
  local locked = nil
  for index = 1, #enemies do
    if enemies[index].voyageId == state.enemyVoyageId then
      locked = enemies[index]
      break
    end
  end
  if locked and distance_2d(origin, locked.position) <= options.disengageRadius then
    return locked, enemies
  end
  local chosen, chosenDistance = nil, math.huge
  for index = 1, #enemies do
    local enemy = enemies[index]
    local distance = distance_2d(origin, enemy.position)
    if distance <= options.engageRadius
      and (distance < chosenDistance - EPSILON
        or (math.abs(distance - chosenDistance) <= EPSILON
          and (not chosen or tostring(enemy.voyageId) < tostring(chosen.voyageId)))) then
      chosen, chosenDistance = enemy, distance
    end
  end
  state.enemyVoyageId = chosen and chosen.voyageId or nil
  return chosen, enemies
end

local function predict_aim(snapshot, enemy, nowSeconds)
  local combatState = snapshot.combat or {}
  local ship = ship_stats.resolve(combatState)
  local shot = weapons.snapshot(ship, "cannon", nowSeconds)
  if not shot then
    return nil, "weapon_unavailable"
  end
  local origin = snapshot.pose.position
  local speed = 0
  local heading = finite(enemy.headingDeg) and enemy.headingDeg or 0
  local dirX = finite(enemy.moveDirX) and enemy.moveDirX or math.sin(math.rad(heading))
  local dirZ = finite(enemy.moveDirZ) and enemy.moveDirZ or math.cos(math.rad(heading))
  if enemy.isMoving == true then
    local baseSpeed = finite(enemy.baseSpeed) and enemy.baseSpeed > 0
      and enemy.baseSpeed or constants.SHIP_BASE_SPEED
    local throttle = finite(enemy.throttle) and clamp(enemy.throttle, 0, 1) or 1
    speed = baseSpeed * throttle
  end
  local flightTime = distance_2d(origin, enemy.position) / shot.speed
  for _ = 1, 4 do
    local predicted = {
      x = enemy.position.x + dirX * speed * flightTime,
      z = enemy.position.z + dirZ * speed * flightTime,
    }
    flightTime = distance_2d(origin, predicted) / shot.speed
  end
  local target = {
    x = enemy.position.x + dirX * speed * flightTime,
    y = snapshot.scene and snapshot.scene.sea and snapshot.scene.sea.y or 0,
    z = enemy.position.z + dirZ * speed * flightTime,
  }
  local aimDistance = distance_2d(origin, target)
  -- 炮口相对船心最远约 1.2 米，留 2 米余量保证正式火控按射程截断前仍指向预测点。
  if aimDistance + 2 > shot.range then
    return nil, "out_of_intercept_range"
  end
  return {
    target = target,
    aimDistance = aimDistance,
    flightTime = flightTime,
    enemyDistance = distance_2d(origin, enemy.position),
    range = shot.range,
  }, nil
end

local function cooldown_until(combatState)
  local cooldown = combatState and combatState.cooldowns and combatState.cooldowns.cannon or nil
  return finite(cooldown) and cooldown or 0
end

local function step_enemy(state, snapshot, enemy, nowSeconds)
  local fields = target_fields("enemy", enemy.voyageId)
  fields.enemyHp = enemy.hp
  fields.headingDeg = snapshot.pose.headingDeg
  local distance = distance_2d(snapshot.pose.position, enemy.position)
  fields.enemyDistance = distance
  if distance <= state.options.fireRange then
    local predicted, aimReason = predict_aim(snapshot, enemy, nowSeconds)
    if predicted then
      fields.aimDistance = predicted.aimDistance
      fields.flightTime = predicted.flightTime
      local deadline = cooldown_until(snapshot.combat)
      if deadline > nowSeconds then
        fields.reason = "cooldown"
        fields.cooldownRemaining = deadline - nowSeconds
        return base_plan(
          state,
          snapshot,
          autonomous_bot.PHASES.RELOADING_ENEMY,
          "stop",
          fields
        )
      end
      fields.intent = {
        weapon = "cannon",
        aimMode = "drag",
        target = predicted.target,
      }
      fields.reason = "fire_ready"
      return base_plan(
        state,
        snapshot,
        autonomous_bot.PHASES.FIRING_ENEMY,
        "fire",
        fields
      )
    end
    fields.aimReason = aimReason
  end
  local plan, routeReason = navigate(
    state,
    snapshot,
    enemy.position,
    autonomous_bot.PHASES.CHASING_ENEMY,
    fields,
    autonomous_bot.LIMITS.WAYPOINT_TOLERANCE_METERS
  )
  if plan then
    plan.reason = "chase"
    return plan
  end
  if routeReason == "arrived" then
    fields.reason = "enemy_too_close_for_intercept"
    return base_plan(state, snapshot, autonomous_bot.PHASES.CHASING_ENEMY, "stop", fields)
  end
  fields.reason = routeReason
  return base_plan(state, snapshot, autonomous_bot.PHASES.HOLDING, "stop", fields)
end

local function choose_chest_shot(candidates, origin)
  local chosen, chosenDistance = nil, math.huge
  for index = 1, #candidates do
    local candidate = candidates[index]
    local staging = {
      x = candidate.center.x,
      z = candidate.center.z - autonomous_bot.LIMITS.STAGING_RUN_METERS,
    }
    local distance = distance_2d(origin, staging)
    if distance < chosenDistance - EPSILON
      or (math.abs(distance - chosenDistance) <= EPSILON
        and (not chosen or candidate.key < chosen.key)) then
      chosen, chosenDistance = candidate, distance
    end
  end
  return chosen
end

local function step_chest(state, snapshot, chest, nowSeconds)
  local fields = target_fields("chest", chest.id)
  local scene = snapshot.scene
  for _, island in ipairs(scene.islands or {}) do
    if island.chest and distance_2d(island.chest, chest.object.position) <= EPSILON then
      scene = { island = island, sea = scene.sea }
      break
    end
  end
  local candidates = autonomous_bot.safe_shot_candidates(scene, snapshot.combat, nowSeconds)
  local candidate = choose_chest_shot(candidates, snapshot.pose.position)
  if not candidate then
    fields.reason = "no_safe_shot"
    return base_plan(state, snapshot, autonomous_bot.PHASES.HOLDING, "stop", fields)
  end
  fields.shotIndex = candidate.shotIndex
  fields.shotSide = candidate.side
  fields.shotClearance = candidate.clearance
  fields.shotX = candidate.center.x
  fields.shotZ = candidate.center.z
  local key = chest.id .. ":" .. candidate.key
  local staging = {
    x = candidate.center.x,
    y = candidate.center.y,
    z = candidate.center.z - autonomous_bot.LIMITS.STAGING_RUN_METERS,
  }
  local runUp = candidate.center.z - snapshot.pose.position.z
  if state.stagedChestKey == key and state.alignedChestKey ~= key
    and (math.abs(snapshot.pose.position.x - staging.x) > autonomous_bot.LIMITS.SPOT_TOLERANCE_METERS
      or runUp < -2
      or runUp > autonomous_bot.LIMITS.STAGING_RUN_METERS + 2) then
    state.stagedChestKey = nil
  end
  if state.alignedChestKey ~= key then
    if state.stagedChestKey ~= key then
      local plan, routeReason = navigate(
        state,
        snapshot,
        staging,
        autonomous_bot.PHASES.SAILING_CHEST,
        fields,
        autonomous_bot.LIMITS.SPOT_TOLERANCE_METERS
      )
      if plan then
        plan.reason = "chest_approach"
        return plan
      end
      if routeReason ~= "arrived" then
        fields.reason = routeReason
        return base_plan(state, snapshot, autonomous_bot.PHASES.HOLDING, "stop", fields)
      end
      state.stagedChestKey = key
    end

    local remainingZ = candidate.center.z - snapshot.pose.position.z
    if remainingZ > autonomous_bot.LIMITS.SPOT_TOLERANCE_METERS then
      local baseSpeed = finite(snapshot.pose.baseSpeed) and snapshot.pose.baseSpeed > 0
        and snapshot.pose.baseSpeed or constants.SHIP_BASE_SPEED
      local maxStepDistance = baseSpeed * constants.SHIP_MAX_STEP_SECONDS
      fields.dirX = 0
      fields.dirZ = 1
      fields.throttle = math.min(1, remainingZ / maxStepDistance)
      fields.remaining = remainingZ
      fields.reason = "north_alignment"
      return base_plan(state, snapshot, autonomous_bot.PHASES.ALIGNING_CHEST, "turn", fields)
    end
    state.alignedChestKey = key
  end

  local headingError = math.abs(angle_delta(snapshot.pose.headingDeg, candidate.headingDeg))
  fields.headingErrorDeg = headingError
  if headingError > autonomous_bot.LIMITS.NORTH_HEADING_TOLERANCE_DEG then
    -- 不原地硬转：清掉已对齐标记，按真实位姿重新绕回预备点，再北向进射位。
    state.alignedChestKey = nil
    state.stagedChestKey = nil
    fields.reason = "heading_not_north_realign"
    return base_plan(state, snapshot, autonomous_bot.PHASES.ALIGNING_CHEST, "stop", fields)
  end
  local offsetX = math.abs(snapshot.pose.position.x - candidate.center.x)
  local offsetZ = math.abs(snapshot.pose.position.z - candidate.center.z)
  if offsetX > autonomous_bot.LIMITS.SPOT_TOLERANCE_METERS + EPSILON
    or offsetZ > autonomous_bot.LIMITS.SPOT_TOLERANCE_METERS + EPSILON then
    state.alignedChestKey = nil
    state.stagedChestKey = nil
    fields.reason = "spot_drifted"
    return base_plan(state, snapshot, autonomous_bot.PHASES.ALIGNING_CHEST, "stop", fields)
  end
  local deadline = cooldown_until(snapshot.combat)
  if deadline > nowSeconds then
    fields.reason = "cooldown"
    fields.cooldownRemaining = deadline - nowSeconds
    return base_plan(
      state,
      snapshot,
      autonomous_bot.PHASES.RELOADING_CHEST,
      "stop",
      fields
    )
  end
  fields.intent = {
    weapon = "cannon",
    aimMode = "drag",
    target = copy_point(chest.object.position, 1.2),
  }
  fields.reason = "fire_ready"
  return base_plan(state, snapshot, autonomous_bot.PHASES.FIRING_CHEST, "fire", fields)
end

local function step_bottle(state, snapshot, bottle)
  local fields = target_fields("bottle", bottle.id)
  local plan, routeReason = navigate(
    state,
    snapshot,
    bottle.object.position,
    autonomous_bot.PHASES.SAILING_BOTTLE,
    fields,
    autonomous_bot.LIMITS.WAYPOINT_TOLERANCE_METERS
  )
  if plan then
    plan.reason = "bottle_approach"
    return plan
  end
  fields.reason = routeReason
  return base_plan(state, snapshot, autonomous_bot.PHASES.SAILING_BOTTLE, "stop", fields)
end

local function departure_route(port, position)
  local center = port.center
  local east, north = position.x > center.x, position.z > center.z
  local gate = port.gates[east and (north and 2 or 3) or (north and 1 or 4)]
  local middle = geometry.gate_center(gate)
  return { middle, { x = 2 * middle.x - center.x, z = 2 * middle.z - center.z } }
end

local function step_departure(state, snapshot, nowSeconds)
  local approach = state.departure or route_config.get_approach()
  local limit = math.min(autonomous_bot.LIMITS.DEPART_LEG_COUNT, #approach)
  if state.harborDetour then
    local waypoint = state.harborDetour
    local fields = {
      harborLeg = 1,
      harborLegCount = #approach,
      goalX = waypoint.x,
      goalZ = waypoint.z,
    }
    local plan = drive_direct(
      state,
      snapshot,
      waypoint,
      autonomous_bot.PHASES.DEPARTING,
      fields,
      autonomous_bot.LIMITS.DEPART_TOLERANCE_METERS
    )
    if plan then
      plan.reason = "east_berth_bypass"
      plan.now = nowSeconds
      return plan
    end
    state.harborDetour = nil
    state.harborLeg = 2
  end
  while state.harborLeg <= limit do
    local waypoint = approach[state.harborLeg]
    local fields = {
      harborLeg = state.harborLeg,
      harborLegCount = #approach,
      goalX = waypoint.x,
      goalZ = waypoint.z,
    }
    local plan = drive_direct(
      state,
      snapshot,
      waypoint,
      autonomous_bot.PHASES.DEPARTING,
      fields,
      autonomous_bot.LIMITS.DEPART_TOLERANCE_METERS
    )
    if plan then
      plan.reason = state.harborLeg <= 4 and "leave_berth" or "through_northwest_gate"
      plan.now = nowSeconds
      return plan
    end
    state.harborLeg = state.harborLeg + 1
  end
  return nil
end

function autonomous_bot.step(state, snapshot, nowSeconds)
  assert(type(state) == "table", "state required")
  assert(type(snapshot) == "table", "snapshot required")
  if state.phase == autonomous_bot.PHASES.CANCELLED then
    return base_plan(state, snapshot, autonomous_bot.PHASES.CANCELLED, "wait", {
      reason = state.reason,
    })
  end
  snapshot.now = finite(nowSeconds) and nowSeconds or (finite(snapshot.now) and snapshot.now or 0)
  local pose = snapshot.pose
  local combatState = type(snapshot.combat) == "table" and snapshot.combat or nil
  local scene = snapshot.scene
  if not pose_valid(pose) or not snapshot.voyageId or not scene then
    return base_plan(state, snapshot, autonomous_bot.PHASES.WAITING, "wait", {
      reason = "bot_not_active",
    })
  end

  if state.voyageId ~= snapshot.voyageId then
    local previousVoyage = state.voyageId
    local approach = route_config.get_approach()
    state.voyageId = snapshot.voyageId
    local port = geometry.harbor_at(scene, pose.position)
    state.departure = port and scene.harbors and departure_route(port, pose.position)
    state.harborLeg = port and 1 or (autonomous_bot.LIMITS.DEPART_LEG_COUNT + 1)
    state.harborDetour = nil
    local harbor = harbor_center(scene.harbor)
    if not state.departure and state.harborLeg == 1 and harbor
      and pose.position.x >= harbor.x - EPSILON and point_valid(approach[2]) then
      -- 东侧泊位正西是另一泊位：先沿本侧北出到第二检查点纬度，再西行并入出港线。
      state.harborDetour = {
        x = pose.position.x,
        y = pose.position.y,
        z = approach[2].z,
      }
    end
    state.chestId = nil
    state.stagedChestKey = nil
    state.alignedChestKey = nil
    state.bottleId = nil
    state.enemyVoyageId = nil
    state.spawnCount = state.spawnCount + 1
    if state.pendingRespawn then
      state.pendingRespawn = false
      state.respawnCount = state.respawnCount + 1
      state.lastRespawnAtSeconds = snapshot.now
    elseif previousVoyage ~= nil then
      -- 同一进场条目重新出船也按新航次从头出港。
      state.respawnCount = state.respawnCount + 1
      state.lastRespawnAtSeconds = snapshot.now
    end
  end

  if combatState and (combatState.death ~= nil or combat_protocol.is_sunk(combatState)) then
    local death = combatState.death or {}
    if not state.pendingRespawn then
      state.pendingRespawn = true
      state.deathCount = state.deathCount + 1
      state.lastDeathAtSeconds = snapshot.now
    end
    state.deathId = death.id or state.deathId
    state.chestId = nil
    state.stagedChestKey = nil
    state.alignedChestKey = nil
    state.bottleId = nil
    state.enemyVoyageId = nil
    return base_plan(state, snapshot, autonomous_bot.PHASES.DEAD_WAITING, "wait", {
      reason = death.paused and "death_paused" or "waiting_normal_revival",
      deathId = state.deathId,
      reviveAt = death.reviveAt,
      hp = combatState.hp,
    })
  end

  if combatState and combat_protocol.needs_first_choice(combatState) then
    return base_plan(state, snapshot, autonomous_bot.PHASES.AWAITING_SKILL, "wait", {
      reason = "first_choice_pending",
      hp = combatState.hp,
    })
  end

  local departure = step_departure(state, snapshot, snapshot.now)
  if departure then
    return departure
  end

  local enemy = select_enemy(state, snapshot)
  if enemy then
    return step_enemy(state, snapshot, enemy, snapshot.now)
  end

  local chest = nearest_object(collect_objects(snapshot, "chest"), pose.position, state.chestId)
  if chest then
    state.chestId = chest.id
    state.bottleId = nil
    return step_chest(state, snapshot, chest, snapshot.now)
  end
  state.chestId = nil
  state.stagedChestKey = nil
  state.alignedChestKey = nil

  local bottle = nearest_object(collect_objects(snapshot, "bottle"), pose.position, state.bottleId)
  if bottle then
    state.bottleId = bottle.id
    return step_bottle(state, snapshot, bottle)
  end
  state.bottleId = nil
  return base_plan(state, snapshot, autonomous_bot.PHASES.HOLDING, "stop", {
    reason = "no_targets",
  })
end

return autonomous_bot
