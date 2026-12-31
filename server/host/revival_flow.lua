local constants = require("common.core.constants")
local registry = require("server.rules.session_registry")
local kill_settlement = require("server.rules.kill_settlement")
local kill_coordinator = require("server.host.kill_coordinator")
local profile_store = require("server.rules.profile_store")

local revival_flow = {}
local Methods = {}
Methods.__index = Methods

function revival_flow.new(progression)
  return setmetatable({
    progression = progression, entries = {}, order = 0, kills = kill_coordinator.new(progression),
  }, Methods)
end

function Methods:next_hit_order()
  self.order = self.order + 1
  return self.order
end

function Methods:awaiting_freeze(entryId, hitOrder)
  local entry = self.entries[entryId]
  return entry and entry.hitOrder and entry.hitOrder < hitOrder and (entry.awaitingKillConfirm or entry.freeze)
end

function Methods:reconcile_kills(runtime, session)
  self.kills:reconcile_session(runtime, session)
end

function Methods:settle_unpersisted_kill(runtime, event)
  local victim = event.victim
  local current = victim and runtime.registry
    and runtime.registry.sessionsByAccount[victim.accountKey] or nil
  if current and current.voyageId == victim.voyageId and current.combat then
    victim.combat.streak = current.combat.streak or victim.combat.streak
    victim.combat.growth = current.combat.growth or victim.combat.growth
  end
  local order = event.hitOrder or self:next_hit_order()
  event.hitOrder = order
  return self.kills:on_sunk(runtime, event, order)
end

local function waiting(session)
  return {
    accountKey = session.accountKey, entryId = session.entryId, deathId = session.combat.death.id,
    requests = {}, retryAt = 0, pauses = {}, pauseWriting = false, pauseRetryAt = 0, retryCounts = {},
  }
end

local function next_retry_at(bridge, entry, operation, identity, sharedRetryAfterSeconds)
  entry.retryCounts[operation] = (entry.retryCounts[operation] or 0) + 1
  local key = table.concat({
    tostring(entry.accountKey or ""),
    tostring(identity or entry.deathId or entry.entryId or ""),
    "revive",
    tostring(operation),
  }, ":")
  return bridge:_settlement_retry_at(key, entry.retryCounts[operation], sharedRetryAfterSeconds)
end

local function write_pause(self, runtime, session, entry)
  local pending = entry.pauses[1]
  if not pending then return end
  entry.pauseWriting = true
  self.progression:write(runtime, session, function(ledger, params, now)
    return ledger:set_revival_pause(params, now)
  end, pending.params, function(result)
    entry.pauseWriting = false
    local complete = pending.complete
    pending.complete = nil
    if self.entries[entry.entryId] ~= entry then return end
    if complete then complete({ accepted = result.ok, reason = result.reason }) end
    if result.ok then
      if entry.pauses[1] == pending then table.remove(entry.pauses, 1) end
      entry.pauseRetryAt = 0
      entry.retryCounts.pause = nil
      if #entry.pauses > 0 then write_pause(self, runtime, session, entry) end
    else
      entry.pauseRetryAt = next_retry_at(
        self.progression.bridge, entry, "pause", entry.deathId, result.sharedRetryAfterSeconds
      )
    end
  end)
end

local function pause(self, runtime, session, entry, changes, complete)
  changes.deathId = session.combat.death.id
  entry.pauseSequence = (entry.pauseSequence or 0) + 1
  changes.pauseRequestId = entry.pauseSequence
  entry.pauses[#entry.pauses + 1] = { params = changes, complete = complete }
  if #entry.pauses == 1 and not entry.writing and not entry.pauseWriting
    and not entry.awaitingKillConfirm
    and self.progression.bridge:_now() >= entry.pauseRetryAt then
    write_pause(self, runtime, session, entry)
  end
end

function Methods:recover(runtime, session, profile)
  local entry = waiting(session)
  self.entries[session.entryId] = entry
  if session.combat.death.settling then
    entry.spawn = profile.revivalSpawn
  elseif session.combat.death.paused then
    pause(self, runtime, session, entry, { offline = false, shopOpen = false, purchaseOpen = false })
  end
  self.kills:reconcile_session(runtime, session)
end

function Methods:connection(runtime, session, connected)
  local entry = self.entries[session.entryId]
  if entry and session.combat and session.combat.death and not entry.spawn then
    pause(self, runtime, session, entry, { offline = not connected })
  end
  if connected then self.kills:reconcile_session(runtime, session) end
end

function Methods:prepare_leave(session)
  local entry = self.entries[session.entryId]
  self.entries[session.entryId] = nil
  local finishKills, prerequisite = self.kills:prepare_leave(session, entry and entry.awaitingKillConfirm)
  if not finishKills and not entry then return end
  return function(now)
    local lease = self.progression.bridge.store:get_active_lease(session.accountKey)
    if not lease or lease.entryId ~= session.entryId then return end
    if finishKills then
      local failure = finishKills(lease, now)
      if failure then return failure end
    end
    if not entry then return end
    local ledger = self.progression.ledger
    if entry.spawn then
      if not entry.confirmAt or lease.profile.revivalSpawn.spawnedConfirmed then return end
      local result = ledger:confirm_revival_spawn({
        accountKey = session.accountKey, entryId = session.entryId, voyageId = entry.spawn.voyageId,
      }, entry.confirmAt)
      if not result.ok then return profile_store.failure_receipt(entry.spawn.voyageId, result) end
      return
    end
    local death, source = kill_settlement.find_victim_death(lease.profile, entry.deathId)
    if source == "deathHistory" then return end
    local flow = entry.awaitingKillConfirm
    if not death and (not flow or flow.cancelled) then
      if not entry.freezeData then return end
      local frozen = entry.freezeData
      frozen.accountKey, frozen.entryId = session.accountKey, session.entryId
      local result = ledger:record_pending_death(frozen, now)
      if not result.ok then return profile_store.failure_receipt(entry.deathId, result) end
    end
    local result = ledger:set_revival_pause({
      accountKey = session.accountKey, entryId = session.entryId, deathId = entry.deathId, offline = true,
      pauseRequestId = "leave",
    }, now)
    if not result.ok then return profile_store.failure_receipt(result.opId or entry.deathId, result) end
  end, prerequisite
end

local function freeze(self, runtime, session, entry, _now)
  entry.writing = true
  self.progression:write(runtime, session, function(ledger, params, at)
    return ledger:record_pending_death(params, at)
  end, entry.freeze, function(result)
    entry.writing = false
    if result.ok then
      entry.freeze = nil
      entry.retryCounts.freeze = nil
    else
      entry.retryAt = next_retry_at(self.progression.bridge, entry, "freeze", entry.deathId, result.sharedRetryAfterSeconds)
    end
  end)
end

function Methods:sunk(runtime, event)
  local victim = event.victim
  local state = victim.combat
  if not state or not state.growth or not state.death then return end
  local previous = self.entries[victim.entryId]
  if previous and previous.deathId == state.death.id then return end
  local entry = waiting(victim)
  self.entries[victim.entryId] = entry
  entry.hitOrder = event.hitOrder or self:next_hit_order()
  self.order = math.max(self.order, entry.hitOrder)

  local current = registry.get_session(runtime.registry, victim.accountKey)
  if current and current.voyageId == victim.voyageId then state.streak = current.combat.streak end
  entry.freezeData = {
    deathId = state.death.id, voyageId = victim.voyageId, hitOrder = entry.hitOrder,
    reviveAtSeconds = state.death.reviveAt,
    frozenBounty = kill_settlement.current_bounty(state.growth.level, state.streak or 0),
  }
  entry.awaitingKillConfirm = self.kills:on_sunk(runtime, event, entry.hitOrder)
  if not entry.awaitingKillConfirm then
    entry.freeze = entry.freezeData
    freeze(self, runtime, victim, entry, event.time)
  end
  if victim.state == constants.SESSION_STATE.DISCONNECTED then
    self:connection(runtime, victim, false)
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
    return pause(self, runtime, session, entry, { shopOpen = intent.open }, complete)
  end
  entry.requests[#entry.requests + 1] = {
    route = intent.route, requestId = intent.operationId, deathId = intent.deathId,
    receiveSeq = #entry.requests + 1, complete = complete,
  }
end

local function settle(self, runtime, session, entry, _now)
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
      for _, pending in ipairs(entry.pauses) do
        if pending.complete then pending.complete({ accepted = false, reason = "death_already_settled" }) end
      end
      entry.pauses = {}
      entry.pauseWriting = false
      entry.pauseRetryAt = 0
      entry.retryCounts.settle = nil
    elseif not result.ok then
      entry.retryAt = next_retry_at(self.progression.bridge, entry, "settle", entry.deathId, result.sharedRetryAfterSeconds)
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

local function confirm_spawn(self, runtime, session, entry, _now)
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
      entry.retryCounts.confirm_spawn = nil
      local player = runtime.playersByAccount and runtime.playersByAccount[session.accountKey] or nil
      local okHook, hook = pcall(function()
        return runtime.hooks and runtime.hooks.onReviveConfirmed
      end)
      if okHook and type(hook) == "function" then
        pcall(hook, runtime, player, session, result)
      end
    else
      entry.retryAt = next_retry_at(
        self.progression.bridge, entry, "confirm_spawn", entry.spawn and entry.spawn.voyageId, result.sharedRetryAfterSeconds
      )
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
    if result.action == "waiting_berth" then
      entry.retryCounts.spawn = nil
    end
    entry.retryAt = next_retry_at(self.progression.bridge, entry, "spawn", entry.spawn.voyageId)
    return
  end
  entry.retryCounts.spawn = nil
  entry.confirmAt = now
  confirm_spawn(self, runtime, result.session, entry, now)
end

function Methods:step(runtime, now)
  for _, entry in pairs(self.entries) do
    local session = registry.get_session(runtime.registry, entry.accountKey)
    if session and session.entryId == entry.entryId then
      local active = session.state == constants.SESSION_STATE.ACTIVE
      local disconnected = session.state == constants.SESSION_STATE.DISCONNECTED
      local death = session.combat and session.combat.death
      if entry.awaitingKillConfirm then
        local lease = self.progression.bridge.store:get_active_lease(session.accountKey)
        local profile = lease and lease.profile
        if kill_settlement.find_victim_death(profile, entry.deathId) then
          entry.awaitingKillConfirm = nil
        elseif entry.awaitingKillConfirm.cancelled then
          entry.awaitingKillConfirm = nil
          entry.freeze = entry.freezeData
        end
      end
      if (active or disconnected) and not entry.awaitingKillConfirm
        and not entry.writing and entry.freeze and now >= entry.retryAt then
        freeze(self, runtime, session, entry, now)
      end
      if #entry.pauses > 0 and not entry.writing and not entry.pauseWriting and not entry.freeze
        and not entry.awaitingKillConfirm and now >= entry.pauseRetryAt then
        write_pause(self, runtime, session, entry)
      end
      if active and not entry.awaitingKillConfirm and not entry.writing and not entry.pauseWriting
        and #entry.pauses == 0
        and now >= entry.retryAt then
        if entry.confirmAt then
          confirm_spawn(self, runtime, session, entry, now)
        elseif entry.spawn then
          try_spawn(self, runtime, session, entry, now)
        elseif #entry.requests > 0 or (death and not death.paused and now >= death.reviveAt) then
          settle(self, runtime, session, entry, now)
        end
      end
    end
  end
  self.kills:step(runtime, now)
end

return revival_flow
