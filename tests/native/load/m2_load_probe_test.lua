local fixture = require("tests.support.bot_runner_fixture")
local catalog = require("common.core.catalog")
local constants = require("common.core.constants")
local datastore_governor = require("server.rules.datastore_governor")
local ledger = require("server.rules.entitlement_ledger")
local controls = require("server.rules.ship_control")
local profile_schema = require("server.rules.profile_schema")
local registry = require("server.rules.session_registry")
local signal = require("tests.support.ordered_signal")

describe("样板负载 PC 探针", function()
  it("阵亡离场暂停写遭 311 后只计一次实际再派发，释放后冷读保持暂停", function()
    local backend = require("tests.support.datastore_fixture").new()
    local scope = "m1_contest_loadleave"
    local bus = fixture.start_bus({ scope = scope })
    local bridge = bus.modules.datastore_bridge.new({
      testScope = scope, storage = backend:open_handle("leave", scope, "world"),
    })
    bridge.taskService.Wait = function(_, seconds) bus.now = bus.now + seconds end
    dofile("tools/e2e/m2_load_stage.lua")(bus.gameObject, bridge, false, true)
    local service = require("server.host.progression").new(bridge)
    local session = {
      accountKey = "alpha", ownerId = "owner", entryId = "entry", combat = { death = { id = "sunk" } },
    }
    assert.is_true(bridge.store:acquire_entry(session, bus.now).ok)
    local frozen = service.ledger:record_pending_death({
      accountKey = "alpha", entryId = "entry", deathId = "sunk",
      voyageId = "voyage", frozenBounty = 10, reviveAtSeconds = bus.now + 5,
    }, bus.now)
    assert.is_true(frozen.ok)
    service.revival:recover(bus.runtime, session, frozen.profile)
    backend:queue_update_fault("alpha", { kind = "before_transform_error", code = 311, retryAfterSeconds = 2 })
    local saved
    bridge:schedule_leave_save({
      accountKey = "alpha", entryId = "entry", beforeRelease = service.revival:prepare_leave(session),
    }, function(result) saved = result end)
    bus:flush_tasks()
    assert.is_true(saved.ok)
    local stage = bridge.readLoadStats().byStage.leaveSave
    assert.equal(2, stage.updateReads)
    assert.equal(1, stage.throttle311)
    assert.equal(1, stage.retries)
    local cold = bridge.store:read_account_profile(session).record
    assert.is_nil(cold.lease.ownerId)
    assert.is_true(cold.pendingDeath.pauseReasons.offline)
  end)

  it("分段帧率与长帧按客户端真实经过时间重置，全程指标继续累计", function()
    local heartbeat = signal()
    local at = 0
    local run = { Heartbeat = heartbeat, IsStudio = function() return true end, IsClient = function() return true end }
    local world = { GetServerTime = function() return at end }
    local services = { RunService = run, World = world, ProfileService = {} }
    local main = { runtime = { banner = { runId = "client" } } }
    local env = setmetatable({
      game = { GetService = function(_, name) return services[name] end },
      require = function() return main end,
    }, { __index = _G })
    assert(loadfile("tools/e2e/m1_metrics_probe.lua", "t", env))()
    local probe = main.metricsProbe
    at = 0.1
    heartbeat:emit(0.1)
    assert.matches("over_50ms_count=1%.", probe.split())
    at = 0.12
    heartbeat:emit(0.02)
    local second = probe.split()
    assert.matches("duration_s=0%.020000", second)
    assert.matches("avg_fps=50%.", second)
    assert.matches("over_50ms_count=0%.", second)
    assert.matches("sample_count=2%.", probe.stop())
  end)

  it("持久档释放拒写后保留错误码，按同一入场重试并确认租约回收", function()
    local scope = "m1_contest_loadretry"
    local bus = fixture.start_bus({ scope = scope })
    local storage = bus.profileBridge.store.storage
    local reject = false
    local bridge = bus.modules.datastore_bridge.new({
      testScope = scope,
      storage = {
        get = storage.get,
        update = function(key, transform)
          if reject then error("412 DataStoreServiceNotReady", 0) end
          return storage.update(key, transform)
        end,
      },
    })
    local prepare = dofile("tools/e2e/m2_load_stage.lua")
    prepare(bus.gameObject, bridge, true, true)
    local player = bus:register_player()
    local request = {
      accountKey = player.accountKey, actorKind = player.actorKind, entryId = player.entryId, ownerId = "owner",
    }
    local acquired = bridge.store:acquire_entry(request, bus.now)
    assert.is_true(acquired.ok)
    assert.is_false(acquired.isLocalSnapshotFallback)
    reject = true
    assert.is_false(bridge.store:release_entry(request, bus.now).ok)
    reject = false
    assert.is_true(bridge.store:release_entry(request, bus.now).ok)
    assert.is_nil(bridge.store:get_active_lease(player.accountKey))
    local stats = bridge.loadStats
    assert.equal(3, stats.writes)
    assert.equal(2, stats.returned)
    assert.equal(1, stats.writeErrors)
    assert.equal("412_DataStoreServiceNotReady", stats.lastError)
    assert.equal(2, stats.releaseAttempts)
    assert.equal(1, stats.releaseRetries)
    assert.equal(1, stats.releaseFailures)
    assert.equal(0, stats.writing)
    request.expectedEpoch = acquired.epoch
    local expired = bridge.store:release_entry(request, bus.now, { deadlineSeconds = bus.now })
    assert.equal("deadline", expired.admissionReason)
    local admission = bridge.readLoadStats().admission
    assert.equal(1, admission.deniedDeadline)
    assert.equal(0, admission.deniedConcurrency)
  end)

  it("持久档分阶段统计显式读、更新内读、回读、重试与 311，并给出固定窗和滚动 60 秒峰值", function()
    local datastore = require("tests.support.datastore_fixture")
    local scope = "m1_contest_loadmetrics"
    local bus = fixture.start_bus({ scope = scope })
    local backendFixture = datastore.new()
    local bridge = bus.modules.datastore_bridge.new({
      testScope = scope,
      storage = backendFixture:open_handle("m2_load_stage_metrics", scope, "world"),
    })
    local prepare = dofile("tools/e2e/m2_load_stage.lua")
    prepare(bus.gameObject, bridge, false, true)
    local store = bridge.store
    local stats = bridge.loadStats
    local stages = bridge.loadStageMetrics.byStage
    local actorKind = constants.ACTOR_KINDS.PLAYER
    local function request(accountKey, entryId)
      return { accountKey = accountKey, actorKind = actorKind, entryId = entryId, ownerId = "owner-" .. accountKey }
    end
    local function mutate(key, entryId, opType, opId, mutator)
      return store:apply_account_mutation({
        accountKey = key,
        entryId = entryId,
        opType = opType,
        opId = opId,
        mutator = mutator or function(draft)
          draft.testProgress = draft.testProgress + 1
          return true, { applied = true }
        end,
      }, bus.now)
    end

    bus.now = 55
    local alphaRequest, betaRequest = request("metric_a", "entry-a"), request("metric_b", "entry-b")
    assert.is_true(store:acquire_entry(alphaRequest, bus.now).ok)
    assert.is_true(store:acquire_entry(betaRequest, bus.now).ok)
    bus.now = 56
    assert.is_true(mutate("metric_a", "entry-a", "choose_skill").ok)
    bus.now = 57
    assert.is_true(mutate("metric_a", "entry-a", "auto_aim_permanent_unlock").ok)
    bus.now = 58
    assert.is_true(store:record_test_progress({
      accountKey = "metric_a", entryId = "entry-a", opId = "progress-1", delta = 1,
    }, bus.now).ok)
    assert.is_true(mutate("metric_a", "entry-a", "island_route_complete", "route-1").ok)

    bus.now = 59
    local acquiredAlpha = store:get_active_lease("metric_a")
    local storageKey = acquiredAlpha.storageKey
    backendFixture:queue_update_fault(storageKey, {
      kind = "before_transform_error", message = "DataStore.GetAsync 311 NormalReadSpaceThrottle",
    })
    local throttled = mutate("metric_a", "entry-a", "kill_credit", "kill-1")
    assert.is_false(throttled.ok)
    assert.is_true(throttled.throttled)
    assert.equal(0, stages.settlement.readbacks)
    bus.now = 65
    assert.is_true(mutate("metric_a", "entry-a", "kill_credit", "kill-1").ok)

    bus.now = 66
    backendFixture:queue_update_fault(storageKey, { kind = "unknown_not_committed" })
    local reconciled = mutate("metric_a", "entry-a", "kill_credit", "kill-2")
    assert.is_true(reconciled.ok)
    assert.is_true(reconciled.retriedAfterReconcile)
    bus.now = 67
    assert.is_true(mutate("metric_a", "entry-a", "revive_settle").ok)
    bus.now = 68
    local saveTask = store:register_leave_save_task({
      accountKey = "metric_a", entryId = "entry-a", actorKind = actorKind,
      opId = "final-save", finalMutator = function() return true, { saved = true } end,
    }, bus.now)
    assert.is_true(store:run_leave_save_task(saveTask.taskKey, bus.now).ok)
    bus.now = 69
    assert.is_true(store:release_entry(betaRequest, bus.now).ok)

    assert.equal(13, stats.writes)
    assert.equal(11, stats.returned)
    assert.equal(2, stats.created)
    assert.equal(0, stats.empty)
    assert.equal(2, stats.writeErrors)
    assert.equal("datastore_timeout_unknown", stats.lastError)
    assert.equal(2, stats.releaseAttempts)
    assert.equal(0, stages.release.retries)
    assert.equal(0, stats.releaseFailures)
    assert.equal(0, stats.writing)

    assert.equal(2, stats.explicitReads)
    assert.equal(13, stats.updateReads)
    assert.equal(1, stats.readbacks)
    assert.equal(16, stats.readBudget)
    assert.equal(1, stats.throttle311)
    assert.equal(2, stats.retries)
    assert.equal(9, stats.fixed60sPeakReads)
    assert.equal(16, stats.rolling60sPeakReads)

    assert.equal(2, stages.forming.explicitReads)
    assert.equal(2, stages.forming.updateReads)
    assert.equal(4, stages.forming.totalReads)
    assert.equal(1, stages.firstChoice.updateReads)
    assert.equal(1, stages.autoAim.updateReads)
    assert.equal(2, stages.departure.updateReads)
    assert.equal(4, stages.settlement.updateReads)
    assert.equal(1, stages.settlement.readbacks)
    assert.equal(2, stages.settlement.retries)
    assert.equal(1, stages.settlement.throttle311)
    assert.equal(5, stages.settlement.totalReads)
    assert.equal(1, stages.revival.updateReads)
    assert.equal(1, stages.leaveSave.updateReads)
    assert.equal(1, stages.release.updateReads)

    assert.equal(16, bridge.loadStageMetrics.rolling60sPeakReads)
    assert.equal(9, bridge.loadStageMetrics.fixed60sPeakReads)
    assert.equal(5, bridge.loadStageMetrics.byStage.settlement.totalReads)
    assert.is_true(store:read_account_profile({ accountKey = "metric_a", stage = "departure" }).ok)
    assert.is_true(store:read_account_profile({ accountKey = "metric_a" }).ok)
    assert.equal(1, stages.departure.explicitReads)
    assert.equal(1, stages.other.explicitReads)
    assert.equal(0, stages.settlement.explicitReads)
  end)

  it("交错的账号请求和异常退出不串阶段，派发后失败的释放与匿名写各按实际重试计数", function()
    local datastore = require("tests.support.datastore_fixture").new()
    local scope = "m1_contest_loadcoroutines"
    local bus = fixture.start_bus({ scope = scope })
    local handle = datastore:open_handle("load_context", scope, "world")
    local get = handle.get
    local pause = false
    function handle.get(key, options)
      if pause then coroutine.yield(key) end
      return get(key, options)
    end
    local bridge = bus.modules.datastore_bridge.new({ testScope = scope, storage = handle })
    dofile("tools/e2e/m2_load_stage.lua")(bus.gameObject, bridge, false, true)
    local store = bridge.store
    local alpha = { accountKey = "alpha", entryId = "a", ownerId = "owner-a" }
    local beta = { accountKey = "beta", entryId = "b", ownerId = "owner-b" }
    assert.is_true(store:acquire_entry(beta, bus.now).ok)
    pause = true
    local recovering = coroutine.create(function() assert.is_true(store:acquire_entry(alpha, bus.now).ok) end)
    local reading = coroutine.create(function()
      assert.is_true(store:read_account_profile({
        accountKey = "beta", stage = "settlement", requestId = "receipt",
      }).ok)
    end)
    assert.are.same({ true, "alpha" }, { coroutine.resume(recovering) })
    assert.are.same({ true, "beta" }, { coroutine.resume(reading) })
    assert.is_false(pcall(store.apply_account_mutation, store, { accountKey = "beta" }, bus.now))
    assert.is_true(coroutine.resume(recovering))
    assert.is_true(coroutine.resume(reading))
    pause = false
    local function unnamed()
      return store:apply_account_mutation({
        accountKey = "alpha", entryId = "a", opType = "island_route_complete",
        mutator = function() return true end,
      }, bus.now)
    end
    datastore:queue_update_fault("alpha", { kind = "before_transform_error" })
    assert.is_false(unnamed().ok)
    assert.is_true(unnamed().ok)
    local task = store:register_leave_save_task(beta, bus.now)
    datastore:queue_update_fault("beta", {
      kind = "before_transform_error", message = "412 DataStoreServiceNotReady",
    })
    local retries = 0
    assert.is_true(store:run_leave_save_task(task.taskKey, bus.now, nil, function()
      retries = retries + 1
      return bus.now
    end).ok)
    assert.are.equal(1, retries)
    local stages = bridge.loadStageMetrics.byStage
    assert.are.equal(2, stages.forming.updateReads)
    assert.are.equal(0, stages.settlement.updateReads)
    assert.are.equal(1, stages.settlement.explicitReads)
    assert.are.equal(2, stages.departure.updateReads)
    assert.are.equal(0, stages.departure.retries)
    assert.are.equal(2, stages.release.updateReads)
    assert.are.equal(1, stages.release.retries)
    assert.are.equal(1, bridge.loadStats.releaseRetries)
    assert.is_nil(bridge.loadStats.settlementTotalReads)
    local metrics = bridge.readLoadStats()
    assert.are.equal(100, metrics.budget.limit)
    assert.are.equal(60, metrics.budget.windowSeconds)
    assert.are.equal(9, metrics.rolling60sPeakReads)
  end)

  it("稳态读跨窗后回退一毫秒，按派发时间重排后仍能发现 101 次滚动峰值", function()
    local bus = fixture.start_bus({ scope = "m1_contest_loadrollback" })
    local bridge = bus.profileBridge
    dofile("tools/e2e/m2_load_stage.lua")(bus.gameObject, bridge, false, false)
    bridge.setLoadReadPhase("steady")
    for _, event in ipairs({ { 1, 50 }, { 60.99, 50 }, { 61, 1 }, { 60.999, 1 } }) do
      bus.now = event[1]
      for _ = 1, event[2] do
        assert.is_true(bridge.store:read_account_profile({ accountKey = "alpha", stage = "settlement" }).ok)
      end
    end
    local stats = bridge.readLoadStats()
    assert.equal(102, stats.periods.steady.totalReads)
    assert.equal(52, stats.periods.steady.fixed60sPeakReads)
    assert.equal(101, stats.periods.steady.rolling60sPeakReads)
    assert.is_false(stats.periods.steady.withinLimit)
    assert.equal(101, stats.byStage.settlement.rolling60sPeakReads)
    assert.equal(101, stats.rolling60sPeakReads)
  end)

  it("冷启动读峰值超额独立留档，稳态滚动窗单独判定 100 次边界", function()
    local bus = fixture.start_bus({ scope = "m1_contest_loadperiods" })
    local bridge = bus.profileBridge
    dofile("tools/e2e/m2_load_stage.lua")(bus.gameObject, bridge, false, false)
    local function read_at(now, count)
      bus.now = now
      for _ = 1, count do
        assert.is_true(bridge.store:read_account_profile({ accountKey = "alpha", stage = "settlement" }).ok)
      end
    end
    read_at(59, 51)
    read_at(60, 50)
    bridge.setLoadReadPhase("steady")
    read_at(60, 52)
    read_at(120, 48)
    read_at(121, 52)
    local stats = bridge.readLoadStats()
    assert.equal(102, stats.fixed60sPeakReads)
    assert.equal(153, stats.rolling60sPeakReads)
    assert.equal(101, stats.periods.coldStart.rolling60sPeakReads)
    assert.equal(51, stats.periods.coldStart.fixed60sPeakReads)
    assert.is_false(stats.periods.coldStart.withinLimit)
    assert.equal(100, stats.periods.steady.rolling60sPeakReads)
    assert.is_true(stats.periods.steady.withinLimit)
    read_at(122, 1)
    assert.is_false(bridge.readLoadStats().periods.steady.withinLimit)
    bridge.setLoadReadPhase("cleanup")
    read_at(122, 3)
    stats = bridge.readLoadStats()
    assert.equal(101, stats.periods.steady.rolling60sPeakReads)
    assert.equal(3, stats.periods.cleanup.totalReads)
    assert.equal(stats.totalReads, stats.byStage.settlement.totalReads)
  end)

  it("J 探针区分实际派发、准入拒绝、排队等待、真实重试、311与未知回读，阶段切换保留整局滚动窗", function()
    local datastore = require("tests.support.datastore_fixture").new()
    local scope = "m1_contest_loadadmission"
    local bus = fixture.start_bus({ scope = scope })
    local bridge = bus.modules.datastore_bridge.new({
      testScope = scope,
      storage = datastore:open_handle("m2_load_stage_admission", scope, "world"),
      throttleWindowSeconds = 0,
    })
    dofile("tools/e2e/m2_load_stage.lua")(bus.gameObject, bridge, false, true)
    local store = bridge.store
    local stats = bridge.loadStats
    local function mutate(opId, now)
      return store:apply_account_mutation({
        accountKey = "alpha", entryId = "a", opType = "test_progress", opId = opId,
        mutator = function(draft)
          draft.testProgress = draft.testProgress + 1
          return true, { testProgress = draft.testProgress }
        end,
      }, now)
    end
    local function read(requestId)
      return store:read_account_profile({
        accountKey = "alpha", nowSeconds = bus.now, stage = "settlement", requestId = requestId,
      })
    end
    bridge.setLoadReadPhase("coldStart")
    bus.now = 50
    assert.is_true(store:acquire_entry({
      accountKey = "alpha", entryId = "a", ownerId = "owner",
      actorKind = constants.ACTOR_KINDS.PLAYER,
    }, bus.now).ok)
    local baseline = bridge.readLoadStats()

    datastore:queue_update_fault("alpha", {
      kind = "before_transform_error", message = "311 NormalReadSpaceThrottle",
    })
    local throttled = mutate("j-op", bus.now)
    assert.is_false(throttled.ok)
    assert.is_true(throttled.throttled)
    local afterThrottle = bridge.readLoadStats()
    assert.equal(baseline.dispatches.actual + 1, afterThrottle.dispatches.actual)
    assert.equal(baseline.dispatches.failed + 1, afterThrottle.dispatches.failed)
    assert.equal(baseline.throttle311 + 1, afterThrottle.throttle311)
    assert.equal(baseline.retries, afterThrottle.retries)
    assert.equal(baseline.admission.notDispatched, afterThrottle.admission.notDispatched)

    bus.now = 51
    local blocked = mutate("j-op", bus.now)
    assert.is_true(blocked.notDispatched)
    local afterBlocked = bridge.readLoadStats()
    assert.equal(afterThrottle.dispatches.actual, afterBlocked.dispatches.actual)
    assert.equal(afterThrottle.admission.notDispatched + 1, afterBlocked.admission.notDispatched)
    assert.equal(afterThrottle.admission.deniedCooldown + 1, afterBlocked.admission.deniedCooldown)
    assert.equal(afterThrottle.retries, afterBlocked.retries, "准入拒绝不得计为真实重试")

    local beforeRenewBlocked = bridge.readLoadStats()
    local renewBlocked = store:renew_lease("alpha", "a", bus.now)
    assert.is_false(renewBlocked.ok)
    assert.is_true(renewBlocked.notDispatched)
    local afterRenewBlocked = bridge.readLoadStats()
    assert.equal(beforeRenewBlocked.dispatches.actual, afterRenewBlocked.dispatches.actual)
    assert.equal(beforeRenewBlocked.admission.notDispatched + 1, afterRenewBlocked.admission.notDispatched)
    assert.equal(beforeRenewBlocked.admission.deniedCooldown + 1, afterRenewBlocked.admission.deniedCooldown)
    assert.equal(beforeRenewBlocked.retries, afterRenewBlocked.retries)

    bus.now = 52
    local resumed = mutate("j-op", bus.now)
    assert.is_true(resumed.ok)
    local afterResume = bridge.readLoadStats()
    assert.equal(afterBlocked.dispatches.actual + 1, afterResume.dispatches.actual)
    assert.equal(afterBlocked.retries + 1, afterResume.retries)
    assert.equal(1, stats.mutationRetries)

    bus.now = 53
    local beforeStructured = bridge.readLoadStats()
    datastore:queue_update_fault("alpha", {
      kind = "before_transform_error", code = 311, message = "rejected",
    })
    assert.is_true(mutate("j-op-2", bus.now).throttled)
    assert.is_true(bridge.readLoadStats().throttle311 >= beforeStructured.throttle311 + 1,
      "结构化 311 即使消息不含数字也必须计入探针 311")
    bus.now = 57
    local probeTicket = assert(store.governor:acquire({
      kind = "read", priority = datastore_governor.PRIORITY.BUSINESS, nowSeconds = bus.now,
    }))
    local afterProbeAcquire = bridge.readLoadStats()
    local denied = read("j-denied")
    assert.is_false(denied.ok)
    assert.is_true(denied.notDispatched)
    assert.is_true(denied.queued)
    local afterDenied = bridge.readLoadStats()
    assert.equal(afterProbeAcquire.dispatches.actual, afterDenied.dispatches.actual)
    assert.equal(afterProbeAcquire.admission.notDispatched + 1, afterDenied.admission.notDispatched)
    assert.equal(afterProbeAcquire.admission.queued + 1, afterDenied.admission.queued)
    assert.equal(afterProbeAcquire.admission.deniedProbeInProgress + 1,
      afterDenied.admission.deniedProbeInProgress)
    assert.equal(afterProbeAcquire.retries, afterDenied.retries)
    store.governor:complete(probeTicket, { ok = true, nowSeconds = bus.now })

    bus.now = 58
    datastore:queue_update_fault("alpha", { kind = "unknown_not_committed", message = "reply_lost" })
    local beforeUnknown = bridge.readLoadStats()
    local reconciled = mutate("j-unknown", bus.now)
    assert.is_true(reconciled.ok)
    assert.is_true(reconciled.retriedAfterReconcile)
    local afterUnknown = bridge.readLoadStats()
    assert.equal(beforeUnknown.unknown.readbacks + 1, afterUnknown.unknown.readbacks)
    assert.equal(beforeUnknown.unknownReadbacks + 1, afterUnknown.unknownReadbacks)
    assert.equal(beforeUnknown.dispatches.updates + 2, afterUnknown.dispatches.updates)
    assert.equal(beforeUnknown.dispatches.reads + 1, afterUnknown.dispatches.reads)
    assert.equal(beforeUnknown.retries + 1, afterUnknown.retries)
    assert.equal(0, afterUnknown.unknown.unresolvedSaves)

    bus.now = 59
    datastore:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "reply_lost" })
    datastore:queue_get_fault("alpha", { code = 311, message = "rejected", retryAfterSeconds = 2 })
    local lateLost = mutate("j-late-receipt", bus.now)
    assert.equal(profile_schema.COMMIT_STATUS.UNKNOWN, lateLost.status)
    assert.is_true(lateLost.readbackRequired)
    local beforeReceiptRecovery = bridge.readLoadStats()
    local mutationRetriesBefore = stats.mutationRetries
    bus.now = 61
    local receiptRecovered = mutate("j-late-receipt", bus.now)
    assert.is_true(receiptRecovered.ok)
    assert.is_true(receiptRecovered.recoveredFromUnknown)
    local afterReceiptRecovery = bridge.readLoadStats()
    assert.equal(beforeReceiptRecovery.dispatches.updates, afterReceiptRecovery.dispatches.updates,
      "回读确认已落盘后不得再次派发 Update")
    assert.equal(beforeReceiptRecovery.dispatches.reads + 1, afterReceiptRecovery.dispatches.reads)
    assert.equal(beforeReceiptRecovery.unknown.readbacks + 1, afterReceiptRecovery.unknown.readbacks)
    assert.equal(beforeReceiptRecovery.retries, afterReceiptRecovery.retries,
      "后续只靠无缓存回执确认成功时不计作重试派发")
    assert.equal(mutationRetriesBefore, stats.mutationRetries)

    local beforePhase = bridge.readLoadStats()
    bridge.setLoadReadPhase("steady")
    bus.now = 62
    assert.is_true(read("phase-read-1").ok)
    assert.is_true(read("phase-read-2").ok)
    local afterPhase = bridge.readLoadStats()
    assert.equal(beforePhase.periods.steady.totalReads + 2, afterPhase.periods.steady.totalReads)
    assert.equal(beforePhase.periods.cleanup.totalReads, afterPhase.periods.cleanup.totalReads)
    assert.equal(beforePhase.totalReads + 2, afterPhase.totalReads)
    assert.equal(beforePhase.dispatches.reads + 2, afterPhase.dispatches.reads)
    assert.is_true(afterPhase.rolling60sPeakReads >= beforePhase.rolling60sPeakReads + 2)
    assert.equal(2, afterPhase.periods.steady.rolling60sPeakReads)
    assert.is_true(afterPhase.rolling60sPeakReads > afterPhase.periods.steady.rolling60sPeakReads)

    local before312 = bridge.readLoadStats()
    datastore:queue_update_fault("alpha", {
      kind = "before_transform_error", code = 312, message = "rejected", retryAfterSeconds = 311,
    })
    assert.is_true(mutate("j-312", bus.now).throttled)
    local after312 = bridge.readLoadStats()
    assert.equal(before312.throttle312 + 1, after312.throttle312)
    assert.equal(before312.throttle311, after312.throttle311,
      "retry-after 数值 311 不得被误认成错误码 311")
  end)

  it("J 探针回执暴露固定窗配额快照与读写配额拒绝计数", function()
    local datastore = require("tests.support.datastore_fixture").new()
    local scope = "m1_contest_loadquota"
    local bus = fixture.start_bus({ scope = scope })
    local bridge = bus.modules.datastore_bridge.new({
      testScope = scope,
      storage = datastore:open_handle("m2_load_stage_quota", scope, "world"),
      throttleWindowSeconds = 60,
      readQuotaPerWindow = 6,
      writeQuotaPerWindow = 3,
    })
    dofile("tools/e2e/m2_load_stage.lua")(bus.gameObject, bridge, false, true)
    local store = bridge.store
    bus.now = 100
    assert.is_true(store:acquire_entry({
      accountKey = "alpha", entryId = "quota-a", ownerId = "owner-quota",
      actorKind = constants.ACTOR_KINDS.PLAYER,
    }, bus.now).ok)
    local function mutate(opId)
      return store:apply_account_mutation({
        accountKey = "alpha", entryId = "quota-a", opType = "test_progress", opId = opId,
        mutator = function(draft)
          draft.testProgress = draft.testProgress + 1
          return true, { testProgress = draft.testProgress }
        end,
      }, bus.now)
    end
    assert.is_true(mutate("quota-1").ok)
    assert.is_true(mutate("quota-2").ok)
    local calls = #datastore.calls
    local denied = mutate("quota-3")
    assert.is_true(denied.notDispatched)
    assert.is_true(denied.queued)
    assert.is_false(denied.throttled)
    assert.equal(calls, #datastore.calls, "配额拒绝不得派发到存储")
    local stats = bridge.readLoadStats()
    assert.equal(1, stats.admission.deniedWriteQuota)
    assert.equal(0, stats.admission.deniedReadQuota)
    assert.equal(4, stats.quota.readsUsed)
    assert.equal(3, stats.quota.writesUsed)
    assert.equal(3, stats.fixed60sPeakUpdates)
    assert.equal(3, stats.rolling60sPeakUpdates)
    assert.equal(6, stats.quota.readLimit)
    assert.equal(3, stats.quota.writeLimit)
    assert.equal(0, stats.quota.reserved)
    assert.equal(20, denied.retryAfterSeconds)
  end)

  it("J Update 空回包后真实再次派发计作变更重试，回读本身不计数", function()
    local datastore = require("tests.support.datastore_fixture").new()
    local scope = "m1_contest_loadempty"
    local bus = fixture.start_bus({ scope = scope })
    local storage = datastore:open_handle("m2_load_stage_empty", scope, "world")
    local rawUpdate, rawGet = storage.update, storage.get
    local hollowNext = false
    storage.update = function(key, transform)
      if hollowNext then
        hollowNext = false
        local current = rawGet(key, { UseCache = false })
        assert.is_not_nil(transform(current, nil))
        return nil, nil
      end
      return rawUpdate(key, transform)
    end
    local bridge = bus.modules.datastore_bridge.new({ testScope = scope, storage = storage })
    dofile("tools/e2e/m2_load_stage.lua")(bus.gameObject, bridge, false, true)
    local store, stats = bridge.store, bridge.loadStats
    bus.now = 50
    local alpha = {
      accountKey = "alpha", entryId = "empty-a", ownerId = "owner-empty",
      actorKind = constants.ACTOR_KINDS.PLAYER,
    }
    assert.is_true(store:acquire_entry(alpha, bus.now).ok)
    local baseline = bridge.readLoadStats()
    hollowNext = true
    local result = store:apply_account_mutation({
      accountKey = "alpha", entryId = "empty-a", opType = "test_progress", opId = "empty-op",
      mutator = function(draft)
        draft.testProgress = draft.testProgress + 1
        return true, { testProgress = draft.testProgress }
      end,
    }, bus.now)
    assert.is_true(result.ok)
    assert.is_true(result.retriedAfterReconcile)
    local after = bridge.readLoadStats()
    assert.equal(1, stats.empty)
    assert.equal(1, stats.mutationRetries)
    assert.equal(baseline.dispatches.updates + 2, after.dispatches.updates)
    assert.equal(baseline.dispatches.reads + 1, after.dispatches.reads)
    assert.equal(baseline.retries + 1, after.retries)
  end)

  it("J 业务规则明确取消 Update 后同号再次提交不计作派发失败重试", function()
    local datastore = require("tests.support.datastore_fixture").new()
    local scope = "m1_contest_loadcancel"
    local bus = fixture.start_bus({ scope = scope })
    local bridge = bus.modules.datastore_bridge.new({
      testScope = scope,
      storage = datastore:open_handle("m2_load_stage_cancel", scope, "world"),
    })
    dofile("tools/e2e/m2_load_stage.lua")(bus.gameObject, bridge, false, true)
    local store, stats = bridge.store, bridge.loadStats
    bus.now = 50
    local alpha = {
      accountKey = "alpha", entryId = "cancel-a", ownerId = "owner-cancel",
      actorKind = constants.ACTOR_KINDS.PLAYER,
    }
    assert.is_true(store:acquire_entry(alpha, bus.now).ok)
    local allow = false
    local function submit()
      return store:apply_account_mutation({
        accountKey = "alpha", entryId = "cancel-a", opType = "test_progress", opId = "cancel-op",
        mutator = function(draft)
          if not allow then return false, "blocked_by_rule" end
          draft.testProgress = draft.testProgress + 1
          return true, { testProgress = draft.testProgress }
        end,
      }, bus.now)
    end
    local first = submit()
    assert.is_false(first.ok)
    assert.equal(profile_schema.COMMIT_STATUS.CANCELLED, first.status)
    assert.equal(profile_schema.CANCEL_REASON.ABORTED_BY_MUTATOR, first.reason)
    local baseline = bridge.readLoadStats()
    local retriesBefore = stats.mutationRetries
    allow = true
    local second = submit()
    assert.is_true(second.ok)
    local after = bridge.readLoadStats()
    assert.equal(retriesBefore, stats.mutationRetries)
    assert.equal(baseline.retries, after.retries)
    assert.equal(baseline.dispatches.failed, after.dispatches.failed)
  end)

  it("J 续租待重试导致未派发取消时保留真实失败，后续重派 Update 计作变更重试", function()
    local datastore = require("tests.support.datastore_fixture").new()
    local scope = "m1_contest_loadrenewwait"
    local bus = fixture.start_bus({ scope = scope })
    local storage = datastore:open_handle("m2_load_stage_renewwait", scope, "world")
    local bridge = bus.modules.datastore_bridge.new({ testScope = scope, storage = storage })
    dofile("tools/e2e/m2_load_stage.lua")(bus.gameObject, bridge, false, true)
    local store, stats = bridge.store, bridge.loadStats
    bus.now = 50
    local alpha = {
      accountKey = "alpha", entryId = "renew-wait-a", ownerId = "owner-renew-wait",
      actorKind = constants.ACTOR_KINDS.PLAYER,
    }
    assert.is_true(store:acquire_entry(alpha, bus.now).ok)
    local function submit()
      return store:apply_account_mutation({
        accountKey = "alpha", entryId = "renew-wait-a", opType = "test_progress", opId = "renew-wait-op",
        mutator = function(draft)
          draft.testProgress = draft.testProgress + 1
          return true, { testProgress = draft.testProgress }
        end,
      }, bus.now)
    end
    datastore:queue_update_fault("alpha", { kind = "before_transform_error", message = "temporary_write_error" })
    local first = submit()
    assert.is_false(first.ok)
    assert.equal(profile_schema.COMMIT_STATUS.UNKNOWN, first.status)
    local active = store.activeLeases["alpha"]
    active.renewRetry = { atSeconds = bus.now + 5, baseSeconds = 1 }
    local waiting = submit()
    assert.is_false(waiting.ok)
    assert.equal(profile_schema.COMMIT_STATUS.CANCELLED, waiting.status)
    assert.equal(profile_schema.CANCEL_REASON.LEASE_RENEW_FAILED, waiting.reason)
    assert.is_true(waiting.notDispatched)
    local retriesBefore = stats.mutationRetries
    active.renewRetry = nil
    local third = submit()
    assert.is_true(third.ok)
    assert.equal(retriesBefore + 1, stats.mutationRetries)
    assert.is_true(stats.mutationRetries > 0)
  end)

  it("J 续租核对在途门禁计入探针未派发与排队统计，且不虚增派发或共享并发拒绝", function()
    local datastore = require("tests.support.datastore_fixture").new()
    local scope = "m1_contest_loadreinflight"
    local bus = fixture.start_bus({ scope = scope })
    local storage = datastore:open_handle("m2_load_stage_renewinflight", scope, "world")
    local bridge = bus.modules.datastore_bridge.new({ testScope = scope, storage = storage })
    dofile("tools/e2e/m2_load_stage.lua")(bus.gameObject, bridge, false, true)
    local store = bridge.store
    bus.now = 100
    local alpha = {
      accountKey = "alpha", entryId = "renew-inflight-a", ownerId = "owner-renew-inflight",
      actorKind = constants.ACTOR_KINDS.PLAYER,
    }
    assert.is_true(store:acquire_entry(alpha, bus.now).ok)
    local probeGet = storage.get
    local pauseNext = false
    storage.get = function(...)
      local values = table.pack(probeGet(...))
      if pauseNext then
        pauseNext = false
        coroutine.yield("probe-renew-readback")
      end
      return table.unpack(values, 1, values.n)
    end
    datastore:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "renew_reply_lost" })
    pauseNext = true
    bus.now = 110
    local oldRenew = coroutine.create(function() return store:renew_lease("alpha", alpha.entryId, bus.now) end)
    local started, marker = coroutine.resume(oldRenew)
    assert.is_true(started)
    assert.equal("probe-renew-readback", marker)

    local baseline = bridge.readLoadStats()
    bus.now = 120
    local blocked = store:renew_lease("alpha", alpha.entryId, bus.now)
    assert.is_false(blocked.ok)
    assert.is_true(blocked.notDispatched)
    assert.is_true(blocked.queued)
    assert.equal("renew_in_flight", blocked.admissionReason)
    local after = bridge.readLoadStats()
    assert.equal(baseline.dispatches.actual, after.dispatches.actual, "门禁拒绝不得产生底层派发")
    assert.equal(baseline.admission.notDispatched + 1, after.admission.notDispatched)
    assert.equal(baseline.admission.queued + 1, after.admission.queued)
    assert.equal(baseline.admission.deniedRenewInFlight + 1, after.admission.deniedRenewInFlight)
    assert.equal(baseline.admission.deniedConcurrency, after.admission.deniedConcurrency)

    local resumed, oldResult = coroutine.resume(oldRenew)
    assert.is_true(resumed)
    assert.is_true(oldResult.ok)
    assert.is_true(oldResult.recoveredFromUnknown)
    assert.equal(2, oldResult.revision)
  end)

  it("J 同一请求键的迟到旧读失败不回退较新失败代次，下一次真实派发仍计为重试", function()
    local datastore = require("tests.support.datastore_fixture").new()
    local scope = "m1_contest_loadstaleget"
    local bus = fixture.start_bus({ scope = scope })
    local storage = datastore:open_handle("m2_load_stage_staleget", scope, "world")
    local rawGet = storage.get
    local armed, staleCalls = false, 0
    storage.get = function(...)
      local values = table.pack(rawGet(...))
      if armed then
        staleCalls = staleCalls + 1
        if staleCalls == 1 then error({ message = "read_unavailable" }, 0) end
        if staleCalls >= 2 and (staleCalls <= 4 or staleCalls == 6 or staleCalls == 7) then
          local outcome = coroutine.yield("same-key-read-" .. staleCalls)
          if outcome == "fail" then error({ message = "read_unavailable" }, 0) end
        end
      end
      return table.unpack(values, 1, values.n)
    end
    local bridge = bus.modules.datastore_bridge.new({ testScope = scope, storage = storage })
    dofile("tools/e2e/m2_load_stage.lua")(bus.gameObject, bridge, false, true)
    local store, stats = bridge.store, bridge.loadStats
    bus.now = 50
    local alpha = {
      accountKey = "alpha", entryId = "probe-race-a", ownerId = "owner-probe-race",
      actorKind = constants.ACTOR_KINDS.PLAYER,
    }
    assert.is_true(store:acquire_entry(alpha, bus.now).ok)
    local requestId = "same-key-read-retry"
    local function read()
      return store:read_account_profile({
        accountKey = "alpha", entryId = alpha.entryId, requestId = requestId, nowSeconds = bus.now,
      })
    end
    armed = true
    local firstFailure = read()
    assert.is_false(firstFailure.ok)
    local reads = {}
    for index = 1, 3 do
      reads[index] = coroutine.create(read)
      local started, marker = coroutine.resume(reads[index])
      assert.is_true(started)
      assert.are.equal("same-key-read-" .. (index + 1), marker)
    end
    local resumedC, failedC = coroutine.resume(reads[3], "fail")
    assert.is_true(resumedC)
    assert.is_false(failedC.ok)
    local resumedA, failedA = coroutine.resume(reads[1], "fail")
    assert.is_true(resumedA)
    assert.is_false(failedA.ok)
    local resumedB, succeededB = coroutine.resume(reads[2], "ok")
    assert.is_true(resumedB)
    assert.is_true(succeededB.ok)

    local before = bridge.readLoadStats()
    local readRetriesBefore = stats.readRetries
    local nextRead = read()
    assert.is_true(nextRead.ok, tostring(nextRead.reason) .. " notDispatched=" .. tostring(nextRead.notDispatched)
      .. " retryAfter=" .. tostring(nextRead.retryAfterSeconds) .. " error=" .. tostring(nextRead.error))
    local after = bridge.readLoadStats()
    assert.equal(before.dispatches.reads + 1, after.dispatches.reads)
    assert.equal(before.retries + 1, after.retries)
    assert.equal(readRetriesBefore + 1, stats.readRetries)

    local older = coroutine.create(read)
    local olderStarted, olderMarker = coroutine.resume(older)
    assert.is_true(olderStarted)
    assert.are.equal("same-key-read-6", olderMarker)
    local newer = coroutine.create(read)
    local newerStarted, newerMarker = coroutine.resume(newer)
    assert.is_true(newerStarted)
    assert.are.equal("same-key-read-7", newerMarker)
    local newerResumed, newerResult = coroutine.resume(newer, "ok")
    assert.is_true(newerResumed)
    assert.is_true(newerResult.ok)
    local olderResumed, olderResult = coroutine.resume(older, "fail")
    assert.is_true(olderResumed)
    assert.is_false(olderResult.ok)

    local beforeLateFailure = bridge.readLoadStats()
    local readRetriesBeforeLateFailure = stats.readRetries
    local afterLateFailure = read()
    assert.is_true(afterLateFailure.ok)
    local afterLateStats = bridge.readLoadStats()
    assert.equal(beforeLateFailure.dispatches.reads + 1, afterLateStats.dispatches.reads)
    assert.equal(beforeLateFailure.retries, afterLateStats.retries)
    assert.equal(readRetriesBeforeLateFailure, stats.readRetries)
  end)

  it("J 延后入场核对计入回读而非显式读，确认建档回执保留 createdNew 与 KeyInfo", function()
    local datastore = require("tests.support.datastore_fixture").new()
    local scope = "m1_contest_loadacquirestats"
    local bus = fixture.start_bus({ scope = scope })
    local storage = datastore:open_handle("m2_load_stage_acquire", scope, "world")
    local originalGet = storage.get
    local getCalls = 0
    storage.get = function(...)
      getCalls = getCalls + 1
      if getCalls == 2 then
        error({ message = "rejected", code = 311, retryAfterSeconds = 2 }, 0)
      end
      return originalGet(...)
    end
    local bridge = bus.modules.datastore_bridge.new({
      testScope = scope,
      storage = storage,
    })
    dofile("tools/e2e/m2_load_stage.lua")(bus.gameObject, bridge, false, true)
    local store = bridge.store
    local beta = {
      accountKey = "beta", entryId = "b", ownerId = "owner-b", actorKind = constants.ACTOR_KINDS.PLAYER,
    }
    bus.now = 100
    datastore:queue_update_fault("beta", { kind = "unknown_after_commit", message = "claim_reply_lost" })
    local first = store:acquire_entry(beta, bus.now)
    assert.is_false(first.ok)
    assert.is_true(first.readbackRequired)
    assert.is_true(first.readbackDeferred)
    local stages = bridge.loadStageMetrics.byStage
    assert.equal(1, stages.forming.readbacks)
    local statsBefore = bridge.readLoadStats()
    local retriesBefore = bridge.loadStats.acquireRetries
    bus.now = 102
    local resumed = store:acquire_entry(beta, bus.now)
    assert.is_true(resumed.ok)
    assert.is_true(resumed.recoveredFromUnknown)
    assert.is_true(resumed.createdNew)
    assert.is_table(resumed.keyInfo)
    assert.equal(2, stages.forming.readbacks)
    assert.equal(1, stages.forming.explicitReads)
    local statsAfter = bridge.readLoadStats()
    assert.equal(statsBefore.dispatches.reads + 1, statsAfter.dispatches.reads)
    assert.equal(statsBefore.dispatches.updates, statsAfter.dispatches.updates)
    assert.equal(statsBefore.retries, statsAfter.retries)
    assert.equal(retriesBefore, bridge.loadStats.acquireRetries)
  end)

  local function run_until_cleanup(full, returnToBattle, disconnected, aimFault, firstChoiceFault, initialFleetSize, nearLimit)
    local bus = fixture.start_bus({
      scope = "m1_contest_loadabc", playerSpawn = fixture.scene.harbor.berths[1],
      profileService = { ProfileBegin = function() end, ProfileEnd = function() return 1.5 end },
    })
    if nearLimit then
      bus.now = 37
      local bridge = bus.profileBridge
      bridge.store = require("server.rules.profile_store").new({
        isolation = bridge.isolation, nowClock = function() return bus.now end,
        throttleWindowSeconds = 60, scenePlayerQuota = true,
      })
      bridge.store.governor:set_scene_player_count(1)
      bus.runtime.hooks.progression.ledger = require("server.rules.growth_ledger").new({ profileStore = bridge.store })
    end
    local player = bus:register_player({ x = 123.5, y = 0, z = 64 })
    local prepare = dofile("tools/e2e/m2_load_stage.lua")
    if full then
      assert.has_error(function() prepare(bus.gameObject, bus.profileBridge, true, true) end,
        "持久隔离档不可用")
    end
    prepare(bus.gameObject, bus.profileBridge, full, false)
    local store = bus.profileBridge.store
    if firstChoiceFault then
      bus.profileBridge.taskService.Wait = function(_, seconds) bus.now = bus.now + seconds end
      local apply = store.apply_account_mutation
      local update = store.storage.update
      local firstOp
      store.apply_account_mutation = function(self, params, at)
        if params.opType ~= "choose_skill" then return apply(self, params, at) end
        if not firstOp then firstOp = params.opId end
        if params.opId ~= firstOp then return apply(self, params, at) end
        firstChoiceFault.attempts[#firstChoiceFault.attempts + 1] = { id = params.opId, at = at }
        if #firstChoiceFault.attempts > 1 then return apply(self, params, at) end
        if firstChoiceFault.reason == "lease_renew_failed" then
          return { ok = false, reason = firstChoiceFault.reason, retryAfterSeconds = 3 }
        end
        local rejected = false
        store.storage.update = function(...)
          if rejected then return update(...) end
          rejected = true
          error("311 NormalReadSpaceThrottle", 0)
        end
        local result = apply(self, params, at)
        store.storage.update = update
        firstChoiceFault.retryAfterSeconds = assert(result.retryAfterSeconds)
        return result
      end
    end
    local acquired = store:acquire_entry({
      accountKey = player.accountKey, actorKind = player.actorKind, entryId = player.entryId, ownerId = "owner",
    }, bus.now)
    assert.is_true(acquired.ok)
    if full then
      registry.apply_profile(bus.runtime.registry, player.accountKey, player.entryId, acquired.profile)
    end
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
    probe.start(initialFleetSize or 8)
    for _ = 1, initialFleetSize and 4200 or 400 do
      bus:frame(0.1)
      if read().phase == "formed" then break end
    end
    local formed = read()
    assert.equal("formed", formed.phase, probe.read())
    assert.equal(123.5, formed.playerX)
    assert.equal(64, formed.playerZ)
    if aimFault then
      local update = store.storage.update
      local reject = true
      store.storage.update = function(key, transform)
        if reject then
          reject = false
          error(aimFault, 0)
        end
        return update(key, transform)
      end
    end
    if nearLimit then
      -- 集结后在完整固定窗内持续调度续租，余下 8 秒时恰好留出 32 次读。
      while bus.now < 172 do bus:frame(math.min(1, 172 - bus.now)) end
      local used = bus.profileBridge.readLoadStats().quota.readsUsed
      for _ = used + 1, 68 do assert.is_true(store:read_account_profile(player).ok) end
      local quota = bus.profileBridge.readLoadStats().quota
      assert.equal(32, quota.activeLeaseCount)
      assert.equal(32, quota.readLimit - quota.readsUsed)
      assert.is_true(quota.readLimit - quota.readsUsed - quota.reserved < initialFleetSize)
    end
    probe.fire(full)
    if initialFleetSize then
      if nearLimit then
        for _ = 1, 79 do bus:frame(0.1) end
        local waiting = read()
        assert.equal(0, waiting.requested)
        assert.equal(0, waiting.aimWrites)
        assert.equal(0, waiting.steadySeconds)
        bus:frame(0.11)
      end
      local first = read()
      assert.equal(1, first.requested)
      bus:frame(0.1)
      assert.is_true(read().enabled < initialFleetSize)
      for _ = 1, 35 do bus:frame(0.1) end
      local enabled = read()
      assert.equal(initialFleetSize, enabled.enabled)
      assert.equal(initialFleetSize, enabled.aimWrites)
      assert.is_true(enabled.rampSeconds >= 2.8)
      if nearLimit then
        assert.is_true(enabled.rampSeconds >= 10.8)
        assert.is_true(enabled.autoCannon + enabled.autoTorpedo > 0)
      end
      probe.stop()
      bus:flush_tasks()
      return formed, enabled, read
    end
    if full then
      for _ = 1, 30 do bus:frame(0.1) end
      local volley = read()
      assert.equal(160, volley.peakInFlight)
      assert.equal(0, volley.enabled)
      assert.equal(0, volley.autoCannon)
      assert.equal(0, volley.autoHits)
      assert.is_true(volley.volleyHits > 0)
      assert.equal(30, volley.battleSteps)
      assert.equal(1.5, volley.battleMax)
      if disconnected ~= "volley" then probe.aim(returnToBattle) end
    end
    if disconnected then
      for _ = 1, 750 do bus:frame(0.1) end
      local closed = read()
      assert.equal("stopped", closed.phase)
      assert.equal("true", closed.cleaned)
      assert.equal(7, closed.releaseAttempts)
      assert.equal("true", probe.stop():match("cleaned=(%w+)"))
      assert.matches("matched=false", probe.read("unknown"))
      assert.matches("autoMatched=false", probe.firing())
      return formed, probe.firing(), read
    end
    for _ = 1, 110 do bus:frame(0.1) end
    local fired = read()
    assert.is_true(fired.autoHits > 0)
    assert.equal(fired.hits, fired.autoHits + fired.volleyHits)
    if returnToBattle then
      for _ = 1, 1400 do
        bus:frame(0.1)
        if read().steadySeconds >= 60 then break end
      end
      fired = read()
      assert.is_true(fired.steadySeconds >= 60, probe.read())
      assert.is_true(fired.respawns > 0 and fired.redepartures > 0)
      assert.equal(fired.alive, fired.fullShips)
    elseif full then
      for _ = 1, 500 do bus:frame(0.1) end
      local idle = read()
      assert.equal(0, idle.alive)
      assert.equal(0, idle.fullShips)
      assert.equal(0, idle.targetShips)
      assert.equal(0, idle.windowShots)
      assert.is_true(idle.idleSeconds > 30 and idle.steadySeconds < 20)
      assert.is_true(idle.steadySteps < idle.battleSteps / 2)
      assert.is_true(idle.steadyWrites < idle.writes)
      fired = idle
    end
    probe.stop()
    bus:flush_tasks()
    orphan = true
    assert.equal("false", read().cleaned)
    local unresolved = store.list_unresolved_saves
    function store:list_unresolved_saves()
      return {
        { accountKey = "alpha", reason = "lease_lost" }, { accountKey = "beta", reason = "含账号的异常信息" },
        { accountKey = "gamma", reason = "lease_lost" },
      }
    end
    assert.equal("lease_lost:2,other:1", read().unresolvedReasons)
    store.list_unresolved_saves = unresolved
    orphan = false
    return formed, fired, read, probe.readStats, bus.profileBridge
  end

  local function exercise(...)
    local formed, fired, read, readStats, bridge = run_until_cleanup(...)
    return formed, fired, read(), readStats, bridge
  end

  it("清场采样识别未确认认领，即使该账号尚未激活租约", function()
    local _, _, read, _, bridge = run_until_cleanup(false)
    local store = bridge.store
    local storage = store.storage
    local update, get = storage.update, storage.get
    storage.update = function(key, transform)
      storage.update = update
      update(key, transform)
      storage.get = function()
        storage.get = get
        error("readback_failed", 0)
      end
      error("datastore_timeout_after_commit", 0)
    end
    local account = { accountKey = "pending", entryId = "enter", ownerId = "owner" }
    assert.is_true(store:acquire_entry(account, 300).readbackDeferred)
    assert.is_nil(store:get_active_lease(account.accountKey))
    assert.equal("false", read().cleaned)
    assert.equal(1, read().pendingAcquires)
    local leave = store:register_leave_save_task(account, 301)
    assert.is_true(store:run_leave_save_task(leave.taskKey, 301).ok)
    assert.equal(0, read().pendingAcquires)
    assert.equal("true", read().cleaned)
  end)

  it("自瞄解锁遇一次 311 按原业务编号重试后全队启用", function()
    local _, fired, closed = exercise(false, false, nil, "311 NormalReadSpaceThrottle")
    assert.equal("none", fired.error)
    assert.equal(8, fired.enabled)
    assert.equal(8, closed.aimWrites)
  end)

  it("初始舰首选遇 311 或续租退避，等待后按同一操作编号重试并出港", function()
    for _, reason in ipairs({ "311", "lease_renew_failed" }) do
      local fault = { reason = reason, attempts = {} }
      local formed = exercise(false, false, nil, nil, fault)
      assert.equal(8, formed.outside)
      assert.equal(2, #fault.attempts)
      assert.equal(fault.attempts[1].id, fault.attempts[2].id)
      assert.is_true(fault.attempts[2].at - fault.attempts[1].at >= (fault.retryAfterSeconds or 3))
    end
  end)

  it("32 艘初始舰分批解锁自瞄", function()
    exercise(false, false, nil, nil, nil, 32)
  end)

  it("32 艘初始舰在余量不足时跨窗后整队分批解锁，等待期不计入稳态", function()
    exercise(false, false, nil, nil, nil, 32, true)
  end)

  it("读预算 JSON 的键和值保留引号、反斜杠、换行和控制字符", function()
    local _, _, _, readStats, bridge = exercise(false)
    local key, value = '冷启动"\\\n', '错误\\187"\n\r\t\0\1\127中文'
    bridge.readLoadStats = function()
      return { budget = { [key] = value, normal = true, count = 100 } }
    end
    local decoded = assert(require("dkjson").decode(readStats()))
    assert.same({ budget = { [key] = value, normal = true, count = 100 } }, decoded)
  end)

  it("隔离档实发计数、自瞄命中与清场回执来自同一轮运行", function()
    local formed, fired, closed, readStats = exercise(false)
    local metrics = readStats()
    assert.matches('"limit":100', metrics)
    assert.matches('"rolling60sPeakReads":' .. closed.rolling60sPeakReads, metrics)
    assert.matches('"departure":{', metrics)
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

  it("满阶机器人阵亡后使用隔离档免惩罚次数再次出港，累计满一分钟有效交火后清场", function()
    local _, fired, closed = exercise(true, true)
    assert.equal(160, fired.peakInFlight)
    assert.is_true(fired.autoHits > 0 and fired.steadyWrites > 0)
    assert.equal("true", closed.cleaned)
  end)

  it("客户端失联后服务端自主停火清场，保留停测前的满阶持续交火回执", function()
    local _, firing, closed = exercise(true, true, "aim")
    assert.equal("complete", closed.stopReason)
    assert.is_true(closed.steadySeconds >= 60 and closed.steadySeconds < 65)
    assert.matches("phase=firing", firing)
    assert.matches("enabled=8 ", firing)
    assert.matches("peakInFlight=160 ", firing)
    local bounds = firing:match(" frameBounds=(%S+)")
    assert.is_string(bounds)
    assert.equal(closed.frameBounds, bounds)
    assert.matches("^sailing:[%d.]+:[%d.]+,volley:[%d.]+:[%d.]+,autoAim:", bounds)
    local seconds = 0
    for first, last in bounds:gmatch("autoAim:([%d.]+):([%d.]+)") do
      seconds = seconds + (tonumber(last) - tonumber(first))
    end
    assert.near(closed.steadySeconds, seconds, 0.000001)
    assert.equal(0, closed.botLeases)
    assert.equal(0, closed.inFlight)
  end)

  it("首轮齐射后客户端未再启动自瞄也能超时清场", function()
    local _, _, closed = exercise(true, true, "volley")
    assert.equal("volley_timeout", closed.stopReason)
    assert.equal(0, closed.autoCannon)
    assert.equal(0, closed.steadySeconds)
    assert.matches("^sailing:[%d.]+:[%d.]+$", closed.frameBounds)
  end)

  it("满阶隔离新档让实连船与七艘机器人都以七阶出港并在同刻实发", function()
    local formed, fired, closed = exercise(true)
    assert.equal(8, formed.fullShips)
    assert.equal(8, fired.volleyShips)
    assert.equal(1, fired.volleyPlayers)
    assert.equal(144, fired.cannon)
    assert.equal(16, fired.torpedo)
    assert.equal(8, fired.created)
    assert.equal(8, fired.aimWrites)
    assert.is_true(fired.steadySeconds >= 10 and fired.steadySeconds < 20)
    assert.is_true(fired.steadyWrites < fired.writes)
    assert.equal(fired.writes, fired.updateReads)
    assert.equal(8, fired.explicitReads)
    assert.equal(0, fired.readbacks)
    assert.equal(0, fired.retries)
    assert.is_true(fired.rolling60sPeakReads >= fired.fixed60sPeakReads)
    assert.is_nil(fired.formingUpdateReads)
    assert.equal(fired.steadyWrites, closed.steadyWrites)
    assert.equal(fired.battleSteps, closed.battleSteps)
    assert.equal(7, closed.releaseAttempts)
    assert.equal(0, closed.botLeases)
    assert.equal(0, closed.listeners)
    assert.equal(0, closed.inFlight)
    assert.is_true(closed.cleanupWrites >= 7)
    assert.is_true(fired.autoCannon > 0 and fired.autoTorpedo > 0 and fired.hits > 0)
    assert.equal("true", closed.cleaned)
  end)

  it("五岛四港下满阶压测统计港外舰数不误计他港在港船，且非东港复活船从自身港口出港", function()
    local sea_map = require("common.domain.sea_map")
    local multiScene = sea_map.get_scene()
    local combat_geometry = require("server.rules.combat_geometry")
    local bus = fixture.start_bus({
      scope = "m1_contest_loadmulti",
      scene = multiScene,
      profileService = { ProfileBegin = function() end, ProfileEnd = function() return 1.5 end },
    })
    local player = bus:register_player({ x = 123.5, y = 0, z = 64 })
    dofile("tools/e2e/m2_load_stage.lua")(bus.gameObject, bus.profileBridge, true, false)
    local store = bus.profileBridge.store
    local acquired = store:acquire_entry({
      accountKey = player.accountKey, actorKind = player.actorKind, entryId = player.entryId, ownerId = "owner",
    }, bus.now)
    assert.is_true(acquired.ok)
    registry.apply_profile(bus.runtime.registry, player.accountKey, player.entryId, acquired.profile)
    local main = {
      runtime = bus.runtime, profileBridge = bus.profileBridge, profileStore = store,
      shipBody = bus.shipBody, routeTracker = bus.routeTracker,
      entitlementLedger = ledger.new({ envCatalog = catalog.build_environment_catalog("studio_test"), profileStore = store }),
    }
    function bus.shipBody:list_ship_poses() return controls.list_ships(bus.controller) end
    local original = bus.world.GetDescendants
    function bus.world:GetDescendants()
      local units = original(self)
      for _, ship in ipairs(bus.shipBody:list_ship_poses()) do
        units[#units + 1] = { Name = "m0_ship_" .. ship.voyageId }
      end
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
    assert(loadfile("tools/e2e/m2_load_probe.lua", "t", env))()
    local probe = main.loadProbe
    local function read()
      local fields = {}
      for k, v in probe.read():gmatch("([%w_]+)=([^%s]+)") do fields[k] = tonumber(v) or v end
      return fields
    end
    probe.start(8)
    -- 首批机器人在北/南/西港内刚建船时，outside 只能计港外实连船 1 艘，不得把非东港内船误计为港外。
    bus:frame(0.1)
    bus:frame(0.1)
    local spawning = read()
    assert.is_true(spawning.ships >= 2)
    assert.equal(1, spawning.outside)
    for _ = 1, 500 do
      bus:frame(0.1)
      if read().phase == "formed" then break end
    end
    local formed = read()
    assert.equal("formed", formed.phase, probe.read())
    assert.equal(8, formed.outside)
    assert.equal(100, formed.capacity)
    probe.fire(true)
    for _ = 1, 30 do bus:frame(0.1) end
    probe.aim(true)
    -- 强制把北港复活场景演练出来：等待有船沉没并复活出港，核对非东港复活船不会撞港且能重出港外。
    local northHarbor = multiScene.harborByDir.north
    local nonEastRespawned = false
    for _ = 1, 900 do
      bus:frame(0.1)
      local state = read()
      for _, ship in ipairs(bus.shipBody:list_ship_poses()) do
        if ship.accountKey ~= player.accountKey and combat_geometry.harbor_at(multiScene, ship.position) == northHarbor then
          nonEastRespawned = true
        end
      end
      if state.redepartures > 0 and nonEastRespawned then break end
    end
    local after = read()
    assert.is_true(nonEastRespawned, "四港测试应真实覆盖非东港船复活过程")
    assert.is_true(after.redepartures > 0, "四港复活机器人应按各自所在港口出港")
    probe.stop()
    bus:flush_tasks()
    for _ = 1, 60 do
      if read().cleaned == "true" then break end
      bus:frame(0.1)
    end
    local closed = read()
    assert.equal("true", closed.cleaned, probe.read())
    assert.equal(100, closed.capacity)
  end)
end)
