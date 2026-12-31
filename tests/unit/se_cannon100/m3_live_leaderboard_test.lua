local bounty_rules = require("common.domain.bounty_rules")
local live_leaderboard = require("server.rules.live_leaderboard")

describe("M3 赏格倍率、五榜定义与六称号纯规则", function()
  it("五榜顺序、九列清单与六称号常量精确匹配规格", function()
    assert.are.same(
      { "bounty", "reward", "kills", "net_kills", "max_streak" },
      bounty_rules.BOARD_ORDER
    )
    assert.are.same({
      bounty = "海贼王",
      reward = "赏金收割王",
      kills = "纵横四海",
      net_kills = "制霸七武海",
      max_streak = "超神",
    }, bounty_rules.TITLE_BY_BOARD)
    assert.are.equal("称号终结者", bounty_rules.TERMINATOR_TITLE)
    assert.are.equal("待复活", bounty_rules.PENDING_REVIVE_LABEL)
    assert.are.same({
      "rank",
      "playerId",
      "level",
      "kills",
      "netKills",
      "maxStreak",
      "deaths",
      "earnedBounty",
      "currentBounty",
    }, bounty_rules.COLUMNS)
  end)

  it("赏格倍率分段公式覆盖 0 至 12 连杀并精确匹配满级赏格表", function()
    local expectedMultipliers = {
      [0] = 1,
      [1] = 1,
      [2] = 1.5,
      [3] = 2,
      [4] = 2.5,
      [5] = 3,
      [6] = 3.5,
      [7] = 4,
      [8] = 4.5,
      [9] = 5,
      [10] = 10,
      [11] = 11,
      [12] = 12,
    }
    local expectedMaxLevelBounty = {
      [0] = 1100,
      [1] = 1100,
      [2] = 1650,
      [3] = 2200,
      [4] = 2750,
      [5] = 3300,
      [6] = 3850,
      [7] = 4400,
      [8] = 4950,
      [9] = 5500,
      [10] = 11000,
      [11] = 12100,
      [12] = 13200,
    }
    for streak = 0, 12 do
      assert.are.equal(expectedMultipliers[streak], bounty_rules.bounty_multiplier(streak))
      assert.are.equal(expectedMaxLevelBounty[streak], bounty_rules.current_bounty(32, streak))
    end
    assert.are.equal(60, bounty_rules.current_bounty(1, 0))
    assert.are.equal(60, bounty_rules.current_bounty(1, 1))
    assert.are.equal(90, bounty_rules.current_bounty(1, 2))
    assert.are.equal(1100, bounty_rules.current_bounty(32, -3))
  end)

  it("红名、超神体积倍率、提示模板与船顶称号顺序符合规格", function()
    assert.is_false(bounty_rules.is_red_name(4))
    assert.is_true(bounty_rules.is_red_name(5))
    assert.is_false(bounty_rules.is_godlike(9))
    assert.is_true(bounty_rules.is_godlike(10))
    assert.are.equal(1, bounty_rules.volume_scale(9))
    assert.are.equal(1.5, bounty_rules.volume_scale(10))
    assert.are.equal(1.5, bounty_rules.volume_scale(11))
    assert.are.equal(1, bounty_rules.axis_scale(9))
    assert.is_true(math.abs(bounty_rules.axis_scale(10) - 1.1447142425533) < 1e-9)

    local p1 = bounty_rules.streak_presentation(1)
    assert.are.equal("击杀！", p1.prompt)
    assert.is_nil(p1.broadcastTemplate)
    local p4 = bounty_rules.streak_presentation(4)
    assert.are.equal("四杀", p4.prompt)
    assert.is_nil(p4.broadcastTemplate)
    local p5 = bounty_rules.streak_presentation(5)
    assert.are.equal("五杀", p5.prompt)
    assert.are.equal("streak_multiplier", p5.broadcastTemplate)
    local p7 = bounty_rules.streak_presentation(7)
    assert.are.equal("streak_multiplier", p7.broadcastTemplate)
    local p10 = bounty_rules.streak_presentation(10)
    assert.are.equal("超神", p10.prompt)
    assert.are.equal("godlike", p10.broadcastTemplate)

    assert.are.same(
      { "海贼王", "纵横四海", "超神", "称号终结者" },
      bounty_rules.order_ship_titles({ max_streak = true, bounty = true, kills = true }, true)
    )
    assert.are.same(
      { "赏金收割王" },
      bounty_rules.order_ship_titles({ "reward" }, false)
    )
  end)
end)

describe("M3 服务端内存态实时五榜轮换与零泄漏", function()
  it("超过 1,000 个测试身份轮换入场与离场腾位后立即移出旧行且无泄漏", function()
    local lb = live_leaderboard.new()
    local maxSeats = 100
    local totalIdentities = 1250
    local activeQueue = {}

    for index = 1, totalIdentities do
      local key = string.format("acc_%04d", index)
      if #activeQueue >= maxSeats then
        local leavingKey = table.remove(activeQueue, 1)
        local left = lb:leave_player(leavingKey, index * 2 - 1)
        assert.is_true(left.ok)
        assert.is_false(lb:has_player(leavingKey))
        assert.is_nil(lb:get_player_snapshot(leavingKey))
      end
      local entered = lb:enter_player({
        accountKey = key,
        playerId = "P_" .. key,
        level = 1,
      }, index * 2)
      assert.is_true(entered.ok)
      activeQueue[#activeQueue + 1] = key
    end

    assert.are.equal(maxSeats, lb:online_count())
    local bountyRows = lb:get_board(bounty_rules.BOARDS.BOUNTY)
    assert.are.equal(maxSeats, #bountyRows)
    assert.is_false(lb:has_player("acc_0001"))
    assert.is_false(lb:has_player("acc_1150"))
    assert.is_true(lb:has_player("acc_1151"))
    assert.is_true(lb:has_player("acc_1250"))

    -- 确认所有已离场身份不在任何一张实时榜中
    for _, boardId in ipairs(bounty_rules.BOARD_ORDER) do
      local rows = lb:get_board(boardId)
      assert.are.equal(maxSeats, #rows)
      for _, row in ipairs(rows) do
        local num = tonumber(row.accountKey:match("^acc_(%d+)$"))
        assert.is_true(num >= 1151 and num <= 1250)
      end
    end

    -- 重复入场同账号拒绝
    local dup = lb:enter_player({ accountKey = "acc_1250", level = 1 }, 9999)
    assert.is_false(dup.ok)
    assert.are.equal("already_online", dup.reason)

    -- 全员离场清空
    for _, key in ipairs(activeQueue) do
      local left = lb:leave_player(key, 10000)
      assert.is_true(left.ok)
    end
    assert.are.equal(0, lb:online_count())
    for _, boardId in ipairs(bounty_rules.BOARD_ORDER) do
      assert.are.same({}, lb:get_board(boardId))
      assert.is_nil(lb:get_leaders()[boardId])
    end

    local missing = lb:leave_player("acc_0001", 10001)
    assert.is_false(missing.ok)
    assert.are.equal("player_not_found", missing.reason)
  end)
end)

describe("M3 五榜九列排序、同分决胜、阵亡待复活与自损致死", function()
  it("同分先达优先、同刻按稳定账号键、1 级开场 60 授海贼王而其余榜 <=0 不授称号", function()
    local lb = live_leaderboard.new()
    assert.is_true(lb:enter_player({ accountKey = "acc_z", playerId = "Z", level = 1 }, 10).ok)
    assert.is_true(lb:enter_player({ accountKey = "acc_b", playerId = "B", level = 1 }, 20).ok)
    assert.is_true(lb:enter_player({ accountKey = "acc_a", playerId = "A", level = 1 }, 20).ok)

    local bountyBoard = lb:get_board(bounty_rules.BOARDS.BOUNTY)
    assert.are.same({ "acc_z", "acc_a", "acc_b" }, {
      bountyBoard[1].accountKey,
      bountyBoard[2].accountKey,
      bountyBoard[3].accountKey,
    })
    assert.are.equal(1, bountyBoard[1].rank)
    assert.are.equal(60, bountyBoard[1].currentBounty)
    assert.are.equal(60, bountyBoard[1].currentBountyDisplay)
    assert.is_true(bountyBoard[1].isBoardLeader)
    assert.are.equal("海贼王", bountyBoard[1].boardTitle)
    assert.are.same({ "海贼王" }, bountyBoard[1].shipTitles)
    assert.is_false(bountyBoard[2].isBoardLeader)

    local leaders = lb:get_leaders()
    assert.are.equal("acc_z", leaders.bounty.accountKey)
    assert.are.equal("海贼王", leaders.bounty.title)
    assert.is_nil(leaders.reward)
    assert.is_nil(leaders.kills)
    assert.is_nil(leaders.net_kills)
    assert.is_nil(leaders.max_streak)

    local killsBoard = lb:get_board(bounty_rules.BOARDS.KILLS)
    assert.are.same({ "acc_z", "acc_a", "acc_b" }, {
      killsBoard[1].accountKey,
      killsBoard[2].accountKey,
      killsBoard[3].accountKey,
    })
    assert.is_false(killsBoard[1].isBoardLeader)
    assert.is_nil(killsBoard[1].boardTitle)
  end)

  it("赏格同分先按击杀数降序、再按达成时刻序号与账号键升序", function()
    local lb = live_leaderboard.new()
    assert.is_true(lb:enter_player({ accountKey = "acc_a", level = 32 }, 10).ok)
    assert.is_true(lb:enter_player({ accountKey = "acc_b", level = 32 }, 20).ok)
    assert.is_true(lb:enter_player({ accountKey = "acc_c", level = 32 }, 15).ok)
    assert.is_true(lb:enter_player({ accountKey = "acc_z", level = 32 }, 25).ok)
    assert.is_true(lb:enter_player({ accountKey = "acc_y", level = 32 }, 25).ok)
    assert.is_true(lb:enter_player({ accountKey = "acc_v", level = 1 }, 21).ok)
    assert.is_true(lb:record_kill({
      deathId = "bounty_tie_kills",
      killerAccountKey = "acc_b",
      victimAccountKey = "acc_v",
      nowSeconds = 30,
    }).ok)

    local row = lb:get_player_snapshot("acc_b")
    assert.are.equal(1100, row.currentBounty)
    assert.are.equal(1, row.kills)
    local board = lb:get_board(bounty_rules.BOARDS.BOUNTY)
    assert.are.same({
      "acc_b", "acc_a", "acc_c", "acc_y", "acc_z", "acc_v",
    }, {
      board[1].accountKey,
      board[2].accountKey,
      board[3].accountKey,
      board[4].accountKey,
      board[5].accountKey,
      board[6].accountKey,
    })
    assert.are.equal("acc_b", lb:get_leaders().bounty.accountKey)
  end)

  it("赏格同分同刻按达成序号升序，后达成的小账号键不再越过先达成者", function()
    local lb = live_leaderboard.new()
    assert.is_true(lb:enter_player({ accountKey = "acc_z", level = 1 }, 10).ok)
    assert.is_true(lb:enter_player({ accountKey = "acc_a", level = 1 }, 10).ok)
    local initial = lb:get_board(bounty_rules.BOARDS.BOUNTY)
    assert.are.same({ "acc_a", "acc_z" }, { initial[1].accountKey, initial[2].accountKey })

    assert.is_true(lb:set_player_level("acc_z", 2, 20).ok)
    assert.is_true(lb:set_player_level("acc_a", 2, 20).ok)
    local board = lb:get_board(bounty_rules.BOARDS.BOUNTY)
    assert.are.equal(board[1].currentBounty, board[2].currentBounty)
    assert.are.same({ "acc_z", "acc_a" }, { board[1].accountKey, board[2].accountKey })
    assert.are.equal("acc_z", lb:get_leaders().bounty.accountKey)
  end)

  it("补房 AI 退场回收其阵亡去重记录且重放同一击沉不重复结算", function()
    local lb = live_leaderboard.new()
    assert.is_true(lb:enter_player({ accountKey = "acc_human", level = 5 }, 1).ok)
    assert.is_true(lb:enter_player({ accountKey = "production_ai_0001", level = 5 }, 2).ok)
    assert.is_true(lb:enter_player({ accountKey = "acc_victim", level = 5 }, 2).ok)
    local event = {
      deathId = "ai-victim-death",
      killerAccountKey = "acc_human",
      victimAccountKey = "production_ai_0001",
      nowSeconds = 10,
    }
    assert.is_true(lb:record_kill(event).ok)
    local aiKill = {
      deathId = "ai-killer-death",
      killerAccountKey = "production_ai_0001",
      victimAccountKey = "acc_victim",
      nowSeconds = 11,
    }
    assert.is_true(lb:record_kill(aiKill).ok)
    assert.is_not_nil(lb._processedDeaths[event.deathId])
    assert.is_not_nil(lb._processedDeaths[aiKill.deathId])

    assert.is_true(lb:leave_player("production_ai_0001", { purgeDeaths = true }).ok)
    assert.is_nil(lb._processedDeaths[event.deathId])
    assert.is_nil(lb._processedDeaths[aiKill.deathId])
    local replay = lb:record_kill(event)
    assert.is_false(replay.ok)
    assert.are.equal("player_not_found", replay.reason)
    assert.are.equal(1, lb:get_player_snapshot("acc_human").kills)
  end)

  it("自损致死计死亡且净击杀减 1，阵亡保留行显待复活并暂退出赏格榜首，全员阵亡无海贼王", function()
    local lb = live_leaderboard.new()
    assert.is_true(lb:enter_player({ accountKey = "acc_z", playerId = "Z", level = 1 }, 10).ok)
    assert.is_true(lb:enter_player({ accountKey = "acc_a", playerId = "A", level = 1 }, 20).ok)
    assert.is_true(lb:enter_player({ accountKey = "acc_b", playerId = "B", level = 1 }, 20).ok)

    local selfDead = lb:record_self_death({
      deathId = "self_1",
      accountKey = "acc_z",
      nowSeconds = 30,
    })
    assert.is_true(selfDead.ok)
    assert.is_false(selfDead.duplicate)
    assert.are.same({}, selfDead.broadcasts)

    -- 重放同 deathId 自损不重复扣减
    local replay = lb:record_self_death({
      deathId = "self_1",
      accountKey = "acc_z",
      nowSeconds = 31,
    })
    assert.is_true(replay.ok)
    assert.is_true(replay.duplicate)

    local bountyBoard = lb:get_board(bounty_rules.BOARDS.BOUNTY)
    assert.are.same({ "acc_a", "acc_b", "acc_z" }, {
      bountyBoard[1].accountKey,
      bountyBoard[2].accountKey,
      bountyBoard[3].accountKey,
    })
    assert.are.equal("acc_a", lb:get_leaders().bounty.accountKey)
    assert.are.equal("待复活", bountyBoard[3].currentBountyDisplay)
    assert.is_nil(bountyBoard[3].currentBounty)
    assert.is_false(bountyBoard[3].alive)
    assert.are.equal(1, bountyBoard[3].deaths)
    assert.are.equal(-1, bountyBoard[3].netKills)

    -- 净击杀榜允许负数，且最高 0 分不授称号
    local netBoard = lb:get_board(bounty_rules.BOARDS.NET_KILLS)
    assert.are.same({ "acc_a", "acc_b", "acc_z" }, {
      netBoard[1].accountKey,
      netBoard[2].accountKey,
      netBoard[3].accountKey,
    })
    assert.are.equal(0, netBoard[1].netKills)
    assert.are.equal(-1, netBoard[3].netKills)
    assert.is_nil(lb:get_leaders().net_kills)

    -- 其余人也阵亡后，赏格榜无人获海贼王，但行仍全部保留
    assert.is_true(lb:record_self_death({ deathId = "self_2", accountKey = "acc_a", nowSeconds = 40 }).ok)
    assert.is_true(lb:record_self_death({ deathId = "self_3", accountKey = "acc_b", nowSeconds = 41 }).ok)
    assert.is_nil(lb:get_leaders().bounty)
    assert.are.equal(3, #lb:get_board(bounty_rules.BOARDS.BOUNTY))
  end)

  it("仅数值变化时更新达成时刻，且钱包消费不影响赏金榜与主屏前五/面板本人底行视图", function()
    local lb = live_leaderboard.new()
    for i = 1, 6 do
      assert.is_true(lb:enter_player({
        accountKey = "p_" .. i,
        playerId = "P" .. i,
        level = 1,
        walletBeri = 500,
      }, i * 10).ok)
    end
    -- p_2 在 t=80 升级到 2 级（赏格 70），p_1 在 t=90 升级到 2 级（赏格 70），先达者 p_2 排前
    assert.is_true(lb:set_player_level("p_2", 2, 80).ok)
    assert.is_true(lb:set_player_level("p_1", 2, 90).ok)
    -- 重复设为相同等级不刷新达成时刻
    assert.is_true(lb:set_player_level("p_2", 2, 120).ok)
    -- 钱包变动不影响赏金榜与赏格榜
    assert.is_true(lb:apply_wallet_delta("p_2", -200).ok)
    assert.are.equal(300, lb:get_player_snapshot("p_2").walletBeri)
    assert.are.equal(0, lb:get_player_snapshot("p_2").earnedBounty)
    -- 32 级 0 杀→1 杀赏格均为 1,100 未变，不刷新赏格达成时刻
    assert.is_true(lb:enter_player({ accountKey = "early_32", level = 32 }, 150).ok)
    assert.is_true(lb:enter_player({ accountKey = "late_32", level = 32 }, 160).ok)
    assert.is_true(lb:enter_player({ accountKey = "target_1", level = 1 }, 161).ok)
    assert.is_true(lb:record_kill({
      deathId = "no_bounty_change_1kill",
      killerAccountKey = "early_32",
      victimAccountKey = "target_1",
      nowSeconds = 200,
    }).ok)
    local topBounty = lb:get_board(bounty_rules.BOARDS.BOUNTY)
    assert.are.equal("early_32", topBounty[1].accountKey)
    assert.are.equal("late_32", topBounty[2].accountKey)
    assert.is_true(lb:leave_player("early_32", 201).ok)
    assert.is_true(lb:leave_player("late_32", 202).ok)
    assert.is_true(lb:leave_player("target_1", 203).ok)

    -- 非法榜单标识显式报错
    assert.has_error(function()
      lb:get_board("nonexistent_board")
    end)

    local top5 = lb:get_top_bounty(5)
    assert.are.equal(5, #top5)
    assert.are.equal("p_2", top5[1].accountKey)
    assert.are.equal("p_1", top5[2].accountKey)

    local panel = lb:get_panel_view("p_1", bounty_rules.BOARDS.BOUNTY)
    assert.are.equal(2, panel.selfRow.rank)
    assert.are.equal("p_1", panel.selfRow.accountKey)
    assert.are.equal(5, #panel.rows)
    assert.are.equal(1, panel.rows[1].rank)
    assert.are.equal("p_2", panel.rows[1].accountKey)
    assert.are.equal(3, panel.rows[2].rank)
    assert.are.equal("p_3", panel.rows[2].accountKey)
  end)
end)

describe("M3 称号终结者授予边界与单双广播规则", function()
  it("1 连杀榜首被沉只授 1 份临时称号不触发终结广播，仅持临时称号者被沉不转授", function()
    local lb = live_leaderboard.new()
    assert.is_true(lb:enter_player({ accountKey = "victim", playerId = "V", level = 1 }, 1).ok)
    assert.is_true(lb:enter_player({ accountKey = "fodder", playerId = "F", level = 1 }, 2).ok)
    assert.is_true(lb:enter_player({ accountKey = "killer", playerId = "K", level = 1 }, 3).ok)

    local firstKill = lb:record_kill({
      deathId = "d_fodder_1",
      killerAccountKey = "victim",
      victimAccountKey = "fodder",
      nowSeconds = 10,
    })
    assert.is_true(firstKill.ok)
    assert.are.same({}, firstKill.broadcasts)

    -- victim 此时为 1 连杀且兼五榜第一
    local victimSnapBefore = lb:get_player_snapshot("victim")
    assert.are.equal(1, victimSnapBefore.streak)
    assert.are.equal(5, #victimSnapBefore.leaderBoards)

    -- killer 击沉 1 连杀榜首 victim：只授 1 份称号终结者，无任何广播
    local res = lb:record_kill({
      deathId = "d_victim_1",
      killerAccountKey = "killer",
      victimAccountKey = "victim",
      nowSeconds = 20,
    })
    assert.is_true(res.ok)
    assert.is_true(res.terminatorAwarded)
    assert.are.equal(1, res.terminatorAwardCount)
    assert.are.same({}, res.broadcasts)

    local killerSnap = lb:get_player_snapshot("killer")
    assert.is_true(killerSnap.hasTerminator)
    assert.is_false(killerSnap.isRedName)

    -- 引入更强账号接管全部五榜榜首，使 killer 仅持临时称号「称号终结者」
    assert.is_true(lb:enter_player({
      accountKey = "boss",
      playerId = "BOSS",
      level = 32,
      kills = 8,
      maxStreak = 8,
      streak = 8,
      earnedBounty = 5000,
    }, 25).ok)
    assert.is_true(lb:enter_player({ accountKey = "hunter", playerId = "H", level = 1 }, 26).ok)
    assert.are.same({}, lb:get_player_snapshot("killer").leaderBoards)
    assert.is_true(lb:get_player_snapshot("killer").hasTerminator)

    -- hunter 击沉仅持临时称号的 killer：不转授称号终结者
    local noTransfer = lb:record_kill({
      deathId = "d_killer_1",
      killerAccountKey = "hunter",
      victimAccountKey = "killer",
      nowSeconds = 30,
    })
    assert.is_true(noTransfer.ok)
    assert.is_false(noTransfer.terminatorAwarded)
    assert.are.equal(0, noTransfer.terminatorAwardCount)
    assert.are.same({}, noTransfer.broadcasts)
    assert.is_false(lb:get_player_snapshot("hunter").hasTerminator)
    assert.is_false(lb:get_player_snapshot("killer").hasTerminator)
  end)

  it("无榜首 5 连杀被沉只触发终结广播，不授临时称号，阵亡清除红名", function()
    local lb = live_leaderboard.new()
    -- boss 占领全部五榜榜首
    assert.is_true(lb:enter_player({
      accountKey = "boss",
      playerId = "BOSS",
      level = 32,
      kills = 12,
      streak = 12,
      maxStreak = 12,
      earnedBounty = 9000,
    }, 1).ok)
    -- mid 为 10 级 5 连杀红名（基础赏格 150 × 3 = 450），但不持任何五榜榜首
    assert.is_true(lb:enter_player({
      accountKey = "mid",
      playerId = "MID",
      level = 10,
      kills = 5,
      streak = 5,
      maxStreak = 5,
      earnedBounty = 300,
    }, 2).ok)
    assert.is_true(lb:enter_player({ accountKey = "hunter", playerId = "H", level = 1 }, 3).ok)

    local midBefore = lb:get_player_snapshot("mid")
    assert.is_true(midBefore.isRedName)
    assert.are.same({}, midBefore.leaderBoards)
    assert.are.equal(450, midBefore.currentBounty)

    local res = lb:record_kill({
      deathId = "d_mid_5streak",
      killerAccountKey = "hunter",
      victimAccountKey = "mid",
      nowSeconds = 40,
    })
    assert.is_true(res.ok)
    assert.is_false(res.terminatorAwarded)
    assert.are.equal(0, res.terminatorAwardCount)
    assert.is_false(lb:get_player_snapshot("hunter").hasTerminator)
    assert.is_false(lb:get_player_snapshot("mid").isRedName)

    assert.are.equal(1, #res.broadcasts)
    assert.are.equal(bounty_rules.BROADCAST_TYPES.SHUTDOWN, res.broadcasts[1].type)
    assert.are.equal("green", res.broadcasts[1].killerColor)
    assert.are.equal("red", res.broadcasts[1].victimColor)
    assert.are.equal("hunter", res.broadcasts[1].killerAccountKey)
    assert.are.equal("mid", res.broadcasts[1].victimAccountKey)
    assert.are.equal(5, res.broadcasts[1].endedStreak)
    assert.are.equal(450, res.broadcasts[1].frozenBounty)
  end)
end)

describe("M3 贯穿验收算例（32 级甲终结 11 连杀乙）与异常边界", function()
  it("完整跑通 32 级甲终结 11 连杀乙、免惩罚复活、离场重进与原阵亡回执重放零增量", function()
    local lb = live_leaderboard.new()
    assert.is_true(lb:enter_player({ accountKey = "alpha", playerId = "甲", level = 32 }, 1).ok)
    assert.is_true(lb:enter_player({ accountKey = "bravo", playerId = "乙", level = 32 }, 2).ok)

    -- 甲连沉 4 艘 1 级零连杀舰
    for i = 1, 4 do
      local fodderKey = "fodder_a_" .. i
      assert.is_true(lb:enter_player({ accountKey = fodderKey, level = 1 }, 10 + i * 2).ok)
      local killRes = lb:record_kill({
        deathId = "prep_alpha_" .. i,
        killerAccountKey = "alpha",
        victimAccountKey = fodderKey,
        nowSeconds = 11 + i * 2,
      })
      assert.is_true(killRes.ok)
      assert.are.same({}, killRes.broadcasts)
      assert.is_true(lb:leave_player(fodderKey, 11 + i * 2).ok)
    end
    -- 甲开 300 万贝里宝箱并花 100 买实心弹：钱包 240 + 300 - 100 = 440，本次赏金仍 240
    assert.is_true(lb:apply_wallet_delta("alpha", 300).ok)
    assert.is_true(lb:apply_wallet_delta("alpha", -100).ok)

    -- 乙连沉 11 艘 1 级零连杀舰
    for i = 1, 11 do
      local fodderKey = "fodder_b_" .. i
      assert.is_true(lb:enter_player({ accountKey = fodderKey, level = 1 }, 100 + i * 2).ok)
      local killRes = lb:record_kill({
        deathId = "prep_bravo_" .. i,
        killerAccountKey = "bravo",
        victimAccountKey = fodderKey,
        nowSeconds = 101 + i * 2,
      })
      assert.is_true(killRes.ok)
      if i == 5 then
        assert.are.equal(1, #killRes.broadcasts)
        assert.are.equal("streak_multiplier", killRes.broadcasts[1].template)
        assert.are.equal(3, killRes.broadcasts[1].multiplier)
      elseif i == 10 then
        assert.are.equal(1, #killRes.broadcasts)
        assert.are.equal("godlike", killRes.broadcasts[1].template)
        assert.are.equal(10, killRes.broadcasts[1].multiplier)
        assert.are.equal(1.5, killRes.broadcasts[1].volumeFactor)
      elseif i == 11 then
        assert.are.equal(1, #killRes.broadcasts)
        assert.are.equal("godlike", killRes.broadcasts[1].template)
        assert.are.equal(11, killRes.broadcasts[1].multiplier)
        assert.are.equal(12100, killRes.broadcasts[1].currentBounty)
        assert.are.equal(1.5, killRes.broadcasts[1].volumeFactor)
      end
      assert.is_true(lb:leave_player(fodderKey, 101 + i * 2).ok)
    end
    lb:drain_broadcasts()

    -- 核对起始状态：甲钱包 440 / 赏金 240 / 4 杀，乙钱包 660 / 赏金 660 / 11 杀兼五榜第一
    local alphaBefore = lb:get_player_snapshot("alpha")
    local bravoBefore = lb:get_player_snapshot("bravo")
    assert.are.equal(440, alphaBefore.walletBeri)
    assert.are.equal(240, alphaBefore.earnedBounty)
    assert.are.equal(2750, alphaBefore.currentBounty)
    assert.are.equal(660, bravoBefore.walletBeri)
    assert.are.equal(660, bravoBefore.earnedBounty)
    assert.are.equal(12100, bravoBefore.currentBounty)
    assert.are.equal(1.5, bravoBefore.volumeFactor)
    assert.are.same(bounty_rules.BOARD_ORDER, bravoBefore.leaderBoards)

    -- 时点 1：甲击沉乙
    local killBravo = lb:record_kill({
      deathId = "death_bravo_11streak",
      killerAccountKey = "alpha",
      victimAccountKey = "bravo",
      nowSeconds = 200,
    })
    assert.is_true(killBravo.ok)
    assert.is_false(killBravo.duplicate)
    assert.are.equal(11, killBravo.frozenVictim.streak)
    assert.are.equal(12100, killBravo.frozenVictim.bounty)
    assert.are.same(bounty_rules.BOARD_ORDER, killBravo.frozenVictim.leaderBoards)
    assert.is_true(killBravo.terminatorAwarded)
    assert.are.equal(1, killBravo.terminatorAwardCount)
    assert.are.equal(12100, killBravo.reward.beri)
    assert.are.equal(0, killBravo.reward.xpQuarters)

    -- 双广播顺序：先终结 11 杀，再播 5 连杀 3 倍赏格
    assert.are.equal(2, #killBravo.broadcasts)
    local b1, b2 = killBravo.broadcasts[1], killBravo.broadcasts[2]
    assert.are.equal(bounty_rules.BROADCAST_TYPES.SHUTDOWN, b1.type)
    assert.are.equal("green", b1.killerColor)
    assert.are.equal("red", b1.victimColor)
    assert.are.equal(11, b1.endedStreak)
    assert.are.equal(12100, b1.frozenBounty)
    assert.are.equal(bounty_rules.BROADCAST_TYPES.STREAK, b2.type)
    assert.are.equal("streak_multiplier", b2.template)
    assert.are.equal(5, b2.streak)
    assert.are.equal(3, b2.multiplier)
    assert.are.equal(3300, b2.currentBounty)
    assert.is_true(b1.seq < b2.seq)

    local alphaAfterKill = lb:get_player_snapshot("alpha")
    assert.are.equal(5, alphaAfterKill.kills)
    assert.are.equal(5, alphaAfterKill.netKills)
    assert.are.equal(5, alphaAfterKill.streak)
    assert.are.equal(5, alphaAfterKill.maxStreak)
    assert.are.equal(12340, alphaAfterKill.earnedBounty)
    assert.are.equal(12540, alphaAfterKill.walletBeri)
    assert.are.equal(3300, alphaAfterKill.currentBounty)
    assert.are.equal(0, alphaAfterKill.xpQuarters)
    assert.is_true(alphaAfterKill.isRedName)
    assert.is_true(alphaAfterKill.hasTerminator)

    local bravoDead = lb:get_player_snapshot("bravo")
    assert.is_false(bravoDead.alive)
    assert.is_nil(bravoDead.currentBounty)
    assert.are.equal("待复活", bravoDead.currentBountyDisplay)
    assert.is_false(bravoDead.isRedName)
    assert.is_false(bravoDead.hasTerminator)
    assert.are.equal(1, bravoDead.volumeFactor)
    assert.are.equal(1, bravoDead.deaths)
    assert.are.equal(10, bravoDead.netKills)
    assert.are.equal(11, bravoDead.maxStreak)

    -- 时点 2：乙免惩罚复活
    local revived = lb:revive_player({
      accountKey = "bravo",
      mode = "no_penalty",
      nowSeconds = 210,
    })
    assert.is_true(revived.ok)
    assert.are.equal(32, revived.level)
    assert.are.equal(1100, revived.currentBounty)

    local bravoRevived = lb:get_player_snapshot("bravo")
    assert.is_true(bravoRevived.alive)
    assert.are.equal(0, bravoRevived.streak)
    assert.are.equal(11, bravoRevived.maxStreak)
    assert.are.equal(1, bravoRevived.deaths)
    assert.are.equal(10, bravoRevived.netKills)
    assert.are.equal(1100, bravoRevived.currentBounty)
    assert.are.equal(1, bravoRevived.volumeFactor)
    assert.are.equal(12100, bravoRevived.lifetimeMaxBounty)

    -- 核对五榜归属与船顶称号顺序
    local leaders = lb:get_leaders()
    assert.are.equal("alpha", leaders.bounty.accountKey)
    assert.are.equal("海贼王", leaders.bounty.title)
    assert.are.equal("alpha", leaders.reward.accountKey)
    assert.are.equal("赏金收割王", leaders.reward.title)
    assert.are.equal("bravo", leaders.kills.accountKey)
    assert.are.equal("纵横四海", leaders.kills.title)
    assert.are.equal("bravo", leaders.net_kills.accountKey)
    assert.are.equal("制霸七武海", leaders.net_kills.title)
    assert.are.equal("bravo", leaders.max_streak.accountKey)
    assert.are.equal("超神", leaders.max_streak.title)

    assert.are.same(
      { "海贼王", "赏金收割王", "称号终结者" },
      lb:get_player_snapshot("alpha").shipTitles
    )
    assert.are.same(
      { "纵横四海", "制霸七武海", "超神" },
      lb:get_player_snapshot("bravo").shipTitles
    )

    -- 时点 3：甲离场重进，重放原阵亡与回执零增量、零广播
    lb:drain_broadcasts()
    local alphaLeft = lb:leave_player("alpha", 220)
    assert.is_true(alphaLeft.ok)
    assert.is_false(lb:has_player("alpha"))
    assert.are.equal(12540, alphaLeft.summary.walletBeri)
    assert.are.equal(12340, alphaLeft.summary.lifetimeEarnedBounty)
    assert.are.equal("bravo", lb:get_leaders().bounty.accountKey)
    assert.are.equal("bravo", lb:get_leaders().reward.accountKey)

    local reenter = lb:enter_player({
      accountKey = "alpha",
      playerId = "甲",
      level = alphaLeft.summary.level,
      walletBeri = alphaLeft.summary.walletBeri,
      lifetimeEarnedBounty = alphaLeft.summary.lifetimeEarnedBounty,
      lifetimeMaxBounty = alphaLeft.summary.lifetimeMaxBounty,
    }, 230)
    assert.is_true(reenter.ok)

    local alphaReentered = lb:get_player_snapshot("alpha")
    assert.are.equal(0, alphaReentered.kills)
    assert.are.equal(0, alphaReentered.earnedBounty)
    assert.are.equal(0, alphaReentered.streak)
    assert.is_false(alphaReentered.hasTerminator)
    assert.is_false(alphaReentered.isRedName)
    assert.are.equal(12540, alphaReentered.walletBeri)
    assert.are.equal(12340, alphaReentered.lifetimeEarnedBounty)
    assert.are.equal(12100, lb:get_player_snapshot("bravo").lifetimeMaxBounty)

    -- 确认一次回执，再重放原阵亡与回执
    local receiptFirst = lb:record_kill_receipt({ deathId = "death_bravo_11streak", nowSeconds = 235 })
    assert.is_true(receiptFirst.ok)
    assert.is_false(receiptFirst.duplicate)
    assert.are.same({}, receiptFirst.broadcasts)

    local replayDeath = lb:record_kill({
      deathId = "death_bravo_11streak",
      killerAccountKey = "alpha",
      victimAccountKey = "bravo",
      nowSeconds = 240,
    })
    assert.is_true(replayDeath.ok)
    assert.is_true(replayDeath.duplicate)
    assert.are.same({}, replayDeath.broadcasts)

    local replayReceipt = lb:record_kill_receipt({ deathId = "death_bravo_11streak", nowSeconds = 241 })
    assert.is_true(replayReceipt.ok)
    assert.is_true(replayReceipt.duplicate)
    assert.are.same({}, replayReceipt.broadcasts)

    local alphaFinal = lb:get_player_snapshot("alpha")
    local bravoFinal = lb:get_player_snapshot("bravo")
    assert.are.equal(0, alphaFinal.kills)
    assert.are.equal(0, alphaFinal.earnedBounty)
    assert.are.equal(12540, alphaFinal.walletBeri)
    assert.are.equal(12340, alphaFinal.lifetimeEarnedBounty)
    assert.is_false(alphaFinal.hasTerminator)
    assert.are.equal(1, bravoFinal.deaths)
    assert.are.equal(12100, bravoFinal.lifetimeMaxBounty)
    assert.are.same({}, lb:peek_broadcasts())
  end)

  it("覆盖普通复活降级、死后在途弹入账不授连杀称号以及非法输入拒绝", function()
    local lb = live_leaderboard.new()
    assert.is_false(lb:enter_player({ accountKey = "", level = 1 }, 1).ok)
    assert.is_false(lb:enter_player({ accountKey = "a", level = 0 }, 1).ok)
    assert.is_false(lb:enter_player({ accountKey = "a", level = 33 }, 1).ok)

    assert.is_true(lb:enter_player({ accountKey = "a", level = 8, streak = 10, maxStreak = 10, kills = 10 }, 1).ok)
    assert.is_true(lb:enter_player({ accountKey = "b", level = 2 }, 2).ok)
    assert.is_true(lb:enter_player({ accountKey = "c", level = 1 }, 3).ok)

    -- 拒绝自杀走 record_kill 与存活者复活
    assert.are.equal("invalid_killer_equals_victim", lb:record_kill({
      deathId = "bad_self",
      killerAccountKey = "a",
      victimAccountKey = "a",
      nowSeconds = 5,
    }).reason)
    assert.are.equal("player_not_dead", lb:revive_player({ accountKey = "a", mode = "normal", nowSeconds = 5 }).reason)
    assert.are.equal("insufficient_wallet", lb:apply_wallet_delta("a", -1).reason)

    -- a 先阵亡，随后 a 的死后在途弹击沉 b
    assert.is_true(lb:record_self_death({ deathId = "a_self", accountKey = "a", nowSeconds = 10 }).ok)
    local posthumous = lb:record_kill({
      deathId = "posthumous_b",
      killerAccountKey = "a",
      victimAccountKey = "b",
      nowSeconds = 12,
    })
    assert.is_true(posthumous.ok)
    assert.is_false(posthumous.terminatorAwarded)
    local aAfter = lb:get_player_snapshot("a")
    assert.is_false(aAfter.alive)
    assert.are.equal(11, aAfter.kills)
    assert.are.equal(70, aAfter.earnedBounty)
    assert.are.equal(70, aAfter.walletBeri)
    assert.are.equal(0, aAfter.streak)
    assert.is_false(aAfter.hasTerminator)
    assert.is_false(aAfter.isRedName)

    -- 普通复活降一级至 7 级（基础赏格 120），保留 maxStreak 10，体积恢复 1
    local rev = lb:revive_player({ accountKey = "a", mode = "normal", nowSeconds = 20 })
    assert.is_true(rev.ok)
    assert.are.equal(7, rev.level)
    assert.are.equal(120, rev.currentBounty)
    local aRevived = lb:get_player_snapshot("a")
    assert.are.equal(10, aRevived.maxStreak)
    assert.are.equal(1, aRevived.volumeFactor)

    -- 对已阵亡目标 b 再次击沉被拒
    local deadTarget = lb:record_kill({
      deathId = "double_kill_b",
      killerAccountKey = "c",
      victimAccountKey = "b",
      nowSeconds = 25,
    })
    assert.is_false(deadTarget.ok)
    assert.are.equal("victim_already_dead", deadTarget.reason)
  end)

  it("死后在途弹击沉经验在普通/立即/免惩罚复活惩罚之后才入账，不被死亡惩罚清空", function()
    local lb = live_leaderboard.new()
    -- Lv.2 击沉提供 killXp=75（300 quarters），Lv.10 击沉提供 killXp=275（1,100 quarters）
    -- 1) normal 复活：Lv.8(含 100 quarters 原经验) 阵亡 -> 在途弹击沉 Lv.2(+300 quarters 挂起) -> 普通复活先降 Lv.7 且清空原经验 -> 再入账 300 quarters
    assert.is_true(lb:enter_player({ accountKey = "p_norm", level = 8, xpQuarters = 100 }, 1).ok)
    assert.is_true(lb:enter_player({ accountKey = "v_norm", level = 2 }, 2).ok)
    assert.is_true(lb:record_self_death({ deathId = "sd_norm", accountKey = "p_norm", nowSeconds = 5 }).ok)

    local killNorm = lb:record_kill({
      deathId = "post_norm",
      killerAccountKey = "p_norm",
      victimAccountKey = "v_norm",
      nowSeconds = 6,
    })
    assert.is_true(killNorm.ok)
    assert.are.equal(0, killNorm.reward.xpQuarters)
    assert.are.equal(300, killNorm.reward.deferredXpQuarters)
    -- 阵亡未复活前，等级与原经验尚未变动
    local normDead = lb:get_player_snapshot("p_norm")
    assert.are.equal(8, normDead.level)
    assert.are.equal(100, normDead.xpQuarters)

    local revNorm = lb:revive_player({ accountKey = "p_norm", mode = "normal", nowSeconds = 20 })
    assert.is_true(revNorm.ok)
    assert.are.equal(7, revNorm.level)
    assert.are.equal(300, revNorm.appliedDeferredXpQuarters)
    assert.are.equal(300, lb:get_player_snapshot("p_norm").xpQuarters)

    -- 2) instant 复活：Lv.3 阵亡 -> 在途弹击沉 Lv.10(+1,100 quarters) -> 立即复活降 Lv.2 清空原经验 -> 入账 1,100 quarters 超过 Lv.2(600 quarters) 回升 Lv.3 余 500 quarters
    assert.is_true(lb:enter_player({ accountKey = "p_inst", level = 3, xpQuarters = 200 }, 21).ok)
    assert.is_true(lb:enter_player({ accountKey = "v_inst", level = 10 }, 22).ok)
    assert.is_true(lb:record_self_death({ deathId = "sd_inst", accountKey = "p_inst", nowSeconds = 25 }).ok)
    assert.is_true(lb:record_kill({
      deathId = "post_inst",
      killerAccountKey = "p_inst",
      victimAccountKey = "v_inst",
      nowSeconds = 26,
    }).ok)
    local revInst = lb:revive_player({ accountKey = "p_inst", mode = "instant", nowSeconds = 30 })
    assert.is_true(revInst.ok)
    assert.are.equal(3, revInst.level)
    assert.are.equal(1100, revInst.appliedDeferredXpQuarters)
    assert.are.equal(500, lb:get_player_snapshot("p_inst").xpQuarters)
    assert.are.equal(bounty_rules.current_bounty(3, 0), revInst.currentBounty)

    -- 3) no_penalty 复活：Lv.5(xpQuarters=200) 阵亡 -> 在途弹击沉 Lv.2(+300 quarters) -> 免惩罚复活保留 Lv.5 和 200 quarters，再叠 300 quarters 共 500 quarters
    assert.is_true(lb:enter_player({ accountKey = "p_safe", level = 5, xpQuarters = 200 }, 31).ok)
    assert.is_true(lb:enter_player({ accountKey = "v_safe", level = 2 }, 32).ok)
    assert.is_true(lb:record_self_death({ deathId = "sd_safe", accountKey = "p_safe", nowSeconds = 35 }).ok)
    assert.is_true(lb:record_kill({
      deathId = "post_safe",
      killerAccountKey = "p_safe",
      victimAccountKey = "v_safe",
      nowSeconds = 36,
    }).ok)
    local revSafe = lb:revive_player({ accountKey = "p_safe", mode = "no_penalty", nowSeconds = 40 })
    assert.is_true(revSafe.ok)
    assert.are.equal(5, revSafe.level)
    assert.are.equal(300, revSafe.appliedDeferredXpQuarters)
    assert.are.equal(500, lb:get_player_snapshot("p_safe").xpQuarters)
  end)

  it("乱序击沉回执先于 record_kill 到达时不吞掉击沉结算，后续重放均幂等", function()
    local lb = live_leaderboard.new()
    assert.is_true(lb:enter_player({ accountKey = "k1", playerId = "K1", level = 5 }, 1).ok)
    assert.is_true(lb:enter_player({ accountKey = "v1", playerId = "V1", level = 5 }, 2).ok)

    -- 1. 回执先到（未知 deathId）：记入 pendingReceipts，不吞掉后续 record_kill
    local earlyReceipt = lb:record_kill_receipt({ deathId = "ooo_death_1", nowSeconds = 10 })
    assert.is_true(earlyReceipt.ok)
    assert.is_false(earlyReceipt.duplicate)
    assert.is_true(earlyReceipt.pending)
    assert.are.same({}, earlyReceipt.broadcasts)

    -- 重复的提前回执应幂等去重
    local dupEarlyReceipt = lb:record_kill_receipt({ deathId = "ooo_death_1", nowSeconds = 11 })
    assert.is_true(dupEarlyReceipt.ok)
    assert.is_true(dupEarlyReceipt.duplicate)
    assert.are.equal("receipt_already_processed", dupEarlyReceipt.reason)

    -- 2. 真正的 record_kill 晚到：必须正常完成全量击沉结算
    local killRes = lb:record_kill({
      deathId = "ooo_death_1",
      killerAccountKey = "k1",
      victimAccountKey = "v1",
      nowSeconds = 12,
    })
    assert.is_true(killRes.ok)
    assert.is_false(killRes.duplicate)
    assert.are.equal(bounty_rules.current_bounty(5, 0), killRes.reward.beri)
    assert.are.equal(1, lb:get_player_snapshot("k1").kills)
    assert.is_false(lb:get_player_snapshot("v1").alive)

    -- 3. 结算后再重放 record_kill 与 record_kill_receipt 均严格幂等
    local replayKill = lb:record_kill({
      deathId = "ooo_death_1",
      killerAccountKey = "k1",
      victimAccountKey = "v1",
      nowSeconds = 13,
    })
    assert.is_true(replayKill.ok)
    assert.is_true(replayKill.duplicate)
    assert.are.equal("death_already_processed", replayKill.reason)

    local lateReceipt = lb:record_kill_receipt({ deathId = "ooo_death_1", nowSeconds = 14 })
    assert.is_true(lateReceipt.ok)
    assert.is_true(lateReceipt.duplicate)
    assert.are.equal("receipt_already_processed", lateReceipt.reason)
  end)
end)
