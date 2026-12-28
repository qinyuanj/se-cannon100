local growth = {
  MAX_LEVEL = 32,
  SKILL_COUNT = 32,
  CHOICE_SLOTS = 3,
  HULL_SKILL_IDS = { 27, 28, 29, 30, 31, 32 },
}

local REVIVE_BASE_SECONDS = 10
local REVIVE_SECONDS_PER_LEVEL = 5

function growth.revive_delay_seconds(level)
  return REVIVE_BASE_SECONDS + REVIVE_SECONDS_PER_LEVEL * level
end

local levelStartXp = {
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
local hullMinLevels = { 3, 6, 9, 12, 15, 18 }
local skillRows = {}

local function register_chain(ids, group, minLevels, firstPrerequisite, mustOffer)
  for index, id in ipairs(ids) do
    local prerequisite = index == 1 and firstPrerequisite or ids[index - 1]
    skillRows[id] = {
      id = id,
      group = group,
      minLevel = minLevels[index],
      prerequisite = prerequisite,
      mustOffer = mustOffer == true,
    }
  end
end

register_chain({ 1 }, "ram", { 1 })
register_chain({ 2, 3, 4, 5 }, "torpedo_speed", { 2, 3, 4, 5 })
register_chain({ 6, 7, 8, 9 }, "torpedo_reload", { 2, 3, 4, 5 })
register_chain({ 10 }, "repair", { 1 })
register_chain({ 11, 12, 13, 14 }, "repair_heal", { 2, 3, 4, 5 }, 10)
register_chain({ 15, 16, 17, 18 }, "repair_cooldown", { 2, 3, 4, 5 }, 10)
register_chain({ 19, 20, 21, 22 }, "cannon_reload", { 2, 3, 4, 5 })
register_chain({ 23, 24, 25, 26 }, "hull_reinforcement", { 1, 2, 3, 4 })
register_chain(growth.HULL_SKILL_IDS, "hull_upgrade", hullMinLevels, nil, true)

local function copy_list(values)
  local result = {}
  for index = 1, #(values or {}) do
    result[index] = values[index]
  end
  return result
end

local function copy_growth(source)
  local result = {}
  for key, value in pairs(source or {}) do
    result[key] = value
  end
  result.level = (source and source.level) or 1
  result.xpQuarters = (source and source.xpQuarters) or 0
  result.skills = copy_list(source and source.skills)
  result.choices = copy_list(source and source.choices)
  return result
end

local function learned_map(skills)
  local learned = {}
  for index = 1, #(skills or {}) do
    learned[skills[index]] = true
  end
  return learned
end

local function legal_with_set(id, learned, dealLevel)
  local row = skillRows[id]
  if not row or learned[id] or dealLevel < row.minLevel then
    return false
  end
  return row.prerequisite == nil or learned[row.prerequisite] == true
end

function growth.level_info(level)
  local xp = assert(levelStartXp[level], "玩家等级超出升级表")
  local xpToNext = (levelStartXp[level + 1] or xp) - xp
  return {
    level = level,
    totalXp = xp,
    xpToNext = xpToNext,
    killXp = xpToNext == 0 and 1150 or xpToNext // 2,
    baseBounty = baseBounty[level],
    baseHp = 500 + (level - 1) * 100,
  }
end

function growth.skill_info(skillId)
  return skillRows[skillId]
end

function growth.new()
  return { level = 1, xpQuarters = 0, skills = {}, choices = { 1, 10, 23 } }
end

function growth.pending_count(value)
  local level = value and value.level or 1
  return math.max(0, level - #(value and value.skills or {}))
end

function growth.hull_tier(skills, level)
  local learned = learned_map(skills)
  local tier = 1
  while tier < 7 do
    local nextSkill = 26 + tier
    if not learned[nextSkill] or level < hullMinLevels[tier] then
      break
    end
    tier = tier + 1
  end
  return tier
end

function growth.chain_rank(learned, level, ids)
  local rank = 0
  for index, id in ipairs(ids) do
    local info = skillRows[id]
    if not learned[id] or level < info.minLevel then
      break
    end
    rank = index
  end
  return rank
end

function growth.is_legal(skillId, skills, dealLevel)
  return math.type(skillId) == "integer" and legal_with_set(skillId, learned_map(skills), dealLevel)
end

function growth.valid_selection(value)
  local skills, choices = value.skills, value.choices
  if #skills > value.level or #choices > growth.CHOICE_SLOTS then return false end
  local learned = {}
  for level, id in ipairs(skills) do
    if not legal_with_set(id, learned, level) then return false end
    learned[id] = true
  end
  if #choices == 0 then return true end
  if growth.pending_count(value) == 0 then return false end
  local dealLevel = #skills + 1
  local offered = {}
  for _, id in ipairs(choices) do
    if offered[id] or not legal_with_set(id, learned, dealLevel) then return false end
    offered[id] = true
  end
  for _, id in ipairs(growth.HULL_SKILL_IDS) do
    if skillRows[id].mustOffer and not offered[id] and legal_with_set(id, learned, dealLevel) then
      return false
    end
  end
  return true
end

function growth.legal_skills(skills, dealLevel)
  local learned = learned_map(skills)
  local result = {}
  for id = 1, growth.SKILL_COUNT do
    if legal_with_set(id, learned, dealLevel) then
      result[#result + 1] = id
    end
  end
  return result
end

---@param rng? fun(minimum: integer, maximum: integer): integer
function growth.deal(value, rng)
  local skills = value and value.skills or {}
  if #skills >= growth.MAX_LEVEL then
    return {}
  end
  local random = rng or math.random
  local dealLevel = #skills + 1
  local legal = growth.legal_skills(skills, dealLevel)
  if #legal <= growth.CHOICE_SLOTS then
    return legal
  end
  local must, pool = {}, {}
  for _, id in ipairs(legal) do
    if skillRows[id].mustOffer then
      must[#must + 1] = id
    else
      pool[#pool + 1] = id
    end
  end
  assert(#must <= growth.CHOICE_SLOTS, "必出技能超过卡槽上限")
  local fillCount = growth.CHOICE_SLOTS - #must
  for index = 1, fillCount do
    local swapIndex = random(index, #pool)
    pool[index], pool[swapIndex] = pool[swapIndex], pool[index]
  end
  local result = {}
  for index = 1, #must do
    result[#result + 1] = must[index]
  end
  for index = 1, fillCount do
    result[#result + 1] = pool[index]
  end
  table.sort(result)
  return result
end

local function fill_choices(result, rng)
  if growth.pending_count(result) == 0 then
    result.choices = {}
  elseif #result.choices == 0 then
    result.choices = growth.deal(result, rng)
  end
  return result
end

function growth.ensure_choices(value, rng)
  return fill_choices(copy_growth(value), rng)
end

function growth.choose(value, skillId, rng)
  local current = value or {}
  if math.type(skillId) ~= "integer" or not skillRows[skillId] then
    return { ok = false, reason = "invalid_skill" }
  end
  if growth.pending_count(current) == 0 then
    return { ok = false, reason = "no_pending_choice" }
  end
  local offered = false
  for _, id in ipairs(current.choices or {}) do
    if id == skillId then
      offered = true
      break
    end
  end
  if not offered then
    return { ok = false, reason = "hidden_choice" }
  end
  local skills = current.skills or {}
  if not growth.is_legal(skillId, skills, #skills + 1) then
    return { ok = false, reason = "ineligible_skill" }
  end
  local result = copy_growth(current)
  result.skills[#result.skills + 1] = skillId
  result.choices = growth.pending_count(result) > 0 and growth.deal(result, rng) or {}
  return { ok = true, growth = result, learned = skillId }
end

function growth.cumulative_xp_quarters(value)
  local level = value and value.level or 1
  local info = growth.level_info(level)
  local xpQuarters = level < growth.MAX_LEVEL and (value and value.xpQuarters or 0) or 0
  return info.totalXp * 4 + xpQuarters
end

local function advance_xp(value, quarters, maxLevel)
  local level = value and value.level or 1
  local currentQuarters = value and value.xpQuarters or 0
  local targetMax = maxLevel or growth.MAX_LEVEL
  if math.type(quarters) ~= "integer" or quarters < 0
    or math.type(level) ~= "integer" or level < 1 or level > growth.MAX_LEVEL
    or math.type(currentQuarters) ~= "integer" or currentQuarters < 0 then
    return { ok = false, reason = "invalid_xp" }
  end
  if math.type(targetMax) ~= "integer" or targetMax < level or targetMax > growth.MAX_LEVEL then
    return { ok = false, reason = "invalid_level_cap" }
  end
  local result = copy_growth(value)
  local maxQuarters = levelStartXp[growth.MAX_LEVEL] * 4
  result.xpQuarters = math.min(currentQuarters, maxQuarters) + math.min(quarters, maxQuarters)
  local levelsGained = 0
  while result.level < targetMax do
    local neededQuarters = growth.level_info(result.level).xpToNext * 4
    if neededQuarters <= 0 or result.xpQuarters < neededQuarters then
      break
    end
    result.xpQuarters = result.xpQuarters - neededQuarters
    result.level = result.level + 1
    levelsGained = levelsGained + 1
  end
  if result.level == targetMax then
    -- 联调封顶时仍可积累到下一级门槛。正式满级的 xpToNext 为 0。
    local capQuarters = growth.level_info(result.level).xpToNext * 4
    result.xpQuarters = math.min(result.xpQuarters, capQuarters)
  end
  return { ok = true, growth = result, levelsGained = levelsGained }
end

function growth.grant_xp(value, quarters, rng, maxLevel)
  local result = advance_xp(value, quarters, maxLevel)
  if result.ok then fill_choices(result.growth, rng) end
  return result
end

function growth.grant_xp_fraction(value, numerator, denominator, rng, maxLevel)
  local level = value and value.level or 1
  if math.type(numerator) ~= "integer" or numerator < 0
    or math.type(level) ~= "integer" or not levelStartXp[level]
    or math.type(denominator) ~= "integer" or denominator <= 0 then
    return { ok = false, reason = "invalid_xp" }
  end
  local required = growth.level_info(level).xpToNext * 4
  if required > 0 and numerator > math.maxinteger // required then
    return { ok = false, reason = "invalid_xp" }
  end
  local quarters = required * numerator // denominator
  return growth.grant_xp(value, quarters, rng, maxLevel)
end

local function penalized_level(level)
  return math.max(1, level - 1)
end

-- 补发只重算惩罚后保留的累计经验差，不能重新抽取已经发过的候选。
function growth.replay_penalty_xp(before, quarters, maxLevel)
  local after = advance_xp(before, quarters, maxLevel).growth
  local original = growth.cumulative_xp_quarters({ level = penalized_level(before.level) })
  local corrected = growth.cumulative_xp_quarters({ level = penalized_level(after.level) })
  return { level = after.level, xpQuarters = after.xpQuarters }, corrected - original
end

function growth.apply_death_penalty(value, rng)
  local result = copy_growth(value)
  local removedSkill
  if result.level > 1 then
    result.level = penalized_level(result.level)
    removedSkill = table.remove(result.skills)
  end
  result.xpQuarters = 0
  result.choices = growth.pending_count(result) > 0 and growth.deal(result, rng) or {}
  return { ok = true, growth = result, removedSkill = removedSkill }
end

return growth
