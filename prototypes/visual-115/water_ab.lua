-- 原型 #115：海面降噪与浅滩柔和 A/B 切换与 5 机位截帧脚本（执行完毕自动还原基线）
local variant = "__VARIANT__"
local outDir = "__OUTDIR__"

local world = editor:GetService("World")
local water = assert(world:FindFirstChild("绕岛试航水面"), "missing water")
local su = assert(water:FindFirstChild("水体材质"), "missing 水体材质")
local seaEnv = assert(world:FindFirstChild("sea_environment"), "missing sea_environment")

local SAMPLE_SHOALS = {
  "shoal_island_ag5",
  "shoal_harbor_1",
  "shoal_harbor_2",
  "shoal_harbor_3",
  "shoal_harbor_4",
}

local function rgb(t)
  return Color3.FromRGB(t[1], t[2], t[3])
end

local VARIANTS = {
  A = {
    label = "Water-A (Baseline)",
    colors = {
      { 8, 54, 96 },
      { 24, 134, 158 },
      { 142, 190, 245 },
      { 242, 248, 255 },
    },
    mp = {
      MaterialDepthScale = 0.38,
      MaterialDepthContrast = 0.58,
      MaterialOpacityMax = 0.90,
      MaterialRippleDensity = 1.15,
      MaterialReflectStrength = 0.68,
      MaterialReflectScope = 0.65,
      MaterialWaveLightScale = 1.2,
      MaterialWaveLightDensity = 0.45,
      MaterialWaveLightScope = 0.55,
      MaterialFoamWidth = 1.15,
      MaterialFoamStep = 0.58,
      MaterialFoamStrength = 0.65,
      MaterialFoamSpeed = 2.4,
      MaterialFoamEmis = 0.10,
      MaterialEdgeWeaken = 0.50,
      MaterialEdgeWidth = 0.45,
      MaterialSFoamType = 0.0,
      MaterialSFoamBrightness = 0.0,
      MaterialSFoamContrast = 0.0,
      MaterialSFoamTiling = 1.0,
      MaterialEnableTiling = true,
      MaterialEnableRipples = false,
    },
    shoalIslandColor = { 162, 154, 118 },
    shoalHarborColor = { 150, 144, 112 },
  },
  B = {
    label = "Water-B (Deep Calm -35% Noise + Soft Shoal)",
    colors = {
      { 10, 56, 98 },
      { 26, 118, 142 },
      { 96, 138, 182 },
      { 178, 206, 228 },
    },
    mp = {
      MaterialDepthScale = 0.44,
      MaterialDepthContrast = 0.42,
      MaterialOpacityMax = 0.88,
      MaterialRippleDensity = 0.55,
      MaterialReflectStrength = 0.42,
      MaterialReflectScope = 0.48,
      MaterialWaveLightScale = 0.90,
      MaterialWaveLightDensity = 0.28,
      MaterialWaveLightScope = 0.36,
      MaterialFoamWidth = 0.85,
      MaterialFoamStep = 0.72,
      MaterialFoamStrength = 0.42,
      MaterialFoamSpeed = 2.0,
      MaterialFoamEmis = 0.04,
      MaterialEdgeWeaken = 0.65,
      MaterialEdgeWidth = 0.58,
      MaterialSFoamType = 0.0,
      MaterialSFoamBrightness = 0.0,
      MaterialSFoamContrast = 0.0,
      MaterialSFoamTiling = 1.0,
      MaterialEnableTiling = true,
      MaterialEnableRipples = false,
    },
    shoalIslandColor = { 118, 134, 126 },
    shoalHarborColor = { 110, 126, 120 },
  },
  C = {
    label = "Water-C (Slightly Brighter Low-Contrast Soft)",
    colors = {
      { 18, 76, 122 },
      { 44, 138, 162 },
      { 108, 152, 188 },
      { 184, 212, 232 },
    },
    mp = {
      MaterialDepthScale = 0.50,
      MaterialDepthContrast = 0.35,
      MaterialOpacityMax = 0.85,
      MaterialRippleDensity = 0.38,
      MaterialReflectStrength = 0.32,
      MaterialReflectScope = 0.42,
      MaterialWaveLightScale = 0.75,
      MaterialWaveLightDensity = 0.20,
      MaterialWaveLightScope = 0.30,
      MaterialFoamWidth = 0.72,
      MaterialFoamStep = 0.78,
      MaterialFoamStrength = 0.35,
      MaterialFoamSpeed = 1.8,
      MaterialFoamEmis = 0.03,
      MaterialEdgeWeaken = 0.72,
      MaterialEdgeWidth = 0.65,
      MaterialSFoamType = 0.0,
      MaterialSFoamBrightness = 0.0,
      MaterialSFoamContrast = 0.0,
      MaterialSFoamTiling = 1.0,
      MaterialEnableTiling = true,
      MaterialEnableRipples = false,
    },
    shoalIslandColor = { 108, 132, 134 },
    shoalHarborColor = { 102, 126, 128 },
  },
}

local function apply_variant(key)
  local cfg = assert(VARIANTS[key], "unknown variant " .. tostring(key))
  for i = 1, 4 do
    su:SetProperty("ModelColor" .. i, rgb(cfg.colors[i]))
  end
  local mp = MaterialParam.New()
  for k, v in pairs(cfg.mp) do
    mp[k] = v
  end
  su:SetProperty("MaterialParam", mp)
  for _, name in ipairs(SAMPLE_SHOALS) do
    local u = seaEnv:FindFirstChild(name)
    if u then
      local c = (name == "shoal_island_ag5") and cfg.shoalIslandColor or cfg.shoalHarborColor
      u:SetProperty("ModelColor1", rgb(c))
    end
  end
end

-- 5 个固定真实玩家视角机位（匹配 ship_presentation.lua 跟随距离 24m、抬高 6m 的斜俯视角）
local function make_cam(shipX, shipZ, lookX, lookZ, backDist, eyeY, targetY)
  local dx, dz = lookX - shipX, lookZ - shipZ
  local len = math.sqrt(dx * dx + dz * dz)
  local ux, uz = dx / len, dz / len
  local eye = Vector3.New(shipX - ux * backDist, eyeY, shipZ - uz * backDist)
  local target = Vector3.New(shipX + ux * 28, targetY, shipZ + uz * 28)
  return CFrame.LookAt(eye, target)
end

local CAMS = {
  -- ① 东港泊位 (181.5, 0, 0) 朝西北门 (169.5, 0, 18)
  { id = "cam1_berth", cf = make_cam(181.5, 0, 169.5, 18, 18, 14, 1.5) },
  -- ② 东港西北门外 12m (161.0, 0, 26.5) 望东北岛 (150, 0, 150) 与中央岛 (0, 0, 0) 之间偏向东北岛
  { id = "cam2_gate_out", cf = make_cam(161.015, 26.485, 120, 130, 18, 15, 1.5) },
  -- ③ 距东北岛 60m 南偏东接近航线 (155.33, 0, 90.24) 望东北岛 (150, 0, 150)
  { id = "cam3_approach60", cf = make_cam(155.33, 90.24, 150, 150, 18, 15, 1.5) },
  -- ④ 东北岛 36m 绕岛轨道南检查点 (150, 0, 114) 望东北岛 (150, 0, 150)
  { id = "cam4_orbit36", cf = make_cam(150, 114, 150, 150, 18, 14, 1.5) },
  -- ⑤ 东港以东 X=270 望东北 (看东边界 X=300 与东北方向海天交界)
  { id = "cam5_east270", cf = make_cam(270, 0, 300, 80, 18, 15, 1.0) },
}

if variant == "RESTORE" then
  apply_variant("A")
  return "RESTORED=A"
end

apply_variant(variant)

local results = {}
for _, cam in ipairs(CAMS) do
  local p = world:CaptureScreenshot({
    CFrame = cam.cf,
    FieldOfView = 55,
    Width = 1280,
    Height = 720,
    DirPath = outDir,
  })
  results[#results + 1] = cam.id .. "=" .. tostring(p)
end

return table.concat(results, "|")
