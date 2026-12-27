local shared = require("common.m2.ship_stats")

local ship_stats = {
  M1_LEVEL_CAP = 2,
  level_info = shared.level_info,
  gun_columns = shared.gun_columns,
  cannon_count = shared.cannon_count,
  torpedo_count = shared.torpedo_count,
  resolve = shared.resolve,
  adjust_hp = shared.adjust_hp,
}

return ship_stats
