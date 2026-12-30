-- M3 五岛四港视觉层静态布景、幂等校验与无痕回滚脚本。
-- 仅 visual.plan() 在本地加载仓库海图模块；编辑态由 m3_visual_layer.ps1 序列化 plan 后注入执行。
local visual = {}

local OWNER_ATTR = "VisualLayerOwner"
local SCHEMA_ATTR = "VisualLayerSchema"
local BATCH_ATTR = "VisualLayerBatch"
local KEY_ATTR = "VisualLayerKey"
local ROOT_NAME = "sea_visual_layer"
local SCHEMA_VERSION = "v1"
local DEFAULT_BATCH = "v1"
local GROUPS = { "harbor_markers", "island_landmarks", "sea_boundaries" }
local FORBIDDEN_NAME_TOKENS = { "_树干_", "_绿地岩石", "_海岛石头", "出生点" }
local RENDER_FORBIDDEN_FIELDS = {
  "BodyType", "PhysicsMeshId", "PhysicsActive", "CanCollide", "CanTouch", "CanQuery",
}

local POSE_TOLERANCE = 0.005
local FLOAT_TOLERANCE = 0.01
local COLOR_TOLERANCE = 0.01
local ROTATION_DOT_MIN = 0.999999

local ARCH_BASE_YAW_DEG = -14
local ARCH_YAW_DEG = 32
local ARCH_HEIGHT_RATIO = 17.5 / 18.2

local ISLAND_AG5_DESCENDANT_COUNT = 84
local HARBOR_DIRECT_CHILD_COUNT = 8
local SEA_ENV_CHILD_COUNT = 22

local function copy_value(value)
  if type(value) ~= "table" then return value end
  local out = {}
  for k, v in pairs(value) do out[copy_value(k)] = copy_value(v) end
  return out
end

local HARBOR_ACCENT_RGB = {
  east = { 248, 192, 68 },
  north = { 96, 188, 255 },
  south = { 244, 132, 74 },
  west = { 76, 206, 150 },
}

local ISLAND_WEED_ROOT_NAMES = { "08_玫瑰花丛1", "11_三叶草0" }
local ISLAND_WEED_AG5_NAMES = { "03_高草丛643", "08_尖草丛142" }
local ISLAND_TREE_CROWN_NAMES = {
  "01_棕榈树33", "05_棕榈树34_1", "10_棕榈树34", "05_棕榈树3205",
  "10_椰子树77", "12_棕榈树3204", "06_椰子树76", "09_椰子树78",
}

local function mesh_pair(id)
  return "official://mesh/" .. id, "official://skin/" .. id .. "_0"
end

local function quat_mul(a, b)
  return {
    a[4] * b[1] + a[1] * b[4] + a[2] * b[3] - a[3] * b[2],
    a[4] * b[2] - a[1] * b[3] + a[2] * b[4] + a[3] * b[1],
    a[4] * b[3] + a[1] * b[2] - a[2] * b[1] + a[3] * b[4],
    a[4] * b[4] - a[1] * b[1] - a[2] * b[2] - a[3] * b[3],
  }
end

local function quat_norm(q)
  local len = math.sqrt(q[1]^2 + q[2]^2 + q[3]^2 + q[4]^2)
  return { q[1] / len, q[2] / len, q[3] / len, q[4] / len }
end

local function yaw_quat(rad)
  return { 0, math.sin(rad * 0.5), 0, math.cos(rad * 0.5) }
end

local function quat_yxz_deg(yawDeg, pitchDeg, rollDeg)
  local hy = math.rad(yawDeg) * 0.5
  local hp = math.rad(pitchDeg) * 0.5
  local hr = math.rad(rollDeg) * 0.5
  local qy = { 0, math.sin(hy), 0, math.cos(hy) }
  local qx = { math.sin(hp), 0, 0, math.cos(hp) }
  local qz = { 0, 0, math.sin(hr), math.cos(hr) }
  return quat_norm(quat_mul(quat_mul(qy, qx), qz))
end

-- Apply 契约直接复用 tools.e2e.m1_scene 单一真源（WATER_CONTRACT / SEA_ENV_SEABED），避免双份漂移；
-- Rollback 保留 #126 视觉层落地前的 Water-A 历史基线（#106/#108 时期海面尺寸与材质参数），用于整棵无痕回退。
local function build_water_spec(sea, m1_scene)
  local wc = assert(m1_scene.WATER_CONTRACT, "缺少 m1_scene.WATER_CONTRACT")
  local seabed = assert(m1_scene.SEA_ENV_SEABED, "缺少 m1_scene.SEA_ENV_SEABED")
  local baseX, baseZ = sea.maxX - sea.minX, sea.maxZ - sea.minZ
  local extX = math.min(wc.maxRenderScale, baseX + wc.visualMargin * 2)
  local extZ = math.min(wc.maxRenderScale, baseZ + wc.visualMargin * 2)
  local bedExtX = math.min(wc.maxRenderScale, baseX + wc.visualMargin * 2 + seabed.margin)
  local bedExtZ = math.min(wc.maxRenderScale, baseZ + wc.visualMargin * 2 + seabed.margin)
  return {
    waterName = wc.waterName,
    skinUnitName = wc.skinUnitName,
    seabedName = seabed.name,
    checkKeys = copy_value(wc.materialCheckKeys),
    apply = {
      waterScale = { extX, wc.depth, extZ },
      seabedScale = { bedExtX, seabed.thickness, bedExtZ },
      colors = copy_value(wc.colors),
      materialParam = copy_value(wc.materialParam),
    },
    rollback = {
      waterScale = { baseX, wc.depth, baseZ },
      seabedScale = { baseX + seabed.margin, seabed.thickness, baseZ + seabed.margin },
      colors = {
        { 8, 54, 96 },
        { 24, 134, 158 },
        { 142, 190, 245 },
        { 242, 248, 255 },
      },
      materialParam = {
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
    },
  }
end

local function build_shoal_spec(m1_scene)
  local colors = assert(m1_scene.SEA_ENV_SHOAL_COLORS, "缺少 m1_scene.SEA_ENV_SHOAL_COLORS")
  local islandNames = {
    "shoal_island_ag5",
    "shoal_island_center",
    "shoal_island_northwest",
    "shoal_island_southwest",
    "shoal_island_southeast",
  }
  local harborNames = {}
  for _, prefix in ipairs({ "shoal_harbor", "shoal_harbor_north", "shoal_harbor_south", "shoal_harbor_west" }) do
    for i = 1, 4 do
      harborNames[#harborNames + 1] = prefix .. "_" .. i
    end
  end
  return {
    islandNames = islandNames,
    harborNames = harborNames,
    apply = {
      islandColor = copy_value(colors.island),
      harborColor = copy_value(colors.harbor),
    },
    -- Water-A 历史基线浅滩高饱和砂色，用于整棵无痕回退。
    rollback = {
      islandColor = { 162, 154, 118 },
      harborColor = { 150, 144, 112 },
    },
  }
end

local function build_harbor_visuals(harbors, addFolder, addItem)
  local identity = { 0, 0, 0, 1 }
  local postMesh, postSkin = mesh_pair("56709")
  local lanternMesh, lanternSkin = mesh_pair("55709")
  local glowMesh, glowSkin = mesh_pair("59274")
  local cubeMesh, cubeSkin = mesh_pair("59268")
  local ringMesh, ringSkin = mesh_pair("59273")
  local stake1Mesh, stake1Skin = mesh_pair("57068")
  local stake2Mesh, stake2Skin = mesh_pair("57069")
  local crateMesh, crateSkin = mesh_pair("57189")
  local barrelMesh, barrelSkin = mesh_pair("55078")
  local groundLampMesh, groundLampSkin = mesh_pair("7000091")

  local postWood = { 138, 92, 54 }
  local brass = { 232, 184, 82 }
  local warmGlow = { 255, 224, 146 }
  local stripCore = { 120, 248, 255 }
  local stripHalo = { 72, 224, 255 }

  local shoreTemplate = {
    { tag = "lamp_post", dOff = 0.65, tOff = -2.9, y = 0.00, mesh = postMesh, skin = postSkin,
      scale = { 0.28, 0.34, 0.28 }, yawOff = 0, col = postWood, alpha = 1 },
    { tag = "lamp_head", dOff = 0.65, tOff = -2.9, y = 1.78, mesh = lanternMesh, skin = lanternSkin,
      scale = { 0.34, 0.34, 0.34 }, yawOff = 0.2, col = brass, alpha = 1 },
    { tag = "lamp_glow", dOff = 0.65, tOff = -2.9, y = 1.76, mesh = glowMesh, skin = glowSkin,
      scale = { 0.18, 0.18, 0.18 }, yawOff = 0, col = warmGlow, alpha = 0.94, noRot = true },
    { tag = "stake_a", dOff = 0.85, tOff = -1.9, y = 0.38, mesh = stake1Mesh, skin = stake1Skin,
      scale = { 0.44, 0.44, 0.44 }, yawOff = 0.2, col = { 130, 88, 52 }, alpha = 1 },
    { tag = "stake_b", dOff = 0.75, tOff = -1.1, y = 0.28, mesh = stake2Mesh, skin = stake2Skin,
      scale = { 0.40, 0.38, 0.40 }, yawOff = -0.3, col = { 116, 78, 46 }, alpha = 1 },
    { tag = "crate", dOff = -0.25, tOff = 1.6, y = 0.28, mesh = crateMesh, skin = crateSkin,
      scale = { 0.46, 0.48, 0.40 }, yawOff = 0.28, col = { 168, 118, 68 }, alpha = 1 },
    { tag = "barrel", dOff = 0.05, tOff = 2.7, y = 0.36, mesh = barrelMesh, skin = barrelSkin,
      scale = { 0.29, 0.29, 0.29 }, yawOff = 0, col = { 126, 80, 46 }, alpha = 1 },
    { tag = "stake_c", dOff = 0.65, tOff = 3.5, y = 0.36, mesh = stake1Mesh, skin = stake1Skin,
      scale = { 0.42, 0.42, 0.42 }, yawOff = -0.15, col = { 130, 88, 52 }, alpha = 1 },
    { tag = "ground_lamp", dOff = -0.25, tOff = 1.6, y = 0.78, mesh = groundLampMesh, skin = groundLampSkin,
      scale = { 1.00, 1.00, 1.00 }, yawOff = 0, col = brass, alpha = 1 },
    { tag = "ground_glow", dOff = -0.25, tOff = 1.6, y = 0.94, mesh = glowMesh, skin = glowSkin,
      scale = { 0.16, 0.16, 0.16 }, yawOff = 0, col = warmGlow, alpha = 0.94, noRot = true },
  }

  for _, harbor in ipairs(harbors) do
    local accent = assert(HARBOR_ACCENT_RGB[harbor.dir], "缺少港口方位副色 " .. tostring(harbor.dir))
    local harborPath = "harbor_markers/" .. harbor.id
    addFolder("harbor_markers", harbor.id, harborPath)

    for gIdx, gate in ipairs(harbor.gates) do
      local dx, dz = gate.b.x - gate.a.x, gate.b.z - gate.a.z
      local span = math.sqrt(dx * dx + dz * dz)
      local ux, uz = dx / span, dz / span
      local mx, mz = (gate.a.x + gate.b.x) * 0.5, (gate.a.z + gate.b.z) * 0.5
      local yawRad = math.atan(-dz, dx)
      local gateTag = "gate_" .. gIdx

      for _, side in ipairs({ { tag = "a", sign = -1, yaw = yawRad }, { tag = "b", sign = 1, yaw = yawRad + math.pi } }) do
        local pillarFolder = gateTag .. "_pillar_" .. side.tag
        local pillarPath = harborPath .. "/" .. pillarFolder
        addFolder(harborPath, pillarFolder, pillarPath)
        local px = mx + ux * (side.sign * 12.40)
        local pz = mz + uz * (side.sign * 12.40)
        local pRot = yaw_quat(side.yaw)
        local sideX, sideZ = math.cos(side.yaw), -math.sin(side.yaw)
        local prefix = gate.name .. "_pillar_" .. side.tag

        addItem("harbor_markers", pillarPath, prefix .. "_post",
          postMesh, postSkin, { px, 0.00, pz }, pRot, { 0.48, 1.00, 0.48 }, postWood, 1)
        addItem("harbor_markers", pillarPath, prefix .. "_lantern",
          lanternMesh, lanternSkin, { px, 4.88, pz }, pRot, { 0.54, 0.54, 0.54 }, brass, 1)
        addItem("harbor_markers", pillarPath, prefix .. "_glow",
          glowMesh, glowSkin, { px, 4.86, pz }, identity, { 0.28, 0.28, 0.28 }, warmGlow, 0.94)
        addItem("harbor_markers", pillarPath, prefix .. "_flag",
          cubeMesh, cubeSkin, { px + sideX * 0.72, 3.98, pz + sideZ * 0.72 }, pRot, { 1.00, 0.46, 0.08 }, accent, 1)
        addItem("harbor_markers", pillarPath, prefix .. "_ring",
          ringMesh, ringSkin, { px, 4.42, pz }, identity, { 0.54, 0.13, 0.54 }, accent, 1)
      end

      local stripFolder = gateTag .. "_top_strip"
      local stripPath = harborPath .. "/" .. stripFolder
      addFolder(harborPath, stripFolder, stripPath)
      local gRot = yaw_quat(yawRad)
      addItem("harbor_markers", stripPath, gate.name .. "_strip_core",
        cubeMesh, cubeSkin, { mx, 6.42, mz }, gRot, { 24.6, 0.34, 0.22 }, stripCore, 0.55)
      addItem("harbor_markers", stripPath, gate.name .. "_strip_halo",
        cubeMesh, cubeSkin, { mx, 6.42, mz }, gRot, { 24.8, 0.72, 0.40 }, stripHalo, 0.20)
    end

    local shorePath = harborPath .. "/shore_props"
    addFolder(harborPath, "shore_props", shorePath)
    local h = harbor.center
    local reefs = {
      { idx = 1, x = h.x, z = h.z + 27, inX = 0, inZ = -1, tanX = 1, tanZ = 0, shoreD = 7.4 },
      { idx = 2, x = h.x + 27, z = h.z, inX = -1, inZ = 0, tanX = 0, tanZ = 1, shoreD = 8.2 },
      { idx = 3, x = h.x, z = h.z - 27, inX = 0, inZ = 1, tanX = -1, tanZ = 0, shoreD = 7.4 },
      { idx = 4, x = h.x - 27, z = h.z, inX = 1, inZ = 0, tanX = 0, tanZ = -1, shoreD = 8.2 },
    }
    for _, reef in ipairs(reefs) do
      local baseYaw = math.atan(-reef.inZ, reef.inX)
      for _, prop in ipairs(shoreTemplate) do
        local inDist = reef.shoreD + prop.dOff
        local px = reef.x + reef.inX * inDist + reef.tanX * prop.tOff
        local pz = reef.z + reef.inZ * inDist + reef.tanZ * prop.tOff
        local rot = prop.noRot and identity or yaw_quat(baseYaw + prop.yawOff)
        addItem("harbor_markers", shorePath, harbor.id .. "_reef_" .. reef.idx .. "_" .. prop.tag,
          prop.mesh, prop.skin, { px, prop.y, pz }, rot, prop.scale, prop.col, prop.alpha)
      end
    end
  end
end

local function build_central_arch(addFolder, addItem)
  local archMesh, archSkin = mesh_pair("55308")
  local archPath = "island_landmarks/island_center_arch"
  addFolder("island_landmarks", "island_center_arch", archPath)

  local deltaDeg = ARCH_YAW_DEG - ARCH_BASE_YAW_DEG
  local deltaRad = math.rad(deltaDeg)
  local cosD, sinD = math.cos(deltaRad), math.sin(deltaRad)
  local s = ARCH_HEIGHT_RATIO

  local pieces = {
    { name = "center_arch_pillar_nw", pos = { -1.05, -0.80, 4.20 }, yaw = -14, pitch = -9, roll = 0,
      scale = { 0.56, 1.30 * s, 0.40 }, col = { 138, 132, 120 } },
    { name = "center_arch_pillar_se", pos = { 1.05, -0.80, -4.20 }, yaw = -14, pitch = 9, roll = 0,
      scale = { 0.54, 1.24 * s, 0.38 }, col = { 124, 118, 108 } },
    { name = "center_arch_shoulder_nw", pos = { -0.65, 10.6 * s, 2.55 }, yaw = -14, pitch = -38, roll = 0,
      scale = { 0.54, 0.56 * s, 0.40 }, col = { 146, 139, 126 } },
    { name = "center_arch_shoulder_se", pos = { 0.65, 10.2 * s, -2.55 }, yaw = -14, pitch = 40, roll = 0,
      scale = { 0.52, 0.54 * s, 0.38 }, col = { 124, 118, 108 } },
    { name = "center_arch_crest", pos = { -0.18, 12.6 * s, 0.55 }, yaw = -4, pitch = -4, roll = 2,
      scale = { 0.62, 0.58 * s, 0.52 }, col = { 138, 132, 120 } },
  }
  for _, piece in ipairs(pieces) do
    local ox, oy, oz = piece.pos[1], piece.pos[2], piece.pos[3]
    local nx = ox * cosD + oz * sinD
    local nz = -ox * sinD + oz * cosD
    local rot = quat_yxz_deg(piece.yaw + deltaDeg, piece.pitch, piece.roll)
    addItem("island_landmarks", archPath, piece.name,
      archMesh, archSkin, { nx, oy, nz }, rot, piece.scale, piece.col, 1)
  end
end

local function build_boundary_buoys(sea, addFolder, addItem)
  local identity = { 0, 0, 0, 1 }
  local cylMesh, cylSkin = mesh_pair("59273")
  local coneMesh, coneSkin = mesh_pair("59271")
  local sphereMesh, sphereSkin = mesh_pair("59274")
  local red = { 210, 52, 48 }
  local white = { 242, 244, 248 }
  local yellow = { 255, 226, 128 }

  local inset = 3
  local minX, maxX = sea.minX + inset, sea.maxX - inset
  local minZ, maxZ = sea.minZ + inset, sea.maxZ - inset
  local points = {
    { tag = "buoy_corner_ne", x = maxX, z = maxZ },
    { tag = "buoy_corner_se", x = maxX, z = minZ },
    { tag = "buoy_corner_sw", x = minX, z = minZ },
    { tag = "buoy_corner_nw", x = minX, z = maxZ },
  }
  local stepX = (maxX - minX) / 9
  for i = 1, 8 do
    local x = minX + stepX * i
    points[#points + 1] = { tag = "buoy_north_" .. i, x = x, z = maxZ }
    points[#points + 1] = { tag = "buoy_south_" .. i, x = x, z = minZ }
  end
  local stepZ = (maxZ - minZ) / 8
  for i = 1, 7 do
    local z = minZ + stepZ * i
    points[#points + 1] = { tag = "buoy_east_" .. i, x = maxX, z = z }
    points[#points + 1] = { tag = "buoy_west_" .. i, x = minX, z = z }
  end

  local parts = {
    { suffix = "_base", mesh = cylMesh, skin = cylSkin, y = -0.35, scale = { 0.50, 0.35, 0.50 }, col = red },
    { suffix = "_mid", mesh = cylMesh, skin = cylSkin, y = 0.70, scale = { 0.38, 0.27, 0.38 }, col = white },
    { suffix = "_top", mesh = coneMesh, skin = coneSkin, y = 1.51, scale = { 0.35, 0.32, 0.35 }, col = red },
    { suffix = "_bulb", mesh = sphereMesh, skin = sphereSkin, y = 2.43, scale = { 0.14, 0.14, 0.14 }, col = yellow },
  }
  for _, pt in ipairs(points) do
    local buoyPath = "sea_boundaries/" .. pt.tag
    addFolder("sea_boundaries", pt.tag, buoyPath)
    for _, part in ipairs(parts) do
      addItem("sea_boundaries", buoyPath, pt.tag .. part.suffix,
        part.mesh, part.skin, { pt.x, part.y, pt.z }, identity, part.scale, part.col, 1)
    end
  end
end

function visual.plan()
  local map = require("common.domain.sea_map").get_scene()
  local m1_scene = require("tools.e2e.m1_scene")
  local folders, items = {}, {}
  local function addFolder(parentPath, name, key)
    folders[#folders + 1] = { parentPath = parentPath, name = name, key = key }
  end
  local function addItem(group, parentPath, name, meshId, skinId, pos, rot, scale, color, alpha)
    items[#items + 1] = {
      group = group,
      parentPath = parentPath,
      name = name,
      key = parentPath .. "/" .. name,
      meshId = meshId,
      skinId = skinId,
      pos = pos,
      rot = rot,
      scale = scale,
      color = color,
      alpha = alpha,
    }
  end

  for _, group in ipairs(GROUPS) do
    addFolder("", group, group)
  end
  build_harbor_visuals(map.harbors, addFolder, addItem)
  build_central_arch(addFolder, addItem)
  build_boundary_buoys(map.sea, addFolder, addItem)

  local gateWalls = {}
  for _, harbor in ipairs(map.harbors) do
    for _, gate in ipairs(harbor.gates) do
      gateWalls[#gateWalls + 1] = { harbor = harbor.id, name = gate.name }
    end
  end
  local islandWeeds = {}
  for _, island in ipairs(map.islands) do
    islandWeeds[#islandWeeds + 1] = {
      id = island.id,
      root = island.name,
      weeds = ISLAND_WEED_ROOT_NAMES,
      ag5Weeds = ISLAND_WEED_AG5_NAMES,
      crowns = ISLAND_TREE_CROWN_NAMES,
    }
  end

  return {
    owner = ROOT_NAME,
    rootName = ROOT_NAME,
    schema = SCHEMA_VERSION,
    groups = GROUPS,
    archYawDeg = ARCH_YAW_DEG,
    water = build_water_spec(map.sea, m1_scene),
    shoals = build_shoal_spec(m1_scene),
    fog = {
      name = "sea_atmospheric_fog",
      color = { 182, 212, 234, 255 },
      brightness = 1.0,
      density = 6.0,
      startDistance = 150.0,
      endDistance = 480.0,
      heightFogDensity = 0.0,
    },
    gateWalls = gateWalls,
    islandWeeds = islandWeeds,
    folders = folders,
    items = items,
  }
end

local function near_vec(a, b)
  return math.abs(a.x - b.x) < POSE_TOLERANCE
    and math.abs(a.y - b.y) < POSE_TOLERANCE
    and math.abs(a.z - b.z) < POSE_TOLERANCE
end

local function near_float(a, b)
  return type(a) == "number" and math.abs(a - b) <= FLOAT_TOLERANCE
end

local function near_quat(a, b)
  local dot = a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w
  return math.abs(dot) >= ROTATION_DOT_MIN
end

local function read_color_rgb(value)
  -- SE 编辑器中 Color3/Color 的 type() 返回 "FColor3"/"ColorF"，不可仅限定 table/userdata。
  if value == nil then return nil end
  local okR, r = pcall(function() return value.r or value.R end)
  local okG, g = pcall(function() return value.g or value.G end)
  local okB, b = pcall(function() return value.b or value.B end)
  if not (okR and okG and okB) or type(r) ~= "number" or type(g) ~= "number" or type(b) ~= "number" then
    return nil
  end
  if r > 1 or g > 1 or b > 1 then
    return r / 255, g / 255, b / 255
  end
  return r, g, b
end

local function near_color(actual, rgb)
  local r, g, b = read_color_rgb(actual)
  if not r then return false end
  return math.abs(r - rgb[1] / 255) <= COLOR_TOLERANCE
    and math.abs(g - rgb[2] / 255) <= COLOR_TOLERANCE
    and math.abs(b - rgb[3] / 255) <= COLOR_TOLERANCE
end

local function unique(parent, name, kind)
  local found
  for _, child in ipairs(parent:GetChildren()) do
    if child.Name == name then
      assert(not found and child:GetUnitType() == kind, "重复或类型不符 " .. name)
      found = child
    end
  end
  return found
end

local function read_prop(unit, key)
  local ok, val = pcall(function() return unit:GetProperty(key) end)
  if ok then return val end
  local ok2, val2 = pcall(function() return unit[key] end)
  return ok2 and val2 or nil
end

local function write_prop(unit, key, val)
  local ok = pcall(function() unit:SetProperty(key, val) end)
  if ok then return true end
  return pcall(function() unit[key] = val end)
end

local function get_attr(unit, key)
  if unit.GetAttribute then
    local ok, val = pcall(function() return unit:GetAttribute(key) end)
    if ok then return val end
  end
  return nil
end

local function set_attr(unit, key, val)
  if get_attr(unit, key) == val then return false end
  if unit.AddAttribute then
    local ok = pcall(function() unit:AddAttribute(key, val) end)
    if ok and get_attr(unit, key) == val then return true end
  end
  if unit.SetAttribute then
    local ok = pcall(function() unit:SetAttribute(key, val) end)
    if ok and get_attr(unit, key) == val then return true end
  end
  error("归属属性写入失败 " .. tostring(unit.Name) .. " " .. key)
end

local function is_sky_unit(unit)
  local kind = unit:GetUnitType()
  if kind == "BaseSky" or kind == "Sky" or kind == "PresetSky"
    or kind == "GradientSky" or kind == "QuadGradientSky"
    or kind == "Clouds" or kind == "CelestialBody" then
    return true
  end
  local ok, isA = pcall(function() return unit.IsA and unit:IsA("BaseSky") end)
  return ok and isA == true
end

local function assert_forbidden_name(name, path)
  for _, token in ipairs(FORBIDDEN_NAME_TOKENS) do
    assert(not name:find(token, 1, true), "视觉层命中禁用命名 " .. path)
  end
end

local function assert_render_pure(unit, path)
  for _, key in ipairs(RENDER_FORBIDDEN_FIELDS) do
    assert(unit:GetProperty(key) == nil, path .. " 非纯渲染 " .. key)
  end
end

local function guard_core_scene(world, plan)
  local seaEnv = assert(unique(world, "sea_environment", "Folder"), "缺少 sea_environment")
  assert(#seaEnv:GetChildren() == SEA_ENV_CHILD_COUNT, "sea_environment 子节点数异常 " .. #seaEnv:GetChildren())
  local water = assert(unique(world, plan.water.waterName, "RenderUnit"), "缺少试航水面")
  local waterSkin = assert(unique(water, plan.water.skinUnitName, "SkinUnit"), "缺少水体材质 SkinUnit")
  local bed = assert(unique(seaEnv, plan.water.seabedName, "RenderUnit"), "缺少深海床 seabed_deep")

  local seenHarbors = {}
  for _, wallSpec in ipairs(plan.gateWalls) do
    if not seenHarbors[wallSpec.harbor] then
      local port = assert(unique(world, wallSpec.harbor, "Folder"), "缺少港口 " .. wallSpec.harbor)
      assert(#port:GetChildren() == HARBOR_DIRECT_CHILD_COUNT,
        wallSpec.harbor .. " 直接子节点数异常 " .. #port:GetChildren())
      seenHarbors[wallSpec.harbor] = port
    end
  end
  for _, islandSpec in ipairs(plan.islandWeeds) do
    local root = assert(unique(world, islandSpec.root, "ModelUnit"), "缺少宝箱岛 " .. islandSpec.root)
    local ag5 = assert(unique(root, "AG5", "ModelUnit"), "缺少 AG5 " .. islandSpec.root)
    assert(#ag5:GetDescendants() == ISLAND_AG5_DESCENDANT_COUNT,
      islandSpec.root .. " AG5 后代数异常 " .. #ag5:GetDescendants())
    for idx, crownName in ipairs(islandSpec.crowns) do
      local parent = idx <= 3 and root or ag5
      local crown = assert(unique(parent, crownName, "WorldUnit"), "缺少树冠 " .. islandSpec.root .. "/" .. crownName)
      assert(crown:GetProperty("ModelVisible") == true, "树冠不可见 " .. islandSpec.root .. "/" .. crownName)
    end
  end
  return seaEnv, water, waterSkin, bed
end

local function find_fog(lighting)
  local found
  for _, child in ipairs(lighting:GetChildren()) do
    if child:GetUnitType() == "Fog" then
      assert(not found, "Lighting 下存在多个 Fog 节点")
      found = child
    end
  end
  return found
end

function visual.run(editor, vector, quaternion, color3, color4, materialParam, plan, mode, batchOrOpts, extraOpts)
  assert(mode == "Plan" or mode == "Apply" or mode == "Check" or mode == "RollbackPlan" or mode == "Rollback",
    "未知视觉层操作 " .. tostring(mode))
  local opts = type(batchOrOpts) == "table" and batchOrOpts or (type(extraOpts) == "table" and extraOpts or {})
  local batchArg = type(batchOrOpts) == "string" and batchOrOpts or opts.batch
  local activeBatch = (type(batchArg) == "string" and batchArg ~= "") and batchArg or DEFAULT_BATCH
  local batchExplicit = opts.batchExplicit == true
  local allowDelete = opts.allowDelete == true
  local targetGroup = (type(opts.group) == "string" and opts.group ~= "") and opts.group or nil
  if targetGroup then
    local knownGroup = false
    for _, g in ipairs(plan.groups) do
      if g == targetGroup then knownGroup = true break end
    end
    assert(knownGroup, "未知视觉层分组 " .. tostring(targetGroup))
  end

  local world = assert(editor:GetService("World"), "缺少 World 服务")
  local lighting = assert(editor:GetService("Lighting"), "缺少 Lighting 服务")
  local selection = editor:GetService("Selection")
  local makeColor3 = color3 or function(r, g, b) return { r = r / 255, g = g / 255, b = b / 255 } end
  local makeColor4 = color4 or function(r, g, b, a) return { r = r, g = g, b = b, a = a } end
  local makeMP = materialParam or function() return {} end

  local seaEnv, water, waterSkin, bed = guard_core_scene(world, plan)

  local stats = {
    create = 0,
    created = 0,
    updated = 0,
    removed = 0,
    fogChanged = 0,
    skyUpdated = 0,
    gateShadowChanged = 0,
    weedChanged = 0,
    waterChanged = 0,
    shoalChanged = 0,
  }

  local function folder_in_group(key, group)
    if not group then return true end
    return key == group or key:sub(1, #group + 1) == group .. "/"
  end

  local function sync_water_and_shoals(targetMode, write, check)
    local spec = targetMode == "rollback" and plan.water.rollback or plan.water.apply
    local wTarget = vector(spec.waterScale[1], spec.waterScale[2], spec.waterScale[3])
    if not near_vec(water:GetScale(), wTarget) then
      assert(not check, "外海缩放不符")
      stats.waterChanged = stats.waterChanged + 1
      if write then water:SetScale(wTarget) end
    end
    local bTarget = vector(spec.seabedScale[1], spec.seabedScale[2], spec.seabedScale[3])
    if not near_vec(bed:GetScale(), bTarget) then
      assert(not check, "深海床缩放不符")
      stats.waterChanged = stats.waterChanged + 1
      if write then bed:SetScale(bTarget) end
    end
    for idx, rgb in ipairs(spec.colors) do
      local key = "ModelColor" .. idx
      if not near_color(waterSkin:GetProperty(key), rgb) then
        assert(not check, "水体颜色不符 " .. key)
        stats.waterChanged = stats.waterChanged + 1
        if write then waterSkin:SetProperty(key, makeColor3(rgb[1], rgb[2], rgb[3])) end
      end
    end
    local currentMP = waterSkin:GetProperty("MaterialParam") or {}
    local mpDirty = false
    for key, expected in pairs(spec.materialParam) do
      local actual = currentMP[key]
      local same = type(expected) == "boolean" and (actual == expected) or near_float(actual, expected)
      if not same then
        if check then
          for _, ck in ipairs(plan.water.checkKeys) do
            if ck == key then error("水体材质参数不符 " .. key .. "=" .. tostring(actual)) end
          end
        end
        mpDirty = true
      end
    end
    if mpDirty then
      stats.waterChanged = stats.waterChanged + 1
      if write then
        local nextMP = makeMP()
        for key, val in pairs(spec.materialParam) do nextMP[key] = val end
        waterSkin:SetProperty("MaterialParam", nextMP)
      end
    end

    local shoalSpec = targetMode == "rollback" and plan.shoals.rollback or plan.shoals.apply
    local function sync_shoals(names, rgb)
      for _, name in ipairs(names) do
        local u = assert(unique(seaEnv, name, "RenderUnit"), "缺少浅滩 " .. name)
        if not near_color(u:GetProperty("ModelColor1"), rgb) then
          assert(not check, "浅滩颜色不符 " .. name)
          stats.shoalChanged = stats.shoalChanged + 1
          if write then u:SetProperty("ModelColor1", makeColor3(rgb[1], rgb[2], rgb[3])) end
        end
      end
    end
    sync_shoals(plan.shoals.islandNames, shoalSpec.islandColor)
    sync_shoals(plan.shoals.harborNames, shoalSpec.harborColor)
  end

  local function sync_fog_and_sky(write, check)
    local fogSpec = plan.fog
    local fog = find_fog(lighting)
    local fogColor = makeColor4(fogSpec.color[1], fogSpec.color[2], fogSpec.color[3], fogSpec.color[4])
    local createdFog = false
    if not fog then
      assert(not check, "缺少编辑态 Lighting/Fog")
      createdFog = true
      stats.fogChanged = stats.fogChanged + 1
      if write then
        fog = assert(world:CreateUnit("Fog", { Name = fogSpec.name }), "创建 Fog 失败")
        fog:SetParent(lighting)
        -- SE 实测 Lighting 下的 Fog 节点可能不支持自定义 Attribute，故写入失败时降级放行；
        -- 回滚时结合唯一稳定名 sea_atmospheric_fog 与 VisualLayerOwner 双重安全判定，不误删外部 Fog。
        pcall(function() set_attr(fog, OWNER_ATTR, plan.owner) end)
      end
    end
    if fog then
      local fields = {
        { "Enabled", true, "bool" },
        { "AtmosphericColor", fogColor, "color", fogSpec.color },
        { "AtmosphericBrightness", fogSpec.brightness, "float" },
        { "AtmosphericDensity", fogSpec.density, "float" },
        { "AtmosphericStartDistance", fogSpec.startDistance, "float" },
        { "AtmosphericEndDistance", fogSpec.endDistance, "float" },
        { "HeightFogColor", fogColor, "color", fogSpec.color },
        { "HeightFogDensity", fogSpec.heightFogDensity, "float" },
      }
      local dirty = false
      for _, field in ipairs(fields) do
        local key, val, kind, rgb = field[1], field[2], field[3], field[4]
        local actual = read_prop(fog, key)
        local same
        if kind == "bool" then
          same = actual == val
        elseif kind == "float" then
          same = near_float(actual, val)
        else
          same = near_color(actual, rgb)
        end
        if not same then
          assert(not check, "Fog 属性不符 " .. key .. "=" .. tostring(actual))
          dirty = true
          if write then assert(write_prop(fog, key, val), "写入 Fog 属性失败 " .. key) end
        end
      end
      if dirty and not createdFog then stats.fogChanged = stats.fogChanged + 1 end
    end
    for _, child in ipairs(lighting:GetChildren()) do
      if is_sky_unit(child) then
        if read_prop(child, "AffectedByFog") ~= true then
          assert(not check, "天空未开启 AffectedByFog " .. child.Name)
          stats.skyUpdated = stats.skyUpdated + 1
          if write then write_prop(child, "AffectedByFog", true) end
        end
      end
    end
  end

  local function sync_gate_shadows(expectedCastShadow, write, check)
    for _, wallSpec in ipairs(plan.gateWalls) do
      local port = assert(unique(world, wallSpec.harbor, "Folder"), "缺少港口 " .. wallSpec.harbor)
      local wall = assert(unique(port, wallSpec.name, "RenderUnit"), "缺少门墙 " .. wallSpec.name)
      if wall:GetProperty("CastShadow") ~= expectedCastShadow then
        assert(not check, "门墙 CastShadow 不符 " .. wallSpec.name)
        stats.gateShadowChanged = stats.gateShadowChanged + 1
        if write then wall:SetProperty("CastShadow", expectedCastShadow) end
      end
    end
  end

  local function sync_island_weeds(visible, write, check)
    for _, islandSpec in ipairs(plan.islandWeeds) do
      local root = assert(unique(world, islandSpec.root, "ModelUnit"), "缺少宝箱岛 " .. islandSpec.root)
      local ag5 = assert(unique(root, "AG5", "ModelUnit"), "缺少 AG5 " .. islandSpec.root)
      local function handle(parent, names, prefix)
        for _, name in ipairs(names) do
          local u = assert(unique(parent, name, "WorldUnit"), "缺少碎花草 " .. prefix .. name)
          local changed = false
          if u:GetProperty("ModelVisible") ~= visible then
            assert(not check, "碎花草 ModelVisible 不符 " .. prefix .. name)
            changed = true
            if write then u:SetProperty("ModelVisible", visible) end
          end
          if u:GetProperty("CastShadow") ~= visible then
            assert(not check, "碎花草 CastShadow 不符 " .. prefix .. name)
            changed = true
            if write then u:SetProperty("CastShadow", visible) end
          end
          if changed then stats.weedChanged = stats.weedChanged + 1 end
        end
      end
      handle(root, islandSpec.weeds, islandSpec.root .. "/")
      handle(ag5, islandSpec.ag5Weeds, islandSpec.root .. "/AG5/")
    end
  end

  local function assert_visual_root_owned(vlRoot)
    assert(vlRoot:GetUnitType() == "Folder", "视觉层容器类型异常 " .. vlRoot.Name)
    assert(get_attr(vlRoot, OWNER_ATTR) == plan.owner, "视觉层容器缺少归属 " .. plan.rootName)
    for _, desc in ipairs(vlRoot:GetDescendants()) do
      assert(desc:GetUnitType() ~= "SpawnLocationUnit", "视觉层禁止包含出生点")
    end
  end

  local function assert_node_batch(node, path)
    local b = get_attr(node, BATCH_ATTR)
    assert(type(b) == "string" and b ~= "", "缺少 VisualLayerBatch " .. path)
    if batchExplicit then
      assert(b == activeBatch, "VisualLayerBatch 不符 " .. path .. "=" .. tostring(b))
    end
  end

  local function sync_visual_layer(write, check)
    local vlRoot = world:FindFirstChild(plan.rootName)
    local createdRoot = false
    if vlRoot then
      assert_visual_root_owned(vlRoot)
      if check then
        assert(get_attr(vlRoot, SCHEMA_ATTR) == plan.schema,
          "VisualLayerSchema 不符 " .. tostring(get_attr(vlRoot, SCHEMA_ATTR)))
        if not targetGroup then
          assert_node_batch(vlRoot, plan.rootName)
        end
      end
    else
      assert(not check, "缺少视觉层容器 " .. plan.rootName)
      if write then
        vlRoot = assert(world:CreateUnit("Folder", { Name = plan.rootName }), "创建 sea_visual_layer 失败")
        createdRoot = true
        set_attr(vlRoot, OWNER_ATTR, plan.owner)
        set_attr(vlRoot, SCHEMA_ATTR, plan.schema)
        set_attr(vlRoot, BATCH_ATTR, activeBatch)
      end
    end
    if vlRoot and not createdRoot and not targetGroup then
      if get_attr(vlRoot, SCHEMA_ATTR) ~= plan.schema then
        stats.updated = stats.updated + 1
        if write then set_attr(vlRoot, SCHEMA_ATTR, plan.schema) end
      end
      if get_attr(vlRoot, BATCH_ATTR) ~= activeBatch then
        stats.updated = stats.updated + 1
        if write then set_attr(vlRoot, BATCH_ATTR, activeBatch) end
      end
    end

    local expectedFolderKeys = {}
    local folderByPath = { [""] = vlRoot }
    for _, fSpec in ipairs(plan.folders) do
      if folder_in_group(fSpec.key, targetGroup) then
        expectedFolderKeys[fSpec.key] = true
        local parent = folderByPath[fSpec.parentPath]
        local folder = parent and unique(parent, fSpec.name, "Folder") or nil
        if not folder then
          assert(not check, "缺少视觉分组 " .. fSpec.key)
          if write then
            folder = assert(world:CreateUnit("Folder", { Name = fSpec.name }), "创建分组失败 " .. fSpec.key)
            folder:SetParent(parent)
            set_attr(folder, OWNER_ATTR, plan.owner)
            set_attr(folder, KEY_ATTR, fSpec.key)
            set_attr(folder, BATCH_ATTR, activeBatch)
          end
        else
          assert(get_attr(folder, OWNER_ATTR) == plan.owner and get_attr(folder, KEY_ATTR) == fSpec.key,
            "视觉分组归属异常 " .. fSpec.key)
          if check then
            assert_node_batch(folder, plan.rootName .. "/" .. fSpec.key)
          elseif get_attr(folder, BATCH_ATTR) ~= activeBatch then
            stats.updated = stats.updated + 1
            if write then set_attr(folder, BATCH_ATTR, activeBatch) end
          end
        end
        folderByPath[fSpec.key] = folder
      end
    end

    local expectedItemKeys = {}
    for _, item in ipairs(plan.items) do
      if not targetGroup or item.group == targetGroup then
        expectedItemKeys[item.key] = true
        local fullPath = plan.rootName .. "/" .. item.key
        assert_forbidden_name(item.name, fullPath)
        local parent = folderByPath[item.parentPath]
        local unit = parent and unique(parent, item.name, "RenderUnit") or nil
        local targetPos = vector(item.pos[1], item.pos[2], item.pos[3])
        local targetRot = quaternion(item.rot[1], item.rot[2], item.rot[3], item.rot[4])
        local targetScale = vector(item.scale[1], item.scale[2], item.scale[3])

        if not unit then
          assert(not check, "缺少视觉件 " .. item.key)
          stats.create = stats.create + 1
          if write then
            unit = assert(world:CreateUnit("RenderUnit", { Name = item.name }), "创建视觉件失败 " .. item.key)
            unit:SetParent(parent)
            unit:SetProperty("RenderMeshId", item.meshId)
            unit:SetProperty("SkinId", item.skinId)
            unit:SetPosition(targetPos)
            unit:SetRotation(targetRot)
            unit:SetScale(targetScale)
            unit:SetProperty("ModelColor1", makeColor3(item.color[1], item.color[2], item.color[3]))
            unit:SetProperty("ModelAlpha", item.alpha)
            unit:SetProperty("ModelVisible", true)
            unit:SetProperty("CastShadow", false)
            unit:SetProperty("IsStaticOptimization", true)
            set_attr(unit, OWNER_ATTR, plan.owner)
            set_attr(unit, KEY_ATTR, item.key)
            set_attr(unit, BATCH_ATTR, activeBatch)
            assert_render_pure(unit, fullPath)
            assert(unit:GetProperty("IsStaticOptimization") == true, "视觉件静态回读失败 " .. item.key)
            stats.created = stats.created + 1
          end
        else
          assert_render_pure(unit, fullPath)
          assert(get_attr(unit, OWNER_ATTR) == plan.owner and get_attr(unit, KEY_ATTR) == item.key,
            "视觉件归属异常 " .. item.key)
          if check then
            assert_node_batch(unit, fullPath)
          end
          local dirty = false
          if not check and get_attr(unit, BATCH_ATTR) ~= activeBatch then
            dirty = true
            if write then set_attr(unit, BATCH_ATTR, activeBatch) end
          end
          if unit:GetProperty("RenderMeshId") ~= item.meshId then
            assert(not check, "视觉件网格不符 " .. item.key)
            dirty = true
            if write then unit:SetProperty("RenderMeshId", item.meshId) end
          end
          if unit:GetProperty("SkinId") ~= item.skinId then
            assert(not check, "视觉件皮肤不符 " .. item.key)
            dirty = true
            if write then unit:SetProperty("SkinId", item.skinId) end
          end
          if not near_vec(unit:GetPosition(), targetPos) then
            assert(not check, "视觉件位置不符 " .. item.key)
            dirty = true
            if write then unit:SetPosition(targetPos) end
          end
          if not near_quat(unit:GetRotation(), targetRot) then
            assert(not check, "视觉件旋转不符 " .. item.key)
            dirty = true
            if write then unit:SetRotation(targetRot) end
          end
          if not near_vec(unit:GetScale(), targetScale) then
            assert(not check, "视觉件缩放不符 " .. item.key)
            dirty = true
            if write then unit:SetScale(targetScale) end
          end
          if not near_color(unit:GetProperty("ModelColor1"), item.color) then
            assert(not check, "视觉件颜色不符 " .. item.key)
            dirty = true
            if write then unit:SetProperty("ModelColor1", makeColor3(item.color[1], item.color[2], item.color[3])) end
          end
          if not near_float(unit:GetProperty("ModelAlpha"), item.alpha) then
            assert(not check, "视觉件透明度不符 " .. item.key)
            dirty = true
            if write then unit:SetProperty("ModelAlpha", item.alpha) end
          end
          if unit:GetProperty("ModelVisible") ~= true then
            assert(not check, "视觉件不可见 " .. item.key)
            dirty = true
            if write then unit:SetProperty("ModelVisible", true) end
          end
          if unit:GetProperty("CastShadow") ~= false then
            assert(not check, "视觉件未关闭阴影 " .. item.key)
            dirty = true
            if write then unit:SetProperty("CastShadow", false) end
          end
          if unit:GetProperty("IsStaticOptimization") ~= true then
            assert(not check, "视觉件未开启静态优化 " .. item.key)
            dirty = true
            if write then
              unit:SetProperty("IsStaticOptimization", true)
              assert(unit:GetProperty("IsStaticOptimization") == true, "视觉件静态回读失败 " .. item.key)
            end
          end
          if dirty then stats.updated = stats.updated + 1 end
        end
      end
    end

    -- 校验视觉层内不存在多余旧件或外来对象；Apply 清理多余旧件须显式传 -AllowDelete。
    if vlRoot then
      local scanRoot = targetGroup and folderByPath[targetGroup] or vlRoot
      local scanPrefix = targetGroup and (plan.rootName .. "/" .. targetGroup) or plan.rootName
      if scanRoot then
        local obsolete = {}
        local function scan(parent, prefix)
          for _, child in ipairs(parent:GetChildren()) do
            local path = prefix .. "/" .. child.Name
            local kind = child:GetUnitType()
            local owner = get_attr(child, OWNER_ATTR)
            local key = get_attr(child, KEY_ATTR)
            if kind == "SkinUnit" then
              if check then
                assert(child:GetProperty("IsStaticOptimization") == true, "视觉层伴随皮肤未静态优化 " .. path)
              elseif write and child:GetProperty("IsStaticOptimization") ~= true then
                child:SetProperty("IsStaticOptimization", true)
                stats.updated = stats.updated + 1
              end
            elseif owner ~= plan.owner or type(key) ~= "string" then
              error("视觉层存在无归属外来对象 " .. path)
            elseif kind == "Folder" then
              if expectedFolderKeys[key] then
                scan(child, path)
              else
                obsolete[#obsolete + 1] = { unit = child, path = path }
              end
            elseif kind == "RenderUnit" then
              if not expectedItemKeys[key] then
                obsolete[#obsolete + 1] = { unit = child, path = path }
              else
                scan(child, path)
              end
            else
              error("视觉层包含非法节点类型 " .. path .. " " .. kind)
            end
          end
        end
        scan(scanRoot, scanPrefix)
        if #obsolete > 0 then
          assert(not check, "视觉层存在多余旧件 " .. obsolete[1].path)
          if write then
            assert(allowDelete, "视觉层清理多余旧件须显式传 -AllowDelete（待删 " .. #obsolete .. " 项，首项 " .. obsolete[1].path .. "）")
          end
          for _, entry in ipairs(obsolete) do
            stats.removed = stats.removed + 1
            if write then entry.unit:Destroy() end
          end
        end
      end
    end
  end

  local function inspect_owned_subtree(node, prefix, filterBatch)
    local matched, unmatched = 0, 0
    local function walk(parent, pfx)
      for _, child in ipairs(parent:GetChildren()) do
        local path = pfx .. "/" .. child.Name
        local kind = child:GetUnitType()
        if kind ~= "SkinUnit" then
          local owner = get_attr(child, OWNER_ATTR)
          assert(owner == plan.owner, "视觉层存在无归属外来对象 " .. path)
          local b = get_attr(child, BATCH_ATTR)
          if kind == "RenderUnit" then
            if not filterBatch or b == filterBatch then
              matched = matched + 1
            else
              unmatched = unmatched + 1
            end
          elseif kind == "Folder" then
            walk(child, path)
          else
            error("视觉层包含非法节点类型 " .. path .. " " .. kind)
          end
        end
      end
    end
    walk(node, prefix)
    return matched, unmatched
  end

  local function prune_batch_nodes(node, targetBatch, doWrite)
    local removed = 0
    local function prune(parent)
      local children = parent:GetChildren()
      local copy = {}
      for i = 1, #children do copy[i] = children[i] end
      local kept = 0
      for _, child in ipairs(copy) do
        local kind = child:GetUnitType()
        if kind == "SkinUnit" then
          kept = kept + 1
        elseif kind == "RenderUnit" then
          if get_attr(child, BATCH_ATTR) == targetBatch then
            removed = removed + 1
            if doWrite then child:Destroy() end
          else
            kept = kept + 1
          end
        elseif kind == "Folder" then
          local childKept = prune(child)
          if childKept == 0 and get_attr(child, BATCH_ATTR) == targetBatch then
            removed = removed + 1
            if doWrite then child:Destroy() end
          else
            kept = kept + 1
          end
        end
      end
      return kept
    end
    prune(node)
    return removed
  end

  if mode == "Rollback" or mode == "RollbackPlan" then
    local doWrite = mode == "Rollback"
    if doWrite then
      assert(allowDelete, "执行 Rollback 删除视觉层节点须同时传 -AllowDelete")
    end
    local vlRoot = world:FindFirstChild(plan.rootName)
    if vlRoot then assert_visual_root_owned(vlRoot) end

    -- 判断整棵回滚还是分批/分组局部回滚：
    -- 1) 指定 -Group 时始终局部回滚该分组（可选再按 -Batch 过滤），不触碰其余分组与水体/浅滩/雾；
    -- 2) 未指定 -Group 但显式传 -Batch 时，若树中多批次混布则仅局部回滚该批次；若无匹配则报错拒绝误删；
    -- 3) 整棵回滚同时恢复五岛碎花草、16 港门阴影、海面/深海床/浅滩回 #126 前的 Water-A 历史基线。
    local partialScope
    if targetGroup then
      partialScope = "group:" .. targetGroup .. (batchExplicit and (":batch:" .. activeBatch) or "")
      local groupFolder = vlRoot and unique(vlRoot, targetGroup, "Folder") or nil
      if not groupFolder then
        if batchExplicit then
          error("视觉层分组不存在，无法回滚批次 " .. targetGroup .. "/" .. activeBatch)
        end
      else
        local matched, unmatched = inspect_owned_subtree(groupFolder, plan.rootName .. "/" .. targetGroup,
          batchExplicit and activeBatch or nil)
        if batchExplicit then
          assert(matched > 0, "分组 " .. targetGroup .. " 无匹配批次 " .. activeBatch)
          if unmatched == 0 and get_attr(groupFolder, BATCH_ATTR) == activeBatch then
            stats.removed = stats.removed + 1
            if doWrite then groupFolder:Destroy() end
          else
            stats.removed = stats.removed + prune_batch_nodes(groupFolder, activeBatch, doWrite)
          end
        else
          stats.removed = stats.removed + 1
          if doWrite then groupFolder:Destroy() end
        end
      end
    elseif batchExplicit and vlRoot then
      local matched, unmatched = inspect_owned_subtree(vlRoot, plan.rootName, activeBatch)
      local rootBatch = get_attr(vlRoot, BATCH_ATTR)
      if matched == 0 and rootBatch ~= activeBatch then
        error("视觉层批次不匹配，拒绝回滚（当前=" .. tostring(rootBatch) .. "，指定=" .. activeBatch .. "）")
      end
      if unmatched > 0 then
        partialScope = "batch:" .. activeBatch
        stats.removed = stats.removed + prune_batch_nodes(vlRoot, activeBatch, doWrite)
      end
    end

    if partialScope then
      if doWrite and selection then selection:Set({}) end
      guard_core_scene(world, plan)
      return {
        string.format("mode=%s|scope=%s|removed=%d|fog=0|sky=0|gates=0|weeds=0|water=0|shoals=0",
          mode, partialScope, stats.removed),
      }
    end

    -- 整棵回滚：销毁视觉层容器与归属匹配的 Fog，并恢复至 #126 视觉层落地前的 Water-A 历史基线。
    if vlRoot then
      inspect_owned_subtree(vlRoot, plan.rootName, nil)
      stats.removed = stats.removed + 1
      if doWrite then vlRoot:Destroy() end
    end
    local fog = find_fog(lighting)
    local ownedFog = false
    if fog then
      local fogOwner = get_attr(fog, OWNER_ATTR)
      -- 仅当归属为本视觉层，或 SE 节点不支持 Attribute（fogOwner==nil）且稳定名精确匹配时才销毁，绝不误删外部归属 Fog。
      ownedFog = (fogOwner == plan.owner) or (fogOwner == nil and fog.Name == plan.fog.name)
      if ownedFog then
        stats.fogChanged = stats.fogChanged + 1
        if doWrite then fog:Destroy() end
      end
    end
    -- 仅当销毁了本视觉层 Fog 或 Lighting 下本无外部 Fog 时重置天空 AffectedByFog，避免误关独立大气雾的天空联动。
    if ownedFog or not fog then
      for _, child in ipairs(lighting:GetChildren()) do
        if is_sky_unit(child) and read_prop(child, "AffectedByFog") == true then
          stats.skyUpdated = stats.skyUpdated + 1
          if doWrite then write_prop(child, "AffectedByFog", false) end
        end
      end
    end
    sync_island_weeds(true, doWrite, false)
    sync_gate_shadows(true, doWrite, false)
    sync_water_and_shoals("rollback", doWrite, false)
    if doWrite and selection then selection:Set({}) end
    guard_core_scene(world, plan)
    return {
      string.format("mode=%s|scope=all|removed=%d|fog=%d|sky=%d|gates=%d|weeds=%d|water=%d|shoals=%d",
        mode, stats.removed, stats.fogChanged, stats.skyUpdated, stats.gateShadowChanged,
        stats.weedChanged, stats.waterChanged, stats.shoalChanged),
    }
  end

  local write = mode == "Apply"
  local check = mode == "Check"
  if not targetGroup then
    sync_water_and_shoals("apply", write, check)
    sync_fog_and_sky(write, check)
    sync_gate_shadows(false, write, check)
    sync_island_weeds(false, write, check)
  end
  sync_visual_layer(write, check)
  if write and selection then selection:Set({}) end
  guard_core_scene(world, plan)

  if mode == "Plan" then
    return {
      string.format("mode=Plan|create=%d|updated=%d|removed=%d|water=%d|shoals=%d|fog=%d|sky=%d|gates=%d|weeds=%d",
        stats.create, stats.updated, stats.removed, stats.waterChanged, stats.shoalChanged,
        stats.fogChanged, stats.skyUpdated, stats.gateShadowChanged, stats.weedChanged),
    }
  elseif mode == "Apply" then
    return {
      string.format("mode=Apply|batch=%s|created=%d|updated=%d|removed=%d|water=%d|shoals=%d|fog=%d|sky=%d|gates=%d|weeds=%d",
        activeBatch, stats.created, stats.updated, stats.removed, stats.waterChanged, stats.shoalChanged,
        stats.fogChanged, stats.skyUpdated, stats.gateShadowChanged, stats.weedChanged),
    }
  end
  return {
    string.format("mode=Check|items=%d|groups=%d|gates=%d|weeds=%d|arch_yaw=%d|fog=%s",
      #plan.items, #plan.groups, #plan.gateWalls, #plan.islandWeeds * 4, plan.archYawDeg, plan.fog.name),
  }
end

return visual
