-- M2 28 件弹药与配件目录、跨档补差购买与当前生效状态。余额与价格单位均为万贝里。
local growth = require("common.m2.growth")

local equipment = {
  DEFAULT_OWNED = { 1, 6, 14, 20 },
}

local items = {}
local firstInCategory = {
  sail = 6,
  armor = 10,
  cannon = 14,
  torpedo = 20,
  ram = 25,
}

local function register(id, category, tier, price, attributes)
  local row = {
    id = id,
    category = category,
    tier = tier,
    price = price,
  }
  for key, value in pairs(attributes or {}) do
    row[key] = value
  end
  items[id] = row
end

local ammoNames = { "grape", "solid", "chain", "explosive", "incendiary" }
local ammoPrices = { 0, 100, 200, 400, 800 }
for tier = 1, 5 do
  register(tier, "ammo", tier, ammoPrices[tier], { ammo = ammoNames[tier], ammoId = tier })
end

local sailPrices = { 0, 300, 1000, 3000 }
local sailHullTiers = { 1, 2, 4, 6 }
local sailSpeedIncrease = { 0, 3, 3, 4 }
for tier = 1, 4 do
  register(5 + tier, "sail", tier, sailPrices[tier], {
    minHullTier = sailHullTiers[tier],
    sailSpeedIncrease = sailSpeedIncrease[tier],
  })
end

local armorPrices = { 150, 450, 1500, 4500 }
local armorHp = { 100, 200, 350, 500 }
for tier = 1, 4 do
  register(9 + tier, "armor", tier, armorPrices[tier], { hp = armorHp[tier] })
end

local cannonPrices = { 0, 70, 200, 600, 1800, 5400 }
local cannonPounds = { 6, 12, 18, 24, 32, 48 }
for tier = 1, 6 do
  register(13 + tier, "cannon", tier, cannonPrices[tier], { pounds = cannonPounds[tier] })
end

local torpedoPrices = { 0, 125, 400, 1200, 3600 }
local torpedoDamage = { 100, 150, 200, 250, 300 }
local torpedoSpeed = { 20, 22, 24, 26, 28 }
local torpedoAmmo = { "salted_fish", "tuna", "sailfish", "great_white", "tiger_whale" }
for tier = 1, 5 do
  register(19 + tier, "torpedo", tier, torpedoPrices[tier], {
    damage = torpedoDamage[tier],
    speed = torpedoSpeed[tier],
    ammo = torpedoAmmo[tier],
  })
end

local ramPrices = { 300, 1000, 3000, 9000 }
local ramDamagePercent = { 50, 60, 70, 80 }
local ramSelfDamagePercent = { 25, 20, 15, 10 }
for tier = 1, 4 do
  register(24 + tier, "ram", tier, ramPrices[tier], {
    damagePercent = ramDamagePercent[tier],
    selfDamagePercent = ramSelfDamagePercent[tier],
  })
end

local function contains(values, target)
  for index = 1, #values do
    if values[index] == target then
      return true
    end
  end
  return false
end

local function valid_owned(owned)
  if type(owned) ~= "table" then
    return false
  end
  local seen = {}
  for index = 1, #owned do
    local id = owned[index]
    if not items[id] or seen[id] then
      return false
    end
    seen[id] = true
  end
  local count = 0
  for key in pairs(owned) do
    if math.type(key) ~= "integer" or key < 1 or key > #owned then
      return false
    end
    count = count + 1
  end
  if count ~= #owned then
    return false
  end
  return true
end

local function copy_with_owned(source, owned)
  local result = {}
  for key, value in pairs(source or {}) do
    result[key] = value
  end
  result.owned = owned
  result.ammoId = (source and source.ammoId) or 1
  return result
end

function equipment.new()
  return { owned = { 1, 6, 14, 20 }, ammoId = 1 }
end

function equipment.item_info(id)
  return items[id]
end

function equipment.is_owned(owned, itemId)
  return type(owned) == "table" and contains(owned, itemId)
end

-- 只按当前成长计算已购配件是否生效；停用不会从 owned 移除，重新满足条件即恢复。
function equipment.effective(current, skills, level)
  current = current or {}
  local owned = {}
  for _, id in ipairs(current.owned or {}) do
    owned[id] = true
  end
  local learned = {}
  for _, id in ipairs(skills or {}) do
    learned[id] = true
  end
  level = level or 1
  local hullTier = growth.hull_tier(skills, level)
  local result = {
    hullTier = hullTier,
    sailSpeed = 0,
    armorHp = 0,
    disabled = {},
  }

  for id = 6, 9 do
    if owned[id] then
      local row = items[id]
      if hullTier >= row.minHullTier then
        result.sailId = id
        result.sailSpeed = result.sailSpeed + row.sailSpeedIncrease
      else
        result.disabled[#result.disabled + 1] = id
      end
    end
  end
  for id = 10, 13 do
    if owned[id] then
      result.armorId = id
      result.armorHp = items[id].hp
    end
  end
  for id = 14, 19 do
    if owned[id] then
      result.cannonId = id
    end
  end
  for id = 20, 24 do
    if owned[id] then
      result.torpedoId = id
    end
  end
  for id = 25, 28 do
    if owned[id] then
      if learned[1] then
        result.ramId = id
      else
        result.disabled[#result.disabled + 1] = id
      end
    end
  end

  if result.ramId then
    result.ramDamagePercent = items[result.ramId].damagePercent
    result.ramSelfDamagePercent = items[result.ramId].selfDamagePercent
  elseif learned[1] then
    result.ramDamagePercent = 40
    result.ramSelfDamagePercent = 30
  end
  return result
end

function equipment.quote(current, itemId, value, balance)
  current = current or {}
  local row = items[itemId]
  if not row then
    return { ok = false, reason = "invalid_item" }
  end
  if not valid_owned(current.owned) then
    return { ok = false, reason = "invalid_owned" }
  end
  if math.type(balance) ~= "integer" or balance < 0 then
    return { ok = false, reason = "invalid_balance" }
  end
  if contains(current.owned, itemId) then
    return { ok = false, reason = "already_owned", itemId = itemId, cost = 0 }
  end

  local skills = value and value.skills or {}
  local level = value and value.level or 1
  if row.category == "sail" and growth.hull_tier(skills, level) < row.minHullTier then
    return { ok = false, reason = "hull_tier_required", itemId = itemId }
  end
  if row.category == "ram" then
    local hasRamSkill = false
    for index = 1, #skills do
      if skills[index] == 1 then
        hasRamSkill = true
        break
      end
    end
    if not hasRamSkill then
      return { ok = false, reason = "skill_required", skillId = 1, itemId = itemId }
    end
  end

  local added, cost = {}, 0
  if row.category == "ammo" then
    added[1] = itemId
    cost = row.price
  else
    for id = firstInCategory[row.category], itemId do
      if not contains(current.owned, id) then
        added[#added + 1] = id
        cost = cost + items[id].price
      end
    end
  end
  if balance < cost then
    return { ok = false, reason = "insufficient_balance", itemId = itemId, cost = cost, added = added }
  end
  return {
    ok = true,
    itemId = itemId,
    cost = cost,
    spent = cost,
    balanceAfter = balance - cost,
    added = added,
  }
end

function equipment.purchase(current, itemId, value, balance)
  local quoted = equipment.quote(current, itemId, value, balance)
  if not quoted.ok then
    return quoted
  end
  local owned = {}
  for index = 1, #current.owned do
    owned[index] = current.owned[index]
  end
  for _, id in ipairs(quoted.added) do
    owned[#owned + 1] = id
  end
  table.sort(owned)
  local result = quoted
  result.equipment = copy_with_owned(current, owned)
  result.balance = quoted.balanceAfter
  return result
end

function equipment.select_ammo(current, ammoId)
  current = current or {}
  if ammoId ~= 1 and ammoId ~= 2 and ammoId ~= 3 and ammoId ~= 4 and ammoId ~= 5 then
    return { ok = false, reason = "invalid_ammo" }
  end
  if not equipment.is_owned(current.owned, ammoId) then
    return { ok = false, reason = "ammo_not_owned" }
  end
  local owned = {}
  for index = 1, #current.owned do
    owned[index] = current.owned[index]
  end
  local result = copy_with_owned(current, owned)
  result.ammoId = ammoId
  return { ok = true, equipment = result }
end

return equipment
