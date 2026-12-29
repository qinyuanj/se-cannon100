-- 原型 #115：远景大气雾与海域边界浮标密度 A/B 脚本（含 1x1x1 方块尺标定，结束一键清空）
local mode = "__MODE__" -- "CALIB" | "E0" | "EA" | "EB" | "EC" | "CLEANUP"
local outDir = "__OUTDIR__"

local world = editor:GetService("World")
local lighting = editor:GetService("Lighting")

local FOG_NAME = "__proto_115_fog__"
local LAYER_NAME = "sea_visual_layer"

local function find_child(parent, name)
  for _, ch in ipairs(parent:GetChildren()) do
    if ch.Name == name then return ch end
  end
  return nil
end

local function cleanup()
  local fog = find_child(lighting, FOG_NAME)
  if fog then fog:Destroy() end
  local layer = find_child(world, LAYER_NAME)
  if layer then
    local proto = find_child(layer, "proto_ab")
    if proto then proto:Destroy() end
    if #layer:GetChildren() == 0 then
      layer:Destroy()
    end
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
  pcall(function() proto:AddAttribute("VisualLayerBatch", "issue_115") end)
  return proto
end

local function make_render(parent, name, meshId, skinId, pos, scale, rgb)
  local u = assert(world:CreateUnit("RenderUnit", { Name = name }))
  u:SetParent(parent)
  u:SetProperty("RenderMeshId", meshId)
  u:SetProperty("SkinId", skinId)
  u:SetPosition(pos)
  u:SetRotation(Quaternion.New(0, 0, 0, 1))
  u:SetScale(scale)
  if rgb then
    u:SetProperty("ModelColor1", Color3.FromRGB(rgb[1], rgb[2], rgb[3]))
  end
  u:SetProperty("ModelAlpha", 1)
  u:SetProperty("ModelVisible", true)
  u:SetProperty("CastShadow", false)
  return u
end

-- 基础几何拼装红白航海浮标（全纯 RenderUnit，无碰撞关阴影，露出水面约 3.5m）
local function build_geo_buoy(parent, key, x, z)
  local f = assert(world:CreateUnit("Folder", { Name = key }))
  f:SetParent(parent)
  pcall(function() f:AddAttribute("VisualLayerOwner", "proto_115") end)
  pcall(function() f:AddAttribute("VisualLayerKey", key) end)
  -- 下部红浮筒（59273 圆柱原生 3x3x3，底中心原点）
  make_render(f, key .. "_base", "official://mesh/59273", "official://skin/59273_0",
    Vector3.New(x, -0.45, z), Vector3.New(0.75, 0.45, 0.75), { 210, 52, 48 })
  -- 中段白腰环
  make_render(f, key .. "_mid", "official://mesh/59273", "official://skin/59273_0",
    Vector3.New(x, 0.90, z), Vector3.New(0.56, 0.35, 0.56), { 242, 244, 248 })
  -- 顶部红锥帽（59271 圆锥原生 3x3x3）
  make_render(f, key .. "_top", "official://mesh/59271", "official://skin/59271_0",
    Vector3.New(x, 1.95, z), Vector3.New(0.52, 0.42, 0.52), { 210, 52, 48 })
  -- 顶灯球（59274 球体原生 3x3x3）
  make_render(f, key .. "_bulb", "official://mesh/59274", "official://skin/59274_0",
    Vector3.New(x, 3.15, z), Vector3.New(0.18, 0.18, 0.18), { 255, 226, 128 })
end

local function apply_fog(enabled)
  local fog = find_child(lighting, FOG_NAME)
  if not enabled then
    if fog then fog:Destroy() end
    return
  end
  if not fog then
    fog = assert(world:CreateUnit("Fog", { Name = FOG_NAME }))
    fog:SetParent(lighting)
  end
  fog:SetProperty("Enabled", true)
  fog:SetProperty("AtmosphericColor", Color.New(165, 202, 232, 255))
  fog:SetProperty("AtmosphericBrightness", 1.0)
  fog:SetProperty("AtmosphericDensity", 4.0)
  fog:SetProperty("AtmosphericStartDistance", 135.0)
  fog:SetProperty("AtmosphericEndDistance", 500.0)
  fog:SetProperty("HeightFogColor", Color.New(165, 202, 232, 255))
  fog:SetProperty("HeightFogDensity", 0.0)
end

local function build_boundary_buoys(proto, spacing)
  local grp = assert(world:CreateUnit("Folder", { Name = "sea_boundaries" }))
  grp:SetParent(proto)
  local idx = 0
  -- 东边界 X = 297（Z 从 -120 到 258）
  local z = -120
  while z <= 258 do
    idx = idx + 1
    build_geo_buoy(grp, "buoy_east_" .. idx, 297, z)
    z = z + spacing
  end
  -- 北边界东段 Z = 259.5（X 从 297 - spacing 到 110）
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

if mode == "CLEANUP" then
  cleanup()
  return "CLEANED=true"
end

if mode == "CALIB" then
  cleanup()
  local proto = ensure_proto_root()
  -- 1x1x1 方块尺 (59268 原生 1x1x1，底中心原点)
  make_render(proto, "ruler_1m", "official://mesh/59268", "official://skin/59268_0",
    Vector3.New(280, 0, 10), Vector3.New(1, 1, 1), { 255, 220, 40 })
  -- 候选 A：57704 UGC_路锥（沉底 0.35m，2.2x 放大）
  make_render(proto, "cand_57704", "official://mesh/57704", "official://skin/57704_0",
    Vector3.New(284, -0.35, 10), Vector3.New(2.2, 2.2, 2.2), nil)
  -- 候选 B：基础几何红白航海浮标
  build_geo_buoy(proto, "cand_geo_buoy", 289, 10)

  local eye = Vector3.New(284.5, 4.5, -4)
  local target = Vector3.New(284.5, 1.5, 10)
  local p = world:CaptureScreenshot({
    CFrame = CFrame.LookAt(eye, target),
    FieldOfView = 50,
    Width = 1280,
    Height = 720,
    DirPath = outDir,
  })
  cleanup()
  return "calib=" .. tostring(p)
end

cleanup()
local proto = ensure_proto_root()
local buoyCount = 0
if mode == "E0" then
  apply_fog(false)
elseif mode == "EA" then
  apply_fog(true)
elseif mode == "EB" then
  apply_fog(true)
  buoyCount = build_boundary_buoys(proto, 65)
elseif mode == "EC" then
  apply_fog(true)
  buoyCount = build_boundary_buoys(proto, 28)
else
  error("unknown mode " .. tostring(mode))
end

local CAMS = {
  -- ① 东港泊位 (181.5, 0, 0) 朝西北门
  { id = "cam1_berth", cf = make_cam(181.5, 0, 169.5, 18, 18, 14, 1.5) },
  -- ② 东港西北门外 12m 望东北岛与远景海天
  { id = "cam2_gate_out", cf = make_cam(161.015, 26.485, 120, 130, 18, 15, 1.5) },
  -- ⑤ 东港以东 X=270 望东北（正视东边界 X=300 与东北角）
  { id = "cam5_east270", cf = make_cam(270, 0, 300, 80, 18, 15, 1.0) },
  -- ⑤-B 东边界纵深视角 (270, 40) 望向 (297, 200) 检验浮标是否成栅栏噪点
  { id = "cam5b_edge_depth", cf = make_cam(270, 40, 297, 200, 18, 15, 1.0) },
}

local results = { "buoys=" .. tostring(buoyCount) }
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
