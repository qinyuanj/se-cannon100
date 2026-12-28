local growth = require("common.domain.growth")

local rewards = {}

local pools = {
  chest = {
    { upTo = 20, row = 2, beri = 300 },
    { upTo = 35, row = 3, beri = 500 },
    { upTo = 50, row = 4, beri = 700 },
    { upTo = 60, row = 5, beri = 1000 },
    { upTo = 75, row = 6, diamonds = 50 },
    { upTo = 85, row = 7, diamonds = 100 },
    { upTo = 90, row = 8, diamonds = 200 },
    { upTo = 97, row = 9, xpPercent = 25 },
    { upTo = 100, row = 10, xpPercent = 50 },
  },
  bottle = {
    { upTo = 25, row = 11, beri = 50 },
    { upTo = 40, row = 12, beri = 100 },
    { upTo = 50, row = 13, effect = "shield", duration = 10 },
    { upTo = 60, row = 14, effect = "speed_boost", duration = 10 },
    { upTo = 70, row = 15, effect = "heal", healPercent = 20 },
    { upTo = 80, row = 16, effect = "storm", radius = 50, slowPercent = 50, duration = 10 },
    { upTo = 90, row = 17, effect = "drift" },
    { upTo = 100, row = 18, effect = "seal", duration = 10 },
  },
}

local function build_result(entry, level)
  local result = { row = entry.row }
  if entry.xpPercent then
    local requiredQuarters = growth.level_info(level).xpToNext * 4
    result.xpQuarters = requiredQuarters * entry.xpPercent // 100
    return result
  end
  for key, value in pairs(entry) do
    if key ~= "row" and key ~= "upTo" then
      result[key] = value
    end
  end
  return result
end

function rewards.resolve(pool, roll, level)
  if type(pool) ~= "string" or not pools[pool] then
    return nil, "invalid_pool"
  end
  if math.type(roll) ~= "integer" or roll < 1 or roll > 100 then
    return nil, "invalid_roll"
  end
  if math.type(level) ~= "integer" or level < 1 or level > growth.MAX_LEVEL then
    return nil, "invalid_level"
  end
  for _, entry in ipairs(pools[pool]) do
    if roll <= entry.upTo then
      return build_result(entry, level)
    end
  end
end

return rewards
