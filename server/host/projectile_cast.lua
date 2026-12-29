local projectile_cast = {}
local OVERLAP_PROBE_METERS = 0.001
local POSITION_EPSILON_METERS = 0.0001

-- 与扫球包含相同的岛港子树，只有包围盒查询明确返回空集才允许跳过扫球。
local function terrain_filter(physics, roots)
  local params = OverlapParams.New()
  params.FilterType = Enums.RaycastFilterType.Include
  params.FilterDescendantsInstances = roots
  params.MaxParts = 1
  local function query(minX, maxX, minZ, maxZ, minY, maxY)
    local center = CFrame.New((minX + maxX) / 2, (minY + maxY) / 2, (minZ + maxZ) / 2)
    local margin = 2 * POSITION_EPSILON_METERS
    local size = Vector3.New(maxX - minX + margin, maxY - minY + margin, maxZ - minZ + margin)
    return physics:GetPartBoundsInBox(center, size, params)
  end
  return function(...)
    local ok, units = pcall(query, ...)
    return not ok or type(units) ~= "table" or next(units) ~= nil
  end
end

function projectile_cast.new(scene)
  local world = game:GetService("World")
  local physics = game:GetService("PhysicsService")
  local params = RaycastParams.New()
  params.FilterType = Enums.RaycastFilterType.Include
  local roots = {}
  for _, island in ipairs(scene.islands or { scene.island }) do
    roots[#roots + 1] = assert(world:FindFirstChild(island.name), "缺少宝箱岛 " .. island.name)
  end
  for _, harbor in ipairs(scene.harbors or { scene.harbor }) do
    local id = harbor.id or "harbor_east"
    roots[#roots + 1] = assert(world:FindFirstChild(id), "缺少避风港 " .. id)
  end
  params.FilterDescendantsInstances = roots

  local function sweep(from, to, radius)
    local origin = Vector3.New(from.x, from.y, from.z)
    local delta = Vector3.New(to.x - from.x, to.y - from.y, to.z - from.z)
    local length = delta.Magnitude
    -- SE 在起点已重叠时也返回接触面，反推的球心行程为零。
    local direction = length > 0 and delta or Vector3.New(0, OVERLAP_PROBE_METERS, 0)
    local hit = physics:Spherecast(origin, radius, direction, params)
    if not hit then return nil end
    local travel = hit.Position - hit.Normal * radius - origin
    if length == 0 then
      if travel.Magnitude > POSITION_EPSILON_METERS then return nil end
      return 0, hit.Instance.Name
    end
    local distance = travel.x * delta.x + travel.y * delta.y + travel.z * delta.z
    return math.max(0, math.min(1, distance / (length * length))), hit.Instance.Name
  end
  local ok, nearTerrain = pcall(terrain_filter, physics, roots)
  return sweep, ok and nearTerrain or nil
end

return projectile_cast
