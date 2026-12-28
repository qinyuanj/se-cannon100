local catalog = require("common.core.catalog")
local constants = require("common.core.constants")
local protocol = require("common.protocol.protocol")
local sync_client = require("client.rules.sync_client")

local ship_stats = require("common.domain.ship_stats")
local shop_view = {}

local STATUS_LABELS = {
  [constants.SHOP_ITEM_STATUS.RECOVERING] = "恢复中",
  [constants.SHOP_ITEM_STATUS.VERIFYING] = "核对中",
  [constants.SHOP_ITEM_STATUS.PENDING_VERIFICATION] = "待核对",
  [constants.SHOP_ITEM_STATUS.OWNED] = "已拥有",
  [constants.SHOP_ITEM_STATUS.DELIVERED] = "已到账",
  [constants.SHOP_ITEM_STATUS.LIMIT_REACHED] = "已达限购",
  [constants.SHOP_ITEM_STATUS.AVAILABLE] = "可购买",
  [constants.SHOP_ITEM_STATUS.UNAVAILABLE] = "不可购",
}

local RECOVERY_LABELS = {
  [constants.RECOVERY_STATUS.RECOVERING] = "恢复中",
  [constants.RECOVERY_STATUS.READY] = "已就绪",
  [constants.RECOVERY_STATUS.TIMED_OUT] = "同步超时",
  [constants.RECOVERY_STATUS.FAILED] = "恢复失败",
}

local items = catalog.build_environment_catalog().items

local function make_default_raw_item(businessId)
  local cfg = items[businessId]
  return {
    businessId = businessId,
    rawId = nil,
    catalogValid = false,
    owned = false,
    autoAimEnabled = false,
    creditedCount = 0,
    permanentLimit = cfg and cfg.permanentLimit or 0,
    pendingVerificationCount = 0,
    queryFailed = false,
    canOpenPanel = false,
    blockReason = nil,
  }
end

local function make_default_raw_items()
  local result = {}
  for _, id in ipairs(catalog.ORDERED_BUSINESS_IDS) do result[id] = make_default_raw_item(id) end
  return result
end

-- 换入场时清空旧入场的商店投影，代次与版本都按新入场重新计数。
local function switch_entry(state, entryId)
  if state.entryId then state.closedEntryIds[state.entryId] = true end
  state.entryId = entryId
  state.lastShopSyncVersion = 0
  state.hasShopSync = false
  state.reconciling = false
  state.pendingReconcile = false
  state.confirmedProgress = 0
  state.diamondBalance = 0
  state.activePanel = nil
  state.lastRejectReason = nil
  state.lastBlockReason = nil
  state.connectionEpoch = nil
  state.rawItems = make_default_raw_items()
end

-- 旧服务端快照也带代次，但商店包不带代次；只有收到带代次的商店包才视为明确代次服务端。
local function accepts_unstamped_shop_packet(state)
  return state.hasExplicitShopEpoch ~= true
    or state.connectionEpoch == nil
    or state.connectionEpoch <= 1
end

local function compute_item_status(state, rawItem)
  if state.recoveryStatus == constants.RECOVERY_STATUS.TIMED_OUT
    or state.recoveryStatus == constants.RECOVERY_STATUS.FAILED then
    return constants.SHOP_ITEM_STATUS.UNAVAILABLE
  end
  if state.recoveryStatus ~= constants.RECOVERY_STATUS.READY or not state.hasShopSync then
    return constants.SHOP_ITEM_STATUS.RECOVERING
  end
  if rawItem.pendingVerificationCount > 0 then
    return constants.SHOP_ITEM_STATUS.PENDING_VERIFICATION
  end
  if state.reconciling or state.pendingReconcile or rawItem.queryFailed then
    return constants.SHOP_ITEM_STATUS.VERIFYING
  end
  if rawItem.owned then
    return constants.SHOP_ITEM_STATUS.OWNED
  end
  if rawItem.permanentLimit > 0 and rawItem.creditedCount >= rawItem.permanentLimit then
    return constants.SHOP_ITEM_STATUS.LIMIT_REACHED
  end
  if rawItem.creditedCount > 0 then
    return constants.SHOP_ITEM_STATUS.DELIVERED
  end
  if not rawItem.catalogValid or rawItem.rawId == nil then
    return constants.SHOP_ITEM_STATUS.UNAVAILABLE
  end
  return constants.SHOP_ITEM_STATUS.AVAILABLE
end

local function compute_status_label(state, status)
  if state.recoveryStatus == constants.RECOVERY_STATUS.TIMED_OUT then
    return RECOVERY_LABELS[constants.RECOVERY_STATUS.TIMED_OUT]
  end
  if state.recoveryStatus == constants.RECOVERY_STATUS.FAILED then
    return RECOVERY_LABELS[constants.RECOVERY_STATUS.FAILED]
  end
  return STATUS_LABELS[status] or status
end

local function item_detail(item)
  if item.pack then
    if item.beriPerUnit then return "  " .. item.beriPerUnit .. "万贝里" end
    return "  " .. item.diamondPerUnit .. "钻石"
  end
  if not item.diamondPrice then return "" end
  local stats = ship_stats.skin_modifiers(item.businessId)
  if stats.speed > 0 then return "  航速 +" .. stats.speed end
  if stats.hp > 0 then return "  生命 +" .. stats.hp end
  if stats.torpedoDamage > 0 then return "  鱼雷伤害 +" .. stats.torpedoDamage end
  if stats.igniteTick > 0 then return "  点燃伤害 +" .. stats.igniteTick end
  return "  实心弹伤害 +" .. stats.solidDamage
end

local function project_item_view(state, businessId)
  local raw = state.rawItems[businessId] or make_default_raw_item(businessId)
  local item = items[businessId]
  local status = compute_item_status(state, raw)
  local isRecoveringOrVerifying = status == constants.SHOP_ITEM_STATUS.RECOVERING
    or status == constants.SHOP_ITEM_STATUS.VERIFYING
    or status == constants.SHOP_ITEM_STATUS.PENDING_VERIFICATION
    or state.recoveryStatus ~= constants.RECOVERY_STATUS.READY
  local limitReached = (raw.permanentLimit > 0 and raw.creditedCount >= raw.permanentLimit)
    or raw.owned
  local canBuyDiamonds = item.diamondPrice ~= nil and not isRecoveringOrVerifying and not limitReached
    and state.diamondBalance >= item.diamondPrice
  if canBuyDiamonds and status == constants.SHOP_ITEM_STATUS.UNAVAILABLE then
    status = constants.SHOP_ITEM_STATUS.AVAILABLE
  end
  local canOpenPanel = (not isRecoveringOrVerifying)
    and (not limitReached)
    and raw.catalogValid == true
    and raw.rawId ~= nil
    and raw.canOpenPanel == true

  return {
    businessId = businessId,
    title = item.name,
    detail = item_detail(item),
    priceLabel = item.price .. (item.currency == "GOLD" and "金豆" or "乐园币"),
    diamondPrice = item.diamondPrice,
    equipped = raw.equipped == true,
    offer = raw.offer == true and not isRecoveringOrVerifying and not limitReached,
    canBuyDiamonds = canBuyDiamonds,
    status = status,
    statusLabel = compute_status_label(state, status),
    rawId = raw.rawId,
    catalogValid = raw.catalogValid == true,
    owned = raw.owned == true,
    autoAimEnabled = raw.autoAimEnabled == true,
    canToggleAutoAim = businessId == catalog.BUSINESS_IDS.AUTO_AIM
      and raw.owned == true
      and state.recoveryStatus == constants.RECOVERY_STATUS.READY,
    creditedCount = raw.creditedCount,
    permanentLimit = raw.permanentLimit,
    pendingVerificationCount = raw.pendingVerificationCount,
    limitReached = limitReached,
    canOpenPanel = canOpenPanel,
    blockReason = raw.blockReason,
  }
end

function shop_view.new()
  return {
    entryId = nil,
    connectionEpoch = nil,
    lastShopSyncVersion = 0,
    hasShopSync = false,
    hasExplicitShopEpoch = false,
    closedEntryIds = {},
    recoveryStatus = constants.RECOVERY_STATUS.RECOVERING,
    reconciling = false,
    pendingReconcile = false,
    confirmedProgress = 0,
    diamondBalance = 0,
    activePanel = nil,
    lastRejectReason = nil,
    lastBlockReason = nil,
    rawItems = make_default_raw_items(),
  }
end

function shop_view.apply_recovery_status(state, recoveryStatus, snapshot)
  if type(snapshot) == "table" then
    local snapshotEntryId = type(snapshot.entryId) == "string" and #snapshot.entryId > 0
      and snapshot.entryId or nil
    if snapshotEntryId ~= nil then
      if state.closedEntryIds[snapshotEntryId] then
        return { action = "ignored_entry" }
      end
      if state.entryId ~= snapshotEntryId then
        switch_entry(state, snapshotEntryId)
      end
    end
    if type(snapshot.connectionEpoch) == "number" then
      if state.connectionEpoch ~= nil and snapshot.connectionEpoch < state.connectionEpoch then
        return { action = "ignored_stale_connection" }
      end
      if state.connectionEpoch ~= nil and state.connectionEpoch ~= snapshot.connectionEpoch then
        state.activePanel = nil
      end
      state.connectionEpoch = snapshot.connectionEpoch
    end
  end
  state.recoveryStatus = recoveryStatus or constants.RECOVERY_STATUS.RECOVERING
  if state.recoveryStatus == constants.RECOVERY_STATUS.RECOVERING
    or state.recoveryStatus == constants.RECOVERY_STATUS.READY then
    state.lastRejectReason = nil
  end
  if type(snapshot) == "table" then
    if type(snapshot.confirmedProgress) == "number" then
      state.confirmedProgress = snapshot.confirmedProgress
    end
    if type(snapshot.reason) == "string" and #snapshot.reason > 0
      and state.recoveryStatus == constants.RECOVERY_STATUS.FAILED then
      state.lastRejectReason = snapshot.reason
    end
    if type(snapshot.entitlements) == "table" then
      state.diamondBalance = snapshot.entitlements.diamondBalance or state.diamondBalance
      local autoAim = state.rawItems[catalog.BUSINESS_IDS.AUTO_AIM]
      autoAim.owned = snapshot.entitlements.autoAimOwned == true
      autoAim.autoAimEnabled = snapshot.entitlements.autoAimEnabled == true
    end
  end
  return { action = "updated" }
end

function shop_view.get_status_summary(state)
  local canRetrySync = state.recoveryStatus == constants.RECOVERY_STATUS.TIMED_OUT
    or state.recoveryStatus == constants.RECOVERY_STATUS.FAILED
  local canReconcile = state.recoveryStatus == constants.RECOVERY_STATUS.READY
    and type(state.entryId) == "string"
    and #state.entryId > 0
  return {
    recoveryStatus = state.recoveryStatus,
    recoveryLabel = RECOVERY_LABELS[state.recoveryStatus] or tostring(state.recoveryStatus),
    canRetrySync = canRetrySync,
    canReconcile = canReconcile,
    confirmedProgress = state.confirmedProgress or 0,
    diamondBalance = state.diamondBalance or 0,
    lastRejectReason = state.lastRejectReason,
    lastBlockReason = state.lastBlockReason,
  }
end

function shop_view.apply_shop_state_sync(state, payload)
  local ok = protocol.validate_shop_state_sync(payload)
  if not ok then
    return { action = "ignored_invalid" }
  end
  if state.closedEntryIds[payload.entryId] then
    return { action = "ignored_entry" }
  end
  if state.entryId ~= payload.entryId then
    switch_entry(state, payload.entryId)
  else
    if payload.connectionEpoch == nil and not accepts_unstamped_shop_packet(state) then
      return { action = "ignored_stale_connection" }
    end
    if payload.connectionEpoch ~= nil and state.connectionEpoch ~= nil
      and payload.connectionEpoch < state.connectionEpoch then
      return { action = "ignored_stale_connection" }
    end
  end
  if payload.snapshotVersion < state.lastShopSyncVersion then
    return { action = "ignored_stale_version" }
  end
  if payload.connectionEpoch ~= nil then
    state.hasExplicitShopEpoch = true
    if payload.connectionEpoch ~= state.connectionEpoch then
      state.activePanel = nil
    end
    state.connectionEpoch = payload.connectionEpoch
  end

  state.lastShopSyncVersion = payload.snapshotVersion
  state.hasShopSync = true
  state.recoveryStatus = payload.recoveryStatus
  state.reconciling = payload.reconciling == true
  state.pendingReconcile = payload.pendingReconcile == true
  state.diamondBalance = payload.diamondBalance or 0

  for index = 1, #payload.items do
    local item = payload.items[index]
    state.rawItems[item.businessId] = {
      businessId = item.businessId,
      rawId = item.rawId,
      catalogValid = item.catalogValid == true,
      owned = item.owned == true,
      equipped = item.equipped == true,
      offer = item.offer == true,
      autoAimEnabled = item.autoAimEnabled == true,
      creditedCount = item.creditedCount or 0,
      permanentLimit = item.permanentLimit or 0,
      pendingVerificationCount = item.pendingVerificationCount or 0,
      queryFailed = item.queryFailed == true,
      canOpenPanel = item.canOpenPanel == true,
      blockReason = item.blockReason,
    }
  end

  return {
    action = "applied",
    diamondBalance = state.diamondBalance,
    views = shop_view.get_all_item_views(state),
  }
end

function shop_view.get_item_view(state, businessId)
  return project_item_view(state, businessId)
end

function shop_view.get_all_item_views(state)
  local list = {}
  for index, businessId in ipairs(catalog.ORDERED_BUSINESS_IDS) do
    list[index] = project_item_view(state, businessId)
  end
  return list
end

function shop_view.request_open_panel(state, businessId, sync)
  if not catalog.is_valid_business_id(businessId) then
    return { action = "blocked", reason = constants.REJECT_REASON.INVALID_PAYLOAD }
  end
  local view = project_item_view(state, businessId)
  if not view.canOpenPanel or type(state.entryId) ~= "string" or #state.entryId == 0 then
    local reason = view.blockReason
      or (view.limitReached and constants.REJECT_REASON.PURCHASE_LIMIT_REACHED)
      or constants.REJECT_REASON.SHOP_VERIFYING
    state.lastBlockReason = reason
    return {
      action = "blocked",
      businessId = businessId,
      reason = reason,
    }
  end
  local operationId, deathId
  if sync then
    local death = sync.currentSnapshot and sync.currentSnapshot.combat.death
    deathId = death and death.id
    operationId = sync_client.next_operation_id(sync)
    state.activePanel = {
      businessId = businessId, operationId = operationId, deathId = deathId, opening = true,
    }
  end
  return {
    action = "send_open_panel_request",
    businessId = businessId,
    message = protocol.build_shop_open_panel_request({
      operationId = operationId, deathId = deathId,
      entryId = state.entryId,
      connectionEpoch = state.connectionEpoch,
      businessId = businessId,
    }),
  }
end

function shop_view.handle_open_panel_result(state, payload)
  local ok = protocol.validate_shop_open_panel_result(payload)
  if not ok then
    return { action = "ignored_invalid" }
  end
  if state.entryId ~= nil and payload.entryId ~= state.entryId then
    return { action = "ignored_entry" }
  end
  if payload.connectionEpoch == nil and not accepts_unstamped_shop_packet(state) then
    return { action = "ignored_stale_connection" }
  end
  if payload.connectionEpoch ~= nil and state.connectionEpoch ~= nil
    and payload.connectionEpoch ~= state.connectionEpoch then
    return { action = "ignored_stale_connection" }
  end
  local pending = state.activePanel
  if payload.operationId or catalog.REVIVE_COUNT_FIELDS[payload.businessId] or (pending and pending.opening) then
    if not pending or not pending.opening or pending.operationId ~= payload.operationId
      or pending.businessId ~= payload.businessId or pending.deathId ~= payload.deathId then
      return { action = "ignored_stale_panel" }
    end
  end
  if payload.connectionEpoch ~= nil then state.hasExplicitShopEpoch = true end
  if not payload.allowed then
    state.lastBlockReason = payload.reason
    state.activePanel = nil
    return {
      action = "panel_denied",
      businessId = payload.businessId,
      reason = payload.reason,
    }
  end
  state.activePanel = {
    businessId = payload.businessId,
    deathId = payload.deathId,
    rawId = payload.rawId,
    showTimeSeconds = payload.showTimeSeconds,
  }
  return {
    action = "show_purchase_panel",
    businessId = payload.businessId,
    rawId = payload.rawId,
    showTimeSeconds = payload.showTimeSeconds,
  }
end

function shop_view.handle_panel_cancelled(state, businessId)
  if state.activePanel and (businessId == nil or state.activePanel.businessId == businessId) then
    state.activePanel = nil
  end
  return {
    action = "panel_cancelled",
    businessId = businessId,
    stateChanged = false,
  }
end

function shop_view.request_action(state, sync, action, id)
  if not state.entryId or not state.connectionEpoch or not catalog.valid_shop_action(action, id) then return end
  return protocol.build_shop_action_request({
    entryId = state.entryId, connectionEpoch = state.connectionEpoch,
    businessId = id, action = action, operationId = sync_client.next_operation_id(sync),
  })
end

function shop_view.request_toggle_auto_aim(state, enabled, syncState)
  local view = project_item_view(state, catalog.BUSINESS_IDS.AUTO_AIM)
  if not view.canToggleAutoAim or type(state.entryId) ~= "string" or #state.entryId == 0 then
    return {
      action = "blocked",
      reason = constants.REJECT_REASON.ENTITLEMENT_NOT_OWNED,
    }
  end
  return {
    action = "send_auto_aim_toggle",
    enabled = enabled == true,
    message = protocol.build_auto_aim_toggle_request({
      entryId = state.entryId,
      connectionEpoch = state.connectionEpoch or (syncState and syncState.currentSnapshot
        and syncState.currentSnapshot.connectionEpoch),
      enabled = enabled == true,
      operationId = syncState and sync_client.next_operation_id(syncState),
    }),
  }
end

function shop_view.request_reconcile(state, businessId, trigger)
  if type(state.entryId) ~= "string" or #state.entryId == 0 then
    return { action = "blocked", reason = constants.REJECT_REASON.STALE_ENTRY }
  end
  return {
    action = "send_reconcile_request",
    message = protocol.build_shop_reconcile_request({
      entryId = state.entryId,
      connectionEpoch = state.connectionEpoch,
      businessId = businessId,
      trigger = trigger or "client_report",
    }),
  }
end

local ammo_shop = require("client.rules.ammo_shop")

shop_view.ammo_shop = ammo_shop
shop_view.AMMO_SHOP_ORDER = ammo_shop.ORDER
shop_view.AMMO_SHOP_NAMES = ammo_shop.NAMES
shop_view.AMMO_SHOP_PRICES = ammo_shop.PRICES

function shop_view.new_ammo_shop(opts)
  return ammo_shop.new(opts)
end

function shop_view.apply_ammo_shop_snapshot(state, snapshot, now)
  return ammo_shop.apply_snapshot(state, snapshot, now)
end

function shop_view.get_ammo_shop_view(state, now, serverNow)
  return ammo_shop.project(state, now, serverNow)
end

function shop_view.request_purchase_ammo(state, ammoId, now)
  return ammo_shop.request_purchase(state, ammoId, now)
end

function shop_view.request_select_ammo(state, ammoId, now)
  return ammo_shop.request_select(state, ammoId, now)
end

function shop_view.apply_ammo_shop_receipt(state, msg, now)
  return ammo_shop.apply_receipt(state, msg, now)
end

return shop_view
