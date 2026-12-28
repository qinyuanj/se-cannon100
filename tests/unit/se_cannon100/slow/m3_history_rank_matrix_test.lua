-- M3-B2 240 种净击杀乱序重放离线矩阵：
-- 组 A（120 组）：空键起步下 5 个净击杀修订（正→负→新高→深跌→微升）的 5! 全排列乱序提交与终态复放。
-- 组 B（120 组）：跨服已有高分正值起步下 5 个净击杀修订的 5! 全排列乱序提交、旧服滞后高分写拦截与写失败重传补更。
local history_schema = require("common.m3.history_rank_schema")
local history_sync = require("server.rules.m3.history_rank_sync")

local function generate_permutations(items)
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

local function count_strict_prefix_maxima(perm, initialRevision)
  local maxRev = initialRevision
  local accepted = 0
  for i = 1, #perm do
    if perm[i].revision > maxRev then
      maxRev = perm[i].revision
      accepted = accepted + 1
    end
  end
  return accepted
end

local function create_net_kills_store(initialEntry)
  local record = nil
  if initialEntry then
    record = {
      value = initialEntry.value,
      metas = {
        revision = tostring(initialEntry.revision),
        boardId = history_schema.BOARD_IDS.NET_KILLS,
        accountKey = initialEntry.accountKey,
      },
    }
  end

  local nonIntegerWrites = 0
  local failNext = false

  local store = {}

  function store:fail_next_once()
    failNext = true
  end

  function store:peek()
    if not record then
      return nil, nil
    end
    return record.value, record.metas
  end

  function store:non_integer_write_count()
    return nonIntegerWrites
  end

  function store.update(accountKey, transformFn)
    if failNext then
      failNext = false
      error("transient_ordered_write_error", 0)
    end
    local currentVal = record and record.value or nil
    local keyInfo = nil
    if record then
      local metasSnapshot = {}
      for k, v in pairs(record.metas) do
        metasSnapshot[k] = v
      end
      keyInfo = {
        Key = accountKey,
        Metas = metasSnapshot,
        GetMetaDatas = function()
          local out = {}
          for k, v in pairs(metasSnapshot) do
            out[k] = v
          end
          return out
        end,
      }
    end
    local nextVal, setOpts = transformFn(currentVal, keyInfo)
    if nextVal == nil then
      return nil, keyInfo
    end
    if not history_schema.is_valid_integer(nextVal) then
      nonIntegerWrites = nonIntegerWrites + 1
      error("non_integer_ordered_write", 0)
    end
    local nextMetas = {}
    if type(setOpts) == "table" and type(setOpts.Metas) == "table" then
      for k, v in pairs(setOpts.Metas) do
        nextMetas[k] = tostring(v)
      end
    end
    record = {
      value = math.floor(nextVal),
      metas = nextMetas,
    }
    return record.value, {
      Key = accountKey,
      Metas = nextMetas,
      GetMetaDatas = function()
        return nextMetas
      end,
    }
  end

  return store
end

local function submit_direct_update(store, accountKey, revision, value)
  local decisionOut = nil
  local ok, err = pcall(store.update, accountKey, function(currentValue, currentKeyInfo)
    local nextVal, setOpts, decision = history_sync.compute_ordered_update(
      history_schema.BOARD_IDS.NET_KILLS,
      currentValue,
      currentKeyInfo,
      {
        accountKey = accountKey,
        value = value,
        revision = revision,
      }
    )
    decisionOut = decision
    return nextVal, setOpts
  end)
  return ok, decisionOut, err
end

local function build_cold_start_steps()
  local stats = history_schema.new_history_stats()
  local steps = {}

  history_schema.record_kill(stats, 2) -- rev 1: +2
  steps[1] = { revision = stats.revision, value = stats.netKills }
  history_schema.record_death(stats, 3) -- rev 2: -1
  steps[2] = { revision = stats.revision, value = stats.netKills }
  history_schema.record_kill(stats, 4) -- rev 3: +3
  steps[3] = { revision = stats.revision, value = stats.netKills }
  history_schema.record_death(stats, 5) -- rev 4: -2
  steps[4] = { revision = stats.revision, value = stats.netKills }
  history_schema.record_kill(stats, 1) -- rev 5: -1
  steps[5] = { revision = stats.revision, value = stats.netKills }

  return steps
end

local function build_resume_steps()
  -- 初始主档：rev=10, totalKills=12, totalDeaths=7 => netKills=+5
  local stats = history_schema.new_history_stats({
    revision = 10,
    totalKills = 12,
    totalDeaths = 7,
  })
  local steps = {}

  history_schema.record_death(stats, 2) -- rev 11: +3
  steps[1] = { revision = stats.revision, value = stats.netKills }
  history_schema.record_death(stats, 3) -- rev 12: 0
  steps[2] = { revision = stats.revision, value = stats.netKills }
  history_schema.record_death(stats, 4) -- rev 13: -4
  steps[3] = { revision = stats.revision, value = stats.netKills }
  history_schema.record_kill(stats, 5) -- rev 14: +1
  steps[4] = { revision = stats.revision, value = stats.netKills }
  history_schema.record_death(stats, 3) -- rev 15: -2
  steps[5] = { revision = stats.revision, value = stats.netKills }

  return steps
end

describe("M3-B2 240 组净击杀乱序重放离线矩阵", function()
  it("冷启动 120 组与跨服续接 120 组共 240 种乱序重放全部收敛且精确匹配组合数学真源", function()
    local coldSteps = build_cold_start_steps()
    assert.are.same({
      { revision = 1, value = 2 },
      { revision = 2, value = -1 },
      { revision = 3, value = 3 },
      { revision = 4, value = -2 },
      { revision = 5, value = -1 },
    }, coldSteps)

    local resumeSteps = build_resume_steps()
    assert.are.same({
      { revision = 11, value = 3 },
      { revision = 12, value = 0 },
      { revision = 13, value = -4 },
      { revision = 14, value = 1 },
      { revision = 15, value = -2 },
    }, resumeSteps)

    local coldPerms = generate_permutations(coldSteps)
    local resumePerms = generate_permutations(resumeSteps)
    assert.are.equal(120, #coldPerms)
    assert.are.equal(120, #resumePerms)

    local totalCases = 0
    local passedCases = 0
    local coldAcceptedTotal = 0
    local coldStaleRejectedTotal = 0
    local coldPostReplayRejected = 0

    -- 组 A：120 组空键起步乱序重放
    for idx, perm in ipairs(coldPerms) do
      totalCases = totalCases + 1
      local accountKey = string.format("cold_%03d", idx)
      local store = create_net_kills_store(nil)
      local acceptedCount = 0
      local staleRejectedCount = 0

      for i = 1, #perm do
        local ok, decision = submit_direct_update(store, accountKey, perm[i].revision, perm[i].value)
        assert.is_true(ok)
        if decision.status == "accepted" then
          acceptedCount = acceptedCount + 1
        elseif decision.status == "rejected" and decision.reason == "stale_revision" then
          staleRejectedCount = staleRejectedCount + 1
        else
          error("unexpected decision status: " .. tostring(decision.status))
        end
      end

      local expectedAccepted = count_strict_prefix_maxima(perm, 0)
      assert.are.equal(expectedAccepted, acceptedCount)
      assert.are.equal(5 - expectedAccepted, staleRejectedCount)
      coldAcceptedTotal = coldAcceptedTotal + acceptedCount
      coldStaleRejectedTotal = coldStaleRejectedTotal + staleRejectedCount

      local finalVal, finalMetas = store:peek()
      assert.are.equal(-1, finalVal)
      assert.are.equal("5", finalMetas.revision)
      assert.are.equal(0, store:non_integer_write_count())

      -- 终态后再重放全部 5 笔旧写：100% 拒绝且终态不变
      for i = 1, #coldSteps do
        local okReplay, replayDec = submit_direct_update(
          store,
          accountKey,
          coldSteps[i].revision,
          coldSteps[i].value
        )
        assert.is_true(okReplay)
        assert.are.equal("rejected", replayDec.status)
        assert.are.equal("stale_revision", replayDec.reason)
        coldPostReplayRejected = coldPostReplayRejected + 1
      end

      local afterReplayVal, afterReplayMetas = store:peek()
      assert.are.equal(-1, afterReplayVal)
      assert.are.equal("5", afterReplayMetas.revision)
      passedCases = passedCases + 1
    end

    -- 独立组合数学真源：5! * H_5 = 120 * (137 / 60) = 274；过期拒绝 = 600 - 274 = 326
    assert.are.equal(274, coldAcceptedTotal)
    assert.are.equal(326, coldStaleRejectedTotal)
    assert.are.equal(600, coldPostReplayRejected)

    local resumeAcceptedTotal = 0
    local resumeStaleRejectedTotal = 0
    local legacyLateRejected = 0
    local faultRecoveredCount = 0

    -- 组 B：120 组跨服已有高分正值起步 + 旧服滞后高分写 + 瞬态失败重传
    for idx, perm in ipairs(resumePerms) do
      totalCases = totalCases + 1
      local accountKey = string.format("resume_%03d", idx)
      local store = create_net_kills_store({
        accountKey = accountKey,
        revision = 10,
        value = 5,
      })

      local acceptedCount = 0
      local staleRejectedCount = 0

      for i = 1, #perm do
        if i == 1 then
          -- 注入首笔瞬态写失败并验证重试后可正常收敛
          store:fail_next_once()
          local okFail = submit_direct_update(store, accountKey, perm[i].revision, perm[i].value)
          assert.is_false(okFail)
          faultRecoveredCount = faultRecoveredCount + 1
        end

        local ok, decision = submit_direct_update(store, accountKey, perm[i].revision, perm[i].value)
        assert.is_true(ok)
        if decision.status == "accepted" then
          acceptedCount = acceptedCount + 1
        elseif decision.status == "rejected" and decision.reason == "stale_revision" then
          staleRejectedCount = staleRejectedCount + 1
        else
          error("unexpected decision status: " .. tostring(decision.status))
        end

        if i == 3 then
          -- 插入旧服滞后高分写（rev=10, value=+99）：必须按元数据修订号拒绝
          local okLate, lateDec = submit_direct_update(store, accountKey, 10, 99)
          assert.is_true(okLate)
          assert.are.equal("rejected", lateDec.status)
          assert.are.equal("stale_revision", lateDec.reason)
          legacyLateRejected = legacyLateRejected + 1
        end
      end

      local expectedAccepted = count_strict_prefix_maxima(perm, 10)
      assert.are.equal(expectedAccepted, acceptedCount)
      assert.are.equal(5 - expectedAccepted, staleRejectedCount)
      resumeAcceptedTotal = resumeAcceptedTotal + acceptedCount
      resumeStaleRejectedTotal = resumeStaleRejectedTotal + staleRejectedCount

      local finalVal, finalMetas = store:peek()
      assert.are.equal(-2, finalVal)
      assert.are.equal("15", finalMetas.revision)
      assert.are.equal(0, store:non_integer_write_count())
      passedCases = passedCases + 1
    end

    assert.are.equal(240, totalCases)
    assert.are.equal(240, passedCases)
    assert.are.equal(274, resumeAcceptedTotal)
    assert.are.equal(326, resumeStaleRejectedTotal)
    assert.are.equal(120, legacyLateRejected)
    assert.are.equal(120, faultRecoveredCount)
  end)
end)
