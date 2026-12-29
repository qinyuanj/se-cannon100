-- 不变式：转换函数只做纯计算且无外部副作用；仅在只读确认为新玩家空值时建档；旧持有者迟到写入与释放一律取消。
local constants = require("common.core.constants")
local growth = require("common.domain.growth")
local profile_schema = require("server.rules.profile_schema")
local settlement = require("server.rules.kill_settlement")
local datastore_governor = require("server.rules.datastore_governor")

local profile_store = {}
local StoreMethods = {}
StoreMethods.__index = StoreMethods

local MAX_RENEW_BASE_DELAY_SECONDS = 4
local RETRY_STAGGER_SLOTS = 8
local ACTIVE_LEASE_POLL_MAX_SECONDS = 5
local STAGGER_TIME_EPSILON_SECONDS = 1e-9

local LOCAL_SNAPSHOT_FALLBACK_NOTICE =
  "宿主缺少跨次存储能力，已降级为本地隔离快照恢复，不代表真实 DataStore 跨次读回"

local function is_non_empty_string(value)
  return type(value) == "string" and #value > 0
end

local function is_finite_number(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
end

local function stable_hash(text)
  local value = 0
  local source = tostring(text or "")
  for index = 1, #source do
    value = (value * 131 + source:byte(index)) % 2147483647
  end
  return value
end

local function deterministic_phase(key, slots)
  local count = math.max(1, math.floor(slots or RETRY_STAGGER_SLOTS))
  if count <= 1 then
    return 0
  end
  return stable_hash(key) % count
end

local function message_has_error_code(message, code)
  local needle = string.lower(tostring(code))
  local position = 1
  while true do
    local found = message:find(needle, position, true)
    if not found then
      return false
    end
    local before = found > 1 and message:sub(found - 1, found - 1) or ""
    local after = message:sub(found + #needle, found + #needle)
    if not before:match("%d") and not after:match("%d") then
      return true
    end
    position = found + #needle
  end
end

local READ_THROTTLE_CODES = { 301, 305, 311, 321, 331 }
local WRITE_THROTTLE_CODES = { 302, 306, 312, 322, 332 }
local NOT_READY_CODES = { 412, 413, 414 }

local function extract_error_code(err)
  if type(err) ~= "table" then return nil end
  local sources = { err }
  for _, key in ipairs({ "response", "Response", "details", "Details", "error", "Error" }) do
    if type(err[key]) == "table" then sources[#sources + 1] = err[key] end
  end
  for _, source in ipairs(sources) do
    for _, key in ipairs({ "code", "Code", "errorCode", "ErrorCode", "statusCode", "StatusCode" }) do
      local value = source[key]
      if type(value) == "string" then value = tonumber(value) end
      if is_finite_number(value) and math.floor(value) == value then return value end
    end
  end
  return nil
end

local function code_in(list, target)
  if target == nil then return false end
  for _, value in ipairs(list) do
    if value == target then return true end
  end
  return false
end

local function extract_error_message(err)
  if type(err) == "table" then
    local message = err.message or err.Message or err.error or err.err or err.statusMessage
    if message ~= nil then return tostring(message) end
  end
  return tostring(err or "")
end

-- 宿主结构化 retry-after 优先且不截断；字段可能挂在错误表本体或嵌套响应中。
local function extract_structured_retry_after(err)
  local best = nil
  local function consider(value)
    if is_finite_number(value) and value > 0 and (best == nil or value > best) then
      best = value
    end
  end
  local function consider_seconds(value)
    if type(value) == "string" then value = tonumber(value) end
    consider(value)
  end
  local function consider_milliseconds(value)
    if type(value) == "string" then value = tonumber(value) end
    if is_finite_number(value) and value > 0 then consider(value / 1000) end
  end
  if type(err) == "table" then
    local sources = { err }
    for _, key in ipairs({ "response", "Response", "details", "Details", "retryAfter", "RetryAfter" }) do
      if type(err[key]) == "table" then sources[#sources + 1] = err[key] end
    end
    for _, source in ipairs(sources) do
      for _, key in ipairs({ "retryAfterSeconds", "RetryAfterSeconds", "retry_after_seconds", "retryAfter", "RetryAfter", "retry_after" }) do
        consider_seconds(source[key])
      end
      for _, key in ipairs({ "RetryAfterMs", "retryAfterMs", "retry_after_ms", "retryAfterMilliseconds", "retry_after_milliseconds" }) do
        consider_milliseconds(source[key])
      end
    end
  end
  local text = extract_error_message(err)
  for value in text:gmatch("[Rr]etry[%-_ ]?[Aa]fter[%-_ ]?[Mm][Ss][\"']?%s*[:=]%s*[\"']?(%d+%.?%d*)") do
    consider_milliseconds(value)
  end
  for value in text:gmatch("[Rr]etry[%-_ ]?[Aa]fter[%-_ ]?[Ss]econds[\"']?%s*[:=]%s*[\"']?(%d+%.?%d*)") do
    consider_seconds(value)
  end
  for value in text:gmatch("retry_after_milliseconds[\"']?%s*[:=]%s*[\"']?(%d+%.?%d*)") do
    consider_milliseconds(value)
  end
  for value in text:gmatch("retry_after_seconds[\"']?%s*[:=]%s*[\"']?(%d+%.?%d*)") do
    consider_seconds(value)
  end
  return best
end

local function classify_datastore_error(err)
  local msg = string.lower(extract_error_message(err))
  local structuredCode = extract_error_code(err)
  local code = structuredCode
  if code_in(READ_THROTTLE_CODES, structuredCode) or msg:find("readthrottle", 1, true)
    or msg:find("read throttle", 1, true)
    or msg:find("normalreadspacethrottle", 1, true) then
    if code == nil then
      for _, candidate in ipairs(READ_THROTTLE_CODES) do
        if message_has_error_code(msg, candidate) then code = candidate break end
      end
    end
    return { kind = "read_throttle", code = code, retryAfterSeconds = extract_structured_retry_after(err) }
  end
  if structuredCode == nil then
    for _, candidate in ipairs(READ_THROTTLE_CODES) do
      if message_has_error_code(msg, candidate) then code = candidate break end
    end
  end
  if code and code_in(READ_THROTTLE_CODES, code) then
    return { kind = "read_throttle", code = code, retryAfterSeconds = extract_structured_retry_after(err) }
  end

  code = structuredCode
  if code_in(WRITE_THROTTLE_CODES, structuredCode) or msg:find("writethrottle", 1, true)
    or msg:find("write throttle", 1, true) then
    if code == nil then
      for _, candidate in ipairs(WRITE_THROTTLE_CODES) do
        if message_has_error_code(msg, candidate) then code = candidate break end
      end
    end
    return { kind = "write_throttle", code = code, retryAfterSeconds = extract_structured_retry_after(err) }
  end
  if structuredCode == nil then
    for _, candidate in ipairs(WRITE_THROTTLE_CODES) do
      if message_has_error_code(msg, candidate) then code = candidate break end
    end
  end
  if code and code_in(WRITE_THROTTLE_CODES, code) then
    return { kind = "write_throttle", code = code, retryAfterSeconds = extract_structured_retry_after(err) }
  end

  if code_in(NOT_READY_CODES, structuredCode) then
    return { kind = "service_not_ready", code = structuredCode }
  end
  code = nil
  for _, candidate in ipairs(NOT_READY_CODES) do
    if message_has_error_code(msg, candidate) then code = candidate break end
  end
  if code then return { kind = "service_not_ready", code = code } end
  if msg:find("datastoreservicesnotready", 1, true)
    or msg:find("notready", 1, true)
    or msg:find("not ready", 1, true)
    or msg:find("datastoreserviceerror", 1, true)
    or msg:find("datastoreservicenotreach", 1, true) then
    return { kind = "service_not_ready", code = structuredCode }
  end

  if structuredCode == 504 or message_has_error_code(msg, 504)
    or msg:find("versionmismatch", 1, true)
    or msg:find("version mismatch", 1, true)
    or msg:find("conflict", 1, true)
    or msg:find("etag", 1, true)
    or msg:find("precondition", 1, true) then
    return { kind = "version_conflict", code = structuredCode or 504 }
  end
  return { kind = "unknown", code = structuredCode }
end
profile_store.classify_datastore_error = classify_datastore_error

local function resolve_now(store, fallbackNow)
  local fallback = is_finite_number(fallbackNow) and fallbackNow or nil
  if type(store.nowClock) == "function" then
    local ok, value = pcall(store.nowClock)
    if ok and is_finite_number(value) then
      if fallback ~= nil and fallback > value then
        return fallback
      end
      return value
    end
  end
  return fallback or 0
end

local function write_clock_now(store, baseSeconds)
  local result = baseSeconds
  if type(store.writeClock) == "function" then
    local ok, value = pcall(store.writeClock)
    if ok and is_finite_number(value) then result = math.max(result, value) end
  end
  return result
end

local function governor_retry_after(store, nowSeconds)
  return store.governor:retry_after(write_clock_now(store, nowSeconds))
end

local function cooldown_retry_after(store, nowSeconds)
  local remaining = governor_retry_after(store, nowSeconds)
  if remaining > 0 then return remaining end
  return datastore_governor.QUEUE_RETRY_AFTER_SECONDS
end

local function is_read_cooling_down(store, nowSeconds)
  return store.governor:is_cooling_down(write_clock_now(store, nowSeconds))
end

local function admission_retry(admission)
  if type(admission) ~= "table" then return 0, nil end
  local retryAfter = is_finite_number(admission.retryAfterSeconds) and admission.retryAfterSeconds or 0
  if admission.queued and retryAfter <= 0 then
    retryAfter = datastore_governor.QUEUE_RETRY_AFTER_SECONDS
  end
  if retryAfter <= 0 then return 0, nil end
  return retryAfter, retryAfter
end

local function not_dispatched_update_outcome(admission)
  local retryAfterSeconds, sharedRetryAfterSeconds = admission_retry(admission)
  return {
    status = profile_schema.COMMIT_STATUS.UNKNOWN,
    reason = "update_not_dispatched",
    attempts = 0,
    transformRan = false,
    readbackRequired = false,
    throttled = admission.throttled == true,
    notDispatched = true,
    queued = admission.queued == true,
    admissionReason = admission.reason,
    retryAfterSeconds = retryAfterSeconds,
    sharedRetryAfterSeconds = sharedRetryAfterSeconds,
    retryAtSeconds = admission.retryAtSeconds,
    retryable = true,
    conflictExhausted = false,
  }
end

local function with_admission(receipt, metadata)
  local value = metadata or {}
  receipt.retryAfterSeconds = value.retryAfterSeconds
  receipt.sharedRetryAfterSeconds = value.sharedRetryAfterSeconds
  receipt.retryAtSeconds = value.retryAtSeconds
  receipt.admissionReason = value.admissionReason
  receipt.notDispatched = value.notDispatched == true
  receipt.queued = value.queued == true
  receipt.throttled = value.throttled == true
  return receipt
end

function profile_store.failure_receipt(opId, result)
  local value = type(result) == "table" and result or {}
  return with_admission({
    opId = opId or value.opId,
    blockingOpId = value.blockingOpId,
    reason = value.reason,
    error = value.error,
    readbackRequired = value.readbackRequired == true,
    readbackDeferred = value.readbackDeferred == true,
  }, value)
end

function profile_store.staggered_retry_delay(key, baseSeconds, slots)
  local base = is_finite_number(baseSeconds) and baseSeconds >= 0
    and baseSeconds
    or constants.SYNC_RETRY_INTERVAL_SECONDS
  local count = math.max(1, math.floor(slots or RETRY_STAGGER_SLOTS))
  if count <= 1 or base == 0 then
    return base
  end
  -- 在 [base/2, base) 内按确定性相位提前发起重试：严格小于上界，同时避免同帧齐射。
  local phase = deterministic_phase(key, count)
  return base * ((count * 2 - 1 - phase) / (count * 2))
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

local function resolve_isolation(baseIsolation, overrideAlias)
  return profile_schema.build_isolation_metadata({
    mapId = baseIsolation.mapId,
    environment = baseIsolation.environment,
    dataStoreName = baseIsolation.dataStoreName,
    testScope = baseIsolation.testScope,
    testAccountAlias = is_non_empty_string(overrideAlias) and overrideAlias or baseIsolation.testAccountAlias,
  })
end

local function read_without_cache(store, storageKey, options)
  local opts = type(options) == "table" and options or {}
  local nowSeconds = resolve_now(store, opts.nowSeconds)
  local dispatchNow = write_clock_now(store, nowSeconds)
  local ticket, admission = store.governor:acquire({
    kind = "read",
    priority = opts.priority or datastore_governor.PRIORITY.BUSINESS,
    renewalAccountKey = opts.renewalAccountKey,
    requiresWriteReserve = opts.requiresWriteReserve,
    nowSeconds = dispatchNow,
    deadlineSeconds = opts.deadlineSeconds or math.huge,
  })
  if not ticket then
    local retryAfterSeconds, sharedRetryAfterSeconds = admission_retry(admission)
    local err = admission.reason == "cooldown" and "read_throttled_cooldown" or "read_not_dispatched"
    return false, err, nil, "read_failed", {
      throttled = admission.throttled == true,
      cooldown = admission.reason == "cooldown",
      notDispatched = true,
      queued = admission.queued == true,
      admissionReason = admission.reason,
      retryAfterSeconds = retryAfterSeconds,
      sharedRetryAfterSeconds = sharedRetryAfterSeconds,
      retryAtSeconds = admission.retryAtSeconds,
      generation = admission.generation,
    }
  end
  local ok, recordOrErr, keyInfo = pcall(store.storage.get, storageKey, {
    UseCache = false,
    WithKeyInfo = true,
    ReadKind = opts.readKind or "explicit",
  })
  if not ok then
    local err = extract_error_message(recordOrErr)
    local errorClass = classify_datastore_error(recordOrErr)
    local throttled = errorClass.kind == "read_throttle"
    local completionNow = write_clock_now(store, resolve_now(store, dispatchNow))
    local completion = store.governor:complete(ticket, {
      ok = false,
      throttled = throttled,
      retryAfterSeconds = errorClass.retryAfterSeconds,
      nowSeconds = completionNow,
    })
    local metadata = {
      errorCode = errorClass.code,
      throttled = throttled,
      notDispatched = false,
      generation = completion and completion.generation or nil,
      coalesced = completion and completion.coalesced == true or false,
      cooldownUntilSeconds = throttled and completion and completion.deadlineSeconds or nil,
    }
    if throttled then
      metadata.throttled = true
      metadata.retryAfterSeconds = completion and completion.retryAfterSeconds or 0
      metadata.sharedRetryAfterSeconds = metadata.retryAfterSeconds
      metadata.retryAtSeconds = completion and completion.deadlineSeconds or nil
    end
    return false, err, nil, "read_failed", metadata
  end
  local completionNow = write_clock_now(store, resolve_now(store, dispatchNow))
  store.governor:complete(ticket, { ok = true, nowSeconds = completionNow })
  if recordOrErr ~= nil then
    local upgraded, reason = profile_schema.upgrade_profile(recordOrErr)
    if not upgraded then return false, recordOrErr, keyInfo, reason end
    recordOrErr = upgraded
  end
  return true, recordOrErr, profile_schema.deep_copy(keyInfo)
end

local function effective_deadline(store, accountKey, explicitDeadline)
  local globalDeadline = type(store.getWriteDeadline) == "function"
    and store.getWriteDeadline(accountKey) or nil
  return math.min(explicitDeadline or math.huge, globalDeadline or math.huge)
end

function StoreMethods:leave_task_key(accountKey, entryId)
  local active = self.activeLeases[accountKey]
  local key = accountKey .. "::" .. entryId
  if not active or active.entryId ~= entryId then return key end
  return key .. "::" .. active.ownerId .. "::" .. active.epoch
end

local function write_deadline(store, options)
  return effective_deadline(store, options.accountKey, options.deadlineSeconds)
end

local function write_deadline_reached(store, options, nowSeconds)
  local dispatchNow = store.writeClock and math.max(nowSeconds, store.writeClock()) or nowSeconds
  return dispatchNow >= write_deadline(store, options)
end

local function write_timeout()
  return {
    status = profile_schema.COMMIT_STATUS.UNKNOWN,
    reason = "write_deadline_exceeded",
    attempts = 0,
    transformRan = false,
    readbackRequired = false,
    notDispatched = true,
    throttled = false,
  }
end

local function execute_update_with_retry(store, storageKey, runTransform, options)
  local opts = type(options) == "table" and options or {}
  local maxAttempts = store.maxConflictRetries
  local lastErr = nil
  local priority = opts.priority or datastore_governor.PRIORITY.BUSINESS
  for attempt = 1, maxAttempts do
    local lastDecision = nil
    local transformRan = false
    -- 平台可能在同一次调用内重入转换，只有显式冲突重试才重新取时。
    local attemptNow = resolve_now(store, opts.nowSeconds)
    local admissionNow = write_clock_now(store, attemptNow)
    if admissionNow >= write_deadline(store, opts) then return write_timeout() end
    local ticket, admission = store.governor:acquire({
      kind = "update",
      priority = priority,
      renewalAccountKey = priority == datastore_governor.PRIORITY.RENEWAL and opts.accountKey or nil,
      nowSeconds = admissionNow,
      deadlineSeconds = write_deadline(store, opts),
    })
    if not ticket then
      return not_dispatched_update_outcome(admission)
    end
    local active = store.activeLeases[opts.accountKey]
    if active then active.writesInFlight = (active.writesInFlight or 0) + 1 end
    local ok, updatedOrErr, keyInfo = pcall(store.storage.update, storageKey, function(currentValue, currentKeyInfo)
      transformRan = true
      local nextValue, decision = runTransform(currentValue, attemptNow, currentKeyInfo)
      lastDecision = decision
      return nextValue
    end)
    if active then active.writesInFlight = active.writesInFlight - 1 end
    local completionNow = write_clock_now(store, resolve_now(store, admissionNow))
    local errorClass = nil
    local errorMessage = nil
    if not ok then
      errorMessage = extract_error_message(updatedOrErr)
      errorClass = classify_datastore_error(updatedOrErr)
    end
    local completion = store.governor:complete(ticket, {
      ok = ok,
      throttled = errorClass ~= nil
        and (errorClass.kind == "read_throttle" or errorClass.kind == "write_throttle"),
      retryAfterSeconds = errorClass and errorClass.retryAfterSeconds or nil,
      nowSeconds = completionNow,
    })

    if ok then
      if updatedOrErr == nil then
        if lastDecision and lastDecision.status == profile_schema.COMMIT_STATUS.COMMITTED
          and lastDecision.existingRecord then
          return {
            status = profile_schema.COMMIT_STATUS.COMMITTED,
            record = lastDecision.existingRecord,
            decision = lastDecision,
            attempts = attempt,
          }
        end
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
          attemptAtSeconds = attemptNow,
          transformRan = transformRan,
          readbackRequired = transformRan,
        }
      end
      local record, reason = profile_schema.upgrade_profile(updatedOrErr)
      if not record then
        return {
          status = profile_schema.COMMIT_STATUS.UNKNOWN,
          reason = reason,
          attempts = attempt,
          attemptAtSeconds = attemptNow,
          transformRan = transformRan,
          readbackRequired = transformRan,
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

    lastErr = errorMessage
    if errorClass.kind == "version_conflict" then
      if attempt >= maxAttempts then
        return {
          status = profile_schema.COMMIT_STATUS.UNKNOWN,
          reason = "conflict_exhausted",
          error = lastErr,
          attempts = attempt,
          transformRan = transformRan,
          readbackRequired = transformRan,
          conflictExhausted = true,
        }
      end
    else
      local throttled = errorClass.kind == "read_throttle" or errorClass.kind == "write_throttle"
      local retryAfterSeconds = nil
      if throttled then
        retryAfterSeconds = completion and completion.retryAfterSeconds or 0
      elseif not transformRan then
        retryAfterSeconds = profile_store.staggered_retry_delay(
          opts.retryKey or storageKey,
          constants.SYNC_RETRY_INTERVAL_SECONDS
        )
      end
      return {
        status = profile_schema.COMMIT_STATUS.UNKNOWN,
        reason = "update_error_unknown",
        error = lastErr,
        attempts = attempt,
        errorCode = errorClass.code,
        errorKind = errorClass.kind,
        attemptAtSeconds = attemptNow,
        transformRan = transformRan,
        readbackRequired = transformRan,
        throttled = throttled,
        notDispatched = false,
        queued = false,
        coalesced = completion and completion.coalesced == true or false,
        cooldownUntilSeconds = throttled and completion and completion.deadlineSeconds or nil,
        generation = completion and completion.generation or nil,
        retryAtSeconds = throttled and completion and completion.deadlineSeconds or nil,
        readThrottled = errorClass.kind == "read_throttle",
        writeThrottled = errorClass.kind == "write_throttle",
        retryable = not transformRan or throttled or errorClass.kind == "service_not_ready",
        retryAfterSeconds = retryAfterSeconds,
        sharedRetryAfterSeconds = throttled and retryAfterSeconds or nil,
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

local function same_active_lease(lease, active)
  return type(lease) == "table" and lease.ownerId == active.ownerId
    and lease.epoch == active.epoch and lease.entryId == active.entryId
end

local function claim_superseded(record, claim)
  if not claim then return false end
  if not record then return claim.baseRevision ~= 0 end
  return record.revision ~= claim.baseRevision and not same_active_lease(record.lease, claim)
end

function profile_store.compute_claim_transition(currentRecord, params)
  assert(type(params) == "table", "claim params required")
  local nowSeconds = params.nowSeconds
  local leaseTtlSeconds = params.leaseTtlSeconds or profile_schema.DEFAULT_LEASE_TTL_SECONDS

  if currentRecord == nil then
    if claim_superseded(nil, params.claim) then
      return nil, { status = profile_schema.COMMIT_STATUS.CANCELLED, reason = profile_schema.CANCEL_REASON.LEASE_LOST }
    end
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
  if (lease.ownerId == params.ownerId or not lease.ownerId or nowSeconds >= lease.expiresAtSeconds)
    and claim_superseded(draft, params.claim) then
    return nil, {
      status = profile_schema.COMMIT_STATUS.CANCELLED, reason = profile_schema.CANCEL_REASON.LEASE_LOST,
      existingRecord = draft,
    }
  end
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
  lease.releaseReceipt = nil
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

local function check_lease_ownership(lease, params, requireUnexpired)
  if lease.ownerId == nil or lease.ownerId ~= params.ownerId then
    return false, profile_schema.CANCEL_REASON.LEASE_LOST
  end
  if params.expectedEpoch ~= nil and lease.epoch ~= params.expectedEpoch then
    return false, profile_schema.CANCEL_REASON.EPOCH_MISMATCH
  end
  if params.entryId ~= nil and lease.entryId ~= params.entryId then
    return false, profile_schema.CANCEL_REASON.LEASE_LOST
  end
  if requireUnexpired and params.nowSeconds >= lease.expiresAtSeconds then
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

  local okLease, leaseReason = check_lease_ownership(draft.lease, params, true)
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

  local finalWrite = params.leaving == true and params.entryId ~= nil
  local okLease, leaseReason = check_lease_ownership(draft.lease, params, not finalWrite)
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
  if not finalWrite and params.renewLease ~= false then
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

local function matching_release_receipt(record, params)
  local lease = record.lease
  local receipt = lease.releaseReceipt
  if lease.ownerId == nil and lease.epoch == params.expectedEpoch and type(receipt) == "table"
    and receipt.ownerId == params.ownerId and receipt.entryId == params.entryId
    and (receipt.requestId or receipt.opId or receipt.entryId) == (params.requestId or params.opId or params.entryId)
    and (params.opId == nil or receipt.opId == params.opId) then
    return receipt
  end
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

  local receipt = matching_release_receipt(draft, params)
  if receipt then
    return nil, {
      status = profile_schema.COMMIT_STATUS.COMMITTED,
      existingRecord = draft,
      released = true,
      idempotentReplay = true,
      opId = receipt.opId,
      opResult = profile_schema.deep_copy(receipt.opResult),
      revision = draft.revision,
      epoch = draft.lease.epoch,
    }
  end
  -- 到期后仍可释放原代次，但不能越过接管写入主档。
  local okLease, leaseReason = check_lease_ownership(draft.lease, params, false)
  if not okLease then
    return nil, { status = profile_schema.COMMIT_STATUS.CANCELLED, reason = leaseReason }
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
  draft.lease.releaseReceipt = {
    ownerId = params.ownerId,
    entryId = params.entryId,
    requestId = params.requestId,
    opId = opId,
    opResult = profile_schema.deep_copy(opResult),
  }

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

local function renewal_phase_delay(store, active, stagger)
  if not stagger or active.renewalPhaseApplied then return 0 end
  local slots = math.max(1, math.min(RETRY_STAGGER_SLOTS, math.floor(store.leaseRenewIntervalSeconds)))
  return deterministic_phase(active.accountKey .. ":normal-renew", slots)
end

local function renewal_due_at(store, active, phaseDelay)
  local dueAt
  if active.renewRetry then
    dueAt = active.renewRetry.atSeconds
  else
    local safetySeconds = math.min(constants.SYNC_RETRY_INTERVAL_SECONDS, store.leaseTtlSeconds / 2)
    dueAt = math.min(active.renewedAtSeconds + store.leaseRenewIntervalSeconds + phaseDelay,
      active.expiresAtSeconds - safetySeconds)
  end
  -- 未确认续租的最晚可能到期是硬边界；退避不得把调度推到该时刻之后。
  if active.renewUnconfirmedUntilSeconds then
    return math.min(dueAt, active.renewUnconfirmedUntilSeconds)
  end
  return dueAt
end

function profile_store.is_persistent_storage(storage)
  return storage ~= nil and (type(storage.capabilities) ~= "table" or storage.capabilities.persistent ~= false)
end

function profile_store.new(config)
  assert(type(config) == "table", "config must be a table")
  local isolation = profile_schema.build_isolation_metadata(config.isolation)
  local rawStorage = config.storage
  local hasStorageApi = type(rawStorage) == "table"
    and type(rawStorage.get) == "function"
    and type(rawStorage.update) == "function"
  local persistent = hasStorageApi and profile_store.is_persistent_storage(rawStorage)

  local localSnapshotRepo = type(config.localSnapshotRepo) == "table" and config.localSnapshotRepo or {}
  local storage = hasStorageApi and rawStorage or create_local_snapshot_storage(localSnapshotRepo, isolation)

  local store = {
    storage = storage,
    isolation = isolation,
    persistent = persistent,
    nowClock = type(config.nowClock) == "function" and config.nowClock or nil,
    leaseTtlSeconds = config.leaseTtlSeconds or profile_schema.DEFAULT_LEASE_TTL_SECONDS,
    leaseRenewIntervalSeconds = config.leaseRenewIntervalSeconds or profile_schema.DEFAULT_LEASE_RENEW_INTERVAL_SECONDS,
    leaseWaitRetrySeconds = config.leaseWaitRetrySeconds or profile_schema.DEFAULT_LEASE_WAIT_RETRY_SECONDS,
    maxConflictRetries = config.maxConflictRetries or profile_schema.DEFAULT_MAX_CONFLICT_RETRIES,
    shutdownWaitTimeoutSeconds = math.min(
      config.shutdownWaitTimeoutSeconds or profile_schema.DEFAULT_SHUTDOWN_WAIT_TIMEOUT_SECONDS,
      profile_schema.DEFAULT_SHUTDOWN_WAIT_TIMEOUT_SECONDS
    ),
    getWriteDeadline = config.getWriteDeadline,
    writeClock = config.writeClock,
    activeLeases = {},
    queuesByAccount = {},
    taskSeq = 0,
    pendingSaveTasks = {},
    completedSaveTasks = {},
    unresolvedSaves = {},
    reconcileHistory = {},
    pendingAcquireReadbacks = {},
    claiming = {},
    leaveWriters = {},
    localSnapshotRepo = localSnapshotRepo,
    governor = datastore_governor.new({
      nowClock = type(config.nowClock) == "function" and config.nowClock or nil,
      throttleWindowSeconds = config.throttleWindowSeconds,
      scenePlayerQuota = config.scenePlayerQuota,
      readQuotaPerWindow = config.readQuotaPerWindow,
      writeQuotaPerWindow = config.writeQuotaPerWindow,
      reservedQuotaPerLease = config.reservedQuotaPerLease,
    }),
  }
  store.governor:set_quota_lease_count_provider(function()
    local count = 0
    for _ in pairs(store.activeLeases) do count = count + 1 end
    return count
  end)
  store.governor:set_quota_reservation_provider(function(nowSeconds, windowEndSeconds, perLeaseCap, renewingKey)
    if perLeaseCap <= 0 then return 0 end
    local function due_count(lease, phaseDelay)
      local dueAt = math.max(renewal_due_at(store, lease, phaseDelay), nowSeconds)
      if dueAt >= windowEndSeconds then return 0 end
      return math.min(perLeaseCap, math.ceil((windowEndSeconds - dueAt) / store.leaseRenewIntervalSeconds))
    end
    local first = next(store.activeLeases)
    local stagger = first and next(store.activeLeases, first) ~= nil
    -- 同账号换入场只有一份租约，认领前后按更大的续租需求保留。
    local pending = {}
    for _, claim in pairs(store.claiming) do
      local key = claim.accountKey
      pending[key] = math.max(pending[key] or 0, due_count(claim, 0))
    end
    local reserved, own = 0, 0
    for accountKey, active in pairs(store.activeLeases) do
      if not store.pendingSaveTasks[store:leave_task_key(accountKey, active.entryId)] then
        local due = due_count(active, renewal_phase_delay(store, active, stagger))
        -- 已派发的更新已扣读写额度。本次续租最多动用自身一笔，核对读也要为其他船留足余额。
        if (active.renewWritesInFlight or 0) > 0 then
          due = math.max(0, due - 1)
        elseif accountKey == renewingKey then
          own = math.min(1, due)
        end
        reserved = reserved + math.max(due, pending[accountKey] or 0)
        pending[accountKey] = nil
      end
    end
    for _, due in pairs(pending) do reserved = reserved + due end
    return reserved, reserved - own
  end)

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
  local claimKey = table.concat({ storageKey, params.ownerId, params.entryId }, "\0")
  local pendingReadback = self.pendingAcquireReadbacks[claimKey]
  local previousActive = self.activeLeases[params.accountKey]
  local function lost_claim(claim, observed, attempts)
    if self.pendingAcquireReadbacks[claimKey] == claim then self.pendingAcquireReadbacks[claimKey] = nil end
    local active = self.activeLeases[params.accountKey]
    if observed and active and observed.revision >= active.profile.revision
      and not same_active_lease(observed.lease, active) then
      self.activeLeases[params.accountKey] = nil
    end
    return {
      ok = false, allowSpawn = false, state = "recovering", status = profile_schema.COMMIT_STATUS.CANCELLED,
      reason = profile_schema.CANCEL_REASON.LEASE_LOST, attempts = attempts or 0,
    }
  end

  local function activate_owned(latestRecord, latestKeyInfo, readbackAt, claim, recovered)
    local current = self.activeLeases[params.accountKey]
    if current ~= previousActive or not same_active_lease(latestRecord.lease, claim)
      or (current and current.profile.revision > latestRecord.revision) then
      return lost_claim(claim)
    end
    if latestRecord.lease.expiresAtSeconds <= readbackAt then
      self.pendingAcquireReadbacks[claimKey] = claim
      return {
        ok = false, allowSpawn = false, state = "recovering", status = profile_schema.COMMIT_STATUS.UNKNOWN,
        reason = profile_schema.CANCEL_REASON.LEASE_EXPIRED, retryable = true,
        readbackRequired = true, readbackDeferred = true, attempts = claim.attempts,
      }
    end
    if self.pendingAcquireReadbacks[claimKey] == claim then self.pendingAcquireReadbacks[claimKey] = nil end
    local recoveredProfile = profile_schema.clone_profile(latestRecord)
    self.activeLeases[params.accountKey] = {
      accountKey = params.accountKey,
      actorKind = actorKind,
      storageKey = storageKey,
      entryId = params.entryId,
      ownerId = params.ownerId,
      epoch = recoveredProfile.lease.epoch,
      expiresAtSeconds = recoveredProfile.lease.expiresAtSeconds,
      renewedAtSeconds = recoveredProfile.lease.renewedAtSeconds,
      isolation = isolation,
      profile = recoveredProfile,
      keyInfo = profile_schema.deep_copy(latestKeyInfo),
      recoverySource = recoverySource,
    }
    local unresolvedReadback = reconcile_unresolved_on_readback(self, storageKey, recoveredProfile, readbackAt)
    return {
      ok = true,
      state = "ready",
      allowSpawn = true,
      recoveredFromUnknown = recovered,
      createdNew = claim.createdNew and recoveredProfile.revision == 1,
      takeover = claim.takeover,
      ownerId = params.ownerId,
      epoch = recoveredProfile.lease.epoch,
      revision = recoveredProfile.revision,
      attempts = claim.attempts,
      keyInfo = latestKeyInfo,
      storageKey = storageKey,
      isolation = isolation,
      recoverySource = recoverySource,
      isLocalSnapshotFallback = not self.persistent,
      fallbackNotice = (not self.persistent) and LOCAL_SNAPSHOT_FALLBACK_NOTICE or nil,
      unresolvedReadback = unresolvedReadback,
      profile = profile_schema.clone_profile(recoveredProfile),
      sessionProfileData = profile_schema.to_session_profile_data(recoveredProfile),
    }
  end

  local reservation = {}
  local function read_claim(pending, at)
    if pending and at < pending.expiresAtSeconds then self.claiming[reservation] = pending end
    local ok, record, keyInfo, reason, metadata = read_without_cache(self, storageKey, {
      nowSeconds = at,
      readKind = pending and "unknown_readback" or "acquire_precheck",
      requiresWriteReserve = self.claiming[reservation] ~= nil,
    })
    self.claiming[reservation] = nil
    return ok, record, keyInfo, reason, metadata
  end
  local readOk, existingOrErr, precheckKeyInfo, readReason, precheckMetadata = read_claim(pendingReadback, nowSeconds)
  if not readOk and readReason == "read_failed" then
    return with_admission({
      ok = false,
      status = profile_schema.COMMIT_STATUS.UNKNOWN,
      state = "recovering",
      reason = "read_failed",
      error = tostring(existingOrErr),
      allowSpawn = false,
      transformRan = false,
      readbackRequired = pendingReadback ~= nil,
      readbackDeferred = pendingReadback ~= nil,
      retryable = true,
      recoverySource = recoverySource,
      isLocalSnapshotFallback = not self.persistent,
      isolation = isolation,
    }, precheckMetadata)
  end

  local allowCreateNew = (existingOrErr == nil)
  local priorLease = readOk and existingOrErr and existingOrErr.lease
  if pendingReadback then
    local readbackNow = resolve_now(self, nowSeconds)
    if readOk and claim_superseded(existingOrErr, pendingReadback) then
      return lost_claim(pendingReadback, existingOrErr)
    end
    if same_active_lease(priorLease, pendingReadback) and priorLease.expiresAtSeconds > readbackNow then
      return activate_owned(existingOrErr, precheckKeyInfo, readbackNow, pendingReadback, true)
    end
  end
  if priorLease then
    local precheckNow = resolve_now(self, nowSeconds)
    local lease = priorLease
    if lease.ownerId ~= nil and lease.ownerId ~= params.ownerId and precheckNow < lease.expiresAtSeconds then
      local remaining = lease.expiresAtSeconds - precheckNow
      return {
        ok = false,
        status = profile_schema.COMMIT_STATUS.CANCELLED,
        state = "waiting_lease",
        reason = profile_schema.CANCEL_REASON.LEASE_HELD_BY_OTHER,
        holderOwnerId = lease.ownerId,
        holderEpoch = lease.epoch,
        expiresAtSeconds = lease.expiresAtSeconds,
        retryAfterSeconds = math.min(remaining, ACTIVE_LEASE_POLL_MAX_SECONDS),
        attempts = 0,
        allowSpawn = false,
        transformRan = false,
        recoverySource = recoverySource,
        isLocalSnapshotFallback = not self.persistent,
        fallbackNotice = (not self.persistent) and LOCAL_SNAPSHOT_FALLBACK_NOTICE or nil,
        isolation = isolation,
      }
    end
  end
  local claim = pendingReadback or {
    accountKey = params.accountKey,
    ownerId = params.ownerId,
    entryId = params.entryId,
    epoch = priorLease and priorLease.epoch + (priorLease.ownerId == params.ownerId and 0 or 1) or 1,
    baseRevision = readOk and existingOrErr and existingOrErr.revision or 0,
    takeover = priorLease and priorLease.ownerId ~= nil and priorLease.ownerId ~= params.ownerId or false,
    createdNew = allowCreateNew,
  }
  -- 接管旧档可能需要补发一组候选。重试时沿用同一组随机数，按最新合法池映射。
  local rolls = { math.random(), math.random(), math.random() }
  local function choice_rng(first, last)
    return first + math.floor(rolls[first] * (last - first + 1))
  end
  claim.renewedAtSeconds = resolve_now(self, nowSeconds)
  claim.expiresAtSeconds = claim.renewedAtSeconds + self.leaseTtlSeconds
  self.claiming[reservation] = claim
  local outcome = execute_update_with_retry(self, storageKey, function(currentValue, attemptNow)
    return profile_store.compute_claim_transition(currentValue, {
      claim = claim,
      choiceRng = choice_rng,
      entryId = params.entryId,
      accountKey = params.accountKey,
      actorKind = actorKind,
      storageKey = storageKey,
      ownerId = params.ownerId,
      isolation = isolation,
      nowSeconds = attemptNow,
      leaseTtlSeconds = self.leaseTtlSeconds,
      allowCreateNew = allowCreateNew,
    })
  end, { nowSeconds = nowSeconds, retryKey = params.accountKey .. ":acquire", accountKey = params.accountKey })
  self.claiming[reservation] = nil

  if outcome.status == profile_schema.COMMIT_STATUS.UNKNOWN then
    local readbackNow = resolve_now(self, nowSeconds)
    if outcome.transformRan then
      claim.attempts = outcome.attempts or 0
      self.pendingAcquireReadbacks[claimKey] = claim
    end
    local readbackDeferred = outcome.readbackRequired == true
    local readMetadata = nil
    if outcome.readbackRequired and not outcome.conflictExhausted
      and not is_read_cooling_down(self, readbackNow) then
      local recOk, latestRecord, latestKeyInfo, _, backfillMetadata = read_claim(claim, readbackNow)
      local backfillNow = resolve_now(self, readbackNow)
      if recOk and type(latestRecord) == "table" and same_active_lease(latestRecord.lease, claim) then
        return activate_owned(latestRecord, latestKeyInfo, backfillNow, claim, true)
      end
      if recOk and claim_superseded(latestRecord, claim) then
        return lost_claim(claim, latestRecord, outcome.attempts)
      end
      readMetadata = backfillMetadata
      if recOk then readbackDeferred = false end
    end
    local admission = readMetadata
    local shared = outcome.sharedRetryAfterSeconds or (admission and admission.sharedRetryAfterSeconds) or nil
    local retryAfter = outcome.retryAfterSeconds or (admission and admission.retryAfterSeconds) or nil
    if shared and (not retryAfter or shared > retryAfter) then retryAfter = shared end
    return {
      ok = false,
      status = profile_schema.COMMIT_STATUS.UNKNOWN,
      state = "recovering",
      reason = outcome.reason or "claim_unknown",
      error = outcome.error,
      attempts = outcome.attempts,
      allowSpawn = false,
      transformRan = outcome.transformRan,
      notDispatched = outcome.notDispatched == true,
      admissionReason = outcome.admissionReason or (admission and admission.admissionReason),
      queued = outcome.queued == true or (admission and admission.queued == true),
      throttled = outcome.throttled == true or (admission and admission.throttled == true),
      readbackRequired = outcome.readbackRequired == true,
      readbackDeferred = outcome.readbackRequired == true and readbackDeferred,
      retryAfterSeconds = retryAfter,
      sharedRetryAfterSeconds = shared,
      retryAtSeconds = outcome.retryAtSeconds or (admission and admission.retryAtSeconds) or nil,
      retryable = outcome.retryable == true or outcome.transformRan == true,
      recoverySource = recoverySource,
      isLocalSnapshotFallback = not self.persistent,
      fallbackNotice = (not self.persistent) and LOCAL_SNAPSHOT_FALLBACK_NOTICE or nil,
      isolation = isolation,
    }
  end

  if outcome.status == profile_schema.COMMIT_STATUS.CANCELLED then
    local lastDecision = outcome.decision
    local reason = lastDecision and lastDecision.reason or profile_schema.CANCEL_REASON.LEASE_HELD_BY_OTHER
    if reason == profile_schema.CANCEL_REASON.LEASE_LOST then
      return lost_claim(claim, lastDecision.existingRecord, outcome.attempts)
    end
    return {
      ok = false,
      state = reason == profile_schema.CANCEL_REASON.LEASE_HELD_BY_OTHER and "waiting_lease" or "recovering",
      reason = reason,
      holderOwnerId = lastDecision and lastDecision.holderOwnerId or nil,
      holderEpoch = lastDecision and lastDecision.holderEpoch or nil,
      expiresAtSeconds = lastDecision and lastDecision.expiresAtSeconds or nil,
      retryAfterSeconds = lastDecision and lastDecision.expiresAtSeconds
        and math.min(
          math.max(0, lastDecision.expiresAtSeconds - resolve_now(self, nowSeconds)),
          ACTIVE_LEASE_POLL_MAX_SECONDS
        )
        or self.leaseWaitRetrySeconds,
      attempts = outcome.attempts,
      allowSpawn = false,
      transformRan = false,
      recoverySource = recoverySource,
      isLocalSnapshotFallback = not self.persistent,
      fallbackNotice = (not self.persistent) and LOCAL_SNAPSHOT_FALLBACK_NOTICE or nil,
      isolation = isolation,
    }
  end

  claim.attempts = outcome.attempts
  return activate_owned(outcome.record, outcome.keyInfo, resolve_now(self, nowSeconds), claim, false)
end

function StoreMethods:allows_session_actions(accountKey, entryId, nowSeconds)
  local lease = self.activeLeases[accountKey]
  return lease ~= nil and lease.entryId == entryId and nowSeconds < lease.expiresAtSeconds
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

function StoreMethods:get_confirmed_lease(accountKey, nowSeconds)
  local lease = self.activeLeases[accountKey]
  if lease and (lease.writesInFlight or 0) == 0 and not lease.profileUnconfirmed
    and not lease.releaseUnconfirmed and not lease.renewUnconfirmedUntilSeconds
    and not (type(lease.pendingReadbacks) == "table" and next(lease.pendingReadbacks) ~= nil)
    and not (type(lease.renewAttempts) == "table" and next(lease.renewAttempts) ~= nil)
    and nowSeconds < lease.expiresAtSeconds then
    return self:get_active_lease(accountKey)
  end
end

local function clear_profile_unconfirmed_if_settled(active)
  if type(active.pendingReadbacks) == "table" and next(active.pendingReadbacks) ~= nil then
    return false
  end
  active.profileUnconfirmed = nil
  return true
end

function profile_store.is_lease_lost_reason(reason)
  return reason == profile_schema.CANCEL_REASON.LEASE_LOST
    or reason == profile_schema.CANCEL_REASON.EPOCH_MISMATCH
    or reason == profile_schema.CANCEL_REASON.LEASE_EXPIRED
end

local function defer_renewal(active, nowSeconds, throttle)
  local previous = active.renewRetry
  local base = previous and math.min(MAX_RENEW_BASE_DELAY_SECONDS, previous.baseSeconds * 2)
    or constants.SYNC_RETRY_INTERVAL_SECONDS
  local stagger = 0
  if throttle then
    stagger = deterministic_phase("renew:" .. tostring(active.accountKey), RETRY_STAGGER_SLOTS)
  end
  local delaySeconds = base + stagger
  local retryAt
  if active.renewUnconfirmedUntilSeconds and nowSeconds >= active.expiresAtSeconds then
    retryAt = math.min(nowSeconds + delaySeconds, active.renewUnconfirmedUntilSeconds)
  else
    local lastChance = active.expiresAtSeconds - constants.SYNC_RETRY_INTERVAL_SECONDS
    local limit = nowSeconds < lastChance and lastChance or active.expiresAtSeconds
    retryAt = math.min(nowSeconds + delaySeconds, limit)
  end
  active.renewRetry = { atSeconds = retryAt, baseSeconds = base }
  return math.max(0, retryAt - nowSeconds)
end

local function renew_tokens(active)
  if type(active.renewAttempts) ~= "table" then active.renewAttempts = {} end
  return active.renewAttempts
end

local function refresh_renew_tracking(active)
  local tokens = renew_tokens(active)
  local unconfirmedUntil = nil
  local readbackDeferred = false
  for _, token in pairs(tokens) do
    if token.transformed and token.unconfirmedUntilSeconds then
      unconfirmedUntil = math.max(unconfirmedUntil or token.unconfirmedUntilSeconds, token.unconfirmedUntilSeconds)
    end
    if token.readbackDeferred then readbackDeferred = true end
  end
  active.renewUnconfirmedUntilSeconds = unconfirmedUntil
  active.renewReadbackRequired = readbackDeferred or nil
  return tokens
end

local function drop_renew_token(active, token)
  local tokens = renew_tokens(active)
  if tokens[token.id] ~= token then return false end
  tokens[token.id] = nil
  refresh_renew_tracking(active)
  return true
end

local function select_renew_token(active, requireDeferred)
  local selected = nil
  for _, token in pairs(renew_tokens(active)) do
    if token.status == "uncertain" and token.transformed and not token.reading
      and (not requireDeferred or token.readbackDeferred)
      and (selected == nil or token.id > selected.id) then
      selected = token
    end
  end
  return selected
end

-- 续租的在途派发独立于令牌登记计数：令牌可被新确认结算，但底层网络调用返回前仍须约束同租约派发。
local function renew_token_in_flight(active)
  local kind = nil
  if (active.renewReadsInFlight or 0) > 0 then kind = "read"
  elseif (active.renewWritesInFlight or 0) > 0 then kind = "update" end
  for _, token in pairs(renew_tokens(active)) do
    if token.reading then kind = kind or "read"
    elseif token.status == "writing" then kind = kind or "update" end
  end
  return kind
end

-- 只有已确认快照的租约有效期覆盖了某笔未决续租可能延长到的全部时刻，
-- 且该快照产生于这笔续租之后，才能结算它；覆盖方自身只能结算更早的令牌。
local function settle_covered_renew_tokens(active, confirmedProfile, coveringTokenId)
  if type(active.renewAttempts) ~= "table" or type(confirmedProfile) ~= "table" then return end
  local tokens = active.renewAttempts
  local lease = confirmedProfile.lease
  if not same_active_lease(lease, active) then return end
  local dropped = false
  for id, token in pairs(tokens) do
    local ordered = coveringTokenId == nil or token.id < coveringTokenId
    if ordered and (token.status == "uncertain" or token.status == "writing") and token.transformed
      and token.unconfirmedUntilSeconds ~= nil
      and confirmedProfile.revision > token.startRevision
      and lease.expiresAtSeconds >= token.unconfirmedUntilSeconds then
      tokens[id] = nil
      dropped = true
    end
  end
  if dropped then
    refresh_renew_tracking(active)
    if next(tokens) == nil then active.renewRetry = nil end
  end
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

  local retryKey = accountKey .. ":renew"
  local currentNow = resolve_now(self, nowSeconds)
  local retry = active.renewRetry
  local function expire()
    if self.activeLeases[accountKey] == active then self.activeLeases[accountKey] = nil end
    return { ok = false, status = profile_schema.COMMIT_STATUS.CANCELLED,
      reason = profile_schema.CANCEL_REASON.LEASE_EXPIRED, transformRan = false }
  end
  local function renew_recovered_success(attempts)
    return {
      ok = true,
      status = profile_schema.COMMIT_STATUS.COMMITTED,
      recoveredFromUnknown = true,
      accountKey = accountKey,
      entryId = entryId,
      epoch = active.epoch,
      expiresAtSeconds = active.expiresAtSeconds,
      revision = active.profile.revision,
      attempts = attempts,
    }
  end
  local function apply_renew_readback(token, latestRecord, attempts, latestKeyInfo)
    if self.activeLeases[accountKey] ~= active then
      return {
        ok = false,
        status = profile_schema.COMMIT_STATUS.CANCELLED,
        reason = profile_schema.CANCEL_REASON.LEASE_LOST,
        recoveredFromUnknown = true,
        attempts = attempts,
      }
    end
    local tokens = renew_tokens(active)
    if not token or tokens[token.id] ~= token then return nil end
    -- 回读可能迟到；较旧的快照不能把本地档案或租约退回到它之前的修订。
    local observedIsBaseline = type(active.profile) ~= "table"
      or latestRecord.revision >= active.profile.revision
    local baseline = observedIsBaseline and latestRecord or active.profile
    local lease = baseline.lease
    local readbackNow = resolve_now(self, currentNow)
    local confirmed = token.transformed and token.unconfirmedUntilSeconds ~= nil
      and baseline.revision > token.startRevision
      and lease.expiresAtSeconds >= token.unconfirmedUntilSeconds
    if not observedIsBaseline and not confirmed then
      -- 前任快照不足以判断本次续租是否落盘，按未确认租约的硬边界继续等待权威无缓存回读。
      token.readbackDeferred = true
      refresh_renew_tracking(active)
      local delay = defer_renewal(active, readbackNow, false)
      return {
        ok = false,
        status = profile_schema.COMMIT_STATUS.UNKNOWN,
        reason = profile_schema.CANCEL_REASON.LEASE_RENEW_FAILED,
        retryAfterSeconds = delay,
        retryAtSeconds = readbackNow + delay,
        transformRan = false,
        readbackRequired = true,
        readbackDeferred = true,
        leaseUnconfirmed = true,
      }
    end
    if not same_active_lease(lease, active) then
      if self.activeLeases[accountKey] == active then self.activeLeases[accountKey] = nil end
      return {
        ok = false,
        status = profile_schema.COMMIT_STATUS.CANCELLED,
        reason = profile_schema.CANCEL_REASON.LEASE_LOST,
        recoveredFromUnknown = true,
      }
    end
    if lease.expiresAtSeconds <= readbackNow then
      local hasOtherAttempts = false
      for _, other in pairs(tokens) do
        if other ~= token then hasOtherAttempts = true end
      end
      if hasOtherAttempts then
        -- 另一笔尚未确认的续租可能已延长远端租约，旧快照不足以判定整份租约到期。
        drop_renew_token(active, token)
        return {
          ok = false,
          status = profile_schema.COMMIT_STATUS.UNKNOWN,
          reason = profile_schema.CANCEL_REASON.LEASE_RENEW_FAILED,
          retryAfterSeconds = datastore_governor.QUEUE_RETRY_AFTER_SECONDS,
          sharedRetryAfterSeconds = datastore_governor.QUEUE_RETRY_AFTER_SECONDS,
          transformRan = false,
          notDispatched = true,
          queued = true,
          readbackRequired = true,
          leaseUnconfirmed = true,
        }
      end
      if self.activeLeases[accountKey] == active then self.activeLeases[accountKey] = nil end
      return {
        ok = false,
        status = profile_schema.COMMIT_STATUS.CANCELLED,
        reason = profile_schema.CANCEL_REASON.LEASE_EXPIRED,
        recoveredFromUnknown = true,
      }
    end
    if observedIsBaseline then
      active.profile = profile_schema.clone_profile(latestRecord)
      active.expiresAtSeconds = lease.expiresAtSeconds
      active.renewedAtSeconds = lease.renewedAtSeconds
      -- 回读没有带回 KeyInfo 时清掉旧版本元数据，避免回执混用两个存储版本。
      active.keyInfo = profile_schema.deep_copy(latestKeyInfo)
    end
    drop_renew_token(active, token)
    settle_covered_renew_tokens(active, active.profile, token.id)
    local hasOtherAttempts = next(renew_tokens(active)) ~= nil
    if not hasOtherAttempts then active.renewRetry = nil end
    if not confirmed then
      return nil
    end
    clear_profile_unconfirmed_if_settled(active)
    if not hasOtherAttempts
      and readbackNow + constants.SYNC_RETRY_INTERVAL_SECONDS >= active.expiresAtSeconds then
      -- 回读确认的远端租约已无下一次 tick 余量，立即落一次真实续期，避免卡在到期边界。
      return "renew_now"
    end
    if not hasOtherAttempts then active.renewalPhaseApplied = true end
    return {
      ok = true,
      status = profile_schema.COMMIT_STATUS.COMMITTED,
      recoveredFromUnknown = true,
      accountKey = accountKey,
      entryId = entryId,
      epoch = active.epoch,
      expiresAtSeconds = active.expiresAtSeconds,
      revision = active.profile.revision,
      attempts = attempts,
    }
  end
  local function renew_readback_owner_lost(latestRecord, attempts)
    if type(latestRecord) ~= "table" or type(latestRecord.lease) ~= "table" then return nil end
    -- 低于当前确认修订的快照可能来自更早的持有者；它不能推翻当前会话，仍按旧基线处理。
    if type(active.profile) == "table" and latestRecord.revision < active.profile.revision then return nil end
    local lease = latestRecord.lease
    if same_active_lease(lease, active) then return nil end
    if self.activeLeases[accountKey] == active then self.activeLeases[accountKey] = nil end
    return {
      ok = false,
      status = profile_schema.COMMIT_STATUS.CANCELLED,
      reason = profile_schema.CANCEL_REASON.LEASE_LOST,
      recoveredFromUnknown = true,
      attempts = attempts,
    }
  end
  -- 未确认续租的最晚可能到期是硬边界：即使仍在共享冷却中也必须先失权。
  if active.renewUnconfirmedUntilSeconds and currentNow >= active.renewUnconfirmedUntilSeconds then
    return expire()
  end
  -- 普通冷却跨越本地到期时交点尚未派发，不销毁本地记录也不延长租约。
  local governedNow = write_clock_now(self, currentNow)
  local sharedRetryAfter = governor_retry_after(self, governedNow)
  if sharedRetryAfter > 0 then
    local denied = self.governor:record_cooldown_denial(
      governedNow,
      active.renewReadbackRequired and "read" or "update",
      datastore_governor.PRIORITY.RENEWAL,
      sharedRetryAfter
    )
    return {
      ok = false,
      status = profile_schema.COMMIT_STATUS.UNKNOWN,
      reason = profile_schema.CANCEL_REASON.LEASE_RENEW_FAILED,
      retryAfterSeconds = sharedRetryAfter,
      sharedRetryAfterSeconds = sharedRetryAfter,
      retryAtSeconds = denied.retryAtSeconds,
      throttled = true,
      notDispatched = true,
      admissionReason = "cooldown",
      queued = false,
      transformRan = false,
      readbackRequired = active.renewReadbackRequired == true,
      readbackDeferred = active.renewReadbackRequired == true
        or (active.renewUnconfirmedUntilSeconds ~= nil and currentNow >= active.expiresAtSeconds),
      leaseUnconfirmed = active.renewUnconfirmedUntilSeconds ~= nil,
    }
  end
  if currentNow >= (active.renewUnconfirmedUntilSeconds or active.expiresAtSeconds) then
    return expire()
  end
  -- 已有续租写入或回读在途时，同一租约不得再派发新的续租写读，等本次结果落地后再继续。
  local inFlightKind = renew_token_in_flight(active)
  if inFlightKind then
    local denied = self.governor:record_inflight_denial(
      governedNow,
      inFlightKind,
      datastore_governor.PRIORITY.RENEWAL,
      datastore_governor.QUEUE_RETRY_AFTER_SECONDS
    )
    return {
      ok = false,
      status = profile_schema.COMMIT_STATUS.UNKNOWN,
      reason = profile_schema.CANCEL_REASON.LEASE_RENEW_FAILED,
      retryAfterSeconds = datastore_governor.QUEUE_RETRY_AFTER_SECONDS,
      sharedRetryAfterSeconds = datastore_governor.QUEUE_RETRY_AFTER_SECONDS,
      retryAtSeconds = denied and denied.retryAtSeconds
        or (currentNow + datastore_governor.QUEUE_RETRY_AFTER_SECONDS),
      transformRan = false,
      notDispatched = true,
      queued = true,
      admissionReason = "renew_in_flight",
      readbackRequired = active.renewReadbackRequired == true,
      readbackDeferred = active.renewReadbackRequired == true,
      leaseUnconfirmed = active.renewUnconfirmedUntilSeconds ~= nil,
    }
  end
  if active.renewReadbackRequired then
    local token = select_renew_token(active, true)
    if token then
      token.readbackDeferred = false
      token.reading = true
      active.renewReadsInFlight = (active.renewReadsInFlight or 0) + 1
      refresh_renew_tracking(active)
      local recOk, latestRecord, latestKeyInfo, _, readMetadata = read_without_cache(self, active.storageKey, {
        nowSeconds = currentNow,
        readKind = "unknown_readback",
        renewalAccountKey = accountKey,
        priority = datastore_governor.PRIORITY.RENEWAL,
      })
      active.renewReadsInFlight = (active.renewReadsInFlight or 1) - 1
      token.reading = false
      refresh_renew_tracking(active)
      currentNow = resolve_now(self, currentNow)
      if self.activeLeases[accountKey] ~= active then
        return {
          ok = false,
          status = profile_schema.COMMIT_STATUS.CANCELLED,
          reason = profile_schema.CANCEL_REASON.LEASE_LOST,
          recoveredFromUnknown = true,
          attempts = 1,
        }
      end
      if recOk then
        local observedLost = renew_readback_owner_lost(latestRecord, 1)
        if observedLost then return observedLost end
      end
      if currentNow >= (active.renewUnconfirmedUntilSeconds or active.expiresAtSeconds) then return expire() end
      if renew_tokens(active)[token.id] ~= token then
        -- 回读挂起期间另一笔已确认的续租覆盖并结算了本令牌，直接按当前确认档案回报。
        return renew_recovered_success(1)
      end
      if recOk and type(latestRecord) == "table" and type(latestRecord.lease) == "table" then
        local recovered = apply_renew_readback(token, latestRecord, 1, latestKeyInfo)
        if recovered == "renew_now" then
          return self:renew_lease(accountKey, entryId, currentNow)
        elseif recovered then
          return recovered
        end
        retry = active.renewRetry
      else
        if recOk then
          drop_renew_token(active, token)
        else
          token.readbackDeferred = true
          refresh_renew_tracking(active)
        end
        local metadata = readMetadata or {}
        local previousBase = active.renewRetry and active.renewRetry.baseSeconds
          or constants.SYNC_RETRY_INTERVAL_SECONDS
        local delay = defer_renewal(active, currentNow, metadata.throttled == true)
        local sharedWait = metadata.sharedRetryAfterSeconds or metadata.retryAfterSeconds
        if sharedWait and sharedWait > delay then
          delay = sharedWait
          active.renewRetry = { atSeconds = currentNow + delay, baseSeconds = previousBase }
        end
        return {
          ok = false,
          status = profile_schema.COMMIT_STATUS.UNKNOWN,
          reason = profile_schema.CANCEL_REASON.LEASE_RENEW_FAILED,
          error = metadata.error,
          retryAfterSeconds = delay,
          sharedRetryAfterSeconds = metadata.sharedRetryAfterSeconds,
          retryAtSeconds = metadata.retryAtSeconds or (currentNow + delay),
          throttled = metadata.throttled == true,
          notDispatched = metadata.notDispatched == true,
          queued = metadata.queued == true,
          admissionReason = metadata.admissionReason,
          transformRan = false,
          readbackRequired = active.renewReadbackRequired == true,
          readbackDeferred = active.renewReadbackRequired == true,
          leaseUnconfirmed = active.renewUnconfirmedUntilSeconds ~= nil,
        }
      end
    else
      active.renewReadbackRequired = nil
    end
  end
  if currentNow >= active.expiresAtSeconds then
    if not is_read_cooling_down(self, currentNow) then
      local token = select_renew_token(active, false)
      local readMetadata
      if token then
        token.reading = true
        active.renewReadsInFlight = (active.renewReadsInFlight or 0) + 1
        local recOk, latestRecord, latestKeyInfo, _, metadata = read_without_cache(self, active.storageKey, {
          nowSeconds = currentNow,
          readKind = "unknown_readback",
          renewalAccountKey = accountKey,
          priority = datastore_governor.PRIORITY.RENEWAL,
        })
        active.renewReadsInFlight = (active.renewReadsInFlight or 1) - 1
        readMetadata = metadata
        token.reading = false
        currentNow = resolve_now(self, currentNow)
        if self.activeLeases[accountKey] ~= active then
          return {
            ok = false,
            status = profile_schema.COMMIT_STATUS.CANCELLED,
            reason = profile_schema.CANCEL_REASON.LEASE_LOST,
            recoveredFromUnknown = true,
            attempts = 1,
          }
        end
        if recOk then
          local observedLost = renew_readback_owner_lost(latestRecord, 1)
          if observedLost then return observedLost end
        end
        if currentNow >= (active.renewUnconfirmedUntilSeconds or active.expiresAtSeconds) then return expire() end
        if renew_tokens(active)[token.id] ~= token then
          return renew_recovered_success(1)
        end
        if recOk and type(latestRecord) == "table" and type(latestRecord.lease) == "table" then
          local recovered = apply_renew_readback(token, latestRecord, 1, latestKeyInfo)
          if recovered == "renew_now" then
            return self:renew_lease(accountKey, entryId, currentNow)
          end
          if recovered then return recovered end
        end
        if recOk then
          drop_renew_token(active, token)
        else
          token.readbackDeferred = true
          refresh_renew_tracking(active)
        end
      else
        readMetadata = { throttled = false, notDispatched = true, admissionReason = "renew_token_missing" }
      end
      local delay = defer_renewal(active, currentNow, readMetadata and readMetadata.throttled)
      return {
        ok = false,
        status = profile_schema.COMMIT_STATUS.UNKNOWN,
        reason = profile_schema.CANCEL_REASON.LEASE_RENEW_FAILED,
        retryAfterSeconds = delay,
        sharedRetryAfterSeconds = readMetadata and readMetadata.sharedRetryAfterSeconds or nil,
        retryAtSeconds = readMetadata and readMetadata.retryAtSeconds or (currentNow + delay),
        throttled = readMetadata and readMetadata.throttled == true or false,
        notDispatched = readMetadata and readMetadata.notDispatched == true or false,
        queued = readMetadata and readMetadata.queued == true or false,
        admissionReason = readMetadata and readMetadata.admissionReason or nil,
        transformRan = false,
        readbackRequired = active.renewReadbackRequired == true,
        readbackDeferred = active.renewReadbackRequired == true,
        leaseUnconfirmed = active.renewUnconfirmedUntilSeconds ~= nil,
      }
    end
    local delay = defer_renewal(active, currentNow, true)
    local retryNow = write_clock_now(self, currentNow)
    return {
      ok = false,
      status = profile_schema.COMMIT_STATUS.UNKNOWN,
      reason = profile_schema.CANCEL_REASON.LEASE_RENEW_FAILED,
      retryAfterSeconds = delay,
      sharedRetryAfterSeconds = cooldown_retry_after(self, currentNow),
      retryAtSeconds = retryNow + delay,
      throttled = true,
      notDispatched = true,
      queued = false,
      readbackDeferred = true,
      readbackRequired = true,
      leaseUnconfirmed = active.renewUnconfirmedUntilSeconds ~= nil,
    }
  end
  if retry and governedNow < retry.atSeconds then
    return { ok = false, status = profile_schema.COMMIT_STATUS.UNKNOWN,
      reason = profile_schema.CANCEL_REASON.LEASE_RENEW_FAILED,
      retryAfterSeconds = retry.atSeconds - governedNow,
      leaseUnconfirmed = active.renewUnconfirmedUntilSeconds ~= nil }
  end

  local tokens = renew_tokens(active)
  active.renewAttemptSeq = (active.renewAttemptSeq or 0) + 1
  local attemptToken = {
    id = active.renewAttemptSeq,
    startRevision = active.profile.revision,
    status = "writing",
    transformed = false,
    readbackDeferred = false,
  }
  tokens[attemptToken.id] = attemptToken
  active.renewWritesInFlight = (active.renewWritesInFlight or 0) + 1
  local outcome = execute_update_with_retry(self, active.storageKey, function(currentValue, attemptNow)
    -- 覆盖确认只能结算它已覆盖的那次派发；显式重试若仍实际提交，须重新登记令牌并保留待核对状态。
    if tokens[attemptToken.id] ~= attemptToken then tokens[attemptToken.id] = attemptToken end
    attemptToken.unconfirmedUntilSeconds = attemptNow + self.leaseTtlSeconds
    attemptToken.transformed = true
    refresh_renew_tracking(active)
    return profile_store.compute_renew_transition(currentValue, {
      ownerId = active.ownerId,
      entryId = active.entryId,
      expectedEpoch = active.epoch,
      nowSeconds = attemptNow,
      leaseTtlSeconds = self.leaseTtlSeconds,
    })
  end, {
    nowSeconds = nowSeconds,
    retryKey = retryKey,
    accountKey = accountKey,
    priority = datastore_governor.PRIORITY.RENEWAL,
  })
  active.renewWritesInFlight = (active.renewWritesInFlight or 1) - 1
  if self.activeLeases[accountKey] ~= active then
    return {
      ok = false,
      status = profile_schema.COMMIT_STATUS.CANCELLED,
      reason = profile_schema.CANCEL_REASON.LEASE_LOST,
      attempts = outcome.attempts,
    }
  end
  if outcome.status == profile_schema.COMMIT_STATUS.UNKNOWN
    and tokens[attemptToken.id] ~= attemptToken then
    -- 写入在途期间另一笔确认已覆盖并结算本令牌，不再重复核对，按当前确认状态回报。
    local finishedNow = resolve_now(self, nowSeconds)
    if finishedNow >= (active.renewUnconfirmedUntilSeconds or active.expiresAtSeconds) then return expire() end
    return renew_recovered_success(outcome.attempts)
  end

  if outcome.status == profile_schema.COMMIT_STATUS.UNKNOWN then
    local readbackNow = resolve_now(self, nowSeconds)
    attemptToken.status = "uncertain"
    if outcome.transformRan and outcome.attemptAtSeconds then
      attemptToken.unconfirmedUntilSeconds = outcome.attemptAtSeconds + self.leaseTtlSeconds
    end
    if not attemptToken.transformed then
      drop_renew_token(active, attemptToken)
    else
      refresh_renew_tracking(active)
    end
    if outcome.notDispatched then
      return {
        ok = false,
        status = profile_schema.COMMIT_STATUS.UNKNOWN,
        reason = profile_schema.CANCEL_REASON.LEASE_RENEW_FAILED,
        retryAfterSeconds = math.max(
          outcome.retryAfterSeconds or 0,
          cooldown_retry_after(self, readbackNow)
        ),
        error = outcome.error,
        attempts = 0,
        transformRan = false,
        throttled = outcome.throttled == true,
        notDispatched = true,
        queued = outcome.queued == true,
        admissionReason = outcome.admissionReason,
        sharedRetryAfterSeconds = outcome.sharedRetryAfterSeconds,
        retryAtSeconds = outcome.retryAtSeconds,
        readbackRequired = active.renewReadbackRequired == true,
        readbackDeferred = active.renewReadbackRequired == true,
        leaseUnconfirmed = active.renewUnconfirmedUntilSeconds ~= nil,
      }
    end
    if readbackNow >= (active.renewUnconfirmedUntilSeconds or active.expiresAtSeconds) then return expire() end
    if outcome.readbackRequired and not outcome.conflictExhausted
      then
      if is_read_cooling_down(self, readbackNow) then
        attemptToken.readbackDeferred = true
        refresh_renew_tracking(active)
      else
        attemptToken.reading = true
        active.renewReadsInFlight = (active.renewReadsInFlight or 0) + 1
        local recOk, latestRecord, latestKeyInfo, _, readMetadata = read_without_cache(self, active.storageKey, {
          nowSeconds = readbackNow,
          readKind = "unknown_readback",
          renewalAccountKey = accountKey,
          priority = datastore_governor.PRIORITY.RENEWAL,
        })
        active.renewReadsInFlight = (active.renewReadsInFlight or 1) - 1
        attemptToken.reading = false
        if self.activeLeases[accountKey] ~= active then
          return {
            ok = false,
            status = profile_schema.COMMIT_STATUS.CANCELLED,
            reason = profile_schema.CANCEL_REASON.LEASE_LOST,
            recoveredFromUnknown = true,
            attempts = outcome.attempts,
          }
        end
        if recOk then
          local observedLost = renew_readback_owner_lost(latestRecord, outcome.attempts)
          if observedLost then return observedLost end
        end
        local settledNow = resolve_now(self, readbackNow)
        if settledNow >= (active.renewUnconfirmedUntilSeconds or active.expiresAtSeconds) then return expire() end
        if tokens[attemptToken.id] ~= attemptToken then
          -- 回读挂起期间另一笔已确认的续租覆盖并结算了本令牌。
          return renew_recovered_success(outcome.attempts)
        end
        if recOk and type(latestRecord) == "table" and type(latestRecord.lease) == "table" then
          local recovered = apply_renew_readback(attemptToken, latestRecord, outcome.attempts, latestKeyInfo)
          if recovered == "renew_now" then
            return self:renew_lease(accountKey, entryId, resolve_now(self, readbackNow))
          elseif recovered then
            return recovered
          end
          if tokens[attemptToken.id] ~= attemptToken then
            outcome.readbackRequired = false
            outcome.readbackDeferred = false
          end
        elseif not recOk and readMetadata and readMetadata.notDispatched then
          attemptToken.readbackDeferred = true
          refresh_renew_tracking(active)
          if readMetadata.admissionReason == "read_quota" then
            local at = math.min(readMetadata.retryAtSeconds, active.renewUnconfirmedUntilSeconds)
            active.renewRetry = { atSeconds = at, baseSeconds = constants.SYNC_RETRY_INTERVAL_SECONDS }
            return {
              ok = false, status = profile_schema.COMMIT_STATUS.UNKNOWN,
              reason = profile_schema.CANCEL_REASON.LEASE_RENEW_FAILED,
              retryAfterSeconds = math.max(0, at - settledNow), retryAtSeconds = at,
              sharedRetryAfterSeconds = readMetadata.sharedRetryAfterSeconds,
              admissionReason = readMetadata.admissionReason, queued = true,
              transformRan = true, attempts = outcome.attempts, leaseUnconfirmed = true,
              readbackRequired = true, readbackDeferred = true,
            }
          end
        elseif not recOk and readMetadata and readMetadata.throttled then
          attemptToken.readbackDeferred = true
          refresh_renew_tracking(active)
          outcome.readThrottled = true
          outcome.retryAfterSeconds = readMetadata.retryAfterSeconds
          outcome.sharedRetryAfterSeconds = readMetadata.sharedRetryAfterSeconds
          outcome.retryAtSeconds = readMetadata.retryAtSeconds
        else
          if recOk and latestRecord == nil then
            drop_renew_token(active, attemptToken)
            outcome.readbackRequired = false
            outcome.readbackDeferred = false
          else
            attemptToken.readbackDeferred = true
            refresh_renew_tracking(active)
          end
        end
      end
    elseif attemptToken.transformed and tokens[attemptToken.id] == attemptToken then
      attemptToken.readbackDeferred = true
      refresh_renew_tracking(active)
    end
    local deferredNow = resolve_now(self, nowSeconds)
    if deferredNow >= (active.renewUnconfirmedUntilSeconds or active.expiresAtSeconds) then return expire() end
    if outcome.throttled or outcome.readThrottled then
      local throttledNow = write_clock_now(self, deferredNow)
      local retryAfterSeconds = cooldown_retry_after(self, deferredNow)
      if (outcome.retryAfterSeconds or 0) > retryAfterSeconds then
        retryAfterSeconds = outcome.retryAfterSeconds
      end
      local previousBase = active.renewRetry and active.renewRetry.baseSeconds
        or constants.SYNC_RETRY_INTERVAL_SECONDS
      active.renewRetry = {
        atSeconds = throttledNow + retryAfterSeconds,
        baseSeconds = previousBase,
      }
      return {
        ok = false,
        status = profile_schema.COMMIT_STATUS.UNKNOWN,
        retryAfterSeconds = retryAfterSeconds,
        sharedRetryAfterSeconds = math.max(
          outcome.sharedRetryAfterSeconds or 0,
          cooldown_retry_after(self, deferredNow)
        ),
        retryAtSeconds = throttledNow + retryAfterSeconds,
        reason = outcome.reason or profile_schema.CANCEL_REASON.LEASE_RENEW_FAILED,
        error = outcome.error,
        attempts = outcome.attempts,
        transformRan = outcome.transformRan,
        throttled = true,
        notDispatched = false,
        queued = false,
        readbackRequired = active.renewReadbackRequired == true or outcome.readbackRequired == true,
        readbackDeferred = active.renewReadbackRequired == true
          or ((outcome.readbackRequired == true or outcome.readThrottled == true)
            and is_read_cooling_down(self, deferredNow)),
        leaseUnconfirmed = active.renewUnconfirmedUntilSeconds ~= nil,
      }
    end
    local delay = defer_renewal(
      active,
      deferredNow,
      false
    )
    return {
      ok = false,
      status = profile_schema.COMMIT_STATUS.UNKNOWN,
      retryAfterSeconds = delay,
      reason = outcome.reason,
      error = outcome.error,
      attempts = outcome.attempts,
      transformRan = outcome.transformRan,
      throttled = false,
      readbackRequired = active.renewReadbackRequired == true or outcome.readbackRequired == true,
      readbackDeferred = active.renewReadbackRequired == true
        or (outcome.readbackRequired == true and is_read_cooling_down(self, deferredNow)),
      leaseUnconfirmed = active.renewUnconfirmedUntilSeconds ~= nil,
    }
  end

  if outcome.status == profile_schema.COMMIT_STATUS.CANCELLED then
    local reason = outcome.decision and outcome.decision.reason or profile_schema.CANCEL_REASON.LEASE_LOST
    drop_renew_token(active, attemptToken)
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

  drop_renew_token(active, attemptToken)
  if outcome.record.revision >= active.profile.revision then
    active.profile = outcome.record
    active.expiresAtSeconds = active.profile.lease.expiresAtSeconds
    active.renewedAtSeconds = active.profile.lease.renewedAtSeconds
    active.keyInfo = profile_schema.deep_copy(outcome.keyInfo)
  end
  -- 本笔成功回包只能结算开始得更早、且可能到期时刻已被确认租约完全覆盖的令牌。
  settle_covered_renew_tokens(active, active.profile, attemptToken.id)
  if next(renew_tokens(active)) == nil then active.renewRetry = nil end
  clear_profile_unconfirmed_if_settled(active)
  active.renewalPhaseApplied = true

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

function StoreMethods:tick_renewals(nowSeconds, schedule)
  local keys = {}
  for accountKey in pairs(self.activeLeases) do
    keys[#keys + 1] = accountKey
  end
  table.sort(keys)

  local dueEntries = {}
  local useInitialStagger = schedule ~= nil and #keys > 1
  for _, accountKey in ipairs(keys) do
    local active = self.activeLeases[accountKey]
    if active and not active.renewQueued then
      local phaseDelay = renewal_phase_delay(self, active, useInitialStagger)
      local dueAt = renewal_due_at(self, active, phaseDelay)
      if nowSeconds + STAGGER_TIME_EPSILON_SECONDS >= dueAt then
        dueEntries[#dueEntries + 1] = { accountKey = accountKey, active = active, phaseDelay = phaseDelay }
      end
    end
  end

  local results = {}
  for _, entry in ipairs(dueEntries) do
    local accountKey, active = entry.accountKey, entry.active
    if schedule then
      active.renewQueued = true
      schedule(accountKey, active.entryId, function(now)
        local result
        if now and self.activeLeases[accountKey] == active and now + STAGGER_TIME_EPSILON_SECONDS >= renewal_due_at(self, active, entry.phaseDelay) then
          result = self:renew_lease(accountKey, active.entryId, now)
        end
        active.renewQueued = nil
        return result
      end)
    else
      results[#results + 1] = self:renew_lease(accountKey, active.entryId, nowSeconds)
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
  local writer = self.leaveWriters[coroutine.running()]
  local finalWrite = writer and writer.accountKey == params.accountKey
  if not active or active.entryId ~= params.entryId or (finalWrite and not same_active_lease(active, writer)) then
    return {
      ok = false,
      status = profile_schema.COMMIT_STATUS.CANCELLED,
      reason = profile_schema.CANCEL_REASON.LEASE_LOST,
    }
  end
  -- 为他人离场补登记的在线击沉方也有释放优先级，只有本入场已登记离场才能跨到期点终写。
  local priority = finalWrite and datastore_governor.PRIORITY.RELEASE or datastore_governor.PRIORITY.BUSINESS
  local leaving = finalWrite and self.pendingSaveTasks[self:leave_task_key(params.accountKey, params.entryId)] ~= nil
  if active.renewRetry and not leaving then
    local retryNow = resolve_now(self, nowSeconds)
    local governedRetryNow = write_clock_now(self, retryNow)
    local retryAfterSeconds = math.max(
      0,
      active.renewRetry.atSeconds - governedRetryNow,
      self.governor:retry_after(governedRetryNow)
    )
    return {
      ok = false,
      status = profile_schema.COMMIT_STATUS.CANCELLED,
      reason = profile_schema.CANCEL_REASON.LEASE_RENEW_FAILED,
      retryAfterSeconds = retryAfterSeconds,
      attempts = 0,
      opId = params.opId,
      transformRan = false,
      notDispatched = true,
      throttled = self.governor:is_cooling_down(governedRetryNow),
      queued = retryAfterSeconds > 0,
    }
  end

  local retryKey = params.accountKey .. ":mutation:" .. tostring(params.opId or params.opType or "anonymous")
  local function run_mutation_once()
    return execute_update_with_retry(self, active.storageKey, function(currentValue, attemptNow)
      return profile_store.compute_mutation_transition(currentValue, {
        ownerId = active.ownerId,
        entryId = active.entryId,
        expectedEpoch = active.epoch,
        nowSeconds = attemptNow,
        leaseTtlSeconds = self.leaseTtlSeconds,
        opId = params.opId,
        opType = params.opType,
        mutator = params.mutator,
        renewLease = params.renewLease,
        leaving = leaving,
      })
    end, {
      nowSeconds = nowSeconds,
      retryKey = retryKey,
      accountKey = params.accountKey,
      priority = priority,
    })
  end

  local function finalize_unknown(outcome)
    local deferredNow = resolve_now(self, nowSeconds)
    local readMetadata = outcome.readMetadata
    local shared = outcome.sharedRetryAfterSeconds
    if shared == nil and readMetadata then shared = readMetadata.sharedRetryAfterSeconds end
    local retryAfter = outcome.retryAfterSeconds
    if shared and (not retryAfter or shared > retryAfter) then retryAfter = shared end
    local resultOp = params.opId
    local pendingMap = active.pendingReadbacks
    local ownsPending = type(pendingMap) == "table" and pendingMap[resultOp] ~= nil
    local readbackRequired = outcome.readbackRequired == true or outcome.transformRan == true
      or ownsPending
    local readbackDeferred = outcome.readbackDeferred == true
      or (ownsPending and readbackRequired)
    if readbackRequired and not readbackDeferred and is_read_cooling_down(self, deferredNow) then
      readbackDeferred = true
    end
    if readbackDeferred and shared == nil and is_read_cooling_down(self, deferredNow) then
      shared = cooldown_retry_after(self, deferredNow)
    end
    if shared and (not retryAfter or shared > retryAfter) then retryAfter = shared end
    local retryAt = outcome.retryAtSeconds or (readMetadata and readMetadata.retryAtSeconds)
    if retryAfter and retryAfter > 0 and not retryAt then
      retryAt = write_clock_now(self, deferredNow) + retryAfter
    end
    return {
      ok = false,
      status = profile_schema.COMMIT_STATUS.UNKNOWN,
      reason = outcome.reason,
      error = outcome.error,
      attempts = outcome.attempts,
      opId = resultOp,
      blockingOpId = outcome.blockingOpId,
      transformRan = outcome.transformRan,
      notDispatched = outcome.notDispatched == true,
      queued = outcome.queued == true or (readMetadata and readMetadata.queued == true) or false,
      admissionReason = outcome.admissionReason
        or (readMetadata and readMetadata.admissionReason) or nil,
      retryable = outcome.retryable == true or is_non_empty_string(resultOp)
        or ownsPending,
      throttled = outcome.throttled == true or outcome.readThrottled == true
        or (readMetadata and readMetadata.throttled == true) or false,
      readThrottled = outcome.readThrottled == true,
      writeThrottled = outcome.writeThrottled == true,
      errorKind = outcome.errorKind,
      errorCode = outcome.errorCode,
      coalesced = outcome.coalesced == true,
      cooldownUntilSeconds = outcome.cooldownUntilSeconds,
      generation = outcome.generation,
      readbackRequired = readbackRequired,
      readbackDeferred = readbackDeferred,
      retryAfterSeconds = retryAfter,
      sharedRetryAfterSeconds = shared,
      retryAtSeconds = retryAt,
    }
  end

  local function pending_entries()
    if type(active.pendingReadbacks) ~= "table" then active.pendingReadbacks = {} end
    return active.pendingReadbacks
  end

  local function drop_pending(pending)
    local entries = pending_entries()
    if entries[pending.opId] ~= pending then return false end
    entries[pending.opId] = nil
    active.pendingReadbackVersion = (active.pendingReadbackVersion or 0) + 1
    if active.pendingReadback == pending then
      local newest = nil
      for _, entry in pairs(entries) do
        if newest == nil or entry.sequence > newest.sequence then newest = entry end
      end
      active.pendingReadback = newest
    end
    return true
  end

  local function reconcile_pending_readback(pending)
    pending = pending or active.pendingReadback
    if pending == nil then return "none" end
    local versionAtDispatch = active.pendingReadbackVersion or 0
    local readbackNow = resolve_now(self, nowSeconds)
    local recOk, latestRecord, latestKeyInfo, _, readMetadata = read_without_cache(self, active.storageKey, {
      nowSeconds = readbackNow,
      readKind = "unknown_readback",
      priority = priority,
    })
    -- 读取可能在宿主处让出；同一 Store 换代后旧会话不得提交成功回执。
    if self.activeLeases[params.accountKey] ~= active then
      return "lost", {
        ok = false,
        status = profile_schema.COMMIT_STATUS.CANCELLED,
        reason = profile_schema.CANCEL_REASON.LEASE_LOST,
        recoveredOpId = pending.opId,
        opId = params.opId,
        attempts = pending.attempts,
      }, readMetadata
    end
    if not recOk then
      if pending_entries()[pending.opId] ~= pending then return "stale", nil, readMetadata end
      return "deferred", nil, readMetadata
    end
    local entries = pending_entries()
    local registered = entries[pending.opId] == pending
    local versionChanged = (active.pendingReadbackVersion or 0) ~= versionAtDispatch
    local snapshotCommitsPending = type(latestRecord) == "table"
      and type(latestRecord.processedOps) == "table"
      and latestRecord.processedOps[pending.opId] ~= nil
    local responseNow = resolve_now(self, readbackNow)
    local baseline = active.profile
    if latestRecord and latestRecord.revision >= baseline.revision then baseline = latestRecord end
    local sameLease = same_active_lease(baseline.lease, active)
    if not sameLease or (not leaving and baseline.lease.expiresAtSeconds <= responseNow) then
      self.activeLeases[params.accountKey] = nil
      return "lost", {
        ok = false,
        status = profile_schema.COMMIT_STATUS.CANCELLED,
        reason = sameLease and not snapshotCommitsPending and profile_schema.CANCEL_REASON.LEASE_EXPIRED
          or profile_schema.CANCEL_REASON.LEASE_LOST,
        recoveredCommittedOp = snapshotCommitsPending,
        recoveredOpId = pending.opId,
        opId = params.opId,
        attempts = pending.attempts,
      }, readMetadata
    end
    -- 登记代次变化时，旧读只能证明自己那一笔已经落盘；不得清别人的槽或据此重写。
    if versionChanged then
      if pending.opId ~= params.opId or not snapshotCommitsPending then
        return "stale", nil, readMetadata
      end
    elseif not registered then
      return "stale", nil, readMetadata
    end
    if registered then drop_pending(pending) end
    if type(latestRecord) == "table" and type(latestRecord.processedOps) == "table" then
      local committedOp = latestRecord.processedOps[pending.opId]
      if committedOp ~= nil then
        local recovered = profile_schema.clone_profile(latestRecord)
        if recovered.revision >= active.profile.revision then
          active.profile = recovered
          active.expiresAtSeconds = recovered.lease.expiresAtSeconds
          active.renewedAtSeconds = recovered.lease.renewedAtSeconds
          active.keyInfo = profile_schema.deep_copy(latestKeyInfo)
          settle_covered_renew_tokens(active, active.profile)
        end
        clear_profile_unconfirmed_if_settled(active)
        local currentProfile = active.profile
        -- 旧操作确认落盘后更新基线，但不能把它的回执交给新操作。
        if pending.opId ~= params.opId then
          return "prior_recovered", nil, readMetadata
        end
        return "recovered", {
          ok = true,
          status = profile_schema.COMMIT_STATUS.COMMITTED,
          recoveredFromUnknown = true,
          idempotentReplay = false,
          opId = pending.opId,
          opResult = profile_schema.deep_copy(committedOp.result),
          revision = currentProfile.revision,
          attempts = pending.attempts,
          keyInfo = profile_schema.deep_copy(active.keyInfo),
          profile = profile_schema.clone_profile(currentProfile),
          sessionProfileData = profile_schema.to_session_profile_data(currentProfile),
        }, readMetadata
      end
    end
    return "uncommitted", nil, readMetadata
  end

  local retriedAfterReconcile = false
  local function register_pending(outcome)
    local entries = pending_entries()
    local entry = entries[params.opId]
    if entry == nil then
      active.pendingReadbackSeq = (active.pendingReadbackSeq or 0) + 1
      entry = { opId = params.opId, sequence = active.pendingReadbackSeq }
      entries[params.opId] = entry
    end
    entry.reason = outcome.reason
    entry.error = outcome.error
    entry.attempts = outcome.attempts
    active.pendingReadback = entry
    active.pendingReadbackVersion = (active.pendingReadbackVersion or 0) + 1
    return true
  end
  local pendingBefore = active.pendingReadback
  if pendingBefore then
    local target = pending_entries()[params.opId] or pendingBefore
    local status, recovered, readMetadata = reconcile_pending_readback(target)
    if status == "recovered" or status == "lost" then return recovered end
    if status == "prior_recovered" then
      retriedAfterReconcile = false
    elseif status == "deferred" then
      return finalize_unknown({
        reason = target.reason,
        blockingOpId = target.opId ~= params.opId and target.opId or nil,
        error = target.error,
        attempts = target.attempts,
        transformRan = false,
        notDispatched = true,
        queued = readMetadata and readMetadata.queued == true or false,
        throttled = readMetadata and readMetadata.throttled == true or false,
        readbackRequired = true,
        readbackDeferred = true,
        readMetadata = readMetadata,
        admissionReason = readMetadata and readMetadata.admissionReason or nil,
        sharedRetryAfterSeconds = readMetadata and readMetadata.sharedRetryAfterSeconds or nil,
        retryAfterSeconds = readMetadata and readMetadata.retryAfterSeconds or nil,
        retryAtSeconds = readMetadata and readMetadata.retryAtSeconds or nil,
        retryable = true,
      })
    elseif status == "stale" then
      return finalize_unknown({
        reason = "readback_superseded",
        transformRan = false,
        notDispatched = true,
        queued = true,
        retryAfterSeconds = datastore_governor.QUEUE_RETRY_AFTER_SECONDS,
        sharedRetryAfterSeconds = datastore_governor.QUEUE_RETRY_AFTER_SECONDS,
      })
    else
      retriedAfterReconcile = target.opId == params.opId
    end
  end

  local outcome = run_mutation_once()
  if outcome.status == profile_schema.COMMIT_STATUS.UNKNOWN and outcome.transformRan then
    active.profileUnconfirmed = true
  end

  if outcome.status == profile_schema.COMMIT_STATUS.UNKNOWN and outcome.transformRan
    and not outcome.conflictExhausted and is_non_empty_string(params.opId) then
    local registered = register_pending(outcome)
    if registered and not is_read_cooling_down(self, resolve_now(self, nowSeconds)) then
      local ownPending = pending_entries()[params.opId]
      local status, recoveredOrNil, readMetadata = reconcile_pending_readback(ownPending)
      if status == "recovered" or status == "lost" then return recoveredOrNil end
      if status == "deferred" or status == "stale" then
        outcome.readbackDeferred = true
        outcome.readMetadata = readMetadata
        outcome.readThrottled = readMetadata and readMetadata.throttled == true or false
      else
        outcome = run_mutation_once()
        retriedAfterReconcile = true
        if outcome.status == profile_schema.COMMIT_STATUS.UNKNOWN and outcome.transformRan then
          active.profileUnconfirmed = true
          register_pending(outcome)
          outcome.readbackDeferred = true
        end
      end
    else
      outcome.readbackDeferred = true
    end
  end

  if outcome.status == profile_schema.COMMIT_STATUS.UNKNOWN then
    if outcome.transformRan then active.profileUnconfirmed = true end
    local result = finalize_unknown(outcome)
    result.retriedAfterReconcile = retriedAfterReconcile
    return result
  end

  if outcome.status == profile_schema.COMMIT_STATUS.CANCELLED then
    local lastDecision = outcome.decision
    local reason = lastDecision and lastDecision.reason or profile_schema.CANCEL_REASON.LEASE_LOST
    if reason == profile_schema.CANCEL_REASON.DUPLICATE_OP then
      local existingRecord = profile_schema.clone_profile(lastDecision.existingRecord)
      if existingRecord.revision >= active.profile.revision then
        active.profile = existingRecord
        active.expiresAtSeconds = existingRecord.lease.expiresAtSeconds
        active.renewedAtSeconds = existingRecord.lease.renewedAtSeconds
        active.keyInfo = profile_schema.deep_copy(outcome.keyInfo)
        settle_covered_renew_tokens(active, active.profile)
      end
      clear_profile_unconfirmed_if_settled(active)
      local currentProfile = active.profile
      return {
        ok = true,
        status = profile_schema.COMMIT_STATUS.COMMITTED,
        idempotentReplay = true,
        retriedAfterReconcile = retriedAfterReconcile,
        opId = params.opId,
        opResult = profile_schema.deep_copy(lastDecision.opResult),
        revision = currentProfile.revision,
        attempts = outcome.attempts,
        profile = profile_schema.clone_profile(currentProfile),
        sessionProfileData = profile_schema.to_session_profile_data(currentProfile),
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
  if outcome.record.revision >= active.profile.revision then
    active.profile = outcome.record
    active.expiresAtSeconds = active.profile.lease.expiresAtSeconds
    active.renewedAtSeconds = active.profile.lease.renewedAtSeconds
    active.keyInfo = profile_schema.deep_copy(outcome.keyInfo)
    settle_covered_renew_tokens(active, active.profile)
  end
  clear_profile_unconfirmed_if_settled(active)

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
  local okRead, record, keyInfo, reason, metadata = read_without_cache(self, storageKey, {
    nowSeconds = params.nowSeconds,
    readKind = "explicit",
  })
  local readFailed = reason == "read_failed"
  return with_admission({
    ok = okRead,
    found = not readFailed and record ~= nil,
    reason = reason,
    error = readFailed and record or nil,
    record = okRead and record or nil,
    rawRecord = not okRead and type(record) == "table" and profile_schema.clone_profile(record) or nil,
    storageKey = storageKey,
    keyInfo = keyInfo,
  }, metadata)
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

local function released_result(record, receipt, attempts, recovered)
  return {
    ok = true,
    status = profile_schema.COMMIT_STATUS.COMMITTED,
    released = true,
    opId = receipt.opId,
    opResult = profile_schema.deep_copy(receipt.opResult),
    revision = record.revision,
    attempts = attempts,
    recoveredFromUnknown = recovered,
    profile = record,
  }
end

local function release_lost()
  return { ok = false, status = profile_schema.COMMIT_STATUS.CANCELLED,
    reason = profile_schema.CANCEL_REASON.LEASE_LOST }
end

function StoreMethods:release_entry(params, nowSeconds, options)
  assert(type(params) == "table", "release params required")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(is_non_empty_string(params.entryId), "entryId required")
  assert(type(nowSeconds) == "number", "nowSeconds required")
  local opts = type(options) == "table" and options or {}

  local active = self.activeLeases[params.accountKey]
  local retryKey = params.accountKey .. ":release:" .. params.entryId
  local deadlineSeconds = effective_deadline(self, params.accountKey, opts.deadlineSeconds)
  local function timed_out_at(now)
    return write_deadline_reached(self, {
      accountKey = params.accountKey,
      deadlineSeconds = opts.deadlineSeconds,
    }, now)
  end
  local releaseRequest = {
    ownerId = params.ownerId,
    entryId = params.entryId,
    expectedEpoch = params.expectedEpoch,
    requestId = params.requestId,
    opId = params.opId,
    opType = params.opType,
    finalMutator = params.finalMutator,
  }
  if not active or active.entryId ~= params.entryId
    or (params.ownerId ~= nil and params.ownerId ~= active.ownerId)
    or (params.expectedEpoch ~= nil and params.expectedEpoch ~= active.epoch) then
    if not is_non_empty_string(params.ownerId) or type(params.expectedEpoch) ~= "number" then return release_lost() end
    local storageKey = profile_schema.build_storage_key(params.accountKey, params.actorKind or constants.ACTOR_KINDS.PLAYER)
    local ok, record, _, reason, metadata = read_without_cache(self, storageKey, {
      nowSeconds = nowSeconds,
      readKind = "unknown_readback",
      priority = datastore_governor.PRIORITY.RELEASE,
      deadlineSeconds = deadlineSeconds,
    })
    if not ok then
      local timedOut = (metadata and metadata.admissionReason == "deadline")
        or timed_out_at(resolve_now(self, nowSeconds))
      return with_admission({
        ok = false, status = profile_schema.COMMIT_STATUS.UNKNOWN, reason = reason,
        transformRan = false,
        readbackRequired = true,
        readbackDeferred = true,
        timedOut = timedOut,
      }, metadata)
    end
    local receipt = record and matching_release_receipt(record, releaseRequest)
    return receipt and released_result(record, receipt, 0) or release_lost()
  end
  releaseRequest.ownerId, releaseRequest.expectedEpoch = active.ownerId, active.epoch

  if active.releaseUnconfirmed then
    local readbackNow = resolve_now(self, nowSeconds)
    local recOk, record, recordKeyInfo, readMetadata
    if not is_read_cooling_down(self, readbackNow) then
      local readback = table.pack(read_without_cache(self, active.storageKey, {
        nowSeconds = readbackNow,
        readKind = "unknown_readback",
        priority = datastore_governor.PRIORITY.RELEASE,
        deadlineSeconds = deadlineSeconds,
      }))
      recOk, record, recordKeyInfo, readMetadata = readback[1], readback[2], readback[3], readback[5]
    else
      local waitSeconds = cooldown_retry_after(self, readbackNow)
      readMetadata = {
        throttled = true,
        notDispatched = true,
        admissionReason = "cooldown",
        retryAfterSeconds = waitSeconds,
        sharedRetryAfterSeconds = waitSeconds,
        retryAtSeconds = write_clock_now(self, readbackNow) + waitSeconds,
      }
    end
    local staleReadback = recOk and type(record) == "table" and type(active.profile) == "table"
      and type(record.revision) == "number" and record.revision < active.profile.revision
    if recOk and type(record) == "table" and type(record.lease) == "table" and not staleReadback then
      local lease = record.lease
      if same_active_lease(lease, active) then
        if record.revision >= active.profile.revision then
          active.profile = record
          active.expiresAtSeconds = lease.expiresAtSeconds
          active.renewedAtSeconds = lease.renewedAtSeconds
          active.keyInfo = profile_schema.deep_copy(recordKeyInfo)
        end
        settle_covered_renew_tokens(active, active.profile)
        clear_profile_unconfirmed_if_settled(active)
        active.releaseUnconfirmed = nil
      else
        local receipt = matching_release_receipt(record, releaseRequest)
        if receipt then
          if self.activeLeases[params.accountKey] == active then
            self.activeLeases[params.accountKey] = nil
          end
          return released_result(record, receipt, 0, true)
        end
        if self.activeLeases[params.accountKey] == active then
          self.activeLeases[params.accountKey] = nil
        end
        return {
          ok = false,
          status = profile_schema.COMMIT_STATUS.UNKNOWN,
          reason = "leave_write_unconfirmed",
          opId = params.opId,
          unconfirmed = true,
          switchConfirmed = true,
          transformRan = false,
          notDispatched = true,
          queued = false,
          throttled = false,
          readbackRequired = false,
          readbackDeferred = false,
          retryable = false,
          remoteReleased = false,
        }
      end
    else
      local timedOut = (readMetadata and readMetadata.admissionReason == "deadline")
        or timed_out_at(resolve_now(self, nowSeconds))
      return {
        ok = false,
        status = profile_schema.COMMIT_STATUS.UNKNOWN,
        reason = readMetadata and readMetadata.admissionReason == "deadline"
          and "write_deadline_exceeded" or "leave_write_unconfirmed",
        opId = params.opId,
        error = staleReadback and "readback_stale"
          or (readMetadata and "readback_deferred" or "readback_failed"),
        unconfirmed = true,
        transformRan = false,
        notDispatched = true,
        queued = readMetadata and readMetadata.queued == true or false,
        throttled = readMetadata and readMetadata.throttled == true or false,
        admissionReason = readMetadata and readMetadata.admissionReason or nil,
        readbackRequired = true,
        readbackDeferred = true,
        timedOut = timedOut,
        retryable = not timedOut,
        retryAfterSeconds = readMetadata and readMetadata.retryAfterSeconds or nil,
        sharedRetryAfterSeconds = readMetadata and readMetadata.sharedRetryAfterSeconds or nil,
        retryAtSeconds = readMetadata and readMetadata.retryAtSeconds or nil,
        remoteReleased = false,
      }
    end
  end

  local outcome = execute_update_with_retry(self, active.storageKey, function(currentValue, attemptNow)
    return profile_store.compute_release_transition(currentValue, {
      ownerId = releaseRequest.ownerId, entryId = releaseRequest.entryId, expectedEpoch = releaseRequest.expectedEpoch,
      requestId = releaseRequest.requestId,
      opId = releaseRequest.opId, opType = releaseRequest.opType, finalMutator = releaseRequest.finalMutator,
      nowSeconds = attemptNow,
    })
  end, {
    nowSeconds = nowSeconds,
    retryKey = retryKey,
    accountKey = params.accountKey,
    deadlineSeconds = deadlineSeconds,
    priority = datastore_governor.PRIORITY.RELEASE,
  })

  if outcome.status == profile_schema.COMMIT_STATUS.UNKNOWN then
    if outcome.transformRan then active.releaseUnconfirmed = true end
    local deferredNow = resolve_now(self, nowSeconds)
    local unknownResult = {
      ok = false,
      status = profile_schema.COMMIT_STATUS.UNKNOWN,
      reason = outcome.reason,
      error = outcome.error,
      opId = params.opId,
      storageKey = active.storageKey,
      attempts = outcome.attempts,
      transformRan = outcome.transformRan,
      notDispatched = outcome.notDispatched == true,
      queued = outcome.queued == true,
      admissionReason = outcome.admissionReason,
      throttled = outcome.throttled == true,
      readbackRequired = outcome.transformRan == true,
      readbackDeferred = outcome.transformRan == true,
      retryAfterSeconds = outcome.retryAfterSeconds or ((outcome.transformRan or is_read_cooling_down(self, deferredNow))
        and cooldown_retry_after(self, deferredNow) or nil),
      sharedRetryAfterSeconds = outcome.sharedRetryAfterSeconds,
      retryAtSeconds = outcome.retryAtSeconds,
    }
    if unknownResult.retryAfterSeconds and unknownResult.retryAfterSeconds > 0
      and not unknownResult.retryAtSeconds then
      unknownResult.retryAtSeconds = write_clock_now(self, deferredNow) + unknownResult.retryAfterSeconds
    end
    if outcome.transformRan and not is_read_cooling_down(self, deferredNow) then
      local recOk, record, recordKeyInfo, _, readMetadata = read_without_cache(self, active.storageKey, {
        nowSeconds = deferredNow,
        readKind = "unknown_readback",
        priority = datastore_governor.PRIORITY.RELEASE,
        deadlineSeconds = deadlineSeconds,
      })
      local staleReadback = recOk and type(record) == "table" and type(active.profile) == "table"
        and type(record.revision) == "number" and record.revision < active.profile.revision
      if recOk and type(record) == "table" and type(record.lease) == "table" and not staleReadback then
        unknownResult.readbackDeferred = false
        local lease = record.lease
        if same_active_lease(lease, active) then
          if record.revision >= active.profile.revision then
            active.profile = record
            active.expiresAtSeconds = lease.expiresAtSeconds
            active.renewedAtSeconds = lease.renewedAtSeconds
            active.keyInfo = profile_schema.deep_copy(recordKeyInfo)
          end
          settle_covered_renew_tokens(active, active.profile)
          clear_profile_unconfirmed_if_settled(active)
          active.releaseUnconfirmed = nil
          return unknownResult
        end
        local receipt = matching_release_receipt(record, releaseRequest)
        if not receipt then
          if active.releaseUnconfirmed then
            if self.activeLeases[params.accountKey] == active then
              self.activeLeases[params.accountKey] = nil
            end
            return {
              ok = false,
              status = profile_schema.COMMIT_STATUS.UNKNOWN,
              reason = "leave_write_unconfirmed",
              opId = params.opId,
              attempts = outcome.attempts,
              unconfirmed = true,
              switchConfirmed = true,
              transformRan = outcome.transformRan,
              notDispatched = outcome.notDispatched == true,
              queued = false,
              throttled = false,
              readbackRequired = false,
              readbackDeferred = false,
              retryable = false,
              remoteReleased = false,
              recoveredFromUnknown = true,
            }
          end
          if self.activeLeases[params.accountKey] == active then
            self.activeLeases[params.accountKey] = nil
          end
          return {
            ok = false,
            status = profile_schema.COMMIT_STATUS.CANCELLED,
            reason = profile_schema.CANCEL_REASON.LEASE_LOST,
            attempts = outcome.attempts,
            recoveredFromUnknown = true,
          }
        end
        if self.activeLeases[params.accountKey] == active then
          self.activeLeases[params.accountKey] = nil
        end
        return released_result(record, receipt, outcome.attempts, true)
      end
      if not recOk then
        local metadata = readMetadata or {}
        unknownResult.throttled = unknownResult.throttled or metadata.throttled == true
        local shared = metadata.sharedRetryAfterSeconds or unknownResult.sharedRetryAfterSeconds
        local retryAfter = metadata.retryAfterSeconds or unknownResult.retryAfterSeconds
        if shared and (not retryAfter or shared > retryAfter) then retryAfter = shared end
        unknownResult.sharedRetryAfterSeconds = shared
        unknownResult.retryAfterSeconds = retryAfter
        unknownResult.retryAtSeconds = metadata.retryAtSeconds or unknownResult.retryAtSeconds
        unknownResult.admissionReason = metadata.admissionReason or unknownResult.admissionReason
        unknownResult.readbackRequired = true
        unknownResult.readbackDeferred = true
        unknownResult.timedOut = metadata.admissionReason == "deadline"
          or timed_out_at(resolve_now(self, nowSeconds))
        if unknownResult.timedOut then
          unknownResult.retryAfterSeconds = nil
          unknownResult.sharedRetryAfterSeconds = nil
        end
      end
    end
    if unknownResult.readbackDeferred and unknownResult.sharedRetryAfterSeconds == nil
      and is_read_cooling_down(self, deferredNow) then
      local waitSeconds = cooldown_retry_after(self, deferredNow)
      unknownResult.sharedRetryAfterSeconds = waitSeconds
      if not unknownResult.retryAfterSeconds or waitSeconds > unknownResult.retryAfterSeconds then
        unknownResult.retryAfterSeconds = waitSeconds
        unknownResult.retryAtSeconds = write_clock_now(self, deferredNow) + waitSeconds
      end
    end
    return unknownResult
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

  local releasedProfile = outcome.record
  return released_result(releasedProfile, releasedProfile.lease.releaseReceipt, outcome.attempts)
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

  local taskKey = self:leave_task_key(params.accountKey, params.entryId)
  local existing = self.pendingSaveTasks[taskKey]
  if existing then
    return {
      taskKey = existing.taskKey,
      accountKey = existing.accountKey,
      entryId = existing.entryId,
      storageKey = existing.storageKey,
      opId = existing.opId,
      guard = profile_schema.deep_copy(existing.guard),
      reused = true,
    }
  end

  local active = self.activeLeases[params.accountKey]
  local storageKey = active and active.storageKey
    or profile_schema.build_storage_key(params.accountKey, params.actorKind)

  local task = {
    taskKey = taskKey,
    guard = self:create_async_guard(params.accountKey, params.entryId),
    requestId = params.requestId or params.opId or params.entryId,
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
    guard = profile_schema.deep_copy(task.guard),
    reused = false,
  }
end

-- 关服可在补写等待期间结束。保留待写编号用于追踪，释放本身不能用它登记成功。
function StoreMethods:set_pending_leave_write(taskKey, opId)
  local task = self.pendingSaveTasks[taskKey]
  if task then task.pendingWriteOpId = opId end
end

-- 离场与关服补写期间，该账号的最终写回调按释放优先级走共享准入，避免被普通业务或恢复探测饿死。
function StoreMethods:with_leave_write(accountKey, fn)
  assert(is_non_empty_string(accountKey), "accountKey required")
  assert(type(fn) == "function", "fn required")
  local thread = coroutine.running()
  local previous = self.leaveWriters[thread]
  self.leaveWriters[thread] = self.activeLeases[accountKey]
  local results = table.pack(pcall(fn))
  self.leaveWriters[thread] = previous
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2, results.n)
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

function StoreMethods:run_leave_save_task(taskKey, nowSeconds, writeFailure, retry, options)
  local task = self.pendingSaveTasks[taskKey]
  if not task then
    return nil
  end
  local opts = type(options) == "table" and options or {}
  local releaseParams = {
    accountKey = task.accountKey,
    entryId = task.entryId,
    ownerId = task.guard.ownerId,
    expectedEpoch = task.guard.epoch,
    requestId = task.requestId,
    opId = writeFailure and (writeFailure.opId or task.opId) or task.opId,
    opType = task.opType,
    finalMutator = (not writeFailure) and task.finalMutator or nil,
  }
  local releaseOptions = {
    deadlineSeconds = opts.deadlineSeconds,
  }
  local active = self.activeLeases[task.accountKey]
  local writeReason = writeFailure and writeFailure.reason
  local timedOut = writeReason == "shutdown_timeout" or writeReason == "leave_write_timeout"
    or writeReason == "release_timeout"
  -- 补写失败时仅在截止前允许尝试独立释放，未决操作编号仍归离场任务。
  local result
  if timedOut then
    result = write_timeout()
  elseif not same_active_lease(active, task.guard) then
    result = release_lost()
  else
    result = self:release_entry(releaseParams, nowSeconds, releaseOptions)
  end
  while not timedOut and retry and result.status == profile_schema.COMMIT_STATUS.UNKNOWN
    and not result.timedOut and not (result.unconfirmed == true and result.readbackDeferred ~= true) do
    local nextAttempt = retry(result)
    if not nextAttempt or self.pendingSaveTasks[taskKey] ~= task then break end
    nowSeconds = nextAttempt
    if self.activeLeases[task.accountKey] ~= active then
      local writeUncertain = result.transformRan == true or result.unconfirmed == true
      result = writeUncertain and {
          ok = false,
          status = profile_schema.COMMIT_STATUS.UNKNOWN,
          reason = "leave_write_unconfirmed",
          opId = result.opId or releaseParams.opId,
          transformRan = result.transformRan,
          unconfirmed = true,
          remoteReleased = false,
        } or {
          ok = false,
          status = profile_schema.COMMIT_STATUS.CANCELLED,
          reason = profile_schema.CANCEL_REASON.LEASE_LOST,
        }
      break
    end
    result = self:release_entry(releaseParams, nowSeconds, releaseOptions)
  end

  if writeFailure then
    local releaseOutcome = result
    task.opId = writeFailure.opId or task.opId
    result = {
      ok = false,
      status = profile_schema.COMMIT_STATUS.UNKNOWN,
      reason = writeFailure.reason or "leave_write_failed",
      opId = task.opId,
      error = releaseOutcome.error,
      transformRan = releaseOutcome.transformRan,
      notDispatched = releaseOutcome.notDispatched == true,
      queued = releaseOutcome.queued == true,
      admissionReason = releaseOutcome.admissionReason,
      readbackDeferred = releaseOutcome.readbackDeferred == true,
      throttled = releaseOutcome.throttled == true,
      retryAfterSeconds = releaseOutcome.retryAfterSeconds,
      sharedRetryAfterSeconds = releaseOutcome.sharedRetryAfterSeconds,
      retryAtSeconds = releaseOutcome.retryAtSeconds,
      unconfirmed = releaseOutcome.unconfirmed == true,
      switchConfirmed = releaseOutcome.switchConfirmed == true,
      timedOut = releaseOutcome.timedOut == true,
      remoteReleased = releaseOutcome.ok == true,
      releaseOutcome = releaseOutcome,
    }
    if releaseOutcome.unconfirmed and releaseOutcome.reason == "leave_write_unconfirmed" then
      result.reason = "leave_write_unconfirmed"
      result.opId = writeFailure.opId or task.opId
      result.notDispatched = releaseOutcome.notDispatched == true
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
    local remainingLease = self.activeLeases[task.accountKey]
    if same_active_lease(remainingLease, task.guard) then self.activeLeases[task.accountKey] = nil end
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
      if same_active_lease(active, pending.guard) then self.activeLeases[pending.accountKey] = nil end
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

  local timedOut = #newUnresolved > 0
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
