local profile_schema = require("server.rules.profile_schema")
local growth = require("common.domain.growth")
local equipment = require("common.domain.equipment")
local weapons = require("common.domain.weapons")
local revival_rules = require("server.rules.revival")
local kill_settlement = require("server.rules.kill_settlement")

local growth_ledger = {
  EVENT_TYPE = {
    BERI_SPEND = "beri_spend",
    CHOOSE_SKILL = "choose_skill",
    EQUIPMENT_PURCHASE = "equipment_purchase",
    AMMO_PURCHASE = "ammo_purchase",
    AMMO_EQUIP = "ammo_equip",
    DEATH_FREEZE = "death_freeze",
    KILL_CLUE = kill_settlement.EVENT_TYPE.CLUE,
    KILL_DEATH_CONFIRM = kill_settlement.EVENT_TYPE.CONFIRM,
    KILL_CREDIT = kill_settlement.EVENT_TYPE.CREDIT,
    KILL_RECEIPT = kill_settlement.EVENT_TYPE.RECEIPT,
    KILL_CLUE_CANCEL = kill_settlement.EVENT_TYPE.CANCEL,
  },
  DEATH_STATUS = {
    PENDING = "pending",
  },
}

local LedgerMethods = {}
LedgerMethods.__index = LedgerMethods

local function is_non_empty_string(value)
  return type(value) == "string" and #value > 0
end

-- SE DataStore JSON 可能把整数还原成 1.0；满足数学整数且有界的数字均接受。
local function is_integer_number(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
    and math.abs(value) <= profile_schema.MAX_SAFE_INTEGER
    and value == math.floor(value)
end

local function is_non_negative_integer(value)
  return is_integer_number(value) and value >= 0
end

local function is_positive_integer(value)
  return is_integer_number(value) and value >= 1
end

local function is_non_negative_number(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
    and value >= 0
end

local function checked_add(base, delta)
  local total = (tonumber(base) or 0) + delta
  if total > profile_schema.MAX_SAFE_INTEGER then
    return nil
  end
  return total
end

local function same_ids(a, b)
  if #a ~= #b then return false end
  for index, id in ipairs(a) do
    if id ~= b[index] then return false end
  end
  return true
end

local function find_death_history(record, deathId)
  for index = 1, #record.deathHistory do
    if record.deathHistory[index].deathId == deathId then
      return record.deathHistory[index]
    end
  end
  return nil
end

local function should_defer_during_death(pendingDeath, params)
  if type(pendingDeath) ~= "table" or pendingDeath.status ~= growth_ledger.DEATH_STATUS.PENDING then
    return false
  end
  return params.hitOrder == nil or pendingDeath.hitOrder == nil or params.hitOrder > pendingDeath.hitOrder
end

local function append_deferred_reward(pendingDeath, params)
  local rewards = pendingDeath.postDeathRewards
  rewards[#rewards + 1] = {
    eventType = params.eventType,
    businessId = params.businessId,
    hitOrder = params.hitOrder,
    xpQuarters = params.xpQuarters or 0,
    beri = params.beri or 0,
  }
end

local function sync_pending_growth(pendingDeath, growthData)
  if type(pendingDeath) ~= "table" or type(growthData) ~= "table" then return end
  pendingDeath.level = growthData.level
  pendingDeath.xpQuarters = growthData.xpQuarters
  pendingDeath.skills = profile_schema.deep_copy(growthData.skills or {})
  pendingDeath.choices = profile_schema.deep_copy(growthData.choices or {})
  local snapshot = pendingDeath.growthSnapshot
  if type(snapshot) == "table" then
    snapshot.level = growthData.level
    snapshot.xpQuarters = growthData.xpQuarters
    snapshot.skills = profile_schema.deep_copy(growthData.skills or {})
    snapshot.choices = profile_schema.deep_copy(growthData.choices or {})
  end
end

local function duplicate(reason, receipt)
  return false, { reason = reason, receipt = receipt }
end

local function normalize_result(store, result, accountKey)
  result.mutated = result.ok == true and result.idempotentReplay ~= true
  if result.ok then
    result.result = profile_schema.deep_copy(result.opResult)
    return result
  end
  if result.reason == profile_schema.CANCEL_REASON.ABORTED_BY_MUTATOR and result.detail ~= nil then
    local noop = type(result.detail) == "table" and result.detail.receipt
    local detail = noop and result.detail.reason or tostring(result.detail)
    result.detail = detail
    result.abortReason = detail
    result.storeReason = result.reason
    local lease = store:get_active_lease(accountKey)
    if lease then
      result.profile = profile_schema.clone_profile(lease.profile)
      result.sessionProfileData = profile_schema.to_session_profile_data(lease.profile)
      result.revision = lease.profile.revision
    end
    if noop then
      noop.eventType = result.eventType
      noop.businessId = result.businessId
      noop.duplicateNoop = true
      result.opResult = profile_schema.deep_copy(noop)
      result.result = profile_schema.deep_copy(noop)
      result.ok = true
      result.idempotentReplay = true
      result.duplicateNoop = true
      result.mutated = false
      result.reason = nil
      return result
    end
    result.reason = detail
  end
  return result
end

function growth_ledger.new(config)
  assert(type(config) == "table", "config must be a table")
  assert(type(config.profileStore) == "table", "profileStore must be a table")
  assert(config.is_cannon_ammo == nil or type(config.is_cannon_ammo) == "function", "is_cannon_ammo must be a function")
  return setmetatable({
    profileStore = config.profileStore,
    maxLevel = config.maxLevel or growth.MAX_LEVEL,
    rng = config.rng,
    is_cannon_ammo = config.is_cannon_ammo or weapons.is_cannon_ammo,
  }, LedgerMethods)
end

-- 抽卡在 UpdateAsync 之外执行一次。冲突重试可沿用同一手牌，但不能覆盖已变化的成长档。
local function plan_growth(ledger, params, eventType, resolve)
  local lease = ledger.profileStore:get_active_lease(params.accountKey)
  if not lease or lease.entryId ~= params.entryId then return nil end
  local opId = profile_schema.make_event_op_id(eventType, params.businessId)
  if lease.profile.processedOps[opId] then return nil end
  local before = lease.profile.growth
  return { before = before, result = resolve(before, lease.profile) }
end

local function apply_growth(draft, plan)
  if not plan or not plan.result then return false, "growth_changed" end
  local current, before = draft.growth, plan.before
  if current.level ~= before.level or current.xpQuarters ~= before.xpQuarters
    or not same_ids(current.skills, before.skills) or not same_ids(current.choices, before.choices) then
    return false, "growth_changed"
  end
  local result = plan.result
  if not result.ok then return false, result.reason end
  for _, change in ipairs(result.penalties or {}) do
    local death = draft.deathHistory[change.index]
    if not death or death.deathId ~= change.deathId or not death.beforePenalty
      or death.beforePenalty.level ~= change.before.level
      or death.beforePenalty.xpQuarters ~= change.before.xpQuarters
      or death.beforePenalty.retainedSkill ~= change.before.retainedSkill
      or death.removedSkill ~= change.previousRemoved then
      return false, "growth_changed"
    end
    death.removedSkill = change.removedSkill
    death.beforePenalty = profile_schema.deep_copy(change.after)
  end
  current.level, current.xpQuarters = result.growth.level, result.growth.xpQuarters
  current.skills = profile_schema.deep_copy(result.growth.skills)
  current.choices = profile_schema.deep_copy(result.growth.choices)
  return true
end

function LedgerMethods:choose_skill(params, nowSeconds)
  local eventType = growth_ledger.EVENT_TYPE.CHOOSE_SKILL
  local plan = plan_growth(self, params, eventType, function(value)
    if params.choiceNumber ~= #value.skills + 1 then return { ok = false, reason = "stale_choice" } end
    return growth.choose(value, params.skillId, self.rng)
  end)
  local result = self.profileStore:apply_business_event({
    accountKey = params.accountKey, entryId = params.entryId, eventType = eventType, businessId = params.businessId,
    mutator = function(draft)
      if draft.pendingDeath then return false, "pending_death" end
      local ok, reason = apply_growth(draft, plan)
      if not ok then return false, reason end
      return true, { choiceNumber = params.choiceNumber, skillId = params.skillId, choices = draft.growth.choices }
    end,
  }, nowSeconds)
  return normalize_result(self.profileStore, result, params.accountKey)
end

local function rebuild_after_removal(value, missingSkill)
  if not missingSkill or value.skills[1] ~= missingSkill then return value end
  local skills = {}
  for position = 2, #value.skills do
    local id = value.skills[position]
    if growth.is_legal(id, skills, #skills + 1) then skills[#skills + 1] = id end
  end
  return { level = value.level, xpQuarters = value.xpQuarters, skills = skills, choices = {} }
end

-- ADR 0004：一级补升会把原本保留的首选提前扣除，直到原扣除点为止，之后重学的同名技能归玩家。
local function replay_penalties(ledger, profile, index, quarters)
  local changes = {}
  local missingSkill
  for i = index, #profile.deathHistory do
    local death = profile.deathHistory[i]
    local before = death.beforePenalty
    if before then
      local after = { level = before.level, xpQuarters = before.xpQuarters }
      if quarters > 0 then
        after, quarters = growth.replay_penalty_xp(before, quarters, math.max(ledger.maxLevel, before.level))
      end
      local removed = death.removedSkill
      if missingSkill and removed == missingSkill then
        removed, missingSkill = nil, nil
      elseif not missingSkill and before.retainedSkill then
        if after.level == 1 then
          after.retainedSkill = before.retainedSkill
        else
          removed, missingSkill = before.retainedSkill, before.retainedSkill
        end
      end
      changes[#changes + 1] = {
        index = i, deathId = death.deathId, before = before, after = after,
        previousRemoved = death.removedSkill, removedSkill = removed,
      }
      if quarters == 0 and not missingSkill then break end
    elseif (death.settlementMode or death.route) ~= revival_rules.ROUTE.REVIVE_SAFE then
      quarters = 0
      break
    end
  end
  local value = rebuild_after_removal(profile.growth, missingSkill)
  local result = growth.grant_xp(value, quarters, ledger.rng, math.max(ledger.maxLevel, value.level))
  result.penalties = changes
  return result
end

local function plan_reward(ledger, params, eventType, xpQuarters)
  if xpQuarters <= 0 then return nil end
  return plan_growth(ledger, params, eventType, function(value, profile)
    local voyage = params.killerVoyageId or params.voyageId
    local index = revival_rules.penalty_index(profile, voyage, params.hitOrder)
    if index then return replay_penalties(ledger, profile, index, math.floor(xpQuarters)) end
    return growth.grant_xp(value, math.floor(xpQuarters), ledger.rng, math.max(ledger.maxLevel, value.level))
  end)
end

function LedgerMethods:credit_reward(params, nowSeconds)
  assert(type(params) == "table", "reward params required")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(is_non_empty_string(params.entryId), "entryId required")
  assert(is_non_empty_string(params.eventType), "eventType required")
  assert(is_non_empty_string(params.businessId), "businessId required")
  local xpQuarters = params.xpQuarters or 0
  local beri = params.beri or 0
  assert(is_non_negative_integer(xpQuarters), "xpQuarters must be a non-negative integer")
  assert(is_non_negative_integer(beri), "beri must be a non-negative integer")
  assert(xpQuarters > 0 or beri > 0, "reward must contain xpQuarters or beri")
  if params.hitOrder ~= nil then
    assert(is_non_negative_integer(params.hitOrder), "hitOrder must be a non-negative integer")
  end
  local metadata = profile_schema.deep_copy(params.metadata)
  local plan = plan_reward(self, params, params.eventType, xpQuarters)

  local result = self.profileStore:apply_business_event({
    accountKey = params.accountKey,
    entryId = params.entryId,
    eventType = params.eventType,
    businessId = params.businessId,
    mutator = function(draft)
      local forfeited = revival_rules.penalty_index(draft, params.voyageId, params.hitOrder)
      local creditedXp = forfeited and 0 or xpQuarters
      if not forfeited and should_defer_during_death(draft.pendingDeath, params) then
        append_deferred_reward(draft.pendingDeath, {
          eventType = params.eventType,
          businessId = params.businessId,
          hitOrder = params.hitOrder,
          xpQuarters = xpQuarters,
          beri = beri,
        })
        return true, {
          eventType = params.eventType,
          businessId = params.businessId,
          deferredUntilRevival = true,
          pendingDeathId = draft.pendingDeath.deathId,
          xpQuartersDelta = xpQuarters,
          beriDelta = beri,
          beriBalance = draft.wallet.beriBalance,
          metadata = metadata,
        }
      end

      local xpBefore = draft.growth.xpQuarters
      local beriBefore = draft.wallet.beriBalance
      local beriAfter = checked_add(beriBefore, beri)
      if not beriAfter then
        return false, "balance_overflow"
      end
      if xpQuarters > 0 then
        local ok, reason = apply_growth(draft, plan)
        if not ok then return false, reason end
      end
      draft.wallet.beriBalance = beriAfter
      sync_pending_growth(draft.pendingDeath, draft.growth)
      return true, {
        eventType = params.eventType,
        businessId = params.businessId,
        deferredUntilRevival = false,
        xpQuartersBefore = xpBefore,
        xpQuartersAfter = draft.growth.xpQuarters,
        levelAfter = draft.growth.level,
        xpQuartersDelta = creditedXp,
        beriBefore = beriBefore,
        beriAfter = beriAfter,
        beriDelta = beri,
        metadata = metadata,
      }
    end,
  }, nowSeconds)
  return normalize_result(self.profileStore, result, params.accountKey)
end

local function validate_kill_reward_params(params)
  assert(type(params) == "table", "kill params required")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(is_non_empty_string(params.entryId), "entryId required")
  assert(is_non_empty_string(params.deathId), "deathId required")
end

local function simple_kill_mutation(self, eventType, params, nowSeconds, applyFn)
  validate_kill_reward_params(params)
  local result = self.profileStore:apply_business_event({
    accountKey = params.accountKey,
    entryId = params.entryId,
    eventType = eventType,
    businessId = params.deathId,
    mutator = function(draft)
      return applyFn(draft, params, nowSeconds)
    end,
  }, nowSeconds)
  return normalize_result(self.profileStore, result, params.accountKey)
end

function LedgerMethods:register_kill_clue(params, nowSeconds)
  return simple_kill_mutation(self, growth_ledger.EVENT_TYPE.KILL_CLUE, params, nowSeconds,
    kill_settlement.apply_clue)
end

function LedgerMethods:confirm_kill_receipt(params, nowSeconds)
  return simple_kill_mutation(self, growth_ledger.EVENT_TYPE.KILL_RECEIPT, params, nowSeconds,
    kill_settlement.apply_receipt)
end

function LedgerMethods:cancel_kill_clue(params, nowSeconds)
  return simple_kill_mutation(self, growth_ledger.EVENT_TYPE.KILL_CLUE_CANCEL, params, nowSeconds,
    kill_settlement.apply_cancel)
end

-- 第 3 步：甲档核对乙档确认记录后入账一次。已死时按 hitOrder 区分阵亡前后收益，
-- 阵亡后收益暂存 postDeathRewards 交给复活结算在惩罚后入账；阵亡前收益计入本快照。
function LedgerMethods:credit_kill_reward(params, nowSeconds)
  validate_kill_reward_params(params)
  params.businessId = params.businessId or params.deathId
  local xpQuarters = params.xpQuarters or 0
  local beri = params.beri or 0
  assert(is_non_negative_integer(xpQuarters), "xpQuarters must be a non-negative integer")
  assert(is_non_negative_integer(beri), "beri must be a non-negative integer")
  assert(xpQuarters > 0 or beri > 0, "kill reward must contain xpQuarters or beri")
  local eventType = growth_ledger.EVENT_TYPE.KILL_CREDIT
  local plan = plan_reward(self, params, eventType, xpQuarters)

  local result = self.profileStore:apply_business_event({
    accountKey = params.accountKey,
    entryId = params.entryId,
    eventType = eventType,
    businessId = params.deathId,
    mutator = function(draft)
      local incoming = draft.reconciliation.incomingKills
      local entry = kill_settlement.find_record(incoming, params.deathId)
      if not entry then return false, "clue_not_found" end
      if params.accountKey ~= entry.killerAccountKey or not kill_settlement.same_incident(entry, params) then
        return false, "frozen_record_mismatch"
      end
      if entry.status == kill_settlement.INCOMING.CREDITED then
        return duplicate("kill_already_credited", {
          deathId = params.deathId, xpQuarters = entry.xpQuarters, beri = entry.beri,
          credited = true,
        })
      end
      if entry.status ~= kill_settlement.INCOMING.CLUE_PENDING then return false, "clue_cancelled" end

      local forfeited = revival_rules.penalty_index(draft, entry.killerVoyageId, entry.hitOrder)
      local creditedXp = forfeited and 0 or xpQuarters
      local deferred = not forfeited and should_defer_during_death(draft.pendingDeath, params)
      local beriBefore, beriAfter = draft.wallet.beriBalance, draft.wallet.beriBalance
      if deferred then
        append_deferred_reward(draft.pendingDeath, {
          eventType = eventType, businessId = params.deathId, hitOrder = params.hitOrder,
          xpQuarters = xpQuarters, beri = beri,
        })
      else
        beriAfter = checked_add(beriBefore, beri)
        if not beriAfter then
          return false, "balance_overflow"
        end
        if xpQuarters > 0 then
          local ok, reason = apply_growth(draft, plan)
          if not ok then return false, reason end
        end
        draft.wallet.beriBalance = beriAfter
        sync_pending_growth(draft.pendingDeath, draft.growth)
      end

      entry.status = kill_settlement.INCOMING.CREDITED
      if deferred then entry.bountyPending = true end
      kill_settlement.count_credit(draft, entry)
      entry.creditedAtSeconds = nowSeconds
      entry.deferredUntilRevival = deferred
      return true, {
        eventType = eventType,
        businessId = params.deathId,
        deathId = params.deathId,
        deferredUntilRevival = deferred,
        xpQuartersDelta = creditedXp,
        beriDelta = beri,
        beriBefore = beriBefore,
        beriAfter = beriAfter,
        xpQuartersAfter = draft.growth.xpQuarters,
        levelAfter = draft.growth.level,
      }
    end,
  }, nowSeconds)
  return normalize_result(self.profileStore, result, params.accountKey)
end

function LedgerMethods:spend_beri(params, nowSeconds)
  assert(type(params) == "table", "spend params required")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(is_non_empty_string(params.entryId), "entryId required")
  assert(is_non_empty_string(params.businessId), "businessId required")
  assert(is_positive_integer(params.amount), "amount must be a positive integer")
  local eventType = is_non_empty_string(params.eventType) and params.eventType or growth_ledger.EVENT_TYPE.BERI_SPEND
  local amount = params.amount
  local reason = params.reason

  local result = self.profileStore:apply_business_event({
    accountKey = params.accountKey,
    entryId = params.entryId,
    eventType = eventType,
    businessId = params.businessId,
    mutator = function(draft)
      local balance = draft.wallet.beriBalance
      if balance < amount then
        return false, "insufficient_beri"
      end
      draft.wallet.beriBalance = balance - amount
      return true, {
        eventType = eventType,
        businessId = params.businessId,
        spentBeri = amount,
        beriBefore = balance,
        beriAfter = draft.wallet.beriBalance,
        reason = reason,
      }
    end,
  }, nowSeconds)
  return normalize_result(self.profileStore, result, params.accountKey)
end

function LedgerMethods:purchase(params, nowSeconds)
  assert(type(params) == "table", "purchase params required")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(is_non_empty_string(params.entryId), "entryId required")
  assert(is_non_empty_string(params.businessId), "businessId required")
  local itemId = params.itemId
  local item = equipment.item_info(itemId)
  if not item then return { ok = false, reason = "invalid_item" } end
  if item.category == "ammo" and not self.is_cannon_ammo(itemId) then
    return { ok = false, reason = "invalid_ammo" }
  end
  local eventType = item.category == "ammo" and growth_ledger.EVENT_TYPE.AMMO_PURCHASE
    or growth_ledger.EVENT_TYPE.EQUIPMENT_PURCHASE

  local result = self.profileStore:apply_business_event({
    accountKey = params.accountKey,
    entryId = params.entryId,
    eventType = eventType,
    businessId = params.businessId,
    mutator = function(draft)
      local balance = draft.wallet.beriBalance
      local purchase = equipment.purchase(draft.equipment, itemId, draft.growth, balance)
      if purchase.reason == "already_owned" then
        return duplicate(purchase.reason, {
          itemId = itemId, costBeri = 0, beriBefore = balance, beriAfter = balance,
          owned = draft.equipment.owned,
        })
      end
      if not purchase.ok then
        return false, purchase.reason == "insufficient_balance" and "insufficient_beri" or purchase.reason
      end
      draft.wallet.beriBalance = purchase.balance
      draft.equipment = purchase.equipment
      return true, {
        eventType = eventType,
        businessId = params.businessId,
        itemId = itemId,
        costBeri = purchase.cost,
        beriBefore = balance,
        beriAfter = draft.wallet.beriBalance,
        owned = profile_schema.deep_copy(draft.equipment.owned),
      }
    end,
  }, nowSeconds)
  return normalize_result(self.profileStore, result, params.accountKey)
end

function LedgerMethods:equip_ammo(params, nowSeconds)
  assert(type(params) == "table", "equip params required")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(is_non_empty_string(params.entryId), "entryId required")
  assert(is_non_empty_string(params.businessId), "businessId required")
  local ammoId = params.ammoId
  if not is_positive_integer(ammoId) or ammoId > 5 or not self.is_cannon_ammo(ammoId) then
    return { ok = false, reason = "invalid_ammo" }
  end
  local eventType = growth_ledger.EVENT_TYPE.AMMO_EQUIP

  local result = self.profileStore:apply_business_event({
    accountKey = params.accountKey,
    entryId = params.entryId,
    eventType = eventType,
    businessId = params.businessId,
    mutator = function(draft)
      local selected = equipment.select_ammo(draft.equipment, ammoId)
      if not selected.ok then return false, selected.reason end
      if draft.equipment.ammoId == ammoId then
        return duplicate("ammo_already_equipped", { previousAmmoId = ammoId, ammoId = ammoId })
      end
      local previous = draft.equipment.ammoId
      draft.equipment = selected.equipment
      return true, {
        eventType = eventType,
        businessId = params.businessId,
        previousAmmoId = previous,
        ammoId = ammoId,
      }
    end,
  }, nowSeconds)
  return normalize_result(self.profileStore, result, params.accountKey)
end

local function freeze_death(draft, params, nowSeconds)
  local delaySeconds = params.reviveDelaySeconds or growth.revive_delay_seconds(draft.growth.level)
  local reviveAtSeconds = params.reviveAtSeconds or (nowSeconds + delaySeconds)
  local stats = draft.statistics
  stats.history.deaths = stats.history.deaths + 1
  stats.entry.deaths = stats.entry.deaths + 1
  if params.frozenBounty then kill_settlement.track_bounty(draft, params.frozenBounty) end
  draft.pendingDeath = {
    deathId = params.deathId,
    status = growth_ledger.DEATH_STATUS.PENDING,
    hitOrder = params.hitOrder,
    voyageId = params.victimVoyageId or params.voyageId,
    entryId = params.entryId,
    level = draft.growth.level,
    xpQuarters = draft.growth.xpQuarters,
    skills = profile_schema.deep_copy(draft.growth.skills),
    choices = profile_schema.deep_copy(draft.growth.choices),
    growthSnapshot = profile_schema.deep_copy(draft.growth),
    frozenAtSeconds = nowSeconds,
    reviveAtSeconds = reviveAtSeconds,
    remainingSeconds = math.max(0, reviveAtSeconds - nowSeconds),
    timerAnchorSeconds = nowSeconds,
    pauseReasons = {},
    frozenBounty = params.frozenBounty,
    postDeathRewards = {},
  }
end

function LedgerMethods:record_pending_death(params, nowSeconds)
  assert(type(params) == "table", "death params required")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(is_non_empty_string(params.entryId), "entryId required")
  assert(is_non_empty_string(params.deathId), "deathId required")
  if params.hitOrder ~= nil then
    assert(is_non_negative_integer(params.hitOrder), "hitOrder must be a non-negative integer")
  end
  if params.voyageId ~= nil then
    assert(is_non_empty_string(params.voyageId), "voyageId must be a non-empty string")
  end
  if params.frozenBounty ~= nil then
    assert(is_non_negative_integer(params.frozenBounty), "frozenBounty must be a non-negative integer")
  end
  if params.reviveDelaySeconds ~= nil then
    assert(is_non_negative_number(params.reviveDelaySeconds), "reviveDelaySeconds must be non-negative number")
  end
  if params.reviveAtSeconds ~= nil then
    assert(is_non_negative_number(params.reviveAtSeconds), "reviveAtSeconds must be non-negative number")
  end
  local eventType = growth_ledger.EVENT_TYPE.DEATH_FREEZE
  local businessId = params.businessId or params.deathId

  local result = self.profileStore:apply_business_event({
    accountKey = params.accountKey,
    entryId = params.entryId,
    eventType = eventType,
    businessId = businessId,
    mutator = function(draft)
      local pending = draft.pendingDeath
      if type(pending) == "table" and pending.status == growth_ledger.DEATH_STATUS.PENDING then
        if pending.deathId == params.deathId then
          return duplicate("death_already_pending", { deathId = params.deathId, pendingDeath = pending })
        end
        return false, "pending_death_exists"
      end
      if find_death_history(draft, params.deathId) then
        return duplicate("death_already_settled", { deathId = params.deathId })
      end
      freeze_death(draft, params, nowSeconds)
      return true, {
        eventType = eventType,
        businessId = businessId,
        deathId = params.deathId,
        pendingDeath = profile_schema.deep_copy(draft.pendingDeath),
      }
    end,
  }, nowSeconds)
  return normalize_result(self.profileStore, result, params.accountKey)
end

-- 第 2 步原子写：在乙档同一业务事件内先确保本次 pendingDeath 落盘，再写入待发确认 outgoingDeaths。
function LedgerMethods:confirm_kill_death(params, nowSeconds)
  validate_kill_reward_params(params)
  local eventType = growth_ledger.EVENT_TYPE.KILL_DEATH_CONFIRM
  local result = self.profileStore:apply_business_event({
    accountKey = params.accountKey,
    entryId = params.entryId,
    eventType = eventType,
    businessId = params.deathId,
    mutator = function(draft)
      local outgoing = draft.reconciliation.outgoingDeaths
      local existing = kill_settlement.find_record(outgoing, params.deathId)
      if not existing then
        local pending = draft.pendingDeath
        if type(pending) == "table" and pending.status == growth_ledger.DEATH_STATUS.PENDING
          and pending.deathId ~= params.deathId then
          return false, "pending_death_exists"
        end
        if not kill_settlement.find_victim_death(draft, params.deathId, params.victimVoyageId) then
          if draft.accountKey ~= params.victimAccountKey or params.entryId ~= params.victimEntryId
            or draft.lease.epoch ~= params.victimEpoch then return false, "victim_entry_mismatch" end
          if pending or find_death_history(draft, params.deathId) then return false, "victim_voyage_mismatch" end
          freeze_death(draft, params, nowSeconds)
        end
      end
      return kill_settlement.apply_confirm(draft, params, nowSeconds)
    end,
  }, nowSeconds)
  return normalize_result(self.profileStore, result, params.accountKey)
end

function LedgerMethods:settle_revival(params, nowSeconds)
  return revival_rules.settle(self, params, nowSeconds)
end

function LedgerMethods:tick_revival(params, nowSeconds)
  return revival_rules.tick(self, params, nowSeconds)
end

function LedgerMethods:set_revival_pause(params, nowSeconds)
  return revival_rules.set_pause(self, params, nowSeconds)
end

function LedgerMethods:confirm_revival_spawn(params, nowSeconds)
  return revival_rules.confirm_spawn(self, params, nowSeconds)
end

function LedgerMethods:credit_revive_count(params, nowSeconds)
  return revival_rules.credit_count(self, params, nowSeconds)
end

return growth_ledger
