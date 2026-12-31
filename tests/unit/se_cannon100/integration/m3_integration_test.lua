local constants = require("common.core.constants")
local transport = require("tests.support.combat_runtime_fixture")

it("M3 统计请求仅接受当前入场、代次与对应类别的页签", function()
  local sea = require("common.protocol.sea_protocol")
  local snapshot = { entryId = "entry", connectionEpoch = 2 }
  local request = sea.build_stats_request(snapshot, "request", "realtime", "reward")
  assert.are.same({
    type = "stats_request", protocolVersion = constants.PROTOCOL_VERSION, buildTag = constants.BUILD_TAG,
    entryId = "entry", connectionEpoch = 2, requestId = "request", mode = "realtime", tabId = "reward",
  }, request)
  assert.is_true(sea.valid_request(request, snapshot))
  local zero = { entryId = "entry", connectionEpoch = 0 }
  assert.is_false(sea.valid_request(sea.build_stats_request(zero, "zero", "hud"), zero))
  assert.is_false(sea.valid_request(request, { entryId = "entry", connectionEpoch = 3 }))
  request.tabId = "total_bounty"
  assert.is_false(sea.valid_request(request, snapshot))
  request.mode = "history"
  assert.is_true(sea.valid_request(request, snapshot))
  request.playerId = "spoof"
  assert.is_false(sea.valid_request(request, snapshot))
end)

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

local function port_registry(scene)
  return registry.new({
    runId = "ports", scene = scene, spawnPoints = { { capacity = 1 }, { capacity = 1 } },
  })
end

local function recover_player(reg, id)
  registry.register_player(reg, { accountKey = id, playerId = id, requiresRecovery = true }, 0)
  return registry.complete_recovery(reg, id, {}, 1)
end

it("M3 两个容量各一的出生点允许百名普通玩家恢复并均分四港", function()
  local reg = port_registry(seaMap.get_scene())
  for i = 1, 100 do
    assert.are.equal("spawned", recover_player(reg, "player" .. i).action, "第" .. i .. "人")
  end
  assert.are.same({ 25, 25, 25, 25 }, count_harbors({ registry = reg }))
  assert.are.equal("capacity_full", recover_player(reg, "overflow").action)
end)

it("M3 七阶舰占满四港，后到玩家先重试也须等队首出船", function()
  local bus = transport.start({
    requiresRecovery = function() return true end,
    combat = { scene = seaMap.get_scene(), sweep = function() end },
  })
  local data = { growth = { level = 32, xpQuarters = 0, skills = { 27, 28, 29, 30, 31, 32 } } }
  local function join(id)
    bus.players.PlayerAdded:emit(transport.player(id))
    return bus.server:complete_recovery(id, data).action
  end
  assert.are.equal("spawned", bus.server:complete_recovery("alpha", data).action)
  for i = 2, 84 do assert.are.equal("spawned", join("ship" .. i)) end
  assert.are.equal("waiting_berth", join("first"))
  assert.are.equal("waiting_berth", join("second"))
  bus.server:update_ship_pose("alpha", { x = 60, y = 0, z = 0 }, 0)
  assert.are.equal("waiting_berth", bus.server:complete_recovery("second", data).action)
  bus:step(1)
  local reg = bus.server.registry
  assert.is_string(registry.get_session(reg, "first").voyageId)
  assert.is_nil(registry.get_session(reg, "second").voyageId)
  bus.players.PlayerRemoving:emit(bus.server.playersByAccount.first)
  bus:step(1)
  assert.is_string(registry.get_session(reg, "second").voyageId)
end)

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

local parts = require("tests.support.ship_probe_fixture")

local function terrain_cast(scene, physics, world)
  local services = { World = world, PhysicsService = physics }
  local env = setmetatable({
    game = { GetService = function(_, name) return services[name] end },
    RaycastParams = { New = function() return {} end },
    OverlapParams = { New = function() return {} end },
    Enums = { RaycastFilterType = { Include = "include", Exclude = "exclude" } },
    Vector3 = { New = parts.vector }, CFrame = { New = parts.cframe },
  }, { __index = _G })
  return assert(loadfile("server/host/projectile_cast.lua", "t", env))().new(scene)
end

it("静态树干无实例时按球心行程返回命中进度，起点重叠也标记静态地形", function()
  local world = { FindFirstChild = function() return nil end }
  local normal = parts.vector(0, 0, 1)
  local physics = {
    Spherecast = function() return { Position = parts.vector(-3, 1, 6.1), Normal = normal } end,
  }
  local sweep, nearTerrain = terrain_cast(seaMap.get_scene(), physics, world)
  assert.is_true(nearTerrain(-3.1, -2.9, 4.9, 9.1, 0.9, 1.1))
  local contact = parts.vector(-3, 1, 6)
  local progress, obstacle = sweep(parts.vector(-3, 1, 5), parts.vector(-3, 1, 9), 0.1)
  assert.is_near(0.25, progress, 1e-6)
  assert.are.equal("static_terrain", obstacle)
  assert.are.same({ 0, "static_terrain" }, { sweep(contact, contact, 0.1) })
end)

it("盒筛为空时炮弹和鱼雷仍在门线前撞上静态岩岸，穿过无碰撞装饰时由门线拦截", function()
  local scene = seaMap.get_scene()
  local world = { FindFirstChild = function(_, name) return { Name = name } end }
  local physics = { GetPartBoundsInBox = function() return {} end }
  local ship = sailing_ship(start_sea())
  ship.shipPosition = { x = 169.5, y = 0, z = 38 }
  ship.shipHeadingDeg = 180
  local target = { x = 169.5, y = 0, z = 14 }
  for _, surface in ipairs({ "rock", "foliage" }) do
    function physics:Spherecast(origin, radius, delta)
      if surface == "rock" and origin.z >= 20 and origin.z + delta.z <= 20 then
        local center = origin + delta * ((20 - origin.z) / delta.z)
        local normal = parts.vector(0, 0, -1)
        return { Normal = normal, Position = center + normal * radius }
      end
    end
    local sweep, nearTerrain = terrain_cast(scene, physics, world)
    local field = area.new(100)
    local state = battle.new({ scene = scene, sweep = sweep, nearTerrain = nearTerrain })
    battle.advance(state, { ship }, field, 0)
    fire_at(state, field, ship, "cannon", target, 0)
    fire_at(state, field, ship, "torpedo", target, 0)
    local frame = battle.advance(state, { ship }, field, 2)
    assert.are.equal(4, #frame.impacts)
    for _, hit in ipairs(frame.impacts) do
      if surface == "rock" then
        assert.are.equal("terrain", hit.kind)
        assert.are.equal("static_terrain", hit.obstacle)
        assert.is_near(20, hit.position.z, 1e-5)
      else
        assert.are.equal("gate", hit.kind)
        assert.is_near(151.5, hit.position.x - hit.position.z, 1e-5)
      end
    end
  end
end)

it("齐射粗筛跳过开阔海面，保留穿岛和擦过四港外礁的扫球", function()
  local world = { FindFirstChild = function(_, name) return { Name = name } end }
  local _, nearTerrain = terrain_cast(seaMap.get_scene(), {}, world)
  assert.is_false(nearTerrain(55, 80, 70, 75, -1, 5))
  for _, center in ipairs({ { 0, 0 }, { -150, 150 }, { 150, 150 }, { -150, -150 }, { 150, -150 } }) do
    local x, z = center[1], center[2]
    assert.is_true(nearTerrain(x - 30, x + 30, z + 5, z + 6, 1, 4))
  end
  for _, center in ipairs({ { 0, 187.5 }, { 0, -187.5 }, { -187.5, 0 }, { 187.5, 0 } }) do
    local x, z = center[1], center[2]
    assert.is_true(nearTerrain(x + 30, x + 31, z - 1, z + 1, -0.6, -0.4))
  end
end)

it("M3 岛港子树统一纳入扫球过滤并兼容单岛旧名", function()
  local world = { FindFirstChild = function(_, name) return { Name = name } end }
  local function roots(scene)
    local filter
    local physics = {}
    function physics:Spherecast(origin, radius, _, params)
      filter = params
      local normal = parts.vector(0, 0, 1)
      return { Instance = { Name = "reef" }, Normal = normal, Position = origin + normal * radius }
    end
    local sweep = terrain_cast(scene, physics, world)
    local _, obstacle = sweep(parts.vector(187.5, 0, 27), parts.vector(187.5, 0, 28), 0.1)
    assert.are.equal("reef", obstacle)
    assert.are.equal("include", filter.FilterType)
    return filter.FilterDescendantsInstances
  end
  assert.are.same({
    { Name = "中央宝箱岛" }, { Name = "左上宝箱岛" }, { Name = "海岛2" },
    { Name = "左下宝箱岛" }, { Name = "右下宝箱岛" }, { Name = "harbor_north" },
    { Name = "harbor_south" }, { Name = "harbor_west" }, { Name = "harbor_east" },
  }, roots(seaMap.get_scene()))
  assert.are.same({ { Name = "海岛2" }, { Name = "harbor_east" } },
    roots(require("common.domain.scene_config").get_scene()))
end)

local sea = require("common.protocol.sea_protocol")
local function last_message(bus, kind, mode)
  for i = #bus.received, 1, -1 do
    local msg = bus.received[i]
    if msg.type == kind and (not mode or msg.mode == mode) then return msg end
  end
end

it("M3 主屏与九列页独立订阅，入退只发变更名次，关闭与旧代次停推", function()
  local bus = start_sea()
  local snapshot = bus.client.syncState.currentSnapshot
  local hud = sea.build_stats_request(snapshot, "top", "hud")
  bus.client:send_message(hud)
  local initial = assert(last_message(bus, "stats_sync", "hud"))
  assert.is_true(sea.valid_message(initial, snapshot))
  assert.are.same({ { rank = 1, playerId = "alpha", displayName = "alpha",
    currentBounty = 60, alive = true } }, initial.rows)
  assert.is_nil(last_message(bus, "stats_sync", "realtime"))
  local open = sea.build_stats_request(snapshot, "panel", "realtime", "net_kills")
  bus.client:send_message(open)
  local panel = assert(last_message(bus, "stats_sync", "realtime"))
  assert.are.same({ rank = 1, playerId = "alpha", displayName = "alpha", alive = true,
    level = 1, kills = 0, netKills = 0, deaths = 0, earnedBounty = 0, currentBounty = 60, maxStreak = 0 },
    panel.rows[1])
  assert.are.equal("alpha", panel.selfPlayerId)
  local second = transport.player("beta")
  bus.players.PlayerAdded:emit(second)
  bus:step(0)
  local update = last_message(bus, "stats_sync", "hud")
  assert.are.equal(initial.version, update.baseVersion)
  assert.are.equal(2, update.totalCount)
  assert.are.equal(1, #update.rows)
  assert.are.equal(2, update.rows[1].rank)
  local rows = last_message(bus, "stats_sync", "realtime")
  assert.are.equal(panel.version, rows.baseVersion)
  assert.is_true(sea.valid_message(rows, snapshot))
  bus.client:send_message(sea.build_stats_request(snapshot, "done", "close"))
  bus.players.PlayerRemoving:emit(second)
  bus:step(0)
  assert.are.equal(1, last_message(bus, "stats_sync", "hud").totalCount)
  assert.are.equal(rows, last_message(bus, "stats_sync", "realtime"))
  bus.server:relay_client(bus.player)
  bus.client:send_message(open)
  assert.are.equal(rows, last_message(bus, "stats_sync", "realtime"))
  assert.is_false(sea.valid_message(rows, bus.client.syncState.currentSnapshot))
end)

local start_two = require("tests.support.kill_runtime_fixture")
local combat = require("common.protocol.combat_protocol")

local function sink(bus, attacker, victim)
  local shooter = bus:session(attacker)
  local target = bus:session(victim)
  bus.server:update_ship_pose(attacker, { x = 60, y = 0, z = 25 }, 180)
  bus.server:update_ship_pose(victim, { x = 60, y = 0, z = 0 }, 0)
  bus.server:update_combat_state(target, { hp = 1, cooldowns = {} })
  bus:step(0)
  local intent = combat.build_weapon_intent(shooter.entryId, shooter.voyageId, target.voyageId, {
    weapon = "cannon", aimMode = "tap", direction = { x = 0, z = -1 }, rangeFraction = 1,
  })
  assert.is_true(bus.server:submit_weapon_intent(shooter, intent).message.accepted)
  bus:step(1.25)
  assert.is_table(bus:session(victim).combat.death)
end

it("M3 两船房间阵亡者保留待复活行，到账后更新九列，复活增量恢复赏格", function()
  local bus = start_two()
  local snapshot = bus.client.syncState.currentSnapshot
  bus.client:send_message(sea.build_stats_request(snapshot, "top", "hud"))
  bus.client:send_message(sea.build_stats_request(snapshot, "pay", "realtime", "reward"))
  local initial = last_message(bus, "stats_sync", "hud")
  sink(bus, "alpha", "bravo")
  local dead = last_message(bus, "stats_sync", "hud")
  assert.are.equal(initial.version, dead.baseVersion)
  assert.are.equal(2, dead.totalCount)
  assert.are.same({ { rank = 2, playerId = "bravo", displayName = "bravo", alive = false } }, dead.rows)
  assert.is_true(sea.valid_message(dead, snapshot))
  bus:drain()
  local rows = last_message(bus, "stats_sync", "realtime")
  assert.are.equal(60, rows.rows[1].earnedBounty)
  for _ = 1, 20 do
    bus:step(1)
    bus:drain()
    if not bus:session("bravo").combat.death then break end
  end
  local alive = last_message(bus, "stats_sync", "hud")
  assert.are.equal(dead.version, alive.baseVersion)
  assert.are.same({ { rank = 2, playerId = "bravo", displayName = "bravo",
    alive = true, currentBounty = 60 } }, alive.rows)
end)

it("M3 立即复活后旧船点燃击沉对手，保留击杀和赏金，新船连杀为零", function()
  local bus = start_two(function(profile) profile.reviveCounts.revive_now = 1 end)
  local old = bus:session()
  local target = bus:session("bravo")
  bus.server:update_ship_pose("bravo", { x = 60, y = 0, z = 25 }, 180)
  bus.server:update_combat_state(target, { hp = 15, cooldowns = {} })
  bus:step(0)
  require("server.rules.continuous_effects").add_ignite(bus.server.effectsByAccount.bravo, {
    accountKey = old.accountKey, entryId = old.entryId, voyageId = old.voyageId, salvoId = "fire", shotIndex = 1,
  }, bus.now, 5)
  sink(bus, "bravo", "alpha")
  bus:drain()
  assert(bus.client:send_ship_action({ action = "revive", route = "revive_now" }))
  bus:drain()
  local ship = bus:session()
  assert.are_not.equal(old.voyageId, ship.voyageId)
  bus:step(2)
  bus:drain()
  assert.is_table(bus:session("bravo").combat.death)
  assert.are.equal(0, bus:session().combat.streak)
  bus.client:send_message(sea.build_stats_request(ship, "after", "realtime", "reward"))
  local rows = last_message(bus, "stats_sync", "realtime").rows
  local row = rows[1].playerId == "alpha" and rows[1] or rows[2]
  assert.are.same({ 1, 0, 60, 0 }, { row.kills, row.netKills, row.earnedBounty, row.maxStreak })
  local overhead = bus.server.areaState.objects[ship.voyageId].overhead
  assert.are.equal(0, overhead.streak)
  assert.is_false(overhead.hasTerminator)
end)

it("M3 甲乙同名的 32 级终结按稳定玩家 ID 依次播报 11 杀和 5 杀，重放不补播", function()
  local rankings = require("server.host.sea_rankings").new()
  local sent, players = {}, {}
  local function join(key, id, streak)
    local session = {
      accountKey = key, playerId = id, displayName = "同名", state = constants.SESSION_STATE.ACTIVE,
      entryId = "entry" .. id, connectionEpoch = 1, voyageId = id, lastRequestId = "ready",
      combat = { streak = streak, growth = { level = 32 }, bountyEarned = streak * 60 },
    }
    players[key] = session
    rankings:enter(session, 0)
    return session
  end
  local a, b = join("private-a", "A", 4), join("private-b", "B", 11)
  local runtime = {
    registry = { sessionsByAccount = players }, playersByAccount = players, areaState = area.new(100),
    send_message = function(_, key, msg) sent[key] = msg end,
  }
  b.combat.death = { id = "defeat" }
  local event = { victim = b, attacker = a.accountKey, attackerEntryId = a.entryId, time = 1 }
  rankings:sunk(runtime, event)
  rankings:flush(runtime)
  local msg = assert(sent[a.accountKey])
  assert.are.equal("kill_broadcast", msg.type)
  assert.is_true(sea.valid_message(msg, a))
  assert.is_true(sea.valid_message(sent[b.accountKey], b))
  assert.are.same({
    { seq = 1, type = "shutdown", killerPlayerId = "A", killerDisplayName = "同名",
      victimPlayerId = "B", victimDisplayName = "同名", endedStreak = 11, frozenBounty = 12100 },
    { seq = 2, type = "streak", killerPlayerId = "A", killerDisplayName = "同名", streak = 5, multiplier = 3 },
  }, msg.events)
  msg.events[1].killerAccountKey = "private-a"
  assert.is_false(sea.valid_message(msg, a))
  sent = {}
  rankings:sunk(runtime, event)
  rankings:flush(runtime)
  assert.are.same({}, sent)
  rankings:request(runtime, a, sea.build_stats_request(a, "top", "hud"))
  assert.are.equal("A", sent[a.accountKey].selfPlayerId)
  assert.are.equal(3300, sent[a.accountKey].rows[1].currentBounty)
end)

it("M3 旧双广播只凭稳定玩家 ID 通过，拒绝空展示名、缺失 ID 与私有账户键", function()
  local session = { entryId = "entry", connectionEpoch = 1 }
  local msg = sea.build_kill_broadcast(session, {
    { seq = 7, type = "shutdown", killerPlayerId = "A", victimPlayerId = "B", endedStreak = 11, frozenBounty = 12100 },
    { seq = 8, type = "streak", killerPlayerId = "A", streak = 5, multiplier = 3 },
  })
  assert.is_true(sea.valid_message(msg, session))
  local function reject(row, field, value)
    local previous = row[field]
    row[field] = value
    assert.is_false(sea.valid_message(msg, session), field)
    row[field] = previous
  end
  for _, event in ipairs(msg.events) do
    reject(event, "killerDisplayName", "")
    reject(event, "killerPlayerId", nil)
    reject(event, "killerAccountKey", "private")
  end
  local shutdown = msg.events[1]
  reject(shutdown, "victimDisplayName", "")
  reject(shutdown, "victimDisplayName", false)
  reject(shutdown, "victimPlayerId", nil)
  reject(shutdown, "victimAccountKey", "private")
  reject(msg, "accountKey", "private")
end)

it("M3 区域船对象随夺榜与沉船更新称号，拒绝夹带账户字段，旧船兼容", function()
  local bus = start_two()
  local function ship(key)
    return bus.server.areaState.objects[bus:session(key).voyageId]
  end
  local before = combat.copy(ship("alpha"))
  assert.is_true(combat.valid_object(before))
  assert.are.same({ playerId = "alpha", displayName = "alpha", streak = 0, alive = true,
    leaderBoards = { "bounty" }, hasTerminator = false }, before.overhead)
  before.overhead.accountKey = "private"
  assert.is_false(combat.valid_object(before))
  before.overhead = nil
  assert.is_true(combat.valid_object(before))
  sink(bus, "bravo", "alpha")
  bus:drain()
  assert.is_false(ship("alpha").overhead.alive)
  assert.are.same({ playerId = "bravo", displayName = "bravo", streak = 1, alive = true,
    leaderBoards = { "bounty", "reward", "kills", "net_kills", "max_streak" }, hasTerminator = true },
    ship("bravo").overhead)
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

it("M3 四港 8 舰小船队各自从出生港出港后，同港双船停位落在火炮交火射程内", function()
  local bus = start_sea()
  local fleet = require("server.host.bot_fleet")
  local player = sailing_ship(bus)
  bus.server:update_ship_pose("alpha", { x = 123.5, y = 0, z = 64 }, 0)
  local runner = { runtime = bus.server, enabled = true,
    profileBridge = { isolation = { testScope = "m1_contest_loadEight" } } }
  function runner:spawn_bot(id)
    local result = self.runtime:register_bot({ accountKey = id })
    self.runtime.registry.sessionsByAccount[id].combat.growth = player.combat.growth
    return { ok = true, identity = { accountKey = id }, session = result.session }
  end
  function runner:submit_turn(key, dx, dz, throttle)
    local session = registry.get_session(self.runtime.registry, key)
    local pos = session.shipPosition
    local step = 2.0 * (throttle or 1)
    self.runtime:update_ship_pose(key, { x = pos.x + dx * step, y = 0, z = pos.z + dz * step }, 0)
    return { accepted = true }
  end
  function runner:submit_stop() return { accepted = true } end
  local batch = assert(fleet.start(runner, 8))
  for step = 1, 600 do
    if batch:step(step * 0.2) == "formed" then break end
  end
  assert.are.equal("formed", batch.phase)
  local byHarbor = {}
  for _, boat in ipairs(batch.boats) do
    local pos = registry.get_session(bus.server.registry, boat.key).shipPosition
    local nearest, best = nil, math.huge
    for _, port in ipairs(seaMap.get_scene().harbors) do
      local d = (pos.x - port.center.x) ^ 2 + (pos.z - port.center.z) ^ 2
      if d < best then best, nearest = d, port.id end
    end
    byHarbor[nearest] = byHarbor[nearest] or {}
    byHarbor[nearest][#byHarbor[nearest] + 1] = pos
  end
  local pairedHarbors = 0
  for _, positions in pairs(byHarbor) do
    if #positions >= 2 then
      pairedHarbors = pairedHarbors + 1
      local a, b = positions[1], positions[2]
      local dist = math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
      assert.is_true(dist <= 40, "expected <= 40m, got " .. tostring(dist))
    end
  end
  assert.is_true(pairedHarbors >= 3)
end)

local schema = require("server.rules.profile_schema")

it("M3 二版主档保留原统计和余额，仅把历史三榜标为待补，领取记录重读幂等且拒绝未来版本", function()
  local old = start_two():profile()
  old.schemaVersion, old.activity, old.historyRank = 2, nil, nil
  old.statistics.history = { kills = 3, deaths = 7, maxBounty = 12100, bountyEarned = 12340, bestStreak = 11 }
  local upgraded = assert(schema.upgrade_profile(old))
  assert.are.equal(3, upgraded.schemaVersion)
  assert.are.equal(2, old.schemaVersion)
  assert.are.equal(200, upgraded.wallet.beriBalance)
  local stats = schema.history_stats(upgraded)
  assert.are.same({ max_bounty = true, net_kills = true, total_bounty = true }, stats.dirtyBoards)
  assert.are.equal(-4, stats.netKills)
  assert.are.equal(12100, stats.maxBounty)
  assert.are.equal(12340, stats.totalBounty)
  assert.are.equal(upgraded.revision, stats.boardRevisions.net_kills)
  assert.are.equal(0, upgraded.activity.signIn.claimedDays)
  upgraded.activity.permanentTasks.claimed.like = true
  assert.are.same(upgraded, schema.upgrade_profile(upgraded))
  upgraded.schemaVersion = 4
  local rejected, reason = schema.upgrade_profile(upgraded)
  assert.is_nil(rejected)
  assert.are.equal("unsupported_schema_version", reason)
  upgraded.schemaVersion = 3
  upgraded.activity.signIn.claimedDays = -1
  assert.is_nil(schema.upgrade_profile(upgraded))
end)

it("M3 正式击沉只推进有变动的战绩修订，重读保留待补标记，钱包消费不增赏金", function()
  local bus = start_two()
  local before = schema.history_stats(bus:profile())
  assert.are.equal(60, before.maxBounty)
  assert.is_true(before.dirtyBoards.max_bounty)
  sink(bus, "alpha", "bravo")
  bus:drain()
  local profile = assert(schema.upgrade_profile(bus:profile()))
  local stats = schema.history_stats(profile)
  assert.are.equal(1, stats.netKills)
  assert.are.equal(-1, schema.history_stats(bus:profile("bravo")).netKills)
  assert.are.equal(60, stats.totalBounty)
  assert.is_true(stats.revision > before.revision)
  assert.is_true(stats.dirtyBoards.net_kills and stats.dirtyBoards.total_bounty)
  assert.are.equal(before.boardRevisions.max_bounty, stats.boardRevisions.max_bounty)
  local written = bus.bridge.store:apply_account_mutation({
    accountKey = "alpha", entryId = bus:session().entryId,
    mutator = function(draft)
      draft.wallet.beriBalance = draft.wallet.beriBalance - 100
      return true
    end,
  }, bus.now)
  assert.is_true(written.ok)
  assert.are.same(stats, schema.history_stats(bus:profile()))
end)

local history = require("common.domain.history_rank_schema")

local function archive_engine()
  local port = require("tests.support.m3_test_helpers").make_archive_port()
  local function board_by_archive(name)
    for id, spec in pairs(history.BOARD_SPECS) do
      if spec.archiveName == name then
        return id
      end
    end
    return nil
  end
  port.fetchHandler = function(name, limit)
    local boardId = board_by_archive(name)
    local rows = {}
    for ref, values in pairs(port.records) do
      local raw = values[name]
      if raw ~= nil and boardId ~= nil then
        local decoded = history.decode_board_value(boardId, raw)
        if decoded ~= nil then
          rows[#rows + 1] = {
            rank_key = ref:match("^player:(.+)$") or ref,
            raw = raw,
            value = decoded,
          }
        end
      end
    end
    table.sort(rows, function(a, b)
      if a.value ~= b.value then
        return a.value > b.value
      end
      return a.rank_key < b.rank_key
    end)
    local result = {}
    for index = 1, math.min(#rows, limit or 100) do
      result[index] = {
        rank_key = rows[index].rank_key,
        score = rows[index].raw,
        ranking = index,
      }
    end
    return "ok", result
  end
  local bridge = require("server.host.history_rank_bridge")
  return port, function(profiles, hooks)
    hooks.history = bridge.new(profiles, { port = port })
  end
end

it("M3 含特殊字符的玩家击沉后重进，三张历史榜均能认出本人", function()
  local id = "a+b/c"
  local port, configure = archive_engine()
  assert.is_table(port)
  local opts = { configureHooks = configure, playerId = id }
  local bus = start_two(nil, nil, nil, opts)
  sink(bus, id, "bravo")
  bus:drain()
  bus.server.hooks.onSessionCleanup = bus.saveOnCleanup
  bus.players.PlayerRemoving:emit(bus.player)
  bus:drain()
  local nextBus = start_two(nil, bus, bus.now + 1, opts)
  local snapshot = nextBus.client.syncState.currentSnapshot
  for _, tab in ipairs(history.BOARD_ORDER) do
    nextBus.client:send_message(sea.build_stats_request(snapshot, tab, "history", tab))
    nextBus:drain()
    local msg = last_message(nextBus, "stats_sync", "history")
    assert.are.equal(id, msg.selfPlayerId)
    local model = require("client.rules.stats_panel_view").build_history(msg)
    assert.are.equal(id, assert(model.pinnedSelfRow, tab).playerId)
  end
end)

it("M3 只向自定义存档投递玩家已落盘的变化项，同键合并且已有更高赏格不降写", function()
  local port, configure = archive_engine()
  local ref = port:player_ref("alpha")
  port:set_raw(ref, "se_cannon100_hist_max_bounty", 1000)
  port:set_raw(
    ref,
    "se_cannon100_hist_net_kills",
    history.encode_board_value(history.BOARD_IDS.NET_KILLS, 5)
  )
  local bus = start_two(nil, nil, nil, { configureHooks = configure })
  sink(bus, "alpha", "bravo")
  assert.is_nil(port:peek_raw(ref, "se_cannon100_hist_total_bounty"))
  bus:drain()
  bus:step(61)
  bus:drain()
  assert.are.equal(60, port:peek_raw(ref, "se_cannon100_hist_total_bounty"))
  assert.are.equal(1000, port:peek_raw(ref, "se_cannon100_hist_max_bounty"))
  assert.are.equal(
    history.encode_board_value(history.BOARD_IDS.NET_KILLS, 1),
    port:peek_raw(ref, "se_cannon100_hist_net_kills")
  )
  assert.is_nil(port:peek_raw("bravo", "se_cannon100_hist_total_bounty"))
  assert.are.equal(0, port:count_writes("se_cannon100_hist_max_bounty"))
  assert.are.equal(1, port:count_writes("se_cannon100_hist_total_bounty"))
  assert.are.equal(1, port:count_writes("se_cannon100_hist_net_kills"))
  assert.are.same({}, bus:profile().historyRank.dirtyBoards)
  bus:step(61)
  bus:drain()
  assert.are.equal(1, port:count_writes("se_cannon100_hist_total_bounty"))
  assert.are.equal(1, port:count_writes("se_cannon100_hist_net_kills"))
end)

it("M3 历史面板经正式消息查询，贡献榜回落最大赏格，读失败与空榜有别", function()
  local port, configure = archive_engine()
  local bus = start_two(nil, nil, nil, { configureHooks = configure })
  local snapshot = bus.client.syncState.currentSnapshot
  local function query(tab)
    bus.client:send_message(sea.build_stats_request(snapshot, "query-" .. tab, "history", tab))
    bus:drain()
    local msg = assert(last_message(bus, "stats_sync", "history"))
    assert.is_true(sea.valid_message(msg, snapshot))
    assert.are.equal(tab, msg.requestedTabId)
    assert.are.equal("alpha", msg.selfPlayerId)
    return msg
  end
  local result = query("contribution")
  assert.is_false(result.contributionVerified)
  assert.are.same({ max_bounty = { { rank = 1, rank_key = "alpha", value = 60 } } }, result.entriesByBoard)
  local empty = query("total_bounty")
  assert.are.same({ total_bounty = {} }, empty.entriesByBoard)
  assert.is_nil(empty.reason)
  port.fetchFaults["se_cannon100_hist_net_kills"] = {
    { status = "unavailable", reason = "rank_unavailable" },
  }
  bus:step(61)
  bus:drain()
  assert.are.equal("history_unavailable", query("net_kills").reason)
end)

it("M3 退局取最后落盘战绩，失败留脏，重新入场后补齐且已同步的榜不重复写", function()
  local port, configure = archive_engine()
  local ref = port:player_ref("alpha")
  local opts = { configureHooks = configure }
  local bus = start_two(nil, nil, nil, opts)
  sink(bus, "alpha", "bravo")
  bus:drain()
  port:queue_write_fault(ref, "se_cannon100_hist_total_bounty", "unavailable", "leave_timeout")
  bus.server.hooks.onSessionCleanup = bus.saveOnCleanup
  bus.players.PlayerRemoving:emit(bus.player)
  bus:drain()
  assert.are.equal(
    history.encode_board_value(history.BOARD_IDS.NET_KILLS, 1),
    port:peek_raw(ref, "se_cannon100_hist_net_kills")
  )
  assert.are.equal(1, port:count_writes("se_cannon100_hist_total_bounty"))
  assert.is_nil(port:peek_raw(ref, "se_cannon100_hist_total_bounty"))
  local nextBus = start_two(nil, bus, bus.now + 1, opts)
  nextBus:drain()
  assert.are.equal(60, port:peek_raw(ref, "se_cannon100_hist_total_bounty"))
  assert.are.equal(2, port:count_writes("se_cannon100_hist_total_bounty"))
  assert.are.equal(1, port:count_writes("se_cannon100_hist_net_kills"))
  assert.are.equal(1, port:count_writes("se_cannon100_hist_max_bounty"))
  assert.are.same({}, nextBus:profile().historyRank.dirtyBoards)
end)

it("M3 查询发出后换连接或退局，迟到的历史页不得发往下一代", function()
  local _, configure = archive_engine()
  local bus = start_two(nil, nil, nil, { configureHooks = configure })
  local oldSnapshot = bus.client.syncState.currentSnapshot
  local staleRequest = sea.build_stats_request(oldSnapshot, "old", "history", "net_kills")
  bus.server:relay_client(bus.player)
  bus:drain()
  bus.remote.OnServerEvent:emit(bus.player, staleRequest)
  bus:drain()
  assert.is_nil(last_message(bus, "stats_sync", "history"))
  local currentSnapshot = bus.client.syncState.currentSnapshot
  bus.client:send_message(sea.build_stats_request(currentSnapshot, "current", "history", "net_kills"))
  bus:drain()
  local current = assert(last_message(bus, "stats_sync", "history"))
  assert.are.equal("current", current.requestId)
  bus.players.PlayerRemoving:emit(bus.player)
  bus:drain()
  bus.remote.OnServerEvent:emit(
    bus.player,
    sea.build_stats_request(currentSnapshot, "gone", "history", "net_kills")
  )
  bus:drain()
  assert.are.equal(current, last_message(bus, "stats_sync", "history"))
end)

it("M3 存档回执排队时主档新增击沉，只清旧修订并在下个窗口同步新值", function()
  local port, configure = archive_engine()
  local ref = port:player_ref("alpha")
  local bus = start_two(nil, nil, nil, { configureHooks = configure })
  sink(bus, "alpha", "bravo")
  bus:drain()
  bus:step(61)
  assert.is_true(bus:drain_until(function()
    return port:peek_raw(ref, "se_cannon100_hist_total_bounty") == 60
  end))
  local before = bus:profile().historyRank.boardRevisions.net_kills
  local result = bus.bridge.store:apply_account_mutation({
    accountKey = "alpha", entryId = bus:session().entryId,
    mutator = function(draft)
      draft.statistics.history.kills = draft.statistics.history.kills + 1
      return true
    end,
  }, bus.now)
  assert.is_true(result.ok)
  bus:drain()
  local rank = bus:profile().historyRank
  assert.is_true(rank.boardRevisions.net_kills > before)
  assert.are.same({ net_kills = true }, rank.dirtyBoards)
  bus:step(61)
  bus:drain()
  assert.are.equal(
    history.encode_board_value(history.BOARD_IDS.NET_KILLS, 2),
    port:peek_raw(ref, "se_cannon100_hist_net_kills")
  )
  assert.are.equal(1, port:count_writes("se_cannon100_hist_total_bounty"))
  assert.are.same({}, bus:profile().historyRank.dirtyBoards)
end)

local signal = require("tests.support.ordered_signal")
local function social_engine()
  local state = { ready = false, count = 5, level = 4, reads = 0 }
  local player
  local function equip(_, who)
    player = who
    player.MapLikeChanged, player.MapFavoriteChanged = signal(), signal()
    player.AuthorSubscribeChanged, player.InFanClubChanged = signal(), signal()
    function player:IsMapLiked() return state.liked == true end
    function player:IsMapFavorited() return state.favorite == true end
    function player:IsInFanClub() return state.level > 0 end
  end
  local social = { ShareMap = signal() }
  function social:IsShareStatsReady(who)
    assert.are.equal(player, who)
    return state.ready
  end
  function social:GetMapShareEnterCount(who)
    state.reads = state.reads + 1
    assert.are.equal(player, who)
    return state.count
  end
  local commodity = { FanClubStatusChanged = signal() }
  function commodity:GetFanClubLevel(who)
    assert.are.equal(player, who)
    return state.level
  end
  function commodity:IsAuthorFans(who)
    assert.are.equal(player, who)
    return true
  end
  local services = { SocialService = social, CommodityService = commodity }
  local env = setmetatable({ game = { PlaceId = "map", GetService = function(_, name)
    return services[name]
  end } }, { __index = _G })
  local function configure(profiles, hooks)
    local bridge = assert(loadfile("server/host/social_bridge.lua", "t", env))()
    hooks.onPlayerJoined = equip
    hooks.social = bridge.new(profiles)
  end
  state.social, state.commodity = social, commodity
  state.options = { configureHooks = configure }
  return state
end

local function activity_request(bus, id, action)
  local snapshot = bus.client.syncState.currentSnapshot
  local msg = sea.build_activity_request(snapshot, id, action)
  assert.is_true(sea.valid_request(msg, snapshot))
  bus.client:send_message(msg)
  bus:drain()
  local reply = assert(last_message(bus, "activity_sync"))
  assert.is_true(sea.valid_message(reply, snapshot))
  assert.are.equal(id, reply.requestId)
  return reply
end

it("M3 入场未就绪不读邀新，订阅待核实，四级粉丝团只领三级，刷新与签到拒绝伪造", function()
  local state = social_engine()
  local bus = start_two(nil, nil, nil, state.options)
  local msg = assert(last_message(bus, "activity_sync"))
  assert.is_false(msg.runtimeCtx.shareStatsReady)
  assert.are.equal(0, state.reads)
  assert.is_table(msg.state.permanentTasks.pendingVerification.subscribe)
  assert.are.equal(3, msg.state.fanClub.claimedHighestLevel)
  assert.are.equal(4, msg.state.fanClub.pendingVerification.observedLevel)
  assert.are.same({ diamonds = 0, beri = 500 }, msg.state.wallet)
  local forged = sea.build_activity_request(bus.client.syncState.currentSnapshot, "forged", "sign_in")
  forged.grantedDiamonds = 999
  bus.client:send_message(forged)
  bus:drain()
  assert.are.equal(msg, last_message(bus, "activity_sync"))
  local signed = activity_request(bus, "first", "sign_in")
  assert.are.equal(100, signed.state.wallet.diamonds)
  assert.is_true(signed.state.signIn.claimedToday)
  local revision = bus:profile().revision
  local repeated = activity_request(bus, "again", "sign_in")
  assert.are.equal(100, repeated.state.wallet.diamonds)
  assert.are.equal(revision, bus:profile().revision)
  state.ready = true
  local updated = activity_request(bus, "invite", "refresh")
  assert.are.equal(2440, updated.state.wallet.diamonds)
  assert.is_true(updated.state.invite.claimedThresholds[5])
  assert.is_true(updated.version > signed.version)
  assert.are.equal(2440, bus:profile().wallet.diamondBalance)
end)

it("M3 有效分享按北京自然日去重，永久事件各发一次，离场退订后重进沿用主档", function()
  local state = social_engine()
  state.level, state.ready, state.count = 0, true, 1
  local bus = start_two(nil, nil, 16 * 3600 - 5, state.options)
  local player = bus.player
  local share = state.social.ShareMap
  local function balance()
    bus:drain()
    return bus:profile().wallet.diamondBalance
  end
  assert.are.equal(380, balance())
  share:emit(player, "other", 1)
  share:emit(transport.player("alpha"), "map", 1)
  player.AuthorSubscribeChanged:emit(1, 0)
  assert.are.equal(380, balance())
  share:emit(player, "map", 1)
  player.MapLikeChanged:emit(0, 1)
  player.MapFavoriteChanged:emit(0, 1)
  player.AuthorSubscribeChanged:emit(0, 1)
  assert.are.equal(930, balance())
  local writes = #bus.backendFixture.calls
  share:emit(player, "map", 1)
  player.AuthorSubscribeChanged:emit(0, 1)
  assert.are.equal(930, balance())
  assert.are.equal(writes, #bus.backendFixture.calls)
  bus:step(6)
  share:emit(player, "map", 1)
  assert.are.equal(1030, balance())
  local msg = last_message(bus, "activity_sync")
  assert.are.equal(2, msg.state.dailyShare.claimedCount)
  assert.is_true(msg.state.dailyShare.claimedToday)
  assert.is_nil(msg.state.permanentTasks.pendingVerification.subscribe)
  state.level = 2
  state.commodity.FanClubStatusChanged:emit(player, 0, 2)
  bus:drain()
  assert.are.equal(400, bus:profile().wallet.beriBalance)
  bus.server.hooks.onSessionCleanup = bus.saveOnCleanup
  bus.players.PlayerRemoving:emit(player)
  bus:drain()
  assert.are.equal(0, player.MapLikeChanged:listener_count())
  local saved = #bus.backendFixture.calls
  share:emit(player, "map", 1)
  bus:drain()
  assert.are.equal(saved, #bus.backendFixture.calls)
  local again = social_engine()
  again.level, again.ready, again.count = 2, true, 1
  local nextBus = start_two(nil, bus, bus.now + 1, again.options)
  local updated = activity_request(nextBus, "reenter", "refresh")
  assert.are.same({ diamonds = 1030, beri = 400 }, updated.state.wallet)
  assert.is_true(updated.state.permanentTasks.claimed.subscribe)
end)

it("M3 离场补写迟到，租约已释放或已换入场时都要报告失败", function()
  local state = social_engine()
  local bus = start_two(nil, nil, nil, state.options)
  local entry = { accountKey = "alpha", entryId = bus:session().entryId }
  local finish
  bus.server.hooks.onSessionCleanup = function(_, cleanup) finish = cleanup.beforeRelease end
  bus.backendFixture:queue_update_fault(schema.build_storage_key("alpha"), { kind = "before_transform_error" })
  bus.player.AuthorSubscribeChanged:emit(0, 1)
  bus.players.PlayerRemoving:emit(bus.player)
  bus:drain()
  local store = bus.bridge.store
  assert.is_true(store:release_entry(entry, bus.now).ok)
  assert.are.same({ ok = false }, finish(bus.now))
  assert.is_true(store:acquire_entry({
    accountKey = "alpha", entryId = "next", actorKind = constants.ACTOR_KINDS.PLAYER, ownerId = "new-owner",
  }, bus.now).ok)
  assert.are.same({ ok = false }, finish(bus.now))
  assert.are.equal(0, bus:profile().wallet.diamondBalance)
end)

it("M3 换连接后同步已提交活动、丢弃旧请求回包，继续签到及重查邀新", function()
  local state = social_engine()
  local bus = start_two(nil, nil, nil, state.options)
  local snapshot = bus.client.syncState.currentSnapshot
  bus.client:send_message(sea.build_activity_request(snapshot, "previous", "sign_in"))
  bus.server:relay_client(bus.player)
  bus:drain()
  local current = bus.client.syncState.currentSnapshot
  assert.is_true(current.connectionEpoch > snapshot.connectionEpoch)
  for _, received in ipairs(bus.received) do
    if received.type == "activity_sync" then assert.are_not.equal("previous", received.requestId) end
  end
  local msg = assert(last_message(bus, "activity_sync"))
  assert.is_true(sea.valid_message(msg, current))
  assert.is_nil(msg.requestId)
  assert.are.equal(100, msg.state.wallet.diamonds)
  assert.are.equal(1, bus.player.AuthorSubscribeChanged:listener_count())
  local response = activity_request(bus, "again", "sign_in")
  assert.are.equal("already_claimed_today", response.reason)
  state.ready, state.count = true, 3
  bus:step(10)
  bus:drain()
  local ready = assert(last_message(bus, "activity_sync"))
  assert.is_true(ready.runtimeCtx.shareStatsReady)
  assert.are.equal(1160, ready.state.wallet.diamonds)
  state.ready = false
  local later = activity_request(bus, "late", "refresh")
  assert.is_false(later.runtimeCtx.shareStatsReady)
  assert.is_true(later.state.invite.claimedThresholds[3])
  assert.are.equal(1160, later.state.wallet.diamonds)
end)

it("M3 玩家加入后读档期间的分享、订阅按发生日期入账", function()
  local state = social_engine()
  local bus = start_two(nil, nil, 16 * 3600 - 1, state.options)
  local player = transport.player("guest")
  bus.players.PlayerAdded:emit(player)
  bus.bridge:start_recovery(bus.server, player, bus:session("guest"))
  state.social.ShareMap:emit(player, "map", 1)
  player.AuthorSubscribeChanged:emit(0, 1)
  bus.now = bus.now + 2
  bus:drain()
  local profile = bus:profile("guest")
  assert.are.equal(300, profile.wallet.diamondBalance)
  assert.is_true(profile.activity.permanentTasks.claimed.subscribe)
  state.social.ShareMap:emit(player, "map", 2)
  bus:drain()
  assert.are.equal(400, bus:profile("guest").wallet.diamondBalance)
end)

it("M3 续租退避时分享和订阅在跨日续租成功后按原日期到账", function()
  local state = social_engine()
  local bus = start_two(nil, nil, 16 * 3600 - 1, state.options)
  local store, entry = bus.bridge.store, bus:session().entryId
  bus.backendFixture:queue_update_fault("alpha", { kind = "before_transform_error", message = "311" })
  bus.backendFixture:queue_get_fault("alpha", { message = "311" })
  assert.is_false(store:renew_lease("alpha", entry, bus.now).ok)
  state.social.ShareMap:emit(bus.player, "map", 1)
  bus.player.AuthorSubscribeChanged:emit(0, 1)
  bus:drain()
  assert.are.equal(0, bus:profile().wallet.diamondBalance)
  bus.now = bus.now + 5
  assert.is_true(store:renew_lease("alpha", entry, bus.now).ok)
  bus:step(1)
  bus:drain()
  local msg = activity_request(bus, "after", "refresh")
  assert.are.equal(300, msg.state.wallet.diamonds)
  assert.is_false(msg.state.dailyShare.claimedToday)
  assert.is_true(msg.state.permanentTasks.claimed.subscribe)
end)

it("M3 分享写失败按原日期补发，签到丢失写回执回读一次，重复请求只回当前进度", function()
  local state = social_engine()
  local bus = start_two(nil, nil, 16 * 3600 - 1, state.options)
  local key = schema.build_storage_key("alpha")
  bus.backendFixture:queue_update_fault(key, { kind = "before_transform_error" })
  state.social.ShareMap:emit(bus.player, "map", 1)
  bus:drain()
  assert.are.equal(0, bus:profile().wallet.diamondBalance)
  bus:step(5)
  bus:drain()
  assert.are.equal(100, bus:profile().wallet.diamondBalance)
  local progress = activity_request(bus, "after", "refresh")
  assert.is_false(progress.state.dailyShare.claimedToday)
  state.social.ShareMap:emit(bus.player, "map", 1)
  bus:drain()
  assert.are.equal(200, bus:profile().wallet.diamondBalance)
  bus.backendFixture:queue_update_fault(key, { kind = "unknown_after_commit" })
  local paid = activity_request(bus, "sign", "sign_in")
  assert.are.equal(300, paid.state.wallet.diamonds)
  local calls = #bus.backendFixture.calls
  assert.are.equal(300, activity_request(bus, "sign", "sign_in").state.wallet.diamonds)
  assert.are.equal(calls, #bus.backendFixture.calls)
  assert.are.equal(1, bus:profile().activity.signIn.claimedDays)
end)

it("M3 签到写失败立即回原余额与原因，订阅在途写失败可在离场释放前补齐", function()
  local state = social_engine()
  local bus = start_two(nil, nil, nil, state.options)
  local key = schema.build_storage_key("alpha")
  local function fault()
    bus.backendFixture:queue_update_fault(key, { kind = "before_transform_error" })
  end
  fault()
  local rejected = activity_request(bus, "failed", "sign_in")
  assert.are.equal("save_failed", rejected.reason)
  assert.are.equal(0, rejected.state.wallet.diamonds)
  assert.is_false(rejected.state.signIn.claimedToday)
  local paid = activity_request(bus, "again", "sign_in")
  assert.are.equal(100, paid.state.wallet.diamonds)
  fault()
  bus.server.hooks.onSessionCleanup = bus.saveOnCleanup
  bus.player.AuthorSubscribeChanged:emit(0, 1)
  bus.players.PlayerRemoving:emit(bus.player)
  bus:drain()
  local again = social_engine()
  local rejoined = start_two(nil, bus, bus.now + 1, again.options)
  local msg = activity_request(rejoined, "verify", "refresh")
  assert.are.equal(300, msg.state.wallet.diamonds)
  assert.is_true(msg.state.permanentTasks.claimed.subscribe)
end)

it("M3 正式海图恢复后从北、南分流，击沉复活选下一空港并保留本次活动进度", function()
  local state = social_engine()
  local configure = state.options.configureHooks
  local scene = seaMap.get_scene()
  state.options.configureHooks = function(profiles, hooks)
    configure(profiles, hooks)
    hooks.combat.scene = scene
  end
  local bus = start_two(nil, nil, nil, state.options)
  assert.are.same({ 1, 1, 0, 0 }, count_harbors(bus.server))
  local first = bus:session().voyageId
  sink(bus, "bravo", "alpha")
  bus:drain()
  local signed = activity_request(bus, "in-death", "sign_in")
  assert.are.equal(100, signed.state.wallet.diamonds)
  for _ = 1, 20 do
    bus:step(1)
    bus:drain()
    if not bus:session().combat.death then break end
  end
  assert.are_not.equal(first, bus:session().voyageId)
  assert.are.same({ 0, 0, 1, 0 }, count_harbors(bus.server))
  local after = activity_request(bus, "after-revive", "refresh")
  assert.is_true(after.state.signIn.claimedToday)
  assert.are.equal(100, after.state.wallet.diamonds)
  assert.are.equal(1, bus.player.AuthorSubscribeChanged:listener_count())
end)

it("M3 七次跨日重进只领七轮活动，按首次人数从三人补至五人", function()
  local bus, state
  for day = 1, 7 do
    state = social_engine()
    state.liked, state.favorite, state.level = true, true, 0
    bus = start_two(nil, bus, day * 86400, state.options)
    if day == 1 then bus.player.AuthorSubscribeChanged:emit(0, 1) end
    state.social.ShareMap:emit(bus.player, "map", day)
    local signed = activity_request(bus, "sign", "sign_in")
    assert.are.equal(day, signed.state.signIn.claimedDays)
    assert.are.equal(day, signed.state.dailyShare.claimedCount)
    if day < 7 then
      if day == 1 then bus.server.hooks.onSessionCleanup = bus.saveOnCleanup end
      bus.players.PlayerRemoving:emit(bus.player)
      bus:drain()
    end
  end
  assert.are.equal(5450, bus:profile().wallet.diamondBalance)
  state.ready, state.count = true, 3
  assert.are.equal(6510, activity_request(bus, "three", "refresh").state.wallet.diamonds)
  state.count = 5
  assert.are.equal(7790, activity_request(bus, "five", "refresh").state.wallet.diamonds)
end)

it("M3 邀新三人档回读只剩一人标记，升到五人只补五人档", function()
  local state = social_engine()
  local bus = start_two(nil, nil, nil, state.options)
  state.ready, state.count = true, 3
  assert.are.equal(1060, activity_request(bus, "three", "refresh").state.wallet.diamonds)

  local env = bus.bridge.isolation
  local key = schema.build_storage_key("alpha")
  local profile = bus.backendFixture:peek_raw(env.dataStoreName, env.testScope, key)
  profile.activity.invite.claimedThresholds = { [1] = true }
  bus.backendFixture:seed_raw(env.dataStoreName, env.testScope, key, profile)

  state.count = 5
  local updated = activity_request(bus, "five", "refresh").state
  assert.are.equal(2340, updated.wallet.diamonds)
  assert.is_true(updated.invite.claimedThresholds[3])
  assert.are.equal(2340, bus:profile().activity.invite.totalGrantedDiamonds)
end)

it("M3 存档回读浮点整数和字符串档位后，签到与分享连续、邀新与粉丝团不重复入账", function()
  local state = social_engine()
  state.ready = true
  local bus = start_two(nil, nil, nil, state.options)
  state.social.ShareMap:emit(bus.player, "map", 1)
  activity_request(bus, "first", "sign_in")
  bus.server.hooks.onSessionCleanup = bus.saveOnCleanup
  bus.players.PlayerRemoving:emit(bus.player)
  bus:drain()
  local env = bus.bridge.isolation
  local key = schema.build_storage_key("alpha")
  local profile = bus.backendFixture:peek_raw(env.dataStoreName, env.testScope, key)
  local data = profile.activity
  data.signIn.claimedDays, data.dailyShare.claimedCount = 1.0, 1.0
  data.signIn.lastClaimDayIndex = data.signIn.lastClaimDayIndex + 0.0
  data.grantedTotals.diamonds = data.grantedTotals.diamonds + 0.0
  data.grantedTotals.beri = data.grantedTotals.beri + 0.0
  data.invite.totalGrantedDiamonds = data.invite.totalGrantedDiamonds + 0.0
  data.fanClub.totalGrantedBeri = data.fanClub.totalGrantedBeri + 0.0
  data.signIn.claimedHistory.__count = 1
  data.invite.highestObservedCount = 5.0
  data.invite.claimedThresholds = { ["1"] = true, ["3"] = true, ["5"] = true }
  data.fanClub.claimedHighestLevel, data.fanClub.highestObservedLevel = 3.0, 4.0
  bus.backendFixture:seed_raw(env.dataStoreName, env.testScope, key, profile)
  local again = social_engine()
  again.ready = true
  local nextBus = start_two(nil, bus, bus.now + 86400, again.options)
  assert.are.equal(0, nextBus:profile().activity.signIn.lastClaimDayIndex)
  local msg = activity_request(nextBus, "second", "sign_in")
  assert.are.equal(2, msg.state.signIn.claimedDays)
  assert.are.equal(1, msg.state.dailyShare.claimedCount)
  assert.is_true(msg.state.invite.claimedThresholds[5])
  assert.are.same({ diamonds = 2740, beri = 500 }, msg.state.wallet)
  local saved = nextBus:profile().activity
  assert.are.same({ diamonds = 2740, beri = 300 }, saved.grantedTotals)
  assert.are.equal(2340, saved.invite.totalGrantedDiamonds)
  assert.are.equal(300, saved.fanClub.totalGrantedBeri)
end)
