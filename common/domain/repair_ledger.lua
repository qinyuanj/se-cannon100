-- 异常资产修复单条台账、凭据可信度判别、状态机跃迁与单账号试算（L1 共享领域层，纯 Lua，零引擎依赖）。
-- 不变式：单条台账只跟踪单个问题且不可变输出；禁止将支付截图、客户端成功提示、随机编号或可变库存视作交付证明；
-- 原始交付去重主键与修复单号彻底解耦；额外补偿强制要求一次性编号与单列原因；终态不可逆改写。
local catalog = require("common.core.catalog")
local history_schema = require("common.domain.history_rank_schema")

local MAX_SAFE_INTEGER = history_schema.MAX_SAFE_INTEGER

local ANOMALY_TYPES = {
  PAYMENT_UNKNOWN_OR_DUPLICATE = "payment_unknown_or_duplicate",
  OVERGRANT_MISDEBIT_OR_REVOCATION = "overgrant_misdebit_or_revocation",
  DEATH_KILL_OR_GROWTH_MISMATCH = "death_kill_or_growth_mismatch",
  PROFILE_CORRUPTION_OR_STALE_RANK = "profile_corruption_or_stale_rank",
}

local VALID_ANOMALY_TYPES = {
  [ANOMALY_TYPES.PAYMENT_UNKNOWN_OR_DUPLICATE] = true,
  [ANOMALY_TYPES.OVERGRANT_MISDEBIT_OR_REVOCATION] = true,
  [ANOMALY_TYPES.DEATH_KILL_OR_GROWTH_MISMATCH] = true,
  [ANOMALY_TYPES.PROFILE_CORRUPTION_OR_STALE_RANK] = true,
}

local STATUS = {
  OPEN = "open",
  PENDING_VERIFICATION = "pending_verification",
  SUSPENDED_FOR_MANUAL_RULING = "suspended_for_manual_ruling",
  OFFLINE_QUEUED = "offline_queued",
  READY_TO_APPLY = "ready_to_apply",
  CLOSED = "closed",
  REJECTED = "rejected",
}

local VALID_STATUS = {
  [STATUS.OPEN] = true,
  [STATUS.PENDING_VERIFICATION] = true,
  [STATUS.SUSPENDED_FOR_MANUAL_RULING] = true,
  [STATUS.OFFLINE_QUEUED] = true,
  [STATUS.READY_TO_APPLY] = true,
  [STATUS.CLOSED] = true,
  [STATUS.REJECTED] = true,
}

local ALLOWED_TRANSITIONS = {
  [STATUS.OPEN] = {
    [STATUS.PENDING_VERIFICATION] = true,
    [STATUS.SUSPENDED_FOR_MANUAL_RULING] = true,
    [STATUS.OFFLINE_QUEUED] = true,
    [STATUS.READY_TO_APPLY] = true,
    [STATUS.CLOSED] = true,
    [STATUS.REJECTED] = true,
  },
  [STATUS.PENDING_VERIFICATION] = {
    [STATUS.READY_TO_APPLY] = true,
    [STATUS.SUSPENDED_FOR_MANUAL_RULING] = true,
    [STATUS.OFFLINE_QUEUED] = true,
    [STATUS.CLOSED] = true,
    [STATUS.REJECTED] = true,
  },
  [STATUS.OFFLINE_QUEUED] = {
    [STATUS.OPEN] = true,
    [STATUS.PENDING_VERIFICATION] = true,
    [STATUS.SUSPENDED_FOR_MANUAL_RULING] = true,
    [STATUS.READY_TO_APPLY] = true,
    [STATUS.CLOSED] = true,
    [STATUS.REJECTED] = true,
  },
  [STATUS.SUSPENDED_FOR_MANUAL_RULING] = {
    [STATUS.READY_TO_APPLY] = true,
    [STATUS.CLOSED] = true,
    [STATUS.REJECTED] = true,
  },
  [STATUS.READY_TO_APPLY] = {
    [STATUS.PENDING_VERIFICATION] = true,
    [STATUS.SUSPENDED_FOR_MANUAL_RULING] = true,
    [STATUS.OFFLINE_QUEUED] = true,
    [STATUS.CLOSED] = true,
    [STATUS.REJECTED] = true,
  },
  [STATUS.CLOSED] = {},
  [STATUS.REJECTED] = {},
}

local EVIDENCE_KINDS = {
  PLATFORM_DELIVERY_ID = "platform_delivery_id",
  PLATFORM_CONFIRMATION = "platform_confirmation",
  TRUSTED_MANUAL_CREDENTIAL = "trusted_manual_credential",
  PLATFORM_REVOCATION_RESULT = "platform_revocation_result",
  MONOTONIC_CUMULATIVE_COUNT = "monotonic_cumulative_count",
  SCREENSHOT = "screenshot",
  CLIENT_PROMPT = "client_prompt",
  CLIENT_TOAST = "client_toast",
  RANDOM_ID = "random_id",
  SYNTHETIC_ORDER_ID = "synthetic_order_id",
  MUTABLE_INVENTORY_ONLY = "mutable_inventory_only",
}

local TRUSTED_DELIVERY_EVIDENCE_KINDS = {
  [EVIDENCE_KINDS.PLATFORM_DELIVERY_ID] = true,
  [EVIDENCE_KINDS.PLATFORM_CONFIRMATION] = true,
  [EVIDENCE_KINDS.TRUSTED_MANUAL_CREDENTIAL] = true,
}

local UNTRUSTED_EVIDENCE_REASONS = {
  [EVIDENCE_KINDS.SCREENSHOT] = "untrusted_evidence_screenshot",
  [EVIDENCE_KINDS.CLIENT_PROMPT] = "untrusted_evidence_client_prompt",
  [EVIDENCE_KINDS.CLIENT_TOAST] = "untrusted_evidence_client_toast",
  [EVIDENCE_KINDS.RANDOM_ID] = "untrusted_evidence_random_id",
  [EVIDENCE_KINDS.SYNTHETIC_ORDER_ID] = "untrusted_evidence_synthetic_order_id",
  [EVIDENCE_KINDS.MUTABLE_INVENTORY_ONLY] = "mutable_inventory_only_pending",
}

local SOURCE_CHANNELS = {
  AUTO_RECOVER = "auto_recover",
  MANUAL_AUDIT = "manual_audit",
  LATE_NOTIFY = "late_notify",
  OFFLINE_TODO_FLUSH = "offline_todo_flush",
  ADMIN_RULING = "admin_ruling",
}

local RESOLUTION_CODES = {
  CREDITED_BY_ORIGINAL_DELIVERY = "credited_by_original_delivery",
  ALREADY_CREDITED_DISPLAY_RESTORED = "already_credited_display_restored",
  HELD_PENDING_VERIFICATION = "held_pending_verification",
  SUSPENDED_SPENT_DISPUTE = "suspended_spent_dispute",
  REVOCATION_DEBITED = "revocation_debited",
  MANUAL_RULING_WAIVED = "manual_ruling_waived",
  MANUAL_RULING_ADJUSTED = "manual_ruling_adjusted",
  COMPENSATION_GRANTED = "compensation_granted",
  DEATH_RECONCILED = "death_reconciled",
  PROFILE_RESTORED_AND_RANKS_REBUILT = "profile_restored_and_ranks_rebuilt",
  DEFERRED_OFFLINE_TODO = "deferred_offline_todo",
  REJECTED_UNTRUSTED_EVIDENCE = "rejected_untrusted_evidence",
}

local DELTA_FIELDS = { "diamonds", "beri", "units", "reviveNow", "reviveSafe" }

local repair_ledger = {
  MAX_SAFE_INTEGER = MAX_SAFE_INTEGER,
  ANOMALY_TYPES = ANOMALY_TYPES,
  STATUS = STATUS,
  EVIDENCE_KINDS = EVIDENCE_KINDS,
  SOURCE_CHANNELS = SOURCE_CHANNELS,
  RESOLUTION_CODES = RESOLUTION_CODES,
}

local function is_non_empty_string(value)
  return type(value) == "string" and #value > 0
end

local function is_finite_number(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
end

local function is_valid_integer(value)
  return history_schema.is_valid_integer(value)
end

local function is_non_negative_integer(value)
  return is_valid_integer(value) and value >= 0
end

local function deep_copy(value)
  if type(value) ~= "table" then
    return value
  end
  local copy = {}
  for k, v in pairs(value) do
    copy[deep_copy(k)] = deep_copy(v)
  end
  return copy
end

local function copy_string_array(list)
  local out = {}
  if type(list) ~= "table" then
    return out
  end
  for i = 1, #list do
    if is_non_empty_string(list[i]) then
      out[#out + 1] = list[i]
    end
  end
  return out
end

local function normalize_known_delta(raw)
  local out = {
    diamonds = 0,
    beri = 0,
    units = 0,
    reviveNow = 0,
    reviveSafe = 0,
  }
  if raw == nil then
    return out, nil
  end
  if type(raw) ~= "table" then
    return nil, "invalid_known_delta"
  end
  for _, field in ipairs(DELTA_FIELDS) do
    local val = raw[field]
    if val ~= nil then
      if not is_valid_integer(val) then
        return nil, "invalid_known_delta"
      end
      out[field] = math.floor(val)
    end
  end
  return out, nil
end

---生成与修复单号彻底解耦的原始交付去重主键。
---@param businessId string
---@param originalDeliveryId string
---@return string
function repair_ledger.make_delivery_dedup_key(businessId, originalDeliveryId)
  assert(is_non_empty_string(businessId), "businessId required")
  assert(is_non_empty_string(originalDeliveryId), "originalDeliveryId required")
  return businessId .. ":dlv:" .. originalDeliveryId
end

---生成一次性额外补偿的幂等操作编号。
---@param compensationId string
---@return string
function repair_ledger.make_compensation_op_id(compensationId)
  assert(is_non_empty_string(compensationId), "compensationId required")
  return "repair:compensation:" .. compensationId
end

---判别支付/补发凭据是否可信；严格拦截截图、客户端成功提示、随机/拼凑编号与仅可变库存。
---@param evidence any
---@param fallbackDeliveryId? string
---@return table
function repair_ledger.evaluate_delivery_evidence(evidence, fallbackDeliveryId)
  if type(evidence) ~= "table" then
    return {
      trusted = false,
      outcome = "pending_verification",
      reason = "missing_evidence",
    }
  end

  local kind = evidence.kind
  if not is_non_empty_string(kind) then
    return {
      trusted = false,
      outcome = "pending_verification",
      reason = "missing_evidence_kind",
    }
  end

  local untrustedReason = UNTRUSTED_EVIDENCE_REASONS[kind]
  if untrustedReason then
    return {
      trusted = false,
      outcome = "pending_verification",
      reason = untrustedReason,
      evidenceKind = kind,
    }
  end

  if evidence.isRandom == true or evidence.synthetic == true then
    return {
      trusted = false,
      outcome = "pending_verification",
      reason = "untrusted_evidence_random_id",
      evidenceKind = kind,
    }
  end

  if not TRUSTED_DELIVERY_EVIDENCE_KINDS[kind] then
    return {
      trusted = false,
      outcome = "pending_verification",
      reason = "unsupported_evidence_kind",
      evidenceKind = kind,
    }
  end

  local deliveryId = is_non_empty_string(evidence.deliveryId) and evidence.deliveryId
    or (is_non_empty_string(evidence.originalDeliveryId) and evidence.originalDeliveryId)
    or (is_non_empty_string(fallbackDeliveryId) and fallbackDeliveryId)
    or nil

  if not deliveryId then
    return {
      trusted = false,
      outcome = "pending_verification",
      reason = "missing_original_delivery_id",
      evidenceKind = kind,
    }
  end

  return {
    trusted = true,
    outcome = "trusted",
    reason = "trusted_original_delivery",
    evidenceKind = kind,
    originalDeliveryId = deliveryId,
  }
end

local function validate_compensation_requirements(record, transition)
  local resolution = transition.resolution
  if type(resolution) ~= "table" then
    return true, nil
  end
  local compDiamonds = resolution.compensationDiamonds or 0
  local compBeri = resolution.compensationBeri or 0
  if not is_non_negative_integer(compDiamonds) or not is_non_negative_integer(compBeri) then
    return false, "invalid_compensation_amount"
  end
  if compDiamonds > 0 or compBeri > 0 then
    local compId = transition.compensationId or record.compensationId
    local compReason = transition.compensationReason or record.compensationReason
    if not is_non_empty_string(compId) then
      return false, "compensation_id_required"
    end
    if not is_non_empty_string(compReason) then
      return false, "compensation_reason_required"
    end
  end
  return true, nil
end

---创建单条异常资产修复台账记录（纯函数，返回新表，不修改入参）。
---@param params table
---@return table?, string?
function repair_ledger.create_record(params)
  if type(params) ~= "table" then
    return nil, "invalid_params"
  end
  if not is_non_empty_string(params.repairId) then
    return nil, "invalid_repair_id"
  end
  if not is_non_empty_string(params.accountKey) then
    return nil, "invalid_account_key"
  end
  if not is_non_empty_string(params.environment) then
    return nil, "invalid_environment"
  end
  if not VALID_ANOMALY_TYPES[params.anomalyType] then
    return nil, "invalid_anomaly_type"
  end
  if params.businessId ~= nil and not catalog.is_valid_business_id(params.businessId) then
    return nil, "invalid_business_id"
  end

  local nowSeconds = params.nowSeconds
  if not is_finite_number(nowSeconds) or nowSeconds < 0 then
    return nil, "invalid_timestamp"
  end

  local profileRevision = params.profileRevision == nil and 0 or params.profileRevision
  if not is_non_negative_integer(profileRevision) then
    return nil, "invalid_profile_revision"
  end

  local knownDelta, deltaErr = normalize_known_delta(params.knownDelta)
  if not knownDelta then
    return nil, deltaErr
  end

  local initialStatus = params.status or STATUS.OPEN
  if not VALID_STATUS[initialStatus] then
    return nil, "invalid_status"
  end

  local record = {
    repairId = params.repairId,
    accountKey = params.accountKey,
    environment = params.environment,
    anomalyType = params.anomalyType,
    businessId = params.businessId,
    originalDeliveryId = is_non_empty_string(params.originalDeliveryId) and params.originalDeliveryId or nil,
    deathId = is_non_empty_string(params.deathId) and params.deathId or nil,
    profileRevision = math.floor(profileRevision),
    knownDelta = knownDelta,
    status = initialStatus,
    resolution = type(params.resolution) == "table" and deep_copy(params.resolution) or nil,
    sourceChannel = is_non_empty_string(params.sourceChannel) and params.sourceChannel or SOURCE_CHANNELS.MANUAL_AUDIT,
    evidence = type(params.evidence) == "table" and deep_copy(params.evidence) or nil,
    compensationId = is_non_empty_string(params.compensationId) and params.compensationId or nil,
    compensationReason = is_non_empty_string(params.compensationReason) and params.compensationReason or nil,
    suspendedTransactions = copy_string_array(params.suspendedTransactions),
    createdAtSeconds = nowSeconds,
    updatedAtSeconds = nowSeconds,
    auditTrail = {
      {
        fromStatus = nil,
        toStatus = initialStatus,
        reason = is_non_empty_string(params.reason) and params.reason or "created",
        actor = is_non_empty_string(params.actor) and params.actor or "system",
        atSeconds = nowSeconds,
      },
    },
  }

  return record, nil
end

---深拷贝单条修复台账记录。
---@param record table
---@return table?
function repair_ledger.clone_record(record)
  if type(record) ~= "table" then
    return nil
  end
  return deep_copy(record)
end

---校验修复台账记录结构与字段合法性。
---@param record any
---@return boolean, string?
function repair_ledger.validate_record(record)
  if type(record) ~= "table" then
    return false, "invalid_record"
  end
  if not is_non_empty_string(record.repairId) then
    return false, "invalid_repair_id"
  end
  if not is_non_empty_string(record.accountKey) then
    return false, "invalid_account_key"
  end
  if not is_non_empty_string(record.environment) then
    return false, "invalid_environment"
  end
  if not VALID_ANOMALY_TYPES[record.anomalyType] then
    return false, "invalid_anomaly_type"
  end
  if not VALID_STATUS[record.status] then
    return false, "invalid_status"
  end
  if record.businessId ~= nil and not catalog.is_valid_business_id(record.businessId) then
    return false, "invalid_business_id"
  end
  if not is_non_negative_integer(record.profileRevision) then
    return false, "invalid_profile_revision"
  end
  if not is_finite_number(record.createdAtSeconds) or not is_finite_number(record.updatedAtSeconds) then
    return false, "invalid_timestamp"
  end
  local deltaOk, deltaErr = normalize_known_delta(record.knownDelta)
  if not deltaOk then
    return false, deltaErr
  end
  if type(record.auditTrail) ~= "table" or #record.auditTrail < 1 then
    return false, "invalid_audit_trail"
  end
  return true, nil
end

---检查状态机是否允许从 fromStatus 跃迁至 toStatus。
---@param fromStatus string
---@param toStatus string
---@return boolean
function repair_ledger.can_transition(fromStatus, toStatus)
  local targets = ALLOWED_TRANSITIONS[fromStatus]
  return type(targets) == "table" and targets[toStatus] == true
end

---执行不可变状态机跃迁；非法跃迁、缺失补偿凭据或无平台结果强制扣回一律拒绝。
---@param record table
---@param transition table
---@return table?, string?
function repair_ledger.transition_record(record, transition)
  local valid, validErr = repair_ledger.validate_record(record)
  if not valid then
    return nil, validErr
  end
  if type(transition) ~= "table" or not VALID_STATUS[transition.toStatus] then
    return nil, "invalid_target_status"
  end
  if not repair_ledger.can_transition(record.status, transition.toStatus) then
    return nil, "illegal_status_transition"
  end

  local nowSeconds = transition.nowSeconds
  if not is_finite_number(nowSeconds) or nowSeconds < record.updatedAtSeconds then
    return nil, "invalid_timestamp"
  end

  local compOk, compErr = validate_compensation_requirements(record, transition)
  if not compOk then
    return nil, compErr
  end

  if transition.toStatus == STATUS.CLOSED and type(transition.resolution) ~= "table" then
    return nil, "resolution_required_for_close"
  end

  local nextRecord = deep_copy(record)
  nextRecord.status = transition.toStatus
  nextRecord.updatedAtSeconds = nowSeconds
  if is_non_negative_integer(transition.profileRevision) then
    nextRecord.profileRevision = math.floor(transition.profileRevision)
  end
  if is_non_empty_string(transition.originalDeliveryId) then
    nextRecord.originalDeliveryId = transition.originalDeliveryId
  end
  if is_non_empty_string(transition.compensationId) then
    nextRecord.compensationId = transition.compensationId
  end
  if is_non_empty_string(transition.compensationReason) then
    nextRecord.compensationReason = transition.compensationReason
  end
  if type(transition.evidence) == "table" then
    nextRecord.evidence = deep_copy(transition.evidence)
  end
  if type(transition.suspendedTransactions) == "table" then
    nextRecord.suspendedTransactions = copy_string_array(transition.suspendedTransactions)
  end
  if type(transition.resolution) == "table" then
    nextRecord.resolution = deep_copy(transition.resolution)
  end

  nextRecord.auditTrail[#nextRecord.auditTrail + 1] = {
    fromStatus = record.status,
    toStatus = transition.toStatus,
    reason = is_non_empty_string(transition.reason) and transition.reason or "state_transition",
    actor = is_non_empty_string(transition.actor) and transition.actor or "system",
    atSeconds = nowSeconds,
  }
  return nextRecord, nil
end

---人工改余额、扣回或批量修复前的单账号纯试算（零副作用，不修改入参主档）。
---@param profile table
---@param plan table
---@return table
function repair_ledger.preview_manual_adjustment(profile, plan)
  if type(profile) ~= "table" or type(profile.wallet) ~= "table" then
    return { ok = false, canAutoApply = false, reason = "invalid_profile" }
  end
  if type(plan) ~= "table" or not is_non_empty_string(plan.accountKey) then
    return { ok = false, canAutoApply = false, reason = "invalid_plan" }
  end
  if profile.accountKey ~= plan.accountKey then
    return { ok = false, canAutoApply = false, reason = "account_key_mismatch" }
  end
  local profileEnv = type(profile.isolation) == "table" and profile.isolation.environment or nil
  if is_non_empty_string(plan.environment) and is_non_empty_string(profileEnv) and profileEnv ~= plan.environment then
    return { ok = false, canAutoApply = false, reason = "environment_mismatch" }
  end
  if plan.expectedRevision ~= nil and profile.revision ~= plan.expectedRevision then
    return { ok = false, canAutoApply = false, reason = "revision_mismatch" }
  end

  if plan.isBatchOperation == true then
    if plan.singleAccountPreviewVerified ~= true then
      return { ok = false, canAutoApply = false, reason = "single_account_preview_required" }
    end
    if type(plan.targetAccounts) ~= "table" or #plan.targetAccounts == 0 then
      return { ok = false, canAutoApply = false, reason = "empty_batch_scope" }
    end
  end

  local deltaDiamonds = plan.deltaDiamonds or 0
  local deltaBeri = plan.deltaBeri or 0
  if not is_valid_integer(deltaDiamonds) or not is_valid_integer(deltaBeri) then
    return { ok = false, canAutoApply = false, reason = "invalid_adjustment_delta" }
  end

  local currentDiamonds = profile.wallet.diamondBalance or 0
  local currentBeri = profile.wallet.beriBalance or 0
  if deltaDiamonds < 0 then
    local debitAmount = -deltaDiamonds
    if plan.platformResultVerified ~= true then
      return {
        ok = true,
        canAutoApply = false,
        involvesSpentBalance = currentDiamonds < debitAmount,
        recommendedAction = "suspend_for_manual_ruling",
        reason = "platform_result_unverified",
        currentDiamondBalance = currentDiamonds,
        projectedDiamondBalance = currentDiamonds,
        shortfallDiamonds = math.max(0, debitAmount - currentDiamonds),
      }
    end
    if plan.disputed == true then
      return {
        ok = true,
        canAutoApply = false,
        involvesSpentBalance = currentDiamonds < debitAmount,
        recommendedAction = "suspend_for_manual_ruling",
        reason = "disputed_revocation",
        currentDiamondBalance = currentDiamonds,
        projectedDiamondBalance = currentDiamonds,
        shortfallDiamonds = math.max(0, debitAmount - currentDiamonds),
      }
    end
    if currentDiamonds < debitAmount then
      return {
        ok = true,
        canAutoApply = false,
        involvesSpentBalance = true,
        recommendedAction = "suspend_for_manual_ruling",
        reason = "insufficient_balance_spent",
        currentDiamondBalance = currentDiamonds,
        projectedDiamondBalance = currentDiamonds,
        shortfallDiamonds = debitAmount - currentDiamonds,
      }
    end
  end

  if deltaBeri < 0 and currentBeri < -deltaBeri then
    return {
      ok = true,
      canAutoApply = false,
      involvesSpentBalance = true,
      recommendedAction = "suspend_for_manual_ruling",
      reason = "insufficient_beri_spent",
      currentDiamondBalance = currentDiamonds,
      projectedDiamondBalance = currentDiamonds,
      currentBeriBalance = currentBeri,
      projectedBeriBalance = currentBeri,
    }
  end

  return {
    ok = true,
    canAutoApply = true,
    involvesSpentBalance = false,
    recommendedAction = "apply_adjustment",
    reason = "preview_passed",
    currentDiamondBalance = currentDiamonds,
    projectedDiamondBalance = currentDiamonds + deltaDiamonds,
    currentBeriBalance = currentBeri,
    projectedBeriBalance = currentBeri + deltaBeri,
    shortfallDiamonds = 0,
  }
end

---构造离线账号修复待办任务，待下次取得合法写入权后再核对执行。
---@param params table
---@return table?, string?
function repair_ledger.create_offline_todo(params)
  if type(params) ~= "table" then
    return nil, "invalid_params"
  end
  if not is_non_empty_string(params.todoId) then
    return nil, "invalid_todo_id"
  end
  if not is_non_empty_string(params.repairId) then
    return nil, "invalid_repair_id"
  end
  if not is_non_empty_string(params.accountKey) then
    return nil, "invalid_account_key"
  end
  if not is_non_empty_string(params.environment) then
    return nil, "invalid_environment"
  end
  if not VALID_ANOMALY_TYPES[params.anomalyType] then
    return nil, "invalid_anomaly_type"
  end
  if params.businessId ~= nil and not catalog.is_valid_business_id(params.businessId) then
    return nil, "invalid_business_id"
  end
  local nowSeconds = params.nowSeconds
  if not is_finite_number(nowSeconds) or nowSeconds < 0 then
    return nil, "invalid_timestamp"
  end
  local knownDelta, deltaErr = normalize_known_delta(params.knownDelta)
  if not knownDelta then
    return nil, deltaErr
  end

  return {
    todoId = params.todoId,
    repairId = params.repairId,
    accountKey = params.accountKey,
    environment = params.environment,
    anomalyType = params.anomalyType,
    businessId = params.businessId,
    originalDeliveryId = is_non_empty_string(params.originalDeliveryId) and params.originalDeliveryId or nil,
    deathId = is_non_empty_string(params.deathId) and params.deathId or nil,
    units = is_non_negative_integer(params.units) and params.units > 0 and math.floor(params.units) or 1,
    knownDelta = knownDelta,
    evidence = type(params.evidence) == "table" and deep_copy(params.evidence) or nil,
    sourceChannel = is_non_empty_string(params.sourceChannel) and params.sourceChannel or SOURCE_CHANNELS.OFFLINE_TODO_FLUSH,
    createdAtSeconds = nowSeconds,
    updatedAtSeconds = nowSeconds,
    status = "pending",
    attempts = 0,
    lastError = nil,
  }, nil
end

return repair_ledger
