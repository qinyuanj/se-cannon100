-- M4-B1 观测薄桥接层：连接 LogService.MessageOut 与 AnalyticsService，聚合、重入防护与埋点守卫委托 telemetry_guard。
local telemetry_guard = require("server.rules.telemetry_guard")

local telemetry_bridge = {}

telemetry_bridge.MESSAGE_TYPES = telemetry_guard.MESSAGE_TYPES
telemetry_bridge.EVENTS = telemetry_guard.EVENTS

local BridgeMethods = {}
BridgeMethods.__index = BridgeMethods

local function resolve_service(name)
  local ok, service = pcall(function()
    return game:GetService(name)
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
  local logService = cfg.logService
  if logService == nil then
    logService = resolve_service("LogService")
  end
  local analyticsService = cfg.analyticsService
  if analyticsService == nil then
    analyticsService = resolve_service("AnalyticsService")
  end

  local state = {
    logService = logService,
    analyticsService = analyticsService,
    disposed = false,
    connection = nil,
    connectionErrorCount = 0,
    lastConnectionError = nil,
    now = cfg.now,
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
    return false
  end
  local messageOut = logService.MessageOut
  if messageOut == nil or type(messageOut.Connect) ~= "function" then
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
