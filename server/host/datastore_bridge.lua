-- 服务端 DataStore 薄装配层：桥接 SE DataStoreService、BindToClose 30 秒汇合与本地快照降级标注。
local constants = require("common.m0.constants")
local profile_schema = require("server.rules.profile_schema")
local profile_store = require("server.rules.profile_store")
local session_registry = require("server.rules.session_registry")

local datastore_bridge = {}
local BridgeMethods = {}
BridgeMethods.__index = BridgeMethods

local SHUTDOWN_POLL_INTERVAL_SECONDS = 0.1

local function safe_call(fn, ...)
  if type(fn) == "function" then
    return fn(...)
  end
  return nil
end

local function server_now(world)
  if world and world.GetServerTime then
    local ok, now = pcall(world.GetServerTime, world)
    if ok and type(now) == "number" then
      return now
    end
  end
  return 0
end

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

  local storageHandle, openErr = open_se_datastore_handle(isolation.dataStoreName, isolation.testScope)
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
    local maxWaitWindow = self.store.leaseTtlSeconds + 5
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

    -- 异步返回核对玩家与入场编号：防止离场后才返回的响应污染新入场或新船
    local latestSession = session_registry.get_session(runtimeInstance.registry, accountKey)
    if not latestSession or latestSession.entryId ~= entryId then
      if result and result.ok then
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
      safe_call(
        runtimeInstance.hooks and runtimeInstance.hooks.onRecoveryCompleted,
        runtimeInstance,
        player,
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

function BridgeMethods:submit_account_mutation(runtimeInstance, params, onComplete)
  local accountKey = params.accountKey
  local entryId = params.entryId
  local guard = self.store:create_async_guard(accountKey, entryId)

  self.store:enqueue_account_task(accountKey, entryId, params.opId, function()
    local result = self.store:apply_account_mutation(params, self:_now())
    local validGuard = self.store:verify_async_guard(guard, accountKey, entryId)
    local currentSession = runtimeInstance and session_registry.get_session(runtimeInstance.registry, accountKey) or nil
    local validSession = currentSession ~= nil and currentSession.entryId == entryId

    if validGuard and validSession and result.ok and result.sessionProfileData then
      session_registry.update_progress_and_entitlements(
        runtimeInstance.registry,
        accountKey,
        result.sessionProfileData.confirmedProgress,
        result.sessionProfileData.entitlements
      )
      runtimeInstance:send_snapshot(accountKey)
    end
    safe_call(onComplete, result, validGuard and validSession)
    return result
  end)

  self:_pump_account_queue(accountKey)
end

function BridgeMethods:submit_test_progress(runtimeInstance, params, onComplete)
  local accountKey = params.accountKey
  local entryId = params.entryId
  local guard = self.store:create_async_guard(accountKey, entryId)

  self.store:enqueue_account_task(accountKey, entryId, params.opId, function()
    local result = self.store:record_test_progress(params, self:_now())
    local validGuard = self.store:verify_async_guard(guard, accountKey, entryId)
    local currentSession = runtimeInstance and session_registry.get_session(runtimeInstance.registry, accountKey) or nil
    local validSession = currentSession ~= nil and currentSession.entryId == entryId

    if validGuard and validSession and result.ok and result.sessionProfileData then
      session_registry.update_progress_and_entitlements(
        runtimeInstance.registry,
        accountKey,
        result.sessionProfileData.confirmedProgress,
        result.sessionProfileData.entitlements
      )
      runtimeInstance:send_snapshot(accountKey)
    end
    safe_call(onComplete, result, validGuard and validSession)
    return result
  end)

  self:_pump_account_queue(accountKey)
end

function BridgeMethods:schedule_leave_save(cleanup)
  if not cleanup or not cleanup.accountKey or not cleanup.entryId then
    return nil
  end
  local taskInfo = self.store:register_leave_save_task({
    accountKey = cleanup.accountKey,
    entryId = cleanup.entryId,
  }, self:_now())

  if self.inFlightSaveTasks[taskInfo.taskKey] then
    return taskInfo
  end
  self.inFlightSaveTasks[taskInfo.taskKey] = true

  self:_spawn(function()
    self.store:run_leave_save_task(taskInfo.taskKey, self:_now())
    self.inFlightSaveTasks[taskInfo.taskKey] = nil
  end)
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
      self:schedule_leave_save({
        accountKey = session.accountKey,
        entryId = session.entryId,
      })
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

    local report = self.store:run_shutdown_flush({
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
  return {
    requiresRecovery = function(accountKey, player)
      if type(extra.requiresRecovery) == "function" then
        return extra.requiresRecovery(accountKey, player)
      end
      return true
    end,

    onRegisterPlatformCallbacks = extra.onRegisterPlatformCallbacks,
    onSessionSpawned = extra.onSessionSpawned,
    onCharacterRebind = extra.onCharacterRebind,
    onSessionDisconnected = extra.onSessionDisconnected,
    onControlInput = extra.onControlInput,
    onCustomMessage = extra.onCustomMessage,
    onRecoveryCompleted = extra.onRecoveryCompleted,

    onPlayerJoined = function(runtimeInstance, player, session)
      if session and session.recoveryStatus == constants.RECOVERY_STATUS.RECOVERING then
        bridge:start_recovery(runtimeInstance, player, session)
      end
      safe_call(extra.onPlayerJoined, runtimeInstance, player, session)
    end,

    onSessionCleanup = function(runtimeInstance, cleanup, player)
      bridge:schedule_leave_save(cleanup)
      safe_call(extra.onSessionCleanup, runtimeInstance, cleanup, player)
    end,

    onSimulationStep = function(runtimeInstance, deltaTimeSim)
      bridge.renewalAccumulatorSeconds = bridge.renewalAccumulatorSeconds + (tonumber(deltaTimeSim) or 0)
      if bridge.renewalAccumulatorSeconds >= 1 then
        bridge.renewalAccumulatorSeconds = 0
        bridge:_spawn(function()
          bridge.store:tick_renewals(bridge:_now())
        end)
      end
      safe_call(extra.onSimulationStep, runtimeInstance, deltaTimeSim)
    end,
  }
end

return datastore_bridge
