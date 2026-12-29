local fixture = require("tests.support.bot_runner_fixture")
local registry = require("server.rules.session_registry")
local controls = require("server.rules.ship_control")
local harbor = require("common.domain.harbor_geometry")
local fleet = require("server.host.bot_fleet")
local profile_schema = require("server.rules.profile_schema")
local constants = require("common.core.constants")

local function prepare(windowSeconds)
  local bus = fixture.start_bus({
    scope = "m1_contest_loadabc", playerSpawn = fixture.scene.harbor.berths[1],
    throttleWindowSeconds = windowSeconds,
  })
  bus:register_player({ x = 123.5, y = 0, z = 64 })
  return bus
end

describe("M2 样板船队", function()
  it("机器人首选收到跨窗重试时刻后，原 30 秒超时不打断仍在有效期的首选", function()
    for _, at in ipairs({ 80, 119 }) do
      local bus = prepare(60)
      bus.now = at
      local batch = assert(fleet.start(bus:new_runner(), 8))
      batch:step(at)
      local storage = bus.profileBridge.store.storage
      local target = "bot_load_" .. #fixture.scene.harbor.berths
      local key = profile_schema.build_storage_key(target, constants.ACTOR_KINDS.LOCAL_BOT)
      local update, attempts, acquired = storage.update, {}, false
      storage.update = function(accountKey, transform)
        if accountKey == key and not acquired then
          acquired = true
          return update(accountKey, transform)
        end
        if accountKey == key then
          attempts[#attempts + 1] = bus.now
          if #attempts == 1 then error("311 NormalReadSpaceThrottle", 0) end
        end
        return update(accountKey, transform)
      end
      bus:flush_tasks()
      local readyAt = math.max(120, at + 2)
      for now = at, readyAt do
        bus.now = now
        batch:step(now)
        bus:flush_tasks()
      end
      assert.same({ at, readyAt }, attempts)
      local session = registry.get_session(bus.runtime.registry, target)
      assert.equal(10, session.combat.growth.skills[1])
      batch:stop()
      bus:flush_tasks()
    end
  end)

  it("机器人首次读档遇 311，固定窗起始、中段、末尾都等到合法时刻恢复", function()
    for _, at in ipairs({ 61, 80, 119 }) do
      local bus = prepare(60)
      bus.now = at
      local bridge = bus.profileBridge
      bridge.taskService.Wait = function(_, seconds) bus.now = bus.now + seconds end
      local storage = bridge.store.storage
      local get, reads = storage.get, {}
      storage.get = function(...)
        reads[#reads + 1] = bus.now
        if #reads == 1 then error("311 NormalReadSpaceThrottle", 0) end
        return get(...)
      end
      local runner = bus:new_runner()
      local spawned = runner:spawn_bot("load_1")
      assert.is_true(spawned.ok)
      bus:flush_tasks()
      assert.same({ at, math.max(120, at + 2) }, reads)
      local session = registry.get_session(bus.runtime.registry, spawned.identity.accountKey)
      assert.equal("ready", session.recoveryStatus)
      assert.is_not_nil(session.shipPosition)
    end
  end)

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

  it("首批机器人恢复丢回包后停测，必须核对原租约，未决时不能报清场", function()
    for _, unavailable in ipairs({ false, true }) do
      local bus = prepare()
      local bridge, batch = bus.profileBridge, assert(fleet.start(bus:new_runner(), 32))
      batch:step(bus.now)
      local store = bridge.store
      local storage = store.storage
      local update, get = storage.update, storage.get
      local target, firstRead = nil, true
      storage.update = function(key, transform)
        storage.update = update
        update(key, transform)
        target = key
        error("datastore_timeout_after_commit", 0)
      end
      storage.get = function(key, options)
        if key == target and (firstRead or unavailable) then
          firstRead = false
          error("readback_failed", 0)
        end
        return get(key, options)
      end
      bridge.taskService.Wait = function(_, seconds)
        if batch.phase ~= "stopped" then batch:stop() end
        bus.now = bus.now + seconds
      end
      bus:flush_tasks()
      assert.is_not_nil(target)
      assert.equal(0, store:pending_acquire_count())
      assert.equal(0, #store:list_pending_save_tasks())
      assert.equal(unavailable and 1 or 0, #store:list_unresolved_saves())
      assert.equal(not unavailable, batch:cleared())
      assert.is_nil(next(bridge.saveCompletionListeners))
      if not unavailable then
        local record = get(target, { UseCache = false })
        assert.is_nil(record.lease.ownerId)
        assert.equal("guid-2", record.lease.releaseReceipt.ownerId)
      end
    end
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
