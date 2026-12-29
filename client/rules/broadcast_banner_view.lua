-- 双广播走马灯与船顶称号/红名视图模型（纯 Lua，零引擎依赖）。
-- 不变式：五榜称号、连杀倍率、体积倍率、单轴缩放与双广播枚举均取自 common/domain/bounty_rules 单一真源；
-- 船顶按五榜固定顺序排布榜首称号后再排临时称号「称号终结者」，比玩家名大 3 字号、红字金边；
-- 同一击沉兼有两条广播时，严格先播终结广播（绿标击沉者、红标目标），再播新连杀广播。
local bounty_rules = require("common.domain.bounty_rules")
local currency_format = require("common.core.currency_format")
local hud_layout = require("client.rules.hud_layout")

local broadcast_banner_view = {}

broadcast_banner_view.DEFAULT_NAME_FONT_SIZE = 20
broadcast_banner_view.TITLE_FONT_SIZE_DELTA = 3
broadcast_banner_view.DEFAULT_BANNER_DURATION_SECONDS = 4.0
broadcast_banner_view.RED_NAME_STREAK_THRESHOLD = bounty_rules.RED_NAME_STREAK
broadcast_banner_view.GODLIKE_STREAK_THRESHOLD = bounty_rules.GODLIKE_STREAK
broadcast_banner_view.GODLIKE_VOLUME_FACTOR = bounty_rules.GODLIKE_VOLUME_FACTOR
broadcast_banner_view.GODLIKE_AXIS_SCALE = bounty_rules.GODLIKE_AXIS_SCALE

-- 色板直接引用 hud_layout.STYLE 单一真源，避免跨文件重复色值。
broadcast_banner_view.COLORS = {
  TITLE_TEXT = hud_layout.STYLE.TITLE_RED,
  TITLE_STROKE = hud_layout.STYLE.TITLE_GOLD_STROKE,
  NAME_NORMAL = hud_layout.STYLE.NAME_NORMAL,
  NAME_RED = hud_layout.STYLE.NAME_RED,
  KILLER_GREEN = hud_layout.STYLE.ACCENT_GREEN,
  VICTIM_RED = hud_layout.STYLE.ACCENT_RED,
  BOUNTY_GOLD = hud_layout.STYLE.ACCENT_GOLD,
  BODY_LIGHT = hud_layout.STYLE.TXT_PRIMARY,
}

local BOARD_ICON_KEYS = {
  [bounty_rules.BOARDS.BOUNTY] = "icon_title_pirate_king",
  [bounty_rules.BOARDS.REWARD] = "icon_title_bounty_reaper",
  [bounty_rules.BOARDS.KILLS] = "icon_title_sea_dominator",
  [bounty_rules.BOARDS.NET_KILLS] = "icon_title_seven_seas_overlord",
  [bounty_rules.BOARDS.MAX_STREAK] = "icon_title_godlike",
}

broadcast_banner_view.LEADERBOARD_TITLE_SPECS = {}
for index = 1, #bounty_rules.BOARD_ORDER do
  local boardId = bounty_rules.BOARD_ORDER[index]
  local meta = bounty_rules.BOARD_META[boardId]
  broadcast_banner_view.LEADERBOARD_TITLE_SPECS[index] = {
    id = meta.id,
    label = meta.title,
    iconKey = BOARD_ICON_KEYS[boardId],
  }
end

broadcast_banner_view.TEMPORARY_TITLE_SPEC = {
  id = "terminator",
  label = bounty_rules.TERMINATOR_TITLE,
  iconKey = "icon_title_terminator",
}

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

---直接委托 common.domain.bounty_rules 计算分段连杀赏格倍率。
---@param streak number
---@return number
function broadcast_banner_view.streak_multiplier(streak)
  return bounty_rules.bounty_multiplier(streak)
end

local function format_multiplier(multiplier)
  if multiplier % 1 == 0 then
    return string.format("%d", multiplier)
  end
  return string.format("%.1f", multiplier)
end

local function format_bounty_pair(amountWan)
  local pair = currency_format.format_pair(amountWan)
  if pair then
    return pair.compact, pair.exact
  end
  return "0 万贝里", "0 万贝里"
end

local function build_shutdown_banner(killerName, victimName, victimStreak, victimBountyWan)
  local bountyText, bountyExact = format_bounty_pair(victimBountyWan)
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
  return {
    type = bounty_rules.BROADCAST_TYPES.SHUTDOWN,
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

local function build_streak_banner(killerName, killerStreak, multiplierOverride)
  local presentation = bounty_rules.streak_presentation(killerStreak)
  local multiplier = type(multiplierOverride) == "number"
    and multiplierOverride
    or presentation.multiplier
  local multText = format_multiplier(multiplier)
  local isGodlike = presentation.isGodlike
  local template = presentation.broadcastTemplate
    or (isGodlike
      and bounty_rules.BROADCAST_TEMPLATES.GODLIKE
      or bounty_rules.BROADCAST_TEMPLATES.STREAK_MULTIPLIER)
  local suffix = isGodlike
    and string.format(" 已经超神（%d 连杀）！赏格飙升至 %s 倍", killerStreak, multText)
    or string.format(" 达成 %d 连杀！当前赏格 %s 倍", killerStreak, multText)
  local segments = {
    { text = killerName, color = broadcast_banner_view.COLORS.NAME_RED, role = "killer" },
    { text = suffix, color = broadcast_banner_view.COLORS.BODY_LIGHT, role = "text" },
  }
  return {
    type = bounty_rules.BROADCAST_TYPES.STREAK,
    priorityOrder = 2,
    template = template,
    killerName = killerName,
    streak = killerStreak,
    multiplier = multiplier,
    segments = segments,
    plainText = killerName .. suffix,
  }
end

---构建船顶称号、红名与十杀体积/单轴缩放视图模型（直接消费 live_leaderboard:get_player_snapshot 真实快照）。
---@param state table|nil
---@return table
function broadcast_banner_view.build_ship_overhead(state)
  state = type(state) == "table" and state or {}
  local nameFontSize = type(state.nameFontSize) == "number" and state.nameFontSize > 0
    and math.floor(state.nameFontSize)
    or broadcast_banner_view.DEFAULT_NAME_FONT_SIZE
  local titleFontSize = nameFontSize + broadcast_banner_view.TITLE_FONT_SIZE_DELTA
  local alive = state.alive ~= false and state.isAlive ~= false
  local leftServer = state.leftServer == true
  local activeStreak = (alive and not leftServer)
    and math.max(0, math.floor(tonumber(state.streak) or 0))
    or 0
  local isRedName = bounty_rules.is_red_name(activeStreak)
  local isGodlikeScale = bounty_rules.is_godlike(activeStreak)

  local rawBoards = state.leaderBoards ~= nil and state.leaderBoards or state.leaderboardTitles
  local titleSet = leftServer and {} or to_title_set(rawBoards)
  local titles = {}
  for index = 1, #broadcast_banner_view.LEADERBOARD_TITLE_SPECS do
    local spec = broadcast_banner_view.LEADERBOARD_TITLE_SPECS[index]
    -- 阵亡时暂退可追猎赏格榜首，其余四榜照常保留
    local allowed = titleSet[spec.id] == true and (alive or spec.id ~= bounty_rules.BOARDS.BOUNTY)
    if allowed then
      local iconUri = hud_layout.resolve_icon(spec.iconKey)
      titles[#titles + 1] = {
        id = spec.id,
        label = spec.label,
        iconKey = spec.iconKey,
        iconUri = iconUri,
        isTemporary = false,
        order = index,
      }
    end
  end

  local hasTerminator = alive and (not leftServer)
    and (state.hasTerminator == true or state.hasTerminatorTitle == true)
  if hasTerminator then
    local temp = broadcast_banner_view.TEMPORARY_TITLE_SPEC
    local iconUri = hud_layout.resolve_icon(temp.iconKey)
    titles[#titles + 1] = {
      id = temp.id,
      label = temp.label,
      iconKey = temp.iconKey,
      iconUri = iconUri,
      isTemporary = true,
      order = #broadcast_banner_view.LEADERBOARD_TITLE_SPECS + 1,
    }
  end

  return {
    displayName = state.displayName or state.playerId or "",
    nameFontSize = nameFontSize,
    nameColor = isRedName and broadcast_banner_view.COLORS.NAME_RED
      or broadcast_banner_view.COLORS.NAME_NORMAL,
    streak = activeStreak,
    alive = alive,
    isRedName = isRedName,
    isGodlikeScale = isGodlikeScale,
    volumeFactor = bounty_rules.volume_scale(activeStreak),
    axisScale = bounty_rules.axis_scale(activeStreak),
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
  local victimStreak = math.max(0, math.floor(tonumber(event.victimFrozenStreak) or 0))
  local killerStreak = math.max(0, math.floor(tonumber(event.killerStreak) or 0))
  local victimBountyWan = math.max(0, math.floor(tonumber(event.victimFrozenBountyWan) or 0))

  local banners = {}
  if bounty_rules.is_red_name(victimStreak) then
    banners[#banners + 1] = build_shutdown_banner(killerName, victimName, victimStreak, victimBountyWan)
  end
  if bounty_rules.is_red_name(killerStreak) then
    banners[#banners + 1] = build_streak_banner(killerName, killerStreak, event.killerMultiplier)
  end
  return banners
end

local function resolve_display_name(displayName, nameMap, accountKey, fallbackPlayerId)
  if type(displayName) == "string" and displayName ~= "" then return displayName end
  if type(nameMap) == "table" and accountKey ~= nil and nameMap[accountKey] ~= nil then
    return nameMap[accountKey]
  end
  return fallbackPlayerId or accountKey or ""
end

---直接将 live_leaderboard:record_kill 产出的服务端广播载荷列表投影为走马灯富文本条目。
---@param serverBroadcasts table[]|nil
---@param displayNamesByAccount table<string, string>|nil
---@return table[]
function broadcast_banner_view.project_server_broadcasts(serverBroadcasts, displayNamesByAccount)
  local banners = {}
  if type(serverBroadcasts) ~= "table" then
    return banners
  end
  for index = 1, #serverBroadcasts do
    local payload = serverBroadcasts[index]
    if type(payload) == "table" then
      local killerName = resolve_display_name(
        payload.killerDisplayName, displayNamesByAccount, payload.killerAccountKey, payload.killerPlayerId
      )
      if payload.type == bounty_rules.BROADCAST_TYPES.SHUTDOWN then
        local victimName = resolve_display_name(
          payload.victimDisplayName, displayNamesByAccount, payload.victimAccountKey, payload.victimPlayerId
        )
        banners[#banners + 1] = build_shutdown_banner(
          killerName,
          victimName,
          math.max(0, math.floor(tonumber(payload.endedStreak) or 0)),
          math.max(0, math.floor(tonumber(payload.frozenBounty) or 0))
        )
      elseif payload.type == bounty_rules.BROADCAST_TYPES.STREAK then
        banners[#banners + 1] = build_streak_banner(
          killerName,
          math.max(0, math.floor(tonumber(payload.streak) or 0)),
          payload.multiplier
        )
      end
    end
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
