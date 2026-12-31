local constants = require("common.core.constants")
local datastore_fixture = require("tests.support.datastore_fixture")
local datastore_governor = require("server.rules.datastore_governor")
local profile_schema = require("server.rules.profile_schema")
local profile_store = require("server.rules.profile_store")

local function isolation()
  return {
    mapId = "m0_test_map",
    environment = "studio_test",
    dataStoreName = "se_cannon100_governor_test",
    testScope = "governor_scope",
    testAccountAlias = "test_alpha",
  }
end

local function account(accountKey, entryId)
  return {
    accountKey = accountKey,
    entryId = entryId or ("entry-" .. accountKey),
    ownerId = "owner-" .. accountKey,
    actorKind = constants.ACTOR_KINDS.PLAYER,
  }
end

local function progress(delta)
  return function(draft)
    draft.testProgress = draft.testProgress + (delta or 1)
    return true, { testProgress = draft.testProgress }
  end
end

local function table_count(value)
  local count = 0
  for _ in pairs(value) do count = count + 1 end
  return count
end

local function mutation(store, target, opId, now)
  return store:apply_account_mutation({
    accountKey = target.accountKey,
    entryId = target.entryId,
    opId = opId,
    opType = "test_progress",
    mutator = progress(),
  }, now)
end

local function release_params(target, opId)
  return {
    accountKey = target.accountKey,
    entryId = target.entryId,
    ownerId = target.ownerId,
    expectedEpoch = 1,
    requestId = opId,
    opId = opId,
    opType = "leave_save",
  }
end

local function new_bridge(backend, clock, options)
  local opts = type(options) == "table" and options or {}
  local services = {
    World = { GetServerTime = function() return clock.now end },
    RunService = { IsStudio = function() return false end },
    Task = {
      Spawn = function(_, fn) fn() end,
      Wait = function(_, seconds) clock.now = clock.now + seconds end,
    },
  }
  local env = setmetatable({
    game = { GetService = function(_, name) return services[name] end },
    print = function() end,
  }, { __index = _G })
  local boot_context = assert(loadfile("server/host/boot_context.lua", "t", env))()
  env.require = function(name)
    if name == "server.host.boot_context" then return boot_context end
    return require(name)
  end
  local module = assert(loadfile("server/host/datastore_bridge.lua", "t", env))()
  local bridge = module.new({
    storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "bridge"),
    testScope = "governor_scope",
    dataStoreName = "se_cannon100_governor_test",
    environment = "server_test",
    leaseTtlSeconds = 45,
    shutdownWaitTimeoutSeconds = opts.shutdownWaitTimeoutSeconds,
    throttleWindowSeconds = opts.throttleWindowSeconds,
    scenePlayerQuota = opts.scenePlayerQuota,
    readQuotaPerWindow = opts.readQuotaPerWindow,
    writeQuotaPerWindow = opts.writeQuotaPerWindow,
    reservedQuotaPerLease = opts.reservedQuotaPerLease,
  })
  return bridge, module
end

local function defer_claim_readback(store, backend, target, now)
  local update = store.storage.update
  store.storage.update = function(key, transform)
    store.storage.update = update
    backend:queue_update_fault(key, { kind = "unknown_after_commit" })
    backend:queue_get_fault(key, { message = "readback_failed" })
    return update(key, transform)
  end
  assert.is_true(store:acquire_entry(target, now).readbackDeferred)
end

describe("DataStore 共享准入回归", function()
  it("结构化 504 按版本冲突重试，消息里的期望版本 412 不改变错误类型", function()
    local backend, clock = datastore_fixture.new(), { now = 61 }
    local store = new_bridge(backend, clock).store
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, clock.now).ok)
    backend:queue_update_fault("alpha", {
      kind = "version_conflict", code = 504, message = "version mismatch: expected 412",
    })
    local written = mutation(store, alpha, "progress", clock.now)
    assert.is_true(written.ok)
    assert.equal(2, written.attempts)
    assert.equal(1, written.profile.testProgress)
    backend:queue_update_fault("alpha", {
      kind = "before_transform_error", code = 412, message = "504 VersionMismatch",
    })
    local unavailable = mutation(store, alpha, "next", clock.now)
    assert.is_false(unavailable.ok)
    assert.equal(1, unavailable.attempts)
  end)

  it("释放丢回包后核对遇 311，冷却期再请求记一次拒绝，零派发", function()
    local backend, clock = datastore_fixture.new(), { now = 1 }
    local store = new_bridge(backend, clock).store
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, clock.now).ok)
    local request = release_params(alpha, "release")
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit" })
    backend:queue_get_fault("alpha", { code = 311, message = "rejected", retryAfterSeconds = 4 })
    assert.is_true(store:release_entry(request, clock.now).readbackDeferred)
    local before = store.governor:snapshot().admission
    clock.now = 2
    local waiting = store:release_entry(request, clock.now)
    assert.is_true(waiting.notDispatched)
    assert.equal("cooldown", waiting.admissionReason)
    assert.equal(5, waiting.retryAtSeconds)
    local after = store.governor:snapshot().admission
    assert.equal(before.actualDispatches, after.actualDispatches)
    assert.equal(before.notDispatched + 1, after.notDispatched)
    assert.equal(before.deniedCooldown + 1, after.deniedCooldown)
    clock.now = 5
    assert.is_true(store:release_entry(request, clock.now).ok)
    assert.equal(before.actualUpdates, store.governor:snapshot().admission.actualUpdates)
  end)

  it("同账号切换入场共用一份首续租保留", function()
    local clock = { now = 1 }
    local store = new_bridge(datastore_fixture.new(), clock, { readQuotaPerWindow = 5 }).store
    assert.is_true(store:acquire_entry(account("alpha", "e1"), clock.now).ok)
    assert.is_true(store:acquire_entry(account("alpha", "e2"), clock.now).allowSpawn)
    assert.equal(1, store.governor:snapshot().quota.reserved)
    clock.now = 33
    assert.is_true(store:tick_renewals(clock.now)[1].ok)
    assert.is_true(store:allows_session_actions("alpha", "e2", 46))
  end)

  it("同持有者在认领变换冲突期间换入场，旧变换重入也必须失权", function()
    local backend, clock = datastore_fixture.new(), { now = 80 }
    local store = new_bridge(backend, clock).store
    local current = new_bridge(backend, clock).store
    local old, new = account("alpha", "e1"), account("alpha", "e2")
    assert.is_true(store:acquire_entry(old, clock.now).ok)
    backend:queue_update_fault("alpha", {
      kind = "version_conflict",
      onConflictMutate = function() assert.is_true(current:acquire_entry(new, clock.now).ok) end,
    })
    local rejected = store:acquire_entry(old, clock.now)
    assert.equal("lease_lost", rejected.reason)
    assert.is_false(rejected.allowSpawn)
    assert.is_false(store:allows_session_actions("alpha", "e1", clock.now))
    assert.is_true(mutation(current, new, "current", clock.now).ok)
  end)

  it("认领回读发现远端已切换入场时，同时撤销本地旧入场操作权", function()
    local backend, clock = datastore_fixture.new(), { now = 61 }
    local store = new_bridge(backend, clock).store
    local current = new_bridge(backend, clock).store
    local old, new = account("alpha", "e1"), account("alpha", "e2")
    assert.is_true(store:acquire_entry(old, clock.now).ok)
    defer_claim_readback(store, backend, old, clock.now)
    assert.is_true(current:acquire_entry(new, clock.now).ok)
    assert.equal("lease_lost", store:acquire_entry(old, clock.now).reason)
    assert.is_false(store:allows_session_actions(old.accountKey, old.entryId, clock.now))
    assert.is_true(mutation(current, new, "valid", clock.now).ok)
  end)

  it("离场回调让出后同入场号已换代，回调余下的补写也被隔离", function()
    local backend, clock = datastore_fixture.new(), { now = 61 }
    local bridge = new_bridge(backend, clock)
    local store = bridge.store
    local old, new = account("alpha"), account("alpha")
    new.ownerId = "new-owner"
    assert.is_true(store:acquire_entry(old, clock.now).ok)
    local result
    bridge:schedule_leave_save({
      accountKey = old.accountKey, entryId = old.entryId,
      beforeRelease = function()
        clock.now = 106
        assert.equal(2, store:acquire_entry(new, clock.now).epoch)
        result = mutation(store, old, "late-save", clock.now)
        if not result.ok then return profile_store.failure_receipt("late-save", result) end
      end,
    })
    assert.equal("lease_lost", result.reason)
    assert.equal("new-owner", store:get_active_lease("alpha").ownerId)
    assert.equal(0, store:read_account_profile(new).record.testProgress)
  end)

  it("旧认领未确认就过期，迟到的离场请求不得释放复用入场号的新写者", function()
    local backend, clock = datastore_fixture.new(), { now = 61 }
    local store = new_bridge(backend, clock).store
    local old, new = account("alpha"), account("alpha")
    new.ownerId = "new-owner"
    defer_claim_readback(store, backend, old, clock.now)
    clock.now = 106
    assert.equal(2, store:acquire_entry(new, clock.now).epoch)
    local task = store:register_leave_save_task(old, clock.now)
    local result = store:run_leave_save_task(task.taskKey, clock.now)
    assert.equal("lease_lost", result.reason)
    assert.equal(0, store:pending_acquire_count())
    assert.equal(0, #store:list_unresolved_saves())
    assert.is_true(mutation(store, new, "current", clock.now).ok)
    assert.equal("new-owner", store:read_account_profile(new).record.lease.ownerId)
  end)

  it("续租冲突期间同账号换代，旧写者的迟到重试不能再消耗新租约额度", function()
    local backend, clock = datastore_fixture.new(), { now = 61 }
    local store = new_bridge(backend, clock).store
    local old, new = account("alpha", "old"), account("alpha", "new")
    new.ownerId = "new-owner"
    assert.is_true(store:acquire_entry(old, clock.now).ok)
    clock.now = 93
    backend:queue_update_fault("alpha", {
      kind = "version_conflict",
      onConflictMutate = function()
        clock.now = 106
        assert.equal(2, store:acquire_entry(new, clock.now).epoch)
      end,
    })
    local late = store:renew_lease("alpha", old.entryId, clock.now)
    assert.equal("lease_lost", late.reason)
    assert.equal(3, store.governor:snapshot().quota.writesUsed)
    assert.is_true(mutation(store, new, "current", clock.now).ok)
  end)

  it("同一账号连续两次认领丢回包时，各自按原入场核对", function()
    local backend, clock = datastore_fixture.new(), { now = 61 }
    local store = new_bridge(backend, clock).store
    local old, new = account("alpha", "e1"), account("alpha", "e2")
    defer_claim_readback(store, backend, old, clock.now)
    defer_claim_readback(store, backend, new, clock.now)
    local calls = #backend.calls
    assert.equal("lease_lost", store:acquire_entry(old, clock.now).reason)
    assert.is_true(store:acquire_entry(new, clock.now).recoveredFromUnknown)
    assert.equal(calls + 2, #backend.calls)
    assert.equal("e2", store:get_active_lease("alpha").entryId)
  end)

  it("认领延期回读前写余额已用尽时，不能激活无首续租写额度的租约", function()
    local backend, clock = datastore_fixture.new(), { now = 59 }
    local store = new_bridge(backend, clock, { writeQuotaPerWindow = 2 }).store
    local alpha, beta = account("alpha"), account("beta")
    assert.is_true(store:acquire_entry(beta, clock.now).ok)
    local leaving = store:register_leave_save_task(beta, clock.now)
    clock.now = 61
    defer_claim_readback(store, backend, alpha, clock.now)
    assert.is_true(store:run_leave_save_task(leaving.taskKey, clock.now).ok)
    local retry = store:acquire_entry(alpha, clock.now)
    assert.is_false(retry.allowSpawn)
    assert.equal("write_quota", retry.admissionReason)
    assert.equal(120, retry.retryAtSeconds)
    assert.is_nil(store:get_active_lease("alpha"))
  end)

  it("注入持久档默认遵守场景配额，本地快照与显式关闭按配置处理", function()
    local clock = { now = 61 }
    local store = new_bridge(datastore_fixture.new(), clock).store
    local alpha = account("alpha")
    for _ = 1, 60 do assert.is_true(store:read_account_profile(alpha).ok) end
    assert.equal("read_quota", store:read_account_profile(alpha).admissionReason)
    local localBridge = new_bridge(datastore_fixture.new({ persistent = false }), clock)
    assert.is_nil(localBridge.store.governor:snapshot().quota)
    local disabled = new_bridge(datastore_fixture.new(), clock, { scenePlayerQuota = false })
    assert.is_nil(disabled.store.governor:snapshot().quota)
  end)

  it("显式读和认领预读保留真实准入拒因及等待时刻", function()
    local backend, clock = datastore_fixture.new(), { now = 101 }
    local store = new_bridge(backend, clock, { readQuotaPerWindow = 1 }).store
    local alpha = account("alpha")
    assert.is_true(store:read_account_profile(alpha).ok)
    for _, result in ipairs({ store:read_account_profile(alpha), store:acquire_entry(alpha, clock.now) }) do
      assert.equal("read_quota", result.admissionReason)
      assert.equal("read_not_dispatched", result.error)
      assert.is_true(result.notDispatched)
      assert.is_false(result.throttled)
      assert.is_true(result.queued)
      assert.equal(120, result.retryAtSeconds)
    end
    assert.equal(1, #backend.calls)
  end)

  it("续租落盘后跨过本窗最后一个周期才回包，下一笔续租的读写保留始终有效", function()
    for _, sentAt in ipairs({ 61, 87.99 }) do
      local clock = { now = sentAt - 32 }
      local store = new_bridge(datastore_fixture.new(), clock).store
      store.governor:set_scene_player_count(1)
      local alpha, beta = account("alpha"), account("beta")
      assert.is_true(store:acquire_entry(alpha, clock.now).ok)
      clock.now = sentAt
      for _ = 1, 98 do assert.is_true(store:read_account_profile(beta).ok) end
      local update = store.storage.update
      store.storage.update = function(...)
        store.storage.update = update
        local record, info = update(...)
        coroutine.yield("committed")
        return record, info
      end
      local flight = coroutine.create(function() return store:tick_renewals(clock.now)[1] end)
      assert.equal("committed", select(2, coroutine.resume(flight)))
      assert.equal(1, store.governor:snapshot().quota.reserved)
      clock.now = 88.01
      assert.equal(1, store.governor:snapshot().quota.reserved)
      assert.equal("read_quota", store:read_account_profile(beta).admissionReason)
      local resumed, first = coroutine.resume(flight)
      assert.is_true(resumed)
      assert.is_true(first.ok)
      clock.now = sentAt + 32
      assert.is_true(store:tick_renewals(clock.now)[1].ok)
      local quota = store.governor:snapshot().quota
      assert.equal(100, quota.readsUsed)
      assert.equal(2, quota.writesUsed)
      assert.is_true(store:allows_session_actions("alpha", alpha.entryId, sentAt + 45))
    end
  end)

  it("离场登记后仅余在场船的续租份额，迟到的续租不得挤占", function()
    local clock = { now = 59 }
    local store = new_bridge(datastore_fixture.new(), clock, { readQuotaPerWindow = 4 }).store
    local leaving, sailing = account("alpha"), account("beta")
    assert.is_true(store:acquire_entry(leaving, clock.now).ok)
    assert.is_true(store:acquire_entry(sailing, clock.now).ok)
    clock.now = 99
    store:register_leave_save_task(leaving, clock.now)
    for _ = 1, 3 do assert.is_true(store:read_account_profile(sailing).ok) end
    assert.equal(1, store.governor:snapshot().quota.reserved)
    local late = store:renew_lease("alpha", leaving.entryId, clock.now)
    assert.equal("read_quota", late.admissionReason)
    assert.is_true(store:renew_lease("beta", sailing.entryId, clock.now).ok)
    assert.is_true(store:allows_session_actions("beta", sailing.entryId, 104))
  end)

  local function full_renewal_window(fault)
    local backend, clock = datastore_fixture.new(), { now = 59 }
    local store = new_bridge(backend, clock, { scenePlayerQuota = true }).store
    store.governor:set_scene_player_count(1)
    for i = 1, 32 do assert.is_true(store:acquire_entry(account("ship" .. i), clock.now).ok) end
    clock.now = 60
    assert.equal(32, store.governor:snapshot().quota.reserved)
    for _ = 1, 68 do assert.is_true(store:read_account_profile(account("ship1")).ok) end
    local update, uncertain = store.storage.update, nil
    store.storage.update = function(key, transform)
      if not uncertain then
        uncertain = key
        backend:queue_update_fault(key, fault)
      end
      return update(key, transform)
    end
    local outcomes = {}
    local function tick(now)
      clock.now = now
      store:tick_renewals(now, function(key, _, renew)
        outcomes[key] = renew(now)
      end)
    end
    for now = 91, 104 do tick(now) end
    return store, outcomes, uncertain, tick
  end

  for _, fault in ipairs({
    { kind = "before_transform_error", code = 311, message = "rejected", retryAfterSeconds = 2 },
    { kind = "before_transform_error" },
    { kind = "version_conflict" },
  }) do
    it("32 舰挤满普通读后首笔续租失败，其余 31 舰各自续租一次 " .. (fault.code or fault.kind), function()
      local store, outcomes, failed = full_renewal_window(fault)
      local quota = store.governor:snapshot().quota
      assert.equal(100, quota.readsUsed)
      assert.equal(32, quota.writesUsed)
      assert.equal(31, quota.activeLeaseCount)
      assert.equal("lease_expired", outcomes[failed].reason)
      for i = 1, 32 do
        local key = "ship" .. i
        assert.equal(key ~= failed, store:allows_session_actions(key, account(key).entryId, 104), key)
      end
    end)
  end

  it("32 舰挤满普通读后一笔续租丢回包，额外核对等到下窗，其他 31 舰如期续租", function()
    local store, outcomes, uncertain, tick = full_renewal_window({ kind = "unknown_after_commit" })
    local snapshot = store.governor:snapshot()
    assert.equal(32, snapshot.quota.writesUsed)
    assert.equal(100, snapshot.quota.readsUsed)
    assert.equal(32, snapshot.quota.activeLeaseCount)
    assert.is_true(outcomes[uncertain].readbackDeferred)
    assert.equal(120, outcomes[uncertain].retryAtSeconds)
    for i = 1, 32 do
      local key = "ship" .. i
      if key ~= uncertain then assert.is_true(outcomes[key].ok, key) end
    end
    tick(120)
    assert.is_true(outcomes[uncertain].recoveredFromUnknown)
    assert.equal(1, store.governor:snapshot().quota.readsUsed)
    assert.equal(0, store.governor:snapshot().quota.writesUsed)
    assert.is_true(store:allows_session_actions(uncertain, account(uncertain).entryId, 120))
  end)

  it("普通业务自报续租优先级不能动用最后一份续租保留", function()
    local clock = { now = 1 }
    local store = new_bridge(datastore_fixture.new(), clock, { readQuotaPerWindow = 3 }).store
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, clock.now).ok)
    local denied = store:apply_account_mutation({
      accountKey = "alpha", entryId = alpha.entryId, opId = "business", mutator = progress(),
      priority = datastore_governor.PRIORITY.RENEWAL, renewLease = false,
    }, clock.now)
    assert.equal("read_quota", denied.admissionReason)
    assert.is_true(denied.notDispatched)
    clock.now = 33
    assert.is_true(store:tick_renewals(clock.now)[1].ok)
    assert.equal(0, store:get_active_lease("alpha").profile.testProgress)
  end)

  it("在途认领与未知认领回读共享首续租保留，失败退还临时保留", function()
    local backend, clock = datastore_fixture.new(), { now = 1 }
    local store = new_bridge(backend, clock, { scenePlayerQuota = true }).store
    store.governor:set_scene_player_count(1)
    local alpha, beta = account("alpha"), account("beta")
    for _ = 1, 95 do assert.is_true(store:read_account_profile(alpha).ok) end
    local update = store.storage.update
    store.storage.update = function(key, transform)
      if key == "alpha" then coroutine.yield("claiming") end
      return update(key, transform)
    end
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit" })
    local pending = coroutine.create(function() return store:acquire_entry(alpha, clock.now) end)
    local started, marker = coroutine.resume(pending)
    assert.is_true(started)
    assert.equal("claiming", marker)
    assert.equal("read_quota", store:acquire_entry(beta, clock.now).admissionReason)
    assert.equal(1, store.governor:snapshot().quota.reserved)
    assert.is_true(store:read_account_profile(beta).ok)
    local resumed, result = coroutine.resume(pending)
    assert.is_true(resumed)
    assert.is_false(result.allowSpawn)
    assert.is_true(result.readbackDeferred)
    assert.equal(0, store.governor:snapshot().quota.reserved)
    assert.is_false(store:acquire_entry(alpha, clock.now).allowSpawn)
    assert.equal(99, store.governor:snapshot().quota.readsUsed)
    clock.now = 60
    store.storage.update = update
    assert.is_true(store:acquire_entry(alpha, clock.now).ok)
  end)

  it("认领前预留本窗首续租，剩两读或一写时等待，剩三读两写时可出船", function()
    for _, limits in ipairs({ { 98, 100, "read_quota" }, { 97, 1, "write_quota" }, { 97, 2 } }) do
      local backend, clock = datastore_fixture.new(), { now = 1 }
      local store = new_bridge(backend, clock, { scenePlayerQuota = true, writeQuotaPerWindow = limits[2] }).store
      store.governor:set_scene_player_count(1)
      local alpha = account("alpha")
      for _ = 1, limits[1] do assert.is_true(store:read_account_profile(alpha).ok) end
      local claim = store:acquire_entry(alpha, clock.now)
      if limits[3] then
        assert.is_false(claim.allowSpawn)
        assert.equal(limits[3], claim.admissionReason)
        assert.equal(60, claim.retryAtSeconds)
        assert.equal(0, store.governor:snapshot().quota.reserved)
        assert.equal(0, store.governor:snapshot().quota.writesUsed)
      else
        assert.is_true(claim.allowSpawn)
        assert.equal(1, store.governor:snapshot().quota.reserved)
        clock.now = 33
        assert.is_true(store:tick_renewals(clock.now)[1].ok)
        assert.equal(100, store.governor:snapshot().quota.readsUsed)
        assert.is_true(store:allows_session_actions("alpha", alpha.entryId, 46))
      end
    end
  end)

  it("旧操作未提交时，权威回读发现换入场立即撤销旧写者资格", function()
    local backend, clock = datastore_fixture.new(), { now = 100 }
    local oldStore = new_bridge(backend, clock, { scenePlayerQuota = true }).store
    local current = new_bridge(backend, clock).store
    local old, new = account("alpha", "e1"), account("alpha", "e2")
    oldStore.governor:set_scene_player_count(1)
    assert.is_true(oldStore:acquire_entry(old, clock.now).ok)
    for _ = 1, 96 do assert.is_true(oldStore:read_account_profile(old).ok) end
    local get = oldStore.storage.get
    oldStore.storage.get = function(...)
      assert.is_true(current:acquire_entry(new, clock.now).ok)
      return get(...)
    end
    backend:queue_update_fault("alpha", { kind = "unknown_not_committed" })
    local denied = mutation(oldStore, old, "late", clock.now)
    assert.equal("lease_lost", denied.reason)
    assert.is_false(oldStore:allows_session_actions("alpha", "e1", clock.now))
    assert.is_false(denied.recoveredCommittedOp == true)
    assert.equal(100, oldStore.governor:snapshot().quota.readsUsed)
    assert.is_true(mutation(current, new, "next", clock.now).ok)
  end)

  it("桥接层离场补写重试前校验登记时的写者代次", function()
    local backend, clock = datastore_fixture.new(), { now = 61 }
    local bridge = new_bridge(backend, clock)
    local store = bridge.store
    local old, new = account("alpha"), account("alpha")
    new.ownerId = "new-owner"
    assert.is_true(store:acquire_entry(old, clock.now).ok)
    local calls, result = 0
    bridge.taskService.Wait = function(_, delay)
      clock.now = clock.now + delay
      assert.equal(2, store:acquire_entry(new, clock.now).epoch)
    end
    bridge:schedule_leave_save({
      accountKey = old.accountKey, entryId = old.entryId,
      beforeRelease = function(now)
        calls = calls + 1
        if calls == 1 then return { opId = "save", retryAfterSeconds = 45 } end
        mutation(store, old, "save", now)
      end,
    }, function(saved) result = saved end)
    assert.equal(1, calls)
    assert.is_false(result.ok)
    assert.equal("lease_lost", result.reason)
    assert.equal(2, store:get_active_lease("alpha").epoch)
    assert.equal(0, store:read_account_profile(new).record.testProgress)
  end)

  it("同入场号换代后，登记过的旧离场任务不能补写、释放或清除新租约", function()
    for _, timedOut in ipairs({ false, true }) do
      local backend, clock = datastore_fixture.new(), { now = 61 }
      local store = new_bridge(backend, clock).store
      local old, new = account("alpha"), account("alpha")
      new.ownerId = "new-owner"
      assert.equal(1, store:acquire_entry(old, clock.now).epoch)
      local params = release_params(old, "old-final")
      params.finalMutator = progress(999)
      local task = store:register_leave_save_task(params, clock.now)
      clock.now = 106
      assert.equal(2, store:acquire_entry(new, clock.now).epoch)
      local failure = timedOut and { reason = "leave_write_timeout" } or nil
      local result = store:run_leave_save_task(task.taskKey, clock.now, failure)
      assert.is_false(result.ok)
      assert.equal(2, store:get_active_lease("alpha").epoch)
      local remote = store:read_account_profile(new).record
      assert.equal("new-owner", remote.lease.ownerId)
      assert.equal(0, remote.testProgress)
      assert.is_true(mutation(store, new, "current", clock.now).ok)
    end
  end)

  it("认领成功回包迟到时按响应时钟拒绝出船，重试先核对新代次", function()
    local backend, clock = datastore_fixture.new(), { now = 61 }
    local previous = new_bridge(backend, clock).store
    local current = new_bridge(backend, clock).store
    local old, new = account("alpha", "e1"), account("alpha", "e2")
    new.ownerId = "new-owner"
    local update = previous.storage.update
    previous.storage.update = function(...)
      local record, info = update(...)
      clock.now = 110
      assert.equal(2, current:acquire_entry(new, clock.now).epoch)
      return record, info
    end
    local late = previous:acquire_entry(old, clock.now)
    assert.is_false(late.allowSpawn)
    assert.equal("recovering", late.state)
    assert.is_true(late.retryable)
    assert.is_nil(previous:get_active_lease("alpha"))
    local before = #backend.calls
    assert.equal("lease_lost", previous:acquire_entry(old, clock.now).reason)
    assert.equal(before + 1, #backend.calls)
    assert.equal("get", backend.calls[#backend.calls].op)
    assert.is_true(mutation(current, new, "new-progress", clock.now).ok)
  end)

  it("认领变换前遇 311，迟到重试沿用首笔修订并让位给同持有者的新入场", function()
    for _, sharedStore in ipairs({ true, false }) do
      local backend, clock = datastore_fixture.new(), { now = 118 }
      local previous = new_bridge(backend, clock).store
      local current = sharedStore and previous or new_bridge(backend, clock).store
      local old, new = account("alpha", "e1"), account("alpha", "e2")
      backend:queue_update_fault("alpha", {
        kind = "before_transform_error", code = 311, message = "rejected", retryAfterSeconds = 2,
      })
      local first = previous:acquire_entry(old, clock.now)
      assert.is_false(first.transformRan)
      assert.is_false(first.readbackRequired)
      assert.equal(120, first.retryAtSeconds)
      assert.equal(2, #backend.calls)
      clock.now = 120
      assert.is_true(current:acquire_entry(new, clock.now).ok)
      clock.now = 121
      local late = previous:acquire_entry(old, clock.now)
      assert.is_false(late.allowSpawn)
      assert.equal("lease_lost", late.reason)
      assert.is_false(mutation(previous, old, "obsolete", clock.now).ok)
      assert.is_true(mutation(current, new, "latest", clock.now).ok)
      assert.equal("e2", current:read_account_profile(new).record.lease.entryId)
    end
  end)

  it("旧认领丢回包后重试不能夺回同持有者的新入场", function()
    local backend, clock = datastore_fixture.new(), { now = 61 }
    local previous = new_bridge(backend, clock).store
    local current = new_bridge(backend, clock).store
    local old, new = account("alpha", "e1"), account("alpha", "e2")
    defer_claim_readback(previous, backend, old, clock.now)
    assert.is_true(current:acquire_entry(new, clock.now).ok)
    local late = previous:acquire_entry(old, clock.now)
    assert.is_false(late.allowSpawn)
    assert.equal("lease_lost", late.reason)
    assert.is_false(mutation(previous, old, "obsolete", clock.now).ok)
    assert.is_true(mutation(current, new, "latest", clock.now).ok)
    assert.equal("e2", current:read_account_profile(new).record.lease.entryId)
  end)

  it("A 冷却边界只由单次准入决定，到期探测完成后释放票据", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "boundary"),
      isolation = isolation(),
      nowClock = function() return now end,
      leaseTtlSeconds = 45,
    })
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, now).ok)
    backend:queue_update_fault("alpha", {
      kind = "before_transform_error",
      code = 311,
      message = "read throttled",
      retryAfterSeconds = 7,
    })
    local throttled = mutation(store, alpha, "throttle", now)
    assert.is_true(throttled.throttled)
    assert.are.equal(107, throttled.retryAtSeconds)

    now = 106.99
    local calls = #backend.calls
    local beforeBoundary = mutation(store, alpha, "before-boundary", now)
    assert.is_true(beforeBoundary.notDispatched)
    assert.is_true(math.abs(beforeBoundary.retryAfterSeconds - 0.01) < 1e-9)
    assert.are.equal(calls, #backend.calls)

    now = 107
    local atBoundary = mutation(store, alpha, "at-boundary", now)
    assert.is_true(atBoundary.ok)
    assert.are.equal(calls + 1, #backend.calls)
    local snapshot = store.governor:snapshot(now)
    assert.are.equal(0, snapshot.inFlight)
    assert.is_false(snapshot.probePending)
    assert.is_false(snapshot.coolingDown)
  end)

  it("A 无结构化 retry-after 的 311 等到固定窗重置，结构化回执与无窗退避保持原语义", function()
    local clock = { now = 100 }
    local timed = datastore_governor.new({
      throttleWindowSeconds = 60,
      nowClock = function() return clock.now end,
    })
    local function throttle_at(nowSeconds, retryAfterSeconds)
      clock.now = nowSeconds
      local ticket = assert(timed:acquire({ kind = "update", nowSeconds = nowSeconds }))
      return timed:complete(ticket, {
        throttled = true,
        retryAfterSeconds = retryAfterSeconds,
        nowSeconds = nowSeconds,
      })
    end

    local first = throttle_at(100)
    assert.are.equal(120, first.deadlineSeconds)
    assert.are.equal(20, first.retryAfterSeconds)
    local early, denied = timed:acquire({ kind = "update", nowSeconds = 119.99 })
    assert.is_nil(early)
    assert.is_true(denied.notDispatched)
    assert.are.equal("cooldown", denied.reason)
    assert.is_true(math.abs(denied.retryAfterSeconds - 0.01) < 1e-9)
    assert.are.equal(180, throttle_at(120).deadlineSeconds)
    assert.are.equal(240, throttle_at(180).deadlineSeconds)

    local structuredGovernor = datastore_governor.new({ throttleWindowSeconds = 60 })
    local structuredTicket = assert(structuredGovernor:acquire({ kind = "update", nowSeconds = 100 }))
    local structured = structuredGovernor:complete(structuredTicket, {
      throttled = true, retryAfterSeconds = 7, nowSeconds = 100,
    })
    assert.are.equal(107, structured.deadlineSeconds)
    assert.are.equal(7, structured.retryAfterSeconds)

    local legacy = datastore_governor.new({})
    local legacyDeadlines = {}
    for index, nowSeconds in ipairs({ 100, 102, 106 }) do
      local ticket = assert(legacy:acquire({ kind = "update", nowSeconds = nowSeconds }))
      legacyDeadlines[index] = legacy:complete(ticket, {
        throttled = true, nowSeconds = nowSeconds,
      }).deadlineSeconds
    end
    assert.are.same({ 102, 106, 114 }, legacyDeadlines)
  end)

  it("A 真实宿主桥默认按 60 秒固定窗对齐，显式关闭时不启用窗界", function()
    local defaultBridge = new_bridge(datastore_fixture.new(), { now = 100 })
    assert.are.equal(60, defaultBridge.store.governor:snapshot(100).throttleWindowSeconds)
    local disabledBridge = new_bridge(datastore_fixture.new(), { now = 100 }, {
      throttleWindowSeconds = 0,
    })
    assert.is_nil(disabledBridge.store.governor:snapshot(100).throttleWindowSeconds)
  end)

  it("B 写明已提交或未提交的丢回包，回读被普通并发槽拒绝后下一次先回读再决定", function()
    for _, committed in ipairs({ true, false }) do
      local backend = datastore_fixture.new()
      local now = 100
      local storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "mutation-readback")
      local store
      store = profile_store.new({
        storage = storage,
        isolation = isolation(),
        nowClock = function() return now end,
        leaseTtlSeconds = 45,
      })
      local alpha = account("alpha")
      assert.is_true(store:acquire_entry(alpha, now).ok)
      local update = storage.update
      local arm, held = false, {}
      storage.update = function(key, transform)
        if arm and key == alpha.accountKey then
          arm = false
          held[#held + 1] = assert(store.governor:acquire({
            kind = "update", priority = datastore_governor.PRIORITY.BUSINESS, nowSeconds = now,
          }))
          held[#held + 1] = assert(store.governor:acquire({
            kind = "update", priority = datastore_governor.PRIORITY.BUSINESS, nowSeconds = now,
          }))
          held[#held + 1] = assert(store.governor:acquire({
            kind = "update", priority = datastore_governor.PRIORITY.RENEWAL, nowSeconds = now,
          }))
        end
        return update(key, transform)
      end
      local opId = committed and "lost-committed" or "lost-uncommitted"
      backend:queue_update_fault("alpha", {
        kind = committed and "unknown_after_commit" or "unknown_not_committed",
        message = "reply_lost",
      })
      arm = true
      local first = mutation(store, alpha, opId, now)
      assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, first.status)
      assert.is_true(first.transformRan)
      assert.is_true(first.readbackRequired)
      assert.is_true(first.readbackDeferred)
      assert.is_false(first.notDispatched == true)
      assert.is_true(first.sharedRetryAfterSeconds > 0)
      local callsAfterFirst = #backend.calls

      local blocked = mutation(store, alpha, opId, now + first.sharedRetryAfterSeconds - 0.0001)
      assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, blocked.status)
      assert.is_true(blocked.notDispatched)
      assert.is_true(blocked.queued)
      assert.are.equal(opId, blocked.opId)
      assert.is_true(blocked.readbackRequired)
      assert.is_true(blocked.readbackDeferred)
      assert.is_true(blocked.retryAfterSeconds > 0)
      assert.are.equal(callsAfterFirst, #backend.calls, "准入拒绝不得跳过回读直接再次写入")

      for _, ticket in ipairs(held) do store.governor:complete(ticket, { ok = true, nowSeconds = now }) end
      now = now + first.sharedRetryAfterSeconds
      local callsBeforeResume = #backend.calls
      local resumed = mutation(store, alpha, opId, now)
      assert.are.equal(profile_schema.COMMIT_STATUS.COMMITTED, resumed.status)
      assert.is_true(resumed.ok)
      assert.are.equal(opId, resumed.opId)
      assert.are.equal(1, resumed.profile.testProgress)
      assert.are.equal(callsBeforeResume + (committed and 1 or 2), #backend.calls)
      assert.are.equal("get", backend.calls[callsBeforeResume + 1].op)
      assert.is_false(backend.calls[callsBeforeResume + 1].useCache)
      assert.is_true(backend.calls[callsBeforeResume + 1].withKeyInfo)
      if committed then
        assert.is_true(resumed.recoveredFromUnknown)
        assert.is_false(backend.calls[#backend.calls].op == "update")
      else
        assert.is_true(resumed.retriedAfterReconcile)
        assert.are.equal("update", backend.calls[#backend.calls].op)
        assert.are.equal("committed", backend.calls[#backend.calls].outcome)
      end
    end
  end)

  it("B 入场建档丢回包且回读被并发槽拒绝，下一次先读回自有租约而不重复写", function()
    local backend = datastore_fixture.new()
    local now = 100
    local storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "claim-readback")
    local store
    store = profile_store.new({
      storage = storage,
      isolation = isolation(),
      nowClock = function() return now end,
      leaseTtlSeconds = 45,
    })
    local alpha = account("alpha")
    local update = storage.update
    local arm, held = false, {}
    storage.update = function(key, transform)
      if arm and key == alpha.accountKey then
        arm = false
        held[#held + 1] = assert(store.governor:acquire({
          kind = "update", priority = datastore_governor.PRIORITY.BUSINESS, nowSeconds = now,
        }))
        held[#held + 1] = assert(store.governor:acquire({
          kind = "update", priority = datastore_governor.PRIORITY.BUSINESS, nowSeconds = now,
        }))
        held[#held + 1] = assert(store.governor:acquire({
          kind = "update", priority = datastore_governor.PRIORITY.RENEWAL, nowSeconds = now,
        }))
      end
      return update(key, transform)
    end
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "claim_reply_lost" })
    arm = true
    local first = store:acquire_entry(alpha, now)
    assert.is_false(first.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, first.status)
    assert.is_true(first.readbackRequired)
    assert.is_true(first.readbackDeferred)
    assert.is_true(first.sharedRetryAfterSeconds > 0)
    local callsAfterFirst = #backend.calls

    local blocked = store:acquire_entry(alpha, now + first.sharedRetryAfterSeconds - 0.0001)
    assert.is_false(blocked.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, blocked.status)
    assert.is_true(blocked.notDispatched)
    assert.is_true(blocked.readbackRequired)
    assert.is_true(blocked.readbackDeferred)
    assert.is_true(blocked.retryAfterSeconds > 0)
    assert.are.equal(callsAfterFirst, #backend.calls)

    for _, ticket in ipairs(held) do store.governor:complete(ticket, { ok = true, nowSeconds = now }) end
    now = now + first.sharedRetryAfterSeconds
    local callsBeforeResume = #backend.calls
    local resumed = store:acquire_entry(alpha, now)
    assert.is_true(resumed.ok)
    assert.is_true(resumed.recoveredFromUnknown)
    assert.is_true(resumed.createdNew)
    assert.is_table(resumed.keyInfo)
    assert.are.equal(1, resumed.epoch)
    assert.are.equal(callsBeforeResume + 1, #backend.calls)
    assert.are.equal("get", backend.calls[#backend.calls].op)
    assert.is_false(backend.calls[#backend.calls].useCache)
  end)

  it("D 未确认续租的最晚到期先于共享冷却，到期立即清除旧租约", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "renew-expiry"),
      isolation = isolation(),
      nowClock = function() return now end,
      leaseTtlSeconds = 45,
    })
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, now).ok)
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "renew_reply_lost" })
    backend:queue_get_fault("alpha", { code = 311, message = "311 NormalReadSpaceThrottle", retryAfterSeconds = 90 })
    now = 140
    local uncertain = store:renew_lease("alpha", alpha.entryId, now)
    assert.is_false(uncertain.ok)
    assert.is_true(uncertain.leaseUnconfirmed)
    assert.is_not_nil(store:get_active_lease("alpha"))
    local calls = #backend.calls
    now = 145
    local atLocalExpiry = store:renew_lease("alpha", alpha.entryId, now)
    assert.is_false(atLocalExpiry.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, atLocalExpiry.status)
    assert.is_true(atLocalExpiry.leaseUnconfirmed)
    assert.is_not_nil(store:get_active_lease("alpha"))
    assert.are.equal(calls, #backend.calls)
    now = 186
    local expiredResults = store:tick_renewals(now)
    assert.are.equal(1, #expiredResults)
    local expired = expiredResults[1]
    assert.are.equal(profile_schema.COMMIT_STATUS.CANCELLED, expired.status)
    assert.are.equal(profile_schema.CANCEL_REASON.LEASE_EXPIRED, expired.reason)
    assert.is_nil(store:get_active_lease("alpha"))
    assert.are.equal(calls, #backend.calls, "最晚到期后即使仍在冷却也必须先失权且零派发")
  end)

  it("E 最终补写丢回包且回读遇 311 后新服接管，旧服保留未决而不覆盖新主档", function()
    for _, committed in ipairs({ true, false }) do
      local backend = datastore_fixture.new()
      local now = 100
      local old = profile_store.new({
        storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "old-server"),
        isolation = isolation(),
        nowClock = function() return now end,
        leaseTtlSeconds = 30,
      })
      local alpha = account("alpha", "old-entry")
      assert.is_true(old:acquire_entry(alpha, now).ok)
      local oldUpdatesBeforeSave = 0
      for _, call in ipairs(backend.calls) do
        if call.op == "update" and call.writerTag == "old-server" then oldUpdatesBeforeSave = oldUpdatesBeforeSave + 1 end
      end
      local task = old:register_leave_save_task({
        accountKey = alpha.accountKey,
        entryId = alpha.entryId,
        actorKind = alpha.actorKind,
        opId = "final-save",
        opType = "leave_save",
        finalMutator = progress(),
      }, now)
      local newer
      backend:queue_update_fault("alpha", {
        kind = committed and "unknown_after_commit" or "unknown_not_committed",
        message = "final_reply_lost",
      })
      backend:queue_get_fault("alpha", { code = 311, message = "rejected", retryAfterSeconds = 5 })
      now = 105
      local result = old:run_leave_save_task(task.taskKey, now, nil, function()
        newer = profile_store.new({
          storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "new-server"),
          isolation = isolation(),
          nowClock = function() return now end,
          leaseTtlSeconds = 30,
        })
        now = 136
        local acquired = newer:acquire_entry({
          accountKey = "alpha", entryId = "new-entry", ownerId = "new-owner",
          actorKind = constants.ACTOR_KINDS.PLAYER,
        }, now)
        assert.is_true(acquired.ok)
        assert.are.equal(2, acquired.epoch)
        return now
      end, { deadlineSeconds = 200 })

      assert.is_not_nil(newer)
      assert.is_false(result.ok)
      assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, result.status)
      assert.are.equal("leave_write_unconfirmed", result.reason)
      assert.is_true(result.unconfirmed)
      assert.are.equal("final-save", result.opId)
      assert.is_true(result.notDispatched)
      local unresolved = old:list_unresolved_saves()
      assert.are.equal(1, #unresolved)
      assert.are.equal("final-save", unresolved[1].opId)
      assert.are.equal("leave_write_unconfirmed", unresolved[1].reason)
      local oldUpdates = 0
      for _, call in ipairs(backend.calls) do
        if call.op == "update" and call.writerTag == "old-server" then oldUpdates = oldUpdates + 1 end
      end
      assert.are.equal(oldUpdatesBeforeSave + 1, oldUpdates, "新服接管后旧写不得再次派发")
      local cold = newer:read_account_profile({ accountKey = "alpha", nowSeconds = now })
      assert.is_true(cold.ok)
      assert.are.equal("new-owner", cold.record.lease.ownerId)
      assert.are.equal(2, cold.record.lease.epoch)
      assert.are.equal(committed, cold.record.processedOps["final-save"] ~= nil)
      assert.are.equal(committed and 1 or 0, cold.record.testProgress)
    end
  end)

  it("E 释放回读与无本地租约回执查询都遵守截止，截止后不派发 Get 也不报成功", function()
    local backend = datastore_fixture.new()
    local now = 100
    local storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "deadline")
    local store = profile_store.new({
      storage = storage,
      isolation = isolation(),
      nowClock = function() return now end,
      leaseTtlSeconds = 45,
    })
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, now).ok)
    local update = storage.update
    storage.update = function(...)
      local ok, value, keyInfo = pcall(update, ...)
      if not ok then
        now = 107
        error(value, 0)
      end
      return value, keyInfo
    end
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "reply_lost" })
    local calls = #backend.calls
    local timedOut = store:release_entry({
      accountKey = alpha.accountKey, entryId = alpha.entryId, ownerId = alpha.ownerId,
      expectedEpoch = 1, requestId = "deadline-release", opId = "deadline-save",
      finalMutator = progress(),
    }, 100, { deadlineSeconds = 106 })
    assert.is_false(timedOut.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, timedOut.status)
    assert.is_true(timedOut.readbackDeferred)
    assert.are.equal("update", backend.calls[#backend.calls].op)
    for index = calls + 1, #backend.calls do
      assert.are_not.equal("get", backend.calls[index].op, "截止后不得再派发释放回读")
    end

    local backend2 = datastore_fixture.new()
    local clock2 = 100
    local store2 = profile_store.new({
      storage = backend2:open_handle("se_cannon100_governor_test", "governor_scope", "receipt"),
      isolation = isolation(),
      nowClock = function() return clock2 end,
      leaseTtlSeconds = 45,
    })
    assert.is_true(store2:acquire_entry(alpha, clock2).ok)
    local params = release_params(alpha, "receipt-release")
    assert.is_true(store2:release_entry(params, 101).ok)
    local calls2 = #backend2.calls
    clock2 = 200
    local afterDeadline = store2:release_entry(params, 200, { deadlineSeconds = 199 })
    assert.is_false(afterDeadline.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, afterDeadline.status)
    assert.is_true(afterDeadline.notDispatched)
    assert.is_true(afterDeadline.timedOut)
    assert.equal("deadline", afterDeadline.admissionReason)
    local admission = store2.governor:snapshot().admission
    assert.equal(1, admission.deniedDeadline)
    assert.equal(0, admission.deniedConcurrency)
    assert.are.equal(calls2, #backend2.calls, "无本地租约的回执查询也必须在截止后停发")
  end)

  it("F 结构化错误码在消息不含数字时也识别读限流、写限流及既有码，retry-after 不截断", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "structured"),
      isolation = isolation(),
      nowClock = function() return now end,
      leaseTtlSeconds = 45,
    })
    backend:queue_get_fault("alpha", { code = 311, message = "rejected", retryAfterSeconds = 72 })
    local readResult = store:read_account_profile({ accountKey = "alpha", nowSeconds = now })
    assert.is_false(readResult.ok)
    assert.is_true(readResult.throttled)
    assert.is_false(readResult.notDispatched == true)
    assert.is_true(math.abs(readResult.retryAfterSeconds - 72) < 1e-9)
    local calls = #backend.calls
    now = 171.999
    local readBlocked = store:read_account_profile({ accountKey = "alpha", nowSeconds = now })
    assert.is_true(readBlocked.notDispatched)
    assert.is_true(readBlocked.throttled)
    assert.are.equal(calls, #backend.calls)

    local updateBackend = datastore_fixture.new()
    local updateNow = 100
    local updateStore = profile_store.new({
      storage = updateBackend:open_handle("se_cannon100_governor_test", "governor_scope", "structured-write"),
      isolation = isolation(),
      nowClock = function() return updateNow end,
      leaseTtlSeconds = 45,
    })
    local beta = account("beta")
    assert.is_true(updateStore:acquire_entry(beta, updateNow).ok)
    updateNow = 105
    updateBackend:queue_update_fault("beta", {
      kind = "before_transform_error", code = 312, message = "rejected", retryAfterSeconds = 72,
    })
    local updateResult = mutation(updateStore, beta, "structured-write", updateNow)
    assert.is_true(updateResult.throttled)
    assert.is_true(updateResult.writeThrottled)
    assert.is_true(math.abs(updateResult.retryAfterSeconds - 72) < 1e-9)
    local updateCalls = #updateBackend.calls
    updateNow = 176.999
    local updateBlocked = mutation(updateStore, beta, "structured-write-blocked", updateNow)
    assert.is_true(updateBlocked.notDispatched)
    assert.is_true(updateBlocked.throttled)
    assert.are.equal(updateCalls, #updateBackend.calls)

    local structuredBackend = datastore_fixture.new()
    local serviceStore = profile_store.new({
      storage = structuredBackend:open_handle("se_cannon100_governor_test", "governor_scope", "structured-service"),
      isolation = isolation(),
      nowClock = function() return 100 end,
      leaseTtlSeconds = 45,
    })
    local gamma = account("gamma")
    assert.is_true(serviceStore:acquire_entry(gamma, 100).ok)
    structuredBackend:queue_update_fault("gamma", {
      kind = "before_transform_error", code = 413, message = "rejected",
    })
    local serviceResult = mutation(serviceStore, gamma, "service-code", 101)
    assert.are.equal("service_not_ready", serviceResult.errorKind)
    assert.are.equal(413, serviceResult.errorCode)
  end)

  it("C 三类离场补写入口透传共享回执，冷却 3.4s 且截止 3.6s 时最终补写仍落盘", function()
    local backend = datastore_fixture.new()
    local clock = { now = 100 }
    local bridge = new_bridge(backend, clock, { shutdownWaitTimeoutSeconds = 3.6 })
    local store = bridge.store
    local alpha = account("alpha", "entry-alpha")
    assert.is_true(store:acquire_entry(alpha, clock.now).ok)
    local seeded = store:apply_account_mutation({
      accountKey = alpha.accountKey, entryId = alpha.entryId, opId = "seed-revival", opType = "test_progress",
      mutator = function(draft)
        draft.revivalSpawn = {
          deathId = "death-1", voyageId = "voyage-1", settlementMode = "safe",
          spawnedConfirmed = false, committedAtSeconds = clock.now,
        }
        return true
      end,
    }, clock.now)
    assert.is_true(seeded.ok)
    local lease = store:get_active_lease("alpha")
    local sharedFailure = {
      ok = false,
      reason = "update_not_dispatched",
      notDispatched = true,
      queued = true,
      retryAfterSeconds = 0.1,
      sharedRetryAfterSeconds = 3.4,
      retryAtSeconds = clock.now + 3.4,
    }
    local fakeLedger = {
      credit_reward = function() return sharedFailure end,
      register_kill_clue = function() return sharedFailure end,
      confirm_revival_spawn = function() return sharedFailure end,
    }
    local progression = { bridge = bridge, ledger = fakeLedger }
    local session = { accountKey = alpha.accountKey, entryId = alpha.entryId }

    local pickupFlow = require("server.host.pickup_flow").new(progression)
    pickupFlow.pending["bottle:1"] = {
      eventType = "pickup", businessId = "bottle:1", accountKey = alpha.accountKey,
      entryId = alpha.entryId, hitOrder = 1, beri = 50,
    }
    local pickupReceipt = pickupFlow:prepare_leave(session)(clock.now)
    local killFlow = require("server.host.kill_coordinator").new(progression)
    killFlow.flows["death-1"] = {
      deathId = "death-1", killerAccountKey = alpha.accountKey, killerEntryId = alpha.entryId,
      killerEpoch = lease.epoch, hitOrder = 2, registered = false, receiptOnly = false,
    }
    local killReceipt = killFlow:prepare_leave(session, killFlow.flows["death-1"])(clock.now)
    local revivalFlow = require("server.host.revival_flow").new(progression)
    revivalFlow.entries[alpha.entryId] = { spawn = { voyageId = "voyage-1" }, confirmAt = 0 }
    local revivalReceipt = revivalFlow:prepare_leave(session)(clock.now)
    for _, receipt in ipairs({ pickupReceipt, killReceipt, revivalReceipt }) do
      assert.is_table(receipt)
      assert.is_true(receipt.notDispatched)
      assert.is_true(receipt.queued)
      assert.are.equal(0.1, receipt.retryAfterSeconds)
      assert.are.equal(3.4, receipt.sharedRetryAfterSeconds)
      assert.are.equal(clock.now + 3.4, receipt.retryAtSeconds)
    end
    assert.are.equal(profile_schema.make_event_op_id("pickup", "bottle:1"), pickupReceipt.opId)
    assert.are.equal("death-1", killReceipt.opId)
    assert.are.equal("voyage-1", revivalReceipt.opId)

    backend:queue_update_fault("alpha", {
      kind = "before_transform_error", code = 311, message = "rejected", retryAfterSeconds = 3.4,
    })
    local pre = mutation(store, alpha, "pre-cooldown", clock.now)
    assert.is_true(pre.throttled)
    local attempts, settled = {}, nil
    local sharedDeadline = clock.now + 3.4
    bridge:schedule_leave_save({
      accountKey = alpha.accountKey, entryId = alpha.entryId, actorKind = alpha.actorKind,
      beforeRelease = function(now)
        attempts[#attempts + 1] = now
        if now < sharedDeadline then
          return profile_store.failure_receipt("final-save", {
            reason = "update_not_dispatched", notDispatched = true, queued = true,
            retryAfterSeconds = 0.1, sharedRetryAfterSeconds = sharedDeadline - now,
            retryAtSeconds = sharedDeadline,
          })
        end
        local result = store:apply_account_mutation({
          accountKey = alpha.accountKey, entryId = alpha.entryId,
          opId = "final-save", opType = "leave_save", mutator = progress(5),
        }, now)
        if not result.ok then return profile_store.failure_receipt("final-save", result) end
      end,
    }, function(result) settled = result end)
    assert.are.equal(2, #attempts)
    assert.are.equal(100, attempts[1])
    assert.are.equal(103.4, attempts[2])
    assert.is_true(clock.now <= 103.6)
    assert.is_true(settled.ok)
    assert.are.equal(0, #store:list_pending_save_tasks())
    assert.are.equal(0, #store:list_unresolved_saves())
    local saved = store:read_account_profile({ accountKey = "alpha", nowSeconds = clock.now }).record
    assert.are.equal(5, saved.testProgress)
    assert.is_nil(saved.lease.ownerId)
  end)

  it("C 普通离场终写覆盖一个完整固定窗，关服排空仍受关服截止硬限", function()
    local backend = datastore_fixture.new()
    local clock = { now = 100 }
    local bridge = new_bridge(backend, clock, { shutdownWaitTimeoutSeconds = 5 })
    local store = bridge.store
    local alpha = account("alpha", "entry-alpha")
    assert.is_true(store:acquire_entry(alpha, clock.now).ok)
    backend:queue_update_fault("alpha", {
      kind = "before_transform_error", code = 311, message = "read throttled",
    })
    local throttled = mutation(store, alpha, "prime-window", clock.now)
    assert.is_true(throttled.throttled)
    assert.are.equal(120, throttled.retryAtSeconds)

    local attempts, settled = {}, nil
    bridge:schedule_leave_save({
      accountKey = alpha.accountKey, entryId = alpha.entryId, actorKind = alpha.actorKind,
      beforeRelease = function(now)
        attempts[#attempts + 1] = now
        local result = store:apply_account_mutation({
          accountKey = alpha.accountKey, entryId = alpha.entryId,
          opId = "final-save", opType = "leave_save", mutator = progress(5),
        }, now)
        if not result.ok then return profile_store.failure_receipt("final-save", result) end
      end,
    }, function(result) settled = result end)
    assert.are.same({ 100, 120 }, attempts)
    assert.is_true(settled.ok)
    assert.are.equal(0, #store:list_pending_save_tasks())
    assert.are.equal(0, #store:list_unresolved_saves())
    local saved = backend:peek_raw("se_cannon100_governor_test", "governor_scope", "alpha")
    assert.are.equal(5, saved.testProgress)
    assert.is_nil(saved.lease.ownerId)

    local closingBridge = new_bridge(datastore_fixture.new(), { now = 100 }, {
      shutdownWaitTimeoutSeconds = 5,
    })
    local beta = account("beta", "entry-beta")
    assert.is_true(closingBridge.store:acquire_entry(beta, 100).ok)
    closingBridge.closeDeadline = 105
    local task = closingBridge:schedule_leave_save({
      accountKey = beta.accountKey, entryId = beta.entryId, actorKind = beta.actorKind,
    })
    assert.are.equal(105, task.deadline)
  end)

  it("G 普通读先占恢复探测时高优先级补写与释放仍获保留容量，普通业务不得抢占", function()
    local backend = datastore_fixture.new()
    local clock = { now = 100 }
    local bridge = new_bridge(backend, clock)
    local store = bridge.store
    local alpha = account("alpha", "entry-alpha")
    assert.is_true(store:acquire_entry(alpha, clock.now).ok)
    backend:queue_update_fault("alpha", {
      kind = "before_transform_error", code = 311, message = "rejected", retryAfterSeconds = 3.4,
    })
    assert.is_true(mutation(store, alpha, "pre-cooldown", clock.now).throttled)
    clock.now = 103.4
    local storage = store.storage
    local originalGet = storage.get
    local armed = true
    local blocked, leaveWrite, releaseOutcome
    storage.get = function(key, options)
      if armed and key == alpha.accountKey then
        armed = false
        local snapshot = store.governor:snapshot(clock.now)
        assert.are.equal(1, snapshot.inFlight)
        assert.is_true(snapshot.probePending)
        blocked = mutation(store, alpha, "ordinary-during-probe", clock.now)
        assert.is_true(blocked.notDispatched)
        assert.are.equal("probe_in_progress", blocked.admissionReason)
        assert.is_true(blocked.queued)
        assert.are.equal(1, store.governor:snapshot(clock.now).inFlight, "普通业务不得抢占探测名额")
        leaveWrite = store:with_leave_write(alpha.accountKey, function()
          return mutation(store, alpha, "leave-priority", clock.now)
        end)
        assert.is_true(leaveWrite.ok)
        releaseOutcome = store:release_entry(
          release_params(alpha, "release-during-probe"), clock.now, { deadlineSeconds = clock.now + 0.2 }
        )
      end
      return originalGet(key, options)
    end
    local probeRead = store:read_account_profile({ accountKey = alpha.accountKey, nowSeconds = clock.now })
    storage.get = originalGet
    assert.is_true(probeRead.ok)
    assert.is_true(probeRead.record.testProgress >= 1)
    assert.is_true(releaseOutcome.ok, "高优先级释放应在截止内完成")
    assert.is_true(clock.now <= 103.6)
    assert.is_nil(store:get_active_lease("alpha"))
    local snapshot = store.governor:snapshot(clock.now)
    assert.are.equal(0, snapshot.inFlight)
    assert.is_false(snapshot.probePending)
    assert.are.equal(2, snapshot.recoveryLimit)
    assert.is_true(snapshot.admission.deniedProbeInProgress >= 1)
  end)

  it("A 单次准入跨越冷却末尾，响应时钟前进到 107 后不遗留探测票", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "single-sample"),
      isolation = isolation(),
      nowClock = function() return now end,
      leaseTtlSeconds = 45,
    })
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, now).ok)
    backend:queue_update_fault("alpha", {
      kind = "before_transform_error", code = 311, message = "rejected", retryAfterSeconds = 6.99,
    })
    assert.is_true(mutation(store, alpha, "arm-probe", now).throttled)
    now = 106.99
    local originalGet = store.storage.get
    local crossed = false
    store.storage.get = function(...)
      local values = table.pack(originalGet(...))
      if not crossed then
        crossed = true
        now = 107
      end
      return table.unpack(values, 1, values.n)
    end
    assert.is_true(store:read_account_profile({ accountKey = "alpha", nowSeconds = now }).ok)
    assert.is_true(crossed)
    local snapshot = store.governor:snapshot(now)
    assert.are.equal(0, snapshot.inFlight)
    assert.is_false(snapshot.probePending)
    assert.is_false(snapshot.coolingDown)
  end)

  it("B 不同操作不复用上一笔待核对收益回执，确认旧操作后仍提交当前操作", function()
    for _, useEvent in ipairs({ false, true }) do
      local backend = datastore_fixture.new()
      local now = 100
      local store = profile_store.new({
        storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "cross-op"),
        isolation = isolation(),
        nowClock = function() return now end,
        leaseTtlSeconds = 45,
      })
      local alpha = account("alpha")
      assert.is_true(store:acquire_entry(alpha, now).ok)
      local function commit(id, delta)
        if not useEvent then
          return store:apply_account_mutation({
            accountKey = alpha.accountKey, entryId = alpha.entryId,
            opId = id, opType = "test_progress", mutator = progress(delta),
          }, now)
        end
        return store:apply_business_event({
          accountKey = alpha.accountKey, entryId = alpha.entryId,
          eventType = "pickup", businessId = id,
          mutator = progress(delta),
        }, now)
      end
      backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "reply_lost" })
      backend:queue_get_fault("alpha", { code = 311, message = "rejected", retryAfterSeconds = 5 })
      local first = commit("op-a", 1)
      assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, first.status)
      assert.is_true(first.readbackRequired)
      local expected = useEvent and profile_schema.make_event_op_id("pickup", "op-b") or "op-b"
      now = 101
      local blocked = commit("op-b", 2)
      assert.is_true(blocked.notDispatched)
      assert.equal(expected, blocked.opId)
      assert.equal(first.opId, blocked.blockingOpId)
      now = 105
      local before = #backend.calls
      local second = commit("op-b", 2)
      assert.is_true(second.ok)
      assert.are.equal(expected, second.opId)
      assert.are.equal(3, second.profile.testProgress)
      assert.is_nil(second.recoveredFromUnknown)
      assert.is_false(second.retriedAfterReconcile == true)
      assert.are.equal("get", backend.calls[before + 1].op)
      assert.is_false(backend.calls[before + 1].useCache)
      assert.are.equal("update", backend.calls[#backend.calls].op)
      local cold = store:read_account_profile({ accountKey = "alpha", nowSeconds = now }).record
      local firstId = useEvent and profile_schema.make_event_op_id("pickup", "op-a") or "op-a"
      assert.is_not_nil(cold.processedOps[firstId])
      assert.is_not_nil(cold.processedOps[expected])
    end
  end)

  it("B 续租丢回包后的核对读遇 311，恢复时先无缓存核对且不重写", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "renew-readback"),
      isolation = isolation(),
      nowClock = function() return now end,
      leaseTtlSeconds = 45,
    })
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, now).ok)
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "renew_reply_lost" })
    backend:queue_get_fault("alpha", { code = 311, message = "rejected", retryAfterSeconds = 2 })
    now = 130
    local uncertain = store:renew_lease("alpha", alpha.entryId, now)
    assert.is_false(uncertain.ok)
    assert.is_true(uncertain.leaseUnconfirmed)
    assert.is_true(uncertain.readbackRequired)
    now = 132
    local before = #backend.calls
    local recovered = store:renew_lease("alpha", alpha.entryId, now)
    assert.is_true(recovered.ok)
    assert.is_true(recovered.recoveredFromUnknown)
    assert.are.equal(175, recovered.expiresAtSeconds)
    assert.are.equal(before + 1, #backend.calls)
    assert.are.equal("get", backend.calls[#backend.calls].op)
    assert.is_false(backend.calls[#backend.calls].useCache)
    local updates = 0
    for _, call in ipairs(backend.calls) do
      if call.op == "update" then updates = updates + 1 end
    end
    assert.are.equal(2, updates, "仅建档与首次续租各写一次")
  end)

  it("B 入场回读以响应时刻判断租约；延后核对的建档身份、KeyInfo 与阶段归属保持一致", function()
    local backend = datastore_fixture.new()
    local now = 100
    local storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "claim-time")
    local store = profile_store.new({
      storage = storage, isolation = isolation(), nowClock = function() return now end, leaseTtlSeconds = 45,
    })
    local originalGet = storage.get
    local reads = 0
    storage.get = function(...)
      local values = table.pack(originalGet(...))
      reads = reads + 1
      if reads == 2 then now = 170 end
      return table.unpack(values, 1, values.n)
    end
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "claim_reply_lost" })
    local late = store:acquire_entry(account("alpha"), now)
    assert.is_false(late.ok)
    assert.is_false(late.allowSpawn == true)
    assert.are.equal("recovering", late.state)
    assert.is_nil(store:get_active_lease("alpha"))

    local secondBackend = datastore_fixture.new()
    local secondNow = 100
    local secondStore = profile_store.new({
      storage = secondBackend:open_handle("se_cannon100_governor_test", "governor_scope", "claim-deferred"),
      isolation = isolation(), nowClock = function() return secondNow end, leaseTtlSeconds = 45,
    })
    local beta = account("beta")
    secondBackend:queue_update_fault("beta", { kind = "unknown_after_commit", message = "claim_reply_lost" })
    secondBackend:queue_get_fault("beta", { code = 311, message = "rejected", retryAfterSeconds = 2 })
    local first = secondStore:acquire_entry(beta, secondNow)
    assert.is_false(first.ok)
    secondNow = 102
    local resumed = secondStore:acquire_entry(beta, secondNow)
    assert.is_true(resumed.ok)
    assert.is_true(resumed.createdNew)
    assert.is_table(resumed.keyInfo)
    assert.is_true(resumed.recoveredFromUnknown)
  end)

  it("E 同一 Store 新入场替换旧会话时，未知最终补写仍保留为未决", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "same-store"),
      isolation = isolation(), nowClock = function() return now end, leaseTtlSeconds = 30,
    })
    local old = account("alpha", "old-entry")
    assert.is_true(store:acquire_entry(old, now).ok)
    local task = store:register_leave_save_task({
      accountKey = old.accountKey, entryId = old.entryId, actorKind = old.actorKind,
      opId = "final-save", opType = "leave_save", finalMutator = progress(),
    }, now)
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "final_reply_lost" })
    backend:queue_get_fault("alpha", { code = 311, message = "rejected", retryAfterSeconds = 2 })
    local newer
    local result = store:run_leave_save_task(task.taskKey, now, nil, function()
      now = 136
      newer = store:acquire_entry({
        accountKey = "alpha", entryId = "new-entry", ownerId = "new-owner",
        actorKind = constants.ACTOR_KINDS.PLAYER,
      }, now)
      assert.is_true(newer.ok)
      assert.are.equal(2, newer.epoch)
      return now
    end, { deadlineSeconds = 200 })
    assert.is_false(result.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, result.status)
    assert.are.equal("leave_write_unconfirmed", result.reason)
    assert.are.equal("final-save", result.opId)
    assert.is_true(result.unconfirmed)
    local unresolved = store:list_unresolved_saves()
    assert.are.equal(1, #unresolved)
    assert.are.equal("final-save", unresolved[1].opId)
    assert.is_true(#backend.calls >= 2)
    assert.are.equal("new-owner", store:get_active_lease("alpha").ownerId)
  end)

  it("E 释放回执查询使用关服写时钟下限，世界时钟尚未截止也不派发 Get", function()
    local backend = datastore_fixture.new()
    local clock = { now = 100 }
    local bridge = new_bridge(backend, clock)
    local alpha = account("alpha")
    assert.is_true(bridge.store:acquire_entry(alpha, clock.now).ok)
    local params = release_params(alpha, "receipt-release")
    assert.is_true(bridge.store:release_entry(params, clock.now).ok)
    clock.now = 105
    bridge.closeClockFloor = 107
    bridge.closeDeadline = 106
    local calls = #backend.calls
    local receipt = bridge.store:release_entry(params, clock.now)
    assert.is_false(receipt.ok)
    assert.is_true(receipt.notDispatched)
    assert.is_true(receipt.timedOut)
    assert.are.equal("deadline", receipt.admissionReason)
    assert.are.equal(calls, #backend.calls)

    local secondBackend = datastore_fixture.new()
    local secondClock = { now = 100 }
    local secondBridge = new_bridge(secondBackend, secondClock)
    local secondStore = secondBridge.store
    local beta = account("beta")
    assert.is_true(secondStore:acquire_entry(beta, secondClock.now).ok)
    local originalUpdate = secondStore.storage.update
    secondStore.storage.update = function(...)
      local results = table.pack(pcall(originalUpdate, ...))
      if not results[1] then secondBridge.closeClockFloor = 107 end
      if not results[1] then error(results[2], 0) end
      return table.unpack(results, 2, results.n)
    end
    secondBackend:queue_update_fault("beta", { kind = "unknown_after_commit", message = "reply_lost" })
    secondClock.now = 105
    secondBridge.closeDeadline = 106
    local callsBefore = #secondBackend.calls
    local uncertain = secondStore:release_entry(release_params(beta, "active-release"), secondClock.now)
    assert.is_false(uncertain.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, uncertain.status)
    assert.is_true(uncertain.readbackDeferred)
    assert.is_true(uncertain.timedOut)
    for index = callsBefore + 1, #secondBackend.calls do
      assert.are.equal("update", secondBackend.calls[index].op, "已派发更新未知且写时钟越过截止时不得补发 Get")
    end
  end)

  it("G 旧代探测的迟到成功不结束新代冷却，也不放宽新代恢复上限", function()
    local now = 100
    local governor = datastore_governor.new({ nowClock = function() return now end })
    local first = assert(governor:acquire({ kind = "read", priority = datastore_governor.PRIORITY.BUSINESS }))
    governor:complete(first, { ok = false, throttled = true, retryAfterSeconds = 10, nowSeconds = now })
    now = 110
    local oldProbe = assert(governor:acquire({ kind = "read", priority = datastore_governor.PRIORITY.BUSINESS }))
    assert.is_true(oldProbe.probe)
    local reserved = assert(governor:acquire({ kind = "update", priority = datastore_governor.PRIORITY.RELEASE }))
    governor:complete(reserved, { ok = false, throttled = true, retryAfterSeconds = 10, nowSeconds = now })
    now = 111
    governor:complete(oldProbe, { ok = true, nowSeconds = now })
    local afterStale = governor:snapshot(now)
    assert.is_true(afterStale.probePending)
    assert.are.equal(1, afterStale.recoveryLimit)
    assert.are.equal(0, afterStale.inFlight)
    now = 120
    local newProbe = assert(governor:acquire({ kind = "read", priority = datastore_governor.PRIORITY.BUSINESS }))
    assert.is_true(newProbe.probe)
    governor:complete(newProbe, { ok = true, nowSeconds = now })
    local afterProbe = governor:snapshot(now)
    assert.is_false(afterProbe.probePending)
    assert.are.equal(2, afterProbe.recoveryLimit)
  end)

  it("E 补写等待期限内续租立即成功时，不沿用旧退避而立即重试最终补写", function()
    local backend = datastore_fixture.new()
    local clock = { now = 100 }
    local bridge = new_bridge(backend, clock, { shutdownWaitTimeoutSeconds = 0.5 })
    local store = bridge.store
    local alpha = account("alpha", "entry-alpha")
    assert.is_true(store:acquire_entry(alpha, clock.now).ok)
    local attempts, settled = {}, nil
    bridge:schedule_leave_save({
      accountKey = alpha.accountKey, entryId = alpha.entryId, actorKind = alpha.actorKind,
      beforeRelease = function(now)
        attempts[#attempts + 1] = now
        if #attempts == 1 then
          return profile_store.failure_receipt("final-save", {
            reason = profile_schema.CANCEL_REASON.LEASE_RENEW_FAILED,
            retryAfterSeconds = 1,
          })
        end
        local result = store:apply_account_mutation({
          accountKey = alpha.accountKey, entryId = alpha.entryId,
          opId = "final-save", opType = "leave_save", mutator = progress(5),
        }, now)
        if not result.ok then return profile_store.failure_receipt("final-save", result) end
      end,
    }, function(result) settled = result end)
    assert.are.equal(2, #attempts)
    assert.are.equal(100, attempts[1])
    assert.are.equal(100, attempts[2])
    assert.is_true(settled.ok)
    assert.are.equal(0, #store:list_unresolved_saves())
    assert.are.equal(0, #store:list_pending_save_tasks())
    local saved = store:read_account_profile({ accountKey = "alpha", nowSeconds = clock.now }).record
    assert.are.equal(5, saved.testProgress)
    local updates = 0
    for _, call in ipairs(backend.calls) do
      if call.op == "update" then updates = updates + 1 end
    end
    assert.are.equal(4, updates, "建档、续租、最终补写、释放各一次")
  end)

  it("D 续租统计冷却拒绝时只记账，不在边界二次准入并泄漏探测票", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "renew-boundary"),
      isolation = isolation(), nowClock = function() return now end, leaseTtlSeconds = 45,
    })
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, now).ok)
    backend:queue_update_fault("alpha", {
      kind = "before_transform_error", code = 311, message = "rejected", retryAfterSeconds = 2,
    })
    assert.is_true(mutation(store, alpha, "arm-renew-boundary", now).throttled)
    now = 101.99
    local sampled = 0
    store.governor.nowClock = function()
      sampled = sampled + 1
      return sampled == 1 and 101.99 or 102
    end
    local calls = #backend.calls
    local deferred = store:renew_lease("alpha", alpha.entryId, now)
    assert.is_true(deferred.notDispatched)
    assert.is_true(math.abs(deferred.retryAfterSeconds - 0.01) < 1e-9)
    assert.are.equal(1, sampled, "拒绝记账不得再次采样或领取票据")
    assert.are.equal(calls, #backend.calls)
    local afterDenied = store.governor:snapshot(102)
    assert.are.equal(0, afterDenied.inFlight)
    assert.is_true(afterDenied.probePending)
    now = 102
    local probe = store:read_account_profile({ accountKey = "alpha", nowSeconds = now })
    assert.is_true(probe.ok)
    assert.is_false(store.governor:snapshot(now).probePending)
  end)

  it("E 释放回执 Get 在途时写时钟前进，311 冷却从回包时刻起算", function()
    local backend = datastore_fixture.new()
    local clock = { now = 100 }
    local bridge = new_bridge(backend, clock)
    local store = bridge.store
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, clock.now).ok)
    local params = release_params(alpha, "inflight-receipt")
    assert.is_true(store:release_entry(params, clock.now).ok)
    clock.now = 105
    bridge.closeDeadline = 200
    local originalGet = store.storage.get
    store.storage.get = function(...)
      local ok, value = pcall(originalGet, ...)
      if not ok then
        bridge.closeClockFloor = 108
        error(value, 0)
      end
      return
    end
    backend:queue_get_fault("alpha", { code = 311, message = "rejected", retryAfterSeconds = 2 })
    local throttled = store:release_entry(params, clock.now)
    assert.is_false(throttled.ok)
    assert.is_true(throttled.throttled)
    assert.are.equal(110, throttled.retryAtSeconds)
    local calls = #backend.calls
    local blocked = store:release_entry(params, clock.now)
    assert.is_false(blocked.ok)
    assert.is_true(blocked.notDispatched)
    assert.are.equal(calls, #backend.calls, "回包时刻加退避前不得启动下一笔 Get")
  end)

  it("B 普通变更的待核对回执以读取完成时刻校验租约，过期不再报成功", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "mutation-read-time"),
      isolation = isolation(), nowClock = function() return now end, leaseTtlSeconds = 45,
    })
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, now).ok)
    local originalGet = store.storage.get
    store.storage.get = function(...)
      local values = table.pack(originalGet(...))
      now = 166
      return table.unpack(values, 1, values.n)
    end
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "reply_lost" })
    local late = mutation(store, alpha, "late-readback", now)
    assert.is_false(late.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.CANCELLED, late.status)
    assert.are.equal(profile_schema.CANCEL_REASON.LEASE_LOST, late.reason)
    assert.is_true(late.recoveredCommittedOp)
    assert.is_nil(store:get_active_lease("alpha"))
    local cold = backend:peek_raw("se_cannon100_governor_test", "governor_scope", "alpha")
    assert.is_not_nil(cold.processedOps["late-readback"])
  end)

  it("B 旧回读挂起期间新操作登记未决，旧回读恢复后不得清槽或交回旧回执", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "pending-race"),
      isolation = isolation(), nowClock = function() return now end, leaseTtlSeconds = 45,
    })
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, now).ok)
    local originalGet = store.storage.get
    local rejectNext, skipRejectOnce, pauseNext = false, false, false
    store.storage.get = function(...)
      if rejectNext then
        if skipRejectOnce then
          skipRejectOnce = false
        else
          rejectNext = false
          error({ message = "rejected", code = 311, retryAfterSeconds = 2 }, 0)
        end
      end
      local ok, value, keyInfo = pcall(originalGet, ...)
      if pauseNext then
        pauseNext = false
        coroutine.yield("read-complete")
      end
      if not ok then error(value, 0) end
      return value, keyInfo
    end
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "a_reply_lost" })
    backend:queue_get_fault("alpha", { message = "transient_read_failure" })
    local first = mutation(store, alpha, "op-a", now)
    assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, first.status)
    assert.are.equal("op-a", store.activeLeases["alpha"].pendingReadback.opId)
    pauseNext = true
    local oldReader = coroutine.create(function() return mutation(store, alpha, "op-b", now) end)
    local resumed, marker = coroutine.resume(oldReader)
    assert.is_true(resumed)
    assert.are.equal("read-complete", marker)
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "c_reply_lost" })
    rejectNext = true
    skipRejectOnce = true
    local newer = mutation(store, alpha, "op-c", now)
    assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, newer.status)
    assert.are.equal("op-c", store.activeLeases["alpha"].pendingReadback.opId)
    local oldResumed, oldResult = coroutine.resume(oldReader)
    assert.is_true(oldResumed)
    assert.is_false(oldResult.ok)
    assert.are.equal("readback_superseded", oldResult.reason)
    assert.are.equal("op-c", store.activeLeases["alpha"].pendingReadback.opId)
    now = 102
    local calls = #backend.calls
    local recovered = mutation(store, alpha, "op-c", now)
    assert.is_true(recovered.ok)
    assert.is_true(recovered.recoveredFromUnknown)
    assert.are.equal("op-c", recovered.opId)
    assert.are.equal(calls + 1, #backend.calls)
    assert.are.equal("get", backend.calls[#backend.calls].op)
    local cold = backend:peek_raw("se_cannon100_governor_test", "governor_scope", "alpha")
    assert.is_not_nil(cold.processedOps["op-a"])
    assert.is_nil(cold.processedOps["op-b"])
    assert.is_not_nil(cold.processedOps["op-c"])
  end)

  it("E UpdateAsync 回 311 时按关服写时钟起算共享退避，读写均须等到新截止点", function()
    local backend = datastore_fixture.new()
    local clock = { now = 105 }
    local bridge = new_bridge(backend, clock)
    local store = bridge.store
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, clock.now).ok)
    local originalUpdate = store.storage.update
    store.storage.update = function(...)
      local results = table.pack(pcall(originalUpdate, ...))
      if not results[1] then bridge.closeClockFloor = 108 end
      if not results[1] then error(results[2], 0) end
      return table.unpack(results, 2, results.n)
    end
    bridge.closeDeadline = 200
    backend:queue_update_fault("alpha", {
      kind = "before_transform_error", code = 311, message = "rejected", retryAfterSeconds = 2,
    })
    local calls = #backend.calls
    local throttled = mutation(store, alpha, "update-write-clock", clock.now)
    assert.is_true(throttled.throttled)
    assert.are.equal(110, throttled.retryAtSeconds)
    assert.are.equal(2, throttled.sharedRetryAfterSeconds)
    assert.are.equal(calls + 1, #backend.calls)

    clock.now = 108
    calls = #backend.calls
    local readDenied = store:read_account_profile({
      accountKey = "alpha", nowSeconds = clock.now, requestId = "blocked-read",
    })
    assert.is_false(readDenied.ok)
    assert.is_true(readDenied.notDispatched)
    assert.are.equal(calls, #backend.calls)
    local writeDenied = mutation(store, alpha, "blocked-write", clock.now)
    assert.is_true(writeDenied.notDispatched)
    assert.are.equal(calls, #backend.calls)

    clock.now = 110
    calls = #backend.calls
    assert.is_true(store:read_account_profile({
      accountKey = "alpha", nowSeconds = clock.now, requestId = "recovered-read",
    }).ok)
    assert.are.equal(calls + 1, #backend.calls)
    assert.are.equal("get", backend.calls[#backend.calls].op)
  end)

  it("B 同一 Store 换代后旧会话挂起的核对读不得交回成功回执或改动新租约", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "takeover-readback"),
      isolation = isolation(), nowClock = function() return now end, leaseTtlSeconds = 45,
    })
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, now).ok)
    local originalGet = store.storage.get
    local pauseNext = false
    store.storage.get = function(...)
      local itself, value, keyInfo = pcall(originalGet, ...)
      if pauseNext then
        pauseNext = false
        coroutine.yield("old-snapshot")
      end
      if not itself then error(value, 0) end
      return value, keyInfo
    end
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "old_reply_lost" })
    pauseNext = true
    local oldCall = coroutine.create(function() return mutation(store, alpha, "op-old", now) end)
    local resumed, marker = coroutine.resume(oldCall)
    assert.is_true(resumed)
    assert.are.equal("old-snapshot", marker)

    assert.is_true(store:release_entry(release_params(alpha, "old-release"), now).ok)
    local replacement = account("alpha", "entry-new")
    replacement.ownerId = "owner-new-alpha"
    local reacquired = store:acquire_entry(replacement, now)
    assert.is_true(reacquired.ok)
    assert.are.equal(2, reacquired.epoch)

    local oldResumed, oldResult = coroutine.resume(oldCall)
    assert.is_true(oldResumed)
    assert.is_false(oldResult.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.CANCELLED, oldResult.status)
    assert.are.equal(profile_schema.CANCEL_REASON.LEASE_LOST, oldResult.reason)
    local current = store:get_active_lease("alpha")
    assert.are.equal("entry-new", current.entryId)
    assert.are.equal(2, current.epoch)
    assert.are.equal("owner-new-alpha", current.ownerId)
    local cold = backend:peek_raw("se_cannon100_governor_test", "governor_scope", "alpha")
    assert.is_not_nil(cold.processedOps["op-old"])
    assert.is_nil(cold.processedOps["op-new"])
  end)

  it("B 两笔在途写入都丢回包时均保留待核对，重试各自先回读且不重派 Update", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "two-unknowns"),
      isolation = isolation(), nowClock = function() return now end, leaseTtlSeconds = 45,
    })
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, now).ok)
    local originalUpdate = store.storage.update
    local originalGet = store.storage.get
    local firstUpdate, failNextRead = true, false
    store.storage.update = function(key, transform)
      if firstUpdate then
        firstUpdate = false
        local committed = pcall(originalUpdate, key, transform)
        assert.is_true(committed)
        coroutine.yield("a-committed")
        error({ message = "a_reply_lost" }, 0)
      end
      local ok, value, keyInfo = pcall(originalUpdate, key, transform)
      if not ok then
        failNextRead = true
        error(value, 0)
      end
      return value, keyInfo
    end
    store.storage.get = function(...)
      if failNextRead then
        failNextRead = false
        error({ message = "rejected", code = 311, retryAfterSeconds = 2 }, 0)
      end
      return originalGet(...)
    end
    local function updateCount()
      local count = 0
      for _, call in ipairs(backend.calls) do
        if call.op == "update" then count = count + 1 end
      end
      return count
    end
    local baselineUpdates = updateCount()
    local firstCall = coroutine.create(function() return mutation(store, alpha, "op-a", now) end)
    local started, marker = coroutine.resume(firstCall)
    assert.is_true(started)
    assert.are.equal("a-committed", marker)

    backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "b_reply_lost" })
    local second = mutation(store, alpha, "op-b", now)
    assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, second.status)
    assert.is_true(second.readbackDeferred)
    local resumed, first = coroutine.resume(firstCall)
    assert.is_true(resumed)
    assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, first.status)
    assert.is_true(first.readbackRequired)
    local pending = store.activeLeases["alpha"].pendingReadbacks
    assert.are.equal("op-a", pending["op-a"].opId)
    assert.are.equal("op-b", pending["op-b"].opId)
    assert.are.equal(baselineUpdates + 2, updateCount())

    now = 102
    local calls = #backend.calls
    local secondRetry = mutation(store, alpha, "op-b", now)
    assert.is_true(secondRetry.ok)
    assert.is_true(secondRetry.recoveredFromUnknown)
    assert.are.equal(calls + 1, #backend.calls)
    assert.are.equal("get", backend.calls[#backend.calls].op)
    assert.are.equal(baselineUpdates + 2, updateCount())

    calls = #backend.calls
    local firstRetry = mutation(store, alpha, "op-a", now)
    assert.is_true(firstRetry.ok)
    assert.is_true(firstRetry.recoveredFromUnknown)
    assert.are.equal(calls + 1, #backend.calls)
    assert.are.equal("get", backend.calls[#backend.calls].op)
    assert.are.equal(baselineUpdates + 2, updateCount())
    assert.is_nil(store.activeLeases["alpha"].pendingReadback)
  end)

  it("B 首次写后回读挂起期间新操作登记未决时，旧调用凭自身已落盘证明成功且不重派 Update", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "first-readback-race"),
      isolation = isolation(), nowClock = function() return now end, leaseTtlSeconds = 45,
    })
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, now).ok)
    local originalUpdate, originalGet = store.storage.update, store.storage.get
    local pauseNextRead, failNextRead, firstUpdate = false, false, true
    store.storage.update = function(...)
      if firstUpdate then
        firstUpdate = false
        return originalUpdate(...)
      end
      local ok, value, keyInfo = pcall(originalUpdate, ...)
      if not ok then
        failNextRead = true
        error(value, 0)
      end
      return value, keyInfo
    end
    store.storage.get = function(...)
      if failNextRead then
        failNextRead = false
        error({ message = "rejected", code = 311, retryAfterSeconds = 2 }, 0)
      end
      local value, keyInfo = originalGet(...)
      if pauseNextRead then
        pauseNextRead = false
        coroutine.yield("a-read-snapshot")
      end
      return value, keyInfo
    end
    local function updateCount()
      local count = 0
      for _, call in ipairs(backend.calls) do
        if call.op == "update" then count = count + 1 end
      end
      return count
    end
    local baselineUpdates = updateCount()
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "a_reply_lost" })
    pauseNextRead = true
    local firstCall = coroutine.create(function() return mutation(store, alpha, "op-a", now) end)
    local started, marker = coroutine.resume(firstCall)
    assert.is_true(started)
    assert.are.equal("a-read-snapshot", marker)

    backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "b_reply_lost" })
    local second = mutation(store, alpha, "op-b", now)
    assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, second.status)
    assert.is_true(second.readbackDeferred)
    assert.are.equal(baselineUpdates + 2, updateCount())

    local calls = #backend.calls
    local resumed, first = coroutine.resume(firstCall)
    assert.is_true(resumed)
    assert.is_true(first.ok)
    assert.is_true(first.recoveredFromUnknown)
    assert.are.equal("op-a", first.opId)
    assert.are.equal(calls, #backend.calls)
    assert.are.equal(baselineUpdates + 2, updateCount())
    local pending = store.activeLeases["alpha"].pendingReadbacks
    assert.is_nil(pending["op-a"])
    assert.are.equal("op-b", pending["op-b"].opId)
  end)

  it("B 迟到旧回读跨过一次成功续租后保留最新修订和有效期，不在旧到期点误判失权", function()
    for _, resumeAt in ipairs({ 131, 146 }) do
      local backend = datastore_fixture.new()
      local now = 100
      local store = profile_store.new({
        storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "renew-race"),
        isolation = isolation(), nowClock = function() return now end, leaseTtlSeconds = 45,
      })
      local alpha = account("alpha")
      assert.is_true(store:acquire_entry(alpha, now).ok)
      local originalGet = store.storage.get
      local pauseNext = false
      store.storage.get = function(...)
        local ok, value, keyInfo = pcall(originalGet, ...)
        if pauseNext then
          pauseNext = false
          coroutine.yield("renew-read-snapshot")
        end
        if not ok then error(value, 0) end
        return value, keyInfo
      end
      backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "a_reply_lost" })
      pauseNext = true
      local oldCall = coroutine.create(function() return mutation(store, alpha, "op-a", 100) end)
      local started, marker = coroutine.resume(oldCall)
      assert.is_true(started)
      assert.are.equal("renew-read-snapshot", marker)

      now = 130
      local renewed = store:renew_lease("alpha", alpha.entryId, now)
      assert.is_true(renewed.ok)
      assert.are.equal(3, renewed.revision)
      assert.are.equal(175, renewed.expiresAtSeconds)

      now = resumeAt
      local resumed, oldResult = coroutine.resume(oldCall)
      assert.is_true(resumed)
      assert.is_true(oldResult.ok)
      assert.is_true(oldResult.recoveredFromUnknown)
      assert.are.equal(3, oldResult.revision)
      assert.are.equal(175, oldResult.profile.lease.expiresAtSeconds)
      assert.is_table(oldResult.keyInfo)
      assert.are.equal("v3", oldResult.keyInfo.Version)
      local active = store:get_active_lease("alpha")
      assert.are.equal(3, active.profile.revision)
      assert.are.equal(175, active.expiresAtSeconds)
      local confirmed = store:get_confirmed_lease("alpha", 146)
      assert.is_not_nil(confirmed)
      assert.are.equal(3, confirmed.profile.revision)
      assert.are.equal(175, confirmed.expiresAtSeconds)
      local cold = backend:peek_raw("se_cannon100_governor_test", "governor_scope", "alpha")
      assert.are.equal(3, cold.revision)
      assert.are.equal(175, cold.lease.expiresAtSeconds)
      assert.is_not_nil(cold.processedOps["op-a"])
    end
  end)

  it("B 续租回读在途时同租约续租零派发排队，新确认快照覆盖旧令牌后迟到回包不回退且不误判失权", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "renew-own-readback"),
      isolation = isolation(), nowClock = function() return now end, leaseTtlSeconds = 45,
    })
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, now).ok)
    local originalGet = store.storage.get
    local pauseNext = false
    store.storage.get = function(...)
      local values = table.pack(originalGet(...))
      if pauseNext then
        pauseNext = false
        coroutine.yield("renew-own-old-snapshot")
      end
      return table.unpack(values, 1, values.n)
    end
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "renew_reply_lost" })
    pauseNext = true
    now = 110
    local oldRenew = coroutine.create(function() return store:renew_lease("alpha", alpha.entryId, now) end)
    local started, marker = coroutine.resume(oldRenew)
    assert.is_true(started)
    assert.are.equal("renew-own-old-snapshot", marker)
    local active = store.activeLeases["alpha"]
    assert.are.equal(155, active.renewUnconfirmedUntilSeconds)
    assert.is_true(next(active.renewAttempts) ~= nil)
    assert.are.equal(1, active.renewReadsInFlight)

    local callsWhileReading = #backend.calls
    now = 120
    local admissionBeforeWrite = store.governor:snapshot(now).admission
    local blockedWrite = store:renew_lease("alpha", alpha.entryId, now)
    assert.is_false(blockedWrite.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, blockedWrite.status)
    assert.is_true(blockedWrite.notDispatched)
    assert.is_true(blockedWrite.queued)
    assert.are.equal("renew_in_flight", blockedWrite.admissionReason)
    assert.are.equal(callsWhileReading, #backend.calls)
    local admissionAfterWrite = store.governor:snapshot(now).admission
    assert.are.equal(admissionBeforeWrite.notDispatched + 1, admissionAfterWrite.notDispatched)
    assert.are.equal(admissionBeforeWrite.queued + 1, admissionAfterWrite.queued)
    assert.are.equal(admissionBeforeWrite.deniedRenewInFlight + 1, admissionAfterWrite.deniedRenewInFlight)
    assert.are.equal(admissionBeforeWrite.deniedConcurrency, admissionAfterWrite.deniedConcurrency)
    now = 150
    local admissionBeforeRead = store.governor:snapshot(now).admission
    local blockedRead = store:renew_lease("alpha", alpha.entryId, now)
    assert.is_false(blockedRead.ok)
    assert.is_true(blockedRead.notDispatched)
    assert.are.equal("renew_in_flight", blockedRead.admissionReason)
    assert.are.equal(callsWhileReading, #backend.calls, "已领取回读的令牌不得触发第二笔 Get 或 Update")
    local admissionAfterRead = store.governor:snapshot(now).admission
    assert.are.equal(admissionBeforeRead.notDispatched + 1, admissionAfterRead.notDispatched)
    assert.are.equal(admissionBeforeRead.queued + 1, admissionAfterRead.queued)

    local newer = mutation(store, alpha, "op-during-renew-readback", now)
    assert.is_true(newer.ok)
    assert.are.equal(3, newer.revision)
    assert.are.equal(195, newer.profile.lease.expiresAtSeconds)
    assert.is_nil(active.renewUnconfirmedUntilSeconds)
    assert.is_nil(active.renewReadbackRequired)
    assert.is_not_nil(store:get_confirmed_lease("alpha", now))
    assert.are.equal(0, table_count(active.renewAttempts))
    assert.are.equal(1, active.renewReadsInFlight, "令牌已结算但底层 Get 仍在途，在途计数须独立保留")
    local callsAfterMutation = #backend.calls
    local blockedAfterSettle = store:renew_lease("alpha", alpha.entryId, now)
    assert.is_false(blockedAfterSettle.ok)
    assert.is_true(blockedAfterSettle.notDispatched)
    assert.is_true(blockedAfterSettle.queued)
    assert.are.equal("renew_in_flight", blockedAfterSettle.admissionReason)
    assert.are.equal(callsAfterMutation, #backend.calls, "已结算令牌的旧 Get 尚未返回时不得派发新续租")
    local callsBeforeResume = #backend.calls
    local resumed, oldResult = coroutine.resume(oldRenew)
    assert.is_true(resumed)
    assert.is_true(oldResult.ok)
    assert.is_true(oldResult.recoveredFromUnknown)
    assert.are.equal(3, oldResult.revision)
    assert.are.equal(195, oldResult.expiresAtSeconds)
    assert.are.equal(callsBeforeResume, #backend.calls)
    assert.are.equal(0, active.renewReadsInFlight)
    assert.are.equal(3, active.profile.revision)
    assert.are.equal(195, active.expiresAtSeconds)
    assert.are.equal(3, backend:peek_raw("se_cannon100_governor_test", "governor_scope", "alpha").revision)
    assert.are.equal(0, #store:tick_renewals(156), "新确认到期点之前不得按旧令牌的 155 秒误判到期")
    assert.is_not_nil(store:get_active_lease("alpha"))
  end)

  it("B 旧续租立即核对在覆盖确认也已过期后返回失权，不交回过期成功回执", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "renew-cover-expired"),
      isolation = isolation(), nowClock = function() return now end, leaseTtlSeconds = 45,
    })
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, now).ok)
    local originalGet = store.storage.get
    local pauseNext = false
    store.storage.get = function(...)
      local values = table.pack(originalGet(...))
      if pauseNext then
        pauseNext = false
        coroutine.yield("old-renew-read-snapshot")
      end
      return table.unpack(values, 1, values.n)
    end
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "renew_reply_lost" })
    pauseNext = true
    now = 120
    local oldRenew = coroutine.create(function() return store:renew_lease("alpha", alpha.entryId, now) end)
    local started, marker = coroutine.resume(oldRenew)
    assert.is_true(started)
    assert.are.equal("old-renew-read-snapshot", marker)
    local active = store.activeLeases["alpha"]
    assert.are.equal(165, active.renewUnconfirmedUntilSeconds)
    assert.are.equal(1, active.renewReadsInFlight)
    local committed = backend:peek_raw("se_cannon100_governor_test", "governor_scope", "alpha")
    assert.are.equal(2, committed.revision)
    assert.are.equal(165, committed.lease.expiresAtSeconds)

    now = 125
    local newer = mutation(store, alpha, "op-covering-renew", now)
    assert.is_true(newer.ok)
    assert.are.equal(3, newer.revision)
    assert.are.equal(170, newer.profile.lease.expiresAtSeconds)
    assert.are.equal(0, table_count(active.renewAttempts))
    assert.are.equal(1, active.renewReadsInFlight)

    now = 171
    local resumed, oldResult = coroutine.resume(oldRenew)
    assert.is_true(resumed)
    assert.is_false(oldResult.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.CANCELLED, oldResult.status)
    assert.are.equal(profile_schema.CANCEL_REASON.LEASE_EXPIRED, oldResult.reason)
    assert.is_false(oldResult.transformRan)
    assert.is_nil(store:get_active_lease("alpha"))
    assert.is_nil(store:get_confirmed_lease("alpha", now))
    assert.are.equal(0, active.renewReadsInFlight)
  end)

  it("B 释放核对收到前任租约的旧快照时保留当前租约，待新回读确认离场回执", function()
    local backend = datastore_fixture.new()
    local now = 100
    local storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "release-stale-readback")
    local firstStore = profile_store.new({
      storage = storage, isolation = isolation(), nowClock = function() return now end, leaseTtlSeconds = 45,
    })
    local alpha = account("alpha")
    assert.is_true(firstStore:acquire_entry(alpha, now).ok)
    local stale = backend:peek_raw("se_cannon100_governor_test", "governor_scope", "alpha")
    assert.are.equal(1, stale.revision)
    assert.is_true(firstStore:release_entry(release_params(alpha, "old-release"), now).ok)

    local store = profile_store.new({
      storage = storage, isolation = isolation(), nowClock = function() return now end, leaseTtlSeconds = 45,
    })
    local current = account("alpha", "entry-current")
    current.ownerId = "owner-current"
    assert.is_true(store:acquire_entry(current, now).ok)
    assert.are.equal(3, store:get_active_lease("alpha").profile.revision)
    local request = release_params(current, "current-release")
    request.expectedEpoch = 2
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "release_reply_lost" })
    backend:queue_get_fault("alpha", { message = "release_readback_failed" })
    local uncertain = store:release_entry(request, now)
    assert.is_false(uncertain.ok)
    assert.is_true(uncertain.readbackDeferred)

    local originalGet = store.storage.get
    local returnStale = true
    store.storage.get = function(...)
      if returnStale then
        returnStale = false
        return stale, nil
      end
      return originalGet(...)
    end
    local staleResult = store:release_entry(request, now)
    assert.is_false(staleResult.ok)
    assert.are.equal("readback_stale", staleResult.error)
    assert.is_true(staleResult.readbackRequired)
    assert.is_true(staleResult.unconfirmed)
    assert.is_nil(staleResult.switchConfirmed)
    local kept = store:get_active_lease("alpha")
    assert.is_not_nil(kept)
    assert.are.equal("owner-current", kept.ownerId)
    assert.are.equal(2, kept.epoch)
    assert.are.equal(3, kept.profile.revision)

    local recovered = store:release_entry(request, now)
    assert.is_true(recovered.ok)
    assert.is_true(recovered.recoveredFromUnknown)
    assert.is_nil(store:get_active_lease("alpha"))

    local nextHolder = account("alpha", "entry-next")
    nextHolder.ownerId = "owner-next"
    assert.is_true(store:acquire_entry(nextHolder, now).ok)
    assert.are.equal(5, store:get_active_lease("alpha").profile.revision)
    local nextRequest = release_params(nextHolder, "next-release")
    nextRequest.expectedEpoch = 3
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "next_reply_lost" })
    returnStale = true
    local staleAfterWrite = store:release_entry(nextRequest, now)
    assert.is_false(staleAfterWrite.ok)
    assert.is_true(staleAfterWrite.readbackDeferred)
    assert.is_nil(staleAfterWrite.switchConfirmed)
    local stillOwned = store:get_active_lease("alpha")
    assert.is_not_nil(stillOwned)
    assert.are.equal("owner-next", stillOwned.ownerId)
    assert.are.equal(3, stillOwned.epoch)
    assert.are.equal(5, stillOwned.profile.revision)
    local recoveredAfterWrite = store:release_entry(nextRequest, now)
    assert.is_true(recoveredAfterWrite.ok)
    assert.is_true(recoveredAfterWrite.recoveredFromUnknown)
    assert.is_nil(store:get_active_lease("alpha"))
  end)

  it("E 关服写时钟到达冷却边界时，释放回读与续租不再被世界时钟预判阻塞", function()
    local backend = datastore_fixture.new()
    local clock = { now = 100 }
    local bridge = new_bridge(backend, clock)
    local store = bridge.store
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, clock.now).ok)
    clock.now = 105
    bridge.closeDeadline = 111
    local originalGet = store.storage.get
    store.storage.get = function(...)
      local ok, value, keyInfo = pcall(originalGet, ...)
      if not ok then bridge.closeClockFloor = 108 end
      if not ok then error(value, 0) end
      return value, keyInfo
    end
    local params = release_params(alpha, "shutdown-release")
    params.expectedEpoch = store:get_active_lease("alpha").epoch
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "release_reply_lost" })
    backend:queue_get_fault("alpha", { code = 311, message = "rejected", retryAfterSeconds = 2 })
    local first = store:release_entry(params, clock.now)
    assert.is_false(first.ok)
    assert.is_true(first.readbackDeferred)
    assert.are.equal(110, first.retryAtSeconds)
    assert.are.equal(2, first.sharedRetryAfterSeconds)

    bridge.closeClockFloor = 110
    local calls = #backend.calls
    local recovered = store:release_entry(params, clock.now)
    assert.is_true(recovered.ok)
    assert.is_true(recovered.recoveredFromUnknown)
    assert.are.equal(calls + 1, #backend.calls)
    assert.are.equal("get", backend.calls[#backend.calls].op)
    assert.is_nil(store:get_active_lease("alpha"))

    local secondBackend = datastore_fixture.new()
    local secondClock = { now = 100 }
    local secondBridge = new_bridge(secondBackend, secondClock)
    local secondStore = secondBridge.store
    local beta = account("beta")
    assert.is_true(secondStore:acquire_entry(beta, secondClock.now).ok)
    secondClock.now = 105
    secondBridge.closeDeadline = 109
    local ticket = assert(secondStore.governor:acquire({
      kind = "read", priority = datastore_governor.PRIORITY.BUSINESS, nowSeconds = 105,
    }))
    secondStore.governor:complete(ticket, {
      ok = false, throttled = true, retryAfterSeconds = 2, nowSeconds = 105,
    })
    secondBridge.closeClockFloor = 108
    local beforeRenew = #secondBackend.calls
    local renewed = secondStore:renew_lease("beta", beta.entryId, secondClock.now)
    assert.is_true(renewed.ok)
    assert.are.equal(beforeRenew + 1, #secondBackend.calls)
    assert.are.equal("update", secondBackend.calls[#secondBackend.calls].op)

    local thirdBackend = datastore_fixture.new()
    local thirdClock = { now = 100 }
    local thirdBridge = new_bridge(thirdBackend, thirdClock)
    local thirdStore = thirdBridge.store
    local gamma = account("gamma")
    assert.is_true(thirdStore:acquire_entry(gamma, thirdClock.now).ok)
    thirdClock.now = 105
    thirdBridge.closeDeadline = 200
    local originalThirdUpdate = thirdStore.storage.update
    thirdStore.storage.update = function(...)
      local results = table.pack(pcall(originalThirdUpdate, ...))
      if not results[1] then thirdBridge.closeClockFloor = 108 end
      if not results[1] then error(results[2], 0) end
      return table.unpack(results, 2, results.n)
    end
    thirdBackend:queue_update_fault("gamma", {
      kind = "before_transform_error", code = 311, message = "rejected", retryAfterSeconds = 2,
    })
    local firstRenew = thirdStore:renew_lease("gamma", gamma.entryId, thirdClock.now)
    assert.is_false(firstRenew.ok)
    assert.is_true(firstRenew.throttled)
    assert.are.equal(110, firstRenew.retryAtSeconds)
    thirdBridge.closeClockFloor = 110
    local beforeRetry = #thirdBackend.calls
    local secondRenew = thirdStore:renew_lease("gamma", gamma.entryId, thirdClock.now)
    assert.is_true(secondRenew.ok)
    assert.are.equal(beforeRetry + 1, #thirdBackend.calls)
    assert.are.equal("update", thirdBackend.calls[#thirdBackend.calls].op)
  end)

  it("E Update 在途世界时钟回退时，311 冷却仍不早于实际派发时刻加退避", function()
    local backend = datastore_fixture.new()
    local clock = { now = 108 }
    local bridge = new_bridge(backend, clock)
    local store = bridge.store
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, clock.now).ok)
    local originalUpdate = store.storage.update
    store.storage.update = function(...)
      local results = table.pack(pcall(originalUpdate, ...))
      if not results[1] then clock.now = 104 end
      if not results[1] then error(results[2], 0) end
      return table.unpack(results, 2, results.n)
    end
    backend:queue_update_fault("alpha", {
      kind = "before_transform_error", code = 311, message = "rejected", retryAfterSeconds = 2,
    })
    -- 调用方传入的时刻可以落后于 Store 写时钟；在途回退后仍须保留下限。
    local throttled = mutation(store, alpha, "rollback-write", 104)
    assert.is_true(throttled.throttled)
    assert.are.equal(110, throttled.retryAtSeconds)
    assert.are.equal(2, throttled.sharedRetryAfterSeconds)
    clock.now = 108
    local calls = #backend.calls
    local blocked = store:read_account_profile({
      accountKey = "alpha", nowSeconds = clock.now, requestId = "rollback-read",
    })
    assert.is_false(blocked.ok)
    assert.is_true(blocked.notDispatched)
    assert.are.equal(calls, #backend.calls)
  end)

  it("B 同一 Store 换代后旧回读即使失败也按失权取消，不返回可重试未知", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "takeover-failed-read"),
      isolation = isolation(), nowClock = function() return now end, leaseTtlSeconds = 45,
    })
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, now).ok)
    local originalGet = store.storage.get
    local pauseNext = false
    store.storage.get = function(...)
      local ok, value, keyInfo = pcall(originalGet, ...)
      if pauseNext then
        pauseNext = false
        coroutine.yield("old-failed-read")
        error({ message = "old_read_failed" }, 0)
      end
      if not ok then error(value, 0) end
      return value, keyInfo
    end
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "old_reply_lost" })
    pauseNext = true
    local oldCall = coroutine.create(function() return mutation(store, alpha, "op-old", now) end)
    local started, marker = coroutine.resume(oldCall)
    assert.is_true(started)
    assert.are.equal("old-failed-read", marker)

    assert.is_true(store:release_entry(release_params(alpha, "old-release"), now).ok)
    local replacement = account("alpha", "entry-new")
    replacement.ownerId = "owner-new-alpha"
    assert.is_true(store:acquire_entry(replacement, now).ok)
    local resumed, oldResult = coroutine.resume(oldCall)
    assert.is_true(resumed)
    assert.is_false(oldResult.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.CANCELLED, oldResult.status)
    assert.are.equal(profile_schema.CANCEL_REASON.LEASE_LOST, oldResult.reason)
    assert.is_nil(oldResult.retryable)
    local current = store:get_active_lease("alpha")
    assert.are.equal("entry-new", current.entryId)
    assert.are.equal(2, current.epoch)
  end)

  it("B 旧操作确认落盘时另一操作仍未决，保留未确认标记直到新操作也完成核对", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "pending-peer"),
      isolation = isolation(), nowClock = function() return now end, leaseTtlSeconds = 45,
    })
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, now).ok)
    local beforeA = backend:peek_raw("se_cannon100_governor_test", "governor_scope", "alpha")
    local originalGet = store.storage.get
    local mode = "pause-a"
    store.storage.get = function(...)
      if mode == "before-a" then
        mode = "pass"
        return beforeA, nil
      end
      local ok, value, keyInfo = pcall(originalGet, ...)
      if mode == "pause-a" then
        mode = "pass"
        coroutine.yield("a-read-v2")
      end
      if not ok then error(value, 0) end
      return value, keyInfo
    end
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "a_reply_lost" })
    local oldCall = coroutine.create(function() return mutation(store, alpha, "op-a", now) end)
    local started, marker = coroutine.resume(oldCall)
    assert.is_true(started)
    assert.are.equal("a-read-v2", marker)
    assert.are.equal(2, backend:peek_raw("se_cannon100_governor_test", "governor_scope", "alpha").revision)

    mode = "before-a"
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "b_reply_lost" })
    backend:queue_get_fault("alpha", { code = 311, message = "rejected", retryAfterSeconds = 2 })
    local newer = mutation(store, alpha, "op-b", now)
    assert.is_false(newer.ok)
    assert.is_true(newer.readbackDeferred)
    assert.are.equal(3, backend:peek_raw("se_cannon100_governor_test", "governor_scope", "alpha").revision)
    local pendingAfterB = store.activeLeases["alpha"].pendingReadbacks
    assert.is_nil(pendingAfterB["op-a"])
    assert.are.not_nil(pendingAfterB["op-b"])
    assert.is_true(store.activeLeases["alpha"].profileUnconfirmed)

    local resumed, oldResult = coroutine.resume(oldCall)
    assert.is_true(resumed)
    assert.is_true(oldResult.ok)
    assert.is_true(oldResult.recoveredFromUnknown)
    assert.are.equal("op-a", oldResult.opId)
    assert.are.equal(2, oldResult.revision)
    assert.are.equal("v2", oldResult.keyInfo.Version)
    local active = store.activeLeases["alpha"]
    assert.are.equal("op-b", active.pendingReadbacks["op-b"].opId)
    assert.is_true(active.profileUnconfirmed)
    assert.is_nil(store:get_confirmed_lease("alpha", now))

    now = 102
    local recovered = mutation(store, alpha, "op-b", now)
    assert.is_true(recovered.ok)
    assert.is_true(recovered.recoveredFromUnknown)
    assert.are.equal(3, recovered.revision)
    assert.are.equal("v3", recovered.keyInfo.Version)
    assert.is_nil(active.profileUnconfirmed)
    local confirmed = store:get_confirmed_lease("alpha", now)
    assert.is_not_nil(confirmed)
    assert.are.equal(3, confirmed.profile.revision)
  end)

  it("B 续租写回包挂起时并发续租零派发排队，旧成功回包落地后令牌清空且不回退档案", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "renew-write-inflight"),
      isolation = isolation(), nowClock = function() return now end, leaseTtlSeconds = 45,
    })
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, now).ok)
    local originalUpdate = store.storage.update
    local pauseNextUpdate = true
    store.storage.update = function(...)
      local ok, value, keyInfo = pcall(originalUpdate, ...)
      if not ok then error(value, 0) end
      if pauseNextUpdate then
        pauseNextUpdate = false
        coroutine.yield("renew-a-success-suspended")
      end
      return value, keyInfo
    end
    now = 110
    local firstRenew = coroutine.create(function() return store:renew_lease("alpha", alpha.entryId, now) end)
    local started, marker = coroutine.resume(firstRenew)
    assert.is_true(started)
    assert.are.equal("renew-a-success-suspended", marker)
    local committed = backend:peek_raw("se_cannon100_governor_test", "governor_scope", "alpha")
    assert.are.equal(2, committed.revision)
    assert.are.equal(155, committed.lease.expiresAtSeconds)
    local active = store.activeLeases["alpha"]
    assert.are.equal(1, table_count(active.renewAttempts))
    assert.are.equal("writing", active.renewAttempts[1].status)

    local callsWhileWriting = #backend.calls
    now = 120
    local secondRenew = store:renew_lease("alpha", alpha.entryId, now)
    assert.is_false(secondRenew.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, secondRenew.status)
    assert.are.equal(profile_schema.CANCEL_REASON.LEASE_RENEW_FAILED, secondRenew.reason)
    assert.is_true(secondRenew.notDispatched)
    assert.is_true(secondRenew.queued)
    assert.is_false(secondRenew.transformRan)
    assert.are.equal("renew_in_flight", secondRenew.admissionReason)
    assert.are.equal(callsWhileWriting, #backend.calls, "写入在途时不得并发派发第二笔续租 Update 或 Get")
    assert.are.equal(2, backend:peek_raw("se_cannon100_governor_test", "governor_scope", "alpha").revision)

    local resumed, firstResult = coroutine.resume(firstRenew)
    assert.is_true(resumed)
    assert.is_true(firstResult.ok)
    assert.are.equal(2, firstResult.revision)
    assert.are.equal(155, firstResult.expiresAtSeconds)
    assert.are.equal(0, table_count(active.renewAttempts))
    assert.is_nil(active.renewUnconfirmedUntilSeconds)
    assert.are.equal(2, active.profile.revision)
    assert.are.equal(155, active.expiresAtSeconds)
    assert.are.equal("v2", active.keyInfo.Version)
    local confirmed = store:get_confirmed_lease("alpha", now)
    assert.is_not_nil(confirmed)
    assert.are.equal(2, confirmed.profile.revision)
  end)

  it("B 续租写回包在途时业务变更覆盖旧到期边界，按新确认租约调度且旧回包落地不误判失权", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "renew-writing-covered"),
      isolation = isolation(), nowClock = function() return now end, leaseTtlSeconds = 45,
    })
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, now).ok)
    local originalUpdate = store.storage.update
    local pauseNextUpdate = false
    store.storage.update = function(...)
      local ok, value, keyInfo = pcall(originalUpdate, ...)
      if not ok then error(value, 0) end
      if pauseNextUpdate then
        pauseNextUpdate = false
        coroutine.yield("renew-success-waiting")
      end
      return value, keyInfo
    end
    pauseNextUpdate = true
    now = 110
    local oldRenew = coroutine.create(function() return store:renew_lease("alpha", alpha.entryId, now) end)
    local started, marker = coroutine.resume(oldRenew)
    assert.is_true(started)
    assert.are.equal("renew-success-waiting", marker)
    local active = store.activeLeases["alpha"]
    assert.are.equal("writing", active.renewAttempts[1].status)
    assert.are.equal(155, active.renewUnconfirmedUntilSeconds)
    assert.are.equal(1, active.renewWritesInFlight)

    now = 150
    local covering = mutation(store, alpha, "op-cover-writing-renew", now)
    assert.is_true(covering.ok)
    assert.are.equal(3, covering.revision)
    assert.are.equal(195, covering.profile.lease.expiresAtSeconds)
    assert.are.equal(0, table_count(active.renewAttempts))
    assert.is_nil(active.renewUnconfirmedUntilSeconds)
    assert.are.equal(1, active.renewWritesInFlight)

    now = 156
    assert.are.equal(0, #store:tick_renewals(now), "旧令牌的 155 秒边界不得压过新确认的 195 秒到期")
    assert.is_not_nil(store:get_active_lease("alpha"))
    local blocked = store:renew_lease("alpha", alpha.entryId, now)
    assert.is_true(blocked.notDispatched)
    assert.are.equal("renew_in_flight", blocked.admissionReason)

    now = 157
    local resumed, oldResult = coroutine.resume(oldRenew)
    assert.is_true(resumed)
    assert.is_true(oldResult.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.COMMITTED, oldResult.status)
    assert.are.equal(1, oldResult.epoch)
    assert.are.equal(3, oldResult.revision)
    assert.are.equal(195, oldResult.expiresAtSeconds)
    assert.are.equal(0, active.renewWritesInFlight)
    assert.are.equal(3, active.profile.revision)
    assert.are.equal(195, active.expiresAtSeconds)
    assert.is_not_nil(store:get_confirmed_lease("alpha", now))
  end)

  it("B 旧续租立即回读被覆盖后读到新持有者，按接管返回 LEASE_LOST 并清除旧会话", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "renew-readback-takeover"),
      isolation = isolation(), nowClock = function() return now end, leaseTtlSeconds = 45,
    })
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, now).ok)
    local originalGet = store.storage.get
    local pauseNext = false
    store.storage.get = function(...)
      if pauseNext then
        pauseNext = false
        coroutine.yield("old-renew-read-before-takeover")
      end
      return originalGet(...)
    end
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "renew_reply_lost" })
    pauseNext = true
    now = 110
    local oldRenew = coroutine.create(function() return store:renew_lease("alpha", alpha.entryId, now) end)
    local started, marker = coroutine.resume(oldRenew)
    assert.is_true(started)
    assert.are.equal("old-renew-read-before-takeover", marker)
    local active = store.activeLeases["alpha"]
    assert.are.equal(1, active.renewReadsInFlight)

    now = 150
    local covering = mutation(store, alpha, "op-cover-before-takeover", now)
    assert.is_true(covering.ok)
    assert.are.equal(3, covering.revision)
    assert.are.equal(195, covering.profile.lease.expiresAtSeconds)
    assert.are.equal(0, table_count(active.renewAttempts))

    local takeoverNow = 196
    local otherStore = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "renew-readback-new-holder"),
      isolation = isolation(), nowClock = function() return takeoverNow end, leaseTtlSeconds = 45,
    })
    local replacement = account("alpha", "entry-takeover")
    replacement.ownerId = "owner-takeover"
    local reacquired = otherStore:acquire_entry(replacement, takeoverNow)
    assert.is_true(reacquired.ok)
    assert.are.equal(2, reacquired.epoch)

    now = takeoverNow
    local resumed, oldResult = coroutine.resume(oldRenew)
    assert.is_true(resumed)
    assert.is_false(oldResult.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.CANCELLED, oldResult.status)
    assert.are.equal(profile_schema.CANCEL_REASON.LEASE_LOST, oldResult.reason)
    assert.is_true(oldResult.recoveredFromUnknown)
    assert.is_nil(store:get_active_lease("alpha"))
    assert.are.equal(0, active.renewReadsInFlight)
    local cold = backend:peek_raw("se_cannon100_governor_test", "governor_scope", "alpha")
    assert.are.equal(2, cold.lease.epoch)
    assert.are.equal("owner-takeover", cold.lease.ownerId)
  end)

  it("B 同一 Store 已换代时，旧续租回读不得对新会话返回成功", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "renew-switched"),
      isolation = isolation(), nowClock = function() return now end, leaseTtlSeconds = 45,
    })
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, now).ok)
    local originalGet = store.storage.get
    local pauseNext = false
    store.storage.get = function(...)
      local ok, value, keyInfo = pcall(originalGet, ...)
      if pauseNext then
        pauseNext = false
        coroutine.yield("old-renew-read")
      end
      if not ok then error(value, 0) end
      return value, keyInfo
    end
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "old_renew_lost" })
    pauseNext = true
    local oldRenew = coroutine.create(function() return store:renew_lease("alpha", alpha.entryId, now) end)
    local started, marker = coroutine.resume(oldRenew)
    assert.is_true(started)
    assert.are.equal("old-renew-read", marker)

    assert.is_true(store:release_entry(release_params(alpha, "old-release"), now).ok)
    local replacement = account("alpha", "entry-new")
    replacement.ownerId = "owner-new-alpha"
    assert.is_true(store:acquire_entry(replacement, now).ok)
    local currentBefore = store:get_active_lease("alpha")
    assert.are.equal(2, currentBefore.epoch)
    local resumed, oldResult = coroutine.resume(oldRenew)
    assert.is_true(resumed)
    assert.is_false(oldResult.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.CANCELLED, oldResult.status)
    assert.are.equal(profile_schema.CANCEL_REASON.LEASE_LOST, oldResult.reason)
    local currentAfter = store:get_active_lease("alpha")
    assert.are.equal("entry-new", currentAfter.entryId)
    assert.are.equal(2, currentAfter.epoch)
    assert.are.equal(currentBefore.profile.revision, currentAfter.profile.revision)
  end)

  it("B 普通变更成功回包迟到时，不得覆盖之后已成功的续租档案与有效期", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "mutation-success-race"),
      isolation = isolation(), nowClock = function() return now end, leaseTtlSeconds = 45,
    })
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, now).ok)
    now = 120
    local originalUpdate = store.storage.update
    local pauseNext = false
    store.storage.update = function(...)
      local ok, value, keyInfo = pcall(originalUpdate, ...)
      if pauseNext then
        pauseNext = false
        coroutine.yield("mutation-success-v2")
      end
      if not ok then error(value, 0) end
      return value, keyInfo
    end
    pauseNext = true
    local oldMutation = coroutine.create(function() return mutation(store, alpha, "op-old-success", now) end)
    local started, marker = coroutine.resume(oldMutation)
    assert.is_true(started)
    assert.are.equal("mutation-success-v2", marker)
    assert.are.equal(2, backend:peek_raw("se_cannon100_governor_test", "governor_scope", "alpha").revision)

    now = 130
    local renewed = store:renew_lease("alpha", alpha.entryId, now)
    assert.is_true(renewed.ok)
    assert.are.equal(3, renewed.revision)
    assert.are.equal(175, renewed.expiresAtSeconds)
    local resumed, oldResult = coroutine.resume(oldMutation)
    assert.is_true(resumed)
    assert.is_true(oldResult.ok)
    assert.are.equal("op-old-success", oldResult.opId)
    assert.are.equal(3, oldResult.revision)
    assert.are.equal(175, oldResult.profile.lease.expiresAtSeconds)
    local active = store.activeLeases["alpha"]
    assert.are.equal(3, active.profile.revision)
    assert.are.equal(175, active.expiresAtSeconds)
    local cold = backend:peek_raw("se_cannon100_governor_test", "governor_scope", "alpha")
    assert.are.equal(3, cold.revision)
    assert.are.equal(175, cold.lease.expiresAtSeconds)
    assert.is_not_nil(store:get_confirmed_lease("alpha", now))
  end)

  it("B 续租冲突重试在覆盖确认后仍登记新派发并核对丢回包", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "renew-conflict-covered"),
      isolation = isolation(), nowClock = function() return now end, leaseTtlSeconds = 45,
    })
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, now).ok)
    local originalUpdate = store.storage.update
    local pauseConflict = false
    store.storage.update = function(...)
      local results = table.pack(pcall(originalUpdate, ...))
      if pauseConflict then
        pauseConflict = false
        assert.is_false(results[1])
        coroutine.yield("renew-conflict-before-retry")
        error(results[2], 0)
      end
      if not results[1] then error(results[2], 0) end
      return table.unpack(results, 2, results.n)
    end
    backend:queue_update_fault("alpha", { kind = "version_conflict", message = "renew_version_conflict" })
    pauseConflict = true
    now = 110
    local oldRenew = coroutine.create(function() return store:renew_lease("alpha", alpha.entryId, now) end)
    local started, marker = coroutine.resume(oldRenew)
    assert.is_true(started)
    assert.are.equal("renew-conflict-before-retry", marker)
    local active = store.activeLeases["alpha"]
    assert.are.equal("writing", active.renewAttempts[1].status)
    assert.are.equal(1, active.renewWritesInFlight)

    now = 120
    local covering = mutation(store, alpha, "op-cover-before-conflict-retry", now)
    assert.is_true(covering.ok)
    assert.are.equal(2, covering.revision)
    assert.are.equal(165, covering.profile.lease.expiresAtSeconds)
    assert.are.equal(0, table_count(active.renewAttempts))
    assert.are.equal(1, active.renewWritesInFlight)

    now = 125
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "renew_retry_reply_lost" })
    local resumed, result = coroutine.resume(oldRenew)
    assert.is_true(resumed)
    assert.is_true(result.ok)
    assert.is_true(result.recoveredFromUnknown)
    assert.are.equal(2, result.attempts)
    assert.are.equal(3, result.revision)
    assert.are.equal(170, result.expiresAtSeconds)
    assert.are.equal(0, active.renewWritesInFlight)
    assert.are.equal(0, table_count(active.renewAttempts))
    assert.are.equal(3, active.profile.revision)
    assert.are.equal(170, active.expiresAtSeconds)
    assert.is_not_nil(store:get_confirmed_lease("alpha", 166))
    local cold = backend:peek_raw("se_cannon100_governor_test", "governor_scope", "alpha")
    assert.are.equal(3, cold.revision)
    assert.are.equal(170, cold.lease.expiresAtSeconds)
    assert.are.equal("get", backend.calls[#backend.calls].op, "重试丢回包后必须回读确认较新续期")
  end)

  it("B 续租立即回读收到低于当前修订的前任快照时保留当前会话", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "renew-stale-predecessor"),
      isolation = isolation(), nowClock = function() return now end, leaseTtlSeconds = 45,
    })
    local first = account("alpha")
    assert.is_true(store:acquire_entry(first, now).ok)
    local stalePredecessor = backend:peek_raw("se_cannon100_governor_test", "governor_scope", "alpha")
    assert.are.equal(1, stalePredecessor.revision)
    assert.are.equal(1, stalePredecessor.lease.epoch)
    assert.is_true(store:release_entry(release_params(first, "release-before-reacquire"), now).ok)
    local replacement = account("alpha", "entry-replacement")
    replacement.ownerId = "owner-replacement"
    local reacquired = store:acquire_entry(replacement, now)
    assert.is_true(reacquired.ok)
    assert.are.equal(2, reacquired.epoch)
    local active = store.activeLeases["alpha"]
    local confirmedRevision = active.profile.revision
    local confirmedExpiry = active.expiresAtSeconds
    assert.is_true(confirmedRevision > stalePredecessor.revision)

    local originalGet = store.storage.get
    local staleResponses = 2
    local readbackAttempts = 0
    store.storage.get = function(key, options)
      if staleResponses > 0 and options and options.ReadKind == "unknown_readback" then
        readbackAttempts = readbackAttempts + 1
        staleResponses = staleResponses - 1
        return profile_schema.clone_profile(stalePredecessor), nil
      end
      return originalGet(key, options)
    end
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "renew_reply_lost" })
    now = 110
    local pending = store:renew_lease("alpha", replacement.entryId, now)
    assert.is_false(pending.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, pending.status)
    local current = store:get_active_lease("alpha")
    assert.is_not_nil(current)
    assert.are.equal(2, current.epoch)
    assert.are.equal("owner-replacement", current.ownerId)
    assert.are.equal(confirmedRevision, current.profile.revision)
    assert.are.equal(confirmedExpiry, current.expiresAtSeconds)
    assert.is_true(pending.readbackRequired)
    assert.is_true(pending.readbackDeferred)
    assert.is_true(active.renewUnconfirmedUntilSeconds > confirmedExpiry)
    assert.are.equal(1, table_count(active.renewAttempts))
    assert.is_true(active.renewAttempts[1].readbackDeferred)
    assert.is_nil(store:get_confirmed_lease("alpha", now), "前任快照不得把未决续租标为已确认")
    local cold = backend:peek_raw("se_cannon100_governor_test", "governor_scope", "alpha")
    assert.are.equal(confirmedRevision + 1, cold.revision)
    assert.are.equal(now + 45, cold.lease.expiresAtSeconds)

    local callsBeforeLateReadback = #backend.calls
    now = 150
    local latePending = store:renew_lease("alpha", replacement.entryId, now)
    assert.is_false(latePending.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, latePending.status)
    assert.are.equal(2, readbackAttempts, "过期旧基线只能产生一次回读，不得继续派发")
    assert.are.equal(callsBeforeLateReadback, #backend.calls, "前任快照回读不得提前失权或继续写入")
    assert.is_not_nil(store:get_active_lease("alpha"), "旧本地到期点不得早于未确认续租的硬边界清除会话")
    assert.is_nil(store:get_confirmed_lease("alpha", now))
    assert.are.equal(1, table_count(active.renewAttempts))
    assert.is_true(active.renewAttempts[1].readbackDeferred)
    assert.are.equal(155, active.renewUnconfirmedUntilSeconds)

    local callsBeforeSecondReadback = #backend.calls
    now = 151
    local recovered = store:renew_lease("alpha", replacement.entryId, now)
    assert.is_true(recovered.ok)
    assert.is_true(recovered.recoveredFromUnknown)
    assert.are.equal(confirmedRevision + 1, recovered.revision)
    assert.are.equal(155, recovered.expiresAtSeconds)
    assert.are.equal(callsBeforeSecondReadback + 1, #backend.calls, "后续核对只允许派发一次回读")
    assert.are.equal("get", backend.calls[#backend.calls].op)
    assert.is_false(backend.calls[#backend.calls].useCache)
    assert.are.equal(0, table_count(active.renewAttempts))
    assert.is_nil(active.renewUnconfirmedUntilSeconds)
    assert.is_not_nil(store:get_confirmed_lease("alpha", now))
  end)

  it("B 续租回读未带回 KeyInfo 时清除旧版本元数据，后续成功写入恢复一致版本", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "renew-missing-keyinfo"),
      isolation = isolation(), nowClock = function() return now end, leaseTtlSeconds = 45,
    })
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, now).ok)
    local originalGet = store.storage.get
    local dropNextKeyInfo = true
    store.storage.get = function(...)
      local ok, value, keyInfo = pcall(originalGet, ...)
      if not ok then error(value, 0) end
      if dropNextKeyInfo then
        dropNextKeyInfo = false
        return value
      end
      return value, keyInfo
    end
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit", message = "renew_reply_lost" })
    now = 110
    local recovered = store:renew_lease("alpha", alpha.entryId, now)
    assert.is_true(recovered.ok)
    assert.is_true(recovered.recoveredFromUnknown)
    assert.are.equal(2, recovered.revision)
    assert.are.equal(155, recovered.expiresAtSeconds)
    local active = store.activeLeases["alpha"]
    assert.are.equal(2, active.profile.revision)
    assert.is_nil(active.keyInfo, "较新快照未带回 KeyInfo 时必须清掉旧版本，不能继续沿用")

    now = 112
    local updated = mutation(store, alpha, "op-after-missing-keyinfo", now)
    assert.is_true(updated.ok)
    assert.are.equal(3, updated.revision)
    assert.is_table(active.keyInfo)
    assert.are.equal("v3", active.keyInfo.Version)
  end)

  it("B 释放未知回读推进缓存修订时同步该快照的 KeyInfo，挂起变更回执不再沿用旧版本", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "release-keyinfo-sync"),
      isolation = isolation(), nowClock = function() return now end, leaseTtlSeconds = 45,
    })
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, now).ok)
    now = 110
    assert.is_true(mutation(store, alpha, "op-before-pending", now).ok)
    local active = store.activeLeases["alpha"]
    assert.are.equal(2, active.profile.revision)
    assert.are.equal("v2", active.keyInfo.Version)

    local originalUpdate = store.storage.update
    local pauseNextUpdate = false
    store.storage.update = function(...)
      local ok, value, keyInfo = pcall(originalUpdate, ...)
      if not ok then error(value, 0) end
      if pauseNextUpdate then
        pauseNextUpdate = false
        coroutine.yield("pending-mutation-committed")
      end
      return value, keyInfo
    end
    now = 120
    pauseNextUpdate = true
    local pending = coroutine.create(function() return mutation(store, alpha, "op-pending-success", now) end)
    local started, marker = coroutine.resume(pending)
    assert.is_true(started)
    assert.are.equal("pending-mutation-committed", marker)
    assert.are.equal(3, backend:peek_raw("se_cannon100_governor_test", "governor_scope", "alpha").revision)
    local coldAfterPending = backend:peek_raw("se_cannon100_governor_test", "governor_scope", "alpha")

    backend:queue_update_fault("alpha", { kind = "unknown_not_committed", message = "release_reply_lost" })
    now = 125
    local releaseResult = store:release_entry(release_params(alpha, "release-keyinfo"), now)
    assert.is_false(releaseResult.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, releaseResult.status)
    assert.are.equal(3, active.profile.revision)
    assert.are.equal(coldAfterPending.revision, active.profile.revision)
    assert.are.equal("v3", active.keyInfo.Version, "释放回读推进档案修订后必须使用同一快照的 KeyInfo")

    local resumed, pendingResult = coroutine.resume(pending)
    assert.is_true(resumed)
    assert.is_true(pendingResult.ok)
    assert.are.equal("op-pending-success", pendingResult.opId)
    assert.are.equal(3, pendingResult.revision)
    assert.are.equal("v3", active.keyInfo.Version)
    assert.is_not_nil(store:get_confirmed_lease("alpha", now))
  end)

  it("B 释放待核对待重试回读推进修订时同步 KeyInfo，不留旧版本元数据", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "release-retry-keyinfo-sync"),
      isolation = isolation(), nowClock = function() return now end, leaseTtlSeconds = 45,
    })
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, now).ok)
    now = 110
    assert.is_true(mutation(store, alpha, "op-before-release-retry", now).ok)
    local active = store.activeLeases["alpha"]
    assert.are.equal(2, active.profile.revision)
    assert.are.equal("v2", active.keyInfo.Version)

    backend:queue_update_fault("alpha", { kind = "unknown_not_committed", message = "release_reply_lost" })
    now = 115
    local request = release_params(alpha, "release-pending-readback")
    backend:queue_get_fault("alpha", { message = "release_readback_failed" })
    local uncertain = store:release_entry(request, now)
    assert.is_false(uncertain.ok)
    assert.is_true(uncertain.readbackDeferred)
    assert.is_true(active.releaseUnconfirmed)

    local originalUpdate = store.storage.update
    local pauseNextUpdate = false
    store.storage.update = function(...)
      local ok, value, keyInfo = pcall(originalUpdate, ...)
      if not ok then error(value, 0) end
      if pauseNextUpdate then
        pauseNextUpdate = false
        coroutine.yield("release-retry-pending-commit")
      end
      return value, keyInfo
    end
    now = 120
    pauseNextUpdate = true
    local pending = coroutine.create(function() return mutation(store, alpha, "op-pending-before-release-retry", now) end)
    local started, marker = coroutine.resume(pending)
    assert.is_true(started)
    assert.are.equal("release-retry-pending-commit", marker)
    assert.are.equal(3, backend:peek_raw("se_cannon100_governor_test", "governor_scope", "alpha").revision)

    now = 125
    local released = store:release_entry(request, now)
    assert.is_true(released.ok)
    assert.is_true(active.releaseUnconfirmed == nil)
    assert.are.equal(3, active.profile.revision)
    assert.is_table(active.keyInfo)
    assert.are.equal("v3", active.keyInfo.Version, "释放待核对回读推进档案后必须采用同一快照的 KeyInfo")
  end)

  it("H 已登记离场的租约不再占续租额度，过期后终写丢回包仍核对并释放原入场", function()
    local backend = datastore_fixture.new()
    local clock = { now = 60 }
    local bridge = new_bridge(backend, clock, { scenePlayerQuota = true })
    local store = bridge.store
    local alpha = account("alpha")
    local acquired = store:acquire_entry(alpha, clock.now)
    assert.is_true(acquired.ok)
    assert.are.equal(1, store.governor:snapshot().quota.reserved)
    clock.now = 106
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit" })
    local settled
    bridge:schedule_leave_save({
      accountKey = alpha.accountKey, entryId = alpha.entryId, actorKind = alpha.actorKind,
      beforeRelease = function(now)
        local result = mutation(store, alpha, "final", now)
        if not result.ok then return profile_store.failure_receipt("final", result) end
        assert.is_true(result.recoveredFromUnknown)
        assert.are.equal(105, result.profile.lease.expiresAtSeconds)
        assert.are.equal(0, store.governor:snapshot().quota.reserved)
      end,
    }, function(result) settled = result end)
    assert.is_true(settled.ok, settled.reason)
    local record = store:read_account_profile(alpha).record
    assert.are.equal(1, record.testProgress)
    assert.is_nil(record.lease.ownerId)
    assert.are.equal(0, #store:list_unresolved_saves())
  end)

  it("H 同一持有者换入场号后，旧入场不得续租、写业务或带终写释放新入场", function()
    for _, operation in ipairs({ "renew", "mutate", "release" }) do
      local backend, clock = datastore_fixture.new(), { now = 100 }
      local previous = new_bridge(backend, clock).store
      local current = new_bridge(backend, clock).store
      local old = account("alpha", "entry-1")
      local new = account("alpha", "entry-2")
      assert.is_true(previous:acquire_entry(old, clock.now).ok)
      clock.now = 101
      assert.is_true(current:acquire_entry(new, clock.now).ok)
      local before = current:read_account_profile(new).record
      assert.are.equal(new.entryId, before.lease.entryId)
      clock.now = 102
      local result
      if operation == "renew" then
        result = previous:renew_lease(old.accountKey, old.entryId, clock.now)
      elseif operation == "mutate" then
        result = mutation(previous, old, "old-mutation", clock.now)
      else
        local release = release_params(old, "old-release")
        release.finalMutator = progress()
        result = previous:release_entry(release, clock.now)
      end
      assert.is_false(result.ok, operation)
      assert.are.equal("lease_lost", result.reason)
      assert.are.same(before, current:read_account_profile(new).record)
    end
  end)

  it("H 帮离场者登记线索的在线账号仍按自身租约到期点拒写", function()
    local clock = { now = 60 }
    local bridge = new_bridge(datastore_fixture.new(), clock)
    local store = bridge.store
    local alpha = account("alpha")
    assert.is_true(store:acquire_entry(alpha, clock.now).ok)
    clock.now = 106
    local result = store:with_leave_write(alpha.accountKey, function()
      return mutation(store, alpha, "other-entry", clock.now)
    end)
    assert.is_false(result.ok)
    assert.are.equal("lease_expired", result.reason)
    assert.are.equal(0, store:read_account_profile(alpha).record.testProgress)
  end)

  it("H 固定窗读写配额在派发前计数，普通业务不能占用续租保留额度，重置后恢复", function()
    local clock = { now = 100 }
    local governor = datastore_governor.new({
      nowClock = function() return clock.now end,
      throttleWindowSeconds = 60,
      readQuotaPerWindow = 10,
      writeQuotaPerWindow = 5,
      reservedQuotaPerLease = 1,
    })
    governor:set_quota_lease_count_provider(function() return 2 end)
    local function dispatch(kind, priority, now)
      local ticket = assert(governor:acquire({
        kind = kind, priority = priority or datastore_governor.PRIORITY.BUSINESS, nowSeconds = now,
      }))
      governor:complete(ticket, { ok = true, nowSeconds = now })
    end
    for _ = 1, 3 do dispatch("update", nil, 100) end
    local deniedBusiness, businessAdmission = governor:acquire({
      kind = "update", priority = datastore_governor.PRIORITY.BUSINESS, nowSeconds = 101,
    })
    assert.is_nil(deniedBusiness)
    assert.are.equal("write_quota", businessAdmission.reason)
    assert.is_true(businessAdmission.notDispatched)
    assert.is_true(businessAdmission.queued)
    assert.is_false(businessAdmission.throttled)
    assert.are.equal(19, businessAdmission.retryAfterSeconds)

    dispatch("update", datastore_governor.PRIORITY.RENEWAL, 102)
    dispatch("update", datastore_governor.PRIORITY.RENEWAL, 103)
    local deniedRenew, renewAdmission = governor:acquire({
      kind = "update", priority = datastore_governor.PRIORITY.RENEWAL, nowSeconds = 104,
    })
    assert.is_nil(deniedRenew)
    assert.are.equal("write_quota", renewAdmission.reason)
    local snapshot = governor:snapshot(104)
    assert.are.equal(5, snapshot.quota.readsUsed)
    assert.are.equal(5, snapshot.quota.writesUsed)
    assert.are.equal(10, snapshot.quota.readLimit)
    assert.are.equal(5, snapshot.quota.writeLimit)
    assert.are.equal(2, snapshot.quota.reserved)

    clock.now = 120
    dispatch("update", datastore_governor.PRIORITY.BUSINESS, 120)
    snapshot = governor:snapshot(120)
    assert.are.equal(1, snapshot.quota.readsUsed)
    assert.are.equal(1, snapshot.quota.writesUsed)

    local readGovernor = datastore_governor.new({
      throttleWindowSeconds = 60, readQuotaPerWindow = 4, writeQuotaPerWindow = 10,
      reservedQuotaPerLease = 1,
    })
    readGovernor:set_quota_lease_count_provider(function() return 2 end)
    for _ = 1, 2 do
      local ticket = assert(readGovernor:acquire({
        kind = "read", priority = datastore_governor.PRIORITY.BUSINESS, nowSeconds = 100,
      }))
      readGovernor:complete(ticket, { ok = true, nowSeconds = 100 })
    end
    local deniedRead, readAdmission = readGovernor:acquire({
      kind = "read", priority = datastore_governor.PRIORITY.BUSINESS, nowSeconds = 101,
    })
    assert.is_nil(deniedRead)
    assert.are.equal("read_quota", readAdmission.reason)
    assert.are.equal(19, readAdmission.retryAfterSeconds)
  end)

  it("H 宿主场景配额按当前窗峰值实连人数计算 60+40×S，离开不追溯降低本窗额度", function()
    local clock = { now = 100 }
    local governor = datastore_governor.new({
      nowClock = function() return clock.now end,
      throttleWindowSeconds = 60,
      scenePlayerQuota = true,
    })
    governor:set_scene_player_count(1)
    local ticket = assert(governor:acquire({ kind = "read" }))
    governor:complete(ticket, { throttled = true, retryAfterSeconds = 5 })
    clock.now = 101
    governor:set_scene_player_count(2)
    local blocked, denial = governor:acquire({ kind = "read" })
    assert.is_nil(blocked)
    assert.equal("cooldown", denial.reason)
    governor:set_scene_player_count(1)
    clock.now = 105
    local snapshot = governor:snapshot()
    assert.are.equal(100, snapshot.quota.readLimit)
    assert.are.equal(100, snapshot.quota.writeLimit)
    clock.now = 110
    governor:set_scene_player_count(0)
    snapshot = governor:snapshot(110)
    assert.are.equal(100, snapshot.quota.readLimit)
    assert.are.equal(100, snapshot.quota.writeLimit)
    clock.now = 120
    snapshot = governor:snapshot(120)
    assert.are.equal(60, snapshot.quota.readLimit)
    assert.are.equal(60, snapshot.quota.writeLimit)
    governor:set_scene_player_count(3)
    snapshot = governor:snapshot(121)
    assert.equal(60, snapshot.quota.readLimit)
    ticket = assert(governor:acquire({ kind = "update", nowSeconds = 121 }))
    governor:complete(ticket, { ok = true })
    snapshot = governor:snapshot(121)
    assert.are.equal(180, snapshot.quota.readLimit)
    assert.are.equal(180, snapshot.quota.writeLimit)
  end)

  it("H 动态续租保留量只允许续租动用，普通业务和释放写都不得挤占", function()
    local governor = datastore_governor.new({
      throttleWindowSeconds = 60,
      readQuotaPerWindow = 20,
      writeQuotaPerWindow = 10,
      reservedQuotaPerLease = 2,
    })
    local dueRenewals = 2
    governor:set_quota_reservation_provider(function(_, windowEndSeconds, perLeaseCap)
      assert.are.equal(perLeaseCap, 2)
      assert.is_true(windowEndSeconds == 120 or windowEndSeconds == 180)
      return dueRenewals
    end)
    local function dispatch(kind, priority)
      local ticket = assert(governor:acquire({ kind = kind, priority = priority, nowSeconds = 100 }))
      governor:complete(ticket, { ok = true, nowSeconds = 100 })
    end
    for _ = 1, 8 do dispatch("update", datastore_governor.PRIORITY.BUSINESS) end
    local deniedBusiness, business = governor:acquire({
      kind = "update", priority = datastore_governor.PRIORITY.BUSINESS, nowSeconds = 100,
    })
    assert.is_nil(deniedBusiness)
    assert.are.equal("write_quota", business.reason)
    local deniedRelease, release = governor:acquire({
      kind = "update", priority = datastore_governor.PRIORITY.RELEASE, nowSeconds = 100,
    })
    assert.is_nil(deniedRelease)
    assert.are.equal("write_quota", release.reason)
    dispatch("update", datastore_governor.PRIORITY.RENEWAL)
    dispatch("update", datastore_governor.PRIORITY.RENEWAL)
    dueRenewals = 0
    local snapshot = governor:snapshot(100)
    assert.are.equal(10, snapshot.quota.writesUsed)
    assert.are.equal(0, snapshot.quota.reserved)
    assert.are.equal(2, snapshot.admission.deniedWriteQuota)
    local resetTicket = assert(governor:acquire({
      kind = "update", priority = datastore_governor.PRIORITY.RELEASE, nowSeconds = 120,
    }))
    governor:complete(resetTicket, { ok = true, nowSeconds = 120 })
    snapshot = governor:snapshot(120)
    assert.are.equal(1, snapshot.quota.writesUsed)
    assert.are.equal(0, snapshot.quota.reserved)
  end)

  it("H 普通业务耗尽配额后，两个活动租约仍可用保留额度续租并在下一窗恢复普通写", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "quota-renew"),
      isolation = isolation(),
      nowClock = function() return now end,
      leaseTtlSeconds = 45,
      leaseRenewIntervalSeconds = 10,
      throttleWindowSeconds = 60,
      readQuotaPerWindow = 8,
      writeQuotaPerWindow = 6,
      reservedQuotaPerLease = 1,
    })
    local alpha, beta = account("alpha"), account("beta")
    assert.is_true(store:acquire_entry(alpha, now).ok)
    assert.is_true(store:acquire_entry(beta, now).ok)
    assert.is_true(mutation(store, alpha, "quota-alpha", 100).ok)
    assert.is_true(mutation(store, beta, "quota-beta", 101).ok)
    assert.are.equal(2, store.governor:snapshot(102).quota.reserved,
      "只为本窗实际到期的两笔续租预留额度")

    local denied = mutation(store, alpha, "quota-overflow", 102)
    assert.is_false(denied.ok)
    assert.is_true(denied.notDispatched)
    assert.is_true(denied.retryable)
    assert.are.equal(120, denied.retryAtSeconds)
    local calls = #backend.calls
    assert.is_true(store:renew_lease("alpha", alpha.entryId, 110).ok)
    assert.is_true(store:renew_lease("beta", beta.entryId, 111).ok)
    assert.are.equal(155, store:get_active_lease("alpha").expiresAtSeconds)
    assert.are.equal(156, store:get_active_lease("beta").expiresAtSeconds)
    local exhausted = store:renew_lease("alpha", alpha.entryId, 112)
    assert.is_false(exhausted.ok)
    assert.is_true(exhausted.notDispatched)
    assert.are.equal(8, exhausted.retryAfterSeconds)
    assert.are.equal(calls + 2, #backend.calls)

    now = 120
    local resumed = mutation(store, alpha, "quota-overflow", now)
    assert.is_true(resumed.ok)
    assert.are.equal(2, resumed.profile.testProgress)
    assert.are.equal(calls + 3, #backend.calls)
  end)

  it("H 宿主桥在真实请求时采样在线人数，玩家离场后本窗不追溯降额", function()
    local bridge, module = new_bridge(datastore_fixture.new(), { now = 100 }, {
      throttleWindowSeconds = 60,
      scenePlayerQuota = true,
    })
    local snapshot = bridge.store.governor:snapshot(100)
    assert.is_true(snapshot.quota.scenePlayerQuota)
    assert.are.equal(60, snapshot.quota.readLimit)
    assert.are.equal(60, snapshot.quota.writeLimit)
    local hooks = module.create_runtime_hooks(bridge, {})
    local runtimeInstance = { registry = {} }
    local player = { UserId = "player" }
    hooks.onPlayerJoined(runtimeInstance, player, nil)
    snapshot = bridge.store.governor:snapshot(101)
    assert.equal(60, snapshot.quota.readLimit)
    assert.equal(1, snapshot.quota.liveScenePlayers)
    assert.is_true(bridge.store:read_account_profile(account("player")).ok)
    snapshot = bridge.store.governor:snapshot(101)
    assert.are.equal(100, snapshot.quota.readLimit)
    assert.are.equal(1, snapshot.quota.peakScenePlayers)
    hooks.onSessionCleanup(runtimeInstance, nil, nil)
    assert.equal(1, bridge.store.governor:snapshot(102).quota.liveScenePlayers)
    hooks.onPlayerRemoving(runtimeInstance, player)
    snapshot = bridge.store.governor:snapshot(102)
    assert.are.equal(100, snapshot.quota.readLimit)
    assert.are.equal(0, snapshot.quota.liveScenePlayers)
  end)

  -- 单文件共享的多协程可控时钟桥接构造器，使用单调时钟与自增 timerSeq 保证同刻唤醒顺序确定。
  local function new_async_bridge(backend, clock, opts)
    local timers = {}
    local timerSeq = 0
    local services = {
      World = { GetServerTime = function() return clock.now end },
      RunService = { IsStudio = function() return true end },
      Task = {
        Spawn = function(_, fn)
          local co = coroutine.create(fn)
          local ok, err = coroutine.resume(co)
          if not ok then error(err, 0) end
        end,
        Wait = function(_, seconds)
          local co = coroutine.running()
          timerSeq = timerSeq + 1
          timers[#timers + 1] = { at = clock.now + (seconds or 0), seq = timerSeq, co = co }
          coroutine.yield()
        end,
      },
    }
    local env = setmetatable({
      game = {
        GetService = function(_, name) return services[name] end,
        BindToClose = function(_, fn) services.closeFn = fn end,
      },
      print = function() end,
    }, { __index = _G })
    local boot_context = assert(loadfile("server/host/boot_context.lua", "t", env))()
    env.require = function(name)
      if name == "server.host.boot_context" then return boot_context end
      return require(name)
    end
    local bridgeModule = assert(loadfile("server/host/datastore_bridge.lua", "t", env))()
    local cfg = {
      storage = backend:open_handle(
        opts.dataStoreName or "se_cannon100_governor_test",
        opts.testScope or "governor_scope",
        opts.writerTag or "async"
      ),
      testScope = opts.testScope or "governor_scope",
      dataStoreName = opts.dataStoreName or "se_cannon100_governor_test",
      environment = "studio_test",
      nowClock = function() return clock.now end,
    }
    for k, v in pairs(opts) do
      if k ~= "writerTag" then cfg[k] = v end
    end
    local bridge = bridgeModule.new(cfg)
    local function drain_until(limitNow, maxSteps)
      local steps = 0
      while #timers > 0 do
        steps = steps + 1
        assert.is_true(steps <= (maxSteps or 400), "async timer loop guard exceeded")
        table.sort(timers, function(a, b)
          if a.at ~= b.at then return a.at < b.at end
          return a.seq < b.seq
        end)
        if limitNow and timers[1].at > limitNow then break end
        local nextTimer = table.remove(timers, 1)
        if nextTimer.at > clock.now then clock.now = nextTimer.at end
        local ok, err = coroutine.resume(nextTimer.co)
        if not ok then error(err, 0) end
      end
    end
    return bridge, bridgeModule, services, timers, drain_until
  end

  it("I-1 #98 单实连 31 机器人离场释放遇 312 跨窗恢复：实连计数、读写准入、续租保留、丢回包回读、补写幂等、旧写隔离与关服截止", function()
    local backend = datastore_fixture.new()
    local clock = { now = 60 }
    local bridge, bridgeModule, _, _, drain_until = new_async_bridge(backend, clock, {
      writerTag = "m2-312",
      leaseTtlSeconds = 45,
      leaseRenewIntervalSeconds = 32,
      throttleWindowSeconds = 60,
      scenePlayerQuota = true,
    })
    local store = bridge.store
    local hooks = bridgeModule.create_runtime_hooks(bridge, {})
    local runtimeInstance = { registry = {} }
    local realPlayer = { UserId = "real_player" }
    hooks.onPlayerJoined(runtimeInstance, realPlayer, nil)

    -- 单实连与 31 艘机器人依次建档，期间推进到下一个固定窗 [120, 180) 并为实连玩家续租保活。
    local realAccount = account("real_player", "entry:1")
    assert.is_true(store:acquire_entry(realAccount, clock.now).ok)
    clock.now = 95
    assert.is_true(store:renew_lease(realAccount.accountKey, realAccount.entryId, clock.now).ok)
    local bots = {}
    for i = 1, 31 do
      if i == 16 then
        clock.now = 120
        assert.is_true(store:renew_lease(realAccount.accountKey, realAccount.entryId, clock.now).ok)
      end
      local bot = {
        accountKey = "bot_load_" .. i,
        entryId = "entry:" .. (i + 1),
        ownerId = "owner-bot-" .. i,
        actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
      }
      bots[i] = bot
      assert.is_true(store:acquire_entry(bot, clock.now).ok)
    end
    clock.now = 139
    assert.is_true(store.governor:snapshot(clock.now).quota.reserved > 0)

    -- 注入故障：bot 14（无离场补写，直走释放）在 release_entry 触发 312 冷却至 180s；
    -- bot 15 跨窗补写丢回包触发无缓存回读；bot 31 冷却期间被新写者接管验证旧写隔离。
    local bot14Key = profile_schema.build_storage_key(bots[14].accountKey, constants.ACTOR_KINDS.LOCAL_BOT)
    local bot15Key = profile_schema.build_storage_key(bots[15].accountKey, constants.ACTOR_KINDS.LOCAL_BOT)
    backend:queue_update_fault(bot14Key, {
      kind = "before_transform_error",
      code = 312,
      message = "[DataStore.UpdateAsync] error code=312 msg=",
    })
    backend:queue_update_fault(bot15Key, { kind = "unknown_after_commit", message = "reply_lost" })

    local pauseAppliedCount = {}
    local settled = {}
    for i = 1, 31 do
      local bot = bots[i]
      local needsPause = i <= 24 and i ~= 14
      local pauseOpId = "leave_pause:" .. bot.entryId
      bridge:schedule_leave_save({
        accountKey = bot.accountKey,
        entryId = bot.entryId,
        actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
        beforeRelease = needsPause and function(nowSeconds)
          local res = store:apply_account_mutation({
            accountKey = bot.accountKey,
            entryId = bot.entryId,
            opId = pauseOpId,
            opType = "revival_pause",
            mutator = function(draft)
              pauseAppliedCount[bot.accountKey] = (pauseAppliedCount[bot.accountKey] or 0) + 1
              draft.testProgress = draft.testProgress + 1
              return true, { paused = true }
            end,
          }, nowSeconds)
          if not res.ok then return profile_store.failure_receipt(pauseOpId, res) end
          return nil
        end or nil,
      }, function(result)
        settled[i] = result
      end)
    end

    -- 312 已由 bot 14 释放阶段触发并冷却至 180s；验证冷却期内普通读/写均被本地准入拒绝且实连计数不因失权清场归零。
    assert.is_true(store.governor:is_cooling_down(clock.now))
    assert.are.equal(180, store.governor:snapshot(clock.now).cooldownUntilSeconds)
    local deniedRead = store:read_account_profile({
      accountKey = realAccount.accountKey,
      actorKind = constants.ACTOR_KINDS.PLAYER,
      nowSeconds = clock.now,
    })
    assert.is_false(deniedRead.ok)
    assert.is_true(deniedRead.notDispatched)
    local deniedWrite = store:apply_account_mutation({
      accountKey = realAccount.accountKey,
      entryId = realAccount.entryId,
      opId = "cooldown-blocked-write",
      opType = "shop_purchase",
      mutator = progress(99),
    }, clock.now)
    assert.is_false(deniedWrite.ok)
    assert.is_true(deniedWrite.notDispatched)
    hooks.onSessionCleanup(runtimeInstance, nil, nil)
    assert.are.equal(1, store.governor:snapshot(clock.now).quota.liveScenePlayers)

    -- 模拟 bot 31 租约在冷却期间到期并被另一台服务器新持有者接管。
    local takeoverStore = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "other-server"),
      isolation = isolation(),
      nowClock = function() return clock.now end,
      leaseTtlSeconds = 45,
    })
    clock.now = 170
    local takeover = takeoverStore:acquire_entry({
      accountKey = bots[31].accountKey,
      entryId = "entry:takeover-31",
      ownerId = "owner-other-31",
      actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
    }, clock.now)
    assert.is_true(takeover.ok)
    assert.are.equal(2, takeover.epoch)

    -- 推进可控时钟跨过 180s 固定窗边界并排空所有异步重试。
    drain_until(230)

    local finalQuota = store.governor:snapshot(clock.now).quota
    assert.are.equal(1, finalQuota.liveScenePlayers)
    assert.are.equal(1, finalQuota.peakScenePlayers)
    assert.are.equal(100, finalQuota.readLimit)
    assert.are.equal(100, finalQuota.writeLimit)
    assert.are.equal(0, #store:list_pending_save_tasks())
    assert.are.equal(0, #store:list_unresolved_saves())

    -- 核对 1..30 份冷读释放回执与补写幂等；bot 15 经无缓存回读收敛；bot 31 旧写者被隔离、新租约未受损。
    local coldStore = profile_store.new({
      storage = backend:open_handle("se_cannon100_governor_test", "governor_scope", "cold-reader"),
      isolation = isolation(),
      nowClock = function() return clock.now end,
    })
    for i = 1, 30 do
      local bot = bots[i]
      assert.is_true(settled[i] and settled[i].ok, "bot " .. i .. " 应在跨窗后完成释放")
      local cold = coldStore:read_account_profile({
        accountKey = bot.accountKey,
        actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
        nowSeconds = clock.now,
      })
      assert.is_true(cold.ok and cold.found)
      assert.is_nil(cold.record.lease.ownerId)
      assert.are.equal(bot.entryId, cold.record.lease.releaseReceipt.entryId)
      if i <= 24 and i ~= 14 then
        assert.are.equal(1, cold.record.testProgress)
        assert.are.equal(1, pauseAppliedCount[bot.accountKey])
      end
    end
    assert.is_false(settled[31].ok)
    assert.are.equal(profile_schema.CANCEL_REASON.LEASE_LOST, settled[31].reason)
    local cold31 = coldStore:read_account_profile({
      accountKey = bots[31].accountKey,
      actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
      nowSeconds = clock.now,
    })
    assert.are.equal("owner-other-31", cold31.record.lease.ownerId)
    assert.are.equal("entry:takeover-31", cold31.record.lease.entryId)
    assert.are.equal(0, cold31.record.testProgress)
    -- 确认 bot15 跨窗补写丢回包后由原写者触发 UseCache=false 且 WithKeyInfo=true 的无缓存回读，且不重复提交。
    local bot15Readbacks, bot15Updates = 0, 0
    for _, call in ipairs(backend.calls) do
      if call.writerTag == "m2-312" and call.storageKey == bot15Key then
        if call.op == "get" and call.useCache == false and call.withKeyInfo == true then
          bot15Readbacks = bot15Readbacks + 1
        elseif call.op == "update" then
          bot15Updates = bot15Updates + 1
        end
      end
    end
    assert.are.equal(2, bot15Readbacks)
    assert.are.equal(3, bot15Updates)

    -- 验证关服截止约束：在 closing 下遇 312 且窗界超 30 秒截止时，不跨过截止空等并留存未决线索。
    local closeBridge = new_bridge(backend, { now = 250 }, {
      throttleWindowSeconds = 60,
      shutdownWaitTimeoutSeconds = 30,
      scenePlayerQuota = true,
    })
    local gamma = account("gamma", "entry:gamma")
    assert.is_true(closeBridge.store:acquire_entry(gamma, 250).ok)
    closeBridge.closing = true
    closeBridge.closeDeadline = 280
    backend:queue_update_fault("gamma", {
      kind = "before_transform_error",
      code = 312,
      message = "[DataStore.UpdateAsync] error code=312 msg=",
    })
    local closeResult
    closeBridge:schedule_leave_save({
      accountKey = gamma.accountKey,
      entryId = gamma.entryId,
    }, function(res) closeResult = res end)
    assert.is_false(closeResult.ok)
    assert.are.equal(1, #closeBridge.store:list_unresolved_saves())
    assert.are.equal("gamma", closeBridge.store:list_unresolved_saves()[1].accountKey)
  end)

  it("I-2 #98 跨窗等待离场期间租约到期，残存普通写（含丢回包回读）与在途续租不得破坏离场补写与释放", function()
    local backend = datastore_fixture.new()
    local clock = { now = 60 }
    local bridge, _, _, _, drain_until = new_async_bridge(backend, clock, {
      writerTag = "leave-race",
      leaseTtlSeconds = 45,
      throttleWindowSeconds = 60,
    })
    local store = bridge.store
    local bot21 = {
      accountKey = "bot_load_21",
      entryId = "entry:22",
      ownerId = "owner-21",
      actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
    }
    assert.is_true(store:acquire_entry(bot21, clock.now).ok)

    -- 模拟前置任务占住 bot_load_21 账号队列并等待跨窗（超过 expiresAt=105 到 120s）。
    clock.now = 90
    store:enqueue_account_task(bot21.accountKey, bot21.entryId, "blocker", function()
      bridge:_wait(30)
    end)
    bridge:_pump_account_queue(bot21.accountKey)

    -- 在离场前已入队的普通业务写（leaving=false）排在 blocker 之后。
    local staleResult
    bridge:enqueue_write(nil, {
      accountKey = bot21.accountKey,
      entryId = bot21.entryId,
      opId = "stale-normal-write",
      opType = "test_progress",
      mutator = progress(1),
    }, function(s, params, now)
      return s:apply_account_mutation(params, now)
    end, function(res) staleResult = res end)

    -- bot_load_21 在 t=91 离场登记补写与释放。
    clock.now = 91
    local leaveSettled
    bridge:schedule_leave_save({
      accountKey = bot21.accountKey,
      entryId = bot21.entryId,
      actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
      beforeRelease = function(now)
        local r = store:apply_account_mutation({
          accountKey = bot21.accountKey,
          entryId = bot21.entryId,
          opId = "leave-final-21",
          opType = "revival_pause",
          mutator = progress(10),
        }, now)
        if not r.ok then return profile_store.failure_receipt("leave-final-21", r) end
      end,
    }, function(res) leaveSettled = res end)

    drain_until(200)

    assert.is_false(staleResult.ok)
    assert.is_true(leaveSettled and leaveSettled.ok, tostring(leaveSettled and leaveSettled.reason))
    assert.are.equal(0, #store:list_unresolved_saves())
    local cold = store:read_account_profile({
      accountKey = bot21.accountKey,
      actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
      nowSeconds = clock.now,
    })
    assert.is_true(cold.ok and cold.found)
    assert.is_nil(cold.record.lease.ownerId)
    assert.are.equal(bot21.entryId, cold.record.lease.releaseReceipt.entryId)
    assert.are.equal(10, cold.record.testProgress)

    -- 另验：离场任务登记后，在途续租返回 LEASE_EXPIRED 或残存普通写丢回包后回读发现“同租约已过期但已提交”，
    -- 均不得清除 activeLeases 阻断释放；只有远端易主才清掉本地租约。
    local bot22 = {
      accountKey = "bot_load_22",
      entryId = "entry:23",
      ownerId = "owner-22",
      actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
    }
    clock.now = 120
    assert.is_true(store:acquire_entry(bot22, clock.now).ok)
    local key22 = profile_schema.build_storage_key(bot22.accountKey, constants.ACTOR_KINDS.LOCAL_BOT)
    local task22 = store:register_leave_save_task(bot22, clock.now)
    -- 模拟 t=125 普通写已提交但丢回包且首轮回读遇 311 推迟，到 t=170（已过期但远端同租约）触发二次回读核对。
    clock.now = 125
    backend:queue_update_fault(key22, { kind = "unknown_after_commit", message = "reply_lost" })
    backend:queue_get_fault(key22, { kind = "error", code = 311, message = "[DataStore.GetAsync] error code=311 msg=" })
    local lostReply = store:apply_account_mutation({
      accountKey = bot22.accountKey,
      entryId = bot22.entryId,
      opId = "ordinary-commit-lost",
      opType = "shop_purchase",
      mutator = progress(7),
    }, clock.now)
    assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, lostReply.status)
    clock.now = 180
    local reconcileRes = store:apply_account_mutation({
      accountKey = bot22.accountKey,
      entryId = bot22.entryId,
      opId = "ordinary-second-write",
      opType = "shop_purchase",
      mutator = progress(8),
    }, clock.now)
    assert.is_false(reconcileRes.ok)
    assert.is_not_nil(store:get_active_lease(bot22.accountKey))
    local expiredRenew = store:renew_lease(bot22.accountKey, bot22.entryId, clock.now)
    assert.are.equal(profile_schema.CANCEL_REASON.LEASE_EXPIRED, expiredRenew.reason)
    assert.is_not_nil(store:get_active_lease(bot22.accountKey))
    assert.is_true(store:run_leave_save_task(task22.taskKey, clock.now).ok)
    assert.is_nil(store:get_active_lease(bot22.accountKey))
  end)

  it("I-3 #98 离场前置写入借用在线击杀方队列跨窗等待时，不得阻塞击杀方自身续租且区间末段续租失败不误早退", function()
    local backend = datastore_fixture.new()
    local clock = { now = 60 }
    local bridge, _, _, _, drain_until = new_async_bridge(backend, clock, {
      testScope = "m1_prereq_renew_race",
      writerTag = "prereq",
      throttleWindowSeconds = 60,
      readQuotaPerWindow = 10,
      writeQuotaPerWindow = 10,
      reservedQuotaPerLease = 1,
      leaseTtlSeconds = 45,
      leaseRenewIntervalSeconds = 15,
    })
    local store = bridge.store

    local killer = {
      accountKey = "real_killer",
      entryId = "entry:1",
      ownerId = "owner-k",
      actorKind = constants.ACTOR_KINDS.PLAYER,
    }
    local v1 = {
      accountKey = "bot_v1",
      entryId = "entry:2",
      ownerId = "owner-v1",
      actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
    }
    local v2 = {
      accountKey = "bot_v2",
      entryId = "entry:3",
      ownerId = "owner-v2",
      actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
    }
    assert.is_true(store:acquire_entry(killer, clock.now).ok)
    assert.is_true(store:acquire_entry(v1, clock.now).ok)
    assert.is_true(store:acquire_entry(v2, clock.now).ok)

    -- t=75 三船各续一次租（killer expiresAt=120，下次续租 t=90），把本窗配额用到 9/10，仅留 1 个续租预留槽。
    clock.now = 75
    assert.is_true(store:renew_lease(killer.accountKey, killer.entryId, clock.now).ok)
    assert.is_true(store:renew_lease(v1.accountKey, v1.entryId, clock.now).ok)
    assert.is_true(store:renew_lease(v2.accountKey, v2.entryId, clock.now).ok)
    assert.are.equal(9, store.governor:snapshot(clock.now).quota.readsUsed)

    -- t=101 两名被击沉 bot 离场，均带对在线击杀方的 prerequisite；距新窗 t=120 还有 19 秒，击杀方将于 t=120 过期。
    clock.now = 101
    local settled = {}
    local function leave_victim(victim, tag)
      bridge:schedule_leave_save({
        accountKey = victim.accountKey,
        entryId = victim.entryId,
        actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
        prerequisite = {
          accountKey = killer.accountKey,
          entryId = killer.entryId,
          write = function(now)
            local active = store:get_active_lease(killer.accountKey)
            if not active or active.entryId ~= killer.entryId then
              return { opId = "clue-" .. tag, reason = "killer_lease_changed" }
            end
            local r = store:apply_account_mutation({
              accountKey = killer.accountKey,
              entryId = killer.entryId,
              opId = "clue-" .. tag,
              opType = "register_kill_clue",
              mutator = progress(100),
            }, now)
            if not r.ok then return profile_store.failure_receipt("clue-" .. tag, r) end
          end,
        },
        beforeRelease = function(now)
          local r = store:apply_account_mutation({
            accountKey = victim.accountKey,
            entryId = victim.entryId,
            opId = "death-" .. tag,
            opType = "confirm_kill_death",
            mutator = progress(50),
          }, now)
          if not r.ok then return profile_store.failure_receipt("death-" .. tag, r) end
        end,
      }, function(res) settled[tag] = res end)
    end

    leave_victim(v1, "v1")
    leave_victim(v2, "v2")
    drain_until(200)

    assert.is_true(settled.v1 and settled.v1.ok, tostring(settled.v1 and settled.v1.reason))
    assert.is_true(settled.v2 and settled.v2.ok, tostring(settled.v2 and settled.v2.reason))
    assert.are.equal(0, #store:list_unresolved_saves())
    local killerLease = store:get_active_lease(killer.accountKey)
    assert.is_not_nil(killerLease)
    assert.is_true(killerLease.expiresAtSeconds > clock.now)
    for _, victim in ipairs({ v1, v2 }) do
      local cold = store:read_account_profile({
        accountKey = victim.accountKey,
        actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
        nowSeconds = clock.now,
      })
      assert.is_true(cold.ok and cold.found)
      assert.is_nil(cold.record.lease.ownerId)
      assert.are.equal(victim.entryId, cold.record.lease.releaseReceipt.entryId)
    end

    -- 回归 Spec #6：区间末段（dueAt 恰落于等待结束点）续租遇临时故障时，wait_for_retry 不得返回 false 中断跨窗重试。
    local clock2 = { now = 300 }
    local bridge2, _, _, _, drain2 = new_async_bridge(backend, clock2, {
      testScope = "m1_prereq_edge",
      writerTag = "prereq-edge",
      throttleWindowSeconds = 60,
      readQuotaPerWindow = 6,
      writeQuotaPerWindow = 6,
      reservedQuotaPerLease = 1,
      leaseTtlSeconds = 45,
      leaseRenewIntervalSeconds = 16,
    })
    local store2 = bridge2.store
    local k2 = { accountKey = "edge_killer", entryId = "entry:k2", ownerId = "ok2", actorKind = constants.ACTOR_KINDS.PLAYER }
    local v3 = { accountKey = "edge_v3", entryId = "entry:v3", ownerId = "ov3", actorKind = constants.ACTOR_KINDS.LOCAL_BOT }
    assert.is_true(store2:acquire_entry(k2, 300).ok)
    assert.is_true(store2:acquire_entry(v3, 300).ok)
    clock2.now = 344
    assert.is_true(store2:renew_lease(k2.accountKey, k2.entryId, 344).ok)
    assert.is_true(store2:renew_lease(v3.accountKey, v3.entryId, 344).ok)
    -- readsUsed=6/6，k2 的 nextDue=360（恰等于窗边界 360）；t=346 触发 v3 离场，prerequisite 须等 14s 到 360。
    clock2.now = 346
    local k2Key = profile_schema.build_storage_key(k2.accountKey, constants.ACTOR_KINDS.PLAYER)
    backend:queue_update_fault(k2Key, { kind = "before_transform_error", message = "transient_edge_error" })
    local settled3
    bridge2:schedule_leave_save({
      accountKey = v3.accountKey,
      entryId = v3.entryId,
      actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
      prerequisite = {
        accountKey = k2.accountKey,
        entryId = k2.entryId,
        write = function(now)
          local r = store2:apply_account_mutation({
            accountKey = k2.accountKey,
            entryId = k2.entryId,
            opId = "clue-v3",
            opType = "register_kill_clue",
            mutator = progress(1),
          }, now)
          if not r.ok then return profile_store.failure_receipt("clue-v3", r) end
        end,
      },
    }, function(res) settled3 = res end)
    drain2(420)
    assert.is_true(settled3 and settled3.ok, tostring(settled3 and settled3.reason))
    assert.are.equal(0, #store2:list_unresolved_saves())
  end)

  it("离场 prerequisite 失败时仍执行本账号 beforeRelease 的历史榜等补写", function()
    local backend = datastore_fixture.new()
    local clock = { now = 60 }
    local bridge, _, _, _, drain_until = new_async_bridge(backend, clock, {
      testScope = "m1_prereq_before_release",
      writerTag = "prereq-before",
      throttleWindowSeconds = 60,
      readQuotaPerWindow = 10,
      writeQuotaPerWindow = 10,
      reservedQuotaPerLease = 1,
      leaseTtlSeconds = 45,
      leaseRenewIntervalSeconds = 16,
    })
    local store = bridge.store
    local killer = {
      accountKey = "prereq_before_killer",
      entryId = "entry:killer",
      ownerId = "owner-killer",
      actorKind = constants.ACTOR_KINDS.PLAYER,
    }
    local victim = {
      accountKey = "prereq_before_victim",
      entryId = "entry:victim",
      ownerId = "owner-victim",
      actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
    }
    assert.is_true(store:acquire_entry(killer, clock.now).ok)
    assert.is_true(store:acquire_entry(victim, clock.now).ok)
    local finishCalls = 0
    local settled
    bridge:schedule_leave_save({
      accountKey = victim.accountKey,
      entryId = victim.entryId,
      actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
      prerequisite = {
        accountKey = killer.accountKey,
        entryId = killer.entryId,
        write = function()
          return { reason = "killer_lease_changed" }
        end,
      },
      beforeRelease = function(now)
        finishCalls = finishCalls + 1
        local result = store:apply_account_mutation({
          accountKey = victim.accountKey,
          entryId = victim.entryId,
          opId = "victim-finish",
          opType = "confirm_kill_death",
          mutator = progress(1),
        }, now)
        if not result.ok then return profile_store.failure_receipt("victim-finish", result) end
      end,
    }, function(result) settled = result end)
    drain_until(140)
    assert.are.equal(1, finishCalls)
    assert.is_not_nil(settled)
  end)
end)
