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

local function current(msg, session)
  return type(msg) == "table" and type(session) == "table" and msg.protocolVersion == constants.PROTOCOL_VERSION
    and msg.buildTag == constants.BUILD_TAG and identifier(msg.entryId) and msg.entryId == session.entryId
    and history.is_valid_integer(msg.connectionEpoch) and msg.connectionEpoch > 0
    and msg.connectionEpoch == session.connectionEpoch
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

function sea.valid_request(msg, session)
  if not current(msg, session) or not identifier(msg.requestId) then return false end
  if msg.type == types.ACTIVITY_REQUEST then
    return (msg.action == "refresh" or msg.action == "sign_in")
      and matches_fields(msg, sea.build_activity_request(session, msg.requestId, msg.action))
  end
  if msg.type ~= types.STATS_REQUEST then return false end
  local valid = ((msg.mode == "hud" or msg.mode == "close") and msg.tabId == nil)
    or (msg.mode == "realtime" and bounty.BOARD_META[msg.tabId] ~= nil)
    or (msg.mode == "history" and history_tab(msg.tabId))
  return valid and matches_fields(msg, sea.build_stats_request(session, msg.requestId, msg.mode, msg.tabId))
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

local integer = history.is_valid_integer
local function count(value)
  return integer(value) and value >= 0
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

local function valid_activity(msg)
  local state, ctx = msg.state, msg.runtimeCtx
  if not count(msg.version) or (msg.requestId ~= nil and not identifier(msg.requestId))
    or (msg.reason ~= nil and not identifier(msg.reason)) or type(state) ~= "table" or type(ctx) ~= "table"
    or type(ctx.shareStatsReady) ~= "boolean" or type(ctx.isInFanClub) ~= "boolean"
    or not count(ctx.fanClubLevel) then return false end
  local wallet, sign, share = state.wallet, state.signIn, state.dailyShare
  local tasks, invite, fan = state.permanentTasks, state.invite, state.fanClub
  if type(invite) ~= "table" or not count(invite.highestObservedCount)
    or type(invite.claimedThresholds) ~= "table" then return false end
  for tier, flag in pairs(invite.claimedThresholds) do
    if not activity_catalog.get_invite_tier(tier) or flag ~= true then return false end
  end
  return type(wallet) == "table" and count(wallet.diamonds) and count(wallet.beri)
    and type(sign) == "table" and count(sign.claimedDays) and sign.claimedDays <= activity_catalog.SIGN_IN_MAX_DAYS
    and type(sign.claimedToday) == "boolean" and type(share) == "table"
    and count(share.claimedCount) and type(share.claimedToday) == "boolean"
    and type(tasks) == "table" and type(tasks.claimed) == "table" and type(tasks.pendingVerification) == "table"
    and type(fan) == "table" and count(fan.claimedHighestLevel) and count(fan.highestObservedLevel)
end

local function valid_list(list, check)
  if type(list) ~= "table" then return false end
  local size = 0
  for index, item in pairs(list) do
    if not integer(index) or index < 1 or index > #list or type(item) ~= "table" or not check(item, index) then
      return false
    end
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

local function valid_history(msg)
  if not history_tab(msg.requestedTabId) or msg.contributionVerified ~= false
    or type(msg.entriesByBoard) ~= "table" then return false end
  local id = sea.history_board(msg.requestedTabId)
  local rows = msg.entriesByBoard[id]
  if not matches_fields(msg.entriesByBoard, { [id] = true }) then return false end
  if msg.reason ~= nil and (msg.reason ~= "history_unavailable" or type(rows) ~= "table" or next(rows)) then
    return false
  end
  return valid_list(rows, function(row, i)
    return matches_fields(row, { rank = true, playerId = true, value = true })
      and row.rank == i and identifier(row.playerId) and history.validate_board_value(id, row.value)
  end)
end

local function valid_live(msg)
  if not count(msg.version) or not count(msg.totalCount) then return false end
  if msg.mode == "hud" then
    if msg.tabId ~= bounty.BOARDS.BOUNTY or msg.totalCount > 5 then return false end
  elseif msg.mode ~= "realtime" or not bounty.BOARD_META[msg.tabId] then return false end
  if msg.baseVersion ~= nil and (not count(msg.baseVersion) or msg.baseVersion >= msg.version) then return false end
  local seen = {}
  local valid = valid_list(msg.rows, function(row, index)
    if not integer(row.rank) or row.rank < 1 or row.rank > msg.totalCount or seen[row.rank]
      or (not msg.baseVersion and row.rank ~= index) or not identifier(row.playerId)
      or not identifier(row.displayName) or type(row.alive) ~= "boolean"
      or (row.alive and not count(row.currentBounty)) or (not row.alive and row.currentBounty ~= nil)
      or not matches_fields(row, sea.stats_row(row, msg.mode)) then return false end
    seen[row.rank] = true
    return msg.mode == "hud" or (integer(row.level) and row.level > 0 and count(row.kills)
      and integer(row.netKills) and count(row.maxStreak) and count(row.deaths) and count(row.earnedBounty))
  end)
  return valid and (msg.baseVersion ~= nil or #msg.rows == msg.totalCount)
end

function sea.overhead(row)
  return {
    playerId = row.playerId, displayName = row.displayName, streak = row.streak,
    alive = row.alive, leaderBoards = row.leaderBoards, hasTerminator = row.hasTerminator,
  }
end

function sea.valid_overhead(row)
  if type(row) ~= "table" or not identifier(row.playerId) or not identifier(row.displayName)
    or not count(row.streak) or type(row.alive) ~= "boolean" or type(row.hasTerminator) ~= "boolean"
    or type(row.leaderBoards) ~= "table" or not matches_fields(row, sea.overhead(row)) then return false end
  local size, seen = 0, {}
  for index, id in pairs(row.leaderBoards) do
    if not integer(index) or index < 1 or index > #row.leaderBoards
      or not bounty.BOARD_META[id] or seen[id] then return false end
    seen[id] = true
    size = size + 1
  end
  return size == #row.leaderBoards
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

local function valid_broadcast(events)
  return valid_list(events, function(event, index)
    if not matches_fields(event, broadcast_event(event)) or not count(event.seq) or event.seq < 1
      or not identifier(event.killerPlayerId) or not identifier(event.killerDisplayName) then return false end
    if index > 1 then
      local prior = events[index - 1]
      if type(prior) ~= "table" or not count(prior.seq) or prior.seq >= event.seq then return false end
    end
    if event.type == bounty.BROADCAST_TYPES.SHUTDOWN then
      return identifier(event.victimPlayerId) and identifier(event.victimDisplayName)
        and count(event.endedStreak) and event.endedStreak >= bounty.RED_NAME_STREAK and count(event.frozenBounty)
    end
    return event.type == bounty.BROADCAST_TYPES.STREAK and count(event.streak)
      and event.streak >= bounty.RED_NAME_STREAK and event.multiplier == bounty.bounty_multiplier(event.streak)
  end) and #events > 0
end

function sea.valid_message(msg, snapshot)
  if not current(msg, snapshot) then return false end
  if msg.type == types.ACTIVITY_SYNC then return valid_activity(msg) end
  if msg.type == types.KILL_BROADCAST then return valid_broadcast(msg.events) end
  if msg.type ~= types.STATS_SYNC or not identifier(msg.selfPlayerId) or not identifier(msg.requestId) then
    return false
  end
  if msg.mode == "history" then return valid_history(msg) end
  return valid_live(msg)
end

return sea
