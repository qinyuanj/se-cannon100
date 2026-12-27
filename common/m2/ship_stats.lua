-- M1/M2 共用的整船纯属性计算。兼容 M1 扁平字段，也接受 { growth, equipment, skinKey }。
local constants = require("common.m0.constants")
local growth = require("common.m2.growth")
local equipment = require("common.m2.equipment")

local ship_stats = { MAX_LEVEL = growth.MAX_LEVEL }
local columns = { 3, 4, 4, 5, 5, 6, 6 }
local decks = { 1, 1, 2, 2, 2, 2, 3 }
local reinforcementPercents = { 10, 20, 35, 50 }
local skinModifiers = {
  skin_01 = { speed = 1 },
  skin_02 = { hp = 100 },
  skin_03 = { torpedoDamage = 10 },
  skin_04 = { igniteTick = 10 },
  skin_05 = { solidDamage = 10 },
  skin_06 = { speed = 2 },
  skin_07 = { torpedoDamage = 20 },
  skin_08 = { igniteTick = 20 },
  skin_09 = { hp = 200 },
  skin_10 = { solidDamage = 20 },
}

local function normalized_skin_key(skinKey)
  if math.type(skinKey) == "integer" and skinKey >= 1 and skinKey <= 10 then
    return string.format("skin_%02d", skinKey)
  end
  return skinKey
end

local function max_hp(base, bonusPercent)
  return (base * (100 + bonusPercent) + 50) // 100
end

local function sail_cumulative_speed(sailId)
  local bonus = 0
  for id = 6, sailId or 6 do
    bonus = bonus + equipment.item_info(id).sailSpeedIncrease
  end
  return bonus
end

local function legacy_sail_limit(tier)
  local result = 6
  for id = 6, 9 do
    if tier >= equipment.item_info(id).minHullTier then
      result = id
    end
  end
  return result
end

function ship_stats.level_info(level)
  return growth.level_info(level)
end

function ship_stats.gun_columns(tier)
  return columns[tier]
end

function ship_stats.cannon_count(tier)
  return columns[tier] * decks[tier]
end

function ship_stats.torpedo_count(tier)
  return tier >= 5 and 2 or 1
end

function ship_stats.skin_modifiers(skinKey)
  local key = normalized_skin_key(skinKey)
  local source = skinModifiers[key] or {}
  return {
    hp = source.hp or 0,
    speed = source.speed or 0,
    solidDamage = source.solidDamage or 0,
    torpedoDamage = source.torpedoDamage or 0,
    igniteTick = source.igniteTick or 0,
  }
end

function ship_stats.resolve(profile)
  profile = profile or {}
  local growthInput = profile.growth
  local level = (growthInput and growthInput.level) or profile.level or 1
  local skills = (growthInput and growthInput.skills) or profile.skills or {}
  local baseHp = growth.level_info(level).baseHp
  local learned = {}
  for _, id in ipairs(skills) do
    learned[id] = true
  end

  local tier = growth.hull_tier(skills, level)
  local reinforcementRank = growth.chain_rank(learned, level, { 23, 24, 25, 26 })
  local bonus = reinforcementRank > 0 and reinforcementPercents[reinforcementRank] or 0
  local equipmentInput = profile.equipment
  local useOwned = equipmentInput ~= nil or profile.owned ~= nil
  local ownedEquipment = equipmentInput or { owned = profile.owned, ammoId = profile.ammoId }
  local active = useOwned and equipment.effective(ownedEquipment, skills, level) or nil

  local sailId, sailSpeed, armorId, armorHpValue, cannonId, torpedoId, ramId
  local ramDamagePercent, ramSelfDamagePercent
  if active then
    sailId, sailSpeed = active.sailId, active.sailSpeed
    armorId, armorHpValue = active.armorId, active.armorHp
    cannonId, torpedoId, ramId = active.cannonId, active.torpedoId, active.ramId
    ramDamagePercent, ramSelfDamagePercent = active.ramDamagePercent, active.ramSelfDamagePercent
  else
    sailId = math.min(profile.sailId or 6, legacy_sail_limit(tier))
    sailSpeed = sail_cumulative_speed(sailId)
    armorId = profile.armorId
    local armorRow = armorId and equipment.item_info(armorId) or nil
    armorHpValue = armorRow and armorRow.category == "armor" and armorRow.hp or 0
    cannonId = profile.cannonId or 14
    torpedoId = profile.torpedoId or 20
    ramId = profile.ramId
    local ramRow = ramId and equipment.item_info(ramId) or nil
    if ramRow and ramRow.category == "ram" then
      ramDamagePercent, ramSelfDamagePercent = ramRow.damagePercent, ramRow.selfDamagePercent
    elseif learned[1] then
      ramDamagePercent, ramSelfDamagePercent = 40, 30
    end
  end

  local ammoId = (equipmentInput and equipmentInput.ammoId) or profile.ammoId or 1
  local skinKey = normalized_skin_key(profile.skinKey or profile.skin)
  local skin = ship_stats.skin_modifiers(skinKey)
  local resolvedMaxHp = max_hp(baseHp + armorHpValue + skin.hp, bonus)
  local repairHealRank = learned[10] and growth.chain_rank(learned, level, { 11, 12, 13, 14 }) or 0
  local repairCooldownRank = learned[10] and growth.chain_rank(learned, level, { 15, 16, 17, 18 }) or 0
  local repairHeals = { 10, 15, 20, 25, 30 }
  local repairCooldowns = { 60, 53, 46, 38, 30 }

  return {
    level = level,
    learned = learned,
    ammoId = ammoId,
    baseHp = baseHp,
    hullTier = tier,
    reinforcement = bonus,
    skinKey = skinKey,
    skinHp = skin.hp,
    skinSpeed = skin.speed,
    armorId = armorId,
    armorHp = armorHpValue,
    sailId = sailId,
    sailSpeed = sailSpeed,
    maxHp = resolvedMaxHp,
    speed = constants.SHIP_BASE_SPEED + sailSpeed + skin.speed,
    columns = columns[tier],
    decks = decks[tier],
    cannonCount = ship_stats.cannon_count(tier),
    torpedoCount = ship_stats.torpedo_count(tier),
    cannonId = cannonId,
    torpedoId = torpedoId,
    ramId = ramId,
    sprint = { speedMultiplier = 2, duration = 5, cooldown = 30 },
    ram = learned[1] and {
      damage = resolvedMaxHp * (ramDamagePercent or 40) // 100,
      selfDamage = resolvedMaxHp * (ramSelfDamagePercent or 30) // 100,
      cooldown = 2,
    } or nil,
    repair = learned[10] and {
      heal = repairHeals[repairHealRank + 1],
      ticks = 10,
      cooldown = repairCooldowns[repairCooldownRank + 1],
    } or nil,
  }
end

function ship_stats.adjust_hp(hp, before, after)
  local leveledHp = hp + after.baseHp - before.baseHp
  local previousMax = max_hp(after.baseHp + before.armorHp + before.skinHp, before.reinforcement)
  local upgradedMax = max_hp(after.baseHp + after.armorHp + before.skinHp, after.reinforcement)
  local upgradedHp = math.min(upgradedMax, leveledHp + (upgradedMax - previousMax))
  -- 换肤保留精确比例，仅在界面显示时取整。
  return upgradedHp * after.maxHp / upgradedMax
end

return ship_stats
