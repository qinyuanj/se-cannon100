-- 服务端 Studio 本地机器人门控、独立身份隔离、全链路进出船演练与平台模拟边界规则（纯 Lua，零引擎依赖）。
-- 不变式：仅当 isStudio=true 且 testEnabled=true 时允许创建与接入机器人；
-- 全部入场/泊位/出船/主档/操控/碰撞/航线结算均经真实规则模块，绝不走旁路。
local constants = require("common.core.constants")
local protocol = require("common.protocol.protocol")
local island_route = require("server.rules.island_route")
local profile_schema = require("server.rules.profile_schema")
local session_registry = require("server.rules.session_registry")
local ship_control = require("server.rules.ship_control")

local local_bot = {
  GATE_REASONS = {
    NOT_STUDIO = "not_studio",
    TEST_DISABLED = "test_disabled",
  },
  PHASES = {
    IDLE = "idle",
    ENTERING = "entering",
    SAILING = "sailing",
    DESTROYING = "destroying",
    DESTROYED = "destroyed",
  },
  BOT_ACCOUNT_PREFIX = "bot_",
  DEFAULT_ALIAS_PREFIX = "local_bot_",
  PROVIDER_KIND = "local_bot_mock",
  DRILL_TIMING_SECONDS = {
    TURN_FIRST_END = 2.0,
    TURN_SECOND_END = 4.0,
    STOP_END = 6.0,
    REENTER_DELAY = 1.0,
  },
  DRILL_THROTTLE = 0.8,
}

local function is_non_empty_string(value)
  return type(value) == "string" and #value > 0
end

local function append_log(state, entry)
  state.logSeq = state.logSeq + 1
  local record = {
    seq = state.logSeq,
    timestampSeconds = entry.timestampSeconds or 0,
    event = entry.event,
    playSessionId = state.playSessionId,
    runId = state.runId,
    accountKey = entry.accountKey,
    storageKey = entry.storageKey,
    actorKind = entry.actorKind or constants.ACTOR_KINDS.LOCAL_BOT,
    entryId = entry.entryId,
    voyageId = entry.voyageId,
    spawnPointId = entry.spawnPointId,
    slotIndex = entry.slotIndex,
    cycleCount = entry.cycleCount,
    reason = entry.reason,
    detail = entry.detail,
  }
  state.logs[#state.logs + 1] = record
  return profile_schema.deep_copy(record)
end

function local_bot.is_enabled(config)
  if type(config) ~= "table" or config.isStudio ~= true then
    return false, local_bot.GATE_REASONS.NOT_STUDIO
  end
  if config.testEnabled ~= true then
    return false, local_bot.GATE_REASONS.TEST_DISABLED
  end
  return true, nil
end

function local_bot.build_bot_identity(params)
  assert(type(params) == "table", "params must be a table")
  local rawBotId = params.botId
  assert(is_non_empty_string(rawBotId), "botId must be a non-empty string")
  local accountPrefix = is_non_empty_string(params.botAccountPrefix)
    and params.botAccountPrefix
    or local_bot.BOT_ACCOUNT_PREFIX
  local aliasPrefix = is_non_empty_string(params.aliasPrefix)
    and params.aliasPrefix
    or local_bot.DEFAULT_ALIAS_PREFIX

  local accountKey
  if is_non_empty_string(params.accountKey) then
    accountKey = params.accountKey
  elseif rawBotId:sub(1, #accountPrefix) == accountPrefix then
    accountKey = rawBotId
  else
    accountKey = accountPrefix .. rawBotId
  end

  local storageKey = profile_schema.build_storage_key(accountKey, constants.ACTOR_KINDS.LOCAL_BOT)
  local displayName = is_non_empty_string(params.displayName)
    and params.displayName
    or ("LocalBot_" .. rawBotId)
  local testAccountAlias = is_non_empty_string(params.testAccountAlias)
    and params.testAccountAlias
    or (aliasPrefix .. rawBotId)

  return {
    botId = rawBotId,
    accountKey = accountKey,
    storageKey = storageKey,
    displayName = displayName,
    actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
    testAccountAlias = testAccountAlias,
    connectionId = "local_bot:" .. accountKey,
  }
end

function local_bot.new(config)
  local cfg = type(config) == "table" and config or {}
  local enabled, gateReason = local_bot.is_enabled(cfg)
  return {
    isStudio = cfg.isStudio == true,
    testEnabled = cfg.testEnabled == true,
    enabled = enabled,
    gateReason = gateReason,
    playSessionId = is_non_empty_string(cfg.playSessionId) and cfg.playSessionId or "unknown",
    runId = is_non_empty_string(cfg.runId) and cfg.runId or "unknown",
    botAccountPrefix = is_non_empty_string(cfg.botAccountPrefix)
      and cfg.botAccountPrefix
      or local_bot.BOT_ACCOUNT_PREFIX,
    aliasPrefix = is_non_empty_string(cfg.aliasPrefix)
      and cfg.aliasPrefix
      or local_bot.DEFAULT_ALIAS_PREFIX,
    botsByAccount = {},
    botOrderSeq = 0,
    logSeq = 0,
    logs = {},
  }
end

function local_bot.can_spawn(state)
  return type(state) == "table" and state.enabled == true
end

local function clone_bot_view(bot)
  if not bot then
    return nil
  end
  return {
    botId = bot.botId,
    accountKey = bot.accountKey,
    storageKey = bot.storageKey,
    displayName = bot.displayName,
    actorKind = bot.actorKind,
    testAccountAlias = bot.testAccountAlias,
    connectionId = bot.connectionId,
    createdOrder = bot.createdOrder,
    phase = bot.phase,
    cycleCount = bot.cycleCount,
    entryId = bot.entryId,
    voyageId = bot.voyageId,
    spawnPointId = bot.spawnPointId,
    slotIndex = bot.slotIndex,
    inputSeq = bot.inputSeq,
    pendingMessageCount = #bot.pendingMessages,
    lastCleanedEntryId = bot.lastCleanedEntryId,
    lastCleanedVoyageId = bot.lastCleanedVoyageId,
    lastCleanedSpawnPointId = bot.lastCleanedSpawnPointId,
    lastCleanedSlotIndex = bot.lastCleanedSlotIndex,
    enteredAtSeconds = bot.enteredAtSeconds,
    destroyedAtSeconds = bot.destroyedAtSeconds,
  }
end

function local_bot.get_bot(state, accountKey)
  assert(type(state) == "table", "state required")
  return clone_bot_view(state.botsByAccount[accountKey])
end

function local_bot.list_bots(state)
  local list = {}
  for _, bot in pairs(state.botsByAccount) do
    list[#list + 1] = clone_bot_view(bot)
  end
  table.sort(list, function(a, b)
    return a.createdOrder < b.createdOrder
  end)
  return list
end

function local_bot.get_logs(state)
  return profile_schema.deep_copy(state.logs)
end

function local_bot.format_event_log(entry)
  assert(type(entry) == "table", "entry required")
  return string.format(
    "[se-cannon100] %s session=%s run=%s actor=%s acct=%s key=%s entry=%s voyage=%s berth=%s#%s cycle=%s reason=%s",
    tostring(entry.event),
    tostring(entry.playSessionId),
    tostring(entry.runId),
    tostring(entry.actorKind),
    tostring(entry.accountKey),
    tostring(entry.storageKey),
    tostring(entry.entryId),
    tostring(entry.voyageId),
    tostring(entry.spawnPointId),
    tostring(entry.slotIndex),
    tostring(entry.cycleCount),
    tostring(entry.reason)
  )
end

local function ensure_bot_record(state, identity, now)
  local accountKey = identity.accountKey
  local bot = state.botsByAccount[accountKey]
  local isReentry = bot ~= nil and bot.phase == local_bot.PHASES.DESTROYED
  if not bot then
    state.botOrderSeq = state.botOrderSeq + 1
    bot = {
      botId = identity.botId,
      accountKey = accountKey,
      storageKey = identity.storageKey,
      displayName = identity.displayName,
      actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
      testAccountAlias = identity.testAccountAlias,
      connectionId = identity.connectionId,
      createdOrder = state.botOrderSeq,
      phase = local_bot.PHASES.IDLE,
      cycleCount = 0,
      entryId = nil,
      voyageId = nil,
      spawnPointId = nil,
      slotIndex = nil,
      inputSeq = 0,
      pendingMessages = {},
      lastCleanedEntryId = nil,
      lastCleanedVoyageId = nil,
      lastCleanedSpawnPointId = nil,
      lastCleanedSlotIndex = nil,
      enteredAtSeconds = now,
      destroyedAtSeconds = nil,
    }
    state.botsByAccount[accountKey] = bot
  end
  return bot, isReentry
end

function local_bot.begin_host_entry(state, params, nowSeconds)
  assert(type(state) == "table", "state required")
  local now = tonumber(nowSeconds) or 0
  if not local_bot.can_spawn(state) then
    append_log(state, {
      timestampSeconds = now,
      event = "bot_rejected",
      accountKey = type(params) == "table" and params.botId or nil,
      reason = state.gateReason,
    })
    return {
      ok = false,
      reason = state.gateReason,
    }
  end
  assert(type(params) == "table", "params must be a table")

  local identity = local_bot.build_bot_identity({
    botId = params.botId,
    accountKey = params.accountKey,
    displayName = params.displayName,
    testAccountAlias = params.testAccountAlias,
    botAccountPrefix = state.botAccountPrefix,
    aliasPrefix = state.aliasPrefix,
  })
  local bot, isReentry = ensure_bot_record(state, identity, now)
  return {
    ok = true,
    isReentry = isReentry,
    identity = identity,
    bot = clone_bot_view(bot),
  }
end

function local_bot.record_host_register_result(state, accountKey, regResult, nowSeconds)
  assert(type(state) == "table", "state required")
  local bot = state.botsByAccount[accountKey]
  if not bot then
    return { ok = false, reason = "bot_not_found" }
  end
  local now = tonumber(nowSeconds) or 0
  if type(regResult) ~= "table" or regResult.action == "capacity_full" or regResult.action == "rejected" or not regResult.session then
    local reason = type(regResult) == "table" and (regResult.reason or "register_failed") or "register_failed"
    local logEntry = append_log(state, {
      timestampSeconds = now,
      event = "bot_enter_failed",
      accountKey = bot.accountKey,
      storageKey = bot.storageKey,
      reason = reason,
    })
    return {
      ok = false,
      reason = reason,
      logEntry = logEntry,
    }
  end

  local isReentry = bot.phase == local_bot.PHASES.DESTROYED
  if regResult.action == "deduplicated" and regResult.session.voyageId ~= nil then
    return {
      ok = true,
      deduplicated = true,
      bot = clone_bot_view(bot),
    }
  end

  bot.phase = local_bot.PHASES.ENTERING
  bot.entryId = regResult.session.entryId
  local logEntry = append_log(state, {
    timestampSeconds = now,
    event = isReentry and "bot_reentering" or "bot_entered",
    accountKey = bot.accountKey,
    storageKey = bot.storageKey,
    entryId = bot.entryId,
    cycleCount = bot.cycleCount + 1,
  })
  return {
    ok = true,
    isReentry = isReentry,
    bot = clone_bot_view(bot),
    logEntry = logEntry,
  }
end

function local_bot.sync_host_session(state, accountKey, session, nowSeconds)
  assert(type(state) == "table", "state required")
  local bot = state.botsByAccount[accountKey]
  if not bot then
    return { transition = "missing_bot" }
  end
  local now = tonumber(nowSeconds) or 0

  if session and session.voyageId ~= nil and session.state == constants.SESSION_STATE.ACTIVE then
    if bot.phase ~= local_bot.PHASES.SAILING or bot.voyageId ~= session.voyageId then
      local isReentry = bot.cycleCount > 0
      bot.phase = local_bot.PHASES.SAILING
      bot.entryId = session.entryId
      bot.voyageId = session.voyageId
      bot.spawnPointId = session.spawnPointId
      bot.slotIndex = session.slotIndex
      bot.inputSeq = 0
      bot.pendingMessages = {}
      bot.enteredAtSeconds = now
      bot.cycleCount = bot.cycleCount + 1
      local logEntry = append_log(state, {
        timestampSeconds = now,
        event = isReentry and "bot_reentered" or "bot_spawned",
        accountKey = bot.accountKey,
        storageKey = bot.storageKey,
        entryId = bot.entryId,
        voyageId = bot.voyageId,
        spawnPointId = bot.spawnPointId,
        slotIndex = bot.slotIndex,
        cycleCount = bot.cycleCount,
      })
      return {
        transition = isReentry and "reentered" or "spawned",
        bot = clone_bot_view(bot),
        logEntry = logEntry,
      }
    end
    return { transition = "unchanged", bot = clone_bot_view(bot) }
  end

  if session and session.recoveryStatus == constants.RECOVERY_STATUS.FAILED
    and bot.phase == local_bot.PHASES.ENTERING then
    local failedEntryId = session.entryId or bot.entryId
    bot.phase = local_bot.PHASES.IDLE
    bot.entryId = nil
    bot.voyageId = nil
    bot.spawnPointId = nil
    bot.slotIndex = nil
    local logEntry = append_log(state, {
      timestampSeconds = now,
      event = "bot_recovery_failed",
      accountKey = bot.accountKey,
      storageKey = bot.storageKey,
      entryId = failedEntryId,
      reason = "recovery_failed",
    })
    return {
      transition = "recovery_failed",
      failedEntryId = failedEntryId,
      bot = clone_bot_view(bot),
      logEntry = logEntry,
    }
  end

  return { transition = "unchanged", bot = clone_bot_view(bot) }
end

function local_bot.begin_host_destroy(state, accountKey, nowSeconds)
  assert(type(state) == "table", "state required")
  if not local_bot.can_spawn(state) then
    return { ok = false, reason = state.gateReason }
  end
  local bot = state.botsByAccount[accountKey]
  if not bot then
    return { ok = false, reason = "bot_not_found" }
  end
  local clearedMessages = #bot.pendingMessages
  bot.pendingMessages = {}
  bot.phase = local_bot.PHASES.DESTROYING
  bot.destroyedAtSeconds = tonumber(nowSeconds) or 0
  return {
    ok = true,
    clearedMessages = clearedMessages,
    entryId = bot.entryId,
    voyageId = bot.voyageId,
    spawnPointId = bot.spawnPointId,
    slotIndex = bot.slotIndex,
    bot = clone_bot_view(bot),
  }
end

function local_bot.complete_host_destroy(state, deps, accountKey, cleanup, nowSeconds)
  assert(type(state) == "table", "state required")
  assert(type(deps) == "table", "deps required")
  local bot = state.botsByAccount[accountKey]
  if not bot then
    return { ok = false, reason = "bot_not_found" }
  end
  local now = tonumber(nowSeconds) or 0
  local clean = type(cleanup) == "table" and cleanup or {}
  local cleanedEntryId = clean.entryId or bot.entryId
  local cleanedVoyageId = clean.voyageId or bot.voyageId
  local cleanedSpawnPointId = clean.spawnPointId or bot.spawnPointId
  local cleanedSlotIndex = clean.slotIndex or bot.slotIndex
  local clearedMessages = #bot.pendingMessages
  bot.pendingMessages = {}

  bot.phase = local_bot.PHASES.DESTROYED
  bot.lastCleanedEntryId = cleanedEntryId
  bot.lastCleanedVoyageId = cleanedVoyageId
  bot.lastCleanedSpawnPointId = cleanedSpawnPointId
  bot.lastCleanedSlotIndex = cleanedSlotIndex
  bot.entryId = nil
  bot.voyageId = nil
  bot.spawnPointId = nil
  bot.slotIndex = nil
  bot.destroyedAtSeconds = now

  local residual = local_bot.inspect_residual(state, deps, accountKey)
  local logEntry = append_log(state, {
    timestampSeconds = now,
    event = "bot_destroyed",
    accountKey = accountKey,
    storageKey = bot.storageKey,
    entryId = cleanedEntryId,
    voyageId = cleanedVoyageId,
    spawnPointId = cleanedSpawnPointId,
    slotIndex = cleanedSlotIndex,
    cycleCount = bot.cycleCount,
    reason = residual.isClean and "cleaned" or "residual_detected",
    detail = {
      clearedMessages = clearedMessages,
      isClean = residual.isClean,
    },
  })

  return {
    ok = residual.isClean,
    accountKey = accountKey,
    cleanedEntryId = cleanedEntryId,
    cleanedVoyageId = cleanedVoyageId,
    cleanedSpawnPointId = cleanedSpawnPointId,
    cleanedSlotIndex = cleanedSlotIndex,
    clearedMessages = clearedMessages,
    residual = residual,
    bot = clone_bot_view(bot),
    logEntry = logEntry,
  }
end

function local_bot.enter_and_spawn(state, deps, params, nowSeconds)
  assert(type(state) == "table", "state required")
  local now = tonumber(nowSeconds) or 0
  if not local_bot.can_spawn(state) then
    append_log(state, {
      timestampSeconds = now,
      event = "bot_rejected",
      accountKey = type(params) == "table" and params.botId or nil,
      reason = state.gateReason,
    })
    return {
      ok = false,
      reason = state.gateReason,
    }
  end

  assert(type(deps) == "table", "deps must be a table")
  assert(type(deps.registry) == "table", "deps.registry required")
  assert(type(deps.shipControl) == "table", "deps.shipControl required")
  assert(type(deps.profileStore) == "table", "deps.profileStore required")
  assert(type(params) == "table", "params must be a table")

  local identity = local_bot.build_bot_identity({
    botId = params.botId,
    accountKey = params.accountKey,
    displayName = params.displayName,
    testAccountAlias = params.testAccountAlias,
    botAccountPrefix = state.botAccountPrefix,
    aliasPrefix = state.aliasPrefix,
  })
  local accountKey = identity.accountKey
  local bot, isReentry = ensure_bot_record(state, identity, now)

  local reg = session_registry.register_player(deps.registry, {
    accountKey = accountKey,
    displayName = identity.displayName,
    actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
    connectionId = identity.connectionId,
    requiresRecovery = true,
  }, now)
  if reg.action == "deduplicated" and reg.session and reg.session.voyageId ~= nil
    and bot.phase == local_bot.PHASES.SAILING then
    return {
      ok = true,
      deduplicated = true,
      isReentry = false,
      identity = identity,
      bot = clone_bot_view(bot),
      session = reg.session,
      ship = ship_control.get_ship(deps.shipControl, accountKey),
    }
  end
  if reg.action == "capacity_full" or not reg.session then
    append_log(state, {
      timestampSeconds = now,
      event = "bot_enter_failed",
      accountKey = accountKey,
      storageKey = identity.storageKey,
      reason = reg.reason or "register_failed",
    })
    return {
      ok = false,
      reason = reg.reason or "register_failed",
      identity = identity,
    }
  end

  local entryId = reg.session.entryId
  bot.phase = local_bot.PHASES.ENTERING
  bot.entryId = entryId
  append_log(state, {
    timestampSeconds = now,
    event = isReentry and "bot_reentering" or "bot_entered",
    accountKey = accountKey,
    storageKey = identity.storageKey,
    entryId = entryId,
    cycleCount = bot.cycleCount + 1,
  })

  local ownerId = is_non_empty_string(params.ownerId)
    and params.ownerId
    or string.format("%s:%s:cycle:%d", state.runId, accountKey, bot.cycleCount + 1)

  local acq = deps.profileStore:acquire_entry({
    accountKey = accountKey,
    actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
    entryId = entryId,
    ownerId = ownerId,
    testAccountAlias = identity.testAccountAlias,
  }, now)

  if not acq.ok then
    session_registry.fail_recovery(deps.registry, accountKey, now)
    append_log(state, {
      timestampSeconds = now,
      event = "bot_recovery_failed",
      accountKey = accountKey,
      storageKey = identity.storageKey,
      entryId = entryId,
      reason = acq.reason or "acquire_failed",
    })
    return {
      ok = false,
      reason = acq.reason or "acquire_failed",
      acquireResult = acq,
      identity = identity,
    }
  end

  local completed = session_registry.complete_recovery(
    deps.registry,
    accountKey,
    acq.sessionProfileData,
    now
  )
  if completed.action ~= "spawned" and completed.action ~= "updated" then
    deps.profileStore:release_entry({
      accountKey = accountKey,
      entryId = entryId,
    }, now)
    session_registry.leave_session(deps.registry, accountKey, now)
    bot.entryId = nil
    bot.phase = local_bot.PHASES.IDLE
    append_log(state, {
      timestampSeconds = now,
      event = "bot_spawn_failed",
      accountKey = accountKey,
      storageKey = identity.storageKey,
      entryId = entryId,
      reason = completed.reason or "spawn_failed",
    })
    return {
      ok = false,
      reason = completed.reason or "spawn_failed",
      identity = identity,
    }
  end

  local session = completed.session
  local shipReg = ship_control.register_ship(deps.shipControl, {
    accountKey = accountKey,
    entryId = session.entryId,
    voyageId = session.voyageId,
    position = session.shipPosition,
    headingDeg = session.shipHeadingDeg,
  }, now)

  bot.phase = local_bot.PHASES.SAILING
  bot.cycleCount = bot.cycleCount + 1
  bot.entryId = session.entryId
  bot.voyageId = session.voyageId
  bot.spawnPointId = session.spawnPointId
  bot.slotIndex = session.slotIndex
  bot.inputSeq = 0
  bot.pendingMessages = {}
  bot.enteredAtSeconds = now

  append_log(state, {
    timestampSeconds = now,
    event = isReentry and "bot_reentered" or "bot_spawned",
    accountKey = accountKey,
    storageKey = identity.storageKey,
    entryId = session.entryId,
    voyageId = session.voyageId,
    spawnPointId = session.spawnPointId,
    slotIndex = session.slotIndex,
    cycleCount = bot.cycleCount,
  })

  return {
    ok = true,
    isReentry = isReentry,
    identity = identity,
    bot = clone_bot_view(bot),
    session = session,
    ship = shipReg.ship,
    acquireResult = acq,
    snapshotMessage = completed.message,
  }
end

function local_bot.build_roster_snapshot(state, enginePlayers, registry)
  assert(type(state) == "table", "state required")
  local realPlayers = {}
  local seenReal = {}
  if type(enginePlayers) == "table" then
    for _, item in ipairs(enginePlayers) do
      if type(item) == "table" and is_non_empty_string(item.accountKey)
        and state.botsByAccount[item.accountKey] == nil
        and not seenReal[item.accountKey] then
        seenReal[item.accountKey] = true
        local session = registry and session_registry.get_session(registry, item.accountKey) or nil
        realPlayers[#realPlayers + 1] = {
          accountKey = item.accountKey,
          displayName = item.displayName or item.accountKey,
          actorKind = constants.ACTOR_KINDS.PLAYER,
          entryId = session and session.entryId or nil,
          voyageId = session and session.voyageId or nil,
          spawnPointId = session and session.spawnPointId or nil,
          slotIndex = session and session.slotIndex or nil,
        }
      end
    end
  end
  table.sort(realPlayers, function(a, b)
    return a.accountKey < b.accountKey
  end)

  local bots = {}
  for _, bot in pairs(state.botsByAccount) do
    local session = registry and session_registry.get_session(registry, bot.accountKey) or nil
    if session ~= nil or bot.phase == local_bot.PHASES.SAILING or bot.phase == local_bot.PHASES.ENTERING then
      bots[#bots + 1] = {
        botId = bot.botId,
        accountKey = bot.accountKey,
        storageKey = bot.storageKey,
        displayName = bot.displayName,
        actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
        phase = bot.phase,
        cycleCount = bot.cycleCount,
        entryId = session and session.entryId or bot.entryId,
        voyageId = session and session.voyageId or bot.voyageId,
        spawnPointId = session and session.spawnPointId or bot.spawnPointId,
        slotIndex = session and session.slotIndex or bot.slotIndex,
        confirmedProgress = session and session.confirmedProgress or 0,
      }
    end
  end
  table.sort(bots, function(a, b)
    return a.accountKey < b.accountKey
  end)

  local activeSessions = registry and session_registry.list_active_sessions(registry) or {}
  local occupiedBerths = registry and session_registry.get_occupied_capacity(registry) or 0
  local totalBerths = registry and session_registry.get_total_capacity(registry) or 0

  return {
    playSessionId = state.playSessionId,
    runId = state.runId,
    enginePlayers = realPlayers,
    enginePlayerCount = #realPlayers,
    localBots = bots,
    localBotCount = #bots,
    activeSessionsTotal = #activeSessions,
    occupiedBerths = occupiedBerths,
    totalBerths = totalBerths,
  }
end

function local_bot.format_roster_log(roster)
  assert(type(roster) == "table", "roster required")
  local realIds = {}
  for index = 1, #(roster.enginePlayers or {}) do
    realIds[index] = tostring(roster.enginePlayers[index].accountKey)
  end
  local botSummaries = {}
  for index = 1, #(roster.localBots or {}) do
    local b = roster.localBots[index]
    botSummaries[index] = string.format(
      "%s(entry=%s,voyage=%s,berth=%s#%s)",
      tostring(b.accountKey),
      tostring(b.entryId),
      tostring(b.voyageId),
      tostring(b.spawnPointId),
      tostring(b.slotIndex)
    )
  end
  return string.format(
    "[se-cannon100] roster session=%s run=%s enginePlayers(%d)=[%s] localBots(%d)=[%s] activeSessions=%d berths=%d/%d",
    tostring(roster.playSessionId),
    tostring(roster.runId),
    tonumber(roster.enginePlayerCount) or 0,
    table.concat(realIds, ","),
    tonumber(roster.localBotCount) or 0,
    table.concat(botSummaries, ","),
    tonumber(roster.activeSessionsTotal) or 0,
    tonumber(roster.occupiedBerths) or 0,
    tonumber(roster.totalBerths) or 0
  )
end

local function is_berth_occupied_by(registry, spawnPointId, slotIndex, accountKey)
  if type(registry) ~= "table" or not spawnPointId or not slotIndex then
    return false
  end
  for _, spawn in ipairs(registry.spawnPoints or {}) do
    if spawn.id == spawnPointId then
      return spawn.occupants[slotIndex] == accountKey
    end
  end
  return false
end

function local_bot.submit_control(state, deps, accountKey, command, nowSeconds)
  assert(type(state) == "table", "state required")
  local now = tonumber(nowSeconds) or 0
  if not local_bot.can_spawn(state) then
    return { accepted = false, reason = state.gateReason }
  end
  assert(type(deps) == "table", "deps required")
  assert(type(deps.registry) == "table", "deps.registry required")
  assert(type(deps.shipControl) == "table", "deps.shipControl required")
  assert(type(command) == "table", "command required")

  local bot = state.botsByAccount[accountKey]
  if not bot or bot.phase ~= local_bot.PHASES.SAILING then
    return { accepted = false, reason = constants.REJECT_REASON.SESSION_NOT_ACTIVE }
  end

  local nextSeq
  if command.inputSeq ~= nil then
    nextSeq = command.inputSeq
  else
    bot.inputSeq = bot.inputSeq + 1
    nextSeq = bot.inputSeq
  end

  local entryId = command.entryId or bot.entryId
  local voyageId = command.voyageId or bot.voyageId
  local payload = protocol.build_control_input({
    entryId = entryId,
    voyageId = voyageId,
    inputSeq = nextSeq,
    dirX = command.dirX or 0,
    dirZ = command.dirZ or 0,
    throttle = command.throttle or 0,
    isStop = command.isStop == true,
  })

  local sender = {
    accountKey = bot.accountKey,
    displayName = bot.displayName,
    actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
    connectionId = bot.connectionId,
  }

  local okAuth, authReason = session_registry.validate_action_authority(
    deps.registry,
    sender,
    payload.entryId,
    payload.voyageId
  )
  if not okAuth then
    return {
      accepted = false,
      reason = authReason,
      payload = payload,
    }
  end

  bot.pendingMessages[#bot.pendingMessages + 1] = payload
  local submitRes = ship_control.submit_input(deps.shipControl, sender, payload, now)
  if submitRes.accepted then
    if nextSeq > bot.inputSeq then
      bot.inputSeq = nextSeq
    end
    table.remove(bot.pendingMessages, #bot.pendingMessages)
  end

  append_log(state, {
    timestampSeconds = now,
    event = "bot_input",
    accountKey = bot.accountKey,
    storageKey = bot.storageKey,
    entryId = payload.entryId,
    voyageId = payload.voyageId,
    cycleCount = bot.cycleCount,
    reason = submitRes.accepted and (payload.isStop and "stop" or "turn") or submitRes.reason,
    detail = {
      inputSeq = payload.inputSeq,
      accepted = submitRes.accepted == true,
      isStop = payload.isStop == true,
    },
  })

  submitRes.payload = payload
  return submitRes
end

function local_bot.submit_turn(state, deps, accountKey, dirX, dirZ, throttle, nowSeconds)
  return local_bot.submit_control(state, deps, accountKey, {
    dirX = dirX,
    dirZ = dirZ,
    throttle = throttle ~= nil and throttle or 1,
    isStop = false,
  }, nowSeconds)
end

function local_bot.submit_stop(state, deps, accountKey, nowSeconds)
  return local_bot.submit_control(state, deps, accountKey, {
    dirX = 0,
    dirZ = 0,
    throttle = 0,
    isStop = true,
  }, nowSeconds)
end

function local_bot.record_host_weapon_result(state, accountKey, payload, result, nowSeconds)
  assert(type(state) == "table", "state required")
  local bot = state.botsByAccount[accountKey]
  if not bot then
    return nil
  end
  local receipt = type(result) == "table" and result.message or nil
  local accepted = type(receipt) == "table" and receipt.accepted == true
  local reason = type(receipt) == "table" and receipt.reason
    or (type(result) == "table" and result.reason)
    or (accepted and "accepted" or "no_receipt")
  local logEntry = append_log(state, {
    timestampSeconds = tonumber(nowSeconds) or 0,
    event = "bot_weapon_intent",
    accountKey = accountKey,
    storageKey = bot.storageKey,
    entryId = payload and payload.entryId or bot.entryId,
    voyageId = payload and payload.voyageId or bot.voyageId,
    cycleCount = bot.cycleCount,
    reason = reason,
    detail = {
      action = type(result) == "table" and result.action or nil,
      operationId = payload and payload.operationId or nil,
      weapon = payload and payload.weapon or nil,
      accepted = accepted,
      salvoId = receipt and receipt.salvo and receipt.salvo.id or nil,
      cooldownUntil = receipt and receipt.cooldownUntil or nil,
      snapshotVersion = receipt and receipt.snapshotVersion or nil,
    },
  })
  return logEntry
end

function local_bot.step_and_settle(state, deps, dtSeconds, nowSeconds, externalResolver)
  assert(type(state) == "table", "state required")
  assert(type(deps) == "table", "deps required")
  assert(type(deps.shipControl) == "table", "deps.shipControl required")

  local now = tonumber(nowSeconds) or 0
  local stepResult = ship_control.step(deps.shipControl, dtSeconds, now, externalResolver)

  if deps.registry then
    for index = 1, #stepResult.movedShips do
      local snap = stepResult.movedShips[index]
      if state.botsByAccount[snap.accountKey] then
        session_registry.update_ship_pose(deps.registry, snap.accountKey, snap.position, snap.headingDeg)
      end
    end
  end

  local routeCommits = {}
  if deps.routeState then
    local observed = island_route.observe_step_result(deps.routeState, stepResult, now)
    for index = 1, #observed.completions do
      local completion = observed.completions[index]
      local bot = state.botsByAccount[completion.accountKey]
      if bot and deps.profileStore then
        local commit = island_route.commit_completion(deps.profileStore, completion, {
          registry = deps.registry,
          playSessionId = state.playSessionId,
          runId = state.runId,
          testAccountAlias = bot.testAccountAlias,
        }, now)
        routeCommits[#routeCommits + 1] = commit
        append_log(state, {
          timestampSeconds = now,
          event = "bot_route_completed",
          accountKey = bot.accountKey,
          storageKey = bot.storageKey,
          entryId = completion.entryId,
          voyageId = completion.voyageId,
          cycleCount = bot.cycleCount,
          reason = commit.ok and "committed" or (commit.reason or "failed"),
          detail = {
            opId = completion.opId,
            confirmedProgress = commit.confirmedProgress,
          },
        })
      end
    end
  end

  return {
    stepResult = stepResult,
    routeCommits = routeCommits,
  }
end

function local_bot.inspect_residual(state, deps, accountKey)
  assert(type(state) == "table", "state required")
  assert(type(deps) == "table", "deps required")
  local bot = state.botsByAccount[accountKey]
  local hasActiveSession = deps.registry ~= nil
    and session_registry.get_session(deps.registry, accountKey) ~= nil
  local hasActiveShip = deps.shipControl ~= nil
    and ship_control.get_ship(deps.shipControl, accountKey) ~= nil
  local hasRouteProgress = deps.routeState ~= nil
    and island_route.get_progress(deps.routeState, accountKey) ~= nil
  local hasActiveLease = deps.profileStore ~= nil
    and deps.profileStore:get_active_lease(accountKey) ~= nil
  local pendingMessageCount = bot and #bot.pendingMessages or 0
  local spawnPointId = bot and (bot.spawnPointId or bot.lastCleanedSpawnPointId) or nil
  local slotIndex = bot and (bot.slotIndex or bot.lastCleanedSlotIndex) or nil
  local berthStillOccupied = is_berth_occupied_by(deps.registry, spawnPointId, slotIndex, accountKey)

  local isClean = (not hasActiveSession)
    and (not hasActiveShip)
    and (not hasRouteProgress)
    and (not hasActiveLease)
    and pendingMessageCount == 0
    and (not berthStillOccupied)

  return {
    accountKey = accountKey,
    isClean = isClean,
    hasActiveSession = hasActiveSession,
    hasActiveShip = hasActiveShip,
    hasRouteProgress = hasRouteProgress,
    hasActiveLease = hasActiveLease,
    pendingMessageCount = pendingMessageCount,
    berthStillOccupied = berthStillOccupied,
  }
end

function local_bot.destroy_and_cleanup(state, deps, accountKey, nowSeconds)
  assert(type(state) == "table", "state required")
  local now = tonumber(nowSeconds) or 0
  if not local_bot.can_spawn(state) then
    return { ok = false, reason = state.gateReason }
  end
  assert(type(deps) == "table", "deps required")
  assert(type(deps.registry) == "table", "deps.registry required")
  assert(type(deps.shipControl) == "table", "deps.shipControl required")

  local bot = state.botsByAccount[accountKey]
  if not bot then
    return { ok = false, reason = "bot_not_found" }
  end

  local cleanedEntryId = bot.entryId
  local cleanedVoyageId = bot.voyageId
  local cleanedSpawnPointId = bot.spawnPointId
  local cleanedSlotIndex = bot.slotIndex
  local clearedMessages = #bot.pendingMessages

  bot.pendingMessages = {}

  if deps.routeState then
    island_route.clear_account(deps.routeState, accountKey)
  end

  local leaveCleanup = session_registry.leave_session(deps.registry, accountKey, now)
  if leaveCleanup.action == "cleanup_ship" then
    cleanedEntryId = leaveCleanup.entryId or cleanedEntryId
    cleanedVoyageId = leaveCleanup.voyageId or cleanedVoyageId
    cleanedSpawnPointId = leaveCleanup.spawnPointId or cleanedSpawnPointId
    cleanedSlotIndex = leaveCleanup.slotIndex or cleanedSlotIndex
  end

  local shipCleanup = ship_control.unregister_ship(
    deps.shipControl,
    accountKey,
    cleanedEntryId,
    cleanedVoyageId
  )

  local releaseResult = nil
  if deps.profileStore and cleanedEntryId then
    local saveTask = deps.profileStore:register_leave_save_task({
      accountKey = accountKey,
      entryId = cleanedEntryId,
      actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
    }, now)
    releaseResult = deps.profileStore:run_leave_save_task(saveTask.taskKey, now)
  end

  bot.phase = local_bot.PHASES.DESTROYED
  bot.lastCleanedEntryId = cleanedEntryId
  bot.lastCleanedVoyageId = cleanedVoyageId
  bot.lastCleanedSpawnPointId = cleanedSpawnPointId
  bot.lastCleanedSlotIndex = cleanedSlotIndex
  bot.entryId = nil
  bot.voyageId = nil
  bot.spawnPointId = nil
  bot.slotIndex = nil
  bot.destroyedAtSeconds = now

  local residual = local_bot.inspect_residual(state, deps, accountKey)

  append_log(state, {
    timestampSeconds = now,
    event = "bot_destroyed",
    accountKey = accountKey,
    storageKey = bot.storageKey,
    entryId = cleanedEntryId,
    voyageId = cleanedVoyageId,
    spawnPointId = cleanedSpawnPointId,
    slotIndex = cleanedSlotIndex,
    cycleCount = bot.cycleCount,
    reason = residual.isClean and "cleaned" or "residual_detected",
    detail = {
      clearedMessages = clearedMessages,
      isClean = residual.isClean,
    },
  })

  return {
    ok = residual.isClean,
    accountKey = accountKey,
    cleanedEntryId = cleanedEntryId,
    cleanedVoyageId = cleanedVoyageId,
    cleanedSpawnPointId = cleanedSpawnPointId,
    cleanedSlotIndex = cleanedSlotIndex,
    clearedMessages = clearedMessages,
    leaveCleanup = leaveCleanup,
    shipCleanup = shipCleanup,
    releaseResult = releaseResult,
    residual = residual,
    bot = clone_bot_view(bot),
  }
end

function local_bot.plan_drill_action(botView, nowSeconds)
  if type(botView) ~= "table" or botView.phase == local_bot.PHASES.IDLE then
    return { action = "enter_and_spawn" }
  end
  local now = tonumber(nowSeconds) or 0
  if botView.phase == local_bot.PHASES.DESTROYED then
    local sinceDestroyed = now - (tonumber(botView.destroyedAtSeconds) or 0)
    if sinceDestroyed >= local_bot.DRILL_TIMING_SECONDS.REENTER_DELAY then
      return { action = "reenter" }
    end
    return { action = "wait" }
  end
  if botView.phase ~= local_bot.PHASES.SAILING then
    return { action = "wait" }
  end

  local elapsed = now - (tonumber(botView.enteredAtSeconds) or 0)
  if elapsed < local_bot.DRILL_TIMING_SECONDS.TURN_FIRST_END then
    return {
      action = "turn",
      dirX = 1,
      dirZ = 0,
      throttle = local_bot.DRILL_THROTTLE,
    }
  end
  if elapsed < local_bot.DRILL_TIMING_SECONDS.TURN_SECOND_END then
    return {
      action = "turn",
      dirX = 0,
      dirZ = -1,
      throttle = local_bot.DRILL_THROTTLE,
    }
  end
  if elapsed < local_bot.DRILL_TIMING_SECONDS.STOP_END then
    return { action = "stop" }
  end
  return { action = "destroy_and_cleanup" }
end

function local_bot.is_bot_account(state, accountKey)
  if type(state) ~= "table" or not is_non_empty_string(accountKey) then
    return false
  end
  if state.botsByAccount[accountKey] ~= nil then
    return true
  end
  return accountKey:sub(1, #state.botAccountPrefix) == state.botAccountPrefix
end

function local_bot.query_bot_platform(state, mockStore, accountKey, commodityId, businessId, nowSeconds)
  assert(type(state) == "table", "state required")
  if not local_bot.can_spawn(state) then
    return {
      ok = false,
      hasCommodity = false,
      count = 0,
      error = state.gateReason,
      isSimulated = true,
      providerKind = local_bot.PROVIDER_KIND,
      actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
    }
  end

  if not local_bot.is_bot_account(state, accountKey) then
    return {
      ok = false,
      hasCommodity = false,
      count = 0,
      error = "not_local_bot",
      isSimulated = true,
      providerKind = local_bot.PROVIDER_KIND,
      actorKind = constants.ACTOR_KINDS.PLAYER,
    }
  end

  local byAccount = type(mockStore) == "table" and mockStore[accountKey] or nil
  local entry = nil
  if type(byAccount) == "table" then
    entry = byAccount[commodityId]
    if entry == nil and businessId ~= nil then
      entry = byAccount[businessId]
    end
  end

  local hasCommodity = type(entry) == "table" and entry.hasCommodity == true
  local count = type(entry) == "table" and math.max(0, math.floor(tonumber(entry.count) or 0)) or 0

  append_log(state, {
    timestampSeconds = tonumber(nowSeconds) or 0,
    event = "bot_platform_mock_query",
    accountKey = accountKey,
    storageKey = state.botsByAccount[accountKey] and state.botsByAccount[accountKey].storageKey or nil,
    reason = local_bot.PROVIDER_KIND,
    detail = {
      commodityId = commodityId,
      businessId = businessId,
      hasCommodity = hasCommodity,
      count = count,
      isSimulated = true,
    },
  })

  return {
    ok = true,
    hasCommodity = hasCommodity,
    count = count,
    isSimulated = true,
    providerKind = local_bot.PROVIDER_KIND,
    actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
    apiEmulated = { "HasCommodity", "GetCommodityCount" },
  }
end

function local_bot.create_platform_provider(state, mockStore)
  assert(type(state) == "table", "state required")
  local storeCopy = type(mockStore) == "table" and profile_schema.deep_copy(mockStore) or {}
  return function(accountKey, commodityId, businessId)
    return local_bot.query_bot_platform(state, storeCopy, accountKey, commodityId, businessId, 0)
  end
end

function local_bot.filter_real_platform_callbacks(auditLog)
  local real = {}
  if type(auditLog) ~= "table" then
    return real
  end
  for index = 1, #auditLog do
    local entry = auditLog[index]
    if type(entry) == "table"
      and entry.source == "platform_callback"
      and entry.isSimulated ~= true then
      real[#real + 1] = profile_schema.deep_copy(entry)
    end
  end
  return real
end

return local_bot
