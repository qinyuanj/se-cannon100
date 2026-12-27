-- #36 击沉四步记账的服务端编排：单账号队列各写各档，跨档回读不占任何账号写队列。
local constants = require("common.m0.constants")
local registry = require("server.rules.session_registry")
local profile_schema = require("server.rules.profile_schema")
local kill_settlement = require("server.rules.kill_settlement")

local kill_coordinator = {}
local Methods = {}
Methods.__index = Methods

local STEP_RETRY_SECONDS = math.max(1, constants.SYNC_RETRY_INTERVAL_SECONDS or 2)
local SCAN_INTERVAL_SECONDS = math.max(2, STEP_RETRY_SECONDS)

local function copy_params(flow, accountKey, entryId)
  local params = {}
  for key, value in pairs(flow) do
    params[key] = value
  end
  params.accountKey, params.entryId = accountKey, entryId
  params.businessId = params.businessId or params.deathId
  return params
end

local function sorted_keys(map)
  local keys = {}
  for key in pairs(map) do keys[#keys + 1] = key end
  table.sort(keys)
  return keys
end

function kill_coordinator.new(progression)
  return setmetatable({
    progression = progression,
    flows = {},
    inFlight = {},
    retryAt = {},
    nextScanAt = {},
    streakCounted = {},
    bountyCounted = {},
    lastRewardOrder = {},
  }, Methods)
end

function Methods:store()
  return self.progression.bridge.store
end

function Methods:now()
  return self.progression.bridge:_now()
end

function Methods:spawn(fn)
  self.progression.bridge:_spawn(fn)
end

function Methods:write_ledger(runtime, methodName, params, key, callback)
  if self.inFlight[key] or self:now() < (self.retryAt[key] or 0) then return false end
  self.inFlight[key] = true
  local bridge = self.progression.bridge
  local accountKey, entryId = params.accountKey, params.entryId
  bridge:enqueue_write(runtime, params, function(store, writeParams, nowSeconds)
    local lease = store:get_active_lease(accountKey)
    local level = lease and lease.profile and lease.profile.growth and lease.profile.growth.level or 1
    local ledger = level > self.progression.ledger.maxLevel and self.progression.fullLedger or self.progression.ledger
    return ledger[methodName](ledger, writeParams, nowSeconds)
  end, function(result, valid)
    self.inFlight[key] = nil
    result = result or { ok = false, reason = "write_failed" }
    if not result.ok then
      self.retryAt[key] = self:now() + STEP_RETRY_SECONDS
    end
    if result.ok and valid and result.sessionProfileData and runtime.apply_profile then
      local session = registry.get_session(runtime.registry, accountKey)
      if session and session.entryId == entryId then
        runtime:apply_profile(session, result.sessionProfileData)
      end
    end
    if callback then callback(result, valid) end
  end)
  return true
end

function Methods:publish_kill_fields(runtime, accountKey, entryId, fields)
  local message = registry.update_kill_state(runtime.registry, accountKey, entryId, fields, self:now())
  if not message then return end
  if type(runtime.send_message) == "function" then
    runtime:send_message(accountKey, message)
  elseif type(runtime.send_snapshot) == "function" then
    runtime:send_snapshot(accountKey, message.requestId)
  end
end

function Methods:local_lease(accountKey)
  return self:store():get_active_lease(accountKey)
end

function Methods:find_victim_session(runtime, flow)
  local lease = self:local_lease(flow.victimAccountKey)
  if not lease then return nil, nil end
  local session = registry.get_session(runtime.registry, flow.victimAccountKey)
  if session and session.entryId == lease.entryId then
    return session, lease
  end
  return { accountKey = flow.victimAccountKey, entryId = lease.entryId }, lease
end

function Methods:find_flow(deathId)
  return self.flows[deathId]
end

-- 战斗首次归零后调用一次：更新本船连杀/赏格与 pending 回执，并启动第 1 步线索登记。
function Methods:on_sunk(runtime, event, hitOrder)
  local victim = event.victim
  if not victim or event.selfInflicted == true or event.cause == "ram_self" then return nil end
  if type(event.attacker) ~= "string" or event.attacker == "" or event.attacker == victim.accountKey then
    return nil
  end
  local attacker = registry.get_session(runtime.registry, event.attacker)
  if not attacker or (event.attackerEntryId ~= nil and attacker.entryId ~= event.attackerEntryId) then
    return nil
  end
  if not self:local_lease(attacker.accountKey) then return nil end

  local deathId = victim.combat and victim.combat.death and victim.combat.death.id
  if not deathId then return nil end
  local victimLevel = victim.combat.growth and victim.combat.growth.level or 1
  local currentVictim = registry.get_session(runtime.registry, victim.accountKey)
  local victimStreak = (currentVictim and currentVictim.combat and currentVictim.combat.streak)
    or victim.combat.streak or 0
  local reward = kill_settlement.reward_for_victim(victimLevel, victimStreak)
  local killerLease = self:local_lease(attacker.accountKey)
  local victimLease = self:local_lease(victim.accountKey)

  local flow = self.flows[deathId]
  if not flow then
    flow = {
      deathId = deathId,
      hitOrder = hitOrder,
      order = hitOrder,
      killerAccountKey = attacker.accountKey,
      killerEntryId = attacker.entryId,
      killerVoyageId = event.attackerVoyageId or attacker.voyageId,
      killerEpoch = killerLease and killerLease.epoch or nil,
      killerActorKind = attacker.actorKind,
      victimAccountKey = victim.accountKey,
      victimEntryId = victim.entryId,
      victimVoyageId = victim.voyageId,
      reviveAtSeconds = victim.combat.death.reviveAt,
      victimEpoch = victimLease and victimLease.epoch or nil,
      victimActorKind = victim.actorKind,
      victimLevel = reward.victimLevel,
      victimStreak = reward.victimStreak,
      frozenBounty = reward.frozenBounty,
      xpQuarters = reward.xpQuarters,
      beri = reward.beri,
    }
    self.flows[deathId] = flow
  end

  if not self.streakCounted[deathId] then
    self.streakCounted[deathId] = true
    self.lastRewardOrder[attacker.entryId] = flow.order or hitOrder
    local newStreak = (attacker.combat and attacker.combat.streak or 0) + 1
    self:publish_kill_fields(runtime, attacker.accountKey, attacker.entryId, {
      streak = newStreak,
      killReward = {
        deathId = deathId, status = "pending", beri = flow.beri, xpQuarters = flow.xpQuarters,
      },
    })
  end

  self:drive_flow(runtime, flow)
  return flow
end

function Methods:drive_flow(runtime, flow)
  if flow.receiptDone or flow.cancelled then return end
  local driveKey = "drive:" .. flow.deathId
  if self.inFlight[driveKey] or self:now() < (self.retryAt[driveKey] or 0) then return end
  local killerLease = self:local_lease(flow.killerAccountKey)
  if not killerLease then return end

  local clue = kill_settlement.find_record(killerLease.profile.reconciliation.incomingKills, flow.deathId)
  if clue and clue.status == kill_settlement.INCOMING.CANCELLED then
    flow.cancelled = true
    self.flows[flow.deathId] = nil
    return
  end
  if clue and clue.status == kill_settlement.INCOMING.CREDITED then
    flow.clueDone = true
    self:publish_credit(runtime, flow, killerLease.entryId)
    self:try_receipt(runtime, flow)
    return
  end
  if not clue and not flow.clueDone then
    local params = copy_params(flow, flow.killerAccountKey, killerLease.entryId)
    self:write_ledger(runtime, "register_kill_clue", params, "clue:" .. flow.deathId, function(result)
      if result.ok then
        flow.clueDone = true
        self:after_clue(runtime, flow)
      elseif result.reason == "clue_cancelled" then
        flow.cancelled = true
        self.flows[flow.deathId] = nil
      end
    end)
    return
  end
  flow.clueDone = true
  self:after_clue(runtime, flow)
end

function Methods:after_clue(runtime, flow)
  local afterKey = "after:" .. flow.deathId
  local confirmKey = "confirm:" .. flow.deathId
  if self.inFlight[afterKey] or self:now() < (self.retryAt[afterKey] or 0) then return end
  self.inFlight[afterKey] = true
  self:spawn(function()
    local read = self:store():read_account_profile({
      accountKey = flow.victimAccountKey,
      actorKind = flow.victimActorKind,
    })
    local verified = read.ok and kill_settlement.verify_victim_confirmation(read.record, flow)
    if verified then
      self.inFlight[afterKey] = nil
      self:credit_now(runtime, flow)
      return
    end

    local victimSession, victimLease = self:find_victim_session(runtime, flow)
    if victimLease and not self.inFlight[confirmKey] and self:now() >= (self.retryAt[confirmKey] or 0) then
      self.inFlight[afterKey] = nil
      local params = copy_params(flow, flow.victimAccountKey, victimSession.entryId)
      params.voyageId = flow.victimVoyageId
      self:write_ledger(runtime, "confirm_kill_death", params, confirmKey, function(result)
        if result.ok then
          self:read_and_credit(runtime, flow)
        else
          self.retryAt[afterKey] = self:now() + STEP_RETRY_SECONDS
        end
      end)
      return
    end

    local canCancel = kill_settlement.can_cancel_clue(read, flow)
    self.inFlight[afterKey] = nil
    self.retryAt[afterKey] = self:now() + STEP_RETRY_SECONDS
    -- 乙在本机仍有有效租约时只退避重查，不因确认在途或暂时失败撤销线索。
    if canCancel and not victimLease and not self.inFlight["cancel:" .. flow.deathId] then
      local killerLease = self:local_lease(flow.killerAccountKey)
      if killerLease then
        local params = copy_params(flow, flow.killerAccountKey, killerLease.entryId)
        params.reason = "victim_generation_gone_without_record"
        self:write_ledger(runtime, "cancel_kill_clue", params, "cancel:" .. flow.deathId, function(result)
          if result.ok then
            flow.cancelled = true
            self.flows[flow.deathId] = nil
          end
        end)
      end
    end
  end)
end

function Methods:read_and_credit(runtime, flow)
  local key = "credit:" .. flow.deathId
  if self.inFlight[key] or self:now() < (self.retryAt[key] or 0) then return end
  self.inFlight[key] = true
  self:spawn(function()
    local read = self:store():read_account_profile({
      accountKey = flow.victimAccountKey,
      actorKind = flow.victimActorKind,
    })
    local verified = read.ok and kill_settlement.verify_victim_confirmation(read.record, flow)
    self.inFlight[key] = nil
    if verified then
      self:credit_now(runtime, flow)
    else
      self.retryAt["drive:" .. flow.deathId] = self:now() + STEP_RETRY_SECONDS
    end
  end)
end

function Methods:credit_now(runtime, flow)
  local key = "credit:" .. flow.deathId
  if self.inFlight[key] or self:now() < (self.retryAt[key] or 0) then return end
  local killerLease = self:local_lease(flow.killerAccountKey)
  if not killerLease then return end
  local entryId = killerLease.entryId
  local params = copy_params(flow, flow.killerAccountKey, entryId)
  self:write_ledger(runtime, "credit_kill_reward", params, key, function(result)
    local lease = self:local_lease(flow.killerAccountKey)
    local recorded = lease and kill_settlement.find_record(lease.profile.reconciliation.incomingKills, flow.deathId)
    local credited = result.ok or (recorded and recorded.status == kill_settlement.INCOMING.CREDITED)
    if not credited then return end
    -- 写后丢回包导致 result.ok=false 时，write_ledger 不会回灌主档；此处按同 entryId 从 lease 补刷余额与经验。
    local session = registry.get_session(runtime.registry, flow.killerAccountKey)
    if not result.ok and session and lease and session.entryId == entryId and lease.entryId == entryId
      and recorded and recorded.status == kill_settlement.INCOMING.CREDITED
      and type(runtime.apply_profile) == "function" and lease.profile then
      runtime:apply_profile(session, profile_schema.to_session_profile_data(lease.profile))
    end
    self:publish_credit(runtime, flow, entryId)
    self:try_receipt(runtime, flow)
  end)
end

-- 幂等补推本局 earned/confirmed：丢回包或恢复扫描只要看到甲档已入账就会对齐本机投影。
function Methods:publish_credit(runtime, flow, entryId)
  local session = registry.get_session(runtime.registry, flow.killerAccountKey)
  if not session or session.entryId ~= entryId then return end
  local entryCounted = self.bountyCounted[entryId] or {}
  self.bountyCounted[entryId] = entryCounted
  local fields = {}
  if flow.killerEntryId == entryId and not entryCounted[flow.deathId] then
    entryCounted[flow.deathId] = true
    fields.bountyEarned = (session.combat.bountyEarned or 0) + flow.beri
  end
  local currentReward = session.combat.killReward
  local showReward = not currentReward or currentReward.deathId == flow.deathId
    or (self.lastRewardOrder[entryId] or 0) <= (flow.order or 0)
  if showReward and (not currentReward or currentReward.deathId ~= flow.deathId
    or currentReward.status ~= "confirmed") then
    fields.killReward = {
      deathId = flow.deathId, status = "confirmed", beri = flow.beri, xpQuarters = flow.xpQuarters,
    }
  end
  if fields.bountyEarned ~= nil or fields.killReward ~= nil then
    self:publish_kill_fields(runtime, flow.killerAccountKey, entryId, fields)
  end
end

function Methods:try_receipt(runtime, flow)
  if flow.receiptDone then return end
  local key = "receipt:" .. flow.deathId
  if self.inFlight[key] or self:now() < (self.retryAt[key] or 0) then return end
  self.inFlight[key] = true
  self:spawn(function()
    local kread = self:store():read_account_profile({
      accountKey = flow.killerAccountKey,
      actorKind = flow.killerActorKind,
    })
    local credited = kread.ok and kill_settlement.verify_killer_credit(kread.record, flow.deathId, flow.killerAccountKey)
    self.inFlight[key] = nil
    if not credited then
      self.retryAt[key] = self:now() + STEP_RETRY_SECONDS
      return
    end

    local victimLease = self:local_lease(flow.victimAccountKey)
    if not victimLease then
      self.retryAt[key] = self:now() + STEP_RETRY_SECONDS
      return
    end
    local outgoing = kill_settlement.find_record(victimLease.profile.reconciliation.outgoingDeaths, flow.deathId)
    if outgoing and outgoing.status == kill_settlement.OUTGOING.CONFIRMED then
      flow.receiptDone = true
      self.flows[flow.deathId] = nil
      return
    end
    local victimSession = registry.get_session(runtime.registry, flow.victimAccountKey)
    local victimEntryId = victimSession and victimSession.entryId == victimLease.entryId
      and victimSession.entryId or victimLease.entryId
    local params = copy_params(flow, flow.victimAccountKey, victimEntryId)
    self:write_ledger(runtime, "confirm_kill_receipt", params, key, function(result)
      if result.ok then
        flow.receiptDone = true
        self.flows[flow.deathId] = nil
      end
    end)
  end)
end

local function flow_from_record(record, defaultVictimKey, defaultActorKind)
  local victimAccountKey = record.victimAccountKey or defaultVictimKey
  if type(record.killerAccountKey) ~= "string" or type(victimAccountKey) ~= "string" then
    return nil
  end
  if record.xpQuarters == nil or record.beri == nil then return nil end
  return {
    deathId = record.deathId,
    hitOrder = record.hitOrder,
    order = record.hitOrder or 0,
    killerAccountKey = record.killerAccountKey,
    killerEntryId = record.killerEntryId,
    killerVoyageId = record.killerVoyageId,
    killerEpoch = record.killerEpoch,
    killerActorKind = record.killerActorKind or defaultActorKind,
    victimAccountKey = victimAccountKey,
    victimEntryId = record.victimEntryId,
    victimVoyageId = record.victimVoyageId,
    reviveAtSeconds = record.reviveAtSeconds,
    victimEpoch = record.victimEpoch,
    victimActorKind = record.victimActorKind or defaultActorKind,
    victimLevel = record.victimLevel or 1,
    victimStreak = record.victimStreak or 0,
    frozenBounty = record.frozenBounty or record.beri,
    xpQuarters = record.xpQuarters,
    beri = record.beri,
    clueDone = true,
  }
end

-- 扫描本账号主档的未决线索与未回执记录，补齐中断、重登或离线期间落下的步骤。
function Methods:reconcile_account(runtime, accountKey)
  local lease = self:local_lease(accountKey)
  if not lease then return end
  local reconciliation = lease.profile.reconciliation or {}
  local defaultActorKind = lease.actorKind or constants.ACTOR_KINDS.PLAYER
  for _, record in ipairs(reconciliation.incomingKills or {}) do
    if record.status == kill_settlement.INCOMING.CLUE_PENDING then
      local flow = self.flows[record.deathId]
        or flow_from_record(record, record.victimAccountKey, defaultActorKind)
      if flow and type(flow.victimEntryId) == "string" and type(flow.killerEntryId) == "string" then
        self.flows[flow.deathId] = flow
        self:drive_flow(runtime, flow)
      end
    end
  end
  for _, record in ipairs(reconciliation.outgoingDeaths or {}) do
    if record.status == kill_settlement.OUTGOING.PENDING then
      local flow = self.flows[record.deathId]
        or flow_from_record(record, accountKey, defaultActorKind)
      if flow and type(flow.victimEntryId) == "string" then
        flow.victimAccountKey = flow.victimAccountKey or accountKey
        self:try_receipt(runtime, flow)
      end
    end
  end
end

function Methods:reconcile_session(runtime, session)
  if not session or not session.accountKey then return end
  self:reconcile_account(runtime, session.accountKey)
end

function Methods:step(runtime, now)
  local activeLeases = self:store().activeLeases
  local accounts = sorted_keys(activeLeases)
  for _, accountKey in ipairs(accounts) do
    local lease = activeLeases[accountKey]
    local session = registry.get_session(runtime.registry, accountKey)
    if lease and session and session.entryId == lease.entryId then
      if now >= (self.nextScanAt[accountKey] or 0) then
        self.nextScanAt[accountKey] = now + SCAN_INTERVAL_SECONDS
        self:reconcile_account(runtime, accountKey)
      end
    end
  end
  for _, deathId in ipairs(sorted_keys(self.flows)) do
    local flow = self.flows[deathId]
    if flow then self:drive_flow(runtime, flow) end
  end
end

return kill_coordinator
