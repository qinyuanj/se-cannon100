local geometry = {}

local EPSILON = 1e-9
local MAX_TURN_DEGREES = 1

local function clamp_ratio(value)
  return math.max(0, math.min(1, value))
end

local function cross_2d(ax, az, bx, bz)
  return ax * bz - az * bx
end

local function lerp(a, b, t)
  return a + (b - a) * t
end

local function heading_delta_deg(fromDeg, toDeg)
  local delta = (toDeg - fromDeg) % 360
  if delta > 180 then
    delta = delta - 360
  end
  return delta
end

local function world_to_box_local(dx, dz, headingDeg)
  local yaw = math.rad(headingDeg)
  local cosYaw, sinYaw = math.cos(yaw), math.sin(yaw)
  local right = dx * cosYaw - dz * sinYaw
  local forward = dx * sinYaw + dz * cosYaw
  return right, forward
end

local function point_aabb_distance_squared(px, py, pz, hx, hy, hz)
  local ox = math.max(math.abs(px) - hx, 0)
  local oy = math.max(math.abs(py) - hy, 0)
  local oz = math.max(math.abs(pz) - hz, 0)
  return ox * ox + oy * oy + oz * oz
end

local function slab_axis(lo, hi, origin, delta, extent)
  if math.abs(delta) <= EPSILON then
    if origin < -extent - EPSILON or origin > extent + EPSILON then
      return nil
    end
    return lo, hi
  end
  local tA, tB = (-extent - origin) / delta, (extent - origin) / delta
  if tA > tB then
    tA, tB = tB, tA
  end
  lo = math.max(lo, tA)
  hi = math.min(hi, tB)
  if lo > hi + EPSILON then
    return nil
  end
  return lo, hi
end

local function segment_box_slab(ox, oy, oz, dx, dy, dz, hx, hy, hz)
  local lo, hi = slab_axis(0, 1, ox, dx, hx)
  if not lo then
    return nil
  end
  lo, hi = slab_axis(lo, hi, oy, dy, hy)
  if not lo then
    return nil
  end
  lo, hi = slab_axis(lo, hi, oz, dz, hz)
  if not lo then
    return nil
  end
  return math.max(0, lo), math.min(1, hi)
end

-- 到盒体的平方距离是凸函数。两端都在圆角外时先找最低点，再二分求首次接触。
local function segment_rounded_box_contact(ox, oy, oz, dx, dy, dz, hx, hy, hz, radius)
  local lo, hi = segment_box_slab(ox, oy, oz, dx, dy, dz, hx + radius, hy + radius, hz + radius)
  if not lo then
    return nil
  end
  local function value_at(u)
    return point_aabb_distance_squared(ox + dx * u, oy + dy * u, oz + dz * u, hx, hy, hz) - radius * radius
  end
  if radius <= 0 or value_at(lo) <= EPSILON then return lo end
  if value_at(hi) > EPSILON then
    local left, right = lo, hi
    for _ = 1, 32 do
      local m1 = left + (right - left) / 3
      local m2 = right - (right - left) / 3
      if value_at(m1) < value_at(m2) then
        right = m2
      else
        left = m1
      end
    end
    hi = (left + right) / 2
    if value_at(hi) > EPSILON then return nil end
  end
  for _ = 1, 32 do
    local mid = (lo + hi) / 2
    if value_at(mid) <= 0 then
      hi = mid
    else
      lo = mid
    end
  end
  return hi
end

local function unit_inward_normal(a, b, sign)
  local ex, ez = b.x - a.x, b.z - a.z
  local length = math.sqrt(ex * ex + ez * ez)
  if length <= EPSILON then
    return 0, 0
  end
  return -ez * sign / length, ex * sign / length
end

local function harbor_winding_sign(vertices)
  local twiceArea = 0
  for i = 1, #vertices do
    local a, b = vertices[i], vertices[i % #vertices + 1]
    twiceArea = twiceArea + cross_2d(a.x, a.z, b.x, b.z)
  end
  return twiceArea >= 0 and 1 or -1
end

function geometry.harbor_interval(harbor, from, to)
  local vertices = harbor.boundary
  local sign = harbor_winding_sign(vertices)
  local dx, dz = to.x - from.x, to.z - from.z
  local lo, hi = 0, 1
  for i = 1, #vertices do
    local a, b = vertices[i], vertices[i % #vertices + 1]
    local nx, nz = unit_inward_normal(a, b, sign)
    local d0 = nx * (from.x - a.x) + nz * (from.z - a.z)
    local dd = nx * dx + nz * dz
    if math.abs(dd) <= EPSILON then
      if d0 < -EPSILON then
        return nil
      end
    elseif dd > 0 then
      lo = math.max(lo, -d0 / dd)
    else
      hi = math.min(hi, -d0 / dd)
    end
  end
  if lo > hi + EPSILON then
    return nil
  end
  if lo > hi then
    local mid = clamp_ratio((lo + hi) / 2)
    return mid, mid
  end
  return clamp_ratio(lo), clamp_ratio(hi)
end

function geometry.in_harbor(harbor, point)
  return geometry.harbor_interval(harbor, point, point) ~= nil
end

local function segment_2d_contact(ox, oz, dx, dz, ax, az, bx, bz)
  local sx, sz = bx - ax, bz - az
  local qx, qz = ax - ox, az - oz
  local denom = cross_2d(dx, dz, sx, sz)
  if math.abs(denom) > EPSILON then
    local t = cross_2d(qx, qz, sx, sz) / denom
    local u = cross_2d(qx, qz, dx, dz) / denom
    if t >= -EPSILON and t <= 1 + EPSILON and u >= -EPSILON and u <= 1 + EPSILON then
      return clamp_ratio(t)
    end
    return nil
  end
  local lenSq = dx * dx + dz * dz
  local length = math.sqrt(lenSq)
  if math.abs(cross_2d(qx, qz, dx, dz)) > EPSILON * math.max(1, length) then
    return nil
  end
  if lenSq <= EPSILON * EPSILON then
    local segLenSq = sx * sx + sz * sz
    if segLenSq <= EPSILON * EPSILON then
      local ddx, ddz = ox - ax, oz - az
      return (ddx * ddx + ddz * ddz <= EPSILON) and 0 or nil
    end
    local u = ((ox - ax) * sx + (oz - az) * sz) / segLenSq
    if u < -EPSILON or u > 1 + EPSILON then
      return nil
    end
    local projection = clamp_ratio(u)
    local closestX, closestZ = ax + projection * sx - ox, az + projection * sz - oz
    return (closestX * closestX + closestZ * closestZ <= EPSILON) and 0 or nil
  end
  local tA = ((ax - ox) * dx + (az - oz) * dz) / lenSq
  local tB = ((bx - ox) * dx + (bz - oz) * dz) / lenSq
  local lo = math.max(0, math.min(tA, tB))
  local hi = math.min(1, math.max(tA, tB))
  if lo <= hi + EPSILON then
    return clamp_ratio(lo)
  end
  return nil
end

function geometry.gate_contact(harbor, from, to)
  local dx, dz = to.x - from.x, to.z - from.z
  local bestT, bestName = nil, nil
  for _, gate in ipairs(harbor.gates) do
    local t = segment_2d_contact(from.x, from.z, dx, dz, gate.a.x, gate.a.z, gate.b.x, gate.b.z)
    if t and (not bestT or t < bestT - EPSILON) then
      bestT, bestName = t, gate.name
    end
  end
  return bestT, bestName
end

local function point_outside_or_on_sea(sea, point)
  return point.x <= sea.minX or point.x >= sea.maxX or point.z <= sea.minZ or point.z >= sea.maxZ
end

function geometry.sea_exit(sea, from, to)
  if point_outside_or_on_sea(sea, from) then
    return 0
  end
  local dx, dz = to.x - from.x, to.z - from.z
  local tExit = math.huge
  if dx > EPSILON then
    tExit = math.min(tExit, (sea.maxX - from.x) / dx)
  elseif dx < -EPSILON then
    tExit = math.min(tExit, (sea.minX - from.x) / dx)
  end
  if dz > EPSILON then
    tExit = math.min(tExit, (sea.maxZ - from.z) / dz)
  elseif dz < -EPSILON then
    tExit = math.min(tExit, (sea.minZ - from.z) / dz)
  end
  if tExit <= 1 + EPSILON then
    return clamp_ratio(tExit)
  end
  return nil
end

function geometry.interpolate_pose(startPose, endPose, t)
  local startPos, endPos = startPose.position, endPose.position
  return {
    position = {
      x = lerp(startPos.x, endPos.x, t),
      y = lerp(startPos.y, endPos.y, t),
      z = lerp(startPos.z, endPos.z, t),
    },
    headingDeg = (startPose.headingDeg + heading_delta_deg(startPose.headingDeg, endPose.headingDeg) * t) % 360,
  }
end

function geometry.hull_distance_squared(point, pose, size)
  local pos = pose.position
  local lx, lz = world_to_box_local(point.x - pos.x, point.z - pos.z, pose.headingDeg)
  return point_aabb_distance_squared(lx, point.y - pos.y, lz, size.x / 2, size.y / 2, size.z / 2)
end

-- 按子步两端各自的航向转入船体坐标，相邻线段共用端点，转向时才不会漏掉擦舷。
function geometry.hull_contact(from, to, startPose, endPose, size, radius)
  radius = radius or 0
  local startPos, endPos = startPose.position, endPose.position
  local hx, hy, hz = size.x / 2, size.y / 2, size.z / 2
  local startHeading, deltaHeading = startPose.headingDeg, heading_delta_deg(startPose.headingDeg, endPose.headingDeg)
  local stepCount = math.max(1, math.ceil(math.abs(deltaHeading) / MAX_TURN_DEGREES))

  local x, y, z = from.x - startPos.x, from.y - startPos.y, from.z - startPos.z
  local ox, oz = world_to_box_local(x, z, startHeading)
  if point_aabb_distance_squared(ox, y, oz, hx, hy, hz) <= radius * radius + EPSILON then
    return 0
  end

  local dx = (to.x - endPos.x - x) / stepCount
  local dy = (to.y - endPos.y - y) / stepCount
  local dz = (to.z - endPos.z - z) / stepCount
  for step = 1, stepCount do
    local heading = startHeading + deltaHeading * step / stepCount
    local ex, ez = world_to_box_local(x + step * dx, z + step * dz, heading)
    local localT = segment_rounded_box_contact(
      ox, y + (step - 1) * dy, oz, ex - ox, dy, ez - oz, hx, hy, hz, radius
    )
    if localT then
      return clamp_ratio((step - 1 + localT) / stepCount)
    end
    ox, oz = ex, ez
  end
  return nil
end

return geometry
