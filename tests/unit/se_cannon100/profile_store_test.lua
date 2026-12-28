local constants = require("common.core.constants")
local profile_schema = require("server.rules.profile_schema")
local profile_store = require("server.rules.profile_store")
local datastore_fixture = require("tests.support.datastore_fixture")

local function base_isolation(alias)
  return {
    mapId = "m0_test_map",
    environment = "studio_test",
    dataStoreName = "se_cannon100_m0_test",
    testScope = "m0_scope_a",
    testAccountAlias = alias or "test_alpha",
  }
end

describe("server.rules.profile_schema 与 profile_store", function()
  it("释放清除活动租约后凭原请求身份只读重放已确认回执", function()
    for _, loseReply in ipairs({ false, true }) do
      local backend = datastore_fixture.new()
      local storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "release")
      local store = profile_store.new({ storage = storage, isolation = base_isolation() })
      local acquired = store:acquire_entry({ accountKey = "alpha", entryId = "entry", ownerId = "owner" }, 100)
      assert.is_true(acquired.ok)
      local mutations = 0
      local params = {
        accountKey = "alpha", entryId = "entry", ownerId = "owner", expectedEpoch = acquired.epoch,
        requestId = "release-1", opId = "last",
        finalMutator = function(draft)
          mutations = mutations + 1
          draft.wallet.beriBalance = 7
          return true, { beri = 7 }
        end,
      }
      if loseReply then backend:queue_update_fault("alpha", { kind = "unknown_after_commit" }) end
      local first = store:release_entry(params, 105)
      assert.is_true(first.ok)
      assert.is_nil(store:get_active_lease("alpha"))
      local calls = #backend.calls
      local replay = store:release_entry({
        accountKey = "alpha", entryId = "entry", ownerId = "owner", expectedEpoch = acquired.epoch,
        requestId = "release-1",
      }, 110)
      assert.is_true(replay.ok)
      assert.are.equal(first.status, replay.status)
      assert.are.equal("last", replay.opId)
      assert.are.equal(first.revision, replay.revision)
      assert.are.same(first.opResult, replay.opResult)
      assert.are.same(first.profile, replay.profile)
      assert.are.equal(calls + 1, #backend.calls)
      assert.are.equal("get", backend.calls[calls + 1].op)
      assert.are.equal(1, mutations)

      for _, mismatch in ipairs({
        { ownerId = "other" }, { expectedEpoch = acquired.epoch + 1 }, { requestId = "release-2" },
        { opId = "other-op" },
      }) do
        local wrong = profile_schema.deep_copy(params)
        for key, value in pairs(mismatch) do wrong[key] = value end
        assert.are.equal("lease_lost", store:release_entry(wrong, 111).reason)
        assert.are.equal("get", backend.calls[#backend.calls].op)
      end
      assert.are.equal(1, mutations)
    end
  end)

  it("释放未知回读挂起期间撤销快照资格，回读确认后恢复或清除", function()
    for _, fault in ipairs({ "unknown_not_committed", "unknown_after_commit" }) do
      local backend = datastore_fixture.new()
      local storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "release")
      local store = profile_store.new({ storage = storage, isolation = base_isolation() })
      local params = { accountKey = "alpha", entryId = "entry", ownerId = "owner" }
      assert.is_true(store:acquire_entry(params, 100).ok)
      assert.is_not_nil(store:get_confirmed_lease("alpha", 105))
      backend:queue_update_fault("alpha", { kind = fault })
      local get = storage.get
      storage.get = function(...)
        coroutine.yield()
        return get(...)
      end
      local result
      local worker = coroutine.create(function() result = store:release_entry(params, 105) end)
      assert(coroutine.resume(worker))
      assert.are.equal("suspended", coroutine.status(worker))
      assert.is_nil(store:get_confirmed_lease("alpha", 105))
      assert(coroutine.resume(worker))
      assert.are.equal("dead", coroutine.status(worker))
      if fault == "unknown_after_commit" then
        assert.is_true(result.ok)
        assert.is_nil(store:get_active_lease("alpha"))
      else
        assert.is_false(result.ok)
        assert.is_not_nil(store:get_confirmed_lease("alpha", 105))
      end
    end
  end)

  it("离场回执只允许同持有者同请求重放，且不再改档", function()
    local backend = datastore_fixture.new()
    local storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "release")
    local store = profile_store.new({ storage = storage, isolation = base_isolation() })
    assert.is_true(store:acquire_entry({ accountKey = "alpha", entryId = "entry", ownerId = "owner" }, 100).ok)
    local mutations = 0
    local params = {
      accountKey = "alpha", entryId = "entry", opId = "last",
      finalMutator = function(draft)
        mutations = mutations + 1
        draft.wallet.beriBalance = 7
        return true, { beri = 7 }
      end,
    }
    backend:queue_update_fault("alpha", { kind = "unknown_after_commit" })
    backend:queue_get_fault("alpha", { message = "DataStore.GetAsync 311 NormalReadSpaceThrottle" })
    assert.is_false(store:release_entry(params, 105).ok)
    local before, beforeKey = backend:peek_raw("se_cannon100_m0_test", "m0_scope_a", "alpha")
    local differentOwner, denied = profile_store.compute_release_transition(before, {
      ownerId = "other", entryId = "entry", expectedEpoch = 1, opId = "last", nowSeconds = 109,
      finalMutator = params.finalMutator,
    })
    assert.is_nil(differentOwner)
    assert.are.equal(profile_schema.CANCEL_REASON.LEASE_LOST, denied.reason)
    local differentRequest = profile_store.compute_release_transition(before, {
      ownerId = "owner", entryId = "entry", expectedEpoch = 1, opId = "different", nowSeconds = 109,
      finalMutator = params.finalMutator,
    })
    assert.is_nil(differentRequest)
    local replay = store:release_entry(params, 110)
    assert.is_true(replay.ok)
    assert.are.same({ beri = 7 }, replay.opResult)
    local after, afterKey = backend:peek_raw("se_cannon100_m0_test", "m0_scope_a", "alpha")
    assert.are.same(before, after)
    assert.are.equal(beforeKey.Version, afterKey.Version)
    assert.are.equal(1, mutations)
  end)

  it("离场补写已确认超时时不发释放写也不报告远端释放", function()
    local backend = datastore_fixture.new()
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "close"),
      isolation = base_isolation(),
    })
    local account = { accountKey = "alpha", entryId = "entry", ownerId = "owner" }
    assert.is_true(store:acquire_entry(account, 100).ok)
    local task = store:register_leave_save_task(account, 100)
    local calls = #backend.calls
    local result = store:run_leave_save_task(task.taskKey, 130, { reason = "shutdown_timeout", opId = "write" })
    assert.are.equal("shutdown_timeout", result.reason)
    assert.is_false(result.remoteReleased)
    assert.are.equal(calls, #backend.calls)
    assert.are.equal("owner", backend:peek_raw("se_cannon100_m0_test", "m0_scope_a", "alpha").lease.ownerId)
    assert.are.equal("write", store:list_unresolved_saves()[1].opId)
  end)

  it("旧租约到期立即停控，未确认续期至最晚可能到期仍无法回读就失权", function()
    local backend = datastore_fixture.new()
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "old"),
      isolation = base_isolation(), leaseTtlSeconds = 30,
    })
    assert.is_true(store:acquire_entry({ accountKey = "alpha", entryId = "old", ownerId = "old" }, 100).ok)
    backend:queue_update_fault("alpha", { kind = "unknown_not_committed" })
    backend:queue_get_fault("alpha", { message = "311 NormalReadSpaceThrottle" })
    assert.is_false(store:renew_lease("alpha", "old", 125).ok)
    local nextStore = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "new"),
      isolation = base_isolation(),
    })
    assert.are.equal(2, nextStore:acquire_entry({ accountKey = "alpha", entryId = "new", ownerId = "new" }, 130).epoch)
    assert.is_true(store:allows_session_actions("alpha", "old", 129.99))
    assert.is_false(store:allows_session_actions("alpha", "old", 130))
    backend:queue_get_fault("alpha", { message = "311 NormalReadSpaceThrottle" })
    assert.is_true(store:renew_lease("alpha", "old", 150).leaseUnconfirmed)
    local calls = #backend.calls
    assert.are.equal(profile_schema.CANCEL_REASON.LEASE_EXPIRED, store:renew_lease("alpha", "old", 155).reason)
    assert.is_nil(store:get_active_lease("alpha"))
    assert.are.equal(calls, #backend.calls)
  end)

  it("同一次平台更新重入转换使用同一时刻", function()
    local backend = datastore_fixture.new()
    local storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "retry")
    local update = storage.update
    local now, reenter = 100, false
    storage.update = function(key, transform)
      return update(key, function(record, info)
        if not reenter then return transform(record, info) end
        local first = transform(record, info)
        now = 130
        local second = transform(record, info)
        assert.are.same(first, second)
        return second
      end)
    end
    local store = profile_store.new({
      storage = storage, isolation = base_isolation(), leaseTtlSeconds = 30,
      nowClock = function() return now end,
    })
    assert.is_true(store:acquire_entry({ accountKey = "alpha", entryId = "entry", ownerId = "owner" }, 100).ok)
    now, reenter = 129, true
    assert.are.equal(159, store:renew_lease("alpha", "entry", 129).expiresAtSeconds)
  end)

  it("短租约在首轮错峰和后续续租中仍保留安全余量", function()
    local store = profile_store.new({ isolation = base_isolation(), leaseTtlSeconds = 11, leaseRenewIntervalSeconds = 10 })
    for _, key in ipairs({ "alpha", "bravo", "charlie", "delta" }) do
      assert.is_true(store:acquire_entry({ accountKey = key, entryId = key, ownerId = key }, 100).ok)
    end
    local calls = 0
    for second = 101, 139 do
      store:tick_renewals(second, function(_, _, renew)
        local result = renew(second)
        assert.is_true(result.ok)
        calls = calls + 1
      end)
      for _, key in ipairs({ "alpha", "bravo", "charlie", "delta" }) do
        assert.is_true(store:get_active_lease(key).expiresAtSeconds > second)
      end
    end
    assert.is_true(calls >= 12)
  end)

  it("首次 311 建立共享绝对冷却，复用与冷却内读返回同一剩余时间且小于一秒", function()
    local backend = datastore_fixture.new()
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "cooldown"),
      isolation = base_isolation(),
    })
    local highest = 0
    for index = 1, 8 do
      local key, now = "phase" .. index, index * 100
      backend:queue_get_fault(key, { message = "311 NormalReadSpaceThrottle" })
      local first = store:read_account_profile({ accountKey = key, nowSeconds = now })
      local second = store:read_account_profile({ accountKey = key, nowSeconds = now })
      assert.is_true(first.throttled)
      assert.are.equal(second.retryAfterSeconds, first.retryAfterSeconds)
      highest = math.max(highest, first.retryAfterSeconds)
    end
    assert.is_true(highest < 3)
    assert.are.equal(8, #backend.calls)
  end)

  it("并发 311 合并为同一绝对冷却，冷却内零派发且到期只放一个探测请求", function()
    local backend = datastore_fixture.new()
    local storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "governor")
    local now = 100
    local store = profile_store.new({
      storage = storage,
      isolation = base_isolation(),
      nowClock = function() return now end,
      leaseTtlSeconds = 45,
    })
    local alpha = { accountKey = "alpha", entryId = "entry-a", ownerId = "owner-a" }
    local bravo = { accountKey = "bravo", entryId = "entry-b", ownerId = "owner-b" }
    assert.is_true(store:acquire_entry(alpha, now).ok)
    assert.is_true(store:acquire_entry(bravo, now).ok)
    local update = storage.update
    local held, dispatches = {}, 0
    function storage.update(key, transform)
      dispatches = dispatches + 1
      if held[key] then
        held[key] = nil
        coroutine.yield("dispatched")
      end
      return update(key, transform)
    end
    local function mutation(accountKey, entryId, opId)
      return store:apply_account_mutation({
        accountKey = accountKey, entryId = entryId, opId = opId, opType = "test_progress",
        mutator = function(draft)
          draft.testProgress = draft.testProgress + 1
          return true, { progress = draft.testProgress }
        end,
      }, now)
    end
    backend:queue_update_fault("alpha", {
      kind = "before_transform_error", message = "DataStore.GetAsync 311 NormalReadSpaceThrottle",
    })
    backend:queue_update_fault("bravo", {
      kind = "before_transform_error", message = "DataStore.GetAsync 311 NormalReadSpaceThrottle",
    })
    now = 105
    held.alpha, held.bravo = true, true
    local firstResult, secondResult
    local first = coroutine.create(function() firstResult = mutation("alpha", "entry-a", "wave-a") end)
    local second = coroutine.create(function() secondResult = mutation("bravo", "entry-b", "wave-b") end)
    assert.are.same({ true, "dispatched" }, { coroutine.resume(first) })
    assert.are.same({ true, "dispatched" }, { coroutine.resume(second) })
    assert.are.equal(2, dispatches)
    assert(coroutine.resume(first))
    assert.is_false(firstResult.ok)
    assert.is_true(firstResult.throttled)
    assert.is_false(firstResult.transformRan)
    assert.are.equal("update_error_unknown", firstResult.reason)
    assert.are.equal(2, firstResult.retryAfterSeconds)

    now = 105.5
    assert(coroutine.resume(second))
    assert.is_true(coroutine.status(second) == "dead")
    assert.is_true(secondResult.throttled)
    assert.is_false(secondResult.transformRan)
    assert.is_true(math.abs(secondResult.retryAfterSeconds - 1.5) < 1e-9,
      "同一波并发 311 必须复用首个请求建立的绝对截止点")
    assert.are.equal(2, dispatches)

    local beforeCooldownCalls = #backend.calls
    local blockedMutation = mutation("alpha", "entry-a", "blocked")
    assert.is_false(blockedMutation.ok)
    assert.is_true(blockedMutation.notDispatched)
    assert.is_false(blockedMutation.transformRan)
    assert.is_true(blockedMutation.throttled)
    assert.is_true(blockedMutation.retryAfterSeconds > 0 and blockedMutation.retryAfterSeconds <= 1.5)
    local blockedRenew = store:renew_lease("alpha", "entry-a", now)
    assert.is_false(blockedRenew.ok)
    assert.is_true(blockedRenew.notDispatched)
    assert.is_false(blockedRenew.transformRan)
    assert.is_true(blockedRenew.retryAfterSeconds > 0)
    local blockedRead = store:read_account_profile({ accountKey = "alpha", nowSeconds = now })
    assert.is_false(blockedRead.ok)
    assert.is_true(blockedRead.throttled)
    assert.is_true(blockedRead.notDispatched)
    local blockedRelease = store:release_entry(alpha, now)
    assert.is_false(blockedRelease.ok)
    assert.is_true(blockedRelease.notDispatched)
    assert.is_false(blockedRelease.transformRan)
    assert.is_true(blockedRelease.retryAfterSeconds > 0 and blockedRelease.retryAfterSeconds <= 1.5)
    assert.are.equal(beforeCooldownCalls, #backend.calls,
      "共享冷却内 get、update、续租、回读与释放都不得派发")
    assert.is_not_nil(store:get_active_lease("alpha"))
    assert.are.equal(145, store:get_active_lease("alpha").expiresAtSeconds)
    assert.are.equal(100, store:get_active_lease("alpha").renewedAtSeconds)

    now = 107.1
    held.alpha = true
    local probeResult
    local probe = coroutine.create(function() probeResult = mutation("alpha", "entry-a", "wave-a") end)
    assert.are.same({ true, "dispatched" }, { coroutine.resume(probe) })
    assert.are.equal(3, dispatches, "到期后仅放出一个探测派发")
    local queued = mutation("bravo", "entry-b", "queued-behind-probe")
    assert.is_false(queued.ok)
    assert.is_true(queued.notDispatched)
    assert.is_false(queued.transformRan)
    assert.is_true(queued.queued)
    assert.is_true(queued.retryAfterSeconds > 0)
    assert.are.equal(3, dispatches, "探测在途时不得并行放开第二批请求")
    assert(coroutine.resume(probe))
    assert.is_true(probeResult.ok)
    local restored = mutation("bravo", "entry-b", "queued-behind-probe")
    assert.is_true(restored.ok)
    assert.are.equal(beforeCooldownCalls + 2, #backend.calls)
  end)

  it("结构化 retry-after 原样延长共享冷却且不截断，冷却跨越租约到期时不派发也不延长租约", function()
    for _, retryCase in ipairs({
      { field = "retryAfterSeconds", value = 120, expected = 120 },
      { field = "RetryAfterMs", value = 2500, expected = 2.5 },
    }) do
      local backend = datastore_fixture.new()
      local now = 100
      local store = profile_store.new({
        storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "retry-after"),
        isolation = base_isolation(),
        nowClock = function() return now end,
        leaseTtlSeconds = 30,
      })
      local account = { accountKey = "alpha", entryId = "entry", ownerId = "owner" }
      now = 105
      assert.is_true(store:acquire_entry(account, now).ok)
      local fault = {
        kind = "before_transform_error",
        message = "DataStore.GetAsync 311 NormalReadSpaceThrottle",
        code = 311,
      }
      fault[retryCase.field] = retryCase.value
      backend:queue_update_fault("alpha", fault)
      local result = store:apply_account_mutation({
        accountKey = "alpha", entryId = "entry", opId = "first", opType = "test_progress",
        mutator = function(draft)
          draft.testProgress = draft.testProgress + 1
          return true
        end,
      }, now)
      assert.is_false(result.ok)
      assert.is_true(result.throttled)
      assert.is_true(math.abs(result.retryAfterSeconds - retryCase.expected) < 1e-9)
      local calls = #backend.calls
      now = 105 + retryCase.expected - 0.001
      local blocked = store:renew_lease("alpha", "entry", now)
      assert.is_true(blocked.notDispatched)
      assert.is_false(blocked.transformRan)
      assert.is_true(blocked.retryAfterSeconds > 0 and blocked.retryAfterSeconds < 0.002)
      assert.are.equal(calls, #backend.calls)
      assert.are.equal(135, store:get_active_lease("alpha").expiresAtSeconds)
      now = 105 + retryCase.expected
      local after = store:apply_account_mutation({
        accountKey = "alpha", entryId = "entry", opId = "first", opType = "test_progress",
        mutator = function(draft)
          draft.testProgress = draft.testProgress + 1
          return true
        end,
      }, now)
      if retryCase.expected < 30 then
        assert.is_true(after.ok)
        assert.are.equal(1, after.profile.testProgress)
        assert.are.equal(calls + 1, #backend.calls)
      else
        -- 冷却跨越租约到期：到期只派发一次探测，变换内按原租约代次拒绝，旧写者不能写入。
        assert.is_false(after.ok)
        assert.are.equal(profile_schema.CANCEL_REASON.LEASE_EXPIRED, after.reason)
        assert.are.equal(calls + 1, #backend.calls)
        assert.are.equal(0, backend:peek_raw("se_cannon100_m0_test", "m0_scope_a", "alpha").testProgress)
        local takeover = store:acquire_entry({
          accountKey = "alpha", entryId = "entry-next", ownerId = "next-owner",
        }, now)
        assert.is_true(takeover.ok)
        assert.is_true(takeover.takeover)
        assert.are.equal(2, takeover.epoch)
      end
    end
  end)

  it("共享冷却内结算、逆转、离场与关服任务全部未派发，且最终提交未知不误报释放并保留 epoch 隔离", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "governor-flows"),
      isolation = base_isolation(),
      nowClock = function() return now end,
      leaseTtlSeconds = 45,
    })
    local alpha = { accountKey = "alpha", entryId = "entry-a", ownerId = "owner-a" }
    local bravo = { accountKey = "bravo", entryId = "entry-b", ownerId = "owner-b" }
    assert.is_true(store:acquire_entry(alpha, now).ok)
    assert.is_true(store:acquire_entry(bravo, now).ok)

    now = 105
    backend:queue_get_fault("charlie", { message = "DataStore.GetAsync 311 NormalReadSpaceThrottle" })
    local throttled = store:read_account_profile({ accountKey = "charlie", nowSeconds = now })
    assert.is_false(throttled.ok)
    assert.is_true(throttled.throttled)
    assert.is_false(throttled.notDispatched == true)
    assert.are.equal(2, throttled.retryAfterSeconds)
    local calls = #backend.calls
    local transforms = 0
    local function count_transform()
      transforms = transforms + 1
      return true, { applied = true }
    end

    for _, opType in ipairs({ "kill_credit", "revive_settle" }) do
      local result = store:apply_account_mutation({
        accountKey = "alpha", entryId = "entry-a", opId = "op-" .. opType, opType = opType,
        mutator = function(draft)
          assert.is_true(count_transform())
          draft.testProgress = draft.testProgress + 1
        end,
      }, now)
      assert.is_false(result.ok, opType)
      assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, result.status, opType)
      assert.is_true(result.notDispatched, opType)
      assert.is_true(result.throttled, opType)
      assert.is_false(result.transformRan, opType)
      assert.are.equal(0, result.attempts, opType)
      assert.is_true(result.retryAfterSeconds > 0, opType)
    end

    local taskA = store:register_leave_save_task({
      accountKey = "alpha", entryId = "entry-a", opId = "leave-a", opType = "leave_save",
      finalMutator = function(draft)
        assert.is_true(count_transform())
        draft.testProgress = draft.testProgress + 1
        return true, { saved = true }
      end,
    }, now)
    local taskB = store:register_leave_save_task({
      accountKey = "bravo", entryId = "entry-b", opId = "leave-b", opType = "leave_save",
      finalMutator = function(draft)
        assert.is_true(count_transform())
        draft.testProgress = draft.testProgress + 1
        return true, { saved = true }
      end,
    }, now)
    local tracker = store:begin_shutdown_tracking(now)
    assert.are.equal(2, #tracker.taskKeys)
    for _, task in ipairs({ taskA, taskB }) do
      local result = store:run_leave_save_task(task.taskKey, now, nil, nil, { deadlineSeconds = 110 })
      assert.is_false(result.ok)
      assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, result.status)
      assert.is_true(result.notDispatched)
      assert.is_false(result.transformRan)
      assert.is_false(result.remoteReleased == true)
    end
    local report = store:finalize_shutdown_tracking(tracker, { nowSeconds = 125, elapsedSeconds = 20 })
    assert.is_true(report.timedOut)
    assert.are.equal(0, report.completedCount)
    assert.are.equal(2, #report.unresolved)
    assert.are.equal(0, transforms, "冷却内未派发时不得执行任何业务或最终提交 transform")
    assert.are.equal(calls, #backend.calls, "冷却内结算、逆转、离场与关服不得派发 get/update")
    assert.are.equal("owner-a", backend:peek_raw("se_cannon100_m0_test", "m0_scope_a", "alpha").lease.ownerId)
    assert.are.equal("owner-b", backend:peek_raw("se_cannon100_m0_test", "m0_scope_a", "bravo").lease.ownerId)
    local admission = store.governor:snapshot(now).admission
    assert.are.equal(1, admission.throttleEvents)
    assert.are.equal(1, admission.rawThrottles)
    assert.are.equal(4, admission.notDispatched)
    assert.are.equal(0, admission.deniedConcurrency)

    -- 冷却到期后最终提交真实派发但结果未知：不得报告已释放，且未决项必须留档。
    now = 107.1
    local zeta = { accountKey = "zeta", entryId = "entry-z", ownerId = "owner-z" }
    assert.is_true(store:acquire_entry(zeta, now).ok)
    local taskZ = store:register_leave_save_task({
      accountKey = "zeta", entryId = "entry-z", opId = "leave-z", opType = "leave_save",
      finalMutator = function(draft)
        draft.testProgress = draft.testProgress + 1
        return true, { saved = true }
      end,
    }, now)
    local shutdown = store:begin_shutdown_tracking(now)
    backend:queue_update_fault("zeta", { kind = "unknown_not_committed", message = "reply_lost" })
    local unknown = store:run_leave_save_task(taskZ.taskKey, now)
    assert.is_false(unknown.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, unknown.status)
    assert.is_true(unknown.transformRan)
    assert.is_false(unknown.notDispatched == true)
    assert.is_false(unknown.remoteReleased == true)
    local shutdownReport = store:finalize_shutdown_tracking(shutdown, { nowSeconds = now + 1, elapsedSeconds = 1 })
    assert.is_true(shutdownReport.timedOut)
    assert.are.equal(0, shutdownReport.completedCount)
    assert.are.equal(1, #shutdownReport.unresolved)
    assert.are.equal("zeta", shutdownReport.unresolved[1].accountKey)
    assert.are.equal("owner-z", backend:peek_raw("se_cannon100_m0_test", "m0_scope_a", "zeta").lease.ownerId)

    local nextStore = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "takeover"),
      isolation = base_isolation("test_beta"),
      leaseTtlSeconds = 45,
    })
    local takeoverAt = now + 46
    local takeover = nextStore:acquire_entry({
      accountKey = "zeta", entryId = "entry-z2", ownerId = "owner-z2",
    }, takeoverAt)
    assert.is_true(takeover.ok)
    assert.is_true(takeover.takeover)
    assert.are.equal(2, takeover.epoch)
    local callsBeforeStale = #backend.calls
    local stale = store:release_entry({
      accountKey = "zeta", entryId = "entry-z", ownerId = "owner-z", expectedEpoch = 1,
      requestId = "stale-release",
    }, takeoverAt + 1)
    assert.is_false(stale.ok)
    assert.are.equal(profile_schema.CANCEL_REASON.LEASE_LOST, stale.reason)
    assert.is_true(#backend.calls > callsBeforeStale)
    for index = callsBeforeStale + 1, #backend.calls do
      assert.are.equal("get", backend.calls[index].op, "旧 epoch 释放只能回读，不能写入新持有者租约")
    end
    local persisted = backend:peek_raw("se_cannon100_m0_test", "m0_scope_a", "zeta")
    assert.are.equal("owner-z2", persisted.lease.ownerId)
    assert.are.equal(2, persisted.lease.epoch)
  end)

  it("共享准入保留高优先级槽位，探测成功后逐级恢复并发而不立即全开", function()
    local governor = require("server.rules.datastore_governor").new({ maxInFlight = 4 })
    local priority = require("server.rules.datastore_governor").PRIORITY
    local first = assert(governor:acquire({ kind = "read", priority = priority.BUSINESS, nowSeconds = 100 }))
    local throttled = governor:complete(first, { throttled = true, nowSeconds = 100 })
    assert.is_true(throttled.throttled)
    assert.are.equal(102, throttled.deadlineSeconds)
    local _, cooling = governor:acquire({ kind = "read", priority = priority.RELEASE, nowSeconds = 101.9 })
    assert.is_false(cooling.allowed)
    assert.is_true(cooling.notDispatched)
    assert.are.equal("cooldown", cooling.reason)
    local probe = assert(governor:acquire({ kind = "read", priority = priority.RENEWAL, nowSeconds = 102 }))
    local _, probeQueued = governor:acquire({ kind = "update", priority = priority.BUSINESS, nowSeconds = 102 })
    assert.is_false(probeQueued.allowed)
    assert.is_true(probeQueued.queued)
    assert.are.equal("probe_in_progress", probeQueued.reason)
    assert.is_true(governor:complete(probe, { ok = true, nowSeconds = 102 }).throttled == false)
    assert.are.equal(2, governor:snapshot(102).recoveryLimit)

    local businessOne = assert(governor:acquire({ kind = "update", priority = priority.BUSINESS, nowSeconds = 102 }))
    local _, businessQueued = governor:acquire({ kind = "update", priority = priority.BUSINESS, nowSeconds = 102 })
    assert.are.equal("concurrency_limit", businessQueued.reason)
    assert.is_true(businessQueued.queued)
    governor:complete(businessOne, { ok = true, nowSeconds = 102 })
    local renewal = assert(governor:acquire({ kind = "update", priority = priority.RENEWAL, nowSeconds = 102 }))
    governor:complete(renewal, { ok = true, nowSeconds = 102 })
    assert.are.equal(3, governor:snapshot(102).recoveryLimit)

    local normal = {}
    for index = 1, 3 do
      local ticket, admission = governor:acquire({ kind = "update", priority = priority.BUSINESS, nowSeconds = 102 })
      if index <= 2 then
        assert.is_true(admission.allowed)
        normal[index] = ticket
      else
        assert.is_false(admission.allowed)
        assert.are.equal("concurrency_limit", admission.reason)
      end
    end
    local release = assert(governor:acquire({ kind = "update", priority = priority.RELEASE, nowSeconds = 102 }))
    assert.is_not_nil(release, "普通业务占满保留槽后，释放仍应使用高优先级保留槽位")
    assert.are.equal(3, governor:snapshot(102).inFlight)
    governor:complete(release, { ok = true, nowSeconds = 102 })
    for _, ticket in ipairs(normal) do governor:complete(ticket, { ok = true, nowSeconds = 102 }) end
    assert.are.equal(4, governor:snapshot(102).recoveryLimit)
  end)

  it("32 账号生命周期的 60 秒滑动读峰值与同步业务突发下界", function()
    local now, times = 0, {}
    local backend = datastore_fixture.new()
    local storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "budget")
    local update, get = storage.update, storage.get
    function storage.update(...)
      times[#times + 1] = now
      return update(...)
    end
    function storage.get(...)
      times[#times + 1] = now
      return get(...)
    end
    local store = profile_store.new({ storage = storage, isolation = base_isolation() })
    local catalog = require("common.core.catalog")
    local settlement = require("server.rules.kill_settlement")
    local growth = require("server.rules.growth_ledger").new({
      profileStore = store, rng = function(low) return low end,
    })
    local ownership = require("server.rules.entitlement_ledger").new({
      profileStore = store, envCatalog = catalog.build_environment_catalog("studio_test"),
    })
    local accounts = {}
    for index = 1, 32 do
      local key = "budget_" .. index
      local account = { accountKey = key, entryId = key, ownerId = key }
      accounts[index] = account
      assert.is_true(store:acquire_entry(account, now).ok)
    end
    now = 1
    for _, account in ipairs(accounts) do
      local before = store:get_active_lease(account.accountKey).profile
      assert.is_true(growth:choose_skill({
        accountKey = account.accountKey, entryId = account.entryId, businessId = "first",
        choiceNumber = 1, skillId = before.growth.choices[1],
      }, now).ok)
    end
    now = 2
    for _, account in ipairs(accounts) do
      assert.is_true(store:record_test_progress({
        accountKey = account.accountKey, entryId = account.entryId, opId = "departure",
      }, now).ok)
    end
    now = 3
    for _, account in ipairs(accounts) do
      local result = ownership:reconcile_business_item({
        accountKey = account.accountKey, entryId = account.entryId, nowSeconds = now,
        businessId = catalog.BUSINESS_IDS.AUTO_AIM,
        platformQuery = { ok = true, hasCommodity = true, count = 1, isSimulated = true },
      })
      assert.is_true(result.ok)
      assert.is_true(result.sessionProfileData.entitlements.autoAimEnabled)
    end
    assert.are.equal(160, #times)

    local deaths = 0
    for second = 4, 300 do
      now = second
      if second >= 180 and second < 240 and second % 8 == 4 then
        deaths = deaths + 1
        local killer, victim = accounts[deaths], accounts[16 + deaths]
        local incident = settlement.reward_for_victim(1, 0)
        incident.deathId, incident.hitOrder, incident.reviveAtSeconds = "death-" .. deaths, deaths, now + 15
        incident.killerAccountKey, incident.killerEntryId = killer.accountKey, killer.entryId
        incident.killerVoyageId, incident.killerEpoch = "killer-" .. deaths, 1
        incident.victimAccountKey, incident.victimEntryId = victim.accountKey, victim.entryId
        incident.victimVoyageId, incident.victimEpoch = "victim-" .. deaths, 1
        incident.killerActorKind, incident.victimActorKind = constants.ACTOR_KINDS.PLAYER, constants.ACTOR_KINDS.PLAYER
        incident.accountKey, incident.entryId = killer.accountKey, killer.entryId
        assert.is_true(growth:register_kill_clue(incident, now).ok)
        incident.accountKey, incident.entryId = victim.accountKey, victim.entryId
        assert.is_true(growth:confirm_kill_death(incident, now).ok)
        incident.accountKey, incident.entryId = killer.accountKey, killer.entryId
        assert.is_true(growth:credit_kill_reward(incident, now).ok)
        incident.accountKey, incident.entryId = victim.accountKey, victim.entryId
        assert.is_true(growth:confirm_kill_receipt(incident, now).ok)
      end
      store:tick_renewals(now, function(_, _, renew) assert.is_true(renew(now).ok) end)
    end
    assert.are.equal(8, deaths)
    now = 301
    local first = accounts[1]
    assert.is_true(growth:credit_reward({
      accountKey = first.accountKey, entryId = first.entryId, businessId = "leave",
      eventType = "pickup", beri = 10,
    }, now).ok)
    for _, account in ipairs(accounts) do assert.is_true(store:release_entry(account, now).ok) end

    local function rolling_peak(firstSecond, lastSecond)
      local peak = 0
      for finish = firstSecond + 59, lastSecond do
        local count = 0
        for _, at in ipairs(times) do
          if at > finish - 60 and at <= finish then count = count + 1 end
        end
        peak = math.max(peak, count)
      end
      return peak
    end
    assert.is_true(rolling_peak(70, 179) <= 64)
    assert.is_true(rolling_peak(120, 300) < 100)
    assert.is_true(rolling_peak(0, 301) >= 160)
    for _, account in ipairs(accounts) do
      assert.is_nil(store:get_active_lease(account.accountKey))
      local record = backend:peek_raw("se_cannon100_m0_test", "m0_scope_a", account.accountKey)
      assert.is_nil(record.lease.ownerId)
      assert.are.equal(301, record.lease.releasedAtSeconds)
    end
    assert.are.equal(70, backend:peek_raw("se_cannon100_m0_test", "m0_scope_a", first.accountKey).wallet.beriBalance)
  end)

  it("显式校验并记录五项存储隔离信息，真人以 UserId 分键而本地机器人使用独立测试键", function()
    local meta = profile_schema.build_isolation_metadata(base_isolation("test_alpha"))
    assert.are.equal("m0_test_map", meta.mapId)
    assert.are.equal("studio_test", meta.environment)
    assert.are.equal("se_cannon100_m0_test", meta.dataStoreName)
    assert.are.equal("m0_scope_a", meta.testScope)
    assert.are.equal("test_alpha", meta.testAccountAlias)

    local formatted = profile_schema.format_isolation_metadata(meta)
    assert.is_truthy(formatted:find("map=m0_test_map", 1, true))
    assert.is_truthy(formatted:find("env=studio_test", 1, true))
    assert.is_truthy(formatted:find("store=se_cannon100_m0_test", 1, true))
    assert.is_truthy(formatted:find("scope=m0_scope_a", 1, true))
    assert.is_truthy(formatted:find("alias=test_alpha", 1, true))

    local playerKey = profile_schema.build_storage_key("10001", constants.ACTOR_KINDS.PLAYER)
    local botKey = profile_schema.build_storage_key("10001", constants.ACTOR_KINDS.LOCAL_BOT)
    local botPrefixedKey = profile_schema.build_storage_key("bot_10001", constants.ACTOR_KINDS.LOCAL_BOT)
    assert.are.equal("10001", playerKey)
    assert.are.equal("bot_10001", botKey)
    assert.are.equal("bot_10001", botPrefixedKey)
    assert.is_truthy(botKey:match("^[%w_]+$"))
    assert.are_not.equal(playerKey, botKey)

    -- 真实 SE UserId 含 +、/ 等字符：存储键必须确定性转成字母、数字、下划线且 <= 50
    local seUserId = "aV4hRPE8g+TBOOTX"
    local encodedPlayerKey = profile_schema.build_storage_key(seUserId, constants.ACTOR_KINDS.PLAYER)
    assert.is_truthy(encodedPlayerKey:match("^[%w_]+$"))
    assert.is_true(#encodedPlayerKey <= profile_schema.MAX_DATASTORE_IDENTIFIER_LENGTH)
    assert.are_not.equal(seUserId, encodedPlayerKey)
    assert.are.equal(encodedPlayerKey, profile_schema.build_storage_key(seUserId, constants.ACTOR_KINDS.PLAYER))
    assert.are_not.equal(encodedPlayerKey, profile_schema.build_storage_key("aV4hRPE8g_TBOOTX", constants.ACTOR_KINDS.PLAYER))
    local encodedBotKey = profile_schema.build_storage_key("bot:10001", constants.ACTOR_KINDS.LOCAL_BOT)
    assert.is_truthy(encodedBotKey:match("^[%w_]+$"))
    assert.is_true(#encodedBotKey <= profile_schema.MAX_DATASTORE_IDENTIFIER_LENGTH)
    assert.are_not.equal("bot_10001", encodedBotKey)
    assert.is_truthy(profile_schema.build_storage_key("bad-player-key", constants.ACTOR_KINDS.PLAYER):match("^[%w_]+$"))
    assert.has_error(function()
      profile_schema.build_storage_key("bot_spoof", constants.ACTOR_KINDS.PLAYER)
    end)

    -- creditedCounts 聚合单一真源（跨版本求和与显式汇总取最大值）
    assert.are.equal(5, profile_schema.get_credited_count({
      entitlements = {
        creditedCounts = {
          diamond_100 = 2,
          ["diamond_100:10002"] = 3,
          ["diamond_100:10002:v2"] = 2,
        },
      },
    }, "diamond_100"))
    assert.are.equal(1, profile_schema.get_credited_count({
      entitlements = {
        autoAimOwned = true,
        creditedCounts = {},
      },
    }, "auto_aim"))

    assert.has_error(function()
      profile_schema.build_isolation_metadata({
        mapId = "m0_test_map",
        environment = "studio_test",
        dataStoreName = "bad-name-with-dash",
        testScope = "m0_scope_a",
        testAccountAlias = "test_alpha",
      })
    end)
  end)

  it("仅在成功读取且确认为新玩家空值时创建新档，预留可版本化商品与权益字段", function()
    local backend = datastore_fixture.new()
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-a"),
      isolation = base_isolation("test_alpha"),
      leaseTtlSeconds = 60,
    })

    local acquired = store:acquire_entry({
      accountKey = "u_alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-a:entry:1",
      ownerId = "owner-guid-1",
      testAccountAlias = "test_alpha",
    }, 100)

    assert.is_true(acquired.ok)
    assert.is_true(acquired.createdNew)
    assert.are.equal(profile_schema.RECOVERY_SOURCE.DATASTORE, acquired.recoverySource)
    assert.is_false(acquired.isLocalSnapshotFallback)
    assert.are.equal(profile_schema.SCHEMA_VERSION, acquired.profile.schemaVersion)
    assert.are.equal(1, acquired.profile.revision)
    assert.are.equal("owner-guid-1", acquired.profile.lease.ownerId)
    assert.are.equal(1, acquired.profile.lease.epoch)
    assert.are.equal(160, acquired.profile.lease.expiresAtSeconds)
    assert.are.equal(0, acquired.profile.testProgress)
    assert.are.same({}, acquired.profile.processedOps)
    assert.are.equal(0, acquired.profile.wallet.diamondBalance)
    assert.is_false(acquired.profile.entitlements.autoAimOwned)
    assert.is_false(acquired.profile.entitlements.autoAimEnabled)
    assert.are.same({}, acquired.profile.entitlements.creditedCounts)
    assert.are.same({}, acquired.profile.entitlements.deliveryEvidence)
    assert.are.same({}, acquired.profile.entitlements.pendingVerifications)
    assert.are.same({
      confirmedProgress = 0,
      growth = {
        level = 1,
        xpQuarters = 0,
        skills = {},
        choices = { 1, 10, 23 },
      },
      wallet = {
        diamondBalance = 0,
        beriBalance = 0,
      },
      equipment = {
        owned = { 1, 6, 14, 20 },
        ammoId = 1,
      },
      entitlements = {
        autoAimOwned = false,
        autoAimEnabled = false,
        diamondBalance = 0,
      },
      pendingDeath = nil,
    }, acquired.sessionProfileData)
  end)

  it("读取失败时保持恢复状态，绝不创建默认新档、不出船也不发放资产", function()
    local backend = datastore_fixture.new()
    backend:queue_get_fault("u_alpha", { message = "service_unavailable" })
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-a"),
      isolation = base_isolation("test_alpha"),
      leaseTtlSeconds = 60,
    })

    local acquired = store:acquire_entry({
      accountKey = "u_alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-a:entry:1",
      ownerId = "owner-guid-1",
      testAccountAlias = "test_alpha",
    }, 100)

    assert.is_false(acquired.ok)
    assert.are.equal("recovering", acquired.state)
    assert.are.equal("read_failed", acquired.reason)
    assert.is_false(acquired.allowSpawn)
    assert.is_nil(acquired.profile)
    assert.is_nil(acquired.sessionProfileData)

    local persisted = backend:peek_raw("se_cannon100_m0_test", "m0_scope_a", "u_alpha")
    assert.is_nil(persisted)
    assert.are.equal(1, #backend.calls)
    assert.are.equal("get", backend.calls[1].op)
    assert.is_false(backend.calls[1].useCache)
    assert.is_true(backend.calls[1].withKeyInfo)
  end)

  it("两名写入者按 30 秒租期、10 秒续约竞争，三种旧操作均不能覆盖新余额和学习顺序", function()
    for _, released in ipairs({ true, false }) do
      for _, late in ipairs({ "write", "renew", "release" }) do
        local backend = datastore_fixture.new()
        local function writer(tag)
          return profile_store.new({
            storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", tag),
            isolation = base_isolation(),
            leaseTtlSeconds = 30, leaseRenewIntervalSeconds = 10,
          })
        end
        local a, b = writer("a"), writer("b")
        local first = { accountKey = "alpha", entryId = "first", ownerId = "a" }
        local second = { accountKey = "alpha", entryId = "second", ownerId = "b" }
        assert.is_true(a:acquire_entry(first, 0).ok)
        local guard = a:create_async_guard("alpha", "first")
        assert.are.equal(0, #a:tick_renewals(9))
        assert.are.equal(40, a:tick_renewals(10)[1].expiresAtSeconds)
        if released then assert.is_true(a:release_entry(first, 11).ok) end
        local now = released and 11 or 40
        local win
        backend:queue_update_fault("alpha", {
          kind = "version_conflict", onConflictMutate = function() win = b:acquire_entry(second, now) end,
        })
        local lose = a:acquire_entry({ accountKey = "alpha", entryId = "next", ownerId = "next" }, now)
        assert.are.equal("waiting_lease", lose.state)
        assert.are.equal(2, win.epoch)
        local updated = b:apply_account_mutation({
          accountKey = "alpha", entryId = "second", opId = "buy",
          mutator = function(draft)
            draft.wallet.beriBalance = 320
            draft.growth = { level = 2, xpQuarters = 0, skills = { 10, 19 }, choices = {} }
            return true
          end,
        }, now + 1)
        assert.is_true(updated.ok)
        local result
        if late == "write" then
          result = a:record_test_progress({ accountKey = "alpha", entryId = "first", opId = "old" }, now + 2)
        elseif late == "renew" then
          result = a:renew_lease("alpha", "first", now + 2)
        else
          result = a:release_entry(first, now + 2)
        end
        assert.are.equal("cancelled", result.status)
        local saved = a:read_account_profile(first).record
        assert.are.same(updated.profile, saved)
        assert.are.equal(320, saved.wallet.beriBalance)
        assert.are.same({ 10, 19 }, saved.growth.skills)
        assert.is_true(b:release_entry(second, now + 3).ok)
        assert.is_true(a:acquire_entry(first, now + 4).ok)
        assert.is_false(a:verify_async_guard(guard, "alpha", "first"))
      end
    end
  end)

  it("双写入者争用：甲持有有效租约时乙等待，甲定期续期，到期后乙递增代次接管，甲迟到写入与释放均被取消", function()
    local backend = datastore_fixture.new()
    local storeA = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-a"),
      isolation = base_isolation("test_alpha"),
      leaseTtlSeconds = 60,
      leaseRenewIntervalSeconds = 20,
    })
    local storeB = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-b"),
      isolation = base_isolation("test_alpha"),
      leaseTtlSeconds = 60,
      leaseRenewIntervalSeconds = 20,
    })

    -- 甲入场拿到 epoch=1，有效期到 160s
    local claimA = storeA:acquire_entry({
      accountKey = "u_alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-a:entry:1",
      ownerId = "owner-a",
      testAccountAlias = "test_alpha",
    }, 100)
    assert.is_true(claimA.ok)
    assert.are.equal(1, claimA.epoch)

    -- 120s 时乙尝试申领：甲租约未到期 -> 必须等待，不覆盖
    local waitB = storeB:acquire_entry({
      accountKey = "u_alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-b:entry:1",
      ownerId = "owner-b",
      testAccountAlias = "test_alpha",
    }, 120)
    assert.is_false(waitB.ok)
    assert.are.equal("waiting_lease", waitB.state)
    assert.are.equal(profile_schema.CANCEL_REASON.LEASE_HELD_BY_OTHER, waitB.reason)
    assert.are.equal("owner-a", waitB.holderOwnerId)
    assert.are.equal(1, waitB.holderEpoch)
    assert.are.equal(160, waitB.expiresAtSeconds)
    assert.is_false(waitB.allowSpawn)

    -- 125s 时甲触发定期续期 -> 有效期延至 185s，代次仍为 1
    local renewed = storeA:tick_renewals(125)
    assert.are.equal(1, #renewed)
    assert.is_true(renewed[1].ok)
    assert.are.equal(185, renewed[1].expiresAtSeconds)
    assert.are.equal(1, renewed[1].epoch)

    -- 180s 时乙再次尝试申领：因甲已续期，仍在有效期内 -> 继续等待
    local stillWaitB = storeB:acquire_entry({
      accountKey = "u_alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-b:entry:1",
      ownerId = "owner-b",
      testAccountAlias = "test_alpha",
    }, 180)
    assert.is_false(stillWaitB.ok)
    assert.are.equal("waiting_lease", stillWaitB.state)
    assert.are.equal(185, stillWaitB.expiresAtSeconds)

    -- 185s 时甲租约到期，乙递增代次接管 -> epoch=2
    local takeoverB = storeB:acquire_entry({
      accountKey = "u_alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-b:entry:1",
      ownerId = "owner-b",
      testAccountAlias = "test_alpha",
    }, 185)
    assert.is_true(takeoverB.ok)
    assert.is_true(takeoverB.takeover)
    assert.are.equal(2, takeoverB.epoch)
    assert.are.equal("owner-b", takeoverB.ownerId)

    -- 乙记账 +1 进度并增加 100 钻石
    local writeB = storeB:apply_account_mutation({
      accountKey = "u_alpha",
      entryId = "srv-b:entry:1",
      opId = "op-b-1",
      opType = "test_progress",
      mutator = function(draft)
        draft.testProgress = draft.testProgress + 1
        draft.wallet.diamondBalance = draft.wallet.diamondBalance + 100
        return true, { testProgress = draft.testProgress, diamondBalance = draft.wallet.diamondBalance }
      end,
    }, 190)
    assert.is_true(writeB.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.COMMITTED, writeB.status)
    assert.are.equal(1, writeB.profile.testProgress)
    assert.are.equal(100, writeB.profile.wallet.diamondBalance)

    -- 甲作为旧持有者迟到写入：必须被转换函数返回 nil 取消，且不覆盖乙的进度和持有权
    local staleWriteA = storeA:record_test_progress({
      accountKey = "u_alpha",
      entryId = "srv-a:entry:1",
      opId = "op-a-stale",
      delta = 1,
    }, 192)
    assert.is_false(staleWriteA.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.CANCELLED, staleWriteA.status)
    assert.are.equal(profile_schema.CANCEL_REASON.LEASE_LOST, staleWriteA.reason)

    -- 甲作为旧持有者迟到释放：同样被取消，乙仍持有 epoch=2 与进度 1 / 钻石 100
    local staleReleaseA = storeA:release_entry({
      accountKey = "u_alpha",
      entryId = "srv-a:entry:1",
    }, 195)
    assert.is_false(staleReleaseA.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.CANCELLED, staleReleaseA.status)
    assert.are.equal(profile_schema.CANCEL_REASON.LEASE_LOST, staleReleaseA.reason)

    local persisted = backend:peek_raw("se_cannon100_m0_test", "m0_scope_a", "u_alpha")
    assert.are.equal("owner-b", persisted.lease.ownerId)
    assert.are.equal(2, persisted.lease.epoch)
    assert.are.equal(1, persisted.testProgress)
    assert.are.equal(100, persisted.wallet.diamondBalance)
    assert.is_nil(persisted.processedOps["op-a-stale"])
  end)

  it("旧持有者直接迟到释放时进入存储转换函数返回 nil 取消，不破坏新持有者租约与进度", function()
    local backend = datastore_fixture.new()
    local storeA = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-a"),
      isolation = base_isolation("test_alpha"),
      leaseTtlSeconds = 60,
    })
    local storeB = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-b"),
      isolation = base_isolation("test_alpha"),
      leaseTtlSeconds = 60,
    })

    assert.is_true(storeA:acquire_entry({
      accountKey = "u_alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-a:entry:1",
      ownerId = "owner-a",
      testAccountAlias = "test_alpha",
    }, 100).ok)

    assert.is_true(storeB:acquire_entry({
      accountKey = "u_alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-b:entry:1",
      ownerId = "owner-b",
      testAccountAlias = "test_alpha",
    }, 200).ok)

    local beforeCount = #backend.calls
    local staleRelease = storeA:release_entry({
      accountKey = "u_alpha",
      entryId = "srv-a:entry:1",
    }, 205)

    assert.is_false(staleRelease.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.CANCELLED, staleRelease.status)
    assert.are.equal(profile_schema.CANCEL_REASON.LEASE_LOST, staleRelease.reason)
    assert.are.equal(beforeCount + 1, #backend.calls)
    assert.are.equal("update", backend.calls[#backend.calls].op)
    assert.are.equal("cancelled", backend.calls[#backend.calls].outcome)

    local persisted = backend:peek_raw("se_cannon100_m0_test", "m0_scope_a", "u_alpha")
    assert.are.equal("owner-b", persisted.lease.ownerId)
    assert.are.equal(2, persisted.lease.epoch)
  end)

  it("他人未过期租约的 acquire 只读预检，不发取消型 UpdateAsync 且等待间隔有上限", function()
    local backend = datastore_fixture.new()
    local ownerA = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-a"),
      isolation = base_isolation("test_alpha"),
      leaseTtlSeconds = 60,
    })
    local ownerB = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-b"),
      isolation = base_isolation("test_alpha"),
      leaseTtlSeconds = 60,
      leaseWaitRetrySeconds = 1,
    })
    assert.is_true(ownerA:acquire_entry({
      accountKey = "u_alpha", actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-a:entry:1", ownerId = "owner-a", testAccountAlias = "test_alpha",
    }, 100).ok)

    local callsBefore = #backend.calls
    local waiting = ownerB:acquire_entry({
      accountKey = "u_alpha", actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-b:entry:1", ownerId = "owner-b", testAccountAlias = "test_alpha",
    }, 120)
    assert.is_false(waiting.ok)
    assert.are.equal("waiting_lease", waiting.state)
    assert.are.equal(profile_schema.CANCEL_REASON.LEASE_HELD_BY_OTHER, waiting.reason)
    assert.are.equal("owner-a", waiting.holderOwnerId)
    assert.are.equal(160, waiting.expiresAtSeconds)
    assert.are.equal(0, waiting.attempts)
    assert.is_false(waiting.transformRan)
    assert.is_true(waiting.retryAfterSeconds > 0 and waiting.retryAfterSeconds <= 5)
    assert.are.equal(callsBefore + 1, #backend.calls, "只允许一次显式只读预检")
    assert.are.equal("get", backend.calls[#backend.calls].op)
    assert.is_false(backend.calls[#backend.calls].useCache)

    local raw = backend:peek_raw("se_cannon100_m0_test", "m0_scope_a", "u_alpha")
    assert.are.equal("owner-a", raw.lease.ownerId)
    assert.are.equal(1, raw.lease.epoch)
  end)

  it("acquire 结果未知回读严格核对 ownerId、entryId、expiresAt 与当前时间，绝不恢复过期或旧编号租约", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-a"),
      isolation = base_isolation("test_alpha"),
      nowClock = function() return now end,
      leaseTtlSeconds = 30,
    })
    assert.is_true(store:acquire_entry({
      accountKey = "u_alpha", actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-a:entry:1", ownerId = "owner-a", testAccountAlias = "test_alpha",
    }, 100).ok)
    -- 模拟恢复进程重建 store 后尚未持有本地租约，但远端残留同一写入者的旧编号。
    local retryStore = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-a-retry"),
      isolation = base_isolation("test_alpha"),
      nowClock = function() return now end,
      leaseTtlSeconds = 30,
    })

    backend:queue_update_fault("u_alpha", { kind = "unknown_not_committed", message = "before_commit" })
    now = 120
    local oldEntry = retryStore:acquire_entry({
      accountKey = "u_alpha", actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-a:entry:2", ownerId = "owner-a", testAccountAlias = "test_alpha",
    }, 120)
    assert.is_false(oldEntry.ok)
    assert.are.equal("recovering", oldEntry.state)
    assert.is_false(oldEntry.allowSpawn)
    assert.is_nil(retryStore:get_active_lease("u_alpha"), "回读旧编号时不得建立本地租约")
    local raw = backend:peek_raw("se_cannon100_m0_test", "m0_scope_a", "u_alpha")
    assert.are.equal("srv-a:entry:1", raw.lease.entryId)
    assert.are.equal(130, raw.lease.expiresAtSeconds)

    now = 135
    backend:queue_update_fault("u_alpha", { kind = "unknown_not_committed", message = "before_commit_expired" })
    local expired = retryStore:acquire_entry({
      accountKey = "u_alpha", actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-a:entry:1", ownerId = "owner-a", testAccountAlias = "test_alpha",
    }, 135)
    assert.is_false(expired.ok)
    assert.are.equal("recovering", expired.state)
    assert.is_false(expired.allowSpawn)
    assert.is_nil(retryStore:get_active_lease("u_alpha"), "过期租约不得被恢复为可出船状态")
    assert.are.equal(130, backend:peek_raw("se_cannon100_m0_test", "m0_scope_a", "u_alpha").lease.expiresAtSeconds)

    now = 136
    local retried = retryStore:acquire_entry({
      accountKey = "u_alpha", actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-a:entry:2", ownerId = "owner-a", testAccountAlias = "test_alpha",
    }, 136)
    assert.is_true(retried.ok)
    local active = retryStore:get_active_lease("u_alpha")
    assert.are.equal("srv-a:entry:2", active.entryId)
    assert.are.equal("srv-a:entry:2", active.profile.lease.entryId)
    assert.are.equal("srv-a:entry:2",
      backend:peek_raw("se_cannon100_m0_test", "m0_scope_a", "u_alpha").lease.entryId)
  end)

  it("同操作编号重放返回原结果不重复增加，新操作编号累计为 2，跨次重进保留且乙测试档保持 0 #ledger_idempotent_replay", function()
    local backend = datastore_fixture.new()
    local store1 = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-1"),
      isolation = base_isolation("test_alpha"),
    })

    local a1 = store1:acquire_entry({
      accountKey = "u_alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-1:entry:1",
      ownerId = "owner-1a",
      testAccountAlias = "test_alpha",
    }, 10)
    assert.is_true(a1.ok)

    local b1 = store1:acquire_entry({
      accountKey = "u_beta",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-1:entry:2",
      ownerId = "owner-1b",
      testAccountAlias = "test_beta",
    }, 10)
    assert.is_true(b1.ok)

    -- 首次完成记 1
    local first = store1:record_test_progress({
      accountKey = "u_alpha",
      entryId = "srv-1:entry:1",
      opId = "voyage-op-1",
      delta = 1,
      metadata = { route = "island2" },
    }, 15)
    assert.is_true(first.ok)
    assert.is_false(first.idempotentReplay)
    assert.are.equal(1, first.profile.testProgress)
    assert.are.equal(1, first.opResult.testProgress)

    -- 同编号重放返回原结果，进度仍为 1
    local replay = store1:record_test_progress({
      accountKey = "u_alpha",
      entryId = "srv-1:entry:1",
      opId = "voyage-op-1",
      delta = 1,
    }, 16)
    assert.is_true(replay.ok)
    assert.is_true(replay.idempotentReplay)
    assert.are.equal(1, replay.profile.testProgress)
    assert.are.same(first.opResult, replay.opResult)

    -- 乙账号进度保持 0
    local betaLease = store1:get_active_lease("u_beta")
    assert.are.equal(0, betaLease.profile.testProgress)

    -- 新航次分配新操作编号，进度变为 2
    local second = store1:record_test_progress({
      accountKey = "u_alpha",
      entryId = "srv-1:entry:1",
      opId = "voyage-op-2",
      delta = 1,
    }, 20)
    assert.is_true(second.ok)
    assert.is_false(second.idempotentReplay)
    assert.are.equal(2, second.profile.testProgress)

    -- 甲正式离场释放，清空进程内状态（用全新 store2 模拟跨次重进）
    local released = store1:release_entry({
      accountKey = "u_alpha",
      entryId = "srv-1:entry:1",
    }, 25)
    assert.is_true(released.ok)
    assert.is_nil(store1:get_active_lease("u_alpha"))

    local store2 = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-2"),
      isolation = base_isolation("test_alpha"),
    })
    local rejoin = store2:acquire_entry({
      accountKey = "u_alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-2:entry:9",
      ownerId = "owner-2a",
      testAccountAlias = "test_alpha",
    }, 30)
    assert.is_true(rejoin.ok)
    assert.is_false(rejoin.createdNew)
    assert.are.equal(2, rejoin.profile.testProgress)
    assert.are.equal(2, rejoin.epoch)

    -- 跨次重进后重放旧操作编号仍返回原结果且进度不变
    local replayAfterRejoin = store2:record_test_progress({
      accountKey = "u_alpha",
      entryId = "srv-2:entry:9",
      opId = "voyage-op-1",
      delta = 1,
    }, 32)
    assert.is_true(replayAfterRejoin.ok)
    assert.is_true(replayAfterRejoin.idempotentReplay)
    assert.are.equal(2, replayAfterRejoin.profile.testProgress)
    assert.are.equal(1, replayAfterRejoin.opResult.testProgress)
  end)

  it("版本冲突最多重试 5 轮：前 4 次冲突第 5 轮成功，连续 5 次冲突后停止重试", function()
    local backend = datastore_fixture.new()
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-a"),
      isolation = base_isolation("test_alpha"),
      maxConflictRetries = 5,
    })

    assert.is_true(store:acquire_entry({
      accountKey = "u_alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-a:entry:1",
      ownerId = "owner-a",
      testAccountAlias = "test_alpha",
    }, 100).ok)

    for _ = 1, 4 do
      backend:queue_update_fault("u_alpha", { kind = "version_conflict", message = "504 VersionMismatch" })
    end

    local okOnFifth = store:record_test_progress({
      accountKey = "u_alpha",
      entryId = "srv-a:entry:1",
      opId = "op-retry-5",
      delta = 1,
    }, 105)
    assert.is_true(okOnFifth.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.COMMITTED, okOnFifth.status)
    assert.are.equal(5, okOnFifth.attempts)
    assert.are.equal(1, okOnFifth.profile.testProgress)

    -- 连续 5 次冲突：耗尽 5 轮重试后停止（再回读核对发现未提交，不无限循环）
    for _ = 1, 5 do
      backend:queue_update_fault("u_alpha", { kind = "version_conflict", message = "504 VersionMismatch" })
    end
    local exhausted = store:record_test_progress({
      accountKey = "u_alpha",
      entryId = "srv-a:entry:1",
      opId = "op-retry-exhausted",
      delta = 1,
    }, 110)
    assert.is_false(exhausted.ok)
    assert.are.equal("conflict_exhausted", exhausted.reason)
    assert.are.equal(5, exhausted.attempts)
    assert.are.equal(1, store:get_active_lease("u_alpha").profile.testProgress)

    -- 412 是 SE DataStoreServiceNotReady，绝不按版本冲突重试 5 轮
    backend:queue_update_fault("u_alpha", {
      kind = "before_transform_error",
      message = "412 DataStoreServiceNotReady",
    })
    backend:queue_get_fault("u_alpha", { message = "412 DataStoreServiceNotReady" })
    local notReadyRes = store:record_test_progress({
      accountKey = "u_alpha",
      entryId = "srv-a:entry:1",
      opId = "op-412-not-ready",
      delta = 1,
    }, 115)
    assert.is_false(notReadyRes.ok)
    assert.are.equal("update_error_unknown", notReadyRes.reason)
    assert.are.equal(1, notReadyRes.attempts)
  end)

  it("311 等变换前失败明确标记限流且零额外回读，共享读冷却到期后恢复", function()
    local operations = {
      {
        name = "acquire",
        invoke = function(store)
          return store:acquire_entry({
            accountKey = "u_alpha", actorKind = constants.ACTOR_KINDS.PLAYER,
            entryId = "srv-a:entry:1", ownerId = "owner-a", testAccountAlias = "test_alpha",
          }, 100)
        end,
      },
      {
        name = "renew",
        invoke = function(store)
          return store:renew_lease("u_alpha", "srv-a:entry:1", 110)
        end,
      },
      {
        name = "mutate",
        invoke = function(store)
          return store:apply_account_mutation({
            accountKey = "u_alpha", entryId = "srv-a:entry:1", opId = "throttle-op",
            mutator = function(draft)
              draft.testProgress = draft.testProgress + 1
              return true, { testProgress = draft.testProgress }
            end,
          }, 110)
        end,
      },
      {
        name = "release",
        invoke = function(store)
          return store:release_entry({ accountKey = "u_alpha", entryId = "srv-a:entry:1" }, 110)
        end,
      },
    }

    for _, operation in ipairs(operations) do
      local backend = datastore_fixture.new()
      local now = 100
      local store = profile_store.new({
        storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-a"),
        isolation = base_isolation("test_alpha"),
        nowClock = function() return now end,
        leaseTtlSeconds = 30,
      })
      local storageKey = "u_alpha"
      if operation.name ~= "acquire" then
        assert.is_true(store:acquire_entry({
          accountKey = "u_alpha", actorKind = constants.ACTOR_KINDS.PLAYER,
          entryId = "srv-a:entry:1", ownerId = "owner-a", testAccountAlias = "test_alpha",
        }, 100).ok)
        now = 110
      end
      backend:queue_update_fault(storageKey, {
        kind = "before_transform_error",
        message = "DataStore.GetAsync 311 NormalReadSpaceThrottle",
      })
      if operation.name == "acquire" then
        now = 110
      end
      local callsBefore = #backend.calls
      local result = operation.invoke(store)
      local calls = {}
      for index = callsBefore + 1, #backend.calls do calls[#calls + 1] = backend.calls[index] end

      assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, result.status, operation.name)
      assert.are.equal("update_error_unknown", result.reason, operation.name)
      assert.is_false(result.transformRan, operation.name)
      assert.is_true(result.throttled, operation.name)
      assert.is_true(result.retryAfterSeconds > 0, operation.name)
      assert.is_true(#calls >= 1, operation.name)
      assert.are.equal("update", calls[#calls].op, operation.name)
      assert.are.equal("error", calls[#calls].outcome, operation.name)
      local getsAfterUpdate = 0
      for _, call in ipairs(calls) do
        if call.op == "get" then getsAfterUpdate = getsAfterUpdate + 1 end
      end
      if operation.name == "acquire" then
        assert.are.equal(1, getsAfterUpdate, "acquire 仅保留建档前读，不追加 311 回读")
        assert.are.equal("get", calls[1].op)
        assert.are.equal("update", calls[2].op)
      else
        assert.are.equal(0, getsAfterUpdate, operation.name .. " 在变换未执行时不得回读")
      end

      local readsBeforeCooldown = #backend.calls
      local duringCooldown = store:read_account_profile({ accountKey = "u_alpha" })
      assert.is_false(duringCooldown.ok, operation.name)
      assert.are.equal("read_failed", duringCooldown.reason, operation.name)
      assert.is_true(duringCooldown.throttled, operation.name)
      assert.is_true(duringCooldown.retryAfterSeconds > 0, operation.name)
      assert.are.equal(readsBeforeCooldown, #backend.calls, "共享读冷却期内不得探测 GetAsync")

      now = 120
      local afterCooldown = store:read_account_profile({ accountKey = "u_alpha" })
      assert.is_true(afterCooldown.ok, operation.name)
      assert.are.equal(readsBeforeCooldown + 1, #backend.calls, operation.name)
    end

    local backend = datastore_fixture.new()
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-a"),
      isolation = base_isolation("test_alpha"),
    })
    assert.is_true(store:acquire_entry({
      accountKey = "u_alpha", actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-a:entry:1", ownerId = "owner-a", testAccountAlias = "test_alpha",
    }, 100).ok)
    backend:queue_update_fault("u_alpha", {
      kind = "before_transform_error",
      message = "505 version_not_supported",
    })
    local callsBefore = #backend.calls
    local nonConflict = store:apply_account_mutation({
      accountKey = "u_alpha", entryId = "srv-a:entry:1", opId = "bad-version",
      mutator = function() return true, {} end,
    }, 110)
    assert.is_false(nonConflict.transformRan)
    assert.is_false(nonConflict.conflictExhausted == true)
    assert.are.equal(callsBefore + 1, #backend.calls)
  end)

  it("冲突重试与回读重试每轮读取 nowClock，跨过到期时刻的旧写者立即被拒绝", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-a"),
      isolation = base_isolation("test_alpha"),
      nowClock = function() return now end,
      leaseTtlSeconds = 30,
    })
    assert.is_true(store:acquire_entry({
      accountKey = "u_alpha", actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-a:entry:1", ownerId = "owner-a", testAccountAlias = "test_alpha",
    }, 100).ok)

    backend:queue_update_fault("u_alpha", {
      kind = "version_conflict",
      onConflictMutate = function() now = 131 end,
    })
    local renewed = store:renew_lease("u_alpha", "srv-a:entry:1", 100)
    assert.is_false(renewed.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.CANCELLED, renewed.status)
    assert.are.equal(profile_schema.CANCEL_REASON.LEASE_EXPIRED, renewed.reason)
    local persisted = backend:peek_raw("se_cannon100_m0_test", "m0_scope_a", "u_alpha")
    assert.are.equal(130, persisted.lease.expiresAtSeconds)
    assert.is_nil(store:get_active_lease("u_alpha"))

    local readbackClock = 200
    local handle = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-b")
    local rawGet = handle.get
    local advanceOnRead = false
    handle.get = function(storageKey, options)
      local record, keyInfo = rawGet(storageKey, options)
      if advanceOnRead then
        now = 231
        advanceOnRead = false
      end
      return record, keyInfo
    end
    local storeB = profile_store.new({
      storage = handle,
      isolation = base_isolation("test_alpha"),
      nowClock = function() return now end,
      leaseTtlSeconds = 30,
    })
    now = readbackClock
    assert.is_true(storeB:acquire_entry({
      accountKey = "u_alpha", actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-b:entry:1", ownerId = "owner-b", testAccountAlias = "test_alpha",
    }, readbackClock).ok)
    backend:queue_update_fault("u_alpha", { kind = "unknown_not_committed", message = "before_commit" })
    advanceOnRead = true
    local staleMutation = storeB:apply_account_mutation({
      accountKey = "u_alpha", entryId = "srv-b:entry:1", opId = "late-after-readback",
      mutator = function(draft)
        draft.testProgress = draft.testProgress + 1
        return true, { testProgress = draft.testProgress }
      end,
    }, 200)
    assert.is_false(staleMutation.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.CANCELLED, staleMutation.status)
    assert.are.equal(profile_schema.CANCEL_REASON.LEASE_EXPIRED, staleMutation.reason)
    assert.are.equal(0, backend:peek_raw("se_cannon100_m0_test", "m0_scope_a", "u_alpha").testProgress)
  end)

  it("未确认续租在本地旧到期后先回读远端延长，绝不提前判死；明确未进变换才到期回收", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-a"),
      isolation = base_isolation("test_alpha"),
      nowClock = function() return now end,
      leaseTtlSeconds = 30,
    })
    assert.is_true(store:acquire_entry({
      accountKey = "u_alpha", actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-a:entry:1", ownerId = "owner-a", testAccountAlias = "test_alpha",
    }, 100).ok)
    backend:queue_update_fault("u_alpha", {
      kind = "unknown_after_commit", message = "renew_reply_lost",
    })
    backend:queue_get_fault("u_alpha", { message = "readback_temporarily_unavailable" })
    now = 110
    local uncertain = store:renew_lease("u_alpha", "srv-a:entry:1", 110)
    assert.is_false(uncertain.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, uncertain.status)
    assert.is_not_nil(store:get_active_lease("u_alpha"))
    local blocked = store:apply_account_mutation({
      accountKey = "u_alpha", entryId = "srv-a:entry:1", opId = "blocked-while-unconfirmed",
      mutator = function() return true, {} end,
    }, 111)
    assert.are.equal(profile_schema.CANCEL_REASON.LEASE_RENEW_FAILED, blocked.reason)

    now = 131
    local recovered = store:renew_lease("u_alpha", "srv-a:entry:1", 110)
    assert.is_true(recovered.ok)
    assert.is_true(recovered.recoveredFromUnknown)
    assert.are.equal(140, recovered.expiresAtSeconds)
    assert.is_not_nil(store:get_active_lease("u_alpha"))

    local backend2 = datastore_fixture.new()
    local now2 = 100
    local store2 = profile_store.new({
      storage = backend2:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-a2"),
      isolation = base_isolation("test_alpha"),
      nowClock = function() return now2 end,
      leaseTtlSeconds = 30,
    })
    assert.is_true(store2:acquire_entry({
      accountKey = "u_alpha", actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-a2:entry:1", ownerId = "owner-a2", testAccountAlias = "test_alpha",
    }, 100).ok)
    backend2:queue_update_fault("u_alpha", {
      kind = "before_transform_error", message = "DataStore.GetAsync 311 NormalReadSpaceThrottle",
    })
    now2 = 110
    assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN,
      store2:renew_lease("u_alpha", "srv-a2:entry:1", 110).status)
    now2 = 131
    local expired = store2:renew_lease("u_alpha", "srv-a2:entry:1", 131)
    assert.is_false(expired.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.CANCELLED, expired.status)
    assert.are.equal(profile_schema.CANCEL_REASON.LEASE_EXPIRED, expired.reason)
    assert.is_nil(store2:get_active_lease("u_alpha"))
  end)

  it("未确认续租在本地到期时遇共享读冷却先退避，不误判失权，冷却后再回读恢复", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-a"),
      isolation = base_isolation("test_alpha"),
      nowClock = function() return now end,
      leaseTtlSeconds = 30,
    })
    assert.is_true(store:acquire_entry({
      accountKey = "u_alpha", actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-a:entry:1", ownerId = "owner-a", testAccountAlias = "test_alpha",
    }, 100).ok)
    backend:queue_update_fault("u_alpha", { kind = "unknown_after_commit", message = "renew_reply_lost" })
    backend:queue_get_fault("u_alpha", { message = "DataStore.GetAsync 311 NormalReadSpaceThrottle" })
    now = 125
    local uncertain = store:renew_lease("u_alpha", "srv-a:entry:1", 125)
    assert.is_false(uncertain.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, uncertain.status)
    assert.is_not_nil(store:get_active_lease("u_alpha"))

    -- 本地旧到期之后读额度仍紧张：共享冷却期内不发网络读，续租保持待确认而不是直接判死。
    now = 132
    backend:queue_get_fault("u_alpha", { message = "DataStore.GetAsync 311 NormalReadSpaceThrottle" })
    assert.is_false(store:read_account_profile({ accountKey = "u_alpha", nowSeconds = 132 }).ok)
    local callsBefore = #backend.calls
    local deferred = store:renew_lease("u_alpha", "srv-a:entry:1", 132)
    assert.is_false(deferred.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, deferred.status)
    assert.is_true(deferred.throttled)
    assert.is_true(deferred.leaseUnconfirmed)
    assert.is_true((deferred.retryAfterSeconds or 0) > 0, "未确认续租不可返回零退避而触发立即回收")
    assert.equal(callsBefore, #backend.calls, "共享读冷却期间不得再发回读")
    assert.is_not_nil(store:get_active_lease("u_alpha"))

    now = 145
    local recovered = store:renew_lease("u_alpha", "srv-a:entry:1", 145)
    assert.is_true(recovered.ok)
    assert.is_true(recovered.recoveredFromUnknown)
    assert.are.equal(155, recovered.expiresAtSeconds)
    assert.is_not_nil(store:get_active_lease("u_alpha"))
  end)

  it("未确认续租再次遇到变换前311仍保留待确认标记，冷却后按远端到期恢复", function()
    local backend = datastore_fixture.new()
    local now = 100
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-a"),
      isolation = base_isolation("test_alpha"),
      nowClock = function() return now end,
      leaseTtlSeconds = 30,
    })
    assert.is_true(store:acquire_entry({
      accountKey = "u_alpha", actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-a:entry:1", ownerId = "owner-a", testAccountAlias = "test_alpha",
    }, 100).ok)
    backend:queue_update_fault("u_alpha", { kind = "unknown_after_commit", message = "renew_reply_lost" })
    backend:queue_get_fault("u_alpha", { message = "DataStore.GetAsync 311 NormalReadSpaceThrottle" })
    now = 115
    local uncertain = store:renew_lease("u_alpha", "srv-a:entry:1", 115)
    assert.is_false(uncertain.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, uncertain.status)
    assert.is_true(uncertain.leaseUnconfirmed)
    assert.are.equal(130, store:get_active_lease("u_alpha").expiresAtSeconds)

    -- 上一轮写后丢回包已经确认进入变换，本轮即便在变换前再次遇 311 也不能把待确认降级。
    now = 118
    backend:queue_update_fault("u_alpha", {
      kind = "before_transform_error", message = "DataStore.GetAsync 311 NormalReadSpaceThrottle",
    })
    local retried = store:renew_lease("u_alpha", "srv-a:entry:1", 118)
    assert.is_false(retried.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, retried.status)
    assert.is_true(retried.leaseUnconfirmed)
    assert.is_not_nil(store:get_active_lease("u_alpha"))

    now = 132
    local recovered = store:renew_lease("u_alpha", "srv-a:entry:1", 132)
    assert.is_true(recovered.ok)
    assert.is_true(recovered.recoveredFromUnknown)
    assert.are.equal(145, recovered.expiresAtSeconds)
    assert.are.equal(145, store:get_active_lease("u_alpha").expiresAtSeconds)
  end)

  it("32 档正常续租按确定性秒位错峰，311 并发只触发一次共享退避且冷却内零额外派发", function()
    local backend = datastore_fixture.new()
    local now = 0
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-a"),
      isolation = base_isolation("test_alpha"),
      nowClock = function() return now end,
      leaseTtlSeconds = 30,
      leaseRenewIntervalSeconds = 10,
    })
    local accounts = {}
    for index = 1, 32 do
      local accountKey = string.format("fleet%02d", index)
      local entryId = "entry-" .. index
      accounts[index] = { accountKey = accountKey, entryId = entryId }
      assert.is_true(store:acquire_entry({
        accountKey = accountKey, actorKind = constants.ACTOR_KINDS.PLAYER,
        entryId = entryId, ownerId = "owner-" .. index, testAccountAlias = accountKey,
      }, 0).ok)
    end

    local bySecond, perSecond = {}, {}
    for second = 10, 40 do
      now = second
      store:tick_renewals(second, function(accountKey, _entryId, renew)
        local result = renew(second)
        if result and result.ok then
          bySecond[accountKey] = bySecond[accountKey] or {}
          bySecond[accountKey][#bySecond[accountKey] + 1] = second
          perSecond[second] = (perSecond[second] or 0) + 1
        end
      end)
    end
    local maxPerSecond, occupiedSeconds = 0, 0
    for second = 10, 19 do
      local count = perSecond[second] or 0
      maxPerSecond = math.max(maxPerSecond, count)
      if count > 0 then occupiedSeconds = occupiedSeconds + 1 end
    end
    assert.is_true(occupiedSeconds >= 8)
    assert.is_true(maxPerSecond <= 6)
    for _, account in ipairs(accounts) do
      local renewals = bySecond[account.accountKey]
      assert.is_true(#renewals >= 3)
      for index = 2, #renewals do
        assert.are.equal(10, renewals[index] - renewals[index - 1])
      end
    end

    local backend2 = datastore_fixture.new()
    local store2 = profile_store.new({
      storage = backend2:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-a2"),
      isolation = base_isolation("test_alpha"),
      nowClock = function() return 10 end,
      leaseTtlSeconds = 30,
      leaseRenewIntervalSeconds = 10,
    })
    local buckets, bucketSet = {}, {}
    for index = 1, 32 do
      local accountKey = string.format("fleet%02d", index)
      local entryId = "entry-" .. index
      assert.is_true(store2:acquire_entry({
        accountKey = accountKey, actorKind = constants.ACTOR_KINDS.PLAYER,
        entryId = entryId, ownerId = "owner-" .. index, testAccountAlias = accountKey,
      }, 0).ok)
    end
    local callsBeforeFaults = #backend2.calls
    for index = 1, 32 do
      local accountKey = string.format("fleet%02d", index)
      local entryId = "entry-" .. index
      if index == 1 then
        backend2:queue_update_fault(accountKey, {
          kind = "before_transform_error",
          message = "DataStore.GetAsync 311 NormalReadSpaceThrottle",
        })
      end
      local result = store2:renew_lease(accountKey, entryId, 10)
      assert.is_false(result.ok)
      assert.is_true(result.retryAfterSeconds > 0)
      if index == 1 then
        assert.is_false(result.notDispatched == true)
        assert.is_true(result.throttled)
        assert.is_true(result.retryAfterSeconds > 1.99 and result.retryAfterSeconds <= 2)
      else
        assert.is_true(result.notDispatched)
        assert.is_true(result.throttled)
        assert.is_false(result.transformRan)
        assert.is_true(result.retryAfterSeconds > 1.99 and result.retryAfterSeconds <= 2)
      end
      local bucket = math.floor(result.retryAfterSeconds + 1e-9)
      if not bucketSet[bucket] then
        bucketSet[bucket] = true
        buckets[#buckets + 1] = bucket
      end
    end
    assert.are.same({ 2 }, buckets)
    local faultDispatches = 0
    for index = callsBeforeFaults + 1, #backend2.calls do
      if backend2.calls[index].op == "update" then faultDispatches = faultDispatches + 1 end
    end
    assert.are.equal(1, faultDispatches, "同一波 32 档续租遇 311 只允许首个请求真实派发")
  end)

  it("提交结果未知时用 UseCache=false 且 WithKeyInfo=true 回读核对：已提交恢复原结果，未提交沿用原操作编号重试", function()
    local backend = datastore_fixture.new()
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-a"),
      isolation = base_isolation("test_alpha"),
    })

    local acquired = store:acquire_entry({
      accountKey = "u_alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-a:entry:1",
      ownerId = "owner-a",
      testAccountAlias = "test_alpha",
    }, 100)
    assert.is_true(acquired.ok)

    -- 放入过期读缓存（testProgress=0），确保回读必须关闭缓存 UseCache=false 才能读到真实已落盘值
    backend:set_stale_cache("se_cannon100_m0_test", "m0_scope_a", "u_alpha", acquired.profile)

    -- 场景 A：服务端已实际落盘但回包超时抛出未知错误
    backend:queue_update_fault("u_alpha", { kind = "unknown_after_commit", message = "timeout_after_commit" })
    local callsBeforeA = #backend.calls
    local resA = store:record_test_progress({
      accountKey = "u_alpha",
      entryId = "srv-a:entry:1",
      opId = "op-unknown-committed",
      delta = 1,
    }, 105)

    assert.is_true(resA.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.COMMITTED, resA.status)
    assert.is_true(resA.recoveredFromUnknown)
    assert.are.equal("op-unknown-committed", resA.opId)
    assert.are.equal(1, resA.profile.testProgress)
    assert.are.equal(1, resA.opResult.testProgress)
    -- 验证期间只发了 1 次 update + 1 次 UseCache=false, WithKeyInfo=true 的 get，未重复写
    assert.are.equal(callsBeforeA + 2, #backend.calls)
    assert.are.equal("update", backend.calls[callsBeforeA + 1].op)
    assert.are.equal("get", backend.calls[callsBeforeA + 2].op)
    assert.is_false(backend.calls[callsBeforeA + 2].useCache)
    assert.is_true(backend.calls[callsBeforeA + 2].withKeyInfo)

    -- 场景 B：未实际落盘且抛出未知错误 -> 闭缓存回读确认未提交 -> 沿用同一 opId 重试成功
    backend:queue_update_fault("u_alpha", { kind = "unknown_not_committed", message = "timeout_before_commit" })
    local callsBeforeB = #backend.calls
    local resB = store:record_test_progress({
      accountKey = "u_alpha",
      entryId = "srv-a:entry:1",
      opId = "op-unknown-retry",
      delta = 1,
    }, 110)

    assert.is_true(resB.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.COMMITTED, resB.status)
    assert.is_true(resB.retriedAfterReconcile)
    assert.are.equal("op-unknown-retry", resB.opId)
    assert.are.equal(2, resB.profile.testProgress)
    assert.are.equal(2, resB.opResult.testProgress)
    -- 验证调用序列：update(unknown) -> get(UseCache=false, WithKeyInfo=true) -> update(同 opId 成功)
    assert.are.equal(callsBeforeB + 3, #backend.calls)
    assert.are.equal("update", backend.calls[callsBeforeB + 1].op)
    assert.are.equal("get", backend.calls[callsBeforeB + 2].op)
    assert.is_false(backend.calls[callsBeforeB + 2].useCache)
    assert.is_true(backend.calls[callsBeforeB + 2].withKeyInfo)
    assert.are.equal("update", backend.calls[callsBeforeB + 3].op)
    assert.are.equal("committed", backend.calls[callsBeforeB + 3].outcome)
  end)

  it("每账号串行写入队列保证同账号严格串行，且异步响应返回时核对玩家与入场编号防止污染新入场", function()
    local backend = datastore_fixture.new()
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-a"),
      isolation = base_isolation("test_alpha"),
    })

    assert.is_true(store:acquire_entry({
      accountKey = "u_alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-a:entry:1",
      ownerId = "owner-1",
      testAccountAlias = "test_alpha",
    }, 100).ok)

    -- 串行队列：同一账号入队两笔任务，按 FIFO 严格串行推进且同时仅 1 笔在途
    local order = {}
    local q1 = store:enqueue_account_task("u_alpha", "srv-a:entry:1", "op-q1", function()
      order[#order + 1] = "run-q1"
      return store:record_test_progress({
        accountKey = "u_alpha",
        entryId = "srv-a:entry:1",
        opId = "op-q1",
        delta = 1,
      }, 101)
    end)
    local q2 = store:enqueue_account_task("u_alpha", "srv-a:entry:1", "op-q2", function()
      order[#order + 1] = "run-q2"
      return store:record_test_progress({
        accountKey = "u_alpha",
        entryId = "srv-a:entry:1",
        opId = "op-q2",
        delta = 1,
      }, 102)
    end)
    assert.are.equal(2, store:get_pending_queue_depth("u_alpha"))
    assert.are.same({}, order)

    local r1 = store:step_account_queue("u_alpha")
    assert.is_true(r1.ok)
    assert.are.equal(q1.taskId, r1.taskId)
    assert.are.equal(1, r1.result.profile.testProgress)
    assert.are.equal(1, store:get_pending_queue_depth("u_alpha"))

    local r2 = store:step_account_queue("u_alpha")
    assert.is_true(r2.ok)
    assert.are.equal(q2.taskId, r2.taskId)
    assert.are.equal(2, r2.result.profile.testProgress)
    assert.are.equal(0, store:get_pending_queue_depth("u_alpha"))
    assert.are.same({ "run-q1", "run-q2" }, order)

    -- 异步返回核对玩家与入场编号：旧入场签发令牌后离场重进，迟到的旧异步结果必须被拒绝
    local oldToken = store:create_async_guard("u_alpha", "srv-a:entry:1")
    assert.is_true(store:verify_async_guard(oldToken, "u_alpha", "srv-a:entry:1"))

    assert.is_true(store:release_entry({
      accountKey = "u_alpha",
      entryId = "srv-a:entry:1",
    }, 110).ok)

    assert.is_true(store:acquire_entry({
      accountKey = "u_alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-a:entry:2",
      ownerId = "owner-2",
      testAccountAlias = "test_alpha",
    }, 120).ok)

    local okOld, staleReason = store:verify_async_guard(oldToken, "u_alpha", "srv-a:entry:1")
    assert.is_false(okOld)
    assert.are.equal("stale_entry", staleReason)

    local okWrongAccount, wrongAccountReason = store:verify_async_guard(oldToken, "u_beta", "srv-a:entry:1")
    assert.is_false(okWrongAccount)
    assert.are.equal("account_mismatch", wrongAccountReason)

    -- 针对新入场的新令牌通过校验
    local newToken = store:create_async_guard("u_alpha", "srv-a:entry:2")
    assert.is_true(store:verify_async_guard(newToken, "u_alpha", "srv-a:entry:2"))
  end)

  it("正式离场将最终保存与释放写在同一转换中，且与 BindToClose 共用待保存任务并限制 30 秒上限与记录未决项", function()
    local backend = datastore_fixture.new()
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-a"),
      isolation = base_isolation("test_alpha"),
      shutdownWaitTimeoutSeconds = 30,
    })

    assert.is_true(store:acquire_entry({
      accountKey = "u_alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-a:entry:1",
      ownerId = "owner-a",
      testAccountAlias = "test_alpha",
    }, 100).ok)

    assert.is_true(store:acquire_entry({
      accountKey = "u_beta",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-a:entry:2",
      ownerId = "owner-b",
      testAccountAlias = "test_beta",
    }, 100).ok)

    -- 验证单次转换同时完成最终保存与释放写入权
    local callsBefore = #backend.calls
    local relA = store:release_entry({
      accountKey = "u_alpha",
      entryId = "srv-a:entry:1",
      opId = "op-leave-final-a",
      opType = "leave_save",
      finalMutator = function(draft)
        draft.testProgress = draft.testProgress + 1
        return true, { finalProgress = draft.testProgress }
      end,
    }, 110)

    assert.is_true(relA.ok)
    assert.is_true(relA.released)
    assert.are.equal(1, relA.profile.testProgress)
    assert.is_nil(relA.profile.lease.ownerId)
    assert.are.equal(callsBefore + 1, #backend.calls)
    assert.are.equal("update", backend.calls[#backend.calls].op)

    -- 模拟 PlayerRemoving 已登记待保存任务（u_beta），BindToClose 复用同一待保存任务不重复创建
    local taskBeta = store:register_leave_save_task({
      accountKey = "u_beta",
      entryId = "srv-a:entry:2",
      opId = "op-leave-final-b",
      opType = "leave_save",
      finalMutator = function(draft)
        draft.testProgress = draft.testProgress + 1
        return true, { finalProgress = draft.testProgress }
      end,
    }, 120)
    local taskBetaDup = store:register_leave_save_task({
      accountKey = "u_beta",
      entryId = "srv-a:entry:2",
      opId = "op-leave-final-b",
    }, 120)
    assert.are.equal(taskBeta.taskKey, taskBetaDup.taskKey)
    assert.are.equal(1, #store:list_pending_save_tasks())

    -- 模拟关服时 u_beta 的保存结果未知（超时未落盘），BindToClose 记为未决项并受 30 秒上限约束
    backend:queue_update_fault("u_beta", { kind = "unknown_not_committed", message = "shutdown_timeout" })
    backend:queue_get_fault("u_beta", { message = "shutdown_read_timeout" })

    local shutdownReport = store:run_shutdown_flush({
      nowSeconds = 125,
      elapsedSeconds = 30,
    })
    assert.are.equal(30, shutdownReport.maxWaitSeconds)
    assert.is_true(shutdownReport.timedOut)
    assert.are.equal(1, #shutdownReport.unresolved)
    assert.are.equal("u_beta", shutdownReport.unresolved[1].accountKey)
    assert.are.equal("op-leave-final-b", shutdownReport.unresolved[1].opId)

    -- 下次入场成功读回 u_beta 时，核对并记录未决项的下次读回结果
    local rejoinedBeta = store:acquire_entry({
      accountKey = "u_beta",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-a:entry:9",
      ownerId = "owner-b-2",
      testAccountAlias = "test_beta",
    }, 200)
    assert.is_true(rejoinedBeta.ok)
    assert.is_table(rejoinedBeta.unresolvedReadback)
    assert.are.equal(1, #rejoinedBeta.unresolvedReadback)
    assert.are.equal("op-leave-final-b", rejoinedBeta.unresolvedReadback[1].opId)
    assert.is_false(rejoinedBeta.unresolvedReadback[1].opAppliedInStorage)
    assert.are.equal(0, rejoinedBeta.unresolvedReadback[1].readbackProgress)

    local history = store:get_reconcile_history()
    assert.are.equal(1, #history)
    assert.are.equal("op-leave-final-b", history[1].opId)

    -- 关服窗口追踪：异步已完成任务正确计入 completedCount，超时挂起任务只记未决绝不二次同步执行 update
    local tracker = store:begin_shutdown_tracking(210)
    assert.are.equal(1, #tracker.taskKeys)
    local callsBeforeTimeout = #backend.calls
    local timeoutReport = store:finalize_shutdown_tracking(tracker, {
      nowSeconds = 240,
      elapsedSeconds = 30,
    })
    assert.is_true(timeoutReport.timedOut)
    assert.are.equal(0, timeoutReport.completedCount)
    assert.are.equal(1, #timeoutReport.unresolved)
    assert.are.equal("shutdown_timeout", timeoutReport.unresolved[1].reason)
    assert.are.equal(callsBeforeTimeout, #backend.calls)
  end)

  it("离场补写失败仍尝试远端释放写，保留原未决操作且绝不误放已接管的新租约", function()
    local backend = datastore_fixture.new()
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-a"),
      isolation = base_isolation("test_alpha"),
      leaseTtlSeconds = 30,
    })
    assert.is_true(store:acquire_entry({
      accountKey = "u_alpha", actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-a:entry:1", ownerId = "owner-a", testAccountAlias = "test_alpha",
    }, 100).ok)
    local task = store:register_leave_save_task({
      accountKey = "u_alpha", entryId = "srv-a:entry:1",
      opId = "save-op-failed", opType = "leave_save",
    }, 110)
    local callsBefore = #backend.calls
    local result = store:run_leave_save_task(task.taskKey, 110, {
      opId = "save-op-failed", reason = "leave_write_failed",
    })
    assert.is_false(result.ok)
    assert.is_true(result.remoteReleased)
    assert.are.equal("leave_write_failed", result.reason)
    assert.are.equal("save-op-failed", result.opId)
    assert.are.equal(callsBefore + 1, #backend.calls, "补写失败后仍必须发起一次远端释放写")
    assert.are.equal("update", backend.calls[#backend.calls].op)
    assert.is_nil(backend:peek_raw("se_cannon100_m0_test", "m0_scope_a", "u_alpha").lease.ownerId)
    assert.is_nil(store:get_active_lease("u_alpha"))
    assert.are.equal(0, #store:list_pending_save_tasks())
    local unresolved = store:list_unresolved_saves()
    assert.are.equal(1, #unresolved)
    assert.are.equal("save-op-failed", unresolved[1].opId)
    assert.are.equal("leave_write_failed", unresolved[1].reason)

    assert.is_true(store:acquire_entry({
      accountKey = "u_beta", actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-a:entry:2", ownerId = "owner-b", testAccountAlias = "test_beta",
    }, 200).ok)
    local nextStore = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-b"),
      isolation = base_isolation("test_beta"),
      leaseTtlSeconds = 30,
    })
    assert.is_true(nextStore:acquire_entry({
      accountKey = "u_beta", actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-b:entry:1", ownerId = "owner-b-next", testAccountAlias = "test_beta",
    }, 230).ok)
    local staleTask = store:register_leave_save_task({
      accountKey = "u_beta", entryId = "srv-a:entry:2", opId = "stale-save",
    }, 231)
    local stale = store:run_leave_save_task(staleTask.taskKey, 231, {
      opId = "stale-save", reason = "leave_write_failed",
    })
    assert.is_false(stale.ok)
    assert.is_false(stale.remoteReleased)
    local persisted = backend:peek_raw("se_cannon100_m0_test", "m0_scope_a", "u_beta")
    assert.are.equal("owner-b-next", persisted.lease.ownerId)
    assert.are.equal(2, persisted.lease.epoch)
  end)

  it("释放结果未知时按退避周期重发释放写，读回只作受控确认而不替代重发", function()
    local backend = datastore_fixture.new()
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-a"),
      isolation = base_isolation("test_alpha"),
      leaseTtlSeconds = 30,
    })
    assert.is_true(store:acquire_entry({
      accountKey = "u_alpha", actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-a:entry:1", ownerId = "owner-a", testAccountAlias = "test_alpha",
    }, 100).ok)
    local task = store:register_leave_save_task({
      accountKey = "u_alpha", entryId = "srv-a:entry:1", opId = "leave-op",
    }, 105)
    for _ = 1, 2 do
      backend:queue_update_fault("u_alpha", { kind = "unknown_not_committed", message = "reply_lost" })
    end
    local callsBefore = #backend.calls
    local now = 105
    local retries = 0
    local result = store:run_leave_save_task(task.taskKey, now, nil, function(outcome)
      retries = retries + 1
      assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, outcome.status)
      now = now + (outcome.retryAfterSeconds or 0.5)
      return now
    end)
    assert.is_true(result.ok)
    assert.is_true(result.released)
    assert.are.equal(2, retries)
    local updates, gets = 0, 0
    for index = callsBefore + 1, #backend.calls do
      if backend.calls[index].op == "update" then updates = updates + 1 end
      if backend.calls[index].op == "get" then gets = gets + 1 end
    end
    assert.are.equal(3, updates, "每轮未知后都必须重新发起释放写")
    assert.are.equal(2, gets, "每轮未知只允许一次受控回读，不能替代释放重发")
    assert.is_nil(backend:peek_raw("se_cannon100_m0_test", "m0_scope_a", "u_alpha").lease.ownerId)
    assert.is_nil(store:get_active_lease("u_alpha"))
    assert.are.equal(0, #store:list_pending_save_tasks())
    assert.are.equal(0, #store:list_unresolved_saves())

    local throttleBackend = datastore_fixture.new()
    local throttleStore = profile_store.new({
      storage = throttleBackend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-throttle"),
      isolation = base_isolation("test_alpha"),
      leaseTtlSeconds = 30,
    })
    assert.is_true(throttleStore:acquire_entry({
      accountKey = "u_alpha", actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-throttle:entry:1", ownerId = "owner-a", testAccountAlias = "test_alpha",
    }, 100).ok)
    for _ = 1, 3 do
      throttleBackend:queue_update_fault("u_alpha", {
        kind = "before_transform_error", message = "DataStore.GetAsync 311 NormalReadSpaceThrottle",
      })
    end
    local throttleTask = throttleStore:register_leave_save_task({
      accountKey = "u_alpha", entryId = "srv-throttle:entry:1", opId = "leave-throttle",
    }, 105)
    local throttleCallsBefore = #throttleBackend.calls
    local throttleNow = 105
    local throttleRetries = 0
    local throttleResult = throttleStore:run_leave_save_task(throttleTask.taskKey, 105, nil, function(outcome)
      throttleRetries = throttleRetries + 1
      assert.is_true(outcome.throttled)
      assert.is_true(outcome.retryAfterSeconds > 0)
      throttleNow = throttleNow + outcome.retryAfterSeconds
      return throttleNow
    end)
    assert.is_true(throttleResult.ok)
    assert.are.equal(3, throttleRetries)
    local throttleGets, throttleUpdates = 0, 0
    for index = throttleCallsBefore + 1, #throttleBackend.calls do
      if throttleBackend.calls[index].op == "get" then throttleGets = throttleGets + 1 end
      if throttleBackend.calls[index].op == "update" then throttleUpdates = throttleUpdates + 1 end
    end
    assert.are.equal(4, throttleUpdates)
    assert.are.equal(0, throttleGets, "变换前 311 不得回读，且每次重试仍应是释放写")
  end)

  it("宿主缺少跨次存储能力时降级为本地快照恢复并明确标注，绝不冒充真实跨次读回且保持两档隔离", function()
    local sharedLocalSnapshots = {}
    local store1 = profile_store.new({
      storage = nil,
      localSnapshotRepo = sharedLocalSnapshots,
      isolation = base_isolation("test_alpha"),
    })

    local a1 = store1:acquire_entry({
      accountKey = "u_alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-local:entry:1",
      ownerId = "owner-local-1",
      testAccountAlias = "test_alpha",
    }, 10)
    assert.is_true(a1.ok)
    assert.are.equal(profile_schema.RECOVERY_SOURCE.LOCAL_SNAPSHOT_FALLBACK, a1.recoverySource)
    assert.is_true(a1.isLocalSnapshotFallback)
    assert.is_truthy(a1.fallbackNotice)

    local p1 = store1:record_test_progress({
      accountKey = "u_alpha",
      entryId = "srv-local:entry:1",
      opId = "local-op-1",
      delta = 1,
    }, 15)
    assert.is_true(p1.ok)
    assert.are.equal(1, p1.profile.testProgress)
    assert.is_true(store1:release_entry({
      accountKey = "u_alpha",
      entryId = "srv-local:entry:1",
    }, 20).ok)

    -- 重建会话：用本地快照恢复，仍明确标注 local_snapshot_fallback，且甲乙隔离
    local store2 = profile_store.new({
      storage = nil,
      localSnapshotRepo = sharedLocalSnapshots,
      isolation = base_isolation("test_alpha"),
    })
    local a2 = store2:acquire_entry({
      accountKey = "u_alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-local:entry:2",
      ownerId = "owner-local-2",
      testAccountAlias = "test_alpha",
    }, 30)
    assert.is_true(a2.ok)
    assert.is_false(a2.createdNew)
    assert.are.equal(1, a2.profile.testProgress)
    assert.are.equal(profile_schema.RECOVERY_SOURCE.LOCAL_SNAPSHOT_FALLBACK, a2.recoverySource)
    assert.is_true(a2.isLocalSnapshotFallback)

    local b2 = store2:acquire_entry({
      accountKey = "u_beta",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-local:entry:3",
      ownerId = "owner-local-3",
      testAccountAlias = "test_beta",
    }, 30)
    assert.is_true(b2.ok)
    assert.is_true(b2.createdNew)
    assert.are.equal(0, b2.profile.testProgress)
    assert.is_true(b2.isLocalSnapshotFallback)
  end)

  it("真人与同编号本地机器人按键完全隔离，业务中止与不兼容版本均安全取消不污染主档", function()
    local backend = datastore_fixture.new()
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-a"),
      isolation = base_isolation("test_alpha"),
    })

    local pClaim = store:acquire_entry({
      accountKey = "10001",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-a:entry:1",
      ownerId = "owner-p",
      testAccountAlias = "test_alpha",
    }, 10)
    local bClaim = store:acquire_entry({
      accountKey = "bot_10001",
      actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
      entryId = "srv-a:entry:2",
      ownerId = "owner-b",
      testAccountAlias = "bot_alpha",
    }, 10)
    assert.is_true(pClaim.ok)
    assert.is_true(bClaim.ok)
    assert.are.equal("10001", pClaim.storageKey)
    assert.are.equal("bot_10001", bClaim.storageKey)

    assert.is_true(store:record_test_progress({
      accountKey = "10001",
      entryId = "srv-a:entry:1",
      opId = "op-p-1",
      delta = 1,
    }, 12).ok)
    assert.are.equal(1, store:get_active_lease("10001").profile.testProgress)
    assert.are.equal(0, store:get_active_lease("bot_10001").profile.testProgress)

    -- mutator 主动中止：返回 CANCELLED 且不写 processedOps、不递增修订号
    local revBefore = store:get_active_lease("10001").profile.revision
    local aborted = store:apply_account_mutation({
      accountKey = "10001",
      entryId = "srv-a:entry:1",
      opId = "op-aborted",
      opType = "purchase_check",
      mutator = function()
        return false, "purchase_limit_reached"
      end,
    }, 15)
    assert.is_false(aborted.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.CANCELLED, aborted.status)
    assert.are.equal(profile_schema.CANCEL_REASON.ABORTED_BY_MUTATOR, aborted.reason)
    assert.are.equal("purchase_limit_reached", aborted.detail)
    assert.are.equal(revBefore, store:get_active_lease("10001").profile.revision)

    -- 禁止绕过只读确认建档 & 禁止旧代码覆写更高版本主档
    local deniedNew, deniedDecision = profile_store.compute_claim_transition(nil, {
      accountKey = "u_x",
      ownerId = "owner-x",
      isolation = base_isolation("test_x"),
      nowSeconds = 10,
      allowCreateNew = false,
    })
    assert.is_nil(deniedNew)
    assert.are.equal(profile_schema.CANCEL_REASON.CREATE_NOT_ALLOWED, deniedDecision.reason)

    local futureRecord = {
      schemaVersion = profile_schema.SCHEMA_VERSION + 10,
      revision = 1,
      lease = { ownerId = nil, epoch = 1, expiresAtSeconds = 0 },
      testProgress = 0,
      processedOps = {},
    }
    local futureNext, futureDecision = profile_store.compute_claim_transition(futureRecord, {
      accountKey = "u_future",
      ownerId = "owner-f",
      isolation = base_isolation("test_f"),
      nowSeconds = 10,
      allowCreateNew = false,
    })
    assert.is_nil(futureNext)
    assert.are.equal(profile_schema.CANCEL_REASON.UNSUPPORTED_SCHEMA_VERSION, futureDecision.reason)
  end)

  it("跨服综合场景：311 与丢回包后过期接管，旧写者被拒且收益幂等释放归零", function()
    local backend = datastore_fixture.new()
    local storeA = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-a"),
      isolation = base_isolation("test_alpha"),
      leaseTtlSeconds = 30,
    })
    local storeB = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_scope_a", "srv-b"),
      isolation = base_isolation("test_alpha"),
      leaseTtlSeconds = 30,
    })
    local function reward(amount)
      return function(draft)
        draft.wallet.beriBalance = draft.wallet.beriBalance + amount
        draft.growth.xpQuarters = draft.growth.xpQuarters + amount
        return true, { beri = amount, xpQuarters = amount }
      end
    end
    local claimA = storeA:acquire_entry({
      accountKey = "u_alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-a:entry:1",
      ownerId = "owner-a",
      testAccountAlias = "test_alpha",
    }, 100)
    assert.is_true(claimA.ok)
    assert.are.equal(1, claimA.epoch)
    assert.is_true(storeA:apply_account_mutation({
      accountKey = "u_alpha", entryId = "srv-a:entry:1",
      opId = "kill:credit:reward-1", opType = "kill_credit", renewLease = false,
      mutator = reward(60),
    }, 101).ok)

    -- 变换前 311：确定未进入变换，只退避重排，不追加 GetAsync 回读。
    local callsBeforeThrottle = #backend.calls
    backend:queue_update_fault("u_alpha", {
      kind = "before_transform_error", message = "DataStore.GetAsync 311 NormalReadSpaceThrottle",
    })
    local throttled = storeA:apply_account_mutation({
      accountKey = "u_alpha", entryId = "srv-a:entry:1",
      opId = "kill:credit:reward-2", opType = "kill_credit", renewLease = false,
      mutator = reward(60),
    }, 102)
    assert.is_false(throttled.ok)
    assert.is_true(throttled.throttled)
    assert.is_false(throttled.transformRan)
    assert.equal(callsBeforeThrottle + 1, #backend.calls, "变换前 311 不得追加回读")
    assert.equal("update", backend.calls[#backend.calls].op)
    local retried = storeA:apply_account_mutation({
      accountKey = "u_alpha", entryId = "srv-a:entry:1",
      opId = "kill:credit:reward-2", opType = "kill_credit", renewLease = false,
      mutator = reward(60),
    }, 104)
    assert.is_true(retried.ok)
    assert.is_false(retried.idempotentReplay)

    -- 写后丢回包，且回读撞 311：远端已入账 60，调用方只得到限流退避信号。
    backend:queue_update_fault("u_alpha", { kind = "unknown_after_commit", message = "reply_lost_after_commit" })
    backend:queue_get_fault("u_alpha", { message = "DataStore.GetAsync 311 NormalReadSpaceThrottle" })
    local unknown = storeA:apply_account_mutation({
      accountKey = "u_alpha", entryId = "srv-a:entry:1",
      opId = "kill:credit:reward-3", opType = "kill_credit", renewLease = false,
      mutator = reward(60),
    }, 104)
    assert.is_false(unknown.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, unknown.status)
    assert.is_true(unknown.throttled)
    assert.is_true(unknown.transformRan)
    assert.is_true(unknown.readbackDeferred)
    assert.is_true((unknown.retryAfterSeconds or 0) > 0)
    assert.equal(180, backend:peek_raw("se_cannon100_m0_test", "m0_scope_a", "u_alpha").wallet.beriBalance)

    -- 旧租约在 130s 到期，新服只读预检发现未过期时等待，到期后递增代次接管。
    local waitingB = storeB:acquire_entry({
      accountKey = "u_alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-b:entry:1",
      ownerId = "owner-b",
      testAccountAlias = "test_alpha",
    }, 129)
    assert.is_false(waitingB.ok)
    assert.are.equal("waiting_lease", waitingB.state)
    local takeoverB = storeB:acquire_entry({
      accountKey = "u_alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "srv-b:entry:1",
      ownerId = "owner-b",
      testAccountAlias = "test_alpha",
    }, 130)
    assert.is_true(takeoverB.ok)
    assert.is_true(takeoverB.takeover)
    assert.are.equal(2, takeoverB.epoch)
    assert.are.equal(180, takeoverB.profile.wallet.beriBalance)

    -- 旧写者迟到重放原收益编号：被远端代次拒绝，不覆盖新主档。
    local staleReplay = storeA:apply_account_mutation({
      accountKey = "u_alpha", entryId = "srv-a:entry:1",
      opId = "kill:credit:reward-3", opType = "kill_credit", renewLease = false,
      mutator = reward(60),
    }, 131)
    assert.is_false(staleReplay.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.CANCELLED, staleReplay.status)
    assert.is_true(
      staleReplay.reason == profile_schema.CANCEL_REASON.LEASE_LOST
        or staleReplay.reason == profile_schema.CANCEL_REASON.LEASE_EXPIRED
    )
    assert.is_nil(storeA:get_active_lease("u_alpha"))
    local staleRelease = storeA:release_entry({
      accountKey = "u_alpha", entryId = "srv-a:entry:1",
    }, 132)
    assert.is_false(staleRelease.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.CANCELLED, staleRelease.status)
    local heldByB = backend:peek_raw("se_cannon100_m0_test", "m0_scope_a", "u_alpha")
    assert.are.equal("owner-b", heldByB.lease.ownerId)
    assert.are.equal(2, heldByB.lease.epoch)
    assert.are.equal(180, heldByB.wallet.beriBalance)

    -- 新持有者重放旧收益编号：命中 processedOps 幂等返回，不重复发奖。
    local replayByB = storeB:apply_account_mutation({
      accountKey = "u_alpha", entryId = "srv-b:entry:1",
      opId = "kill:credit:reward-3", opType = "kill_credit", renewLease = false,
      mutator = reward(60),
    }, 133)
    assert.is_true(replayByB.ok)
    assert.is_true(replayByB.idempotentReplay)
    assert.are.equal(180, replayByB.profile.wallet.beriBalance)
    assert.are.equal(60, replayByB.opResult.beri)
    local newReward = storeB:apply_account_mutation({
      accountKey = "u_alpha", entryId = "srv-b:entry:1",
      opId = "kill:credit:reward-b", opType = "kill_credit", renewLease = false,
      mutator = reward(25),
    }, 134)
    assert.is_true(newReward.ok)
    assert.are.equal(205, newReward.profile.wallet.beriBalance)
    local replayedNew = storeB:apply_account_mutation({
      accountKey = "u_alpha", entryId = "srv-b:entry:1",
      opId = "kill:credit:reward-b", opType = "kill_credit", renewLease = false,
      mutator = reward(25),
    }, 135)
    assert.is_true(replayedNew.ok)
    assert.is_true(replayedNew.idempotentReplay)
    assert.are.equal(205, replayedNew.profile.wallet.beriBalance)

    -- 新持有者释放归零：远端租约清空，历史收益与幂等记录保留，未决和本地租约归零。
    local released = storeB:release_entry({
      accountKey = "u_alpha", entryId = "srv-b:entry:1",
    }, 136)
    assert.is_true(released.ok)
    assert.is_true(released.released)
    local persisted = backend:peek_raw("se_cannon100_m0_test", "m0_scope_a", "u_alpha")
    assert.is_nil(persisted.lease.ownerId)
    assert.are.equal(0, persisted.lease.expiresAtSeconds)
    assert.are.equal(205, persisted.wallet.beriBalance)
    assert.is_not_nil(persisted.processedOps["kill:credit:reward-3"])
    assert.is_not_nil(persisted.processedOps["kill:credit:reward-b"])
    assert.is_nil(storeB:get_active_lease("u_alpha"))
    assert.are.equal(0, #storeA:list_pending_save_tasks())
    assert.are.equal(0, #storeB:list_pending_save_tasks())
    assert.are.equal(0, #storeA:list_unresolved_saves())
    assert.are.equal(0, #storeB:list_unresolved_saves())
  end)
end)
