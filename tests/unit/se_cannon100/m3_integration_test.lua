local transport = require("tests.support.combat_runtime_fixture")

local seaMap = require("common.domain.sea_map")
local geometry = require("common.domain.harbor_geometry")
local registry = require("server.rules.session_registry")

local function start_sea()
  return transport.start({ combat = { scene = seaMap.get_scene(), sweep = function() end,
    pickups = { idPrefix = "map" } } })
end

local function count_harbors(runtime)
  local totals = { 0, 0, 0, 0 }
  local harbors = seaMap.get_scene().harbors
  for _, session in ipairs(registry.list_active_sessions(runtime.registry)) do
    for i, harbor in ipairs(harbors) do
      if geometry.in_harbor(harbor, session.shipPosition) then totals[i] = totals[i] + 1 end
    end
  end
  return totals
end

it("M3 正式入场与测试席位共用四港分流，百艘各占二十五个泊位", function()
  local bus = start_sea()
  local close = registry.open_bot_slots(bus.server.registry, 100)
  for i = 2, 100 do
    local result = bus.server:register_bot({ accountKey = "fleet" .. i })
    assert.are.equal("spawned", result.action, "第" .. i .. "艘")
  end
  assert.are.same({ 25, 25, 25, 25 }, count_harbors(bus.server))
  for i = 2, 100 do bus.server:remove_bot("fleet" .. i) end
  close()
  assert.are.equal(1, registry.get_occupied_capacity(bus.server.registry))
end)

local battle = require("server.rules.battle")
local area = require("server.rules.area_sync")

local function sailing_ship(bus)
  local ship = registry.get_session(bus.server.registry, "alpha")
  ship.combat.growth = { level = 1, skills = { 10 }, choices = {}, experience = 0, balance = 0 }
  return ship
end

it("M3 从海面驶入四港均禁止开火并按港内停留时间修复", function()
  local bus = start_sea()
  for _, port in ipairs(seaMap.get_scene().harbors) do
    local state = battle.new({ scene = seaMap.get_scene(), sweep = function() end })
    local field = area.new(100)
    local ship = sailing_ship(bus)
    ship.combat.hp = 10
    ship.shipPosition = { x = port.center.x + 20, y = 0, z = port.center.z + 20 }
    battle.advance(state, { ship }, field, 0)
    ship.shipPosition = port.center
    battle.advance(state, { ship }, field, 1)
    local shot = battle.fire(state, ship, { weapon = "cannon", aimMode = "drag", target = port.center }, 1)
    assert.are.equal("in_harbor", shot.reason, port.id)
    battle.advance(state, { ship }, field, 10)
    assert.is_true(ship.combat.hp > 10, port.id)
  end
end)

local function fire_at(state, field, ship, weapon, target, now)
  local result = battle.fire(state, ship, { weapon = weapon, aimMode = "drag", target = target }, now)
  assert.is_true(result.accepted, result.reason)
  assert.is_true(area.publish(field, result.salvo, result.shot))
end

it("M3 十六道门均在权威弹道上拦截炮弹和鱼雷", function()
  local ship = sailing_ship(start_sea())
  local scene = seaMap.get_scene()
  for _, port in ipairs(scene.harbors) do
    for _, gate in ipairs(port.gates) do
      local dx = (gate.a.x + gate.b.x) / 2 - port.center.x
      local dz = (gate.a.z + gate.b.z) / 2 - port.center.z
      ship.shipPosition = { x = port.center.x + dx * 1.2, y = 0, z = port.center.z + dz * 1.2 }
      local target = { x = port.center.x + dx * 0.8, y = 0, z = port.center.z + dz * 0.8 }
      for _, weapon in ipairs({ "cannon", "torpedo" }) do
        local field = area.new(100)
        local state = battle.new({ scene = scene, sweep = function() end })
        battle.advance(state, { ship }, field, 0)
        fire_at(state, field, ship, weapon, target, 0)
        local frame = battle.advance(state, { ship }, field, 2)
        assert.are.equal("gate", frame.impacts[1].kind, gate.name .. weapon)
      end
    end
  end
end)

it("M3 炮击五箱后各自从命中起满 180 秒重现且批次独立", function()
  local scene = seaMap.get_scene()
  local field = area.new(100)
  local state = battle.new({ scene = scene, sweep = function() end,
    pickups = { idPrefix = "five", random = function(low) return low end } })
  local ship = sailing_ship(start_sea())
  local deadlines = {}
  for i, island in ipairs(scene.islands) do
    local now = (i - 1) * 10
    ship.shipPosition = { x = island.center.x - 10, y = 0, z = island.center.z }
    battle.advance(state, { ship }, field, now)
    fire_at(state, field, ship, "cannon", island.chest, now)
    local frame = battle.advance(state, { ship }, field, now + 2)
    assert.are.equal(1, #frame.pickups)
    assert.are.same(island.chest, frame.pickups[1].object.position)
    deadlines[i] = frame.pickups[1].time + 180
    for _, impact in ipairs(frame.impacts) do
      area.finish_shot(field, impact.shot.salvo.id, impact.index, impact)
    end
  end
  for i, deadline in ipairs(deadlines) do
    local before = battle.advance(state, { ship }, field, deadline - 0.01)
    assert.are.equal(i - 1, #before.chests)
    local after = battle.advance(state, { ship }, field, deadline)
    assert.are.equal(i, #after.chests)
    assert.are.equal(2, after.chests[i].batch)
    assert.are.same(scene.islands[i].chest, after.chests[i].position)
  end
end)

it("M3 漂流瓶与迷航落点均避开所有岛港以及靠近大船的位置", function()
  local sea = require("server.rules.pickup_sea")
  local scene = seaMap.get_scene()
  local obstacles = sea.build(scene)
  for _, center in ipairs(scene.centers) do
    assert.is_false(sea.valid_bottle_position(obstacles, center.position, 0.5), center.id)
    assert.is_false(sea.valid_drift_position(obstacles, center.position, {}), center.id)
  end
  assert.is_false(sea.valid_drift_position(obstacles, { x = 80, z = 0 }, { { x = 88, z = 0, reach = 5 } }, 4))
end)

it("M3 岛港子树统一纳入扫球过滤并兼容单岛旧名", function()
  local roots, overlap
  local world = { FindFirstChild = function(_, name) return { Name = name } end }
  local env = setmetatable({
    game = { GetService = function(_, name) if name == "World" then return world end end },
    RaycastParams = { New = function() roots = {} return roots end },
    OverlapParams = { New = function() overlap = {} return overlap end },
    Enums = { RaycastFilterType = { Include = "include" } },
  }, { __index = _G })
  local cast = assert(loadfile("server/host/projectile_cast.lua", "t", env))()
  cast.new(seaMap.get_scene())
  assert.are.same({
    { Name = "中央宝箱岛" }, { Name = "左上宝箱岛" }, { Name = "海岛2" },
    { Name = "左下宝箱岛" }, { Name = "右下宝箱岛" }, { Name = "harbor_north" },
    { Name = "harbor_south" }, { Name = "harbor_west" }, { Name = "harbor_east" },
  }, roots.FilterDescendantsInstances)
  assert.are.equal(roots.FilterDescendantsInstances, overlap.FilterDescendantsInstances)
  cast.new(require("common.domain.scene_config").get_scene())
  assert.are.same({ { Name = "海岛2" }, { Name = "harbor_east" } }, roots.FilterDescendantsInstances)
end)

it("M3 自主航行每次复活重选出生港门心，避障覆盖九根并选本岛射位", function()
  local bot = require("server.rules.autonomous_bot")
  local state = bot.new()
  local scene = seaMap.get_scene()
  local ship = sailing_ship(start_sea())
  local snapshot = { scene = scene, combat = ship.combat, pose = { headingDeg = 0 }, objects = {} }
  for i, port in ipairs(scene.harbors) do
    snapshot.voyageId, snapshot.pose.position = "ship" .. i, port.center
    local plan = bot.step(state, snapshot, i)
    assert.are.equal(18, math.abs(plan.goalX - port.center.x))
    assert.are.equal(18, math.abs(plan.goalZ - port.center.z))
  end
  assert.are.equal(9, #bot.build_obstacles(scene))
  for i, island in ipairs(scene.islands) do
    snapshot.voyageId = "sea" .. i
    snapshot.pose.position = { x = island.center.x - 35, y = 0, z = island.center.z - 35 }
    snapshot.objects = { box = { id = "box", kind = "pickup", item = "chest", position = island.chest, batch = i } }
    local plan = bot.step(state, snapshot, i + 5)
    assert.are.equal(1, plan.shotIndex)
    assert.is_true(math.abs(plan.shotX - island.shots[1].x) < 3)
    assert.is_true(math.abs(plan.shotZ - island.shots[1].z) < 3)
  end
end)

it("M3 压测船队按实际出生港选门，港内玩家不能提前启动", function()
  local bus = start_sea()
  local fleet = require("server.host.bot_fleet")
  local player = sailing_ship(bus)
  local runner = { runtime = bus.server, enabled = true,
    profileBridge = { isolation = { testScope = "m1_contest_loadFleet" } } }
  local batch, reason = fleet.start(runner, 8)
  assert.is_nil(batch)
  assert.are.equal("player_not_outside", reason)
  bus.server:update_ship_pose("alpha", { x = 60, y = 0, z = 0 }, 0)
  batch = assert(fleet.start(runner, 8))
  local headings = {}
  function runner:spawn_bot(id)
    local result = self.runtime:register_bot({ accountKey = id })
    self.runtime.registry.sessionsByAccount[id].combat.growth = player.combat.growth
    return { ok = true, identity = { accountKey = id }, session = result.session }
  end
  function runner:submit_turn(key, x, z)
    headings[key] = { x = x, z = z }
    return { accepted = true }
  end
  batch:step(0)
  batch:step(1)
  assert.is_table(headings.load_1)
  for key, heading in pairs(headings) do
    local position = registry.get_session(bus.server.registry, key).shipPosition
    local reached = false
    for _, port in ipairs(seaMap.get_scene().harbors) do
      if geometry.in_harbor(port, position) then
        for _, gate in ipairs(port.gates) do
          local dx = (gate.a.x + gate.b.x) / 2 - position.x
          local dz = (gate.a.z + gate.b.z) / 2 - position.z
          if math.abs(heading.x * dz - heading.z * dx) < 1e-8
            and heading.x * dx + heading.z * dz > 0 then reached = true end
        end
      end
    end
    assert.is_true(reached, key)
  end
end)
