local growth = require("common.domain.growth")
local bounty_rules = require("common.domain.bounty_rules")

local live_leaderboard = {}
local Leaderboard = {}
Leaderboard.__index = Leaderboard

local BOARDS = bounty_rules.BOARDS
local BOARD_ORDER = bounty_rules.BOARD_ORDER
local TITLE_BY_BOARD = bounty_rules.TITLE_BY_BOARD

local function valid_level(level)
  return math.type(level) == "integer" and level >= 1 and level <= growth.MAX_LEVEL
end

local function valid_account_key(accountKey)
  return type(accountKey) == "string" and accountKey ~= ""
end

local function score_for_board(entry, boardId)
  if boardId == BOARDS.BOUNTY then
    if not entry.alive then
      return nil
    end
    return entry.liveBountyValue
  elseif boardId == BOARDS.REWARD then
    return entry.earnedBounty
  elseif boardId == BOARDS.KILLS then
    return entry.kills
  elseif boardId == BOARDS.NET_KILLS then
    return entry.netKills
  elseif boardId == BOARDS.MAX_STREAK then
    return entry.maxStreak
  end
  error("未知榜单标识：" .. tostring(boardId))
end

local function sort_entries_for_board(entries, boardId)
  local list = {}
  for index = 1, #entries do
    list[index] = entries[index]
  end
  table.sort(list, function(first, second)
    local firstScore = score_for_board(first, boardId)
    local secondScore = score_for_board(second, boardId)
    if (firstScore ~= nil) ~= (secondScore ~= nil) then
      return firstScore ~= nil
    end
    if firstScore ~= nil and firstScore ~= secondScore then
      return firstScore > secondScore
    end
    if boardId == BOARDS.BOUNTY and first.kills ~= second.kills then
      return first.kills > second.kills
    end
    local firstTime = first.achievedAt[boardId]
    local secondTime = second.achievedAt[boardId]
    if firstTime ~= secondTime then
      return firstTime < secondTime
    end
    if boardId == BOARDS.BOUNTY then
      local firstSeq = first.achievedSeq[boardId] or 0
      local secondSeq = second.achievedSeq[boardId] or 0
      if firstSeq ~= secondSeq then
        return firstSeq < secondSeq
      end
    end
    return first.accountKey < second.accountKey
  end)
  return list
end

local function collect_entries(players)
  local list = {}
  for _, entry in pairs(players) do
    list[#list + 1] = entry
  end
  -- 预排序消除 pairs 遍历顺序带来的任何不确定性
  table.sort(list, function(first, second)
    return first.accountKey < second.accountKey
  end)
  return list
end

local function compute_rankings(self)
  local entries = collect_entries(self._players)
  local orderedByBoard = {}
  local leaders = {}
  local leaderBoardsByAccount = {}
  local ranksByAccount = {}

  for _, entry in ipairs(entries) do
    leaderBoardsByAccount[entry.accountKey] = {}
    ranksByAccount[entry.accountKey] = {}
  end

  for _, boardId in ipairs(BOARD_ORDER) do
    local sorted = sort_entries_for_board(entries, boardId)
    orderedByBoard[boardId] = sorted
    for rank, entry in ipairs(sorted) do
      ranksByAccount[entry.accountKey][boardId] = rank
    end
    local top = sorted[1]
    if top then
      local topScore = score_for_board(top, boardId)
      if topScore ~= nil and topScore > 0 then
        leaders[boardId] = {
          accountKey = top.accountKey,
          playerId = top.playerId,
          title = TITLE_BY_BOARD[boardId],
          score = topScore,
        }
        local held = leaderBoardsByAccount[top.accountKey]
        held[#held + 1] = boardId
      end
    end
  end

  self._cache = {
    orderedByBoard = orderedByBoard,
    leaders = leaders,
    leaderBoardsByAccount = leaderBoardsByAccount,
    ranksByAccount = ranksByAccount,
  }
  return self._cache
end

local function ensure_cache(self)
  if not self._cache then
    return compute_rankings(self)
  end
  return self._cache
end

local function invalidate(self)
  self._cache = nil
  self._version = self._version + 1
end

local function copy_array(values)
  local out = {}
  for index = 1, #(values or {}) do
    out[index] = values[index]
  end
  return out
end

local function build_row(entry, rank, boardId, cache)
  local leaderBoards = copy_array(cache.leaderBoardsByAccount[entry.accountKey])
  local leaderTitles = {}
  for index = 1, #leaderBoards do
    leaderTitles[index] = TITLE_BY_BOARD[leaderBoards[index]]
  end
  local shipTitles = bounty_rules.order_ship_titles(leaderBoards, entry.hasTerminator)
  local leader = boardId and cache.leaders[boardId] or nil
  local isBoardLeader = leader ~= nil and leader.accountKey == entry.accountKey
  return {
    rank = rank,
    accountKey = entry.accountKey,
    playerId = entry.playerId,
    displayName = entry.displayName,
    level = entry.level,
    kills = entry.kills,
    netKills = entry.netKills,
    maxStreak = entry.maxStreak,
    deaths = entry.deaths,
    earnedBounty = entry.earnedBounty,
    currentBounty = entry.alive and entry.liveBountyValue or nil,
    currentBountyDisplay = entry.alive and entry.liveBountyValue or bounty_rules.PENDING_REVIVE_LABEL,
    alive = entry.alive,
    streak = entry.streak,
    isRedName = entry.isRedName,
    hasTerminator = entry.hasTerminator,
    volumeFactor = entry.volumeFactor,
    axisScale = entry.axisScale,
    leaderBoards = leaderBoards,
    leaderTitles = leaderTitles,
    shipTitles = shipTitles,
    isBoardLeader = isBoardLeader,
    boardTitle = isBoardLeader and TITLE_BY_BOARD[boardId] or nil,
  }
end

function live_leaderboard.new()
  return setmetatable({
    _players = {},
    _onlineCount = 0,
    _version = 0,
    _cache = nil,
    _processedDeaths = {},
    _pendingReceipts = {},
    _broadcastQueue = {},
    _broadcastSeq = 0,
    _achievementSeq = 0,
  }, Leaderboard)
end

function Leaderboard:online_count()
  return self._onlineCount
end

function Leaderboard:get_version()
  return self._version
end

function Leaderboard:has_player(accountKey)
  return self._players[accountKey] ~= nil
end

function Leaderboard:enter_player(dto, nowSeconds)
  if type(dto) ~= "table" or not valid_account_key(dto.accountKey) then
    return { ok = false, reason = "invalid_account_key" }
  end
  if self._players[dto.accountKey] then
    return { ok = false, reason = "already_online" }
  end
  local level = dto.level == nil and 1 or dto.level
  if not valid_level(level) then
    return { ok = false, reason = "invalid_level" }
  end
  local now = tonumber(nowSeconds) or 0
  local alive = dto.alive == nil and true or (dto.alive == true)
  local kills = math.max(0, math.floor(tonumber(dto.kills) or 0))
  local deaths = math.max(0, math.floor(tonumber(dto.deaths) or 0))
  local streak = alive and math.max(0, math.floor(tonumber(dto.streak) or 0)) or 0
  local maxStreak = math.max(streak, math.floor(tonumber(dto.maxStreak) or 0))
  local earnedBounty = math.max(0, math.floor(tonumber(dto.earnedBounty) or 0))
  local walletBeri = math.max(0, math.floor(tonumber(dto.walletBeri) or 0))
  local currentBounty = bounty_rules.current_bounty(level, streak)
  local liveBountyValue = alive and currentBounty or nil
  local lifetimeEarnedBounty = math.max(earnedBounty, math.floor(tonumber(dto.lifetimeEarnedBounty) or 0))
  local lifetimeMaxBounty = math.max(
    alive and currentBounty or 0,
    math.floor(tonumber(dto.lifetimeMaxBounty) or 0)
  )
  local xpQuarters = level >= growth.MAX_LEVEL and 0 or math.max(0, math.floor(tonumber(dto.xpQuarters) or 0))
  local achievedAt = {}
  local achievedSeq = {}
  local initialAchieved = type(dto.achievedAt) == "table" and dto.achievedAt or {}
  for _, boardId in ipairs(BOARD_ORDER) do
    achievedAt[boardId] = tonumber(initialAchieved[boardId]) or now
    achievedSeq[boardId] = 0
  end

  local entry = {
    accountKey = dto.accountKey,
    playerId = dto.playerId or dto.accountKey,
    displayName = dto.displayName or dto.playerId or dto.accountKey,
    level = level,
    xpQuarters = xpQuarters,
    pendingPosthumousXpQuarters = 0,
    kills = kills,
    deaths = deaths,
    netKills = kills - deaths,
    streak = streak,
    maxStreak = maxStreak,
    earnedBounty = earnedBounty,
    walletBeri = walletBeri,
    lifetimeEarnedBounty = lifetimeEarnedBounty,
    lifetimeMaxBounty = lifetimeMaxBounty,
    alive = alive,
    liveBountyValue = liveBountyValue,
    isRedName = alive and bounty_rules.is_red_name(streak) or false,
    hasTerminator = alive and (dto.hasTerminator == true) or false,
    volumeFactor = alive and bounty_rules.volume_scale(streak) or 1,
    axisScale = alive and bounty_rules.axis_scale(streak) or 1,
    achievedAt = achievedAt,
    achievedSeq = achievedSeq,
    enteredAtSeconds = now,
  }
  self._players[dto.accountKey] = entry
  self._onlineCount = self._onlineCount + 1
  invalidate(self)
  return { ok = true, accountKey = dto.accountKey, version = self._version }
end

function Leaderboard:leave_player(accountKey, options)
  local entry = self._players[accountKey]
  if not entry then
    return { ok = false, reason = "player_not_found" }
  end
  local opts = type(options) == "table" and options or {}
  local summary = {
    accountKey = entry.accountKey,
    playerId = entry.playerId,
    level = entry.level,
    xpQuarters = entry.xpQuarters,
    pendingPosthumousXpQuarters = entry.pendingPosthumousXpQuarters,
    walletBeri = entry.walletBeri,
    lifetimeEarnedBounty = entry.lifetimeEarnedBounty,
    lifetimeMaxBounty = entry.lifetimeMaxBounty,
  }
  self._players[accountKey] = nil
  self._onlineCount = self._onlineCount - 1
  if opts.purgeDeaths then
    for deathId, record in pairs(self._processedDeaths) do
      if record.killerAccountKey == accountKey or record.victimAccountKey == accountKey then
        self._processedDeaths[deathId] = nil
      end
    end
  end
  invalidate(self)
  return { ok = true, accountKey = accountKey, summary = summary, version = self._version }
end

local function valid_death_id(deathId)
  return type(deathId) == "string" and deathId ~= ""
end

local function update_achieved(self, entry, boardId, oldValue, newValue, nowSeconds)
  if oldValue ~= newValue then
    self._achievementSeq = self._achievementSeq + 1
    entry.achievedAt[boardId] = nowSeconds
    entry.achievedSeq[boardId] = self._achievementSeq
  end
end

local function apply_death_state(self, entry, nowSeconds)
  local oldNetKills = entry.netKills
  local oldLiveBounty = entry.liveBountyValue
  entry.alive = false
  entry.deaths = entry.deaths + 1
  entry.netKills = entry.kills - entry.deaths
  entry.streak = 0
  entry.isRedName = false
  entry.hasTerminator = false
  entry.volumeFactor = 1
  entry.axisScale = 1
  entry.liveBountyValue = nil
  update_achieved(self, entry, BOARDS.NET_KILLS, oldNetKills, entry.netKills, nowSeconds)
  update_achieved(self, entry, BOARDS.BOUNTY, oldLiveBounty, nil, nowSeconds)
end

local function apply_xp_quarters(entry, rawXpQuarters)
  if rawXpQuarters <= 0 then
    return 0
  end
  if entry.level >= growth.MAX_LEVEL then
    entry.xpQuarters = 0
    return 0
  end
  local granted = growth.grant_xp(
    { level = entry.level, xpQuarters = entry.xpQuarters, skills = {}, choices = {} },
    rawXpQuarters
  )
  if not granted.ok then
    return 0
  end
  local beforeTotal = growth.cumulative_xp_quarters({ level = entry.level, xpQuarters = entry.xpQuarters })
  local afterTotal = growth.cumulative_xp_quarters(granted.growth)
  entry.level = granted.growth.level
  entry.xpQuarters = granted.growth.xpQuarters
  return afterTotal - beforeTotal
end

local function push_broadcast(self, broadcasts, payload)
  self._broadcastSeq = self._broadcastSeq + 1
  payload.seq = self._broadcastSeq
  broadcasts[#broadcasts + 1] = payload
  self._broadcastQueue[#self._broadcastQueue + 1] = payload
end

function Leaderboard:record_kill(event)
  if type(event) ~= "table" or not valid_death_id(event.deathId) then
    return { ok = false, reason = "invalid_death_id" }
  end
  if self._processedDeaths[event.deathId] then
    return {
      ok = true,
      duplicate = true,
      reason = "death_already_processed",
      terminatorAwarded = false,
      terminatorAwardCount = 0,
      broadcasts = {},
    }
  end
  if event.killerAccountKey == event.victimAccountKey then
    return { ok = false, reason = "invalid_killer_equals_victim" }
  end
  local killer = self._players[event.killerAccountKey]
  local victim = self._players[event.victimAccountKey]
  if not killer or not victim then
    return { ok = false, reason = "player_not_found" }
  end
  if not victim.alive then
    return { ok = false, reason = "victim_already_dead" }
  end

  local now = tonumber(event.nowSeconds) or 0
  -- 致命结算先读目标当时的五榜称号、连杀与赏格，再更新击沉者。
  local beforeCache = ensure_cache(self)
  local frozenLevel = victim.level
  local frozenStreak = victim.streak
  local frozenBounty = bounty_rules.current_bounty(frozenLevel, frozenStreak)
  local victimLeaderBoards = copy_array(beforeCache.leaderBoardsByAccount[victim.accountKey])
  local victimLeaderTitles = {}
  for index = 1, #victimLeaderBoards do
    victimLeaderTitles[index] = TITLE_BY_BOARD[victimLeaderBoards[index]]
  end
  local victimHadLeaderTitle = #victimLeaderBoards > 0

  -- 1. 更新阵亡目标状态
  victim.lifetimeMaxBounty = math.max(victim.lifetimeMaxBounty, frozenBounty)
  apply_death_state(self, victim, now)

  -- 2. 更新击沉者状态
  local oldKills = killer.kills
  local oldNetKills = killer.netKills
  local oldEarned = killer.earnedBounty
  local oldMaxStreak = killer.maxStreak
  local oldLiveBounty = killer.liveBountyValue

  killer.kills = killer.kills + 1
  killer.netKills = killer.kills - killer.deaths
  if not event.deferCredit then
    killer.earnedBounty = killer.earnedBounty + frozenBounty
    killer.lifetimeEarnedBounty = killer.lifetimeEarnedBounty + frozenBounty
    killer.walletBeri = killer.walletBeri + frozenBounty
  end
  update_achieved(self, killer, BOARDS.KILLS, oldKills, killer.kills, now)
  update_achieved(self, killer, BOARDS.NET_KILLS, oldNetKills, killer.netKills, now)
  update_achieved(self, killer, BOARDS.REWARD, oldEarned, killer.earnedBounty, now)

  local rawXpQuarters = event.xpQuarters
  if rawXpQuarters == nil then
    rawXpQuarters = growth.level_info(frozenLevel).killXp * 4
  end
  local xpGrantedQuarters = 0
  local deferredXpQuarters = 0
  if killer.alive then
    xpGrantedQuarters = apply_xp_quarters(killer, rawXpQuarters)
  elseif rawXpQuarters > 0 then
    -- 阵亡后在途弹产生的经验挂起至复活惩罚后入账，避免被普通/立即复活清经验吞掉。
    killer.pendingPosthumousXpQuarters = killer.pendingPosthumousXpQuarters + rawXpQuarters
    deferredXpQuarters = rawXpQuarters
  end

  local terminatorAwarded = false
  local terminatorAwardCount = 0
  local killerNewBounty = killer.liveBountyValue
  local advancesStreak = killer.alive and event.sameVoyage ~= false
  if advancesStreak then
    killer.streak = killer.streak + 1
    if killer.streak > killer.maxStreak then
      killer.maxStreak = killer.streak
      update_achieved(self, killer, BOARDS.MAX_STREAK, oldMaxStreak, killer.maxStreak, now)
    end
    killerNewBounty = bounty_rules.current_bounty(killer.level, killer.streak)
    killer.liveBountyValue = killerNewBounty
    killer.lifetimeMaxBounty = math.max(killer.lifetimeMaxBounty, killerNewBounty)
    update_achieved(self, killer, BOARDS.BOUNTY, oldLiveBounty, killerNewBounty, now)

    killer.isRedName = bounty_rules.is_red_name(killer.streak)
    killer.volumeFactor = bounty_rules.volume_scale(killer.streak)
    killer.axisScale = bounty_rules.axis_scale(killer.streak)

    if victimHadLeaderTitle then
      killer.hasTerminator = true
      terminatorAwarded = true
      terminatorAwardCount = 1
    end
  end

  -- 3. 构造双广播队列：先终结广播，再击沉者新连杀广播。
  local broadcasts = {}
  if frozenStreak >= bounty_rules.RED_NAME_STREAK then
    push_broadcast(self, broadcasts, {
      type = bounty_rules.BROADCAST_TYPES.SHUTDOWN,
      priority = 1,
      deathId = event.deathId,
      killerAccountKey = killer.accountKey,
      killerPlayerId = killer.playerId,
      killerDisplayName = killer.displayName,
      killerColor = "green",
      victimAccountKey = victim.accountKey,
      victimPlayerId = victim.playerId,
      victimDisplayName = victim.displayName,
      victimColor = "red",
      endedStreak = frozenStreak,
      frozenBounty = frozenBounty,
      nowSeconds = now,
    })
  end
  if advancesStreak and killer.streak >= bounty_rules.RED_NAME_STREAK then
    local presentation = bounty_rules.streak_presentation(killer.streak)
    push_broadcast(self, broadcasts, {
      type = bounty_rules.BROADCAST_TYPES.STREAK,
      priority = 2,
      deathId = event.deathId,
      template = presentation.broadcastTemplate,
      prompt = presentation.prompt,
      killerAccountKey = killer.accountKey,
      killerPlayerId = killer.playerId,
      killerDisplayName = killer.displayName,
      streak = killer.streak,
      multiplier = presentation.multiplier,
      currentBounty = killerNewBounty,
      isGodlike = presentation.isGodlike,
      volumeFactor = presentation.volumeFactor,
      nowSeconds = now,
    })
  end

  local alreadyReceiptConfirmed = self._pendingReceipts[event.deathId] == true
  self._pendingReceipts[event.deathId] = nil
  self._processedDeaths[event.deathId] = {
    kind = "kill",
    killerAccountKey = killer.accountKey,
    victimAccountKey = victim.accountKey,
    frozenBounty = frozenBounty,
    receiptConfirmed = alreadyReceiptConfirmed,
  }
  invalidate(self)

  return {
    ok = true,
    duplicate = false,
    deathId = event.deathId,
    frozenVictim = {
      accountKey = victim.accountKey,
      playerId = victim.playerId,
      level = frozenLevel,
      streak = frozenStreak,
      bounty = frozenBounty,
      leaderBoards = victimLeaderBoards,
      leaderTitles = victimLeaderTitles,
    },
    reward = {
      beri = frozenBounty,
      xpQuarters = xpGrantedQuarters,
      deferredXpQuarters = deferredXpQuarters,
    },
    terminatorAwarded = terminatorAwarded,
    terminatorAwardCount = terminatorAwardCount,
    broadcasts = broadcasts,
    version = self._version,
  }
end

function Leaderboard:record_kill_receipt(event)
  if type(event) ~= "table" or not valid_death_id(event.deathId) then
    return { ok = false, reason = "invalid_death_id" }
  end
  local existing = self._processedDeaths[event.deathId]
  if not existing then
    if self._pendingReceipts[event.deathId] then
      return {
        ok = true,
        duplicate = true,
        reason = "receipt_already_processed",
        broadcasts = {},
      }
    end
    self._pendingReceipts[event.deathId] = true
    return {
      ok = true,
      duplicate = false,
      pending = true,
      deathId = event.deathId,
      broadcasts = {},
    }
  end
  if existing.receiptConfirmed then
    return {
      ok = true,
      duplicate = true,
      reason = "receipt_already_processed",
      broadcasts = {},
    }
  end
  existing.receiptConfirmed = true
  return {
    ok = true,
    duplicate = false,
    deathId = event.deathId,
    broadcasts = {},
  }
end

function Leaderboard:revive_player(event)
  if type(event) ~= "table" or not valid_account_key(event.accountKey) then
    return { ok = false, reason = "invalid_account_key" }
  end
  local entry = self._players[event.accountKey]
  if not entry then
    return { ok = false, reason = "player_not_found" }
  end
  if entry.alive then
    return { ok = false, reason = "player_not_dead" }
  end
  local mode = event.mode or "normal"
  if mode ~= "normal" and mode ~= "instant" and mode ~= "no_penalty" then
    return { ok = false, reason = "invalid_revive_mode" }
  end
  local nextLevel = entry.level
  if event.newLevel ~= nil then
    if not valid_level(event.newLevel) then
      return { ok = false, reason = "invalid_level" }
    end
    nextLevel = event.newLevel
  elseif mode ~= "no_penalty" and entry.level > 1 then
    nextLevel = entry.level - 1
  end
  local now = tonumber(event.nowSeconds) or 0
  entry.level = nextLevel
  if mode ~= "no_penalty" or entry.level >= growth.MAX_LEVEL then
    entry.xpQuarters = 0
  end
  local pendingXp = entry.pendingPosthumousXpQuarters or 0
  entry.pendingPosthumousXpQuarters = 0
  local appliedDeferredXpQuarters = apply_xp_quarters(entry, pendingXp)
  entry.alive = true
  entry.streak = 0
  entry.isRedName = false
  entry.hasTerminator = false
  entry.volumeFactor = 1
  entry.axisScale = 1
  local nextBounty = bounty_rules.current_bounty(entry.level, 0)
  local oldLiveBounty = entry.liveBountyValue
  entry.liveBountyValue = nextBounty
  entry.lifetimeMaxBounty = math.max(entry.lifetimeMaxBounty, nextBounty)
  update_achieved(self, entry, BOARDS.BOUNTY, oldLiveBounty, nextBounty, now)
  invalidate(self)
  return {
    ok = true,
    accountKey = entry.accountKey,
    mode = mode,
    level = entry.level,
    xpQuarters = entry.xpQuarters,
    appliedDeferredXpQuarters = appliedDeferredXpQuarters,
    currentBounty = nextBounty,
    version = self._version,
  }
end

function Leaderboard:drain_broadcasts()
  local drained = self._broadcastQueue
  self._broadcastQueue = {}
  return drained
end

function Leaderboard:peek_broadcasts()
  return copy_array(self._broadcastQueue)
end

function Leaderboard:record_self_death(event)
  if type(event) ~= "table" or not valid_death_id(event.deathId) then
    return { ok = false, reason = "invalid_death_id" }
  end
  if self._processedDeaths[event.deathId] then
    return {
      ok = true,
      duplicate = true,
      reason = "death_already_processed",
      broadcasts = {},
    }
  end
  local entry = self._players[event.accountKey]
  if not entry then
    return { ok = false, reason = "player_not_found" }
  end
  if not entry.alive then
    return { ok = false, reason = "player_already_dead" }
  end
  local now = tonumber(event.nowSeconds) or 0
  local frozenBounty = bounty_rules.current_bounty(entry.level, entry.streak)
  entry.lifetimeMaxBounty = math.max(entry.lifetimeMaxBounty, frozenBounty)
  apply_death_state(self, entry, now)
  self._pendingReceipts[event.deathId] = nil
  self._processedDeaths[event.deathId] = {
    kind = "self_death",
    victimAccountKey = entry.accountKey,
    receiptConfirmed = true,
  }
  invalidate(self)
  return {
    ok = true,
    duplicate = false,
    deathId = event.deathId,
    accountKey = entry.accountKey,
    broadcasts = {},
    version = self._version,
  }
end

function Leaderboard:set_player_level(accountKey, newLevel, nowSeconds)
  local entry = self._players[accountKey]
  if not entry then
    return { ok = false, reason = "player_not_found" }
  end
  if not valid_level(newLevel) then
    return { ok = false, reason = "invalid_level" }
  end
  local now = tonumber(nowSeconds) or 0
  if entry.level == newLevel then
    return { ok = true, changed = false, version = self._version }
  end
  entry.level = newLevel
  if newLevel >= growth.MAX_LEVEL then
    entry.xpQuarters = 0
  end
  if entry.alive then
    local oldLiveBounty = entry.liveBountyValue
    local nextBounty = bounty_rules.current_bounty(entry.level, entry.streak)
    entry.liveBountyValue = nextBounty
    entry.lifetimeMaxBounty = math.max(entry.lifetimeMaxBounty, nextBounty)
    update_achieved(self, entry, BOARDS.BOUNTY, oldLiveBounty, nextBounty, now)
  end
  invalidate(self)
  return { ok = true, changed = true, version = self._version }
end

-- 正式运行时以主档确认的本次入场到账总额为准，跨服补发只进历史统计。
function Leaderboard:confirm_earned_bounty(accountKey, amount, nowSeconds)
  local player = self._players[accountKey]
  if not player or amount <= player.earnedBounty then return end
  local delta = amount - player.earnedBounty
  update_achieved(self, player, BOARDS.REWARD, player.earnedBounty, amount, nowSeconds)
  player.earnedBounty = amount
  player.lifetimeEarnedBounty = player.lifetimeEarnedBounty + delta
  player.walletBeri = player.walletBeri + delta
  invalidate(self)
end

function Leaderboard:apply_wallet_delta(accountKey, deltaBeri)
  local entry = self._players[accountKey]
  if not entry then
    return { ok = false, reason = "player_not_found" }
  end
  if math.type(deltaBeri) ~= "integer" then
    return { ok = false, reason = "invalid_delta" }
  end
  local nextWallet = entry.walletBeri + deltaBeri
  if nextWallet < 0 then
    return { ok = false, reason = "insufficient_wallet" }
  end
  entry.walletBeri = nextWallet
  return { ok = true, walletBeri = entry.walletBeri }
end

function Leaderboard:get_board(boardId)
  if TITLE_BY_BOARD[boardId] == nil then
    error("未知榜单标识：" .. tostring(boardId))
  end
  local cache = ensure_cache(self)
  local sorted = cache.orderedByBoard[boardId]
  local rows = {}
  for rank, entry in ipairs(sorted) do
    rows[rank] = build_row(entry, rank, boardId, cache)
  end
  return rows
end

function Leaderboard:get_top_bounty(limit)
  local rows = self:get_board(BOARDS.BOUNTY)
  local maxRows = math.max(0, math.floor(tonumber(limit) or 5))
  local out = {}
  local count = math.min(#rows, maxRows)
  for index = 1, count do
    out[index] = rows[index]
  end
  return out
end

function Leaderboard:get_panel_view(viewerAccountKey, boardId)
  local rows = self:get_board(boardId)
  local others = {}
  local selfRow
  for index = 1, #rows do
    local row = rows[index]
    if row.accountKey == viewerAccountKey then
      selfRow = row
    else
      others[#others + 1] = row
    end
  end
  return {
    boardId = boardId,
    rows = others,
    selfRow = selfRow,
    version = self._version,
  }
end

function Leaderboard:get_leaders()
  local cache = ensure_cache(self)
  local copy = {}
  for _, boardId in ipairs(BOARD_ORDER) do
    local leader = cache.leaders[boardId]
    if leader then
      copy[boardId] = {
        accountKey = leader.accountKey,
        playerId = leader.playerId,
        title = leader.title,
        score = leader.score,
      }
    end
  end
  return copy
end

function Leaderboard:get_player_snapshot(accountKey)
  local entry = self._players[accountKey]
  if not entry then
    return nil
  end
  local cache = ensure_cache(self)
  local ranks = {}
  for _, boardId in ipairs(BOARD_ORDER) do
    ranks[boardId] = cache.ranksByAccount[accountKey][boardId]
  end
  local row = build_row(entry, ranks[BOARDS.BOUNTY], BOARDS.BOUNTY, cache)
  row.ranks = ranks
  row.walletBeri = entry.walletBeri
  row.xpQuarters = entry.xpQuarters
  row.lifetimeEarnedBounty = entry.lifetimeEarnedBounty
  row.lifetimeMaxBounty = entry.lifetimeMaxBounty
  return row
end

return live_leaderboard
