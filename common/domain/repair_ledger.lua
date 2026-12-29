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
  CLOSED = "closed",
}

local VALID_STATUS = {
  [STATUS.OPEN] = true,
  [STATUS.PENDING_VERIFICATION] = true,
  [STATUS.SUSPENDED_FOR_MANUAL_RULING] = true,
  [STATUS.OFFLINE_QUEUED] = true,
  [STATUS.CLOSED] = true,
}

local ALLOWED_TRANSITIONS = {
  [STATUS.OPEN] = {
    [STATUS.PENDING_VERIFICATION] = true,
    [STATUS.SUSPENDED_FOR_MANUAL_RULING] = true,
    [STATUS.OFFLINE_QUEUED] = true,
    [STATUS.CLOSED] = true,
  },
  [STATUS.PENDING_VERIFICATION] = {
    [STATUS.SUSPENDED_FOR_MANUAL_RULING] = true,
    [STATUS.OFFLINE_QUEUED] = true,
    [STATUS.CLOSED] = true,
  },
  [STATUS.OFFLINE_QUEUED] = {
    [STATUS.OPEN] = true,
    [STATUS.PENDING_VERIFICATION] = true,
    [STATUS.SUSPENDED_FOR_MANUAL_RULING] = true,
    [STATUS.CLOSED] = true,
  },
  [STATUS.SUSPENDED_FOR_MANUAL_RULING] = {
    [STATUS.OFFLINE_QUEUED] = true,
    [STATUS.CLOSED] = true,
  },
  [STATUS.CLOSED] = {},
}

local EVIDENCE_KINDS = {
  PLATFORM_DELIVERY_ID = "platform_delivery_id",
  PLATFORM_CONFIRMATION = "platform_confirmation",
  TRUSTED_MANUAL_CREDENTIAL = "trusted_manual_credential",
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
  [EVIDENCE_KINDS.MONOTONIC_CUMULATIVE_COUNT] = true,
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

local function is_positive_integer(value)
  return is_valid_integer(value) and value >= 1
end

---@param value any
---@return any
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

---@param compensationId string
---@return string
function repair_ledger.make_compensation_op_id(compensationId)
  assert(is_non_empty_string(compensationId), "compensationId required")
  return "repair:compensation:" .. compensationId
end

local function pending_verdict(reason, kind)
  return {
    trusted = false,
    outcome = "pending_verification",
    reason = reason,
    evidenceKind = kind,
  }
end

---判别支付/补发凭据可信度；拦截截图、客户端成功提示、随机/拼凑编号与仅可变库存，支持唯一交付与可靠累计份数。
---@param evidence any
---@param fallbackDeliveryId? string
---@return table
function repair_ledger.evaluate_delivery_evidence(evidence, fallbackDeliveryId)
  if type(evidence) ~= "table" then
    return pending_verdict("missing_evidence", nil)
  end

  local kind = evidence.kind
  if not is_non_empty_string(kind) then
    return pending_verdict("missing_evidence_kind", nil)
  end

  local untrustedReason = UNTRUSTED_EVIDENCE_REASONS[kind]
  if untrustedReason then
    return pending_verdict(untrustedReason, kind)
  end

  if evidence.isRandom == true or evidence.synthetic == true then
    return pending_verdict("untrusted_evidence_random_id", kind)
  end

  if not TRUSTED_DELIVERY_EVIDENCE_KINDS[kind] then
    return pending_verdict("unsupported_evidence_kind", kind)
  end

  if kind == EVIDENCE_KINDS.MONOTONIC_CUMULATIVE_COUNT then
    if not is_non_negative_integer(evidence.observedCumulativeCount) then
      return pending_verdict("invalid_observed_cumulative_count", kind)
    end
    local hasPlatformBasis = is_non_empty_string(evidence.sourceKey)
      or is_non_empty_string(evidence.commodityVersion)
      or is_positive_integer(evidence.commodityId)
    if not hasPlatformBasis then
      return pending_verdict("missing_platform_basis_identifier", kind)
    end
    return {
      trusted = true,
      outcome = "trusted",
      reason = "trusted_monotonic_cumulative_count",
      evidenceKind = kind,
      originalDeliveryId = nil,
      observedCumulativeCount = math.floor(evidence.observedCumulativeCount),
      commodityVersion = is_non_empty_string(evidence.commodityVersion) and evidence.commodityVersion or nil,
      sourceKey = is_non_empty_string(evidence.sourceKey) and evidence.sourceKey or nil,
      commodityId = is_positive_integer(evidence.commodityId) and math.floor(evidence.commodityId) or nil,
    }
  end

  local deliveryId = is_non_empty_string(evidence.deliveryId) and evidence.deliveryId
    or (is_non_empty_string(evidence.originalDeliveryId) and evidence.originalDeliveryId)
    or (is_non_empty_string(fallbackDeliveryId) and fallbackDeliveryId)
    or nil

  if not deliveryId then
    return pending_verdict("missing_original_delivery_id", kind)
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

local function validate_common_record_fields(params)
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
  if not is_finite_number(params.nowSeconds) or params.nowSeconds < 0 then
    return nil, "invalid_timestamp"
  end
  return normalize_known_delta(params.knownDelta)
end

---创建单条异常资产修复台账记录（纯函数，返回新表，不修改入参）。
---@param params table
---@return table?, string?
function repair_ledger.create_record(params)
  local knownDelta, fieldErr = validate_common_record_fields(params)
  if not knownDelta then
    return nil, fieldErr
  end

  local nowSeconds = params.nowSeconds
  local profileRevision = params.profileRevision == nil and 0 or params.profileRevision
  if not is_non_negative_integer(profileRevision) then
    return nil, "invalid_profile_revision"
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

---@param record table
---@return table?
function repair_ledger.clone_record(record)
  if type(record) ~= "table" then
    return nil
  end
  return deep_copy(record)
end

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

---@param fromStatus string
---@param toStatus string
---@return boolean
function repair_ledger.can_transition(fromStatus, toStatus)
  local targets = ALLOWED_TRANSITIONS[fromStatus]
  return type(targets) == "table" and targets[toStatus] == true
end

---执行不可变状态机跃迁；非法跃迁、缺失补偿凭据或无平台核实结果直接扣回一律拒绝。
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

  if type(transition.resolution) == "table"
    and transition.resolution.code == RESOLUTION_CODES.REVOCATION_DEBITED
    and transition.platformResultVerified ~= true
    and transition.resolution.platformResultVerified ~= true then
    return nil, "platform_result_verification_required"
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

local function account_in_list(list, accountKey)
  for index = 1, #list do
    if list[index] == accountKey then
      return true
    end
  end
  return false
end

local function make_suspend_preview(balances, shortfalls, reason)
  local involvesSpent = shortfalls.diamonds > 0
    or shortfalls.beri > 0
    or shortfalls.reviveNow > 0
    or shortfalls.reviveSafe > 0
  return {
    ok = true,
    canAutoApply = false,
    involvesSpentBalance = involvesSpent,
    recommendedAction = "suspend_for_manual_ruling",
    reason = reason,
    currentDiamondBalance = balances.diamonds,
    projectedDiamondBalance = balances.diamonds,
    currentBeriBalance = balances.beri,
    projectedBeriBalance = balances.beri,
    currentReviveNow = balances.reviveNow,
    projectedReviveNow = balances.reviveNow,
    currentReviveSafe = balances.reviveSafe,
    projectedReviveSafe = balances.reviveSafe,
    shortfallDiamonds = shortfalls.diamonds,
    shortfallBeri = shortfalls.beri,
    shortfallReviveNow = shortfalls.reviveNow,
    shortfallReviveSafe = shortfalls.reviveSafe,
  }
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
    if not account_in_list(plan.targetAccounts, profile.accountKey) then
      return { ok = false, canAutoApply = false, reason = "account_not_in_batch_scope" }
    end
  end

  local deltaDiamonds = plan.deltaDiamonds or 0
  local deltaBeri = plan.deltaBeri or 0
  local deltaReviveNow = plan.deltaReviveNow or 0
  local deltaReviveSafe = plan.deltaReviveSafe or 0
  if not is_valid_integer(deltaDiamonds)
    or not is_valid_integer(deltaBeri)
    or not is_valid_integer(deltaReviveNow)
    or not is_valid_integer(deltaReviveSafe) then
    return { ok = false, canAutoApply = false, reason = "invalid_adjustment_delta" }
  end

  local revives = type(profile.reviveCounts) == "table" and profile.reviveCounts or {}
  local balances = {
    diamonds = profile.wallet.diamondBalance or 0,
    beri = profile.wallet.beriBalance or 0,
    reviveNow = revives.revive_now or 0,
    reviveSafe = revives.revive_safe or 0,
  }
  local shortfalls = {
    diamonds = deltaDiamonds < 0 and math.max(0, -deltaDiamonds - balances.diamonds) or 0,
    beri = deltaBeri < 0 and math.max(0, -deltaBeri - balances.beri) or 0,
    reviveNow = deltaReviveNow < 0 and math.max(0, -deltaReviveNow - balances.reviveNow) or 0,
    reviveSafe = deltaReviveSafe < 0 and math.max(0, -deltaReviveSafe - balances.reviveSafe) or 0,
  }

  local hasNegativeDebit = deltaDiamonds < 0
    or deltaBeri < 0
    or deltaReviveNow < 0
    or deltaReviveSafe < 0
    or plan.revokePermanentEntitlement == true

  if hasNegativeDebit then
    if plan.platformResultVerified ~= true then
      return make_suspend_preview(balances, shortfalls, "platform_result_unverified")
    end
    if plan.disputed == true then
      return make_suspend_preview(balances, shortfalls, "disputed_revocation")
    end
    if plan.revokePermanentEntitlement == true then
      return make_suspend_preview(balances, shortfalls, "permanent_entitlement_revocation_requires_ruling")
    end
    if shortfalls.diamonds > 0 then
      return make_suspend_preview(balances, shortfalls, "insufficient_balance_spent")
    end
    if shortfalls.beri > 0 then
      return make_suspend_preview(balances, shortfalls, "insufficient_beri_spent")
    end
    if shortfalls.reviveNow > 0 or shortfalls.reviveSafe > 0 then
      return make_suspend_preview(balances, shortfalls, "insufficient_revive_count_spent")
    end
  end

  return {
    ok = true,
    canAutoApply = true,
    involvesSpentBalance = false,
    recommendedAction = "apply_adjustment",
    reason = "preview_passed",
    currentDiamondBalance = balances.diamonds,
    projectedDiamondBalance = balances.diamonds + deltaDiamonds,
    currentBeriBalance = balances.beri,
    projectedBeriBalance = balances.beri + deltaBeri,
    currentReviveNow = balances.reviveNow,
    projectedReviveNow = balances.reviveNow + deltaReviveNow,
    currentReviveSafe = balances.reviveSafe,
    projectedReviveSafe = balances.reviveSafe + deltaReviveSafe,
    shortfallDiamonds = 0,
    shortfallBeri = 0,
    shortfallReviveNow = 0,
    shortfallReviveSafe = 0,
  }
end

---构造离线账号修复待办任务，支持全动作类型于下次取得合法写入权后串行回放。
---@param params table
---@return table?, string?
function repair_ledger.create_offline_todo(params)
  if type(params) ~= "table" then
    return nil, "invalid_params"
  end
  if not is_non_empty_string(params.todoId) then
    return nil, "invalid_todo_id"
  end
  local knownDelta, fieldErr = validate_common_record_fields(params)
  if not knownDelta then
    return nil, fieldErr
  end
  local nowSeconds = params.nowSeconds

  return {
    todoId = params.todoId,
    repairId = params.repairId,
    actionType = is_non_empty_string(params.actionType) and params.actionType or "payment_delivery",
    actionParams = type(params.actionParams) == "table" and deep_copy(params.actionParams) or nil,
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
