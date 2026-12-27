local fixture = require("tests.support.combat_runtime_fixture")
local backend = require("tests.support.datastore_fixture")
local registry = require("server.rules.session_registry")
local combat = require("common.m1.combat_protocol")
local scene = require("common.m1.scene_config").get_scene()
local constants = require("common.m0.constants")
local progression = require("server.host.progression")

local function start()
  local bus
  local tasks, receipts = {}, {}
  local services = {
    World = { GetServerTime = function() return bus.now end },
    Task = { Spawn = function(_, fn) tasks[#tasks + 1] = fn end },
    RunService = { IsStudio = function() return true end },
  }
  local env = setmetatable({
    game = { GetService = function(_, name) return services[name] end },
    print = function() end,
  }, { __index = _G })
  local bridge = assert(loadfile("server/host/datastore_bridge.lua", "t", env))().new({
    storage = backend.new():open_handle("progression", "test", "world"),
    leaseTtlSeconds = 300,
  })
  local service = progression.new(bridge)
  bus = fixture.start({
    combat = { scene = scene, sweep = function() end },
    progression = service,
    requiresRecovery = function() return true end,
  }, { onWeaponReceipt = function(_, msg) receipts[#receipts + 1] = msg end })
  function bus:session()
    return registry.get_session(self.server.registry, "alpha")
  end
  function bus:drain()
    while #tasks > 0 do table.remove(tasks, 1)() end
    self:step(0)
  end
  function bus:record()
    return bridge.store:get_active_lease("alpha").profile
  end
  local session = bus:session()
  local acquired = bridge.store:acquire_entry({
    accountKey = "alpha", entryId = session.entryId, actorKind = constants.ACTOR_KINDS.PLAYER,
    ownerId = "owner", testAccountAlias = "alpha",
  }, bus.now)
  assert.is_true(acquired.ok)
  bus.server:complete_recovery("alpha", acquired.sessionProfileData)
  return bus, receipts, service
end

describe("主档与战斗的双端入口", function()
  it("首选锁舵，漏掉首选快照时用同一次选择恢复驾驶", function()
    local bus, receipts = start()
    local client = bus.client
    assert.is_false(client.syncState.currentSnapshot.controllable)
    assert.is_nil(client:send_ship_action({ action = "sprint" }))
    local first = assert(client:send_ship_action({ action = "choose_skill", choiceNumber = 1, skillId = 10 }))
    local invalid = combat.copy(first)
    invalid.ammoId = 2
    assert.is_false(combat.validate_intent(invalid))
    bus:step(0)
    bus.remote:FireServer(first)
    assert.are.equal(0, #bus:record().growth.skills)
    bus.drop = constants.MESSAGE_TYPES.SYNC_SNAPSHOT
    bus:drain()
    assert.is_true(receipts[1].accepted)
    assert.is_true(client.syncState.currentSnapshot.controllable)
    assert.are.same({ 10 }, client.syncState.currentSnapshot.combat.growth.skills)
    bus.remote:FireServer(first)
    bus:drain()
    assert.are.same({ 10 }, bus:record().growth.skills)
  end)

  it("升级和买弹确认合入回包前的受击，保留炮装填与待选", function()
    local bus, receipts, service = start()
    local client = bus.client
    client:send_ship_action({ action = "choose_skill", choiceNumber = 1, skillId = 10 })
    bus:step(0)
    bus:drain()
    local session = bus:session()
    service:credit_reward(bus.server, session, {
      eventType = "chest", businessId = "one", xpQuarters = 400, beri = 300,
    })
    bus.server:update_combat_state(session, { hp = 420, cooldowns = { cannon = 11 } })
    bus:drain()
    local view = client.syncState.currentSnapshot.combat
    assert.are.same({ 520, 600, 2, 1 }, { view.hp, view.maxHp, view.growth.level, view.growth.pendingChoices })
    local req = assert(client:send_ship_action({ action = "purchase_ammo", ammoId = 2 }))
    bus:step(0)
    bus.remote:FireServer(req)
    assert.are.equal(300, bus:record().wallet.beriBalance)
    bus.server:update_combat_state(session, { hp = 480, cooldowns = { cannon = 11 } })
    bus:drain()
    assert.is_true(receipts[2].accepted)
    client:send_ship_action({ action = "purchase_ammo", ammoId = 2 })
    client:send_ship_action({ action = "select_ammo", ammoId = 2 })
    bus:step(0)
    bus:drain()
    view = client.syncState.currentSnapshot.combat
    assert.are.same({ 200, 480, 2, 11 }, { view.growth.balance, view.hp, view.ammoId, view.cooldowns.cannon })
    assert.are.same({ 1, 2 }, view.ownedAmmo)
    assert.are.same(view.growth.choices, bus:record().growth.choices)
    assert.are.equal(2, bus:record().equipment.ammoId)
  end)
end)
