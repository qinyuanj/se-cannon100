-- 服务端统一商品审计与权益账本规则（纯 Lua，零引擎依赖）。
-- 不变式：平台回调与客户端上报只触发服务端核对而不直接加资产；绝不拼接伪造平台订单号；
-- 所有主档资产/权益/开关变更均经 profile_store.apply_account_mutation 在单次转换内原子落盘。
local catalog = require("common.core.catalog")
local constants = require("common.core.constants")
local protocol = require("common.protocol.protocol")
local profile_schema = require("server.rules.profile_schema")
local growth = require("common.domain.growth")
local catalog_validator = require("server.rules.catalog_validator")

local entitlement_ledger = {}
local LedgerMethods = {}
LedgerMethods.__index = LedgerMethods

local STARTER_XP_QUARTERS = 175 * 4
local AUTO_AIM_UNLOCK_OP_ID = "entitlement:auto_aim:permanent_unlock"

local function is_non_empty_string(value)
  return type(value) == "string" and #value > 0
end

local function count_pending_verifications_for(profile, businessId)
  local entitlements = type(profile) == "table" and profile.entitlements or nil
  local list = type(entitlements) == "table" and entitlements.pendingVerifications or nil
  if type(list) ~= "table" then
    return 0
  end
  local proof = entitlements.deliveryEvidence[businessId]
  local count = type(proof) == "table" and proof.pendingOwnership and 1 or 0
  for index = 1, #list do
    local entry = list[index]
    if type(entry) == "table" and entry.businessId == businessId and entry.resolved ~= true then
      count = count + 1
    end
  end
  return count
end

local function append_audit(ledger, entry)
  ledger.auditSeq = ledger.auditSeq + 1
  local record = {
    seq = ledger.auditSeq,
    timestampSeconds = entry.timestampSeconds or 0,
    source = entry.source or "unknown",
    callbackName = entry.callbackName or "unknown",
    accountKey = entry.accountKey,
    entryId = entry.entryId,
    businessId = entry.businessId,
    goodsId = entry.goodsId,
    goodsIdMappedColumn = entry.goodsIdMappedColumn,
    commodityId = entry.commodityId,
    eventNum = entry.eventNum,
    isBringInto = entry.isBringInto,
    countBefore = entry.countBefore,
    countAfter = entry.countAfter,
    hasCommodityResult = entry.hasCommodityResult,
    deliveryBasis = entry.deliveryBasis or "none",
    grantOutcome = entry.grantOutcome or "noop",
    profileRevision = entry.profileRevision,
    opId = entry.opId,
    platformOrderId = nil,
    queryError = entry.queryError,
    isSimulated = entry.isSimulated == true,
  }
  ledger.auditLog[#ledger.auditLog + 1] = record
  return profile_schema.deep_copy(record)
end

local function record_real_platform_mapping(ledger, event, businessId, mappedColumn)
  if event.isSimulated == true then
    return
  end
  if not is_non_empty_string(event.goodsId) then
    return
  end
  ledger.observedPlatformMappings[#ledger.observedPlatformMappings + 1] = {
    timestampSeconds = event.nowSeconds or 0,
    goodsId = event.goodsId,
    businessId = businessId,
    mappedColumn = mappedColumn or "unmapped",
    accountKey = event.accountKey,
    isSimulated = false,
  }
end

local function await_ownership(ctx)
  local id = ctx.item.businessId
  if not ctx.notified or count_pending_verifications_for(ctx.profile, id) > 0 then
    return {
      ok = true, mutated = false, grantOutcome = "not_owned_noop", deliveryBasis = "none",
      profileRevision = ctx.profile.revision, profile = ctx.profile,
    }
  end
  local result = ctx.store:apply_account_mutation({
    accountKey = ctx.accountKey, entryId = ctx.entryId,
    opId = "pending_ownership:" .. id, opType = "pending_ownership",
    mutator = function(draft)
      local evidence = draft.entitlements.deliveryEvidence[id] or {}
      evidence.pendingOwnership, evidence.trigger = true, ctx.trigger
      evidence.commodityId, evidence.createdAtSeconds = ctx.item.commodityId, ctx.nowSeconds
      draft.entitlements.deliveryEvidence[id] = evidence
      return true, { businessId = id }
    end,
  }, ctx.nowSeconds)
  result.grantOutcome = result.ok and "pending_verification" or "mutation_failed"
  return result
end

local function default_auto_aim_handler(ctx)
  local profile = ctx.profile
  local entitlements = type(profile) == "table" and profile.entitlements or {}
  local alreadyOwnedInProfile = entitlements.autoAimOwned == true
  local platformHasCommodity = ctx.platformQuery.hasCommodity == true

  if alreadyOwnedInProfile then
    local basis = platformHasCommodity and "merged_permanent" or "profile_permanent_record"
    return {
      ok = true,
      mutated = false,
      grantOutcome = "already_owned_noop",
      deliveryBasis = basis,
      profileRevision = profile.revision,
      profile = profile,
    }
  end

  if not platformHasCommodity then return await_ownership(ctx) end

  local commitRes = ctx.store:apply_account_mutation({
    accountKey = ctx.accountKey,
    entryId = ctx.entryId,
    opId = AUTO_AIM_UNLOCK_OP_ID,
    opType = "auto_aim_permanent_unlock",
    mutator = function(draft)
      if draft.entitlements.autoAimOwned == true then
        return true, { alreadyOwned = true }
      end
      draft.entitlements.autoAimOwned = true
      -- 仅在首次由未拥有转为永久拥有时默认开启自瞄偏好；后续开关偏好独立保留，不被重查或跨局携带覆写。
      draft.entitlements.autoAimEnabled = true
      local prevCount = tonumber(draft.entitlements.creditedCounts.auto_aim) or 0
      draft.entitlements.creditedCounts.auto_aim = math.max(prevCount, 1)
      draft.entitlements.deliveryEvidence.auto_aim = {
        basis = "has_commodity_permanent",
        commodityId = ctx.item.commodityId,
        confirmedCount = ctx.platformQuery.count or 1,
        isBringInto = ctx.isBringInto == true,
        isSimulated = ctx.platformQuery.isSimulated == true,
      }
      return true, {
        alreadyOwned = false,
        autoAimOwned = true,
        autoAimEnabled = draft.entitlements.autoAimEnabled,
      }
    end,
  }, ctx.nowSeconds)

  if not commitRes.ok then
    return {
      ok = false,
      mutated = false,
      grantOutcome = "mutation_failed",
      deliveryBasis = "has_commodity_permanent",
      error = commitRes.reason or commitRes.error,
      reason = commitRes.reason,
      retryable = commitRes.retryable or commitRes.throttled,
      retryAfterSeconds = commitRes.retryAfterSeconds,
      profileRevision = profile.revision,
      profile = profile,
    }
  end

  local wasReplay = commitRes.idempotentReplay == true
    or (type(commitRes.opResult) == "table" and commitRes.opResult.alreadyOwned == true)
  return {
    ok = true,
    mutated = not wasReplay,
    grantOutcome = wasReplay and "already_owned_noop" or "granted",
    deliveryBasis = "has_commodity_permanent",
    opId = AUTO_AIM_UNLOCK_OP_ID,
    profileRevision = commitRes.revision,
    profile = commitRes.profile,
    sessionProfileData = commitRes.sessionProfileData,
  }
end

local function pack_state(profile, id)
  return profile.entitlements.packs[id] or { shown = false, purchased = false, granted = false }
end

local function grant_skin(draft, id, autoEquip)
  local skin = draft.entitlements.skins[id]
  if not skin then
    skin = { paid = 0, refunded = false }
    draft.entitlements.skins[id] = skin
    if autoEquip then draft.equipment.skinKey = id end
  elseif skin.paid > 0 and not skin.refunded then
    draft.wallet.diamondBalance = draft.wallet.diamondBalance + skin.paid
    skin.refunded = true
  end
  skin.gold = true
end

local function reconcile_permanent(ctx)
  local item = ctx.item
  local id = item.businessId
  local pack = item.pack and pack_state(ctx.profile, id)
  local skin = ctx.profile.entitlements.skins[id]
  if (pack and pack.granted) or (skin and skin.gold) then
    return { ok = true, mutated = false, profile = ctx.profile, grantOutcome = "already_owned_noop" }
  end
  if ctx.platformQuery.hasCommodity ~= true and not (pack and pack.purchased) then
    return await_ownership(ctx)
  end
  local result = ctx.store:apply_account_mutation({
    accountKey = ctx.accountKey, entryId = ctx.entryId,
    opId = "grant:" .. id, opType = "grant_permanent",
    mutator = function(draft)
      if item.pack then
        local current = pack_state(draft, id)
        if current.granted then return false, "already_granted" end
        current.purchased, current.granted = true, true
        draft.entitlements.packs[id] = current
        draft.wallet.beriBalance = draft.wallet.beriBalance + (item.beriPerUnit or 0)
        draft.wallet.diamondBalance = draft.wallet.diamondBalance + (item.diamondPerUnit or 0)
      else
        local autoEquip = ctx.trigger == "GoodsPurchaseCompleted"
          or (ctx.trigger == "CommodityObtain" and not ctx.isBringInto)
        local opened = ctx.ledger.openSkins[ctx.accountKey]
        local initial = opened and opened[id]
        if initial and (initial.entryId ~= ctx.entryId or initial.skin ~= draft.equipment.skinKey) then
          autoEquip = false
        end
        grant_skin(draft, id, autoEquip)
      end
      draft.entitlements.creditedCounts[id] = 1
      draft.entitlements.deliveryEvidence[id] = {
        basis = "has_commodity_permanent", commodityId = item.commodityId,
        isSimulated = ctx.platformQuery.isSimulated == true,
      }
      return true, { businessId = id }
    end,
  }, ctx.nowSeconds)
  result.mutated = result.ok and not result.idempotentReplay
  result.deliveryBasis = "has_commodity_permanent"
  result.grantOutcome = result.ok and "granted" or "mutation_failed"
  return result
end

function entitlement_ledger.starter_eligible(progress)
  return growth.cumulative_xp_quarters(progress) >= STARTER_XP_QUARTERS
end

local function offer_pack(ledger, profile, entryId, id)
  local checked = ledger.checkedPacks[profile.accountKey]
  if not checked or checked[id] ~= entryId then return false end
  local pack = pack_state(profile, id)
  return not pack.shown and not pack.purchased
    and (id == "ship_pack" or entitlement_ledger.starter_eligible(profile.growth))
end

function LedgerMethods:shop_action(params)
  local active = self:_has_active_lease_for(params.accountKey, params.entryId)
  if not active then return { ok = false, reason = constants.REJECT_REASON.STALE_ENTRY } end
  local id = params.businessId
  local item = catalog.find_by_business_id(self.envCatalog, id)
  local equip = params.action == "equip_skin"
  if not catalog.valid_shop_action(params.action, id) or not is_non_empty_string(params.operationId) then
    return { ok = false, reason = constants.REJECT_REASON.INVALID_PAYLOAD }
  end
  if not equip and (self:_is_query_failed(params.accountKey, id)
    or self:is_account_pending_reconcile(params.accountKey)
    or count_pending_verifications_for(active.profile, id) > 0) then
    return { ok = false, reason = constants.REJECT_REASON.SHOP_VERIFYING }
  end
  return self.profileStore:apply_account_mutation({
    accountKey = params.accountKey, entryId = params.entryId,
    opId = "shop:" .. params.entryId .. ":" .. params.operationId, opType = params.action,
    mutator = function(draft)
      if params.action == "show_pack" then
        if not offer_pack(self, draft, params.entryId, id) then return false, "not_eligible" end
        local pack = pack_state(draft, id)
        pack.shown = true
        draft.entitlements.packs[id] = pack
        return true, { businessId = id }
      end
      if equip then
        if id ~= "default" and not draft.entitlements.skins[id] then return false, "not_owned" end
        draft.equipment.skinKey = id ~= "default" and id or nil
        return true, { businessId = id }
      end
      if draft.entitlements.skins[id] then return false, "already_owned" end
      if draft.wallet.diamondBalance < item.diamondPrice then return false, "insufficient_diamonds" end
      draft.wallet.diamondBalance = draft.wallet.diamondBalance - item.diamondPrice
      draft.entitlements.skins[id] = { paid = item.diamondPrice, gold = false, refunded = false }
      draft.equipment.skinKey = id
      return true, { businessId = id, paid = item.diamondPrice }
    end,
  }, params.nowSeconds)
end

function entitlement_ledger.new(config)
  assert(type(config) == "table", "config must be a table")
  assert(type(config.envCatalog) == "table", "envCatalog must be a table")
  assert(type(config.profileStore) == "table", "profileStore must be a table")

  local handlers = {
    [catalog.BUSINESS_IDS.AUTO_AIM] = default_auto_aim_handler,
  }
  for _, id in ipairs(config.envCatalog.orderedIds) do
    local item = config.envCatalog.items[id]
    if item.pack or item.diamondPrice then handlers[id] = reconcile_permanent end
  end
  if type(config.handlers) == "table" then
    for businessId, fn in pairs(config.handlers) do
      assert(type(fn) == "function", "handler must be a function")
      handlers[businessId] = fn
    end
  end

  local ledger = {
    envCatalog = config.envCatalog,
    profileStore = config.profileStore,
    handlers = handlers,
    auditSeq = 0,
    auditLog = {},
    observedPlatformMappings = {},
    pendingReconcileAccounts = {},
    queryFailedByAccount = {},
    lastKnownCountsByAccount = {},
    checkedPacks = {},
    openSkins = {},
    platformCallbacksRegistered = false,
  }
  return setmetatable(ledger, LedgerMethods)
end

function LedgerMethods:register_platform_callbacks_once(registrarFn)
  assert(type(registrarFn) == "function", "registrarFn must be a function")
  if self.platformCallbacksRegistered then
    return false, "already_registered"
  end
  self.platformCallbacksRegistered = true
  registrarFn()
  return true, nil
end

function LedgerMethods:register_reconcile_handler(businessId, handlerFn)
  assert(catalog.is_valid_business_id(businessId), "invalid businessId: " .. tostring(businessId))
  assert(type(handlerFn) == "function", "handlerFn must be a function")
  self.handlers[businessId] = handlerFn
end

function LedgerMethods:mark_account_pending_reconcile(accountKey, reason, nowSeconds)
  assert(is_non_empty_string(accountKey), "accountKey required")
  local now = nowSeconds or 0
  local entry = self.pendingReconcileAccounts[accountKey]
  if not entry then
    entry = {
      accountKey = accountKey,
      pending = true,
      reasons = {},
      markedAtSeconds = now,
    }
    self.pendingReconcileAccounts[accountKey] = entry
  end
  entry.pending = true
  entry.updatedAtSeconds = now
  entry.reasons[#entry.reasons + 1] = tostring(reason or "unspecified")

  local active = self.profileStore:get_active_lease(accountKey)
  if active and active.profile and active.profile.entitlements
    and active.profile.entitlements.pendingReconcile ~= true then
    self.profileStore:apply_account_mutation({
      accountKey = accountKey,
      entryId = active.entryId,
      opType = "mark_pending_reconcile",
      mutator = function(draft)
        if draft.entitlements.pendingReconcile == true then
          return false, "already_pending_reconcile"
        end
        draft.entitlements.pendingReconcile = true
        return true, { pendingReconcile = true }
      end,
    }, now)
  end

  return profile_schema.deep_copy(entry)
end

function LedgerMethods:is_account_pending_reconcile(accountKey)
  local entry = self.pendingReconcileAccounts[accountKey]
  if entry and entry.pending == true then
    return true
  end
  local active = self.profileStore:get_active_lease(accountKey)
  if active and active.profile and active.profile.entitlements
    and active.profile.entitlements.pendingReconcile == true then
    return true
  end
  return false
end

function LedgerMethods:clear_account_pending_reconcile(accountKey)
  self.pendingReconcileAccounts[accountKey] = nil
end

function LedgerMethods:_has_active_lease_for(accountKey, entryId)
  local active = self.profileStore:get_active_lease(accountKey)
  if not active then
    return nil
  end
  if is_non_empty_string(entryId) and active.entryId ~= entryId then
    return nil
  end
  return active
end

function LedgerMethods:_set_query_failed(accountKey, businessId, failed)
  if failed then
    self.queryFailedByAccount[accountKey] = self.queryFailedByAccount[accountKey] or {}
    self.queryFailedByAccount[accountKey][businessId] = true
  elseif self.queryFailedByAccount[accountKey] then
    self.queryFailedByAccount[accountKey][businessId] = nil
  end
end

function LedgerMethods:_is_query_failed(accountKey, businessId)
  local byItem = self.queryFailedByAccount[accountKey]
  return byItem ~= nil and byItem[businessId] == true
end

function LedgerMethods:_has_any_query_failed(accountKey)
  local byItem = self.queryFailedByAccount[accountKey]
  if not byItem then
    return false
  end
  for _, businessId in ipairs(catalog.ORDERED_BUSINESS_IDS) do
    if byItem[businessId] == true then
      return true
    end
  end
  return false
end

function LedgerMethods:_get_last_known_count(accountKey, businessId)
  local byItem = self.lastKnownCountsByAccount[accountKey]
  return byItem and byItem[businessId] or nil
end

function LedgerMethods:_set_last_known_count(accountKey, businessId, count)
  if type(count) ~= "number" then
    return
  end
  self.lastKnownCountsByAccount[accountKey] = self.lastKnownCountsByAccount[accountKey] or {}
  self.lastKnownCountsByAccount[accountKey][businessId] = count
end

function LedgerMethods:record_purchase_completed(event)
  assert(type(event) == "table", "event must be a table")
  assert(is_non_empty_string(event.accountKey), "accountKey required")

  local item, mappedColumn = catalog.find_by_goods_id(self.envCatalog, event.goodsId)
  local businessId = item and item.businessId or nil
  local commodityId = item and item.commodityId or nil
  record_real_platform_mapping(self, event, businessId, mappedColumn)

  local active = self:_has_active_lease_for(event.accountKey, event.entryId)
  local isDeferred = (active == nil)
  if isDeferred then
    self:mark_account_pending_reconcile(event.accountKey, "GoodsPurchaseCompleted_before_load_or_after_leave", event.nowSeconds)
  end

  local action = isDeferred and "deferred_pending_reconcile" or "trigger_reconcile"
  if not item and not isDeferred then
    action = "unmapped_ignored"
  end

  local audit = append_audit(self, {
    timestampSeconds = event.nowSeconds,
    source = event.isSimulated and "simulated_callback" or "platform_callback",
    callbackName = "GoodsPurchaseCompleted",
    accountKey = event.accountKey,
    entryId = active and active.entryId or event.entryId,
    businessId = businessId,
    goodsId = event.goodsId,
    goodsIdMappedColumn = mappedColumn or "unmapped",
    commodityId = commodityId,
    eventNum = event.goodsNum,
    deliveryBasis = "none",
    grantOutcome = isDeferred and "deferred_pending_reconcile"
      or (item and "triggered_reconcile_only" or "unmapped_ignored"),
    profileRevision = active and active.profile.revision or nil,
    isSimulated = event.isSimulated == true,
  })

  return {
    action = action,
    businessId = businessId,
    commodityId = commodityId,
    goodsIdMappedColumn = mappedColumn or "unmapped",
    platformOrderId = nil,
    auditSeq = audit.seq,
  }
end

function LedgerMethods:record_commodity_obtain(event)
  assert(type(event) == "table", "event must be a table")
  assert(is_non_empty_string(event.accountKey), "accountKey required")

  local item = catalog.find_by_commodity_id(self.envCatalog, event.commodityId)
  local businessId = item and item.businessId or nil
  local active = self:_has_active_lease_for(event.accountKey, event.entryId)
  local isDeferred = (active == nil)
  if isDeferred then
    self:mark_account_pending_reconcile(event.accountKey, "CommodityObtain_before_load_or_after_leave", event.nowSeconds)
  end

  local action = isDeferred and "deferred_pending_reconcile" or "trigger_reconcile"
  if not item and not isDeferred then
    action = "unmapped_ignored"
  end

  local audit = append_audit(self, {
    timestampSeconds = event.nowSeconds,
    source = event.isSimulated and "simulated_callback" or "platform_callback",
    callbackName = "CommodityObtain",
    accountKey = event.accountKey,
    entryId = active and active.entryId or event.entryId,
    businessId = businessId,
    commodityId = event.commodityId,
    eventNum = event.consumeNum,
    isBringInto = event.isBringInto == true,
    deliveryBasis = "none",
    grantOutcome = isDeferred and "deferred_pending_reconcile"
      or (item and "triggered_reconcile_only" or "unmapped_ignored"),
    profileRevision = active and active.profile.revision or nil,
    isSimulated = event.isSimulated == true,
  })

  return {
    action = action,
    businessId = businessId,
    commodityId = event.commodityId,
    isBringInto = event.isBringInto == true,
    platformOrderId = nil,
    auditSeq = audit.seq,
  }
end

function LedgerMethods:record_client_report(event)
  assert(type(event) == "table", "event must be a table")
  assert(is_non_empty_string(event.accountKey), "accountKey required")

  local active = self:_has_active_lease_for(event.accountKey, event.entryId)
  local isDeferred = (active == nil)
  if isDeferred then
    self:mark_account_pending_reconcile(event.accountKey, "ClientReconcileReport_without_lease", event.nowSeconds)
  end

  local audit = append_audit(self, {
    timestampSeconds = event.nowSeconds,
    source = "client_report",
    callbackName = "ClientReconcileReport",
    accountKey = event.accountKey,
    entryId = active and active.entryId or event.entryId,
    businessId = event.businessId,
    deliveryBasis = "none",
    grantOutcome = isDeferred and "deferred_pending_reconcile" or "triggered_reconcile_only",
    profileRevision = active and active.profile.revision or nil,
    isSimulated = false,
  })

  return {
    action = isDeferred and "deferred_pending_reconcile" or "trigger_reconcile",
    businessId = event.businessId,
    platformOrderId = nil,
    auditSeq = audit.seq,
  }
end

function LedgerMethods:reconcile_business_item(params)
  assert(type(params) == "table", "params must be a table")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(catalog.is_valid_business_id(params.businessId), "invalid businessId")
  assert(type(params.platformQuery) == "table", "platformQuery table required")

  local accountKey = params.accountKey
  local businessId = params.businessId
  local item = catalog.find_by_business_id(self.envCatalog, businessId)
  local active = self:_has_active_lease_for(accountKey, params.entryId)
  if not active then
    self:mark_account_pending_reconcile(accountKey, "reconcile_without_active_lease", params.nowSeconds)
    local audit = append_audit(self, {
      timestampSeconds = params.nowSeconds,
      source = params.platformQuery.isSimulated and "simulated_reconcile" or "server_reconcile",
      callbackName = params.trigger or "Reconcile",
      accountKey = accountKey,
      entryId = params.entryId,
      businessId = businessId,
      commodityId = item and item.commodityId or nil,
      isBringInto = params.isBringInto,
      deliveryBasis = "none",
      grantOutcome = "deferred_pending_reconcile",
      isSimulated = params.platformQuery.isSimulated == true,
    })
    return {
      ok = false,
      mutated = false,
      action = "deferred_pending_reconcile",
      grantOutcome = "deferred_pending_reconcile",
      auditSeq = audit.seq,
    }
  end

  local countBefore = params.countBefore
  if countBefore == nil then
    countBefore = self:_get_last_known_count(accountKey, businessId)
  end
  if countBefore == nil and params.platformQuery.ok == true then
    countBefore = params.platformQuery.count
  end

  if params.platformQuery.ok ~= true then
    self:_set_query_failed(accountKey, businessId, true)
    self:mark_account_pending_reconcile(accountKey, "platform_query_failed:" .. businessId, params.nowSeconds)
    local audit = append_audit(self, {
      timestampSeconds = params.nowSeconds,
      source = params.platformQuery.isSimulated and "simulated_reconcile" or "server_reconcile",
      callbackName = params.trigger or "Reconcile",
      accountKey = accountKey,
      entryId = active.entryId,
      businessId = businessId,
      commodityId = item and item.commodityId or nil,
      isBringInto = params.isBringInto,
      countBefore = countBefore,
      countAfter = nil,
      hasCommodityResult = nil,
      deliveryBasis = "none",
      grantOutcome = "query_failed_preserved",
      profileRevision = active.profile.revision,
      queryError = tostring(params.platformQuery.error or "query_failed"),
      isSimulated = params.platformQuery.isSimulated == true,
    })
    return {
      ok = false,
      mutated = false,
      grantOutcome = "query_failed_preserved",
      queryError = tostring(params.platformQuery.error or "query_failed"),
      profile = active.profile,
      auditSeq = audit.seq,
    }
  end

  self:_set_query_failed(accountKey, businessId, false)
  local countAfter = params.platformQuery.count
  self:_set_last_known_count(accountKey, businessId, countAfter)

  local handler = self.handlers[businessId]
  local handlerRes
  if type(handler) == "function" then
    handlerRes = handler({
      ledger = self,
      store = self.profileStore,
      accountKey = accountKey,
      entryId = active.entryId,
      item = item,
      profile = active.profile,
      platformQuery = params.platformQuery,
      countBefore = countBefore,
      externalEvidence = params.externalEvidence,
      trigger = params.trigger or "Reconcile",
      notified = params.trigger == "GoodsPurchaseCompleted" or params.trigger == "CommodityObtain",
      isBringInto = params.isBringInto,
      nowSeconds = params.nowSeconds or 0,
    })
  else
    handlerRes = {
      ok = true,
      mutated = false,
      grantOutcome = "deferred_no_handler",
      deliveryBasis = "none",
      profileRevision = active.profile.revision,
      profile = active.profile,
    }
  end

  local audit = append_audit(self, {
    timestampSeconds = params.nowSeconds,
    source = params.platformQuery.isSimulated and "simulated_reconcile" or "server_reconcile",
    callbackName = params.trigger or "Reconcile",
    accountKey = accountKey,
    entryId = active.entryId,
    businessId = businessId,
    commodityId = item and item.commodityId or nil,
    isBringInto = params.isBringInto,
    countBefore = countBefore,
    countAfter = countAfter,
    hasCommodityResult = params.platformQuery.hasCommodity,
    deliveryBasis = handlerRes.deliveryBasis or "none",
    grantOutcome = handlerRes.grantOutcome or "noop",
    profileRevision = handlerRes.profileRevision or active.profile.revision,
    opId = handlerRes.opId,
    queryError = handlerRes.error,
    isSimulated = params.platformQuery.isSimulated == true,
  })

  if not handlerRes.ok then self:_set_query_failed(accountKey, businessId, true) end
  if item.pack then
    self.checkedPacks[accountKey] = self.checkedPacks[accountKey] or {}
    self.checkedPacks[accountKey][businessId] = handlerRes.ok and active.entryId or nil
  end
  handlerRes.auditSeq = audit.seq
  return handlerRes
end

function LedgerMethods:reconcile_on_entry(params)
  assert(type(params) == "table", "params must be a table")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(is_non_empty_string(params.entryId), "entryId required")

  local queryMap = type(params.queryByBusinessId) == "table" and params.queryByBusinessId or {}
  local itemResults = {}
  local allOk = true
  local latestSessionProfileData = nil

  for _, businessId in ipairs(catalog.ORDERED_BUSINESS_IDS) do
    local query = queryMap[businessId]
    if query ~= nil then
      local res = self:reconcile_business_item({
        accountKey = params.accountKey,
        entryId = params.entryId,
        businessId = businessId,
        trigger = params.trigger or "EntryReconcile",
        isBringInto = false,
        platformQuery = query,
        nowSeconds = params.nowSeconds or 0,
      })
      itemResults[businessId] = res
      if not res.ok then
        allOk = false
      end
      if res.sessionProfileData ~= nil then
        latestSessionProfileData = res.sessionProfileData
      end
    end
  end

  if allOk and next(itemResults) ~= nil and not self:_has_any_query_failed(params.accountKey) then
    self:clear_account_pending_reconcile(params.accountKey)
    local active = self:_has_active_lease_for(params.accountKey, params.entryId)
    if active and active.profile and active.profile.entitlements
      and active.profile.entitlements.pendingReconcile == true then
      local clearCommit = self.profileStore:apply_account_mutation({
        accountKey = params.accountKey,
        entryId = params.entryId,
        opType = "clear_pending_reconcile",
        mutator = function(draft)
          draft.entitlements.pendingReconcile = false
          return true, { cleared = true }
        end,
      }, params.nowSeconds or 0)
      if clearCommit.ok and clearCommit.sessionProfileData then
        latestSessionProfileData = clearCommit.sessionProfileData
      end
    end
  end

  local active = self:_has_active_lease_for(params.accountKey, params.entryId)
  return {
    ok = allOk,
    items = itemResults,
    profile = active and active.profile or nil,
    sessionProfileData = latestSessionProfileData
      or (active and profile_schema.to_session_profile_data(active.profile) or nil),
  }
end

function LedgerMethods:set_auto_aim_enabled(params)
  assert(type(params) == "table", "params must be a table")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(is_non_empty_string(params.entryId), "entryId required")
  assert(type(params.enabled) == "boolean", "enabled must be boolean")
  assert(params.opId == nil or is_non_empty_string(params.opId), "opId must be non-empty string")

  local active = self:_has_active_lease_for(params.accountKey, params.entryId)
  if not active then
    return {
      ok = false,
      reason = constants.REJECT_REASON.STALE_ENTRY,
    }
  end
  if not active.profile.entitlements.autoAimOwned then
    append_audit(self, {
      timestampSeconds = params.nowSeconds,
      source = "client_toggle",
      callbackName = "AutoAimToggle",
      accountKey = params.accountKey,
      entryId = active.entryId,
      businessId = catalog.BUSINESS_IDS.AUTO_AIM,
      deliveryBasis = "none",
      grantOutcome = "rejected_not_owned",
      profileRevision = active.profile.revision,
      opId = params.opId,
    })
    return {
      ok = false,
      reason = constants.REJECT_REASON.ENTITLEMENT_NOT_OWNED,
    }
  end

  local commitRes = self.profileStore:apply_account_mutation({
    accountKey = params.accountKey,
    entryId = params.entryId,
    opId = params.opId,
    opType = "auto_aim_toggle",
    mutator = function(draft)
      if draft.entitlements.autoAimOwned ~= true then
        return false, constants.REJECT_REASON.ENTITLEMENT_NOT_OWNED
      end
      draft.entitlements.autoAimEnabled = params.enabled == true
      return true, { autoAimEnabled = draft.entitlements.autoAimEnabled }
    end,
  }, params.nowSeconds or 0)

  if not commitRes.ok then
    return {
      ok = false,
      reason = commitRes.reason or commitRes.error or "toggle_failed",
    }
  end

  local isReplay = commitRes.idempotentReplay == true
  if not isReplay then
    append_audit(self, {
      timestampSeconds = params.nowSeconds,
      source = "client_toggle",
      callbackName = "AutoAimToggle",
      accountKey = params.accountKey,
      entryId = active.entryId,
      businessId = catalog.BUSINESS_IDS.AUTO_AIM,
      deliveryBasis = "profile_permanent_record",
      grantOutcome = "toggle_updated",
      profileRevision = commitRes.revision,
      opId = params.opId,
    })
  end

  return {
    ok = true,
    mutated = not isReplay,
    idempotentReplay = isReplay,
    opId = commitRes.opId or params.opId,
    autoAimOwned = commitRes.profile.entitlements.autoAimOwned == true,
    autoAimEnabled = commitRes.profile.entitlements.autoAimEnabled == true,
    revision = commitRes.revision,
    profile = commitRes.profile,
    sessionProfileData = commitRes.sessionProfileData,
  }
end

local function owns_item(entitlements, id)
  if id == catalog.BUSINESS_IDS.AUTO_AIM then return entitlements.autoAimOwned == true end
  local pack = entitlements.packs and entitlements.packs[id]
  return (pack and pack.purchased) or (entitlements.skins and entitlements.skins[id] ~= nil) or false
end

function LedgerMethods:validate_open_panel(params)
  assert(type(params) == "table", "params must be a table")
  local active = self:_has_active_lease_for(params.accountKey, params.entryId)
  local recovering = (active == nil) or (params.recovering == true)
  local profile = active and active.profile or nil
  local entitlements = profile and profile.entitlements or {}
  local queryFailed = self:_is_query_failed(params.accountKey, params.businessId)
  local pendingReconcile = self:is_account_pending_reconcile(params.accountKey)
  local pendingVerifications = count_pending_verifications_for(profile, params.businessId)
  local death = profile and profile.pendingDeath
  local revive = profile_schema.is_revive_business_id(params.businessId)
  if (params.deathId or (revive and death)) and (not death or death.deathId ~= params.deathId) then
    return { allowed = false, reason = "stale_death" }
  end
  if revive and death and (profile.reviveCounts[params.businessId] or 0) > 0 then
    return { allowed = false, reason = "revive_count_available" }
  end

  local check = catalog_validator.validate_open_panel({
    envCatalog = self.envCatalog,
    runtimeGoods = params.runtimeGoods,
    businessId = params.businessId,
    options = params.options,
    accountState = {
      recovering = recovering,
      verifying = queryFailed or pendingReconcile or pendingVerifications > 0,
      queryFailed = queryFailed,
      owned = owns_item(entitlements, params.businessId),
      creditedCount = profile_schema.get_credited_count(profile, params.businessId),
    },
  })
  if check.allowed and self.envCatalog.items[params.businessId].diamondPrice then
    local opened = self.openSkins[params.accountKey] or {}
    opened[params.businessId] = { entryId = params.entryId, skin = profile.equipment.skinKey }
    self.openSkins[params.accountKey] = opened
  end
  return check
end

function LedgerMethods:build_account_shop_state(params)
  assert(type(params) == "table", "params must be a table")
  local active = self:_has_active_lease_for(params.accountKey, params.entryId)
  local profile = active and active.profile or nil
  local entitlements = profile and profile.entitlements or {}
  local wallet = profile and profile.wallet or {}
  local recoveryStatus = params.recoveryStatus
    or (active and constants.RECOVERY_STATUS.READY or constants.RECOVERY_STATUS.RECOVERING)
  local pendingReconcile = self:is_account_pending_reconcile(params.accountKey)
  local anyQueryFailed = self:_has_any_query_failed(params.accountKey)
  local isRecovering = (active == nil) or recoveryStatus ~= constants.RECOVERY_STATUS.READY

  local items = {}
  for index, businessId in ipairs(catalog.ORDERED_BUSINESS_IDS) do
    local itemCfg = catalog.find_by_business_id(self.envCatalog, businessId)
    local runtimeCheck = catalog_validator.validate_runtime_item(
      self.envCatalog,
      params.runtimeGoods,
      businessId,
      params.options
    )
    local queryFailed = self:_is_query_failed(params.accountKey, businessId)
    local pendingCount = count_pending_verifications_for(profile, businessId)
    local owned = owns_item(entitlements, businessId)
    local creditedCount = profile_schema.get_credited_count(profile, businessId)
    local openCheck = catalog_validator.validate_open_panel({
      envCatalog = self.envCatalog,
      runtimeGoods = params.runtimeGoods,
      businessId = businessId,
      options = params.options,
      accountState = {
        recovering = isRecovering,
        verifying = queryFailed or pendingReconcile or pendingCount > 0,
        queryFailed = queryFailed,
        owned = owned,
        creditedCount = creditedCount,
      },
    })

    items[index] = {
      businessId = businessId,
      rawId = itemCfg and itemCfg.rawId or nil,
      catalogValid = runtimeCheck.ok == true,
      owned = owned,
      equipped = profile and profile.equipment.skinKey == businessId,
      offer = itemCfg.pack and pendingCount == 0 and not isRecovering and not queryFailed and not pendingReconcile
        and offer_pack(self, profile, params.entryId, businessId),
      autoAimEnabled = (businessId == catalog.BUSINESS_IDS.AUTO_AIM)
        and (entitlements.autoAimEnabled == true)
        or false,
      creditedCount = creditedCount,
      permanentLimit = itemCfg and itemCfg.permanentLimit or 0,
      pendingVerificationCount = pendingCount,
      queryFailed = queryFailed,
      canOpenPanel = openCheck.allowed == true,
      blockReason = openCheck.allowed and nil or openCheck.reason,
    }
  end

  return protocol.build_shop_state_sync({
    entryId = params.entryId or (active and active.entryId or "pending"),
    snapshotVersion = params.snapshotVersion or 1,
    recoveryStatus = recoveryStatus,
    reconciling = params.reconciling == true or anyQueryFailed,
    pendingReconcile = pendingReconcile,
    diamondBalance = wallet.diamondBalance or 0,
    items = items,
  })
end

function LedgerMethods:record_audit_event(entry)
  assert(type(entry) == "table", "audit entry must be a table")
  return append_audit(self, entry)
end

function LedgerMethods:get_audit_log()
  return profile_schema.deep_copy(self.auditLog)
end

function LedgerMethods:get_observed_platform_mappings()
  return profile_schema.deep_copy(self.observedPlatformMappings)
end

return entitlement_ledger
