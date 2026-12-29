local scene = require("tools.e2e.m3_scene")

local function install_attributes(unit)
  function unit:AddAttribute(key, value) self.props[key] = value end
  function unit:GetAttribute(key) return self.props[key] end
end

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
