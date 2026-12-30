-- M2 七阶外观交叉验证探针：仅由 m2_hulls.ps1 逐例替换以下配置锚点后注入 Studio 客户端。
local targetTier = 1
local skinKey = ""
local tenKillScaled = false
local direction = "up"
local fromKey = "ship_lv2"
local expectedPresetUri = ""
local expectedCannon = 3
local expectedTorpedo = 1
local runTag = "offline"

local PREFIX = "M2_HULL"
local PROBE_PREFIX = "M2_HULL_PROBE_"
local PIVOT_EPSILON = 1e-3

local phase = "guard"
local hull, presentation, camera, previousTarget
local hullNamePrefix
local cleanupProblems = {}
local growth_module, ship_stats_module, manifest_module, presentation_module
local weapons_module, ballistics_module

local function token(value)
  return tostring(value):gsub("%s+", "_"):sub(1, 160)
end

local function check(condition, code, detail)
  assert(condition, code .. (detail ~= nil and (":" .. tostring(detail)) or ""))
end

local function near_vec(actual, expected, epsilon)
  return actual ~= nil and expected ~= nil
    and math.abs(actual.x - expected.x) <= epsilon
    and math.abs(actual.y - expected.y) <= epsilon
    and math.abs(actual.z - expected.z) <= epsilon
end

local function scale_vec(vec, factor)
  return { x = vec.x * factor, y = vec.y * factor, z = vec.z * factor }
end

local function fixed_rng(minValue)
  return minValue
end

local function contains(list, target)
  for _, value in ipairs(list or {}) do
    if value == target then return true end
  end
  return false
end

-- 沿正式经验与选卡链升阶： hull 技能必须在必出 choices 中，填充其他合法技能使其成为本次最后学习项。
local function build_up(tierLimit)
  local value = growth_module.new()
  local trace = { "1" }
  check(growth_module.hull_tier(value.skills, value.level) == 1, "initial_tier_not_one")
  for nextTier = 2, tierLimit do
    local skillId = 25 + nextTier
    local info = assert(growth_module.skill_info(skillId), "missing_hull_skill")
    local minLevel = info.minLevel
    local delta = growth_module.level_info(minLevel).totalXp * 4
      - growth_module.cumulative_xp_quarters(value)
    check(delta >= 0 and delta % 1 == 0, "xp_delta_invalid", delta)
    local granted = growth_module.grant_xp(value, delta, fixed_rng, minLevel)
    check(granted.ok, "grant_xp_failed", granted.reason)
    value = granted.growth
    check(value.level == minLevel, "grant_level_mismatch", value.level)
    while growth_module.pending_count(value) > 1 do
      local legal = growth_module.legal_skills(value.skills, #value.skills + 1)
      local chosenId
      for _, id in ipairs(legal) do
        if id < 27 or id > 32 then
          chosenId = id
          break
        end
      end
      chosenId = chosenId or legal[1]
      local picked = growth_module.choose(value, chosenId, fixed_rng)
      check(picked.ok, "filler_choose_failed", picked.reason)
      value = picked.growth
    end
    value = growth_module.ensure_choices(value, fixed_rng)
    check(contains(value.choices, skillId), "hull_skill_not_offered", skillId)
    local chosen = growth_module.choose(value, skillId, fixed_rng)
    check(chosen.ok, "hull_choose_failed", chosen.reason)
    value = chosen.growth
    check(growth_module.hull_tier(value.skills, value.level) == nextTier, "up_tier_mismatch", nextTier)
    trace[#trace + 1] = tostring(nextTier)
  end
  return value, table.concat(trace, ">")
end

-- 从正式选卡得到的 7 阶状态执行正式死亡惩罚，逐次核对 hull_tier 不跳阶直到目标阶。
local function build_down(tierLimit)
  local value = build_up(7)
  local trace, lastTier, penalties = { "7" }, 7, 0
  while growth_module.hull_tier(value.skills, value.level) > tierLimit do
    local result = growth_module.apply_death_penalty(value, fixed_rng)
    check(result.ok, "death_penalty_failed", result.reason)
    value = result.growth
    penalties = penalties + 1
    check(penalties < growth_module.MAX_LEVEL, "death_penalty_overflow")
    local nextTier = growth_module.hull_tier(value.skills, value.level)
    check(nextTier == lastTier or nextTier == lastTier - 1, "down_tier_skip", lastTier .. "_" .. nextTier)
    lastTier = nextTier
    if trace[#trace] ~= tostring(nextTier) then trace[#trace + 1] = tostring(nextTier) end
  end
  local finalTier = growth_module.hull_tier(value.skills, value.level)
  check(finalTier == tierLimit, "down_tier_mismatch", finalTier)
  return value, penalties, table.concat(trace, ">")
end

local function count_probe_hulls(world)
  local count = 0
  for _, child in ipairs(world:GetChildren()) do
    local name = tostring(child.Name)
    if name:sub(1, #hullNamePrefix) == hullNamePrefix then count = count + 1 end
  end
  return count
end

local function check_attachment(label)
  check(presentation:get_bound_ship_unit() == hull, "bound_to_wrong_hull", label)
  local handle = presentation.state.appearanceHandle
  check(handle and handle.rootUnit, "attach_failed", label)
  local root = handle.rootUnit
  check(root.Parent == hull and hull.ModelVisible == false, "attach_parent", label)
  check(not root.CanCollide and not root.CanQuery and not root.CanTouch and not root.PhysicsActive,
    "attach_collision", label)
  return handle
end

local function verify_follow(handle)
  local maxError = 0
  local origins = {
    { 0, 0, 0, 0 },
    { 2, 0.4, -3, 90 },
    { -4, 0.8, 1, 180 },
    { 5, 1.1, -6, 270 },
  }
  for index, pose in ipairs(origins) do
    phase = "follow:" .. tostring(index)
    hull:PivotTo(CFrame.New(-72 + pose[1], 5 + pose[2], 90 + pose[3])
      * CFrame.FromEulerAnglesYXZ(0, math.rad(pose[4]), 0))
    local shipPivot = hull:GetPivot()
    presentation.hooks.onHeartbeat({}, 0, 0)
    local relative = shipPivot:ToObjectSpace(handle.rootUnit:GetPivot())
    local expected = handle.localPivot
    local posError = (relative.Position - expected.Position).Magnitude
    local rotError = math.max(
      (relative.LookVector - expected.LookVector).Magnitude,
      (relative.RightVector - expected.RightVector).Magnitude
    )
    maxError = math.max(maxError, posError, rotError)
    check(posError < PIVOT_EPSILON and rotError < PIVOT_EPSILON, "follow_pivot",
      string.format("%s_%d_%.6f", tostring(index), 0, math.max(posError, rotError)))
  end
  return maxError
end

local function check_salvo_samples(salvo, count)
  local inFlight = salvo.inFlight
  local inFlightCount = type(inFlight) == "table" and #inFlight or -1
  check(inFlightCount == count, "inflight_count", inFlightCount)
  local positions = {}
  for index = 1, count do
    check(inFlight[index] == index, "inflight_index", index)
    positions[index] = ballistics_module.sample(salvo, index, salvo.firedAt)
  end
  for left = 1, count do
    for right = left + 1, count do
      local a, b = positions[left], positions[right]
      local dx, dy, dz = a.x - b.x, a.y - b.y, a.z - b.z
      check(math.sqrt(dx * dx + dy * dy + dz * dz) > 1e-4, "salvo_offset_overlap", left .. "_" .. right)
    end
  end
end

local function run_case()
  local world = game:GetService("World")
  local all = manifest_module.get_manifest()
  local modelKey = skinKey ~= "" and skinKey or ("ship_lv" .. tostring(targetTier))
  local baseKey = "ship_lv" .. tostring(targetTier)
  local k = tenKillScaled and manifest_module.TEN_KILL_LINEAR_SCALE or 1
  local visualScale = manifest_module.SHIP_VISUAL_SCALE * k
  local streak = tenKillScaled and require("common.domain.bounty_rules").GODLIKE_STREAK or 0
  local skinLabel = skinKey ~= "" and skinKey or "base"

  phase = "manifest"
  local entry = assert(manifest_module.get_entry(modelKey, all), "unknown_model_key")
  check(entry.category == manifest_module.CATEGORIES.SHIP, "not_ship_category", entry.category)
  check(entry.status ~= manifest_module.STATUSES.PENDING and type(entry.prefabUri) == "string"
    and #entry.prefabUri > 0, "model_not_migrated", entry.status)
  check(entry.prefabUri == expectedPresetUri, "manifest_uri_mismatch", entry.prefabUri)
  check(fromKey ~= modelKey, "switch_same_key", fromKey)
  if skinKey == "" then
    check(entry.shipKind == "base" and entry.tier == targetTier, "base_manifest_tier", tostring(entry.tier))
  else
    check(entry.shipKind == "skin", "skin_manifest_kind", tostring(entry.shipKind))
  end

  phase = "growth"
  local growthState, tierSource, penalties, trace
  if direction == "up" then
    growthState, trace = build_up(targetTier)
    tierSource, penalties = "card_choose", 0
  elseif direction == "down" then
    growthState, penalties, trace = build_down(targetTier)
    tierSource = "death_penalty"
  else
    error("invalid_direction:" .. tostring(direction))
  end
  local ship = ship_stats_module.resolve({
    growth = growthState,
    skinKey = skinKey ~= "" and skinKey or nil,
    ammoId = 1,
  })
  check(growth_module.hull_tier(growthState.skills, growthState.level) == targetTier,
    "growth_tier_mismatch")
  check(ship.hullTier == targetTier, "stats_tier_mismatch", ship.hullTier)
  check(ship.cannonCount == expectedCannon and ship_stats_module.cannon_count(ship.hullTier) == expectedCannon,
    "cannon_count_stat", ship.cannonCount)
  check(ship.torpedoCount == expectedTorpedo and ship_stats_module.torpedo_count(ship.hullTier) == expectedTorpedo,
    "torpedo_count_stat", ship.torpedoCount)
  check(weapons_module.shot_count("cannon", ship.hullTier) == expectedCannon
    and weapons_module.shot_count("torpedo", ship.hullTier) == expectedTorpedo, "shot_count_helper")
  if skinKey ~= "" then check(ship.skinKey == skinKey, "stats_skin_key", tostring(ship.skinKey)) end

  phase = "world"
  hullNamePrefix = require("common.core.constants").SHIP_UNIT_NAME_PREFIX .. PROBE_PREFIX
  check(count_probe_hulls(world) == 0, "pre_residual_probe_hull")
  camera = game:GetService("CameraService").LiveCamera
  previousTarget = camera.TrackingUnit
  hull = assert(game:CreateUnit("RenderUnit", {
    Parent = world,
    Name = hullNamePrefix .. runTag,
    RenderMeshId = "official://mesh/20201038",
    SkinId = "official://skin/20201038_0",
    CFrame = CFrame.New(-72, 5, 90),
  }), "hull_create_failed")
  check(hull.ModelVisible == true, "hull_initial_visible")
  local voyageId = PROBE_PREFIX .. runTag

  phase = "switch_from_plan"
  presentation = presentation_module.create({
    shipKey = fromKey,
    fallbackShipKey = fromKey,
    tenKillScaled = tenKillScaled,
    manifest = all,
  })
  local fromAdapter = presentation:get_appearance_adapter()
  check(fromAdapter.presetUri == manifest_module.get_entry(fromKey, all).prefabUri, "from_plan_fallback")
  check(fromAdapter.presetUri ~= expectedPresetUri, "from_preset_not_distinct")

  phase = "switch_from_attach"
  local ownSnapshot = {
    entryId = "m2_hull_probe_entry", voyageId = voyageId, connectionEpoch = 1,
    controllable = false, combat = { hp = 500 },
  }
  presentation.hooks.onSnapshotApplied({}, ownSnapshot)
  presentation.hooks.onBindPresentation({}, ownSnapshot, nil)
  verify_follow(check_attachment("from"))

  phase = "target_plan"
  ownSnapshot.combat = {
    hp = ship.maxHp, hullTier = ship.hullTier, skin = ship.skinKey, streak = streak,
  }
  presentation.hooks.onSnapshotApplied({}, ownSnapshot)
  local targetAdapter = presentation:get_appearance_adapter()
  local targetHandle = check_attachment("target")
  presentation.hooks.onSnapshotApplied({}, ownSnapshot)
  check(check_attachment("repeat").rootUnit == targetHandle.rootUnit, "snapshot_reattached")
  check(#hull:GetChildren() == 1, "switch_residual_children")
  local plan = require("client.rules.ship_appearance_resolver").resolve({
    shipKey = modelKey,
    fallbackShipKey = baseKey,
    tenKillScaled = tenKillScaled,
    manifest = all,
  })
  check(targetAdapter.presetUri == expectedPresetUri and targetAdapter.id == plan.adapterId
    and plan.mode == manifest_module.APPEARANCE_MODES.PRESET
    and plan.adapterKind == "preset"
    and plan.requestedKey == modelKey
    and plan.resolvedKey == modelKey
    and plan.fallbackFrom == nil
    and plan.presetUri == entry.prefabUri
    and plan.presetUri == expectedPresetUri, "target_plan_mismatch",
    tostring(plan.mode) .. "/" .. tostring(plan.resolvedKey))
  check(plan.tenKillScaled == tenKillScaled
    and math.abs(plan.scaleMultiplier - visualScale) <= 1e-6
    and math.abs(plan.scale - entry.calibration.uniformScale * visualScale) <= 1e-5, "plan_scale")
  check(near_vec(plan.localOffset, {
    x = entry.calibration.localOffset.x * visualScale,
    y = (entry.calibration.localOffset.y + entry.calibration.waterlineOffsetY) * visualScale,
    z = entry.calibration.localOffset.z * visualScale,
  }, 1e-4), "plan_local_offset")
  local expectedDeck = scale_vec(entry.calibration.deckOffset, visualScale)
  local expectedMuzzle = scale_vec(entry.calibration.muzzleOffset, visualScale)
  check(near_vec(plan.deckOffset, expectedDeck, 1e-4)
    and near_vec(targetAdapter.deckOffset, expectedDeck, 1e-4)
    and near_vec(plan.muzzleOffset, expectedMuzzle, 1e-4)
    and near_vec(targetAdapter.muzzleOffset, expectedMuzzle, 1e-4), "mount_offsets")

  phase = "target_attach"
  check(targetHandle.presetUri == expectedPresetUri
    and near_vec(targetHandle.localPivot.Position, plan.localOffset, 1e-4), "target_handle_pivot")
  local maxPivotError = verify_follow(targetHandle)

  local pose = {
    accountKey = "m2_hull_probe_account",
    entryId = ownSnapshot.entryId,
    voyageId = voyageId,
    position = { x = 20, y = 0.5, z = -30 },
    headingDeg = 0,
    scale = k,
  }
  local baseMount = assert(manifest_module.get_entry(baseKey, all)).calibration.muzzleOffset
  local counts = {}
  for _, weapon in ipairs({ "cannon", "torpedo" }) do
    phase = "shots:" .. weapon
    local expected = weapon == "cannon" and expectedCannon or expectedTorpedo
    local firedAt = 1000 + targetTier
    local snapshot, snapshotReason = weapons_module.snapshot(ship, weapon, firedAt)
    check(snapshot ~= nil, "snapshot_failed", snapshotReason)
    check(snapshot.count == expected and snapshot.hullTier == targetTier, "snapshot_count", snapshot.count)
    local shot, shotReason = ballistics_module.project(ship, pose, {
      weapon = weapon,
      aimMode = "drag",
      direction = { x = 1, z = 0 },
      rangeFraction = 0.8,
    }, firedAt, "m2_hull_probe:" .. runTag .. ":" .. weapon)
    check(shot ~= nil and shot.salvo ~= nil, "project_failed", shotReason)
    check(shot.count == expected and shot.salvo.hullTier == targetTier
      and math.abs(shot.salvo.scale - k) <= 1e-6, "salvo_meta", shot.count)
    check_salvo_samples(shot.salvo, expected)
    if weapon == "cannon" then
      local origin = shot.salvo.origin
      check(math.abs(origin.x - (pose.position.x + baseMount.x * k)) <= 1e-4
        and math.abs(origin.y - (pose.position.y + baseMount.y * k)) <= 1e-4,
        "cannon_mount_origin")
    else
      check(shot.salvo.origin.y < pose.position.y, "torpedo_below_waterline")
    end
    counts[weapon] = shot.count
  end

  phase = "detach_target"
  local detachReason
  if skinKey == "skin_10" then
    detachReason = "destroy"
  else
    if tenKillScaled then
      detachReason = "death"
      ownSnapshot.combat = { hp = 0, death = { id = runTag, reviveAt = 1234 } }
    else
      detachReason = "voyage"
      ownSnapshot.voyageId = voyageId .. "_next"
    end
    presentation.hooks.onSnapshotApplied({}, ownSnapshot)
    check(hull.ModelVisible == true, "detach_hull_visible")
    check(#hull:GetChildren() == 0, "detach_residual_children")
  end
  hull:Destroy()
  hull = nil
  presentation.hooks.onHeartbeat({}, 0, 0)
  check(not presentation:get_bound_ship_unit() and not presentation.state.appearanceHandle, "still_bound")
  phase = "residual_check"
  local residual = count_probe_hulls(world)
  check(residual == 0, "residual_probe_hull", residual)

  return string.format(
    "%s ok=true case=%s tier=%d skin=%s scaled=%s direction=%s tierSource=%s level=%d skills=%d penalties=%d trace=%s fromKey=%s key=%s resolvedKey=%s presetUri=%s scale=%.6f follows=4 pivotErr=%.6f cannon=%d torpedo=%d detach=%s residual=%d cleanup=ok",
    PREFIX, runTag, targetTier, skinLabel, tostring(tenKillScaled), direction, tierSource,
    growthState.level, #growthState.skills, penalties, trace, fromKey, modelKey, plan.resolvedKey,
    plan.presetUri, plan.scale, maxPivotError, counts.cannon, counts.torpedo, detachReason, residual
  )
end

local okRun, runService = pcall(function() return game:GetService("RunService") end)
if not (okRun and runService and type(runService.IsStudio) == "function"
    and runService:IsStudio() == true and type(runService.IsClient) == "function"
    and runService:IsClient() == true) then
  return PREFIX .. " ok=false err=not_studio_client phase=guard cleanup=ok detail=probe_requires_studio_client"
end

local okRunEnv, runError = pcall(function()
  growth_module = require("common.domain.growth")
  ship_stats_module = require("common.domain.ship_stats")
  manifest_module = require("common.assets.migrated_manifest")
  presentation_module = require("client.host.ship_presentation")
  weapons_module = require("common.domain.weapons")
  ballistics_module = require("common.domain.ballistics")
end)
if not okRunEnv then
  return PREFIX .. " ok=false err=module_require_failed phase=require cleanup=ok detail=" .. token(runError)
end

local ok, receiptOrError = xpcall(run_case, function(err) return tostring(err) end)
if presentation then
  local stopped, stopErr = pcall(presentation.stop, presentation)
  if not stopped then cleanupProblems[#cleanupProblems + 1] = "stop:" .. tostring(stopErr) end
end
if camera and previousTarget then camera.TrackingUnit = previousTarget end
if hull then
  local okChildren, children = pcall(function() return hull:GetChildren() end)
  if okChildren and type(children) == "table" then
    for _, child in ipairs(children) do
      local okDestroy, destroyErr = pcall(function() child:Destroy() end)
      if not okDestroy then cleanupProblems[#cleanupProblems + 1] = "child:" .. tostring(destroyErr) end
    end
  end
  pcall(function() hull.ModelVisible = true end)
  local okLeft, left = pcall(function() return hull:GetChildren() end)
  if not okLeft or #left > 0 then cleanupProblems[#cleanupProblems + 1] = "residual_children" end
  local okHullDestroy, hullDestroyErr = pcall(function() hull:Destroy() end)
  hull = nil
  if not okHullDestroy then cleanupProblems[#cleanupProblems + 1] = "destroy:" .. tostring(hullDestroyErr) end
end

local cleanup = #cleanupProblems == 0 and "ok" or table.concat(cleanupProblems, ",")
if ok and cleanup ~= "ok" then
  return PREFIX .. " ok=false err=cleanup_failed phase=cleanup cleanup=" .. token(cleanup)
end
if not ok then
  local message = tostring(receiptOrError)
  local code, detail = message:match("^.-:%d+: ([%w_]+):(.*)$")
  if not code then code, detail = message:match("^([%w_]+):(.*)$") end
  if not code then code, detail = "runtime_error", message end
  return string.format("%s ok=false err=%s phase=%s cleanup=%s detail=%s",
    PREFIX, token(code), token(phase), token(cleanup), token(detail))
end
return receiptOrError
