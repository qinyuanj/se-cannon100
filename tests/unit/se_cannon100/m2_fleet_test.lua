local fixture = require("tests.support.bot_runner_fixture")
local registry = require("server.rules.session_registry")
local controls = require("server.rules.ship_control")
local harbor = require("common.domain.harbor_geometry")
local fleet = require("server.host.bot_fleet")

local function prepare()
  local bus = fixture.start_bus({ scope = "m1_contest_loadabc", playerSpawn = fixture.scene.harbor.berths[1] })
  bus:register_player({ x = 123.5, y = 0, z = 64 })
  return bus
end

describe("M2 样板船队", function()
  it("只接受 Studio 明示开关、独立负载档与四档总船数", function()
    local scope = "m1_contest_loadabc"
    local function rejected(options, config, count)
      local bus = fixture.start_bus(options)
      bus:register_player()
      local batch, reason = fleet.start(bus:new_runner(nil, config), count or 8)
      assert.is_nil(batch)
      return reason
    end
    assert.equal("not_studio", rejected({ studio = false, scope = scope }))
    assert.equal("test_disabled", rejected({ scope = scope }, { testEnabled = false }))
    assert.equal("load_scope_required", rejected({}))
    assert.equal("invalid_size", rejected({ scope = scope }, nil, 101))
  end)

  it("八船分批驶出东港，齐射后中途清场可重复执行", function()
    local bus = prepare()
    local reg = bus.runtime.registry
    local batch = assert(fleet.start(bus:new_runner(), 8))
    for _ = 1, 400 do
      bus:frame(0.1)
      if batch:step(bus.now) == "formed" then break end
    end
    local ships = controls.list_ships(bus.controller)
    assert.equal(8, #ships)
    assert.equal(8, registry.get_occupied_capacity(reg))
    for _, ship in ipairs(ships) do
      assert.is_false(harbor.in_harbor(fixture.scene.harbor, ship.position))
      assert.is_false(ship.isMoving)
    end
    batch:fire(bus.now)
    assert.is_false(batch:fire(bus.now))
    local shots = {}
    for _, shot in pairs(bus.runtime.areaState.shotsBySalvo) do
      assert.equal(bus.now, shot.salvo.firedAt)
      local key = shot.salvo.voyageId
      shots[key] = shots[key] or {}
      assert.is_nil(shots[key][shot.weapon])
      shots[key][shot.weapon] = #shot.salvo.inFlight
    end
    for _, ship in ipairs(ships) do
      assert.same({ cannon = 3, torpedo = 1 }, shots[ship.voyageId])
    end
    batch:stop()
    batch:stop()
    bus:flush_tasks()
    assert.equal(1, #controls.list_ships(bus.controller))
    assert.equal(1, registry.get_occupied_capacity(reg))
    assert.equal(2, registry.get_total_capacity(reg))
    for _, shot in pairs(bus.runtime.areaState.shotsBySalvo) do
      assert.equal(registry.list_active_sessions(reg)[1].voyageId, shot.salvo.voyageId)
    end
    assert.is_true(batch:cleared())
  end)

  it("读档中断释放席位，拒绝同轮重复启动与停止后的调度", function()
    local bus = prepare()
    local reg = bus.runtime.registry
    for _, size in ipairs({ 32, 64, 100 }) do
      local batch = assert(fleet.start(bus:new_runner(), size))
      assert.equal(size, registry.get_total_capacity(reg))
      assert.is_nil(fleet.start(bus:new_runner(), size))
      batch:step(bus.now)
      batch:stop()
      assert.is_false(batch:cleared())
      bus:flush_tasks()
      assert.equal("stopped", batch:step(bus.now))
      assert.is_true(batch:cleared())
      assert.equal(1, #registry.list_active_sessions(reg))
      assert.equal(2, registry.get_total_capacity(reg))
    end
  end)
end)
