local constants = require("common.core.constants")
local protocol = require("common.protocol.protocol")
local route_config = require("common.domain.route_config")
local island_route = require("server.rules.island_route")
local session_registry = require("server.rules.session_registry")
local ship_control = require("server.rules.ship_control")
local profile_store = require("server.rules.profile_store")
local sync_client = require("client.rules.sync_client")
local datastore_fixture = require("tests.support.datastore_fixture")
local island_route_fixture = require("tests.support.island_route_fixture")

local function base_isolation(alias)
  return {
    mapId = "m0_test_map",
    environment = "studio_test",
    dataStoreName = "se_cannon100_m0_test",
    testScope = "m0_route_scope",
    testAccountAlias = alias or "test_alpha",
  }
end

local function make_spawn_points()
  return {
    { id = "spawn_1", position = { x = 0, y = 0, z = 48 }, headingDeg = 90, capacity = 4 },
  }
end

describe("common.m0.route_config 与 server.rules.island_route", function()
  it("提供手工维护的绕「海岛2」有序检查点配置，返回只读克隆且能拦截非法配置", function()
    local route = route_config.get_default_route()
    local ok, err = route_config.validate_route(route)
    assert.is_true(ok, tostring(err))
    assert.are.equal("island2_loop_v1", route.routeId)
    assert.are.equal("海岛2", route.islandName)
    assert.are.equal(1, route.progressDelta)
    assert.are.equal(4, #route.checkpoints)

    assert.are.same({ x = 150, y = 0, z = 150 }, route.islandCenter)
    local expected = {
      { id = "island2_north", x = 150, z = 186 },
      { id = "island2_east", x = 186, z = 150 },
      { id = "island2_south", x = 150, z = 114 },
      { id = "island2_west", x = 114, z = 150 },
    }
    for index, cp in ipairs(route.checkpoints) do
      assert.are.equal(expected[index].id, cp.id)
      assert.are.equal(expected[index].x, cp.x)
      assert.are.equal(expected[index].z, cp.z)
      assert.are.equal(12, cp.radiusMeters)
    end

    -- 修改返回值不会污染模块内部默认配置
    route.routeId = "mutated"
    route.checkpoints[1].x = 99999
    local fresh = route_config.get_default_route()
    assert.are.equal("island2_loop_v1", fresh.routeId)
    assert.are_not.equal(99999, fresh.checkpoints[1].x)

    -- 非法配置必须被校验拒绝
    local badEmpty, badEmptyReason = route_config.validate_route({
      routeId = "bad_route",
      islandName = "海岛2",
      progressDelta = 1,
      checkpoints = {},
    })
    assert.is_false(badEmpty)
    assert.are.equal("invalid_checkpoints", badEmptyReason)

    local badRadius, badRadiusReason = route_config.validate_route({
      routeId = "bad_route",
      islandName = "海岛2",
      progressDelta = 1,
      checkpoints = {
        { id = "cp1", x = 0, z = 0, radiusMeters = 0 },
      },
    })
    assert.is_false(badRadius)
    assert.are.equal("invalid_checkpoint_radius", badRadiusReason)
  end)

  it("按出船严格有序推进检查点，同一次出船首次完成派生确定性操作编号，换船或离场自动重置", function()
    local tracker = island_route.new()
    local route = route_config.get_default_route()
    local cps = route.checkpoints

    local function pose(accountKey, entryId, voyageId, x, z)
      return {
        accountKey = accountKey,
        entryId = entryId,
        voyageId = voyageId,
        position = { x = x, y = 0, z = z },
      }
    end

    -- 1) 跳点经过第 2、3、4 点不会推进进度
    local skipEast = island_route.observe_ship_pose(
      tracker, pose("u_alpha", "srv-1:entry:1", "srv-1:voyage:1", cps[2].x, cps[2].z), 10
    )
    assert.are.equal("in_progress", skipEast.action)
    assert.are.equal(0, skipEast.passedCount)
    assert.are.equal(1, skipEast.nextCheckpointIndex)

    -- 2) 刚好超出第 1 点触发半径不命中，刚好在边界内命中
    local missNorth = island_route.observe_ship_pose(
      tracker, pose("u_alpha", "srv-1:entry:1", "srv-1:voyage:1", cps[1].x + cps[1].radiusMeters + 0.01, cps[1].z), 11
    )
    assert.are.equal("in_progress", missNorth.action)
    assert.are.equal(0, missNorth.passedCount)

    local hitNorth = island_route.observe_ship_pose(
      tracker, pose("u_alpha", "srv-1:entry:1", "srv-1:voyage:1", cps[1].x + cps[1].radiusMeters, cps[1].z), 12
    )
    assert.are.equal("checkpoint_advanced", hitNorth.action)
    assert.are.equal(1, hitNorth.passedCount)
    assert.are.equal(2, hitNorth.nextCheckpointIndex)

    -- 3) 依次完成剩余 3 点，首次完成派生确定性 opId
    local hitEast = island_route.observe_ship_pose(
      tracker, pose("u_alpha", "srv-1:entry:1", "srv-1:voyage:1", cps[2].x, cps[2].z), 13
    )
    assert.are.equal("checkpoint_advanced", hitEast.action)
    assert.are.equal(2, hitEast.passedCount)

    local hitSouth = island_route.observe_ship_pose(
      tracker, pose("u_alpha", "srv-1:entry:1", "srv-1:voyage:1", cps[3].x, cps[3].z), 14
    )
    assert.are.equal("checkpoint_advanced", hitSouth.action)
    assert.are.equal(3, hitSouth.passedCount)

    local done1 = island_route.observe_ship_pose(
      tracker, pose("u_alpha", "srv-1:entry:1", "srv-1:voyage:1", cps[4].x, cps[4].z), 15
    )
    assert.are.equal("completed", done1.action)
    assert.are.equal(4, done1.passedCount)
    assert.is_table(done1.completion)
    assert.are.equal(
      "route:island2_loop_v1:acct:u_alpha:entry:srv-1:entry:1:voyage:srv-1:voyage:1",
      done1.completion.opId
    )
    assert.are.equal(
      island_route.derive_operation_id("island2_loop_v1", "u_alpha", "srv-1:entry:1", "srv-1:voyage:1"),
      done1.completion.opId
    )
    assert.are.equal(1, done1.completion.delta)
    assert.are.equal(15, done1.completion.completedAtSeconds)

    -- 4) 同一次出船再次绕过全部检查点不会重复触发完成
    for idx = 1, #cps do
      local repeatRes = island_route.observe_ship_pose(
        tracker, pose("u_alpha", "srv-1:entry:1", "srv-1:voyage:1", cps[idx].x, cps[idx].z), 20 + idx
      )
      assert.are.equal("already_completed", repeatRes.action)
      assert.is_nil(repeatRes.completion)
    end

    -- 5) 换船（新 voyageId）自动重置航线并派生新 opId
    local newVoyageHit1 = island_route.observe_ship_pose(
      tracker, pose("u_alpha", "srv-1:entry:1", "srv-1:voyage:2", cps[1].x, cps[1].z), 30
    )
    assert.are.equal("checkpoint_advanced", newVoyageHit1.action)
    assert.are.equal(1, newVoyageHit1.passedCount)
    island_route.observe_ship_pose(tracker, pose("u_alpha", "srv-1:entry:1", "srv-1:voyage:2", cps[2].x, cps[2].z), 31)
    island_route.observe_ship_pose(tracker, pose("u_alpha", "srv-1:entry:1", "srv-1:voyage:2", cps[3].x, cps[3].z), 32)
    local done2 = island_route.observe_ship_pose(
      tracker, pose("u_alpha", "srv-1:entry:1", "srv-1:voyage:2", cps[4].x, cps[4].z), 33
    )
    assert.are.equal("completed", done2.action)
    assert.are.equal(
      "route:island2_loop_v1:acct:u_alpha:entry:srv-1:entry:1:voyage:srv-1:voyage:2",
      done2.completion.opId
    )
    assert.are_not.equal(done1.completion.opId, done2.completion.opId)

    -- 6) 离场清理清除进程内航线进度
    local cleared = island_route.clear_account(tracker, "u_alpha")
    assert.is_true(cleared)
    assert.is_nil(island_route.get_progress(tracker, "u_alpha"))
  end)

  it("必测算例：甲首次完成记 1、同操作编号重放仍为 1、乙保持为 0、甲新航次获新编号变为 2 且独立于正式货币", function()
    local backend = datastore_fixture.new()
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_route_scope", "srv-run-1"),
      isolation = base_isolation("test_alpha"),
      leaseTtlSeconds = 60,
    })
    local registry = session_registry.new({
      runId = "srv-run-1",
      spawnPoints = make_spawn_points(),
    })
    local ctrl = ship_control.new({
      shoreObstacles = {
        { id = "island_2", kind = "circle", x = 0, z = 0, radius = 24 },
      },
    })
    local tracker = island_route.new()
    local route = route_config.get_default_route()
    local cps = route.checkpoints

    -- 甲与乙分别入场并完成读档出船
    local regAlpha = session_registry.register_player(registry, {
      accountKey = "u_alpha",
      displayName = "Alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "conn-a1",
      requiresRecovery = true,
    }, 10)
    local acqAlpha = store:acquire_entry({
      accountKey = "u_alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = regAlpha.session.entryId,
      ownerId = "owner-a1",
      testAccountAlias = "test_alpha",
    }, 10)
    assert.is_true(acqAlpha.ok)
    local spawnedAlpha = session_registry.complete_recovery(registry, "u_alpha", acqAlpha.sessionProfileData, 11)
    assert.are.equal("spawned", spawnedAlpha.action)
    local snapVersionBefore = spawnedAlpha.session.snapshotVersion

    local regBeta = session_registry.register_player(registry, {
      accountKey = "u_beta",
      displayName = "Beta",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "conn-b1",
      requiresRecovery = true,
    }, 10)
    local acqBeta = store:acquire_entry({
      accountKey = "u_beta",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = regBeta.session.entryId,
      ownerId = "owner-b1",
      testAccountAlias = "test_beta",
    }, 10)
    assert.is_true(acqBeta.ok)
    local spawnedBeta = session_registry.complete_recovery(registry, "u_beta", acqBeta.sessionProfileData, 11)
    assert.are.equal("spawned", spawnedBeta.action)

    -- 驱动简化船体完成甲的第 1 次绕「海岛2」航次
    ship_control.register_ship(ctrl, {
      accountKey = "u_alpha",
      entryId = spawnedAlpha.session.entryId,
      voyageId = spawnedAlpha.session.voyageId,
      position = { x = cps[1].x, y = 0, z = cps[1].z },
      headingDeg = 90,
    }, 12)
    ship_control.register_ship(ctrl, {
      accountKey = "u_beta",
      entryId = spawnedBeta.session.entryId,
      voyageId = spawnedBeta.session.voyageId,
      position = { x = 100, y = 0, z = 100 },
      headingDeg = 0,
    }, 12)

    local function drive_through_checkpoints(accountKey, entryId, voyageId, startTime)
      local completion = nil
      local t = startTime
      for idx = 1, #cps do
        ship_control.register_ship(ctrl, {
          accountKey = accountKey,
          entryId = entryId,
          voyageId = voyageId,
          position = { x = cps[idx].x, y = 0, z = cps[idx].z },
          headingDeg = 0,
        }, t)
        local stepRes = ship_control.step(ctrl, 0.05, t + 0.05)
        local obs = island_route.observe_step_result(tracker, stepRes, t + 0.05)
        if #obs.completions > 0 then
          assert.are.equal(1, #obs.completions)
          completion = obs.completions[1]
        end
        t = t + 1
      end
      return completion, t
    end

    local completion1, tAfter1 = drive_through_checkpoints(
      "u_alpha", spawnedAlpha.session.entryId, spawnedAlpha.session.voyageId, 20
    )
    assert.is_table(completion1)

    -- 1) 甲首次完成记 1，快照版本递增并反映最新已确认进度，钻石余额不受影响
    local commit1 = island_route.commit_completion(store, completion1, {
      registry = registry,
      playSessionId = "play-session-01",
      runId = "srv-run-1",
      testAccountAlias = "test_alpha",
    }, tAfter1)
    assert.is_true(commit1.ok)
    assert.is_false(commit1.idempotentReplay)
    assert.are.equal(1, commit1.confirmedProgress)
    assert.are.equal(1, commit1.opResult.testProgress)
    assert.are.equal(1, commit1.opResult.delta)
    assert.are.equal(0, commit1.profile.wallet.diamondBalance)
    assert.is_table(commit1.snapshotMessage)
    assert.is_true(protocol.validate_sync_snapshot(commit1.snapshotMessage))
    assert.are.equal(1, commit1.snapshotMessage.confirmedProgress)
    assert.is_true(commit1.snapshotMessage.snapshotVersion > snapVersionBefore)
    local snapVersionAfter1 = commit1.snapshotMessage.snapshotVersion

    -- 2) 同一操作编号重放：返回原处理结果，测试进度仍为 1
    local replay1 = island_route.commit_completion(store, completion1, {
      registry = registry,
      playSessionId = "play-session-01",
      runId = "srv-run-1",
      testAccountAlias = "test_alpha",
    }, tAfter1 + 1)
    assert.is_true(replay1.ok)
    assert.is_true(replay1.idempotentReplay)
    assert.are.equal(completion1.opId, replay1.opId)
    assert.are.equal(1, replay1.confirmedProgress)
    assert.are.same(commit1.opResult, replay1.opResult)
    assert.are.equal(0, replay1.profile.wallet.diamondBalance)
    assert.are.equal(1, session_registry.get_session(registry, "u_alpha").confirmedProgress)

    -- 3) 乙测试账号保持为 0（进程内快照与持久化主档均为 0）
    assert.are.equal(0, session_registry.get_session(registry, "u_beta").confirmedProgress)
    local betaPersisted = backend:peek_raw("se_cannon100_m0_test", "m0_route_scope", "u_beta")
    assert.are.equal(0, betaPersisted.testProgress)
    assert.are.same({}, betaPersisted.processedOps)

    -- 4) 甲完成新航次获得新操作编号后变为 2
    local newVoyageId = "srv-run-1:voyage:new-2"
    local completion2, tAfter2 = drive_through_checkpoints(
      "u_alpha", spawnedAlpha.session.entryId, newVoyageId, tAfter1 + 5
    )
    assert.is_table(completion2)
    assert.are_not.equal(completion1.opId, completion2.opId)

    local commit2 = island_route.commit_completion(store, completion2, {
      registry = registry,
      playSessionId = "play-session-01",
      runId = "srv-run-1",
      testAccountAlias = "test_alpha",
    }, tAfter2)
    assert.is_true(commit2.ok)
    assert.is_false(commit2.idempotentReplay)
    assert.are.equal(2, commit2.confirmedProgress)
    assert.are.equal(2, commit2.opResult.testProgress)
    assert.are.equal(0, commit2.profile.wallet.diamondBalance)
    assert.are.equal(2, commit2.snapshotMessage.confirmedProgress)
    assert.is_true(commit2.snapshotMessage.snapshotVersion > snapVersionAfter1)

    -- 乙仍保持 0
    local betaPersistedAfter = backend:peek_raw("se_cannon100_m0_test", "m0_route_scope", "u_beta")
    assert.are.equal(0, betaPersistedAfter.testProgress)
  end)

  it("正式离场并清空服务端进程内状态后重进读回已确认进度与已处理操作，原操作重放返回原结果且新入场/出船编号不重置进度与资产", function()
    local backend = datastore_fixture.new()
    local route = route_config.get_default_route()
    local cps = route.checkpoints

    -- === 第一次运行会话（srv-run-1）：甲入场、写入既有资产、绕岛完成记 1、正式离场并释放租约 ===
    local firstEntryId
    local firstVoyageId
    local completion1
    local commit1
    do
      local store1 = profile_store.new({
        storage = backend:open_handle("se_cannon100_m0_test", "m0_route_scope", "srv-run-1"),
        isolation = base_isolation("test_alpha"),
        leaseTtlSeconds = 60,
      })
      local registry1 = session_registry.new({
        runId = "srv-run-1",
        spawnPoints = make_spawn_points(),
      })
      local tracker1 = island_route.new()

      local join1 = session_registry.register_player(registry1, {
        accountKey = "u_alpha",
        displayName = "Alpha",
        actorKind = constants.ACTOR_KINDS.PLAYER,
        connectionId = "conn-1",
        requiresRecovery = true,
      }, 100)
      local acq1 = store1:acquire_entry({
        accountKey = "u_alpha",
        actorKind = constants.ACTOR_KINDS.PLAYER,
        entryId = join1.session.entryId,
        ownerId = "owner-guid-run1",
        testAccountAlias = "test_alpha",
      }, 100)
      assert.is_true(acq1.ok)
      local spawn1 = session_registry.complete_recovery(registry1, "u_alpha", acq1.sessionProfileData, 101)
      assert.are.equal("spawned", spawn1.action)
      firstEntryId = spawn1.session.entryId
      firstVoyageId = spawn1.session.voyageId

      -- 预先写入测试资产（钻石 100 + 永久自瞄已拥有且关闭），用于核实测试进度与重进均不重置资产
      local assetRes = store1:apply_account_mutation({
        accountKey = "u_alpha",
        entryId = firstEntryId,
        opId = "seed_assets_op_1",
        opType = "seed_test_assets",
        mutator = function(draft)
          draft.wallet.diamondBalance = 100
          draft.entitlements.autoAimOwned = true
          draft.entitlements.autoAimEnabled = false
          return true, { diamondBalance = 100, autoAimOwned = true, autoAimEnabled = false }
        end,
      }, 102)
      assert.is_true(assetRes.ok)

      -- 依次通过 4 个检查点完成第一次航线
      for idx = 1, #cps do
        local obs = island_route.observe_ship_pose(tracker1, {
          accountKey = "u_alpha",
          entryId = firstEntryId,
          voyageId = firstVoyageId,
          position = { x = cps[idx].x, y = 0, z = cps[idx].z },
        }, 110 + idx)
        if obs.action == "completed" then
          completion1 = obs.completion
        end
      end
      assert.is_table(completion1)

      commit1 = island_route.commit_completion(store1, completion1, {
        registry = registry1,
        playSessionId = "play-session-A",
        runId = "srv-run-1",
        testAccountAlias = "test_alpha",
        recoverySource = acq1.recoverySource,
      }, 120)
      assert.is_true(commit1.ok)
      assert.are.equal(1, commit1.confirmedProgress)
      assert.are.equal(100, commit1.profile.wallet.diamondBalance)
      assert.is_true(commit1.profile.entitlements.autoAimOwned)
      assert.is_false(commit1.profile.entitlements.autoAimEnabled)

      -- 核对可供 M0 交付检查表复查的结构化日志与格式化输出
      assert.is_table(commit1.auditLog)
      assert.are.equal("island_route_progress_confirmed", commit1.auditLog.event)
      assert.are.equal("island2_loop_v1", commit1.auditLog.routeId)
      assert.are.equal("海岛2", commit1.auditLog.islandName)
      assert.are.equal(completion1.opId, commit1.auditLog.opId)
      assert.are.equal("play-session-A", commit1.auditLog.playSessionId)
      assert.are.equal("srv-run-1", commit1.auditLog.runId)
      assert.are.equal("u_alpha", commit1.auditLog.accountKey)
      assert.are.equal("test_alpha", commit1.auditLog.testAccountAlias)
      assert.are.equal(firstEntryId, commit1.auditLog.entryId)
      assert.are.equal(firstVoyageId, commit1.auditLog.voyageId)
      assert.are.equal("committed", commit1.auditLog.status)
      assert.is_false(commit1.auditLog.idempotentReplay)
      assert.are.equal(1, commit1.auditLog.confirmedProgress)
      assert.are.equal(commit1.revision, commit1.auditLog.revision)
      assert.are.equal(commit1.snapshotMessage.snapshotVersion, commit1.auditLog.snapshotVersion)

      local formattedLog1 = island_route.format_audit_log(commit1.auditLog)
      assert.is_truthy(formattedLog1:find("opId=" .. completion1.opId, 1, true))
      assert.is_truthy(formattedLog1:find("session=play-session-A", 1, true))
      assert.is_truthy(formattedLog1:find("run=srv-run-1", 1, true))
      assert.is_truthy(formattedLog1:find("progress=1", 1, true))
      assert.is_truthy(formattedLog1:find("replay=false", 1, true))

      -- 正式离场：清理航线状态、离开会话并释放主档租约
      island_route.clear_account(tracker1, "u_alpha")
      local leaveCleanup = session_registry.leave_session(registry1, "u_alpha", 130)
      assert.are.equal("cleanup_ship", leaveCleanup.action)
      local saveTask = store1:register_leave_save_task({
        accountKey = "u_alpha",
        entryId = firstEntryId,
      }, 130)
      local leaveRelease = store1:run_leave_save_task(saveTask.taskKey, 130)
      assert.is_true(leaveRelease.ok)
      assert.is_true(leaveRelease.released)
    end

    -- === 第二次运行会话（srv-run-2）：以同一测试身份重进 ===
    local store2 = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_route_scope", "srv-run-2"),
      isolation = base_isolation("test_alpha"),
      leaseTtlSeconds = 60,
    })
    local registry2 = session_registry.new({
      runId = "srv-run-2",
      spawnPoints = make_spawn_points(),
    })
    local tracker2 = island_route.new()

    local join2 = session_registry.register_player(registry2, {
      accountKey = "u_alpha",
      displayName = "Alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "conn-2",
      requiresRecovery = true,
    }, 200)
    local acq2 = store2:acquire_entry({
      accountKey = "u_alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = join2.session.entryId,
      ownerId = "owner-guid-run2",
      testAccountAlias = "test_alpha",
    }, 200)
    assert.is_true(acq2.ok)
    assert.is_false(acq2.createdNew)
    assert.are.equal(1, acq2.profile.testProgress)
    assert.is_table(acq2.profile.processedOps[completion1.opId])
    assert.are.same(commit1.opResult, acq2.profile.processedOps[completion1.opId].result)

    local spawn2 = session_registry.complete_recovery(registry2, "u_alpha", acq2.sessionProfileData, 201)
    assert.are.equal("spawned", spawn2.action)
    local secondEntryId = spawn2.session.entryId
    local secondVoyageId = spawn2.session.voyageId

    -- 入场编号与出船编号均已更新，同时已确认进度与全部资产保持不变
    assert.are_not.equal(firstEntryId, secondEntryId)
    assert.are_not.equal(firstVoyageId, secondVoyageId)
    assert.are.equal(1, spawn2.session.confirmedProgress)
    assert.are.equal(100, spawn2.session.entitlements.diamondBalance)
    assert.is_true(spawn2.session.entitlements.autoAimOwned)
    assert.is_false(spawn2.session.entitlements.autoAimEnabled)
    assert.are.equal(1, spawn2.message.confirmedProgress)
    assert.are.equal(100, spawn2.message.entitlements.diamondBalance)

    -- 原操作编号跨次重放：在新入场下再次提交旧 opId 仍返回原结果，进度保持为 1
    local replayAfterRejoin = island_route.commit_completion(store2, completion1, {
      registry = registry2,
      entryId = secondEntryId,
      playSessionId = "play-session-B",
      runId = "srv-run-2",
      testAccountAlias = "test_alpha",
      recoverySource = acq2.recoverySource,
    }, 205)
    assert.is_true(replayAfterRejoin.ok)
    assert.is_true(replayAfterRejoin.idempotentReplay)
    assert.are.equal(completion1.opId, replayAfterRejoin.opId)
    assert.are.equal(1, replayAfterRejoin.confirmedProgress)
    assert.are.same(commit1.opResult, replayAfterRejoin.opResult)
    assert.are.equal(100, replayAfterRejoin.profile.wallet.diamondBalance)
    assert.is_true(replayAfterRejoin.profile.entitlements.autoAimOwned)
    assert.are.equal("island_route_progress_replayed", replayAfterRejoin.auditLog.event)
    assert.is_true(replayAfterRejoin.auditLog.idempotentReplay)
    assert.are.equal("play-session-B", replayAfterRejoin.auditLog.playSessionId)
    assert.are.equal(secondEntryId, replayAfterRejoin.auditLog.entryId)
    assert.are.equal(firstVoyageId, replayAfterRejoin.auditLog.voyageId)

    -- 新入场内以新出船编号完成绕岛航线 -> 派生全新 opId，测试进度推进至 2 且资产保持 100 钻石
    local completion2 = nil
    for idx = 1, #cps do
      local obs = island_route.observe_ship_pose(tracker2, {
        accountKey = "u_alpha",
        entryId = secondEntryId,
        voyageId = secondVoyageId,
        position = { x = cps[idx].x, y = 0, z = cps[idx].z },
      }, 210 + idx)
      if obs.action == "completed" then
        completion2 = obs.completion
      end
    end
    assert.is_table(completion2)
    assert.are_not.equal(completion1.opId, completion2.opId)

    local commit2 = island_route.commit_completion(store2, completion2, {
      registry = registry2,
      playSessionId = "play-session-B",
      runId = "srv-run-2",
      testAccountAlias = "test_alpha",
      recoverySource = acq2.recoverySource,
    }, 220)
    assert.is_true(commit2.ok)
    assert.is_false(commit2.idempotentReplay)
    assert.are.equal(2, commit2.confirmedProgress)
    assert.are.equal(100, commit2.profile.wallet.diamondBalance)
    assert.is_true(commit2.profile.entitlements.autoAimOwned)
    assert.is_false(commit2.profile.entitlements.autoAimEnabled)
    assert.are.equal(2, commit2.snapshotMessage.confirmedProgress)
  end)

  it("正式离场后迟到的旧入场航线提交被租约与入场校验拒绝，不污染主档或新入场快照", function()
    local backend = datastore_fixture.new()
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_route_scope", "srv-run-1"),
      isolation = base_isolation("test_alpha"),
      leaseTtlSeconds = 60,
    })
    local registry = session_registry.new({
      runId = "srv-run-1",
      spawnPoints = make_spawn_points(),
    })

    local join1 = session_registry.register_player(registry, {
      accountKey = "u_alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "conn-1",
      requiresRecovery = true,
    }, 10)
    local acq1 = store:acquire_entry({
      accountKey = "u_alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = join1.session.entryId,
      ownerId = "owner-1",
      testAccountAlias = "test_alpha",
    }, 10)
    local spawn1 = session_registry.complete_recovery(registry, "u_alpha", acq1.sessionProfileData, 11)
    local staleCompletion = {
      routeId = route_config.ROUTE_ID,
      islandName = route_config.ISLAND_NAME,
      accountKey = "u_alpha",
      entryId = spawn1.session.entryId,
      voyageId = spawn1.session.voyageId,
      opId = island_route.derive_operation_id(
        route_config.ROUTE_ID,
        "u_alpha",
        spawn1.session.entryId,
        spawn1.session.voyageId
      ),
      delta = 1,
      completedAtSeconds = 12,
    }

    -- 玩家先离场并释放租约
    session_registry.leave_session(registry, "u_alpha", 13)
    store:release_entry({ accountKey = "u_alpha", entryId = spawn1.session.entryId }, 13)

    -- 迟到的旧完成提交被取消，且产出可审计的失败日志
    local lateCommit = island_route.commit_completion(store, staleCompletion, {
      registry = registry,
      playSessionId = "play-session-C",
      runId = "srv-run-1",
      testAccountAlias = "test_alpha",
    }, 14)
    assert.is_false(lateCommit.ok)
    assert.are.equal("cancelled", lateCommit.status)
    assert.is_nil(lateCommit.snapshotMessage)
    assert.are.equal("island_route_progress_failed", lateCommit.auditLog.event)
    assert.are.equal("cancelled", lateCommit.auditLog.status)

    local persisted = backend:peek_raw("se_cannon100_m0_test", "m0_route_scope", "u_alpha")
    assert.are.equal(0, persisted.testProgress)
  end)

  it("老档从东港经西北门绕海岛2，写入超时后双端与重进均只增加一次进度", function()
    local backend = datastore_fixture.new()
    local previous = require("server.rules.profile_schema").create_new_profile({
      accountKey = "u_alpha", ownerId = "previous-run", nowSeconds = -100, isolation = base_isolation("test_alpha"),
    })
    previous.testProgress = 4
    backend:seed_raw("se_cannon100_m0_test", "m0_route_scope", "u_alpha", previous)
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_test", "m0_route_scope", "srv-run-e2e"),
      isolation = base_isolation("test_alpha"),
      leaseTtlSeconds = 60,
    })
    local route = route_config.get_default_route()
    local harbor = require("common.domain.scene_config").get_scene().harbor
    local registry = session_registry.new({
      runId = "srv-run-e2e",
      spawnPoints = {
        { id = "west", position = harbor.berths[1], headingDeg = -90, capacity = 1 },
      },
    })
    local ctrl = ship_control.new({
      shoreObstacles = {
        { id = "west_reef", kind = "circle", x = 160.5, z = 0, radius = 10 },
        { id = "north_reef", kind = "circle", x = 187.5, z = 27, radius = 10 },
        {
          id = "island_2",
          kind = "circle",
          x = route.islandCenter.x,
          z = route.islandCenter.z,
          radius = route.islandApproxRadiusMeters,
        },
      },
    })
    local tracker = island_route.new({ route = route })

    -- 建立客户端同步状态机并完成初始握手
    local client = sync_client.new({ runId = "cli-run-e2e" })
    sync_client.set_network_ready(client, true)
    local req = sync_client.start_sync(client, 0)
    local sender = {
      accountKey = "u_alpha",
      displayName = "Alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "conn-e2e",
      requiresRecovery = true,
    }
    local firstResp = session_registry.handle_sync_request(registry, sender, req.message, 0)
    local cliRecovering = sync_client.handle_server_message(client, firstResp.message, 0.1)
    assert.are.equal("applied", cliRecovering.action)

    local acq = store:acquire_entry({
      accountKey = "u_alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = firstResp.session.entryId,
      ownerId = "owner-e2e",
      testAccountAlias = "test_alpha",
    }, 0.2)
    assert.is_true(acq.ok)
    local spawned = session_registry.complete_recovery(registry, "u_alpha", acq.sessionProfileData, 0.3)
    local cliInit = sync_client.handle_server_message(client, spawned.message, 0.35)
    assert.are.equal("applied", cliInit.action)
    assert.are.equal(previous.testProgress, client.currentSnapshot.confirmedProgress)

    ship_control.register_ship(ctrl, {
      accountKey = "u_alpha",
      entryId = spawned.session.entryId,
      voyageId = spawned.session.voyageId,
      position = spawned.session.shipPosition,
      headingDeg = spawned.session.shipHeadingDeg,
    }, 0.4)

    local waypoints = route_config.get_approach()
    for _, waypoint in ipairs(island_route_fixture.waypoints(route)) do
      waypoints[#waypoints + 1] = waypoint
    end
    local seq = 0
    local now = 1.0
    local dt = 0.2
    local completion = nil

    local passedGate = false
    for _, wp in ipairs(waypoints) do
      for _ = 1, 90 do
        local ship = ship_control.get_ship(ctrl, "u_alpha")
        if math.abs(ship.position.x - 169.5) <= 2 and math.abs(ship.position.z - 18) <= 2 then
          passedGate = true
        end
        local dx = wp.x - ship.position.x
        local dz = wp.z - ship.position.z
        if (dx * dx + dz * dz) <= 4 then
          break
        end
        seq = seq + 1
        local inputMsg = protocol.build_control_input({
          entryId = spawned.session.entryId,
          voyageId = spawned.session.voyageId,
          inputSeq = seq,
          dirX = dx,
          dirZ = dz,
          throttle = 1,
          isStop = false,
        })
        local sub = ship_control.submit_input(ctrl, sender, inputMsg, now)
        assert.is_true(sub.accepted)
        now = now + dt
        local stepRes = ship_control.step(ctrl, dt, now)
        assert.is_false(stepRes.ships[1].collidedShore)
        local obs = island_route.observe_step_result(tracker, stepRes, now)
        if #obs.completions > 0 then
          completion = obs.completions[1]
          break
        end
      end
      if completion then
        break
      end
    end

    assert.is_true(passedGate)
    assert.is_table(completion)

    -- 写入后超时，串行队列回读确认本航次只记一次。
    backend:queue_update_fault("u_alpha", { kind = "unknown_after_commit" })
    local commitResult = nil
    store:enqueue_account_task("u_alpha", spawned.session.entryId, completion.opId, function()
      commitResult = island_route.commit_completion(store, completion, {
        registry = registry,
        playSessionId = "play-session-e2e",
        runId = "srv-run-e2e",
        testAccountAlias = "test_alpha",
      }, now + 0.1)
      return commitResult
    end)
    local drained = store:drain_account_queue("u_alpha")
    assert.are.equal(1, #drained)
    assert.is_true(drained[1].ok)
    assert.is_true(commitResult.ok)
    assert.is_true(commitResult.recoveredFromUnknown)
    assert.are.equal(previous.testProgress + 1, commitResult.confirmedProgress)
    assert.is_table(commitResult.snapshotMessage)

    local cliUpdated = sync_client.handle_server_message(client, commitResult.snapshotMessage, now + 0.2)
    assert.are.equal("applied", cliUpdated.action)
    assert.are.equal(previous.testProgress + 1, client.currentSnapshot.confirmedProgress)
    assert.are.equal(commitResult.snapshotMessage.snapshotVersion, client.lastSnapshotVersion)

    assert.is_true(store:release_entry({ accountKey = "u_alpha", entryId = spawned.session.entryId }, now + 1).ok)
    local rejoined = store:acquire_entry({
      accountKey = "u_alpha", actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = "next-entry", ownerId = "next-run", testAccountAlias = "test_alpha",
    }, now + 2)
    assert.is_true(rejoined.ok)
    assert.are.equal(previous.testProgress + 1, rejoined.sessionProfileData.confirmedProgress)
    assert.is_table(rejoined.profile.processedOps[completion.opId])
  end)
end)
