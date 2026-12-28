-- M3 五岛四港完整海域坐标真源与场景规范化适配器（纯 Lua，零引擎依赖）。
-- 坐标系与编辑器一致：+X 向东，+Z 向北，+Y 向上，中央宝箱岛为原点。
local constants = require("common.core.constants")

local sea_map = {}

sea_map.BASE_SPEED = constants.SHIP_BASE_SPEED
sea_map.GRID_COLUMNS = 16
sea_map.GRID_ROWS = 14
sea_map.GRID_UNIT_PER_SPEED = 3.75
sea_map.CELL_SIZE = sea_map.GRID_UNIT_PER_SPEED * sea_map.BASE_SPEED
sea_map.CHEST_HEIGHT = 1.2
sea_map.HARBOR_HALF_EXTENT = 27
sea_map.HARBOR_CORNER_INSET = 9
sea_map.BERTH_AREA_HALF_X = 12
sea_map.BERTH_AREA_HALF_Z = 6
sea_map.DEFAULT_BERTH_OFFSET_X = 6

local SEA_BOUNDS = {
  minX = -300,
  maxX = 300,
  minZ = -262.5,
  maxZ = 262.5,
  y = 0,
}

-- 港界八边形顶点自西北门起顺时针排列，相邻门之间直边为固定岩岸。
local HARBOR_BOUNDARY_OFFSETS = {
  { x = -27, z = 9 },
  { x = -9, z = 27 },
  { x = 9, z = 27 },
  { x = 27, z = 9 },
  { x = 27, z = -9 },
  { x = 9, z = -27 },
  { x = -9, z = -27 },
  { x = -27, z = -9 },
}

local ISLAND_TREE_OFFSETS = {
  { x = -3, z = 6 },
  { x = 3, z = 6 },
  { x = -6, z = 3 },
  { x = 6, z = 3 },
  { x = -6, z = -3 },
  { x = 6, z = -3 },
  { x = -3, z = -6 },
  { x = 3, z = -6 },
}

local ISLAND_SHOT_OFFSETS = {
  { x = -15, z = -15 },
  { x = 15, z = -15 },
  { x = -10, z = -20 },
}

local HARBOR_SPECS = {
  { id = "harbor_north", dir = "north", name = "北避风港", gridX = 0, gridZ = 5 },
  { id = "harbor_south", dir = "south", name = "南避风港", gridX = 0, gridZ = -5 },
  { id = "harbor_west", dir = "west", name = "西避风港", gridX = -5, gridZ = 0 },
  { id = "harbor_east", dir = "east", name = "东避风港", gridX = 5, gridZ = 0 },
}

local ISLAND_SPECS = {
  { id = "island_center", key = "center", name = "中央宝箱岛", gridX = 0, gridZ = 0 },
  { id = "island_northwest", key = "northwest", name = "左上宝箱岛", gridX = -4, gridZ = 4 },
  { id = "island_northeast", key = "northeast", name = "海岛2", gridX = 4, gridZ = 4 },
  { id = "island_southwest", key = "southwest", name = "左下宝箱岛", gridX = -4, gridZ = -4 },
  { id = "island_southeast", key = "southeast", name = "右下宝箱岛", gridX = 4, gridZ = -4 },
}

local GEOMETRY_EPSILON_SQ = 1e-18

---计算二维点 (px, pz) 到线段 (ax, az)-(bx, bz) 的平方距离。
---@param px number
---@param pz number
---@param ax number
---@param az number
---@param bx number
---@param bz number
---@return number
function sea_map.point_segment_distance_squared(px, pz, ax, az, bx, bz)
  local dx, dz = bx - ax, bz - az
  local lengthSquared = dx * dx + dz * dz
  if lengthSquared <= GEOMETRY_EPSILON_SQ then
    local ox, oz = px - ax, pz - az
    return ox * ox + oz * oz
  end
  local ratio = ((px - ax) * dx + (pz - az) * dz) / lengthSquared
  ratio = math.max(0, math.min(1, ratio))
  local cx, cz = ax + dx * ratio, az + dz * ratio
  local ox, oz = px - cx, pz - cz
  return ox * ox + oz * oz
end

local function offset_point(origin, dx, dz, dy)
  return {
    x = origin.x + dx,
    y = origin.y + (dy or 0),
    z = origin.z + dz,
  }
end

local function copy_point(point, fallbackY)
  return {
    x = point.x,
    y = point.y ~= nil and point.y or (fallbackY or 0),
    z = point.z,
  }
end

local function is_finite_number(value)
  return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function is_finite_positive(value)
  return is_finite_number(value) and value > 0
end

local function copy_points(points, fallbackY)
  local list = {}
  if type(points) ~= "table" then
    return list
  end
  for index = 1, #points do
    local point = points[index]
    if type(point) == "table" and is_finite_number(point.x) and is_finite_number(point.z) then
      list[#list + 1] = copy_point(point, fallbackY)
    end
  end
  return list
end

local function infer_harbor_dir(harbor)
  if type(harbor.dir) == "string" and harbor.dir ~= "" then
    return harbor.dir
  end
  if type(harbor.gates) == "table" then
    for index = 1, #harbor.gates do
      local gate = harbor.gates[index]
      if type(gate) == "table" and type(gate.name) == "string" then
        local dir = gate.name:match("^harbor_([%a]+)_gate_%d+$")
        if dir then
          return dir
        end
      end
    end
  end
  return nil
end

local function normalize_harbor(harbor, index, seaY)
  assert(type(harbor) == "table", "harbor entry must be a table")
  local centerSource = type(harbor.center) == "table" and harbor.center or harbor
  assert(is_finite_number(centerSource.x) and is_finite_number(centerSource.z), "harbor.center required")
  local center = copy_point(centerSource, seaY)
  local dir = infer_harbor_dir(harbor)
  local id = (type(harbor.id) == "string" and harbor.id ~= "") and harbor.id
    or (dir and ("harbor_" .. dir) or ("harbor_" .. tostring(index)))

  local boundary = copy_points(harbor.boundary, seaY)
  local gates = {}
  if type(harbor.gates) == "table" then
    for gateIndex = 1, #harbor.gates do
      local gate = harbor.gates[gateIndex]
      if type(gate) == "table" and type(gate.a) == "table" and type(gate.b) == "table" then
        gates[#gates + 1] = {
          name = type(gate.name) == "string" and gate.name
            or (id .. "_gate_" .. tostring(gateIndex)),
          a = copy_point(gate.a, seaY),
          b = copy_point(gate.b, seaY),
        }
      end
    end
  end

  local berthArea = nil
  if type(harbor.berthArea) == "table"
    and is_finite_number(harbor.berthArea.minX) and is_finite_number(harbor.berthArea.maxX)
    and is_finite_number(harbor.berthArea.minZ) and is_finite_number(harbor.berthArea.maxZ) then
    berthArea = {
      minX = harbor.berthArea.minX,
      maxX = harbor.berthArea.maxX,
      minZ = harbor.berthArea.minZ,
      maxZ = harbor.berthArea.maxZ,
    }
  end

  return {
    id = id,
    dir = dir,
    name = harbor.name,
    center = center,
    boundary = boundary,
    gates = gates,
    berthArea = berthArea,
    berths = copy_points(harbor.berths, seaY),
  }
end

local function normalize_island(island, index, seaY)
  assert(type(island) == "table", "island entry must be a table")
  local centerSource = type(island.center) == "table" and island.center or island
  assert(is_finite_number(centerSource.x) and is_finite_number(centerSource.z), "island.center required")
  local center = copy_point(centerSource, seaY)
  local key = (type(island.key) == "string" and island.key ~= "") and island.key or nil
  local id = (type(island.id) == "string" and island.id ~= "") and island.id
    or (key and ("island_" .. key) or (type(island.name) == "string" and island.name ~= "" and island.name)
    or ("island_" .. tostring(index)))
  local chest = nil
  if type(island.chest) == "table" and is_finite_number(island.chest.x) and is_finite_number(island.chest.z) then
    chest = copy_point(island.chest, seaY + sea_map.CHEST_HEIGHT)
  end
  local radius = island.radius or island.approxRadius or island.radiusMeters
  return {
    id = id,
    key = key,
    name = island.name,
    center = center,
    chest = chest,
    trees = copy_points(island.trees, seaY),
    shots = copy_points(island.shots, seaY),
    radius = is_finite_positive(radius) and radius or nil,
  }
end

local function classify_route_tier(harborCenter, islandCenter, islandKey)
  if islandKey == "center" or (islandCenter.x == 0 and islandCenter.z == 0) then
    return "center"
  end
  local dot = harborCenter.x * islandCenter.x + harborCenter.z * islandCenter.z
  if dot > 0 then
    return "near"
  elseif dot < 0 then
    return "far"
  end
  return "center"
end

local function build_routes(harbors, islands, speed, seaY)
  local routes = {}
  for hIndex = 1, #harbors do
    local harbor = harbors[hIndex]
    for iIndex = 1, #islands do
      local island = islands[iIndex]
      local dx = island.center.x - harbor.center.x
      local dz = island.center.z - harbor.center.z
      local distance = math.sqrt(dx * dx + dz * dz)
      local harborTag = harbor.dir or harbor.id or ("harbor_" .. tostring(hIndex))
      local islandTag = island.key or island.id or ("island_" .. tostring(iIndex))
      routes[#routes + 1] = {
        id = harborTag .. "_to_" .. islandTag,
        harborId = harbor.id,
        harborDir = harbor.dir,
        islandId = island.id,
        islandKey = island.key,
        tier = classify_route_tier(harbor.center, island.center, island.key),
        from = copy_point(harbor.center, seaY),
        to = copy_point(island.center, seaY),
        distance = distance,
        travelSeconds = distance / speed,
      }
    end
  end
  return routes
end

local function build_harbor(spec, cellSize, seaY)
  local center = {
    x = spec.gridX * cellSize,
    y = seaY,
    z = spec.gridZ * cellSize,
  }
  local boundary = {}
  for index = 1, #HARBOR_BOUNDARY_OFFSETS do
    local delta = HARBOR_BOUNDARY_OFFSETS[index]
    boundary[index] = offset_point(center, delta.x, delta.z, 0)
  end
  local gates = {}
  for index = 1, 4 do
    gates[index] = {
      name = "harbor_" .. spec.dir .. "_gate_" .. tostring(index),
      a = copy_point(boundary[2 * index - 1], seaY),
      b = copy_point(boundary[2 * index], seaY),
    }
  end
  return {
    id = spec.id,
    dir = spec.dir,
    name = spec.name,
    center = center,
    boundary = boundary,
    gates = gates,
    berthArea = {
      minX = center.x - sea_map.BERTH_AREA_HALF_X,
      maxX = center.x + sea_map.BERTH_AREA_HALF_X,
      minZ = center.z - sea_map.BERTH_AREA_HALF_Z,
      maxZ = center.z + sea_map.BERTH_AREA_HALF_Z,
    },
    berths = {
      offset_point(center, -sea_map.DEFAULT_BERTH_OFFSET_X, 0, 0),
      offset_point(center, sea_map.DEFAULT_BERTH_OFFSET_X, 0, 0),
    },
  }
end

local function build_island(spec, cellSize, seaY)
  local center = {
    x = spec.gridX * cellSize,
    y = seaY,
    z = spec.gridZ * cellSize,
  }
  local trees = {}
  for index = 1, #ISLAND_TREE_OFFSETS do
    local delta = ISLAND_TREE_OFFSETS[index]
    trees[index] = offset_point(center, delta.x, delta.z, 0)
  end
  local shots = {}
  for index = 1, #ISLAND_SHOT_OFFSETS do
    local delta = ISLAND_SHOT_OFFSETS[index]
    shots[index] = offset_point(center, delta.x, delta.z, 0)
  end
  return {
    id = spec.id,
    key = spec.key,
    name = spec.name,
    center = center,
    chest = offset_point(center, 0, 0, sea_map.CHEST_HEIGHT),
    trees = trees,
    shots = shots,
  }
end

function sea_map.get_scene()
  local sea = {
    minX = SEA_BOUNDS.minX,
    maxX = SEA_BOUNDS.maxX,
    minZ = SEA_BOUNDS.minZ,
    maxZ = SEA_BOUNDS.maxZ,
    y = SEA_BOUNDS.y,
  }
  local harbors = {}
  local harborByDir = {}
  local gates = {}
  local centers = {}
  for index = 1, #HARBOR_SPECS do
    local harbor = build_harbor(HARBOR_SPECS[index], sea_map.CELL_SIZE, sea.y)
    harbors[index] = harbor
    harborByDir[harbor.dir] = harbor
    centers[#centers + 1] = {
      kind = "harbor",
      id = harbor.id,
      dir = harbor.dir,
      name = harbor.name,
      position = copy_point(harbor.center, sea.y),
    }
    for gateIndex = 1, #harbor.gates do
      local gate = harbor.gates[gateIndex]
      gates[#gates + 1] = {
        name = gate.name,
        harborId = harbor.id,
        harborDir = harbor.dir,
        a = copy_point(gate.a, sea.y),
        b = copy_point(gate.b, sea.y),
      }
    end
  end

  local islands = {}
  local islandByKey = {}
  local trees = {}
  local chests = {}
  for index = 1, #ISLAND_SPECS do
    local island = build_island(ISLAND_SPECS[index], sea_map.CELL_SIZE, sea.y)
    islands[index] = island
    islandByKey[island.key] = island
    centers[#centers + 1] = {
      kind = "island",
      id = island.id,
      key = island.key,
      name = island.name,
      position = copy_point(island.center, sea.y),
    }
    chests[#chests + 1] = {
      islandId = island.id,
      islandKey = island.key,
      x = island.chest.x,
      y = island.chest.y,
      z = island.chest.z,
    }
    for treeIndex = 1, #island.trees do
      local tree = island.trees[treeIndex]
      trees[#trees + 1] = {
        islandId = island.id,
        islandKey = island.key,
        index = treeIndex,
        x = tree.x,
        y = tree.y,
        z = tree.z,
      }
    end
  end

  local routes = build_routes(harbors, islands, sea_map.BASE_SPEED, sea.y)

  return {
    sea = sea,
    harbors = harbors,
    harborByDir = harborByDir,
    harbor = harborByDir.east,
    islands = islands,
    islandByKey = islandByKey,
    island = islandByKey.northeast,
    centers = centers,
    gates = gates,
    trees = trees,
    chests = chests,
    routes = routes,
  }
end

function sea_map.get_routes(scene, speed)
  assert(type(scene) == "table", "scene table required")
  local shipSpeed = speed == nil and sea_map.BASE_SPEED or speed
  assert(is_finite_positive(shipSpeed), "speed must be a finite positive number")
  local harbors = type(scene.harbors) == "table" and scene.harbors
    or (type(scene.harbor) == "table" and { scene.harbor } or {})
  local islands = type(scene.islands) == "table" and scene.islands
    or (type(scene.island) == "table" and { scene.island } or {})
  local seaY = type(scene.sea) == "table" and type(scene.sea.y) == "number" and scene.sea.y or 0
  return build_routes(harbors, islands, shipSpeed, seaY)
end

function sea_map.normalize_scene(scene)
  assert(type(scene) == "table", "scene table required")
  local rawSea = scene.sea
  assert(type(rawSea) == "table", "scene.sea required")
  assert(is_finite_number(rawSea.minX) and is_finite_number(rawSea.maxX) and rawSea.minX < rawSea.maxX,
    "scene.sea X bounds invalid")
  assert(is_finite_number(rawSea.minZ) and is_finite_number(rawSea.maxZ) and rawSea.minZ < rawSea.maxZ,
    "scene.sea Z bounds invalid")
  local seaY = is_finite_number(rawSea.y) and rawSea.y or 0
  local sea = {
    minX = rawSea.minX,
    maxX = rawSea.maxX,
    minZ = rawSea.minZ,
    maxZ = rawSea.maxZ,
    y = seaY,
  }

  local rawHarbors = type(scene.harbors) == "table" and #scene.harbors > 0 and scene.harbors
    or (type(scene.harbor) == "table" and { scene.harbor } or {})
  local harbors = {}
  local harborByDir = {}
  local gates = {}
  local centers = {}
  for index = 1, #rawHarbors do
    local harbor = normalize_harbor(rawHarbors[index], index, seaY)
    harbors[index] = harbor
    if harbor.dir then
      harborByDir[harbor.dir] = harbor
    end
    centers[#centers + 1] = {
      kind = "harbor",
      id = harbor.id,
      dir = harbor.dir,
      name = harbor.name,
      position = copy_point(harbor.center, seaY),
    }
    for gateIndex = 1, #harbor.gates do
      local gate = harbor.gates[gateIndex]
      gates[#gates + 1] = {
        name = gate.name,
        harborId = harbor.id,
        harborDir = harbor.dir,
        a = copy_point(gate.a, seaY),
        b = copy_point(gate.b, seaY),
      }
    end
  end

  local rawIslands = type(scene.islands) == "table" and #scene.islands > 0 and scene.islands
    or (type(scene.island) == "table" and { scene.island } or {})
  local islands = {}
  local islandByKey = {}
  local trees = {}
  local chests = {}
  for index = 1, #rawIslands do
    local island = normalize_island(rawIslands[index], index, seaY)
    islands[index] = island
    if island.key then
      islandByKey[island.key] = island
    end
    centers[#centers + 1] = {
      kind = "island",
      id = island.id,
      key = island.key,
      name = island.name,
      position = copy_point(island.center, seaY),
    }
    if island.chest then
      chests[#chests + 1] = {
        islandId = island.id,
        islandKey = island.key,
        x = island.chest.x,
        y = island.chest.y,
        z = island.chest.z,
      }
    end
    for treeIndex = 1, #island.trees do
      local tree = island.trees[treeIndex]
      trees[#trees + 1] = {
        islandId = island.id,
        islandKey = island.key,
        index = treeIndex,
        x = tree.x,
        y = tree.y,
        z = tree.z,
      }
    end
  end

  return {
    sea = sea,
    harbors = harbors,
    harborByDir = harborByDir,
    harbor = harborByDir.east or harbors[1],
    islands = islands,
    islandByKey = islandByKey,
    island = islandByKey.northeast or islands[1],
    centers = centers,
    gates = gates,
    trees = trees,
    chests = chests,
    routes = build_routes(harbors, islands, sea_map.BASE_SPEED, seaY),
  }
end

return sea_map
