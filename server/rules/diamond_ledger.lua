-- 数量型商品按业务编号、道具版本与交付依据核对，钻石消费沿用旧档操作编号。
-- 不变式：单次主档转换内原子更新钻石余额、按道具版本保存的已入账份数、交付依据与待核对记录；
-- 同一种交付来源只采用唯一入账依据；累计份数倒退绝不下调已入账份数；钻石消费绝不回退已入账份数。
local catalog = require("common.core.catalog")
local profile_schema = require("server.rules.profile_schema")

local diamond_ledger = {
  DELIVERY_BASIS = {
    UNIQUE_DELIVERY_ID = "unique_delivery_id",
    MONOTONIC_CUMULATIVE_COUNT = "monotonic_cumulative_count",
    MUTABLE_INVENTORY_ONLY = "mutable_inventory_only",
  },
  CREDENTIAL_TYPES = {
    PLATFORM_CONFIRMATION = "platform_confirmation",
    TRUSTED_MANUAL_CREDENTIAL = "trusted_manual_credential",
  },
  PENDING_STATUS_LABEL = "交付依据待核实",
}

local LedgerMethods = {}
LedgerMethods.__index = LedgerMethods

local DIAMOND_BUSINESS_ID = catalog.BUSINESS_IDS.DIAMOND_100
local DEFAULT_DIAMOND_ITEM = catalog.get_default_item(DIAMOND_BUSINESS_ID)

local function is_non_empty_string(value)
  return type(value) == "string" and #value > 0
end

local function is_non_negative_integer(value)
  return type(value) == "number" and math.type(value) == "integer" and value >= 0
end

local function is_positive_integer(value)
  return type(value) == "number" and math.type(value) == "integer" and value >= 1
end

local VALID_DELIVERY_BASIS = {
  [diamond_ledger.DELIVERY_BASIS.UNIQUE_DELIVERY_ID] = true,
  [diamond_ledger.DELIVERY_BASIS.MONOTONIC_CUMULATIVE_COUNT] = true,
  [diamond_ledger.DELIVERY_BASIS.MUTABLE_INVENTORY_ONLY] = true,
}

local VALID_CREDENTIAL_TYPES = {
  [diamond_ledger.CREDENTIAL_TYPES.PLATFORM_CONFIRMATION] = true,
  [diamond_ledger.CREDENTIAL_TYPES.TRUSTED_MANUAL_CREDENTIAL] = true,
}

local function resolve_delivery_basis(platformQuery, defaultBasis)
  if type(platformQuery) ~= "table" then
    return defaultBasis
  end
  if VALID_DELIVERY_BASIS[platformQuery.deliveryBasis] then
    return platformQuery.deliveryBasis
  end
  if is_non_empty_string(platformQuery.deliveryId)
    or (type(platformQuery.deliveries) == "table" and #platformQuery.deliveries > 0) then
    return diamond_ledger.DELIVERY_BASIS.UNIQUE_DELIVERY_ID
  end
  if platformQuery.mutableInventoryOnly == true or platformQuery.countSemantics == "mutable_inventory" then
    return diamond_ledger.DELIVERY_BASIS.MUTABLE_INVENTORY_ONLY
  end
  if platformQuery.countSemantics == "monotonic_cumulative" then
    return diamond_ledger.DELIVERY_BASIS.MONOTONIC_CUMULATIVE_COUNT
  end
  return defaultBasis
end

local function get_locked_source_basis(profile, businessId, sourceKey)
  local entitlements = type(profile) == "table" and profile.entitlements or nil
  local ev = type(entitlements) == "table" and entitlements.deliveryEvidence or nil
  local evidence = type(ev) == "table" and ev[businessId] or nil
  local bySource = type(evidence) == "table" and evidence.bySource or nil
  local sourceEntry = type(bySource) == "table" and bySource[sourceKey] or nil
  return type(sourceEntry) == "table" and sourceEntry.basis or nil
end

local function normalize_deliveries(platformQuery, defaultVersionKey)
  local list = {}
  if type(platformQuery.deliveries) == "table" and #platformQuery.deliveries > 0 then
    for index = 1, #platformQuery.deliveries do
      local entry = platformQuery.deliveries[index]
      if type(entry) == "table" and is_non_empty_string(entry.deliveryId) then
        local units = entry.units == nil and 1 or entry.units
        if is_positive_integer(units) then
          list[#list + 1] = {
            deliveryId = entry.deliveryId,
            units = units,
            commodityVersion = is_non_empty_string(entry.commodityVersion)
              and entry.commodityVersion
              or defaultVersionKey,
          }
        end
      end
    end
  elseif is_non_empty_string(platformQuery.deliveryId) then
    local units = platformQuery.units == nil and 1 or platformQuery.units
    if is_positive_integer(units) then
      list[1] = {
        deliveryId = platformQuery.deliveryId,
        units = units,
        commodityVersion = defaultVersionKey,
      }
    end
  end
  return list
end

local function resolve_commodity_version(item, platformQuery)
  if type(platformQuery) == "table" and is_non_empty_string(platformQuery.commodityVersion) then
    return platformQuery.commodityVersion
  end
  if type(platformQuery) == "table" and type(platformQuery.commodityId) == "number" then
    return tostring(platformQuery.commodityId)
  end
  if type(item) == "table" and type(item.commodityId) == "number" then
    return tostring(item.commodityId)
  end
  return "default"
end

local function resolve_source_key(item, platformQuery, versionKey)
  if type(platformQuery) == "table" and is_non_empty_string(platformQuery.sourceKey) then
    return platformQuery.sourceKey
  end
  local provider = type(platformQuery) == "table" and platformQuery.providerKind or "commodity_service"
  local cid = (type(item) == "table" and item.commodityId) or versionKey
  return tostring(provider) .. ":" .. tostring(cid)
end

local function make_version_count_key(businessId, versionKey)
  return businessId .. ":" .. tostring(versionKey)
end

local function ensure_evidence(draft, businessId)
  local ev = draft.entitlements.deliveryEvidence[businessId]
  if type(ev) ~= "table" then
    ev = {
      bySource = {},
      deliveries = {},
      versions = {},
    }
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

local function map_mutation_failure(commitRes, opts)
  local profile = opts.profile
  local basis = opts.deliveryBasis
  local extra = opts.extra
  if commitRes.reason == profile_schema.CANCEL_REASON.ABORTED_BY_MUTATOR then
    local detail = tostring(commitRes.detail or opts.defaultAbortDetail or "noop")
    local okVal = type(opts.isAbortOk) == "function" and opts.isAbortOk(detail) or false
    local res = {
      ok = okVal,
      mutated = false,
      deltaUnits = 0,
      deltaDiamonds = 0,
      grantOutcome = detail,
      deliveryBasis = basis,
      profileRevision = profile and profile.revision or nil,
      profile = profile,
    }
    if opts.includeReasonOnAbort then
      res.reason = okVal and nil or detail
    end
    if type(extra) == "table" then
      for k, v in pairs(extra) do
        res[k] = v
      end
    end
    return res
  end

  local errMsg = commitRes.reason or commitRes.error
  local res = {
    ok = false,
    mutated = false,
    deltaUnits = 0,
    deltaDiamonds = 0,
    grantOutcome = "mutation_failed",
    deliveryBasis = basis,
    error = opts.useReasonField and nil or errMsg,
    reason = opts.useReasonField and errMsg or nil,
    profileRevision = profile and profile.revision or nil,
    profile = profile,
  }
  if type(extra) == "table" then
    for k, v in pairs(extra) do
      res[k] = v
    end
  end
  return res
end

local function get_version_credited_units(draft, businessId, versionKey)
  local credited = draft.entitlements.creditedCounts
  return tonumber(credited[make_version_count_key(businessId, versionKey)]) or 0
end

local function apply_credit_in_draft(draft, item, creditParams)
  local businessId = item.businessId
  local permanentLimit = item.permanentLimit
  local diamondPerUnit = item.diamondPerUnit or 0
  local versionKey = creditParams.versionKey
  local sourceKey = creditParams.sourceKey
  local basis = creditParams.basis
  local requestedUnits = creditParams.units

  local totalCredited = profile_schema.get_credited_count(draft, businessId)
  local versionCredited = get_version_credited_units(draft, businessId, versionKey)
  local remainingQuota = permanentLimit > 0 and math.max(0, permanentLimit - totalCredited) or requestedUnits
  if remainingQuota <= 0 then
    return {
      applied = false,
      reason = "limit_reached_blocked",
      deltaUnits = 0,
      deltaDiamonds = 0,
      totalCredited = totalCredited,
      versionCredited = versionCredited,
    }
  end

  local grantUnits = math.min(requestedUnits, remainingQuota)
  local available = profile_schema.is_revive_business_id(businessId) and (draft.reviveCounts[businessId] or 0)
  if available and grantUnits > profile_schema.MAX_SAFE_INTEGER - math.max(available, totalCredited) then
    return { applied = false, reason = "count_overflow" }
  end
  local grantDiamonds = grantUnits * diamondPerUnit
  local nextTotal = totalCredited + grantUnits
  local nextVersionCount = versionCredited + grantUnits

  draft.wallet.diamondBalance = draft.wallet.diamondBalance + grantDiamonds
  draft.wallet.beriBalance = draft.wallet.beriBalance + grantUnits * (item.beriPerUnit or 0)
  if available then
    draft.reviveCounts[businessId] = available + grantUnits
  end
  draft.entitlements.creditedCounts[make_version_count_key(businessId, versionKey)] = nextVersionCount
  draft.entitlements.creditedCounts[businessId] = nextTotal

  local ev = ensure_evidence(draft, businessId)
  if is_non_empty_string(sourceKey) and is_non_empty_string(basis) then
    if ev.bySource[sourceKey] == nil then
      ev.bySource[sourceKey] = {
        basis = basis,
        lockedAtSeconds = creditParams.nowSeconds,
        commodityVersion = versionKey,
      }
    end
    ev.bySource[sourceKey].lastUpdatedAtSeconds = creditParams.nowSeconds
  end

  local verEv = ev.versions[versionKey]
  if type(verEv) ~= "table" then
    verEv = {
      commodityVersion = versionKey,
      lastCreditedCount = 0,
      highWaterObservedCount = 0,
    }
    ev.versions[versionKey] = verEv
  end
  verEv.lastCreditedCount = nextVersionCount
  if type(creditParams.observedCount) == "number" and creditParams.observedCount > verEv.highWaterObservedCount then
    verEv.highWaterObservedCount = creditParams.observedCount
  end
  verEv.lastUpdatedAtSeconds = creditParams.nowSeconds

  return {
    applied = true,
    clippedByPermanentLimit = grantUnits < requestedUnits,
    deltaUnits = grantUnits,
    deltaDiamonds = grantDiamonds,
    totalCredited = nextTotal,
    versionCredited = nextVersionCount,
    diamondBalance = draft.wallet.diamondBalance,
  }
end

function diamond_ledger.new(config)
  assert(type(config) == "table", "config must be a table")
  assert(type(config.envCatalog) == "table", "envCatalog must be a table")
  assert(type(config.profileStore) == "table", "profileStore must be a table")

  local defaultBasis = config.defaultBasis or diamond_ledger.DELIVERY_BASIS.MUTABLE_INVENTORY_ONLY
  local instance = {
    envCatalog = config.envCatalog,
    profileStore = config.profileStore,
    entitlementLedger = config.entitlementLedger,
    defaultBasis = defaultBasis,
  }
  return setmetatable(instance, LedgerMethods)
end

function LedgerMethods:create_reconcile_handler()
  return function(ctx)
    return self:reconcile(ctx)
  end
end

local function already_delivered(draft, businessId, deliveryId)
  local evidence = draft.entitlements.deliveryEvidence[businessId]
  if evidence and evidence.deliveries and evidence.deliveries[deliveryId] then return true end
  -- 旧批次号含未转义的逗号，只按回执中的实际入账清单认领。
  local prefix = businessId .. ":dlv:"
  for opId, op in pairs(draft.processedOps) do
    if type(opId) == "string" and opId:sub(1, #prefix) == prefix
      and type(op) == "table" and type(op.result) == "table" and type(op.result.appliedDeliveryIds) == "table" then
      for _, id in ipairs(op.result.appliedDeliveryIds) do
        if id == deliveryId then return true end
      end
    end
  end
  if not profile_schema.is_revive_business_id(businessId) then return false end
  -- 旧版复活次数只在操作回执中保留逐笔凭据。
  local old = draft.processedOps["revive_credit:delivery:" .. deliveryId]
  return old and old.result and old.result.businessId == businessId and old.result.deliveryId == deliveryId
end

function diamond_ledger.apply_unique_delivery(draft, item, delivery, sourceKey, nowSeconds)
  if already_delivered(draft, item.businessId, delivery.deliveryId) then
    return { applied = false, reason = "duplicate_delivery_noop" }
  end
  local basis = diamond_ledger.DELIVERY_BASIS.UNIQUE_DELIVERY_ID
  local versionKey = delivery.commodityVersion or resolve_commodity_version(item, delivery)
  sourceKey = sourceKey or resolve_source_key(item, delivery, versionKey)
  local locked = get_locked_source_basis(draft, item.businessId, sourceKey)
  if locked and locked ~= basis then return { applied = false, reason = "basis_conflict_rejected" } end
  local result = apply_credit_in_draft(draft, item, {
    versionKey = versionKey, sourceKey = sourceKey, basis = basis,
    units = delivery.units, nowSeconds = nowSeconds,
  })
  if result.applied then
    local evidence = draft.entitlements.deliveryEvidence[item.businessId]
    evidence.deliveries[delivery.deliveryId] = {
      deliveryId = delivery.deliveryId, basis = basis, sourceKey = sourceKey,
      commodityVersion = versionKey, units = result.deltaUnits, diamonds = result.deltaDiamonds,
      creditedAtSeconds = nowSeconds,
    }
  end
  return result
end

local function encode_id(id)
  return #id .. ":" .. id
end

local function reconcile_unique_deliveries(ctx, params)
  local profile = ctx.profile
  local platformQuery = ctx.platformQuery
  local basis = diamond_ledger.DELIVERY_BASIS.UNIQUE_DELIVERY_ID
  local deliveries = normalize_deliveries(platformQuery, params.versionKey)
  if #deliveries == 0 then
    return {
      ok = false,
      mutated = false,
      deltaUnits = 0,
      deltaDiamonds = 0,
      grantOutcome = "invalid_delivery_id",
      deliveryBasis = basis,
      profileRevision = profile.revision,
      profile = profile,
    }
  end

  local opIds = {}
  for index = 1, #deliveries do
    opIds[index] = encode_id(deliveries[index].deliveryId)
  end
  local opId = ctx.item.businessId .. ":dlv2:" .. table.concat(opIds)

  local commitRes = ctx.store:apply_account_mutation({
    accountKey = ctx.accountKey,
    entryId = ctx.entryId,
    opId = opId,
    opType = ctx.item.businessId .. "_unique_delivery_credit",
    mutator = function(draft)
      local lockedBasis = get_locked_source_basis(draft, ctx.item.businessId, params.sourceKey)
      if lockedBasis ~= nil and lockedBasis ~= basis then
        return false, "basis_conflict_rejected"
      end

      local totalDeltaUnits = 0
      local totalDeltaDiamonds = 0
      local appliedIds = {}
      local clipped = false

      for index = 1, #deliveries do
        local dlv = deliveries[index]
        local creditRes = diamond_ledger.apply_unique_delivery(draft, ctx.item, dlv, params.sourceKey, params.nowSeconds)
        if creditRes.reason ~= "duplicate_delivery_noop" then
          if not creditRes.applied then
            if totalDeltaUnits == 0 or creditRes.reason == "count_overflow" then
              return false, creditRes.reason
            end
            clipped = true
            break
          end
          if creditRes.clippedByPermanentLimit then clipped = true end
          totalDeltaUnits = totalDeltaUnits + creditRes.deltaUnits
          totalDeltaDiamonds = totalDeltaDiamonds + creditRes.deltaDiamonds
          appliedIds[#appliedIds + 1] = dlv.deliveryId
        end
      end

      if totalDeltaUnits == 0 then
        return false, "duplicate_delivery_noop"
      end

      return true, {
        deltaUnits = totalDeltaUnits,
        deltaDiamonds = totalDeltaDiamonds,
        appliedDeliveryIds = appliedIds,
        clippedByPermanentLimit = clipped,
        diamondBalance = draft.wallet.diamondBalance,
        totalCredited = profile_schema.get_credited_count(draft, ctx.item.businessId),
      }
    end,
  }, params.nowSeconds)

  if not commitRes.ok then
    return map_mutation_failure(commitRes, {
      profile = profile,
      deliveryBasis = basis,
      isAbortOk = function(detail)
        return detail ~= "basis_conflict_rejected" and detail ~= "count_overflow"
      end,
    })
  end

  local opResult = type(commitRes.opResult) == "table" and commitRes.opResult or {}
  local isReplay = commitRes.idempotentReplay == true
  return {
    ok = true,
    mutated = not isReplay,
    deltaUnits = isReplay and 0 or (opResult.deltaUnits or 0),
    deltaDiamonds = isReplay and 0 or (opResult.deltaDiamonds or 0),
    clippedByPermanentLimit = opResult.clippedByPermanentLimit == true,
    grantOutcome = isReplay and "duplicate_delivery_noop" or "granted",
    deliveryBasis = basis,
    opId = opId,
    profileRevision = commitRes.revision,
    profile = commitRes.profile,
    sessionProfileData = commitRes.sessionProfileData,
  }
end

local function find_pending_verification(profile, key)
  for _, entry in ipairs(profile.entitlements.pendingVerifications) do
    if type(entry) == "table" and entry.businessId == key.businessId then
      if entry.verificationId == key.verificationId then return entry end
      if key.bySnapshot and entry.sourceKey == key.sourceKey and entry.commodityVersion == key.commodityVersion then
        local sameCount = entry.observedInventoryCount == key.observedInventoryCount
        local credited = entry.creditedUnitsAtObservation
        if entry.resolved then
          local resolvedCount = entry.creditedUnitsAtResolution or (credited and credited + (entry.resolvedDeltaUnits or 0))
          if key.passive and sameCount and resolvedCount == key.creditedUnitsAtObservation then
            return entry
          end
        elseif not credited or credited == key.creditedUnitsAtObservation then
          if sameCount then return entry end
          if entry.automatic and type(entry.observedInventoryCount) == "number" then
            return entry, key.observedInventoryCount > entry.observedInventoryCount
          end
        end
      end
    end
  end
end

local function reconcile_mutable_inventory(ctx, params)
  local profile = ctx.profile
  local platformQuery = ctx.platformQuery
  local basis = diamond_ledger.DELIVERY_BASIS.MUTABLE_INVENTORY_ONLY
  local observedCount = tonumber(platformQuery.count)
  if observedCount == nil then
    observedCount = 0
  end
  if not is_non_negative_integer(observedCount) then
    return {
      ok = false,
      mutated = false,
      deltaUnits = 0,
      deltaDiamonds = 0,
      grantOutcome = "invalid_count",
      deliveryBasis = basis,
      profileRevision = profile.revision,
      profile = profile,
    }
  end

  local rawEvidence = platformQuery.externalEvidence ~= nil
    and platformQuery.externalEvidence
    or ctx.externalEvidence
  local hasEvidence = type(rawEvidence) == "table" and next(rawEvidence) ~= nil
  if observedCount == 0 and not hasEvidence and not ctx.notified then
    return {
      ok = true,
      mutated = false,
      deltaUnits = 0,
      deltaDiamonds = 0,
      grantOutcome = "mutable_inventory_zero_noop",
      deliveryBasis = basis,
      profileRevision = profile.revision,
      profile = profile,
    }
  end

  local creditedUnits = profile_schema.get_credited_count(profile, ctx.item.businessId)
  local explicitVerificationId = is_non_empty_string(platformQuery.verificationId) and platformQuery.verificationId or nil
  local verificationId = explicitVerificationId
    or string.format(
      ctx.item.businessId .. ":pending:%s:%s:%d:%d",
      tostring(params.sourceKey),
      tostring(params.versionKey),
      observedCount,
      creditedUnits
    )

  local key = {
    businessId = ctx.item.businessId, verificationId = verificationId,
    bySnapshot = not explicitVerificationId and not hasEvidence, passive = not ctx.notified,
    sourceKey = params.sourceKey, commodityVersion = params.versionKey,
    observedInventoryCount = observedCount, creditedUnitsAtObservation = creditedUnits,
  }
  local existing, updateCount = find_pending_verification(profile, key)
  if existing and not updateCount then
    return {
      ok = true,
      mutated = false,
      deltaUnits = 0,
      deltaDiamonds = 0,
      verificationId = existing.verificationId,
      grantOutcome = existing.resolved == true and "already_resolved_noop" or "pending_verification_exists",
      deliveryBasis = basis,
      profileRevision = profile.revision,
      profile = profile,
    }
  end

  local opId = ctx.item.businessId .. ":pending:" .. verificationId
  local evidenceCopy = hasEvidence and profile_schema.deep_copy(rawEvidence) or {}
  local commitRes = ctx.store:apply_account_mutation({
    accountKey = ctx.accountKey,
    entryId = ctx.entryId,
    opId = opId,
    opType = ctx.item.businessId .. "_pending_verification",
    mutator = function(draft)
      local found, refresh = find_pending_verification(draft, key)
      if refresh then
        found.observedInventoryCount = observedCount
        return true, { verificationId = found.verificationId, observedInventoryCount = observedCount }
      end
      if found then
        return false, found.resolved == true and "already_resolved_noop" or "pending_verification_exists"
      end
      local pendingRecord = {
        automatic = key.bySnapshot,
        verificationId = verificationId,
        businessId = ctx.item.businessId,
        status = "pending_verification",
        statusLabel = diamond_ledger.PENDING_STATUS_LABEL,
        reason = "mutable_inventory_without_history",
        sourceKey = params.sourceKey,
        commodityId = ctx.item and ctx.item.commodityId or nil,
        commodityVersion = params.versionKey,
        observedInventoryCount = observedCount,
        creditedUnitsAtObservation = profile_schema.get_credited_count(draft, ctx.item.businessId),
        trigger = ctx.trigger or "Reconcile",
        externalEvidence = profile_schema.deep_copy(evidenceCopy),
        createdAtSeconds = params.nowSeconds,
        resolved = false,
        resolvedAtSeconds = nil,
        resolvedDeliveryId = nil,
        resolvedDeltaUnits = 0,
        resolvedDeltaDiamonds = 0,
        resolvedOpId = nil,
        resolvedBy = nil,
      }
      draft.entitlements.pendingVerifications[#draft.entitlements.pendingVerifications + 1] = pendingRecord
      return true, {
        verificationId = verificationId,
        observedInventoryCount = observedCount,
      }
    end,
  }, params.nowSeconds)

  if not commitRes.ok then
    return map_mutation_failure(commitRes, {
      profile = profile,
      deliveryBasis = basis,
      defaultAbortDetail = "pending_verification_exists",
      isAbortOk = function()
        return true
      end,
      extra = { verificationId = verificationId },
    })
  end

  local isReplay = commitRes.idempotentReplay == true
  return {
    ok = true,
    mutated = not isReplay,
    deltaUnits = 0,
    deltaDiamonds = 0,
    verificationId = commitRes.opResult and commitRes.opResult.verificationId or verificationId,
    grantOutcome = isReplay and "pending_verification_exists" or "pending_verification_recorded",
    deliveryBasis = basis,
    opId = opId,
    profileRevision = commitRes.revision,
    profile = commitRes.profile,
    sessionProfileData = commitRes.sessionProfileData,
  }
end

function LedgerMethods:reconcile(ctx)
  assert(type(ctx) == "table", "ctx must be a table")
  local profile = ctx.profile
  ctx.item = ctx.item or catalog.find_by_business_id(self.envCatalog, DIAMOND_BUSINESS_ID)
  local item = ctx.item
  local platformQuery = ctx.platformQuery
  local nowSeconds = ctx.nowSeconds or 0
  local diamondPerUnit = item.diamondPerUnit or 0
  local versionKey = resolve_commodity_version(item, platformQuery)
  local sourceKey = resolve_source_key(item, platformQuery, versionKey)
  local basis = resolve_delivery_basis(platformQuery, self.defaultBasis)

  local lockedBasis = get_locked_source_basis(profile, item.businessId, sourceKey)
  if lockedBasis ~= nil and lockedBasis ~= basis
    and basis ~= diamond_ledger.DELIVERY_BASIS.MUTABLE_INVENTORY_ONLY then
    return {
      ok = false,
      mutated = false,
      deltaUnits = 0,
      deltaDiamonds = 0,
      grantOutcome = "basis_conflict_rejected",
      deliveryBasis = basis,
      lockedDeliveryBasis = lockedBasis,
      profileRevision = profile.revision,
      profile = profile,
    }
  end

  if basis == diamond_ledger.DELIVERY_BASIS.MUTABLE_INVENTORY_ONLY then
    return reconcile_mutable_inventory(ctx, {
      versionKey = versionKey,
      sourceKey = sourceKey,
      nowSeconds = nowSeconds,
    })
  end

  if basis == diamond_ledger.DELIVERY_BASIS.UNIQUE_DELIVERY_ID then
    return reconcile_unique_deliveries(ctx, {
      versionKey = versionKey,
      sourceKey = sourceKey,
      nowSeconds = nowSeconds,
    })
  end

  local observedCount = tonumber(platformQuery.count)
  if not is_non_negative_integer(observedCount) then
    return {
      ok = false,
      mutated = false,
      deltaUnits = 0,
      deltaDiamonds = 0,
      grantOutcome = "invalid_count",
      deliveryBasis = basis,
      profileRevision = profile.revision,
      profile = profile,
    }
  end

  local currentVersionCredited = get_version_credited_units(profile, item.businessId, versionKey)
  if observedCount == currentVersionCredited then
    return {
      ok = true,
      mutated = false,
      deltaUnits = 0,
      deltaDiamonds = 0,
      grantOutcome = "already_credited_noop",
      deliveryBasis = basis,
      profileRevision = profile.revision,
      profile = profile,
    }
  end

  if observedCount < currentVersionCredited then
    return {
      ok = true,
      mutated = false,
      deltaUnits = 0,
      deltaDiamonds = 0,
      grantOutcome = "count_regression_noop",
      deliveryBasis = basis,
      profileRevision = profile.revision,
      profile = profile,
    }
  end

  local rawDelta = observedCount - currentVersionCredited
  local opId = string.format(
    ctx.item.businessId .. ":cum:%s:%d..%d",
    tostring(versionKey),
    currentVersionCredited + 1,
    observedCount
  )

  local commitRes = ctx.store:apply_account_mutation({
    accountKey = ctx.accountKey,
    entryId = ctx.entryId,
    opId = opId,
    opType = ctx.item.businessId .. "_cumulative_credit",
    mutator = function(draft)
      local latestLockedBasis = get_locked_source_basis(draft, ctx.item.businessId, sourceKey)
      if latestLockedBasis ~= nil and latestLockedBasis ~= basis then
        return false, "basis_conflict_rejected"
      end
      local latestVersionCredited = get_version_credited_units(draft, item.businessId, versionKey)
      if observedCount <= latestVersionCredited then
        return false, observedCount < latestVersionCredited and "count_regression_noop" or "already_credited_noop"
      end
      local delta = observedCount - latestVersionCredited
      local creditRes = apply_credit_in_draft(draft, ctx.item, {
        versionKey = versionKey,
        sourceKey = sourceKey,
        basis = basis,
        units = delta,
        observedCount = observedCount,
        nowSeconds = nowSeconds,
      })
      if not creditRes.applied then
        return false, creditRes.reason
      end
      return true, creditRes
    end,
  }, nowSeconds)

  if not commitRes.ok then
    return map_mutation_failure(commitRes, {
      profile = profile,
      deliveryBasis = basis,
      isAbortOk = function(detail)
        return detail ~= "basis_conflict_rejected" and detail ~= "count_overflow"
      end,
    })
  end

  local opResult = type(commitRes.opResult) == "table" and commitRes.opResult or {}
  local isReplay = commitRes.idempotentReplay == true
  return {
    ok = true,
    mutated = not isReplay,
    deltaUnits = isReplay and 0 or (opResult.deltaUnits or rawDelta),
    deltaDiamonds = isReplay and 0 or (opResult.deltaDiamonds or (rawDelta * diamondPerUnit)),
    clippedByPermanentLimit = opResult.clippedByPermanentLimit == true,
    grantOutcome = isReplay and "already_credited_noop" or "granted",
    deliveryBasis = basis,
    opId = opId,
    profileRevision = commitRes.revision,
    profile = commitRes.profile,
    sessionProfileData = commitRes.sessionProfileData,
  }
end

function LedgerMethods:_record_audit(entry)
  if self.entitlementLedger and type(self.entitlementLedger.record_audit_event) == "function" then
    return self.entitlementLedger:record_audit_event(entry)
  end
  return nil
end

function LedgerMethods:spend_diamonds(params)
  assert(type(params) == "table", "params must be a table")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(is_non_empty_string(params.entryId), "entryId required")
  assert(is_non_empty_string(params.opId), "opId required for spend_diamonds")
  assert(is_positive_integer(params.amount), "amount must be a positive integer")

  local nowSeconds = params.nowSeconds or 0
  local amount = params.amount
  local reason = is_non_empty_string(params.reason) and params.reason or "diamond_spend"

  local commitRes = self.profileStore:apply_account_mutation({
    accountKey = params.accountKey,
    entryId = params.entryId,
    opId = params.opId,
    opType = "diamond_spend",
    mutator = function(draft)
      local balance = draft.wallet.diamondBalance or 0
      if balance < amount then
        return false, "insufficient_diamonds"
      end
      draft.wallet.diamondBalance = balance - amount
      -- 扣减钻石只减少余额，绝不修改已入账份数或交付依据。
      return true, {
        spentAmount = amount,
        reason = reason,
        diamondBalance = draft.wallet.diamondBalance,
        creditedCount = profile_schema.get_credited_count(draft, DIAMOND_BUSINESS_ID),
      }
    end,
  }, nowSeconds)

  if not commitRes.ok then
    local failReason = commitRes.reason == profile_schema.CANCEL_REASON.ABORTED_BY_MUTATOR
      and tostring(commitRes.detail or "spend_rejected")
      or tostring(commitRes.reason or commitRes.error or "spend_failed")
    self:_record_audit({
      timestampSeconds = nowSeconds,
      source = "wallet_spend",
      callbackName = "DiamondSpend",
      accountKey = params.accountKey,
      entryId = params.entryId,
      businessId = DIAMOND_BUSINESS_ID,
      deliveryBasis = "wallet_debit",
      grantOutcome = failReason,
      opId = params.opId,
    })
    return {
      ok = false,
      mutated = false,
      idempotentReplay = false,
      reason = failReason,
      opId = params.opId,
    }
  end

  local opResult = type(commitRes.opResult) == "table" and commitRes.opResult or {}
  local isReplay = commitRes.idempotentReplay == true
  self:_record_audit({
    timestampSeconds = nowSeconds,
    source = "wallet_spend",
    callbackName = "DiamondSpend",
    accountKey = params.accountKey,
    entryId = params.entryId,
    businessId = DIAMOND_BUSINESS_ID,
    deliveryBasis = "wallet_debit",
    grantOutcome = isReplay and "spend_replay_noop" or "spent",
    profileRevision = commitRes.revision,
    opId = params.opId,
  })

  return {
    ok = true,
    mutated = not isReplay,
    idempotentReplay = isReplay,
    opId = params.opId,
    spentAmount = opResult.spentAmount or amount,
    diamondBalance = commitRes.profile.wallet.diamondBalance,
    creditedCount = profile_schema.get_credited_count(commitRes.profile, DIAMOND_BUSINESS_ID),
    revision = commitRes.revision,
    profile = commitRes.profile,
    sessionProfileData = commitRes.sessionProfileData,
  }
end

-- #53 旧档可能把同一交付的购买通知和获得通知分存为两条线索。
local function matches_delivery_pair(draft, pending, deliveryId, units)
  local evidence = draft.entitlements.deliveryEvidence[pending.businessId]
  local proof = evidence and evidence.deliveries and evidence.deliveries[deliveryId]
  if not proof or not proof.verificationId or proof.units ~= units then return false end
  local original = find_pending_verification(draft, {
    businessId = pending.businessId, verificationId = proof.verificationId,
  })
  if not original or original.resolvedDeliveryId ~= deliveryId
    or original.sourceKey ~= pending.sourceKey or original.commodityVersion ~= pending.commodityVersion
    or not original.creditedUnitsAtObservation
    or original.creditedUnitsAtObservation ~= pending.creditedUnitsAtObservation then
    return false
  end
  local purchase, obtain = original, pending
  if pending.trigger == "GoodsPurchaseCompleted" then purchase, obtain = pending, original end
  return purchase.trigger == "GoodsPurchaseCompleted" and obtain.trigger == "CommodityObtain"
    and type(purchase.observedInventoryCount) == "number"
    and obtain.observedInventoryCount == purchase.observedInventoryCount + units
end

function LedgerMethods:settle_pending_verification(params)
  assert(type(params) == "table", "params must be a table")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(is_non_empty_string(params.entryId), "entryId required")
  assert(is_non_empty_string(params.verificationId), "verificationId required")
  assert(type(params.credential) == "table", "credential table required")

  local credential = params.credential
  local nowSeconds = params.nowSeconds or 0
  if not VALID_CREDENTIAL_TYPES[credential.credentialType] then
    return {
      ok = false,
      mutated = false,
      deltaUnits = 0,
      deltaDiamonds = 0,
      reason = "untrusted_credential_type",
    }
  end
  if not is_non_empty_string(credential.credentialId) then
    return {
      ok = false,
      mutated = false,
      deltaUnits = 0,
      deltaDiamonds = 0,
      reason = "invalid_credential_id",
    }
  end
  local confirmedUnits = credential.confirmedUnits == nil and 1 or credential.confirmedUnits
  if not is_positive_integer(confirmedUnits) then
    return {
      ok = false,
      mutated = false,
      deltaUnits = 0,
      deltaDiamonds = 0,
      reason = "invalid_confirmed_units",
    }
  end

  local id = params.businessId or DIAMOND_BUSINESS_ID
  local item = catalog.find_by_business_id(self.envCatalog, id)
  if not item or item.consumptionMode ~= catalog.CONSUMPTION_MODES.AMOUNT then
    return { ok = false, reason = "invalid_business_id" }
  end

  local opId = id .. ":settle2:" .. encode_id(params.verificationId) .. encode_id(credential.credentialId)
  local credentialEvidence = type(credential.evidence) == "table"
    and profile_schema.deep_copy(credential.evidence)
    or nil

  local commitRes = self.profileStore:apply_account_mutation({
    accountKey = params.accountKey,
    entryId = params.entryId,
    opId = opId,
    opType = id .. "_settle_pending_verification",
    mutator = function(draft)
      local pending = find_pending_verification(draft, { businessId = id, verificationId = params.verificationId })
      if not pending then
        return false, "verification_not_found"
      end
      if pending.resolved == true then
        return false, "already_resolved_noop"
      end

      local basis = diamond_ledger.DELIVERY_BASIS.UNIQUE_DELIVERY_ID
      local lockedBasis = get_locked_source_basis(draft, id, pending.sourceKey)
      if lockedBasis and lockedBasis ~= basis then return false, "basis_conflict_rejected" end
      local creditRes = diamond_ledger.apply_unique_delivery(draft, item, {
        deliveryId = credential.credentialId, units = confirmedUnits,
        commodityVersion = is_non_empty_string(credential.commodityVersion) and credential.commodityVersion
          or pending.commodityVersion,
      }, pending.sourceKey, nowSeconds)
      if creditRes.applied then
        local proof = draft.entitlements.deliveryEvidence[id].deliveries[credential.credentialId]
        proof.basis = credential.credentialType
        proof.verificationId = params.verificationId
        proof.evidence = credentialEvidence
      elseif creditRes.reason == "duplicate_delivery_noop"
        and matches_delivery_pair(draft, pending, credential.credentialId, confirmedUnits) then
        creditRes.deltaUnits, creditRes.deltaDiamonds = 0, 0
        creditRes.totalCredited = profile_schema.get_credited_count(draft, id)
      else
        return false, creditRes.reason
      end

      pending.resolved = true
      pending.status = "resolved"
      pending.resolvedAtSeconds = nowSeconds
      pending.resolvedDeliveryId = credential.credentialId
      pending.resolvedDeltaUnits = creditRes.deltaUnits
      pending.resolvedDeltaDiamonds = creditRes.deltaDiamonds
      pending.resolvedOpId = opId
      pending.resolvedBy = credential.credentialType
      pending.creditedUnitsAtResolution = creditRes.totalCredited

      return true, {
        deltaUnits = creditRes.deltaUnits,
        deltaDiamonds = creditRes.deltaDiamonds,
        clippedByPermanentLimit = creditRes.clippedByPermanentLimit == true,
        diamondBalance = draft.wallet.diamondBalance,
        totalCredited = creditRes.totalCredited,
      }
    end,
  }, nowSeconds)

  if not commitRes.ok then
    if commitRes.reason == profile_schema.CANCEL_REASON.ABORTED_BY_MUTATOR then
      self:_record_audit({
        timestampSeconds = nowSeconds,
        source = credential.credentialType,
        callbackName = "PendingVerificationSettle",
        accountKey = params.accountKey,
        entryId = params.entryId,
        businessId = id,
        deliveryBasis = credential.credentialType,
        grantOutcome = tostring(commitRes.detail or "noop"),
        opId = opId,
      })
    end
    return map_mutation_failure(commitRes, {
      deliveryBasis = credential.credentialType,
      includeReasonOnAbort = true,
      useReasonField = true,
      isAbortOk = function(detail)
        return detail == "already_resolved_noop"
          or detail == "duplicate_delivery_noop"
          or detail == "limit_reached_blocked"
      end,
      extra = { opId = opId },
    })
  end

  local opResult = type(commitRes.opResult) == "table" and commitRes.opResult or {}
  local isReplay = commitRes.idempotentReplay == true
  self:_record_audit({
    timestampSeconds = nowSeconds,
    source = credential.credentialType,
    callbackName = "PendingVerificationSettle",
    accountKey = params.accountKey,
    entryId = params.entryId,
    businessId = id,
    deliveryBasis = credential.credentialType,
    grantOutcome = isReplay and "already_resolved_noop" or "settled",
    profileRevision = commitRes.revision,
    opId = opId,
  })

  return {
    ok = true,
    mutated = not isReplay,
    deltaUnits = isReplay and 0 or (opResult.deltaUnits or 0),
    deltaDiamonds = isReplay and 0 or (opResult.deltaDiamonds or 0),
    clippedByPermanentLimit = opResult.clippedByPermanentLimit == true,
    grantOutcome = isReplay and "already_resolved_noop" or "settled",
    opId = opId,
    profileRevision = commitRes.revision,
    profile = commitRes.profile,
    sessionProfileData = commitRes.sessionProfileData,
  }
end

function LedgerMethods:record_platform_revocation(params)
  assert(type(params) == "table", "params must be a table")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(is_non_empty_string(params.entryId), "entryId required")
  assert(is_non_empty_string(params.revocationId), "revocationId required")
  assert(is_positive_integer(params.revokedUnits), "revokedUnits must be a positive integer")

  local item = catalog.find_by_business_id(self.envCatalog, DIAMOND_BUSINESS_ID)
  local diamondPerUnit = (item and item.diamondPerUnit) or DEFAULT_DIAMOND_ITEM.diamondPerUnit
  local revokedDiamonds = params.revokedDiamonds ~= nil
    and params.revokedDiamonds
    or (params.revokedUnits * diamondPerUnit)
  assert(is_non_negative_integer(revokedDiamonds), "revokedDiamonds must be a non-negative integer")

  local nowSeconds = params.nowSeconds or 0
  local opId = "diamond_100:revoke:" .. params.revocationId
  local rawPayloadCopy = type(params.rawPayload) == "table"
    and profile_schema.deep_copy(params.rawPayload)
    or {}

  local commitRes = self.profileStore:apply_account_mutation({
    accountKey = params.accountKey,
    entryId = params.entryId,
    opId = opId,
    opType = "diamond_100_platform_revocation_record",
    mutator = function(draft)
      local currentBalance = draft.wallet.diamondBalance or 0
      local currentCredited = profile_schema.get_credited_count(draft, DIAMOND_BUSINESS_ID)
      local involvesSpentBalance = currentBalance < revokedDiamonds

      -- M0 平台撤销只记录原始值与账本快照，绝不凭猜测调整余额或已入账份数。
      local record = {
        revocationId = params.revocationId,
        businessId = DIAMOND_BUSINESS_ID,
        revokedUnits = params.revokedUnits,
        revokedDiamonds = revokedDiamonds,
        involvesSpentBalance = involvesSpentBalance,
        observedDiamondBalance = currentBalance,
        observedCreditedUnits = currentCredited,
        adjustmentApplied = false,
        status = "recorded_no_guess_adjustment",
        rawPayload = profile_schema.deep_copy(rawPayloadCopy),
        recordedAtSeconds = nowSeconds,
      }
      draft.entitlements.revocationRecords[#draft.entitlements.revocationRecords + 1] = record

      return true, {
        revocationId = params.revocationId,
        involvesSpentBalance = involvesSpentBalance,
        balanceAdjusted = false,
        creditedCountAdjusted = false,
        observedDiamondBalance = currentBalance,
        observedCreditedUnits = currentCredited,
      }
    end,
  }, nowSeconds)

  if not commitRes.ok then
    return {
      ok = false,
      mutated = false,
      idempotentReplay = false,
      reason = commitRes.reason or commitRes.error or "revocation_record_failed",
      opId = opId,
    }
  end

  local opResult = type(commitRes.opResult) == "table" and commitRes.opResult or {}
  local isReplay = commitRes.idempotentReplay == true
  self:_record_audit({
    timestampSeconds = nowSeconds,
    source = "platform_revocation",
    callbackName = "PlatformRevocation",
    accountKey = params.accountKey,
    entryId = params.entryId,
    businessId = DIAMOND_BUSINESS_ID,
    deliveryBasis = "platform_revocation_raw",
    grantOutcome = isReplay and "revocation_replay_noop" or "revocation_recorded_only",
    profileRevision = commitRes.revision,
    opId = opId,
  })

  return {
    ok = true,
    mutated = not isReplay,
    idempotentReplay = isReplay,
    involvesSpentBalance = opResult.involvesSpentBalance == true,
    balanceAdjusted = false,
    creditedCountAdjusted = false,
    grantOutcome = isReplay and "revocation_replay_noop" or "revocation_recorded_only",
    opId = opId,
    profileRevision = commitRes.revision,
    profile = commitRes.profile,
  }
end

return diamond_ledger
