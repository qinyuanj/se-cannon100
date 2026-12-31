-- M3 测试共享辅助模块：确定性全排列生成器与 ArchiveService/RankService 离线替身。
-- 注意：tests/support/ 下仅使用纯 Lua assert(...)，不依赖 busted 断言扩展。
local history_schema = require("common.domain.history_rank_schema")

local m3_test_helpers = {}

---生成输入数组全部 n! 种确定性排列（字典序回溯，不依赖 pairs 或随机种子）。
---@param items any[]
---@return table[]
function m3_test_helpers.generate_permutations(items)
  assert(type(items) == "table", "items must be a table")
  local results = {}
  local current = {}
  local used = {}
  local n = #items

  local function backtrack(depth)
    if depth > n then
      local copy = {}
      for i = 1, n do
        copy[i] = current[i]
      end
      results[#results + 1] = copy
      return
    end
    for i = 1, n do
      if not used[i] then
        used[i] = true
        current[depth] = items[i]
        backtrack(depth + 1)
        used[i] = false
      end
    end
  end

  backtrack(1)
  return results
end

local function clone_rows(rows)
  local copy = {}
  for index = 1, #(rows or {}) do
    local row = rows[index]
    if type(row) == "table" then
      local item = {}
      for key, value in pairs(row) do
        item[key] = value
      end
      copy[index] = item
    end
  end
  return copy
end

local function canonical_ref(ref)
  if type(ref) == "table" and ref.UserId ~= nil then
    return "player:" .. tostring(ref.UserId)
  end
  return tostring(ref)
end

---构造与宿主端口同构的 ArchiveService/RankService 替身。
---@param opts? table
---@return table
function m3_test_helpers.make_archive_port(opts)
  opts = type(opts) == "table" and opts or {}
  local usesTaskQueue = opts.tasks ~= nil
  local port = {
    tasks = opts.tasks,
    taskAvailable = opts.taskAvailable ~= false,
    unconfigured = opts.unconfigured or {},
    archiveIds = {},
    records = {},
    readFaults = {},
    writeFaults = {},
    fetchFaults = {},
    fetchRows = opts.fetchRows or {},
    readCalls = {},
    writeCalls = {},
    fetchCalls = {},
    nameCalls = {},
    nameResults = opts.nameResults or {},
    nameHandler = opts.nameHandler,
    fetchHandler = opts.fetchHandler,
  }
  local nextId = 1000
  function port:resolve_id(name)
    if type(name) ~= "string" or name == "" then
      return nil, "archive_unavailable"
    end
    if self.unconfigured[name] or self.unconfigured.all then
      return nil, "archive_not_configured"
    end
    if not self.archiveIds[name] then
      nextId = nextId + 1
      self.archiveIds[name] = nextId
    end
    return self.archiveIds[name], nil
  end
  function port:player_ref(accountKey)
    if type(opts.playerRefs) == "table" and opts.playerRefs[accountKey] ~= nil then
      return opts.playerRefs[accountKey]
    end
    if type(opts.getPlayer) == "function" then
      return opts.getPlayer(accountKey)
    end
    return "player:" .. tostring(accountKey)
  end
  function port:set_raw(playerRef, name, raw)
    local key = canonical_ref(playerRef)
    self.records[key] = self.records[key] or {}
    self.records[key][name] = raw
  end
  function port:peek_raw(playerRef, name)
    local row = self.records[canonical_ref(playerRef)]
    return row and row[name] or nil
  end
  function port:queue_read_fault(playerRef, name, status, reason)
    local key = canonical_ref(playerRef) .. ":" .. tostring(name)
    self.readFaults[key] = self.readFaults[key] or {}
    local list = self.readFaults[key]
    list[#list + 1] = { status = status or "unavailable", reason = reason or "archive_read_failed" }
  end
  function port:queue_write_fault(playerRef, name, status, reason)
    local key = canonical_ref(playerRef) .. ":" .. tostring(name)
    self.writeFaults[key] = self.writeFaults[key] or {}
    local list = self.writeFaults[key]
    list[#list + 1] = { status = status or "unavailable", reason = reason or "archive_write_failed" }
  end
  function port:read_archive(playerRef, name)
    self.readCalls[#self.readCalls + 1] = { playerRef = playerRef, name = name }
    local key = canonical_ref(playerRef) .. ":" .. tostring(name)
    local faults = self.readFaults[key]
    if faults and #faults > 0 then
      local fault = table.remove(faults, 1)
      return fault.status, fault.reason
    end
    local id, err = self:resolve_id(name)
    if not id then
      return err == "archive_not_configured" and "not_configured" or "unavailable", err
    end
    local row = self.records[canonical_ref(playerRef)]
    return "ok", row and row[name] or nil
  end
  function port:write_archive(playerRef, name, raw)
    self.writeCalls[#self.writeCalls + 1] = {
      playerRef = playerRef,
      name = name,
      value = raw,
      at = type(self.clock) == "function" and self.clock() or nil,
    }
    local key = canonical_ref(playerRef) .. ":" .. tostring(name)
    local faults = self.writeFaults[key]
    if faults and #faults > 0 then
      local fault = table.remove(faults, 1)
      return fault.status, fault.reason
    end
    local id, err = self:resolve_id(name)
    if not id then
      return err == "archive_not_configured" and "not_configured" or "unavailable", err
    end
    if not history_schema.validate_board_value(name, raw) then
      return "unavailable", "invalid_archive_value"
    end
    self:set_raw(playerRef, name, raw)
    return "ok", true
  end
  function port:fetch_embed_rank(name, limit)
    self.fetchCalls[#self.fetchCalls + 1] = { name = name, limit = limit }
    local faults = self.fetchFaults[name]
    if faults and #faults > 0 then
      local fault = table.remove(faults, 1)
      return fault.status, fault.reason
    end
    local id, err = self:resolve_id(name)
    if not id then
      return err == "archive_not_configured" and "not_configured" or "unavailable", err
    end
    if type(self.fetchHandler) == "function" then
      return self.fetchHandler(name, limit)
    end
    return "ok", clone_rows(self.fetchRows[name] or {})
  end
  function port:resolve_display_name(rankKey)
    self.nameCalls[#self.nameCalls + 1] = rankKey
    if type(self.nameHandler) == "function" then
      return self.nameHandler(rankKey)
    end
    local result = self.nameResults[rankKey]
    if type(result) == "string" and result ~= "" and result ~= rankKey then
      return "ok", result
    end
    return "unavailable", "name_not_found"
  end
  function port:get_player(accountKey)
    return self:player_ref(accountKey)
  end
  function port:spawn(fn)
    if not self.taskAvailable then
      return false
    end
    if usesTaskQueue then
      self.tasks[#self.tasks + 1] = fn
    else
      fn()
    end
    return true
  end
  function port:run_tasks()
    local guard = 0
    while self.tasks and #self.tasks > 0 do
      guard = guard + 1
      assert(guard <= 1000, "task queue did not drain")
      local batch = self.tasks
      self.tasks = {}
      for _, fn in ipairs(batch) do
        fn()
      end
    end
  end
  function port:count_writes(name)
    local count = 0
    for _, call in ipairs(self.writeCalls) do
      if name == nil or call.name == name then
        count = count + 1
      end
    end
    return count
  end
  return port
end

return m3_test_helpers
