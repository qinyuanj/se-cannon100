-- 本人操作与战场消息共用 M0 通道。只在通过字段校验之后复制载荷。
local constants = require("common.m0.constants")
local types = constants.MESSAGE_TYPES
local reject = constants.REJECT_REASON
local combat = {}

local function finite(n)
  return type(n) == "number" and n > -math.huge and n < math.huge
end

local function identifier(value)
  return type(value) == "string" and #value > 0 and #value <= 160
end

local function only_fields(value, allowed)
  if type(value) ~= "table" then return false end
  for key in pairs(value) do
    if not allowed[key] then return false end
  end
  return true
end

local function position(value)
  return only_fields(value, { x = true, y = true, z = true })
    and finite(value.x) and finite(value.y) and finite(value.z)
end

local function direction(value)
  return only_fields(value, { x = true, z = true }) and finite(value.x) and finite(value.z)
    and math.abs(value.x * value.x + value.z * value.z - 1) < 0.001
end

local function copy(value)
  if type(value) ~= "table" then return value end
  local result = {}
  for key, item in pairs(value) do result[key] = copy(item) end
  return result
end

combat.copy = copy

local function integer(n)
  return math.type(n) == "integer" and n >= 0
end

local function valid_indices(values)
  if type(values) ~= "table" then return false end
  local seen = {}
  for i, n in pairs(values) do
    if not integer(i) or i < 1 or i > #values or not integer(n) or n < 1 or seen[n] then return false end
    seen[n] = true
  end
  for i = 1, #values do
    if values[i] == nil then return false end
  end
  return true
end

local salvoFields = {
  kind = true, id = true, voyageId = true, firedAt = true, weapon = true, ammo = true, side = true,
  shipPosition = true, shipHeadingDeg = true, hullTier = true, scale = true, origin = true, target = true,
  duration = true, inFlight = true, radius = true,
}

local function valid_salvo(value)
  return only_fields(value, salvoFields) and value.kind == "salvo" and identifier(value.id)
    and identifier(value.voyageId) and finite(value.firedAt)
    and (value.weapon == "cannon" or value.weapon == "torpedo") and identifier(value.ammo)
    and (value.side == "left" or value.side == "right" or value.side == "bow")
    and position(value.shipPosition) and finite(value.shipHeadingDeg)
    and integer(value.hullTier) and value.hullTier > 0 and finite(value.scale) and value.scale > 0
    and position(value.origin) and position(value.target) and finite(value.duration) and value.duration >= 0
    and (value.radius == nil or (finite(value.radius) and value.radius >= 0))
    and valid_indices(value.inFlight) and #value.inFlight > 0
end

local function valid_growth(growth)
  return only_fields(growth, {
    level = true, experience = true, balance = true, skills = true, choices = true, pendingChoices = true,
  }) and integer(growth.level) and growth.level > 0 and integer(growth.experience) and integer(growth.balance)
    and valid_indices(growth.skills) and valid_indices(growth.choices)
    and (growth.pendingChoices == nil or integer(growth.pendingChoices))
end

function combat.valid_state(value)
  if not only_fields(value, {
    cooldowns = true, hp = true, maxHp = true, growth = true, death = true, shieldUntil = true, streak = true,
  }) or type(value.cooldowns) ~= "table" then return false end
  for weapon, deadline in pairs(value.cooldowns) do
    if not identifier(weapon) or not finite(deadline) then return false end
  end
  local death = value.death
  return (value.hp == nil or (finite(value.hp) and value.hp >= 0))
    and (value.maxHp == nil or (finite(value.maxHp) and value.maxHp > 0))
    and (value.shieldUntil == nil or finite(value.shieldUntil))
    and (value.streak == nil or integer(value.streak))
    and (value.growth == nil or valid_growth(value.growth))
    and (death == nil or (only_fields(death, { id = true, reviveAt = true })
      and identifier(death.id) and finite(death.reviveAt)))
end

local intentFields = {
  type = true, protocolVersion = true, buildTag = true, entryId = true, voyageId = true, operationId = true,
  weapon = true, aimMode = true, direction = true, rangeFraction = true, target = true,
}

local function valid_aim(msg)
  if msg.target ~= nil then
    return msg.aimMode == "drag" and position(msg.target) and msg.direction == nil and msg.rangeFraction == nil
  end
  if not direction(msg.direction) or not finite(msg.rangeFraction) then return false end
  if msg.aimMode == "tap" then return msg.rangeFraction == 1 end
  return msg.aimMode == "drag" and msg.rangeFraction >= 0 and msg.rangeFraction <= 1
end

function combat.validate_weapon_intent(msg)
  if not only_fields(msg, intentFields) or msg.type ~= types.WEAPON_INTENT then
    return false, reject.INVALID_PAYLOAD
  end
  if msg.protocolVersion ~= constants.PROTOCOL_VERSION or msg.buildTag ~= constants.BUILD_TAG then
    return false, reject.PROTOCOL_MISMATCH
  end
  if not identifier(msg.entryId) or not identifier(msg.voyageId) or not identifier(msg.operationId)
    or (msg.weapon ~= "cannon" and msg.weapon ~= "torpedo") or not valid_aim(msg) then
    return false, reject.INVALID_PAYLOAD
  end
  return true
end

function combat.build_weapon_intent(entryId, voyageId, operationId, intent)
  if type(intent) ~= "table" then return nil, reject.INVALID_PAYLOAD end
  local msg = {
    type = types.WEAPON_INTENT, protocolVersion = constants.PROTOCOL_VERSION, buildTag = constants.BUILD_TAG,
    entryId = entryId, voyageId = voyageId, operationId = operationId,
    weapon = intent.weapon, aimMode = intent.aimMode, target = intent.target,
    direction = intent.direction, rangeFraction = intent.rangeFraction,
  }
  local valid, reason = combat.validate_weapon_intent(msg)
  if not valid then return nil, reason end
  return copy(msg)
end

function combat.valid_receipt(msg)
  if type(msg) ~= "table" or msg.type ~= types.WEAPON_RECEIPT
    or msg.protocolVersion ~= constants.PROTOCOL_VERSION or msg.buildTag ~= constants.BUILD_TAG
    or not identifier(msg.entryId) or not identifier(msg.voyageId) or not identifier(msg.operationId)
    or (msg.weapon ~= "cannon" and msg.weapon ~= "torpedo")
    or (msg.snapshotVersion ~= nil and (not integer(msg.snapshotVersion) or msg.snapshotVersion == 0))
    or (msg.cooldownUntil ~= nil and not finite(msg.cooldownUntil)) then return false end
  if msg.accepted == false then return identifier(msg.reason) and msg.salvo == nil end
  return msg.accepted == true and msg.reason == nil and msg.snapshotVersion ~= nil and msg.cooldownUntil ~= nil
    and valid_salvo(msg.salvo) and msg.salvo.voyageId == msg.voyageId and msg.salvo.weapon == msg.weapon
end

function combat.build_receipt(intent, version, result)
  if type(result) ~= "table" then result = {} end
  local receipt = {
    type = types.WEAPON_RECEIPT, protocolVersion = constants.PROTOCOL_VERSION, buildTag = constants.BUILD_TAG,
    entryId = intent.entryId, voyageId = intent.voyageId, operationId = intent.operationId,
    weapon = intent.weapon, snapshotVersion = version, accepted = result.accepted,
    reason = result.reason, cooldownUntil = result.cooldownUntil, salvo = result.salvo,
  }
  if not combat.valid_receipt(receipt) then
    receipt.accepted, receipt.reason = false, "invalid_weapon_result"
    receipt.cooldownUntil, receipt.salvo = nil, nil
  end
  return copy(receipt)
end

return combat
