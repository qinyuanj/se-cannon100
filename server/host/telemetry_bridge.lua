-- M4-B1 观测薄桥接层：连接 LogService.MessageOut 与 AnalyticsService，聚合、重入防护与埋点守卫委托 telemetry_guard。
local telemetry_guard = require("server.rules.telemetry_guard")
local local_bot = require("server.rules.local_bot")
local constants = require("common.core.constants")

local telemetry_bridge = {}

telemetry_bridge.MESSAGE_TYPES = telemetry_guard.MESSAGE_TYPES
telemetry_bridge.EVENTS = telemetry_guard.EVENTS

local BridgeMethods = {}
BridgeMethods.__index = BridgeMethods

local function resolve_service(gameObject, name)
  if gameObject == nil then
    return nil
  end
  local ok, service = pcall(function()
    return gameObject:GetService(name)
  end)
  if ok then
    return service
  end
  return nil
end

local function disconnect_connection(connection)
  if connection ~= nil and type(connection.Disconnect) == "function" then
    pcall(function()
      connection:Disconnect()
    end)
  end
end

function telemetry_bridge.new(config)
  local cfg = type(config) == "table" and config or {}
  local gameObject = cfg.game
  if gameObject == nil then
    gameObject = game
  end
  local logService = cfg.logService
  if logService == nil then
    logService = resolve_service(gameObject, "LogService")
  end
  local analyticsService = cfg.analyticsService
  if analyticsService == nil then
    analyticsService = resolve_service(gameObject, "AnalyticsService")
  end

  local state = {
    logService = logService,
    analyticsService = analyticsService,
    EVENTS = telemetry_guard.EVENTS,
    disposed = false,
    connection = nil,
    connectionErrorCount = 0,
    lastConnectionError = nil,
    now = cfg.now,
    firstSpawnByEntry = {},
    firstCombatByEntry = {},
    pendingEvents = {},
    dedupKeys = {},
    dedupKeysByAccount = {},
    queueStats = {
      queuedTotal = 0,
      queuedPlayerEvents = 0,
      queuedEconomyEvents = 0,
      flushedTotal = 0,
      skippedDuplicate = 0,
      skippedUnconfirmed = 0,
      skippedLocalBot = 0,
      skippedProductionAi = 0,
      skippedSimulated = 0,
      skippedInvalid = 0,
      flushErrorCount = 0,
    },
  }
  state.aggregator = telemetry_guard.new_log_aggregator({
    capturedTypes = cfg.capturedTypes,
    buildTag = cfg.buildTag,
    runId = cfg.runId,
    scene = cfg.scene,
    operationId = cfg.operationId,
    signatureResolver = cfg.signatureResolver,
    onAggregate = cfg.onAggregate,
  })
  state.analyticsGuard = telemetry_guard.new_analytics_guard({
    analytics = analyticsService,
  })
  setmetatable(state, BridgeMethods)
  state:_connect_log_service()
  return state
end

function BridgeMethods:_now_seconds()
  if type(self.now) ~= "function" then
    return nil
  end
  local ok, value = pcall(self.now)
  if ok and type(value) == "number" and value == value then
    return value
  end
  return nil
end

function BridgeMethods:_connect_log_service()
  if self.disposed then
    return false
  end
  local logService = self.logService
  if logService == nil then
    self.connectionErrorCount = self.connectionErrorCount + 1
    self.lastConnectionError = "log_service_unavailable"
    return false
  end
  local messageOut = logService.MessageOut
  if messageOut == nil or type(messageOut.Connect) ~= "function" then
    self.connectionErrorCount = self.connectionErrorCount + 1
    self.lastConnectionError = "message_out_unavailable"
    return false
  end
  local okConnect, connection = pcall(function()
    return messageOut:Connect(function(message, messageType)
      if self.disposed then
        return
      end
      local okHandle, err = pcall(function()
        self.aggregator:on_message_out(message, messageType, nil, self:_now_seconds())
      end)
      if not okHandle then
        self.connectionErrorCount = self.connectionErrorCount + 1
        self.lastConnectionError = tostring(err)
      end
    end)
  end)
  if not okConnect or connection == nil then
    self.connectionErrorCount = self.connectionErrorCount + 1
    self.lastConnectionError = okConnect and "connect_returned_nil" or tostring(connection)
    return false
  end
  self.connection = connection
  return true
end

function BridgeMethods:get_log_snapshot()
  return self.aggregator:snapshot()
end

function BridgeMethods:flush_logs()
  return self.aggregator:flush()
end

function BridgeMethods:get_log_stats()
  local stats = self.aggregator:get_stats()
  stats.connectionErrorCount = self.connectionErrorCount
  stats.lastConnectionError = self.lastConnectionError
  return stats
end

function BridgeMethods:log_custom_event(params)
  return self.analyticsGuard:log_custom_event(params)
end

function BridgeMethods:log_economy_event(params)
  return self.analyticsGuard:log_economy_event(params)
end

function BridgeMethods:_safe_custom_event(params)
  local ok, result = pcall(function()
    return self.analyticsGuard:log_custom_event(params)
  end)
  if not ok then
    return { ok = false, sent = false, blocked = false, reason = "guard_error", error = tostring(result) }
  end
  return result
end

function BridgeMethods:_safe_economy_event(params)
  local ok, result = pcall(function()
    return self.analyticsGuard:log_economy_event(params)
  end)
  if not ok then
    return { ok = false, sent = false, blocked = false, reason = "guard_error", error = tostring(result) }
  end
  return result
end

local function event_fields(session)
  local info = type(session) == "table" and session or {}
  return {
    CustomField01 = tostring(info.entryId or "unknown"),
    CustomField02 = tostring(info.actorKind or "player"),
    CustomField03 = tostring(info.recoveryStatus or "unknown"),
  }
end

function BridgeMethods:record_player_event(eventName, player, session)
  local info = type(session) == "table" and session or {}
  local actorKind = info.actorKind or "player"
  if actorKind == constants.ACTOR_KINDS.PRODUCTION_AI then
    return self:_skip_event("production_ai", eventName)
  end
  return self:_safe_custom_event({
    player = player,
    eventName = eventName,
    value = 1,
    actorKind = actorKind,
    accountKey = info.accountKey,
    isLocalBot = actorKind ~= "player" or nil,
    customData = event_fields(info),
  })
end

function BridgeMethods:record_first_spawn(player, session)
  local info = type(session) == "table" and session or {}
  local key = tostring(info.accountKey or "") .. ":" .. tostring(info.entryId or "")
  if self.firstSpawnByEntry[key] then
    return { ok = true, skipped = true, reason = "duplicate" }
  end
  self.firstSpawnByEntry[key] = true
  return self:record_player_event(self.EVENTS.FIRST_SPAWN, player, session)
end

function BridgeMethods:record_first_combat(player, session)
  local info = type(session) == "table" and session or {}
  local key = tostring(info.accountKey or "") .. ":" .. tostring(info.entryId or "")
  if self.firstCombatByEntry[key] then
    return { ok = true, skipped = true, reason = "duplicate" }
  end
  self.firstCombatByEntry[key] = true
  return self:record_player_event(self.EVENTS.FIRST_COMBAT, player, session)
end

function BridgeMethods:record_revive(player, session)
  return self:record_player_event(self.EVENTS.REVIVE, player, session)
end

function BridgeMethods:record_confirmed_economy(player, params)
  local input = type(params) == "table" and params or {}
  local session = input.session
  local actorKind = (session and session.actorKind) or input.actorKind or "player"
  if actorKind == constants.ACTOR_KINDS.PRODUCTION_AI
    or (session and session.actorKind == constants.ACTOR_KINDS.PRODUCTION_AI) then
    return self:_skip_event("production_ai", "economy_event")
  end
  return self:_safe_economy_event({
    player = player,
    confirmed = input.confirmed == true,
    flowType = input.flowType,
    currencyType = input.currencyType,
    amount = input.amount,
    endingBalance = input.endingBalance,
    transactionType = input.transactionType,
    itemSku = input.itemSku,
    actorKind = actorKind,
    accountKey = (session and session.accountKey) or input.accountKey,
    isLocalBot = actorKind ~= "player" or input.isLocalBot == true or nil,
    isSimulated = input.isSimulated == true or nil,
    providerKind = input.providerKind,
    customData = {
      CustomField01 = tostring((session and session.entryId) or input.entryId or "unknown"),
      CustomField02 = tostring(input.currencyType or "unknown"),
      CustomField03 = tostring(input.transactionType or "unknown"),
    },
  })
end

function BridgeMethods:get_analytics_stats()
  return self.analyticsGuard:get_stats()
end

local function has_bot_prefix(value)
  if type(value) ~= "string" or #value == 0 then
    return false
  end
  return value:sub(1, #local_bot.BOT_ACCOUNT_PREFIX):lower() == local_bot.BOT_ACCOUNT_PREFIX:lower()
end

local function is_simulated_source(value)
  if type(value) ~= "string" then
    return false
  end
  local lower = value:lower()
  return lower:find("simulated", 1, true) ~= nil
    or lower:find("mock", 1, true) ~= nil
    or lower:find("test", 1, true) ~= nil
end

local function classify_actor(player, session, extra)
  local info = type(session) == "table" and session or {}
  local payload = type(extra) == "table" and extra or {}
  if info.actorKind == constants.ACTOR_KINDS.PRODUCTION_AI
    or payload.actorKind == constants.ACTOR_KINDS.PRODUCTION_AI then
    return "production_ai"
  end
  if player == nil then
    return "missing_real_player"
  end
  if payload.isLocalBot == true or payload.actorKind ~= nil and payload.actorKind ~= "player" then
    return "local_bot"
  end
  if info.actorKind ~= nil and info.actorKind ~= "player" then
    return "local_bot"
  end
  if has_bot_prefix(info.accountKey) or has_bot_prefix(payload.accountKey) or has_bot_prefix(payload.userId)
    or has_bot_prefix(payload.UserId) then
    return "local_bot"
  end
  if type(player) == "table" or type(player) == "userdata" then
    local okActor, actor = pcall(function() return player.actorKind end)
    if okActor and actor ~= nil and actor ~= "player" then
      return "local_bot"
    end
    local okBot, isBot = pcall(function() return player.isLocalBot end)
    if okBot and isBot == true then
      return "local_bot"
    end
    for _, field in ipairs({ "UserId", "accountKey" }) do
      local ok, value = pcall(function() return player[field] end)
      if ok and has_bot_prefix(value) then
        return "local_bot"
      end
    end
  end
  if payload.isSimulated == true or payload.providerKind == local_bot.PROVIDER_KIND then
    return "simulated"
  end
  if is_simulated_source(payload.providerKind) or is_simulated_source(payload.source)
    or is_simulated_source(payload.deliverySource) then
    return "simulated"
  end
  return nil
end

local function sanitize_identifier(value, fallback)
  if type(value) == "string" and telemetry_guard.validate_identifier(value) then
    return value
  end
  if type(value) == "number" then
    value = tostring(value)
  end
  if type(value) ~= "string" or #value == 0 then
    return fallback
  end
  local cleaned = value:gsub("[^A-Za-z0-9_]", "_")
  if #cleaned > telemetry_guard.MAX_IDENTIFIER_LENGTH then
    cleaned = cleaned:sub(1, telemetry_guard.MAX_IDENTIFIER_LENGTH)
  end
  if cleaned == "" or not telemetry_guard.validate_identifier(cleaned) then
    return fallback
  end
  return cleaned
end

local function finite_number(value)
  return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function safe_item_sku(value)
  if value == nil then
    return nil
  end
  local text = tostring(value)
  if #text < 1 or #text > telemetry_guard.MAX_IDENTIFIER_LENGTH then
    return nil
  end
  if text:find('[,"\r\n]') ~= nil then
    return nil
  end
  return text
end

local function event_dedup_key(eventName, session)
  if eventName ~= telemetry_guard.EVENTS.ENTRY and eventName ~= telemetry_guard.EVENTS.FIRST_SPAWN
    and eventName ~= telemetry_guard.EVENTS.FIRST_COMBAT then
    return nil
  end
  local info = type(session) == "table" and session or {}
  if not info.accountKey or not info.entryId then
    return nil
  end
  return tostring(eventName) .. ":" .. tostring(info.accountKey) .. ":" .. tostring(info.entryId)
end

function BridgeMethods:_skip_event(reason, detail)
  local stats = self.queueStats
  if reason == "duplicate" then
    stats.skippedDuplicate = stats.skippedDuplicate + 1
  elseif reason == "unconfirmed" then
    stats.skippedUnconfirmed = stats.skippedUnconfirmed + 1
  elseif reason == "local_bot" then
    stats.skippedLocalBot = stats.skippedLocalBot + 1
  elseif reason == "production_ai" then
    stats.skippedProductionAi = stats.skippedProductionAi + 1
  elseif reason == "simulated" then
    stats.skippedSimulated = stats.skippedSimulated + 1
  else
    stats.skippedInvalid = stats.skippedInvalid + 1
  end
  return { ok = true, queued = false, blocked = true, reason = reason, detail = detail }
end

function BridgeMethods:enqueue_player_event(eventName, player, session)
  if self.disposed then
    return { ok = false, queued = false, reason = "disposed" }
  end
  if type(eventName) ~= "string" or eventName == "" then
    return self:_skip_event("invalid", "event_name")
  end
  local info = type(session) == "table" and session or {}
  local blocked = classify_actor(player, info, info)
  if blocked ~= nil then
    return self:_skip_event(blocked, eventName)
  end
  local dedup = event_dedup_key(eventName, info)
  if dedup ~= nil then
    if self.dedupKeys[dedup] then
      return self:_skip_event("duplicate", eventName)
    end
    self.dedupKeys[dedup] = true
    local account = tostring(info.accountKey)
    local keys = self.dedupKeysByAccount[account]
    if keys == nil then
      keys = {}
      self.dedupKeysByAccount[account] = keys
    end
    keys[dedup] = true
  end
  local event = {
    kind = "custom",
    eventName = eventName,
    player = player,
    params = {
      player = player,
      eventName = eventName,
      value = 1,
      actorKind = info.actorKind or "player",
      accountKey = info.accountKey,
      isLocalBot = false,
      customData = event_fields(info),
    },
  }
  self.pendingEvents[#self.pendingEvents + 1] = event
  self.queueStats.queuedTotal = self.queueStats.queuedTotal + 1
  self.queueStats.queuedPlayerEvents = self.queueStats.queuedPlayerEvents + 1
  return { ok = true, queued = true, eventName = eventName }
end

function BridgeMethods:clear_entry(accountKey, entryId)
  if accountKey == nil then
    return
  end
  local account = tostring(accountKey)
  local keys = self.dedupKeysByAccount[account]
  if keys ~= nil then
    for key in pairs(keys) do
      self.dedupKeys[key] = nil
    end
    self.dedupKeysByAccount[account] = nil
  end
  if entryId ~= nil then
    local suffix = ":" .. tostring(entryId)
    for key in pairs(self.dedupKeys) do
      if key:sub(-#suffix) == suffix and key:find(account, 1, true) ~= nil then
        self.dedupKeys[key] = nil
      end
    end
  end
end

function BridgeMethods._derive_economy_event(player, params, result)
  local input = type(params) == "table" and params or {}
  local op = type(result.opResult) == "table" and result.opResult or {}
  local profileData = type(result.sessionProfileData) == "table" and result.sessionProfileData or {}
  local wallet = type(profileData.wallet) == "table" and profileData.wallet or {}
  local action = input.action
  local eventType = op.eventType
  local operationId = op.opId or op.operationId or input.opId or input.operationId
  local itemSku = safe_item_sku(input.itemId or input.businessId or op.itemId or op.businessId)

  local function tx(value, fallback)
    return sanitize_identifier(value or eventType or action, fallback)
  end
  local function flow(kind, currency, amount, ending, transactionType)
    if not finite_number(amount) then
      return nil
    end
    local normalized = amount >= 0 and math.floor(amount) or -math.floor(-amount)
    if normalized == 0 then
      return nil
    end
    local positive = normalized > 0 and normalized or -normalized
    local balance = finite_number(ending) and ending or 0
    if balance < 0 then
      balance = 0
    end
    return {
      player = player,
      confirmed = true,
      flowType = kind,
      currencyType = currency,
      amount = positive,
      endingBalance = math.floor(balance),
      transactionType = transactionType,
      itemSku = itemSku,
      operationId = operationId,
    }
  end

  local costBeri = tonumber(op.costBeri)
  if costBeri and costBeri > 0 then
    local ammo = eventType == "ammo_purchase" or action == "purchase_ammo"
      or (type(eventType) == "string" and eventType:lower():find("ammo", 1, true) ~= nil)
    return flow("Sink", "beri", costBeri, wallet.beriBalance, ammo and "AmmoPurchase" or "EquipmentPurchase")
  end
  local spentBeri = tonumber(op.spentBeri)
  if spentBeri and spentBeri > 0 then
    return flow("Sink", "beri", spentBeri, wallet.beriBalance, tx(nil, "BeriSpend"))
  end
  local paid = tonumber(op.paid)
  if paid and paid > 0 then
    return flow("Sink", "diamond", paid, wallet.diamondBalance, "ShopPurchase")
  end
  local deltaDiamonds = tonumber(op.deltaDiamonds)
  if deltaDiamonds and deltaDiamonds ~= 0 then
    local kind = deltaDiamonds > 0 and "Source" or "Sink"
    return flow(kind, "diamond", deltaDiamonds, wallet.diamondBalance,
      tx(nil, deltaDiamonds > 0 and "DiamondSource" or "DiamondSink"))
  end
  local spentDiamonds = tonumber(op.spentDiamonds)
  if spentDiamonds and spentDiamonds > 0 then
    return flow("Sink", "diamond", spentDiamonds, wallet.diamondBalance, tx(nil, "ShopPurchase"))
  end
  local beriDelta = tonumber(op.beriDelta)
  if beriDelta and beriDelta ~= 0 then
    local kind = beriDelta > 0 and "Source" or "Sink"
    return flow(kind, "beri", beriDelta, wallet.beriBalance,
      tx(nil, beriDelta > 0 and "BeriSource" or "BeriSpend"))
  end
  return nil
end

function BridgeMethods:enqueue_confirmed_economy(player, session, params, result)
  if self.disposed then
    return { ok = false, queued = false, reason = "disposed" }
  end
  if type(result) ~= "table" or result.ok ~= true then
    return self:_skip_event("unconfirmed", "economy_result_not_confirmed")
  end
  local op = type(result.opResult) == "table" and result.opResult or {}
  if result.idempotentReplay == true or result.mutated == false or result.duplicateNoop == true
    or op.duplicateNoop == true or op.idempotentReplay == true then
    return self:_skip_event("duplicate", "idempotent_replay")
  end
  local info = type(session) == "table" and session or {}
  local input = type(params) == "table" and params or {}
  local blocked = classify_actor(player, info, {
    actorKind = input.actorKind or info.actorKind,
    accountKey = info.accountKey or input.accountKey,
    isLocalBot = input.isLocalBot,
    isSimulated = input.isSimulated or result.isSimulated,
    providerKind = input.providerKind or result.providerKind,
    source = input.source or result.source,
    deliverySource = input.deliverySource or result.deliverySource,
  })
  if blocked ~= nil then
    return self:_skip_event(blocked, "economy_event")
  end
  local derived = self._derive_economy_event(player, input, result)
  if derived == nil then
    return { ok = true, queued = false, skipped = true, reason = "not_economy_event" }
  end
  if not telemetry_guard.validate_identifier(derived.transactionType) then
    return self:_skip_event("invalid", "transaction_type")
  end
  if not telemetry_guard.validate_identifier(derived.currencyType) then
    return self:_skip_event("invalid", "currency_type")
  end
  local operationId = derived.operationId
  local logOperation = "unknown"
  if type(operationId) == "string" and #operationId > 0 then
    logOperation = operationId
  elseif operationId ~= nil then
    logOperation = tostring(operationId)
  end
  if #logOperation > telemetry_guard.MAX_CUSTOM_FIELD_STRING_LENGTH then
    logOperation = logOperation:sub(1, telemetry_guard.MAX_CUSTOM_FIELD_STRING_LENGTH)
  end
  local eventParams = {
    player = player,
    confirmed = true,
    flowType = derived.flowType,
    currencyType = derived.currencyType,
    amount = derived.amount,
    endingBalance = derived.endingBalance,
    transactionType = derived.transactionType,
    itemSku = derived.itemSku,
    actorKind = info.actorKind or "player",
    accountKey = info.accountKey,
    isLocalBot = false,
    customData = {
      CustomField01 = tostring(info.entryId or "unknown"),
      CustomField02 = derived.currencyType,
      CustomField03 = logOperation ~= "unknown" and logOperation or derived.transactionType,
    },
  }
  self.pendingEvents[#self.pendingEvents + 1] = { kind = "economy", params = eventParams }
  self.queueStats.queuedTotal = self.queueStats.queuedTotal + 1
  self.queueStats.queuedEconomyEvents = self.queueStats.queuedEconomyEvents + 1
  return { ok = true, queued = true, transactionType = derived.transactionType, flowType = derived.flowType }
end

function BridgeMethods:flush_pending()
  if self.disposed then
    return { ok = false, flushed = 0, reason = "disposed" }
  end
  local events = self.pendingEvents
  self.pendingEvents = {}
  local flushed = 0
  for index = 1, #events do
    local event = events[index]
    local result
    if event.kind == "economy" then
      result = self:_safe_economy_event(event.params)
    else
      result = self:_safe_custom_event(event.params)
    end
    if type(result) == "table" and result.ok == true and result.sent == true and result.blocked ~= true then
      flushed = flushed + 1
    elseif type(result) ~= "table" or result.ok ~= true then
      self.queueStats.flushErrorCount = self.queueStats.flushErrorCount + 1
    end
  end
  self.queueStats.flushedTotal = self.queueStats.flushedTotal + flushed
  return { ok = true, flushed = flushed, remaining = #self.pendingEvents }
end

function BridgeMethods:get_queue_stats()
  local stats = {}
  for key, value in pairs(self.queueStats) do
    stats[key] = value
  end
  stats.pending = #self.pendingEvents
  return stats
end

function BridgeMethods:set_run_id(runId)
  if type(runId) == "string" and #runId > 0 then
    self.aggregator._runId = runId
  end
end

local function wrap_hook(hooks, name, wrapper)
  local base = hooks[name]
  hooks[name] = wrapper(base)
end

function telemetry_bridge.install_runtime_hooks(bridge, hooks)
  assert(type(bridge) == "table", "telemetry bridge required")
  assert(type(hooks) == "table", "runtime hooks table required")

  wrap_hook(hooks, "onPlayerJoined", function(base)
    return function(runtimeInstance, player, session)
      if type(base) == "function" then
        base(runtimeInstance, player, session)
      end
      bridge:enqueue_player_event(telemetry_guard.EVENTS.ENTRY, player, session)
    end
  end)
  wrap_hook(hooks, "onSessionSpawned", function(base)
    return function(runtimeInstance, session, player)
      local result
      if type(base) == "function" then
        result = base(runtimeInstance, session, player)
      end
      if result ~= false then
        bridge:enqueue_player_event(telemetry_guard.EVENTS.ENTRY, player, session)
        bridge:enqueue_player_event(telemetry_guard.EVENTS.FIRST_SPAWN, player, session)
      end
      return result
    end
  end)
  wrap_hook(hooks, "onWeaponAccepted", function(base)
    return function(runtimeInstance, session, sender, message, now)
      if type(base) == "function" then
        base(runtimeInstance, session, sender, message, now)
      end
      local player = runtimeInstance and runtimeInstance.playersByAccount
        and runtimeInstance.playersByAccount[session.accountKey] or nil
      bridge:enqueue_player_event(telemetry_guard.EVENTS.FIRST_COMBAT, player, session)
    end
  end)
  wrap_hook(hooks, "onReviveConfirmed", function(base)
    return function(runtimeInstance, player, session, result)
      if type(base) == "function" then
        base(runtimeInstance, player, session, result)
      end
      bridge:enqueue_player_event(telemetry_guard.EVENTS.REVIVE, player, session)
    end
  end)
  wrap_hook(hooks, "onConfirmedEconomy", function(base)
    return function(runtimeInstance, player, session, params, result)
      if type(base) == "function" then
        base(runtimeInstance, player, session, params, result)
      end
      bridge:enqueue_confirmed_economy(player, session, params, result)
    end
  end)
  wrap_hook(hooks, "onSessionCleanup", function(base)
    return function(runtimeInstance, cleanup)
      if type(base) == "function" then
        base(runtimeInstance, cleanup)
      end
      if type(cleanup) == "table" then
        bridge:clear_entry(cleanup.accountKey, cleanup.entryId)
      end
      bridge:flush_pending()
    end
  end)
  wrap_hook(hooks, "onPlayerUnbound", function(base)
    return function(runtimeInstance, accountKey, entryId, player)
      if type(base) == "function" then
        base(runtimeInstance, accountKey, entryId, player)
      end
      bridge:clear_entry(accountKey, entryId)
      bridge:flush_pending()
    end
  end)
  wrap_hook(hooks, "onSafePoint", function(base)
    return function(runtimeInstance, now)
      if type(base) == "function" then
        base(runtimeInstance, now)
      end
      bridge:flush_pending()
    end
  end)
  wrap_hook(hooks, "onHeartbeat", function(base)
    return function(runtimeInstance, now)
      if type(base) == "function" then
        base(runtimeInstance, now)
      end
      bridge:flush_pending()
    end
  end)
  wrap_hook(hooks, "onShutdown", function(base)
    return function(runtimeInstance, reason)
      bridge:flush_pending()
      if type(base) == "function" then
        base(runtimeInstance, reason)
      end
    end
  end)
  return hooks
end

function BridgeMethods:dispose()
  if self.disposed then
    return
  end
  self.disposed = true
  disconnect_connection(self.connection)
  self.connection = nil
end

return telemetry_bridge
