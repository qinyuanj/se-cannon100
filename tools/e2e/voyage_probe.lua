-- 每次只采集当前航次的只读快照。移动由外部通过真实键盘输入驱动。
local run = game:GetService("RunService")
assert(run:IsStudio(), "仅允许 Studio 试玩")
local manifest = require("common.assets.migrated_manifest")
local calibration = manifest.resolve_ship_appearance(manifest.DEFAULT_SHIP_KEY).calibration

local function vector(offset)
  return Vector3.New(offset.x, offset.y, offset.z)
end

local function check_deck(pivot, character)
  local relative = pivot:ToObjectSpace(character:GetPivot())
  local errorMeters = (relative.Position - vector(calibration.deckOffset)).Magnitude
  assert(errorMeters < 0.005 and (relative.LookVector - Vector3.New(0, 0, 1)).Magnitude < 0.005,
    "角色未随船站在甲板上")
  return errorMeters
end

if run:IsClient() then
  local main = require("client.main")
  local state = main.shipPresentation.state
  local ship = state.shipUnit:GetPivot()
  local root = state.appearanceHandle.rootUnit
  local snapshot = main.runtime.syncState.currentSnapshot
  assert(snapshot.voyageId == state.boundVoyageId and not state.shipUnit.ModelVisible, "外观未绑定当前航次")
  local deckError = check_deck(ship, state.character)
  local model = ship:ToObjectSpace(root:GetPivot())
  assert(model.Position.Magnitude < 0.005 and (model.LookVector - Vector3.New(0, 0, 1)).Magnitude < 0.005,
    "样船模型未跟随权威枢轴")
  -- Lv1 右舷中炮端面相对炮身枢轴的实测位置，独立于清单里的船心偏移。
  local gun = assert(root:FindFirstChild("23_中式龙炮炮身"), "缺少样船右舷中炮")
  local offset = state.appearanceAdapter.muzzleOffset
  local muzzle = ship * CFrame.New(offset.x, offset.y, offset.z)
  local tip = gun:GetPivot():ToObjectSpace(muzzle).Position
  local muzzleError = (tip - Vector3.New(0.305, 0.16, -0.001)).Magnitude
  assert(muzzleError < 0.005 and (vector(calibration.muzzleOffset) - vector(state.appearanceAdapter.muzzleOffset)).Magnitude < 0.005,
    "炮口偏离右舷中炮")
  return string.format("M0_POSE entry=%s voyage=%s x=%.6f z=%.6f dx=%.6f dz=%.6f progress=%d deck=%.6f muzzle=%.6f",
    snapshot.entryId, state.boundVoyageId, ship.Position.x, ship.Position.z, ship.LookVector.x, ship.LookVector.z,
    snapshot.confirmedProgress, deckError, muzzleError)
end

assert(run:IsServer(), "需要游戏端")
local main = require("server.main")
local poses = main.shipBody:list_ship_poses()
assert(#poses == 1, "试航需要单人单船")
local pose = poses[1]
local account = pose.accountKey
local character = main.runtime.playersByAccount[account].Character
local deckError = check_deck(main.shipBody:get_ship_unit(account):GetPivot(), character)
local session = require("server.rules.session_registry").get_session(main.runtime.registry, account)
local route = main.routeTracker:get_route()
local progress = main.routeTracker:get_progress(account)
local berths = require("common.m1.scene_config").get_scene().harbor.berths
local atBerth = false
for _, berth in ipairs(berths) do
  if (vector(berth) - vector(pose.position)).Magnitude < 0.05 then atBerth = true end
end
local north = route.checkpoints[1]
local clearance = "none"
-- 斜向碰撞会沿岸滑动，按停船后的实际横坐标重测同向球心接触点。
if pose.position.z <= north.z + 1 and pose.position.z > route.islandCenter.z
  and math.abs(pose.position.x - north.x) < north.radiusMeters then
  local params = RaycastParams.New()
  params.FilterType = Enums.RaycastFilterType.Include
  local island = assert(game:GetService("World"):FindFirstChild(route.islandName))
  params.FilterDescendantsInstances = { island }
  local start = Vector3.New(pose.position.x, pose.position.y, north.z)
  local delta = Vector3.New(0, 0, route.islandCenter.z - north.z)
  local hit = game:GetService("PhysicsService"):Spherecast(start, pose.radius, delta, params)
  if hit then
    local center = hit.Position - hit.Normal * pose.radius
    clearance = tostring(pose.position.z - center.z)
  end
end

local function encode(points)
  local coords = {}
  for index, point in ipairs(points) do
    coords[index] = string.format("%g,%g", point.x, point.z)
  end
  return table.concat(coords, "|")
end

return string.format(
  "M0_POSE entry=%s voyage=%s x=%.6f z=%.6f heading=%.4f speed=%g moving=%s passed=%d progress=%d delta=%d deck=%.6f"
    .. " clearance=%s route=%s berth=%s approach=%s op=%s",
  session.entryId, pose.voyageId, pose.position.x, pose.position.z, pose.headingDeg, pose.baseSpeed, tostring(pose.isMoving),
  progress and progress.passedCount or 0, session.confirmedProgress, route.progressDelta, deckError, clearance,
  encode(route.checkpoints), tostring(atBerth), encode(require("common.m0.route_config").get_approach()),
  progress and progress.opId or "none")
