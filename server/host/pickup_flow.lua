local constants = require("common.m0.constants")
local registry = require("server.rules.session_registry")
local profile_schema = require("server.rules.profile_schema")

local pickup_flow = {}
local Methods = {}
Methods.__index = Methods

function pickup_flow.new(progression)
  return setmetatable({ progression = progression, retries = {} }, Methods)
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
  local function retry()
    award.retryAt = self.progression.bridge:_now() + constants.SYNC_RETRY_INTERVAL_SECONDS
    self.retries[award.businessId] = award
  end
  if self.progression.revival:awaiting_freeze(session.entryId, award.hitOrder) then return retry() end
  self.progression:write(runtime, session, credit, award, function(result)
    if not result.ok then return retry() end
    -- 钱包随主档回执更新，迟到的提示只能确认本航次仍在显示的那一批。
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

function Methods:retry(runtime, now, leaving)
  for id, award in pairs(self.retries) do
    local closing = leaving and leaving.entryId == award.entryId
    if closing or now >= award.retryAt then
      self.retries[id] = nil
      local session = registry.get_session(runtime.registry, award.accountKey)
      if session and session.entryId == award.entryId then
        submit(self, runtime, session, award)
      end
    end
  end
end

return pickup_flow
