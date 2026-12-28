-- M4-A3 发布期观测纯规则：LogService 错误/警告去重聚合器与 AnalyticsService 正式埋点守卫（零引擎依赖）。
-- 不变式：
-- 1. LogService 聚合器监听回调期间阻断一切重入写入，回调异常必经 pcall 隔离并复位重入锁。
-- 2. AnalyticsService 守卫 100% 拦截本地机器人与模拟交付，底层缺失或异常绝不阻断业务结算。
local constants = require("common.m0.constants")

local telemetry_guard = {}

-- 与 EggyAPI.lua Enums.MessageType 保持数值一致，纯规则不直接读取引擎全局 Enums。
telemetry_guard.MESSAGE_TYPES = {
  OUTPUT = 0,
  INFO = 1,
  WARNING = 2,
  ERROR = 3,
}

-- EggyAPI.lua AnalyticsService 平台硬约束：标识符 <=50 且仅限字母数字下划线，扩展字段仅限 CustomField01/02/03 且 String 清洗截断 256。
telemetry_guard.MAX_IDENTIFIER_LENGTH = 50
telemetry_guard.IDENTIFIER_PATTERN = "^[a-zA-Z0-9_]+$"
telemetry_guard.MAX_CUSTOM_FIELD_STRING_LENGTH = 256
telemetry_guard.DEFAULT_CUSTOM_EVENT_VALUE = 1.0
telemetry_guard.CUSTOM_FIELD_KEYS = {
  "CustomField01",
  "CustomField02",
  "CustomField03",
}
telemetry_guard.FLOW_TYPES = {
  SOURCE = "Source",
  SINK = "Sink",
}
telemetry_guard.EVENTS = {
  ENTRY = "player_entry",
  FIRST_SPAWN = "first_spawn",
  FIRST_COMBAT = "first_combat",
  REVIVE = "player_revive",
}

local ALLOWED_CUSTOM_FIELD_SET = {
  CustomField01 = true,
  CustomField02 = true,
  CustomField03 = true,
}

local ALLOWED_FLOW_TYPE_SET = {
  Source = true,
  Sink = true,
}

local FORBIDDEN_CUSTOM_STRING_PATTERN = '[,"\r\n]'

local LEVEL_NAMES_BY_TYPE = {
  [0] = "output",
  [1] = "info",
  [2] = "warning",
  [3] = "error",
}

local MESSAGE_TYPE_ALIASES = {
  output = 0,
  messageoutput = 0,
  info = 1,
  messageinfo = 1,
  warning = 2,
  warn = 2,
  messagewarning = 2,
  error = 3,
  err = 3,
  messageerror = 3,
}

local DEFAULT_CAPTURED_TYPES = {
  [2] = true,
  [3] = true,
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

function telemetry_guard.normalize_message_type(messageType)
  if type(messageType) == "number" then
    local floored = math.floor(messageType)
    if LEVEL_NAMES_BY_TYPE[floored] then
      return floored
    end
    return nil
  end
  if type(messageType) == "string" then
    return MESSAGE_TYPE_ALIASES[messageType:lower()]
  end
  return nil
end

function telemetry_guard.normalize_log_signature(messageType, message)
  local normalizedType = telemetry_guard.normalize_message_type(messageType)
  local level = normalizedType and LEVEL_NAMES_BY_TYPE[normalizedType] or "unknown"
  local text = type(message) == "string" and message or tostring(message or "")
  -- 归一化空白、十六进制串与数值变量，避免同类运行错误因玩家号/行号不同拆散计数。
  local canonical = text
    :gsub("^%s+", "")
    :gsub("%s+$", "")
    :gsub("%s+", " ")
    :gsub("0[xX][%da-fA-F]+", "<hex>")
    :gsub("%d+%.%d+", "<num>")
    :gsub("%d+", "<num>")
  return level .. ":" .. canonical
end

local function clone_log_entry(entry)
  return {
    signature = entry.signature,
    messageType = entry.messageType,
    level = entry.level,
    count = entry.count,
    firstSeenAtSeconds = entry.firstSeenAtSeconds,
    lastSeenAtSeconds = entry.lastSeenAtSeconds,
    sampleMessage = entry.sampleMessage,
    buildTag = entry.buildTag,
    runId = entry.runId,
    scene = entry.scene,
    lastOperationId = entry.lastOperationId,
    operationIds = copy_array(entry.operationIds),
  }
end

local LogAggregatorMethods = {}
LogAggregatorMethods.__index = LogAggregatorMethods

local function normalize_message_out_input(messageOrRecord, messageType, context, nowSeconds)
  if type(messageOrRecord) == "table" then
    local rec = messageOrRecord
    local rawMessage = rec.Message ~= nil and rec.Message or rec.message
    local rawType = rec.MessageType ~= nil and rec.MessageType or rec.messageType
    local rawContext = rec.Context ~= nil and rec.Context or rec.context
    local rawTime = rec.Timestamp ~= nil and rec.Timestamp or rec.timestamp
    if rawTime == nil then
      rawTime = nowSeconds
    end
    return rawMessage, rawType, type(rawContext) == "table" and rawContext or context, rawTime
  end
  return messageOrRecord, messageType, context, nowSeconds
end

function LogAggregatorMethods:on_message_out(messageOrRecord, messageType, context, nowSeconds)
  -- EggyAPI.lua LogService.MessageOut 监听回调内禁止再触发同类日志输出，防止递归风暴。
  if self._inCallback then
    self._blockedReentryCount = self._blockedReentryCount + 1
    return {
      accepted = false,
      blocked = true,
      reason = "reentrant_log_blocked",
    }
  end

  local rawMessage, rawType, rawContext, rawNow =
    normalize_message_out_input(messageOrRecord, messageType, context, nowSeconds)
  local resolvedType = telemetry_guard.normalize_message_type(rawType)
  if not resolvedType or not self._capturedTypes[resolvedType] then
    self._ignoredCount = self._ignoredCount + 1
    return {
      accepted = false,
      ignored = true,
      reason = "ignored_level",
    }
  end

  local ctx = type(rawContext) == "table" and rawContext or {}
  local text = type(rawMessage) == "string" and rawMessage or tostring(rawMessage or "")
  local timestamp = is_finite_number(rawNow) and rawNow or 0
  local signature = ctx.signature
  if type(signature) ~= "string" or #signature == 0 then
    signature = self._signatureResolver(resolvedType, text, ctx)
  end

  local buildTag = type(ctx.buildTag) == "string" and #ctx.buildTag > 0 and ctx.buildTag or self._buildTag
  local runId = type(ctx.runId) == "string" and #ctx.runId > 0 and ctx.runId or self._runId
  local scene = type(ctx.scene) == "string" and #ctx.scene > 0 and ctx.scene or self._scene
  local operationId = type(ctx.operationId) == "string" and #ctx.operationId > 0 and ctx.operationId or self._operationId

  local entry = self._entriesBySignature[signature]
  if not entry then
    entry = {
      signature = signature,
      messageType = resolvedType,
      level = LEVEL_NAMES_BY_TYPE[resolvedType],
      count = 0,
      firstSeenAtSeconds = timestamp,
      lastSeenAtSeconds = timestamp,
      sampleMessage = text,
      buildTag = buildTag,
      runId = runId,
      scene = scene,
      lastOperationId = operationId,
      operationIds = {},
      _operationIdSet = {},
    }
    self._entriesBySignature[signature] = entry
  end

  entry.count = entry.count + 1
  if timestamp < entry.firstSeenAtSeconds then
    entry.firstSeenAtSeconds = timestamp
  end
  if timestamp >= entry.lastSeenAtSeconds then
    entry.lastSeenAtSeconds = timestamp
  end
  entry.buildTag = buildTag
  entry.runId = runId
  entry.scene = scene
  if operationId ~= nil then
    entry.lastOperationId = operationId
    if not entry._operationIdSet[operationId] then
      entry._operationIdSet[operationId] = true
      entry.operationIds[#entry.operationIds + 1] = operationId
    end
  end

  self._totalCaptured = self._totalCaptured + 1
  local entryCopy = clone_log_entry(entry)
  local callbackErrored = false
  local callbackError = nil

  if self._onAggregate then
    self._inCallback = true
    local ok, err = pcall(self._onAggregate, entryCopy)
    self._inCallback = false
    if not ok then
      self._callbackErrorCount = self._callbackErrorCount + 1
      callbackErrored = true
      callbackError = tostring(err)
    end
  end

  return {
    accepted = true,
    blocked = false,
    signature = entry.signature,
    level = entry.level,
    count = entry.count,
    callbackErrored = callbackErrored,
    callbackError = callbackError,
    entry = entryCopy,
  }
end

local function build_sorted_entries(entriesBySignature)
  local keys = {}
  for signature in pairs(entriesBySignature) do
    keys[#keys + 1] = signature
  end
  table.sort(keys)
  local list = {}
  for index = 1, #keys do
    list[index] = clone_log_entry(entriesBySignature[keys[index]])
  end
  return list
end

function LogAggregatorMethods:snapshot()
  local entries = build_sorted_entries(self._entriesBySignature)
  return {
    buildTag = self._buildTag,
    runId = self._runId,
    scene = self._scene,
    totalCaptured = self._totalCaptured,
    uniqueSignatures = #entries,
    ignoredCount = self._ignoredCount,
    blockedReentryCount = self._blockedReentryCount,
    callbackErrorCount = self._callbackErrorCount,
    entries = entries,
  }
end

function LogAggregatorMethods:flush()
  local snap = self:snapshot()
  self._entriesBySignature = {}
  return snap
end

function LogAggregatorMethods:get_stats()
  local unique = 0
  for _ in pairs(self._entriesBySignature) do
    unique = unique + 1
  end
  return {
    totalCaptured = self._totalCaptured,
    uniqueSignatures = unique,
    ignoredCount = self._ignoredCount,
    blockedReentryCount = self._blockedReentryCount,
    callbackErrorCount = self._callbackErrorCount,
  }
end

function telemetry_guard.new_log_aggregator(config)
  local cfg = type(config) == "table" and config or {}
  local capturedTypes = {}
  if type(cfg.capturedTypes) == "table" then
    for key, enabled in pairs(cfg.capturedTypes) do
      if enabled then
        local normalized = telemetry_guard.normalize_message_type(key)
        if normalized ~= nil then
          capturedTypes[normalized] = true
        end
      end
    end
  else
    for key, enabled in pairs(DEFAULT_CAPTURED_TYPES) do
      capturedTypes[key] = enabled
    end
  end

  local state = {
    _buildTag = type(cfg.buildTag) == "string" and #cfg.buildTag > 0 and cfg.buildTag or constants.BUILD_TAG,
    _runId = type(cfg.runId) == "string" and #cfg.runId > 0 and cfg.runId or "unknown_run",
    _scene = type(cfg.scene) == "string" and #cfg.scene > 0 and cfg.scene or "default",
    _operationId = type(cfg.operationId) == "string" and #cfg.operationId > 0 and cfg.operationId or nil,
    _signatureResolver = type(cfg.signatureResolver) == "function"
      and cfg.signatureResolver
      or telemetry_guard.normalize_log_signature,
    _onAggregate = type(cfg.onAggregate) == "function" and cfg.onAggregate or nil,
    _capturedTypes = capturedTypes,
    _entriesBySignature = {},
    _inCallback = false,
    _totalCaptured = 0,
    _ignoredCount = 0,
    _blockedReentryCount = 0,
    _callbackErrorCount = 0,
  }
  return setmetatable(state, LogAggregatorMethods)
end

function telemetry_guard.validate_identifier(value)
  if type(value) ~= "string" then
    return false
  end
  local length = #value
  if length < 1 or length > telemetry_guard.MAX_IDENTIFIER_LENGTH then
    return false
  end
  return value:match(telemetry_guard.IDENTIFIER_PATTERN) ~= nil
end

function telemetry_guard.sanitize_custom_data(rawCustomData)
  local cleaned = {}
  local dropped = {}
  if type(rawCustomData) ~= "table" then
    return cleaned, dropped
  end

  local rawKeys = {}
  for key in pairs(rawCustomData) do
    rawKeys[#rawKeys + 1] = key
  end
  table.sort(rawKeys, function(a, b)
    return tostring(a) < tostring(b)
  end)

  for index = 1, #rawKeys do
    local key = rawKeys[index]
    local value = rawCustomData[key]
    if not ALLOWED_CUSTOM_FIELD_SET[key] then
      dropped[#dropped + 1] = tostring(key)
    else
      local valueType = type(value)
      if valueType == "string" then
        local sanitized = value:gsub(FORBIDDEN_CUSTOM_STRING_PATTERN, "")
        if #sanitized > telemetry_guard.MAX_CUSTOM_FIELD_STRING_LENGTH then
          sanitized = sanitized:sub(1, telemetry_guard.MAX_CUSTOM_FIELD_STRING_LENGTH)
        end
        cleaned[key] = sanitized
      elseif valueType == "boolean" or is_finite_number(value) then
        cleaned[key] = value
      else
        dropped[#dropped + 1] = tostring(key)
      end
    end
  end

  return cleaned, dropped
end

local function is_simulated_delivery(params)
  if params.isSimulated == true or params.simulated == true or params.isMock == true then
    return true
  end
  if params.deliverySource == "simulated" or params.providerKind == "local_bot_mock" then
    return true
  end
  return false
end

local function is_local_bot_request(params)
  if params.actorKind == constants.ACTOR_KINDS.LOCAL_BOT then
    return true
  end
  if params.isLocalBot == true or params.isBot == true then
    return true
  end
  if type(params.accountKey) == "string" and params.accountKey:sub(1, 4) == "bot_" then
    return true
  end
  if type(params.player) == "table" then
    if params.player.isLocalBot == true or params.player.isBot == true then
      return true
    end
    if params.player.actorKind == constants.ACTOR_KINDS.LOCAL_BOT then
      return true
    end
  end
  return false
end

local function make_guard_rejection(reason, blocked, extra)
  local res = {
    ok = false,
    sent = false,
    blocked = blocked == true,
    reason = reason,
    settlementBlocked = false,
  }
  if type(extra) == "table" then
    for key, value in pairs(extra) do
      res[key] = value
    end
  end
  return res
end

local AnalyticsGuardMethods = {}
AnalyticsGuardMethods.__index = AnalyticsGuardMethods

function AnalyticsGuardMethods:_check_actor_and_delivery(params)
  if type(params) ~= "table" then
    self._invalidPayloadCount = self._invalidPayloadCount + 1
    return make_guard_rejection("invalid_params", false)
  end
  if is_simulated_delivery(params) then
    self._blockedSimulatedCount = self._blockedSimulatedCount + 1
    return make_guard_rejection("simulated_delivery_blocked", true)
  end
  if is_local_bot_request(params) then
    self._blockedLocalBotCount = self._blockedLocalBotCount + 1
    return make_guard_rejection("local_bot_blocked", true)
  end
  if params.player == nil then
    self._invalidPayloadCount = self._invalidPayloadCount + 1
    return make_guard_rejection("missing_real_player", true)
  end
  return nil
end

function AnalyticsGuardMethods:log_custom_event(params)
  local blocked = self:_check_actor_and_delivery(params)
  if blocked then
    return blocked
  end

  if not telemetry_guard.validate_identifier(params.eventName) then
    self._invalidPayloadCount = self._invalidPayloadCount + 1
    return make_guard_rejection("invalid_event_name", false)
  end

  local value = params.value
  if value == nil then
    value = telemetry_guard.DEFAULT_CUSTOM_EVENT_VALUE
  elseif not is_finite_number(value) then
    self._invalidPayloadCount = self._invalidPayloadCount + 1
    return make_guard_rejection("invalid_event_value", false)
  end

  local cleanedCustomData, droppedFields = telemetry_guard.sanitize_custom_data(params.customData)

  local sink = self._analytics
  if type(sink) ~= "table" or type(sink.LogCustomEvent) ~= "function" then
    self._sinkUnavailableCount = self._sinkUnavailableCount + 1
    return make_guard_rejection("sink_unavailable", false, { droppedFields = droppedFields })
  end

  local ok, err = pcall(sink.LogCustomEvent, sink, params.player, params.eventName, value, cleanedCustomData)
  if not ok then
    self._sinkErrorCount = self._sinkErrorCount + 1
    self._lastError = tostring(err)
    return make_guard_rejection("sink_error", false, {
      error = self._lastError,
      droppedFields = droppedFields,
    })
  end

  self._sentCustomCount = self._sentCustomCount + 1
  return {
    ok = true,
    sent = true,
    blocked = false,
    settlementBlocked = false,
    eventName = params.eventName,
    value = value,
    customData = cleanedCustomData,
    droppedFields = droppedFields,
  }
end

function AnalyticsGuardMethods:log_economy_event(params)
  local blocked = self:_check_actor_and_delivery(params)
  if blocked then
    return blocked
  end

  if params.confirmed == false then
    self._blockedUnconfirmedCount = self._blockedUnconfirmedCount + 1
    return make_guard_rejection("unconfirmed_economy_event", true)
  end

  if type(params.flowType) ~= "string" or not ALLOWED_FLOW_TYPE_SET[params.flowType] then
    self._invalidPayloadCount = self._invalidPayloadCount + 1
    return make_guard_rejection("invalid_flow_type", false)
  end

  if not telemetry_guard.validate_identifier(params.currencyType) then
    self._invalidPayloadCount = self._invalidPayloadCount + 1
    return make_guard_rejection("invalid_currency_type", false)
  end

  if not telemetry_guard.validate_identifier(params.transactionType) then
    self._invalidPayloadCount = self._invalidPayloadCount + 1
    return make_guard_rejection("invalid_transaction_type", false)
  end

  -- EggyAPI.lua LogEconomyEvent 要求 amount 传入值及截断为整数后均严格 > 0。
  if not is_finite_number(params.amount) or params.amount <= 0 then
    self._invalidPayloadCount = self._invalidPayloadCount + 1
    return make_guard_rejection("invalid_amount", false)
  end
  local normalizedAmount = math.floor(params.amount)
  if normalizedAmount <= 0 then
    self._invalidPayloadCount = self._invalidPayloadCount + 1
    return make_guard_rejection("invalid_amount", false)
  end

  if not is_finite_number(params.endingBalance) or params.endingBalance < 0 then
    self._invalidPayloadCount = self._invalidPayloadCount + 1
    return make_guard_rejection("invalid_ending_balance", false)
  end
  local normalizedEndingBalance = math.floor(params.endingBalance)

  local itemSku = params.itemSku
  if itemSku ~= nil then
    if type(itemSku) ~= "string"
      or #itemSku < 1
      or #itemSku > telemetry_guard.MAX_IDENTIFIER_LENGTH
      or itemSku:find(FORBIDDEN_CUSTOM_STRING_PATTERN) ~= nil then
      self._invalidPayloadCount = self._invalidPayloadCount + 1
      return make_guard_rejection("invalid_item_sku", false)
    end
  end

  local cleanedCustomData, droppedFields = telemetry_guard.sanitize_custom_data(params.customData)

  local sink = self._analytics
  if type(sink) ~= "table" or type(sink.LogEconomyEvent) ~= "function" then
    self._sinkUnavailableCount = self._sinkUnavailableCount + 1
    return make_guard_rejection("sink_unavailable", false, { droppedFields = droppedFields })
  end

  local ok, err = pcall(
    sink.LogEconomyEvent,
    sink,
    params.player,
    params.flowType,
    params.currencyType,
    normalizedAmount,
    normalizedEndingBalance,
    params.transactionType,
    itemSku,
    cleanedCustomData
  )
  if not ok then
    self._sinkErrorCount = self._sinkErrorCount + 1
    self._lastError = tostring(err)
    return make_guard_rejection("sink_error", false, {
      error = self._lastError,
      droppedFields = droppedFields,
    })
  end

  self._sentEconomyCount = self._sentEconomyCount + 1
  return {
    ok = true,
    sent = true,
    blocked = false,
    settlementBlocked = false,
    flowType = params.flowType,
    currencyType = params.currencyType,
    amount = normalizedAmount,
    endingBalance = normalizedEndingBalance,
    transactionType = params.transactionType,
    itemSku = itemSku,
    customData = cleanedCustomData,
    droppedFields = droppedFields,
  }
end

function AnalyticsGuardMethods:get_stats()
  return {
    sentCustomCount = self._sentCustomCount,
    sentEconomyCount = self._sentEconomyCount,
    blockedLocalBotCount = self._blockedLocalBotCount,
    blockedSimulatedCount = self._blockedSimulatedCount,
    blockedUnconfirmedCount = self._blockedUnconfirmedCount,
    invalidPayloadCount = self._invalidPayloadCount,
    sinkUnavailableCount = self._sinkUnavailableCount,
    sinkErrorCount = self._sinkErrorCount,
    lastError = self._lastError,
  }
end

function telemetry_guard.new_analytics_guard(config)
  local cfg = type(config) == "table" and config or {}
  local state = {
    _analytics = cfg.analytics,
    _sentCustomCount = 0,
    _sentEconomyCount = 0,
    _blockedLocalBotCount = 0,
    _blockedSimulatedCount = 0,
    _blockedUnconfirmedCount = 0,
    _invalidPayloadCount = 0,
    _sinkUnavailableCount = 0,
    _sinkErrorCount = 0,
    _lastError = nil,
  }
  return setmetatable(state, AnalyticsGuardMethods)
end

return telemetry_guard
