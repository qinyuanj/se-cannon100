-- M3-D1 UI 纯规则单测：金额进位、主屏多分辨率布局、五固定弹位、统计/活动/广播与船顶称号视图。

describe("M3-D1 金额严格进位与精确明细格式化", function()
  local currency = require("common.m3.currency_format")

  it("严格超过 10,000 才进位：覆盖万/亿/兆全部边界值", function()
    assert.are.equal("0 万贝里", currency.format_compact(0))
    assert.are.equal("60 万贝里", currency.format_compact(60))
    assert.are.equal("9,999 万贝里", currency.format_compact(9999))
    assert.are.equal("10,000 万贝里", currency.format_compact(10000))
    assert.are.equal("1.0001 亿贝里", currency.format_compact(10001))
    assert.are.equal("1.21 亿贝里", currency.format_compact(12100))
    assert.are.equal("10,000 亿贝里", currency.format_compact(100000000))
    assert.are.equal("1.00000001 兆贝里", currency.format_compact(100000001))
    assert.are.equal("1.0001 兆贝里", currency.format_compact(100010000))
  end)

  it("紧凑缩写与交易明细精确原值严格分离", function()
    assert.are.equal("9,999 万贝里", currency.format_exact(9999))
    assert.are.equal("10,000 万贝里", currency.format_exact(10000))
    assert.are.equal("10,001 万贝里", currency.format_exact(10001))
    assert.are.equal("100,000,000 万贝里", currency.format_exact(100000000))
    assert.are.equal("100,000,001 万贝里", currency.format_exact(100000001))
    assert.are.equal("100,010,000 万贝里", currency.format_exact(100010000))

    local pair = currency.format_pair(10001)
    assert.are.same({
      rawWan = 10001,
      unit = "yi",
      compact = "1.0001 亿贝里",
      exact = "10,001 万贝里",
    }, pair)
  end)

  it("支持负数、钻石千分位与非法输入拒绝", function()
    assert.are.equal("-10,000 万贝里", currency.format_compact(-10000))
    assert.are.equal("-1.0001 亿贝里", currency.format_compact(-10001))
    assert.are.equal("-10,001 万贝里", currency.format_exact(-10001))
    assert.are.equal("6,800 钻石", currency.format_diamond(6800))
    assert.are.equal("12,820 钻石", currency.format_diamond(12820))

    local text, err = currency.format_compact(nil)
    assert.is_nil(text)
    assert.are.equal("invalid_amount", err)

    local nanText, nanErr = currency.format_compact(0 / 0)
    assert.is_nil(nanText)
    assert.are.equal("invalid_amount", nanErr)

    local infText, infErr = currency.format_exact(math.huge)
    assert.is_nil(infText)
    assert.are.equal("invalid_amount", infErr)
  end)
end)

describe("M3-D1 完整主屏 HUD 响应式布局与五固定弹位", function()
  local hud_layout = require("client.rules.m3.hud_layout")

  it("五固定弹位顺序为实心弹(2)、霰弹(1)、链弹(3)、爆破弹(4)、燃烧弹(5)，新档默认选中第 2 格霰弹", function()
    assert.are.same({ 2, 1, 3, 4, 5 }, hud_layout.AMMO_SLOT_ORDER)
    assert.are.equal(1, hud_layout.DEFAULT_AMMO_ID)
    assert.are.equal(2, hud_layout.DEFAULT_AMMO_SLOT_INDEX)

    local view = hud_layout.build_ammo_slots({})
    assert.are.equal(5, #view.slots)
    assert.are.equal(2, view.selectedSlotIndex)
    assert.are.equal(1, view.selectedAmmoId)

    local expected = {
      { slotIndex = 1, ammoId = 2, name = "实心弹", owned = false, selected = false, fallback = false },
      { slotIndex = 2, ammoId = 1, name = "霰弹", owned = true, selected = true, fallback = false },
      { slotIndex = 3, ammoId = 3, name = "链弹", owned = false, selected = false, fallback = true },
      { slotIndex = 4, ammoId = 4, name = "爆破弹", owned = false, selected = false, fallback = false },
      { slotIndex = 5, ammoId = 5, name = "燃烧弹", owned = false, selected = false, fallback = false },
    }
    for index = 1, 5 do
      local slot = view.slots[index]
      local exp = expected[index]
      assert.are.equal(exp.slotIndex, slot.slotIndex)
      assert.are.equal(exp.ammoId, slot.ammoId)
      assert.are.equal(exp.name, slot.name)
      assert.are.equal(exp.owned, slot.owned)
      assert.are.equal(exp.selected, slot.selected)
      assert.are.equal(not exp.owned, slot.locked)
      assert.are.equal(exp.fallback, slot.isFallbackIcon)
      assert.is_truthy(type(slot.iconUri) == "string" and slot.iconUri:match("^official://image/%d+$"))
    end

    -- 已解锁燃烧弹并切换到第 5 格时，选中第 5 格；若请求未解锁弹种则回退到第 2 格霰弹
    local switched = hud_layout.build_ammo_slots({ ownedAmmo = { 1, 5 }, selectedAmmoId = 5 })
    assert.are.equal(5, switched.selectedSlotIndex)
    assert.is_true(switched.slots[5].selected)
    assert.is_false(switched.slots[2].selected)

    local fallbackSelected = hud_layout.build_ammo_slots({ ownedAmmo = { 1 }, selectedAmmoId = 4 })
    assert.are.equal(2, fallbackSelected.selectedSlotIndex)
    assert.are.equal(1, fallbackSelected.selectedAmmoId)
    assert.is_true(fallbackSelected.slots[2].selected)
  end)

  it("在 1280x720、1920x1080、2560x1440 分辨率下展开与收起态均无任何重叠且在安全边距内", function()
    local resolutions = {
      { width = 1280, height = 720 },
      { width = 1920, height = 1080 },
      { width = 2560, height = 1440 },
    }
    for _, res in ipairs(resolutions) do
      for _, collapsed in ipairs({ false, true }) do
        local layout = hud_layout.compute_layout(res.width, res.height, {
          top5Collapsed = collapsed,
        })
        local ok, violations = hud_layout.validate_layout(layout, 4)
        assert.is_true(ok, string.format(
          "%dx%d (collapsed=%s) 布局冲突: %s",
          res.width, res.height, tostring(collapsed), table.concat(violations, "; ")
        ))

        -- 顶部保留 5 个功能入口且顺序固定
        assert.are.equal(5, #layout.entries)
        assert.are.equal("btn_entryStats", layout.entries[1].name)
        assert.are.equal("btn_entryActivity", layout.entries[2].name)
        assert.are.equal("btn_entryGoldShop", layout.entries[3].name)
        assert.are.equal("btn_entryAccessoryShop", layout.entries[4].name)
        assert.are.equal("btn_entrySkinShop", layout.entries[5].name)

        -- 走马灯独立于顶部入口栏下方，且不与左上赏格前五重叠
        assert.is_true(layout.topLevel.marqueeBar.y >= layout.topLevel.topEntries.bottom)
        assert.is_false(hud_layout.rects_overlap(
          layout.topLevel.marqueeBar, layout.topLevel.top5Bounty, 4
        ))

        -- 自瞄开关严格在鱼雷按钮正上方
        assert.is_true(layout.actions.autoAimToggle.bottom <= layout.actions.fireTorpedo.y)
        assert.is_true(math.abs(
          layout.actions.autoAimToggle.centerX - layout.actions.fireTorpedo.centerX
        ) <= 1.0)

        -- 五固定弹位严格按 2,1,3,4,5 从左到右排列
        assert.are.equal(5, #layout.ammoSlots)
        for index = 1, 5 do
          assert.are.equal(hud_layout.AMMO_SLOT_ORDER[index], layout.ammoSlots[index].ammoId)
          if index > 1 then
            assert.is_true(layout.ammoSlots[index].x > layout.ammoSlots[index - 1].right)
          end
        end
      end

      -- 收起态赏格前五高度显著小于展开态
      local expanded = hud_layout.compute_layout(res.width, res.height, { top5Collapsed = false })
      local folded = hud_layout.compute_layout(res.width, res.height, { top5Collapsed = true })
      assert.is_true(folded.topLevel.top5Bounty.height < expanded.topLevel.top5Bounty.height)
    end
  end)

  it("左上赏格前五最多取前 5 名并格式化赏格与阵亡待复活状态", function()
    local rows = {}
    for index = 1, 7 do
      rows[index] = {
        rank = index,
        playerId = "p" .. index,
        displayName = "船长" .. index,
        currentBounty = index == 1 and 12100 or (1000 * (8 - index)),
        isAlive = index ~= 4,
      }
    end
    local panel = hud_layout.build_top5_bounty(rows, { collapsed = false, selfPlayerId = "p2" })
    assert.is_false(panel.collapsed)
    assert.are.equal(5, #panel.rows)
    assert.are.equal("1.21 亿贝里", panel.rows[1].bountyText)
    assert.is_true(panel.rows[2].isSelf)
    assert.are.equal("待复活", panel.rows[4].bountyText)
    assert.is_false(panel.rows[4].isAlive)
  end)
end)

describe("M3-D1 数据统计面板：本人固定底行、九列数据与历史贡献榜兜底", function()
  local stats_view = require("client.rules.m3.stats_panel_view")

  it("声明实时五榜与共用九列定义", function()
    assert.are.equal(5, #stats_view.REALTIME_TABS)
    assert.are.equal("bounty", stats_view.REALTIME_TABS[1].id)
    assert.are.equal("海贼王", stats_view.REALTIME_TABS[1].leaderTitle)
    assert.are.equal("bounty_earned", stats_view.REALTIME_TABS[2].id)
    assert.are.equal("赏金收割王", stats_view.REALTIME_TABS[2].leaderTitle)
    assert.are.equal("kills", stats_view.REALTIME_TABS[3].id)
    assert.are.equal("纵横四海", stats_view.REALTIME_TABS[3].leaderTitle)
    assert.are.equal("net_kills", stats_view.REALTIME_TABS[4].id)
    assert.are.equal("制霸七武海", stats_view.REALTIME_TABS[4].leaderTitle)
    assert.are.equal("max_streak", stats_view.REALTIME_TABS[5].id)
    assert.are.equal("超神", stats_view.REALTIME_TABS[5].leaderTitle)

    assert.are.equal(9, #stats_view.COLUMNS)
    local keys = {}
    for index = 1, #stats_view.COLUMNS do
      keys[index] = stats_view.COLUMNS[index].key
    end
    assert.are.same({
      "rank", "playerId", "level", "kills", "netKills",
      "maxStreak", "deaths", "bountyEarned", "currentBounty",
    }, keys)
  end)

  it("本人行以分隔线固定在底部并显示真实名次，滚动区移出本人且严格保留他人原排名", function()
    local rows = {
      {
        rank = 1, playerId = "p1", displayName = "红发", level = 32,
        kills = 12, netKills = 12, maxStreak = 11, deaths = 0,
        bountyEarned = 15000, currentBounty = 12100, isAlive = true,
      },
      {
        rank = 2, playerId = "p2", displayName = "白胡子", level = 28,
        kills = 9, netKills = 7, maxStreak = 6, deaths = 2,
        bountyEarned = 10000, currentBounty = 5500, isAlive = true,
      },
      {
        rank = 3, playerId = "self_u", displayName = "本人船长", level = 20,
        kills = 5, netKills = 3, maxStreak = 5, deaths = 2,
        bountyEarned = 10001, currentBounty = 3300, isAlive = true,
      },
      {
        rank = 4, playerId = "p4", displayName = "黑胡子", level = 18,
        kills = 4, netKills = -1, maxStreak = 3, deaths = 5,
        bountyEarned = 800, currentBounty = 600, isAlive = true,
      },
      {
        rank = 5, playerId = "p5", displayName = "阵亡对手", level = 15,
        kills = 2, netKills = -3, maxStreak = 2, deaths = 5,
        bountyEarned = 300, currentBounty = 0, isAlive = false,
      },
    }

    local view = stats_view.build_realtime({
      tabId = "bounty",
      rows = rows,
      selfPlayerId = "self_u",
    })

    assert.are.equal("bounty", view.tabId)
    assert.is_true(view.hasSeparator)
    assert.are.equal("panel_statsPinnedSelf", view.pinnedNodeName)
    assert.is_not_nil(view.pinnedSelfRow)
    assert.are.equal(3, view.pinnedSelfRow.rank)
    assert.are.equal("self_u", view.pinnedSelfRow.playerId)
    assert.is_true(view.pinnedSelfRow.isSelf)
    assert.is_true(view.pinnedSelfRow.pinnedBottom)
    assert.are.equal("1.0001 亿贝里", view.pinnedSelfRow.bountyEarnedText)
    assert.are.equal("10,001 万贝里", view.pinnedSelfRow.bountyEarnedExact)
    assert.are.equal("3,300 万贝里", view.pinnedSelfRow.currentBountyText)

    -- 滚动区共 4 人（移出第 3 名的本人），且名次严格保持 1, 2, 4, 5
    assert.are.equal(4, #view.scrollRows)
    assert.are.same({ 1, 2, 4, 5 }, {
      view.scrollRows[1].rank,
      view.scrollRows[2].rank,
      view.scrollRows[3].rank,
      view.scrollRows[4].rank,
    })
    assert.are.equal("1.21 亿贝里", view.scrollRows[1].currentBountyText)
    assert.are.equal("10,000 万贝里", view.scrollRows[2].bountyEarnedText)
    assert.are.equal(-1, view.scrollRows[3].netKills)
    assert.are.equal("待复活", view.scrollRows[4].currentBountyText)
    assert.is_false(view.scrollRows[4].isAlive)

    -- 若本人排名第 1，同样移出滚动区固定于底部，滚动区从第 2 名开始
    local selfFirst = stats_view.build_realtime({
      tabId = "bounty",
      rows = rows,
      selfPlayerId = "p1",
    })
    assert.are.equal(1, selfFirst.pinnedSelfRow.rank)
    assert.are.same({ 2, 3, 4, 5 }, {
      selfFirst.scrollRows[1].rank,
      selfFirst.scrollRows[2].rank,
      selfFirst.scrollRows[3].rank,
      selfFirst.scrollRows[4].rank,
    })

    -- 本人不在榜中时不显示底行与分隔线
    local absent = stats_view.build_realtime({
      tabId = "bounty",
      rows = rows,
      selfPlayerId = "spectator",
    })
    assert.is_false(absent.hasSeparator)
    assert.is_nil(absent.pinnedSelfRow)
    assert.are.equal(5, #absent.scrollRows)
  end)

  it("历史榜在贡献榜未核实前默认兜底展示历史最大赏格并保留贡献榜待核实标记", function()
    local view = stats_view.build_history({
      requestedTabId = "contribution",
      contributionVerified = false,
      selfPlayerId = "p2",
      rowsByTab = {
        max_bounty_history = {
          { rank = 1, playerId = "p1", displayName = "甲", value = 12100 },
          { rank = 2, playerId = "p2", displayName = "乙", value = 5500 },
          { rank = 3, playerId = "p3", displayName = "丙", value = 1100 },
        },
      },
    })

    assert.are.equal("contribution", view.requestedTabId)
    assert.are.equal("max_bounty_history", view.effectiveTabId)
    assert.is_true(view.fallbackApplied)
    assert.are.equal("pending_verification", view.contributionStatus)
    assert.are.equal("待核实", view.contributionBadgeText)
    assert.is_true(view.hasSeparator)
    assert.are.equal(2, view.pinnedSelfRow.rank)
    assert.are.equal("5,500 万贝里", view.pinnedSelfRow.valueText)
    assert.are.same({ 1, 3 }, { view.scrollRows[1].rank, view.scrollRows[2].rank })
    assert.are.equal("1.21 亿贝里", view.scrollRows[1].valueText)
  end)
end)

describe("M3-D1 免费活动面板视图模型（签到/分享/赞藏订/邀新/粉丝团）", function()
  local activity_view = require("client.rules.m3.activity_panel_view")

  it("七日签到、赞藏订与邀新五档奖励数值与策划真源完全一致", function()
    assert.are.same({ 100, 200, 300, 500, 700, 1000, 1500 }, activity_view.SIGN_IN_REWARDS)
    assert.are.equal(4300, activity_view.SIGN_IN_TOTAL_DIAMONDS)
    assert.are.equal(100, activity_view.DAILY_SHARE_DIAMONDS)
    assert.are.equal(100, activity_view.PERMANENT_TASK_REWARDS.like)
    assert.are.equal(150, activity_view.PERMANENT_TASK_REWARDS.favorite)
    assert.are.equal(200, activity_view.PERMANENT_TASK_REWARDS.subscribe)
    assert.are.equal(5, #activity_view.INVITE_TIERS)
    assert.are.equal(12820, activity_view.INVITE_TOTAL_DIAMONDS)
    assert.are.equal(30, activity_view.FAN_CLUB_MAX_LEVEL)
    assert.are.equal(100, activity_view.FAN_CLUB_BERI_PER_LEVEL)
  end)

  it("正确投影七日签到断签续领、订阅待核实、邀新未就绪保护与粉丝团 3 级以上待核实", function()
    local view = activity_view.build({
      diamondBalance = 6510,
      signIn = { claimedDays = 2, claimedToday = false },
      dailyShare = { claimedToday = true, totalDaysClaimed = 7 },
      permanentTasks = {
        like = { claimed = true },
        favorite = { claimed = true },
        subscribe = { claimed = false, status = "pending_verification" },
      },
      invite = {
        shareStatsReady = false,
        uniqueEnterCount = 0,
        claimedTargets = { [1] = true, [3] = true },
      },
      fanClub = {
        inFanClub = true,
        level = 5,
        claimedMaxLevel = 1,
      },
    })

    -- 七日签到：第 1-2 天已领，第 3 天今日可领，第 4-7 天锁定；图标带 gap fallback 标注
    assert.are.equal(7, #view.signIn.days)
    assert.are.equal("claimed", view.signIn.days[1].status)
    assert.are.equal("claimed", view.signIn.days[2].status)
    assert.are.equal("claimable", view.signIn.days[3].status)
    assert.are.equal(300, view.signIn.days[3].rewardDiamonds)
    assert.are.equal("locked", view.signIn.days[4].status)
    assert.is_true(view.signIn.canClaimToday)
    assert.is_true(view.signIn.isFallbackIcon)

    -- 永久任务：点赞/收藏已领，订阅保留待核实态
    assert.are.equal("claimed", view.permanentTasks[1].status)
    assert.are.equal("claimed", view.permanentTasks[2].status)
    assert.are.equal("pending_verification", view.permanentTasks[3].status)
    assert.are.equal("待核实", view.permanentTasks[3].statusLabel)
    assert.is_true(view.permanentTasks[3].isFallbackIcon)

    -- 邀新未就绪时返回的 0 不得清空已保存的 1 人/3 人已领进度
    assert.is_false(view.invite.shareStatsReady)
    assert.is_truthy(view.invite.syncNotice)
    assert.are.equal("claimed", view.invite.tiers[1].status)
    assert.are.equal("claimed", view.invite.tiers[2].status)
    assert.are.equal(1060, view.invite.claimedDiamonds)

    -- 粉丝团：已核实上限 3 级，当前 5 级且已领 1 级 → 已核实可补领 2 级（200 万贝里），4-5 级待核实
    assert.are.equal(2, view.fanClub.claimableVerifiedLevels)
    assert.are.equal(200, view.fanClub.claimableBeriWan)
    assert.are.equal("200 万贝里", view.fanClub.claimableBeriText)
    assert.is_true(view.fanClub.hasPendingVerification)
    assert.are.equal(2, view.fanClub.pendingLevelCount)

    -- 红点与 6,800 钻免费购肤缺口提示（6,510 差 290）
    assert.is_true(view.claimableCount >= 2)
    assert.are.equal(290, view.skinGoal.shortfallDiamonds)
    assert.is_false(view.skinGoal.canAfford)
  end)

  it("邀新满 5 人并领满签到/分享/赞藏订后可购 6,800 钻皮肤并余 990 钻", function()
    local view = activity_view.build({
      diamondBalance = 7790,
      signIn = { claimedDays = 7, claimedToday = true },
      dailyShare = { claimedToday = true, totalDaysClaimed = 7 },
      permanentTasks = {
        like = { claimed = true },
        favorite = { claimed = true },
        subscribe = { claimed = true, status = "ready" },
      },
      invite = {
        shareStatsReady = true,
        uniqueEnterCount = 5,
        claimedTargets = { [1] = true, [3] = true, [5] = true },
      },
      fanClub = { inFanClub = false, level = 0, claimedMaxLevel = 0 },
    })
    assert.are.equal(2340, view.invite.claimedDiamonds)
    assert.are.equal(0, view.claimableCount)
    assert.is_true(view.skinGoal.canAfford)
    assert.are.equal(0, view.skinGoal.shortfallDiamonds)
    assert.are.equal(990, view.skinGoal.remainingAfterBuy)
  end)
end)

describe("M3-D1 船顶称号样式排序与双广播走马灯视图模型", function()
  local broadcast_view = require("client.rules.m3.broadcast_banner_view")

  it("船顶五榜称号按固定顺序排列后再排临时称号，且严格比名字大 3 字号、红字金边", function()
    -- 故意乱序输入五榜称号与临时称号，验证归一化排序
    local overhead = broadcast_view.build_ship_overhead({
      displayName = "无敌舰长",
      nameFontSize = 22,
      streak = 10,
      isAlive = true,
      leaderboardTitles = { "max_streak", "kills", "bounty", "net_kills", "bounty_earned" },
      hasTerminatorTitle = true,
    })

    assert.are.equal(22, overhead.nameFontSize)
    assert.are.equal(25, overhead.titleStyle.fontSize)
    assert.are.equal(3, overhead.titleStyle.fontSizeDelta)
    assert.are.equal("#FF2B2B", overhead.titleStyle.textColor)
    assert.are.equal("#FFD54F", overhead.titleStyle.strokeColor)
    assert.is_true(overhead.titleStyle.strokeWidth > 0)
    assert.are.equal("above_name", overhead.titlePlacement)

    assert.are.equal(6, #overhead.titles)
    assert.are.same({
      "海贼王",
      "赏金收割王",
      "纵横四海",
      "制霸七武海",
      "超神",
      "称号终结者",
    }, {
      overhead.titles[1].label,
      overhead.titles[2].label,
      overhead.titles[3].label,
      overhead.titles[4].label,
      overhead.titles[5].label,
      overhead.titles[6].label,
    })
    assert.is_false(overhead.titles[1].isTemporary)
    assert.is_true(overhead.titles[6].isTemporary)
    assert.is_true(overhead.isRedName)
    assert.is_true(overhead.isGodlikeScale)
    assert.are.equal(1.5, overhead.scaleMultiplier)

    -- 阵亡时清除红名、临时称号与赏格榜首，但保留其余四榜称号
    local deadOverhead = broadcast_view.build_ship_overhead({
      displayName = "阵亡榜首",
      nameFontSize = 20,
      streak = 11,
      isAlive = false,
      leaderboardTitles = { "bounty", "max_streak" },
      hasTerminatorTitle = true,
    })
    assert.is_false(deadOverhead.isRedName)
    assert.is_false(deadOverhead.isGodlikeScale)
    assert.are.equal(1, #deadOverhead.titles)
    assert.are.equal("超神", deadOverhead.titles[1].label)
  end)

  it("32 级甲终结 11 连杀乙时先播终结广播（绿击沉者红目标）再播新连杀广播", function()
    local banners = broadcast_view.build_kill_broadcasts({
      killerName = "甲",
      killerStreak = 5,
      victimName = "乙",
      victimFrozenStreak = 11,
      victimFrozenBountyWan = 12100,
    })

    assert.are.equal(2, #banners)

    -- [1] 终结广播：绿色标击沉者、红色标目标、金色标冻结赏格
    local ended = banners[1]
    assert.are.equal("streak_ended", ended.kind)
    assert.are.equal("1.21 亿贝里", ended.bountyText)
    assert.are.equal("12,100 万贝里", ended.bountyExact)
    assert.are.equal("甲", ended.segments[1].text)
    assert.are.equal("#4CE88A", ended.segments[1].color)
    assert.are.equal("killer", ended.segments[1].role)
    assert.are.equal("乙", ended.segments[3].text)
    assert.are.equal("#FF4D4F", ended.segments[3].color)
    assert.are.equal("victim", ended.segments[3].role)

    -- [2] 新连杀广播：5 连杀 3 倍赏格
    local milestone = banners[2]
    assert.are.equal("streak_milestone", milestone.kind)
    assert.are.equal("penta_plus", milestone.template)
    assert.are.equal(5, milestone.streak)
    assert.are.equal(3, milestone.multiplier)
    assert.is_truthy(milestone.plainText:find("5 连杀", 1, true))
    assert.is_truthy(milestone.plainText:find("3 倍", 1, true))
  end)

  it("覆盖单边边界（1 杀榜首无广播、无榜首 5 杀仅终结广播、10/11 杀超神模板）与走马灯队列步进", function()
    local noBanner = broadcast_view.build_kill_broadcasts({
      killerName = "新手",
      killerStreak = 1,
      victimName = "一杀海贼王",
      victimFrozenStreak = 1,
      victimFrozenBountyWan = 60,
    })
    assert.are.equal(0, #noBanner)

    local endOnly = broadcast_view.build_kill_broadcasts({
      killerName = "反杀者",
      killerStreak = 2,
      victimName = "五杀红名",
      victimFrozenStreak = 5,
      victimFrozenBountyWan = 3300,
    })
    assert.are.equal(1, #endOnly)
    assert.are.equal("streak_ended", endOnly[1].kind)

    local godlike = broadcast_view.build_kill_broadcasts({
      killerName = "海皇",
      killerStreak = 11,
      victimName = "普通船",
      victimFrozenStreak = 0,
      victimFrozenBountyWan = 60,
    })
    assert.are.equal(1, #godlike)
    assert.are.equal("godlike", godlike[1].template)
    assert.are.equal(11, godlike[1].multiplier)

    -- 走马灯 FIFO 队列步进：先播终结广播，4 秒后切换为新连杀广播，再 4 秒后排空
    local queue = broadcast_view.new_queue({ durationSeconds = 4.0 })
    broadcast_view.enqueue_kill_event(queue, {
      killerName = "甲",
      killerStreak = 5,
      victimName = "乙",
      victimFrozenStreak = 11,
      victimFrozenBountyWan = 12100,
    })
    assert.are.equal("streak_ended", broadcast_view.current_banner(queue).kind)
    broadcast_view.step_queue(queue, 3.5)
    assert.are.equal("streak_ended", broadcast_view.current_banner(queue).kind)
    broadcast_view.step_queue(queue, 0.5)
    assert.are.equal("streak_milestone", broadcast_view.current_banner(queue).kind)
    broadcast_view.step_queue(queue, 4.0)
    assert.is_nil(broadcast_view.current_banner(queue))
  end)
end)
