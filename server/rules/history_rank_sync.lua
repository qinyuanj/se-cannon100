-- 服务端全服历史三榜 Archive 同步状态机（纯 Lua，零引擎依赖）。
-- 三项存档直接保存榜值，净击杀允许负数。
-- 不变式：进房先异步读取并校验旧档，读取失败或非法读数禁止覆盖；写回只写最新绝对值；
-- 令牌失效后排队任务不得落盘；离房、关服与异常档案重建同步排空补写。
local history_schema = require("common.domain.history_rank_schema")

local history_rank_sync = {}
local SyncMethods = {}
SyncMethods.__index = SyncMethods

local BOARD_ORDER = history_schema.BOARD_ORDER
local BOARD_IDS = history_schema.BOARD_IDS
local MAX_LOAD_RETRIES = 3
local MAX_WRITE_RETRIES = 3
local RETRY_BASE_SECONDS = 5
local MAX_BACKOFF_SECONDS = 60

local function is_non_empty_string(value)
  return type(value) == "string" and #value > 0
end

local function is_finite_number(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
end

local function copy_map(source)
  local copy = {}
  for key, value in pairs(source or {}) do
    copy[key] = value
  end
  return copy
end

local function backoff_delay(failures)
  local exponent = math.max(0, (tonumber(failures) or 1) - 1)
  local delay = RETRY_BASE_SECONDS * (2 ^ exponent)
  if delay > MAX_BACKOFF_SECONDS then
    delay = MAX_BACKOFF_SECONDS
  end
  return delay
end

local function align_next_slot(nowSeconds, offsetSeconds, intervalSeconds)
  local base = math.floor(nowSeconds / intervalSeconds) * intervalSeconds + offsetSeconds
  while base <= nowSeconds do
    base = base + intervalSeconds
  end
  return base
end

local function deterministic_offset(accountKey, intervalSeconds)
  local hash = 0
  local span = is_finite_number(intervalSeconds) and intervalSeconds >= 1
    and math.floor(intervalSeconds)
    or history_schema.BATCH_INTERVAL_SECONDS
  for index = 1, #accountKey do
    hash = (hash * 31 + string.byte(accountKey, index)) % span
  end
  return hash
end

local function new_board_state()
  return {
    configured = true,
    status = "unloaded",
    archiveValue = nil,
    loadedRaw = nil,
    loadFailures = 0,
    nextLoadAt = 0,
    writeFailures = 0,
    nextWriteAt = 0,
    retryExhausted = false,
    inFlight = false,
    needsInitialLoad = true,
    lastError = nil,
  }
end

local function reset_boards(account)
  account.boards = {}
  account.migrationBoards = {}
  for _, id in ipairs(BOARD_ORDER) do
    account.boards[id] = new_board_state()
  end
end

local function reset_latest(account)
  account.latestRevision = 0
  account.latestTotalKills = 0
  account.latestTotalDeaths = 0
  for _, id in ipairs(BOARD_ORDER) do
    account.latestValues[id] = 0
  end
end

local function empty_summary()
  return {
    attempted = 0,
    succeeded = 0,
    skipped = 0,
    unconfigured = 0,
    failed = 0,
    deferredByBudget = 0,
    hasPendingDirty = false,
    confirmed = {},
    dirtyBoards = {},
    syncedRevisions = {
      [BOARD_IDS.MAX_BOUNTY] = 0,
      [BOARD_IDS.NET_KILLS] = 0,
      [BOARD_IDS.TOTAL_BOUNTY] = 0,
    },
    writesInWindow = 0,
  }
end

local function new_account(accountKey, _nowSeconds, opts, intervalSeconds)
  local stagger = opts.staggerOffsetSeconds
  if not is_finite_number(stagger) then
    stagger = deterministic_offset(accountKey, intervalSeconds)
  end
  local account = {
    accountKey = accountKey,
    entryId = opts.entryId,
    token = opts.token,
    playerRef = opts.playerRef,
    online = opts.online ~= false,
    staggerOffsetSeconds = stagger,
    nextFlushAt = 0,
    latestRevision = 0,
    latestTotalKills = 0,
    latestTotalDeaths = 0,
    latestValues = {
      [BOARD_IDS.MAX_BOUNTY] = 0,
      [BOARD_IDS.NET_KILLS] = 0,
      [BOARD_IDS.TOTAL_BOUNTY] = 0,
    },
    boardRevisions = {
      [BOARD_IDS.MAX_BOUNTY] = 0,
      [BOARD_IDS.NET_KILLS] = 0,
      [BOARD_IDS.TOTAL_BOUNTY] = 0,
    },
    syncedRevisions = {
      [BOARD_IDS.MAX_BOUNTY] = 0,
      [BOARD_IDS.NET_KILLS] = 0,
      [BOARD_IDS.TOTAL_BOUNTY] = 0,
    },
    dirtyBoards = {},
    lastErrorByBoard = {},
    failedAttempts = 0,
    inFlight = false,
    migrationBoards = {},
    boards = {},
  }
  reset_boards(account)
  return account
end

local function ensure_account(self, accountKey, nowSeconds, opts)
  opts = type(opts) == "table" and opts or {}
  local account = self.accounts[accountKey]
  if account ~= nil and opts.entryId ~= nil and account.entryId ~= nil
    and account.entryId ~= opts.entryId then
    account = nil
  end
  if account == nil then
    account = new_account(accountKey, nowSeconds, opts, self.batchIntervalSeconds)
    self.accounts[accountKey] = account
  else
    if opts.entryId ~= nil then
      account.entryId = opts.entryId
    elseif account.entryId == nil then
      account.entryId = accountKey
    end
    if opts.token ~= nil then
      account.token = opts.token
    end
    if opts.playerRef ~= nil then
      account.playerRef = opts.playerRef
    end
    if opts.staggerOffsetSeconds ~= nil and is_finite_number(opts.staggerOffsetSeconds) then
      account.staggerOffsetSeconds = math.floor(opts.staggerOffsetSeconds)
    end
  end
  return account
end

function SyncMethods:_token_valid(account, token)
  if self.is_current ~= nil then
    return self.is_current(account.accountKey, token) == true
  end
  return account.online == true and token ~= nil and account.token == token
end

function SyncMethods:_player_ref(account, opts)
  if type(opts) == "table" and opts.playerRef ~= nil then
    return opts.playerRef
  end
  if account.playerRef ~= nil then
    return account.playerRef
  end
  if self.port ~= nil and type(self.port.get_player) == "function" then
    local ok, playerRef = pcall(self.port.get_player, self.port, account.accountKey)
    if ok then
      account.playerRef = playerRef
      return playerRef
    end
  end
  return nil
end

local function merge_stats(account, historyStats)
  local normalized = history_schema.new_history_stats(historyStats)
  if normalized.revision <= account.latestRevision then
    return false
  end
  local values = history_schema.extract_board_values(normalized)
  account.latestRevision = normalized.revision
  account.latestTotalKills = normalized.totalKills
  account.latestTotalDeaths = normalized.totalDeaths
  for _, id in ipairs(BOARD_ORDER) do
    local remoteSynced = normalized.syncedRevisions[id] or 0
    if remoteSynced > account.syncedRevisions[id] then
      account.syncedRevisions[id] = remoteSynced
    end
    account.latestValues[id] = values[id]
    local boardRev = normalized.boardRevisions[id]
    local effectiveRev = (boardRev and boardRev > 0) and boardRev
      or (normalized.dirtyBoards[id] == true and normalized.revision or 0)
    local previousBoardRev = account.boardRevisions[id] or 0
    if effectiveRev > account.boardRevisions[id] then
      account.boardRevisions[id] = effectiveRev
      local board = account.boards[id]
      if board ~= nil and effectiveRev > previousBoardRev then
        board.writeFailures = 0
        board.nextWriteAt = 0
        board.retryExhausted = false
      end
    end
    local dirty = normalized.dirtyBoards[id] == true
      and account.boardRevisions[id] > account.syncedRevisions[id]
    if dirty then
      account.dirtyBoards[id] = true
    elseif account.boardRevisions[id] <= account.syncedRevisions[id] then
      account.dirtyBoards[id] = nil
    end
  end
  return true
end

function SyncMethods:_load_boards(account, nowSeconds, token, opts)
  opts = type(opts) == "table" and opts or {}
  local playerRef = self:_player_ref(account, opts)
  if playerRef == nil then
    for _, id in ipairs(BOARD_ORDER) do
      local board = account.boards[id]
      if board.status == "unloaded" or board.status == "unavailable" then
        board.status = "unavailable"
        board.lastError = "invalid_player"
        account.lastErrorByBoard[id] = "invalid_player"
      end
    end
    return false
  end
  local function still_valid()
    if opts.check_token == true and not self:_token_valid(account, token) then
      return false
    end
    return true
  end
  for _, id in ipairs(BOARD_ORDER) do
    local board = account.boards[id]
    local should_read = board.status == "unloaded"
      or (board.status == "unavailable" and (opts.force == true or opts.only_unavailable == true))
    if should_read and (opts.force == true or nowSeconds >= (board.nextLoadAt or 0)) then
      if not still_valid() then
        return false
      end
      board.inFlight = true
      local spec = history_schema.BOARD_SPECS[id]
      local callOk, status, value = pcall(self.port.read_archive, self.port, playerRef, spec.archiveName)
      board.inFlight = false
      if not callOk then
        status, value = "unavailable", tostring(status)
      end
      if not still_valid() then
        return false
      end
      if status == "not_configured" then
        board.status = "skipped"
        board.configured = false
        board.needsInitialLoad = false
        board.lastError = value
        account.lastErrorByBoard[id] = nil
      elseif status ~= "ok" then
        board.loadFailures = board.loadFailures + 1
        board.lastError = value or "archive_read_failed"
        account.lastErrorByBoard[id] = board.lastError
        board.nextLoadAt = nowSeconds + backoff_delay(board.loadFailures)
        if board.loadFailures > MAX_LOAD_RETRIES then
          board.status = "blocked"
          board.needsInitialLoad = false
        else
          board.status = "unavailable"
        end
      elseif value == nil or value == 0 then
        -- Studio 新建整数存档实测返回 0，已有主档也需要补齐默认值。
        board.status = "ready"
        board.archiveValue = 0
        board.loadedRaw = value
        board.loadFailures = 0
        board.needsInitialLoad = false
        board.lastError = nil
        account.lastErrorByBoard[id] = nil
        local latest = account.latestValues[id]
        local boardRev = account.boardRevisions[id] or 0
        local syncedRev = account.syncedRevisions[id] or 0
        local legacyZero = value == nil and id == BOARD_IDS.NET_KILLS
          and ((account.latestTotalKills or 0) > 0 or (account.latestTotalDeaths or 0) > 0)
        if latest ~= nil and (latest ~= 0 or legacyZero) and boardRev <= syncedRev then
          account.migrationBoards[id] = true
        end
      else
        local decoded = history_schema.decode_board_value(id, value)
        if decoded == nil then
          board.status = "blocked"
          board.needsInitialLoad = false
          board.lastError = "invalid_archive_value"
          account.lastErrorByBoard[id] = "invalid_archive_value"
        else
          board.status = "ready"
          board.archiveValue = decoded
          board.loadedRaw = value
          board.loadFailures = 0
          board.needsInitialLoad = false
          board.lastError = nil
          account.lastErrorByBoard[id] = nil
        end
      end
    end
  end
  return true
end

function SyncMethods._needs_work(account, nowSeconds)
  for _, id in ipairs(BOARD_ORDER) do
    local board = account.boards[id]
    local rev = account.boardRevisions[id] or 0
    local dirty = (account.dirtyBoards[id] == true and rev > (account.syncedRevisions[id] or 0))
      or account.migrationBoards[id] == true
    if board.needsInitialLoad == true and board.status ~= "skipped" and board.status ~= "blocked"
      and nowSeconds >= (board.nextLoadAt or 0) then
      return true
    end
    if dirty then
      if board.status == "unloaded" and nowSeconds >= (board.nextLoadAt or 0) then
        return true
      end
      if board.status == "unavailable" and board.loadFailures <= MAX_LOAD_RETRIES
        and nowSeconds >= (board.nextLoadAt or 0) then
        return true
      end
      if board.status == "ready" and board.retryExhausted ~= true
        and nowSeconds >= (board.nextWriteAt or 0) then
        return true
      end
    end
  end
  return false
end

local function has_pending_dirty(account)
  for _, id in ipairs(BOARD_ORDER) do
    local board = account.boards[id]
    if (account.dirtyBoards[id] == true or account.migrationBoards[id] == true)
      and board ~= nil and board.status ~= "skipped" then
      return true
    end
  end
  return false
end

function SyncMethods:mark_confirmation_pending(accountKey, entryId, confirmed)
  local account = self.accounts[accountKey]
  if account == nil or account.entryId ~= entryId or type(confirmed) ~= "table" then
    return false
  end
  for id, revision in pairs(confirmed) do
    if history_schema.is_valid_board_id(id) and is_finite_number(revision) and revision >= 1 then
      local synced = account.syncedRevisions[id] or 0
      if synced <= revision then
        account.syncedRevisions[id] = math.max(0, math.floor(revision) - 1)
        account.boardRevisions[id] = math.max(account.boardRevisions[id] or 0, math.floor(revision))
        account.dirtyBoards[id] = true
      end
    end
  end
  return true
end

function SyncMethods:_record_write_timestamp(nowSeconds)
  if not is_finite_number(nowSeconds) then
    nowSeconds = 0
  end
  self.writeTimestamps[#self.writeTimestamps + 1] = nowSeconds
  self.metrics.totalWrites = self.metrics.totalWrites + 1
end

function SyncMethods:_flush_sync(account, nowSeconds, opts)
  opts = type(opts) == "table" and opts or {}
  local summary = empty_summary()
  if not is_finite_number(nowSeconds) then
    nowSeconds = 0
  end
  local playerRef = self:_player_ref(account, opts)
  local token = opts.token
  local function token_valid()
    if opts.check_token ~= true then
      return true
    end
    return self:_token_valid(account, token)
  end
  for _, id in ipairs(BOARD_ORDER) do
    local spec = history_schema.BOARD_SPECS[id]
    local board = account.boards[id]
    local rev = account.boardRevisions[id] or 0
    local realDirty = account.dirtyBoards[id] == true and rev > (account.syncedRevisions[id] or 0)
    local migrating = account.migrationBoards[id] == true
    local dirty = realDirty or migrating
    if board.status == "skipped" then
      if dirty then
        summary.skipped = summary.skipped + 1
        summary.unconfigured = summary.unconfigured + 1
        account.migrationBoards[id] = nil
      end
    elseif dirty then
      if (board.status == "unloaded" or board.status == "unavailable")
        and (opts.allow_leave == true or opts.sync == true) then
        self:_load_boards(account, nowSeconds, token, {
          playerRef = playerRef,
          check_token = opts.check_token,
          sync = opts.sync == true,
          allow_leave = opts.allow_leave == true,
          only_unavailable = true,
          force = opts.allow_leave == true,
        })
        if not token_valid() then
          summary.dirtyBoards = copy_map(account.dirtyBoards)
          summary.syncedRevisions = copy_map(account.syncedRevisions)
          summary.hasPendingDirty = true
          return summary, false
        end
      end
      if board.status ~= "ready" then
        local retryAllowed = opts.allow_leave == true
          or (board.status ~= "blocked" and nowSeconds >= (board.nextLoadAt or 0))
        if retryAllowed then
          summary.failed = summary.failed + 1
          account.failedAttempts = account.failedAttempts + 1
          self.metrics.totalFailed = self.metrics.totalFailed + 1
        end
        summary.hasPendingDirty = true
      elseif spec.updateMode == history_schema.UPDATE_MODE.HIGH_WATERMARK
        and account.latestValues[id] <= (board.archiveValue or 0) then
        summary.skipped = summary.skipped + 1
        account.migrationBoards[id] = nil
        if realDirty then
          account.syncedRevisions[id] = math.max(account.syncedRevisions[id], rev)
          account.dirtyBoards[id] = nil
          summary.confirmed[id] = rev
        end
        board.lastError = nil
        account.lastErrorByBoard[id] = nil
      elseif opts.allow_leave ~= true
        and (board.retryExhausted == true or nowSeconds < (board.nextWriteAt or 0)) then
        summary.hasPendingDirty = true
      elseif opts.ignore_budget ~= true
        and self:_prune_write_window(nowSeconds) >= self.maxWritesPerMinute then
        summary.deferredByBudget = summary.deferredByBudget + 1
        self.metrics.totalDeferredByBudget = self.metrics.totalDeferredByBudget + 1
        summary.hasPendingDirty = true
      else
        local encoded = history_schema.encode_board_value(id, account.latestValues[id])
        if encoded == nil then
          board.lastError = "invalid_board_value"
          account.lastErrorByBoard[id] = "invalid_board_value"
          summary.failed = summary.failed + 1
          account.failedAttempts = account.failedAttempts + 1
          self.metrics.totalFailed = self.metrics.totalFailed + 1
          summary.hasPendingDirty = true
        elseif playerRef == nil then
          board.lastError = "invalid_player"
          account.lastErrorByBoard[id] = "invalid_player"
          summary.failed = summary.failed + 1
          account.failedAttempts = account.failedAttempts + 1
          self.metrics.totalFailed = self.metrics.totalFailed + 1
          summary.hasPendingDirty = true
        else
          if not token_valid() then
            summary.dirtyBoards = copy_map(account.dirtyBoards)
            summary.syncedRevisions = copy_map(account.syncedRevisions)
            summary.hasPendingDirty = true
            return summary, false
          end
          self:_record_write_timestamp(nowSeconds)
          summary.attempted = summary.attempted + 1
          local callOk, status, err = pcall(
            self.port.write_archive,
            self.port,
            playerRef,
            spec.archiveName,
            encoded
          )
          if not callOk then
            status, err = "unavailable", tostring(status)
          end
          if status == "ok" then
            board.archiveValue = account.latestValues[id]
            board.loadedRaw = encoded
            board.writeFailures = 0
            board.nextWriteAt = 0
            board.retryExhausted = false
            board.lastError = nil
            account.lastErrorByBoard[id] = nil
            account.migrationBoards[id] = nil
            if realDirty then
              account.syncedRevisions[id] = math.max(account.syncedRevisions[id], rev)
              if account.boardRevisions[id] <= account.syncedRevisions[id] then
                account.dirtyBoards[id] = nil
              end
              summary.confirmed[id] = rev
            end
            summary.succeeded = summary.succeeded + 1
            self.metrics.totalSucceeded = self.metrics.totalSucceeded + 1
          elseif status == "not_configured" then
            board.status = "skipped"
            board.configured = false
            account.migrationBoards[id] = nil
            board.lastError = err
            summary.skipped = summary.skipped + 1
            summary.unconfigured = summary.unconfigured + 1
          else
            board.writeFailures = board.writeFailures + 1
            board.nextWriteAt = nowSeconds + backoff_delay(board.writeFailures)
            if board.writeFailures > MAX_WRITE_RETRIES then
              board.retryExhausted = true
            end
            board.lastError = err or "archive_write_failed"
            account.lastErrorByBoard[id] = board.lastError
            account.failedAttempts = account.failedAttempts + 1
            self.metrics.totalFailed = self.metrics.totalFailed + 1
            summary.failed = summary.failed + 1
            summary.hasPendingDirty = true
          end
        end
      end
    end
    local currentDirty = account.dirtyBoards[id] == true
    local currentMigration = account.migrationBoards[id] == true
    if (currentDirty or currentMigration) and board.status ~= "skipped" then
      summary.hasPendingDirty = true
    end
  end
  summary.dirtyBoards = copy_map(account.dirtyBoards)
  summary.syncedRevisions = copy_map(account.syncedRevisions)
  summary.writesInWindow = self:_prune_write_window(nowSeconds)
  return summary, token_valid()
end

function SyncMethods:_prune_write_window(nowSeconds)
  local windowStart = nowSeconds - self.writeWindowSeconds
  local kept = {}
  for index = 1, #self.writeTimestamps do
    local timestamp = self.writeTimestamps[index]
    if timestamp > windowStart then
      kept[#kept + 1] = timestamp
    end
  end
  self.writeTimestamps = kept
  return #kept
end

---@param config table
---@return table
function history_rank_sync.new(config)
  assert(type(config) == "table", "config must be a table")
  local port = config.port
  assert(
    type(port) == "table"
      and type(port.read_archive) == "function"
      and type(port.write_archive) == "function",
    "missing archive port"
  )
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
    port = port,
    is_current = type(config.is_current) == "function" and config.is_current or nil,
    on_confirmed = type(config.on_confirmed) == "function" and config.on_confirmed or nil,
    batchIntervalSeconds = batchInterval,
    writeWindowSeconds = writeWindow,
    maxWritesPerMinute = maxWrites,
    accounts = {},
    writeTimestamps = {},
    metrics = {
      totalWrites = 0,
      totalSucceeded = 0,
      totalSkipped = 0,
      totalFailed = 0,
      totalDeferredByBudget = 0,
      taskSpawnFailures = 0,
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
  local merged = {}
  if type(opts) == "table" then
    for key, value in pairs(opts) do
      merged[key] = value
    end
  end
  if merged.online == nil then
    merged.online = true
  end
  if merged.token == nil then
    merged.token = { entryId = merged.entryId or accountKey }
  end
  local account = ensure_account(self, accountKey, nowSeconds, merged)
  return {
    accountKey = account.accountKey,
    staggerOffsetSeconds = account.staggerOffsetSeconds,
    nextFlushAtSeconds = account.nextFlushAt,
  }
end

---@param accountKey string
---@param historyStats table
---@param nowSeconds number
---@param opts? table
---@return table
function SyncMethods:enter(accountKey, historyStats, nowSeconds, opts)
  assert(is_non_empty_string(accountKey), "accountKey required")
  assert(type(historyStats) == "table", "historyStats must be a table")
  assert(is_finite_number(nowSeconds), "nowSeconds must be a finite number")
  opts = type(opts) == "table" and opts or {}
  local existing = self.accounts[accountKey]
  local sameEntry = existing ~= nil
    and existing.online == true
    and (opts.entryId == nil or existing.entryId == opts.entryId)
    and opts.force_reload ~= true
  local account
  if sameEntry then
    account = existing
    if opts.token ~= nil then
      account.token = opts.token
    end
    if opts.playerRef ~= nil then
      account.playerRef = opts.playerRef
    end
  else
    account = ensure_account(self, accountKey, nowSeconds, {
      entryId = opts.entryId or (existing and existing.entryId) or accountKey,
      token = opts.token or { entryId = opts.entryId or accountKey },
      playerRef = opts.playerRef,
      online = true,
      staggerOffsetSeconds = opts.staggerOffsetSeconds,
    })
    account.online = true
    reset_boards(account)
    account.inFlight = false
    account.dirtyBoards = {}
    account.migrationBoards = {}
    account.syncedRevisions = {
      [BOARD_IDS.MAX_BOUNTY] = 0,
      [BOARD_IDS.NET_KILLS] = 0,
      [BOARD_IDS.TOTAL_BOUNTY] = 0,
    }
    account.boardRevisions = {
      [BOARD_IDS.MAX_BOUNTY] = 0,
      [BOARD_IDS.NET_KILLS] = 0,
      [BOARD_IDS.TOTAL_BOUNTY] = 0,
    }
    reset_latest(account)
  end
  merge_stats(account, historyStats)
  local hasUnloadedBoard = false
  for _, id in ipairs(BOARD_ORDER) do
    if account.boards[id].status == "unloaded" then
      hasUnloadedBoard = true
      break
    end
  end
  if sameEntry and not hasUnloadedBoard then
    return {
      accountKey = account.accountKey,
      staggerOffsetSeconds = account.staggerOffsetSeconds,
      nextFlushAtSeconds = account.nextFlushAt,
      reused = true,
    }
  end
  local token = account.token
  local scheduled = false
  if type(self.port.spawn) == "function" then
    scheduled = self.port:spawn(function()
      if not self:_token_valid(account, token) then
        return
      end
      if not self:_load_boards(account, nowSeconds, token, { check_token = true }) then
        return
      end
      if not self:_token_valid(account, token) then
        return
      end
      local summary = self:_flush_sync(account, nowSeconds, { check_token = true, token = token })
      if self:_token_valid(account, token) then
        if summary.hasPendingDirty ~= true then
          account.nextFlushAt = align_next_slot(nowSeconds, account.staggerOffsetSeconds, self.batchIntervalSeconds)
        elseif (summary.deferredByBudget or 0) > 0 then
          account.nextFlushAt = nowSeconds + 1
        end
        if next(summary.confirmed) ~= nil and self.on_confirmed ~= nil then
          self.on_confirmed(account.accountKey, account.entryId, summary.confirmed, token)
        end
      end
    end)
  end
  if not scheduled then
    self.metrics.taskSpawnFailures = self.metrics.taskSpawnFailures + 1
  end
  return {
    accountKey = account.accountKey,
    staggerOffsetSeconds = account.staggerOffsetSeconds,
    nextFlushAtSeconds = account.nextFlushAt,
    scheduled = scheduled,
    reused = false,
  }
end

---@param accountKey string
---@param entryId string?
function SyncMethods:invalidate_account(accountKey, entryId)
  local account = self.accounts[accountKey]
  if account == nil then
    return
  end
  if entryId ~= nil and account.entryId ~= nil and account.entryId ~= entryId then
    return
  end
  account.token = nil
  account.online = false
  account.inFlight = false
end

---@param accountKey string
---@param historyStats table
---@param nowSeconds number
---@return boolean
function SyncMethods:record_committed_profile(accountKey, historyStats, nowSeconds)
  assert(is_non_empty_string(accountKey), "accountKey required")
  assert(type(historyStats) == "table", "historyStats must be a table")
  assert(is_finite_number(nowSeconds), "nowSeconds must be a finite number")
  local account = ensure_account(self, accountKey, nowSeconds, {})
  return merge_stats(account, historyStats)
end

---@param nowSeconds number
---@return table
function SyncMethods:tick(nowSeconds)
  assert(is_finite_number(nowSeconds), "nowSeconds must be a finite number")
  local writesInWindow = self:_prune_write_window(nowSeconds)
  local summary = {
    attempted = 0,
    succeeded = 0,
    skipped = 0,
    failed = 0,
    deferredByBudget = 0,
    scheduledAccounts = 0,
    writesInWindow = writesInWindow,
  }
  local keys = {}
  for accountKey in pairs(self.accounts) do
    keys[#keys + 1] = accountKey
  end
  table.sort(keys)
  for _, accountKey in ipairs(keys) do
    local account = self.accounts[accountKey]
    if account.online and nowSeconds >= account.nextFlushAt and not account.inFlight then
      local needs = self._needs_work(account, nowSeconds)
      if needs then
        if type(self.port.spawn) ~= "function" then
          self.metrics.taskSpawnFailures = self.metrics.taskSpawnFailures + 1
          account.nextFlushAt = align_next_slot(nowSeconds, account.staggerOffsetSeconds, self.batchIntervalSeconds)
        else
          local token = account.token
          account.inFlight = true
          local scheduled = self.port:spawn(function()
            account.inFlight = false
            if not self:_token_valid(account, token) then
              return
            end
            self:_load_boards(account, nowSeconds, token, {
              check_token = true,
              only_unavailable = true,
              sync = true,
              force = false,
            })
            if not self:_token_valid(account, token) then
              return
            end
            local flushSummary, stillValid = self:_flush_sync(account, nowSeconds, {
              check_token = true,
              token = token,
            })
            if not stillValid then
              return
            end
            if flushSummary.hasPendingDirty ~= true then
              account.nextFlushAt = align_next_slot(nowSeconds, account.staggerOffsetSeconds, self.batchIntervalSeconds)
            elseif (flushSummary.deferredByBudget or 0) > 0 then
              account.nextFlushAt = nowSeconds + 1
            end
            summary.attempted = summary.attempted + (flushSummary.attempted or 0)
            summary.succeeded = summary.succeeded + (flushSummary.succeeded or 0)
            summary.skipped = summary.skipped + (flushSummary.skipped or 0)
            summary.failed = summary.failed + (flushSummary.failed or 0)
            summary.deferredByBudget = summary.deferredByBudget + (flushSummary.deferredByBudget or 0)
            if next(flushSummary.confirmed) ~= nil and self.on_confirmed ~= nil then
              self.on_confirmed(account.accountKey, account.entryId, flushSummary.confirmed, token)
            end
          end)
          if scheduled then
            summary.scheduledAccounts = summary.scheduledAccounts + 1
          else
            account.inFlight = false
            self.metrics.taskSpawnFailures = self.metrics.taskSpawnFailures + 1
            account.nextFlushAt = align_next_slot(nowSeconds, account.staggerOffsetSeconds, self.batchIntervalSeconds)
          end
        end
      elseif nowSeconds >= account.nextFlushAt and not has_pending_dirty(account) then
        account.nextFlushAt = align_next_slot(nowSeconds, account.staggerOffsetSeconds, self.batchIntervalSeconds)
      end
    end
  end
  summary.writesInWindow = self:_prune_write_window(nowSeconds)
  return summary
end

---@param accountKey string
---@param latestHistoryStats? table
---@param nowSeconds number
---@param opts? table
---@return table
function SyncMethods:on_player_leave(accountKey, latestHistoryStats, nowSeconds, opts)
  assert(is_non_empty_string(accountKey), "accountKey required")
  assert(is_finite_number(nowSeconds), "nowSeconds must be a finite number")
  opts = type(opts) == "table" and opts or {}
  local existing = self.accounts[accountKey]
  if existing ~= nil and opts.entryId ~= nil and existing.entryId ~= nil
    and existing.entryId ~= opts.entryId then
    return empty_summary()
  end
  local account = ensure_account(self, accountKey, nowSeconds, {
    entryId = opts.entryId or (existing and existing.entryId) or accountKey,
    playerRef = opts.playerRef,
    online = false,
  })
  account.online = false
  account.token = nil
  account.inFlight = false
  if type(latestHistoryStats) == "table" then
    merge_stats(account, latestHistoryStats)
  end
  if opts.playerRef ~= nil then
    account.playerRef = opts.playerRef
  end
  local summary = self:_flush_sync(account, nowSeconds, {
    allow_leave = true,
    sync = true,
    ignore_budget = true,
    playerRef = opts.playerRef,
    check_token = false,
  })
  return summary
end

---@param accountKey string
---@param latestHistoryStats table
---@param nowSeconds number
---@param opts? table
---@return table
function SyncMethods:on_player_reenter(accountKey, latestHistoryStats, nowSeconds, opts)
  assert(is_non_empty_string(accountKey), "accountKey required")
  assert(type(latestHistoryStats) == "table", "latestHistoryStats must be a table")
  assert(is_finite_number(nowSeconds), "nowSeconds must be a finite number")
  opts = type(opts) == "table" and opts or {}
  local existing = self.accounts[accountKey]
  local account = ensure_account(self, accountKey, nowSeconds, {
    entryId = opts.entryId or (existing and existing.entryId) or accountKey,
    token = opts.token or { entryId = opts.entryId or accountKey },
    playerRef = opts.playerRef,
    online = true,
    staggerOffsetSeconds = opts.staggerOffsetSeconds,
  })
  reset_boards(account)
  account.online = true
  account.token = opts.token or { entryId = account.entryId }
  account.inFlight = false
  account.dirtyBoards = {}
  account.syncedRevisions = {
    [BOARD_IDS.MAX_BOUNTY] = 0,
    [BOARD_IDS.NET_KILLS] = 0,
    [BOARD_IDS.TOTAL_BOUNTY] = 0,
  }
  account.boardRevisions = {
    [BOARD_IDS.MAX_BOUNTY] = 0,
    [BOARD_IDS.NET_KILLS] = 0,
    [BOARD_IDS.TOTAL_BOUNTY] = 0,
  }
  reset_latest(account)
  merge_stats(account, latestHistoryStats)
  self:_load_boards(account, nowSeconds, account.token, {
    sync = true,
    force = true,
    playerRef = opts.playerRef,
    check_token = false,
  })
  local summary = self:_flush_sync(account, nowSeconds, {
    sync = true,
    allow_leave = true,
    ignore_budget = true,
    playerRef = opts.playerRef,
    check_token = false,
  })
  if next(summary.confirmed) ~= nil and self.on_confirmed ~= nil then
    self.on_confirmed(account.accountKey, account.entryId, summary.confirmed, account.token)
  end
  return summary
end

---@param nowSeconds number
---@return table
function SyncMethods:on_shutdown(nowSeconds)
  assert(is_finite_number(nowSeconds), "nowSeconds must be a finite number")
  local aggregate = {
    accounts = 0,
    attempted = 0,
    succeeded = 0,
    skipped = 0,
    failed = 0,
    hasPendingDirty = false,
    summaries = {},
  }
  local keys = {}
  for accountKey in pairs(self.accounts) do
    keys[#keys + 1] = accountKey
  end
  table.sort(keys)
  for _, accountKey in ipairs(keys) do
    local account = self.accounts[accountKey]
    if account.online then
      aggregate.accounts = aggregate.accounts + 1
      account.token = nil
      account.online = false
      account.inFlight = false
      local summary = self:_flush_sync(account, nowSeconds, {
        allow_leave = true,
        sync = true,
        ignore_budget = true,
        check_token = false,
      })
      aggregate.summaries[accountKey] = summary
      aggregate.attempted = aggregate.attempted + (summary.attempted or 0)
      aggregate.succeeded = aggregate.succeeded + (summary.succeeded or 0)
      aggregate.skipped = aggregate.skipped + (summary.skipped or 0)
      aggregate.failed = aggregate.failed + (summary.failed or 0)
      aggregate.hasPendingDirty = aggregate.hasPendingDirty or summary.hasPendingDirty == true
    end
  end
  return aggregate
end

---@param accountKey string
---@return table?
function SyncMethods:get_account_state(accountKey)
  local account = self.accounts[accountKey]
  if account == nil then
    return nil
  end
  local boards = {}
  for _, id in ipairs(BOARD_ORDER) do
    local board = account.boards[id]
    boards[id] = {
      configured = board.configured,
      status = board.status,
      archiveValue = board.archiveValue,
      loadFailures = board.loadFailures,
      writeFailures = board.writeFailures,
      retryExhausted = board.retryExhausted,
      lastError = board.lastError,
    }
  end
  return {
    accountKey = account.accountKey,
    entryId = account.entryId,
    online = account.online,
    staggerOffsetSeconds = account.staggerOffsetSeconds,
    nextFlushAtSeconds = account.nextFlushAt,
    latestRevision = account.latestRevision,
    boardRevisions = copy_map(account.boardRevisions),
    latestValues = copy_map(account.latestValues),
    dirtyBoards = copy_map(account.dirtyBoards),
    syncedRevisions = copy_map(account.syncedRevisions),
    lastErrorByBoard = copy_map(account.lastErrorByBoard),
    failedAttempts = account.failedAttempts,
    boards = boards,
  }
end

---@param nowSeconds number
---@return table
function SyncMethods:get_metrics(nowSeconds)
  assert(is_finite_number(nowSeconds), "nowSeconds must be a finite number")
  local inWindow = self:_prune_write_window(nowSeconds)
  local dirtyAccountsCount = 0
  local dirtyBoardsCount = 0
  for _, account in pairs(self.accounts) do
    local accountDirty = false
    for _, id in ipairs(BOARD_ORDER) do
      if account.dirtyBoards[id] == true then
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
    totalFailed = self.metrics.totalFailed,
    totalDeferredByBudget = self.metrics.totalDeferredByBudget,
    taskSpawnFailures = self.metrics.taskSpawnFailures,
    dirtyAccountsCount = dirtyAccountsCount,
    dirtyBoardsCount = dirtyBoardsCount,
  }
end

return history_rank_sync
