-- 服务端 M1 主档业务记账：成长与万贝里入账、万贝里消费、买弹换弹与待处理阵亡冻结。
-- 升级、技能选择和复活惩罚由 M2 规则计算；本模块只把结果按事件类型和业务编号原子写入主档。
local profile_schema = require("server.rules.profile_schema")

local growth_ledger = {
  QUARTERS_PER_XP = 4,
  DEFAULT_AMMO_PRICES = {
    [1] = 0,
    [2] = 100,
    [3] = 200,
    [4] = 400,
    [5] = 800,
  },
  EVENT_TYPE = {
    BERI_SPEND = "beri_spend",
    AMMO_PURCHASE = "ammo_purchase",
    AMMO_EQUIP = "ammo_equip",
    DEATH_FREEZE = "death_freeze",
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

local function checked_add(base, delta)
  local total = (tonumber(base) or 0) + delta
  if total > profile_schema.MAX_SAFE_INTEGER then
    return nil
  end
  return total
end

local function contains_integer(list, target)
  for index = 1, #list do
    if list[index] == target then
      return true
    end
  end
  return false
end

local function insert_unique_sorted(list, value)
  if contains_integer(list, value) then
    return false
  end
  list[#list + 1] = value
  table.sort(list)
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
  if params.hitOrder ~= nil then
    return pendingDeath.hitOrder == nil or params.hitOrder > pendingDeath.hitOrder
  end
  return params.deferDuringDeath == true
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

local function normalize_result(store, result, accountKey, idempotentAbortDetails)
  result.mutated = result.ok == true and result.idempotentReplay ~= true
  if result.ok then
    result.result = profile_schema.deep_copy(result.opResult)
    return result
  end
  if result.reason == profile_schema.CANCEL_REASON.ABORTED_BY_MUTATOR and result.detail ~= nil then
    local detail = tostring(result.detail)
    result.abortReason = detail
    result.storeReason = result.reason
    local lease = store:get_active_lease(accountKey)
    if lease then
      result.profile = profile_schema.clone_profile(lease.profile)
      result.sessionProfileData = profile_schema.to_session_profile_data(lease.profile)
      result.revision = lease.profile.revision
    end
    if type(idempotentAbortDetails) == "table" and idempotentAbortDetails[detail] == true then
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
  local ammoPrices = {}
  for ammoId, price in pairs(growth_ledger.DEFAULT_AMMO_PRICES) do
    ammoPrices[ammoId] = price
  end
  if type(config.ammoPrices) == "table" then
    for ammoId, price in pairs(config.ammoPrices) do
      ammoPrices[ammoId] = price
    end
  end
  return setmetatable({
    profileStore = config.profileStore,
    ammoPrices = ammoPrices,
  }, LedgerMethods)
end

-- 同次提交本级经验增量、万贝里增量与操作回执；升级结算由主线程 M2 规则负责。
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

  local result = self.profileStore:apply_business_event({
    accountKey = params.accountKey,
    entryId = params.entryId,
    eventType = params.eventType,
    businessId = params.businessId,
    mutator = function(draft)
      if should_defer_during_death(draft.pendingDeath, params) then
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
      local xpAfter = checked_add(xpBefore, xpQuarters)
      local beriAfter = checked_add(beriBefore, beri)
      if not xpAfter then
        return false, "xp_overflow"
      end
      if not beriAfter then
        return false, "balance_overflow"
      end
      -- 仅累加本级四分之一整数；达到门槛后的升级与跨级补选由主线程按 M2 升级表处理。
      draft.growth.xpQuarters = xpAfter
      draft.wallet.beriBalance = beriAfter
      return true, {
        eventType = params.eventType,
        businessId = params.businessId,
        deferredUntilRevival = false,
        xpQuartersBefore = xpBefore,
        xpQuartersAfter = xpAfter,
        xpQuartersDelta = xpQuarters,
        beriBefore = beriBefore,
        beriAfter = beriAfter,
        beriDelta = beri,
        metadata = metadata,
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

function LedgerMethods:purchase_ammo(params, nowSeconds)
  assert(type(params) == "table", "purchase params required")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(is_non_empty_string(params.entryId), "entryId required")
  assert(is_non_empty_string(params.businessId), "businessId required")
  local ammoId = params.ammoId
  assert(is_positive_integer(ammoId) and ammoId <= 5, "ammoId must be an integer in 1..5")
  local price = self.ammoPrices[ammoId]
  assert(is_non_negative_integer(price), "ammo price missing")
  local eventType = growth_ledger.EVENT_TYPE.AMMO_PURCHASE

  local result = self.profileStore:apply_business_event({
    accountKey = params.accountKey,
    entryId = params.entryId,
    eventType = eventType,
    businessId = params.businessId,
    mutator = function(draft)
      if contains_integer(draft.equipment.owned, ammoId) then
        return false, "ammo_already_owned"
      end
      local balance = draft.wallet.beriBalance
      if balance < price then
        return false, "insufficient_beri"
      end
      draft.wallet.beriBalance = balance - price
      insert_unique_sorted(draft.equipment.owned, ammoId)
      return true, {
        eventType = eventType,
        businessId = params.businessId,
        ammoId = ammoId,
        costBeri = price,
        beriBefore = balance,
        beriAfter = draft.wallet.beriBalance,
        owned = profile_schema.deep_copy(draft.equipment.owned),
      }
    end,
  }, nowSeconds)
  return normalize_result(self.profileStore, result, params.accountKey, {
    ammo_already_owned = true,
  })
end

function LedgerMethods:equip_ammo(params, nowSeconds)
  assert(type(params) == "table", "equip params required")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(is_non_empty_string(params.entryId), "entryId required")
  assert(is_non_empty_string(params.businessId), "businessId required")
  local ammoId = params.ammoId
  assert(is_positive_integer(ammoId) and ammoId <= 5, "ammoId must be an integer in 1..5")
  local eventType = growth_ledger.EVENT_TYPE.AMMO_EQUIP

  local result = self.profileStore:apply_business_event({
    accountKey = params.accountKey,
    entryId = params.entryId,
    eventType = eventType,
    businessId = params.businessId,
    mutator = function(draft)
      if not contains_integer(draft.equipment.owned, ammoId) then
        return false, "ammo_not_owned"
      end
      if draft.equipment.ammoId == ammoId then
        return false, "ammo_already_equipped"
      end
      local previous = draft.equipment.ammoId
      draft.equipment.ammoId = ammoId
      return true, {
        eventType = eventType,
        businessId = params.businessId,
        previousAmmoId = previous,
        ammoId = ammoId,
      }
    end,
  }, nowSeconds)
  return normalize_result(self.profileStore, result, params.accountKey, {
    ammo_already_equipped = true,
  })
end

-- 冻结阵亡时刻的成长快照与倒计时，不立刻降级；后续惩罚和复活由主线程接线。
function LedgerMethods:record_pending_death(params, nowSeconds)
  assert(type(params) == "table", "death params required")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(is_non_empty_string(params.entryId), "entryId required")
  assert(is_non_empty_string(params.deathId), "deathId required")
  if params.hitOrder ~= nil then
    assert(is_non_negative_integer(params.hitOrder), "hitOrder must be a non-negative integer")
  end
  if params.reviveDelaySeconds ~= nil then
    assert(is_non_negative_integer(params.reviveDelaySeconds), "reviveDelaySeconds must be non-negative")
  end
  if params.reviveAtSeconds ~= nil then
    assert(is_non_negative_integer(params.reviveAtSeconds), "reviveAtSeconds must be non-negative")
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
          return false, "death_already_pending"
        end
        return false, "pending_death_exists"
      end
      if find_death_history(draft, params.deathId) then
        return false, "death_already_settled"
      end
      local delaySeconds = params.reviveDelaySeconds or (10 + 5 * draft.growth.level)
      local reviveAtSeconds = params.reviveAtSeconds or (nowSeconds + delaySeconds)
      draft.pendingDeath = {
        deathId = params.deathId,
        status = growth_ledger.DEATH_STATUS.PENDING,
        hitOrder = params.hitOrder or 0,
        level = draft.growth.level,
        xpQuarters = draft.growth.xpQuarters,
        skills = profile_schema.deep_copy(draft.growth.skills),
        choices = profile_schema.deep_copy(draft.growth.choices),
        growthSnapshot = profile_schema.deep_copy(draft.growth),
        frozenAtSeconds = nowSeconds,
        reviveAtSeconds = reviveAtSeconds,
        postDeathRewards = {},
      }
      return true, {
        eventType = eventType,
        businessId = businessId,
        deathId = params.deathId,
        pendingDeath = profile_schema.deep_copy(draft.pendingDeath),
      }
    end,
  }, nowSeconds)
  return normalize_result(self.profileStore, result, params.accountKey, {
    death_already_pending = true,
    death_already_settled = true,
  })
end

return growth_ledger
