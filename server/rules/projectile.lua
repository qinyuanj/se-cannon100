local ballistics = require("common.domain.ballistics")
local geometry = require("server.rules.combat_geometry")
local ship_grid = require("server.rules.ship_grid")
local projectile = {}

local SHOT_RADIUS = 0.1
local HULL_PADDING = SHOT_RADIUS + 1e-6
local MAX_SEGMENT = 0.25
local CHEST_SIZE = { x = 1, y = 1, z = 1 }
local TIME_EPSILON = 1e-9

function projectile.valid_target(scene, point)
  if point.y == scene.sea.y then return true end
  for _, island in ipairs(scene.islands or { scene.island }) do
    if island.chest and geometry.hull_distance_squared(point, { position = island.chest, headingDeg = 0 },
      CHEST_SIZE) == 0 then return true end
  end
  return false
end

local function lerp(a, b, t)
  return a + (b - a) * t
end

local function original_pose(ship, ratio)
  return geometry.interpolate_pose(ship.from, ship.to, ratio)
end

local function ship_contact(ship, a, b, startRatio, endRatio)
  local hullSize = ship.hull.size
  local driftRatio = ship.driftRatio
  if ship.driftPose and driftRatio then
    if endRatio <= driftRatio + TIME_EPSILON then
      return geometry.hull_contact(
        a, b, original_pose(ship, startRatio), original_pose(ship, endRatio), hullSize, SHOT_RADIUS
      ), false
    end
    if startRatio >= driftRatio - TIME_EPSILON then
      return geometry.hull_contact(
        a, b, ship.driftPose, ship.driftPose, hullSize, SHOT_RADIUS
      ), true
    end
    local span = endRatio - startRatio
    local split = (driftRatio - startRatio) / span
    local mid = { x = lerp(a.x, b.x, split), y = lerp(a.y, b.y, split), z = lerp(a.z, b.z, split) }
    local firstContact = geometry.hull_contact(
      a, mid, original_pose(ship, startRatio), original_pose(ship, driftRatio), hullSize, SHOT_RADIUS
    )
    if firstContact then return firstContact * split, false end
    local secondContact = geometry.hull_contact(
      mid, b, ship.driftPose, ship.driftPose, hullSize, SHOT_RADIUS
    )
    if secondContact then return split + secondContact * (1 - split), true end
    return nil
  end
  return geometry.hull_contact(
    a, b, original_pose(ship, startRatio), original_pose(ship, endRatio), hullSize, SHOT_RADIUS
  ), false
end

local function first_contact(frame, path, a, b, startRatio, endRatio, startTime, endTime, ignoreChests)
  local harbor = frame.scene.gates and frame.scene or frame.scene.harbor
  local contactCeiling = path.contactCeiling
  if contactCeiling and a.y > contactCeiling and b.y > contactCeiling then
    -- 高于全部候选舰且没有边界、门线或宝箱时，只剩可能高出船顶的地形需要扫掠。
    if not path.nearTerrain then return nil end
    local t, obstacle = frame.sweep(a, b, SHOT_RADIUS)
    if t then return t, "terrain", nil, obstacle end
    return nil
  end
  local best, kind, target, name
  local function consider(t, what, object, obstacle)
    if t and (not best or t < best) then
      best, kind, target, name = t, what, object, obstacle
    end
  end

  -- 同一接触点优先截断力场和地形，避免贴墙目标抢先受击。
  if path.nearGate then
    local gate, gateName = geometry.gate_contact(harbor, a, b)
    consider(gate, "gate", nil, gateName)
  end
  if path.nearBoundary then consider(geometry.sea_exit(frame.scene.sea, a, b), "boundary") end
  if path.nearTerrain then
    local t, obstacle = frame.sweep(a, b, SHOT_RADIUS)
    consider(t, "terrain", nil, obstacle)
  end
  if not ignoreChests then
    for _, chest in ipairs(path.chests) do
      local pose = { position = chest.position, headingDeg = 0 }
      local contact = geometry.hull_contact(a, b, pose, pose, CHEST_SIZE, SHOT_RADIUS)
      if contact then
        local activeFrom = frame.chestActiveFrom and frame.chestActiveFrom[chest.id]
        local contactTime = startTime and endTime and lerp(startTime, endTime, contact) or nil
        if not activeFrom or contactTime == nil or contactTime >= activeFrom - TIME_EPSILON then
          consider(contact, "chest", chest)
        end
      end
    end
  end
  for _, ship in ipairs(path.ships) do
    local reach = ship.hull.reach + SHOT_RADIUS
    if ship.minX <= math.max(a.x, b.x) + reach
      and ship.maxX >= math.min(a.x, b.x) - reach and ship.minZ <= math.max(a.z, b.z) + reach
      and ship.maxZ >= math.min(a.z, b.z) - reach
      and ship.minY <= math.max(a.y, b.y) + HULL_PADDING
      and ship.maxY >= math.min(a.y, b.y) - HULL_PADDING then
      local contact, afterDrift = ship_contact(ship, a, b, startRatio, endRatio)
      if contact then
        local contactRatio = startRatio + (endRatio - startRatio) * contact
        local center = afterDrift and ship.driftPose.position or original_pose(ship, contactRatio).position
        if not geometry.in_harbor(frame.scene, center) then consider(contact, "ship", ship) end
      end
    end
  end
  return best, kind, target, name
end

local function frame_ratio(frame, time)
  if frame.now <= frame.start then return 1 end
  return (time - frame.start) / (frame.now - frame.start)
end

-- 平行弹各层共用基准炮的时刻、抛物线和水平扫掠候选，命中仍按原弹序独立求解。
local function salvo_layout(salvo)
  local offsets = {}
  local minX, maxX, minZ, maxZ = 0, 0, 0, 0
  local topDeck = 0
  for _, index in ipairs(salvo.inFlight) do
    local x, y, z = ballistics.projectile_offset(salvo, index)
    offsets[index] = { x = x, y = y, z = z }
    topDeck = math.max(topDeck, y)
    minX, maxX = math.min(minX, x), math.max(maxX, x)
    minZ, maxZ = math.min(minZ, z), math.max(maxZ, z)
  end
  return {
    offsets = offsets,
    minX = minX,
    maxX = maxX,
    minZ = minZ,
    maxZ = maxZ,
    topDeck = topDeck,
  }
end

local function layout_for(frame, shot)
  local frameLayouts = frame.layouts
  if frameLayouts then
    local layout = frameLayouts[shot]
    if layout then return layout end
    local stateLayouts = frame.state and frame.state.layouts
    layout = stateLayouts and stateLayouts[shot]
    if layout then
      frameLayouts[shot] = layout
      return layout
    end
  end
  local layout = salvo_layout(shot.salvo)
  if frameLayouts then frameLayouts[shot] = layout end
  return layout
end

local function salvo_path(frame, shot)
  local salvo = shot.salvo
  local deadline = salvo.firedAt + salvo.duration
  local start = math.max(salvo.firedAt, frame.start)
  local finish = math.min(deadline, frame.now)
  local layout = layout_for(frame, shot)
  local path = { offsets = layout.offsets, ships = {}, chests = {}, points = {}, activeSteps = {} }
  local minX = layout.minX
  local maxX = layout.maxX
  local minZ = layout.minZ
  local maxZ = layout.maxZ
  local topDeck = layout.topDeck
  local first = ballistics.sample(salvo, 1, start)
  local last = ballistics.sample(salvo, 1, finish)
  first.time, first.ratio = start, frame_ratio(frame, start)
  last.time, last.ratio = finish, frame_ratio(frame, finish)
  if finish >= deadline then path.endpoint = last end
  minX = minX + math.min(first.x, last.x) - HULL_PADDING
  maxX = maxX + math.max(first.x, last.x) + HULL_PADDING
  minZ = minZ + math.min(first.z, last.z) - HULL_PADDING
  maxZ = maxZ + math.max(first.z, last.z) + HULL_PADDING
  local shipsCeiling = -math.huge
  for _, ship in ipairs(ship_grid.query(frame.grid, minX, maxX, minZ, maxZ, 0)) do
    if ship.session.voyageId ~= salvo.voyageId then
      path.ships[#path.ships + 1] = ship
      shipsCeiling = math.max(shipsCeiling, ship.maxY + HULL_PADDING)
    end
  end
  if salvo.weapon == "cannon" then
    for _, chest in ipairs(frame.chests) do
      local p = chest.position
      if p.x >= minX - CHEST_SIZE.x / 2 and p.x <= maxX + CHEST_SIZE.x / 2
        and p.z >= minZ - CHEST_SIZE.z / 2 and p.z <= maxZ + CHEST_SIZE.z / 2 then
        path.chests[#path.chests + 1] = chest
      end
    end
  end
  for _, gate in ipairs(frame.scene.gates or frame.scene.harbor.gates) do
    if minX <= math.max(gate.a.x, gate.b.x) and maxX >= math.min(gate.a.x, gate.b.x)
      and minZ <= math.max(gate.a.z, gate.b.z) and maxZ >= math.min(gate.a.z, gate.b.z) then
      path.nearGate = true
      break
    end
  end
  local sea = frame.scene.sea
  path.nearBoundary = minX <= sea.minX or maxX >= sea.maxX or minZ <= sea.minZ or maxZ >= sea.maxZ
  local nearTerrain = frame.state.nearTerrain
  local arc = salvo.weapon == "cannon" and ballistics.cannon_arc(0.5) or 0
  -- 高度曲线是凹二次函数或直线，窗口内最小值必在首尾端点取得。
  local minY = math.min(first.y, last.y) - SHOT_RADIUS
  local maxY = math.max(salvo.origin.y, salvo.target.y) + arc + topDeck + SHOT_RADIUS
  path.nearTerrain = not nearTerrain or nearTerrain(minX, maxX, minZ, maxZ, minY, maxY)
  local contactCeiling = shipsCeiling
  if path.nearBoundary or path.nearGate or #path.chests > 0 then contactCeiling = math.huge end
  path.contactCeiling = contactCeiling
  -- 基准炮在最低层。只有整段高过全部候选舰且没有其他障碍，才能略过该段。
  -- 地形高度不由船顶上限决定，存在近岛地形时仍需逐段检查扫球结果。
  local ceiling = contactCeiling
  if path.nearTerrain then ceiling = math.huge end
  if math.min(first.y, last.y) > ceiling then return path end
  local distance = (finish - start) * shot.speed
  local steps = math.max(1, math.ceil(distance / MAX_SEGMENT))
  path.points[0] = first
  for step = 1, steps do
    local point = last
    if step < steps then
      local time = lerp(start, finish, step / steps)
      point = ballistics.sample(salvo, 1, time)
      point.time, point.ratio = time, frame_ratio(frame, time)
    end
    path.points[step] = point
    if math.min(point.y, path.points[step - 1].y) <= ceiling then
      path.activeSteps[#path.activeSteps + 1] = step
    end
  end
  return path
end

local function translate(point, offset)
  return { x = point.x + offset.x, y = point.y + offset.y, z = point.z + offset.z }
end

function projectile.trace(frame, shot, index, ignoreChests)
  local path = frame.paths[shot]
  if not path then
    path = salvo_path(frame, shot)
    frame.paths[shot] = path
  end
  local offset = path.offsets[index]
  local previous, a
  for _, step in ipairs(path.activeSteps) do
    local from, to = path.points[step - 1], path.points[step]
    if previous ~= from then a = translate(from, offset) end
    local b = translate(to, offset)
    local u, kind, target, name = first_contact(
      frame, path, a, b, from.ratio, to.ratio, from.time, to.time, ignoreChests
    )
    if u then
      local time = lerp(from.time, to.time, u)
      return {
        shot = shot, index = index, time = time, ratio = frame_ratio(frame, time),
        kind = kind, target = target, obstacle = name,
        position = { x = lerp(a.x, b.x, u), y = lerp(a.y, b.y, u), z = lerp(a.z, b.z, u) },
      }
    end
    previous, a = to, b
  end
  local endpoint = path.endpoint
  if endpoint then
    return {
      shot = shot, index = index, time = endpoint.time, ratio = endpoint.ratio,
      kind = "range", position = translate(endpoint, offset),
    }
  end
end

return projectile
