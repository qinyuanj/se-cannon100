-- 免费活动面板视图模型（纯 Lua，零引擎依赖）。
-- 奖励档位、皮肤价位与状态枚举均取自 common/domain/{activity_catalog,commerce_catalog} 单一真源；
-- 支持直接消费 server/rules/activity_ledger 产出的活动状态快照。
local activity_catalog = require("common.domain.activity_catalog")
local commerce_catalog = require("common.domain.commerce_catalog")
local currency_format = require("common.core.currency_format")
local hud_layout = require("client.rules.hud_layout")

local activity_panel_view = {}

activity_panel_view.SIGN_IN_REWARDS = activity_catalog.SIGN_IN_REWARDS
activity_panel_view.SIGN_IN_TOTAL_DIAMONDS = activity_catalog.SIGN_IN_TOTAL_DIAMONDS
activity_panel_view.DAILY_SHARE_DIAMONDS = activity_catalog.DAILY_SHARE_DIAMONDS

activity_panel_view.PERMANENT_TASK_REWARDS = {}
for index = 1, #activity_catalog.PERMANENT_TASK_ORDER do
  local taskId = activity_catalog.PERMANENT_TASK_ORDER[index]
  local task = activity_catalog.get_permanent_task(taskId)
  activity_panel_view.PERMANENT_TASK_REWARDS[taskId] = task.rewardDiamonds
end

activity_panel_view.INVITE_TIERS = activity_catalog.list_invite_tiers()
activity_panel_view.INVITE_TOTAL_DIAMONDS = activity_catalog.INVITE_TOTAL_DIAMONDS

activity_panel_view.FAN_CLUB_MAX_LEVEL = activity_catalog.FAN_CLUB.DESIGN_MAX_LEVEL
activity_panel_view.FAN_CLUB_DEFAULT_VERIFIED_MAX_LEVEL = activity_catalog.FAN_CLUB.VERIFIED_MAX_LEVEL
activity_panel_view.FAN_CLUB_BERI_PER_LEVEL = activity_catalog.FAN_CLUB.BERI_PER_LEVEL
activity_panel_view.ENTRY_SKIN_DIAMOND_PRICE =
  commerce_catalog.get_default_item(commerce_catalog.BUSINESS_IDS.SKIN_01).diamondPrice

local PERMANENT_TASK_SPECS = {
  {
    id = activity_catalog.PERMANENT_TASK_IDS.LIKE,
    label = "点赞地图",
    iconKey = "icon_activity_like",
    nodeName = "panel_taskLike",
  },
  {
    id = activity_catalog.PERMANENT_TASK_IDS.FAVORITE,
    label = "收藏地图",
    iconKey = "icon_activity_favorite",
    nodeName = "panel_taskFavorite",
  },
  {
    id = activity_catalog.PERMANENT_TASK_IDS.SUBSCRIBE,
    label = "订阅作者",
    iconKey = "icon_activity_subscribe",
    nodeName = "panel_taskSubscribe",
  },
}

local function clamp_int(value, minVal, maxVal)
  if type(value) ~= "number" or value ~= value then
    return minVal
  end
  local whole = math.floor(value)
  if whole < minVal then
    return minVal
  end
  if maxVal ~= nil and whole > maxVal then
    return maxVal
  end
  return whole
end

local function build_sign_in(raw, runtimeCtx)
  raw = type(raw) == "table" and raw or {}
  local claimedDays = clamp_int(raw.claimedDays, 0, #activity_panel_view.SIGN_IN_REWARDS)
  local claimedToday = raw.claimedToday == true
  local todayDayKey = type(runtimeCtx) == "table" and runtimeCtx.todayDayKey or nil
  if not claimedToday and type(todayDayKey) == "string" then
    if raw.lastClaimDayKey == todayDayKey
      or (type(raw.claimedByDayKey) == "table" and raw.claimedByDayKey[todayDayKey] == true)
    then
      claimedToday = true
    end
  end

  local canClaimToday = (not claimedToday) and claimedDays < #activity_panel_view.SIGN_IN_REWARDS
  local nextDay = canClaimToday and (claimedDays + 1) or nil
  local iconUri, isFallback = hud_layout.resolve_icon("icon_activity_sign_in_7d")

  local days = {}
  local claimedDiamonds = 0
  for day = 1, #activity_panel_view.SIGN_IN_REWARDS do
    local reward = activity_panel_view.SIGN_IN_REWARDS[day]
    local status = "locked"
    local statusLabel = "待解锁"
    if day <= claimedDays then
      status = "claimed"
      statusLabel = "已领取"
      claimedDiamonds = claimedDiamonds + reward
    elseif day == nextDay then
      status = "claimable"
      statusLabel = "可领取"
    end
    days[day] = {
      day = day,
      nodeName = "btn_signInDay_" .. tostring(day),
      rewardDiamonds = reward,
      rewardText = currency_format.format_diamond(reward),
      status = status,
      statusLabel = statusLabel,
    }
  end

  return {
    id = "sign_in_7d",
    label = "七日签到",
    claimMode = "manual",
    iconKey = "icon_activity_sign_in_7d",
    iconUri = iconUri,
    isFallbackIcon = isFallback,
    claimedDays = claimedDays,
    claimedToday = claimedToday,
    canClaimToday = canClaimToday,
    nextDay = nextDay,
    claimedDiamonds = claimedDiamonds,
    totalDiamonds = activity_panel_view.SIGN_IN_TOTAL_DIAMONDS,
    days = days,
  }
end

local function build_daily_share(raw, runtimeCtx)
  raw = type(raw) == "table" and raw or {}
  local claimedToday = raw.claimedToday == true
  local todayDayKey = type(runtimeCtx) == "table" and runtimeCtx.todayDayKey or nil
  if not claimedToday and type(todayDayKey) == "string"
    and type(raw.claimedByDayKey) == "table" and raw.claimedByDayKey[todayDayKey] ~= nil
  then
    claimedToday = true
  end

  local rawCount = raw.claimedCount ~= nil and raw.claimedCount or raw.totalDaysClaimed
  local totalDays = clamp_int(rawCount, 0, nil)
  local iconUri, isFallback = hud_layout.resolve_icon("icon_activity_daily_share")
  return {
    id = "daily_share",
    label = "每日分享",
    nodeName = "btn_dailyShare",
    claimMode = "auto",
    iconKey = "icon_activity_daily_share",
    iconUri = iconUri,
    isFallbackIcon = isFallback,
    rewardDiamonds = activity_panel_view.DAILY_SHARE_DIAMONDS,
    rewardText = currency_format.format_diamond(activity_panel_view.DAILY_SHARE_DIAMONDS),
    claimedToday = claimedToday,
    status = claimedToday and "claimed" or "available",
    statusLabel = claimedToday and "今日已到账" or "分享得 100 钻石",
    claimedCount = totalDays,
    totalDaysClaimed = totalDays,
    claimedDiamonds = totalDays * activity_panel_view.DAILY_SHARE_DIAMONDS,
  }
end

local function build_permanent_tasks(raw)
  raw = type(raw) == "table" and raw or {}
  local claimedMap = type(raw.claimed) == "table" and raw.claimed or nil
  local pendingMap = type(raw.pendingVerification) == "table" and raw.pendingVerification or nil

  local list = {}
  local claimedDiamonds = 0
  for index = 1, #PERMANENT_TASK_SPECS do
    local spec = PERMANENT_TASK_SPECS[index]
    local item = type(raw[spec.id]) == "table" and raw[spec.id] or {}
    local isClaimed = item.claimed == true or (claimedMap ~= nil and claimedMap[spec.id] == true)
    local isPending = item.status == activity_catalog.VERIFICATION_STATUS.PENDING_VERIFICATION
      or (pendingMap ~= nil and pendingMap[spec.id] ~= nil)

    local reward = activity_panel_view.PERMANENT_TASK_REWARDS[spec.id]
    local iconUri, isFallback = hud_layout.resolve_icon(spec.iconKey)
    local status = "available"
    local statusLabel = "待达成"
    if isClaimed then
      status = "claimed"
      statusLabel = "已领取"
      claimedDiamonds = claimedDiamonds + reward
    elseif isPending then
      status = activity_catalog.VERIFICATION_STATUS.PENDING_VERIFICATION
      statusLabel = "待核实"
    end
    list[index] = {
      id = spec.id,
      label = spec.label,
      nodeName = spec.nodeName,
      claimMode = "auto",
      iconKey = spec.iconKey,
      iconUri = iconUri,
      isFallbackIcon = isFallback,
      rewardDiamonds = reward,
      rewardText = currency_format.format_diamond(reward),
      claimed = isClaimed,
      status = status,
      statusLabel = statusLabel,
    }
  end
  return list, claimedDiamonds
end

local function build_invite(raw, runtimeCtx)
  raw = type(raw) == "table" and raw or {}
  runtimeCtx = type(runtimeCtx) == "table" and runtimeCtx or {}
  local ready = raw.shareStatsReady == true
    or raw.isShareStatsReady == true
    or runtimeCtx.shareStatsReady == true
  local rawCount = raw.highestObservedCount ~= nil and raw.highestObservedCount or raw.uniqueEnterCount
  local observedCount = clamp_int(rawCount, 0, nil)
  local claimedMap = type(raw.claimedThresholds) == "table" and raw.claimedThresholds
    or (type(raw.claimedTargets) == "table" and raw.claimedTargets or {})
  local iconUri, isFallback = hud_layout.resolve_icon("icon_activity_invite")

  local tiers = {}
  local claimedDiamonds = 0
  local pendingAutoGrantCount = 0
  for index = 1, #activity_panel_view.INVITE_TIERS do
    local spec = activity_panel_view.INVITE_TIERS[index]
    local threshold = spec.threshold
    local reward = spec.rewardDiamonds
    local isClaimed = claimedMap[threshold] == true
    local reached = ready and observedCount >= threshold
    local status = "locked"
    local statusLabel = "未达成"
    if isClaimed then
      status = "claimed"
      statusLabel = "已领取"
      claimedDiamonds = claimedDiamonds + reward
    elseif reached then
      status = "claimable"
      statusLabel = "待自动补齐"
      pendingAutoGrantCount = pendingAutoGrantCount + 1
    elseif not ready then
      status = "syncing"
      statusLabel = "统计同步中"
    end
    tiers[index] = {
      index = index,
      nodeName = "panel_inviteTier_" .. tostring(index),
      threshold = threshold,
      rewardDiamonds = reward,
      rewardText = currency_format.format_diamond(reward),
      status = status,
      statusLabel = statusLabel,
    }
  end

  return {
    id = "invite",
    label = "邀请首次进图",
    claimMode = "auto",
    iconKey = "icon_activity_invite",
    iconUri = iconUri,
    isFallbackIcon = isFallback,
    shareStatsReady = ready,
    highestObservedCount = observedCount,
    syncNotice = ready and nil or "分享统计同步中，保留已保存进度",
    claimedDiamonds = claimedDiamonds,
    totalDiamonds = activity_panel_view.INVITE_TOTAL_DIAMONDS,
    pendingAutoGrantCount = pendingAutoGrantCount,
    tiers = tiers,
  }
end

local function build_fan_club(raw, runtimeCtx)
  raw = type(raw) == "table" and raw or {}
  runtimeCtx = type(runtimeCtx) == "table" and runtimeCtx or {}
  local isInFanClub = false
  if raw.isInFanClub ~= nil then
    isInFanClub = raw.isInFanClub == true
  elseif raw.inFanClub ~= nil then
    isInFanClub = raw.inFanClub == true
  elseif runtimeCtx.isInFanClub ~= nil then
    isInFanClub = runtimeCtx.isInFanClub == true
  end

  -- 不静默截断 >30 级异常，完整保留原始观测等级供待核实与告警展示。
  local rawLevel = runtimeCtx.fanClubLevel
  if rawLevel == nil then
    rawLevel = raw.level ~= nil and raw.level or raw.highestObservedLevel
  end
  local level = clamp_int(rawLevel, 0, nil)
  local rawClaimed = raw.claimedHighestLevel ~= nil and raw.claimedHighestLevel or raw.claimedMaxLevel
  local claimedHighest = clamp_int(rawClaimed, 0, activity_panel_view.FAN_CLUB_MAX_LEVEL)
  local verifiedMax = clamp_int(
    raw.verifiedMaxLevel or runtimeCtx.verifiedMaxLevel or activity_panel_view.FAN_CLUB_DEFAULT_VERIFIED_MAX_LEVEL,
    0,
    activity_panel_view.FAN_CLUB_MAX_LEVEL
  )
  local iconUri, isFallback = hud_layout.resolve_icon("icon_activity_fan_club")

  local eligibleVerifiedLevel = 0
  if isInFanClub then
    eligibleVerifiedLevel = math.min(level, verifiedMax, activity_panel_view.FAN_CLUB_MAX_LEVEL)
  end
  local claimableVerifiedLevels = math.max(0, eligibleVerifiedLevel - claimedHighest)
  local claimableBeriWan = claimableVerifiedLevels * activity_panel_view.FAN_CLUB_BERI_PER_LEVEL
  local exceedsDesignCap = level > activity_panel_view.FAN_CLUB_MAX_LEVEL
  local pendingLevelCount = isInFanClub and math.max(0, level - verifiedMax) or 0
  local hasLedgerPending = type(raw.pendingVerification) == "table"
  local hasPendingVerification = pendingLevelCount > 0 or exceedsDesignCap or hasLedgerPending

  local pendingNotice = nil
  if exceedsDesignCap then
    pendingNotice = string.format(
      "观测等级 %d 超出策划上限 %d 级，超出 %d 级的 %d 个等级暂列待核实",
      level, activity_panel_view.FAN_CLUB_MAX_LEVEL, verifiedMax, math.max(0, level - verifiedMax)
    )
  elseif pendingLevelCount > 0 then
    pendingNotice = string.format("超出 %d 级的 %d 个等级暂列待核实", verifiedMax, pendingLevelCount)
  elseif hasLedgerPending then
    pendingNotice = "存在未核实的粉丝团高阶记录，暂列待核实"
  end

  local beriPair = currency_format.format_pair(claimableBeriWan)
  return {
    id = "fan_club",
    label = "粉丝团奖励",
    nodeName = "panel_fanClubReward",
    claimMode = "auto",
    iconKey = "icon_activity_fan_club",
    iconUri = iconUri,
    isFallbackIcon = isFallback,
    isInFanClub = isInFanClub,
    level = level,
    claimedHighestLevel = claimedHighest,
    verifiedMaxLevel = verifiedMax,
    maxPlannedLevel = activity_panel_view.FAN_CLUB_MAX_LEVEL,
    beriPerLevelWan = activity_panel_view.FAN_CLUB_BERI_PER_LEVEL,
    claimableVerifiedLevels = claimableVerifiedLevels,
    claimableBeriWan = claimableBeriWan,
    claimableBeriText = beriPair and beriPair.compact or "0 万贝里",
    claimableBeriExact = beriPair and beriPair.exact or "0 万贝里",
    exceedsDesignCap = exceedsDesignCap,
    hasPendingVerification = hasPendingVerification,
    pendingLevelCount = pendingLevelCount,
    pendingNotice = pendingNotice,
  }
end

---构建完整免费活动面板视图模型（支持直接传入 activity_ledger 快照与可选运行时上下文）。
---@param state table|nil
---@param runtimeCtx table|nil
---@return table
function activity_panel_view.build(state, runtimeCtx)
  state = type(state) == "table" and state or {}
  local signIn = build_sign_in(state.signIn, runtimeCtx)
  local dailyShare = build_daily_share(state.dailyShare, runtimeCtx)
  local permanentTasks, permanentDiamonds = build_permanent_tasks(state.permanentTasks)
  local invite = build_invite(state.invite, runtimeCtx)
  local fanClub = build_fan_club(state.fanClub, runtimeCtx)

  local claimableCount = (signIn.canClaimToday and 1 or 0)
    + invite.pendingAutoGrantCount
    + (fanClub.claimableVerifiedLevels > 0 and 1 or 0)

  local claimedDiamonds = signIn.claimedDiamonds
    + dailyShare.claimedDiamonds
    + permanentDiamonds
    + invite.claimedDiamonds

  local rawBalance = type(state.wallet) == "table" and state.wallet.diamonds or state.diamondBalance
  local currentDiamonds = clamp_int(rawBalance, 0, nil)
  local targetDiamonds = activity_panel_view.ENTRY_SKIN_DIAMOND_PRICE
  local shortfall = math.max(0, targetDiamonds - currentDiamonds)
  local remainingAfterBuy = math.max(0, currentDiamonds - targetDiamonds)

  return {
    panelNodeName = "panel_activityModal",
    signIn = signIn,
    dailyShare = dailyShare,
    permanentTasks = permanentTasks,
    invite = invite,
    fanClub = fanClub,
    claimableCount = claimableCount,
    claimedDiamonds = claimedDiamonds,
    skinGoal = {
      targetDiamonds = targetDiamonds,
      currentDiamonds = currentDiamonds,
      shortfallDiamonds = shortfall,
      remainingAfterBuy = remainingAfterBuy,
      canAfford = currentDiamonds >= targetDiamonds,
    },
  }
end

return activity_panel_view
