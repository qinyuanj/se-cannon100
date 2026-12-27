-- 服务端港内泊位占用与候选空位规则（纯 Lua，零引擎依赖）。
local constants = require("common.m0.constants")

local berth_allocator = {}

local HULL_RADIUS = constants.SHIP_COLLISION_RADIUS
local MIN_HULL_DISTANCE = HULL_RADIUS * 2
local EPSILON = 1e-9

local function is_finite_number(value)
  return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function copy_position(position)
  return { x = position.x, y = position.y, z = position.z }
end

local function normalize_point(point, fallbackY)
  if type(point) ~= "table" or not is_finite_number(point.x) or not is_finite_number(point.z) then
    return nil
  end
  return {
    x = point.x,
    y = is_finite_number(point.y) and point.y or fallbackY,
    z = point.z,
  }
end

local function overlaps_hull(position, occupied)
  for index = 1, #occupied do
    local other = occupied[index]
    local dx = position.x - other.x
    local dz = position.z - other.z
    if dx * dx + dz * dz < MIN_HULL_DISTANCE * MIN_HULL_DISTANCE - EPSILON then
      return true
    end
  end
  return false
end

local function fits_in_area(position, area)
  return position.x - HULL_RADIUS >= area.minX - EPSILON
    and position.x + HULL_RADIUS <= area.maxX + EPSILON
    and position.z - HULL_RADIUS >= area.minZ - EPSILON
    and position.z + HULL_RADIUS <= area.maxZ + EPSILON
end

local function axis_values(minValue, maxValue, step)
  local values = {}
  if minValue > maxValue + EPSILON then
    return values
  end
  local value = minValue
  while value <= maxValue + EPSILON do
    values[#values + 1] = math.min(value, maxValue)
    value = value + step
  end
  if #values == 0 or math.abs(values[#values] - maxValue) > EPSILON then
    values[#values + 1] = maxValue
  end
  return values
end

local function build_candidates(harbor)
  local candidates = {}
  local function append(point)
    if not point then
      return
    end
    for index = 1, #candidates do
      local existing = candidates[index]
      if math.abs(existing.x - point.x) <= EPSILON and math.abs(existing.z - point.z) <= EPSILON then
        return
      end
    end
    candidates[#candidates + 1] = point
  end

  for index = 1, #harbor.berths do
    local point = harbor.berths[index]
    if fits_in_area(point, harbor.berthArea) then
      append(point)
    end
  end

  local area = harbor.berthArea
  local minX = area.minX + HULL_RADIUS
  local maxX = area.maxX - HULL_RADIUS
  local minZ = area.minZ + HULL_RADIUS
  local maxZ = area.maxZ - HULL_RADIUS
  local xs = axis_values(minX, maxX, HULL_RADIUS)
  local zs = axis_values(minZ, maxZ, HULL_RADIUS)
  local grid = {}
  local centerX = (minX + maxX) / 2
  local centerZ = (minZ + maxZ) / 2
  for xIndex = 1, #xs do
    for zIndex = 1, #zs do
      grid[#grid + 1] = { x = xs[xIndex], y = harbor.waterY, z = zs[zIndex] }
    end
  end
  table.sort(grid, function(first, second)
    local firstDx = first.x - centerX
    local firstDz = first.z - centerZ
    local secondDx = second.x - centerX
    local secondDz = second.z - centerZ
    local firstDistance = firstDx * firstDx + firstDz * firstDz
    local secondDistance = secondDx * secondDx + secondDz * secondDz
    if firstDistance ~= secondDistance then
      return firstDistance < secondDistance
    end
    if first.z ~= second.z then
      return first.z < second.z
    end
    return first.x < second.x
  end)
  for index = 1, #grid do
    append(grid[index])
  end
  return candidates
end

function berth_allocator.new(harbor)
  if type(harbor) ~= "table" or type(harbor.berthArea) ~= "table" then
    return nil
  end
  local area = harbor.berthArea
  if not is_finite_number(area.minX) or not is_finite_number(area.maxX)
    or not is_finite_number(area.minZ) or not is_finite_number(area.maxZ) then
    return nil
  end

  local normalizedArea = {
    minX = math.min(area.minX, area.maxX),
    maxX = math.max(area.minX, area.maxX),
    minZ = math.min(area.minZ, area.maxZ),
    maxZ = math.max(area.minZ, area.maxZ),
  }
  local centerY = type(harbor.center) == "table" and harbor.center.y or nil
  local waterY = is_finite_number(centerY) and centerY or 0
  local berths = {}
  if type(harbor.berths) == "table" then
    for index = 1, #harbor.berths do
      local point = normalize_point(harbor.berths[index], waterY)
      if point then
        berths[#berths + 1] = point
      end
    end
  end
  local normalized = {
    berthArea = normalizedArea,
    berths = berths,
    waterY = waterY,
  }
  return {
    candidates = build_candidates(normalized),
    reservationsByAccount = {},
  }
end

function berth_allocator.choose(allocator, originPosition, occupiedPositions)
  local origin = normalize_point(originPosition, 0)
  if origin and not overlaps_hull(origin, occupiedPositions) then
    return copy_position(origin)
  end
  for index = 1, #allocator.candidates do
    local candidate = allocator.candidates[index]
    if not overlaps_hull(candidate, occupiedPositions) then
      return copy_position(candidate)
    end
  end
  return nil
end

function berth_allocator.reserve(allocator, accountKey, spawnPointId, slotIndex, position)
  allocator.reservationsByAccount[accountKey] = {
    spawnPointId = spawnPointId,
    slotIndex = slotIndex,
    position = copy_position(position),
  }
end

function berth_allocator.release(allocator, accountKey, spawnPointId, slotIndex)
  local reservation = allocator.reservationsByAccount[accountKey]
  if not reservation then
    return false
  end
  if spawnPointId ~= nil and reservation.spawnPointId ~= spawnPointId then
    return false
  end
  if slotIndex ~= nil and reservation.slotIndex ~= slotIndex then
    return false
  end
  allocator.reservationsByAccount[accountKey] = nil
  return true
end

function berth_allocator.list_reservations(allocator)
  local list = {}
  for _, reservation in pairs(allocator.reservationsByAccount) do
    list[#list + 1] = copy_position(reservation.position)
  end
  return list
end

return berth_allocator
