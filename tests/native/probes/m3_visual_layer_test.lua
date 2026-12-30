local visual = require("tools.e2e.m3_visual_layer")
local m3 = require("tools.e2e.m3_scene")
local sea_map = require("common.domain.sea_map")
local vector = require("tests.support.ship_probe_fixture").vector
local fs = require("tests.support.fs_fixture")
local seam = require("tools.seam")

local function quaternion(x, y, z, w)
  return { x = x, y = y, z = z, w = w }
end

local function color3(r, g, b)
  return { r = r / 255, g = g / 255, b = b / 255 }
end

local function color4(r, g, b, a)
  return { r = r, g = g, b = b, a = a }
end

local function material_param()
  return {}
end

local function build_mock_editor()
  local function find_parent(parent, target)
    for _, child in ipairs(parent.children) do
      if child == target then return parent end
      local found = find_parent(child, target)
      if found then return found end
    end
  end

  local world
  local lighting_root
  local function make(parent, kind, name, props)
    local obj = {
      Name = name,
      kind = kind,
      children = {},
      props = props or {},
      attributes = {},
      position = vector(0, 0, 0),
      scale = vector(1, 1, 1),
      rotation = quaternion(0, 0, 0, 1),
    }
    if kind == "WorldUnit" or kind == "RenderUnit" or kind == "SpawnLocationUnit" or kind == "SkinUnit" then
      if obj.props.IsStaticOptimization == nil then
        obj.props.IsStaticOptimization = false
      end
    end
    if parent then table.insert(parent.children, obj) end
    function obj:GetUnitType() return self.kind end
    function obj:GetChildren() return self.children end
    function obj:GetDescendants()
      local list = {}
      for _, child in ipairs(self.children) do
        list[#list + 1] = child
        for _, item in ipairs(child:GetDescendants()) do list[#list + 1] = item end
      end
      return list
    end
    function obj:FindFirstChild(key)
      for _, child in ipairs(self.children) do
        if child.Name == key then return child end
      end
    end
    function obj:GetProperty(key)
      if key == "Scale" then return self.scale end
      if key == "Capacity" and self.kind == "SpawnLocationUnit" then return 1 end
      return self.props[key]
    end
    function obj:SetProperty(key, val)
      if key == "Scale" then
        self.scale = val
      else
        self.props[key] = val
      end
    end
    function obj:AddAttribute(key, val) self.attributes[key] = val end
    function obj:GetAttribute(key) return self.attributes[key] end
    function obj:RemoveAttribute(key) self.attributes[key] = nil end
    function obj:GetPosition() return self.position end
    function obj:SetPosition(p) self.position = p end
    function obj:GetRotation() return self.rotation end
    function obj:SetRotation(q) self.rotation = q end
    function obj:GetScale() return self.scale end
    function obj:SetScale(s) self.scale = s end
    function obj:SetParent(newParent)
      local old = find_parent(world, self) or (lighting_root and find_parent(lighting_root, self))
      if old then
        for i, child in ipairs(old.children) do
          if child == self then table.remove(old.children, i) break end
        end
      end
      if newParent then table.insert(newParent.children, self) end
    end
    function obj:Destroy()
      self.destroyed = true
      local old = find_parent(world, self) or (lighting_root and find_parent(lighting_root, self))
      if old then
        for i, child in ipairs(old.children) do
          if child == self then table.remove(old.children, i) break end
        end
      end
    end
    return obj
  end

  lighting_root = make(nil, "Lighting", "Lighting")
  lighting_root.FilmicTonemapEnabled = true
  lighting_root.Intensity = 1.60
  lighting_root.AmbientIntensity = 0.35
  local sky = make(lighting_root, "BaseSky", "DefaultSky", { AffectedByFog = false })

  world = make(nil, "World", "World")
  function world:CreateUnit(kind, opts)
    return make(self, kind, opts and opts.Name or kind)
  end

  local floor = make(world, "WorldUnit", "大地板", {
    PhysicsActive = false, CanCollide = false, CanTouch = false, CanQuery = false,
    CastShadow = false, ModelVisible = false, IsStaticOptimization = false,
  })
  floor:SetPosition(vector(-10.5, -10, 0))
  floor:AddAttribute("M3SceneRevision", "rev106")

  for _ = 1, 2 do
    make(world, "SpawnLocationUnit", "出生点", { CanQuery = false, IsStaticOptimization = false })
  end

  local water = make(world, "RenderUnit", "绕岛试航水面", {
    RenderMeshId = "official://mesh/250173",
    SkinId = "official://skin/250173_12",
    ModelAlpha = 1,
    ModelVisible = true,
    CastShadow = false,
    IsStaticOptimization = true,
  })
  water:SetPosition(vector(0, -1.995, 0))
  water:SetScale(vector(600, 4, 525))
  local waterSkin = make(water, "SkinUnit", "水体材质", {
    SkinId = "official://skin/250173_12",
    ModelColor1 = color3(8, 54, 96),
    ModelColor2 = color3(24, 134, 158),
    ModelColor3 = color3(142, 190, 245),
    ModelColor4 = color3(242, 248, 255),
    MaterialParam = {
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
    IsStaticOptimization = true,
  })

  local seaEnv = make(world, "Folder", "sea_environment")
  local bed = make(seaEnv, "RenderUnit", "seabed_deep", {
    RenderMeshId = "official://mesh/20201038",
    SkinId = "official://skin/20201038_0",
    ModelColor1 = color3(8, 24, 42),
    ModelAlpha = 1,
    ModelVisible = true,
    CastShadow = false,
    IsStaticOptimization = true,
  })
  bed:SetPosition(vector(0, -4.3, 0))
  bed:SetScale(vector(620, 0.5, 545))

  local islandShoals = {
    "shoal_island_ag5", "shoal_island_center", "shoal_island_northwest",
    "shoal_island_southwest", "shoal_island_southeast",
  }
  for _, name in ipairs(islandShoals) do
    make(seaEnv, "RenderUnit", name, {
      RenderMeshId = "official://mesh/59275",
      SkinId = "official://skin/59275_0",
      ModelColor1 = color3(162, 154, 118),
      ModelAlpha = 1,
      ModelVisible = true,
      CastShadow = false,
      IsStaticOptimization = true,
    })
  end
  for _, prefix in ipairs({ "shoal_harbor", "shoal_harbor_north", "shoal_harbor_south", "shoal_harbor_west" }) do
    for i = 1, 4 do
      make(seaEnv, "RenderUnit", prefix .. "_" .. i, {
        RenderMeshId = "official://mesh/59275",
        SkinId = "official://skin/59275_0",
        ModelColor1 = color3(150, 144, 112),
        ModelAlpha = 1,
        ModelVisible = true,
        CastShadow = false,
        IsStaticOptimization = true,
      })
    end
  end

  local map = sea_map.get_scene()
  local treeNames = {
    "01_棕榈树33", "05_棕榈树34_1", "10_棕榈树34", "05_棕榈树3205",
    "10_椰子树77", "12_棕榈树3204", "06_椰子树76", "09_椰子树78",
  }
  for _, island in ipairs(map.islands) do
    local root = make(world, "ModelUnit", island.name)
    if island ~= map.island then root:AddAttribute("M3SceneSite", island.id) end
    local ag5 = make(root, "ModelUnit", "AG5")
    local stems = make(root, "ModelUnit", "树干碰撞")
    local ag5Stems = make(ag5, "ModelUnit", "树干碰撞")
    for idx, tName in ipairs(treeNames) do
      local parent = idx <= 3 and root or ag5
      make(parent, "WorldUnit", tName, {
        PhysicsActive = false, CanCollide = false, CanQuery = false,
        ModelVisible = true, CastShadow = true, IsStaticOptimization = true,
      })
      local stemParent = idx <= 3 and stems or ag5Stems
      for seg = 1, 5 do
        make(stemParent, "WorldUnit", tName .. "_树干_" .. seg, {
          PhysicsActive = true, CanCollide = true, CanQuery = true,
          ModelVisible = false, IsStaticOptimization = true,
        })
      end
    end
    for r = 1, 4 do
      make(root, "WorldUnit", "0" .. r .. "_绿地岩石" .. r, {
        PhysicsActive = true, CanCollide = true, CanQuery = true, IsStaticOptimization = true,
      })
    end
    make(ag5, "WorldUnit", "05_海岛石头1", {
      PhysicsActive = true, CanCollide = true, CanQuery = true, IsStaticOptimization = true,
    })
    for _, name in ipairs({ "02_灌木0", "06_灌木1", "08_玫瑰花丛1", "11_三叶草0", "12_玫瑰花丛0" }) do
      make(root, "WorldUnit", name, {
        PhysicsActive = false, CanCollide = false, CanQuery = false,
        ModelVisible = true, CastShadow = true, IsStaticOptimization = true,
      })
    end
    for _, name in ipairs({ "03_高草丛643", "08_尖草丛142", "01_尖草丛143", "07_尖草丛139", "11_尖草丛141" }) do
      make(ag5, "WorldUnit", name, {
        PhysicsActive = false, CanCollide = false, CanQuery = false,
        ModelVisible = true, CastShadow = true, IsStaticOptimization = true,
      })
    end
    -- 补齐 AG5 后代数至 84，且保持每岛非碰撞装饰总数 = 23（8 树冠 + 5 根花草 + 10 AG5 花草）。
    for extra = 1, 5 do
      make(ag5, "WorldUnit", "ag5_decor_" .. extra, {
        PhysicsActive = false, CanCollide = false, CanQuery = false,
        ModelVisible = true, CastShadow = true, IsStaticOptimization = true,
      })
    end
    while #ag5:GetDescendants() < 84 do
      make(ag5, "Folder", "ag5_holder_" .. (#ag5:GetDescendants() + 1))
    end
  end

  for _, harbor in ipairs(map.harbors) do
    local port = make(world, "Folder", harbor.id)
    if harbor ~= map.harbor then port:AddAttribute("M3SceneSite", harbor.id) end
    for i, gate in ipairs(harbor.gates) do
      local reefName = harbor == map.harbor and ("AH9_" .. i) or (harbor.id .. "_reef_" .. i)
      local reef = make(port, "ModelUnit", reefName)
      local rockCount = i % 2 == 1 and 1 or 2
      for r = 1, rockCount do
        make(reef, "WorldUnit", reefName .. "_绿地岩石_" .. r, {
          PhysicsActive = true, CanCollide = true, CanQuery = true, IsStaticOptimization = true,
        })
      end
      for t = 1, 25 do
        make(reef, "WorldUnit", reefName .. "_树干_" .. t, {
          PhysicsActive = true, CanCollide = true, CanQuery = true,
          ModelVisible = false, IsStaticOptimization = true,
        })
      end
      for d = 1, 15 do
        make(reef, "WorldUnit", reefName .. "_decor_" .. d, {
          PhysicsActive = false, CanCollide = false, CanQuery = false,
          ModelVisible = true, IsStaticOptimization = true,
        })
      end
      make(port, "RenderUnit", gate.name, {
        RenderMeshId = "official://mesh/50258",
        SkinId = "official://skin/50258_0",
        ModelAlpha = 1,
        ModelVisible = true,
        CastShadow = true,
        IsStaticOptimization = true,
      })
    end
  end

  local services = {
    World = world,
    Lighting = lighting_root,
    Selection = { Set = function() end },
  }
  local editor = {
    GetService = function(_, name) return services[name] end,
  }
  return editor, {
    world = world,
    lighting = lighting_root,
    sky = sky,
    water = water,
    waterSkin = waterSkin,
    seaEnv = seaEnv,
    bed = bed,
    floor = floor,
  }
end

describe("M3 五岛四港视觉层规划与施工", function()
  it("plan 精确生成 493 件纯视觉规格、3 分组、32° 石拱、34 浮标与四港副色", function()
    local plan = visual.plan()
    assert.are.equal("sea_visual_layer", plan.rootName)
    assert.are.equal("sea_visual_layer", plan.owner)
    assert.are.equal("v1", plan.schema)
    assert.are.same({ "harbor_markers", "island_landmarks", "sea_boundaries" }, plan.groups)
    assert.are.equal(493, #plan.items)
    assert.are.equal(16, #plan.gateWalls)
    assert.are.equal(5, #plan.islandWeeds)

    local byGroup, byKey = {}, {}
    local forbidden = { "_树干_", "_绿地岩石", "_海岛石头", "出生点" }
    for _, item in ipairs(plan.items) do
      assert.is_nil(byKey[item.key], "重复 key " .. item.key)
      byKey[item.key] = item
      byGroup[item.group] = (byGroup[item.group] or 0) + 1
      for _, token in ipairs(forbidden) do
        assert.is_nil(item.name:find(token, 1, true), "命中禁用命名 " .. item.name)
      end
      local q = item.rot
      local qLen = math.sqrt(q[1]^2 + q[2]^2 + q[3]^2 + q[4]^2)
      assert.is_near(1, qLen, 1e-5)
    end
    assert.are.equal(352, byGroup.harbor_markers)
    assert.are.equal(5, byGroup.island_landmarks)
    assert.are.equal(136, byGroup.sea_boundaries)

    -- 校验 32° 中央石拱 5 块精确坐标与高度系数
    local nw = assert(byKey["island_landmarks/island_center_arch/center_arch_pillar_nw"])
    assert.is_near(2.292, nw.pos[1], 0.002)
    assert.is_near(-0.800, nw.pos[2], 0.002)
    assert.is_near(3.673, nw.pos[3], 0.002)
    assert.is_near(1.2500, nw.scale[2], 0.001)
    local se = assert(byKey["island_landmarks/island_center_arch/center_arch_pillar_se"])
    assert.is_near(-2.292, se.pos[1], 0.002)
    assert.is_near(-3.673, se.pos[3], 0.002)
    local crest = assert(byKey["island_landmarks/island_center_arch/center_arch_crest"])
    assert.is_near(0.271, crest.pos[1], 0.002)
    assert.is_near(12.115, crest.pos[2], 0.002)
    assert.is_near(0.512, crest.pos[3], 0.002)

    -- 校验四港 CB_accent 方位副色与灯柱中心距 24.80 m
    local eastFlagA = assert(byKey["harbor_markers/harbor_east/gate_1_pillar_a/harbor_east_gate_1_pillar_a_flag"])
    assert.are.same({ 248, 192, 68 }, eastFlagA.color)
    local northRing = assert(byKey["harbor_markers/harbor_north/gate_1_pillar_a/harbor_north_gate_1_pillar_a_ring"])
    assert.are.same({ 96, 188, 255 }, northRing.color)
    local southRing = assert(byKey["harbor_markers/harbor_south/gate_1_pillar_a/harbor_south_gate_1_pillar_a_ring"])
    assert.are.same({ 244, 132, 74 }, southRing.color)
    local westRing = assert(byKey["harbor_markers/harbor_west/gate_1_pillar_a/harbor_west_gate_1_pillar_a_ring"])
    assert.are.same({ 76, 206, 150 }, westRing.color)

    local postA = assert(byKey["harbor_markers/harbor_east/gate_1_pillar_a/harbor_east_gate_1_pillar_a_post"])
    local postB = assert(byKey["harbor_markers/harbor_east/gate_1_pillar_b/harbor_east_gate_1_pillar_b_post"])
    local dist = math.sqrt((postB.pos[1] - postA.pos[1])^2 + (postB.pos[3] - postA.pos[3])^2)
    assert.is_near(24.80, dist, 1e-4)

    -- 校验收瘦边界浮标（34 枚，底径 1.5 m，水上高 2.7 m）
    local cornerBase = assert(byKey["sea_boundaries/buoy_corner_ne/buoy_corner_ne_base"])
    assert.are.same({ 297, -0.35, 259.5 }, cornerBase.pos)
    assert.are.same({ 0.50, 0.35, 0.50 }, cornerBase.scale)
    local cornerBulb = assert(byKey["sea_boundaries/buoy_corner_ne/buoy_corner_ne_bulb"])
    assert.are.same({ 297, 2.43, 259.5 }, cornerBulb.pos)
    assert.are.same({ 0.14, 0.14, 0.14 }, cornerBulb.scale)
  end)

  it("Plan 零写入，Apply 幂等二次零漂移，双桶静态优化与 Check 全绿", function()
    local editor, env = build_mock_editor()
    local plan = visual.plan()
    local beforeRoots = #env.world:GetChildren()

    local planRows = visual.run(editor, vector, quaternion, color3, color4, material_param, plan, "Plan", "b1")
    local planText = table.concat(planRows, "~")
    assert.matches("mode=Plan", planText, 1, true)
    assert.matches("create=493", planText, 1, true)
    assert.are.equal(beforeRoots, #env.world:GetChildren())
    assert.is_nil(env.world:FindFirstChild("sea_visual_layer"))
    assert.are.equal(600, env.water:GetScale().x)

    -- 首次 Apply
    local apply1 = table.concat(
      visual.run(editor, vector, quaternion, color3, color4, material_param, plan, "Apply", "b1"), "~")
    assert.matches("mode=Apply", apply1, 1, true)
    assert.matches("created=493", apply1, 1, true)
    assert.matches("removed=0", apply1, 1, true)
    assert.matches("fog=1", apply1, 1, true)
    assert.are.equal(beforeRoots + 1, #env.world:GetChildren())
    assert.are.equal(1000, env.water:GetScale().x)
    assert.are.equal(1000, env.water:GetScale().z)
    assert.are.equal(1000, env.bed:GetScale().x)
    assert.are.equal(1000, env.bed:GetScale().z)
    assert.is_true(env.sky:GetProperty("AffectedByFog"))

    -- 校验 VisualLayerBatch 同时写入根容器、全部 95 分组与全部 493 叶件
    local vlRoot = env.world:FindFirstChild("sea_visual_layer")
    assert.are.equal("v1", vlRoot:GetAttribute("VisualLayerSchema"))
    assert.are.equal("b1", vlRoot:GetAttribute("VisualLayerBatch"))
    local checkedFolders, checkedLeaves = 0, 0
    for _, desc in ipairs(vlRoot:GetDescendants()) do
      local kind = desc:GetUnitType()
      if kind == "Folder" then
        checkedFolders = checkedFolders + 1
        assert.are.equal("b1", desc:GetAttribute("VisualLayerBatch"), desc.Name)
      elseif kind == "RenderUnit" then
        checkedLeaves = checkedLeaves + 1
        assert.are.equal("b1", desc:GetAttribute("VisualLayerBatch"), desc.Name)
      end
    end
    assert.are.equal(#plan.folders, checkedFolders)
    assert.are.equal(493, checkedLeaves)

    -- 校验 plan.water 与 m1_scene.WATER_CONTRACT 单一真源严格一致
    local m1_scene = require("tools.e2e.m1_scene")
    assert.are.same(m1_scene.WATER_CONTRACT.materialParam, plan.water.apply.materialParam)
    assert.are.same(m1_scene.WATER_CONTRACT.materialCheckKeys, plan.water.checkKeys)
    assert.are.same(m1_scene.WATER_CONTRACT.colors, plan.water.apply.colors)

    local fog = env.lighting:FindFirstChild("sea_atmospheric_fog")
    assert.is_not_nil(fog)
    assert.is_true(fog:GetProperty("Enabled"))
    assert.is_near(6.0, fog:GetProperty("AtmosphericDensity"), 1e-6)
    assert.is_near(150.0, fog:GetProperty("AtmosphericStartDistance"), 1e-6)
    assert.is_near(480.0, fog:GetProperty("AtmosphericEndDistance"), 1e-6)

    -- 20 株碎花草纯隐藏不删除，40 树冠仍可见，每岛 AG5 后代 = 84
    for _, islandSpec in ipairs(plan.islandWeeds) do
      local root = env.world:FindFirstChild(islandSpec.root)
      local ag5 = root:FindFirstChild("AG5")
      assert.are.equal(84, #ag5:GetDescendants())
      for _, name in ipairs(islandSpec.weeds) do
        local u = root:FindFirstChild(name)
        assert.is_not_nil(u)
        assert.is_false(u:GetProperty("ModelVisible"))
        assert.is_false(u:GetProperty("CastShadow"))
        assert.is_true(u:GetProperty("IsStaticOptimization"))
      end
      for _, name in ipairs(islandSpec.ag5Weeds) do
        local u = ag5:FindFirstChild(name)
        assert.is_not_nil(u)
        assert.is_false(u:GetProperty("ModelVisible"))
        assert.is_false(u:GetProperty("CastShadow"))
      end
      for idx, crownName in ipairs(islandSpec.crowns) do
        local parent = idx <= 3 and root or ag5
        assert.is_true(parent:FindFirstChild(crownName):GetProperty("ModelVisible"))
      end
    end

    -- 二次 Apply 严格幂等零漂移
    local apply2 = table.concat(
      visual.run(editor, vector, quaternion, color3, color4, material_param, plan, "Apply", "b1"), "~")
    assert.matches("created=0", apply2, 1, true)
    assert.matches("updated=0", apply2, 1, true)
    assert.matches("removed=0", apply2, 1, true)
    assert.matches("fog=0", apply2, 1, true)

    -- Check 只读校验通过
    local checkText = table.concat(
      visual.run(editor, vector, quaternion, color3, color4, material_param, plan, "Check", "b1", { batchExplicit = true }), "~")
    assert.matches("mode=Check", checkText, 1, true)
    assert.matches("items=493", checkText, 1, true)

    -- 联动 m3_scene 双桶静态优化 CheckAll 校验全绿（核心桶 394 + 649 + 2，视觉层 493/493）
    local m3Plan = m3.plan()
    local staticText = table.concat(m3.static_optimize(env.world, m3Plan, "CheckAll"), "~")
    assert.are.equal(
      "All|visual=394|obstacles=649|spawns=2|spawn_query=0|floor_static=false|visual_layer=493/493",
      staticText
    )

    -- 归属清理必须显式传 allowDelete=true，缺省拒绝删除；外来件继续拒绝
    local boundaries = vlRoot:FindFirstChild("sea_boundaries")
    local obsolete = env.world:CreateUnit("RenderUnit", { Name = "old_buoy" })
    obsolete:SetParent(boundaries)
    obsolete:AddAttribute("VisualLayerOwner", "sea_visual_layer")
    obsolete:AddAttribute("VisualLayerKey", "sea_boundaries/old_buoy")
    obsolete:AddAttribute("VisualLayerBatch", "b1")
    local okDel, errDel = pcall(visual.run, editor, vector, quaternion, color3, color4, material_param, plan, "Apply", "b1")
    assert.is_false(okDel)
    assert.matches("AllowDelete", tostring(errDel), 1, true)
    assert.is_nil(obsolete.destroyed)

    local apply3 = table.concat(
      visual.run(editor, vector, quaternion, color3, color4, material_param, plan, "Apply", "b1", { allowDelete = true }), "~")
    assert.matches("removed=1", apply3, 1, true)
    assert.is_true(obsolete.destroyed)

    local foreign = env.world:CreateUnit("RenderUnit", { Name = "foreign_prop" })
    foreign:SetParent(boundaries)
    assert.has_error(function()
      visual.run(editor, vector, quaternion, color3, color4, material_param, plan, "Apply", "b1", { allowDelete = true })
    end, "视觉层存在无归属外来对象 sea_visual_layer/sea_boundaries/foreign_prop")
    foreign:Destroy()
  end)

  it("Check 拒绝 Water-B 全 16 项参数、Schema/Batch 与任意漂移，Rollback 守卫删除且支持分批/分组回滚", function()
    local editor, env = build_mock_editor()
    local plan = visual.plan()
    visual.run(editor, vector, quaternion, color3, color4, material_param, plan, "Apply", "b2")

    -- 校验新增补齐的 5 项 Water-B 数值参数与 MaterialEnableRipples 漂移均被拒绝
    local mp = env.waterSkin:GetProperty("MaterialParam")
    for _, drift in ipairs({
      { "MaterialReflectScope", 0.65, 0.48 },
      { "MaterialFoamSpeed", 2.4, 2.0 },
      { "MaterialFoamEmis", 0.10, 0.04 },
      { "MaterialEdgeWeaken", 0.50, 0.65 },
      { "MaterialEdgeWidth", 0.45, 0.58 },
      { "MaterialEnableRipples", true, false },
    }) do
      mp[drift[1]] = drift[2]
      assert.has_error(function()
        visual.run(editor, vector, quaternion, color3, color4, material_param, plan, "Check", "b2")
      end, "水体材质参数不符 " .. drift[1] .. "=" .. tostring(drift[2]))
      mp[drift[1]] = drift[3]
    end

    -- Schema 与 Batch 校验拒绝缺失与不匹配
    local vlRoot = env.world:FindFirstChild("sea_visual_layer")
    vlRoot:AddAttribute("VisualLayerSchema", "v0")
    assert.has_error(function()
      visual.run(editor, vector, quaternion, color3, color4, material_param, plan, "Check", "b2")
    end, "VisualLayerSchema 不符 v0")
    vlRoot:AddAttribute("VisualLayerSchema", "v1")

    assert.has_error(function()
      visual.run(editor, vector, quaternion, color3, color4, material_param, plan, "Check", "wrong-batch", { batchExplicit = true })
    end, "VisualLayerBatch 不符 sea_visual_layer=b2")

    local arch = vlRoot:FindFirstChild("island_landmarks"):FindFirstChild("island_center_arch")
    local pillar = arch:FindFirstChild("center_arch_pillar_nw")
    pillar:RemoveAttribute("VisualLayerBatch")
    assert.has_error(function()
      visual.run(editor, vector, quaternion, color3, color4, material_param, plan, "Check", "b2")
    end, "缺少 VisualLayerBatch sea_visual_layer/island_landmarks/island_center_arch/center_arch_pillar_nw")
    pillar:AddAttribute("VisualLayerBatch", "b2")

    -- 篡改校验拒绝
    local gate1 = env.world:FindFirstChild("harbor_east"):FindFirstChild("harbor_east_gate_1")
    gate1:SetProperty("CastShadow", true)
    assert.has_error(function()
      visual.run(editor, vector, quaternion, color3, color4, material_param, plan, "Check", "b2")
    end)
    gate1:SetProperty("CastShadow", false)

    pillar:SetProperty("IsStaticOptimization", false)
    assert.has_error(function()
      visual.run(editor, vector, quaternion, color3, color4, material_param, plan, "Check", "b2")
    end)
    pillar:SetProperty("IsStaticOptimization", true)

    -- Rollback 未传 allowDelete=true 拒绝删除；RollbackPlan 只读零写入
    assert.has_error(function()
      visual.run(editor, vector, quaternion, color3, color4, material_param, plan, "Rollback", "b2")
    end, "执行 Rollback 删除视觉层节点须同时传 -AllowDelete")
    assert.is_not_nil(env.world:FindFirstChild("sea_visual_layer"))

    local rbPlan = table.concat(
      visual.run(editor, vector, quaternion, color3, color4, material_param, plan, "RollbackPlan", "b2"), "~")
    assert.matches("mode=RollbackPlan", rbPlan, 1, true)
    assert.is_not_nil(env.world:FindFirstChild("sea_visual_layer"))
    assert.are.equal(1000, env.water:GetScale().x)

    -- 整棵回滚显式传入不匹配 Batch 拒绝误删
    assert.has_error(function()
      visual.run(editor, vector, quaternion, color3, color4, material_param, plan, "Rollback", "other-batch",
        { batchExplicit = true, allowDelete = true })
    end, "视觉层批次不匹配，拒绝回滚（当前=b2，指定=other-batch）")
    assert.is_not_nil(env.world:FindFirstChild("sea_visual_layer"))

    -- 分组局部回滚：只删 sea_boundaries，保留其余分组及水体/浅滩/雾/碎花草/门墙阴影
    local partialGroup = table.concat(
      visual.run(editor, vector, quaternion, color3, color4, material_param, plan, "Rollback", "b2",
        { group = "sea_boundaries", allowDelete = true }), "~")
    assert.matches("scope=group:sea_boundaries", partialGroup, 1, true)
    assert.is_not_nil(env.world:FindFirstChild("sea_visual_layer"))
    assert.is_nil(vlRoot:FindFirstChild("sea_boundaries"))
    assert.is_not_nil(vlRoot:FindFirstChild("harbor_markers"))
    assert.is_not_nil(vlRoot:FindFirstChild("island_landmarks"))
    assert.are.equal(1000, env.water:GetScale().x)
    assert.is_not_nil(env.lighting:FindFirstChild("sea_atmospheric_fog"))
    assert.is_false(gate1:GetProperty("CastShadow"))

    -- 局部补建 sea_boundaries 为新批次 b3，再按 -Batch b3 局部回滚仅删 b3 不影响 b2 与环境
    local partialApply = table.concat(
      visual.run(editor, vector, quaternion, color3, color4, material_param, plan, "Apply", "b3",
        { group = "sea_boundaries", batchExplicit = true }), "~")
    assert.matches("created=136", partialApply, 1, true)
    assert.is_not_nil(vlRoot:FindFirstChild("sea_boundaries"))
    assert.are.equal("b3", vlRoot:FindFirstChild("sea_boundaries"):GetAttribute("VisualLayerBatch"))
    assert.are.equal("b2", vlRoot:GetAttribute("VisualLayerBatch"))

    local partialBatch = table.concat(
      visual.run(editor, vector, quaternion, color3, color4, material_param, plan, "Rollback", "b3",
        { batchExplicit = true, allowDelete = true }), "~")
    assert.matches("scope=batch:b3", partialBatch, 1, true)
    assert.is_not_nil(env.world:FindFirstChild("sea_visual_layer"))
    assert.is_nil(vlRoot:FindFirstChild("sea_boundaries"))
    assert.is_not_nil(vlRoot:FindFirstChild("harbor_markers"))
    assert.is_not_nil(vlRoot:FindFirstChild("island_landmarks"))
    assert.are.equal(1000, env.water:GetScale().x)
    assert.is_not_nil(env.lighting:FindFirstChild("sea_atmospheric_fog"))

    -- 补全回 b2 后校验混入出生点与无归属拒绝回滚
    visual.run(editor, vector, quaternion, color3, color4, material_param, plan, "Apply", "b2")
    local badSpawn = env.world:CreateUnit("SpawnLocationUnit", { Name = "误入出生点" })
    badSpawn:SetParent(vlRoot)
    assert.has_error(function()
      visual.run(editor, vector, quaternion, color3, color4, material_param, plan, "Rollback", "b2", { allowDelete = true })
    end, "视觉层禁止包含出生点")
    badSpawn:Destroy()

    vlRoot:RemoveAttribute("VisualLayerOwner")
    assert.has_error(function()
      visual.run(editor, vector, quaternion, color3, color4, material_param, plan, "Rollback", "b2", { allowDelete = true })
    end, "视觉层容器缺少归属 sea_visual_layer")
    vlRoot:AddAttribute("VisualLayerOwner", "sea_visual_layer")

    -- 外部归属的同名 Fog 在整棵回滚中不被误删，且不误关天空 AffectedByFog
    local fog = env.lighting:FindFirstChild("sea_atmospheric_fog")
    fog:AddAttribute("VisualLayerOwner", "other_owner")
    local rbForeignFog = table.concat(
      visual.run(editor, vector, quaternion, color3, color4, material_param, plan, "Rollback", "b2",
        { batchExplicit = true, allowDelete = true }), "~")
    assert.matches("fog=0", rbForeignFog, 1, true)
    assert.matches("sky=0", rbForeignFog, 1, true)
    assert.is_not_nil(env.lighting:FindFirstChild("sea_atmospheric_fog"))
    assert.is_true(env.sky:GetProperty("AffectedByFog"))

    -- 恢复视觉层归属后，正常整棵 Rollback 无痕恢复
    fog:AddAttribute("VisualLayerOwner", "sea_visual_layer")
    visual.run(editor, vector, quaternion, color3, color4, material_param, plan, "Apply", "b2")
    local rbText = table.concat(
      visual.run(editor, vector, quaternion, color3, color4, material_param, plan, "Rollback", "b2",
        { batchExplicit = true, allowDelete = true }), "~")
    assert.matches("mode=Rollback", rbText, 1, true)
    assert.is_nil(env.world:FindFirstChild("sea_visual_layer"))
    assert.is_nil(env.lighting:FindFirstChild("sea_atmospheric_fog"))
    assert.is_false(env.sky:GetProperty("AffectedByFog"))
    assert.are.equal(600, env.water:GetScale().x)
    assert.are.equal(525, env.water:GetScale().z)
    assert.are.equal(620, env.bed:GetScale().x)
    assert.are.equal(545, env.bed:GetScale().z)
    assert.is_near(0.38, env.waterSkin:GetProperty("MaterialParam").MaterialDepthScale, 1e-6)
    assert.is_true(gate1:GetProperty("CastShadow"))
    local rose = env.world:FindFirstChild("海岛2"):FindFirstChild("08_玫瑰花丛1")
    assert.is_true(rose:GetProperty("ModelVisible"))
    assert.is_true(rose:GetProperty("CastShadow"))
    local shoal = env.seaEnv:FindFirstChild("shoal_island_ag5")
    assert.is_near(162 / 255, shoal:GetProperty("ModelColor1").r, 1e-3)
  end)

  it("m3_visual_layer.ps1 强制 -Apply/-AllowDelete 守卫、透传 -EditorInstance 且 Verify 必比 fogState", function()
    local dir = fs.temp_dir()
    local ok, err = pcall(function()
      local workspace = dir .. "/workspace"
      fs.mkdirp(workspace)
      fs.write_file(workspace .. "/eggy.json", '{"projectID":"test-map"}')
      local fake = dir .. "/fake_cli.lua"
      fs.write_file(fake, [=[
local args = { ... }
local logPath = os.getenv("VL_FAKE_LOG")
local fogState = os.getenv("VL_FAKE_FOG") or "fog_count=1~sea_atmospheric_fog|enabled=true|density=6|start=150|end=480"
local cmd, file, instance
for i = 1, #args do
  if args[i] == "--file" then file = args[i + 1] end
  if args[i] == "--editor-instance" then instance = args[i + 1] end
  if args[i] == "status" or args[i] == "map" or args[i] == "exec" then cmd = args[i] end
end
local function log_line(line)
  if not logPath then return end
  local f = assert(io.open(logPath, "a"))
  f:write(line, "\n")
  f:close()
end
if cmd == "status" then
  log_line("status:" .. tostring(instance))
  print('{"success":true,"map_id":"test-map","map_name":"\\u767e\\u4eba\\u6d77\\u6218\\u5927\\u4e71\\u6597","is_se_mode":true,"edit_mode":true,"in_game_runtime":false,"editor_state":"idle"}')
  os.exit(0)
elseif cmd == "map" then
  print('{"success":true,"dirty":false}')
  os.exit(0)
end
local h = assert(io.open(file, "rb"))
local body = h:read("*a")
h:close()
if body:find("fog_count=", 1, true) then
  log_line("fog:" .. tostring(instance))
  print('{"success":true,"execution_mode":"sync_eval","result_truncated":false,"result":"' .. fogState .. '"}')
  os.exit(0)
end
if body:find("local run = (function()", 1, true) then
  local m1mode = body:match('return run%(editor,.-, "([^"]+)", %[%[')
  log_line("m1:" .. tostring(m1mode) .. ":" .. tostring(instance))
  if m1mode == "roots" then
    print('{"success":true,"execution_mode":"sync_eval","result_truncated":false,"result":"Folder|sea_visual_layer"}')
  elseif m1mode == "prefabs" then
    local p = {}
    for i = 1, 92 do p[i] = "map://p" .. i .. "|p" .. i end
    print('{"success":true,"execution_mode":"sync_eval","result_truncated":false,"result":"' .. table.concat(p, "~") .. '"}')
  elseif m1mode == "poses" then
    print('{"success":true,"execution_mode":"sync_eval","result_truncated":false,"result":"island|0,0,0"}')
  elseif m1mode and m1mode:match("^objects%d+$") then
    print('{"success":true,"execution_mode":"sync_eval","result_truncated":false,"result":"1~Folder|sea_visual_layer"}')
  else
    print('{"success":true,"execution_mode":"sync_eval","result_truncated":false,"result":"check_ok"}')
  end
  os.exit(0)
end
if body:find("scene.check(", 1, true) or body:find("scene.inspect(", 1, true) then
  local m3mode = body:match('local requireStatic = "([^"]+)"')
  log_line("m3:" .. tostring(m3mode) .. ":" .. tostring(instance))
  if m3mode == "Sites" then
    local s = {}
    for i = 1, 7 do s[i] = "s" .. i .. "|owned" end
    print('{"success":true,"execution_mode":"sync_eval","result_truncated":false,"result":"' .. table.concat(s, "~") .. '"}')
  else
    print('{"success":true,"execution_mode":"sync_eval","result_truncated":false,"result":"m3_ok"}')
  end
  os.exit(0)
end
local mode = body:match('MaterialParam%.New, plan, "([^"]+)",')
log_line("visual:" .. tostring(mode) .. ":" .. tostring(instance))
print('{"success":true,"execution_mode":"sync_eval","result_truncated":false,"result":"mode=' .. tostring(mode) .. '|ok=true"}')
]=])
      local cli = dir .. "/editor.cmd"
      fs.write_file(cli, '@echo off\r\nlua "' .. fake .. '" %*\r\n')
      local out = dir .. "/out"
      local log = dir .. "/calls.log"
      local env = { EGGY_WORKSPACE = workspace, VL_FAKE_LOG = log }

      -- 1) 缺省 Plan 零写入
      local code, output = seam.capture({
        argv = { "pwsh", "-NoProfile", "-File", "tools/e2e/m3_visual_layer.ps1",
          "-OutDir", out, "-CliPath", cli },
        cwd = fs.repo_root(),
        env = env,
      })
      assert.are.equal(0, code, output)
      assert.matches("visual:Plan:", fs.slurp(log) or "", 1, true)

      -- 2) -Action Apply 省略 -Apply 强制退化为只读 Plan
      os.remove(log)
      local codeNoApply, outNoApply = seam.capture({
        argv = { "pwsh", "-NoProfile", "-File", "tools/e2e/m3_visual_layer.ps1",
          "-Action", "Apply", "-OutDir", out, "-CliPath", cli },
        cwd = fs.repo_root(),
        env = env,
      })
      assert.are.equal(0, codeNoApply, outNoApply)
      assert.matches("visual:Plan:", fs.slurp(log) or "", 1, true)
      assert.is_nil((fs.slurp(log) or ""):find("visual:Apply:", 1, true))

      -- 3) -Rollback -AllowDelete 省略 -Apply 退化为只读 RollbackPlan 绝不写入
      os.remove(log)
      local codeRbNoApply, outRbNoApply = seam.capture({
        argv = { "pwsh", "-NoProfile", "-File", "tools/e2e/m3_visual_layer.ps1",
          "-Rollback", "-AllowDelete", "-OutDir", out, "-CliPath", cli },
        cwd = fs.repo_root(),
        env = env,
      })
      assert.are.equal(0, codeRbNoApply, outRbNoApply)
      assert.matches("visual:RollbackPlan:", fs.slurp(log) or "", 1, true)
      assert.is_nil((fs.slurp(log) or ""):find("visual:Rollback:", 1, true))

      -- 4) -Action Rollback -Apply 缺 -AllowDelete 被拒绝
      os.remove(log)
      local rbCode, rbOutput = seam.capture({
        argv = { "pwsh", "-NoProfile", "-File", "tools/e2e/m3_visual_layer.ps1",
          "-Action", "Rollback", "-Apply", "-OutDir", out, "-CliPath", cli },
        cwd = fs.repo_root(),
        env = env,
      })
      assert.not_equal(0, rbCode, rbOutput)
      assert.matches("AllowDelete", rbOutput, 1, true)

      -- 5) Snapshot + Verify 透传自定义 -EditorInstance，且 fogState 漂移导致 Verify 失败
      os.remove(log)
      local snapCode, snapOut = seam.capture({
        argv = { "pwsh", "-NoProfile", "-File", "tools/e2e/m3_visual_layer.ps1",
          "-Action", "Snapshot", "-EditorInstance", "19858", "-OutDir", out, "-CliPath", cli },
        cwd = fs.repo_root(),
        env = env,
      })
      assert.are.equal(0, snapCode, snapOut)
      local snapLog = fs.slurp(log) or ""
      assert.matches("m1:check:19858", snapLog, 1, true)
      assert.matches("m3:Check:19858", snapLog, 1, true)

      local verifyOkCode, verifyOkOut = seam.capture({
        argv = { "pwsh", "-NoProfile", "-File", "tools/e2e/m3_visual_layer.ps1",
          "-Action", "Verify", "-EditorInstance", "19858", "-OutDir", out, "-CliPath", cli },
        cwd = fs.repo_root(),
        env = env,
      })
      assert.are.equal(0, verifyOkCode, verifyOkOut)
      assert.matches("fogState=0", verifyOkOut, 1, true)

      local verifyFailCode, verifyFailOut = seam.capture({
        argv = { "pwsh", "-NoProfile", "-File", "tools/e2e/m3_visual_layer.ps1",
          "-Action", "Verify", "-EditorInstance", "19858", "-OutDir", out, "-CliPath", cli },
        cwd = fs.repo_root(),
        env = { EGGY_WORKSPACE = workspace, VL_FAKE_LOG = log, VL_FAKE_FOG = "fog_count=0" },
      })
      assert.not_equal(0, verifyFailCode, verifyFailOut)
      assert.matches("fogState", verifyFailOut, 1, true)
    end)
    fs.rmrf(dir)
    assert.is_true(ok, tostring(err))
  end)
end)
