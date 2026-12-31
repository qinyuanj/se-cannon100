-- 异常资产修复服务端纯规则执行器（L3 端内纯规则层，零引擎全局，不读 data.* 与 spoke）。
-- 不变式：所有主档修复均经 profile_store 同一串行队列与 UpdateAsync 纯转换落盘（底层真损坏仅经授权受控恢复通道）；
-- 唯一交付与累计份数补发与 diamond_ledger/entitlement_ledger 共用主档去重真源；
-- 写档结果未知时必须以 UseCache=false 且 WithKeyInfo=true 回读并核对 processedOps[opId]；
-- 多原因冻结锁互相独立；终态修复台账不可覆写；离线账号先登记待办不盲写。
local catalog = require("common.core.catalog")
local activity_catalog = require("common.domain.activity_catalog")
local growth_rules = require("common.domain.growth")
local repair_ledger = require("common.domain.repair_ledger")
local history_rank_schema = require("common.domain.history_rank_schema")
local schema_compat = require("common.domain.schema_compat")
local profile_schema = require("server.rules.profile_schema")
local diamond_ledger = require("server.rules.diamond_ledger")
local activity_ledger = require("server.rules.activity_ledger")
local kill_settlement = require("server.rules.kill_settlement")

local asset_repair = {}
local RepairMethods = {}
RepairMethods.__index = RepairMethods

local CORRUPTION_FREEZE_KEY = "corruption"
local RECORDED_NO_GUESS_STATUS = "recorded_no_guess_adjustment"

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
  return history_rank_schema.is_valid_integer(value)
end

local function is_non_negative_integer(value)
  return is_valid_integer(value) and value >= 0
end

local function is_positive_integer(value)
  return is_valid_integer(value) and value >= 1
end

local function floor_if_number(value)
  if is_valid_integer(value) then
    return math.floor(value)
  end
  return value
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

local function find_revocation_record_for_ruling(draft, revocationId, repairId)
  local list = draft.entitlements and draft.entitlements.revocationRecords
  if type(list) ~= "table" then
    return nil
  end
  if is_non_empty_string(revocationId) then
    local found = find_revocation_record(draft, revocationId)
    if found then
      return found
    end
  end
  if is_non_empty_string(repairId) then
    for index = #list, 1, -1 do
      if type(list[index]) == "table" and list[index].repairId == repairId then
        return list[index]
      end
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

local function ensure_evidence_bucket(draft, businessId)
  local ev = draft.entitlements.deliveryEvidence[businessId]
  if type(ev) ~= "table" then
    ev = { bySource = {}, deliveries = {}, versions = {} }
    draft.entitlements.deliveryEvidence[businessId] = ev
  end
  if type(ev.bySource) ~= "table" then
    ev.bySource = {}
  end
  if type(ev.deliveries) ~= "table" then
    ev.deliveries = {}
  end
  if type(ev.versions) ~= "table" then
    ev.versions = {}
  end
  return ev
end

---与 diamond_ledger.already_delivered 保持同一真源语义，覆盖 deliveryEvidence 与旧 processedOps 凭据。
local function has_delivery_recorded(profile, businessId, deliveryId)
  if type(profile) ~= "table" or not is_non_empty_string(businessId) or not is_non_empty_string(deliveryId) then
    return false
  end
  local ent = type(profile.entitlements) == "table" and profile.entitlements or nil
  local evMap = ent and type(ent.deliveryEvidence) == "table" and ent.deliveryEvidence or nil
  local ev = evMap and type(evMap[businessId]) == "table" and evMap[businessId] or nil
  local deliveries = ev and type(ev.deliveries) == "table" and ev.deliveries or nil
  if deliveries and deliveries[deliveryId] ~= nil then
    return true
  end
  local ops = type(profile.processedOps) == "table" and profile.processedOps or nil
  if not ops then
    return false
  end
  local batchPrefix = businessId .. ":dlv:"
  for opId, op in pairs(ops) do
    if type(opId) == "string" and opId:sub(1, #batchPrefix) == batchPrefix
      and type(op) == "table" and type(op.result) == "table" and type(op.result.appliedDeliveryIds) == "table" then
      for _, id in ipairs(op.result.appliedDeliveryIds) do
        if id == deliveryId then
          return true
        end
      end
    end
  end
  if profile_schema.is_revive_business_id(businessId) then
    local old = ops["revive_credit:delivery:" .. deliveryId]
    if type(old) == "table" and type(old.result) == "table"
      and old.result.businessId == businessId and old.result.deliveryId == deliveryId then
      return true
    end
  end
  return false
end

local function is_permanent_item(item)
  return type(item) == "table" and item.consumptionMode == catalog.CONSUMPTION_MODES.PERMANENT
end

local function build_payment_known_delta(item, units)
  local businessId = item.businessId
  if is_permanent_item(item) then
    return {
      diamonds = item.pack and (item.diamondPerUnit or 0) or 0,
      beri = item.pack and (item.beriPerUnit or 0) or 0,
      units = 1,
      reviveNow = 0,
      reviveSafe = 0,
    }
  end
  return {
    diamonds = (item.diamondPerUnit or 0) * units,
    beri = (item.beriPerUnit or 0) * units,
    units = units,
    reviveNow = businessId == "revive_now" and units or 0,
    reviveSafe = businessId == "revive_safe" and units or 0,
  }
end

local function apply_permanent_delivery_in_draft(draft, item, deliveryId, nowSeconds)
  local businessId = item.businessId
  if is_non_empty_string(deliveryId) and has_delivery_recorded(draft, businessId, deliveryId) then
    return { applied = false, reason = "duplicate_delivery_noop" }
  end

  local deltaDiamonds = 0
  local deltaBeri = 0
  if businessId == catalog.BUSINESS_IDS.AUTO_AIM then
    if draft.entitlements.autoAimOwned == true then
      return { applied = false, reason = "duplicate_delivery_noop" }
    end
    draft.entitlements.autoAimOwned = true
    draft.entitlements.autoAimEnabled = true
  elseif item.pack == true then
    local pack = draft.entitlements.packs[businessId] or { shown = false, purchased = false, granted = false }
    if pack.granted == true then
      return { applied = false, reason = "duplicate_delivery_noop" }
    end
    pack.purchased = true
    pack.granted = true
    draft.entitlements.packs[businessId] = pack
    deltaDiamonds = item.diamondPerUnit or 0
    deltaBeri = item.beriPerUnit or 0
    draft.wallet.diamondBalance = draft.wallet.diamondBalance + deltaDiamonds
    draft.wallet.beriBalance = draft.wallet.beriBalance + deltaBeri
  elseif item.diamondPrice ~= nil then
    local skin = draft.entitlements.skins[businessId]
    if type(skin) == "table" and skin.gold == true then
      return { applied = false, reason = "duplicate_delivery_noop" }
    end
    if type(skin) ~= "table" then
      skin = { paid = 0, gold = true, refunded = false }
      draft.entitlements.skins[businessId] = skin
    else
      -- 双渠道购肤：先钻购后金豆补发，仅自动返还一次原实扣钻石。
      if skin.paid > 0 and not skin.refunded then
        deltaDiamonds = skin.paid
        draft.wallet.diamondBalance = draft.wallet.diamondBalance + deltaDiamonds
        skin.refunded = true
      end
      skin.gold = true
    end
  else
    return { applied = false, reason = "unsupported_permanent_item" }
  end

  local prevCredited = tonumber(draft.entitlements.creditedCounts[businessId]) or 0
  draft.entitlements.creditedCounts[businessId] = math.max(prevCredited, 1)
  local ev = ensure_evidence_bucket(draft, businessId)
  if is_non_empty_string(deliveryId) then
    ev.deliveries[deliveryId] = {
      deliveryId = deliveryId,
      basis = diamond_ledger.DELIVERY_BASIS.UNIQUE_DELIVERY_ID,
      units = 1,
      diamonds = deltaDiamonds,
      beri = deltaBeri,
      creditedAtSeconds = nowSeconds,
    }
  end
  return {
    applied = true,
    deltaUnits = 1,
    deltaDiamonds = deltaDiamonds,
    deltaBeri = deltaBeri,
    deltaReviveNow = 0,
    deltaReviveSafe = 0,
  }
end

local function resolve_cumulative_keys(item, verdict, params)
  local versionKey = verdict.commodityVersion
    or (is_non_empty_string(params.commodityVersion) and params.commodityVersion)
    or (verdict.commodityId and tostring(verdict.commodityId))
    or (item.commodityId and tostring(item.commodityId))
    or "default"
  local sourceKey = verdict.sourceKey
    or (is_non_empty_string(params.sourceKey) and params.sourceKey)
    or ("commodity_service:" .. tostring(item.commodityId or versionKey))
  return versionKey, sourceKey
end

local function apply_cumulative_delivery_in_draft(draft, item, verdict, params, nowSeconds)
  local businessId = item.businessId
  local basis = diamond_ledger.DELIVERY_BASIS.MONOTONIC_CUMULATIVE_COUNT
  local versionKey, sourceKey = resolve_cumulative_keys(item, verdict, params)
  local ev = ensure_evidence_bucket(draft, businessId)
  local locked = type(ev.bySource[sourceKey]) == "table" and ev.bySource[sourceKey].basis or nil
  if locked ~= nil and locked ~= basis then
    return { applied = false, reason = "basis_conflict_rejected" }
  end

  local versionCountKey = businessId .. ":" .. versionKey
  local currentVersionCredited = math.floor(tonumber(draft.entitlements.creditedCounts[versionCountKey]) or 0)
  local observed = verdict.observedCumulativeCount
  if observed <= currentVersionCredited then
    return {
      applied = false,
      reason = observed < currentVersionCredited and "count_regression_noop" or "duplicate_delivery_noop",
    }
  end

  local requestedUnits = observed - currentVersionCredited
  local totalCredited = profile_schema.get_credited_count(draft, businessId)
  local permanentLimit = item.permanentLimit or 0
  local remainingQuota = permanentLimit > 0 and math.max(0, permanentLimit - totalCredited) or requestedUnits
  if remainingQuota <= 0 then
    return { applied = false, reason = "limit_reached_blocked" }
  end

  local grantUnits = math.min(requestedUnits, remainingQuota)
  local isRevive = profile_schema.is_revive_business_id(businessId)
  local availableRevive = isRevive and (draft.reviveCounts[businessId] or 0) or nil
  if availableRevive and grantUnits > profile_schema.MAX_SAFE_INTEGER - math.max(availableRevive, totalCredited) then
    return { applied = false, reason = "count_overflow" }
  end

  local deltaDiamonds = grantUnits * (item.diamondPerUnit or 0)
  local deltaBeri = grantUnits * (item.beriPerUnit or 0)
  draft.wallet.diamondBalance = draft.wallet.diamondBalance + deltaDiamonds
  draft.wallet.beriBalance = draft.wallet.beriBalance + deltaBeri
  if availableRevive then
    draft.reviveCounts[businessId] = availableRevive + grantUnits
  end

  local nextVersionCount = currentVersionCredited + grantUnits
  local nextTotal = totalCredited + grantUnits
  draft.entitlements.creditedCounts[versionCountKey] = nextVersionCount
  draft.entitlements.creditedCounts[businessId] = nextTotal

  if ev.bySource[sourceKey] == nil then
    ev.bySource[sourceKey] = {
      basis = basis,
      lockedAtSeconds = nowSeconds,
      commodityVersion = versionKey,
    }
  end
  ev.bySource[sourceKey].lastUpdatedAtSeconds = nowSeconds

  local verEv = type(ev.versions[versionKey]) == "table" and ev.versions[versionKey] or {
    commodityVersion = versionKey,
    lastCreditedCount = 0,
    highWaterObservedCount = 0,
  }
  verEv.lastCreditedCount = nextVersionCount
  verEv.highWaterObservedCount = math.max(verEv.highWaterObservedCount or 0, observed)
  verEv.lastUpdatedAtSeconds = nowSeconds
  ev.versions[versionKey] = verEv

  return {
    applied = true,
    deltaUnits = grantUnits,
    deltaDiamonds = deltaDiamonds,
    deltaBeri = deltaBeri,
    deltaReviveNow = businessId == "revive_now" and grantUnits or 0,
    deltaReviveSafe = businessId == "revive_safe" and grantUnits or 0,
  }
end

---归一化 SE DataStore 读回的正式 v3 activity 表，防止浮点整值、__count 或字符串档位键导致活动状态误判。
local function normalize_activity_integers(activity)
  if type(activity) ~= "table" then
    return activity
  end
  local copy = profile_schema.deep_copy(activity, true)
  copy.wallet = nil
  copy.schemaVersion = floor_if_number(copy.schemaVersion)
  if type(copy.grantedTotals) == "table" then
    copy.grantedTotals.diamonds = floor_if_number(copy.grantedTotals.diamonds)
    copy.grantedTotals.beri = floor_if_number(copy.grantedTotals.beri)
  end
  if type(copy.signIn) == "table" then
    copy.signIn.claimedDays = floor_if_number(copy.signIn.claimedDays)
    copy.signIn.lastClaimDayIndex = floor_if_number(copy.signIn.lastClaimDayIndex)
    if type(copy.signIn.claimedHistory) == "table" then
      copy.signIn.claimedHistory.__count = nil
      for _, entry in pairs(copy.signIn.claimedHistory) do
        if type(entry) == "table" then
          entry.dayIndex = floor_if_number(entry.dayIndex)
          entry.rewardDiamonds = floor_if_number(entry.rewardDiamonds)
        end
      end
    end
  end
  if type(copy.dailyShare) == "table" then
    copy.dailyShare.claimedCount = floor_if_number(copy.dailyShare.claimedCount)
    if type(copy.dailyShare.claimedByDayKey) == "table" then
      for _, entry in pairs(copy.dailyShare.claimedByDayKey) do
        if type(entry) == "table" then
          entry.dayIndex = floor_if_number(entry.dayIndex)
          entry.rewardDiamonds = floor_if_number(entry.rewardDiamonds)
        end
      end
    end
  end
  if type(copy.invite) == "table" then
    copy.invite.highestObservedCount = floor_if_number(copy.invite.highestObservedCount)
    copy.invite.totalGrantedDiamonds = floor_if_number(copy.invite.totalGrantedDiamonds)
    if type(copy.invite.claimedThresholds) == "table" then
      for _, tier in ipairs(activity_catalog.list_invite_tiers()) do
        local strKey = tostring(tier.threshold)
        if copy.invite.claimedThresholds[strKey] == true then
          copy.invite.claimedThresholds[tier.threshold] = true
          copy.invite.claimedThresholds[strKey] = nil
        end
      end
    end
  end
  if type(copy.fanClub) == "table" then
    copy.fanClub.claimedHighestLevel = floor_if_number(copy.fanClub.claimedHighestLevel)
    copy.fanClub.highestObservedLevel = floor_if_number(copy.fanClub.highestObservedLevel)
    copy.fanClub.totalGrantedBeri = floor_if_number(copy.fanClub.totalGrantedBeri)
  end
  return copy
end

local function build_activity_work_state(draft)
  local state = activity_ledger.new_state(normalize_activity_integers(draft.activity))
  state.wallet = {
    diamonds = draft.wallet.diamondBalance,
    beri = draft.wallet.beriBalance,
  }
  return state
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
    historyRankSync = config.historyRankSync,
    environment = is_non_empty_string(config.environment) and config.environment or profile_schema.DEFAULT_ENVIRONMENT,
    records = {},
    recordOrder = {},
    offlineTodos = {},
    frozenAccounts = {},
    todoSeq = 0,
  }
  return setmetatable(instance, RepairMethods)
end

function RepairMethods:_check_repair_id_writable(repairId, allowResumeOffline)
  if not is_non_empty_string(repairId) then
    return true, nil
  end
  local existing = self.records[repairId]
  if not existing then
    return true, nil
  end
  if existing.status == repair_ledger.STATUS.CLOSED then
    return false, {
      ok = false,
      mutated = false,
      credited = false,
      suspended = false,
      reason = "repair_record_already_terminal",
      record = repair_ledger.clone_record(existing),
    }
  end
  if allowResumeOffline and existing.status == repair_ledger.STATUS.OFFLINE_QUEUED then
    return true, repair_ledger.clone_record(existing)
  end
  return true, nil
end

function RepairMethods:_save_record(record)
  local existing = self.records[record.repairId]
  if existing ~= nil and existing.status == repair_ledger.STATUS.CLOSED then
    error("cannot overwrite terminal repair record: " .. tostring(record.repairId))
  end
  if existing == nil then
    self.recordOrder[#self.recordOrder + 1] = record.repairId
  end
  self.records[record.repairId] = repair_ledger.clone_record(record)
  return repair_ledger.clone_record(record)
end

function RepairMethods:_transition_and_save(record, transition)
  local nextRec, err = repair_ledger.transition_record(record, transition)
  assert(nextRec ~= nil, tostring(err))
  return self:_save_record(nextRec)
end

function RepairMethods:_add_freeze_lock(accountKey, freezeKey, entry)
  local locks = self.frozenAccounts[accountKey]
  if type(locks) ~= "table" then
    locks = {}
    self.frozenAccounts[accountKey] = locks
  end
  local lockRecord = profile_schema.deep_copy(entry)
  lockRecord.freezeKey = freezeKey
  lockRecord.accountKey = accountKey
  locks[freezeKey] = lockRecord
  return profile_schema.deep_copy(lockRecord)
end

function RepairMethods:_remove_freeze_lock(accountKey, freezeKey)
  local locks = self.frozenAccounts[accountKey]
  if type(locks) ~= "table" then
    return
  end
  locks[freezeKey] = nil
  if next(locks) == nil then
    self.frozenAccounts[accountKey] = nil
  end
end

function RepairMethods:get_record(repairId)
  return repair_ledger.clone_record(self.records[repairId])
end

---按登记先后顺序返回全部修复台账的深拷贝快照（确定性顺序，不依赖 pairs）。
---@return table[]
function RepairMethods:list_records()
  local out = {}
  for index = 1, #self.recordOrder do
    out[index] = repair_ledger.clone_record(self.records[self.recordOrder[index]])
  end
  return out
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
  local locks = self.frozenAccounts[accountKey]
  return type(locks) == "table" and next(locks) ~= nil
end

function RepairMethods:get_freeze_locks(accountKey)
  local locks = self.frozenAccounts[accountKey]
  if type(locks) ~= "table" then
    return {}
  end
  local keys = {}
  for k in pairs(locks) do
    keys[#keys + 1] = k
  end
  table.sort(keys)
  local out = {}
  for index = 1, #keys do
    out[index] = profile_schema.deep_copy(locks[keys[index]])
  end
  return out
end

---主档损坏发生时挂上独立损坏冻结锁，暂停该账号资产变化。
---@param accountKey string
---@param reason string
---@param nowSeconds number
---@return table
function RepairMethods:freeze_account_for_corruption(accountKey, reason, nowSeconds)
  assert(is_non_empty_string(accountKey), "accountKey required")
  return self:_add_freeze_lock(accountKey, CORRUPTION_FREEZE_KEY, {
    category = CORRUPTION_FREEZE_KEY,
    reason = is_non_empty_string(reason) and reason or "profile_corrupted",
    frozenAtSeconds = is_finite_number(nowSeconds) and nowSeconds or 0,
  })
end

function RepairMethods:_enqueue_offline_todo(record, actionType, actionParams, nowSeconds, meta)
  self.todoSeq = self.todoSeq + 1
  local todoId = string.format("todo:%s:%d", record.accountKey, self.todoSeq)
  local extra = type(meta) == "table" and meta or {}
  local sanitizedParams = profile_schema.deep_copy(actionParams)
  sanitizedParams.historyRankSync = nil
  sanitizedParams.rawStorage = nil

  local todo, todoErr = repair_ledger.create_offline_todo({
    todoId = todoId,
    repairId = record.repairId,
    actionType = actionType,
    actionParams = sanitizedParams,
    accountKey = record.accountKey,
    environment = record.environment,
    anomalyType = record.anomalyType,
    businessId = record.businessId,
    originalDeliveryId = extra.originalDeliveryId or record.originalDeliveryId,
    deathId = record.deathId,
    units = extra.units or 1,
    knownDelta = record.knownDelta,
    evidence = extra.evidence or record.evidence,
    sourceChannel = record.sourceChannel,
    nowSeconds = nowSeconds,
  })
  assert(todo ~= nil, tostring(todoErr))
  todo._historyRankSync = actionParams.historyRankSync
  todo._rawStorage = actionParams.rawStorage

  local list = self.offlineTodos[record.accountKey]
  if not list then
    list = {}
    self.offlineTodos[record.accountKey] = list
  end
  list[#list + 1] = todo

  local saved = self:_transition_and_save(record, {
    toStatus = repair_ledger.STATUS.OFFLINE_QUEUED,
    reason = "account_offline_deferred",
    actor = "asset_repair",
    nowSeconds = nowSeconds,
    originalDeliveryId = extra.originalDeliveryId,
  })
  return {
    ok = true,
    deferred = true,
    credited = false,
    alreadyCredited = false,
    suspended = false,
    deltaDiamonds = 0,
    todoId = todoId,
    record = saved,
  }
end

local function verify_unknown_delivery_readback(self, record, params, item, verdict, opId, nowSeconds)
  local businessId = item.businessId
  local originalDeliveryId = verdict.originalDeliveryId
  local readRes = self.profileStore:read_account_profile({
    accountKey = params.accountKey,
    nowSeconds = nowSeconds,
  })
  if readRes.ok and type(readRes.record) == "table" then
    local profile = readRes.record
    local ops = type(profile.processedOps) == "table" and profile.processedOps or {}
    local ownOp = ops[opId]
    if type(ownOp) == "table" then
      local opResult = type(ownOp.result) == "table" and ownOp.result or {}
      local saved = self:_transition_and_save(record, {
        toStatus = repair_ledger.STATUS.CLOSED,
        reason = "confirmed_after_uncached_readback",
        actor = "asset_repair",
        nowSeconds = nowSeconds,
        profileRevision = profile.revision,
        originalDeliveryId = originalDeliveryId,
        resolution = {
          code = repair_ledger.RESOLUTION_CODES.CREDITED_BY_ORIGINAL_DELIVERY,
          summary = "未知提交后经无缓存回读确认本次提交已落盘",
          originalDeliveryId = originalDeliveryId,
          appliedDeltaDiamonds = opResult.deltaDiamonds or 0,
          appliedDeltaBeri = opResult.deltaBeri or 0,
          confirmedByUncachedReadback = true,
        },
      })
      return {
        ok = true,
        mutated = false,
        credited = true,
        alreadyCredited = false,
        confirmedByReadback = true,
        deltaDiamonds = opResult.deltaDiamonds or 0,
        deltaBeri = opResult.deltaBeri or 0,
        diamondBalance = profile.wallet.diamondBalance,
        profileRevision = profile.revision,
        profile = profile,
        record = saved,
      }
    end

    local alreadyRecorded
    if verdict.evidenceKind == repair_ledger.EVIDENCE_KINDS.MONOTONIC_CUMULATIVE_COUNT then
      local versionKey = resolve_cumulative_keys(item, verdict, params)
      local currentCount = math.floor(tonumber(profile.entitlements.creditedCounts[businessId .. ":" .. versionKey]) or 0)
      alreadyRecorded = currentCount >= verdict.observedCumulativeCount
    else
      alreadyRecorded = has_delivery_recorded(profile, businessId, originalDeliveryId)
    end
    if alreadyRecorded then
      local saved = self:_transition_and_save(record, {
        toStatus = repair_ledger.STATUS.CLOSED,
        reason = "already_credited_confirmed_by_readback",
        actor = "asset_repair",
        nowSeconds = nowSeconds,
        profileRevision = profile.revision,
        originalDeliveryId = originalDeliveryId,
        resolution = {
          code = repair_ledger.RESOLUTION_CODES.ALREADY_CREDITED_DISPLAY_RESTORED,
          summary = "未知提交回读确认原交付早前已入账，本次未新写入仅恢复显示",
          originalDeliveryId = originalDeliveryId,
          appliedDeltaDiamonds = 0,
          confirmedByUncachedReadback = true,
        },
      })
      return {
        ok = true,
        mutated = false,
        credited = false,
        alreadyCredited = true,
        confirmedByReadback = true,
        deltaDiamonds = 0,
        deltaBeri = 0,
        diamondBalance = profile.wallet.diamondBalance,
        profileRevision = profile.revision,
        profile = profile,
        record = saved,
      }
    end
  end

  local saved = self:_transition_and_save(record, {
    toStatus = repair_ledger.STATUS.PENDING_VERIFICATION,
    reason = "unknown_commit_unconfirmed_after_readback",
    actor = "asset_repair",
    nowSeconds = nowSeconds,
    originalDeliveryId = originalDeliveryId,
  })
  return {
    ok = false,
    mutated = false,
    credited = false,
    alreadyCredited = false,
    deltaDiamonds = 0,
    reason = "unknown_commit_unconfirmed",
    record = saved,
  }
end

local function resolve_duplicate_payment_noop(self, baseRecord, accountKey, originalDeliveryId, detail, nowSeconds)
  local latestRead = self.profileStore:read_account_profile({
    accountKey = accountKey,
    nowSeconds = nowSeconds,
  })
  local latestProfile = latestRead.ok and latestRead.record or nil
  local saved = self:_transition_and_save(baseRecord, {
    toStatus = repair_ledger.STATUS.CLOSED,
    reason = detail or "duplicate_delivery_noop",
    actor = "asset_repair",
    nowSeconds = nowSeconds,
    profileRevision = latestProfile and latestProfile.revision or baseRecord.profileRevision,
    originalDeliveryId = originalDeliveryId,
    resolution = {
      code = repair_ledger.RESOLUTION_CODES.ALREADY_CREDITED_DISPLAY_RESTORED,
      summary = "原交付依据已入账或累计读数无新增，仅恢复显示不重复入账",
      originalDeliveryId = originalDeliveryId,
      appliedDeltaDiamonds = 0,
      appliedDeltaBeri = 0,
    },
  })
  return {
    ok = true,
    mutated = false,
    credited = false,
    alreadyCredited = true,
    deltaDiamonds = 0,
    deltaBeri = 0,
    diamondBalance = latestProfile and latestProfile.wallet.diamondBalance or nil,
    profileRevision = latestProfile and latestProfile.revision or nil,
    profile = latestProfile,
    record = saved,
  }
end

local function finalize_payment_commit(self, baseRecord, commitRes, originalDeliveryId, nowSeconds)
  local isReplay = commitRes.idempotentReplay == true
  local opResult = type(commitRes.opResult) == "table" and commitRes.opResult or {}
  local resolutionCode = isReplay
    and repair_ledger.RESOLUTION_CODES.ALREADY_CREDITED_DISPLAY_RESTORED
    or repair_ledger.RESOLUTION_CODES.CREDITED_BY_ORIGINAL_DELIVERY
  local deltaDiamonds = isReplay and 0 or (opResult.deltaDiamonds or 0)
  local deltaBeri = isReplay and 0 or (opResult.deltaBeri or 0)
  local saved = self:_transition_and_save(baseRecord, {
    toStatus = repair_ledger.STATUS.CLOSED,
    reason = isReplay and "idempotent_replay_noop" or "credited_by_original_delivery",
    actor = "asset_repair",
    nowSeconds = nowSeconds,
    profileRevision = commitRes.revision,
    originalDeliveryId = originalDeliveryId,
    resolution = {
      code = resolutionCode,
      summary = isReplay and "操作重放仅恢复显示" or "按原交付依据完成补发",
      originalDeliveryId = originalDeliveryId,
      appliedDeltaDiamonds = deltaDiamonds,
      appliedDeltaBeri = deltaBeri,
    },
  })
  return {
    ok = true,
    mutated = not isReplay,
    credited = not isReplay,
    alreadyCredited = isReplay,
    deltaDiamonds = deltaDiamonds,
    deltaBeri = deltaBeri,
    deltaUnits = isReplay and 0 or (opResult.deltaUnits or 0),
    diamondBalance = commitRes.profile.wallet.diamondBalance,
    profileRevision = commitRes.revision,
    profile = commitRes.profile,
    record = saved,
  }
end

---支付到账未知或重复回调修复：按商品模式分流（数量型/永久权益/可靠累计份数），共用主档去重依据，支持无缓存回读与离线待办。
---@param params table
---@return table
function RepairMethods:reconcile_payment_delivery(params)
  assert(type(params) == "table", "params must be a table")
  local nowSeconds = is_finite_number(params.nowSeconds) and params.nowSeconds or 0
  local writable, existingOrReject = self:_check_repair_id_writable(
    params.repairId,
    params._resumeFromOfflineTodo == true
  )
  if not writable then
    return existingOrReject
  end
  if is_non_empty_string(params.accountKey) and self:is_account_frozen(params.accountKey) then
    return { ok = false, mutated = false, credited = false, reason = "account_transactions_frozen" }
  end

  local businessId = params.businessId or catalog.BUSINESS_IDS.DIAMOND_100
  local item = catalog.find_by_business_id(self.envCatalog, businessId)
  if not item then
    return { ok = false, mutated = false, credited = false, reason = "invalid_business_id" }
  end

  local units = params.units == nil and 1 or params.units
  if not is_positive_integer(units) then
    return { ok = false, mutated = false, credited = false, reason = "invalid_units" }
  end
  if is_permanent_item(item) and units ~= 1 then
    return { ok = false, mutated = false, credited = false, reason = "permanent_item_units_must_be_one" }
  end

  local baseRecord = existingOrReject
  if not baseRecord then
    local createErr
    baseRecord, createErr = repair_ledger.create_record({
      repairId = params.repairId,
      accountKey = params.accountKey,
      environment = params.environment or self.environment,
      anomalyType = repair_ledger.ANOMALY_TYPES.PAYMENT_UNKNOWN_OR_DUPLICATE,
      businessId = businessId,
      originalDeliveryId = params.originalDeliveryId,
      profileRevision = params.expectedRevision or 0,
      knownDelta = build_payment_known_delta(item, units),
      sourceChannel = params.sourceChannel or repair_ledger.SOURCE_CHANNELS.MANUAL_AUDIT,
      evidence = params.evidence,
      nowSeconds = nowSeconds,
    })
    if not baseRecord then
      return { ok = false, mutated = false, credited = false, reason = createErr }
    end
  end

  local verdict = repair_ledger.evaluate_delivery_evidence(params.evidence, params.originalDeliveryId)
  if not verdict.trusted then
    local saved = self:_transition_and_save(baseRecord, {
      toStatus = repair_ledger.STATUS.PENDING_VERIFICATION,
      reason = verdict.reason,
      actor = "evidence_guard",
      nowSeconds = nowSeconds,
      resolution = {
        code = repair_ledger.RESOLUTION_CODES.HELD_PENDING_VERIFICATION,
        summary = "凭据不可作为交付证明，已保留待核对且禁止入账",
        reason = verdict.reason,
      },
    })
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

  local isCumulative = verdict.evidenceKind == repair_ledger.EVIDENCE_KINDS.MONOTONIC_CUMULATIVE_COUNT
  if isCumulative and is_permanent_item(item) then
    return { ok = false, mutated = false, credited = false, reason = "cumulative_basis_unsupported_for_permanent" }
  end

  local originalDeliveryId = verdict.originalDeliveryId
  if is_offline_account(self.profileStore, params.accountKey, params.entryId, params.deferIfOffline) then
    return self:_enqueue_offline_todo(baseRecord, "payment_delivery", params, nowSeconds, {
      originalDeliveryId = originalDeliveryId,
      units = units,
      evidence = params.evidence,
    })
  end

  local opSuffix = isCumulative
    and ("cum:" .. tostring(verdict.observedCumulativeCount))
    or tostring(originalDeliveryId)
  local opId = "repair:pay:" .. params.repairId .. ":" .. businessId .. ":" .. opSuffix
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
        local creditRes
        if isCumulative then
          creditRes = apply_cumulative_delivery_in_draft(draft, item, verdict, params, nowSeconds)
        elseif is_permanent_item(item) then
          creditRes = apply_permanent_delivery_in_draft(draft, item, originalDeliveryId, nowSeconds)
        else
          creditRes = diamond_ledger.apply_unique_delivery(draft, item, {
            deliveryId = originalDeliveryId,
            units = units,
            commodityVersion = params.commodityVersion,
          }, params.sourceKey, nowSeconds)
          if creditRes.applied then
            creditRes.deltaBeri = (creditRes.deltaUnits or 0) * (item.beriPerUnit or 0)
            creditRes.deltaReviveNow = businessId == "revive_now" and (creditRes.deltaUnits or 0) or 0
            creditRes.deltaReviveSafe = businessId == "revive_safe" and (creditRes.deltaUnits or 0) or 0
          end
        end
        if not creditRes.applied then
          return false, creditRes.reason
        end
        return true, {
          deltaUnits = creditRes.deltaUnits or 0,
          deltaDiamonds = creditRes.deltaDiamonds or 0,
          deltaBeri = creditRes.deltaBeri or 0,
          deltaReviveNow = creditRes.deltaReviveNow or 0,
          deltaReviveSafe = creditRes.deltaReviveSafe or 0,
          originalDeliveryId = originalDeliveryId,
          repairId = params.repairId,
          sourceChannel = baseRecord.sourceChannel,
          diamondBalance = draft.wallet.diamondBalance,
        }
      end,
    }, nowSeconds)
  end)

  if commitRes.status == profile_schema.COMMIT_STATUS.UNKNOWN then
    return verify_unknown_delivery_readback(self, baseRecord, params, item, verdict, opId, nowSeconds)
  end

  if not commitRes.ok then
    if commitRes.reason == profile_schema.CANCEL_REASON.ABORTED_BY_MUTATOR
      and (commitRes.detail == "duplicate_delivery_noop" or commitRes.detail == "count_regression_noop") then
      return resolve_duplicate_payment_noop(
        self,
        baseRecord,
        params.accountKey,
        originalDeliveryId,
        commitRes.detail,
        nowSeconds
      )
    end
    return {
      ok = false,
      mutated = false,
      credited = false,
      alreadyCredited = false,
      deltaDiamonds = 0,
      reason = extract_commit_fail_reason(commitRes, "repair_failed"),
      record = self:_save_record(baseRecord),
    }
  end

  return finalize_payment_commit(self, baseRecord, commitRes, originalDeliveryId, nowSeconds)
end

function RepairMethods:_dispatch_offline_todo(todo, entryId, nowSeconds)
  local replayParams = type(todo.actionParams) == "table" and profile_schema.deep_copy(todo.actionParams) or {}
  replayParams.accountKey = todo.accountKey
  replayParams.entryId = entryId
  replayParams.environment = todo.environment
  replayParams.deferIfOffline = false
  replayParams.nowSeconds = nowSeconds
  replayParams._resumeFromOfflineTodo = true
  if todo._historyRankSync ~= nil then
    replayParams.historyRankSync = todo._historyRankSync
  end
  if todo._rawStorage ~= nil then
    replayParams.rawStorage = todo._rawStorage
  end

  local actionType = todo.actionType or "payment_delivery"
  if actionType == "payment_delivery" then
    replayParams.repairId = todo.repairId
    replayParams.businessId = replayParams.businessId or todo.businessId
    replayParams.originalDeliveryId = replayParams.originalDeliveryId or todo.originalDeliveryId
    replayParams.units = replayParams.units or todo.units
    replayParams.evidence = replayParams.evidence or todo.evidence
    replayParams.sourceChannel = repair_ledger.SOURCE_CHANNELS.OFFLINE_TODO_FLUSH
    return self:reconcile_payment_delivery(replayParams)
  end
  if actionType == "revocation_or_adjustment" then
    replayParams.repairId = todo.repairId
    replayParams.sourceChannel = repair_ledger.SOURCE_CHANNELS.OFFLINE_TODO_FLUSH
    return self:handle_revocation_or_adjustment(replayParams)
  end
  if actionType == "manual_ruling" then
    replayParams.repairId = todo.repairId
    return self:resolve_manual_ruling(replayParams)
  end
  if actionType == "compensation" then
    replayParams.repairId = todo.repairId
    return self:grant_compensation(replayParams)
  end
  if actionType == "profile_recovery" then
    replayParams.repairId = todo.repairId
    return self:recover_corrupted_profile_and_rebuild_ranks(replayParams)
  end
  return { ok = false, reason = "unsupported_offline_todo_action" }
end

---账号取得合法写入权后，按登记顺序串行回放离线队列中全部类型待办。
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
      local res = self:_dispatch_offline_todo(todo, entryId, nowSeconds)
      results[#results + 1] = { todoId = todo.todoId, actionType = todo.actionType, result = res }
      if res.ok then
        todo.status = "done"
        appliedCount = appliedCount + 1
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

local function resolve_revocation_amounts(item, params, revokedUnits)
  local businessId = item.businessId
  local isPerm = is_permanent_item(item)
  local diamonds = params.revokedDiamonds ~= nil
    and params.revokedDiamonds
    or (not isPerm and ((item.diamondPerUnit or 0) * revokedUnits) or 0)
  local beri = params.revokedBeri ~= nil
    and params.revokedBeri
    or (not isPerm and ((item.beriPerUnit or 0) * revokedUnits) or 0)
  local reviveNow = params.revokedReviveNow ~= nil
    and params.revokedReviveNow
    or (businessId == "revive_now" and revokedUnits or 0)
  local reviveSafe = params.revokedReviveSafe ~= nil
    and params.revokedReviveSafe
    or (businessId == "revive_safe" and revokedUnits or 0)

  if not is_non_negative_integer(diamonds) then
    return nil, "invalid_revoked_diamonds"
  end
  if not is_non_negative_integer(beri) then
    return nil, "invalid_revoked_beri"
  end
  if not is_non_negative_integer(reviveNow) or not is_non_negative_integer(reviveSafe) then
    return nil, "invalid_revoked_revive_count"
  end
  if not isPerm and diamonds == 0 and beri == 0 and reviveNow == 0 and reviveSafe == 0 then
    return nil, "invalid_revoked_amount"
  end

  return {
    diamonds = math.floor(diamonds),
    beri = math.floor(beri),
    reviveNow = math.floor(reviveNow),
    reviveSafe = math.floor(reviveSafe),
    isPermanent = isPerm,
  }, nil
end

local function write_revocation_entry(draft, existingRev, params, businessId, revokedUnits, amounts, preview, shouldDebit, beforeSnap, nowSeconds)
  local nextStatus = shouldDebit and "revocation_debited" or "suspended_for_manual_ruling"
  if existingRev then
    existingRev.repairId = params.repairId
    existingRev.businessId = businessId
    existingRev.originalDeliveryId = params.originalDeliveryId or existingRev.originalDeliveryId
    existingRev.revokedUnits = revokedUnits
    existingRev.revokedDiamonds = amounts.diamonds
    existingRev.revokedBeri = amounts.beri
    existingRev.revokedReviveNow = amounts.reviveNow
    existingRev.revokedReviveSafe = amounts.reviveSafe
    existingRev.platformResultVerified = params.platformResultVerified == true
    existingRev.disputed = params.disputed == true
    existingRev.involvesSpentBalance = preview.involvesSpentBalance == true
    existingRev.observedDiamondBalance = beforeSnap.diamonds
    existingRev.balanceAfter = draft.wallet.diamondBalance
    existingRev.beriAfter = draft.wallet.beriBalance
    existingRev.adjustmentApplied = shouldDebit
    existingRev.status = nextStatus
    existingRev.processedAtSeconds = nowSeconds
    return
  end

  draft.entitlements.revocationRecords[#draft.entitlements.revocationRecords + 1] = {
    revocationId = params.revocationId,
    repairId = params.repairId,
    businessId = businessId,
    originalDeliveryId = params.originalDeliveryId,
    revokedUnits = revokedUnits,
    revokedDiamonds = amounts.diamonds,
    revokedBeri = amounts.beri,
    revokedReviveNow = amounts.reviveNow,
    revokedReviveSafe = amounts.reviveSafe,
    platformResultVerified = params.platformResultVerified == true,
    disputed = params.disputed == true,
    involvesSpentBalance = preview.involvesSpentBalance == true,
    observedDiamondBalance = beforeSnap.diamonds,
    balanceAfter = draft.wallet.diamondBalance,
    beriAfter = draft.wallet.beriBalance,
    adjustmentApplied = shouldDebit,
    status = nextStatus,
    recordedAtSeconds = nowSeconds,
  }
end

---多发、错扣与平台撤销处理：全商品单账号试算前置，兼容既有原始撤销记录，已消费、未核实、争议或永久权益撤销挂起冻结。
---@param params table
---@return table
function RepairMethods:handle_revocation_or_adjustment(params)
  assert(type(params) == "table", "params must be a table")
  local nowSeconds = is_finite_number(params.nowSeconds) and params.nowSeconds or 0
  local writable, existingOrReject = self:_check_repair_id_writable(
    params.repairId,
    params._resumeFromOfflineTodo == true
  )
  if not writable then
    return existingOrReject
  end
  if is_non_empty_string(params.accountKey) and self:is_account_frozen(params.accountKey) then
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
  local amounts, amountErr = resolve_revocation_amounts(item, params, revokedUnits)
  if not amounts then
    return { ok = false, suspended = false, reason = amountErr }
  end

  local baseRecord = existingOrReject
  if not baseRecord then
    local createErr
    baseRecord, createErr = repair_ledger.create_record({
      repairId = params.repairId,
      accountKey = params.accountKey,
      environment = params.environment or self.environment,
      anomalyType = repair_ledger.ANOMALY_TYPES.OVERGRANT_MISDEBIT_OR_REVOCATION,
      businessId = businessId,
      originalDeliveryId = params.originalDeliveryId,
      profileRevision = params.expectedRevision or 0,
      knownDelta = {
        diamonds = -amounts.diamonds,
        beri = -amounts.beri,
        units = -revokedUnits,
        reviveNow = -amounts.reviveNow,
        reviveSafe = -amounts.reviveSafe,
      },
      sourceChannel = params.sourceChannel or repair_ledger.SOURCE_CHANNELS.MANUAL_AUDIT,
      nowSeconds = nowSeconds,
    })
    if not baseRecord then
      return { ok = false, suspended = false, reason = createErr }
    end
  end

  if is_offline_account(self.profileStore, params.accountKey, params.entryId, params.deferIfOffline) then
    return self:_enqueue_offline_todo(baseRecord, "revocation_or_adjustment", params, nowSeconds, {
      originalDeliveryId = params.originalDeliveryId,
      units = revokedUnits,
    })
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
        local existingRev = find_revocation_record(draft, params.revocationId)
        if existingRev ~= nil and existingRev.status ~= RECORDED_NO_GUESS_STATUS then
          return false, "revocation_already_recorded"
        end

        local preview = repair_ledger.preview_manual_adjustment(draft, {
          accountKey = params.accountKey,
          environment = baseRecord.environment,
          expectedRevision = params.expectedRevision,
          deltaDiamonds = -amounts.diamonds,
          deltaBeri = -amounts.beri,
          deltaReviveNow = -amounts.reviveNow,
          deltaReviveSafe = -amounts.reviveSafe,
          revokePermanentEntitlement = amounts.isPermanent,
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
        local beforeSnap = {
          diamonds = draft.wallet.diamondBalance,
          beri = draft.wallet.beriBalance,
        }
        if shouldDebit then
          draft.wallet.diamondBalance = draft.wallet.diamondBalance - amounts.diamonds
          draft.wallet.beriBalance = draft.wallet.beriBalance - amounts.beri
          draft.reviveCounts.revive_now = draft.reviveCounts.revive_now - amounts.reviveNow
          draft.reviveCounts.revive_safe = draft.reviveCounts.revive_safe - amounts.reviveSafe
        end

        -- 保留原始购买凭据与完整撤销调整记录，绝不擦除历史凭据或 creditedCounts。
        write_revocation_entry(
          draft,
          existingRev,
          params,
          businessId,
          revokedUnits,
          amounts,
          preview,
          shouldDebit,
          beforeSnap,
          nowSeconds
        )
        return true, {
          revocationId = params.revocationId,
          debited = shouldDebit,
          suspended = not shouldDebit,
          involvesSpentBalance = preview.involvesSpentBalance == true,
          suspendReason = preview.reason,
          diamondBalance = draft.wallet.diamondBalance,
          beriBalance = draft.wallet.beriBalance,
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
    self:_add_freeze_lock(params.accountKey, "revocation:" .. params.repairId, {
      category = "revocation",
      repairId = params.repairId,
      revocationId = params.revocationId,
      reason = opResult.suspendReason or "suspended_for_manual_ruling",
      frozenAtSeconds = nowSeconds,
    })
    local saved = self:_transition_and_save(baseRecord, {
      toStatus = repair_ledger.STATUS.SUSPENDED_FOR_MANUAL_RULING,
      reason = opResult.suspendReason or "spent_or_disputed_revocation",
      actor = "asset_repair",
      nowSeconds = nowSeconds,
      profileRevision = commitRes.revision,
      suspendedTransactions = { params.revocationId },
      resolution = {
        code = repair_ledger.RESOLUTION_CODES.SUSPENDED_SPENT_DISPUTE,
        summary = "余额已消费、未核实、存在争议或涉及永久权益，已暂停交易并挂起留待人工裁定",
        revocationId = params.revocationId,
      },
    })
    return {
      ok = true,
      suspended = true,
      debited = false,
      involvesSpentBalance = opResult.involvesSpentBalance == true,
      diamondBalance = commitRes.profile.wallet.diamondBalance,
      beriBalance = commitRes.profile.wallet.beriBalance,
      profileRevision = commitRes.revision,
      profile = commitRes.profile,
      record = saved,
    }
  end

  local saved = self:_transition_and_save(baseRecord, {
    toStatus = repair_ledger.STATUS.CLOSED,
    reason = "revocation_debited",
    actor = "asset_repair",
    nowSeconds = nowSeconds,
    profileRevision = commitRes.revision,
    platformResultVerified = true,
    resolution = {
      code = repair_ledger.RESOLUTION_CODES.REVOCATION_DEBITED,
      summary = "核实平台撤销结果且余额充足，已完成扣回并保留原记录",
      revocationId = params.revocationId,
      platformResultVerified = true,
      debitedDiamonds = amounts.diamonds,
      debitedBeri = amounts.beri,
      debitedReviveNow = amounts.reviveNow,
      debitedReviveSafe = amounts.reviveSafe,
    },
  })
  return {
    ok = true,
    suspended = false,
    debited = true,
    involvesSpentBalance = false,
    diamondBalance = commitRes.profile.wallet.diamondBalance,
    beriBalance = commitRes.profile.wallet.beriBalance,
    profileRevision = commitRes.revision,
    profile = commitRes.profile,
    record = saved,
  }
end

local function validate_ruling_debits(decision, params)
  if decision == "waive" then
    return { diamonds = 0, beri = 0, reviveNow = 0, reviveSafe = 0 }, nil
  end
  local diamonds = params.debitDiamonds or 0
  local beri = params.debitBeri or 0
  local reviveNow = params.debitReviveNow or 0
  local reviveSafe = params.debitReviveSafe or 0
  if not is_non_negative_integer(diamonds) then
    return nil, "invalid_debit_diamonds"
  end
  if not is_non_negative_integer(beri) then
    return nil, "invalid_debit_beri"
  end
  if not is_non_negative_integer(reviveNow) or not is_non_negative_integer(reviveSafe) then
    return nil, "invalid_debit_revive_count"
  end
  if diamonds + beri + reviveNow + reviveSafe <= 0 then
    return nil, "debit_amount_required"
  end
  return {
    diamonds = math.floor(diamonds),
    beri = math.floor(beri),
    reviveNow = math.floor(reviveNow),
    reviveSafe = math.floor(reviveSafe),
  }, nil
end

---人工裁定挂起争议撤销：按 rulingId 严格幂等，同步回写主档 revocationRecords，仅解除本次撤销锁。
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
  if existing.status ~= repair_ledger.STATUS.SUSPENDED_FOR_MANUAL_RULING
    and not (params._resumeFromOfflineTodo == true and existing.status == repair_ledger.STATUS.OFFLINE_QUEUED) then
    return { ok = false, reason = "record_not_suspended" }
  end

  local decision = params.decision
  if decision ~= "waive" and decision ~= "partial_debit" and decision ~= "full_debit" then
    return { ok = false, reason = "invalid_ruling_decision" }
  end
  local debits, debitErr = validate_ruling_debits(decision, params)
  if not debits then
    return { ok = false, reason = debitErr }
  end

  if is_offline_account(self.profileStore, params.accountKey, params.entryId, params.deferIfOffline) then
    return self:_enqueue_offline_todo(existing, "manual_ruling", params, nowSeconds, {})
  end

  local targetRevocationId = params.revocationId
    or (type(existing.suspendedTransactions) == "table" and existing.suspendedTransactions[1])
    or nil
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
        if debits.diamonds > draft.wallet.diamondBalance
          or debits.beri > draft.wallet.beriBalance
          or debits.reviveNow > draft.reviveCounts.revive_now
          or debits.reviveSafe > draft.reviveCounts.revive_safe then
          return false, "insufficient_balance_for_ruling"
        end
        draft.wallet.diamondBalance = draft.wallet.diamondBalance - debits.diamonds
        draft.wallet.beriBalance = draft.wallet.beriBalance - debits.beri
        draft.reviveCounts.revive_now = draft.reviveCounts.revive_now - debits.reviveNow
        draft.reviveCounts.revive_safe = draft.reviveCounts.revive_safe - debits.reviveSafe
        draft.assetRepairRulings[params.rulingId] = {
          rulingId = params.rulingId,
          repairId = params.repairId,
          decision = decision,
          debitDiamonds = debits.diamonds,
          debitBeri = debits.beri,
          debitReviveNow = debits.reviveNow,
          debitReviveSafe = debits.reviveSafe,
          decidedBy = params.decidedBy,
          reason = params.reason,
          decidedAtSeconds = nowSeconds,
        }
        local revRecord = find_revocation_record_for_ruling(draft, targetRevocationId, params.repairId)
        if revRecord then
          revRecord.status = decision == "waive" and "manual_ruling_waived" or "manual_ruling_adjusted"
          revRecord.adjustmentApplied = (debits.diamonds + debits.beri + debits.reviveNow + debits.reviveSafe) > 0
          revRecord.rulingId = params.rulingId
          revRecord.rulingDecision = decision
          revRecord.rulingDecidedAtSeconds = nowSeconds
          revRecord.balanceAfter = draft.wallet.diamondBalance
          revRecord.beriAfter = draft.wallet.beriBalance
        end
        return true, {
          rulingId = params.rulingId,
          decision = decision,
          debitDiamonds = debits.diamonds,
          debitBeri = debits.beri,
          diamondBalance = draft.wallet.diamondBalance,
        }
      end,
    }, nowSeconds)
  end)

  if not commitRes.ok then
    return { ok = false, reason = extract_commit_fail_reason(commitRes, "ruling_failed") }
  end

  -- 仅解除本条撤销挂起锁，绝不误解冻同账号下的主档损坏锁或其他未决撤销锁。
  self:_remove_freeze_lock(params.accountKey, "revocation:" .. params.repairId)
  local resCode = decision == "waive"
    and repair_ledger.RESOLUTION_CODES.MANUAL_RULING_WAIVED
    or repair_ledger.RESOLUTION_CODES.MANUAL_RULING_ADJUSTED
  local saved = self:_transition_and_save(existing, {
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
      debitedDiamonds = debits.diamonds,
      debitedBeri = debits.beri,
      debitedReviveNow = debits.reviveNow,
      debitedReviveSafe = debits.reviveSafe,
      decidedBy = params.decidedBy,
    },
  })
  return {
    ok = true,
    alreadyApplied = commitRes.idempotentReplay == true,
    diamondBalance = commitRes.profile.wallet.diamondBalance,
    beriBalance = commitRes.profile.wallet.beriBalance,
    profileRevision = commitRes.revision,
    profile = commitRes.profile,
    record = saved,
  }
end

---额外一次性补偿发放：强制冻结守卫、单列原因与一次性编号，按 compensationId 防重并支持离线待办。
---@param params table
---@return table
function RepairMethods:grant_compensation(params)
  assert(type(params) == "table", "params must be a table")
  local nowSeconds = is_finite_number(params.nowSeconds) and params.nowSeconds or 0
  local writable, existingOrReject = self:_check_repair_id_writable(
    params.repairId,
    params._resumeFromOfflineTodo == true
  )
  if not writable then
    return existingOrReject
  end
  if is_non_empty_string(params.accountKey) and self:is_account_frozen(params.accountKey) then
    return { ok = false, credited = false, reason = "account_transactions_frozen" }
  end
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
  diamonds = math.floor(diamonds)
  beri = math.floor(beri)

  local baseRecord = existingOrReject
  if not baseRecord then
    local createErr
    baseRecord, createErr = repair_ledger.create_record({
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
  end

  if is_offline_account(self.profileStore, params.accountKey, params.entryId, params.deferIfOffline) then
    return self:_enqueue_offline_todo(baseRecord, "compensation", params, nowSeconds, {})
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
      local savedDup = self:_transition_and_save(baseRecord, {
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
      })
      return {
        ok = true,
        credited = false,
        alreadyGranted = true,
        diamondBalance = latestProfile and latestProfile.wallet.diamondBalance or nil,
        profileRevision = latestProfile and latestProfile.revision or nil,
        record = savedDup,
      }
    end
    return {
      ok = false,
      credited = false,
      reason = extract_commit_fail_reason(commitRes, "compensation_failed"),
      record = self:_save_record(baseRecord),
    }
  end

  local isReplay = commitRes.idempotentReplay == true
  local saved = self:_transition_and_save(baseRecord, {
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
  })
  return {
    ok = true,
    credited = not isReplay,
    alreadyGranted = isReplay,
    diamondBalance = commitRes.profile.wallet.diamondBalance,
    profileRevision = commitRes.revision,
    profile = commitRes.profile,
    record = saved,
  }
end

local function validate_death_settlement_entry(victimProfile, matchedDeath, params, discrepancies)
  local mode = matchedDeath.settlementMode or matchedDeath.route
  local spent = matchedDeath.spentReviveCount
  if mode == "normal" then
    if spent ~= nil and spent ~= 0 then
      discrepancies[#discrepancies + 1] = "normal_revive_spent_count_mismatch"
    end
  elseif mode == "revive_now" or mode == "revive_safe" then
    if spent ~= 1 then
      discrepancies[#discrepancies + 1] = "paid_revive_spent_count_mismatch"
    end
  else
    discrepancies[#discrepancies + 1] = "invalid_settlement_mode"
  end

  local growth = victimProfile.growth
  if type(growth) == "table" and not growth_rules.valid_selection(growth) then
    discrepancies[#discrepancies + 1] = "victim_growth_selection_invalid"
  end

  local bp = matchedDeath.beforePenalty
  if type(bp) == "table" then
    local bpValid = is_positive_integer(bp.level)
      and bp.level <= growth_rules.MAX_LEVEL
      and is_non_negative_integer(bp.xpQuarters)
      and bp.xpQuarters <= growth_rules.level_info(math.floor(bp.level)).xpToNext * 4
    if not bpValid then
      discrepancies[#discrepancies + 1] = "invalid_before_penalty_snapshot"
    elseif mode == "revive_safe" then
      if matchedDeath.removedSkill ~= nil then
        discrepancies[#discrepancies + 1] = "safe_revive_unexpected_skill_removal"
      end
      if type(growth) == "table" and is_positive_integer(growth.level)
        and victimProfile.deathHistory[#victimProfile.deathHistory] == matchedDeath
        and growth.level < bp.level then
        discrepancies[#discrepancies + 1] = "safe_revive_unexpected_level_drop"
      end
    elseif mode == "normal" or mode == "revive_now" then
      if matchedDeath.removedSkill ~= nil then
        if not is_positive_integer(matchedDeath.removedSkill)
          or growth_rules.skill_info(math.floor(matchedDeath.removedSkill)) == nil then
          discrepancies[#discrepancies + 1] = "invalid_removed_skill"
        elseif type(bp.skills) == "table" and #bp.skills > 0
          and matchedDeath.removedSkill ~= bp.skills[#bp.skills] then
          discrepancies[#discrepancies + 1] = "removed_skill_order_mismatch"
        end
      end
      local rewards = params.postDeathRewards or matchedDeath.postDeathRewards
      local hasPostRewards = type(rewards) == "table" and #rewards > 0
      if bp.level > 1 and type(growth) == "table" and is_positive_integer(growth.level)
        and not hasPostRewards
        and params.subsequentLevelUps ~= true
        and victimProfile.deathHistory[#victimProfile.deathHistory] == matchedDeath
        and growth.level > bp.level - 1 then
        discrepancies[#discrepancies + 1] = "missing_level_penalty"
      end
    end
  end

  local postRewards = params.postDeathRewards or matchedDeath.postDeathRewards
  if type(postRewards) == "table" then
    local prevOrder = -1
    for index = 1, #postRewards do
      local reward = postRewards[index]
      if type(reward) ~= "table" or not is_non_negative_integer(reward.xpQuarters) then
        discrepancies[#discrepancies + 1] = "invalid_post_death_reward"
      else
        if reward.hitOrder ~= nil then
          if not is_non_negative_integer(reward.hitOrder)
            or (matchedDeath.hitOrder ~= nil and reward.hitOrder < matchedDeath.hitOrder)
            or reward.hitOrder < prevOrder then
            discrepancies[#discrepancies + 1] = "post_death_reward_hit_order_invalid"
          else
            prevOrder = reward.hitOrder
          end
        end
        if reward.eventType == kill_settlement.EVENT_TYPE.CREDIT and is_non_empty_string(reward.businessId) then
          local rec = kill_settlement.find_record(
            victimProfile.reconciliation and victimProfile.reconciliation.incomingKills,
            reward.businessId
          )
          if not rec then
            discrepancies[#discrepancies + 1] = "post_death_reward_record_missing"
          end
        end
      end
    end
  end

  if type(params.waitPeriodPurchases) == "table" then
    local ops = type(victimProfile.processedOps) == "table" and victimProfile.processedOps or {}
    local ent = type(victimProfile.entitlements) == "table" and victimProfile.entitlements or {}
    for index = 1, #params.waitPeriodPurchases do
      local purchase = params.waitPeriodPurchases[index]
      if type(purchase) == "table" then
        local preserved = false
        if is_non_empty_string(purchase.opId) and ops[purchase.opId] ~= nil then
          preserved = true
        elseif purchase.kind == "skin" and is_non_empty_string(purchase.businessId)
          and type(ent.skins) == "table" and ent.skins[purchase.businessId] ~= nil then
          preserved = true
        elseif purchase.kind == "pack" and is_non_empty_string(purchase.businessId)
          and type(ent.packs) == "table" and type(ent.packs[purchase.businessId]) == "table"
          and ent.packs[purchase.businessId].purchased == true then
          preserved = true
        elseif purchase.kind == "equipment" and is_positive_integer(purchase.itemId)
          and type(victimProfile.equipment) == "table" and type(victimProfile.equipment.owned) == "table" then
          for _, ownedId in ipairs(victimProfile.equipment.owned) do
            if ownedId == purchase.itemId then
              preserved = true
              break
            end
          end
        elseif is_non_empty_string(purchase.businessId) and is_non_empty_string(purchase.deliveryId)
          and has_delivery_recorded(victimProfile, purchase.businessId, purchase.deliveryId) then
          preserved = true
        end
        if not preserved then
          discrepancies[#discrepancies + 1] = "wait_period_purchase_missing:"
            .. tostring(purchase.opId or purchase.businessId or index)
        end
      end
    end
  end
end

local function validate_cross_server_kill_reconciliation(victimProfile, killerProfile, deathId, discrepancies)
  local outgoing = kill_settlement.find_record(
    victimProfile.reconciliation and victimProfile.reconciliation.outgoingDeaths,
    deathId
  )
  local incoming = killerProfile and kill_settlement.find_record(
    killerProfile.reconciliation and killerProfile.reconciliation.incomingKills,
    deathId
  ) or nil

  if outgoing == nil then
    if incoming ~= nil and incoming.status ~= kill_settlement.INCOMING.CANCELLED then
      discrepancies[#discrepancies + 1] = "phantom_killer_credit_without_victim_outgoing"
    end
    return
  end

  if type(killerProfile) ~= "table" then
    discrepancies[#discrepancies + 1] = "killer_profile_unavailable"
    return
  end

  if outgoing.killerAccountKey ~= nil and killerProfile.accountKey ~= nil
    and outgoing.killerAccountKey ~= killerProfile.accountKey then
    discrepancies[#discrepancies + 1] = "killer_account_mismatch"
  end

  if not incoming then
    discrepancies[#discrepancies + 1] = "missing_killer_credit"
    return
  end
  if incoming.status ~= kill_settlement.INCOMING.CREDITED then
    discrepancies[#discrepancies + 1] = "killer_credit_not_settled"
  end

  local okConfirm, confirmReason = kill_settlement.verify_victim_confirmation(victimProfile, incoming)
  if not okConfirm then
    if outgoing.hitOrder ~= nil and incoming.hitOrder ~= nil and outgoing.hitOrder ~= incoming.hitOrder then
      discrepancies[#discrepancies + 1] = "hit_order_mismatch"
    else
      discrepancies[#discrepancies + 1] = tostring(confirmReason)
    end
  end
end

---阵亡、击沉与成长错位对账：按 ADR-0005 对读双档，核查结算唯一性、复活扣次、技能惩罚、等待期采购与双向击沉收益。
---@param params table
---@return table
function RepairMethods:reconcile_death_mismatch(params)
  assert(type(params) == "table", "params must be a table")
  local nowSeconds = is_finite_number(params.nowSeconds) and params.nowSeconds or 0
  local writable, existingOrReject = self:_check_repair_id_writable(params.repairId, false)
  if not writable then
    return existingOrReject
  end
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

  if matchedDeath then
    validate_death_settlement_entry(victimProfile, matchedDeath, params, discrepancies)
  end
  validate_cross_server_kill_reconciliation(victimProfile, killerProfile, params.deathId, discrepancies)

  local consistent = #discrepancies == 0 and deathSettlementCount == 1
  local targetStatus = consistent and repair_ledger.STATUS.CLOSED or repair_ledger.STATUS.PENDING_VERIFICATION
  local saved = self:_transition_and_save(baseRecord, {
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
      summary = "双档对账发现阵亡、成长或击沉收益差额，已留待核对",
      deathId = params.deathId,
      discrepancies = profile_schema.deep_copy(discrepancies),
    },
  })

  return {
    ok = true,
    consistent = consistent,
    deathSettlementCount = deathSettlementCount,
    settlementMode = matchedDeath and matchedDeath.settlementMode or nil,
    discrepancies = discrepancies,
    record = saved,
  }
end

local function merge_skin_entry(targetSkins, skinId, incoming)
  if type(incoming) ~= "table" then
    return
  end
  local current = targetSkins[skinId]
  if type(current) ~= "table" then
    targetSkins[skinId] = profile_schema.deep_copy(incoming)
    return
  end
  current.paid = math.max(math.floor(tonumber(current.paid) or 0), math.floor(tonumber(incoming.paid) or 0))
  current.gold = current.gold == true or incoming.gold == true
  current.refunded = current.refunded == true or incoming.refunded == true
end

local function merge_pack_entry(targetPacks, packId, incoming)
  if type(incoming) ~= "table" then
    return
  end
  local current = targetPacks[packId]
  if type(current) ~= "table" then
    targetPacks[packId] = profile_schema.deep_copy(incoming)
    return
  end
  current.shown = current.shown == true or incoming.shown == true
  current.purchased = current.purchased == true or incoming.purchased == true
  current.granted = current.granted == true or incoming.granted == true
end

local function merge_delivery_evidence(targetEnt, existingEnt)
  if type(existingEnt) ~= "table" then
    return
  end
  if type(existingEnt.creditedCounts) == "table" then
    for key, val in pairs(existingEnt.creditedCounts) do
      if type(val) == "number" then
        local prev = tonumber(targetEnt.creditedCounts[key]) or 0
        targetEnt.creditedCounts[key] = math.max(prev, math.floor(val))
      end
    end
  end
  if type(existingEnt.deliveryEvidence) == "table" then
    for businessId, existingEv in pairs(existingEnt.deliveryEvidence) do
      if type(existingEv) == "table" then
        local targetEv = targetEnt.deliveryEvidence[businessId]
        if type(targetEv) ~= "table" then
          targetEnt.deliveryEvidence[businessId] = profile_schema.deep_copy(existingEv)
        else
          if type(existingEv.deliveries) == "table" then
            targetEv.deliveries = type(targetEv.deliveries) == "table" and targetEv.deliveries or {}
            for dlvId, proof in pairs(existingEv.deliveries) do
              if targetEv.deliveries[dlvId] == nil then
                targetEv.deliveries[dlvId] = profile_schema.deep_copy(proof)
              end
            end
          end
          if type(existingEv.bySource) == "table" then
            targetEv.bySource = type(targetEv.bySource) == "table" and targetEv.bySource or {}
            for srcKey, srcVal in pairs(existingEv.bySource) do
              if targetEv.bySource[srcKey] == nil then
                targetEv.bySource[srcKey] = profile_schema.deep_copy(srcVal)
              end
            end
          end
          if type(existingEv.versions) == "table" then
            targetEv.versions = type(targetEv.versions) == "table" and targetEv.versions or {}
            for verKey, verVal in pairs(existingEv.versions) do
              if targetEv.versions[verKey] == nil then
                targetEv.versions[verKey] = profile_schema.deep_copy(verVal)
              elseif type(verVal) == "table" and type(targetEv.versions[verKey]) == "table" then
                targetEv.versions[verKey].lastCreditedCount = math.max(
                  tonumber(targetEv.versions[verKey].lastCreditedCount) or 0,
                  tonumber(verVal.lastCreditedCount) or 0
                )
                targetEv.versions[verKey].highWaterObservedCount = math.max(
                  tonumber(targetEv.versions[verKey].highWaterObservedCount) or 0,
                  tonumber(verVal.highWaterObservedCount) or 0
                )
              end
            end
          end
        end
      end
    end
  end
  if existingEnt.autoAimOwned == true then
    targetEnt.autoAimOwned = true
  end
  if type(existingEnt.packs) == "table" then
    for packId, pack in pairs(existingEnt.packs) do
      merge_pack_entry(targetEnt.packs, packId, pack)
    end
  end
  if type(existingEnt.skins) == "table" then
    for skinId, skin in pairs(existingEnt.skins) do
      merge_skin_entry(targetEnt.skins, skinId, skin)
    end
  end
end

local function merge_sign_in_state(targetSign, existingSign)
  for dayKey, claimed in pairs(existingSign.claimedByDayKey) do
    if claimed == true then
      targetSign.claimedByDayKey[dayKey] = true
    end
  end

  local merged = {}
  local seenKeys = {}
  local function append_history(list)
    for index = 1, #list do
      local entry = list[index]
      if type(entry) == "table" then
        local dedupKey = is_non_empty_string(entry.dayKey) and ("k:" .. entry.dayKey)
          or (is_non_negative_integer(entry.dayIndex) and ("i:" .. tostring(math.floor(entry.dayIndex))))
          or ("pos:" .. tostring(#merged + 1))
        if not seenKeys[dedupKey] then
          seenKeys[dedupKey] = true
          merged[#merged + 1] = profile_schema.deep_copy(entry)
        end
      end
    end
  end
  append_history(targetSign.claimedHistory)
  append_history(existingSign.claimedHistory)

  table.sort(merged, function(a, b)
    local ai = is_non_negative_integer(a.dayIndex) and a.dayIndex or 0
    local bi = is_non_negative_integer(b.dayIndex) and b.dayIndex or 0
    if ai ~= bi then
      return ai < bi
    end
    return tostring(a.dayKey or "") < tostring(b.dayKey or "")
  end)

  if #merged > activity_catalog.SIGN_IN_MAX_DAYS then
    local trimmed = {}
    for index = 1, activity_catalog.SIGN_IN_MAX_DAYS do
      trimmed[index] = merged[index]
    end
    merged = trimmed
  end

  targetSign.claimedHistory = merged
  targetSign.claimedDays = #merged
  if #merged > 0 then
    local latest = merged[#merged]
    if is_non_negative_integer(latest.dayIndex) then
      targetSign.lastClaimDayIndex = math.floor(latest.dayIndex)
    end
    if is_non_empty_string(latest.dayKey) then
      targetSign.lastClaimDayKey = latest.dayKey
    end
  end
  if is_non_negative_integer(existingSign.lastClaimDayIndex)
    and (targetSign.lastClaimDayIndex == nil or existingSign.lastClaimDayIndex > targetSign.lastClaimDayIndex) then
    targetSign.lastClaimDayIndex = math.floor(existingSign.lastClaimDayIndex)
    if is_non_empty_string(existingSign.lastClaimDayKey) then
      targetSign.lastClaimDayKey = existingSign.lastClaimDayKey
    end
  end
end

local function merge_activity_state(backupActivity, existingActivity)
  local target = activity_ledger.new_state(normalize_activity_integers(backupActivity))
  if type(existingActivity) == "table" then
    local existing = activity_ledger.new_state(normalize_activity_integers(existingActivity))
    target.grantedTotals.diamonds = math.max(target.grantedTotals.diamonds, existing.grantedTotals.diamonds)
    target.grantedTotals.beri = math.max(target.grantedTotals.beri, existing.grantedTotals.beri)

    merge_sign_in_state(target.signIn, existing.signIn)

    for dayKey, entry in pairs(existing.dailyShare.claimedByDayKey) do
      if target.dailyShare.claimedByDayKey[dayKey] == nil then
        target.dailyShare.claimedByDayKey[dayKey] = profile_schema.deep_copy(entry)
      end
    end
    local uniqueShareDays = 0
    for _ in pairs(target.dailyShare.claimedByDayKey) do
      uniqueShareDays = uniqueShareDays + 1
    end
    target.dailyShare.claimedCount = math.max(
      target.dailyShare.claimedCount,
      existing.dailyShare.claimedCount,
      uniqueShareDays
    )

    for _, taskId in ipairs(activity_catalog.PERMANENT_TASK_ORDER) do
      target.permanentTasks.claimed[taskId] = target.permanentTasks.claimed[taskId] == true
        or existing.permanentTasks.claimed[taskId] == true
    end
    if target.permanentTasks.claimed.subscribe == true then
      target.permanentTasks.pendingVerification.subscribe = nil
    elseif target.permanentTasks.pendingVerification.subscribe == nil
      and type(existing.permanentTasks.pendingVerification.subscribe) == "table" then
      target.permanentTasks.pendingVerification.subscribe =
        profile_schema.deep_copy(existing.permanentTasks.pendingVerification.subscribe)
    end

    target.invite.highestObservedCount = math.max(
      target.invite.highestObservedCount,
      existing.invite.highestObservedCount
    )
    target.invite.totalGrantedDiamonds = math.max(
      target.invite.totalGrantedDiamonds,
      existing.invite.totalGrantedDiamonds
    )
    for threshold, claimed in pairs(existing.invite.claimedThresholds) do
      if claimed == true then
        target.invite.claimedThresholds[threshold] = true
      end
    end

    target.fanClub.claimedHighestLevel = math.max(
      target.fanClub.claimedHighestLevel,
      existing.fanClub.claimedHighestLevel
    )
    target.fanClub.highestObservedLevel = math.max(
      target.fanClub.highestObservedLevel,
      existing.fanClub.highestObservedLevel
    )
    target.fanClub.totalGrantedBeri = math.max(
      target.fanClub.totalGrantedBeri,
      existing.fanClub.totalGrantedBeri
    )
    if type(existing.fanClub.pendingVerification) == "table" then
      target.fanClub.pendingVerification = profile_schema.deep_copy(existing.fanClub.pendingVerification)
    end
    if type(target.fanClub.pendingVerification) == "table"
      and is_non_negative_integer(target.fanClub.pendingVerification.observedLevel)
      and target.fanClub.claimedHighestLevel >= target.fanClub.pendingVerification.observedLevel then
      target.fanClub.pendingVerification = nil
    end
  end
  target.wallet = nil
  return target
end

local function merge_history_rank_state(backupRank, existingRank, maxRevision)
  local cap = math.max(0, math.floor(tonumber(maxRevision) or 0))
  local b = type(backupRank) == "table" and backupRank or nil
  local e = type(existingRank) == "table" and existingRank or nil
  local bBoard = b and type(b.boardRevisions) == "table" and b.boardRevisions or {}
  local eBoard = e and type(e.boardRevisions) == "table" and e.boardRevisions or {}
  local bSynced = b and type(b.syncedRevisions) == "table" and b.syncedRevisions or {}
  local eSynced = e and type(e.syncedRevisions) == "table" and e.syncedRevisions or {}

  local boardRevisions = {}
  local syncedRevisions = {}
  local dirtyBoards = {}
  local maxBoardRev = 0

  for _, id in ipairs(history_rank_schema.BOARD_ORDER) do
    local synced = math.min(
      cap,
      math.max(0, math.floor(tonumber(bSynced[id]) or 0), math.floor(tonumber(eSynced[id]) or 0))
    )
    local boardRev = math.min(
      cap,
      math.max(synced, math.floor(tonumber(bBoard[id]) or 0), math.floor(tonumber(eBoard[id]) or 0))
    )
    syncedRevisions[id] = synced
    boardRevisions[id] = boardRev
    if boardRev > synced then
      dirtyBoards[id] = true
    end
    if boardRev > maxBoardRev then
      maxBoardRev = boardRev
    end
  end

  local rankRev = math.min(
    cap,
    math.max(maxBoardRev, math.floor(tonumber(b and b.revision) or 0), math.floor(tonumber(e and e.revision) or 0))
  )
  return {
    revision = rankRev,
    dirtyBoards = dirtyBoards,
    boardRevisions = boardRevisions,
    syncedRevisions = syncedRevisions,
  }
end

local function apply_backup_baseline(draft, normalizedBackup)
  local existingEnt = type(draft.entitlements) == "table" and profile_schema.deep_copy(draft.entitlements) or nil
  local existingActivity = type(draft.activity) == "table" and profile_schema.deep_copy(draft.activity) or nil
  local existingHistoryRank = type(draft.historyRank) == "table" and profile_schema.deep_copy(draft.historyRank) or nil
  draft.wallet = profile_schema.deep_copy(normalizedBackup.wallet)
  draft.growth = profile_schema.deep_copy(normalizedBackup.growth)
  draft.equipment = profile_schema.deep_copy(normalizedBackup.equipment)
  draft.reviveCounts = profile_schema.deep_copy(normalizedBackup.reviveCounts)
  draft.entitlements = profile_schema.deep_copy(normalizedBackup.entitlements)
  -- 保留并合并当前可读主档已有的去重依据、累计份数、永久权益与 v3 活动防重进度，绝不因回滚基线丢失已入账凭据。
  merge_delivery_evidence(draft.entitlements, existingEnt)
  draft.activity = merge_activity_state(normalizedBackup.activity, existingActivity)
  draft.historyRank = merge_history_rank_state(normalizedBackup.historyRank, existingHistoryRank, draft.revision)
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
        local res
        if is_permanent_item(item) then
          res = apply_permanent_delivery_in_draft(draft, item, entry.deliveryId, nowSeconds)
        else
          local units = is_positive_integer(entry.units) and math.floor(entry.units) or 1
          res = diamond_ledger.apply_unique_delivery(draft, item, {
            deliveryId = entry.deliveryId,
            units = units,
            commodityVersion = entry.commodityVersion,
          }, entry.sourceKey, nowSeconds)
        end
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
      local diamondAmount = is_non_negative_integer(spend.diamonds) and math.floor(spend.diamonds) or 0
      local beriAmount = is_non_negative_integer(spend.beri) and math.floor(spend.beri) or 0
      if diamondAmount > 0 or beriAmount > 0 then
        if draft.wallet.diamondBalance >= diamondAmount and draft.wallet.beriBalance >= beriAmount then
          draft.wallet.diamondBalance = draft.wallet.diamondBalance - diamondAmount
          draft.wallet.beriBalance = draft.wallet.beriBalance - beriAmount
          draft.assetRepairSpends[spend.spendId] = {
            spendId = spend.spendId,
            diamonds = diamondAmount,
            beri = beriAmount,
            reason = spend.reason or "confirmed_post_backup_spend",
            appliedAtSeconds = nowSeconds,
          }
          appliedCount = appliedCount + 1
        else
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
      merge_pack_entry(draft.entitlements.packs, packId, pack)
    end
  end
  if type(permanent.skins) == "table" then
    for skinId, skin in pairs(permanent.skins) do
      merge_skin_entry(draft.entitlements.skins, skinId, skin)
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

local function apply_recovery_payload(draft, envCatalog, normalizedBackup, params, nowSeconds)
  apply_backup_baseline(draft, normalizedBackup)
  local lateApplied = apply_confirmed_late_deliveries(
    draft,
    envCatalog,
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

  return {
    lateDeliveriesApplied = lateApplied,
    spendsApplied = spendApplied,
    diamondBalance = draft.wallet.diamondBalance,
  }
end

local function recover_via_raw_storage(self, normalizedBackup, params, nowSeconds)
  local rawStorage = params.rawStorage
  if type(rawStorage) ~= "table" or type(rawStorage.update) ~= "function" then
    return nil, "raw_storage_unavailable"
  end
  local activeLease = self.profileStore:get_active_lease(params.accountKey)
  local ownerId = is_non_empty_string(params.ownerId) and params.ownerId
    or (activeLease and activeLease.ownerId)
    or nil
  if not is_non_empty_string(ownerId) then
    return nil, "raw_recovery_owner_required"
  end
  local storageKey = is_non_empty_string(params.storageKey) and params.storageKey
    or normalizedBackup.storageKey
    or profile_schema.build_storage_key(params.accountKey)

  local abortReason = nil
  local okCall, writtenProfile = pcall(rawStorage.update, storageKey, function(currentRaw)
    local currentCompat = currentRaw ~= nil and schema_compat.migrate_profile(currentRaw) or nil
    if currentCompat and currentCompat.ok then
      local curLease = currentCompat.profile.lease
      if curLease.ownerId ~= nil and curLease.ownerId ~= ownerId and curLease.expiresAtSeconds > nowSeconds then
        abortReason = profile_schema.CANCEL_REASON.LEASE_HELD_BY_OTHER
        return nil
      end
    end

    local previousValid = currentCompat and currentCompat.ok
      and profile_schema.deep_copy(currentCompat.profile)
      or nil
    local candidate = previousValid
      and profile_schema.deep_copy(previousValid)
      or profile_schema.deep_copy(normalizedBackup)
    candidate.schemaVersion = profile_schema.SCHEMA_VERSION
    apply_recovery_payload(candidate, self.envCatalog, normalizedBackup, params, nowSeconds)
    candidate.accountKey = params.accountKey
    candidate.storageKey = storageKey
    candidate.revision = math.max(math.floor(tonumber(candidate.revision) or 1), 1) + 1
    profile_schema.update_history(candidate, previousValid)
    candidate.lease = type(candidate.lease) == "table" and candidate.lease or {}
    candidate.lease.ownerId = ownerId
    candidate.lease.entryId = is_non_empty_string(params.entryId) and params.entryId or candidate.lease.entryId
    candidate.lease.epoch = math.max(math.floor(tonumber(candidate.lease.epoch) or 1), 1) + 1
    candidate.lease.expiresAtSeconds = nowSeconds + profile_schema.DEFAULT_LEASE_TTL_SECONDS
    candidate.lease.acquiredAtSeconds = nowSeconds
    candidate.lease.renewedAtSeconds = nowSeconds
    candidate.lease.releasedAtSeconds = nil

    local compatCheck = schema_compat.migrate_profile(candidate, { fromStorage = false })
    if not compatCheck.ok then
      abortReason = compatCheck.reason or "recovered_profile_invalid"
      return nil
    end
    local validOk, validErr = profile_schema.validate_profile(compatCheck.profile)
    if not validOk then
      abortReason = tostring(validErr or "recovered_profile_invalid")
      return nil
    end
    return compatCheck.profile
  end)

  if not okCall then
    return nil, tostring(writtenProfile)
  end
  if writtenProfile == nil then
    return nil, abortReason or "raw_recovery_cancelled"
  end
  return {
    ok = true,
    profile = writtenProfile,
    revision = writtenProfile.revision,
    recoveredViaRawStorage = true,
  }, nil
end

local function build_rebuilt_history_stats(profile, remoteMaxBoardRevision)
  local history = type(profile.statistics) == "table" and profile.statistics.history or nil
  local kills = history and history.kills or 0
  local deaths = history and history.deaths or 0
  local maxBounty = history and history.maxBounty or 0
  local totalBounty = history and history.bountyEarned or 0
  local rankRevision = type(profile.historyRank) == "table" and tonumber(profile.historyRank.revision) or 0
  local targetRevision = math.max(tonumber(remoteMaxBoardRevision) or 0, profile.revision or 1, rankRevision) + 1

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

---主档损坏恢复与历史三榜重建：合并既有去重依据与永久权益，支持底层损坏受控写回；仅历史榜重建成功时解冻并结案。
---@param params table
---@return table
function RepairMethods:recover_corrupted_profile_and_rebuild_ranks(params)
  assert(type(params) == "table", "params must be a table")
  local nowSeconds = is_finite_number(params.nowSeconds) and params.nowSeconds or 0
  local writable, existingOrReject = self:_check_repair_id_writable(
    params.repairId,
    params._resumeFromOfflineTodo == true
  )
  if not writable then
    return existingOrReject
  end

  local normalizedBackup, backupErr = profile_schema.upgrade_profile(params.backupProfile)
  if not normalizedBackup then
    return { ok = false, profileRestored = false, rankRebuildCompleted = false, reason = backupErr or "invalid_backup_profile" }
  end

  local baseRecord = existingOrReject
  if not baseRecord then
    local createErr
    baseRecord, createErr = repair_ledger.create_record({
      repairId = params.repairId,
      accountKey = params.accountKey,
      environment = params.environment or self.environment,
      anomalyType = repair_ledger.ANOMALY_TYPES.PROFILE_CORRUPTION_OR_STALE_RANK,
      profileRevision = normalizedBackup.revision or 0,
      sourceChannel = params.sourceChannel or repair_ledger.SOURCE_CHANNELS.ADMIN_RULING,
      nowSeconds = nowSeconds,
    })
    if not baseRecord then
      return { ok = false, profileRestored = false, rankRebuildCompleted = false, reason = createErr }
    end
  end

  local hasRawRecovery = type(params.rawStorage) == "table"
  if not hasRawRecovery and is_offline_account(self.profileStore, params.accountKey, params.entryId, params.deferIfOffline) then
    return self:_enqueue_offline_todo(baseRecord, "profile_recovery", params, nowSeconds, {})
  end

  local opId = "repair:recover:" .. params.repairId
  local commitRes = nil
  if is_non_empty_string(params.entryId) and self.profileStore:get_active_lease(params.accountKey) ~= nil then
    commitRes = run_serialized(self.profileStore, params.accountKey, params.entryId, opId, function()
      return self.profileStore:apply_account_mutation({
        accountKey = params.accountKey,
        entryId = params.entryId,
        opId = opId,
        opType = "asset_repair_profile_recovery",
        mutator = function(draft)
          local summary = apply_recovery_payload(draft, self.envCatalog, normalizedBackup, params, nowSeconds)
          return true, summary
        end,
      }, nowSeconds)
    end)
  end

  local needsRawFallback = commitRes == nil
    or (not commitRes.ok and (
      commitRes.reason == profile_schema.CANCEL_REASON.INVALID_PROFILE
      or commitRes.reason == profile_schema.CANCEL_REASON.UNSUPPORTED_SCHEMA_VERSION
    ))

  if needsRawFallback and hasRawRecovery then
    local rawRes, rawErr = recover_via_raw_storage(self, normalizedBackup, params, nowSeconds)
    if rawRes then
      commitRes = rawRes
    else
      return {
        ok = false,
        profileRestored = false,
        rankRebuildCompleted = false,
        reason = rawErr or "raw_recovery_failed",
        record = self:_save_record(baseRecord),
      }
    end
  end

  if not commitRes or not commitRes.ok then
    return {
      ok = false,
      profileRestored = false,
      rankRebuildCompleted = false,
      reason = commitRes and extract_commit_fail_reason(commitRes, "profile_recovery_failed") or "profile_recovery_failed",
      record = self:_save_record(baseRecord),
    }
  end

  local rankSummary = nil
  local rankRebuildCompleted = false
  local rankFailReason = "history_rank_sync_unavailable"
  local rankSync = params.historyRankSync or self.historyRankSync
  if type(rankSync) == "table" and type(rankSync.on_player_reenter) == "function" then
    local rebuiltStats = build_rebuilt_history_stats(commitRes.profile, params.remoteMaxBoardRevision)
    rankSummary = rankSync:on_player_reenter(params.accountKey, rebuiltStats, nowSeconds)
    if type(rankSummary) == "table"
      and (rankSummary.failed or 0) == 0
      and (rankSummary.unconfigured or 0) == 0
      and rankSummary.hasPendingDirty ~= true then
      rankRebuildCompleted = true
      rankFailReason = nil
    else
      rankFailReason = "history_rank_rebuild_incomplete"
    end
  end

  if not rankRebuildCompleted then
    local savedPending = self:_transition_and_save(baseRecord, {
      toStatus = repair_ledger.STATUS.PENDING_VERIFICATION,
      reason = rankFailReason,
      actor = "asset_repair",
      nowSeconds = nowSeconds,
      profileRevision = commitRes.revision,
      resolution = {
        code = repair_ledger.RESOLUTION_CODES.HELD_PENDING_VERIFICATION,
        summary = "主档已恢复，但历史三榜重建未完成，保持待核对与损坏冻结锁",
        diamondBalance = commitRes.profile.wallet.diamondBalance,
        rebuiltRankSummary = rankSummary,
      },
    })
    return {
      ok = false,
      profileRestored = true,
      rankRebuildCompleted = false,
      reason = rankFailReason,
      profile = commitRes.profile,
      profileRevision = commitRes.revision,
      rankSummary = rankSummary,
      record = savedPending,
    }
  end

  -- 仅移除主档损坏冻结锁，保留尚在人工裁定中的撤销锁。
  self:_remove_freeze_lock(params.accountKey, CORRUPTION_FREEZE_KEY)
  local saved = self:_transition_and_save(baseRecord, {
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
  })

  return {
    ok = true,
    profileRestored = true,
    rankRebuildCompleted = true,
    profile = commitRes.profile,
    profileRevision = commitRes.revision,
    rankSummary = rankSummary,
    record = saved,
  }
end

---将七日签到奖励通过主档串行队列原子写入正式 v3 draft.activity 与账号钱包，强制冻结守卫并对 SE 浮点整化防护。
---@param params table
---@return table
function RepairMethods:claim_sign_in_into_profile(params)
  assert(type(params) == "table", "params must be a table")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(is_non_empty_string(params.entryId), "entryId required")
  if self:is_account_frozen(params.accountKey) then
    return {
      ok = false,
      claimed = false,
      alreadyClaimed = false,
      grantedDiamonds = 0,
      reason = "account_transactions_frozen",
    }
  end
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
        local workState = build_activity_work_state(draft)
        local nextActivity, claimRes = activity_ledger.claim_sign_in(workState, {
          serverTimeSeconds = serverTimeSeconds,
        })
        if not claimRes.ok or not claimRes.mutated then
          return false, claimRes.reason or "already_claimed_today"
        end
        draft.wallet.diamondBalance = nextActivity.wallet.diamonds
        draft.wallet.beriBalance = nextActivity.wallet.beri
        nextActivity.wallet = nil
        draft.activity = nextActivity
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
      local normalized = latestProfile and normalize_activity_integers(latestProfile.activity) or nil
      return {
        ok = true,
        claimed = false,
        alreadyClaimed = true,
        grantedDiamonds = 0,
        reason = commitRes.detail,
        diamondBalance = latestProfile and latestProfile.wallet.diamondBalance or nil,
        claimedDays = normalized and normalized.signIn and normalized.signIn.claimedDays or nil,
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
    claimedDays = opResult.claimedDays or (commitRes.profile.activity and commitRes.profile.activity.signIn.claimedDays),
    diamondBalance = commitRes.profile.wallet.diamondBalance,
    profileRevision = commitRes.revision,
    profile = commitRes.profile,
  }
end

return asset_repair
