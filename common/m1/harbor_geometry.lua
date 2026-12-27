-- 港区为凸多边形，门线与顶点属于保护区。两端共用同一条线段裁剪规则。
local geometry = {}
local EPSILON = 1e-9

local function clamp_ratio(value)
  return math.max(0, math.min(1, value))
end

local function cross_2d(ax, az, bx, bz)
  return ax * bz - az * bx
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

return geometry
