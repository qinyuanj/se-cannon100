local constants = require("common.core.constants")

local ram = {}

local CONTACT_RADIUS = constants.SHIP_COLLISION_RADIUS * 2
local CLEAR_MARGIN = 0.05
local EPSILON = 1e-9
local HALF_CONE_DEGREES = 60
local HALF_CONE_COSINE = math.cos(math.rad(HALF_CONE_DEGREES))

ram.CONTACT_RADIUS = CONTACT_RADIUS
ram.CLEAR_RADIUS = CONTACT_RADIUS + CLEAR_MARGIN
ram.HALF_CONE_DEGREES = HALF_CONE_DEGREES
ram.STUN_SECONDS = 0.6

function ram.clear_distance_squared(firstRadius, secondRadius)
  return (firstRadius + secondRadius + CLEAR_MARGIN) ^ 2
end

local function clamp(value)
  return math.max(0, math.min(1, value))
end

local function heading_delta_deg(fromDeg, toDeg)
  local delta = (toDeg - fromDeg) % 360
  if delta > 180 then
    delta = delta - 360
  end
  return delta
end

function ram.pose_distance_squared(firstPose, secondPose)
  local dx = secondPose.position.x - firstPose.position.x
  local dz = secondPose.position.z - firstPose.position.z
  return dx * dx + dz * dz
end

function ram.interpolate_pose(fromPose, toPose, ratio)
  local a, b = fromPose.position, toPose.position
  return {
    position = {
      x = a.x + (b.x - a.x) * ratio,
      y = a.y + (b.y - a.y) * ratio,
      z = a.z + (b.z - a.z) * ratio,
    },
    headingDeg = (fromPose.headingDeg + heading_delta_deg(fromPose.headingDeg, toPose.headingDeg) * ratio) % 360,
  }
end

function ram.first_contact_ratio(fromA, toA, fromB, toB, radius)
  radius = radius or CONTACT_RADIUS
  local startX = fromB.position.x - fromA.position.x
  local startZ = fromB.position.z - fromA.position.z
  local radiusSquared = radius * radius
  -- SE 分离两船后回读的船心距可能为 5.000000657 米。
  local contactLimit = (radius + constants.SHIP_DIRECTION_EPSILON) ^ 2
  if startX * startX + startZ * startZ <= contactLimit then
    return 0
  end
  local endpoint = ram.pose_distance_squared(toA, toB) <= contactLimit and 1 or nil
  local aX = toA.position.x - fromA.position.x
  local aZ = toA.position.z - fromA.position.z
  local bX = toB.position.x - fromB.position.x
  local bZ = toB.position.z - fromB.position.z
  local deltaX, deltaZ = bX - aX, bZ - aZ
  local quadratic = deltaX * deltaX + deltaZ * deltaZ
  if quadratic <= EPSILON then
    return endpoint
  end
  local linear = 2 * (startX * deltaX + startZ * deltaZ)
  local constant = startX * startX + startZ * startZ - radiusSquared
  local discriminant = linear * linear - 4 * quadratic * constant
  if discriminant < -EPSILON then
    return endpoint
  end
  local root = math.sqrt(math.max(0, discriminant))
  local ratio = (-linear - root) / (2 * quadratic)
  if ratio < -EPSILON or ratio > 1 + EPSILON then
    return endpoint
  end
  return clamp(ratio)
end

function ram.in_bow_cone(attackerPose, targetPose, halfAngleDegrees)
  local dx = targetPose.position.x - attackerPose.position.x
  local dz = targetPose.position.z - attackerPose.position.z
  local lengthSquared = dx * dx + dz * dz
  if lengthSquared <= EPSILON then
    return false
  end
  local yaw = math.rad(attackerPose.headingDeg)
  local forwardX, forwardZ = math.sin(yaw), math.cos(yaw)
  local minimumCosine = halfAngleDegrees == HALF_CONE_DEGREES
    and HALF_CONE_COSINE
    or math.cos(math.rad(halfAngleDegrees or HALF_CONE_DEGREES))
  local dot = forwardX * dx + forwardZ * dz
  return dot >= minimumCosine * math.sqrt(lengthSquared) - EPSILON
end

return ram
