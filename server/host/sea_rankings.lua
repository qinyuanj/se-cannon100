local constants = require("common.core.constants")
local bounty = require("common.domain.bounty_rules")
local sea = require("common.protocol.sea_protocol")
local leaderboard = require("server.rules.live_leaderboard")
local area = require("server.rules.area_sync")

local rankings = {}
rankings.__index = rankings

function rankings.new()
  return setmetatable({ board = leaderboard.new(), subscribers = {}, cache = {} }, rankings)
end

function rankings:enter(session, now)
  local growth = session.combat.growth
  self.board:enter_player({
    accountKey = session.accountKey, playerId = session.playerId, displayName = session.displayName,
    streak = session.combat.streak, earnedBounty = session.combat.bountyEarned,
    level = growth and growth.level or 1, alive = session.combat.death == nil,
  }, now)
end

function rankings:sunk(runtime, event)
  local victim = event.victim
  local killer = runtime.registry.sessionsByAccount[event.attacker]
  local deathId = victim.combat.death.id
  if not killer or killer.entryId ~= event.attackerEntryId or killer.accountKey == victim.accountKey
    or event.selfInflicted or event.cause == "ram_self" then
    return self.board:record_self_death({
      deathId = deathId,
      accountKey = victim.accountKey,
      nowSeconds = event.time,
    })
  end
  local productionAi = killer.actorKind == constants.ACTOR_KINDS.PRODUCTION_AI
  local record = {
    deathId = deathId, killerAccountKey = killer.accountKey, victimAccountKey = victim.accountKey,
    sameVoyage = not event.attackerVoyageId or event.attackerVoyageId == killer.voyageId,
    nowSeconds = event.time,
    deferCredit = not productionAi,
  }
  if not productionAi then
    record.xpQuarters = 0
  end
  return self.board:record_kill(record)
end

function rankings:revive(ship, now)
  self.board:revive_player({ accountKey = ship.accountKey, newLevel = ship.combat.growth.level, nowSeconds = now })
  self.board:confirm_earned_bounty(ship.accountKey, ship.combat.bountyEarned or 0, now)
end

function rankings:leave(key)
  self.subscribers[key] = nil
  self.board:leave_player(key)
end

local function changed(before, after)
  if not before then return true end
  for key, value in pairs(after) do
    if before[key] ~= value then return true end
  end
  return false
end

local function cached_rows(self, sub, version)
  local hud = sub.mode == "hud"
  local key = hud and "hud" or sub.tabId
  local cached = self.cache[key]
  if cached and cached.version == version then return cached.rows end
  local source = hud and self.board:get_top_bounty() or self.board:get_board(sub.tabId)
  local rows = {}
  for i, row in ipairs(source) do rows[i] = sea.stats_row(row, sub.mode) end
  self.cache[key] = { version = version, rows = rows }
  return rows
end

local function changed_rows(previous, rows)
  if not previous then return rows end
  local delta = {}
  for i, row in ipairs(rows) do
    if changed(previous[i], row) then delta[#delta + 1] = row end
  end
  if #delta > 0 or #previous ~= #rows then return delta end
end

local function publish(self, runtime, session, sub)
  if not sub then return end
  local version = self.board:get_version()
  if version == sub.version then return end
  local rows = cached_rows(self, sub, version)
  local delta = changed_rows(sub.rows, rows)
  if not delta then return end
  local message = sea.build_stats_sync(session, sub, delta, #rows, version)
  sub.rows, sub.version = rows, version
  runtime:send_message(session.accountKey, message)
end

function rankings:request(runtime, session, msg)
  local key = session.accountKey
  local subs = self.subscribers[key]
  if not subs or subs.epoch ~= session.connectionEpoch then
    subs = { epoch = session.connectionEpoch }
    self.subscribers[key] = subs
  end
  if msg.mode ~= "hud" then subs.realtime = nil end
  if msg.mode ~= "realtime" and msg.mode ~= "hud" then return end
  local sub = { requestId = msg.requestId, mode = msg.mode, tabId = msg.tabId or bounty.BOARDS.BOUNTY }
  subs[msg.mode] = sub
  publish(self, runtime, session, sub)
end

function rankings:refresh_overheads(runtime)
  local version = self.board:get_version()
  if self.overheadVersion == version then return end
  self.overheadVersion = version
  for key, session in pairs(runtime.registry.sessionsByAccount) do
    if session.voyageId and runtime.areaState.objects[session.voyageId] then
      local row = self.board:get_player_snapshot(key)
      if row then area.update_overhead(runtime.areaState, session.voyageId, sea.overhead(row)) end
    end
  end
end

local function broadcast(runtime, events)
  if #events == 0 then return end
  for key in pairs(runtime.playersByAccount) do
    local session = runtime.registry.sessionsByAccount[key]
    if session and session.state == constants.SESSION_STATE.ACTIVE then
      runtime:send_message(key, sea.build_kill_broadcast(session, events))
    end
  end
end

function rankings:flush(runtime)
  local version = self.board:get_version()
  if self.version == version then return end
  self.version = version
  self:refresh_overheads(runtime)
  broadcast(runtime, self.board:drain_broadcasts())
  for key, subs in pairs(self.subscribers) do
    local session = runtime.registry.sessionsByAccount[key]
    if session and session.connectionEpoch == subs.epoch and session.state == constants.SESSION_STATE.ACTIVE then
      publish(self, runtime, session, subs.hud)
      publish(self, runtime, session, subs.realtime)
    end
  end
end

return rankings
