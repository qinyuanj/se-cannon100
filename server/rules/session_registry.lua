-- 服务端唯一入场、出船、身份去重与泊位分配规则（纯 Lua，零引擎依赖）。
-- 同一 accountKey 始终最多拥有一个有效入场与一艘船。多港的玩法席位与海面泊位分别分配。
local constants = require("common.core.constants")
local protocol = require("common.protocol.protocol")
local combat = require("common.protocol.combat_protocol")
local ship_stats = require("common.domain.ship_stats")
local revival = require("server.rules.revival")
local berth_allocator = require("server.rules.berth_allocator")
local geometry = require("server.rules.combat_geometry")
local harbor_router = require("server.rules.harbor_router")
local kill_settlement = require("server.rules.kill_settlement")

local session_registry = {}
local MULTI_PORT_CAPACITY = constants.ROOM_CAPACITY
-- 四港的 1 号门均在西北，选泊位和建船使用同一航向。
local MULTI_PORT_HEADING_DEG = 315

local function copy_position(pos)
  if type(pos) ~= "table" then
    return nil
  end
  return { x = pos.x, y = pos.y, z = pos.z }
end

local function copy_entitlements(entitlements)
  local src = type(entitlements) == "table" and entitlements or {}
  return {
    autoAimOwned = src.autoAimOwned == true,
    autoAimEnabled = src.autoAimEnabled == true,
    diamondBalance = src.diamondBalance or 0,
  }
end

local function clone_session_view(session)
  if not session then
    return nil
  end
  return {
    accountKey = session.accountKey,
    playerId = session.playerId,
    displayName = session.displayName,
    actorKind = session.actorKind,
    connectionId = session.connectionId,
    connectionEpoch = session.connectionEpoch,
    entryId = session.entryId,
    entrySeq = session.entrySeq,
    voyageId = session.voyageId,
    state = session.state,
    recoveryStatus = session.recoveryStatus,
    snapshotVersion = session.snapshotVersion,
    combat = combat.copy(session.combat),
    spawnPointId = session.spawnPointId,
    slotIndex = session.slotIndex,
    shipPosition = copy_position(session.shipPosition),
    shipHeadingDeg = session.shipHeadingDeg,
    characterId = session.characterId,
    confirmedProgress = session.confirmedProgress,
    entitlements = copy_entitlements(session.entitlements),
    lastRequestId = session.lastRequestId,
    runId = session.runId,
  }
end

local function allocate_berth(state, session, voyageId)
  for _, spawn in ipairs(state.spawnPoints) do
    local extra = session.actorKind == constants.ACTOR_KINDS.LOCAL_BOT and spawn.botSlots or 0
    for slotIndex = 1, spawn.capacity + extra do
      if not spawn.occupants[slotIndex] then
        if state.router then
          return spawn, slotIndex, berth_allocator.choose_port(state.router, session, voyageId,
            spawn.headingDeg, state.sessionsByAccount)
        end
        local position = berth_allocator.choose(state.harbor, spawn.position, state.sessionsByAccount)
        if position then return spawn, slotIndex, position end
        break
      end
    end
  end
end

local function release_berth(state, session)
  if not session.slotIndex then return end
  for _, spawn in ipairs(state.spawnPoints) do
    if spawn.id == session.spawnPointId and spawn.occupants[session.slotIndex] == session.accountKey then
      spawn.occupants[session.slotIndex] = nil
      state.occupiedCapacity = state.occupiedCapacity - 1
      return
    end
  end
end

local function next_entry_id(state)
  state.entrySeq = state.entrySeq + 1
  return string.format("%s:entry:%d", state.runId, state.entrySeq), state.entrySeq
end

function session_registry.next_voyage_id(state)
  state.voyageSeq = state.voyageSeq + 1
  return string.format("%s:voyage:%d", state.runId, state.voyageSeq)
end

local function build_snapshot_message(session, requestId)
  local effectiveRequestId = (type(requestId) == "string" and #requestId > 0)
    and requestId
    or (session.lastRequestId or "server-push")
  return protocol.build_sync_snapshot({
    requestId = effectiveRequestId,
    connectionEpoch = session.connectionEpoch,
    combat = session.combat,
    recoveryStatus = session.recoveryStatus,
    entryId = session.entryId,
    voyageId = session.voyageId,
    snapshotVersion = session.snapshotVersion,
    shipPosition = session.shipPosition,
    shipHeadingDeg = session.shipHeadingDeg,
    confirmedProgress = session.confirmedProgress,
    entitlements = session.entitlements,
    controllable = session.state == constants.SESSION_STATE.ACTIVE
      and session.recoveryStatus == constants.RECOVERY_STATUS.READY
      and session.voyageId ~= nil and not combat.is_sunk(session.combat)
      and not combat.needs_first_choice(session.combat),
  })
end

local function restore_combat(profile, nowSeconds)
  local result = revival.build_combat_state(profile)
  if result.growth then
    result.bounty = kill_settlement.current_bounty(result.growth.level, 0)
  end
  result.bountyEarned = 0
  local death, spawn = profile.pendingDeath, profile.revivalSpawn
  if death then
    local counts = profile.reviveCounts
    result.hp = 0
    result.death = {
      id = death.deathId, reviveAt = death.reviveAtSeconds or nowSeconds,
      paused = (death.pauseReasons or death.pausedAtSeconds) and revival.is_paused(death),
      reviveNow = counts and counts.revive_now, reviveSafe = counts and counts.revive_safe,
    }
  elseif spawn and not spawn.spawnedConfirmed then
    result.hp = 0
    result.death = { id = spawn.deathId, reviveAt = nowSeconds, settling = true }
  elseif spawn and spawn.shieldUntilSeconds and spawn.shieldUntilSeconds > nowSeconds then
    result.shieldUntil = spawn.shieldUntilSeconds
  end
  return result
end

function session_registry.apply_profile(state, accountKey, entryId, profile)
  local session = state.sessionsByAccount[accountKey]
  if not session or session.entryId ~= entryId or not session.combat then return nil end
  local current = session.combat
  local restored = restore_combat(profile, session.updatedAtSeconds)
  local before, after = ship_stats.resolve(current), ship_stats.resolve(restored)
  if not combat.is_sunk(current) then
    current.hp = ship_stats.adjust_hp(current.hp, before, after)
  end
  if current.death and restored.death and current.death.id == restored.death.id then
    current.death = restored.death
  end
  current.maxHp, current.hullTier = after.maxHp, after.hullTier
  current.growth, current.equipment, current.skin = restored.growth, restored.equipment, restored.skin
  current.ownedAmmo, current.ammoId = restored.ownedAmmo, restored.ammoId
  local beforeDiamonds = session.entitlements.diamondBalance
  if profile.wallet and profile.wallet.diamondBalance ~= nil then
    session.entitlements.diamondBalance = profile.wallet.diamondBalance
  elseif profile.entitlements and profile.entitlements.diamondBalance ~= nil then
    session.entitlements.diamondBalance = profile.entitlements.diamondBalance
  end
  local changed = session.entitlements.diamondBalance ~= beforeDiamonds
  if current.growth then
    current.bounty = kill_settlement.current_bounty(current.growth.level, current.streak or 0)
  end
  current.bountyEarned = current.bountyEarned or 0
  session.snapshotVersion = session.snapshotVersion + 1
  return build_snapshot_message(session), changed, before.speed ~= after.speed and after.speed or nil
end

-- #36 服务端权威连杀、赏格、累计赏金与击沉回执投影，避免被战斗帧克隆状态覆盖。
function session_registry.update_kill_state(state, accountKey, entryId, fields, nowSeconds)
  local session = state.sessionsByAccount[accountKey]
  if not session or session.entryId ~= entryId or not session.combat then return nil end
  if fields.streak ~= nil then session.combat.streak = fields.streak end
  if fields.bountyEarned ~= nil then session.combat.bountyEarned = fields.bountyEarned end
  if fields.clearReward then session.combat.killReward = nil end
  if fields.killReward ~= nil then session.combat.killReward = combat.copy(fields.killReward) end
  if session.combat.growth then
    session.combat.bounty = kill_settlement.current_bounty(session.combat.growth.level, session.combat.streak or 0)
  end
  session.snapshotVersion = session.snapshotVersion + 1
  if nowSeconds ~= nil then session.updatedAtSeconds = nowSeconds end
  return build_snapshot_message(session, session.lastRequestId)
end

local function spawn_ship_for_session(state, session, nowSeconds, voyageId)
  if state.router then
    voyageId = voyageId or session.waitingVoyageId or session_registry.next_voyage_id(state)
  end
  local spawn, slotIndex, position = allocate_berth(state, session, voyageId)
  if not spawn then
    return false, constants.REJECT_REASON.SPAWN_CAPACITY_FULL
  end
  if not position then
    session.waitingVoyageId = voyageId
    return false, "waiting_berth"
  end
  session.waitingVoyageId = nil
  spawn.occupants[slotIndex] = session.accountKey
  state.occupiedCapacity = state.occupiedCapacity + 1

  session.voyageId = voyageId or session_registry.next_voyage_id(state)
  session.weaponReceipts = {}
  session.combat = session.combat or restore_combat({}, nowSeconds)
  session.spawnPointId = spawn.id
  session.slotIndex = slotIndex
  session.berthPosition = copy_position(position)
  session.shipPosition = session.berthPosition
  session.shipHeadingDeg = spawn.headingDeg
  session.state = constants.SESSION_STATE.ACTIVE
  session.recoveryStatus = constants.RECOVERY_STATUS.READY
  session.snapshotVersion = session.snapshotVersion + 1
  session.updatedAtSeconds = nowSeconds
  return true, nil
end

function session_registry.respawn(state, accountKey, entryId, spawn, nowSeconds, createShip)
  local previous = state.sessionsByAccount[accountKey]
  if not previous or previous.entryId ~= entryId or previous.state ~= constants.SESSION_STATE.ACTIVE then
    return { action = "ignored", reason = "inactive_entry" }
  end
  local death = previous.combat.death
  if not death or death.id ~= spawn.deathId or previous.voyageId == spawn.voyageId then
    return { action = "ignored", reason = "stale_death" }
  end
  release_berth(state, previous)
  previous.slotIndex, previous.spawnPointId, previous.berthPosition = nil, nil, nil
  local nextSession = clone_session_view(previous)
  nextSession.combat = restore_combat(spawn.profile, nowSeconds)
  nextSession.combat.death = nil
  nextSession.combat.hp = nextSession.combat.maxHp
  nextSession.combat.streak = 0
  nextSession.combat.shieldUntil = nowSeconds + spawn.shieldDurationSeconds
  nextSession.combat.bountyEarned = spawn.profile.statistics.entry.bountyEarned
  if nextSession.combat.growth then
    nextSession.combat.bounty = kill_settlement.current_bounty(nextSession.combat.growth.level, 0)
  end
  local ok, reason = spawn_ship_for_session(state, nextSession, nowSeconds, spawn.voyageId)
  if not ok then return { action = "waiting_berth", reason = reason } end
  if createShip(nextSession) == false then
    release_berth(state, nextSession)
    return { action = "spawn_failed" }
  end
  state.sessionsByAccount[accountKey] = nextSession
  return {
    action = "spawned", previousVoyageId = previous.voyageId, session = clone_session_view(nextSession),
    message = build_snapshot_message(nextSession),
  }
end

function session_registry.new(config)
  assert(type(config) == "table", "config must be a table")
  assert(type(config.runId) == "string" and #config.runId > 0, "runId must be a non-empty string")

  local router = config.scene and config.scene.harbors and #config.scene.harbors > 1
    and harbor_router.new(config.scene) or nil
  local spawns = {}
  local totalCapacity = 0
  for index, item in ipairs(config.spawnPoints or {}) do
    local cap = math.max(0, math.floor(tonumber(item.capacity) or 0))
    if router then
      cap = MULTI_PORT_CAPACITY // #config.spawnPoints
      if index <= MULTI_PORT_CAPACITY % #config.spawnPoints then cap = cap + 1 end
    end
    local pos = item.position or { x = 0, y = 0, z = 0 }
    spawns[index] = {
      id = tostring(item.id or ("spawn_" .. tostring(index))),
      position = { x = pos.x or 0, y = pos.y or 0, z = pos.z or 0 },
      headingDeg = router and MULTI_PORT_HEADING_DEG or tonumber(item.headingDeg) or 0,
      capacity = cap,
      occupants = {},
    }
    totalCapacity = totalCapacity + cap
  end

  return {
    runId = config.runId,
    spawnPoints = spawns,
    totalCapacity = totalCapacity,
    occupiedCapacity = 0,
    harbor = config.harbor,
    scene = config.scene,
    router = router,
    entrySeq = 0,
    voyageSeq = 0,
    sessionsByAccount = {},
    closedEntryIds = {},
  }
end

-- 仅给 Studio 机器人扩展逻辑席位，实际建船仍须在本图出生点周围找到空泊位。
function session_registry.open_bot_slots(state, total)
  local spawn = state.spawnPoints[#state.spawnPoints]
  if not spawn or spawn.botSlots then return nil end
  if state.router then
    if total > state.totalCapacity then return nil end
    spawn.botSlots = 0
  else
    if total < state.totalCapacity then return nil end
    spawn.botSlots = total - state.totalCapacity
  end
  return function() spawn.botSlots = nil end
end

function session_registry.get_total_capacity(state)
  local last = state.spawnPoints[#state.spawnPoints]
  return state.totalCapacity + (last and last.botSlots or 0)
end

function session_registry.get_occupied_capacity(state)
  return state.occupiedCapacity
end

function session_registry.get_session(state, accountKey)
  return clone_session_view(state.sessionsByAccount[accountKey])
end

function session_registry.list_active_sessions(state)
  local list = {}
  for _, session in pairs(state.sessionsByAccount) do
    list[#list + 1] = clone_session_view(session)
  end
  table.sort(list, function(a, b)
    return a.entrySeq < b.entrySeq
  end)
  return list
end

local function replace_connection(session, connectionId)
  session.connectionId = connectionId or session.connectionId
  session.connectionEpoch = session.connectionEpoch + 1
  -- 已裁定的操作归本次出船。旧连接尚未提交的裁定在返回时按代次作废。
  for id, receipt in pairs(session.weaponReceipts or {}) do
    if receipt == false then session.weaponReceipts[id] = nil end
  end
end

function session_registry.register_player(state, params, nowSeconds)
  assert(type(params) == "table", "params must be a table")
  assert(type(params.accountKey) == "string" and #params.accountKey > 0, "accountKey required")

  local accountKey = params.accountKey
  local existing = state.sessionsByAccount[accountKey]
  if existing then
    if existing.state == constants.SESSION_STATE.DISCONNECTED then
      replace_connection(existing, params.connectionId)
      existing.state = existing.recoveryStatus == constants.RECOVERY_STATUS.READY
        and constants.SESSION_STATE.ACTIVE
        or constants.SESSION_STATE.RECOVERING
      existing.snapshotVersion = existing.snapshotVersion + 1
      existing.updatedAtSeconds = nowSeconds
      return {
        action = "reconnected",
        session = clone_session_view(existing),
        message = build_snapshot_message(existing, existing.lastRequestId),
      }
    end
    if params.connectionId and existing.connectionId ~= params.connectionId then
      replace_connection(existing, params.connectionId)
      existing.snapshotVersion = existing.snapshotVersion + 1
      existing.updatedAtSeconds = nowSeconds
      return {
        action = "rebound",
        session = clone_session_view(existing),
        message = build_snapshot_message(existing, existing.lastRequestId),
      }
    end
    return {
      action = "deduplicated",
      session = clone_session_view(existing),
    }
  end

  local entryId, entrySeq = next_entry_id(state)
  local session = {
    accountKey = accountKey,
    playerId = params.playerId,
    displayName = params.displayName or params.playerId or accountKey,
    actorKind = params.actorKind or constants.ACTOR_KINDS.PLAYER,
    connectionId = params.connectionId,
    connectionEpoch = 1,
    entryId = entryId,
    entrySeq = entrySeq,
    voyageId = nil,
    state = constants.SESSION_STATE.RECOVERING,
    recoveryStatus = constants.RECOVERY_STATUS.RECOVERING,
    requiresRecovery = params.requiresRecovery == true,
    snapshotVersion = 1,
    spawnPointId = nil,
    slotIndex = nil,
    shipPosition = nil,
    shipHeadingDeg = nil,
    characterId = nil,
    confirmedProgress = 0,
    entitlements = copy_entitlements(params.entitlements),
    entitlementSeq = 0,
    lastRequestId = nil,
    weaponReceipts = {},
    runId = state.runId,
    updatedAtSeconds = nowSeconds,
  }

  if params.requiresRecovery == true then
    state.sessionsByAccount[accountKey] = session
    return {
      action = "recovering",
      session = clone_session_view(session),
    }
  end

  local spawned, reason = spawn_ship_for_session(state, session, nowSeconds)
  if not spawned then
    if session.waitingVoyageId then harbor_router.release(state.router, accountKey) end
    return {
      action = "capacity_full",
      reason = reason,
    }
  end

  state.sessionsByAccount[accountKey] = session
  return {
    action = "spawned",
    session = clone_session_view(session),
    message = build_snapshot_message(session, session.lastRequestId),
  }
end

function session_registry.complete_recovery(state, accountKey, profileData, nowSeconds)
  local session = state.sessionsByAccount[accountKey]
  if not session then
    return { action = "missing_session", reason = constants.REJECT_REASON.STALE_ENTRY }
  end
  if session.state == constants.SESSION_STATE.DISCONNECTED then
    return {
      action = "ignored",
      reason = constants.REJECT_REASON.SESSION_NOT_ACTIVE,
      session = clone_session_view(session),
    }
  end

  if type(profileData) == "table" then
    if profileData.confirmedProgress ~= nil then
      session.confirmedProgress = profileData.confirmedProgress
    end
    if profileData.entitlements ~= nil and (session.entitlementSeq or 0) == 0 then
      session.entitlements = copy_entitlements(profileData.entitlements)
    end
  end

  if not session.voyageId and not session.waitingVoyageId then
    session.combat = restore_combat(profileData or {}, nowSeconds)
  end
  if session.voyageId or session.combat.death then
    session.recoveryStatus = constants.RECOVERY_STATUS.READY
    session.state = constants.SESSION_STATE.ACTIVE
    session.snapshotVersion = session.snapshotVersion + 1
    session.updatedAtSeconds = nowSeconds
    return {
      action = session.voyageId and "updated" or "pending_death",
      session = clone_session_view(session),
      message = build_snapshot_message(session, session.lastRequestId),
    }
  end

  local spawn = profileData and profileData.revivalSpawn
  local restoredVoyage = spawn and session.combat.shieldUntil and not spawn.voyageEnded and spawn.voyageId or nil
  local spawned, reason = spawn_ship_for_session(state, session, nowSeconds, restoredVoyage)
  if reason == "waiting_berth" then return { action = reason } end
  if not spawned then
    session.recoveryStatus = constants.RECOVERY_STATUS.FAILED
    return { action = "capacity_full", reason = reason }
  end

  return {
    action = "spawned",
    session = clone_session_view(session),
    message = build_snapshot_message(session, session.lastRequestId),
  }
end

function session_registry.waiting_recovery(state)
  local head = state.router and state.router.waitQueue[1]
  local session = head and state.sessionsByAccount[head.accountKey]
  if session and session.waitingVoyageId == head.voyageId then return head.accountKey end
end

function session_registry.fail_recovery(state, accountKey, nowSeconds)
  local session = state.sessionsByAccount[accountKey]
  if not session then
    return { action = "missing_session", reason = constants.REJECT_REASON.STALE_ENTRY }
  end
  session.recoveryStatus = constants.RECOVERY_STATUS.FAILED
  session.state = constants.SESSION_STATE.RECOVERING
  session.snapshotVersion = session.snapshotVersion + 1
  session.updatedAtSeconds = nowSeconds
  return {
    action = "recovery_failed",
    session = clone_session_view(session),
    message = build_snapshot_message(session, session.lastRequestId),
  }
end

function session_registry.fail_spawn(state, accountKey, voyageId, nowSeconds)
  local session = state.sessionsByAccount[accountKey]
  if not session then
    return { action = "missing_session", reason = constants.REJECT_REASON.STALE_ENTRY }
  end
  if type(voyageId) ~= "string" or #voyageId == 0 or session.voyageId ~= voyageId then
    return { action = "ignored", reason = constants.REJECT_REASON.STALE_VOYAGE }
  end
  if session.state ~= constants.SESSION_STATE.ACTIVE then
    return { action = "ignored", reason = constants.REJECT_REASON.SESSION_NOT_ACTIVE }
  end

  local entryId = session.entryId
  local spawnPointId = session.spawnPointId
  local slotIndex = session.slotIndex
  release_berth(state, session)
  session.berthPosition = nil
  session.voyageId = nil
  session.weaponReceipts = {}
  session.combat = { cooldowns = {} }
  session.spawnPointId = nil
  session.slotIndex = nil
  session.shipPosition = nil
  session.shipHeadingDeg = nil
  session.state = constants.SESSION_STATE.RECOVERING
  session.recoveryStatus = constants.RECOVERY_STATUS.FAILED
  session.snapshotVersion = session.snapshotVersion + 1
  session.updatedAtSeconds = nowSeconds

  return {
    action = "spawn_failed",
    accountKey = accountKey,
    entryId = entryId,
    voyageId = voyageId,
    spawnPointId = spawnPointId,
    slotIndex = slotIndex,
    session = clone_session_view(session),
    message = build_snapshot_message(session, session.lastRequestId),
  }
end

function session_registry.handle_sync_request(state, sender, payload, nowSeconds)
  local accountKey = type(sender) == "table" and sender.accountKey or nil
  local actorKind = type(sender) == "table" and sender.actorKind or constants.ACTOR_KINDS.PLAYER
  local ok, reason = protocol.validate_sync_request(payload, accountKey, actorKind)
  if not ok then
    local reqId = type(payload) == "table" and payload.requestId or ""
    return {
      action = "reject",
      reason = reason,
      message = protocol.build_sync_rejected(reqId, reason),
    }
  end

  local retryRecovery = false
  local session = state.sessionsByAccount[accountKey]
  if not session then
    local joined = session_registry.register_player(state, {
      accountKey = accountKey,
      playerId = sender.playerId,
      displayName = sender.displayName or accountKey,
      actorKind = actorKind,
      connectionId = sender.connectionId,
      requiresRecovery = sender.requiresRecovery == true,
    }, nowSeconds)
    if joined.action == "capacity_full" then
      return {
        action = "reject",
        reason = joined.reason,
        message = protocol.build_sync_rejected(payload.requestId, joined.reason),
      }
    end
    session = state.sessionsByAccount[accountKey]
  elseif session.recoveryStatus == constants.RECOVERY_STATUS.FAILED and session.voyageId == nil then
    session.connectionId = sender.connectionId or session.connectionId
    session.recoveryStatus = constants.RECOVERY_STATUS.RECOVERING
    session.state = constants.SESSION_STATE.RECOVERING
    session.snapshotVersion = session.snapshotVersion + 1
    session.updatedAtSeconds = nowSeconds
    retryRecovery = true
  elseif session.state == constants.SESSION_STATE.DISCONNECTED then
    local resumeRecovery = session.recoveryStatus == constants.RECOVERY_STATUS.RECOVERING
      and session.voyageId == nil
    replace_connection(session, sender.connectionId)
    session.state = session.recoveryStatus == constants.RECOVERY_STATUS.READY
      and constants.SESSION_STATE.ACTIVE
      or constants.SESSION_STATE.RECOVERING
    session.snapshotVersion = session.snapshotVersion + 1
    session.updatedAtSeconds = nowSeconds
    retryRecovery = resumeRecovery
  end

  session.lastRequestId = payload.requestId
  return {
    action = "snapshot",
    retryRecovery = retryRecovery,
    session = clone_session_view(session),
    message = build_snapshot_message(session, payload.requestId),
  }
end

function session_registry.handle_character_rebind(state, accountKey, characterId)
  local session = state.sessionsByAccount[accountKey]
  if not session then
    return { action = "ignored", reason = constants.REJECT_REASON.STALE_ENTRY }
  end
  session.characterId = characterId
  return {
    action = "rebind_visual",
    accountKey = accountKey,
    entryId = session.entryId,
    voyageId = session.voyageId,
    characterId = characterId,
    shipPosition = copy_position(session.shipPosition),
    shipHeadingDeg = session.shipHeadingDeg,
  }
end

function session_registry.mark_disconnected(state, accountKey, nowSeconds)
  local session = state.sessionsByAccount[accountKey]
  if not session then
    return { action = "ignored", reason = constants.REJECT_REASON.STALE_ENTRY }
  end
  if session.state == constants.SESSION_STATE.DISCONNECTED then
    return { action = "ignored", reason = constants.REJECT_REASON.SESSION_NOT_ACTIVE }
  end
  if state.router then harbor_router.release(state.router, accountKey) end
  session.state = constants.SESSION_STATE.DISCONNECTED
  session.snapshotVersion = session.snapshotVersion + 1
  session.updatedAtSeconds = nowSeconds
  return {
    action = "disconnected",
    accountKey = accountKey,
    entryId = session.entryId,
    voyageId = session.voyageId,
    stopShip = true,
    pauseAutoAim = true,
    session = clone_session_view(session),
  }
end

function session_registry.leave_session(state, accountKey, nowSeconds)
  local session = state.sessionsByAccount[accountKey]
  if not session then
    return { action = "ignored" }
  end
  local entryId = session.entryId
  local voyageId = session.voyageId
  local spawnPointId = session.spawnPointId
  local slotIndex = session.slotIndex

  release_berth(state, session)
  if state.router then harbor_router.release(state.router, accountKey) end
  if session.actorKind ~= constants.ACTOR_KINDS.PRODUCTION_AI then
    state.closedEntryIds[entryId] = true
  end
  state.sessionsByAccount[accountKey] = nil
  session.state = constants.SESSION_STATE.LEFT
  session.updatedAtSeconds = nowSeconds

  return {
    action = "cleanup_ship",
    accountKey = accountKey,
    actorKind = session.actorKind,
    entryId = entryId,
    voyageId = voyageId,
    spawnPointId = spawnPointId,
    slotIndex = slotIndex,
  }
end

function session_registry.validate_action_authority(state, sender, entryId, voyageId, connectionEpoch)
  local accountKey = type(sender) == "table" and sender.accountKey or nil
  if type(accountKey) ~= "string" or #accountKey == 0 then
    return false, constants.REJECT_REASON.IDENTITY_MISMATCH
  end
  if state.closedEntryIds[entryId] then
    return false, constants.REJECT_REASON.STALE_ENTRY
  end
  local session = state.sessionsByAccount[accountKey]
  if not session then
    return false, constants.REJECT_REASON.STALE_ENTRY
  end
  if session.entryId ~= entryId then
    return false, constants.REJECT_REASON.STALE_ENTRY
  end
  if session.voyageId == nil or session.voyageId ~= voyageId then
    return false, constants.REJECT_REASON.STALE_VOYAGE
  end
  if session.state ~= constants.SESSION_STATE.ACTIVE then
    return false, constants.REJECT_REASON.SESSION_NOT_ACTIVE
  end
  if connectionEpoch ~= nil and session.connectionEpoch ~= connectionEpoch then
    return false, constants.REJECT_REASON.STALE_CONNECTION
  end
  return true, nil
end

function session_registry.update_combat_state(state, sender, entryId, voyageId, value)
  local session = state.sessionsByAccount[sender.accountKey]
  if not session or session.entryId ~= entryId or not voyageId or session.voyageId ~= voyageId
    or not combat.valid_state(value) then return nil end
  local nextState = combat.copy(value)
  nextState.hp = nextState.hp or session.combat.hp
  nextState.maxHp = nextState.maxHp or session.combat.maxHp
  nextState.hullTier = nextState.hullTier or session.combat.hullTier
  nextState.ammoId = nextState.ammoId or session.combat.ammoId
  nextState.ownedAmmo = nextState.ownedAmmo or session.combat.ownedAmmo
  nextState.equipment = nextState.equipment or session.combat.equipment
  nextState.growth = nextState.growth or session.combat.growth
  nextState.skin = nextState.skin or session.combat.skin
  nextState.streak = session.combat.streak or nextState.streak
  nextState.bounty = session.combat.bounty or nextState.bounty
  nextState.bountyEarned = session.combat.bountyEarned or nextState.bountyEarned
  if session.combat.killReward ~= nil then
    nextState.killReward = combat.copy(session.combat.killReward)
  end
  session.combat = nextState
  session.snapshotVersion = session.snapshotVersion + 1
  return build_snapshot_message(session, session.lastRequestId)
end

function session_registry.set_pickup_receipt(state, accountKey, entryId, voyageId, receipt)
  local session = state.sessionsByAccount[accountKey]
  if not session or session.entryId ~= entryId or session.voyageId ~= voyageId
    or not session.combat then return nil end
  session.combat.pickup = receipt
  session.snapshotVersion = session.snapshotVersion + 1
  return build_snapshot_message(session, session.lastRequestId)
end

function session_registry.bot_first_choice_id(session)
  return session.voyageId .. ":first"
end

function session_registry.build_bot_first_choice(session)
  return combat.build_ship_action(session.entryId, session.voyageId, session_registry.bot_first_choice_id(session),
    { action = "choose_skill", choiceNumber = 1, skillId = 10 }, session.connectionEpoch)
end

-- 入队和物理步受理时都核对权限。同号已裁定、正在裁定或被拒绝时直接返回结果。
function session_registry.check_weapon_intent(state, sender, payload)
  local valid, reason = combat.validate_intent(payload)
  if not valid then return { action = "reject", reason = reason } end
  local session = type(sender) == "table" and state.sessionsByAccount[sender.accountKey]
  local authorized, denied = session_registry.validate_action_authority(state, sender, payload.entryId, payload.voyageId)
  if payload.deathId then
    local death = session and session.combat and session.combat.death
    authorized = death and death.id == payload.deathId and session.entryId == payload.entryId
      and session.voyageId == payload.voyageId and session.state == constants.SESSION_STATE.ACTIVE
    denied = "stale_death"
  end
  if not authorized then
    return {
      action = "reject", reason = denied,
      message = combat.build_receipt(payload, nil, { accepted = false, reason = denied }),
    }
  end
  if session.connectionEpoch ~= payload.connectionEpoch then return { action = "reject", reason = "stale_connection" } end
  local receipts = session.weaponReceipts
  local id = payload.operationId
  if receipts[id] then
    local replay = combat.copy(receipts[id])
    local retryAt = replay.retryAtSeconds
    replay.retryAtSeconds = nil
    replay.connectionEpoch = session.connectionEpoch
    return { action = "replay", message = replay, retryAtSeconds = retryAt }
  end
  if receipts[id] == false then return { action = "pending" } end
  return nil
end

function session_registry.begin_intent(state, sender, payload, nowSeconds)
  local known = session_registry.check_weapon_intent(state, sender, payload)
  if known and not (nowSeconds and known.retryAtSeconds and nowSeconds >= known.retryAtSeconds) then return known end
  local session = state.sessionsByAccount[sender.accountKey]
  session.weaponReceipts[payload.operationId] = false
  return nil, clone_session_view(session)
end

function session_registry.finish_intent(state, sender, payload, result, options)
  local session = state.sessionsByAccount[sender.accountKey]
  if not session or session.entryId ~= payload.entryId or session.voyageId ~= payload.voyageId then
    return { action = "reject", reason = constants.REJECT_REASON.STALE_VOYAGE }
  end
  if session.connectionEpoch ~= payload.connectionEpoch or session.state ~= constants.SESSION_STATE.ACTIVE
    or session.weaponReceipts[payload.operationId] ~= false then
    return { action = "reject", reason = "stale_connection" }
  end
  local receipt
  if options and options.deferSnapshot == true then
    receipt = combat.build_receipt(payload, session.snapshotVersion, result)
    session.weaponReceipts[payload.operationId] = nil
  else
    session.snapshotVersion = session.snapshotVersion + 1
    receipt = combat.build_receipt(payload, session.snapshotVersion, result)
    session.weaponReceipts[payload.operationId] = combat.copy(receipt)
    session.weaponReceipts[payload.operationId].retryAtSeconds = options and options.retryAtSeconds
  end
  combat.apply_receipt(session.combat, receipt)
  return { action = "receipt", message = receipt, shot = receipt.accepted and result.shot or nil,
    retryAtSeconds = options and options.retryAtSeconds }
end

function session_registry.handle_weapon_intent(state, sender, payload, nowSeconds, rule, options)
  local known, session = session_registry.begin_intent(state, sender, payload)
  if known then return known end
  local result
  if combat.needs_first_choice(session.combat) and not session.combat.death then
    result = { accepted = false, reason = "first_choice_required" }
  elseif rule then
    local ok, decision = pcall(rule, session, combat.copy(payload), nowSeconds)
    result = ok and decision or { accepted = false, reason = "weapon_rule_failed" }
  else
    result = { accepted = false, reason = "weapon_unhandled" }
  end
  return session_registry.finish_intent(state, sender, payload, result, options)
end

function session_registry.bump_snapshot(state, accountKey, entryId, voyageId)
  local session = state.sessionsByAccount[accountKey]
  if not session or session.entryId ~= entryId or session.voyageId ~= voyageId then return nil end
  session.snapshotVersion = session.snapshotVersion + 1
  return build_snapshot_message(session, session.lastRequestId)
end

function session_registry.update_ship_pose(state, accountKey, position, headingDeg)
  local session = state.sessionsByAccount[accountKey]
  if not session or session.voyageId == nil then
    return nil
  end
  session.shipPosition = copy_position(position)
  if session.berthPosition and state.harbor and state.harbor.boundary
    and not geometry.in_harbor(state.scene or state.harbor, position) then
    session.berthPosition = nil
  end
  session.shipHeadingDeg = headingDeg
  -- 位姿由引擎复制，只刷新下次补发的基准，不消耗本人消息版本。
  return build_snapshot_message(session, session.lastRequestId)
end

function session_registry.update_progress_and_entitlements(state, accountKey, confirmedProgress, entitlements)
  local session = state.sessionsByAccount[accountKey]
  if not session then
    return nil
  end
  if confirmedProgress ~= nil then
    session.confirmedProgress = confirmedProgress
  end
  if entitlements ~= nil then
    session.entitlements = copy_entitlements(entitlements)
    session.entitlementSeq = (session.entitlementSeq or 0) + 1
  end
  session.snapshotVersion = session.snapshotVersion + 1
  return build_snapshot_message(session, session.lastRequestId)
end

function session_registry.build_snapshot_for(state, accountKey, requestId)
  local session = state.sessionsByAccount[accountKey]
  if not session then
    return nil
  end
  return build_snapshot_message(session, requestId)
end

return session_registry
