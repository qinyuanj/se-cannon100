-- 异常资产修复服务端纯规则执行器（L3 端内纯规则层，零引擎全局，不读 data.* 与 spoke）。
-- 不变式：所有主档修复均经 profile_store 同一串行队列与 UpdateAsync 纯转换落盘；
-- 唯一交付补发直接复用 diamond_ledger.apply_unique_delivery，使自动恢复、人工核对与迟到通知共用同一主档去重索引；
-- 写档结果未知时必须以 UseCache=false 且 WithKeyInfo=true 无缓存回读原键；离线账号先登记待办不盲写。
local catalog = require("common.core.catalog")
local repair_ledger = require("common.domain.repair_ledger")
local history_rank_schema = require("common.domain.history_rank_schema")
local profile_schema = require("server.rules.profile_schema")
local diamond_ledger = require("server.rules.diamond_ledger")
local activity_ledger = require("server.rules.activity_ledger")
local kill_settlement = require("server.rules.kill_settlement")

local asset_repair = {}
local RepairMethods = {}
RepairMethods.__index = RepairMethods

local function is_non_empty_string(value)
  return type(value) == "string" and #value > 0
end

local function is_positive_integer(value)
  return type(value) == "number" and math.type(value) == "integer" and value >= 1
end

local function is_non_negative_integer(value)
  return type(value) == "number" and math.type(value) == "integer" and value >= 0
end

local function extract_commit_fail_reason(commitRes, defaultReason)
  if commitRes.reason == profile_schema.CANCEL_REASON.ABORTED_BY_MUTATOR then
    return tostring(commitRes.detail or defaultReason)
  end
  return tostring(commitRes.reason or commitRes.error or defaultReason)
end

local function find_revocation_record(draft, revocationId)
  local list = draft.entitlements and draft.entitlements.revocationRecords
  if type(list) ~= "table" then
    return nil
  end
  for index = 1, #list do
    if type(list[index]) == "table" and list[index].revocationId == revocationId then
      return list[index]
    end
  end
  return nil
end

local function has_pending_verification_id(list, verificationId)
  for index = 1, #list do
    if type(list[index]) == "table" and list[index].verificationId == verificationId then
      return true
    end
  end
  return false
end

local function is_finite_number(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
end

local function has_delivery_recorded(profile, businessId, deliveryId)
  if type(profile) ~= "table" or type(profile.entitlements) ~= "table" then
    return false
  end
  local evMap = profile.entitlements.deliveryEvidence
  local ev = type(evMap) == "table" and evMap[businessId] or nil
  local deliveries = type(ev) == "table" and ev.deliveries or nil
  return type(deliveries) == "table" and deliveries[deliveryId] ~= nil
end

local function run_serialized(store, accountKey, entryId, opId, taskFn)
  local queued = store:enqueue_account_task(accountKey, entryId, opId, taskFn)
  local completed = store:drain_account_queue(accountKey)
  for index = 1, #completed do
    local item = completed[index]
    if item.taskId == queued.taskId then
      if not item.ok then
        return { ok = false, reason = "serialized_task_failed", error = item.error }
      end
      return item.result
    end
  end
  return { ok = false, reason = "serialized_task_deferred", taskId = queued.taskId }
end

local function is_offline_account(store, accountKey, entryId, deferIfOffline)
  if deferIfOffline == true then
    return true
  end
  if deferIfOffline == false then
    return false
  end
  if not is_non_empty_string(entryId) then
    return true
  end
  return store:get_active_lease(accountKey) == nil
end

---构造异常资产修复执行器。
---@param config table
---@return table
function asset_repair.new(config)
  assert(type(config) == "table", "config must be a table")
  assert(type(config.envCatalog) == "table", "envCatalog must be a table")
  assert(type(config.profileStore) == "table", "profileStore must be a table")

  local instance = {
    envCatalog = config.envCatalog,
    profileStore = config.profileStore,
    diamondLedger = config.diamondLedger,
    historyRankSync = config.historyRankSync,
    environment = is_non_empty_string(config.environment) and config.environment or "studio_test",
    records = {},
    recordOrder = {},
    offlineTodos = {},
    frozenAccounts = {},
    todoSeq = 0,
  }
  return setmetatable(instance, RepairMethods)
end

function RepairMethods:_save_record(record)
  if self.records[record.repairId] == nil then
    self.recordOrder[#self.recordOrder + 1] = record.repairId
  end
  self.records[record.repairId] = repair_ledger.clone_record(record)
  return repair_ledger.clone_record(record)
end

function RepairMethods:get_record(repairId)
  return repair_ledger.clone_record(self.records[repairId])
end

function RepairMethods:list_offline_todos(accountKey)
  local list = self.offlineTodos[accountKey]
  local out = {}
  if type(list) ~= "table" then
    return out
  end
  for index = 1, #list do
    local todo = list[index]
    if todo.status == "pending" then
      out[#out + 1] = profile_schema.deep_copy(todo)
    end
  end
  return out
end

function RepairMethods:is_account_frozen(accountKey)
  return self.frozenAccounts[accountKey] ~= nil
end

function RepairMethods:_enqueue_offline_todo(record, params, originalDeliveryId, units, nowSeconds)
  self.todoSeq = self.todoSeq + 1
  local todoId = string.format("todo:%s:%d", params.accountKey, self.todoSeq)
  local todo, todoErr = repair_ledger.create_offline_todo({
    todoId = todoId,
    repairId = record.repairId,
    accountKey = params.accountKey,
    environment = record.environment,
    anomalyType = record.anomalyType,
    businessId = params.businessId,
    originalDeliveryId = originalDeliveryId,
    units = units,
    knownDelta = record.knownDelta,
    evidence = params.evidence,
    sourceChannel = params.sourceChannel,
    nowSeconds = nowSeconds,
  })
  assert(todo ~= nil, tostring(todoErr))

  local list = self.offlineTodos[params.accountKey]
  if not list then
    list = {}
    self.offlineTodos[params.accountKey] = list
  end
  list[#list + 1] = todo

  local queuedRecord = assert(repair_ledger.transition_record(record, {
    toStatus = repair_ledger.STATUS.OFFLINE_QUEUED,
    reason = "account_offline_deferred",
    actor = "asset_repair",
    nowSeconds = nowSeconds,
    originalDeliveryId = originalDeliveryId,
  }))
  local saved = self:_save_record(queuedRecord)
  return {
    ok = true,
    deferred = true,
    credited = false,
    alreadyCredited = false,
    deltaDiamonds = 0,
    todoId = todoId,
    record = saved,
  }
end

local function verify_unknown_delivery_readback(self, record, params, businessId, originalDeliveryId, nowSeconds)
  local readRes = self.profileStore:read_account_profile({
    accountKey = params.accountKey,
    nowSeconds = nowSeconds,
  })
  if readRes.ok and type(readRes.record) == "table" and has_delivery_recorded(readRes.record, businessId, originalDeliveryId) then
    local closedRecord = assert(repair_ledger.transition_record(record, {
      toStatus = repair_ledger.STATUS.CLOSED,
      reason = "confirmed_after_uncached_readback",
      actor = "asset_repair",
      nowSeconds = nowSeconds,
      profileRevision = readRes.record.revision,
      originalDeliveryId = originalDeliveryId,
      resolution = {
        code = repair_ledger.RESOLUTION_CODES.CREDITED_BY_ORIGINAL_DELIVERY,
        summary = "未知提交后经无缓存回读确认已按原交付编号落盘",
        originalDeliveryId = originalDeliveryId,
        confirmedByUncachedReadback = true,
      },
    }))
    local saved = self:_save_record(closedRecord)
    return {
      ok = true,
      mutated = false,
      credited = true,
      alreadyCredited = false,
      confirmedByReadback = true,
      deltaDiamonds = 0,
      diamondBalance = readRes.record.wallet.diamondBalance,
      profileRevision = readRes.record.revision,
      profile = readRes.record,
      record = saved,
    }
  end

  local pendingRecord = assert(repair_ledger.transition_record(record, {
    toStatus = repair_ledger.STATUS.PENDING_VERIFICATION,
    reason = "unknown_commit_unconfirmed_after_readback",
    actor = "asset_repair",
    nowSeconds = nowSeconds,
    originalDeliveryId = originalDeliveryId,
  }))
  local saved = self:_save_record(pendingRecord)
  return {
    ok = false,
    mutated = false,
    credited = false,
    reason = "unknown_commit_unconfirmed",
    record = saved,
  }
end

---支付到账未知或重复回调修复：严格校验证据、共用 diamond_ledger 原始交付依据、支持无缓存回读与离线待办。
---@param params table
---@return table
function RepairMethods:reconcile_payment_delivery(params)
  assert(type(params) == "table", "params must be a table")
  local nowSeconds = is_finite_number(params.nowSeconds) and params.nowSeconds or 0
  local businessId = params.businessId or catalog.BUSINESS_IDS.DIAMOND_100
  local item = catalog.find_by_business_id(self.envCatalog, businessId)
  if not item then
    return { ok = false, credited = false, reason = "invalid_business_id" }
  end

  local units = params.units == nil and 1 or params.units
  if not is_positive_integer(units) then
    return { ok = false, credited = false, reason = "invalid_units" }
  end

  local expectedDiamonds = (item.diamondPerUnit or 0) * units
  local baseRecord, createErr = repair_ledger.create_record({
    repairId = params.repairId,
    accountKey = params.accountKey,
    environment = params.environment or self.environment,
    anomalyType = repair_ledger.ANOMALY_TYPES.PAYMENT_UNKNOWN_OR_DUPLICATE,
    businessId = businessId,
    originalDeliveryId = params.originalDeliveryId,
    profileRevision = params.expectedRevision or 0,
    knownDelta = { diamonds = expectedDiamonds, units = units },
    sourceChannel = params.sourceChannel or repair_ledger.SOURCE_CHANNELS.MANUAL_AUDIT,
    evidence = params.evidence,
    nowSeconds = nowSeconds,
  })
  if not baseRecord then
    return { ok = false, credited = false, reason = createErr }
  end

  local verdict = repair_ledger.evaluate_delivery_evidence(params.evidence, params.originalDeliveryId)
  if not verdict.trusted then
    local pendingRecord = assert(repair_ledger.transition_record(baseRecord, {
      toStatus = repair_ledger.STATUS.PENDING_VERIFICATION,
      reason = verdict.reason,
      actor = "evidence_guard",
      nowSeconds = nowSeconds,
      resolution = {
        code = repair_ledger.RESOLUTION_CODES.HELD_PENDING_VERIFICATION,
        summary = "凭据不可作为交付证明，已保留待核对且禁止入账",
        reason = verdict.reason,
      },
    }))
    local saved = self:_save_record(pendingRecord)
    return {
      ok = false,
      mutated = false,
      credited = false,
      alreadyCredited = false,
      deltaDiamonds = 0,
      reason = verdict.reason,
      record = saved,
    }
  end

  local originalDeliveryId = verdict.originalDeliveryId
  if is_offline_account(self.profileStore, params.accountKey, params.entryId, params.deferIfOffline) then
    return self:_enqueue_offline_todo(baseRecord, params, originalDeliveryId, units, nowSeconds)
  end

  local opId = "repair:pay:" .. params.repairId .. ":" .. businessId .. ":" .. originalDeliveryId
  local expectedRevision = params.expectedRevision
  local commitRes = run_serialized(self.profileStore, params.accountKey, params.entryId, opId, function()
    return self.profileStore:apply_account_mutation({
      accountKey = params.accountKey,
      entryId = params.entryId,
      opId = opId,
      opType = "asset_repair_payment_delivery",
      mutator = function(draft)
        if expectedRevision ~= nil and draft.revision ~= expectedRevision then
          return false, "revision_mismatch"
        end
        local creditRes = diamond_ledger.apply_unique_delivery(draft, item, {
          deliveryId = originalDeliveryId,
          units = units,
          commodityVersion = params.commodityVersion,
        }, params.sourceKey, nowSeconds)
        if not creditRes.applied then
          return false, creditRes.reason
        end
        return true, {
          deltaUnits = creditRes.deltaUnits,
          deltaDiamonds = creditRes.deltaDiamonds,
          originalDeliveryId = originalDeliveryId,
          repairId = params.repairId,
          sourceChannel = baseRecord.sourceChannel,
          diamondBalance = draft.wallet.diamondBalance,
        }
      end,
    }, nowSeconds)
  end)

  if commitRes.status == profile_schema.COMMIT_STATUS.UNKNOWN then
    return verify_unknown_delivery_readback(self, baseRecord, params, businessId, originalDeliveryId, nowSeconds)
  end

  if not commitRes.ok then
    if commitRes.reason == profile_schema.CANCEL_REASON.ABORTED_BY_MUTATOR
      and commitRes.detail == "duplicate_delivery_noop" then
      local latestRead = self.profileStore:read_account_profile({
        accountKey = params.accountKey,
        nowSeconds = nowSeconds,
      })
      local latestProfile = latestRead.ok and latestRead.record or nil
      local closedDup = assert(repair_ledger.transition_record(baseRecord, {
        toStatus = repair_ledger.STATUS.CLOSED,
        reason = "duplicate_delivery_noop",
        actor = "asset_repair",
        nowSeconds = nowSeconds,
        profileRevision = latestProfile and latestProfile.revision or baseRecord.profileRevision,
        originalDeliveryId = originalDeliveryId,
        resolution = {
          code = repair_ledger.RESOLUTION_CODES.ALREADY_CREDITED_DISPLAY_RESTORED,
          summary = "原交付编号已入账，仅恢复显示不重复入账",
          originalDeliveryId = originalDeliveryId,
          appliedDeltaDiamonds = 0,
        },
      }))
      local saved = self:_save_record(closedDup)
      return {
        ok = true,
        mutated = false,
        credited = false,
        alreadyCredited = true,
        deltaDiamonds = 0,
        diamondBalance = latestProfile and latestProfile.wallet.diamondBalance or nil,
        profileRevision = latestProfile and latestProfile.revision or nil,
        profile = latestProfile,
        record = saved,
      }
    end

    local failReason = commitRes.reason == profile_schema.CANCEL_REASON.ABORTED_BY_MUTATOR
      and tostring(commitRes.detail or "repair_aborted")
      or tostring(commitRes.reason or commitRes.error or "repair_failed")
    local saved = self:_save_record(baseRecord)
    return {
      ok = false,
      mutated = false,
      credited = false,
      alreadyCredited = false,
      deltaDiamonds = 0,
      reason = failReason,
      record = saved,
    }
  end

  local isReplay = commitRes.idempotentReplay == true
  local opResult = type(commitRes.opResult) == "table" and commitRes.opResult or {}
  local resolutionCode = isReplay
    and repair_ledger.RESOLUTION_CODES.ALREADY_CREDITED_DISPLAY_RESTORED
    or repair_ledger.RESOLUTION_CODES.CREDITED_BY_ORIGINAL_DELIVERY
  local closedRecord = assert(repair_ledger.transition_record(baseRecord, {
    toStatus = repair_ledger.STATUS.CLOSED,
    reason = isReplay and "idempotent_replay_noop" or "credited_by_original_delivery",
    actor = "asset_repair",
    nowSeconds = nowSeconds,
    profileRevision = commitRes.revision,
    originalDeliveryId = originalDeliveryId,
    resolution = {
      code = resolutionCode,
      summary = isReplay and "操作重放仅恢复显示" or "按原交付编号完成补发",
      originalDeliveryId = originalDeliveryId,
      appliedDeltaDiamonds = isReplay and 0 or (opResult.deltaDiamonds or 0),
    },
  }))
  local saved = self:_save_record(closedRecord)

  return {
    ok = true,
    mutated = not isReplay,
    credited = not isReplay,
    alreadyCredited = isReplay,
    deltaDiamonds = isReplay and 0 or (opResult.deltaDiamonds or 0),
    diamondBalance = commitRes.profile.wallet.diamondBalance,
    profileRevision = commitRes.revision,
    profile = commitRes.profile,
    record = saved,
  }
end

---账号取得合法写入权后，串行核对并执行离线登记的全部待办。
---@param accountKey string
---@param entryId string
---@param nowSeconds number
---@return table
function RepairMethods:flush_offline_todos(accountKey, entryId, nowSeconds)
  assert(is_non_empty_string(accountKey), "accountKey required")
  assert(is_non_empty_string(entryId), "entryId required")
  assert(is_finite_number(nowSeconds), "nowSeconds must be a finite number")

  local active = self.profileStore:get_active_lease(accountKey)
  if not active or active.entryId ~= entryId then
    return {
      ok = false,
      reason = profile_schema.CANCEL_REASON.LEASE_LOST,
      processedCount = 0,
      appliedCount = 0,
      results = {},
    }
  end

  local list = self.offlineTodos[accountKey]
  if type(list) ~= "table" or #list == 0 then
    return { ok = true, processedCount = 0, appliedCount = 0, results = {} }
  end

  local remaining = {}
  local results = {}
  local processedCount = 0
  local appliedCount = 0

  for index = 1, #list do
    local todo = list[index]
    if todo.status == "pending" then
      processedCount = processedCount + 1
      todo.attempts = todo.attempts + 1
      todo.updatedAtSeconds = nowSeconds
      local res = self:reconcile_payment_delivery({
        repairId = todo.repairId .. ":flush:" .. tostring(todo.attempts),
        accountKey = todo.accountKey,
        entryId = entryId,
        environment = todo.environment,
        businessId = todo.businessId,
        originalDeliveryId = todo.originalDeliveryId,
        units = todo.units,
        sourceChannel = repair_ledger.SOURCE_CHANNELS.OFFLINE_TODO_FLUSH,
        evidence = todo.evidence,
        deferIfOffline = false,
        nowSeconds = nowSeconds,
      })
      results[#results + 1] = { todoId = todo.todoId, result = res }
      if res.ok then
        todo.status = "done"
        if res.credited or res.alreadyCredited then
          appliedCount = appliedCount + 1
        end
      else
        todo.lastError = res.reason
        remaining[#remaining + 1] = todo
      end
    end
  end

  self.offlineTodos[accountKey] = #remaining > 0 and remaining or nil
  return {
    ok = #remaining == 0,
    processedCount = processedCount,
    appliedCount = appliedCount,
    remainingCount = #remaining,
    results = results,
  }
end

---主档损坏或重大争议发生时暂停该账号资产变化。
---@param accountKey string
---@param reason string
---@param nowSeconds number
---@return table
function RepairMethods:freeze_account_for_corruption(accountKey, reason, nowSeconds)
  assert(is_non_empty_string(accountKey), "accountKey required")
  local entry = {
    accountKey = accountKey,
    reason = is_non_empty_string(reason) and reason or "profile_corrupted",
    frozenAtSeconds = is_finite_number(nowSeconds) and nowSeconds or 0,
  }
  self.frozenAccounts[accountKey] = entry
  return profile_schema.deep_copy(entry)
end

---解除账号资产变化暂停。
---@param accountKey string
function RepairMethods:unfreeze_account(accountKey)
  assert(is_non_empty_string(accountKey), "accountKey required")
  self.frozenAccounts[accountKey] = nil
end

---多发、错扣与平台撤销处理：单账号试算前置，已消费或有争议暂停受影响交易并挂起留待人工裁定。
---@param params table
---@return table
function RepairMethods:handle_revocation_or_adjustment(params)
  assert(type(params) == "table", "params must be a table")
  local nowSeconds = is_finite_number(params.nowSeconds) and params.nowSeconds or 0
  if self:is_account_frozen(params.accountKey) then
    return { ok = false, suspended = false, reason = "account_transactions_frozen" }
  end
  if not is_non_empty_string(params.revocationId) then
    return { ok = false, suspended = false, reason = "invalid_revocation_id" }
  end

  local businessId = params.businessId or catalog.BUSINESS_IDS.DIAMOND_100
  local item = catalog.find_by_business_id(self.envCatalog, businessId)
  if not item then
    return { ok = false, suspended = false, reason = "invalid_business_id" }
  end

  local revokedUnits = params.revokedUnits == nil and 1 or params.revokedUnits
  if not is_positive_integer(revokedUnits) then
    return { ok = false, suspended = false, reason = "invalid_revoked_units" }
  end
  local revokedDiamonds = params.revokedDiamonds ~= nil
    and params.revokedDiamonds
    or ((item.diamondPerUnit or 0) * revokedUnits)
  if not is_non_negative_integer(revokedDiamonds) then
    return { ok = false, suspended = false, reason = "invalid_revoked_diamonds" }
  end

  local baseRecord, createErr = repair_ledger.create_record({
    repairId = params.repairId,
    accountKey = params.accountKey,
    environment = params.environment or self.environment,
    anomalyType = repair_ledger.ANOMALY_TYPES.OVERGRANT_MISDEBIT_OR_REVOCATION,
    businessId = businessId,
    originalDeliveryId = params.originalDeliveryId,
    profileRevision = params.expectedRevision or 0,
    knownDelta = { diamonds = -revokedDiamonds, units = -revokedUnits },
    sourceChannel = params.sourceChannel or repair_ledger.SOURCE_CHANNELS.MANUAL_AUDIT,
    nowSeconds = nowSeconds,
  })
  if not baseRecord then
    return { ok = false, suspended = false, reason = createErr }
  end

  local opId = "repair:rev:" .. params.revocationId
  local commitRes = run_serialized(self.profileStore, params.accountKey, params.entryId, opId, function()
    return self.profileStore:apply_account_mutation({
      accountKey = params.accountKey,
      entryId = params.entryId,
      opId = opId,
      opType = "asset_repair_revocation",
      mutator = function(draft)
        if params.expectedRevision ~= nil and draft.revision ~= params.expectedRevision then
          return false, "revision_mismatch"
        end
        if find_revocation_record(draft, params.revocationId) then
          return false, "revocation_already_recorded"
        end

        local preview = repair_ledger.preview_manual_adjustment(draft, {
          accountKey = params.accountKey,
          environment = baseRecord.environment,
          expectedRevision = params.expectedRevision,
          deltaDiamonds = -revokedDiamonds,
          platformResultVerified = params.platformResultVerified == true,
          disputed = params.disputed == true,
          isBatchOperation = params.isBatchOperation == true,
          singleAccountPreviewVerified = params.singleAccountPreviewVerified == true,
          targetAccounts = params.targetAccounts,
        })
        if not preview.ok then
          return false, preview.reason
        end

        local shouldDebit = preview.canAutoApply == true
        local balanceBefore = draft.wallet.diamondBalance
        if shouldDebit then
          draft.wallet.diamondBalance = balanceBefore - revokedDiamonds
        end

        -- 保留原始购买与完整撤销调整记录，绝不擦除历史凭据或 creditedCounts。
        draft.entitlements.revocationRecords[#draft.entitlements.revocationRecords + 1] = {
          revocationId = params.revocationId,
          repairId = params.repairId,
          businessId = businessId,
          originalDeliveryId = params.originalDeliveryId,
          revokedUnits = revokedUnits,
          revokedDiamonds = revokedDiamonds,
          platformResultVerified = params.platformResultVerified == true,
          disputed = params.disputed == true,
          involvesSpentBalance = preview.involvesSpentBalance == true,
          observedDiamondBalance = balanceBefore,
          balanceAfter = draft.wallet.diamondBalance,
          adjustmentApplied = shouldDebit,
          status = shouldDebit and "revocation_debited" or "suspended_for_manual_ruling",
          recordedAtSeconds = nowSeconds,
        }
        return true, {
          revocationId = params.revocationId,
          debited = shouldDebit,
          suspended = not shouldDebit,
          involvesSpentBalance = preview.involvesSpentBalance == true,
          suspendReason = preview.reason,
          diamondBalance = draft.wallet.diamondBalance,
        }
      end,
    }, nowSeconds)
  end)

  if not commitRes.ok then
    local reason = extract_commit_fail_reason(commitRes, "revocation_failed")
    local saved = self:_save_record(baseRecord)
    return { ok = false, suspended = false, reason = reason, record = saved }
  end

  local opResult = type(commitRes.opResult) == "table" and commitRes.opResult or {}
  if opResult.suspended then
    self.frozenAccounts[params.accountKey] = {
      accountKey = params.accountKey,
      repairId = params.repairId,
      revocationId = params.revocationId,
      reason = opResult.suspendReason or "suspended_for_manual_ruling",
      frozenAtSeconds = nowSeconds,
    }
    local suspendedRec = assert(repair_ledger.transition_record(baseRecord, {
      toStatus = repair_ledger.STATUS.SUSPENDED_FOR_MANUAL_RULING,
      reason = opResult.suspendReason or "spent_or_disputed_revocation",
      actor = "asset_repair",
      nowSeconds = nowSeconds,
      profileRevision = commitRes.revision,
      suspendedTransactions = { params.revocationId },
      resolution = {
        code = repair_ledger.RESOLUTION_CODES.SUSPENDED_SPENT_DISPUTE,
        summary = "余额已消费或存在争议，已暂停受影响交易并保留现状交人工裁定",
        revocationId = params.revocationId,
      },
    }))
    local saved = self:_save_record(suspendedRec)
    return {
      ok = true,
      suspended = true,
      debited = false,
      involvesSpentBalance = opResult.involvesSpentBalance == true,
      diamondBalance = commitRes.profile.wallet.diamondBalance,
      profileRevision = commitRes.revision,
      profile = commitRes.profile,
      record = saved,
    }
  end

  local closedRec = assert(repair_ledger.transition_record(baseRecord, {
    toStatus = repair_ledger.STATUS.CLOSED,
    reason = "revocation_debited",
    actor = "asset_repair",
    nowSeconds = nowSeconds,
    profileRevision = commitRes.revision,
    resolution = {
      code = repair_ledger.RESOLUTION_CODES.REVOCATION_DEBITED,
      summary = "核实平台撤销结果且余额充足，已完成扣回并保留原记录",
      revocationId = params.revocationId,
      debitedDiamonds = revokedDiamonds,
    },
  }))
  local saved = self:_save_record(closedRec)
  return {
    ok = true,
    suspended = false,
    debited = true,
    involvesSpentBalance = false,
    diamondBalance = commitRes.profile.wallet.diamondBalance,
    profileRevision = commitRes.revision,
    profile = commitRes.profile,
    record = saved,
  }
end

---人工裁定挂起争议撤销：按 rulingId 严格幂等，裁定完成后解除冻结并结案。
---@param params table
---@return table
function RepairMethods:resolve_manual_ruling(params)
  assert(type(params) == "table", "params must be a table")
  local nowSeconds = is_finite_number(params.nowSeconds) and params.nowSeconds or 0
  if not is_non_empty_string(params.rulingId) then
    return { ok = false, reason = "invalid_ruling_id" }
  end
  if not is_non_empty_string(params.decidedBy) then
    return { ok = false, reason = "decided_by_required" }
  end
  if not is_non_empty_string(params.reason) then
    return { ok = false, reason = "ruling_reason_required" }
  end

  local existing = self.records[params.repairId]
  if not existing then
    return { ok = false, reason = "repair_record_not_found" }
  end
  if existing.status == repair_ledger.STATUS.CLOSED
    and type(existing.resolution) == "table"
    and existing.resolution.rulingId == params.rulingId then
    local latest = self.profileStore:read_account_profile({ accountKey = params.accountKey, nowSeconds = nowSeconds })
    return {
      ok = true,
      alreadyApplied = true,
      diamondBalance = latest.ok and latest.record and latest.record.wallet.diamondBalance or nil,
      profileRevision = latest.ok and latest.record and latest.record.revision or existing.profileRevision,
      record = repair_ledger.clone_record(existing),
    }
  end
  if existing.status ~= repair_ledger.STATUS.SUSPENDED_FOR_MANUAL_RULING then
    return { ok = false, reason = "record_not_suspended" }
  end

  local decision = params.decision
  if decision ~= "waive" and decision ~= "partial_debit" and decision ~= "full_debit" then
    return { ok = false, reason = "invalid_ruling_decision" }
  end
  local debitDiamonds = decision == "waive" and 0 or (params.debitDiamonds or 0)
  if not is_non_negative_integer(debitDiamonds) then
    return { ok = false, reason = "invalid_debit_diamonds" }
  end

  local opId = "repair:ruling:" .. params.rulingId
  local commitRes = run_serialized(self.profileStore, params.accountKey, params.entryId, opId, function()
    return self.profileStore:apply_account_mutation({
      accountKey = params.accountKey,
      entryId = params.entryId,
      opId = opId,
      opType = "asset_repair_manual_ruling",
      mutator = function(draft)
        draft.assetRepairRulings = type(draft.assetRepairRulings) == "table" and draft.assetRepairRulings or {}
        if draft.assetRepairRulings[params.rulingId] ~= nil then
          return false, "ruling_already_applied"
        end
        if debitDiamonds > draft.wallet.diamondBalance then
          return false, "insufficient_balance_for_ruling"
        end
        draft.wallet.diamondBalance = draft.wallet.diamondBalance - debitDiamonds
        draft.assetRepairRulings[params.rulingId] = {
          rulingId = params.rulingId,
          repairId = params.repairId,
          decision = decision,
          debitDiamonds = debitDiamonds,
          decidedBy = params.decidedBy,
          reason = params.reason,
          decidedAtSeconds = nowSeconds,
        }
        return true, {
          rulingId = params.rulingId,
          decision = decision,
          debitDiamonds = debitDiamonds,
          diamondBalance = draft.wallet.diamondBalance,
        }
      end,
    }, nowSeconds)
  end)

  if not commitRes.ok then
    return { ok = false, reason = extract_commit_fail_reason(commitRes, "ruling_failed") }
  end

  self.frozenAccounts[params.accountKey] = nil
  local resCode = decision == "waive"
    and repair_ledger.RESOLUTION_CODES.MANUAL_RULING_WAIVED
    or repair_ledger.RESOLUTION_CODES.MANUAL_RULING_ADJUSTED
  local closedRec = assert(repair_ledger.transition_record(existing, {
    toStatus = repair_ledger.STATUS.CLOSED,
    reason = "manual_ruling_" .. decision,
    actor = params.decidedBy,
    nowSeconds = nowSeconds,
    profileRevision = commitRes.revision,
    suspendedTransactions = {},
    resolution = {
      code = resCode,
      summary = params.reason,
      rulingId = params.rulingId,
      decision = decision,
      debitedDiamonds = debitDiamonds,
      decidedBy = params.decidedBy,
    },
  }))
  local saved = self:_save_record(closedRec)
  return {
    ok = true,
    alreadyApplied = commitRes.idempotentReplay == true,
    diamondBalance = commitRes.profile.wallet.diamondBalance,
    profileRevision = commitRes.revision,
    profile = commitRes.profile,
    record = saved,
  }
end

---额外一次性补偿发放：必须单列原因与一次性编号，按 compensationId 防重（换 repairId 仍只发一次）。
---@param params table
---@return table
function RepairMethods:grant_compensation(params)
  assert(type(params) == "table", "params must be a table")
  local nowSeconds = is_finite_number(params.nowSeconds) and params.nowSeconds or 0
  if not is_non_empty_string(params.compensationId) then
    return { ok = false, credited = false, reason = "compensation_id_required" }
  end
  if not is_non_empty_string(params.reason) then
    return { ok = false, credited = false, reason = "compensation_reason_required" }
  end
  local diamonds = params.diamonds or 0
  local beri = params.beri or 0
  if not is_non_negative_integer(diamonds) or not is_non_negative_integer(beri) or (diamonds == 0 and beri == 0) then
    return { ok = false, credited = false, reason = "invalid_compensation_amount" }
  end

  local baseRecord, createErr = repair_ledger.create_record({
    repairId = params.repairId,
    accountKey = params.accountKey,
    environment = params.environment or self.environment,
    anomalyType = repair_ledger.ANOMALY_TYPES.OVERGRANT_MISDEBIT_OR_REVOCATION,
    knownDelta = { diamonds = diamonds, beri = beri },
    compensationId = params.compensationId,
    compensationReason = params.reason,
    sourceChannel = repair_ledger.SOURCE_CHANNELS.ADMIN_RULING,
    nowSeconds = nowSeconds,
  })
  if not baseRecord then
    return { ok = false, credited = false, reason = createErr }
  end

  local opId = repair_ledger.make_compensation_op_id(params.compensationId)
  local commitRes = run_serialized(self.profileStore, params.accountKey, params.entryId, opId, function()
    return self.profileStore:apply_account_mutation({
      accountKey = params.accountKey,
      entryId = params.entryId,
      opId = opId,
      opType = "asset_repair_compensation",
      mutator = function(draft)
        draft.assetRepairCompensations = type(draft.assetRepairCompensations) == "table"
          and draft.assetRepairCompensations
          or {}
        if draft.assetRepairCompensations[params.compensationId] ~= nil then
          return false, "compensation_already_granted"
        end
        draft.wallet.diamondBalance = draft.wallet.diamondBalance + diamonds
        draft.wallet.beriBalance = draft.wallet.beriBalance + beri
        draft.assetRepairCompensations[params.compensationId] = {
          compensationId = params.compensationId,
          repairId = params.repairId,
          reason = params.reason,
          diamonds = diamonds,
          beri = beri,
          grantedAtSeconds = nowSeconds,
        }
        return true, {
          compensationId = params.compensationId,
          diamonds = diamonds,
          beri = beri,
          diamondBalance = draft.wallet.diamondBalance,
        }
      end,
    }, nowSeconds)
  end)

  if not commitRes.ok then
    if commitRes.reason == profile_schema.CANCEL_REASON.ABORTED_BY_MUTATOR
      and commitRes.detail == "compensation_already_granted" then
      local latest = self.profileStore:read_account_profile({ accountKey = params.accountKey, nowSeconds = nowSeconds })
      local latestProfile = latest.ok and latest.record or nil
      local closedDup = assert(repair_ledger.transition_record(baseRecord, {
        toStatus = repair_ledger.STATUS.CLOSED,
        reason = "compensation_already_granted",
        actor = "asset_repair",
        nowSeconds = nowSeconds,
        profileRevision = latestProfile and latestProfile.revision or 0,
        resolution = {
          code = repair_ledger.RESOLUTION_CODES.COMPENSATION_GRANTED,
          summary = "一次性补偿编号已发放，重放不重复入账",
          compensationId = params.compensationId,
          compensationDiamonds = 0,
        },
      }))
      return {
        ok = true,
        credited = false,
        alreadyGranted = true,
        diamondBalance = latestProfile and latestProfile.wallet.diamondBalance or nil,
        profileRevision = latestProfile and latestProfile.revision or nil,
        record = self:_save_record(closedDup),
      }
    end
    return { ok = false, credited = false, reason = extract_commit_fail_reason(commitRes, "compensation_failed") }
  end

  local isReplay = commitRes.idempotentReplay == true
  local closedRec = assert(repair_ledger.transition_record(baseRecord, {
    toStatus = repair_ledger.STATUS.CLOSED,
    reason = isReplay and "compensation_already_granted" or "compensation_granted",
    actor = "asset_repair",
    nowSeconds = nowSeconds,
    profileRevision = commitRes.revision,
    resolution = {
      code = repair_ledger.RESOLUTION_CODES.COMPENSATION_GRANTED,
      summary = params.reason,
      compensationId = params.compensationId,
      compensationDiamonds = isReplay and 0 or diamonds,
      compensationBeri = isReplay and 0 or beri,
    },
  }))
  return {
    ok = true,
    credited = not isReplay,
    alreadyGranted = isReplay,
    diamondBalance = commitRes.profile.wallet.diamondBalance,
    profileRevision = commitRes.revision,
    profile = commitRes.profile,
    record = self:_save_record(closedRec),
  }
end


local function find_matching_reconciliation_item(list, deathId)
  if type(list) ~= "table" then
    return nil
  end
  for index = 1, #list do
    local item = list[index]
    if type(item) == "table" and item.deathId == deathId then
      return item
    end
  end
  return nil
end

---阵亡、击沉与成长错位对账：按 ADR-0005 对读阵亡方与击沉方记录并按 hitOrder 核查结算唯一性。
---@param params table
---@return table
function RepairMethods:reconcile_death_mismatch(params)
  assert(type(params) == "table", "params must be a table")
  local nowSeconds = is_finite_number(params.nowSeconds) and params.nowSeconds or 0
  if not is_non_empty_string(params.deathId) then
    return { ok = false, consistent = false, reason = "invalid_death_id" }
  end

  local victimProfile = params.victimProfile
  if type(victimProfile) ~= "table" and is_non_empty_string(params.accountKey) then
    local readVictim = self.profileStore:read_account_profile({ accountKey = params.accountKey, nowSeconds = nowSeconds })
    victimProfile = readVictim.ok and readVictim.record or nil
  end
  if type(victimProfile) ~= "table" then
    return { ok = false, consistent = false, reason = "victim_profile_unavailable" }
  end

  local killerProfile = params.killerProfile
  if type(killerProfile) ~= "table" and is_non_empty_string(params.killerAccountKey) then
    local readKiller = self.profileStore:read_account_profile({
      accountKey = params.killerAccountKey,
      nowSeconds = nowSeconds,
    })
    killerProfile = readKiller.ok and readKiller.record or nil
  end

  local baseRecord, createErr = repair_ledger.create_record({
    repairId = params.repairId,
    accountKey = params.accountKey or victimProfile.accountKey,
    environment = params.environment or self.environment,
    anomalyType = repair_ledger.ANOMALY_TYPES.DEATH_KILL_OR_GROWTH_MISMATCH,
    deathId = params.deathId,
    profileRevision = victimProfile.revision or 0,
    sourceChannel = params.sourceChannel or repair_ledger.SOURCE_CHANNELS.MANUAL_AUDIT,
    nowSeconds = nowSeconds,
  })
  if not baseRecord then
    return { ok = false, consistent = false, reason = createErr }
  end

  local deathSettlementCount = 0
  local matchedDeath = nil
  for _, entry in ipairs(victimProfile.deathHistory or {}) do
    if type(entry) == "table" and entry.deathId == params.deathId then
      deathSettlementCount = deathSettlementCount + 1
      matchedDeath = matchedDeath or entry
    end
  end

  local discrepancies = {}
  if deathSettlementCount == 0 then
    discrepancies[#discrepancies + 1] = "missing_death_settlement"
  elseif deathSettlementCount > 1 then
    discrepancies[#discrepancies + 1] = "duplicate_death_settlement"
  end
  if type(victimProfile.pendingDeath) == "table" and victimProfile.pendingDeath.deathId == params.deathId then
    discrepancies[#discrepancies + 1] = "pending_death_not_cleared"
  end

  local outgoing = find_matching_reconciliation_item(
    victimProfile.reconciliation and victimProfile.reconciliation.outgoingDeaths,
    params.deathId
  )
  local incoming = killerProfile and find_matching_reconciliation_item(
    killerProfile.reconciliation and killerProfile.reconciliation.incomingKills,
    params.deathId
  ) or nil

  if outgoing and killerProfile then
    if not incoming then
      discrepancies[#discrepancies + 1] = "missing_killer_credit"
    elseif incoming.status ~= kill_settlement.INCOMING.CREDITED then
      discrepancies[#discrepancies + 1] = "killer_credit_not_settled"
    elseif outgoing.hitOrder ~= nil and incoming.hitOrder ~= nil and outgoing.hitOrder ~= incoming.hitOrder then
      discrepancies[#discrepancies + 1] = "hit_order_mismatch"
    end
  end

  local consistent = #discrepancies == 0 and deathSettlementCount == 1
  local targetStatus = consistent and repair_ledger.STATUS.CLOSED or repair_ledger.STATUS.PENDING_VERIFICATION
  local nextRec = assert(repair_ledger.transition_record(baseRecord, {
    toStatus = targetStatus,
    reason = consistent and "death_reconciled" or discrepancies[1],
    actor = "asset_repair",
    nowSeconds = nowSeconds,
    profileRevision = victimProfile.revision or 0,
    resolution = consistent and {
      code = repair_ledger.RESOLUTION_CODES.DEATH_RECONCILED,
      summary = "阵亡方与击沉方记录一致且原阵亡仅结算一次",
      deathId = params.deathId,
      settlementMode = matchedDeath and matchedDeath.settlementMode or nil,
      spentReviveCount = matchedDeath and matchedDeath.spentReviveCount or 0,
    } or {
      code = repair_ledger.RESOLUTION_CODES.HELD_PENDING_VERIFICATION,
      summary = "双档对账发现阵亡或击沉收益差额，已留待核对",
      deathId = params.deathId,
      discrepancies = profile_schema.deep_copy(discrepancies),
    },
  }))

  return {
    ok = true,
    consistent = consistent,
    deathSettlementCount = deathSettlementCount,
    settlementMode = matchedDeath and matchedDeath.settlementMode or nil,
    discrepancies = discrepancies,
    record = self:_save_record(nextRec),
  }
end

local function apply_backup_baseline(draft, normalizedBackup)
  draft.wallet = profile_schema.deep_copy(normalizedBackup.wallet)
  draft.growth = profile_schema.deep_copy(normalizedBackup.growth)
  draft.equipment = profile_schema.deep_copy(normalizedBackup.equipment)
  draft.reviveCounts = profile_schema.deep_copy(normalizedBackup.reviveCounts)
  draft.entitlements = profile_schema.deep_copy(normalizedBackup.entitlements)
  draft.deathHistory = profile_schema.deep_copy(normalizedBackup.deathHistory)
  draft.reconciliation = profile_schema.deep_copy(normalizedBackup.reconciliation)
  draft.pendingDeath = profile_schema.deep_copy(normalizedBackup.pendingDeath)
  draft.revivalSpawn = profile_schema.deep_copy(normalizedBackup.revivalSpawn)
  if type(normalizedBackup.statistics) == "table" then
    draft.statistics = profile_schema.deep_copy(normalizedBackup.statistics)
  end
end

local function apply_confirmed_late_deliveries(draft, envCatalog, deliveries, nowSeconds)
  local appliedCount = 0
  for index = 1, #(deliveries or {}) do
    local entry = deliveries[index]
    if type(entry) == "table" and is_non_empty_string(entry.deliveryId) then
      local businessId = entry.businessId or catalog.BUSINESS_IDS.DIAMOND_100
      local item = catalog.find_by_business_id(envCatalog, businessId)
      if item then
        local units = is_positive_integer(entry.units) and entry.units or 1
        local res = diamond_ledger.apply_unique_delivery(draft, item, {
          deliveryId = entry.deliveryId,
          units = units,
          commodityVersion = entry.commodityVersion,
        }, entry.sourceKey, nowSeconds)
        if res.applied then
          appliedCount = appliedCount + 1
        end
      end
    end
  end
  return appliedCount
end

local function apply_confirmed_post_backup_spends(draft, spends, nowSeconds)
  draft.assetRepairSpends = type(draft.assetRepairSpends) == "table" and draft.assetRepairSpends or {}
  local appliedCount = 0
  for index = 1, #(spends or {}) do
    local spend = spends[index]
    if type(spend) == "table" and is_non_empty_string(spend.spendId)
      and draft.assetRepairSpends[spend.spendId] == nil then
      local amount = is_non_negative_integer(spend.diamonds) and spend.diamonds or 0
      if amount > 0 and draft.wallet.diamondBalance >= amount then
        draft.wallet.diamondBalance = draft.wallet.diamondBalance - amount
        draft.assetRepairSpends[spend.spendId] = {
          spendId = spend.spendId,
          diamonds = amount,
          reason = spend.reason or "confirmed_post_backup_spend",
          appliedAtSeconds = nowSeconds,
        }
        appliedCount = appliedCount + 1
      elseif amount > 0 then
        local vid = "spend_shortfall:" .. spend.spendId
        if not has_pending_verification_id(draft.entitlements.pendingVerifications, vid) then
          draft.entitlements.pendingVerifications[#draft.entitlements.pendingVerifications + 1] = {
            verificationId = vid,
            businessId = catalog.BUSINESS_IDS.DIAMOND_100,
            status = "pending_verification",
            reason = "post_backup_spend_exceeds_restored_balance",
            createdAtSeconds = nowSeconds,
            resolved = false,
          }
        end
      end
    end
  end
  return appliedCount
end

local function apply_permanent_entitlements(draft, permanent)
  if type(permanent) ~= "table" then
    return
  end
  if permanent.autoAimOwned == true then
    draft.entitlements.autoAimOwned = true
  end
  if type(permanent.packs) == "table" then
    for packId, pack in pairs(permanent.packs) do
      if type(pack) == "table" then
        draft.entitlements.packs[packId] = profile_schema.deep_copy(pack)
      end
    end
  end
  if type(permanent.skins) == "table" then
    for skinId, skin in pairs(permanent.skins) do
      if type(skin) == "table" then
        draft.entitlements.skins[skinId] = profile_schema.deep_copy(skin)
      end
    end
  end
end

local function append_suspect_verifications(draft, suspectItems, nowSeconds)
  for index = 1, #(suspectItems or {}) do
    local suspect = suspectItems[index]
    if type(suspect) == "table" and is_non_empty_string(suspect.verificationId)
      and not has_pending_verification_id(draft.entitlements.pendingVerifications, suspect.verificationId) then
      draft.entitlements.pendingVerifications[#draft.entitlements.pendingVerifications + 1] = {
        verificationId = suspect.verificationId,
        businessId = suspect.businessId or catalog.BUSINESS_IDS.DIAMOND_100,
        status = "pending_verification",
        statusLabel = diamond_ledger.PENDING_STATUS_LABEL,
        reason = suspect.reason or "suspect_during_profile_recovery",
        createdAtSeconds = nowSeconds,
        resolved = false,
      }
    end
  end
end

local function build_rebuilt_history_stats(profile, remoteMaxBoardRevision)
  local history = type(profile.statistics) == "table" and profile.statistics.history or nil
  local kills = history and history.kills or 0
  local deaths = history and history.deaths or 0
  local maxBounty = history and history.maxBounty or 0
  local totalBounty = history and history.bountyEarned or 0
  local targetRevision = math.max(tonumber(remoteMaxBoardRevision) or 0, profile.revision or 1) + 1

  return history_rank_schema.new_history_stats({
    revision = targetRevision,
    totalKills = kills,
    totalDeaths = deaths,
    maxBounty = maxBounty,
    totalBounty = totalBounty,
    dirtyBoards = {
      [history_rank_schema.BOARD_IDS.MAX_BOUNTY] = true,
      [history_rank_schema.BOARD_IDS.NET_KILLS] = true,
      [history_rank_schema.BOARD_IDS.TOTAL_BOUNTY] = true,
    },
    boardRevisions = {
      [history_rank_schema.BOARD_IDS.MAX_BOUNTY] = targetRevision,
      [history_rank_schema.BOARD_IDS.NET_KILLS] = targetRevision,
      [history_rank_schema.BOARD_IDS.TOTAL_BOUNTY] = targetRevision,
    },
  })
end

---主档损坏恢复与历史三榜重建：保留晚到有效收益、消费与永久权益，存疑项留待核对，重建历史榜允许净击杀下降为负。
---@param params table
---@return table
function RepairMethods:recover_corrupted_profile_and_rebuild_ranks(params)
  assert(type(params) == "table", "params must be a table")
  local nowSeconds = is_finite_number(params.nowSeconds) and params.nowSeconds or 0
  local normalizedBackup, backupErr = profile_schema.upgrade_profile(params.backupProfile)
  if not normalizedBackup then
    return { ok = false, reason = backupErr or "invalid_backup_profile" }
  end

  local baseRecord, createErr = repair_ledger.create_record({
    repairId = params.repairId,
    accountKey = params.accountKey,
    environment = params.environment or self.environment,
    anomalyType = repair_ledger.ANOMALY_TYPES.PROFILE_CORRUPTION_OR_STALE_RANK,
    profileRevision = normalizedBackup.revision or 0,
    sourceChannel = params.sourceChannel or repair_ledger.SOURCE_CHANNELS.ADMIN_RULING,
    nowSeconds = nowSeconds,
  })
  if not baseRecord then
    return { ok = false, reason = createErr }
  end

  local opId = "repair:recover:" .. params.repairId
  local commitRes = run_serialized(self.profileStore, params.accountKey, params.entryId, opId, function()
    return self.profileStore:apply_account_mutation({
      accountKey = params.accountKey,
      entryId = params.entryId,
      opId = opId,
      opType = "asset_repair_profile_recovery",
      mutator = function(draft)
        apply_backup_baseline(draft, normalizedBackup)
        local lateApplied = apply_confirmed_late_deliveries(
          draft,
          self.envCatalog,
          params.confirmedLateDeliveries,
          nowSeconds
        )
        local spendApplied = apply_confirmed_post_backup_spends(
          draft,
          params.confirmedPostBackupSpends,
          nowSeconds
        )
        apply_permanent_entitlements(draft, params.confirmedPermanentEntitlements)
        append_suspect_verifications(draft, params.suspectItems, nowSeconds)

        if type(params.confirmedHistoryStats) == "table" then
          local h = params.confirmedHistoryStats
          draft.statistics = {
            entry = { kills = 0, deaths = 0, bestStreak = 0, maxBounty = 0, bountyEarned = 0 },
            history = {
              kills = math.max(0, math.floor(tonumber(h.kills) or 0)),
              deaths = math.max(0, math.floor(tonumber(h.deaths) or 0)),
              bestStreak = math.max(0, math.floor(tonumber(h.bestStreak) or 0)),
              maxBounty = math.max(0, math.floor(tonumber(h.maxBounty) or 0)),
              bountyEarned = math.max(0, math.floor(tonumber(h.bountyEarned) or 0)),
            },
          }
        elseif type(draft.statistics) ~= "table" then
          kill_settlement.restore_statistics(draft, profile_schema.make_event_op_id)
        end

        return true, {
          lateDeliveriesApplied = lateApplied,
          spendsApplied = spendApplied,
          diamondBalance = draft.wallet.diamondBalance,
        }
      end,
    }, nowSeconds)
  end)

  if not commitRes.ok then
    return {
      ok = false,
      reason = extract_commit_fail_reason(commitRes, "profile_recovery_failed"),
      record = self:_save_record(baseRecord),
    }
  end

  local rankSummary = nil
  local rankSync = params.historyRankSync or self.historyRankSync
  if type(rankSync) == "table" and type(rankSync.on_player_reenter) == "function" then
    local rebuiltStats = build_rebuilt_history_stats(commitRes.profile, params.remoteMaxBoardRevision)
    rankSummary = rankSync:on_player_reenter(params.accountKey, rebuiltStats, nowSeconds)
  end

  self.frozenAccounts[params.accountKey] = nil
  local closedRec = assert(repair_ledger.transition_record(baseRecord, {
    toStatus = repair_ledger.STATUS.CLOSED,
    reason = "profile_restored_and_ranks_rebuilt",
    actor = "asset_repair",
    nowSeconds = nowSeconds,
    profileRevision = commitRes.revision,
    resolution = {
      code = repair_ledger.RESOLUTION_CODES.PROFILE_RESTORED_AND_RANKS_REBUILT,
      summary = "主档已自历史备份与确认凭据恢复，历史三榜按已确认主档重建",
      diamondBalance = commitRes.profile.wallet.diamondBalance,
      rebuiltRankSummary = rankSummary,
    },
  }))

  return {
    ok = true,
    profile = commitRes.profile,
    profileRevision = commitRes.revision,
    rankSummary = rankSummary,
    record = self:_save_record(closedRec),
  }
end

---将七日签到奖励通过主档串行队列原子写入账号钱包，并复用 activity_ledger 按北京时间自然日防重领。
---@param params table
---@return table
function RepairMethods:claim_sign_in_into_profile(params)
  assert(type(params) == "table", "params must be a table")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(is_non_empty_string(params.entryId), "entryId required")
  local nowSeconds = is_finite_number(params.nowSeconds) and params.nowSeconds or 0
  local serverTimeSeconds = is_finite_number(params.serverTimeSeconds) and params.serverTimeSeconds or nowSeconds
  local opId = is_non_empty_string(params.opId)
    and params.opId
    or ("activity:sign_in:" .. tostring(math.floor(serverTimeSeconds)))

  local commitRes = run_serialized(self.profileStore, params.accountKey, params.entryId, opId, function()
    return self.profileStore:apply_account_mutation({
      accountKey = params.accountKey,
      entryId = params.entryId,
      opId = opId,
      opType = "activity_sign_in_credit",
      mutator = function(draft)
        local nextActivities, claimRes = activity_ledger.claim_sign_in(draft.activities, {
          serverTimeSeconds = serverTimeSeconds,
        })
        if not claimRes.ok or not claimRes.mutated then
          return false, claimRes.reason or "already_claimed_today"
        end
        draft.activities = nextActivities
        draft.wallet.diamondBalance = draft.wallet.diamondBalance + claimRes.grantedDiamonds
        return true, {
          dayNumber = claimRes.dayNumber,
          dayKey = claimRes.dayKey,
          grantedDiamonds = claimRes.grantedDiamonds,
          claimedDays = claimRes.claimedDays,
          diamondBalance = draft.wallet.diamondBalance,
        }
      end,
    }, nowSeconds)
  end)

  if not commitRes.ok then
    if commitRes.reason == profile_schema.CANCEL_REASON.ABORTED_BY_MUTATOR
      and (commitRes.detail == "already_claimed_today" or commitRes.detail == "sign_in_completed") then
      local latest = self.profileStore:read_account_profile({
        accountKey = params.accountKey,
        nowSeconds = nowSeconds,
      })
      local latestProfile = latest.ok and latest.record or nil
      return {
        ok = true,
        claimed = false,
        alreadyClaimed = true,
        grantedDiamonds = 0,
        reason = commitRes.detail,
        diamondBalance = latestProfile and latestProfile.wallet.diamondBalance or nil,
        claimedDays = latestProfile and latestProfile.activities and latestProfile.activities.signIn.claimedDays or nil,
        profileRevision = latestProfile and latestProfile.revision or nil,
        profile = latestProfile,
      }
    end
    return {
      ok = false,
      claimed = false,
      alreadyClaimed = false,
      grantedDiamonds = 0,
      reason = extract_commit_fail_reason(commitRes, "sign_in_failed"),
    }
  end

  local isReplay = commitRes.idempotentReplay == true
  local opResult = type(commitRes.opResult) == "table" and commitRes.opResult or {}
  return {
    ok = true,
    claimed = not isReplay,
    alreadyClaimed = isReplay,
    grantedDiamonds = isReplay and 0 or (opResult.grantedDiamonds or 0),
    claimedDays = opResult.claimedDays or (commitRes.profile.activities and commitRes.profile.activities.signIn.claimedDays),
    diamondBalance = commitRes.profile.wallet.diamondBalance,
    profileRevision = commitRes.revision,
    profile = commitRes.profile,
  }
end

return asset_repair
