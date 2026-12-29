local fixture = require("tests.support.combat_runtime_fixture")
local backend = require("tests.support.datastore_fixture")
local registry = require("server.rules.session_registry")
local combat = require("common.protocol.combat_protocol")
local scene = require("common.domain.scene_config").get_scene()
local constants = require("common.core.constants")
local progression = require("server.host.progression")

local function start(seed, config)
  local cfg = type(config) == "table" and config or {}
  local bus
  local tasks, receipts = {}, {}
  local backendFixture = backend.new()
  local guidSeq = 0
  local services = {
    World = { GetServerTime = function() return bus.now end },
    Task = { Spawn = function(_, fn) tasks[#tasks + 1] = fn end },
    RunService = { IsStudio = function() return true end },
  }
  local env = setmetatable({
    game = {
      GetService = function(_, name) return services[name] end,
      BindToClose = function(_, callback) bus.shutdown = callback end,
      ServerRestartScheduled = require("tests.support.ordered_signal")(),
      GenerateGUID = function()
        guidSeq = guidSeq + 1
        return "bridge-guid-" .. guidSeq
      end,
    },
    print = function() end,
  }, { __index = _G })
  local boot_context = assert(loadfile("server/host/boot_context.lua", "t", env))()
  env.require = function(name)
    if name == "server.host.boot_context" then return boot_context end
    return require(name)
  end
  local datastore_bridge = assert(loadfile("server/host/datastore_bridge.lua", "t", env))()
  local bridge = datastore_bridge.new({
    storage = cfg.storage or backendFixture:open_handle("progression", "test", "world"),
    leaseTtlSeconds = cfg.leaseTtlSeconds or 300,
    leaseRenewIntervalSeconds = 10,
    shutdownWaitTimeoutSeconds = cfg.shutdownWaitTimeoutSeconds,
    scenePlayerQuota = cfg.scenePlayerQuota,
    -- 旧用例以纯指数退避为基线；固定窗语义由显式设置 throttleWindowSeconds 的用例覆盖。
    throttleWindowSeconds = cfg.throttleWindowSeconds or 0,
  })
  local service = progression.new(bridge)
  local serverHooks = {
    combat = { scene = scene, sweep = function() end, pickups = cfg.pickups },
    progression = service,
    requiresRecovery = function() return true end,
  }
  if cfg.deferredRecovery then
    serverHooks = datastore_bridge.create_runtime_hooks(bridge, serverHooks)
  end
  bus = fixture.start(serverHooks, {
    onWeaponReceipt = function(_, msg) receipts[#receipts + 1] = msg end,
  })
  bus.restart = env.game.ServerRestartScheduled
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
  if cfg.deferredRecovery then
    return bus, receipts, service, bridge, tasks, backendFixture
  end
  local session = bus:session()
  local acquired = bridge.store:acquire_entry({
    accountKey = "alpha", entryId = session.entryId, actorKind = constants.ACTOR_KINDS.PLAYER,
    ownerId = "owner", testAccountAlias = "alpha",
  }, bus.now)
  assert.is_true(acquired.ok)
  if seed then
    acquired = bridge.store:apply_account_mutation({
      accountKey = "alpha", entryId = session.entryId, mutator = function(draft)
        seed(draft)
        return true
      end,
    }, bus.now)
    assert.is_true(acquired.ok)
  end
  bus.server:complete_recovery("alpha", acquired.sessionProfileData)
  return bus, receipts, service, bridge, tasks, backendFixture
end

local function throttle_renewal(bus, bridge, storage)
  storage:queue_update_fault("alpha", { kind = "before_transform_error", message = "311" })
  bus.now = bus.now + 10
  bus.run.PreSimulation:emit(10)
  bus:drain()
  bridge.taskService.Wait = function(_, seconds)
    bus.now = bus.now + seconds
    bus.run.PreSimulation:emit(seconds)
  end
end

describe("主档与战斗的双端入口", function()
  it("就地安装组合 hooks 时，控制包的恢复判断只调用原 hook 一次", function()
    local bus, _, _, bridge = start(function(profile)
      profile.growth.choices = {}
      profile.growth.skills = { 1 }
    end)
    local module = require("server.host.datastore_bridge")
    local hooks = bus.server.hooks
    local recoveryCalls, controls = 0, 0
    hooks.requiresRecovery = function()
      recoveryCalls = recoveryCalls + 1
      return true
    end
    hooks.onControlInput = function() controls = controls + 1 end
    for key, hook in pairs(module.create_runtime_hooks(bridge, hooks)) do hooks[key] = hook end
    local session = bus:session()
    local protocol = require("common.protocol.protocol")
    local payload = protocol.build_control_input({
      entryId = session.entryId, voyageId = session.voyageId, connectionEpoch = session.connectionEpoch,
      inputSeq = 1, dirX = 1, dirZ = 0, throttle = 1,
    })
    debug.sethook(function() error("组合 hook 超出指令上限", 0) end, "", 100000)
    local ok, err = pcall(bus.remote.FireServer, bus.remote, payload)
    debug.sethook()
    assert.is_true(ok, tostring(err))
    assert.are.equal(1, recoveryCalls)
    assert.are.equal(1, controls)
  end)

  local function interrupted_recovery(config)
    local bus, _, _, bridge, tasks, storage = start(nil, config or { deferredRecovery = true })
    local update = bridge.store.storage.update
    bridge.store.storage.update = function(key, transform)
      bridge.store.storage.update = update
      storage:queue_update_fault(key, { kind = "unknown_after_commit" })
      storage:queue_get_fault(key, { message = "readback_failed" })
      return update(key, transform)
    end
    bridge.taskService.Wait = function(_, seconds) coroutine.yield(seconds) end
    local worker = coroutine.create(table.remove(tasks, 1))
    local ok, wait = coroutine.resume(worker)
    assert.is_true(ok, tostring(wait))
    assert.equal("suspended", coroutine.status(worker))
    assert.is_nil(bridge.store:get_active_lease("alpha"))
    assert.equal("bridge-guid-1", storage:peek_raw("progression", "test", "alpha").lease.ownerId)
    return bus, bridge, storage, worker, tasks
  end

  it("认领已提交但首次核对失败，恢复等待中离场后异主可立即认领", function()
    local bus, bridge, storage, worker = interrupted_recovery()
    bus.players.PlayerRemoving:emit(bus.player)
    bus.now = 6
    assert(coroutine.resume(worker))
    assert.equal("dead", coroutine.status(worker))
    bus:drain()
    local nextStore = require("server.rules.profile_store").new({
      isolation = bridge.isolation, storage = storage:open_handle("progression", "test", "next"),
    })
    local nextEntry = nextStore:acquire_entry({ accountKey = "alpha", entryId = "new", ownerId = "other" }, bus.now)
    assert.is_true(nextEntry.allowSpawn, nextEntry.reason)
    assert.equal(2, nextEntry.epoch)
    assert.equal(0, #bridge.store:list_pending_save_tasks())
    assert.equal(0, #bridge.store:list_unresolved_saves())
    assert.is_nil(bridge.store:get_active_lease("alpha"))
  end)

  it("认领预读期间已离场，迟到的空档结果不能再建档", function()
    local bus, _, _, bridge, _, storage = start(nil, { deferredRecovery = true })
    local get = bridge.store.storage.get
    bridge.store.storage.get = function(...)
      bridge.store.storage.get = get
      bus.players.PlayerRemoving:emit(bus.player)
      return get(...)
    end
    bus:drain()
    assert.equal(1, #storage.calls)
    assert.is_nil(storage:peek_raw("progression", "test", "alpha"))
    assert.equal(0, bridge.store:pending_acquire_count())
    assert.equal(0, #bridge.store:list_pending_save_tasks())
    assert.equal(0, #bridge.store:list_unresolved_saves())
  end)

  it("认领写在途时离场，回包后仅核对释放，不向业务暴露临时写者", function()
    local bus, _, _, bridge, _, storage = start(nil, { deferredRecovery = true })
    local store = bridge.store
    local update = store.storage.update
    local exposed
    store.storage.update = function(...)
      local record, info = update(...)
      if record.lease.ownerId then
        bus.players.PlayerRemoving:emit(bus.player)
      else
        exposed = store:get_active_lease("alpha")
      end
      return record, info
    end
    bus:drain()
    assert.is_nil(exposed)
    assert.is_nil(storage:peek_raw("progression", "test", "alpha").lease.ownerId)
    assert.equal(0, store:pending_acquire_count())
    assert.equal(0, #store:list_unresolved_saves())
    assert.equal(0, #store:list_pending_save_tasks())
  end)

  it("恢复写落盘后离场，迟到的 311 在冷却结束后核对并释放原租约", function()
    local bus, _, _, bridge, tasks, storage = start(nil, { deferredRecovery = true })
    local update = bridge.store.storage.update
    bridge.store.storage.update = function(...)
      bridge.store.storage.update = update
      update(...)
      bus.players.PlayerRemoving:emit(bus.player)
      error({ code = 311, message = "rejected", retryAfterSeconds = 2 }, 0)
    end
    local waits = {}
    bridge.taskService.Wait = function(_, seconds)
      assert.equal(1, #bridge.store:list_pending_save_tasks())
      waits[#waits + 1] = seconds
      bus.now = bus.now + seconds
    end
    bus:drain()
    assert.same({ 2 }, waits)
    assert.equal(0, #tasks)
    assert.equal(0, #bridge.store:list_unresolved_saves())
    assert.equal(0, #bridge.store:list_pending_save_tasks())
    assert.is_nil(bridge.store:get_active_lease("alpha"))
    local remote = storage:peek_raw("progression", "test", "alpha")
    assert.is_nil(remote.lease.ownerId)
    assert.equal("bridge-guid-1", remote.lease.releaseReceipt.ownerId)
  end)

  it("恢复写变换前已离场，迟到的 311 无需再等冷却、读档或释放", function()
    local bus, _, _, bridge, _, storage = start(nil, { deferredRecovery = true })
    bridge.store.storage.update = function()
      bus.players.PlayerRemoving:emit(bus.player)
      error({ code = 311, message = "rejected", retryAfterSeconds = 2 }, 0)
    end
    bridge.taskService.Wait = function(_, seconds) bus.now = bus.now + seconds end
    bus:drain()
    assert.equal(5, bus.now)
    assert.equal(1, #storage.calls)
    assert.is_nil(storage:peek_raw("progression", "test", "alpha"))
    assert.equal(0, #bridge.store:list_pending_save_tasks())
    assert.equal(0, #bridge.store:list_unresolved_saves())
  end)

  it("关服接管恢复中未确认的认领，核对遇 311 后按原持有者释放", function()
    local bus, bridge, storage, worker, tasks = interrupted_recovery()
    storage:queue_get_fault("alpha", { code = 311, message = "rejected", retryAfterSeconds = 2 })
    bridge:bind_to_close(bus.server)
    bridge.taskService.Wait = function(_, seconds)
      bus.now = bus.now + seconds
      if coroutine.status(worker) == "suspended" then
        assert(coroutine.resume(worker))
      elseif tasks[1] then
        table.remove(tasks, 1)()
      end
    end
    bus.shutdown("test")
    local remote = storage:peek_raw("progression", "test", "alpha")
    assert.is_nil(remote.lease.ownerId)
    assert.equal("bridge-guid-1", remote.lease.releaseReceipt.ownerId)
    assert.equal(1, remote.lease.epoch)
    assert.is_true(bus.now >= 7 and bus.now < 35)
    assert.equal(0, #bridge.store:list_unresolved_saves())
    assert.equal(0, #bridge.store:list_pending_save_tasks())
    assert.is_nil(bridge.store:get_active_lease("alpha"))
  end)

  it("恢复重试终止后清理已放弃的认领，核对仍失败时只留一笔未决", function()
    local bus, _, _, bridge, _, storage = start(nil, { deferredRecovery = true })
    local update = bridge.store.storage.update
    bridge.store.storage.update = function(key, transform)
      bridge.store.storage.update = update
      storage:queue_update_fault(key, { kind = "unknown_after_commit" })
      storage:queue_get_fault(key, { message = "readback_failed" })
      storage:queue_get_fault(key, { message = "still_unavailable" })
      return update(key, transform)
    end
    bus:drain()
    assert.equal(constants.RECOVERY_STATUS.FAILED, bus:session().recoveryStatus)
    local unresolved = bridge.store:list_unresolved_saves()
    assert.equal(1, #unresolved)
    assert.equal(bus:session().entryId, unresolved[1].entryId)
    assert.equal(0, #bridge.store:list_pending_save_tasks())
    bus.players.PlayerRemoving:emit(bus.player)
    bus:drain()
    assert.equal(1, #bridge.store:list_unresolved_saves())
    assert.equal(4, #storage.calls)
  end)

  it("认领已落盘时关服耗尽预算，未决只登记一次，迟到回包不能激活旧写者", function()
    local bus, _, _, bridge, tasks, storage = start(nil, {
      deferredRecovery = true, shutdownWaitTimeoutSeconds = 0.25, leaseTtlSeconds = 45,
    })
    local entryId = bus:session().entryId
    local update = bridge.store.storage.update
    bridge.store.storage.update = function(...)
      local record, info = update(...)
      coroutine.yield("committed")
      return record, info
    end
    local worker = coroutine.create(table.remove(tasks, 1))
    assert.equal("committed", select(2, coroutine.resume(worker)))
    bridge:bind_to_close(bus.server)
    bridge.taskService.Wait = function(_, seconds) bus.now = bus.now + seconds end
    bus.shutdown("test")
    assert.near(5.25, bus.now, 0.000001)
    local unresolved = bridge.store:list_unresolved_saves()
    assert.equal(1, #unresolved)
    assert.equal("shutdown_timeout", unresolved[1].reason)
    assert.equal(entryId, unresolved[1].entryId)
    local calls = #storage.calls
    assert(coroutine.resume(worker))
    assert.equal("dead", coroutine.status(worker))
    assert.equal(calls, #storage.calls)
    assert.is_nil(bridge.store:get_active_lease("alpha"))
    assert.equal(0, #bridge.store:list_pending_save_tasks())
    assert.equal(1, #bridge.store:list_unresolved_saves())
  end)

  it("关服时钟停滞且写槽任务未恢复时，等待次数仍受截止约束", function()
    local bus, _, _, bridge, _, storage = start(nil, {
      deferredRecovery = true, shutdownWaitTimeoutSeconds = 0.3,
    })
    bus:drain()
    local calls, waits = #storage.calls, 0
    bridge:bind_to_close(bus.server)
    bridge.taskService.Wait = function()
      waits = waits + 1
      assert.is_true(waits <= 3, "关服等待超过 0.3 秒的预算")
    end
    bus.shutdown("test")
    assert.are.equal(3, waits)
    bus:drain()
    assert.are.equal(calls, #storage.calls)
    assert.are.equal("shutdown_timeout", bridge.store:list_unresolved_saves()[1].reason)
  end)

  it("关服逻辑时钟到期后，在途普通写收到 504 不再派发", function()
    local bus, _, _, bridge = start(nil, {
      deferredRecovery = true, shutdownWaitTimeoutSeconds = 0.25,
    })
    bus:drain()
    bus.now = 100
    local calls = 0
    local update = bridge.store.storage.update
    bridge.store.storage.update = function(...)
      calls = calls + 1
      assert.is_true(calls <= 2, "普通写冲突重试次数失控")
      if calls == 1 then
        coroutine.yield()
        error("504 VersionConflict", 0)
      end
      return update(...)
    end
    local session = bus:session()
    local result
    local worker = coroutine.create(function()
      result = bridge.store:record_test_progress({
        accountKey = "alpha", entryId = session.entryId, opId = "late-conflict",
      }, bus.now)
    end)
    assert(coroutine.resume(worker))
    bridge:bind_to_close(bus.server)
    local waits = 0
    bridge.taskService.Wait = function()
      waits = waits + 1
      assert.is_true(waits <= 3)
    end
    bus.shutdown("test")
    assert.are.equal(100, bus.now)
    assert.are.equal(3, waits)
    assert(coroutine.resume(worker))
    assert.are.equal("dead", coroutine.status(worker))
    assert.are.equal(1, calls)
    assert.are.equal("write_deadline_exceeded", result.reason)
  end)

  it("关服硬截止时恢复队列即使有空写槽仍不派发释放", function()
    local bus, _, _, bridge, tasks, storage = start(nil, {
      deferredRecovery = true, shutdownWaitTimeoutSeconds = 90,
    })
    bus:drain()
    local calls, startAt = #storage.calls, bus.now
    bridge:bind_to_close(bus.server)
    bridge.taskService.Wait = function()
      bus.now = startAt + 30
      while tasks[1] do table.remove(tasks, 1)() end
    end
    bus.shutdown("test")
    assert.are.equal(calls, #storage.calls)
    assert.are.equal(startAt + 30, bus.now)
    assert.are.equal("shutdown_timeout", bridge.store:list_unresolved_saves()[1].reason)
    assert.is_not_nil(storage:peek_raw("progression", "test", "alpha").lease.ownerId)
  end)

  it("恢复期间另一账号触发共享读冷却后继续原入场", function()
    local bus, _, _, bridge, _, storage = start(nil, { deferredRecovery = true })
    local originalEntry = bus:session().entryId
    storage:queue_get_fault("other", { message = "311 NormalReadSpaceThrottle" })
    local failed = bridge.store:read_account_profile({ accountKey = "other", nowSeconds = bus.now })
    assert.is_true(failed.throttled)
    local firstAttemptAt
    bridge.taskService.Wait = function(_, seconds)
      assert.are.equal(1, #storage.calls)
      bus.now = bus.now + seconds
      firstAttemptAt = bus.now
    end
    bus:drain()
    assert.is_not_nil(firstAttemptAt)
    assert.are.equal(originalEntry, bus:session().entryId)
    assert.are.equal(constants.RECOVERY_STATUS.READY, bus:session().recoveryStatus)
    assert.are.equal("bridge-guid-1", bridge.store:get_active_lease("alpha").ownerId)
  end)

  it("关服释放按现成编排器分批错峰启动，全部租约在硬上限内回收且未决归零", function()
    local bus, _, _, bridge, tasks = start(nil, { deferredRecovery = true })
    bus:drain()
    assert.is_not_nil(bridge.store:get_active_lease("alpha"))
    for index = 1, 24 do
      local acquired = bridge.store:acquire_entry({
        accountKey = string.format("bot_%02d", index),
        actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
        entryId = "entry-" .. index,
        ownerId = "owner-" .. index,
      }, bus.now)
      assert.is_true(acquired.ok)
    end
    local originalSchedule = bridge.schedule_leave_save
    local dispatchLog = {}
    function bridge:schedule_leave_save(cleanup, onComplete)
      dispatchLog[#dispatchLog + 1] = { accountKey = cleanup.accountKey, at = self:_now() }
      return originalSchedule(self, cleanup, onComplete)
    end
    bridge:bind_to_close(bus.server)
    bridge.taskService.Wait = function(_, seconds)
      bus.now = bus.now + seconds
      if tasks[1] then table.remove(tasks, 1)() end
    end
    local started = bus.now
    bus.shutdown("test")

    assert.equal(25, #dispatchLog)
    local batches = {}
    for _, item in ipairs(dispatchLog) do
      local bucket = string.format("%.1f", item.at)
      batches[bucket] = (batches[bucket] or 0) + 1
    end
    assert.equal(10, batches[string.format("%.1f", started)])
    assert.equal(10, batches[string.format("%.1f", started + 0.5)])
    assert.equal(5, batches[string.format("%.1f", started + 1.0)])
    assert.is_true(bus.now <= started + bridge.store.shutdownWaitTimeoutSeconds + 0.001)
    assert.equal(0, #bridge.store:list_pending_save_tasks())
    assert.equal(0, #bridge.store:list_unresolved_saves())
    for index = 1, 24 do
      assert.is_nil(bridge.store:get_active_lease(string.format("bot_%02d", index)))
    end
    assert.is_nil(bridge.store:get_active_lease("alpha"))
  end)

  it("计划重启与直接关服均停收新入场和购买，已排队选卡先落盘再释放", function()
    for _, scheduled in ipairs({ true, false }) do
      local bus, _, _, bridge, tasks = start(function(profile) profile.wallet.beriBalance = 150 end)
      bridge:bind_to_close(bus.server)
      assert(bus.client:send_ship_action({ action = "choose_skill", choiceNumber = 1, skillId = 10 }))
      local rejected
      local function late()
        local session = bus:session()
        local buy = assert(combat.build_ship_action(session.entryId, session.voyageId, "late",
          { action = "purchase_ammo", ammoId = 2 }, session.connectionEpoch))
        bus.remote:FireServer(buy)
        rejected = bus.server:submit_weapon_intent(session, buy)
        bus.players.PlayerAdded:emit(fixture.player("late"))
        bus.server:register_bot({ accountKey = "latebot" })
        bus.run.PreSimulation:emit(1)
        bus:step(0)
      end
      bridge.taskService.Wait = function(_, seconds)
        bus.now = bus.now + seconds
        if not rejected then late() end
        if tasks[1] then table.remove(tasks, 1)() end
      end
      if scheduled then
        bus.restart:emit(20)
        late()
      end
      bus.shutdown("test")
      assert.are.equal("server_closing", rejected.reason)
      assert.is_nil(registry.get_session(bus.server.registry, "late"))
      assert.is_nil(registry.get_session(bus.server.registry, "latebot"))
      local saved = bridge.store:read_account_profile({ accountKey = "alpha" }).record
      assert.are.same({ 10 }, saved.growth.skills)
      assert.are.equal(150, saved.wallet.beriBalance)
      assert.is_nil(saved.lease.ownerId)
      assert.are.equal(0, #tasks)
      assert.are.equal(0, #bridge.store:list_unresolved_saves())
    end
  end)

  it("重启和关服共用超时预算，原操作超时后停续租且迟到队列不能覆盖新服", function()
    local bus, _, _, bridge, _, storage = start(nil, { deferredRecovery = true })
    bus:drain()
    local session = bus:session()
    bridge:bind_to_close(bus.server)
    bridge.taskService.Wait = function(_, seconds) bus.now = bus.now + seconds end
    assert(bus.client:send_ship_action({ action = "choose_skill", choiceNumber = 1, skillId = 10 }))
    bus.restart:emit(40)
    bus.shutdown("test")
    assert.is_true(bus.now <= 35.001)
    local unresolved = bridge.store:list_unresolved_saves()
    assert.are.equal(1, #unresolved)
    assert.are.equal("shutdown_timeout", unresolved[1].reason)
    assert.is_nil(bridge.store:get_active_lease("alpha"))
    local nextStore = require("server.rules.profile_store").new({
      isolation = bridge.isolation, storage = storage:open_handle("progression", "test", "new"),
    })
    local acquired = nextStore:acquire_entry({ accountKey = "alpha", entryId = "new", ownerId = "new" }, 306)
    assert.is_true(acquired.ok)
    bus:drain()
    assert.are.same(acquired.profile, nextStore:read_account_profile(session).record)
  end)

  it("续租临时失败后业务不抢写，已到期的续租排在同账号前序业务后恢复", function()
    local bus, _, _, bridge, _, storage = start(nil, { deferredRecovery = true })
    bus:drain()
    bus.now = bus.now + 10
    storage:queue_update_fault("alpha", { kind = "unknown_not_committed" })
    bus.run.PreSimulation:emit(10)
    bus:drain()
    local session = bus:session()
    local result
    bridge:submit_test_progress(bus.server, {
      accountKey = "alpha", entryId = session.entryId, opId = "blocked",
    }, function(reply) result = reply end)
    bus.now = bus.now + 1
    bus.run.PreSimulation:emit(1)
    bus:drain()
    assert.are.equal("lease_renew_failed", result.reason)
    local saved = bridge.store:read_account_profile(session).record
    assert.are.equal(0, saved.testProgress)
    assert.are.equal(16, saved.lease.renewedAtSeconds)
  end)

  it("在线续租连续限流时只按共享退避探测，不在冷却内追加读写且不误延长租约", function()
    local bus, _, _, bridge, _, storage = start(nil, { deferredRecovery = true, leaseTtlSeconds = 30 })
    bus:drain()
    local before = #storage.calls
    for _ = 1, 3 do
      storage:queue_update_fault("alpha", { kind = "before_transform_error", message = "311" })
    end
    for now = 26, 34 do
      bus.now = now
      bus.run.PreSimulation:emit(1)
      bus:drain()
    end
    -- 变换前 311 不再触发任何回读；共享退避 2s/4s/8s 决定只在 26、28、32 秒各探测一次。
    assert.are.equal(3, #storage.calls - before)
    assert.are.equal(35, bridge.store:get_active_lease("alpha").expiresAtSeconds)
    bus.now = 44
    bus.run.PreSimulation:emit(10)
    bus:drain()
    -- 第三次探测后的共享截止点已越过租约到期：冷却内零派发，过期后不误续期。
    assert.are.equal(3, #storage.calls - before)
    assert.is_nil(bridge.store:get_active_lease("alpha"))
    assert.are.equal(35, bridge.store:read_account_profile({ accountKey = "alpha" }).record.lease.expiresAtSeconds)
  end)

  it("写后丢回包的续租在本地到期遇读冷却时保留会话，冷却结束回读恢复后再续期", function()
    local bus, _, _, bridge, _, storage = start(nil, { deferredRecovery = true, leaseTtlSeconds = 30 })
    bus:drain()
    bus.now = 15
    storage:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "renew_reply_lost" })
    storage:queue_get_fault("alpha", { message = "DataStore.GetAsync 311 NormalReadSpaceThrottle" })
    bus.run.PreSimulation:emit(10)
    bus:drain()
    assert.is_not_nil(bus:session())
    assert.is_not_nil(bridge.store:get_active_lease("alpha").ownerId)

    bus.now = 35
    storage:queue_get_fault("alpha", { message = "DataStore.GetAsync 311 NormalReadSpaceThrottle" })
    assert.is_false(bridge.store:read_account_profile({
      accountKey = "alpha", nowSeconds = bus.now,
    }).ok)
    bus.run.PreSimulation:emit(1)
    bus:drain()
    assert.is_not_nil(bus:session(), "未确认续租在冷却期不得按本地旧到期回收会话")
    assert.are.equal(35, bridge.store:get_active_lease("alpha").expiresAtSeconds)

    bus.now = 44
    bus.run.PreSimulation:emit(9)
    bus:drain()
    assert.is_not_nil(bus:session())
    assert.are.equal(74, bridge.store:get_active_lease("alpha").expiresAtSeconds)
    bus.now = 45
    bus.run.PreSimulation:emit(1)
    bus:drain()
    assert.is_not_nil(bus:session())
    assert.are.equal(74, bridge.store:get_active_lease("alpha").expiresAtSeconds)
    bus.now = 55
    bus.run.PreSimulation:emit(10)
    bus:drain()
    assert.is_not_nil(bus:session())
    assert.are.equal(85, bridge.store:get_active_lease("alpha").expiresAtSeconds)
  end)

  it("回收已出船的入场后跨窗仍计实连，直到平台移除玩家", function()
    local bus, _, _, bridge = start(nil, { deferredRecovery = true, scenePlayerQuota = true, throttleWindowSeconds = 60 })
    bus:drain()
    local store = bridge.store
    local session = bus:session()
    assert.is_not_nil(session.voyageId)
    assert.equal(1, store.governor:snapshot(bus.now).quota.liveScenePlayers)

    bus.server:retire_entry("alpha", session.entryId)
    bus:drain()
    assert.is_nil(bus:session())
    assert.equal(1, #bus.players:GetPlayers())
    bus.now = 60
    assert.is_true(store:read_account_profile({ accountKey = "alpha", nowSeconds = bus.now }).ok)
    local quota = store.governor:snapshot(bus.now).quota
    assert.equal(1, quota.liveScenePlayers)
    assert.equal(1, quota.peakScenePlayers)

    bus.players.PlayerRemoving:emit(bus.player)
    assert.equal(0, store.governor:snapshot(bus.now).quota.liveScenePlayers)
  end)

  it("业务排队期间被接管，旧写被拒后回收原船，不再接受旧连接", function()
    local bus, _, _, bridge, _, storage = start(nil, { deferredRecovery = true })
    bus:drain()
    local session = bus:session()
    assert(bus.client:send_ship_action({ action = "choose_skill", choiceNumber = 1, skillId = 10 }))
    bus:step(0)
    local nextStore = require("server.rules.profile_store").new({
      isolation = bridge.isolation, storage = storage:open_handle("progression", "test", "new"),
    })
    bus.now = bus.now + 301
    assert(nextStore:acquire_entry({ accountKey = "alpha", entryId = "new", ownerId = "new" }, bus.now).ok)
    bus:drain()
    assert.is_nil(bus:session())
    assert.are.equal(0, registry.get_occupied_capacity(bus.server.registry))
    local saved = nextStore:read_account_profile(session).record
    assert.are.equal("new", saved.lease.ownerId)
    assert.are.same({}, saved.growth.skills)
  end)

  it("续租与业务串行，离场重试期间禁止续租", function()
    local bus, _, _, bridge, _, storage = start(nil, { deferredRecovery = true })
    bus:drain()
    local session = bus:session()
    bus.now = 15
    storage:queue_update_fault("alpha", { kind = "before_transform_error" })
    local during
    bridge.taskService.Wait = function(_, seconds)
      bus.now = bus.now + seconds
      bus.run.PreSimulation:emit(1)
      bus:drain()
      during = bridge.store:read_account_profile(session).record.lease.renewedAtSeconds
    end
    bus.players.PlayerRemoving:emit(bus.player)
    bus:drain()
    assert.are.equal(5, during)
    assert.is_nil(bridge.store:read_account_profile(session).record.lease.ownerId)
  end)

  it("释放回包和首次回读同时丢失仍能确认，持续拒写耗尽后停续租", function()
    for _, committed in ipairs({ true, false }) do
      local bus, _, _, bridge, _, storage = start(nil, { deferredRecovery = true })
      bus:drain()
      local store = bridge.store
      store.shutdownWaitTimeoutSeconds = 2
      bridge.taskService.Wait = function(_, seconds) bus.now = bus.now + seconds end
      local session = bus:session()
      if committed then
        storage:queue_update_fault("alpha", { kind = "unknown_after_commit" })
        storage:queue_get_fault("alpha", { message = "read_timeout" })
      else
        for _ = 1, 10 do storage:queue_update_fault("alpha", { kind = "unknown_not_committed" }) end
      end
      bus.players.PlayerRemoving:emit(bus.player)
      local result
      bridge:on_leave_save_settled("alpha", session.entryId, function(saved) result = saved end)
      bus:drain()
      assert.are.equal(committed, result.ok)
      assert.is_nil(store:get_active_lease("alpha"))
      assert.are.equal(committed and 0 or 1, #store:list_unresolved_saves())
      assert.is_true(bus.now <= 7)
      bus.now = bus.now + 90
      bus.run.PreSimulation:emit(90)
      bus:drain()
      local lease = store:read_account_profile(session).record.lease
      assert.is_true(lease.ownerId == nil or lease.renewedAtSeconds == 5)
    end
  end)

  it("集中离场的 32 艘中 26 次拒写，退避后全部释放且无未决", function()
    local storage = backend.new()
    local handle = storage:open_handle("progression", "test", "fleet")
    local bus, _, _, bridge, tasks = start(nil, { storage = handle, scenePlayerQuota = false })
    local accounts = {}
    bridge.taskService.Wait = function(_, seconds) coroutine.yield(seconds) end
    for index = 1, 32 do
      local key = "fleet" .. index
      accounts[index] = { accountKey = key, entryId = key, ownerId = key,
        actorKind = constants.ACTOR_KINDS.LOCAL_BOT, testAccountAlias = key }
      assert(bridge.store:acquire_entry(accounts[index], bus.now).ok)
      if index <= 26 then
        local storageKey = bridge.store:get_active_lease(key).storageKey
        storage:queue_update_fault(storageKey, { kind = "before_transform_error", message = "412" })
      end
      bridge:schedule_leave_save(accounts[index])
    end
    local update, active, peak = handle.update, 0, 0
    handle.update = function(...)
      active = active + 1
      peak = math.max(peak, active)
      coroutine.yield(0.05)
      active = active - 1
      return update(...)
    end
    local workers = {}
    for _, fn in ipairs(tasks) do
      workers[#workers + 1] = { run = coroutine.create(fn), wake = bus.now }
    end
    local deadline = bus.now + 30
    while #workers > 0 do
      for index = #workers, 1, -1 do
        local worker = workers[index]
        if bus.now >= worker.wake then
          local ok, delay = coroutine.resume(worker.run)
          assert(ok, delay)
          if coroutine.status(worker.run) == "dead" then
            table.remove(workers, index)
          else
            worker.wake = bus.now + delay
          end
        end
      end
      bus.now = bus.now + 0.05
      assert.is_true(bus.now < deadline)
    end
    assert.is_true(peak > 0 and peak <= 4)
    for _, account in ipairs(accounts) do
      assert.is_nil(bridge.store:read_account_profile(account).record.lease.ownerId)
      assert.is_nil(bridge.store:get_active_lease(account.accountKey))
    end
    assert.are.equal(0, #bridge.store:list_pending_save_tasks())
    assert.are.equal(0, #bridge.store:list_unresolved_saves())
  end)

  it("七阶各四种装配延续在航战舰，生命皮肤保留比例与状态期限", function()
    local resolver = require("client.rules.ship_appearance_resolver")
    local bus = start(function(profile)
      profile.growth = {
        level = 32, xpQuarters = 0, choices = { 10, 27 },
        skills = { 1, 2, 3, 4, 5, 6, 7, 8, 9, 19, 20, 21, 22, 23, 24, 25, 26 },
      }
    end)
    local session = bus:session()
    session.combat.hp = 2700
    session.combat.cooldowns.cannon = 12
    session.combat.sprintUntil = 9
    bus.server:update_combat_state(session, session.combat)
    local profile = combat.copy(bus:record())
    local function equip(skin, tier, hp)
      profile.equipment.skinKey = skin
      bus.server:apply_profile(bus:session(), profile)
      bus:step(0)
      local snapshot = bus.client.syncState.currentSnapshot
      local state = snapshot.combat
      assert.are.same({ session.voyageId, tier, hp, hp * 2, 12, 9 }, {
        snapshot.voyageId, state.hullTier, state.hp, state.maxHp, state.cooldowns.cannon, state.sprintUntil,
      })
      local base = "ship_lv" .. tier
      local plan = resolver.resolve({ shipKey = state.skin or base, fallbackShipKey = base })
      assert.are.equal(skin or base, plan.resolvedKey)
      assert.is_truthy(plan.presetUri)
    end
    for tier = 1, 7 do
      if tier > 1 then
        profile.growth = assert(require("common.domain.growth").choose(profile.growth, tier + 25).growth)
      end
      equip(nil, tier, 2700)
      for _, key in ipairs({ "skin_01", "skin_07", "skin_10" }) do equip(key, tier, 2700) end
    end
    equip("skin_09", 7, 2850)
    equip(nil, 7, 2700)
  end)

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

  it("低级船也可切换已购弹种并按发射时的链弹结算，拒绝装配未购弹种", function()
    local bus, receipts = start(function(profile)
      profile.growth = { level = 2, xpQuarters = 0, skills = { 10, 19 }, choices = {} }
      profile.equipment.owned = { 1, 3, 5, 6, 14, 20 }
      profile.equipment.ammoId = 3
    end)
    local enemy = bus.server:register_bot({ accountKey = "target" }).session
    local position = { x = 0, y = 0.5, z = 0 }
    bus.server:update_ship_pose("alpha", position, 0)
    bus.server:update_ship_pose("target", { x = 0, y = 0.5, z = 25 }, 180)
    bus:step(0)
    assert.are.equal(3, bus.client.syncState.currentSnapshot.combat.ammoId)
    local aim = { weapon = "cannon", aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1 }
    assert(bus.client:send_weapon_intent(aim))
    assert(bus.client:send_ship_action({ action = "select_ammo", ammoId = 5 }))
    bus:step(0)
    bus:drain()
    assert.are.equal("chain", receipts[1].salvo.ammo)
    assert.are.equal(5, bus.client.syncState.currentSnapshot.combat.ammoId)
    bus:step(1.25)
    local target = registry.get_session(bus.server.registry, enemy.accountKey)
    assert.is_true(target.combat.chainStacks > 0)
    assert.is_true(target.combat.chainStacks <= 3)
    assert.are.equal(0, target.combat.igniteStacks)
    bus:step(10)
    assert.are.equal(0, registry.get_session(bus.server.registry, enemy.accountKey).combat.chainStacks)
    local m1, rejected = start(function(profile)
      profile.growth = { level = 1, xpQuarters = 0, skills = { 10 }, choices = {} }
    end)
    assert(m1.client:send_ship_action({ action = "select_ammo", ammoId = 5 }))
    m1:step(0)
    m1:drain()
    assert.are.equal("ammo_not_owned", rejected[1].reason)
    assert.are.equal(1, m1:record().equipment.ammoId)
  end)

  it("七阶在途切遍五弹与换肤，原装填不变，十八炮与双雷按各自发射时皮肤逐发扣血", function()
    local bus, receipts = start(function(profile)
      local skills = {}
      for id = 1, 32 do skills[id] = id end
      profile.growth = { level = 32, xpQuarters = 0, choices = {}, skills = skills }
      profile.equipment.owned = { 1, 2, 3, 4, 5, 6, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24 }
      profile.equipment.ammoId = 2
    end)
    local target = bus.server:register_bot({ accountKey = "target" }).session
    bus.server:update_ship_pose("alpha", { x = 0, y = 0, z = 0 }, 0)
    bus.server:update_ship_pose("target", { x = 0, y = 0, z = 50 }, 180)
    assert(bus.server:update_combat_state(target, { hp = 6450, maxHp = 6450, cooldowns = {} }))
    local function equip_skin(key)
      local profile = combat.copy(bus:record())
      profile.equipment.skinKey = key
      bus.server:apply_profile(bus:session(), profile)
      bus:step(0)
    end
    local function fire(weapon)
      assert(bus.client:send_weapon_intent({
        weapon = weapon, aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1,
      }))
      bus:step(0)
      return assert(receipts[#receipts].salvo)
    end
    equip_skin("skin_10")
    local cannon = fire("cannon")
    equip_skin("skin_07")
    local torpedo = fire("torpedo")
    equip_skin(nil)
    assert.are.same({ 18, "solid", 2, "tiger_whale" }, {
      #cannon.inFlight, cannon.ammo, #torpedo.inFlight, torpedo.ammo,
    })
    local area = bus.client.syncState.area.objects
    for _, id in ipairs({ 3, 4, 5, 1, 2 }) do
      assert(bus.client:send_ship_action({ action = "select_ammo", ammoId = id }))
      bus:step(0.125)
      bus:drain()
      local current = bus.client.syncState.currentSnapshot.combat
      assert.are.same({ id, id, 7, 11 }, {
        bus:record().equipment.ammoId, current.ammoId, current.cooldowns.cannon, current.cooldowns.torpedo,
      })
      assert.are.same(cannon, area[cannon.id])
      assert.are.same(torpedo, area[torpedo.id])
    end
    bus:step(0.625)
    assert.are.equal(2850, area[target.voyageId].hp)
    bus:step(0.5)
    assert.are.equal(2210, area[target.voyageId].hp)
    assert.are.equal(2210, registry.get_session(bus.server.registry, "target").combat.hp)
    local hits = {}
    for _, message in ipairs(bus.received) do
      for _, hit in ipairs(message.hits or {}) do hits[#hits + 1] = hit end
    end
    assert.are.equal(20, #hits)
    local indices = {}
    for i, hit in ipairs(hits) do
      assert.are.equal(target.voyageId, hit.targetVoyageId)
      assert.are.equal(i <= 18 and cannon.id or torpedo.id, hit.salvoId)
      if i <= 18 then
        assert.are.equal(6450 - 200 * i, hit.hp)
        indices[i] = hit.shotIndex
      end
    end
    table.sort(indices)
    for i = 1, 18 do assert.are.equal(i, indices[i]) end
    assert.are.same({ 1, 2530, 2, 2210 }, {
      hits[19].shotIndex, hits[19].hp, hits[20].shotIndex, hits[20].hp,
    })
  end)

  it("四桅帆船直购六类配件，双方同步满配属性，重进保留装配和余额", function()
    local stats = require("common.domain.ship_stats")
    local bus, receipts, _, bridge, _, storage = start(function(profile)
      profile.growth = {
        level = 15, xpQuarters = 0, choices = {},
        skills = { 1, 2, 27, 3, 4, 28, 5, 6, 29, 7, 8, 30, 9, 10, 31 },
      }
      profile.wallet.beriBalance = 39095
    end)
    local function submit(intent)
      local request = assert(bus.client:send_ship_action(intent))
      bus:step(0)
      bus:drain()
      assert.is_true(receipts[#receipts].accepted)
      return request
    end
    for id = 2, 5 do
      submit({ action = "purchase_ammo", ammoId = id })
    end
    submit({ action = "select_ammo", ammoId = 5 })
    local session = bus:session()
    bus.server:update_combat_state(session, { hp = 1700, cooldowns = { cannon = 12 } })
    local key = bridge.store:get_active_lease("alpha").storageKey
    storage:queue_update_fault(key, { kind = "unknown_after_commit" })
    for _, id in ipairs({ 9, 13, 19, 24, 28 }) do
      local request = submit({ action = "purchase_equipment", itemId = id })
      bus.remote:FireServer(request)
      bus:drain()
    end
    local function check_loadout(state)
      local ship = stats.resolve(state)
      assert.are.same({ 1, 2, 3, 4, 5 }, state.ownedAmmo)
      assert.are.same({ 0, 5, 20, 2400, 19, 24, 1920, 240 }, {
        state.growth.balance, state.ammoId, ship.speed, state.maxHp, ship.cannonId, ship.torpedoId,
        ship.ram.damage, ship.ram.selfDamage,
      })
    end
    local view = bus.client.syncState.currentSnapshot.combat
    assert.are.same({ 2200, 12 }, { view.hp, view.cooldowns.cannon })
    check_loadout(view)
    check_loadout(bus:session().combat)
    assert.are.equal(28, #bus:record().equipment.owned)
    assert.is_true(bridge.store:release_entry({ accountKey = "alpha", entryId = session.entryId }, bus.now).ok)
    local recovered = bridge.store:acquire_entry({
      accountKey = "alpha", entryId = "next", actorKind = constants.ACTOR_KINDS.PLAYER,
      ownerId = "next", testAccountAlias = "alpha",
    }, bus.now)
    assert.is_true(recovered.ok)
    local nextBus = fixture.start({ requiresRecovery = function() return true end }, {})
    nextBus.server:complete_recovery("alpha", recovered.sessionProfileData)
    nextBus:step(0)
    check_loadout(nextBus.client.syncState.currentSnapshot.combat)
  end)

  it("直购 48 磅炮补齐前置，同号重发只扣一次差价", function()
    for _, case in ipairs({
      { owned = { 1, 6, 14, 20 }, cost = 8070 },
      { owned = { 1, 6, 14, 15, 16, 20 }, cost = 7800 },
    }) do
      local bus, receipts = start(function(profile)
        profile.growth = { level = 1, xpQuarters = 0, skills = { 10 }, choices = {} }
        profile.equipment.owned = case.owned
        profile.wallet.beriBalance = 9000
      end)
      local request = assert(bus.client:send_ship_action({ action = "purchase_equipment", itemId = 19 }))
      bus:step(0)
      bus:drain()
      assert.is_true(receipts[1].accepted)
      bus.remote:FireServer(request)
      bus:drain()
      local view = bus.client.syncState.currentSnapshot.combat
      assert.are.equal(9000 - case.cost, view.growth.balance)
      assert.are.equal(view.growth.balance, bus:record().wallet.beriBalance)
      assert.are.same({ 6, 14, 15, 16, 17, 18, 19, 20 }, view.equipment.owned)
    end
  end)

  it("正式损管请求在战斗步生效，同号仅一次并同步全部十次恢复", function()
    local bus, receipts = start(function(profile)
      profile.growth = { level = 2, xpQuarters = 0, skills = { 10, 11 }, choices = {} }
    end)
    bus.server:update_ship_pose("alpha", { x = 0, y = 0.5, z = 0 }, 0)
    bus.server:update_combat_state(bus:session(), { hp = 300, cooldowns = {} })
    local request = assert(bus.client:send_ship_action({ action = "repair" }))
    bus.remote:FireServer(request)
    bus:step(0)
    assert.are.equal(1, #receipts)
    assert.is_true(receipts[1].accepted)
    assert.are.equal(315, bus.client.syncState.currentSnapshot.combat.hp)
    assert.are.equal(bus.now + 60, bus:session().combat.cooldowns.repair)
    bus.remote:FireServer(request)
    bus.client:send_ship_action({ action = "repair" })
    bus:step(1)
    assert.are.equal("cooldown", receipts[2].reason)
    assert.are.equal(330, bus:session().combat.hp)
    bus:step(9)
    assert.are.equal(450, bus.client.syncState.currentSnapshot.combat.hp)
    assert.are.equal(450, bus:session().combat.hp)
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

describe("拾取回执与个人主档", function()
  local function collect(flow, bus, item, batch, roll)
    local session = bus:session()
    local reward = require("common.domain.rewards").resolve(item, roll, session.combat.growth.level)
    flow:claim(bus.server, {
      object = { id = item .. ":" .. batch, item = item, batch = batch },
      session = session, time = bus.now, reward = assert(reward),
    })
  end

  it("拾取写遇 311 等共享冷却结束才入账", function()
    local bus, _, service, _, _, storage = start()
    local flow = require("server.host.pickup_flow").new(service)
    storage:queue_update_fault("alpha", { kind = "before_transform_error", message = "311" })
    collect(flow, bus, "bottle", 1, 1)
    bus:drain()
    local calls = #storage.calls
    bus:step(1)
    flow:retry(bus.server, bus.now)
    bus:drain()
    assert.are.equal(calls, #storage.calls)
    bus:step(2)
    flow:retry(bus.server, bus.now)
    bus:drain()
    assert.are.equal(50, bus:record().wallet.beriBalance)
  end)

  it("拾取失败按账号与业务编号确定性错峰重试，不固定对齐整秒", function()
    local bus, _, service, bridge = start()
    local flow = require("server.host.pickup_flow").new(service)
    local store = bridge.store
    local originalApply = store.apply_account_mutation
    function store:apply_account_mutation(params, now)
      if params.opType == "pickup" then
        return { ok = false, reason = "retry_busy" }
      end
      return originalApply(self, params, now)
    end
    collect(flow, bus, "bottle", 1, 1)
    bus:drain()
    local first = assert(flow.pending["bottle:1"])
    local firstDelay = first.retryAt - bus.now
    assert.is_true(firstDelay >= 0.5 and firstDelay < 1)
    flow.pending["bottle:1"] = nil
    collect(flow, bus, "bottle", 1, 1)
    bus:drain()
    local replay = assert(flow.pending["bottle:1"])
    assert.are.equal(firstDelay, replay.retryAt - bus.now, "同一操作重试相位必须确定一致")
    flow.pending["bottle:1"] = nil
    collect(flow, bus, "bottle", 2, 1)
    bus:drain()
    local other = assert(flow.pending["bottle:2"])
    assert.are_not.equal(firstDelay, other.retryAt - bus.now, "不同业务编号不得齐射到同一时刻")
  end)

  it("满级争宝后从第十八手补到三十二手，拒绝隐藏项并逐阶核对双端炮雷", function()
    local growth = require("common.domain.growth")
    local skill_view = require("client.rules.skill_view")
    local stats = require("common.domain.ship_stats")
    local bus, receipts, service = start(function(profile)
      profile.growth = {
        level = 32, xpQuarters = 0, choices = { 10, 27 },
        skills = { 1, 2, 3, 4, 5, 6, 7, 8, 9, 19, 20, 21, 22, 23, 24, 25, 26 },
      }
    end)
    service.ledger.rng = function(low) return low end
    local flow = require("server.host.pickup_flow").new(service)
    collect(flow, bus, "chest", 1, 100)
    collect(flow, bus, "chest", 2, 1)
    bus:drain()
    local voyage = bus:session().voyageId
    local panel = skill_view.new()
    local function choose(number, skillId)
      assert(bus.client:send_ship_action({ action = "choose_skill", choiceNumber = number, skillId = skillId }))
      bus:step(0)
      bus:drain()
      return receipts[#receipts]
    end
    assert.are.equal("hidden_choice", choose(18, 11).reason)
    local cannons = { 3, 4, 8, 10, 10, 12, 18 }
    for number = 18, 32 do
      local snapshot = bus.client.syncState.currentSnapshot
      skill_view.apply_snapshot(panel, snapshot, bus.now)
      local view = skill_view.project(panel, bus.now)
      assert.are.equal(33 - number, view.pendingCount)
      assert.are.equal(300, view.balance)
      local tier = math.min(7, number - 17)
      local ship = stats.resolve(snapshot.combat)
      assert.are.same({ voyage, tier, cannons[tier], tier >= 5 and 2 or 1 },
        { snapshot.voyageId, ship.hullTier, ship.cannonCount, ship.torpedoCount })
      if number < 24 then
        assert.are.equal(2, #view.choices)
        local nextTier = tier + 1
        local preview = string.format("单舷 %d 炮 · %d 管鱼雷", cannons[nextTier], nextTier >= 5 and 2 or 1)
        assert.matches(preview, view.choices[2].description, 1, true)
        assert.is_true(choose(number, number + 9).accepted)
      else
        if number == 24 then
          assert.are.equal(1, #view.choices)
          assert.are.equal(10, view.choices[1].skillId)
          assert.are.equal("hidden_choice", choose(number, 15).reason)
        end
        assert.is_true(choose(number, view.choices[1].skillId).accepted)
      end
      assert.are.equal(math.min(7, tier + 1), bus:session().combat.hullTier)
    end
    assert.are.equal(30250 * 4, growth.cumulative_xp_quarters(bus:record().growth))
    assert.are.equal(32, #bus:record().growth.skills)
    assert.are.equal(0, bus.client.syncState.currentSnapshot.combat.growth.pendingChoices)
  end)

  local function level_two(profile)
    profile.growth = { level = 2, xpQuarters = 0, skills = { 10, 19 }, choices = {} }
  end

  it("同批重放、写后丢回包和暂时写失败都只入一次账，旧回执不会覆盖新拾取", function()
    local bus, _, service, bridge, _, storage = start(level_two)
    local flow = require("server.host.pickup_flow").new(service)
    local key = bridge.store:get_active_lease("alpha").storageKey
    local shopUpdates = 0
    bus.server.hooks.onDiamondBalanceChanged = function() shopUpdates = shopUpdates + 1 end
    storage:queue_update_fault(key, { kind = "unknown_after_commit" })
    collect(flow, bus, "chest", 1, 1)
    collect(flow, bus, "chest", 1, 1)
    assert.are.equal("pending", bus:session().combat.pickup.status)
    assert.are.equal(0, bus:record().wallet.beriBalance)
    bus:drain()
    assert.are.equal(300, bus:record().wallet.beriBalance)
    assert.are.equal("confirmed", bus.client.syncState.currentSnapshot.combat.pickup.status)

    storage:queue_update_fault(key, { kind = "unknown_not_committed" })
    storage:queue_get_fault(key, { message = "retry" })
    collect(flow, bus, "chest", 2, 90)
    bus:drain()
    assert.are.equal("pending", bus:session().combat.pickup.status)
    assert.are.equal(0, bus:record().wallet.diamondBalance)
    collect(flow, bus, "bottle", 1, 1)
    bus:step(constants.SYNC_RETRY_INTERVAL_SECONDS)
    flow:retry(bus.server, bus.now)
    bus:drain()
    local snapshot = bus.client.syncState.currentSnapshot
    assert.are.equal("bottle:1", snapshot.combat.pickup.id)
    assert.are.equal(350, snapshot.combat.growth.balance)
    assert.are.equal(200, snapshot.entitlements.diamondBalance)
    assert.are.equal(200, bus:record().wallet.diamondBalance)
    assert.are.equal(1, shopUpdates)

    collect(flow, bus, "chest", 3, 85)
    collect(flow, bus, "chest", 3, 85)
    bus:drain()
    assert.are.equal(300, bus:record().wallet.diamondBalance)
    assert.are.equal(2, shopUpdates)
  end)

  local function collect_on_exit()
    local bus, _, _, bridge, tasks, storage = start(nil, {
      deferredRecovery = true, leaseTtlSeconds = 30, pickups = { idPrefix = "leave" },
    })
    bus:drain()
    local key = bridge.store:get_active_lease("alpha").storageKey
    local function fail_write(kind)
      storage:queue_update_fault(key, { kind = kind or "unknown_not_committed" })
      storage:queue_get_fault(key, { message = "暂时不可读" })
    end
    local pickups = require("server.rules.pickups")
    local sea = bus.server.pickups
    pickups.set_roll(sea, "bottle", 1)
    bus.server:update_ship_pose("alpha", { x = 120, y = 0.5, z = 60 }, 0)
    bus:step(0)
    local bottle = assert(pickups.spawn_bottle(sea, bus.now)).object
    bottle.position = { x = 120, y = 0.5, z = 60 }
    fail_write()
    bus:step(0.1)
    assert.are.equal("pending", bus:session().combat.pickup.status)
    bridge.taskService.Wait = function(_, seconds) bus.now = bus.now + seconds end
    function bus:close()
      function bridge.taskService.Wait(_, seconds)
        bus.now = bus.now + seconds
        if tasks[1] then table.remove(tasks, 1)() end
      end
      bridge:bind_to_close(self.server)
      self.shutdown("test")
    end
    return bus, bridge.store, fail_write, bridge, storage
  end

  local function pending_after_throttle()
    local bus, store, fail_write, bridge, storage = collect_on_exit()
    bus:drain()
    throttle_renewal(bus, bridge, storage)
    return bus, store, bridge, storage, fail_write
  end

  it("续租限流后离场终写不等续租闸门，恢复后拾瓶写后丢回包仍按原批次只入账一次", function()
    local bus, store, _, storage, fail_write = pending_after_throttle()
    local started = bus.now
    fail_write("before_transform_error")
    fail_write("before_transform_error")
    for _ = 1, 2 do storage:queue_update_fault("alpha", { kind = "unknown_after_commit" }) end
    bus.players.PlayerRemoving:emit(bus.player)
    bus:drain()
    assert.is_true(bus.now - started >= constants.SYNC_RETRY_INTERVAL_SECONDS and bus.now - started < 20)
    local saved = store:read_account_profile({ accountKey = "alpha" }).record
    assert.are.equal(50, saved.wallet.beriBalance)
    assert.is_not_nil(saved.processedOps["pickup:leave:bottle:1"])
    assert.is_nil(saved.lease.ownerId)
    assert.is_nil(store:get_active_lease("alpha"))
    assert.are.equal(0, #store:list_pending_save_tasks())
    assert.are.equal(0, #store:list_unresolved_saves())
  end)

  it("续租限流到租约过期后离场仍尝试到截止，失败保留原拾取编号并记为离场写超时", function()
    local bus, store, fail_write, bridge, storage = collect_on_exit()
    bus:drain()
    local expires = bus:record().lease.expiresAtSeconds
    throttle_renewal(bus, bridge, storage)
    for _ = 1, 30 do fail_write("before_transform_error") end
    bus.players.PlayerRemoving:emit(bus.player)
    bus:drain()
    local unresolved = store:list_unresolved_saves()
    assert.are.equal(1, #unresolved)
    assert.are.equal("pickup:leave:bottle:1", unresolved[1].opId)
    assert.are.equal("leave_write_timeout", unresolved[1].reason)
    assert.is_true(bus.now > expires)
    assert.is_true(bus.now < expires + store.shutdownWaitTimeoutSeconds + 1)
    assert.are.equal(0, storage:peek_raw("progression", "test", "alpha").wallet.beriBalance)
    assert.is_nil(store:get_active_lease("alpha"))
    assert.are.equal(0, #store:list_pending_save_tasks())
  end)

  it("续租退避中租约已过期但未被接管，离场终写与释放仍落盘且原拾取编号只入账一次", function()
    local bus, store, _, bridge, storage = collect_on_exit()
    bus:drain()
    local expires = bus:record().lease.expiresAtSeconds
    throttle_renewal(bus, bridge, storage)
    assert.is_not_nil(store.activeLeases["alpha"].renewRetry)
    bridge.taskService.Wait = function(_, seconds) bus.now = bus.now + seconds end
    bus.now = expires + 1
    local blocked = store:apply_account_mutation({
      accountKey = "alpha",
      entryId = bus:session().entryId,
      opId = "ordinary-after-expiry",
      opType = "test_progress",
      mutator = function(draft)
        draft.testProgress = draft.testProgress + 1
        return true
      end,
    }, bus.now)
    assert.is_false(blocked.ok)
    assert.are.equal("lease_renew_failed", blocked.reason)

    bus.players.PlayerRemoving:emit(bus.player)
    bus:drain()
    local saved = store:read_account_profile({ accountKey = "alpha" }).record
    assert.are.equal(50, saved.wallet.beriBalance)
    assert.is_not_nil(saved.processedOps["pickup:leave:bottle:1"])
    assert.is_nil(saved.processedOps["ordinary-after-expiry"])
    assert.is_nil(saved.lease.ownerId)
    assert.is_nil(store:get_active_lease("alpha"))
    assert.are.equal(0, #store:list_pending_save_tasks())
    assert.are.equal(0, #store:list_unresolved_saves())
  end)

  it("续租退避期间新服接管，旧服立即停止补账和释放", function()
    local bus, store, bridge, storage = pending_after_throttle()
    local expires = bus:record().lease.expiresAtSeconds
    local nextStore = require("server.rules.profile_store").new({
      isolation = bridge.isolation, storage = storage:open_handle("progression", "test", "new"),
    })
    bus.players.PlayerRemoving:emit(bus.player)
    local acquired = nextStore:acquire_entry({ accountKey = "alpha", entryId = "new", ownerId = "new" }, expires)
    assert.is_true(acquired.ok)
    local started = bus.now
    bus:drain()
    assert.are.equal(started + 2, bus.now)
    assert.are.same(acquired.profile, nextStore:read_account_profile({ accountKey = "alpha" }).record)
    assert.is_nil(store:get_active_lease("alpha"))
    local unresolved = store:list_unresolved_saves()
    assert.are.equal(1, #unresolved)
    assert.are.equal("pickup:leave:bottle:1", unresolved[1].opId)
    assert.are.equal("lease_lost", unresolved[1].reason)
  end)

  it("离场续租等待中保存或关服超时，保留原拾取编号且迟到任务不再写入", function()
    for _, closing in ipairs({ true, false }) do
      local bus, store, bridge, storage = pending_after_throttle()
      store.shutdownWaitTimeoutSeconds = 2
      bus.players.PlayerRemoving:emit(bus.player)
      local before = #storage.calls
      bridge.taskService.Wait = function()
        if closing then bus:close() else bus.now = bus.now + 2 end
      end
      bus:drain()
      assert.are.equal(before, #storage.calls)
      assert.is_not_nil(storage:peek_raw("progression", "test", "alpha").lease.ownerId)
      local unresolved = store:list_unresolved_saves()
      assert.are.equal(1, #unresolved)
      assert.are.equal("pickup:leave:bottle:1", unresolved[1].opId)
      assert.are.equal(closing and "shutdown_timeout" or "leave_write_timeout", unresolved[1].reason)
      assert.is_nil(store:get_active_lease("alpha"))
    end
  end)

  it("拾瓶写入和离场补写连续失败时，释放租约前仍按原批次到账", function()
    local bus, store, fail_write = collect_on_exit()
    bus:drain()
    assert.are.equal(0, bus:record().wallet.beriBalance)
    fail_write()
    bus.players.PlayerRemoving:emit(bus.player)
    assert.is_nil(bus:session())
    bus:drain()
    assert.is_nil(store:get_active_lease("alpha"))
    local record = store:read_account_profile({ accountKey = "alpha" }).record
    assert.are.equal(50, record.wallet.beriBalance)
    assert.are.equal(0, #store:list_pending_save_tasks())
  end)

  it("首次拾取写入未返回就离场，回读失联和写后丢回包仍只给一份", function()
    local bus, store, fail_write = collect_on_exit()
    fail_write("unknown_after_commit")
    bus.players.PlayerRemoving:emit(bus.player)
    bus:drain()
    assert.is_nil(store:get_active_lease("alpha"))
    local record = store:read_account_profile({ accountKey = "alpha" }).record
    assert.are.equal(50, record.wallet.beriBalance)
  end)

  it("关服时在原账号队列补回拾取，清空离场任务后释放租约", function()
    local bus, store, fail_write = collect_on_exit()
    bus:drain()
    fail_write()
    bus:close()
    local record = store:read_account_profile({ accountKey = "alpha" }).record
    assert.are.equal(50, record.wallet.beriBalance)
    assert.is_nil(record.lease.ownerId)
    assert.are.equal(0, #store:list_pending_save_tasks())
    assert.are.equal(0, #store:list_unresolved_saves())
  end)

  it("离场补写超时以原拾取编号记为未决并停止续约", function()
    local bus, store, fail_write = collect_on_exit()
    store.shutdownWaitTimeoutSeconds = 1
    fail_write()
    bus.players.PlayerRemoving:emit(bus.player)
    bus:drain()
    local unresolved = store:list_unresolved_saves()
    assert.are.equal(1, #unresolved)
    assert.are.equal("pickup:leave:bottle:1", unresolved[1].opId)
    assert.is_nil(store:get_active_lease("alpha"))
  end)

  it("两批百分比奖励各给 37.5 经验，双端与主档合计 175 经验", function()
    local bus, _, service = start(level_two)
    local flow = require("server.host.pickup_flow").new(service)
    for batch = 1, 2 do
      collect(flow, bus, "chest", batch, 91)
      bus:drain()
      assert.are.equal(batch * 37.5, bus:session().combat.growth.experience)
      assert.are.equal(batch * 37.5, bus.client.syncState.currentSnapshot.combat.growth.experience)
    end
    assert.are.equal(300, bus:record().growth.xpQuarters)
    assert.are.equal(175 * 4, require("common.domain.growth").cumulative_xp_quarters(bus:record().growth))
  end)
end)

describe("正式齐射、击沉双档与回港", function()
  local function join_opponent(bus, service, bridge)
    local candidates = { 2, 3, 6 }
    service.ledger.rng = function(index) return candidates[index] end
    local bot = bus.server:register_bot({ accountKey = "bot_bravo", requiresRecovery = true }).session
    local recovery = bridge.store:acquire_entry({
      accountKey = bot.accountKey, actorKind = bot.actorKind, entryId = bot.entryId, ownerId = "owner",
    }, bus.now)
    assert.is_true(recovery.ok)
    local result = bus.server:complete_recovery(bot.accountKey, recovery.sessionProfileData)
    assert.are.equal("spawned", result.action)
    function bus:opponent()
      return registry.get_session(self.server.registry, bot.accountKey)
    end
    function bus:other_record()
      return bridge.store:get_active_lease(bot.accountKey).profile
    end
    bus:drain()
  end

  local function duel()
    local bus, _, service, bridge = start(function(profile)
      profile.growth = { level = 1, xpQuarters = 0, skills = { 10 }, choices = {} }
      profile.equipment.owned = { 1, 2, 6, 14, 20 }
      profile.equipment.ammoId = 2
      profile.wallet.beriBalance = 200
    end)
    join_opponent(bus, service, bridge)
    bus.server:update_ship_pose("alpha", { x = 0, y = 0.5, z = 0 }, 0)
    bus.server:update_combat_state(bus:session(), { hp = 420, cooldowns = {} })
    bus:step(0)
    return bus, bridge.store
  end

  local function aim(weapon)
    return { weapon = weapon, aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1 }
  end

  local function line_up(bus)
    local bot = bus:opponent()
    bus.server:update_ship_pose(bot.accountKey, { x = 0, y = 0.5, z = 25 }, 180)
    bus.server:update_combat_state(bot, { hp = 40, cooldowns = {} })
    bus:step(0)
    return bot
  end

  local function fire_back(bus, bot, operation)
    local msg = assert(combat.build_weapon_intent(
      bot.entryId, bot.voyageId, operation or "fire", aim("cannon"), bot.connectionEpoch
    ))
    assert.is_true(bus.server:submit_weapon_intent(bot, msg).message.accepted)
    assert.are.equal("replay", bus.server:submit_weapon_intent(bot, msg).action)
  end

  local function revive(bus, session)
    bus:step(session.combat.death.reviveAt - bus.now)
    bus:drain()
    bus:drain()
  end

  it("续档选 27 买帆，普通复活降阶停用，重学自动恢复且只扣一次", function()
    local stats = require("common.domain.ship_stats")
    local bus, receipts, service, bridge = start(function(profile)
      profile.growth = { level = 2, xpQuarters = 0, skills = { 10, 19 }, choices = {} }
      profile.equipment = { ammoId = 2, owned = { 1, 2, 6, 14, 20 } }
      profile.wallet.beriBalance = 320
    end)
    join_opponent(bus, service, bridge)
    local function submit(intent)
      local msg = assert(bus.client:send_ship_action(intent))
      bus:step(0)
      bus.remote:FireServer(msg)
      bus:drain()
      return receipts[#receipts]
    end
    local function learn(batch)
      service:credit_reward(bus.server, bus:session(), {
        eventType = "chest", businessId = batch, xpQuarters = 600,
      })
      bus:drain()
      local view = bus.client.syncState.currentSnapshot.combat.growth
      assert.are.same({ 3, 0, 1, 27 }, { view.level, view.experience, view.pendingChoices, view.choices[3] })
      assert.is_true(submit({ action = "choose_skill", skillId = 27, choiceNumber = 3 }).accepted)
    end
    local function check_ship(level, speed)
      local view = bus.client.syncState.currentSnapshot.combat
      assert.are.same({ level, 20, 2, speed }, {
        view.growth.level, view.growth.balance, view.ammoId, stats.resolve(view).speed,
      })
      local saved = bridge.store:read_account_profile({ accountKey = "alpha" }).record
      assert.are.same({ 1, 2, 6, 7, 14, 20 }, saved.equipment.owned)
      assert.are.equal(20, saved.wallet.beriBalance)
      assert.are.equal(speed, stats.resolve(saved).speed)
    end
    local buy = { action = "purchase_equipment", itemId = 7 }
    assert.are.equal("hull_tier_required", submit(buy).reason)
    learn("first")
    assert.is_true(submit(buy).accepted)
    check_ship(3, 13)
    bus.server:update_ship_pose("alpha", { x = 0, y = 0.5, z = 0 }, 0)
    bus.server:update_combat_state(bus:session(), { hp = 40, cooldowns = {} })
    fire_back(bus, line_up(bus))
    bus:step(1.25)
    bus:drain()
    revive(bus, bus:session())
    check_ship(2, 10)
    assert.are.same({ 10, 19 }, bus:record().growth.skills)
    assert.are.equal(27, bus:record().deathHistory[1].removedSkill)
    learn("again")
    check_ship(3, 13)
  end)

  it("争宝七步从双船满血到两次普通复活，实心弹、连杀和双档奖励各记一次", function()
    local draws = { 160, 70 }
    local bus, _, service, bridge = start(nil, {
      pickups = { idPrefix = "contest", random = function(low) return table.remove(draws, 1) or low end },
    })
    local pickups = require("server.rules.pickups")
    pickups.set_roll(bus.server.pickups, "chest", 1)
    pickups.set_roll(bus.server.pickups, "bottle", 1)
    join_opponent(bus, service, bridge)
    local function act(intent)
      local msg = assert(bus.client:send_ship_action(intent))
      bus:step(0)
      bus:drain()
      return msg
    end
    local function approach(ax, az, ah, bx, bz, bh)
      bus.server:update_ship_pose("alpha", { x = ax, y = 0, z = az }, ah)
      bus.server:update_ship_pose("bot_bravo", { x = bx, y = 0, z = bz }, bh)
      bus:step(0)
    end
    local sunkAt
    bus.server.hooks.onShipSunk = function(_, event) sunkAt = event.time end
    act({ action = "choose_skill", choiceNumber = 1, skillId = 10 })
    for _, session in ipairs({ bus:session(), bus:opponent() }) do
      local state = session.combat
      assert.are.same({ 500, 0, { 10 } }, { state.hp, state.growth.balance, state.growth.skills })
    end
    approach(154, 70, 90, 162, 70, 270)
    bus:step(5)
    bus:drain()
    assert.are.same({ 0, 50, 11 }, {
      bus:record().wallet.beriBalance, bus:other_record().wallet.beriBalance, bus:opponent().combat.pickup.row,
    })

    approach(132.395, 133.951, 45, 166.049, 132.395, 315)
    assert(bus.client:send_weapon_intent(aim("cannon")))
    bus:step(0)
    local reload = bus:session().combat.cooldowns.cannon
    bus:step(0.15)
    fire_back(bus, bus:opponent(), "contest")
    bus:step(1.25)
    bus:drain()
    assert.are.same({ 300, 50, 2 }, {
      bus:record().wallet.beriBalance, bus:other_record().wallet.beriBalance, bus:session().combat.pickup.row,
    })
    local purchase = act({ action = "purchase_ammo", ammoId = 2 })
    bus.remote:FireServer(purchase)
    bus:step(0)
    bus:drain()
    act({ action = "select_ammo", ammoId = 2 })
    assert.are.same({ 200, 2, reload }, {
      bus:record().wallet.beriBalance, bus:session().combat.ammoId, bus:session().combat.cooldowns.cannon,
    })
    approach(135, 114, 90, 165.65, 114, 270)
    bus:step(6)
    fire_back(bus, bus:opponent(), "duel")
    bus:step(1.25)
    assert.are.equal(420, bus.client.syncState.currentSnapshot.combat.hp)
    for count = 1, 2 do
      approach(135, 114, 90, 160, 114, 270)
      local bot = bus:opponent()
      assert(bus.client:send_weapon_intent(aim("cannon")))
      assert(bus.client:send_weapon_intent(aim("torpedo")))
      bus:step(0)
      bus:step(6)
      assert.are.equal(160, bus:opponent().combat.hp)
      assert(bus.client:send_weapon_intent(aim("cannon")))
      bus:step(0)
      bus:step(1.25)
      bus:drain()
      local sunk = bus:opponent()
      local death = assert(sunk.combat.death)
      assert.are.equal(sunkAt + 15, death.reviveAt)
      local view = bus.client.syncState.currentSnapshot.combat
      assert.are.equal(200 + 60 * count, view.growth.balance)
      assert.are.equal(count == 1 and 50 or 0, view.growth.experience)
      assert.are.equal(death.id, bus:record().reconciliation.incomingKills[count].deathId)
      if count == 2 then
        assert.are.same({ 2, 6, 19 }, view.growth.choices)
        act({ action = "choose_skill", choiceNumber = 2, skillId = 19 })
      end
      revive(bus, sunk)
      local restored = bus:opponent()
      assert.are_not.equal(bot.voyageId, restored.voyageId)
      assert.are.same({ 500, 50, bus.now + 5, count }, {
        restored.combat.hp, restored.combat.growth.balance, restored.combat.shieldUntil, #bus:other_record().deathHistory,
      })
      bus:step(5)
    end
    local final = bus.client.syncState.currentSnapshot.combat
    assert.are.same({ 2, 520, 600, 320, 120, 2, 105, 2, { 10, 19 } }, {
      final.growth.level, final.hp, final.maxHp, final.growth.balance, final.bountyEarned,
      final.streak, final.bounty, final.ammoId, bus:record().growth.skills,
    })
  end)

  it("开箱在阵亡前，故障重试跨过阵亡或普通复活都按开箱时刻清零经验", function()
    for _, afterRevive in ipairs({ false, true }) do
      local bus, store = duel()
      local flow = require("server.host.pickup_flow").new(bus.server.hooks.progression)
      local original = store.apply_account_mutation
      local hold = true
      function store:apply_account_mutation(params, now)
        if hold and params.opType == "pickup" then return { ok = false, reason = "retry" } end
        return original(self, params, now)
      end
      flow:claim(bus.server, {
        object = { id = "early", item = "chest", batch = 1 },
        session = bus:session(), time = bus.now, reward = { row = 9, xpQuarters = 100 },
      })
      bus:drain()
      assert.are.equal("pending", bus:session().combat.pickup.status)
      bus.server:update_combat_state(bus:session(), { hp = 40, cooldowns = {} })
      fire_back(bus, line_up(bus))
      bus:step(2)
      bus:drain()
      if afterRevive then revive(bus, bus:session()) end
      hold = false
      flow:retry(bus.server, bus.now)
      bus:drain()
      if not afterRevive then
        assert.are.equal(100, bus:record().pendingDeath.growthSnapshot.xpQuarters)
        revive(bus, bus:session())
      end
      assert.are.equal(0, bus:record().growth.xpQuarters)
      assert.are.equal(0, bus.client.syncState.currentSnapshot.combat.growth.experience)
    end
  end)

  it("两次超额齐射各记一次，选 19 后被反杀，普通复活保留实心弹和 320 万贝里", function()
    local bus = duel()
    for count = 1, 2 do
      local bot = line_up(bus)
      local op = assert(bus.client:send_weapon_intent(aim("cannon")))
      bus:step(0)
      bus.remote:FireServer(op)
      bus:step(1.25)
      local defeated = bus:opponent()
      local death = assert(defeated.combat.death)
      local pending = bus.client.syncState.currentSnapshot.combat.killReward
      assert.are.same({ death.id, "pending" }, { pending.deathId, pending.status })
      assert.are.equal(200 + 60 * (count - 1), bus:record().wallet.beriBalance)
      bus:drain()
      local current = bus.client.syncState.currentSnapshot.combat
      assert.are.same({ count, count * 60, "confirmed", 200 + count * 60 },
        { current.streak, current.bountyEarned, current.killReward.status, current.growth.balance })
      local incoming = bus:record().reconciliation.incomingKills
      local outgoing = bus:other_record().reconciliation.outgoingDeaths
      assert.are.same({ count, count, death.id, death.id, "credited", "confirmed" },
        { #incoming, #outgoing, incoming[count].deathId, outgoing[count].deathId,
          incoming[count].status, outgoing[count].status })
      assert.are.equal(bot.voyageId, incoming[count].victimVoyageId)
      assert.are.equal(200, incoming[count].xpQuarters)
      assert.are.equal(60, incoming[count].beri)
      revive(bus, defeated)
      local nextShip = bus:opponent()
      assert.are_not.equal(bot.voyageId, nextShip.voyageId)
      assert.are.equal(bot.entryId, nextShip.entryId)
      assert.are.equal(bus.now + 5, nextShip.combat.shieldUntil)
      assert.are.equal(count, #bus:other_record().deathHistory)
      bus:step(5)
    end

    local ready = bus.client.syncState.currentSnapshot.combat
    assert.are.same({ 2, 0, 520, 600, 105 }, { ready.growth.level, ready.growth.experience,
      ready.hp, ready.maxHp, ready.bounty })
    assert(bus.client:send_ship_action({ action = "choose_skill", skillId = 19, choiceNumber = 2 }))
    bus:step(0)
    bus:drain()
    assert.are.same({ 10, 19 }, bus:record().growth.skills)
    local previous = bus:session()
    bus.server:update_combat_state(previous, { hp = 40, cooldowns = {} })
    local bot = line_up(bus)
    fire_back(bus, bot)
    bus:step(1.25)
    bus:drain()
    local defeated = bus:session()
    local death = defeated.combat.death
    assert.is_true(death.reviveAt > bus.now + 19 and death.reviveAt <= bus.now + 20)
    assert.are.equal(105, bus:record().pendingDeath.frozenBounty)
    local payment = bus:other_record().reconciliation.incomingKills[1]
    assert.are.same({ death.id, 105, 75 }, { payment.deathId, payment.beri, payment.xpQuarters / 4 })
    revive(bus, defeated)
    local nextShip = bus.client.syncState.currentSnapshot
    assert.are.equal(previous.entryId, nextShip.entryId)
    assert.are_not.equal(previous.voyageId, nextShip.voyageId)
    local state = nextShip.combat
    assert.are.same({ 1, 0, { 10 }, 320, 2, 500, 0, 120, 60 },
      { state.growth.level, state.growth.experience, state.growth.skills, state.growth.balance,
        state.ammoId, state.hp, state.streak, state.bountyEarned, state.bounty })
    local stats = require("common.domain.ship_stats").resolve(state)
    assert.are.equal(6, require("common.domain.weapons").cooldown("cannon", stats.level, stats.learned))
    assert.are.equal(1, #bus:record().deathHistory)
    assert.are.equal(death.id, bus:record().deathHistory[1].deathId)
  end)

  it("到账落盘后丢失队列回包，从已核对的账号记录恢复余额、经验和本人提示", function()
    local bus, store = duel()
    local original = store.apply_account_mutation
    local lost = 0
    function store:apply_account_mutation(params, now)
      local result = original(self, params, now)
      if params.opType == "kill_credit" and result.ok and lost == 0 then
        lost = lost + 1
        return { ok = false, status = "unknown", reason = "reply_lost" }
      end
      return result
    end
    line_up(bus)
    assert(bus.client:send_weapon_intent(aim("cannon")))
    bus:step(0)
    bus:step(1.25)
    bus:drain()
    bus:step(3)
    bus:drain()
    assert.are.equal(1, lost)
    local state = bus.client.syncState.currentSnapshot.combat
    assert.are.equal(260, bus:record().wallet.beriBalance)
    assert.are.same({ 260, 50, 60, "confirmed" }, { state.growth.balance, state.growth.experience,
      state.bountyEarned, state.killReward.status })
    assert.are.equal("confirmed", bus:other_record().reconciliation.outgoingDeaths[1].status)
  end)

  it("互杀的两笔到账均晚于普通复活时，只有阵亡后的余弹经验留给新船", function()
    local bus, store = duel()
    local original = store.apply_account_mutation
    local hold = true
    function store:apply_account_mutation(params, now)
      if hold and params.opType == "kill_credit" then
        return { ok = false, reason = "payment_delayed" }
      end
      return original(self, params, now)
    end
    bus.server:update_combat_state(bus:session(), { hp = 40, cooldowns = {} })
    local bot = line_up(bus)
    assert(bus.client:send_weapon_intent(aim("torpedo")))
    bus:step(0)
    bus:step(0.2)
    fire_back(bus, bot)
    bus:step(2.5)
    bus:drain()
    assert.is_true(bus:other_record().pendingDeath.hitOrder < bus:record().pendingDeath.hitOrder)
    revive(bus, bus:session())
    assert.are.equal(1, #bus:record().deathHistory)
    assert.are.equal(1, #bus:other_record().deathHistory)
    assert.are.equal(200, bus:record().wallet.beriBalance)
    hold = false
    bus:step(3)
    bus:drain()
    local player, opponent = bus:record(), bus:other_record()
    assert.are.same({ 0, 260, 50, 60 }, {
      player.growth.xpQuarters / 4, player.wallet.beriBalance,
      opponent.growth.xpQuarters / 4, opponent.wallet.beriBalance,
    })
    local state = bus.client.syncState.currentSnapshot.combat
    assert.are.same({ 0, 260, 60 }, { state.growth.experience, state.growth.balance, state.bountyEarned })
    assert.are.equal("confirmed", opponent.reconciliation.outgoingDeaths[1].status)
  end)

  it("同一物理步先中炮再由余雷反杀，普通复活先惩罚再领阵亡后收益", function()
    local bus = duel()
    local alpha = bus:session()
    bus.server:update_combat_state(alpha, { hp = 40, cooldowns = {} })
    local bot = line_up(bus)
    fire_back(bus, bot)
    bus:step(0.5)
    assert(bus.client:send_weapon_intent(aim("torpedo")))
    bus:step(0)
    bus:step(2)
    bus:drain()
    local first = assert(bus:record().pendingDeath)
    local second = assert(bus:other_record().pendingDeath)
    assert.is_true(first.hitOrder < second.hitOrder)
    assert.are.equal(1, #first.postDeathRewards)
    assert.are.equal(200, bus:record().wallet.beriBalance)
    assert.are.equal(60, bus:other_record().wallet.beriBalance)
    assert.are.equal(200, second.growthSnapshot.xpQuarters)
    assert.are.equal(0, #second.postDeathRewards)
    revive(bus, bus:session())
    local revived = bus.client.syncState.currentSnapshot.combat
    assert.are.same({ 50, 260, 0, 500 }, { revived.growth.experience, revived.growth.balance,
      revived.streak, revived.hp })
  end)
end)

local function sink(bus)
  local session = bus:session()
  local target = bus.server:register_bot({ accountKey = "target" }).session
  bus.server:update_ship_pose("alpha", { x = 0, y = 0.5, z = 0 }, 0)
  bus.server:update_ship_pose("target", { x = 0, y = 0.5, z = 25 }, 180)
  bus.server:update_combat_state(session, { hp = 40, cooldowns = {} })
  bus:step(0)
  local msg = assert(combat.build_weapon_intent(target.entryId, target.voyageId, "sink", {
    weapon = "cannon", aimMode = "tap", direction = { x = 0, z = -1 }, rangeFraction = 1,
  }))
  assert.is_true(bus.server:submit_weapon_intent(target, msg).message.accepted)
  bus:step(1.25)
  bus:drain()
  local death = assert(bus:session().combat.death)
  assert.are.equal(death.id, bus:record().pendingDeath.deathId)
  return session, death
end

describe("阵亡后的同一入场", function()
  it("续租限流后立即离场，按原阵亡编号暂停并释放", function()
    local bus, _, _, bridge, _, storage = start(nil, { deferredRecovery = true, leaseTtlSeconds = 30 })
    bus:drain()
    local session, death = sink(bus)
    throttle_renewal(bus, bridge, storage)
    bus.players.PlayerRemoving:emit(bus.player)
    bus:drain()
    local saved = bridge.store:read_account_profile(session).record
    assert.are.equal(death.id, saved.pendingDeath.deathId)
    assert.is_true(saved.pendingDeath.pauseReasons.offline)
    assert.is_nil(saved.lease.ownerId)
    assert.are.equal(0, #bridge.store:list_pending_save_tasks())
    assert.are.equal(0, #bridge.store:list_unresolved_saves())
  end)

  it("阵亡直购爆破撞角，降回二级停用且五弹可切，重学撞击免费恢复", function()
    local shop = require("client.rules.ammo_shop")
    local stats = require("common.domain.ship_stats")
    local bus, receipts, service = start(function(profile)
      profile.growth = { level = 3, xpQuarters = 0, skills = { 10, 19, 1 }, choices = {} }
      profile.equipment = { owned = { 1, 2, 3, 4, 5, 6, 14, 20 }, ammoId = 4 }
      profile.wallet.beriBalance = 13310
    end)
    service.ledger.rng = function(first) return first end
    local state = shop.new()
    local function refresh()
      shop.apply_snapshot(state, bus.client.syncState.currentSnapshot, bus.now)
      return shop.project(state).items[28]
    end
    local function submit(intent)
      assert(bus.client:send_ship_action(intent))
      bus:step(0)
      bus:drain()
      assert.is_true(receipts[#receipts].accepted)
    end
    local _, death = sink(bus)
    submit({ action = "shop", open = true })
    assert.are.equal(13300, refresh().price)
    submit(shop.request_purchase(state, 28, bus.now).intent)
    assert.are.equal("active", refresh().status)
    assert.are.equal(0, bus.client.syncState.currentSnapshot.combat.hp)
    submit({ action = "shop", open = false })
    bus:step(death.reviveAt - bus.now)
    bus:drain()
    bus:drain()
    local item = refresh()
    assert.is_true(item.owned)
    assert.is_false(item.canBuy)
    assert.are.equal("disabled", item.status)
    assert.matches("撞击", item.detail, 1, true)
    assert.is_nil(stats.resolve(bus:session().combat).ram)
    local view = bus.client.syncState.currentSnapshot.combat
    assert.are.same({ 2, 4, 10 }, { view.growth.level, view.ammoId, view.growth.balance })
    for id = 1, 5 do
      submit(shop.request_select(state, id, bus.now).intent)
      refresh()
      assert.are.equal(id, bus.client.syncState.currentSnapshot.combat.ammoId)
      assert.are.equal(id, bus:record().equipment.ammoId)
    end
    service:credit_reward(bus.server, bus:session(), {
      eventType = "chest", businessId = "relearn", xpQuarters = 600,
    })
    bus:drain()
    submit({ action = "choose_skill", choiceNumber = 3, skillId = 1 })
    assert.are.equal("active", refresh().status)
    assert.are.same({ damage = 560, selfDamage = 70, cooldown = 2 }, stats.resolve(bus:session().combat).ram)
    assert.are.equal(10, bus:record().wallet.beriBalance)
  end)

  it("购物停在最后一秒，买弹并重发后满血出港，建船失败重试只启动一次护盾", function()
    local bus = start(function(profile)
      profile.growth = { level = 1, xpQuarters = 300, skills = { 10 }, choices = {} }
      profile.wallet.beriBalance = 150
    end)
    local previous, death = sink(bus)
    assert.is_truthy(bus.client:send_ship_action({ action = "shop", open = true }))
    bus:step(0)
    bus:drain()
    local request = assert(bus.client:send_ship_action({ action = "purchase_ammo", ammoId = 2 }))
    bus:step(0)
    bus:drain()
    bus.remote:FireServer(request)
    bus:step(20)
    bus:drain()
    assert.is_true(bus:session().combat.death.paused)
    assert.is_nil(bus:record().deathHistory[1])
    assert.are.equal(50, bus:record().wallet.beriBalance)
    assert.is_truthy(bus.client:send_ship_action({ action = "shop", open = false }))
    bus:step(0)
    bus:drain()
    assert.is_near(bus.now + 1, bus:session().combat.death.reviveAt, 1e-6)
    local attempts = 0
    bus.server.hooks.onSessionSpawned = function(_, applicant)
      if applicant.accountKey ~= previous.accountKey then return true end
      attempts = attempts + 1
      return attempts > 1
    end
    bus:step(1)
    bus:drain()
    assert.are.equal(1, attempts)
    assert.is_false(bus:record().revivalSpawn.spawnedConfirmed)
    assert.are.equal(1, registry.get_occupied_capacity(bus.server.registry))
    assert.are.equal("spawned", bus.server:register_bot({ accountKey = "left" }).action)
    assert.are.equal("spawned", bus.server:register_bot({ accountKey = "right" }).action)
    bus:step(8)
    bus:drain()
    assert.are.equal(1, attempts)
    assert.is_nil(bus:record().revivalSpawn.shieldUntilSeconds)
    assert.is_false(bus.client.syncState.currentSnapshot.controllable)
    bus.server:remove_bot("left")
    bus:step(1)
    bus:drain()
    local new = bus:session()
    assert.are.equal(previous.entryId, new.entryId)
    assert.are_not.equal(previous.voyageId, new.voyageId)
    assert.are.same({ 500, 0, 0, 50 }, { new.combat.hp, new.combat.streak, new.combat.growth.experience,
      new.combat.growth.balance })
    assert.are.same({ 1, 2 }, new.combat.ownedAmmo)
    assert.are.equal(new.voyageId, bus.client.syncState.currentSnapshot.voyageId)
    assert.are.equal(bus.now + 5, new.combat.shieldUntil)
    assert.are.equal(bus.now + 5, bus:record().revivalSpawn.shieldUntilSeconds)
    assert.are.equal(death.id, bus:record().deathHistory[1].deathId)
    assert.is_nil(bus.server.areaState.objects[previous.voyageId])
    bus.remote:FireServer(request)
    bus:step(2)
    assert.are.equal(1, #bus:record().deathHistory)
    assert.are.equal(2, attempts)
  end)

  it("阵亡购物和失联可以重叠，恢复连接后关店才走最后一秒", function()
    local bus = start(function(profile)
      profile.growth = { level = 1, xpQuarters = 0, skills = { 10 }, choices = {} }
    end)
    local previous = sink(bus)
    assert(bus.client:send_ship_action({ action = "shop", open = true }))
    bus:step(0)
    bus:drain()
    bus.player.LoseClient:emit()
    bus:drain()
    assert.are.same({ shop = true, offline = true }, bus:record().pendingDeath.pauseReasons)
    bus:step(16)
    bus.player.OnRelay:emit()
    bus:drain()
    assert.are.same({ shop = true }, bus:record().pendingDeath.pauseReasons)
    bus:step(2)
    bus:drain()
    assert.are.equal(previous.voyageId, bus:session().voyageId)
    assert(bus.client:send_ship_action({ action = "shop", open = false }))
    bus:step(0)
    bus:drain()
    bus:step(1)
    bus:drain()
    assert.are_not.equal(previous.voyageId, bus:session().voyageId)
    assert.are.equal(1, #bus:record().deathHistory)
  end)

  it("崩溃后读回已确认的复活船，沿用原航次和首次出船的护盾期限", function()
    local bus = start(function(profile)
      profile.revivalSpawn = {
        deathId = "lost", voyageId = "lost:next", settlementMode = "normal",
        committedAtSeconds = 1, spawnedConfirmed = true, firstSpawnAtSeconds = 100, shieldUntilSeconds = 105,
      }
    end)
    assert.are.equal("lost:next", bus:session().voyageId)
    assert.are.equal(105, bus:session().combat.shieldUntil)
  end)

  it("读回已结算待建船的主档只补建一次，后发请求沿用实际出船的护盾截止", function()
    local bus = start(function(profile)
      profile.growth = { level = 1, xpQuarters = 0, skills = { 10 }, choices = {} }
      profile.revivalSpawn = {
        deathId = "closed:death", voyageId = "closed:next", previousVoyageId = "closed:previous",
        settlementMode = "normal", committedAtSeconds = 1, spawnedConfirmed = false, shieldDurationSeconds = 5,
      }
    end)
    assert.is_nil(bus:session().voyageId)
    assert.is_true(bus.client.syncState.currentSnapshot.combat.death.settling)
    bus:step(10)
    local shield = bus.now + 5
    bus:drain()
    assert.are.equal("closed:next", bus:session().voyageId)
    assert.are.equal(shield, bus:record().revivalSpawn.shieldUntilSeconds)
    bus:step(2)
    bus.client:retry_sync()
    assert.are.equal("closed:next", bus.client.syncState.currentSnapshot.voyageId)
    assert.are.equal(shield, bus.client.syncState.currentSnapshot.combat.shieldUntil)
    assert.are.equal(1, registry.get_occupied_capacity(bus.server.registry))
  end)

  it("到期同刻按主动请求顺序消费，旧阵亡编号不能作用到新船", function()
    for _, route in ipairs({ "revive_now", "revive_safe" }) do
      local bus = start(function(profile)
        profile.growth = { level = 2, xpQuarters = 100, skills = { 10, 19 }, choices = {} }
        profile.reviveCounts = { revive_now = 1, revive_safe = 1 }
      end)
      local previous, death = sink(bus)
      local other = route == "revive_now" and "revive_safe" or "revive_now"
      local req = assert(bus.client:send_ship_action({ action = "revive", route = route }))
      assert.is_truthy(bus.client:send_ship_action({ action = "revive", route = other }))
      bus:step(death.reviveAt - bus.now)
      bus:drain()
      bus:drain()
      local record, current = bus:record(), bus:session()
      assert.are_not.equal(previous.voyageId, current.voyageId)
      assert.are.equal(route, record.deathHistory[1].settlementMode)
      assert.are.equal(0, record.reviveCounts[route])
      assert.are.equal(1, record.reviveCounts[other])
      assert.are.equal(route == "revive_now" and 1 or 2, current.combat.growth.level)
      assert.are.equal(route == "revive_now" and 0 or 25, current.combat.growth.experience)
      req.voyageId, req.route = current.voyageId, other
      bus.remote:FireServer(req)
      bus:step(1)
      bus:drain()
      assert.are.equal(1, #bus:record().deathHistory)
      assert.are.equal(1, bus:record().reviveCounts[other])
    end
  end)
end)

describe("宿主恢复、重连与离线暂停", function()
  it("同一次阵亡多次断线的暂停写独立核对，丢回包后只回读已提交的暂停", function()
    local bus, _, _, _, _, storage = start()
    sink(bus)
    for _ = 1, 2 do
      local before = #storage.calls
      storage:queue_update_fault("alpha", { kind = "unknown_after_commit" })
      bus.player.LoseClient:emit()
      bus:drain()
      assert.is_true(bus:record().pendingDeath.pauseReasons.offline)
      assert.equal(before + 2, #storage.calls)
      assert.equal("get", storage.calls[#storage.calls].op)
      assert.is_false(storage.calls[#storage.calls].useCache)
      bus.player.OnRelay:emit()
      bus:drain()
      assert.is_nil(bus:record().pendingDeath.pauseReasons.offline)
    end
  end)

  it("解除暂停已提交却丢回包，立即离场后跨局冷读仍保持离线暂停", function()
    local bus, _, service, bridge, _, storage = start(nil, { deferredRecovery = true })
    local entry = bus:session()
    local params = { accountKey = "alpha", entryId = entry.entryId, ownerId = "seed" }
    assert.is_true(bridge.store:acquire_entry(params, bus.now).ok)
    assert.is_true(service.ledger:record_pending_death({
      accountKey = "alpha", entryId = entry.entryId, deathId = "saved-death",
      voyageId = "old-voyage", frozenBounty = 10, reviveAtSeconds = bus.now + 5,
    }, bus.now).ok)
    assert.is_true(service.ledger:set_revival_pause({
      accountKey = "alpha", entryId = entry.entryId, deathId = "saved-death", offline = true, shopOpen = true,
    }, bus.now).ok)
    assert.is_true(bridge.store:release_entry(params, bus.now).ok)
    local handle = bridge.store.storage
    local update = handle.update
    handle.update = function(...)
      local record, info = update(...)
      handle.update = update
      storage:queue_update_fault("alpha", { kind = "unknown_after_commit" })
      storage:queue_get_fault("alpha", { message = "resume_readback_failed" })
      return record, info
    end
    bus:drain()
    assert.is_true(bus:record().pendingDeath.pauseReasons.offline)
    local resumed = bridge.store:read_account_profile(entry).record
    assert.is_nil(resumed.pendingDeath.pausedAtSeconds)
    bus.players.PlayerRemoving:emit(bus.player)
    bus:drain()
    assert.equal(0, #bridge.store:list_pending_save_tasks())
    assert.equal(0, #bridge.store:list_unresolved_saves())
    local _, _, _, nextBridge = start(nil, {
      deferredRecovery = true, storage = storage:open_handle("progression", "test", "next"),
    })
    local saved = nextBridge.store:read_account_profile(entry).record
    assert.is_nil(saved.lease.ownerId)
    assert.same({ offline = true }, saved.pendingDeath.pauseReasons)
    assert.equal(bus.now, saved.pendingDeath.pausedAtSeconds)
    assert.equal(5, saved.pendingDeath.remainingSeconds)
  end)

  it("恢复任务返回前掉线保持恢复态，真实重连后再完成并只出一次船", function()
    local bus, _, service, bridge = start(nil, { deferredRecovery = true })
    local entry = bus:session()
    local acquired = bridge.store:acquire_entry({
      accountKey = "alpha", entryId = entry.entryId, actorKind = constants.ACTOR_KINDS.PLAYER,
      ownerId = "seed", testAccountAlias = "alpha",
    }, bus.now)
    assert.is_true(acquired.ok)
    local frozen = service.ledger:record_pending_death({
      accountKey = "alpha", entryId = entry.entryId, deathId = "persisted-death",
      voyageId = "persisted-voyage", frozenBounty = 10, reviveAtSeconds = bus.now + 5,
    }, bus.now)
    assert.is_true(frozen.ok)
    local paused = service.ledger:set_revival_pause({
      accountKey = "alpha", entryId = entry.entryId, deathId = "persisted-death",
      offline = true, shopOpen = true, purchaseOpen = true,
    }, bus.now)
    assert.is_true(paused.ok)
    assert.are.same({ offline = true, shop = true, purchase = true }, paused.pauseReasons)
    assert.is_true(bridge.store:release_entry({
      accountKey = "alpha", entryId = entry.entryId,
    }, bus.now).ok)

    bus.player.LoseClient:emit()
    assert.are.equal(constants.SESSION_STATE.DISCONNECTED, bus:session().state)
    bus:drain()
    assert.are.equal(constants.SESSION_STATE.DISCONNECTED, bus:session().state)
    assert.are.equal(constants.RECOVERY_STATUS.RECOVERING, bus:session().recoveryStatus)
    assert.is_nil(bus:session().voyageId)
    assert.are.equal(0, registry.get_occupied_capacity(bus.server.registry))

    bus:step(16)
    bus:drain()
    assert.are.equal(constants.SESSION_STATE.DISCONNECTED, bus:session().state)
    assert.is_nil(bus:session().voyageId)
    assert.are.equal(0, registry.get_occupied_capacity(bus.server.registry))

    bus.player.OnRelay:emit()
    bus:drain()
    assert.are.equal(constants.SESSION_STATE.ACTIVE, bus:session().state)
    assert.are.equal(constants.RECOVERY_STATUS.READY, bus:session().recoveryStatus)
    assert.is_nil(bus:session().voyageId)
    assert.is_false(bus:session().combat.death.paused)
    assert.are.same({}, bus:record().pendingDeath.pauseReasons)

    bus:step(1)
    bus:drain()
    bus:drain()
    local revived = bus:session()
    assert.are.equal(constants.SESSION_STATE.ACTIVE, revived.state)
    assert.is_not_nil(revived.voyageId)
    assert.are_not.equal("persisted-voyage", revived.voyageId)
    assert.are.equal(1, registry.get_occupied_capacity(bus.server.registry))
    assert.are.equal(1, #bus:record().deathHistory)
    assert.is_true(bus:record().revivalSpawn.spawnedConfirmed)
    assert.are.equal(bus.now + 5, revived.combat.shieldUntil)
    bus:step(2)
    bus:drain()
    assert.are.equal(1, #bus:record().deathHistory)
    assert.are.equal(1, registry.get_occupied_capacity(bus.server.registry))
  end)

  it("读档失败后掉线，再请同步会重新发起恢复并出船", function()
    local bus, _, _, _, _, backendFixture = start(nil, { deferredRecovery = true })
    backendFixture:queue_get_fault("alpha", { message = "service_unavailable" })
    bus:drain()
    assert.are.equal(constants.RECOVERY_STATUS.FAILED, bus:session().recoveryStatus)
    assert.are.equal(constants.RECOVERY_STATUS.FAILED, bus.client.syncState.recoveryStatus)
    assert.is_nil(bus:session().voyageId)

    bus.player.LoseClient:emit()
    assert.are.equal(constants.SESSION_STATE.DISCONNECTED, bus:session().state)
    bus.client:retry_sync()
    bus:drain()
    local recovered = bus:session()
    assert.are.equal(constants.SESSION_STATE.ACTIVE, recovered.state)
    assert.are.equal(constants.RECOVERY_STATUS.READY, recovered.recoveryStatus)
    assert.is_not_nil(recovered.voyageId)
    assert.are.equal(1, registry.get_occupied_capacity(bus.server.registry))
    assert.are.equal(constants.RECOVERY_STATUS.READY, bus.client.syncState.recoveryStatus)
  end)

  it("离线暂停写失败按重试完成保存，重连后不提前结算且只扣一次", function()
    local bus, _, _, _, _, backendFixture = start(function(profile)
      profile.growth = { level = 1, xpQuarters = 0, skills = { 10 }, choices = {} }
    end)
    local previous = sink(bus)
    backendFixture:queue_update_fault("alpha", {
      kind = "before_transform_error",
      message = "service_unavailable",
    })
    bus.player.LoseClient:emit()
    bus:drain()
    assert.is_not_true(bus:record().pendingDeath.pauseReasons.offline)

    bus:step(35)
    bus:drain()
    assert.is_true(bus:record().pendingDeath.pauseReasons.offline)

    bus.player.OnRelay:emit()
    bus:drain()
    bus:drain()
    assert.are.equal(previous.voyageId, bus:session().voyageId)
    assert.is_truthy(bus:record().pendingDeath)
    assert.is_nil(bus:record().deathHistory[1])
    assert.is_not_true(bus:record().pendingDeath.pauseReasons.offline)

    bus:step(1)
    bus:drain()
    bus:drain()
    assert.are_not.equal(previous.voyageId, bus:session().voyageId)
    assert.are.equal(1, #bus:record().deathHistory)
    assert.are.equal(2, registry.get_occupied_capacity(bus.server.registry))
    assert.is_true(bus:record().revivalSpawn.spawnedConfirmed)
  end)

  it("复活离线暂停写遇 311 等共享冷却结束才重试", function()
    local bus, _, _, _, _, storage = start(function(profile)
      profile.growth = { level = 1, xpQuarters = 0, skills = { 10 }, choices = {} }
    end)
    sink(bus)
    storage:queue_update_fault("alpha", { kind = "before_transform_error", message = "311" })
    bus.player.LoseClient:emit()
    bus:drain()
    local calls = #storage.calls
    bus:step(0.99)
    bus:drain()
    assert.are.equal(calls, #storage.calls)
    bus:step(2.01)
    bus:drain()
    assert.are.equal(calls + 1, #storage.calls)
    assert.is_true(bus:record().pendingDeath.pauseReasons.offline)
  end)

  it("离线暂停写失败按账号与阵亡编号确定性错峰重试，不固定对齐整秒", function()
    local bus, _, _, _, _, backendFixture = start(function(profile)
      profile.growth = { level = 1, xpQuarters = 0, skills = { 10 }, choices = {} }
    end)
    sink(bus)
    backendFixture:queue_update_fault("alpha", {
      kind = "before_transform_error",
      message = "service_unavailable",
    })
    bus.player.LoseClient:emit()
    bus:drain()
    local calls = #backendFixture.calls
    assert.is_nil(bus:record().pendingDeath.pauseReasons.offline)
    bus:step(0.49)
    bus:drain()
    assert.are.equal(calls, #backendFixture.calls)
    bus:step(0.51)
    bus:drain()
    assert.are.equal(calls + 1, #backendFixture.calls)
    assert.is_true(bus:record().pendingDeath.pauseReasons.offline)
  end)
end)
