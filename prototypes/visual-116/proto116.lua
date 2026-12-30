-- 原型 #116：东港力场门俯视补强与港岸语义分化 A/B 自动化脚本
-- 所有新增节点严格限定在 World/sea_visual_layer/proto_ab 下，绝不修改 harbor_east 直接子节点数量 (=8)，
-- 绝不保存地图，执行完毕由 RESTORE 完整还原水体、浅滩、4 道门属性并清理临时节点。
local action = "__ACTION__"
local variant = "__VARIANT__"
local outDir = "__OUTDIR__"

local world = editor:GetService("World")
local water = assert(world:FindFirstChild("绕岛试航水面"), "missing 绕岛试航水面")
local su = assert(water:FindFirstChild("水体材质"), "missing 水体材质")
local seaEnv = assert(world:FindFirstChild("sea_environment"), "missing sea_environment")
local harborEast = assert(world:FindFirstChild("harbor_east"), "missing harbor_east")

local LAYER_NAME = "sea_visual_layer"
local PROTO_NAME = "proto_ab"
local OWNER_TAG = "proto_116"

-- 东港几何真源（与 common/domain/sea_map.lua 完全一致）
local HARBOR_CENTER = { x = 187.5, y = 0, z = 0 }
local GATES = {
  { id = "g1", name = "harbor_east_gate_1", dir = "NW",
    a = { x = 160.5, z = 9.0 },  b = { x = 178.5, z = 27.0 },
    extEnd = "b", reefA = "AH9_4", reefB = "AH9_1", sweepWidth = 19.944, physWidth = 22.800 },
  { id = "g2", name = "harbor_east_gate_2", dir = "NE",
    a = { x = 196.5, z = 27.0 }, b = { x = 214.5, z = 9.0 },
    extEnd = "a", reefA = "AH9_1", reefB = "AH9_2", sweepWidth = 17.803, physWidth = 20.123 },
  { id = "g3", name = "harbor_east_gate_3", dir = "SE",
    a = { x = 214.5, z = -9.0 }, b = { x = 196.5, z = -27.0 },
    extEnd = "b", reefA = "AH9_2", reefB = "AH9_3", sweepWidth = 19.944, physWidth = 22.800 },
  { id = "g4", name = "harbor_east_gate_4", dir = "SW",
    a = { x = 178.5, z = -27.0 }, b = { x = 160.5, z = -9.0 },
    extEnd = "a", reefA = "AH9_3", reefB = "AH9_4", sweepWidth = 17.803, physWidth = 20.123 },
}

-- 东港 4 座环礁中心与面向港心法向（面向港心 = 朝 (187.5, 0, 0)）
local REEFS = {
  { id = "reef_1", name = "AH9_1", pos = { x = 187.5, z = 27.0 },  inDir = { x = 0,  z = -1 }, tangent = { x = 1, z = 0 } },
  { id = "reef_2", name = "AH9_2", pos = { x = 214.5, z = 0.0 },   inDir = { x = -1, z = 0 },  tangent = { x = 0, z = 1 } },
  { id = "reef_3", name = "AH9_3", pos = { x = 187.5, z = -27.0 }, inDir = { x = 0,  z = 1 },  tangent = { x = -1, z = 0 } },
  { id = "reef_4", name = "AH9_4", pos = { x = 160.5, z = 0.0 },   inDir = { x = 1,  z = 0 },  tangent = { x = 0, z = -1 } },
}

-- #113 核验精确资产 URI（严禁猜编号）
local ASSETS = {
  cube          = { mesh = "official://mesh/59268", skin = "official://skin/59268_0" },
  cylinder      = { mesh = "official://mesh/59273", skin = "official://skin/59273_0" },
  cone          = { mesh = "official://mesh/59271", skin = "official://skin/59271_0" },
  sphere        = { mesh = "official://mesh/59274", skin = "official://skin/59274_0" },
  lamp_forest   = { mesh = "official://mesh/55714", skin = "official://skin/55714_0" }, -- S12路灯b / 森林路灯架
  lamp_gothic   = { mesh = "official://mesh/57196", skin = "official://skin/57196_0" }, -- 第五人格_路灯 / 哥特路灯
  dock_pillar   = { mesh = "official://mesh/56709", skin = "official://skin/56709_0" }, -- 海盗码头柱
  dock_bollard  = { mesh = "official://mesh/56710", skin = "official://skin/56710_0" }, -- 海盗码头系缆器
  wood_stake1   = { mesh = "official://mesh/57068", skin = "official://skin/57068_0" }, -- 破旧木条1（尖顶木桩）
  wood_stake2   = { mesh = "official://mesh/57069", skin = "official://skin/57069_0" }, -- 破旧木条2
  wood_stake3   = { mesh = "official://mesh/57070", skin = "official://skin/57070_0" }, -- 破旧木条3
  lantern_oil   = { mesh = "official://mesh/55709", skin = "official://skin/55709_0" }, -- 闪闪油灯
  lantern_ground = { mesh = "official://mesh/7000091", skin = "official://skin/7000091_0" }, -- 地灯
  crate_slat    = { mesh = "official://mesh/57189", skin = "official://skin/57189_0" }, -- 货物板条箱
  crate_big     = { mesh = "official://mesh/55459", skin = "official://skin/55459_0" }, -- 大木箱
  barrel        = { mesh = "official://mesh/55078", skin = "official://skin/55078_0" }, -- 木桶
  cyan_strip    = { mesh = "official://mesh/54472", skin = "official://skin/54472_0" }, -- 青色细光带
  cyan_frame    = { mesh = "official://mesh/54475", skin = "official://skin/54475_0" }, -- 青色横向光条框
  cyan_curtain  = { mesh = "official://mesh/54479", skin = "official://skin/54479_0" }, -- 青色竖向光幕
  fx_portal_sq  = "official://effect/4174", -- 方形传送门
  fx_portal_ov  = "official://effect/286",  -- 传送门2
  ship_lv1      = "map://preset/1a8bb20849a34b45875609a3889ef5d8", -- 战舰Lv1
  ship_lv7      = "map://preset/7cbb1456fe04446fa559a4b222f44a53", -- 战舰Lv7
}

local TEN_KILL_SCALE = 1.5 ^ (1 / 3) -- 1.1447142425533
local SAMPLE_SHOALS = {
  "shoal_island_ag5", "shoal_harbor_1", "shoal_harbor_2", "shoal_harbor_3", "shoal_harbor_4",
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

local function yaw_quat(rad)
  return Quaternion.New(0, math.sin(rad * 0.5), 0, math.cos(rad * 0.5))
end

local function gate_geom(g)
  local dx = g.b.x - g.a.x
  local dz = g.b.z - g.a.z
  local span = math.sqrt(dx * dx + dz * dz)
  local ux, uz = dx / span, dz / span
  local mx, mz = (g.a.x + g.b.x) * 0.5, (g.a.z + g.b.z) * 0.5
  -- 朝外法向：指向远离东港中心方向
  local nx, nz = mx - HARBOR_CENTER.x, mz - HARBOR_CENTER.z
  local nlen = math.sqrt(nx * nx + nz * nz)
  local ox, oz = nx / nlen, nz / nlen
  local yawRad = math.atan(-dz, dx)
  return {
    mx = mx, mz = mz, span = span,
    ux = ux, uz = uz, ox = ox, oz = oz,
    ix = -ox, iz = -oz, yawRad = yawRad,
  }
end

-- #115 定案 Water-B 与原基线 Water-A 切换（含东港 4 礁 + 东北岛浅滩）
local function apply_water_preset(isB)
  local colors = isB and {
    { 10, 56, 98 }, { 26, 118, 142 }, { 96, 138, 182 }, { 178, 206, 228 },
  } or {
    { 8, 54, 96 }, { 24, 134, 158 }, { 142, 190, 245 }, { 242, 248, 255 },
  }
  for i = 1, 4 do
    su:SetProperty("ModelColor" .. i, rgb(colors[i]))
  end
  local mp = MaterialParam.New()
  local src = isB and {
    MaterialDepthScale = 0.44, MaterialDepthContrast = 0.42, MaterialOpacityMax = 0.88,
    MaterialRippleDensity = 0.55, MaterialReflectStrength = 0.42, MaterialReflectScope = 0.48,
    MaterialWaveLightScale = 0.90, MaterialWaveLightDensity = 0.28, MaterialWaveLightScope = 0.36,
    MaterialFoamWidth = 0.85, MaterialFoamStep = 0.72, MaterialFoamStrength = 0.42,
    MaterialFoamSpeed = 2.0, MaterialFoamEmis = 0.04, MaterialEdgeWeaken = 0.65, MaterialEdgeWidth = 0.58,
    MaterialSFoamType = 0.0, MaterialSFoamBrightness = 0.0, MaterialSFoamContrast = 0.0, MaterialSFoamTiling = 1.0,
    MaterialEnableTiling = true, MaterialEnableRipples = false,
  } or {
    MaterialDepthScale = 0.38, MaterialDepthContrast = 0.58, MaterialOpacityMax = 0.90,
    MaterialRippleDensity = 1.15, MaterialReflectStrength = 0.68, MaterialReflectScope = 0.65,
    MaterialWaveLightScale = 1.2, MaterialWaveLightDensity = 0.45, MaterialWaveLightScope = 0.55,
    MaterialFoamWidth = 1.15, MaterialFoamStep = 0.58, MaterialFoamStrength = 0.65,
    MaterialFoamSpeed = 2.4, MaterialFoamEmis = 0.10, MaterialEdgeWeaken = 0.50, MaterialEdgeWidth = 0.45,
    MaterialSFoamType = 0.0, MaterialSFoamBrightness = 0.0, MaterialSFoamContrast = 0.0, MaterialSFoamTiling = 1.0,
    MaterialEnableTiling = true, MaterialEnableRipples = false,
  }
  for k, v in pairs(src) do mp[k] = v end
  su:SetProperty("MaterialParam", mp)
  for _, name in ipairs(SAMPLE_SHOALS) do
    local u = seaEnv:FindFirstChild(name)
    if u then
      local c = isB
        and ((name == "shoal_island_ag5") and { 118, 134, 126 } or { 110, 126, 120 })
        or ((name == "shoal_island_ag5") and { 162, 154, 118 } or { 150, 144, 112 })
      u:SetProperty("ModelColor1", rgb(c))
    end
  end
end

local function set_east_gates_props(castShadow, alpha, colorRgb)
  for _, g in ipairs(GATES) do
    local wall = assert(find_child(harborEast, g.name), "missing " .. g.name)
    wall:SetProperty("CastShadow", castShadow)
    if alpha ~= nil then wall:SetProperty("ModelAlpha", alpha) end
    if colorRgb ~= nil then wall:SetProperty("ModelColor1", rgb(colorRgb)) end
  end
end

local function cleanup_proto()
  local layer = find_child(world, LAYER_NAME)
  if layer then
    local proto = find_child(layer, PROTO_NAME)
    if proto then proto:Destroy() end
    if #layer:GetChildren() == 0 then layer:Destroy() end
  end
end

local function ensure_proto_root()
  local layer = find_child(world, LAYER_NAME)
  if not layer then
    layer = assert(world:CreateUnit("Folder", { Name = LAYER_NAME }))
    pcall(function() layer:AddAttribute("VisualLayerOwner", LAYER_NAME) end)
    pcall(function() layer:AddAttribute("VisualLayerBatch", OWNER_TAG) end)
  end
  local proto = find_child(layer, PROTO_NAME)
  if proto then proto:Destroy() end
  proto = assert(world:CreateUnit("Folder", { Name = PROTO_NAME }))
  proto:SetParent(layer)
  pcall(function() proto:AddAttribute("VisualLayerOwner", OWNER_TAG) end)
  return proto
end

local function make_folder(parent, name, key)
  local f = assert(world:CreateUnit("Folder", { Name = name }))
  f:SetParent(parent)
  pcall(function() f:AddAttribute("VisualLayerOwner", OWNER_TAG) end)
  if key then pcall(function() f:AddAttribute("VisualLayerKey", key) end) end
  return f
end

local function make_render(parent, name, asset, pos, rot, scale, col, alpha)
  local u = assert(world:CreateUnit("RenderUnit", { Name = name }))
  u:SetParent(parent)
  u:SetProperty("RenderMeshId", asset.mesh)
  u:SetProperty("SkinId", asset.skin)
  u:SetPosition(pos)
  u:SetRotation(rot or Quaternion.New(0, 0, 0, 1))
  u:SetScale(scale or Vector3.New(1, 1, 1))
  if col then u:SetProperty("ModelColor1", rgb(col)) end
  u:SetProperty("ModelAlpha", alpha ~= nil and alpha or 1)
  u:SetProperty("ModelVisible", true)
  u:SetProperty("CastShadow", false)
  pcall(function() u:AddAttribute("VisualLayerOwner", OWNER_TAG) end)
  return u
end

local function make_effect(parent, name, effectId, pos, rot, scale)
  local opts = {
    Name = name,
    EffectId = effectId,
    Position = pos,
    ForceLoop = true,
    Duration = 0,
    Visible = true,
  }
  if scale then opts.Scale = scale end
  local u = assert(world:CreateUnit("EffectUnit", opts))
  u:SetParent(parent)
  pcall(function() u:SetProperty("EffectId", effectId) end)
  pcall(function()
    if u.SetPosition then u:SetPosition(pos) else u:SetProperty("Position", pos) end
  end)
  if rot then
    pcall(function()
      if u.SetRotation then u:SetRotation(rot) else u:SetProperty("Rotation", rot) end
    end)
  end
  if scale then
    pcall(function()
      if u.SetScale then u:SetScale(scale) else u:SetProperty("Scale", scale) end
    end)
  end
  pcall(function() u:SetProperty("ForceLoop", true) end)
  pcall(function() u:SetProperty("Duration", 0) end)
  pcall(function() u:SetProperty("Visible", true) end)
  pcall(function() u:AddAttribute("VisualLayerOwner", OWNER_TAG) end)
  return u
end

local function make_light_orb(parent, name, pos, radius, colRgb)
  -- 优先尝试 SimplePointLight，不可用时回退纯 RenderUnit 亮球
  local ok, light = pcall(function()
    local u = world:CreateUnit("SimplePointLight", { Name = name })
    u:SetParent(parent)
    u:SetPosition(pos)
    pcall(function() u:SetProperty("Color", rgb(colRgb or { 255, 224, 152 })) end)
    pcall(function() u:SetProperty("Brightness", 3.0) end)
    pcall(function() u:SetProperty("Radius", radius or 1.4) end)
    pcall(function() u:SetProperty("Shadows", false) end)
    pcall(function() u:AddAttribute("VisualLayerOwner", OWNER_TAG) end)
    return u
  end)
  if ok and light then return light end
  return make_render(parent, name .. "_orb", ASSETS.sphere, pos, nil,
    Vector3.New(radius or 0.35, radius or 0.35, radius or 0.35), colRgb or { 255, 224, 152 }, 0.92)
end

-- 统一固定机位工厂（与 #115 make_cam 对齐）
local function make_cam(shipX, shipZ, lookX, lookZ, backDist, eyeY, targetY)
  local dx, dz = lookX - shipX, lookZ - shipZ
  local len = math.sqrt(dx * dx + dz * dz)
  local ux, uz = dx / len, dz / len
  local eye = Vector3.New(shipX - ux * backDist, eyeY, shipZ - uz * backDist)
  local target = Vector3.New(shipX + ux * 28, targetY, shipZ + uz * 28)
  return CFrame.LookAt(eye, target)
end

local CORE_CAMS = {
  -- ① #115 机位 ①：东港泊位 (181.5, 0, 0) 朝西北门 (169.5, 0, 18)
  { id = "cam1_berth", cf = make_cam(181.5, 0, 169.5, 18, 18, 14, 1.5), fov = 55 },
  -- ② #115 机位 ②：东港西北门外 12m (161.015, 0, 26.485) 朝东港西北门内望（辨识港门+港岸）
  { id = "cam2_gate_out_in", cf = CFrame.LookAt(Vector3.New(148.5, 14.5, 39.0), Vector3.New(174.0, 2.5, 13.5)), fov = 55 },
  -- ③ 东港总览高俯视（4 门 + 4 礁 + 泊位全貌）
  { id = "cam3_overview", cf = CFrame.LookAt(Vector3.New(144.0, 56.0, -34.0), Vector3.New(187.5, 0.0, 0.0)), fov = 52 },
  -- ④ 西北门近景斜视（含 AH9_1 端头 #108 修缝锚固位、灯柱与门顶光带细节）
  { id = "cam4_gate_close", cf = CFrame.LookAt(Vector3.New(155.0, 11.5, 29.5), Vector3.New(175.5, 3.2, 21.5)), fov = 50 },
}

local function snap_cams(cams)
  local res = {}
  for _, cam in ipairs(cams) do
    local p = world:CaptureScreenshot({
      CFrame = cam.cf,
      FieldOfView = cam.fov or 55,
      Width = 1280,
      Height = 720,
      DirPath = outDir,
    })
    res[#res + 1] = cam.id .. "=" .. tostring(p)
  end
  return table.concat(res, "|")
end

-- 灯柱构造：基于实机标定校准（56709 原高 5.0m 宽 2.0m、55709 原径 1.5m；官方 _0 皮肤须配暖木/古铜 ModelColor1）
local COLORS = {
  wood_pillar = { 138, 92, 54 },   -- 暖棕码头木柱
  wood_stake1 = { 130, 88, 52 },   -- 旧木桩 1
  wood_stake2 = { 116, 78, 46 },   -- 旧木桩 2
  wood_crate  = { 168, 118, 68 },  -- 浅木板条箱
  wood_chest  = { 140, 90, 48 },   -- 深棕大木箱
  wood_barrel = { 126, 80, 46 },   -- 橡木桶
  wood_bollard = { 134, 98, 68 },  -- 系缆器
  brass_lamp  = { 232, 184, 82 },  -- 复古黄铜油灯/地灯
  warm_glow   = { 255, 224, 146 }, -- 暖白港灯光芯
}

local PILLAR_PRESETS = {
  S1 = {
    label = "S1_compact",
    postY = 0.00,
    pillarScale = Vector3.New(0.50, 0.72, 0.50), -- 宽 1.00m，底 -0.36m 沉水，顶面 Y=3.24m
    lampY = 3.68,
    lampScale = Vector3.New(0.60, 0.60, 0.60),
    orbY = 3.66,
    orbRadius = 0.30,
    stripY = 6.40,
    stripThickY = 0.26,
    stripThickZ = 0.18,
    stripAlpha = 0.45,
    glowThickY = 0.56,
    glowAlpha = 0.16,
    flagY = 2.82,
    flagScale = Vector3.New(0.95, 0.46, 0.08),
    ringRadius = 0.56,
    ringY = 3.16,
  },
  S2 = {
    label = "S2_balanced",
    postY = 0.00,
    pillarScale = Vector3.New(0.60, 1.00, 0.60), -- 宽 1.20m，底 -0.50m 沉水，顶面 Y=4.50m
    lampY = 5.04,
    lampScale = Vector3.New(0.76, 0.76, 0.76),
    orbY = 5.00,
    orbRadius = 0.38,
    stripY = 6.42,
    stripThickY = 0.38,
    stripThickZ = 0.24,
    stripAlpha = 0.55,
    glowThickY = 0.80,
    glowAlpha = 0.20,
    flagY = 3.92,
    flagScale = Vector3.New(1.22, 0.58, 0.10),
    ringRadius = 0.68,
    ringY = 4.42,
  },
  S3 = {
    label = "S3_prominent",
    postY = 0.00,
    pillarScale = Vector3.New(0.72, 1.32, 0.72), -- 宽 1.44m，底 -0.66m 沉水，顶面 Y=5.94m
    lampY = 6.56,
    lampScale = Vector3.New(0.90, 0.90, 0.90),
    orbY = 6.52,
    orbRadius = 0.46,
    stripY = 6.46,
    stripThickY = 0.52,
    stripThickZ = 0.32,
    stripAlpha = 0.65,
    glowThickY = 1.08,
    glowAlpha = 0.24,
    flagY = 5.26,
    flagScale = Vector3.New(1.48, 0.70, 0.12),
    ringRadius = 0.82,
    ringY = 5.84,
  },
}

-- 四港建议副色色板（避开红名/敌方纯红，与青色安全力场门拉开色相）
local ACCENT_PALETTE = {
  east  = { 248, 192, 68 },  -- 东港：旭日琥珀金
  north = { 96, 188, 255 },  -- 北港：极光冰蓝
  south = { 244, 132, 74 },  -- 南港：珊瑚暖橙
  west  = { 76, 206, 150 },  -- 西港：海松翠绿
}

local function pillar_position(g, endTag)
  local gm = gate_geom(g)
  local sign = (endTag == "a") and -1 or 1
  -- 距门心 12.40 m（双柱中心距 24.80 m，内缘净宽 >= 23.60 m，100% 不侵入门洞可通航水域），
  -- 向港内偏 0.65 m 贴近礁岸脚：避开 #108 电墙靠 reef_1/reef_3 延展 2m 锚固轴线防穿模，且不被门墙挡白。
  local alongDist = 12.40
  local outBias = -0.65
  local px = gm.mx + gm.ux * (sign * alongDist) + gm.ox * outBias
  local pz = gm.mz + gm.uz * (sign * alongDist) + gm.oz * outBias
  return Vector3.New(px, 0, pz), gm
end

local function build_single_pillar(parent, prefix, pos, yawRad, preset, accentRgb)
  local grp = make_folder(parent, prefix, "harbor_markers/" .. prefix)
  local rot = yaw_quat(yawRad)
  -- 主体木质海盗码头柱（官方资产 56709 + 暖棕木色），底面沉水稳固
  make_render(grp, prefix .. "_post", ASSETS.dock_pillar,
    Vector3.New(pos.x, preset.postY, pos.z), rot, preset.pillarScale, COLORS.wood_pillar, 1)
  -- 顶部暖色复古油灯（官方资产 55709 + 黄铜色）
  make_render(grp, prefix .. "_lantern", ASSETS.lantern_oil,
    Vector3.New(pos.x, preset.lampY, pos.z), rot, preset.lampScale, COLORS.brass_lamp, 1)
  -- 暖白自发光灯芯球（无阴影、全画质稳定可见）
  make_render(grp, prefix .. "_glow", ASSETS.sphere,
    Vector3.New(pos.x, preset.orbY, pos.z), nil,
    Vector3.New(preset.orbRadius, preset.orbRadius, preset.orbRadius),
    COLORS.warm_glow, 0.94)
  -- 方位副色编码（方案 B 启用：小旗 + 顶环，小面积 <= 10%，青色门光不变）
  if accentRgb then
    local sideDir = Vector3.New(math.cos(yawRad), 0, -math.sin(yawRad))
    local flagPos = Vector3.New(pos.x, preset.flagY, pos.z) + sideDir * (preset.flagScale.x * 0.72)
    make_render(grp, prefix .. "_flag", ASSETS.cube,
      flagPos, rot, preset.flagScale, accentRgb, 1)
    make_render(grp, prefix .. "_ring", ASSETS.cylinder,
      Vector3.New(pos.x, preset.ringY, pos.z), nil,
      Vector3.New(preset.ringRadius, 0.14, preset.ringRadius), accentRgb, 1)
  end
  return grp
end

local function build_gate_top_strip(parent, g, preset, fxMode)
  local gm = gate_geom(g)
  local rot = yaw_quat(gm.yawRad)
  local stripLen = 24.6 -- 精准衔接两侧门柱端头，视觉收口干净
  local pos = Vector3.New(gm.mx, preset.stripY, gm.mz)

  if fxMode == "fx4174" then
    return make_effect(parent, g.id .. "_fx4174", ASSETS.fx_portal_sq,
      Vector3.New(gm.mx, 3.2, gm.mz), rot, Vector3.New(2.4, 0.85, 0.6))
  elseif fxMode == "fx286" then
    return make_effect(parent, g.id .. "_fx286", ASSETS.fx_portal_ov,
      Vector3.New(gm.mx, 3.4, gm.mz), rot, Vector3.New(2.6, 0.85, 0.6))
  end

  local grp = make_folder(parent, g.id .. "_top_strip", "harbor_markers/" .. g.id .. "_top_strip")
  -- 内芯青色细光带（低透明、俯视轮廓极清晰）
  make_render(grp, g.id .. "_strip_core", ASSETS.cube,
    pos, rot, Vector3.New(stripLen, preset.stripThickY, preset.stripThickZ),
    { 120, 248, 255 }, preset.stripAlpha)
  -- 外晕柔光带（更低透明，形成柔和力场门顶光晕）
  make_render(grp, g.id .. "_strip_halo", ASSETS.cube,
    pos, rot, Vector3.New(stripLen + 0.3, preset.glowThickY, preset.stripThickZ * 1.80),
    { 72, 224, 255 }, preset.glowAlpha)
  return grp
end

local function build_all_gate_markers(proto, scaleKey, accentRgb, fxMode)
  local preset = assert(PILLAR_PRESETS[scaleKey], "unknown scale " .. tostring(scaleKey))
  local grp = make_folder(proto, "harbor_markers", "harbor_markers")
  for _, g in ipairs(GATES) do
    local posA, gm = pillar_position(g, "a")
    local posB = pillar_position(g, "b")
    build_single_pillar(grp, g.id .. "_pillar_a", posA, gm.yawRad, preset, accentRgb)
    build_single_pillar(grp, g.id .. "_pillar_b", posB, gm.yawRad + math.pi, preset, accentRgb)
    build_gate_top_strip(grp, g, preset, fxMode)
  end
  return grp
end

-- 港岸轻量语义分化布景（面向港心的无碰撞木桩、暖色港灯、小木箱/木桶）
local function build_shore_props(proto, density)
  if density == "D0" then return 0 end
  local grp = make_folder(proto, "shore_semantics", "shore_semantics")
  local count = 0

  local function place_on_reef(r, inDist, tanOff, y, asset, scale, yawOff, col)
    local px = r.pos.x + r.inDir.x * inDist + r.tangent.x * tanOff
    local pz = r.pos.z + r.inDir.z * inDist + r.tangent.z * tanOff
    local baseYaw = math.atan(-r.inDir.z, r.inDir.x) + (yawOff or 0)
    count = count + 1
    make_render(grp, string.format("%s_prop_%02d", r.id, count), asset,
      Vector3.New(px, y, pz), yaw_quat(baseYaw), scale, col, 1)
  end

  for idx, r in ipairs(REEFS) do
    -- AH9_1/3 (460) 岸脚距礁心约 6.8~8.2m；AH9_2/4 (431) 岸脚距礁心约 7.4~8.8m
    local shoreD = (idx % 2 == 1) and 7.4 or 8.2

    if density == "D1" then
      -- 极简：每礁 1 处小泊点（2 木桩 + 1 板条箱 + 1 暖灯 = 5 件/礁，东港共 20 件）
      place_on_reef(r, shoreD + 0.6, -1.6, 0.55, ASSETS.wood_stake1, Vector3.New(0.65, 0.62, 0.65), 0.15, COLORS.wood_stake1)
      place_on_reef(r, shoreD + 0.8, -0.5, 0.35, ASSETS.wood_stake2, Vector3.New(0.60, 0.54, 0.60), -0.25, COLORS.wood_stake2)
      place_on_reef(r, shoreD - 0.3,  0.9, 0.45, ASSETS.crate_slat,  Vector3.New(0.68, 0.72, 0.68), 0.35, COLORS.wood_crate)
      place_on_reef(r, shoreD - 0.3,  0.9, 1.18, ASSETS.lantern_oil, Vector3.New(0.48, 0.48, 0.48), 0,    COLORS.brass_lamp)
      place_on_reef(r, shoreD - 0.3,  0.9, 1.15, ASSETS.sphere,      Vector3.New(0.24, 0.24, 0.24), 0,    COLORS.warm_glow)
    elseif density == "D2" then
      -- 适中标准：每礁面向港心 2 处成组（1 矮码头柱灯 + 3 木桩 + 1 板条箱 + 1 木桶 + 1 地灯 = 10 件/礁，东港共 40 件）
      -- 组 A（左侧矮码头柱+油灯+双木桩；56709 局部顶 +4.5*scale.y，postY=0.0 时顶面 2.07m，油灯 2.48m 完整露出）
      place_on_reef(r, shoreD + 0.7, -3.2, 0.00, ASSETS.dock_pillar, Vector3.New(0.38, 0.46, 0.38), 0,    COLORS.wood_pillar)
      place_on_reef(r, shoreD + 0.7, -3.2, 2.48, ASSETS.lantern_oil, Vector3.New(0.54, 0.54, 0.54), 0.2,  COLORS.brass_lamp)
      place_on_reef(r, shoreD + 0.7, -3.2, 2.44, ASSETS.sphere,      Vector3.New(0.26, 0.26, 0.26), 0,    COLORS.warm_glow)
      place_on_reef(r, shoreD + 0.9, -2.0, 0.55, ASSETS.wood_stake1, Vector3.New(0.65, 0.60, 0.65), 0.2,  COLORS.wood_stake1)
      place_on_reef(r, shoreD + 0.8, -1.1, 0.35, ASSETS.wood_stake2, Vector3.New(0.60, 0.52, 0.60), -0.3, COLORS.wood_stake2)
      -- 组 B（右侧板条箱+橡木桶+单桩+复古地灯）
      place_on_reef(r, shoreD - 0.3,  1.8, 0.45, ASSETS.crate_slat,  Vector3.New(0.70, 0.74, 0.70), 0.28, COLORS.wood_crate)
      place_on_reef(r, shoreD + 0.1,  3.2, 0.55, ASSETS.barrel,      Vector3.New(0.44, 0.44, 0.44), 0,    COLORS.wood_barrel)
      place_on_reef(r, shoreD + 0.7,  4.1, 0.50, ASSETS.wood_stake1, Vector3.New(0.62, 0.58, 0.62), -0.15, COLORS.wood_stake1)
      place_on_reef(r, shoreD - 0.3,  1.8, 1.15, ASSETS.lantern_ground, Vector3.New(1.45, 1.45, 1.45), 0, COLORS.brass_lamp)
      place_on_reef(r, shoreD - 0.3,  1.8, 1.38, ASSETS.sphere,      Vector3.New(0.22, 0.22, 0.22), 0,    COLORS.warm_glow)
    elseif density == "D3" then
      -- 稍密：沿岸连续排桩 + 3 盏暖灯 + 多箱桶 + 系缆器（21 件/礁，东港共 84 件）
      for t = -4.5, 4.5, 1.5 do
        local st = (math.abs(t) < 2) and ASSETS.wood_stake1 or ASSETS.wood_stake2
        local col = (math.abs(t) < 2) and COLORS.wood_stake1 or COLORS.wood_stake2
        place_on_reef(r, shoreD + 0.9, t, 0.52, st, Vector3.New(0.64, 0.60, 0.64), t * 0.15, col)
      end
      for _, t in ipairs({ -3.8, 0.0, 3.8 }) do
        place_on_reef(r, shoreD + 0.4, t, 0.70, ASSETS.dock_pillar, Vector3.New(0.40, 0.48, 0.40), 0, COLORS.wood_pillar)
        place_on_reef(r, shoreD + 0.4, t, 2.20, ASSETS.lantern_oil, Vector3.New(0.52, 0.52, 0.52), 0, COLORS.brass_lamp)
        place_on_reef(r, shoreD + 0.4, t, 2.16, ASSETS.sphere,      Vector3.New(0.26, 0.26, 0.26), 0, COLORS.warm_glow)
      end
      place_on_reef(r, shoreD - 0.3, -2.0, 0.45, ASSETS.crate_slat,   Vector3.New(0.72, 0.74, 0.72), 0.2,   COLORS.wood_crate)
      place_on_reef(r, shoreD - 0.3, -0.9, 0.52, ASSETS.crate_big,    Vector3.New(0.36, 0.36, 0.36), -0.35, COLORS.wood_chest)
      place_on_reef(r, shoreD - 0.1,  1.6, 0.55, ASSETS.barrel,       Vector3.New(0.46, 0.46, 0.46), 0,     COLORS.wood_barrel)
      place_on_reef(r, shoreD - 0.1,  2.6, 0.52, ASSETS.barrel,       Vector3.New(0.42, 0.42, 0.42), 0.4,   COLORS.wood_barrel)
      place_on_reef(r, shoreD + 0.2,  0.4, 0.40, ASSETS.dock_bollard, Vector3.New(0.24, 0.24, 0.24), 0,     COLORS.wood_bollard)
    end
  end
  return count
end

-- 递归关闭临时加载预制船的所有物理/碰撞/阴影
local function disable_tree_physics(root)
  local function clean(u)
    pcall(function() u:SetProperty("PhysicsActive", false) end)
    pcall(function() u:SetProperty("CanCollide", false) end)
    pcall(function() u:SetProperty("CanQuery", false) end)
    pcall(function() u:SetProperty("CanTouch", false) end)
    pcall(function() u:SetProperty("CastShadow", false) end)
  end
  clean(root)
  for _, ch in ipairs(root:GetDescendants()) do
    clean(ch)
  end
end

local function spawn_ship_preview(parent, name, uri, pos, yawRad, scaleFactor)
  local created = assert(world:CreateAsset(uri, pos), "CreateAsset failed: " .. uri)
  local root = assert(created[1], "empty CreateAsset: " .. uri)
  root:SetName(name)
  root:SetParent(parent)
  disable_tree_physics(root)
  root:SetPosition(pos)
  root:SetRotation(yaw_quat(yawRad))
  if scaleFactor and math.abs(scaleFactor - 1.0) > 1e-4 then
    local ok = pcall(function() root:SetProperty("Scale", scaleFactor) end)
    if not ok then
      pcall(function()
        if root.ScaleTo then
          root:ScaleTo(scaleFactor)
        else
          root:SetScale(Vector3.New(scaleFactor, scaleFactor, scaleFactor))
        end
      end)
    end
  end
  local actualScale = nil
  pcall(function() actualScale = root:GetProperty("Scale") end)
  return root, actualScale
end

-- 契约自检
local function run_audit()
  local forbidden = { "_树干_", "_绿地岩石", "_海岛石头", "出生点" }
  local heChildren = #harborEast:GetChildren()
  assert(heChildren == 8, "harbor_east children != 8: " .. tostring(heChildren))

  local layer = assert(find_child(world, LAYER_NAME), "missing sea_visual_layer")
  local proto = assert(find_child(layer, PROTO_NAME), "missing proto_ab")
  local renderCount, effectCount, otherCount, staticOk, staticFail = 0, 0, 0, 0, 0
  local physViolations, nameViolations = 0, 0

  for _, u in ipairs(proto:GetDescendants()) do
    local name = u.Name
    for _, bad in ipairs(forbidden) do
      if name:find(bad, 1, true) then nameViolations = nameViolations + 1 end
    end
    local kind = u:GetUnitType()
    if kind == "RenderUnit" then
      renderCount = renderCount + 1
      if u:GetProperty("CastShadow") ~= false then physViolations = physViolations + 1 end
      for _, k in ipairs({ "PhysicsActive", "CanCollide", "CanQuery" }) do
        if u:GetProperty(k) ~= nil then physViolations = physViolations + 1 end
      end
      local ok = pcall(function() u:SetProperty("IsStaticOptimization", true) end)
      if ok and u:GetProperty("IsStaticOptimization") == true then
        staticOk = staticOk + 1
      else
        staticFail = staticFail + 1
      end
    elseif kind == "EffectUnit" then
      effectCount = effectCount + 1
    elseif kind == "WorldUnit" then
      otherCount = otherCount + 1
      for _, k in ipairs({ "PhysicsActive", "CanCollide", "CanQuery", "CastShadow" }) do
        if u:GetProperty(k) == true then physViolations = physViolations + 1 end
      end
    end
  end

  -- 统计 4 道门实测柱间视觉净宽（S2 柱宽 1.20m，单侧半径 0.60m）
  local gateStats = {}
  for _, g in ipairs(GATES) do
    local pa = pillar_position(g, "a")
    local pb = pillar_position(g, "b")
    local dist = math.sqrt((pb.x - pa.x)^2 + (pb.z - pa.z)^2)
    local clearInner = dist - 1.20
    gateStats[#gateStats + 1] = string.format("%s:cc=%.2f,inner=%.2f,phys=%.2f,sweep=%.2f",
      g.id, dist, clearInner, g.physWidth, g.sweepWidth)
  end

  return string.format(
    "AUDIT|he_children=%d|render=%d|effect=%d|world=%d|phys_viol=%d|name_viol=%d|static_ok=%d|static_fail=%d|gates=%s",
    heChildren, renderCount, effectCount, otherCount, physViolations, nameViolations, staticOk, staticFail,
    table.concat(gateStats, ";")
  )
end

-- =================== ACTION DISPATCH ===================

if action == "INSPECT_BASELINE" then
  local parts = {}
  parts[#parts + 1] = "roots=" .. tostring(#world:GetChildren())
  parts[#parts + 1] = "he_children=" .. tostring(#harborEast:GetChildren())
  parts[#parts + 1] = "sea_env=" .. tostring(#seaEnv:GetChildren())
  parts[#parts + 1] = "has_visual=" .. tostring(find_child(world, LAYER_NAME) ~= nil)
  for _, g in ipairs(GATES) do
    local w = find_child(harborEast, g.name)
    if w then
      local p, s = w:GetPosition(), w:GetScale()
      parts[#parts + 1] = string.format("%s(cast=%s,a=%.2f,st=%s,p=%.2f/%.2f/%.2f,s=%.2f/%.2f/%.2f)",
        g.id, tostring(w:GetProperty("CastShadow")), tonumber(w:GetProperty("ModelAlpha")) or -1,
        tostring(w:GetProperty("IsStaticOptimization")), p.x, p.y, p.z, s.x, s.y, s.z)
    end
  end
  local mp = su:GetProperty("MaterialParam")
  parts[#parts + 1] = string.format("water_ripple=%.2f|water_reflect=%.2f", mp.MaterialRippleDensity, mp.MaterialReflectStrength)
  return table.concat(parts, "|")
end

if action == "RESTORE" then
  cleanup_proto()
  apply_water_preset(false)
  set_east_gates_props(true, 1.0, nil)
  local mp = su:GetProperty("MaterialParam")
  return string.format(
    "RESTORED|roots=%d|has_visual=%s|he_children=%d|g1_cast=%s|ripple=%.2f|reflect=%.2f|sea_env=%d",
    #world:GetChildren(),
    tostring(find_child(world, LAYER_NAME) ~= nil),
    #harborEast:GetChildren(),
    tostring(find_child(harborEast, "harbor_east_gate_1"):GetProperty("CastShadow")),
    mp.MaterialRippleDensity,
    mp.MaterialReflectStrength,
    #seaEnv:GetChildren()
  )
end

-- 0) 资产标定场（在东港内偏东空旷水面 X=187.5, Z=0 一排 1:1 实测全部候选资产 + 1x1x1 方块尺）
if action == "PREP_CALIB" then
  cleanup_proto()
  apply_water_preset(true)
  set_east_gates_props(false, 1.0, nil)
  local proto = ensure_proto_root()
  local row1Z, row2Z = 4.0, -5.0
  local itemsRow1 = {
    { n = "ruler_1m",      a = ASSETS.cube,          col = { 255, 220, 40 }, x = 175 },
    { n = "lamp_55714",    a = ASSETS.lamp_forest,   col = nil,              x = 179 },
    { n = "lamp_57196",    a = ASSETS.lamp_gothic,   col = nil,              x = 183 },
    { n = "pillar_56709",  a = ASSETS.dock_pillar,   col = nil,              x = 187 },
    { n = "oil_55709",     a = ASSETS.lantern_oil,   col = nil,              x = 191 },
    { n = "gnd_7000091",   a = ASSETS.lantern_ground,col = nil,              x = 194 },
    { n = "stake_57068",   a = ASSETS.wood_stake1,   col = nil,              x = 197 },
    { n = "stake_57069",   a = ASSETS.wood_stake2,   col = nil,              x = 200 },
  }
  local itemsRow2 = {
    { n = "ruler_row2",    a = ASSETS.cube,          col = { 255, 220, 40 }, x = 175 },
    { n = "crate_57189",   a = ASSETS.crate_slat,    col = nil,              x = 179 },
    { n = "crate_55459",   a = ASSETS.crate_big,     col = nil,              x = 183 },
    { n = "barrel_55078",  a = ASSETS.barrel,        col = nil,              x = 187 },
    { n = "bollard_56710", a = ASSETS.dock_bollard,  col = nil,              x = 192 },
    { n = "strip_54472",   a = ASSETS.cyan_strip,    col = nil,              x = 197 },
    { n = "frame_54475",   a = ASSETS.cyan_frame,    col = nil,              x = 201 },
  }
  for _, it in ipairs(itemsRow1) do
    make_render(proto, it.n, it.a, Vector3.New(it.x, 0.5, row1Z), nil, Vector3.New(1, 1, 1), it.col, 1)
  end
  for _, it in ipairs(itemsRow2) do
    make_render(proto, it.n, it.a, Vector3.New(it.x, 0.5, row2Z), nil, Vector3.New(1, 1, 1), it.col, 1)
  end
  -- 特效候选 4174 与 286 独立放北侧空水区
  make_effect(proto, "fx_4174", ASSETS.fx_portal_sq, Vector3.New(182, 2.5, 12), nil, Vector3.New(1, 1, 1))
  make_effect(proto, "fx_286",  ASSETS.fx_portal_ov, Vector3.New(193, 2.5, 12), nil, Vector3.New(1, 1, 1))
  return "PREP_CALIB=ok"
end

if action == "SNAP_CALIB" then
  local cams = {
    { id = "calib_row1_front", cf = CFrame.LookAt(Vector3.New(187.5, 4.5, -13.5), Vector3.New(187.5, 2.2, 4.0)), fov = 52 },
    { id = "calib_row2_front", cf = CFrame.LookAt(Vector3.New(187.5, 4.5, -21.0), Vector3.New(187.5, 1.8, -5.0)), fov = 52 },
    { id = "calib_fx_front",   cf = CFrame.LookAt(Vector3.New(187.5, 4.8, -2.5),  Vector3.New(187.5, 2.6, 12.0)), fov = 54 },
    { id = "calib_top",        cf = CFrame.LookAt(Vector3.New(187.5, 26.0, -14.0), Vector3.New(187.5, 0.5, 1.5)), fov = 55 },
  }
  return snap_cams(cams)
end

-- 1) 门墙水面黑带消除 A/B（G0_base / G1_noshadow / G2_tuned）
if action == "PREP_SHADOW" then
  cleanup_proto()
  apply_water_preset(true)
  if variant == "G0_base" then
    set_east_gates_props(true, 1.0, nil)
  elseif variant == "G1_noshadow" then
    set_east_gates_props(false, 1.0, nil)
  elseif variant == "G2_tuned" then
    set_east_gates_props(false, 0.72, nil)
  end
  return "PREP_SHADOW=" .. variant
end

if action == "SNAP_SHADOW" then
  return snap_cams(CORE_CAMS)
end

-- 2) 港门灯柱 + 门顶细光带 3 档尺度 A/B（S1 / S2 / S3 / S3_fx4174 / S3_fx286）
if action == "PREP_GATE_SCALE" then
  cleanup_proto()
  apply_water_preset(true)
  set_east_gates_props(false, 0.82, nil)
  local proto = ensure_proto_root()
  local scaleKey, fxMode = variant, nil
  if variant == "S3_fx4174" then scaleKey, fxMode = "S2", "fx4174"
  elseif variant == "S3_fx286" then scaleKey, fxMode = "S2", "fx286" end
  build_all_gate_markers(proto, scaleKey, nil, fxMode)
  -- 在西北门 b 端灯柱港内侧 2.2m 放 1x1x1m 黄色方块尺（用于三视图标定）
  local pb, gm = pillar_position(GATES[1], "b")
  local rulerPos = Vector3.New(pb.x + gm.ix * 2.0, 0.5, pb.z + gm.iz * 2.0)
  make_render(proto, "ruler_1m_gate", ASSETS.cube, rulerPos, nil, Vector3.New(1, 1, 1), { 255, 220, 40 }, 1)
  return "PREP_GATE_SCALE=" .. variant
end

if action == "SNAP_GATE_SCALE" then
  local pb, gm = pillar_position(GATES[1], "b")
  local cams = {}
  for _, c in ipairs(CORE_CAMS) do cams[#cams + 1] = c end
  -- 附三视图（正视/侧视/俯视）从港内无门墙遮挡方向拍西北门 b 端灯柱 + 1x1x1m 方块尺 + #108 端头接缝
  cams[#cams + 1] = {
    id = "tri_front",
    cf = CFrame.LookAt(Vector3.New(pb.x + gm.ix * 11.5, 3.8, pb.z + gm.iz * 11.5), Vector3.New(pb.x, 3.0, pb.z)),
    fov = 48,
  }
  cams[#cams + 1] = {
    id = "tri_side",
    cf = CFrame.LookAt(Vector3.New(pb.x - gm.ux * 10.5 + gm.ix * 3.0, 3.8, pb.z - gm.uz * 10.5 + gm.iz * 3.0),
      Vector3.New(pb.x, 3.0, pb.z)),
    fov = 48,
  }
  cams[#cams + 1] = {
    id = "tri_top",
    cf = CFrame.LookAt(Vector3.New(pb.x + gm.ix * 2.5, 16.5, pb.z + gm.iz * 2.5), Vector3.New(pb.x, 1.5, pb.z)),
    fov = 50,
  }
  return snap_cams(cams)
end

-- 3) 港岸轻量语义分化密度 A/B（D0 / D1 / D2 / D3 + 东北宝箱岛同俯角对照）
if action == "PREP_SHORE" then
  cleanup_proto()
  apply_water_preset(true)
  set_east_gates_props(false, 0.82, nil)
  local proto = ensure_proto_root()
  build_all_gate_markers(proto, "S2", nil, nil)
  local n = build_shore_props(proto, variant)
  return "PREP_SHORE=" .. variant .. "|props=" .. tostring(n)
end

if action == "SNAP_SHORE" then
  local cams = {}
  for _, c in ipairs(CORE_CAMS) do cams[#cams + 1] = c end
  -- 面向北礁 AH9_1 港心岸沿特写 + 东北宝箱岛同距离俯斜对照（验证 1 秒辨识港礁 vs 野外岛）
  cams[#cams + 1] = {
    id = "cam5_reef1_shore",
    cf = CFrame.LookAt(Vector3.New(187.5, 10.5, 3.5), Vector3.New(187.5, 1.2, 23.0)),
    fov = 52,
  }
  if variant == "D2" then
    cams[#cams + 1] = {
      id = "cam6_wild_island_ref",
      cf = CFrame.LookAt(Vector3.New(150.0, 10.5, 126.5), Vector3.New(150.0, 1.2, 146.0)),
      fov = 52,
    }
  end
  return snap_cams(cams)
end

-- 4) 四港方位副色 A/B（CA_unified vs CB_accent）
if action == "PREP_COLOR" then
  cleanup_proto()
  apply_water_preset(true)
  set_east_gates_props(false, 0.82, nil)
  local proto = ensure_proto_root()
  local accent = (variant == "CB_accent") and ACCENT_PALETTE.east or nil
  build_all_gate_markers(proto, "S2", accent, nil)
  build_shore_props(proto, "D2")
  return "PREP_COLOR=" .. variant
end

if action == "SNAP_COLOR" then
  local pb, gm = pillar_position(GATES[1], "b")
  local cams = {}
  for _, c in ipairs(CORE_CAMS) do cams[#cams + 1] = c end
  cams[#cams + 1] = {
    id = "cam5_pillar_accent_close",
    cf = CFrame.LookAt(Vector3.New(pb.x + gm.ix * 9.5, 4.2, pb.z + gm.iz * 9.5), Vector3.New(pb.x, 3.8, pb.z)),
    fov = 46,
  }
  return snap_cams(cams)
end

-- 5) Lv1 与 Lv7 十杀（x1.144714）正式实船过东港 4 门复核
if action == "PREP_SHIPS" then
  cleanup_proto()
  apply_water_preset(true)
  set_east_gates_props(false, 0.82, nil)
  local proto = ensure_proto_root()
  build_all_gate_markers(proto, "S2", ACCENT_PALETTE.east, nil)
  build_shore_props(proto, "D2")
  local sgrp = make_folder(proto, "ship_check", "ship_check")

  -- g1（西北门）：双 Lv7 十杀船并排交会（横向偏移各 ±2.96m，留 0.2m 船间余量，总跨 12.647m 扫球）
  local gm1 = gate_geom(GATES[1])
  local yawOut1 = math.atan(gm1.ox, gm1.oz)
  local _, s1 = spawn_ship_preview(sgrp, "g1_lv7_left",  ASSETS.ship_lv7,
    Vector3.New(gm1.mx - gm1.ux * 2.96, 0, gm1.mz - gm1.uz * 2.96), yawOut1, TEN_KILL_SCALE)
  spawn_ship_preview(sgrp, "g1_lv7_right", ASSETS.ship_lv7,
    Vector3.New(gm1.mx + gm1.ux * 2.96, 0, gm1.mz + gm1.uz * 2.96), yawOut1 + math.pi, TEN_KILL_SCALE)
  make_render(sgrp, "g1_ruler", ASSETS.cube,
    Vector3.New(gm1.mx, 0.5, gm1.mz), nil, Vector3.New(1, 1, 1), { 255, 220, 40 }, 1)

  -- g2（东北门，最窄斜坡门 20.123m）：双 Lv7 十杀船并排交会，偏向右侧安全中心（+1.38m 处居中，双船偏 ±2.96m）
  local gm2 = gate_geom(GATES[2])
  local yawOut2 = math.atan(gm2.ox, gm2.oz)
  spawn_ship_preview(sgrp, "g2_lv7_left",  ASSETS.ship_lv7,
    Vector3.New(gm2.mx + gm2.ux * (-1.58), 0, gm2.mz + gm2.uz * (-1.58)), yawOut2, TEN_KILL_SCALE)
  spawn_ship_preview(sgrp, "g2_lv7_right", ASSETS.ship_lv7,
    Vector3.New(gm2.mx + gm2.ux * (4.34),  0, gm2.mz + gm2.uz * (4.34)),  yawOut2 + math.pi, TEN_KILL_SCALE)

  -- g3（东南门）：单 Lv7 十杀船出港姿态
  local gm3 = gate_geom(GATES[3])
  local yawOut3 = math.atan(gm3.ox, gm3.oz)
  spawn_ship_preview(sgrp, "g3_lv7_center", ASSETS.ship_lv7,
    Vector3.New(gm3.mx, 0, gm3.mz), yawOut3, TEN_KILL_SCALE)

  -- g4（西南门，同为斜坡门 20.123m）：Lv1 基础船 + Lv7 十杀船同门并列对比
  local gm4 = gate_geom(GATES[4])
  local yawOut4 = math.atan(gm4.ox, gm4.oz)
  local _, s4 = spawn_ship_preview(sgrp, "g4_lv1_left",  ASSETS.ship_lv1,
    Vector3.New(gm4.mx - gm4.ux * 2.4, 0, gm4.mz - gm4.uz * 2.4), yawOut4, 1.0)
  spawn_ship_preview(sgrp, "g4_lv7_right", ASSETS.ship_lv7,
    Vector3.New(gm4.mx + gm4.ux * 3.2, 0, gm4.mz + gm4.uz * 3.2), yawOut4, TEN_KILL_SCALE)

  return string.format("PREP_SHIPS=ok|tenkill=%.6f|lv7_scale=%s|lv1_scale=%s",
    TEN_KILL_SCALE, tostring(s1), tostring(s4))
end

if action == "SNAP_SHIPS" then
  local cams = {}
  for _, g in ipairs(GATES) do
    local gm = gate_geom(g)
    -- 门外 22m、高 15m 斜俯正视该门（完整包含两灯柱、门顶光带与过门实船）
    cams[#cams + 1] = {
      id = "ship_" .. g.id .. "_front",
      cf = CFrame.LookAt(Vector3.New(gm.mx + gm.ox * 22.0, 15.0, gm.mz + gm.oz * 22.0),
        Vector3.New(gm.mx, 2.0, gm.mz)),
      fov = 56,
    }
  end
  -- 附东港四门实船总览高俯视
  cams[#cams + 1] = {
    id = "ship_all4_top",
    cf = CFrame.LookAt(Vector3.New(187.5, 68.0, -24.0), Vector3.New(187.5, 0.0, 0.0)),
    fov = 56,
  }
  return snap_cams(cams)
end

-- 6) 契约自检（在最终推荐配置上检查并回读 IsStaticOptimization=true）
if action == "AUDIT" then
  cleanup_proto()
  apply_water_preset(true)
  set_east_gates_props(false, 0.82, nil)
  local proto = ensure_proto_root()
  build_all_gate_markers(proto, "S2", ACCENT_PALETTE.east, nil)
  build_shore_props(proto, "D2")
  return run_audit()
end

error("unknown action: " .. tostring(action))

