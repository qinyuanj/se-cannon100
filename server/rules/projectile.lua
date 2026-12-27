local ballistics = require("common.m1.ballistics")
local geometry = require("server.rules.combat_geometry")
local hullSize = require("common.m0.constants").SHIP_HULL_SIZE
local projectile = {}

local SHOT_RADIUS = 0.1
local MAX_SEGMENT = 0.25
local CHEST_SIZE = { x = 1, y = 1, z = 1 }
local HULL_REACH = math.sqrt(hullSize.x ^ 2 + hullSize.z ^ 2) / 2 + SHOT_RADIUS
local TIME_EPSILON = 1e-9

function projectile.valid_target(scene, point)
  if point.y == scene.sea.y then return true end
  local chest = { position = scene.island.chest, headingDeg = 0 }
  return geometry.hull_distance_squared(point, chest, CHEST_SIZE) == 0
end

local function lerp(a, b, t)
  return a + (b - a) * t
end

local function original_pose(ship, ratio)
  return geometry.interpolate_pose(ship.from, ship.to, ratio)
end

-- 迷航在同一物理步内瞬移时拆分为瞬移前后两段，途中不产生碰撞。
local function ship_contact(ship, a, b, startRatio, endRatio)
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

local function first_contact(frame, salvo, a, b, startRatio, endRatio, startTime, endTime, ignoreChests)
  local harbor = frame.scene.harbor
  local best, kind, target, name
  local function consider(t, what, object, obstacle)
    if t and (not best or t < best) then
      best, kind, target, name = t, what, object, obstacle
    end
  end

  -- 同一接触点优先截断力场和地形，避免贴墙目标抢先受击。
  local gate, gateName = geometry.gate_contact(harbor, a, b)
  consider(gate, "gate", nil, gateName)
  consider(geometry.sea_exit(frame.scene.sea, a, b), "boundary")
  local t, obstacle = frame.sweep(a, b, SHOT_RADIUS)
  consider(t, "terrain", nil, obstacle)
  if salvo.weapon == "cannon" and not ignoreChests then
    for _, chest in ipairs(frame.chests or {}) do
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
  for _, ship in ipairs(frame.ships) do
    if ship.session.voyageId ~= salvo.voyageId and ship.minX <= math.max(a.x, b.x) + HULL_REACH
      and ship.maxX >= math.min(a.x, b.x) - HULL_REACH and ship.minZ <= math.max(a.z, b.z) + HULL_REACH
      and ship.maxZ >= math.min(a.z, b.z) - HULL_REACH then
      local contact, afterDrift = ship_contact(ship, a, b, startRatio, endRatio)
      if contact then
        local contactRatio = startRatio + (endRatio - startRatio) * contact
        local center = afterDrift and ship.driftPose.position or original_pose(ship, contactRatio).position
        if not geometry.in_harbor(harbor, center) then consider(contact, "ship", ship) end
      end
    end
  end
  return best, kind, target, name
end

function projectile.trace(frame, shot, index, ignoreChests)
  local salvo = shot.salvo
  local deadline = salvo.firedAt + salvo.duration
  local start = math.max(salvo.firedAt, frame.start)
  local finish = math.min(deadline, frame.now)
  local elapsed = frame.now - frame.start
  local function ratio(t)
    if elapsed <= 0 then return 1 end
    return (t - frame.start) / elapsed
  end
  local distance = (finish - start) * shot.speed
  local steps = math.max(1, math.ceil(distance / MAX_SEGMENT))
  local a = ballistics.sample(salvo, index, start)
  local t0 = start
  for step = 1, steps do
    local t1 = lerp(start, finish, step / steps)
    local b = ballistics.sample(salvo, index, t1)
    local u, kind, target, name = first_contact(
      frame, salvo, a, b, ratio(t0), ratio(t1), t0, t1, ignoreChests
    )
    if not u and step == steps and finish >= deadline then
      u, kind = 1, "range"
    end
    if u then
      local time = lerp(t0, t1, u)
      return {
        shot = shot, index = index, time = time, ratio = ratio(time),
        kind = kind, target = target, obstacle = name,
        position = { x = lerp(a.x, b.x, u), y = lerp(a.y, b.y, u), z = lerp(a.z, b.z, u) },
      }
    end
    a, t0 = b, t1
  end
end

return projectile
