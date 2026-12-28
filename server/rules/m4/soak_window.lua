-- M4-A3 百船 600 秒（60×10s）连续交火窗口纯规则计时器（零引擎依赖）。
-- 不变式：
-- 1. 当已出港在线机器人数 >= 目标席位（默认 100，允许 100 主席位 + 10 候补超员）时，按字典序取前 requiredBotCount 名启动 600 秒窗口。
-- 2. 窗口完结与 60×10s 半开区间分段严格基于起点绝对时间戳比较，禁止浮点累加判断结束。
-- 3. 运行期允许十杀过门入港与阵亡复活回港（不中断窗口）；仅活跃席位离场（remove_bot）判定中断并在凑满出港席位后从 0 重算完整 600 秒。
-- 4. 操船口径为“出港航行 + 服务端受理开火（accepted=true 且未显式 operated=false）”；舰对舰命中仅认 targetKind="ship" 且需非自伤活跃目标。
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
      elapsedBeforeInterruptSeconds = item.elapsedBeforeInterruptSeconds,
      botId = item.botId,
      reason = item.reason,
    }
  end
  return out
end

local SoakWindowMethods = {}
SoakWindowMethods.__index = SoakWindowMethods

function SoakWindowMethods:_check_timestamp(nowSeconds)
  if not is_finite_number(nowSeconds) then
    return false, "invalid_timestamp"
  end
  if self._lastTimestampSeconds ~= nil and nowSeconds < self._lastTimestampSeconds then
    return false, "timestamp_regression"
  end
  return true, nil
end

-- 仅在全部入参校验通过后调用，统一推进单调时钟并处理窗口到期结算。
function SoakWindowMethods:_commit_timestamp(nowSeconds)
  self._lastTimestampSeconds = nowSeconds
  if self._state == soak_window.STATES.RUNNING and nowSeconds >= self._windowEndSeconds then
    self:_finalize_window()
    return true
  end
  return false
end

function SoakWindowMethods:_collect_ready_bot_ids()
  local readyIds = {}
  for botId, bot in pairs(self._bots) do
    if bot.present and bot.outOfHarbor then
      readyIds[#readyIds + 1] = botId
    end
  end
  table.sort(readyIds)
  return readyIds
end

function SoakWindowMethods:_start_window(nowSeconds, selectedIds)
  self._attemptCount = self._attemptCount + 1
  self._state = soak_window.STATES.RUNNING
  self._windowStartSeconds = nowSeconds
  self._windowEndSeconds = nowSeconds + soak_window.WINDOW_DURATION_SECONDS
  self._activeRoster = {}
  self._activeRosterIds = copy_array(selectedIds)
  for index = 1, #selectedIds do
    self._activeRoster[selectedIds[index]] = {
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
  local readyIds = self:_collect_ready_bot_ids()
  if #readyIds >= self._requiredBotCount then
    local selectedIds = {}
    for index = 1, self._requiredBotCount do
      selectedIds[index] = readyIds[index]
    end
    self:_start_window(nowSeconds, selectedIds)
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
    elapsedBeforeInterruptSeconds = nowSeconds - self._windowStartSeconds,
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

function SoakWindowMethods:_resolve_active_segment(botId, nowSeconds)
  local finalized = self:_commit_timestamp(nowSeconds)
  if finalized then
    return nil, { ok = true, recorded = false, reason = "window_already_ended", state = self._state }
  end

  local segmentIndex = self:_resolve_segment_index(nowSeconds)
  if not segmentIndex then
    return nil, { ok = true, recorded = false, reason = "window_not_running", state = self._state }
  end

  local rosterEntry = self._activeRoster[botId]
  if not rosterEntry then
    return nil, { ok = true, recorded = false, reason = "bot_not_in_window", segmentIndex = segmentIndex }
  end

  return segmentIndex, nil, self._segments[segmentIndex], rosterEntry
end

function SoakWindowMethods:register_bot(botId, nowSeconds)
  if type(botId) ~= "string" or #botId == 0 then
    return { ok = false, reason = "invalid_bot_id" }
  end
  local validTime, timeReason = self:_check_timestamp(nowSeconds)
  if not validTime then
    return { ok = false, reason = timeReason }
  end

  self:_commit_timestamp(nowSeconds)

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
  local validTime, timeReason = self:_check_timestamp(nowSeconds)
  if not validTime then
    return { ok = false, reason = timeReason }
  end

  local bot = self._bots[botId]
  if not bot or not bot.present then
    return { ok = false, reason = "unknown_bot" }
  end

  self:_commit_timestamp(nowSeconds)

  local isOut = outOfHarbor == true
  bot.outOfHarbor = isOut
  -- 运行期允许十杀过门入港与阵亡复活回港，回港绝不中断已启动的 600 秒窗口。
  if isOut then
    self:_try_start_window(nowSeconds)
  end

  return {
    ok = true,
    interrupted = false,
    interruption = nil,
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
  local validTime, timeReason = self:_check_timestamp(nowSeconds)
  if not validTime then
    return { ok = false, reason = timeReason }
  end
  for index = 1, #botIds do
    local botId = botIds[index]
    if type(botId) ~= "string" or #botId == 0 then
      return { ok = false, reason = "invalid_bot_id" }
    end
  end

  self:_commit_timestamp(nowSeconds)

  for index = 1, #botIds do
    local botId = botIds[index]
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
  local validTime, timeReason = self:_check_timestamp(nowSeconds)
  if not validTime then
    return { ok = false, reason = timeReason }
  end

  self:_commit_timestamp(nowSeconds)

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
  local validTime, timeReason = self:_check_timestamp(nowSeconds)
  if not validTime then
    return { ok = false, recorded = false, reason = timeReason }
  end

  local segmentIndex, earlyReturn, segment, rosterEntry = self:_resolve_active_segment(params.botId, nowSeconds)
  if not segmentIndex then
    return earlyReturn
  end

  if params.accepted ~= true then
    segment.rejectedFires = segment.rejectedFires + 1
    return {
      ok = true,
      recorded = false,
      accepted = false,
      reason = "fire_not_accepted",
      segmentIndex = segmentIndex,
    }
  end

  if params.operated == false then
    segment.rejectedFires = segment.rejectedFires + 1
    return {
      ok = true,
      recorded = false,
      accepted = false,
      reason = "bot_not_operated",
      segmentIndex = segmentIndex,
    }
  end

  segment.acceptedFires = segment.acceptedFires + 1
  rosterEntry.acceptedFireCount = rosterEntry.acceptedFireCount + 1
  return {
    ok = true,
    recorded = true,
    accepted = true,
    segmentIndex = segmentIndex,
  }
end

function SoakWindowMethods:record_hit(params, nowSeconds)
  if type(params) ~= "table" or type(params.attackerBotId) ~= "string" or #params.attackerBotId == 0 then
    return { ok = false, recorded = false, reason = "invalid_hit_params" }
  end
  local validTime, timeReason = self:_check_timestamp(nowSeconds)
  if not validTime then
    return { ok = false, recorded = false, reason = timeReason }
  end

  local segmentIndex, earlyReturn, segment = self:_resolve_active_segment(params.attackerBotId, nowSeconds)
  if not segmentIndex then
    return earlyReturn
  end

  if params.targetKind ~= "ship" then
    segment.nonShipHits = segment.nonShipHits + 1
    return {
      ok = true,
      recorded = false,
      shipToShip = false,
      reason = "non_ship_target",
      segmentIndex = segmentIndex,
    }
  end

  local targetBotId = params.targetBotId
  if type(targetBotId) ~= "string" or #targetBotId == 0 then
    return {
      ok = true,
      recorded = false,
      shipToShip = false,
      reason = "invalid_target_bot",
      segmentIndex = segmentIndex,
    }
  end
  if targetBotId == params.attackerBotId then
    return {
      ok = true,
      recorded = false,
      shipToShip = false,
      reason = "self_hit_ignored",
      segmentIndex = segmentIndex,
    }
  end
  if not self._activeRoster[targetBotId] then
    return {
      ok = true,
      recorded = false,
      shipToShip = false,
      reason = "target_not_in_window",
      segmentIndex = segmentIndex,
    }
  end

  segment.shipToShipHits = segment.shipToShipHits + 1
  return {
    ok = true,
    recorded = true,
    shipToShip = true,
    segmentIndex = segmentIndex,
  }
end

function SoakWindowMethods:evaluate(nowSeconds)
  local validTime, timeReason = self:_check_timestamp(nowSeconds)
  if not validTime then
    return { ok = false, reason = timeReason }
  end

  self:_commit_timestamp(nowSeconds)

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
    activeRosterIds = copy_array(self._activeRosterIds),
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
