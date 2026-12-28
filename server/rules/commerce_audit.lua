-- M3 全量 24 项商业化对账、同价防串单与十款皮肤双渠道返还审计引擎（纯 Lua，零引擎依赖）。
-- 不变式：
-- 1. 仅按业务编号、rawId、productId 或 commodityId 识别商品，严禁按展示名匹配。
-- 2. 同一交付来源锁定单一入账模式（unique_delivery_id / monotonic_cumulative_count / mutable_inventory_only），禁止混用。
-- 3. 皮肤双渠道竞态返还严格一次：钻石购肤后收到同款金豆交付返还实扣钻石并登记已返，重复交付绝不二次返还。
-- 4. 余额消费或复活次数使用绝不回退已入账份数与永久领取标记。
local commerce_catalog = require("common.domain.commerce_catalog")

local commerce_audit = {
  DELIVERY_BASIS = {
    UNIQUE_DELIVERY_ID = "unique_delivery_id",
    MONOTONIC_CUMULATIVE_COUNT = "monotonic_cumulative_count",
    MUTABLE_INVENTORY_ONLY = "mutable_inventory_only",
  },
  PENDING_STATUS_LABEL = "交付依据待核实",
}

local AuditMethods = {}
AuditMethods.__index = AuditMethods

local VALID_DELIVERY_BASIS = {
  [commerce_audit.DELIVERY_BASIS.UNIQUE_DELIVERY_ID] = true,
  [commerce_audit.DELIVERY_BASIS.MONOTONIC_CUMULATIVE_COUNT] = true,
  [commerce_audit.DELIVERY_BASIS.MUTABLE_INVENTORY_ONLY] = true,
}

local function is_non_empty_string(value)
  return type(value) == "string" and #value > 0
end

local function is_positive_integer(value)
  return type(value) == "number" and math.type(value) == "integer" and value >= 1
end

local function is_non_negative_integer(value)
  return type(value) == "number" and math.type(value) == "integer" and value >= 0
end

local function deep_copy(value)
  if type(value) ~= "table" then
    return value
  end
  local result = {}
  for k, v in pairs(value) do
    result[deep_copy(k)] = deep_copy(v)
  end
  return result
end

local function append_audit(self, record)
  self.auditSeq = self.auditSeq + 1
  local entry = deep_copy(record)
  entry.seq = self.auditSeq
  entry.accountKey = self.accountKey
  self.auditLog[#self.auditLog + 1] = entry
  return entry
end

local function ensure_skin_record(self, skinKey)
  local rec = self.state.entitlements.skins[skinKey]
  if not rec then
    rec = {
      skinKey = skinKey,
      owned = false,
      channels = {
        diamond = false,
        gold = false,
      },
      diamondPaid = 0,
      refundedDiamonds = 0,
      refundCompleted = false,
    }
    self.state.entitlements.skins[skinKey] = rec
  end
  return rec
end

local function validate_price_and_currency(item, request)
  if request.currencyCode ~= nil and request.currencyCode ~= item.currencyCode then
    return false, "currency_mismatch_rejected"
  end
  if request.currency ~= nil and request.currency ~= item.currency then
    return false, "currency_mismatch_rejected"
  end
  if request.paidPrice ~= nil and request.paidPrice ~= item.price then
    return false, "price_mismatch_rejected"
  end
  return true, nil
end

local function resolve_source_key(item, request)
  if is_non_empty_string(request.sourceKey) then
    return request.sourceKey
  end
  local provider = is_non_empty_string(request.providerKind) and request.providerKind or "commodity_service"
  local cid = item.commodityId or item.businessId
  return tostring(provider) .. ":" .. tostring(item.businessId) .. ":" .. tostring(cid)
end

local function resolve_version_key(item, request)
  if is_non_empty_string(request.commodityVersion) then
    return request.commodityVersion
  end
  if is_positive_integer(request.commodityId) then
    return tostring(request.commodityId)
  end
  if is_positive_integer(item.commodityId) then
    return tostring(item.commodityId)
  end
  return "default"
end

local function is_permanent_platform_already_granted(self, item)
  if item.consumptionMode ~= commerce_catalog.CONSUMPTION_MODES.PERMANENT then
    return false
  end
  local entitlements = self.state.entitlements
  if item.category == commerce_catalog.CATEGORIES.FEATURE and item.unlocksAutoAim then
    return entitlements.autoAimOwned == true
  end
  if item.category == commerce_catalog.CATEGORIES.GIFT_PACK then
    return entitlements.packsClaimed[item.businessId] == true
  end
  if item.category == commerce_catalog.CATEGORIES.SKIN then
    local skinRec = entitlements.skins[item.skinKey]
    return skinRec ~= nil and skinRec.channels.gold == true
  end
  return false
end

local function record_payment_totals(self, item, grantedUnits)
  if grantedUnits <= 0 then
    return
  end
  local paidAmount = item.price * grantedUnits
  local totals = self.state.totals
  if item.currencyCode == commerce_catalog.CURRENCY_TYPES.GOLD then
    totals.paidGold = totals.paidGold + paidAmount
    if not totals.paidGoldBusinesses[item.businessId] then
      totals.paidGoldBusinesses[item.businessId] = true
      totals.paidGoldItemCount = totals.paidGoldItemCount + 1
    end
  elseif item.currencyCode == commerce_catalog.CURRENCY_TYPES.GALLERY then
    totals.paidGallery = totals.paidGallery + paidAmount
    if not totals.paidGalleryBusinesses[item.businessId] then
      totals.paidGalleryBusinesses[item.businessId] = true
      totals.paidGalleryItemCount = totals.paidGalleryItemCount + 1
    end
  end
end

local function apply_item_grant(self, item, units, request)
  local wallet = self.state.wallet
  local entitlements = self.state.entitlements
  local delta = {
    berries = 0,
    diamonds = 0,
    refundedDiamonds = 0,
    reviveNow = 0,
    reviveSafe = 0,
    outcome = "granted",
  }

  if item.category == commerce_catalog.CATEGORIES.BERRY_PACK then
    local addBerries = item.berryPerUnit * units
    wallet.berries = wallet.berries + addBerries
    delta.berries = addBerries
  elseif item.category == commerce_catalog.CATEGORIES.DIAMOND_PACK then
    local addDiamonds = item.diamondPerUnit * units
    wallet.diamonds = wallet.diamonds + addDiamonds
    delta.diamonds = addDiamonds
  elseif item.category == commerce_catalog.CATEGORIES.GIFT_PACK then
    if item.berryPerUnit then
      wallet.berries = wallet.berries + item.berryPerUnit
      delta.berries = item.berryPerUnit
    end
    if item.diamondPerUnit then
      wallet.diamonds = wallet.diamonds + item.diamondPerUnit
      delta.diamonds = item.diamondPerUnit
    end
    entitlements.packsClaimed[item.businessId] = true
    entitlements.packsClaimedCount[item.businessId] = (entitlements.packsClaimedCount[item.businessId] or 0) + 1
  elseif item.category == commerce_catalog.CATEGORIES.FEATURE and item.unlocksAutoAim then
    entitlements.autoAimOwned = true
    -- 仅在首次由未拥有转为拥有时开启默认自瞄，后续开关偏好独立保留。
    entitlements.autoAimEnabled = true
  elseif item.category == commerce_catalog.CATEGORIES.REVIVE then
    local addCharges = (item.reviveChargesPerUnit or 1) * units
    if item.reviveType == "now" then
      entitlements.reviveCharges.now = entitlements.reviveCharges.now + addCharges
      delta.reviveNow = addCharges
    elseif item.reviveType == "safe" then
      entitlements.reviveCharges.safe = entitlements.reviveCharges.safe + addCharges
      delta.reviveSafe = addCharges
    end
  elseif item.category == commerce_catalog.CATEGORIES.SKIN then
    local skinRec = ensure_skin_record(self, item.skinKey)
    local wasOwned = skinRec.owned == true
    skinRec.owned = true
    skinRec.channels.gold = true

    if not wasOwned then
      if request.isBackfill ~= true or entitlements.equippedSkin == nil then
        entitlements.equippedSkin = item.skinKey
      end
    end

    if skinRec.channels.diamond == true and skinRec.diamondPaid > 0 and skinRec.refundCompleted ~= true then
      local refund = skinRec.diamondPaid
      wallet.diamonds = wallet.diamonds + refund
      skinRec.refundedDiamonds = refund
      skinRec.refundCompleted = true
      self.state.totals.totalRefundedDiamonds = self.state.totals.totalRefundedDiamonds + refund
      delta.refundedDiamonds = refund
      delta.outcome = "granted_with_diamond_refund"
    end
  end

  local tracking = self.state.deliveryTracking
  tracking.creditedCountsByBusiness[item.businessId] = (tracking.creditedCountsByBusiness[item.businessId] or 0) + units
  record_payment_totals(self, item, units)

  return delta
end

function commerce_audit.new(config)
  assert(type(config) == "table", "config must be a table")
  assert(type(config.envCatalog) == "table", "envCatalog must be a table")

  local bindingCheck = commerce_catalog.validate_unique_bindings(config.envCatalog)
  assert(bindingCheck.ok, "envCatalog contains duplicate rawId/productId/commodityId bindings")

  local initialBerries = config.initialBerries or 0
  local initialDiamonds = config.initialDiamonds or 0
  assert(is_non_negative_integer(initialBerries), "initialBerries must be a non-negative integer")
  assert(is_non_negative_integer(initialDiamonds), "initialDiamonds must be a non-negative integer")

  local creditedInit = {}
  for _, businessId in ipairs(commerce_catalog.ORDERED_BUSINESS_IDS) do
    creditedInit[businessId] = 0
  end

  local instance = {
    accountKey = is_non_empty_string(config.accountKey) and config.accountKey or "isolated_account",
    envCatalog = config.envCatalog,
    auditSeq = 0,
    auditLog = {},
    state = {
      wallet = {
        berries = initialBerries,
        diamonds = initialDiamonds,
      },
      entitlements = {
        autoAimOwned = false,
        autoAimEnabled = false,
        packsClaimed = {
          starter_pack = false,
          ship_pack = false,
        },
        packsClaimedCount = {
          starter_pack = 0,
          ship_pack = 0,
        },
        skins = {},
        equippedSkin = nil,
        reviveCharges = {
          now = 0,
          safe = 0,
        },
      },
      deliveryTracking = {
        processedDeliveryIds = {},
        processedDiamondOps = {},
        creditedCountsByBusiness = creditedInit,
        versionCreditedCounts = {},
        sourceBasisLock = {},
        pendingVerifications = {},
        consumedReviveDeaths = {},
      },
      totals = {
        paidGold = 0,
        paidGallery = 0,
        paidGoldItemCount = 0,
        paidGalleryItemCount = 0,
        paidGoldBusinesses = {},
        paidGalleryBusinesses = {},
        totalRefundedDiamonds = 0,
      },
    },
  }
  return setmetatable(instance, AuditMethods)
end

local function make_result(ok, mutated, outcome, item, extra)
  local res = {
    ok = ok,
    mutated = mutated,
    outcome = outcome,
    businessId = item and item.businessId or nil,
    deltaUnits = 0,
    deltaBerries = 0,
    deltaDiamonds = 0,
    refundedDiamonds = 0,
  }
  if type(extra) == "table" then
    for k, v in pairs(extra) do
      res[k] = v
    end
  end
  return res
end

local function check_source_basis_lock(self, sourceKey, basis)
  local locked = self.state.deliveryTracking.sourceBasisLock[sourceKey]
  if locked ~= nil and locked ~= basis and basis ~= commerce_audit.DELIVERY_BASIS.MUTABLE_INVENTORY_ONLY then
    return false, locked
  end
  return true, locked
end

local function lock_source_basis(self, sourceKey, basis)
  if self.state.deliveryTracking.sourceBasisLock[sourceKey] == nil then
    self.state.deliveryTracking.sourceBasisLock[sourceKey] = basis
  end
end

local function compute_allowed_units(self, item, requestedUnits)
  if item.consumptionMode == commerce_catalog.CONSUMPTION_MODES.PERMANENT then
    if is_permanent_platform_already_granted(self, item) then
      return 0, "already_owned_noop"
    end
    return 1, nil
  end

  local limit = item.permanentLimit or 0
  if limit <= 0 then
    return requestedUnits, nil
  end
  local credited = self.state.deliveryTracking.creditedCountsByBusiness[item.businessId] or 0
  local remaining = math.max(0, limit - credited)
  if remaining <= 0 then
    return 0, "limit_reached_blocked"
  end
  return math.min(requestedUnits, remaining), nil
end

local function reconcile_unique_delivery(self, item, resolvedBy, sourceKey, request, nowSeconds)
  local basis = commerce_audit.DELIVERY_BASIS.UNIQUE_DELIVERY_ID
  local deliveryId = request.deliveryId
  if not is_non_empty_string(deliveryId) then
    append_audit(self, {
      timestampSeconds = nowSeconds,
      action = "reconcile_delivery",
      businessId = item.businessId,
      deliveryBasis = basis,
      outcome = "invalid_delivery_id",
    })
    return make_result(false, false, "invalid_delivery_id", item)
  end

  local existing = self.state.deliveryTracking.processedDeliveryIds[deliveryId]
  if existing then
    if existing.businessId ~= item.businessId then
      append_audit(self, {
        timestampSeconds = nowSeconds,
        action = "reconcile_delivery",
        businessId = item.businessId,
        existingBusinessId = existing.businessId,
        deliveryId = deliveryId,
        deliveryBasis = basis,
        outcome = "delivery_id_business_conflict",
      })
      return make_result(false, false, "delivery_id_business_conflict", item, {
        existingBusinessId = existing.businessId,
      })
    end
    append_audit(self, {
      timestampSeconds = nowSeconds,
      action = "reconcile_delivery",
      businessId = item.businessId,
      deliveryId = deliveryId,
      deliveryBasis = basis,
      outcome = "duplicate_delivery_noop",
    })
    return make_result(true, false, "duplicate_delivery_noop", item, {
      deliveryId = deliveryId,
    })
  end

  local requestedUnits = request.units == nil and 1 or request.units
  if not is_positive_integer(requestedUnits) then
    return make_result(false, false, "invalid_units", item)
  end

  local grantUnits, blockOutcome = compute_allowed_units(self, item, requestedUnits)
  if grantUnits <= 0 then
    local isNoopOk = blockOutcome == "already_owned_noop"
    append_audit(self, {
      timestampSeconds = nowSeconds,
      action = "reconcile_delivery",
      businessId = item.businessId,
      deliveryId = deliveryId,
      deliveryBasis = basis,
      outcome = blockOutcome,
    })
    return make_result(isNoopOk, false, blockOutcome, item, {
      deliveryId = deliveryId,
    })
  end

  lock_source_basis(self, sourceKey, basis)
  local delta = apply_item_grant(self, item, grantUnits, request)
  self.state.deliveryTracking.processedDeliveryIds[deliveryId] = {
    deliveryId = deliveryId,
    businessId = item.businessId,
    units = grantUnits,
    sourceKey = sourceKey,
    timestampSeconds = nowSeconds,
    refundedDiamonds = delta.refundedDiamonds,
  }

  append_audit(self, {
    timestampSeconds = nowSeconds,
    action = "reconcile_delivery",
    businessId = item.businessId,
    resolvedBy = resolvedBy,
    deliveryId = deliveryId,
    deliveryBasis = basis,
    units = grantUnits,
    deltaBerries = delta.berries,
    deltaDiamonds = delta.diamonds,
    refundedDiamonds = delta.refundedDiamonds,
    outcome = delta.outcome,
  })

  return make_result(true, true, delta.outcome, item, {
    deliveryId = deliveryId,
    resolvedBy = resolvedBy,
    deltaUnits = grantUnits,
    deltaBerries = delta.berries,
    deltaDiamonds = delta.diamonds,
    refundedDiamonds = delta.refundedDiamonds,
    clippedByPermanentLimit = grantUnits < requestedUnits,
  })
end

local function reconcile_monotonic_count(self, item, sourceKey, request, nowSeconds)
  local basis = commerce_audit.DELIVERY_BASIS.MONOTONIC_CUMULATIVE_COUNT
  local observedCount = request.observedCount
  if not is_non_negative_integer(observedCount) then
    return make_result(false, false, "invalid_observed_count", item)
  end

  local versionKey = item.businessId .. ":" .. resolve_version_key(item, request)
  local previousCredited = self.state.deliveryTracking.versionCreditedCounts[versionKey] or 0

  if observedCount == previousCredited then
    return make_result(true, false, "already_credited_noop", item)
  end
  if observedCount < previousCredited then
    append_audit(self, {
      timestampSeconds = nowSeconds,
      action = "reconcile_delivery",
      businessId = item.businessId,
      deliveryBasis = basis,
      observedCount = observedCount,
      previousCredited = previousCredited,
      outcome = "count_regression_noop",
    })
    return make_result(true, false, "count_regression_noop", item)
  end

  local requestedDelta = observedCount - previousCredited
  local grantUnits, blockOutcome = compute_allowed_units(self, item, requestedDelta)
  if grantUnits <= 0 then
    local isNoopOk = blockOutcome == "already_owned_noop"
    return make_result(isNoopOk, false, blockOutcome, item)
  end

  lock_source_basis(self, sourceKey, basis)
  local delta = apply_item_grant(self, item, grantUnits, request)
  self.state.deliveryTracking.versionCreditedCounts[versionKey] = previousCredited + grantUnits

  append_audit(self, {
    timestampSeconds = nowSeconds,
    action = "reconcile_delivery",
    businessId = item.businessId,
    deliveryBasis = basis,
    observedCount = observedCount,
    units = grantUnits,
    deltaBerries = delta.berries,
    deltaDiamonds = delta.diamonds,
    refundedDiamonds = delta.refundedDiamonds,
    outcome = delta.outcome,
  })

  return make_result(true, true, delta.outcome, item, {
    deltaUnits = grantUnits,
    deltaBerries = delta.berries,
    deltaDiamonds = delta.diamonds,
    refundedDiamonds = delta.refundedDiamonds,
    clippedByPermanentLimit = grantUnits < requestedDelta,
  })
end

local function reconcile_mutable_inventory(self, item, sourceKey, request, nowSeconds)
  local basis = commerce_audit.DELIVERY_BASIS.MUTABLE_INVENTORY_ONLY
  local observedInventory = request.observedCount == nil and 0 or request.observedCount
  if not is_non_negative_integer(observedInventory) then
    return make_result(false, false, "invalid_observed_count", item)
  end

  local versionKey = resolve_version_key(item, request)
  local credited = self.state.deliveryTracking.creditedCountsByBusiness[item.businessId] or 0
  local verificationId = is_non_empty_string(request.verificationId)
    and request.verificationId
    or string.format("%s:pending:%s:%s:%d:%d", item.businessId, sourceKey, versionKey, observedInventory, credited)

  local existingPending = self.state.deliveryTracking.pendingVerifications[verificationId]
  if existingPending then
    return make_result(true, false, "pending_verification_exists", item, {
      verificationId = verificationId,
    })
  end

  self.state.deliveryTracking.pendingVerifications[verificationId] = {
    verificationId = verificationId,
    businessId = item.businessId,
    status = "pending_verification",
    statusLabel = commerce_audit.PENDING_STATUS_LABEL,
    sourceKey = sourceKey,
    commodityVersion = versionKey,
    observedInventoryCount = observedInventory,
    creditedUnitsAtObservation = credited,
    externalEvidence = deep_copy(request.externalEvidence or {}),
    createdAtSeconds = nowSeconds,
  }

  append_audit(self, {
    timestampSeconds = nowSeconds,
    action = "reconcile_delivery",
    businessId = item.businessId,
    deliveryBasis = basis,
    verificationId = verificationId,
    observedInventoryCount = observedInventory,
    outcome = "pending_verification_recorded",
  })

  return make_result(true, true, "pending_verification_recorded", item, {
    verificationId = verificationId,
  })
end

local BASIS_HANDLERS = {
  [commerce_audit.DELIVERY_BASIS.UNIQUE_DELIVERY_ID] = reconcile_unique_delivery,
  [commerce_audit.DELIVERY_BASIS.MONOTONIC_CUMULATIVE_COUNT] = function(self, item, _, sourceKey, request, nowSeconds)
    return reconcile_monotonic_count(self, item, sourceKey, request, nowSeconds)
  end,
  [commerce_audit.DELIVERY_BASIS.MUTABLE_INVENTORY_ONLY] = function(self, item, _, sourceKey, request, nowSeconds)
    return reconcile_mutable_inventory(self, item, sourceKey, request, nowSeconds)
  end,
}

function AuditMethods:reconcile_delivery(request)
  assert(type(request) == "table", "request must be a table")
  local nowSeconds = request.nowSeconds or 0
  local basis = request.deliveryBasis or commerce_audit.DELIVERY_BASIS.UNIQUE_DELIVERY_ID

  local handler = VALID_DELIVERY_BASIS[basis] and BASIS_HANDLERS[basis] or nil
  if not handler then
    append_audit(self, {
      timestampSeconds = nowSeconds,
      action = "reconcile_delivery",
      deliveryBasis = basis,
      outcome = "invalid_delivery_basis",
    })
    return make_result(false, false, "invalid_delivery_basis", nil)
  end

  local item, resolvedBy = commerce_catalog.resolve_delivery_target(self.envCatalog, request)
  if not item then
    local outcome = resolvedBy or "target_not_found"
    append_audit(self, {
      timestampSeconds = nowSeconds,
      action = "reconcile_delivery",
      deliveryBasis = basis,
      deliveryId = request.deliveryId,
      rawId = request.rawId,
      commodityId = request.commodityId,
      outcome = outcome,
    })
    return make_result(false, false, outcome, nil)
  end

  local priceOk, priceErr = validate_price_and_currency(item, request)
  if not priceOk then
    append_audit(self, {
      timestampSeconds = nowSeconds,
      action = "reconcile_delivery",
      businessId = item.businessId,
      deliveryBasis = basis,
      deliveryId = request.deliveryId,
      paidPrice = request.paidPrice,
      outcome = priceErr,
    })
    return make_result(false, false, priceErr, item)
  end

  local sourceKey = resolve_source_key(item, request)
  local basisOk, lockedBasis = check_source_basis_lock(self, sourceKey, basis)
  if not basisOk then
    append_audit(self, {
      timestampSeconds = nowSeconds,
      action = "reconcile_delivery",
      businessId = item.businessId,
      sourceKey = sourceKey,
      deliveryBasis = basis,
      lockedBasis = lockedBasis,
      outcome = "basis_conflict_rejected",
    })
    return make_result(false, false, "basis_conflict_rejected", item, {
      lockedBasis = lockedBasis,
    })
  end

  return handler(self, item, resolvedBy, sourceKey, request, nowSeconds)
end

function AuditMethods:set_auto_aim_enabled(enabled)
  assert(type(enabled) == "boolean", "enabled must be boolean")
  if self.state.entitlements.autoAimOwned ~= true then
    return { ok = false, outcome = "entitlement_not_owned" }
  end
  self.state.entitlements.autoAimEnabled = enabled
  return { ok = true, autoAimEnabled = enabled }
end

function AuditMethods:purchase_skin_with_diamonds(request)
  assert(type(request) == "table", "request must be a table")
  local nowSeconds = request.nowSeconds or 0

  local businessId = request.businessId
  if businessId == nil and request.skinKey ~= nil then
    businessId = request.skinKey
  end

  if businessId == nil then
    local outcome = (request.displayName ~= nil or request.name ~= nil)
      and "name_matching_forbidden"
      or "missing_target_identifier"
    append_audit(self, {
      timestampSeconds = nowSeconds,
      action = "purchase_skin_with_diamonds",
      opId = request.opId,
      outcome = outcome,
    })
    return make_result(false, false, outcome, nil, { diamondsSpent = 0 })
  end

  local item = commerce_catalog.find_by_business_id(self.envCatalog, businessId)
  if not item or item.category ~= commerce_catalog.CATEGORIES.SKIN or not is_positive_integer(item.diamondPrice) then
    append_audit(self, {
      timestampSeconds = nowSeconds,
      action = "purchase_skin_with_diamonds",
      businessId = businessId,
      opId = request.opId,
      outcome = "not_a_diamond_skin",
    })
    return make_result(false, false, "not_a_diamond_skin", item, { diamondsSpent = 0 })
  end

  local opId = request.opId
  if is_non_empty_string(opId) then
    local prevOp = self.state.deliveryTracking.processedDiamondOps[opId]
    if prevOp then
      if prevOp.businessId ~= item.businessId then
        return make_result(false, false, "op_id_business_conflict", item, {
          opId = opId,
          diamondsSpent = 0,
        })
      end
      return make_result(true, false, "duplicate_op_noop", item, {
        opId = opId,
        diamondsSpent = 0,
      })
    end
  end

  local skinRec = ensure_skin_record(self, item.skinKey)
  if skinRec.owned == true then
    append_audit(self, {
      timestampSeconds = nowSeconds,
      action = "purchase_skin_with_diamonds",
      businessId = item.businessId,
      opId = opId,
      outcome = "already_owned_rejected",
    })
    return make_result(false, false, "already_owned_rejected", item, {
      opId = opId,
      diamondsSpent = 0,
    })
  end

  local cost = item.diamondPrice
  if self.state.wallet.diamonds < cost then
    append_audit(self, {
      timestampSeconds = nowSeconds,
      action = "purchase_skin_with_diamonds",
      businessId = item.businessId,
      opId = opId,
      cost = cost,
      balance = self.state.wallet.diamonds,
      outcome = "insufficient_diamonds",
    })
    return make_result(false, false, "insufficient_diamonds", item, {
      opId = opId,
      diamondsSpent = 0,
    })
  end

  self.state.wallet.diamonds = self.state.wallet.diamonds - cost
  skinRec.owned = true
  skinRec.channels.diamond = true
  skinRec.diamondPaid = cost
  self.state.entitlements.equippedSkin = item.skinKey

  if is_non_empty_string(opId) then
    self.state.deliveryTracking.processedDiamondOps[opId] = {
      opId = opId,
      businessId = item.businessId,
      diamondsSpent = cost,
      timestampSeconds = nowSeconds,
    }
  end

  append_audit(self, {
    timestampSeconds = nowSeconds,
    action = "purchase_skin_with_diamonds",
    businessId = item.businessId,
    opId = opId,
    diamondsSpent = cost,
    remainingDiamonds = self.state.wallet.diamonds,
    outcome = "purchased_with_diamonds",
  })

  return make_result(true, true, "purchased_with_diamonds", item, {
    opId = opId,
    diamondsSpent = cost,
    remainingDiamonds = self.state.wallet.diamonds,
  })
end

function AuditMethods:consume_revive_charge(request)
  assert(type(request) == "table", "request must be a table")
  local nowSeconds = request.nowSeconds or 0
  local reviveType = request.reviveType
  local deathId = request.deathId

  if reviveType ~= "now" and reviveType ~= "safe" then
    return make_result(false, false, "invalid_revive_type", nil)
  end
  if not is_non_empty_string(deathId) then
    return make_result(false, false, "invalid_death_id", nil)
  end

  local businessId = reviveType == "now"
    and commerce_catalog.BUSINESS_IDS.REVIVE_NOW
    or commerce_catalog.BUSINESS_IDS.REVIVE_SAFE
  local item = commerce_catalog.find_by_business_id(self.envCatalog, businessId)

  local existing = self.state.deliveryTracking.consumedReviveDeaths[deathId]
  if existing then
    if existing.reviveType ~= reviveType then
      return make_result(false, false, "death_id_revive_type_conflict", item, {
        deathId = deathId,
      })
    end
    return make_result(true, false, "duplicate_death_consume_noop", item, {
      deathId = deathId,
      remainingCharges = self.state.entitlements.reviveCharges[reviveType],
    })
  end

  local charges = self.state.entitlements.reviveCharges[reviveType] or 0
  if charges < 1 then
    append_audit(self, {
      timestampSeconds = nowSeconds,
      action = "consume_revive_charge",
      businessId = businessId,
      deathId = deathId,
      outcome = "insufficient_revive_charges",
    })
    return make_result(false, false, "insufficient_revive_charges", item, {
      deathId = deathId,
      remainingCharges = charges,
    })
  end

  self.state.entitlements.reviveCharges[reviveType] = charges - 1
  self.state.deliveryTracking.consumedReviveDeaths[deathId] = {
    deathId = deathId,
    reviveType = reviveType,
    businessId = businessId,
    timestampSeconds = nowSeconds,
  }

  append_audit(self, {
    timestampSeconds = nowSeconds,
    action = "consume_revive_charge",
    businessId = businessId,
    deathId = deathId,
    remainingCharges = self.state.entitlements.reviveCharges[reviveType],
    outcome = "revive_charge_consumed",
  })

  return make_result(true, true, "revive_charge_consumed", item, {
    deathId = deathId,
    remainingCharges = self.state.entitlements.reviveCharges[reviveType],
  })
end

function AuditMethods:get_summary()
  local ownedSkins = {}
  for _, skinId in ipairs(commerce_catalog.ORDERED_SKIN_IDS) do
    local rec = self.state.entitlements.skins[skinId]
    if rec and rec.owned == true then
      ownedSkins[#ownedSkins + 1] = skinId
    end
  end

  local processedDeliveryCount = 0
  for _ in pairs(self.state.deliveryTracking.processedDeliveryIds) do
    processedDeliveryCount = processedDeliveryCount + 1
  end

  local pendingVerificationCount = 0
  for _ in pairs(self.state.deliveryTracking.pendingVerifications) do
    pendingVerificationCount = pendingVerificationCount + 1
  end

  return {
    accountKey = self.accountKey,
    berries = self.state.wallet.berries,
    diamonds = self.state.wallet.diamonds,
    ownedSkinCount = #ownedSkins,
    ownedSkins = ownedSkins,
    equippedSkin = self.state.entitlements.equippedSkin,
    skins = deep_copy(self.state.entitlements.skins),
    autoAimOwned = self.state.entitlements.autoAimOwned,
    autoAimEnabled = self.state.entitlements.autoAimEnabled,
    packsClaimed = deep_copy(self.state.entitlements.packsClaimed),
    packsClaimedCount = deep_copy(self.state.entitlements.packsClaimedCount),
    reviveCharges = deep_copy(self.state.entitlements.reviveCharges),
    paidGold = self.state.totals.paidGold,
    paidGallery = self.state.totals.paidGallery,
    paidGoldItemCount = self.state.totals.paidGoldItemCount,
    paidGalleryItemCount = self.state.totals.paidGalleryItemCount,
    totalRefundedDiamonds = self.state.totals.totalRefundedDiamonds,
    creditedCountsByBusiness = deep_copy(self.state.deliveryTracking.creditedCountsByBusiness),
    processedDeliveryCount = processedDeliveryCount,
    pendingVerificationCount = pendingVerificationCount,
  }
end

function AuditMethods:get_audit_log()
  return deep_copy(self.auditLog)
end

return commerce_audit
