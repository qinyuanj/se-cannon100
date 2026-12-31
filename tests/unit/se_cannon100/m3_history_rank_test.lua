local history_schema = require("common.domain.history_rank_schema")
local history_sync = require("server.rules.history_rank_sync")
local m3_helpers = require("tests.support.m3_test_helpers")

describe("M3 历史三榜 Schema 与主档统计规则", function()
  it("定义三项独立宿主自定义存档历史榜且均不授实时称号", function()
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

    assert.are.equal("se_cannon100_hist_max_bounty", maxBounty.archiveName)
    assert.are.equal("se_cannon100_hist_net_kills", netKills.archiveName)
    assert.are.equal("se_cannon100_hist_total_bounty", totalBounty.archiveName)
    assert.is_nil(maxBounty.storeName)
    for _, spec in ipairs({ maxBounty, netKills, totalBounty }) do
      assert.is_truthy(spec.archiveName:match("^[%w_]+$"))
      assert.is_true(#spec.archiveName <= 50)
    end
  end)

  it("按榜校验业务值边界，亿级净击杀用偏移量编码为自定义存档非负整数", function()
    assert.is_true(history_schema.validate_board_value("max_bounty", 0))
    assert.is_true(history_schema.validate_board_value("max_bounty", history_schema.MAX_ARCHIVE_VALUE))
    assert.is_false(history_schema.validate_board_value("max_bounty", -1))
    assert.is_false(history_schema.validate_board_value("max_bounty", history_schema.MAX_ARCHIVE_VALUE + 1))
    assert.is_false(history_schema.validate_board_value("max_bounty", 12.5))
    assert.is_false(history_schema.validate_board_value("max_bounty", 0 / 0))
    assert.is_false(history_schema.validate_board_value("max_bounty", math.huge))
    assert.is_false(history_schema.validate_board_value("max_bounty", "100"))

    assert.is_true(history_schema.validate_board_value("net_kills", 0))
    assert.is_true(history_schema.validate_board_value("net_kills", 15))
    assert.is_true(history_schema.validate_board_value("net_kills", -42))
    assert.is_true(history_schema.validate_board_value("net_kills", -history_schema.NET_KILLS_OFFSET))
    assert.is_true(history_schema.validate_board_value("net_kills", history_schema.NET_KILLS_OFFSET - 1))
    assert.is_false(history_schema.validate_board_value("net_kills", -history_schema.NET_KILLS_OFFSET - 1))
    assert.is_false(history_schema.validate_board_value("net_kills", history_schema.NET_KILLS_OFFSET))
    assert.is_false(history_schema.validate_board_value("net_kills", -1.5))

    assert.are.equal(0, history_schema.encode_board_value("net_kills", -history_schema.NET_KILLS_OFFSET))
    assert.are.equal(history_schema.NET_KILLS_OFFSET, history_schema.encode_board_value("net_kills", 0))
    assert.are.equal(history_schema.MAX_ARCHIVE_VALUE, history_schema.encode_board_value(
      "net_kills",
      history_schema.NET_KILLS_OFFSET - 1
    ))
    assert.is_nil(history_schema.encode_board_value("net_kills", history_schema.NET_KILLS_OFFSET))
    assert.are.equal(-42, history_schema.decode_board_value(
      "net_kills",
      history_schema.encode_board_value("net_kills", -42)
    ))
    assert.is_nil(history_schema.decode_board_value("max_bounty", -1))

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

    local r2 = history_schema.observe_bounty(stats, 1100)
    assert.is_false(r2.changed)
    assert.are.equal(1, stats.revision)
    assert.are.equal(3300, stats.maxBounty)

    local r3 = history_schema.observe_bounty(stats, 12100)
    assert.is_true(r3.changed)
    assert.are.equal(2, stats.revision)
    assert.are.equal(12100, stats.maxBounty)

    local b1 = history_schema.record_kill_bounty(stats, 240, history_schema.BOUNTY_SOURCE.KILL)
    assert.is_true(b1.changed)
    assert.are.equal(3, stats.revision)
    assert.are.equal(240, stats.totalBounty)
    assert.is_true(stats.dirtyBoards.total_bounty)

    local chestIgnored = history_schema.record_kill_bounty(stats, 300, history_schema.BOUNTY_SOURCE.CHEST)
    assert.is_false(chestIgnored.changed)
    assert.are.equal("non_kill_bounty_source", chestIgnored.reason)
    assert.is_false(history_schema.record_kill_bounty(stats, 1000, history_schema.BOUNTY_SOURCE.RECHARGE).changed)
    assert.is_false(history_schema.record_kill_bounty(stats, 100, history_schema.BOUNTY_SOURCE.SPEND).changed)

    assert.are.equal(3, stats.revision)
    assert.are.equal(240, stats.totalBounty)

    local b2 = history_schema.record_kill_bounty(stats, 12100, history_schema.BOUNTY_SOURCE.KILL)
    assert.is_true(b2.changed)
    assert.are.equal(4, stats.revision)
    assert.are.equal(12340, stats.totalBounty)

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

  it("贡献榜口径未核实前默认展示历史最大赏格，保留待核实状态与原始统计；核实后切换贡献榜", function()
    local maxEntries = {
      { rank_key = "p1", value = 12100 },
      { rank_key = "p2", value = 5500 },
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

    local netView = history_schema.resolve_default_history_view({
      requestedBoardId = history_schema.BOARD_IDS.NET_KILLS,
      entriesByBoard = {
        net_kills = { { rank_key = "p1", value = -2 } },
      },
      rawStats = rawStats,
    })
    assert.are.equal(history_schema.BOARD_IDS.NET_KILLS, netView.activeBoardId)
    assert.is_false(netView.fallbackApplied)
    assert.is_true(netView.pendingVerification)
    assert.are.same({ { rank_key = "p1", value = -2 } }, netView.entries)
  end)
end)

describe("M3 历史三榜 Archive 错峰合批、预算与重试", function()
  it("同账号 60 秒内多次主档落盘合并为一次提交并忽略过期主档快照", function()
    local port = m3_helpers.make_archive_port()
    local syncer = history_sync.new({ port = port })
    syncer:enter("p_merge", history_schema.new_history_stats(), 100, {
      entryId = "e1", playerRef = "p_merge", staggerOffsetSeconds = 15,
    })
    local stats = history_schema.new_history_stats()
    for i = 1, 10 do
      history_schema.observe_bounty(stats, 1000 * i)
      history_schema.record_kill_bounty(stats, 500, history_schema.BOUNTY_SOURCE.KILL)
      history_schema.record_kill(stats, 1)
      syncer:record_committed_profile("p_merge", stats, 100 + i)
      local tickRes = syncer:tick(100 + i)
      assert.are.equal(0, tickRes.attempted)
    end
    assert.are.equal(0, #port.writeCalls)

    local staleSnapshot = history_schema.new_history_stats({
      revision = 2,
      totalKills = 1,
      maxBounty = 999999,
      totalBounty = 999999,
      dirtyBoards = { max_bounty = true, net_kills = true, total_bounty = true },
    })
    assert.is_false(syncer:record_committed_profile("p_merge", staleSnapshot, 134))

    local early = syncer:tick(134)
    assert.are.equal(0, early.attempted)
    local flushRes = syncer:tick(135)
    assert.are.equal(3, flushRes.attempted)
    assert.are.equal(3, flushRes.succeeded)
    assert.are.equal(3, #port.writeCalls)
    assert.are.equal(10000, port:peek_raw("p_merge", "se_cannon100_hist_max_bounty"))
    assert.are.equal(5000, port:peek_raw("p_merge", "se_cannon100_hist_total_bounty"))
    assert.are.equal(1073741834, port:peek_raw("p_merge", "se_cannon100_hist_net_kills"))

    local idleRes = syncer:tick(195)
    assert.are.equal(0, idleRes.attempted)
    assert.are.equal(3, #port.writeCalls)
  end)

  it("已存在的更高存档值直接确认清脏而不覆盖写", function()
    local port = m3_helpers.make_archive_port()
    port:set_raw("p_high", "se_cannon100_hist_max_bounty", 500)
    port:set_raw("p_high", "se_cannon100_hist_total_bounty", 600)
    local stats = history_schema.new_history_stats({
      revision = 3,
      maxBounty = 100,
      totalBounty = 200,
      dirtyBoards = { max_bounty = true, total_bounty = true },
      boardRevisions = { max_bounty = 3, total_bounty = 3 },
    })
    local syncer = history_sync.new({ port = port })
    syncer:enter("p_high", stats, 0, {
      entryId = "e1", playerRef = "p_high", staggerOffsetSeconds = 5,
    })
    assert.are.equal(0, #port.writeCalls)
    assert.are.equal(500, port:peek_raw("p_high", "se_cannon100_hist_max_bounty"))
    assert.are.equal(600, port:peek_raw("p_high", "se_cannon100_hist_total_bounty"))
    local state = syncer:get_account_state("p_high")
    assert.is_nil(state.dirtyBoards.max_bounty)
    assert.is_nil(state.dirtyBoards.total_bounty)
  end)

  it("百人服连续 3 分钟高频变更下任意 60 秒滑窗写入速率 <=300 次/分且最终全部收敛", function()
    local port = m3_helpers.make_archive_port()
    local currentSecond = 0
    port.clock = function() return currentSecond end
    local syncer = history_sync.new({ port = port })
    local playerCount = 100
    local statsByPlayer = {}
    for i = 1, playerCount do
      local key = string.format("player_%03d", i)
      statsByPlayer[key] = history_schema.new_history_stats()
      syncer:enter(key, statsByPlayer[key], 0, {
        entryId = "entry-" .. key,
        playerRef = key,
      })
    end

    for second = 1, 240 do
      currentSecond = second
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

    local maxWindowWrites = 0
    for windowEnd = 1, 240 do
      local count = 0
      local windowStart = windowEnd - 59
      for _, entry in ipairs(port.writeCalls) do
        local at = tonumber(entry.at) or 0
        if at >= windowStart and at <= windowEnd then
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

    for i = 1, playerCount do
      local key = string.format("player_%03d", i)
      local st = statsByPlayer[key]
      assert.are.equal(st.maxBounty, port:peek_raw(key, "se_cannon100_hist_max_bounty"), key .. " max_bounty")
      assert.are.equal(
        history_schema.encode_board_value("net_kills", st.netKills),
        port:peek_raw(key, "se_cannon100_hist_net_kills"),
        key .. " net_kills"
      )
      assert.are.equal(st.totalBounty, port:peek_raw(key, "se_cannon100_hist_total_bounty"), key .. " total_bounty")
    end
    assert.are.equal(0, syncer:get_metrics(240).dirtyBoardsCount)
  end)

  it("写失败保留脏标记并按退避自动重试，不阻断其他榜且成功后停止重复写", function()
    local port = m3_helpers.make_archive_port()
    local syncer = history_sync.new({ port = port })
    syncer:enter("p_fault", history_schema.new_history_stats(), 0, {
      entryId = "e1", playerRef = "p_fault", staggerOffsetSeconds = 5,
    })
    local stats = history_schema.new_history_stats()
    history_schema.observe_bounty(stats, 5500)
    history_schema.record_kill_bounty(stats, 5500, history_schema.BOUNTY_SOURCE.KILL)
    history_schema.record_kill(stats, 3)
    history_schema.record_death(stats, 5)
    syncer:record_committed_profile("p_fault", stats, 0)
    port:queue_write_fault("p_fault", "se_cannon100_hist_net_kills", "unavailable", "transient")

    local first = syncer:tick(5)
    assert.are.equal(3, first.attempted)
    assert.are.equal(2, first.succeeded)
    assert.are.equal(1, first.failed)
    local failedState = syncer:get_account_state("p_fault")
    assert.is_nil(failedState.dirtyBoards.max_bounty)
    assert.is_nil(failedState.dirtyBoards.total_bounty)
    assert.is_true(failedState.dirtyBoards.net_kills)
    assert.are.equal("transient", failedState.lastErrorByBoard.net_kills)

    local tooEarly = syncer:tick(9)
    assert.are.equal(0, tooEarly.attempted)
    local retried = syncer:tick(10)
    assert.are.equal(1, retried.attempted)
    assert.are.equal(1, retried.succeeded)
    assert.are.equal(5500, port:peek_raw("p_fault", "se_cannon100_hist_max_bounty"))
    assert.are.equal(5500, port:peek_raw("p_fault", "se_cannon100_hist_total_bounty"))
    assert.are.equal(
      history_schema.encode_board_value("net_kills", -2),
      port:peek_raw("p_fault", "se_cannon100_hist_net_kills")
    )
    assert.are.same({}, syncer:get_account_state("p_fault").dirtyBoards)
    local writes = #port.writeCalls
    local idle = syncer:tick(70)
    assert.are.equal(0, idle.attempted)
    assert.are.equal(writes, #port.writeCalls)
  end)

  it("分钟预算触顶时推迟剩余脏榜并保留脏标记，滑窗释放后自动补更收敛", function()
    local port = m3_helpers.make_archive_port()
    local syncer = history_sync.new({
      port = port,
      maxWritesPerMinute = 2,
      batchIntervalSeconds = 60,
      writeWindowSeconds = 60,
    })
    syncer:enter("p_budget", history_schema.new_history_stats(), 0, {
      entryId = "e1", playerRef = "p_budget", staggerOffsetSeconds = 1,
    })
    local stats = history_schema.new_history_stats()
    history_schema.observe_bounty(stats, 3300)
    history_schema.record_kill(stats, 4)
    history_schema.record_kill_bounty(stats, 3300, history_schema.BOUNTY_SOURCE.KILL)
    syncer:record_committed_profile("p_budget", stats, 0)

    local firstTick = syncer:tick(1)
    assert.are.equal(2, firstTick.attempted)
    assert.are.equal(2, firstTick.succeeded)
    assert.are.equal(1, firstTick.deferredByBudget)
    assert.is_nil(port:peek_raw("p_budget", "se_cannon100_hist_total_bounty"))
    assert.is_true(syncer:get_account_state("p_budget").dirtyBoards.total_bounty)

    local blockedTick = syncer:tick(30)
    assert.are.equal(0, blockedTick.attempted)
    assert.are.equal(1, blockedTick.deferredByBudget)

    local recoveredTick = syncer:tick(61)
    assert.are.equal(1, recoveredTick.attempted)
    assert.are.equal(1, recoveredTick.succeeded)
    assert.are.equal(0, recoveredTick.deferredByBudget)
    assert.are.equal(3300, port:peek_raw("p_budget", "se_cannon100_hist_total_bounty"))
    assert.are.equal(0, syncer:get_metrics(61).dirtyBoardsCount)
  end)
end)
