-- 服务端 DataStore 薄装配层：桥接 SE DataStoreService、BindToClose 30 秒汇合与本地快照降级标注。
local constants = require("common.core.constants")
local host_utils = require("server.host.host_utils")
local boot_context = require("server.host.boot_context")
local datastore_governor = require("server.rules.datastore_governor")
local profile_schema = require("server.rules.profile_schema")
local profile_store = require("server.rules.profile_store")
local session_registry = require("server.rules.session_registry")
local shutdown_orchestrator = require("server.rules.shutdown_orchestrator")

local datastore_bridge = {}
local BridgeMethods = {}
BridgeMethods.__index = BridgeMethods

local ACCOUNT_TOPIC = "se_cannon100_account"
local SHUTDOWN_POLL_INTERVAL_SECONDS = 0.1
local INITIAL_RELEASE_BACKOFF_SECONDS = 0.25
local DEADLINE_EPSILON_SECONDS = 1e-9
local MAX_RELEASE_BACKOFF_SECONDS = 4
local MAX_SETTLEMENT_RETRY_SECONDS = 4
local LEASE_WAIT_GRACE_SECONDS = 5
local RENEWAL_TICK_INTERVAL_SECONDS = 1

local safe_call = host_utils.safe_call
local server_now = host_utils.server_now

local CANCEL_REASON_SET = {
  cancelled = true,
}
for _, reason in pairs(profile_schema.CANCEL_REASON) do
  CANCEL_REASON_SET[reason] = true
end

local function classify_unresolved_reason(reason)
  local text = tostring(reason or "")
  if CANCEL_REASON_SET[text] then
    return "cancelled"
  end
  if text:find("timeout", 1, true) ~= nil then
    return "timedOut"
  end
  return "pendingReview"
end

local function requests_production_scope(testScope, context)
  -- 缺失或空作用域按生产/默认作用域处理，未确认宿主上必须拒绝。
  if type(testScope) ~= "string" or #testScope == 0
    or profile_schema.is_production_scope({ testScope = testScope }) then
    return true
  end
  if type(context) ~= "table" then
    return false
  end
  if context.testScope ~= nil
    and (type(context.testScope) ~= "string" or #context.testScope == 0) then
    return true
  end
  if profile_schema.is_production_scope({
    production = context.production,
    productionScope = context.productionScope,
    environment = context.environment,
    testScope = context.testScope,
  }) then
    return true
  end
  if type(context.storageScope) == "table" then
    local scope = context.storageScope
    return type(scope.testScope) ~= "string" or #scope.testScope == 0
      or profile_schema.is_production_scope(scope)
  end
  return false
end

local function validate_datastore_open_scope(testScope, context)
  if not requests_production_scope(testScope, context) then
    return true, nil
  end
  local hostIdentity = nil
  local isStudio = nil
  local identity = boot_context.trusted_identity(context)
  if identity ~= nil then
    hostIdentity = identity.hostIdentity
    isStudio = identity.isStudio
  end
  if hostIdentity == "server" and isStudio == false then
    return true, nil
  end
  return false, string.format(
    "production datastore access denied: host identity not confirmed hostIdentity=%s isStudio=%s scope=%s",
    tostring(hostIdentity),
    tostring(isStudio),
    tostring(testScope)
  )
end

local function open_se_datastore_handle(dataStoreName, testScope, context)
  local scopeAllowed, scopeErr = validate_datastore_open_scope(testScope, context)
  if not scopeAllowed then
    return nil, scopeErr
  end
  local getOptionsCtor = DataStoreGetOptions
  local setOptionsCtor = DataStoreSetOptions
  if type(getOptionsCtor) ~= "table" or type(getOptionsCtor.New) ~= "function" then
    return nil, "DataStoreGetOptions constructor unavailable"
  end
  if type(setOptionsCtor) ~= "table" or type(setOptionsCtor.New) ~= "function" then
    return nil, "DataStoreSetOptions constructor unavailable"
  end
  local okSvc, dsService
  if context ~= nil and type(context.get_service) == "function" then
    okSvc = true
    dsService = context:get_service("DataStoreService")
  else
    okSvc, dsService = pcall(function()
      return game:GetService("DataStoreService")
    end)
  end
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
      local opts = getOptionsCtor.New()
      if type(opts) ~= "table" then
        error("DataStoreGetOptions.New returned invalid options")
      end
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
        local setOpts = setOptionsCtor.New()
        if type(setOpts) ~= "table" then
          error("DataStoreSetOptions.New returned invalid options")
        end
        setOpts.WithKeyInfo = true
        return nextValue, setOpts
      end)
    end,
  }, nil
end
datastore_bridge.open_se_datastore_handle = open_se_datastore_handle

function datastore_bridge.new(config)
  local cfg = type(config) == "table" and config or {}
  local context = boot_context.resolve(cfg.bootContext, cfg.game)
  local trusted = boot_context.trusted_identity(context)
  local contextHostIdentity = trusted and trusted.hostIdentity or "unknown"
  local contextIsStudio = nil
  if trusted ~= nil then
    contextIsStudio = trusted.isStudio
  end
  local world = context.world
  local taskService = context:get_service("Task")
  local placeId = context:place_id()
  local mapId = cfg.mapId or ((type(placeId) == "string" and #placeId > 0) and placeId or profile_schema.DEFAULT_MAP_ID)
  local hostConfirmedProduction = contextHostIdentity == "server" and contextIsStudio == false
  local storageScope = cfg.storageScope
  local validScope = type(storageScope) == "table"
    and type(storageScope.production) == "boolean"
    and type(storageScope.environment) == "string" and #storageScope.environment > 0
    and type(storageScope.testScope) == "string" and #storageScope.testScope > 0
  if not validScope then
    local explicitEnvironment = cfg.environment
    local explicitScope = cfg.testScope
    local explicitIsolation = (explicitEnvironment ~= nil or explicitScope ~= nil)
      and not profile_schema.is_production_scope({ environment = explicitEnvironment, testScope = explicitScope })
    if explicitIsolation then
      storageScope = {
        mode = cfg.mode or "explicit",
        production = false,
        environment = explicitEnvironment
          or (contextIsStudio == true and profile_schema.DEFAULT_ENVIRONMENT or profile_schema.SERVER_TEST_ENVIRONMENT),
        testScope = explicitScope or profile_schema.DEFAULT_TEST_SCOPE,
        dataStoreName = cfg.dataStoreName or profile_schema.DEFAULT_DATASTORE_NAME,
        reason = "explicit_isolation",
      }
    else
      storageScope = profile_schema.resolve_storage_scope({
        mode = cfg.mode or cfg.testGateMode,
        isStudio = contextIsStudio,
        hostIdentity = contextHostIdentity,
      })
    end
  end
  if profile_schema.is_production_scope(storageScope) then
    if hostConfirmedProduction then
      storageScope = {
        mode = storageScope.mode or cfg.mode or cfg.testGateMode,
        production = true,
        environment = profile_schema.PRODUCTION_ENVIRONMENT,
        testScope = profile_schema.PRODUCTION_DATASTORE_SCOPE,
        dataStoreName = storageScope.dataStoreName or profile_schema.DEFAULT_DATASTORE_NAME,
        reason = nil,
      }
    else
      storageScope = {
        mode = storageScope.mode or cfg.mode or cfg.testGateMode,
        production = false,
        environment = contextIsStudio == true and profile_schema.DEFAULT_ENVIRONMENT
          or profile_schema.SERVER_TEST_ENVIRONMENT,
        testScope = profile_schema.DEFAULT_TEST_SCOPE,
        dataStoreName = storageScope.dataStoreName or profile_schema.DEFAULT_DATASTORE_NAME,
        reason = "host_identity_not_confirmed",
      }
    end
  end
  local environment = storageScope.environment
  local dataStoreName = cfg.dataStoreName or storageScope.dataStoreName or profile_schema.DEFAULT_DATASTORE_NAME
  local testScope = storageScope.testScope or profile_schema.DEFAULT_TEST_SCOPE
  local testAccountAlias = cfg.testAccountAlias or profile_schema.DEFAULT_TEST_ACCOUNT_ALIAS
  local testGates = profile_schema.resolve_test_gates({
    mode = cfg.mode or cfg.testGateMode,
    isStudio = contextIsStudio,
    hostIdentity = contextHostIdentity,
    storageScope = storageScope,
  })
  -- SE 的普通读写配额使用 60 秒固定窗，本地按服务端时间分桶。
  local throttleWindowSeconds = cfg.throttleWindowSeconds
  if throttleWindowSeconds == nil then
    throttleWindowSeconds = datastore_governor.DEFAULT_THROTTLE_WINDOW_SECONDS
  end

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
    storageHandle, openErr = open_se_datastore_handle(isolation.dataStoreName, isolation.testScope, context)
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
  local scenePlayerQuota = cfg.scenePlayerQuota
  if scenePlayerQuota == nil then
    scenePlayerQuota = profile_store.is_persistent_storage(storageHandle)
  end

  local bridge = {
    gameObject = context.gameObject,
    bootContext = context,
    hostContext = context,
    storageScope = storageScope,
    testGates = testGates,
    world = world,
    taskService = taskService,
    isolation = isolation,
    store = nil,
    inFlightRecoveryEntries = {},
    inFlightSaveTasks = {},
    outstandingTasks = 0,
    saveCompletionListeners = {},
    accountQueuePumping = {},
    renewalAccumulatorSeconds = 0,
    closeBound = false,
    closeConnections = {},
    closeRunner = nil,
    closeGeneration = 0,
    lastCloseReport = nil,
    leaveWriteDeadlines = {},
    leaveSaveReceipts = {},
    persistedDeathIds = {},
  }
  setmetatable(bridge, BridgeMethods)
  bridge.store = profile_store.new({
    storage = storageHandle,
    isolation = isolation,
    nowClock = function()
      return context:now_seconds()
    end,
    leaseTtlSeconds = cfg.leaseTtlSeconds,
    leaseRenewIntervalSeconds = cfg.leaseRenewIntervalSeconds,
    leaseWaitRetrySeconds = cfg.leaseWaitRetrySeconds,
    maxConflictRetries = cfg.maxConflictRetries,
    shutdownWaitTimeoutSeconds = cfg.shutdownWaitTimeoutSeconds,
    throttleWindowSeconds = throttleWindowSeconds,
    scenePlayerQuota = scenePlayerQuota,
    readQuotaPerWindow = cfg.readQuotaPerWindow,
    writeQuotaPerWindow = cfg.writeQuotaPerWindow,
    reservedQuotaPerLease = cfg.reservedQuotaPerLease,
    getWriteDeadline = function(accountKey)
      return bridge:_effective_write_deadline(bridge.leaveWriteDeadlines[accountKey])
    end,
    writeClock = function()
      return bridge:_write_now()
    end,
  })
  return bridge
end

function BridgeMethods:_now()
  if self.bootContext ~= nil then
    return self.bootContext:now_seconds()
  end
  return server_now(self.world)
end

function BridgeMethods:_settlement_retry_at(key, attempt, sharedRetryAfterSeconds, maxDelaySeconds)
  -- 只有带共享截止语义的回执才按绝对等待；普通提前错峰建议继续按 attempt 退避。
  if type(sharedRetryAfterSeconds) == "number" and sharedRetryAfterSeconds == sharedRetryAfterSeconds
    and sharedRetryAfterSeconds > 0 and sharedRetryAfterSeconds ~= math.huge then
    return self:_now() + sharedRetryAfterSeconds
  end
  local cap = type(maxDelaySeconds) == "number" and maxDelaySeconds > 0 and maxDelaySeconds
    or MAX_SETTLEMENT_RETRY_SECONDS
  local base = math.min(cap, constants.SYNC_RETRY_INTERVAL_SECONDS * 2 ^ (attempt - 1))
  return self:_now() + profile_store.staggered_retry_delay(key, base)
end

function BridgeMethods:_spawn(fn)
  if self.taskService and self.taskService.Spawn then
    self.outstandingTasks = self.outstandingTasks + 1
    self.taskService:Spawn(function()
      local ok, err = pcall(fn)
      self.outstandingTasks = self.outstandingTasks - 1
      if not ok then error(err) end
    end)
  else
    fn()
  end
end

function BridgeMethods:_wait(seconds)
  if self.taskService and self.taskService.Wait then
    self.taskService:Wait(seconds)
    return true
  end
  return false
end

function BridgeMethods:_write_now()
  return math.max(self:_now(), self.closeClockFloor or -math.huge)
end

function BridgeMethods:_effective_write_deadline(deadline)
  return math.min(deadline or math.huge, self.closeDeadline or math.huge)
end

function BridgeMethods:_pump_account_queue(accountKey)
  if self.accountQueuePumping[accountKey] then
    return
  end
  self.accountQueuePumping[accountKey] = true
  self:_spawn(function()
    while self.store:get_pending_queue_depth(accountKey) > 0 do
      local task = self.store:step_account_queue(accountKey)
      if task.endedEntryId and self.runtime and not self.closing then
        self.runtime:retire_entry(accountKey, task.endedEntryId)
      end
    end
    self.accountQueuePumping[accountKey] = nil
  end)
end

function BridgeMethods:notify_holder(accountKey, notice)
  if not self.messages or self.closing then return end
  notice.accountKey = accountKey
  notice.scope = self.isolation.testScope
  notice.store = self.isolation.dataStoreName
  notice.environment = self.isolation.environment
  pcall(self.messages.PublishAsync, self.messages, ACCOUNT_TOPIC, notice)
end

local function subscribe(bridge, runtime)
  local ok, messages = pcall(function()
    return bridge.gameObject and bridge.gameObject:GetService("MessageService") or nil
  end)
  if not ok or not messages or not messages.SubscribeAsync then return end
  bridge.messages = messages
  local function receive(message)
    if bridge.closing or type(message) ~= "table" then return end
    local notice = message.Data or message
    if type(notice) ~= "table" or notice.scope ~= bridge.isolation.testScope
      or notice.store ~= bridge.isolation.dataStoreName or notice.environment ~= bridge.isolation.environment then return end
    local lease = bridge.store:get_active_lease(notice.accountKey)
    if not lease or lease.expiresAtSeconds <= bridge:_now() then return end
    if notice.ownerId == lease.ownerId and notice.epoch == lease.epoch then
      bridge:_spawn(function()
        if not bridge.closing then runtime:retire_entry(notice.accountKey, lease.entryId) end
      end)
    elseif notice.businessId then
      safe_call(runtime.hooks.onDeliveryNotice, runtime, lease, notice.businessId, notice.trigger, notice.isBringInto)
    end
  end
  local subscribed, connection = pcall(messages.SubscribeAsync, messages, ACCOUNT_TOPIC, receive)
  if subscribed then runtime.serviceConnections[#runtime.serviceConnections + 1] = connection end
end

function BridgeMethods:start_recovery(runtimeInstance, player, session)
  if not runtimeInstance or not session or self.closing then
    return
  end
  local accountKey = session.accountKey
  local entryId = session.entryId
  if self.inFlightRecoveryEntries[entryId] then
    return
  end
  local ownerId = self.bootContext and self.bootContext:generate_guid() or game:GenerateGUID()
  self.inFlightRecoveryEntries[entryId] = ownerId
  local actorKind = session.actorKind or constants.ACTOR_KINDS.PLAYER
  local alias = (player and player.GetName and player:GetName()) or session.displayName or self.isolation.testAccountAlias

  self.store:enqueue_account_task(accountKey, entryId, nil, function()
    local remaining = self.store.leaseTtlSeconds + LEASE_WAIT_GRACE_SECONDS
    local deadline = self:_now() + remaining
    local quotaWait = self.store.governor.throttleWindowSeconds or datastore_governor.DEFAULT_THROTTLE_WINDOW_SECONDS
    local notifiedOwner
    local result

    local function recovering()
      local current = session_registry.get_session(runtimeInstance.registry, accountKey)
      return not self.closing and current and current.entryId == entryId
        and current.state == constants.SESSION_STATE.RECOVERING
        and current.recoveryStatus == constants.RECOVERY_STATUS.RECOVERING
    end

    while recovering() do
      result = self.store:acquire_entry({
        accountKey = accountKey,
        actorKind = actorKind,
        entryId = entryId,
        ownerId = ownerId,
        testAccountAlias = alias,
      }, self:_now())

      local waitingLease = result.state == "waiting_lease"
      if result.ok or not recovering() or not (waitingLease or result.retryable or result.throttled) then break end
      if waitingLease and result.holderOwnerId ~= notifiedOwner and not self.closing
        and actorKind == constants.ACTOR_KINDS.PLAYER then
        notifiedOwner = result.holderOwnerId
        self:notify_holder(accountKey, { ownerId = notifiedOwner, epoch = result.holderEpoch })
      end
      remaining = math.min(remaining, deadline - self:_now())
      local delay = result.sharedRetryAfterSeconds or result.retryAfterSeconds or self.store.leaseWaitRetrySeconds
      if delay <= 0 then delay = profile_schema.DEFAULT_LEASE_WAIT_RETRY_SECONDS end
      -- 共享准入等待最多补偿一个固定窗。争用其他持有者的租约仍受原恢复期限约束。
      if not waitingLease and (result.throttled or result.notDispatched or result.sharedRetryAfterSeconds) then
        local credit = math.min(delay, quotaWait)
        remaining = remaining + credit
        deadline = deadline + credit
        quotaWait = quotaWait - credit
      end
      if remaining <= delay then break end
      if not self:_wait(delay) then break end
      remaining = math.min(remaining - delay, deadline - self:_now())
      if remaining <= 0 then break end
    end

    self.inFlightRecoveryEntries[entryId] = nil

    if self.closing then return end
    if not recovering() then
      local activeLease = self.store:get_active_lease(accountKey)
      if result and result.ok and activeLease and activeLease.ownerId == ownerId then
        self:schedule_leave_save({ accountKey = accountKey, entryId = entryId, actorKind = actorKind })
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
      if self.store:pending_acquire_count(accountKey, entryId) > 0 then
        self:schedule_leave_save({ accountKey = accountKey, entryId = entryId, actorKind = actorKind, ownerId = ownerId })
      end
    end
  end)
  self:_pump_account_queue(accountKey)
end

function BridgeMethods:enqueue_write(runtimeInstance, params, writeFn, onComplete)
  local accountKey, entryId = params.accountKey, params.entryId
  local guard = self.store:create_async_guard(accountKey, entryId)
  self.store:enqueue_account_task(accountKey, entryId, params.opId or params.businessId, function()
    if not self.store:verify_async_guard(guard, accountKey, entryId) then
      local stale = { ok = false, status = profile_schema.COMMIT_STATUS.CANCELLED,
        reason = profile_schema.CANCEL_REASON.LEASE_LOST }
      safe_call(onComplete, stale, false)
      return stale
    end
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

function BridgeMethods:_notify_save_listeners(taskKey, result)
  local listeners = self.saveCompletionListeners[taskKey]
  self.saveCompletionListeners[taskKey] = nil
  if type(listeners) == "table" then
    for index = 1, #listeners do
      safe_call(listeners[index], result)
    end
  end
end

local function collect_persisted_death_ids(profile, into)
  if type(profile) ~= "table" then
    return
  end
  local pending = profile.pendingDeath
  if type(pending) == "table" and type(pending.deathId) == "string" and #pending.deathId > 0 then
    into[pending.deathId] = true
  end
  for _, death in ipairs(profile.deathHistory or {}) do
    if type(death) == "table" and type(death.deathId) == "string" and #death.deathId > 0 then
      into[death.deathId] = true
    end
  end
end

local function receipt_profile(result)
  if type(result) ~= "table" then
    return nil
  end
  if result.ok == true and type(result.profile) == "table" then
    return result.profile
  end
  local releaseOutcome = result.releaseOutcome
  if type(releaseOutcome) == "table" and releaseOutcome.ok == true
    and type(releaseOutcome.profile) == "table" then
    return releaseOutcome.profile
  end
  return nil
end

function BridgeMethods:_record_leave_save_receipt(accountKey, result)
  if self.store == nil or self.store.persistent ~= true then
    return
  end
  if type(accountKey) ~= "string" or type(result) ~= "table" then
    return
  end
  local profile = receipt_profile(result)
  if profile == nil then
    return
  end
  local deathIds = {}
  collect_persisted_death_ids(profile, deathIds)
  if next(deathIds) == nil then
    return
  end
  local persisted = self.persistedDeathIds[accountKey]
  if persisted == nil then
    persisted = {}
    self.persistedDeathIds[accountKey] = persisted
  end
  for deathId in pairs(deathIds) do
    persisted[deathId] = true
  end
end

function BridgeMethods:was_death_persisted(accountKey, deathId)
  if self.store == nil or self.store.persistent ~= true then
    return false
  end
  if type(accountKey) ~= "string" or type(deathId) ~= "string" then
    return false
  end
  local persisted = self.persistedDeathIds[accountKey]
  return persisted ~= nil and persisted[deathId] == true
end

function BridgeMethods:has_persisted_death(accountKey, deathId)
  return self:was_death_persisted(accountKey, deathId)
end

function BridgeMethods:_completed_leave_save_outcome(taskKey)
  local receipt = self.leaveSaveReceipts[taskKey]
  if type(receipt) == "table" then
    return receipt
  end
  local done = self.store.completedSaveTasks and self.store.completedSaveTasks[taskKey]
  if type(done) ~= "table" then
    return nil
  end
  if done.ok == true then
    return {
      ok = true,
      status = profile_schema.COMMIT_STATUS.COMMITTED,
      reason = done.reason,
    }
  end
  if done.status == profile_schema.COMMIT_STATUS.CANCELLED then
    return {
      ok = false,
      status = profile_schema.COMMIT_STATUS.CANCELLED,
      reason = done.reason or "cancelled",
    }
  end
  return {
    ok = false,
    status = done.status or profile_schema.COMMIT_STATUS.UNKNOWN,
    reason = done.reason,
  }
end

function BridgeMethods:on_leave_save_settled(accountKey, entryId, callback)
  if type(callback) ~= "function" then
    return
  end
  if not accountKey or not entryId then
    callback(nil)
    return
  end
  local taskKey = self.store:leave_task_key(accountKey, entryId)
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

local function shared_wait(outcome)
  if type(outcome) ~= "table" then return 0 end
  local shared = outcome.sharedRetryAfterSeconds
  if type(shared) == "number" and shared == shared and shared > 0 and shared ~= math.huge then
    return shared
  end
  local suggested = outcome.retryAfterSeconds
  if type(suggested) == "number" and suggested == suggested and suggested > 0
    and suggested ~= math.huge then
    return suggested
  end
  return 0
end

local function wait_for_retry(bridge, writer, interval, time_left)
  if bridge.store:has_pending_leave_task(writer.accountKey, writer.entryId) then
    return bridge:_wait(interval), interval
  end
  -- 借用在线击杀方队列跨窗等待时，分段推进并在到期点替其续租，避免把已预留配额的续租堵死在队尾。
  local startedAt = bridge:_now()
  local waited = 0
  while true do
    local elapsed = math.max(waited, bridge:_now() - startedAt)
    local leftInInterval = interval - elapsed
    if leftInInterval <= DEADLINE_EPSILON_SECONDS then return true, elapsed end
    if bridge.store:has_pending_leave_task(writer.accountKey, writer.entryId) then
      local step = math.min(leftInInterval, time_left())
      if step <= 0 or not bridge:_wait(step) then return false, elapsed end
      return true, math.max(waited + step, bridge:_now() - startedAt)
    end
    local active = bridge.store:get_active_lease(writer.accountKey)
    if not active or active.entryId ~= writer.entryId then return true, elapsed end
    local now = bridge:_now()
    local dueAt = bridge.store:next_renewal_due_at(writer.accountKey)
    if dueAt and now + leftInInterval >= dueAt then
      local sleepBeforeRenew = math.max(0, dueAt - now)
      if sleepBeforeRenew > 0 then
        local budget = math.min(sleepBeforeRenew, leftInInterval, time_left())
        if budget <= 0 or not bridge:_wait(budget) then return false, elapsed end
        waited = waited + budget
      end
      if not bridge.store:has_pending_leave_task(writer.accountKey, writer.entryId) then
        local renewed = bridge.store:renew_lease(writer.accountKey, writer.entryId, bridge:_now())
        local elapsedAfter = math.max(waited, bridge:_now() - startedAt)
        if renewed.status == profile_schema.COMMIT_STATUS.CANCELLED
          and profile_store.is_lease_lost_reason(renewed.reason) then
          return true, elapsedAfter
        end
        if not renewed.ok then
          local remainInInterval = interval - elapsedAfter
          if remainInInterval <= DEADLINE_EPSILON_SECONDS then return true, elapsedAfter end
          local backoff = renewed.notDispatched and not renewed.throttled
            and constants.SYNC_RETRY_INTERVAL_SECONDS
            or math.max(constants.SYNC_RETRY_INTERVAL_SECONDS, shared_wait(renewed))
          local step = math.min(backoff, remainInInterval, time_left())
          if step <= 0 or not bridge:_wait(step) then return false, elapsedAfter end
          waited = waited + step
        end
      end
    else
      local step = math.min(leftInInterval, time_left())
      if step <= 0 or not bridge:_wait(step) then return false, elapsed end
      waited = waited + step
    end
  end
end

local function finish_writes(bridge, taskInfo, writer, beforeRelease)
  if not beforeRelease then return end
  local function time_left()
    return bridge:_effective_write_deadline(taskInfo.deadline) - bridge:_write_now()
  end
  local remaining = time_left()
  local failure, renewing
  while remaining > 0 do
    if not bridge.store:verify_async_guard(taskInfo.guard, taskInfo.accountKey, taskInfo.entryId) then
      return { opId = failure and failure.opId, reason = profile_schema.CANCEL_REASON.LEASE_LOST }
    end
    if not renewing then
      local tryWrite = bridge.tryLeaveSave or pcall
      local ok, failed = bridge.store:with_leave_write(writer.accountKey, function()
        return tryWrite(beforeRelease, bridge:_now())
      end)
      if not ok then return { reason = tostring(failed) } end
      bridge.store:set_pending_leave_write(taskInfo.taskKey, failed and failed.opId)
      if not failed then return end
      failure = failed
      renewing = failed.reason == profile_schema.CANCEL_REASON.LEASE_RENEW_FAILED
      if not renewing and (profile_store.is_lease_lost_reason(failed.reason)
        or failed.reason == "killer_lease_changed") then return failed end
    end
    local interval = shared_wait(failure)
    if interval <= 0 then interval = constants.SYNC_RETRY_INTERVAL_SECONDS end
    if renewing then
      local renewed = bridge.store:renew_lease(writer.accountKey, writer.entryId, bridge:_now())
      if renewed.status == profile_schema.COMMIT_STATUS.CANCELLED then
        return { opId = failure.opId, reason = renewed.reason }
      end
      renewing = not renewed.ok
      if renewing then
        interval = shared_wait(renewed)
        if interval <= 0 then interval = constants.SYNC_RETRY_INTERVAL_SECONDS end
      else
        -- 续租恢复了写权限，立即用同一补写编号重试，不沿用刚才针对失败续租的等待。
        interval = 0
      end
    end
    remaining = math.min(remaining, time_left())
    if remaining + DEADLINE_EPSILON_SECONDS < interval then return failure end
    if interval > 0 then
      local okWait, waitedSeconds = wait_for_retry(bridge, writer, interval, time_left)
      if not okWait then return failure end
      remaining = math.min(remaining - (waitedSeconds or interval), time_left())
    end
  end
  return { opId = failure and failure.opId, reason = bridge.closing and "shutdown_timeout" or "leave_write_timeout" }
end

local function release_with_retry(self, taskInfo, failure)
  local function time_left()
    return self:_effective_write_deadline(taskInfo.deadline) - self:_write_now()
  end
  local remaining = time_left()
  if remaining <= 0 and not failure then
    failure = { reason = self.closing and "shutdown_timeout" or "release_timeout" }
  end
  local backoff = INITIAL_RELEASE_BACKOFF_SECONDS
  local function retry(outcome)
    remaining = math.min(remaining, time_left())
    local delay = math.max(backoff, shared_wait(outcome))
    local admissionOnly = type(outcome) == "table" and outcome.notDispatched == true
    local delaySeconds = remaining > delay and delay or 0
    print(string.format("[se-cannon100] release entry=%s error=%s retryDelay=%.2f",
      taskInfo.entryId, tostring(outcome.error or outcome.reason), delaySeconds))
    if remaining <= delay or delay <= 0 then return end
    if not self:_wait(delay) then return end
    remaining = math.max(0, math.min(remaining - delay, time_left()))
    if not admissionOnly then
      backoff = math.min(MAX_RELEASE_BACKOFF_SECONDS, backoff * 2)
    end
    local now = self:_now()
    if remaining > 0 then return now end
  end
  return self.store:run_leave_save_task(taskInfo.taskKey, self:_now(), failure, retry, {
    deadlineSeconds = taskInfo.deadline,
  })
end

-- 普通离场不受关服 30 秒回调上限约束：除排空时间外再留一个完整配额窗，等待 311 后的整窗重置。
local function leave_save_timeout_seconds(store)
  local base = store.shutdownWaitTimeoutSeconds
  local window = store.governor and store.governor.throttleWindowSeconds
  if type(window) == "number" and window > 0 then
    return base + window
  end
  return base
end

function BridgeMethods:schedule_leave_save(cleanup, onComplete)
  if not cleanup or not cleanup.accountKey or not cleanup.entryId then
    safe_call(onComplete, nil)
    return nil
  end
  local started = self:_now()
  local taskInfo = self.store:register_leave_save_task({
    accountKey = cleanup.accountKey,
    entryId = cleanup.entryId,
    ownerId = cleanup.ownerId or self.inFlightRecoveryEntries[cleanup.entryId],
    actorKind = cleanup.actorKind,
  }, started)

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
  taskInfo.deadline = math.min(self.closeDeadline or math.huge, started + leave_save_timeout_seconds(self.store))
  local function finish(writer, write)
    self.leaveWriteDeadlines[writer.accountKey] = taskInfo.deadline
    local ok, result = pcall(finish_writes, self, taskInfo, writer, write)
    self.leaveWriteDeadlines[writer.accountKey] = nil
    if not ok then return { reason = tostring(result) } end
    return result
  end
  local function schedule_release(priorFailure)
    self.store:enqueue_account_task(cleanup.accountKey, cleanup.entryId, taskInfo.taskKey, function()
      local finishFailure = finish(cleanup, beforeRelease)
      local failure = finishFailure or priorFailure
      local result = release_with_retry(self, taskInfo, failure)
      if type(result) == "table" then
        if self.store ~= nil and self.store.persistent == true then
          self.leaveSaveReceipts[taskInfo.taskKey] = result
        end
        self:_record_leave_save_receipt(cleanup.accountKey, result)
      end
      self.inFlightSaveTasks[taskInfo.taskKey] = nil
      self:_notify_save_listeners(taskInfo.taskKey, result)
    end)
    self:_pump_account_queue(cleanup.accountKey)
  end
  if prerequisite then
    -- 互杀时先各自完成登记，再投递对方的离场任务，两个账号队列互不等待。
    self.store:enqueue_account_task(prerequisite.accountKey, prerequisite.entryId, taskInfo.taskKey, function()
      schedule_release(finish(prerequisite, prerequisite.write))
    end)
    self:_pump_account_queue(prerequisite.accountKey)
  else
    schedule_release()
  end
  return taskInfo
end

function BridgeMethods:bind_to_close(runtimeInstance)
  if self.closeBound then
    local previous = self.closeBindResult or {
      ok = true,
      owner = "datastore_bridge",
      bound = true,
      restartBound = false,
    }
    return {
      ok = previous.ok,
      owner = "datastore_bridge",
      bound = previous.bound,
      restartBound = previous.restartBound,
      alreadyBound = true,
    }
  end
  self.closeBound = true
  self.closeGeneration = (self.closeGeneration or 0) + 1
  local generation = self.closeGeneration

  local started, completed
  local lastReport
  local maxWait = self.store.shutdownWaitTimeoutSeconds
  local waited = 0
  local function wait_until_next_poll()
    local elapsed = math.max(waited, self:_now() - started)
    local remaining = maxWait - elapsed
    if remaining <= 0 then return false end
    local interval = math.min(SHUTDOWN_POLL_INTERVAL_SECONDS, remaining)
    if not self:_wait(interval) then return false end
    -- 宿主时钟未推进时，已等待的时间仍计入同一个关服预算。
    waited = elapsed + interval
    self.closeClockFloor = started + waited
    return self:_write_now() < self.closeDeadline
  end

  local function drain(join)
    while self.outstandingTasks > 0 or (join and not completed) do
      if not wait_until_next_poll() then return end
    end
  end

  local function shutdown(closeReason)
    if self.closing then
      if completed then return lastReport end
      drain(true)
      return lastReport
    end
    self.closing = true
    started = self:_now()
    self.closeDeadline = started + maxWait
    -- 关服名单必须在任何排空之前建立，确保首轮 drain 才完成的离场保存也进入报告分类。
    local tracker = self.store:begin_shutdown_tracking(started)
    local runtimeLedger = runtimeInstance:begin_shutdown()
    -- 对账回读还可能向另一账号投递写入，先等整个任务链空闲，再冻结离场清单。
    drain()
    local orchestratorReport = nil
    if self:_write_now() < self.closeDeadline then
      local orchestrator = shutdown_orchestrator.new({ maxCloseWaitSeconds = maxWait })
      orchestrator:begin_bind_to_close(closeReason, started)
      local pendingByTaskId = {}
      for _, task in ipairs(tracker.pendingTasks) do
        if not self.inFlightSaveTasks[task.taskKey] then
          local session = session_registry.get_session(runtimeInstance.registry, task.accountKey)
          if session and session.entryId == task.entryId
            and task.taskKey == self.store:leave_task_key(task.accountKey, task.entryId) then
            task.beforeRelease, task.prerequisite = runtimeInstance:prepare_leave(session)
          end
          pendingByTaskId[task.taskKey] = task
          orchestrator:register_account_release({
            taskId = task.taskKey,
            accountKey = task.accountKey,
            entryId = task.entryId,
            startedAtSeconds = started,
          })
        end
      end
      local function dispatch(taskView)
        if self:_write_now() >= self.closeDeadline then
          return { status = shutdown_orchestrator.TASK_STATUS.TIMED_OUT, reason = "shutdown_timeout" }
        end
        local task = pendingByTaskId[taskView.taskId]
        if not task then
          return { status = shutdown_orchestrator.TASK_STATUS.CANCELLED, reason = "missing_task" }
        end
        local completedOutcome = self:_completed_leave_save_outcome(task.taskKey)
        if completedOutcome ~= nil then
          self:_record_leave_save_receipt(task.accountKey, completedOutcome)
          return completedOutcome
        end
        if task.taskKey ~= self.store:leave_task_key(task.accountKey, task.entryId) then
          local result = self.store:run_leave_save_task(task.taskKey, self:_now())
          if type(result) == "table" then
            if self.store ~= nil and self.store.persistent == true then
              self.leaveSaveReceipts[task.taskKey] = result
            end
            self:_record_leave_save_receipt(task.accountKey, result)
          end
          return result
        end
        local finishedSync, syncResult = false, nil
        self:schedule_leave_save(task, function(result)
          syncResult = result
          orchestrator:complete_task(taskView.taskId, result, self:_write_now())
          finishedSync = true
        end)
        if finishedSync then return syncResult end
        return { status = shutdown_orchestrator.TASK_STATUS.IN_FLIGHT }
      end
      while self:_write_now() < self.closeDeadline do
        local step = orchestrator:step_drain(self:_write_now(), dispatch)
        if step.allFinished and self.outstandingTasks == 0 then break end
        if not wait_until_next_poll() then break end
      end
      orchestratorReport = orchestrator:finalize_bind_to_close(
        math.min(self:_write_now(), self.closeDeadline)
      )
    end
    local now = self:_write_now()
    local trackerReport = self.store:finalize_shutdown_tracking(tracker, {
      nowSeconds = now, elapsedSeconds = math.min(maxWait, now - started),
    })
    local succeeded, cancelled, timedOut, pendingReview = 0, 0, 0, 0
    local countedTasks = {}
    local reportTasks = {}
    local function add_task_view(task)
      countedTasks[task.taskId] = true
      reportTasks[#reportTasks + 1] = task
    end
    local orchestratorTasks = orchestratorReport and orchestratorReport.tasks or {}
    for _, task in ipairs(orchestratorTasks) do
      if type(task) == "table" and task.taskId ~= nil then
        add_task_view(task)
        if task.status == "succeeded" then
          succeeded = succeeded + 1
        elseif task.status == "cancelled" then
          cancelled = cancelled + 1
        elseif task.status == "timed_out" then
          timedOut = timedOut + 1
        else
          pendingReview = pendingReview + 1
        end
      end
    end
    for _, item in ipairs(trackerReport.unresolved or {}) do
      if not countedTasks[item.taskKey] then
        local category = classify_unresolved_reason(item.reason)
        local status = "pending_review"
        if category == "cancelled" then
          status = "cancelled"
          cancelled = cancelled + 1
        elseif category == "timedOut" then
          status = "timed_out"
          timedOut = timedOut + 1
        else
          pendingReview = pendingReview + 1
        end
        add_task_view({
          taskId = item.taskKey,
          kind = "account_save",
          accountKey = item.accountKey,
          entryId = item.entryId,
          storageKey = item.storageKey,
          status = status,
          reason = item.reason,
        })
      end
    end
    for _, taskKey in ipairs(tracker.taskKeys or {}) do
      if not countedTasks[taskKey] then
        local done = self.store.completedSaveTasks and self.store.completedSaveTasks[taskKey]
        if type(done) == "table" then
          local status = "pending_review"
          if done.ok == true then
            status = "succeeded"
            succeeded = succeeded + 1
          elseif done.status == profile_schema.COMMIT_STATUS.CANCELLED then
            status = "cancelled"
            cancelled = cancelled + 1
          else
            pendingReview = pendingReview + 1
          end
          add_task_view({
            taskId = taskKey,
            kind = "account_save",
            status = status,
            reason = done.reason,
          })
        end
      end
    end
    local releaseOutcomes = {}
    for _, task in ipairs(orchestratorTasks) do
      if type(task) == "table" and task.kind == shutdown_orchestrator.TASK_KINDS.ACCOUNT_RELEASE then
        local key = tostring(task.accountKey or "") .. ":" .. tostring(task.entryId or "")
        releaseOutcomes[key] = { status = task.status, reason = task.reason }
      end
    end
    if type(runtimeInstance.finalize_shutdown_ledger) == "function" then
      runtimeInstance:finalize_shutdown_ledger(releaseOutcomes, now)
    end
    local runtimeTasks = type(runtimeLedger) == "table" and type(runtimeLedger.tasks) == "table"
      and runtimeLedger.tasks or {}
    for _, task in ipairs(runtimeTasks) do
      if type(task) == "table" and task.taskId ~= nil and not countedTasks[task.taskId] then
        add_task_view(task)
        if task.status == "succeeded" then
          succeeded = succeeded + 1
        elseif task.status == "cancelled" then
          cancelled = cancelled + 1
        elseif task.status == "timed_out" or task.status == "timedOut" then
          timedOut = timedOut + 1
        else
          pendingReview = pendingReview + 1
        end
      end
    end
    local report = {
      phase = orchestratorReport and orchestratorReport.phase or "closed",
      closeReason = closeReason,
      maxWaitSeconds = maxWait,
      elapsedSeconds = trackerReport.elapsedSeconds,
      timedOutReached = (orchestratorReport and orchestratorReport.timedOutReached == true)
        or timedOut > 0,
      totalTasks = #reportTasks,
      succeeded = succeeded,
      cancelled = cancelled,
      timedOut = timedOut,
      pendingReview = pendingReview,
      completedCount = trackerReport.completedCount,
      unresolved = trackerReport.unresolved,
      remainingPendingCount = trackerReport.remainingPendingCount,
      orchestrator = orchestratorReport,
      tasks = reportTasks,
    }
    completed = true
    lastReport = report
    self.lastCloseReport = report
    if type(self.closeReportListener) == "function" then
      pcall(self.closeReportListener, report)
    end
    print(string.format(
      "[se-cannon100] bind_to_close reason=%s waited=%.1fs max=%gs completed=%d unresolved=%d",
      tostring(closeReason), report.elapsedSeconds, report.maxWaitSeconds, report.completedCount, #trackerReport.unresolved
    ))
    return report
  end

  self.closeRunner = shutdown
  local gameObject = self.gameObject
  local bridgeState = self
  local function is_stale_generation()
    return bridgeState.closeGeneration ~= generation
  end
  local bindOk = false
  if gameObject ~= nil and type(gameObject.BindToClose) == "function" then
    local okBind = pcall(function()
      return gameObject:BindToClose(function(closeReason)
        if is_stale_generation() then
          return nil
        end
        return shutdown(closeReason)
      end)
    end)
    bindOk = okBind
  end
  local restartBound = false
  if gameObject ~= nil and gameObject.ServerRestartScheduled ~= nil
    and type(gameObject.ServerRestartScheduled.Connect) == "function" then
    local okRestart, connection = pcall(function()
      return gameObject.ServerRestartScheduled:Connect(function(restartTime, reason, attributes)
        if is_stale_generation() then
          return nil
        end
        if type(self.closeRestartListener) == "function" then
          pcall(self.closeRestartListener, restartTime, reason, attributes)
        end
        return shutdown(reason)
      end)
    end)
    if okRestart and connection ~= nil then
      self.closeConnections[#self.closeConnections + 1] = connection
      restartBound = true
    end
  end
  self.closeBindResult = {
    ok = bindOk,
    owner = "datastore_bridge",
    bound = bindOk,
    restartBound = restartBound,
  }
  return self.closeBindResult
end

function BridgeMethods:trigger_close(closeReason)
  if type(self.closeRunner) == "function" then
    return self.closeRunner(closeReason)
  end
  return self.lastCloseReport
end

function BridgeMethods:dispose_close()
  self.closeGeneration = (self.closeGeneration or 0) + 1
  for index = #self.closeConnections, 1, -1 do
    local connection = self.closeConnections[index]
    if connection ~= nil and type(connection.Disconnect) == "function" then
      pcall(function() connection:Disconnect() end)
    end
    self.closeConnections[index] = nil
  end
  self.closeBound = false
  self.closeRunner = nil
  self.closeBindResult = nil
  self.closing = false
  self.closeDeadline = nil
  self.closeClockFloor = nil
  self.lastCloseReport = nil
end

function datastore_bridge.create_runtime_hooks(bridge, extraHooks)
  local extra = host_utils.shallow_copy_hooks(extraHooks)
  local composed = host_utils.shallow_copy_hooks(extra)

  -- 回收失权入场会解除玩法绑定，实连资格持续到平台的 PlayerRemoving。
  local scenePlayers = {}
  local function sync_scene_player_quota()
    local governor = bridge.store and bridge.store.governor
    if not governor or type(governor.set_scene_player_count) ~= "function" then return end
    local count = 0
    for _ in pairs(scenePlayers) do count = count + 1 end
    governor:set_scene_player_count(count)
  end

  composed.onRegisterPlatformCallbacks = function(runtimeInstance)
    bridge.runtime = runtimeInstance
    subscribe(bridge, runtimeInstance)
    safe_call(extra.onRegisterPlatformCallbacks, runtimeInstance)
  end

  composed.requiresRecovery = function(accountKey, player)
    if type(extra.requiresRecovery) == "function" then
      return extra.requiresRecovery(accountKey, player)
    end
    return true
  end

  composed.allowsSessionActions = function(accountKey, entryId, now)
    return bridge.store:allows_session_actions(accountKey, entryId, now)
  end

  composed.onPlayerJoined = function(runtimeInstance, player, session)
    scenePlayers[player.UserId] = player
    sync_scene_player_quota()
    if session and session.recoveryStatus == constants.RECOVERY_STATUS.RECOVERING then
      bridge:start_recovery(runtimeInstance, player, session)
    end
    safe_call(extra.onPlayerJoined, runtimeInstance, player, session)
  end

  composed.onPlayerRemoving = function(runtimeInstance, player)
    if player and scenePlayers[player.UserId] == player then
      scenePlayers[player.UserId] = nil
      sync_scene_player_quota()
    end
    safe_call(extra.onPlayerRemoving, runtimeInstance, player)
  end

  composed.onSessionCleanup = function(runtimeInstance, cleanup, player)
    if not cleanup or cleanup.actorKind ~= constants.ACTOR_KINDS.PRODUCTION_AI then
      bridge:schedule_leave_save(cleanup)
    end
    safe_call(extra.onSessionCleanup, runtimeInstance, cleanup, player)
  end

  composed.onSimulationStep = function(runtimeInstance, deltaTimeSim)
    bridge.renewalAccumulatorSeconds = bridge.renewalAccumulatorSeconds + (tonumber(deltaTimeSim) or 0)
    if bridge.renewalAccumulatorSeconds >= RENEWAL_TICK_INTERVAL_SECONDS then
      bridge.renewalAccumulatorSeconds = 0
      bridge.store:tick_renewals(bridge:_now(), function(accountKey, entryId, renew)
        local taskKey = bridge.store:leave_task_key(accountKey, entryId)
        bridge.store:enqueue_account_task(accountKey, entryId, nil, function()
          local due = not bridge.inFlightSaveTasks[taskKey] and not bridge.closing
          local renewed = renew(due and bridge:_now())
          if renewed and not renewed.ok then
            local lease = bridge.store:get_active_lease(accountKey)
            local leaseLost = renewed.status == profile_schema.COMMIT_STATUS.CANCELLED
              and profile_store.is_lease_lost_reason(renewed.reason)
            if leaseLost then
              runtimeInstance:retire_entry(accountKey, entryId)
            elseif lease and bridge:_now() >= lease.expiresAtSeconds and not renewed.leaseUnconfirmed then
              runtimeInstance:retire_entry(accountKey, entryId)
            end
          end
        end)
        bridge:_pump_account_queue(accountKey)
      end)
    end
    safe_call(extra.onSimulationStep, runtimeInstance, deltaTimeSim)
  end

  return composed
end

return datastore_bridge
