local ordered_signal = require("tests.support.ordered_signal")

local function deep_copy(value)
  if type(value) ~= "table" then
    return value
  end
  local copy = {}
  for key, item in pairs(value) do
    copy[deep_copy(key)] = deep_copy(item)
  end
  return copy
end

local function make_host_env(gameObject, extra)
  local env = setmetatable({
    game = gameObject,
    print = function() end,
    Vector3 = { New = function(x, y, z) return { x = x or 0, y = y or 0, z = z or 0 } end },
    CFrame = { New = function() return {} end },
  }, { __index = _G })
  for key, value in pairs(extra or {}) do
    env[key] = value
  end
  env.require = function(name)
    if env.__stubs and env.__stubs[name] ~= nil then
      return env.__stubs[name]
    end
    return require(name)
  end
  return env
end

local function load_host_module(path, env)
  return assert(loadfile(path, "t", env))()
end

local function make_fake_config_service(initialPublished, options)
  local cfg = options or {}
  local isStudio = cfg.isStudio ~= false
  local published = deep_copy(initialPublished)
  local testingOverrides = {}
  local calls = { getConfig = 0, refresh = 0, setTesting = 0, clearTesting = 0 }
  local faults = { failGet = nil, failRefresh = false, keepOutdated = false }
  local snapshots = {}

  local function create_snapshot()
    local snapshot = {
      Outdated = false,
      UpdateAvailable = ordered_signal(),
      _data = deep_copy(published),
      _signals = {},
    }
    function snapshot:GetValue(key)
      if testingOverrides[key] ~= nil then
        return deep_copy(testingOverrides[key])
      end
      return deep_copy(self._data[key])
    end
    function snapshot:GetValueChangedSignal(key)
      self._signals[key] = self._signals[key] or ordered_signal()
      return self._signals[key]
    end
    function snapshot:Refresh()
      calls.refresh = calls.refresh + 1
      if faults.failRefresh then
        faults.failRefresh = false
        error("refresh_failed")
      end
      if faults.keepOutdated then
        faults.keepOutdated = false
        return nil
      end
      local fresh = deep_copy(published)
      for key in pairs(self._data) do
        self._data[key] = nil
      end
      for key, value in pairs(fresh) do
        self._data[key] = value
      end
      self.Outdated = false
      return nil
    end
    snapshots[#snapshots + 1] = snapshot
    return snapshot
  end

  local service = { _calls = calls, _faults = faults, _testingOverrides = testingOverrides }
  function service:GetConfigAsync()
    calls.getConfig = calls.getConfig + 1
    if faults.failGet then
      local message = faults.failGet
      faults.failGet = nil
      error(message)
    end
    return create_snapshot()
  end
  function service:SetTestingValue(key, value)
    calls.setTesting = calls.setTesting + 1
    if not isStudio then
      return
    end
    local oldValue = testingOverrides[key]
    testingOverrides[key] = deep_copy(value)
    for _, snapshot in ipairs(snapshots) do
      local signal = snapshot._signals[key]
      if signal then
        signal:Fire(value, oldValue or snapshot._data[key])
      end
    end
  end
  function service:ClearTestingValue(key)
    calls.clearTesting = calls.clearTesting + 1
    if not isStudio then
      return
    end
    local oldValue = testingOverrides[key]
    testingOverrides[key] = nil
    for _, snapshot in ipairs(snapshots) do
      local signal = snapshot._signals[key]
      if signal then
        signal:Fire(snapshot._data[key], oldValue)
      end
    end
  end
  function service:publish_backend_update(nextPublished)
    published = deep_copy(nextPublished)
    for _, snapshot in ipairs(snapshots) do
      snapshot.Outdated = true
      snapshot.UpdateAvailable:emit()
    end
  end
  function service:fail_next_refresh()
    faults.failRefresh = true
  end
  function service:keep_outdated_once()
    faults.keepOutdated = true
  end
  function service:publish_value(key, value)
    published[key] = deep_copy(value)
  end
  function service:published_value(key)
    return deep_copy(published[key])
  end
  return service
end

local function make_combat_config()
  return {
    configVersion = 1,
    cannonReloadSeconds = 2.0,
    bountyMultiplier = 1.0,
    reviveBaseSeconds = 10,
    enableNewHarborBanner = false,
  }
end

describe("server.host.config_bridge (M4-B1 ConfigService 薄桥接)", function()
  it("缺省经引擎获取 ConfigService，加载冻结快照并在后端更新后自动刷新，刷新失败保留上次可用值", function()
    local service = make_fake_config_service(make_combat_config(), { isStudio = true })
    local services = {
      ConfigService = service,
      RunService = { IsStudio = function() return true end },
    }
    local gameObject = { GetService = function(_, name) return services[name] end }
    local env = make_host_env(gameObject)
    local config_bridge = load_host_module("server/host/config_bridge.lua", env)

    local bridge = config_bridge.new({})
    assert.are.equal(service, bridge.configService)
    local loaded = bridge:load(10)
    assert.is_true(loaded.ok, tostring(loaded.reason))
    assert.are.equal(1, service._calls.getConfig)
    assert.are.equal(1.0, bridge:get_value("bountyMultiplier"))
    assert.are.equal(2.0, bridge:get_value("cannonReloadSeconds"))
    assert.are.equal(config_bridge.SNAPSHOT_SOURCE.INITIAL, bridge:get_active_snapshot().source)

    local updated = make_combat_config()
    updated.configVersion = 2
    updated.bountyMultiplier = 1.5
    service:publish_backend_update(updated)
    assert.are.equal(1.5, bridge:get_value("bountyMultiplier"))
    assert.are.equal(config_bridge.SNAPSHOT_SOURCE.REFRESH, bridge:get_active_snapshot().source)
    assert.are.equal(2, bridge:get_active_snapshot().configVersion)

    local failing = make_combat_config()
    failing.configVersion = 3
    failing.bountyMultiplier = 2.5
    service:keep_outdated_once()
    service:publish_backend_update(failing)
    assert.are.equal(1.5, bridge:get_value("bountyMultiplier"))
    local stats = bridge:get_stats()
    assert.is_true(stats.usingLastKnownGood)
    assert.are.equal(1, stats.refreshFailureCount)
    assert.are.equal("outdated_remained_true_after_refresh", stats.lastError)

    service:publish_value("bountyMultiplier", 1.8)
    local refreshed = bridge:refresh(20)
    assert.is_true(refreshed.ok, tostring(refreshed.reason))
    assert.are.equal(1.8, bridge:get_value("bountyMultiplier"))
    assert.are.equal(false, bridge:get_stats().usingLastKnownGood)

    bridge:dispose()
    local refreshCalls = service._calls.refresh
    service:publish_backend_update(make_combat_config())
    assert.are.equal(refreshCalls, service._calls.refresh)
    assert.are.equal(1.8, bridge:get_value("bountyMultiplier"))
  end)

  it("Studio 下覆盖/清除测试值同步到 ConfigService 并避免被刷新覆盖，非 Studio 严格 noop", function()
    local published = make_combat_config()
    local studioService = make_fake_config_service(published, { isStudio = true })
    local studioGame = {
      GetService = function(_, name)
        if name == "ConfigService" then return studioService end
        if name == "RunService" then return { IsStudio = function() return true end } end
      end,
    }
    local config_bridge = load_host_module("server/host/config_bridge.lua", make_host_env(studioGame))
    local studioBridge = config_bridge.new({ isStudio = true })
    assert.is_true(studioBridge:load(10).ok)

    local applied = studioBridge:set_testing_value("cannonReloadSeconds", 0.9, 20)
    assert.is_true(applied.ok)
    assert.is_true(applied.applied)
    assert.are.equal(1, studioService._calls.setTesting)
    assert.are.equal(0.9, studioBridge:get_value("cannonReloadSeconds"))
    assert.are.same({ "cannonReloadSeconds" }, studioBridge:get_stats().testingOverrideKeys)
    assert.are.equal(config_bridge.SNAPSHOT_SOURCE.TESTING_OVERRIDE, studioBridge:get_active_snapshot().source)

    studioService:publish_value("cannonReloadSeconds", 2.4)
    local refreshed = studioBridge:refresh(30)
    assert.is_true(refreshed.ok, tostring(refreshed.reason))
    assert.are.equal(0.9, studioBridge:get_value("cannonReloadSeconds"))
    assert.are.equal(2.4, studioService:published_value("cannonReloadSeconds"))

    local invalid = studioBridge:set_testing_value("cannonReloadSeconds", 99, 35)
    assert.is_false(invalid.ok)
    assert.are.equal("validation_failed", invalid.reason)
    assert.are.equal(1, studioService._calls.setTesting)
    assert.are.equal(0.9, studioBridge:get_value("cannonReloadSeconds"))

    local cleared = studioBridge:clear_testing_value("cannonReloadSeconds", 40)
    assert.is_true(cleared.ok)
    assert.are.equal(1, studioService._calls.clearTesting)
    assert.are.equal(2.4, studioBridge:get_value("cannonReloadSeconds"))
    assert.are.same({}, studioBridge:get_stats().testingOverrideKeys)

    local serverService = make_fake_config_service(published, { isStudio = false })
    local serverGame = {
      GetService = function(_, name)
        if name == "ConfigService" then return serverService end
        if name == "RunService" then return { IsStudio = function() return false end } end
      end,
    }
    local serverEnv = make_host_env(serverGame)
    local serverBridge = load_host_module("server/host/config_bridge.lua", serverEnv).new({})
    assert.is_true(serverBridge:load(10).ok)
    local blocked = serverBridge:set_testing_value("cannonReloadSeconds", 0.9, 20)
    assert.is_false(blocked.ok)
    assert.are.equal("not_in_studio", blocked.reason)
    assert.are.equal(0, serverService._calls.setTesting)
    assert.are.equal(2.0, serverBridge:get_value("cannonReloadSeconds"))
    local blockedClear = serverBridge:clear_testing_value("cannonReloadSeconds", 20)
    assert.is_false(blockedClear.ok)
    assert.are.equal("not_in_studio", blockedClear.reason)
    assert.are.equal(0, serverService._calls.clearTesting)
  end)

  it("ConfigService 缺失时降级默认快照且不阻断主流程", function()
    local gameObject = { GetService = function() return nil end }
    local config_bridge = load_host_module("server/host/config_bridge.lua", make_host_env(gameObject))
    local bridge = config_bridge.new({})
    assert.is_nil(bridge.configService)
    local loaded = bridge:load(10)
    assert.is_false(loaded.ok)
    assert.are.equal(1.0, bridge:get_value("bountyMultiplier"))
    assert.are.equal(2.0, bridge:get_value("cannonReloadSeconds"))
  end)
end)

local telemetry_guard = require("server.rules.telemetry_guard")

local function make_fake_log_service()
  local service = { MessageOut = ordered_signal(), emitted = {} }
  local function emit(level, message, context)
    service.emitted[#service.emitted + 1] = { message = message, level = level, context = context }
    service.MessageOut:emit(message, level)
  end
  function service:Error(message, context) emit(telemetry_guard.MESSAGE_TYPES.ERROR, message, context) end
  function service:Warn(message, context) emit(telemetry_guard.MESSAGE_TYPES.WARNING, message, context) end
  function service:Info(message, context) emit(telemetry_guard.MESSAGE_TYPES.INFO, message, context) end
  function service:Output(message, context) emit(telemetry_guard.MESSAGE_TYPES.OUTPUT, message, context) end
  return service
end

local function make_fake_analytics()
  local sink = { custom = {}, economy = {}, fail = false }
  function sink:LogCustomEvent(player, eventName, value, customData)
    if self.fail then error("analytics_down") end
    self.custom[#self.custom + 1] = {
      player = player, eventName = eventName, value = value, customData = deep_copy(customData),
    }
  end
  function sink:LogEconomyEvent(player, flowType, currencyType, amount, endingBalance, transactionType, itemSku, customData)
    if self.fail then error("analytics_down") end
    self.economy[#self.economy + 1] = {
      player = player, flowType = flowType, currencyType = currencyType, amount = amount,
      endingBalance = endingBalance, transactionType = transactionType, itemSku = itemSku,
      customData = deep_copy(customData),
    }
  end
  return sink
end

local function make_telemetry_env(logService, analyticsService)
  local services = { LogService = logService, AnalyticsService = analyticsService }
  local gameObject = { GetService = function(_, name) return services[name] end }
  local env = make_host_env(gameObject)
  return env, load_host_module("server/host/telemetry_bridge.lua", env)
end

describe("server.host.telemetry_bridge (M4-B1 日志聚合与正式埋点薄桥接)", function()
  it("LogService MessageOut 接入去重聚合，flush 清空明细且 dispose 后不再接收日志", function()
    local logService = make_fake_log_service()
    local _, telemetry_bridge = make_telemetry_env(logService, make_fake_analytics())
    local bridge = telemetry_bridge.new({ buildTag = "m1-c3-r2", runId = "srv-1", scene = "harbor" })
    assert.are.equal(1, logService.MessageOut:listener_count())

    logService:Error("tick timeout")
    logService:Error("tick timeout")
    logService:Warn("tick timeout")
    logService:Info("ignored info")

    local snapshot = bridge:get_log_snapshot()
    assert.are.equal("m1-c3-r2", snapshot.buildTag)
    assert.are.equal("srv-1", snapshot.runId)
    assert.are.equal("harbor", snapshot.scene)
    assert.are.equal(3, snapshot.totalCaptured)
    assert.are.equal(2, snapshot.uniqueSignatures)
    assert.are.equal(1, snapshot.ignoredCount)
    local byLevel = {}
    for _, entry in ipairs(snapshot.entries) do
      byLevel[entry.level] = entry
    end
    assert.are.equal(2, byLevel.error.count)
    assert.are.equal("tick timeout", byLevel.error.sampleMessage)
    assert.are.equal(1, byLevel.warning.count)

    local flushed = bridge:flush_logs()
    assert.are.equal(3, flushed.totalCaptured)
    assert.are.equal(2, flushed.uniqueSignatures)
    local afterFlush = bridge:get_log_snapshot()
    assert.are.equal(3, afterFlush.totalCaptured)
    assert.are.equal(0, afterFlush.uniqueSignatures)
    assert.are.same({}, afterFlush.entries)

    bridge:dispose()
    assert.are.equal(0, logService.MessageOut:listener_count())
    logService:Error("after dispose")
    assert.are.equal(3, bridge:get_log_snapshot().totalCaptured)
    assert.are.equal(3, bridge:get_log_stats().totalCaptured)
  end)

  it("聚合回调内再次输出日志被重入锁阻断，回调抛错隔离且锁复位不影响后续日志", function()
    local logService = make_fake_log_service()
    local _, telemetry_bridge = make_telemetry_env(logService, make_fake_analytics())
    local aggregated = {}
    local bridge = telemetry_bridge.new({
      runId = "srv-reentry",
      onAggregate = function(entry)
        aggregated[#aggregated + 1] = entry
        logService:Error("nested from aggregate")
      end,
    })

    logService:Error("outer problem")
    local stats = bridge:get_log_stats()
    assert.are.equal(1, stats.totalCaptured)
    assert.are.equal(1, stats.blockedReentryCount)
    assert.are.equal(1, #aggregated)
    assert.are.equal("outer problem", aggregated[1].sampleMessage)

    logService:Error("second outer")
    assert.are.equal(2, bridge:get_log_stats().totalCaptured)
    assert.are.equal(2, #aggregated)
    assert.are.equal(2, bridge:get_log_stats().blockedReentryCount)
    bridge:dispose()

    local failingLogService = make_fake_log_service()
    local _, failingModule = make_telemetry_env(failingLogService, make_fake_analytics())
    local failingBridge = failingModule.new({
      onAggregate = function()
        failingLogService:Error("nested before error")
        error("aggregate sink broke")
      end,
    })
    failingLogService:Error("first failure")
    local failingStats = failingBridge:get_log_stats()
    assert.are.equal(1, failingStats.totalCaptured)
    assert.are.equal(1, failingStats.blockedReentryCount)
    assert.are.equal(1, failingStats.callbackErrorCount)
    failingLogService:Error("after failure")
    assert.are.equal(2, failingBridge:get_log_stats().totalCaptured)
    failingBridge:dispose()
  end)

  it("AnalyticsService 仅正式放行真实玩家，机器人、模拟交付与未确认经济事件 100% 阻断且 sink 异常不抛出", function()
    local logService = make_fake_log_service()
    local analytics = make_fake_analytics()
    local _, telemetry_bridge = make_telemetry_env(logService, analytics)
    local bridge = telemetry_bridge.new({ runId = "srv-analytics" })
    local realPlayer = { UserId = "1001", Name = "alpha" }
    local botPlayer = { UserId = "bot_1", accountKey = "bot_1" }

    local custom = bridge:log_custom_event({
      player = realPlayer,
      eventName = "player_entry",
      value = 2,
      customData = { CustomField01 = "ok,drop", BadKey = "x" },
    })
    assert.is_true(custom.ok)
    assert.is_true(custom.sent)
    assert.is_false(custom.blocked)
    assert.are.equal(1, #analytics.custom)
    assert.are.equal("player_entry", analytics.custom[1].eventName)
    assert.are.equal(2, analytics.custom[1].value)
    assert.are.equal("okdrop", analytics.custom[1].customData.CustomField01)
    assert.is_nil(analytics.custom[1].customData.BadKey)

    local botCustom = bridge:log_custom_event({ player = botPlayer, eventName = "player_entry" })
    assert.is_false(botCustom.ok)
    assert.is_true(botCustom.blocked)
    assert.are.equal("local_bot_blocked", botCustom.reason)
    local botByActor = bridge:log_custom_event({
      player = { UserId = "2002", actorKind = "local_bot" }, eventName = "player_entry",
    })
    assert.are.equal("local_bot_blocked", botByActor.reason)
    local botByFlag = bridge:log_custom_event({
      player = realPlayer, eventName = "player_entry", isLocalBot = true,
    })
    assert.are.equal("local_bot_blocked", botByFlag.reason)
    assert.are.equal(1, #analytics.custom)

    for _, delivery in ipairs({
      { isSimulated = true },
      { providerKind = "local_bot_mock" },
      { source = "mock_delivery" },
      { deliverySource = "simulated_queue" },
    }) do
      local params = { player = realPlayer, eventName = "player_entry" }
      for key, value in pairs(delivery) do
        params[key] = value
      end
      local blocked = bridge:log_custom_event(params)
      assert.is_false(blocked.ok)
      assert.is_true(blocked.blocked)
      assert.are.equal("simulated_delivery_blocked", blocked.reason)
    end
    assert.are.equal(1, #analytics.custom)

    local baseEconomy = {
      player = realPlayer, flowType = "Sink", currencyType = "diamond", amount = 100.9,
      endingBalance = 50.2, transactionType = "Shop",
    }
    local unconfirmed = bridge:log_economy_event(baseEconomy)
    assert.is_false(unconfirmed.ok)
    assert.is_true(unconfirmed.blocked)
    assert.are.equal("unconfirmed_economy_event", unconfirmed.reason)
    assert.are.equal(0, #analytics.economy)

    local confirmed = {
      player = realPlayer, confirmed = true, flowType = "Sink", currencyType = "diamond",
      amount = 100.9, endingBalance = 50.2, transactionType = "Shop",
      customData = { CustomField02 = true },
    }
    local economy = bridge:log_economy_event(confirmed)
    assert.is_true(economy.ok)
    assert.is_true(economy.sent)
    assert.are.equal(1, #analytics.economy)
    assert.are.equal(100, analytics.economy[1].amount)
    assert.are.equal(50, analytics.economy[1].endingBalance)
    assert.are.equal("Sink", analytics.economy[1].flowType)

    local botEconomyParams = deep_copy(confirmed)
    botEconomyParams.player = botPlayer
    local botEconomy = bridge:log_economy_event(botEconomyParams)
    assert.is_false(botEconomy.ok)
    assert.are.equal("local_bot_blocked", botEconomy.reason)
    local simulatedEconomyParams = deep_copy(confirmed)
    simulatedEconomyParams.isSimulated = true
    local simulatedEconomy = bridge:log_economy_event(simulatedEconomyParams)
    assert.is_false(simulatedEconomy.ok)
    assert.are.equal("simulated_delivery_blocked", simulatedEconomy.reason)
    assert.are.equal(1, #analytics.economy)

    analytics.fail = true
    local failed = bridge:log_custom_event({ player = realPlayer, eventName = "player_combat" })
    assert.is_false(failed.ok)
    assert.is_false(failed.blocked)
    assert.are.equal("sink_error", failed.reason)
    analytics.fail = false

    local stats = bridge:get_analytics_stats()
    assert.are.equal(1, stats.sentCustomCount)
    assert.are.equal(1, stats.sentEconomyCount)
    assert.are.equal(4, stats.blockedLocalBotCount)
    assert.are.equal(5, stats.blockedSimulatedCount)
    assert.are.equal(1, stats.blockedUnconfirmedCount)
    assert.are.equal(1, stats.sinkErrorCount)

    local _, missingSinkModule = make_telemetry_env(logService, nil)
    local missingBridge = missingSinkModule.new({})
    local unavailable = missingBridge:log_custom_event({ player = realPlayer, eventName = "player_entry" })
    assert.is_false(unavailable.ok)
    assert.is_false(unavailable.blocked)
    assert.are.equal("sink_unavailable", unavailable.reason)
    bridge:dispose()
    missingBridge:dispose()
  end)

  it("引擎缺失 LogService/AnalyticsService 时桥接仍可构造且不抛出", function()
    local gameObject = { GetService = function() return nil end }
    local telemetry_bridge = load_host_module("server/host/telemetry_bridge.lua", make_host_env(gameObject))
    local bridge = telemetry_bridge.new({})
    assert.is_nil(bridge.logService)
    assert.is_nil(bridge.analyticsService)
    assert.are.equal(0, bridge:get_log_stats().totalCaptured)
    local realPlayer = { UserId = "1001" }
    local result = bridge:log_custom_event({ player = realPlayer, eventName = "player_entry" })
    assert.are.equal("sink_unavailable", result.reason)
    bridge:dispose()
  end)
end)

local function make_shutdown_game()
  local state = {
    clock = 0,
    totalWait = 0,
    bindToCloseCallbacks = {},
    bindToCloseRegistrations = 0,
    restartSignal = ordered_signal(),
  }
  local gameObject = { PlaceId = "place-m4-test", ServerRestartScheduled = state.restartSignal }
  local world = { GetServerTime = function() return state.clock end }
  local taskService = {
    Wait = function(_, seconds)
      state.clock = state.clock + seconds
      state.totalWait = state.totalWait + seconds
    end,
    Spawn = function(_, fn) fn() end,
  }
  local runService = { IsStudio = function() return false end }
  function gameObject:GetService(name)
    if name == "World" then return world end
    if name == "Task" then return taskService end
    if name == "RunService" then return runService end
    return nil
  end
  function gameObject:GenerateGUID() return "m4-guid-" .. tostring(state.clock) end
  function gameObject:BindToClose(callback)
    state.bindToCloseRegistrations = state.bindToCloseRegistrations + 1
    state.bindToCloseCallbacks[#state.bindToCloseCallbacks + 1] = callback
  end
  function state:fireBindToClose(reason)
    for _, callback in ipairs(self.bindToCloseCallbacks) do
      callback(reason)
    end
  end
  return gameObject, state
end

local function make_fake_shutdown_runtime()
  local runtimeInstance = { hooks = {}, registry = { sessionsByAccount = {} } }
  function runtimeInstance:begin_shutdown()
    if self.shuttingDown then
      return
    end
    self.shuttingDown = true
    self.beginShutdownCalls = (self.beginShutdownCalls or 0) + 1
    if type(self.hooks.onShutdown) == "function" then
      self.hooks.onShutdown(self)
    end
  end
  function runtimeInstance:prepare_leave() return nil end
  return runtimeInstance
end

local function make_in_memory_storage()
  local buckets = {}
  return {
    get = function(key) return buckets[key] end,
    update = function(key, transform)
      local nextValue = transform(buckets[key], nil)
      if nextValue == nil then
        return nil
      end
      buckets[key] = deep_copy(nextValue)
      return nextValue
    end,
  }
end

local function make_minimal_host_utils()
  return {
    safe_call = function(fn, ...)
      if type(fn) == "function" then
        return fn(...)
      end
      return nil
    end,
    server_now = function(world) return world:GetServerTime() end,
    disconnect_list = function() end,
    shallow_copy_hooks = function(hooks)
      local copy = {}
      for key, value in pairs(hooks or {}) do
        copy[key] = value
      end
      return copy
    end,
  }
end

describe("server.host.shutdown_bridge (M4-B1 重启排空与 BindToClose 30 秒编排)", function()
  it("独立模式只绑定一次 BindToClose，在途任务排空受 30 秒硬上限钳制且重复触发幂等", function()
    local gameObject, state = make_shutdown_game()
    local shutdown_bridge = load_host_module("server/host/shutdown_bridge.lua", make_host_env(gameObject))
    local ticks = 0
    local bridge = shutdown_bridge.new({
      game = gameObject,
      maxCloseWaitSeconds = 60,
      stepIntervalSeconds = 0.5,
      executor = function() return { status = "in_flight" } end,
      onTick = function() ticks = ticks + 1 end,
    })
    assert.are.equal(30, shutdown_bridge.BIND_TO_CLOSE_TIMEOUT_SECONDS)
    local attached = bridge:attach()
    assert.are.equal("standalone", attached.mode)
    assert.are.equal("shutdown_bridge", attached.bindToCloseOwner)
    assert.are.equal(attached, bridge:attach())
    assert.are.equal(1, state.bindToCloseRegistrations)
    assert.are.equal(1, #state.bindToCloseCallbacks)

    assert.is_true(bridge:register_inflight_settlement({ taskId = "settle-a", accountKey = "acc-a" }).ok)
    assert.is_true(bridge:register_inflight_settlement({ taskId = "settle-b", accountKey = "acc-b" }).ok)

    state.restartSignal:emit(5, "restart", { reason = "deploy" })
    assert.is_true(bridge.restartScheduled)
    assert.are.equal("draining", bridge:get_phase())
    assert.is_false(bridge:accepting_new_operations())
    local rejected = bridge:register_inflight_settlement({ taskId = "settle-c", accountKey = "acc-c" })
    assert.is_false(rejected.ok)
    assert.are.equal("server_restarting", rejected.reason)

    state:fireBindToClose("close")
    local report = bridge.lastReport
    assert.is_not_nil(report)
    assert.are.equal(30, report.elapsedSeconds)
    assert.are.equal(30, report.maxWaitSeconds)
    assert.is_true(report.timedOutReached)
    assert.are.equal(2, report.totalTasks)
    assert.are.equal(2, report.timedOut)
    assert.are.equal(0, report.succeeded)
    assert.are.equal(0, report.pendingReview)
    assert.is_true(state.totalWait <= 30 + 1e-9)
    assert.is_true(state.totalWait >= 29.5)
    assert.is_true(ticks > 0)

    local waitsAfterClose = state.totalWait
    state:fireBindToClose("close-again")
    assert.are.equal(waitsAfterClose, state.totalWait)
    assert.are.equal(report, bridge.lastReport)
    assert.are.equal(1, state.bindToCloseRegistrations)
  end)

  it("独立模式任务成功时不等待，报告分类与完成数守恒", function()
    local gameObject, state = make_shutdown_game()
    local shutdown_bridge = load_host_module("server/host/shutdown_bridge.lua", make_host_env(gameObject))
    local bridge = shutdown_bridge.new({
      game = gameObject,
      executor = function(taskView)
        if taskView.kind == "settlement" then
          return { status = "succeeded" }
        end
        return { status = "cancelled", reason = "lease_released" }
      end,
    })
    assert.are.equal("standalone", bridge:attach().mode)
    assert.is_true(bridge:register_inflight_settlement({ taskId = "settle-1", accountKey = "acc-1" }).ok)
    assert.is_true(bridge:register_account_release({ taskId = "release-1", accountKey = "acc-1" }).ok)
    state:fireBindToClose("done")
    local report = bridge.lastReport
    assert.is_not_nil(report)
    assert.are.equal(0, report.elapsedSeconds)
    assert.are.equal(0, state.totalWait)
    assert.are.equal(2, report.totalTasks)
    assert.are.equal(1, report.succeeded)
    assert.are.equal(1, report.cancelled)
    assert.are.equal(0, report.timedOut)
    assert.is_false(report.timedOutReached)
  end)

  it("委托模式与 datastore_bridge 共用唯一 BindToClose 绑定和 30 秒预算，重启与关闭重复触发不冲突", function()
    local gameObject, state = make_shutdown_game()
    local stubs = { ["server.host.host_utils"] = make_minimal_host_utils() }
    local env = make_host_env(gameObject, { __stubs = stubs })
    local datastore_bridge = load_host_module("server/host/datastore_bridge.lua", env)
    local shutdown_bridge = load_host_module("server/host/shutdown_bridge.lua", env)
    local profileBridge = datastore_bridge.new({
      storage = make_in_memory_storage(),
      environment = "production",
      testScope = "production",
    })
    local runtimeInstance = make_fake_shutdown_runtime()
    local bridge = shutdown_bridge.new({
      game = gameObject,
      runtime = runtimeInstance,
      profileBridge = profileBridge,
    })

    local attached = bridge:attach()
    assert.are.equal("delegated", attached.mode)
    assert.are.equal("datastore_bridge", attached.bindToCloseOwner)
    assert.are.equal(1, state.bindToCloseRegistrations)
    assert.is_true(profileBridge.closeBound)
    assert.are.equal(attached, bridge:attach())
    assert.are.equal(1, state.bindToCloseRegistrations)

    state.restartSignal:emit(120, "restart", { reason = "deploy" })
    assert.are.equal(1, runtimeInstance.beginShutdownCalls)
    assert.is_true(bridge.restartScheduled)
    assert.are.equal(120, bridge.restartInfo.restartTime)
    assert.are.equal("restart", bridge.restartInfo.closeReason)
    assert.are.equal("deploy", bridge.restartInfo.attributes.reason)
    assert.is_not_nil(bridge.lastReport)
    assert.are.equal(0, bridge.lastReport.totalTasks)
    assert.is_false(bridge.lastReport.timedOutReached)
    assert.are.equal("closed", bridge:get_phase())

    local waitsAfterRestart = state.totalWait
    state:fireBindToClose("close")
    assert.are.equal(1, runtimeInstance.beginShutdownCalls)
    assert.are.equal(waitsAfterRestart, state.totalWait)
    assert.are.equal(1, state.bindToCloseRegistrations)
    assert.is_true(state.totalWait <= 30 + 1e-9)
    local reportAfterClose = bridge.lastReport
    state:fireBindToClose("close-again")
    assert.are.equal(reportAfterClose, bridge.lastReport)
    assert.are.equal(1, runtimeInstance.beginShutdownCalls)
  end)

  it("委托模式仅 BindToClose 触发时 Runtime 只关闭一次并生成排空报告", function()
    local gameObject, state = make_shutdown_game()
    local stubs = { ["server.host.host_utils"] = make_minimal_host_utils() }
    local env = make_host_env(gameObject, { __stubs = stubs })
    local datastore_bridge = load_host_module("server/host/datastore_bridge.lua", env)
    local shutdown_bridge = load_host_module("server/host/shutdown_bridge.lua", env)
    local profileBridge = datastore_bridge.new({ storage = make_in_memory_storage() })
    local runtimeInstance = make_fake_shutdown_runtime()
    local bridge = shutdown_bridge.new({ game = gameObject, runtime = runtimeInstance, profileBridge = profileBridge })
    assert.are.equal("delegated", bridge:attach().mode)
    assert.is_false(bridge.restartScheduled)

    state:fireBindToClose("shutdown")
    assert.are.equal(1, runtimeInstance.beginShutdownCalls)
    assert.is_not_nil(bridge.lastReport)
    assert.are.equal(0, bridge.lastReport.totalTasks)
    assert.is_false(bridge.lastReport.timedOutReached)
    assert.is_true(state.totalWait <= 30 + 1e-9)
    assert.are.equal("closed", bridge:get_phase())
  end)
end)
