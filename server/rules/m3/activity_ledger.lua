-- M3 免费活动防重领服务端纯规则账本（纯 Lua，零引擎依赖）。
-- 不变式：以独立纯表快照输入输出，绝不原地修改输入快照；所有奖励与领取标记在同一次状态迁移内原子更新；
-- 每日任务统一按服务端北京时间（UTC+8）零点切日；未核实平台缺口保留待核对态不误发。
local activity_catalog = require("common.m3.activity_catalog")

local activity_ledger = {}

local function deep_copy(value)
  if type(value) ~= "table" then
    return value
  end
  local out = {}
  for k, v in pairs(value) do
    out[deep_copy(k)] = deep_copy(v)
  end
  return out
end

local function is_non_negative_integer(value)
  return type(value) == "number" and math.type(value) == "integer" and value >= 0
end

local function is_positive_integer(value)
  return type(value) == "number" and math.type(value) == "integer" and value >= 1
end

local function is_non_empty_string(value)
  return type(value) == "string" and #value > 0
end

local function ensure_state(state)
  if type(state) == "table" and state.schemaVersion == 1 and type(state.wallet) == "table" then
    return deep_copy(state)
  end
  return activity_ledger.new_state(state)
end

local function credit_diamonds(state, amount)
  state.wallet.diamonds = state.wallet.diamonds + amount
  state.grantedTotals.diamonds = state.grantedTotals.diamonds + amount
end

local function credit_beri(state, amount)
  state.wallet.beri = state.wallet.beri + amount
  state.grantedTotals.beri = state.grantedTotals.beri + amount
end

---创建或归一化独立免费活动快照（纯表，不修改入参）。
---@param seed? table
---@return table
function activity_ledger.new_state(seed)
  local src = type(seed) == "table" and seed or {}
  local srcWallet = type(src.wallet) == "table" and src.wallet or {}
  local srcTotals = type(src.grantedTotals) == "table" and src.grantedTotals or {}
  local srcSignIn = type(src.signIn) == "table" and src.signIn or {}
  local srcShare = type(src.dailyShare) == "table" and src.dailyShare or {}
  local srcPerm = type(src.permanentTasks) == "table" and src.permanentTasks or {}
  local srcPermClaimed = type(srcPerm.claimed) == "table" and srcPerm.claimed or {}
  local srcInvite = type(src.invite) == "table" and src.invite or {}
  local srcFanClub = type(src.fanClub) == "table" and src.fanClub or {}

  return {
    schemaVersion = 1,
    wallet = {
      diamonds = is_non_negative_integer(srcWallet.diamonds) and srcWallet.diamonds or 0,
      beri = is_non_negative_integer(srcWallet.beri) and srcWallet.beri or 0,
    },
    grantedTotals = {
      diamonds = is_non_negative_integer(srcTotals.diamonds) and srcTotals.diamonds or 0,
      beri = is_non_negative_integer(srcTotals.beri) and srcTotals.beri or 0,
    },
    signIn = {
      claimedDays = is_non_negative_integer(srcSignIn.claimedDays) and srcSignIn.claimedDays or 0,
      lastClaimDayIndex = is_non_negative_integer(srcSignIn.lastClaimDayIndex) and srcSignIn.lastClaimDayIndex or nil,
      lastClaimDayKey = type(srcSignIn.lastClaimDayKey) == "string" and srcSignIn.lastClaimDayKey or nil,
      claimedByDayKey = type(srcSignIn.claimedByDayKey) == "table" and deep_copy(srcSignIn.claimedByDayKey) or {},
      claimedHistory = type(srcSignIn.claimedHistory) == "table" and deep_copy(srcSignIn.claimedHistory) or {},
    },
    dailyShare = {
      claimedByDayKey = type(srcShare.claimedByDayKey) == "table" and deep_copy(srcShare.claimedByDayKey) or {},
      claimedCount = is_non_negative_integer(srcShare.claimedCount) and srcShare.claimedCount or 0,
    },
    permanentTasks = {
      claimed = {
        like = srcPermClaimed.like == true,
        favorite = srcPermClaimed.favorite == true,
        subscribe = srcPermClaimed.subscribe == true,
      },
      pendingVerification = type(srcPerm.pendingVerification) == "table"
          and deep_copy(srcPerm.pendingVerification)
        or {},
    },
    invite = {
      highestObservedCount = is_non_negative_integer(srcInvite.highestObservedCount)
          and srcInvite.highestObservedCount
        or 0,
      claimedThresholds = type(srcInvite.claimedThresholds) == "table" and deep_copy(srcInvite.claimedThresholds) or {},
      totalGrantedDiamonds = is_non_negative_integer(srcInvite.totalGrantedDiamonds)
          and srcInvite.totalGrantedDiamonds
        or 0,
    },
    fanClub = {
      claimedHighestLevel = is_non_negative_integer(srcFanClub.claimedHighestLevel)
          and srcFanClub.claimedHighestLevel
        or 0,
      highestObservedLevel = is_non_negative_integer(srcFanClub.highestObservedLevel)
          and srcFanClub.highestObservedLevel
        or 0,
      totalGrantedBeri = is_non_negative_integer(srcFanClub.totalGrantedBeri) and srcFanClub.totalGrantedBeri or 0,
      pendingVerification = type(srcFanClub.pendingVerification) == "table"
          and deep_copy(srcFanClub.pendingVerification)
        or nil,
    },
    ownedSkins = type(src.ownedSkins) == "table" and deep_copy(src.ownedSkins) or {},
  }
end

---深拷贝活动状态快照。
---@param state table
---@return table
function activity_ledger.clone_state(state)
  return ensure_state(state)
end

---领取七日签到（北京时间 UTC+8 每日 1 次，断签续领，累计 7 天封顶）。
---@param state table
---@param req table
---@return table
---@return table
function activity_ledger.claim_sign_in(state, req)
  local nextState = ensure_state(state)
  local serverTimeSeconds = type(req) == "table" and req.serverTimeSeconds or nil
  local dayIndex, timeErr = activity_catalog.utc8_day_index(serverTimeSeconds)
  if dayIndex == nil then
    return nextState, {
      ok = false,
      mutated = false,
      reason = timeErr,
      grantedDiamonds = 0,
      claimedDays = nextState.signIn.claimedDays,
    }
  end

  local dayKey = activity_catalog.day_index_to_date_key(dayIndex)
  if nextState.signIn.claimedDays >= activity_catalog.SIGN_IN_MAX_DAYS then
    return nextState, {
      ok = false,
      mutated = false,
      reason = "sign_in_completed",
      grantedDiamonds = 0,
      dayIndex = dayIndex,
      dayKey = dayKey,
      claimedDays = nextState.signIn.claimedDays,
    }
  end

  if nextState.signIn.lastClaimDayIndex == dayIndex or nextState.signIn.claimedByDayKey[dayKey] == true then
    return nextState, {
      ok = false,
      mutated = false,
      reason = "already_claimed_today",
      grantedDiamonds = 0,
      dayIndex = dayIndex,
      dayKey = dayKey,
      claimedDays = nextState.signIn.claimedDays,
    }
  end

  local nextDayNumber = nextState.signIn.claimedDays + 1
  local rewardDiamonds = activity_catalog.get_sign_in_reward(nextDayNumber)
  nextState.signIn.claimedDays = nextDayNumber
  nextState.signIn.lastClaimDayIndex = dayIndex
  nextState.signIn.lastClaimDayKey = dayKey
  nextState.signIn.claimedByDayKey[dayKey] = true
  nextState.signIn.claimedHistory[nextDayNumber] = {
    dayIndex = dayIndex,
    dayKey = dayKey,
    rewardDiamonds = rewardDiamonds,
  }
  credit_diamonds(nextState, rewardDiamonds)

  return nextState, {
    ok = true,
    mutated = true,
    dayNumber = nextDayNumber,
    dayIndex = dayIndex,
    dayKey = dayKey,
    grantedDiamonds = rewardDiamonds,
    claimedDays = nextDayNumber,
    diamondsBalance = nextState.wallet.diamonds,
  }
end

---核实并入账每日有效 ShareMap 分享（按北京时间 UTC+8 自然日去重，支持同一次入场跨日）。
---@param state table
---@param req table
---@return table
---@return table
function activity_ledger.record_daily_share(state, req)
  local nextState = ensure_state(state)
  if type(req) ~= "table" then
    return nextState, {
      ok = false,
      mutated = false,
      reason = "invalid_request",
      grantedDiamonds = 0,
    }
  end

  if req.isValidShareEvent == false
    or req.source == activity_catalog.SHARE_SOURCES.SHARE_MAP_TIMES
    or (req.source ~= nil and req.source ~= activity_catalog.SHARE_SOURCES.SHARE_MAP_EVENT)
  then
    return nextState, {
      ok = false,
      mutated = false,
      reason = "invalid_share_event",
      grantedDiamonds = 0,
    }
  end

  local dayIndex, timeErr = activity_catalog.utc8_day_index(req.serverTimeSeconds)
  if dayIndex == nil then
    return nextState, {
      ok = false,
      mutated = false,
      reason = timeErr,
      grantedDiamonds = 0,
    }
  end

  local dayKey = activity_catalog.day_index_to_date_key(dayIndex)
  if nextState.dailyShare.claimedByDayKey[dayKey] ~= nil then
    return nextState, {
      ok = true,
      mutated = false,
      reason = "already_claimed_today",
      dayIndex = dayIndex,
      dayKey = dayKey,
      grantedDiamonds = 0,
      diamondsBalance = nextState.wallet.diamonds,
    }
  end

  local rewardDiamonds = activity_catalog.DAILY_SHARE_DIAMONDS
  nextState.dailyShare.claimedByDayKey[dayKey] = {
    dayIndex = dayIndex,
    mapId = req.mapId,
    sessionId = req.sessionId,
    rewardDiamonds = rewardDiamonds,
  }
  nextState.dailyShare.claimedCount = nextState.dailyShare.claimedCount + 1
  credit_diamonds(nextState, rewardDiamonds)

  return nextState, {
    ok = true,
    mutated = true,
    dayIndex = dayIndex,
    dayKey = dayKey,
    grantedDiamonds = rewardDiamonds,
    diamondsBalance = nextState.wallet.diamonds,
  }
end

---核实并入账点赞、收藏、订阅三项永久任务（每账号各领一次；订阅缺同步查询时保留待核对态不误发）。
---@param state table
---@param req table
---@return table
---@return table
function activity_ledger.sync_permanent_task(state, req)
  local nextState = ensure_state(state)
  if type(req) ~= "table" then
    return nextState, {
      ok = false,
      mutated = false,
      reason = "invalid_request",
      grantedDiamonds = 0,
    }
  end

  local taskId = req.taskId
  local task = activity_catalog.get_permanent_task(taskId)
  if task == nil then
    return nextState, {
      ok = false,
      mutated = false,
      reason = "unknown_permanent_task",
      taskId = taskId,
      grantedDiamonds = 0,
    }
  end

  if nextState.permanentTasks.claimed[taskId] == true then
    return nextState, {
      ok = true,
      mutated = false,
      reason = "already_claimed",
      taskId = taskId,
      status = activity_catalog.VERIFICATION_STATUS.VERIFIED,
      grantedDiamonds = 0,
      diamondsBalance = nextState.wallet.diamonds,
    }
  end

  local completed = req.isCompleted == true or req.newValue == 1
  local explicitNotCompleted = req.isCompleted == false or req.newValue == 0

  if task.hasSyncQuery then
    if not completed then
      return nextState, {
        ok = true,
        mutated = false,
        reason = "not_completed",
        taskId = taskId,
        grantedDiamonds = 0,
        diamondsBalance = nextState.wallet.diamonds,
      }
    end

    nextState.permanentTasks.claimed[taskId] = true
    nextState.permanentTasks.pendingVerification[taskId] = nil
    credit_diamonds(nextState, task.rewardDiamonds)
    return nextState, {
      ok = true,
      mutated = true,
      taskId = taskId,
      status = activity_catalog.VERIFICATION_STATUS.VERIFIED,
      grantedDiamonds = task.rewardDiamonds,
      diamondsBalance = nextState.wallet.diamonds,
    }
  end

  -- 订阅任务：EggyAPI 缺少 IsAuthorSubscribed 同步查询，仅 AuthorSubscribeChanged 或显式核实证据可入账。
  local isVerifiedSource = req.source == activity_catalog.PERMANENT_TASK_SOURCES.AUTHOR_SUBSCRIBE_CHANGED
    or req.verified == true
  if isVerifiedSource and req.verified ~= false and completed then
    nextState.permanentTasks.claimed[taskId] = true
    nextState.permanentTasks.pendingVerification[taskId] = nil
    credit_diamonds(nextState, task.rewardDiamonds)
    return nextState, {
      ok = true,
      mutated = true,
      taskId = taskId,
      status = activity_catalog.VERIFICATION_STATUS.VERIFIED,
      grantedDiamonds = task.rewardDiamonds,
      diamondsBalance = nextState.wallet.diamonds,
    }
  end

  if req.source == activity_catalog.PERMANENT_TASK_SOURCES.AUTHOR_SUBSCRIBE_CHANGED and explicitNotCompleted then
    return nextState, {
      ok = true,
      mutated = false,
      reason = "not_completed",
      taskId = taskId,
      grantedDiamonds = 0,
      diamondsBalance = nextState.wallet.diamonds,
    }
  end

  local hadPending = nextState.permanentTasks.pendingVerification[taskId] ~= nil
  nextState.permanentTasks.pendingVerification[taskId] = {
    status = activity_catalog.VERIFICATION_STATUS.PENDING_VERIFICATION,
    reason = "subscribe_sync_query_unverified",
    source = req.source or activity_catalog.PERMANENT_TASK_SOURCES.SYNC_QUERY,
    isAuthorFans = req.isAuthorFans == true,
    observedAtSeconds = req.serverTimeSeconds,
  }
  return nextState, {
    ok = true,
    mutated = not hadPending,
    reason = "subscribe_verification_pending",
    taskId = taskId,
    status = activity_catalog.VERIFICATION_STATUS.PENDING_VERIFICATION,
    grantedDiamonds = 0,
    diamondsBalance = nextState.wallet.diamonds,
  }
end

---按 GetMapShareEnterCount 首次去重人数补齐邀新 5 档奖励；
---显式拒绝 GetEnterSharedMapTimes 总人次输入；IsShareStatsReady==false 时返 0 且不清空已存进度。
---@param state table
---@param req table
---@return table
---@return table
function activity_ledger.reconcile_invite_rewards(state, req)
  local nextState = ensure_state(state)
  if type(req) ~= "table" then
    return nextState, {
      ok = false,
      mutated = false,
      reason = "invalid_request",
      grantedDiamonds = 0,
      unlockedThresholds = {},
    }
  end

  if req.metricSource == activity_catalog.INVITE_METRIC_SOURCES.ENTER_SHARED_MAP_TIMES
    or req.enterSharedMapTimes ~= nil
  then
    return nextState, {
      ok = false,
      mutated = false,
      reason = "forbidden_total_enter_times_metric",
      grantedDiamonds = 0,
      unlockedThresholds = {},
      highestObservedCount = nextState.invite.highestObservedCount,
      diamondsBalance = nextState.wallet.diamonds,
    }
  end

  if req.metricSource ~= nil
    and req.metricSource ~= activity_catalog.INVITE_METRIC_SOURCES.MAP_SHARE_ENTER_COUNT
  then
    return nextState, {
      ok = false,
      mutated = false,
      reason = "unsupported_invite_metric_source",
      grantedDiamonds = 0,
      unlockedThresholds = {},
      highestObservedCount = nextState.invite.highestObservedCount,
      diamondsBalance = nextState.wallet.diamonds,
    }
  end

  if req.isShareStatsReady ~= true then
    return nextState, {
      ok = true,
      mutated = false,
      reason = "share_stats_not_ready",
      grantedDiamonds = 0,
      unlockedThresholds = {},
      highestObservedCount = nextState.invite.highestObservedCount,
      diamondsBalance = nextState.wallet.diamonds,
    }
  end

  local count = req.mapShareEnterCount
  if not is_non_negative_integer(count) then
    return nextState, {
      ok = false,
      mutated = false,
      reason = "invalid_invite_count",
      grantedDiamonds = 0,
      unlockedThresholds = {},
      highestObservedCount = nextState.invite.highestObservedCount,
      diamondsBalance = nextState.wallet.diamonds,
    }
  end

  local observedIncreased = count > nextState.invite.highestObservedCount
  if observedIncreased then
    nextState.invite.highestObservedCount = count
  end

  local tiers = activity_catalog.list_invite_tiers()
  local unlockedThresholds = {}
  local grantedDiamonds = 0
  for index = 1, #tiers do
    local tier = tiers[index]
    if count >= tier.threshold and nextState.invite.claimedThresholds[tier.threshold] ~= true then
      nextState.invite.claimedThresholds[tier.threshold] = true
      unlockedThresholds[#unlockedThresholds + 1] = tier.threshold
      grantedDiamonds = grantedDiamonds + tier.rewardDiamonds
    end
  end

  if grantedDiamonds > 0 then
    nextState.invite.totalGrantedDiamonds = nextState.invite.totalGrantedDiamonds + grantedDiamonds
    credit_diamonds(nextState, grantedDiamonds)
  end

  return nextState, {
    ok = true,
    mutated = observedIncreased or grantedDiamonds > 0,
    unlockedThresholds = unlockedThresholds,
    grantedDiamonds = grantedDiamonds,
    highestObservedCount = nextState.invite.highestObservedCount,
    totalGrantedDiamonds = nextState.invite.totalGrantedDiamonds,
    diamondsBalance = nextState.wallet.diamonds,
  }
end

---按已领最高级补差结算粉丝团奖励（每级 100 万贝里，策划 1-30 级）；
---退团重加沿用原记录；超过已核实上限（默认 3 级）或策划上限保留待核对态不误发。
---@param state table
---@param req table
---@return table
---@return table
function activity_ledger.reconcile_fan_club(state, req)
  local nextState = ensure_state(state)
  if type(req) ~= "table" then
    return nextState, {
      ok = false,
      mutated = false,
      reason = "invalid_request",
      grantedBeri = 0,
    }
  end

  local cfg = activity_catalog.FAN_CLUB
  local verifiedMaxLevel = req.verifiedMaxLevel == nil and cfg.VERIFIED_MAX_LEVEL or req.verifiedMaxLevel
  if not is_non_negative_integer(verifiedMaxLevel)
    or verifiedMaxLevel < cfg.DESIGN_MIN_LEVEL
    or verifiedMaxLevel > cfg.DESIGN_MAX_LEVEL
  then
    return nextState, {
      ok = false,
      mutated = false,
      reason = "invalid_verified_max_level",
      grantedBeri = 0,
      claimedHighestLevel = nextState.fanClub.claimedHighestLevel,
      beriBalance = nextState.wallet.beri,
    }
  end

  local level = req.fanClubLevel
  if level == nil and req.isInFanClub == false then
    level = 0
  end
  if not is_non_negative_integer(level) then
    return nextState, {
      ok = false,
      mutated = false,
      reason = "invalid_fan_club_level",
      grantedBeri = 0,
      claimedHighestLevel = nextState.fanClub.claimedHighestLevel,
      beriBalance = nextState.wallet.beri,
    }
  end

  if req.isInFanClub == false or level == 0 then
    return nextState, {
      ok = true,
      mutated = false,
      reason = "not_in_fan_club",
      status = nextState.fanClub.pendingVerification ~= nil
          and activity_catalog.VERIFICATION_STATUS.PENDING_VERIFICATION
        or activity_catalog.VERIFICATION_STATUS.VERIFIED,
      grantedBeri = 0,
      claimedHighestLevel = nextState.fanClub.claimedHighestLevel,
      beriBalance = nextState.wallet.beri,
    }
  end

  local mutated = false
  if level > nextState.fanClub.highestObservedLevel then
    nextState.fanClub.highestObservedLevel = level
    mutated = true
  end

  local eligibleLevel = math.min(level, verifiedMaxLevel, cfg.DESIGN_MAX_LEVEL)
  local grantedBeri = 0
  if eligibleLevel > nextState.fanClub.claimedHighestLevel then
    local deltaLevels = eligibleLevel - nextState.fanClub.claimedHighestLevel
    grantedBeri = deltaLevels * cfg.BERI_PER_LEVEL
    nextState.fanClub.claimedHighestLevel = eligibleLevel
    nextState.fanClub.totalGrantedBeri = nextState.fanClub.totalGrantedBeri + grantedBeri
    credit_beri(nextState, grantedBeri)
    mutated = true
  end

  if level > verifiedMaxLevel or level > cfg.DESIGN_MAX_LEVEL then
    local exceedsDesignCap = level > cfg.DESIGN_MAX_LEVEL
    local reason = exceedsDesignCap and "fan_club_level_exceeds_design_cap" or "fan_club_level_unverified"
    local cappedObserved = math.min(level, cfg.DESIGN_MAX_LEVEL)
    local unverifiedLevels = math.max(0, cappedObserved - verifiedMaxLevel)
    local prevPending = nextState.fanClub.pendingVerification
    if prevPending == nil
      or prevPending.observedLevel ~= level
      or prevPending.verifiedMaxLevel ~= verifiedMaxLevel
      or prevPending.reason ~= reason
    then
      mutated = true
    end
    nextState.fanClub.pendingVerification = {
      status = activity_catalog.VERIFICATION_STATUS.PENDING_VERIFICATION,
      reason = reason,
      observedLevel = level,
      verifiedMaxLevel = verifiedMaxLevel,
      unverifiedLevels = unverifiedLevels,
    }
    return nextState, {
      ok = true,
      mutated = mutated,
      reason = reason,
      status = activity_catalog.VERIFICATION_STATUS.PENDING_VERIFICATION,
      grantedBeri = grantedBeri,
      claimedHighestLevel = nextState.fanClub.claimedHighestLevel,
      highestObservedLevel = nextState.fanClub.highestObservedLevel,
      pendingVerification = deep_copy(nextState.fanClub.pendingVerification),
      beriBalance = nextState.wallet.beri,
    }
  end

  local prevPending = nextState.fanClub.pendingVerification
  if prevPending ~= nil and prevPending.observedLevel <= verifiedMaxLevel and prevPending.observedLevel <= cfg.DESIGN_MAX_LEVEL then
    nextState.fanClub.pendingVerification = nil
    mutated = true
  end

  local status = nextState.fanClub.pendingVerification ~= nil
      and activity_catalog.VERIFICATION_STATUS.PENDING_VERIFICATION
    or activity_catalog.VERIFICATION_STATUS.VERIFIED

  return nextState, {
    ok = true,
    mutated = mutated,
    status = status,
    grantedBeri = grantedBeri,
    claimedHighestLevel = nextState.fanClub.claimedHighestLevel,
    highestObservedLevel = nextState.fanClub.highestObservedLevel,
    pendingVerification = nextState.fanClub.pendingVerification ~= nil
        and deep_copy(nextState.fanClub.pendingVerification)
      or nil,
    beriBalance = nextState.wallet.beri,
  }
end

---使用活动账本中的钻石余额购买指定皮肤（校验未拥有与余额充足，失败返回精确差额 shortfall）。
---@param state table
---@param req table
---@return table
---@return table
function activity_ledger.purchase_skin_with_diamonds(state, req)
  local nextState = ensure_state(state)
  if type(req) ~= "table" then
    return nextState, {
      ok = false,
      mutated = false,
      reason = "invalid_request",
      spentDiamonds = 0,
      diamondsBalance = nextState.wallet.diamonds,
    }
  end

  local skinId = req.skinId
  local priceDiamonds = req.priceDiamonds
  if not is_non_empty_string(skinId) then
    return nextState, {
      ok = false,
      mutated = false,
      reason = "invalid_skin_id",
      spentDiamonds = 0,
      diamondsBalance = nextState.wallet.diamonds,
    }
  end
  if not is_positive_integer(priceDiamonds) then
    return nextState, {
      ok = false,
      mutated = false,
      reason = "invalid_price",
      skinId = skinId,
      spentDiamonds = 0,
      diamondsBalance = nextState.wallet.diamonds,
    }
  end

  if nextState.ownedSkins[skinId] ~= nil then
    return nextState, {
      ok = false,
      mutated = false,
      reason = "skin_already_owned",
      skinId = skinId,
      spentDiamonds = 0,
      diamondsBalance = nextState.wallet.diamonds,
    }
  end

  if nextState.wallet.diamonds < priceDiamonds then
    return nextState, {
      ok = false,
      mutated = false,
      reason = "insufficient_diamonds",
      skinId = skinId,
      shortfall = priceDiamonds - nextState.wallet.diamonds,
      spentDiamonds = 0,
      diamondsBalance = nextState.wallet.diamonds,
    }
  end

  nextState.wallet.diamonds = nextState.wallet.diamonds - priceDiamonds
  nextState.ownedSkins[skinId] = {
    priceDiamonds = priceDiamonds,
    purchasedAtSeconds = req.serverTimeSeconds,
  }

  return nextState, {
    ok = true,
    mutated = true,
    skinId = skinId,
    spentDiamonds = priceDiamonds,
    diamondsBalance = nextState.wallet.diamonds,
  }
end

return activity_ledger
