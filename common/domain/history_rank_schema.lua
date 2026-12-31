-- M3 历史三榜（历史最大赏格、累计净击杀、累计赏金）共享数据结构、数值边界与口径投影。
-- 纯 Lua 零引擎依赖，双端均可 require。

local MAX_SAFE_INTEGER = 9007199254740991
local MAX_ARCHIVE_VALUE = 2147483647
local MIN_NET_KILLS = -1073741824
local MAX_NET_KILLS = 1073741823
local RANK_KEY_MAX_BYTES = 128

---@enum HistoryBoardId
local BOARD_IDS = {
  MAX_BOUNTY = "max_bounty",
  NET_KILLS = "net_kills",
  TOTAL_BOUNTY = "total_bounty",
}

local BOARD_ORDER = {
  BOARD_IDS.MAX_BOUNTY,
  BOARD_IDS.NET_KILLS,
  BOARD_IDS.TOTAL_BOUNTY,
}

---@enum HistoryUpdateMode
local UPDATE_MODE = {
  HIGH_WATERMARK = "high_watermark",
  LATEST_BY_REVISION = "latest_by_revision",
}

---@enum HistoryBountySource
local BOUNTY_SOURCE = {
  KILL = "kill",
  CHEST = "chest",
  PURCHASE = "purchase",
  RECHARGE = "recharge",
  SPEND = "spend",
}

-- 对应 EggyAPI RankService:GetEmbedRankListAsync 文档列出的平台内嵌榜最大延迟（约 10 分钟）。
local EMBED_RANK_MAX_DELAY_SECONDS = 600

---@class HistoryBoardSpec
---@field id string
---@field displayName string
---@field archiveName string
---@field updateMode string
---@field allowNegative boolean
---@field grantsRealtimeTitle boolean

---@type table<string, HistoryBoardSpec>
local BOARD_SPECS = {
  [BOARD_IDS.MAX_BOUNTY] = {
    id = BOARD_IDS.MAX_BOUNTY,
    displayName = "历史最大赏格",
    archiveName = BOARD_IDS.MAX_BOUNTY,
    updateMode = UPDATE_MODE.HIGH_WATERMARK,
    allowNegative = false,
    grantsRealtimeTitle = false,
  },
  [BOARD_IDS.NET_KILLS] = {
    id = BOARD_IDS.NET_KILLS,
    displayName = "累计净击杀",
    archiveName = BOARD_IDS.NET_KILLS,
    updateMode = UPDATE_MODE.LATEST_BY_REVISION,
    allowNegative = true,
    grantsRealtimeTitle = false,
  },
  [BOARD_IDS.TOTAL_BOUNTY] = {
    id = BOARD_IDS.TOTAL_BOUNTY,
    displayName = "累计赏金",
    archiveName = BOARD_IDS.TOTAL_BOUNTY,
    updateMode = UPDATE_MODE.HIGH_WATERMARK,
    allowNegative = false,
    grantsRealtimeTitle = false,
  },
}

---@class HistoryStats
---@field revision integer
---@field totalKills integer
---@field totalDeaths integer
---@field netKills integer
---@field maxBounty integer
---@field totalBounty integer
---@field dirtyBoards table<string, boolean>
---@field boardRevisions table<string, integer>
---@field syncedRevisions table<string, integer>

local history_rank_schema = {
  MAX_SAFE_INTEGER = MAX_SAFE_INTEGER,
  MAX_ARCHIVE_VALUE = MAX_ARCHIVE_VALUE,
  RANK_KEY_MAX_BYTES = RANK_KEY_MAX_BYTES,
  EMBED_RANK_LIMIT = 100,
  BOARD_IDS = BOARD_IDS,
  BOARD_ORDER = BOARD_ORDER,
  UPDATE_MODE = UPDATE_MODE,
  BOUNTY_SOURCE = BOUNTY_SOURCE,
  BOARD_SPECS = BOARD_SPECS,

  EMBED_RANK_MAX_DELAY_SECONDS = EMBED_RANK_MAX_DELAY_SECONDS,

  BATCH_INTERVAL_SECONDS = 60,
  TARGET_WRITES_PER_MINUTE = 300,
  SCENE_WRITE_LIMIT_PER_MINUTE = 530,
}

---@param value any
---@return boolean
function history_rank_schema.is_valid_integer(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
    and math.abs(value) <= MAX_SAFE_INTEGER
    and value == math.floor(value)
end

---@param boardId any
---@return boolean
function history_rank_schema.is_valid_board_id(boardId)
  return type(boardId) == "string" and BOARD_SPECS[boardId] ~= nil
end

---@param boardId string
---@return HistoryBoardSpec?
function history_rank_schema.get_board_spec(boardId)
  local spec = BOARD_SPECS[boardId]
  if not spec then
    return nil
  end
  return {
    id = spec.id,
    displayName = spec.displayName,
    archiveName = spec.archiveName,
    updateMode = spec.updateMode,
    allowNegative = spec.allowNegative,
    grantsRealtimeTitle = spec.grantsRealtimeTitle,
  }
end

---@param boardId any
---@param value any
---@return boolean, string?
function history_rank_schema.validate_board_value(boardId, value)
  local spec = type(boardId) == "string" and BOARD_SPECS[boardId] or nil
  if not spec then
    return false, "unknown_board"
  end
  if not history_rank_schema.is_valid_integer(value) then
    return false, "non_integer_value"
  end
  if spec.id == BOARD_IDS.NET_KILLS then
    if value < MIN_NET_KILLS or value > MAX_NET_KILLS then
      return false, "out_of_range"
    end
    return true, nil
  end
  if value < 0 then
    return false, "negative_not_allowed"
  end
  if value > MAX_ARCHIVE_VALUE then
    return false, "out_of_range"
  end
  return true, nil
end

---@param boardId string
---@param value any
---@return integer?
function history_rank_schema.encode_board_value(boardId, value)
  local valid = history_rank_schema.validate_board_value(boardId, value)
  if not valid then
    return nil
  end
  return math.floor(value)
end

history_rank_schema.decode_board_value = history_rank_schema.encode_board_value

local function valid_rank_key(value)
  return type(value) == "string"
    and #value > 0
    and #value <= RANK_KEY_MAX_BYTES
    and not value:find("[%z\1-\31\127]")
end

function history_rank_schema.is_valid_rank_key(value)
  return valid_rank_key(value)
end

---@param value any
---@return boolean
function history_rank_schema.is_valid_display_name(value)
  return valid_rank_key(value)
end

local function valid_rank_sequence(rows)
  local size = 0
  for index in pairs(rows) do
    if type(index) ~= "number" or index < 1 or index > #rows or index ~= math.floor(index) then
      return false
    end
    size = size + 1
  end
  return size == #rows
end

---将 RankService 内嵌榜行归一化为内部行（桥接层下发前转 rank_key）；任何非法结构整体拒绝，避免脏榜覆盖展示。
---@param boardId string
---@param rows any
---@param limit? integer
---@return table[]?, string?
function history_rank_schema.normalize_embed_rank_rows(boardId, rows, limit)
  if not history_rank_schema.is_valid_board_id(boardId) then
    return nil, "unknown_board"
  end
  if type(rows) ~= "table" then
    return nil, "invalid_rank_rows"
  end
  if not valid_rank_sequence(rows) then
    return nil, "invalid_rank_rows"
  end
  local maxRows = type(limit) == "number" and limit >= 0 and math.floor(limit)
    or history_rank_schema.EMBED_RANK_LIMIT
  local normalized = {}
  for index = 1, #rows do
    if index > maxRows then
      break
    end
    local row = rows[index]
    if type(row) ~= "table"
      or not valid_rank_key(row.rank_key)
      or not history_rank_schema.is_valid_integer(row.ranking)
      or row.ranking ~= index
      or not history_rank_schema.is_valid_integer(row.score) then
      return nil, "invalid_rank_row"
    end
    local decoded = history_rank_schema.decode_board_value(boardId, row.score)
    if decoded == nil then
      return nil, "invalid_rank_score"
    end
    normalized[index] = {
      rank = index,
      rankKey = row.rank_key,
      value = decoded,
    }
  end
  return normalized, nil
end

---@param initial? table
---@return HistoryStats
function history_rank_schema.new_history_stats(initial)
  local src = type(initial) == "table" and initial or {}
  local totalKills = history_rank_schema.is_valid_integer(src.totalKills) and src.totalKills >= 0 and math.floor(src.totalKills) or 0
  local totalDeaths = history_rank_schema.is_valid_integer(src.totalDeaths) and src.totalDeaths >= 0 and math.floor(src.totalDeaths) or 0
  local maxBounty = history_rank_schema.is_valid_integer(src.maxBounty) and src.maxBounty >= 0 and math.floor(src.maxBounty) or 0
  local totalBounty = history_rank_schema.is_valid_integer(src.totalBounty) and src.totalBounty >= 0 and math.floor(src.totalBounty) or 0
  local revision = history_rank_schema.is_valid_integer(src.revision) and src.revision >= 0 and math.floor(src.revision) or 0

  local dirtyBoards = {}
  if type(src.dirtyBoards) == "table" then
    for _, boardId in ipairs(BOARD_ORDER) do
      if src.dirtyBoards[boardId] == true then
        dirtyBoards[boardId] = true
      end
    end
  end

  local boardRevisions = {
    [BOARD_IDS.MAX_BOUNTY] = 0,
    [BOARD_IDS.NET_KILLS] = 0,
    [BOARD_IDS.TOTAL_BOUNTY] = 0,
  }
  if type(src.boardRevisions) == "table" then
    for _, boardId in ipairs(BOARD_ORDER) do
      local rev = src.boardRevisions[boardId]
      if history_rank_schema.is_valid_integer(rev) and rev >= 0 then
        boardRevisions[boardId] = math.floor(rev)
      end
    end
  end

  local syncedRevisions = {
    [BOARD_IDS.MAX_BOUNTY] = 0,
    [BOARD_IDS.NET_KILLS] = 0,
    [BOARD_IDS.TOTAL_BOUNTY] = 0,
  }
  if type(src.syncedRevisions) == "table" then
    for _, boardId in ipairs(BOARD_ORDER) do
      local rev = src.syncedRevisions[boardId]
      if history_rank_schema.is_valid_integer(rev) and rev >= 0 then
        syncedRevisions[boardId] = math.floor(rev)
      end
    end
  end

  return {
    revision = revision,
    totalKills = totalKills,
    totalDeaths = totalDeaths,
    netKills = totalKills - totalDeaths,
    maxBounty = maxBounty,
    totalBounty = totalBounty,
    dirtyBoards = dirtyBoards,
    boardRevisions = boardRevisions,
    syncedRevisions = syncedRevisions,
  }
end

---@param stats HistoryStats
---@return HistoryStats
function history_rank_schema.clone_history_stats(stats)
  assert(type(stats) == "table", "stats must be a table")
  return history_rank_schema.new_history_stats(stats)
end

---@param stats HistoryStats
---@param bountyValue number
---@return table
function history_rank_schema.observe_bounty(stats, bountyValue)
  assert(type(stats) == "table", "stats must be a table")
  local valid, err = history_rank_schema.validate_board_value(BOARD_IDS.MAX_BOUNTY, bountyValue)
  if not valid then
    return { changed = false, reason = err, revision = stats.revision, maxBounty = stats.maxBounty }
  end
  local intValue = math.floor(bountyValue)
  if intValue <= stats.maxBounty then
    return { changed = false, reason = "not_higher", revision = stats.revision, maxBounty = stats.maxBounty }
  end
  stats.maxBounty = intValue
  stats.revision = stats.revision + 1
  stats.dirtyBoards[BOARD_IDS.MAX_BOUNTY] = true
  stats.boardRevisions[BOARD_IDS.MAX_BOUNTY] = stats.revision
  return { changed = true, revision = stats.revision, maxBounty = stats.maxBounty }
end

---@param stats HistoryStats
---@param amount number
---@param source? string
---@return table
function history_rank_schema.record_kill_bounty(stats, amount, source)
  assert(type(stats) == "table", "stats must be a table")
  local effectiveSource = source or BOUNTY_SOURCE.KILL
  if effectiveSource ~= BOUNTY_SOURCE.KILL then
    return {
      changed = false,
      reason = "non_kill_bounty_source",
      revision = stats.revision,
      totalBounty = stats.totalBounty,
    }
  end
  if not history_rank_schema.is_valid_integer(amount) or amount <= 0 then
    return {
      changed = false,
      reason = "invalid_bounty_delta",
      revision = stats.revision,
      totalBounty = stats.totalBounty,
    }
  end
  local nextTotal = stats.totalBounty + math.floor(amount)
  if not history_rank_schema.is_valid_integer(nextTotal) then
    return {
      changed = false,
      reason = "bounty_overflow",
      revision = stats.revision,
      totalBounty = stats.totalBounty,
    }
  end
  stats.totalBounty = nextTotal
  stats.revision = stats.revision + 1
  stats.dirtyBoards[BOARD_IDS.TOTAL_BOUNTY] = true
  stats.boardRevisions[BOARD_IDS.TOTAL_BOUNTY] = stats.revision
  return { changed = true, revision = stats.revision, totalBounty = stats.totalBounty }
end

---@param stats HistoryStats
---@param count? number
---@return table
function history_rank_schema.record_kill(stats, count)
  assert(type(stats) == "table", "stats must be a table")
  local delta = count == nil and 1 or count
  if not history_rank_schema.is_valid_integer(delta) or delta <= 0 then
    return { changed = false, reason = "invalid_kill_delta", revision = stats.revision, netKills = stats.netKills }
  end
  stats.totalKills = stats.totalKills + math.floor(delta)
  stats.netKills = stats.totalKills - stats.totalDeaths
  stats.revision = stats.revision + 1
  stats.dirtyBoards[BOARD_IDS.NET_KILLS] = true
  stats.boardRevisions[BOARD_IDS.NET_KILLS] = stats.revision
  return {
    changed = true,
    revision = stats.revision,
    totalKills = stats.totalKills,
    netKills = stats.netKills,
  }
end

---@param stats HistoryStats
---@param count? number
---@return table
function history_rank_schema.record_death(stats, count)
  assert(type(stats) == "table", "stats must be a table")
  local delta = count == nil and 1 or count
  if not history_rank_schema.is_valid_integer(delta) or delta <= 0 then
    return { changed = false, reason = "invalid_death_delta", revision = stats.revision, netKills = stats.netKills }
  end
  stats.totalDeaths = stats.totalDeaths + math.floor(delta)
  stats.netKills = stats.totalKills - stats.totalDeaths
  stats.revision = stats.revision + 1
  stats.dirtyBoards[BOARD_IDS.NET_KILLS] = true
  stats.boardRevisions[BOARD_IDS.NET_KILLS] = stats.revision
  return {
    changed = true,
    revision = stats.revision,
    totalDeaths = stats.totalDeaths,
    netKills = stats.netKills,
  }
end

---@param stats HistoryStats
---@return table<string, integer>
function history_rank_schema.extract_board_values(stats)
  assert(type(stats) == "table", "stats must be a table")
  local totalKills = math.floor(tonumber(stats.totalKills) or 0)
  local totalDeaths = math.floor(tonumber(stats.totalDeaths) or 0)
  local netKills = history_rank_schema.is_valid_integer(stats.netKills)
    and math.floor(stats.netKills)
    or (totalKills - totalDeaths)
  return {
    [BOARD_IDS.MAX_BOUNTY] = math.floor(tonumber(stats.maxBounty) or 0),
    [BOARD_IDS.NET_KILLS] = netKills,
    [BOARD_IDS.TOTAL_BOUNTY] = math.floor(tonumber(stats.totalBounty) or 0),
  }
end

return history_rank_schema
