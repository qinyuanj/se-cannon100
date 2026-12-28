-- 服务端历史三榜有序存储同步状态机、UpdateAsync 元数据修订号防旧写守卫与 60 秒错峰合批节流器。
-- 不变式：仅接收主档已落盘的战绩快照；UpdateAsync 回调只做纯计算并保证写入值为合法整数；
-- 历史最大赏格与累计赏金仅取新高，累计净击杀按修订号允许下降；单次写失败不阻断战斗并保留脏标记待补更。
local history_schema = require("common.domain.history_rank_schema")

local history_rank_sync = {}
local SyncMethods = {}
SyncMethods.__index = SyncMethods

local function is_non_empty_string(value)
  return type(value) == "string" and #value > 0
end

local function is_finite_number(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
end

local function has_any_dirty_board(dirtyBoards)
  for _, boardId in ipairs(history_schema.BOARD_ORDER) do
    if dirtyBoards[boardId] == true then
      return true
    end
  end
  return false
end

local function align_next_slot(nowSeconds, offsetSeconds, intervalSeconds)
  local base = math.floor(nowSeconds / intervalSeconds) * intervalSeconds + offsetSeconds
  while base <= nowSeconds do
    base = base + intervalSeconds
  end
  return base
end

---OrderedDataStore:UpdateAsync 变换回调内核（纯计算，无副作用）。
---@param boardId string
---@param currentValue any
---@param currentKeyInfo any
---@param incoming table
---@return integer?, table?, table
function history_rank_sync.compute_ordered_update(boardId, currentValue, currentKeyInfo, incoming)
  local spec = history_schema.get_board_spec(boardId)
  if not spec then
    return nil, nil, {
      status = "rejected",
      reason = "unknown_board",
      boardId = boardId,
    }
  end
  if type(incoming) ~= "table" then
    return nil, nil, {
      status = "rejected",
      reason = "invalid_incoming",
      boardId = boardId,
    }
  end

  local incomingRevision = incoming.revision
  if not history_schema.is_valid_integer(incomingRevision) or incomingRevision < 1 then
    return nil, nil, {
      status = "rejected",
      reason = "invalid_revision",
      boardId = boardId,
      incomingRevision = incomingRevision,
    }
  end
  local revisionInt = math.floor(incomingRevision)

  local validValue, valueErr = history_schema.validate_board_value(boardId, incoming.value)
  if not validValue then
    return nil, nil, {
      status = "rejected",
      reason = valueErr,
      boardId = boardId,
      incomingValue = incoming.value,
      incomingRevision = revisionInt,
    }
  end
  local valueInt = math.floor(incoming.value)

  local currentRevision = history_schema.parse_meta_revision(currentKeyInfo)
  if currentRevision ~= nil and revisionInt <= currentRevision then
    return nil, nil, {
      status = "rejected",
      reason = "stale_revision",
      boardId = boardId,
      currentRevision = currentRevision,
      incomingRevision = revisionInt,
      currentValue = currentValue,
      incomingValue = valueInt,
    }
  end

  if spec.updateMode == history_schema.UPDATE_MODE.HIGH_WATERMARK then
    if history_schema.is_valid_integer(currentValue) and valueInt <= currentValue then
      return nil, nil, {
        status = "skipped_not_higher",
        reason = "not_higher_than_current",
        boardId = boardId,
        currentValue = math.floor(currentValue),
        incomingValue = valueInt,
        currentRevision = currentRevision,
        incomingRevision = revisionInt,
      }
    end
  end

  local metas = history_schema.build_write_metadata(revisionInt, boardId, incoming.accountKey)
  local setOptions
  if type(incoming.buildSetOptions) == "function" then
    setOptions = incoming.buildSetOptions(metas)
  else
    setOptions = { Metas = metas }
  end

  return valueInt, setOptions, {
    status = "accepted",
    boardId = boardId,
    value = valueInt,
    revision = revisionInt,
    previousValue = currentValue,
    previousRevision = currentRevision,
  }
end

---为账号计算确定性错峰偏移秒数（范围 [0, batchIntervalSeconds - 1]），不依赖随机种子或无序遍历。
---@param accountKey string
---@param batchIntervalSeconds? number
---@return integer
function history_rank_sync.compute_stagger_offset(accountKey, batchIntervalSeconds)
  assert(is_non_empty_string(accountKey), "accountKey must be a non-empty string")
  local interval = is_finite_number(batchIntervalSeconds) and batchIntervalSeconds >= 1
    and math.floor(batchIntervalSeconds)
    or history_schema.BATCH_INTERVAL_SECONDS
  local hash = 2166136261
  for index = 1, #accountKey do
    hash = ((hash * 33) + string.byte(accountKey, index)) % 2147483647
  end
  return hash % interval
end

local function prune_write_window(self, nowSeconds)
  local kept = {}
  local cutoff = nowSeconds - self.writeWindowSeconds
  for index = 1, #self.writeTimestamps do
    local ts = self.writeTimestamps[index]
    if ts > cutoff then
      kept[#kept + 1] = ts
    end
  end
  self.writeTimestamps = kept
  return #kept
end

local function ensure_account(self, accountKey, nowSeconds, opts)
  local existing = self.accounts[accountKey]
  if existing then
    if type(opts) == "table" and is_finite_number(opts.staggerOffsetSeconds) then
      local offset = math.floor(opts.staggerOffsetSeconds) % self.batchIntervalSeconds
      existing.staggerOffsetSeconds = offset
      existing.nextFlushAtSeconds = nowSeconds + offset
    end
    existing.online = true
    return existing
  end

  local offset
  local nextFlushAt
  if type(opts) == "table" and is_finite_number(opts.staggerOffsetSeconds) then
    offset = math.floor(opts.staggerOffsetSeconds) % self.batchIntervalSeconds
    nextFlushAt = nowSeconds + offset
  else
    offset = history_rank_sync.compute_stagger_offset(accountKey, self.batchIntervalSeconds)
    nextFlushAt = align_next_slot(nowSeconds, offset, self.batchIntervalSeconds)
  end

  local account = {
    accountKey = accountKey,
    online = true,
    staggerOffsetSeconds = offset,
    nextFlushAtSeconds = nextFlushAt,
    latestRevision = 0,
    latestValues = {
      [history_schema.BOARD_IDS.MAX_BOUNTY] = 0,
      [history_schema.BOARD_IDS.NET_KILLS] = 0,
      [history_schema.BOARD_IDS.TOTAL_BOUNTY] = 0,
    },
    boardRevisions = {
      [history_schema.BOARD_IDS.MAX_BOUNTY] = 0,
      [history_schema.BOARD_IDS.NET_KILLS] = 0,
      [history_schema.BOARD_IDS.TOTAL_BOUNTY] = 0,
    },
    dirtyBoards = {},
    syncedRevisions = {
      [history_schema.BOARD_IDS.MAX_BOUNTY] = 0,
      [history_schema.BOARD_IDS.NET_KILLS] = 0,
      [history_schema.BOARD_IDS.TOTAL_BOUNTY] = 0,
    },
    lastErrorByBoard = {},
    failedAttempts = 0,
  }
  self.accounts[accountKey] = account
  return account
end

local function flush_account_boards(self, account, nowSeconds, summary)
  local remainingDirty = false
  for _, boardId in ipairs(history_schema.BOARD_ORDER) do
    if account.dirtyBoards[boardId] == true then
      local inWindow = prune_write_window(self, nowSeconds)
      if inWindow >= self.maxWritesPerMinute then
        summary.deferredByBudget = summary.deferredByBudget + 1
        self.metrics.totalDeferredByBudget = self.metrics.totalDeferredByBudget + 1
        remainingDirty = true
      else
        local adapter = self.stores[boardId]
        local boardRev = account.boardRevisions[boardId] or 0
        local targetRevision = boardRev > 0 and boardRev or account.latestRevision
        local targetValue = account.latestValues[boardId]
        local lastDecision = nil

        self.writeTimestamps[#self.writeTimestamps + 1] = nowSeconds
        self.metrics.totalWrites = self.metrics.totalWrites + 1
        summary.attempted = summary.attempted + 1

        local ok, resultOrErr = pcall(adapter.update, account.accountKey, function(currentValue, currentKeyInfo)
          local nextVal, setOpts, decision = history_rank_sync.compute_ordered_update(
            boardId,
            currentValue,
            currentKeyInfo,
            {
              accountKey = account.accountKey,
              value = targetValue,
              revision = targetRevision,
              buildSetOptions = adapter.buildSetOptions,
            }
          )
          lastDecision = decision
          return nextVal, setOpts
        end)

        if not ok then
          account.failedAttempts = account.failedAttempts + 1
          account.lastErrorByBoard[boardId] = tostring(resultOrErr)
          self.metrics.totalFailed = self.metrics.totalFailed + 1
          summary.failed = summary.failed + 1
          remainingDirty = true
        else
          account.lastErrorByBoard[boardId] = nil
          local status = lastDecision and lastDecision.status or "accepted"
          local currentBoardRev = account.boardRevisions[boardId] or 0
          local effectiveCurrentRev = currentBoardRev > 0 and currentBoardRev or account.latestRevision
          if status == "accepted" then
            summary.succeeded = summary.succeeded + 1
            self.metrics.totalSucceeded = self.metrics.totalSucceeded + 1
            if targetRevision > account.syncedRevisions[boardId] then
              account.syncedRevisions[boardId] = targetRevision
            end
            if effectiveCurrentRev <= targetRevision then
              account.dirtyBoards[boardId] = nil
            else
              remainingDirty = true
            end
          elseif status == "skipped_not_higher" then
            summary.skipped = summary.skipped + 1
            self.metrics.totalSkipped = self.metrics.totalSkipped + 1
            if targetRevision > account.syncedRevisions[boardId] then
              account.syncedRevisions[boardId] = targetRevision
            end
            if effectiveCurrentRev <= targetRevision then
              account.dirtyBoards[boardId] = nil
            else
              remainingDirty = true
            end
          elseif status == "rejected" and lastDecision and lastDecision.reason == "stale_revision" then
            summary.rejectedStale = summary.rejectedStale + 1
            self.metrics.totalRejectedStale = self.metrics.totalRejectedStale + 1
            local remoteRev = lastDecision.currentRevision or targetRevision
            if remoteRev > account.syncedRevisions[boardId] then
              account.syncedRevisions[boardId] = remoteRev
            end
            if effectiveCurrentRev <= remoteRev then
              account.dirtyBoards[boardId] = nil
            else
              remainingDirty = true
            end
          else
            account.failedAttempts = account.failedAttempts + 1
            account.lastErrorByBoard[boardId] = lastDecision and lastDecision.reason or "update_rejected"
            self.metrics.totalFailed = self.metrics.totalFailed + 1
            summary.failed = summary.failed + 1
            remainingDirty = true
          end
        end
      end
    end
  end
  return not remainingDirty
end

---@param config table
---@return table
function history_rank_sync.new(config)
  assert(type(config) == "table", "config must be a table")
  assert(type(config.stores) == "table", "config.stores must be a table")
  for _, boardId in ipairs(history_schema.BOARD_ORDER) do
    local store = config.stores[boardId]
    assert(
      type(store) == "table" and type(store.update) == "function",
      "missing ordered store adapter for " .. boardId
    )
  end

  local batchInterval = is_finite_number(config.batchIntervalSeconds) and config.batchIntervalSeconds >= 1
    and math.floor(config.batchIntervalSeconds)
    or history_schema.BATCH_INTERVAL_SECONDS
  local writeWindow = is_finite_number(config.writeWindowSeconds) and config.writeWindowSeconds >= 1
    and math.floor(config.writeWindowSeconds)
    or history_schema.BATCH_INTERVAL_SECONDS
  local maxWrites = is_finite_number(config.maxWritesPerMinute) and config.maxWritesPerMinute >= 1
    and math.floor(config.maxWritesPerMinute)
    or history_schema.TARGET_WRITES_PER_MINUTE
  assert(
    maxWrites <= history_schema.SCENE_WRITE_LIMIT_PER_MINUTE,
    "maxWritesPerMinute must not exceed scene limit 530"
  )

  local instance = {
    stores = {
      [history_schema.BOARD_IDS.MAX_BOUNTY] = config.stores[history_schema.BOARD_IDS.MAX_BOUNTY],
      [history_schema.BOARD_IDS.NET_KILLS] = config.stores[history_schema.BOARD_IDS.NET_KILLS],
      [history_schema.BOARD_IDS.TOTAL_BOUNTY] = config.stores[history_schema.BOARD_IDS.TOTAL_BOUNTY],
    },
    batchIntervalSeconds = batchInterval,
    writeWindowSeconds = writeWindow,
    maxWritesPerMinute = maxWrites,
    accounts = {},
    writeTimestamps = {},
    metrics = {
      totalWrites = 0,
      totalSucceeded = 0,
      totalSkipped = 0,
      totalRejectedStale = 0,
      totalFailed = 0,
      totalDeferredByBudget = 0,
    },
  }
  return setmetatable(instance, SyncMethods)
end

---@param accountKey string
---@param nowSeconds number
---@param opts? table
---@return table
function SyncMethods:register_account(accountKey, nowSeconds, opts)
  assert(is_non_empty_string(accountKey), "accountKey required")
  assert(is_finite_number(nowSeconds), "nowSeconds must be a finite number")
  local account = ensure_account(self, accountKey, nowSeconds, opts)
  return {
    accountKey = account.accountKey,
    staggerOffsetSeconds = account.staggerOffsetSeconds,
    nextFlushAtSeconds = account.nextFlushAtSeconds,
  }
end

---记录已落盘的主档战绩快照，按修订号合并同一账号的中间变化。
---@param accountKey string
---@param historyStats table
---@param nowSeconds number
---@return boolean
function SyncMethods:record_committed_profile(accountKey, historyStats, nowSeconds)
  assert(is_non_empty_string(accountKey), "accountKey required")
  assert(type(historyStats) == "table", "historyStats must be a table")
  assert(is_finite_number(nowSeconds), "nowSeconds must be a finite number")

  local normalized = history_schema.new_history_stats(historyStats)
  local account = ensure_account(self, accountKey, nowSeconds)
  if normalized.revision < account.latestRevision then
    return false
  end

  local values = history_schema.extract_board_values(normalized)
  account.latestRevision = normalized.revision
  for _, boardId in ipairs(history_schema.BOARD_ORDER) do
    local remoteSynced = normalized.syncedRevisions[boardId] or 0
    if remoteSynced > account.syncedRevisions[boardId] then
      account.syncedRevisions[boardId] = remoteSynced
    end
    account.latestValues[boardId] = values[boardId]
    local boardRev = normalized.boardRevisions[boardId]
    local effectiveRev = (boardRev and boardRev > 0) and boardRev or normalized.revision
    if effectiveRev > account.boardRevisions[boardId] then
      account.boardRevisions[boardId] = effectiveRev
    end
    if normalized.dirtyBoards[boardId] == true and account.boardRevisions[boardId] > account.syncedRevisions[boardId] then
      account.dirtyBoards[boardId] = true
    end
  end
  return true
end

---@param nowSeconds number
---@return table
function SyncMethods:tick(nowSeconds)
  assert(is_finite_number(nowSeconds), "nowSeconds must be a finite number")
  prune_write_window(self, nowSeconds)

  local dueAccounts = {}
  for _, account in pairs(self.accounts) do
    if has_any_dirty_board(account.dirtyBoards) and nowSeconds >= account.nextFlushAtSeconds then
      dueAccounts[#dueAccounts + 1] = account
    end
  end
  table.sort(dueAccounts, function(a, b)
    if a.nextFlushAtSeconds ~= b.nextFlushAtSeconds then
      return a.nextFlushAtSeconds < b.nextFlushAtSeconds
    end
    return a.accountKey < b.accountKey
  end)

  local summary = {
    attempted = 0,
    succeeded = 0,
    skipped = 0,
    rejectedStale = 0,
    failed = 0,
    deferredByBudget = 0,
    writesInWindow = #self.writeTimestamps,
  }

  for index = 1, #dueAccounts do
    local account = dueAccounts[index]
    local allClean = flush_account_boards(self, account, nowSeconds, summary)
    if allClean then
      account.nextFlushAtSeconds = align_next_slot(
        nowSeconds,
        account.staggerOffsetSeconds,
        self.batchIntervalSeconds
      )
    end
  end

  summary.writesInWindow = prune_write_window(self, nowSeconds)
  return summary
end

local function clone_flat_map(src)
  local copy = {}
  for key, value in pairs(src) do
    copy[key] = value
  end
  return copy
end

---玩家离场时按最新主档尝试补更脏榜，返回剩余脏标记供主档持久保存。
---@param accountKey string
---@param latestHistoryStats? table
---@param nowSeconds number
---@return table
function SyncMethods:on_player_leave(accountKey, latestHistoryStats, nowSeconds)
  assert(is_non_empty_string(accountKey), "accountKey required")
  assert(is_finite_number(nowSeconds), "nowSeconds must be a finite number")

  if type(latestHistoryStats) == "table" then
    self:record_committed_profile(accountKey, latestHistoryStats, nowSeconds)
  end
  local account = self.accounts[accountKey]
  if not account then
    return {
      attempted = 0,
      succeeded = 0,
      skipped = 0,
      rejectedStale = 0,
      failed = 0,
      deferredByBudget = 0,
      hasPendingDirty = false,
      dirtyBoards = {},
      syncedRevisions = {
        [history_schema.BOARD_IDS.MAX_BOUNTY] = 0,
        [history_schema.BOARD_IDS.NET_KILLS] = 0,
        [history_schema.BOARD_IDS.TOTAL_BOUNTY] = 0,
      },
      writesInWindow = prune_write_window(self, nowSeconds),
    }
  end

  local summary = {
    attempted = 0,
    succeeded = 0,
    skipped = 0,
    rejectedStale = 0,
    failed = 0,
    deferredByBudget = 0,
  }
  local allClean = flush_account_boards(self, account, nowSeconds, summary)
  account.online = false
  local dirtyCopy = clone_flat_map(account.dirtyBoards)
  local syncedCopy = clone_flat_map(account.syncedRevisions)
  if allClean then
    self.accounts[accountKey] = nil
  end
  summary.hasPendingDirty = not allClean
  summary.dirtyBoards = dirtyCopy
  summary.syncedRevisions = syncedCopy
  summary.writesInWindow = prune_write_window(self, nowSeconds)
  return summary
end

---玩家重进恢复主档后登记并按最新主档补更遗留脏榜。
---@param accountKey string
---@param latestHistoryStats table
---@param nowSeconds number
---@param opts? table
---@return table
function SyncMethods:on_player_reenter(accountKey, latestHistoryStats, nowSeconds, opts)
  assert(is_non_empty_string(accountKey), "accountKey required")
  assert(type(latestHistoryStats) == "table", "latestHistoryStats must be a table")
  assert(is_finite_number(nowSeconds), "nowSeconds must be a finite number")

  local account = ensure_account(self, accountKey, nowSeconds, opts)
  self:record_committed_profile(accountKey, latestHistoryStats, nowSeconds)

  local summary = {
    attempted = 0,
    succeeded = 0,
    skipped = 0,
    rejectedStale = 0,
    failed = 0,
    deferredByBudget = 0,
  }
  local allClean = flush_account_boards(self, account, nowSeconds, summary)
  if allClean then
    account.nextFlushAtSeconds = align_next_slot(
      nowSeconds,
      account.staggerOffsetSeconds,
      self.batchIntervalSeconds
    )
  end
  summary.hasPendingDirty = not allClean
  summary.dirtyBoards = clone_flat_map(account.dirtyBoards)
  summary.syncedRevisions = clone_flat_map(account.syncedRevisions)
  summary.writesInWindow = prune_write_window(self, nowSeconds)
  return summary
end

---@param accountKey string
---@return table?
function SyncMethods:get_account_state(accountKey)
  local account = self.accounts[accountKey]
  if not account then
    return nil
  end
  return {
    accountKey = account.accountKey,
    online = account.online,
    staggerOffsetSeconds = account.staggerOffsetSeconds,
    nextFlushAtSeconds = account.nextFlushAtSeconds,
    latestRevision = account.latestRevision,
    boardRevisions = clone_flat_map(account.boardRevisions),
    latestValues = clone_flat_map(account.latestValues),
    dirtyBoards = clone_flat_map(account.dirtyBoards),
    syncedRevisions = clone_flat_map(account.syncedRevisions),
    lastErrorByBoard = clone_flat_map(account.lastErrorByBoard),
    failedAttempts = account.failedAttempts,
  }
end

---@param nowSeconds number
---@return table
function SyncMethods:get_metrics(nowSeconds)
  assert(is_finite_number(nowSeconds), "nowSeconds must be a finite number")
  local inWindow = prune_write_window(self, nowSeconds)
  local dirtyAccountsCount = 0
  local dirtyBoardsCount = 0
  for _, account in pairs(self.accounts) do
    local accountDirty = false
    for _, boardId in ipairs(history_schema.BOARD_ORDER) do
      if account.dirtyBoards[boardId] == true then
        dirtyBoardsCount = dirtyBoardsCount + 1
        accountDirty = true
      end
    end
    if accountDirty then
      dirtyAccountsCount = dirtyAccountsCount + 1
    end
  end
  return {
    writesInWindow = inWindow,
    maxWritesPerMinute = self.maxWritesPerMinute,
    batchIntervalSeconds = self.batchIntervalSeconds,
    totalWrites = self.metrics.totalWrites,
    totalSucceeded = self.metrics.totalSucceeded,
    totalSkipped = self.metrics.totalSkipped,
    totalRejectedStale = self.metrics.totalRejectedStale,
    totalFailed = self.metrics.totalFailed,
    totalDeferredByBudget = self.metrics.totalDeferredByBudget,
    dirtyAccountsCount = dirtyAccountsCount,
    dirtyBoardsCount = dirtyBoardsCount,
  }
end

return history_rank_sync
