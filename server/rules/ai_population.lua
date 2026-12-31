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
    nextPatrolAt = finite(cfg.nextPatrolAt) and cfg.nextPatrolAt or 0,
    nextBotSeq = 0,
    deathOrder = 0,
    bots = {},
    excessBaseline = nil,
    excessStallSince = nil,
    hardCapDeferred = false,
    deferredDeadCleanup = false,
    deferredClearReason = nil,
    lastRealCount = nil,
    lastExcess = nil,
  }, Methods)
end

function Methods:_count_bots()
  local botCount = 0
  for _ in pairs(self.bots) do
    botCount = botCount + 1
  end
  return botCount
end

function Methods:_reset_excess()
  self.excessBaseline = nil
  self.excessStallSince = nil
  self.lastExcess = nil
end

function Methods:_track_excess(nowSeconds, remaining, naturalDecline, replaceBaseline)
  if remaining <= 0 then
    self:_reset_excess()
    return
  end
  if self.excessBaseline == nil or self.excessStallSince == nil then
    self.excessBaseline = remaining
    self.excessStallSince = nowSeconds
  elseif naturalDecline then
    self.excessBaseline = remaining
    self.excessStallSince = nowSeconds
  elseif replaceBaseline then
    self.excessBaseline = remaining
  elseif remaining < self.excessBaseline then
    self.excessBaseline = remaining
  end
  self.lastExcess = remaining
end

function Methods:_natural_decline(naturalCause, remaining)
  return naturalCause
    and self.lastExcess ~= nil
    and remaining < self.lastExcess
end

function Methods:_apply_config(ctx)
  if ctx.enabled ~= nil then
    self.enabled = ctx.enabled == true
  end
  if finite(ctx.targetPopulation) then
    self.targetPopulation = math.floor(math.max(0, ctx.targetPopulation))
  end
end

function Methods:_effective_target()
  return math.min(self.maxPopulation, math.max(0, self.targetPopulation))
end

function Methods:_clear_all_reason(effectiveTarget)
  if not self.enabled then
    return "ai_fill_disabled"
  end
  if effectiveTarget == 0 then
    return "target_zero"
  end
  return nil
end

function Methods:_result(patrol, actions, realCount, effectiveTarget)
  local botCount = self:_count_bots()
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

function Methods:_has_same_frame_dead(frameId)
  if frameId == nil then
    return false
  end
  for _, bot in pairs(self.bots) do
    if not bot.alive and bot.deadFrameId == frameId then
      return true
    end
  end
  return false
end

local function retire_all(self, reason, actions, frameId, deferSameFrame)
  local deferred = false
  local keys = sorted_bot_keys(self.bots)
  for index = 1, #keys do
    local accountKey = keys[index]
    local bot = self.bots[accountKey]
    if deferSameFrame and frameId ~= nil and not bot.alive and bot.deadFrameId == frameId then
      deferred = true
    else
      self.bots[accountKey] = nil
      actions[#actions + 1] = {
        kind = "retire",
        accountKey = accountKey,
        reason = reason,
      }
    end
  end
  self.deferredDeadCleanup = false
  if deferred then
    self.deferredClearReason = reason
  else
    self.deferredClearReason = nil
    self:_reset_excess()
    self.hardCapDeferred = false
  end
end

function Methods:_fill(realCount, effectiveTarget, actions)
  local botCount = self:_count_bots()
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

function Methods:select_admission_retire(rankedAliveAccountKeys, frameId)
  local dead = self:_collect_eligible_dead(frameId)
  if dead[1] then
    return { accountKey = dead[1].accountKey, reason = "hard_cap_dead" }
  end
  if self:_has_same_frame_dead(frameId) then
    return nil
  end
  local top = self:_select_top_alive(rankedAliveAccountKeys)
  if top ~= nil then
    return { accountKey = top, reason = "hard_cap_bounty_board" }
  end
  return nil
end

function Methods:_retire_dead_over_excess(realCount, effectiveTarget, frameId, actions)
  local excess = realCount + self:_count_bots() - effectiveTarget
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

function Methods:_apply_hard_cap(nowSeconds, realCount, effectiveTarget, frameId, context, actions)
  local botCount = self:_count_bots()
  local total = realCount + botCount
  if total <= self.maxPopulation then
    self.hardCapDeferred = false
    return total
  end

  local priorExcess = self.lastExcess
  local naturalCause = self.lastRealCount ~= nil and realCount < self.lastRealCount
  local cleanedDead = 0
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
    cleanedDead = cleanedDead + 1
  end

  if total > self.maxPopulation then
    if self:_has_same_frame_dead(frameId) then
      self.hardCapDeferred = true
    else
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
          reason = "hard_cap_bounty_board",
        }
        total = total - 1
      end
      self.hardCapDeferred = false
    end
  else
    self.hardCapDeferred = false
  end

  if total <= effectiveTarget then
    self:_reset_excess()
    self.deferredDeadCleanup = false
  else
    local remaining = total - effectiveTarget
    local naturalDecline = (cleanedDead > 0 or naturalCause)
      and priorExcess ~= nil
      and remaining < priorExcess
    self:_track_excess(nowSeconds, remaining, naturalDecline, false)
    if self:_has_same_frame_dead(frameId) then
      self.deferredDeadCleanup = true
    end
  end
  return total
end

function Methods:on_real_left(nowSeconds, context)
  local now = finite(nowSeconds) and nowSeconds or 0
  local ctx = type(context) == "table" and context or {}
  self:_apply_config(ctx)
  local realCount = math.max(0, math.floor(non_negative(ctx.realCount, 0)))
  local effectiveTarget = self:_effective_target()
  local frameId = ctx.frameId
  local actions = {}
  if self.deferredClearReason ~= nil then
    retire_all(self, self.deferredClearReason, actions, frameId, true)
    if self.deferredClearReason ~= nil then
      self.lastRealCount = realCount
      return self:_result(false, actions, realCount, effectiveTarget)
    end
  end
  if realCount <= 0 then
    if self:_count_bots() > 0 then
      retire_all(self, "no_players", actions, frameId, true)
    else
      self:_reset_excess()
      self.hardCapDeferred = false
      self.deferredDeadCleanup = false
      self.deferredClearReason = nil
    end
  else
    local clearReason = self:_clear_all_reason(effectiveTarget)
    if clearReason ~= nil then
      if self:_count_bots() > 0 then
        retire_all(self, clearReason, actions, frameId, true)
      else
        self:_reset_excess()
        self.hardCapDeferred = false
        self.deferredDeadCleanup = false
        self.deferredClearReason = nil
      end
    else
      local total = realCount + self:_count_bots()
      if total <= effectiveTarget then
        self:_reset_excess()
        self.deferredDeadCleanup = false
      else
        local remaining = total - effectiveTarget
        local naturalCause = self.lastRealCount ~= nil and realCount < self.lastRealCount
        local naturalDecline = self:_natural_decline(naturalCause, remaining)
        self:_track_excess(now, remaining, naturalDecline, false)
      end
    end
  end
  self.lastRealCount = realCount
  return self:_result(false, actions, realCount, effectiveTarget)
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
  return not enabled or realCount <= 0 or target == 0 or total > target or total > self.maxPopulation
end

function Methods:on_bot_retired(accountKey, nowSeconds, context)
  local bot = self.bots[accountKey]
  if not bot then
    return false
  end
  local now = finite(nowSeconds) and nowSeconds or 0
  local ctx = type(context) == "table" and context or {}
  self:_apply_config(ctx)
  local realCount
  if finite(ctx.realCount) then
    realCount = math.max(0, math.floor(non_negative(ctx.realCount, 0)))
  else
    realCount = self.lastRealCount or 0
  end
  local effectiveTarget = self:_effective_target()
  local wasDead = not bot.alive
  local priorExcess = self.lastExcess
  self.bots[accountKey] = nil
  if self:_clear_all_reason(effectiveTarget) ~= nil or realCount <= 0 then
    self:_reset_excess()
    if self:_count_bots() == 0 then
      self.deferredClearReason = nil
      self.deferredDeadCleanup = false
      self.hardCapDeferred = false
    end
  else
    local remaining = realCount + self:_count_bots() - effectiveTarget
    local naturalDecline = wasDead
      and remaining > 0
      and priorExcess ~= nil
      and remaining < priorExcess
    self:_track_excess(now, remaining, naturalDecline, false)
  end
  self.lastRealCount = realCount
  return true
end

function Methods:step(nowSeconds, context)
  local now = finite(nowSeconds) and nowSeconds or 0
  local ctx = type(context) == "table" and context or {}
  self:_apply_config(ctx)
  local realCount = math.max(0, math.floor(non_negative(ctx.realCount, 0)))
  local frameId = ctx.frameId
  local effectiveTarget = self:_effective_target()
  local actions = {}
  local patrol = now + EPSILON >= self.nextPatrolAt

  if self.deferredClearReason ~= nil then
    retire_all(self, self.deferredClearReason, actions, frameId, true)
    if self.deferredClearReason ~= nil then
      self.lastRealCount = realCount
      return self:_result(false, actions, realCount, effectiveTarget)
    end
  end
  if realCount <= 0 then
    if self:_count_bots() > 0 then
      retire_all(self, "no_players", actions, frameId, true)
    else
      self:_reset_excess()
      self.hardCapDeferred = false
      self.deferredDeadCleanup = false
      self.deferredClearReason = nil
    end
    self.lastRealCount = 0
    return self:_result(false, actions, 0, effectiveTarget)
  end

  local clearReason = self:_clear_all_reason(effectiveTarget)
  if clearReason ~= nil then
    if patrol then
      self.nextPatrolAt = now + self.patrolIntervalSeconds
    end
    if self:_count_bots() > 0 then
      retire_all(self, clearReason, actions, frameId, true)
    else
      self:_reset_excess()
      self.hardCapDeferred = false
      self.deferredDeadCleanup = false
      self.deferredClearReason = nil
    end
    self.lastRealCount = realCount
    return self:_result(patrol, actions, realCount, effectiveTarget)
  end

  local total = realCount + self:_count_bots()
  if total > self.maxPopulation then
    self:_apply_hard_cap(now, realCount, effectiveTarget, frameId, ctx, actions)
    self.lastRealCount = realCount
    return self:_result(patrol, actions, realCount, effectiveTarget)
  end

  self.hardCapDeferred = false
  if not patrol then
    if total <= effectiveTarget then
      self:_reset_excess()
      self.deferredDeadCleanup = false
    else
      local priorExcess = self.lastExcess
      local naturalCause = self.lastRealCount ~= nil and realCount < self.lastRealCount
      local cleaned = 0
      if self.deferredDeadCleanup then
        cleaned = self:_retire_dead_over_excess(realCount, effectiveTarget, frameId, actions)
        self.deferredDeadCleanup = false
      end
      local remaining = realCount + self:_count_bots() - effectiveTarget
      local naturalDecline = (naturalCause or cleaned > 0)
        and priorExcess ~= nil
        and remaining < priorExcess
      self:_track_excess(now, remaining, naturalDecline, false)
    end
  end

  if patrol then
    self.nextPatrolAt = now + self.patrolIntervalSeconds
    local patrolTotal = realCount + self:_count_bots()
    if patrolTotal < effectiveTarget then
      self:_reset_excess()
      self.deferredDeadCleanup = false
      self:_fill(realCount, effectiveTarget, actions)
    elseif patrolTotal == effectiveTarget then
      self:_reset_excess()
      self.deferredDeadCleanup = false
    else
      local priorExcess = self.lastExcess
      local naturalCause = self.lastRealCount ~= nil and realCount < self.lastRealCount
      local cleaned = self:_retire_dead_over_excess(realCount, effectiveTarget, frameId, actions)
      local remaining = realCount + self:_count_bots() - effectiveTarget
      if remaining <= 0 then
        self:_reset_excess()
        self.deferredDeadCleanup = false
      else
        local naturalDecline = (naturalCause or cleaned > 0)
          and priorExcess ~= nil
          and remaining < priorExcess
        self:_track_excess(now, remaining, naturalDecline, false)
        self.deferredDeadCleanup = self:_has_same_frame_dead(frameId)
        local graceElapsed = self.excessStallSince ~= nil
          and (now - self.excessStallSince) + EPSILON >= self.excessGraceSeconds
        if self.excessStallSince ~= nil and not naturalDecline and graceElapsed then
          local top = self:_select_top_alive(ctx.rankedAliveAccountKeys)
          if top ~= nil then
            self.bots[top] = nil
            actions[#actions + 1] = {
              kind = "retire",
              accountKey = top,
              reason = "excess_bounty_board",
            }
            remaining = realCount + self:_count_bots() - effectiveTarget
            self:_track_excess(now, remaining, false, true)
            if remaining <= 0 then
              self.deferredDeadCleanup = false
            end
          end
        end
      end
    end
  end

  self.lastRealCount = realCount
  return self:_result(patrol, actions, realCount, effectiveTarget)
end

function Methods:snapshot()
  local botCount = self:_count_bots()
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
