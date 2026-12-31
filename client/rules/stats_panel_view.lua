-- 数据统计面板视图模型（纯 Lua，零引擎依赖）。
-- 不变式：实时五榜、共用九列与历史三榜元数据均取自 common/domain 单一真源；
-- 本人行经分隔线固定在面板底部并展示真实全局名次；滚动区移出本人并严格保留他人原排名。
local constants = require("common.core.constants")
local bounty_rules = require("common.domain.bounty_rules")
local currency_format = require("common.core.currency_format")
local history_rank_schema = require("common.domain.history_rank_schema")
local hud_layout = require("client.rules.hud_layout")

local stats_panel_view = {}

local BOARD_ICON_KEYS = {
  [bounty_rules.BOARDS.BOUNTY] = "icon_title_pirate_king",
  [bounty_rules.BOARDS.REWARD] = "icon_title_bounty_reaper",
  [bounty_rules.BOARDS.KILLS] = "icon_title_sea_dominator",
  [bounty_rules.BOARDS.NET_KILLS] = "icon_title_seven_seas_overlord",
  [bounty_rules.BOARDS.MAX_STREAK] = "icon_title_godlike",
}

local COLUMN_LABELS = {
  rank = "排名",
  playerId = "玩家ID",
  level = "等级",
  kills = "击杀数",
  netKills = "净击杀数",
  maxStreak = "最高连杀",
  deaths = "死亡次数",
  earnedBounty = "获得赏金",
  currentBounty = "当前赏格",
}

local HISTORY_VALUE_FORMATS = {
  [history_rank_schema.BOARD_IDS.MAX_BOUNTY] = "currency",
  [history_rank_schema.BOARD_IDS.NET_KILLS] = "integer",
  [history_rank_schema.BOARD_IDS.TOTAL_BOUNTY] = "currency",
  [history_rank_schema.CONTRIBUTION_BOARD_ID] = "integer",
}

stats_panel_view.REALTIME_TABS = {}
local REALTIME_TAB_BY_ID = {}
for index = 1, #bounty_rules.BOARD_ORDER do
  local boardId = bounty_rules.BOARD_ORDER[index]
  local meta = bounty_rules.BOARD_META[boardId]
  local tab = {
    id = meta.id,
    label = meta.name,
    leaderTitle = meta.title,
    iconKey = BOARD_ICON_KEYS[boardId],
  }
  stats_panel_view.REALTIME_TABS[index] = tab
  REALTIME_TAB_BY_ID[tab.id] = tab
end

stats_panel_view.HISTORY_TABS = {}
local HISTORY_TAB_BY_ID = {}
for index = 1, #history_rank_schema.BOARD_ORDER do
  local boardId = history_rank_schema.BOARD_ORDER[index]
  local spec = history_rank_schema.BOARD_SPECS[boardId]
  local tab = {
    id = spec.id,
    label = spec.displayName,
    valueFormat = HISTORY_VALUE_FORMATS[boardId] or "integer",
  }
  stats_panel_view.HISTORY_TABS[index] = tab
  HISTORY_TAB_BY_ID[tab.id] = tab
end
local contribTab = {
  id = history_rank_schema.CONTRIBUTION_BOARD_ID,
  label = "贡献榜",
  valueFormat = HISTORY_VALUE_FORMATS[history_rank_schema.CONTRIBUTION_BOARD_ID],
}
stats_panel_view.HISTORY_TABS[#stats_panel_view.HISTORY_TABS + 1] = contribTab
HISTORY_TAB_BY_ID[contribTab.id] = contribTab

stats_panel_view.COLUMNS = {}
for index = 1, #bounty_rules.COLUMNS do
  local key = bounty_rules.COLUMNS[index]
  stats_panel_view.COLUMNS[index] = {
    key = key,
    label = COLUMN_LABELS[key] or key,
  }
end
stats_panel_view.STATS_COLUMN_COUNT = #stats_panel_view.COLUMNS

local function is_self_row(raw, selfPlayerId)
  if selfPlayerId == nil then
    return false
  end
  return raw.playerId == selfPlayerId or raw.accountKey == selfPlayerId or raw.rank_key == selfPlayerId
end

---将原始行列表分离为「移出本人的滚动区」与「固定底部的本人行」，滚动区严格保留他人原排名。
---@param rawRows table[]
---@param selfPlayerId any
---@param projectFn fun(raw: table, fallbackRank: integer, isSelf: boolean): table
---@return table[], table|nil
local function partition_rows_with_pinned_self(rawRows, selfPlayerId, projectFn)
  local scrollRows = {}
  local pinnedSelfRow = nil
  for index = 1, #rawRows do
    local raw = rawRows[index]
    local isSelf = is_self_row(raw, selfPlayerId)
    local row = projectFn(raw, index, isSelf)
    if isSelf and pinnedSelfRow == nil then
      row.pinnedBottom = true
      pinnedSelfRow = row
    else
      row.pinnedBottom = false
      scrollRows[#scrollRows + 1] = row
    end
  end
  return scrollRows, pinnedSelfRow
end

local function format_currency_pair(amountWan)
  local pair = currency_format.format_pair(amountWan)
  if pair then
    return pair.compact, pair.exact
  end
  return "0 万贝里", "0 万贝里"
end

local AI_PLAYER_ID = "^" .. constants.AI_POPULATION.ACCOUNT_PREFIX .. "%d+$"

local function project_realtime_row(raw, fallbackRank, isSelf)
  local rank = type(raw.rank) == "number" and raw.rank or fallbackRank
  local alive = raw.alive ~= false and raw.isAlive ~= false
  local earnedBounty = type(raw.earnedBounty) == "number" and raw.earnedBounty or 0
  local currentBounty = type(raw.currentBounty) == "number" and raw.currentBounty or 0

  local earnedText, earnedExact = format_currency_pair(earnedBounty)
  local currentBountyText = bounty_rules.PENDING_REVIVE_LABEL
  local currentBountyExact = nil
  if alive then
    currentBountyText, currentBountyExact = format_currency_pair(currentBounty)
  end

  local playerId = raw.playerId or raw.accountKey or ""
  local isAI = type(playerId) == "string" and playerId:match(AI_PLAYER_ID)
  return {
    rank = rank,
    playerId = playerId,
    playerIdText = isAI and raw.displayName or playerId,
    accountKey = raw.accountKey,
    displayName = raw.displayName or playerId,
    level = type(raw.level) == "number" and raw.level or 1,
    kills = type(raw.kills) == "number" and raw.kills or 0,
    netKills = type(raw.netKills) == "number" and raw.netKills or 0,
    maxStreak = type(raw.maxStreak) == "number" and raw.maxStreak or 0,
    deaths = type(raw.deaths) == "number" and raw.deaths or 0,
    earnedBounty = earnedBounty,
    earnedBountyText = earnedText,
    earnedBountyExact = earnedExact,
    currentBounty = alive and currentBounty or nil,
    currentBountyText = currentBountyText,
    currentBountyExact = currentBountyExact,
    alive = alive,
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

  local scrollRows, pinnedSelfRow = partition_rows_with_pinned_self(
    rawRows, opts.selfPlayerId, project_realtime_row
  )

  local tabs = {}
  for index = 1, #stats_panel_view.REALTIME_TABS do
    local item = stats_panel_view.REALTIME_TABS[index]
    local iconUri = hud_layout.resolve_icon(item.iconKey)
    tabs[index] = {
      id = item.id,
      label = item.label,
      leaderTitle = item.leaderTitle,
      iconKey = item.iconKey,
      iconUri = iconUri,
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
    return format_currency_pair(numeric)
  end
  local whole = numeric >= 0 and math.floor(numeric) or math.ceil(numeric)
  local text = tostring(whole)
  return text, text
end

---构建跨服历史三榜视图模型，直接委托 history_rank_schema 裁决贡献榜未核实兜底逻辑。
---@param opts table|nil
---@return table
function stats_panel_view.build_history(opts)
  opts = type(opts) == "table" and opts or {}
  local requestedTabId = HISTORY_TAB_BY_ID[opts.requestedTabId] and opts.requestedTabId
    or history_rank_schema.CONTRIBUTION_BOARD_ID
  local contributionVerified = opts.contributionVerified == true
  local entriesByBoard = type(opts.entriesByBoard) == "table" and opts.entriesByBoard
    or (type(opts.rowsByTab) == "table" and opts.rowsByTab or {})

  local resolved = history_rank_schema.resolve_default_history_view({
    requestedBoardId = requestedTabId,
    contributionStatus = contributionVerified
      and history_rank_schema.CONTRIBUTION_STATUS.VERIFIED
      or history_rank_schema.CONTRIBUTION_STATUS.PENDING_VERIFICATION,
    entriesByBoard = entriesByBoard,
  })

  local effectiveTabId = resolved.activeBoardId
  local effectiveTab = HISTORY_TAB_BY_ID[effectiveTabId] or stats_panel_view.HISTORY_TABS[1]
  local rawRows = resolved.entries
  local onlineNames = type(opts.onlineNames) == "table" and opts.onlineNames or {}

  local function resolve_display_name(raw, rankKey)
    local resolvedName = raw.displayName
    if not history_rank_schema.is_valid_display_name(resolvedName) or resolvedName == rankKey then
      resolvedName = nil
    end
    if resolvedName ~= nil then
      return resolvedName
    end
    local onlineName = onlineNames[rankKey]
    if history_rank_schema.is_valid_display_name(onlineName) and onlineName ~= rankKey then
      return onlineName
    end
    return rankKey
  end

  local scrollRows, pinnedSelfRow = partition_rows_with_pinned_self(
    rawRows,
    opts.selfPlayerId,
    function(raw, fallbackRank, isSelf)
      local rank = type(raw.rank) == "number" and raw.rank
        or (type(raw.ranking) == "number" and raw.ranking or fallbackRank)
      local numeric = type(raw.value) == "number" and raw.value
        or (type(raw.score) == "number" and raw.score or 0)
      local valueText, valueExact = format_history_value(numeric, effectiveTab.valueFormat)
      local playerId = raw.rank_key or raw.playerId or raw.accountKey or ""
      local displayName = resolve_display_name(raw, playerId)
      return {
        rank = rank,
        playerId = playerId,
        rankKey = playerId,
        accountKey = raw.accountKey,
        displayName = displayName,
        value = numeric,
        valueText = valueText,
        valueExact = valueExact,
        isSelf = isSelf,
        pinnedBottom = isSelf,
      }
    end
  )

  local tabs = {}
  for index = 1, #stats_panel_view.HISTORY_TABS do
    local item = stats_panel_view.HISTORY_TABS[index]
    local isContribution = item.id == history_rank_schema.CONTRIBUTION_BOARD_ID
    tabs[index] = {
      id = item.id,
      label = item.label,
      active = item.id == effectiveTabId,
      status = (isContribution and resolved.pendingVerification)
        and history_rank_schema.CONTRIBUTION_STATUS.PENDING_VERIFICATION
        or "ready",
      badgeText = (isContribution and resolved.pendingVerification) and "待核实" or nil,
    }
  end
  local delaySeconds = resolved.embedRankMaxDelaySeconds
  local delayMinutes = math.max(1, math.floor(delaySeconds / 60 + 0.5))
  local syncDelayNotice = string.format("榜单数据同步约有 %d 分钟延迟", delayMinutes)
  local fallbackNotice = resolved.fallbackApplied
    and "贡献榜口径待核实，当前默认展示历史最大赏格"
    or nil
  local displayNotice = fallbackNotice and (fallbackNotice .. "；" .. syncDelayNotice) or syncDelayNotice

  return {
    mode = "history",
    panelNodeName = "panel_statsModal",
    listNodeName = "list_statsRows",
    separatorNodeName = "img_statsSelfDivider",
    pinnedNodeName = "panel_statsPinnedSelf",
    requestedTabId = resolved.requestedBoardId,
    effectiveTabId = effectiveTabId,
    effectiveTabLabel = effectiveTab.label,
    fallbackApplied = resolved.fallbackApplied,
    contributionStatus = resolved.contributionStatus,
    contributionBadgeText = resolved.pendingVerification and "待核实" or nil,
    fallbackNotice = fallbackNotice,
    syncDelayNotice = syncDelayNotice,
    displayNotice = displayNotice,
    tabs = tabs,
    totalCount = #rawRows,
    scrollRows = scrollRows,
    pinnedSelfRow = pinnedSelfRow,
    hasSeparator = pinnedSelfRow ~= nil,
  }
end

return stats_panel_view
