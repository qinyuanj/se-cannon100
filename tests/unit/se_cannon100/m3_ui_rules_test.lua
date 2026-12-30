-- M3-D1 UI 纯规则单测：金额进位、主屏多分辨率布局、五固定弹位、统计/活动/广播与船顶称号视图。

describe("M3-D1 金额严格进位与精确明细格式化", function()
  local currency = require("common.core.currency_format")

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
  local hud_layout = require("client.rules.hud_layout")

  it("五固定弹位顺序为实心弹(2)、霰弹(1)、链弹(3)、爆破弹(4)、燃烧弹(5)，新档默认选中第 2 格霰弹", function()
    assert.are.same({ 2, 1, 3, 4, 5 }, hud_layout.AMMO_SLOT_ORDER)
    assert.are.equal(1, hud_layout.DEFAULT_AMMO_ID)
    assert.are.equal(2, hud_layout.DEFAULT_AMMO_SLOT_INDEX)

    local view = hud_layout.build_ammo_slots({})
    assert.are.equal(5, #view.slots)
    assert.are.equal(2, view.selectedSlotIndex)
    assert.are.equal(1, view.selectedAmmoId)

    local expected = {
      { slotIndex = 1, ammoId = 2, name = "实心弹", owned = false, selected = false, iconUri = "official://image/14155" },
      { slotIndex = 2, ammoId = 1, name = "霰弹", owned = true, selected = true, iconUri = "official://image/14159" },
      { slotIndex = 3, ammoId = 3, name = "链弹", owned = false, selected = false, iconUri = "custom://0h956eH2XvysX804N" },
      { slotIndex = 4, ammoId = 4, name = "爆破弹", owned = false, selected = false, iconUri = "official://image/14185" },
      { slotIndex = 5, ammoId = 5, name = "燃烧弹", owned = false, selected = false, iconUri = "official://image/14181" },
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
      assert.is_false(slot.isFallbackIcon)
      assert.are.equal(exp.iconUri, slot.iconUri)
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

  it("#79/#129 发布态赏格前五、货币条与奖励区避开返回键、默认商城与系统警告图标，且满足防失真与共轴守卫", function()
    assert.is_true(hud_layout.compute_layout(1280, 720).topLevel.top5Bounty.bottom <= 720 / 2)
    -- 1185×889 正式发布态系统控件占用（左上仅返回键与下方商城，右上系统警告图标；Studio 刷新/虫子/FPS 调试浮层不挤压发布布局）。
    local returnBtn = { x = 0, y = 0, right = 82, bottom = 82 }
    local mall = { x = 29, y = 198, right = 82, bottom = 251 }
    local warning = { x = 1119, y = 46, right = 1157, bottom = 83 }
    for _, collapsed in ipairs({ false, true }) do
      local layout = hud_layout.compute_layout(1185, 889, { top5Collapsed = collapsed })
      local top = layout.topLevel
      assert.is_false(hud_layout.rects_overlap(top.top5Bounty, returnBtn, 4))
      assert.is_false(hud_layout.rects_overlap(top.top5Bounty, mall, 4))
      assert.is_false(hud_layout.rects_overlap(top.currencyBar, warning, 4))
      assert.is_false(hud_layout.rects_overlap(top.rewardStatus, warning, 4))
      assert.is_false(hud_layout.rects_overlap(top.rewardNotice, warning, 4))
      assert.is_false(hud_layout.rects_overlap(top.currencyBar, top.rewardStatus, 4))
      assert.is_false(hud_layout.rects_overlap(top.rewardStatus, top.rewardNotice, 4))
      -- 右侧三模块严格共右轴线（误差 <= 1px）
      assert.is_true(math.abs(top.currencyBar.right - top.rewardStatus.right) <= 1)
      assert.is_true(math.abs(top.currencyBar.right - top.rewardNotice.right) <= 1)
      local ok, violations = hud_layout.validate_layout(layout, 4)
      assert.is_true(ok, table.concat(violations, "; "))
    end
  end)

  it("#129 五档分辨率几何与防失真守卫：圆形正圆、非九宫格比例偏差<=15%、右手弧形与最小字号达标", function()
    assert.are.equal(5, #hud_layout.ALL_VERIFY_RESOLUTIONS)
    local plaque = hud_layout.ASSET_NATIVE_SIZES.PLAQUE_10104
    for _, res in ipairs(hud_layout.ALL_VERIFY_RESOLUTIONS) do
      for _, collapsed in ipairs({ false, true }) do
        local layout = hud_layout.compute_layout(res.width, res.height, {
          top5Collapsed = collapsed,
          rewardRows = 6,
        })
        local ok, violations = hud_layout.validate_layout(layout, 4)
        assert.is_true(ok, string.format(
          "%s (collapsed=%s) 布局违规: %s", res.label, tostring(collapsed), table.concat(violations, "; ")
        ))

        -- 1. 全部 10 个圆形战斗/弹药控件严格 width == height
        assert.are.equal(10, #layout.circleControls)
        for _, circle in ipairs(layout.circleControls) do
          assert.are.equal(circle.width, circle.height, res.label .. " " .. circle.name)
        end

        -- 2. 非九宫格原画（顶部 5 入口 10104 古铜牌匾）宽高比相对原生素材偏差 <= 15%
        for _, entry in ipairs(layout.entries) do
          local dev = hud_layout.aspect_ratio_deviation(entry, plaque.width, plaque.height)
          assert.is_true(dev <= 0.15, string.format("%s %s 比例偏差=%.3f", res.label, entry.name, dev))
        end

        -- 3. 右手弧形键位（3B）：开炮最大，鱼雷在开炮正上方，索敌在鱼雷正上方，损管/冲刺在左弧，撞击非大圆键
        local act = layout.actions
        assert.is_true(act.fireCannon.width > act.fireTorpedo.width)
        assert.is_true(act.fireTorpedo.width > act.autoAimToggle.width)
        assert.is_true(math.abs(act.fireTorpedo.centerX - act.fireCannon.centerX) <= 1.0)
        assert.is_true(act.fireTorpedo.bottom <= act.fireCannon.y)
        assert.is_true(math.abs(act.autoAimToggle.centerX - act.fireTorpedo.centerX) <= 1.0)
        assert.is_true(act.autoAimToggle.bottom <= act.fireTorpedo.y)
        assert.is_true(act.sprint.right < act.fireCannon.x)
        assert.is_true(act.damageControl.right < act.fireCannon.x)
        assert.is_true(act.damageControl.bottom < act.sprint.y)
        assert.is_true(act.ramStatus.width > act.ramStatus.height)
        assert.is_false(hud_layout.rects_overlap(act.cancelAim, layout.topLevel.actionCluster, 4))

        -- 4. 右侧三模块右缘共轴误差 <= 1px
        assert.is_true(math.abs(layout.topLevel.currencyBar.right - layout.topLevel.rewardStatus.right) <= 1)
        assert.is_true(math.abs(layout.topLevel.currencyBar.right - layout.topLevel.rewardNotice.right) <= 1)

        -- 5. 最小实屏字号达标（>= 13px）
        for key, baseSize in pairs(hud_layout.FONT_BASE) do
          if key ~= "MIN_PHYSICAL" then
            local actual = hud_layout.scaled_font(baseSize, layout.screen.scale)
            assert.is_true(actual >= hud_layout.FONT_BASE.MIN_PHYSICAL, res.label .. " " .. key)
          end
        end
      end
    end
  end)

  it("在 STANDARD_RESOLUTIONS 全部标准分辨率下展开与收起态均无任何重叠且在安全边距内", function()
    assert.are.equal(3, #hud_layout.STANDARD_RESOLUTIONS)
    assert.are.equal(20, hud_layout.SAFE_INSET_BASE)
    assert.are.equal(256, hud_layout.TOP5_EXPANDED_HEIGHT)
    assert.are.equal(46, hud_layout.TOP5_COLLAPSED_HEIGHT)
    assert.are.equal(5, hud_layout.AMMO_SLOT_COUNT)

    for _, res in ipairs(hud_layout.STANDARD_RESOLUTIONS) do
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
        alive = index ~= 4,
      }
    end
    local panel = hud_layout.build_top5_bounty(rows, { collapsed = false, selfPlayerId = "p2" })
    assert.is_false(panel.collapsed)
    assert.are.equal(5, #panel.rows)
    assert.are.equal("1.21 亿贝里", panel.rows[1].bountyText)
    assert.is_true(panel.rows[2].isSelf)
    assert.are.equal("待复活", panel.rows[4].bountyText)
    assert.is_false(panel.rows[4].alive)
  end)
end)

describe("M3-D1 数据统计面板：本人固定底行、九列数据与历史贡献榜兜底", function()
  local stats_view = require("client.rules.stats_panel_view")

  it("声明实时五榜与共用九列定义，与 common.m3.bounty_rules 单一真源完全一致", function()
    local bounty_rules = require("common.domain.bounty_rules")
    assert.are.equal(5, #stats_view.REALTIME_TABS)
    assert.are.equal(bounty_rules.BOARDS.BOUNTY, stats_view.REALTIME_TABS[1].id)
    assert.are.equal("海贼王", stats_view.REALTIME_TABS[1].leaderTitle)
    assert.are.equal(bounty_rules.BOARDS.REWARD, stats_view.REALTIME_TABS[2].id)
    assert.are.equal("赏金收割王", stats_view.REALTIME_TABS[2].leaderTitle)
    assert.are.equal(bounty_rules.BOARDS.KILLS, stats_view.REALTIME_TABS[3].id)
    assert.are.equal("纵横四海", stats_view.REALTIME_TABS[3].leaderTitle)
    assert.are.equal(bounty_rules.BOARDS.NET_KILLS, stats_view.REALTIME_TABS[4].id)
    assert.are.equal("制霸七武海", stats_view.REALTIME_TABS[4].leaderTitle)
    assert.are.equal(bounty_rules.BOARDS.MAX_STREAK, stats_view.REALTIME_TABS[5].id)
    assert.are.equal("超神", stats_view.REALTIME_TABS[5].leaderTitle)

    assert.are.equal(9, stats_view.STATS_COLUMN_COUNT)
    assert.are.equal(9, #stats_view.COLUMNS)
    local keys = {}
    for index = 1, #stats_view.COLUMNS do
      keys[index] = stats_view.COLUMNS[index].key
    end
    assert.are.same({
      "rank", "playerId", "level", "kills", "netKills",
      "maxStreak", "deaths", "earnedBounty", "currentBounty",
    }, keys)
  end)

  it("本人行以分隔线固定在底部并显示真实名次，滚动区移出本人且严格保留他人原排名", function()
    local rows = {
      {
        rank = 1, playerId = "p1", displayName = "红发", level = 32,
        kills = 12, netKills = 12, maxStreak = 11, deaths = 0,
        earnedBounty = 15000, currentBounty = 12100, alive = true,
      },
      {
        rank = 2, playerId = "p2", displayName = "白胡子", level = 28,
        kills = 9, netKills = 7, maxStreak = 6, deaths = 2,
        earnedBounty = 10000, currentBounty = 5500, alive = true,
      },
      {
        rank = 3, playerId = "self_u", displayName = "本人船长", level = 20,
        kills = 5, netKills = 3, maxStreak = 5, deaths = 2,
        earnedBounty = 10001, currentBounty = 3300, alive = true,
      },
      {
        rank = 4, playerId = "p4", displayName = "黑胡子", level = 18,
        kills = 4, netKills = -1, maxStreak = 3, deaths = 5,
        earnedBounty = 800, currentBounty = 600, alive = true,
      },
      {
        rank = 5, playerId = "p5", displayName = "阵亡对手", level = 15,
        kills = 2, netKills = -3, maxStreak = 2, deaths = 5,
        earnedBounty = 300, currentBounty = nil, alive = false,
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
    assert.are.equal(10001, view.pinnedSelfRow.earnedBounty)
    assert.are.equal("1.0001 亿贝里", view.pinnedSelfRow.earnedBountyText)
    assert.are.equal("10,001 万贝里", view.pinnedSelfRow.earnedBountyExact)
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
    assert.are.equal("10,000 万贝里", view.scrollRows[2].earnedBountyText)
    assert.are.equal(-1, view.scrollRows[3].netKills)
    assert.are.equal("待复活", view.scrollRows[4].currentBountyText)
    assert.is_false(view.scrollRows[4].alive)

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

  it("历史榜在贡献榜未核实前默认兜底展示历史最大赏格并对齐 history_rank_schema 榜单 ID", function()
    local view = stats_view.build_history({
      requestedTabId = "contribution",
      contributionVerified = false,
      selfPlayerId = "p2",
      rowsByTab = {
        max_bounty = {
          { rank = 1, playerId = "p1", displayName = "甲", value = 12100 },
          { rank = 2, playerId = "p2", displayName = "乙", value = 5500 },
          { rank = 3, playerId = "p3", displayName = "丙", value = 1100 },
        },
      },
    })

    assert.are.equal("contribution", view.requestedTabId)
    assert.are.equal("max_bounty", view.effectiveTabId)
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
  local activity_view = require("client.rules.activity_panel_view")
  local images = require("common.assets.custom_image_manifest")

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
      dailyShare = { claimedToday = true, claimedCount = 7 },
      permanentTasks = {
        like = { claimed = true },
        favorite = { claimed = true },
        subscribe = { claimed = false, status = "pending_verification" },
      },
      invite = {
        shareStatsReady = false,
        highestObservedCount = 0,
        claimedThresholds = { [1] = true, [3] = true },
      },
      fanClub = {
        isInFanClub = true,
        level = 5,
        claimedHighestLevel = 1,
      },
    })

    -- 七日签到：第 1-2 天已领，第 3 天今日可领，第 4-7 天锁定
    assert.are.equal(7, #view.signIn.days)
    assert.are.equal("claimed", view.signIn.days[1].status)
    assert.are.equal("claimed", view.signIn.days[2].status)
    assert.are.equal("claimable", view.signIn.days[3].status)
    assert.are.equal(300, view.signIn.days[3].rewardDiamonds)
    assert.are.equal("locked", view.signIn.days[4].status)
    assert.is_true(view.signIn.canClaimToday)
    assert.is_false(view.signIn.isFallbackIcon)
    assert.are.equal(images.icon_activity_sign_in_7d, view.signIn.iconUri)

    -- 永久任务：点赞/收藏已领，订阅保留待核实态
    assert.are.equal("claimed", view.permanentTasks[1].status)
    assert.are.equal("claimed", view.permanentTasks[2].status)
    assert.are.equal("pending_verification", view.permanentTasks[3].status)
    assert.are.equal("待核实", view.permanentTasks[3].statusLabel)
    assert.is_false(view.permanentTasks[3].isFallbackIcon)
    assert.are.equal(images.icon_activity_subscribe, view.permanentTasks[3].iconUri)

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

    -- 红点精确等于 2（签到 1 + 粉丝团 1），且 6,800 钻免费购肤缺口为 290
    assert.are.equal(2, view.claimableCount)
    assert.are.equal(290, view.skinGoal.shortfallDiamonds)
    assert.is_false(view.skinGoal.canAfford)
  end)

  it("退团（isInFanClub=false）时粉丝团可领归零不亮红点，且 >30 级异常不被静默截断", function()
    local leftClubView = activity_view.build({
      diamondBalance = 0,
      signIn = { claimedDays = 7, claimedToday = true },
      dailyShare = { claimedToday = true, claimedCount = 0 },
      permanentTasks = {},
      invite = { shareStatsReady = true, highestObservedCount = 0, claimedThresholds = {} },
      fanClub = { isInFanClub = false, level = 5, claimedHighestLevel = 0 },
    })
    assert.is_false(leftClubView.fanClub.isInFanClub)
    assert.are.equal(0, leftClubView.fanClub.claimableVerifiedLevels)
    assert.are.equal(0, leftClubView.fanClub.claimableBeriWan)
    assert.are.equal(0, leftClubView.claimableCount)

    -- 超过 30 级策划上限时不静默截断为 30，保留原始观测值与超限待核实警告，且已核实可领受上限保护
    local overCapView = activity_view.build({
      diamondBalance = 0,
      signIn = { claimedDays = 7, claimedToday = true },
      dailyShare = { claimedToday = true, claimedCount = 0 },
      permanentTasks = {},
      invite = { shareStatsReady = true, highestObservedCount = 0, claimedThresholds = {} },
      fanClub = { isInFanClub = true, level = 35, claimedHighestLevel = 1, verifiedMaxLevel = 3 },
    })
    assert.are.equal(35, overCapView.fanClub.level)
    assert.is_true(overCapView.fanClub.exceedsDesignCap)
    assert.is_true(overCapView.fanClub.hasPendingVerification)
    assert.are.equal(32, overCapView.fanClub.pendingLevelCount)
    assert.are.equal(2, overCapView.fanClub.claimableVerifiedLevels)
    assert.are.equal(200, overCapView.fanClub.claimableBeriWan)
    assert.is_truthy(overCapView.fanClub.pendingNotice)
  end)

  it("邀新满 5 人并领满签到/分享/赞藏订后可购 6,800 钻皮肤并余 990 钻", function()
    local view = activity_view.build({
      diamondBalance = 7790,
      signIn = { claimedDays = 7, claimedToday = true },
      dailyShare = { claimedToday = true, claimedCount = 7 },
      permanentTasks = {
        like = { claimed = true },
        favorite = { claimed = true },
        subscribe = { claimed = true, status = "ready" },
      },
      invite = {
        shareStatsReady = true,
        highestObservedCount = 5,
        claimedThresholds = { [1] = true, [3] = true, [5] = true },
      },
      fanClub = { isInFanClub = false, level = 0, claimedHighestLevel = 0 },
    })
    assert.are.equal(2340, view.invite.claimedDiamonds)
    assert.are.equal(0, view.claimableCount)
    assert.is_true(view.skinGoal.canAfford)
    assert.are.equal(0, view.skinGoal.shortfallDiamonds)
    assert.are.equal(990, view.skinGoal.remainingAfterBuy)
  end)
end)

describe("M3-D1 船顶称号样式排序与双广播走马灯视图模型", function()
  local broadcast_view = require("client.rules.broadcast_banner_view")

  it("广播优先展示显式同名，保留两个稳定身份、终结先序与旧包名称回退", function()
    local pair = {
      {
        seq = 8, type = "shutdown", killerPlayerId = "one", victimPlayerId = "two",
        killerDisplayName = "海星", victimDisplayName = "海星", endedStreak = 5, frozenBounty = 12000,
      },
      { seq = 9, type = "streak", killerPlayerId = "one", killerDisplayName = "海星", streak = 10 },
    }
    local list = broadcast_view.project_server_broadcasts(pair)
    assert.are.equal("shutdown", list[1].type)
    assert.are.equal("streak", list[2].type)
    assert.are.equal("海星", list[1].killerName)
    assert.are.equal("海星", list[1].victimName)
    assert.are.equal("海星", list[2].killerName)
    assert.are.equal("one", pair[1].killerPlayerId)
    assert.are.equal("two", pair[1].victimPlayerId)
    local legacy = broadcast_view.project_server_broadcasts({
      { type = "shutdown", killerAccountKey = "a", killerPlayerId = "p", victimPlayerId = "v" },
      { type = "streak", killerAccountKey = "a", killerPlayerId = "p", killerDisplayName = "新名" },
    }, { a = "旧名" })
    assert.are.equal("旧名", legacy[1].killerName)
    assert.are.equal("v", legacy[1].victimName)
    assert.are.equal("新名", legacy[2].killerName)
  end)

  it("船顶五榜称号按固定顺序排列后再排临时称号，且严格比名字大 3 字号、红字金边并显式区分体积与单轴缩放", function()
    local bounty_rules = require("common.domain.bounty_rules")
    assert.are.equal(1.5, broadcast_view.GODLIKE_VOLUME_FACTOR)
    assert.is_near(bounty_rules.GODLIKE_AXIS_SCALE, broadcast_view.GODLIKE_AXIS_SCALE, 1e-12)
    assert.is_nil(broadcast_view.GODLIKE_SCALE_MULTIPLIER)

    -- 故意乱序输入五榜称号与临时称号，验证归一化排序
    local overhead = broadcast_view.build_ship_overhead({
      displayName = "无敌舰长",
      nameFontSize = 22,
      streak = 10,
      alive = true,
      leaderBoards = { "max_streak", "kills", "bounty", "net_kills", "reward" },
      hasTerminator = true,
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
    assert.are.equal(1.5, overhead.volumeFactor)
    assert.is_near(1.5 ^ (1 / 3), overhead.axisScale, 1e-9)
    assert.is_nil(overhead.scaleMultiplier)

    -- 阵亡时清除红名、临时称号与赏格榜首，体积与单轴缩放均回 1.0，但保留其余四榜称号
    local deadOverhead = broadcast_view.build_ship_overhead({
      displayName = "阵亡榜首",
      nameFontSize = 20,
      streak = 11,
      alive = false,
      leaderBoards = { "bounty", "max_streak" },
      hasTerminator = true,
    })
    assert.is_false(deadOverhead.isRedName)
    assert.is_false(deadOverhead.isGodlikeScale)
    assert.are.equal(1.0, deadOverhead.volumeFactor)
    assert.are.equal(1.0, deadOverhead.axisScale)
    assert.are.equal(1, #deadOverhead.titles)
    assert.are.equal("超神", deadOverhead.titles[1].label)
  end)

  it("32 级甲终结 11 连杀乙时先播终结广播（绿击沉者红目标）再播新连杀广播", function()
    local bounty_rules = require("common.domain.bounty_rules")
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
    assert.are.equal(bounty_rules.BROADCAST_TYPES.SHUTDOWN, ended.type)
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
    assert.are.equal(bounty_rules.BROADCAST_TYPES.STREAK, milestone.type)
    assert.are.equal(bounty_rules.BROADCAST_TEMPLATES.STREAK_MULTIPLIER, milestone.template)
    assert.are.equal(5, milestone.streak)
    assert.are.equal(3, milestone.multiplier)
    assert.is_truthy(milestone.plainText:find("5 连杀", 1, true))
    assert.is_truthy(milestone.plainText:find("3 倍", 1, true))
  end)

  it("覆盖单边边界（1 杀榜首无广播、无榜首 5 杀仅终结广播、10/11 杀超神模板）与走马灯队列步进", function()
    local bounty_rules = require("common.domain.bounty_rules")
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
    assert.are.equal(bounty_rules.BROADCAST_TYPES.SHUTDOWN, endOnly[1].type)

    local godlike = broadcast_view.build_kill_broadcasts({
      killerName = "海皇",
      killerStreak = 11,
      victimName = "普通船",
      victimFrozenStreak = 0,
      victimFrozenBountyWan = 60,
    })
    assert.are.equal(1, #godlike)
    assert.are.equal(bounty_rules.BROADCAST_TYPES.STREAK, godlike[1].type)
    assert.are.equal(bounty_rules.BROADCAST_TEMPLATES.GODLIKE, godlike[1].template)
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
    assert.are.equal(bounty_rules.BROADCAST_TYPES.SHUTDOWN, broadcast_view.current_banner(queue).type)
    broadcast_view.step_queue(queue, 3.5)
    assert.are.equal(bounty_rules.BROADCAST_TYPES.SHUTDOWN, broadcast_view.current_banner(queue).type)
    broadcast_view.step_queue(queue, 0.5)
    assert.are.equal(bounty_rules.BROADCAST_TYPES.STREAK, broadcast_view.current_banner(queue).type)
    broadcast_view.step_queue(queue, 4.0)
    assert.is_nil(broadcast_view.current_banner(queue))
  end)
end)

describe("M3 前后端零契约漂移集成校验（真实服务端/公共输出直传客户端视图）", function()
  local bounty_rules = require("common.domain.bounty_rules")
  local history_rank_schema = require("common.domain.history_rank_schema")
  local activity_catalog = require("common.domain.activity_catalog")
  local live_leaderboard = require("server.rules.live_leaderboard")
  local activity_ledger = require("server.rules.activity_ledger")
  local hud_layout = require("client.rules.hud_layout")
  local stats_view = require("client.rules.stats_panel_view")
  local broadcast_view = require("client.rules.broadcast_banner_view")
  local activity_view = require("client.rules.activity_panel_view")

  it("live_leaderboard 真实榜单行、玩家快照与双广播载荷零转译直传三大客户端视图", function()
    local lb = live_leaderboard.new()
    assert.is_true(lb:enter_player({ accountKey = "alpha", playerId = "甲", displayName = "甲船长", level = 32, kills = 4, streak = 4, maxStreak = 4, earnedBounty = 240 }, 1).ok)
    assert.is_true(lb:enter_player({ accountKey = "bravo", playerId = "乙", displayName = "乙船长", level = 32, kills = 11, streak = 11, maxStreak = 11, earnedBounty = 660 }, 2).ok)
    assert.is_true(lb:enter_player({ accountKey = "charlie", playerId = "丙", displayName = "丙船长", level = 10 }, 3).ok)

    local killRes = lb:record_kill({
      deathId = "int_kill_1",
      killerAccountKey = "alpha",
      victimAccountKey = "bravo",
      nowSeconds = 50,
    })
    assert.is_true(killRes.ok)

    -- 1. live_leaderboard:get_top_bounty(5) 直传 hud_layout.build_top5_bounty
    local top5 = hud_layout.build_top5_bounty(lb:get_top_bounty(5), { selfPlayerId = "甲" })
    assert.are.equal(3, #top5.rows)
    assert.are.equal("甲", top5.rows[1].playerId)
    assert.is_true(top5.rows[1].isSelf)
    assert.is_true(top5.rows[1].alive)
    assert.are.equal("3,300 万贝里", top5.rows[1].bountyText)
    -- 阵亡的乙在赏格榜末位，必须识别为 alive=false 并显示「待复活」
    assert.are.equal("乙", top5.rows[3].playerId)
    assert.is_false(top5.rows[3].alive)
    assert.are.equal("待复活", top5.rows[3].bountyText)

    -- 2. live_leaderboard:get_board("reward") 直传 stats_panel_view.build_realtime
    local rewardView = stats_view.build_realtime({
      tabId = bounty_rules.BOARDS.REWARD,
      rows = lb:get_board(bounty_rules.BOARDS.REWARD),
      selfPlayerId = "甲",
    })
    assert.are.equal("reward", rewardView.tabId)
    assert.are.equal("赏金收割王", rewardView.leaderTitle)
    assert.is_not_nil(rewardView.pinnedSelfRow)
    assert.are.equal(1, rewardView.pinnedSelfRow.rank)
    assert.are.equal(12340, rewardView.pinnedSelfRow.earnedBounty)
    assert.are.equal("1.234 亿贝里", rewardView.pinnedSelfRow.earnedBountyText)
    assert.are.equal(2, #rewardView.scrollRows)
    assert.are.equal("乙", rewardView.scrollRows[1].playerId)
    assert.is_false(rewardView.scrollRows[1].alive)
    assert.are.equal("待复活", rewardView.scrollRows[1].currentBountyText)
    assert.are.equal(660, rewardView.scrollRows[1].earnedBounty)

    -- 3. live_leaderboard:get_player_snapshot 直传 broadcast_banner_view.build_ship_overhead
    local alphaSnap = lb:get_player_snapshot("alpha")
    local alphaOverhead = broadcast_view.build_ship_overhead(alphaSnap)
    assert.is_true(alphaOverhead.isRedName)
    assert.is_false(alphaOverhead.isGodlikeScale)
    assert.are.equal(1.0, alphaOverhead.volumeFactor)
    assert.are.equal(1.0, alphaOverhead.axisScale)
    assert.are.same({ "海贼王", "赏金收割王", "称号终结者" }, {
      alphaOverhead.titles[1].label,
      alphaOverhead.titles[2].label,
      alphaOverhead.titles[3].label,
    })

    -- 4. live_leaderboard:record_kill().broadcasts 直传 broadcast_banner_view.project_server_broadcasts
    local banners = broadcast_view.project_server_broadcasts(killRes.broadcasts, {
      alpha = "甲船长",
      bravo = "乙船长",
    })
    assert.are.equal(2, #banners)
    assert.are.equal(bounty_rules.BROADCAST_TYPES.SHUTDOWN, banners[1].type)
    assert.are.equal("甲船长", banners[1].killerName)
    assert.are.equal("乙船长", banners[1].victimName)
    assert.are.equal("1.21 亿贝里", banners[1].bountyText)
    assert.are.equal(bounty_rules.BROADCAST_TYPES.STREAK, banners[2].type)
    assert.are.equal(bounty_rules.BROADCAST_TEMPLATES.STREAK_MULTIPLIER, banners[2].template)
    assert.are.equal(5, banners[2].streak)
    assert.are.equal(3, banners[2].multiplier)
  end)

  it("history_rank_schema 与 activity_ledger 真实输出零转译直传 stats_panel_view 与 activity_panel_view", function()
    -- 1. history_rank_schema.resolve_default_history_view 直传 stats_panel_view.build_history
    local resolved = history_rank_schema.resolve_default_history_view({
      requestedBoardId = history_rank_schema.CONTRIBUTION_BOARD_ID,
      contributionStatus = history_rank_schema.CONTRIBUTION_STATUS.PENDING_VERIFICATION,
      entriesByBoard = {
        [history_rank_schema.BOARD_IDS.MAX_BOUNTY] = {
          { ranking = 1, accountKey = "p1", value = 12100 },
          { ranking = 2, accountKey = "p2", value = 5500 },
        },
      },
    })
    local histView = stats_view.build_history({
      requestedTabId = resolved.requestedBoardId,
      contributionVerified = not resolved.pendingVerification,
      entriesByBoard = { [resolved.activeBoardId] = resolved.entries },
      selfPlayerId = "p2",
    })
    assert.are.equal(history_rank_schema.BOARD_IDS.MAX_BOUNTY, histView.effectiveTabId)
    assert.is_true(histView.fallbackApplied)
    assert.are.equal(2, histView.pinnedSelfRow.rank)
    assert.are.equal("5,500 万贝里", histView.pinnedSelfRow.valueText)
    assert.are.equal("1.21 亿贝里", histView.scrollRows[1].valueText)

    -- 2. activity_ledger 真实快照直传 activity_panel_view.build
    local day1 = 1767196800 + 3600
    local ledgerState = activity_ledger.new_state()
    ledgerState = activity_ledger.claim_sign_in(ledgerState, { serverTimeSeconds = day1 })
    ledgerState = activity_ledger.record_daily_share(ledgerState, {
      serverTimeSeconds = day1 + 10,
      source = activity_catalog.SHARE_SOURCES.SHARE_MAP_EVENT,
    })
    ledgerState = activity_ledger.sync_permanent_task(ledgerState, {
      taskId = "like",
      isCompleted = true,
      source = activity_catalog.PERMANENT_TASK_SOURCES.IS_MAP_LIKED,
    })
    ledgerState = activity_ledger.sync_permanent_task(ledgerState, {
      taskId = "subscribe",
      isAuthorFans = true,
      source = activity_catalog.PERMANENT_TASK_SOURCES.IS_AUTHOR_FANS,
    })
    ledgerState = activity_ledger.reconcile_invite_rewards(ledgerState, {
      isShareStatsReady = true,
      metricSource = activity_catalog.INVITE_METRIC_SOURCES.MAP_SHARE_ENTER_COUNT,
      mapShareEnterCount = 3,
    })
    ledgerState = activity_ledger.reconcile_fan_club(ledgerState, {
      isInFanClub = true,
      fanClubLevel = 5,
    })

    -- 直接将 ledgerState 连同运行时上下文传入 activity_panel_view.build
    local panel = activity_view.build(ledgerState, {
      todayDayKey = activity_catalog.utc8_day_key(day1),
      shareStatsReady = true,
      isInFanClub = true,
      fanClubLevel = 5,
    })
    -- 100(签到1) + 100(分享1) + 100(点赞) + 1060(邀3人) = 1360 钻
    assert.are.equal(1360, panel.skinGoal.currentDiamonds)
    assert.are.equal(6800 - 1360, panel.skinGoal.shortfallDiamonds)
    assert.are.equal(1, panel.signIn.claimedDays)
    assert.is_true(panel.signIn.claimedToday)
    assert.is_false(panel.signIn.canClaimToday)
    assert.is_true(panel.dailyShare.claimedToday)
    assert.are.equal(1, panel.dailyShare.totalDaysClaimed)
    assert.are.equal("claimed", panel.permanentTasks[1].status)
    assert.are.equal("pending_verification", panel.permanentTasks[3].status)
    assert.are.equal(3, panel.invite.highestObservedCount)
    assert.are.equal(1060, panel.invite.claimedDiamonds)
    assert.are.equal(3, panel.fanClub.claimedHighestLevel)
    assert.are.equal(0, panel.fanClub.claimableVerifiedLevels)
    assert.is_true(panel.fanClub.hasPendingVerification)
    assert.are.equal(2, panel.fanClub.pendingLevelCount)
    assert.are.equal(0, panel.claimableCount)
  end)
end)
