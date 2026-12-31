-- 客户端快照同步、补发/超时、版本筛选与独立就绪判定规则（纯 Lua，零引擎依赖）。
-- 不变式：仅在 network 就绪后才可发送同步请求；超时或失败绝不在本地创建新档或新船；
-- 角色晚到或重建仅触发重新挂接表现，不修改当前入场或出船标识。
local constants = require("common.core.constants")
local protocol = require("common.protocol.protocol")
local combat = require("common.protocol.combat_protocol")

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
    and not combat.is_sunk(state.currentSnapshot.combat)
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
    operationSeq = 0,
    pendingWeapons = {},
    area = { version = 0, objects = {} },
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

function sync_client.next_operation_id(state)
  state.operationSeq = state.operationSeq + 1
  return string.format("%s:op:%d", state.runId, state.operationSeq)
end

local function queue_intent(state, intent, nowSeconds, build)
  local snapshot = state.currentSnapshot
  if not state.readiness.network or not snapshot or snapshot.recoveryStatus ~= constants.RECOVERY_STATUS.READY then
    return { action = "blocked", reason = constants.REJECT_REASON.SESSION_NOT_ACTIVE }
  end
  local death = snapshot.combat.death
  local action = build == combat.build_ship_action and type(intent) == "table" and intent.action
  if death and combat.can_use_while_sunk(action) then
    intent = combat.copy(intent)
    intent.deathId = intent.deathId or death.id
  elseif not state.hasAuthorizedShip or (not snapshot.controllable and (action ~= "choose_skill" or death)) then
    return { action = "blocked", reason = constants.REJECT_REASON.SESSION_NOT_ACTIVE }
  end
  local id = sync_client.next_operation_id(state)
  local message, reason = build(snapshot.entryId, snapshot.voyageId, id, intent, snapshot.connectionEpoch)
  if not message then
    return { action = "blocked", reason = reason }
  end
  state.pendingWeapons[id] = {
    message = combat.copy(message), retries = 0, retryAt = nowSeconds + constants.SYNC_RETRY_INTERVAL_SECONDS,
  }
  return { action = "send_weapon_intent", message = message }
end

function sync_client.weapon_intent(state, intent, nowSeconds)
  return queue_intent(state, intent, nowSeconds, combat.build_weapon_intent)
end

function sync_client.ship_action(state, intent, nowSeconds)
  return queue_intent(state, intent, nowSeconds, combat.build_ship_action)
end

function sync_client.request_area(state, nowSeconds)
  if not state.hasAuthorizedShip then return { action = "blocked" } end
  local appliedAreaVersion = state.area.subscribed and state.area.version or nil
  local msg = combat.build_area_request(state.currentSnapshot, next_request_id(state), appliedAreaVersion)
  state.area.pending = { message = msg, retries = 0, retryAt = nowSeconds + constants.SYNC_RETRY_INTERVAL_SECONDS }
  return { action = "send_area_request", message = msg }
end

function sync_client.tick(state, nowSeconds)
  local areaRequest = state.area.pending
  if areaRequest and nowSeconds >= areaRequest.retryAt then
    if areaRequest.retries >= constants.SYNC_MAX_RETRY_COUNT then
      state.area.pending = nil
      state.area.subscribed = false
      return { action = "area_timed_out" }
    end
    areaRequest.retries = areaRequest.retries + 1
    areaRequest.retryAt = nowSeconds + constants.SYNC_RETRY_INTERVAL_SECONDS
    return { action = "send_area_request", message = areaRequest.message }
  end
  for id, pending in pairs(state.pendingWeapons) do
    if nowSeconds >= pending.retryAt then
      if pending.retries >= constants.SYNC_MAX_RETRY_COUNT then
        state.pendingWeapons[id] = nil
        return { action = "weapon_timed_out", operationId = id }
      end
      pending.retries = pending.retries + 1
      pending.retryAt = nowSeconds + constants.SYNC_RETRY_INTERVAL_SECONDS
      return { action = "send_weapon_intent", message = combat.copy(pending.message) }
    end
  end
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
      state.area = { version = 0, objects = {} }
      state.pendingWeapons = {}
      state.hasAuthorizedShip = false
    end
  end
end

local function handle_receipt(state, msg, nowSeconds)
  if not combat.valid_receipt(msg) then return { action = "ignored_invalid" } end
  local pending = state.pendingWeapons[msg.operationId]
  local snapshot = state.currentSnapshot
  if not pending or not snapshot or msg.entryId ~= snapshot.entryId or msg.voyageId ~= snapshot.voyageId
    or msg.connectionEpoch ~= snapshot.connectionEpoch
    or msg.weapon ~= pending.message.weapon or msg.action ~= pending.message.action
    or msg.deathId ~= pending.message.deathId then
    return { action = "ignored_receipt" }
  end
  state.pendingWeapons[msg.operationId] = nil
  local version = msg.snapshotVersion
  if version and version > state.lastSnapshotVersion + 1 and not state.awaitingSnapshot then
    local request = begin_new_request(state, nowSeconds)
    return { action = "version_gap_resync", message = request.message, receipt = msg }
  end
  if version == state.lastSnapshotVersion + 1 then
    state.lastSnapshotVersion = version
    snapshot.snapshotVersion = version
    combat.apply_receipt(snapshot.combat, msg)
  end
  return { action = "receipt", receipt = msg }
end

local function handle_area(state, msg, nowSeconds)
  if not combat.valid_area_message(msg) then return { action = "ignored_invalid" } end
  local area = state.area
  if msg.entryId ~= state.activeEntryId or not state.currentSnapshot
    or msg.connectionEpoch ~= state.currentSnapshot.connectionEpoch
    or msg.voyageId ~= state.currentSnapshot.voyageId then return { action = "ignored_entry" } end
  if msg.type == constants.MESSAGE_TYPES.AREA_SNAPSHOT then
    if not area.pending or msg.requestId ~= area.pending.message.requestId
      or msg.areaVersion < (area.requiredVersion or area.version) then
      return { action = "ignored_request" }
    end
    if msg.claimReplay and area.pending.message.appliedAreaVersion == nil then
      return { action = "ignored_request" }
    end
    area.objects = {}
    area.pending = nil
    area.subscribed = true
    area.requiredVersion = nil
  elseif msg.areaVersion <= area.version then
    return { action = "ignored_stale_version" }
  elseif not area.subscribed or area.pending or msg.areaVersion > area.version + 1 then
    area.requiredVersion = math.max(area.requiredVersion or 0, msg.areaVersion)
    if area.pending then return { action = "awaiting_area" } end
    return sync_client.request_area(state, nowSeconds)
  end
  for id, object in pairs(msg.objects) do area.objects[id] = object end
  for _, id in pairs(msg.removed) do area.objects[id] = nil end
  area.version = msg.areaVersion
  return { action = "area_applied", area = area, hits = msg.hits, claims = msg.claims, rams = msg.rams }
end

local function check_versions(state, msg, nowSeconds)
  if not combat.valid_versions(msg) or msg.entryId ~= state.activeEntryId or not state.currentSnapshot
    or msg.connectionEpoch < state.currentSnapshot.connectionEpoch then
    return { action = "ignored_invalid" }
  end
  if msg.connectionEpoch > state.currentSnapshot.connectionEpoch and state.awaitingSnapshot then
    return { action = "noop" }
  end
  if msg.snapshotVersion > state.lastSnapshotVersion and not state.awaitingSnapshot then
    return begin_new_request(state, nowSeconds)
  end
  if state.hasAuthorizedShip and state.currentSnapshot.voyageId == msg.voyageId
    and (not state.area.subscribed or msg.areaVersion > state.area.version) then
    state.area.requiredVersion = math.max(state.area.requiredVersion or 0, state.area.version, msg.areaVersion)
    if state.area.pending then return { action = "awaiting_area" } end
    return sync_client.request_area(state, nowSeconds)
  end
  return { action = "noop" }
end

function sync_client.handle_server_message(state, payload, nowSeconds, options)
  if type(payload) ~= "table" then
    return { action = "ignored_invalid" }
  end

  if payload.type == constants.MESSAGE_TYPES.SYNC_VERSIONS then
    return check_versions(state, payload, nowSeconds)
  end
  if payload.type == constants.MESSAGE_TYPES.AREA_SNAPSHOT or payload.type == constants.MESSAGE_TYPES.AREA_DELTA then
    return handle_area(state, payload, nowSeconds)
  end
  if payload.type == constants.MESSAGE_TYPES.WEAPON_RECEIPT
    or payload.type == constants.MESSAGE_TYPES.SHIP_ACTION_RECEIPT then
    return handle_receipt(state, payload, nowSeconds)
  end
  if payload.type == constants.MESSAGE_TYPES.SYNC_REJECTED then
    local ok = protocol.validate_sync_rejected(payload)
    if not ok then
      return { action = "ignored_invalid" }
    end
    if not state.awaitingSnapshot or payload.requestId ~= state.pendingRequestId then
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

  if payload.type ~= constants.MESSAGE_TYPES.SYNC_SNAPSHOT then return { action = "unhandled" } end
  if type(payload.requestId) ~= "string" or #payload.requestId == 0
    or type(payload.entryId) ~= "string" or #payload.entryId == 0
    or type(payload.connectionEpoch) ~= "number"
    or type(payload.snapshotVersion) ~= "number" then
    return { action = "ignored_invalid" }
  end

  -- 先按协议筛掉过期请求、旧入场与旧连接代次/版本，再触发验版拒绝，避免迟到快照误停当前连接。
  local matchesPending = state.awaitingSnapshot and payload.requestId == state.pendingRequestId
  if state.awaitingSnapshot and not matchesPending then
    return { action = "ignored_request" }
  end
  if state.closedEntryIds[payload.entryId] then
    return { action = "ignored_entry" }
  end
  if state.activeEntryId ~= nil and payload.entryId ~= state.activeEntryId and not matchesPending then
    return { action = "ignored_entry" }
  end
  local sameEntry = state.activeEntryId == payload.entryId
  if sameEntry then
    if state.currentSnapshot and payload.connectionEpoch < state.currentSnapshot.connectionEpoch then
      return { action = "ignored_stale_version" }
    end
    if payload.snapshotVersion < state.lastSnapshotVersion
      or (payload.snapshotVersion == state.lastSnapshotVersion and not matchesPending) then
      return { action = "ignored_stale_version" }
    end
  end

  if type(options) == "table" and type(options.verify_snapshot) == "function" then
    local verdict = options.verify_snapshot(payload)
    if type(verdict) ~= "table" or verdict.ok ~= true then
      return { action = "release_rejected", verdict = verdict }
    end
  end
  local ok = protocol.validate_sync_snapshot(payload)
  if not ok then
    return { action = "ignored_invalid" }
  end

  if state.activeEntryId ~= nil and payload.entryId ~= state.activeEntryId then
    state.closedEntryIds[state.activeEntryId] = true
    state.lastSnapshotVersion = 0
  end

  if sameEntry and not matchesPending and state.lastSnapshotVersion > 0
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

  local newVoyage = not sameEntry or not state.currentSnapshot or payload.voyageId ~= state.currentSnapshot.voyageId
  local newConnection = newVoyage or payload.connectionEpoch ~= state.currentSnapshot.connectionEpoch
  if newConnection then
    state.area = { version = 0, objects = {} }
    state.pendingWeapons = {}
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
    shouldRequestArea = state.hasAuthorizedShip and not state.area.pending
      and (newConnection or (matchesPending and not state.area.subscribed)),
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
