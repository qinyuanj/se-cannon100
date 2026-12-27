-- M1 开火快照入口；共享全量数值由 common.m2.weapons 计算，M1 正常入口仍只放行弹种 1、2。
local ship_stats = require("common.m1.ship_stats")
local shared = require("common.m2.weapons")

local weapons = { CANNON_ARC_HEIGHT = shared.CANNON_ARC_HEIGHT }
local definitions = {
  cannon = { count = ship_stats.cannon_count },
  torpedo = { count = ship_stats.torpedo_count },
}

function weapons.is_known(weapon)
  return definitions[weapon] ~= nil
end

function weapons.is_cannon_ammo(ammoId)
  return ammoId == 1 or ammoId == 2
end

function weapons.shot_count(weapon, tier)
  return definitions[weapon].count(tier)
end

function weapons.snapshot(ship, weapon, firedAt)
  if not definitions[weapon] then
    return nil, "invalid_weapon"
  end
  if weapon == "cannon" and not weapons.is_cannon_ammo(ship.ammoId) then
    return nil, "invalid_ammo"
  end
  return shared.snapshot(ship, weapon, firedAt)
end

return weapons
