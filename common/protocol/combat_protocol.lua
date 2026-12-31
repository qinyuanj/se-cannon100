-- 本人操作与战场消息共用 M0 通道。只在通过字段校验之后复制载荷。
local constants = require("common.core.constants")
local sea = require("common.protocol.sea_protocol")
local ship_stats = require("common.domain.ship_stats")
local equipment = require("common.domain.equipment")
local weapons = require("common.domain.weapons")
local growth_rules = require("common.domain.growth")
local MAX_ID_BYTES = 160
local DIRECTION_LENGTH_SQUARED_TOLERANCE = 0.001
local types = constants.MESSAGE_TYPES
local reject = constants.REJECT_REASON
local combat = {}

local function finite(n)
  return type(n) == "number" and n > -math.huge and n < math.huge
end

local function identifier(value)
  return type(value) == "string" and #value > 0 and #value <= MAX_ID_BYTES
end

combat.valid_identifier = identifier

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
    and math.abs(value.x * value.x + value.z * value.z - 1) < DIRECTION_LENGTH_SQUARED_TOLERANCE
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

local function valid_tier(tier)
  return integer(tier) and ship_stats.gun_columns(tier) ~= nil
end

local function valid_indices(values, limit, accepts)
  if type(values) ~= "table" then return false end
  local seen = {}
  for i, n in pairs(values) do
    if not integer(i) or i < 1 or i > #values or not integer(n) or n < 1 or seen[n] then return false end
    if limit and n > limit then return false end
    if accepts and not accepts(n) then return false end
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
    and weapons.is_known(value.weapon) and identifier(value.ammo)
    and (value.side == "left" or value.side == "right" or value.side == "bow")
    and position(value.shipPosition) and finite(value.shipHeadingDeg)
    and valid_tier(value.hullTier) and finite(value.scale) and value.scale > 0
    and position(value.origin) and position(value.target) and finite(value.duration) and value.duration >= 0
    and (value.radius == nil or (finite(value.radius) and value.radius >= 0))
    and valid_indices(value.inFlight, weapons.shot_count(value.weapon, value.hullTier)) and #value.inFlight > 0
end

local function valid_growth(growth)
  return only_fields(growth, {
    level = true, experience = true, balance = true, skills = true, choices = true, pendingChoices = true,
  }) and integer(growth.level) and growth.level > 0 and integer(growth.balance)
    and finite(growth.experience) and growth.experience >= 0 and growth.experience * 4 % 1 == 0
    and valid_indices(growth.skills) and valid_indices(growth.choices)
    and (growth.pendingChoices == nil or integer(growth.pendingChoices))
end

local function public_ship_fields(value)
  return (value.hp == nil or (finite(value.hp) and value.hp >= 0))
    and (value.maxHp == nil or (finite(value.maxHp) and value.maxHp > 0))
    and (value.shieldUntil == nil or finite(value.shieldUntil))
    and (value.hullTier == nil or valid_tier(value.hullTier))
    and (value.skin == nil or identifier(value.skin))
end

function combat.is_sunk(state)
  return state ~= nil and (state.death ~= nil or state.hp == 0)
end

function combat.needs_first_choice(state)
  local growth = state and state.growth
  return growth ~= nil and #growth.skills == 0 and #growth.choices > 0
end

local function valid_death(death)
  return only_fields(death, {
    id = true, reviveAt = true, paused = true, reviveNow = true, reviveSafe = true, settling = true,
  }) and identifier(death.id) and finite(death.reviveAt)
    and (death.paused == nil or type(death.paused) == "boolean")
    and (death.settling == nil or type(death.settling) == "boolean")
    and (death.reviveNow == nil or integer(death.reviveNow))
    and (death.reviveSafe == nil or integer(death.reviveSafe))
end

local function valid_pickup(receipt)
  return only_fields(receipt, {
    id = true, row = true, status = true, at = true, xpQuarters = true, moved = true,
  }) and identifier(receipt.id) and integer(receipt.row) and receipt.row >= 2 and receipt.row <= 18
    and (receipt.status == "pending" or receipt.status == "confirmed") and finite(receipt.at)
    and (receipt.xpQuarters == nil or integer(receipt.xpQuarters))
    and (receipt.moved == nil or type(receipt.moved) == "boolean")
end

local function valid_kill_reward(value)
  return only_fields(value, { deathId = true, status = true, beri = true, xpQuarters = true })
    and identifier(value.deathId) and (value.status == "pending" or value.status == "confirmed")
    and integer(value.beri) and integer(value.xpQuarters)
end

function combat.valid_state(value)
  if not only_fields(value, {
    cooldowns = true, hp = true, maxHp = true, growth = true, death = true, shieldUntil = true, streak = true,
    hullTier = true, skin = true, ammoId = true, sealedUntil = true,
    ownedAmmo = true, equipment = true, sprintUntil = true, stunnedUntil = true, repairUntil = true,
    chainStacks = true, igniteStacks = true, bounty = true, bountyEarned = true, killReward = true,
    pickup = true, boostUntil = true, stormUntil = true, rainUntil = true,
  }) or type(value.cooldowns) ~= "table" then return false end
  for weapon, deadline in pairs(value.cooldowns) do
    if not identifier(weapon) or not finite(deadline) then return false end
  end
  local death = value.death
  return public_ship_fields(value)
    and (value.ammoId == nil or weapons.is_cannon_ammo(value.ammoId))
    and (value.sealedUntil == nil or finite(value.sealedUntil))
    and (value.boostUntil == nil or finite(value.boostUntil))
    and (value.stormUntil == nil or finite(value.stormUntil))
    and (value.rainUntil == nil or finite(value.rainUntil))
    and (value.pickup == nil or valid_pickup(value.pickup))
    and (value.ownedAmmo == nil or valid_indices(value.ownedAmmo, nil, weapons.is_cannon_ammo))
    and (value.stunnedUntil == nil or finite(value.stunnedUntil))
    and (value.repairUntil == nil or finite(value.repairUntil))
    and (value.chainStacks == nil or (integer(value.chainStacks) and value.chainStacks <= 3))
    and (value.igniteStacks == nil or (integer(value.igniteStacks) and value.igniteStacks <= 10))
    and (value.equipment == nil or (only_fields(value.equipment, { owned = true })
      and valid_indices(value.equipment.owned, nil, equipment.is_gear)))
    and (value.sprintUntil == nil or finite(value.sprintUntil))
    and (value.streak == nil or integer(value.streak))
    and (value.bounty == nil or integer(value.bounty))
    and (value.bountyEarned == nil or integer(value.bountyEarned))
    and (value.killReward == nil or valid_kill_reward(value.killReward))
    and (value.growth == nil or valid_growth(value.growth))
    and (death == nil or valid_death(death))
end

local function header(kind, session, requestId)
  return {
    type = kind, protocolVersion = constants.PROTOCOL_VERSION, buildTag = constants.BUILD_TAG,
    entryId = session.entryId, voyageId = session.voyageId, requestId = requestId,
    connectionEpoch = session.connectionEpoch or 1,
  }
end

local function same_protocol(msg)
  return msg.protocolVersion == constants.PROTOCOL_VERSION and msg.buildTag == constants.BUILD_TAG
end

local function valid_header(msg, allowNoVoyage)
  return type(msg) == "table" and same_protocol(msg) and identifier(msg.entryId)
    and (identifier(msg.voyageId) or (allowNoVoyage and msg.voyageId == nil))
    and integer(msg.connectionEpoch) and msg.connectionEpoch > 0
end

local intentFields = {
  connectionEpoch = true,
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
  if not same_protocol(msg) then
    return false, reject.PROTOCOL_MISMATCH
  end
  if not valid_header(msg) or not identifier(msg.operationId)
    or not weapons.is_known(msg.weapon) or not valid_aim(msg) then
    return false, reject.INVALID_PAYLOAD
  end
  return true
end

function combat.build_weapon_intent(entryId, voyageId, operationId, intent, connectionEpoch)
  if type(intent) ~= "table" then return nil, reject.INVALID_PAYLOAD end
  local msg = header(types.WEAPON_INTENT, { entryId = entryId, voyageId = voyageId, connectionEpoch = connectionEpoch })
  msg.operationId = operationId
  msg.weapon, msg.aimMode, msg.target = intent.weapon, intent.aimMode, intent.target
  msg.direction, msg.rangeFraction = intent.direction, intent.rangeFraction
  local valid, reason = combat.validate_weapon_intent(msg)
  if not valid then return nil, reason end
  return copy(msg)
end

local actionHeader = {
  connectionEpoch = true, type = true, protocolVersion = true, buildTag = true, entryId = true,
  voyageId = true, operationId = true, action = true, deathId = true,
}

local function skill_number(value)
  return integer(value) and growth_rules.skill_info(value) ~= nil
end

local actionFields = {
  sprint = {},
  repair = {},
  choose_skill = { choiceNumber = skill_number, skillId = skill_number },
  select_ammo = { ammoId = weapons.is_cannon_ammo },
  purchase_ammo = { ammoId = function(id) return weapons.is_cannon_ammo(id) and id ~= 1 end },
  purchase_equipment = { itemId = equipment.is_gear },
  shop = { open = function(value) return type(value) == "boolean" end },
  revive = { route = function(route) return route == "revive_now" or route == "revive_safe" end },
}

function combat.can_use_while_sunk(action)
  return action == "shop" or action == "purchase_ammo" or action == "purchase_equipment"
    or action == "select_ammo" or action == "revive"
end

local function valid_action_header(msg)
  if msg.deathId ~= nil then
    return combat.can_use_while_sunk(msg.action) and identifier(msg.deathId) and valid_header(msg, true)
  end
  return msg.action ~= "revive" and valid_header(msg)
end

function combat.validate_intent(msg)
  if type(msg) ~= "table" or msg.type ~= types.SHIP_ACTION then return combat.validate_weapon_intent(msg) end
  if not same_protocol(msg) then return false, reject.PROTOCOL_MISMATCH end
  local fields = actionFields[msg.action]
  if not fields or not valid_action_header(msg) or not identifier(msg.operationId) then
    return false, reject.INVALID_PAYLOAD
  end
  for key in pairs(msg) do
    if not actionHeader[key] and not fields[key] then return false, reject.INVALID_PAYLOAD end
  end
  for key, validate in pairs(fields) do
    if not validate(msg[key]) then return false, reject.INVALID_PAYLOAD end
  end
  return true
end

function combat.build_ship_action(entryId, voyageId, operationId, intent, connectionEpoch)
  if type(intent) ~= "table" then return nil, reject.INVALID_PAYLOAD end
  local msg = header(types.SHIP_ACTION, { entryId = entryId, voyageId = voyageId, connectionEpoch = connectionEpoch })
  msg.operationId, msg.action, msg.deathId = operationId, intent.action, intent.deathId
  for key in pairs(actionFields[intent.action] or {}) do msg[key] = intent[key] end
  local valid, reason = combat.validate_intent(msg)
  if not valid then return nil, reason end
  return msg
end

function combat.valid_receipt(msg)
  if type(msg) ~= "table" or not valid_action_header(msg) or not identifier(msg.operationId)
    or (msg.snapshotVersion ~= nil and (not integer(msg.snapshotVersion) or msg.snapshotVersion == 0))
    or (msg.cooldownUntil ~= nil and not finite(msg.cooldownUntil)) then return false end
  if msg.type == types.SHIP_ACTION_RECEIPT then
    if msg.weapon or msg.salvo or not actionFields[msg.action] then return false end
    if msg.accepted == false then return identifier(msg.reason) and msg.ammoId == nil and msg.sprintUntil == nil end
    if msg.accepted ~= true or msg.reason ~= nil or msg.snapshotVersion == nil then return false end
    if msg.action == "sprint" then
      return msg.ammoId == nil and finite(msg.sprintUntil) and finite(msg.cooldownUntil)
        and msg.sprintUntil <= msg.cooldownUntil
    end
    if msg.sprintUntil ~= nil then return false end
    if msg.action == "repair" then return msg.ammoId == nil and finite(msg.cooldownUntil) end
    if msg.cooldownUntil ~= nil then return false end
    if msg.action == "select_ammo" or msg.action == "purchase_ammo" then
      return actionFields[msg.action].ammoId(msg.ammoId)
    end
    return msg.ammoId == nil
  end
  if msg.type ~= types.WEAPON_RECEIPT or msg.action ~= nil or not weapons.is_known(msg.weapon) then return false end
  if msg.accepted == false then return identifier(msg.reason) and msg.salvo == nil end
  return msg.accepted == true and msg.reason == nil and msg.snapshotVersion ~= nil and msg.cooldownUntil ~= nil
    and valid_salvo(msg.salvo) and msg.salvo.voyageId == msg.voyageId and msg.salvo.weapon == msg.weapon
end

function combat.build_receipt(intent, version, result)
  if type(result) ~= "table" then result = {} end
  local kind = intent.action and types.SHIP_ACTION_RECEIPT or types.WEAPON_RECEIPT
  local receipt = header(kind, intent)
  receipt.operationId, receipt.weapon = intent.operationId, intent.weapon
  if intent.action then
    receipt.action, receipt.deathId = intent.action, intent.deathId
    receipt.ammoId, receipt.sprintUntil = result.ammoId, result.sprintUntil
  end
  receipt.snapshotVersion, receipt.accepted = version, result.accepted
  receipt.reason, receipt.cooldownUntil, receipt.salvo = result.reason, result.cooldownUntil, result.salvo
  if not combat.valid_receipt(receipt) then
    receipt.accepted, receipt.reason = false, "invalid_weapon_result"
    receipt.cooldownUntil, receipt.salvo, receipt.ammoId, receipt.sprintUntil = nil, nil, nil, nil
  end
  return copy(receipt)
end

function combat.apply_receipt(state, receipt)
  if receipt.cooldownUntil then state.cooldowns[receipt.weapon or receipt.action] = receipt.cooldownUntil end
  if receipt.action == "sprint" and receipt.accepted then state.sprintUntil = receipt.sprintUntil end
  if receipt.action == "select_ammo" and receipt.accepted then state.ammoId = receipt.ammoId end
end

function combat.valid_object(obj)
  if type(obj) ~= "table" or not identifier(obj.id) then return false end
  if obj.kind == "salvo" then return valid_salvo(obj) end
  if obj.kind == "ship" then
    return only_fields(obj, {
      kind = true, id = true, position = true, hp = true, hullTier = true, skin = true, maxHp = true, shieldUntil = true,
      tenKillScaled = true, overhead = true, igniteStacks = true, chainStacks = true, repairUntil = true,
    })
      and (obj.overhead == nil or sea.valid_overhead(obj.overhead))
      and (obj.tenKillScaled == nil or type(obj.tenKillScaled) == "boolean")
      and (obj.igniteStacks == nil or (integer(obj.igniteStacks) and obj.igniteStacks >= 1 and obj.igniteStacks <= 10))
      and (obj.chainStacks == nil or (integer(obj.chainStacks) and obj.chainStacks >= 1 and obj.chainStacks <= 3))
      and (obj.repairUntil == nil or finite(obj.repairUntil))
      and position(obj.position) and public_ship_fields(obj)
  end
  return only_fields(obj, { kind = true, id = true, position = true, batch = true, item = true })
    and obj.kind == "pickup" and position(obj.position) and integer(obj.batch)
    and (obj.item == "chest" or obj.item == "bottle")
end

function combat.valid_hit(hit)
  local isTable = type(hit) == "table"
  local surface = isTable and hit.surface or nil
  local validSurface = surface == nil or surface == "ship" or surface == "shield"
    or surface == "chest" or surface == "terrain" or surface == "gate"
    or surface == "boundary" or surface == "water"
  local damageVictim = isTable and (hit.targetVoyageId ~= nil or hit.hp ~= nil or hit.deathId ~= nil)
  return only_fields(hit, {
    salvoId = true, voyageId = true, shotIndex = true, targetVoyageId = true, position = true,
    radius = true, hp = true, deathId = true, surface = true, shieldedVoyageId = true,
  }) and identifier(hit.salvoId) and identifier(hit.voyageId)
    and integer(hit.shotIndex) and hit.shotIndex > 0 and position(hit.position)
    and (hit.radius == nil or (finite(hit.radius) and hit.radius >= 0))
    and (hit.targetVoyageId == nil or identifier(hit.targetVoyageId))
    and (hit.hp == nil or (finite(hit.hp) and hit.hp >= 0))
    and (hit.deathId == nil or identifier(hit.deathId))
    and validSurface
    and (hit.shieldedVoyageId == nil or identifier(hit.shieldedVoyageId))
    and (hit.shieldedVoyageId == nil or surface == "shield")
    and (surface ~= "shield" or (hit.shieldedVoyageId ~= nil and not damageVictim))
end

function combat.valid_ram(ram)
  return type(ram) == "table" and only_fields(ram, {
    voyageId = true, targetVoyageId = true, position = true,
  }) and identifier(ram.voyageId) and identifier(ram.targetVoyageId)
    and ram.voyageId ~= ram.targetVoyageId and position(ram.position)
end

function combat.build_versions(session, areaVersion)
  local msg = header(types.SYNC_VERSIONS, session)
  msg.snapshotVersion = session.snapshotVersion
  msg.areaVersion = areaVersion
  return msg
end

function combat.valid_versions(msg)
  return valid_header(msg, true) and msg.type == types.SYNC_VERSIONS
    and (msg.voyageId ~= nil or msg.areaVersion == 0)
    and integer(msg.snapshotVersion) and msg.snapshotVersion > 0 and integer(msg.areaVersion)
end

function combat.build_area_request(snapshot, requestId, appliedAreaVersion)
  local msg = header(types.AREA_REQUEST, snapshot, requestId)
  if appliedAreaVersion ~= nil then msg.appliedAreaVersion = appliedAreaVersion end
  return msg
end

function combat.valid_area_request(msg)
  return valid_header(msg) and msg.type == types.AREA_REQUEST and identifier(msg.requestId)
    and only_fields(msg, {
      connectionEpoch = true,
      type = true, protocolVersion = true, buildTag = true, entryId = true, voyageId = true, requestId = true,
      appliedAreaVersion = true,
    }) and (msg.appliedAreaVersion == nil or (integer(msg.appliedAreaVersion) and msg.appliedAreaVersion >= 0))
end

local function valid_claim(claim)
  return only_fields(claim, {
    id = true, item = true, batch = true, voyageId = true, position = true, at = true,
  }) and identifier(claim.id) and identifier(claim.voyageId) and integer(claim.batch)
    and (claim.item == "chest" or claim.item == "bottle") and position(claim.position) and finite(claim.at)
end

local function valid_events(events, validate)
  if events == nil then return true end
  if type(events) ~= "table" then return false end
  local count = 0
  for index, event in pairs(events) do
    if not integer(index) or index < 1 or index > #events or not validate(event) then return false end
    count = count + 1
  end
  return count == #events
end

function combat.build_area_message(session, version, request, objects, removed, hits, claims, rams)
  local kind = request and types.AREA_SNAPSHOT or types.AREA_DELTA
  local msg = header(kind, session, request and request.requestId)
  msg.areaVersion = version
  msg.objects = copy(objects)
  msg.removed = request and {} or removed
  if hits and #hits > 0 then msg.hits = copy(hits) end
  if claims and #claims > 0 then
    msg.claims = copy(claims)
    if request and request.appliedAreaVersion ~= nil then msg.claimReplay = true end
  end
  if not request and rams and #rams > 0 then msg.rams = copy(rams) end
  return msg
end

function combat.valid_area_message(msg)
  if not valid_header(msg) or not integer(msg.areaVersion) or type(msg.objects) ~= "table"
    or type(msg.removed) ~= "table" then return false end
  local replay = false
  if msg.type == types.AREA_SNAPSHOT then
    if not identifier(msg.requestId) or next(msg.removed) or msg.hits ~= nil
      or msg.rams ~= nil
      or (msg.claimReplay ~= nil and msg.claimReplay ~= true) then return false end
    replay = msg.claimReplay == true
    if replay ~= (msg.claims ~= nil) then return false end
  elseif msg.type ~= types.AREA_DELTA or msg.requestId ~= nil then
    return false
  elseif msg.claimReplay ~= nil then
    return false
  end
  if msg.hit ~= nil or not valid_events(msg.hits, combat.valid_hit)
    or not valid_events(msg.claims, valid_claim)
    or not valid_events(msg.rams, combat.valid_ram) then return false end
  if replay and #msg.claims == 0 then return false end
  for id, object in pairs(msg.objects) do
    if not combat.valid_object(object) or id ~= object.id then return false end
  end
  for i, id in pairs(msg.removed) do
    if not integer(i) or i < 1 or i > #msg.removed or not identifier(id) or msg.objects[id] then return false end
  end
  return true
end

return combat
