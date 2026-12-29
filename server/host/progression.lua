local combat = require("common.protocol.combat_protocol")
local growth_ledger = require("server.rules.growth_ledger")
local revival_flow = require("server.host.revival_flow")

local progression = {}
local Methods = {}
Methods.__index = Methods

function progression.new(bridge)
  local service = setmetatable({
    bridge = bridge,
    ledger = growth_ledger.new({ profileStore = bridge.store }),
  }, Methods)
  service.revival = revival_flow.new(service)
  return service
end

local function purchase(ledger, params, now)
  return ledger:purchase(params, now)
end

local profileActions = {
  choose_skill = function(ledger, params, now) return ledger:choose_skill(params, now) end,
  purchase_ammo = purchase,
  purchase_equipment = purchase,
  select_ammo = function(ledger, params, now) return ledger:equip_ammo(params, now) end,
}

function Methods.handles(action)
  return profileActions[action] ~= nil or action == "shop" or action == "revive"
end

function Methods:write(runtime, session, method, params, callback)
  params.accountKey, params.entryId = session.accountKey, session.entryId
  self.bridge:enqueue_write(runtime, params, function(_, fields, now)
    return method(self.ledger, fields, now)
  end, function(result, valid)
    if not valid then return end
    if result.ok and result.sessionProfileData then
      runtime:apply_profile(session, result.sessionProfileData)
    end
    if result.ok and runtime and type(runtime.hooks) == "table"
      and type(runtime.hooks.onConfirmedEconomy) == "function" then
      local player = runtime.playersByAccount and runtime.playersByAccount[session.accountKey] or nil
      pcall(runtime.hooks.onConfirmedEconomy, runtime, player, session, params, result)
    end
    if callback then callback(result) end
  end)
end

function Methods:credit_reward(runtime, session, reward, callback)
  self:write(runtime, session, function(ledger, params, now)
    return ledger:credit_reward(params, now)
  end, reward, callback)
end

-- 供 #34 拾取或命中分发取得与击沉同一尺度的服务端单调命中顺序。
function Methods:next_hit_order()
  return self.revival:next_hit_order()
end

function Methods:reconcile_kills(runtime, session)
  return self.revival:reconcile_kills(runtime, session)
end

function Methods:submit(runtime, session, intent, complete)
  local death = session.combat.death
  if death and (not combat.can_use_while_sunk(intent.action) or intent.deathId ~= death.id) then
    return complete({ accepted = false, reason = "dead" })
  end
  if not death and combat.needs_first_choice(session.combat) and intent.action ~= "choose_skill" then
    return complete({ accepted = false, reason = "first_choice_required" })
  end
  if intent.action == "shop" or intent.action == "revive" then
    return self.revival:submit(runtime, session, intent, complete)
  end
  if death and death.settling then return complete({ accepted = false, reason = "death_already_settled" }) end
  local method = profileActions[intent.action]
  if not method then return complete({ accepted = false, reason = "invalid_action" }) end
  self:write(runtime, session, method, {
    businessId = session.entryId .. ":" .. intent.operationId,
    choiceNumber = intent.choiceNumber, skillId = intent.skillId,
    itemId = intent.itemId or intent.ammoId, ammoId = intent.ammoId,
  }, function(result)
    if not result.ok then
      complete({ accepted = false, reason = result.reason or "write_failed",
        retryable = result.retryable or result.throttled, retryAfterSeconds = result.retryAfterSeconds })
      return
    end
    complete({ accepted = true, ammoId = intent.ammoId })
  end)
end

return progression
