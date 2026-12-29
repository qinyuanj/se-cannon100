-- M4-A1 发布期 ConfigService 快照刷新守卫纯规则（L3 服务端纯规则层，零引擎依赖）。
-- 不变式：
-- 1. EggyAPI.ConfigSnapshot:Refresh() 为原地刷新且无返回值；守卫每次成功读取后物化为不可变冻结快照。
-- 2. 刷新失败、静默保持 Outdated 或新值校验不通过时，100% 保留上次可用快照。
-- 3. 试玩覆盖接口在非 Studio 模式下为严格 noop，绝不绕过生产保护；已锁定在途齐射与未决阵亡绝不被后续刷新改写。
local history_rank_schema = require("common.domain.history_rank_schema")

local config_snapshot_guard = {
  SNAPSHOT_SOURCE = {
    INITIAL = "initial",
    REFRESH = "refresh",
    TESTING_OVERRIDE = "testing_override",
    DEFAULTS_FALLBACK = "defaults_fallback",
  },

  REASONS = {
    SERVICE_UNAVAILABLE = "service_unavailable",
    LOAD_ERROR = "load_error",
    INVALID_PLAYER = "invalid_player",
    LOAD_MODE_MISMATCH = "load_mode_mismatch",
    INVALID_SNAPSHOT_HANDLE = "invalid_snapshot_handle",
    REFRESH_ERROR = "refresh_error",
    REFRESH_IN_PROGRESS = "refresh_in_progress",
    SNAPSHOT_STILL_OUTDATED = "snapshot_still_outdated",
    GET_VALUE_ERROR = "get_value_error",
    VALIDATION_FAILED = "validation_failed",
    COMPATIBILITY_FAILED = "compatibility_failed",
    NOT_IN_STUDIO = "not_in_studio",
    INVALID_KEY = "invalid_key",
    NO_ACTIVE_SNAPSHOT = "no_active_snapshot",
    INVALID_LOCK_ID = "invalid_lock_id",
    SALVO_ALREADY_LOCKED = "salvo_already_locked",
    DEATH_ALREADY_LOCKED = "death_already_locked",
  },
}

---@param value any
---@return any
local function deep_copy(value)
  if type(value) ~= "table" then
    return value
  end
  local copy = {}
  for k, v in pairs(value) do
    copy[deep_copy(k)] = deep_copy(v)
  end
  return copy
end

---@param a any
---@param b any
---@return boolean
local function deep_equals(a, b)
  if type(a) ~= type(b) then
    return false
  end
  if type(a) ~= "table" then
    return a == b
  end
  for k, v in pairs(a) do
    if not deep_equals(v, b[k]) then
      return false
    end
  end
  for k in pairs(b) do
    if a[k] == nil then
      return false
    end
  end
  return true
end

local PRIMITIVE_TYPES = {
  ["nil"] = true,
  boolean = true,
  number = true,
  string = true,
  ["function"] = true,
  thread = true,
}

local function is_indexable_object(value)
  return value ~= nil and not PRIMITIVE_TYPES[type(value)]
end

local function read_field_raw(obj, key)
  return obj[key]
end

local function safe_read_field(obj, key)
  if not is_indexable_object(obj) then
    return false, nil
  end
  return pcall(read_field_raw, obj, key)
end

local function is_finite_number(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
end

local function is_integer_number(value)
  return history_rank_schema.is_valid_integer(value)
end

local function is_non_empty_string(value)
  return type(value) == "string" and #value > 0
end

local FROZEN_MARKER = setmetatable({}, { __mode = "k" })

local function freeze_value(value)
  if type(value) ~= "table" or FROZEN_MARKER[value] then
    return value
  end
  local backing = {}
  for k, v in pairs(value) do
    backing[freeze_value(k)] = freeze_value(v)
  end
  local proxy = setmetatable({}, {
    __index = backing,
    __newindex = function()
      error("attempt to mutate frozen config snapshot")
    end,
    __len = function()
      return #backing
    end,
    __pairs = function()
      return next, backing, nil
    end,
    __metatable = "frozen_config_snapshot",
  })
  FROZEN_MARKER[proxy] = true
  return proxy
end

local function normalize_schema(rawSchema, rawDefaults)
  local schema = {}
  if type(rawSchema) == "table" then
    for key, spec in pairs(rawSchema) do
      assert(is_non_empty_string(key), "schema key must be a non-empty string")
      assert(type(spec) == "table", "schema spec must be a table for key: " .. key)
      schema[key] = deep_copy(spec)
    end
  end
  if type(rawDefaults) == "table" then
    for key, defaultValue in pairs(rawDefaults) do
      assert(is_non_empty_string(key), "default key must be a non-empty string")
      if not schema[key] then
        schema[key] = { default = deep_copy(defaultValue) }
      elseif schema[key].default == nil then
        schema[key].default = deep_copy(defaultValue)
      end
    end
  end
  local orderedKeys = {}
  for key in pairs(schema) do
    orderedKeys[#orderedKeys + 1] = key
  end
  table.sort(orderedKeys)
  assert(#orderedKeys > 0, "config_snapshot_guard requires at least one managed key in schema or defaults")
  return schema, orderedKeys
end

local function matches_allowed_values(value, allowedValues)
  for index = 1, #allowedValues do
    if deep_equals(value, allowedValues[index]) then
      return true
    end
  end
  return false
end

local function validate_field_value(key, value, spec, allValues)
  local expectedType = spec.type
  if expectedType == "integer" then
    if not is_integer_number(value) then
      return false, "invalid_integer:" .. key
    end
  elseif expectedType == "number" then
    if not is_finite_number(value) then
      return false, "invalid_number:" .. key
    end
  elseif expectedType ~= nil and type(value) ~= expectedType then
    return false, "invalid_type:" .. key
  end

  if type(value) == "number" then
    if not is_finite_number(value) then
      return false, "non_finite_number:" .. key
    end
    if spec.min ~= nil and value < spec.min then
      return false, "below_min:" .. key
    end
    if spec.max ~= nil and value > spec.max then
      return false, "above_max:" .. key
    end
  end

  if type(spec.allowedValues) == "table" and not matches_allowed_values(value, spec.allowedValues) then
    return false, "not_allowed_value:" .. key
  end

  if type(spec.validate) == "function" then
    local okCall, okVal, reason = pcall(spec.validate, value, allValues)
    if not okCall then
      return false, "validator_error:" .. key .. ":" .. tostring(okVal)
    end
    if not okVal then
      return false, tostring(reason or ("custom_validation_failed:" .. key))
    end
  end

  return true, nil
end

local function validate_candidate_values(schema, orderedKeys, rawValues, previousValues, compatValidator)
  local resolved = {}
  local fallbackKeys = {}
  for index = 1, #orderedKeys do
    local key = orderedKeys[index]
    local spec = schema[key]
    local value = rawValues[key]
    if value == nil then
      if spec.required == true then
        return false, config_snapshot_guard.REASONS.VALIDATION_FAILED, "missing_required:" .. key, nil, nil
      end
      if spec.default ~= nil then
        value = deep_copy(spec.default)
        fallbackKeys[#fallbackKeys + 1] = key
      end
    else
      value = deep_copy(value)
    end
    if value ~= nil and spec.type == "integer" and is_integer_number(value) then
      value = math.floor(value)
    end
    resolved[key] = value
  end

  for index = 1, #orderedKeys do
    local key = orderedKeys[index]
    local value = resolved[key]
    if value ~= nil then
      local okField, errField = validate_field_value(key, value, schema[key], resolved)
      if not okField then
        return false, config_snapshot_guard.REASONS.VALIDATION_FAILED, errField, nil, nil
      end
    end
  end

  if type(compatValidator) == "function" then
    local okCall, okCompat, reason = pcall(
      compatValidator,
      deep_copy(resolved),
      previousValues and deep_copy(previousValues) or nil
    )
    if not okCall then
      return false, config_snapshot_guard.REASONS.COMPATIBILITY_FAILED, tostring(okCompat), nil, nil
    end
    if not okCompat then
      return false, config_snapshot_guard.REASONS.COMPATIBILITY_FAILED, tostring(reason or "incompatible_config"), nil, nil
    end
  end

  return true, nil, nil, resolved, fallbackKeys
end

local function build_default_values(schema, orderedKeys)
  local values = {}
  for index = 1, #orderedKeys do
    local key = orderedKeys[index]
    if schema[key].default ~= nil then
      values[key] = deep_copy(schema[key].default)
    end
  end
  return values
end

local function sorted_keys_of(map)
  local keys = {}
  for key in pairs(map) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  return keys
end

local function resolve_player_identity(player)
  if type(player) == "table" or type(player) == "userdata" then
    local okUid, uid = safe_read_field(player, "UserId")
    if okUid and uid ~= nil then
      return "uid:" .. tostring(uid)
    end
    local okAcc, acc = safe_read_field(player, "accountKey")
    if okAcc and acc ~= nil then
      return "acc:" .. tostring(acc)
    end
    return tostring(player)
  end
  return tostring(player)
end

local function disconnect_connection(conn)
  if conn == nil then
    return
  end
  local okMethod, disconnect = safe_read_field(conn, "Disconnect")
  if okMethod and type(disconnect) == "function" then
    pcall(disconnect, conn)
  end
end

local GuardMethods = {}
GuardMethods.__index = GuardMethods

function GuardMethods:_disconnect_signals()
  disconnect_connection(self._updateConnection)
  self._updateConnection = nil
  for index = 1, #self._valueConnections do
    disconnect_connection(self._valueConnections[index])
  end
  self._valueConnections = {}
end

function GuardMethods:_on_external_value_changed(key)
  if self._suppressValueChangedSignal or self._refreshing or self._rawSnapshot == nil
    or not self:_is_in_studio() then
    return
  end
  self._valueChangedNotificationCount = self._valueChangedNotificationCount + 1
  local okRead, _, rawValues = self:_read_raw_values(self._rawSnapshot)
  if not okRead then
    return
  end
  local okValid, _, _, validated = validate_candidate_values(
    self._schema,
    self._orderedKeys,
    rawValues,
    self._activeValues,
    self._compatibilityValidator
  )
  if not okValid then
    self:_record_refresh_failure(config_snapshot_guard.REASONS.VALIDATION_FAILED, "external_value_changed:" .. key)
    return
  end
  local source = next(self._testingOverrides) ~= nil
    and config_snapshot_guard.SNAPSHOT_SOURCE.TESTING_OVERRIDE
    or config_snapshot_guard.SNAPSHOT_SOURCE.REFRESH
  self:_commit_snapshot(validated, source, self._lastNowSeconds, false)
end

function GuardMethods:_connect_signals(rawSnapshot)
  self:_disconnect_signals()
  local okSig, updateSignal = safe_read_field(rawSnapshot, "UpdateAvailable")
  if okSig and is_indexable_object(updateSignal) then
    local okConnect, connectFn = safe_read_field(updateSignal, "Connect")
    if okConnect and type(connectFn) == "function" then
      local okConn, conn = pcall(connectFn, updateSignal, function()
        self._updateAvailable = true
        self._updateNotificationCount = self._updateNotificationCount + 1
        if self._autoRefreshOnUpdate and not self._refreshing then
          self:refresh(self._lastNowSeconds)
        end
      end)
      if okConn and conn ~= nil then
        self._updateConnection = conn
      end
    end
  end

  local okChangedMethod, getChangedSignalFn = safe_read_field(rawSnapshot, "GetValueChangedSignal")
  if not okChangedMethod or type(getChangedSignalFn) ~= "function" then
    return
  end
  for index = 1, #self._orderedKeys do
    local key = self._orderedKeys[index]
    local okKeySig, keySignal = pcall(getChangedSignalFn, rawSnapshot, key)
    if okKeySig and is_indexable_object(keySignal) then
      local okKeyConn, keyConnectFn = safe_read_field(keySignal, "Connect")
      if okKeyConn and type(keyConnectFn) == "function" then
        local okConn, conn = pcall(keyConnectFn, keySignal, function()
          self:_on_external_value_changed(key)
        end)
        if okConn and conn ~= nil then
          self._valueConnections[#self._valueConnections + 1] = conn
        end
      end
    end
  end
end

function GuardMethods:_read_raw_values(rawSnapshot)
  local okMethod, getValueFn = safe_read_field(rawSnapshot, "GetValue")
  if not okMethod or type(getValueFn) ~= "function" then
    return false, config_snapshot_guard.REASONS.INVALID_SNAPSHOT_HANDLE, "missing_GetValue"
  end
  local values = {}
  for index = 1, #self._orderedKeys do
    local key = self._orderedKeys[index]
    local okGet, value = pcall(getValueFn, rawSnapshot, key)
    if not okGet then
      return false, config_snapshot_guard.REASONS.GET_VALUE_ERROR, tostring(value)
    end
    values[key] = value
  end
  return true, nil, values
end

local function materialize_snapshot(version, values, source, nowSeconds, overrideKeys)
  local snap = freeze_value({
    version = version,
    configVersion = values.configVersion,
    source = source,
    refreshedAtSeconds = is_finite_number(nowSeconds) and nowSeconds or 0,
    values = values,
    testingOverrideKeys = overrideKeys,
  })
  return snap
end

function GuardMethods:_commit_snapshot(values, source, nowSeconds, forceVersionBump)
  local oldSnapshot = self._activeSnapshot
  local previousValues = self._activeValues
  local nextOverrideKeys = sorted_keys_of(self._testingOverrides)
  local valuesChanged = previousValues == nil or not deep_equals(previousValues, values)
  local overrideKeysChanged = oldSnapshot == nil or not deep_equals(oldSnapshot.testingOverrideKeys, nextOverrideKeys)
  local sourceChanged = oldSnapshot == nil or oldSnapshot.source ~= source
  if not valuesChanged and not overrideKeysChanged and not sourceChanged and not forceVersionBump then
    return oldSnapshot, false
  end
  local nextVersion
  if source == config_snapshot_guard.SNAPSHOT_SOURCE.DEFAULTS_FALLBACK then
    nextVersion = 0
  else
    self._versionSeq = self._versionSeq + 1
    nextVersion = self._versionSeq
  end
  local newSnapshot = materialize_snapshot(nextVersion, values, source, nowSeconds, nextOverrideKeys)
  self._activeSnapshot = newSnapshot
  self._activeValues = deep_copy(values)
  if self._onSnapshotChanged then
    pcall(self._onSnapshotChanged, newSnapshot, oldSnapshot)
  end
  return newSnapshot, true
end

function GuardMethods:_apply_initial_defaults_fallback(reason, errMsg, nowSeconds)
  self._lastError = errMsg or reason
  if self._activeSnapshot ~= nil then
    return {
      ok = false,
      snapshot = self._activeSnapshot,
      changed = false,
      usedDefaultsFallback = false,
      reason = reason,
      error = self._lastError,
      fallbackKeys = {},
    }
  end
  local defaultRaw = build_default_values(self._schema, self._orderedKeys)
  local okValid, _, _, validated, fallbackKeys = validate_candidate_values(
    self._schema,
    self._orderedKeys,
    defaultRaw,
    nil,
    self._compatibilityValidator
  )
  if not okValid then
    return {
      ok = false,
      snapshot = nil,
      changed = false,
      usedDefaultsFallback = false,
      reason = reason,
      error = self._lastError,
      fallbackKeys = {},
    }
  end
  self._publishedValues = deep_copy(validated)
  local snap = self:_commit_snapshot(
    validated,
    config_snapshot_guard.SNAPSHOT_SOURCE.DEFAULTS_FALLBACK,
    nowSeconds,
    true
  )
  self._usingDefaultsFallback = true
  return {
    ok = false,
    snapshot = snap,
    changed = true,
    usedDefaultsFallback = true,
    reason = reason,
    error = self._lastError,
    fallbackKeys = fallbackKeys,
  }
end

function GuardMethods:_read_clean_published_values(rawSnapshot, activeOverrides)
  local overrideKeys = sorted_keys_of(activeOverrides)
  if #overrideKeys == 0 or not self:_is_in_studio() then
    return self:_read_raw_values(rawSnapshot)
  end
  local prevSuppress = self._suppressValueChangedSignal
  self._suppressValueChangedSignal = true
  for index = 1, #overrideKeys do
    self:_invoke_service_optional("ClearTestingValue", overrideKeys[index])
  end
  local okRead, readReason, rawValues = self:_read_raw_values(rawSnapshot)
  for index = 1, #overrideKeys do
    local key = overrideKeys[index]
    self:_invoke_service_optional("SetTestingValue", key, activeOverrides[key])
  end
  self._suppressValueChangedSignal = prevSuppress
  return okRead, readReason, rawValues
end

function GuardMethods:_check_load_mode(mode, player)
  if mode == "player" then
    if player == nil then
      return false, config_snapshot_guard.REASONS.INVALID_PLAYER, "player_required"
    end
    local identity = resolve_player_identity(player)
    if self._loadMode ~= nil and (self._loadMode ~= "player" or self._playerIdentity ~= identity) then
      return false, config_snapshot_guard.REASONS.LOAD_MODE_MISMATCH, "cannot_switch_load_mode_or_player"
    end
    self._loadMode = "player"
    self._boundPlayer = player
    self._playerIdentity = identity
    return true, nil, nil
  end
  if self._loadMode ~= nil and self._loadMode ~= "global" then
    return false, config_snapshot_guard.REASONS.LOAD_MODE_MISMATCH, "cannot_mix_global_and_player_load"
  end
  self._loadMode = "global"
  return true, nil, nil
end

function GuardMethods:_resolve_loaded_values(validatedPublished)
  if next(self._testingOverrides) == nil then
    return validatedPublished, config_snapshot_guard.SNAPSHOT_SOURCE.INITIAL, false
  end
  local mergedCandidate = self:_rebuild_effective_values(validatedPublished, self._testingOverrides, nil, nil)
  local okEff, _, _, effectiveValidated = validate_candidate_values(
    self._schema,
    self._orderedKeys,
    mergedCandidate,
    self._activeValues,
    self._compatibilityValidator
  )
  if okEff then
    return effectiveValidated, config_snapshot_guard.SNAPSHOT_SOURCE.TESTING_OVERRIDE, false
  end
  local prevSuppress = self._suppressValueChangedSignal
  self._suppressValueChangedSignal = true
  local overrideKeys = sorted_keys_of(self._testingOverrides)
  for index = 1, #overrideKeys do
    self:_invoke_service_optional("ClearTestingValue", overrideKeys[index])
  end
  self._suppressValueChangedSignal = prevSuppress
  self._testingOverrides = {}
  return validatedPublished, config_snapshot_guard.SNAPSHOT_SOURCE.INITIAL, true
end

function GuardMethods:_load_with(mode, methodName, arg, nowSeconds)
  self._lastNowSeconds = is_finite_number(nowSeconds) and nowSeconds or self._lastNowSeconds
  local okMode, modeReason, modeErr = self:_check_load_mode(mode, arg)
  if not okMode then
    return {
      ok = false,
      snapshot = self._activeSnapshot,
      changed = false,
      usedDefaultsFallback = false,
      reason = modeReason,
      error = modeErr,
      fallbackKeys = {},
    }
  end
  if not is_indexable_object(self._configService) then
    return self:_apply_initial_defaults_fallback(
      config_snapshot_guard.REASONS.SERVICE_UNAVAILABLE,
      "configService_nil",
      self._lastNowSeconds
    )
  end
  local okMethod, fetchFn = safe_read_field(self._configService, methodName)
  if not okMethod or type(fetchFn) ~= "function" then
    return self:_apply_initial_defaults_fallback(
      config_snapshot_guard.REASONS.SERVICE_UNAVAILABLE,
      "missing_" .. methodName,
      self._lastNowSeconds
    )
  end
  local okCall, rawSnapshot
  if arg ~= nil then
    okCall, rawSnapshot = pcall(fetchFn, self._configService, arg)
  else
    okCall, rawSnapshot = pcall(fetchFn, self._configService)
  end
  if not okCall then
    return self:_apply_initial_defaults_fallback(
      config_snapshot_guard.REASONS.LOAD_ERROR,
      tostring(rawSnapshot),
      self._lastNowSeconds
    )
  end
  if not is_indexable_object(rawSnapshot) then
    return self:_apply_initial_defaults_fallback(
      config_snapshot_guard.REASONS.INVALID_SNAPSHOT_HANDLE,
      "snapshot_not_object",
      self._lastNowSeconds
    )
  end

  local okRead, readReason, rawPublished = self:_read_clean_published_values(rawSnapshot, self._testingOverrides)
  if not okRead then
    return self:_apply_initial_defaults_fallback(readReason, tostring(rawPublished), self._lastNowSeconds)
  end
  local okValid, validReason, validErr, validatedPublished, fallbackKeys = validate_candidate_values(
    self._schema,
    self._orderedKeys,
    rawPublished,
    self._activeValues,
    self._compatibilityValidator
  )
  if not okValid then
    return self:_apply_initial_defaults_fallback(validReason, validErr, self._lastNowSeconds)
  end

  local finalValues, commitSource, clearedIncompatibleOverrides = self:_resolve_loaded_values(validatedPublished)
  self._rawSnapshot = rawSnapshot
  self:_connect_signals(rawSnapshot)
  self._publishedValues = deep_copy(validatedPublished)
  self._updateAvailable = false
  self._usingDefaultsFallback = false
  self._usingLastKnownGood = false
  self._consecutiveFailures = 0
  self._lastError = nil
  local snap, changed = self:_commit_snapshot(
    finalValues,
    commitSource,
    self._lastNowSeconds,
    true
  )
  return {
    ok = true,
    snapshot = snap,
    changed = changed,
    usedDefaultsFallback = false,
    clearedIncompatibleOverrides = clearedIncompatibleOverrides,
    reason = nil,
    error = nil,
    fallbackKeys = fallbackKeys,
  }
end

function GuardMethods:load(nowSeconds)
  return self:_load_with("global", "GetConfigAsync", nil, nowSeconds)
end

function GuardMethods:load_for_player(player, nowSeconds)
  return self:_load_with("player", "GetConfigForPlayerAsync", player, nowSeconds)
end

function GuardMethods:_record_refresh_failure(reason, errMsg)
  self._refreshFailureCount = self._refreshFailureCount + 1
  self._consecutiveFailures = self._consecutiveFailures + 1
  self._lastError = errMsg or reason
  local retained = self._activeSnapshot ~= nil
  if retained then
    self._usingLastKnownGood = true
  end
  return {
    ok = false,
    snapshot = self._activeSnapshot,
    changed = false,
    retainedLastKnownGood = retained,
    reason = reason,
    error = self._lastError,
    fallbackKeys = {},
  }
end

function GuardMethods:_refresh_unlocked()
  if self._rawSnapshot == nil then
    local loaded = self._loadMode == "player"
      and self:load_for_player(self._boundPlayer, self._lastNowSeconds)
      or self:load(self._lastNowSeconds)
    if loaded.ok then
      self._refreshSuccessCount = self._refreshSuccessCount + 1
    end
    return {
      ok = loaded.ok,
      snapshot = loaded.snapshot,
      changed = loaded.changed,
      retainedLastKnownGood = not loaded.ok and loaded.snapshot ~= nil,
      reason = loaded.reason,
      error = loaded.error,
      fallbackKeys = loaded.fallbackKeys,
    }
  end

  local okMethod, refreshFn = safe_read_field(self._rawSnapshot, "Refresh")
  if not okMethod or type(refreshFn) ~= "function" then
    return self:_record_refresh_failure(config_snapshot_guard.REASONS.INVALID_SNAPSHOT_HANDLE, "missing_Refresh")
  end

  local prevSuppress = self._suppressValueChangedSignal
  self._suppressValueChangedSignal = true
  local okCall, callErr = pcall(refreshFn, self._rawSnapshot)
  self._suppressValueChangedSignal = prevSuppress
  if not okCall then
    return self:_record_refresh_failure(config_snapshot_guard.REASONS.REFRESH_ERROR, tostring(callErr))
  end

  local okOutdated, isOutdated = safe_read_field(self._rawSnapshot, "Outdated")
  if okOutdated and isOutdated == true then
    return self:_record_refresh_failure(
      config_snapshot_guard.REASONS.SNAPSHOT_STILL_OUTDATED,
      "outdated_remained_true_after_refresh"
    )
  end

  local okRead, readReason, rawValues = self:_read_raw_values(self._rawSnapshot)
  if not okRead then
    return self:_record_refresh_failure(readReason, tostring(rawValues))
  end

  local okValid, validReason, validErr, validated, fallbackKeys = validate_candidate_values(
    self._schema,
    self._orderedKeys,
    rawValues,
    self._activeValues,
    self._compatibilityValidator
  )
  if not okValid then
    return self:_record_refresh_failure(validReason, validErr)
  end

  -- 覆盖期间底层 GetValue 对已覆盖键返回测试值，先在局部构造发布基线，待最终校验通过后再原子提交。
  local nextPublished = self._publishedValues and deep_copy(self._publishedValues) or {}
  for index = 1, #self._orderedKeys do
    local key = self._orderedKeys[index]
    if self._testingOverrides[key] == nil then
      nextPublished[key] = deep_copy(validated[key])
    end
  end

  local effectiveRaw = deep_copy(validated)
  for key, overrideValue in pairs(self._testingOverrides) do
    effectiveRaw[key] = deep_copy(overrideValue)
  end
  local okEff, effReason, effErr, effectiveValidated = validate_candidate_values(
    self._schema,
    self._orderedKeys,
    effectiveRaw,
    self._activeValues,
    self._compatibilityValidator
  )
  if not okEff then
    return self:_record_refresh_failure(effReason, effErr)
  end

  self._publishedValues = nextPublished
  self._updateAvailable = false
  self._usingDefaultsFallback = false
  self._usingLastKnownGood = false
  self._consecutiveFailures = 0
  self._lastError = nil
  self._refreshSuccessCount = self._refreshSuccessCount + 1
  local source = next(self._testingOverrides) ~= nil
    and config_snapshot_guard.SNAPSHOT_SOURCE.TESTING_OVERRIDE
    or config_snapshot_guard.SNAPSHOT_SOURCE.REFRESH
  local snap, changed = self:_commit_snapshot(
    effectiveValidated,
    source,
    self._lastNowSeconds,
    false
  )
  return {
    ok = true,
    snapshot = snap,
    changed = changed,
    retainedLastKnownGood = false,
    reason = nil,
    error = nil,
    fallbackKeys = fallbackKeys,
  }
end

function GuardMethods:refresh(nowSeconds)
  self._lastNowSeconds = is_finite_number(nowSeconds) and nowSeconds or self._lastNowSeconds
  if self._refreshing then
    return self:_record_refresh_failure(config_snapshot_guard.REASONS.REFRESH_IN_PROGRESS, "reentrant_refresh")
  end
  self._refreshing = true
  local ok, result = pcall(self._refresh_unlocked, self)
  self._refreshing = false
  if not ok then
    return self:_record_refresh_failure(config_snapshot_guard.REASONS.REFRESH_ERROR, tostring(result))
  end
  return result
end

function GuardMethods:_is_in_studio()
  if type(self._isStudio) == "function" then
    local ok, result = pcall(self._isStudio)
    return ok and result == true
  end
  return self._isStudio == true
end

function GuardMethods:_invoke_service_optional(methodName, ...)
  if not is_indexable_object(self._configService) then
    return
  end
  local okMethod, fn = safe_read_field(self._configService, methodName)
  if okMethod and type(fn) == "function" then
    pcall(fn, self._configService, ...)
  end
end

function GuardMethods:_rebuild_effective_values(publishedBase, overridesMap, overrideKey, overrideValue)
  local base = publishedBase or self._activeValues or build_default_values(self._schema, self._orderedKeys)
  local merged = deep_copy(base)
  for key, value in pairs(overridesMap) do
    merged[key] = deep_copy(value)
  end
  if overrideKey ~= nil then
    merged[overrideKey] = deep_copy(overrideValue)
  end
  return merged
end

function GuardMethods:_read_published_key_candidate(key, currentPublished)
  if self._rawSnapshot ~= nil then
    local okMethod, getValueFn = safe_read_field(self._rawSnapshot, "GetValue")
    if okMethod and type(getValueFn) == "function" then
      local okGet, rawVal = pcall(getValueFn, self._rawSnapshot, key)
      if okGet then
        if rawVal ~= nil then
          return deep_copy(rawVal)
        end
        if self._schema[key] and self._schema[key].default ~= nil then
          return deep_copy(self._schema[key].default)
        end
      end
    end
  end
  if type(currentPublished) == "table" and currentPublished[key] ~= nil then
    return deep_copy(currentPublished[key])
  end
  if self._schema[key] and self._schema[key].default ~= nil then
    return deep_copy(self._schema[key].default)
  end
  return nil
end

function GuardMethods:_check_testing_preconditions(key)
  if not self:_is_in_studio() then
    return false, {
      ok = false,
      applied = false,
      snapshot = self._activeSnapshot,
      reason = config_snapshot_guard.REASONS.NOT_IN_STUDIO,
    }
  end
  if key ~= nil and (not is_non_empty_string(key) or self._schema[key] == nil) then
    return false, {
      ok = false,
      applied = false,
      snapshot = self._activeSnapshot,
      reason = config_snapshot_guard.REASONS.INVALID_KEY,
    }
  end
  if self._activeSnapshot == nil then
    return false, {
      ok = false,
      applied = false,
      snapshot = nil,
      reason = config_snapshot_guard.REASONS.NO_ACTIVE_SNAPSHOT,
    }
  end
  return true, nil
end

function GuardMethods:set_testing_value(key, value, nowSeconds)
  local okPre, preFail = self:_check_testing_preconditions(key)
  if not okPre then
    return preFail
  end

  local candidate = self:_rebuild_effective_values(self._publishedValues, self._testingOverrides, key, value)
  local okValid, validReason, validErr, validated = validate_candidate_values(
    self._schema,
    self._orderedKeys,
    candidate,
    self._activeValues,
    self._compatibilityValidator
  )
  if not okValid then
    return {
      ok = false,
      applied = false,
      snapshot = self._activeSnapshot,
      reason = validReason,
      error = validErr,
    }
  end

  self._lastNowSeconds = is_finite_number(nowSeconds) and nowSeconds or self._lastNowSeconds
  local prevSuppress = self._suppressValueChangedSignal
  self._suppressValueChangedSignal = true
  self:_invoke_service_optional("SetTestingValue", key, validated[key])
  self._suppressValueChangedSignal = prevSuppress
  self._testingOverrides[key] = deep_copy(validated[key])
  local snap = self:_commit_snapshot(
    validated,
    config_snapshot_guard.SNAPSHOT_SOURCE.TESTING_OVERRIDE,
    self._lastNowSeconds,
    true
  )
  return {
    ok = true,
    applied = true,
    snapshot = snap,
    reason = nil,
  }
end

function GuardMethods:clear_testing_value(key, nowSeconds)
  local okPre, preFail = self:_check_testing_preconditions(key)
  if not okPre then
    return preFail
  end

  -- 先在内存中用已知发布基线模拟清除并校验，防止不合规清除提前污染底层 ConfigService。
  local nextOverrides = deep_copy(self._testingOverrides)
  local previousOverride = nextOverrides[key]
  nextOverrides[key] = nil
  local previewPublished = self._publishedValues and deep_copy(self._publishedValues) or {}
  if previewPublished[key] == nil and self._schema[key] and self._schema[key].default ~= nil then
    previewPublished[key] = deep_copy(self._schema[key].default)
  end
  local preCandidate = self:_rebuild_effective_values(previewPublished, nextOverrides, nil, nil)
  local okPreValid, preReason, preErr = validate_candidate_values(
    self._schema,
    self._orderedKeys,
    preCandidate,
    self._activeValues,
    self._compatibilityValidator
  )
  if not okPreValid then
    return {
      ok = false,
      applied = false,
      snapshot = self._activeSnapshot,
      reason = preReason,
      error = preErr,
    }
  end

  self._lastNowSeconds = is_finite_number(nowSeconds) and nowSeconds or self._lastNowSeconds
  local prevSuppress = self._suppressValueChangedSignal
  self._suppressValueChangedSignal = true
  self:_invoke_service_optional("ClearTestingValue", key)

  local nextPublished = self._publishedValues and deep_copy(self._publishedValues) or {}
  nextPublished[key] = self:_read_published_key_candidate(key, nextPublished)
  local candidate = self:_rebuild_effective_values(nextPublished, nextOverrides, nil, nil)
  local okValid, validReason, validErr, validated = validate_candidate_values(
    self._schema,
    self._orderedKeys,
    candidate,
    self._activeValues,
    self._compatibilityValidator
  )
  if not okValid then
    if previousOverride ~= nil then
      self:_invoke_service_optional("SetTestingValue", key, previousOverride)
    end
    self._suppressValueChangedSignal = prevSuppress
    return {
      ok = false,
      applied = false,
      snapshot = self._activeSnapshot,
      reason = validReason,
      error = validErr,
    }
  end
  self._suppressValueChangedSignal = prevSuppress

  self._testingOverrides = nextOverrides
  self._publishedValues = nextPublished
  local source = next(self._testingOverrides) ~= nil
    and config_snapshot_guard.SNAPSHOT_SOURCE.TESTING_OVERRIDE
    or config_snapshot_guard.SNAPSHOT_SOURCE.REFRESH
  local snap = self:_commit_snapshot(validated, source, self._lastNowSeconds, false)
  return {
    ok = true,
    applied = true,
    snapshot = snap,
    reason = nil,
  }
end

function GuardMethods:clear_all_testing_values(nowSeconds)
  if not self:_is_in_studio() then
    return {
      ok = false,
      applied = false,
      clearedKeys = {},
      snapshot = self._activeSnapshot,
      reason = config_snapshot_guard.REASONS.NOT_IN_STUDIO,
    }
  end
  local keys = sorted_keys_of(self._testingOverrides)
  if #keys == 0 then
    return {
      ok = true,
      applied = false,
      clearedKeys = {},
      snapshot = self._activeSnapshot,
      reason = nil,
    }
  end

  local previewPublished = self._publishedValues and deep_copy(self._publishedValues) or {}
  local preCandidate = self:_rebuild_effective_values(previewPublished, {}, nil, nil)
  local okPreValid, preReason, preErr = validate_candidate_values(
    self._schema,
    self._orderedKeys,
    preCandidate,
    self._activeValues,
    self._compatibilityValidator
  )
  if not okPreValid then
    return {
      ok = false,
      applied = false,
      clearedKeys = {},
      snapshot = self._activeSnapshot,
      reason = preReason,
      error = preErr,
    }
  end

  self._lastNowSeconds = is_finite_number(nowSeconds) and nowSeconds or self._lastNowSeconds
  local prevSuppress = self._suppressValueChangedSignal
  self._suppressValueChangedSignal = true
  local previousOverrides = deep_copy(self._testingOverrides)
  local nextPublished = self._publishedValues and deep_copy(self._publishedValues) or {}
  for index = 1, #keys do
    local key = keys[index]
    self:_invoke_service_optional("ClearTestingValue", key)
    nextPublished[key] = self:_read_published_key_candidate(key, nextPublished)
  end

  local candidate = self:_rebuild_effective_values(nextPublished, {}, nil, nil)
  local okValid, validReason, validErr, validated = validate_candidate_values(
    self._schema,
    self._orderedKeys,
    candidate,
    self._activeValues,
    self._compatibilityValidator
  )
  if not okValid then
    for index = 1, #keys do
      local key = keys[index]
      self:_invoke_service_optional("SetTestingValue", key, previousOverrides[key])
    end
    self._suppressValueChangedSignal = prevSuppress
    return {
      ok = false,
      applied = false,
      clearedKeys = {},
      snapshot = self._activeSnapshot,
      reason = validReason,
      error = validErr,
    }
  end
  self._suppressValueChangedSignal = prevSuppress

  self._testingOverrides = {}
  self._publishedValues = nextPublished
  local snap = self:_commit_snapshot(
    validated,
    config_snapshot_guard.SNAPSHOT_SOURCE.REFRESH,
    self._lastNowSeconds,
    false
  )
  return {
    ok = true,
    applied = true,
    clearedKeys = keys,
    snapshot = snap,
    reason = nil,
  }
end

function GuardMethods:_lock_entity(storeField, countField, kind, alreadyReason, entityId, context, nowSeconds)
  if not is_non_empty_string(entityId) then
    return {
      ok = false,
      handle = nil,
      reason = config_snapshot_guard.REASONS.INVALID_LOCK_ID,
    }
  end
  local store = self[storeField]
  local existing = store[entityId]
  if existing ~= nil then
    return {
      ok = false,
      handle = existing,
      reason = alreadyReason,
    }
  end
  local snap = self._activeSnapshot
  if snap == nil then
    return {
      ok = false,
      handle = nil,
      reason = config_snapshot_guard.REASONS.NO_ACTIVE_SNAPSHOT,
    }
  end
  local handle = freeze_value({
    id = entityId,
    kind = kind,
    lockedAtVersion = snap.version,
    configVersion = snap.configVersion,
    lockedAtSeconds = is_finite_number(nowSeconds) and nowSeconds or self._lastNowSeconds,
    snapshot = snap,
    context = type(context) == "table" and deep_copy(context) or nil,
  })
  store[entityId] = handle
  self[countField] = self[countField] + 1
  return {
    ok = true,
    handle = handle,
    reason = nil,
  }
end

function GuardMethods:_get_locked_value(storeField, entityId, key)
  local handle = self[storeField][entityId]
  if handle == nil then
    return nil
  end
  return deep_copy(handle.snapshot.values[key])
end

function GuardMethods:_release_entity(storeField, countField, entityId)
  local store = self[storeField]
  if store[entityId] == nil then
    return false
  end
  store[entityId] = nil
  self[countField] = self[countField] - 1
  return true
end

function GuardMethods:lock_salvo(salvoId, context, nowSeconds)
  return self:_lock_entity(
    "_salvoLocks",
    "_salvoLockCount",
    "salvo",
    config_snapshot_guard.REASONS.SALVO_ALREADY_LOCKED,
    salvoId,
    context,
    nowSeconds
  )
end

function GuardMethods:get_salvo_snapshot(salvoId)
  return self._salvoLocks[salvoId]
end

function GuardMethods:get_salvo_value(salvoId, key)
  return self:_get_locked_value("_salvoLocks", salvoId, key)
end

function GuardMethods:release_salvo(salvoId)
  return self:_release_entity("_salvoLocks", "_salvoLockCount", salvoId)
end

function GuardMethods:lock_death(deathId, context, nowSeconds)
  return self:_lock_entity(
    "_deathLocks",
    "_deathLockCount",
    "death",
    config_snapshot_guard.REASONS.DEATH_ALREADY_LOCKED,
    deathId,
    context,
    nowSeconds
  )
end

function GuardMethods:get_death_snapshot(deathId)
  return self._deathLocks[deathId]
end

function GuardMethods:get_death_value(deathId, key)
  return self:_get_locked_value("_deathLocks", deathId, key)
end

function GuardMethods:release_death(deathId)
  return self:_release_entity("_deathLocks", "_deathLockCount", deathId)
end

function GuardMethods:_collect_in_flight_versions()
  local seen = {}
  local versions = {}
  for _, store in ipairs({ self._salvoLocks, self._deathLocks }) do
    for _, handle in pairs(store) do
      local ver = handle.lockedAtVersion
      if ver ~= nil and not seen[ver] then
        seen[ver] = true
        versions[#versions + 1] = ver
      end
    end
  end
  table.sort(versions)
  return versions
end

function GuardMethods:check_rollback_compatibility(candidateValues, options)
  local inFlightVersions = self:_collect_in_flight_versions()
  if type(candidateValues) ~= "table" then
    return {
      ok = false,
      reason = config_snapshot_guard.REASONS.VALIDATION_FAILED,
      error = "candidate_values_not_table",
      validatedValues = nil,
      fallbackKeys = {},
      activeSalvoLockCount = self._salvoLockCount,
      activeDeathLockCount = self._deathLockCount,
      inFlightVersions = inFlightVersions,
      locksPreserved = true,
    }
  end
  local opts = type(options) == "table" and options or {}
  local validator = type(opts.compatibilityValidator) == "function"
    and opts.compatibilityValidator
    or self._compatibilityValidator
  local okValid, validReason, validErr, validated, fallbackKeys = validate_candidate_values(
    self._schema,
    self._orderedKeys,
    candidateValues,
    self._activeValues,
    validator
  )
  return {
    ok = okValid,
    reason = validReason,
    error = validErr,
    validatedValues = validated,
    fallbackKeys = fallbackKeys or {},
    activeSalvoLockCount = self._salvoLockCount,
    activeDeathLockCount = self._deathLockCount,
    inFlightVersions = inFlightVersions,
    locksPreserved = true,
  }
end

function GuardMethods:has_update_available()
  if self._updateAvailable then
    return true
  end
  if self._rawSnapshot ~= nil then
    local okOutdated, isOutdated = safe_read_field(self._rawSnapshot, "Outdated")
    if okOutdated and isOutdated == true then
      return true
    end
  end
  return false
end

function GuardMethods:get_active_snapshot()
  return self._activeSnapshot
end

function GuardMethods:get_value(key, fallback)
  if self._activeValues == nil then
    return fallback
  end
  local value = self._activeValues[key]
  if value == nil then
    return fallback
  end
  return deep_copy(value)
end

function GuardMethods:get_stats()
  local snap = self._activeSnapshot
  return {
    activeVersion = snap and snap.version or nil,
    updateAvailable = self:has_update_available(),
    updateNotificationCount = self._updateNotificationCount,
    valueChangedNotificationCount = self._valueChangedNotificationCount,
    refreshSuccessCount = self._refreshSuccessCount,
    refreshFailureCount = self._refreshFailureCount,
    consecutiveFailures = self._consecutiveFailures,
    usingLastKnownGood = self._usingLastKnownGood,
    usingDefaultsFallback = self._usingDefaultsFallback,
    lastError = self._lastError,
    activeSalvoLockCount = self._salvoLockCount,
    activeDeathLockCount = self._deathLockCount,
    testingOverrideKeys = sorted_keys_of(self._testingOverrides),
  }
end

function GuardMethods:dispose()
  self:_disconnect_signals()
end

function config_snapshot_guard.new(options)
  local opts = type(options) == "table" and options or {}
  local schema, orderedKeys = normalize_schema(opts.schema, opts.defaults)
  local state = {
    _configService = opts.configService,
    _schema = schema,
    _orderedKeys = orderedKeys,
    _compatibilityValidator = type(opts.compatibilityValidator) == "function" and opts.compatibilityValidator or nil,
    _isStudio = opts.isStudio ~= nil and opts.isStudio or false,
    _autoRefreshOnUpdate = opts.autoRefreshOnUpdate == true,
    _onSnapshotChanged = type(opts.onSnapshotChanged) == "function" and opts.onSnapshotChanged or nil,
    _rawSnapshot = nil,
    _updateConnection = nil,
    _valueConnections = {},
    _suppressValueChangedSignal = false,
    _loadMode = nil,
    _boundPlayer = nil,
    _playerIdentity = nil,
    _activeSnapshot = nil,
    _activeValues = nil,
    _publishedValues = nil,
    _testingOverrides = {},
    _salvoLocks = {},
    _salvoLockCount = 0,
    _deathLocks = {},
    _deathLockCount = 0,
    _versionSeq = 0,
    _lastNowSeconds = 0,
    _refreshing = false,
    _updateAvailable = false,
    _updateNotificationCount = 0,
    _valueChangedNotificationCount = 0,
    _refreshSuccessCount = 0,
    _refreshFailureCount = 0,
    _consecutiveFailures = 0,
    _usingLastKnownGood = false,
    _usingDefaultsFallback = false,
    _lastError = nil,
  }
  return setmetatable(state, GuardMethods)
end

return config_snapshot_guard
