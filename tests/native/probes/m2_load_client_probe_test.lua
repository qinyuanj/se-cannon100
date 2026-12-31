-- M2 客户端压测探针 (tools/e2e/m2_load_client.lua) 的离线回收与回执契约测试。
local constants = require("common.core.constants")
local ship_fixture = require("tests.support.ship_probe_fixture")
local scene = require("tests.support.combat_scene")
local hud_fixture = require("tests.support.combat_hud_fixture")

local vec = ship_fixture.vector
local make_node = scene.make_node
local make_scene = hud_fixture.make_scene
local make_area_salvo = hud_fixture.make_area_salvo
local damage_labels = hud_fixture.damage_labels
local hit_ship = hud_fixture.hit_ship

local function load_client_probe(s)
  local env = setmetatable({ require = function() return s end }, { __index = s.env })
  assert(loadfile("tools/e2e/m2_load_client.lua", "t", env))()
end

describe("M2 客户端负载探针回执与清场回收", function()
  it("停局断开心跳后弹体连续两次销毁失败，解除挂接并在停局内完成回收", function()
    local s = make_scene()
    load_client_probe(s)
    s.hooks.onAreaChanged(s.runtime, { c = make_area_salvo("c", s.state.serverNow, { 1 }) })
    local root = assert(s.world:FindFirstChild("弹体_cannon_1"))
    local destroy, calls = root.Destroy, 0
    function root:Destroy()
      calls = calls + 1
      if calls <= 2 then error("暂时无法销毁") end
      destroy(self)
    end
    s.hooks.onStop(s.runtime)
    assert.is_true(root._destroyed)
    assert.is_nil(root.Parent)
    s.hooks.onStop(s.runtime)
    assert.equal(3, calls)
    local closed = s.loadView.stop()
    assert.matches("spawned=1 removed=1", closed)
    assert.matches("pendingDestroy=0", closed)
    assert.matches("peakActive=1", closed)
    assert.matches("p0HardDropped=0", closed)
    assert.matches("statuses=0", closed)
    assert.matches("cleaned=true", closed)
  end)

  it("弹体闲置到期或换船时销毁失败，清场须等下次心跳真正移除残留实例", function()
    for _, recycle in ipairs({ "idle", "change" }) do
      local s = make_scene()
      load_client_probe(s)
      s.hooks.onAreaChanged(s.runtime, { c = make_area_salvo("c", s.state.serverNow, { 1 }) })
      local root = assert(s.world:FindFirstChild("弹体_cannon_1"))
      local destroy = root.Destroy
      function root:Destroy()
        self.Destroy = destroy
        error("暂时无法销毁")
      end
      if recycle == "idle" then
        s.hooks.onAreaChanged(s.runtime, {})
        s.tick(14)
      else
        s.hooks.onCharacterRemoving(s.runtime)
      end
      assert.is_true(root.Parent == s.world)
      assert.matches("cleaned=false", s.loadView.read())
      s.tick(0.1)
      assert.is_true(root._destroyed)
      assert.matches("cleaned=true", s.loadView.stop())
    end
  end)

  it("远船血条创建失败时，已绑定的静止船模仍阻止清场", function()
    local s = make_scene()
    load_client_probe(s)
    s.env.game:GetService("SceneGui").CreateSceneNodeAtPosition = function() return nil end
    local hull = make_node("WorldUnit", {
      Name = constants.SHIP_UNIT_NAME_PREFIX .. "remote", Position = vec(65, 0, 55), ModelVisible = true,
    })
    hull.Parent = s.world
    s.hooks.onAreaChanged(s.runtime, { remote = { kind = "ship", id = "remote", hp = 500, hullTier = 7 } })
    assert.is_not_nil(hull:FindFirstChild("prefab_root"))
    assert.is_false(hull.ModelVisible)
    local live = s.loadView.read()
    assert.matches("bars=0", live)
    assert.matches("cleaned=false", live)
    assert.matches("activeRemoteShips=1", live)
    assert.equal(1, s.combatHud:get_debug_snapshot().vfx.activeRemoteShips)
    s.hooks.onStop(s.runtime)
    assert.is_true(hull.ModelVisible)
    local closed = s.loadView.stop()
    assert.matches("activeRemoteShips=0", closed)
    assert.matches("cleaned=true", closed)
  end)

  it("压测回收必须等闲置炮弹、鱼雷和远船全部释放", function()
    local s = make_scene()
    load_client_probe(s)
    local cannon = make_area_salvo("c", s.state.serverNow, { 1 })
    local torpedo = make_area_salvo("t", s.state.serverNow, { 1 })
    torpedo.weapon = "torpedo"
    s.hooks.onAreaChanged(s.runtime, { c = cannon, t = torpedo })
    s.hooks.onAreaChanged(s.runtime, {})
    s.tick(3)
    local waiting = s.loadView.read()
    assert.matches("cleaned=false", waiting)
    assert.matches("idleCannon=1 idleTorpedo=1", waiting)
    local hull = make_node("WorldUnit", {
      Name = constants.SHIP_UNIT_NAME_PREFIX .. "remote", Position = vec(65, 0, 55), ModelVisible = true,
    })
    hull.Parent = s.world
    s.hooks.onAreaChanged(s.runtime, { remote = { kind = "ship", id = "remote", hp = 500, hullTier = 7 } })
    local model = assert(hull:FindFirstChild("prefab_root"))
    s.hooks.onAreaChanged(s.runtime, {})
    s.tick(8)
    local idle = s.loadView.read()
    assert.matches("idleCannon=0 idleTorpedo=0 idleShips=1", idle)
    assert.matches("cleaned=false", idle)
    s.tick(22.1)
    local closed = s.loadView.stop()
    assert.is_true(model._destroyed)
    assert.matches("idleCannon=0 idleTorpedo=0 idleShips=0", closed)
    assert.matches("cleaned=true", closed)
  end)

  it("样板负载客户端记录同包受击、飘字和回收前后的实例数", function()
    local s = make_scene()
    load_client_probe(s)
    local target = { kind = "ship", id = "front", position = vec(0, 0, 8), hp = 500, maxHp = 500 }
    local objects = { front = target }
    s.hooks.onAreaChanged(s.runtime, objects, nil, true, true)
    s.tick(0.1)
    for index = 1, 2 do
      target.hp = target.hp - 40
      s.hooks.onAreaChanged(s.runtime, objects, {
        salvoId = "dual", shotIndex = index, targetVoyageId = "front", position = target.position, hp = target.hp,
      }, index == 1, index == 2)
    end
    s.tick(0.05)
    local line = s.loadView.read()
    assert.matches("maxPacketHits=2", line)
    assert.matches("sample=dual:1:front:460", line)
    assert.matches("latest=dual:2:front:420", line)
    assert.matches("damageTexts=2", line)
    assert.matches("cleaned=false", line)
    s.hooks.onAreaChanged(s.runtime, {}, nil, true, true)
    s.tick(3)
    assert.matches("cleaned=true", s.loadView.stop())
  end)

  it("成片飘字逐舰显示，闲置最多保留 32 组，清场等到最后一组销毁", function()
    local s = make_scene()
    load_client_probe(s)
    local ships = {}
    for i = 1, 33 do
      local id = "ship" .. i
      ships[id] = { kind = "ship", id = id, position = vec(i, 0, 8), hp = 500 }
    end
    s.hooks.onAreaChanged(s.runtime, ships)
    for i = 1, 33 do
      local ship = ships["ship" .. i]
      s.hooks.onAreaChanged(s.runtime, {}, {
        salvoId = "last" .. i, shotIndex = 1, targetVoyageId = ship.id, position = ship.position, hp = 460,
      }, i == 1, i == 33)
    end
    s.tick(0)
    assert.matches("floats=33", s.loadView.read())
    s.tick(1.2)
    assert.are.equal(32, #damage_labels(s.state))
    s.tick(1.65)
    local waiting = s.loadView.read()
    assert.matches("effects=0", waiting)
    assert.matches("floats=0 bars=0", waiting)
    assert.matches("cleaned=false", waiting)
    assert.matches("idleFloats=32", waiting)
    s.tick(0.2)
    assert.are.equal(0, #damage_labels(s.state))
    assert.matches("cleaned=true", s.loadView.stop())
  end)

  it("换船清空闲置飘字，销毁失败由心跳重试，新航次的闲置飘字由停局收回", function()
    local s = make_scene()
    load_client_probe(s)
    local ship = { kind = "ship", id = "enemy", position = vec(5, 0, 8), hp = 500 }
    s.hooks.onAreaChanged(s.runtime, { enemy = ship })
    hit_ship(s, ship, "before", 460)
    local old = assert(damage_labels(s.state)[1]).Parent
    s.tick(1.2)
    assert.matches("idleFloats=1", s.loadView.read())
    local destroy = old.Destroy
    function old:Destroy()
      self.Destroy = destroy
      error("暂时无法销毁")
    end
    s.snapshot.voyageId = "next"
    s.hooks.onAreaChanged(s.runtime, {})
    local waiting = s.loadView.read()
    assert.matches("idleFloats=0", waiting)
    assert.matches("pendingDestroy=1", waiting)
    assert.matches("cleaned=false", waiting)
    s.tick(0.05)
    assert.is_true(old._destroyed)
    assert.matches("cleaned=true", s.loadView.read())
    s.hooks.onAreaChanged(s.runtime, { enemy = ship })
    hit_ship(s, ship, "after", 400)
    local label = assert(damage_labels(s.state)[1])
    assert.are.equal("-60", label.Text)
    s.tick(1.2)
    assert.matches("idleFloats=1", s.loadView.read())
    s.hooks.onStop(s.runtime)
    assert.is_true(label._destroyed)
    assert.matches("cleaned=true", s.loadView.stop())
  end)

  it("爆炸在新命中点重播，闲置时隐藏，清场回执等到实例销毁", function()
    local s = make_scene()
    load_client_probe(s)
    local function impact(id, x)
      s.hooks.onAreaChanged(s.runtime, {}, {
        salvoId = id, shotIndex = 1, targetVoyageId = "enemy", position = vec(x, 0, 8),
      })
    end
    impact("one", 10)
    local fx
    for _, unit in ipairs(s.world:GetDescendants()) do
      if unit.Name:match("^fx_hit_explosion") then fx = unit end
    end
    assert.is_not_nil(fx)
    assert.are.equal(0, fx.Duration)
    s.tick(1)
    assert.is_false(fx.Visible)
    assert.matches("effects=0", s.loadView.read())
    impact("two", 20)
    local reused
    for _, unit in ipairs(s.world:GetDescendants()) do
      if unit.Name:match("^fx_hit_explosion") and unit.Visible then reused = unit end
    end
    assert.is_not_nil(reused)
    assert.is_true(reused.restarts >= 1)
    assert.are.equal(20, reused.Position.x)
    assert.matches("effects=1", s.loadView.read())
    s.tick(1)
    s.tick(15.2)
    assert.is_true(fx._destroyed)
    assert.matches("cleaned=true", s.loadView.stop())
  end)
end)
