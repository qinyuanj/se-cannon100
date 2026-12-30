-- 原型 #118：中央岛远距地标剪影与绕岛遮挡 A/B 自动化脚本
-- 隔离于 World/sea_visual_layer/proto_ab 与 Lighting/__proto_118_fog__，结束时完整回滚，绝不保存地图。
local action = "__ACTION__"
local variant = "__VARIANT__"
local mode = "__MODE__"
local outDir = "__OUTDIR__"
local hB = tonumber("__HEIGHT_B__") or 16.5
local hC = tonumber("__HEIGHT_C__") or 26.5
local rock55308H = tonumber("__ROCK_55308_H__") or 10.0
local peak7000099H = tonumber("__PEAK_7000099_H__") or 22.0

local world = editor:GetService("World")
local lighting = editor:GetService("Lighting")
local debugService = editor:GetService("DebugService")
local water = assert(world:FindFirstChild("绕岛试航水面"), "missing 绕岛试航水面")
local su = assert(water:FindFirstChild("水体材质"), "missing 水体材质")
local seaEnv = assert(world:FindFirstChild("sea_environment"), "missing sea_environment")
local seabed = assert(seaEnv:FindFirstChild("seabed_deep"), "missing seabed_deep")

local FOG_NAME = "__proto_118_fog__"
local LAYER_NAME = "sea_visual_layer"
local PROTO_NAME = "proto_ab"
local OWNER_TAG = "proto_118"

local SHIP_LV1_URI = "map://preset/1a8bb20849a34b45875609a3889ef5d8"
local SHIP_LV7_URI = "map://preset/7cbb1456fe04446fa559a4b222f44a53"
local TEN_KILL_SCALE = 1.144714

local CHEST_MESH = "official://mesh/56715"
local CHEST_SKIN = "official://skin/56715_0"
local CUBE_MESH = "official://mesh/59268"
local CUBE_SKIN = "official://skin/59268_0"
local ROCK_A_MESH = "official://mesh/55308"
local ROCK_A_SKIN = "official://skin/55308_0"
local PEAK_MESH = "official://mesh/7000099"
local PEAK_SKIN = "official://skin/7000099_0"
local HOLE_ROCK_MESH = "official://mesh/55932"
local HOLE_ROCK_SKIN = "official://skin/55932_0"

local WATER_COLORS = {
  baseline = {
    { 8, 54, 96 }, { 24, 134, 158 }, { 142, 190, 245 }, { 242, 248, 255 },
  },
  waterB = {
    { 10, 56, 98 }, { 26, 118, 142 }, { 96, 138, 182 }, { 178, 206, 228 },
  },
}

local WATER_MP = {
  baseline = {
    MaterialDepthScale = 0.38, MaterialDepthContrast = 0.58, MaterialOpacityMax = 0.90,
    MaterialRippleDensity = 1.15, MaterialReflectStrength = 0.68, MaterialReflectScope = 0.65,
    MaterialWaveLightScale = 1.2, MaterialWaveLightDensity = 0.45, MaterialWaveLightScope = 0.55,
    MaterialFoamWidth = 1.15, MaterialFoamStep = 0.58, MaterialFoamStrength = 0.65,
    MaterialFoamSpeed = 2.4, MaterialFoamEmis = 0.10, MaterialEdgeWeaken = 0.50, MaterialEdgeWidth = 0.45,
    MaterialSFoamType = 0.0, MaterialSFoamBrightness = 0.0, MaterialSFoamContrast = 0.0, MaterialSFoamTiling = 1.0,
    MaterialEnableTiling = true, MaterialEnableRipples = false,
  },
  waterB = {
    MaterialDepthScale = 0.44, MaterialDepthContrast = 0.42, MaterialOpacityMax = 0.88,
    MaterialRippleDensity = 0.55, MaterialReflectStrength = 0.42, MaterialReflectScope = 0.48,
    MaterialWaveLightScale = 0.90, MaterialWaveLightDensity = 0.28, MaterialWaveLightScope = 0.36,
    MaterialFoamWidth = 0.85, MaterialFoamStep = 0.72, MaterialFoamStrength = 0.42,
    MaterialFoamSpeed = 2.0, MaterialFoamEmis = 0.04, MaterialEdgeWeaken = 0.65, MaterialEdgeWidth = 0.58,
    MaterialSFoamType = 0.0, MaterialSFoamBrightness = 0.0, MaterialSFoamContrast = 0.0, MaterialSFoamTiling = 1.0,
    MaterialEnableTiling = true, MaterialEnableRipples = false,
  },
}

local function rgb(t)
  return Color3.FromRGB(t[1], t[2], t[3])
end

local function find_child(parent, name)
  for _, ch in ipairs(parent:GetChildren()) do
    if ch.Name == name then return ch end
  end
  return nil
end

local function quat_axis_angle(ax, ay, az, deg)
  local rad = math.rad(deg) * 0.5
  local s = math.sin(rad)
  local len = math.sqrt(ax * ax + ay * ay + az * az)
  if len == 0 then return Quaternion.New(0, 0, 0, 1) end
  return Quaternion.New((ax / len) * s, (ay / len) * s, (az / len) * s, math.cos(rad))
end

local function quat_mul(a, b)
  return Quaternion.New(
    a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
    a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
    a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
    a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z
  )
end

local function quat_yxz(yawDeg, pitchDeg, rollDeg)
  local qy = quat_axis_angle(0, 1, 0, yawDeg or 0)
  local qx = quat_axis_angle(1, 0, 0, pitchDeg or 0)
  local qz = quat_axis_angle(0, 0, 1, rollDeg or 0)
  return quat_mul(quat_mul(qy, qx), qz)
end

local function cleanup_overlay()
  local fog = find_child(lighting, FOG_NAME)
  if fog then fog:Destroy() end
  local layer = find_child(world, LAYER_NAME)
  if layer then
    local proto = find_child(layer, PROTO_NAME)
    if proto then proto:Destroy() end
    if #layer:GetChildren() == 0 then
      local owner = nil
      pcall(function() owner = layer:GetAttribute("VisualLayerOwner") end)
      if owner == OWNER_TAG or owner == nil then
        layer:Destroy()
      end
    end
  end
end

local function apply_water_and_sea(useWaterB, extendSea)
  local key = useWaterB and "waterB" or "baseline"
  local colors = WATER_COLORS[key]
  for i = 1, 4 do
    su:SetProperty("ModelColor" .. i, rgb(colors[i]))
  end
  local mp = MaterialParam.New()
  for k, v in pairs(WATER_MP[key]) do
    mp[k] = v
  end
  su:SetProperty("MaterialParam", mp)

  for _, child in ipairs(seaEnv:GetChildren()) do
    local name = child.Name
    if name:match("^shoal_island") then
      local c = useWaterB and { 118, 134, 126 } or { 162, 154, 118 }
      child:SetProperty("ModelColor1", rgb(c))
    elseif name:match("^shoal_harbor") then
      local c = useWaterB and { 110, 126, 120 } or { 150, 144, 112 }
      child:SetProperty("ModelColor1", rgb(c))
    end
  end

  if extendSea then
    water:SetScale(Vector3.New(1600, 4, 1525))
    seabed:SetScale(Vector3.New(1620, 0.5, 1545))
  else
    water:SetScale(Vector3.New(600, 4, 525))
    seabed:SetScale(Vector3.New(620, 0.5, 545))
  end
end

local function apply_fog()
  local fog = find_child(lighting, FOG_NAME)
  if not fog then
    fog = assert(world:CreateUnit("Fog", { Name = FOG_NAME }))
    fog:SetParent(lighting)
  end
  fog:SetProperty("Enabled", true)
  fog:SetProperty("AtmosphericColor", Color.New(182, 212, 234, 255))
  fog:SetProperty("AtmosphericBrightness", 1.0)
  fog:SetProperty("AtmosphericDensity", 6.0)
  fog:SetProperty("AtmosphericStartDistance", 150.0)
  fog:SetProperty("AtmosphericEndDistance", 480.0)
  fog:SetProperty("HeightFogColor", Color.New(182, 212, 234, 255))
  fog:SetProperty("HeightFogDensity", 0.0)
end

local function ensure_proto_root()
  local layer = find_child(world, LAYER_NAME)
  if not layer then
    layer = assert(world:CreateUnit("Folder", { Name = LAYER_NAME }))
    pcall(function() layer:AddAttribute("VisualLayerOwner", OWNER_TAG) end)
  end
  local proto = find_child(layer, PROTO_NAME)
  if proto then proto:Destroy() end
  proto = assert(world:CreateUnit("Folder", { Name = PROTO_NAME }))
  proto:SetParent(layer)
  pcall(function() proto:AddAttribute("VisualLayerOwner", OWNER_TAG) end)
  pcall(function() proto:AddAttribute("VisualLayerKey", "proto_ab") end)
  return proto
end

local function make_render(parent, name, meshId, skinId, pos, rot, scale, col, staticOpt)
  local u = assert(world:CreateUnit("RenderUnit", { Name = name }))
  u:SetParent(parent)
  u:SetProperty("RenderMeshId", meshId)
  u:SetProperty("SkinId", skinId)
  u:SetPosition(pos)
  u:SetRotation(rot or Quaternion.New(0, 0, 0, 1))
  u:SetScale(scale)
  if col then u:SetProperty("ModelColor1", rgb(col)) end
  u:SetProperty("ModelAlpha", 1)
  u:SetProperty("ModelVisible", true)
  u:SetProperty("CastShadow", false)
  if staticOpt ~= nil then
    u:SetProperty("IsStaticOptimization", staticOpt)
  end
  pcall(function() u:AddAttribute("VisualLayerKey", "proto_ab/" .. name) end)
  return u
end

local function disable_collision_tree(unit)
  local function clean(u)
    local kind = u:GetUnitType()
    if kind == "WorldUnit" then
      for _, key in ipairs({ "PhysicsActive", "CanCollide", "CanQuery", "CanTouch", "CastShadow" }) do
        pcall(function() u:SetProperty(key, false) end)
      end
    elseif kind == "RenderUnit" then
      pcall(function() u:SetProperty("CastShadow", false) end)
    end
    for _, ch in ipairs(u:GetChildren()) do
      clean(ch)
    end
  end
  clean(unit)
end

-- 在中央岛东南侧 (11.5, 0, -10.5) 建立 1x1x1m 方块垂直标尺（0..30m，红黄交替，每5m带白色横向刻度标）
-- 并在 (0, 0.5, 11.5) 建立 10m 水平标尺（-5..+5m，每1m交替色块），确保南视/东视都不遮挡中央地标
local function build_ruler(proto)
  local grp = assert(world:CreateUnit("Folder", { Name = "calib_ruler" }))
  grp:SetParent(proto)
  for m = 0, 29 do
    local isFive = (m % 5 == 0)
    local col = (m % 2 == 0) and { 235, 65, 50 } or { 248, 215, 55 }
    if isFive then col = { 245, 248, 255 } end
    make_render(grp, "ruler_v_" .. m, CUBE_MESH, CUBE_SKIN,
      Vector3.New(11.5, m + 0.5, -10.5), nil, Vector3.New(1.0, 1.0, 1.0), col, false)
    if isFive and m > 0 then
      make_render(grp, "ruler_tick_" .. m, CUBE_MESH, CUBE_SKIN,
        Vector3.New(12.7, m, -10.5), nil, Vector3.New(1.6, 0.22, 0.35), { 255, 255, 255 }, false)
    end
  end
  -- 水平 10m 标尺沿 Z 轴 (-5..+5) 放在 X=10.5 处，方便东视读出水平跨度
  for i = -5, 4 do
    local col = (i % 2 == 0) and { 45, 210, 235 } or { 245, 248, 255 }
    make_render(grp, "ruler_h_" .. (i + 6), CUBE_MESH, CUBE_SKIN,
      Vector3.New(10.5, 0.5, i + 0.5), nil, Vector3.New(0.8, 0.8, 1.0), col, false)
  end
  return grp
end

-- 岛心宝箱展示件（对齐 reward_presenter.lua:56715 @ (0, 1.35, 0)）
local function build_center_chest(proto)
  local grp = assert(world:CreateUnit("Folder", { Name = "center_chest_preview" }))
  grp:SetParent(proto)
  make_render(grp, "preview_center_chest", CHEST_MESH, CHEST_SKIN,
    Vector3.New(0, 1.35, 0), Quaternion.New(0, 0, 0, 1), Vector3.New(1.0, 1.0, 1.0), { 222, 170, 74 }, false)
  return grp
end

-- 方案 B：总高约树冠 1.5~1.8 倍（实测树冠顶 11.11m -> 目标顶高 hB≈18.2m = 1.64x），
-- 水平占地 <= 岛心内环 1/3 的干净天然海蚀石拱剪影（55308 实测底枢轴 Y=0，原生高 10.0m）
-- 5 块干净大轮廓 55308 拼装：两挺拔轻斜岩墩 + 两斜交拱肩 + 一北西收顶主峰
-- 拱脚落在 (-1.05, +4.2) 与 (+1.05, -4.2)，拱洞净宽 ~6.4m、净高 ~11.5m，正中完美框出岛心宝箱
local function build_landmark_B(proto)
  local grp = assert(world:CreateUnit("Folder", { Name = "island_center_landmark_B" }))
  grp:SetParent(proto)
  pcall(function() grp:AddAttribute("VisualLayerKey", "proto_ab/island_center_landmark_B") end)

  local s = hB / 18.2
  local archYaw = -14 -- 局部 +Z 指向北偏西 (-0.242, +0.970)，东/西港近正视宽阔通透拱洞
  local c1 = { 138, 132, 120 }
  local c2 = { 124, 118, 108 }
  local c3 = { 146, 139, 126 }

  -- 1. 北偏西主岩墩：扎根 (-1.05, -0.8, +4.2)，微向岛心倾 9°（单脚仅 ~4.2m²）
  make_render(grp, "center_arch_pillar_nw", ROCK_A_MESH, ROCK_A_SKIN,
    Vector3.New(-1.05, -0.8, 4.2),
    quat_yxz(archYaw, -9, 0),
    Vector3.New(0.56, 1.30 * s, 0.40), c1, true)

  -- 2. 南偏东副岩墩：扎根 (+1.05, -0.8, -4.2)，微向岛心倾 9°
  make_render(grp, "center_arch_pillar_se", ROCK_A_MESH, ROCK_A_SKIN,
    Vector3.New(1.05, -0.8, -4.2),
    quat_yxz(archYaw, 9, 0),
    Vector3.New(0.54, 1.24 * s, 0.38), c2, true)

  -- 3. 北西拱肩石：从北西柱顶 (-0.65, 10.6*s, +2.55) 朝岛心上方斜拱 38°（刚好汇至拱顶不伸出叉角）
  make_render(grp, "center_arch_shoulder_nw", ROCK_A_MESH, ROCK_A_SKIN,
    Vector3.New(-0.65, 10.6 * s, 2.55),
    quat_yxz(archYaw, -38, 0),
    Vector3.New(0.54, 0.56 * s, 0.40), c3, true)

  -- 4. 南东拱肩石：从南东柱顶 (+0.65, 10.2*s, -2.55) 朝岛心上方斜拱 40°，与北西拱肩在拱顶浑然咬合
  make_render(grp, "center_arch_shoulder_se", ROCK_A_MESH, ROCK_A_SKIN,
    Vector3.New(0.65, 10.2 * s, -2.55),
    quat_yxz(archYaw, 40, 0),
    Vector3.New(0.52, 0.54 * s, 0.38), c2, true)

  -- 5. 收顶主礁峰：浑然包覆拱顶交汇处，形成干净自然海蚀石拱峰，顶高精确达 hB (≈18.2m = 1.64x 树冠)
  make_render(grp, "center_arch_crest", ROCK_A_MESH, ROCK_A_SKIN,
    Vector3.New(-0.18, 12.6 * s, 0.55),
    quat_yxz(archYaw + 10, -4, 2),
    Vector3.New(0.62, 0.58 * s, 0.52), c1, true)

  return grp
end

-- 方案 C：总高 >= 2.5 倍树冠（目标 hC≈29.5m = 2.66x 最高树冠 11.11m）高耸巨型礁峰，
-- 同样采用干净 55308 切面岩块（淘汰斑马纹 7000099），用于实测绕岛压迫与背侧遮挡风险
local function build_landmark_C(proto)
  local grp = assert(world:CreateUnit("Folder", { Name = "island_center_landmark_C" }))
  grp:SetParent(proto)
  pcall(function() grp:AddAttribute("VisualLayerKey", "proto_ab/island_center_landmark_C") end)

  local s = hC / 29.5
  local c1 = { 132, 126, 115 }
  local c2 = { 118, 113, 104 }
  local c3 = { 142, 135, 122 }

  -- 1. 中央巨型主峰（顶高 ≈29.5m，宽阔耸立于岛心偏北）
  make_render(grp, "center_tall_peak_main", ROCK_A_MESH, ROCK_A_SKIN,
    Vector3.New(-0.6, -1.2, 1.6),
    quat_yxz(-15, -6, 3),
    Vector3.New(1.55, 3.08 * s, 1.15), c1, true)

  -- 2. 东南侧高肩岩（顶高 ≈21.5m，强化实心礁峰体量与遮挡对照）
  make_render(grp, "center_tall_peak_se", ROCK_A_MESH, ROCK_A_SKIN,
    Vector3.New(1.4, -1.0, -2.8),
    quat_yxz(160, -10, -4),
    Vector3.New(1.25, 2.26 * s, 0.95), c2, true)

  -- 3. 西侧辅峰（顶高 ≈18.5m，形成厚重巨礁群轮廓）
  make_render(grp, "center_tall_peak_w", ROCK_A_MESH, ROCK_A_SKIN,
    Vector3.New(-2.6, -1.0, -1.0),
    quat_yxz(75, -12, 5),
    Vector3.New(1.10, 1.96 * s, 0.85), c3, true)

  return grp
end

-- 放置正式战舰资产（Lv1 与 Lv7 十杀放大船），并附血条高度区视觉标带（不带任何物理碰撞）
local function spawn_ship_preview(parent, name, presetUri, pos, yawDeg, scale, hpBarY, hpColor)
  local units = assert(world:CreateAsset(presetUri, pos), "load ship failed " .. name)
  local ship = assert(units[1], "empty ship " .. name)
  ship:SetName(name)
  ship:SetParent(parent)
  ship:SetPosition(pos)
  ship:SetRotation(quat_yxz(yawDeg, 0, 0))
  if scale and math.abs(scale - 1.0) > 1e-4 then
    if ship.ScaleTo then
      pcall(function() ship:ScaleTo(scale) end)
    else
      pcall(function() ship:SetProperty("Scale", scale) end)
    end
  end
  disable_collision_tree(ship)

  -- 在船体上方标注“血条高度区参考条”（薄横条，便于直观判断是否被中央岛地标遮挡）
  if hpBarY then
    make_render(parent, name .. "_hp_zone", CUBE_MESH, CUBE_SKIN,
      Vector3.New(pos.x, hpBarY, pos.z),
      quat_yxz(yawDeg, 0, 0),
      Vector3.New(4.2, 0.38, 0.25), hpColor or { 245, 70, 65 }, false)
  end
  return ship
end

-- 按指定象限布放前景我方船 + 岛背侧双敌船（Lv1 + Lv7 十杀，一艘在正背/微偏测拱洞透视，一艘在侧翼交战位测船体与血条高度区）
local function build_orbit_ships(proto, quadrant)
  local grp = assert(world:CreateUnit("Folder", { Name = "orbit_ships_" .. quadrant }))
  grp:SetParent(proto)

  if quadrant == "east" then
    -- 东象限：我方 Lv1 在 (36,0,0)；背侧西边 (-36,0,+14) Lv7十杀 与 (-36,0,-12) Lv1
    spawn_ship_preview(grp, "self_lv1_east", SHIP_LV1_URI, Vector3.New(36, 0, 0), 0, 1.0, nil)
    spawn_ship_preview(grp, "enemy_lv7_west_n", SHIP_LV7_URI, Vector3.New(-36, 0, 14), 180, TEN_KILL_SCALE, 7.6, { 255, 65, 55 })
    spawn_ship_preview(grp, "enemy_lv1_west_s", SHIP_LV1_URI, Vector3.New(-36, 0, -12), 180, 1.0, 4.6, { 255, 190, 45 })
  elseif quadrant == "south" then
    -- 南象限：我方 Lv7十杀 在 (0,0,-36)；背侧北边 (+14,0,36) Lv7十杀 与 (-12,0,36) Lv1
    spawn_ship_preview(grp, "self_lv7_south", SHIP_LV7_URI, Vector3.New(0, 0, -36), 90, TEN_KILL_SCALE, nil)
    spawn_ship_preview(grp, "enemy_lv7_north_e", SHIP_LV7_URI, Vector3.New(14, 0, 36), -90, TEN_KILL_SCALE, 7.6, { 255, 65, 55 })
    spawn_ship_preview(grp, "enemy_lv1_north_w", SHIP_LV1_URI, Vector3.New(-12, 0, 36), -90, 1.0, 4.6, { 255, 190, 45 })
  elseif quadrant == "west" then
    -- 西象限：我方 Lv1 在 (-36,0,0)；背侧东边 (36,0,-14) Lv7十杀 与 (36,0,+12) Lv1
    spawn_ship_preview(grp, "self_lv1_west", SHIP_LV1_URI, Vector3.New(-36, 0, 0), 180, 1.0, nil)
    spawn_ship_preview(grp, "enemy_lv7_east_s", SHIP_LV7_URI, Vector3.New(36, 0, -14), 0, TEN_KILL_SCALE, 7.6, { 255, 65, 55 })
    spawn_ship_preview(grp, "enemy_lv1_east_n", SHIP_LV1_URI, Vector3.New(36, 0, 12), 0, 1.0, 4.6, { 255, 190, 45 })
  elseif quadrant == "north" then
    -- 北象限：我方 Lv7十杀 在 (0,0,36)；背侧南边 (-14,0,-36) Lv7十杀 与 (+12,0,-36) Lv1
    spawn_ship_preview(grp, "self_lv7_north", SHIP_LV7_URI, Vector3.New(0, 0, 36), -90, TEN_KILL_SCALE, nil)
    spawn_ship_preview(grp, "enemy_lv7_south_w", SHIP_LV7_URI, Vector3.New(-14, 0, -36), 90, TEN_KILL_SCALE, 7.6, { 255, 65, 55 })
    spawn_ship_preview(grp, "enemy_lv1_south_e", SHIP_LV1_URI, Vector3.New(12, 0, -36), 90, 1.0, 4.6, { 255, 190, 45 })
  end
  return grp
end

-- 只读校验：中央岛碰撞体、全图 649 碰撞体、中央岛 shots[1..3] 射界回归、新增地标命名与静态化回读
local ALL_SITE_ROOTS = {
  "中央宝箱岛", "海岛2", "左上宝箱岛", "左下宝箱岛", "右下宝箱岛",
  "harbor_east", "harbor_north", "harbor_south", "harbor_west",
}
local CENTER_SHOTS = {
  { x = -15, y = 0, z = -15 },
  { x = 15, y = 0, z = -15 },
  { x = -10, y = 0, z = -20 },
}
local CHEST_POS = { x = 0, y = 1.2, z = 0 }
local MUZZLE_Y = 0.32
local SHOT_RADIUS = 0.1
local CANNON_ARC_HEIGHT = 4.0

local function measure_center_island_trees()
  local center = assert(world:FindFirstChild("中央宝箱岛"), "missing 中央宝箱岛")
  local maxTrunkTopY = 0
  local maxCrownPosY = 0
  local crownDetails = {}
  local stems = {}
  local rockCount, decorCount = 0, 0

  for _, u in ipairs(center:GetDescendants()) do
    if u:GetUnitType() == "WorldUnit" then
      local name = u.Name
      local stem, seg = name:match("^(.+)_树干_([1-5])$")
      local isRock = name:find("_绿地岩石", 1, true) or name:find("_海岛石头", 1, true)
      local active = (stem ~= nil) or (isRock ~= nil)
      assert(u:GetProperty("PhysicsActive") == active, name .. " PhysicsActive")
      assert(u:GetProperty("CanCollide") == active, name .. " CanCollide")
      assert(u:GetProperty("CanQuery") == active, name .. " CanQuery")
      if stem then
        local pos = u:GetPosition()
        local rot = u:GetRotation()
        local up = rot * Vector3.New(0, 1, 0)
        local sz = u:GetProperty("Size")
        local topY = pos.y + math.abs(up.y) * sz.y
        if topY > maxTrunkTopY then maxTrunkTopY = topY end
        stems[#stems + 1] = {
          name = name, stem = stem, seg = tonumber(seg),
          base = pos, axis = up, length = sz.y, radius = sz.x / 2,
        }
      elseif isRock then
        rockCount = rockCount + 1
      else
        decorCount = decorCount + 1
        if name:find("棕榈树", 1, true) or name:find("椰子树", 1, true) then
          local p = u:GetPosition()
          local sz = u:GetProperty("Size")
          local estTop = p.y + (sz and sz.y or 0)
          if estTop > maxCrownPosY then maxCrownPosY = estTop end
          crownDetails[#crownDetails + 1] = string.format("%s@y=%.2f,szY=%.2f",
            name, p.y, sz and sz.y or -1)
        end
      end
    end
  end

  assert(rockCount == 5, "center rocks=" .. rockCount)
  assert(#stems == 40, "center trunks=" .. #stems)
  assert(decorCount == 23, "center decor=" .. decorCount)

  -- 复算 shots[1..3]
  local shotLines = {}
  for idx, shot in ipairs(CENTER_SHOTS) do
    local y0 = shot.y + MUZZLE_Y
    local nearest, blocker = math.huge, ""
    for i = 0, 200 do
      local t = i / 200
      local arc = 4 * CANNON_ARC_HEIGHT * t * (1 - t)
      local x = shot.x + t * (CHEST_POS.x - shot.x)
      local h = y0 + t * (CHEST_POS.y - y0) + arc
      local z = shot.z + t * (CHEST_POS.z - shot.z)
      for _, st in ipairs(stems) do
        local a, b = st.base, st.axis
        local dx, dy, dz = x - a.x, h - a.y, z - a.z
        local k = math.max(0, math.min(st.length, dx * b.x + dy * b.y + dz * b.z))
        local gap = math.sqrt((dx - k * b.x)^2 + (dy - k * b.y)^2 + (dz - k * b.z)^2)
          - st.radius - SHOT_RADIUS
        if gap < nearest then nearest, blocker = gap, st.name end
      end
    end
    if idx == 3 then
      assert(nearest < 0 and blocker:find("06_椰子树76", 1, true), "shot3 failed: " .. tostring(nearest) .. " " .. blocker)
    else
      assert(nearest > 0, "shot" .. idx .. " blocked: " .. tostring(nearest) .. " " .. blocker)
    end
    shotLines[#shotLines + 1] = string.format("shot%d=%.3f(%s)", idx, nearest, blocker)
  end

  -- 统计全图 5 岛 4 港静态碰撞体总数（硬锁 649）
  local totalObstacles = 0
  for _, rootName in ipairs(ALL_SITE_ROOTS) do
    local r = assert(world:FindFirstChild(rootName), "missing site " .. rootName)
    for _, u in ipairs(r:GetDescendants()) do
      if u:GetUnitType() == "WorldUnit" and u:GetProperty("PhysicsActive") == true then
        totalObstacles = totalObstacles + 1
      end
    end
  end
  assert(totalObstacles == 649, "totalObstacles=" .. totalObstacles)

  return {
    rocks = rockCount,
    trunks = #stems,
    decor = decorCount,
    totalObstacles = totalObstacles,
    maxTrunkTopY = maxTrunkTopY,
    maxCrownEstY = maxCrownPosY,
    shots = table.concat(shotLines, ","),
    crowns = table.concat(crownDetails, ";"),
  }
end

local function verify_landmark_nodes()
  local layer = find_child(world, LAYER_NAME)
  local proto = layer and find_child(layer, PROTO_NAME)
  assert(proto, "missing proto_ab")
  local landmarkFolder = find_child(proto, "island_center_landmark_" .. variant)
  if variant == "A" then
    return "landmark_nodes=0(baseline)"
  end
  assert(landmarkFolder, "missing landmark folder for " .. variant)
  local checked = 0
  for _, u in ipairs(landmarkFolder:GetDescendants()) do
    local kind = u:GetUnitType()
    local name = u.Name
    assert(not name:find("_树干_", 1, true), "bad name " .. name)
    assert(not name:find("_绿地岩石", 1, true), "bad name " .. name)
    assert(not name:find("_海岛石头", 1, true), "bad name " .. name)
    assert(not name:find("出生点", 1, true), "bad name " .. name)
    if kind == "RenderUnit" then
      for _, k in ipairs({ "PhysicsActive", "CanCollide", "CanQuery", "BodyType" }) do
        assert(u:GetProperty(k) == nil, name .. " non-nil " .. k)
      end
      assert(u:GetProperty("CastShadow") == false, name .. " CastShadow")
      assert(u:GetProperty("IsStaticOptimization") == true, name .. " IsStaticOptimization")
      checked = checked + 1
    elseif kind == "WorldUnit" then
      for _, k in ipairs({ "PhysicsActive", "CanCollide", "CanQuery", "CanTouch", "CastShadow" }) do
        assert(u:GetProperty(k) == false, name .. " " .. k)
      end
      assert(u:GetProperty("IsStaticOptimization") == true, name .. " IsStaticOptimization")
      checked = checked + 1
    end
  end
  assert(checked > 0, "no landmark nodes checked")
  return "landmark_nodes=" .. checked .. "(static=true,no_collide=true,no_query=true)"
end

local function snap(camId, eye, target, fov)
  local p = world:CaptureScreenshot({
    CFrame = CFrame.LookAt(eye, target),
    FieldOfView = fov or 55,
    Width = 1280,
    Height = 720,
    DirPath = outDir,
  })
  return camId .. "=" .. tostring(p)
end

-- ==================== ACTIONS ====================

if action == "INSPECT_BASELINE" then
  local info = measure_center_island_trees()
  local roots = #world:GetChildren()
  local seaChildren = #seaEnv:GetChildren()
  local wScale = water:GetScale()
  local bScale = seabed:GetScale()
  local mp = su:GetProperty("MaterialParam")
  local hasLayer = find_child(world, LAYER_NAME) ~= nil
  local hasFog = find_child(lighting, FOG_NAME) ~= nil
  local lChildren = #lighting:GetChildren()
  return string.format(
    "roots=%d|sea_env=%d|has_layer=%s|has_fog=%s|lighting_ch=%d|water=%.0f,%.0f,%.0f|bed=%.0f,%.1f,%.0f|ripple=%.2f|reflect=%.2f|obs=%d|trunkTopY=%.2f|crownEstY=%.2f|shots=%s|crowns=%s",
    roots, seaChildren, tostring(hasLayer), tostring(hasFog), lChildren,
    wScale.x, wScale.y, wScale.z, bScale.x, bScale.y, bScale.z,
    mp.MaterialRippleDensity or -1, mp.MaterialReflectStrength or -1,
    info.totalObstacles, info.maxTrunkTopY, info.maxCrownEstY, info.shots, info.crowns
  )
end

if action == "PREP_ASSET_PROBE" then
  cleanup_overlay()
  apply_water_and_sea(true, false)
  local proto = ensure_proto_root()
  -- 在空海面 (50, 0, 0) 并排放置：1m 方块垂直尺(0..25m)、55308(Scale=1)、7000099(Scale=1)、55932(Scale=1)
  local grp = assert(world:CreateUnit("Folder", { Name = "asset_probe" }))
  grp:SetParent(proto)
  for m = 0, 24 do
    local col = (m % 5 == 0) and { 245, 248, 255 } or ((m % 2 == 0) and { 235, 65, 50 } or { 248, 215, 55 })
    make_render(grp, "probe_ruler_" .. m, CUBE_MESH, CUBE_SKIN,
      Vector3.New(36, m + 0.5, 0), nil, Vector3.New(1, 1, 1), col, false)
  end
  make_render(grp, "probe_55308", ROCK_A_MESH, ROCK_A_SKIN,
    Vector3.New(43, 0, 0), nil, Vector3.New(1, 1, 1), { 130, 126, 118 }, false)
  make_render(grp, "probe_55932", HOLE_ROCK_MESH, HOLE_ROCK_SKIN,
    Vector3.New(52, 0, 0), nil, Vector3.New(1, 1, 1), { 130, 126, 118 }, false)
  make_render(grp, "probe_7000099", PEAK_MESH, PEAK_SKIN,
    Vector3.New(68, 0, 0), nil, Vector3.New(1, 1, 1), { 130, 126, 118 }, false)
  -- 同时在中央岛放标尺拍一次现状树冠真高
  build_ruler(proto)
  build_center_chest(proto)
  return "PREP_ASSET_PROBE=ok"
end

if action == "SNAP_ASSET_PROBE" then
  local res = {
    snap("asset_probe_lineup", Vector3.New(52, 10, -48), Vector3.New(52, 8, 0), 50),
    snap("center_baseline_ruler", Vector3.New(0, 8, -36), Vector3.New(2, 7.5, 0), 46),
  }
  return table.concat(res, "|")
end

if action == "PREP_VARIANT" then
  cleanup_overlay()
  apply_water_and_sea(true, true)
  apply_fog()
  local proto = ensure_proto_root()
  build_center_chest(proto)
  if variant == "B" then
    build_landmark_B(proto)
  elseif variant == "C" then
    build_landmark_C(proto)
  end
  if mode == "calib" then
    build_ruler(proto)
  elseif mode == "orbit_east" then
    build_orbit_ships(proto, "east")
  elseif mode == "orbit_south" then
    build_orbit_ships(proto, "south")
  elseif mode == "orbit_west" then
    build_orbit_ships(proto, "west")
  elseif mode == "orbit_north" then
    build_orbit_ships(proto, "north")
  end
  pcall(function() editor:GetService("Selection"):Set({}) end)
  return "PREP_VARIANT=" .. variant .. "|mode=" .. mode
end

if action == "SNAP_CALIB" then
  -- 正南平视 + 正东平视双角度标尺图（拉远至 54m 确保 0..30m 完整入镜无裁切）
  local res = {
    snap("calib_south_elev", Vector3.New(2, 14, -54), Vector3.New(2, 13.5, 0), 48),
    snap("calib_east_elev", Vector3.New(54, 14, 0), Vector3.New(0, 13.5, 0), 48),
  }
  return table.concat(res, "|")
end

if action == "SNAP_FAR_MID" then
  -- 1) 东港西北门外 (161.015, 26.485) 后退 24m 跟随视角 (眼位 184.7, 15, 30.4 -> 距中央岛 187.2m) 直望中央岛
  -- 2) 三级高度秩序黄金同框视角：东港东侧 (222, 18, 0) 望向 (90, 5.5, 78), FOV=58
  --    前景中下=东港岸(35m)，右三分线=东北岛(166m 轻雾清晰)，左三分线=中央岛(222m 远雾剪影)，张角64.4°全入镜！
  -- 3) 东港中心 (187.5, 0) 跟随视角望向中央岛 (距中央岛 205m，前景带东港西岸)
  -- 4) 中距 80m 接近视角：船在 (72, 0, -35) 眼在 (93.6, 15, -45.5) 望向中央岛 (0, 5, 0)
  local res = {
    snap("far_gate2_center_187m", Vector3.New(184.7, 15.0, 30.4), Vector3.New(0, 6.0, 0), 50),
    snap("far_trio_order", Vector3.New(222.0, 18.0, 0.0), Vector3.New(90.0, 5.5, 78.0), 58),
    snap("far_harbor_center_187m", Vector3.New(205.5, 15.5, 0.0), Vector3.New(0, 6.0, 0), 50),
    snap("mid_approach_80m", Vector3.New(93.6, 15.0, -45.5), Vector3.New(0, 5.0, 0), 52),
  }
  return table.concat(res, "|")
end

if action == "SNAP_ORBIT" then
  -- 严格对齐 ship_presentation.lua（Distance=24, WorldOffset.Y=6 -> 船后 20.5m, 眼高 16.0m，常见 24° 玩家斜俯角）
  local res = {}
  if mode == "orbit_east" then
    res[#res + 1] = snap("orbit_east", Vector3.New(56.5, 16.0, 0.0), Vector3.New(0, 2.5, 0), 55)
  elseif mode == "orbit_south" then
    res[#res + 1] = snap("orbit_south", Vector3.New(0.0, 16.0, -56.5), Vector3.New(0, 2.5, 0), 55)
  elseif mode == "orbit_west" then
    res[#res + 1] = snap("orbit_west", Vector3.New(-56.5, 16.0, 0.0), Vector3.New(0, 2.5, 0), 55)
  elseif mode == "orbit_north" then
    res[#res + 1] = snap("orbit_north", Vector3.New(0.0, 16.0, 56.5), Vector3.New(0, 2.5, 0), 55)
  end
  return table.concat(res, "|")
end

if action == "VERIFY_CONTRACTS" then
  local info = measure_center_island_trees()
  local lm = verify_landmark_nodes()
  return string.format("VERIFY=PASS|variant=%s|obs=%d|center=%d/%d/%d|%s|%s",
    variant, info.totalObstacles, info.rocks, info.trunks, info.decor, info.shots, lm)
end

if action == "RESTORE" then
  cleanup_overlay()
  apply_water_and_sea(false, false)
  local roots = #world:GetChildren()
  local seaChildren = #seaEnv:GetChildren()
  local wScale = water:GetScale()
  local bScale = seabed:GetScale()
  local mp = su:GetProperty("MaterialParam")
  local hasLayer = find_child(world, LAYER_NAME) ~= nil
  local hasFog = find_child(lighting, FOG_NAME) ~= nil
  return string.format(
    "RESTORED=PASS|roots=%d|sea_env=%d|has_layer=%s|has_fog=%s|water=%.0f,%.0f,%.0f|bed=%.0f,%.1f,%.0f|ripple=%.2f|reflect=%.2f",
    roots, seaChildren, tostring(hasLayer), tostring(hasFog),
    wScale.x, wScale.y, wScale.z, bScale.x, bScale.y, bScale.z,
    mp.MaterialRippleDensity or -1, mp.MaterialReflectStrength or -1
  )
end

error("unknown action: " .. tostring(action))

