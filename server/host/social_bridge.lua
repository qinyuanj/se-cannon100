local constants = require("common.core.constants")
local catalog = require("common.domain.activity_catalog")
local sea = require("common.protocol.sea_protocol")
local settlement = require("server.rules.activity_settlement")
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

local function observe(self, player)
  local ready = query(self.social, "IsShareStatsReady", player) == true
  local count
  if ready then count = query(self.social, "GetMapShareEnterCount", player) end
  return {
    serverTimeSeconds = self.profiles:_now(),
    shareStatsReady = ready and math.type(count) == "integer" and count >= 0,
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

local function publish(runtime, session, state, input, result)
  if result.sessionProfileData then runtime:apply_profile(session, result.sessionProfileData) end
  state.version = state.version + 1
  local message = sea.build_activity_sync(session, input.requestId, state.version, settlement.view(result.profile),
    input, catalog.utc8_day_key(input.serverTimeSeconds), result.opResult)
  runtime:send_message(session.accountKey, message)
end

function bridge:request(runtime, session, request, event)
  local key = session.accountKey
  local state = self.players[key]
  if not state then return end
  local input = observe(self, state.player)
  if event then
    input.task, input.mapId, input.sessionId = event.task, event.mapId, event.sessionId
    if event.level then input.fanClubLevel, input.isInFanClub = event.level, event.level > 0 end
  end
  if request then input.requestId, input.action = request.requestId, request.action end
  state.serial = state.serial + 1
  local params = {
    accountKey = key, entryId = session.entryId, opId = session.entryId .. ":activity:" .. state.serial,
    mutator = function(draft) return settlement.apply(draft, input) end,
  }
  self.profiles:enqueue_write(runtime, params, commit, function(result, valid)
    local current = runtime.registry.sessionsByAccount[key]
    if valid and result.ok and current and current.state == constants.SESSION_STATE.ACTIVE
      and current.connectionEpoch == state.epoch and self.players[key] == state then
      publish(runtime, current, state, input, result)
    end
  end)
end

local function connect(connections, signal, callback)
  if signal then connections[#connections + 1] = signal:Connect(callback) end
end

local function notify(self, runtime, player, event)
  if not player then return end
  local key = tostring(player.UserId)
  local session = runtime.registry.sessionsByAccount[key]
  local state = self.players[key]
  if state and state.player == player and session and session.state == constants.SESSION_STATE.ACTIVE then
    self:request(runtime, session, nil, event)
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
  for key in pairs(self.players) do self:leave(key) end
end

function bridge:enter(runtime, player, session)
  if not player or session.actorKind ~= constants.ACTOR_KINDS.PLAYER then return end
  local key = session.accountKey
  local connections = {}
  self.players[key] = {
    player = player, epoch = session.connectionEpoch, version = 0, serial = 0, connections = connections,
  }
  local function permanent(signal, id)
    connect(connections, signal, function(_, value)
      if value == 1 then notify(self, runtime, player, { task = id }) end
    end)
  end
  permanent(player.MapLikeChanged, "like")
  permanent(player.MapFavoriteChanged, "favorite")
  permanent(player.AuthorSubscribeChanged, "subscribe")
  connect(connections, player.InFanClubChanged, function() notify(self, runtime, player) end)
  self:request(runtime, session)
end

return bridge
