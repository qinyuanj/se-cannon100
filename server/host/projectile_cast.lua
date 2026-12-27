local projectile_cast = {}
local OVERLAP_PROBE_METERS = 0.001
local POSITION_EPSILON_METERS = 0.0001

function projectile_cast.new(scene)
  local world = game:GetService("World")
  local physics = game:GetService("PhysicsService")
  local params = RaycastParams.New()
  params.FilterType = Enums.RaycastFilterType.Include
  local island = assert(world:FindFirstChild(scene.island.name), "缺少宝箱岛")
  local harbor = assert(world:FindFirstChild("harbor_east"), "缺少东港")
  params.FilterDescendantsInstances = { island, harbor }

  return function(from, to, radius)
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
end

return projectile_cast
