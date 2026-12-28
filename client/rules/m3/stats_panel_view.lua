-- 数据统计面板视图模型（纯 Lua，零引擎依赖）。
-- 不变式：本人行经分隔线固定在面板底部并展示真实全局名次；滚动区移出本人并严格保留他人原排名。
local currency_format = require("common.m3.currency_format")
local official_catalog = require("common.assets.official_catalog")

local stats_panel_view = {}

stats_panel_view.REALTIME_TABS = {
  { id = "bounty", label = "赏格榜", leaderTitle = "海贼王", iconKey = "icon_title_pirate_king" },
  {
    id = "bounty_earned",
    label = "赏金榜",
    leaderTitle = "赏金收割王",
    iconKey = "icon_title_bounty_reaper",
  },
  { id = "kills", label = "击杀榜", leaderTitle = "纵横四海", iconKey = "icon_title_sea_dominator" },
  {
    id = "net_kills",
    label = "净击杀榜",
    leaderTitle = "制霸七武海",
    iconKey = "icon_title_seven_seas_overlord",
  },
  { id = "max_streak", label = "连杀榜", leaderTitle = "超神", iconKey = "icon_title_godlike" },
}

stats_panel_view.HISTORY_TABS = {
  { id = "max_bounty_history", label = "历史最大赏格", valueFormat = "currency" },
  { id = "cumulative_net_kills", label = "累计净击杀", valueFormat = "integer" },
  { id = "cumulative_bounty_earned", label = "累计赏金", valueFormat = "currency" },
  { id = "contribution", label = "贡献榜", valueFormat = "integer" },
}

stats_panel_view.COLUMNS = {
  { key = "rank", label = "排名" },
  { key = "playerId", label = "玩家ID" },
  { key = "level", label = "等级" },
  { key = "kills", label = "击杀数" },
  { key = "netKills", label = "净击杀数" },
  { key = "maxStreak", label = "最高连杀" },
  { key = "deaths", label = "死亡次数" },
  { key = "bountyEarned", label = "获得赏金" },
  { key = "currentBounty", label = "当前赏格" },
}

local REALTIME_TAB_BY_ID = {}
for index = 1, #stats_panel_view.REALTIME_TABS do
  local tab = stats_panel_view.REALTIME_TABS[index]
  REALTIME_TAB_BY_ID[tab.id] = tab
end

local HISTORY_TAB_BY_ID = {}
for index = 1, #stats_panel_view.HISTORY_TABS do
  local tab = stats_panel_view.HISTORY_TABS[index]
  HISTORY_TAB_BY_ID[tab.id] = tab
end

local function resolve_icon_uri(iconKey)
  local entry = official_catalog.get_entry(iconKey)
  if not entry then
    return nil
  end
  return entry.assetUri or entry.temporaryFallbackUri
end

local function project_realtime_row(raw, fallbackRank, isSelf)
  local rank = type(raw.rank) == "number" and raw.rank or fallbackRank
  local isAlive = raw.isAlive ~= false
  local bountyEarned = type(raw.bountyEarned) == "number" and raw.bountyEarned or 0
  local currentBounty = type(raw.currentBounty) == "number" and raw.currentBounty or 0
  local currentBountyText = "待复活"
  local currentBountyExact = nil
  if isAlive then
    currentBountyText = currency_format.format_compact(currentBounty) or "0 万贝里"
    currentBountyExact = currency_format.format_exact(currentBounty) or "0 万贝里"
  end

  return {
    rank = rank,
    playerId = raw.playerId or "",
    displayName = raw.displayName or raw.playerId or "",
    level = type(raw.level) == "number" and raw.level or 1,
    kills = type(raw.kills) == "number" and raw.kills or 0,
    netKills = type(raw.netKills) == "number" and raw.netKills or 0,
    maxStreak = type(raw.maxStreak) == "number" and raw.maxStreak or 0,
    deaths = type(raw.deaths) == "number" and raw.deaths or 0,
    bountyEarned = bountyEarned,
    bountyEarnedText = currency_format.format_compact(bountyEarned) or "0 万贝里",
    bountyEarnedExact = currency_format.format_exact(bountyEarned) or "0 万贝里",
    currentBounty = currentBounty,
    currentBountyText = currentBountyText,
    currentBountyExact = currentBountyExact,
    isAlive = isAlive,
    isSelf = isSelf == true,
    pinnedBottom = isSelf == true,
  }
end

---构建同服实时五榜视图模型：将本人行移出滚动区并以分隔线固定于底部，滚动区严格保留他人原排名。
---@param opts table|nil
---@return table
function stats_panel_view.build_realtime(opts)
  opts = type(opts) == "table" and opts or {}
  local tab = REALTIME_TAB_BY_ID[opts.tabId] or stats_panel_view.REALTIME_TABS[1]
  local rawRows = type(opts.rows) == "table" and opts.rows or {}
  local selfPlayerId = opts.selfPlayerId

  local scrollRows = {}
  local pinnedSelfRow = nil
  for index = 1, #rawRows do
    local raw = rawRows[index]
    local isSelf = selfPlayerId ~= nil and raw.playerId == selfPlayerId
    local row = project_realtime_row(raw, index, isSelf)
    if isSelf and pinnedSelfRow == nil then
      pinnedSelfRow = row
    else
      row.pinnedBottom = false
      scrollRows[#scrollRows + 1] = row
    end
  end

  local tabs = {}
  for index = 1, #stats_panel_view.REALTIME_TABS do
    local item = stats_panel_view.REALTIME_TABS[index]
    tabs[index] = {
      id = item.id,
      label = item.label,
      leaderTitle = item.leaderTitle,
      iconKey = item.iconKey,
      iconUri = resolve_icon_uri(item.iconKey),
      active = item.id == tab.id,
    }
  end

  return {
    mode = "realtime",
    panelNodeName = "panel_statsModal",
    listNodeName = "list_statsRows",
    separatorNodeName = "img_statsSelfDivider",
    pinnedNodeName = "panel_statsPinnedSelf",
    tabId = tab.id,
    tabLabel = tab.label,
    leaderTitle = tab.leaderTitle,
    tabs = tabs,
    columns = stats_panel_view.COLUMNS,
    totalCount = #rawRows,
    scrollRows = scrollRows,
    pinnedSelfRow = pinnedSelfRow,
    hasSeparator = pinnedSelfRow ~= nil,
  }
end

local function format_history_value(value, valueFormat)
  local numeric = type(value) == "number" and value or 0
  if valueFormat == "currency" then
    return currency_format.format_compact(numeric) or "0 万贝里",
      currency_format.format_exact(numeric) or "0 万贝里"
  end
  local whole = numeric >= 0 and math.floor(numeric) or math.ceil(numeric)
  local text = tostring(whole)
  return text, text
end

---构建跨服历史三榜视图模型，并在贡献榜未核实前默认兜底投影历史最大赏格。
---@param opts table|nil
---@return table
function stats_panel_view.build_history(opts)
  opts = type(opts) == "table" and opts or {}
  local requestedTabId = HISTORY_TAB_BY_ID[opts.requestedTabId] and opts.requestedTabId or "contribution"
  local contributionVerified = opts.contributionVerified == true
  local fallbackApplied = requestedTabId == "contribution" and not contributionVerified
  local effectiveTabId = fallbackApplied and "max_bounty_history" or requestedTabId
  local effectiveTab = HISTORY_TAB_BY_ID[effectiveTabId] or stats_panel_view.HISTORY_TABS[1]

  local rowsByTab = type(opts.rowsByTab) == "table" and opts.rowsByTab or {}
  local rawRows = type(rowsByTab[effectiveTabId]) == "table" and rowsByTab[effectiveTabId] or {}
  local selfPlayerId = opts.selfPlayerId

  local scrollRows = {}
  local pinnedSelfRow = nil
  for index = 1, #rawRows do
    local raw = rawRows[index]
    local rank = type(raw.rank) == "number" and raw.rank or index
    local isSelf = selfPlayerId ~= nil and raw.playerId == selfPlayerId
    local valueText, valueExact = format_history_value(raw.value, effectiveTab.valueFormat)
    local row = {
      rank = rank,
      playerId = raw.playerId or "",
      displayName = raw.displayName or raw.playerId or "",
      value = type(raw.value) == "number" and raw.value or 0,
      valueText = valueText,
      valueExact = valueExact,
      isSelf = isSelf,
      pinnedBottom = isSelf,
    }
    if isSelf and pinnedSelfRow == nil then
      pinnedSelfRow = row
    else
      row.pinnedBottom = false
      scrollRows[#scrollRows + 1] = row
    end
  end

  local tabs = {}
  for index = 1, #stats_panel_view.HISTORY_TABS do
    local item = stats_panel_view.HISTORY_TABS[index]
    local isContribution = item.id == "contribution"
    tabs[index] = {
      id = item.id,
      label = item.label,
      active = item.id == effectiveTabId,
      status = (isContribution and not contributionVerified) and "pending_verification" or "ready",
      badgeText = (isContribution and not contributionVerified) and "待核实" or nil,
    }
  end

  return {
    mode = "history",
    panelNodeName = "panel_statsModal",
    listNodeName = "list_statsRows",
    separatorNodeName = "img_statsSelfDivider",
    pinnedNodeName = "panel_statsPinnedSelf",
    requestedTabId = requestedTabId,
    effectiveTabId = effectiveTabId,
    effectiveTabLabel = effectiveTab.label,
    fallbackApplied = fallbackApplied,
    contributionStatus = contributionVerified and "verified" or "pending_verification",
    contributionBadgeText = contributionVerified and nil or "待核实",
    fallbackNotice = fallbackApplied
      and "贡献榜口径待核实，当前默认展示历史最大赏格"
      or nil,
    tabs = tabs,
    totalCount = #rawRows,
    scrollRows = scrollRows,
    pinnedSelfRow = pinnedSelfRow,
    hasSeparator = pinnedSelfRow ~= nil,
  }
end

return stats_panel_view
