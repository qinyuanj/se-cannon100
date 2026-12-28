-- M4-A3 计划重启排空与 BindToClose 30 秒硬上限编排器（纯 Lua，零引擎依赖）。
-- 不变式：
-- 1. 收到 ServerRestartScheduled 或进入 BindToClose 后立即停收新操作，优先排空在途结算再错峰释放账号。
-- 2. BindToClose 总耗时上限严格钳制在 30 秒内，超时后绝不二次同步执行已在途异步释放。
-- 3. 关服定稿报表严格满足 totalTasks == succeeded + cancelled + timedOut + pendingReview。
local shutdown_orchestrator = {}

-- EggyAPI.lua Game:BindToClose 全部绑定回调合计总上限 30 秒，超时后服务器强制关闭。
shutdown_orchestrator.BIND_TO_CLOSE_TIMEOUT_SECONDS = 30
shutdown_orchestrator.DEFAULT_STAGGER_BATCH_SIZE = 10
shutdown_orchestrator.DEFAULT_STAGGER_INTERVAL_SECONDS = 0.5
shutdown_orchestrator.DEFAULT_CLOSE_STEP_SECONDS = 0.5

shutdown_orchestrator.PHASES = {
  RUNNING = "running",
  DRAINING = "draining",
  CLOSING = "closing",
  CLOSED = "closed",
}

shutdown_orchestrator.TASK_KINDS = {
  SETTLEMENT = "settlement",
  ACCOUNT_RELEASE = "account_release",
}

shutdown_orchestrator.TASK_STATUS = {
  PENDING = "pending",
  IN_FLIGHT = "in_flight",
  SUCCEEDED = "succeeded",
  CANCELLED = "cancelled",
  TIMED_OUT = "timed_out",
  PENDING_REVIEW = "pending_review",
}

local TERMINAL_STATUS_SET = {
  succeeded = true,
  cancelled = true,
  timed_out = true,
  pending_review = true,
}

local function is_finite_number(value)
  return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function shallow_copy_table(src)
  local out = {}
  if type(src) == "table" then
    for key, value in pairs(src) do
      out[key] = value
    end
  end
  return out
end

local function clone_task_view(task)
  return {
    taskId = task.taskId,
    kind = task.kind,
    accountKey = task.accountKey,
    entryId = task.entryId,
    status = task.status,
    reason = task.reason,
    attemptCount = task.attemptCount,
    startedAtSeconds = task.startedAtSeconds,
    finishedAtSeconds = task.finishedAtSeconds,
  }
end

local function classify_outcome(outcome)
  if type(outcome) ~= "table" then
    if outcome == true then
      return shutdown_orchestrator.TASK_STATUS.SUCCEEDED, nil
    end
    return shutdown_orchestrator.TASK_STATUS.PENDING_REVIEW, "invalid_outcome"
  end

  local status = outcome.status
  local reason = outcome.reason
  if status == "in_flight" then
    return shutdown_orchestrator.TASK_STATUS.IN_FLIGHT, reason
  end
  if status == "succeeded" or status == "committed" then
    return shutdown_orchestrator.TASK_STATUS.SUCCEEDED, reason
  end
  if status == "cancelled" or reason == "lease_lost" or reason == "epoch_mismatch" or reason == "cancelled" then
    return shutdown_orchestrator.TASK_STATUS.CANCELLED, reason or "cancelled"
  end
  if status == "timed_out" then
    return shutdown_orchestrator.TASK_STATUS.TIMED_OUT, reason or "timed_out"
  end
  if status == "unknown" or status == "pending_review" or status == "failed" or status == "error" then
    return shutdown_orchestrator.TASK_STATUS.PENDING_REVIEW, reason or status
  end
  if outcome.ok == true then
    return shutdown_orchestrator.TASK_STATUS.SUCCEEDED, reason
  end
  return shutdown_orchestrator.TASK_STATUS.PENDING_REVIEW, reason or "unknown_outcome"
end

local OrchestratorMethods = {}
OrchestratorMethods.__index = OrchestratorMethods

function OrchestratorMethods:get_phase()
  return self._phase
end

function OrchestratorMethods:accepting_new_operations()
  return self._phase == shutdown_orchestrator.PHASES.RUNNING
end

function OrchestratorMethods:check_operation_allowed(_operationKind)
  if self._phase == shutdown_orchestrator.PHASES.RUNNING then
    return true, nil
  end
  if self._phase == shutdown_orchestrator.PHASES.DRAINING then
    return false, "server_restarting"
  end
  return false, "server_closing"
end

function OrchestratorMethods:register_inflight_settlement(params)
  if type(params) ~= "table" or type(params.taskId) ~= "string" or #params.taskId == 0 then
    return { ok = false, reason = "invalid_task_id" }
  end
  if not self:accepting_new_operations() then
    local _, reason = self:check_operation_allowed("register_settlement")
    return { ok = false, reason = reason }
  end
  if self._tasksById[params.taskId] then
    return { ok = true, deduplicated = true, task = clone_task_view(self._tasksById[params.taskId]) }
  end

  local initialStatus = params.inFlight == true
    and shutdown_orchestrator.TASK_STATUS.IN_FLIGHT
    or shutdown_orchestrator.TASK_STATUS.PENDING
  local task = {
    taskId = params.taskId,
    kind = shutdown_orchestrator.TASK_KINDS.SETTLEMENT,
    accountKey = type(params.accountKey) == "string" and params.accountKey or "",
    entryId = params.entryId,
    status = initialStatus,
    reason = nil,
    attemptCount = initialStatus == shutdown_orchestrator.TASK_STATUS.IN_FLIGHT and 1 or 0,
    startedAtSeconds = params.startedAtSeconds,
    finishedAtSeconds = nil,
  }
  self._tasksById[task.taskId] = task
  return { ok = true, deduplicated = false, task = clone_task_view(task) }
end

function OrchestratorMethods:register_account_release(params)
  if type(params) ~= "table" or type(params.accountKey) ~= "string" or #params.accountKey == 0 then
    return { ok = false, reason = "invalid_account_key" }
  end
  if self._phase == shutdown_orchestrator.PHASES.CLOSED then
    return { ok = false, reason = "server_closed" }
  end

  local taskId = type(params.taskId) == "string" and #params.taskId > 0
    and params.taskId
    or ("release:" .. params.accountKey)
  local existing = self._tasksById[taskId]
  if existing then
    return { ok = true, deduplicated = true, task = clone_task_view(existing) }
  end

  local initialStatus = params.inFlight == true
    and shutdown_orchestrator.TASK_STATUS.IN_FLIGHT
    or shutdown_orchestrator.TASK_STATUS.PENDING
  local task = {
    taskId = taskId,
    kind = shutdown_orchestrator.TASK_KINDS.ACCOUNT_RELEASE,
    accountKey = params.accountKey,
    entryId = params.entryId,
    status = initialStatus,
    reason = nil,
    attemptCount = initialStatus == shutdown_orchestrator.TASK_STATUS.IN_FLIGHT and 1 or 0,
    startedAtSeconds = params.startedAtSeconds,
    finishedAtSeconds = nil,
  }
  self._tasksById[taskId] = task
  return { ok = true, deduplicated = false, task = clone_task_view(task) }
end

function OrchestratorMethods:on_server_restart_scheduled(restartTime, closeReason, attributes, nowSeconds)
  local duplicate = self._restartScheduledAtSeconds ~= nil
  if not duplicate then
    self._restartScheduledAtSeconds = is_finite_number(nowSeconds) and nowSeconds or 0
  end
  if is_finite_number(restartTime) then
    self._restartTime = restartTime
  end
  if closeReason ~= nil then
    self._closeReason = closeReason
  end
  if type(attributes) == "table" then
    self._restartAttributes = shallow_copy_table(attributes)
  end
  if self._phase == shutdown_orchestrator.PHASES.RUNNING then
    self._phase = shutdown_orchestrator.PHASES.DRAINING
  end
  return {
    ok = true,
    duplicate = duplicate,
    phase = self._phase,
    acceptingNewOperations = self:accepting_new_operations(),
    restartTime = self._restartTime,
    closeReason = self._closeReason,
  }
end

function OrchestratorMethods:_sorted_tasks_by_kind(kind)
  local list = {}
  for _, task in pairs(self._tasksById) do
    if task.kind == kind then
      list[#list + 1] = task
    end
  end
  table.sort(list, function(a, b)
    if a.accountKey ~= b.accountKey then
      return a.accountKey < b.accountKey
    end
    return a.taskId < b.taskId
  end)
  return list
end

local function dispatch_task(task, nowSeconds, executor)
  -- 已在途的异步任务绝不二次同步执行，只等待外部异步完成或超时收尾。
  if task.status ~= shutdown_orchestrator.TASK_STATUS.PENDING then
    return false
  end
  task.attemptCount = task.attemptCount + 1
  task.startedAtSeconds = nowSeconds
  if type(executor) ~= "function" then
    task.status = shutdown_orchestrator.TASK_STATUS.PENDING_REVIEW
    task.reason = "missing_executor"
    task.finishedAtSeconds = nowSeconds
    return true
  end

  local ok, result = pcall(executor, clone_task_view(task), nowSeconds)
  if not ok then
    task.status = shutdown_orchestrator.TASK_STATUS.PENDING_REVIEW
    task.reason = "executor_error:" .. tostring(result)
    task.finishedAtSeconds = nowSeconds
    return true
  end

  local nextStatus, reason = classify_outcome(result)
  task.status = nextStatus
  task.reason = reason
  if TERMINAL_STATUS_SET[nextStatus] then
    task.finishedAtSeconds = nowSeconds
  end
  return true
end

function OrchestratorMethods:_has_unfinished_tasks(kind)
  for _, task in pairs(self._tasksById) do
    if (kind == nil or task.kind == kind) and not TERMINAL_STATUS_SET[task.status] then
      return true
    end
  end
  return false
end

function OrchestratorMethods:step_drain(nowSeconds, executor)
  if self._phase == shutdown_orchestrator.PHASES.RUNNING
    or self._phase == shutdown_orchestrator.PHASES.CLOSED then
    return {
      phase = self._phase,
      dispatchedCount = 0,
      allFinished = not self:_has_unfinished_tasks(nil),
    }
  end

  local now = is_finite_number(nowSeconds) and nowSeconds or 0
  local dispatchedCount = 0

  -- 第一阶段：先排空全部在途结算任务，按 taskId/accountKey 确定性顺序派发。
  local settlements = self:_sorted_tasks_by_kind(shutdown_orchestrator.TASK_KINDS.SETTLEMENT)
  for index = 1, #settlements do
    local task = settlements[index]
    if task.status == shutdown_orchestrator.TASK_STATUS.PENDING then
      if dispatch_task(task, now, executor) then
        dispatchedCount = dispatchedCount + 1
      end
    end
  end

  if self:_has_unfinished_tasks(shutdown_orchestrator.TASK_KINDS.SETTLEMENT) then
    return {
      phase = self._phase,
      dispatchedCount = dispatchedCount,
      allFinished = false,
      waitingSettlements = true,
    }
  end

  -- 第二阶段：全部在途结算排空后，按 accountKey 字典序错峰批次释放账号。
  local canDispatchBatch = self._lastReleaseBatchAtSeconds == nil
    or (now - self._lastReleaseBatchAtSeconds) >= self._staggerIntervalSeconds
  if canDispatchBatch then
    local releases = self:_sorted_tasks_by_kind(shutdown_orchestrator.TASK_KINDS.ACCOUNT_RELEASE)
    local batchDispatched = 0
    for index = 1, #releases do
      if batchDispatched >= self._staggerBatchSize then
        break
      end
      local task = releases[index]
      if task.status == shutdown_orchestrator.TASK_STATUS.PENDING then
        if dispatch_task(task, now, executor) then
          batchDispatched = batchDispatched + 1
          dispatchedCount = dispatchedCount + 1
        end
      end
    end
    if batchDispatched > 0 then
      self._lastReleaseBatchAtSeconds = now
    end
  end

  return {
    phase = self._phase,
    dispatchedCount = dispatchedCount,
    allFinished = not self:_has_unfinished_tasks(nil),
    waitingSettlements = false,
  }
end

function OrchestratorMethods:complete_task(taskId, outcome, nowSeconds)
  local task = self._tasksById[taskId]
  if not task then
    return { updated = false, reason = "unknown_task" }
  end
  if self._phase == shutdown_orchestrator.PHASES.CLOSED or TERMINAL_STATUS_SET[task.status] then
    return { updated = false, reason = "already_finalized", status = task.status }
  end

  local nextStatus, reason = classify_outcome(outcome)
  if nextStatus == shutdown_orchestrator.TASK_STATUS.IN_FLIGHT then
    return { updated = false, reason = "still_in_flight", status = task.status }
  end

  local now = is_finite_number(nowSeconds) and nowSeconds or 0
  task.status = nextStatus
  task.reason = reason
  task.finishedAtSeconds = now
  return {
    updated = true,
    task = clone_task_view(task),
  }
end

function OrchestratorMethods:begin_bind_to_close(closeReason, nowSeconds)
  local now = is_finite_number(nowSeconds) and nowSeconds or 0
  if closeReason ~= nil then
    self._closeReason = closeReason
  end
  if self._closeStartedAtSeconds == nil then
    self._closeStartedAtSeconds = now
  end
  if self._phase ~= shutdown_orchestrator.PHASES.CLOSED then
    self._phase = shutdown_orchestrator.PHASES.CLOSING
  end
  return {
    phase = self._phase,
    startedAtSeconds = self._closeStartedAtSeconds,
    deadlineSeconds = self._closeStartedAtSeconds + self._maxCloseWaitSeconds,
    maxWaitSeconds = self._maxCloseWaitSeconds,
    acceptingNewOperations = false,
  }
end

function OrchestratorMethods:finalize_bind_to_close(nowSeconds)
  local now = is_finite_number(nowSeconds) and nowSeconds or (self._closeStartedAtSeconds or 0)
  if self._closeStartedAtSeconds == nil then
    self._closeStartedAtSeconds = now
  end

  local timedOutAny = false
  for _, task in pairs(self._tasksById) do
    if not TERMINAL_STATUS_SET[task.status] then
      task.status = shutdown_orchestrator.TASK_STATUS.TIMED_OUT
      task.reason = task.attemptCount > 0 and "bind_to_close_inflight_timeout" or "bind_to_close_budget_exhausted"
      task.finishedAtSeconds = now
      timedOutAny = true
    end
  end

  local rawElapsed = math.max(0, now - self._closeStartedAtSeconds)
  if rawElapsed >= self._maxCloseWaitSeconds or timedOutAny then
    self._timedOutReached = true
  end
  self._closeFinishedAtSeconds = now
  self._phase = shutdown_orchestrator.PHASES.CLOSED
  return self:build_report(now)
end

function OrchestratorMethods:run_bind_to_close(params)
  local opts = type(params) == "table" and params or {}
  local startSeconds = is_finite_number(opts.startSeconds) and opts.startSeconds or 0
  local stepSeconds = is_finite_number(opts.stepSeconds) and opts.stepSeconds > 0
    and opts.stepSeconds
    or shutdown_orchestrator.DEFAULT_CLOSE_STEP_SECONDS
  local executor = opts.executor
  local onTick = type(opts.onTick) == "function" and opts.onTick or nil

  self:begin_bind_to_close(opts.closeReason, startSeconds)
  local deadlineSeconds = self._closeStartedAtSeconds + self._maxCloseWaitSeconds
  -- 使用整数步索引计算绝对时间戳，禁止浮点累加判断 30 秒上限结束。
  local maxSteps = math.ceil(self._maxCloseWaitSeconds / stepSeconds)
  local finalNow = startSeconds

  for stepIndex = 0, maxSteps do
    local currentSeconds = startSeconds + stepIndex * stepSeconds
    if currentSeconds >= deadlineSeconds then
      finalNow = deadlineSeconds
      break
    end
    finalNow = currentSeconds
    if onTick then
      onTick(currentSeconds, self)
    end
    local stepResult = self:step_drain(currentSeconds, executor)
    if stepResult.allFinished then
      break
    end
  end

  return self:finalize_bind_to_close(finalNow)
end

function OrchestratorMethods:build_report(nowSeconds)
  local keys = {}
  for taskId in pairs(self._tasksById) do
    keys[#keys + 1] = taskId
  end
  table.sort(keys)

  local tasks = {}
  local succeeded = 0
  local cancelled = 0
  local timedOut = 0
  local pendingReview = 0
  local pending = 0
  local inFlight = 0

  for index = 1, #keys do
    local task = self._tasksById[keys[index]]
    tasks[index] = clone_task_view(task)
    if task.status == shutdown_orchestrator.TASK_STATUS.SUCCEEDED then
      succeeded = succeeded + 1
    elseif task.status == shutdown_orchestrator.TASK_STATUS.CANCELLED then
      cancelled = cancelled + 1
    elseif task.status == shutdown_orchestrator.TASK_STATUS.TIMED_OUT then
      timedOut = timedOut + 1
    elseif task.status == shutdown_orchestrator.TASK_STATUS.PENDING_REVIEW then
      pendingReview = pendingReview + 1
    elseif task.status == shutdown_orchestrator.TASK_STATUS.IN_FLIGHT then
      inFlight = inFlight + 1
    else
      pending = pending + 1
    end
  end

  local elapsedSeconds = 0
  if self._closeStartedAtSeconds ~= nil then
    local endSeconds = self._closeFinishedAtSeconds
    if endSeconds == nil then
      endSeconds = is_finite_number(nowSeconds) and nowSeconds or self._closeStartedAtSeconds
    end
    elapsedSeconds = math.min(math.max(0, endSeconds - self._closeStartedAtSeconds), self._maxCloseWaitSeconds)
  end

  return {
    phase = self._phase,
    acceptingNewOperations = self:accepting_new_operations(),
    closeReason = self._closeReason,
    restartTime = self._restartTime,
    restartAttributes = shallow_copy_table(self._restartAttributes),
    maxWaitSeconds = self._maxCloseWaitSeconds,
    elapsedSeconds = elapsedSeconds,
    timedOutReached = self._timedOutReached,
    totalTasks = #tasks,
    succeeded = succeeded,
    cancelled = cancelled,
    timedOut = timedOut,
    pendingReview = pendingReview,
    pending = pending,
    inFlight = inFlight,
    tasks = tasks,
  }
end

function shutdown_orchestrator.new(config)
  local cfg = type(config) == "table" and config or {}
  local configuredWait = is_finite_number(cfg.maxCloseWaitSeconds) and cfg.maxCloseWaitSeconds > 0
    and cfg.maxCloseWaitSeconds
    or shutdown_orchestrator.BIND_TO_CLOSE_TIMEOUT_SECONDS
  local clampedWait = math.min(configuredWait, shutdown_orchestrator.BIND_TO_CLOSE_TIMEOUT_SECONDS)

  local batchSize = is_finite_number(cfg.staggerBatchSize) and math.floor(cfg.staggerBatchSize) >= 1
    and math.floor(cfg.staggerBatchSize)
    or shutdown_orchestrator.DEFAULT_STAGGER_BATCH_SIZE

  local intervalSeconds = is_finite_number(cfg.staggerIntervalSeconds) and cfg.staggerIntervalSeconds >= 0
    and cfg.staggerIntervalSeconds
    or shutdown_orchestrator.DEFAULT_STAGGER_INTERVAL_SECONDS

  local state = {
    _phase = shutdown_orchestrator.PHASES.RUNNING,
    _maxCloseWaitSeconds = clampedWait,
    _staggerBatchSize = batchSize,
    _staggerIntervalSeconds = intervalSeconds,
    _restartTime = nil,
    _closeReason = nil,
    _restartAttributes = {},
    _restartScheduledAtSeconds = nil,
    _closeStartedAtSeconds = nil,
    _closeFinishedAtSeconds = nil,
    _lastReleaseBatchAtSeconds = nil,
    _timedOutReached = false,
    _tasksById = {},
  }
  return setmetatable(state, OrchestratorMethods)
end

return shutdown_orchestrator
