-- 服务端 DataStore 薄装配层：桥接 SE DataStoreService、BindToClose 30 秒汇合与本地快照降级标注。
local constants = require("common.m0.constants")
local host_utils = require("server.host.host_utils")
local profile_schema = require("server.rules.profile_schema")
local profile_store = require("server.rules.profile_store")
local session_registry = require("server.rules.session_registry")

local datastore_bridge = {}
local BridgeMethods = {}
BridgeMethods.__index = BridgeMethods

local SHUTDOWN_POLL_INTERVAL_SECONDS = 0.1
local LEASE_WAIT_GRACE_SECONDS = 5
local RENEWAL_TICK_INTERVAL_SECONDS = 1

local safe_call = host_utils.safe_call
local server_now = host_utils.server_now

local function open_se_datastore_handle(dataStoreName, testScope)
  local okSvc, dsService = pcall(function()
    return game:GetService("DataStoreService")
  end)
  if not okSvc or not dsService or type(dsService.GetDataStore) ~= "function" then
    return nil, "DataStoreService unavailable"
  end

  local okDs, ds = pcall(dsService.GetDataStore, dsService, dataStoreName, testScope)
  if not okDs or not ds then
    return nil, tostring(ds)
  end

  return {
    capabilities = { persistent = true },
    get = function(storageKey, getOptions)
      local opts = DataStoreGetOptions.New()
      local cfg = type(getOptions) == "table" and getOptions or {}
      opts.UseCache = cfg.UseCache == true
      opts.WithKeyInfo = cfg.WithKeyInfo ~= false
      return ds:GetAsync(storageKey, opts)
    end,
    update = function(storageKey, transformFn)
      return ds:UpdateAsync(storageKey, function(currentValue, keyInfo)
        local nextValue = transformFn(currentValue, keyInfo)
        if nextValue == nil then
          return nil
        end
        local setOpts = DataStoreSetOptions.New()
        setOpts.WithKeyInfo = true
        return nextValue, setOpts
      end)
    end,
  }, nil
end
datastore_bridge.open_se_datastore_handle = open_se_datastore_handle

function datastore_bridge.new(config)
  local cfg = type(config) == "table" and config or {}
  local world = game:GetService("World")
  local runService = game:GetService("RunService")
  local taskService = game:GetService("Task")

  local isStudio = runService and runService.IsStudio and runService:IsStudio() == true
  local placeId = game.PlaceId
  local mapId = cfg.mapId or ((type(placeId) == "string" and #placeId > 0) and placeId or profile_schema.DEFAULT_MAP_ID)
  local environment = cfg.environment or (isStudio and "studio_test" or "server_test")
  local dataStoreName = cfg.dataStoreName or profile_schema.DEFAULT_DATASTORE_NAME
  local testScope = cfg.testScope or profile_schema.DEFAULT_TEST_SCOPE
  local testAccountAlias = cfg.testAccountAlias or profile_schema.DEFAULT_TEST_ACCOUNT_ALIAS

  local isolation = profile_schema.build_isolation_metadata({
    mapId = mapId,
    environment = environment,
    dataStoreName = dataStoreName,
    testScope = testScope,
    testAccountAlias = testAccountAlias,
  })

  local storageHandle, openErr
  if cfg.storage ~= nil then
    if type(cfg.storage) == "table"
      and type(cfg.storage.get) == "function"
      and type(cfg.storage.update) == "function" then
      storageHandle = cfg.storage
    else
      openErr = "injected storage handle must provide get and update"
    end
  else
    storageHandle, openErr = open_se_datastore_handle(isolation.dataStoreName, isolation.testScope)
  end
  if not storageHandle then
    print(string.format(
      "[se-cannon100] profile_store fallback=local_snapshot_fallback reason=%s %s",
      tostring(openErr),
      profile_schema.format_isolation_metadata(isolation)
    ))
  else
    print(string.format(
      "[se-cannon100] profile_store source=datastore %s",
      profile_schema.format_isolation_metadata(isolation)
    ))
  end

  local store = profile_store.new({
    storage = storageHandle,
    isolation = isolation,
    leaseTtlSeconds = cfg.leaseTtlSeconds,
    leaseRenewIntervalSeconds = cfg.leaseRenewIntervalSeconds,
    leaseWaitRetrySeconds = cfg.leaseWaitRetrySeconds,
    maxConflictRetries = cfg.maxConflictRetries,
    shutdownWaitTimeoutSeconds = cfg.shutdownWaitTimeoutSeconds,
  })

  local bridge = {
    world = world,
    taskService = taskService,
    isolation = isolation,
    store = store,
    inFlightRecoveryEntries = {},
    inFlightSaveTasks = {},
    saveCompletionListeners = {},
    accountQueuePumping = {},
    renewalAccumulatorSeconds = 0,
    closeBound = false,
  }
  return setmetatable(bridge, BridgeMethods)
end

function BridgeMethods:_now()
  return server_now(self.world)
end

function BridgeMethods:_spawn(fn)
  if self.taskService and self.taskService.Spawn then
    self.taskService:Spawn(fn)
  else
    fn()
  end
end

function BridgeMethods:_wait(seconds)
  if self.taskService and self.taskService.Wait then
    self.taskService:Wait(seconds)
  end
end

function BridgeMethods:_pump_account_queue(accountKey)
  if self.accountQueuePumping[accountKey] then
    return
  end
  self.accountQueuePumping[accountKey] = true
  self:_spawn(function()
    while self.store:get_pending_queue_depth(accountKey) > 0 do
      self.store:step_account_queue(accountKey)
    end
    self.accountQueuePumping[accountKey] = nil
  end)
end

function BridgeMethods:start_recovery(runtimeInstance, player, session)
  if not runtimeInstance or not session then
    return
  end
  local accountKey = session.accountKey
  local entryId = session.entryId
  if self.inFlightRecoveryEntries[entryId] then
    return
  end
  self.inFlightRecoveryEntries[entryId] = true

  local ownerId = game:GenerateGUID()
  local actorKind = session.actorKind or constants.ACTOR_KINDS.PLAYER
  local alias = (player and player.GetName and player:GetName()) or session.displayName or self.isolation.testAccountAlias

  self:_spawn(function()
    local startedAt = self:_now()
    local maxWaitWindow = self.store.leaseTtlSeconds + LEASE_WAIT_GRACE_SECONDS
    local result

    while true do
      local currentSession = session_registry.get_session(runtimeInstance.registry, accountKey)
      if not currentSession or currentSession.entryId ~= entryId then
        self.inFlightRecoveryEntries[entryId] = nil
        return
      end

      result = self.store:acquire_entry({
        accountKey = accountKey,
        actorKind = actorKind,
        entryId = entryId,
        ownerId = ownerId,
        testAccountAlias = alias,
      }, self:_now())

      if result.ok or result.state ~= "waiting_lease" then
        break
      end
      if (self:_now() - startedAt) >= maxWaitWindow then
        break
      end
      self:_wait(result.retryAfterSeconds or self.store.leaseWaitRetrySeconds)
    end

    self.inFlightRecoveryEntries[entryId] = nil

    local latestSession = session_registry.get_session(runtimeInstance.registry, accountKey)
    local stillRecovering = latestSession
      and latestSession.entryId == entryId
      and latestSession.state == constants.SESSION_STATE.RECOVERING
      and latestSession.recoveryStatus == constants.RECOVERY_STATUS.RECOVERING
    if not stillRecovering then
      local activeLease = self.store:get_active_lease(accountKey)
      if result and result.ok and activeLease and activeLease.ownerId == ownerId then
        self.store:release_entry({
          accountKey = accountKey,
          entryId = entryId,
        }, self:_now())
      end
      return
    end

    if result and result.ok then
      if result.isLocalSnapshotFallback then
        print(string.format(
          "[se-cannon100] account=%s entry=%s recovery=local_snapshot_fallback notice=%s",
          tostring(accountKey),
          tostring(entryId),
          tostring(result.fallbackNotice)
        ))
      end
      runtimeInstance:complete_recovery(accountKey, result.sessionProfileData)
      local currentPlayer = runtimeInstance.playersByAccount
        and runtimeInstance.playersByAccount[accountKey] or player
      safe_call(
        runtimeInstance.hooks and runtimeInstance.hooks.onRecoveryCompleted,
        runtimeInstance,
        currentPlayer,
        session_registry.get_session(runtimeInstance.registry, accountKey),
        result
      )
    else
      print(string.format(
        "[se-cannon100] account=%s entry=%s recovery_failed reason=%s",
        tostring(accountKey),
        tostring(entryId),
        tostring(result and result.reason or "unknown")
      ))
      runtimeInstance:fail_recovery(accountKey)
    end
  end)
end

function BridgeMethods:enqueue_write(runtimeInstance, params, writeFn, onComplete)
  local accountKey, entryId = params.accountKey, params.entryId
  local guard = self.store:create_async_guard(accountKey, entryId)
  self.store:enqueue_account_task(accountKey, entryId, params.opId or params.businessId, function()
    local ok, result = pcall(writeFn, self.store, params, self:_now())
    if not ok then
      print(string.format("[se-cannon100] 主档写入异常 entry=%s reason=%s", entryId, tostring(result)))
      result = { ok = false, reason = "write_failed" }
    end
    local session = runtimeInstance and session_registry.get_session(runtimeInstance.registry, accountKey)
    local valid = self.store:verify_async_guard(guard, accountKey, entryId)
      and session ~= nil and session.entryId == entryId
    safe_call(onComplete, result, valid)
    return result
  end)
  self:_pump_account_queue(accountKey)
end

function BridgeMethods:_enqueue_profile_write(runtimeInstance, params, writeFn, onComplete)
  self:enqueue_write(runtimeInstance, params, writeFn, function(result, valid)
    if valid and result.ok and result.sessionProfileData then
      session_registry.update_progress_and_entitlements(
        runtimeInstance.registry,
        params.accountKey,
        result.sessionProfileData.confirmedProgress,
        result.sessionProfileData.entitlements
      )
      runtimeInstance:send_snapshot(params.accountKey)
    end
    safe_call(onComplete, result, valid)
  end)
end

function BridgeMethods:submit_account_mutation(runtimeInstance, params, onComplete)
  self:_enqueue_profile_write(runtimeInstance, params, function(store, writeParams, nowSeconds)
    return store:apply_account_mutation(writeParams, nowSeconds)
  end, onComplete)
end

function BridgeMethods:submit_test_progress(runtimeInstance, params, onComplete)
  self:_enqueue_profile_write(runtimeInstance, params, function(store, writeParams, nowSeconds)
    return store:record_test_progress(writeParams, nowSeconds)
  end, onComplete)
end

local function make_save_task_key(accountKey, entryId)
  return tostring(accountKey) .. "::" .. tostring(entryId)
end

function BridgeMethods:_notify_save_listeners(taskKey, result)
  local listeners = self.saveCompletionListeners[taskKey]
  self.saveCompletionListeners[taskKey] = nil
  if type(listeners) == "table" then
    for index = 1, #listeners do
      safe_call(listeners[index], result)
    end
  end
end

function BridgeMethods:on_leave_save_settled(accountKey, entryId, callback)
  if type(callback) ~= "function" then
    return
  end
  if not accountKey or not entryId then
    callback(nil)
    return
  end
  local taskKey = make_save_task_key(accountKey, entryId)
  if not self.inFlightSaveTasks[taskKey] then
    callback(nil)
    return
  end
  local listeners = self.saveCompletionListeners[taskKey]
  if not listeners then
    listeners = {}
    self.saveCompletionListeners[taskKey] = listeners
  end
  listeners[#listeners + 1] = callback
end

local function finish_writes(bridge, beforeRelease)
  if not beforeRelease then return end
  local interval = constants.SYNC_RETRY_INTERVAL_SECONDS
  local remaining = bridge.store.shutdownWaitTimeoutSeconds
  local deadline = bridge:_now() + remaining
  while true do
    local ok, failed = pcall(beforeRelease, bridge:_now())
    if not ok then return { reason = tostring(failed) } end
    if not failed then return end
    remaining = math.min(remaining, deadline - bridge:_now())
    if remaining <= interval then return failed end
    bridge:_wait(interval)
    remaining = remaining - interval
  end
end

function BridgeMethods:schedule_leave_save(cleanup, onComplete)
  if not cleanup or not cleanup.accountKey or not cleanup.entryId then
    safe_call(onComplete, nil)
    return nil
  end
  local taskInfo = self.store:register_leave_save_task({
    accountKey = cleanup.accountKey,
    entryId = cleanup.entryId,
    actorKind = cleanup.actorKind,
  }, self:_now())

  if type(onComplete) == "function" then
    local listeners = self.saveCompletionListeners[taskInfo.taskKey]
    if not listeners then
      listeners = {}
      self.saveCompletionListeners[taskInfo.taskKey] = listeners
    end
    listeners[#listeners + 1] = onComplete
  end

  if self.inFlightSaveTasks[taskInfo.taskKey] then
    return taskInfo
  end
  self.inFlightSaveTasks[taskInfo.taskKey] = true

  local beforeRelease, prerequisite = cleanup.beforeRelease, cleanup.prerequisite
  local function schedule_release(priorFailure)
    self.store:enqueue_account_task(cleanup.accountKey, cleanup.entryId, taskInfo.taskKey, function()
      local failure = priorFailure or finish_writes(self, beforeRelease)
      local result = self.store:run_leave_save_task(taskInfo.taskKey, self:_now(), failure)
      self.inFlightSaveTasks[taskInfo.taskKey] = nil
      self:_notify_save_listeners(taskInfo.taskKey, result)
    end)
    self:_pump_account_queue(cleanup.accountKey)
  end
  if prerequisite then
    -- 互杀时先各自完成登记，再投递对方的离场任务，两个账号队列互不等待。
    self.store:enqueue_account_task(prerequisite.accountKey, prerequisite.entryId, taskInfo.taskKey, function()
      schedule_release(finish_writes(self, prerequisite.write))
    end)
    self:_pump_account_queue(prerequisite.accountKey)
  else
    schedule_release()
  end
  return taskInfo
end

function BridgeMethods:bind_to_close(runtimeInstance)
  if self.closeBound then
    return
  end
  self.closeBound = true

  game:BindToClose(function(closeReason)
    local activeSessions = runtimeInstance and session_registry.list_active_sessions(runtimeInstance.registry) or {}
    for _, session in ipairs(activeSessions) do
      local beforeRelease, prerequisite = runtimeInstance:prepare_leave(session)
      self:schedule_leave_save({
        accountKey = session.accountKey,
        entryId = session.entryId,
        actorKind = session.actorKind,
        beforeRelease = beforeRelease, prerequisite = prerequisite,
      })
    end

    local tracker = self.store:begin_shutdown_tracking(self:_now())
    for _, task in ipairs(tracker.pendingTasks) do
      if not self.inFlightSaveTasks[task.taskKey] then
        local activeLease = self.store:get_active_lease(task.accountKey)
        self:schedule_leave_save({
          accountKey = task.accountKey,
          entryId = task.entryId,
          actorKind = activeLease and activeLease.actorKind or nil,
        })
      end
    end

    local waitedSeconds = 0
    local maxWaitSeconds = self.store.shutdownWaitTimeoutSeconds
    while waitedSeconds < maxWaitSeconds do
      local pending = self.store:list_pending_save_tasks()
      if #pending == 0 then
        break
      end
      self:_wait(SHUTDOWN_POLL_INTERVAL_SECONDS)
      waitedSeconds = waitedSeconds + SHUTDOWN_POLL_INTERVAL_SECONDS
    end

    -- 30 秒超时后仅将仍挂起的任务记为未决项，绝不二次同步执行已在途的异步释放。
    local report = self.store:finalize_shutdown_tracking(tracker, {
      nowSeconds = self:_now(),
      elapsedSeconds = waitedSeconds,
    })
    print(string.format(
      "[se-cannon100] bind_to_close reason=%s waited=%.1fs max=%ds completed=%d unresolved=%d",
      tostring(closeReason),
      report.elapsedSeconds,
      report.maxWaitSeconds,
      report.completedCount,
      #report.unresolved
    ))
  end)
end

function datastore_bridge.create_runtime_hooks(bridge, extraHooks)
  local extra = type(extraHooks) == "table" and extraHooks or {}
  local composed = host_utils.shallow_copy_hooks(extra)

  composed.requiresRecovery = function(accountKey, player)
    if type(extra.requiresRecovery) == "function" then
      return extra.requiresRecovery(accountKey, player)
    end
    return true
  end

  composed.onPlayerJoined = function(runtimeInstance, player, session)
    if session and session.recoveryStatus == constants.RECOVERY_STATUS.RECOVERING then
      bridge:start_recovery(runtimeInstance, player, session)
    end
    safe_call(extra.onPlayerJoined, runtimeInstance, player, session)
  end

  composed.onSessionCleanup = function(runtimeInstance, cleanup, player)
    bridge:schedule_leave_save(cleanup)
    safe_call(extra.onSessionCleanup, runtimeInstance, cleanup, player)
  end

  composed.onSimulationStep = function(runtimeInstance, deltaTimeSim)
    bridge.renewalAccumulatorSeconds = bridge.renewalAccumulatorSeconds + (tonumber(deltaTimeSim) or 0)
    if bridge.renewalAccumulatorSeconds >= RENEWAL_TICK_INTERVAL_SECONDS then
      bridge.renewalAccumulatorSeconds = 0
      bridge:_spawn(function()
        bridge.store:tick_renewals(bridge:_now())
      end)
    end
    safe_call(extra.onSimulationStep, runtimeInstance, deltaTimeSim)
  end

  return composed
end

return datastore_bridge
