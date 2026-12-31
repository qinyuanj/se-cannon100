-- 服务端全服历史三榜桥接：Archive 异步写回状态机 + 全房共享内嵌榜缓存。
local history = require("common.domain.history_rank_schema")
local sync = require("server.rules.history_rank_sync")
local constants = require("common.core.constants")
local sea = require("common.protocol.sea_protocol")
local history_port = require("server.host.history_rank_port")

local bridge = {}
bridge.__index = bridge

local EMBED_REFRESH_SECONDS = 60
local EMBED_RANK_LIMIT = history.EMBED_RANK_LIMIT

local function copy_rows(rows)
  local out = {}
  for index = 1, #(rows or {}) do
    local row = rows[index]
    out[index] = {
      rank = row.rank,
      rank_key = row.rankKey or row.rank_key,
      displayName = row.displayName,
      value = row.value,
    }
  end
  return out
end

local function valid_name(name, rankKey)
  return history.is_valid_display_name(name) and name ~= rankKey
end

local function build_confirmed_clear(stats, confirmed)
  local clear = {}
  for id, revision in pairs(confirmed or {}) do
    if stats.dirtyBoards[id] == true and (stats.boardRevisions[id] or 0) <= revision then
      clear[id] = revision
    end
  end
  return clear
end

function bridge.new(profiles, opts)
  assert(type(profiles) == "table" and type(profiles.store) == "table", "profiles bridge required")
  local cfg = type(opts) == "table" and opts or {}
  local port = cfg.port
  if port == nil then
    local gameObject = cfg.game
    if gameObject == nil and game ~= nil then
      gameObject = game
    end
    port = history_port.new({ game = gameObject })
  end
  local self = setmetatable({
    profiles = profiles,
    port = port,
    players = {},
    onlineNames = {},
    nameCache = {},
    runtime = nil,
    nowFn = type(cfg.now) == "function" and cfg.now or nil,
    lastNow = 0,
    rank = {
      boards = {},
      errors = {},
      ready = false,
      namesPending = false,
      inFlight = false,
      nextRefreshAt = nil,
      seq = 0,
    },
    pendingRequests = {},
  }, bridge)
  self.sync = sync.new({
    port = port,
    is_current = function(accountKey, token)
      return self:_is_current(accountKey, token)
    end,
    on_confirmed = function(accountKey, entryId, confirmed, token)
      self:_on_confirmed(accountKey, entryId, confirmed, token)
    end,
  })
  return self
end

function bridge:_now(_runtime)
  if self.nowFn ~= nil then
    local ok, value = pcall(self.nowFn)
    if ok and type(value) == "number" then
      return value
    end
  end
  if self.profiles ~= nil and type(self.profiles._now) == "function" then
    local ok, value = pcall(self.profiles._now, self.profiles)
    if ok and type(value) == "number" then
      return value
    end
  end
  if type(self.lastNow) == "number" then
    return self.lastNow
  end
  return 0
end

function bridge:_is_current(accountKey, token)
  if type(token) ~= "table" then
    return false
  end
  local state = self.players[accountKey]
  if state == nil or state.active == false or state.token ~= token then
    return false
  end
  local runtime = self.runtime
  if runtime ~= nil then
    local session = runtime.registry and runtime.registry.sessionsByAccount[accountKey] or nil
    if session == nil
      or session.entryId ~= token.entryId
      or session.connectionEpoch ~= token.connectionEpoch then
      return false
    end
    if token.playerRef ~= nil
      and runtime.playersByAccount ~= nil
      and runtime.playersByAccount[accountKey] ~= token.playerRef then
      return false
    end
  end
  return true
end

function bridge:_remember_online_name(session)
  local playerId = session.playerId
  local displayName = session.displayName
  if type(playerId) == "string" and playerId ~= ""
    and valid_name(displayName, playerId) then
    self.onlineNames[playerId] = displayName
  end
end

function bridge:enter(session, runtime, playerRef)
  if type(session) ~= "table" or session.actorKind ~= constants.ACTOR_KINDS.PLAYER then
    return
  end
  if runtime ~= nil then
    self.runtime = runtime
  end
  if playerRef == nil and self.runtime ~= nil and self.runtime.playersByAccount ~= nil then
    playerRef = self.runtime.playersByAccount[session.accountKey]
  end
  self:_remember_online_name(session)
  local key = session.accountKey
  local existing = self.players[key]
  local stats = self.profiles.store:get_committed_history(key, session.entryId)
  if stats == nil then
    stats = existing and existing.stats or history.new_history_stats()
  end
  local token = {
    accountKey = key,
    entryId = session.entryId,
    connectionEpoch = session.connectionEpoch,
    playerRef = playerRef,
  }
  local forceReload = existing ~= nil and (
    existing.entryId ~= session.entryId
    or existing.playerRef ~= playerRef
    or (existing.token and existing.token.connectionEpoch) ~= session.connectionEpoch
  )
  self.players[key] = {
    key = key,
    playerId = session.playerId,
    entryId = session.entryId,
    playerRef = playerRef,
    token = token,
    stats = stats,
    active = true,
  }
  self.sync:enter(key, stats, self:_now(self.runtime), {
    entryId = session.entryId,
    token = token,
    playerRef = playerRef,
    force_reload = forceReload,
  })
end

local function clear_confirmed_mutator(clear)
  return function(draft)
    local rank = draft.historyRank
    if type(rank) ~= "table" then
      return false
    end
    for id, revision in pairs(clear) do
      if rank.dirtyBoards[id] == true and (rank.boardRevisions[id] or 0) <= revision then
        rank.syncedRevisions[id] = math.max(rank.syncedRevisions[id] or 0, revision)
        rank.dirtyBoards[id] = nil
      end
    end
    return true
  end
end

function bridge:_on_confirmed(accountKey, entryId, confirmed, token)
  if not self:_is_current(accountKey, token) then
    return
  end
  local stats = self.profiles.store:get_committed_history(accountKey, entryId)
  if stats == nil then
    return
  end
  local clear = build_confirmed_clear(stats, confirmed)
  if next(clear) == nil then
    return
  end
  local params = {
    accountKey = accountKey,
    entryId = entryId,
    mutator = clear_confirmed_mutator(clear),
  }
  local runtime = self.runtime
  if runtime ~= nil and type(self.profiles.enqueue_write) == "function" then
    self.profiles:enqueue_write(runtime, params, function(store, fields, nowSeconds)
      if not self:_is_current(accountKey, token) then
        return { ok = false, reason = "stale_confirmation" }
      end
      return store:apply_account_mutation(fields, nowSeconds)
    end, function(result, _valid)
      if result and result.ok then
        if self:_is_current(accountKey, token) then
          local state = self.players[accountKey]
          local updated = self.profiles.store:get_committed_history(accountKey, entryId)
          if state ~= nil and state.entryId == entryId and updated ~= nil then
            state.stats = updated
            self.sync:record_committed_profile(accountKey, updated, self:_now(runtime))
          end
        end
      elseif self:_is_current(accountKey, token) then
        if type(self.sync.mark_confirmation_pending) == "function" then
          self.sync:mark_confirmation_pending(accountKey, entryId, confirmed)
        end
      end
    end)
  elseif type(self.profiles.store.apply_account_mutation) == "function" then
    pcall(self.profiles.store.apply_account_mutation, self.profiles.store, params, self:_now(runtime))
  end
end

function bridge:_apply_confirmed_direct(accountKey, entryId, confirmed, now)
  local stats = self.profiles.store:get_committed_history(accountKey, entryId)
  if stats == nil then
    return false
  end
  local clear = build_confirmed_clear(stats, confirmed)
  if next(clear) == nil then
    return true
  end
  local params = {
    accountKey = accountKey,
    entryId = entryId,
    mutator = clear_confirmed_mutator(clear),
  }
  local ok, result = pcall(
    self.profiles.store.apply_account_mutation,
    self.profiles.store,
    params,
    now
  )
  return ok and type(result) == "table" and result.ok == true
end

function bridge:step(runtime, now)
  if runtime ~= nil then
    self.runtime = runtime
  end
  if type(now) ~= "number" then
    now = self:_now(runtime)
  end
  self.lastNow = now
  local keys = {}
  for key in pairs(self.players) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  for _, key in ipairs(keys) do
    local state = self.players[key]
    if state.active ~= false then
      local stats = self.profiles.store:get_committed_history(
        key,
        state.entryId,
        state.stats and state.stats.revision
      )
      if stats ~= nil then
        state.stats = stats
        self.sync:record_committed_profile(key, stats, now)
      end
    end
  end
  self.sync:tick(now)
  self:_maybe_refresh_rank(runtime, now)
end

function bridge:_resolve_display_name(rankKey)
  local cached = self.nameCache[rankKey]
  if cached == false then
    local online = self.onlineNames[rankKey]
    if valid_name(online, rankKey) then
      return online
    end
    return nil
  end
  if type(cached) == "string" then
    return cached
  end
  local online = self.onlineNames[rankKey]
  if valid_name(online, rankKey) then
    return online
  end
  local callOk, status, name = pcall(self.port.resolve_display_name, self.port, rankKey)
  if callOk and status == "ok" and valid_name(name, rankKey) then
    self.nameCache[rankKey] = name
    return name
  end
  self.nameCache[rankKey] = false
  return nil
end

function bridge:_fetch_rank_boards()
  local boards = {}
  local errors = {}
  for _, id in ipairs(history.BOARD_ORDER) do
    local spec = history.BOARD_SPECS[id]
    local callOk, status, rowsOrReason = pcall(
      self.port.fetch_embed_rank,
      self.port,
      spec.archiveName,
      EMBED_RANK_LIMIT
    )
    if callOk and status == "ok" then
      local normalized = history.normalize_embed_rank_rows(id, rowsOrReason, EMBED_RANK_LIMIT)
      if normalized ~= nil then
        boards[id] = normalized
      else
        errors[id] = "invalid_rank_rows"
      end
    elseif callOk and status == "not_configured" then
      boards[id] = {}
    else
      errors[id] = tostring(rowsOrReason or status or "rank_unavailable")
    end
  end
  return boards, errors
end

function bridge:_resolve_board_names(boards)
  local resolved = {}
  for _, id in ipairs(history.BOARD_ORDER) do
    for _, row in ipairs(boards[id] or {}) do
      local rankKey = row.rankKey
      if resolved[rankKey] == nil then
        resolved[rankKey] = self:_resolve_display_name(rankKey) or false
      end
      if resolved[rankKey] ~= false then
        row.displayName = resolved[rankKey]
      end
    end
  end
end

function bridge:_maybe_refresh_rank(_runtime, now)
  if self.rank.inFlight then
    return
  end
  if self.rank.nextRefreshAt ~= nil and now < self.rank.nextRefreshAt then
    return
  end
  self.rank.nextRefreshAt = now + EMBED_REFRESH_SECONDS
  self.rank.inFlight = true
  self.rank.seq = self.rank.seq + 1
  local seq = self.rank.seq
  local scheduled = false
  if type(self.port.spawn) == "function" then
    scheduled = self.port:spawn(function()
      local ok, boards, errors = pcall(self._fetch_rank_boards, self)
      if self.rank.seq == seq then
        self.rank.boards = ok and boards or {}
        self.rank.errors = ok and errors or {}
        self.rank.ready = true
        self.rank.inFlight = false
        if ok then
          local namedBoards = self.rank.boards
          self.rank.namesPending = true
          local namesScheduled = self.port:spawn(function()
            pcall(self._resolve_board_names, self, namedBoards)
            if self.rank.seq == seq then
              self.rank.namesPending = false
              self:_flush_pending_requests()
            end
          end)
          if not namesScheduled then
            self.rank.namesPending = false
            self:_flush_pending_requests()
          end
        else
          self.rank.namesPending = false
          self:_flush_pending_requests()
        end
      end
    end)
  end
  if not scheduled then
    local empty = {}
    for _, id in ipairs(history.BOARD_ORDER) do
      empty[id] = {}
    end
    self.rank.boards = empty
    self.rank.errors = {}
    self.rank.ready = true
    self.rank.namesPending = false
    self.rank.inFlight = false
    self:_flush_pending_requests()
  end
end

function bridge:_send_history(runtime, current, request)
  local boardId = sea.history_board(request.tabId)
  local rows = nil
  if self.rank.errors[boardId] == nil then
    rows = copy_rows(self.rank.boards[boardId] or {})
  end
  local message = sea.build_history_sync(current, request, rows)
  runtime:send_message(current.accountKey, message)
end

function bridge:_flush_pending_requests()
  if not self.rank.ready or self.rank.namesPending then
    return
  end
  local runtime = self.runtime
  if runtime == nil then
    return
  end
  local pending = self.pendingRequests
  self.pendingRequests = {}
  for accountKey, request in pairs(pending) do
    local current = runtime.registry and runtime.registry.sessionsByAccount[accountKey] or nil
    if current ~= nil and sea.valid_request(request, current) then
      self:_send_history(runtime, current, request)
    end
  end
end

function bridge:request(runtime, session, request)
  if runtime ~= nil then
    self.runtime = runtime
  end
  if type(session) ~= "table" or session.actorKind ~= constants.ACTOR_KINDS.PLAYER then
    return
  end
  local current = runtime and runtime.registry and runtime.registry.sessionsByAccount[session.accountKey] or session
  if current == nil or not sea.valid_request(request, current) then
    return
  end
  if not self.rank.ready or self.rank.namesPending then
    self.pendingRequests[current.accountKey] = request
    if not self.rank.inFlight then
      self:_maybe_refresh_rank(runtime, self:_now(runtime))
    end
    return
  end
  self:_send_history(runtime, current, request)
end

function bridge:prepare_leave(session)
  if type(session) ~= "table" or session.actorKind ~= constants.ACTOR_KINDS.PLAYER then
    return nil
  end
  local state = self.players[session.accountKey]
  if state == nil or state.entryId ~= session.entryId then
    return nil
  end
  state.active = false
  self.players[session.accountKey] = nil
  self.pendingRequests[session.accountKey] = nil
  self.onlineNames[state.playerId] = nil
  self.sync:invalidate_account(session.accountKey, session.entryId)
  local key = session.accountKey
  local entryId = session.entryId
  local playerRef = state.playerRef
  return function(now)
    local stats = self.profiles.store:get_committed_history(key, entryId)
    if stats == nil then
      return
    end
    local currentNow = type(now) == "number" and now or self:_now(self.runtime)
    local summary = self.sync:on_player_leave(key, stats, currentNow, {
      entryId = entryId,
      playerRef = playerRef,
      allow_leave = true,
    })
    local clear = build_confirmed_clear(stats, summary.confirmed)
    if next(clear) ~= nil and type(self.profiles.store.apply_account_mutation) == "function" then
      pcall(self.profiles.store.apply_account_mutation, self.profiles.store, {
        accountKey = key,
        entryId = entryId,
        mutator = clear_confirmed_mutator(clear),
      }, currentNow)
    end
  end
end

function bridge:stop(runtime)
  if runtime ~= nil then
    self.runtime = runtime
  end
  local now = self:_now(runtime)
  self.pendingRequests = {}
  for key, state in pairs(self.players) do
    local stats = self.profiles.store:get_committed_history(key, state.entryId)
    if stats ~= nil then
      state.stats = stats
      self.sync:record_committed_profile(key, stats, now)
    end
    state.active = false
  end
  local shutdown = self.sync:on_shutdown(now)
  for accountKey, summary in pairs(shutdown.summaries or {}) do
    local accountState = self.sync:get_account_state(accountKey)
    local entryId = accountState and accountState.entryId or (self.players[accountKey] and self.players[accountKey].entryId)
    if entryId ~= nil and next(summary.confirmed or {}) ~= nil then
      self:_apply_confirmed_direct(accountKey, entryId, summary.confirmed, now)
    end
  end
end

return bridge
