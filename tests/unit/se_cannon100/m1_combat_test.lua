local fixture = require("tests.support.combat_runtime_fixture")
local registry = require("server.rules.session_registry")
local combat = require("common.protocol.combat_protocol")
local scene = require("common.domain.scene_config").get_scene()

local function pos(x, z, y)
  return { x = x, y = y or 0, z = z }
end

local function tap(weapon)
  return { weapon = weapon, aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1 }
end

local function start(sweep, nearTerrain)
  local receipts, hits = {}, {}
  local bus = fixture.start({
    combat = { scene = scene, sweep = sweep or function() end, nearTerrain = nearTerrain },
  }, {
    onWeaponReceipt = function(_, receipt) receipts[#receipts + 1] = receipt end,
    onAreaChanged = function(_, _, hit)
      if hit then hits[#hits + 1] = hit end
    end,
  })
  bus.receipts, bus.hits = receipts, hits
  return bus
end

local function target(bus, x, z, heading)
  local server = bus.server
  local bot = assert(server:register_bot({ accountKey = "target" }).session)
  server:update_ship_pose("target", pos(x, z), heading or 0)
  bus:step(0)
  return bot.voyageId
end

local function fire(bus, intent)
  local request = assert(bus.client:send_weapon_intent(intent))
  bus:step(0)
  local receipt = assert(bus.receipts[#bus.receipts])
  assert.are.equal(request.operationId, receipt.operationId)
  return receipt, request
end

local function change(bus, account, fields)
  local session = registry.get_session(bus.server.registry, account)
  for k, value in pairs(fields) do session.combat[k] = value end
  return assert(bus.server:update_combat_state(session, session.combat))
end

local function bot_fire(bus, weapon, id)
  local session = registry.get_session(bus.server.registry, "target")
  local msg = combat.build_weapon_intent(session.entryId, session.voyageId, id, tap(weapon), session.connectionEpoch)
  return bus.server:submit_weapon_intent(session, msg).message
end

describe("M1 服务端实弹", function()
  it("整轮包围盒查岛港，港墙先于门线挡弹，空查询保留门线，查询失败保留扫球", function()
    local parts = require("tests.support.ship_probe_fixture")
    local island, harbor, wall = {}, {}, { Name = scene.harbor.gates[1].name }
    local physics = {}
    local casts, mode, bounds
    function physics:GetPartBoundsInBox(center, size, params)
      if mode == "error" then error("查询不可用") end
      bounds = { center = center.Position, size = size, params = params }
      return mode == "wall" and { wall } or {}
    end
    function physics:Spherecast(origin, radius, delta, params)
      casts = casts + 1
      assert.are.same({ island, harbor }, params.FilterDescendantsInstances)
      if origin.z >= 20 and origin.z + delta.z <= 20 then
        local center = origin + delta * ((20 - origin.z) / delta.z)
        local normal = parts.vector(0, 0, 1)
        return { Instance = wall, Normal = normal, Position = center + normal * radius }
      end
    end
    local services = {
      World = { FindFirstChild = function(_, name) return name == scene.island.name and island or harbor end },
      PhysicsService = physics,
    }
    local env = setmetatable({
      game = { GetService = function(_, name) return services[name] end },
      RaycastParams = { New = function() return {} end },
      OverlapParams = { New = function() return {} end },
      CFrame = { New = parts.cframe },
      Enums = { RaycastFilterType = { Include = 1 } },
      Vector3 = { New = parts.vector },
    }, { __index = _G })
    local cast = assert(loadfile("server/host/projectile_cast.lua", "t", env))()
    local function shoot(query)
      casts, mode, bounds = 0, query, nil
      local bus = start(cast.new(scene))
      bus.server:update_ship_pose("alpha", pos(169.5, 38), 180)
      fire(bus, tap("cannon"))
      fire(bus, tap("torpedo"))
      bus:step(1.5)
      assert.are.equal(4, #bus.hits)
      for _, hit in ipairs(bus.hits) do
        if query == "empty" then
          assert.is_near(151.5, hit.position.x - hit.position.z, 1e-5)
          assert.are.equal(0, hit.radius)
        else
          assert.is_near(20, hit.position.z, 1e-5)
        end
      end
    end
    shoot("wall")
    assert.are.equal(1, bounds.params.FilterType)
    assert.are.same({ island, harbor }, bounds.params.FilterDescendantsInstances)
    assert.is_true(math.abs(bounds.center.z - 20) < bounds.size.z / 2)
    shoot("error")
    assert.is_true(casts > 0)
    shoot("empty")
    assert.are.equal(0, casts)
  end)

  it("十杀扩大水下受击边界和发射阵列，十一杀保持倍率", function()
    for _, streak in ipairs({ 9, 10, 11 }) do
      local bus = start()
      local id = target(bus, 1.8, 25)
      change(bus, "target", { streak = streak })
      change(bus, "alpha", { streak = streak })
      local shot = fire(bus, tap("torpedo"))
      bus:step(shot.salvo.duration)
      assert.are.equal(streak == 9 and 500 or 400, bus.client.syncState.area.objects[id].hp)
      assert.is_near(streak == 9 and 1 or 1.5, shot.salvo.scale ^ 3, 1e-6)
      assert.is_near(-0.5 * shot.salvo.scale, shot.salvo.origin.y, 1e-6)
    end
  end)

  it("港外按船头发射三炮，重复请求不重发，三弹分别扣血并从区域清除", function()
    local bus = start()
    bus.server:update_ship_pose("alpha", pos(0, 0), 0)
    local id = target(bus, 0, 25)
    local shot, request = fire(bus, tap("cannon"))
    assert.is_true(shot.accepted, shot.reason)
    assert.are.same({ 1, 2, 3 }, shot.salvo.inFlight)
    assert.are.equal(11, shot.cooldownUntil)
    bus.remote:FireServer(request)
    bus:step(0.5)
    local area = bus.client.syncState.area.objects
    assert.are.equal(500, area[id].hp)
    assert.are.equal(5, area[shot.salvo.id].firedAt)
    assert.are.equal("cooldown", fire(bus, tap("cannon")).reason)
    bus:step(0.75)
    assert.is_nil(area[shot.salvo.id])
    assert.are.equal(380, area[id].hp)
    assert.are.equal(380, registry.get_session(bus.server.registry, "target").combat.hp)
    assert.are.equal(3, #bus.hits)
    for i, hit in ipairs(bus.hits) do
      assert.are.equal(i, hit.shotIndex)
      assert.are.equal(id, hit.targetVoyageId)
      assert.are.equal(500 - i * 40, hit.hp)
    end
  end)

  it("港内禁攻不耗装填，出港后单管鱼雷直击只扣一次", function()
    local bus = start()
    bus.server:update_ship_pose("alpha", scene.harbor.berths[1], 0)
    local denied = fire(bus, tap("torpedo"))
    assert.are.equal("in_harbor", denied.reason)
    assert.is_nil(denied.cooldownUntil)
    bus.server:update_ship_pose("alpha", pos(0, 0), 0)
    local id = target(bus, 0, 20)
    local shot = fire(bus, tap("torpedo"))
    assert.is_true(shot.accepted, shot.reason)
    assert.are.equal(15, shot.cooldownUntil)
    bus:step(1)
    assert.are.equal(1, #bus.hits)
    assert.are.equal(2.5, bus.hits[1].radius)
    assert.are.equal(400, bus.hits[1].hp)
    assert.are.equal(400, bus.client.syncState.area.objects[id].hp)
  end)

  it("三发在同一物理步到达，两枚溅射触及船尾，飞行中换实心弹仍从 500 降到 420", function()
    local bus = start()
    local id = target(bus, 0, 30.65)
    local first = fire(bus, tap("cannon"))
    change(bus, "alpha", { ammoId = 2 })
    bus:post(1.25)
    assert.are.equal(0, #bus.hits)
    assert.are.equal(420, registry.get_session(bus.server.registry, "target").combat.hp)
    bus.run.Heartbeat:emit(1.25)
    assert.are.equal(420, bus.client.syncState.area.objects[id].hp)
    assert.are.equal(460, bus.hits[1].hp)
    assert.are.equal(420, bus.hits[2].hp)
    assert.is_nil(bus.hits[3].hp)
    assert.are.equal("grape", first.salvo.ammo)
    bus:step(4.75)
    assert.are.equal("solid", fire(bus, tap("cannon")).salvo.ammo)
  end)

  it("同一枚鱼雷对直击船和旁船各记一击，双方同步各自的剩余生命", function()
    local bus = start()
    local direct = target(bus, 1.4, 20)
    local wing = bus.server:register_bot({ accountKey = "wing" }).session
    bus.server:update_ship_pose("wing", pos(-3.8, 17.1), 0)
    bus:step(0)
    local receipt = fire(bus, tap("torpedo"))
    bus:step(1)
    assert.are.equal(2, #bus.hits)
    for i, id in ipairs({ direct, wing.voyageId }) do
      local hit = bus.hits[i]
      assert.are.equal(receipt.salvo.id, hit.salvoId)
      assert.are.equal(1, hit.shotIndex)
      assert.are.equal(id, hit.targetVoyageId)
      assert.are.equal(400, hit.hp)
      assert.are.equal(400, bus.client.syncState.area.objects[id].hp)
    end
  end)

  it("鱼雷穿过临时宝箱，只有未被树干截断的首枚直击炮弹能开箱", function()
    for _, blocked in ipairs({ false, true }) do
      local bus = start(function(a, b)
        if blocked and a.y > 0 and a.z < 10 and b.z >= 10 then return 1, "树干" end
      end)
      local chest = { kind = "pickup", item = "chest", batch = 1, id = "chest", position = pos(0, 20) }
      local opened = {}
      bus.server.hooks.onChestHit = function(_, item, hit)
        opened[#opened + 1] = { item.id, hit.index }
      end
      assert.is_true(bus.server:publish_area_object(chest))
      fire(bus, tap("torpedo"))
      bus:step(3)
      assert.is_not_nil(bus.client.syncState.area.objects.chest)
      fire(bus, { weapon = "cannon", aimMode = "drag", target = chest.position })
      bus:step(1.5)
      assert.are.same(blocked and {} or { { "chest", 1 } }, opened)
      assert.are.equal(blocked, bus.client.syncState.area.objects.chest ~= nil)
    end
  end)

  it("瞄准点越程、伪造高度和封印均不消耗射击机会，护盾到期后允许受击", function()
    local bus = start()
    local id = target(bus, 0, 20)
    local intent = { weapon = "cannon", aimMode = "drag", target = pos(0, 100) }
    assert.are.equal("out_of_range", fire(bus, intent).reason)
    intent.target = pos(0, 10, 100)
    assert.are.equal("invalid_target", fire(bus, intent).reason)
    change(bus, "alpha", { sealedUntil = 6 })
    assert.are.equal("sealed", fire(bus, tap("cannon")).reason)
    bus:step(1)
    change(bus, "target", { shieldUntil = 7 })
    assert.is_true(fire(bus, tap("torpedo")).accepted)
    bus:step(1)
    assert.are.equal(500, bus.client.syncState.area.objects[id].hp)
    assert.is_true(fire(bus, tap("cannon")).accepted)
    bus:step(1.25)
    assert.is_true(bus.client.syncState.area.objects[id].hp < 500)
  end)

  it("移动靶跨过弹路，先取相对位移的接触，较近岛岸能截断在途鱼雷", function()
    for _, blocked in ipairs({ false, true }) do
      local bus = start(function(a, b)
        if blocked and a.z < 4 and b.z >= 4 then return 1, "岸" end
      end)
      local id = target(bus, -10, 10)
      fire(bus, tap("torpedo"))
      bus.server:update_ship_pose("target", pos(10, 10), 0)
      bus:step(1)
      assert.are.equal(blocked and 500 or 400, bus.client.syncState.area.objects[id].hp)
      assert.are.equal(1, #bus.hits)
    end
  end)

  it("鱼雷在射程末端擦到转正的船舷，横向再远一厘米则落空", function()
    for _, case in ipairs({ { x = 1.70, hp = 400 }, { x = 1.71, hp = 500 } }) do
      local bus = start()
      local id = target(bus, case.x, 62, 359)
      local shot = fire(bus, tap("torpedo"))
      local lastStep = 1 / 64
      bus:step(shot.salvo.duration - lastStep)
      assert.are.equal(0, #bus.hits)
      bus.server:update_ship_pose("target", pos(case.x, 62), 0)
      bus:step(lastStep)
      assert.are.equal(1, #bus.hits)
      assert.are.equal(case.hp, bus.client.syncState.area.objects[id].hp)
    end
  end)

  it("门线压线保护，高抛炮和水下雷都在门线终止", function()
    local bus = start()
    local id = target(bus, 169.5, 18)
    change(bus, "target", { hp = 490 })
    bus.server:update_ship_pose("alpha", pos(169.5, 38), 180)
    bus:step(0)
    assert.are.equal("in_harbor", bot_fire(bus, "torpedo", "gate").reason)
    fire(bus, tap("cannon"))
    fire(bus, tap("torpedo"))
    bus:step(1.5)
    assert.are.equal(495, bus.client.syncState.area.objects[id].hp)
    assert.are.equal(4, #bus.hits)
    for _, hit in ipairs(bus.hits) do
      assert.is_near(151.5, hit.position.x - hit.position.z, 1e-5)
      assert.are.equal(0, hit.radius)
    end
    bus:step(2)
    assert.are.equal(500, bus.client.syncState.area.objects[id].hp)
  end)

  it("沿用旧版仅含当前生命和装填的状态，回港后仍按本船生命上限恢复", function()
    local bus = start()
    local session = registry.get_session(bus.server.registry, "alpha")
    bus.server:update_ship_pose("alpha", scene.harbor.berths[1], 0)
    bus.server:update_combat_state(session, { hp = 493, cooldowns = { cannon = 9 } })
    bus:step(0)
    bus:step(1)
    local status = bus.client.syncState.currentSnapshot.combat
    assert.are.equal(498, status.hp)
    assert.are.equal(500, status.maxHp)
    assert.are.equal(9, status.cooldowns.cannon)
    bus:step(1)
    assert.are.equal(500, bus.client.syncState.currentSnapshot.combat.hp)
  end)

  it("旧版生命更新后继续使用本航次学习的装填技能和皮肤", function()
    local bus = start()
    bus.server:update_ship_pose("alpha", pos(0, 0), 0)
    change(bus, "alpha", {
      skin = "skin_05", maxHp = 600, ammoId = 2, ownedAmmo = { 1, 2 },
      growth = { level = 2, experience = 0, balance = 320, skills = { 10, 19 }, choices = {} },
    })
    local session = registry.get_session(bus.server.registry, "alpha")
    bus.server:update_combat_state(session, { hp = 493, cooldowns = {} })
    local receipt = fire(bus, tap("cannon"))
    assert.are.equal(5, receipt.cooldownUntil - receipt.salvo.firedAt)
    assert.are.equal(90, bus.server.areaState.shotsBySalvo[receipt.salvo.id].damage)
  end)

  it("同一步致命命中先于新请求，只冻结一次，阵亡船已发出的在途弹继续", function()
    local bus = start()
    target(bus, 0, 25, 180)
    local deaths = {}
    bus.server.hooks.onShipSunk = function(_, event) deaths[#deaths + 1] = event end
    change(bus, "alpha", { hp = 40 })
    assert.is_true(bot_fire(bus, "cannon", "kill").accepted)
    bus:step(0.5)
    assert.is_true(fire(bus, tap("torpedo")).accepted)
    assert(bus.client:send_weapon_intent(tap("cannon")))
    bus:step(0.75)
    assert.are.equal(1, #deaths)
    local shooter = registry.get_session(bus.server.registry, "target")
    assert.are.equal("target", deaths[1].attacker)
    assert.are.equal(shooter.entryId, deaths[1].attackerEntryId)
    assert.are.equal(shooter.voyageId, deaths[1].attackerVoyageId)
    assert.are.equal("dead", bus.receipts[2].reason)
    local snapshot = bus.client.syncState.currentSnapshot
    assert.are.equal(0, snapshot.combat.hp)
    assert.is_false(snapshot.controllable)
    assert.are.equal(snapshot.combat.death.id, bus.hits[1].deathId)
    bus:step(1)
    assert.are.equal(400, registry.get_session(bus.server.registry, "target").combat.hp)
    assert.are.equal(1, #deaths)
  end)

  it("离场立即清除余弹，失联仍保留原船并可受击", function()
    local bus = start()
    target(bus, 0, 25, 180)
    local shot = bot_fire(bus, "torpedo", "leave")
    assert.is_true(shot.accepted)
    bus.server:remove_bot("target")
    bus:step(2)
    assert.is_nil(bus.server.areaState.objects[shot.salvo.id])
    assert.are.equal(0, #bus.hits)
    target(bus, 0, 25, 180)
    bus.player.LoseClient:emit()
    assert.is_true(bot_fire(bus, "torpedo", "disconnected").accepted)
    bus:step(2)
    bus.client:retry_sync()
    assert.are.equal(400, bus.client.syncState.currentSnapshot.combat.hp)
  end)

  it("零水平距离只结算一次，过期清理不能抢在物理步前丢弹", function()
    local bus = start()
    local shot = fire(bus, { weapon = "cannon", aimMode = "drag", direction = { x = 0, z = 1 }, rangeFraction = 0 })
    assert.is_true(shot.accepted)
    bus:step(0.01)
    bus:step(0.01)
    assert.are.equal(3, #bus.hits)
    assert.is_nil(bus.server.areaState.objects[shot.salvo.id])
    assert.are.equal(500, bus.client.syncState.currentSnapshot.combat.hp)
  end)
end)
