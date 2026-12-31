-- M0 双端共享协议构造与校验（纯 Lua，零引擎依赖）。
-- 不变式：所有校验函数均为纯函数，不修改输入载荷；服务端身份绝不采信客户端载荷字段。
local identity = require("common.core.identity")
local constants = require("common.core.constants")
local catalog = require("common.core.catalog")
local combat = require("common.protocol.combat_protocol")

local protocol = {}

local VALID_SIDES = {
  [constants.SIDES.CLIENT] = true,
  [constants.SIDES.SERVER] = true,
}

local VALID_RECOVERY_STATUS = {
  [constants.RECOVERY_STATUS.RECOVERING] = true,
  [constants.RECOVERY_STATUS.READY] = true,
  [constants.RECOVERY_STATUS.FAILED] = true,
}

local SPOOF_IDENTITY_KEYS = { "userId", "accountKey", "playerId" }

local function is_non_empty_string(value)
  return type(value) == "string" and #value > 0
end

local function is_finite_number(value)
  return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function is_positive_integer(value)
  return is_finite_number(value) and math.type(value) == "integer" and value >= 1
end

local function is_non_negative_integer(value)
  return is_finite_number(value) and math.type(value) == "integer" and value >= 0
end

local function is_valid_position(pos)
  return type(pos) == "table"
    and is_finite_number(pos.x)
    and is_finite_number(pos.y)
    and is_finite_number(pos.z)
end

local function is_valid_entitlements(entitlements)
  return type(entitlements) == "table"
    and type(entitlements.autoAimOwned) == "boolean"
    and type(entitlements.autoAimEnabled) == "boolean"
    and is_finite_number(entitlements.diamondBalance)
    and entitlements.diamondBalance >= 0
end

local function check_spoofed_identity(payload, authorityAccountKey, authorityActorKind)
  for _, key in ipairs(SPOOF_IDENTITY_KEYS) do
    local claimed = payload[key]
    if claimed ~= nil and tostring(claimed) ~= tostring(authorityAccountKey) then
      return false
    end
  end
  if payload.actorKind ~= nil and payload.actorKind ~= authorityActorKind then
    return false
  end
  return true
end

function protocol.build_runtime_banner(params)
  assert(type(params) == "table", "params must be a table")
  if VALID_SIDES[params.side] ~= true then
    error("invalid side: " .. tostring(params.side))
  end
  assert(is_non_empty_string(params.playSessionId), "playSessionId must be a non-empty string")
  assert(is_non_empty_string(params.runId), "runId must be a non-empty string")

  return {
    repository = identity.repository,
    buildTag = params.buildTag or constants.BUILD_TAG,
    protocolVersion = constants.PROTOCOL_VERSION,
    side = params.side,
    playSessionId = params.playSessionId,
    runId = params.runId,
  }
end

function protocol.format_runtime_banner(banner)
  local parts = {
    string.format(
    "[%s] build=%s proto=%d side=%s session=%s run=%s",
    tostring(banner.repository),
    tostring(banner.buildTag),
    tonumber(banner.protocolVersion) or 0,
    tostring(banner.side),
    tostring(banner.playSessionId),
    tostring(banner.runId)
    ),
  }
  if type(banner.releaseFingerprint) == "string" and #banner.releaseFingerprint > 0 then
    parts[#parts + 1] = "release=" .. banner.releaseFingerprint
  end
  local versions = type(banner.releaseHandshake) == "table" and banner.releaseHandshake.versions or nil
  if type(versions) == "table" then
    parts[#parts + 1] = "preset=" .. tostring(versions.preset)
    parts[#parts + 1] = "design=" .. tostring(versions.design)
    parts[#parts + 1] = "catalog=" .. tostring(versions.catalog)
  end
  return table.concat(parts, " ")
end

function protocol.build_sync_request(requestId)
  assert(is_non_empty_string(requestId), "requestId must be a non-empty string")
  return {
    type = constants.MESSAGE_TYPES.SYNC_REQUEST,
    protocolVersion = constants.PROTOCOL_VERSION,
    buildTag = constants.BUILD_TAG,
    requestId = requestId,
  }
end

function protocol.validate_sync_request(payload, authorityAccountKey, authorityActorKind)
  if type(payload) ~= "table" then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if payload.type ~= constants.MESSAGE_TYPES.SYNC_REQUEST then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if payload.protocolVersion ~= constants.PROTOCOL_VERSION then
    return false, constants.REJECT_REASON.PROTOCOL_MISMATCH
  end
  if not is_non_empty_string(payload.requestId) then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if payload.buildTag ~= constants.BUILD_TAG then
    return false, constants.REJECT_REASON.PROTOCOL_MISMATCH
  end
  if not is_non_empty_string(authorityAccountKey) then
    return false, constants.REJECT_REASON.IDENTITY_MISMATCH
  end
  if not check_spoofed_identity(payload, authorityAccountKey, authorityActorKind) then
    return false, constants.REJECT_REASON.IDENTITY_MISMATCH
  end
  return true, nil
end

function protocol.build_sync_snapshot(fields)
  assert(type(fields) == "table", "fields must be a table")
  local entitlements = fields.entitlements or {}
  local pos = fields.shipPosition
  return {
    type = constants.MESSAGE_TYPES.SYNC_SNAPSHOT,
    protocolVersion = constants.PROTOCOL_VERSION,
    buildTag = fields.buildTag or constants.BUILD_TAG,
    requestId = fields.requestId,
    recoveryStatus = fields.recoveryStatus,
    connectionEpoch = fields.connectionEpoch or 1,
    entryId = fields.entryId,
    voyageId = fields.voyageId,
    snapshotVersion = fields.snapshotVersion,
    combat = combat.copy(fields.combat or { cooldowns = {} }),
    shipPosition = pos and { x = pos.x, y = pos.y, z = pos.z } or nil,
    shipHeadingDeg = fields.shipHeadingDeg,
    confirmedProgress = fields.confirmedProgress or 0,
    entitlements = {
      autoAimOwned = entitlements.autoAimOwned == true,
      autoAimEnabled = entitlements.autoAimEnabled == true,
      diamondBalance = entitlements.diamondBalance or 0,
    },
    controllable = fields.controllable == true,
  }
end

function protocol.validate_sync_snapshot(payload)
  if type(payload) ~= "table" then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if payload.type ~= constants.MESSAGE_TYPES.SYNC_SNAPSHOT then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if payload.protocolVersion ~= constants.PROTOCOL_VERSION or payload.buildTag ~= constants.BUILD_TAG then
    return false, constants.REJECT_REASON.PROTOCOL_MISMATCH
  end
  if not is_non_empty_string(payload.requestId) then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if not VALID_RECOVERY_STATUS[payload.recoveryStatus] then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if not is_non_empty_string(payload.entryId) then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if not is_positive_integer(payload.snapshotVersion) or not is_positive_integer(payload.connectionEpoch) then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if not is_non_negative_integer(payload.confirmedProgress) then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if not is_valid_entitlements(payload.entitlements) then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if type(payload.controllable) ~= "boolean" or not combat.valid_state(payload.combat) then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end

  if payload.recoveryStatus == constants.RECOVERY_STATUS.READY and payload.voyageId == nil
    and payload.combat.death and payload.combat.hp == 0 then
    if payload.controllable or payload.shipPosition or payload.shipHeadingDeg then
      return false, constants.REJECT_REASON.INVALID_PAYLOAD
    end
  elseif payload.recoveryStatus == constants.RECOVERY_STATUS.READY then
    if not is_non_empty_string(payload.voyageId)
      or not is_valid_position(payload.shipPosition)
      or not is_finite_number(payload.shipHeadingDeg) then
      return false, constants.REJECT_REASON.INVALID_PAYLOAD
    end
  else
    if payload.voyageId ~= nil and not is_non_empty_string(payload.voyageId) then
      return false, constants.REJECT_REASON.INVALID_PAYLOAD
    end
    if payload.shipPosition ~= nil and not is_valid_position(payload.shipPosition) then
      return false, constants.REJECT_REASON.INVALID_PAYLOAD
    end
    if payload.shipHeadingDeg ~= nil and not is_finite_number(payload.shipHeadingDeg) then
      return false, constants.REJECT_REASON.INVALID_PAYLOAD
    end
  end

  return true, nil
end

function protocol.build_sync_rejected(requestId, reason, detail)
  return {
    type = constants.MESSAGE_TYPES.SYNC_REJECTED,
    protocolVersion = constants.PROTOCOL_VERSION,
    buildTag = constants.BUILD_TAG,
    requestId = is_non_empty_string(requestId) and requestId or "",
    reason = reason,
    detail = detail,
  }
end

function protocol.validate_sync_rejected(payload)
  if type(payload) ~= "table" then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if payload.type ~= constants.MESSAGE_TYPES.SYNC_REJECTED then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if payload.protocolVersion ~= constants.PROTOCOL_VERSION or payload.buildTag ~= constants.BUILD_TAG then
    return false, constants.REJECT_REASON.PROTOCOL_MISMATCH
  end
  if type(payload.requestId) ~= "string" or not is_non_empty_string(payload.reason) then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  return true, nil
end

-- 早期操控和商店包没有代次，限第一次连接使用。
local firstConnectionRequests = {
  [constants.MESSAGE_TYPES.CONTROL_INPUT] = true,
  [constants.MESSAGE_TYPES.SHOP_OPEN_PANEL_REQUEST] = true,
  [constants.MESSAGE_TYPES.SHOP_RECONCILE_REQUEST] = true,
  [constants.MESSAGE_TYPES.AUTO_AIM_TOGGLE_REQUEST] = true,
}

function protocol.normalize_request(payload)
  if type(payload) ~= "table" or payload.connectionEpoch ~= nil
    or payload.protocolVersion ~= constants.PROTOCOL_VERSION
    or not firstConnectionRequests[payload.type] then return payload end
  local request = {}
  for key, value in pairs(payload) do request[key] = value end
  request.connectionEpoch = 1
  return request
end

function protocol.build_control_input(fields)
  assert(type(fields) == "table", "fields must be a table")
  return {
    type = constants.MESSAGE_TYPES.CONTROL_INPUT,
    protocolVersion = constants.PROTOCOL_VERSION,
    entryId = fields.entryId,
    voyageId = fields.voyageId,
    connectionEpoch = fields.connectionEpoch or 1,
    inputSeq = fields.inputSeq,
    dirX = fields.dirX or 0,
    dirZ = fields.dirZ or 0,
    throttle = fields.throttle or 0,
    isStop = fields.isStop == true,
  }
end

function protocol.validate_control_input(payload, authorityAccountKey, authorityActorKind)
  if type(payload) ~= "table" then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if payload.type ~= constants.MESSAGE_TYPES.CONTROL_INPUT then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if payload.protocolVersion ~= constants.PROTOCOL_VERSION then
    return false, constants.REJECT_REASON.PROTOCOL_MISMATCH
  end
  if not is_non_empty_string(authorityAccountKey)
    or not check_spoofed_identity(payload, authorityAccountKey, authorityActorKind) then
    return false, constants.REJECT_REASON.IDENTITY_MISMATCH
  end
  if not is_non_empty_string(payload.entryId)
    or not is_non_empty_string(payload.voyageId)
    or not is_positive_integer(payload.connectionEpoch)
    or not is_positive_integer(payload.inputSeq)
    or not is_finite_number(payload.dirX)
    or not is_finite_number(payload.dirZ)
    or not is_finite_number(payload.throttle)
    or type(payload.isStop) ~= "boolean" then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  return true, nil
end

local function valid_panel_context(payload)
  return (payload.operationId == nil or combat.valid_identifier(payload.operationId))
    and (payload.deathId == nil or (is_non_empty_string(payload.deathId) and payload.operationId ~= nil))
end

function protocol.build_shop_open_panel_request(fields)
  assert(type(fields) == "table", "fields must be a table")
  return {
    type = constants.MESSAGE_TYPES.SHOP_OPEN_PANEL_REQUEST,
    operationId = fields.operationId,
    deathId = fields.deathId,
    protocolVersion = constants.PROTOCOL_VERSION,
    entryId = fields.entryId,
    connectionEpoch = fields.connectionEpoch or 1,
    businessId = fields.businessId,
  }
end

function protocol.validate_shop_open_panel_request(payload, authorityAccountKey, authorityActorKind)
  if type(payload) ~= "table" then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if payload.type ~= constants.MESSAGE_TYPES.SHOP_OPEN_PANEL_REQUEST or not valid_panel_context(payload) then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if payload.protocolVersion ~= constants.PROTOCOL_VERSION then
    return false, constants.REJECT_REASON.PROTOCOL_MISMATCH
  end
  if not is_non_empty_string(authorityAccountKey)
    or not check_spoofed_identity(payload, authorityAccountKey, authorityActorKind) then
    return false, constants.REJECT_REASON.IDENTITY_MISMATCH
  end
  if not is_non_empty_string(payload.entryId) or not is_positive_integer(payload.connectionEpoch)
    or not catalog.is_valid_business_id(payload.businessId) then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  return true, nil
end

function protocol.build_shop_open_panel_result(fields)
  assert(type(fields) == "table", "fields must be a table")
  return {
    type = constants.MESSAGE_TYPES.SHOP_OPEN_PANEL_RESULT,
    operationId = fields.operationId,
    deathId = fields.deathId,
    protocolVersion = constants.PROTOCOL_VERSION,
    entryId = fields.entryId,
    connectionEpoch = fields.connectionEpoch,
    businessId = fields.businessId,
    allowed = fields.allowed == true,
    rawId = is_non_empty_string(fields.rawId) and fields.rawId or nil,
    showTimeSeconds = fields.showTimeSeconds ~= nil
      and fields.showTimeSeconds
      or constants.SHOP_DEFAULT_PANEL_SHOW_TIME_SECONDS,
    reason = fields.reason,
  }
end

function protocol.validate_shop_open_panel_result(payload)
  if type(payload) ~= "table" then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if payload.type ~= constants.MESSAGE_TYPES.SHOP_OPEN_PANEL_RESULT or not valid_panel_context(payload) then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if payload.protocolVersion ~= constants.PROTOCOL_VERSION then
    return false, constants.REJECT_REASON.PROTOCOL_MISMATCH
  end
  if not is_non_empty_string(payload.entryId)
    or (payload.connectionEpoch ~= nil and not is_positive_integer(payload.connectionEpoch))
    or not catalog.is_valid_business_id(payload.businessId)
    or type(payload.allowed) ~= "boolean"
    or not is_finite_number(payload.showTimeSeconds)
    or payload.showTimeSeconds < 0 then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if payload.allowed and not is_non_empty_string(payload.rawId) then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  return true, nil
end

function protocol.build_shop_reconcile_request(fields)
  assert(type(fields) == "table", "fields must be a table")
  return {
    type = constants.MESSAGE_TYPES.SHOP_RECONCILE_REQUEST,
    protocolVersion = constants.PROTOCOL_VERSION,
    entryId = fields.entryId,
    connectionEpoch = fields.connectionEpoch or 1,
    businessId = fields.businessId,
    trigger = fields.trigger or "client_report",
  }
end

function protocol.validate_shop_reconcile_request(payload, authorityAccountKey, authorityActorKind)
  if type(payload) ~= "table" then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if payload.type ~= constants.MESSAGE_TYPES.SHOP_RECONCILE_REQUEST then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if payload.protocolVersion ~= constants.PROTOCOL_VERSION then
    return false, constants.REJECT_REASON.PROTOCOL_MISMATCH
  end
  if not is_non_empty_string(authorityAccountKey)
    or not check_spoofed_identity(payload, authorityAccountKey, authorityActorKind) then
    return false, constants.REJECT_REASON.IDENTITY_MISMATCH
  end
  if not is_non_empty_string(payload.entryId) or not is_positive_integer(payload.connectionEpoch)
    or not is_non_empty_string(payload.trigger) then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if payload.businessId ~= nil and not catalog.is_valid_business_id(payload.businessId) then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  return true, nil
end

function protocol.build_auto_aim_toggle_request(fields)
  assert(type(fields) == "table", "fields must be a table")
  return {
    type = constants.MESSAGE_TYPES.AUTO_AIM_TOGGLE_REQUEST,
    protocolVersion = constants.PROTOCOL_VERSION,
    entryId = fields.entryId,
    connectionEpoch = fields.connectionEpoch or 1,
    enabled = fields.enabled == true,
    operationId = fields.operationId,
  }
end

function protocol.validate_auto_aim_toggle_request(payload, authorityAccountKey, authorityActorKind)
  if type(payload) ~= "table" then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if payload.type ~= constants.MESSAGE_TYPES.AUTO_AIM_TOGGLE_REQUEST then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if payload.protocolVersion ~= constants.PROTOCOL_VERSION then
    return false, constants.REJECT_REASON.PROTOCOL_MISMATCH
  end
  if not is_non_empty_string(authorityAccountKey)
    or not check_spoofed_identity(payload, authorityAccountKey, authorityActorKind) then
    return false, constants.REJECT_REASON.IDENTITY_MISMATCH
  end
  if not is_non_empty_string(payload.entryId) or not is_positive_integer(payload.connectionEpoch)
    or type(payload.enabled) ~= "boolean"
    or (payload.operationId ~= nil and (not is_non_empty_string(payload.operationId)
      or #payload.operationId > 160)) then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  return true, nil
end

function protocol.build_shop_action_request(fields)
  return {
    type = constants.MESSAGE_TYPES.SHOP_ACTION_REQUEST, protocolVersion = constants.PROTOCOL_VERSION,
    entryId = fields.entryId, connectionEpoch = fields.connectionEpoch, operationId = fields.operationId,
    action = fields.action, businessId = fields.businessId,
  }
end

function protocol.validate_shop_action_request(payload, accountKey, actorKind)
  return type(payload) == "table" and payload.type == constants.MESSAGE_TYPES.SHOP_ACTION_REQUEST
    and payload.protocolVersion == constants.PROTOCOL_VERSION
    and is_non_empty_string(accountKey) and check_spoofed_identity(payload, accountKey, actorKind)
    and is_non_empty_string(payload.entryId) and is_positive_integer(payload.connectionEpoch)
    and combat.valid_identifier(payload.operationId)
    and catalog.valid_shop_action(payload.action, payload.businessId)
end

local function clone_shop_item_state(item)
  return {
    businessId = item.businessId,
    rawId = is_non_empty_string(item.rawId) and item.rawId or nil,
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

function protocol.build_shop_state_sync(fields)
  assert(type(fields) == "table", "fields must be a table")
  local items = {}
  for index, item in ipairs(fields.items or {}) do
    items[index] = clone_shop_item_state(item)
  end
  return {
    type = constants.MESSAGE_TYPES.SHOP_STATE_SYNC,
    protocolVersion = constants.PROTOCOL_VERSION,
    entryId = fields.entryId,
    connectionEpoch = fields.connectionEpoch,
    snapshotVersion = fields.snapshotVersion or 1,
    recoveryStatus = fields.recoveryStatus,
    reconciling = fields.reconciling == true,
    pendingReconcile = fields.pendingReconcile == true,
    diamondBalance = fields.diamondBalance or 0,
    items = items,
  }
end

local function is_valid_shop_item_state(item)
  if type(item) ~= "table" then
    return false
  end
  if not catalog.is_valid_business_id(item.businessId) then
    return false
  end
  if item.rawId ~= nil and not is_non_empty_string(item.rawId) then
    return false
  end
  return type(item.catalogValid) == "boolean"
    and (item.offer == nil or type(item.offer) == "boolean")
    and (item.equipped == nil or type(item.equipped) == "boolean")
    and type(item.owned) == "boolean"
    and type(item.autoAimEnabled) == "boolean"
    and is_non_negative_integer(item.creditedCount)
    and is_non_negative_integer(item.permanentLimit)
    and is_non_negative_integer(item.pendingVerificationCount)
    and type(item.queryFailed) == "boolean"
    and type(item.canOpenPanel) == "boolean"
end

function protocol.validate_shop_state_sync(payload)
  if type(payload) ~= "table" then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if payload.type ~= constants.MESSAGE_TYPES.SHOP_STATE_SYNC then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if payload.protocolVersion ~= constants.PROTOCOL_VERSION then
    return false, constants.REJECT_REASON.PROTOCOL_MISMATCH
  end
  if not is_non_empty_string(payload.entryId)
    or (payload.connectionEpoch ~= nil and not is_positive_integer(payload.connectionEpoch))
    or not is_positive_integer(payload.snapshotVersion)
    or not VALID_RECOVERY_STATUS[payload.recoveryStatus]
    or type(payload.reconciling) ~= "boolean"
    or type(payload.pendingReconcile) ~= "boolean"
    or not is_finite_number(payload.diamondBalance)
    or payload.diamondBalance < 0
    or type(payload.items) ~= "table" then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  for index = 1, #payload.items do
    if not is_valid_shop_item_state(payload.items[index]) then
      return false, constants.REJECT_REASON.INVALID_PAYLOAD
    end
  end
  return true, nil
end

return protocol
