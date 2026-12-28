local constants = require("common.core.constants")
local profile_schema = require("server.rules.profile_schema")
local profile_store = require("server.rules.profile_store")
local growth_ledger = require("server.rules.growth_ledger")
local datastore_fixture = require("tests.support.datastore_fixture")
local fixture = require("tests.support.combat_runtime_fixture")
local registry = require("server.rules.session_registry")
local ammo_shop = require("client.rules.ammo_shop")
local signal = require("tests.support.ordered_signal")
local scene = require("common.domain.scene_config").get_scene()

local function make_store(backend, writerTag)
  return profile_store.new({
    storage = backend:open_handle("se_cannon100_m1_shop_test", "m1_shop_scope", writerTag),
    isolation = {
      mapId = "m1_shop_test_map",
      environment = "studio_test",
      dataStoreName = "se_cannon100_m1_shop_test",
      testScope = "m1_shop_scope",
      testAccountAlias = "m1_shop",
    },
    leaseTtlSeconds = 60,
  })
end

local function acquire(store, account, entry, owner, now)
  return store:acquire_entry({
    accountKey = account,
    actorKind = constants.ACTOR_KINDS.PLAYER,
    entryId = entry,
    ownerId = owner,
    testAccountAlias = "m1_shop",
  }, now)
end

local function count_item(list, target)
  local count = 0
  for _, id in ipairs(list or {}) do
    if id == target then count = count + 1 end
  end
  return count
end

local function pos(x, z)
  return { x = x, y = 0, z = z }
end

local function tap_cannon()
  return { weapon = "cannon", aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1 }
end

local function make_panel_env()
  local function node_factory(kind, props)
    local node = {}
    for key, value in pairs(props or {}) do node[key] = value end
    node.Kind = kind
    node.Visible = props.Visible ~= false
    node.OnTouchBegan = signal()
    node.OnClicked = signal()
    node.Destroying = signal()
    node.RemoveFromParent = function(self) self.Parent = nil end
    node.Destroy = function(self) self.Visible = false self.Parent = nil end
    node.HitTest = function() return true end
    node.FindFirstChild = function() return nil end
    return node
  end
  local screenRoot = node_factory("EUILayout", { Name = "root", Size = { x = 1920, y = 1080 } })
  local services = {
    Players = { LocalPlayer = { PlayerGui = { EuiManager = { GetRootNode = function() return screenRoot end } } } },
    World = { GetServerTime = function() return 100 end },
  }
  local env = setmetatable({
    game = {
      GetService = function(_, name) return services[name] end,
      CreateUnit = function(_, kind, props) return node_factory(kind, props) end,
    },
    Vector2 = { New = function(x, y) return { x = x, y = y } end },
    Color = { New = function(...) return { ... } end },
    Enums = {
      EUITextHorizontalAlignment = { Left = 0, Center = 1 },
      EUITextVerticalAlignment = { Center = 1 },
    },
  }, { __index = _G })
  env.require = function(name)
    if name:match("^client%.host%.") then
      return assert(loadfile(name:gsub("%.", "/") .. ".lua", "t", env))()
    end
    return require(name)
  end
  return env
end

describe("M1 配件交易与共享装填集成", function()
  it("现有 ledger 在 99 拒购，300 买后 200，重发换编号不重复扣款且重进保留", function()
    local backend = datastore_fixture.new()
    local store1 = make_store(backend, "writer-1")
    local ledger = growth_ledger.new({ profileStore = store1 })

    assert.is_true(acquire(store1, "u_99", "entry-99", "owner-99", 100).ok)
    assert.is_true(ledger:credit_reward({
      accountKey = "u_99", entryId = "entry-99", eventType = "test_grant",
      businessId = "grant-99", beri = 99,
    }, 101).ok)
    local before99 = store1:get_active_lease("u_99").profile
    local denied = ledger:purchase({
      accountKey = "u_99", entryId = "entry-99", businessId = "buy-99", itemId = 2,
    }, 102)
    assert.is_false(denied.ok)
    assert.are.equal("insufficient_beri", denied.reason)
    local after99 = store1:get_active_lease("u_99").profile
    assert.are.equal(99, after99.wallet.beriBalance)
    assert.are.equal(0, count_item(after99.equipment.owned, 2))
    assert.are.same(before99, after99)

    assert.is_true(store1:release_entry({ accountKey = "u_99", entryId = "entry-99" }, 103).ok)

    assert.is_true(acquire(store1, "u_300", "entry-300-1", "owner-300-1", 110).ok)
    assert.is_true(ledger:credit_reward({
      accountKey = "u_300", entryId = "entry-300-1", eventType = "test_grant",
      businessId = "grant-300", beri = 300,
    }, 111).ok)
    local first = ledger:purchase({
      accountKey = "u_300", entryId = "entry-300-1", businessId = "buy-op-1", itemId = 2,
    }, 112)
    assert.is_true(first.ok)
    assert.are.equal(300, first.opResult.beriBefore)
    assert.are.equal(200, first.opResult.beriAfter)
    assert.are.equal(200, first.profile.wallet.beriBalance)
    assert.are.equal(1, count_item(first.profile.equipment.owned, 2))

    local replay = ledger:purchase({
      accountKey = "u_300", entryId = "entry-300-1", businessId = "buy-op-1", itemId = 2,
    }, 113)
    assert.is_true(replay.ok)
    assert.is_true(replay.idempotentReplay)
    assert.is_false(replay.mutated)
    assert.are.equal(200, replay.profile.wallet.beriBalance)

    local otherOp = ledger:purchase({
      accountKey = "u_300", entryId = "entry-300-1", businessId = "buy-op-2", itemId = 2,
    }, 114)
    assert.is_true(otherOp.ok)
    assert.is_false(otherOp.mutated)
    assert.are.equal(200, otherOp.profile.wallet.beriBalance)
    assert.are.equal(1, count_item(otherOp.profile.equipment.owned, 2))

    local equip = ledger:equip_ammo({
      accountKey = "u_300", entryId = "entry-300-1", businessId = "eq-op-1", ammoId = 2,
    }, 115)
    assert.is_true(equip.ok)
    assert.are.equal(2, equip.profile.equipment.ammoId)
    assert.are.equal(200, equip.profile.wallet.beriBalance)

    assert.is_true(store1:release_entry({
      accountKey = "u_300", entryId = "entry-300-1",
    }, 116).ok)
    local store2 = make_store(backend, "writer-2")
    local reentry = acquire(store2, "u_300", "entry-300-2", "owner-300-2", 120)
    assert.is_true(reentry.ok)
    local reloaded = store2:get_active_lease("u_300").profile
    assert.are.equal(200, reloaded.wallet.beriBalance)
    assert.are.equal(2, reloaded.equipment.ammoId)
    assert.are.equal(1, count_item(reloaded.equipment.owned, 2))
    assert.is_not_nil(reloaded.processedOps["ammo_purchase:buy-op-1"])
    assert.is_not_nil(reloaded.processedOps["ammo_equip:eq-op-1"])

    local bus = fixture.start({
      requiresRecovery = function() return true end,
      combat = { scene = scene, sweep = function() end },
    })
    local sessionData = profile_schema.to_session_profile_data(reloaded)
    bus.server:complete_recovery("alpha", sessionData)
    local snapshot = bus.client.syncState.currentSnapshot
    assert.are.equal(200, snapshot.combat.growth.balance)
    assert.are.equal(2, snapshot.combat.ammoId)
    assert.are.same({ 1, 2 }, snapshot.combat.ownedAmmo)

    local viewState = ammo_shop.new()
    ammo_shop.apply_snapshot(viewState, snapshot, 1)
    local view = ammo_shop.project(viewState, 1, 1)
    assert.are.equal(200, view.balance)
    assert.are.equal(2, view.ammoId)
    assert.are.equal("当前装配", view.items[1].statusLabel)
    assert.are.equal("已持有", view.items[2].statusLabel)
    assert.is_true(store2:release_entry({
      accountKey = "u_300", entryId = "entry-300-2",
    }, 121).ok)
  end)

  it("面板切弹走真实 battle 共享装填：旧弹 40/半径3，下轮新弹 80/半径1", function()
    local receipts = {}
    local hits = {}
    local env = make_panel_env()
    local shop_panel = env.require("client.host.shop_panel")
    local panel = shop_panel.create()
    local clientHooks = shop_panel.compose_runtime_hooks(panel, {
      onWeaponReceipt = function(_, msg) receipts[#receipts + 1] = msg end,
      onAreaChanged = function(_, _, hit)
        if hit then hits[#hits + 1] = hit end
      end,
    })
    local bus = fixture.start({
      combat = { scene = scene, sweep = function() end },
    }, clientHooks)

    local initialCombat = registry.get_session(bus.server.registry, "alpha").combat
    initialCombat.ownedAmmo = { 1, 2 }
    initialCombat.ammoId = 1
    initialCombat.growth = {
      level = 1, experience = 0, balance = 200, skills = {}, choices = {}, pendingChoices = 1,
    }
    local alpha = registry.get_session(bus.server.registry, "alpha")
    alpha.combat = initialCombat
    bus.server:update_ship_pose("alpha", pos(0, 0), 0)
    bus.server:update_combat_state(alpha, alpha.combat)
    local bot = assert(bus.server:register_bot({ accountKey = "target" }).session)
    bus.server:update_ship_pose("target", pos(0, 25), 0)
    bus:step(0)
    local targetVoyageId = bot.voyageId

    assert.is_not_nil(panel.ammoShopWidgets)
    assert.are.equal(200, panel:get_ammo_shop_state().balance)
    assert.is_true(panel.ammoShopWidgets.items[2].switchButton.Disabled == false)
    panel:open_ammo_shop()
    assert.is_true(panel:is_ammo_shop_open())

    bus.client:send_weapon_intent(tap_cannon())
    bus:step(0)
    assert.is_true(receipts[#receipts].accepted)
    local cooldownUntil = receipts[#receipts].cooldownUntil
    assert.are.equal(11, cooldownUntil)
    assert.are.equal("grape", receipts[#receipts].salvo.ammo)
    local grapeSalvoId = receipts[#receipts].salvo.id

    bus:step(0.5)
    panel.ammoShopWidgets.items[2].switchButton.OnClicked:Fire()
    bus:step(0)
    local lastReceipt = receipts[#receipts]
    assert.are.equal("select_ammo", lastReceipt.action)
    assert.is_true(lastReceipt.accepted, lastReceipt.reason)
    assert.are.equal(2, registry.get_session(bus.server.registry, "alpha").combat.ammoId)
    assert.are.equal(2, bus.client.syncState.currentSnapshot.combat.ammoId)
    assert.are.equal(cooldownUntil, registry.get_session(bus.server.registry, "alpha").combat.cooldowns.cannon)
    assert.are.equal(cooldownUntil, bus.client.syncState.currentSnapshot.combat.cooldowns.cannon)
    assert.are.equal("当前装配", panel:get_ammo_shop_state().items[1].statusLabel)

    bus.client:send_weapon_intent(tap_cannon())
    bus:step(0)
    assert.is_false(receipts[#receipts].accepted)
    assert.are.equal("cooldown", receipts[#receipts].reason)
    assert.are.equal(cooldownUntil, receipts[#receipts].cooldownUntil)

    bus:step(0.75)
    local targetSession = registry.get_session(bus.server.registry, "target")
    assert.is_true(targetSession.combat.hp < 500)
    assert.is_true(bus.client.syncState.area[grapeSalvoId] == nil)
    local hpCursor = 500
    local grapeHitCount = 0
    for _, hit in ipairs(hits) do
      if hit.salvoId == grapeSalvoId and hit.targetVoyageId == targetVoyageId then
        grapeHitCount = grapeHitCount + 1
        assert.are.equal(3, hit.radius)
        if hit.hp ~= nil then
          assert.are.equal(40, hpCursor - hit.hp)
          hpCursor = hit.hp
        end
      end
    end
    assert.is_true(grapeHitCount >= 1)

    bus:step(cooldownUntil - bus.now)
    assert.is_true(panel.ammoShopWidgets.items[2].switchButton.Disabled)
    assert.are.equal(cooldownUntil, panel:get_ammo_shop_state().cooldownUntil)
    local solidIntent = bus.client:send_weapon_intent(tap_cannon())
    bus:step(0)
    local solidReceipt = receipts[#receipts]
    assert.is_true(solidReceipt.accepted, solidReceipt.reason)
    assert.are.equal(solidIntent.operationId, solidReceipt.operationId)
    assert.are.equal("solid", solidReceipt.salvo.ammo)
    local solidCooldown = solidReceipt.cooldownUntil
    assert.is_true(solidCooldown > cooldownUntil)
    local solidSalvoId = solidReceipt.salvo.id

    bus:step(1.25)
    local solidHitCount = 0
    for _, hit in ipairs(hits) do
      if hit.salvoId == solidSalvoId and hit.targetVoyageId == targetVoyageId then
        solidHitCount = solidHitCount + 1
        assert.are.equal(1, hit.radius)
        if hit.hp ~= nil then
          assert.are.equal(80, hpCursor - hit.hp)
          hpCursor = hit.hp
        end
      end
    end
    assert.is_true(solidHitCount >= 1)
  end)
end)
