local history_schema = require("common.m3.history_rank_schema")
local history_sync = require("server.rules.m3.history_rank_sync")

local function make_ordered_store_stub(boardId, sharedLog, nowRef)
  local records = {}
  local faults = {}
  local store = {
    boardId = boardId,
    records = records,
    updateCalls = 0,
  }

  function store:queue_fault(accountKey, message)
    faults[accountKey] = faults[accountKey] or {}
    local list = faults[accountKey]
    list[#list + 1] = message or "ordered_datastore_unavailable"
  end

  function store:peek(accountKey)
    local entry = records[accountKey]
    if not entry then
      return nil, nil
    end
    local metasCopy = {}
    for k, v in pairs(entry.metas) do
      metasCopy[k] = v
    end
    return entry.value, metasCopy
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
      local metasCopy = {}
      for k, v in pairs(existing.metas) do
        metasCopy[k] = v
      end
      keyInfo = {
        Key = accountKey,
        Metas = metasCopy,
        GetMetaDatas = function()
          local out = {}
          for k, v in pairs(metasCopy) do
            out[k] = v
          end
          return out
        end,
      }
    end
    local nextValue, setOptions = transformFn(currentValue, keyInfo)
    if nextValue == nil then
      return nil, keyInfo
    end
    assert(
      history_schema.is_valid_integer(nextValue),
      "OrderedDataStore 仅接受合法整数写入，实际=" .. tostring(nextValue)
    )
    local nextMetas = {}
    if type(setOptions) == "table" and type(setOptions.Metas) == "table" then
      for k, v in pairs(setOptions.Metas) do
        nextMetas[k] = tostring(v)
      end
    end
    records[accountKey] = {
      value = math.floor(nextValue),
      metas = nextMetas,
    }
    return math.floor(nextValue), {
      Key = accountKey,
      Metas = nextMetas,
      GetMetaDatas = function()
        return nextMetas
      end,
    }
  end

  return store
end

local function make_three_stores(sharedLog, nowRef)
  return {
    max_bounty = make_ordered_store_stub("max_bounty", sharedLog, nowRef),
    net_kills = make_ordered_store_stub("net_kills", sharedLog, nowRef),
    total_bounty = make_ordered_store_stub("total_bounty", sharedLog, nowRef),
  }
end

describe("M3 历史三榜 Schema 与主档统计规则", function()
  it("定义三项独立有序存储历史榜且均不授实时称号", function()
    assert.are.same({ "max_bounty", "net_kills", "total_bounty" }, history_schema.BOARD_ORDER)

    local maxBounty = history_schema.get_board_spec(history_schema.BOARD_IDS.MAX_BOUNTY)
    local netKills = history_schema.get_board_spec(history_schema.BOARD_IDS.NET_KILLS)
    local totalBounty = history_schema.get_board_spec(history_schema.BOARD_IDS.TOTAL_BOUNTY)

    assert.are.equal(history_schema.UPDATE_MODE.HIGH_WATERMARK, maxBounty.updateMode)
    assert.is_false(maxBounty.allowNegative)
    assert.is_false(maxBounty.grantsRealtimeTitle)

    assert.are.equal(history_schema.UPDATE_MODE.LATEST_BY_REVISION, netKills.updateMode)
    assert.is_true(netKills.allowNegative)
    assert.is_false(netKills.grantsRealtimeTitle)

    assert.are.equal(history_schema.UPDATE_MODE.HIGH_WATERMARK, totalBounty.updateMode)
    assert.is_false(totalBounty.allowNegative)
    assert.is_false(totalBounty.grantsRealtimeTitle)

    assert.are_not.equal(maxBounty.storeName, netKills.storeName)
    assert.are_not.equal(maxBounty.storeName, totalBounty.storeName)
    assert.are_not.equal(netKills.storeName, totalBounty.storeName)
    for _, spec in ipairs({ maxBounty, netKills, totalBounty }) do
      assert.is_truthy(spec.storeName:match("^[%w_]+$"))
      assert.is_true(#spec.storeName <= 50)
    end
  end)

  it("严格校验 OrderedDataStore 整数值边界并按榜区分负值许可", function()
    assert.is_true(history_schema.validate_board_value("max_bounty", 0))
    assert.is_true(history_schema.validate_board_value("max_bounty", 12100))
    assert.is_false(history_schema.validate_board_value("max_bounty", -1))
    assert.is_false(history_schema.validate_board_value("max_bounty", 12.5))
    assert.is_false(history_schema.validate_board_value("max_bounty", 0 / 0))
    assert.is_false(history_schema.validate_board_value("max_bounty", math.huge))
    assert.is_false(history_schema.validate_board_value("max_bounty", "100"))

    assert.is_true(history_schema.validate_board_value("net_kills", 0))
    assert.is_true(history_schema.validate_board_value("net_kills", 15))
    assert.is_true(history_schema.validate_board_value("net_kills", -42))
    assert.is_false(history_schema.validate_board_value("net_kills", -1.5))

    assert.is_true(history_schema.validate_board_value("total_bounty", 0))
    assert.is_false(history_schema.validate_board_value("total_bounty", -10))
    assert.is_false(history_schema.validate_board_value("unknown_board", 10))
  end)

  it("历史最大赏格与累计赏金仅取新高，累计净击杀允许下降，且消费宝箱充值不计入累计赏金", function()
    local stats = history_schema.new_history_stats()
    assert.are.equal(0, stats.revision)
    assert.are.equal(0, stats.maxBounty)
    assert.are.equal(0, stats.netKills)
    assert.are.equal(0, stats.totalBounty)

    local r1 = history_schema.observe_bounty(stats, 3300)
    assert.is_true(r1.changed)
    assert.are.equal(1, stats.revision)
    assert.are.equal(3300, stats.maxBounty)
    assert.is_true(stats.dirtyBoards.max_bounty)

    -- 低于或等于峰值的赏格不覆盖新高、不空递增修订号
    local r2 = history_schema.observe_bounty(stats, 1100)
    assert.is_false(r2.changed)
    assert.are.equal(1, stats.revision)
    assert.are.equal(3300, stats.maxBounty)

    local r3 = history_schema.observe_bounty(stats, 12100)
    assert.is_true(r3.changed)
    assert.are.equal(2, stats.revision)
    assert.are.equal(12100, stats.maxBounty)

    -- 累计赏金只计已确认击沉赏金，排除宝箱、充值与消费
    local b1 = history_schema.record_kill_bounty(stats, 240, history_schema.BOUNTY_SOURCE.KILL)
    assert.is_true(b1.changed)
    assert.are.equal(3, stats.revision)
    assert.are.equal(240, stats.totalBounty)
    assert.is_true(stats.dirtyBoards.total_bounty)

    local chestIgnored = history_schema.record_kill_bounty(stats, 300, history_schema.BOUNTY_SOURCE.CHEST)
    assert.is_false(chestIgnored.changed)
    assert.are.equal("non_kill_bounty_source", chestIgnored.reason)

    local rechargeIgnored = history_schema.record_kill_bounty(stats, 1000, history_schema.BOUNTY_SOURCE.RECHARGE)
    assert.is_false(rechargeIgnored.changed)

    local spendIgnored = history_schema.record_kill_bounty(stats, 100, history_schema.BOUNTY_SOURCE.SPEND)
    assert.is_false(spendIgnored.changed)

    assert.are.equal(3, stats.revision)
    assert.are.equal(240, stats.totalBounty)

    local b2 = history_schema.record_kill_bounty(stats, 12100, history_schema.BOUNTY_SOURCE.KILL)
    assert.is_true(b2.changed)
    assert.are.equal(4, stats.revision)
    assert.are.equal(12340, stats.totalBounty)

    -- 累计净击杀允许上升与下降（含负数）
    local k1 = history_schema.record_kill(stats, 2)
    assert.is_true(k1.changed)
    assert.are.equal(5, stats.revision)
    assert.are.equal(2, stats.totalKills)
    assert.are.equal(0, stats.totalDeaths)
    assert.are.equal(2, stats.netKills)
    assert.is_true(stats.dirtyBoards.net_kills)

    local d1 = history_schema.record_death(stats, 5)
    assert.is_true(d1.changed)
    assert.are.equal(6, stats.revision)
    assert.are.equal(2, stats.totalKills)
    assert.are.equal(5, stats.totalDeaths)
    assert.are.equal(-3, stats.netKills)
  end)

  it("元数据编码与解析兼容 DataStoreKeyInfo:GetMetaDatas 与纯表 Metas", function()
    local metas = history_schema.build_write_metadata(17, "net_kills", "acc_a")
    assert.are.equal("17", metas.revision)
    assert.are.equal("net_kills", metas.boardId)
    assert.are.equal("acc_a", metas.accountKey)

    local keyInfoWithMethod = {
      GetMetaDatas = function()
        return { revision = "17", boardId = "net_kills" }
      end,
    }
    assert.are.equal(17, history_schema.parse_meta_revision(keyInfoWithMethod))
    assert.are.equal(29, history_schema.parse_meta_revision({ Metas = { revision = "29" } }))
    assert.are.equal(42, history_schema.parse_meta_revision({ revision = 42 }))
    assert.is_nil(history_schema.parse_meta_revision(nil))
    assert.is_nil(history_schema.parse_meta_revision({ Metas = { revision = "bad" } }))
    assert.is_nil(history_schema.parse_meta_revision({ Metas = { revision = "-5" } }))
    assert.is_nil(history_schema.parse_meta_revision({ Metas = { revision = "3.5" } }))
  end)

  it("贡献榜口径未核实前默认展示历史最大赏格，保留待核实状态与原始统计；核实后切换贡献榜", function()
    local maxEntries = {
      { accountKey = "p1", value = 12100, ranking = 1 },
      { accountKey = "p2", value = 5500, ranking = 2 },
    }
    local rawContrib = {
      { rank_key = "p2", score = 999, ranking = 1 },
    }
    local rawStats = history_schema.new_history_stats({
      revision = 9,
      totalKills = 12,
      totalDeaths = 4,
      maxBounty = 12100,
      totalBounty = 20000,
    })

    local defaultView = history_schema.resolve_default_history_view({
      maxBountyEntries = maxEntries,
      contributionEntries = rawContrib,
      rawStats = rawStats,
    })
    assert.are.equal(history_schema.CONTRIBUTION_BOARD_ID, defaultView.requestedBoardId)
    assert.are.equal(history_schema.BOARD_IDS.MAX_BOUNTY, defaultView.activeBoardId)
    assert.is_true(defaultView.fallbackApplied)
    assert.are.equal(history_schema.CONTRIBUTION_STATUS.PENDING_VERIFICATION, defaultView.contributionStatus)
    assert.is_true(defaultView.pendingVerification)
    assert.is_false(defaultView.grantsRealtimeTitle)
    assert.are.equal(600, defaultView.embedRankMaxDelaySeconds)
    assert.are.same(maxEntries, defaultView.entries)
    assert.are.same(rawContrib, defaultView.rawContributionEntries)
    assert.are.equal(12100, defaultView.rawStats.maxBounty)
    assert.are.equal(8, defaultView.rawStats.netKills)

    -- 核实完成后按贡献榜展示且不再兜底
    local verifiedView = history_schema.resolve_default_history_view({
      requestedBoardId = history_schema.CONTRIBUTION_BOARD_ID,
      contributionStatus = history_schema.CONTRIBUTION_STATUS.VERIFIED,
      maxBountyEntries = maxEntries,
      contributionEntries = rawContrib,
      rawStats = rawStats,
    })
    assert.are.equal(history_schema.CONTRIBUTION_BOARD_ID, verifiedView.activeBoardId)
    assert.is_false(verifiedView.fallbackApplied)
    assert.are.equal(history_schema.CONTRIBUTION_STATUS.VERIFIED, verifiedView.contributionStatus)
    assert.is_false(verifiedView.pendingVerification)
    assert.are.same(rawContrib, verifiedView.entries)

    -- 显式选择累计净击杀时不走贡献榜兜底，但保留待核实状态标记
    local netView = history_schema.resolve_default_history_view({
      requestedBoardId = history_schema.BOARD_IDS.NET_KILLS,
      entriesByBoard = {
        net_kills = { { accountKey = "p1", value = -2, ranking = 1 } },
      },
      rawStats = rawStats,
    })
    assert.are.equal(history_schema.BOARD_IDS.NET_KILLS, netView.activeBoardId)
    assert.is_false(netView.fallbackApplied)
    assert.is_true(netView.pendingVerification)
    assert.are.same({ { accountKey = "p1", value = -2, ranking = 1 } }, netView.entries)
  end)
end)

describe("M3 历史三榜 UpdateAsync 守卫", function()
  it("历史最大赏格与累计赏金仅取新高，且拒绝过期修订号与非整数写入", function()
    local nextVal, opts, decision = history_sync.compute_ordered_update("max_bounty", nil, nil, {
      accountKey = "acc_1",
      value = 3300,
      revision = 2,
    })
    assert.are.equal(3300, nextVal)
    assert.are.equal("2", opts.Metas.revision)
    assert.are.equal("max_bounty", opts.Metas.boardId)
    assert.are.equal("accepted", decision.status)

    local keyInfoRev2 = {
      GetMetaDatas = function()
        return { revision = "2", boardId = "max_bounty" }
      end,
    }

    -- 修订号更老或相等时拒绝旧写（即便数值更大也必须按元数据修订号拒绝）
    local staleVal, staleOpts, staleDecision = history_sync.compute_ordered_update(
      "max_bounty",
      3300,
      keyInfoRev2,
      { accountKey = "acc_1", value = 9900, revision = 1 }
    )
    assert.is_nil(staleVal)
    assert.is_nil(staleOpts)
    assert.are.equal("rejected", staleDecision.status)
    assert.are.equal("stale_revision", staleDecision.reason)

    -- 修订号更新但数值未创新高：不降写
    local lowerVal, lowerOpts, lowerDecision = history_sync.compute_ordered_update(
      "max_bounty",
      3300,
      keyInfoRev2,
      { accountKey = "acc_1", value = 1100, revision = 5 }
    )
    assert.is_nil(lowerVal)
    assert.is_nil(lowerOpts)
    assert.are.equal("skipped_not_higher", lowerDecision.status)

    -- 修订号更新且数值创新高：接受写入
    local higherVal, higherOpts, higherDecision = history_sync.compute_ordered_update(
      "total_bounty",
      240,
      { Metas = { revision = "3" } },
      { accountKey = "acc_1", value = 12340, revision = 4 }
    )
    assert.are.equal(12340, higherVal)
    assert.are.equal("4", higherOpts.Metas.revision)
    assert.are.equal("accepted", higherDecision.status)

    -- 非整数与负数非法输入一律拒绝
    local floatVal, _, floatDec = history_sync.compute_ordered_update(
      "total_bounty",
      nil,
      nil,
      { accountKey = "acc_1", value = 123.45, revision = 1 }
    )
    assert.is_nil(floatVal)
    assert.are.equal("rejected", floatDec.status)
    assert.are.equal("non_integer_value", floatDec.reason)

    local negVal, _, negDec = history_sync.compute_ordered_update(
      "max_bounty",
      nil,
      nil,
      { accountKey = "acc_1", value = -10, revision = 1 }
    )
    assert.is_nil(negVal)
    assert.are.equal("rejected", negDec.status)
    assert.are.equal("negative_not_allowed", negDec.reason)
  end)

  it("累计净击杀按元数据修订号允许下降为负数，同时拒绝滞后高分旧写", function()
    local keyInfoRev4 = {
      GetMetaDatas = function()
        return { revision = "4", boardId = "net_kills" }
      end,
    }

    -- rev 5 下降到 -3：允许写入，并支持自定义 buildSetOptions 桥接
    local customWrapped = nil
    local dropVal, dropOpts, dropDec = history_sync.compute_ordered_update("net_kills", 10, keyInfoRev4, {
      accountKey = "acc_2",
      value = -3,
      revision = 5,
      buildSetOptions = function(metas)
        customWrapped = { wrapped = true, metas = metas }
        return customWrapped
      end,
    })
    assert.are.equal(-3, dropVal)
    assert.are.equal(customWrapped, dropOpts)
    assert.are.equal("5", customWrapped.metas.revision)
    assert.are.equal("accepted", dropDec.status)

    -- rev 3 滞后旧写（即使数值 +20 更高）：按元数据修订号拒绝
    local keyInfoRev5 = {
      GetMetaDatas = function()
        return { revision = "5", boardId = "net_kills" }
      end,
    }
    local staleVal, staleOpts, staleDec = history_sync.compute_ordered_update("net_kills", -3, keyInfoRev5, {
      accountKey = "acc_2",
      value = 20,
      revision = 3,
    })
    assert.is_nil(staleVal)
    assert.is_nil(staleOpts)
    assert.are.equal("rejected", staleDec.status)
    assert.are.equal("stale_revision", staleDec.reason)
  end)
end)

describe("M3 历史三榜 60 秒错峰合批与百人服限流", function()
  it("同账号 60 秒内多次主档落盘合并为一次有序提交并忽略过期主档快照", function()
    local writeLog = {}
    local clock = { seconds = 100 }
    local stores = make_three_stores(writeLog, clock)
    local syncer = history_sync.new({ stores = stores })

    syncer:register_account("p_merge", clock.seconds, { staggerOffsetSeconds = 15 })
    local stats = history_schema.new_history_stats()

    -- 10 秒内高频发生 10 次变更，每次主档落盘都通知 syncer，但未到错峰时刻不应发起任何有序写
    for i = 1, 10 do
      clock.seconds = 100 + i
      history_schema.observe_bounty(stats, 1000 * i)
      history_schema.record_kill_bounty(stats, 500, history_schema.BOUNTY_SOURCE.KILL)
      history_schema.record_kill(stats, 1)
      syncer:record_committed_profile("p_merge", stats, clock.seconds)
      local tickRes = syncer:tick(clock.seconds)
      assert.are.equal(0, tickRes.attempted)
    end
    assert.are.equal(0, #writeLog)

    -- 投递一份更旧修订号的主档快照，不得覆盖已合批的最新值
    local staleSnapshot = history_schema.new_history_stats({
      revision = 2,
      totalKills = 1,
      totalDeaths = 0,
      maxBounty = 999999,
      totalBounty = 999999,
      dirtyBoards = { max_bounty = true, net_kills = true, total_bounty = true },
    })
    local accepted = syncer:record_committed_profile("p_merge", staleSnapshot, clock.seconds)
    assert.is_false(accepted)

    -- 到达错峰时刻 t=115：三榜合批各仅提交 1 次（总计 3 次，而不是 30 次）
    clock.seconds = 115
    local flushRes = syncer:tick(clock.seconds)
    assert.are.equal(3, flushRes.attempted)
    assert.are.equal(3, flushRes.succeeded)
    assert.are.equal(3, #writeLog)

    local mbVal, mbMeta = stores.max_bounty:peek("p_merge")
    local nkVal, nkMeta = stores.net_kills:peek("p_merge")
    local tbVal, tbMeta = stores.total_bounty:peek("p_merge")
    assert.are.equal(10000, mbVal)
    assert.are.equal("30", mbMeta.revision)
    assert.are.equal(10, nkVal)
    assert.are.equal("30", nkMeta.revision)
    assert.are.equal(5000, tbVal)
    assert.are.equal("30", tbMeta.revision)

    -- 再次 tick 无新变更时不产生额外写入
    clock.seconds = 175
    local idleRes = syncer:tick(clock.seconds)
    assert.are.equal(0, idleRes.attempted)
    assert.are.equal(3, #writeLog)
  end)

  it("百人服连续 3 分钟高频三榜变更下任意 60 秒滑窗有序写入速率 <=300 次/分且低于上限 530", function()
    local writeLog = {}
    local clock = { seconds = 0 }
    local stores = make_three_stores(writeLog, clock)
    local syncer = history_sync.new({ stores = stores })

    local playerCount = 100
    local statsByPlayer = {}
    for i = 1, playerCount do
      local key = string.format("player_%03d", i)
      syncer:register_account(key, 0)
      statsByPlayer[key] = history_schema.new_history_stats()
    end

    -- 模拟 240 秒（4 分钟）：前 180 秒每秒有 25 名玩家三榜全部变更，后 60 秒静默收尾
    for second = 1, 240 do
      clock.seconds = second
      if second <= 180 then
        local batchStart = ((second - 1) % 4) * 25 + 1
        for i = batchStart, batchStart + 24 do
          local key = string.format("player_%03d", i)
          local st = statsByPlayer[key]
          history_schema.observe_bounty(st, st.maxBounty + 100)
          history_schema.record_kill_bounty(st, 60, history_schema.BOUNTY_SOURCE.KILL)
          if (second + i) % 3 == 0 then
            history_schema.record_death(st, 1)
          else
            history_schema.record_kill(st, 1)
          end
          syncer:record_committed_profile(key, st, second)
        end
      end
      syncer:tick(second)
    end

    -- 检查任意 [t - 59, t] 60 秒滑窗内的实际有序写次数严格 <= 300 且 < 530
    local maxWindowWrites = 0
    for windowEnd = 1, 240 do
      local count = 0
      local windowStart = windowEnd - 59
      for _, entry in ipairs(writeLog) do
        if entry.atSeconds >= windowStart and entry.atSeconds <= windowEnd then
          count = count + 1
        end
      end
      if count > maxWindowWrites then
        maxWindowWrites = count
      end
    end
    assert.is_true(maxWindowWrites > 0)
    assert.is_true(maxWindowWrites <= history_schema.TARGET_WRITES_PER_MINUTE)
    assert.is_true(maxWindowWrites < history_schema.SCENE_WRITE_LIMIT_PER_MINUTE)

    -- 静默 60 秒后，100 名玩家的三榜最终值应全部与各自最新主档完全一致
    for i = 1, playerCount do
      local key = string.format("player_%03d", i)
      local st = statsByPlayer[key]
      local mbVal = stores.max_bounty:peek(key)
      local nkVal = stores.net_kills:peek(key)
      local tbVal = stores.total_bounty:peek(key)
      assert.are.equal(st.maxBounty, mbVal, key .. " max_bounty")
      assert.are.equal(st.netKills, nkVal, key .. " net_kills")
      assert.are.equal(st.totalBounty, tbVal, key .. " total_bounty")
    end
  end)

  it("单次写失败不阻断战斗并保留脏标记，支持离场补更与跨服重进按最新主档补更", function()
    local writeLog = {}
    local clock = { seconds = 10 }
    local stores = make_three_stores(writeLog, clock)
    local syncerA = history_sync.new({ stores = stores })

    syncerA:register_account("p_fault", clock.seconds, { staggerOffsetSeconds = 5 })
    local profileStats = history_schema.new_history_stats()
    history_schema.observe_bounty(profileStats, 5500)
    history_schema.record_kill_bounty(profileStats, 5500, history_schema.BOUNTY_SOURCE.KILL)
    history_schema.record_kill(profileStats, 3)
    history_schema.record_death(profileStats, 5) -- netKills = -2
    syncerA:record_committed_profile("p_fault", profileStats, clock.seconds)

    -- 注入 net_kills 连续两次写入失败（第一次在周期 tick，第二次在离场补更）
    stores.net_kills:queue_fault("p_fault", "503_transient_unavailable")
    stores.net_kills:queue_fault("p_fault", "503_leave_timeout")

    -- 周期提交：不得抛异常阻断战斗；max_bounty 与 total_bounty 成功清脏，net_kills 保留脏标记
    clock.seconds = 15
    local tickRes = syncerA:tick(clock.seconds)
    assert.are.equal(3, tickRes.attempted)
    assert.are.equal(2, tickRes.succeeded)
    assert.are.equal(1, tickRes.failed)

    local stateAfterFail = syncerA:get_account_state("p_fault")
    assert.is_nil(stateAfterFail.dirtyBoards.max_bounty)
    assert.is_nil(stateAfterFail.dirtyBoards.total_bounty)
    assert.is_true(stateAfterFail.dirtyBoards.net_kills)
    assert.are.equal("503_transient_unavailable", stateAfterFail.lastErrorByBoard.net_kills)

    -- 离场时按最新主档尝试补更：再次失败仍不抛错，且返回保留的脏标记供主档持久化
    clock.seconds = 25
    history_schema.record_death(profileStats, 1) -- netKills = -3, rev = 5
    local leaveRes = syncerA:on_player_leave("p_fault", profileStats, clock.seconds)
    assert.are.equal(1, leaveRes.attempted)
    assert.are.equal(1, leaveRes.failed)
    assert.is_true(leaveRes.hasPendingDirty)
    assert.is_true(leaveRes.dirtyBoards.net_kills)
    assert.is_nil(stores.net_kills:peek("p_fault"))

    -- 模拟把离场遗留的脏标记落回主档，随后在另一台新服（syncerB）跨服重进补更
    profileStats.dirtyBoards = leaveRes.dirtyBoards
    profileStats.syncedRevisions = leaveRes.syncedRevisions

    local syncerB = history_sync.new({ stores = stores })
    clock.seconds = 40
    local reenterRes = syncerB:on_player_reenter("p_fault", profileStats, clock.seconds)
    assert.are.equal(1, reenterRes.attempted)
    assert.are.equal(1, reenterRes.succeeded)
    assert.are.equal(0, reenterRes.failed)
    assert.is_false(reenterRes.hasPendingDirty)

    local nkVal, nkMeta = stores.net_kills:peek("p_fault")
    assert.are.equal(-3, nkVal)
    assert.are.equal("5", nkMeta.revision)

    local metricsB = syncerB:get_metrics(clock.seconds)
    assert.are.equal(1, metricsB.totalWrites)
    assert.are.equal(1, metricsB.totalSucceeded)
    assert.are.equal(0, metricsB.dirtyAccountsCount)
    assert.are.equal(0, metricsB.dirtyBoardsCount)
  end)

  it("分钟预算触顶时推迟剩余脏榜并保留脏标记，滑窗释放后自动补更收敛", function()
    local writeLog = {}
    local clock = { seconds = 0 }
    local stores = make_three_stores(writeLog, clock)
    local syncer = history_sync.new({
      stores = stores,
      maxWritesPerMinute = 2,
      batchIntervalSeconds = 60,
      writeWindowSeconds = 60,
    })

    syncer:register_account("p_budget", 0, { staggerOffsetSeconds = 1 })
    local stats = history_schema.new_history_stats()
    history_schema.observe_bounty(stats, 3300)
    history_schema.record_kill(stats, 4)
    history_schema.record_kill_bounty(stats, 3300, history_schema.BOUNTY_SOURCE.KILL)
    syncer:record_committed_profile("p_budget", stats, 0)

    -- t=1 预算上限仅 2：应写 2 榜、推迟第 3 榜（total_bounty）并保留脏标记
    clock.seconds = 1
    local firstTick = syncer:tick(clock.seconds)
    assert.are.equal(2, firstTick.attempted)
    assert.are.equal(2, firstTick.succeeded)
    assert.are.equal(1, firstTick.deferredByBudget)
    assert.are.equal(2, firstTick.writesInWindow)
    assert.is_nil(stores.total_bounty:peek("p_budget"))

    local midState = syncer:get_account_state("p_budget")
    assert.is_true(midState.dirtyBoards.total_bounty)

    -- t=30 仍在 60 秒滑窗内，预算仍满，继续推迟不超限
    clock.seconds = 30
    local blockedTick = syncer:tick(clock.seconds)
    assert.are.equal(0, blockedTick.attempted)
    assert.are.equal(1, blockedTick.deferredByBudget)

    -- t=61 滑窗清空，剩余脏榜自动补更完成
    clock.seconds = 61
    local recoveredTick = syncer:tick(clock.seconds)
    assert.are.equal(1, recoveredTick.attempted)
    assert.are.equal(1, recoveredTick.succeeded)
    assert.are.equal(0, recoveredTick.deferredByBudget)
    assert.are.equal(3300, stores.total_bounty:peek("p_budget"))
    assert.are.equal(0, syncer:get_metrics(clock.seconds).dirtyBoardsCount)
  end)
end)
