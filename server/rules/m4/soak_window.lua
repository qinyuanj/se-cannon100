-- M4-A3 百船 600 秒（60×10s）连续交火窗口纯规则计时器（零引擎依赖）。
-- 不变式：
-- 1. 仅当全部目标席位（默认 100 名本地机器人）均已入场且出港时，才以就绪时刻作为起点启动 600 秒窗口。
-- 2. 窗口完结与 60×10s 半开区间分段严格基于起点绝对时间戳比较，禁止浮点累加判断结束。
-- 3. 窗口结束前任意席位离场或退港立即判定中断，重新满员出港后从 0 起算完整 600 秒。
local soak_window = {}

soak_window.WINDOW_DURATION_SECONDS = 600
soak_window.SEGMENT_COUNT = 60
soak_window.SEGMENT_DURATION_SECONDS = 10
soak_window.DEFAULT_REQUIRED_BOT_COUNT = 100

soak_window.STATES = {
  WAITING_ASSEMBLY = "waiting_assembly",
  RUNNING = "running",
  COMPLETED_PASS = "completed_pass",
  COMPLETED_FAIL = "completed_fail",
}

local function is_finite_number(value)
  return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function copy_array(list)
  local out = {}
  for index = 1, #list do
    out[index] = list[index]
  end
  return out
end

local function clone_segments(segments)
  local out = {}
  for index = 1, soak_window.SEGMENT_COUNT do
    local seg = segments and segments[index] or nil
    out[index] = {
      index = index,
      acceptedFires = seg and seg.acceptedFires or 0,
      rejectedFires = seg and seg.rejectedFires or 0,
      shipToShipHits = seg and seg.shipToShipHits or 0,
      nonShipHits = seg and seg.nonShipHits or 0,
    }
  end
  return out
end

local function clone_interruptions(list)
  local out = {}
  for index = 1, #list do
    local item = list[index]
    out[index] = {
      attempt = item.attempt,
      atSeconds = item.atSeconds,
      windowStartSeconds = item.windowStartSeconds,
      elapsedBeforeInterrupt = item.elapsedBeforeInterrupt,
      botId = item.botId,
      reason = item.reason,
    }
  end
  return out
end

local SoakWindowMethods = {}
SoakWindowMethods.__index = SoakWindowMethods

function SoakWindowMethods:_validate_timestamp(nowSeconds)
  if not is_finite_number(nowSeconds) then
    return false, "invalid_timestamp"
  end
  if self._lastTimestampSeconds ~= nil and nowSeconds < self._lastTimestampSeconds then
    return false, "timestamp_regression"
  end
  self._lastTimestampSeconds = nowSeconds
  return true, nil
end

function SoakWindowMethods:_count_ready_bots()
  local presentCount = 0
  local readyIds = {}
  for botId, bot in pairs(self._bots) do
    if bot.present then
      presentCount = presentCount + 1
      if bot.outOfHarbor then
        readyIds[#readyIds + 1] = botId
      end
    end
  end
  table.sort(readyIds)
  return presentCount, readyIds
end

function SoakWindowMethods:_start_window(nowSeconds, readyIds)
  self._attemptCount = self._attemptCount + 1
  self._state = soak_window.STATES.RUNNING
  self._windowStartSeconds = nowSeconds
  self._windowEndSeconds = nowSeconds + soak_window.WINDOW_DURATION_SECONDS
  self._activeRoster = {}
  self._activeRosterIds = copy_array(readyIds)
  for index = 1, #readyIds do
    self._activeRoster[readyIds[index]] = {
      acceptedFireCount = 0,
    }
  end
  self._segments = {}
  for seg = 1, soak_window.SEGMENT_COUNT do
    self._segments[seg] = {
      index = seg,
      acceptedFires = 0,
      rejectedFires = 0,
      shipToShipHits = 0,
      nonShipHits = 0,
    }
  end
  self._missingFireSegments = {}
  self._missingHitSegments = {}
  self._inactiveBotIds = {}
end

function SoakWindowMethods:_try_start_window(nowSeconds)
  if self._state ~= soak_window.STATES.WAITING_ASSEMBLY then
    return false
  end
  local presentCount, readyIds = self:_count_ready_bots()
  if presentCount == self._requiredBotCount and #readyIds == self._requiredBotCount then
    self:_start_window(nowSeconds, readyIds)
    return true
  end
  return false
end

function SoakWindowMethods:_finalize_window()
  local missingFire = {}
  local missingHit = {}
  for seg = 1, soak_window.SEGMENT_COUNT do
    local data = self._segments[seg]
    if not data or data.acceptedFires < 1 then
      missingFire[#missingFire + 1] = seg
    end
    if not data or data.shipToShipHits < 1 then
      missingHit[#missingHit + 1] = seg
    end
  end

  local inactiveBots = {}
  for index = 1, #self._activeRosterIds do
    local botId = self._activeRosterIds[index]
    local record = self._activeRoster[botId]
    if not record or record.acceptedFireCount < 1 then
      inactiveBots[#inactiveBots + 1] = botId
    end
  end

  self._missingFireSegments = missingFire
  self._missingHitSegments = missingHit
  self._inactiveBotIds = inactiveBots
  if #missingFire == 0 and #missingHit == 0 and #inactiveBots == 0 then
    self._state = soak_window.STATES.COMPLETED_PASS
  else
    self._state = soak_window.STATES.COMPLETED_FAIL
  end
end

function SoakWindowMethods:_interrupt_window(botId, nowSeconds, reason)
  local interruption = {
    attempt = self._attemptCount,
    atSeconds = nowSeconds,
    windowStartSeconds = self._windowStartSeconds,
    elapsedBeforeInterrupt = nowSeconds - self._windowStartSeconds,
    botId = botId,
    reason = reason or "bot_left",
  }
  self._interruptions[#self._interruptions + 1] = interruption
  self._state = soak_window.STATES.WAITING_ASSEMBLY
  self._windowStartSeconds = nil
  self._windowEndSeconds = nil
  self._activeRoster = {}
  self._activeRosterIds = {}
  self._segments = nil
  self._missingFireSegments = {}
  self._missingHitSegments = {}
  self._inactiveBotIds = {}
  return interruption
end

function SoakWindowMethods:_resolve_segment_index(nowSeconds)
  if self._state ~= soak_window.STATES.RUNNING then
    return nil
  end
  if nowSeconds < self._windowStartSeconds or nowSeconds >= self._windowEndSeconds then
    return nil
  end

  local offset = nowSeconds - self._windowStartSeconds
  local segmentIndex = math.floor(offset / soak_window.SEGMENT_DURATION_SECONDS) + 1
  if segmentIndex < 1 then
    segmentIndex = 1
  elseif segmentIndex > soak_window.SEGMENT_COUNT then
    segmentIndex = soak_window.SEGMENT_COUNT
  end

  -- 直接对比起点加整数段长，消除非整数起点经浮点减法导致的段边界漂移。
  while segmentIndex < soak_window.SEGMENT_COUNT
    and nowSeconds >= self._windowStartSeconds + segmentIndex * soak_window.SEGMENT_DURATION_SECONDS do
    segmentIndex = segmentIndex + 1
  end
  while segmentIndex > 1
    and nowSeconds < self._windowStartSeconds + (segmentIndex - 1) * soak_window.SEGMENT_DURATION_SECONDS do
    segmentIndex = segmentIndex - 1
  end
  return segmentIndex
end

function SoakWindowMethods:register_bot(botId, nowSeconds)
  if type(botId) ~= "string" or #botId == 0 then
    return { ok = false, reason = "invalid_bot_id" }
  end
  local validTime, timeReason = self:_validate_timestamp(nowSeconds)
  if not validTime then
    return { ok = false, reason = timeReason }
  end

  local existing = self._bots[botId]
  if not existing then
    self._bots[botId] = {
      botId = botId,
      present = true,
      outOfHarbor = false,
    }
  else
    existing.present = true
  end

  return {
    ok = true,
    state = self._state,
    windowStartSeconds = self._windowStartSeconds,
    windowEndSeconds = self._windowEndSeconds,
  }
end

function SoakWindowMethods:set_bot_harbor_state(botId, outOfHarbor, nowSeconds)
  if type(botId) ~= "string" or #botId == 0 then
    return { ok = false, reason = "invalid_bot_id" }
  end
  local validTime, timeReason = self:_validate_timestamp(nowSeconds)
  if not validTime then
    return { ok = false, reason = timeReason }
  end

  local bot = self._bots[botId]
  if not bot or not bot.present then
    return { ok = false, reason = "unknown_bot" }
  end

  local isOut = outOfHarbor == true
  if self._state == soak_window.STATES.RUNNING and nowSeconds >= self._windowEndSeconds then
    self:_finalize_window()
  end

  bot.outOfHarbor = isOut
  local interrupted = false
  local interruption = nil

  if not isOut and self._state == soak_window.STATES.RUNNING and self._activeRoster[botId] then
    interruption = self:_interrupt_window(botId, nowSeconds, "returned_to_harbor")
    interrupted = true
  elseif isOut then
    self:_try_start_window(nowSeconds)
  end

  return {
    ok = true,
    interrupted = interrupted,
    interruption = interruption,
    interruptionCount = #self._interruptions,
    state = self._state,
    windowStartSeconds = self._windowStartSeconds,
    windowEndSeconds = self._windowEndSeconds,
  }
end

function SoakWindowMethods:set_bots_ready(botIds, nowSeconds)
  if type(botIds) ~= "table" then
    return { ok = false, reason = "invalid_bot_ids" }
  end
  local validTime, timeReason = self:_validate_timestamp(nowSeconds)
  if not validTime then
    return { ok = false, reason = timeReason }
  end

  for index = 1, #botIds do
    local botId = botIds[index]
    if type(botId) ~= "string" or #botId == 0 then
      return { ok = false, reason = "invalid_bot_id" }
    end
    self._bots[botId] = {
      botId = botId,
      present = true,
      outOfHarbor = true,
    }
  end

  self:_try_start_window(nowSeconds)
  return {
    ok = true,
    state = self._state,
    windowStartSeconds = self._windowStartSeconds,
    windowEndSeconds = self._windowEndSeconds,
  }
end

function SoakWindowMethods:remove_bot(botId, nowSeconds, reason)
  if type(botId) ~= "string" or #botId == 0 then
    return { ok = false, reason = "invalid_bot_id" }
  end
  local validTime, timeReason = self:_validate_timestamp(nowSeconds)
  if not validTime then
    return { ok = false, reason = timeReason }
  end

  if self._state == soak_window.STATES.RUNNING and nowSeconds >= self._windowEndSeconds then
    self:_finalize_window()
  end

  local bot = self._bots[botId]
  if bot then
    bot.present = false
    bot.outOfHarbor = false
  end

  local interrupted = false
  local interruption = nil
  if self._state == soak_window.STATES.RUNNING and self._activeRoster[botId] then
    interruption = self:_interrupt_window(botId, nowSeconds, reason or "bot_left")
    interrupted = true
  end

  return {
    ok = true,
    interrupted = interrupted,
    interruption = interruption,
    interruptionCount = #self._interruptions,
    state = self._state,
    windowStartSeconds = self._windowStartSeconds,
    windowEndSeconds = self._windowEndSeconds,
  }
end

function SoakWindowMethods:record_fire(params, nowSeconds)
  if type(params) ~= "table" or type(params.botId) ~= "string" or #params.botId == 0 then
    return { ok = false, recorded = false, reason = "invalid_fire_params" }
  end
  local validTime, timeReason = self:_validate_timestamp(nowSeconds)
  if not validTime then
    return { ok = false, recorded = false, reason = timeReason }
  end

  if self._state == soak_window.STATES.RUNNING and nowSeconds >= self._windowEndSeconds then
    self:_finalize_window()
    return { ok = true, recorded = false, reason = "window_already_ended", state = self._state }
  end

  local segmentIndex = self:_resolve_segment_index(nowSeconds)
  if not segmentIndex then
    return { ok = true, recorded = false, reason = "window_not_running", state = self._state }
  end

  local rosterEntry = self._activeRoster[params.botId]
  if not rosterEntry then
    return { ok = true, recorded = false, reason = "bot_not_in_window", segmentIndex = segmentIndex }
  end

  local segment = self._segments[segmentIndex]
  if params.accepted == true then
    segment.acceptedFires = segment.acceptedFires + 1
    rosterEntry.acceptedFireCount = rosterEntry.acceptedFireCount + 1
    return {
      ok = true,
      recorded = true,
      accepted = true,
      segmentIndex = segmentIndex,
    }
  end

  segment.rejectedFires = segment.rejectedFires + 1
  return {
    ok = true,
    recorded = false,
    accepted = false,
    reason = "fire_not_accepted",
    segmentIndex = segmentIndex,
  }
end

function SoakWindowMethods:record_hit(params, nowSeconds)
  if type(params) ~= "table" or type(params.attackerBotId) ~= "string" or #params.attackerBotId == 0 then
    return { ok = false, recorded = false, reason = "invalid_hit_params" }
  end
  local validTime, timeReason = self:_validate_timestamp(nowSeconds)
  if not validTime then
    return { ok = false, recorded = false, reason = timeReason }
  end

  if self._state == soak_window.STATES.RUNNING and nowSeconds >= self._windowEndSeconds then
    self:_finalize_window()
    return { ok = true, recorded = false, reason = "window_already_ended", state = self._state }
  end

  local segmentIndex = self:_resolve_segment_index(nowSeconds)
  if not segmentIndex then
    return { ok = true, recorded = false, reason = "window_not_running", state = self._state }
  end

  if not self._activeRoster[params.attackerBotId] then
    return { ok = true, recorded = false, reason = "bot_not_in_window", segmentIndex = segmentIndex }
  end

  local segment = self._segments[segmentIndex]
  local isShipToShip = params.targetKind == "ship" or params.shipToShip == true
  if isShipToShip then
    segment.shipToShipHits = segment.shipToShipHits + 1
    return {
      ok = true,
      recorded = true,
      shipToShip = true,
      segmentIndex = segmentIndex,
    }
  end

  segment.nonShipHits = segment.nonShipHits + 1
  return {
    ok = true,
    recorded = false,
    shipToShip = false,
    reason = "non_ship_target",
    segmentIndex = segmentIndex,
  }
end

function SoakWindowMethods:evaluate(nowSeconds)
  local validTime, timeReason = self:_validate_timestamp(nowSeconds)
  if not validTime then
    return { ok = false, reason = timeReason }
  end

  if self._state == soak_window.STATES.RUNNING and nowSeconds >= self._windowEndSeconds then
    self:_finalize_window()
  end

  local continuousElapsed = 0
  local remainingSeconds = soak_window.WINDOW_DURATION_SECONDS
  if self._state == soak_window.STATES.RUNNING then
    continuousElapsed = math.max(0, nowSeconds - self._windowStartSeconds)
    remainingSeconds = math.max(0, self._windowEndSeconds - nowSeconds)
  elseif self._state == soak_window.STATES.COMPLETED_PASS
    or self._state == soak_window.STATES.COMPLETED_FAIL then
    continuousElapsed = soak_window.WINDOW_DURATION_SECONDS
    remainingSeconds = 0
  end

  return {
    ok = true,
    state = self._state,
    passed = self._state == soak_window.STATES.COMPLETED_PASS,
    requiredBotCount = self._requiredBotCount,
    attemptCount = self._attemptCount,
    windowStartSeconds = self._windowStartSeconds,
    windowEndSeconds = self._windowEndSeconds,
    continuousElapsedSeconds = continuousElapsed,
    remainingSeconds = remainingSeconds,
    interruptionCount = #self._interruptions,
    interruptions = clone_interruptions(self._interruptions),
    missingFireSegments = copy_array(self._missingFireSegments),
    missingHitSegments = copy_array(self._missingHitSegments),
    inactiveBotIds = copy_array(self._inactiveBotIds),
    segments = clone_segments(self._segments),
  }
end

function soak_window.new(config)
  local cfg = type(config) == "table" and config or {}
  local requiredBotCount = is_finite_number(cfg.requiredBotCount) and math.floor(cfg.requiredBotCount) >= 1
    and math.floor(cfg.requiredBotCount)
    or soak_window.DEFAULT_REQUIRED_BOT_COUNT

  local state = {
    _requiredBotCount = requiredBotCount,
    _state = soak_window.STATES.WAITING_ASSEMBLY,
    _bots = {},
    _activeRoster = {},
    _activeRosterIds = {},
    _segments = nil,
    _windowStartSeconds = nil,
    _windowEndSeconds = nil,
    _lastTimestampSeconds = nil,
    _attemptCount = 0,
    _interruptions = {},
    _missingFireSegments = {},
    _missingHitSegments = {},
    _inactiveBotIds = {},
  }
  return setmetatable(state, SoakWindowMethods)
end

return soak_window
