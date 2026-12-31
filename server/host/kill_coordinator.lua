local registry = require("server.rules.session_registry")
local constants = require("common.core.constants")
local schema = require("server.rules.profile_schema")
local revival = require("server.rules.revival")
local settlement = require("server.rules.kill_settlement")
local profile_store = require("server.rules.profile_store")

local kill_coordinator = {}
local Methods = {}
Methods.__index = Methods

-- 受害方不可写且回读迟迟没有结论时的轮询上限：先按逐次翻倍的退避等待，达到次数后停止本局核对，线索保留待下次恢复。
local MAX_VICTIM_CONFIRM_STALLS = 6
local VICTIM_CONFIRM_STALL_MAX_RETRY_SECONDS = 32

function kill_coordinator.new(progression)
  return setmetatable({ progression = progression, bridge = progression.bridge, flows = {} }, Methods)
end

function Methods:find_flow(deathId)
  return self.flows[deathId]
end

local function publish(runtime, flow, fields)
  runtime:update_kill_state(flow.killerAccountKey, flow.killerEntryId, fields)
end

local function receipt(flow, status)
  return { deathId = flow.deathId, status = status, beri = flow.beri, xpQuarters = flow.xpQuarters }
end

local function credited(runtime, flow, lease)
  if flow.credited then return end
  flow.credited = true
  if lease.entryId ~= flow.killerEntryId then return end
  local session = registry.get_session(runtime.registry, flow.killerAccountKey)
  if not session or session.entryId ~= lease.entryId then return end
  local showing = session.combat.killReward
  local fields = { bountyEarned = lease.profile.statistics.entry.bountyEarned }
  if not showing or showing.deathId == flow.deathId then
    fields.killReward = receipt(flow, "confirmed")
    if revival.penalty_index(lease.profile, flow.killerVoyageId, flow.hitOrder) then
      fields.killReward.xpQuarters = 0
    end
  end
  publish(runtime, flow, fields)
end

local function cancel(self, runtime, flow)
  self.flows[flow.deathId] = nil
  flow.cancelled = true
  local session = registry.get_session(runtime.registry, flow.killerAccountKey)
  if not session or session.entryId ~= flow.killerEntryId then return end
  local state = session.combat
  local fields = { clearReward = state.killReward and state.killReward.deathId == flow.deathId }
  if session.voyageId == flow.killerVoyageId then fields.streak = math.max(0, state.streak - 1) end
  publish(runtime, flow, fields)
end

local function retry(self, flow, operation, sharedRetryAfterSeconds, maxDelaySeconds)
  flow.retryAttempts = (flow.retryAttempts or 0) + 1
  local key = table.concat({
    tostring(flow.killerAccountKey or ""),
    tostring(flow.victimAccountKey or ""),
    tostring(flow.deathId or ""),
    "kill",
    tostring(operation or "retry"),
  }, ":")
  flow.retryAt = self.bridge:_settlement_retry_at(key, flow.retryAttempts, sharedRetryAfterSeconds, maxDelaySeconds)
end

-- 确认步骤遇到无法推进的权威回读时保留线索，只停本局的轮询；连续停滞达到上限后交给下次 reconcile_kills 重新核对。
local function stall(self, flow, operation)
  flow.confirmStalls = (flow.confirmStalls or 0) + 1
  if flow.confirmStalls >= MAX_VICTIM_CONFIRM_STALLS then
    self.flows[flow.deathId] = nil
    return
  end
  retry(self, flow, operation, nil, VICTIM_CONFIRM_STALL_MAX_RETRY_SECONDS)
end

local function read(self, flow, accountKey, actorKind, complete)
  flow.busy = true
  self.bridge:_spawn(function()
    local result = self.bridge.store:read_account_profile({
      accountKey = accountKey, actorKind = actorKind, stage = "settlement", requestId = flow.deathId,
    })
    flow.busy = false
    if not result.ok then return retry(self, flow, "read:" .. tostring(accountKey), result.sharedRetryAfterSeconds) end
    complete(result)
  end)
end

local function verify_profile(self, flow, accountKey, actorKind, entryId, epoch, forceRemote, complete)
  local function snapshot()
    local lease = self.bridge.store:get_confirmed_lease(accountKey, self.bridge:_now())
    if lease and lease.entryId == entryId and lease.epoch == epoch then return lease.profile end
  end
  if forceRemote or not snapshot() then return read(self, flow, accountKey, actorKind, complete) end
  flow.busy = true
  self.bridge:_spawn(function()
    flow.busy = false
    local record = snapshot()
    if not record then return read(self, flow, accountKey, actorKind, complete) end
    complete({ ok = true, found = true, record = record })
  end)
end

local function write_params(flow, lease)
  local params = settlement.incident(flow)
  params.accountKey, params.entryId = lease.accountKey, lease.entryId
  params.businessId = flow.deathId
  return params
end

local function write(self, runtime, flow, lease, method, complete)
  local params = write_params(flow, lease)
  local ledger = self.progression.ledger
  flow.busy = true
  self.bridge:enqueue_write(runtime, params, function(_, fields, now)
    return ledger[method](ledger, fields, now)
  end, function(result, valid)
    flow.busy = false
    local profile = result.sessionProfileData
    if not result.ok then
      local operation = "write:" .. tostring(method)
      local latest = self.bridge.store:get_confirmed_lease(lease.accountKey, self.bridge:_now())
      if not latest or latest.entryId ~= lease.entryId then
        return retry(self, flow, operation, result.sharedRetryAfterSeconds)
      end
      local record = latest.profile
      local saved = method == "credit_kill_reward" and settlement.verify_killer_credit(
        record, flow.deathId, flow.killerAccountKey
      ) or method == "confirm_kill_death" and settlement.verify_victim_confirmation(record, flow)
      if not saved then return retry(self, flow, operation, result.sharedRetryAfterSeconds) end
      profile = schema.to_session_profile_data(record)
    end
    flow.retryAt = nil
    flow.retryAttempts = nil
    if valid and profile then runtime:apply_profile(lease, profile) end
    complete()
  end)
end

local function finish_receipt(self, runtime, flow)
  local victim = self.bridge.store:get_active_lease(flow.victimAccountKey)
  if not victim then
    self.flows[flow.deathId] = nil
    return
  end
  local function verify_victim(result)
    local record = result.record
    local outgoing = record and settlement.find_record(record.reconciliation.outgoingDeaths, flow.deathId)
    if not outgoing or outgoing.status == settlement.OUTGOING.CONFIRMED then
      self.flows[flow.deathId] = nil
      return
    end
    verify_profile(self, flow, flow.killerAccountKey, flow.killerActorKind, flow.killerEntryId, flow.killerEpoch,
      flow.receiptRemote, function(killer)
        local ok, incoming = settlement.verify_killer_credit(killer.record, flow.deathId, flow.killerAccountKey)
        if not ok or not settlement.verify_victim_confirmation(record, incoming) then
          flow.receiptRemote = true
          return retry(self, flow, "receipt_verify")
        end
        write(self, runtime, flow, victim, "confirm_kill_receipt", function()
          self.flows[flow.deathId] = nil
        end)
      end)
  end
  local confirmed = self.bridge.store:get_confirmed_lease(victim.accountKey, self.bridge:_now())
  if confirmed and not flow.receiptRemote then return verify_victim({ record = confirmed.profile }) end
  read(self, flow, flow.victimAccountKey, flow.victimActorKind, verify_victim)
end

local function pay(self, runtime, flow)
  local killer = self.bridge.store:get_active_lease(flow.killerAccountKey)
  local session = registry.get_session(runtime.registry, flow.killerAccountKey)
  if not killer or not session or session.entryId ~= killer.entryId then
    self.flows[flow.deathId] = nil
    return
  end
  if not killer.profile.pendingDeath and self.progression.revival:awaiting_freeze(killer.entryId, flow.hitOrder) then
    return retry(self, flow, "await_freeze")
  end
  write(self, runtime, flow, killer, "credit_kill_reward", function()
    self:advance(runtime, flow)
  end)
end

local function confirm(self, runtime, flow)
  if flow.aiVictim then
    return pay(self, runtime, flow)
  end
  local function handle(result)
    if settlement.verify_victim_confirmation(result.record, flow) then
      return pay(self, runtime, flow)
    end
    if settlement.can_cancel_clue(result, flow) then
      local killer = self.bridge.store:get_active_lease(flow.killerAccountKey)
      if not killer then
        self.flows[flow.deathId] = nil
        return
      end
      return write(self, runtime, flow, killer, "cancel_kill_clue", function()
        cancel(self, runtime, flow)
      end)
    end
    local victim = self.bridge.store:get_active_lease(flow.victimAccountKey)
    if not victim or victim.entryId ~= flow.victimEntryId or victim.epoch ~= flow.victimEpoch then
      return stall(self, flow, "victim_changed")
    end
    if settlement.find_record(victim.profile.reconciliation.outgoingDeaths, flow.deathId) then
      return stall(self, flow, "victim_confirmation_wait")
    end
    write(self, runtime, flow, victim, "confirm_kill_death", function()
      confirm(self, runtime, flow)
    end)
  end
  verify_profile(self, flow, flow.victimAccountKey, flow.victimActorKind, flow.victimEntryId, flow.victimEpoch,
    false, handle)
end

function Methods:advance(runtime, flow)
  if flow.busy or (flow.retryAt and self.bridge:_now() < flow.retryAt) then return end
  local killer = self.bridge.store:get_active_lease(flow.killerAccountKey)
  local confirmed = self.bridge.store:get_confirmed_lease(flow.killerAccountKey, self.bridge:_now())
  local clue = confirmed and settlement.find_record(confirmed.profile.reconciliation.incomingKills, flow.deathId)
  if clue then
    if clue.status == settlement.INCOMING.CANCELLED then return cancel(self, runtime, flow) end
    if clue.status == settlement.INCOMING.CREDITED then
      credited(runtime, flow, killer)
      if flow.aiVictim then
        self.flows[flow.deathId] = nil
        return
      end
      return finish_receipt(self, runtime, flow)
    end
    flow.registered = true
  end
  if flow.registered then return confirm(self, runtime, flow) end
  if flow.receiptOnly then return finish_receipt(self, runtime, flow) end
  if not killer or killer.entryId ~= flow.killerEntryId then return cancel(self, runtime, flow) end
  write(self, runtime, flow, killer, "register_kill_clue", function()
    flow.registered = true
    confirm(self, runtime, flow)
  end)
end

function Methods:on_sunk(runtime, event, hitOrder)
  local victim = event.victim
  if event.selfInflicted or event.cause == "ram_self" or not event.attacker
    or event.attacker == victim.accountKey then return end
  local attacker = registry.get_session(runtime.registry, event.attacker)
  if not attacker or not attacker.combat or not attacker.combat.growth
    or attacker.entryId ~= event.attackerEntryId then return end
  local killerLease = self.bridge.store:get_active_lease(attacker.accountKey)
  local victimIsAi = victim.actorKind == constants.ACTOR_KINDS.PRODUCTION_AI
  local victimLease = not victimIsAi and self.bridge.store:get_active_lease(victim.accountKey) or nil
  if not killerLease or killerLease.entryId ~= attacker.entryId
    or (not victimIsAi and (not victimLease or victimLease.entryId ~= victim.entryId)) then return end
  local death = victim.combat.death
  if self.flows[death.id] then return self.flows[death.id] end

  local flow = settlement.reward_for_victim(victim.combat.growth.level, victim.combat.streak or 0)
  flow.aiVictim = victimIsAi
  flow.deathId, flow.hitOrder, flow.reviveAtSeconds = death.id, hitOrder, death.reviveAt
  flow.killerAccountKey, flow.killerEntryId = attacker.accountKey, attacker.entryId
  flow.killerVoyageId = event.attackerVoyageId or attacker.voyageId
  flow.killerEpoch, flow.killerActorKind = killerLease.epoch, attacker.actorKind
  flow.victimAccountKey, flow.victimEntryId = victim.accountKey, victim.entryId
  flow.victimVoyageId = victim.voyageId
  flow.victimEpoch = victimIsAi and (victim.connectionEpoch or 1) or victimLease.epoch
  flow.victimActorKind = victim.actorKind
  self.flows[death.id] = flow
  local fields = { killReward = receipt(flow, "pending") }
  if attacker.voyageId == flow.killerVoyageId then fields.streak = (attacker.combat.streak or 0) + 1 end
  publish(runtime, flow, fields)
  self:advance(runtime, flow)
  return flow
end

function Methods:reconcile_session(runtime, session)
  local lease = self.bridge.store:get_active_lease(session.accountKey)
  if not lease or lease.entryId ~= session.entryId then return end
  local function restore(record, receiptOnly)
    if not (record.killerAccountKey and record.victimAccountKey and record.killerEntryId
      and record.victimEntryId and record.hitOrder and record.beri and record.xpQuarters) then return end
    local flow = self.flows[record.deathId]
    if not flow then
      flow = settlement.incident(record)
      flow.receiptOnly = receiptOnly
      flow.aiVictim = record.victimActorKind == constants.ACTOR_KINDS.PRODUCTION_AI
      self.flows[record.deathId] = flow
    end
    if not receiptOnly then flow.registered, flow.receiptOnly = true, false end
    self:advance(runtime, flow)
  end
  local records = lease.profile.reconciliation
  for _, item in ipairs(records.incomingKills) do
    if item.status == settlement.INCOMING.CLUE_PENDING
      or item.status == settlement.INCOMING.CREDITED then restore(item, false) end
  end
  for _, item in ipairs(records.outgoingDeaths) do
    if item.status == settlement.OUTGOING.PENDING then restore(item, true) end
  end
end

-- 在击沉方自己的队列内补登记。先前写入可能已成功，只有回包丢失。
local function ensure_clue(self, flow, now)
  if flow.registered or flow.cancelled then return end
  local lease = self.bridge.store:get_active_lease(flow.killerAccountKey)
  if not lease or lease.entryId ~= flow.killerEntryId or lease.epoch ~= flow.killerEpoch then
    return { opId = flow.deathId, reason = "killer_lease_changed" }
  end
  local clue = settlement.find_record(lease.profile.reconciliation.incomingKills, flow.deathId)
  if not clue then
    local ledger = self.progression.ledger
    local result = ledger:register_kill_clue(write_params(flow, lease), now)
    if not result.ok then return profile_store.failure_receipt(flow.deathId, result) end
  elseif clue.status == settlement.INCOMING.CANCELLED or not settlement.same_incident(clue, flow) then
    return { opId = flow.deathId, reason = "kill_clue_mismatch" }
  end
  flow.registered = true
end

function Methods:prepare_leave(session, death)
  local pending = {}
  for _, flow in pairs(self.flows) do
    if flow.killerEntryId == session.entryId and not flow.registered and not flow.receiptOnly then
      pending[#pending + 1] = flow
    end
  end
  local prerequisite
  if death and not death.registered and not death.cancelled then
    prerequisite = {
      accountKey = death.killerAccountKey, entryId = death.killerEntryId,
      write = function(now) return ensure_clue(self, death, now) end,
    }
  end
  if #pending == 0 and not death then return end
  table.sort(pending, function(a, b) return a.hitOrder < b.hitOrder end)
  return function(lease, now)
    for _, flow in ipairs(pending) do
      local failure = ensure_clue(self, flow, now)
      if failure then return failure end
    end
    if not death or death.cancelled or settlement.verify_victim_confirmation(lease.profile, death) then return end
    local ledger = self.progression.ledger
    local result = ledger:confirm_kill_death(write_params(death, lease), now)
    if not result.ok then return profile_store.failure_receipt(death.deathId, result) end
  end, prerequisite
end

function Methods:step(runtime, now)
  if not next(self.flows) then return end
  local due = {}
  for _, flow in pairs(self.flows) do
    if not flow.busy and now >= (flow.retryAt or 0) then due[#due + 1] = flow end
  end
  table.sort(due, function(a, b) return a.hitOrder < b.hitOrder end)
  for _, flow in ipairs(due) do self:advance(runtime, flow) end
end

return kill_coordinator
