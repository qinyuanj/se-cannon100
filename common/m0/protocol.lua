-- M0 双端共享协议构造与校验（纯 Lua，零引擎依赖）。
-- 不变式：所有校验函数均为纯函数，不修改输入载荷；服务端身份绝不采信客户端载荷字段。
local identity = require("common.identity")
local constants = require("common.m0.constants")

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
  return string.format(
    "[%s] build=%s proto=%d side=%s session=%s run=%s",
    tostring(banner.repository),
    tostring(banner.buildTag),
    tonumber(banner.protocolVersion) or 0,
    tostring(banner.side),
    tostring(banner.playSessionId),
    tostring(banner.runId)
  )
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
    entryId = fields.entryId,
    voyageId = fields.voyageId,
    snapshotVersion = fields.snapshotVersion,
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
  if payload.protocolVersion ~= constants.PROTOCOL_VERSION then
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
  if not is_positive_integer(payload.snapshotVersion) then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if not is_non_negative_integer(payload.confirmedProgress) then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if not is_valid_entitlements(payload.entitlements) then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  if type(payload.controllable) ~= "boolean" then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end

  if payload.recoveryStatus == constants.RECOVERY_STATUS.READY then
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
  if type(payload.requestId) ~= "string" or not is_non_empty_string(payload.reason) then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  return true, nil
end

function protocol.build_control_input(fields)
  assert(type(fields) == "table", "fields must be a table")
  return {
    type = constants.MESSAGE_TYPES.CONTROL_INPUT,
    protocolVersion = constants.PROTOCOL_VERSION,
    entryId = fields.entryId,
    voyageId = fields.voyageId,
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
    or not is_positive_integer(payload.inputSeq)
    or not is_finite_number(payload.dirX)
    or not is_finite_number(payload.dirZ)
    or not is_finite_number(payload.throttle)
    or type(payload.isStop) ~= "boolean" then
    return false, constants.REJECT_REASON.INVALID_PAYLOAD
  end
  return true, nil
end

return protocol
