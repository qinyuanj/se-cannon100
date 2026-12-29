-- M4-B1 关服薄桥接层：封装 ServerRestartScheduled 停收与 BindToClose 30 秒排空，委托 shutdown_orchestrator 编排。
-- 与 datastore_bridge 共存时由 datastore_bridge 持有唯一 BindToClose 绑定，本层经 onShutdown 共享同一截止时间，不重复等待。
local shutdown_orchestrator = require("server.rules.shutdown_orchestrator")

local shutdown_bridge = {}

shutdown_bridge.BIND_TO_CLOSE_TIMEOUT_SECONDS = shutdown_orchestrator.BIND_TO_CLOSE_TIMEOUT_SECONDS
shutdown_bridge.PHASES = shutdown_orchestrator.PHASES
shutdown_bridge.TASK_STATUS = shutdown_orchestrator.TASK_STATUS
shutdown_bridge.MODES = {
  STANDALONE = "standalone",
  DELEGATED = "delegated",
}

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

  local state = {
    game = gameObject,
    world = resolve_service(gameObject, "World"),
    taskService = cfg.taskService or resolve_service(gameObject, "Task"),
    runtime = cfg.runtime,
    profileBridge = cfg.profileBridge or cfg.datastoreBridge,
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
  }
  state.orchestrator = shutdown_orchestrator.new({
    maxCloseWaitSeconds = maxCloseWaitSeconds,
    staggerBatchSize = cfg.staggerBatchSize,
    staggerIntervalSeconds = cfg.staggerIntervalSeconds,
  })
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
  return self.orchestrator:get_phase()
end

function BridgeMethods:accepting_new_operations()
  return self.orchestrator:accepting_new_operations()
end

function BridgeMethods:register_inflight_settlement(params)
  return self.orchestrator:register_inflight_settlement(params)
end

function BridgeMethods:register_account_release(params)
  return self.orchestrator:register_account_release(params)
end

function BridgeMethods:complete_task(taskId, outcome, nowSeconds)
  return self.orchestrator:complete_task(taskId, outcome, nowSeconds or self:_now())
end

function BridgeMethods:on_server_restart_scheduled(restartTime, closeReason, attributes, nowSeconds)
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

function BridgeMethods:_connect_restart_signal()
  local gameObject = self.game
  local signal = gameObject ~= nil and gameObject.ServerRestartScheduled or nil
  if signal == nil or type(signal.Connect) ~= "function" then
    return false
  end
  local ok, connection = pcall(function()
    return signal:Connect(function(restartTime, closeReason, attributes)
      self:on_server_restart_scheduled(restartTime, closeReason, attributes)
    end)
  end)
  if not ok or connection == nil then
    return false
  end
  self.connections[#self.connections + 1] = connection
  return true
end

function BridgeMethods:_bind_engine_close()
  local gameObject = self.game
  if gameObject == nil or type(gameObject.BindToClose) ~= "function" then
    return false
  end
  local ok = pcall(function()
    gameObject:BindToClose(function(closeReason)
      self:bind_to_close(closeReason)
    end)
  end)
  return ok
end

function BridgeMethods:_hook_runtime_shutdown()
  local runtimeInstance = self.runtime
  if type(runtimeInstance) ~= "table" then
    return false
  end
  local hooks = runtimeInstance.hooks
  if type(hooks) ~= "table" then
    return false
  end
  local previous = hooks.onShutdown
  hooks.onShutdown = function(instance)
    if type(previous) == "function" then
      previous(instance)
    end
    self:bind_to_close(nil)
  end
  return true
end

function BridgeMethods:attach()
  if self.attached then
    return self.attachResult
  end
  self.attached = true
  self:_connect_restart_signal()
  local profileBridge = self.profileBridge
  if profileBridge ~= nil and type(profileBridge.bind_to_close) == "function" then
    self.mode = shutdown_bridge.MODES.DELEGATED
    -- datastore_bridge 持有唯一 BindToClose 绑定；本层只记录重启并接管 onShutdown 中的统一排空。
    profileBridge:bind_to_close(self.runtime)
    self:_hook_runtime_shutdown()
    self.attachResult = {
      ok = true,
      mode = self.mode,
      bindToCloseOwner = "datastore_bridge",
    }
  else
    self.mode = shutdown_bridge.MODES.STANDALONE
    local bound = self:_bind_engine_close()
    self.attachResult = {
      ok = bound,
      mode = self.mode,
      bindToCloseOwner = "shutdown_bridge",
    }
  end
  return self.attachResult
end

function BridgeMethods:bind_to_close(closeReason)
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
  for index = #self.connections, 1, -1 do
    disconnect_connection(self.connections[index])
    self.connections[index] = nil
  end
end

return shutdown_bridge
