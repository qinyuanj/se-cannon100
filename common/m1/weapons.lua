local weapons = { CANNON_ARC_HEIGHT = 4 }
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
    range = 25,
    speed = 20,
    arcHeight = weapons.CANNON_ARC_HEIGHT,
    damage = solid and (80 + (solidBonus[ship.skinKey] or 0)) or 40,
    radius = solid and 1 or 3,
    cooldown = ship.level >= 2 and ship.learned[19] and 5 or 6,
  }
end

local function torpedo(ship)
  local secondLevel = ship.level >= 2
  return {
    weaponId = 20,
    ammo = "salted_fish",
    count = ship.torpedoCount,
    range = 60,
    speed = secondLevel and ship.learned[2] and 22 or 20,
    arcHeight = 0,
    damage = 100 + (torpedoBonus[ship.skinKey] or 0),
    radius = 2.5,
    cooldown = secondLevel and ship.learned[6] and 9 or 10,
  }
end

local builders = { cannon = cannon, torpedo = torpedo }

function weapons.snapshot(ship, weapon, firedAt)
  local build = builders[weapon]
  if not build then
    return nil, "invalid_weapon"
  end
  if weapon == "cannon" and ship.ammoId ~= 1 and ship.ammoId ~= 2 then
    return nil, "invalid_ammo"
  end
  local shot = build(ship)
  shot.weapon = weapon
  shot.hullTier = ship.hullTier
  shot.skinKey = ship.skinKey
  shot.firedAt = firedAt
  shot.readyAt = firedAt + shot.cooldown
  return shot
end

return weapons
