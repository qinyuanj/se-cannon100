-- 免费活动面板视图模型（纯 Lua，零引擎依赖）。
-- 投影七日签到、每日分享、点赞/收藏/订阅、邀请首次进图与粉丝团五类活动只读视图。
local currency_format = require("common.m3.currency_format")
local official_catalog = require("common.assets.official_catalog")

local activity_panel_view = {}

activity_panel_view.SIGN_IN_REWARDS = { 100, 200, 300, 500, 700, 1000, 1500 }
activity_panel_view.SIGN_IN_TOTAL_DIAMONDS = 4300
activity_panel_view.DAILY_SHARE_DIAMONDS = 100

activity_panel_view.PERMANENT_TASK_REWARDS = {
  like = 100,
  favorite = 150,
  subscribe = 200,
}

activity_panel_view.INVITE_TIERS = {
  { target = 1, reward = 380 },
  { target = 3, reward = 680 },
  { target = 5, reward = 1280 },
  { target = 10, reward = 3680 },
  { target = 20, reward = 6800 },
}
activity_panel_view.INVITE_TOTAL_DIAMONDS = 12820

activity_panel_view.FAN_CLUB_MAX_LEVEL = 30
activity_panel_view.FAN_CLUB_DEFAULT_VERIFIED_MAX_LEVEL = 3
activity_panel_view.FAN_CLUB_BERI_PER_LEVEL = 100
activity_panel_view.ENTRY_SKIN_DIAMOND_PRICE = 6800

local PERMANENT_TASK_SPECS = {
  { id = "like", label = "点赞地图", iconKey = "icon_activity_like", nodeName = "panel_taskLike" },
  {
    id = "favorite",
    label = "收藏地图",
    iconKey = "icon_activity_favorite",
    nodeName = "panel_taskFavorite",
  },
  {
    id = "subscribe",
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

local function resolve_icon(iconKey)
  local entry = official_catalog.get_entry(iconKey)
  if not entry then
    return nil, true
  end
  if entry.status == official_catalog.STATUSES.SELECTED and entry.assetUri then
    return entry.assetUri, false
  end
  return entry.temporaryFallbackUri, true
end

local function build_sign_in(raw)
  raw = type(raw) == "table" and raw or {}
  local claimedDays = clamp_int(raw.claimedDays, 0, #activity_panel_view.SIGN_IN_REWARDS)
  local claimedToday = raw.claimedToday == true
  local canClaimToday = (not claimedToday) and claimedDays < #activity_panel_view.SIGN_IN_REWARDS
  local nextDay = canClaimToday and (claimedDays + 1) or nil
  local iconUri, isFallback = resolve_icon("icon_activity_sign_in_7d")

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

local function build_daily_share(raw)
  raw = type(raw) == "table" and raw or {}
  local claimedToday = raw.claimedToday == true
  local totalDays = clamp_int(raw.totalDaysClaimed, 0, nil)
  local iconUri, isFallback = resolve_icon("icon_activity_daily_share")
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
    totalDaysClaimed = totalDays,
    claimedDiamonds = totalDays * activity_panel_view.DAILY_SHARE_DIAMONDS,
  }
end

local function build_permanent_tasks(raw)
  raw = type(raw) == "table" and raw or {}
  local list = {}
  local claimedDiamonds = 0
  for index = 1, #PERMANENT_TASK_SPECS do
    local spec = PERMANENT_TASK_SPECS[index]
    local item = type(raw[spec.id]) == "table" and raw[spec.id] or {}
    local reward = activity_panel_view.PERMANENT_TASK_REWARDS[spec.id]
    local iconUri, isFallback = resolve_icon(spec.iconKey)
    local status = "available"
    local statusLabel = "待达成"
    if item.claimed == true then
      status = "claimed"
      statusLabel = "已领取"
      claimedDiamonds = claimedDiamonds + reward
    elseif item.status == "pending_verification" then
      status = "pending_verification"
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
      claimed = item.claimed == true,
      status = status,
      statusLabel = statusLabel,
    }
  end
  return list, claimedDiamonds
end

local function build_invite(raw)
  raw = type(raw) == "table" and raw or {}
  local ready = raw.shareStatsReady == true
  local uniqueCount = clamp_int(raw.uniqueEnterCount, 0, nil)
  local claimedMap = type(raw.claimedTargets) == "table" and raw.claimedTargets or {}
  local iconUri, isFallback = resolve_icon("icon_activity_invite")

  local tiers = {}
  local claimedDiamonds = 0
  local pendingAutoGrantCount = 0
  for index = 1, #activity_panel_view.INVITE_TIERS do
    local spec = activity_panel_view.INVITE_TIERS[index]
    local isClaimed = claimedMap[spec.target] == true
    local reached = ready and uniqueCount >= spec.target
    local status = "locked"
    local statusLabel = "未达成"
    if isClaimed then
      status = "claimed"
      statusLabel = "已领取"
      claimedDiamonds = claimedDiamonds + spec.reward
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
      target = spec.target,
      rewardDiamonds = spec.reward,
      rewardText = currency_format.format_diamond(spec.reward),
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
    uniqueEnterCount = uniqueCount,
    syncNotice = ready and nil or "分享统计同步中，保留已保存进度",
    claimedDiamonds = claimedDiamonds,
    totalDiamonds = activity_panel_view.INVITE_TOTAL_DIAMONDS,
    pendingAutoGrantCount = pendingAutoGrantCount,
    tiers = tiers,
  }
end

local function build_fan_club(raw)
  raw = type(raw) == "table" and raw or {}
  local inFanClub = raw.inFanClub == true
  local level = clamp_int(raw.level, 0, activity_panel_view.FAN_CLUB_MAX_LEVEL)
  local claimedMax = clamp_int(raw.claimedMaxLevel, 0, activity_panel_view.FAN_CLUB_MAX_LEVEL)
  local verifiedMax = clamp_int(
    raw.verifiedMaxLevel or activity_panel_view.FAN_CLUB_DEFAULT_VERIFIED_MAX_LEVEL,
    0,
    activity_panel_view.FAN_CLUB_MAX_LEVEL
  )
  local iconUri, isFallback = resolve_icon("icon_activity_fan_club")

  local eligibleVerifiedLevel = math.min(level, verifiedMax)
  local claimableVerifiedLevels = math.max(0, eligibleVerifiedLevel - claimedMax)
  local claimableBeriWan = claimableVerifiedLevels * activity_panel_view.FAN_CLUB_BERI_PER_LEVEL
  local pendingLevelCount = math.max(0, level - verifiedMax)
  local hasPendingVerification = pendingLevelCount > 0

  return {
    id = "fan_club",
    label = "粉丝团奖励",
    nodeName = "panel_fanClubReward",
    claimMode = "auto",
    iconKey = "icon_activity_fan_club",
    iconUri = iconUri,
    isFallbackIcon = isFallback,
    inFanClub = inFanClub,
    level = level,
    claimedMaxLevel = claimedMax,
    verifiedMaxLevel = verifiedMax,
    maxPlannedLevel = activity_panel_view.FAN_CLUB_MAX_LEVEL,
    beriPerLevelWan = activity_panel_view.FAN_CLUB_BERI_PER_LEVEL,
    claimableVerifiedLevels = claimableVerifiedLevels,
    claimableBeriWan = claimableBeriWan,
    claimableBeriText = currency_format.format_compact(claimableBeriWan) or "0 万贝里",
    hasPendingVerification = hasPendingVerification,
    pendingLevelCount = pendingLevelCount,
    pendingNotice = hasPendingVerification
      and string.format("超出 %d 级的 %d 个等级暂列待核实", verifiedMax, pendingLevelCount)
      or nil,
  }
end

---构建完整免费活动面板视图模型。
---@param state table|nil
---@return table
function activity_panel_view.build(state)
  state = type(state) == "table" and state or {}
  local signIn = build_sign_in(state.signIn)
  local dailyShare = build_daily_share(state.dailyShare)
  local permanentTasks, permanentDiamonds = build_permanent_tasks(state.permanentTasks)
  local invite = build_invite(state.invite)
  local fanClub = build_fan_club(state.fanClub)

  local claimableCount = (signIn.canClaimToday and 1 or 0)
    + invite.pendingAutoGrantCount
    + (fanClub.claimableVerifiedLevels > 0 and 1 or 0)

  local claimedDiamonds = signIn.claimedDiamonds
    + dailyShare.claimedDiamonds
    + permanentDiamonds
    + invite.claimedDiamonds

  local currentDiamonds = clamp_int(state.diamondBalance, 0, nil)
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
