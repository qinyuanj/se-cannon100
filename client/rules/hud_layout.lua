-- M3 完整主屏 HUD 响应式布局计算、五固定弹位投影与左上赏格前五视图（纯 Lua，零引擎依赖）。
-- 风格常量 STYLE 为 M3 客户端纯 Lua 视觉真源，宿主 EUI 节点与本地离线预览按此常量表对齐。
local bounty_rules = require("common.domain.bounty_rules")
local currency_format = require("common.core.currency_format")
local official_catalog = require("common.assets.official_catalog")

local hud_layout = {}

hud_layout.BASE_WIDTH = 1920
hud_layout.BASE_HEIGHT = 1080
hud_layout.SAFE_INSET_BASE = 20
hud_layout.TOP5_EXPANDED_HEIGHT = 256
hud_layout.TOP5_COLLAPSED_HEIGHT = 46

-- 规格：五个固定弹位顺序依次为实心弹(2)、霰弹(1)、链弹(3)、爆破弹(4)、燃烧弹(5)，新档默认选中第 2 格霰弹。
hud_layout.AMMO_SLOT_ORDER = { 2, 1, 3, 4, 5 }
hud_layout.AMMO_SLOT_COUNT = #hud_layout.AMMO_SLOT_ORDER
hud_layout.DEFAULT_AMMO_ID = 1
hud_layout.DEFAULT_AMMO_SLOT_INDEX = 2

local LAYOUT_BASE = {
  MIN_SCREEN_WIDTH = 640,
  MIN_SCREEN_HEIGHT = 360,
  MIN_SAFE_INSET = 8,
  SYSTEM_SIDE_INSET = 152,
  TOP5_Y = 208,
  TOP5_WIDTH = 340,
  ENTRY_PAD_X = 12,
  ENTRY_PAD_Y = 8,
  ENTRY_GAP = 12,
  ENTRY_BTN_W = 148,
  ENTRY_BTN_H = 52,
  CURRENCY_Y = 80,
  CURRENCY_W = 380,
  CURRENCY_H = 56,
  MARQUEE_GAP_Y = 14,
  MARQUEE_H = 46,
  STEER_SIZE = 248,
  BOTTOM_PAD_X = 16,
  BOTTOM_PAD_Y = 12,
  SLOT_GAP = 16,
  SLOT_W = 124,
  SLOT_H = 96,
  HP_H = 30,
  XP_H = 24,
  ROW_GAP = 10,
  SKILL_BTN_W = 220,
  HP_GAP = 16,
  ACTION_PAD = 12,
  ACTION_GAP = 18,
  COL_LEFT_W = 104,
  COL_MID_W = 104,
  COL_RIGHT_W = 132,
  CANNON_H = 132,
  RAM_H = 80,
  TORPEDO_H = 104,
  AUTO_AIM_H = 56,
  SKILL_SMALL_H = 92,
}

hud_layout.AMMO_META = {
  [1] = { name = "霰弹", iconKey = "icon_accessory_01", hotkey = "2" },
  [2] = { name = "实心弹", iconKey = "icon_accessory_02", hotkey = "1" },
  [3] = { name = "链弹", iconKey = "icon_accessory_03", hotkey = "3" },
  [4] = { name = "爆破弹", iconKey = "icon_accessory_04", hotkey = "4" },
  [5] = { name = "燃烧弹", iconKey = "icon_accessory_05", hotkey = "5" },
}

hud_layout.TOP_ENTRIES = {
  { id = "stats", nodeName = "btn_entryStats", label = "数据统计" },
  { id = "activity", nodeName = "btn_entryActivity", label = "任务" },
  { id = "gold_shop", nodeName = "btn_entryGoldShop", label = "金豆商城" },
  { id = "accessory_shop", nodeName = "btn_entryAccessoryShop", label = "配件商店" },
  { id = "skin_shop", nodeName = "btn_entrySkinShop", label = "战舰商城" },
}

hud_layout.STANDARD_RESOLUTIONS = {
  { width = 1280, height = 720, label = "1280x720" },
  { width = 1920, height = 1080, label = "1920x1080" },
  { width = 2560, height = 1440, label = "2560x1440" },
}

-- M3 客户端纯数据色板（不引用 SE Color 全局）；宿主层创建 EUI 节点时按 RGBA 分量转换。
hud_layout.STYLE = {
  BG_SEA_DEEP = "#081C2E",
  BG_PANEL = "#0F2238",
  BG_PANEL_ALPHA = 224,
  BG_CARD = "#16304D",
  BORDER_GOLD = "#F5C451",
  BORDER_STEEL = "#3B668E",
  TXT_PRIMARY = "#F4F8FF",
  TXT_SECONDARY = "#A9C2DC",
  NAME_NORMAL = "#FFFFFF",
  NAME_RED = "#FF4242",
  ACCENT_GOLD = "#FFD257",
  ACCENT_BLUE = "#4AA8FF",
  ACCENT_GREEN = "#4CE88A",
  ACCENT_RED = "#FF4D4F",
  ACCENT_ORANGE = "#FF9838",
  TITLE_RED = "#FF2B2B",
  TITLE_GOLD_STROKE = "#FFD54F",
}

local function round_px(value)
  return math.floor(value + 0.5)
end

local function make_rect(name, x, y, width, height, extra)
  local rect = {
    name = name,
    x = round_px(x),
    y = round_px(y),
    width = round_px(width),
    height = round_px(height),
  }
  rect.right = rect.x + rect.width
  rect.bottom = rect.y + rect.height
  rect.centerX = rect.x + rect.width * 0.5
  rect.centerY = rect.y + rect.height * 0.5
  if type(extra) == "table" then
    for k, v in pairs(extra) do
      rect[k] = v
    end
  end
  return rect
end

---从官方资产目录解析图标 URI 与开发期临时占位标记（供 M3 各客户端视图复用）。
---@param iconKey string
---@return string|nil, boolean
function hud_layout.resolve_icon(iconKey)
  local entry = official_catalog.get_entry(iconKey)
  if not entry then
    return nil, true
  end
  if entry.status == official_catalog.STATUSES.SELECTED and entry.assetUri then
    return entry.assetUri, false
  end
  return entry.temporaryFallbackUri, true
end

local function build_owned_ammo_set(ownedAmmo)
  local owned = { [hud_layout.DEFAULT_AMMO_ID] = true }
  if type(ownedAmmo) ~= "table" then
    return owned
  end
  for key, value in pairs(ownedAmmo) do
    if type(key) == "number" and value == true and key >= 1 and key <= 5 then
      owned[key] = true
    elseif type(value) == "number" and value % 1 == 0 and value >= 1 and value <= 5 then
      owned[value] = true
    end
  end
  return owned
end

---构建下方中央五个固定弹位视图模型。
---@param state table|nil
---@return table
function hud_layout.build_ammo_slots(state)
  state = type(state) == "table" and state or {}
  local owned = build_owned_ammo_set(state.ownedAmmo)
  local requested = state.selectedAmmoId
  local selectedAmmoId = hud_layout.DEFAULT_AMMO_ID
  if type(requested) == "number" and owned[requested] == true then
    selectedAmmoId = requested
  end

  local slots = {}
  local selectedSlotIndex = hud_layout.DEFAULT_AMMO_SLOT_INDEX
  for slotIndex = 1, #hud_layout.AMMO_SLOT_ORDER do
    local ammoId = hud_layout.AMMO_SLOT_ORDER[slotIndex]
    local meta = hud_layout.AMMO_META[ammoId]
    local iconUri, isFallback = hud_layout.resolve_icon(meta.iconKey)
    local isOwned = owned[ammoId] == true
    local isSelected = isOwned and ammoId == selectedAmmoId
    if isSelected then
      selectedSlotIndex = slotIndex
    end
    slots[slotIndex] = {
      slotIndex = slotIndex,
      ammoId = ammoId,
      nodeName = "btn_ammoSlot_" .. tostring(slotIndex),
      name = meta.name,
      hotkey = meta.hotkey,
      iconKey = meta.iconKey,
      iconUri = iconUri,
      isFallbackIcon = isFallback,
      owned = isOwned,
      locked = not isOwned,
      selected = isSelected,
    }
  end

  return {
    slots = slots,
    selectedAmmoId = selectedAmmoId,
    selectedSlotIndex = selectedSlotIndex,
  }
end

---构建左上可收起赏格前五视图模型（直接消费 live_leaderboard:get_top_bounty 真实行）。
---@param rows table|nil
---@param opts table|nil
---@return table
function hud_layout.build_top5_bounty(rows, opts)
  rows = type(rows) == "table" and rows or {}
  opts = type(opts) == "table" and opts or {}
  local collapsed = opts.collapsed == true
  local selfPlayerId = opts.selfPlayerId
  local projected = {}
  local count = math.min(5, #rows)
  for index = 1, count do
    local item = rows[index]
    local alive = item.alive ~= false and item.isAlive ~= false
    local currentBounty = type(item.currentBounty) == "number" and item.currentBounty or 0
    local bountyText = bounty_rules.PENDING_REVIVE_LABEL
    local bountyExact = nil
    if alive then
      local pair = currency_format.format_pair(currentBounty)
      bountyText = pair and pair.compact or "0 万贝里"
      bountyExact = pair and pair.exact or "0 万贝里"
    end
    projected[index] = {
      rank = item.rank or index,
      playerId = item.playerId or "",
      displayName = item.displayName or item.playerId or "",
      alive = alive,
      isSelf = selfPlayerId ~= nil and item.playerId == selfPlayerId,
      bountyText = bountyText,
      bountyExact = bountyExact,
      currentBounty = alive and currentBounty or nil,
    }
  end
  return {
    nodeName = "panel_top5Bounty",
    toggleNodeName = "btn_toggleTop5",
    collapsed = collapsed,
    visibleRowCount = collapsed and 0 or #projected,
    rows = projected,
  }
end

---计算指定分辨率下的完整主屏 HUD 响应式布局矩形。
---@param screenWidth number
---@param screenHeight number
---@param opts table|nil
---@return table
function hud_layout.compute_layout(screenWidth, screenHeight, opts)
  opts = type(opts) == "table" and opts or {}
  local w = math.max(LAYOUT_BASE.MIN_SCREEN_WIDTH, round_px(screenWidth or hud_layout.BASE_WIDTH))
  local h = math.max(LAYOUT_BASE.MIN_SCREEN_HEIGHT, round_px(screenHeight or hud_layout.BASE_HEIGHT))
  local scale = math.min(w / hud_layout.BASE_WIDTH, h / hud_layout.BASE_HEIGHT)
  local safeInset = math.max(LAYOUT_BASE.MIN_SAFE_INSET, round_px(hud_layout.SAFE_INSET_BASE * scale))
  local collapsed = opts.top5Collapsed == true

  -- #79 左侧给默认商城留位，右侧避开系统警告图标。
  local sideInset = round_px(LAYOUT_BASE.SYSTEM_SIDE_INSET * scale)
  local top5Y = round_px(LAYOUT_BASE.TOP5_Y * scale)
  local top5Width = round_px(LAYOUT_BASE.TOP5_WIDTH * scale)
  local top5Height = round_px(
    (collapsed and hud_layout.TOP5_COLLAPSED_HEIGHT or hud_layout.TOP5_EXPANDED_HEIGHT) * scale
  )
  local top5Rect = make_rect("panel_top5Bounty", sideInset, top5Y, top5Width, top5Height, {
    collapsed = collapsed,
  })

  -- 2. 顶部 5 功能入口栏（水平居中）
  local entryPadX = round_px(LAYOUT_BASE.ENTRY_PAD_X * scale)
  local entryPadY = round_px(LAYOUT_BASE.ENTRY_PAD_Y * scale)
  local entryGap = round_px(LAYOUT_BASE.ENTRY_GAP * scale)
  local entryBtnW = round_px(LAYOUT_BASE.ENTRY_BTN_W * scale)
  local entryBtnH = round_px(LAYOUT_BASE.ENTRY_BTN_H * scale)
  local entryCount = #hud_layout.TOP_ENTRIES
  local topEntriesW = entryPadX * 2 + entryBtnW * entryCount + entryGap * (entryCount - 1)
  local topEntriesH = entryPadY * 2 + entryBtnH
  local topEntriesX = round_px((w - topEntriesW) * 0.5)
  local topEntriesRect = make_rect(
    "panel_topEntries", topEntriesX, safeInset, topEntriesW, topEntriesH
  )

  local entryRects = {}
  for index = 1, entryCount do
    local spec = hud_layout.TOP_ENTRIES[index]
    local bx = topEntriesRect.x + entryPadX + (index - 1) * (entryBtnW + entryGap)
    local by = topEntriesRect.y + entryPadY
    entryRects[index] = make_rect(spec.nodeName, bx, by, entryBtnW, entryBtnH, {
      id = spec.id,
      label = spec.label,
    })
  end

  -- 3. 右上货币余额条位于性能浮层下方、奖励区上方
  local currencyW = round_px(LAYOUT_BASE.CURRENCY_W * scale)
  local currencyH = round_px(LAYOUT_BASE.CURRENCY_H * scale)
  local currencyX = w - sideInset - currencyW
  local currencyY = round_px(LAYOUT_BASE.CURRENCY_Y * scale)
  local currencyRect = make_rect("panel_currencyBar", currencyX, currencyY, currencyW, currencyH)

  -- 4. 顶部独立走马灯行（在顶部入口正下方，且左右避开赏格前五与货币条）
  local marqueeGapY = round_px(LAYOUT_BASE.MARQUEE_GAP_Y * scale)
  local marqueeH = round_px(LAYOUT_BASE.MARQUEE_H * scale)
  local marqueeY = topEntriesRect.bottom + marqueeGapY
  local marqueeRect = make_rect("panel_marqueeBar", topEntriesX, marqueeY, topEntriesW, marqueeH)

  -- 5. 左下航行摇杆 / WASD 舵控区
  local steerSize = round_px(LAYOUT_BASE.STEER_SIZE * scale)
  local steerRect = make_rect(
    "panel_steerControl", safeInset, h - safeInset - steerSize, steerSize, steerSize
  )

  -- 6. 下方中央核心状态与五固定弹位
  local bottomPadX = round_px(LAYOUT_BASE.BOTTOM_PAD_X * scale)
  local bottomPadY = round_px(LAYOUT_BASE.BOTTOM_PAD_Y * scale)
  local slotGap = round_px(LAYOUT_BASE.SLOT_GAP * scale)
  local slotW = round_px(LAYOUT_BASE.SLOT_W * scale)
  local slotH = round_px(LAYOUT_BASE.SLOT_H * scale)
  local innerW = slotW * hud_layout.AMMO_SLOT_COUNT + slotGap * (hud_layout.AMMO_SLOT_COUNT - 1)
  local hpH = round_px(LAYOUT_BASE.HP_H * scale)
  local xpH = round_px(LAYOUT_BASE.XP_H * scale)
  local rowGap = round_px(LAYOUT_BASE.ROW_GAP * scale)
  local bottomW = innerW + bottomPadX * 2
  local bottomH = bottomPadY * 2 + hpH + rowGap + xpH + rowGap + slotH
  local bottomX = round_px((w - bottomW) * 0.5)
  local bottomY = h - safeInset - bottomH
  local bottomCenterRect = make_rect("panel_bottomCenter", bottomX, bottomY, bottomW, bottomH)

  local skillBtnW = round_px(LAYOUT_BASE.SKILL_BTN_W * scale)
  local hpGap = round_px(LAYOUT_BASE.HP_GAP * scale)
  local hpW = innerW - skillBtnW - hpGap
  local hpRect = make_rect(
    "bar_hp",
    bottomCenterRect.x + bottomPadX,
    bottomCenterRect.y + bottomPadY,
    hpW,
    hpH
  )
  local pendingSkillRect = make_rect(
    "btn_pendingSkill",
    hpRect.right + hpGap,
    hpRect.y,
    skillBtnW,
    hpH
  )
  local xpRect = make_rect(
    "bar_xp",
    bottomCenterRect.x + bottomPadX,
    hpRect.bottom + rowGap,
    innerW,
    xpH
  )

  local ammoSlotRects = {}
  local slotY = xpRect.bottom + rowGap
  for slotIndex = 1, #hud_layout.AMMO_SLOT_ORDER do
    local ammoId = hud_layout.AMMO_SLOT_ORDER[slotIndex]
    local sx = bottomCenterRect.x + bottomPadX + (slotIndex - 1) * (slotW + slotGap)
    ammoSlotRects[slotIndex] = make_rect(
      "btn_ammoSlot_" .. tostring(slotIndex),
      sx,
      slotY,
      slotW,
      slotH,
      {
        slotIndex = slotIndex,
        ammoId = ammoId,
        name = hud_layout.AMMO_META[ammoId].name,
      }
    )
  end

  -- 7. 右下战斗动作区（开炮、鱼雷、鱼雷正上方自瞄开关、损管、冲刺、被动撞击状态）
  local actionPad = round_px(LAYOUT_BASE.ACTION_PAD * scale)
  local actionGap = round_px(LAYOUT_BASE.ACTION_GAP * scale)
  local colLeftW = round_px(LAYOUT_BASE.COL_LEFT_W * scale)
  local colMidW = round_px(LAYOUT_BASE.COL_MID_W * scale)
  local colRightW = round_px(LAYOUT_BASE.COL_RIGHT_W * scale)
  local cannonH = round_px(LAYOUT_BASE.CANNON_H * scale)
  local ramH = round_px(LAYOUT_BASE.RAM_H * scale)
  local torpedoH = round_px(LAYOUT_BASE.TORPEDO_H * scale)
  local autoAimH = round_px(LAYOUT_BASE.AUTO_AIM_H * scale)
  local skillSmallH = round_px(LAYOUT_BASE.SKILL_SMALL_H * scale)

  local actionW = actionPad * 2 + colLeftW + colMidW + colRightW + actionGap * 2
  local actionH = actionPad * 2 + math.max(
    ramH + actionGap + cannonH,
    autoAimH + actionGap + torpedoH,
    skillSmallH + actionGap + skillSmallH
  )
  local actionX = w - safeInset - actionW
  local actionY = h - safeInset - actionH
  local actionClusterRect = make_rect(
    "panel_actionCluster", actionX, actionY, actionW, actionH
  )

  local colLeftX = actionClusterRect.x + actionPad
  local colMidX = colLeftX + colLeftW + actionGap
  local colRightX = colMidX + colMidW + actionGap
  local actionBottomInner = actionClusterRect.bottom - actionPad

  local fireCannonRect = make_rect(
    "btn_fireCannon", colRightX, actionBottomInner - cannonH, colRightW, cannonH
  )
  local ramStatusRect = make_rect(
    "panel_ramStatus", colRightX, fireCannonRect.y - actionGap - ramH, colRightW, ramH
  )
  local fireTorpedoRect = make_rect(
    "btn_fireTorpedo", colMidX, actionBottomInner - torpedoH, colMidW, torpedoH
  )
  local autoAimToggleRect = make_rect(
    "btn_autoAimToggle", colMidX, fireTorpedoRect.y - actionGap - autoAimH, colMidW, autoAimH
  )
  local sprintRect = make_rect(
    "btn_sprint", colLeftX, actionBottomInner - skillSmallH, colLeftW, skillSmallH
  )
  local damageControlRect = make_rect(
    "btn_damageControl", colLeftX, sprintRect.y - actionGap - skillSmallH, colLeftW, skillSmallH
  )

  return {
    screen = {
      width = w,
      height = h,
      scale = scale,
      safeInset = safeInset,
    },
    topLevel = {
      top5Bounty = top5Rect,
      topEntries = topEntriesRect,
      currencyBar = currencyRect,
      marqueeBar = marqueeRect,
      steerControl = steerRect,
      bottomCenter = bottomCenterRect,
      actionCluster = actionClusterRect,
    },
    entries = entryRects,
    ammoSlots = ammoSlotRects,
    bottomBars = {
      hpBar = hpRect,
      xpBar = xpRect,
      pendingSkill = pendingSkillRect,
    },
    actions = {
      fireCannon = fireCannonRect,
      fireTorpedo = fireTorpedoRect,
      autoAimToggle = autoAimToggleRect,
      damageControl = damageControlRect,
      sprint = sprintRect,
      ramStatus = ramStatusRect,
    },
  }
end

---检测两个矩形是否重叠或间距小于 minGap。
---@param a table
---@param b table
---@param minGap number|nil
---@return boolean
function hud_layout.rects_overlap(a, b, minGap)
  local gap = minGap or 0
  return not (
    a.right + gap <= b.x
    or b.right + gap <= a.x
    or a.bottom + gap <= b.y
    or b.bottom + gap <= a.y
  )
end

local function check_inside(child, parent, violations, label)
  if child.x < parent.x or child.y < parent.y
    or child.right > parent.right or child.bottom > parent.bottom
  then
    violations[#violations + 1] = label .. " 越界于父容器 " .. tostring(parent.name)
  end
end

local function check_group_non_overlap(list, minGap, violations, groupLabel)
  for i = 1, #list do
    local a = list[i]
    if a.width <= 0 or a.height <= 0 then
      violations[#violations + 1] = groupLabel .. ":" .. tostring(a.name) .. " 尺寸非正"
    end
    for j = i + 1, #list do
      local b = list[j]
      if hud_layout.rects_overlap(a, b, minGap) then
        violations[#violations + 1] = string.format(
          "%s 重叠: %s 与 %s", groupLabel, tostring(a.name), tostring(b.name)
        )
      end
    end
  end
end

---校验整屏主 HUD 布局的屏幕边界、父子包含与零重叠不变式。
---@param layout table
---@param minGap number|nil
---@return boolean, string[]
function hud_layout.validate_layout(layout, minGap)
  local violations = {}
  local gap = minGap or 0
  local screen = layout.screen
  local safeBox = make_rect(
    "screenSafe",
    screen.safeInset,
    screen.safeInset,
    screen.width - screen.safeInset * 2,
    screen.height - screen.safeInset * 2
  )

  local topList = {
    layout.topLevel.top5Bounty,
    layout.topLevel.topEntries,
    layout.topLevel.currencyBar,
    layout.topLevel.marqueeBar,
    layout.topLevel.steerControl,
    layout.topLevel.bottomCenter,
    layout.topLevel.actionCluster,
  }
  for index = 1, #topList do
    check_inside(topList[index], safeBox, violations, topList[index].name)
  end
  check_group_non_overlap(topList, gap, violations, "topLevel")

  for index = 1, #layout.entries do
    check_inside(layout.entries[index], layout.topLevel.topEntries, violations, layout.entries[index].name)
  end
  check_group_non_overlap(layout.entries, gap, violations, "entries")

  local bottomChildren = {
    layout.bottomBars.hpBar,
    layout.bottomBars.pendingSkill,
    layout.bottomBars.xpBar,
  }
  for index = 1, #layout.ammoSlots do
    bottomChildren[#bottomChildren + 1] = layout.ammoSlots[index]
  end
  for index = 1, #bottomChildren do
    check_inside(bottomChildren[index], layout.topLevel.bottomCenter, violations, bottomChildren[index].name)
  end
  check_group_non_overlap(bottomChildren, gap, violations, "bottomCenter")

  local actionChildren = {
    layout.actions.fireCannon,
    layout.actions.fireTorpedo,
    layout.actions.autoAimToggle,
    layout.actions.damageControl,
    layout.actions.sprint,
    layout.actions.ramStatus,
  }
  for index = 1, #actionChildren do
    check_inside(actionChildren[index], layout.topLevel.actionCluster, violations, actionChildren[index].name)
  end
  check_group_non_overlap(actionChildren, gap, violations, "actionCluster")

  return #violations == 0, violations
end

return hud_layout
