-- 原型 #115 进阶验证：
-- 1) 浮标造型标定（延迟加载确认：1x1x1 方块尺 vs 57704 vs 基础几何航海浮标）
-- 2) 视觉外海延伸 (1400x1325) + Water-B 降噪 + 远景大气雾 + 浮标密度 (CA/CB/CC) 对比
-- 全部改动可一键完整回滚
local action = "__ACTION__" -- "PREP_CALIB" | "SNAP_CALIB" | "PREP_COMBO" | "SNAP_COMBO" | "RESTORE"
local variant = "__VARIANT__" -- "CA" (纯雾+外海延伸) | "CB" (+65m稀疏浮标) | "CC" (+28m中密浮标)
local outDir = "__OUTDIR__"

local world = editor:GetService("World")
local lighting = editor:GetService("Lighting")
local water = assert(world:FindFirstChild("绕岛试航水面"), "missing water")
local su = assert(water:FindFirstChild("水体材质"), "missing 水体材质")
local seaEnv = assert(world:FindFirstChild("sea_environment"), "missing sea_environment")
local seabed = assert(seaEnv:FindFirstChild("seabed_deep"), "missing seabed_deep")

local FOG_NAME = "__proto_115_fog__"
local LAYER_NAME = "sea_visual_layer"
local SAMPLE_SHOALS = {
  "shoal_island_ag5", "shoal_harbor_1", "shoal_harbor_2", "shoal_harbor_3", "shoal_harbor_4",
}

local function find_child(parent, name)
  for _, ch in ipairs(parent:GetChildren()) do
    if ch.Name == name then return ch end
  end
  return nil
end

local function rgb(t) return Color3.FromRGB(t[1], t[2], t[3]) end

local function cleanup_overlay()
  local fog = find_child(lighting, FOG_NAME)
  if fog then fog:Destroy() end
  local layer = find_child(world, LAYER_NAME)
  if layer then
    local proto = find_child(layer, "proto_ab")
    if proto then proto:Destroy() end
    if #layer:GetChildren() == 0 then layer:Destroy() end
  end
end

local function apply_water_preset(isB, extendSea)
  local colors = isB and {
    { 10, 56, 98 }, { 26, 118, 142 }, { 96, 138, 182 }, { 178, 206, 228 },
  } or {
    { 8, 54, 96 }, { 24, 134, 158 }, { 142, 190, 245 }, { 242, 248, 255 },
  }
  for i = 1, 4 do su:SetProperty("ModelColor" .. i, rgb(colors[i])) end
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

  if extendSea then
    water:SetScale(Vector3.New(1600, 4, 1525))
    seabed:SetScale(Vector3.New(1620, 0.5, 1545))
  else
    water:SetScale(Vector3.New(600, 4, 525))
    seabed:SetScale(Vector3.New(620, 0.5, 545))
  end
end

local function ensure_proto_root()
  local layer = find_child(world, LAYER_NAME)
  if not layer then
    layer = assert(world:CreateUnit("Folder", { Name = LAYER_NAME }))
    pcall(function() layer:AddAttribute("VisualLayerOwner", "proto_115") end)
  end
  local proto = find_child(layer, "proto_ab")
  if proto then proto:Destroy() end
  proto = assert(world:CreateUnit("Folder", { Name = "proto_ab" }))
  proto:SetParent(layer)
  pcall(function() proto:AddAttribute("VisualLayerOwner", "proto_115") end)
  return proto
end

local function make_render(parent, name, meshId, skinId, pos, scale, col)
  local u = assert(world:CreateUnit("RenderUnit", { Name = name }))
  u:SetParent(parent)
  u:SetProperty("RenderMeshId", meshId)
  u:SetProperty("SkinId", skinId)
  u:SetPosition(pos)
  u:SetRotation(Quaternion.New(0, 0, 0, 1))
  u:SetScale(scale)
  if col then u:SetProperty("ModelColor1", rgb(col)) end
  u:SetProperty("ModelAlpha", 1)
  u:SetProperty("ModelVisible", true)
  u:SetProperty("CastShadow", false)
  return u
end

local function build_geo_buoy(parent, key, x, z)
  local f = assert(world:CreateUnit("Folder", { Name = key }))
  f:SetParent(parent)
  pcall(function() f:AddAttribute("VisualLayerOwner", "proto_115") end)
  pcall(function() f:AddAttribute("VisualLayerKey", key) end)
  make_render(f, key .. "_base", "official://mesh/59273", "official://skin/59273_0",
    Vector3.New(x, -0.45, z), Vector3.New(0.75, 0.45, 0.75), { 210, 52, 48 })
  make_render(f, key .. "_mid", "official://mesh/59273", "official://skin/59273_0",
    Vector3.New(x, 0.90, z), Vector3.New(0.56, 0.35, 0.56), { 242, 244, 248 })
  make_render(f, key .. "_top", "official://mesh/59271", "official://skin/59271_0",
    Vector3.New(x, 1.95, z), Vector3.New(0.52, 0.42, 0.52), { 210, 52, 48 })
  make_render(f, key .. "_bulb", "official://mesh/59274", "official://skin/59274_0",
    Vector3.New(x, 3.15, z), Vector3.New(0.18, 0.18, 0.18), { 255, 226, 128 })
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

local function build_boundary_buoys(proto, spacing)
  local grp = assert(world:CreateUnit("Folder", { Name = "sea_boundaries" }))
  grp:SetParent(proto)
  local idx = 0
  local z = -120
  while z <= 258 do
    idx = idx + 1
    build_geo_buoy(grp, "buoy_east_" .. idx, 297, z)
    z = z + spacing
  end
  local x = 297 - spacing
  while x >= 110 do
    idx = idx + 1
    build_geo_buoy(grp, "buoy_north_" .. idx, x, 259.5)
    x = x - spacing
  end
  return idx
end

local function make_cam(shipX, shipZ, lookX, lookZ, backDist, eyeY, targetY)
  local dx, dz = lookX - shipX, lookZ - shipZ
  local len = math.sqrt(dx * dx + dz * dz)
  local ux, uz = dx / len, dz / len
  local eye = Vector3.New(shipX - ux * backDist, eyeY, shipZ - uz * backDist)
  local target = Vector3.New(shipX + ux * 28, targetY, shipZ + uz * 28)
  return CFrame.LookAt(eye, target)
end

if action == "RESTORE" then
  cleanup_overlay()
  apply_water_preset(false, false)
  return "RESTORED_ALL=true"
end

if action == "PREP_CALIB" then
  cleanup_overlay()
  apply_water_preset(true, false)
  local proto = ensure_proto_root()
  -- 1x1x1 标准方块尺
  make_render(proto, "ruler_1m", "official://mesh/59268", "official://skin/59268_0",
    Vector3.New(276, 0, 10), Vector3.New(1, 1, 1), { 255, 220, 40 })
  -- 候选 A：57704 UGC_路锥（沉底 0.35m，2.2x 放大）
  make_render(proto, "cand_57704", "official://mesh/57704", "official://skin/57704_0",
    Vector3.New(280, -0.35, 10), Vector3.New(2.2, 2.2, 2.2), nil)
  -- 候选 B：基础几何红白航海浮标
  build_geo_buoy(proto, "cand_geo_buoy", 285, 10)
  return "PREP_CALIB=ok"
end

if action == "SNAP_CALIB" then
  local eye = Vector3.New(280.5, 4.2, -3.5)
  local target = Vector3.New(280.5, 1.5, 10)
  local p = world:CaptureScreenshot({
    CFrame = CFrame.LookAt(eye, target),
    FieldOfView = 50,
    Width = 1280,
    Height = 720,
    DirPath = outDir,
  })
  return "calib=" .. tostring(p)
end

if action == "PREP_COMBO" then
  cleanup_overlay()
  apply_water_preset(true, true)
  apply_fog()
  local proto = ensure_proto_root()
  local n = 0
  if variant == "CB" then
    n = build_boundary_buoys(proto, 65)
  elseif variant == "CC" then
    n = build_boundary_buoys(proto, 28)
  end
  return "PREP_COMBO=" .. variant .. "|buoys=" .. tostring(n)
end

if action == "SNAP_COMBO" then
  local CAMS = {
    { id = "cam1_berth", cf = make_cam(181.5, 0, 169.5, 18, 18, 14, 1.5) },
    { id = "cam2_gate_out", cf = make_cam(161.015, 26.485, 120, 130, 18, 15, 1.5) },
    { id = "cam5_east270", cf = make_cam(270, 0, 300, 80, 18, 15, 1.0) },
    { id = "cam5b_edge_depth", cf = make_cam(270, 40, 297, 200, 18, 15, 1.0) },
  }
  local res = {}
  for _, cam in ipairs(CAMS) do
    local p = world:CaptureScreenshot({
      CFrame = cam.cf,
      FieldOfView = 55,
      Width = 1280,
      Height = 720,
      DirPath = outDir,
    })
    res[#res + 1] = cam.id .. "=" .. tostring(p)
  end
  return table.concat(res, "|")
end
