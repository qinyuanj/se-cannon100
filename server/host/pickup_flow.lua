local constants = require("common.core.constants")
local registry = require("server.rules.session_registry")
local profile_schema = require("server.rules.profile_schema")
local profile_store = require("server.rules.profile_store")

local MAX_RETRY_BASE_SECONDS = 4

local pickup_flow = {}
local Methods = {}
Methods.__index = Methods

function pickup_flow.new(progression)
  return setmetatable({ progression = progression, pending = {} }, Methods)
end

local function credit(ledger, params, now)
  if not params.diamonds then return ledger:credit_reward(params, now) end
  return ledger.profileStore:apply_business_event({
    accountKey = params.accountKey, entryId = params.entryId,
    eventType = params.eventType, businessId = params.businessId,
    mutator = function(draft)
      local after = draft.wallet.diamondBalance + params.diamonds
      if after > profile_schema.MAX_SAFE_INTEGER then return false, "balance_overflow" end
      draft.wallet.diamondBalance = after
      return true, { diamondDelta = params.diamonds, diamondBalance = after }
    end,
  }, now)
end

local function submit(self, runtime, session, award)
  self.pending[award.businessId] = award
  award.retryAt = nil
  local function retry(operation)
    award.retryAttempts = (award.retryAttempts or 0) + 1
    local base = math.min(
      MAX_RETRY_BASE_SECONDS,
      constants.SYNC_RETRY_INTERVAL_SECONDS * (2 ^ math.max(0, award.retryAttempts - 1))
    )
    local key = table.concat({
      tostring(award.accountKey or ""),
      tostring(award.businessId or ""),
      "pickup",
      tostring(operation or "write"),
    }, ":")
    award.retryAt = self.progression.bridge:_now() + profile_store.staggered_retry_delay(key, base)
  end
  if self.progression.revival:awaiting_freeze(session.entryId, award.hitOrder) then return retry("await_freeze") end
  self.progression:write(runtime, session, credit, award, function(result)
    if self.pending[award.businessId] ~= award then return end
    if not result.ok then return retry("write") end
    self.pending[award.businessId] = nil
    local current = registry.get_session(runtime.registry, award.accountKey)
    local receipt = current and current.combat.pickup
    if receipt and current.voyageId == award.voyageId and receipt.id == award.businessId then
      receipt.status = "confirmed"
      runtime:update_combat_state(current, current.combat, true)
    end
  end)
end

function Methods:claim(runtime, event)
  local owner, object, reward = event.session, event.object, event.reward
  local session = registry.get_session(runtime.registry, owner.accountKey)
  if not session or session.entryId ~= owner.entryId or session.voyageId ~= owner.voyageId then return end
  if self.pending[object.id] then return end
  local needsWrite = reward.beri or reward.diamonds or (reward.xpQuarters or 0) > 0
  local receipt = {
    id = object.id, row = reward.row, at = event.time, xpQuarters = reward.xpQuarters,
    status = needsWrite and "pending" or "confirmed",
  }
  if reward.effect == "drift" then receipt.moved = event.destination ~= nil end
  session.combat.pickup = receipt
  runtime:update_combat_state(session, session.combat, true)
  if needsWrite then
    submit(self, runtime, session, {
      eventType = "pickup", businessId = object.id, voyageId = owner.voyageId,
      accountKey = owner.accountKey, entryId = owner.entryId, hitOrder = self.progression:next_hit_order(),
      xpQuarters = reward.xpQuarters, beri = reward.beri, diamonds = reward.diamonds,
      metadata = { row = reward.row, batch = object.batch },
    })
  end
end

local function ordered_awards(self, include)
  local awards = {}
  for _, award in pairs(self.pending) do
    if include(award) then awards[#awards + 1] = award end
  end
  table.sort(awards, function(a, b) return a.hitOrder < b.hitOrder end)
  return awards
end

function Methods:retry(runtime, now)
  if not next(self.pending) then return end
  local due = ordered_awards(self, function(award)
    return award.retryAt and now >= award.retryAt
  end)
  for _, award in ipairs(due) do
    local session = registry.get_session(runtime.registry, award.accountKey)
    if session and session.entryId == award.entryId then
      submit(self, runtime, session, award)
    end
  end
end

-- 在原账号队列的末尾核对，既覆盖退避中的奖励，也覆盖离场时尚未返回的写入。
function Methods:prepare_leave(session)
  if not next(self.pending) then return end
  local awards = ordered_awards(self, function(award) return award.entryId == session.entryId end)
  if #awards == 0 then return end
  for _, award in ipairs(awards) do self.pending[award.businessId] = nil end
  local service = self.progression
  return function(now)
    local lease = service.bridge.store:get_active_lease(session.accountKey)
    if not lease or lease.entryId ~= session.entryId then return end
    for _, award in ipairs(awards) do
      local opId = profile_schema.make_event_op_id(award.eventType, award.businessId)
      if not lease.profile.processedOps[opId] then
        local result = credit(service.ledger, award, now)
        if not result.ok then return { opId = opId, reason = result.reason } end
      end
    end
  end
end

return pickup_flow
