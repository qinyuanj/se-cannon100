-- M3 完整主屏 HUD 响应式布局计算、五固定弹位投影与左上赏格前五视图（纯 Lua，零引擎依赖）。
-- 风格常量 STYLE 为客户端纯 Lua 视觉真源（#129 方案 Y：海盗木船暖棕古铜风 + 高饱和功能色 + 去双层套圈）。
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

-- #129 定案基准尺寸（1920x1080，16:9 主画布）：
-- 1) 顶栏左右两侧按正式发布态避让（左避返回键与商城，右避系统警告图标），与顶部 5 入口齐平贴顶；
-- 2) 右上货币条、奖励状态面板与奖励提示条等宽且严格共右轴线；
-- 3) 右下动作簇采用右手拇指弧形大热区（3B），全部圆形战斗键严格 width == height。
local LAYOUT_BASE = {
  MIN_SCREEN_WIDTH = 640,
  MIN_SCREEN_HEIGHT = 360,
  MIN_SAFE_INSET = 8,
  LEFT_RETURN_INSET = 148,
  RIGHT_WARNING_INSET = 122,
  TOP5_WIDTH = 356,
  ENTRY_PAD_X = 8,
  ENTRY_PAD_Y = 0,
  ENTRY_GAP = 10,
  ENTRY_BTN_W = 136,
  ENTRY_BTN_H = 62,
  RIGHT_COL_W = 398,
  CURRENCY_H = 46,
  REWARD_GAP_Y = 8,
  REWARD_ROW_H = 32,
  REWARD_PAD_Y = 8,
  REWARD_DEFAULT_ROWS = 2,
  REWARD_NOTICE_H = 42,
  MARQUEE_GAP_Y = 12,
  MARQUEE_H = 44,
  STEER_SIZE = 248,
  BOTTOM_OFFSET_Y = 16,
  BOTTOM_CENTER_RATIO_X = 0.46,
  BOTTOM_PAD_X = 12,
  BOTTOM_PAD_Y = 8,
  STATUS_H = 30,
  HP_H = 44,
  XP_H = 18,
  ROW_GAP = 6,
  SLOT_ROW_GAP = 10,
  SLOT_GAP = 18,
  SLOT_SIZE = 96,
  SKILL_BTN_W = 168,
  HP_GAP = 12,
  ACTION_PAD = 8,
  ACTION_RIGHT_MARGIN = 12,
  ACTION_BOTTOM_MARGIN = 10,
  CANNON_SIZE = 196,
  TORPEDO_SIZE = 134,
  AUTO_AIM_SIZE = 86,
  SIDE_SKILL_SIZE = 132,
  TORPEDO_GAP_Y = 24,
  AUTO_AIM_GAP_Y = 44,
  SPRINT_GAP_X = 26,
  SPRINT_BOTTOM_LIFT = 8,
  REPAIR_GAP_X = 16,
  REPAIR_GAP_Y = 22,
  RAM_W = 192,
  RAM_H = 42,
  RAM_GAP_Y = 20,
  CANCEL_W = 210,
  CANCEL_H = 66,
  CANCEL_GAP_X = 24,
  CANCEL_OFFSET_Y = 24,
}

hud_layout.LAYOUT_BASE = LAYOUT_BASE

-- 基准字号表（1920x1080 逻辑像素），实屏按 scale 缩放并配最小可读保底。
hud_layout.FONT_BASE = {
  MIN_PHYSICAL = 13,
  ENTRY_LABEL = 20,
  TOP5_TITLE = 22,
  TOP5_ROW = 20,
  CURRENCY = 22,
  REWARD_SUMMARY = 21,
  REWARD_LINE = 19,
  REWARD_NOTICE = 20,
  STATUS = 20,
  HP = 22,
  XP = 17,
  AMMO_NAME = 20,
  AMMO_NAME_SELECTED = 22,
  SKILL_PRIMARY = 34,
  SKILL_SECONDARY = 24,
  AUTO_AIM = 19,
  RAM = 16,
  CANCEL = 22,
}

-- 非九宫格原画素材的原生宽高（用于纯 Lua 几何防失真守卫，确保宽高比偏差 <= 15%）。
hud_layout.ASSET_NATIVE_SIZES = {
  PLAQUE_10104 = { uri = "official://image/10104", width = 200, height = 96 },
  BOOKMARK_GOLD_16346 = { uri = "official://image/16346", width = 290, height = 132 },
  STRIPE_GOLD_10045 = { uri = "official://image/10045", width = 300, height = 118 },
  HP_FRAME_11180 = { uri = "official://image/11180", width = 522, height = 78 },
  ROUND_RECT_11082 = { uri = "official://image/11082", width = 150, height = 150, nineSlice = true },
  CIRCLE_11018 = { uri = "official://image/11018", width = 120, height = 120 },
  SEARCH_10008 = { uri = "official://image/10008", width = 76, height = 76 },
}

hud_layout.AMMO_META = {
  [1] = { name = "霰弹", iconKey = "icon_accessory_01", hotkey = "2" },
  [2] = { name = "实心弹", iconKey = "icon_accessory_02", hotkey = "1" },
  [3] = { name = "链弹", iconKey = "icon_accessory_03", hotkey = "3" },
  [4] = { name = "爆破弹", iconKey = "icon_accessory_04", hotkey = "4" },
  [5] = { name = "燃烧弹", iconKey = "icon_accessory_05", hotkey = "5" },
}

hud_layout.TOP_ENTRIES = {
  { id = "stats", nodeName = "btn_entryStats", label = "数据统计", iconUri = "official://image/11005", tint = "#FFFFFF" },
  { id = "activity", nodeName = "btn_entryActivity", label = "任务", iconUri = "official://image/16936", tint = "#FFF0C8" },
  { id = "gold_shop", nodeName = "btn_entryGoldShop", label = "金豆商城", iconUri = "official://image/15055", tint = "#FFE49E" },
  { id = "accessory_shop", nodeName = "btn_entryAccessoryShop", label = "配件商店", iconUri = "official://image/11060", tint = "#FFFFFF" },
  { id = "skin_shop", nodeName = "btn_entrySkinShop", label = "战舰商城", iconKey = "icon_goods_skin_02", tint = "#FFD8C6" },
}

hud_layout.STANDARD_RESOLUTIONS = {
  { width = 1280, height = 720, label = "1280x720" },
  { width = 1920, height = 1080, label = "1920x1080" },
  { width = 2560, height = 1440, label = "2560x1440" },
}

hud_layout.ALL_VERIFY_RESOLUTIONS = {
  { width = 1185, height = 889, label = "1185x889" },
  { width = 1280, height = 720, label = "1280x720" },
  { width = 1920, height = 1080, label = "1920x1080" },
  { width = 2560, height = 1440, label = "2560x1440" },
  { width = 2401, height = 1080, label = "2401x1080" },
}

-- 客户端纯数据色板真源（方案 Y：海盗木船暖棕古铜基底 + 高饱和语义功能色 + 深棕粗描边）。
-- 保留既有键名供 broadcast_banner_view 等模块共享，不破坏已有符号契约。
hud_layout.STYLE = {
  BG_SEA_DEEP = "#1F1007",
  BG_PANEL = "#3B2214",
  BG_PANEL_ALPHA = 232,
  BG_CARD = "#4E301D",
  BG_STRIP = "#382012",
  BG_CURRENCY = "#472917",
  BORDER_GOLD = "#F5C451",
  BORDER_WOOD_DARK = "#2B160B",
  BORDER_STEEL = "#7A5236",
  CREAM_HIGHLIGHT = "#FFF6DC",
  TXT_PRIMARY = "#FFF8EB",
  TXT_SECONDARY = "#DFC7AC",
  TXT_DARK = "#2A1509",
  OUTLINE_DARK = "#1F1007",
  NAME_NORMAL = "#FFFFFF",
  NAME_RED = "#FF4242",
  ACCENT_GOLD = "#FFD257",
  ACCENT_BLUE = "#38A3F1",
  ACCENT_CYAN = "#7AE2FF",
  ACCENT_GREEN = "#4CE88A",
  ACCENT_PURPLE = "#9B51E0",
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

---计算当前分辨率下带可读性下限的字体像素大小。
---@param baseSize number
---@param scale number
---@return integer
function hud_layout.scaled_font(baseSize, scale)
  return math.max(hud_layout.FONT_BASE.MIN_PHYSICAL, round_px(baseSize * scale))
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

---计算指定分辨率下的完整主屏 HUD 响应式布局矩形（左上角原点像素坐标系）。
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
  local rewardRows = math.max(1, math.min(6, round_px(opts.rewardRows or LAYOUT_BASE.REWARD_DEFAULT_ROWS)))

  -- 1. 左上赏格前五：正式发布态仅左避返回按钮与下方系统商城，顶部与 5 入口齐平。
  local leftInset = round_px(LAYOUT_BASE.LEFT_RETURN_INSET * scale)
  local top5Width = round_px(LAYOUT_BASE.TOP5_WIDTH * scale)
  local top5Height = round_px(
    (collapsed and hud_layout.TOP5_COLLAPSED_HEIGHT or hud_layout.TOP5_EXPANDED_HEIGHT) * scale
  )
  local top5Rect = make_rect("panel_top5Bounty", leftInset, safeInset, top5Width, top5Height, {
    collapsed = collapsed,
  })

  -- 2. 顶部 5 功能入口栏（水平居中，10104 古铜切角牌匾按原比例零拉伸）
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
      iconUri = spec.iconUri,
      iconKey = spec.iconKey,
      tint = spec.tint,
    })
  end

  -- 3. 右上货币栏、奖励状态面板与奖励提示条：贴顶左避系统警告图标，三者等宽且严格共右轴线。
  local rightWarningInset = round_px(LAYOUT_BASE.RIGHT_WARNING_INSET * scale)
  local rightAxisX = w - rightWarningInset
  local rightColW = round_px(LAYOUT_BASE.RIGHT_COL_W * scale)
  local rightColX = rightAxisX - rightColW
  local currencyH = round_px(LAYOUT_BASE.CURRENCY_H * scale)
  local currencyRect = make_rect("panel_currencyBar", rightColX, safeInset, rightColW, currencyH)

  local rewardGapY = math.max(4, round_px(LAYOUT_BASE.REWARD_GAP_Y * scale))
  local rewardRowH = math.max(18, round_px(LAYOUT_BASE.REWARD_ROW_H * scale))
  local rewardPadY = math.max(4, round_px(LAYOUT_BASE.REWARD_PAD_Y * scale))
  local rewardStatusH = rewardRows * rewardRowH + rewardPadY * 2
  local rewardStatusRect = make_rect(
    "panel_奖励状态", rightColX, currencyRect.bottom + rewardGapY, rightColW, rewardStatusH, {
      rowHeight = rewardRowH,
      padY = rewardPadY,
      gapY = rewardGapY,
    }
  )
  local rewardNoticeH = math.max(26, round_px(LAYOUT_BASE.REWARD_NOTICE_H * scale))
  local rewardNoticeRect = make_rect(
    "panel_奖励提示", rightColX, rewardStatusRect.bottom + rewardGapY, rightColW, rewardNoticeH
  )

  -- 4. 顶部独立走马灯行（在顶部入口正下方，左右避开赏格前五与右上信息列）
  local marqueeGapY = round_px(LAYOUT_BASE.MARQUEE_GAP_Y * scale)
  local marqueeH = round_px(LAYOUT_BASE.MARQUEE_H * scale)
  local marqueeY = topEntriesRect.bottom + marqueeGapY
  local marqueeRect = make_rect("panel_marqueeBar", topEntriesX, marqueeY, topEntriesW, marqueeH)

  -- 5. 左下原生摇杆避让区（视觉由原生摇杆承载，此处只作安全区防碰撞占位）
  local steerSize = round_px(LAYOUT_BASE.STEER_SIZE * scale)
  local steerRect = make_rect(
    "panel_steerControl", safeInset, h - safeInset - steerSize, steerSize, steerSize
  )

  -- 6. 下方中央核心状态与五固定正圆弹位（去巨型底盒，上提避开 map_ver 水印，略偏左为右侧大热区留距）
  local bottomPadX = round_px(LAYOUT_BASE.BOTTOM_PAD_X * scale)
  local bottomPadY = round_px(LAYOUT_BASE.BOTTOM_PAD_Y * scale)
  local slotGap = round_px(LAYOUT_BASE.SLOT_GAP * scale)
  local slotSize = round_px(LAYOUT_BASE.SLOT_SIZE * scale)
  local innerW = slotSize * hud_layout.AMMO_SLOT_COUNT + slotGap * (hud_layout.AMMO_SLOT_COUNT - 1)
  local statusH = round_px(LAYOUT_BASE.STATUS_H * scale)
  local hpH = round_px(LAYOUT_BASE.HP_H * scale)
  local xpH = round_px(LAYOUT_BASE.XP_H * scale)
  local rowGap = round_px(LAYOUT_BASE.ROW_GAP * scale)
  local slotRowGap = round_px(LAYOUT_BASE.SLOT_ROW_GAP * scale)
  local bottomW = innerW + bottomPadX * 2
  local bottomH = bottomPadY * 2 + statusH + rowGap + hpH + rowGap + xpH + slotRowGap + slotSize
  local bottomOffsetY = round_px(LAYOUT_BASE.BOTTOM_OFFSET_Y * scale)
  local bottomX = round_px((w - bottomW) * LAYOUT_BASE.BOTTOM_CENTER_RATIO_X)
  local bottomY = h - safeInset - bottomOffsetY - bottomH
  local bottomCenterRect = make_rect("panel_bottomCenter", bottomX, bottomY, bottomW, bottomH)

  local statusBarRect = make_rect(
    "panel_combatStatus",
    bottomCenterRect.x + bottomPadX,
    bottomCenterRect.y + bottomPadY,
    innerW,
    statusH
  )
  local skillBtnW = round_px(LAYOUT_BASE.SKILL_BTN_W * scale)
  local hpGap = round_px(LAYOUT_BASE.HP_GAP * scale)
  local hpW = innerW - skillBtnW - hpGap
  local hpRect = make_rect(
    "bar_hp",
    bottomCenterRect.x + bottomPadX,
    statusBarRect.bottom + rowGap,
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
  local slotY = xpRect.bottom + slotRowGap
  for slotIndex = 1, #hud_layout.AMMO_SLOT_ORDER do
    local ammoId = hud_layout.AMMO_SLOT_ORDER[slotIndex]
    local sx = bottomCenterRect.x + bottomPadX + (slotIndex - 1) * (slotSize + slotGap)
    ammoSlotRects[slotIndex] = make_rect(
      "btn_ammoSlot_" .. tostring(slotIndex),
      sx,
      slotY,
      slotSize,
      slotSize,
      {
        slotIndex = slotIndex,
        ammoId = ammoId,
        name = hud_layout.AMMO_META[ammoId].name,
        isCircle = true,
      }
    )
  end

  -- 7. 右下右手拇指弧形战斗区（#129 3B 定案：右列下→上 开炮/鱼雷/索敌，左弧 损管/冲刺，撞击为只读徽章）
  local actionPad = round_px(LAYOUT_BASE.ACTION_PAD * scale)
  local cannonSz = round_px(LAYOUT_BASE.CANNON_SIZE * scale)
  local torpSz = round_px(LAYOUT_BASE.TORPEDO_SIZE * scale)
  local aimSz = round_px(LAYOUT_BASE.AUTO_AIM_SIZE * scale)
  local sideSz = round_px(LAYOUT_BASE.SIDE_SKILL_SIZE * scale)
  local torpGapY = round_px(LAYOUT_BASE.TORPEDO_GAP_Y * scale)
  local aimGapY = round_px(LAYOUT_BASE.AUTO_AIM_GAP_Y * scale)
  local sprintGapX = round_px(LAYOUT_BASE.SPRINT_GAP_X * scale)
  local sprintLift = round_px(LAYOUT_BASE.SPRINT_BOTTOM_LIFT * scale)
  local repairGapX = round_px(LAYOUT_BASE.REPAIR_GAP_X * scale)
  local repairGapY = round_px(LAYOUT_BASE.REPAIR_GAP_Y * scale)
  local ramW = round_px(LAYOUT_BASE.RAM_W * scale)
  local ramH = round_px(LAYOUT_BASE.RAM_H * scale)
  local ramGapY = round_px(LAYOUT_BASE.RAM_GAP_Y * scale)

  local rightInner = w - safeInset - round_px(LAYOUT_BASE.ACTION_RIGHT_MARGIN * scale)
  local bottomInner = h - safeInset - round_px(LAYOUT_BASE.ACTION_BOTTOM_MARGIN * scale)

  local fireCannonRect = make_rect(
    "btn_fireCannon", rightInner - cannonSz, bottomInner - cannonSz, cannonSz, cannonSz, { isCircle = true }
  )
  local fireTorpedoRect = make_rect(
    "btn_fireTorpedo",
    fireCannonRect.centerX - torpSz * 0.5,
    fireCannonRect.y - torpGapY - torpSz,
    torpSz,
    torpSz,
    { isCircle = true }
  )
  local autoAimToggleRect = make_rect(
    "btn_autoAimToggle",
    fireTorpedoRect.centerX - aimSz * 0.5,
    fireTorpedoRect.y - aimGapY - aimSz,
    aimSz,
    aimSz,
    { isCircle = true }
  )
  local sprintRect = make_rect(
    "btn_sprint",
    fireCannonRect.x - sprintGapX - sideSz,
    bottomInner - sprintLift - sideSz,
    sideSz,
    sideSz,
    { isCircle = true }
  )
  local damageControlRect = make_rect(
    "btn_damageControl",
    fireCannonRect.x - repairGapX - sideSz,
    sprintRect.y - repairGapY - sideSz,
    sideSz,
    sideSz,
    { isCircle = true }
  )
  local ramStatusRect = make_rect(
    "panel_ramStatus",
    damageControlRect.centerX - ramW * 0.5,
    damageControlRect.y - ramGapY - ramH,
    ramW,
    ramH
  )

  local clusterLeft = math.min(sprintRect.x, damageControlRect.x, ramStatusRect.x) - actionPad
  local clusterTop = math.min(autoAimToggleRect.y, ramStatusRect.y) - actionPad
  local clusterRight = math.max(fireCannonRect.right, fireTorpedoRect.right, autoAimToggleRect.right) + actionPad
  local clusterBottom = math.max(fireCannonRect.bottom, sprintRect.bottom) + actionPad
  local actionClusterRect = make_rect(
    "panel_actionCluster",
    clusterLeft,
    clusterTop,
    clusterRight - clusterLeft,
    clusterBottom - clusterTop
  )

  -- 8. 拖瞄取消区（独立置于动作簇左上方开阔区，向上拖入取消绝不压住鱼雷或索敌）
  local cancelW = round_px(LAYOUT_BASE.CANCEL_W * scale)
  local cancelH = round_px(LAYOUT_BASE.CANCEL_H * scale)
  local cancelX = actionClusterRect.x - round_px(LAYOUT_BASE.CANCEL_GAP_X * scale) - cancelW
  local cancelY = autoAimToggleRect.centerY + round_px(LAYOUT_BASE.CANCEL_OFFSET_Y * scale) - cancelH * 0.5
  local cancelAimRect = make_rect("btn_取消瞄准", cancelX, cancelY, cancelW, cancelH)

  return {
    screen = {
      width = w,
      height = h,
      scale = scale,
      safeInset = safeInset,
      rightAxisX = rightAxisX,
    },
    topLevel = {
      top5Bounty = top5Rect,
      topEntries = topEntriesRect,
      currencyBar = currencyRect,
      rewardStatus = rewardStatusRect,
      rewardNotice = rewardNoticeRect,
      marqueeBar = marqueeRect,
      steerControl = steerRect,
      bottomCenter = bottomCenterRect,
      actionCluster = actionClusterRect,
      cancelAim = cancelAimRect,
    },
    entries = entryRects,
    ammoSlots = ammoSlotRects,
    bottomBars = {
      statusBar = statusBarRect,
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
      cancelAim = cancelAimRect,
    },
    circleControls = {
      fireCannonRect,
      fireTorpedoRect,
      autoAimToggleRect,
      damageControlRect,
      sprintRect,
      ammoSlotRects[1],
      ammoSlotRects[2],
      ammoSlotRects[3],
      ammoSlotRects[4],
      ammoSlotRects[5],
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

---计算矩形与原生素材宽高比的相对偏差（例如 0.05 表示 5%）。
---@param rect table
---@param nativeWidth number
---@param nativeHeight number
---@return number
function hud_layout.aspect_ratio_deviation(rect, nativeWidth, nativeHeight)
  local actual = rect.width / math.max(1, rect.height)
  local expected = nativeWidth / math.max(1, nativeHeight)
  return math.abs(actual - expected) / expected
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

---校验整屏主 HUD 布局的屏幕边界、父子包含、零重叠、正圆与右侧共轴不变式。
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
    layout.topLevel.rewardStatus,
    layout.topLevel.rewardNotice,
    layout.topLevel.marqueeBar,
    layout.topLevel.steerControl,
    layout.topLevel.bottomCenter,
    layout.topLevel.actionCluster,
    layout.topLevel.cancelAim,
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
    layout.bottomBars.statusBar,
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

  -- 圆形控件强制严格正圆（width == height）
  for _, circle in ipairs(layout.circleControls or {}) do
    if circle.width ~= circle.height then
      violations[#violations + 1] = string.format(
        "圆形控件非正圆: %s (%dx%d)", tostring(circle.name), circle.width, circle.height
      )
    end
  end

  -- 右侧货币条、奖励状态、奖励提示右边缘对齐误差 <= 1px
  local rightAnchor = layout.topLevel.currencyBar.right
  for _, rightNode in ipairs({ layout.topLevel.rewardStatus, layout.topLevel.rewardNotice }) do
    if math.abs(rightNode.right - rightAnchor) > 1 then
      violations[#violations + 1] = string.format(
        "右侧未共轴: %s right=%d != currencyBar right=%d",
        tostring(rightNode.name), rightNode.right, rightAnchor
      )
    end
  end

  return #violations == 0, violations
end

return hud_layout
