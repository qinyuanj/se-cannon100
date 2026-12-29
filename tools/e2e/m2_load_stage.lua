-- 仅内嵌到 Studio 临时入口，首笔建档即写入通过正式选卡生成的成长状态。
local function full_growth()
  local growth = require("common.domain.growth")
  local function first(low) return low end
  local xp = growth.level_info(growth.MAX_LEVEL).totalXp
  local value = assert(growth.grant_xp(growth.new(), xp * 4, first).growth)
  while growth.pending_count(value) > 0 do
    value = assert(growth.choose(value, value.choices[1], first).growth)
  end
  assert(growth.hull_tier(value.skills, value.level) == 7)
  return value
end

return function(engine, bridge, full, persistent)
  local run = engine:GetService("RunService")
  assert(run:IsStudio() and run:IsServer() and bridge.isolation.testScope:match("^m1_contest_load%w+$"))
  if persistent then
    assert(bridge.store.persistent, "持久隔离档不可用")
  elseif bridge.store.persistent then
    bridge.store = require("server.rules.profile_store").new({ isolation = bridge.isolation })
  end
  local seed = full and full_growth()
  local schema = require("server.rules.profile_schema")
  local profileStore = require("server.rules.profile_store")
  local storage = bridge.store.storage
  local store = bridge.store
  local update, get = storage.update, storage.get
  local world
  pcall(function() world = engine:GetService("World") end)

  local governorRules = require("server.rules.datastore_governor")
  local READ_WINDOW_SECONDS = governorRules.DEFAULT_THROTTLE_WINDOW_SECONDS
  local SINGLE_CLIENT_READ_LIMIT = governorRules.scene_quota(1)
  local STAGE_ORDER = {
    "forming", "departure", "firstChoice", "autoAim", "settlement",
    "revival", "leaveSave", "release", "renewal", "other",
  }
  local stats = {
    writes = 0, created = 0, aimWrites = 0, returned = 0, empty = 0,
    writeErrors = 0, writing = 0, lastError = "none",
    releaseAttempts = 0, releaseRetries = 0, releaseFailures = 0,
    explicitReads = 0, updateReads = 0, readbacks = 0, readBudget = 0,
    retries = 0, throttle311 = 0, throttle312 = 0, fixed60sPeakReads = 0, rolling60sPeakReads = 0,
    renewRetries = 0, mutationRetries = 0, acquireRetries = 0, readRetries = 0,
  }
  local function new_window()
    return { fixedBuckets = {}, eventTimes = {}, eventHead = 1, totalReads = 0,
      fixed60sPeakReads = 0, rolling60sPeakReads = 0 }
  end
  local metrics = new_window()
  local updateWindow = new_window()
  metrics.byStage = {}
  local stageWindows = {}
  local periods = { coldStart = new_window(), steady = new_window(), cleanup = new_window() }
  local currentPeriod = periods.coldStart
  local requestByThread = {}
  for _, stage in ipairs(STAGE_ORDER) do
    metrics.byStage[stage] = {
      explicitReads = 0, updateReads = 0, readbacks = 0, retries = 0, throttle311 = 0, throttle312 = 0, totalReads = 0,
      fixed60sPeakReads = 0, rolling60sPeakReads = 0,
    }
    stageWindows[stage] = new_window()
  end
  bridge.loadStats = stats
  bridge.loadStageMetrics = metrics

  function bridge.setLoadReadPhase(phase)
    currentPeriod = assert(periods[phase], "未知读预算阶段")
  end

  local function window_budget(window)
    local limit = SINGLE_CLIENT_READ_LIMIT
    return {
      totalReads = window.totalReads, fixed60sPeakReads = window.fixed60sPeakReads,
      rolling60sPeakReads = window.rolling60sPeakReads, fixedRemaining = limit - window.fixed60sPeakReads,
      rollingRemaining = limit - window.rolling60sPeakReads,
      withinLimit = window.fixed60sPeakReads <= limit and window.rolling60sPeakReads <= limit,
    }
  end

  local function now_seconds()
    if type(store.nowClock) == "function" then
      local ok, value = pcall(store.nowClock)
      if ok and type(value) == "number" and value == value then return value end
    end
    if world and type(world.GetServerTime) == "function" then
      local ok, value = pcall(world.GetServerTime, world)
      if ok and type(value) == "number" and value == value then return value end
    end
    return 0
  end

  function bridge.readLoadStats()
    local budget = window_budget(metrics)
    budget.clients, budget.limit, budget.windowSeconds = 1, SINGLE_CLIENT_READ_LIMIT, READ_WINDOW_SECONDS
    local governor = store.governor
    local snapshot = type(governor) == "table" and type(governor.snapshot) == "function"
      and governor:snapshot(now_seconds()) or {}
    local admission = type(snapshot.admission) == "table" and snapshot.admission or {}
    local dispatches = {
      actual = admission.actualDispatches or 0,
      reads = admission.actualReads or 0,
      updates = admission.actualUpdates or 0,
      succeeded = admission.successfulDispatches or 0,
      failed = admission.dispatchFailures or 0,
    }
    local admissionStats = {
      notDispatched = admission.notDispatched or 0,
      queued = admission.queued or 0,
      deniedCooldown = admission.deniedCooldown or 0,
      deniedDeadline = admission.deniedDeadline or 0,
      deniedConcurrency = admission.deniedConcurrency or 0,
      deniedProbeInProgress = admission.deniedProbeInProgress or 0,
      deniedRenewInFlight = admission.deniedRenewInFlight or 0,
      deniedReadQuota = admission.deniedReadQuota or 0,
      deniedWriteQuota = admission.deniedWriteQuota or 0,
    }
    stats.dispatches = dispatches.actual
    stats.readDispatches = dispatches.reads
    stats.updateDispatches = dispatches.updates
    stats.dispatchFailures = dispatches.failed
    stats.notDispatched = admissionStats.notDispatched
    stats.queued = admissionStats.queued
    stats.deniedCooldown = admissionStats.deniedCooldown
    stats.deniedDeadline = admissionStats.deniedDeadline
    stats.deniedConcurrency = admissionStats.deniedConcurrency
    stats.deniedProbeInProgress = admissionStats.deniedProbeInProgress
    stats.deniedRenewInFlight = admissionStats.deniedRenewInFlight
    stats.deniedReadQuota = admissionStats.deniedReadQuota
    stats.deniedWriteQuota = admissionStats.deniedWriteQuota
    local unknown = {
      readbacks = stats.readbacks,
      unresolvedSaves = #store:list_unresolved_saves(),
      pendingSaveTasks = #store:list_pending_save_tasks(),
    }
    return {
      budget = budget,
      periods = {
        coldStart = window_budget(periods.coldStart),
        steady = window_budget(periods.steady),
        cleanup = window_budget(periods.cleanup),
      },
      dispatches = dispatches,
      admission = admissionStats,
      notDispatched = admissionStats.notDispatched,
      queued = admissionStats.queued,
      unknown = unknown,
      unknownReadbacks = stats.readbacks,
      explicitReads = stats.explicitReads, updateReads = stats.updateReads,
      readbacks = stats.readbacks, totalReads = stats.readBudget,
      retries = stats.retries, throttle311 = stats.throttle311, throttle312 = stats.throttle312,
      fixed60sPeakUpdates = updateWindow.fixed60sPeakReads,
      rolling60sPeakUpdates = updateWindow.rolling60sPeakReads,
      fixed60sPeakReads = stats.fixed60sPeakReads, rolling60sPeakReads = stats.rolling60sPeakReads,
      byStage = schema.deep_copy(metrics.byStage),
      quota = snapshot.quota,
    }
  end

  local function request_context()
    return requestByThread[coroutine.running()]
  end

  local function error_text(value)
    if type(value) == "table" then
      for _, key in ipairs({ "message", "Message", "error", "Error" }) do
        if type(value[key]) == "string" and #value[key] > 0 then return value[key] end
      end
    end
    return tostring(value)
  end
  local function track_window(window, at)
    window.totalReads = window.totalReads + 1
    local bucket = math.floor(at / READ_WINDOW_SECONDS)
    local fixed = (window.fixedBuckets[bucket] or 0) + 1
    window.fixedBuckets[bucket] = fixed
    window.fixed60sPeakReads = math.max(window.fixed60sPeakReads, fixed)
    local times, head = window.eventTimes, window.eventHead
    times[#times + 1] = at
    while head <= #times and times[head] <= at - READ_WINDOW_SECONDS do head = head + 1 end
    window.eventHead = head
    window.rolling60sPeakReads = math.max(window.rolling60sPeakReads, #times - head + 1)
    if head > 512 then
      window.eventTimes = table.move(times, head, #times, 1, {})
      window.eventHead = 1
    end
  end

  local function add_read_event(stage, at)
    local record, window = metrics.byStage[stage], stageWindows[stage]
    record.totalReads = record.totalReads + 1
    stats.readBudget = stats.readBudget + 1
    track_window(metrics, at)
    track_window(window, at)
    track_window(currentPeriod, at)
    stats.fixed60sPeakReads, stats.rolling60sPeakReads = metrics.fixed60sPeakReads, metrics.rolling60sPeakReads
    record.fixed60sPeakReads, record.rolling60sPeakReads = window.fixed60sPeakReads, window.rolling60sPeakReads
  end
  local function record_read(stage, kind, at)
    local record = metrics.byStage[stage]
    if kind == "readback" then
      record.readbacks = record.readbacks + 1
      stats.readbacks = stats.readbacks + 1
    else
      record.explicitReads = record.explicitReads + 1
      stats.explicitReads = stats.explicitReads + 1
    end
    add_read_event(stage, at)
  end
  local function record_update_read(stage, at)
    track_window(updateWindow, at)
    local record = metrics.byStage[stage]
    record.updateReads = record.updateReads + 1
    stats.updateReads = stats.updateReads + 1
    add_read_event(stage, at)
  end
  local function record_retry(stage)
    local record = metrics.byStage[stage]
    record.retries = record.retries + 1
    stats.retries = stats.retries + 1
  end
  local function record_throttle(stage, value)
    local ok, classified = pcall(profileStore.classify_datastore_error, value)
    if not ok or type(classified) ~= "table" then return end
    if classified.code ~= 311 and classified.code ~= 312 then return end
    local field = "throttle" .. classified.code
    local record = metrics.byStage[stage]
    record[field] = record[field] + 1
    stats[field] = stats[field] + 1
  end

  local function try_with_frame(frame, fn, ...)
    local thread = coroutine.running()
    local previous = requestByThread[thread]
    requestByThread[thread] = frame
    local results = table.pack(pcall(fn, ...))
    requestByThread[thread] = previous
    return table.unpack(results, 1, results.n)
  end

  local function try_with_stage(stage, fn, ...)
    return try_with_frame({ stage = stage }, fn, ...)
  end

  bridge.tryLeaveSave = function(fn, ...)
    return try_with_stage("leaveSave", fn, ...)
  end

  local function mutation_stage(params)
    local frame = request_context()
    if frame and frame.stage == "leaveSave" then return frame.stage end
    local opType = tostring(params and params.opType or "")
    if opType == "choose_skill" then return "firstChoice" end
    if opType == "auto_aim_permanent_unlock" or opType == "auto_aim_toggle" then return "autoAim" end
    if opType == "test_progress" or opType == "island_route_complete" then return "departure" end
    if opType:sub(1, 5) == "kill_" then return "settlement" end
    if opType:sub(1, 7) == "revive_" or opType == "revival_pause" then return "revival" end
    if opType == "release_final_save" then return "leaveSave" end
    if opType == "mark_pending_reconcile" or opType == "clear_pending_reconcile"
      or opType == "pending_ownership" or opType == "grant_permanent" then
      return "forming"
    end
    return "other"
  end

  function storage.get(key, options)
    local opts = type(options) == "table" and options or {}
    local frame = request_context()
    local stage = frame and frame.stage or "other"
    local at = now_seconds()
    local kind = opts.ReadKind == "unknown_readback" and "readback" or "explicit"
    record_read(stage, kind, at)
    local prior = frame and frame.retryState and frame.requestKey
      and frame.retryState[frame.requestKey] or nil
    if prior == "read" then
      stats[frame.counterField] = stats[frame.counterField] + 1
      record_retry(stage)
    end
    local ok, value, keyInfo = pcall(get, key, options)
    if frame and frame.retryState and frame.requestKey then
      local current = frame.retryState[frame.requestKey]
      local failedSeq = frame.failedBy and frame.failedBy[frame.requestKey]
      local resolvedSeq = frame.resolvedBy and frame.resolvedBy[frame.requestKey]
      local staleCompletion = frame.callSeq ~= nil
        and ((failedSeq ~= nil and failedSeq > frame.callSeq)
          or (resolvedSeq ~= nil and resolvedSeq > frame.callSeq))
      if not ok then
        -- 写入失败后的核对读不替代原 Update；核对失败也不得抹掉写入待核对状态。
        if not staleCompletion then
          if current ~= "update" then frame.retryState[frame.requestKey] = "read" end
          if frame.failedBy then frame.failedBy[frame.requestKey] = frame.callSeq end
        end
      elseif not staleCompletion and current ~= "update" then
        if current == "read" then
          frame.retryState[frame.requestKey] = nil
          if frame.failedBy then frame.failedBy[frame.requestKey] = nil end
        end
        if frame.resolvedBy then frame.resolvedBy[frame.requestKey] = frame.callSeq end
      end
    end
    if not ok then
      record_throttle(stage, value)
      error(value, 0)
    end
    return value, keyInfo
  end
  function storage.update(key, transform)
    stats.writes = stats.writes + 1
    local attempt = stats.writes
    stats.writing = stats.writing + 1
    local frame = request_context()
    local stage = frame and frame.stage or "other"
    local prior = frame and frame.retryState and frame.requestKey
      and frame.retryState[frame.requestKey] or nil
    if prior == "update" then
      stats[frame.counterField] = stats[frame.counterField] + 1
      record_retry(stage)
    end
    record_update_read(stage, now_seconds())
    local created, unlocked
    local ok, value, keyInfo = pcall(update, key, function(current, info)
      local draft = transform(current, info)
      created = current == nil and draft ~= nil
      unlocked = current and draft and not current.entitlements.autoAimOwned and draft.entitlements.autoAimOwned
      if created and seed then
        draft.growth = schema.deep_copy(seed)
        local safeRevives = 20
        draft.reviveCounts.revive_safe = safeRevives
        draft.entitlements.creditedCounts.revive_safe = safeRevives
        draft.entitlements.packs.starter_pack = { shown = true, purchased = false, granted = false }
      end
      return draft
    end)
    stats.writing = stats.writing - 1
    if frame and frame.retryState and frame.requestKey then
      local failedSeq = frame.failedBy and frame.failedBy[frame.requestKey]
      local resolvedSeq = frame.resolvedBy and frame.resolvedBy[frame.requestKey]
      local staleCompletion = frame.callSeq ~= nil
        and ((failedSeq ~= nil and failedSeq > frame.callSeq)
          or (resolvedSeq ~= nil and resolvedSeq > frame.callSeq))
      if ok and value ~= nil then
        if not staleCompletion then
          frame.retryState[frame.requestKey] = nil
          if frame.failedBy then frame.failedBy[frame.requestKey] = nil end
          if frame.resolvedBy then frame.resolvedBy[frame.requestKey] = frame.callSeq end
        end
      elseif not staleCompletion then
        -- 空回包也被存储层视为结果未知，后续真实派发属于重试。
        frame.retryState[frame.requestKey] = "update"
        if frame.failedBy then frame.failedBy[frame.requestKey] = frame.callSeq end
      end
    end
    if not ok then
      stats.writeErrors = stats.writeErrors + 1
      stats.lastError = error_text(value):gsub("%s+", "_"):sub(1, 180)
      record_throttle(stage, value)
      print("M2_LOAD_WRITE error=" .. stats.lastError .. " attempt=" .. attempt)
      error(value, 0)
    elseif value == nil then
      stats.empty = stats.empty + 1
    else
      stats.returned = stats.returned + 1
      if created then stats.created = stats.created + 1 end
      if unlocked then stats.aimWrites = stats.aimWrites + 1 end
    end
    return value, keyInfo
  end

  local function wrap_failed_method(name, stageFor, keyFor, counterField)
    local original = store[name]
    if type(original) ~= "function" then return end
    local failed = {}
    local failedBy = {}
    local resolvedBy = {}
    local active = {}
    local callSeq = 0
    store[name] = function(self, ...)
      callSeq = callSeq + 1
      local seq = callSeq
      local args = table.pack(...)
      local stage = stageFor(args)
      local key = keyFor(args)
      if key ~= nil then active[key] = (active[key] or 0) + 1 end
      if name == "release_entry" then stats.releaseAttempts = stats.releaseAttempts + 1 end
      local frame = {
        stage = stage, retryState = failed, failedBy = failedBy, resolvedBy = resolvedBy,
        requestKey = key, counterField = counterField, callSeq = seq,
      }
      local results = table.pack(try_with_frame(frame, original, self, ...))
      local function leave()
        if key == nil then return end
        active[key] = active[key] - 1
        if active[key] == 0 then
          active[key] = nil
          resolvedBy[key] = nil
        end
      end
      if not results[1] then
        leave()
        error(results[2], 0)
      end
      local first = results[2]
      local unsuccessful = type(first) ~= "table" or first.ok ~= true
      local confirmedByReadback = type(first) == "table"
        and (first.recoveredFromUnknown == true or first.recoveredCommittedOp == true)
      local explicitlyCancelled = type(first) == "table"
        and first.status == schema.COMMIT_STATUS.CANCELLED
        and first.reason == schema.CANCEL_REASON.ABORTED_BY_MUTATOR
        and first.notDispatched ~= true
      -- 较早调用迟到返回时不得清掉之后已登记的新失败，只有本次或更早代的失败才随之结算。
      local newerFailure = key ~= nil and failedBy[key] ~= nil and failedBy[key] > seq
      local olderThanSuccess = key ~= nil and resolvedBy[key] ~= nil and resolvedBy[key] > seq
      if key and not newerFailure and not olderThanSuccess
        and (not unsuccessful or confirmedByReadback or explicitlyCancelled) then
        failed[key] = nil
        failedBy[key] = nil
        resolvedBy[key] = seq
      end
      leave()
      if name == "release_entry" and unsuccessful then stats.releaseFailures = stats.releaseFailures + 1 end
      return table.unpack(results, 2, results.n)
    end
  end

  local function account_request_key(args, requestId)
    local params = args[1]
    if type(params) ~= "table" or not params.accountKey or not requestId then return nil end
    return table.concat({ params.accountKey, params.entryId or params.actorKind or "", requestId }, "\0")
  end

  wrap_failed_method("acquire_entry", function() return "forming" end, function(args)
    return account_request_key(args, args[1] and args[1].ownerId)
  end, "acquireRetries")
  wrap_failed_method("renew_lease", function() return "renewal" end, function(args)
    if args[1] and args[2] then return args[1] .. "\0" .. args[2] end
  end, "renewRetries")
  wrap_failed_method("apply_account_mutation", function(args) return mutation_stage(args[1]) end, function(args)
    return account_request_key(args, args[1] and args[1].opId)
  end, "mutationRetries")
  wrap_failed_method("read_account_profile", function(args)
    local stage = args[1] and args[1].stage
    return metrics.byStage[stage] and stage or "other"
  end, function(args)
    return account_request_key(args, args[1] and args[1].requestId)
  end, "readRetries")
  wrap_failed_method("release_entry", function(args)
    return args[1] and args[1].finalMutator and "leaveSave" or "release"
  end, function(args)
    return account_request_key(args, args[1] and (args[1].opId or args[1].entryId))
  end, "releaseRetries")
end
