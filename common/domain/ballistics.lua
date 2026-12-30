local manifest = require("common.assets.migrated_manifest")
local ship_stats = require("common.domain.ship_stats")
local weapons = require("common.domain.weapons")

local ballistics = {}

-- 两舷按平均炮距对称布置，中炮对齐美术挂点。鱼雷深度和管距为联调初值，单位米。
local GUN_SPACING = ship_stats.GUN_SPACING
local DECK_SPACING = ship_stats.DECK_SPACING
local TORPEDO_DEPTH = 0.5
local TUBE_SPACING = 1
local EPSILON = 1e-9
local mounts = {}
for tier = 1, 7 do
  mounts[tier] = manifest.get_entry("ship_lv" .. tier).calibration.muzzleOffset
end

function ballistics.cannon_row_half_span(columns)
  return (columns - 1) * GUN_SPACING / 2
end

local function launch_offset(ship, shot, left)
  if shot.weapon == "torpedo" then
    return (ship.torpedoCount - 1) * TUBE_SPACING / 2, -TORPEDO_DEPTH, 0, "bow"
  end
  local mount = mounts[ship.hullTier]
  local along = mount.z + ballistics.cannon_row_half_span(ship.columns)
  return left and -mount.x or mount.x, mount.y, along, left and "left" or "right"
end

local function limit_target(origin, point, range)
  local dx, dz = point.x - origin.x, point.z - origin.z
  local distance = math.sqrt(dx * dx + dz * dz)
  if distance > range then
    local ratio = range / distance
    return { x = origin.x + dx * ratio, y = point.y, z = origin.z + dz * ratio }, distance
  end
  return { x = point.x, y = point.y, z = point.z }, distance < EPSILON and 0 or distance
end

-- 预览和受理共用此入口。pose 取船心水线位姿，点按方向以该时刻船头为准。
-- 传入 salvoId 和 pose.voyageId 后，shot.salvo 可直接用于齐射同步。
function ballistics.project(ship, pose, intent, firedAt, salvoId)
  local shot, reason = weapons.snapshot(ship, intent.weapon, firedAt)
  if not shot then
    return nil, reason
  end

  local pos = pose.position
  local yaw = math.rad(pose.headingDeg)
  local forwardX, forwardZ = math.sin(yaw), math.cos(yaw)
  local scale = pose.scale or ship.scale or 1
  local dx, dz, distance = forwardX, forwardZ, shot.range
  if intent.target then
    dx, dz = intent.target.x - pos.x, intent.target.z - pos.z
  elseif intent.aimMode == "drag" then
    local fraction = intent.rangeFraction
    if not (type(fraction) == "number" and fraction >= 0 and fraction <= 1) then
      return nil, "invalid_range"
    end
    if not intent.direction then
      return nil, "invalid_direction"
    end
    dx, dz = intent.direction.x, intent.direction.z
    local length = math.sqrt(dx * dx + dz * dz)
    if not (length >= EPSILON and length < math.huge) then
      return nil, "invalid_direction"
    end
    dx, dz = dx / length, dz / length
    distance = shot.range * fraction
  end
  -- 右向为 (cos, -sin)。消除正前正后在四向旋转时的浮点残差。
  local left = dx * forwardZ - dz * forwardX < -EPSILON
  local across, height, along, side = launch_offset(ship, shot, left)
  local origin = {
    x = pos.x + (across * forwardZ + along * forwardX) * scale,
    y = pos.y + height * scale,
    z = pos.z + (along * forwardZ - across * forwardX) * scale,
  }
  local target
  if intent.target then
    target, distance = limit_target(origin, intent.target, shot.range)
  else
    target = { x = origin.x + dx * distance, y = pos.y, z = origin.z + dz * distance }
  end
  if shot.weapon == "torpedo" then
    target.y = origin.y
  end
  local inFlight = {}
  for index = 1, shot.count do
    inFlight[index] = index
  end

  shot.accountKey = pose.accountKey
  shot.entryId = pose.entryId
  shot.requestedDistance = distance
  shot.salvo = {
    kind = "salvo", id = salvoId, voyageId = pose.voyageId, firedAt = firedAt,
    weapon = shot.weapon, ammo = shot.ammo, side = side,
    hullTier = ship.hullTier, scale = scale,
    shipPosition = { x = pos.x, y = pos.y, z = pos.z }, shipHeadingDeg = pose.headingDeg,
    origin = origin, target = target, duration = math.min(distance, shot.range) / shot.speed,
    inFlight = inFlight, radius = shot.radius,
  }
  return shot
end

function ballistics.projectile_offset(salvo, index)
  if index == 1 then
    return 0, 0, 0
  end
  local yaw = math.rad(salvo.shipHeadingDeg)
  if salvo.weapon == "torpedo" then
    local across = -(index - 1) * TUBE_SPACING * salvo.scale
    return across * math.cos(yaw), 0, -across * math.sin(yaw)
  end
  local columns = ship_stats.gun_columns(salvo.hullTier)
  local column = (index - 1) % columns
  local deck = (index - 1) // columns
  local along = -column * GUN_SPACING * salvo.scale
  return along * math.sin(yaw), deck * DECK_SPACING * salvo.scale, along * math.cos(yaw)
end

function ballistics.cannon_arc(fraction)
  return 4 * weapons.CANNON_ARC_HEIGHT * fraction * (1 - fraction)
end

-- 按原始弹序号采样，补发时 inFlight 只保留未终止弹，序号仍从前炮开始。
function ballistics.sample(salvo, index, now)
  local elapsed = now - salvo.firedAt
  local u = 0
  if elapsed >= salvo.duration then
    u = 1
  elseif elapsed > 0 then
    u = elapsed / salvo.duration
  end
  local origin, target = salvo.origin, salvo.target
  local arc = salvo.weapon == "cannon" and ballistics.cannon_arc(u) or 0
  local x, y, z = ballistics.projectile_offset(salvo, index)
  return {
    x = origin.x + (target.x - origin.x) * u + x,
    y = origin.y + (target.y - origin.y) * u + arc + y,
    z = origin.z + (target.z - origin.z) * u + z,
  }
end

return ballistics
