local governor = {}
local Methods = {}
Methods.__index = Methods

local DEFAULT_MAX_IN_FLIGHT = 4
local DEFAULT_RESERVED_HIGH_PRIORITY = 1
local DEFAULT_BASE_BACKOFF_SECONDS = 2
local DEFAULT_MAX_BACKOFF_SECONDS = 60
local BACKOFF_STREAK_RESET_SECONDS = 60
local RECOVERY_SUCCESSES_PER_LEVEL = 2
local QUEUE_RETRY_AFTER_SECONDS = 0.1
local DEFAULT_THROTTLE_WINDOW_SECONDS = 60
local SCENE_QUOTA_BASE = 60
local SCENE_QUOTA_PER_PLAYER = 40
local DEFAULT_RESERVED_QUOTA_PER_LEASE = 2

governor.PRIORITY = {
  BUSINESS = 20,
  RENEWAL = 30,
  RELEASE = 40,
}
governor.QUEUE_RETRY_AFTER_SECONDS = QUEUE_RETRY_AFTER_SECONDS
governor.DEFAULT_THROTTLE_WINDOW_SECONDS = DEFAULT_THROTTLE_WINDOW_SECONDS

function governor.scene_quota(peakPlayers)
  return SCENE_QUOTA_BASE + SCENE_QUOTA_PER_PLAYER * peakPlayers
end

local function is_finite_number(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
end

local function normalize_retry_after(value)
  if is_finite_number(value) and value > 0 then
    return value
  end
  return nil
end

local function normalize_quota(value)
  if is_finite_number(value) and value >= 0 then
    return math.floor(value)
  end
  return nil
end

local function resolve_now(self, fallbackNow)
  local fallback = is_finite_number(fallbackNow) and fallbackNow or nil
  if type(self.nowClock) == "function" then
    local ok, value = pcall(self.nowClock)
    if ok and is_finite_number(value) then
      if fallback ~= nil and fallback > value then return fallback end
      return value
    end
  end
  return fallback or 0
end

local function is_high_priority(priority)
  return priority >= governor.PRIORITY.RENEWAL
end

function governor.new(config)
  local cfg = type(config) == "table" and config or {}
  local maxInFlight = math.max(1, math.floor(cfg.maxInFlight or DEFAULT_MAX_IN_FLIGHT))
  local reserved = math.min(
    maxInFlight - 1,
    math.max(0, math.floor(cfg.reservedHighPrioritySlots or DEFAULT_RESERVED_HIGH_PRIORITY))
  )
  local baseBackoff = normalize_retry_after(cfg.baseBackoffSeconds) or DEFAULT_BASE_BACKOFF_SECONDS
  local maxBackoff = normalize_retry_after(cfg.maxBackoffSeconds) or DEFAULT_MAX_BACKOFF_SECONDS
  if maxBackoff < baseBackoff then maxBackoff = baseBackoff end
  -- 固定窗配额按墙钟整窗重置；311 表示本窗额度已耗尽，无结构化 retry-after 时至少等待下一个整窗边界。
  local throttleWindowSeconds = normalize_retry_after(cfg.throttleWindowSeconds)
  local readQuotaPerWindow = normalize_quota(cfg.readQuotaPerWindow)
  local writeQuotaPerWindow = normalize_quota(cfg.writeQuotaPerWindow)
  local scenePlayerQuota = cfg.scenePlayerQuota == true
  local quotaEnabled = scenePlayerQuota or readQuotaPerWindow ~= nil or writeQuotaPerWindow ~= nil
  local quota = nil
  if quotaEnabled then
    quota = {
      windowSeconds = throttleWindowSeconds or DEFAULT_THROTTLE_WINDOW_SECONDS,
      readQuotaPerWindow = readQuotaPerWindow,
      writeQuotaPerWindow = writeQuotaPerWindow,
      scenePlayerQuota = scenePlayerQuota,
      reservedPerLease = normalize_quota(cfg.reservedQuotaPerLease) or DEFAULT_RESERVED_QUOTA_PER_LEASE,
      leaseCountProvider = nil,
      reservationProvider = nil,
      liveScenePlayers = 0,
      peakScenePlayers = 0,
      windowId = nil,
      readsUsed = 0,
      writesUsed = 0,
    }
  end
  local self = setmetatable({
    nowClock = type(cfg.nowClock) == "function" and cfg.nowClock or nil,
    maxInFlight = maxInFlight,
    reservedHighPrioritySlots = reserved,
    baseBackoffSeconds = baseBackoff,
    maxBackoffSeconds = maxBackoff,
    throttleWindowSeconds = throttleWindowSeconds,
    quota = quota,
    inFlight = 0,
    activeTickets = {},
    ticketSeq = 0,
    cooldownUntilSeconds = 0,
    throttleGeneration = 0,
    backoffStreak = 0,
    lastThrottleAtSeconds = nil,
    recovering = false,
    recoveryLimit = maxInFlight,
    recoverySuccesses = 0,
    probePending = false,
    stats = {
      actualDispatches = 0,
      actualReads = 0,
      actualUpdates = 0,
      successfulDispatches = 0,
      dispatchFailures = 0,
      rawThrottles = 0,
      throttleEvents = 0,
      coalescedThrottles = 0,
      structuredRetryAfters = 0,
      retryAfterUpgrades = 0,
      notDispatched = 0,
      queued = 0,
      deniedCooldown = 0,
      deniedDeadline = 0,
      deniedConcurrency = 0,
      deniedProbeInProgress = 0,
      deniedRenewInFlight = 0,
      deniedReadQuota = 0,
      deniedWriteQuota = 0,
    },
  }, Methods)
  return self
end

-- 只有实际派发才会让平台观察到在线人数；快照与本地拒绝都不能推进峰值。
function Methods:_ensure_quota_window(nowSeconds)
  local quota = self.quota
  if not quota then return nil end
  local windowId = math.floor(nowSeconds / quota.windowSeconds)
  if quota.windowId == nil or windowId > quota.windowId then
    quota.windowId = windowId
    quota.readsUsed = 0
    quota.writesUsed = 0
    quota.renewalDispatches = {}
    quota.peakScenePlayers = 0
  end
  return quota
end

-- 只由真实在线玩家数驱动，机器人不增加平台场景额度。
function Methods:set_scene_player_count(count)
  local quota = self.quota
  if not quota or not quota.scenePlayerQuota then return end
  quota.liveScenePlayers = normalize_quota(count) or 0
end

function Methods:set_quota_lease_count_provider(provider)
  if self.quota then self.quota.leaseCountProvider = type(provider) == "function" and provider or nil end
end

-- 实时宿主按本窗实际到期的续租数量提供硬保留量；它同时保护续租写和读取，释放写不得占用。
function Methods:set_quota_reservation_provider(provider)
  if self.quota then self.quota.reservationProvider = type(provider) == "function" and provider or nil end
end

local function active_quota_lease_count(self)
  local quota = self.quota
  if quota.leaseCountProvider then
    local ok, count = pcall(quota.leaseCountProvider)
    if ok and is_finite_number(count) and count >= 0 then return math.floor(count) end
  end
  return 0
end

local function quota_limits(self, nowSeconds, request)
  local quota = self:_ensure_quota_window(nowSeconds)
  if not quota then return nil end
  local readLimit = quota.readQuotaPerWindow or math.huge
  local writeLimit = quota.writeQuotaPerWindow or math.huge
  if quota.scenePlayerQuota then
    local players = request and math.max(quota.peakScenePlayers, quota.liveScenePlayers) or quota.peakScenePlayers
    local sceneLimit = governor.scene_quota(players)
    readLimit = math.min(readLimit, sceneLimit)
    writeLimit = math.min(writeLimit, sceneLimit)
  end
  local reserved, renewalFloor
  if quota.reservationProvider then
    local ok, value, protected = pcall(
      quota.reservationProvider,
      nowSeconds,
      (quota.windowId + 1) * quota.windowSeconds,
      quota.reservedPerLease,
      request and request.renewalAccountKey,
      quota.renewalDispatches
    )
    reserved = ok and normalize_quota(value)
      or active_quota_lease_count(self) * quota.reservedPerLease
    renewalFloor = ok and normalize_quota(protected) or nil
  else
    reserved = active_quota_lease_count(self) * quota.reservedPerLease
  end
  return quota, readLimit, writeLimit, reserved, renewalFloor or 0
end

function Methods:_admission_limit(priority)
  if self.recovering then
    if is_high_priority(priority) then
      return math.min(self.maxInFlight, self.recoveryLimit + self.reservedHighPrioritySlots)
    end
    return math.max(1, self.recoveryLimit - self.reservedHighPrioritySlots)
  end
  if is_high_priority(priority) then return self.maxInFlight end
  return math.max(1, self.maxInFlight - self.reservedHighPrioritySlots)
end

function Methods:_deny(reason, nowSeconds, kind, priority, queued, retryAfterSeconds)
  local stats = self.stats
  stats.notDispatched = stats.notDispatched + 1
  if reason == "cooldown" then
    stats.deniedCooldown = stats.deniedCooldown + 1
  elseif reason == "probe_in_progress" then
    stats.deniedProbeInProgress = stats.deniedProbeInProgress + 1
  elseif reason == "renew_in_flight" then
    stats.deniedRenewInFlight = stats.deniedRenewInFlight + 1
  elseif reason == "read_quota" then
    stats.deniedReadQuota = stats.deniedReadQuota + 1
  elseif reason == "write_quota" then
    stats.deniedWriteQuota = stats.deniedWriteQuota + 1
  elseif reason == "deadline" then
    stats.deniedDeadline = stats.deniedDeadline + 1
  elseif reason == "concurrency_limit" then
    stats.deniedConcurrency = stats.deniedConcurrency + 1
  end
  if queued then stats.queued = stats.queued + 1 end
  local retryAt = reason == "cooldown" and self.cooldownUntilSeconds or nowSeconds + retryAfterSeconds
  return nil, {
    allowed = false,
    notDispatched = true,
    reason = reason,
    kind = kind,
    priority = priority,
    queued = queued == true,
    throttled = reason == "cooldown",
    retryAfterSeconds = retryAfterSeconds,
    retryAtSeconds = retryAt,
    generation = self.throttleGeneration,
  }
end

function Methods:acquire(options)
  local opts = type(options) == "table" and options or {}
  local nowSeconds = resolve_now(self, opts.nowSeconds)
  local kind = opts.kind == "read" and "read" or "update"
  local priority = is_finite_number(opts.priority) and opts.priority or governor.PRIORITY.BUSINESS
  local deadline = is_finite_number(opts.deadlineSeconds) and opts.deadlineSeconds or math.huge
  if nowSeconds >= deadline then
    return self:_deny("deadline", nowSeconds, kind, priority, false, 0)
  end
  if nowSeconds < self.cooldownUntilSeconds then
    return self:_deny(
      "cooldown",
      nowSeconds,
      kind,
      priority,
      false,
      self.cooldownUntilSeconds - nowSeconds
    )
  end
  if self.quota then
    local quota, readLimit, writeLimit, reserved, renewalFloor = quota_limits(self, nowSeconds, opts)
    local protected = priority == governor.PRIORITY.RENEWAL and renewalFloor or reserved
    local availableReads = readLimit - protected
    local availableWrites = writeLimit - protected
    local retryAfterSeconds = (quota.windowId + 1) * quota.windowSeconds - nowSeconds
    if quota.readsUsed + 1 > availableReads then
      return self:_deny("read_quota", nowSeconds, kind, priority, true, retryAfterSeconds)
    end
    local writeCost = kind == "update" and 1 or 0
    if (writeCost > 0 or opts.requiresWriteReserve) and quota.writesUsed + writeCost > availableWrites then
      return self:_deny("write_quota", nowSeconds, kind, priority, true, retryAfterSeconds)
    end
  end
  if self.recovering and self.probePending and self.inFlight > 0
    and not is_high_priority(priority) then
    return self:_deny("probe_in_progress", nowSeconds, kind, priority, true, QUEUE_RETRY_AFTER_SECONDS)
  end
  local limit = self:_admission_limit(priority)
  if self.inFlight >= limit then
    return self:_deny("concurrency_limit", nowSeconds, kind, priority, true, QUEUE_RETRY_AFTER_SECONDS)
  end

  self.ticketSeq = self.ticketSeq + 1
  local probe = self.recovering and self.probePending and self.inFlight == 0
  local ticket = {
    id = self.ticketSeq,
    kind = kind,
    priority = priority,
    probe = probe,
    generation = self.throttleGeneration,
  }
  self.activeTickets[ticket.id] = ticket
  self.inFlight = self.inFlight + 1
  self.stats.actualDispatches = self.stats.actualDispatches + 1
  if kind == "read" then
    self.stats.actualReads = self.stats.actualReads + 1
  else
    self.stats.actualUpdates = self.stats.actualUpdates + 1
  end
  if self.quota then
    local quota = self:_ensure_quota_window(nowSeconds)
    quota.peakScenePlayers = math.max(quota.peakScenePlayers, quota.liveScenePlayers)
    quota.readsUsed = quota.readsUsed + 1
    if kind == "update" then quota.writesUsed = quota.writesUsed + 1 end
    local key = opts.renewalAccountKey
    if key then quota.renewalDispatches[key] = (quota.renewalDispatches[key] or 0) + 1 end
  end
  return ticket, {
    allowed = true,
    notDispatched = false,
    queued = false,
    probe = probe,
    generation = ticket.generation,
  }
end

function Methods:_record_new_throttle(ticket, nowSeconds, structuredRetryAfter)
  if self.lastThrottleAtSeconds == nil
    or nowSeconds - self.lastThrottleAtSeconds > BACKOFF_STREAK_RESET_SECONDS then
    self.backoffStreak = 0
  end
  self.throttleGeneration = self.throttleGeneration + 1
  self.backoffStreak = self.backoffStreak + 1
  local delaySeconds
  if structuredRetryAfter then
    delaySeconds = structuredRetryAfter
    self.stats.structuredRetryAfters = self.stats.structuredRetryAfters + 1
  else
    delaySeconds = math.min(
      self.maxBackoffSeconds,
      self.baseBackoffSeconds * (2 ^ math.min(self.backoffStreak - 1, 16))
    )
    if self.throttleWindowSeconds then
      local windowEnd = (math.floor(nowSeconds / self.throttleWindowSeconds) + 1) * self.throttleWindowSeconds
      local untilWindowEnd = windowEnd - nowSeconds
      if untilWindowEnd > delaySeconds then
        delaySeconds = untilWindowEnd
      end
    end
  end
  self.cooldownUntilSeconds = nowSeconds + delaySeconds
  self.lastThrottleAtSeconds = nowSeconds
  self.recovering = true
  self.recoveryLimit = 1
  self.recoverySuccesses = 0
  self.probePending = true
  self.stats.throttleEvents = self.stats.throttleEvents + 1
  return {
    coalesced = false,
    throttled = true,
    generation = self.throttleGeneration,
    deadlineSeconds = self.cooldownUntilSeconds,
    retryAfterSeconds = delaySeconds,
    ticketGeneration = ticket.generation,
  }
end

function Methods:_record_throttle(ticket, nowSeconds, structuredRetryAfter)
  self.stats.dispatchFailures = self.stats.dispatchFailures + 1
  self.stats.rawThrottles = self.stats.rawThrottles + 1
  if ticket.generation < self.throttleGeneration then
    self.stats.coalescedThrottles = self.stats.coalescedThrottles + 1
    if structuredRetryAfter then
      local hintedDeadline = nowSeconds + structuredRetryAfter
      if hintedDeadline > self.cooldownUntilSeconds then
        self.cooldownUntilSeconds = hintedDeadline
        self.stats.retryAfterUpgrades = self.stats.retryAfterUpgrades + 1
      end
    end
    return {
      coalesced = true,
      throttled = true,
      generation = self.throttleGeneration,
      deadlineSeconds = self.cooldownUntilSeconds,
      retryAfterSeconds = math.max(0, self.cooldownUntilSeconds - nowSeconds),
      ticketGeneration = ticket.generation,
    }
  end
  return self:_record_new_throttle(ticket, nowSeconds, structuredRetryAfter)
end

function Methods:_record_success(ticket)
  self.stats.successfulDispatches = self.stats.successfulDispatches + 1
  -- 新代冷却可能由在高优先级保留槽内失败的请求开启；旧代探测的迟到成功不能代它放行。
  if ticket.generation < self.throttleGeneration then
    return
  end
  if ticket.probe and self.probePending then
    self.probePending = false
    self.recoverySuccesses = 0
    self.recoveryLimit = math.min(self.maxInFlight, self.recoveryLimit + 1)
  elseif self.recovering and not self.probePending then
    self.recoverySuccesses = self.recoverySuccesses + 1
    if self.recoverySuccesses >= RECOVERY_SUCCESSES_PER_LEVEL then
      self.recoverySuccesses = 0
      self.recoveryLimit = math.min(self.maxInFlight, self.recoveryLimit + 1)
    end
  end
  if self.recovering and self.probePending == false and self.recoveryLimit >= self.maxInFlight then
    self.recovering = false
  end
end

function Methods:complete(ticket, outcome)
  if type(ticket) ~= "table" or not self.activeTickets[ticket.id] then
    return nil
  end
  self.activeTickets[ticket.id] = nil
  self.inFlight = math.max(0, self.inFlight - 1)
  local result = type(outcome) == "table" and outcome or {}
  local nowSeconds = resolve_now(self, result.nowSeconds)
  local structuredRetryAfter = normalize_retry_after(result.retryAfterSeconds)
  if result.throttled == true then
    return self:_record_throttle(ticket, nowSeconds, structuredRetryAfter)
  end
  if result.ok == true then
    self:_record_success(ticket)
    return {
      coalesced = false,
      throttled = false,
      generation = self.throttleGeneration,
      deadlineSeconds = self.cooldownUntilSeconds,
      retryAfterSeconds = 0,
      ticketGeneration = ticket.generation,
    }
  end
  self.stats.dispatchFailures = self.stats.dispatchFailures + 1
  return {
    coalesced = false,
    throttled = false,
    generation = self.throttleGeneration,
    deadlineSeconds = self.cooldownUntilSeconds,
    retryAfterSeconds = 0,
    ticketGeneration = ticket.generation,
  }
end

function Methods:is_cooling_down(nowSeconds)
  return resolve_now(self, nowSeconds) < self.cooldownUntilSeconds
end

-- 调用方已用同一采样时刻确认未派发时，只记账，不再二次采样或领取票据。
function Methods:record_cooldown_denial(nowSeconds, kind, priority, retryAfterSeconds)
  local _, denied = self:_deny(
    "cooldown",
    nowSeconds,
    kind == "read" and "read" or "update",
    priority,
    false,
    retryAfterSeconds
  )
  return denied
end

-- 同一租约的续租写入或回读仍在途时，调用方已确认本次续租不派发，这里只补记账。
function Methods:record_inflight_denial(nowSeconds, kind, priority, retryAfterSeconds)
  local _, denied = self:_deny(
    "renew_in_flight",
    nowSeconds,
    kind == "read" and "read" or "update",
    priority,
    true,
    retryAfterSeconds
  )
  return denied
end

function Methods:retry_after(nowSeconds)
  local now = resolve_now(self, nowSeconds)
  return math.max(0, self.cooldownUntilSeconds - now)
end

function Methods:snapshot(nowSeconds)
  local now = resolve_now(self, nowSeconds)
  local stats = {}
  for key, value in pairs(self.stats) do stats[key] = value end
  local quotaView = nil
  if self.quota then
    local quota, readLimit, writeLimit, reserved = quota_limits(self, now)
    quotaView = {
      windowSeconds = quota.windowSeconds,
      windowId = quota.windowId,
      readsUsed = quota.readsUsed,
      writesUsed = quota.writesUsed,
      readLimit = readLimit < math.huge and readLimit or nil,
      writeLimit = writeLimit < math.huge and writeLimit or nil,
      reserved = reserved,
      scenePlayerQuota = quota.scenePlayerQuota,
      liveScenePlayers = quota.liveScenePlayers,
      peakScenePlayers = quota.peakScenePlayers,
      activeLeaseCount = active_quota_lease_count(self),
    }
  end
  return {
    inFlight = self.inFlight,
    maxInFlight = self.maxInFlight,
    reservedHighPrioritySlots = self.reservedHighPrioritySlots,
    coolingDown = now < self.cooldownUntilSeconds,
    cooldownUntilSeconds = self.cooldownUntilSeconds,
    retryAfterSeconds = math.max(0, self.cooldownUntilSeconds - now),
    throttleGeneration = self.throttleGeneration,
    backoffStreak = self.backoffStreak,
    throttleWindowSeconds = self.throttleWindowSeconds,
    recovering = self.recovering,
    recoveryLimit = self.recoveryLimit,
    probePending = self.probePending,
    admission = stats,
    quota = quotaView,
  }
end

return governor
