-- M4-B1 观测薄桥接层：连接 LogService.MessageOut 与 AnalyticsService，聚合、重入防护与埋点守卫委托 telemetry_guard。
local telemetry_guard = require("server.rules.telemetry_guard")

local telemetry_bridge = {}

telemetry_bridge.MESSAGE_TYPES = telemetry_guard.MESSAGE_TYPES
telemetry_bridge.EVENTS = telemetry_guard.EVENTS

local BridgeMethods = {}
BridgeMethods.__index = BridgeMethods

local function resolve_service(gameObject, name)
  if gameObject == nil then
    return nil
  end
  local ok, service = pcall(function()
    return gameObject:GetService(name)
  end)
  if ok then
    return service
  end
  return nil
end

local function disconnect_connection(connection)
  if connection ~= nil and type(connection.Disconnect) == "function" then
    pcall(function()
      connection:Disconnect()
    end)
  end
end

function telemetry_bridge.new(config)
  local cfg = type(config) == "table" and config or {}
  local gameObject = cfg.game
  if gameObject == nil then
    gameObject = game
  end
  local logService = cfg.logService
  if logService == nil then
    logService = resolve_service(gameObject, "LogService")
  end
  local analyticsService = cfg.analyticsService
  if analyticsService == nil then
    analyticsService = resolve_service(gameObject, "AnalyticsService")
  end

  local state = {
    logService = logService,
    analyticsService = analyticsService,
    EVENTS = telemetry_guard.EVENTS,
    disposed = false,
    connection = nil,
    connectionErrorCount = 0,
    lastConnectionError = nil,
    now = cfg.now,
    firstSpawnByEntry = {},
    firstCombatByEntry = {},
  }
  state.aggregator = telemetry_guard.new_log_aggregator({
    capturedTypes = cfg.capturedTypes,
    buildTag = cfg.buildTag,
    runId = cfg.runId,
    scene = cfg.scene,
    operationId = cfg.operationId,
    signatureResolver = cfg.signatureResolver,
    onAggregate = cfg.onAggregate,
  })
  state.analyticsGuard = telemetry_guard.new_analytics_guard({
    analytics = analyticsService,
  })
  setmetatable(state, BridgeMethods)
  state:_connect_log_service()
  return state
end

function BridgeMethods:_now_seconds()
  if type(self.now) ~= "function" then
    return nil
  end
  local ok, value = pcall(self.now)
  if ok and type(value) == "number" and value == value then
    return value
  end
  return nil
end

function BridgeMethods:_connect_log_service()
  if self.disposed then
    return false
  end
  local logService = self.logService
  if logService == nil then
    self.connectionErrorCount = self.connectionErrorCount + 1
    self.lastConnectionError = "log_service_unavailable"
    return false
  end
  local messageOut = logService.MessageOut
  if messageOut == nil or type(messageOut.Connect) ~= "function" then
    self.connectionErrorCount = self.connectionErrorCount + 1
    self.lastConnectionError = "message_out_unavailable"
    return false
  end
  local okConnect, connection = pcall(function()
    return messageOut:Connect(function(message, messageType)
      if self.disposed then
        return
      end
      local okHandle, err = pcall(function()
        self.aggregator:on_message_out(message, messageType, nil, self:_now_seconds())
      end)
      if not okHandle then
        self.connectionErrorCount = self.connectionErrorCount + 1
        self.lastConnectionError = tostring(err)
      end
    end)
  end)
  if not okConnect or connection == nil then
    self.connectionErrorCount = self.connectionErrorCount + 1
    self.lastConnectionError = okConnect and "connect_returned_nil" or tostring(connection)
    return false
  end
  self.connection = connection
  return true
end

function BridgeMethods:get_log_snapshot()
  return self.aggregator:snapshot()
end

function BridgeMethods:flush_logs()
  return self.aggregator:flush()
end

function BridgeMethods:get_log_stats()
  local stats = self.aggregator:get_stats()
  stats.connectionErrorCount = self.connectionErrorCount
  stats.lastConnectionError = self.lastConnectionError
  return stats
end

function BridgeMethods:log_custom_event(params)
  return self.analyticsGuard:log_custom_event(params)
end

function BridgeMethods:log_economy_event(params)
  return self.analyticsGuard:log_economy_event(params)
end

function BridgeMethods:_safe_custom_event(params)
  local ok, result = pcall(function()
    return self.analyticsGuard:log_custom_event(params)
  end)
  if not ok then
    return { ok = false, sent = false, blocked = false, reason = "guard_error", error = tostring(result) }
  end
  return result
end

function BridgeMethods:_safe_economy_event(params)
  local ok, result = pcall(function()
    return self.analyticsGuard:log_economy_event(params)
  end)
  if not ok then
    return { ok = false, sent = false, blocked = false, reason = "guard_error", error = tostring(result) }
  end
  return result
end

local function event_fields(session)
  local info = type(session) == "table" and session or {}
  return {
    CustomField01 = tostring(info.entryId or "unknown"),
    CustomField02 = tostring(info.actorKind or "player"),
    CustomField03 = tostring(info.recoveryStatus or "unknown"),
  }
end

function BridgeMethods:record_player_event(eventName, player, session)
  local info = type(session) == "table" and session or {}
  local actorKind = info.actorKind or "player"
  return self:_safe_custom_event({
    player = player,
    eventName = eventName,
    value = 1,
    actorKind = actorKind,
    accountKey = info.accountKey,
    isLocalBot = actorKind ~= "player" or nil,
    customData = event_fields(info),
  })
end

function BridgeMethods:record_first_spawn(player, session)
  local info = type(session) == "table" and session or {}
  local key = tostring(info.accountKey or "") .. ":" .. tostring(info.entryId or "")
  if self.firstSpawnByEntry[key] then
    return { ok = true, skipped = true, reason = "duplicate" }
  end
  self.firstSpawnByEntry[key] = true
  return self:record_player_event(self.EVENTS.FIRST_SPAWN, player, session)
end

function BridgeMethods:record_first_combat(player, session)
  local info = type(session) == "table" and session or {}
  local key = tostring(info.accountKey or "") .. ":" .. tostring(info.entryId or "")
  if self.firstCombatByEntry[key] then
    return { ok = true, skipped = true, reason = "duplicate" }
  end
  self.firstCombatByEntry[key] = true
  return self:record_player_event(self.EVENTS.FIRST_COMBAT, player, session)
end

function BridgeMethods:record_revive(player, session)
  return self:record_player_event(self.EVENTS.REVIVE, player, session)
end

function BridgeMethods:record_confirmed_economy(player, params)
  local input = type(params) == "table" and params or {}
  local session = input.session
  local actorKind = (session and session.actorKind) or input.actorKind or "player"
  return self:_safe_economy_event({
    player = player,
    confirmed = input.confirmed == true,
    flowType = input.flowType,
    currencyType = input.currencyType,
    amount = input.amount,
    endingBalance = input.endingBalance,
    transactionType = input.transactionType,
    itemSku = input.itemSku,
    actorKind = actorKind,
    accountKey = (session and session.accountKey) or input.accountKey,
    isLocalBot = actorKind ~= "player" or input.isLocalBot == true or nil,
    isSimulated = input.isSimulated == true or nil,
    providerKind = input.providerKind,
    customData = {
      CustomField01 = tostring((session and session.entryId) or input.entryId or "unknown"),
      CustomField02 = tostring(input.currencyType or "unknown"),
      CustomField03 = tostring(input.transactionType or "unknown"),
    },
  })
end

function BridgeMethods:get_analytics_stats()
  return self.analyticsGuard:get_stats()
end

function BridgeMethods:dispose()
  if self.disposed then
    return
  end
  self.disposed = true
  disconnect_connection(self.connection)
  self.connection = nil
end

return telemetry_bridge
