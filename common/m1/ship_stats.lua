local constants = require("common.m0.constants")

local ship_stats = { M1_LEVEL_CAP = 2 }
local MAX_LEVEL_KILL_XP = 1150
local STARTING_HP, HP_PER_LEVEL = 500, 100
local FIRST_HULL_SKILL, FIRST_REINFORCEMENT_SKILL = 27, 23
local LEVELS_PER_HULL_UPGRADE = 3
local DUAL_TUBE_TIER = 5
local SPRINT_SPEED_MULTIPLIER, SPRINT_SECONDS, SPRINT_COOLDOWN_SECONDS = 2, 5, 30
local RAM_DAMAGE_PERCENT, RAM_SELF_DAMAGE_PERCENT, RAM_COOLDOWN_SECONDS = 40, 30, 2
local REPAIR_HP, ENHANCED_REPAIR_HP, REPAIR_TICKS = 10, 15, 10
local REPAIR_COOLDOWN_SECONDS, FAST_REPAIR_COOLDOWN_SECONDS = 60, 53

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
    killXp = xpToNext == 0 and MAX_LEVEL_KILL_XP or xpToNext // 2,
    baseBounty = baseBounty[level],
    baseHp = STARTING_HP + (level - 1) * HP_PER_LEVEL,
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

function ship_stats.cannon_count(tier)
  return columns[tier] * decks[tier]
end

function ship_stats.torpedo_count(tier)
  return tier >= DUAL_TUBE_TIER and 2 or 1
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
  while tier < #columns and learned[FIRST_HULL_SKILL + tier - 1] and level >= tier * LEVELS_PER_HULL_UPGRADE do
    tier = tier + 1
  end
  local bonus = 0
  for rank, percent in ipairs(reinforcement) do
    if not learned[FIRST_REINFORCEMENT_SKILL + rank - 1] or level < rank then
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
    cannonCount = ship_stats.cannon_count(tier),
    torpedoCount = ship_stats.torpedo_count(tier),
    sprint = { speedMultiplier = SPRINT_SPEED_MULTIPLIER, duration = SPRINT_SECONDS, cooldown = SPRINT_COOLDOWN_SECONDS },
    ram = learned[1] and {
      damage = maxHp * RAM_DAMAGE_PERCENT // 100,
      selfDamage = maxHp * RAM_SELF_DAMAGE_PERCENT // 100,
      cooldown = RAM_COOLDOWN_SECONDS,
    },
    repair = learned[10] and {
      heal = secondLevel and learned[11] and ENHANCED_REPAIR_HP or REPAIR_HP,
      ticks = REPAIR_TICKS,
      cooldown = secondLevel and learned[15] and FAST_REPAIR_COOLDOWN_SECONDS or REPAIR_COOLDOWN_SECONDS,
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
