local constants = require("common.core.constants")
local bounty = require("common.domain.bounty_rules")
local activity_catalog = require("common.domain.activity_catalog")
local history = require("common.domain.history_rank_schema")

local sea = {}
local types = constants.MESSAGE_TYPES

local function identifier(value)
  return type(value) == "string" and #value > 0 and #value <= 128
end

local function header(kind, session, requestId)
  return {
    type = kind, protocolVersion = constants.PROTOCOL_VERSION, buildTag = constants.BUILD_TAG,
    entryId = session.entryId, connectionEpoch = session.connectionEpoch, requestId = requestId,
  }
end

local integer = history.is_valid_integer

local function positive(value)
  return integer(value) and value > 0
end

local function current(msg, session)
  return type(msg) == "table" and type(session) == "table" and msg.protocolVersion == constants.PROTOCOL_VERSION
    and msg.buildTag == constants.BUILD_TAG and identifier(msg.entryId) and msg.entryId == session.entryId
    and positive(msg.connectionEpoch) and msg.connectionEpoch == session.connectionEpoch
end

function sea.build_stats_request(snapshot, requestId, mode, tabId)
  local msg = header(types.STATS_REQUEST, snapshot, requestId)
  msg.mode, msg.tabId = mode, tabId
  return msg
end

function sea.build_activity_request(snapshot, requestId, action)
  local msg = header(types.ACTIVITY_REQUEST, snapshot, requestId)
  msg.action = action
  return msg
end

local function history_tab(id)
  return id == history.CONTRIBUTION_BOARD_ID or history.is_valid_board_id(id)
end

local function matches_fields(msg, allowed)
  for key in pairs(msg) do
    if allowed[key] == nil then return false end
  end
  return true
end

local function valid_tab(mode, tab)
  if mode == "hud" or mode == "close" then return tab == nil end
  if mode == "realtime" then return bounty.BOARD_META[tab] ~= nil end
  return mode == "history" and history_tab(tab)
end

function sea.valid_request(msg, session)
  if not current(msg, session) or not identifier(msg.requestId) then return false end
  if msg.type == types.ACTIVITY_REQUEST then
    return (msg.action == "refresh" or msg.action == "sign_in")
      and matches_fields(msg, sea.build_activity_request(session, msg.requestId, msg.action))
  end
  return msg.type == types.STATS_REQUEST and valid_tab(msg.mode, msg.tabId)
    and matches_fields(msg, sea.build_stats_request(session, msg.requestId, msg.mode, msg.tabId))
end

function sea.stats_row(source, mode)
  local row = {
    rank = source.rank, playerId = source.playerId, displayName = source.displayName,
    alive = source.alive, currentBounty = source.currentBounty,
  }
  if mode == "realtime" then
    row.level, row.kills, row.netKills = source.level, source.kills, source.netKills
    row.maxStreak, row.deaths, row.earnedBounty = source.maxStreak, source.deaths, source.earnedBounty
  end
  return row
end

function sea.build_stats_sync(session, subscription, rows, totalCount, version)
  local msg = header(types.STATS_SYNC, session, subscription.requestId)
  msg.mode, msg.tabId = subscription.mode, subscription.tabId
  msg.selfPlayerId = session.playerId
  msg.version, msg.baseVersion = version, subscription.version
  msg.rows, msg.totalCount = rows, totalCount
  return msg
end

local function count(value)
  return integer(value) and value >= 0
end

local function boolean(value)
  return type(value) == "boolean"
end

local function record(value)
  return type(value) == "table"
end

local function valid_fields(row, columns)
  if not record(row) then return false end
  for field, check in pairs(columns) do
    if not check(row[field]) then return false end
  end
  return true
end

function sea.build_activity_sync(session, requestId, version, activity, ctx, today, reason)
  local msg = header(types.ACTIVITY_SYNC, session, requestId)
  local tasks, fan = activity.permanentTasks, activity.fanClub
  local claimed, pending = tasks.claimed, tasks.pendingVerification.subscribe
  local thresholds = {}
  for _, tier in ipairs(activity_catalog.list_invite_tiers()) do
    if activity.invite.claimedThresholds[tier.threshold] then thresholds[tier.threshold] = true end
  end
  msg.version, msg.reason = version, reason
  msg.runtimeCtx = {
    shareStatsReady = ctx.shareStatsReady, isInFanClub = ctx.isInFanClub, fanClubLevel = ctx.fanClubLevel,
  }
  -- 按北京时间投影当日结果，历史凭据、内部键和核实来源只留在主档。
  msg.state = {
    wallet = { diamonds = activity.wallet.diamonds, beri = activity.wallet.beri },
    signIn = {
      claimedDays = activity.signIn.claimedDays, claimedToday = activity.signIn.claimedByDayKey[today] == true,
    },
    dailyShare = {
      claimedCount = activity.dailyShare.claimedCount, claimedToday = activity.dailyShare.claimedByDayKey[today] ~= nil,
    },
    permanentTasks = {
      claimed = { like = claimed.like, favorite = claimed.favorite, subscribe = claimed.subscribe },
      pendingVerification = { subscribe = pending and { status = pending.status } },
    },
    invite = { highestObservedCount = activity.invite.highestObservedCount, claimedThresholds = thresholds },
    fanClub = {
      claimedHighestLevel = fan.claimedHighestLevel, highestObservedLevel = fan.highestObservedLevel,
      pendingVerification = fan.pendingVerification and { observedLevel = fan.pendingVerification.observedLevel },
    },
  }
  return msg
end

local function valid_invite(invite)
  if not valid_fields(invite, { highestObservedCount = count, claimedThresholds = record }) then return false end
  for tier, flag in pairs(invite.claimedThresholds) do
    if not activity_catalog.get_invite_tier(tier) or flag ~= true then return false end
  end
  return true
end

local function valid_progress(state)
  return valid_fields(state.signIn, { claimedDays = count, claimedToday = boolean })
    and state.signIn.claimedDays <= activity_catalog.SIGN_IN_MAX_DAYS
    and valid_fields(state.dailyShare, { claimedCount = count, claimedToday = boolean })
    and valid_fields(state.wallet, { diamonds = count, beri = count })
    and valid_fields(state.permanentTasks, { claimed = record, pendingVerification = record })
    and valid_fields(state.fanClub, { claimedHighestLevel = count, highestObservedLevel = count })
    and valid_invite(state.invite)
end

local function valid_activity(msg)
  return count(msg.version) and (msg.requestId == nil or identifier(msg.requestId))
    and (msg.reason == nil or identifier(msg.reason)) and record(msg.state) and valid_progress(msg.state)
    and valid_fields(msg.runtimeCtx, { shareStatsReady = boolean, isInFanClub = boolean, fanClubLevel = count })
end

local function valid_list(list, check)
  if not record(list) then return false end
  local size = 0
  for index, item in pairs(list) do
    if not positive(index) or index > #list or not check(item, index) then return false end
    size = size + 1
  end
  return size == #list
end

function sea.history_board(tabId)
  return history.resolve_default_history_view({ requestedBoardId = tabId }).activeBoardId
end

function sea.build_history_sync(session, request, rows)
  local msg = header(types.STATS_SYNC, session, request.requestId)
  msg.mode, msg.requestedTabId, msg.selfPlayerId = "history", request.tabId, session.playerId
  msg.contributionVerified = false
  msg.entriesByBoard = { [sea.history_board(request.tabId)] = rows or {} }
  if not rows then msg.reason = "history_unavailable" end
  return msg
end

local function valid_history_rows(rows, id, reason)
  if reason ~= nil then return reason == "history_unavailable" and record(rows) and next(rows) == nil end
  return valid_list(rows, function(row, i)
    return record(row) and matches_fields(row, { rank = true, rank_key = true, value = true, displayName = true })
      and row.rank == i and identifier(row.rank_key) and history.validate_board_value(id, row.value)
      and (row.displayName == nil or identifier(row.displayName))
  end)
end

local function valid_history(msg)
  if not history_tab(msg.requestedTabId) or msg.contributionVerified ~= false
    or not record(msg.entriesByBoard) then return false end
  local id = sea.history_board(msg.requestedTabId)
  return matches_fields(msg.entriesByBoard, { [id] = true })
    and valid_history_rows(msg.entriesByBoard[id], id, msg.reason)
end

local playerColumns = { playerId = identifier, displayName = identifier, alive = boolean }
local realtimeColumns = {
  level = positive, kills = count, netKills = integer, maxStreak = count, deaths = count, earnedBounty = count,
}

local function valid_live_row(row, mode)
  if not valid_fields(row, playerColumns) or not matches_fields(row, sea.stats_row(row, mode)) then return false end
  if row.alive then
    if not count(row.currentBounty) then return false end
  elseif row.currentBounty ~= nil then return false end
  return mode == "hud" or valid_fields(row, realtimeColumns)
end

local function valid_live_header(msg)
  if not count(msg.version) or not count(msg.totalCount) then return false end
  if msg.baseVersion ~= nil and (not count(msg.baseVersion) or msg.baseVersion >= msg.version) then return false end
  if msg.mode == "hud" then return msg.tabId == bounty.BOARDS.BOUNTY and msg.totalCount <= 5 end
  return msg.mode == "realtime" and bounty.BOARD_META[msg.tabId] ~= nil
end

local function valid_live(msg)
  if not valid_live_header(msg) then return false end
  local seen = {}
  local valid = valid_list(msg.rows, function(row, index)
    if not valid_live_row(row, msg.mode) or not positive(row.rank) or row.rank > msg.totalCount
      or seen[row.rank] or (not msg.baseVersion and row.rank ~= index) then return false end
    seen[row.rank] = true
    return true
  end)
  return valid and (msg.baseVersion ~= nil or #msg.rows == msg.totalCount)
end

function sea.overhead(row)
  return {
    playerId = row.playerId, displayName = row.displayName, streak = row.streak,
    alive = row.alive, leaderBoards = row.leaderBoards, hasTerminator = row.hasTerminator,
  }
end

local titleColumns = { streak = count, hasTerminator = boolean }

function sea.valid_overhead(row)
  if not valid_fields(row, playerColumns) or not valid_fields(row, titleColumns)
    or not matches_fields(row, sea.overhead(row)) then return false end
  local seen = {}
  return valid_list(row.leaderBoards, function(id)
    if not bounty.BOARD_META[id] or seen[id] then return false end
    seen[id] = true
    return true
  end)
end

local function broadcast_event(event)
  local row = {
    type = event.type, seq = event.seq,
    killerPlayerId = event.killerPlayerId, killerDisplayName = event.killerDisplayName,
  }
  if event.type == bounty.BROADCAST_TYPES.SHUTDOWN then
    row.victimPlayerId, row.victimDisplayName = event.victimPlayerId, event.victimDisplayName
    row.endedStreak, row.frozenBounty = event.endedStreak, event.frozenBounty
  else
    row.streak, row.multiplier = event.streak, event.multiplier
  end
  return row
end

function sea.build_kill_broadcast(session, events)
  local msg = header(types.KILL_BROADCAST, session)
  msg.events = {}
  for i, event in ipairs(events) do msg.events[i] = broadcast_event(event) end
  return msg
end

local function optional_display_name(value)
  return value == nil or identifier(value)
end

local killerColumns = { seq = positive, killerPlayerId = identifier, killerDisplayName = optional_display_name }
local shutdownColumns = {
  victimPlayerId = identifier, victimDisplayName = optional_display_name, endedStreak = count, frozenBounty = count,
}

local function valid_event(event)
  if not valid_fields(event, killerColumns) or not matches_fields(event, broadcast_event(event)) then return false end
  if event.type == bounty.BROADCAST_TYPES.SHUTDOWN then
    return valid_fields(event, shutdownColumns) and event.endedStreak >= bounty.RED_NAME_STREAK
  end
  return event.type == bounty.BROADCAST_TYPES.STREAK and count(event.streak)
    and event.streak >= bounty.RED_NAME_STREAK and event.multiplier == bounty.bounty_multiplier(event.streak)
end

local function valid_broadcast(msg)
  local allowed = header(types.KILL_BROADCAST, msg)
  allowed.events = true
  if not matches_fields(msg, allowed) then return false end
  local events = msg.events
  return valid_list(events, function(event, index)
    if not valid_event(event) then return false end
    if index == 1 then return true end
    local prior = events[index - 1]
    return record(prior) and positive(prior.seq) and prior.seq < event.seq
  end) and #events > 0
end

function sea.valid_message(msg, snapshot)
  if not current(msg, snapshot) then return false end
  if msg.type == types.ACTIVITY_SYNC then return valid_activity(msg) end
  if msg.type == types.KILL_BROADCAST then return valid_broadcast(msg) end
  if msg.type ~= types.STATS_SYNC or not identifier(msg.selfPlayerId) or not identifier(msg.requestId) then
    return false
  end
  if msg.mode == "history" then return valid_history(msg) end
  return valid_live(msg)
end

return sea
