-- 每次只采集当前航次的只读快照。移动由外部通过真实键盘输入驱动。
local run = game:GetService("RunService")
assert(run:IsStudio(), "仅允许 Studio 试玩")
local manifest = require("common.assets.migrated_manifest")
local function appearance_for(combat)
  local base = string.format("ship_lv%d", combat.hullTier or 1)
  return manifest.resolve_ship_appearance(combat.skin or base, {
    fallbackShipKey = base,
    tenKillScaled = manifest.ten_kill_scaled(combat.streak),
  })
end
local POSE_TOLERANCE = 0.005
local BERTH_TOLERANCE_METERS = 0.05
local NORTH_PROBE_MARGIN_METERS = 1

local function vector(offset)
  return Vector3.New(offset.x, offset.y, offset.z)
end

local function check_deck(pivot, character, calibration)
  local relative = pivot:ToObjectSpace(character:GetPivot())
  local errorMeters = (relative.Position - vector(calibration.deckOffset)).Magnitude
  assert(errorMeters < POSE_TOLERANCE and (relative.LookVector - Vector3.New(0, 0, 1)).Magnitude < POSE_TOLERANCE,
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
  local combat = snapshot.combat or {}
  local appearance = appearance_for(combat)
  local calibration = appearance.calibration
  local visualScale = manifest.SHIP_VISUAL_SCALE
    * (manifest.ten_kill_scaled(combat.streak) and manifest.TEN_KILL_LINEAR_SCALE or 1)
  local deckError = check_deck(ship, state.character, calibration)
  local model = ship:ToObjectSpace(root:GetPivot())
  assert(model.Position.Magnitude < POSE_TOLERANCE and (model.LookVector - Vector3.New(0, 0, 1)).Magnitude < POSE_TOLERANCE,
    "样船模型未跟随权威枢轴")
  local ballistics = require("common.domain.ballistics")
  local stats = require("common.domain.ship_stats").resolve(combat)
  local pose = { position = { x = 0, y = 0, z = 0 }, headingDeg = 0 }
  local salvo = ballistics.project(stats, pose, { weapon = "cannon", aimMode = "tap" }, 0).salvo
  local function gun_error(name, index)
    local gun = assert(root:FindFirstChild(name), "缺少样船右舷炮 " .. name)
    local expected = ballistics.sample(salvo, index, 0)
    local visualOnly = manifest.SHIP_VISUAL_SCALE
    local muzzle = ship * CFrame.New(expected.x * visualOnly, expected.y * visualOnly, expected.z * visualOnly)
    -- Lv1 右舷端面相对炮身枢轴的实测位置，独立于清单里的船心偏移，随表现倍率缩放。
    local tip = gun:GetPivot():ToObjectSpace(muzzle).Position
    return (tip - Vector3.New(0.305, 0.16, -0.001) * visualScale).Magnitude
  end
  local offset = state.appearanceAdapter.muzzleOffset
  local mountError = (vector(calibration.muzzleOffset) - vector(offset)).Magnitude
  assert(mountError < POSE_TOLERANCE, "炮口挂点偏离当前外观标定")
  local detail
  if appearance.resolvedKey == manifest.DEFAULT_SHIP_KEY then
    local muzzleError = gun_error("23_中式龙炮炮身", 2)
    local frontError = gun_error("37_中式龙炮炮身", 1)
    assert(muzzleError < POSE_TOLERANCE, "炮口偏离右舷中炮")
    assert(frontError < POSE_TOLERANCE, "基准炮偏离右舷前炮")
    detail = string.format("muzzle=%.6f front=%.6f", muzzleError, frontError)
  else
    local front = vector(ballistics.sample(salvo, 1, 0))
    local rear = vector(ballistics.sample(salvo, stats.columns, 0))
    local base = manifest.get_entry("ship_lv" .. stats.hullTier).calibration
    local authorityScale = stats.scale or 1
    local centerError = ((front + rear) * 0.5 - vector(base.muzzleOffset) * authorityScale).Magnitude
    assert(centerError < POSE_TOLERANCE, "炮列中心偏离当前舰体标定")
    detail = string.format("mount=%.6f gunCenter=%.6f", mountError, centerError)
  end
  return string.format("M0_POSE entry=%s voyage=%s x=%.6f z=%.6f dx=%.6f dz=%.6f progress=%d deck=%.6f %s",
    snapshot.entryId, state.boundVoyageId, ship.Position.x, ship.Position.z, ship.LookVector.x, ship.LookVector.z,
    snapshot.confirmedProgress, deckError, detail)
end

assert(run:IsServer(), "需要游戏端")
local main = require("server.main")
local poses = main.shipBody:list_ship_poses()
local pose
if (main.duelProbe or main.contestProbe) and #poses == 2 then
  for _, candidate in ipairs(poses) do
    if main.runtime.playersByAccount[candidate.accountKey] then
      assert(not pose, "双船剧本仅允许一名玩家")
      pose = candidate
    end
  end
  assert(pose, "双船剧本缺少玩家船")
else
  assert(#poses == 1, "试航需要单人单船")
  pose = poses[1]
end
local account = pose.accountKey
local character = main.runtime.playersByAccount[account].Character
local session = require("server.rules.session_registry").get_session(main.runtime.registry, account)
local calibration = appearance_for(session.combat).calibration
local deckError = check_deck(main.shipBody:get_ship_unit(account):GetPivot(), character, calibration)
local route = main.routeTracker:get_route()
local progress = main.routeTracker:get_progress(account)
local berths = require("common.domain.scene_config").get_scene().harbor.berths
local atBerth = false
for _, berth in ipairs(berths) do
  if (vector(berth) - vector(pose.position)).Magnitude < BERTH_TOLERANCE_METERS then atBerth = true end
end
local north = route.checkpoints[1]
local clearance = "none"
-- 斜向碰撞会沿岸滑动，按停船后的实际横坐标重测同向球心接触点。
if pose.position.z <= north.z + NORTH_PROBE_MARGIN_METERS and pose.position.z > route.islandCenter.z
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
  encode(route.checkpoints), tostring(atBerth), encode(require("common.domain.route_config").get_approach()),
  progress and progress.opId or "none")
