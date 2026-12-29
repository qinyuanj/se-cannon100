local sea_map = require("common.domain.sea_map")
local sea_obstacles = require("server.rules.sea_obstacles")

local projectile_cast = {}
local OVERLAP_PROBE_METERS = 0.001
local POSITION_EPSILON_METERS = 0.0001

function projectile_cast.new(scene)
  local world = game:GetService("World")
  local physics = game:GetService("PhysicsService")
  local params = RaycastParams.New()
  params.FilterType = Enums.RaycastFilterType.Include
  local roots = {}
  local bounds = {}
  local function add_terrain(name, center, extent)
    -- #106 实测服务端 Include 仍命中退树的静态体，根列表只约束还有实例的物体。
    roots[#roots + 1] = world:FindFirstChild(name)
    bounds[#bounds + 1] = {
      minX = center.x - extent, maxX = center.x + extent,
      minZ = center.z - extent, maxZ = center.z + extent,
    }
  end
  for _, island in ipairs(scene.islands or { scene.island }) do
    add_terrain(island.name, island.center, island.radius or sea_obstacles.DEFAULT_ISLAND_RADIUS)
  end
  for _, harbor in ipairs(scene.harbors or { scene.harbor }) do
    -- 环礁中心在港界上，外沿按整座宝箱岛的半径保守包住。
    add_terrain(harbor.id or "harbor_east", harbor.center,
      sea_map.HARBOR_HALF_EXTENT + sea_obstacles.DEFAULT_ISLAND_RADIUS)
  end
  params.FilterDescendantsInstances = roots

  -- 静态碰撞体退出层级树后盒查为空。只按整轮弹道的水平包围盒剔除开阔海面。
  local function near_terrain(minX, maxX, minZ, maxZ)
    for _, box in ipairs(bounds) do
      if minX <= box.maxX and maxX >= box.minX and minZ <= box.maxZ and maxZ >= box.minZ then
        return true
      end
    end
    return false
  end

  local function sweep(from, to, radius)
    local origin = Vector3.New(from.x, from.y, from.z)
    local delta = Vector3.New(to.x - from.x, to.y - from.y, to.z - from.z)
    local length = delta.Magnitude
    -- SE 在起点已重叠时也返回接触面，反推的球心行程为零。
    local direction = length > 0 and delta or Vector3.New(0, OVERLAP_PROBE_METERS, 0)
    local hit = physics:Spherecast(origin, radius, direction, params)
    if not hit then return nil end
    local unit = hit.Instance
    local obstacle = unit and unit.Name or "static_terrain"
    local travel = hit.Position - hit.Normal * radius - origin
    if length == 0 then
      if travel.Magnitude > POSITION_EPSILON_METERS then return nil end
      return 0, obstacle
    end
    local distance = travel.x * delta.x + travel.y * delta.y + travel.z * delta.z
    return math.max(0, math.min(1, distance / (length * length))), obstacle
  end
  return sweep, near_terrain
end

return projectile_cast
