-- 仅查询当前试玩的固定地形。由 editor-cli 注入服务端，沿基准炮弹道分段取首个命中。
local run = game:GetService("RunService")
assert(run:IsStudio() and run:IsServer(), "仅限 Studio 服务端")
local banner = require("server.main").runtime.banner
local scene = require("common.domain.scene_config").get_scene()
local manifest = require("common.assets.migrated_manifest")
local ballistics = require("common.domain.ballistics")
local ship = require("common.domain.ship_stats").resolve({})
local cannon = require("common.domain.weapons").snapshot(ship, "cannon", 0)
local muzzle = manifest.get_entry(manifest.DEFAULT_SHIP_KEY).calibration.muzzleOffset
local world = game:GetService("World")
local island = assert(world:FindFirstChild(scene.island.name), "缺少宝箱岛")
local physics = game:GetService("PhysicsService")
local params = RaycastParams.New()
params.FilterType = Enums.RaycastFilterType.Include
local rows = { string.format("M1_SCENE session=%s run=%s", banner.playSessionId, banner.runId) }
local MAX_ARC_STEP_METERS = 0.25
local GATE_HALF_SWEEP_METERS = 12
local CROWN_RAY_METERS = 24

local function point(p)
  return Vector3.New(p.x, p.y, p.z)
end

-- 三处坐标已经是前炮投影，直接从水面加炮高，避免再叠加舷向和纵向炮距。
local function first_hit(shot)
  local target = scene.island.chest
  local distance = math.sqrt((shot.x - target.x) ^ 2 + (shot.z - target.z) ^ 2)
  assert(distance <= cannon.range, "试射超出射程")
  local salvo = {
    weapon = "cannon", firedAt = 0, duration = distance / cannon.speed,
    origin = { x = shot.x, y = shot.y + muzzle.y, z = shot.z }, target = target,
  }
  local from = point(salvo.origin)
  local steps = math.ceil(distance / MAX_ARC_STEP_METERS)
  for i = 1, steps do
    local to = point(ballistics.sample(salvo, 1, salvo.duration * i / steps))
    local hit = physics:Raycast(from, to - from, params)
    if hit then return assert(hit.Instance, "命中物体缺少实例").Name end
    from = to
  end
  return "clear"
end

params.FilterDescendantsInstances = { island }
for i, shot in ipairs(scene.island.shots) do
  local hit = first_hit(shot)
  local line = string.format("shot%d=%s from=(%g,%g)", i, hit, shot.x, shot.z)
  if i == 3 then
    assert(hit:match("^06_椰子树76_树干_%d+$"), line)
  else
    assert(hit == "clear", line)
  end
  rows[#rows + 1] = line
end

-- 先命中两处实物，避免过滤器失效时把所有门误判为畅通。
local radius = require("common.core.constants").SHIP_COLLISION_RADIUS
local route = require("common.domain.route_config").get_default_route()
local north = route.checkpoints[1]
local approach = Vector3.New(north.x, scene.sea.y, north.z)
assert(physics:Spherecast(approach, radius, point(route.islandCenter) - approach, params), "未命中北岸")
local harbor = assert(world:FindFirstChild("harbor_east"), "缺少东港")
local center = point(scene.harbor.center)
params.FilterDescendantsInstances = { harbor }
local west = scene.harbor.gates[1].a.x
assert(physics:Spherecast(center, radius, Vector3.New(west - center.x, 0, 0), params), "未命中西礁")
rows[#rows + 1] = "northShore=hit westReef=hit"

-- 偏移以门心为原点，从 a 到 b 为正。两条侧道的船心间隔一个直径。
for _, gate in ipairs(scene.harbor.gates) do
  assert(harbor:FindFirstChild(gate.name), gate.name)
  local a, b = point(gate.a), point(gate.b)
  local edge = b - a
  local tangent = edge * (1 / edge.Magnitude)
  local middle = Vector3.New((a.x + b.x) / 2, scene.sea.y, (a.z + b.z) / 2)
  local outward = middle - center
  local half = outward * (GATE_HALF_SWEEP_METERS / outward.Magnitude)
  for _, offset in ipairs({ 0, -radius, radius }) do
    local start = middle - half + tangent * offset
    local hit = physics:Spherecast(start, radius, half * 2, params)
    if hit then
      error(string.format("%s 偏移 %g 被 %s 阻挡", gate.name, offset, hit.Instance and hit.Instance.Name or "未知物体"))
    end
  end
end
rows[#rows + 1] = string.format("gates=%d lanes=3 radius=%g", #scene.harbor.gates, radius)

-- 自树干最高段上方向下投射，筛选同一株的树冠和该段树干。
local crowns = 0
for _, unit in ipairs(island:GetDescendants()) do
  local stem = unit.Name:match("^(.+)_树干_5$")
  if stem then
    local crown = assert(island:FindFirstChild(stem, true), stem)
    params.FilterDescendantsInstances = { crown, unit }
    local pivot = unit:GetPivot()
    local down = pivot.UpVector * -CROWN_RAY_METERS
    local hit = physics:Raycast(pivot.Position - down * 0.5, down, params)
    assert(hit and hit.Instance == unit, "穿冠射线失败 " .. stem)
    crowns = crowns + 1
  end
end
assert(crowns == #scene.island.trees, "穿冠射线数量异常 " .. crowns)
rows[#rows + 1] = "crowns=" .. crowns
return table.concat(rows, " ") .. " ok=true"
