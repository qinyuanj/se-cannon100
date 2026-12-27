local constants = require("common.m0.constants")
local registry = require("server.rules.session_registry")
local growth = require("common.m2.growth")

local revival_flow = {}
local Methods = {}
Methods.__index = Methods

function revival_flow.new(progression)
  return setmetatable({ progression = progression, entries = {}, order = 0 }, Methods)
end

local function waiting(session)
  return {
    accountKey = session.accountKey, entryId = session.entryId, deathId = session.combat.death.id,
    requests = {}, retryAt = 0,
  }
end

local function pause(self, runtime, session, changes, complete)
  changes.deathId = session.combat.death.id
  self.progression:write(runtime, session, function(ledger, params, now)
    return ledger:set_revival_pause(params, now)
  end, changes, function(result)
    if complete then complete({ accepted = result.ok, reason = result.reason }) end
  end)
end

function Methods:recover(runtime, session, profile)
  local entry = waiting(session)
  self.entries[session.entryId] = entry
  if session.combat.death.settling then
    entry.spawn = profile.revivalSpawn
  elseif session.combat.death.paused then
    pause(self, runtime, session, { pauseReasons = {} })
  end
end

function Methods:connection(runtime, session, connected, leaving)
  local entry = self.entries[session.entryId]
  if not entry then return end
  if session.combat.death and not entry.spawn then
    pause(self, runtime, session, { offline = not connected })
  end
  if leaving then self.entries[session.entryId] = nil end
end

local function freeze(self, runtime, session, entry, now)
  entry.writing = true
  self.progression:write(runtime, session, function(ledger, params, at)
    return ledger:record_pending_death(params, at)
  end, entry.freeze, function(result)
    entry.writing = false
    if result.ok then
      entry.freeze = nil
    else
      entry.retryAt = now + constants.SYNC_RETRY_INTERVAL_SECONDS
    end
  end)
end

local function bounty(base, streak)
  if streak >= 10 then return base * streak end
  return base * math.max(2, streak + 1) // 2
end

function Methods:sunk(runtime, event)
  local victim = event.victim
  local state = victim.combat
  if not state.growth then return end
  local entry = waiting(victim)
  self.entries[victim.entryId] = entry
  self.order = self.order + 1
  local info = growth.level_info(state.growth.level)
  local value = bounty(info.baseBounty, state.streak or 0)
  entry.freeze = {
    deathId = state.death.id, voyageId = victim.voyageId, hitOrder = self.order,
    reviveAtSeconds = state.death.reviveAt, frozenBounty = value,
  }
  freeze(self, runtime, victim, entry, event.time)
  if victim.state == constants.SESSION_STATE.DISCONNECTED then
    self:connection(runtime, victim, false)
  end
  local attacker = registry.get_session(runtime.registry, event.attacker)
  if attacker and attacker.accountKey ~= victim.accountKey and attacker.entryId == event.attackerEntryId
    and attacker.combat.growth then
    self.progression:credit_reward(runtime, attacker, {
      eventType = "kill", businessId = state.death.id, hitOrder = self.order,
      xpQuarters = info.killXp * 4, beri = value,
    })
  end
end

function Methods:submit(runtime, session, intent, complete)
  local entry = self.entries[session.entryId]
  if not entry or not session.combat.death or intent.deathId ~= entry.deathId then
    return complete({ accepted = false, reason = "stale_death" })
  end
  if entry.spawn or entry.confirmAt then
    return complete({ accepted = false, reason = "death_already_settled" })
  end
  if intent.action == "shop" then
    return pause(self, runtime, session, { shopOpen = intent.open }, complete)
  end
  entry.requests[#entry.requests + 1] = {
    route = intent.route, requestId = intent.operationId, deathId = intent.deathId,
    receiveSeq = #entry.requests + 1, complete = complete,
  }
end

local function settle(self, runtime, session, entry, now)
  local requests = entry.requests
  entry.requests, entry.writing = {}, true
  entry.nextVoyage = entry.nextVoyage or registry.next_voyage_id(runtime.registry)
  for _, request in ipairs(requests) do request.newVoyageId = entry.nextVoyage end
  self.progression:write(runtime, session, function(ledger, params, at)
    return ledger:tick_revival(params, at)
  end, {
    deathId = entry.deathId, activeRequests = requests, newVoyageId = entry.nextVoyage,
  }, function(result)
    entry.writing = false
    if result.ok and result.settled then
      entry.spawn = result.profile.revivalSpawn
    elseif not result.ok then
      entry.retryAt = now + constants.SYNC_RETRY_INTERVAL_SECONDS
    end
    for _, request in ipairs(requests) do
      if result.settled and result.opResult and result.opResult.requestId == request.requestId then
        request.complete({ accepted = true })
      else
        local reason = result.settled and "death_already_settled" or "insufficient_revive_count"
        request.complete({ accepted = false, reason = result.ok and reason or result.reason })
      end
    end
  end)
end

local function confirm_spawn(self, runtime, session, entry, now)
  entry.writing = true
  self.progression.bridge:enqueue_write(runtime, {
    accountKey = session.accountKey, entryId = session.entryId, voyageId = session.voyageId,
  }, function(_, params)
    return self.progression.ledger:confirm_revival_spawn(params, entry.confirmAt)
  end, function(result)
    entry.writing = false
    if self.entries[entry.entryId] ~= entry then return end
    if result.ok then
      self.entries[entry.entryId] = nil
    else
      entry.retryAt = now + constants.SYNC_RETRY_INTERVAL_SECONDS
    end
  end)
end

local function try_spawn(self, runtime, session, entry, now)
  local lease = self.progression.bridge.store:get_active_lease(session.accountKey)
  if not lease or lease.entryId ~= session.entryId then return end
  local result = runtime:respawn(session, {
    deathId = entry.deathId, voyageId = entry.spawn.voyageId,
    shieldDurationSeconds = entry.spawn.shieldDurationSeconds, profile = lease.profile,
  }, now)
  if result.action ~= "spawned" then
    entry.retryAt = now + constants.SYNC_RETRY_INTERVAL_SECONDS
    return
  end
  entry.confirmAt = now
  confirm_spawn(self, runtime, result.session, entry, now)
end

function Methods:step(runtime, now)
  for _, entry in pairs(self.entries) do
    local session = registry.get_session(runtime.registry, entry.accountKey)
    if session and session.entryId == entry.entryId and session.state == constants.SESSION_STATE.ACTIVE
      and not entry.writing and now >= entry.retryAt then
      local death = session.combat.death
      if entry.freeze then
        freeze(self, runtime, session, entry, now)
      elseif entry.confirmAt then
        confirm_spawn(self, runtime, session, entry, now)
      elseif entry.spawn then
        try_spawn(self, runtime, session, entry, now)
      elseif #entry.requests > 0 or (death and not death.paused and now >= death.reviveAt) then
        settle(self, runtime, session, entry, now)
      end
    end
  end
end

return revival_flow
