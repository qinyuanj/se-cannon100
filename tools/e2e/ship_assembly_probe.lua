local shipKey = "ship_lv1"
-- M0 船体装配实机探针：Studio 单船校验，输出单行 M0_ASSEMBLY，异常时解绑并销毁临时船体。
local okRun, runService = pcall(function() return game:GetService("RunService") end)
if not (okRun and runService and type(runService.IsStudio) == "function" and runService:IsStudio() == true) then
  return "M0_ASSEMBLY ok=false key=" .. shipKey .. " err=not_studio phase=guard cleanup=ok detail=probe requires Studio"
end

local manifest = require("common.assets.migrated_manifest")
local presentation = require("client.host.ship_presentation")
local phase, hull, adapter, active = "init", nil, nil, nil
local cleanupProblems = {}

local function check(condition, code, detail)
  assert(condition, code .. (detail and (":" .. detail) or ""))
end
local function near(actual, expected)
  return type(actual) == "table"
    and math.abs(actual.x - expected.x) <= 1e-5
    and math.abs(actual.y - expected.y) <= 1e-5
    and math.abs(actual.z - expected.z) <= 1e-5
end
local function colors(unit)
  return table.concat({ tostring(unit.ModelColor1), tostring(unit.ModelColor2), tostring(unit.ModelColor3), tostring(unit.ModelColor4) }, "|")
end

local ok, result = pcall(function()
  phase = "manifest"
  local all = manifest.get_manifest()
  local entry = assert(manifest.get_entry(shipKey, all), "unknown_ship_key:" .. shipKey)
  check(entry.category == manifest.CATEGORIES.SHIP, "not_ship", tostring(entry.category))
  check(entry.status ~= manifest.STATUSES.PENDING and type(entry.prefabUri) == "string" and #entry.prefabUri > 0,
    "not_migrated", tostring(entry.status))
  local baseline, calibration = entry.sourceBaseline, entry.calibration
  local spline, negative = baseline.splineRecordCount or 0, baseline.negativeScaleRecordCount or 0
  local expected = baseline.childCount + spline * 2

  phase = "reference"
  local referenceUnits = assert(game:GetService("AssetService"):LoadUnitAssetByData(entry.prefabUri, {
    Position = Vector3.New(0, 0, 0),
  }), "reference_load_failed")
  local referenceRoot = assert(type(referenceUnits) == "table" and referenceUnits[1], "reference_load_failed")
  local rawRef = {}
  local refOk, refErr = pcall(function()
    local referencePivot = referenceRoot:GetPivot()
    for _, part in ipairs(referenceRoot:GetDescendants()) do
      if part.RenderMeshId then
        local name = tostring(part.Name)
        check(rawRef[name] == nil, "duplicate", name)
        rawRef[name] = {
          scale = part.Scale,
          localCF = referencePivot:ToObjectSpace(part:GetPivot()),
          mesh = part.RenderMeshId,
          skin = part.SkinId,
          colors = colors(part),
        }
      end
    end
  end)
  local refDestroyed, refDestroyErr = pcall(function() referenceRoot:Destroy() end)
  check(refOk, "reference", tostring(refErr))
  check(refDestroyed, "reference_destroy", tostring(refDestroyErr))
  check(next(rawRef) ~= nil, "reference_empty")

  phase = "world"
  hull = assert(game:CreateUnit("RenderUnit", {
    Parent = game:GetService("World"),
    Name = "M0_ASSEMBLY_PROBE_" .. shipKey,
    RenderMeshId = "official://mesh/20201038",
    SkinId = "official://skin/20201038_0",
    CFrame = CFrame.New(-72, 5, 90),
  }), "hull_create_failed")
  check(hull.ModelVisible == true, "hull_visibility")

  local function runState(scaled)
    local state = scaled and "scaled" or "normal"
    local k = scaled and manifest.TEN_KILL_LINEAR_SCALE or 1
    local visualScale = manifest.SHIP_VISUAL_SCALE * k
    phase = state .. ":plan"
    hull:PivotTo(CFrame.New(-72, 5, 90))
    local plan
    adapter, plan = presentation.create_manifest_appearance_adapter({ shipKey = shipKey, tenKillScaled = scaled, manifest = all })
    check(plan.mode == "preset" and plan.adapterKind == "preset" and plan.resolvedKey == shipKey
      and plan.presetUri == entry.prefabUri and plan.adapterId == "ship_preset:" .. shipKey
      and plan.tenKillScaled == scaled, "plan", tostring(plan.mode) .. "/" .. tostring(plan.resolvedKey))
    check(math.abs(plan.scale - calibration.uniformScale * visualScale) <= 1e-5
      and math.abs(plan.localYawDeg - calibration.forwardYawDeg) <= 1e-5, "plan_calibration")
    local localOffset = { x = calibration.localOffset.x * visualScale, y = (calibration.localOffset.y + calibration.waterlineOffsetY) * visualScale, z = calibration.localOffset.z * visualScale }
    local deck = { x = calibration.deckOffset.x * visualScale, y = calibration.deckOffset.y * visualScale, z = calibration.deckOffset.z * visualScale }
    local muzzle = { x = calibration.muzzleOffset.x * visualScale, y = calibration.muzzleOffset.y * visualScale, z = calibration.muzzleOffset.z * visualScale }
    check(near(plan.localOffset, localOffset) and near(plan.deckOffset, deck) and near(plan.muzzleOffset, muzzle)
      and near(adapter.deckOffset, deck) and near(adapter.muzzleOffset, muzzle), "grip_offset")
    check(type(adapter.attach) == "function" and type(adapter.follow) == "function" and type(adapter.detach) == "function", "adapter_api")

    phase = state .. ":attach"
    active = assert(adapter.attach(hull, { voyageId = "m0_assembly_probe_" .. state }), "attach_failed")
    local root = assert(active.rootUnit, "attach_root")
    check(not hull.ModelVisible and root.Parent == hull, "attach_state")
    check(not root.CanCollide and not root.CanQuery and not root.CanTouch and not root.PhysicsActive, "collision", "root")

    phase = state .. ":scan"
    local count, mirrored, replaced = 0, 0, 0
    local items, names = {}, {}
    for _, part in ipairs(root:GetDescendants()) do
      if part.RenderMeshId then
        local name = tostring(part.Name)
        check(not part.CanCollide and not part.CanQuery and not part.CanTouch and not part.PhysicsActive, "collision", name)
        check(part.ModelVisible and type(part.SkinId) == "string" and #part.SkinId > 0, "render", name)
        check(items[name] == nil, "duplicate", name)
        local scale = part.Scale
        if scale.x < 0 or scale.y < 0 or scale.z < 0 then mirrored = mirrored + 1 end
        if part.PhysicsActive == nil then replaced = replaced + 1 end
        local ref = assert(rawRef[name], "missing_reference:" .. name)
        check(ref.mesh == part.RenderMeshId and ref.skin == part.SkinId, "mesh_skin", name)
        check(ref.colors == colors(part), "colors", name)
        check((scale.x < 0) == (ref.scale.x < 0)
          and (scale.y < 0) == (ref.scale.y < 0)
          and (scale.z < 0) == (ref.scale.z < 0), "mirror_axis", name)
        local delta = math.max(
          math.abs(scale.x - ref.scale.x * visualScale),
          math.abs(scale.y - ref.scale.y * visualScale),
          math.abs(scale.z - ref.scale.z * visualScale)
        )
        check(delta < 3e-5, "scale", name .. " delta=" .. tostring(delta))
        count = count + 1
        items[name], names[count] = part, name
      end
    end
    check(count == expected, "model_count", count .. "/" .. expected)
    check((negative == 0 and mirrored == 0) or (negative > 0 and mirrored > 0), "mirror", mirrored .. "/" .. negative)
    if spline == 0 then check(mirrored == negative, "mirror_count", mirrored .. "/" .. negative) end

    for directionIndex, yaw in ipairs({ 0, 90, 180, 270 }) do
      phase = state .. ":follow:" .. tostring(yaw)
      hull:PivotTo(CFrame.New(-70 + directionIndex, 5 + directionIndex * 0.2, 90 - directionIndex)
        * CFrame.FromEulerAnglesYXZ(0, math.rad(yaw), 0))
      local base = hull:GetPivot()
      adapter.follow(active, base)
      for _, name in ipairs(names) do
        local part = items[name]
        local cf = base:ToObjectSpace(part:GetPivot())
        local ref = rawRef[name].localCF
        local posErr = (cf.Position - ref.Position * visualScale).Magnitude
        local rotErr = math.max((cf.LookVector - ref.LookVector).Magnitude, (cf.RightVector - ref.RightVector).Magnitude)
        check(posErr < 1e-3 and rotErr < 1e-3, "follow", name .. " yaw=" .. yaw .. " pos=" .. posErr .. " rot=" .. rotErr)
      end
    end

    phase = state .. ":detach"
    local detachOk, detachErr = pcall(adapter.detach, active, hull)
    active = nil
    check(detachOk, "detach", tostring(detachErr))
    check(hull.ModelVisible == true, "detach_visibility")
    local children = hull:GetChildren()
    check(#children == 0, "detach_residual", tostring(#children))
    return { n = count, mirrored = mirrored, replaced = replaced }
  end

  local normal = runState(false)
  local scaled = runState(true)
  phase = "destroy"
  local destroyedOk, destroyedErr = pcall(function() hull:Destroy() end)
  check(destroyedOk, "destroy", tostring(destroyedErr))
  hull = nil
  return { normal = normal, scaled = scaled, expected = expected }
end)

if active and adapter and hull then
  local detached, detachErr = pcall(adapter.detach, active, hull)
  active = nil
  if not detached then cleanupProblems[#cleanupProblems + 1] = "detach:" .. tostring(detachErr) end
end
if hull then
  if hull.ModelVisible ~= true then cleanupProblems[#cleanupProblems + 1] = "hull_visible_false" end
  local okChildren, children = pcall(function() return hull:GetChildren() end)
  if not okChildren or type(children) ~= "table" or #children > 0 then cleanupProblems[#cleanupProblems + 1] = "residual_children" end
  local destroyed, destroyErr = pcall(function() hull:Destroy() end)
  hull = nil
  if not destroyed then cleanupProblems[#cleanupProblems + 1] = "destroy:" .. tostring(destroyErr) end
end

if not ok then
  local message = tostring(result):gsub("[\r\n]+", " ")
  local code, detail = message:match("^.-:%d+: ([%w_]+):(.*)$")
  if not code then code, detail = message:match("^([%w_]+):(.*)$") end
  if not code then code, detail = "runtime_error", message end
  local cleanup = #cleanupProblems == 0 and "ok" or table.concat(cleanupProblems, ",")
  return string.format("M0_ASSEMBLY ok=false key=%s err=%s phase=%s cleanup=%s detail=%s", shipKey, code, tostring(phase), cleanup, tostring(detail))
end
if #cleanupProblems > 0 then
  return "M0_ASSEMBLY ok=false key=" .. shipKey .. " err=cleanup_failed phase=" .. tostring(phase) .. " cleanup=" .. table.concat(cleanupProblems, ",")
end
local normal, scaled = result.normal, result.scaled
return string.format("M0_ASSEMBLY ok=true key=%s normal=%d scaled=%d directions=4 mirrored=%d expected=%d scaledMirrored=%d replaced=%d",
  shipKey, normal.n, scaled.n, normal.mirrored, result.expected, scaled.mirrored, scaled.replaced)
