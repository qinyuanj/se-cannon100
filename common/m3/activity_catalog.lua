-- M3 免费活动目录真源与北京时间（UTC+8）零点切日工具（纯 Lua，零引擎依赖）。
-- 真源：docs/monetization.md#免费活动与防重领、EggyAPI.lua（SocialService/Player/CommodityService/World:GetServerTime）。
local activity_catalog = {}

activity_catalog.UTC_PLUS_8_OFFSET_SECONDS = 8 * 3600
activity_catalog.SECONDS_PER_DAY = 86400

activity_catalog.CURRENCY = {
  DIAMOND = "diamond",
  BERI = "beri",
}

activity_catalog.VERIFICATION_STATUS = {
  VERIFIED = "verified",
  PENDING_VERIFICATION = "pending_verification",
}

activity_catalog.INVITE_METRIC_SOURCES = {
  MAP_SHARE_ENTER_COUNT = "GetMapShareEnterCount",
  ENTER_SHARED_MAP_TIMES = "GetEnterSharedMapTimes",
}

activity_catalog.SHARE_SOURCES = {
  SHARE_MAP_EVENT = "ShareMap",
  SHARE_MAP_TIMES = "GetShareMapTimes",
}

activity_catalog.PERMANENT_TASK_SOURCES = {
  IS_MAP_LIKED = "IsMapLiked",
  MAP_LIKE_CHANGED = "MapLikeChanged",
  IS_MAP_FAVORITED = "IsMapFavorited",
  MAP_FAVORITE_CHANGED = "MapFavoriteChanged",
  AUTHOR_SUBSCRIBE_CHANGED = "AuthorSubscribeChanged",
  IS_AUTHOR_FANS = "IsAuthorFans",
  SYNC_QUERY = "sync_query",
}

activity_catalog.SIGN_IN_REWARDS = {
  100,
  200,
  300,
  500,
  700,
  1000,
  1500,
}

activity_catalog.SIGN_IN_MAX_DAYS = #activity_catalog.SIGN_IN_REWARDS
activity_catalog.SIGN_IN_TOTAL_DIAMONDS = 4300

activity_catalog.DAILY_SHARE_DIAMONDS = 100

activity_catalog.PERMANENT_TASK_IDS = {
  LIKE = "like",
  FAVORITE = "favorite",
  SUBSCRIBE = "subscribe",
}

activity_catalog.PERMANENT_TASK_ORDER = {
  activity_catalog.PERMANENT_TASK_IDS.LIKE,
  activity_catalog.PERMANENT_TASK_IDS.FAVORITE,
  activity_catalog.PERMANENT_TASK_IDS.SUBSCRIBE,
}

-- EggyAPI Player 提供 IsMapLiked/IsMapFavorited 同步查询，缺少 IsAuthorSubscribed 同步查询，
-- 订阅须以 AuthorSubscribeChanged 事件或显式核实证据确认；IsAuthorFans 等价性待实机核实。
local PERMANENT_TASKS = {
  [activity_catalog.PERMANENT_TASK_IDS.LIKE] = {
    id = activity_catalog.PERMANENT_TASK_IDS.LIKE,
    rewardDiamonds = 100,
    currency = activity_catalog.CURRENCY.DIAMOND,
    hasSyncQuery = true,
  },
  [activity_catalog.PERMANENT_TASK_IDS.FAVORITE] = {
    id = activity_catalog.PERMANENT_TASK_IDS.FAVORITE,
    rewardDiamonds = 150,
    currency = activity_catalog.CURRENCY.DIAMOND,
    hasSyncQuery = true,
  },
  [activity_catalog.PERMANENT_TASK_IDS.SUBSCRIBE] = {
    id = activity_catalog.PERMANENT_TASK_IDS.SUBSCRIBE,
    rewardDiamonds = 200,
    currency = activity_catalog.CURRENCY.DIAMOND,
    hasSyncQuery = false,
  },
}

activity_catalog.PERMANENT_TASKS_TOTAL_DIAMONDS = 450

local INVITE_TIERS = {
  { threshold = 1, rewardDiamonds = 380 },
  { threshold = 3, rewardDiamonds = 680 },
  { threshold = 5, rewardDiamonds = 1280 },
  { threshold = 10, rewardDiamonds = 3680 },
  { threshold = 20, rewardDiamonds = 6800 },
}

activity_catalog.INVITE_TOTAL_DIAMONDS = 12820

-- CommodityService:GetFanClubLevel 在 EggyAPI 注释仅标明 0-3 级，>3 级映射待实机核实。
activity_catalog.FAN_CLUB = {
  DESIGN_MIN_LEVEL = 1,
  DESIGN_MAX_LEVEL = 30,
  VERIFIED_MAX_LEVEL = 3,
  BERI_PER_LEVEL = 100,
}

local function is_finite_number(value)
  return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

---将服务端 Unix 时间戳（秒）换算为北京时间（UTC+8）整数自然日序号（1970-01-01 为 0）。
---@param serverTimeSeconds number
---@return integer?
---@return string?
function activity_catalog.utc8_day_index(serverTimeSeconds)
  if not is_finite_number(serverTimeSeconds) then
    return nil, "invalid_server_time"
  end
  local adjusted = serverTimeSeconds + activity_catalog.UTC_PLUS_8_OFFSET_SECONDS
  return math.floor(adjusted / activity_catalog.SECONDS_PER_DAY), nil
end

---将北京时间整数自然日序号转换为公历 YYYY-MM-DD 字符串（零 os 依赖）。
-- 算法来源：Howard Hinnant Civil-from-Days 公历换算（1970-01-01 对应 0）。
---@param dayIndex integer
---@return string
function activity_catalog.day_index_to_date_key(dayIndex)
  local z = dayIndex + 719468
  local era = math.floor(z / 146097)
  local doe = z - era * 146097
  local yoe = math.floor((doe - math.floor(doe / 1460) + math.floor(doe / 36524) - math.floor(doe / 146096)) / 365)
  local year = yoe + era * 400
  local doy = doe - (365 * yoe + math.floor(yoe / 4) - math.floor(yoe / 100))
  local mp = math.floor((5 * doy + 2) / 153)
  local day = doy - math.floor((153 * mp + 2) / 5) + 1
  local month = mp < 10 and (mp + 3) or (mp - 9)
  if month <= 2 then
    year = year + 1
  end
  return string.format("%04d-%02d-%02d", year, month, day)
end

---将服务端 Unix 时间戳（秒）格式化为北京时间（UTC+8）YYYY-MM-DD 日期键。
---@param serverTimeSeconds number
---@return string?
---@return string?
function activity_catalog.utc8_day_key(serverTimeSeconds)
  local dayIndex, err = activity_catalog.utc8_day_index(serverTimeSeconds)
  if dayIndex == nil then
    return nil, err
  end
  return activity_catalog.day_index_to_date_key(dayIndex), nil
end

---按累计签到天数（1..7）查询奖励钻石数。
---@param dayNumber integer
---@return integer?
function activity_catalog.get_sign_in_reward(dayNumber)
  if type(dayNumber) ~= "number" or math.type(dayNumber) ~= "integer" then
    return nil
  end
  return activity_catalog.SIGN_IN_REWARDS[dayNumber]
end

---查询永久任务定义（返回只读副本）。
---@param taskId string
---@return table?
function activity_catalog.get_permanent_task(taskId)
  local entry = PERMANENT_TASKS[taskId]
  if entry == nil then
    return nil
  end
  return {
    id = entry.id,
    rewardDiamonds = entry.rewardDiamonds,
    currency = entry.currency,
    hasSyncQuery = entry.hasSyncQuery,
  }
end

---返回按门槛升序排列的邀新 5 档副本。
---@return table[]
function activity_catalog.list_invite_tiers()
  local out = {}
  for index = 1, #INVITE_TIERS do
    local tier = INVITE_TIERS[index]
    out[index] = {
      threshold = tier.threshold,
      rewardDiamonds = tier.rewardDiamonds,
    }
  end
  return out
end

---按邀新门槛查询档位定义（返回只读副本）。
---@param threshold integer
---@return table?
function activity_catalog.get_invite_tier(threshold)
  for index = 1, #INVITE_TIERS do
    local tier = INVITE_TIERS[index]
    if tier.threshold == threshold then
      return {
        threshold = tier.threshold,
        rewardDiamonds = tier.rewardDiamonds,
      }
    end
  end
  return nil
end

return activity_catalog
