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

local function deep_equal(a, b)
  if type(a) ~= type(b) then
    return false
  end
  if type(a) ~= "table" then
    return a == b
  end
  for key, value in pairs(a) do
    if not deep_equal(value, b[key]) then
      return false
    end
  end
  for key in pairs(b) do
    if a[key] == nil then
      return false
    end
  end
  return true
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
  local lazyBootContext = nil
  env.require = function(name)
    if env.__stubs and env.__stubs[name] ~= nil then
      return env.__stubs[name]
    end
    if name == "server.host.boot_context" then
      if lazyBootContext == nil then
        lazyBootContext = assert(loadfile("server/host/boot_context.lua", "t", env))()
      end
      return lazyBootContext
    end
    return require(name)
  end
  return env
end

local function load_host_module(path, env)
  return assert(loadfile(path, "t", env))()
end

local function with_global_game(fakeHost, fn)
  local previous = rawget(_G, "game")
  _G.game = fakeHost
  local ok, result = pcall(fn)
  if previous == nil then
    rawset(_G, "game", nil)
  else
    _G.game = previous
  end
  if not ok then
    error(result, 0)
  end
  return result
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
      local previous = deep_copy(self._data)
      for key in pairs(self._data) do
        self._data[key] = nil
      end
      for key, value in pairs(fresh) do
        self._data[key] = value
      end
      self.Outdated = false
      for key, value in pairs(fresh) do
        if not deep_equal(previous[key], value) then
          local signal = self._signals[key]
          if signal then
            signal:Fire(deep_copy(value), deep_copy(previous[key]))
          end
        end
      end
      for key, oldValue in pairs(previous) do
        if fresh[key] == nil then
          local signal = self._signals[key]
          if signal then
            signal:Fire(nil, deep_copy(oldValue))
          end
        end
      end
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
  service._snapshots = snapshots
  return service
end

local function make_config_schema()
  return {
    syncRetryIntervalSeconds = {
      type = "number", required = true, min = 0.5, max = 10.0, default = 2.0,
    },
  }
end

local function make_combat_config()
  return { syncRetryIntervalSeconds = 2.0 }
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

    local bridge = config_bridge.new({ schema = make_config_schema() })
    assert.are.equal(service, bridge.configService)
    local loaded = bridge:load(10)
    assert.is_true(loaded.ok, tostring(loaded.reason))
    assert.are.equal(1, service._calls.getConfig)
    assert.are.equal(2.0, bridge:get_value("syncRetryIntervalSeconds"))
    assert.are.equal(config_bridge.SNAPSHOT_SOURCE.INITIAL, bridge:get_active_snapshot().source)

    local updated = make_combat_config()
    updated.syncRetryIntervalSeconds = 1.5
    service:publish_backend_update(updated)
    assert.are.equal(1.5, bridge:get_value("syncRetryIntervalSeconds"))
    assert.are.equal(config_bridge.SNAPSHOT_SOURCE.REFRESH, bridge:get_active_snapshot().source)

    local failing = make_combat_config()
    failing.syncRetryIntervalSeconds = 2.5
    service:keep_outdated_once()
    service:publish_backend_update(failing)
    assert.are.equal(1.5, bridge:get_value("syncRetryIntervalSeconds"))
    local stats = bridge:get_stats()
    assert.is_true(stats.usingLastKnownGood)
    assert.are.equal(1, stats.refreshFailureCount)
    assert.are.equal("outdated_remained_true_after_refresh", stats.lastError)

    service:publish_value("syncRetryIntervalSeconds", 1.8)
    local refreshed = bridge:refresh(20)
    assert.is_true(refreshed.ok, tostring(refreshed.reason))
    assert.are.equal(1.8, bridge:get_value("syncRetryIntervalSeconds"))
    assert.are.equal(false, bridge:get_stats().usingLastKnownGood)

    bridge:dispose()
    local refreshCalls = service._calls.refresh
    service:publish_backend_update(make_combat_config())
    assert.are.equal(refreshCalls, service._calls.refresh)
    assert.are.equal(1.8, bridge:get_value("syncRetryIntervalSeconds"))
  end)

  it("假 ConfigService 的 Refresh 逐键发出真实 API 约定的 new/old 变更信号，刷新失败不发信号并保留旧快照", function()
    local service = make_fake_config_service(make_combat_config(), { isStudio = true })
    local services = {
      ConfigService = service,
      RunService = { IsStudio = function() return true end },
    }
    local gameObject = { GetService = function(_, name) return services[name] end }
    local config_bridge = load_host_module("server/host/config_bridge.lua", make_host_env(gameObject))
    local bridge = config_bridge.new({
      schema = make_config_schema(),
      isStudio = true,
      mode = "test",
      storageScope = { production = false, environment = "studio_test", testScope = "m0_test" },
    })
    assert.is_true(bridge:load(10).ok)
    local engineSnapshot = service._snapshots[1]
    local changes = {}
    engineSnapshot:GetValueChangedSignal("syncRetryIntervalSeconds"):Connect(function(newValue, oldValue)
      changes[#changes + 1] = { newValue = newValue, oldValue = oldValue }
    end)

    local updated = make_combat_config()
    updated.syncRetryIntervalSeconds = 3.5
    service:publish_backend_update(updated)
    assert.are.equal(1, #changes)
    assert.are.equal(3.5, changes[1].newValue)
    assert.are.equal(2.0, changes[1].oldValue)
    assert.are.equal(3.5, bridge:get_value("syncRetryIntervalSeconds"))

    service:fail_next_refresh()
    local failing = make_combat_config()
    failing.syncRetryIntervalSeconds = 4.5
    service:publish_backend_update(failing)
    assert.are.equal(1, #changes)
    assert.are.equal(3.5, bridge:get_value("syncRetryIntervalSeconds"))
    assert.is_true(bridge:get_stats().usingLastKnownGood)

    service:publish_backend_update(failing)
    assert.are.equal(2, #changes)
    assert.are.equal(4.5, changes[2].newValue)
    assert.are.equal(3.5, changes[2].oldValue)
    assert.are.equal(4.5, bridge:get_value("syncRetryIntervalSeconds"))
    bridge:dispose()
  end)

  it("测试覆盖由统一关测门控决定，Studio 正式模式与非 Studio 均不触达平台写接口", function()
    local published = make_combat_config()
    local studioService = make_fake_config_service(published, { isStudio = true })
    local studioGame = {
      GetService = function(_, name)
        if name == "ConfigService" then return studioService end
        if name == "RunService" then return { IsStudio = function() return true end } end
      end,
    }
    local config_bridge = load_host_module("server/host/config_bridge.lua", make_host_env(studioGame))
    local studioBridge = config_bridge.new({
      schema = make_config_schema(),
      isStudio = true,
      mode = "test",
      storageScope = { production = false, environment = "studio_test", testScope = "m0_test" },
    })
    assert.is_true(studioBridge:load(10).ok)

    local applied = studioBridge:set_testing_value("syncRetryIntervalSeconds", 0.9, 20)
    assert.is_true(applied.ok)
    assert.is_true(applied.applied)
    assert.are.equal(1, studioService._calls.setTesting)
    assert.are.equal(0.9, studioBridge:get_value("syncRetryIntervalSeconds"))
    assert.are.same({ "syncRetryIntervalSeconds" }, studioBridge:get_stats().testingOverrideKeys)
    assert.are.equal(config_bridge.SNAPSHOT_SOURCE.TESTING_OVERRIDE, studioBridge:get_active_snapshot().source)

    studioService:publish_value("syncRetryIntervalSeconds", 2.4)
    local refreshed = studioBridge:refresh(30)
    assert.is_true(refreshed.ok, tostring(refreshed.reason))
    assert.are.equal(0.9, studioBridge:get_value("syncRetryIntervalSeconds"))
    assert.are.equal(2.4, studioService:published_value("syncRetryIntervalSeconds"))

    local invalid = studioBridge:set_testing_value("syncRetryIntervalSeconds", 99, 35)
    assert.is_false(invalid.ok)
    assert.are.equal("validation_failed", invalid.reason)
    assert.are.equal(1, studioService._calls.setTesting)
    assert.are.equal(0.9, studioBridge:get_value("syncRetryIntervalSeconds"))

    local cleared = studioBridge:clear_testing_value("syncRetryIntervalSeconds", 40)
    assert.is_true(cleared.ok)
    assert.are.equal(1, studioService._calls.clearTesting)
    assert.are.equal(2.4, studioBridge:get_value("syncRetryIntervalSeconds"))
    assert.are.same({}, studioBridge:get_stats().testingOverrideKeys)

    local studioProduction = config_bridge.new({
      schema = make_config_schema(),
      isStudio = true,
      mode = "production",
    })
    assert.is_true(studioProduction:load(10).ok)
    assert.are.equal(2.4, studioProduction:get_value("syncRetryIntervalSeconds"))
    local productionSet = studioProduction:set_testing_value("syncRetryIntervalSeconds", 0.9, 20)
    assert.is_false(productionSet.ok)
    assert.are.equal("test_mode_disabled", productionSet.reason)
    local productionClear = studioProduction:clear_testing_value("syncRetryIntervalSeconds", 20)
    assert.is_false(productionClear.ok)
    assert.are.equal("test_mode_disabled", productionClear.reason)
    assert.are.equal(1, studioService._calls.setTesting)
    assert.are.equal(2, studioService._calls.clearTesting)

    studioService:SetTestingValue("syncRetryIntervalSeconds", 7)
    assert.are.equal(2.4, studioProduction:get_value("syncRetryIntervalSeconds"))

    local serverService = make_fake_config_service(published, { isStudio = false })
    local serverGame = {
      GetService = function(_, name)
        if name == "ConfigService" then return serverService end
        if name == "RunService" then return { IsStudio = function() return false end } end
      end,
    }
    local serverEnv = make_host_env(serverGame)
    local serverBridge = load_host_module("server/host/config_bridge.lua", serverEnv).new({
      schema = make_config_schema(),
      isStudio = false,
      mode = "test",
      storageScope = { production = false, environment = "server_test", testScope = "m0_test" },
    })
    assert.is_true(serverBridge:load(10).ok)
    local blocked = serverBridge:set_testing_value("syncRetryIntervalSeconds", 0.9, 20)
    assert.is_false(blocked.ok)
    assert.are.equal("not_in_studio", blocked.reason)
    assert.are.equal(0, serverService._calls.setTesting)
    assert.are.equal(2.0, serverBridge:get_value("syncRetryIntervalSeconds"))
    local blockedClear = serverBridge:clear_testing_value("syncRetryIntervalSeconds", 20)
    assert.is_false(blockedClear.ok)
    assert.are.equal("not_in_studio", blockedClear.reason)
    assert.are.equal(0, serverService._calls.clearTesting)
  end)

  it("ConfigService 缺失时降级默认快照且不阻断主流程", function()
    local gameObject = { GetService = function() return nil end }
    local config_bridge = load_host_module("server/host/config_bridge.lua", make_host_env(gameObject))
    local bridge = config_bridge.new({ schema = make_config_schema() })
    assert.is_nil(bridge.configService)
    local loaded = bridge:load(10)
    assert.is_false(loaded.ok)
    assert.are.equal(2.0, bridge:get_value("syncRetryIntervalSeconds"))
    assert.has_error(function()
      config_bridge.new({})
    end)
  end)

  it("关测模式加载前清理残留试玩覆盖，热改覆盖不进入运行时配置", function()
    local service = make_fake_config_service(make_combat_config(), { isStudio = true })
    service:SetTestingValue("syncRetryIntervalSeconds", 7)
    local gameObject = {
      GetService = function(_, name)
        if name == "ConfigService" then return service end
        if name == "RunService" then return { IsStudio = function() return true end } end
      end,
    }
    local config_bridge = load_host_module("server/host/config_bridge.lua", make_host_env(gameObject))
    local bridge = config_bridge.new({
      schema = make_config_schema(),
      isStudio = true,
      mode = "production",
    })
    assert.is_true(bridge:load(10).ok)
    assert.are.equal(2.0, bridge:get_value("syncRetryIntervalSeconds"))
    assert.is_nil(service._testingOverrides.syncRetryIntervalSeconds)

    service:SetTestingValue("syncRetryIntervalSeconds", 9)
    assert.are.equal(2.0, bridge:get_value("syncRetryIntervalSeconds"))
    service:publish_value("syncRetryIntervalSeconds", 3.5)
    assert.is_true(bridge:refresh(20).ok)
    assert.are.equal(3.5, bridge:get_value("syncRetryIntervalSeconds"))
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
    assert.is_true(bridge:get_log_stats().connectionErrorCount >= 1)
    assert.is_not_nil(bridge:get_log_stats().lastConnectionError)
    local realPlayer = { UserId = "1001" }
    local result = bridge:log_custom_event({ player = realPlayer, eventName = "player_entry" })
    assert.are.equal("sink_unavailable", result.reason)
    bridge:dispose()

    local failingLogService = {
      MessageOut = {
        Connect = function()
          error("log_connect_down")
        end,
      },
    }
    local failingGame = { GetService = function(_, name) return name == "LogService" and failingLogService or nil end }
    local failingModule = load_host_module("server/host/telemetry_bridge.lua", make_host_env(failingGame))
    local failingBridge = failingModule.new({})
    assert.are.equal(1, failingBridge:get_log_stats().connectionErrorCount)
    assert.matches("log_connect_down", failingBridge:get_log_stats().lastConnectionError)
    failingBridge:dispose()
  end)

  it("观测队列只入队真实玩家的确认事件：机器人/模拟/未确认/幂等重放均跳过，收支分类与操作 ID 正确且离场清理去重键", function()
    local logService = make_fake_log_service()
    local analytics = make_fake_analytics()
    local _, telemetry_bridge = make_telemetry_env(logService, analytics)
    local bridge = telemetry_bridge.new({ runId = "srv-queue" })
    local hooks = { onSafePoint = function() end }
    assert.are.equal(hooks, telemetry_bridge.install_runtime_hooks(bridge, hooks))
    local realPlayer = { UserId = "1001", Name = "alpha" }
    local session = { accountKey = "1001", entryId = "entry-1", actorKind = "player" }

    assert.is_true(bridge:enqueue_player_event(telemetry_bridge.EVENTS.ENTRY, realPlayer, session).queued)
    assert.is_false(bridge:enqueue_player_event(telemetry_bridge.EVENTS.ENTRY, realPlayer, session).queued)
    assert.are.equal("duplicate", bridge:enqueue_player_event(telemetry_bridge.EVENTS.ENTRY, realPlayer, session).reason)
    assert.are.equal("local_bot", bridge:enqueue_player_event(
      telemetry_bridge.EVENTS.ENTRY, { UserId = "bot_1" },
      { accountKey = "bot_1", entryId = "entry-bot", actorKind = "local_bot" }
    ).reason)
    assert.are.equal("simulated", bridge:enqueue_player_event(
      telemetry_bridge.EVENTS.FIRST_COMBAT, realPlayer,
      { accountKey = "1001", entryId = "entry-sim", actorKind = "player", isSimulated = true }
    ).reason)

    local unconfirmed = bridge:enqueue_confirmed_economy(realPlayer, session, {
      action = "purchase_ammo", itemId = "ammo_2",
    }, { ok = false, opResult = { costBeri = 100 } })
    assert.are.equal("unconfirmed", unconfirmed.reason)
    local replay = bridge:enqueue_confirmed_economy(realPlayer, session, {
      action = "purchase_ammo", itemId = "ammo_2",
    }, {
      ok = true, idempotentReplay = true, opResult = { costBeri = 100, opId = "op-replay" },
      sessionProfileData = { wallet = { beriBalance = 50 } },
    })
    assert.are.equal("duplicate", replay.reason)

    local sink = bridge:enqueue_confirmed_economy(realPlayer, session, {
      action = "purchase_ammo", itemId = "ammo_2",
    }, {
      ok = true, opResult = { costBeri = 100, opId = "op-buy-1" },
      sessionProfileData = { wallet = { beriBalance = 50 } },
    })
    assert.is_true(sink.queued)
    assert.are.equal("Sink", sink.flowType)
    assert.are.equal("AmmoPurchase", sink.transactionType)
    local income = bridge:enqueue_confirmed_economy(realPlayer, session, {}, {
      ok = true, opResult = { beriDelta = 500, opId = "op-reward-1" },
      sessionProfileData = { wallet = { beriBalance = 550 } },
    })
    assert.is_true(income.queued)
    assert.are.equal("Source", income.flowType)
    assert.are.equal("BeriSource", income.transactionType)
    local botEconomy = bridge:enqueue_confirmed_economy({ UserId = "bot_2" }, {
      accountKey = "bot_2", entryId = "entry-bot-2", actorKind = "local_bot",
    }, { action = "purchase_ammo" }, {
      ok = true, opResult = { costBeri = 10 }, sessionProfileData = { wallet = { beriBalance = 1 } },
    })
    assert.are.equal("local_bot", botEconomy.reason)

    assert.are.equal(0, #analytics.custom)
    assert.are.equal(0, #analytics.economy)
    hooks.onSafePoint({}, 30)
    assert.are.equal(1, #analytics.custom)
    assert.are.equal("player_entry", analytics.custom[1].eventName)
    assert.are.equal(2, #analytics.economy)
    assert.are.equal("Sink", analytics.economy[1].flowType)
    assert.are.equal("beri", analytics.economy[1].currencyType)
    assert.are.equal(100, analytics.economy[1].amount)
    assert.are.equal("op-buy-1", analytics.economy[1].customData.CustomField03)
    assert.are.equal("Source", analytics.economy[2].flowType)
    assert.are.equal(500, analytics.economy[2].amount)
    assert.are.equal("op-reward-1", analytics.economy[2].customData.CustomField03)

    local stats = bridge:get_queue_stats()
    assert.are.equal(0, stats.pending)
    assert.is_true(stats.skippedDuplicate >= 2)
    assert.are.equal(1, stats.skippedUnconfirmed)
    assert.are.equal(2, stats.skippedLocalBot)
    assert.are.equal(1, stats.skippedSimulated)

    hooks.onPlayerUnbound({}, "1001", "entry-1", realPlayer)
    assert.is_true(bridge:enqueue_player_event(telemetry_bridge.EVENTS.ENTRY, realPlayer, session).queued)
    analytics.fail = true
    assert.has_no.errors(function()
      hooks.onHeartbeat({}, 40)
      hooks.onSafePoint({}, 41)
    end)
    assert.is_true(bridge:get_queue_stats().flushErrorCount >= 1)
    analytics.fail = false
    assert.is_true(bridge:enqueue_player_event(telemetry_bridge.EVENTS.REVIVE, realPlayer, session).queued)
    hooks.onHeartbeat({}, 42)
    assert.is_true(#analytics.custom >= 2)
    bridge:dispose()
  end)
end)

local function make_shutdown_game(options)
  local opts = options or {}
  local state = {
    clock = 0,
    totalWait = 0,
    bindToCloseCallbacks = {},
    bindToCloseRegistrations = 0,
    restartSignal = ordered_signal(),
    taskQueue = {},
    deferSpawn = opts.deferSpawn == true,
  }
  local gameObject = { PlaceId = "place-m4-test", ServerRestartScheduled = state.restartSignal }
  local world = { GetServerTime = function() return state.clock end }
  local taskService = {
    Wait = function(_, seconds)
      state.clock = state.clock + seconds
      state.totalWait = state.totalWait + seconds
      if type(state.onWait) == "function" then
        state.onWait(state)
      end
    end,
    Spawn = function(_, fn)
      if state.deferSpawn then
        state.taskQueue[#state.taskQueue + 1] = fn
      else
        fn()
      end
    end,
  }
  state.taskService = taskService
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

  it("委托模式真实未决主档与离场任务按成功/取消/超时/待查守恒统计且受 30 秒上限约束", function()
    local gameObject, state = make_shutdown_game({ deferSpawn = true })
    local stubs = { ["server.host.host_utils"] = make_minimal_host_utils() }
    local env = make_host_env(gameObject, { __stubs = stubs })
    local datastore_bridge = load_host_module("server/host/datastore_bridge.lua", env)
    local shutdown_bridge = load_host_module("server/host/shutdown_bridge.lua", env)
    local buckets = {}
    local failKeys = {}
    local storage = {
      get = function(key) return deep_copy(buckets[key]) end,
      update = function(key, transform)
        if failKeys[key] then
          error("forced_update_failure")
        end
        local nextValue = transform(deep_copy(buckets[key]), nil)
        if nextValue ~= nil then
          buckets[key] = deep_copy(nextValue)
        end
        return deep_copy(nextValue)
      end,
    }
    local profileBridge = datastore_bridge.new({
      game = gameObject,
      storage = storage,
      shutdownWaitTimeoutSeconds = 60,
    })
    local store = profileBridge.store
    local accounts = {
      { accountKey = "a_success", entryId = "entry-a", ownerId = "owner-a" },
      { accountKey = "b_cancel", entryId = "entry-b", ownerId = "owner-b" },
      { accountKey = "c_review", entryId = "entry-c", ownerId = "owner-c" },
      { accountKey = "d_timeout", entryId = "entry-d", ownerId = "owner-d" },
    }
    for _, account in ipairs(accounts) do
      local acquired = store:acquire_entry({
        accountKey = account.accountKey,
        entryId = account.entryId,
        ownerId = account.ownerId,
        actorKind = "player",
      }, state.clock)
      assert.is_true(acquired.ok, account.accountKey)
      store:register_leave_save_task({
        accountKey = account.accountKey,
        entryId = account.entryId,
      }, state.clock)
    end
    store.activeLeases["b_cancel"] = nil
    failKeys["c_review"] = true

    local runtimeInstance = make_fake_shutdown_runtime()
    local bridge = shutdown_bridge.new({
      game = gameObject,
      runtime = runtimeInstance,
      profileBridge = profileBridge,
    })
    local attached = bridge:attach()
    assert.is_true(attached.ok)
    assert.are.equal("delegated", attached.mode)
    assert.are.equal(1, state.bindToCloseRegistrations)

    local ran = 0
    state.onWait = function(clockState)
      if ran >= 2 then
        return
      end
      local remaining = {}
      for _, task in ipairs(clockState.taskQueue) do
        if ran < 2 then
          ran = ran + 1
          task()
        else
          remaining[#remaining + 1] = task
        end
      end
      clockState.taskQueue = remaining
    end

    state.restartSignal:emit(500, "restart", { reason = "release" })
    local report = bridge.lastReport
    assert.is_not_nil(report)
    assert.are.equal(profileBridge.lastCloseReport, report)
    assert.are.equal("restart", report.closeReason)
    assert.are.equal(30, report.maxWaitSeconds)
    assert.is_true(report.elapsedSeconds <= 30 + 1e-9)
    assert.is_true(state.totalWait <= 30 + 1e-9)
    assert.is_true(report.timedOutReached)
    assert.are.equal(4, report.totalTasks)
    assert.are.equal(1, report.succeeded)
    assert.are.equal(1, report.cancelled)
    assert.are.equal(1, report.timedOut)
    assert.are.equal(1, report.pendingReview)
    assert.are.equal(
      report.totalTasks,
      report.succeeded + report.cancelled + report.timedOut + report.pendingReview
    )
    assert.are.equal("restart", bridge.restartInfo.closeReason)
    assert.are.equal(1, runtimeInstance.beginShutdownCalls)
  end)

  it("委托模式绑定失败如实返回 ok=false，dispose 清理连接后允许重新绑定", function()
    local failedGame, failedState = make_shutdown_game()
    failedGame.BindToClose = nil
    local failedStubs = { ["server.host.host_utils"] = make_minimal_host_utils() }
    local failedEnv = make_host_env(failedGame, { __stubs = failedStubs })
    local failedDatastore = load_host_module("server/host/datastore_bridge.lua", failedEnv)
    local failedShutdown = load_host_module("server/host/shutdown_bridge.lua", failedEnv)
    local failedProfileBridge = failedDatastore.new({ storage = make_in_memory_storage() })
    local failedBridge = failedShutdown.new({
      game = failedGame,
      runtime = make_fake_shutdown_runtime(),
      profileBridge = failedProfileBridge,
    })
    local failedAttach = failedBridge:attach()
    assert.is_false(failedAttach.ok)
    assert.are.equal("delegated", failedAttach.mode)
    assert.is_true(failedProfileBridge.closeBound)
    local failedAttachAgain = failedBridge:attach()
    assert.is_false(failedAttachAgain.ok)
    assert.are.equal(failedAttach, failedAttachAgain)
    assert.are.equal(0, failedState.bindToCloseRegistrations)
    assert.is_false(failedAttach.ok)

    local gameObject, state = make_shutdown_game()
    local stubs = { ["server.host.host_utils"] = make_minimal_host_utils() }
    local env = make_host_env(gameObject, { __stubs = stubs })
    local datastore_bridge = load_host_module("server/host/datastore_bridge.lua", env)
    local shutdown_bridge = load_host_module("server/host/shutdown_bridge.lua", env)
    local profileBridge = datastore_bridge.new({ storage = make_in_memory_storage() })
    local runtimeInstance = make_fake_shutdown_runtime()
    local previousReportListener = function() end
    local previousRestartListener = function() end
    profileBridge.closeReportListener = previousReportListener
    profileBridge.closeRestartListener = previousRestartListener
    local bridge = shutdown_bridge.new({
      game = gameObject,
      runtime = runtimeInstance,
      profileBridge = profileBridge,
    })
    assert.is_true(bridge:attach().ok)
    assert.is_true(profileBridge.closeBound)
    assert.is_true(#profileBridge.closeConnections >= 1)
    assert.are_not.equal(previousReportListener, profileBridge.closeReportListener)
    assert.are_not.equal(previousRestartListener, profileBridge.closeRestartListener)
    bridge:dispose()
    assert.is_false(bridge.attached)
    assert.is_false(profileBridge.closeBound)
    assert.are.equal(0, #profileBridge.closeConnections)
    assert.are.equal(previousReportListener, profileBridge.closeReportListener)
    assert.are.equal(previousRestartListener, profileBridge.closeRestartListener)
    assert.is_false(profileBridge.closing)
    assert.is_nil(bridge.lastReport)
    local staleCallback = state.bindToCloseCallbacks[1]
    local waitsBeforeStale = state.totalWait
    staleCallback("stale-after-dispose")
    assert.are.equal(waitsBeforeStale, state.totalWait)
    assert.are.equal(0, runtimeInstance.beginShutdownCalls or 0)
    assert.is_nil(bridge.lastReport)
    assert.is_true(bridge:attach().ok)
    assert.is_true(profileBridge.closeBound)
    state:fireBindToClose("close")
    assert.are.equal(1, runtimeInstance.beginShutdownCalls)
    assert.is_not_nil(bridge.lastReport)
    local waitsAfterReattach = state.totalWait
    staleCallback("stale-old-generation")
    assert.are.equal(waitsAfterReattach, state.totalWait)
    assert.are.equal(1, runtimeInstance.beginShutdownCalls)
    bridge:dispose()
  end)

  it("缺失 ServerRestartScheduled 时如实报告 restartBound=false，独立与委托模式 BindToClose 仍可完成关闭", function()
    local gameObject, state = make_shutdown_game()
    gameObject.ServerRestartScheduled = nil
    local shutdown_bridge = load_host_module("server/host/shutdown_bridge.lua", make_host_env(gameObject))
    local standalone = shutdown_bridge.new({ game = gameObject })
    local standaloneAttach = standalone:attach()
    assert.is_true(standaloneAttach.ok)
    assert.is_false(standaloneAttach.restartBound)
    state:fireBindToClose("close")
    assert.is_not_nil(standalone.lastReport)
    assert.are.equal(0, standalone.lastReport.totalTasks)

    local secondGame, secondState = make_shutdown_game()
    secondGame.ServerRestartScheduled = nil
    local env = make_host_env(secondGame, {
      __stubs = { ["server.host.host_utils"] = make_minimal_host_utils() },
    })
    local datastore_bridge = load_host_module("server/host/datastore_bridge.lua", env)
    local delegatedShutdown = load_host_module("server/host/shutdown_bridge.lua", env)
    local profileBridge = datastore_bridge.new({ game = secondGame, storage = make_in_memory_storage() })
    local runtimeInstance = make_fake_shutdown_runtime()
    local delegated = delegatedShutdown.new({
      game = secondGame,
      runtime = runtimeInstance,
      profileBridge = profileBridge,
    })
    local delegatedAttach = delegated:attach()
    assert.is_true(delegatedAttach.ok)
    assert.is_false(delegatedAttach.restartBound)
    assert.is_false(profileBridge.closeBindResult.restartBound)
    secondState:fireBindToClose("close")
    assert.is_not_nil(delegated.lastReport)
    assert.are.equal(1, runtimeInstance.beginShutdownCalls)
  end)
end)

local constants = require("common.core.constants")
local protocol = require("common.protocol.protocol")
local release_manifest = require("common.domain.release_manifest")
local profile_schema = require("server.rules.profile_schema")
local sea_protocol = require("common.protocol.sea_protocol")
local combat_protocol = require("common.protocol.combat_protocol")

local function make_seed_profile_record(accountKey, testProgress, diamondBalance)
  local record = profile_schema.create_new_profile({
    accountKey = accountKey,
    actorKind = "player",
    ownerId = "seed-owner",
    nowSeconds = 0,
    isolation = profile_schema.build_isolation_metadata({
      mapId = profile_schema.DEFAULT_MAP_ID,
      environment = profile_schema.PRODUCTION_ENVIRONMENT,
      dataStoreName = profile_schema.DEFAULT_DATASTORE_NAME,
      testScope = profile_schema.PRODUCTION_DATASTORE_SCOPE,
      testAccountAlias = profile_schema.DEFAULT_TEST_ACCOUNT_ALIAS,
    }),
  })
  record.lease.ownerId = nil
  record.lease.releasedAtSeconds = 0
  record.testProgress = testProgress
  record.wallet.diamondBalance = diamondBalance
  return record
end

local function make_m4_host_game(options)
  local opts = options or {}
  local state = {
    clock = opts.clock or 10,
    isStudio = opts.isStudio == true,
    forwardToServer = opts.forwardToServer == true,
    forwardToClient = opts.forwardToClient == true,
    serverMessages = {},
    clientMessages = {},
    bindToCloseCallbacks = {},
    bindToCloseRegistrations = 0,
    restartSignal = ordered_signal(),
    datastoreBindToCloseRegistrations = 0,
    datastoreConfig = nil,
    manualTasks = opts.manualTasks == true,
    pendingTasks = {},
    dataStoreGetOptions = {},
    dataStoreSetOptions = {},
    dataStoreUpdates = {},
    archiveRecords = {},
    archiveCalls = {},
    archiveNameCalls = {},
    rankFetchCalls = {},
    players = {},
    playersById = {},
  }
  local remote = {
    OnServerEvent = ordered_signal(),
    OnClientEvent = ordered_signal(),
    serverMessages = {},
    clientMessages = {},
  }
  state.remote = remote
  local player = {
    UserId = "1001",
    CharacterAdded = ordered_signal(),
    CharacterRemoving = ordered_signal(),
    LoseClient = ordered_signal(),
    OnRelay = ordered_signal(),
  }
  function player:GetName() return "alpha" end
  state.player = player
  state.playersById[tostring(player.UserId)] = player
  local spawnUnit = {
    Name = "Spawn",
    Capacity = 3,
    Position = { x = 0, y = 0, z = 0 },
    CFrame = { LookVector = { x = 0, y = 0, z = 1 } },
  }
  function spawnUnit:IsA(name) return name == "SpawnLocationUnit" end
  local world = { GetServerTime = function() return state.clock end }
  function world:GetDescendants() return { spawnUnit } end
  local playersService = {
    PlayerAdded = ordered_signal(),
    PlayerRemoving = ordered_signal(),
    LocalPlayer = opts.withLocalPlayer and player or nil,
  }
  state.playersService = playersService
  function playersService:GetPlayers() return state.players end
  function playersService:GetPlayerByUserId(userId)
    return state.playersById[tostring(userId)]
  end
  function playersService:GetNameFromUserIdAsync(userId)
    local found = state.playersById[tostring(userId)]
    if found == nil or type(found.GetName) ~= "function" then
      error("player_name_unavailable")
    end
    return found:GetName()
  end
  local runService = {
    Heartbeat = ordered_signal(),
    PreSimulation = ordered_signal(),
    PostSimulation = ordered_signal(),
  }
  if type(opts.isStudioProbe) == "function" then
    function runService:IsStudio() return opts.isStudioProbe() end
  else
    function runService:IsStudio() return state.isStudio end
  end
  state.runService = runService
  local replicatedStorage = {}
  function replicatedStorage:FindFirstChild(name)
    if name == constants.REMOTE_EVENT_NAME then
      return remote
    end
    return nil
  end
  local taskService = {
    Wait = function(_, seconds)
      state.clock = state.clock + seconds
      if type(state.onWait) == "function" then
        state.onWait(state, seconds)
      end
    end,
    Spawn = function(_, fn)
      if state.manualTasks then
        state.pendingTasks[#state.pendingTasks + 1] = fn
      else
        fn()
      end
    end,
  }
  state.taskService = taskService
  function state:flush_tasks()
    while #self.pendingTasks > 0 do
      local batch = self.pendingTasks
      self.pendingTasks = {}
      for _, fn in ipairs(batch) do
        fn()
      end
    end
  end
  local dataStoreBuckets = {}
  local dataStoreOpened = {}
  local dataStoreUpdates = {}
  local dataStoreService = {}
  function dataStoreService:GetDataStore(name, scope)
    local key = tostring(name) .. ":" .. tostring(scope)
    dataStoreOpened[key] = (dataStoreOpened[key] or 0) + 1
    local bucket = dataStoreBuckets[key] or {}
    dataStoreBuckets[key] = bucket
    return {
      GetAsync = function(_, storageKey, getOpts)
        state.dataStoreGetOptions[#state.dataStoreGetOptions + 1] = getOpts
        return deep_copy(bucket[storageKey])
      end,
      UpdateAsync = function(_, storageKey, transform)
        dataStoreUpdates[storageKey] = (dataStoreUpdates[storageKey] or 0) + 1
        local nextValue, setOpts = transform(deep_copy(bucket[storageKey]), nil)
        if nextValue ~= nil and type(state.beforeDataStoreCommit) == "function" then
          nextValue = state.beforeDataStoreCommit(nextValue, storageKey)
        end
        state.dataStoreSetOptions[#state.dataStoreSetOptions + 1] = setOpts
        if nextValue ~= nil then
          bucket[storageKey] = deep_copy(nextValue)
        end
        return deep_copy(nextValue)
      end,
    }
  end
  local archiveIdByName = {}
  local nextArchiveId = 7000
  local function archivePlayerKey(playerRef)
    if type(playerRef) == "table" and playerRef.UserId ~= nil then
      return "player:" .. tostring(playerRef.UserId)
    end
    return tostring(playerRef)
  end
  local archiveService = {}
  function archiveService:GetCustomArchiveIdByName(name)
    state.archiveNameCalls[#state.archiveNameCalls + 1] = name
    if archiveIdByName[name] == nil then
      nextArchiveId = nextArchiveId + 1
      archiveIdByName[name] = nextArchiveId
    end
    return archiveIdByName[name]
  end
  function archiveService:GetCustomArchive(playerRef, archiveId)
    state.archiveCalls[#state.archiveCalls + 1] = {
      action = "get",
      playerRef = archivePlayerKey(playerRef),
      archiveId = archiveId,
    }
    local record = state.archiveRecords[archivePlayerKey(playerRef)]
    return record and record[archiveId] or nil
  end
  function archiveService:SetCustomArchive(playerRef, archiveId, value)
    state.archiveCalls[#state.archiveCalls + 1] = {
      action = "set",
      playerRef = archivePlayerKey(playerRef),
      archiveId = archiveId,
      value = value,
    }
    local key = archivePlayerKey(playerRef)
    state.archiveRecords[key] = state.archiveRecords[key] or {}
    state.archiveRecords[key][archiveId] = value
  end
  local rankService = {}
  function rankService:GetEmbedRankListAsync(kind, key, reverse)
    state.rankFetchCalls[#state.rankFetchCalls + 1] = {
      kind = kind,
      key = key,
      reverse = reverse,
    }
    local archiveId = tonumber(key)
    local rows = {}
    for playerRef, values in pairs(state.archiveRecords) do
      local score = archiveId ~= nil and values[archiveId] or nil
      if type(score) == "number" then
        rows[#rows + 1] = {
          rank_key = playerRef:match("^player:(.+)$") or playerRef,
          score = score,
        }
      end
    end
    table.sort(rows, function(a, b)
      if a.score ~= b.score then
        return a.score > b.score
      end
      return a.rank_key < b.rank_key
    end)
    for index = 1, #rows do
      rows[index].ranking = index
    end
    return rows
  end
  state.dataStoreBuckets = dataStoreBuckets
  state.dataStoreOpened = dataStoreOpened
  state.dataStoreUpdates = dataStoreUpdates
  state.dataStoreService = dataStoreService
  local configService = make_fake_config_service(make_combat_config(), { isStudio = state.isStudio })
  local logService = make_fake_log_service()
  local analyticsService = make_fake_analytics()
  state.configService = configService
  state.logService = logService
  state.analyticsService = analyticsService

  function remote:FireServer(payload)
    self.serverMessages[#self.serverMessages + 1] = payload
    state.serverMessages[#state.serverMessages + 1] = payload
    if state.forwardToServer then
      self.OnServerEvent:emit(player, payload)
    end
  end
  function remote:FireClient(_recipient, payload)
    self.clientMessages[#self.clientMessages + 1] = payload
    state.clientMessages[#state.clientMessages + 1] = payload
    if state.forwardToClient then
      self.OnClientEvent:emit(payload)
    end
  end

  local services = {
    World = world,
    Players = playersService,
    RunService = (not opts.omitRunService) and runService or nil,
    ReplicatedStorage = replicatedStorage,
    Task = taskService,
    DataStoreService = dataStoreService,
    ArchiveService = archiveService,
    RankService = rankService,
    ConfigService = configService,
    LogService = logService,
    AnalyticsService = analyticsService,
  }
  local guidSeq = 0
  local gameObject = {
    JobId = "job-m4-test",
    PlaceId = "place-m4-test",
    ServerRestartScheduled = state.restartSignal,
  }
  function gameObject:GetService(name) return services[name] end
  function gameObject:GenerateGUID()
    guidSeq = guidSeq + 1
    return "m4-guid-" .. tostring(guidSeq)
  end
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

local function add_m4_player(state, userId, name)
  local player = {
    UserId = tostring(userId),
    CharacterAdded = ordered_signal(),
    CharacterRemoving = ordered_signal(),
    LoseClient = ordered_signal(),
    OnRelay = ordered_signal(),
  }
  function player:GetName() return name or tostring(userId) end
  state.players[#state.players + 1] = player
  state.playersById[tostring(userId)] = player
  return player
end

local function remove_m4_player(state, player)
  state.playersById[tostring(player.UserId)] = nil
  for index = #state.players, 1, -1 do
    if state.players[index] == player then
      table.remove(state.players, index)
    end
  end
  state.playersService.PlayerRemoving:emit(player)
end

local function enter_ready_player(main, state, player, requestId, operationId)
  local request = protocol.build_sync_request(requestId)
  request.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
  state.remote.OnServerEvent:emit(player, request)
  if state.manualTasks then
    state:flush_tasks()
  end
  local session = main.runtime.registry.sessionsByAccount[tostring(player.UserId)]
  assert.is_not_nil(session, requestId)
  assert.are.equal(constants.RECOVERY_STATUS.READY, session.recoveryStatus, requestId)
  local action = assert(combat_protocol.build_ship_action(
    session.entryId,
    session.voyageId,
    operationId,
    { action = "choose_skill", choiceNumber = 1, skillId = 10 },
    session.connectionEpoch
  ))
  state.remote.OnServerEvent:emit(player, action)
  state.runService.PostSimulation:emit(0)
  if state.manualTasks then
    state:flush_tasks()
  end
  state.runService.Heartbeat:emit(0)
  return session
end

local function sink_m4_player(main, state, sessionVictim, sessionKiller, operationId)
  main.runtime:update_ship_pose("1001", { x = 0, y = 0.5, z = 0 }, 0)
  main.runtime:update_ship_pose("1002", { x = 0, y = 0.5, z = 25 }, 180)
  main.runtime:update_combat_state(sessionVictim, { hp = 40, cooldowns = {} })
  state.runService.PostSimulation:emit(0)
  state.runService.Heartbeat:emit(0)
  local intent = assert(combat_protocol.build_weapon_intent(
    sessionKiller.entryId,
    sessionKiller.voyageId,
    operationId,
    { weapon = "cannon", aimMode = "tap", direction = { x = 0, z = -1 }, rangeFraction = 1 },
    sessionKiller.connectionEpoch
  ))
  local result = main.runtime:submit_weapon_intent(sessionKiller, intent)
  assert.are.equal("receipt", result.action)
  assert.is_true(result.message.accepted, tostring(result.message.reason))
  state.clock = state.clock + 1.25
  state.runService.PostSimulation:emit(1.25)
  state.runService.Heartbeat:emit(0)
  local death = sessionVictim.combat and sessionVictim.combat.death
  assert.is_not_nil(death)
  assert.is_not_nil(main.runtime.pendingDeathTasks[death.id])
  return death.id
end

local function count_m4_salvos(main)
  local count = 0
  for _, object in pairs(main.runtime.areaState.objects) do
    if type(object) == "table" and object.kind == "salvo" then
      count = count + 1
    end
  end
  return count
end

local function profile_contains_death(profile, deathId)
  if type(profile) ~= "table" then
    return false
  end
  if type(profile.pendingDeath) == "table" and profile.pendingDeath.deathId == deathId then
    return true
  end
  for _, death in ipairs(profile.deathHistory or {}) do
    if type(death) == "table" and death.deathId == deathId then
      return true
    end
  end
  return false
end

local function make_runtime_host_utils(gameState)
  return {
    safe_call = function(fn, ...)
      if type(fn) == "function" then
        return fn(...)
      end
      return nil
    end,
    disconnect_list = function(connections)
      if type(connections) ~= "table" then
        return
      end
      for index = #connections, 1, -1 do
        local connection = connections[index]
        if connection and connection.Disconnect then
          connection:Disconnect()
        end
        connections[index] = nil
      end
    end,
    server_now = function(world, fallbackSeconds)
      if world and world.GetServerTime then
        return world:GetServerTime()
      end
      return fallbackSeconds or 0
    end,
    iter_players_sorted = function()
      local list = {}
      for index = 1, #gameState.players do
        list[index] = gameState.players[index]
      end
      table.sort(list, function(a, b)
        return tostring(a.UserId) < tostring(b.UserId)
      end)
      return list
    end,
    resolve_server_remote_event = function() return gameState.remote end,
    shallow_copy_hooks = function(hooks)
      local copy = {}
      for key, value in pairs(hooks or {}) do
        copy[key] = value
      end
      return copy
    end,
  }
end

local function load_server_runtime_module(gameObject, state)
  local stubs = { ["server.host.host_utils"] = make_runtime_host_utils(state) }
  local env = make_host_env(gameObject, {
    __stubs = stubs,
    DataStoreGetOptions = { New = function() return {} end },
    DataStoreSetOptions = { New = function() return {} end },
  })
  return load_host_module("server/host/runtime.lua", env), env
end

local function load_server_main(gameObject, state, options)
  local opts = options or {}
  local stubs = { ["server.host.host_utils"] = make_runtime_host_utils(state) }
  local env = make_host_env(gameObject, {
    __stubs = stubs,
    DataStoreGetOptions = { New = function() return {} end },
    DataStoreSetOptions = { New = function() return {} end },
  })
  local modulePaths = {
    "server.host.boot_context",
    "server.host.runtime",
    "server.host.bot_runner",
    "server.host.config_bridge",
    "server.host.telemetry_bridge",
    "server.host.shutdown_bridge",
    "server.host.commodity_bridge",
    "server.host.progression",
    "server.host.revival_flow",
    "server.host.history_rank_bridge",
    "server.host.social_bridge",
    "server.host.datastore_bridge",
  }
  for _, moduleName in ipairs(modulePaths) do
    local relative = moduleName:gsub("%.", "/") .. ".lua"
    stubs[moduleName] = load_host_module(relative, env)
  end
  if opts.testGateMode ~= nil then
    stubs["server.host.runtime"].DEFAULT_TEST_GATE_MODE = opts.testGateMode
  end
  stubs["server.host.ship_body"] = {
    create = function()
      return { hooks = {}, controller = {}, set_on_after_step = function() end }
    end,
  }
  stubs["server.host.projectile_cast"] = {
    new = function()
      return function() return {} end, function() return false end
    end,
  }
  stubs["server.host.route_tracker"] = {
    new = function()
      return {
        compose_hooks = function(_, hooks) return hooks end,
        handle_after_step = function() end,
      }
    end,
  }
  if type(opts.afterRuntimeStart) == "function" then
    local start = stubs["server.host.runtime"].start
    stubs["server.host.runtime"].start = function(...)
      local instance = start(...)
      opts.afterRuntimeStart(instance)
      return instance
    end
  end
  local main = load_host_module("server/main.lua", env)
  return main, env
end

describe("server/main 与 server.host.runtime (M4-B1 关测开关与版本握手接线)", function()
  it("启动上下文一次探测 RunService 三态与 World 时间，未知宿主绝不落正式作用域", function()
    local calls = { runService = 0, world = 0, time = 0 }
    local function make_boot_game(runService)
      local world = {
        GetServerTime = function()
          calls.time = calls.time + 1
          return 42
        end,
      }
      return {
        PlaceId = "place-boot",
        JobId = "job-boot",
        GetService = function(_, name)
          if name == "RunService" then
            calls.runService = calls.runService + 1
            return runService
          end
          if name == "World" then
            calls.world = calls.world + 1
            return world
          end
          return nil
        end,
        GenerateGUID = function() return "guid-boot" end,
      }
    end
    local boot_context = load_host_module(
      "server/host/boot_context.lua",
      make_host_env(nil)
    )

    local unknownCases = {
      { label = "缺失 RunService", runService = nil },
      {
        label = "IsStudio 抛错",
        runService = {
          IsStudio = function() error("studio_probe_failed") end,
        },
      },
      {
        label = "IsStudio 非布尔",
        runService = {
          IsStudio = function() return "studio" end,
        },
      },
    }
    assert.are.equal(3, #unknownCases)
    for _, case in ipairs(unknownCases) do
      calls.runService, calls.world, calls.time = 0, 0, 0
      local host = make_boot_game(case.runService)
      local context = with_global_game(host, function()
        return boot_context.probe(nil)
      end)
      assert.is_nil(context.isStudio, case.label)
      assert.are.equal("unknown", context.hostIdentity, case.label)
      assert.are.equal(42, context.initialServerTime, case.label)
      assert.are.equal(1, calls.runService, case.label)
      assert.are.equal(1, calls.world, case.label)
      assert.are.equal(1, calls.time, case.label)
      local trusted = assert(boot_context.trusted_identity(context), case.label)
      assert.are.equal("unknown", trusted.hostIdentity, case.label)
      assert.is_nil(trusted.isStudio, case.label)
      local scope = profile_schema.resolve_storage_scope({
        mode = "production",
        isStudio = context.isStudio,
        hostIdentity = context.hostIdentity,
      })
      assert.is_false(scope.production, case.label)
      assert.are.equal("server_test", scope.environment, case.label)
      assert.are.equal("m0_test", scope.testScope, case.label)
      assert.are.equal("host_identity_unknown", scope.reason, case.label)
      local gates = profile_schema.resolve_test_gates({
        mode = "test",
        isStudio = context.isStudio,
        hostIdentity = context.hostIdentity,
        storageScope = scope,
      })
      assert.is_false(gates.testEntriesEnabled, case.label)
      assert.is_false(gates.localBotEnabled, case.label)
      assert.are.equal("host_identity_unknown", gates.reason, case.label)
    end

    calls.runService, calls.world, calls.time = 0, 0, 0
    local serverHost = make_boot_game({
      IsStudio = function() return false end,
    })
    local serverContext = with_global_game(serverHost, function()
      return boot_context.probe(serverHost)
    end)
    assert.is_false(serverContext.isStudio)
    assert.are.equal("server", serverContext.hostIdentity)
    local trustedServer = assert(boot_context.trusted_identity(serverContext))
    assert.are.equal("server", trustedServer.hostIdentity)
    assert.is_false(trustedServer.isStudio)
    assert.are.equal(1, calls.runService)
    assert.are.equal(1, calls.world)
    assert.are.equal(1, calls.time)
    local productionScope = profile_schema.resolve_storage_scope({
      mode = "production",
      isStudio = serverContext.isStudio,
      hostIdentity = serverContext.hostIdentity,
    })
    assert.is_true(productionScope.production)
    assert.are.equal("production", productionScope.environment)
    assert.are.equal("production", productionScope.testScope)
    assert.are.equal("se_cannon100_m0_profiles", productionScope.dataStoreName)

    local studioHost = make_boot_game({
      IsStudio = function() return true end,
    })
    local studioContext = with_global_game(studioHost, function()
      return boot_context.probe(nil)
    end)
    assert.is_true(studioContext.isStudio)
    assert.are.equal("studio", studioContext.hostIdentity)
    local trustedStudio = assert(boot_context.trusted_identity(studioContext))
    assert.are.equal("studio", trustedStudio.hostIdentity)
    assert.is_true(trustedStudio.isStudio)
    local studioScope = profile_schema.resolve_storage_scope({
      mode = "production",
      isStudio = studioContext.isStudio,
      hostIdentity = studioContext.hostIdentity,
    })
    assert.is_false(studioScope.production)
    assert.are.equal("studio_test", studioScope.environment)
    assert.are.equal("m0_test", studioScope.testScope)
  end)

  it("datastore_bridge.new 直接调用即使传入 production 作用域，Studio/未知宿主也绝不打开正式桶并强制隔离", function()
    local hostCases = {
      { label = "Studio", isStudio = true },
      {
        label = "未知宿主 IsStudio 抛错",
        isStudioProbe = function()
          error("studio_probe_failed")
        end,
      },
      { label = "未知宿主缺少 RunService", omitRunService = true },
      {
        label = "未知宿主 IsStudio 非布尔",
        isStudioProbe = function()
          return "studio"
        end,
      },
    }
    for _, hostCase in ipairs(hostCases) do
      local gameObject, state = make_m4_host_game({
        isStudio = hostCase.isStudio == true,
        isStudioProbe = hostCase.isStudioProbe,
        omitRunService = hostCase.omitRunService,
      })
      local env = make_host_env(gameObject, {
        __stubs = { ["server.host.host_utils"] = make_minimal_host_utils() },
        DataStoreGetOptions = { New = function() return {} end },
        DataStoreSetOptions = { New = function() return {} end },
      })
      local datastore_bridge = load_host_module("server/host/datastore_bridge.lua", env)
      local configs = {
        { label = "testScope=production", testScope = "production" },
        { label = "environment=production", environment = "production" },
        {
          label = "完整 production storageScope",
          storageScope = {
            mode = "production",
            production = true,
            environment = "production",
            testScope = "production",
            dataStoreName = "se_cannon100_m0_profiles",
          },
        },
      }
      for _, config in ipairs(configs) do
        local bridge = datastore_bridge.new({
          game = gameObject,
          testScope = config.testScope,
          environment = config.environment,
          storageScope = config.storageScope,
        })
        local label = hostCase.label .. "/" .. config.label
        assert.is_false(bridge.storageScope.production, label)
        assert.is_not_nil(bridge.storageScope.reason, label)
        assert.is_nil(state.dataStoreOpened["se_cannon100_m0_profiles:production"], label)
        for key in pairs(state.dataStoreOpened) do
          assert.is_nil(tostring(key):match(":production$"), label)
        end
      end
      assert.is_true((state.dataStoreOpened["se_cannon100_m0_profiles:m0_test"] or 0) >= 1, hostCase.label)
    end
  end)

  it("boot_context 只登记真实探测结果，伪造/篡改上下文与缺失或空作用域都不能打开 production，确认 server 仍可开桶", function()
    local studioGame, studioState = make_m4_host_game({ isStudio = true })
    local env = make_host_env(nil, {
      __stubs = {},
      DataStoreGetOptions = { New = function() return {} end },
      DataStoreSetOptions = { New = function() return {} end },
    })
    local boot_context = load_host_module("server/host/boot_context.lua", env)
    env.__stubs["server.host.boot_context"] = boot_context
    local datastore_bridge = load_host_module("server/host/datastore_bridge.lua", env)
    local function opened_production(state)
      return state.dataStoreOpened["se_cannon100_m0_profiles:production"] or 0
    end
    local function assert_denied(handle, err, label)
      assert.is_nil(handle, label)
      assert.matches("production datastore access denied", err, label)
    end

    with_global_game(studioGame, function()
      local studioContext = boot_context.probe(studioGame)
      local trustedStudio = assert(boot_context.trusted_identity(studioContext))
      assert.are.equal("studio", trustedStudio.hostIdentity)
      assert.is_true(trustedStudio.isStudio)

      local selfReport = { hostIdentity = "server", isStudio = false }
      assert.is_nil(boot_context.trusted_identity(selfReport))
      local before = opened_production(studioState)
      local handle, err = datastore_bridge.open_se_datastore_handle(
        "se_cannon100_m0_profiles", "production", selfReport
      )
      assert_denied(handle, err, "普通表自报 server")
      assert.are.equal(before, opened_production(studioState))
      local spoofedBridge = datastore_bridge.new({
        game = studioGame,
        bootContext = selfReport,
        storageScope = {
          mode = "production",
          production = true,
          environment = "production",
          testScope = "production",
          dataStoreName = "se_cannon100_m0_profiles",
        },
      })
      assert.is_false(spoofedBridge.storageScope.production)
      assert.are.equal(before, opened_production(studioState))

      studioContext.hostIdentity = "server"
      studioContext.isStudio = false
      local tamperedTrusted = assert(boot_context.trusted_identity(studioContext))
      assert.are.equal("studio", tamperedTrusted.hostIdentity)
      assert.is_true(tamperedTrusted.isStudio)
      handle, err = datastore_bridge.open_se_datastore_handle(
        "se_cannon100_m0_profiles", "production", studioContext
      )
      assert_denied(handle, err, "篡改真实 studio 上下文")
      assert.matches("hostIdentity=studio", err)
      assert.are.equal(before, opened_production(studioState))
      datastore_bridge.new({
        game = studioGame,
        bootContext = studioContext,
        storageScope = {
          mode = "production",
          production = true,
          environment = "production",
          testScope = "production",
          dataStoreName = "se_cannon100_m0_profiles",
        },
      })
      assert.are.equal(before, opened_production(studioState))

      handle, err = datastore_bridge.open_se_datastore_handle(
        "se_cannon100_m0_profiles", "production", nil
      )
      assert_denied(handle, err, "缺失上下文")
      handle, err = datastore_bridge.open_se_datastore_handle(
        "se_cannon100_m0_profiles", nil, studioContext
      )
      assert_denied(handle, err, "nil testScope")
      handle, err = datastore_bridge.open_se_datastore_handle(
        "se_cannon100_m0_profiles", "", studioContext
      )
      assert_denied(handle, err, "空 testScope")
      handle, err = datastore_bridge.open_se_datastore_handle(
        "se_cannon100_m0_profiles", nil, nil
      )
      assert_denied(handle, err, "缺失上下文与 nil testScope")
      assert.are.equal(before, opened_production(studioState))

      local spoofBoot = {
        _isBootContext = true,
        hostIdentity = "server",
        isStudio = false,
      }
      assert.is_nil(boot_context.trusted_identity(spoofBoot))
      local resolvedUnknown = boot_context.resolve(spoofBoot)
      assert.are_not.equal(spoofBoot, resolvedUnknown)
      assert.are.equal("unknown", resolvedUnknown.hostIdentity)
      assert.is_nil(resolvedUnknown.isStudio)
      local resolvedStudio = boot_context.resolve(spoofBoot, studioGame)
      assert.are_not.equal(spoofBoot, resolvedStudio)
      assert.are.equal("studio", assert(boot_context.trusted_identity(resolvedStudio)).hostIdentity)
      handle, err = datastore_bridge.open_se_datastore_handle(
        "se_cannon100_m0_profiles", "production", spoofBoot
      )
      assert_denied(handle, err, "伪造 _isBootContext")
      assert.are.equal(before, opened_production(studioState))
    end)

    local serverGame, serverState = make_m4_host_game({ isStudio = false })
    with_global_game(serverGame, function()
      local serverContext = boot_context.probe(serverGame)
      local trustedServer = assert(boot_context.trusted_identity(serverContext))
      assert.are.equal("server", trustedServer.hostIdentity)
      assert.is_false(trustedServer.isStudio)
      local serverBefore = opened_production(serverState)
      local serverHandle = assert(datastore_bridge.open_se_datastore_handle(
        "se_cannon100_m0_profiles", "production", serverContext
      ))
      assert.is_true(serverHandle.capabilities.persistent)
      assert.are.equal(serverBefore + 1, opened_production(serverState))
      local serverBridge = datastore_bridge.new({
        game = serverGame,
        bootContext = serverContext,
        storageScope = {
          mode = "production",
          production = true,
          environment = "production",
          testScope = "production",
          dataStoreName = "se_cannon100_m0_profiles",
        },
      })
      assert.is_true(serverBridge.storageScope.production)
      assert.are.equal(serverBefore + 2, opened_production(serverState))
    end)
  end)

  it("绑定宿主之外的注入对象自报 server 不获信任：不登记身份、不开 production、runtime 机器人不可用", function()
    local studioHost = make_m4_host_game({ isStudio = true })
    local injectedHost, injectedState = make_m4_host_game({ isStudio = false })
    local env = make_host_env(nil, {
      __stubs = {},
      DataStoreGetOptions = { New = function() return {} end },
      DataStoreSetOptions = { New = function() return {} end },
    })
    local boot_context = load_host_module("server/host/boot_context.lua", env)
    env.__stubs["server.host.boot_context"] = boot_context
    local datastore_bridge = load_host_module("server/host/datastore_bridge.lua", env)
    local runtimeEnv = make_host_env(nil, {
      __stubs = {
        ["server.host.boot_context"] = boot_context,
        ["server.host.host_utils"] = make_runtime_host_utils(injectedState),
      },
    })
    local runtimeModule = load_host_module("server/host/runtime.lua", runtimeEnv)
    local function total_data_store_opens(state)
      local count = 0
      for _, value in pairs(state.dataStoreOpened or {}) do
        count = count + value
      end
      return count
    end
    local function opened_production(state)
      return state.dataStoreOpened["se_cannon100_m0_profiles:production"] or 0
    end

    with_global_game(studioHost, function()
      local studioContext = boot_context.probe(nil)
      local trustedStudio = assert(boot_context.trusted_identity(studioContext))
      assert.are.equal("studio", trustedStudio.hostIdentity)
      assert.is_true(trustedStudio.isStudio)

      local injectedCtx = boot_context.probe(injectedHost)
      assert.are.equal("server", injectedCtx.hostIdentity)
      assert.is_false(injectedCtx.isStudio)
      assert.is_nil(boot_context.trusted_identity(injectedCtx))
      assert.is_nil(boot_context.trusted_identity(boot_context.resolve(nil, injectedHost)))

      local injectedOpensBefore = total_data_store_opens(injectedState)
      local handle, err = datastore_bridge.open_se_datastore_handle(
        "se_cannon100_m0_profiles", "production", injectedCtx
      )
      assert.is_nil(handle)
      assert.matches("production datastore access denied", err)
      assert.are.equal(injectedOpensBefore, total_data_store_opens(injectedState))
      assert.are.equal(0, total_data_store_opens(injectedState))

      local substitutedBridge = datastore_bridge.new({
        game = injectedHost,
        storageScope = {
          mode = "production",
          production = true,
          environment = "production",
          testScope = "production",
          dataStoreName = "se_cannon100_m0_profiles",
        },
      })
      assert.is_false(substitutedBridge.storageScope.production)
      assert.are.equal(0, opened_production(injectedState))

      local isolatedScope = {
        mode = "test",
        production = false,
        environment = "studio_test",
        testScope = "m0_test",
        dataStoreName = "se_cannon100_m0_profiles",
      }
      local runtimeInstance = runtimeModule.start({
        bootContext = injectedCtx,
        testGateMode = "test",
        storageScope = isolatedScope,
        requireReleaseHandshake = false,
      })
      assert.are.equal("unknown", runtimeInstance.bootContext.hostIdentity)
      assert.is_nil(runtimeInstance.bootContext.isStudio)
      assert.is_nil(boot_context.trusted_identity(runtimeInstance.bootContext))
      assert.is_false(runtimeInstance.testGates.localBotEnabled)
      assert.are.equal("host_identity_unknown", runtimeInstance.testGates.reason)
      local botResult = runtimeInstance:register_bot({ accountKey = "bot_injected" })
      assert.are.equal("rejected", botResult.action)
      assert.are.equal("host_identity_unknown", botResult.reason)
      local resolvedScope = runtimeModule.resolve_storage_scope({
        mode = "production",
        isStudio = runtimeInstance.bootContext.isStudio,
        hostIdentity = runtimeInstance.bootContext.hostIdentity,
      })
      assert.is_false(resolvedScope.production)
      assert.are.equal("host_identity_unknown", resolvedScope.reason)
    end)
  end)

  it("__eq 重载对象不能冒充绑定宿主：probe 不登记、resolve 不重探测、production 开桶为 0 且机器人不可用", function()
    local studioHost, studioState = make_m4_host_game({ isStudio = true })
    local impostorHost, impostorState = make_m4_host_game({ isStudio = false })
    local env = make_host_env(nil, {
      __stubs = {},
      DataStoreGetOptions = { New = function() return {} end },
      DataStoreSetOptions = { New = function() return {} end },
    })
    local boot_context = load_host_module("server/host/boot_context.lua", env)
    env.__stubs["server.host.boot_context"] = boot_context
    local datastore_bridge = load_host_module("server/host/datastore_bridge.lua", env)
    local runtimeEnv = make_host_env(nil, {
      __stubs = {
        ["server.host.boot_context"] = boot_context,
        ["server.host.host_utils"] = make_runtime_host_utils(impostorState),
      },
    })
    local runtimeModule = load_host_module("server/host/runtime.lua", runtimeEnv)
    local getServiceCalls = 0
    local originalGetService = impostorHost.GetService
    function impostorHost:GetService(name)
      getServiceCalls = getServiceCalls + 1
      return originalGetService(self, name)
    end
    setmetatable(impostorHost, { __eq = function() return true end })
    local function openedProduction(state)
      return state.dataStoreOpened["se_cannon100_m0_profiles:production"] or 0
    end
    local function total_data_store_opens(state)
      local count = 0
      for _, value in pairs(state.dataStoreOpened or {}) do
        count = count + value
      end
      return count
    end

    with_global_game(studioHost, function()
      assert.is_true(impostorHost == studioHost)
      assert.is_false(rawequal(impostorHost, studioHost))
      local studioContext = boot_context.probe(studioHost)
      local trustedStudio = assert(boot_context.trusted_identity(studioContext))
      assert.are.equal("studio", trustedStudio.hostIdentity)
      assert.is_true(trustedStudio.isStudio)

      local impostorContext = boot_context.probe(impostorHost)
      assert.are.equal("server", impostorContext.hostIdentity)
      assert.is_false(impostorContext.isStudio)
      assert.is_nil(boot_context.trusted_identity(impostorContext))

      local studioBefore = openedProduction(studioState)
      local impostorBefore = total_data_store_opens(impostorState)
      assert.are.equal(0, impostorBefore)
      local handle, err = datastore_bridge.open_se_datastore_handle(
        "se_cannon100_m0_profiles", "production", impostorContext
      )
      assert.is_nil(handle)
      assert.matches("production datastore access denied", err)
      assert.are.equal(impostorBefore, total_data_store_opens(impostorState))
      local impostorBridge = datastore_bridge.new({
        game = impostorHost,
        bootContext = impostorContext,
        storageScope = {
          mode = "production",
          production = true,
          environment = "production",
          testScope = "production",
          dataStoreName = "se_cannon100_m0_profiles",
        },
      })
      assert.is_false(impostorBridge.storageScope.production)
      assert.are.equal(0, openedProduction(impostorState))
      assert.are.equal(studioBefore, openedProduction(studioState))

      getServiceCalls = 0
      local resolved = boot_context.resolve({
        _isBootContext = true,
        hostIdentity = "server",
        isStudio = false,
      }, impostorHost)
      assert.are.equal(0, getServiceCalls)
      assert.are.equal("unknown", resolved.hostIdentity)
      assert.is_nil(resolved.isStudio)
      assert.is_nil(boot_context.trusted_identity(resolved))
      local resolvedNil = boot_context.resolve(nil, impostorHost)
      assert.are.equal("unknown", resolvedNil.hostIdentity)
      assert.is_nil(boot_context.trusted_identity(resolvedNil))

      local runtimeInstance = runtimeModule.start({
        bootContext = impostorContext,
        testGateMode = "test",
        storageScope = {
          mode = "test",
          production = false,
          environment = "studio_test",
          testScope = "m0_test",
          dataStoreName = "se_cannon100_m0_profiles",
        },
        requireReleaseHandshake = false,
      })
      assert.are.equal("unknown", runtimeInstance.bootContext.hostIdentity)
      assert.is_nil(boot_context.trusted_identity(runtimeInstance.bootContext))
      assert.is_false(runtimeInstance.testGates.localBotEnabled)
      assert.are.equal("host_identity_unknown", runtimeInstance.testGates.reason)
      local botResult = runtimeInstance:register_bot({ accountKey = "bot_impostor" })
      assert.are.equal("rejected", botResult.action)
      assert.are.equal("host_identity_unknown", botResult.reason)
    end)
  end)

  it("SE 1.0.43 无 rawequal 沙箱：table、userdata 与自定义引擎类型宿主均零抛错且防 __eq 伪造", function()
    local function make_stripped_sandbox_env(gameObject, extra)
      local stripped = { rawequal = true, rawget = true, rawset = true }
      local env = {
        game = gameObject,
        print = function() end,
        Vector3 = { New = function(x, y, z) return { x = x or 0, y = y or 0, z = z or 0 } end },
        CFrame = { New = function() return {} end },
      }
      for key, value in pairs(extra or {}) do
        env[key] = value
      end
      setmetatable(env, {
        __index = function(_, key)
          if stripped[key] then
            return nil
          end
          return _G[key]
        end,
      })
      local lazyBootContext = nil
      env.require = function(name)
        if env.__stubs and env.__stubs[name] ~= nil then
          return env.__stubs[name]
        end
        if name == "server.host.boot_context" then
          if lazyBootContext == nil then
            lazyBootContext = assert(loadfile("server/host/boot_context.lua", "t", env))()
          end
          return lazyBootContext
        end
        return require(name)
      end
      return env
    end

    local function make_userdata_host(isStudio, extraMeta)
      local ud = assert(io.tmpfile())
      ud:close()
      local backing, state = make_m4_host_game({ isStudio = isStudio })
      local mt = {
        __index = function(_, key)
          local value = backing[key]
          if type(value) == "function" then
            return function(_, ...)
              return value(backing, ...)
            end
          end
          return value
        end,
      }
      for key, value in pairs(extraMeta or {}) do
        mt[key] = value
      end
      debug.setmetatable(ud, mt)
      return ud, state
    end

    -- 1. 普通 table 宿主（附加只读 __newindex 验证同一性探测零污染）+ __eq 伪造表防伪负例
    local studioTableHost, studioTableState = make_m4_host_game({ isStudio = true })
    setmetatable(studioTableHost, {
      __newindex = function()
        error("host_table_must_not_be_mutated")
      end,
    })
    local impostorTableHost, impostorTableState = make_m4_host_game({ isStudio = false })
    setmetatable(impostorTableHost, {
      __eq = function() return true end,
      __metatable = "locked",
    })
    local boomTableHost = make_m4_host_game({ isStudio = false })
    setmetatable(boomTableHost, {
      __eq = function() error("eq_should_never_be_called") end,
    })

    local tableEnv = make_stripped_sandbox_env(nil, {
      __stubs = {},
      DataStoreGetOptions = { New = function() return {} end },
      DataStoreSetOptions = { New = function() return {} end },
    })
    assert.is_nil(tableEnv.rawequal)
    assert.is_nil(tableEnv.rawget)
    assert.is_nil(tableEnv.rawset)
    local tableBoot = load_host_module("server/host/boot_context.lua", tableEnv)
    tableEnv.__stubs["server.host.boot_context"] = tableBoot
    local tableBridge = load_host_module("server/host/datastore_bridge.lua", tableEnv)

    with_global_game(studioTableHost, function()
      assert.is_true(impostorTableHost == studioTableHost)

      local probedNil = tableBoot.probe(nil)
      local trustedNil = assert(tableBoot.trusted_identity(probedNil))
      assert.are.equal("studio", trustedNil.hostIdentity)
      assert.is_true(trustedNil.isStudio)

      local probedDirect = tableBoot.probe(studioTableHost)
      local trustedDirect = assert(tableBoot.trusted_identity(probedDirect))
      assert.are.equal("studio", trustedDirect.hostIdentity)

      local resolvedReal = tableBoot.resolve({ _isBootContext = true, hostIdentity = "server" }, studioTableHost)
      local trustedResolved = assert(tableBoot.trusted_identity(resolvedReal))
      assert.are.equal("studio", trustedResolved.hostIdentity)

      local impostorCtx = tableBoot.probe(impostorTableHost)
      assert.is_nil(tableBoot.trusted_identity(impostorCtx))
      local resolvedImpostor = tableBoot.resolve({ _isBootContext = true, hostIdentity = "server" }, impostorTableHost)
      assert.are.equal("unknown", resolvedImpostor.hostIdentity)
      assert.are.equal("host_identity_untrusted", resolvedImpostor.hostReason)
      assert.is_nil(tableBoot.trusted_identity(resolvedImpostor))
      local resolvedImpostorNil = tableBoot.resolve(nil, impostorTableHost)
      assert.are.equal("unknown", resolvedImpostorNil.hostIdentity)
      assert.are.equal("host_identity_untrusted", resolvedImpostorNil.hostReason)
      assert.is_nil(tableBoot.trusted_identity(resolvedImpostorNil))

      local boomCtx = tableBoot.probe(boomTableHost)
      assert.is_nil(tableBoot.trusted_identity(boomCtx))

      local handle, err = tableBridge.open_se_datastore_handle(
        "se_cannon100_m0_profiles", "production", impostorCtx
      )
      assert.is_nil(handle)
      assert.matches("production datastore access denied", err)
      assert.are.equal(0, studioTableState.dataStoreOpened["se_cannon100_m0_profiles:production"] or 0)
      assert.are.equal(0, impostorTableState.dataStoreOpened["se_cannon100_m0_profiles:production"] or 0)
    end)

    -- 2. 真实引擎 userdata 宿主桩 + 伪造 __eq table 与伪造 __eq userdata 负例
    local serverUdHost = make_userdata_host(false)
    local impostorUdHost = make_userdata_host(true, {
      __eq = function() return true end,
    })
    assert.are.equal("userdata", type(serverUdHost))
    assert.are.equal("userdata", type(impostorUdHost))
    assert.is_true(impostorUdHost == serverUdHost)

    local udEnv = make_stripped_sandbox_env(serverUdHost)
    assert.is_nil(udEnv.rawequal)
    local udBoot = load_host_module("server/host/boot_context.lua", udEnv)

    local udProbed = udBoot.probe(serverUdHost)
    local udTrusted = assert(udBoot.trusted_identity(udProbed))
    assert.are.equal("server", udTrusted.hostIdentity)
    assert.is_false(udTrusted.isStudio)

    local udResolved = udBoot.resolve({ _isBootContext = true, hostIdentity = "studio" }, serverUdHost)
    local udResolvedTrusted = assert(udBoot.trusted_identity(udResolved))
    assert.are.equal("server", udResolvedTrusted.hostIdentity)

    local udImpostorCtx = udBoot.probe(impostorUdHost)
    assert.is_nil(udBoot.trusted_identity(udImpostorCtx))
    local udImpostorResolved = udBoot.resolve(nil, impostorUdHost)
    assert.are.equal("host_identity_untrusted", udImpostorResolved.hostReason)
    assert.is_nil(udBoot.trusted_identity(udImpostorResolved))

    local tableAgainstUdResolved = udBoot.resolve(nil, impostorTableHost)
    assert.are.equal("host_identity_untrusted", tableAgainstUdResolved.hostReason)
    assert.is_nil(udBoot.trusted_identity(tableAgainstUdResolved))

    -- 3. SE 引擎自定义类型名代理（type(host) 返回非 table/userdata 的自定义类型字符串）
    local customHost = make_m4_host_game({ isStudio = false })
    local otherCustomHost = make_m4_host_game({ isStudio = true })
    setmetatable(otherCustomHost, { __eq = function() return true end })
    local customEnv = make_stripped_sandbox_env(customHost, {
      type = function(value)
        if rawequal(value, customHost) or rawequal(value, otherCustomHost) then
          return "Game"
        end
        return type(value)
      end,
    })
    assert.is_nil(customEnv.rawequal)
    local customBoot = load_host_module("server/host/boot_context.lua", customEnv)

    local customProbed = customBoot.probe(customHost)
    local customTrusted = assert(customBoot.trusted_identity(customProbed))
    assert.are.equal("server", customTrusted.hostIdentity)
    assert.is_false(customTrusted.isStudio)

    local otherCustomResolved = customBoot.resolve(nil, otherCustomHost)
    assert.are.equal("host_identity_untrusted", otherCustomResolved.hostReason)
    assert.is_nil(customBoot.trusted_identity(otherCustomResolved))

    -- 4. 当全局 rawequal 可用时优先调用 rawequal
    local rawEqualCalls = 0
    local normalHost = make_m4_host_game({ isStudio = true })
    local trackedEnv = make_host_env(normalHost, {
      rawequal = function(a, b)
        rawEqualCalls = rawEqualCalls + 1
        return rawequal(a, b)
      end,
    })
    local trackedBoot = load_host_module("server/host/boot_context.lua", trackedEnv)
    local trackedProbed = trackedBoot.probe(normalHost)
    assert.are.equal("studio", assert(trackedBoot.trusted_identity(trackedProbed)).hostIdentity)
    local trackedResolved = trackedBoot.resolve({ _isBootContext = true }, normalHost)
    assert.are.equal("studio", assert(trackedBoot.trusted_identity(trackedResolved)).hostIdentity)
    assert.is_true(rawEqualCalls >= 2)
  end)

  it("三态负例经真实 server/main 组合入口：只探测一次宿主身份、不崩、不落正式档且机器人不可达", function()
    local probeCalls = 0
    local cases = {
      {
        label = "IsStudio 抛错",
        opts = {
          isStudioProbe = function()
            probeCalls = probeCalls + 1
            error("studio_probe_failed")
          end,
        },
        expectedProbeCalls = 1,
      },
      { label = "RunService 缺失", opts = { omitRunService = true }, expectedProbeCalls = 0 },
      {
        label = "IsStudio 非布尔",
        opts = {
          isStudioProbe = function()
            probeCalls = probeCalls + 1
            return "studio"
          end,
        },
        expectedProbeCalls = 1,
      },
    }
    for _, case in ipairs(cases) do
      probeCalls = 0
      local gameObject, state = make_m4_host_game(case.opts)
      local main = load_server_main(gameObject, state)
      assert.are.equal(case.expectedProbeCalls, probeCalls, case.label)
      assert.are.equal("unknown", main.runtime.bootContext.hostIdentity, case.label)
      assert.is_false(main.storageScope.production, case.label)
      assert.is_nil(state.dataStoreOpened["se_cannon100_m0_profiles:production"], case.label)
      assert.is_false(main.botRunner.enabled, case.label)
      assert.are.equal("rejected", main.runtime:register_bot({ accountKey = "bot_unknown" }).action, case.label)
      assert.are.equal(1, state.bindToCloseRegistrations, case.label)
    end
  end)

  it("DataStore options 构造器端口契约：缺构造器不冒充持久化，存在时逐项校验 UseCache/WithKeyInfo", function()
    local dataStoreCalls = 0
    local seenGetOpts, seenSetOpts, openedScope = nil, nil, nil
    local fakeDataStore = {
      GetAsync = function(_, _key, options)
        seenGetOpts = options
        return nil
      end,
      UpdateAsync = function(_, _key, transform)
        local nextValue, setOptions = transform(nil, { keyInfo = true })
        seenSetOpts = setOptions
        return nextValue
      end,
    }
    local fakeService = {
      GetDataStore = function(_, _name, scope)
        dataStoreCalls = dataStoreCalls + 1
        openedScope = scope
        return fakeDataStore
      end,
    }
    local gameObject = {
      GetService = function(_, name)
        if name == "DataStoreService" then return fakeService end
        return nil
      end,
    }
    local getConstructed, setConstructed = 0, 0
    local env = make_host_env(gameObject, {
      DataStoreGetOptions = {
        New = function()
          getConstructed = getConstructed + 1
          return {}
        end,
      },
      DataStoreSetOptions = {
        New = function()
          setConstructed = setConstructed + 1
          return {}
        end,
      },
    })
    local datastore_bridge = load_host_module("server/host/datastore_bridge.lua", env)
    local handle = assert(datastore_bridge.open_se_datastore_handle("se_cannon100_m0_profiles", "m0_test"))
    assert.is_true(handle.capabilities.persistent)
    handle.get("account-key", { UseCache = true, WithKeyInfo = false })
    assert.are.equal(1, getConstructed)
    assert.is_true(seenGetOpts.UseCache)
    assert.is_false(seenGetOpts.WithKeyInfo)
    handle.get("account-key")
    assert.are.equal(2, getConstructed)
    assert.is_false(seenGetOpts.UseCache)
    assert.is_true(seenGetOpts.WithKeyInfo)
    handle.update("account-key", function()
      return { ok = true }
    end)
    assert.are.equal(1, setConstructed)
    assert.is_true(seenSetOpts.WithKeyInfo)
    assert.are.equal("m0_test", openedScope)

    local callsBeforeMissing = dataStoreCalls
    local missingEnv = make_host_env(gameObject, {
      DataStoreGetOptions = false,
      DataStoreSetOptions = false,
    })
    local missingModule = load_host_module("server/host/datastore_bridge.lua", missingEnv)
    local missingHandle, missingErr = missingModule.open_se_datastore_handle("se_cannon100_m0_profiles", "m0_test")
    assert.is_nil(missingHandle)
    assert.matches("DataStoreGetOptions constructor unavailable", missingErr)
    local fallbackBridge = missingModule.new({
      game = gameObject,
      storageScope = {
        production = false,
        environment = "server_test",
        testScope = "m0_test",
        dataStoreName = "se_cannon100_m0_profiles",
      },
    })
    assert.is_false(fallbackBridge.store.persistent)
    assert.are.equal(callsBeforeMissing, dataStoreCalls)
  end)

  it("低层开桶边界按宿主三态与最终作用域校验：Studio/unknown 即使直传 production 也绝不调用 GetDataStore", function()
    local function load_direct(gameObject, bootContextModule)
      local stubs = {}
      if bootContextModule ~= nil then
        stubs["server.host.boot_context"] = bootContextModule
      end
      local env = make_host_env(gameObject, {
        __stubs = stubs,
        DataStoreGetOptions = { New = function() return {} end },
        DataStoreSetOptions = { New = function() return {} end },
      })
      return load_host_module("server/host/datastore_bridge.lua", env)
    end
    local function opened_production(state)
      return state.dataStoreOpened["se_cannon100_m0_profiles:production"] or 0
    end

    local studioGame, studioState = make_m4_host_game({ isStudio = true })
    local studioMain, studioEnv = load_server_main(studioGame, studioState)
    local studioContext = studioMain.profileBridge.bootContext
    assert.are.equal("studio", studioContext.hostIdentity)
    assert.is_true(studioContext.isStudio)
    local studioCallsBefore = opened_production(studioState)
    local studioHandle, studioErr = load_direct(
      studioGame,
      studioEnv.__stubs["server.host.boot_context"]
    ).open_se_datastore_handle(
      "se_cannon100_m0_profiles",
      "production",
      studioContext
    )
    assert.is_nil(studioHandle)
    assert.matches("production datastore access denied", studioErr)
    assert.matches("hostIdentity=studio", studioErr)
    assert.are.equal(studioCallsBefore, opened_production(studioState))

    local unknownGame, unknownState = make_m4_host_game({ omitRunService = true })
    local unknownMain, unknownEnv = load_server_main(unknownGame, unknownState)
    local unknownContext = unknownMain.profileBridge.bootContext
    assert.are.equal("unknown", unknownContext.hostIdentity)
    assert.is_nil(unknownContext.isStudio)
    local unknownCallsBefore = opened_production(unknownState)
    local unknownHandle, unknownErr = load_direct(
      unknownGame,
      unknownEnv.__stubs["server.host.boot_context"]
    ).open_se_datastore_handle(
      "se_cannon100_m0_profiles",
      "production",
      unknownContext
    )
    assert.is_nil(unknownHandle)
    assert.matches("production datastore access denied", unknownErr)
    assert.matches("hostIdentity=unknown", unknownErr)
    assert.are.equal(unknownCallsBefore, opened_production(unknownState))

    local serverGame, serverState = make_m4_host_game({ isStudio = false })
    local serverMain, serverEnv = load_server_main(serverGame, serverState)
    local serverContext = serverMain.profileBridge.bootContext
    assert.are.equal("server", serverContext.hostIdentity)
    assert.is_false(serverContext.isStudio)
    local serverCallsBefore = opened_production(serverState)
    local serverHandle = assert(load_direct(
      serverGame,
      serverEnv.__stubs["server.host.boot_context"]
    ).open_se_datastore_handle(
      "se_cannon100_m0_profiles",
      "production",
      serverContext
    ))
    assert.is_true(serverHandle.capabilities.persistent)
    assert.are.equal(serverCallsBefore + 1, opened_production(serverState))
  end)

  it("runtime 开始收包前已安装埋点与关服钩子，启动窗口合法首包立即入队且观察日志默认关闭", function()
    local gameObject, state = make_m4_host_game({ isStudio = false })
    local main = load_server_main(gameObject, state, {
      afterRuntimeStart = function()
        local player = add_m4_player(state, "8100", "startup")
        state.playersService.PlayerAdded:emit(player)
        local request = protocol.build_sync_request("req-startup-window")
        request.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
        state.remote.OnServerEvent:emit(player, request)
      end,
    })
    local session = assert(main.runtime.registry.sessionsByAccount["8100"])
    assert.are.equal(constants.RECOVERY_STATUS.READY, session.recoveryStatus)
    assert.is_true(main.telemetryBridge:get_queue_stats().queuedPlayerEvents > 0)
    assert.is_false(main.runtime.autoAimLogEnabled)
  end)

  it("server/main 挂接失败如实暴露 startupHealth，onStop 幂等统一释放 Config/Log/关服监听", function()
    local gameObject, state = make_m4_host_game({ isStudio = false })
    gameObject.BindToClose = nil
    local main = load_server_main(gameObject, state)
    assert.is_false(main.startupHealth.ok)
    assert.is_false(main.startupHealth.shutdownBound)
    assert.are.same({ "bind_to_close_unavailable" }, main.startupHealth.reasons)
    assert.is_false(main.shutdownAttach.ok)
    assert.are.equal(1, state.logService.MessageOut:listener_count())
    assert.is_false(main.telemetryBridge.disposed)
    assert.is_false(main.configBridge.disposed)

    main.runtime:stop()
    main.runtime:stop()
    assert.is_true(main.telemetryBridge.disposed)
    assert.is_true(main.configBridge.disposed)
    assert.are.equal(0, state.logService.MessageOut:listener_count())
    assert.is_nil(main.profileBridge.closeReportListener)
    assert.is_nil(main.profileBridge.closeRestartListener)
    state.logService:Error("after release")
    assert.are.equal(0, main.telemetryBridge:get_log_stats().totalCaptured)

    local secondGame, secondState = make_m4_host_game({ isStudio = false })
    secondGame.ServerRestartScheduled = nil
    local secondMain = load_server_main(secondGame, secondState)
    assert.is_true(secondMain.startupHealth.ok)
    assert.is_true(secondMain.startupHealth.shutdownBound)
    assert.is_false(secondMain.startupHealth.restartBound)
    assert.are.same({ "restart_signal_unavailable" }, secondMain.startupHealth.reasons)

    local thirdGame, thirdState = make_m4_host_game({ isStudio = false })
    thirdGame.BindToClose = nil
    thirdGame.ServerRestartScheduled = nil
    local thirdMain = load_server_main(thirdGame, thirdState)
    assert.is_false(thirdMain.startupHealth.ok)
    assert.is_false(thirdMain.startupHealth.shutdownBound)
    assert.is_false(thirdMain.startupHealth.restartBound)
    assert.are.same({
      "bind_to_close_unavailable",
      "restart_signal_unavailable",
    }, thirdMain.startupHealth.reasons)
    assert.is_false(thirdMain.shutdownAttach.ok)
    assert.is_false(thirdMain.shutdownAttach.restartBound)
  end)

  it("L4 关服生命周期统一编排跨桥释放顺序且幂等，server/main 不再承载健康与释放策略", function()
    local gameObject = make_shutdown_game()
    local shutdown_bridge = load_host_module("server/host/shutdown_bridge.lua", make_host_env(gameObject))
    local calls = {}
    local hooks = {
      onStop = function()
        calls[#calls + 1] = "base_on_stop"
      end,
    }
    local lifecycle = shutdown_bridge.install_lifecycle(hooks, {
      telemetryBridge = {
        flush_pending = function() calls[#calls + 1] = "telemetry.flush_pending" end,
        dispose = function() calls[#calls + 1] = "telemetry.dispose" end,
      },
      configBridge = {
        dispose = function() calls[#calls + 1] = "config.dispose" end,
      },
      shutdownBridge = {
        release = function() calls[#calls + 1] = "shutdown.release" end,
      },
    })
    assert.is_false(lifecycle.is_released())
    hooks.onStop("runtime-instance")
    hooks.onStop("runtime-instance")
    hooks.onStop("runtime-instance")
    assert.is_true(lifecycle.is_released())
    assert.are.same({
      "telemetry.flush_pending",
      "telemetry.dispose",
      "config.dispose",
      "shutdown.release",
      "base_on_stop",
    }, calls)

    local fs_fixture = require("tests.support.fs_fixture")
    local source = assert(fs_fixture.slurp(fs_fixture.repo_root() .. "/server/main.lua"))
    assert.is_nil(source:find("runtimeReleased", 1, true))
    assert.is_nil(source:find("shutdownAttach.ok", 1, true))
    assert.is_nil(source:find("startupHealth.reasons", 1, true))
    assert.is_nil(source:find("telemetryBridge:flush_pending", 1, true))
    assert.is_nil(source:find("shutdownBridge:release", 1, true))
  end)

  it("正式服务器默认发布模式：正式存档作用域生效、机器人/故障注入/观察模式全部不可达", function()
    local gameObject, state = make_m4_host_game({ isStudio = false })
    local main = load_server_main(gameObject, state)
    assert.are.equal("server", main.side)
    assert.are.equal("server", main.banner.side)
    assert.are.equal(constants.BUILD_TAG, main.banner.buildTag)
    assert.are.equal(constants.PROTOCOL_VERSION, main.banner.protocolVersion)
    assert.are.equal(release_manifest.fingerprint(), main.banner.releaseFingerprint)
    assert.are.equal(main.releaseHandshake, main.banner.releaseHandshake)
    assert.are.equal("server", main.releaseHandshake.side)
    assert.is_true(release_manifest.verify_banner_fields(main.banner).ok)

    assert.is_true(main.storageScope.production)
    assert.are.equal("production", main.storageScope.environment)
    assert.are.equal("production", main.storageScope.testScope)
    assert.is_true((state.dataStoreOpened["se_cannon100_m0_profiles:production"] or 0) >= 1)
    assert.is_nil(state.dataStoreOpened["se_cannon100_m0_profiles:m0_test"])

    assert.are.equal("production", main.testGates.mode)
    assert.is_false(main.testGates.testEntriesEnabled)
    assert.is_false(main.testGates.localBotEnabled)
    assert.is_nil(main.testGates.faultInjectionEnabled)
    assert.is_nil(main.testGates.observerModeEnabled)
    assert.is_nil(main.testGates.legacyTestGatesOptIn)
    assert.are.equal("test_mode_disabled", main.testGates.reason)

    assert.is_false(main.botRunner.enabled)
    assert.are.equal("not_studio", main.botRunner.gateReason)
    local botResult = main.runtime:register_bot({ accountKey = "bot_probe", playerId = "bot_probe" })
    assert.are.equal("rejected", botResult.action)
    assert.are.equal("not_studio", botResult.reason)
    assert.are.equal(nil, main.runtime.registry.sessionsByAccount["bot_probe"])

    assert.is_nil(main.runtime.register_fault_injector)
    assert.is_nil(main.runtime.set_observer_mode)
    assert.is_nil(main.runtime.faultInjectors)
    assert.is_nil(main.runtime.observerMode)
    assert.is_false(main.runtime.autoAimLogEnabled)
    assert.is_nil(main.runtime.observerOptions)

    assert.are.equal(state.configService, main.configBridge.configService)
    assert.is_true(main.configBridge.lastLoad.ok)
    assert.are.equal(2.0, main.configBridge:get_value("syncRetryIntervalSeconds"))
    assert.are.equal(state.logService, main.telemetryBridge.logService)
    state.logService:Error("bridge smoke")
    assert.are.equal(1, main.telemetryBridge:get_log_stats().totalCaptured)
    assert.are.equal("delegated", main.shutdownBridge.mode)
    assert.are.equal("datastore_bridge", main.shutdownBridge.attachResult.bindToCloseOwner)
    assert.are.equal(1, state.bindToCloseRegistrations)

    state.restartSignal:emit(500, "restart", { reason = "release" })
    assert.is_not_nil(main.shutdownBridge.lastReport)
    assert.is_true(main.shutdownBridge.restartScheduled)
    assert.are.equal("restart", main.shutdownBridge.restartInfo.closeReason)
    assert.are.equal(1, #state.bindToCloseCallbacks)
  end)

  it("Studio 默认模式同样强制关测，存档作用域仍隔离在测试档不写正式档", function()
    local gameObject, state = make_m4_host_game({ isStudio = true })
    local main = load_server_main(gameObject, state)
    assert.is_false(main.storageScope.production)
    assert.are.equal("studio_test", main.storageScope.environment)
    assert.are.equal("m0_test", main.storageScope.testScope)
    assert.is_true((state.dataStoreOpened["se_cannon100_m0_profiles:m0_test"] or 0) >= 1)
    assert.is_nil(state.dataStoreOpened["se_cannon100_m0_profiles:production"])
    assert.are.equal("production", main.testGates.mode)
    assert.is_false(main.botRunner.enabled)
    assert.are.equal("test_disabled", main.botRunner.gateReason)
    assert.are.equal("test_mode_disabled", main.runtime:register_bot({ accountKey = "bot_studio" }).reason)
    assert.is_nil(main.runtime.register_fault_injector)
    assert.is_nil(main.runtime.set_observer_mode)
  end)

  it("显式 test 模式且 Studio 隔离作用域下三类入口可达，正式作用域下即使 test 模式也拒绝", function()
    local gameObject, state = make_m4_host_game({ isStudio = true })
    local runtimeModule, env = load_server_runtime_module(gameObject, state)
    local isolatedScope = {
      production = false, environment = "studio_test", testScope = "m0_test",
      dataStoreName = "se_cannon100_m0_profiles",
    }
    local openGates = profile_schema.resolve_test_gates({
      mode = "test",
      isStudio = true,
      storageScope = isolatedScope,
    })
    local instance = runtimeModule.start({
      testGates = openGates,
      storageScope = isolatedScope,
      requireReleaseHandshake = false,
    })
    assert.is_true(instance.testGates.localBotEnabled)
    assert.is_nil(instance.testGates.faultInjectionEnabled)
    assert.is_nil(instance.testGates.observerModeEnabled)
    assert.is_nil(instance.testGates.legacyTestGatesOptIn)
    assert.is_nil(instance.register_fault_injector)
    assert.is_nil(instance.set_observer_mode)
    local botResult = instance:register_bot({
      accountKey = "bot_open", playerId = "bot_open", displayName = "probe_bot",
    })
    assert.are.equal("spawned", botResult.action)
    assert.is_not_nil(botResult.session)
    assert.are.equal("local_bot", botResult.session.actorKind)
    assert.are.equal("bot_open", botResult.session.accountKey)
    assert.are.equal("function", type(env.require))

    local productionScope = {
      production = true, environment = "production", testScope = "production",
      dataStoreName = "se_cannon100_m0_profiles",
    }
    local productionGates = profile_schema.resolve_test_gates({
      mode = "test",
      isStudio = true,
      storageScope = productionScope,
    })
    local secondGame, secondState = make_m4_host_game({ isStudio = true })
    local secondRuntime = load_server_runtime_module(secondGame, secondState)
    local blocked = secondRuntime.start({
      testGates = productionGates,
      storageScope = productionScope,
      requireReleaseHandshake = false,
    })
    assert.is_false(blocked.testGates.localBotEnabled)
    assert.is_nil(blocked.register_fault_injector)
    assert.is_nil(blocked.set_observer_mode)
    assert.are.equal("production_scope", blocked:register_bot({ accountKey = "bot_blocked" }).reason)
  end)

  it("严格握手模式：缺失或不一致清单的 sync_request 被拒且不建会话，一致时回快照并附带服务端清单", function()
    local gameObject, state = make_m4_host_game({ isStudio = false })
    local main = load_server_main(gameObject, state)

    state.remote.OnServerEvent:emit(state.player, protocol.build_sync_request("req-missing"))
    assert.are.equal(1, #state.clientMessages)
    local rejectMissing = state.clientMessages[1]
    assert.are.equal(constants.MESSAGE_TYPES.SYNC_REJECTED, rejectMissing.type)
    assert.are.equal("req-missing", rejectMissing.requestId)
    assert.are.equal("release_mismatch", rejectMissing.reason)
    assert.are.equal("missing_release_handshake", rejectMissing.detail)
    assert.is_nil(main.runtime.registry.sessionsByAccount["1001"])
    assert.is_false(main.releaseGate.ok)
    assert.are.equal("missing_release_handshake", main.releaseGate.reason)

    local tamperedVersions = release_manifest.get_versions()
    tamperedVersions.protocol = constants.PROTOCOL_VERSION - 1
    local mismatchedRequest = protocol.build_sync_request("req-bad")
    mismatchedRequest.releaseHandshake = release_manifest.build_handshake(
      constants.SIDES.CLIENT,
      tamperedVersions
    )
    state.remote.OnServerEvent:emit(state.player, mismatchedRequest)
    assert.are.equal(2, #state.clientMessages)
    local rejectBad = state.clientMessages[2]
    assert.are.equal(constants.MESSAGE_TYPES.SYNC_REJECTED, rejectBad.type)
    assert.are.equal("req-bad", rejectBad.requestId)
    assert.are.equal("release_mismatch", rejectBad.reason)
    assert.are.equal("release_mismatch", rejectBad.detail)
    assert.are.equal("protocol", main.releaseGate.mismatches[1].kind)
    assert.is_nil(main.runtime.registry.sessionsByAccount["1001"])

    local validRequest = protocol.build_sync_request("req-good")
    validRequest.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
    state.remote.OnServerEvent:emit(state.player, validRequest)
    local reply = nil
    for _, message in ipairs(state.clientMessages) do
      if message.type == constants.MESSAGE_TYPES.SYNC_SNAPSHOT and message.requestId == "req-good" then
        reply = message
      end
    end
    assert.is_not_nil(reply)
    assert.are.equal(constants.MESSAGE_TYPES.SYNC_SNAPSHOT, reply.type)
    assert.are.equal("req-good", reply.requestId)
    assert.are.equal("server", reply.releaseHandshake.side)
    assert.is_true(release_manifest.verify(
      release_manifest.build_handshake(constants.SIDES.CLIENT),
      reply.releaseHandshake
    ).ok)
    assert.is_true(main.releaseGate.ok)
    assert.is_true(main.releaseGate.verified)
    assert.is_not_nil(main.runtime.registry.sessionsByAccount["1001"])
  end)

  it("严格握手：启动 GetPlayers 补齐先挂起，验版前业务消息不结算，合法清单后才入场并回快照", function()
    local gameObject, state = make_m4_host_game({ isStudio = false })
    state.players[#state.players + 1] = state.player
    local main = load_server_main(gameObject, state)

    assert.are.equal(0, #state.clientMessages)
    assert.is_nil(main.runtime.registry.sessionsByAccount["1001"])
    assert.is_nil(main.runtime.playersByAccount["1001"])
    local pending = main.runtime.pendingConnections["1001"]
    assert.is_not_nil(pending)
    assert.are.equal(state.player, pending.player)
    assert.is_false(pending.verified)
    assert.are.equal(0, #state.analyticsService.custom)

    state.remote.OnServerEvent:emit(state.player, {
      type = constants.MESSAGE_TYPES.WEAPON_INTENT,
      protocolVersion = constants.PROTOCOL_VERSION,
      buildTag = constants.BUILD_TAG,
    })
    assert.are.equal(0, main.runtime.syncStats.weapons)
    assert.are.equal(0, #state.clientMessages)
    assert.is_nil(main.runtime.registry.sessionsByAccount["1001"])

    local validRequest = protocol.build_sync_request("req-player-added")
    validRequest.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
    state.remote.OnServerEvent:emit(state.player, validRequest)
    local reply = nil
    for _, message in ipairs(state.clientMessages) do
      if message.type == constants.MESSAGE_TYPES.SYNC_SNAPSHOT
        and message.requestId == "req-player-added" then
        reply = message
      end
    end
    assert.is_not_nil(reply)
    assert.are.equal("server", reply.releaseHandshake.side)
    assert.is_not_nil(main.runtime.registry.sessionsByAccount["1001"])
    assert.are.equal(state.player, main.runtime.playersByAccount["1001"])
    assert.is_true(pending.verified)
    assert.are.equal("player_entry", state.analyticsService.custom[1].eventName)
    assert.are.equal(state.player, state.analyticsService.custom[1].player)
  end)

  it("严格握手先完整校验外层协议：坏 buildTag、缺 requestId 与冒充身份均不建会话、不恢复、不入场埋点，之后合法请求才入场", function()
    local cases = {
      {
        label = "坏 buildTag",
        mutate = function(request)
          request.buildTag = constants.BUILD_TAG .. "-outer-bad"
        end,
        reason = "protocol_mismatch",
      },
      {
        label = "缺 requestId",
        mutate = function(request)
          request.requestId = nil
        end,
        reason = "invalid_payload",
      },
      {
        label = "冒充身份",
        mutate = function(request)
          request.userId = "other-user"
        end,
        reason = "identity_mismatch",
      },
    }
    for _, case in ipairs(cases) do
      local gameObject, state = make_m4_host_game({ isStudio = false, manualTasks = true })
      local main = load_server_main(gameObject, state)
      local player = add_m4_player(state, "6100", "strict-outer")
      state.playersService.PlayerAdded:emit(player)
      local pending = main.runtime.pendingConnections["6100"]
      assert.is_not_nil(pending, case.label)
      local bad = protocol.build_sync_request("req-outer-bad")
      bad.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
      case.mutate(bad)
      state.remote.OnServerEvent:emit(player, bad)

      assert.is_nil(main.runtime.registry.sessionsByAccount["6100"], case.label)
      assert.is_nil(main.runtime.playersByAccount["6100"], case.label)
      assert.is_false(pending.verified, case.label)
      assert.is_false(main.releaseGate.verified, case.label)
      assert.are.equal(0, #state.pendingTasks, case.label)
      assert.are.equal(0, #state.analyticsService.custom, case.label)
      local last = state.clientMessages[#state.clientMessages]
      assert.is_not_nil(last, case.label)
      assert.are.equal(constants.MESSAGE_TYPES.SYNC_REJECTED, last.type, case.label)
      assert.are.equal(case.reason, last.reason, case.label)

      local valid = protocol.build_sync_request("req-outer-good")
      valid.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
      state.remote.OnServerEvent:emit(player, valid)
      assert.is_not_nil(main.runtime.registry.sessionsByAccount["6100"], case.label)
      assert.is_true(pending.verified, case.label)
      assert.are.equal(player, main.runtime.playersByAccount["6100"], case.label)
      state:flush_tasks()
      local entryEvents = 0
      for _, event in ipairs(state.analyticsService.custom) do
        if event.eventName == "player_entry" and event.player == player then
          entryEvents = entryEvents + 1
        end
      end
      assert.are.equal(1, entryEvents, case.label)
      assert.are.equal(
        constants.RECOVERY_STATUS.READY,
        main.runtime.registry.sessionsByAccount["6100"].recoveryStatus,
        case.label
      )
    end
  end)

  it("离场配额清理按已绑定归属执行：Relay 先撤销验版，正式离开归零并可再次入场", function()
    local gameObject, state = make_m4_host_game({ isStudio = false })
    local main = load_server_main(gameObject, state)
    local player = add_m4_player(state, "6200", "quota-a")
    state.playersService.PlayerAdded:emit(player)
    local valid = protocol.build_sync_request("req-quota-good")
    valid.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
    state.remote.OnServerEvent:emit(player, valid)
    assert.are.equal(1, main.profileStore.governor:snapshot(state.clock).quota.liveScenePlayers)

    player.OnRelay:emit()
    assert.is_false(main.runtime.pendingConnections["6200"].verified)
    remove_m4_player(state, player)
    assert.are.equal(0, main.profileStore.governor:snapshot(state.clock).quota.liveScenePlayers)
    assert.is_nil(main.runtime.playersByAccount["6200"])
    assert.is_nil(main.runtime.registry.sessionsByAccount["6200"])

    local rejectedPlayer = add_m4_player(state, "6300", "quota-b")
    state.playersService.PlayerAdded:emit(rejectedPlayer)
    local rejected = protocol.build_sync_request("req-quota-bad")
    rejected.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
    rejected.buildTag = constants.BUILD_TAG .. "-bad"
    state.remote.OnServerEvent:emit(rejectedPlayer, rejected)
    assert.are.equal(0, main.profileStore.governor:snapshot(state.clock).quota.liveScenePlayers)
    remove_m4_player(state, rejectedPlayer)
    assert.are.equal(0, main.profileStore.governor:snapshot(state.clock).quota.liveScenePlayers)
    assert.is_nil(main.runtime.pendingConnections["6300"])

    local windowBefore = main.profileStore.governor:snapshot(state.clock).quota.windowId
    state.clock = state.clock + 61
    local rejoin = add_m4_player(state, "6300", "quota-b")
    state.playersService.PlayerAdded:emit(rejoin)
    local validRejoin = protocol.build_sync_request("req-quota-rejoin")
    validRejoin.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
    state.remote.OnServerEvent:emit(rejoin, validRejoin)
    assert.is_not_nil(main.runtime.registry.sessionsByAccount["6300"])
    assert.are.equal(
      constants.RECOVERY_STATUS.READY,
      main.runtime.registry.sessionsByAccount["6300"].recoveryStatus
    )
    assert.are.equal(1, main.profileStore.governor:snapshot(state.clock).quota.liveScenePlayers)
    local quota = main.profileStore.governor:snapshot(state.clock).quota
    assert.is_true(quota.windowId > windowBefore)
    remove_m4_player(state, rejoin)
    assert.are.equal(0, main.profileStore.governor:snapshot(state.clock).quota.liveScenePlayers)
  end)

  it("严格握手：PlayerAdded 先到先挂起，缺失清单不建会话，合法后建会话并触发真实入场观测", function()
    local gameObject, state = make_m4_host_game({ isStudio = false })
    local main = load_server_main(gameObject, state)
    add_m4_player(state, "2002", "bravo")
    local player = state.playersById["2002"]
    state.playersService.PlayerAdded:emit(player)

    assert.is_nil(main.runtime.registry.sessionsByAccount["2002"])
    assert.is_nil(main.runtime.playersByAccount["2002"])
    assert.is_false(main.runtime.pendingConnections["2002"].verified)
    assert.are.equal(0, #state.analyticsService.custom)

    local missing = protocol.build_sync_request("req-bravo-missing")
    state.remote.OnServerEvent:emit(player, missing)
    assert.is_nil(main.runtime.registry.sessionsByAccount["2002"])
    assert.is_false(main.runtime.pendingConnections["2002"].verified)
    local rejected = state.clientMessages[#state.clientMessages]
    assert.are.equal(constants.MESSAGE_TYPES.SYNC_REJECTED, rejected.type)
    assert.are.equal("req-bravo-missing", rejected.requestId)
    assert.are.equal("release_mismatch", rejected.reason)
    assert.are.equal("missing_release_handshake", rejected.detail)

    local valid = protocol.build_sync_request("req-bravo-good")
    valid.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
    state.remote.OnServerEvent:emit(player, valid)
    assert.is_not_nil(main.runtime.registry.sessionsByAccount["2002"])
    assert.are.equal(player, main.runtime.playersByAccount["2002"])
    assert.is_true(main.runtime.pendingConnections["2002"].verified)
    local entryEvent = nil
    for _, event in ipairs(state.analyticsService.custom) do
      if event.eventName == "player_entry" and event.player == player then
        entryEvent = event
      end
    end
    assert.is_not_nil(entryEvent)
    assert.are.equal(player, entryEvent.player)
  end)

  it("严格握手：两玩家交错时一真一假互不影响，假玩家无会话无业务副作用", function()
    local gameObject, state = make_m4_host_game({ isStudio = false })
    local main = load_server_main(gameObject, state)
    local playerA = add_m4_player(state, "3003", "charlie")
    local playerB = add_m4_player(state, "4004", "delta")
    state.playersService.PlayerAdded:emit(playerA)
    state.playersService.PlayerAdded:emit(playerB)

    local validA = protocol.build_sync_request("req-a-good")
    validA.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
    local badB = protocol.build_sync_request("req-b-bad")
    local tampered = release_manifest.get_versions()
    tampered.design = tampered.design .. "-tampered"
    badB.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT, tampered)
    state.remote.OnServerEvent:emit(playerA, validA)
    state.remote.OnServerEvent:emit(playerB, badB)

    assert.is_not_nil(main.runtime.registry.sessionsByAccount["3003"])
    assert.is_nil(main.runtime.registry.sessionsByAccount["4004"])
    assert.is_true(main.runtime.pendingConnections["3003"].verified)
    assert.is_false(main.runtime.pendingConnections["4004"].verified)
    assert.are.equal(playerA, main.runtime.playersByAccount["3003"])
    assert.is_nil(main.runtime.playersByAccount["4004"])
    local rejectB = nil
    for _, message in ipairs(state.clientMessages) do
      if message.type == constants.MESSAGE_TYPES.SYNC_REJECTED and message.requestId == "req-b-bad" then
        rejectB = message
      end
    end
    assert.is_not_nil(rejectB)
    assert.are.equal("release_mismatch", rejectB.reason)
    local entryPlayers = {}
    for _, event in ipairs(state.analyticsService.custom) do
      if event.eventName == "player_entry" then
        entryPlayers[event.player] = true
      end
    end
    assert.is_true(entryPlayers[playerA] == true)
    assert.is_nil(entryPlayers[playerB])
  end)

  it("严格握手：Relay 撤销旧验版并凭合法清单递增代次，正式移除后仍须重新验版", function()
    local gameObject, state = make_m4_host_game({ isStudio = false })
    local main = load_server_main(gameObject, state)
    local first = add_m4_player(state, "5005", "echo")
    state.playersService.PlayerAdded:emit(first)
    local validFirst = protocol.build_sync_request("req-echo-1")
    validFirst.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
    state.remote.OnServerEvent:emit(first, validFirst)
    assert.is_not_nil(main.runtime.registry.sessionsByAccount["5005"])
    assert.is_true(main.runtime.pendingConnections["5005"].verified)
    local generationBefore = main.runtime.pendingConnections["5005"].generation

    first.OnRelay:emit()
    assert.is_false(main.runtime.pendingConnections["5005"].verified)
    assert.is_true(main.runtime.pendingConnections["5005"].generation > generationBefore)
    local businessAfterRelay = {
      type = constants.MESSAGE_TYPES.WEAPON_INTENT,
      protocolVersion = constants.PROTOCOL_VERSION,
      buildTag = constants.BUILD_TAG,
    }
    local weaponsBefore = main.runtime.syncStats.weapons
    state.remote.OnServerEvent:emit(first, businessAfterRelay)
    local weaponsAfterRelay = main.runtime.syncStats.weapons
    assert.are.equal(weaponsBefore, weaponsAfterRelay)

    local validRelay = protocol.build_sync_request("req-echo-relay")
    validRelay.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
    state.remote.OnServerEvent:emit(first, validRelay)
    assert.is_true(main.runtime.pendingConnections["5005"].verified)
    assert.is_true(main.runtime.pendingConnections["5005"].generation > generationBefore)
    state.remote.OnServerEvent:emit(first, businessAfterRelay)
    assert.are.equal(weaponsAfterRelay + 1, main.runtime.syncStats.weapons)

    remove_m4_player(state, first)
    local second = add_m4_player(state, "5005", "echo")
    state.playersService.PlayerAdded:emit(second)
    assert.is_false(main.runtime.pendingConnections["5005"].verified)
    assert.are.equal(second, main.runtime.pendingConnections["5005"].player)
    local businessAfterReconnect = {
      type = constants.MESSAGE_TYPES.WEAPON_INTENT,
      protocolVersion = constants.PROTOCOL_VERSION,
      buildTag = constants.BUILD_TAG,
    }
    state.remote.OnServerEvent:emit(second, businessAfterReconnect)
    assert.are.equal(weaponsAfterRelay + 1, main.runtime.syncStats.weapons)

    local validReconnect = protocol.build_sync_request("req-echo-2")
    validReconnect.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
    state.remote.OnServerEvent:emit(second, validReconnect)
    assert.is_true(main.runtime.pendingConnections["5005"].verified)
    assert.are.equal(second, main.runtime.playersByAccount["5005"])
  end)

  it("首包早于 PlayerAdded 仍可验版入场，迟到 PlayerAdded 幂等而 Relay 必须重新验版换代", function()
    local gameObject, state = make_m4_host_game({ isStudio = false })
    local main = load_server_main(gameObject, state)
    local player = add_m4_player(state, "7101", "early")
    local valid = protocol.build_sync_request("req-early-1")
    valid.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
    state.remote.OnServerEvent:emit(player, valid)
    assert.is_true(main.runtime.pendingConnections["7101"].verified)
    assert.are.equal(player, main.runtime.playersByAccount["7101"])
    local generation = main.runtime.pendingConnections["7101"].generation

    state.playersService.PlayerAdded:emit(player)
    assert.is_true(main.runtime.pendingConnections["7101"].verified)
    assert.are.equal(generation, main.runtime.pendingConnections["7101"].generation)
    assert.are.equal(player, main.runtime.playersByAccount["7101"])
    local weaponsBefore = main.runtime.syncStats.weapons
    state.remote.OnServerEvent:emit(player, {
      type = constants.MESSAGE_TYPES.WEAPON_INTENT,
      protocolVersion = constants.PROTOCOL_VERSION,
      buildTag = constants.BUILD_TAG,
    })
    assert.are.equal(weaponsBefore + 1, main.runtime.syncStats.weapons)

    player.OnRelay:emit()
    assert.is_false(main.runtime.pendingConnections["7101"].verified)
    local relayValid = protocol.build_sync_request("req-early-relay")
    relayValid.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
    state.remote.OnServerEvent:emit(player, relayValid)
    assert.is_true(main.runtime.pendingConnections["7101"].verified)
    assert.is_true(main.runtime.pendingConnections["7101"].generation > generation)
    assert.are.equal(player, main.runtime.playersByAccount["7101"])
    state.remote.OnServerEvent:emit(player, {
      type = constants.MESSAGE_TYPES.WEAPON_INTENT,
      protocolVersion = constants.PROTOCOL_VERSION,
      buildTag = constants.BUILD_TAG,
    })
    assert.are.equal(weaponsBefore + 2, main.runtime.syncStats.weapons)
  end)

  it("同账号新 Player 合法首包在旧对象未移除时原子顶号，旧对象迟到事件与移除不影响新连接", function()
    local gameObject, state = make_m4_host_game({ isStudio = false })
    local main = load_server_main(gameObject, state)
    local oldPlayer = add_m4_player(state, "7202", "replace")
    state.playersService.PlayerAdded:emit(oldPlayer)
    local oldValid = protocol.build_sync_request("req-replace-old")
    oldValid.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
    state.remote.OnServerEvent:emit(oldPlayer, oldValid)
    assert.is_true(main.runtime.pendingConnections["7202"].verified)
    assert.are.equal(oldPlayer, main.runtime.playersByAccount["7202"])
    local oldGeneration = main.runtime.pendingConnections["7202"].generation

    local newPlayer = add_m4_player(state, "7202", "replace")
    local newValid = protocol.build_sync_request("req-replace-new")
    newValid.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
    state.remote.OnServerEvent:emit(newPlayer, newValid)
    assert.are.equal(newPlayer, main.runtime.playersByAccount["7202"])
    assert.is_true(main.runtime.pendingConnections["7202"].verified)
    assert.are.equal(newPlayer, main.runtime.pendingConnections["7202"].player)
    assert.is_true(main.runtime.pendingConnections["7202"].generation > oldGeneration)
    assert.is_true(main.runtime.verifiedConnections[oldPlayer] == nil)
    assert.are.equal(
      main.runtime.pendingConnections["7202"].generation,
      main.runtime.verifiedConnections[newPlayer]
    )
    assert.are.equal(1, main.profileStore.governor:snapshot(state.clock).quota.liveScenePlayers)
    assert.is_not_nil(main.runtime.registry.sessionsByAccount["7202"])
    local newGeneration = main.runtime.pendingConnections["7202"].generation

    state.playersService.PlayerAdded:emit(oldPlayer)
    oldPlayer.OnRelay:emit()
    state.remote.OnServerEvent:emit(oldPlayer, {
      type = constants.MESSAGE_TYPES.WEAPON_INTENT,
      protocolVersion = constants.PROTOCOL_VERSION,
      buildTag = constants.BUILD_TAG,
    })
    state.playersService.PlayerRemoving:emit(oldPlayer)

    assert.are.equal(newPlayer, main.runtime.playersByAccount["7202"])
    assert.is_true(main.runtime.pendingConnections["7202"].verified)
    assert.are.equal(newPlayer, main.runtime.pendingConnections["7202"].player)
    assert.are.equal(newGeneration, main.runtime.pendingConnections["7202"].generation)
    assert.are.equal(newGeneration, main.runtime.verifiedConnections[newPlayer])
    assert.are.equal(1, main.profileStore.governor:snapshot(state.clock).quota.liveScenePlayers)
    local weaponsBefore = main.runtime.syncStats.weapons
    state.remote.OnServerEvent:emit(newPlayer, {
      type = constants.MESSAGE_TYPES.WEAPON_INTENT,
      protocolVersion = constants.PROTOCOL_VERSION,
      buildTag = constants.BUILD_TAG,
    })
    assert.are.equal(weaponsBefore + 1, main.runtime.syncStats.weapons)
    remove_m4_player(state, newPlayer)
    assert.is_nil(main.runtime.playersByAccount["7202"])
    assert.are.equal(0, main.profileStore.governor:snapshot(state.clock).quota.liveScenePlayers)
  end)

  it("同账号新 Player 非法握手不得顶掉或撤销旧连接验版状态", function()
    local gameObject, state = make_m4_host_game({ isStudio = false })
    local main = load_server_main(gameObject, state)
    local oldPlayer = add_m4_player(state, "7303", "keep")
    state.playersService.PlayerAdded:emit(oldPlayer)
    local oldValid = protocol.build_sync_request("req-keep-old")
    oldValid.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
    state.remote.OnServerEvent:emit(oldPlayer, oldValid)
    local oldGeneration = main.runtime.pendingConnections["7303"].generation

    local badPlayer = add_m4_player(state, "7303", "keep")
    local badRequest = protocol.build_sync_request("req-keep-bad")
    local badVersions = release_manifest.get_versions()
    badVersions.build = constants.BUILD_TAG .. "-evil"
    badRequest.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT, badVersions)
    state.remote.OnServerEvent:emit(badPlayer, badRequest)

    assert.are.equal(oldPlayer, main.runtime.playersByAccount["7303"])
    assert.is_true(main.runtime.pendingConnections["7303"].verified)
    assert.are.equal(oldPlayer, main.runtime.pendingConnections["7303"].player)
    assert.are.equal(oldGeneration, main.runtime.pendingConnections["7303"].generation)
    assert.are.equal(oldGeneration, main.runtime.verifiedConnections[oldPlayer])
    assert.is_nil(main.runtime.verifiedConnections[badPlayer])
    assert.are.equal(1, main.profileStore.governor:snapshot(state.clock).quota.liveScenePlayers)
    local weaponsBefore = main.runtime.syncStats.weapons
    state.remote.OnServerEvent:emit(oldPlayer, {
      type = constants.MESSAGE_TYPES.WEAPON_INTENT,
      protocolVersion = constants.PROTOCOL_VERSION,
      buildTag = constants.BUILD_TAG,
    })
    assert.are.equal(weaponsBefore + 1, main.runtime.syncStats.weapons)
  end)

  it("正式服务器真实 DataStore 装配只读写 production 桶，不迁移旧 m0_test，并覆盖离场写回与历史榜", function()
    local gameObject, state = make_m4_host_game({ isStudio = false })
    state.players[#state.players + 1] = state.player
    local storageKey = profile_schema.build_storage_key("1001", "player")
    local productionKey = "se_cannon100_m0_profiles:production"
    local legacyTestKey = "se_cannon100_m0_profiles:m0_test"
    state.dataStoreBuckets[productionKey] = {
      [storageKey] = make_seed_profile_record("1001", 12, 777),
    }
    state.dataStoreBuckets[legacyTestKey] = {
      [storageKey] = make_seed_profile_record("1001", 99, 111),
    }
    local main = load_server_main(gameObject, state)

    assert.is_true(main.storageScope.production)
    assert.are.equal("production", main.profileBridge.isolation.testScope)
    assert.is_true((state.dataStoreOpened[productionKey] or 0) >= 1)
    assert.is_nil(state.dataStoreOpened[legacyTestKey])
    assert.is_true(main.runtime.requireReleaseHandshake)
    assert.is_nil(main.runtime.legacyTestGatesOptIn)
    assert.is_nil(main.runtime.register_fault_injector)
    assert.is_nil(main.runtime.set_observer_mode)
    assert.is_nil(main.runtime.faultInjectors)
    assert.is_nil(main.runtime.observerMode)
    assert.are.equal("place:place-m4-test", main.telemetryBridge:get_log_snapshot().scene)

    local validRequest = protocol.build_sync_request("req-prod")
    validRequest.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
    state.remote.OnServerEvent:emit(state.player, validRequest)
    local session = main.runtime.registry.sessionsByAccount["1001"]
    assert.is_not_nil(session)
    local snapshot = nil
    for _, message in ipairs(state.clientMessages) do
      if message.type == constants.MESSAGE_TYPES.SYNC_SNAPSHOT and message.requestId == "req-prod" then
        snapshot = message
      end
    end
    assert.is_not_nil(snapshot)
    assert.are.equal(12, snapshot.confirmedProgress)
    assert.are.equal(777, snapshot.entitlements.diamondBalance)
    local productionRecord = state.dataStoreBuckets[productionKey][storageKey]
    assert.are.equal(12, productionRecord.testProgress)
    assert.are.equal(777, productionRecord.wallet.diamondBalance)
    local legacyRecord = state.dataStoreBuckets[legacyTestKey][storageKey]
    assert.are.equal(99, legacyRecord.testProgress)
    assert.are.equal(111, legacyRecord.wallet.diamondBalance)

    local historyRequest = sea_protocol.build_stats_request(session, "hist-prod", "history", "max_bounty")
    state.remote.OnServerEvent:emit(state.player, historyRequest)
    local resolvedNames = {}
    for _, name in ipairs(state.archiveNameCalls) do
      resolvedNames[name] = true
    end
    assert.is_true(resolvedNames.se_cannon100_hist_max_bounty == true)
    assert.is_true(resolvedNames.se_cannon100_hist_net_kills == true)
    assert.is_true(resolvedNames.se_cannon100_hist_total_bounty == true)
    assert.is_nil(state.dataStoreOpened["se_cannon100_m3_hist_max_bounty:production"])
    assert.is_nil(state.dataStoreOpened["se_cannon100_m3_hist_max_bounty:m0_test"])
    local historyReply = nil
    for _, message in ipairs(state.clientMessages) do
      if message.type == constants.MESSAGE_TYPES.STATS_SYNC
        and message.mode == "history" and message.requestId == "hist-prod" then
        historyReply = message
      end
    end
    assert.is_not_nil(historyReply)
    assert.is_true(sea_protocol.valid_message(historyReply, session))
    assert.are.same({
      { rank = 1, rank_key = "1001", displayName = "alpha", value = 60 },
    }, historyReply.entriesByBoard.max_bounty)
    assert.is_nil(historyReply.reason)

    remove_m4_player(state, state.player)
    local productionAfterLeave = state.dataStoreBuckets[productionKey][storageKey]
    assert.is_nil(productionAfterLeave.lease.ownerId)
    assert.is_not_nil(productionAfterLeave.lease.releasedAtSeconds)
    assert.are.equal(12, productionAfterLeave.testProgress)
    local legacyAfterLeave = state.dataStoreBuckets[legacyTestKey][storageKey]
    assert.are.equal(99, legacyAfterLeave.testProgress)
    assert.are.equal(111, legacyAfterLeave.wallet.diamondBalance)
    assert.is_nil(state.dataStoreOpened[legacyTestKey])
  end)

  it("真实主入口按四态兼容恢复主档：legacy/missing/current 正常出船，未来版与损坏档拒绝覆写", function()
    local productionKey = "se_cannon100_m0_profiles:production"
    local storageKey = profile_schema.build_storage_key("1001", "player")

    local function run_case(variant)
      local gameObject, state = make_m4_host_game({ isStudio = false })
      state.players[#state.players + 1] = state.player
      local record = make_seed_profile_record("1001", 33, 777)
      local expectedProgress = 33
      local expectedDiamonds = 777
      if variant == "legacy_v1" then
        expectedProgress, expectedDiamonds = 14, 555
        record.schemaVersion = 1
        record.revision = 8
        record.testProgress = expectedProgress
        record.wallet = { diamondBalance = expectedDiamonds }
        record.growth = nil
        record.equipment = nil
        record.reconciliation = nil
        record.deathHistory = nil
        record.reviveCounts = nil
        record.statistics = nil
        record.pendingDeath = nil
        record.revivalSpawn = nil
        record.activity = nil
        record.historyRank = nil
        record.entitlements = {
          autoAimOwned = true,
          autoAimEnabled = false,
          creditedCounts = { auto_aim = 1 },
          deliveryEvidence = { auto_aim = { source = "m0_fixture", owned = true } },
          pendingVerifications = {},
          revocationRecords = {},
          pendingReconcile = false,
        }
        record.unknownLegacyPreference = { autoAimToggleLast = "off", nested = { keep = true } }
      elseif variant == "missing_current" then
        expectedProgress, expectedDiamonds = 21, 666
        record.testProgress = expectedProgress
        record.wallet.diamondBalance = expectedDiamonds
        record.activity = nil
        record.historyRank = nil
        record.futureRankPreview = { tier = 9 }
        record.growth.nestedUnknown = { marker = "keep-nested" }
      elseif variant == "current" then
        expectedProgress, expectedDiamonds = 33, 777
      elseif variant == "unknown_future" then
        expectedProgress, expectedDiamonds = 44, 888
        record.schemaVersion = profile_schema.SCHEMA_VERSION + 1
        record.testProgress = expectedProgress
        record.wallet.diamondBalance = expectedDiamonds
        record.futureOnlyField = { payload = "do-not-overwrite" }
      elseif variant == "corrupted" then
        expectedProgress, expectedDiamonds = 55, 999
        record.testProgress = expectedProgress
        record.wallet.diamondBalance = expectedDiamonds
        record.growth.level = 0
      end
      local seeded = deep_copy(record)
      state.dataStoreBuckets[productionKey] = { [storageKey] = record }
      local main = load_server_main(gameObject, state)
      local validRequest = protocol.build_sync_request("req-state-" .. variant)
      validRequest.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
      state.remote.OnServerEvent:emit(state.player, validRequest)

      local snapshots = {}
      for _, message in ipairs(state.clientMessages) do
        if message.type == constants.MESSAGE_TYPES.SYNC_SNAPSHOT
          and message.requestId == validRequest.requestId then
          snapshots[#snapshots + 1] = message
        end
      end
      local snapshot = snapshots[#snapshots]
      assert.is_not_nil(snapshot, variant)
      local session = main.runtime.registry.sessionsByAccount["1001"]
      assert.is_not_nil(session, variant)

      if variant == "legacy_v1" or variant == "missing_current" or variant == "current" then
        assert.are.equal(constants.RECOVERY_STATUS.READY, snapshot.recoveryStatus, variant)
        assert.are.equal(constants.RECOVERY_STATUS.READY, session.recoveryStatus, variant)
        assert.are.equal(expectedProgress, snapshot.confirmedProgress, variant)
        assert.are.equal(expectedDiamonds, snapshot.entitlements.diamondBalance, variant)

        if variant == "missing_current" then
          local choice = assert(combat_protocol.build_ship_action(
            session.entryId,
            session.voyageId,
            "op-state-choice",
            { action = "choose_skill", choiceNumber = 1, skillId = 10 },
            session.connectionEpoch
          ))
          state.remote.OnServerEvent:emit(state.player, choice)
          state.runService.PostSimulation:emit(0.1)
          main.runtime:update_ship_pose("1001", { x = 0, y = 0, z = 0 }, 0)
          local intent = assert(combat_protocol.build_weapon_intent(
            session.entryId,
            session.voyageId,
            "op-state-fire",
            { weapon = "cannon", aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1 },
            session.connectionEpoch
          ))
          state.remote.OnServerEvent:emit(state.player, intent)
          state.runService.PostSimulation:emit(0.1)
          state.runService.Heartbeat:emit(0)
          local receipt = nil
          for index = #state.clientMessages, 1, -1 do
            local message = state.clientMessages[index]
            if message.type == constants.MESSAGE_TYPES.WEAPON_RECEIPT
              and message.operationId == "op-state-fire" and message.salvo then
              receipt = message
              break
            end
          end
          assert.is_not_nil(receipt)
          assert.is_true(receipt.accepted)
        end

        remove_m4_player(state, state.player)
        local stored = state.dataStoreBuckets[productionKey][storageKey]
        assert.are.equal(profile_schema.SCHEMA_VERSION, stored.schemaVersion, variant)
        assert.is_table(stored.activity, variant)
        assert.is_table(stored.historyRank, variant)
        assert.are.equal(expectedProgress, stored.testProgress, variant)
        assert.are.equal(expectedDiamonds, stored.wallet.diamondBalance, variant)
        assert.is_number(stored.wallet.beriBalance, variant)
        if variant == "legacy_v1" then
          assert.are.same({ autoAimToggleLast = "off", nested = { keep = true } }, stored.unknownLegacyPreference)
          assert.are.equal(1, stored.growth.level)
        elseif variant == "missing_current" then
          assert.are.same({ tier = 9 }, stored.futureRankPreview)
          assert.are.same({ marker = "keep-nested" }, stored.growth.nestedUnknown)
        end
      else
        local sawFailed = false
        for _, item in ipairs(snapshots) do
          assert.are_not.equal(constants.RECOVERY_STATUS.READY, item.recoveryStatus, variant)
          assert.are_not.equal(true, item.controllable, variant)
          assert.are_not.equal(expectedProgress, item.confirmedProgress, variant)
          assert.are_not.equal(expectedDiamonds, item.entitlements and item.entitlements.diamondBalance, variant)
          if item.recoveryStatus == constants.RECOVERY_STATUS.FAILED then
            sawFailed = true
          end
        end
        assert.is_true(sawFailed, variant)
        assert.are_not.equal(constants.RECOVERY_STATUS.READY, session.recoveryStatus, variant)
        remove_m4_player(state, state.player)
        local storedAfterRemove = state.dataStoreBuckets[productionKey][storageKey]
        assert.is_true(deep_equal(seeded, storedAfterRemove), variant)
      end
    end

    for _, variant in ipairs({ "legacy_v1", "missing_current", "current", "unknown_future", "corrupted" }) do
      run_case(variant)
    end
  end)

  it("Studio 隔离作用域只读写 m0_test 桶且不触达 production 桶", function()
    local gameObject, state = make_m4_host_game({ isStudio = true })
    state.players[#state.players + 1] = state.player
    local storageKey = profile_schema.build_storage_key("1001", "player")
    local productionKey = "se_cannon100_m0_profiles:production"
    local studioKey = "se_cannon100_m0_profiles:m0_test"
    state.dataStoreBuckets[productionKey] = {
      [storageKey] = make_seed_profile_record("1001", 77, 888),
    }
    state.dataStoreBuckets[studioKey] = {
      [storageKey] = make_seed_profile_record("1001", 5, 222),
    }
    local main = load_server_main(gameObject, state)
    assert.is_false(main.storageScope.production)
    assert.are.equal("m0_test", main.profileBridge.isolation.testScope)
    assert.is_true((state.dataStoreOpened[studioKey] or 0) >= 1)
    assert.is_nil(state.dataStoreOpened[productionKey])

    local validRequest = protocol.build_sync_request("req-studio")
    validRequest.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
    state.remote.OnServerEvent:emit(state.player, validRequest)
    local snapshot = nil
    for _, message in ipairs(state.clientMessages) do
      if message.type == constants.MESSAGE_TYPES.SYNC_SNAPSHOT and message.requestId == "req-studio" then
        snapshot = message
      end
    end
    assert.is_not_nil(snapshot)
    assert.are.equal(5, snapshot.confirmedProgress)
    assert.are.equal(222, snapshot.entitlements.diamondBalance)
    assert.are.equal(77, state.dataStoreBuckets[productionKey][storageKey].testProgress)
    assert.are.equal(888, state.dataStoreBuckets[productionKey][storageKey].wallet.diamondBalance)

    remove_m4_player(state, state.player)
    assert.is_nil(state.dataStoreBuckets[studioKey][storageKey].lease.ownerId)
    assert.are.equal(5, state.dataStoreBuckets[studioKey][storageKey].testProgress)
    assert.are.equal(77, state.dataStoreBuckets[productionKey][storageKey].testProgress)
    assert.are.equal(888, state.dataStoreBuckets[productionKey][storageKey].wallet.diamondBalance)
    assert.is_nil(state.dataStoreOpened[productionKey])
  end)

  it("显式 test 模式经同一 server/main 入口开放真实机器人入场、席位与配置覆盖写入", function()
    local gameObject, state = make_m4_host_game({ isStudio = true })
    local main = load_server_main(gameObject, state, { testGateMode = "test" })
    assert.is_false(main.storageScope.production)
    assert.are.equal("m0_test", main.storageScope.testScope)
    assert.is_true(main.testGates.testEntriesEnabled)
    assert.is_true(main.testGates.localBotEnabled)
    assert.is_nil(main.testGates.faultInjectionEnabled)
    assert.is_nil(main.testGates.observerModeEnabled)
    assert.is_nil(main.testGates.legacyTestGatesOptIn)
    assert.is_true(main.botRunner.enabled)
    assert.is_nil(main.runtime.register_fault_injector)
    assert.is_nil(main.runtime.set_observer_mode)
    assert.is_nil(main.runtime.faultInjectors)
    assert.is_nil(main.runtime.observerMode)

    local botResult = main.runtime:register_bot({
      accountKey = "bot_main", playerId = "bot_main", displayName = "probe_bot",
    })
    assert.are.equal("spawned", botResult.action)
    assert.is_not_nil(botResult.session)
    assert.are.equal("local_bot", botResult.session.actorKind)
    assert.are.equal("bot_main", botResult.session.accountKey)
    assert.is_not_nil(botResult.session.spawnPointId)
    assert.are.equal(1, botResult.session.slotIndex)
    assert.are.equal(botResult.session.entryId, main.runtime.registry.sessionsByAccount["bot_main"].entryId)
    assert.are.equal(0, #state.analyticsService.custom)
    assert.are.equal(0, #state.analyticsService.economy)

    local applied = main.configBridge:set_testing_value("syncRetryIntervalSeconds", 3.2, 20)
    assert.is_true(applied.ok)
    assert.is_true(applied.applied)
    assert.are.equal(1, state.configService._calls.setTesting)
    assert.are.equal(3.2, main.runtime:sync_retry_interval())
  end)

  it("配置热更只影响后续读取：runtime 从 ConfigService 快照读取 syncRetryIntervalSeconds", function()
    local gameObject, state = make_m4_host_game({ isStudio = false })
    local main = load_server_main(gameObject, state)
    assert.are.equal(
      constants.SYNC_RETRY_INTERVAL_SECONDS,
      main.configBridge.schema.syncRetryIntervalSeconds.default
    )
    assert.are.equal(2.0, main.runtime:sync_retry_interval())
    state.configService:publish_value("syncRetryIntervalSeconds", 3.5)
    local refreshed = main.configBridge:refresh(state.clock)
    assert.is_true(refreshed.ok)
    assert.are.equal(3.5, main.runtime:sync_retry_interval())
  end)

  it("在途齐射锁定原配置快照：热更后旧齐射沿用原值，新齐射使用新值且齐射结束后释放锁定", function()
    local gameObject, state = make_m4_host_game({ isStudio = false })
    state.players[#state.players + 1] = state.player
    local main = load_server_main(gameObject, state)
    local function enter(player, requestId)
      local request = protocol.build_sync_request(requestId)
      request.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
      state.remote.OnServerEvent:emit(player, request)
      local session = main.runtime.registry.sessionsByAccount[tostring(player.UserId)]
      assert.is_not_nil(session, requestId)
      assert.are.equal(constants.RECOVERY_STATUS.READY, session.recoveryStatus, requestId)
      return session
    end
    local function choose(player, session, operationId)
      local action = assert(combat_protocol.build_ship_action(
        session.entryId,
        session.voyageId,
        operationId,
        { action = "choose_skill", choiceNumber = 1, skillId = 10 },
        session.connectionEpoch
      ))
      state.remote.OnServerEvent:emit(player, action)
      state.runService.PostSimulation:emit(0.1)
    end
    local function fire(player, session, operationId, z)
      main.runtime:update_ship_pose(tostring(player.UserId), { x = 0, y = 0, z = z or 0 }, 0)
      local intent = assert(combat_protocol.build_weapon_intent(
        session.entryId,
        session.voyageId,
        operationId,
        { weapon = "cannon", aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1 },
        session.connectionEpoch
      ))
      state.remote.OnServerEvent:emit(player, intent)
      state.runService.PostSimulation:emit(0.1)
      state.runService.Heartbeat:emit(0)
      local receipt = nil
      for index = #state.clientMessages, 1, -1 do
        local message = state.clientMessages[index]
        if message.type == constants.MESSAGE_TYPES.WEAPON_RECEIPT
          and message.operationId == operationId and message.salvo then
          receipt = message
          break
        end
      end
      assert.is_not_nil(receipt, operationId)
      assert.is_true(receipt.accepted, operationId)
      return receipt
    end

    local sessionA = enter(state.player, "req-salvo-lock-a")
    choose(state.player, sessionA, "op-salvo-lock-choice-a")
    local receiptA = fire(state.player, sessionA, "op-salvo-lock-a", 0)
    local salvoId = receiptA.salvo.id
    assert.is_true(main.runtime.salvoConfigLocks[salvoId])
    assert.are.equal(2.0, main.runtime:config_value_for_salvo(salvoId, "syncRetryIntervalSeconds"))
    assert.are.equal(2.0, main.configBridge:get_salvo_value(salvoId, "syncRetryIntervalSeconds"))

    state.configService:publish_value("syncRetryIntervalSeconds", 3.5)
    local refreshed = main.configBridge:refresh(state.clock)
    assert.is_true(refreshed.ok)
    assert.are.equal(3.5, main.runtime:sync_retry_interval())
    assert.are.equal(2.0, main.runtime:config_value_for_salvo(salvoId, "syncRetryIntervalSeconds"))
    assert.are.equal(2.0, main.configBridge:get_salvo_value(salvoId, "syncRetryIntervalSeconds"))

    local playerB = add_m4_player(state, "1002", "beta")
    state.playersService.PlayerAdded:emit(playerB)
    local sessionB = enter(playerB, "req-salvo-lock-b")
    choose(playerB, sessionB, "op-salvo-lock-choice-b")
    local receiptB = fire(playerB, sessionB, "op-salvo-lock-b", 30)
    local newSalvoId = receiptB.salvo.id
    assert.are_not.equal(salvoId, newSalvoId)
    assert.are.equal(3.5, main.runtime:config_value_for_salvo(newSalvoId, "syncRetryIntervalSeconds"))
    assert.are.equal(3.5, main.configBridge:get_salvo_value(newSalvoId, "syncRetryIntervalSeconds"))
    assert.are.equal(2.0, main.configBridge:get_salvo_value(salvoId, "syncRetryIntervalSeconds"))

    local object = assert(main.runtime.areaState.objects[salvoId])
    local indices = {}
    for _, index in ipairs(object.inFlight) do
      indices[#indices + 1] = index
    end
    assert.is_true(#indices > 0)
    for _, index in ipairs(indices) do
      assert.is_true(main.runtime:finish_shot(salvoId, index))
    end
    assert.is_nil(main.runtime.salvoConfigLocks[salvoId])
    assert.is_nil(main.configBridge:get_salvo_snapshot(salvoId))
    assert.is_not_nil(main.runtime.salvoConfigLocks[newSalvoId])
  end)

  it("已发生未决阵亡锁定原配置快照：热更后沿用原值，复活确认后释放锁定", function()
    local gameObject, state = make_m4_host_game({ isStudio = false })
    state.players[#state.players + 1] = state.player
    local main = load_server_main(gameObject, state)
    local function enter(player, requestId)
      local request = protocol.build_sync_request(requestId)
      request.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
      state.remote.OnServerEvent:emit(player, request)
      local session = main.runtime.registry.sessionsByAccount[tostring(player.UserId)]
      assert.is_not_nil(session, requestId)
      assert.are.equal(constants.RECOVERY_STATUS.READY, session.recoveryStatus, requestId)
      local action = assert(combat_protocol.build_ship_action(
        session.entryId,
        session.voyageId,
        "op-death-choice-" .. tostring(player.UserId),
        { action = "choose_skill", choiceNumber = 1, skillId = 10 },
        session.connectionEpoch
      ))
      state.remote.OnServerEvent:emit(player, action)
      state.runService.PostSimulation:emit(0)
      state.runService.Heartbeat:emit(0)
      return session
    end

    local sessionA = enter(state.player, "req-death-lock-a")
    local playerB = add_m4_player(state, "1002", "beta")
    state.playersService.PlayerAdded:emit(playerB)
    local sessionB = enter(playerB, "req-death-lock-b")
    main.runtime:update_ship_pose("1001", { x = 0, y = 0.5, z = 0 }, 0)
    main.runtime:update_ship_pose("1002", { x = 0, y = 0.5, z = 25 }, 180)
    main.runtime:update_combat_state(sessionA, { hp = 40, cooldowns = {} })
    state.runService.PostSimulation:emit(0)
    state.runService.Heartbeat:emit(0)
    local sinkIntent = assert(combat_protocol.build_weapon_intent(
      sessionB.entryId,
      sessionB.voyageId,
      "op-death-sink",
      { weapon = "cannon", aimMode = "tap", direction = { x = 0, z = -1 }, rangeFraction = 1 },
      sessionB.connectionEpoch
    ))
    local sinkResult = main.runtime:submit_weapon_intent(sessionB, sinkIntent)
    assert.are.equal("receipt", sinkResult.action)
    assert.is_true(sinkResult.message.accepted, tostring(sinkResult.message.reason))
    state.clock = state.clock + 1.25
    state.runService.PostSimulation:emit(1.25)
    state.runService.Heartbeat:emit(0)
    local death = sessionA.combat and sessionA.combat.death
    assert.is_not_nil(death)
    local deathId = death.id
    assert.is_not_nil(main.runtime.deathConfigLocks[deathId])
    assert.are.equal(2.0, main.runtime:config_value_for_death(deathId, "syncRetryIntervalSeconds"))
    assert.are.equal(2.0, main.configBridge:get_death_value(deathId, "syncRetryIntervalSeconds"))

    state.configService:publish_value("syncRetryIntervalSeconds", 3.5)
    assert.is_true(main.configBridge:refresh(state.clock).ok)
    assert.are.equal(3.5, main.runtime:sync_retry_interval())
    assert.are.equal(2.0, main.runtime:config_value_for_death(deathId, "syncRetryIntervalSeconds"))
    assert.are.equal(2.0, main.configBridge:get_death_value(deathId, "syncRetryIntervalSeconds"))

    local reviveProfile = make_seed_profile_record("1001", 0, 0)
    reviveProfile.statistics = reviveProfile.statistics or {}
    reviveProfile.statistics.entry = reviveProfile.statistics.entry or {}
    reviveProfile.statistics.entry.bountyEarned = 0
    local respawn = main.runtime:respawn(sessionA, {
      deathId = deathId,
      voyageId = "voyage-death-respawn",
      shieldDurationSeconds = 5,
      profile = reviveProfile,
    }, state.clock)
    assert.are.equal("spawned", respawn.action)
    assert.is_nil(main.runtime.deathConfigLocks[deathId])
    assert.is_nil(main.configBridge:get_death_snapshot(deathId))
  end)

  it("真实 runtime 带未决齐射与未决阵亡触发重启：齐射显式取消不残留，已知任务终态精确且 BindToClose 幂等", function()
    local gameObject, state = make_m4_host_game({ isStudio = false, manualTasks = true })
    state.players[#state.players + 1] = state.player
    local main = load_server_main(gameObject, state)
    local function enter(player, requestId)
      local request = protocol.build_sync_request(requestId)
      request.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
      state.remote.OnServerEvent:emit(player, request)
      state:flush_tasks()
      local session = main.runtime.registry.sessionsByAccount[tostring(player.UserId)]
      assert.is_not_nil(session, requestId)
      assert.are.equal(constants.RECOVERY_STATUS.READY, session.recoveryStatus, requestId)
      local action = assert(combat_protocol.build_ship_action(
        session.entryId,
        session.voyageId,
        "op-restart-choice-" .. tostring(player.UserId),
        { action = "choose_skill", choiceNumber = 1, skillId = 10 },
        session.connectionEpoch
      ))
      state.remote.OnServerEvent:emit(player, action)
      state.runService.PostSimulation:emit(0)
      state:flush_tasks()
      state.runService.Heartbeat:emit(0)
      return session
    end

    local sessionA = enter(state.player, "req-restart-a")
    local playerB = add_m4_player(state, "1002", "beta")
    state.playersService.PlayerAdded:emit(playerB)
    local sessionB = enter(playerB, "req-restart-b")
    main.runtime:update_ship_pose("1001", { x = 0, y = 0.5, z = 0 }, 0)
    main.runtime:update_ship_pose("1002", { x = 0, y = 0.5, z = 25 }, 180)
    main.runtime:update_combat_state(sessionA, { hp = 40, cooldowns = {} })
    state.runService.PostSimulation:emit(0)
    state.runService.Heartbeat:emit(0)
    local sinkIntent = assert(combat_protocol.build_weapon_intent(
      sessionB.entryId,
      sessionB.voyageId,
      "op-restart-sink",
      { weapon = "cannon", aimMode = "tap", direction = { x = 0, z = -1 }, rangeFraction = 1 },
      sessionB.connectionEpoch
    ))
    local sinkResult = main.runtime:submit_weapon_intent(sessionB, sinkIntent)
    assert.are.equal("receipt", sinkResult.action)
    assert.is_true(sinkResult.message.accepted, tostring(sinkResult.message.reason))
    state.clock = state.clock + 1.25
    state.runService.PostSimulation:emit(1.25)
    state.runService.Heartbeat:emit(0)
    local death = sessionA.combat and sessionA.combat.death
    assert.is_not_nil(death)
    assert.is_not_nil(main.runtime.deathConfigLocks[death.id])
    state.clock = state.clock + 10

    local unresolvedIntent = assert(combat_protocol.build_weapon_intent(
      sessionB.entryId,
      sessionB.voyageId,
      "op-restart-unresolved-salvo",
      { weapon = "cannon", aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1 },
      sessionB.connectionEpoch
    ))
    local unresolved = main.runtime:submit_weapon_intent(sessionB, unresolvedIntent)
    assert.are.equal("receipt", unresolved.action)
    assert.is_true(unresolved.message.accepted)
    assert.is_not_nil(main.runtime.areaState.objects[unresolved.message.salvo.id])
    assert.is_not_nil(main.runtime.salvoConfigLocks[unresolved.message.salvo.id])
    local salvoId = unresolved.message.salvo.id
    local deathId = death.id

    remove_m4_player(state, state.player)
    assert.is_true(#state.pendingTasks > 0)
    local pendingBeforeClose = #state.pendingTasks
    state.restartSignal:emit(500, "restart", { reason = "release" })
    local report = main.shutdownBridge.lastReport
    assert.is_not_nil(report)
    assert.are.equal("restart", report.closeReason)
    assert.is_true(main.runtime.closing)
    assert.is_nil(main.runtime.areaState.objects[salvoId])
    assert.is_nil(main.runtime.salvoConfigLocks[salvoId])
    assert.is_nil(main.configBridge:get_salvo_snapshot(salvoId))
    for _, object in pairs(main.runtime.areaState.objects) do
      if type(object) == "table" then
        assert.are_not.equal("salvo", object.kind)
      end
    end

    local expectedTasks = {
      ["salvo:" .. salvoId] = { kind = "salvo", status = "cancelled", reason = "shutdown_cancelled" },
      ["pending_death:" .. deathId] = {
        kind = "pending_death",
        status = "timed_out",
        reason = "shutdown_timeout",
      },
    }
    local accountSaveByAccount = {}
    local taskCount = 0
    assert.are.equal(#report.tasks, report.totalTasks)
    for _, task in ipairs(report.tasks) do
      taskCount = taskCount + 1
      if task.kind == "account_save" then
        accountSaveByAccount[tostring(task.accountKey)] = task
        assert.are.equal("timed_out", task.status)
        assert.are.equal("shutdown_timeout", task.reason)
      else
        local expected = expectedTasks[task.taskId]
        assert.is_not_nil(expected)
        assert.are.equal(expected.kind, task.kind)
        assert.are.equal(expected.status, task.status)
        assert.are.equal(expected.reason, task.reason)
      end
    end
    assert.are.equal(1, accountSaveByAccount["1001"] and 1 or 0)
    assert.are.equal(1, accountSaveByAccount["1002"] and 1 or 0)
    assert.are.equal(4, taskCount)
    assert.are.equal(4, report.totalTasks)
    assert.are.equal(1, report.cancelled)
    assert.are.equal(3, report.timedOut)
    assert.are.equal(0, report.succeeded)
    assert.are.equal(0, report.pendingReview)
    assert.is_true(report.elapsedSeconds <= 30 + 1e-9)
    assert.is_true(report.maxWaitSeconds <= 30 + 1e-9)
    assert.is_true(#state.pendingTasks >= pendingBeforeClose)
    assert.is_true(main.telemetryBridge.disposed)
    assert.is_true(main.configBridge.disposed)
    assert.are.equal(0, state.logService.MessageOut:listener_count())

    state:fireBindToClose("close")
    assert.are.equal(report, main.shutdownBridge.lastReport)
    assert.are.equal(4, main.shutdownBridge.lastReport.totalTasks)
    assert.are.equal(1, main.shutdownBridge.lastReport.cancelled)
    assert.is_nil(main.runtime.areaState.objects[salvoId])
    assert.is_nil(main.runtime.salvoConfigLocks[salvoId])
    assert.is_true(main.shutdownBridge.lastReport.elapsedSeconds <= 30 + 1e-9)
    state.pendingTasks = {}
  end)

  it("真实 runtime 自动任务模式下未决阵亡在关服预算内落盘为成功终态，齐射取消计入独立任务清单", function()
    local gameObject, state = make_m4_host_game({ isStudio = false })
    state.players[#state.players + 1] = state.player
    local main = load_server_main(gameObject, state)
    local function enter(player, requestId)
      local request = protocol.build_sync_request(requestId)
      request.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
      state.remote.OnServerEvent:emit(player, request)
      local session = main.runtime.registry.sessionsByAccount[tostring(player.UserId)]
      assert.is_not_nil(session, requestId)
      assert.are.equal(constants.RECOVERY_STATUS.READY, session.recoveryStatus, requestId)
      local action = assert(combat_protocol.build_ship_action(
        session.entryId,
        session.voyageId,
        "op-auto-restart-choice-" .. tostring(player.UserId),
        { action = "choose_skill", choiceNumber = 1, skillId = 10 },
        session.connectionEpoch
      ))
      state.remote.OnServerEvent:emit(player, action)
      state.runService.PostSimulation:emit(0)
      state.runService.Heartbeat:emit(0)
      return session
    end

    local sessionA = enter(state.player, "req-auto-restart-a")
    local playerB = add_m4_player(state, "1002", "beta")
    state.playersService.PlayerAdded:emit(playerB)
    local sessionB = enter(playerB, "req-auto-restart-b")
    main.runtime:update_ship_pose("1001", { x = 0, y = 0.5, z = 0 }, 0)
    main.runtime:update_ship_pose("1002", { x = 0, y = 0.5, z = 25 }, 180)
    main.runtime:update_combat_state(sessionA, { hp = 40, cooldowns = {} })
    state.runService.PostSimulation:emit(0)
    state.runService.Heartbeat:emit(0)
    local sinkIntent = assert(combat_protocol.build_weapon_intent(
      sessionB.entryId,
      sessionB.voyageId,
      "op-auto-restart-sink",
      { weapon = "cannon", aimMode = "tap", direction = { x = 0, z = -1 }, rangeFraction = 1 },
      sessionB.connectionEpoch
    ))
    local sinkResult = main.runtime:submit_weapon_intent(sessionB, sinkIntent)
    assert.are.equal("receipt", sinkResult.action)
    assert.is_true(sinkResult.message.accepted, tostring(sinkResult.message.reason))
    state.clock = state.clock + 1.25
    state.runService.PostSimulation:emit(1.25)
    state.runService.Heartbeat:emit(0)
    local death = sessionA.combat and sessionA.combat.death
    assert.is_not_nil(death)
    state.clock = state.clock + 10
    local unresolvedIntent = assert(combat_protocol.build_weapon_intent(
      sessionB.entryId,
      sessionB.voyageId,
      "op-auto-restart-unresolved",
      { weapon = "cannon", aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1 },
      sessionB.connectionEpoch
    ))
    local unresolved = main.runtime:submit_weapon_intent(sessionB, unresolvedIntent)
    assert.are.equal("receipt", unresolved.action)
    assert.is_true(unresolved.message.accepted)
    local salvoId = unresolved.message.salvo.id
    assert.is_not_nil(main.runtime.areaState.objects[salvoId])

    state.restartSignal:emit(500, "restart", { reason = "release" })
    local report = main.shutdownBridge.lastReport
    assert.is_not_nil(report)
    assert.are.equal(#report.tasks, report.totalTasks)
    assert.is_nil(main.runtime.areaState.objects[salvoId])
    assert.is_nil(main.runtime.salvoConfigLocks[salvoId])
    local byId = {}
    local accountReleases = {}
    for _, task in ipairs(report.tasks) do
      byId[task.taskId] = task
      if task.kind == "account_release" or task.kind == "account_save" then
        accountReleases[task.accountKey] = task
      end
    end
    local salvoTask = assert(byId["salvo:" .. salvoId])
    assert.are.equal("cancelled", salvoTask.status)
    assert.are.equal("shutdown_cancelled", salvoTask.reason)
    local deathTask = assert(byId["pending_death:" .. death.id])
    assert.are.equal("pending_death", deathTask.kind)
    assert.are.equal("succeeded", deathTask.status)
    assert.are.equal("persisted", deathTask.reason)
    assert.is_not_nil(accountReleases["1001"])
    assert.is_not_nil(accountReleases["1002"])
    assert.are.equal("succeeded", accountReleases["1001"].status)
    assert.are.equal("succeeded", accountReleases["1002"].status)
    assert.are.equal(4, report.totalTasks)
    assert.are.equal(1, report.cancelled)
    assert.are.equal(3, report.succeeded)
    assert.are.equal(0, report.pendingReview)
    assert.is_true(report.elapsedSeconds <= 30 + 1e-9)
    assert.is_true(report.maxWaitSeconds <= 30 + 1e-9)

    state:fireBindToClose("close")
    assert.are.equal(report, main.shutdownBridge.lastReport)
    assert.are.equal(4, main.shutdownBridge.lastReport.totalTasks)
    assert.is_nil(main.runtime.areaState.objects[salvoId])
  end)

  it("关服前已完成离场的未决阵亡按同一 deathId 回读证据成功收口且不重复写入", function()
    local gameObject, state = make_m4_host_game({ isStudio = false })
    state.players[#state.players + 1] = state.player
    local main = load_server_main(gameObject, state)
    local playerB = add_m4_player(state, "1002", "beta")
    state.playersService.PlayerAdded:emit(playerB)
    local sessionA = enter_ready_player(
      main, state, state.player, "req-leave-before-a", "op-leave-before-choice-a"
    )
    local sessionB = enter_ready_player(
      main, state, playerB, "req-leave-before-b", "op-leave-before-choice-b"
    )
    local deathId = sink_m4_player(
      main, state, sessionA, sessionB, "op-leave-before-sink"
    )
    local storageKey = profile_schema.build_storage_key("1001", "player")
    local productionKey = "se_cannon100_m0_profiles:production"

    remove_m4_player(state, state.player)
    remove_m4_player(state, playerB)
    assert.is_true(main.profileBridge:was_death_persisted("1001", deathId))
    assert.is_true(main.profileBridge:has_persisted_death("1001", deathId))
    local storedBeforeClose = assert(state.dataStoreBuckets[productionKey][storageKey])
    assert.is_true(profile_contains_death(storedBeforeClose, deathId))

    local salvoCount = count_m4_salvos(main)
    local updatesBeforeClose = state.dataStoreUpdates[storageKey] or 0
    local originalRun = main.profileBridge.store.run_leave_save_task
    local runCalls = 0
    main.profileBridge.store.run_leave_save_task = function(store, ...)
      runCalls = runCalls + 1
      return originalRun(store, ...)
    end
    state.restartSignal:emit(500, "restart", { reason = "release" })
    local report = assert(main.shutdownBridge.lastReport)
    local deathTask = nil
    for _, task in ipairs(report.tasks) do
      if task.taskId == "pending_death:" .. deathId then
        deathTask = task
      end
    end
    assert.is_not_nil(deathTask)
    assert.are.equal("succeeded", deathTask.status)
    assert.are.equal("persisted", deathTask.reason)
    assert.are.equal(1 + salvoCount, report.totalTasks)
    assert.are.equal(0, report.timedOut)
    assert.are.equal(0, report.pendingReview)
    assert.is_true(report.elapsedSeconds <= 30 + 1e-9)
    assert.is_true(report.elapsedSeconds < 30)
    assert.are.equal(0, runCalls)
    assert.are.equal(updatesBeforeClose, state.dataStoreUpdates[storageKey] or 0)
  end)

  it("首轮 drain 才完成离场的未决阵亡按具体 deathId 持久化证据成功收口，已完成任务不重复派发", function()
    local gameObject, state = make_m4_host_game({ isStudio = false, manualTasks = true })
    state.players[#state.players + 1] = state.player
    local main = load_server_main(gameObject, state)
    local playerB = add_m4_player(state, "1002", "beta")
    state.playersService.PlayerAdded:emit(playerB)
    local sessionA = enter_ready_player(
      main, state, state.player, "req-drain-a", "op-drain-choice-a"
    )
    local sessionB = enter_ready_player(
      main, state, playerB, "req-drain-b", "op-drain-choice-b"
    )
    local deathId = sink_m4_player(main, state, sessionA, sessionB, "op-drain-sink")
    local storageKey = profile_schema.build_storage_key("1001", "player")
    local productionKey = "se_cannon100_m0_profiles:production"

    remove_m4_player(state, state.player)
    remove_m4_player(state, playerB)
    local salvoCount = count_m4_salvos(main)
    local originalRun = main.profileBridge.store.run_leave_save_task
    local runCalls = 0
    main.profileBridge.store.run_leave_save_task = function(store, ...)
      runCalls = runCalls + 1
      return originalRun(store, ...)
    end
    local flushed = false
    state.onWait = function(clockState)
      if not flushed then
        flushed = true
        clockState:flush_tasks()
      end
    end
    state.restartSignal:emit(500, "restart", { reason = "release" })
    local report = assert(main.shutdownBridge.lastReport)
    local deathTask = nil
    local releaseCount = 0
    for _, task in ipairs(report.tasks) do
      if task.taskId == "pending_death:" .. deathId then
        deathTask = task
      elseif task.kind == "account_release" or task.kind == "account_save" then
        releaseCount = releaseCount + 1
        assert.are.equal("succeeded", task.status)
      end
    end
    assert.is_not_nil(deathTask)
    assert.are.equal("succeeded", deathTask.status)
    assert.are.equal("persisted", deathTask.reason)
    assert.are.equal(2, releaseCount)
    assert.are.equal(3 + salvoCount, report.totalTasks)
    assert.are.equal(0, report.timedOut)
    assert.are.equal(0, report.pendingReview)
    assert.is_true(report.elapsedSeconds <= 30 + 1e-9)
    assert.is_true(report.elapsedSeconds < 30)
    assert.are.equal(2, runCalls)
    local stored = assert(state.dataStoreBuckets[productionKey][storageKey])
    assert.is_true(profile_contains_death(stored, deathId))
  end)

  it("账号 release 成功但持久化 profile 缺少同一 deathId 时不得把 pending_death 冒充 succeeded", function()
    local gameObject, state = make_m4_host_game({ isStudio = false, manualTasks = true })
    state.players[#state.players + 1] = state.player
    local main = load_server_main(gameObject, state)
    local playerB = add_m4_player(state, "1002", "beta")
    state.playersService.PlayerAdded:emit(playerB)
    local sessionA = enter_ready_player(
      main, state, state.player, "req-unconfirmed-a", "op-unconfirmed-choice-a"
    )
    local sessionB = enter_ready_player(
      main, state, playerB, "req-unconfirmed-b", "op-unconfirmed-choice-b"
    )
    local deathId = sink_m4_player(
      main, state, sessionA, sessionB, "op-unconfirmed-sink"
    )
    state:flush_tasks()
    local storageKey = profile_schema.build_storage_key("1001", "player")
    local productionKey = "se_cannon100_m0_profiles:production"
    local function strip_death(profile)
      if type(profile) ~= "table" then
        return
      end
      if type(profile.pendingDeath) == "table"
        and profile.pendingDeath.deathId == deathId then
        profile.pendingDeath = nil
      end
      if type(profile.deathHistory) == "table" then
        local filtered = {}
        for _, death in ipairs(profile.deathHistory) do
          if not (type(death) == "table" and death.deathId == deathId) then
            filtered[#filtered + 1] = death
          end
        end
        profile.deathHistory = filtered
      end
    end
    local activeLease = main.profileBridge.store.activeLeases["1001"]
    assert.is_not_nil(activeLease)
    assert.is_true(profile_contains_death(activeLease.profile, deathId))
    local leaveTaskKey = main.profileBridge.store:leave_task_key("1001", sessionA.entryId)
    assert.is_true(profile_contains_death(state.dataStoreBuckets[productionKey][storageKey], deathId))
    local releaseWriteCalls = 0
    state.beforeDataStoreCommit = function(nextValue, writtenStorageKey)
      if writtenStorageKey ~= storageKey or type(nextValue) ~= "table" then
        return nextValue
      end
      local lease = nextValue.lease
      if type(lease) == "table" and lease.ownerId == nil
        and type(lease.releaseReceipt) == "table" then
        releaseWriteCalls = releaseWriteCalls + 1
        strip_death(nextValue)
      end
      return nextValue
    end

    remove_m4_player(state, state.player)
    remove_m4_player(state, playerB)
    local salvoCount = count_m4_salvos(main)
    local flushed = false
    state.onWait = function(clockState)
      if not flushed then
        flushed = true
        clockState:flush_tasks()
      end
    end
    state.restartSignal:emit(500, "restart", { reason = "release" })
    local report = assert(main.shutdownBridge.lastReport)
    local deathTask = nil
    local accountReleaseA = nil
    local accountReleaseB = nil
    for _, task in ipairs(report.tasks) do
      if task.taskId == "pending_death:" .. deathId then
        deathTask = task
      elseif task.kind == "account_release" and task.accountKey == "1001" then
        accountReleaseA = task
      elseif task.kind == "account_release" and task.accountKey == "1002" then
        accountReleaseB = task
      end
    end
    assert.is_not_nil(deathTask)
    assert.are_not.equal("succeeded", deathTask.status)
    assert.are.equal("pending_review", deathTask.status)
    assert.are.equal("death_persistence_unconfirmed", deathTask.reason)
    assert.are.equal("persistent", deathTask.persistence)
    assert.is_false(main.profileBridge:was_death_persisted("1001", deathId))
    assert.is_not_nil(accountReleaseA)
    assert.are.equal("succeeded", accountReleaseA.status)
    assert.is_not_nil(accountReleaseB)
    assert.are.equal("succeeded", accountReleaseB.status)
    assert.is_true(releaseWriteCalls >= 1)
    local leaveReceipt = assert(main.profileBridge.leaveSaveReceipts[leaveTaskKey])
    assert.is_true(leaveReceipt.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.COMMITTED, leaveReceipt.status)
    assert.is_false(profile_contains_death(leaveReceipt.profile, deathId))
    local stored = assert(state.dataStoreBuckets[productionKey][storageKey])
    assert.is_false(profile_contains_death(stored, deathId))
    assert.is_nil(stored.lease.ownerId)
    assert.are.equal(3 + salvoCount, report.totalTasks)
    assert.are.equal(1, report.pendingReview)
    assert.are.equal(0, report.timedOut)
    assert.is_true(report.elapsedSeconds <= 30 + 1e-9)
    assert.is_true(report.elapsedSeconds < 30)
  end)

  it("本地快照降级路径绝不把未决阵亡标为已持久化，关服报告单列非持久待查", function()
    local gameObject, state = make_m4_host_game({ isStudio = false })
    local originalGetService = gameObject.GetService
    function gameObject:GetService(name)
      if name == "DataStoreService" then
        return nil
      end
      return originalGetService(self, name)
    end
    state.players[#state.players + 1] = state.player
    local main = load_server_main(gameObject, state)
    assert.is_false(main.profileStore.persistent)
    local playerB = add_m4_player(state, "1002", "beta")
    state.playersService.PlayerAdded:emit(playerB)
    local sessionA = enter_ready_player(
      main, state, state.player, "req-fallback-a", "op-fallback-choice-a"
    )
    local sessionB = enter_ready_player(
      main, state, playerB, "req-fallback-b", "op-fallback-choice-b"
    )
    local deathId = sink_m4_player(
      main, state, sessionA, sessionB, "op-fallback-sink"
    )
    remove_m4_player(state, state.player)
    remove_m4_player(state, playerB)
    assert.is_false(main.profileBridge.store.persistent)
    assert.is_false(main.profileBridge:was_death_persisted("1001", deathId))
    assert.is_false(main.profileBridge:has_persisted_death("1001", deathId))
    assert.is_nil(next(main.profileBridge.leaveSaveReceipts))
    assert.is_nil(next(main.profileBridge.persistedDeathIds))
    local salvoCount = count_m4_salvos(main)
    state.restartSignal:emit(500, "restart", { reason = "release" })
    local report = assert(main.shutdownBridge.lastReport)
    local deathTask = nil
    for _, task in ipairs(report.tasks) do
      if task.taskId == "pending_death:" .. deathId then
        deathTask = task
      end
    end
    assert.is_not_nil(deathTask)
    assert.are_not.equal("succeeded", deathTask.status)
    assert.are_not.equal("persisted", deathTask.reason)
    assert.are.equal("pending_review", deathTask.status)
    assert.are.equal("local_snapshot_not_persistent", deathTask.reason)
    assert.are.equal("local_snapshot", deathTask.persistence)
    assert.are.equal("local_snapshot_not_persistent", deathTask.evidence)
    assert.are.equal(1 + salvoCount, report.totalTasks)
    assert.are.equal(0, report.timedOut)
    assert.are.equal(1, report.pendingReview)
    assert.are.equal(0, report.succeeded)
    assert.is_true(report.elapsedSeconds <= 30 + 1e-9)
    assert.is_true(report.maxWaitSeconds <= 30 + 1e-9)
    assert.is_nil(state.dataStoreOpened["se_cannon100_m0_profiles:production"])
  end)

  it("主入口观测接线：真实入场/首出船/首次交火/复活/确认经济使用真实 Player 与合法三扩展字段", function()
    local gameObject, state = make_m4_host_game({ isStudio = false })
    state.players[#state.players + 1] = state.player
    local main = load_server_main(gameObject, state)
    local validRequest = protocol.build_sync_request("req-observe")
    validRequest.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
    state.remote.OnServerEvent:emit(state.player, validRequest)
    local session = main.runtime.registry.sessionsByAccount["1001"]
    assert.is_not_nil(session)
    assert.are.equal(constants.RECOVERY_STATUS.READY, session.recoveryStatus)

    local function find_custom_event(name)
      local found = {}
      for _, event in ipairs(state.analyticsService.custom) do
        if event.eventName == name then
          found[#found + 1] = event
        end
      end
      return found
    end
    local function assert_custom_fields(event)
      assert.is_table(event.customData)
      local count = 0
      for key, value in pairs(event.customData) do
        count = count + 1
        assert.is_truthy(key:match("^CustomField0[1-3]$"), key)
        assert.are.equal("string", type(value))
      end
      assert.are.equal(3, count)
    end

    local entries = find_custom_event("player_entry")
    assert.are.equal(1, #entries)
    assert.are.equal(state.player, entries[1].player)
    assert_custom_fields(entries[1])
    local spawns = find_custom_event("first_spawn")
    assert.are.equal(1, #spawns)
    assert.are.equal(state.player, spawns[1].player)
    assert_custom_fields(spawns[1])

    local choice = assert(combat_protocol.build_ship_action(
      session.entryId,
      session.voyageId,
      "op-observe-choice",
      { action = "choose_skill", choiceNumber = 1, skillId = 10 },
      session.connectionEpoch
    ))
    state.remote.OnServerEvent:emit(state.player, choice)
    state.runService.PostSimulation:emit(0.1)
    state.runService.Heartbeat:emit(0)
    assert.are.equal(0, #find_custom_event("first_combat"))

    local intent = assert(combat_protocol.build_weapon_intent(
      session.entryId,
      session.voyageId,
      "op-observe-combat",
      { weapon = "cannon", aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1 },
      session.connectionEpoch
    ))
    main.runtime:update_ship_pose("1001", { x = 0, y = 0, z = 0 }, 0)
    state.remote.OnServerEvent:emit(state.player, intent)
    state.runService.PostSimulation:emit(0.1)
    state.runService.Heartbeat:emit(0)
    local combats = find_custom_event("first_combat")
    assert.are.equal(1, #combats)
    assert.are.equal(state.player, combats[1].player)
    assert_custom_fields(combats[1])

    main.runtime.hooks.onReviveConfirmed(main.runtime, state.player, session)
    state.runService.Heartbeat:emit(0)
    local revives = find_custom_event("player_revive")
    assert.are.equal(1, #revives)
    assert.are.equal(state.player, revives[1].player)
    assert_custom_fields(revives[1])

    main.runtime.hooks.onConfirmedEconomy(
      main.runtime,
      state.player,
      session,
      { action = "purchase_ammo", itemId = "ammo_2" },
      { ok = true, opResult = { costBeri = 100 }, sessionProfileData = { wallet = { beriBalance = 50 } } }
    )
    state.runService.Heartbeat:emit(0)
    assert.are.equal(1, #state.analyticsService.economy)
    local economy = state.analyticsService.economy[1]
    assert.are.equal(state.player, economy.player)
    assert.are.equal("Sink", economy.flowType)
    assert.are.equal("beri", economy.currencyType)
    assert.are.equal(100, economy.amount)
    assert.are.equal(50, economy.endingBalance)
    assert.are.equal("AmmoPurchase", economy.transactionType)
    assert.are.equal("ammo_2", economy.itemSku)
    assert_custom_fields(economy)

    main.runtime.hooks.onConfirmedEconomy(
      main.runtime,
      state.player,
      session,
      { action = "purchase_ammo", itemId = "ammo_2" },
      { ok = false, opResult = { costBeri = 100 } }
    )
    state.runService.Heartbeat:emit(0)
    assert.are.equal(1, #state.analyticsService.economy)
  end)

  it("武器回执热路径只排队观测，不在结算调用栈同步触达 Analytics，安全点 Heartbeat 才 flush", function()
    local gameObject, state = make_m4_host_game({ isStudio = false })
    state.players[#state.players + 1] = state.player
    local main = load_server_main(gameObject, state)
    local request = protocol.build_sync_request("req-hotpath")
    request.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
    state.remote.OnServerEvent:emit(state.player, request)
    local session = main.runtime.registry.sessionsByAccount["1001"]
    assert.is_not_nil(session)
    assert.are.equal(constants.RECOVERY_STATUS.READY, session.recoveryStatus)
    local choice = assert(combat_protocol.build_ship_action(
      session.entryId,
      session.voyageId,
      "op-hotpath-choice",
      { action = "choose_skill", choiceNumber = 1, skillId = 10 },
      session.connectionEpoch
    ))
    state.remote.OnServerEvent:emit(state.player, choice)
    state.runService.PostSimulation:emit(0.1)
    state.runService.Heartbeat:emit(0)
    local baseline = #state.analyticsService.custom
    assert.is_true(baseline >= 1)
    assert.are.equal(0, main.telemetryBridge:get_queue_stats().pending)

    main.runtime:update_ship_pose("1001", { x = 0, y = 0, z = 0 }, 0)
    local intent = assert(combat_protocol.build_weapon_intent(
      session.entryId,
      session.voyageId,
      "op-hotpath-fire",
      { weapon = "cannon", aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1 },
      session.connectionEpoch
    ))
    local result = main.runtime:submit_weapon_intent(session, intent)
    assert.are.equal("receipt", result.action)
    assert.is_true(result.message.accepted)
    assert.are.equal(baseline, #state.analyticsService.custom)
    assert.is_true(main.telemetryBridge:get_queue_stats().pending >= 1)

    state.runService.Heartbeat:emit(0)
    local combatEvents = 0
    for _, event in ipairs(state.analyticsService.custom) do
      if event.eventName == "first_combat" then
        combatEvents = combatEvents + 1
      end
    end
    assert.are.equal(1, combatEvents)
    assert.are.equal(baseline + 1, #state.analyticsService.custom)
    assert.are.equal(0, main.telemetryBridge:get_queue_stats().pending)
  end)

  it("Analytics 抛错时不阻断真实入场与武器受理结算", function()
    local gameObject, state = make_m4_host_game({ isStudio = false })
    state.players[#state.players + 1] = state.player
    state.analyticsService.fail = true
    local main = load_server_main(gameObject, state)
    local validRequest = protocol.build_sync_request("req-analytics-fail")
    validRequest.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
    state.remote.OnServerEvent:emit(state.player, validRequest)
    local session = main.runtime.registry.sessionsByAccount["1001"]
    assert.is_not_nil(session)
    assert.are.equal(constants.RECOVERY_STATUS.READY, session.recoveryStatus)
    local snapshot = nil
    for _, message in ipairs(state.clientMessages) do
      if message.type == constants.MESSAGE_TYPES.SYNC_SNAPSHOT and message.requestId == "req-analytics-fail" then
        snapshot = message
      end
    end
    assert.is_not_nil(snapshot)
    assert.are.equal(0, #state.analyticsService.custom)

    local choice = assert(combat_protocol.build_ship_action(
      session.entryId,
      session.voyageId,
      "op-analytics-choice",
      { action = "choose_skill", choiceNumber = 1, skillId = 10 },
      session.connectionEpoch
    ))
    state.remote.OnServerEvent:emit(state.player, choice)
    state.runService.PostSimulation:emit(0.1)
    state.runService.Heartbeat:emit(0)
    local intent = assert(combat_protocol.build_weapon_intent(
      session.entryId,
      session.voyageId,
      "op-analytics-fail",
      { weapon = "cannon", aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1 },
      session.connectionEpoch
    ))
    main.runtime:update_ship_pose("1001", { x = 0, y = 0, z = 0 }, 0)
    state.remote.OnServerEvent:emit(state.player, intent)
    state.runService.PostSimulation:emit(0.1)
    state.runService.Heartbeat:emit(0)
    local receipt = nil
    for _, message in ipairs(state.clientMessages) do
      if message.type == constants.MESSAGE_TYPES.WEAPON_RECEIPT then
        receipt = message
      end
    end
    assert.is_not_nil(receipt)
    assert.is_true(receipt.accepted)
    assert.is_true(main.telemetryBridge:get_analytics_stats().sinkErrorCount >= 1)
  end)

  it("真实主档购买结算经 progression 写回触发已确认经济流水且三扩展字段合法", function()
    local gameObject, state = make_m4_host_game({ isStudio = false })
    state.players[#state.players + 1] = state.player
    local storageKey = profile_schema.build_storage_key("1001", "player")
    local record = make_seed_profile_record("1001", 0, 0)
    record.wallet.beriBalance = 100000
    state.dataStoreBuckets["se_cannon100_m0_profiles:production"] = { [storageKey] = record }
    local main = load_server_main(gameObject, state)
    local validRequest = protocol.build_sync_request("req-economy")
    validRequest.releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
    state.remote.OnServerEvent:emit(state.player, validRequest)
    local session = main.runtime.registry.sessionsByAccount["1001"]
    assert.is_not_nil(session)
    assert.are.equal(constants.RECOVERY_STATUS.READY, session.recoveryStatus)

    local choice = assert(combat_protocol.build_ship_action(
      session.entryId,
      session.voyageId,
      "op-economy-choice",
      { action = "choose_skill", choiceNumber = 1, skillId = 10 },
      session.connectionEpoch
    ))
    state.remote.OnServerEvent:emit(state.player, choice)
    state.runService.PostSimulation:emit(0.1)
    state.runService.Heartbeat:emit(0)
    local purchase = assert(combat_protocol.build_ship_action(
      session.entryId,
      session.voyageId,
      "op-economy-buy",
      { action = "purchase_ammo", ammoId = 2 },
      session.connectionEpoch
    ))
    state.remote.OnServerEvent:emit(state.player, purchase)
    state.runService.PostSimulation:emit(0.1)
    state.runService.Heartbeat:emit(0)

    assert.are.equal(1, #state.analyticsService.economy)
    local economy = state.analyticsService.economy[1]
    assert.are.equal(state.player, economy.player)
    assert.are.equal("Sink", economy.flowType)
    assert.are.equal("beri", economy.currencyType)
    assert.is_true(economy.amount > 0)
    assert.is_true(economy.endingBalance < 100000)
    assert.are.equal("AmmoPurchase", economy.transactionType)
    assert.are.equal("2", economy.itemSku)
    local keys = {}
    for key, value in pairs(economy.customData) do
      keys[#keys + 1] = key
      assert.are.equal("string", type(value))
    end
    table.sort(keys)
    assert.are.same({ "CustomField01", "CustomField02", "CustomField03" }, keys)
  end)
end)

local function make_m4_client_game()
  local state = { sent = {}, bindings = {}, statusChanges = 0 }
  local remote = { OnClientEvent = ordered_signal() }
  function remote:FireServer(payload)
    state.sent[#state.sent + 1] = payload
    if type(state.onFireServer) == "function" then
      state.onFireServer(payload)
    end
  end
  local localPlayer = {
    Character = nil,
    CharacterAdded = ordered_signal(),
    CharacterRemoving = ordered_signal(),
  }
  local services = {
    Players = { LocalPlayer = localPlayer },
    RunService = {
      Heartbeat = ordered_signal(),
      IsStudio = function() return true end,
    },
    ReplicatedStorage = {
      FindFirstChild = function(_, name)
        if name == constants.REMOTE_EVENT_NAME then
          return remote
        end
        return nil
      end,
    },
  }
  local guidSeq = 0
  local gameObject = {
    IsLoaded = function() return true end,
    GetService = function(_, name) return services[name] end,
    GenerateGUID = function()
      guidSeq = guidSeq + 1
      return "m4-client-guid-" .. tostring(guidSeq)
    end,
  }
  state.remote = remote
  return gameObject, state
end

local function load_m4_client_main(gameObject, state)
  local applied = {}
  local baseHooks = {
    onSnapshotApplied = function(_, snapshot)
      applied[#applied + 1] = snapshot
    end,
    onBindPresentation = function(_, info)
      state.bindings[#state.bindings + 1] = info
    end,
    onSyncStatusChanged = function()
      state.statusChanges = state.statusChanges + 1
    end,
  }
  local stubs = {
    ["client.host.ship_presentation"] = {
      create = function() return { hooks = baseHooks } end,
    },
    ["client.host.reward_presenter"] = {
      new = function() return {} end,
      compose_runtime_hooks = function(_, hooks) return hooks end,
    },
    ["client.host.shop_panel"] = {
      create = function() return {} end,
      compose_runtime_hooks = function(_, hooks) return hooks end,
    },
    ["client.host.combat_hud"] = {
      new = function() return {} end,
      compose_runtime_hooks = function(_, hooks) return hooks end,
    },
    ["client.host.skill_panel"] = {
      create = function() return {} end,
      compose_runtime_hooks = function(_, hooks) return hooks end,
    },
    ["client.host.revival_panel"] = {
      attach = function(_, hooks) return { hooks = hooks } end,
    },
  }
  local env = make_host_env(gameObject, { __stubs = stubs })
  stubs["client.host.runtime"] = load_host_module("client/host/runtime.lua", env)
  local main = load_host_module("client/main.lua", env)
  state.applied = applied
  return main
end

local function build_m4_client_snapshot(requestId, peerHandshake)
  local snapshot = protocol.build_sync_snapshot({
    requestId = requestId,
    recoveryStatus = constants.RECOVERY_STATUS.RECOVERING,
    entryId = "entry-m4",
    snapshotVersion = 1,
    connectionEpoch = 1,
    controllable = false,
  })
  snapshot.releaseHandshake = peerHandshake
  return snapshot
end

describe("client/main (M4-B1 版本握手接入)", function()
  it("启动横幅与首个 sync_request 均携带发布清单，协议构造函数启动后还原且后续同步请求仍带清单", function()
    local originalBuildSyncRequest = protocol.build_sync_request
    local gameObject, state = make_m4_client_game()
    local main = load_m4_client_main(gameObject, state)

    assert.are.equal("client", main.side)
    assert.are.equal("client", main.banner.side)
    assert.are.equal(constants.SIDES.CLIENT, main.releaseHandshake.side)
    assert.are.equal(release_manifest.fingerprint(), main.releaseHandshake.fingerprint)
    assert.is_true(release_manifest.verify_banner_fields(main.banner).ok)
    assert.is_false(main.releaseGate.ok)
    assert.is_false(main.releaseGate.verified)
    assert.are.equal("awaiting_server_handshake", main.releaseGate.reason)
    assert.is_not_nil(main.runtime)
    assert.is_not_nil(main.shipPresentation)
    assert.is_not_nil(main.shopPanel)
    assert.is_not_nil(main.combatHud)
    assert.is_not_nil(main.rewardPresenter)
    assert.is_not_nil(main.skillPanel)
    assert.is_not_nil(main.revivalPanel)

    assert.are.equal(1, #state.sent)
    local first = state.sent[1]
    assert.are.equal(constants.MESSAGE_TYPES.SYNC_REQUEST, first.type)
    assert.is_table(first.releaseHandshake)
    assert.are.equal("client", first.releaseHandshake.side)
    assert.is_true(release_manifest.verify(
      release_manifest.build_handshake(constants.SIDES.SERVER),
      first.releaseHandshake
    ).ok)

    local plain = protocol.build_sync_request("req-after-boot")
    assert.are.equal(originalBuildSyncRequest, protocol.build_sync_request)
    assert.is_nil(plain.releaseHandshake)
    main.runtime:send_message(plain)
    assert.are.equal(2, #state.sent)
    assert.are.equal(main.releaseHandshake, state.sent[2].releaseHandshake)
  end)

  it("同步回送首包在发送调用内先验版再应用快照，不依赖首包异步到达", function()
    local gameObject, state = make_m4_client_game()
    local serverHandshake = release_manifest.build_handshake(constants.SIDES.SERVER)
    state.onFireServer = function(payload)
      if payload.type == constants.MESSAGE_TYPES.SYNC_REQUEST then
        state.remote.OnClientEvent:emit(build_m4_client_snapshot(payload.requestId, serverHandshake))
      end
    end
    local main = load_m4_client_main(gameObject, state)

    assert.are.equal(1, #state.sent)
    assert.is_true(main.releaseGate.ok)
    assert.is_true(main.releaseGate.verified)
    assert.are.equal(1, #state.applied)
    assert.is_nil(main.releaseGate.reason)
    assert.is_falsy(main.runtime.stopped)
  end)

  it("服务端快照清单一致时握手通过并正常应用快照", function()
    local gameObject, state = make_m4_client_game()
    local main = load_m4_client_main(gameObject, state)
    local requestId = state.sent[1].requestId
    local serverHandshake = release_manifest.build_handshake(constants.SIDES.SERVER)

    state.remote.OnClientEvent:emit(build_m4_client_snapshot(requestId, serverHandshake))

    assert.is_true(main.releaseGate.ok)
    assert.is_true(main.releaseGate.verified)
    assert.is_nil(main.releaseGate.reason)
    assert.are.equal(0, #main.releaseGate.mismatches)
    assert.are.equal(1, #state.applied)
    assert.are.equal("entry-m4", state.applied[1].entryId)
    assert.is_falsy(main.runtime.stopped)
  end)

  it("服务端快照清单任一版本不一致时拒绝并停止运行时且不应用快照", function()
    local gameObject, state = make_m4_client_game()
    local main = load_m4_client_main(gameObject, state)
    local requestId = state.sent[1].requestId
    local tamperedVersions = release_manifest.get_versions()
    tamperedVersions.build = constants.BUILD_TAG .. "-tampered"
    local badHandshake = release_manifest.build_handshake(constants.SIDES.SERVER, tamperedVersions)

    state.remote.OnClientEvent:emit(build_m4_client_snapshot(requestId, badHandshake))

    assert.is_false(main.releaseGate.ok)
    assert.is_false(main.releaseGate.verified)
    assert.are.equal("release_mismatch", main.releaseGate.reason)
    assert.are.equal("build", main.releaseGate.mismatches[1].kind)
    assert.are.equal(constants.BUILD_TAG, main.releaseGate.mismatches[1].localValue)
    assert.are.equal(constants.BUILD_TAG .. "-tampered", main.releaseGate.mismatches[1].peerValue)
    assert.is_true(main.runtime.stopped)
    assert.are.equal(0, #state.applied)
    assert.are.equal(0, #state.bindings)
    assert.are.equal(1, #state.sent)
    assert.is_nil(main.runtime.syncState.currentSnapshot)
    assert.is_false(main.runtime.syncState.hasAuthorizedShip)
    assert.is_nil(main.runtime.syncState.activeEntryId)
    assert.is_true(main.runtime.syncState.awaitingSnapshot)
  end)

  it("服务端快照缺失发布清单时拒绝并停止运行时且不应用快照", function()
    local gameObject, state = make_m4_client_game()
    local main = load_m4_client_main(gameObject, state)
    local requestId = state.sent[1].requestId

    state.remote.OnClientEvent:emit(build_m4_client_snapshot(requestId, nil))

    assert.is_false(main.releaseGate.ok)
    assert.is_false(main.releaseGate.verified)
    assert.are.equal("missing_release_handshake", main.releaseGate.reason)
    assert.is_true(main.runtime.stopped)
    assert.are.equal(0, #state.applied)
    assert.are.equal(0, #state.bindings)
    assert.are.equal(1, #state.sent)
    assert.is_nil(main.runtime.syncState.currentSnapshot)
    assert.is_false(main.runtime.syncState.hasAuthorizedShip)
    assert.is_nil(main.runtime.syncState.activeEntryId)
    assert.is_true(main.runtime.syncState.awaitingSnapshot)
  end)

  it("已验版后重试应答缺失清单仍重新校验并拒绝，保留旧快照且不额外发包或绑定表现", function()
    local gameObject, state = make_m4_client_game()
    local main = load_m4_client_main(gameObject, state)
    local serverHandshake = release_manifest.build_handshake(constants.SIDES.SERVER)
    local firstRequestId = state.sent[1].requestId
    state.remote.OnClientEvent:emit(build_m4_client_snapshot(firstRequestId, serverHandshake))
    assert.is_true(main.releaseGate.verified)
    local appliedBefore = #state.applied
    local snapshotBefore = main.runtime.syncState.currentSnapshot
    local bindingsBefore = #state.bindings

    local retry = main.runtime:retry_sync()
    assert.are.equal("send_sync_request", retry.action)
    local retryRequestId = retry.requestId
    assert.are_not.equal(firstRequestId, retryRequestId)
    local sentBeforeReject = #state.sent
    state.remote.OnClientEvent:emit(build_m4_client_snapshot(retryRequestId, nil))

    assert.is_false(main.releaseGate.ok)
    assert.is_false(main.releaseGate.verified)
    assert.are.equal("missing_release_handshake", main.releaseGate.reason)
    assert.is_true(main.runtime.stopped)
    assert.are.equal(appliedBefore, #state.applied)
    assert.are.equal(bindingsBefore, #state.bindings)
    assert.are.equal(sentBeforeReject, #state.sent)
    assert.are.equal(snapshotBefore, main.runtime.syncState.currentSnapshot)
    assert.are.equal(firstRequestId, main.runtime.syncState.currentSnapshot.requestId)
    assert.is_true(main.runtime.syncState.awaitingSnapshot)
  end)

  it("真实协议头或构建版本不一致时拒绝并停止运行时且不写快照状态", function()
    local cases = {
      { field = "protocolVersion", value = constants.PROTOCOL_VERSION - 1, kind = "protocol" },
      { field = "buildTag", value = constants.BUILD_TAG .. "-header-mismatch", kind = "build" },
    }
    for _, case in ipairs(cases) do
      local gameObject, state = make_m4_client_game()
      local main = load_m4_client_main(gameObject, state)
      local requestId = state.sent[1].requestId
      local snapshot = build_m4_client_snapshot(
        requestId,
        release_manifest.build_handshake(constants.SIDES.SERVER)
      )
      snapshot[case.field] = case.value
      state.remote.OnClientEvent:emit(snapshot)

      assert.is_false(main.releaseGate.ok, case.field)
      assert.is_false(main.releaseGate.verified, case.field)
      assert.are.equal("release_mismatch", main.releaseGate.reason, case.field)
      assert.are.equal(case.kind, main.releaseGate.mismatches[1].kind, case.field)
      assert.is_true(main.runtime.stopped, case.field)
      assert.are.equal(0, #state.applied, case.field)
      assert.are.equal(0, #state.bindings, case.field)
      assert.are.equal(1, #state.sent, case.field)
      assert.is_nil(main.runtime.syncState.currentSnapshot, case.field)
      assert.is_true(main.runtime.syncState.awaitingSnapshot, case.field)
    end
  end)

  it("SYNC_REJECTED 发布原因停止运行时并记录 releaseGate，普通拒绝只更新同步状态", function()
    local gameObject, state = make_m4_client_game()
    local main = load_m4_client_main(gameObject, state)
    local requestId = state.sent[1].requestId
    state.remote.OnClientEvent:emit(protocol.build_sync_rejected(
      requestId,
      "release_mismatch",
      "missing_release_handshake"
    ))

    assert.is_false(main.releaseGate.ok)
    assert.is_false(main.releaseGate.verified)
    assert.are.equal("release_mismatch", main.releaseGate.reason)
    assert.is_true(main.runtime.stopped)
    assert.is_nil(main.runtime.syncState.currentSnapshot)
    assert.are.equal(0, #state.applied)
    assert.are.equal(0, #state.bindings)
    assert.are.equal(1, #state.sent)

    local secondGame, secondState = make_m4_client_game()
    local secondMain = load_m4_client_main(secondGame, secondState)
    local secondRequestId = secondState.sent[1].requestId
    secondState.remote.OnClientEvent:emit(protocol.build_sync_rejected(
      secondRequestId,
      "invalid_payload"
    ))
    assert.is_falsy(secondMain.runtime.stopped)
    assert.are.equal(constants.RECOVERY_STATUS.FAILED, secondMain.runtime.syncState.recoveryStatus)
    assert.are.equal("invalid_payload", secondMain.runtime.syncState.lastRejectReason)
    assert.is_true(secondState.statusChanges >= 1)
    assert.is_nil(secondMain.runtime.syncState.currentSnapshot)
  end)

  it("同步回送坏首包或发布拒绝在发送调用内安全停机，不抛错且跳过启动尾部监听", function()
    for _, variant in ipairs({ "missing", "mismatch", "rejected" }) do
      local gameObject, state = make_m4_client_game()
      state.onFireServer = function(payload)
        if payload.type ~= constants.MESSAGE_TYPES.SYNC_REQUEST then return end
        if variant == "rejected" then
          state.remote.OnClientEvent:emit(protocol.build_sync_rejected(
            payload.requestId,
            "release_mismatch",
            "missing_release_handshake"
          ))
          return
        end
        local peer = nil
        if variant == "mismatch" then
          local versions = release_manifest.get_versions()
          versions.build = constants.BUILD_TAG .. "-sync-bad"
          peer = release_manifest.build_handshake(constants.SIDES.SERVER, versions)
        end
        state.remote.OnClientEvent:emit(build_m4_client_snapshot(payload.requestId, peer))
      end
      local ok, main = pcall(load_m4_client_main, gameObject, state)
      assert.is_true(ok, variant .. ": " .. tostring(main))
      assert.is_true(main.runtime.stopped, variant)
      assert.is_false(main.releaseGate.ok, variant)
      assert.are.equal(0, #state.applied, variant)
      assert.are.equal(0, #state.bindings, variant)
      assert.are.equal(1, #state.sent, variant)
      if variant == "rejected" then
        assert.is_false(main.runtime.syncState.awaitingSnapshot, variant)
      else
        assert.is_true(main.runtime.syncState.awaitingSnapshot, variant)
      end
      assert.is_nil(main.runtime.syncState.currentSnapshot, variant)
      assert.are.equal(0, #main.runtime.connections, variant)
    end
  end)

  it("已验版后过期或旧连接代次快照即使清单损坏也先被协议筛掉，不误停当前连接", function()
    local gameObject, state = make_m4_client_game()
    local main = load_m4_client_main(gameObject, state)
    local requestId = state.sent[1].requestId
    local good = release_manifest.build_handshake(constants.SIDES.SERVER)
    state.remote.OnClientEvent:emit(build_m4_client_snapshot(requestId, good))
    assert.is_true(main.releaseGate.verified)
    assert.are.equal(1, #state.applied)
    local snapshotBefore = main.runtime.syncState.currentSnapshot

    local versions = release_manifest.get_versions()
    versions.build = constants.BUILD_TAG .. "-stale-bad"
    local bad = release_manifest.build_handshake(constants.SIDES.SERVER, versions)
    local staleSameVersion = build_m4_client_snapshot(requestId, bad)
    state.remote.OnClientEvent:emit(staleSameVersion)

    local staleEpoch = build_m4_client_snapshot("server-push", bad)
    staleEpoch.connectionEpoch = 0
    staleEpoch.snapshotVersion = 99
    state.remote.OnClientEvent:emit(staleEpoch)

    assert.is_falsy(main.runtime.stopped)
    assert.is_true(main.releaseGate.verified)
    assert.is_true(main.releaseGate.ok)
    assert.are.equal(1, #state.applied)
    assert.are.equal(snapshotBefore, main.runtime.syncState.currentSnapshot)
  end)
end)

describe("M4-B1 真实双端消息链（server/main 与 client/host/runtime）", function()
  it("同版首包应答、异步读档 READY、Relay 重新验版换代、复活与状态推送均经统一握手被客户端应用", function()
    local gameObject, state = make_m4_host_game({
      manualTasks = true,
      forwardToServer = true,
      forwardToClient = true,
      withLocalPlayer = true,
      isStudio = false,
    })
    state.players[#state.players + 1] = state.player
    local server, env = load_server_main(gameObject, state)
    local applied, stops = {}, 0
    local clientModule = load_host_module("client/host/runtime.lua", env)
    local client = clientModule.start({
      releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT),
      requireReleaseHandshake = true,
      onSnapshotApplied = function(_, snapshot)
        applied[#applied + 1] = deep_copy(snapshot)
      end,
      onStop = function()
        stops = stops + 1
      end,
    })

    assert.is_false(client.stopped)
    assert.is_true(client.releaseGate.verified)
    assert.are.equal(1, #applied)
    assert.are.equal(constants.RECOVERY_STATUS.RECOVERING, applied[1].recoveryStatus)
    assert.are.equal(server.releaseHandshake.fingerprint, applied[1].releaseHandshake.fingerprint)
    assert.are.equal(constants.SIDES.SERVER, applied[1].releaseHandshake.side)
    local session = server.runtime.registry.sessionsByAccount["1001"]
    assert.is_not_nil(session)
    assert.are.equal(constants.RECOVERY_STATUS.RECOVERING, session.recoveryStatus)

    state:flush_tasks()
    assert.are.equal(constants.RECOVERY_STATUS.READY, session.recoveryStatus)
    assert.is_true(#applied >= 2)
    assert.are.equal(constants.RECOVERY_STATUS.READY, applied[#applied].recoveryStatus)
    assert.is_not_nil(applied[#applied].voyageId)
    assert.is_true(client.syncState.hasAuthorizedShip)

    local beforeRelay = #applied
    local epochBefore = session.connectionEpoch
    state.player.OnRelay:emit()
    local retry = client:retry_sync()
    assert.are.equal("send_sync_request", retry.action)
    local afterRelay = server.runtime.registry.sessionsByAccount["1001"]
    assert.is_true(afterRelay.connectionEpoch > epochBefore)
    assert.is_true(afterRelay.state ~= constants.SESSION_STATE.DISCONNECTED)
    assert.is_true(server.runtime.pendingConnections["1001"].verified)
    assert.is_true(#applied > beforeRelay)
    assert.are.equal(retry.requestId, applied[#applied].requestId)
    assert.are.equal(afterRelay.connectionEpoch, applied[#applied].connectionEpoch)
    assert.is_true(client.releaseGate.verified)
    assert.is_false(client.stopped)

    local beforeState = #applied
    local versionBefore = afterRelay.snapshotVersion
    server.runtime:update_kill_state("1001", afterRelay.entryId, { streak = 3 })
    assert.are.equal(beforeState + 1, #applied)
    assert.is_true(applied[#applied].snapshotVersion > versionBefore)
    assert.are.equal(3, applied[#applied].combat.streak)
    assert.are.equal(server.releaseHandshake.fingerprint, applied[#applied].releaseHandshake.fingerprint)

    local beforeRevive = #applied
    afterRelay.combat.death = { id = "death-chain-1", reviveAt = state.clock + 30 }
    local reviveProfile = make_seed_profile_record("1001", 0, 0)
    reviveProfile.statistics = reviveProfile.statistics or {}
    reviveProfile.statistics.entry = reviveProfile.statistics.entry or {}
    reviveProfile.statistics.entry.bountyEarned = 0
    local respawn = server.runtime:respawn(afterRelay, {
      deathId = "death-chain-1",
      voyageId = "voyage-chain-revive",
      shieldDurationSeconds = 5,
      profile = reviveProfile,
    }, state.clock)
    assert.are.equal("spawned", respawn.action)
    assert.are.equal(beforeRevive, #applied)
    state.runService.Heartbeat:emit(0)
    assert.are.equal(beforeRevive + 1, #applied)
    assert.are.equal("voyage-chain-revive", applied[#applied].voyageId)
    assert.is_nil(applied[#applied].combat.death)
    assert.are.equal(server.releaseHandshake.fingerprint, applied[#applied].releaseHandshake.fingerprint)
    assert.is_true(client.syncState.hasAuthorizedShip)
    assert.are.equal(0, stops)
  end)

  it("版本不一致的首包被服务端拒绝且不建会话、不触发恢复与埋点，客户端不应用任何快照", function()
    local gameObject, state = make_m4_host_game({
      manualTasks = true,
      forwardToServer = true,
      forwardToClient = true,
      withLocalPlayer = true,
      isStudio = false,
    })
    state.players[#state.players + 1] = state.player
    local server, env = load_server_main(gameObject, state)
    local applied = {}
    local versions = release_manifest.get_versions()
    versions.build = constants.BUILD_TAG .. "-client-bad"
    local clientModule = load_host_module("client/host/runtime.lua", env)
    local client = clientModule.start({
      releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT, versions),
      requireReleaseHandshake = true,
      onSnapshotApplied = function(_, snapshot)
        applied[#applied + 1] = snapshot
      end,
    })
    assert.is_true(client.stopped)
    assert.is_false(client.releaseGate.ok)
    assert.are.equal(0, #applied)
    assert.is_nil(server.runtime.registry.sessionsByAccount["1001"])
    assert.is_nil(server.runtime.playersByAccount["1001"])
    assert.are.equal(0, #state.pendingTasks)
    assert.are.equal(0, #state.analyticsService.custom)
  end)
end)
