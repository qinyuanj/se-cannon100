local growth = require("common.domain.growth")

local bounty_rules = {
  BOARDS = {
    BOUNTY = "bounty",
    REWARD = "reward",
    KILLS = "kills",
    NET_KILLS = "net_kills",
    MAX_STREAK = "max_streak",
  },
  BOARD_ORDER = {
    "bounty",
    "reward",
    "kills",
    "net_kills",
    "max_streak",
  },
  TITLE_BY_BOARD = {
    bounty = "海贼王",
    reward = "赏金收割王",
    kills = "纵横四海",
    net_kills = "制霸七武海",
    max_streak = "超神",
  },
  BOARD_META = {
    bounty = { id = "bounty", name = "赏格榜", title = "海贼王", column = "currentBounty" },
    reward = { id = "reward", name = "赏金榜", title = "赏金收割王", column = "earnedBounty" },
    kills = { id = "kills", name = "击杀榜", title = "纵横四海", column = "kills" },
    net_kills = { id = "net_kills", name = "净击杀榜", title = "制霸七武海", column = "netKills" },
    max_streak = { id = "max_streak", name = "连杀榜", title = "超神", column = "maxStreak" },
  },
  COLUMNS = {
    "rank",
    "playerId",
    "level",
    "kills",
    "netKills",
    "maxStreak",
    "deaths",
    "earnedBounty",
    "currentBounty",
  },
  TERMINATOR_TITLE = "称号终结者",
  PENDING_REVIVE_LABEL = "待复活",
  RED_NAME_STREAK = 5,
  GODLIKE_STREAK = 10,
  GODLIKE_VOLUME_FACTOR = 1.5,
  GODLIKE_AXIS_SCALE = 1.5 ^ (1 / 3),
  BROADCAST_TYPES = {
    SHUTDOWN = "shutdown",
    STREAK = "streak",
  },
  BROADCAST_TEMPLATES = {
    STREAK_MULTIPLIER = "streak_multiplier",
    GODLIKE = "godlike",
  },
}

local STREAK_PROMPTS = {
  [1] = "击杀！",
  [2] = "双杀",
  [3] = "三杀",
  [4] = "四杀",
  [5] = "五杀",
}

local function normalize_streak(streak)
  return math.max(0, math.floor(tonumber(streak) or 0))
end

function bounty_rules.bounty_multiplier(streak)
  local count = normalize_streak(streak)
  if count >= bounty_rules.GODLIKE_STREAK then
    return count
  end
  return math.max(2, count + 1) / 2
end

function bounty_rules.bounty_amount(baseBounty, streak)
  local count = normalize_streak(streak)
  if count >= bounty_rules.GODLIKE_STREAK then
    return baseBounty * count
  end
  return baseBounty * math.max(2, count + 1) // 2
end

function bounty_rules.current_bounty(level, streak)
  return bounty_rules.bounty_amount(growth.level_info(level).baseBounty, streak)
end

function bounty_rules.is_red_name(streak)
  return normalize_streak(streak) >= bounty_rules.RED_NAME_STREAK
end

function bounty_rules.is_godlike(streak)
  return normalize_streak(streak) >= bounty_rules.GODLIKE_STREAK
end

function bounty_rules.volume_scale(streak)
  if bounty_rules.is_godlike(streak) then
    return bounty_rules.GODLIKE_VOLUME_FACTOR
  end
  return 1
end

function bounty_rules.axis_scale(streak)
  if bounty_rules.is_godlike(streak) then
    return bounty_rules.GODLIKE_AXIS_SCALE
  end
  return 1
end

function bounty_rules.streak_presentation(streak)
  local count = normalize_streak(streak)
  local isRed = count >= bounty_rules.RED_NAME_STREAK
  local isGodlike = count >= bounty_rules.GODLIKE_STREAK
  local prompt = STREAK_PROMPTS[count]
  local broadcastTemplate
  if isGodlike then
    prompt = "超神"
    broadcastTemplate = bounty_rules.BROADCAST_TEMPLATES.GODLIKE
  elseif isRed then
    broadcastTemplate = bounty_rules.BROADCAST_TEMPLATES.STREAK_MULTIPLIER
    if not prompt then
      prompt = tostring(count) .. "连杀"
    end
  end
  return {
    streak = count,
    multiplier = bounty_rules.bounty_multiplier(count),
    isRedName = isRed,
    isGodlike = isGodlike,
    volumeFactor = bounty_rules.volume_scale(count),
    axisScale = bounty_rules.axis_scale(count),
    prompt = prompt,
    broadcastTemplate = broadcastTemplate,
  }
end

function bounty_rules.order_ship_titles(leaderBoards, hasTerminator)
  local held = {}
  if type(leaderBoards) == "table" then
    for index = 1, #leaderBoards do
      held[leaderBoards[index]] = true
    end
    for boardId, active in pairs(leaderBoards) do
      if active == true then
        held[boardId] = true
      end
    end
  end
  local result = {}
  for _, boardId in ipairs(bounty_rules.BOARD_ORDER) do
    if held[boardId] then
      result[#result + 1] = bounty_rules.TITLE_BY_BOARD[boardId]
    end
  end
  if hasTerminator == true then
    result[#result + 1] = bounty_rules.TERMINATOR_TITLE
  end
  return result
end

return bounty_rules
