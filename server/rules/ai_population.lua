-- 正式服补房 AI 的确定性人口状态机（纯 Lua，零引擎依赖）。
-- 只产出补房与退场动作，不直接触碰运行时、主档或榜单。
local constants = require("common.core.constants")

local ai_population = {
  DEFAULT_TARGET_POPULATION = constants.AI_POPULATION.DEFAULT_TARGET,
  MAX_POPULATION = constants.AI_POPULATION.MAX,
  MAX_BOTS = constants.AI_POPULATION.MAX_BOTS,
  PATROL_INTERVAL_SECONDS = 2.0,
  FILL_BATCH_LIMIT = 4,
  DEAD_CLEANUP_BATCH_LIMIT = 4,
  EXCESS_GRACE_SECONDS = 10.0,
  FORCE_RETIRE_LIMIT = 1,
  ACCOUNT_PREFIX = "production_ai_",
  DISPLAY_NAME = "补给AI",
}

local EPSILON = 1e-9

local function finite(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
end

local function non_negative(value, fallback)
  if not finite(value) then
    return fallback
  end
  return math.max(0, value)
end

local function sorted_bot_keys(bots)
  local keys = {}
  for accountKey in pairs(bots) do
    keys[#keys + 1] = accountKey
  end
  table.sort(keys)
  return keys
end

local Methods = {}
Methods.__index = Methods

function ai_population.new(config)
  local cfg = type(config) == "table" and config or {}
  return setmetatable({
    enabled = cfg.enabled ~= false,
    targetPopulation = non_negative(cfg.targetPopulation, ai_population.DEFAULT_TARGET_POPULATION),
    maxPopulation = ai_population.MAX_POPULATION,
    maxBots = ai_population.MAX_BOTS,
    patrolIntervalSeconds = ai_population.PATROL_INTERVAL_SECONDS,
    fillBatchLimit = ai_population.FILL_BATCH_LIMIT,
    deadCleanupBatchLimit = ai_population.DEAD_CLEANUP_BATCH_LIMIT,
    excessGraceSeconds = ai_population.EXCESS_GRACE_SECONDS,
    forceRetireLimit = ai_population.FORCE_RETIRE_LIMIT,
    nextPatrolAt = finite(cfg.nextPatrolAt) and cfg.nextPatrolAt or 0,
    nextBotSeq = 0,
    deathOrder = 0,
    bots = {},
    excessBaseline = nil,
    excessStallSince = nil,
    hardCapDeferred = false,
  }, Methods)
end

function Methods:_reset_excess()
  self.excessBaseline = nil
  self.excessStallSince = nil
end

function Methods:_retire_all(bots, reason, actions)
  local keys = sorted_bot_keys(self.bots)
  for index = 1, #keys do
    local accountKey = keys[index]
    self.bots[accountKey] = nil
    actions[#actions + 1] = {
      kind = "retire",
      accountKey = accountKey,
      reason = reason,
    }
  end
  self:_reset_excess()
  self.hardCapDeferred = false
  return bots
end

function Methods:_fill(realCount, effectiveTarget, actions)
  local botCount = 0
  for _ in pairs(self.bots) do
    botCount = botCount + 1
  end
  local deficit = effectiveTarget - realCount - botCount
  local botRoom = self.maxBots - botCount
  local capacityRoom = self.maxPopulation - realCount - botCount
  local count = math.min(deficit, botRoom, capacityRoom, self.fillBatchLimit)
  if count <= 0 then
    return
  end
  for _ = 1, count do
    self.nextBotSeq = self.nextBotSeq + 1
    local accountKey = string.format("%s%04d", ai_population.ACCOUNT_PREFIX, self.nextBotSeq)
    self.bots[accountKey] = {
      accountKey = accountKey,
      alive = true,
      deathOrder = nil,
      deadFrameId = nil,
      spawnSeq = self.nextBotSeq,
    }
    actions[#actions + 1] = {
      kind = "spawn",
      accountKey = accountKey,
      displayName = ai_population.DISPLAY_NAME .. tostring(self.nextBotSeq),
    }
  end
end

function Methods:on_bot_sunk(accountKey, deathOrder, frameId)
  local bot = self.bots[accountKey]
  if not bot or not bot.alive then
    return false
  end
  local order = finite(deathOrder) and deathOrder or (self.deathOrder + 1)
  self.deathOrder = math.max(self.deathOrder, order)
  bot.alive = false
  bot.deathOrder = order
  bot.deadFrameId = frameId
  return true
end

function Methods:on_bot_respawned(accountKey)
  local bot = self.bots[accountKey]
  if not bot then
    return false
  end
  bot.alive = true
  bot.deathOrder = nil
  bot.deadFrameId = nil
  return true
end

function Methods:ranked_alive_account_keys()
  local keys = {}
  local all = sorted_bot_keys(self.bots)
  for index = 1, #all do
    if self.bots[all[index]].alive then
      keys[#keys + 1] = all[index]
    end
  end
  return keys
end

function Methods:remove_bot(accountKey)
  if self.bots[accountKey] == nil then
    return false
  end
  self.bots[accountKey] = nil
  return true
end

function Methods:_collect_eligible_dead(frameId)
  local dead = {}
  for _, bot in pairs(self.bots) do
    if not bot.alive and (frameId == nil or bot.deadFrameId ~= frameId) then
      dead[#dead + 1] = bot
    end
  end
  table.sort(dead, function(first, second)
    local firstOrder = first.deathOrder or math.huge
    local secondOrder = second.deathOrder or math.huge
    if firstOrder ~= secondOrder then
      return firstOrder < secondOrder
    end
    return first.accountKey < second.accountKey
  end)
  return dead
end

function Methods:oldest_dead_account_key(frameId)
  local dead = self:_collect_eligible_dead(frameId)
  return dead[1] and dead[1].accountKey or nil
end

function Methods:_retire_dead_over_excess(realCount, effectiveTarget, frameId, actions)
  local botCount = 0
  for _ in pairs(self.bots) do
    botCount = botCount + 1
  end
  local excess = realCount + botCount - effectiveTarget
  if excess <= 0 then
    return 0
  end
  local dead = self:_collect_eligible_dead(frameId)
  local count = math.min(excess, self.deadCleanupBatchLimit, #dead)
  for index = 1, count do
    local bot = dead[index]
    self.bots[bot.accountKey] = nil
    actions[#actions + 1] = {
      kind = "retire",
      accountKey = bot.accountKey,
      reason = "dead_fifo",
    }
  end
  return count
end

function Methods:_select_top_alive(rankedAliveAccountKeys)
  if type(rankedAliveAccountKeys) == "table" then
    for index = 1, #rankedAliveAccountKeys do
      local accountKey = rankedAliveAccountKeys[index]
      local bot = self.bots[accountKey]
      if bot and bot.alive then
        return accountKey
      end
    end
  end
  local keys = sorted_bot_keys(self.bots)
  for index = 1, #keys do
    if self.bots[keys[index]].alive then
      return keys[index]
    end
  end
  return nil
end

function Methods:_count_bots()
  local botCount = 0
  for _ in pairs(self.bots) do
    botCount = botCount + 1
  end
  return botCount
end

function Methods:_apply_hard_cap(_now, realCount, effectiveTarget, frameId, context, actions)
  local botCount = self:_count_bots()
  local total = realCount + botCount
  if total <= self.maxPopulation then
    self.hardCapDeferred = false
    return total
  end

  local dead = self:_collect_eligible_dead(frameId)
  local deadIndex = 1
  while total > self.maxPopulation and deadIndex <= #dead do
    local bot = dead[deadIndex]
    deadIndex = deadIndex + 1
    self.bots[bot.accountKey] = nil
    actions[#actions + 1] = {
      kind = "retire",
      accountKey = bot.accountKey,
      reason = "hard_cap_dead",
    }
    total = total - 1
  end

  if total > self.maxPopulation then
    local sameFrameDead = false
    for _, bot in pairs(self.bots) do
      if not bot.alive and bot.deadFrameId == frameId then
        sameFrameDead = true
        break
      end
    end
    if sameFrameDead then
      self.hardCapDeferred = true
      return total
    end

    local ranked = type(context.rankedAliveAccountKeys) == "table"
      and context.rankedAliveAccountKeys or nil
    while total > self.maxPopulation do
      local accountKey = self:_select_top_alive(ranked)
      if accountKey == nil then
        break
      end
      self.bots[accountKey] = nil
      actions[#actions + 1] = {
        kind = "retire",
        accountKey = accountKey,
        reason = "hard_cap_kill_board",
      }
      total = total - 1
    end
  end

  self.hardCapDeferred = false
  if total <= effectiveTarget then
    self:_reset_excess()
  end
  return total
end

function Methods:step(nowSeconds, context)
  local now = finite(nowSeconds) and nowSeconds or 0
  local ctx = type(context) == "table" and context or {}
  if ctx.enabled ~= nil then
    self.enabled = ctx.enabled == true
  end
  if finite(ctx.targetPopulation) then
    self.targetPopulation = math.floor(math.max(0, ctx.targetPopulation))
  end
  local realCount = math.max(0, math.floor(non_negative(ctx.realCount, 0)))
  local frameId = ctx.frameId
  local effectiveTarget = math.min(self.maxPopulation, math.max(0, self.targetPopulation))
  local actions = {}
  local patrol = now + EPSILON >= self.nextPatrolAt
  local total = realCount + self:_count_bots()
  if total > self.maxPopulation then
    total = self:_apply_hard_cap(now, realCount, effectiveTarget, frameId, ctx, actions)
    return {
      patrol = patrol,
      actions = actions,
      realCount = realCount,
      botCount = total - realCount,
      total = total,
      targetPopulation = effectiveTarget,
      excessBaseline = self.excessBaseline,
      excessStallSince = self.excessStallSince,
      hardCapDeferred = self.hardCapDeferred,
    }
  end
  self.hardCapDeferred = false
  if not patrol then
    if total <= effectiveTarget or not self.enabled or effectiveTarget == 0 then
      self:_reset_excess()
    end
  end
  if patrol then
    self.nextPatrolAt = now + self.patrolIntervalSeconds
    if not self.enabled then
      self:_retire_all(self.bots, "ai_fill_disabled", actions)
    elseif effectiveTarget == 0 then
      self:_retire_all(self.bots, "target_zero", actions)
    else
      local patrolBotCount = 0
      for _ in pairs(self.bots) do
        patrolBotCount = patrolBotCount + 1
      end
      local patrolTotal = realCount + patrolBotCount
      if patrolTotal < effectiveTarget then
        self:_reset_excess()
        self:_fill(realCount, effectiveTarget, actions)
      elseif patrolTotal == effectiveTarget then
        self:_reset_excess()
      else
        self:_retire_dead_over_excess(realCount, effectiveTarget, frameId, actions)
        local remainingBotCount = self:_count_bots()
        local excess = realCount + remainingBotCount - effectiveTarget
        if excess <= 0 then
          self:_reset_excess()
        else
          if self.excessBaseline == nil or self.excessStallSince == nil
            or excess < self.excessBaseline then
            self.excessBaseline = excess
            self.excessStallSince = now
          end
          local graceElapsed = self.excessStallSince ~= nil
            and (now - self.excessStallSince) + EPSILON >= self.excessGraceSeconds
          if self.excessBaseline ~= nil and excess >= self.excessBaseline and graceElapsed then
            local top = self:_select_top_alive(ctx.rankedAliveAccountKeys)
            if top ~= nil then
              self.bots[top] = nil
              actions[#actions + 1] = {
                kind = "retire",
                accountKey = top,
                reason = "excess_kill_board",
              }
            end
            excess = realCount + self:_count_bots() - effectiveTarget
            if excess <= 0 then
              self:_reset_excess()
            else
              self.excessBaseline = excess
            end
          end
        end
      end
    end
  end
  local botCount = 0
  for _ in pairs(self.bots) do
    botCount = botCount + 1
  end
  return {
    patrol = patrol,
    actions = actions,
    realCount = realCount,
    botCount = botCount,
    total = realCount + botCount,
    targetPopulation = effectiveTarget,
    excessBaseline = self.excessBaseline,
    excessStallSince = self.excessStallSince,
    hardCapDeferred = self.hardCapDeferred,
  }
end

function Methods:should_retire_on_respawn(accountKey, context)
  if self.bots[accountKey] == nil then
    return false
  end
  local ctx = type(context) == "table" and context or {}
  local enabled = self.enabled
  if ctx.enabled ~= nil then
    enabled = ctx.enabled == true
  end
  local target = finite(ctx.targetPopulation)
    and math.min(self.maxPopulation, math.max(0, math.floor(ctx.targetPopulation)))
    or math.min(self.maxPopulation, math.max(0, self.targetPopulation))
  local realCount = math.max(0, math.floor(non_negative(ctx.realCount, 0)))
  local botCount = finite(ctx.botCount) and math.max(0, math.floor(ctx.botCount)) or self:_count_bots()
  local total = realCount + botCount
  return not enabled or target == 0 or total > target or total > self.maxPopulation
end

function Methods:snapshot()
  local botCount = 0
  for _ in pairs(self.bots) do
    botCount = botCount + 1
  end
  return {
    enabled = self.enabled,
    targetPopulation = self.targetPopulation,
    botCount = botCount,
    nextBotSeq = self.nextBotSeq,
    deathOrder = self.deathOrder,
    excessBaseline = self.excessBaseline,
    excessStallSince = self.excessStallSince,
    hardCapDeferred = self.hardCapDeferred,
  }
end

return ai_population
