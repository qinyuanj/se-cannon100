local history = require("common.domain.history_rank_schema")
local schema = require("server.rules.profile_schema")
local sync = require("server.rules.history_rank_sync")
local constants = require("common.core.constants")
local sea = require("common.protocol.sea_protocol")
local PAGE_SIZE = 100

local bridge = {}
bridge.__index = bridge
local POLL_SECONDS = 1

local function adapter(id, scope)
  local store
  local function open()
    if not store then
      local service = game:GetService("DataStoreService")
      store = service:GetOrderedDataStore(history.BOARD_SPECS[id].storeName, scope)
    end
    return store
  end
  return {
    read = function()
      local page = open():GetSortedAsync(false, PAGE_SIZE):GetCurrentPage()
      local rows = {}
      for i, entry in ipairs(page) do
        if type(entry.Key) ~= "string" or not history.validate_board_value(id, entry.Value) then
          return nil
        end
        rows[i] = { rank = i, playerId = schema.decode_storage_key(entry.Key), value = entry.Value }
      end
      return rows
    end,
    update = function(key, transform)
      return open():UpdateAsync(schema.build_storage_key(key), function(value, info)
        -- 引擎键对象可能是 userdata。读取异常时保留脏标记，禁止按无修订处理。
        local metas = info and info:GetMetaDatas()
        if value ~= nil and not history.parse_meta_revision(metas) then error("缺少历史榜修订号") end
        return transform(value, metas)
      end)
    end,
    buildSetOptions = function(metas)
      local options = DataStoreSetOptions.New()
      options.WithKeyInfo = true
      options:SetMetaDatas(metas)
      return options
    end,
  }
end

function bridge.new(profiles)
  local stores = {}
  for _, id in ipairs(history.BOARD_ORDER) do stores[id] = adapter(id, profiles.isolation.testScope) end
  return setmetatable({
    profiles = profiles, stores = stores, sync = sync.new({ stores = stores }), players = {}, nextPoll = 0,
  }, bridge)
end

local function confirmed_boards(stats, synced)
  local confirmed = {}
  for id in pairs(stats.dirtyBoards) do
    local revision = stats.boardRevisions[id]
    if synced[id] >= revision then confirmed[id] = revision end
  end
  return confirmed
end

local function clear_confirmed(rank, confirmed)
  local changed = false
  for id, revision in pairs(confirmed) do
    if rank.dirtyBoards[id] and rank.boardRevisions[id] == revision then
      rank.syncedRevisions[id], rank.dirtyBoards[id] = revision, nil
      changed = true
    end
  end
  return changed
end

local function confirmation(player, confirmed)
  return {
    accountKey = player.key, entryId = player.entryId,
    mutator = function(draft) return clear_confirmed(draft.historyRank, confirmed) end,
  }
end

local function acknowledge(self, runtime, player, synced)
  if player.pending then return end
  local confirmed = confirmed_boards(player.stats, synced)
  if not next(confirmed) then return end
  player.pending = true
  self.profiles:enqueue_write(runtime, confirmation(player, confirmed), function(store, fields, now)
    return store:apply_account_mutation(fields, now)
  end, function(result, valid)
    player.pending = false
    if valid and result.ok then clear_confirmed(player.stats, confirmed) end
  end)
end

function bridge:prepare_leave(session)
  local player = self.players[session.accountKey]
  if not player or player.entryId ~= session.entryId then return end
  self.players[player.key] = nil
  return function(now)
    -- 离场结算已落盘，仍在本入场的写队列内。只确认成功项，失败项随主档下次补写。
    local store = self.profiles.store
    local stats = store:get_committed_history(player.key, player.entryId)
    if not stats then return end
    local result = self.sync:on_player_leave(player.id, stats, now)
    local confirmed = confirmed_boards(stats, result.syncedRevisions)
    if next(confirmed) then store:apply_account_mutation(confirmation(player, confirmed), now) end
  end
end

local function flush(self, runtime, now)
  for key, player in pairs(self.players) do
    local stats = self.profiles.store:get_committed_history(key, player.entryId, player.stats and player.stats.revision)
    if stats then
      local first = not player.stats
      player.stats = stats
      if first then
        self.sync:on_player_reenter(player.id, stats, now)
      else
        self.sync:record_committed_profile(player.id, stats, now)
      end
    end
  end
  self.sync:tick(now)
  for _, player in pairs(self.players) do
    if player.stats and next(player.stats.dirtyBoards) then
      local state = self.sync:get_account_state(player.id)
      if state then acknowledge(self, runtime, player, state.syncedRevisions) end
    end
  end
end

function bridge:request(runtime, session, request)
  local key = session.accountKey
  local store = self.stores[sea.history_board(request.tabId)]
  self.profiles:_spawn(function()
    local ok, rows = pcall(store.read)
    local current = runtime.registry.sessionsByAccount[key]
    if current and current.state == constants.SESSION_STATE.ACTIVE and sea.valid_request(request, current) then
      runtime:send_message(key, sea.build_history_sync(current, request, ok and rows or nil))
    end
  end)
end

function bridge:enter(session)
  if session.actorKind ~= constants.ACTOR_KINDS.PLAYER then return end
  self.players[session.accountKey] = { key = session.accountKey, id = session.playerId, entryId = session.entryId }
  self.nextPoll = 0
end

function bridge:step(runtime, now)
  if self.running or now < self.nextPoll then return end
  self.nextPoll = now + POLL_SECONDS
  self.running = true
  self.profiles:_spawn(function()
    local ok, reason = pcall(flush, self, runtime, now)
    self.running = false
    if not ok then error(reason) end
  end)
end

return bridge
