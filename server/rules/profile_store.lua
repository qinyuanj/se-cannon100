-- 服务端账号主档持久化、持有权租约、串行写入队列与幂等恢复规则（纯 Lua，零引擎依赖）。
-- 不变式：转换函数只做纯计算且无外部副作用；仅在只读确认为新玩家空值时建档；旧持有者迟到写入与释放一律取消。
local constants = require("common.core.constants")
local growth = require("common.domain.growth")
local profile_schema = require("server.rules.profile_schema")
local settlement = require("server.rules.kill_settlement")

local profile_store = {}
local StoreMethods = {}
StoreMethods.__index = StoreMethods

local MAX_RENEW_BASE_DELAY_SECONDS = 4

local LOCAL_SNAPSHOT_FALLBACK_NOTICE =
  "宿主缺少跨次存储能力，已降级为本地隔离快照恢复，不代表真实 DataStore 跨次读回"

local function is_non_empty_string(value)
  return type(value) == "string" and #value > 0
end

local function create_local_snapshot_storage(repo, isolation)
  local namespacePrefix = isolation.dataStoreName .. "/" .. isolation.testScope .. "/"
  local versionSeq = 0
  return {
    capabilities = { persistent = false },
    get = function(storageKey, getOptions)
      local fullKey = namespacePrefix .. storageKey
      local entry = repo[fullKey]
      if not entry then
        return nil, nil
      end
      local withKeyInfo = type(getOptions) == "table" and getOptions.WithKeyInfo == true
      return profile_schema.deep_copy(entry.value), withKeyInfo and profile_schema.deep_copy(entry.keyInfo) or nil
    end,
    update = function(storageKey, transformFn)
      local fullKey = namespacePrefix .. storageKey
      local entry = repo[fullKey]
      local currentValue = entry and profile_schema.deep_copy(entry.value) or nil
      local currentKeyInfo = entry and profile_schema.deep_copy(entry.keyInfo) or nil
      local nextValue = transformFn(currentValue, currentKeyInfo)
      if nextValue == nil then
        return nil, nil
      end
      versionSeq = versionSeq + 1
      local keyInfo = {
        Version = "local-snap-" .. tostring(versionSeq),
        Key = storageKey,
        Scope = isolation.testScope,
      }
      repo[fullKey] = {
        value = profile_schema.deep_copy(nextValue),
        keyInfo = keyInfo,
      }
      return profile_schema.deep_copy(nextValue), profile_schema.deep_copy(keyInfo)
    end,
  }
end

-- SE DataStore 错误码约定：504 为 VersionMismatch（可重试冲突），412 为 DataStoreServiceNotReady（非冲突）。
local function is_version_conflict_error(err)
  local msg = string.lower(tostring(err or ""))
  if msg:find("412", 1, true) ~= nil
    or msg:find("notready", 1, true) ~= nil
    or msg:find("not ready", 1, true) ~= nil then
    return false
  end
  return msg:find("504", 1, true) ~= nil
    or msg:find("versionmismatch", 1, true) ~= nil
    or msg:find("version mismatch", 1, true) ~= nil
    or msg:find("conflict", 1, true) ~= nil
    or msg:find("etag", 1, true) ~= nil
    or msg:find("precondition", 1, true) ~= nil
end

local function resolve_isolation(baseIsolation, overrideAlias)
  return profile_schema.build_isolation_metadata({
    mapId = baseIsolation.mapId,
    environment = baseIsolation.environment,
    dataStoreName = baseIsolation.dataStoreName,
    testScope = baseIsolation.testScope,
    testAccountAlias = is_non_empty_string(overrideAlias) and overrideAlias or baseIsolation.testAccountAlias,
  })
end

local function read_without_cache(store, storageKey)
  local ok, recordOrErr, keyInfo = pcall(store.storage.get, storageKey, {
    UseCache = false,
    WithKeyInfo = true,
  })
  if not ok then
    return false, tostring(recordOrErr), nil, "read_failed"
  end
  if recordOrErr ~= nil then
    local upgraded, reason = profile_schema.upgrade_profile(recordOrErr)
    if not upgraded then return false, recordOrErr, keyInfo, reason end
    recordOrErr = upgraded
  end
  return true, recordOrErr, profile_schema.deep_copy(keyInfo)
end

local function execute_update_with_retry(store, storageKey, runTransform)
  local maxAttempts = store.maxConflictRetries
  local lastErr = nil
  for attempt = 1, maxAttempts do
    local lastDecision = nil
    local ok, updatedOrErr, keyInfo = pcall(store.storage.update, storageKey, function(currentValue, currentKeyInfo)
      local nextValue, decision = runTransform(currentValue, currentKeyInfo)
      lastDecision = decision
      return nextValue
    end)

    if ok then
      if updatedOrErr == nil then
        if lastDecision and lastDecision.status == profile_schema.COMMIT_STATUS.CANCELLED then
          return {
            status = profile_schema.COMMIT_STATUS.CANCELLED,
            decision = lastDecision,
            attempts = attempt,
          }
        end
        return {
          status = profile_schema.COMMIT_STATUS.UNKNOWN,
          reason = "empty_update_result",
          decision = lastDecision,
          attempts = attempt,
        }
      end
      local record, reason = profile_schema.upgrade_profile(updatedOrErr)
      if not record then
        return {
          status = profile_schema.COMMIT_STATUS.UNKNOWN,
          reason = reason,
          attempts = attempt,
        }
      end
      return {
        status = profile_schema.COMMIT_STATUS.COMMITTED,
        record = record,
        keyInfo = profile_schema.deep_copy(keyInfo),
        decision = lastDecision,
        attempts = attempt,
      }
    end

    lastErr = tostring(updatedOrErr)
    if is_version_conflict_error(lastErr) then
      if attempt >= maxAttempts then
        return {
          status = profile_schema.COMMIT_STATUS.UNKNOWN,
          reason = "conflict_exhausted",
          error = lastErr,
          attempts = attempt,
          conflictExhausted = true,
        }
      end
    else
      return {
        status = profile_schema.COMMIT_STATUS.UNKNOWN,
        reason = "update_error_unknown",
        error = lastErr,
        attempts = attempt,
        conflictExhausted = false,
      }
    end
  end

  return {
    status = profile_schema.COMMIT_STATUS.UNKNOWN,
    reason = "conflict_exhausted",
    error = lastErr,
    attempts = maxAttempts,
    conflictExhausted = true,
  }
end

function profile_store.compute_claim_transition(currentRecord, params)
  assert(type(params) == "table", "claim params required")
  local nowSeconds = params.nowSeconds
  local leaseTtlSeconds = params.leaseTtlSeconds or profile_schema.DEFAULT_LEASE_TTL_SECONDS

  if currentRecord == nil then
    if params.allowCreateNew ~= true then
      return nil, {
        status = profile_schema.COMMIT_STATUS.CANCELLED,
        reason = profile_schema.CANCEL_REASON.CREATE_NOT_ALLOWED,
      }
    end
    local created = profile_schema.create_new_profile({
      accountKey = params.accountKey,
      actorKind = params.actorKind,
      storageKey = params.storageKey,
      ownerId = params.ownerId,
      isolation = params.isolation,
      nowSeconds = nowSeconds,
      leaseTtlSeconds = leaseTtlSeconds,
    })
    settlement.begin_entry(created, params.entryId)
    return created, {
      status = profile_schema.COMMIT_STATUS.COMMITTED,
      createdNew = true,
      takeover = false,
      epoch = created.lease.epoch,
      revision = created.revision,
    }
  end

  local draft, invalidReason = profile_schema.upgrade_profile(currentRecord)
  if not draft then
    return nil, {
      status = profile_schema.COMMIT_STATUS.CANCELLED,
      reason = invalidReason,
    }
  end

  local lease = draft.lease
  local spawn = draft.revivalSpawn
  if spawn and spawn.spawnedConfirmed and not lease.ownerId then spawn.voyageEnded = true end
  local progress = draft.growth
  local full = progress.level < growth.MAX_LEVEL
    and progress.xpQuarters == growth.level_info(progress.level).xpToNext * 4
  if not draft.pendingDeath and (full or (growth.pending_count(progress) > 0 and #progress.choices == 0)) then
    draft.growth = growth.grant_xp(progress, 0, params.choiceRng).growth
  end
  settlement.begin_entry(draft, params.entryId)
  if lease.ownerId == params.ownerId then
    lease.expiresAtSeconds = nowSeconds + leaseTtlSeconds
    lease.renewedAtSeconds = nowSeconds
    draft.revision = draft.revision + 1
    return draft, {
      status = profile_schema.COMMIT_STATUS.COMMITTED,
      createdNew = false,
      takeover = false,
      epoch = lease.epoch,
      revision = draft.revision,
    }
  end

  if lease.ownerId ~= nil and nowSeconds < lease.expiresAtSeconds then
    return nil, {
      status = profile_schema.COMMIT_STATUS.CANCELLED,
      reason = profile_schema.CANCEL_REASON.LEASE_HELD_BY_OTHER,
      holderOwnerId = lease.ownerId,
      holderEpoch = lease.epoch,
      expiresAtSeconds = lease.expiresAtSeconds,
      waitSeconds = lease.expiresAtSeconds - nowSeconds,
    }
  end

  local previousOwnerId = lease.ownerId
  local isTakeover = previousOwnerId ~= nil
  lease.ownerId = params.ownerId
  lease.epoch = lease.epoch + 1
  lease.acquiredAtSeconds = nowSeconds
  lease.renewedAtSeconds = nowSeconds
  lease.expiresAtSeconds = nowSeconds + leaseTtlSeconds
  lease.releasedAtSeconds = nil
  draft.isolation = profile_schema.deep_copy(params.isolation)
  draft.revision = draft.revision + 1

  return draft, {
    status = profile_schema.COMMIT_STATUS.COMMITTED,
    createdNew = false,
    takeover = isTakeover,
    previousOwnerId = previousOwnerId,
    epoch = lease.epoch,
    revision = draft.revision,
  }
end

local function check_lease_ownership(draft, ownerId, expectedEpoch, nowSeconds, requireUnexpired)
  local lease = draft.lease
  if lease.ownerId ~= ownerId then
    return false, profile_schema.CANCEL_REASON.LEASE_LOST
  end
  if expectedEpoch ~= nil and lease.epoch ~= expectedEpoch then
    return false, profile_schema.CANCEL_REASON.EPOCH_MISMATCH
  end
  if requireUnexpired and nowSeconds >= lease.expiresAtSeconds then
    return false, profile_schema.CANCEL_REASON.LEASE_EXPIRED
  end
  return true, nil
end

function profile_store.compute_renew_transition(currentRecord, params)
  assert(type(params) == "table", "renew params required")
  local draft, invalidReason = profile_schema.upgrade_profile(currentRecord)
  if not draft then
    return nil, {
      status = profile_schema.COMMIT_STATUS.CANCELLED,
      reason = invalidReason,
    }
  end

  local okLease, leaseReason = check_lease_ownership(
    draft,
    params.ownerId,
    params.expectedEpoch,
    params.nowSeconds,
    true
  )
  if not okLease then
    return nil, {
      status = profile_schema.COMMIT_STATUS.CANCELLED,
      reason = leaseReason,
    }
  end

  local leaseTtlSeconds = params.leaseTtlSeconds or profile_schema.DEFAULT_LEASE_TTL_SECONDS
  draft.lease.expiresAtSeconds = params.nowSeconds + leaseTtlSeconds
  draft.lease.renewedAtSeconds = params.nowSeconds
  draft.revision = draft.revision + 1

  return draft, {
    status = profile_schema.COMMIT_STATUS.COMMITTED,
    epoch = draft.lease.epoch,
    expiresAtSeconds = draft.lease.expiresAtSeconds,
    revision = draft.revision,
  }
end

function profile_store.compute_mutation_transition(currentRecord, params)
  assert(type(params) == "table", "mutation params required")
  local draft, invalidReason = profile_schema.upgrade_profile(currentRecord)
  if not draft then
    return nil, {
      status = profile_schema.COMMIT_STATUS.CANCELLED,
      reason = invalidReason,
    }
  end

  local okLease, leaseReason = check_lease_ownership(
    draft,
    params.ownerId,
    params.expectedEpoch,
    params.nowSeconds,
    true
  )
  if not okLease then
    return nil, {
      status = profile_schema.COMMIT_STATUS.CANCELLED,
      reason = leaseReason,
    }
  end

  local opId = params.opId
  if is_non_empty_string(opId) and draft.processedOps[opId] ~= nil then
    local existingOp = draft.processedOps[opId]
    return nil, {
      status = profile_schema.COMMIT_STATUS.CANCELLED,
      reason = profile_schema.CANCEL_REASON.DUPLICATE_OP,
      opId = opId,
      opResult = profile_schema.deep_copy(existingOp.result),
      existingRecord = profile_schema.clone_profile(draft),
    }
  end

  local previousLevel = draft.growth.level
  local okMutate, opResultOrReason = params.mutator(draft)
  if not okMutate then
    return nil, {
      status = profile_schema.COMMIT_STATUS.CANCELLED,
      reason = profile_schema.CANCEL_REASON.ABORTED_BY_MUTATOR,
      detail = opResultOrReason,
    }
  end
  local validDraft, draftInvalidReason = profile_schema.validate_profile(draft)
  if not validDraft then
    return nil, {
      status = profile_schema.COMMIT_STATUS.CANCELLED,
      reason = profile_schema.CANCEL_REASON.INVALID_PROFILE,
      detail = draftInvalidReason or "invalid_mutated_profile",
    }
  end

  if draft.growth.level ~= previousLevel or (currentRecord.pendingDeath and not draft.pendingDeath) then
    settlement.track_active_bounty(draft)
  end
  draft.revision = draft.revision + 1
  if params.renewLease ~= false then
    local leaseTtlSeconds = params.leaseTtlSeconds or profile_schema.DEFAULT_LEASE_TTL_SECONDS
    draft.lease.expiresAtSeconds = params.nowSeconds + leaseTtlSeconds
    draft.lease.renewedAtSeconds = params.nowSeconds
  end
  if is_non_empty_string(opId) then
    draft.processedOps[opId] = {
      opId = opId,
      opType = params.opType or "mutation",
      appliedAtRevision = draft.revision,
      appliedAtSeconds = params.nowSeconds,
      result = profile_schema.deep_copy(opResultOrReason),
    }
  end

  return draft, {
    status = profile_schema.COMMIT_STATUS.COMMITTED,
    opId = opId,
    opResult = profile_schema.deep_copy(opResultOrReason),
    revision = draft.revision,
    epoch = draft.lease.epoch,
    expiresAtSeconds = draft.lease.expiresAtSeconds,
  }
end

function profile_store.compute_release_transition(currentRecord, params)
  assert(type(params) == "table", "release params required")
  local draft, invalidReason = profile_schema.upgrade_profile(currentRecord)
  if not draft then
    return nil, {
      status = profile_schema.COMMIT_STATUS.CANCELLED,
      reason = invalidReason,
    }
  end

  -- 离场释放允许持有者在租约尚未被他服接管时释放，但必须严格核对 ownerId 与 epoch。
  local okLease, leaseReason = check_lease_ownership(
    draft,
    params.ownerId,
    params.expectedEpoch,
    params.nowSeconds,
    false
  )
  if not okLease then
    return nil, {
      status = profile_schema.COMMIT_STATUS.CANCELLED,
      reason = leaseReason,
    }
  end

  local opId = params.opId
  local opResult = nil
  local idempotentReplay = false
  if type(params.finalMutator) == "function" then
    if is_non_empty_string(opId) and draft.processedOps[opId] ~= nil then
      opResult = profile_schema.deep_copy(draft.processedOps[opId].result)
      idempotentReplay = true
    else
      local okMutate, resOrReason = params.finalMutator(draft)
      if not okMutate then
        return nil, {
          status = profile_schema.COMMIT_STATUS.CANCELLED,
          reason = profile_schema.CANCEL_REASON.ABORTED_BY_MUTATOR,
          detail = resOrReason,
        }
      end
      local validDraft, draftInvalidReason = profile_schema.validate_profile(draft)
      if not validDraft then
        return nil, {
          status = profile_schema.COMMIT_STATUS.CANCELLED,
          reason = profile_schema.CANCEL_REASON.INVALID_PROFILE,
          detail = draftInvalidReason or "invalid_final_save_profile",
        }
      end
      opResult = profile_schema.deep_copy(resOrReason)
    end
  end

  draft.revision = draft.revision + 1
  if is_non_empty_string(opId) and draft.processedOps[opId] == nil and type(params.finalMutator) == "function" then
    draft.processedOps[opId] = {
      opId = opId,
      opType = params.opType or "release_final_save",
      appliedAtRevision = draft.revision,
      appliedAtSeconds = params.nowSeconds,
      result = profile_schema.deep_copy(opResult),
    }
  end

  if draft.revivalSpawn and draft.revivalSpawn.spawnedConfirmed then draft.revivalSpawn.voyageEnded = true end
  draft.lease.ownerId = nil
  draft.lease.expiresAtSeconds = 0
  draft.lease.releasedAtSeconds = params.nowSeconds

  return draft, {
    status = profile_schema.COMMIT_STATUS.COMMITTED,
    released = true,
    idempotentReplay = idempotentReplay,
    opId = opId,
    opResult = opResult,
    revision = draft.revision,
    epoch = draft.lease.epoch,
  }
end

function profile_store.new(config)
  assert(type(config) == "table", "config must be a table")
  local isolation = profile_schema.build_isolation_metadata(config.isolation)
  local rawStorage = config.storage
  local hasStorageApi = type(rawStorage) == "table"
    and type(rawStorage.get) == "function"
    and type(rawStorage.update) == "function"
  local persistent = hasStorageApi
    and (type(rawStorage.capabilities) ~= "table" or rawStorage.capabilities.persistent ~= false)

  local localSnapshotRepo = type(config.localSnapshotRepo) == "table" and config.localSnapshotRepo or {}
  local storage = hasStorageApi and rawStorage or create_local_snapshot_storage(localSnapshotRepo, isolation)

  local store = {
    storage = storage,
    isolation = isolation,
    persistent = persistent,
    leaseTtlSeconds = config.leaseTtlSeconds or profile_schema.DEFAULT_LEASE_TTL_SECONDS,
    leaseRenewIntervalSeconds = config.leaseRenewIntervalSeconds or profile_schema.DEFAULT_LEASE_RENEW_INTERVAL_SECONDS,
    leaseWaitRetrySeconds = config.leaseWaitRetrySeconds or profile_schema.DEFAULT_LEASE_WAIT_RETRY_SECONDS,
    maxConflictRetries = config.maxConflictRetries or profile_schema.DEFAULT_MAX_CONFLICT_RETRIES,
    shutdownWaitTimeoutSeconds = config.shutdownWaitTimeoutSeconds or profile_schema.DEFAULT_SHUTDOWN_WAIT_TIMEOUT_SECONDS,
    activeLeases = {},
    queuesByAccount = {},
    taskSeq = 0,
    pendingSaveTasks = {},
    completedSaveTasks = {},
    unresolvedSaves = {},
    reconcileHistory = {},
    localSnapshotRepo = localSnapshotRepo,
  }

  return setmetatable(store, StoreMethods)
end

local function reconcile_unresolved_on_readback(store, storageKey, profile, nowSeconds)
  local remaining = {}
  local matched = {}
  for _, item in ipairs(store.unresolvedSaves) do
    if item.storageKey == storageKey then
      local opApplied = is_non_empty_string(item.opId)
        and type(profile.processedOps) == "table"
        and profile.processedOps[item.opId] ~= nil
      local entry = {
        accountKey = item.accountKey,
        entryId = item.entryId,
        storageKey = storageKey,
        opId = item.opId,
        unresolvedReason = item.reason,
        opAppliedInStorage = opApplied,
        readbackRevision = profile.revision,
        readbackProgress = profile.testProgress,
        readbackAtSeconds = nowSeconds,
      }
      matched[#matched + 1] = entry
      store.reconcileHistory[#store.reconcileHistory + 1] = entry
    else
      remaining[#remaining + 1] = item
    end
  end
  store.unresolvedSaves = remaining
  return matched
end

function StoreMethods:acquire_entry(params, nowSeconds)
  assert(type(params) == "table", "params must be a table")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(is_non_empty_string(params.entryId), "entryId required")
  assert(is_non_empty_string(params.ownerId), "ownerId required")
  assert(type(nowSeconds) == "number", "nowSeconds must be a number")

  local actorKind = params.actorKind or constants.ACTOR_KINDS.PLAYER
  local storageKey = profile_schema.build_storage_key(params.accountKey, actorKind)
  local isolation = resolve_isolation(self.isolation, params.testAccountAlias)
  local recoverySource = self.persistent
    and profile_schema.RECOVERY_SOURCE.DATASTORE
    or profile_schema.RECOVERY_SOURCE.LOCAL_SNAPSHOT_FALLBACK

  local readOk, existingOrErr = pcall(self.storage.get, storageKey, {
    UseCache = false,
    WithKeyInfo = true,
  })
  if not readOk then
    return {
      ok = false,
      state = "recovering",
      reason = "read_failed",
      error = tostring(existingOrErr),
      allowSpawn = false,
      recoverySource = recoverySource,
      isLocalSnapshotFallback = not self.persistent,
      isolation = isolation,
    }
  end

  local allowCreateNew = (existingOrErr == nil)
  -- 接管旧档可能需要补发一组候选。重试时沿用同一组随机数，按最新合法池映射。
  local rolls = { math.random(), math.random(), math.random() }
  local function choice_rng(first, last)
    return first + math.floor(rolls[first] * (last - first + 1))
  end
  local outcome = execute_update_with_retry(self, storageKey, function(currentValue)
    return profile_store.compute_claim_transition(currentValue, {
      choiceRng = choice_rng,
      entryId = params.entryId,
      accountKey = params.accountKey,
      actorKind = actorKind,
      storageKey = storageKey,
      ownerId = params.ownerId,
      isolation = isolation,
      nowSeconds = nowSeconds,
      leaseTtlSeconds = self.leaseTtlSeconds,
      allowCreateNew = allowCreateNew,
    })
  end)

  if outcome.status == profile_schema.COMMIT_STATUS.UNKNOWN then
    if not outcome.conflictExhausted then
      local recOk, latestRecord, latestKeyInfo = read_without_cache(self, storageKey)
      if recOk and type(latestRecord) == "table" and type(latestRecord.lease) == "table"
        and latestRecord.lease.ownerId == params.ownerId then
        local recovered = profile_schema.clone_profile(latestRecord)
        self.activeLeases[params.accountKey] = {
          accountKey = params.accountKey,
          actorKind = actorKind,
          storageKey = storageKey,
          entryId = params.entryId,
          ownerId = params.ownerId,
          epoch = recovered.lease.epoch,
          expiresAtSeconds = recovered.lease.expiresAtSeconds,
          renewedAtSeconds = recovered.lease.renewedAtSeconds,
          isolation = isolation,
          profile = recovered,
          recoverySource = recoverySource,
        }
        local unresolvedReadback = reconcile_unresolved_on_readback(self, storageKey, recovered, nowSeconds)
        return {
          ok = true,
          state = "ready",
          allowSpawn = true,
          recoveredFromUnknown = true,
          createdNew = allowCreateNew and recovered.revision == 1,
          takeover = not allowCreateNew and recovered.lease.epoch > 1,
          ownerId = params.ownerId,
          epoch = recovered.lease.epoch,
          revision = recovered.revision,
          attempts = outcome.attempts,
          keyInfo = latestKeyInfo,
          storageKey = storageKey,
          isolation = isolation,
          recoverySource = recoverySource,
          isLocalSnapshotFallback = not self.persistent,
          fallbackNotice = (not self.persistent) and LOCAL_SNAPSHOT_FALLBACK_NOTICE or nil,
          unresolvedReadback = unresolvedReadback,
          profile = profile_schema.clone_profile(recovered),
          sessionProfileData = profile_schema.to_session_profile_data(recovered),
        }
      end
    end
    return {
      ok = false,
      state = "recovering",
      reason = outcome.reason or "claim_unknown",
      error = outcome.error,
      attempts = outcome.attempts,
      allowSpawn = false,
      recoverySource = recoverySource,
      isLocalSnapshotFallback = not self.persistent,
      fallbackNotice = (not self.persistent) and LOCAL_SNAPSHOT_FALLBACK_NOTICE or nil,
      isolation = isolation,
    }
  end

  if outcome.status == profile_schema.COMMIT_STATUS.CANCELLED then
    local lastDecision = outcome.decision
    local reason = lastDecision and lastDecision.reason or profile_schema.CANCEL_REASON.LEASE_HELD_BY_OTHER
    return {
      ok = false,
      state = reason == profile_schema.CANCEL_REASON.LEASE_HELD_BY_OTHER and "waiting_lease" or "recovering",
      reason = reason,
      holderOwnerId = lastDecision and lastDecision.holderOwnerId or nil,
      holderEpoch = lastDecision and lastDecision.holderEpoch or nil,
      expiresAtSeconds = lastDecision and lastDecision.expiresAtSeconds or nil,
      retryAfterSeconds = self.leaseWaitRetrySeconds,
      attempts = outcome.attempts,
      allowSpawn = false,
      recoverySource = recoverySource,
      isLocalSnapshotFallback = not self.persistent,
      fallbackNotice = (not self.persistent) and LOCAL_SNAPSHOT_FALLBACK_NOTICE or nil,
      isolation = isolation,
    }
  end

  local lastDecision = outcome.decision
  local profile = outcome.record
  self.activeLeases[params.accountKey] = {
    accountKey = params.accountKey,
    actorKind = actorKind,
    storageKey = storageKey,
    entryId = params.entryId,
    ownerId = params.ownerId,
    epoch = profile.lease.epoch,
    expiresAtSeconds = profile.lease.expiresAtSeconds,
    renewedAtSeconds = profile.lease.renewedAtSeconds,
    isolation = isolation,
    profile = profile,
    recoverySource = recoverySource,
  }
  local unresolvedReadback = reconcile_unresolved_on_readback(self, storageKey, profile, nowSeconds)

  return {
    ok = true,
    state = "ready",
    allowSpawn = true,
    createdNew = lastDecision and lastDecision.createdNew == true or false,
    takeover = lastDecision and lastDecision.takeover == true or false,
    ownerId = params.ownerId,
    epoch = profile.lease.epoch,
    revision = profile.revision,
    attempts = outcome.attempts,
    storageKey = storageKey,
    isolation = isolation,
    recoverySource = recoverySource,
    isLocalSnapshotFallback = not self.persistent,
    fallbackNotice = (not self.persistent) and LOCAL_SNAPSHOT_FALLBACK_NOTICE or nil,
    unresolvedReadback = unresolvedReadback,
    profile = profile_schema.clone_profile(profile),
    sessionProfileData = profile_schema.to_session_profile_data(profile),
  }
end

function StoreMethods:get_active_lease(accountKey)
  local lease = self.activeLeases[accountKey]
  if not lease then
    return nil
  end
  return {
    accountKey = lease.accountKey,
    actorKind = lease.actorKind,
    storageKey = lease.storageKey,
    entryId = lease.entryId,
    ownerId = lease.ownerId,
    epoch = lease.epoch,
    expiresAtSeconds = lease.expiresAtSeconds,
    renewedAtSeconds = lease.renewedAtSeconds,
    isolation = profile_schema.deep_copy(lease.isolation),
    profile = profile_schema.clone_profile(lease.profile),
    recoverySource = lease.recoverySource,
  }
end

function profile_store.is_lease_lost_reason(reason)
  return reason == profile_schema.CANCEL_REASON.LEASE_LOST
    or reason == profile_schema.CANCEL_REASON.EPOCH_MISMATCH
    or reason == profile_schema.CANCEL_REASON.LEASE_EXPIRED
    or reason == profile_schema.CANCEL_REASON.LEASE_RENEW_FAILED
end

local function defer_renewal(active, nowSeconds)
  local previous = active.renewRetry
  local base = previous and math.min(MAX_RENEW_BASE_DELAY_SECONDS, previous.baseSeconds * 2)
    or constants.SYNC_RETRY_INTERVAL_SECONDS
  local stagger = active.accountKey:byte(-1) % base
  local lastChance = active.expiresAtSeconds - constants.SYNC_RETRY_INTERVAL_SECONDS
  local limit = nowSeconds < lastChance and lastChance or active.expiresAtSeconds
  local retryAt = math.min(nowSeconds + base + stagger, limit)
  active.renewRetry = { atSeconds = retryAt, baseSeconds = base }
  return math.max(0, retryAt - nowSeconds)
end

function StoreMethods:renew_lease(accountKey, entryId, nowSeconds)
  local active = self.activeLeases[accountKey]
  if not active or active.entryId ~= entryId then
    return {
      ok = false,
      status = profile_schema.COMMIT_STATUS.CANCELLED,
      reason = profile_schema.CANCEL_REASON.LEASE_LOST,
    }
  end

  local retry = active.renewRetry
  if retry and nowSeconds >= active.expiresAtSeconds then
    return { ok = false, status = profile_schema.COMMIT_STATUS.CANCELLED,
      reason = profile_schema.CANCEL_REASON.LEASE_EXPIRED }
  end
  if retry and nowSeconds < retry.atSeconds then
    return { ok = false, status = profile_schema.COMMIT_STATUS.UNKNOWN,
      reason = profile_schema.CANCEL_REASON.LEASE_RENEW_FAILED, retryAfterSeconds = retry.atSeconds - nowSeconds }
  end

  local outcome = execute_update_with_retry(self, active.storageKey, function(currentValue)
    return profile_store.compute_renew_transition(currentValue, {
      ownerId = active.ownerId,
      expectedEpoch = active.epoch,
      nowSeconds = nowSeconds,
      leaseTtlSeconds = self.leaseTtlSeconds,
    })
  end)

  if outcome.status == profile_schema.COMMIT_STATUS.UNKNOWN then
    if not outcome.conflictExhausted then
      local recOk, latestRecord = read_without_cache(self, active.storageKey)
      if recOk and latestRecord and (latestRecord.lease.ownerId ~= active.ownerId
        or latestRecord.lease.epoch ~= active.epoch) then
        if self.activeLeases[accountKey] == active then self.activeLeases[accountKey] = nil end
        return { ok = false, status = profile_schema.COMMIT_STATUS.CANCELLED,
          reason = profile_schema.CANCEL_REASON.LEASE_LOST }
      end
      local targetExpiry = nowSeconds + self.leaseTtlSeconds
      if recOk and type(latestRecord) == "table" and type(latestRecord.lease) == "table"
        and latestRecord.lease.ownerId == active.ownerId
        and latestRecord.lease.epoch == active.epoch
        and latestRecord.lease.expiresAtSeconds >= targetExpiry then
        active.profile = profile_schema.clone_profile(latestRecord)
        active.expiresAtSeconds = active.profile.lease.expiresAtSeconds
        active.renewedAtSeconds = active.profile.lease.renewedAtSeconds
        active.renewRetry = nil
        return {
          ok = true,
          status = profile_schema.COMMIT_STATUS.COMMITTED,
          recoveredFromUnknown = true,
          accountKey = accountKey,
          entryId = entryId,
          epoch = active.epoch,
          expiresAtSeconds = active.expiresAtSeconds,
          revision = active.profile.revision,
          attempts = outcome.attempts,
        }
      end
    end
    return {
      ok = false,
      status = profile_schema.COMMIT_STATUS.UNKNOWN,
      retryAfterSeconds = defer_renewal(active, nowSeconds),
      reason = outcome.reason,
      error = outcome.error,
      attempts = outcome.attempts,
    }
  end

  if outcome.status == profile_schema.COMMIT_STATUS.CANCELLED then
    local reason = outcome.decision and outcome.decision.reason or profile_schema.CANCEL_REASON.LEASE_LOST
    if profile_store.is_lease_lost_reason(reason) and self.activeLeases[accountKey] == active then
      self.activeLeases[accountKey] = nil
    end
    return {
      ok = false,
      status = profile_schema.COMMIT_STATUS.CANCELLED,
      reason = reason,
      attempts = outcome.attempts,
    }
  end

  active.profile = outcome.record
  active.expiresAtSeconds = active.profile.lease.expiresAtSeconds
  active.renewedAtSeconds = active.profile.lease.renewedAtSeconds
  active.renewRetry = nil

  return {
    ok = true,
    status = profile_schema.COMMIT_STATUS.COMMITTED,
    accountKey = accountKey,
    entryId = entryId,
    epoch = active.epoch,
    expiresAtSeconds = active.expiresAtSeconds,
    revision = active.profile.revision,
    attempts = outcome.attempts,
  }
end

local function renewal_due(store, active, now)
  if active.renewRetry then return now >= active.renewRetry.atSeconds end
  return now - active.renewedAtSeconds >= store.leaseRenewIntervalSeconds
end

function StoreMethods:tick_renewals(nowSeconds, schedule)
  local keys = {}
  for accountKey in pairs(self.activeLeases) do
    keys[#keys + 1] = accountKey
  end
  table.sort(keys)

  local results = {}
  for _, accountKey in ipairs(keys) do
    local active = self.activeLeases[accountKey]
    if active and not active.renewQueued and renewal_due(self, active, nowSeconds) then
      if schedule then
        active.renewQueued = true
        schedule(accountKey, active.entryId, function(now)
          local result
          if now and self.activeLeases[accountKey] == active and renewal_due(self, active, now) then
            result = self:renew_lease(accountKey, active.entryId, now)
          end
          active.renewQueued = nil
          return result
        end)
      else
        results[#results + 1] = self:renew_lease(accountKey, active.entryId, nowSeconds)
      end
    end
  end
  return results
end

function StoreMethods:apply_account_mutation(params, nowSeconds)
  assert(type(params) == "table", "mutation params required")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(is_non_empty_string(params.entryId), "entryId required")
  assert(type(params.mutator) == "function", "mutator function required")
  assert(type(nowSeconds) == "number", "nowSeconds required")

  local active = self.activeLeases[params.accountKey]
  if not active or active.entryId ~= params.entryId then
    return {
      ok = false,
      status = profile_schema.COMMIT_STATUS.CANCELLED,
      reason = profile_schema.CANCEL_REASON.LEASE_LOST,
    }
  end
  if active.renewRetry then
    return {
      ok = false,
      status = profile_schema.COMMIT_STATUS.CANCELLED,
      reason = profile_schema.CANCEL_REASON.LEASE_RENEW_FAILED,
      attempts = 0,
      opId = params.opId,
    }
  end

  local function run_mutation_once()
    return execute_update_with_retry(self, active.storageKey, function(currentValue)
      return profile_store.compute_mutation_transition(currentValue, {
        ownerId = active.ownerId,
        expectedEpoch = active.epoch,
        nowSeconds = nowSeconds,
        leaseTtlSeconds = self.leaseTtlSeconds,
        opId = params.opId,
        opType = params.opType,
        mutator = params.mutator,
        renewLease = params.renewLease,
      })
    end)
  end

  local outcome = run_mutation_once()
  local retriedAfterReconcile = false

  if outcome.status == profile_schema.COMMIT_STATUS.UNKNOWN
    and not outcome.conflictExhausted
    and is_non_empty_string(params.opId) then
    local recOk, latestRecord, latestKeyInfo = read_without_cache(self, active.storageKey)
    if recOk and type(latestRecord) == "table" and type(latestRecord.processedOps) == "table" then
      local committedOp = latestRecord.processedOps[params.opId]
      if committedOp ~= nil then
        local recovered = profile_schema.clone_profile(latestRecord)
        local leaseStillOwned = type(recovered.lease) == "table"
          and recovered.lease.ownerId == active.ownerId
          and recovered.lease.epoch == active.epoch
        if not leaseStillOwned then
          if self.activeLeases[params.accountKey] == active then
            self.activeLeases[params.accountKey] = nil
          end
          return {
            ok = false,
            status = profile_schema.COMMIT_STATUS.CANCELLED,
            reason = profile_schema.CANCEL_REASON.LEASE_LOST,
            recoveredCommittedOp = true,
            opId = params.opId,
            attempts = outcome.attempts,
          }
        end
        if self.activeLeases[params.accountKey] == active then
          active.profile = recovered
          active.expiresAtSeconds = recovered.lease.expiresAtSeconds
          active.renewedAtSeconds = recovered.lease.renewedAtSeconds
        end
        return {
          ok = true,
          status = profile_schema.COMMIT_STATUS.COMMITTED,
          recoveredFromUnknown = true,
          idempotentReplay = false,
          opId = params.opId,
          opResult = profile_schema.deep_copy(committedOp.result),
          revision = recovered.revision,
          attempts = outcome.attempts,
          keyInfo = latestKeyInfo,
          profile = profile_schema.clone_profile(recovered),
          sessionProfileData = profile_schema.to_session_profile_data(recovered),
        }
      end
      -- 回读确认原操作尚未落盘：沿用原 opId 重试
      outcome = run_mutation_once()
      retriedAfterReconcile = true
    end
  end

  if outcome.status == profile_schema.COMMIT_STATUS.UNKNOWN then
    return {
      ok = false,
      status = profile_schema.COMMIT_STATUS.UNKNOWN,
      reason = outcome.reason,
      error = outcome.error,
      attempts = outcome.attempts,
      opId = params.opId,
    }
  end

  if outcome.status == profile_schema.COMMIT_STATUS.CANCELLED then
    local lastDecision = outcome.decision
    local reason = lastDecision and lastDecision.reason or profile_schema.CANCEL_REASON.LEASE_LOST
    if reason == profile_schema.CANCEL_REASON.DUPLICATE_OP then
      local existingRecord = profile_schema.clone_profile(lastDecision.existingRecord)
      active.profile = existingRecord
      return {
        ok = true,
        status = profile_schema.COMMIT_STATUS.COMMITTED,
        idempotentReplay = true,
        retriedAfterReconcile = retriedAfterReconcile,
        opId = params.opId,
        opResult = profile_schema.deep_copy(lastDecision.opResult),
        revision = existingRecord.revision,
        attempts = outcome.attempts,
        profile = profile_schema.clone_profile(existingRecord),
        sessionProfileData = profile_schema.to_session_profile_data(existingRecord),
      }
    end
    if profile_store.is_lease_lost_reason(reason) and self.activeLeases[params.accountKey] == active then
      self.activeLeases[params.accountKey] = nil
    end
    return {
      ok = false,
      status = profile_schema.COMMIT_STATUS.CANCELLED,
      reason = reason,
      detail = lastDecision and lastDecision.detail or nil,
      attempts = outcome.attempts,
      opId = params.opId,
    }
  end

  local lastDecision = outcome.decision
  active.profile = outcome.record
  active.expiresAtSeconds = active.profile.lease.expiresAtSeconds
  active.renewedAtSeconds = active.profile.lease.renewedAtSeconds

  return {
    ok = true,
    status = profile_schema.COMMIT_STATUS.COMMITTED,
    idempotentReplay = false,
    retriedAfterReconcile = retriedAfterReconcile,
    opId = params.opId,
    opResult = profile_schema.deep_copy(lastDecision and lastDecision.opResult or nil),
    revision = active.profile.revision,
    attempts = outcome.attempts,
    profile = profile_schema.clone_profile(active.profile),
    sessionProfileData = profile_schema.to_session_profile_data(active.profile),
  }
end

-- 按“事件类型 + 稳定业务编号”组合去重键，余额、成长与结果回执在同一次 UpdateAsync 内提交。
function StoreMethods:apply_business_event(params, nowSeconds)
  assert(type(params) == "table", "business event params required")
  assert(is_non_empty_string(params.eventType), "eventType required")
  assert(is_non_empty_string(params.businessId), "businessId required")
  assert(type(params.mutator) == "function", "mutator function required")

  local opId = profile_schema.make_event_op_id(params.eventType, params.businessId)
  local result = self:apply_account_mutation({
    accountKey = params.accountKey,
    entryId = params.entryId,
    opId = opId,
    opType = params.eventType,
    mutator = params.mutator,
    renewLease = params.renewLease,
  }, nowSeconds)
  result.eventType = params.eventType
  result.businessId = params.businessId
  result.opId = opId
  result.dedupKey = opId
  return result
end

-- 双档对账读取：始终 UseCache=false；读失败或未知新版返回明确原因，供调用方保留线索。
function StoreMethods:read_account_profile(params)
  assert(type(params) == "table", "read params required")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  local actorKind = params.actorKind or constants.ACTOR_KINDS.PLAYER
  local storageKey = profile_schema.build_storage_key(params.accountKey, actorKind)
  local okRead, record, keyInfo, reason = read_without_cache(self, storageKey)
  local readFailed = reason == "read_failed"
  return {
    ok = okRead,
    found = not readFailed and record ~= nil,
    reason = reason,
    error = readFailed and record or nil,
    record = okRead and record or nil,
    rawRecord = not okRead and type(record) == "table" and profile_schema.clone_profile(record) or nil,
    storageKey = storageKey,
    keyInfo = keyInfo,
  }
end

function StoreMethods:record_test_progress(params, nowSeconds)
  assert(type(params) == "table", "params required")
  assert(is_non_empty_string(params.opId), "opId required for record_test_progress")
  local delta = params.delta or 1
  assert(type(delta) == "number" and delta > 0 and math.floor(delta) == delta, "delta must be a positive integer")
  local metadata = profile_schema.deep_copy(params.metadata)

  return self:apply_account_mutation({
    accountKey = params.accountKey,
    entryId = params.entryId,
    opId = params.opId,
    opType = params.opType or "test_progress",
    renewLease = params.renewLease,
    mutator = function(draft)
      draft.testProgress = draft.testProgress + delta
      return true, {
        delta = delta,
        testProgress = draft.testProgress,
        metadata = metadata,
      }
    end,
  }, nowSeconds)
end

local function check_release(store, active, params, outcome)
  local ok, record = read_without_cache(store, active.storageKey)
  if not ok or not record then
    outcome.needsReadback = true
    return outcome
  end
  outcome.needsReadback = nil
  local lease = record.lease
  if lease.ownerId == active.ownerId and lease.epoch == active.epoch then return outcome end
  if store.activeLeases[params.accountKey] == active then store.activeLeases[params.accountKey] = nil end
  local op = params.opId and record.processedOps[params.opId]
  if lease.ownerId or lease.epoch ~= active.epoch or (params.opId and not op) then
    return { ok = false, status = profile_schema.COMMIT_STATUS.CANCELLED,
      reason = profile_schema.CANCEL_REASON.LEASE_LOST, attempts = outcome.attempts }
  end
  return {
    ok = true, status = profile_schema.COMMIT_STATUS.COMMITTED,
    recoveredFromUnknown = true, released = true, opId = params.opId,
    opResult = op and profile_schema.deep_copy(op.result), revision = record.revision,
    attempts = outcome.attempts, profile = record,
  }
end

function StoreMethods:release_entry(params, nowSeconds)
  assert(type(params) == "table", "release params required")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(is_non_empty_string(params.entryId), "entryId required")
  assert(type(nowSeconds) == "number", "nowSeconds required")

  local active = self.activeLeases[params.accountKey]
  if not active or active.entryId ~= params.entryId then
    return {
      ok = false,
      status = profile_schema.COMMIT_STATUS.CANCELLED,
      reason = profile_schema.CANCEL_REASON.LEASE_LOST,
    }
  end

  local outcome = execute_update_with_retry(self, active.storageKey, function(currentValue)
    return profile_store.compute_release_transition(currentValue, {
      ownerId = active.ownerId,
      expectedEpoch = active.epoch,
      nowSeconds = nowSeconds,
      opId = params.opId,
      opType = params.opType,
      finalMutator = params.finalMutator,
    })
  end)

  if outcome.status == profile_schema.COMMIT_STATUS.UNKNOWN then
    outcome.ok, outcome.opId, outcome.storageKey = false, params.opId, active.storageKey
    return check_release(self, active, params, outcome)
  end

  if self.activeLeases[params.accountKey] == active then
    self.activeLeases[params.accountKey] = nil
  end

  if outcome.status == profile_schema.COMMIT_STATUS.CANCELLED then
    local lastDecision = outcome.decision
    local reason = lastDecision and lastDecision.reason or profile_schema.CANCEL_REASON.LEASE_LOST
    return {
      ok = false,
      status = profile_schema.COMMIT_STATUS.CANCELLED,
      reason = reason,
      detail = lastDecision and lastDecision.detail or nil,
      attempts = outcome.attempts,
    }
  end

  local lastDecision = outcome.decision
  local releasedProfile = outcome.record
  return {
    ok = true,
    status = profile_schema.COMMIT_STATUS.COMMITTED,
    released = true,
    opId = params.opId,
    opResult = profile_schema.deep_copy(lastDecision and lastDecision.opResult or nil),
    revision = releasedProfile.revision,
    attempts = outcome.attempts,
    profile = releasedProfile,
  }
end

function StoreMethods:enqueue_account_task(accountKey, entryId, opId, taskFn)
  assert(is_non_empty_string(accountKey), "accountKey required")
  assert(is_non_empty_string(entryId), "entryId required")
  assert(type(taskFn) == "function", "taskFn required")

  self.taskSeq = self.taskSeq + 1
  local taskId = string.format("%s:task:%d", accountKey, self.taskSeq)
  local queue = self.queuesByAccount[accountKey]
  if not queue then
    queue = { inFlight = false, items = {} }
    self.queuesByAccount[accountKey] = queue
  end

  local task = {
    taskId = taskId,
    accountKey = accountKey,
    entryId = entryId,
    opId = opId,
    run = taskFn,
  }
  queue.items[#queue.items + 1] = task
  return {
    taskId = taskId,
    accountKey = accountKey,
    entryId = entryId,
    opId = opId,
    queueDepth = #queue.items,
  }
end

function StoreMethods:get_pending_queue_depth(accountKey)
  local queue = self.queuesByAccount[accountKey]
  if not queue then
    return 0
  end
  return #queue.items
end

function StoreMethods:step_account_queue(accountKey)
  local queue = self.queuesByAccount[accountKey]
  if not queue or queue.inFlight or #queue.items == 0 then
    return nil
  end
  local task = table.remove(queue.items, 1)
  queue.inFlight = true
  local previous = self.activeLeases[accountKey]
  local ok, resultOrErr = pcall(task.run)
  queue.inFlight = false
  if #queue.items == 0 then
    self.queuesByAccount[accountKey] = nil
  end
  if not ok then
    return {
      ok = false,
      taskId = task.taskId,
      accountKey = task.accountKey,
      entryId = task.entryId,
      opId = task.opId,
      error = tostring(resultOrErr),
    }
  end
  return {
    ok = true,
    taskId = task.taskId,
    accountKey = task.accountKey,
    entryId = task.entryId,
    opId = task.opId,
    result = resultOrErr,
    endedEntryId = previous and self.activeLeases[accountKey] ~= previous and previous.entryId or nil,
  }
end

function StoreMethods:drain_account_queue(accountKey)
  local completed = {}
  while self:get_pending_queue_depth(accountKey) > 0 do
    local stepped = self:step_account_queue(accountKey)
    if not stepped then
      break
    end
    completed[#completed + 1] = stepped
  end
  return completed
end

function StoreMethods:create_async_guard(accountKey, entryId)
  assert(is_non_empty_string(accountKey), "accountKey required")
  assert(is_non_empty_string(entryId), "entryId required")
  local active = self.activeLeases[accountKey]
  return {
    accountKey = accountKey,
    entryId = entryId,
    ownerId = active and active.ownerId or nil,
    epoch = active and active.epoch or nil,
  }
end

function StoreMethods:verify_async_guard(guard, accountKey, entryId)
  if type(guard) ~= "table" then
    return false, "invalid_guard"
  end
  if guard.accountKey ~= accountKey then
    return false, "account_mismatch"
  end
  if guard.entryId ~= entryId then
    return false, "entry_mismatch"
  end
  local active = self.activeLeases[accountKey]
  if not active or active.entryId ~= guard.entryId then
    return false, "stale_entry"
  end
  if guard.ownerId ~= nil and active.ownerId ~= guard.ownerId then
    return false, "stale_owner"
  end
  if guard.epoch ~= active.epoch then return false, "stale_epoch" end
  return true, nil
end

local function make_save_task_key(accountKey, entryId)
  return tostring(accountKey) .. "::" .. tostring(entryId)
end

local function record_unresolved_save(store, task, reason, nowSeconds)
  store.unresolvedSaves[#store.unresolvedSaves + 1] = {
    taskKey = task.taskKey,
    accountKey = task.accountKey,
    entryId = task.entryId,
    storageKey = task.storageKey,
    opId = task.pendingWriteOpId or task.opId,
    reason = reason or "unknown",
    recordedAtSeconds = nowSeconds,
  }
end

function StoreMethods:register_leave_save_task(params, nowSeconds)
  assert(type(params) == "table", "params required")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(is_non_empty_string(params.entryId), "entryId required")

  local taskKey = make_save_task_key(params.accountKey, params.entryId)
  local existing = self.pendingSaveTasks[taskKey]
  if existing then
    return {
      taskKey = existing.taskKey,
      accountKey = existing.accountKey,
      entryId = existing.entryId,
      storageKey = existing.storageKey,
      opId = existing.opId,
      reused = true,
    }
  end

  local active = self.activeLeases[params.accountKey]
  local storageKey = active and active.storageKey
    or profile_schema.build_storage_key(params.accountKey, params.actorKind)

  local task = {
    taskKey = taskKey,
    accountKey = params.accountKey,
    entryId = params.entryId,
    storageKey = storageKey,
    opId = params.opId,
    opType = params.opType,
    finalMutator = params.finalMutator,
    registeredAtSeconds = nowSeconds or 0,
    completed = false,
  }
  self.pendingSaveTasks[taskKey] = task

  return {
    taskKey = taskKey,
    accountKey = task.accountKey,
    entryId = task.entryId,
    storageKey = task.storageKey,
    opId = task.opId,
    reused = false,
  }
end

-- 关服可在补写等待期间结束。保留待写编号用于追踪，释放本身不能用它登记成功。
function StoreMethods:set_pending_leave_write(taskKey, opId)
  local task = self.pendingSaveTasks[taskKey]
  if task then task.pendingWriteOpId = opId end
end

function StoreMethods:list_pending_save_tasks()
  local keys = {}
  for taskKey in pairs(self.pendingSaveTasks) do
    keys[#keys + 1] = taskKey
  end
  table.sort(keys)
  local list = {}
  for _, taskKey in ipairs(keys) do
    local task = self.pendingSaveTasks[taskKey]
    list[#list + 1] = {
      taskKey = task.taskKey,
      accountKey = task.accountKey,
      entryId = task.entryId,
      storageKey = task.storageKey,
      opId = task.opId,
      registeredAtSeconds = task.registeredAtSeconds,
    }
  end
  return list
end

function StoreMethods:list_unresolved_saves()
  return profile_schema.deep_copy(self.unresolvedSaves)
end

function StoreMethods:get_reconcile_history()
  return profile_schema.deep_copy(self.reconcileHistory)
end

function StoreMethods:run_leave_save_task(taskKey, nowSeconds, writeFailure, retry)
  local task = self.pendingSaveTasks[taskKey]
  if not task then
    return nil
  end
  local result
  if writeFailure then
    local lease = self.activeLeases[task.accountKey]
    if lease and lease.entryId == task.entryId then self.activeLeases[task.accountKey] = nil end
    task.opId = writeFailure.opId or task.opId
    result = {
      ok = false, status = profile_schema.COMMIT_STATUS.UNKNOWN,
      reason = writeFailure.reason or "leave_write_failed", opId = task.opId,
    }
  else
    local params = {
      accountKey = task.accountKey,
      entryId = task.entryId,
      opId = task.opId,
      opType = task.opType,
      finalMutator = task.finalMutator,
    }
    local active = self.activeLeases[task.accountKey]
    result = self:release_entry(params, nowSeconds)
    while retry and result.status == profile_schema.COMMIT_STATUS.UNKNOWN do
      local nextAttempt = retry(result)
      if not nextAttempt or self.pendingSaveTasks[taskKey] ~= task then break end
      nowSeconds = nextAttempt
      if self.activeLeases[task.accountKey] ~= active then
        result = { ok = false, status = profile_schema.COMMIT_STATUS.CANCELLED,
          reason = profile_schema.CANCEL_REASON.LEASE_LOST }
      elseif result.needsReadback then
        result = check_release(self, active, params, result)
      else
        result = self:release_entry(params, nowSeconds)
      end
    end
  end

  if self.pendingSaveTasks[taskKey] ~= task then
    return result
  end

  if result.ok or result.status == profile_schema.COMMIT_STATUS.CANCELLED then
    self.pendingSaveTasks[taskKey] = nil
    task.completed = true
    self.completedSaveTasks[taskKey] = {
      ok = result.ok == true,
      status = result.status,
      completedAtSeconds = nowSeconds,
    }
  else
    self.pendingSaveTasks[taskKey] = nil
    self.completedSaveTasks[taskKey] = {
      ok = false,
      status = result.status,
      completedAtSeconds = nowSeconds,
    }
    local active = self.activeLeases[task.accountKey]
    if active and active.entryId == task.entryId then self.activeLeases[task.accountKey] = nil end
    record_unresolved_save(self, task, result.reason or result.error or "unknown", nowSeconds)
  end
  return result
end

function StoreMethods:begin_shutdown_tracking(nowSeconds)
  local now = nowSeconds or 0
  local activeAccounts = {}
  for accountKey in pairs(self.activeLeases) do
    activeAccounts[#activeAccounts + 1] = accountKey
  end
  table.sort(activeAccounts)
  for _, accountKey in ipairs(activeAccounts) do
    local active = self.activeLeases[accountKey]
    if active then
      self:register_leave_save_task({
        accountKey = active.accountKey,
        entryId = active.entryId,
        actorKind = active.actorKind,
      }, now)
    end
  end

  local taskKeys = {}
  local pendingTasks = {}
  for taskKey in pairs(self.pendingSaveTasks) do
    taskKeys[#taskKeys + 1] = taskKey
  end
  table.sort(taskKeys)
  for index = 1, #taskKeys do
    local task = self.pendingSaveTasks[taskKeys[index]]
    pendingTasks[index] = {
      taskKey = task.taskKey,
      accountKey = task.accountKey,
      entryId = task.entryId,
      storageKey = task.storageKey,
      opId = task.opId,
    }
  end

  return {
    startedAtSeconds = now,
    startUnresolvedCount = #self.unresolvedSaves,
    taskKeys = taskKeys,
    pendingTasks = pendingTasks,
  }
end

function StoreMethods:finalize_shutdown_tracking(tracker, params)
  assert(type(tracker) == "table", "tracker must be a table")
  local cfg = type(params) == "table" and params or {}
  local nowSeconds = cfg.nowSeconds or 0
  local elapsedSeconds = cfg.elapsedSeconds or 0
  local maxWaitSeconds = self.shutdownWaitTimeoutSeconds

  local completedCount = 0
  for _, taskKey in ipairs(tracker.taskKeys or {}) do
    local pending = self.pendingSaveTasks[taskKey]
    if pending then
      self.pendingSaveTasks[taskKey] = nil
      local active = self.activeLeases[pending.accountKey]
      if active and active.entryId == pending.entryId then self.activeLeases[pending.accountKey] = nil end
      record_unresolved_save(self, pending, cfg.timeoutReason or "shutdown_timeout", nowSeconds)
    else
      local done = self.completedSaveTasks[taskKey]
      if done and done.ok == true then
        completedCount = completedCount + 1
      end
    end
  end

  local newUnresolved = {}
  local startCount = tracker.startUnresolvedCount or 0
  for i = startCount + 1, #self.unresolvedSaves do
    newUnresolved[#newUnresolved + 1] = profile_schema.deep_copy(self.unresolvedSaves[i])
  end

  local timedOut = elapsedSeconds >= maxWaitSeconds or #newUnresolved > 0
  return {
    maxWaitSeconds = maxWaitSeconds,
    elapsedSeconds = math.min(elapsedSeconds, maxWaitSeconds),
    timedOut = timedOut,
    completedCount = completedCount,
    unresolved = newUnresolved,
    remainingPendingCount = #self:list_pending_save_tasks(),
  }
end

function StoreMethods:run_shutdown_flush(params)
  local cfg = type(params) == "table" and params or {}
  local nowSeconds = cfg.nowSeconds or 0
  local tracker = self:begin_shutdown_tracking(nowSeconds)

  for _, taskKey in ipairs(tracker.taskKeys) do
    self:run_leave_save_task(taskKey, nowSeconds)
  end

  return self:finalize_shutdown_tracking(tracker, cfg)
end

return profile_store
