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
end)
