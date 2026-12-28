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
  local storage = bridge.store.storage
  local store = bridge.store
  local update, get = storage.update, storage.get
  local world
  pcall(function() world = engine:GetService("World") end)

  local STAGE_ORDER = {
    "forming", "departure", "firstChoice", "autoAim", "settlement",
    "revival", "leaveSave", "release", "renewal", "other",
  }
  local stats = {
    writes = 0, created = 0, aimWrites = 0, returned = 0, empty = 0,
    writeErrors = 0, writing = 0, lastError = "none",
    releaseAttempts = 0, releaseRetries = 0, releaseFailures = 0,
    explicitReads = 0, updateReads = 0, readbacks = 0, readBudget = 0,
    retries = 0, throttle311 = 0, fixed60sPeakReads = 0, rolling60sPeakReads = 0,
    renewRetries = 0, mutationRetries = 0, acquireRetries = 0, readRetries = 0,
  }
  local metrics = {
    byStage = {},
    fixedBuckets = {},
    eventTimes = {},
    eventHead = 1,
    fixed60sPeakReads = 0,
    rolling60sPeakReads = 0,
  }
  local function sync_stage(stage)
    local record = metrics.byStage[stage]
    stats[stage .. "ExplicitReads"] = record.explicitReads
    stats[stage .. "UpdateReads"] = record.updateReads
    stats[stage .. "Readbacks"] = record.readbacks
    stats[stage .. "Retries"] = record.retries
    stats[stage .. "Throttle311"] = record.throttle311
    stats[stage .. "TotalReads"] = record.totalReads
  end
  for _, stage in ipairs(STAGE_ORDER) do
    metrics.byStage[stage] = {
      explicitReads = 0, updateReads = 0, readbacks = 0, retries = 0, throttle311 = 0, totalReads = 0,
    }
    sync_stage(stage)
  end
  bridge.loadStats = stats
  bridge.loadStageMetrics = metrics

  local frames = {}
  local leaveSaveDepth = 0
  bridge.onLeaveSavePhase = function(active)
    if active then
      leaveSaveDepth = leaveSaveDepth + 1
    else
      leaveSaveDepth = math.max(0, leaveSaveDepth - 1)
    end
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
  local function current_stage()
    local frame = frames[#frames]
    return frame and frame.stage or nil
  end
  local function mentions_311(value)
    local text = tostring(value or "")
    return text:find("%f[%d]311%f[%D]") ~= nil
  end
  local function add_read_event(stage, at)
    local record = metrics.byStage[stage]
    record.totalReads = record.totalReads + 1
    stats.readBudget = stats.readBudget + 1
    local bucket = math.floor(at / 60) * 60
    local fixed = (metrics.fixedBuckets[bucket] or 0) + 1
    metrics.fixedBuckets[bucket] = fixed
    if fixed > stats.fixed60sPeakReads then
      stats.fixed60sPeakReads = fixed
      metrics.fixed60sPeakReads = fixed
    end
    local times = metrics.eventTimes
    times[#times + 1] = at
    local head = metrics.eventHead
    while head <= #times and times[head] <= at - 60 do
      head = head + 1
    end
    metrics.eventHead = head
    local rolling = #times - head + 1
    if rolling > stats.rolling60sPeakReads then
      stats.rolling60sPeakReads = rolling
      metrics.rolling60sPeakReads = rolling
    end
    if head > 512 then
      local kept = {}
      for index = head, #times do
        kept[#kept + 1] = times[index]
      end
      metrics.eventTimes = kept
      metrics.eventHead = 1
    end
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
    sync_stage(stage)
  end
  local function record_update_read(stage, at)
    local record = metrics.byStage[stage]
    record.updateReads = record.updateReads + 1
    stats.updateReads = stats.updateReads + 1
    add_read_event(stage, at)
    sync_stage(stage)
  end
  local function record_retry(stage)
    local record = metrics.byStage[stage]
    record.retries = record.retries + 1
    stats.retries = stats.retries + 1
    sync_stage(stage)
  end
  local function record_311(stage)
    local record = metrics.byStage[stage]
    record.throttle311 = record.throttle311 + 1
    stats.throttle311 = stats.throttle311 + 1
    sync_stage(stage)
  end

  local function with_stage(stage, fn, ...)
    local frame = { stage = stage, failed = false }
    frames[#frames + 1] = frame
    local args = table.pack(...)
    local results = table.pack(pcall(fn, table.unpack(args, 1, args.n)))
    frames[#frames] = nil
    if not results[1] then error(results[2], 0) end
    return table.unpack(results, 2, results.n)
  end
  local function stage_from_options(key, options)
    local readKind = options and options.ReadKind
    if readKind == "acquire_precheck" then return "forming" end
    local retryKey = tostring(options and options.retryKey or key or "")
    if retryKey:find(":release:", 1, true) then return "release" end
    if retryKey:find(":acquire", 1, true) then return "forming" end
    if retryKey:find(":renew", 1, true) then return "renewal" end
    return "other"
  end
  local function mutation_stage(params)
    if leaveSaveDepth > 0 then return "leaveSave" end
    local opType = tostring(params and params.opType or "")
    if opType == "choose_skill" then return "firstChoice" end
    if opType == "auto_aim_permanent_unlock" or opType == "auto_aim_toggle" then return "autoAim" end
    if opType == "test_progress" then return "departure" end
    if opType:sub(1, 5) == "kill_" then return "settlement" end
    if opType:sub(1, 7) == "revive_" or opType == "revival_pause" then return "revival" end
    if opType == "mark_pending_reconcile" or opType == "clear_pending_reconcile"
      or opType == "pending_ownership" or opType == "grant_permanent"
      or opType == "release_final_save" then
      return "forming"
    end
    return "other"
  end

  function storage.get(key, options)
    local opts = type(options) == "table" and options or {}
    local stage = current_stage() or stage_from_options(key, opts)
    local at = now_seconds()
    local kind = opts.ReadKind == "unknown_readback" and "readback" or "explicit"
    record_read(stage, kind, at)
    local ok, value, keyInfo = pcall(get, key, options)
    if not ok then
      if mentions_311(value) then record_311(stage) end
      error(value, 0)
    end
    return value, keyInfo
  end
  bridge.loadStats = stats
  function storage.update(key, transform)
    stats.writes = stats.writes + 1
    local attempt = stats.writes
    stats.writing = stats.writing + 1
    local stage = current_stage() or stage_from_options(key)
    local frame = frames[#frames]
    if frame and frame.failed then
      frame.failed = false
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
    if not ok then
      stats.writeErrors = stats.writeErrors + 1
      stats.lastError = tostring(value):gsub("%s+", "_"):sub(1, 180)
      if mentions_311(value) then record_311(stage) end
      if frame then frame.failed = true end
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

  local released, release = {}, store.release_entry
  if type(release) == "function" then
    function store:release_entry(params, ...)
      local args = table.pack(...)
      local repeated = false
      if type(params) == "table" then
        stats.releaseAttempts = stats.releaseAttempts + 1
        repeated = released[params.entryId] == true
        if repeated then stats.releaseRetries = stats.releaseRetries + 1 end
        released[params.entryId] = true
      end
      local outerFrame = frames[#frames]
      local function invoke() return release(self, params, table.unpack(args, 1, args.n)) end
      local result = outerFrame and invoke() or with_stage("release", invoke)
      if result and result.ok == false then stats.releaseFailures = stats.releaseFailures + 1 end
      if repeated and not outerFrame then record_retry("release") end
      return result
    end
  end

  local function wrap_failed_method(name, stageFor, keyFor, counterField)
    local original = store[name]
    if type(original) ~= "function" then return end
    local failed = {}
    store[name] = function(self, ...)
      local args = table.pack(...)
      local stage = stageFor(args)
      local key = keyFor(args)
      local repeated = key ~= nil and failed[key] == true
      local results = table.pack(with_stage(stage, function()
        return original(self, table.unpack(args, 1, args.n))
      end))
      if repeated then
        stats[counterField] = stats[counterField] + 1
        record_retry(stage)
      end
      local first = results[1]
      if key ~= nil then
        failed[key] = (first == nil or first.ok ~= true) and true or nil
      end
      return table.unpack(results, 1, results.n)
    end
  end

  wrap_failed_method(
    "acquire_entry",
    function() return "forming" end,
    function(args)
      local params = args[1]
      if type(params) ~= "table" then return nil end
      return table.concat({
        tostring(params.accountKey or ""), tostring(params.entryId or ""), tostring(params.ownerId or ""),
      }, ":")
    end,
    "acquireRetries"
  )
  wrap_failed_method(
    "renew_lease",
    function() return "renewal" end,
    function(args)
      if args[1] == nil then return nil end
      return tostring(args[1]) .. ":" .. tostring(args[2] or "")
    end,
    "renewRetries"
  )
  wrap_failed_method(
    "apply_account_mutation",
    function(args) return mutation_stage(args[1]) end,
    function(args)
      local params = args[1]
      if type(params) ~= "table" then return nil end
      if params.opId == nil and params.opType == nil then return nil end
      return table.concat({
        tostring(params.accountKey or ""), tostring(params.entryId or ""),
        tostring(params.opId or params.opType or ""),
      }, ":")
    end,
    "mutationRetries"
  )
  wrap_failed_method(
    "read_account_profile",
    function() return "settlement" end,
    function(args)
      local params = args[1]
      if type(params) ~= "table" or params.accountKey == nil then return nil end
      return tostring(params.accountKey) .. ":" .. tostring(params.actorKind or "player")
    end,
    "readRetries"
  )

  local runLeaveSave = store.run_leave_save_task
  if type(runLeaveSave) == "function" then
    store.run_leave_save_task = function(self, taskKey, nowSeconds, writeFailure, retry, options)
      local task = self.pendingSaveTasks and self.pendingSaveTasks[taskKey]
      local stage = (task and task.finalMutator ~= nil and writeFailure == nil) and "leaveSave" or "release"
      return with_stage(stage, function()
        return runLeaveSave(self, taskKey, nowSeconds, writeFailure, retry, options)
      end)
    end
  end
end
