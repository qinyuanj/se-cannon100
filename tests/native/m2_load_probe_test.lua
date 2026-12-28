local fixture = require("tests.support.bot_runner_fixture")
local catalog = require("common.m0.catalog")
local ledger = require("server.rules.entitlement_ledger")
local controls = require("server.rules.ship_control")

describe("样板负载 PC 探针", function()
  it("隔离档实发计数、自瞄命中与清场回执来自同一轮运行", function()
    local bus = fixture.start_bus({
      scope = "m1_contest_loadabc", playerSpawn = fixture.scene.harbor.berths[1],
      profileService = { ProfileBegin = function() end, ProfileEnd = function() return 1.5 end },
    })
    local player = bus:register_player({ x = 123.5, y = 0, z = 64 })
    local store = bus.profileBridge.store
    assert.is_true(store:acquire_entry({
      accountKey = player.accountKey, actorKind = player.actorKind, entryId = player.entryId, ownerId = "owner",
    }, bus.now).ok)
    local main = {
      runtime = bus.runtime, profileBridge = bus.profileBridge, profileStore = store,
      shipBody = bus.shipBody, routeTracker = bus.routeTracker,
      entitlementLedger = ledger.new({ envCatalog = catalog.build_environment_catalog("studio_test"), profileStore = store }),
    }
    function bus.shipBody:list_ship_poses() return controls.list_ships(bus.controller) end
    local original = bus.world.GetDescendants
    local orphan = false
    function bus.world:GetDescendants()
      local units = original(self)
      for _, ship in ipairs(bus.shipBody:list_ship_poses()) do
        units[#units + 1] = { Name = "m0_ship_" .. ship.voyageId }
      end
      if orphan then units[#units + 1] = { Name = "m0_ship_orphan" } end
      return units
    end
    local env = setmetatable({
      game = bus.gameObject, print = function() end,
      require = function(name)
        if name == "server.main" then return main end
        if name == "server.host.bot_runner" then return bus.modules.bot_runner end
        return require(name)
      end,
    }, { __index = _G })
    local inject = assert(loadfile("tools/e2e/m2_load_probe.lua", "t", env))
    inject()
    local probe = main.loadProbe
    local function read()
      local fields = {}
      for k, v in probe.read():gmatch("([%w_]+)=([^%s]+)") do fields[k] = tonumber(v) or v end
      return fields
    end
    probe.start(8)
    for _ = 1, 400 do
      bus:frame(0.1)
      if read().phase == "formed" then break end
    end
    local formed = read()
    probe.fire()
    for _ = 1, 110 do bus:frame(0.1) end
    local fired = read()
    probe.stop()
    bus:flush_tasks()
    orphan = true
    assert.equal("false", read().cleaned)
    orphan = false
    local closed = read()
    assert.equal("formed", formed.phase)
    assert.equal(8, formed.outside)
    assert.equal(24, fired.cannon)
    assert.equal(8, fired.torpedo)
    assert.equal(8, fired.volleyShips)
    assert.equal(1, fired.volleyPlayers)
    assert.equal(8, fired.enabled)
    assert.is_true(fired.autoCannon > 0 and fired.autoTorpedo > 0 and fired.hits > 0)
    assert.equal(1.5, fired.battleP95)
    assert.equal("true", closed.cleaned)
    assert.equal(1, closed.occupied)
    assert.equal(1, closed.ships)
  end)
end)
