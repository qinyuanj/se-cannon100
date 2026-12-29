-- M4-B1 关服薄桥接层：独立模式封装 BindToClose 30 秒排空；委托模式由 datastore_bridge 持有唯一绑定与真实任务报告，本层只转发并保留同一份报告。
local shutdown_orchestrator = require("server.rules.shutdown_orchestrator")

local shutdown_bridge = {}

shutdown_bridge.BIND_TO_CLOSE_TIMEOUT_SECONDS = shutdown_orchestrator.BIND_TO_CLOSE_TIMEOUT_SECONDS
shutdown_bridge.PHASES = shutdown_orchestrator.PHASES
shutdown_bridge.TASK_STATUS = shutdown_orchestrator.TASK_STATUS
shutdown_bridge.MODES = {
  STANDALONE = "standalone",
  DELEGATED = "delegated",
}

function shutdown_bridge.build_startup_health(attachResult)
  local health = {
    ok = true,
    shutdownBound = true,
    restartBound = true,
    reasons = {},
  }
  if type(attachResult) == "table" and attachResult.ok == false then
    health.ok = false
    health.shutdownBound = false
    health.reasons[#health.reasons + 1] = "bind_to_close_unavailable"
  end
  if type(attachResult) == "table" and attachResult.restartBound == false then
    health.restartBound = false
    health.reasons[#health.reasons + 1] = "restart_signal_unavailable"
  end
  return health
end

local function copy_startup_health(health)
  local copy = {
    ok = health.ok,
    shutdownBound = health.shutdownBound,
    restartBound = health.restartBound,
    reasons = {},
  }
  for index = 1, #(health.reasons or {}) do
    copy.reasons[index] = health.reasons[index]
  end
  return copy
end

function shutdown_bridge.install_lifecycle(hooks, components)
  assert(type(hooks) == "table", "hooks must be a table")
  local cfg = type(components) == "table" and components or {}
  local baseOnStop = hooks.onStop
  local released = false
  hooks.onStop = function(runtimeInstance)
    if released then
      return
    end
    released = true
    local telemetryBridge = cfg.telemetryBridge
    if telemetryBridge ~= nil then
      if type(telemetryBridge.flush_pending) == "function" then
        telemetryBridge:flush_pending()
      end
      if type(telemetryBridge.dispose) == "function" then
        telemetryBridge:dispose()
      end
    end
    local configBridge = cfg.configBridge
    if configBridge ~= nil and type(configBridge.dispose) == "function" then
      configBridge:dispose()
    end
    local shutdownBridge = cfg.shutdownBridge
    if shutdownBridge ~= nil and type(shutdownBridge.release) == "function" then
      shutdownBridge:release()
    end
    if type(baseOnStop) == "function" then
      baseOnStop(runtimeInstance)
    end
  end
  return {
    is_released = function()
      return released
    end,
  }
end

local BridgeMethods = {}
BridgeMethods.__index = BridgeMethods

local function is_finite_number(value)
  return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function copy_shallow(source)
  local copy = {}
  if type(source) == "table" then
    for key, value in pairs(source) do
      copy[key] = value
    end
  end
  return copy
end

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

function shutdown_bridge.new(config)
  local cfg = type(config) == "table" and config or {}
  local gameObject = cfg.game
  if gameObject == nil then
    gameObject = game
  end
  local configuredWait = is_finite_number(cfg.maxCloseWaitSeconds) and cfg.maxCloseWaitSeconds > 0
    and cfg.maxCloseWaitSeconds
    or shutdown_bridge.BIND_TO_CLOSE_TIMEOUT_SECONDS
  local maxCloseWaitSeconds = math.min(configuredWait, shutdown_bridge.BIND_TO_CLOSE_TIMEOUT_SECONDS)
  local stepIntervalSeconds = is_finite_number(cfg.stepIntervalSeconds) and cfg.stepIntervalSeconds > 0
    and cfg.stepIntervalSeconds
    or shutdown_orchestrator.DEFAULT_CLOSE_STEP_SECONDS

  local profileBridge = cfg.profileBridge or cfg.datastoreBridge
  local context = cfg.bootContext or (profileBridge and profileBridge.bootContext) or nil
  local world = cfg.world
  local taskService = cfg.taskService
  if context ~= nil then
    world = world or context.world
    taskService = taskService or (type(context.get_service) == "function"
      and context:get_service("Task") or nil)
  else
    world = world or resolve_service(gameObject, "World")
    taskService = taskService or resolve_service(gameObject, "Task")
  end
  local state = {
    game = gameObject,
    world = world,
    taskService = taskService,
    runtime = cfg.runtime,
    profileBridge = profileBridge,
    now = cfg.now,
    executor = cfg.executor,
    onTick = cfg.onTick,
    onReport = cfg.onReport,
    maxCloseWaitSeconds = maxCloseWaitSeconds,
    stepIntervalSeconds = stepIntervalSeconds,
    attached = false,
    attachResult = nil,
    mode = nil,
    connections = {},
    restartScheduled = false,
    restartInfo = nil,
    closeStartedAt = nil,
    closeDeadline = nil,
    finalizing = false,
    lastReport = nil,
    closeGeneration = 0,
    releasePending = false,
    listenersInstalled = false,
    health = nil,
    startupHealth = nil,
    previousCloseReportListener = nil,
    previousCloseRestartListener = nil,
    orchestratorConfig = {
      maxCloseWaitSeconds = maxCloseWaitSeconds,
      staggerBatchSize = cfg.staggerBatchSize,
      staggerIntervalSeconds = cfg.staggerIntervalSeconds,
    },
  }
  state.orchestrator = shutdown_orchestrator.new(state.orchestratorConfig)
  return setmetatable(state, BridgeMethods)
end

function BridgeMethods:_now()
  if type(self.now) == "function" then
    local ok, value = pcall(self.now)
    if ok and is_finite_number(value) then
      return value
    end
  end
  local world = self.world
  if world ~= nil and type(world.GetServerTime) == "function" then
    local ok, value = pcall(function()
      return world:GetServerTime()
    end)
    if ok and is_finite_number(value) then
      return value
    end
  end
  return 0
end

function BridgeMethods:_wait(seconds)
  local taskService = self.taskService
  if taskService ~= nil and type(taskService.Wait) == "function" then
    local ok = pcall(function()
      taskService:Wait(seconds)
    end)
    return ok
  end
  return false
end

function BridgeMethods:get_phase()
  if self.mode == shutdown_bridge.MODES.DELEGATED then
    if self.lastReport ~= nil then
      return shutdown_orchestrator.PHASES.CLOSED
    end
    if self.profileBridge ~= nil and self.profileBridge.closing == true then
      return shutdown_orchestrator.PHASES.CLOSING
    end
    return shutdown_orchestrator.PHASES.RUNNING
  end
  return self.orchestrator:get_phase()
end

function BridgeMethods:accepting_new_operations()
  if self.mode == shutdown_bridge.MODES.DELEGATED then
    return self:get_phase() == shutdown_orchestrator.PHASES.RUNNING
  end
  return self.orchestrator:accepting_new_operations()
end

function BridgeMethods:register_inflight_settlement(params)
  if self.mode == shutdown_bridge.MODES.DELEGATED then
    return { ok = false, reason = "delegated_to_datastore_bridge" }
  end
  if self.orchestrator == nil then
    return { ok = false, reason = "not_attached" }
  end
  return self.orchestrator:register_inflight_settlement(params)
end

function BridgeMethods:register_account_release(params)
  if self.mode == shutdown_bridge.MODES.DELEGATED then
    return { ok = false, reason = "delegated_to_datastore_bridge" }
  end
  if self.orchestrator == nil then
    return { ok = false, reason = "not_attached" }
  end
  return self.orchestrator:register_account_release(params)
end

function BridgeMethods:complete_task(taskId, outcome, nowSeconds)
  if self.mode == shutdown_bridge.MODES.DELEGATED or self.orchestrator == nil then
    return { ok = false, reason = "delegated_to_datastore_bridge" }
  end
  return self.orchestrator:complete_task(taskId, outcome, nowSeconds or self:_now())
end

function BridgeMethods:on_server_restart_scheduled(restartTime, closeReason, attributes, nowSeconds)
  if self.mode == shutdown_bridge.MODES.DELEGATED then
    return { ok = false, reason = "delegated_to_datastore_bridge" }
  end
  if self.orchestrator == nil then
    return { ok = false, reason = "not_attached" }
  end
  local now = is_finite_number(nowSeconds) and nowSeconds or self:_now()
  local result = self.orchestrator:on_server_restart_scheduled(restartTime, closeReason, attributes, now)
  self.restartScheduled = true
  self.restartInfo = {
    restartTime = restartTime,
    closeReason = closeReason,
    attributes = copy_shallow(attributes),
    scheduledAtSeconds = now,
  }
  return result
end

function BridgeMethods:_connect_restart_signal(generation)
  local gameObject = self.game
  local signal = gameObject ~= nil and gameObject.ServerRestartScheduled or nil
  if signal == nil or type(signal.Connect) ~= "function" then
    return false
  end
  local ok, connection = pcall(function()
    return signal:Connect(function(restartTime, closeReason, attributes)
      if self.closeGeneration ~= generation then
        return nil
      end
      self:on_server_restart_scheduled(restartTime, closeReason, attributes)
    end)
  end)
  if not ok or connection == nil then
    return false
  end
  self.connections[#self.connections + 1] = connection
  return true
end

function BridgeMethods:_bind_engine_close(generation)
  local gameObject = self.game
  if gameObject == nil or type(gameObject.BindToClose) ~= "function" then
    return false
  end
  local ok = pcall(function()
    gameObject:BindToClose(function(closeReason)
      if self.closeGeneration ~= generation then
        return nil
      end
      self:bind_to_close(closeReason)
    end)
  end)
  return ok
end

function BridgeMethods:attach()
  if self.attached then
    return self.attachResult
  end
  self.attached = true
  local profileBridge = self.profileBridge
  if profileBridge ~= nil and type(profileBridge.bind_to_close) == "function" then
    self.mode = shutdown_bridge.MODES.DELEGATED
    -- datastore_bridge 唯一持有 BindToClose/ServerRestartScheduled 与真实排空报告。
    self.previousCloseReportListener = profileBridge.closeReportListener
    self.previousCloseRestartListener = profileBridge.closeRestartListener
    self.listenersInstalled = true
    profileBridge.closeReportListener = function(report)
      self.lastReport = report
      if self.releasePending then
        self:_release_delegated_listeners()
      end
    end
    profileBridge.closeRestartListener = function(restartTime, closeReason, attributes)
      self.restartScheduled = true
      self.restartInfo = {
        restartTime = restartTime,
        closeReason = closeReason,
        attributes = copy_shallow(attributes),
      }
    end
    local bindResult = profileBridge:bind_to_close(self.runtime)
    local bound = type(bindResult) ~= "table" or bindResult.ok ~= false
    if profileBridge.lastCloseReport ~= nil then
      self.lastReport = profileBridge.lastCloseReport
    end
    self.attachResult = {
      ok = bound,
      mode = self.mode,
      bindToCloseOwner = "datastore_bridge",
      alreadyBound = type(bindResult) == "table" and bindResult.alreadyBound == true,
      restartBound = type(bindResult) == "table" and bindResult.restartBound == true,
    }
  else
    self.mode = shutdown_bridge.MODES.STANDALONE
    self.orchestrator = shutdown_orchestrator.new(self.orchestratorConfig)
    self.closeGeneration = self.closeGeneration + 1
    local generation = self.closeGeneration
    local restartBound = self:_connect_restart_signal(generation)
    local bound = self:_bind_engine_close(generation)
    self.attachResult = {
      ok = bound,
      mode = self.mode,
      bindToCloseOwner = "shutdown_bridge",
      restartBound = restartBound,
    }
  end
  self.health = shutdown_bridge.build_startup_health(self.attachResult)
  self.startupHealth = copy_startup_health(self.health)
  if self.health.ok == false then
    print(string.format(
      "[se-cannon100] shutdown_bridge attach failed reasons=%s",
      table.concat(self.health.reasons, ",")
    ))
  elseif self.health.restartBound == false then
    print("[se-cannon100] shutdown_bridge restart signal unavailable restartBound=false")
  end
  return self.attachResult
end

function BridgeMethods:get_startup_health()
  if self.startupHealth == nil then
    return nil
  end
  return copy_startup_health(self.startupHealth)
end

function BridgeMethods:bind_to_close(closeReason)
  local delegatedBridge = self.profileBridge
  if self.mode == shutdown_bridge.MODES.DELEGATED and delegatedBridge ~= nil
    and type(delegatedBridge.trigger_close) == "function" then
    local report = delegatedBridge:trigger_close(closeReason)
    self.lastReport = report
    return report
  end
  if self.lastReport ~= nil then
    return self.lastReport
  end
  if self.finalizing then
    return self.orchestrator:build_report(self:_now())
  end
  self.finalizing = true

  local startedAt = self:_now()
  self.closeStartedAt = startedAt
  local deadline = startedAt + self.maxCloseWaitSeconds
  local profileBridge = self.profileBridge
  if profileBridge ~= nil and is_finite_number(profileBridge.closeDeadline) then
    deadline = math.min(deadline, profileBridge.closeDeadline)
  end
  self.closeDeadline = deadline
  self.orchestrator:begin_bind_to_close(closeReason, startedAt)

  while true do
    local now = self:_now()
    if now >= deadline then
      break
    end
    if type(self.onTick) == "function" then
      pcall(self.onTick, now, self.orchestrator)
    end
    local step = self.orchestrator:step_drain(now, self.executor)
    if step.allFinished then
      break
    end
    local remaining = deadline - now
    if remaining <= 0 then
      break
    end
    local interval = math.min(self.stepIntervalSeconds, remaining)
    local waited = self:_wait(interval)
    if not waited or self:_now() <= now then
      break
    end
  end

  local finalizedAt = math.min(math.max(self:_now(), startedAt), deadline)
  self.finalizing = false
  local report = self.orchestrator:finalize_bind_to_close(finalizedAt)
  self.lastReport = report
  if type(self.onReport) == "function" then
    pcall(self.onReport, report)
  end
  return report
end

function BridgeMethods:dispose()
  self.closeGeneration = self.closeGeneration + 1
  for index = #self.connections, 1, -1 do
    disconnect_connection(self.connections[index])
    self.connections[index] = nil
  end
  local profileBridge = self.profileBridge
  if self.mode == shutdown_bridge.MODES.DELEGATED and profileBridge ~= nil
    and type(profileBridge.dispose_close) == "function" then
    if self.listenersInstalled then
      profileBridge.closeReportListener = self.previousCloseReportListener
      profileBridge.closeRestartListener = self.previousCloseRestartListener
      self.listenersInstalled = false
      self.previousCloseReportListener = nil
      self.previousCloseRestartListener = nil
    end
    profileBridge:dispose_close()
  end
  self.attached = false
  self.attachResult = nil
  self.health = nil
  self.startupHealth = nil
  self.lastReport = nil
  self.restartScheduled = false
  self.restartInfo = nil
  self.closeStartedAt = nil
  self.closeDeadline = nil
  self.finalizing = false
  self.orchestrator = shutdown_orchestrator.new(self.orchestratorConfig)
  self.releasePending = false
end

function BridgeMethods:_release_delegated_listeners()
  local profileBridge = self.profileBridge
  if not self.listenersInstalled or profileBridge == nil then
    return
  end
  profileBridge.closeReportListener = self.previousCloseReportListener
  profileBridge.closeRestartListener = self.previousCloseRestartListener
  self.listenersInstalled = false
  self.previousCloseReportListener = nil
  self.previousCloseRestartListener = nil
  self.releasePending = false
end

function BridgeMethods:release()
  self.closeGeneration = self.closeGeneration + 1
  for index = #self.connections, 1, -1 do
    disconnect_connection(self.connections[index])
    self.connections[index] = nil
  end
  local profileBridge = self.profileBridge
  if self.mode == shutdown_bridge.MODES.DELEGATED and profileBridge ~= nil then
    if profileBridge.closing == true and profileBridge.lastCloseReport == nil then
      self.releasePending = true
    else
      self:_release_delegated_listeners()
    end
  end
end

return shutdown_bridge
