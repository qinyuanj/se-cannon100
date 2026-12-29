local scene = require("tools.e2e.m3_scene")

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

  it("16 门以实测扫球边界判断双船，另列 OBB 粗估和 g2/g4 偏移上限", function()
    local plan = scene.plan()
    local count = 0
    for _, site in ipairs(plan.sites) do
      for i, gate in ipairs(site.gates or {}) do
        local left = { { x = gate.a.x, z = gate.a.z, halfX = 5.443, halfZ = 5.443 } }
        local right = { { x = gate.b.x, z = gate.b.z, halfX = 5.443, halfZ = 5.443 } }
        local row = scene.gate_report(gate, left, right, plan)
        assert.matches("obb=10.06", row, 1, true)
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

  it("门洞分别核对左右岩岸和双船余量，偏向一侧的窄门不能由另一侧宽度补偿", function()
    local gate = { name = "试验门", a = { x = -12, z = 0 }, b = { x = 12, z = 0 } }
    local left = { { x = -8, z = 0, halfX = 3, halfZ = 1 } }
    local right = { { x = 8, z = 0, halfX = 2, halfZ = 1 } }
    assert.are.same({ 5, 6 }, { scene.gate_clearance(gate, left, right, 11) })
    assert.has_error(function() scene.gate_clearance(gate, left, right, 11.01) end, "门洞净宽不足 试验门")
    left[1].halfX = 4
    assert.has_error(function() scene.gate_clearance(gate, left, right, 9) end, "门洞净宽不足 试验门")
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
