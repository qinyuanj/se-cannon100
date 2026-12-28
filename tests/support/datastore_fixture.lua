-- 离线 DataStore 测试夹具：模拟 SE DataStoreService 单键存储、KeyInfo、读缓存与双写入者争用。
local datastore_fixture = {}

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

local function bucket_key(dataStoreName, testScope)
  return tostring(dataStoreName) .. "::" .. tostring(testScope)
end

function datastore_fixture.new(config)
  local cfg = type(config) == "table" and config or {}
  local fixture = {
    nowMs = cfg.initialTimeMs or 1000000,
    persistent = cfg.persistent ~= false,
    buckets = {},
    staleCache = {},
    getFaults = {},
    updateFaults = {},
    calls = {},
    versionSeq = 0,
  }

  local function ensure_bucket(name, scope)
    local bKey = bucket_key(name, scope)
    if not fixture.buckets[bKey] then
      fixture.buckets[bKey] = {}
    end
    return fixture.buckets[bKey], bKey
  end

  local function next_version()
    fixture.versionSeq = fixture.versionSeq + 1
    return "v" .. tostring(fixture.versionSeq)
  end

  function fixture:advance_ms(deltaMs)
    self.nowMs = self.nowMs + deltaMs
  end

  function fixture:set_stale_cache(dataStoreName, testScope, storageKey, cachedValue)
    local bKey = bucket_key(dataStoreName, testScope)
    self.staleCache[bKey] = self.staleCache[bKey] or {}
    self.staleCache[bKey][storageKey] = deep_copy(cachedValue)
  end

  function fixture:queue_get_fault(storageKey, fault)
    self.getFaults[storageKey] = self.getFaults[storageKey] or {}
    local list = self.getFaults[storageKey]
    list[#list + 1] = fault
  end

  function fixture:queue_update_fault(storageKey, fault)
    self.updateFaults[storageKey] = self.updateFaults[storageKey] or {}
    local list = self.updateFaults[storageKey]
    list[#list + 1] = fault
  end

  function fixture:peek_raw(dataStoreName, testScope, storageKey)
    local bucket = ensure_bucket(dataStoreName, testScope)
    local entry = bucket[storageKey]
    if not entry then
      return nil, nil
    end
    return deep_copy(entry.value), deep_copy(entry.keyInfo)
  end

  function fixture:seed_raw(dataStoreName, testScope, storageKey, value)
    local bucket = ensure_bucket(dataStoreName, testScope)
    local ver = next_version()
    bucket[storageKey] = {
      value = deep_copy(value),
      keyInfo = {
        Version = ver,
        CreatedTime = self.nowMs,
        UpdatedTime = self.nowMs,
        Key = storageKey,
        Scope = testScope,
        IsDeleted = false,
        Metas = {},
        UserIds = {},
      },
    }
    return ver
  end

  function fixture:open_handle(dataStoreName, testScope, writerTag)
    local bucket, bKey = ensure_bucket(dataStoreName, testScope)

    local function pop_fault(faultMap, storageKey)
      local list = faultMap[storageKey]
      if not list or #list == 0 then
        return nil
      end
      return table.remove(list, 1)
    end

    local function raise_fault(fault, defaultMessage)
      local message = fault.message or defaultMessage
      local structured = fault.code ~= nil or fault.retryAfterSeconds ~= nil or fault.RetryAfterMs ~= nil
      if structured then
        error({
          message = message,
          code = fault.code,
          retryAfterSeconds = fault.retryAfterSeconds,
          RetryAfterMs = fault.RetryAfterMs,
          response = fault.response,
        }, 0)
      end
      error(message, 0)
    end

    return {
      capabilities = {
        persistent = fixture.persistent,
      },
      get = function(storageKey, getOptions)
        local opts = type(getOptions) == "table" and getOptions or {}
        local useCache = opts.UseCache ~= false
        local withKeyInfo = opts.WithKeyInfo == true
        fixture.calls[#fixture.calls + 1] = {
          op = "get",
          writerTag = writerTag,
          dataStoreName = dataStoreName,
          testScope = testScope,
          storageKey = storageKey,
          useCache = useCache,
          withKeyInfo = withKeyInfo,
        }

        local fault = pop_fault(fixture.getFaults, storageKey)
        if fault then
          raise_fault(fault, "datastore_get_failed")
        end

        if useCache and fixture.staleCache[bKey] and fixture.staleCache[bKey][storageKey] ~= nil then
          local cached = deep_copy(fixture.staleCache[bKey][storageKey])
          return cached, withKeyInfo and {
            Version = "stale-cache",
            CreatedTime = fixture.nowMs,
            UpdatedTime = fixture.nowMs,
            Key = storageKey,
            Scope = testScope,
          } or nil
        end

        local entry = bucket[storageKey]
        if not entry then
          return nil, nil
        end
        return deep_copy(entry.value), withKeyInfo and deep_copy(entry.keyInfo) or nil
      end,

      update = function(storageKey, transformFn)
        local callRecord = {
          op = "update",
          writerTag = writerTag,
          dataStoreName = dataStoreName,
          testScope = testScope,
          storageKey = storageKey,
        }
        fixture.calls[#fixture.calls + 1] = callRecord

        local fault = pop_fault(fixture.updateFaults, storageKey)
        local entry = bucket[storageKey]
        local currentValue = entry and deep_copy(entry.value) or nil
        local currentKeyInfo = entry and deep_copy(entry.keyInfo) or nil

        if fault and fault.kind == "before_transform_error" then
          callRecord.outcome = "error"
          raise_fault(fault, "datastore_network_error")
        end

        local nextValue = transformFn(currentValue, currentKeyInfo)
        if nextValue == nil then
          callRecord.outcome = "cancelled"
          return nil, nil
        end

        if fault and fault.kind == "version_conflict" then
          if type(fault.onConflictMutate) == "function" then
            fault.onConflictMutate(bucket, storageKey)
          end
          callRecord.outcome = "version_conflict"
          raise_fault(fault, "version_conflict")
        end

        if fault and fault.kind == "unknown_not_committed" then
          callRecord.outcome = "unknown_not_committed"
          raise_fault(fault, "datastore_timeout_unknown")
        end

        local ver = next_version()
        local createdTime = entry and entry.keyInfo.CreatedTime or fixture.nowMs
        fixture.nowMs = fixture.nowMs + 1
        local newKeyInfo = {
          Version = ver,
          CreatedTime = createdTime,
          UpdatedTime = fixture.nowMs,
          Key = storageKey,
          Scope = testScope,
          IsDeleted = false,
          Metas = {},
          UserIds = {},
        }
        bucket[storageKey] = {
          value = deep_copy(nextValue),
          keyInfo = newKeyInfo,
        }

        if fault and fault.kind == "unknown_after_commit" then
          callRecord.outcome = "unknown_after_commit"
          raise_fault(fault, "datastore_timeout_after_commit")
        end

        callRecord.outcome = "committed"
        return deep_copy(nextValue), deep_copy(newKeyInfo)
      end,
    }
  end

  return fixture
end

return datastore_fixture
