-- 拾取物有效海域与迷航落点几何（纯 Lua，零引擎依赖）。
-- 不变式：漂流瓶只落在岛礁与港口外的有效海面；迷航落点能让完整船体避开边界、岛礁、港口与其他舰船。
local constants = require("common.m0.constants")
local harbor_geometry = require("common.m1.harbor_geometry")

local pickup_sea = {}

local EPSILON = 1e-9
local HULL = constants.SHIP_HULL_SIZE

pickup_sea.HULL_RADIUS = math.sqrt((HULL.x / 2) ^ 2 + (HULL.z / 2) ^ 2)
pickup_sea.DEFAULT_ISLAND_RADIUS = 24
pickup_sea.HARBOR_BUFFER = 1
pickup_sea.SHIP_BUFFER = 0.2
pickup_sea.RANDOM_ATTEMPTS = 128
pickup_sea.CHEST_HEIGHT = 1.2

local function is_finite(value)
  return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function is_positive(value)
  return is_finite(value) and value > 0
end

local function copy_point(point, fallbackY)
  if type(point) ~= "table" or not is_finite(point.x) or not is_finite(point.z) then
    return nil
  end
  return {
    x = point.x,
    y = is_finite(point.y) and point.y or (fallbackY or 0),
    z = point.z,
  }
end

local function island_center(island)
  local center = island.center
  if type(center) == "table" and is_finite(center.x) and is_finite(center.z) then
    return center
  end
  if is_finite(island.x) and is_finite(island.z) then
    return island
  end
  return nil
end

local function island_list(scene)
  local list = {}
  local source = type(scene.islands) == "table" and scene.islands or nil
  if source then
    for index = 1, #source do
      local island = source[index]
      if type(island) == "table" then
        local center = island_center(island)
        if center then
          local radius = island.radius or island.approxRadius or island.radiusMeters
          list[#list + 1] = {
            id = tostring(island.id or island.name or ("island_" .. tostring(index))),
            x = center.x,
            z = center.z,
            radius = is_positive(radius) and radius or pickup_sea.DEFAULT_ISLAND_RADIUS,
            chest = copy_point(island.chest, (scene.sea and scene.sea.y or 0) + pickup_sea.CHEST_HEIGHT),
          }
        end
      end
    end
    return list
  end
  if type(scene.island) == "table" then
    local island = scene.island
    local center = island_center(island)
    if center then
      local radius = island.radius or island.approxRadius or island.radiusMeters
      list[1] = {
        id = tostring(island.id or island.name or "island_1"),
        x = center.x,
        z = center.z,
        radius = is_positive(radius) and radius or pickup_sea.DEFAULT_ISLAND_RADIUS,
        chest = copy_point(island.chest, (scene.sea and scene.sea.y or 0) + pickup_sea.CHEST_HEIGHT),
      }
    end
  end
  return list
end

function pickup_sea.build(scene)
  assert(type(scene) == "table" and type(scene.sea) == "table", "scene.sea required")
  local islands = island_list(scene)
  local chests = {}
  for _, island in ipairs(islands) do
    if island.chest then
      chests[#chests + 1] = {
        x = island.chest.x,
        y = island.chest.y,
        z = island.chest.z,
      }
    end
  end
  return {
    sea = scene.sea,
    harbor = scene.harbor,
    islands = islands,
    chests = chests,
  }
end

local function within_sea(sea, x, z, margin)
  return x > sea.minX + margin - EPSILON and x < sea.maxX - margin + EPSILON
    and z > sea.minZ + margin - EPSILON and z < sea.maxZ - margin + EPSILON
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

local function outside_harbor(harbor, x, z, margin)
  if type(harbor) ~= "table" or type(harbor.boundary) ~= "table" then
    return true
  end
  if harbor_geometry.in_harbor(harbor, { x = x, z = z }) then
    return false
  end
  local vertices = harbor.boundary
  local count = #vertices
  if count < 3 then
    return true
  end
  local marginSquared = margin * margin
  for index = 1, count do
    local a = vertices[index]
    local b = vertices[index % count + 1]
    if point_segment_distance_squared(x, z, a.x, a.z, b.x, b.z) < marginSquared - EPSILON then
      return false
    end
  end
  return true
end

function pickup_sea.valid_bottle_position(obstacles, position, radius)
  if type(position) ~= "table" or not is_finite(position.x) or not is_finite(position.z) then
    return false
  end
  local edge = (radius or 0) + pickup_sea.HARBOR_BUFFER
  if not within_sea(obstacles.sea, position.x, position.z, edge) then
    return false
  end
  for _, island in ipairs(obstacles.islands) do
    local dx, dz = position.x - island.x, position.z - island.z
    local limit = island.radius + edge
    if dx * dx + dz * dz < limit * limit then
      return false
    end
  end
  return outside_harbor(obstacles.harbor, position.x, position.z, edge)
end

function pickup_sea.valid_drift_position(obstacles, position, others)
  if type(position) ~= "table" or not is_finite(position.x) or not is_finite(position.z) then
    return false
  end
  local hull = pickup_sea.HULL_RADIUS + (pickup_sea.SHIP_BUFFER / 2)
  if not within_sea(obstacles.sea, position.x, position.z, hull) then
    return false
  end
  for _, island in ipairs(obstacles.islands) do
    local dx, dz = position.x - island.x, position.z - island.z
    local limit = island.radius + hull
    if dx * dx + dz * dz < limit * limit then
      return false
    end
  end
  local harborMargin = hull + pickup_sea.HARBOR_BUFFER
  if not outside_harbor(obstacles.harbor, position.x, position.z, harborMargin) then
    return false
  end
  local minimum = 2 * pickup_sea.HULL_RADIUS + pickup_sea.SHIP_BUFFER
  local minimumSquared = minimum * minimum
  for index = 1, #(others or {}) do
    local other = others[index]
    if other then
      local dx, dz = position.x - other.x, position.z - other.z
      if dx * dx + dz * dz < minimumSquared then
        return false
      end
    end
  end
  return true
end

-- 在有效海面按整数坐标均匀抽样；随机源由调用方注入，不追加隐藏兜底落点。
function pickup_sea.search(obstacles, random, inset, accept)
  local sea = obstacles.sea
  local minimumX = math.ceil(sea.minX + inset - EPSILON)
  local maximumX = math.floor(sea.maxX - inset + EPSILON)
  local minimumZ = math.ceil(sea.minZ + inset - EPSILON)
  local maximumZ = math.floor(sea.maxZ - inset + EPSILON)
  local y = is_finite(sea.y) and sea.y or 0
  if minimumX > maximumX or minimumZ > maximumZ then
    return nil
  end
  for _ = 1, pickup_sea.RANDOM_ATTEMPTS do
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

return pickup_sea
