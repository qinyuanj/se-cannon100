local scene = require("tools.e2e.m3_scene")
local fs = require("tests.support.fs_fixture")
local seam = require("tools.seam")

local function install_attributes(unit)
  function unit:AddAttribute(key, value) self.props[key] = value end
  function unit:GetAttribute(key) return self.props[key] end
  function unit:RemoveAttribute(key) self.props[key] = nil end
end

local vector3 = require("tests.support.ship_probe_fixture").vector

local function current_world()
  local run, _, _, _, env = require("tests.support.scene_editor_fixture")()
  run("berths")
  local sea = env.world:FindFirstChild("sea_environment")
  for _, source in ipairs(sea:GetChildren()) do
    function source:Clone(position, rotation, scale)
      local copy = env.world:CreateUnit("RenderUnit", { Name = self.Name })
      install_attributes(copy)
      function copy.SetName(obj, name) obj.Name = name end
      for key, value in pairs(self.props) do copy:SetProperty(key, value) end
      copy:SetPosition(position)
      copy:SetRotation(rotation)
      copy:SetScale(scale)
      return copy
    end
  end
  local floor = env.world:CreateUnit("WorldUnit", { Name = "大地板" })
  install_attributes(floor)
  floor:SetPosition(vector3(-10.5, -2, 0))
  floor:SetProperty("ModelVisible", false)
  floor:SetProperty("CanQuery", false)
  for _, key in ipairs({ "PhysicsActive", "CanCollide", "CanTouch", "CastShadow" }) do
    floor:SetProperty(key, true)
  end
  for _, site in ipairs(scene.plan().sites) do
    if site.gates then
      local port = env.world:CreateUnit("Folder", { Name = site.id })
      install_attributes(port)
      if not site.sample then port:AddAttribute("M3SceneSite", site.id) end
      for i, gate in ipairs(site.gates) do
        local function place(kind, name, x, y, z)
          local part = env.world:CreateUnit(kind, { Name = name })
          part:SetParent(port)
          part:SetPosition(vector3(site.center.x + x, y, site.center.z + z))
          return part
        end
        local x, z = (i == 1 or i == 4) and -1 or 1, i <= 2 and 1 or -1
        local reef = place("ModelUnit", (site.sample and "AH9_" or site.id .. "_reef_") .. i,
          i % 2 == 0 and x * 27 or 0, 0, i % 2 == 1 and z * 27 or 0)
        reef:SetProperty("Scale", 0.45)
        reef:SetRotation(setmetatable({}, { __mul = function(_, v) return v * z end }))
        local wall = place("RenderUnit", gate.name, x * 18, 3.2, z * 18)
        wall:SetProperty("ModelVisible", true)
        wall:SetProperty("RenderMeshId", "official://mesh/50258")
        wall:SetScale(vector3(2.545584, 1, 0.32))
        wall:SetRotation(setmetatable({}, { __mul = function(_, v)
          return vector3(z * v.x / math.sqrt(2), v.z, -x * v.x / math.sqrt(2))
        end }))
      end
    end
  end
  return env.world, floor, sea, run
end

local function repair(world)
  local plan = scene.plan()
  scene.repair(world, vector3, plan, "Floor", "本批")
  for i = 1, 2 do scene.repair(world, vector3, plan, "Shoals", "本批", i) end
  scene.repair(world, vector3, plan, "Walls", "本批")
end

local function static_world()
  local vector = require("tests.support.ship_probe_fixture").vector
  local function find_parent(parent, target)
    for _, child in ipairs(parent.children) do
      if child == target then return parent end
      local found = find_parent(child, target)
      if found then return found end
    end
  end
  local world
  local function make(parent, kind, name, props)
    local obj = {
      Name = name, kind = kind, children = {}, props = props or {},
      attributes = {},
      position = vector(), scale = vector(1, 1, 1), rotation = { x = 0, y = 0, z = 0, w = 1 },
    }
    if kind == "WorldUnit" or kind == "RenderUnit" or kind == "SpawnLocationUnit" or kind == "SkinUnit" then
      obj.props.IsStaticOptimization = false
    end
    if parent then table.insert(parent.children, obj) end
    function obj:GetUnitType() return self.kind end
    function obj:GetChildren() return self.children end
    function obj:GetDescendants()
      local values = {}
      for _, child in ipairs(self.children) do
        values[#values + 1] = child
        for _, item in ipairs(child:GetDescendants()) do values[#values + 1] = item end
      end
      return values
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
    function obj:AddAttribute(key, value) self.attributes[key] = value end
    function obj:GetAttribute(key) return self.attributes[key] end
    function obj:SetProperty(key, value)
      if key ~= "IsStaticOptimization" then
        self.props[key] = value
        return
      end
      if value == true then
        local function down(unit, isRoot)
          if unit.props.IsStaticOptimization ~= nil and (isRoot or not unit.skipParentCascade) then
            unit.props.IsStaticOptimization = true
          end
          for _, child in ipairs(unit.children) do down(child, false) end
        end
        down(self, true)
      else
        local unit = self
        while unit do
          if unit.props.IsStaticOptimization ~= nil then unit.props.IsStaticOptimization = false end
          unit = find_parent(world, unit)
        end
      end
    end
    function obj:SetParent(newParent)
      local old = find_parent(world, self)
      if old then
        for i, child in ipairs(old.children) do
          if child == self then table.remove(old.children, i) break end
        end
      end
      if newParent then table.insert(newParent.children, self) end
    end
    return obj
  end

  world = make(nil, "World", "World")
  function world:CreateUnit(kind, opts)
    return make(self, kind, opts and opts.Name or kind)
  end
  make(world, "Script", "__GlobalTriggerSystem__")
  make(world, "Script", "__OfficialPackageReferenceBootstrap__")
  local meta = { visual = {}, obstacles = {}, spawns = {}, containers = {} }
  meta.floor = make(world, "WorldUnit", "大地板", {
    PhysicsActive = false, CanCollide = false, CanTouch = false, CanQuery = false,
    CastShadow = false, ModelVisible = false,
  })
  for i = 1, 2 do
    meta.spawns[i] = make(world, "SpawnLocationUnit", "出生点", { CanQuery = true })
  end
  local sea = make(world, "Folder", "sea_environment")
  for i = 1, 22 do
    meta.visual[#meta.visual + 1] = make(sea, "RenderUnit", "sea_render_" .. i, {
      PhysicsActive = nil, CanCollide = nil, CanQuery = nil, ModelVisible = true,
    })
  end
  meta.water = make(world, "RenderUnit", "绕岛试航水面", { ModelVisible = true })
  meta.visual[#meta.visual + 1] = meta.water
  meta.skin = make(meta.water, "SkinUnit", "水体材质", { SkinId = "official://skin/250173_12" })
  meta.skin.skipParentCascade = true

  local plan = scene.plan()
  for _, site in ipairs(plan.sites) do
    if site.gates then
      local root = make(world, "Folder", site.root)
      if not site.sample then root:AddAttribute("M3SceneSite", site.id) end
      local body = make(root, "ModelUnit", site.id .. "_body")
      meta.containers[#meta.containers + 1] = root
      meta.containers[#meta.containers + 1] = body
      for i = 1, 60 do
        meta.visual[#meta.visual + 1] = make(body, "WorldUnit", site.id .. "_decor_" .. i, {
          PhysicsActive = false, CanCollide = false, CanQuery = false,
        })
      end
      for i = 1, 6 do
        meta.obstacles[#meta.obstacles + 1] = make(body, "WorldUnit", site.id .. "_rock_" .. i, {
          PhysicsActive = true, CanCollide = true, CanQuery = true,
        })
      end
      for i = 1, 100 do
        meta.obstacles[#meta.obstacles + 1] = make(body, "WorldUnit", site.id .. "_trunk_" .. i, {
          PhysicsActive = true, CanCollide = true, CanQuery = true, ModelVisible = false,
        })
      end
      for _, gate in ipairs(site.gates) do
        local wall = make(root, "RenderUnit", gate.name, { ModelVisible = true })
        meta.visual[#meta.visual + 1] = wall
      end
    else
      local root = make(world, "ModelUnit", site.root)
      if not site.sample then root:AddAttribute("M3SceneSite", site.id) end
      local body = make(root, "ModelUnit", site.id .. "_body")
      meta.containers[#meta.containers + 1] = root
      meta.containers[#meta.containers + 1] = body
      for i = 1, 23 do
        meta.visual[#meta.visual + 1] = make(body, "WorldUnit", site.id .. "_decor_" .. i, {
          PhysicsActive = false, CanCollide = false, CanQuery = false,
        })
      end
      for i = 1, 5 do
        meta.obstacles[#meta.obstacles + 1] = make(body, "WorldUnit", site.id .. "_rock_" .. i, {
          PhysicsActive = true, CanCollide = true, CanQuery = true,
        })
      end
      for i = 1, 40 do
        meta.obstacles[#meta.obstacles + 1] = make(body, "WorldUnit", site.id .. "_trunk_" .. i, {
          PhysicsActive = true, CanCollide = true, CanQuery = true, ModelVisible = false,
        })
      end
    end
  end
  return world, meta, plan
end

local function all_static(units, expected)
  for _, unit in ipairs(units) do
    assert.are.equal(expected, unit:GetProperty("IsStaticOptimization"), unit.Name)
  end
end

local function static_row(world, plan, mode)
  return table.concat(scene.static_optimize(world, plan, mode), "~")
end

describe("五岛四港现图修订", function()
  it("M1 样板检查接受修订后的环境数量，仍逐件检查原浅滩", function()
    local world, _, sea, run = current_world()
    world:FindFirstChild("海岛2"):SetPosition(vector3(150, 0, 150))
    repair(world)
    sea:FindFirstChild("shoal_harbor_3"):SetProperty("CastShadow", true)
    assert.has_error(function() run("check", nil, nil, scene) end, "浅滩配置异常 shoal_harbor_3")
  end)

  it("现图首次预演列出改动，半批中断重跑可继续，回退预演只列本批", function()
    local world, floor, sea = current_world()
    local plan = scene.plan()
    local function preview(mode)
      return table.concat(scene.repair(world, vector3, plan, mode, "本批"), "~")
    end
    assert.matches("shoals=+16 walls=16", preview("Plan"), 1, true)
    scene.repair(world, vector3, plan, "Floor", "本批")
    scene.repair(world, vector3, plan, "Shoals", "本批", 1)
    assert.matches("shoals=-8 walls=0", preview("UndoPlan"), 1, true)
    assert.are.equal(14, #sea:GetChildren())
    assert.has_error(function() scene.repair(world, vector3, plan, "Rollback", "另批") end)
    local wall = world:FindFirstChild("harbor_south"):FindFirstChild("harbor_south_gate_3")
    wall.interrupt = true
    assert.has_error(function() repair(world) end, "模拟中断")
    wall.interrupt = false
    repair(world)
    assert.matches("shoals=+0 walls=0", preview("Plan"), 1, true)
    assert.matches("shoals=-16 walls=16", preview("UndoPlan"), 1, true)
    assert.are.equal(-10, floor:GetPosition().y)
  end)

  it("Check 以保存的批次重查全图，拒绝缺件、非纯渲染、地板复燃和墙礁偏移", function()
    local world, floor, sea = current_world()
    local function check()
      return table.concat(scene.repair(world, vector3, scene.plan(), "Check", "本批"), "~")
    end
    assert.has_error(check)
    repair(world)
    assert.matches("shoals=21 walls=16", check(), 1, true)
    local function changed(unit, key, value)
      local old = unit:GetProperty(key)
      unit:SetProperty(key, value)
      assert.has_error(check)
      unit:SetProperty(key, old)
    end
    changed(floor, "CastShadow", true)
    changed(sea:FindFirstChild("seabed_deep"), "PhysicsActive", true)
    changed(sea:FindFirstChild("shoal_harbor_4"), "BodyType", 1)
    local copy = sea:FindFirstChild("shoal_harbor_west_1")
    changed(copy, "CanTouch", true)
    changed(copy, "SkinId", "异色")
    changed(copy, "ModelColor1", { r = 0, g = 0, b = 0 })
    changed(world:FindFirstChild("harbor_east"):FindFirstChild("AH9_3"), "Scale", 0.5)
    changed(world:FindFirstChild("harbor_north"):FindFirstChild("harbor_north_gate_2"), "Scale", vector3(2.545584, 1, 0.32))
    copy:Destroy()
    assert.has_error(check)
  end)

  it("回退先核对全批归属与子树，仅删除本批浅滩并恢复原图开关和墙位", function()
    local world, floor, sea = current_world()
    local plan = scene.plan()
    local east = world:FindFirstChild("harbor_east"):FindFirstChild("harbor_east_gate_1")
    local function rollback() scene.repair(world, vector3, plan, "Rollback", "本批") end
    repair(world)
    local last = sea:FindFirstChild("shoal_harbor_west_4")
    last:SetProperty("M3SceneShoal", "外来")
    assert.has_error(rollback)
    last:SetProperty("M3SceneShoal", "本批")
    local foreign = world:CreateUnit("Folder", { Name = "外来子件" })
    foreign:SetParent(last)
    assert.has_error(rollback)
    assert.are.equal(22, #sea:GetChildren())
    assert.is_false(floor:GetProperty("CanTouch"))
    assert.is_near(2.745584, east:GetScale().x, 1e-6)
    foreign:Destroy()
    rollback()
    assert.are.equal(6, #sea:GetChildren())
    assert.is_truthy(sea:FindFirstChild("shoal_island_ag5"))
    assert.is_nil(floor:GetAttribute("M3SceneRevision"))
    assert.are.same(vector3(-10.5, -2, 0), floor:GetPosition())
    for _, key in ipairs({ "PhysicsActive", "CanCollide", "CanTouch", "CastShadow" }) do
      assert.is_true(floor:GetProperty(key), key)
    end
    assert.are.same(vector3(169.5, 3.2, 18), east:GetPosition())
    assert.is_near(2.545584, east:GetScale().x, 1e-6)
  end)

  it("四港 16 扇墙只向单岩端延长 2，水线、另一端、旋转和环礁原位保留", function()
    local world = current_world()
    local plan = scene.plan()
    local original = {}
    for _, site in ipairs(plan.sites) do
      if site.gates then
        for _, u in ipairs(world:FindFirstChild(site.id):GetChildren()) do
          original[u] = { u:GetPosition(), u:GetRotation(), u:GetProperty("Scale") }
        end
      end
    end
    repair(world)
    repair(world)
    local count = 0
    for _, site in ipairs(plan.sites) do
      if site.gates then
        local port = world:FindFirstChild(site.id)
        for i, gate in ipairs(site.gates) do
          local wall = port:FindFirstChild(gate.name)
          local p, s = wall:GetPosition(), wall:GetScale()
          local axis = wall:GetRotation() * vector3(1, 0, 0)
          assert.are.equal(original[wall][2], wall:GetRotation())
          assert.is_near(27.455844, s.x * 10, 1e-5)
          assert.is_near(6.4, s.z * 20, 1e-5)
          assert.is_near(0, p.y - s.z * 10, 1e-5)
          local endA, endB = p - axis * (s.x * 5), p + axis * (s.x * 5)
          local extraA, extraB = i % 2 == 0 and 2 or 0, i % 2 == 1 and 2 or 0
          for _, key in ipairs({ "x", "z" }) do
            assert.is_near(gate.a[key] - extraA * axis[key], endA[key], 1e-5)
            assert.is_near(gate.b[key] + extraB * axis[key], endB[key], 1e-5)
          end
          local reef = port:FindFirstChild((site.sample and "AH9_" or site.id .. "_reef_") .. i)
          assert.are.same(original[reef], { reef:GetPosition(), reef:GetRotation(), reef:GetProperty("Scale") })
          count = count + 1
        end
      end
    end
    assert.are.equal(16, count)
  end)

  it("按东北岛和东港浅滩规格补齐 4 岛 12 礁，分批重跑仍为 22 个纯渲染件", function()
    local world, _, sea = current_world()
    local plan = scene.plan()
    scene.repair(world, vector3, plan, "Floor", "本批")
    assert.are.equal(6, #sea:GetChildren())
    for _ = 1, 2 do
      scene.repair(world, vector3, plan, "Shoals", "本批", 1)
      scene.repair(world, vector3, plan, "Shoals", "本批", 2)
      assert.are.equal(22, #sea:GetChildren())
      local function shoal(name, x, z, scale)
        local u = assert(sea:FindFirstChild("shoal_" .. name))
        assert.are.equal("RenderUnit", u:GetUnitType())
        assert.are.equal("本批", u:GetAttribute("M3SceneShoal"))
        assert.are.same(vector3(x, -3.9, z), u:GetPosition())
        assert.are.same(scale, u:GetScale())
        assert.are.equal("official://mesh/59275", u:GetProperty("RenderMeshId"))
        assert.are.equal("official://skin/59275_0", u:GetProperty("SkinId"))
        assert.is_false(u:GetProperty("CastShadow"))
        assert.is_nil(u:GetProperty("PhysicsActive"))
      end
      local island = vector3(14.667, 2.067, 14.667)
      shoal("island_center", 0, 0, island)
      shoal("island_northwest", -150, 150, island)
      shoal("island_southwest", -150, -150, island)
      shoal("island_southeast", 150, -150, island)
      local reef = vector3(10, 2.033, 10)
      for _, port in ipairs({ { "north", 0, 187.5 }, { "south", 0, -187.5 }, { "west", -187.5, 0 } }) do
        local prefix = "harbor_" .. port[1]
        shoal(prefix .. "_1", port[2], port[3] + 27, reef)
        shoal(prefix .. "_2", port[2] + 27, port[3], reef)
        shoal(prefix .. "_3", port[2], port[3] - 27, reef)
        shoal(prefix .. "_4", port[2] - 27, port[3], reef)
      end
    end
  end)

  it("浅滩归属写入失败时不会挂入无主正式件，重跑仍可补齐全部浅滩", function()
    local world, _, sea = current_world()
    local plan = scene.plan()
    scene.repair(world, vector3, plan, "Floor", "本批")
    local injected = true
    for _, source in ipairs(sea:GetChildren()) do
      if source.Name:match("^shoal_") then
        local clone = source.Clone
        function source:Clone(...)
          local copy = clone(self, ...)
          local add = copy.AddAttribute
          function copy.AddAttribute(unit, key, value)
            if injected and key == "M3SceneShoal" then
              injected = false
              error("模拟浅滩归属写入失败")
            end
            return add(unit, key, value)
          end
          return copy
        end
      end
    end
    assert.has_error(function() scene.repair(world, vector3, plan, "Shoals", "本批", 1) end,
      "模拟浅滩归属写入失败")
    assert.are.equal(6, #sea:GetChildren())
    scene.repair(world, vector3, plan, "Shoals", "本批", 1)
    scene.repair(world, vector3, plan, "Shoals", "本批", 2)
    assert.are.equal(22, #sea:GetChildren())
    for _, child in ipairs(sea:GetChildren()) do
      if child.Name:match("^shoal_(island_(center|northwest|southwest|southeast)|harbor_(north|south|west)_[1-4])$") then
        assert.are.equal("本批", child:GetAttribute("M3SceneShoal"), child.Name)
      end
    end
  end)

  it("预演保留原图，消雷仅下沉原地板并关闭阻挡、触碰和投影，重跑零漂移", function()
    local world, floor = current_world()
    local plan = scene.plan()
    local roots = #world:GetChildren()
    scene.repair(world, vector3, plan, "Plan")
    assert.is_true(floor:GetProperty("PhysicsActive"))
    assert.are.equal(-2, floor:GetPosition().y)
    for _ = 1, 2 do
      scene.repair(world, vector3, plan, "Floor", "本批")
      assert.are.equal(roots, #world:GetChildren())
      assert.are.equal(floor, world:FindFirstChild("大地板"))
      assert.are.same(vector3(-10.5, -10, 0), floor:GetPosition())
      for _, key in ipairs({ "PhysicsActive", "CanCollide", "CanTouch", "CastShadow", "CanQuery", "ModelVisible" }) do
        assert.is_false(floor:GetProperty(key), key)
      end
    end
  end)
end)

describe("M3 编辑态布景", function()
  it("保留东港和海岛2，四岛三港各建一个独立根，朝门心驶向目标岛外水域", function()
    local plan = scene.plan()
    local names = {}
    for _, site in ipairs(plan.sites) do
      if not site.sample then names[#names + 1] = site.root end
    end
    assert.are.same({
      "中央宝箱岛", "左上宝箱岛", "左下宝箱岛", "右下宝箱岛",
      "harbor_north", "harbor_south", "harbor_west",
    }, names)
    assert.are.equal(20, #plan.routes)
    local first = plan.routes[1]
    assert.are.equal("north_to_center", first.id)
    assert.are.equal("harbor_north_gate_3", first.gate)
    assert.are.same({ x = 18, z = 169.5 }, first.middle)
    assert.is_near(36, math.sqrt(first.stop.x ^ 2 + first.stop.z ^ 2), 1e-6)
    assert.is_near(8.526171, plan.widthRequired, 1e-6)
    assert.is_near(12.647142, plan.sweepWidth, 1e-6)
  end)

  it("计划只报缺失，既有样板、重名和无归属的同名根均不允许写入，复跑复用已建根", function()
    local _, _, _, _, env = require("tests.support.scene_editor_fixture")()
    local world = env.world
    local plan = scene.plan()
    local site = plan.sites[1]
    local original = #world:GetChildren()
    assert.are.equal("missing", scene.inspect(world, site))
    assert.are.equal(original, #world:GetChildren())
    assert.are.equal("sample", scene.inspect(world, plan.sites[3]))
    local foreign = world:CreateUnit("ModelUnit", { Name = site.root })
    assert.has_error(function() scene.inspect(world, site) end, "同名根没有本单归属 中央宝箱岛")
    assert.is_nil(foreign.destroyed)
    function foreign:GetAttribute(key)
      if key == "M3SceneSite" then return "island_center" end
    end
    assert.are.equal("owned", scene.inspect(world, site))
    world:CreateUnit("Folder", { Name = site.root })
    assert.has_error(function() scene.inspect(world, site) end, "重复或类型不符 中央宝箱岛")
  end)

  it("港口建到一半只补后续单件，再次执行不新增，样板不参加落位", function()
    local _, _, _, _, env = require("tests.support.scene_editor_fixture")()
    local world = env.world
    local vector = require("tests.support.ship_probe_fixture").vector
    local create = world.CreateUnit
    function world:CreateUnit(kind, args)
      local unit = create(self, kind, args)
      install_attributes(unit)
      return unit
    end
    local plan = scene.plan()
    local north, east = plan.sites[6], plan.sites[9]
    local sample = world:CreateUnit("Folder", { Name = east.root })
    local interrupted = true
    for i = 1, 4 do
      for _, kind in ipairs({ "ModelUnit", "RenderUnit" }) do
        local name = kind == "ModelUnit" and "AH9_" .. i or east.gates[i].name
        local source = world:CreateUnit(kind, { Name = name })
        source:SetParent(sample)
        source:SetPosition(vector(187.5, 0, 0))
        if kind == "RenderUnit" then
          source:SetRotation({ x = -0.653281, y = 0.270598, z = 0.270598, w = 0.653281 })
        end
        function source:Clone(p)
          if interrupted and name == "AH9_3" then error("模拟中断") end
          local copy = world:CreateUnit(kind, { Name = name })
          function copy.SetName(obj, label) obj.Name = label end
          copy:SetPosition(p)
          return copy
        end
      end
    end
    assert.has_error(function() scene.place(world, vector, east) end, "禁止写入样板 harbor_east")
    assert.has_error(function() scene.place(world, vector, north) end, "模拟中断")
    local root = world:FindFirstChild("harbor_north")
    assert.are.equal(4, #root:GetChildren())
    local first = root:FindFirstChild("harbor_north_gate_1")
    interrupted = false
    assert.are.equal(4, scene.place(world, vector, north))
    assert.are.equal(0, scene.place(world, vector, north))
    assert.are.equal(8, #root:GetChildren())
    assert.are.equal(first, root:FindFirstChild("harbor_north_gate_1"))
    assert.are.equal(187.5, first:GetPosition().z)
    assert.are.equal(8, #sample:GetChildren())
    local expected = sample:FindFirstChild("harbor_east_gate_1"):GetRotation()
    assert.are.same(expected, first:GetRotation())
    first:SetRotation({ x = -0.707, y = 0, z = 0, w = 0.707 })
    assert.are.equal(0, scene.place(world, vector, north))
    assert.are.same(expected, first:GetRotation())
  end)

  it("航路检查沿全段扣掉碰撞范围和船体，半途出现障碍可定位，终点以外不误挡", function()
    local route = scene.plan().routes[1]
    local box = { name = "中途树干", x = 9, z = 178.5, halfX = 0.5, halfZ = 0.5 }
    local gap, name = scene.route_clearance(route, { box }, 2)
    assert.is_true(gap < 0)
    assert.are.equal("中途树干", name)
    box.x, box.z = 0, 0
    assert.is_true(scene.route_clearance(route, { box }, 2) > 33)
    box.x, box.z = 18, 169.5
    assert.is_true(scene.route_clearance(route, { box }, 2) < 0)
  end)

  it("16 门以 sweep16 运行态实测基线判断双船，并从当前碰撞盒输出 OBB 诊断", function()
    local plan = scene.plan()
    local count = 0
    for _, site in ipairs(plan.sites) do
      for i, gate in ipairs(site.gates or {}) do
        local left = { { x = gate.a.x, z = gate.a.z, halfX = 5.443, halfZ = 5.443 } }
        local right = { { x = gate.b.x, z = gate.b.z, halfX = 5.443, halfZ = 5.443 } }
        local row = scene.gate_report(gate, left, right, plan)
        assert.matches("obb=10.06", row, 1, true)
        local obbLeft, obbRight = row:match("obb_left=([%-%d%.]+) obb_right=([%-%d%.]+)")
        local obb = row:match("obb=([%-%d%.]+)")
        assert.is_not_nil(obbLeft, row)
        assert.is_not_nil(obbRight, row)
        assert.is_near(tonumber(obbLeft) + tonumber(obbRight), tonumber(obb), 1e-5)
        assert.is_near(tonumber(obb), 10.06072, 1e-5)
        assert.matches("required=12.647", row, 1, true)
        if i == 2 or i == 4 then
          assert.matches("physical=20.123..20.410 sweep=17.803 centers=12.079 left=4.655 right=7.424", row, 1, true)
          assert.has_error(function() scene.gate_report(gate, left, right, { widthRequired = 8.526, sweepWidth = 17.804 }) end)
        else
          assert.matches("physical=22.800 sweep=19.944 centers=14.220", row, 1, true)
          assert.has_error(function() scene.gate_report(gate, left, right, { widthRequired = 8.526, sweepWidth = 19.945 }) end)
        end
        count = count + 1
      end
    end
    assert.are.equal(16, count)
  end)

  it("窄 OBB 只输出左右和总宽诊断，双船通行只拒绝高于运行态实测 sweep 的要求", function()
    local gate = { name = "试验门_2", a = { x = -12, z = 0 }, b = { x = 12, z = 0 } }
    local left = { { x = -8, z = 0, halfX = 3, halfZ = 1 } }
    local right = { { x = 8, z = 0, halfX = 2, halfZ = 1 } }
    local a, b, total = scene.gate_clearance(gate, left, right)
    assert.are.same({ 5, 6, 11 }, { a, b, total })
    left[1].halfX = 4
    a, b, total = scene.gate_clearance(gate, left, right)
    assert.are.same({ 4, 6, 10 }, { a, b, total })
    local plan = { widthRequired = 99, sweepWidth = 17.803 }
    local row = scene.gate_report(gate, left, right, plan)
    assert.matches("^试验门_2|obb=10%.00000 obb_left=4%.00000 obb_right=6%.00000", row)
    assert.matches("sweep=17.803 centers=12.079 left=4.655 right=7.424", row, 1, true)
    plan.sweepWidth = 17.804
    local ok, err = pcall(scene.gate_report, gate, left, right, plan)
    assert.is_false(ok)
    assert.matches("双船扫球净宽不足 试验门_2|", err, 1, true)
    assert.matches("required=17.804", err, 1, true)
  end)

  it("拒绝无效碰撞体、关闭查询的岩石及误挡的花草，保留五段树干的独立读数", function()
    local vector = require("tests.support.ship_probe_fixture").vector
    local props = { BodyType = 1, PhysicsActive = true, CanCollide = true, CanQuery = true,
      ModelVisible = false, PhysicsMeshId = "official://mesh/50354", Size = vector(1, 2, 1) }
    local unit = { Name = "椰树_树干_1" }
    function unit:GetProperty(key) return props[key] end
    function unit:GetPosition() return vector(0, 1, 2) end
    function unit:GetRotation() return setmetatable({}, { __mul = function(_, v) return v end }) end
    local volume = 2
    local debugService = {
      GetUnitCollisionExtent = function() return { 1, 2, 1 } end,
      GetUnitCollisionVolume = function() return volume end,
    }
    local box = scene.collision(unit, debugService, vector)
    assert.are.equal(2, box.y)
    assert.are.equal(0.5, box.halfX)
    volume = 0
    assert.has_error(function() scene.collision(unit, debugService, vector) end)
    volume, unit.Name, props.CanQuery = 2, "15_海岛石头123", false
    assert.has_error(function() scene.collision(unit, debugService, vector) end)
    unit.Name, props.CanQuery = "高草丛", true
    assert.has_error(function() scene.collision(unit, debugService, vector) end)
    props.PhysicsActive, props.CanQuery, props.CanCollide = false, false, false
    assert.is_nil(scene.collision(unit, debugService, vector))
  end)

  it("复测岛上三个炮口，树干圆柱贴边按炮弹半径扣减，越过树梢时不误判", function()
    local plan = scene.plan()
    local tree = {
      base = { x = 0, y = 0, z = 0 }, axis = { x = 0, y = 1, z = 0 },
      length = 10, radius = 0.4, name = "试射树干",
    }
    local a, b = { x = -10, y = 0, z = 0.6 }, { x = 10, y = 1.2, z = 0.6 }
    local gap, name = scene.shot_clearance(a, b, { tree }, plan)
    assert.is_near(0.1, gap, 1e-6)
    assert.are.equal(tree.name, name)
    tree.base.z = a.z
    assert.is_true(scene.shot_clearance(a, b, { tree }, plan) < 0)
    tree.length = 1
    assert.is_true(scene.shot_clearance(a, b, { tree }, plan) > 2)
  end)

  it("岛克隆显式传入样板的姿态与统一缩放，复跑只保留第一次创建的根", function()
    local _, _, _, _, env = require("tests.support.scene_editor_fixture")()
    local world, root = env.world, env.root
    local vector = require("tests.support.ship_probe_fixture").vector
    local site = scene.plan().sites[1]
    root:SetProperty("Scale", 1)
    function root:Clone(position, rotation, scale)
      assert.are.equal(self:GetRotation(), rotation)
      assert.are.equal(1, scale.x)
      local copy = world:CreateUnit("ModelUnit", { Name = self.Name })
      copy:SetPosition(position)
      function copy.SetName(obj, label) obj.Name = label end
      install_attributes(copy)
      return copy
    end
    assert.are.equal(1, scene.place(world, vector, site))
    assert.are.equal(0, scene.place(world, vector, site))
    assert.are.equal(0, world:FindFirstChild(site.root):GetPosition().x)
  end)

  it("试射位沿岩岸包围盒的角点测净距，岩石的本地长轴随朝向旋转", function()
    local vector = require("tests.support.ship_probe_fixture").vector
    local unit = { Name = "01_绿地岩石" }
    local props = { BodyType = 1, PhysicsActive = true, CanCollide = true, CanQuery = true,
      PhysicsMeshId = "official://mesh/250170" }
    function unit:GetProperty(key) return props[key] end
    function unit:GetPosition() return vector(0, 0, 0) end
    function unit:GetRotation()
      return setmetatable({}, { __mul = function(_, v) return vector(v.z, v.y, -v.x) end })
    end
    local box = scene.collision(unit, {
      GetUnitCollisionExtent = function() return { 8, 2, 2 } end,
      GetUnitCollisionVolume = function() return 20 end,
    }, vector)
    assert.are.equal(4, box.halfZ)
    assert.are.equal(1, box.halfX)
    local gap = scene.point_clearance({ x = 4, z = 8 }, { box }, 2)
    assert.is_near(3, gap, 1e-6)
    assert.is_true(scene.point_clearance({ x = 0, z = 4.5 }, { box }, 2) < 0)
  end)
end)

describe("M3 两阶段静态优化", function()
  it("第一阶段只开启 394 个纯视觉节点，逐项回读并阻止父级级联误开障碍与出生点", function()
    local world, meta, plan = static_world()
    assert.are.equal(394, #meta.visual)
    assert.are.equal(649, #meta.obstacles)
    assert.are.equal(2, #meta.spawns)
    assert.are.equal(
      "Visual|targets=394|pending=394|obstacles=0|spawn_query=2|floor_static=false",
      static_row(world, plan, "PlanVisual")
    )
    all_static(meta.visual, false)
    all_static(meta.obstacles, false)
    assert.is_true(meta.spawns[1]:GetProperty("CanQuery"))

    assert.are.equal(
      "Visual|targets=394|written=394|skins=1|static=394|obstacles=0|spawn_query=0|floor_static=false",
      static_row(world, plan, "ApplyVisual")
    )
    all_static(meta.visual, true)
    all_static(meta.obstacles, false)
    assert.is_true(meta.skin:GetProperty("IsStaticOptimization"))
    for _, spawn in ipairs(meta.spawns) do
      assert.is_false(spawn:GetProperty("IsStaticOptimization"))
      assert.is_false(spawn:GetProperty("CanQuery"))
    end
    assert.is_false(meta.floor:GetProperty("IsStaticOptimization"))
    for _, container in ipairs(meta.containers) do
      assert.is_nil(container:GetProperty("IsStaticOptimization"))
    end
    assert.are.equal(
      "Visual|targets=394|static=394|obstacles=0|spawn_query=0|floor_static=false",
      static_row(world, plan, "CheckVisual")
    )
    assert.are.equal(
      "Visual|targets=394|written=0|skins=0|static=394|obstacles=0|spawn_query=0|floor_static=false",
      static_row(world, plan, "ApplyVisual")
    )
  end)

  it("第二阶段逐项开启 649 个障碍且不翻转视觉与出生点，两阶段重跑零漂移", function()
    local world, meta, plan = static_world()
    assert.are.equal(
      "Obstacles|targets=649|pending=649|visual=0|spawn_query=2|floor_static=false",
      static_row(world, plan, "PlanObstacles")
    )
    static_row(world, plan, "ApplyVisual")
    assert.are.equal(
      "Obstacles|targets=649|written=649|static=649|visual=394|spawn_query=0|floor_static=false",
      static_row(world, plan, "ApplyObstacles")
    )
    all_static(meta.visual, true)
    all_static(meta.obstacles, true)
    for _, spawn in ipairs(meta.spawns) do
      assert.is_false(spawn:GetProperty("IsStaticOptimization"))
      assert.is_false(spawn:GetProperty("CanQuery"))
    end
    assert.is_false(meta.floor:GetProperty("IsStaticOptimization"))
    assert.are.equal(
      "All|visual=394|obstacles=649|spawns=2|spawn_query=0|floor_static=false",
      static_row(world, plan, "CheckAll")
    )
    assert.are.equal(
      "Obstacles|targets=649|written=0|static=649|visual=394|spawn_query=0|floor_static=false",
      static_row(world, plan, "ApplyObstacles")
    )
    assert.are.equal(
      "Visual|targets=394|written=0|skins=0|static=394|obstacles=649|spawn_query=0|floor_static=false",
      static_row(world, plan, "ApplyVisual")
    )
    assert.are.equal(
      "Visual|targets=394|static=394|obstacles=649|spawn_query=0|floor_static=false",
      static_row(world, plan, "CheckVisual")
    )
    assert.are.equal(
      "Obstacles|targets=649|static=649|visual=394|spawn_query=0|floor_static=false",
      static_row(world, plan, "CheckObstacles")
    )
  end)

  it("第二阶段前置条件失败时先拒绝，出生点查询与 649 个障碍保持原值", function()
    local function assert_untouched(world, meta, plan, mode, message)
      assert.has_error(function() static_row(world, plan, mode) end, message)
      for _, spawn in ipairs(meta.spawns) do
        assert.is_true(spawn:GetProperty("CanQuery"))
      end
      all_static(meta.obstacles, false)
    end

    local world, meta, plan = static_world()
    assert_untouched(world, meta, plan, "ApplyObstacles", "须先完成第一阶段 0/394")

    world, meta, plan = static_world()
    static_row(world, plan, "ApplyVisual")
    meta.skin.props.IsStaticOptimization = false
    for _, spawn in ipairs(meta.spawns) do spawn:SetProperty("CanQuery", true) end
    assert_untouched(world, meta, plan, "ApplyObstacles", "水体材质 皮肤未随视觉件静态优化")

    world, meta, plan = static_world()
    static_row(world, plan, "ApplyVisual")
    meta.floor:SetProperty("IsStaticOptimization", true)
    for _, spawn in ipairs(meta.spawns) do spawn:SetProperty("CanQuery", true) end
    assert_untouched(world, meta, plan, "ApplyObstacles", "大地板不在静态优化白名单")
  end)

  it("跨阶段父子关系在写入前拒绝，出生点黑名单在任意阶段重跑后修复并保持", function()
    local world, meta, plan = static_world()
    meta.obstacles[1]:SetParent(meta.visual[1])
    assert.has_error(function() static_row(world, plan, "ApplyVisual") end)
    all_static(meta.visual, false)
    all_static(meta.obstacles, false)
    assert.is_true(meta.spawns[1]:GetProperty("CanQuery"))

    local clean, clean_meta, clean_plan = static_world()
    static_row(clean, clean_plan, "ApplyVisual")
    static_row(clean, clean_plan, "ApplyObstacles")
    clean_meta.spawns[1]:SetProperty("IsStaticOptimization", true)
    clean_meta.spawns[1]:SetProperty("CanQuery", true)
    assert.has_error(function() static_row(clean, clean_plan, "CheckAll") end)
    assert.are.equal(
      "Obstacles|targets=649|written=0|static=649|visual=394|spawn_query=0|floor_static=false",
      static_row(clean, clean_plan, "ApplyObstacles")
    )
    assert.is_false(clean_meta.spawns[1]:GetProperty("IsStaticOptimization"))
    assert.is_false(clean_meta.spawns[1]:GetProperty("CanQuery"))

    local extra = clean:CreateUnit("SpawnLocationUnit", { Name = "出生点" })
    assert(extra)
    extra:SetProperty("CanQuery", false)
    assert.has_error(function() static_row(clean, clean_plan, "PlanVisual") end, "出生点数量异常 3")
  end)

  it("回退必须先第二阶段再第一阶段，保留出生点守卫且可再次启用", function()
    local world, meta, plan = static_world()
    static_row(world, plan, "ApplyVisual")
    static_row(world, plan, "ApplyObstacles")
    assert.has_error(function() static_row(world, plan, "RollbackVisual") end, "须先回退第二阶段")
    assert.are.equal(
      "Obstacles|targets=649|cleared=649|static=0|visual=394|spawn_query=0|floor_static=false",
      static_row(world, plan, "RollbackObstacles")
    )
    all_static(meta.visual, true)
    all_static(meta.obstacles, false)
    assert.is_true(meta.skin:GetProperty("IsStaticOptimization"))
    assert.are.equal(
      "Visual|targets=394|cleared=394|static=0|obstacles=0|spawn_query=0|floor_static=false",
      static_row(world, plan, "RollbackVisual")
    )
    all_static(meta.visual, false)
    all_static(meta.obstacles, false)
    assert.is_false(meta.skin:GetProperty("IsStaticOptimization"))
    for _, spawn in ipairs(meta.spawns) do
      assert.is_false(spawn:GetProperty("IsStaticOptimization"))
      assert.is_false(spawn:GetProperty("CanQuery"))
    end
    assert.are.equal(
      "Visual|targets=394|written=394|skins=1|static=394|obstacles=0|spawn_query=0|floor_static=false",
      static_row(world, plan, "ApplyVisual")
    )
  end)

  it("CheckAll 拒绝漏开、误开及出生点查询或地板静态标记", function()
    local world, meta, plan = static_world()
    static_row(world, plan, "ApplyVisual")
    static_row(world, plan, "ApplyObstacles")
    meta.visual[1].props.IsStaticOptimization = false
    assert.has_error(function() static_row(world, plan, "CheckAll") end)
    meta.visual[1].props.IsStaticOptimization = true
    meta.obstacles[1].props.IsStaticOptimization = false
    assert.has_error(function() static_row(world, plan, "CheckAll") end)
    meta.obstacles[1].props.IsStaticOptimization = true
    meta.spawns[1].props.CanQuery = true
    assert.has_error(function() static_row(world, plan, "CheckAll") end)
    static_row(world, plan, "ApplyObstacles")
    meta.floor.props.IsStaticOptimization = true
    assert.has_error(function() static_row(world, plan, "CheckAll") end)
  end)

  it("存在合法 sea_visual_layer 时启用双桶静态优化，核心桶 394+649+2 不变且扩展桶全量回读", function()
    local world, meta, plan = static_world()
    local vlRoot = world:CreateUnit("Folder", { Name = "sea_visual_layer" })
    vlRoot:AddAttribute("VisualLayerOwner", "sea_visual_layer")
    local markers = world:CreateUnit("Folder", { Name = "harbor_markers" })
    markers:SetParent(vlRoot)
    local boundaries = world:CreateUnit("Folder", { Name = "sea_boundaries" })
    boundaries:SetParent(vlRoot)
    local vlUnits = {}
    for i = 1, 3 do
      local unit = world:CreateUnit("RenderUnit", { Name = "marker_" .. i })
      unit:SetParent(markers)
      unit:SetProperty("CastShadow", false)
      unit:SetProperty("ModelVisible", true)
      vlUnits[#vlUnits + 1] = unit
    end
    local vlSkin = world:CreateUnit("SkinUnit", { Name = "marker_skin" })
    vlSkin:SetParent(vlUnits[1])
    vlSkin.skipParentCascade = true
    local buoy = world:CreateUnit("RenderUnit", { Name = "buoy_1" })
    buoy:SetParent(boundaries)
    buoy:SetProperty("CastShadow", false)
    buoy:SetProperty("ModelVisible", true)
    vlUnits[#vlUnits + 1] = buoy

    assert.are.equal(
      "Visual|targets=394|pending=394|obstacles=0|spawn_query=2|floor_static=false|visual_layer_targets=4|visual_layer_pending=4",
      static_row(world, plan, "PlanVisual")
    )
    assert.are.equal(
      "Visual|targets=394|written=394|skins=2|static=394|obstacles=0|spawn_query=0|floor_static=false|visual_layer_targets=4|visual_layer_written=4|visual_layer=4",
      static_row(world, plan, "ApplyVisual")
    )
    all_static(meta.visual, true)
    all_static(vlUnits, true)
    assert.is_true(vlSkin:GetProperty("IsStaticOptimization"))
    all_static(meta.obstacles, false)

    -- 扩展桶漏开任一叶节点或伴随皮肤均会阻断第二阶段与 CheckAll
    vlUnits[2].props.IsStaticOptimization = false
    assert.has_error(function() static_row(world, plan, "ApplyObstacles") end, "视觉层未完成 3/4")
    vlUnits[2].props.IsStaticOptimization = true
    vlSkin.props.IsStaticOptimization = false
    assert.has_error(function() static_row(world, plan, "ApplyObstacles") end, "marker_skin 皮肤未随视觉件静态优化")
    vlSkin.props.IsStaticOptimization = true

    assert.are.equal(
      "Obstacles|targets=649|written=649|static=649|visual=394|spawn_query=0|floor_static=false|visual_layer=4/4",
      static_row(world, plan, "ApplyObstacles")
    )
    assert.are.equal(
      "All|visual=394|obstacles=649|spawns=2|spawn_query=0|floor_static=false|visual_layer=4/4",
      static_row(world, plan, "CheckAll")
    )
    assert.are.equal(
      "Visual|targets=394|written=0|skins=0|static=394|obstacles=649|spawn_query=0|floor_static=false|visual_layer_targets=4|visual_layer_written=0|visual_layer=4",
      static_row(world, plan, "ApplyVisual")
    )

    -- 回退第二阶段保持双桶视觉态，回退第一阶段同步清理双桶叶节点与伴随皮肤
    assert.are.equal(
      "Obstacles|targets=649|cleared=649|static=0|visual=394|spawn_query=0|floor_static=false|visual_layer=4/4",
      static_row(world, plan, "RollbackObstacles")
    )
    all_static(vlUnits, true)
    assert.are.equal(
      "Visual|targets=394|cleared=394|static=0|obstacles=0|spawn_query=0|floor_static=false|visual_layer_cleared=4|visual_layer=0",
      static_row(world, plan, "RollbackVisual")
    )
    all_static(vlUnits, false)
    assert.is_false(vlSkin:GetProperty("IsStaticOptimization"))
  end)

  it("sea_visual_layer 缺少归属、含物理/阴影/出生点或命中禁用命名时立即拒绝", function()
    local world, _, plan = static_world()
    local vlRoot = world:CreateUnit("Folder", { Name = "sea_visual_layer" })
    assert.has_error(function() static_row(world, plan, "PlanVisual") end, "视觉层容器缺少归属 sea_visual_layer")
    vlRoot:AddAttribute("VisualLayerOwner", "sea_visual_layer")

    local item = world:CreateUnit("RenderUnit", { Name = "buoy_base" })
    item:SetParent(vlRoot)
    item:SetProperty("CastShadow", true)
    assert.has_error(function() static_row(world, plan, "PlanVisual") end, "sea_visual_layer/buoy_base CastShadow 未关闭")
    item:SetProperty("CastShadow", false)

    item:SetProperty("CanCollide", true)
    assert.has_error(function() static_row(world, plan, "PlanVisual") end, "sea_visual_layer/buoy_base 非纯渲染 CanCollide")
    item:SetProperty("CanCollide", nil)

    item.Name = "01_绿地岩石_bad"
    assert.has_error(function() static_row(world, plan, "PlanVisual") end, "视觉层命中禁用命名 sea_visual_layer/01_绿地岩石_bad")
    item.Name = "buoy_base"

    local badSpawn = world:CreateUnit("SpawnLocationUnit", { Name = "bad_spawn" })
    badSpawn:SetParent(vlRoot)
    assert.has_error(function() static_row(world, plan, "PlanVisual") end, "视觉层禁止包含出生点 sea_visual_layer/bad_spawn")
    badSpawn:SetParent(nil)

    -- ADR-0009：视觉层仅允许 Folder、RenderUnit 及伴随 SkinUnit，禁止无物理 WorldUnit 混入。
    local badWorldUnit = world:CreateUnit("WorldUnit", { Name = "pure_decor_world_unit" })
    badWorldUnit:SetParent(vlRoot)
    for _, key in ipairs({ "PhysicsActive", "CanCollide", "CanQuery", "CanTouch", "CastShadow" }) do
      badWorldUnit:SetProperty(key, false)
    end
    assert.has_error(function() static_row(world, plan, "PlanVisual") end,
      "视觉层包含非法节点类型 sea_visual_layer/pure_decor_world_unit WorldUnit")
  end)
end)

describe("M3 场景脚本离线编排", function()
  local function fake_cli_source()
    return [=[
local args = { ... }
local logPath, statePath, badPose = os.getenv("M3_FAKE_LOG"), os.getenv("M3_FAKE_STATE"), os.getenv("M3_FAKE_BAD_POSE")
local expanded = os.getenv("M3_FAKE_EXPANDED") == "1"
local file, command
for i = 1, #args do
  if args[i] == "--file" then file = args[i + 1] end
  if args[i] == "status" or args[i] == "map" or args[i] == "exec" then command = args[i] end
end

local function escape(value)
  return (tostring(value):gsub("\\", "\\\\"):gsub('"', '\\"'))
end

local function ok(result)
  print('{"success":true,"execution_mode":"sync_eval","result_truncated":false,"result":"' .. escape(result) .. '"}')
end

local function ok_raw(result_json)
  print('{"success":true,"execution_mode":"sync_eval","result_truncated":false,"result":"' .. result_json .. '"}')
end

local function fail(message)
  print('{"success":false,"error":{"message":"' .. escape(message) .. '"}}')
end

local function record(mode)
  if not logPath then return end
  local log = assert(io.open(logPath, "a"))
  log:write(mode, "\n")
  log:close()
end

if command == "status" then
  print('{"success":true,"map_id":"test-map","map_name":"\\u767e\\u4eba\\u6d77\\u6218\\u5927\\u4e71\\u6597","is_se_mode":true,"edit_mode":true,"in_game_runtime":false,"editor_state":"idle"}')
  os.exit(0)
elseif command == "map" then
  print('{"success":true,"dirty":false}')
  os.exit(0)
end

local handle = assert(io.open(file, "rb"))
local body = handle:read("*a")
handle:close()

local function m1_objects()
  local spilled = statePath and io.open(statePath, "rb") ~= nil
  local query = spilled and "false" or "true"
  local position = badPose == "1" and "0.100,0.000,0.000" or "0.000,0.000,0.000"
  local row = 'SpawnLocationUnit|\\u51fa\\u751f\\u70b9|' .. position
    .. '|0.00000,0.00000,0.00000,1.00000|1.00000,1.00000,1.00000|1|nil|nil|nil|'
    .. query .. '|nil|nil|nil|false'
  if not expanded then return '1~' .. row end
  local rows = { row }
  for i = 1, 7 do rows[#rows + 1] = "Folder|owned_" .. i end
  return #rows .. "~" .. table.concat(rows, "~")
end

if body:find("local run = (function()", 1, true) then
  local mode = body:match('return run%(editor,.-, "([^"]+)", %[%[')
  record("M1:" .. tostring(mode))
  if mode == "roots" then
    if expanded then
      local roots = { "root1" }
      for i = 1, 7 do roots[#roots + 1] = "owned_" .. i end
      ok(table.concat(roots, "~"))
    else
      ok("root1")
    end
  elseif mode == "prefabs" then
    local values = {}
    for i = 1, 92 do values[i] = "prefab_" .. i end
    ok(table.concat(values, "~"))
  elseif mode == "poses" then
    ok("pose")
  elseif mode and mode:match("^objects%d+$") then
    ok_raw(m1_objects())
  elseif mode == "check" then
    ok("check_ok")
  else
    fail("未知 M1 场景操作 " .. tostring(mode))
  end
  os.exit(0)
end

local rows = assert(body:find("local rows = {}", 1, true))
local runtime = body:sub(rows)
local mode = runtime:match('local requireStatic = "([^"]+)"')
local staticEnabled = runtime:match('if (true) then%s+return table%.concat%(scene%.static_optimize') ~= nil
if staticEnabled then
  local staticMode = runtime:match('scene%.static_optimize%(world, plan, "([^"]+)"%)')
  record(staticMode)
  ok("static")
elseif mode == "Check" or mode == "GeometryCheck" then
  record(mode)
  ok("revision=test")
elseif mode == "UndoPlan" or mode == "Rollback" then
  record(mode)
  if mode == "Rollback" and statePath then
      local state = assert(io.open(statePath, "wb"))
      state:write("rolled")
      state:close()
  end
  ok("shoals=+0 walls=0")
elseif mode == "Sites" then
  record("Sites")
  local values = {}
  for i = 1, 7 do values[i] = "owned_" .. i .. "|owned" end
  ok(table.concat(values, "~"))
elseif mode == "Owned" then
  record("Owned")
  local values = {}
  for i = 1, 7 do values[i] = "owned_" .. i end
  ok(table.concat(values, "~"))
else
  record(tostring(mode))
  fail("未知修订操作 " .. tostring(mode))
end
]=]
  end

  local function harness()
    local dir = fs.temp_dir()
    local workspace = dir .. "/workspace"
    fs.mkdirp(workspace)
    fs.write_file(workspace .. "/eggy.json", '{"projectID":"test-map"}')
    local fake = dir .. "/fake_cli.lua"
    fs.write_file(fake, fake_cli_source())
    local cli = dir .. "/editor.cmd"
    fs.write_file(cli, '@echo off\r\nlua "' .. fake .. '" %*\r\n')
    local out = dir .. "/out"
    fs.mkdirp(out)
    local log = dir .. "/calls.log"
    local state = dir .. "/rolled.txt"
    return { dir = dir, workspace = workspace, cli = cli, out = out, log = log, state = state }
  end

  local function prefab_json()
    local values = {}
    for i = 1, 92 do values[i] = '"prefab_' .. i .. '"' end
    return table.concat(values, ",")
  end

  local function spawn_row(query, position)
    return 'SpawnLocationUnit|\\u51fa\\u751f\\u70b9|' .. position
      .. '|0.00000,0.00000,0.00000,1.00000|1.00000,1.00000,1.00000|1|nil|nil|nil|'
      .. query .. '|nil|nil|nil|false'
  end

  local function before_json(objects, revision)
    local values = {}
    for i, row in ipairs(objects) do values[i] = '"' .. row .. '"' end
    local revisionField = revision == false and ""
      or ',"revision":"0123456789abcdef0123456789abcdef"'
    return '{"projectID":"test-map","dirty":false' .. revisionField
      .. ',"roots":["root1"],"poses":["pose"],"checks":["check_ok"],"prefabs":[' .. prefab_json()
      .. '],"objects":[' .. table.concat(values, ",") .. ']}'
  end

  local function run_script(test, action, objects, extra, env)
    fs.write_file(test.out .. "/Before.json", before_json(objects, not (env and env.M3_FAKE_LEGACY == "1")))
    os.remove(test.log)
    os.remove(test.state)
    local values = {
      EGGY_WORKSPACE = test.workspace, M3_FAKE_LOG = test.log, M3_FAKE_STATE = test.state,
    }
    for key, value in pairs(env or {}) do values[key] = value end
    local argv = {
      "pwsh", "-NoProfile", "-File", "tools/e2e/m3_scene.ps1",
      "-Action", action, "-OutDir", test.out, "-CliPath", test.cli,
    }
    for _, value in ipairs(extra or {}) do argv[#argv + 1] = value end
    return seam.capture({ argv = argv, cwd = fs.repo_root(), env = values })
  end

  local function calls(test)
    local body = fs.slurp(test.log) or ""
    local values = {}
    for line in body:gmatch("[^\r\n]+") do values[#values + 1] = line end
    return values
  end

  it("静态写入先执行 GeometryCheck，回退预演真正走只读 CheckAll", function()
    local test = harness()
    local ok, err = pcall(function()
      for _, item in ipairs({ { "StaticVisual", "Visual" }, { "StaticObstacles", "Obstacles" } }) do
        local code, output = run_script(test, item[1], { "placeholder" }, { "-Apply" })
        assert.are.equal(0, code, output)
        assert.are.same({ "Sites", "GeometryCheck", "Apply" .. item[2], "Check" .. item[2], "GeometryCheck" },
          calls(test))
      end
      for _, action in ipairs({ "RollbackStaticVisual", "RollbackStaticObstacles" }) do
        local code, output = run_script(test, action, { "placeholder" })
        assert.are.equal(0, code, output)
        assert.are.same({ "Sites", "CheckAll" }, calls(test))
      end
    end)
    fs.rmrf(test.dir)
    assert.is_true(ok, tostring(err))
  end)

  it("旧一岛一港样板无修订批次时 Check 与 Snapshot 只跑几何检查", function()
    local test = harness()
    local ok, err = pcall(function()
      local code, output = run_script(test, "Check", { "placeholder" }, {}, { M3_FAKE_LEGACY = "1" })
      assert.are.equal(0, code, output)
      assert.are.same({ "Sites", "GeometryCheck" }, calls(test))

      code, output = run_script(test, "Check", { "placeholder" })
      assert.are.equal(0, code, output)
      assert.are.same({ "Sites", "Check" }, calls(test))

      local row = spawn_row("true", "0.000,0.000,0.000")
      code, output = run_script(test, "Snapshot", { row }, {},
        { M3_FAKE_LEGACY = "1", M3_FAKE_EXPANDED = "1" })
      assert.are.equal(0, code, output)
      local called = calls(test)
      assert.are.same("Sites", called[1])
      assert.are.same("GeometryCheck", called[2])
      assert.is_true(fs.exists(test.out .. "/Snapshot.json"))
    end)
    fs.rmrf(test.dir)
    assert.is_true(ok, tostring(err))
  end)

  it("几何回退盘点忽略出生点 CanQuery 但继续拒绝真实位姿差异", function()
    local test = harness()
    local ok, err = pcall(function()
      local code, output = run_script(test, "Rollback", { spawn_row("true", "0.000,0.000,0.000") },
        { "-Apply", "-AllowDelete" })
      assert.are.equal(0, code, output)

      code, output = run_script(test, "Rollback", { spawn_row("true", "0.000,0.000,0.000") },
        { "-Apply", "-AllowDelete" }, { M3_FAKE_BAD_POSE = "1" })
      assert.not_equal(0, code, output)
    end)
    fs.rmrf(test.dir)
    assert.is_true(ok, tostring(err))
  end)
end)
