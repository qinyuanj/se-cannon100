-- M1 逐发命中的纯几何内核：港界、门线、海界与移动长方体船身扫掠（零引擎依赖）。
-- 只回答线段与几何体的接触比例，不读取位姿快照、不推进战斗，也不处理伤害与保护规则。
local geometry = {}

local EPSILON = 1e-9
local MAX_SUBSTEP_ANGLE_RAD = math.rad(1)

local function clamp(value, minValue, maxValue)
  if value < minValue then
    return minValue
  end
  if value > maxValue then
    return maxValue
  end
  return value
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

local function interpolate_heading_deg(startDeg, endDeg, t)
  return (startDeg + heading_delta_deg(startDeg, endDeg) * t) % 360
end

-- 船头为 (sin yaw, cos yaw)，右向为 (cos yaw, -sin yaw)，与 common.m1.ballistics 一致。
local function world_to_box_local(dx, dz, cosYaw, sinYaw)
  return dx * cosYaw - dz * sinYaw, dx * sinYaw + dz * cosYaw
end

local function box_half_extents(size, pose)
  local cosYaw = math.cos(math.rad(pose.headingDeg))
  local sinYaw = math.sin(math.rad(pose.headingDeg))
  return size.x / 2, size.y / 2, size.z / 2, cosYaw, sinYaw
end

local function point_aabb_distance_squared(px, py, pz, hx, hy, hz)
  local ox = math.max(math.abs(px) - hx, 0)
  local oy = math.max(math.abs(py) - hy, 0)
  local oz = math.max(math.abs(pz) - hz, 0)
  return ox * ox + oy * oy + oz * oz
end

local function point_in_box_radius_squared(px, py, pz, hx, hy, hz, radius)
  return point_aabb_distance_squared(px, py, pz, hx, hy, hz) <= radius * radius + EPSILON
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

-- 线段与 AABB 的 slab 交集 [lo, hi]（参数域已由调用方裁剪到 [0,1]），不相交返回 nil。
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

-- 线段到 AABB 最近点参数：点集上平方距离为凸函数，先三分求极小点，再二分左半支首个 <= 0 的根。
local function segment_rounded_box_contact(ox, oy, oz, dx, dy, dz, hx, hy, hz, radius)
  local lo, hi = segment_box_slab(ox, oy, oz, dx, dy, dz, hx + radius, hy + radius, hz + radius)
  if not lo then
    return nil
  end
  if radius <= 0 or point_in_box_radius_squared(ox + dx * lo, oy + dy * lo, oz + dz * lo, hx, hy, hz, radius) then
    return lo
  end

  local function value_at(u)
    return point_aabb_distance_squared(ox + dx * u, oy + dy * u, oz + dz * u, hx, hy, hz) - radius * radius
  end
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
  local minPoint = (left + right) / 2
  if value_at(minPoint) > EPSILON then
    return nil
  end
  left, right = lo, minPoint
  for _ = 1, 32 do
    local mid = (left + right) / 2
    if value_at(mid) <= 0 then
      right = mid
    else
      left = mid
    end
  end
  return right
end

-- harbor.boundary 为凸多边形顶点表，顺逆时针均适用，压线算内；内法向按边长归一，容差以米为单位。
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

function geometry.in_harbor(harbor, point)
  local vertices = harbor.boundary
  local sign = harbor_winding_sign(vertices)
  for i = 1, #vertices do
    local a, b = vertices[i], vertices[i % #vertices + 1]
    local nx, nz = unit_inward_normal(a, b, sign)
    if nx * (point.x - a.x) + nz * (point.z - a.z) < -EPSILON then
      return false
    end
  end
  return true
end

-- 线段处于港内的参数区间 [tStart, tEnd]，完全在外返回 nil。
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
    local mid = (lo + hi) / 2
    return clamp(mid, 0, 1), clamp(mid, 0, 1)
  end
  return clamp(lo, 0, 1), clamp(hi, 0, 1)
end

-- 2D 无限线段与线段求交（门线不看 y），返回重叠区间内的最早参数 t。
local function segment_2d_contact(ox, oz, dx, dz, ax, az, bx, bz)
  local sx, sz = bx - ax, bz - az
  local qx, qz = ax - ox, az - oz
  local denom = cross_2d(dx, dz, sx, sz)
  if math.abs(denom) > EPSILON then
    local t = cross_2d(qx, qz, sx, sz) / denom
    local u = cross_2d(qx, qz, dx, dz) / denom
    if t >= -EPSILON and t <= 1 + EPSILON and u >= -EPSILON and u <= 1 + EPSILON then
      return clamp(t, 0, 1)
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
    local closestX, closestZ = ax + clamp(u, 0, 1) * sx - ox, az + clamp(u, 0, 1) * sz - oz
    return (closestX * closestX + closestZ * closestZ <= EPSILON) and 0 or nil
  end
  local tA = ((ax - ox) * dx + (az - oz) * dz) / lenSq
  local tB = ((bx - ox) * dx + (bz - oz) * dz) / lenSq
  local lo = math.max(0, math.min(tA, tB))
  local hi = math.min(1, math.max(tA, tB))
  if lo <= hi + EPSILON then
    return clamp(lo, 0, 1)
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

-- sea 取 minX/maxX/minZ/maxZ 水平矩形；首次到达边界（含起点越界、压界）的比例，始终在界内返回 nil。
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
    return clamp(tExit, 0, 1)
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
    headingDeg = interpolate_heading_deg(startPose.headingDeg, endPose.headingDeg, t),
  }
end

function geometry.hull_distance_squared(point, pose, size)
  local pos = pose.position
  local hx, hy, hz, cosYaw, sinYaw = box_half_extents(size, pose)
  local lx, lz = world_to_box_local(point.x - pos.x, point.z - pos.z, cosYaw, sinYaw)
  return point_aabb_distance_squared(lx, point.y - pos.y, lz, hx, hy, hz)
end

-- 返回弹体扫掠段 [from, to] 相对 [startPose, endPose] 的最早接触比例。
-- 先查真实起点重叠；随后按最大 1° 转角细分子步，在每个子步的固定中点航向局部系内做精确圆角盒扫掠。
function geometry.hull_contact(from, to, startPose, endPose, size, radius)
  radius = radius or 0
  local startPos, endPos = startPose.position, endPose.position
  local hx, hy, hz = size.x / 2, size.y / 2, size.z / 2
  local startHeading, deltaHeading = startPose.headingDeg, heading_delta_deg(startPose.headingDeg, endPose.headingDeg)
  local stepCount = math.max(1, math.ceil(math.abs(math.rad(deltaHeading)) / MAX_SUBSTEP_ANGLE_RAD))

  if geometry.hull_distance_squared(from, startPose, size) <= radius * radius + EPSILON then
    return 0
  end

  for step = 0, stepCount - 1 do
    local u0, u1 = step / stepCount, (step + 1) / stepCount
    local midU = (u0 + u1) / 2
    local yaw = math.rad(startHeading + deltaHeading * midU)
    local cosYaw, sinYaw = math.cos(yaw), math.sin(yaw)
    local s0x = lerp(startPos.x, endPos.x, u0)
    local s0y = lerp(startPos.y, endPos.y, u0)
    local s0z = lerp(startPos.z, endPos.z, u0)
    local s1x = lerp(startPos.x, endPos.x, u1)
    local s1y = lerp(startPos.y, endPos.y, u1)
    local s1z = lerp(startPos.z, endPos.z, u1)
    local p0x, p0y, p0z = lerp(from.x, to.x, u0), lerp(from.y, to.y, u0), lerp(from.z, to.z, u0)
    local p1x, p1y, p1z = lerp(from.x, to.x, u1), lerp(from.y, to.y, u1), lerp(from.z, to.z, u1)

    local ox, oz = world_to_box_local(p0x - s0x, p0z - s0z, cosYaw, sinYaw)
    local ex, ez = world_to_box_local(p1x - s1x, p1z - s1z, cosYaw, sinYaw)
    local localT = segment_rounded_box_contact(ox, p0y - s0y, oz, ex - ox, (p1y - s1y) - (p0y - s0y), ez - oz, hx, hy, hz, radius)
    if localT then
      return clamp(u0 + (u1 - u0) * localT, 0, 1)
    end
  end
  return nil
end

return geometry
