-- 标定偏移以米计，偏航以度计。未迁入项的标识留 nil，查询返回独立深拷贝。
local migrated_manifest = {}

migrated_manifest.SCHEMA_VERSION = 1

migrated_manifest.CATEGORIES = {
  SHIP = "ship",
  PROJECTILE = "projectile",
  ISLAND = "island",
}

migrated_manifest.BATCHES = {
  PILOT = "pilot",
  BATCH1_REST = "batch1_rest",
  BATCH2 = "batch2",
  BATCH3 = "batch3",
}

migrated_manifest.STATUSES = {
  PENDING = "pending",
  MIGRATED = "migrated",
  MIGRATED_WITH_GAPS = "migrated_with_gaps",
  FALLBACK_REBUILT = "fallback_rebuilt",
}

migrated_manifest.GAP_SEVERITIES = {
  MINOR = "minor",
  MAJOR = "major",
  BLOCKING = "blocking",
}

migrated_manifest.APPEARANCE_MODES = {
  PRESET = "preset",
  FALLBACK_SIMPLIFIED = "fallback_simplified",
}

migrated_manifest.DEFAULT_SHIP_KEY = "ship_lv1"
migrated_manifest.DEFAULT_DECK_OFFSET_Y_METERS = 1.6
migrated_manifest.TEN_KILL_VOLUME_MULTIPLIER = 1.5
migrated_manifest.TEN_KILL_LINEAR_SCALE = migrated_manifest.TEN_KILL_VOLUME_MULTIPLIER ^ (1 / 3)
-- #130 纯表现层船模倍率：使外观船宽与权威受击盒对齐，蛋仔保持 1:1 原尺寸；不参与碰撞与弹道真值。
migrated_manifest.SHIP_VISUAL_SCALE = 1.5

function migrated_manifest.ten_kill_scaled(streak)
  return (streak or 0) >= 10
end

local function copy_vec3(vec, defaultY)
  if type(vec) ~= "table" then
    return { x = 0, y = defaultY or 0, z = 0 }
  end
  return {
    x = vec.x,
    y = vec.y,
    z = vec.z,
  }
end

local function clone_array_of_numbers(list)
  local out = {}
  if type(list) ~= "table" then
    return out
  end
  for index = 1, #list do
    out[index] = list[index]
  end
  return out
end

local function clone_gap(gap)
  if type(gap) ~= "table" then
    return nil
  end
  return {
    partName = gap.partName,
    meshId = gap.meshId,
    recordCount = gap.recordCount,
    severity = gap.severity,
    note = gap.note,
    resolved = gap.resolved,
  }
end

local function clone_gaps(gaps)
  local out = {}
  if type(gaps) ~= "table" then
    return out
  end
  for index = 1, #gaps do
    local cloned = clone_gap(gaps[index])
    if cloned then
      out[#out + 1] = cloned
    end
  end
  return out
end

local function clone_calibration(category, calibration)
  local cal = type(calibration) == "table" and calibration or {}
  local out = {
    localOffset = copy_vec3(cal.localOffset, 0),
    forwardYawDeg = cal.forwardYawDeg,
    uniformScale = cal.uniformScale,
  }
  if category == migrated_manifest.CATEGORIES.SHIP then
    out.waterlineOffsetY = cal.waterlineOffsetY
    out.deckOffset = copy_vec3(cal.deckOffset, migrated_manifest.DEFAULT_DECK_OFFSET_Y_METERS)
    out.muzzleOffset = copy_vec3(cal.muzzleOffset, 0)
  elseif category == migrated_manifest.CATEGORIES.ISLAND then
    out.groundOffsetY = cal.groundOffsetY
  end
  return out
end

local function clone_vfx_bounds(bounds)
  if type(bounds) ~= "table" then
    return nil
  end
  return {
    scaleMultiplier = bounds.scaleMultiplier or 1,
    waterlineCenter = { x = bounds.waterlineCenter.x, z = bounds.waterlineCenter.z },
    waterlineSize = { x = bounds.waterlineSize.x, z = bounds.waterlineSize.z },
    fullCenter = copy_vec3(bounds.fullCenter, 0),
    fullSize = copy_vec3(bounds.fullSize, 0),
    sternZ = bounds.sternZ,
    bowZ = bounds.bowZ,
  }
end

local function clone_source_baseline(baseline)
  if type(baseline) ~= "table" then
    return {}
  end
  local out = {
    childCount = baseline.childCount,
    meshKindCount = baseline.meshKindCount,
    unmatchedMeshRecordCount = baseline.unmatchedMeshRecordCount,
    splineRecordCount = baseline.splineRecordCount,
    negativeScaleRecordCount = baseline.negativeScaleRecordCount,
    instanceCount = baseline.instanceCount,
  }
  if baseline.unmatchedMeshIds ~= nil then
    out.unmatchedMeshIds = clone_array_of_numbers(baseline.unmatchedMeshIds)
  end
  return out
end

local function clone_entry(entry)
  if type(entry) ~= "table" then
    return nil
  end
  return {
    key = entry.key,
    category = entry.category,
    shipKind = entry.shipKind,
    tier = entry.tier,
    skinNumber = entry.skinNumber,
    sourceName = entry.sourceName,
    batch = entry.batch,
    status = entry.status,
    prefabId = entry.prefabId,
    prefabUri = entry.prefabUri,
    collisionCleaned = entry.collisionCleaned,
    sourceBaseline = clone_source_baseline(entry.sourceBaseline),
    calibration = clone_calibration(entry.category, entry.calibration),
    vfxBounds = clone_vfx_bounds(entry.vfxBounds),
    appearanceGaps = clone_gaps(entry.appearanceGaps),
  }
end

local function make_entry(category, spec)
  return {
    key = spec.key,
    category = category,
    shipKind = spec.shipKind,
    tier = spec.tier,
    skinNumber = spec.skinNumber,
    sourceName = spec.sourceName,
    batch = spec.batch,
    status = spec.status or migrated_manifest.STATUSES.PENDING,
    prefabId = spec.prefabId,
    prefabUri = spec.prefabUri,
    collisionCleaned = spec.collisionCleaned == true,
    sourceBaseline = {},
    calibration = {
      localOffset = { x = 0, y = 0, z = 0 },
      forwardYawDeg = 0,
      uniformScale = 1,
    },
    appearanceGaps = {},
  }
end

local SHIP_VFX_BOUNDS = {
  ship_lv1 = { waterlineCenter = { x = 0.004499753, z = -0.003570557 }, waterlineSize = { x = 2.45974795, z = 4.944132487 }, fullCenter = { x = 0.730721951, y = 1.220225016, z = -0.003570557 }, fullSize = { x = 3.912192345, y = 5.250150045, z = 4.944132487 }, sternZ = -2.4756368, bowZ = 2.468495687 },
  ship_lv2 = { waterlineCenter = { x = 0.004499753, z = 0.529871623 }, waterlineSize = { x = 2.45974795, z = 6.011016846 }, fullCenter = { x = 0.730721951, y = 1.220225016, z = 0.608484904 }, fullSize = { x = 3.912192345, y = 5.250150045, z = 6.168243408 }, sternZ = -2.4756368, bowZ = 3.535380046 },
  ship_lv3 = { waterlineCenter = { x = -0.024000168, z = 0.529871623 }, waterlineSize = { x = 2.402748108, z = 6.011016846 }, fullCenter = { x = 0.730721951, y = 1.220225016, z = 0.608484904 }, fullSize = { x = 3.912192345, y = 5.250150045, z = 6.168243408 }, sternZ = -2.4756368, bowZ = 3.535380046 },
  ship_lv4 = { waterlineCenter = { x = -0.024000168, z = 0.440856934 }, waterlineSize = { x = 2.402748108, z = 6.189046224 }, fullCenter = { x = 0.730721951, y = 1.220225016, z = -0.010116577 }, fullSize = { x = 3.912192345, y = 5.250150045, z = 7.40544637 }, sternZ = -2.653666178, bowZ = 3.535380046 },
  ship_lv5 = { waterlineCenter = { x = 0.525491238, z = 0.440856934 }, waterlineSize = { x = 3.501730919, z = 6.189046224 }, fullCenter = { x = 0.731221994, y = 1.220225016, z = -0.010116577 }, fullSize = { x = 3.913192431, y = 5.250150045, z = 7.40544637 }, sternZ = -2.653666178, bowZ = 3.535380046 },
  ship_lv6 = { waterlineCenter = { x = 0.453133424, z = 0.440856934 }, waterlineSize = { x = 3.646446546, z = 6.189046224 }, fullCenter = { x = 0.65886418, y = 1.220225016, z = -0.010116577 }, fullSize = { x = 4.057908058, y = 5.250150045, z = 7.40544637 }, sternZ = -2.653666178, bowZ = 3.535380046 },
  ship_lv7 = { waterlineCenter = { x = 0.440633138, z = 0.38067627 }, waterlineSize = { x = 3.621447245, z = 6.309407552 }, fullCenter = { x = 0.683863799, y = 1.575156093, z = -0.010116577 }, fullSize = { x = 4.107908567, y = 5.416287343, z = 7.40544637 }, sternZ = -2.774027507, bowZ = 3.535380046 },
  skin_01 = { waterlineCenter = { x = -0.065151374, z = 0.276774089 }, waterlineSize = { x = 2.418001493, z = 5.636352539 }, fullCenter = { x = 0.929787954, y = 1.596065243, z = 0.276774089 }, fullSize = { x = 5.034192403, y = 5.09639287, z = 5.636352539 }, sternZ = -2.541402181, bowZ = 3.094950358 },
  skin_02 = { waterlineCenter = { x = -0.004378637, z = 0.286387126 }, waterlineSize = { x = 2.992893219, z = 6.156697591 }, fullCenter = { x = 1.097369194, y = 2.945439577, z = 0.015274048 }, fullSize = { x = 5.494304021, y = 9.013354143, z = 6.698923747 }, sternZ = -2.79196167, bowZ = 3.364735921 },
  skin_03 = { waterlineCenter = { x = 0.024499893, z = 0.262639364 }, waterlineSize = { x = 3.048114777, z = 7.603302002 }, fullCenter = { x = -0.474510511, y = 1.581174294, z = 0.262639364 }, fullSize = { x = 4.046135585, y = 7.673560937, z = 7.603302002 }, sternZ = -3.539011637, bowZ = 4.064290365 },
  skin_04 = { waterlineCenter = { x = -0.085500081, z = -0.715515137 }, waterlineSize = { x = 2.504511515, z = 6.584309896 }, fullCenter = { x = -0.879743099, y = 1.845517, z = -0.715515137 }, fullSize = { x = 4.657502174, y = 7.58839639, z = 6.584309896 }, sternZ = -4.007670085, bowZ = 2.576639811 },
  skin_05 = { waterlineCenter = { x = 0.011384805, z = -0.421106974 }, waterlineSize = { x = 3.512492816, z = 5.828216553 }, fullCenter = { x = -0.74510018, y = 1.5151395, z = -0.332107544 }, fullSize = { x = 5.025462786, y = 7.025877794, z = 6.006215413 }, sternZ = -3.335215251, bowZ = 2.493001302 },
  skin_06 = { waterlineCenter = { x = 0.033843517, z = 0.935531616 }, waterlineSize = { x = 2.49674511, z = 8.19640096 }, fullCenter = { x = -0.717744986, y = 1.443771164, z = 0.935531616 }, fullSize = { x = 4.043994586, y = 5.378151973, z = 8.19640096 }, sternZ = -3.162668864, bowZ = 5.033732096 },
  skin_07 = { waterlineCenter = { x = -0.027541955, z = 1.697036743 }, waterlineSize = { x = 2.289132754, z = 10.379425049 }, fullCenter = { x = -0.589132945, y = 2.814339479, z = 1.697036743 }, fullSize = { x = 4.237236023, y = 7.409091632, z = 10.379425049 }, sternZ = -3.492675781, bowZ = 6.886749268 },
  skin_08 = { waterlineCenter = { x = -0.058887959, z = -0.057642619 }, waterlineSize = { x = 2.131720543, z = 6.757598877 }, fullCenter = { x = -0.797408422, y = 1.912708839, z = -0.045873006 }, fullSize = { x = 4.492647807, y = 6.770509879, z = 6.781138102 }, sternZ = -3.436442057, bowZ = 3.32115682 },
  skin_09 = { waterlineCenter = { x = 0.009999911, z = 0.787297567 }, waterlineSize = { x = 1.798134486, z = 5.746022542 }, fullCenter = { x = -0.5777812, y = 1.506251295, z = 1.213653564 }, fullSize = { x = 3.188262622, y = 5.652431568, z = 6.611836751 }, sternZ = -2.085713704, bowZ = 3.660308838 },
  skin_10 = { waterlineCenter = { x = -0.188895861, z = 0.832829793 }, waterlineSize = { x = 2.5944767, z = 7.062062581 }, fullCenter = { x = -0.797408422, y = 1.911708752, z = 0.88424174 }, fullSize = { x = 4.492647807, y = 6.770509879, z = 7.164886475 }, sternZ = -2.698201497, bowZ = 4.363861084 },
}

local function make_ship_entry(spec)
  local entry = make_entry(migrated_manifest.CATEGORIES.SHIP, spec)
  entry.sourceBaseline = {
    childCount = spec.childCount,
    meshKindCount = spec.meshKindCount,
    unmatchedMeshRecordCount = 0,
    splineRecordCount = spec.splineRecordCount or 0,
    negativeScaleRecordCount = spec.negativeScaleRecordCount or 0,
  }
  entry.calibration.waterlineOffsetY = 0
  entry.calibration.deckOffset = copy_vec3(spec.deckOffset, migrated_manifest.DEFAULT_DECK_OFFSET_Y_METERS)
  entry.calibration.muzzleOffset = copy_vec3(spec.muzzleOffset, 0)
  entry.vfxBounds = clone_vfx_bounds(spec.vfxBounds or SHIP_VFX_BOUNDS[spec.key])
  if spec.splineRecordCount then
    entry.appearanceGaps[1] = {
      partName = "样条帆面",
      meshId = 19000044,
      recordCount = spec.splineRecordCount,
      severity = migrated_manifest.GAP_SEVERITIES.MINOR,
      note = "SE 原生预设只显示方块。按原图控制点、宽度和染色分三段重组，近看有折痕和接缝。",
      resolved = false,
    }
  end
  if spec.recoveredMeshes then
    local baseline = entry.sourceBaseline
    baseline.unmatchedMeshIds = {}
    for index, mesh in ipairs(spec.recoveredMeshes) do
      baseline.unmatchedMeshIds[index] = mesh.meshId
      baseline.unmatchedMeshRecordCount = baseline.unmatchedMeshRecordCount + mesh.recordCount
      entry.appearanceGaps[#entry.appearanceGaps + 1] = {
        partName = mesh.partName,
        meshId = mesh.meshId,
        recordCount = mesh.recordCount,
        severity = migrated_manifest.GAP_SEVERITIES.MINOR,
        note = "原图盘点时缺少同号候选。宿主内已找到原网格和皮肤，重开及普通、十杀尺寸试玩均匹配。",
        resolved = true,
      }
    end
  end
  return entry
end

local function make_island_entry(spec)
  local entry = make_entry(migrated_manifest.CATEGORIES.ISLAND, spec)
  entry.sourceBaseline = {
    instanceCount = spec.instanceCount,
    childCount = spec.childCount,
  }
  entry.calibration.groundOffsetY = spec.groundOffsetY
  return entry
end

local DEFAULT_ENTRIES = {
  make_ship_entry({
    key = "ship_lv1",
    shipKind = "base",
    tier = 1,
    sourceName = "战舰Lv1",
    batch = migrated_manifest.BATCHES.PILOT,
    status = migrated_manifest.STATUSES.FALLBACK_REBUILT,
    prefabUri = "map://preset/1a8bb20849a34b45875609a3889ef5d8",
    collisionCleaned = true,
    deckOffset = { x = 0, y = 0.60, z = -1.57 },
    muzzleOffset = { x = 1.10, y = 0.32, z = 0 },
    childCount = 62,
    meshKindCount = 10,
  }),
  make_ship_entry({
    key = "ship_lv2",
    shipKind = "base",
    tier = 2,
    sourceName = "战舰Lv2",
    batch = migrated_manifest.BATCHES.BATCH2,
    status = migrated_manifest.STATUSES.FALLBACK_REBUILT,
    prefabUri = "map://preset/c13e255f6232411bb27104abc2847636",
    collisionCleaned = true,
    deckOffset = { x = 0, y = 0.6, z = -1.57 },
    muzzleOffset = { x = 1.1, y = 0.32, z = 0 },
    childCount = 71,
    meshKindCount = 10,
  }),
  make_ship_entry({
    key = "ship_lv3",
    shipKind = "base",
    tier = 3,
    sourceName = "战舰Lv3",
    batch = migrated_manifest.BATCHES.BATCH1_REST,
    status = migrated_manifest.STATUSES.FALLBACK_REBUILT,
    prefabUri = "map://preset/42fbcc51f3d04275ab7363e3258fec48",
    collisionCleaned = true,
    deckOffset = { x = 0, y = 1.65, z = -1.57 },
    muzzleOffset = { x = 1.121, y = 0.32, z = 0 },
    childCount = 98,
    meshKindCount = 14,
  }),
  make_ship_entry({
    key = "ship_lv4",
    shipKind = "base",
    tier = 4,
    sourceName = "战舰Lv4",
    batch = migrated_manifest.BATCHES.BATCH2,
    status = migrated_manifest.STATUSES.FALLBACK_REBUILT,
    prefabUri = "map://preset/cacdd671f672461891285eb8c03cbe85",
    collisionCleaned = true,
    deckOffset = { x = 0, y = 1.65, z = -1.57 },
    muzzleOffset = { x = 1.121, y = 0.32, z = 0 },
    childCount = 103,
    meshKindCount = 14,
  }),
  make_ship_entry({
    key = "ship_lv5",
    shipKind = "base",
    tier = 5,
    sourceName = "战舰Lv5",
    batch = migrated_manifest.BATCHES.BATCH2,
    status = migrated_manifest.STATUSES.FALLBACK_REBUILT,
    prefabUri = "map://preset/4cb4d56ffcf4495c88331f00e2328730",
    collisionCleaned = true,
    deckOffset = { x = 0, y = 1.65, z = -1.57 },
    muzzleOffset = { x = 1.121, y = 0.32, z = 0 },
    childCount = 106,
    meshKindCount = 14,
  }),
  make_ship_entry({
    key = "ship_lv6",
    shipKind = "base",
    tier = 6,
    sourceName = "战舰Lv6",
    batch = migrated_manifest.BATCHES.BATCH2,
    status = migrated_manifest.STATUSES.FALLBACK_REBUILT,
    prefabUri = "map://preset/025d0311a89b4faf9a7f7cd3bc482af0",
    collisionCleaned = true,
    deckOffset = { x = 0, y = 1.65, z = -1.57 },
    muzzleOffset = { x = 1.121, y = 0.32, z = 0 },
    childCount = 103,
    meshKindCount = 14,
  }),
  make_ship_entry({
    key = "ship_lv7",
    shipKind = "base",
    tier = 7,
    sourceName = "战舰Lv7",
    batch = migrated_manifest.BATCHES.BATCH1_REST,
    status = migrated_manifest.STATUSES.FALLBACK_REBUILT,
    prefabUri = "map://preset/7cbb1456fe04446fa559a4b222f44a53",
    collisionCleaned = true,
    deckOffset = { x = 0, y = 1.65, z = -1.57 },
    muzzleOffset = { x = 1.121, y = 0.326, z = 0 },
    childCount = 121,
    meshKindCount = 14,
  }),
  make_ship_entry({
    key = "skin_01",
    shipKind = "skin",
    skinNumber = "01",
    sourceName = "前进梅丽号",
    batch = migrated_manifest.BATCHES.BATCH2,
    status = migrated_manifest.STATUSES.FALLBACK_REBUILT,
    prefabUri = "map://preset/8f01bc92372643fe97329fdfa098e018",
    collisionCleaned = true,
    deckOffset = { x = 0, y = 1.2, z = 1.73 },
    muzzleOffset = { x = -0.005, y = 0.957, z = 2.635 },
    childCount = 174,
    meshKindCount = 22,
    negativeScaleRecordCount = 54,
  }),
  make_ship_entry({
    key = "skin_02",
    shipKind = "skin",
    skinNumber = "02",
    sourceName = "千里阳光号",
    batch = migrated_manifest.BATCHES.BATCH3,
    status = migrated_manifest.STATUSES.FALLBACK_REBUILT,
    prefabUri = "map://preset/bab437a32c244f0c91c51c16406bc314",
    collisionCleaned = true,
    deckOffset = { x = 0, y = 1.07, z = 0.23 },
    muzzleOffset = { x = 1.12, y = 1.275, z = 1.246 },
    childCount = 242,
    meshKindCount = 28,
    negativeScaleRecordCount = 37,
  }),
  make_ship_entry({
    key = "skin_03",
    shipKind = "skin",
    skinNumber = "03",
    sourceName = "奥罗·杰克逊号",
    batch = migrated_manifest.BATCHES.BATCH3,
    status = migrated_manifest.STATUSES.MIGRATED_WITH_GAPS,
    prefabUri = "map://preset/53d74d871bc34d5591a14c87566de9c0",
    collisionCleaned = true,
    deckOffset = { x = 0, y = 0.59, z = -0.87 },
    muzzleOffset = { x = 0.85, y = 0.5, z = 0 },
    childCount = 308,
    meshKindCount = 16,
    splineRecordCount = 56,
    negativeScaleRecordCount = 64,
  }),
  make_ship_entry({
    key = "skin_04",
    shipKind = "skin",
    skinNumber = "04",
    sourceName = "莫比迪克号",
    batch = migrated_manifest.BATCHES.BATCH3,
    status = migrated_manifest.STATUSES.MIGRATED_WITH_GAPS,
    prefabUri = "map://preset/2b48ba8808e844c096efa0dc3313237d",
    collisionCleaned = true,
    deckOffset = { x = 0, y = 0.77, z = -0.57 },
    muzzleOffset = { x = 1.06, y = 0.785, z = 0.073 },
    childCount = 260,
    meshKindCount = 15,
    splineRecordCount = 110,
    negativeScaleRecordCount = 30,
    recoveredMeshes = {
      { meshId = 7000611, partName = "哥特栏杆", recordCount = 9 },
    },
  }),
  make_ship_entry({
    key = "skin_05",
    shipKind = "skin",
    skinNumber = "05",
    sourceName = "红色势力号",
    batch = migrated_manifest.BATCHES.BATCH3,
    status = migrated_manifest.STATUSES.MIGRATED_WITH_GAPS,
    prefabUri = "map://preset/9e0d90b5ab83431287bc97dcacb7859c",
    collisionCleaned = true,
    deckOffset = { x = 0, y = 0.82, z = -0.07 },
    muzzleOffset = { x = -0.83, y = 0.73, z = 1.141 },
    childCount = 491,
    meshKindCount = 23,
    splineRecordCount = 87,
    negativeScaleRecordCount = 120,
  }),
  make_ship_entry({
    key = "skin_06",
    shipKind = "skin",
    skinNumber = "06",
    sourceName = "黑珍珠号",
    batch = migrated_manifest.BATCHES.BATCH3,
    status = migrated_manifest.STATUSES.MIGRATED_WITH_GAPS,
    prefabUri = "map://preset/eaa21cbc4aac40d09c43b6bc12538890",
    collisionCleaned = true,
    deckOffset = { x = 0, y = 0.71, z = -0.87 },
    muzzleOffset = { x = 0.7, y = 0.405, z = 0.089 },
    childCount = 390,
    meshKindCount = 19,
    splineRecordCount = 82,
    negativeScaleRecordCount = 132,
  }),
  make_ship_entry({
    key = "skin_07",
    shipKind = "skin",
    skinNumber = "07",
    sourceName = "飞翔的荷兰人号",
    batch = migrated_manifest.BATCHES.BATCH1_REST,
    status = migrated_manifest.STATUSES.MIGRATED_WITH_GAPS,
    prefabUri = "map://preset/7897713e10a04ca0b4f138c7cac03f95",
    collisionCleaned = true,
    deckOffset = { x = 0, y = 1, z = -0.07 },
    muzzleOffset = { x = 0.775, y = 0.67, z = 0.338 },
    childCount = 437,
    meshKindCount = 28,
    splineRecordCount = 102,
    negativeScaleRecordCount = 96,
    recoveredMeshes = {
      { meshId = 7000611, partName = "哥特栏杆", recordCount = 2 },
      { meshId = 7000612, partName = "哥特栏柱", recordCount = 6 },
      { meshId = 6000025, partName = "花园围栏", recordCount = 2 },
    },
  }),
  make_ship_entry({
    key = "skin_08",
    shipKind = "skin",
    skinNumber = "08",
    sourceName = "安妮女王复仇号",
    batch = migrated_manifest.BATCHES.BATCH3,
    status = migrated_manifest.STATUSES.MIGRATED_WITH_GAPS,
    prefabUri = "map://preset/cd1fc7f8fba944a9b9ff3e84fa823ec7",
    collisionCleaned = true,
    deckOffset = { x = 0, y = 0.91, z = 0.43 },
    muzzleOffset = { x = 0.79, y = 0.862, z = -0.072 },
    childCount = 759,
    meshKindCount = 27,
    splineRecordCount = 92,
    negativeScaleRecordCount = 216,
  }),
  make_ship_entry({
    key = "skin_09",
    shipKind = "skin",
    skinNumber = "09",
    sourceName = "沉默玛丽号",
    batch = migrated_manifest.BATCHES.BATCH3,
    status = migrated_manifest.STATUSES.MIGRATED_WITH_GAPS,
    prefabUri = "map://preset/e21c3b1a756d49efadb1ff384c468864",
    collisionCleaned = true,
    deckOffset = { x = 0, y = 1.15, z = -0.07 },
    muzzleOffset = { x = 0.86, y = 0.95, z = 0.33 },
    childCount = 221,
    meshKindCount = 14,
    splineRecordCount = 17,
    negativeScaleRecordCount = 74,
    recoveredMeshes = {
      { meshId = 7000609, partName = "哥特尖顶", recordCount = 4 },
    },
  }),
  make_ship_entry({
    key = "skin_10",
    shipKind = "skin",
    skinNumber = "10",
    sourceName = "努力号",
    batch = migrated_manifest.BATCHES.BATCH2,
    status = migrated_manifest.STATUSES.MIGRATED_WITH_GAPS,
    prefabUri = "map://preset/9e0015eaefd34a24abf6786af4813848",
    collisionCleaned = true,
    deckOffset = { x = 0, y = 0.85, z = 0.43 },
    muzzleOffset = { x = 0.79, y = 0.695, z = 0.08 },
    childCount = 1102,
    meshKindCount = 23,
    splineRecordCount = 92,
    negativeScaleRecordCount = 467,
  }),
  make_entry(migrated_manifest.CATEGORIES.PROJECTILE, {
    key = "projectile_normal",
    sourceName = "普通弹",
    batch = migrated_manifest.BATCHES.PILOT,
    status = migrated_manifest.STATUSES.FALLBACK_REBUILT,
    prefabUri = "map://preset/b9cbbfd518214717b17835fea487fdd5",
    collisionCleaned = true,
  }),
  make_entry(migrated_manifest.CATEGORIES.PROJECTILE, {
    key = "projectile_rocket",
    sourceName = "火箭弹",
    batch = migrated_manifest.BATCHES.PILOT,
    status = migrated_manifest.STATUSES.FALLBACK_REBUILT,
    prefabUri = "map://preset/81ef4140718e4f82be25711bd30237cd",
    collisionCleaned = true,
  }),
  make_entry(migrated_manifest.CATEGORIES.PROJECTILE, {
    key = "projectile_torpedo",
    sourceName = "鱼雷",
    batch = migrated_manifest.BATCHES.PILOT,
    status = migrated_manifest.STATUSES.FALLBACK_REBUILT,
    prefabUri = "map://preset/668de77741b344cd8c98155fe7fab93a",
    collisionCleaned = true,
  }),
  make_island_entry({
    key = "island_2",
    sourceName = "海岛2（组件组421）",
    batch = migrated_manifest.BATCHES.PILOT,
    status = migrated_manifest.STATUSES.FALLBACK_REBUILT,
    prefabUri = "map://preset/ab3fc744cf394d3d8bf4714e72d41a70",
    collisionCleaned = true,
    groundOffsetY = 0,
    instanceCount = 16,
    childCount = 12,
  }),
  make_island_entry({
    key = "island_460",
    sourceName = "组件组460",
    batch = migrated_manifest.BATCHES.BATCH3,
    status = migrated_manifest.STATUSES.FALLBACK_REBUILT,
    prefabUri = "map://preset/eb5edf7c42384764a85f32044aaefd81",
    collisionCleaned = true,
    groundOffsetY = 0.5909,
    instanceCount = 14,
    childCount = 16,
  }),
  make_island_entry({
    key = "island_431",
    sourceName = "组件组431",
    batch = migrated_manifest.BATCHES.BATCH3,
    status = migrated_manifest.STATUSES.FALLBACK_REBUILT,
    prefabUri = "map://preset/36e4c856b0ab449f9e0c217dfa2fc0df",
    collisionCleaned = true,
    groundOffsetY = 3.9409,
    instanceCount = 5,
    childCount = 17,
  }),
}

local function extract_entries(manifest)
  if manifest == nil then
    return DEFAULT_ENTRIES
  end
  if type(manifest) ~= "table" then
    return nil
  end
  if type(manifest.entries) == "table" then
    return manifest.entries
  end
  return manifest
end

function migrated_manifest.get_manifest()
  local entries = {}
  for index = 1, #DEFAULT_ENTRIES do
    entries[index] = clone_entry(DEFAULT_ENTRIES[index])
  end
  return {
    schemaVersion = migrated_manifest.SCHEMA_VERSION,
    entries = entries,
  }
end

local function find_entry(key, manifest)
  if type(key) ~= "string" or #key == 0 then
    return nil
  end
  local entries = extract_entries(manifest)
  if type(entries) ~= "table" then
    return nil
  end
  for index = 1, #entries do
    local entry = entries[index]
    if type(entry) == "table" and entry.key == key then
      return entry
    end
  end
  return nil
end

function migrated_manifest.get_entry(key, manifest)
  return clone_entry(find_entry(key, manifest))
end

local function scale_vfx_bounds(bounds, scaleMultiplier)
  local factor = scaleMultiplier or 1
  local out = clone_vfx_bounds(bounds)
  out.scaleMultiplier = factor
  out.waterlineCenter.x = bounds.waterlineCenter.x * factor
  out.waterlineCenter.z = bounds.waterlineCenter.z * factor
  out.waterlineSize.x = bounds.waterlineSize.x * factor
  out.waterlineSize.z = bounds.waterlineSize.z * factor
  out.fullCenter.x = bounds.fullCenter.x * factor
  out.fullCenter.y = bounds.fullCenter.y * factor
  out.fullCenter.z = bounds.fullCenter.z * factor
  out.fullSize.x = bounds.fullSize.x * factor
  out.fullSize.y = bounds.fullSize.y * factor
  out.fullSize.z = bounds.fullSize.z * factor
  out.sternZ = bounds.sternZ * factor
  out.bowZ = bounds.bowZ * factor
  return out
end

local function simplified_vfx_bounds(hullSize, scaleMultiplier)
  local factor = scaleMultiplier or 1
  local width = (hullSize and hullSize.x or 3.2) * factor
  local height = (hullSize and hullSize.y or 1.4) * factor
  local length = (hullSize and hullSize.z or 5.6) * factor
  return {
    scaleMultiplier = factor,
    waterlineCenter = { x = 0, z = 0 },
    waterlineSize = { x = width, z = length },
    fullCenter = { x = 0, y = height * 0.5, z = 0 },
    fullSize = { x = width, y = height, z = length },
    sternZ = -length * 0.5,
    bowZ = length * 0.5,
    simplified = true,
  }
end

function migrated_manifest.get_vfx_bounds(key, scaleMultiplier, manifest)
  local entry = find_entry(key, manifest)
  if not entry or type(entry.vfxBounds) ~= "table" then
    return nil
  end
  return scale_vfx_bounds(entry.vfxBounds, scaleMultiplier or 1)
end

function migrated_manifest.resolve_vfx_bounds(key, options)
  local opts = type(options) == "table" and options or {}
  local factor = opts.scaleMultiplier or 1
  local bounds = migrated_manifest.get_vfx_bounds(key, factor, opts.manifest)
  if bounds then
    return bounds
  end
  return simplified_vfx_bounds(opts.hullSize, factor)
end

local MIGRATED_READY_STATUSES = {
  [migrated_manifest.STATUSES.MIGRATED] = true,
  [migrated_manifest.STATUSES.MIGRATED_WITH_GAPS] = true,
  [migrated_manifest.STATUSES.FALLBACK_REBUILT] = true,
}

local function is_non_empty_string(value)
  return type(value) == "string" and #value > 0
end

local function is_valid_prefab_uri(value)
  if not is_non_empty_string(value) then
    return false
  end
  return value:match("^map://.+") ~= nil
    or value:match("^custom://.+") ~= nil
    or value:match("^official://.+") ~= nil
end

local function scale_vec3(vec, factor)
  return { x = vec.x * factor, y = vec.y * factor, z = vec.z * factor }
end

local function scale_ship_calibration(calibration, factor)
  return {
    waterlineOffsetY = calibration.waterlineOffsetY * factor,
    localOffset = scale_vec3(calibration.localOffset, factor),
    forwardYawDeg = calibration.forwardYawDeg,
    uniformScale = calibration.uniformScale * factor,
    deckOffset = scale_vec3(calibration.deckOffset, factor),
    muzzleOffset = scale_vec3(calibration.muzzleOffset, factor),
  }
end

local function default_ship_calibration(factor)
  return scale_ship_calibration({
    waterlineOffsetY = 0,
    localOffset = { x = 0, y = 0, z = 0 },
    forwardYawDeg = 0,
    uniformScale = 1,
    deckOffset = { x = 0, y = migrated_manifest.DEFAULT_DECK_OFFSET_Y_METERS, z = 0 },
    muzzleOffset = { x = 0, y = 0, z = 0 },
  }, factor)
end

function migrated_manifest.list_entries(category, manifest)
  local entries = extract_entries(manifest)
  if type(entries) ~= "table" then
    return {}
  end
  local result = {}
  for index = 1, #entries do
    local entry = entries[index]
    if type(entry) == "table" and (category == nil or entry.category == category) then
      result[#result + 1] = clone_entry(entry)
    end
  end
  return result
end

function migrated_manifest.list_appearance_gaps(manifest)
  local entries = extract_entries(manifest)
  if type(entries) ~= "table" then
    return {}
  end
  local result = {}
  for index = 1, #entries do
    local entry = entries[index]
    if type(entry) == "table" and type(entry.appearanceGaps) == "table" and #entry.appearanceGaps > 0 then
      local clonedGaps = clone_gaps(entry.appearanceGaps)
      result[#result + 1] = {
        key = entry.key,
        category = entry.category,
        sourceName = entry.sourceName,
        batch = entry.batch,
        status = entry.status,
        gapCount = #clonedGaps,
        gaps = clonedGaps,
      }
    end
  end
  return result
end

local VALID_CATEGORIES = {
  [migrated_manifest.CATEGORIES.SHIP] = true,
  [migrated_manifest.CATEGORIES.PROJECTILE] = true,
  [migrated_manifest.CATEGORIES.ISLAND] = true,
}

local VALID_BATCHES = {
  [migrated_manifest.BATCHES.PILOT] = true,
  [migrated_manifest.BATCHES.BATCH1_REST] = true,
  [migrated_manifest.BATCHES.BATCH2] = true,
  [migrated_manifest.BATCHES.BATCH3] = true,
}

local VALID_STATUSES = {
  [migrated_manifest.STATUSES.PENDING] = true,
  [migrated_manifest.STATUSES.MIGRATED] = true,
  [migrated_manifest.STATUSES.MIGRATED_WITH_GAPS] = true,
  [migrated_manifest.STATUSES.FALLBACK_REBUILT] = true,
}

local VALID_GAP_SEVERITIES = {
  [migrated_manifest.GAP_SEVERITIES.MINOR] = true,
  [migrated_manifest.GAP_SEVERITIES.MAJOR] = true,
  [migrated_manifest.GAP_SEVERITIES.BLOCKING] = true,
}

local MIN_FORWARD_YAW_DEG = -360
local MAX_FORWARD_YAW_DEG = 360

local function is_finite_number(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
end

local function is_positive_integer(value)
  return is_finite_number(value) and math.type(value) == "integer" and value >= 1
end

local function is_valid_vec3(vec)
  return type(vec) == "table"
    and is_finite_number(vec.x)
    and is_finite_number(vec.y)
    and is_finite_number(vec.z)
end

local function push_error(errors, code, key, message)
  errors[#errors + 1] = {
    code = code,
    key = key,
    message = message,
  }
end

local function validate_gap_record(errors, key, index, gap)
  if type(gap) ~= "table" then
    push_error(errors, "invalid_gap_record", key, "appearanceGaps[" .. index .. "] 必须是表")
    return
  end
  if not is_non_empty_string(gap.partName)
    or not is_positive_integer(gap.recordCount)
    or not VALID_GAP_SEVERITIES[gap.severity]
    or not is_non_empty_string(gap.note)
    or (gap.meshId ~= nil and not is_positive_integer(gap.meshId))
    or (gap.resolved ~= nil and type(gap.resolved) ~= "boolean") then
    push_error(errors, "invalid_gap_record", key, "appearanceGaps[" .. index .. "] 字段不合法")
  end
end

local function validate_entry_calibration(errors, entry, key)
  local cal = entry.calibration
  if type(cal) ~= "table" then
    push_error(errors, "invalid_calibration", key, "缺少 calibration 表")
    return
  end
  if not is_valid_vec3(cal.localOffset) then
    push_error(errors, "invalid_local_offset", key, "localOffset 必须是有限三维向量")
  end
  if not is_finite_number(cal.uniformScale) or cal.uniformScale <= 0 then
    push_error(errors, "invalid_uniform_scale", key, "uniformScale 必须是有限正数")
  end
  if not is_finite_number(cal.forwardYawDeg)
    or cal.forwardYawDeg < MIN_FORWARD_YAW_DEG
    or cal.forwardYawDeg > MAX_FORWARD_YAW_DEG then
    push_error(errors, "invalid_forward_yaw", key, "forwardYawDeg 必须在 [-360, 360] 范围内")
  end

  if entry.category == migrated_manifest.CATEGORIES.SHIP then
    if not is_finite_number(cal.waterlineOffsetY) then
      push_error(errors, "invalid_waterline_offset", key, "船体 waterlineOffsetY 必须是有限数值")
    end
    if not is_valid_vec3(cal.deckOffset) then
      push_error(errors, "invalid_deck_offset", key, "船体 deckOffset 必须是有限三维向量")
    end
    if not is_valid_vec3(cal.muzzleOffset) then
      push_error(errors, "invalid_muzzle_offset", key, "船体 muzzleOffset 必须是有限三维向量")
    end
  elseif entry.category == migrated_manifest.CATEGORIES.ISLAND then
    if not is_finite_number(cal.groundOffsetY) then
      push_error(errors, "invalid_ground_offset", key, "岛礁 groundOffsetY 必须是有限数值")
    end
  end
end

local function preset_problem(entry)
  if not entry or entry.category ~= migrated_manifest.CATEGORIES.SHIP then
    return "unknown_ship_key"
  end
  if not MIGRATED_READY_STATUSES[entry.status] or not is_valid_prefab_uri(entry.prefabUri) then
    return "not_migrated"
  end
  local errors = {}
  validate_entry_calibration(errors, entry, entry.key)
  if #errors > 0 then
    return "invalid_calibration"
  end
end

function migrated_manifest.resolve_simplified_ship_appearance(key, options)
  local opts = type(options) == "table" and options or {}
  local tenKillScaled = opts.tenKillScaled == true
  local tenKillFactor = tenKillScaled and migrated_manifest.TEN_KILL_LINEAR_SCALE or 1
  local requestedKey = is_non_empty_string(key) and key or migrated_manifest.DEFAULT_SHIP_KEY
  return {
    mode = migrated_manifest.APPEARANCE_MODES.FALLBACK_SIMPLIFIED,
    key = requestedKey,
    requestedKey = requestedKey,
    fallbackShipKey = opts.fallbackShipKey,
    reason = opts.reason or "preset_unavailable",
    tenKillScaled = tenKillScaled,
    scaleMultiplier = tenKillFactor,
    calibration = default_ship_calibration(tenKillFactor),
    vfxBounds = simplified_vfx_bounds(opts.hullSize, tenKillFactor),
  }
end

function migrated_manifest.resolve_ship_appearance(key, options)
  local opts = type(options) == "table" and options or {}
  local tenKillScaled = opts.tenKillScaled == true
  local tenKillFactor = tenKillScaled and migrated_manifest.TEN_KILL_LINEAR_SCALE or 1
  local factor = migrated_manifest.SHIP_VISUAL_SCALE * tenKillFactor
  local entry = find_entry(key, opts.manifest)
  local reason = preset_problem(entry)
  local fallbackReason
  if reason and entry and entry.shipKind == "skin" and is_non_empty_string(opts.fallbackShipKey) then
    local base = find_entry(opts.fallbackShipKey, opts.manifest)
    if base and base.shipKind == "base" and not preset_problem(base) then
      entry = base
      fallbackReason = reason == "not_migrated" and "skin_not_migrated" or reason
      reason = nil
    end
  end

  if reason then
    return migrated_manifest.resolve_simplified_ship_appearance(key, {
      fallbackShipKey = opts.fallbackShipKey,
      reason = reason,
      tenKillScaled = tenKillScaled,
    })
  end

  return {
    mode = migrated_manifest.APPEARANCE_MODES.PRESET,
    key = entry.key,
    requestedKey = key,
    resolvedKey = entry.key,
    fallbackFrom = fallbackReason and key,
    fallbackReason = fallbackReason,
    status = entry.status,
    presetUri = entry.prefabUri,
    prefabId = entry.prefabId,
    tenKillScaled = tenKillScaled,
    scaleMultiplier = factor,
    calibration = scale_ship_calibration(entry.calibration, factor),
    vfxBounds = scale_vfx_bounds(entry.vfxBounds, factor),
  }
end

function migrated_manifest.validate_manifest(manifest)
  local errors = {}
  if type(manifest) ~= "table" then
    push_error(errors, "invalid_manifest", nil, "manifest 必须是表")
    return false, errors
  end

  local entries = type(manifest.entries) == "table" and manifest.entries or manifest
  if type(entries) ~= "table" or #entries == 0 then
    push_error(errors, "empty_manifest", nil, "manifest 条目不能为空")
    return false, errors
  end

  local seenKeys = {}
  for index = 1, #entries do
    local entry = entries[index]
    if type(entry) ~= "table" then
      push_error(errors, "invalid_entry", nil, "entries[" .. index .. "] 必须是表")
    else
      local key = entry.key
      if not is_non_empty_string(key) then
        push_error(errors, "invalid_key", nil, "entries[" .. index .. "] 缺少合法业务键")
      elseif seenKeys[key] then
        push_error(errors, "duplicate_key", key, "重复的业务键: " .. key)
      else
        seenKeys[key] = true
      end

      if not VALID_CATEGORIES[entry.category] then
        push_error(errors, "invalid_category", key, "非法资产分类")
      end
      if not is_non_empty_string(entry.sourceName) then
        push_error(errors, "invalid_source_name", key, "缺少原图名称 sourceName")
      end
      if not VALID_BATCHES[entry.batch] then
        push_error(errors, "invalid_batch", key, "非法迁移批次 batch")
      end
      if not VALID_STATUSES[entry.status] then
        push_error(errors, "invalid_status", key, "非法迁移状态 status")
      end
      if type(entry.collisionCleaned) ~= "boolean" then
        push_error(errors, "invalid_collision_cleaned", key, "collisionCleaned 必须是布尔值")
      end

      if entry.status == migrated_manifest.STATUSES.PENDING then
        if entry.prefabUri ~= nil or entry.prefabId ~= nil then
          push_error(errors, "pending_must_not_have_prefab", key, "pending 状态禁止填写 prefabUri 或 prefabId")
        end
      elseif MIGRATED_READY_STATUSES[entry.status] then
        if not is_valid_prefab_uri(entry.prefabUri) then
          push_error(errors, "invalid_prefab_uri", key, "已迁入状态必须提供合法的 prefabUri")
        end
        if entry.prefabId ~= nil and not is_positive_integer(entry.prefabId) then
          push_error(errors, "invalid_prefab_id", key, "prefabId 若填写则必须是正整数")
        end
      end

      validate_entry_calibration(errors, entry, key)

      if type(entry.appearanceGaps) ~= "table" then
        push_error(errors, "invalid_appearance_gaps", key, "appearanceGaps 必须是数组")
      else
        if entry.status == migrated_manifest.STATUSES.MIGRATED_WITH_GAPS and #entry.appearanceGaps == 0 then
          push_error(errors, "migrated_with_gaps_missing_records", key, "migrated_with_gaps 状态必须至少登记 1 条外观缺口")
        end
        for gapIndex = 1, #entry.appearanceGaps do
          validate_gap_record(errors, key, gapIndex, entry.appearanceGaps[gapIndex])
        end
      end
    end
  end

  return #errors == 0, errors
end

return migrated_manifest
