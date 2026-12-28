local constants = require("common.m0.constants")
local local_bot = require("server.rules.local_bot")
local profile_schema = require("server.rules.profile_schema")
local telemetry_guard = require("server.rules.m4.telemetry_guard")
local shutdown_orchestrator = require("server.rules.m4.shutdown_orchestrator")
local soak_window = require("server.rules.m4.soak_window")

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

  it("显式 ctx.signature 按日志级别隔离防串并，且自定义 signatureResolver 受防重入锁与 pcall 隔离", function()
    local reentryFromResolver = nil
    local throwInResolver = false
    local aggregator
    aggregator = telemetry_guard.new_log_aggregator({
      runId = "srv-m4-sig",
      scene = "harbor",
      signatureResolver = function(messageType, message, _ctx)
        reentryFromResolver = aggregator:on_message_out(
          "reentry inside resolver",
          telemetry_guard.MESSAGE_TYPES.ERROR,
          {},
          30.1
        )
        if throwInResolver then
          error("resolver crashed")
        end
        return "custom_" .. tostring(messageType) .. ":" .. tostring(message)
      end,
    })

    -- 相同显式签名在 WARNING 与 ERROR 下必须分桶，绝不串并
    local w = aggregator:on_message_out(
      "shared warning msg",
      telemetry_guard.MESSAGE_TYPES.WARNING,
      { signature = "db_slow" },
      30.0
    )
    local e = aggregator:on_message_out(
      "shared error msg",
      telemetry_guard.MESSAGE_TYPES.ERROR,
      { signature = "db_slow" },
      30.5
    )
    assert.is_true(w.accepted)
    assert.is_true(e.accepted)
    assert.are_not.equal(w.signature, e.signature)
    assert.are.equal("warning:db_slow", w.signature)
    assert.are.equal("error:db_slow", e.signature)
    assert.are.equal(1, w.count)
    assert.are.equal(1, e.count)

    -- 自定义 signatureResolver 内触发重入必须被阻断
    local customOk = aggregator:on_message_out(
      "normal custom msg",
      telemetry_guard.MESSAGE_TYPES.ERROR,
      {},
      31.0
    )
    assert.is_true(customOk.accepted)
    assert.are.equal("custom_3:normal custom msg", customOk.signature)
    assert.is_table(reentryFromResolver)
    assert.is_false(reentryFromResolver.accepted)
    assert.is_true(reentryFromResolver.blocked)
    assert.are.equal("reentrant_log_blocked", reentryFromResolver.reason)

    -- 自定义 signatureResolver 抛错必须经 pcall 隔离、回退默认签名并复位重入锁
    throwInResolver = true
    local fallbackRes = aggregator:on_message_out(
      "resolver crash msg 42",
      telemetry_guard.MESSAGE_TYPES.ERROR,
      {},
      32.0
    )
    assert.is_true(fallbackRes.accepted)
    assert.is_true(fallbackRes.callbackErrored)
    assert.are.equal("error:resolver crash msg <num>", fallbackRes.signature)

    -- 锁已复位，后续正常日志可继续处理
    throwInResolver = false
    local afterCrash = aggregator:on_message_out(
      "recovered msg",
      telemetry_guard.MESSAGE_TYPES.WARNING,
      {},
      33.0
    )
    assert.is_true(afterCrash.accepted)
    assert.is_false(afterCrash.callbackErrored)
    assert.are.equal("custom_2:recovered msg", afterCrash.signature)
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
    assert.is_nil(resOk.settlementBlocked)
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

    -- UTF-8 多字节（中文与 4 字节 Emoji）按字符数安全截断至 256 字符，不劈断码点；非法字节也不劈断合法多字节
    local cjk260 = string.rep("海", 260)
    local emojiMixed = string.rep("⚓", 100) .. string.rep("炮", 200)
    local invalidBytesMixed = string.rep("船", 255) .. "\255" .. "港"
    local utf8Res = guard:log_custom_event({
      player = realPlayer,
      accountKey = "u_1001",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      eventName = telemetry_guard.EVENTS.ENTRY,
      customData = {
        CustomField01 = cjk260,
        CustomField02 = emojiMixed,
        CustomField03 = invalidBytesMixed,
      },
    })
    assert.is_true(utf8Res.ok)
    local utf8Call = fakeAnalytics.calls[2]
    assert.are.equal(256, utf8.len(utf8Call.customData.CustomField01))
    assert.are.equal(string.rep("海", 256), utf8Call.customData.CustomField01)
    assert.are.equal(256, utf8.len(utf8Call.customData.CustomField02))
    assert.are.equal(string.rep("⚓", 100) .. string.rep("炮", 156), utf8Call.customData.CustomField02)
    assert.are.equal(string.rep("船", 255) .. "\255", utf8Call.customData.CustomField03)

    -- 丢弃 NaN / Inf / table 等非法 customData 值
    local nanValue = 0 / 0
    local cleanRes = guard:log_custom_event({
      player = realPlayer,
      accountKey = "u_1001",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      eventName = telemetry_guard.EVENTS.FIRST_COMBAT,
      customData = {
        CustomField01 = nanValue,
        CustomField02 = math.huge,
        CustomField03 = { nested = 1 },
      },
    })
    assert.is_true(cleanRes.ok)
    assert.are.same({}, fakeAnalytics.calls[3].customData)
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
      assert.is_nil(bad.settlementBlocked)
    end
    assert.are.equal(3, #fakeAnalytics.calls)
  end)

  it("严格校验经济事件 amount 截断 Int 后 >0、endingBalance >=0、itemSku 防注入与 confirmed fail-closed", function()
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

    -- 未确认或漏传 confirmed（nil / false / 非 true）必须 fail-closed 阻断
    for _, confirmedVal in ipairs({ false, "yes", 1 }) do
      local unconfirmed = guard:log_economy_event({
        player = realPlayer,
        accountKey = "u_2001",
        actorKind = constants.ACTOR_KINDS.PLAYER,
        flowType = telemetry_guard.FLOW_TYPES.SOURCE,
        currencyType = "berry",
        amount = 10,
        endingBalance = 110,
        transactionType = "Gameplay",
        confirmed = confirmedVal,
      })
      assert.is_false(unconfirmed.ok)
      assert.is_true(unconfirmed.blocked)
      assert.are.equal("unconfirmed_economy_event", unconfirmed.reason)
    end
    local missingConfirmed = guard:log_economy_event({
      player = realPlayer,
      accountKey = "u_2001",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      flowType = telemetry_guard.FLOW_TYPES.SOURCE,
      currencyType = "berry",
      amount = 10,
      endingBalance = 110,
      transactionType = "Gameplay",
    })
    assert.is_false(missingConfirmed.ok)
    assert.is_true(missingConfirmed.blocked)
    assert.are.equal("unconfirmed_economy_event", missingConfirmed.reason)
    assert.are.equal(0, #fakeAnalytics.calls)

    -- 负 endingBalance 必须被拒
    local negBalance = guard:log_economy_event({
      player = realPlayer,
      accountKey = "u_2001",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      flowType = telemetry_guard.FLOW_TYPES.SINK,
      currencyType = "berry",
      amount = 10,
      endingBalance = -1,
      transactionType = "Shop",
      confirmed = true,
    })
    assert.is_false(negBalance.ok)
    assert.are.equal("invalid_ending_balance", negBalance.reason)

    -- 非法 itemSku（空串、超 50 字符、含逗号/引号/换行分隔符）必须被拒
    for _, badSku in ipairs({ "", string.rep("s", 51), "sku,inject", 'sku"quote', "sku\nnewline", "sku\rcr" }) do
      local badSkuRes = guard:log_economy_event({
        player = realPlayer,
        accountKey = "u_2001",
        actorKind = constants.ACTOR_KINDS.PLAYER,
        flowType = telemetry_guard.FLOW_TYPES.SINK,
        currencyType = "diamond",
        amount = 10,
        endingBalance = 90,
        transactionType = "Shop",
        itemSku = badSku,
        confirmed = true,
      })
      assert.is_false(badSkuRes.ok)
      assert.are.equal("invalid_item_sku", badSkuRes.reason)
    end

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
    assert.is_nil(validEcon.settlementBlocked)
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

  it("100% 阻断本地机器人与模拟交付写正式埋点，兼容非 table 引擎对象并证明异常绝不阻断真实业务结算", function()
    local fakeAnalytics = make_fake_analytics()
    local guard = telemetry_guard.new_analytics_guard({
      analytics = fakeAnalytics,
    })
    local realPlayer = { userId = "u_3001", accountKey = "u_3001" }

    -- 1. 多种本地机器人特征均 100% 拦截（含大小写逃逸、player.UserId/accountKey、非 player actorKind 白名单）
    local botCases = {
      { player = realPlayer, accountKey = "u_3001", actorKind = constants.ACTOR_KINDS.LOCAL_BOT },
      { player = realPlayer, accountKey = "u_3001", actorKind = "LOCAL_BOT" },
      { player = realPlayer, accountKey = "u_3001", actorKind = "npc" },
      { player = realPlayer, accountKey = local_bot.BOT_ACCOUNT_PREFIX .. "alpha", actorKind = constants.ACTOR_KINDS.PLAYER },
      { player = realPlayer, accountKey = "BOT_UPPER", actorKind = constants.ACTOR_KINDS.PLAYER },
      { player = realPlayer, accountKey = "u_3001", isLocalBot = true },
      { player = { UserId = "bot_engine_01" }, accountKey = "u_3001" },
      { player = { userId = "BOT_lower_02" }, accountKey = "u_3001" },
      { player = { accountKey = "bot_field_03" }, accountKey = "u_3001" },
      { player = { userId = "u_3001", actorKind = "bot" }, accountKey = "u_3001" },
      { player = { userId = "u_3001", isLocalBot = true }, accountKey = "u_3001" },
    }
    for _, botCase in ipairs(botCases) do
      local res = guard:log_custom_event({
        player = botCase.player,
        accountKey = botCase.accountKey,
        actorKind = botCase.actorKind,
        isLocalBot = botCase.isLocalBot,
        eventName = telemetry_guard.EVENTS.FIRST_SPAWN,
      })
      assert.is_false(res.ok)
      assert.is_true(res.blocked)
      assert.are.equal("local_bot_blocked", res.reason)
      assert.is_nil(res.settlementBlocked)
    end

    -- 缺失真实玩家对象时拦截
    local missingPlayerRes = guard:log_custom_event({
      player = nil,
      accountKey = "u_3001",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      eventName = telemetry_guard.EVENTS.ENTRY,
    })
    assert.is_false(missingPlayerRes.ok)
    assert.is_true(missingPlayerRes.blocked)
    assert.are.equal("missing_real_player", missingPlayerRes.reason)

    -- 2. 多种模拟交付特征均 100% 拦截（覆盖 entitlement_ledger 的 source 与 local_bot.PROVIDER_KIND）
    local simCases = {
      { isSimulated = true },
      { source = "simulated_callback" },
      { source = "simulated_reconcile" },
      { source = "SIMULATED_TEST" },
      { deliverySource = "simulated" },
      { deliverySource = "mock" },
      { deliverySource = "test" },
      { providerKind = local_bot.PROVIDER_KIND },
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
        source = simCase.source,
        deliverySource = simCase.deliverySource,
        providerKind = simCase.providerKind,
      })
      assert.is_false(res.ok)
      assert.is_true(res.blocked)
      assert.are.equal("simulated_delivery_blocked", res.reason)
      assert.is_nil(res.settlementBlocked)
    end
    assert.are.equal(0, #fakeAnalytics.calls)

    -- 3. 兼容真实 SE AnalyticsService（非 table：使用 userdata/proxy 模拟引擎 Unit 对象）
    local userdataCalls = {}
    local engineProxy = io.tmpfile()
    -- 使用独立 userdata 无法直接设元表，改为 newproxy 替代方案：通过覆盖 metatable 或带自定义 __index 的代理验证，
    -- 同时覆盖 Lua userdata（无方法 -> sink_unavailable）和 __index 抛错代理（-> sink_error）
    local userdataGuard = telemetry_guard.new_analytics_guard({ analytics = engineProxy })
    local userdataRes = userdataGuard:log_custom_event({
      player = realPlayer,
      accountKey = "u_3001",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      eventName = telemetry_guard.EVENTS.ENTRY,
    })
    engineProxy:close()
    assert.is_false(userdataRes.ok)
    assert.are.equal("sink_unavailable", userdataRes.reason)

    -- 验证自定义非 table 类型（模拟 SE 覆盖 type() 返回 "AnalyticsService"）可正常调用
    local rawType = _G.type
    local customTypeSink = {
      LogCustomEvent = function(_self, player, eventName, value, customData)
        userdataCalls[#userdataCalls + 1] = {
          player = player,
          eventName = eventName,
          value = value,
          customData = customData,
        }
      end,
    }
    _G.type = function(v)
      if v == customTypeSink then
        return "AnalyticsService"
      end
      return rawType(v)
    end
    local okEngineCall, engineCallRes = pcall(function()
      local engineGuard = telemetry_guard.new_analytics_guard({ analytics = customTypeSink })
      return engineGuard:log_custom_event({
        player = realPlayer,
        accountKey = "u_3001",
        actorKind = constants.ACTOR_KINDS.PLAYER,
        eventName = telemetry_guard.EVENTS.ENTRY,
        value = 1,
      })
    end)
    _G.type = rawType
    assert.is_true(okEngineCall)
    assert.is_true(engineCallRes.ok)
    assert.is_true(engineCallRes.sent)
    assert.are.equal(1, #userdataCalls)
    assert.are.equal(telemetry_guard.EVENTS.ENTRY, userdataCalls[1].eventName)

    -- 验证 __index 抛错的引擎代理对象不会击穿守卫
    local brokenIndexSink = setmetatable({}, {
      __index = function()
        error("engine object destroyed on __index")
      end,
    })
    local brokenIndexGuard = telemetry_guard.new_analytics_guard({ analytics = brokenIndexSink })
    local brokenIndexRes = brokenIndexGuard:log_custom_event({
      player = realPlayer,
      accountKey = "u_3001",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      eventName = telemetry_guard.EVENTS.REVIVE,
    })
    assert.is_false(brokenIndexRes.ok)
    assert.are.equal("sink_error", brokenIndexRes.reason)
    assert.is_truthy(brokenIndexRes.error:find("engine object destroyed", 1, true))

    -- 4. 真实模拟业务结算函数：无论底层缺失、__index 抛错还是方法抛错，业务结算都完整提交并返回更新后余额
    local wallet = { berry = 100 }
    local function settle_kill_reward(activeGuard, rewardBerry)
      wallet.berry = wallet.berry + rewardBerry
      local telemetryResult = activeGuard:log_economy_event({
        player = realPlayer,
        accountKey = "u_3001",
        actorKind = constants.ACTOR_KINDS.PLAYER,
        flowType = telemetry_guard.FLOW_TYPES.SOURCE,
        currencyType = "berry",
        amount = rewardBerry,
        endingBalance = wallet.berry,
        transactionType = "Gameplay",
        confirmed = true,
      })
      return true, wallet.berry, telemetryResult
    end

    local missingGuard = telemetry_guard.new_analytics_guard({ analytics = nil })
    local ok1, bal1, res1 = settle_kill_reward(missingGuard, 50)
    assert.is_true(ok1)
    assert.are.equal(150, bal1)
    assert.is_false(res1.ok)
    assert.are.equal("sink_unavailable", res1.reason)

    local crashingGuard = telemetry_guard.new_analytics_guard({
      analytics = make_fake_analytics({
        throwOnCustom = "analytics backend timeout",
        throwOnEconomy = "economy quota exceeded",
      }),
    })
    local ok2, bal2, res2 = settle_kill_reward(crashingGuard, 25)
    assert.is_true(ok2)
    assert.are.equal(175, bal2)
    assert.is_false(res2.ok)
    assert.are.equal("sink_error", res2.reason)
    assert.is_truthy(res2.error:find("economy quota exceeded", 1, true))

    local crashCustom = crashingGuard:log_custom_event({
      player = realPlayer,
      accountKey = "u_3001",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      eventName = telemetry_guard.EVENTS.REVIVE,
    })
    assert.is_false(crashCustom.ok)
    assert.are.equal("sink_error", crashCustom.reason)
    assert.is_truthy(crashCustom.error:find("analytics backend timeout", 1, true))

    assert.are.equal(2, crashingGuard:get_stats().sinkErrorCount)
    assert.are.equal(11, guard:get_stats().blockedLocalBotCount)
    assert.are.equal(8, guard:get_stats().blockedSimulatedCount)
  end)
end)

describe("server.rules.m4.shutdown_orchestrator (关服排空与 BindToClose 30 秒编排器)", function()
  it("收到 ServerRestartScheduled 后立即停收新操作，先排空在途结算，再按确定性顺序错峰释放账号", function()
    local orch = shutdown_orchestrator.new({
      staggerBatchSize = 2,
      staggerIntervalSeconds = 1.0,
    })

    assert.is_true(orch:accepting_new_operations())
    local allowedBefore, reasonBefore = orch:check_operation_allowed()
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
    local allowedAfter, reasonAfter = orch:check_operation_allowed()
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

  it("支持 ServerRestartScheduled 到 BindToClose 两阶段衔接，且未完成 SETTLEMENT 超时前持续阻断释放", function()
    assert.are.equal(
      profile_schema.DEFAULT_SHUTDOWN_WAIT_TIMEOUT_SECONDS,
      shutdown_orchestrator.BIND_TO_CLOSE_TIMEOUT_SECONDS
    )

    -- 场景 A：两阶段衔接（DRAINING 完成部分后转 CLOSING 完成剩余并保留元数据）
    local orch = shutdown_orchestrator.new({
      staggerBatchSize = 1,
      staggerIntervalSeconds = 1.0,
    })
    orch:register_inflight_settlement({ taskId = "s_1", accountKey = "u_01" })
    orch:register_account_release({ accountKey = "u_01" })
    orch:register_account_release({ accountKey = "u_02" })

    orch:on_server_restart_scheduled(500.0, 1, { ticket = "maint-99" }, 400.0)
    local drainStep = orch:step_drain(400.0, function()
      return { status = profile_schema.COMMIT_STATUS.COMMITTED }
    end)
    assert.is_false(drainStep.allFinished)

    local reportA = orch:run_bind_to_close({
      closeReason = 1,
      startSeconds = 405.0,
      stepSeconds = 1.0,
      executor = function()
        return { status = profile_schema.COMMIT_STATUS.COMMITTED }
      end,
    })
    assert.are.equal(shutdown_orchestrator.PHASES.CLOSED, reportA.phase)
    assert.are.equal(500.0, reportA.restartTime)
    assert.are.equal("maint-99", reportA.restartAttributes.ticket)
    assert.are.equal(3, reportA.totalTasks)
    assert.are.equal(3, reportA.succeeded)
    assert.are.equal(0, reportA.timedOut)
    assert.is_false(reportA.timedOutReached)

    -- 场景 B：在途结算始终挂起直至 30 秒超时，期间所有账号释放严格 0 次调用
    local blockedOrch = shutdown_orchestrator.new({
      staggerBatchSize = 5,
      staggerIntervalSeconds = 0.5,
    })
    blockedOrch:register_inflight_settlement({ taskId = "stuck_settle", accountKey = "u_01" })
    blockedOrch:register_account_release({ accountKey = "u_01" })
    blockedOrch:register_account_release({ accountKey = "u_02" })

    local releaseCalls = 0
    local reportB = blockedOrch:run_bind_to_close({
      closeReason = 2,
      startSeconds = 100.0,
      stepSeconds = 5.0,
      executor = function(task)
        if task.kind == shutdown_orchestrator.TASK_KINDS.SETTLEMENT then
          return { status = "in_flight" }
        end
        releaseCalls = releaseCalls + 1
        return { status = "succeeded" }
      end,
    })
    assert.are.equal(0, releaseCalls)
    assert.are.equal(3, reportB.totalTasks)
    assert.are.equal(3, reportB.timedOut)
    assert.is_true(reportB.timedOutReached)
  end)

  it("小数错峰间隔 0.3s 绝不因 IEEE-754 减法漂移跳批，且显式 status 优先于 reason 并覆盖 profile_schema 取消原因", function()
    local orch = shutdown_orchestrator.new({
      staggerBatchSize = 1,
      staggerIntervalSeconds = 0.3,
    })
    for _, acct in ipairs({ "u_01", "u_02", "u_03", "u_04", "u_05" }) do
      orch:register_account_release({ accountKey = acct })
    end

    local dispatchTimes = {}
    local report = orch:run_bind_to_close({
      closeReason = 3,
      startSeconds = 0.0,
      stepSeconds = 0.1,
      executor = function(task, nowSeconds)
        dispatchTimes[#dispatchTimes + 1] = { acct = task.accountKey, at = nowSeconds }
        if task.accountKey == "u_01" then
          -- 显式 status = unknown 不得被 reason = lease_lost 覆盖成 cancelled
          return {
            status = profile_schema.COMMIT_STATUS.UNKNOWN,
            reason = profile_schema.CANCEL_REASON.LEASE_LOST,
          }
        elseif task.accountKey == "u_02" then
          -- 显式 status = succeeded 优先于 reason
          return {
            status = "succeeded",
            reason = profile_schema.CANCEL_REASON.EPOCH_MISMATCH,
          }
        elseif task.accountKey == "u_03" then
          -- 未给显式 status 时参考 profile_schema.CANCEL_REASON
          return { ok = false, reason = profile_schema.CANCEL_REASON.LEASE_EXPIRED }
        elseif task.accountKey == "u_04" then
          return { ok = false, reason = profile_schema.CANCEL_REASON.LEASE_HELD_BY_OTHER }
        end
        return { status = profile_schema.COMMIT_STATUS.COMMITTED }
      end,
    })

    assert.are.equal(5, #dispatchTimes)
    local expectedTimes = { 0.0, 0.3, 0.6, 0.9, 1.2 }
    for index = 1, 5 do
      assert.is_true(
        math.abs(dispatchTimes[index].at - expectedTimes[index]) < 1e-9,
        string.format("batch %d expected %.3f got %.6f", index, expectedTimes[index], dispatchTimes[index].at)
      )
    end
    assert.are.equal(2, report.succeeded)      -- u_02, u_05
    assert.are.equal(2, report.cancelled)      -- u_03, u_04
    assert.are.equal(1, report.pendingReview)  -- u_01 (显式 status=unknown 优先)
    assert.are.equal(0, report.timedOut)
    assert.is_false(report.timedOutReached)
  end)

  it("CLOSED 态幂等不可篡改、恰好 30.0s 全完成不误判超时、onTick 抛错仍收敛至四态守恒报表", function()
    -- 1. 恰好在 30.0s 完成所有任务：timedOutReached 必须为 false，且二次 finalize/run_bind_to_close 幂等
    local orch = shutdown_orchestrator.new({
      staggerBatchSize = 1,
      staggerIntervalSeconds = 1.0,
    })
    orch:register_account_release({ accountKey = "u_01" })
    orch:begin_bind_to_close(2, 100.0)
    orch:step_drain(100.0, function()
      return { status = "in_flight" }
    end)
    orch:complete_task("release:u_01", { status = "committed" }, 130.0)

    local report1 = orch:finalize_bind_to_close(130.0)
    assert.are.equal(shutdown_orchestrator.PHASES.CLOSED, report1.phase)
    assert.are.equal(30.0, report1.elapsedSeconds)
    assert.are.equal(1, report1.succeeded)
    assert.are.equal(0, report1.timedOut)
    assert.is_false(report1.timedOutReached)

    -- 再次调用 finalize_bind_to_close 与 run_bind_to_close 必须幂等返回原快照，绝不篡改完成时间或超时标记
    local report2 = orch:finalize_bind_to_close(200.0)
    assert.are.equal(30.0, report2.elapsedSeconds)
    assert.is_false(report2.timedOutReached)
    local report3 = orch:run_bind_to_close({
      closeReason = 5,
      startSeconds = 250.0,
      stepSeconds = 1.0,
    })
    assert.are.equal(2, report3.closeReason)
    assert.are.equal(30.0, report3.elapsedSeconds)
    assert.is_false(report3.timedOutReached)

    -- 2. onTick 抛错经 pcall 隔离，仍能继续执行并收敛到 CLOSED 四态守恒报表
    local tickOrch = shutdown_orchestrator.new({
      staggerBatchSize = 2,
      staggerIntervalSeconds = 0.5,
    })
    tickOrch:register_account_release({ accountKey = "u_a" })
    tickOrch:register_account_release({ accountKey = "u_b" })

    local tickCount = 0
    local tickReport = tickOrch:run_bind_to_close({
      closeReason = 2,
      startSeconds = 10.0,
      stepSeconds = 0.5,
      onTick = function()
        tickCount = tickCount + 1
        error("simulated onTick crash #" .. tostring(tickCount))
      end,
      executor = function()
        return { status = "succeeded" }
      end,
    })
    assert.are.equal(shutdown_orchestrator.PHASES.CLOSED, tickReport.phase)
    assert.are.equal(2, tickReport.totalTasks)
    assert.are.equal(2, tickReport.succeeded)
    assert.are.equal(0, tickReport.timedOut)
    assert.is_true(tickReport.tickErrorCount >= 1)
    assert.are.equal(
      tickReport.totalTasks,
      tickReport.succeeded + tickReport.cancelled + tickReport.timedOut + tickReport.pendingReview
    )
  end)
end)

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

    local attackerIndex = ((seg - 1) % #activeBots) + 1
    local attacker = activeBots[attackerIndex]
    local target = activeBots[(attackerIndex % #activeBots) + 1]
    if seg == skipHitSegment then
      window:record_hit({ attackerBotId = attacker, targetKind = "chest" }, segTime + 0.1)
    else
      window:record_hit({
        attackerBotId = attacker,
        targetBotId = target,
        targetKind = "ship",
      }, segTime + 0.1)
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
    assert.is_true(math.abs(left.interruption.elapsedBeforeInterruptSeconds - 599.8) < 1e-9)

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

  it("运行期回港（十杀过门入港或阵亡复活回港）绝不中断 600 秒窗口", function()
    local botIds = make_bot_ids(4)
    local window = soak_window.new({ requiredBotCount = 4 })
    window:set_bots_ready(botIds, 0.0)

    -- 运行期 bot_002 阵亡复活回港，随后再出港，窗口必须连续不中断
    local backToHarbor = window:set_bot_harbor_state("bot_002", false, 15.0)
    assert.is_true(backToHarbor.ok)
    assert.is_false(backToHarbor.interrupted)
    assert.is_nil(backToHarbor.interruption)
    assert.are.equal(0, backToHarbor.interruptionCount)
    assert.are.equal(soak_window.STATES.RUNNING, backToHarbor.state)
    assert.are.equal(0.0, backToHarbor.windowStartSeconds)

    local sailOutAgain = window:set_bot_harbor_state("bot_002", true, 18.0)
    assert.is_true(sailOutAgain.ok)
    assert.is_false(sailOutAgain.interrupted)
    assert.are.equal(soak_window.STATES.RUNNING, sailOutAgain.state)
    assert.are.equal(0.0, sailOutAgain.windowStartSeconds)

    -- 完整跑满 600 秒结算通过（注意时间已推进到 18.0，这里验证从新窗口 0.0 完整驱动）
    local fullWindow = soak_window.new({ requiredBotCount = 4 })
    fullWindow:set_bots_ready(botIds, 0.0)
    for seg = 1, soak_window.SEGMENT_COUNT do
      local segTime = (seg - 1) * soak_window.SEGMENT_DURATION_SECONDS + 0.5
      if seg == 20 then
        local harborRes = fullWindow:set_bot_harbor_state("bot_003", false, segTime - 0.2)
        assert.is_false(harborRes.interrupted)
      elseif seg == 21 then
        fullWindow:set_bot_harbor_state("bot_003", true, segTime - 0.2)
      end
      local actor = botIds[((seg - 1) % #botIds) + 1]
      local target = botIds[(seg % #botIds) + 1]
      assert.is_true(fullWindow:record_fire({ botId = actor, accepted = true }, segTime).recorded)
      assert.is_true(fullWindow:record_hit({
        attackerBotId = actor,
        targetBotId = target,
        targetKind = "ship",
      }, segTime + 0.1).recorded)
    end
    local report = fullWindow:evaluate(600.0)
    assert.are.equal(soak_window.STATES.COMPLETED_PASS, report.state)
    assert.are.equal(0, report.interruptionCount)
  end)

  it("支持 100 主席位 + 10 候补超员：候补离场不中断，活跃席位离场中断并可由候补出港补位重算", function()
    local allBots = make_bot_ids(110)
    local window = soak_window.new({ requiredBotCount = 100 })

    -- 全部 110 名在线，前 100 名出港，后 10 名候补在港待命
    for index = 1, 110 do
      assert.is_true(window:register_bot(allBots[index], 10.0).ok)
    end
    for index = 1, 99 do
      assert.are.equal(soak_window.STATES.WAITING_ASSEMBLY, window:set_bot_harbor_state(allBots[index], true, 10.0).state)
    end
    local started = window:set_bot_harbor_state(allBots[100], true, 20.0)
    assert.are.equal(soak_window.STATES.RUNNING, started.state)
    assert.are.equal(20.0, started.windowStartSeconds)

    -- 候补 bot_105 出港后发起开火/命中应被拒收，且其离场绝不中断窗口
    window:set_bot_harbor_state("bot_105", true, 25.0)
    local backupFire = window:record_fire({ botId = "bot_105", accepted = true }, 26.0)
    assert.is_false(backupFire.recorded)
    assert.are.equal("bot_not_in_window", backupFire.reason)
    local backupHit = window:record_hit({
      attackerBotId = "bot_105",
      targetBotId = "bot_001",
      targetKind = "ship",
    }, 26.5)
    assert.is_false(backupHit.recorded)
    assert.are.equal("bot_not_in_window", backupHit.reason)

    local backupLeave = window:remove_bot("bot_105", 30.0, "backup_left")
    assert.is_true(backupLeave.ok)
    assert.is_false(backupLeave.interrupted)
    assert.are.equal(soak_window.STATES.RUNNING, backupLeave.state)

    -- 活跃席位 bot_050 离场触发中断
    local activeLeave = window:remove_bot("bot_050", 40.0, "active_left")
    assert.is_true(activeLeave.ok)
    assert.is_true(activeLeave.interrupted)
    assert.are.equal(soak_window.STATES.WAITING_ASSEMBLY, activeLeave.state)
    assert.are.equal(20.0, activeLeave.interruption.elapsedBeforeInterruptSeconds)

    -- 候补 bot_101 出港凑满 100 名已出港机器人，立即从 t=45.0 重算新 600 秒窗口
    local resumed = window:set_bot_harbor_state("bot_101", true, 45.0)
    assert.are.equal(soak_window.STATES.RUNNING, resumed.state)
    assert.are.equal(45.0, resumed.windowStartSeconds)
    assert.are.equal(645.0, resumed.windowEndSeconds)

    -- 验证新阵容含 bot_101 且不含 bot_050
    local snap = window:evaluate(46.0)
    assert.are.equal(100, #snap.activeRosterIds)
    local has101 = false
    local has050 = false
    for _, id in ipairs(snap.activeRosterIds) do
      if id == "bot_101" then has101 = true end
      if id == "bot_050" then has050 = true end
    end
    assert.is_true(has101)
    assert.is_false(has050)
  end)

  it("record_hit 严拒缺目标/自伤/非活跃目标及 shipToShip 矛盾参数，record_fire 支持 operated=false 拒收", function()
    local window = soak_window.new({ requiredBotCount = 2 })
    window:set_bots_ready({ "bot_001", "bot_002" }, 0.0)
    window:register_bot("bot_003", 1.0)
    window:set_bot_harbor_state("bot_003", true, 1.0)

    -- operated = false 拒计操船开火
    local notOperated = window:record_fire({ botId = "bot_001", accepted = true, operated = false }, 2.0)
    assert.is_true(notOperated.ok)
    assert.is_false(notOperated.recorded)
    assert.are.equal("bot_not_operated", notOperated.reason)

    -- 缺 targetBotId 拒计
    local missingTarget = window:record_hit({ attackerBotId = "bot_001", targetKind = "ship" }, 3.0)
    assert.is_false(missingTarget.recorded)
    assert.are.equal("invalid_target_bot", missingTarget.reason)

    -- 自伤拒计
    local selfHit = window:record_hit({
      attackerBotId = "bot_001",
      targetBotId = "bot_001",
      targetKind = "ship",
    }, 3.1)
    assert.is_false(selfHit.recorded)
    assert.are.equal("self_hit_ignored", selfHit.reason)

    -- 目标不在活跃阵容（候补 bot_003）拒计
    local nonActiveTarget = window:record_hit({
      attackerBotId = "bot_001",
      targetBotId = "bot_003",
      targetKind = "ship",
    }, 3.2)
    assert.is_false(nonActiveTarget.recorded)
    assert.are.equal("target_not_in_window", nonActiveTarget.reason)

    -- 矛盾参数 targetKind="chest" + shipToShip=true 只认 targetKind，绝不误算舰对舰命中
    local conflictHit = window:record_hit({
      attackerBotId = "bot_001",
      targetBotId = "bot_002",
      targetKind = "chest",
      shipToShip = true,
    }, 3.3)
    assert.is_false(conflictHit.recorded)
    assert.are.equal("non_ship_target", conflictHit.reason)

    local snap = window:evaluate(5.0)
    assert.are.equal(0, snap.segments[1].acceptedFires)
    assert.are.equal(0, snap.segments[1].shipToShipHits)
  end)

  it("失败调用绝不污染时钟与业务状态，且到期边界未先 evaluate 就调用 register_bot/set_bots_ready/remove_bot 会先结算", function()
    -- 1. 失败调用不推进 _lastTimestampSeconds 也不半写入 _bots
    local w1 = soak_window.new({ requiredBotCount = 2 })
    local badReady = w1:set_bots_ready({ "bot_001", "" }, 50.0)
    assert.is_false(badReady.ok)
    assert.are.equal("invalid_bot_id", badReady.reason)

    -- 时钟未污染到 50.0，且 bot_001 未被半写入
    local unknownCheck = w1:set_bot_harbor_state("bot_001", true, 10.0)
    assert.is_false(unknownCheck.ok)
    assert.are.equal("unknown_bot", unknownCheck.reason)

    -- unknown_bot 失败后同样绝不推进时钟（传入 500.0 失败，随后 20.0 仍成功）
    local unknownFuture = w1:set_bot_harbor_state("ghost_bot", true, 500.0)
    assert.is_false(unknownFuture.ok)
    assert.are.equal("unknown_bot", unknownFuture.reason)
    assert.is_true(w1:register_bot("bot_001", 20.0).ok)

    -- 2. 到期边界未先 evaluate，直接 register_bot / set_bots_ready / remove_bot 均先触发结算通过
    local bots = make_bot_ids(4)
    local wReg = soak_window.new({ requiredBotCount = 4 })
    wReg:set_bots_ready(bots, 0.0)
    drive_full_window_activity(wReg, bots, 0.0)
    local regAtEnd = wReg:register_bot("bot_005", 600.0)
    assert.is_true(regAtEnd.ok)
    assert.are.equal(soak_window.STATES.COMPLETED_PASS, regAtEnd.state)

    local wReady = soak_window.new({ requiredBotCount = 4 })
    wReady:set_bots_ready(bots, 0.0)
    drive_full_window_activity(wReady, bots, 0.0)
    local readyAtEnd = wReady:set_bots_ready({ "bot_005" }, 600.0)
    assert.is_true(readyAtEnd.ok)
    assert.are.equal(soak_window.STATES.COMPLETED_PASS, readyAtEnd.state)

    local wRemove = soak_window.new({ requiredBotCount = 4 })
    wRemove:set_bots_ready(bots, 0.0)
    drive_full_window_activity(wRemove, bots, 0.0)
    local removeAtEnd = wRemove:remove_bot("bot_001", 600.0, "leave_at_boundary")
    assert.is_true(removeAtEnd.ok)
    assert.is_false(removeAtEnd.interrupted)
    assert.are.equal(soak_window.STATES.COMPLETED_PASS, removeAtEnd.state)
  end)
end)
