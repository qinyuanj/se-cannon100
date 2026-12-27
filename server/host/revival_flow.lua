local constants = require("common.m0.constants")
local registry = require("server.rules.session_registry")
local growth = require("common.m2.growth")
local kill_settlement = require("server.rules.kill_settlement")
local kill_coordinator = require("server.host.kill_coordinator")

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

function Methods:reconcile_kills(runtime, session)
  self.kills:reconcile_session(runtime, session)
end

local function waiting(session)
  return {
    accountKey = session.accountKey, entryId = session.entryId, deathId = session.combat.death.id,
    requests = {}, retryAt = 0, pauses = {}, pauseWriting = false, pauseRetryAt = 0,
  }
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
      if #entry.pauses > 0 then write_pause(self, runtime, session, entry) end
    else
      entry.pauseRetryAt = self.progression.bridge:_now() + constants.SYNC_RETRY_INTERVAL_SECONDS
    end
  end)
end

local function pause(self, runtime, session, entry, changes, complete)
  changes.deathId = session.combat.death.id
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

function Methods:connection(runtime, session, connected, leaving)
  local entry = self.entries[session.entryId]
  if entry and session.combat and session.combat.death and not entry.spawn then
    pause(self, runtime, session, entry, { offline = not connected })
  end
  if connected and not leaving then
    self.kills:reconcile_session(runtime, session)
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
      entry.frozen = true
    else
      entry.retryAt = now + constants.SYNC_RETRY_INTERVAL_SECONDS
    end
  end)
end

function Methods:sunk(runtime, event)
  local victim = event.victim
  local state = victim.combat
  if not state or not state.growth or not state.death then return end
  local hitOrder = event.hitOrder or self:next_hit_order()
  if event.hitOrder and event.hitOrder > self.order then self.order = event.hitOrder end
  local existing = self.entries[victim.entryId]
  local entry = (existing and existing.deathId == state.death.id) and existing or waiting(victim)
  self.entries[victim.entryId] = entry
  entry.hitOrder = hitOrder
  local info = growth.level_info(state.growth.level)
  -- 同物理步内本船可能先击沉对手再被击沉，冻结赏格须取注册表当前最新连杀。
  local currentVictim = registry.get_session(runtime.registry, victim.accountKey)
  local streakNow = (currentVictim and currentVictim.combat and currentVictim.combat.streak)
    or state.streak or 0
  local value = kill_settlement.bounty_amount(info.baseBounty, streakNow)
  entry.freezeData = {
    deathId = state.death.id, voyageId = victim.voyageId, hitOrder = hitOrder,
    reviveAtSeconds = state.death.reviveAt, frozenBounty = value,
  }
  local attacker = registry.get_session(runtime.registry, event.attacker)
  local selfKill = event.selfInflicted == true or event.cause == "ram_self"
    or type(event.attacker) ~= "string" or event.attacker == victim.accountKey
  local attackerLease = (not selfKill and attacker)
    and self.progression.bridge.store:get_active_lease(attacker.accountKey) or nil
  local hasKillerLease = attackerLease ~= nil and attacker ~= nil
    and attackerLease.entryId == attacker.entryId
    and (event.attackerEntryId == nil or attacker.entryId == event.attackerEntryId)
    and attacker.combat ~= nil and attacker.combat.growth ~= nil

  if hasKillerLease then
    -- 对手击沉且甲有合法持档：乙档 pendingDeath 与待发确认合并进第 2 步原子写入，落盘前不结算。
    entry.awaitingKillConfirm = true
  elseif not (entry.frozen or entry.freeze) then
    -- 自损或无合法持档击沉方：沿用独立 death_freeze。
    entry.freeze = entry.freezeData
    freeze(self, runtime, victim, entry, event.time)
  end
  if victim.state == constants.SESSION_STATE.DISCONNECTED then
    self:connection(runtime, victim, false)
  end
  self.kills:on_sunk(runtime, event, entry.hitOrder)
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
      for _, pending in ipairs(entry.pauses) do
        if pending.complete then pending.complete({ accepted = false, reason = "death_already_settled" }) end
      end
      entry.pauses = {}
      entry.pauseWriting = false
      entry.pauseRetryAt = 0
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
    if session and session.entryId == entry.entryId then
      local active = session.state == constants.SESSION_STATE.ACTIVE
      local disconnected = session.state == constants.SESSION_STATE.DISCONNECTED
      local death = session.combat and session.combat.death
      if entry.awaitingKillConfirm then
        local lease = self.progression.bridge.store:get_active_lease(session.accountKey)
        local profile = lease and lease.profile
        if kill_settlement.find_victim_death(profile, entry.deathId) then
          entry.awaitingKillConfirm = false
          entry.frozen = true
        else
          local flow = self.kills:find_flow(entry.deathId)
          if flow and flow.cancelled and not (entry.frozen or entry.freeze) then
            entry.awaitingKillConfirm = false
            entry.freeze = entry.freezeData
            freeze(self, runtime, session, entry, now)
          end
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
