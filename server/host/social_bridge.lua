local constants = require("common.core.constants")
local catalog = require("common.domain.activity_catalog")
local sea = require("common.protocol.sea_protocol")
local settlement = require("server.rules.activity_settlement")
local cancel = require("server.rules.profile_schema").CANCEL_REASON
local disconnect = require("server.host.host_utils").disconnect_list

local bridge = {}
bridge.__index = bridge

local function query(service, method, player)
  if not service or not service[method] then return nil end
  local ok, value = pcall(service[method], service, player)
  if ok then return value end
end

local function service(name)
  local ok, result = pcall(game.GetService, game, name)
  if ok then return result end
end

function bridge.new(profiles)
  return setmetatable({
    profiles = profiles, social = service("SocialService"), commodity = service("CommodityService"), players = {},
  }, bridge)
end

local function invite_count(self, player)
  if query(self.social, "IsShareStatsReady", player) ~= true then return end
  local count = query(self.social, "GetMapShareEnterCount", player)
  if math.type(count) == "integer" and count >= 0 then return count end
end

local function observe(self, player)
  local count = invite_count(self, player)
  return {
    serverTimeSeconds = self.profiles:_now(),
    shareStatsReady = count ~= nil,
    mapShareEnterCount = count,
    liked = query(player, "IsMapLiked"), favorite = query(player, "IsMapFavorited"),
    isInFanClub = query(player, "IsInFanClub") == true,
    fanClubLevel = query(self.commodity, "GetFanClubLevel", player) or 0,
  }
end

local function commit(store, params, now)
  local lease = store:get_active_lease(params.accountKey)
  if not lease or lease.entryId ~= params.entryId then return { ok = false } end
  -- 先在独立快照判重。重放、普通刷新和重复通知不占用云存档写配额。
  local changed, reason = params.mutator(lease.profile)
  if not changed then return { ok = true, profile = lease.profile, opResult = reason } end
  return store:apply_account_mutation(params, now)
end

local function publish(self, runtime, session, state, requestId, result)
  state.version = state.version + 1
  local message = sea.build_activity_sync(session, requestId, state.version, settlement.view(result.profile),
    state.context, catalog.utc8_day_key(self.profiles:_now()), result.opResult)
  runtime:send_message(session.accountKey, message)
end

local function track_retry(self, state, params, result)
  local renewing = result.notDispatched and result.reason == cancel.LEASE_RENEW_FAILED
  if result.ok or not (result.retryable or renewing) or (params.requestId and not result.readbackRequired) then
    state.pending[params.opId] = nil
    return
  end
  params.attempt = (params.attempt or 0) + 1
  local delay = renewing and result.retryAfterSeconds or result.sharedRetryAfterSeconds
  params.retryAt = self.profiles:_settlement_retry_at(params.opId, params.attempt, delay)
  state.pending[params.opId] = params
end

local function enqueue(self, runtime, state, params)
  local requestId = params.requestId
  params.retryAt = nil
  self.profiles:enqueue_write(runtime, params, commit, function(result, valid)
    track_retry(self, state, params, result)
    local current = runtime.registry.sessionsByAccount[params.accountKey]
    if not valid or not current then return end
    if result.sessionProfileData then runtime:apply_profile(current, result.sessionProfileData) end
    if current.state ~= constants.SESSION_STATE.ACTIVE or current.connectionEpoch ~= params.epoch then return end
    if result.ok then
      publish(self, runtime, current, state, requestId, result)
    elseif requestId then
      local lease = self.profiles.store:get_active_lease(params.accountKey)
      publish(self, runtime, current, state, requestId, { profile = lease.profile, opResult = "save_failed" })
    end
  end)
end

function bridge:request(runtime, session, request, event)
  local key = session.accountKey
  local state = self.players[key]
  if not state then return end
  local input = observe(self, state.player)
  if event then
    input.serverTimeSeconds = event.serverTimeSeconds or input.serverTimeSeconds
    input.task, input.mapId, input.sessionId = event.task, event.mapId, event.sessionId
    if event.level then input.fanClubLevel, input.isInFanClub = event.level, event.level > 0 end
  end
  if request then input.action = request.action end
  state.context, state.day = input, catalog.utc8_day_index(input.serverTimeSeconds)
  state.serial = state.serial + 1
  enqueue(self, runtime, state, {
    accountKey = key, entryId = session.entryId, opId = session.entryId .. ":activity:" .. state.serial,
    epoch = state.epoch, requestId = request and request.requestId,
    mutator = function(draft) return settlement.apply(draft, input) end,
  })
end

local function connect(connections, signal, callback)
  if signal then connections[#connections + 1] = signal:Connect(callback) end
end

local function notify(self, runtime, player, event)
  if not player then return end
  local key = tostring(player.UserId)
  local session = runtime.registry.sessionsByAccount[key]
  local state = self.players[key]
  if not state or state.player ~= player or not session or session.entryId ~= state.entryId then return end
  if session.state == constants.SESSION_STATE.ACTIVE then
    self:request(runtime, session, nil, event)
  elseif session.state == constants.SESSION_STATE.RECOVERING and event and (event.mapId or event.task == "subscribe") then
    event.serverTimeSeconds = self.profiles:_now()
    state.early[#state.early + 1] = event
  end
end

function bridge:listen(runtime)
  connect(runtime.serviceConnections, self.social and self.social.ShareMap, function(player, mapId, sessionId)
    if mapId == game.PlaceId then notify(self, runtime, player, { mapId = mapId, sessionId = sessionId }) end
  end)
  connect(runtime.serviceConnections, self.commodity and self.commodity.FanClubStatusChanged, function(player, _, level)
    notify(self, runtime, player, { level = level })
  end)
end

function bridge:leave(key)
  local state = self.players[key]
  if state then disconnect(state.connections) end
  self.players[key] = nil
end

function bridge:stop()
  for _, state in pairs(self.players) do disconnect(state.connections) end
end

function bridge:prepare_leave(session)
  local state = self.players[session.accountKey]
  if not state then return end
  -- 前序队列可能在退局后才报告写失败。释放前仍用原入场、原日期、原回执号重试。
  return function(now)
    for id, params in pairs(state.pending) do
      local result = commit(self.profiles.store, params, now)
      if not result.ok then return result end
      state.pending[id] = nil
    end
  end
end

local POLL_SECONDS = 5

local function resume(self, runtime, session, state, now)
  for _, params in pairs(state.pending) do
    if params.retryAt and now >= params.retryAt then
      params.requestId, params.epoch = nil, state.epoch
      enqueue(self, runtime, state, params)
    end
  end
  -- 平台没有邀新统计就绪回调。定期只读去重人数，变化或跨日才重投活动快照。
  if now < state.nextPoll then return end
  state.nextPoll = now + POLL_SECONDS
  if catalog.utc8_day_index(now) ~= state.day or invite_count(self, state.player) ~= state.context.mapShareEnterCount then
    self:request(runtime, session)
  end
end

function bridge:step(runtime, now)
  for key, state in pairs(self.players) do
    local session = runtime.registry.sessionsByAccount[key]
    if session and session.state == constants.SESSION_STATE.ACTIVE then resume(self, runtime, session, state, now) end
  end
end

local function listen_player(self, runtime, player, connections)
  local function permanent(signal, id)
    connect(connections, signal, function(_, value)
      if value == 1 then notify(self, runtime, player, { task = id }) end
    end)
  end
  permanent(player.MapLikeChanged, "like")
  permanent(player.MapFavoriteChanged, "favorite")
  permanent(player.AuthorSubscribeChanged, "subscribe")
  connect(connections, player.InFanClubChanged, function() notify(self, runtime, player) end)
end

function bridge:enter(runtime, player, session)
  if not player then return end
  local key = session.accountKey
  local state = self.players[key]
  if not state or state.epoch ~= session.connectionEpoch or state.player ~= player then
    self:leave(key)
    state = {
      player = player, entryId = session.entryId, epoch = session.connectionEpoch, connections = {},
      version = 0, serial = state and state.serial or 0, pending = state and state.pending or {},
      early = state and state.early or {},
    }
    self.players[key] = state
    listen_player(self, runtime, player, state.connections)
  end
  if session.state ~= constants.SESSION_STATE.ACTIVE or state.nextPoll then return end
  state.nextPoll = self.profiles:_now() + POLL_SECONDS
  for _, event in ipairs(state.early) do self:request(runtime, session, nil, event) end
  state.early = {}
  self:request(runtime, session)
end

return bridge
