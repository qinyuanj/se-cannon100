-- 原型 #117 编辑态静态 A/B 脚本（全部写入限定于 World/sea_visual_layer/proto_ab 与可还原属性）
-- 严格遵守 #114 契约：严禁删除任何原图/M3节点，严禁修改 8 棵树冠 / 5 块岩石 / 40 段树干，绝不保存地图。
local action = "__ACTION__" -- INVENTORY | PREP_CALIB | SNAP_CALIB | PREP_CHEST | SNAP_CHEST | CHECK_SHOTS | PREP_BOTTLE | SNAP_BOTTLE | RESTORE
local variant = "__VARIANT__" -- BEAM_0 | BEAM_A | BEAM_B | BEAM_C | RING_A | RING_B | RING_C
local clutter = "__CLUTTER__" -- NONE | LIGHT | FULL
local beamMode = "__BEAM_MODE__" -- mesh_54441 | mesh_54531 | cyl_alpha | combo_cyl_fx
local ringMode = "__RING_MODE__" -- mesh_59269 | mesh_54654 | mesh_54296 | fx_3556 | fx_2246
local crownTopYParam = tonumber("__CROWN_TOP_Y__") or 9.0
local outDir = "__OUTDIR__"

local world = editor:GetService("World")
local cameraService = editor:GetService("CameraService")
local water = assert(world:FindFirstChild("绕岛试航水面"), "missing 绕岛试航水面")
local su = assert(water:FindFirstChild("水体材质"), "missing 水体材质")
local seaEnv = assert(world:FindFirstChild("sea_environment"), "missing sea_environment")
local island2 = assert(world:FindFirstChild("海岛2"), "missing 海岛2")
local ag5 = assert(island2:FindFirstChild("AG5"), "missing 海岛2/AG5")

local function focus_viewport(unit)
  if cameraService and unit then
    pcall(function() cameraService:FocusToUnit(unit) end)
  end
end

local LAYER_NAME = "sea_visual_layer"
local PROTO_NAME = "proto_ab"
local OWNER_TAG = "proto_117"
local NE_CHEST_POS = { x = 150, y = 1.2, z = 150 }
-- SE 1.0.43 编辑态对距原点 >185m 的 WorldUnit 做视距裁剪；中央宝箱岛 (0,0,0) 为海岛2 的 100% 同构克隆体，
-- 用于编辑态高清静态 A/B 拍摄（等距复现机位②/③/④与 18m 近景），同时全部契约校验与试玩态动态验证仍在真实海岛2 (150,0,150) 执行。
local islandRender = assert(world:FindFirstChild("中央宝箱岛"), "missing 中央宝箱岛")
local ag5Render = assert(islandRender:FindFirstChild("AG5"), "missing 中央宝箱岛/AG5")
local CHEST_POS = { x = 0, y = 1.2, z = 0 }
local BOTTLE_POS = { x = 175, y = 0.0, z = 75 }

-- 8 棵树冠硬黑名单（严禁隐藏、修改或删除）
local CROWN_NAMES = {
  ["01_棕榈树33"] = true,
  ["05_棕榈树34_1"] = true,
  ["10_棕榈树34"] = true,
  ["05_棕榈树3205"] = true,
  ["10_椰子树77"] = true,
  ["12_棕榈树3204"] = true,
  ["06_椰子树76"] = true,
  ["09_椰子树78"] = true,
}

-- 轻度清理精确清单（经 INVENTORY 实测：正南贴箱 2.76m 尖草 + 东西南杂色玫瑰/三叶草 + 西南高草，共 4 株）
local LIGHT_CLUTTER_NAMES = {
  ["08_尖草丛142"] = true,
  ["08_玫瑰花丛1"] = true,
  ["11_三叶草0"] = true,
  ["03_高草丛643"] = true,
}

local function find_child(parent, name)
  for _, ch in ipairs(parent:GetChildren()) do
    if ch.Name == name then return ch end
  end
  return nil
end

local function rgb(t)
  return Color3.FromRGB(t[1], t[2], t[3])
end

local function quat_euler(rxDeg, ryDeg, rzDeg)
  if Quaternion and Quaternion.FromEuler then
    return Quaternion.FromEuler(math.rad(rxDeg), math.rad(ryDeg), math.rad(rzDeg))
  end
  local cx, sx = math.cos(math.rad(rxDeg) * 0.5), math.sin(math.rad(rxDeg) * 0.5)
  local cy, sy = math.cos(math.rad(ryDeg) * 0.5), math.sin(math.rad(ryDeg) * 0.5)
  local cz, sz = math.cos(math.rad(rzDeg) * 0.5), math.sin(math.rad(rzDeg) * 0.5)
  return Quaternion.New(
    sx * cy * cz + cx * sy * sz,
    cx * sy * cz - sx * cy * sz,
    cx * cy * sz + sx * sy * cz,
    cx * cy * cz - sx * sy * sz
  )
end

-- #115 定案 Water-B 与原图 Water-A 切换（遍历 sea_environment 下全部 21 块浅滩）
local function apply_water_preset(useWaterB)
  local colors = useWaterB and {
    { 10, 56, 98 }, { 26, 118, 142 }, { 96, 138, 182 }, { 178, 206, 228 },
  } or {
    { 8, 54, 96 }, { 24, 134, 158 }, { 142, 190, 245 }, { 242, 248, 255 },
  }
  for i = 1, 4 do
    su:SetProperty("ModelColor" .. i, rgb(colors[i]))
  end
  local mp = MaterialParam.New()
  local src = useWaterB and {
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

  for _, child in ipairs(seaEnv:GetChildren()) do
    local n = child.Name
    if n:match("^shoal_island_") then
      local c = useWaterB and { 118, 134, 126 } or { 162, 154, 118 }
      child:SetProperty("ModelColor1", rgb(c))
    elseif n:match("^shoal_harbor") then
      local c = useWaterB and { 110, 126, 120 } or { 150, 144, 112 }
      child:SetProperty("ModelColor1", rgb(c))
    end
  end
end

local function cleanup_proto_overlay()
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
    pcall(function() layer:AddAttribute("VisualLayerOwner", "sea_visual_layer") end)
  end
  local proto = find_child(layer, PROTO_NAME)
  if proto then proto:Destroy() end
  proto = assert(world:CreateUnit("Folder", { Name = PROTO_NAME }))
  proto:SetParent(layer)
  pcall(function() proto:AddAttribute("VisualLayerOwner", OWNER_TAG) end)
  return proto
end

local function make_render(parent, name, meshId, skinId, pos, scale, col, alpha, rot)
  local u = assert(world:CreateUnit("RenderUnit", { Name = name }), "create RenderUnit failed: " .. name)
  u:SetParent(parent)
  u:SetProperty("RenderMeshId", meshId)
  if skinId then u:SetProperty("SkinId", skinId) end
  u:SetPosition(pos)
  u:SetRotation(rot or Quaternion.New(0, 0, 0, 1))
  u:SetScale(scale)
  if col then u:SetProperty("ModelColor1", rgb(col)) end
  u:SetProperty("ModelAlpha", alpha or 1)
  u:SetProperty("ModelVisible", true)
  u:SetProperty("CastShadow", false)
  pcall(function() u:AddAttribute("VisualLayerOwner", OWNER_TAG) end)
  return u
end

local function attach_translucent_skin(unit, skinId, col, alpha, emissiveIntensity)
  local skin = assert(world:CreateUnit("SkinUnit", { Name = unit.Name .. "_skin" }))
  skin:SetParent(unit)
  skin:SetProperty("SkinId", skinId)
  if col then skin:SetProperty("ModelColor1", rgb(col)) end
  local mp = MaterialParam.New()
  mp.MaterialTransparentMode = 2
  mp.MaterialCullMode = 0
  mp.MaterialAlpha = alpha
  if emissiveIntensity then
    mp.MaterialEmissiveIntensity1 = emissiveIntensity
    if col then mp.MaterialEmissiveColor = rgb(col) end
  end
  skin:SetProperty("MaterialParam", mp)
  return skin
end

local function make_effect(parent, name, effectId, pos, scale, colorRGBA, strength, blend)
  local fx = assert(world:CreateUnit("EffectUnit", {
    Name = name,
    EffectId = effectId,
    Position = pos,
    Scale = scale,
  }), "create EffectUnit failed: " .. name)
  fx:SetParent(parent)
  pcall(function() fx:SetProperty("EffectId", effectId) end)
  pcall(function() fx:SetProperty("Position", pos) end)
  pcall(function() fx:SetProperty("Scale", scale) end)
  pcall(function() fx:SetProperty("Duration", 0) end)
  pcall(function() fx:SetProperty("ForceLoop", true) end)
  if colorRGBA then
    pcall(function()
      fx:SetProperty("EnableColor", true)
      fx:SetProperty("DiffuseColor", Color.New(colorRGBA[1], colorRGBA[2], colorRGBA[3], colorRGBA[4] or 255))
      if strength then fx:SetProperty("ColorStrength", strength) end
      if blend then fx:SetProperty("BlendFactor", blend) end
    end)
  end
  pcall(function() fx:AddAttribute("VisualLayerOwner", OWNER_TAG) end)
  return fx
end

-- 分类枚举指定宝箱岛（海岛2 或同构中央宝箱岛）全部 WorldUnit（岩石/树干/树冠/无碰撞花草）
local function classify_island(targetRoot, originPos)
  targetRoot = targetRoot or island2
  originPos = originPos or NE_CHEST_POS
  local rocks, stems, crowns, flowers = {}, {}, {}, {}
  local function walk(node, path)
    if node:GetUnitType() == "WorldUnit" then
      local name = node.Name
      local stem, seg = name:match("^(.+)_树干_([1-5])$")
      local isRock = name:find("_绿地岩石", 1, true) or name:find("_海岛石头", 1, true)
      local pos = node:GetPosition()
      local entry = {
        unit = node,
        name = name,
        path = path,
        parentName = node.Parent and node.Parent.Name or "",
        x = pos.x, y = pos.y, z = pos.z,
        dx = pos.x - originPos.x,
        dz = pos.z - originPos.z,
        dist = math.sqrt((pos.x - originPos.x)^2 + (pos.z - originPos.z)^2),
        visible = node:GetProperty("ModelVisible"),
        castShadow = node:GetProperty("CastShadow"),
        isStatic = node:GetProperty("IsStaticOptimization"),
      }
      if isRock then
        rocks[#rocks + 1] = entry
      elseif stem then
        entry.stem = stem
        entry.segment = tonumber(seg)
        stems[#stems + 1] = entry
      elseif CROWN_NAMES[name] then
        local sz = node:GetProperty("Size")
        local sc = node:GetScale()
        entry.sizeY = sz and sz.y or 0
        entry.scaleY = sc and sc.y or 1
        crowns[#crowns + 1] = entry
      else
        assert(node:GetProperty("PhysicsActive") == false and node:GetProperty("CanCollide") == false,
          "unexpected collidable decor: " .. path)
        flowers[#flowers + 1] = entry
      end
    end
    for _, ch in ipairs(node:GetChildren()) do
      walk(ch, path .. "/" .. ch.Name)
    end
  end
  for _, ch in ipairs(targetRoot:GetChildren()) do
    walk(ch, targetRoot.Name .. "/" .. ch.Name)
  end
  table.sort(flowers, function(a, b) return a.path < b.path end)
  table.sort(crowns, function(a, b) return a.path < b.path end)
  return { rocks = rocks, stems = stems, crowns = crowns, flowers = flowers }
end

local function classify_island2()
  return classify_island(island2, NE_CHEST_POS)
end

-- 纯隐藏岛心南侧碎花草（同步作用于渲染同构岛与真实海岛2，绝不删除节点、绝不触碰 8 树冠/5 岩石/40 树干）
local function apply_clutter_to_island(targetRoot, targetAg5, originPos, mode)
  local cls = classify_island(targetRoot, originPos)
  assert(#cls.rocks == 5 and #cls.stems == 40 and #cls.crowns == 8,
    string.format("%s invariant broken rocks=%d stems=%d crowns=%d", targetRoot.Name, #cls.rocks, #cls.stems, #cls.crowns))
  for _, c in ipairs(cls.crowns) do
    assert(c.unit:GetProperty("ModelVisible") == true, "crown must stay visible: " .. c.name)
  end
  local hiddenNames = {}
  for _, f in ipairs(cls.flowers) do
    local shouldHide = false
    if mode == "LIGHT" then
      if LIGHT_CLUTTER_NAMES[f.name] then
        shouldHide = true
      end
    elseif mode == "FULL" then
      if f.dz <= 0.5 then
        shouldHide = true
      end
    end
    if shouldHide then
      f.unit:SetProperty("ModelVisible", false)
      f.unit:SetProperty("CastShadow", false)
      hiddenNames[#hiddenNames + 1] = f.name
    else
      f.unit:SetProperty("ModelVisible", true)
      f.unit:SetProperty("CastShadow", true)
    end
  end
  assert(#targetAg5:GetDescendants() == 84, targetRoot.Name .. " AG5 descendant count changed: " .. tostring(#targetAg5:GetDescendants()))
  return #hiddenNames, #cls.flowers, hiddenNames
end

local function apply_clutter_mode(mode)
  local h1, t1, list1 = apply_clutter_to_island(island2, ag5, NE_CHEST_POS, mode)
  local h2, t2 = apply_clutter_to_island(islandRender, ag5Render, CHEST_POS, mode)
  assert(h1 == h2 and t1 == t2, "island2 vs render-island clutter mismatch")
  return h1, t1, list1
end

-- 高度标尺：1x1x1 标准方块尺 + 每 5m 一格红白高程标块（便于肉眼精确读出树冠与光柱高度）
local function build_height_ruler(proto, x, z, maxY)
  local grp = assert(world:CreateUnit("Folder", { Name = "ruler_stack" }))
  grp:SetParent(proto)
  -- 标准 1x1x1m 黄色基准方块（底面贴水面 Y=0，中心 Y=0.5）
  make_render(grp, "ruler_1m_cube", "official://mesh/59268", "official://skin/59268_0",
    Vector3.New(x, 0.5, z), Vector3.New(1, 1, 1), { 255, 220, 40 }, 1)
  -- 竖直刻度块：每 5m 一块 1x1x1m（5m红 / 10m白 / 15m红 / 20m白 / 25m红），底边即该整米刻度
  local y = 5
  local idx = 1
  while y <= maxY do
    local col = (idx % 2 == 1) and { 235, 65, 55 } or { 245, 248, 255 }
    make_render(grp, "ruler_mark_" .. tostring(y) .. "m", "official://mesh/59268", "official://skin/59268_0",
      Vector3.New(x, y + 0.5, z), Vector3.New(0.9, 1.0, 0.9), col, 1)
    y = y + 5
    idx = idx + 1
  end
end

-- 宝箱垂直光柱构建（主用实测柔和羽化光柱 54531，原生 3.00x10.38x3.00m，三档高度与透明度精确可控）
local function build_chest_showcase(proto, v, mode, crownTopY)
  local grp = assert(world:CreateUnit("Folder", { Name = "chest_showcase" }))
  grp:SetParent(proto)
  -- 临时展示宝箱（严格与 reward_presenter.lua 一致：不覆写 _0 皮肤，保留原装黄金藏宝宝箱材质）
  make_render(grp, "proto_chest_proxy", "official://mesh/56715", nil,
    Vector3.New(CHEST_POS.x, CHEST_POS.y + 0.15, CHEST_POS.z), Vector3.New(1, 1, 1), nil, 1)

  if v == "BEAM_0" or v == "" then
    return { variant = "BEAM_0", topY = CHEST_POS.y + 1.0, aboveCrown = 0 }
  end

  local spec
  if v == "BEAM_A" then
    -- 方案 A：高出树冠 4~6 m（网格顶 17.0m，因 54531 顶部柔和羽化衰减，肉眼可见顶约 15.5~16.2m，严格压在 17.5m 中央地标之下），柔美 0.25~0.35 观感
    spec = {
      topY = crownTopY + 5.89,
      widthScale = 0.56, innerScale = 0.32,
      alpha = 0.58, innerAlpha = 0.28,
      col = { 255, 224, 132 }, emissive = 1.1,
      doubleLayer = true,
    }
  elseif v == "BEAM_B" then
    -- 方案 B：高出树冠 10~12 m（取 +11.0 m -> 顶高 ~22.11 m），中等可见度（0.45~0.55）
    spec = {
      topY = crownTopY + 11.0,
      widthScale = 0.72, innerScale = 0.38,
      alpha = 0.50, innerAlpha = 0.42,
      col = { 255, 214, 96 }, emissive = 1.6,
      doubleLayer = true,
    }
  else
    -- 方案 C：18 m 以上高亮光柱（顶高 ~26.0 m，高出树冠 +14.9 m），强高亮
    spec = {
      topY = math.max(26.0, crownTopY + 14.9),
      widthScale = 1.05, innerScale = 0.58,
      alpha = 0.85, innerAlpha = 0.80,
      col = { 255, 236, 152 }, emissive = 2.6,
      doubleLayer = true,
    }
  end

  local baseY = CHEST_POS.y + 0.15
  local height = math.max(2.0, spec.topY - baseY)
  local centerY = baseY + height * 0.5
  -- 经 Calib 实测：54531（淡黄色竖向光柱）Scale=(1,1,1) 原生 Size = 3.00 x 10.38 x 3.00 m
  local BEAM_NATIVE_H = 10.38
  local CYL_NATIVE_H = 3.0
  local CYL_NATIVE_R = 1.5

  if mode == "cyl_alpha" then
    local core = make_render(grp, "chest_beam_core", "official://mesh/59273", "official://skin/59273_0",
      Vector3.New(CHEST_POS.x, centerY, CHEST_POS.z),
      Vector3.New((spec.widthScale * 0.5) / CYL_NATIVE_R, height / CYL_NATIVE_H, (spec.widthScale * 0.5) / CYL_NATIVE_R),
      spec.col, spec.alpha)
    attach_translucent_skin(core, "official://skin/59273_0", spec.col, spec.alpha, spec.emissive)
  else
    -- 主方案 mesh_54531：柔和羽化垂直光柱（实测局部枢轴在底端 Y=0，直接落于宝箱 baseY，顶端严格为 baseY + height）
    make_render(grp, "chest_beam_outer", "official://mesh/54531", nil,
      Vector3.New(CHEST_POS.x, baseY, CHEST_POS.z),
      Vector3.New(spec.widthScale, height / BEAM_NATIVE_H, spec.widthScale),
      spec.col, spec.alpha)
    if spec.doubleLayer then
      make_render(grp, "chest_beam_core", "official://mesh/54531", nil,
        Vector3.New(CHEST_POS.x, baseY, CHEST_POS.z),
        Vector3.New(spec.innerScale, (height * 0.96) / BEAM_NATIVE_H, spec.innerScale),
        { 255, 244, 196 }, spec.innerAlpha)
    end
  end

  return { variant = v, topY = spec.topY, aboveCrown = spec.topY - crownTopY, height = height }
end

-- 漂流瓶贴水水圈与微光构建（Y = 0.20 处于 0.15~0.25 贴水区间）
local function build_bottle_showcase(proto, v, mode, bx, bz)
  bx = bx or BOTTLE_POS.x
  bz = bz or BOTTLE_POS.z
  local grp = assert(world:CreateUnit("Folder", { Name = "bottle_showcase" }))
  grp:SetParent(proto)
  -- 漂流瓶本体（与 client/host/reward_presenter.lua 精确一致：y=0.15, scale=0.12，保留原生皮肤）
  make_render(grp, "proto_bottle_proxy", "official://mesh/55502", nil,
    Vector3.New(bx, 0.15, bz), Vector3.New(0.12, 0.12, 0.12), nil, 1)

  if v == "RING_A" then
    return { variant = "RING_A", diameter = 0 }
  end

  local ringY = 0.20
  -- 59269 ugc_圆环原生直径约 3.0m（由 CALIB 精确校准），压扁贴水
  local TORUS_NATIVE_D = 3.0
  local flatRot = quat_euler(0, 0, 0)

  if v == "RING_B" then
    -- 方案 B：直径 1.5~2.0 m（取 1.8 m）柔和单环水波，贴水 Y=0.20，冷暖柔和青白微光（与亮蓝炮弹水花区分）
    local targetD = 1.8
    local sc = targetD / TORUS_NATIVE_D
    if mode == "fx_3556" then
      make_effect(grp, "bottle_ring_fx", "official://effect/3556",
        Vector3.New(bx, ringY, bz), Vector3.New(0.55, 0.55, 0.55))
    elseif mode == "fx_2246" then
      make_effect(grp, "bottle_ring_fx", "official://effect/2246",
        Vector3.New(bx, ringY, bz), Vector3.New(0.45, 0.45, 0.45))
    elseif mode == "mesh_54654" or mode == "mesh_54296" then
      local mid = (mode == "mesh_54654") and "official://mesh/54654" or "official://mesh/54296"
      local sid = (mode == "mesh_54654") and "official://skin/54654_0" or "official://skin/54296_0"
      local u = make_render(grp, "bottle_ring_b", mid, sid,
        Vector3.New(bx, ringY, bz), Vector3.New(sc, 0.12, sc), { 205, 245, 238 }, 0.45, flatRot)
      attach_translucent_skin(u, sid, { 205, 245, 238 }, 0.45, 1.1)
    else
      local u = make_render(grp, "bottle_ring_b", "official://mesh/59269", "official://skin/59269_0",
        Vector3.New(bx, ringY, bz), Vector3.New(sc, 0.08, sc), { 212, 246, 236 }, 0.46, flatRot)
      attach_translucent_skin(u, "official://skin/59269_0", { 212, 246, 236 }, 0.46, 1.2)
    end
    return { variant = "RING_B", diameter = targetD, y = ringY }
  else
    -- 方案 C：直径 3.0~4.0 m（取 3.5 m）亮环加星芒，贴水 Y=0.20
    local targetD = 3.5
    local sc = targetD / TORUS_NATIVE_D
    local outer = make_render(grp, "bottle_ring_c_outer", "official://mesh/59269", "official://skin/59269_0",
      Vector3.New(bx, ringY, bz), Vector3.New(sc, 0.12, sc), { 255, 236, 152 }, 0.78, flatRot)
    attach_translucent_skin(outer, "official://skin/59269_0", { 255, 236, 152 }, 0.78, 2.2)

    local inner = make_render(grp, "bottle_ring_c_inner", "official://mesh/59269", "official://skin/59269_0",
      Vector3.New(bx, ringY + 0.03, bz), Vector3.New(sc * 0.56, 0.10, sc * 0.56), { 220, 252, 255 }, 0.65, flatRot)
    attach_translucent_skin(inner, "official://skin/59269_0", { 220, 252, 255 }, 0.65, 2.0)

    -- 十字星芒（两根水平正交细光条 + 顶部微星核，保证编辑态/试玩态零偏差可见）
    local starA = make_render(grp, "bottle_star_a", "official://mesh/59268", "official://skin/59268_0",
      Vector3.New(bx, ringY + 0.35, bz), Vector3.New(2.2, 0.08, 0.14), { 255, 246, 195 }, 0.85, flatRot)
    attach_translucent_skin(starA, "official://skin/59268_0", { 255, 246, 195 }, 0.85, 2.6)
    local starB = make_render(grp, "bottle_star_b", "official://mesh/59268", "official://skin/59268_0",
      Vector3.New(bx, ringY + 0.35, bz), Vector3.New(0.14, 0.08, 2.2), { 255, 246, 195 }, 0.85, flatRot)
    attach_translucent_skin(starB, "official://skin/59268_0", { 255, 246, 195 }, 0.85, 2.6)
    local starV = make_render(grp, "bottle_star_v", "official://mesh/59268", "official://skin/59268_0",
      Vector3.New(bx, ringY + 0.55, bz), Vector3.New(0.12, 1.35, 0.12), { 255, 246, 195 }, 0.82, flatRot)
    attach_translucent_skin(starV, "official://skin/59268_0", { 255, 246, 195 }, 0.82, 2.6)

    if mode == "fx_2246" then
      make_effect(grp, "bottle_ring_c_fx", "official://effect/2246",
        Vector3.New(bx, ringY, bz), Vector3.New(0.95, 0.95, 0.95))
    end
    return { variant = "RING_C", diameter = targetD, y = ringY }
  end
end

-- 与 #115 同款固定玩家视角机位
local function make_player_cam(shipX, shipZ, lookX, lookZ, backDist, eyeY, targetY)
  local dx, dz = lookX - shipX, lookZ - shipZ
  local len = math.sqrt(dx * dx + dz * dz)
  local ux, uz = dx / len, dz / len
  local eye = Vector3.New(shipX - ux * backDist, eyeY, shipZ - uz * backDist)
  local target = Vector3.New(lookX, targetY, lookZ)
  return CFrame.LookAt(eye, target)
end

-- 东北岛 shots[1..3] 射界回归（严格对齐 tools/e2e/m3_scene.lua 算法与常量）
local function check_island2_shots()
  local debugSvc = editor:GetService("DebugService")
  local cls = classify_island2()
  assert(#cls.rocks == 5 and #cls.stems == 40 and #cls.crowns == 8, "island2 base counts broken")
  assert(#ag5:GetDescendants() == 84, "AG5 descendants ~= 84")
  local boxes, stems, trees = {}, {}, {}
  local function build_box(unit, isStem, stemName)
    for _, key in ipairs({ "PhysicsActive", "CanCollide", "CanQuery" }) do
      assert(unit:GetProperty(key) == true, unit.Name .. " " .. key)
    end
    local extent = debugSvc:GetUnitCollisionExtent(unit)
    local rot = unit:GetRotation()
    local right = rot * Vector3.New(1, 0, 0)
    local up = rot * Vector3.New(0, 1, 0)
    local forward = rot * Vector3.New(0, 0, 1)
    local function half(axis)
      return (math.abs(right[axis]) * extent[1] + math.abs(up[axis]) * extent[2]
        + math.abs(forward[axis]) * extent[3]) / 2
    end
    local origin = unit:GetPosition()
    local box = {
      name = unit.Name, x = origin.x, y = origin.y, z = origin.z,
      halfX = half("x"), halfZ = half("z"),
    }
    if isStem then
      assert(unit:GetProperty("ModelVisible") == false, unit.Name .. " stem visible")
      local size = unit:GetProperty("Size")
      local center = origin + up * (size.y / 2)
      box.x, box.y, box.z = center.x, center.y, center.z
      box.base, box.axis, box.length, box.radius = origin, up, size.y, size.x / 2
      box.stem = stemName
    end
    return box
  end
  for _, r in ipairs(cls.rocks) do boxes[#boxes + 1] = build_box(r.unit, false) end
  for _, s in ipairs(cls.stems) do
    local b = build_box(s.unit, true, s.stem)
    boxes[#boxes + 1] = b
    stems[#stems + 1] = b
    trees[s.stem] = trees[s.stem] or {}
    trees[s.stem][s.segment] = b
  end
  local treeOffsets = {
    { x = 147, z = 156 }, { x = 153, z = 156 }, { x = 144, z = 153 }, { x = 156, z = 153 },
    { x = 144, z = 147 }, { x = 156, z = 147 }, { x = 147, z = 144 }, { x = 153, z = 144 },
  }
  local positions = {}
  for name, segs in pairs(trees) do
    local o = segs[1].base
    for idx, t in ipairs(treeOffsets) do
      if math.sqrt((o.x - t.x)^2 + (o.z - t.z)^2) < 0.01 then positions[idx] = name end
    end
  end
  assert(positions[7], "missing tree 7")

  local MUZZLE_Y = 0.32
  local REACH = 4.5311052313138
  local SHOT_RADIUS = 0.1
  local shots = {
    { x = 135, y = 0, z = 135 },
    { x = 165, y = 0, z = 135 },
    { x = 140, y = 0, z = 130 },
  }
  local rows = {}
  for i, shot in ipairs(shots) do
    local nearest, blocker = math.huge, nil
    for step = 0, 200 do
      local t = step / 200
      local arcH = 16.0 * t * (1 - t)
      local x = shot.x + t * (NE_CHEST_POS.x - shot.x)
      local h = (shot.y + MUZZLE_Y) + t * (NE_CHEST_POS.y - (shot.y + MUZZLE_Y)) + arcH
      local z = shot.z + t * (NE_CHEST_POS.z - shot.z)
      for _, st in ipairs(stems) do
        local a, b = st.base, st.axis
        local dx, dy, dz = x - a.x, h - a.y, z - a.z
        local k = math.max(0, math.min(st.length, dx * b.x + dy * b.y + dz * b.z))
        local gap = math.sqrt((dx - k * b.x)^2 + (dy - k * b.y)^2 + (dz - k * b.z)^2) - st.radius - SHOT_RADIUS
        if gap < nearest then nearest, blocker = gap, st.name end
      end
    end
    local free = math.huge
    for _, box in ipairs(boxes) do
      local dx = math.max(0, math.abs(shot.x - box.x) - box.halfX)
      local dz = math.max(0, math.abs(shot.z - box.z) - box.halfZ)
      free = math.min(free, math.sqrt(dx * dx + dz * dz) - REACH)
    end
    assert(free > 0, "shot" .. i .. " free <= 0")
    if i == 3 then
      assert(nearest < 0 and blocker:find(positions[7], 1, true), "shot3 expected blocked by tree7")
    else
      assert(nearest > 0, "shot" .. i .. " expected clear")
    end
    rows[#rows + 1] = string.format("shot%d|free=%.3f|gap=%.3f|blocker=%s", i, free, nearest, tostring(blocker))
  end

  -- 顺检 proto_ab 全部节点无碰撞且不撞命名黑名单
  local protoCount = 0
  local layer = find_child(world, LAYER_NAME)
  if layer then
    for _, u in ipairs(layer:GetDescendants()) do
      local n = u.Name
      assert(not n:find("_树干_", 1, true) and not n:find("_绿地岩石", 1, true)
        and not n:find("_海岛石头", 1, true) and not n:find("出生点", 1, true),
        "forbidden name in visual layer: " .. n)
      if u:GetUnitType() == "WorldUnit" then
        assert(u:GetProperty("PhysicsActive") == false and u:GetProperty("CanCollide") == false
          and u:GetProperty("CanQuery") == false, "collidable node in visual layer: " .. n)
      end
      protoCount = protoCount + 1
    end
  end
  rows[#rows + 1] = string.format("counts|rocks=%d|stems=%d|crowns=%d|flowers=%d|ag5_desc=%d|proto_nodes=%d|tree7=%s",
    #cls.rocks, #cls.stems, #cls.crowns, #cls.flowers, #ag5:GetDescendants(), protoCount, positions[7])
  return table.concat(rows, ";")
end

-- ==================== ACTION DISPATCH ====================
if action == "INVENTORY" then
  local cls = classify_island2()
  local lines = {}
  local maxCrownTop = 0
  for _, c in ipairs(cls.crowns) do
    local estTop = c.y + math.max(c.sizeY, 0)
    if estTop > maxCrownTop then maxCrownTop = estTop end
    lines[#lines + 1] = string.format("CROWN|%s|pos=%.2f,%.2f,%.2f|sizeY=%.2f|scaleY=%.2f|vis=%s",
      c.name, c.x, c.y, c.z, c.sizeY, c.scaleY, tostring(c.visible))
  end
  for _, f in ipairs(cls.flowers) do
    lines[#lines + 1] = string.format("FLOWER|%s|parent=%s|pos=%.2f,%.2f,%.2f|dx=%.2f|dz=%.2f|dist=%.2f|vis=%s|cast=%s|static=%s",
      f.name, f.parentName, f.x, f.y, f.z, f.dx, f.dz, f.dist,
      tostring(f.visible), tostring(f.castShadow), tostring(f.isStatic))
  end
  local mp = su:GetProperty("MaterialParam")
  lines[#lines + 1] = string.format(
    "SUMMARY|roots=%d|sea_env=%d|island2_desc=%d|ag5_desc=%d|rocks=%d|stems=%d|crowns=%d|flowers=%d|estCrownTop=%.2f|ripple=%.2f|reflect=%.2f",
    #world:GetChildren(), #seaEnv:GetChildren(), #island2:GetDescendants(), #ag5:GetDescendants(),
    #cls.rocks, #cls.stems, #cls.crowns, #cls.flowers, maxCrownTop,
    mp and mp.MaterialRippleDensity or -1, mp and mp.MaterialReflectStrength or -1)
  return table.concat(lines, "\n")
end

if action == "PREP_CALIB" then
  cleanup_proto_overlay()
  apply_water_preset(true)
  apply_clutter_mode("NONE")
  focus_viewport(islandRender)
  local proto = ensure_proto_root()

  -- 1) 同构宝箱岛西侧紧贴树冠的 1x1x1m 高度标尺（0m..25m，直接目视读出真实 11.11m 树冠顶高！）
  build_height_ruler(proto, CHEST_POS.x - 8.5, CHEST_POS.z, 25)
  make_render(proto, "calib_island_chest", "official://mesh/56715", nil,
    Vector3.New(CHEST_POS.x, CHEST_POS.y + 0.15, CHEST_POS.z), Vector3.New(1, 1, 1), nil, 1)

  -- 2) 光柱资产标定台（在开阔海面 z=112 一排，含 1x1x1 方块尺）
  make_render(proto, "calib_beam_ruler", "official://mesh/59268", "official://skin/59268_0",
    Vector3.New(166, 0.5, 112), Vector3.New(1, 1, 1), { 255, 220, 40 }, 1)
  local b54441 = make_render(proto, "calib_54441", "official://mesh/54441", nil,
    Vector3.New(170, 6.0, 112), Vector3.New(1, 1, 1), nil, 0.65)
  local b54531 = make_render(proto, "calib_54531", "official://mesh/54531", nil,
    Vector3.New(174, 5.2, 112), Vector3.New(0.7, 1, 0.7), nil, 0.55)
  local bCyl = make_render(proto, "calib_cyl_alpha", "official://mesh/59273", "official://skin/59273_0",
    Vector3.New(178, 3.0, 112), Vector3.New(0.25, 2.0, 0.25), { 255, 214, 96 }, 0.48)
  attach_translucent_skin(bCyl, "official://skin/59273_0", { 255, 214, 96 }, 0.48, 1.5)
  make_effect(proto, "calib_fx158", "official://effect/158",
    Vector3.New(182, 1.5, 112), Vector3.New(1.2, 1.2, 1.2))
  make_effect(proto, "calib_fx3962", "official://effect/3962",
    Vector3.New(186, 1.0, 112), Vector3.New(1.0, 1.0, 1.0))

  -- 3) 漂流瓶与水圈资产标定台（在 z=88 开阔海面一排，含 1x1x1 方块尺）
  make_render(proto, "calib_ring_ruler", "official://mesh/59268", "official://skin/59268_0",
    Vector3.New(168, 0.5, 88), Vector3.New(1, 1, 1), { 255, 220, 40 }, 1)
  make_render(proto, "calib_bottle_base", "official://mesh/55502", nil,
    Vector3.New(171, 0.15, 88), Vector3.New(0.12, 0.12, 0.12), nil, 1)
  local r59269 = make_render(proto, "calib_59269", "official://mesh/59269", "official://skin/59269_0",
    Vector3.New(174.5, 0.20, 88), Vector3.New(0.60, 0.08, 0.60), { 212, 246, 236 }, 0.46)
  attach_translucent_skin(r59269, "official://skin/59269_0", { 212, 246, 236 }, 0.46, 1.2)
  local r54654 = make_render(proto, "calib_54654_1m8", "official://mesh/54654", nil,
    Vector3.New(178.0, 0.20, 88), Vector3.New(0.09, 0.09, 0.09), nil, 0.65)
  local r54296 = make_render(proto, "calib_54296_2m", "official://mesh/54296", nil,
    Vector3.New(181.5, 0.20, 88), Vector3.New(0.08, 0.08, 0.08), nil, 0.65)
  make_effect(proto, "calib_fx3556", "official://effect/3556",
    Vector3.New(185.5, 0.20, 88), Vector3.New(0.55, 0.55, 0.55))
  make_effect(proto, "calib_fx2246", "official://effect/2246",
    Vector3.New(189.5, 0.20, 88), Vector3.New(0.45, 0.45, 0.45))

  local function sz_str(u)
    local ok, s = pcall(function() return u:GetProperty("Size") end)
    if ok and s then return string.format("%.2fx%.2fx%.2f", s.x, s.y, s.z) end
    return "nil"
  end
  return string.format("PREP_CALIB=ok|54441=%s|54531=%s|cyl=%s|59269=%s|54654=%s|54296=%s",
    sz_str(b54441), sz_str(b54531), sz_str(bCyl), sz_str(r59269), sz_str(r54654), sz_str(r54296))
end

if action == "SNAP_CALIB" then
  local shots = {
    {
      id = "calib_island_ruler",
      cf = CFrame.LookAt(Vector3.New(CHEST_POS.x - 3.0, 11, CHEST_POS.z - 35), Vector3.New(CHEST_POS.x - 3.0, 9, CHEST_POS.z)),
      fov = 52,
    },
    {
      id = "calib_beam_assets",
      cf = CFrame.LookAt(Vector3.New(176, 6.5, 92), Vector3.New(176, 3.0, 112)),
      fov = 50,
    },
    {
      id = "calib_ring_assets",
      cf = CFrame.LookAt(Vector3.New(179, 8.5, 72), Vector3.New(179, 0.3, 88)),
      fov = 48,
    },
  }
  local res = {}
  for _, s in ipairs(shots) do
    local p = world:CaptureScreenshot({
      CFrame = s.cf, FieldOfView = s.fov, Width = 1280, Height = 720, DirPath = outDir,
    })
    res[#res + 1] = s.id .. "=" .. tostring(p)
  end
  return table.concat(res, "|")
end

if action == "PREP_CHEST" then
  cleanup_proto_overlay()
  apply_water_preset(true)
  local hidden, totalFlowers, hiddenList = apply_clutter_mode(clutter)
  local proto = ensure_proto_root()
  local info = build_chest_showcase(proto, variant, beamMode, crownTopYParam)
  return string.format("PREP_CHEST=%s|clutter=%s|hidden=%d/%d|topY=%.2f|aboveCrown=%.2f|hiddenNames=%s",
    variant, clutter, hidden, totalFlowers, info.topY, info.aboveCrown, table.concat(hiddenList, ","))
end

if action == "PREP_CHEST_RULER" then
  cleanup_proto_overlay()
  apply_water_preset(true)
  apply_clutter_mode(clutter)
  local proto = ensure_proto_root()
  local info = build_chest_showcase(proto, variant, beamMode, crownTopYParam)
  build_height_ruler(proto, CHEST_POS.x - 8.5, CHEST_POS.z, 25)
  return string.format("PREP_CHEST_RULER=%s|topY=%.2f|aboveCrown=%.2f", variant, info.topY, info.aboveCrown)
end

if action == "SNAP_CHEST" then
  local cx, cz = CHEST_POS.x, CHEST_POS.z
  local cams = {
    -- 等距复现机位 ②（距岛 124m 东偏南接近：相对位移 +11.015, -123.515 与东港西北门外 12m 望东北岛完全一致）
    { id = "cam2_gate_out", cf = make_player_cam(cx + 11.015, cz - 123.515, cx, cz, 18, 15, 6.0) },
    -- 等距复现机位 ③（距岛 60m 南偏东接近：相对位移 +5.33, -59.76）
    { id = "cam3_approach60", cf = make_player_cam(cx + 5.33, cz - 59.76, cx, cz, 18, 15, 6.0) },
    -- 等距复现机位 ④（36m 绕岛轨道南检查点：相对位移 0, -36）
    { id = "cam4_orbit36", cf = make_player_cam(cx, cz - 36, cx, cz, 18, 14, 4.5) },
    -- 近景审图机位：距岛心 18m 正南俯视宝箱周边碎花草
    { id = "cam4b_chest_close", cf = CFrame.LookAt(Vector3.New(cx, 8.2, cz - 18), Vector3.New(cx, 2.0, cz)) },
  }
  local res = {}
  for _, c in ipairs(cams) do
    local p = world:CaptureScreenshot({
      CFrame = c.cf, FieldOfView = 55, Width = 1280, Height = 720, DirPath = outDir,
    })
    res[#res + 1] = c.id .. "=" .. tostring(p)
  end
  return table.concat(res, "|")
end

if action == "SNAP_CHEST_RULER" then
  local cx, cz = CHEST_POS.x, CHEST_POS.z
  local p = world:CaptureScreenshot({
    CFrame = CFrame.LookAt(Vector3.New(cx - 3.0, 12.5, cz - 42), Vector3.New(cx - 3.0, 10.5, cz)),
    FieldOfView = 55, Width = 1280, Height = 720, DirPath = outDir,
  })
  return "ruler=" .. tostring(p)
end

if action == "CHECK_SHOTS" then
  return check_island2_shots()
end

if action == "PREP_BOTTLE" then
  cleanup_proto_overlay()
  apply_water_preset(true)
  apply_clutter_mode("NONE")
  -- 确保 EditEgg 停在远处原点 (6,0,0) 不进入漂流瓶镜头 (175, 75)
  for _, ch in ipairs(world:GetDescendants()) do
    if ch:GetUnitType() == "EditEgg" then
      pcall(function() ch:SetPosition(Vector3.New(6, 0, 0)) end)
      break
    end
  end
  local proto = ensure_proto_root()
  local info = build_bottle_showcase(proto, variant, ringMode, BOTTLE_POS.x, BOTTLE_POS.z)
  return string.format("PREP_BOTTLE=%s|ringMode=%s|diameter=%.2f", variant, ringMode, info.diameter or 0)
end

if action == "SNAP_BOTTLE" then
  local bx, bz = BOTTLE_POS.x, BOTTLE_POS.z
  -- 距瓶 15m / 40m / 60m 真实玩家斜俯视角（倾角约 17°~22°，匹配 ship_presentation 跟随视角）
  local cams = {
    { id = "dist15", cf = CFrame.LookAt(Vector3.New(bx, 6.2, bz - 15), Vector3.New(bx, 0.2, bz)) },
    { id = "dist40", cf = CFrame.LookAt(Vector3.New(bx, 14.0, bz - 40), Vector3.New(bx, 0.2, bz)) },
    { id = "dist60", cf = CFrame.LookAt(Vector3.New(bx, 18.0, bz - 60), Vector3.New(bx, 0.2, bz)) },
  }
  local res = {}
  for _, c in ipairs(cams) do
    local p = world:CaptureScreenshot({
      CFrame = c.cf, FieldOfView = 55, Width = 1280, Height = 720, DirPath = outDir,
    })
    res[#res + 1] = c.id .. "=" .. tostring(p)
  end
  return table.concat(res, "|")
end

if action == "PREP_PLAYTEST_OVERLAY" then
  cleanup_proto_overlay()
  apply_water_preset(true)
  local hCenter, tCenter = apply_clutter_to_island(islandRender, ag5Render, CHEST_POS, "LIGHT")
  local hNE, tNE = apply_clutter_to_island(island2, ag5, NE_CHEST_POS, "FULL")
  return string.format("PREP_PLAYTEST_OVERLAY=ok|water=B|center_light=%d/%d|ne_full=%d/%d", hCenter, tCenter, hNE, tNE)
end

if action == "RESTORE" then
  apply_clutter_mode("NONE")
  cleanup_proto_overlay()
  apply_water_preset(false)
  local cls = classify_island2()
  local visFlowers = 0
  for _, f in ipairs(cls.flowers) do
    if f.visible then visFlowers = visFlowers + 1 end
  end
  local mp = su:GetProperty("MaterialParam")
  local hasVisual = find_child(world, LAYER_NAME) ~= nil
  return string.format(
    "RESTORED=true|roots=%d|has_visual=%s|ag5_desc=%d|vis_flowers=%d/%d|sea_env=%d|ripple=%.2f|reflect=%.2f",
    #world:GetChildren(), tostring(hasVisual), #ag5:GetDescendants(),
    visFlowers, #cls.flowers, #seaEnv:GetChildren(),
    mp and mp.MaterialRippleDensity or -1, mp and mp.MaterialReflectStrength or -1)
end

error("unknown action: " .. tostring(action))

