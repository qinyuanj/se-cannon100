-- M3 测试共享辅助模块：确定性全排列生成器与 OrderedDataStore 离线替身。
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

local function clone_flat_metas(metas)
  local copy = {}
  for k, v in pairs(metas) do
    copy[k] = v
  end
  return copy
end

---构造离线 OrderedDataStore 替身，支持故障注入、初始预置与非整数写守卫计数。
---@param boardId string
---@param opts? table
---@return table
function m3_test_helpers.make_ordered_store_stub(boardId, opts)
  assert(type(boardId) == "string" and #boardId > 0, "boardId required")
  opts = type(opts) == "table" and opts or {}

  local sharedLog = opts.sharedLog
  local nowRef = opts.nowRef
  local records = {}
  local faults = {}
  local nonIntegerWrites = 0

  if type(opts.initialEntry) == "table" then
    local init = opts.initialEntry
    assert(type(init.accountKey) == "string" and #init.accountKey > 0, "initialEntry.accountKey required")
    records[init.accountKey] = {
      value = math.floor(init.value),
      metas = {
        revision = tostring(init.revision),
        boardId = boardId,
        accountKey = init.accountKey,
      },
    }
  end

  local store = {
    boardId = boardId,
    records = records,
    updateCalls = 0,
  }

  function store:queue_fault(accountKey, message)
    assert(type(accountKey) == "string" and #accountKey > 0, "accountKey required")
    faults[accountKey] = faults[accountKey] or {}
    local list = faults[accountKey]
    list[#list + 1] = message or "ordered_datastore_unavailable"
  end

  function store:peek(accountKey)
    local entry = records[accountKey]
    if not entry then
      return nil, nil
    end
    return entry.value, clone_flat_metas(entry.metas)
  end

  function store:non_integer_write_count()
    return nonIntegerWrites
  end

  function store.update(accountKey, transformFn)
    store.updateCalls = store.updateCalls + 1
    if sharedLog then
      sharedLog[#sharedLog + 1] = {
        boardId = boardId,
        accountKey = accountKey,
        atSeconds = nowRef and nowRef.seconds or 0,
      }
    end
    local keyFaults = faults[accountKey]
    if keyFaults and #keyFaults > 0 then
      local msg = table.remove(keyFaults, 1)
      error(msg, 0)
    end

    local existing = records[accountKey]
    local currentValue = existing and existing.value or nil
    local keyInfo = nil
    if existing then
      local metasCopy = clone_flat_metas(existing.metas)
      keyInfo = {
        Key = accountKey,
        Metas = metasCopy,
        GetMetaDatas = function()
          return clone_flat_metas(metasCopy)
        end,
      }
    end

    local nextValue, setOptions = transformFn(currentValue, keyInfo)
    if nextValue == nil then
      return nil, keyInfo
    end
    if not history_schema.is_valid_integer(nextValue) then
      nonIntegerWrites = nonIntegerWrites + 1
      error("OrderedDataStore 仅接受合法整数写入，实际=" .. tostring(nextValue), 0)
    end

    local nextMetas = {}
    if type(setOptions) == "table" and type(setOptions.Metas) == "table" then
      for k, v in pairs(setOptions.Metas) do
        nextMetas[k] = tostring(v)
      end
    end
    local intVal = math.floor(nextValue)
    records[accountKey] = {
      value = intVal,
      metas = nextMetas,
    }
    return intVal, {
      Key = accountKey,
      Metas = clone_flat_metas(nextMetas),
      GetMetaDatas = function()
        return clone_flat_metas(nextMetas)
      end,
    }
  end

  return store
end

---构造历史三榜全套离线 OrderedDataStore 替身集合。
---@param sharedLog? table
---@param nowRef? table
---@return table
function m3_test_helpers.make_three_ordered_stores(sharedLog, nowRef)
  local opts = { sharedLog = sharedLog, nowRef = nowRef }
  return {
    max_bounty = m3_test_helpers.make_ordered_store_stub(history_schema.BOARD_IDS.MAX_BOUNTY, opts),
    net_kills = m3_test_helpers.make_ordered_store_stub(history_schema.BOARD_IDS.NET_KILLS, opts),
    total_bounty = m3_test_helpers.make_ordered_store_stub(history_schema.BOARD_IDS.TOTAL_BOUNTY, opts),
  }
end

return m3_test_helpers
