-- 正式补房 AI 的运行期内存档案：只复用成长、装备与复活规则，不挂载任何持久化存储。
local constants = require("common.core.constants")
local growth = require("common.domain.growth")
local kill_settlement = require("server.rules.kill_settlement")
local profile_schema = require("server.rules.profile_schema")

local production_ai_profile = {}

local RNG_MODULUS = 2147483647
local RNG_MULTIPLIER = 48271
local RNG_OFFSET = 12345
local PREFERRED_FIRST_SKILL = 10
local MEMORY_ISOLATION = profile_schema.build_isolation_metadata({
  mapId = profile_schema.DEFAULT_MAP_ID,
  environment = profile_schema.PRODUCTION_ENVIRONMENT,
  dataStoreName = "se_cannon100_ai_runtime",
  testScope = "production_ai_memory",
  testAccountAlias = "production_ai",
})

local function hash_seed(accountKey)
  local value = 0
  for index = 1, #accountKey do
    value = (value * 131 + string.byte(accountKey, index)) % RNG_MODULUS
  end
  return value + 1
end

local function next_random(memory, minimum, maximum)
  memory.rngState = (memory.rngState * RNG_MULTIPLIER + RNG_OFFSET) % RNG_MODULUS
  return minimum + (memory.rngState % (maximum - minimum + 1))
end

local function random_for(memory)
  return function(minimum, maximum)
    return next_random(memory, minimum, maximum)
  end
end

function production_ai_profile.new(accountKey, nowSeconds, seed)
  local profile = profile_schema.create_new_profile({
    accountKey = accountKey,
    ownerId = "production_ai:memory",
    nowSeconds = nowSeconds or 0,
    actorKind = constants.ACTOR_KINDS.PRODUCTION_AI,
    isolation = MEMORY_ISOLATION,
  })
  kill_settlement.restore_statistics(profile, function(id)
    return id
  end)
  local initialSeed = type(seed) == "number" and seed == seed and seed ~= math.huge
    and math.max(1, math.floor(seed)) or hash_seed(accountKey)
  return {
    accountKey = accountKey,
    profile = profile,
    rngState = initialSeed % RNG_MODULUS + 1,
    pendingPosthumous = { xpQuarters = 0, beri = 0 },
  }
end

function production_ai_profile.choose_skill(memory, skillId, choiceNumber)
  local value = memory.profile.growth
  if choiceNumber ~= #value.skills + 1 then
    return { ok = false, reason = "stale_choice" }
  end
  local result = growth.choose(value, skillId, random_for(memory))
  if not result.ok then
    return result
  end
  memory.profile.growth = result.growth
  return result
end

function production_ai_profile.choose_pending(memory)
  local value = memory.profile.growth
  if growth.pending_count(value) <= 0 then
    return nil
  end
  local offered = value.choices or {}
  local skillId = offered[1]
  for index = 1, #offered do
    if offered[index] == PREFERRED_FIRST_SKILL then
      skillId = PREFERRED_FIRST_SKILL
      break
    end
  end
  if skillId == nil then
    return nil
  end
  return production_ai_profile.choose_skill(memory, skillId, #value.skills + 1)
end

function production_ai_profile.next_pending_choice(memory)
  local value = memory.profile.growth
  if growth.pending_count(value) <= 0 then
    return nil
  end
  local offered = value.choices or {}
  local skillId = offered[1]
  for index = 1, #offered do
    if offered[index] == PREFERRED_FIRST_SKILL then
      skillId = PREFERRED_FIRST_SKILL
      break
    end
  end
  if skillId == nil then
    return nil
  end
  return { skillId = skillId, choiceNumber = #value.skills + 1 }
end

function production_ai_profile.grant_xp(memory, quarters)
  if math.type(quarters) ~= "integer" or quarters <= 0 then
    return { ok = true, growth = memory.profile.growth, levelsGained = 0, granted = false }
  end
  local result = growth.grant_xp(
    memory.profile.growth,
    quarters,
    random_for(memory),
    math.max(growth.MAX_LEVEL, memory.profile.growth.level)
  )
  if result.ok then
    memory.profile.growth = result.growth
  end
  return result
end

local function apply_reward(memory, reward)
  local source = type(reward) == "table" and reward or {}
  local wallet = memory.profile.wallet
  local beri = math.max(0, math.floor(tonumber(source.beri) or 0))
  wallet.beriBalance = math.max(0, wallet.beriBalance + beri)
  local quarters = math.max(0, math.floor(tonumber(source.xpQuarters) or 0))
  local result = production_ai_profile.grant_xp(memory, quarters)
  memory.profile.statistics.entry.bountyEarned =
    memory.profile.statistics.entry.bountyEarned + beri
  return result
end

function production_ai_profile.credit_pickup(memory, reward)
  local source = type(reward) == "table" and reward or {}
  local wallet = memory.profile.wallet
  wallet.beriBalance = math.max(0, wallet.beriBalance + math.max(0, math.floor(tonumber(source.beri) or 0)))
  wallet.diamondBalance = math.max(
    0,
    wallet.diamondBalance + math.max(0, math.floor(tonumber(source.diamonds) or 0))
  )
  local quarters = math.max(0, math.floor(tonumber(source.xpQuarters) or 0))
  return production_ai_profile.grant_xp(memory, quarters)
end

function production_ai_profile.credit_kill(memory, reward, alive)
  local source = type(reward) == "table" and reward or {}
  local beri = math.max(0, math.floor(tonumber(source.beri) or 0))
  local quarters = math.max(0, math.floor(tonumber(source.xpQuarters) or 0))
  if alive ~= false then
    return apply_reward(memory, { beri = beri, xpQuarters = quarters })
  end
  local pending = memory.pendingPosthumous
  memory.profile.wallet.beriBalance = memory.profile.wallet.beriBalance + beri
  memory.profile.statistics.entry.bountyEarned =
    memory.profile.statistics.entry.bountyEarned + beri
  pending.xpQuarters = pending.xpQuarters + quarters
  return pending
end

function production_ai_profile.commit_posthumous(memory)
  local pending = memory.pendingPosthumous
  if pending == nil or (pending.beri <= 0 and pending.xpQuarters <= 0) then
    return { xpQuarters = 0, beri = 0 }
  end
  local applied = { xpQuarters = pending.xpQuarters, beri = pending.beri }
  memory.pendingPosthumous = { xpQuarters = 0, beri = 0 }
  production_ai_profile.grant_xp(memory, applied.xpQuarters)
  return applied
end

function production_ai_profile.prepare_death_penalty(memory)
  local savedState = memory.rngState
  local result = growth.apply_death_penalty(memory.profile.growth, random_for(memory))
  local nextState = memory.rngState
  memory.rngState = savedState
  if not result.ok then
    return nil
  end
  return { growth = result.growth, rngState = nextState, removedSkill = result.removedSkill }
end

function production_ai_profile.commit_respawn(memory, penalty)
  if penalty == nil then
    return false
  end
  memory.profile.growth = penalty.growth
  memory.rngState = penalty.rngState
  return true
end

return production_ai_profile
