-- M2 五弹六炮与五档鱼雷的发射快照计算。仅算发射时锁定值，不推进持续效果。
local ship_stats = require("common.m2.ship_stats")
local equipment = require("common.m2.equipment")
local growth = require("common.m2.growth")

local weapons = { CANNON_ARC_HEIGHT = 4 }
local cannonRows = {
  [14] = { range = 25, speed = 20, multiplierPercent = 100 },
  [15] = { range = 30, speed = 24, multiplierPercent = 120 },
  [16] = { range = 35, speed = 28, multiplierPercent = 140 },
  [17] = { range = 40, speed = 32, multiplierPercent = 160 },
  [18] = { range = 45, speed = 36, multiplierPercent = 180 },
  [19] = { range = 50, speed = 40, multiplierPercent = 200 },
}
local ammoRows = {
  [1] = { key = "grape", damage = 40, radius = 3 },
  [2] = { key = "solid", damage = 80, radius = 1 },
  [3] = { key = "chain", damage = 30, radius = 1.5 },
  [4] = { key = "explosive", damage = 70, radius = 2 },
  [5] = { key = "incendiary", damage = 80, radius = 1.5 },
}
local torpedoRange = 60
local torpedoRadius = 2.5
local torpedoSpeedBonus = { 2, 4, 6, 8 }
local torpedoCooldowns = { 10, 9, 8, 7, 6 }
local cannonCooldowns = { 6, 5, 4, 3, 2 }

local function cannon_reload(ship)
  local rank = growth.chain_rank(ship.learned or {}, ship.level or 1, { 19, 20, 21, 22 })
  return cannonCooldowns[rank + 1]
end

local function torpedo_speed_and_cooldown(ship)
  local learned = ship.learned or {}
  local level = ship.level or 1
  local speedRank = growth.chain_rank(learned, level, { 2, 3, 4, 5 })
  local cooldownRank = growth.chain_rank(learned, level, { 6, 7, 8, 9 })
  return (speedRank > 0 and torpedoSpeedBonus[speedRank] or 0), torpedoCooldowns[cooldownRank + 1]
end

function weapons.is_cannon_ammo(ammoId)
  return ammoRows[ammoId] ~= nil
end

function weapons.direct_damage(cannonId, ammoId, skinKey)
  local cannon = cannonRows[cannonId]
  local ammo = ammoRows[ammoId]
  if not cannon or not ammo then
    return nil
  end
  local skinBonus = ammoId == 2 and ship_stats.skin_modifiers(skinKey).solidDamage or 0
  return (ammo.damage + skinBonus) * cannon.multiplierPercent // 100
end

function weapons.ignite_tick_damage(skinKey)
  return 5 + ship_stats.skin_modifiers(skinKey).igniteTick
end

local function cannon(ship)
  local cannonId = ship.cannonId or 14
  local cannonRow = cannonRows[cannonId]
  local ammoId = ship.ammoId or 1
  local ammoRow = ammoRows[ammoId]
  if not cannonRow or not ammoRow then
    return nil, not cannonRow and "invalid_cannon" or "invalid_ammo"
  end
  local cooldown = cannon_reload(ship)
  return {
    weaponId = cannonId,
    pounds = equipment.item_info(cannonId).pounds,
    ammo = ammoRow.key,
    ammoId = ammoId,
    count = ship.cannonCount,
    range = cannonRow.range,
    speed = cannonRow.speed,
    arcHeight = weapons.CANNON_ARC_HEIGHT,
    damage = weapons.direct_damage(cannonId, ammoId, ship.skinKey),
    radius = ammoRow.radius,
    cooldown = cooldown,
  }
end

local function torpedo(ship)
  local torpedoId = ship.torpedoId or 20
  local row = equipment.item_info(torpedoId)
  if not row or row.category ~= "torpedo" then
    return nil, "invalid_torpedo"
  end
  local speedBonus, cooldown = torpedo_speed_and_cooldown(ship)
  return {
    weaponId = torpedoId,
    ammo = row.ammo,
    count = ship.torpedoCount,
    range = torpedoRange,
    speed = row.speed + speedBonus,
    arcHeight = 0,
    damage = row.damage + ship_stats.skin_modifiers(ship.skinKey).torpedoDamage,
    radius = torpedoRadius,
    cooldown = cooldown,
  }
end

local builders = {
  cannon = cannon,
  torpedo = torpedo,
}

function weapons.snapshot(ship, weapon, firedAt)
  local builder = builders[weapon]
  if not builder then
    return nil, "invalid_weapon"
  end
  local shot, reason = builder(ship)
  if not shot then
    return nil, reason
  end
  shot.weapon = weapon
  shot.hullTier = ship.hullTier
  shot.skinKey = ship.skinKey
  shot.firedAt = firedAt
  shot.readyAt = firedAt + shot.cooldown
  return shot
end

return weapons
