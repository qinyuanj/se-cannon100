local signal = require("tests.support.ordered_signal")
local constants = require("common.core.constants")
local catalog = require("common.core.catalog")
local scene = require("common.domain.scene_config").get_scene()
local session_registry = require("server.rules.session_registry")
local profile_store = require("server.rules.profile_store")
local entitlement_ledger = require("server.rules.entitlement_ledger")
local diamond_ledger = require("server.rules.diamond_ledger")
local datastore_fixture = require("tests.support.datastore_fixture")
local commodity_fixture = require("tests.support.commodity_fixture")
local combat_fixture = require("tests.support.combat_runtime_fixture")

local function make_store_and_ledgers(isolation)
  local backend = datastore_fixture.new()
  local store = profile_store.new({
    storage = backend:open_handle(isolation.dataStoreName, isolation.testScope, "writer1"),
    isolation = isolation,
  })
  local env_catalog = catalog.build_environment_catalog("studio_test", commodity_fixture.build_default_bindings())
  local ledger = entitlement_ledger.new({ envCatalog = env_catalog, profileStore = store })
  local diamond = diamond_ledger.new({
    envCatalog = env_catalog,
    profileStore = store,
    entitlementLedger = ledger,
    defaultBasis = diamond_ledger.DELIVERY_BASIS.MONOTONIC_CUMULATIVE_COUNT,
  })
  ledger:register_reconcile_handler(catalog.BUSINESS_IDS.DIAMOND_100, diamond:create_reconcile_handler())
  return store, ledger, diamond
end

local function make_server_probe_env(bus, server_main)
  local spawn_queue = {}
  local services = {
    RunService = {
      IsStudio = function() return true end,
      IsServer = function() return true end,
      IsClient = function() return false end,
    },
    World = { GetServerTime = function() return bus.now end },
    Task = {
      Spawn = function(_, fn) spawn_queue[#spawn_queue + 1] = fn end,
    },
  }
  local place_calls = {}
  local verify_calls = 0
  server_main.contestProbe = {
    duel = function() place_calls[#place_calls + 1] = { "duel" } end,
    place = function(side, x, z, heading)
      place_calls[#place_calls + 1] = { side, x, z, heading }
      return "voyage-contest"
    end,
    verify = function() verify_calls = verify_calls + 1 end,
    fresh = "contest-fresh",
  }
  local env = setmetatable({
    game = { GetService = function(_, name) return services[name] end },
    print = function() end,
  }, { __index = _G })
  env.require = function(name)
    if name == "server.main" then return server_main end
    return require(name)
  end
  local function drain()
    while #spawn_queue > 0 do
      local fn = table.remove(spawn_queue, 1)
      fn()
    end
  end
  return env, place_calls, drain, function() return verify_calls end
end

local function make_client_env()
  local function node_factory(kind, props)
    local node = {}
    for key, value in pairs(props or {}) do node[key] = value end
    node.Kind = kind
    node.Visible = props.Visible ~= false
    node.OnTouchBegan = signal()
    node.OnClicked = signal()
    node.RemoveFromParent = function(self) self.Parent = nil end
    node.Destroy = function(self) self.Visible = false self.Parent = nil end
    node.HitTest = function() return true end
    node.GetWorldPosition = function(self)
      local p = self.Position or { x = 0, y = 0 }
      local parent = self.Parent
      if not parent or not parent.Position then return p end
      return { x = parent.Position.x + p.x, y = parent.Position.y - parent.Size.y + p.y }
    end
    return node
  end
  local screen_root = node_factory("EUILayout", { Name = "root", Size = { x = 1920, y = 1080 } })
  local services = {
    RunService = {
      Heartbeat = signal(),
      IsStudio = function() return true end,
      IsClient = function() return true end,
      IsServer = function() return false end,
    },
    Players = { LocalPlayer = { PlayerGui = { EuiManager = { GetRootNode = function() return screen_root end } } } },
    World = { GetServerTime = function() return 100 end },
    UserInputService = {
      ConvertUIToScreenPosition = function(_, point) return { x = point.x, y = 1080 - point.y } end,
    },
  }
  local client_main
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
    print = function() end,
  }, { __index = _G })
  env.require = function(name)
    if name == "client.main" then return client_main end
    if name:match("^client%.host%.") then
      return assert(loadfile(name:gsub("%.", "/") .. ".lua", "t", env))()
    end
    return require(name)
  end

  local shop_panel = env.require("client.host.shop_panel")
  local panel = shop_panel.create()
  local snapshot = {
    entryId = "entry-1", voyageId = "v1", snapshotVersion = 3,
    entitlements = { autoAimOwned = false, autoAimEnabled = false, diamondBalance = 300 },
    combat = {
      hp = 500, ammoId = 1, ownedAmmo = { 1 },
      growth = { balance = 300, level = 1 }, cooldowns = {},
    },
  }
  local runtime = {
    elapsedSeconds = 0,
    sentMessages = {},
    syncState = { currentSnapshot = snapshot, runId = "cli-first", operationSeq = 0 },
    hooks = nil,
    send_message = function(self, msg)
      self.sentMessages[#self.sentMessages + 1] = msg
      return msg
    end,
  }
  local hooks = shop_panel.compose_runtime_hooks(panel, {})
  runtime.hooks = hooks
  hooks.onSnapshotApplied(runtime, snapshot)
  client_main = { shopPanel = panel, runtime = runtime, hooks = hooks }
  return env, client_main, services
end

describe("M1 #39 自动自瞄探针脚本", function()
  it("服务端拒绝非 m1_contest 隔离域，确认隔离后通过 Task:Spawn 注入自瞄并完成钻石全序列对账", function()
    local bus = combat_fixture.start({
      combat = { scene = scene, sweep = function() return nil end },
    })
    local session = assert(session_registry.get_session(bus.server.registry, "alpha"))

    local bad_server_main = {
      profileBridge = { isolation = { testScope = "default_scope" } },
    }
    local bad_env = setmetatable({
      game = { GetService = function() return { IsStudio = function() return true end,
        IsServer = function() return true end, IsClient = function() return false end } end },
    }, { __index = _G })
    bad_env.require = function(name)
      if name == "server.main" then return bad_server_main end
      return require(name)
    end
    local bad_ok, bad_err = pcall(function()
      return assert(loadfile("tools/e2e/m1_auto_aim_probe.lua", "t", bad_env))()
    end)
    assert.is_false(bad_ok)
    assert.is_truthy(tostring(bad_err):find("m1_contest_", 1, true))

    local iso = {
      mapId = "map", environment = "studio_test", dataStoreName = "ds_probe",
      testScope = "m1_contest_probe01", testAccountAlias = "default_alias",
    }
    local store, ledger, diamond = make_store_and_ledgers(iso)
    assert.is_true(store:acquire_entry({
      accountKey = "alpha", entryId = session.entryId, ownerId = "owner-alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER, testAccountAlias = "tester_alias",
    }, bus.now).ok)

    local push_count = 0
    local server_main = {
      banner = bus.server.banner,
      runtime = bus.server,
      profileBridge = { isolation = iso },
      profileStore = store,
      commodityBridge = { push_shop_state = function() push_count = push_count + 1 end },
      entitlementLedger = ledger,
      diamondLedger = diamond,
    }
    local env, place_calls, drain, verify_calls = make_server_probe_env(bus, server_main)
    local text = assert(loadfile("tools/e2e/m1_auto_aim_probe.lua", "t", env))()
    assert.matches("^M1_AUTO_AIM_SERVER ", text)
    assert.is_falsy(text:find("cannonWhy=table", 1, true))
    assert.is_falsy(text:find("torpedoWhy=table", 1, true))
    local probe = server_main.autoAimProbe
    assert.is_not_nil(probe)
    assert.matches("scope=m1_contest_probe01", probe.confirm_scope(), 1, true)

    assert.matches("status=pending", probe.inject_auto_aim(), 1, true)
    assert.is_false(session.entitlements.autoAimOwned == true)
    drain()
    assert.matches("owned=true", probe.asyncResult, 1, true)
    assert.matches("sessionEnabled=true", probe.asyncResult, 1, true)
    local live_ent = bus.server.registry.sessionsByAccount.alpha.entitlements
    assert.is_true(live_ent.autoAimOwned)
    assert.is_true(live_ent.autoAimEnabled)

    probe.diamond_sequence()
    drain()
    assert.matches("pass=true", probe.asyncResult, 1, true)
    assert.matches("seq=0,100,0,100,0,0", probe.asyncResult, 1, true)
    assert.matches("sixth=limit_reached_blocked", probe.asyncResult, 1, true)
    assert.matches("finalBal=0", probe.asyncResult, 1, true)

    probe.read_back()
    drain()
    assert.matches("diamond=0 credited=5", probe.asyncResult, 1, true)
    probe.duel()
    probe.place("B", 80, 60, 90)
    assert.is_equal(2, #place_calls)
    assert.is_true(verify_calls() >= 3)
    assert.is_true(push_count > 0)

    bus.server:submit_weapon_intent({
      accountKey = "alpha", displayName = "alpha", actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = session.connectionId,
    }, {
      type = constants.MESSAGE_TYPES.WEAPON_INTENT, action = "fire",
      entryId = session.entryId, voyageId = session.voyageId,
      connectionEpoch = session.connectionEpoch, operationId = "probe-manual-1",
      weapon = "cannon", aimMode = "tap",
    }, bus.now)
    assert.matches("manual", probe.trace(10), 1, true)

    local original_submit = probe.originalSubmit
    assert.is_not_equal(original_submit, bus.server.submit_weapon_intent)
    assert.matches("stopped", probe.stop(), 1, true)
    assert.is_equal(original_submit, bus.server.submit_weapon_intent)
    assert.is_nil(server_main.autoAimProbe)
  end)

  it("客户端探针展示开启/关闭/核对中与已拥有文案，用 GetWorldPosition 输出像素点并还原钩子", function()
    local env, client_main, services = make_client_env()
    local store, ledger = make_store_and_ledgers({
      mapId = "map", environment = "studio_test", dataStoreName = "ds_client",
      testScope = "m1_contest_client", testAccountAlias = "alias_client",
    })
    assert.is_true(store:acquire_entry({
      accountKey = "alpha", entryId = "entry-1", ownerId = "o1", actorKind = constants.ACTOR_KINDS.PLAYER,
    }, 1).ok)
    assert.is_true(ledger:reconcile_business_item({
      accountKey = "alpha", entryId = "entry-1", businessId = catalog.BUSINESS_IDS.AUTO_AIM,
      platformQuery = { ok = true, hasCommodity = true, count = 1 }, nowSeconds = 2,
    }).ok)

    local shop_view = require("client.rules.shop_view")
    shop_view.apply_recovery_status(client_main.shopPanel.viewState, constants.RECOVERY_STATUS.READY, {
      entryId = "entry-1",
    })
    local function push_sync(version, reconciling)
      local payload = ledger:build_account_shop_state({
        accountKey = "alpha", entryId = "entry-1", snapshotVersion = version,
        recoveryStatus = constants.RECOVERY_STATUS.READY, reconciling = reconciling == true,
        runtimeGoods = commodity_fixture.build_default_runtime_goods(),
      })
      client_main.shopPanel:handle_server_message(client_main.runtime, payload)
    end
    push_sync(1, false)

    local text = assert(loadfile("tools/e2e/m1_auto_aim_probe.lua", "t", env))()
    assert.matches("^M1_AUTO_AIM_CLIENT ", text)
    assert.matches("owned=true", text, 1, true)
    assert.matches("statusLabel=已拥有", text, 1, true)
    local probe = client_main.autoAimProbe
    assert.matches("自瞄:_开启", probe.read(), 1, true)
    assert.matches("toggle_px=508,316", probe.positions(), 1, true)

    local off = probe.toggle(false)
    assert.matches("action=send_auto_aim_toggle", off, 1, true)
    assert.is_equal(1, #client_main.runtime.sentMessages)
    assert.is_equal("cli-first:op:1", client_main.runtime.sentMessages[1].operationId)
    assert.is_false(client_main.runtime.sentMessages[1].enabled)

    ledger:set_auto_aim_enabled({
      accountKey = "alpha", entryId = "entry-1", enabled = false, nowSeconds = 3,
    })
    push_sync(2, false)
    assert.matches("自瞄:_关闭", probe.read(), 1, true)
    local _, rejoined = make_client_env()
    local nextRuntime = rejoined.runtime
    nextRuntime.syncState.runId = "cli-reconnected"
    local snapshot = nextRuntime.syncState.currentSnapshot
    snapshot.recoveryStatus = constants.RECOVERY_STATUS.READY
    snapshot.entitlements.autoAimOwned = true
    rejoined.hooks.onSnapshotApplied(nextRuntime, snapshot)
    local reenable = rejoined.shopPanel:request_toggle_auto_aim(true)
    assert.is_equal("entry-1", reenable.message.entryId)
    assert.is_equal("cli-reconnected:op:1", reenable.message.operationId)
    client_main.shopPanel:request_reconcile()
    assert.matches("labelText=自瞄:_核对中", probe.read(), 1, true)
    push_sync(3, true)
    assert.matches("核对中", probe.read(), 1, true)
    push_sync(4, false)
    assert.matches("labelText=自瞄:_已拥有", probe.read(), 1, true)

    services.RunService.Heartbeat:Fire(0.1)
    assert.is_true(#probe.events > 0)
    local original_toggle = probe.originalRequestToggle
    probe.stop()
    assert.is_equal(original_toggle, client_main.shopPanel.request_toggle_auto_aim)
    assert.is_nil(client_main.autoAimProbe)
  end)
end)
