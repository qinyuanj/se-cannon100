-- 手工维护的本图绕「海岛2」测试航线检查点配置（纯 Lua，零引擎依赖；不写入宿主回同步的 data/ 目录）。
-- 不变式：get_default_route 每次返回独立深拷贝；岛屿与检查点坐标统一采用水平面米制（XZ）。
local scene = require("common.domain.scene_config").get_scene()
local island = scene.island
local route_config = {
  ROUTE_ID = "island2_loop_v1",
  ISLAND_NAME = island.name,
  TEST_PROGRESS_DELTA = 1,

  ISLAND_CENTER_X_METERS = island.center.x,
  ISLAND_CENTER_Y_METERS = island.center.y,
  ISLAND_CENTER_Z_METERS = island.center.z,
  ISLAND_APPROX_RADIUS_METERS = 24,
  ORBIT_OFFSET_METERS = 36,
  DEFAULT_CHECKPOINT_RADIUS_METERS = 12,
}

local function is_non_empty_string(value)
  return type(value) == "string" and #value > 0
end

local function is_finite_number(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
end

local function is_positive_integer(value)
  return is_finite_number(value) and math.type(value) == "integer" and value >= 1
end

local DEFAULT_CHECKPOINTS = {
  {
    id = "island2_north",
    label = "海岛2北侧",
    x = route_config.ISLAND_CENTER_X_METERS,
    z = route_config.ISLAND_CENTER_Z_METERS + route_config.ORBIT_OFFSET_METERS,
    radiusMeters = route_config.DEFAULT_CHECKPOINT_RADIUS_METERS,
  },
  {
    id = "island2_east",
    label = "海岛2东侧",
    x = route_config.ISLAND_CENTER_X_METERS + route_config.ORBIT_OFFSET_METERS,
    z = route_config.ISLAND_CENTER_Z_METERS,
    radiusMeters = route_config.DEFAULT_CHECKPOINT_RADIUS_METERS,
  },
  {
    id = "island2_south",
    label = "海岛2南侧",
    x = route_config.ISLAND_CENTER_X_METERS,
    z = route_config.ISLAND_CENTER_Z_METERS - route_config.ORBIT_OFFSET_METERS,
    radiusMeters = route_config.DEFAULT_CHECKPOINT_RADIUS_METERS,
  },
  {
    id = "island2_west",
    label = "海岛2西侧",
    x = route_config.ISLAND_CENTER_X_METERS - route_config.ORBIT_OFFSET_METERS,
    z = route_config.ISLAND_CENTER_Z_METERS,
    radiusMeters = route_config.DEFAULT_CHECKPOINT_RADIUS_METERS,
  },
}

function route_config.clone_route(route)
  if type(route) ~= "table" then
    return nil
  end
  local checkpoints = {}
  if type(route.checkpoints) == "table" then
    for index = 1, #route.checkpoints do
      local cp = route.checkpoints[index]
      if type(cp) == "table" then
        checkpoints[index] = {
          id = cp.id,
          label = cp.label,
          x = cp.x,
          z = cp.z,
          radiusMeters = cp.radiusMeters,
        }
      end
    end
  end
  local center = type(route.islandCenter) == "table" and route.islandCenter or nil
  return {
    routeId = route.routeId,
    islandName = route.islandName,
    progressDelta = route.progressDelta,
    islandCenter = center and { x = center.x, y = center.y, z = center.z } or nil,
    islandApproxRadiusMeters = route.islandApproxRadiusMeters,
    checkpoints = checkpoints,
  }
end

function route_config.validate_route(route)
  if type(route) ~= "table" then
    return false, "invalid_route"
  end
  if not is_non_empty_string(route.routeId) then
    return false, "invalid_route_id"
  end
  if not is_non_empty_string(route.islandName) then
    return false, "invalid_island_name"
  end
  if not is_positive_integer(route.progressDelta) then
    return false, "invalid_progress_delta"
  end
  if type(route.checkpoints) ~= "table" or #route.checkpoints == 0 then
    return false, "invalid_checkpoints"
  end

  local seenIds = {}
  for index = 1, #route.checkpoints do
    local cp = route.checkpoints[index]
    if type(cp) ~= "table" or not is_non_empty_string(cp.id) then
      return false, "invalid_checkpoint_id"
    end
    if seenIds[cp.id] then
      return false, "duplicate_checkpoint_id"
    end
    seenIds[cp.id] = true
    if not is_finite_number(cp.x) or not is_finite_number(cp.z) then
      return false, "invalid_checkpoint_position"
    end
    if not is_finite_number(cp.radiusMeters) or cp.radiusMeters <= 0 then
      return false, "invalid_checkpoint_radius"
    end
  end

  return true, nil
end

-- 从任一泊位先向港内侧转弯，再穿西北门、从岛西侧靠近北检查点。
-- 试玩键盘逐段沿单轴移动，每个拐点都可回读。入航段不计绕岛进度。
function route_config.get_approach()
  local gate = scene.harbor.gates[1]
  local x, z = (gate.a.x + gate.b.x) / 2, (gate.a.z + gate.b.z) / 2
  local turnOffsetMeters = 5
  local outerZ = gate.b.z + route_config.DEFAULT_CHECKPOINT_RADIUS_METERS
  local north, west = DEFAULT_CHECKPOINTS[1], DEFAULT_CHECKPOINTS[4]
  return {
    { x = x + turnOffsetMeters, z = scene.harbor.center.z },
    { x = x + turnOffsetMeters, z = z - turnOffsetMeters },
    { x = x, z = z - turnOffsetMeters },
    { x = x, z = z },
    { x = x - turnOffsetMeters, z = z },
    { x = x - turnOffsetMeters, z = outerZ },
    { x = west.x, z = outerZ },
    { x = west.x, z = north.z },
  }
end

function route_config.get_default_route()
  return route_config.clone_route({
    routeId = route_config.ROUTE_ID,
    islandName = route_config.ISLAND_NAME,
    progressDelta = route_config.TEST_PROGRESS_DELTA,
    islandCenter = {
      x = route_config.ISLAND_CENTER_X_METERS,
      y = route_config.ISLAND_CENTER_Y_METERS,
      z = route_config.ISLAND_CENTER_Z_METERS,
    },
    islandApproxRadiusMeters = route_config.ISLAND_APPROX_RADIUS_METERS,
    checkpoints = DEFAULT_CHECKPOINTS,
  })
end

return route_config
