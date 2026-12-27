-- M1 战舰属性入口；公式与 M2 共用 common.m2.ship_stats，联调上限仍由 M1_LEVEL_CAP 标识。
local shared = require("common.m2.ship_stats")

local ship_stats = { M1_LEVEL_CAP = 2 }

function ship_stats.level_info(level)
  return shared.level_info(level)
end

function ship_stats.gun_columns(tier)
  return shared.gun_columns(tier)
end

function ship_stats.cannon_count(tier)
  return shared.cannon_count(tier)
end

function ship_stats.torpedo_count(tier)
  return shared.torpedo_count(tier)
end

function ship_stats.resolve(profile)
  return shared.resolve(profile)
end

function ship_stats.adjust_hp(hp, before, after)
  return shared.adjust_hp(hp, before, after)
end

return ship_stats
