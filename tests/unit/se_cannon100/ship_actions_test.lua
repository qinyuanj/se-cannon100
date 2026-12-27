local combat = require("common.m1.combat_protocol")
local scene = require("common.m1.scene_config").get_scene()
local fixture = require("tests.support.combat_runtime_fixture")
local registry = require("server.rules.session_registry")
local schema = require("server.rules.profile_schema")
local control = require("server.rules.ship_control")
local protocol = require("common.m0.protocol")

local function start()
  local receipts = {}
  local bus = fixture.start({ combat = { scene = scene, sweep = function() end } }, {
    onWeaponReceipt = function(_, msg) receipts[#receipts + 1] = msg end,
  })
  return bus, receipts
end

local function player(bus)
  return registry.get_session(bus.server.registry, "alpha")
end

describe("战舰动作", function()
  it("主档恢复保留四分之一经验、技能顺序和已购弹种，重新挂接不回满血", function()
    local bus = fixture.start({
      requiresRecovery = function() return true end,
      combat = { scene = scene, sweep = function() end },
    })
    local record = schema.create_new_profile({
      accountKey = "alpha", ownerId = "owner", nowSeconds = 5,
      isolation = { mapId = "m1", environment = "studio_test", testScope = "test", dataStoreName = "test",
        testAccountAlias = "alpha" },
    })
    record.testProgress = 10
    record.growth = { level = 2.0, xpQuarters = 301.0, skills = { 10.0, 19.0 }, choices = {} }
    record.wallet.beriBalance = 320.0
    record.equipment = { ammoId = 2.0, owned = { 1.0, 6.0, 14.0, 20.0, 2.0 } }
    local restored = assert(schema.upgrade_profile(record))
    local data = schema.to_session_profile_data(restored)
    bus.server:complete_recovery("alpha", data)
    local snapshot = bus.client.syncState.currentSnapshot
    local combatState = snapshot.combat
    assert.are.equal(10, snapshot.confirmedProgress)
    assert.are.same({ 600, 600, 2 }, { combatState.hp, combatState.maxHp, combatState.ammoId })
    assert.are.same({ 1, 2 }, combatState.ownedAmmo)
    assert.are.same({
      level = 2, experience = 75.25, balance = 320, skills = { 10, 19 }, choices = {}, pendingChoices = 0,
    }, combatState.growth)
    bus.server:update_ship_pose("alpha", { x = 0, y = 0, z = 0 }, 0)
    bus.client:send_weapon_intent({ weapon = "cannon", aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1 })
    bus:step(0)
    assert.are.equal(10, player(bus).combat.cooldowns.cannon)
    local state = player(bus).combat
    state.hp = 520
    bus.server:update_combat_state(player(bus), state)
    bus.server:complete_recovery("alpha", data)
    assert.are.equal(520, player(bus).combat.hp)
    assert.are.equal(10, player(bus).combat.cooldowns.cannon)
    assert.are.equal(1, registry.get_occupied_capacity(bus.server.registry))
  end)

  it("待处理阵亡重进只恢复本人阵亡记录，补发不占泊位也不能操船", function()
    local bus = fixture.start({ requiresRecovery = function() return true end })
    local pending = { deathId = "other:voyage:1:death", reviveAtSeconds = 42 }
    bus.drop = "sync_snapshot"
    bus.server:complete_recovery("alpha", { pendingDeath = pending })
    bus:step(1.1)
    local state = bus.client.syncState
    assert.are.same({ id = pending.deathId, reviveAt = 42 }, state.currentSnapshot.combat.death)
    assert.are.equal(0, state.currentSnapshot.combat.hp)
    assert.is_false(state.hasAuthorizedShip)
    assert.is_nil(bus.client:send_ship_action({ action = "sprint" }))
    assert.are.equal(0, registry.get_occupied_capacity(bus.server.registry))
    assert.is_nil(next(bus.server.areaState.objects))
  end)

  it("冲刺只从受理时刻起算，丢回执重发不延长时间，也不生成齐射", function()
    local bus, results = start()
    local first = bus.client:send_ship_action({ action = "sprint" })
    bus.drop = "ship_action_receipt"
    bus:step(0.25)
    assert.are.equal(10.25, player(bus).combat.sprintUntil)
    assert.is_nil(bus.client.syncState.currentSnapshot.combat.sprintUntil)
    bus:step(1)
    local view = bus.client.syncState.currentSnapshot.combat
    assert.are.equal(1, #results)
    assert.are.equal(first.operationId, results[1].operationId)
    assert.are.equal(10.25, view.sprintUntil)
    assert.are.equal(35.25, view.cooldowns.sprint)
    assert.is_nil(next(bus.server.areaState.shotsBySalvo))
    bus.client:send_ship_action({ action = "sprint" })
    bus:step(1)
    assert.are.equal("cooldown", results[2].reason)
    assert.are.equal(35.25, player(bus).combat.cooldowns.sprint)
    bus:step(28)
    bus.client:send_ship_action({ action = "sprint" })
    bus:step(0)
    assert.is_true(results[3].accepted)
    assert.are.equal(40.25, player(bus).combat.sprintUntil)
  end)

  it("冲刺跨过期物理步只在有效区间内加倍，停船与超时沿用输入约束", function()
    local state = control.new()
    local ship = { accountKey = "alpha", entryId = "e", voyageId = "v" }
    control.register_ship(state, ship, 9.7)
    local input = protocol.build_control_input({
      entryId = "e", voyageId = "v", inputSeq = 1, dirX = 0, dirZ = 1,
      throttle = 1, isStop = false,
    })
    assert.is_true(control.submit_input(state, ship, input, 9.7).accepted)
    local sessions = { alpha = { voyageId = "v", combat = { sprintUntil = 10 } } }
    local function move(now)
      return control.step(state, 0.2, now, nil, sessions).ships[1].position.z
    end
    assert.is_near(4, move(9.9), 1e-6)
    assert.is_near(7, move(10.1), 1e-6)
    assert.is_near(7, move(10.3), 1e-6)
  end)

  it("客户端不能指定冲刺时长、伪造弹种所有权或重放旧代次动作", function()
    local bus, results = start()
    local msg = bus.client:send_ship_action({ action = "select_ammo", ammoId = 2 })
    bus:step(0)
    assert.are.equal("ammo_locked", results[1].reason)
    assert.are.equal(1, player(bus).combat.ammoId)
    for _, field in ipairs({ "sprintUntil", "cooldownUntil", "target", "ownedAmmo", "weapon" }) do
      local invalid = combat.copy(msg)
      invalid.operationId = field
      invalid[field] = 10
      bus.remote:FireServer(invalid)
    end
    bus.client:send_ship_action({ action = "sprint" })
    bus.player.OnRelay:emit()
    bus:step(0)
    assert.is_nil(player(bus).combat.sprintUntil)
    assert.are.equal(1, #results)
  end)

  it("已购实心弹与霰弹切换共用装填，在途弹和重放都保留发射时的属性", function()
    local bus, results = start()
    local source = player(bus)
    source.combat.ownedAmmo = { 1, 2 }
    bus.server:update_combat_state(source, source.combat)
    bus.server:update_ship_pose("alpha", { x = 0, y = 0, z = 0 }, 0)
    local cannon = { weapon = "cannon", aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1 }
    bus.client:send_weapon_intent(cannon)
    local change = bus.client:send_ship_action({ action = "select_ammo", ammoId = 2 })
    bus:step(0)
    local shot = bus.server.areaState.shotsBySalvo[results[1].salvo.id]
    assert.are.same({ 40, 3 }, { shot.damage, shot.radius })
    assert.are.equal(2, bus.client.syncState.currentSnapshot.combat.ammoId)
    assert.are.equal(11, player(bus).combat.cooldowns.cannon)
    bus.client:send_ship_action({ action = "select_ammo", ammoId = 1 })
    bus:step(0)
    bus.remote:FireServer(change)
    assert.are.equal(1, player(bus).combat.ammoId)
    bus.client:send_ship_action({ action = "select_ammo", ammoId = 2 })
    bus:step(6)
    bus.client:send_weapon_intent(cannon)
    bus:step(0)
    local solid = bus.server.areaState.shotsBySalvo[results[#results].salvo.id]
    assert.are.same({ 80, 1 }, { solid.damage, solid.radius })
  end)
end)
