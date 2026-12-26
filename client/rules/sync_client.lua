-- 客户端快照同步、补发/超时、版本筛选与独立就绪判定规则（纯 Lua，零引擎依赖）。
-- 不变式：仅在 network 就绪后才可发送同步请求；超时或失败绝不在本地创建新档或新船；
-- 角色晚到或重建仅触发重新挂接表现，不修改当前入场或出船标识。
local constants = require("common.m0.constants")
local protocol = require("common.m0.protocol")

local sync_client = {}

local function next_request_id(state)
  state.requestSeq = state.requestSeq + 1
  return string.format("%s:req:%d", state.runId, state.requestSeq)
end

local function can_bind_presentation(state)
  return state.readiness.scene
    and state.readiness.character
    and state.hasAuthorizedShip
    and state.currentSnapshot ~= nil
end

local function make_bind_result(state)
  local snap = state.currentSnapshot
  return {
    action = "bind_presentation",
    entryId = snap.entryId,
    voyageId = snap.voyageId,
    characterId = state.characterId,
    shipPosition = snap.shipPosition,
    shipHeadingDeg = snap.shipHeadingDeg,
  }
end

local function begin_new_request(state, nowSeconds)
  local requestId = next_request_id(state)
  state.pendingRequestId = requestId
  state.awaitingSnapshot = true
  state.retriesUsed = 0
  state.nextRetryAtSeconds = nowSeconds + constants.SYNC_RETRY_INTERVAL_SECONDS
  if not state.hasAuthorizedShip then
    state.recoveryStatus = constants.RECOVERY_STATUS.RECOVERING
  end
  return {
    action = "send_sync_request",
    requestId = requestId,
    retriesUsed = 0,
    message = protocol.build_sync_request(requestId),
  }
end

function sync_client.new(config)
  assert(type(config) == "table", "config must be a table")
  assert(type(config.runId) == "string" and #config.runId > 0, "runId must be a non-empty string")

  return {
    runId = config.runId,
    requestSeq = 0,
    readiness = {
      scene = false,
      character = false,
      network = false,
    },
    characterId = nil,
    pendingRequestId = nil,
    awaitingSnapshot = false,
    retriesUsed = 0,
    nextRetryAtSeconds = nil,
    recoveryStatus = constants.RECOVERY_STATUS.RECOVERING,
    lastRejectReason = nil,
    activeEntryId = nil,
    lastSnapshotVersion = 0,
    closedEntryIds = {},
    currentSnapshot = nil,
    hasAuthorizedShip = false,
  }
end

function sync_client.set_network_ready(state, ready)
  state.readiness.network = ready == true
  return { action = "readiness_updated", kind = "network", ready = state.readiness.network }
end

function sync_client.set_scene_ready(state, ready)
  state.readiness.scene = ready == true
  if can_bind_presentation(state) then
    return make_bind_result(state)
  end
  return { action = "readiness_updated", kind = "scene", ready = state.readiness.scene }
end

function sync_client.set_character_ready(state, ready, characterId)
  state.readiness.character = ready == true
  state.characterId = ready and characterId or nil
  if can_bind_presentation(state) then
    return make_bind_result(state)
  end
  return {
    action = "readiness_updated",
    kind = "character",
    ready = state.readiness.character,
    characterId = state.characterId,
  }
end

function sync_client.start_sync(state, nowSeconds)
  if not state.readiness.network then
    return { action = "blocked_network_not_ready" }
  end
  return begin_new_request(state, nowSeconds)
end

function sync_client.retry_sync(state, nowSeconds)
  if not state.readiness.network then
    return { action = "blocked_network_not_ready" }
  end
  state.lastRejectReason = nil
  return begin_new_request(state, nowSeconds)
end

function sync_client.tick(state, nowSeconds)
  if not state.awaitingSnapshot or state.pendingRequestId == nil then
    return { action = "noop" }
  end
  if nowSeconds < state.nextRetryAtSeconds then
    return { action = "noop" }
  end

  if state.retriesUsed < constants.SYNC_MAX_RETRY_COUNT then
    state.retriesUsed = state.retriesUsed + 1
    state.nextRetryAtSeconds = nowSeconds + constants.SYNC_RETRY_INTERVAL_SECONDS
    return {
      action = "send_sync_request",
      requestId = state.pendingRequestId,
      retriesUsed = state.retriesUsed,
      message = protocol.build_sync_request(state.pendingRequestId),
    }
  end

  state.awaitingSnapshot = false
  state.recoveryStatus = constants.RECOVERY_STATUS.TIMED_OUT
  return {
    action = "sync_timed_out",
    requestId = state.pendingRequestId,
    retriesUsed = state.retriesUsed,
  }
end

function sync_client.mark_entry_closed(state, entryId)
  if type(entryId) == "string" and #entryId > 0 then
    state.closedEntryIds[entryId] = true
    if state.activeEntryId == entryId then
      state.activeEntryId = nil
      state.lastSnapshotVersion = 0
      state.currentSnapshot = nil
      state.hasAuthorizedShip = false
    end
  end
end

function sync_client.handle_server_message(state, payload, nowSeconds)
  if type(payload) ~= "table" then
    return { action = "ignored_invalid" }
  end

  if payload.type == constants.MESSAGE_TYPES.SYNC_REJECTED then
    local ok = protocol.validate_sync_rejected(payload)
    if not ok then
      return { action = "ignored_invalid" }
    end
    if state.pendingRequestId ~= nil and payload.requestId ~= "" and payload.requestId ~= state.pendingRequestId then
      return { action = "ignored_request" }
    end
    state.awaitingSnapshot = false
    state.recoveryStatus = constants.RECOVERY_STATUS.FAILED
    state.lastRejectReason = payload.reason
    return {
      action = "rejected",
      reason = payload.reason,
      detail = payload.detail,
    }
  end

  local ok = protocol.validate_sync_snapshot(payload)
  if not ok then
    return { action = "ignored_invalid" }
  end

  local matchesPending = state.awaitingSnapshot and payload.requestId == state.pendingRequestId
  if state.awaitingSnapshot and not matchesPending then
    return { action = "ignored_request" }
  end

  if state.closedEntryIds[payload.entryId] then
    return { action = "ignored_entry" }
  end

  if state.activeEntryId ~= nil and payload.entryId ~= state.activeEntryId then
    if not matchesPending then
      return { action = "ignored_entry" }
    end
    state.closedEntryIds[state.activeEntryId] = true
    state.lastSnapshotVersion = 0
  end

  local sameEntry = state.activeEntryId == payload.entryId
  if sameEntry then
    if payload.snapshotVersion < state.lastSnapshotVersion
      or (payload.snapshotVersion == state.lastSnapshotVersion and not matchesPending) then
      return { action = "ignored_stale_version" }
    end
    if not matchesPending and state.lastSnapshotVersion > 0
      and payload.snapshotVersion > state.lastSnapshotVersion + 1 then
      local resync = begin_new_request(state, nowSeconds)
      return {
        action = "version_gap_resync",
        expectedVersion = state.lastSnapshotVersion + 1,
        receivedVersion = payload.snapshotVersion,
        requestId = resync.requestId,
        message = resync.message,
      }
    end
  end

  state.activeEntryId = payload.entryId
  state.lastSnapshotVersion = payload.snapshotVersion
  state.recoveryStatus = payload.recoveryStatus
  state.currentSnapshot = payload
  state.hasAuthorizedShip = payload.recoveryStatus == constants.RECOVERY_STATUS.READY
    and payload.voyageId ~= nil
  if matchesPending then
    state.awaitingSnapshot = false
  end

  return {
    action = "applied",
    snapshot = payload,
    shouldBindPresentation = can_bind_presentation(state),
  }
end

function sync_client.get_status_summary(state)
  return {
    recoveryStatus = state.recoveryStatus,
    lastRejectReason = state.lastRejectReason,
    hasAuthorizedShip = state.hasAuthorizedShip == true,
    awaitingSnapshot = state.awaitingSnapshot == true,
    activeEntryId = state.activeEntryId,
    confirmedProgress = state.currentSnapshot and state.currentSnapshot.confirmedProgress or 0,
  }
end

return sync_client
