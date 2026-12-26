local ship_stats = require("common.m1.ship_stats")
local weapons = { CANNON_ARC_HEIGHT = 4 }
local CANNON_RANGE_METERS, CANNON_METERS_PER_SECOND = 25, 20
local GRAPE_DAMAGE, SOLID_DAMAGE = 40, 80
local GRAPE_RADIUS_METERS, SOLID_RADIUS_METERS = 3, 1
local CANNON_RELOAD_SECONDS, FAST_CANNON_RELOAD_SECONDS = 6, 5
local TORPEDO_RANGE_METERS, TORPEDO_RADIUS_METERS, TORPEDO_DAMAGE = 60, 2.5, 100
local TORPEDO_METERS_PER_SECOND, FAST_TORPEDO_METERS_PER_SECOND = 20, 22
local TORPEDO_RELOAD_SECONDS, FAST_TORPEDO_RELOAD_SECONDS = 10, 9
local solidBonus = { skin_05 = 10, skin_10 = 20 }
local torpedoBonus = { skin_03 = 10, skin_07 = 20 }

local function cannon(ship)
  local solid = ship.ammoId == 2
  return {
    weaponId = 14,
    pounds = 6,
    ammo = solid and "solid" or "grape",
    ammoId = ship.ammoId,
    count = ship.cannonCount,
    range = CANNON_RANGE_METERS,
    speed = CANNON_METERS_PER_SECOND,
    arcHeight = weapons.CANNON_ARC_HEIGHT,
    damage = solid and (SOLID_DAMAGE + (solidBonus[ship.skinKey] or 0)) or GRAPE_DAMAGE,
    radius = solid and SOLID_RADIUS_METERS or GRAPE_RADIUS_METERS,
    cooldown = ship.level >= 2 and ship.learned[19] and FAST_CANNON_RELOAD_SECONDS or CANNON_RELOAD_SECONDS,
  }
end

local function torpedo(ship)
  local secondLevel = ship.level >= 2
  return {
    weaponId = 20,
    ammo = "salted_fish",
    count = ship.torpedoCount,
    range = TORPEDO_RANGE_METERS,
    speed = secondLevel and ship.learned[2] and FAST_TORPEDO_METERS_PER_SECOND or TORPEDO_METERS_PER_SECOND,
    arcHeight = 0,
    damage = TORPEDO_DAMAGE + (torpedoBonus[ship.skinKey] or 0),
    radius = TORPEDO_RADIUS_METERS,
    cooldown = secondLevel and ship.learned[6] and FAST_TORPEDO_RELOAD_SECONDS or TORPEDO_RELOAD_SECONDS,
  }
end

local definitions = {
  cannon = { build = cannon, count = ship_stats.cannon_count },
  torpedo = { build = torpedo, count = ship_stats.torpedo_count },
}

function weapons.is_known(weapon)
  return definitions[weapon] ~= nil
end

function weapons.shot_count(weapon, tier)
  return definitions[weapon].count(tier)
end

function weapons.snapshot(ship, weapon, firedAt)
  local definition = definitions[weapon]
  if not definition then
    return nil, "invalid_weapon"
  end
  if weapon == "cannon" and ship.ammoId ~= 1 and ship.ammoId ~= 2 then
    return nil, "invalid_ammo"
  end
  local shot = definition.build(ship)
  shot.weapon = weapon
  shot.hullTier = ship.hullTier
  shot.skinKey = ship.skinKey
  shot.firedAt = firedAt
  shot.readyAt = firedAt + shot.cooldown
  return shot
end

return weapons
