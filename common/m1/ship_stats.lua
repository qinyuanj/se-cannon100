local constants = require("common.m0.constants")

local ship_stats = { M1_LEVEL_CAP = 2 }

-- 《升级表》B 列是升到下一级的累计门槛，这里按进入本级的经验存放。
local totalXp = {
  0, 100, 250, 450, 700, 1000, 1350, 1750,
  2200, 2700, 3250, 3850, 4500, 5200, 5950, 6750,
  7600, 8500, 9450, 10450, 11550, 12750, 14050, 15450,
  16950, 18550, 20250, 22050, 23950, 25950, 28050, 30250,
}
local baseBounty = {
  60, 70, 80, 90, 100, 110, 120, 130,
  140, 150, 180, 210, 240, 270, 300, 340,
  380, 420, 460, 500, 550, 600, 650, 700,
  750, 800, 850, 900, 950, 1000, 1050, 1100,
}

function ship_stats.level_info(level)
  local xp = assert(totalXp[level], "玩家等级超出升级表")
  local xpToNext = (totalXp[level + 1] or xp) - xp
  return {
    level = level,
    totalXp = xp,
    xpToNext = xpToNext,
    killXp = xpToNext == 0 and 1150 or xpToNext // 2,
    baseBounty = baseBounty[level],
    baseHp = 500 + (level - 1) * 100,
  }
end

local columns = { 3, 4, 4, 5, 5, 6, 6 }
local decks = { 1, 1, 2, 2, 2, 2, 3 }
local reinforcement = { 10, 20, 35, 50 }
local skinHp = { skin_02 = 100, skin_09 = 200 }
local skinSpeed = { skin_01 = 1, skin_06 = 2 }
local armorHp = { [10] = 100, [11] = 200, [12] = 350, [13] = 500 }
local sailLimit = { 6, 7, 7, 8, 8, 9, 9 }
local sailSpeed = { [6] = 0, [7] = 3, [8] = 6, [9] = 10 }

function ship_stats.gun_columns(tier)
  return columns[tier]
end

local function max_hp(baseHp, bonus)
  return ((baseHp * (100 + bonus)) + 50) // 100
end

-- 传入实际学习顺序和已装备的配件编号，缺省为新档。联调上限由经验结算方读取。
function ship_stats.resolve(profile)
  local level = profile.level or 1
  local baseHp = ship_stats.level_info(level).baseHp
  local learned = {}
  for _, id in ipairs(profile.skills or {}) do
    learned[id] = true
  end
  local tier = 1
  while tier < 7 and learned[26 + tier] and level >= tier * 3 do
    tier = tier + 1
  end
  local bonus = 0
  for rank, percent in ipairs(reinforcement) do
    if not learned[22 + rank] or level < rank then
      break
    end
    bonus = percent
  end
  local sailId = math.min(profile.sailId or 6, sailLimit[tier])
  local armor = armorHp[profile.armorId] or 0
  local skin = skinHp[profile.skinKey] or 0
  local maxHp = max_hp(baseHp + armor + skin, bonus)
  local secondLevel = level >= 2
  return {
    level = level,
    learned = learned,
    ammoId = profile.ammoId or 1,
    baseHp = baseHp,
    hullTier = tier,
    reinforcement = bonus,
    skinKey = profile.skinKey,
    skinHp = skin,
    armorHp = armor,
    maxHp = maxHp,
    speed = constants.SHIP_BASE_SPEED + sailSpeed[sailId] + (skinSpeed[profile.skinKey] or 0),
    columns = columns[tier],
    decks = decks[tier],
    cannonCount = columns[tier] * decks[tier],
    torpedoCount = tier >= 5 and 2 or 1,
    sprint = { speedMultiplier = 2, duration = 5, cooldown = 30 },
    ram = learned[1] and {
      damage = maxHp * 40 // 100,
      selfDamage = maxHp * 30 // 100,
      cooldown = 2,
    },
    repair = learned[10] and {
      heal = secondLevel and learned[11] and 15 or 10,
      ticks = 10,
      cooldown = secondLevel and learned[15] and 53 or 60,
    },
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
