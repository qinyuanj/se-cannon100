local constants = require("common.m0.constants")
local telemetry_guard = require("server.rules.m4.telemetry_guard")

describe("server.rules.m4.telemetry_guard (LogService 聚合器)", function()
  it("仅聚合错误与警告，按错误签名合并计数、附构建/运行/场景/操作编号并按确定性顺序导出", function()
    local aggregator = telemetry_guard.new_log_aggregator({
      buildTag = constants.BUILD_TAG,
      runId = "srv-m4-01",
      scene = "sea_main",
    })

    local ignoredOut = aggregator:on_message_out("normal output", telemetry_guard.MESSAGE_TYPES.OUTPUT, {
      operationId = "op-0",
    }, 10.0)
    assert.is_false(ignoredOut.accepted)
    assert.is_true(ignoredOut.ignored)
    assert.are.equal("ignored_level", ignoredOut.reason)

    local ignoredInfo = aggregator:on_message_out("boot info", "info", { operationId = "op-1" }, 10.1)
    assert.is_false(ignoredInfo.accepted)
    assert.is_true(ignoredInfo.ignored)

    local err1 = aggregator:on_message_out(
      "DataStore timeout for player 1001 at line 42",
      telemetry_guard.MESSAGE_TYPES.ERROR,
      { operationId = "op-save-1" },
      11.0
    )
    assert.is_true(err1.accepted)
    assert.are.equal(1, err1.count)

    local err2 = aggregator:on_message_out(
      "  DataStore   timeout for player 2002 at line 99 ",
      "MessageError",
      { operationId = "op-save-2" },
      12.5
    )
    assert.is_true(err2.accepted)
    assert.are.equal(err1.signature, err2.signature)
    assert.are.equal(2, err2.count)

    -- 兼容 LogRecord 表入参（EggyAPI.lua L1173 PascalCase 字段）
    local warn1 = aggregator:on_message_out({
      Message = "Berth queue near limit: 98",
      MessageType = telemetry_guard.MESSAGE_TYPES.WARNING,
      Timestamp = 13.0,
      Context = { scene = "harbor_north", operationId = "op-berth-1" },
    })
    assert.is_true(warn1.accepted)
    assert.are.equal(1, warn1.count)

    local snap = aggregator:snapshot()
    assert.are.equal(constants.BUILD_TAG, snap.buildTag)
    assert.are.equal("srv-m4-01", snap.runId)
    assert.are.equal("sea_main", snap.scene)
    assert.are.equal(3, snap.totalCaptured)
    assert.are.equal(2, snap.uniqueSignatures)
    assert.are.equal(2, snap.ignoredCount)
    assert.are.equal(0, snap.blockedReentryCount)
    assert.are.equal(2, #snap.entries)

    -- 确定性排序：error 签名与 warning 签名按字典序升序
    assert.is_true(snap.entries[1].signature < snap.entries[2].signature)

    local byLevel = {}
    for _, item in ipairs(snap.entries) do
      byLevel[item.level] = item
    end
    assert.are.equal(2, byLevel.error.count)
    assert.are.equal(11.0, byLevel.error.firstSeenAtSeconds)
    assert.are.equal(12.5, byLevel.error.lastSeenAtSeconds)
    assert.are.equal(constants.BUILD_TAG, byLevel.error.buildTag)
    assert.are.equal("srv-m4-01", byLevel.error.runId)
    assert.are.equal("sea_main", byLevel.error.scene)
    assert.are.equal("op-save-2", byLevel.error.lastOperationId)
    assert.are.same({ "op-save-1", "op-save-2" }, byLevel.error.operationIds)

    assert.are.equal(1, byLevel.warning.count)
    assert.are.equal("harbor_north", byLevel.warning.scene)
    assert.are.equal("op-berth-1", byLevel.warning.lastOperationId)

    -- 快照拷贝防外部篡改
    snap.entries[1].count = 999
    local flushed = aggregator:flush()
    assert.are.equal(2, #flushed.entries)
    assert.are_not.equal(999, flushed.entries[1].count)
    assert.are.equal(0, #aggregator:snapshot().entries)
  end)

  it("防重入守卫阻断 MessageOut 回调内递归写日志，且回调抛错后守卫必复位不锁死", function()
    local reentryResult = nil
    local shouldThrow = false
    local aggregator
    aggregator = telemetry_guard.new_log_aggregator({
      runId = "srv-m4-reentry",
      scene = "combat",
      onAggregate = function(_entry)
        reentryResult = aggregator:on_message_out(
          "recursive log emitted inside MessageOut listener",
          telemetry_guard.MESSAGE_TYPES.ERROR,
          { operationId = "op-recursive" },
          20.1
        )
        if shouldThrow then
          error("simulated listener crash")
        end
      end,
    })

    local first = aggregator:on_message_out(
      "primary combat warning",
      telemetry_guard.MESSAGE_TYPES.WARNING,
      { operationId = "op-1" },
      20.0
    )
    assert.is_true(first.accepted)
    assert.is_table(reentryResult)
    assert.is_false(reentryResult.accepted)
    assert.is_true(reentryResult.blocked)
    assert.are.equal("reentrant_log_blocked", reentryResult.reason)

    -- 回调抛错时经 pcall 隔离并复位防重入锁
    shouldThrow = true
    local second = aggregator:on_message_out(
      "error with throwing listener",
      telemetry_guard.MESSAGE_TYPES.ERROR,
      { operationId = "op-2" },
      21.0
    )
    assert.is_true(second.accepted)
    assert.is_true(second.callbackErrored)

    -- 守卫已复位，后续正常日志可以继续聚合
    shouldThrow = false
    local third = aggregator:on_message_out(
      "error after listener recovery",
      telemetry_guard.MESSAGE_TYPES.ERROR,
      { operationId = "op-3" },
      22.0
    )
    assert.is_true(third.accepted)
    assert.is_false(third.callbackErrored)

    local stats = aggregator:get_stats()
    assert.are.equal(3, stats.totalCaptured)
    assert.are.equal(3, stats.blockedReentryCount)
    assert.are.equal(1, stats.callbackErrorCount)
  end)
end)

local function make_fake_analytics(options)
  local opts = options or {}
  local calls = {}
  local service = {
    calls = calls,
  }
  function service:LogCustomEvent(player, eventName, value, customData)
    if opts.throwOnCustom then
      error(opts.throwOnCustom)
    end
    calls[#calls + 1] = {
      method = "LogCustomEvent",
      player = player,
      eventName = eventName,
      value = value,
      customData = customData,
    }
  end
  function service:LogEconomyEvent(player, flowType, currencyType, amount, endingBalance, transactionType, itemSku, customData)
    if opts.throwOnEconomy then
      error(opts.throwOnEconomy)
    end
    calls[#calls + 1] = {
      method = "LogEconomyEvent",
      player = player,
      flowType = flowType,
      currencyType = currencyType,
      amount = amount,
      endingBalance = endingBalance,
      transactionType = transactionType,
      itemSku = itemSku,
      customData = customData,
    }
  end
  return service
end

describe("server.rules.m4.telemetry_guard (AnalyticsService 正式埋点守卫)", function()
  it("严格校验事件名 <=50 [a-zA-Z0-9_]、仅限 CustomField01/02/03 并剔除非法字符后截断 256", function()
    local fakeAnalytics = make_fake_analytics()
    local guard = telemetry_guard.new_analytics_guard({
      analytics = fakeAnalytics,
    })
    local realPlayer = { userId = "u_1001", accountKey = "u_1001" }

    -- 恰好 50 字符合法事件名通过，并清洗 customData
    local name50 = string.rep("A", 50)
    local dirty280 = 'ab,cd"ef\rgh\nij' .. string.rep("x", 270)
    local resOk = guard:log_custom_event({
      player = realPlayer,
      accountKey = "u_1001",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      eventName = name50,
      value = 2.5,
      customData = {
        CustomField01 = dirty280,
        CustomField02 = 42,
        CustomField03 = true,
        CustomField04 = "must_be_dropped",
        extraKey = "must_be_dropped_too",
      },
    })
    assert.is_true(resOk.ok)
    assert.is_true(resOk.sent)
    assert.is_false(resOk.settlementBlocked)
    assert.are.same({ "CustomField04", "extraKey" }, resOk.droppedFields)

    assert.are.equal(1, #fakeAnalytics.calls)
    local call1 = fakeAnalytics.calls[1]
    assert.are.equal("LogCustomEvent", call1.method)
    assert.are.equal(name50, call1.eventName)
    assert.are.equal(2.5, call1.value)
    assert.are.equal(256, #call1.customData.CustomField01)
    assert.is_nil(call1.customData.CustomField01:find('[,"\r\n]'))
    assert.are.equal("abcdefghij" .. string.rep("x", 246), call1.customData.CustomField01)
    assert.are.equal(42, call1.customData.CustomField02)
    assert.is_true(call1.customData.CustomField03)
    assert.is_nil(call1.customData.CustomField04)
    assert.is_nil(call1.customData.extraKey)

    -- 丢弃 NaN / Inf / table 等非法 customData 值
    local nanValue = 0 / 0
    local cleanRes = guard:log_custom_event({
      player = realPlayer,
      accountKey = "u_1001",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      eventName = "first_combat",
      customData = {
        CustomField01 = nanValue,
        CustomField02 = math.huge,
        CustomField03 = { nested = 1 },
      },
    })
    assert.is_true(cleanRes.ok)
    assert.are.same({}, fakeAnalytics.calls[2].customData)
    assert.are.same({ "CustomField01", "CustomField02", "CustomField03" }, cleanRes.droppedFields)

    -- 51 字符、含连字符、含空格或空串一律拒绝
    for _, badName in ipairs({ "", string.rep("a", 51), "bad-name", "bad name", "中文事件" }) do
      local bad = guard:log_custom_event({
        player = realPlayer,
        accountKey = "u_1001",
        actorKind = constants.ACTOR_KINDS.PLAYER,
        eventName = badName,
      })
      assert.is_false(bad.ok)
      assert.is_false(bad.sent)
      assert.are.equal("invalid_event_name", bad.reason)
      assert.is_false(bad.settlementBlocked)
    end
    assert.are.equal(2, #fakeAnalytics.calls)
  end)

  it("严格校验经济事件 amount 截断 Int 后 >0、endingBalance >=0 与已确认流水守卫", function()
    local fakeAnalytics = make_fake_analytics()
    local guard = telemetry_guard.new_analytics_guard({
      analytics = fakeAnalytics,
    })
    local realPlayer = { userId = "u_2001", accountKey = "u_2001" }

    -- amount = 0.9 截断为 0 必须被拒
    local fracZero = guard:log_economy_event({
      player = realPlayer,
      accountKey = "u_2001",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      flowType = telemetry_guard.FLOW_TYPES.SOURCE,
      currencyType = "berry",
      amount = 0.9,
      endingBalance = 100,
      transactionType = "Gameplay",
      confirmed = true,
    })
    assert.is_false(fracZero.ok)
    assert.are.equal("invalid_amount", fracZero.reason)
    assert.are.equal(0, #fakeAnalytics.calls)

    -- 未确认经济流水必须阻断
    local unconfirmed = guard:log_economy_event({
      player = realPlayer,
      accountKey = "u_2001",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      flowType = telemetry_guard.FLOW_TYPES.SOURCE,
      currencyType = "berry",
      amount = 10,
      endingBalance = 110,
      transactionType = "Gameplay",
      confirmed = false,
    })
    assert.is_false(unconfirmed.ok)
    assert.is_true(unconfirmed.blocked)
    assert.are.equal("unconfirmed_economy_event", unconfirmed.reason)
    assert.are.equal(0, #fakeAnalytics.calls)

    -- amount = 1.9 截断为 1，endingBalance = 120.7 截断为 120 后正常上报
    local validEcon = guard:log_economy_event({
      player = realPlayer,
      accountKey = "u_2001",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      flowType = telemetry_guard.FLOW_TYPES.SINK,
      currencyType = "diamond",
      amount = 1.9,
      endingBalance = 120.7,
      transactionType = "Shop",
      itemSku = "skin_frigate_01",
      confirmed = true,
      customData = { CustomField01 = 'order,"123"\n' },
    })
    assert.is_true(validEcon.ok)
    assert.is_true(validEcon.sent)
    assert.are.equal(1, #fakeAnalytics.calls)
    local call = fakeAnalytics.calls[1]
    assert.are.equal("LogEconomyEvent", call.method)
    assert.are.equal("Sink", call.flowType)
    assert.are.equal(1, call.amount)
    assert.are.equal(120, call.endingBalance)
    assert.are.equal("skin_frigate_01", call.itemSku)
    assert.are.equal("order123", call.customData.CustomField01)

    -- 非法 flowType 被拒
    local badFlow = guard:log_economy_event({
      player = realPlayer,
      accountKey = "u_2001",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      flowType = "Grant",
      currencyType = "berry",
      amount = 5,
      endingBalance = 125,
      transactionType = "Gameplay",
      confirmed = true,
    })
    assert.is_false(badFlow.ok)
    assert.are.equal("invalid_flow_type", badFlow.reason)
  end)

  it("100% 阻断本地机器人与模拟交付写正式埋点，且底层缺失或抛异常时绝不阻断业务结算", function()
    local fakeAnalytics = make_fake_analytics()
    local guard = telemetry_guard.new_analytics_guard({
      analytics = fakeAnalytics,
    })
    local realPlayer = { userId = "u_3001", accountKey = "u_3001" }

    -- 1. 多种本地机器人特征均 100% 拦截
    local botCases = {
      { player = realPlayer, accountKey = "u_3001", actorKind = constants.ACTOR_KINDS.LOCAL_BOT },
      { player = realPlayer, accountKey = "bot_alpha", actorKind = constants.ACTOR_KINDS.PLAYER },
      { player = realPlayer, accountKey = "u_3001", isLocalBot = true },
      { player = { userId = "bot_1", isLocalBot = true }, accountKey = "u_3001" },
    }
    for _, botCase in ipairs(botCases) do
      local res = guard:log_custom_event({
        player = botCase.player,
        accountKey = botCase.accountKey,
        actorKind = botCase.actorKind,
        isLocalBot = botCase.isLocalBot,
        eventName = "first_spawn",
      })
      assert.is_false(res.ok)
      assert.is_true(res.blocked)
      assert.are.equal("local_bot_blocked", res.reason)
      assert.is_false(res.settlementBlocked)
    end

    -- 2. 多种模拟交付特征均 100% 拦截
    local simCases = {
      { isSimulated = true },
      { simulated = true },
      { deliverySource = "simulated" },
      { providerKind = "local_bot_mock" },
    }
    for _, simCase in ipairs(simCases) do
      local res = guard:log_economy_event({
        player = realPlayer,
        accountKey = "u_3001",
        actorKind = constants.ACTOR_KINDS.PLAYER,
        flowType = telemetry_guard.FLOW_TYPES.SOURCE,
        currencyType = "diamond",
        amount = 100,
        endingBalance = 100,
        transactionType = "Shop",
        confirmed = true,
        isSimulated = simCase.isSimulated,
        simulated = simCase.simulated,
        deliverySource = simCase.deliverySource,
        providerKind = simCase.providerKind,
      })
      assert.is_false(res.ok)
      assert.is_true(res.blocked)
      assert.are.equal("simulated_delivery_blocked", res.reason)
      assert.is_false(res.settlementBlocked)
    end
    assert.are.equal(0, #fakeAnalytics.calls)

    -- 3. 底层服务缺失时照常完成业务结算
    local missingGuard = telemetry_guard.new_analytics_guard({ analytics = nil })
    local settledBalance = 0
    local missingRes = missingGuard:log_economy_event({
      player = realPlayer,
      accountKey = "u_3001",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      flowType = telemetry_guard.FLOW_TYPES.SOURCE,
      currencyType = "berry",
      amount = 50,
      endingBalance = 50,
      transactionType = "Gameplay",
      confirmed = true,
    })
    settledBalance = settledBalance + 50
    assert.is_false(missingRes.ok)
    assert.are.equal("sink_unavailable", missingRes.reason)
    assert.is_false(missingRes.settlementBlocked)
    assert.are.equal(50, settledBalance)

    -- 4. 底层抛异常时经 pcall 隔离，业务结算不中断
    local crashingGuard = telemetry_guard.new_analytics_guard({
      analytics = make_fake_analytics({
        throwOnCustom = "analytics backend timeout",
        throwOnEconomy = "economy quota exceeded",
      }),
    })
    local crashCustom = crashingGuard:log_custom_event({
      player = realPlayer,
      accountKey = "u_3001",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      eventName = "player_revive",
    })
    assert.is_false(crashCustom.ok)
    assert.are.equal("sink_error", crashCustom.reason)
    assert.is_false(crashCustom.settlementBlocked)
    assert.is_truthy(crashCustom.error:find("analytics backend timeout", 1, true))

    local crashEcon = crashingGuard:log_economy_event({
      player = realPlayer,
      accountKey = "u_3001",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      flowType = telemetry_guard.FLOW_TYPES.SINK,
      currencyType = "berry",
      amount = 10,
      endingBalance = 40,
      transactionType = "Shop",
      confirmed = true,
    })
    assert.is_false(crashEcon.ok)
    assert.are.equal("sink_error", crashEcon.reason)
    assert.is_false(crashEcon.settlementBlocked)
    assert.are.equal(2, crashingGuard:get_stats().sinkErrorCount)
    assert.are.equal(4, guard:get_stats().blockedLocalBotCount)
    assert.are.equal(4, guard:get_stats().blockedSimulatedCount)
  end)
end)

local shutdown_orchestrator = require("server.rules.m4.shutdown_orchestrator")

describe("server.rules.m4.shutdown_orchestrator (关服排空与 BindToClose 30 秒编排器)", function()
  it("收到 ServerRestartScheduled 后立即停收新操作，先排空在途结算，再按确定性顺序错峰释放账号", function()
    local orch = shutdown_orchestrator.new({
      staggerBatchSize = 2,
      staggerIntervalSeconds = 1.0,
    })

    assert.is_true(orch:accepting_new_operations())
    local allowedBefore, reasonBefore = orch:check_operation_allowed("combat_fire")
    assert.is_true(allowedBefore)
    assert.is_nil(reasonBefore)

    -- 登记 2 笔在途结算与 5 个待释放账号（故意乱序注册以验证确定性排序）
    assert.is_true(orch:register_inflight_settlement({
      taskId = "settle_kill_2",
      accountKey = "u_02",
    }).ok)
    assert.is_true(orch:register_inflight_settlement({
      taskId = "settle_kill_1",
      accountKey = "u_01",
    }).ok)

    for _, acct in ipairs({ "u_05", "u_02", "u_04", "u_01", "u_03" }) do
      assert.is_true(orch:register_account_release({
        accountKey = acct,
        entryId = "entry_" .. acct,
      }).ok)
    end

    -- 收到计划重启信号（closeReason=1 对应 OfficalMaintenance）
    local scheduled = orch:on_server_restart_scheduled(150.0, 1, { maintenanceId = "maint-01" }, 100.0)
    assert.is_true(scheduled.ok)
    assert.are.equal(shutdown_orchestrator.PHASES.DRAINING, orch:get_phase())
    assert.is_false(orch:accepting_new_operations())
    local allowedAfter, reasonAfter = orch:check_operation_allowed("combat_fire")
    assert.is_false(allowedAfter)
    assert.are.equal("server_restarting", reasonAfter)

    -- 停收期新登记在途结算被拒
    local lateSettle = orch:register_inflight_settlement({ taskId = "settle_late", accountKey = "u_01" })
    assert.is_false(lateSettle.ok)
    assert.are.equal("server_restarting", lateSettle.reason)

    local dispatchLog = {}
    local function executor(task, nowSeconds)
      dispatchLog[#dispatchLog + 1] = {
        taskId = task.taskId,
        kind = task.kind,
        accountKey = task.accountKey,
        at = nowSeconds,
      }
      if task.taskId == "settle_kill_1" then
        return { status = "in_flight" }
      end
      return { status = "succeeded" }
    end

    -- t=100.0：先派发全部在途结算（settle_kill_1 进入 in_flight，settle_kill_2 直接 succeeded），此时绝不派发账号释放
    orch:step_drain(100.0, executor)
    assert.are.equal(2, #dispatchLog)
    assert.are.equal("settle_kill_1", dispatchLog[1].taskId)
    assert.are.equal("settle_kill_2", dispatchLog[2].taskId)

    -- t=100.5：settle_kill_1 仍在途，不二次执行，也不开始账号释放
    orch:step_drain(100.5, executor)
    assert.are.equal(2, #dispatchLog)

    -- t=100.8：异步结算 settle_kill_1 完成，随后 t=101.0 派发第 1 批释放（按字典序 u_01, u_02）
    local completed = orch:complete_task("settle_kill_1", { status = "committed" }, 100.8)
    assert.is_true(completed.updated)

    orch:step_drain(101.0, executor)
    assert.are.equal(4, #dispatchLog)
    assert.are.equal("u_01", dispatchLog[3].accountKey)
    assert.are.equal("u_02", dispatchLog[4].accountKey)

    -- t=101.5：未满错峰间隔 1.0s，不发第 2 批
    orch:step_drain(101.5, executor)
    assert.are.equal(4, #dispatchLog)

    -- t=102.0：到达间隔，发第 2 批（u_03, u_04）
    orch:step_drain(102.0, executor)
    assert.are.equal(6, #dispatchLog)
    assert.are.equal("u_03", dispatchLog[5].accountKey)
    assert.are.equal("u_04", dispatchLog[6].accountKey)

    -- t=103.0：发第 3 批（u_05）
    orch:step_drain(103.0, executor)
    assert.are.equal(7, #dispatchLog)
    assert.are.equal("u_05", dispatchLog[7].accountKey)

    -- 重复收到重启通知幂等，不重置进度
    local dupRestart = orch:on_server_restart_scheduled(155.0, 1, {}, 103.2)
    assert.is_true(dupRestart.ok)
    assert.is_true(dupRestart.duplicate)

    local report = orch:build_report(103.5)
    assert.are.equal(7, report.totalTasks)
    assert.are.equal(7, report.succeeded)
    assert.are.equal(0, report.cancelled)
    assert.are.equal(0, report.timedOut)
    assert.are.equal(0, report.pendingReview)
  end)

  it("在 BindToClose 30 秒硬上限内严格截断、绝不二次执行已在途异步释放，并准确守恒统计四态计数", function()
    -- 传入超过 30 秒的配置必须被钳制到 BIND_TO_CLOSE_TIMEOUT_SECONDS (30)
    local orch = shutdown_orchestrator.new({
      maxCloseWaitSeconds = 60,
      staggerBatchSize = 2,
      staggerIntervalSeconds = 10.0,
    })

    for _, acct in ipairs({ "u_01", "u_02", "u_03", "u_04", "u_05", "u_06", "u_07", "u_08" }) do
      orch:register_account_release({
        accountKey = acct,
        entryId = "entry_" .. acct,
      })
    end

    local attemptCounts = {}
    local function executor(task, _nowSeconds)
      attemptCounts[task.accountKey] = (attemptCounts[task.accountKey] or 0) + 1
      if task.accountKey == "u_01" then
        return { status = "committed" }
      elseif task.accountKey == "u_02" then
        return { status = "cancelled", reason = "lease_lost" }
      elseif task.accountKey == "u_03" then
        -- 已在途异步释放，在 30 秒内永远不回调完成，验证绝不被二次同步执行且最终归入 timedOut
        return { status = "in_flight" }
      elseif task.accountKey == "u_04" then
        return { status = "unknown", reason = "write_ack_lost" }
      elseif task.accountKey == "u_05" then
        error("simulated datastore crash during close")
      elseif task.accountKey == "u_06" then
        return { status = "succeeded" }
      end
      return { status = "succeeded" }
    end

    -- 批次时间点：
    -- t=200 (elapsed=0s): 派发 u_01 (succeeded), u_02 (cancelled)
    -- t=210 (elapsed=10s): 派发 u_03 (in_flight), u_04 (pendingReview: unknown)
    -- t=220 (elapsed=20s): 派发 u_05 (pendingReview: crash), u_06 (succeeded)
    -- t=230 (elapsed=30s): 触及 30 秒硬上限立即截断，u_07 / u_08 不再启动，与仍在途的 u_03 一起计入 timedOut
    local report = orch:run_bind_to_close({
      closeReason = 2,
      startSeconds = 200.0,
      stepSeconds = 1.0,
      executor = executor,
    })

    assert.are.equal(shutdown_orchestrator.PHASES.CLOSED, orch:get_phase())
    assert.is_false(report.acceptingNewOperations)
    assert.are.equal(30, report.maxWaitSeconds)
    assert.are.equal(30, report.elapsedSeconds)
    assert.is_true(report.timedOutReached)

    -- 绝不二次同步执行已在途异步释放（u_03 仅调用 1 次），超时后未轮到的 u_07/u_08 严格调用 0 次
    assert.are.equal(1, attemptCounts.u_03)
    assert.is_nil(attemptCounts.u_07)
    assert.is_nil(attemptCounts.u_08)

    -- 四态准确计数与守恒检验
    assert.are.equal(8, report.totalTasks)
    assert.are.equal(2, report.succeeded)      -- u_01, u_06
    assert.are.equal(1, report.cancelled)      -- u_02
    assert.are.equal(3, report.timedOut)       -- u_03(in_flight 超时), u_07, u_08(未轮到)
    assert.are.equal(2, report.pendingReview)  -- u_04(unknown), u_05(exception)
    assert.are.equal(
      report.totalTasks,
      report.succeeded + report.cancelled + report.timedOut + report.pendingReview
    )

    -- 关服锁定终态后，迟到的异步回调不得篡改已定稿计数
    local late = orch:complete_task("release:u_03", { status = "succeeded" }, 235.0)
    assert.is_false(late.updated)
    assert.are.equal("already_finalized", late.reason)
  end)
end)

local soak_window = require("server.rules.m4.soak_window")

local function make_bot_ids(count)
  local ids = {}
  for index = 1, count do
    ids[index] = string.format("bot_%03d", index)
  end
  return ids
end

local function drive_full_window_activity(window, botIds, startSeconds, options)
  local opts = options or {}
  local skipFireSegment = opts.skipFireSegment
  local skipHitSegment = opts.skipHitSegment
  local skipBotId = opts.skipBotId
  local endSegment = opts.endSegment or soak_window.SEGMENT_COUNT

  -- 在 60 个 10 秒段内安排服务端受理开火与舰对舰命中，确保全员覆盖（除非用例刻意跳过）。
  local activeBots = {}
  for index = 1, #botIds do
    if botIds[index] ~= skipBotId then
      activeBots[#activeBots + 1] = botIds[index]
    end
  end

  local botCursor = 1
  for seg = 1, endSegment do
    local segTime = startSeconds + (seg - 1) * soak_window.SEGMENT_DURATION_SECONDS + 0.5
    local firesInSegment = seg == 1 and (#activeBots - (endSegment - 1)) or 1
    if firesInSegment < 1 then
      firesInSegment = 1
    end
    for _ = 1, firesInSegment do
      local actor = activeBots[botCursor]
      botCursor = (botCursor % #activeBots) + 1
      if seg == skipFireSegment then
        window:record_fire({ botId = actor, accepted = false }, segTime)
      else
        window:record_fire({ botId = actor, accepted = true }, segTime)
      end
    end

    local attacker = activeBots[((seg - 1) % #activeBots) + 1]
    if seg == skipHitSegment then
      window:record_hit({ attackerBotId = attacker, targetKind = "chest" }, segTime + 0.1)
    else
      window:record_hit({ attackerBotId = attacker, targetKind = "ship" }, segTime + 0.1)
    end
  end
end

describe("server.rules.m4.soak_window (百船 600 秒 60×10s 连续交火窗口：10 组时间边界)", function()
  it("边界 1：100 名机器人满员出港后连续 600 秒全 60 段达标且全员开火，结算通过", function()
    local botIds = make_bot_ids(100)
    local window = soak_window.new()
    local started = window:set_bots_ready(botIds, 0.0)
    assert.is_true(started.ok)
    assert.are.equal(soak_window.STATES.RUNNING, started.state)
    assert.are.equal(0.0, started.windowStartSeconds)

    drive_full_window_activity(window, botIds, 0.0)
    local report = window:evaluate(600.0)
    assert.are.equal(soak_window.STATES.COMPLETED_PASS, report.state)
    assert.is_true(report.passed)
    assert.are.equal(600.0, report.continuousElapsedSeconds)
    assert.are.equal(0, report.remainingSeconds)
    assert.are.equal(0, report.interruptionCount)
    assert.are.same({}, report.missingFireSegments)
    assert.are.same({}, report.missingHitSegments)
    assert.are.same({}, report.inactiveBotIds)
  end)

  it("边界 2：第 599.8s 离场、599.9s 返回判定中断并从 0 重算完整 600 秒（截止 1199.9s）", function()
    local botIds = make_bot_ids(100)
    local window = soak_window.new()
    window:set_bots_ready(botIds, 0.0)
    drive_full_window_activity(window, botIds, 0.0)

    -- 第 599.8s 有机器人离场，立即判定中断并清空连续时长
    local left = window:remove_bot("bot_050", 599.8, "disconnected")
    assert.is_true(left.ok)
    assert.is_true(left.interrupted)
    assert.are.equal(soak_window.STATES.WAITING_ASSEMBLY, left.state)
    assert.are.equal(1, left.interruptionCount)
    assert.is_true(math.abs(left.interruption.elapsedBeforeInterrupt - 599.8) < 1e-9)

    -- 第 599.9s 该机器人返回并重新出港，从 599.9s 重新起算完整 600 秒
    assert.is_true(window:register_bot("bot_050", 599.9).ok)
    local resumed = window:set_bot_harbor_state("bot_050", true, 599.9)
    assert.is_true(resumed.ok)
    assert.are.equal(soak_window.STATES.RUNNING, resumed.state)
    assert.are.equal(599.9, resumed.windowStartSeconds)
    assert.are.equal(1199.9, resumed.windowEndSeconds)

    -- 原截止点 600.0s 时仅连续 0.1s，绝不能通过
    local at600 = window:evaluate(600.0)
    assert.are.equal(soak_window.STATES.RUNNING, at600.state)
    assert.is_false(at600.passed)
    assert.is_true(math.abs(at600.continuousElapsedSeconds - 0.1) < 1e-9)
    assert.is_true(math.abs(at600.remainingSeconds - 599.9) < 1e-9)

    -- 从 599.9s 起完整跑满 600 秒至 1199.9s 才通过
    drive_full_window_activity(window, botIds, 599.9)
    local beforeEnd = window:evaluate(1199.899)
    assert.are.equal(soak_window.STATES.RUNNING, beforeEnd.state)

    local finalReport = window:evaluate(1199.9)
    assert.are.equal(soak_window.STATES.COMPLETED_PASS, finalReport.state)
    assert.is_true(finalReport.passed)
    assert.are.equal(1, finalReport.interruptionCount)
    assert.are.equal(2, finalReport.attemptCount)
    assert.are.equal(600.0, finalReport.continuousElapsedSeconds)
  end)

  it("边界 3：恰好 600.0s 结算通过后，600.1s 离场不追溯中断，维持通过", function()
    local botIds = make_bot_ids(100)
    local window = soak_window.new()
    window:set_bots_ready(botIds, 0.0)
    drive_full_window_activity(window, botIds, 0.0)

    local passedReport = window:evaluate(600.0)
    assert.are.equal(soak_window.STATES.COMPLETED_PASS, passedReport.state)

    local afterLeft = window:remove_bot("bot_001", 600.1, "normal_leave")
    assert.is_true(afterLeft.ok)
    assert.is_false(afterLeft.interrupted)
    assert.are.equal(soak_window.STATES.COMPLETED_PASS, afterLeft.state)
    assert.are.equal(0, window:evaluate(600.2).interruptionCount)
  end)

  it("边界 4：599.999s 距 600 秒差 1ms 仍未完成，防浮点误差提前通过", function()
    local botIds = make_bot_ids(100)
    local window = soak_window.new()
    window:set_bots_ready(botIds, 0.0)
    drive_full_window_activity(window, botIds, 0.0)

    local almost = window:evaluate(599.999)
    assert.are.equal(soak_window.STATES.RUNNING, almost.state)
    assert.is_false(almost.passed)
    assert.is_true(almost.remainingSeconds > 0)
  end)

  it("边界 5：未满员（99/100）或满员但有船在港内不启动计时，满员全出港时刻才作为起点", function()
    local botIds = make_bot_ids(100)
    local window = soak_window.new()

    -- 先让 99 名入场并出港
    for index = 1, 99 do
      window:register_bot(botIds[index], 10.0)
      window:set_bot_harbor_state(botIds[index], true, 10.0)
    end
    assert.are.equal(soak_window.STATES.WAITING_ASSEMBLY, window:evaluate(15.0).state)

    -- 第 100 名仅入场未出港，期间发生开火命中仍不启动计时
    window:register_bot(botIds[100], 20.0)
    local preFire = window:record_fire({ botId = botIds[1], accepted = true }, 25.0)
    assert.is_false(preFire.recorded)
    assert.are.equal(soak_window.STATES.WAITING_ASSEMBLY, window:evaluate(30.0).state)

    -- t=40.0 第 100 名出港，窗口此时才以 40.0 为起点启动
    local launched = window:set_bot_harbor_state(botIds[100], true, 40.0)
    assert.are.equal(soak_window.STATES.RUNNING, launched.state)
    assert.are.equal(40.0, launched.windowStartSeconds)
    assert.are.equal(640.0, launched.windowEndSeconds)
  end)

  it("边界 6：基于起点绝对差值与半开区间精确分段（start+0/9.999 归第 1 段、start+10 归第 2 段、start+590/599.999 归第 60 段）", function()
    local botIds = make_bot_ids(4)
    local startSeconds = 1000.3
    local window = soak_window.new({ requiredBotCount = 4 })
    window:set_bots_ready(botIds, startSeconds)

    local f1a = window:record_fire({ botId = "bot_001", accepted = true }, startSeconds + 0.0)
    local f1b = window:record_fire({ botId = "bot_002", accepted = true }, startSeconds + 9.999)
    local f2 = window:record_fire({ botId = "bot_003", accepted = true }, startSeconds + 10.0)
    local f60a = window:record_fire({ botId = "bot_004", accepted = true }, startSeconds + 590.0)
    local f60b = window:record_fire({ botId = "bot_004", accepted = true }, startSeconds + 599.999)

    assert.are.equal(1, f1a.segmentIndex)
    assert.are.equal(1, f1b.segmentIndex)
    assert.are.equal(2, f2.segmentIndex)
    assert.are.equal(60, f60a.segmentIndex)
    assert.are.equal(60, f60b.segmentIndex)

    local snap = window:evaluate(startSeconds + 599.999)
    assert.are.equal(2, snap.segments[1].acceptedFires)
    assert.are.equal(1, snap.segments[2].acceptedFires)
    assert.are.equal(2, snap.segments[60].acceptedFires)
  end)

  it("边界 7：某段仅收到被拒开火（accepted=false）判失败并精确指明缺失开火段号", function()
    local botIds = make_bot_ids(100)
    local window = soak_window.new()
    window:set_bots_ready(botIds, 0.0)
    drive_full_window_activity(window, botIds, 0.0, { skipFireSegment = 37 })

    local report = window:evaluate(600.0)
    assert.are.equal(soak_window.STATES.COMPLETED_FAIL, report.state)
    assert.is_false(report.passed)
    assert.are.same({ 37 }, report.missingFireSegments)
    assert.are.same({}, report.missingHitSegments)
  end)

  it("边界 8：某段仅有非舰对舰命中（打宝箱）缺舰对舰命中判失败并指明缺失命中段号", function()
    local botIds = make_bot_ids(100)
    local window = soak_window.new()
    window:set_bots_ready(botIds, 0.0)
    drive_full_window_activity(window, botIds, 0.0, { skipHitSegment = 18 })

    local report = window:evaluate(600.0)
    assert.are.equal(soak_window.STATES.COMPLETED_FAIL, report.state)
    assert.is_false(report.passed)
    assert.are.same({}, report.missingFireSegments)
    assert.are.same({ 18 }, report.missingHitSegments)
  end)

  it("边界 9：60 段全达标但 1 名机器人全程未操船开火（99/100）判失败并指明未开火名单", function()
    local botIds = make_bot_ids(100)
    local window = soak_window.new()
    window:set_bots_ready(botIds, 0.0)
    drive_full_window_activity(window, botIds, 0.0, { skipBotId = "bot_100" })

    local report = window:evaluate(600.0)
    assert.are.equal(soak_window.STATES.COMPLETED_FAIL, report.state)
    assert.is_false(report.passed)
    assert.are.same({}, report.missingFireSegments)
    assert.are.same({}, report.missingHitSegments)
    assert.are.same({ "bot_100" }, report.inactiveBotIds)
  end)

  it("边界 10：连续多次中断（120.0s 与 599.8s）与回退时间戳防御，最终第 3 次完整窗口通过", function()
    local botIds = make_bot_ids(100)
    local window = soak_window.new()
    window:set_bots_ready(botIds, 0.0)

    -- 第 1 次中断：120.0s 离场，121.0s 返回
    local int1 = window:remove_bot("bot_010", 120.0, "timeout")
    assert.is_true(int1.interrupted)
    window:register_bot("bot_010", 121.0)
    window:set_bot_harbor_state("bot_010", true, 121.0)

    -- 注入回退时间戳必须被拒绝且不破坏当前窗口
    local regressed = window:evaluate(120.5)
    assert.is_false(regressed.ok)
    assert.are.equal("timestamp_regression", regressed.reason)

    -- 第 2 次中断：121.0 + 599.8 = 720.8s 离场，720.9s 返回
    local int2 = window:remove_bot("bot_099", 720.8, "leave")
    assert.is_true(int2.interrupted)
    window:register_bot("bot_099", 720.9)
    local restart3 = window:set_bot_harbor_state("bot_099", true, 720.9)
    assert.are.equal(720.9, restart3.windowStartSeconds)
    assert.are.equal(1320.9, restart3.windowEndSeconds)

    -- 第 3 次完整跑满 600 秒通过
    drive_full_window_activity(window, botIds, 720.9)
    local finalReport = window:evaluate(1320.9)
    assert.are.equal(soak_window.STATES.COMPLETED_PASS, finalReport.state)
    assert.is_true(finalReport.passed)
    assert.are.equal(2, finalReport.interruptionCount)
    assert.are.equal(3, finalReport.attemptCount)
    assert.are.equal(2, #finalReport.interruptions)
    assert.are.equal("bot_010", finalReport.interruptions[1].botId)
    assert.are.equal("bot_099", finalReport.interruptions[2].botId)
  end)
end)
