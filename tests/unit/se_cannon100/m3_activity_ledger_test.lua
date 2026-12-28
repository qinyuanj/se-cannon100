local activity_catalog = require("common.domain.activity_catalog")
local commerce_catalog = require("common.domain.commerce_catalog")
local activity_ledger = require("server.rules.activity_ledger")
local commerce_audit = require("server.rules.commerce_audit")

-- 基准时刻：2026-01-01 00:00:00 UTC+8（即 2025-12-31 16:00:00 UTC = 1767196800）
local DAY1_START_UTC8 = 1767196800
local SECONDS_PER_DAY = activity_catalog.SECONDS_PER_DAY

describe("M3 免费活动目录与防重领账本", function()
  describe("activity_catalog 常量与 UTC+8 零点切日", function()
    it("七日签到、每日分享、赞藏订、邀新与粉丝团真源数值正确", function()
      assert.are.same({ 100, 200, 300, 500, 700, 1000, 1500 }, activity_catalog.SIGN_IN_REWARDS)
      assert.are.equal(4300, activity_catalog.SIGN_IN_TOTAL_DIAMONDS)
      assert.are.equal(100, activity_catalog.DAILY_SHARE_DIAMONDS)
      assert.are.equal(100, activity_catalog.get_permanent_task("like").rewardDiamonds)
      assert.are.equal(150, activity_catalog.get_permanent_task("favorite").rewardDiamonds)
      assert.are.equal(200, activity_catalog.get_permanent_task("subscribe").rewardDiamonds)
      assert.are.equal(450, activity_catalog.PERMANENT_TASKS_TOTAL_DIAMONDS)
      assert.are.same({
        { threshold = 1, rewardDiamonds = 380 },
        { threshold = 3, rewardDiamonds = 680 },
        { threshold = 5, rewardDiamonds = 1280 },
        { threshold = 10, rewardDiamonds = 3680 },
        { threshold = 20, rewardDiamonds = 6800 },
      }, activity_catalog.list_invite_tiers())
      assert.are.equal(12820, activity_catalog.INVITE_TOTAL_DIAMONDS)
      assert.are.equal(3, activity_catalog.FAN_CLUB.VERIFIED_MAX_LEVEL)
      assert.are.equal(30, activity_catalog.FAN_CLUB.DESIGN_MAX_LEVEL)
      assert.are.equal(100, activity_catalog.FAN_CLUB.BERI_PER_LEVEL)
    end)

    it("UTC+8 零点精确切日（UTC 15:59:59 与 16:00:00 分属相邻两天）", function()
      -- 2026-01-01 15:59:59 UTC == 2026-01-01 23:59:59 UTC+8
      -- 1970-01-01 15:59:59 UTC = 57599 -> 1970-01-01 UTC+8 (dayIndex 0)
      local beforeMidnightIdx = activity_catalog.utc8_day_index(57599)
      local atMidnightIdx = activity_catalog.utc8_day_index(57600)
      assert.are.equal(0, beforeMidnightIdx)
      assert.are.equal(1, atMidnightIdx)
      assert.are.equal("1970-01-01", activity_catalog.utc8_day_key(57599))
      assert.are.equal("1970-01-02", activity_catalog.utc8_day_key(57600))

      -- 闰年边界：2024-02-28 16:00:00 UTC == 2024-02-29 00:00:00 UTC+8
      local leapTimestamp = 1709136000
      assert.are.equal("2024-02-28", activity_catalog.utc8_day_key(leapTimestamp - 1))
      assert.are.equal("2024-02-29", activity_catalog.utc8_day_key(leapTimestamp))
      assert.are.equal("2024-03-01", activity_catalog.utc8_day_key(leapTimestamp + 86400))
    end)

    it("非法时间戳返回 nil 与明确原因", function()
      local idx, err = activity_catalog.utc8_day_index("not_a_number")
      assert.is_nil(idx)
      assert.are.equal("invalid_server_time", err)

      local nanIdx, nanErr = activity_catalog.utc8_day_index(0 / 0)
      assert.is_nil(nanIdx)
      assert.are.equal("invalid_server_time", nanErr)

      local infIdx, infErr = activity_catalog.utc8_day_index(math.huge)
      assert.is_nil(infIdx)
      assert.are.equal("invalid_server_time", infErr)
    end)
  end)

  describe("七日断签续领签到与每日分享", function()
    it("七日签到累计 4,300 钻，支持断签续领、UTC+8 每日 1 次限制与满七日封顶", function()
      local state = activity_ledger.new_state()
      local originalRef = state

      -- 第 1 天 23:59:59 UTC+8 领取第 1 档 100 钻
      local day1End = DAY1_START_UTC8 + SECONDS_PER_DAY - 1
      local nextState, res1 = activity_ledger.claim_sign_in(state, { serverTimeSeconds = day1End })
      assert.is_true(res1.ok)
      assert.is_true(res1.mutated)
      assert.are.equal(1, res1.dayNumber)
      assert.are.equal(100, res1.grantedDiamonds)
      assert.are.equal("2026-01-01", res1.dayKey)
      assert.are.equal(100, nextState.wallet.diamonds)
      -- 不可变快照：原状态不被原地修改
      assert.are.equal(0, originalRef.wallet.diamonds)
      assert.are.equal(0, originalRef.signIn.claimedDays)
      state = nextState

      -- 同日重复点击被拒绝，余额不变
      local sameDayState, dupRes = activity_ledger.claim_sign_in(state, { serverTimeSeconds = DAY1_START_UTC8 + 10 })
      assert.is_false(dupRes.ok)
      assert.is_false(dupRes.mutated)
      assert.are.equal("already_claimed_today", dupRes.reason)
      assert.are.equal(0, dupRes.grantedDiamonds)
      assert.are.equal(100, sameDayState.wallet.diamonds)
      assert.are.equal(1, sameDayState.signIn.claimedDays)

      -- 断签 3 天（跳到第 5 个自然日）仍续领第 2 档 200 钻，随后跨零点续领完剩余 5 档
      local expectedRewards = { 200, 300, 500, 700, 1000, 1500 }
      local dayOffsets = { 4, 5, 8, 9, 10, 15 }
      for i = 1, #expectedRewards do
        local ts = DAY1_START_UTC8 + dayOffsets[i] * SECONDS_PER_DAY + 60
        local res
        state, res = activity_ledger.claim_sign_in(state, { serverTimeSeconds = ts })
        assert.is_true(res.ok)
        assert.is_true(res.mutated)
        assert.are.equal(i + 1, res.dayNumber)
        assert.are.equal(expectedRewards[i], res.grantedDiamonds)
      end

      assert.are.equal(7, state.signIn.claimedDays)
      assert.are.equal(4300, state.wallet.diamonds)
      assert.are.equal(4300, state.grantedTotals.diamonds)

      -- 第 8 天再次签到被拒绝（已领满 7 天）
      local afterComplete, res8 = activity_ledger.claim_sign_in(state, {
        serverTimeSeconds = DAY1_START_UTC8 + 20 * SECONDS_PER_DAY,
      })
      assert.is_false(res8.ok)
      assert.is_false(res8.mutated)
      assert.are.equal("sign_in_completed", res8.reason)
      assert.are.equal(0, res8.grantedDiamonds)
      assert.are.equal(4300, afterComplete.wallet.diamonds)
    end)

    it("服务端时钟回拨到历史已签日期仍防重领", function()
      local state = activity_ledger.new_state()
      state = activity_ledger.claim_sign_in(state, { serverTimeSeconds = DAY1_START_UTC8 + 60 })
      state = activity_ledger.claim_sign_in(state, { serverTimeSeconds = DAY1_START_UTC8 + SECONDS_PER_DAY + 60 })
      assert.are.equal(2, state.signIn.claimedDays)
      assert.are.equal(300, state.wallet.diamonds)

      -- 回到第 1 天的 UTC+8 日期不得重复签到
      local afterBack, resBack = activity_ledger.claim_sign_in(state, { serverTimeSeconds = DAY1_START_UTC8 + 120 })
      assert.is_false(resBack.ok)
      assert.are.equal("already_claimed_today", resBack.reason)
      assert.are.equal(2, afterBack.signIn.claimedDays)
      assert.are.equal(300, afterBack.wallet.diamonds)
    end)

    it("每日有效 ShareMap 按 UTC+8 日期去重，支持同一次入场跨日分别领奖，拒绝累计次数替代", function()
      local state = activity_ledger.new_state()
      local sessionId = 9001

      -- 2026-01-01 23:59:50 UTC+8 首次有效分享
      local res1
      state, res1 = activity_ledger.record_daily_share(state, {
        serverTimeSeconds = DAY1_START_UTC8 + SECONDS_PER_DAY - 10,
        mapId = "map_cannon100",
        sessionId = sessionId,
        source = activity_catalog.SHARE_SOURCES.SHARE_MAP_EVENT,
      })
      assert.is_true(res1.ok)
      assert.is_true(res1.mutated)
      assert.are.equal(100, res1.grantedDiamonds)
      assert.are.equal("2026-01-01", res1.dayKey)
      assert.are.equal(100, state.wallet.diamonds)

      -- 同日再次分享（即便不同入场）不重发
      local resDup
      state, resDup = activity_ledger.record_daily_share(state, {
        serverTimeSeconds = DAY1_START_UTC8 + SECONDS_PER_DAY - 1,
        mapId = "map_cannon100",
        sessionId = 9002,
        source = activity_catalog.SHARE_SOURCES.SHARE_MAP_EVENT,
      })
      assert.is_true(resDup.ok)
      assert.is_false(resDup.mutated)
      assert.are.equal("already_claimed_today", resDup.reason)
      assert.are.equal(0, resDup.grantedDiamonds)
      assert.are.equal(100, state.wallet.diamonds)

      -- 同一次入场（sessionId=9001）跨越 UTC+8 零点到 2026-01-02 00:00:05，应再次发放 100 钻
      local resCrossDay
      state, resCrossDay = activity_ledger.record_daily_share(state, {
        serverTimeSeconds = DAY1_START_UTC8 + SECONDS_PER_DAY + 5,
        mapId = "map_cannon100",
        sessionId = sessionId,
        source = activity_catalog.SHARE_SOURCES.SHARE_MAP_EVENT,
      })
      assert.is_true(resCrossDay.ok)
      assert.is_true(resCrossDay.mutated)
      assert.are.equal(100, resCrossDay.grantedDiamonds)
      assert.are.equal("2026-01-02", resCrossDay.dayKey)
      assert.are.equal(200, state.wallet.diamonds)
      assert.are.equal(2, state.dailyShare.claimedCount)

      -- 使用 GetShareMapTimes 累计次数替代有效 ShareMap 事件或无效分享必须被拒
      local rejectedState, resTimes = activity_ledger.record_daily_share(state, {
        serverTimeSeconds = DAY1_START_UTC8 + 2 * SECONDS_PER_DAY + 5,
        source = activity_catalog.SHARE_SOURCES.SHARE_MAP_TIMES,
      })
      assert.is_false(resTimes.ok)
      assert.is_false(resTimes.mutated)
      assert.are.equal("invalid_share_event", resTimes.reason)
      assert.are.equal(200, rejectedState.wallet.diamonds)

      local _, resInvalidFlag = activity_ledger.record_daily_share(state, {
        serverTimeSeconds = DAY1_START_UTC8 + 2 * SECONDS_PER_DAY + 5,
        isValidShareEvent = false,
      })
      assert.is_false(resInvalidFlag.ok)
      assert.are.equal("invalid_share_event", resInvalidFlag.reason)
    end)
  end)

  describe("点赞、收藏、订阅永久任务与待核对态", function()
    it("点赞（100）与收藏（150）各领一次，取消后重操作沿用原记录不重发", function()
      local state = activity_ledger.new_state()

      -- 同步查询 IsMapLiked=true 发放 100 钻
      local resLike
      state, resLike = activity_ledger.sync_permanent_task(state, {
        taskId = "like",
        isCompleted = true,
        source = activity_catalog.PERMANENT_TASK_SOURCES.IS_MAP_LIKED,
      })
      assert.is_true(resLike.ok)
      assert.is_true(resLike.mutated)
      assert.are.equal(100, resLike.grantedDiamonds)
      assert.is_true(state.permanentTasks.claimed.like)

      -- 取消点赞（newValue=0），保留原已领标记不扣回
      local resUnlike
      state, resUnlike = activity_ledger.sync_permanent_task(state, {
        taskId = "like",
        isCompleted = false,
        source = activity_catalog.PERMANENT_TASK_SOURCES.MAP_LIKE_CHANGED,
      })
      assert.is_true(resUnlike.ok)
      assert.is_false(resUnlike.mutated)
      assert.are.equal("already_claimed", resUnlike.reason)
      assert.are.equal(0, resUnlike.grantedDiamonds)
      assert.is_true(state.permanentTasks.claimed.like)
      assert.are.equal(100, state.wallet.diamonds)

      -- 重新点赞（newValue=1）不重发
      local resRelike
      state, resRelike = activity_ledger.sync_permanent_task(state, {
        taskId = "like",
        isCompleted = true,
        source = activity_catalog.PERMANENT_TASK_SOURCES.MAP_LIKE_CHANGED,
      })
      assert.is_true(resRelike.ok)
      assert.is_false(resRelike.mutated)
      assert.are.equal("already_claimed", resRelike.reason)
      assert.are.equal(0, resRelike.grantedDiamonds)
      assert.are.equal(100, state.wallet.diamonds)

      -- 收藏（150）→ 取消 → 重收藏，同样只发一次
      local resFav
      state, resFav = activity_ledger.sync_permanent_task(state, {
        taskId = "favorite",
        isCompleted = true,
        source = activity_catalog.PERMANENT_TASK_SOURCES.IS_MAP_FAVORITED,
      })
      assert.is_true(resFav.ok)
      assert.are.equal(150, resFav.grantedDiamonds)
      assert.are.equal(250, state.wallet.diamonds)

      local resUnfav, resRefav
      state, resUnfav = activity_ledger.sync_permanent_task(state, {
        taskId = "favorite",
        isCompleted = false,
        source = activity_catalog.PERMANENT_TASK_SOURCES.MAP_FAVORITE_CHANGED,
      })
      assert.are.equal("already_claimed", resUnfav.reason)
      state, resRefav = activity_ledger.sync_permanent_task(state, {
        taskId = "favorite",
        isCompleted = true,
        source = activity_catalog.PERMANENT_TASK_SOURCES.MAP_FAVORITE_CHANGED,
      })
      assert.are.equal("already_claimed", resRefav.reason)
      assert.are.equal(0, resRefav.grantedDiamonds)
      assert.are.equal(250, state.wallet.diamonds)
    end)

    it("订阅在缺乏 IsAuthorSubscribed 同步查询或仅 IsAuthorFans 时保留待核对态不误发，事件核实后补发 200 且不重发", function()
      local state = activity_ledger.new_state()

      -- 入场同步查询（无 IsAuthorSubscribed）或仅 IsAuthorFans=true：不可误发，记录待核对态
      local resSync
      state, resSync = activity_ledger.sync_permanent_task(state, {
        taskId = "subscribe",
        isAuthorFans = true,
        source = activity_catalog.PERMANENT_TASK_SOURCES.IS_AUTHOR_FANS,
        serverTimeSeconds = DAY1_START_UTC8,
      })
      assert.is_true(resSync.ok)
      assert.is_true(resSync.mutated)
      assert.are.equal(0, resSync.grantedDiamonds)
      assert.are.equal(activity_catalog.VERIFICATION_STATUS.PENDING_VERIFICATION, resSync.status)
      assert.are.equal("subscribe_verification_pending", resSync.reason)
      assert.is_false(state.permanentTasks.claimed.subscribe)
      assert.is_not_nil(state.permanentTasks.pendingVerification.subscribe)
      assert.are.equal(0, state.wallet.diamonds)

      -- 再次入场同步查询仍保持待核对态且不误发
      local resSyncAgain
      state, resSyncAgain = activity_ledger.sync_permanent_task(state, {
        taskId = "subscribe",
        source = activity_catalog.PERMANENT_TASK_SOURCES.SYNC_QUERY,
        serverTimeSeconds = DAY1_START_UTC8 + 60,
      })
      assert.is_true(resSyncAgain.ok)
      assert.are.equal(0, resSyncAgain.grantedDiamonds)
      assert.are.equal(activity_catalog.VERIFICATION_STATUS.PENDING_VERIFICATION, resSyncAgain.status)
      assert.are.equal(0, state.wallet.diamonds)

      -- 收到可核实的 AuthorSubscribeChanged(newValue=1) 补发 200 钻并清除待核对态
      local resVerify
      state, resVerify = activity_ledger.sync_permanent_task(state, {
        taskId = "subscribe",
        isCompleted = true,
        source = activity_catalog.PERMANENT_TASK_SOURCES.AUTHOR_SUBSCRIBE_CHANGED,
        serverTimeSeconds = DAY1_START_UTC8 + 120,
      })
      assert.is_true(resVerify.ok)
      assert.is_true(resVerify.mutated)
      assert.are.equal(200, resVerify.grantedDiamonds)
      assert.are.equal(activity_catalog.VERIFICATION_STATUS.VERIFIED, resVerify.status)
      assert.is_true(state.permanentTasks.claimed.subscribe)
      assert.is_nil(state.permanentTasks.pendingVerification.subscribe)
      assert.are.equal(200, state.wallet.diamonds)

      -- 取消订阅再重订不重发
      local resUnsub, resResub
      state, resUnsub = activity_ledger.sync_permanent_task(state, {
        taskId = "subscribe",
        isCompleted = false,
        source = activity_catalog.PERMANENT_TASK_SOURCES.AUTHOR_SUBSCRIBE_CHANGED,
      })
      assert.are.equal("already_claimed", resUnsub.reason)
      state, resResub = activity_ledger.sync_permanent_task(state, {
        taskId = "subscribe",
        isCompleted = true,
        source = activity_catalog.PERMANENT_TASK_SOURCES.AUTHOR_SUBSCRIBE_CHANGED,
      })
      assert.are.equal("already_claimed", resResub.reason)
      assert.are.equal(0, resResub.grantedDiamonds)
      assert.are.equal(200, state.wallet.diamonds)
    end)
  end)

  describe("邀新 5 档补领与口径保护", function()
    it("按 GetMapShareEnterCount 一次补齐未领档位，累计 20 人恒发 12,820 钻且回退不重发", function()
      local state = activity_ledger.new_state()

      -- 首次直接读到 3 人：一次补齐 1 人（380）+ 3 人（680）= 1,060
      local res3
      state, res3 = activity_ledger.reconcile_invite_rewards(state, {
        isShareStatsReady = true,
        metricSource = activity_catalog.INVITE_METRIC_SOURCES.MAP_SHARE_ENTER_COUNT,
        mapShareEnterCount = 3,
      })
      assert.is_true(res3.ok)
      assert.is_true(res3.mutated)
      assert.are.same({ 1, 3 }, res3.unlockedThresholds)
      assert.are.equal(1060, res3.grantedDiamonds)
      assert.are.equal(1060, state.wallet.diamonds)
      assert.are.equal(3, state.invite.highestObservedCount)

      -- 跳到 5 人：只补领 5 人档 1,280（累计 2,340）
      local res5
      state, res5 = activity_ledger.reconcile_invite_rewards(state, {
        isShareStatsReady = true,
        metricSource = activity_catalog.INVITE_METRIC_SOURCES.MAP_SHARE_ENTER_COUNT,
        mapShareEnterCount = 5,
      })
      assert.is_true(res5.ok)
      assert.are.same({ 5 }, res5.unlockedThresholds)
      assert.are.equal(1280, res5.grantedDiamonds)
      assert.are.equal(2340, state.invite.totalGrantedDiamonds)

      -- 跳到 20 人：一次补齐 10 人（3,680）+ 20 人（6,800）= 10,480（累计 12,820）
      local res20
      state, res20 = activity_ledger.reconcile_invite_rewards(state, {
        isShareStatsReady = true,
        metricSource = activity_catalog.INVITE_METRIC_SOURCES.MAP_SHARE_ENTER_COUNT,
        mapShareEnterCount = 20,
      })
      assert.is_true(res20.ok)
      assert.are.same({ 10, 20 }, res20.unlockedThresholds)
      assert.are.equal(10480, res20.grantedDiamonds)
      assert.are.equal(12820, state.wallet.diamonds)
      assert.are.equal(12820, state.invite.totalGrantedDiamonds)

      -- 读数回退到 1 再回到 20 均不重发、不回退最高观测人数
      local resDrop, resRecover
      state, resDrop = activity_ledger.reconcile_invite_rewards(state, {
        isShareStatsReady = true,
        metricSource = activity_catalog.INVITE_METRIC_SOURCES.MAP_SHARE_ENTER_COUNT,
        mapShareEnterCount = 1,
      })
      assert.is_true(resDrop.ok)
      assert.is_false(resDrop.mutated)
      assert.are.equal(0, resDrop.grantedDiamonds)
      assert.are.equal(20, state.invite.highestObservedCount)

      state, resRecover = activity_ledger.reconcile_invite_rewards(state, {
        isShareStatsReady = true,
        metricSource = activity_catalog.INVITE_METRIC_SOURCES.MAP_SHARE_ENTER_COUNT,
        mapShareEnterCount = 20,
      })
      assert.is_true(resRecover.ok)
      assert.is_false(resRecover.mutated)
      assert.are.equal(0, resRecover.grantedDiamonds)
      assert.are.equal(12820, state.wallet.diamonds)
    end)

    it("显式拒绝 GetEnterSharedMapTimes 总人次输入，不修改钱包与进度", function()
      local state = activity_ledger.new_state()

      local next1, resMetric = activity_ledger.reconcile_invite_rewards(state, {
        isShareStatsReady = true,
        metricSource = activity_catalog.INVITE_METRIC_SOURCES.ENTER_SHARED_MAP_TIMES,
        mapShareEnterCount = 20,
      })
      assert.is_false(resMetric.ok)
      assert.is_false(resMetric.mutated)
      assert.are.equal("forbidden_total_enter_times_metric", resMetric.reason)
      assert.are.equal(0, resMetric.grantedDiamonds)
      assert.are.equal(0, next1.wallet.diamonds)

      local next2, resField = activity_ledger.reconcile_invite_rewards(state, {
        isShareStatsReady = true,
        enterSharedMapTimes = 20,
      })
      assert.is_false(resField.ok)
      assert.is_false(resField.mutated)
      assert.are.equal("forbidden_total_enter_times_metric", resField.reason)
      assert.are.equal(0, next2.wallet.diamonds)

      -- 即便 isShareStatsReady==false，传入总人次口径依然显式拒绝
      local next3, resNotReadyBad = activity_ledger.reconcile_invite_rewards(state, {
        isShareStatsReady = false,
        metricSource = activity_catalog.INVITE_METRIC_SOURCES.ENTER_SHARED_MAP_TIMES,
        mapShareEnterCount = 0,
      })
      assert.is_false(resNotReadyBad.ok)
      assert.are.equal("forbidden_total_enter_times_metric", resNotReadyBad.reason)
      assert.are.equal(0, next3.wallet.diamonds)
    end)

    it("IsShareStatsReady==false 时返回 0 且绝不清空已保存进度", function()
      local state = activity_ledger.new_state()
      state = activity_ledger.reconcile_invite_rewards(state, {
        isShareStatsReady = true,
        metricSource = activity_catalog.INVITE_METRIC_SOURCES.MAP_SHARE_ENTER_COUNT,
        mapShareEnterCount = 5,
      })
      assert.are.equal(2340, state.wallet.diamonds)
      assert.are.equal(5, state.invite.highestObservedCount)

      local nextState, resNotReady = activity_ledger.reconcile_invite_rewards(state, {
        isShareStatsReady = false,
        metricSource = activity_catalog.INVITE_METRIC_SOURCES.MAP_SHARE_ENTER_COUNT,
        mapShareEnterCount = 0,
      })
      assert.is_true(resNotReady.ok)
      assert.is_false(resNotReady.mutated)
      assert.are.equal("share_stats_not_ready", resNotReady.reason)
      assert.are.equal(0, resNotReady.grantedDiamonds)
      assert.are.same({}, resNotReady.unlockedThresholds)
      -- 已存进度毫发无损
      assert.are.equal(2340, nextState.wallet.diamonds)
      assert.are.equal(5, nextState.invite.highestObservedCount)
      assert.is_true(nextState.invite.claimedThresholds[1])
      assert.is_true(nextState.invite.claimedThresholds[3])
      assert.is_true(nextState.invite.claimedThresholds[5])

      -- 恢复就绪后再次读到 5 不重发
      local afterReady, resAfter = activity_ledger.reconcile_invite_rewards(nextState, {
        isShareStatsReady = true,
        metricSource = activity_catalog.INVITE_METRIC_SOURCES.MAP_SHARE_ENTER_COUNT,
        mapShareEnterCount = 5,
      })
      assert.is_true(resAfter.ok)
      assert.is_false(resAfter.mutated)
      assert.are.equal(0, resAfter.grantedDiamonds)
      assert.are.equal(2340, afterReady.wallet.diamonds)
    end)
  end)

  describe("粉丝团按最高级补差与 >3 级待核对态", function()
    it("在已核实范围（1-3 级）按已领最高级补差每级 100 万贝里，退团重加沿用原记录不重发", function()
      local state = activity_ledger.new_state()

      -- 1 级：发 100 万贝里
      local res1
      state, res1 = activity_ledger.reconcile_fan_club(state, {
        isInFanClub = true,
        fanClubLevel = 1,
      })
      assert.is_true(res1.ok)
      assert.is_true(res1.mutated)
      assert.are.equal(100, res1.grantedBeri)
      assert.are.equal(1, state.fanClub.claimedHighestLevel)
      assert.are.equal(100, state.wallet.beri)

      -- 升至 3 级：补差 2 级 = 200 万贝里，累计 300 万贝里
      local res3
      state, res3 = activity_ledger.reconcile_fan_club(state, {
        isInFanClub = true,
        fanClubLevel = 3,
      })
      assert.is_true(res3.ok)
      assert.is_true(res3.mutated)
      assert.are.equal(200, res3.grantedBeri)
      assert.are.equal(3, state.fanClub.claimedHighestLevel)
      assert.are.equal(300, state.wallet.beri)
      assert.are.equal(300, state.grantedTotals.beri)

      -- 退团（isInFanClub=false, level=0）：不发放、保留原最高已领 3 级
      local resLeave
      state, resLeave = activity_ledger.reconcile_fan_club(state, {
        isInFanClub = false,
        fanClubLevel = 0,
      })
      assert.is_true(resLeave.ok)
      assert.is_false(resLeave.mutated)
      assert.are.equal(0, resLeave.grantedBeri)
      assert.are.equal(3, state.fanClub.claimedHighestLevel)
      assert.are.equal(300, state.wallet.beri)

      -- 退团重加后重新从 1 级升到 2 级、3 级：沿用原记录绝不重发
      for _, lv in ipairs({ 1, 2, 3 }) do
        local resRejoin
        state, resRejoin = activity_ledger.reconcile_fan_club(state, {
          isInFanClub = true,
          fanClubLevel = lv,
        })
        assert.is_true(resRejoin.ok)
        assert.is_false(resRejoin.mutated)
        assert.are.equal(0, resRejoin.grantedBeri)
        assert.are.equal(300, state.wallet.beri)
      end
    end)

    it("GetFanClubLevel > 3 级保留待核对态不误发；未来核实上限放开后可平滑补差且不超过 30 级", function()
      local state = activity_ledger.new_state()

      -- 首次直接观测到 5 级：默认已核实上限为 3，仅补差 1..3 级（300 万贝里），4..5 级保留待核对态不误发
      local res5
      state, res5 = activity_ledger.reconcile_fan_club(state, {
        isInFanClub = true,
        fanClubLevel = 5,
      })
      assert.is_true(res5.ok)
      assert.is_true(res5.mutated)
      assert.are.equal(300, res5.grantedBeri)
      assert.are.equal(3, state.fanClub.claimedHighestLevel)
      assert.are.equal(5, state.fanClub.highestObservedLevel)
      assert.are.equal(activity_catalog.VERIFICATION_STATUS.PENDING_VERIFICATION, res5.status)
      assert.are.equal("fan_club_level_unverified", res5.reason)
      assert.is_not_nil(state.fanClub.pendingVerification)
      assert.are.equal(5, state.fanClub.pendingVerification.observedLevel)
      assert.are.equal(3, state.fanClub.pendingVerification.verifiedMaxLevel)
      assert.are.equal(2, state.fanClub.pendingVerification.unverifiedLevels)
      assert.are.equal(300, state.wallet.beri)

      -- 再次观测到 8 级仍受默认上限 3 保护，发放 0 万贝里，更新待核对观测等级到 8
      local res8
      state, res8 = activity_ledger.reconcile_fan_club(state, {
        isInFanClub = true,
        fanClubLevel = 8,
      })
      assert.is_true(res8.ok)
      assert.are.equal(0, res8.grantedBeri)
      assert.are.equal(3, state.fanClub.claimedHighestLevel)
      assert.are.equal(activity_catalog.VERIFICATION_STATUS.PENDING_VERIFICATION, res8.status)
      assert.are.equal(8, state.fanClub.pendingVerification.observedLevel)
      assert.are.equal(5, state.fanClub.pendingVerification.unverifiedLevels)
      assert.are.equal(300, state.wallet.beri)

      -- 平台实测确认 1..30 级映射后，传入 verifiedMaxLevel=30 结算 8 级：补差 4..8 级（500 万贝里）并结清待核对态
      local resVerified8
      state, resVerified8 = activity_ledger.reconcile_fan_club(state, {
        isInFanClub = true,
        fanClubLevel = 8,
        verifiedMaxLevel = 30,
      })
      assert.is_true(resVerified8.ok)
      assert.is_true(resVerified8.mutated)
      assert.are.equal(500, resVerified8.grantedBeri)
      assert.are.equal(8, state.fanClub.claimedHighestLevel)
      assert.are.equal(activity_catalog.VERIFICATION_STATUS.VERIFIED, resVerified8.status)
      assert.is_nil(state.fanClub.pendingVerification)
      assert.are.equal(800, state.wallet.beri)

      -- 观测到超过策划 30 级上限（如 32 级）：最多发至 30 级（补 22 级 = 2,200），超出部分挂待核对不超发
      local res32
      state, res32 = activity_ledger.reconcile_fan_club(state, {
        isInFanClub = true,
        fanClubLevel = 32,
        verifiedMaxLevel = 30,
      })
      assert.is_true(res32.ok)
      assert.are.equal(2200, res32.grantedBeri)
      assert.are.equal(30, state.fanClub.claimedHighestLevel)
      assert.are.equal(3000, state.wallet.beri)
      assert.are.equal(activity_catalog.VERIFICATION_STATUS.PENDING_VERIFICATION, res32.status)
      assert.are.equal("fan_club_level_exceeds_design_cap", res32.reason)
    end)
  end)

  describe("免费购肤基准算例", function()
    local function complete_seven_days_sign_in_and_share(state)
      for day = 0, 6 do
        local ts = DAY1_START_UTC8 + day * SECONDS_PER_DAY + 3600
        local signRes
        state, signRes = activity_ledger.claim_sign_in(state, { serverTimeSeconds = ts })
        assert.is_true(signRes.ok)

        local shareRes
        state, shareRes = activity_ledger.record_daily_share(state, {
          serverTimeSeconds = ts + 60,
          mapId = "map_cannon100",
          sessionId = 100 + day,
          source = activity_catalog.SHARE_SOURCES.SHARE_MAP_EVENT,
        })
        assert.is_true(shareRes.ok)
      end
      return state
    end

    it("全核实路线：5,450 → 邀3人 6,510（差290购肤失败）→ 邀5人 7,790 购 6,800 皮肤余 990", function()
      local state = activity_ledger.new_state()
      state = complete_seven_days_sign_in_and_share(state)
      assert.are.equal(5000, state.wallet.diamonds)

      state = activity_ledger.sync_permanent_task(state, {
        taskId = "like",
        isCompleted = true,
        source = activity_catalog.PERMANENT_TASK_SOURCES.IS_MAP_LIKED,
      })
      state = activity_ledger.sync_permanent_task(state, {
        taskId = "favorite",
        isCompleted = true,
        source = activity_catalog.PERMANENT_TASK_SOURCES.IS_MAP_FAVORITED,
      })
      state = activity_ledger.sync_permanent_task(state, {
        taskId = "subscribe",
        isCompleted = true,
        source = activity_catalog.PERMANENT_TASK_SOURCES.AUTHOR_SUBSCRIBE_CHANGED,
      })
      assert.are.equal(5450, state.wallet.diamonds)

      -- 邀 3 人得 1,060 至 6,510
      local inv3
      state, inv3 = activity_ledger.reconcile_invite_rewards(state, {
        isShareStatsReady = true,
        metricSource = activity_catalog.INVITE_METRIC_SOURCES.MAP_SHARE_ENTER_COUNT,
        mapShareEnterCount = 3,
      })
      assert.are.equal(1060, inv3.grantedDiamonds)
      assert.are.equal(6510, state.wallet.diamonds)

      -- 购 6,800 钻石档皮肤（千里阳光号 skin_02）统一经 commerce_audit 单一真源结算，差 290 失败
      local envCatalog = commerce_catalog.build_environment_catalog("studio_test")
      local skin02 = commerce_catalog.find_by_business_id(envCatalog, "skin_02")
      assert.are.equal(6800, skin02.diamondPrice)
      assert.are.equal(290, skin02.diamondPrice - state.wallet.diamonds)

      local auditBefore5 = commerce_audit.new({
        accountKey = "free_skin_acc",
        envCatalog = envCatalog,
        initialDiamonds = state.wallet.diamonds,
      })
      local buyFailRes = auditBefore5:purchase_skin_with_diamonds({
        businessId = "skin_02",
        opId = "free_buy_fail_1",
        nowSeconds = DAY1_START_UTC8 + 7 * SECONDS_PER_DAY,
      })
      assert.is_false(buyFailRes.ok)
      assert.is_false(buyFailRes.mutated)
      assert.are.equal("insufficient_diamonds", buyFailRes.outcome)
      assert.are.equal(6510, auditBefore5:get_summary().diamonds)
      assert.are.equal(0, auditBefore5:get_summary().ownedSkinCount)

      -- 邀至 5 人累计 2,340 至 7,790
      local inv5
      state, inv5 = activity_ledger.reconcile_invite_rewards(state, {
        isShareStatsReady = true,
        metricSource = activity_catalog.INVITE_METRIC_SOURCES.MAP_SHARE_ENTER_COUNT,
        mapShareEnterCount = 5,
      })
      assert.are.equal(1280, inv5.grantedDiamonds)
      assert.are.equal(2340, state.invite.totalGrantedDiamonds)
      assert.are.equal(7790, state.wallet.diamonds)

      -- 以 7,790 免费钻石经 commerce_audit 购 6,800 皮肤成功余 990；复购同一皮肤被拒绝不重扣
      local auditAfter5 = commerce_audit.new({
        accountKey = "free_skin_acc",
        envCatalog = envCatalog,
        initialDiamonds = state.wallet.diamonds,
      })
      local buyOkRes = auditAfter5:purchase_skin_with_diamonds({
        businessId = "skin_02",
        opId = "free_buy_ok_1",
        nowSeconds = DAY1_START_UTC8 + 7 * SECONDS_PER_DAY + 10,
      })
      assert.is_true(buyOkRes.ok)
      assert.is_true(buyOkRes.mutated)
      assert.are.equal(6800, buyOkRes.diamondsSpent)
      assert.are.equal(990, buyOkRes.remainingDiamonds)
      assert.are.equal(990, auditAfter5:get_summary().diamonds)
      assert.are.same({ "skin_02" }, auditAfter5:get_summary().ownedSkins)

      local dupBuyRes = auditAfter5:purchase_skin_with_diamonds({
        businessId = "skin_02",
        opId = "free_buy_dup_2",
      })
      assert.is_false(dupBuyRes.ok)
      assert.are.equal("already_owned_rejected", dupBuyRes.outcome)
      assert.are.equal(990, auditAfter5:get_summary().diamonds)
    end)

    it("订阅待核实路线：购 6,800 皮肤先余 790，后续订阅核实补 200 至 990", function()
      local state = activity_ledger.new_state()
      state = complete_seven_days_sign_in_and_share(state)
      state = activity_ledger.sync_permanent_task(state, {
        taskId = "like",
        isCompleted = true,
        source = activity_catalog.PERMANENT_TASK_SOURCES.IS_MAP_LIKED,
      })
      state = activity_ledger.sync_permanent_task(state, {
        taskId = "favorite",
        isCompleted = true,
        source = activity_catalog.PERMANENT_TASK_SOURCES.IS_MAP_FAVORITED,
      })
      -- 订阅仅同步查询未核实：挂待核对态，不误发 200 钻
      local pendingSubRes
      state, pendingSubRes = activity_ledger.sync_permanent_task(state, {
        taskId = "subscribe",
        isAuthorFans = true,
        source = activity_catalog.PERMANENT_TASK_SOURCES.IS_AUTHOR_FANS,
      })
      assert.are.equal(activity_catalog.VERIFICATION_STATUS.PENDING_VERIFICATION, pendingSubRes.status)
      assert.are.equal(5250, state.wallet.diamonds)

      state = activity_ledger.reconcile_invite_rewards(state, {
        isShareStatsReady = true,
        metricSource = activity_catalog.INVITE_METRIC_SOURCES.MAP_SHARE_ENTER_COUNT,
        mapShareEnterCount = 5,
      })
      assert.are.equal(7590, state.wallet.diamonds)

      -- 经 commerce_audit 购 6,800 皮肤后先余 790
      local envCatalog = commerce_catalog.build_environment_catalog("studio_test")
      local audit = commerce_audit.new({
        accountKey = "free_skin_pending_sub",
        envCatalog = envCatalog,
        initialDiamonds = state.wallet.diamonds,
      })
      local buyRes = audit:purchase_skin_with_diamonds({
        businessId = "skin_02",
        opId = "pending_sub_buy_1",
      })
      assert.is_true(buyRes.ok)
      assert.are.equal(790, buyRes.remainingDiamonds)

      -- 后续收到可核实的订阅事件补发 200 钻，结合已花 6,800 钻后净余额为 990
      local verifiedSubRes
      state, verifiedSubRes = activity_ledger.sync_permanent_task(state, {
        taskId = "subscribe",
        isCompleted = true,
        source = activity_catalog.PERMANENT_TASK_SOURCES.AUTHOR_SUBSCRIBE_CHANGED,
      })
      assert.is_true(verifiedSubRes.ok)
      assert.are.equal(200, verifiedSubRes.grantedDiamonds)
      assert.are.equal(7790, state.wallet.diamonds)
      assert.are.equal(990, buyRes.remainingDiamonds + verifiedSubRes.grantedDiamonds)
      assert.is_nil(state.permanentTasks.pendingVerification.subscribe)
    end)
  end)
end)
