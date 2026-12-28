-- M3 多港多岛海域障碍判定纯规则（纯 Lua，零引擎依赖）。
-- 不变式：漂流瓶与迷航落点全量避开所有港口（含边界与缓冲）、所有岛礁、海面边界及近距舰船。
local constants = require("common.m0.constants")
local harbor_geometry = require("common.m1.harbor_geometry")
local sea_map = require("common.m3.sea_map")

local sea_obstacles = {}

local EPSILON = 1e-9
local HULL = constants.SHIP_HULL_SIZE

sea_obstacles.HULL_RADIUS = math.sqrt((HULL.x / 2) ^ 2 + (HULL.z / 2) ^ 2)
sea_obstacles.DEFAULT_ISLAND_RADIUS = 24
sea_obstacles.HARBOR_BUFFER = 1
sea_obstacles.SHIP_BUFFER = 0.2
sea_obstacles.RANDOM_ATTEMPTS = 128
sea_obstacles.CHEST_HEIGHT = sea_map.CHEST_HEIGHT

local function is_finite(value)
  return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function is_non_negative(value)
  return is_finite(value) and value >= 0
end

local function point_segment_distance_squared(px, pz, ax, az, bx, bz)
  local dx, dz = bx - ax, bz - az
  local lengthSquared = dx * dx + dz * dz
  if lengthSquared <= EPSILON * EPSILON then
    local ox, oz = px - ax, pz - az
    return ox * ox + oz * oz
  end
  local ratio = ((px - ax) * dx + (pz - az) * dz) / lengthSquared
  ratio = math.max(0, math.min(1, ratio))
  local cx, cz = ax + dx * ratio, az + dz * ratio
  local ox, oz = px - cx, pz - cz
  return ox * ox + oz * oz
end

local function inside_harbor_or_margin(harbor, x, z, margin)
  if type(harbor) ~= "table" or type(harbor.boundary) ~= "table" or #harbor.boundary < 3 then
    return false
  end
  if harbor_geometry.in_harbor(harbor, { x = x, z = z }) then
    return true
  end
  if margin <= EPSILON then
    return false
  end
  local vertices = harbor.boundary
  local count = #vertices
  local marginSquared = margin * margin
  for index = 1, count do
    local a = vertices[index]
    local b = vertices[index % count + 1]
    if point_segment_distance_squared(x, z, a.x, a.z, b.x, b.z) < marginSquared - EPSILON then
      return true
    end
  end
  return false
end

local function within_sea(sea, x, z, margin)
  return x > sea.minX + margin - EPSILON and x < sea.maxX - margin + EPSILON
    and z > sea.minZ + margin - EPSILON and z < sea.maxZ - margin + EPSILON
end

function sea_obstacles.build(scene)
  local normalized = sea_map.normalize_scene(scene)
  local islands = {}
  local chests = {}
  for index = 1, #normalized.islands do
    local island = normalized.islands[index]
    local radius = island.radius or sea_obstacles.DEFAULT_ISLAND_RADIUS
    local chest = island.chest and {
      x = island.chest.x,
      y = island.chest.y,
      z = island.chest.z,
    } or nil
    islands[index] = {
      id = island.id,
      key = island.key,
      x = island.center.x,
      z = island.center.z,
      radius = radius,
      chest = chest,
    }
    if chest then
      chests[#chests + 1] = {
        x = chest.x,
        y = chest.y,
        z = chest.z,
      }
    end
  end
  return {
    sea = normalized.sea,
    harbors = normalized.harbors,
    harbor = normalized.harbor,
    islands = islands,
    chests = chests,
  }
end

function sea_obstacles.in_any_harbor(obstacles, position, margin)
  if type(position) ~= "table" or not is_finite(position.x) or not is_finite(position.z) then
    return false, nil
  end
  local clearance = margin or 0
  assert(is_non_negative(clearance), "margin must be a finite non-negative number")
  local harbors = obstacles.harbors
  if type(harbors) == "table" and #harbors > 0 then
    for index = 1, #harbors do
      local harbor = harbors[index]
      if inside_harbor_or_margin(harbor, position.x, position.z, clearance) then
        return true, harbor
      end
    end
    return false, nil
  end
  if type(obstacles.harbor) == "table"
    and inside_harbor_or_margin(obstacles.harbor, position.x, position.z, clearance) then
    return true, obstacles.harbor
  end
  return false, nil
end

function sea_obstacles.in_any_island(obstacles, position, margin)
  if type(position) ~= "table" or not is_finite(position.x) or not is_finite(position.z) then
    return false, nil
  end
  local clearance = margin or 0
  assert(is_non_negative(clearance), "margin must be a finite non-negative number")
  local islands = obstacles.islands or {}
  for index = 1, #islands do
    local island = islands[index]
    local dx = position.x - island.x
    local dz = position.z - island.z
    local limit = island.radius + clearance
    if dx * dx + dz * dz < limit * limit then
      return true, island
    end
  end
  return false, nil
end

function sea_obstacles.valid_bottle_position(obstacles, position, radius)
  if type(position) ~= "table" or not is_finite(position.x) or not is_finite(position.z) then
    return false
  end
  local itemRadius = radius or 0
  if not is_non_negative(itemRadius) then
    return false
  end
  local edge = itemRadius + sea_obstacles.HARBOR_BUFFER
  if not within_sea(obstacles.sea, position.x, position.z, edge) then
    return false
  end
  if sea_obstacles.in_any_island(obstacles, position, edge) then
    return false
  end
  return not sea_obstacles.in_any_harbor(obstacles, position, edge)
end

function sea_obstacles.valid_drift_position(obstacles, position, others)
  if type(position) ~= "table" or not is_finite(position.x) or not is_finite(position.z) then
    return false
  end
  local hull = sea_obstacles.HULL_RADIUS + (sea_obstacles.SHIP_BUFFER / 2)
  if not within_sea(obstacles.sea, position.x, position.z, hull) then
    return false
  end
  if sea_obstacles.in_any_island(obstacles, position, hull) then
    return false
  end
  local harborMargin = hull + sea_obstacles.HARBOR_BUFFER
  if sea_obstacles.in_any_harbor(obstacles, position, harborMargin) then
    return false
  end
  local minimum = 2 * sea_obstacles.HULL_RADIUS + sea_obstacles.SHIP_BUFFER
  local minimumSquared = minimum * minimum
  for index = 1, #(others or {}) do
    local other = others[index]
    if other and is_finite(other.x) and is_finite(other.z) then
      local dx = position.x - other.x
      local dz = position.z - other.z
      if dx * dx + dz * dz < minimumSquared then
        return false
      end
    end
  end
  return true
end

-- 在有效海面按整数坐标抽样；随机源由调用方注入，不追加隐藏兜底落点。
function sea_obstacles.search(obstacles, random, inset, accept)
  local sea = obstacles.sea
  local minimumX = math.ceil(sea.minX + inset - EPSILON)
  local maximumX = math.floor(sea.maxX - inset + EPSILON)
  local minimumZ = math.ceil(sea.minZ + inset - EPSILON)
  local maximumZ = math.floor(sea.maxZ - inset + EPSILON)
  local y = is_finite(sea.y) and sea.y or 0
  if minimumX > maximumX or minimumZ > maximumZ then
    return nil
  end
  for _ = 1, sea_obstacles.RANDOM_ATTEMPTS do
    local x = random(minimumX, maximumX)
    local z = random(minimumZ, maximumZ)
    assert(math.type(x) == "integer" and x >= minimumX and x <= maximumX,
      "random must return an integer in range")
    assert(math.type(z) == "integer" and z >= minimumZ and z <= maximumZ,
      "random must return an integer in range")
    local position = { x = x, y = y, z = z }
    if accept(position) then
      return position
    end
  end
  return nil
end

return sea_obstacles
