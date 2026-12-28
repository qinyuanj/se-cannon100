-- 双广播走马灯与船顶称号/红名视图模型（纯 Lua，零引擎依赖）。
-- 不变式：船顶按五榜固定顺序排布榜首称号后再排临时称号「称号终结者」，比玩家名大 3 字号、红字金边；
-- 同一击沉兼有两条广播时，严格先播终结广播（绿标击沉者、红标目标），再播新连杀广播。
local currency_format = require("common.m3.currency_format")
local official_catalog = require("common.assets.official_catalog")

local broadcast_banner_view = {}

broadcast_banner_view.DEFAULT_NAME_FONT_SIZE = 20
broadcast_banner_view.TITLE_FONT_SIZE_DELTA = 3
broadcast_banner_view.DEFAULT_BANNER_DURATION_SECONDS = 4.0
broadcast_banner_view.RED_NAME_STREAK_THRESHOLD = 5
broadcast_banner_view.GODLIKE_STREAK_THRESHOLD = 10
broadcast_banner_view.GODLIKE_SCALE_MULTIPLIER = 1.5

broadcast_banner_view.COLORS = {
  TITLE_TEXT = "#FF2B2B",
  TITLE_STROKE = "#FFD54F",
  NAME_NORMAL = "#FFFFFF",
  NAME_RED = "#FF4242",
  KILLER_GREEN = "#4CE88A",
  VICTIM_RED = "#FF4D4F",
  BOUNTY_GOLD = "#FFD257",
  BODY_LIGHT = "#F4F8FF",
}

broadcast_banner_view.LEADERBOARD_TITLE_SPECS = {
  { id = "bounty", label = "海贼王", iconKey = "icon_title_pirate_king" },
  { id = "bounty_earned", label = "赏金收割王", iconKey = "icon_title_bounty_reaper" },
  { id = "kills", label = "纵横四海", iconKey = "icon_title_sea_dominator" },
  { id = "net_kills", label = "制霸七武海", iconKey = "icon_title_seven_seas_overlord" },
  { id = "max_streak", label = "超神", iconKey = "icon_title_godlike" },
}

broadcast_banner_view.TEMPORARY_TITLE_SPEC = {
  id = "terminator",
  label = "称号终结者",
  iconKey = "icon_title_terminator",
}

local function resolve_icon_uri(iconKey)
  local entry = official_catalog.get_entry(iconKey)
  if not entry then
    return nil
  end
  return entry.assetUri or entry.temporaryFallbackUri
end

local function to_title_set(rawTitles)
  local set = {}
  if type(rawTitles) ~= "table" then
    return set
  end
  for key, value in pairs(rawTitles) do
    if type(key) == "string" and value == true then
      set[key] = true
    elseif type(value) == "string" then
      set[value] = true
    end
  end
  return set
end

---按分段赏格倍率公式计算当前连杀倍率（0/1→1x, 2..9→(streak+1)/2, >=10→streak）。
---@param streak number
---@return number
function broadcast_banner_view.streak_multiplier(streak)
  local count = type(streak) == "number" and math.max(0, math.floor(streak)) or 0
  if count >= broadcast_banner_view.GODLIKE_STREAK_THRESHOLD then
    return count
  end
  return math.max(2, count + 1) / 2
end

local function format_multiplier(multiplier)
  if multiplier % 1 == 0 then
    return string.format("%d", multiplier)
  end
  return string.format("%.1f", multiplier)
end

---构建船顶称号、红名与十杀体积视图模型。
---@param state table|nil
---@return table
function broadcast_banner_view.build_ship_overhead(state)
  state = type(state) == "table" and state or {}
  local nameFontSize = type(state.nameFontSize) == "number" and state.nameFontSize > 0
    and math.floor(state.nameFontSize)
    or broadcast_banner_view.DEFAULT_NAME_FONT_SIZE
  local titleFontSize = nameFontSize + broadcast_banner_view.TITLE_FONT_SIZE_DELTA
  local isAlive = state.isAlive ~= false
  local leftServer = state.leftServer == true
  local streak = type(state.streak) == "number" and math.max(0, math.floor(state.streak)) or 0
  local isRedName = isAlive and (not leftServer)
    and streak >= broadcast_banner_view.RED_NAME_STREAK_THRESHOLD
  local isGodlikeScale = isAlive and (not leftServer)
    and streak >= broadcast_banner_view.GODLIKE_STREAK_THRESHOLD

  local titleSet = leftServer and {} or to_title_set(state.leaderboardTitles)
  local titles = {}
  for index = 1, #broadcast_banner_view.LEADERBOARD_TITLE_SPECS do
    local spec = broadcast_banner_view.LEADERBOARD_TITLE_SPECS[index]
    -- 阵亡时暂退可追猎赏格榜首，其余四榜照常保留
    local allowed = titleSet[spec.id] == true and (isAlive or spec.id ~= "bounty")
    if allowed then
      titles[#titles + 1] = {
        id = spec.id,
        label = spec.label,
        iconKey = spec.iconKey,
        iconUri = resolve_icon_uri(spec.iconKey),
        isTemporary = false,
        order = index,
      }
    end
  end

  local hasTerminator = isAlive and (not leftServer) and state.hasTerminatorTitle == true
  if hasTerminator then
    local temp = broadcast_banner_view.TEMPORARY_TITLE_SPEC
    titles[#titles + 1] = {
      id = temp.id,
      label = temp.label,
      iconKey = temp.iconKey,
      iconUri = resolve_icon_uri(temp.iconKey),
      isTemporary = true,
      order = #broadcast_banner_view.LEADERBOARD_TITLE_SPECS + 1,
    }
  end

  return {
    displayName = state.displayName or "",
    nameFontSize = nameFontSize,
    nameColor = isRedName and broadcast_banner_view.COLORS.NAME_RED
      or broadcast_banner_view.COLORS.NAME_NORMAL,
    streak = (isAlive and not leftServer) and streak or 0,
    isAlive = isAlive,
    isRedName = isRedName,
    isGodlikeScale = isGodlikeScale,
    scaleMultiplier = isGodlikeScale and broadcast_banner_view.GODLIKE_SCALE_MULTIPLIER or 1.0,
    titlePlacement = "above_name",
    titleStyle = {
      fontSize = titleFontSize,
      fontSizeDelta = broadcast_banner_view.TITLE_FONT_SIZE_DELTA,
      textColor = broadcast_banner_view.COLORS.TITLE_TEXT,
      strokeColor = broadcast_banner_view.COLORS.TITLE_STROKE,
      strokeWidth = 2,
    },
    titles = titles,
  }
end

---为单次击沉事件生成走马灯广播条目：若同时触发，严格先排终结广播，再排新连杀广播。
---@param event table|nil
---@return table[]
function broadcast_banner_view.build_kill_broadcasts(event)
  event = type(event) == "table" and event or {}
  local killerName = event.killerName or ""
  local victimName = event.victimName or ""
  local victimStreak = type(event.victimFrozenStreak) == "number"
    and math.max(0, math.floor(event.victimFrozenStreak))
    or 0
  local killerStreak = type(event.killerStreak) == "number"
    and math.max(0, math.floor(event.killerStreak))
    or 0
  local victimBountyWan = type(event.victimFrozenBountyWan) == "number"
    and math.max(0, math.floor(event.victimFrozenBountyWan))
    or 0

  local banners = {}

  -- [1] 终结广播：击沉 5 连杀及以上对手，绿标击沉者、红标目标、金标冻结赏格
  if victimStreak >= broadcast_banner_view.RED_NAME_STREAK_THRESHOLD then
    local bountyText = currency_format.format_compact(victimBountyWan) or "0 万贝里"
    local bountyExact = currency_format.format_exact(victimBountyWan) or "0 万贝里"
    local segments = {
      { text = killerName, color = broadcast_banner_view.COLORS.KILLER_GREEN, role = "killer" },
      { text = " 终结了 ", color = broadcast_banner_view.COLORS.BODY_LIGHT, role = "text" },
      { text = victimName, color = broadcast_banner_view.COLORS.VICTIM_RED, role = "victim" },
      {
        text = string.format(" 的 %d 连杀！获得赏金 ", victimStreak),
        color = broadcast_banner_view.COLORS.BODY_LIGHT,
        role = "text",
      },
      { text = bountyText, color = broadcast_banner_view.COLORS.BOUNTY_GOLD, role = "bounty" },
    }
    banners[#banners + 1] = {
      kind = "streak_ended",
      priorityOrder = 1,
      killerName = killerName,
      victimName = victimName,
      victimStreak = victimStreak,
      bountyWan = victimBountyWan,
      bountyText = bountyText,
      bountyExact = bountyExact,
      segments = segments,
      plainText = string.format(
        "%s 终结了 %s 的 %d 连杀！获得赏金 %s",
        killerName, victimName, victimStreak, bountyText
      ),
    }
  end

  -- [2] 新连杀广播：击沉者达到 5 连杀及以上，10 杀起切换超神广播模板
  if killerStreak >= broadcast_banner_view.RED_NAME_STREAK_THRESHOLD then
    local multiplier = type(event.killerMultiplier) == "number"
      and event.killerMultiplier
      or broadcast_banner_view.streak_multiplier(killerStreak)
    local isGodlike = killerStreak >= broadcast_banner_view.GODLIKE_STREAK_THRESHOLD
    local multText = format_multiplier(multiplier)
    local template = isGodlike and "godlike" or "penta_plus"
    local suffix = isGodlike
      and string.format(" 已经超神（%d 连杀）！赏格飙升至 %s 倍", killerStreak, multText)
      or string.format(" 达成 %d 连杀！当前赏格 %s 倍", killerStreak, multText)
    local segments = {
      { text = killerName, color = broadcast_banner_view.COLORS.NAME_RED, role = "killer" },
      { text = suffix, color = broadcast_banner_view.COLORS.BODY_LIGHT, role = "text" },
    }
    banners[#banners + 1] = {
      kind = "streak_milestone",
      priorityOrder = 2,
      template = template,
      killerName = killerName,
      streak = killerStreak,
      multiplier = multiplier,
      segments = segments,
      plainText = killerName .. suffix,
    }
  end

  return banners
end

---创建顶部独立走马灯的 FIFO 播报队列。
---@param opts table|nil
---@return table
function broadcast_banner_view.new_queue(opts)
  opts = type(opts) == "table" and opts or {}
  local duration = type(opts.durationSeconds) == "number" and opts.durationSeconds > 0
    and opts.durationSeconds
    or broadcast_banner_view.DEFAULT_BANNER_DURATION_SECONDS
  return {
    durationSeconds = duration,
    items = {},
    elapsedSeconds = 0,
  }
end

---将一次击沉事件产生的广播按 [1] 终结 → [2] 新连杀 顺序入队。
---@param queue table
---@param event table|nil
---@return integer
function broadcast_banner_view.enqueue_kill_event(queue, event)
  local banners = broadcast_banner_view.build_kill_broadcasts(event)
  for index = 1, #banners do
    queue.items[#queue.items + 1] = banners[index]
  end
  return #banners
end

---返回当前正在独立走马灯行展示的广播条目，队空返 nil。
---@param queue table
---@return table|nil
function broadcast_banner_view.current_banner(queue)
  return queue.items[1]
end

---按经过秒数 dt 推进走马灯播放队列。
---@param queue table
---@param dtSeconds number
---@return table|nil
function broadcast_banner_view.step_queue(queue, dtSeconds)
  if #queue.items == 0 then
    queue.elapsedSeconds = 0
    return nil
  end
  local dt = type(dtSeconds) == "number" and dtSeconds > 0 and dtSeconds or 0
  queue.elapsedSeconds = queue.elapsedSeconds + dt
  while #queue.items > 0 and queue.elapsedSeconds >= queue.durationSeconds do
    queue.elapsedSeconds = queue.elapsedSeconds - queue.durationSeconds
    table.remove(queue.items, 1)
  end
  if #queue.items == 0 then
    queue.elapsedSeconds = 0
  end
  return queue.items[1]
end

return broadcast_banner_view
