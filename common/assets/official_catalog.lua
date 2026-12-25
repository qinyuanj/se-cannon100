-- SE 官方表现选配与待补美术缺口清单（纯 Lua，零引擎依赖；不写入宿主回同步的 data/ 目录）。
-- 不变式：严禁按显示名猜拼 official:// URI，两代编号（data/OfficialAsset.lua 与 .teamai CSV）不混用；
-- 缺口条目 assetUri 恒为 nil 并显式标明最晚交付里程碑（最晚 M3 前）；全部查询接口返回独立深拷贝。
local official_catalog = {
  CATALOG_VERSION = "2026-12-25.v1",
}

official_catalog.CATEGORIES = {
  SCENE_PROP = "scene_prop",
  COMBAT_VFX = "combat_vfx",
  COMBAT_SFX = "combat_sfx",
  UI_ICON_SKILL = "ui_icon_skill",
  UI_ICON_ACCESSORY = "ui_icon_accessory",
  UI_ICON_GOODS = "ui_icon_goods",
  UI_ICON_LEADERBOARD_TITLE = "ui_icon_leaderboard_title",
  UI_ICON_ACTIVITY = "ui_icon_activity",
}

official_catalog.ORDERED_CATEGORIES = {
  official_catalog.CATEGORIES.SCENE_PROP,
  official_catalog.CATEGORIES.COMBAT_VFX,
  official_catalog.CATEGORIES.COMBAT_SFX,
  official_catalog.CATEGORIES.UI_ICON_SKILL,
  official_catalog.CATEGORIES.UI_ICON_ACCESSORY,
  official_catalog.CATEGORIES.UI_ICON_GOODS,
  official_catalog.CATEGORIES.UI_ICON_LEADERBOARD_TITLE,
  official_catalog.CATEGORIES.UI_ICON_ACTIVITY,
}

official_catalog.ASSET_TYPES = {
  MESH = "mesh",
  EFFECT = "effect",
  AUDIO = "audio",
  IMAGE = "image",
  PRESET = "preset",
}

official_catalog.STATUSES = {
  SELECTED = "selected",
  GAP = "gap",
}

official_catalog.SOURCES = {
  OFFICIAL_ASSET_LUA = "official_asset_lua",
  OFFICIAL_ASSET_LUA_DUP_COMMENT = "official_asset_lua_dup_comment",
  ASSET_DOCSET_PRESET = "asset_docset_preset",
  PENDING_ART_GAP = "pending_art_gap",
}

official_catalog.MILESTONES = {
  M1 = "M1",
  M2 = "M2",
  M3 = "M3",
}

local C = official_catalog.CATEGORIES
local T = official_catalog.ASSET_TYPES
local S = official_catalog.STATUSES
local SRC = official_catalog.SOURCES
local M = official_catalog.MILESTONES

local VALID_CATEGORIES = {}
for _, category in ipairs(official_catalog.ORDERED_CATEGORIES) do
  VALID_CATEGORIES[category] = true
end

local VALID_ASSET_TYPES = {
  mesh = true,
  effect = true,
  audio = true,
  image = true,
  preset = true,
}

local VALID_SELECTED_SOURCES = {
  official_asset_lua = true,
  official_asset_lua_dup_comment = true,
  asset_docset_preset = true,
}

local MILESTONE_ORDER = {
  M1 = 1,
  M2 = 2,
  M3 = 3,
}

local function is_non_empty_string(value)
  return type(value) == "string" and #value > 0
end

local function deep_copy(value)
  if type(value) ~= "table" then
    return value
  end
  local copy = {}
  for k, v in pairs(value) do
    copy[deep_copy(k)] = deep_copy(v)
  end
  return copy
end

local function is_valid_official_uri(uri, expectedType)
  if not is_non_empty_string(uri) then
    return false
  end
  local schemeType, numericId = uri:match("^official://([%a]+)/([0-9]+)$")
  if not schemeType or not numericId or not VALID_ASSET_TYPES[schemeType] then
    return false
  end
  if expectedType ~= nil and schemeType ~= expectedType then
    return false
  end
  return true
end

local function selected_entry(spec)
  return {
    key = spec.key,
    category = spec.category,
    displayName = spec.displayName,
    status = S.SELECTED,
    assetType = spec.assetType,
    assetUri = spec.assetUri,
    officialName = spec.officialName,
    source = spec.source or SRC.OFFICIAL_ASSET_LUA,
    csvRef = spec.csvRef,
    candidates = spec.candidates,
    tierBadge = spec.tierBadge,
    notes = spec.notes,
  }
end

local function gap_entry(spec)
  return {
    key = spec.key,
    category = spec.category,
    displayName = spec.displayName,
    status = S.GAP,
    assetType = spec.assetType or T.IMAGE,
    assetUri = nil,
    source = SRC.PENDING_ART_GAP,
    gapReason = spec.gapReason,
    latestMilestone = spec.latestMilestone,
    temporaryFallbackUri = spec.temporaryFallbackUri,
    productionPath = spec.productionPath or "custom_2d_art_upload",
    notes = spec.notes,
  }
end

local ENTRIES = {
  -- =====================================================================
  -- 1. 场景功能物件（3 项）
  -- =====================================================================
  selected_entry({
    key = "scene_island_chest",
    category = C.SCENE_PROP,
    displayName = "海岛宝箱",
    assetType = T.MESH,
    assetUri = "official://mesh/56715",
    officialName = "藏宝宝箱",
    csvRef = { file = "model.csv", id = "56715", name = "藏宝宝箱" },
    candidates = { "official://preset/101772", "official://preset/101773", "official://effect/158" },
    notes = "5 座宝箱岛各放独立单位不入静态合批，确保独立寻址与命中判定；备选 preset 101772/101773，光效可选 official://effect/158。",
  }),
  selected_entry({
    key = "scene_drift_bottle",
    category = C.SCENE_PROP,
    displayName = "漂流瓶",
    assetType = T.MESH,
    assetUri = "official://mesh/55502",
    officialName = "s10_星云漂流瓶",
    csvRef = { file = "worldunit.csv", id = "1504256", name = "星云漂流瓶" },
    candidates = { "official://preset/1504256", "official://mesh/55887" },
    notes = "全海域动态刷新（上限 50、每 5 秒 1 只），按刷新批次独立寻址并关闭刚体阻挡；摆放需按舰船尺度统一缩放。",
  }),
  selected_entry({
    key = "scene_harbor_forcefield_gate",
    category = C.SCENE_PROP,
    displayName = "避风港透明力场门",
    assetType = T.MESH,
    assetUri = "official://mesh/50258",
    officialName = "s10_电墙小",
    csvRef = { file = "model.csv", id = "50258", name = "s10_电墙小" },
    candidates = {
      "official://mesh/54479",
      "official://mesh/54193",
      "official://mesh/54192",
      "official://effect/4174",
      "official://effect/286",
    },
    notes = "外观核实为浅青色半透明竖直水墙与焦散光影；4 港 16 道门独立命名寻址，表现件关船体碰撞，服务端按门线全高度拦截炮弹与鱼雷。",
  }),

  -- =====================================================================
  -- 2. 核心战斗特效（8 项）
  -- =====================================================================
  selected_entry({
    key = "vfx_muzzle_flash",
    category = C.COMBAT_VFX,
    displayName = "炮口火光",
    assetType = T.EFFECT,
    assetUri = "official://effect/2273",
    officialName = "火光闪现",
    csvRef = { file = "effectunit.csv", id = "2273", name = "火光闪现" },
    candidates = { "official://effect/2612", "official://effect/3985" },
    notes = "挂接于齐射炮口节点，开炮瞬间单次触发。",
  }),
  selected_entry({
    key = "vfx_hit_explosion",
    category = C.COMBAT_VFX,
    displayName = "命中爆炸",
    assetType = T.EFFECT,
    assetUri = "official://effect/1288",
    officialName = "爆炸-烈焰",
    csvRef = { file = "effectunit.csv", id = "1288", name = "爆炸-烈焰" },
    candidates = { "official://effect/1405", "official://effect/2270" },
    notes = "炮弹/鱼雷命中舰体或宝箱触发，爆破弹可按爆炸半径缩放。",
  }),
  selected_entry({
    key = "vfx_water_splash",
    category = C.COMBAT_VFX,
    displayName = "水花溅射",
    assetType = T.EFFECT,
    assetUri = "official://effect/2638",
    officialName = "水花-炸开",
    csvRef = { file = "effectunit.csv", id = "2638", name = "水花-炸开" },
    candidates = { "official://effect/498", "official://effect/3402" },
    notes = "炮弹落水未命中舰体或船体击沉水花溅射表现。",
  }),
  selected_entry({
    key = "vfx_torpedo_trail",
    category = C.COMBAT_VFX,
    displayName = "鱼雷尾迹",
    assetType = T.EFFECT,
    assetUri = "official://effect/500",
    officialName = "拖尾-小水滴",
    csvRef = { file = "effectunit.csv", id = "500", name = "拖尾-小水滴" },
    candidates = { "official://effect/2508", "official://effect/2291" },
    notes = "挂接于水下直线前进鱼雷尾部，沿航迹持续释放水泡尾迹。",
  }),
  selected_entry({
    key = "vfx_ship_wake",
    category = C.COMBAT_VFX,
    displayName = "船体航迹",
    assetType = T.EFFECT,
    assetUri = "official://effect/2246",
    officialName = "水面波动-小",
    csvRef = { file = "effectunit.csv", id = "2246", name = "水面波动-小" },
    candidates = { "official://effect/3556", "official://effect/2171" },
    notes = "挂接于船尾水线原点，随航速变化控制显隐或缩放。",
  }),
  selected_entry({
    key = "vfx_damage_control_heal",
    category = C.COMBAT_VFX,
    displayName = "损管恢复",
    assetType = T.EFFECT,
    assetUri = "official://effect/2220",
    officialName = "治愈光环",
    csvRef = { file = "effectunit.csv", id = "2220", name = "治愈光环" },
    candidates = { "official://effect/2400", "official://effect/3292" },
    notes = "释放损坏管制清负面并持续 10 次回血期间环绕船体显示。",
  }),
  selected_entry({
    key = "vfx_shield",
    category = C.COMBAT_VFX,
    displayName = "护盾",
    assetType = T.EFFECT,
    assetUri = "official://effect/3290",
    officialName = "护盾",
    csvRef = { file = "effectunit.csv", id = "3290", name = "护盾" },
    candidates = { "official://effect/713", "official://effect/4645" },
    notes = "复活 5 秒护盾与漂流瓶 10 秒无敌盾共用，按十杀倍率同步缩放。",
  }),
  selected_entry({
    key = "vfx_burn_dot",
    category = C.COMBAT_VFX,
    displayName = "点燃持续效果",
    assetType = T.EFFECT,
    assetUri = "official://effect/786",
    officialName = "火焰1",
    csvRef = { file = "effectunit.csv", id = "786", name = "火焰1" },
    candidates = { "official://effect/2433", "official://effect/2578" },
    notes = "燃烧弹叠层点燃期间挂接于甲板中心，损管清除或到期立即关闭。",
  }),

  -- =====================================================================
  -- 3. 核心战斗与界面音效（5 项）
  -- =====================================================================
  selected_entry({
    key = "sfx_cannon_fire",
    category = C.COMBAT_SFX,
    displayName = "开炮音效",
    assetType = T.AUDIO,
    assetUri = "official://audio/7601",
    officialName = "榴弹炮射击音效",
    csvRef = { file = "audio.csv", id = "7601", name = "榴弹炮射击音效" },
    candidates = { "official://audio/5128", "official://audio/7602" },
    notes = "单轮齐射播放一次主炮声，避免 18 门炮同刻叠音爆音。",
  }),
  selected_entry({
    key = "sfx_cannon_hit",
    category = C.COMBAT_SFX,
    displayName = "命中音效",
    assetType = T.AUDIO,
    assetUri = "official://audio/4881",
    officialName = "爆炸",
    csvRef = { file = "audio.csv", id = "4881", name = "爆炸" },
    candidates = { "official://audio/10740", "official://audio/4879" },
    notes = "炮弹或鱼雷命中战舰/宝箱的反馈音效。",
  }),
  selected_entry({
    key = "sfx_ship_sink",
    category = C.COMBAT_SFX,
    displayName = "击沉音效",
    assetType = T.AUDIO,
    assetUri = "official://audio/5111",
    officialName = "淘汰别人",
    csvRef = { file = "audio.csv", id = "5111", name = "淘汰别人" },
    candidates = { "official://audio/5331", "official://audio/10734" },
    notes = "击沉对手反馈，可叠加落水声 official://audio/10734。",
  }),
  selected_entry({
    key = "sfx_level_up",
    category = C.COMBAT_SFX,
    displayName = "升级音效",
    assetType = T.AUDIO,
    assetUri = "official://audio/4236",
    officialName = "提升等级UI",
    csvRef = { file = "audio.csv", id = "4236", name = "提升等级UI" },
    candidates = { "official://audio/5150" },
    notes = "玩家等级提升或舰体升阶时播放。",
  }),
  selected_entry({
    key = "sfx_shop_purchase",
    category = C.COMBAT_SFX,
    displayName = "购买音效",
    assetType = T.AUDIO,
    assetUri = "official://audio/3814",
    officialName = "收到金币",
    csvRef = { file = "audio.csv", id = "3814", name = "收到金币" },
    candidates = { "official://audio/5061", "official://audio/12200" },
    notes = "配件商店、战舰商城与金豆商城确认到账后播放。",
  }),

  -- =====================================================================
  -- 4. 2D UI 图标：32 项技能（1～32）
  -- =====================================================================
  selected_entry({
    key = "icon_skill_01",
    category = C.UI_ICON_SKILL,
    displayName = "无畏撞击",
    assetType = T.IMAGE,
    assetUri = "official://image/14180",
    officialName = "蓄力冲撞",
    csvRef = { file = "image.csv", id = "14180", name = "蓄力冲撞" },
  }),
  selected_entry({
    key = "icon_skill_02",
    category = C.UI_ICON_SKILL,
    displayName = "鱼雷加速 I",
    assetType = T.IMAGE,
    assetUri = "official://image/14198",
    officialName = "咸鱼强化",
    csvRef = { file = "image.csv", id = "14198", name = "咸鱼强化" },
    tierBadge = "I",
  }),
  selected_entry({
    key = "icon_skill_03",
    category = C.UI_ICON_SKILL,
    displayName = "鱼雷加速 II",
    assetType = T.IMAGE,
    assetUri = "official://image/14198",
    officialName = "咸鱼强化",
    csvRef = { file = "image.csv", id = "14198", name = "咸鱼强化" },
    tierBadge = "II",
  }),
  selected_entry({
    key = "icon_skill_04",
    category = C.UI_ICON_SKILL,
    displayName = "鱼雷加速 III",
    assetType = T.IMAGE,
    assetUri = "official://image/14198",
    officialName = "咸鱼强化",
    csvRef = { file = "image.csv", id = "14198", name = "咸鱼强化" },
    tierBadge = "III",
  }),
  selected_entry({
    key = "icon_skill_05",
    category = C.UI_ICON_SKILL,
    displayName = "鱼雷加速 IV",
    assetType = T.IMAGE,
    assetUri = "official://image/14198",
    officialName = "咸鱼强化",
    csvRef = { file = "image.csv", id = "14198", name = "咸鱼强化" },
    tierBadge = "IV",
  }),
  selected_entry({
    key = "icon_skill_06",
    category = C.UI_ICON_SKILL,
    displayName = "鱼雷填装 I",
    assetType = T.IMAGE,
    assetUri = "official://image/14199",
    officialName = "回溯强化",
    csvRef = { file = "image.csv", id = "14199", name = "回溯强化" },
    tierBadge = "I",
  }),
  selected_entry({
    key = "icon_skill_07",
    category = C.UI_ICON_SKILL,
    displayName = "鱼雷填装 II",
    assetType = T.IMAGE,
    assetUri = "official://image/14199",
    officialName = "回溯强化",
    csvRef = { file = "image.csv", id = "14199", name = "回溯强化" },
    tierBadge = "II",
  }),
  selected_entry({
    key = "icon_skill_08",
    category = C.UI_ICON_SKILL,
    displayName = "鱼雷填装 III",
    assetType = T.IMAGE,
    assetUri = "official://image/14199",
    officialName = "回溯强化",
    csvRef = { file = "image.csv", id = "14199", name = "回溯强化" },
    tierBadge = "III",
  }),
  selected_entry({
    key = "icon_skill_09",
    category = C.UI_ICON_SKILL,
    displayName = "鱼雷填装 IV",
    assetType = T.IMAGE,
    assetUri = "official://image/14199",
    officialName = "回溯强化",
    csvRef = { file = "image.csv", id = "14199", name = "回溯强化" },
    tierBadge = "IV",
  }),
  selected_entry({
    key = "icon_skill_10",
    category = C.UI_ICON_SKILL,
    displayName = "损坏管制",
    assetType = T.IMAGE,
    assetUri = "official://image/14118",
    officialName = "维修",
    csvRef = { file = "image.csv", id = "14118", name = "维修" },
  }),
  selected_entry({
    key = "icon_skill_11",
    category = C.UI_ICON_SKILL,
    displayName = "损管强化 I",
    assetType = T.IMAGE,
    assetUri = "official://image/14141",
    officialName = "生命值增加",
    csvRef = { file = "image.csv", id = "14141", name = "生命值增加" },
    tierBadge = "I",
  }),
  selected_entry({
    key = "icon_skill_12",
    category = C.UI_ICON_SKILL,
    displayName = "损管强化 II",
    assetType = T.IMAGE,
    assetUri = "official://image/14141",
    officialName = "生命值增加",
    csvRef = { file = "image.csv", id = "14141", name = "生命值增加" },
    tierBadge = "II",
  }),
  selected_entry({
    key = "icon_skill_13",
    category = C.UI_ICON_SKILL,
    displayName = "损管强化 III",
    assetType = T.IMAGE,
    assetUri = "official://image/14141",
    officialName = "生命值增加",
    csvRef = { file = "image.csv", id = "14141", name = "生命值增加" },
    tierBadge = "III",
  }),
  selected_entry({
    key = "icon_skill_14",
    category = C.UI_ICON_SKILL,
    displayName = "损管强化 IV",
    assetType = T.IMAGE,
    assetUri = "official://image/14141",
    officialName = "生命值增加",
    csvRef = { file = "image.csv", id = "14141", name = "生命值增加" },
    tierBadge = "IV",
  }),
  selected_entry({
    key = "icon_skill_15",
    category = C.UI_ICON_SKILL,
    displayName = "损管特训 I",
    assetType = T.IMAGE,
    assetUri = "official://image/14005",
    officialName = "扳手提升",
    csvRef = { file = "image.csv", id = "14005", name = "扳手提升" },
    tierBadge = "I",
  }),
  selected_entry({
    key = "icon_skill_16",
    category = C.UI_ICON_SKILL,
    displayName = "损管特训 II",
    assetType = T.IMAGE,
    assetUri = "official://image/14005",
    officialName = "扳手提升",
    csvRef = { file = "image.csv", id = "14005", name = "扳手提升" },
    tierBadge = "II",
  }),
  selected_entry({
    key = "icon_skill_17",
    category = C.UI_ICON_SKILL,
    displayName = "损管特训 III",
    assetType = T.IMAGE,
    assetUri = "official://image/14005",
    officialName = "扳手提升",
    csvRef = { file = "image.csv", id = "14005", name = "扳手提升" },
    tierBadge = "III",
  }),
  selected_entry({
    key = "icon_skill_18",
    category = C.UI_ICON_SKILL,
    displayName = "损管特训 IV",
    assetType = T.IMAGE,
    assetUri = "official://image/14005",
    officialName = "扳手提升",
    csvRef = { file = "image.csv", id = "14005", name = "扳手提升" },
    tierBadge = "IV",
  }),
  selected_entry({
    key = "icon_skill_19",
    category = C.UI_ICON_SKILL,
    displayName = "炮弹填装 I",
    assetType = T.IMAGE,
    assetUri = "official://image/14084",
    officialName = "换弹加快",
    csvRef = { file = "image.csv", id = "14084", name = "换弹加快" },
    tierBadge = "I",
  }),
  selected_entry({
    key = "icon_skill_20",
    category = C.UI_ICON_SKILL,
    displayName = "炮弹填装 II",
    assetType = T.IMAGE,
    assetUri = "official://image/14084",
    officialName = "换弹加快",
    csvRef = { file = "image.csv", id = "14084", name = "换弹加快" },
    tierBadge = "II",
  }),
  selected_entry({
    key = "icon_skill_21",
    category = C.UI_ICON_SKILL,
    displayName = "炮弹填装 III",
    assetType = T.IMAGE,
    assetUri = "official://image/14084",
    officialName = "换弹加快",
    csvRef = { file = "image.csv", id = "14084", name = "换弹加快" },
    tierBadge = "III",
  }),
  selected_entry({
    key = "icon_skill_22",
    category = C.UI_ICON_SKILL,
    displayName = "炮弹填装 IV",
    assetType = T.IMAGE,
    assetUri = "official://image/14084",
    officialName = "换弹加快",
    csvRef = { file = "image.csv", id = "14084", name = "换弹加快" },
    tierBadge = "IV",
  }),
  selected_entry({
    key = "icon_skill_23",
    category = C.UI_ICON_SKILL,
    displayName = "舰体强化 I",
    assetType = T.IMAGE,
    assetUri = "official://image/14132",
    officialName = "防御提升",
    csvRef = { file = "image.csv", id = "14132", name = "防御提升" },
    tierBadge = "I",
  }),
  selected_entry({
    key = "icon_skill_24",
    category = C.UI_ICON_SKILL,
    displayName = "舰体强化 II",
    assetType = T.IMAGE,
    assetUri = "official://image/14132",
    officialName = "防御提升",
    csvRef = { file = "image.csv", id = "14132", name = "防御提升" },
    tierBadge = "II",
  }),
  selected_entry({
    key = "icon_skill_25",
    category = C.UI_ICON_SKILL,
    displayName = "舰体强化 III",
    assetType = T.IMAGE,
    assetUri = "official://image/14132",
    officialName = "防御提升",
    csvRef = { file = "image.csv", id = "14132", name = "防御提升" },
    tierBadge = "III",
  }),
  selected_entry({
    key = "icon_skill_26",
    category = C.UI_ICON_SKILL,
    displayName = "舰体强化 IV",
    assetType = T.IMAGE,
    assetUri = "official://image/14132",
    officialName = "防御提升",
    csvRef = { file = "image.csv", id = "14132", name = "防御提升" },
    tierBadge = "IV",
  }),
  selected_entry({
    key = "icon_skill_27",
    category = C.UI_ICON_SKILL,
    displayName = "双桅帆船",
    assetType = T.IMAGE,
    assetUri = "official://image/12007",
    officialName = "下船",
    csvRef = { file = "image.csv", id = "12007", name = "下船" },
    notes = "image.csv 核实外观为双桅木帆船侧影，精准匹配 2 阶升阶。",
  }),
  gap_entry({
    key = "icon_skill_28",
    category = C.UI_ICON_SKILL,
    displayName = "双层甲板",
    gapReason = "官方图片库缺少 3 阶双层甲板专属战舰升阶图标，建议由已迁入战舰Lv3 截图或定制 2D 图标补齐。",
    latestMilestone = M.M2,
    temporaryFallbackUri = "official://image/12007",
  }),
  gap_entry({
    key = "icon_skill_29",
    category = C.UI_ICON_SKILL,
    displayName = "三桅帆船",
    gapReason = "官方图片库缺少 4 阶三桅帆船专属升阶图标，建议由已迁入战舰Lv4 截图或定制 2D 图标补齐。",
    latestMilestone = M.M2,
    temporaryFallbackUri = "official://image/12007",
  }),
  gap_entry({
    key = "icon_skill_30",
    category = C.UI_ICON_SKILL,
    displayName = "双管鱼雷",
    gapReason = "官方图片库缺少 5 阶双管鱼雷专属图标，开发期暂用双联装火箭筒剪影占位。",
    latestMilestone = M.M2,
    temporaryFallbackUri = "official://image/14116",
  }),
  gap_entry({
    key = "icon_skill_31",
    category = C.UI_ICON_SKILL,
    displayName = "四桅帆船",
    gapReason = "官方图片库缺少 6 阶四桅帆船专属升阶图标，建议由已迁入战舰Lv6 截图或定制 2D 图标补齐。",
    latestMilestone = M.M2,
    temporaryFallbackUri = "official://image/12007",
  }),
  gap_entry({
    key = "icon_skill_32",
    category = C.UI_ICON_SKILL,
    displayName = "三层甲板",
    gapReason = "官方图片库缺少 7 阶三层甲板专属升阶图标，建议由已迁入战舰Lv7 截图或定制 2D 图标补齐。",
    latestMilestone = M.M2,
    temporaryFallbackUri = "official://image/12007",
  }),

  -- =====================================================================
  -- 5. 2D UI 图标：28 件配件（1～28）
  -- =====================================================================
  selected_entry({
    key = "icon_accessory_01",
    category = C.UI_ICON_ACCESSORY,
    displayName = "霰弹",
    assetType = T.IMAGE,
    assetUri = "official://image/14159",
    officialName = "霰弹枪",
    csvRef = { file = "image.csv", id = "14159", name = "霰弹枪" },
  }),
  selected_entry({
    key = "icon_accessory_02",
    category = C.UI_ICON_ACCESSORY,
    displayName = "实心弹",
    assetType = T.IMAGE,
    assetUri = "official://image/14155",
    officialName = "飞弹",
    source = SRC.OFFICIAL_ASSET_LUA_DUP_COMMENT,
    csvRef = { file = "image.csv", id = "14155", name = "飞弹" },
  }),
  gap_entry({
    key = "icon_accessory_03",
    category = C.UI_ICON_ACCESSORY,
    displayName = "链弹",
    gapReason = "官方图片库缺少海战双球铁链弹专属图标（12002 外观为手铐断链），须最晚 M2 前补齐。",
    latestMilestone = M.M2,
    temporaryFallbackUri = "official://image/12002",
  }),
  selected_entry({
    key = "icon_accessory_04",
    category = C.UI_ICON_ACCESSORY,
    displayName = "爆破弹",
    assetType = T.IMAGE,
    assetUri = "official://image/14185",
    officialName = "炸弹",
    source = SRC.OFFICIAL_ASSET_LUA_DUP_COMMENT,
    csvRef = { file = "image.csv", id = "14185", name = "炸弹" },
  }),
  selected_entry({
    key = "icon_accessory_05",
    category = C.UI_ICON_ACCESSORY,
    displayName = "燃烧弹",
    assetType = T.IMAGE,
    assetUri = "official://image/14181",
    officialName = "引爆",
    source = SRC.OFFICIAL_ASSET_LUA_DUP_COMMENT,
    csvRef = { file = "image.csv", id = "14181", name = "引爆" },
  }),
  gap_entry({
    key = "icon_accessory_06",
    category = C.UI_ICON_ACCESSORY,
    displayName = "主桅横帆",
    gapReason = "官方图片库未收录独立船帆 2D 图标，须最晚 M2 前补齐 4 档帆形区分图标。",
    latestMilestone = M.M2,
    temporaryFallbackUri = "official://image/12007",
  }),
  gap_entry({
    key = "icon_accessory_07",
    category = C.UI_ICON_ACCESSORY,
    displayName = "前桅横帆",
    gapReason = "官方图片库未收录独立船帆 2D 图标，须最晚 M2 前补齐 4 档帆形区分图标。",
    latestMilestone = M.M2,
    temporaryFallbackUri = "official://image/12007",
  }),
  gap_entry({
    key = "icon_accessory_08",
    category = C.UI_ICON_ACCESSORY,
    displayName = "后桅三角帆",
    gapReason = "官方图片库未收录独立船帆 2D 图标，须最晚 M2 前补齐 4 档帆形区分图标。",
    latestMilestone = M.M2,
    temporaryFallbackUri = "official://image/12007",
  }),
  gap_entry({
    key = "icon_accessory_09",
    category = C.UI_ICON_ACCESSORY,
    displayName = "次桅横帆",
    gapReason = "官方图片库未收录独立船帆 2D 图标，须最晚 M2 前补齐 4 档帆形区分图标。",
    latestMilestone = M.M2,
    temporaryFallbackUri = "official://image/12007",
  }),
  selected_entry({
    key = "icon_accessory_10",
    category = C.UI_ICON_ACCESSORY,
    displayName = "橡木装甲",
    assetType = T.IMAGE,
    assetUri = "official://image/14151",
    officialName = "防御者",
    csvRef = { file = "image.csv", id = "14151", name = "防御者" },
  }),
  selected_entry({
    key = "icon_accessory_11",
    category = C.UI_ICON_ACCESSORY,
    displayName = "熟铁装甲",
    assetType = T.IMAGE,
    assetUri = "official://image/15095",
    officialName = "皮糙肉厚",
    csvRef = { file = "image.csv", id = "15095", name = "皮糙肉厚" },
  }),
  selected_entry({
    key = "icon_accessory_12",
    category = C.UI_ICON_ACCESSORY,
    displayName = "钢质装甲",
    assetType = T.IMAGE,
    assetUri = "official://image/15476",
    officialName = "危险荆棘",
    csvRef = { file = "image.csv", id = "15476", name = "危险荆棘" },
  }),
  selected_entry({
    key = "icon_accessory_13",
    category = C.UI_ICON_ACCESSORY,
    displayName = "合金装甲",
    assetType = T.IMAGE,
    assetUri = "official://image/15820",
    officialName = "自适应装甲",
    csvRef = { file = "image.csv", id = "15820", name = "自适应装甲" },
  }),
  selected_entry({
    key = "icon_accessory_14",
    category = C.UI_ICON_ACCESSORY,
    displayName = "6磅炮",
    assetType = T.IMAGE,
    assetUri = "official://image/14009",
    officialName = "望远镜",
    source = SRC.OFFICIAL_ASSET_LUA_DUP_COMMENT,
    csvRef = { file = "image.csv", id = "14009", name = "望远镜" },
    notes = "image.csv 核实 14009 实际外观为大口径喇叭炮口卡通火炮。",
  }),
  gap_entry({
    key = "icon_accessory_15",
    category = C.UI_ICON_ACCESSORY,
    displayName = "12磅炮",
    gapReason = "官方图片库缺少 6 档口径递进火炮 2D 图标，须最晚 M2 前补齐。",
    latestMilestone = M.M2,
    temporaryFallbackUri = "official://image/14009",
  }),
  gap_entry({
    key = "icon_accessory_16",
    category = C.UI_ICON_ACCESSORY,
    displayName = "18磅炮",
    gapReason = "官方图片库缺少 6 档口径递进火炮 2D 图标，须最晚 M2 前补齐。",
    latestMilestone = M.M2,
    temporaryFallbackUri = "official://image/14009",
  }),
  gap_entry({
    key = "icon_accessory_17",
    category = C.UI_ICON_ACCESSORY,
    displayName = "24磅炮",
    gapReason = "官方图片库缺少 6 档口径递进火炮 2D 图标，须最晚 M2 前补齐。",
    latestMilestone = M.M2,
    temporaryFallbackUri = "official://image/14009",
  }),
  gap_entry({
    key = "icon_accessory_18",
    category = C.UI_ICON_ACCESSORY,
    displayName = "32磅炮",
    gapReason = "官方图片库缺少 6 档口径递进火炮 2D 图标，须最晚 M2 前补齐。",
    latestMilestone = M.M2,
    temporaryFallbackUri = "official://image/14116",
  }),
  gap_entry({
    key = "icon_accessory_19",
    category = C.UI_ICON_ACCESSORY,
    displayName = "48磅炮",
    gapReason = "官方图片库缺少 6 档口径递进火炮 2D 图标，须最晚 M2 前补齐。",
    latestMilestone = M.M2,
    temporaryFallbackUri = "official://image/14116",
  }),
  selected_entry({
    key = "icon_accessory_20",
    category = C.UI_ICON_ACCESSORY,
    displayName = "咸鱼鱼雷",
    assetType = T.IMAGE,
    assetUri = "official://image/14054",
    officialName = "咸鱼",
    source = SRC.OFFICIAL_ASSET_LUA_DUP_COMMENT,
    csvRef = { file = "image.csv", id = "14054", name = "咸鱼" },
  }),
  selected_entry({
    key = "icon_accessory_21",
    category = C.UI_ICON_ACCESSORY,
    displayName = "金枪鱼鱼雷",
    assetType = T.IMAGE,
    assetUri = "official://image/12037",
    officialName = "摸鱼",
    csvRef = { file = "image.csv", id = "12037", name = "摸鱼" },
  }),
  selected_entry({
    key = "icon_accessory_22",
    category = C.UI_ICON_ACCESSORY,
    displayName = "旗鱼鱼雷",
    assetType = T.IMAGE,
    assetUri = "official://image/14056",
    officialName = "剑鱼",
    csvRef = { file = "image.csv", id = "14056", name = "剑鱼" },
  }),
  selected_entry({
    key = "icon_accessory_23",
    category = C.UI_ICON_ACCESSORY,
    displayName = "大白鲨鱼雷",
    assetType = T.IMAGE,
    assetUri = "official://image/14127",
    officialName = "超级火箭",
    csvRef = { file = "image.csv", id = "14127", name = "超级火箭" },
    notes = "image.csv 核实外观为背负尾推火箭的机械鲨鱼。",
  }),
  gap_entry({
    key = "icon_accessory_24",
    category = C.UI_ICON_ACCESSORY,
    displayName = "虎鲸鱼雷",
    gapReason = "官方图片库缺少虎鲸造型鱼雷图标，须最晚 M2 前补齐。",
    latestMilestone = M.M2,
    temporaryFallbackUri = "official://image/14127",
  }),
  gap_entry({
    key = "icon_accessory_25",
    category = C.UI_ICON_ACCESSORY,
    displayName = "硬木撞角",
    gapReason = "官方图片库缺少 4 档船首撞角专属图标，须最晚 M2 前补齐。",
    latestMilestone = M.M2,
    temporaryFallbackUri = "official://image/14015",
  }),
  gap_entry({
    key = "icon_accessory_26",
    category = C.UI_ICON_ACCESSORY,
    displayName = "青铜撞角",
    gapReason = "官方图片库缺少 4 档船首撞角专属图标，须最晚 M2 前补齐。",
    latestMilestone = M.M2,
    temporaryFallbackUri = "official://image/14015",
  }),
  gap_entry({
    key = "icon_accessory_27",
    category = C.UI_ICON_ACCESSORY,
    displayName = "钢质撞角",
    gapReason = "官方图片库缺少 4 档船首撞角专属图标，须最晚 M2 前补齐。",
    latestMilestone = M.M2,
    temporaryFallbackUri = "official://image/15482",
  }),
  gap_entry({
    key = "icon_accessory_28",
    category = C.UI_ICON_ACCESSORY,
    displayName = "爆破撞角",
    gapReason = "官方图片库缺少 4 档船首撞角专属图标，须最晚 M2 前补齐。",
    latestMilestone = M.M2,
    temporaryFallbackUri = "official://image/14180",
  }),

  -- =====================================================================
  -- 6. 2D UI 图标：24 项商业化商品（与 docs/monetization.md 业务编号对齐）
  -- =====================================================================
  selected_entry({
    key = "icon_goods_berry_50",
    category = C.UI_ICON_GOODS,
    displayName = "50万贝里",
    assetType = T.IMAGE,
    assetUri = "official://image/11044",
    officialName = "1",
    source = SRC.OFFICIAL_ASSET_LUA_DUP_COMMENT,
    csvRef = { file = "image.csv", id = "11044", name = "1" },
  }),
  selected_entry({
    key = "icon_goods_berry_200",
    category = C.UI_ICON_GOODS,
    displayName = "200万贝里",
    assetType = T.IMAGE,
    assetUri = "official://image/11046",
    officialName = "3",
    source = SRC.OFFICIAL_ASSET_LUA_DUP_COMMENT,
    csvRef = { file = "image.csv", id = "11046", name = "3" },
  }),
  selected_entry({
    key = "icon_goods_berry_600",
    category = C.UI_ICON_GOODS,
    displayName = "600万贝里",
    assetType = T.IMAGE,
    assetUri = "official://image/15445",
    officialName = "坚强拥抱",
    csvRef = { file = "image.csv", id = "15445", name = "坚强拥抱" },
  }),
  selected_entry({
    key = "icon_goods_berry_2000",
    category = C.UI_ICON_GOODS,
    displayName = "2,000万贝里",
    assetType = T.IMAGE,
    assetUri = "official://image/15797",
    officialName = "法术军备",
    csvRef = { file = "image.csv", id = "15797", name = "法术军备" },
  }),
  selected_entry({
    key = "icon_goods_diamond_100",
    category = C.UI_ICON_GOODS,
    displayName = "100钻石",
    assetType = T.IMAGE,
    assetUri = "official://image/14149",
    officialName = "钻石爱心",
    csvRef = { file = "image.csv", id = "14149", name = "钻石爱心" },
  }),
  selected_entry({
    key = "icon_goods_diamond_200",
    category = C.UI_ICON_GOODS,
    displayName = "200钻石",
    assetType = T.IMAGE,
    assetUri = "official://image/15109",
    officialName = "折射棱镜III",
    csvRef = { file = "image.csv", id = "15109", name = "折射棱镜III" },
  }),
  selected_entry({
    key = "icon_goods_diamond_500",
    category = C.UI_ICON_GOODS,
    displayName = "500钻石",
    assetType = T.IMAGE,
    assetUri = "official://image/16116",
    officialName = "再生增幅腰带",
    csvRef = { file = "image.csv", id = "16116", name = "再生增幅腰带" },
  }),
  selected_entry({
    key = "icon_goods_diamond_1500",
    category = C.UI_ICON_GOODS,
    displayName = "1,500钻石",
    assetType = T.IMAGE,
    assetUri = "official://image/15573",
    officialName = "持久爆发",
    csvRef = { file = "image.csv", id = "15573", name = "持久爆发" },
  }),
  selected_entry({
    key = "icon_goods_diamond_3000",
    category = C.UI_ICON_GOODS,
    displayName = "3,000钻石",
    assetType = T.IMAGE,
    assetUri = "official://image/16621",
    officialName = "钻石宝箱",
    notes = "来自 data/OfficialAsset.lua 活跃条目（image.csv 未收录该 166xx 宝箱组，编辑态实看复核）。",
  }),
  selected_entry({
    key = "icon_goods_starter_pack",
    category = C.UI_ICON_GOODS,
    displayName = "新手礼包",
    assetType = T.IMAGE,
    assetUri = "official://image/11074",
    officialName = "礼物",
    source = SRC.OFFICIAL_ASSET_LUA_DUP_COMMENT,
    csvRef = { file = "image.csv", id = "11074", name = "礼物" },
  }),
  selected_entry({
    key = "icon_goods_ship_pack",
    category = C.UI_ICON_GOODS,
    displayName = "钻石战舰礼包",
    assetType = T.IMAGE,
    assetUri = "official://image/14027",
    officialName = "箱子",
    csvRef = { file = "image.csv", id = "14027", name = "箱子" },
  }),
  selected_entry({
    key = "icon_goods_auto_aim",
    category = C.UI_ICON_GOODS,
    displayName = "自瞄",
    assetType = T.IMAGE,
    assetUri = "official://image/15114",
    officialName = "法术瞄准镜",
    csvRef = { file = "image.csv", id = "15114", name = "法术瞄准镜" },
    candidates = { "official://image/14013", "official://image/11011" },
  }),
  selected_entry({
    key = "icon_goods_revive_now",
    category = C.UI_ICON_GOODS,
    displayName = "立即复活",
    assetType = T.IMAGE,
    assetUri = "official://image/15897",
    officialName = "轮回新生",
    csvRef = { file = "image.csv", id = "15897", name = "轮回新生" },
  }),
  selected_entry({
    key = "icon_goods_revive_safe",
    category = C.UI_ICON_GOODS,
    displayName = "免惩罚复活",
    assetType = T.IMAGE,
    assetUri = "official://image/15112",
    officialName = "森之庇佑",
    csvRef = { file = "image.csv", id = "15112", name = "森之庇佑" },
  }),
  gap_entry({
    key = "icon_goods_skin_01",
    category = C.UI_ICON_GOODS,
    displayName = "前进梅丽号（皮肤预览图）",
    gapReason = "按 ADR-0007 由二批迁入后的真实船体按统一商店 3/4 斜视规范截图生成并上传自定义图片。",
    latestMilestone = M.M2,
    temporaryFallbackUri = "official://image/12007",
    productionPath = "hull_migration_preview_capture",
  }),
  gap_entry({
    key = "icon_goods_skin_02",
    category = C.UI_ICON_GOODS,
    displayName = "千里阳光号（皮肤预览图）",
    gapReason = "按 ADR-0007 由三批迁入后的真实船体按统一商店 3/4 斜视规范截图生成并上传自定义图片。",
    latestMilestone = M.M3,
    temporaryFallbackUri = "official://image/12007",
    productionPath = "hull_migration_preview_capture",
  }),
  gap_entry({
    key = "icon_goods_skin_03",
    category = C.UI_ICON_GOODS,
    displayName = "奥罗·杰克逊号（皮肤预览图）",
    gapReason = "按 ADR-0007 由三批迁入后的真实船体按统一商店 3/4 斜视规范截图生成并上传自定义图片。",
    latestMilestone = M.M3,
    temporaryFallbackUri = "official://image/12007",
    productionPath = "hull_migration_preview_capture",
  }),
  gap_entry({
    key = "icon_goods_skin_04",
    category = C.UI_ICON_GOODS,
    displayName = "莫比迪克号（皮肤预览图）",
    gapReason = "按 ADR-0007 由三批迁入后的真实船体按统一商店 3/4 斜视规范截图生成并上传自定义图片。",
    latestMilestone = M.M3,
    temporaryFallbackUri = "official://image/12007",
    productionPath = "hull_migration_preview_capture",
  }),
  gap_entry({
    key = "icon_goods_skin_05",
    category = C.UI_ICON_GOODS,
    displayName = "红色势力号（皮肤预览图）",
    gapReason = "按 ADR-0007 由三批迁入后的真实船体按统一商店 3/4 斜视规范截图生成并上传自定义图片。",
    latestMilestone = M.M3,
    temporaryFallbackUri = "official://image/12007",
    productionPath = "hull_migration_preview_capture",
  }),
  gap_entry({
    key = "icon_goods_skin_06",
    category = C.UI_ICON_GOODS,
    displayName = "黑珍珠号（皮肤预览图）",
    gapReason = "按 ADR-0007 由三批迁入后的真实船体按统一商店 3/4 斜视规范截图生成并上传自定义图片。",
    latestMilestone = M.M3,
    temporaryFallbackUri = "official://image/12007",
    productionPath = "hull_migration_preview_capture",
  }),
  gap_entry({
    key = "icon_goods_skin_07",
    category = C.UI_ICON_GOODS,
    displayName = "飞翔的荷兰人号（皮肤预览图）",
    gapReason = "按 ADR-0007 由首批迁入后的真实船体按统一商店 3/4 斜视规范截图生成并上传自定义图片。",
    latestMilestone = M.M1,
    temporaryFallbackUri = "official://image/12007",
    productionPath = "hull_migration_preview_capture",
  }),
  gap_entry({
    key = "icon_goods_skin_08",
    category = C.UI_ICON_GOODS,
    displayName = "安妮女王复仇号（皮肤预览图）",
    gapReason = "按 ADR-0007 由三批迁入后的真实船体按统一商店 3/4 斜视规范截图生成并上传自定义图片。",
    latestMilestone = M.M3,
    temporaryFallbackUri = "official://image/12007",
    productionPath = "hull_migration_preview_capture",
  }),
  gap_entry({
    key = "icon_goods_skin_09",
    category = C.UI_ICON_GOODS,
    displayName = "沉默玛丽号（皮肤预览图）",
    gapReason = "按 ADR-0007 由三批迁入后的真实船体按统一商店 3/4 斜视规范截图生成并上传自定义图片。",
    latestMilestone = M.M3,
    temporaryFallbackUri = "official://image/12007",
    productionPath = "hull_migration_preview_capture",
  }),
  gap_entry({
    key = "icon_goods_skin_10",
    category = C.UI_ICON_GOODS,
    displayName = "努力号（皮肤预览图）",
    gapReason = "按 ADR-0007 由二批迁入后的真实船体按统一商店 3/4 斜视规范截图生成并上传自定义图片。",
    latestMilestone = M.M2,
    temporaryFallbackUri = "official://image/12007",
    productionPath = "hull_migration_preview_capture",
  }),

  -- =====================================================================
  -- 7. 2D UI 图标：五榜与称号（五榜榜首称号 + 称号终结者，共 6 项）
  -- =====================================================================
  selected_entry({
    key = "icon_title_pirate_king",
    category = C.UI_ICON_LEADERBOARD_TITLE,
    displayName = "赏格榜 / 海贼王",
    assetType = T.IMAGE,
    assetUri = "official://image/11065",
    officialName = "对",
    source = SRC.OFFICIAL_ASSET_LUA_DUP_COMMENT,
    csvRef = { file = "image.csv", id = "11065", name = "对" },
    notes = "image.csv 核实 11065 外观为灿烂纯金三峰宝石皇冠。",
  }),
  selected_entry({
    key = "icon_title_bounty_reaper",
    category = C.UI_ICON_LEADERBOARD_TITLE,
    displayName = "赏金榜 / 赏金收割王",
    assetType = T.IMAGE,
    assetUri = "official://image/11061",
    officialName = "皇冠",
    source = SRC.OFFICIAL_ASSET_LUA_DUP_COMMENT,
    csvRef = { file = "image.csv", id = "11061", name = "皇冠" },
    notes = "image.csv 核实 11061 外观为辉煌金宝石蓝胜利奖杯。",
  }),
  selected_entry({
    key = "icon_title_sea_dominator",
    category = C.UI_ICON_LEADERBOARD_TITLE,
    displayName = "击杀榜 / 纵横四海",
    assetType = T.IMAGE,
    assetUri = "official://image/14186",
    officialName = "战士",
    csvRef = { file = "image.csv", id = "14186", name = "战士" },
  }),
  selected_entry({
    key = "icon_title_seven_seas_overlord",
    category = C.UI_ICON_LEADERBOARD_TITLE,
    displayName = "净击杀榜 / 制霸七武海",
    assetType = T.IMAGE,
    assetUri = "official://image/11152",
    officialName = "潮玩大作战",
    csvRef = { file = "image.csv", id = "11152", name = "潮玩大作战" },
  }),
  selected_entry({
    key = "icon_title_godlike",
    category = C.UI_ICON_LEADERBOARD_TITLE,
    displayName = "连杀榜 / 超神",
    assetType = T.IMAGE,
    assetUri = "official://image/11006",
    officialName = "奖杯",
    source = SRC.OFFICIAL_ASSET_LUA_DUP_COMMENT,
    csvRef = { file = "image.csv", id = "11006", name = "奖杯" },
    candidates = { "official://image/21535" },
    notes = "image.csv 核实 11006 外观为金黄橙红飞舞缎带与星芒胜利勋章。",
  }),
  selected_entry({
    key = "icon_title_terminator",
    category = C.UI_ICON_LEADERBOARD_TITLE,
    displayName = "临时称号 / 称号终结者",
    assetType = T.IMAGE,
    assetUri = "official://image/14012",
    officialName = "击败",
    csvRef = { file = "image.csv", id = "14012", name = "击败" },
  }),

  -- =====================================================================
  -- 8. 2D UI 图标：免费活动（7 项）
  -- =====================================================================
  gap_entry({
    key = "icon_activity_sign_in_7d",
    category = C.UI_ICON_ACTIVITY,
    displayName = "七日签到",
    gapReason = "官方图片库仅含日历弹窗底图（31004），缺少方形七日签到入口图标，须最晚 M3 前补齐。",
    latestMilestone = M.M3,
    temporaryFallbackUri = "official://image/31004",
  }),
  selected_entry({
    key = "icon_activity_daily_share",
    category = C.UI_ICON_ACTIVITY,
    displayName = "每日分享",
    assetType = T.IMAGE,
    assetUri = "official://image/10020",
    officialName = "分享-常态",
    candidates = { "official://image/10021", "official://image/10022" },
    notes = "SE 官方标准 UI 三态按钮（10020 常态 / 10021 按下 / 10022 禁用）。",
  }),
  selected_entry({
    key = "icon_activity_like",
    category = C.UI_ICON_ACTIVITY,
    displayName = "点赞",
    assetType = T.IMAGE,
    assetUri = "official://image/17348",
    officialName = "点赞按钮-常态",
    candidates = { "official://image/17349" },
    notes = "SE 官方标准 UI 点赞按钮（17348 常态 / 17349 按下）。",
  }),
  selected_entry({
    key = "icon_activity_favorite",
    category = C.UI_ICON_ACTIVITY,
    displayName = "收藏",
    assetType = T.IMAGE,
    assetUri = "official://image/11053",
    officialName = "星星",
    source = SRC.OFFICIAL_ASSET_LUA_DUP_COMMENT,
    csvRef = { file = "image.csv", id = "11053", name = "星星" },
    candidates = { "official://image/10068" },
  }),
  gap_entry({
    key = "icon_activity_subscribe",
    category = C.UI_ICON_ACTIVITY,
    displayName = "订阅",
    gapReason = "官方图片库缺少铃铛/关注订阅专属图标，开发期暂用扩音喇叭（11041）占位，须最晚 M3 前补齐。",
    latestMilestone = M.M3,
    temporaryFallbackUri = "official://image/11041",
  }),
  selected_entry({
    key = "icon_activity_invite",
    category = C.UI_ICON_ACTIVITY,
    displayName = "邀请首次进图",
    assetType = T.IMAGE,
    assetUri = "official://image/12044",
    officialName = "邀请",
    csvRef = { file = "image.csv", id = "12044", name = "邀请" },
    candidates = { "official://image/12046", "official://image/10013" },
  }),
  selected_entry({
    key = "icon_activity_fan_club",
    category = C.UI_ICON_ACTIVITY,
    displayName = "粉丝团",
    assetType = T.IMAGE,
    assetUri = "official://image/12068",
    officialName = "荧光棒",
    source = SRC.OFFICIAL_ASSET_LUA_DUP_COMMENT,
    csvRef = { file = "image.csv", id = "12068", name = "荧光棒" },
    candidates = { "official://image/11013" },
    notes = "image.csv 核实 12068 外观为斜向交叉挥舞的双支发光应援棒。",
  }),
}

local ENTRIES_BY_KEY = {}
for index = 1, #ENTRIES do
  local entry = ENTRIES[index]
  ENTRIES_BY_KEY[entry.key] = entry
end

function official_catalog.validate_catalog(catalogTable)
  if type(catalogTable) ~= "table" then
    return false, "invalid_catalog", "目录必须是表"
  end
  if not is_non_empty_string(catalogTable.version) then
    return false, "invalid_version", "目录版本号缺失"
  end
  if type(catalogTable.entries) ~= "table" or #catalogTable.entries == 0 then
    return false, "invalid_entries", "目录条目列表为空"
  end

  local seenKeys = {}
  for index = 1, #catalogTable.entries do
    local entry = catalogTable.entries[index]
    if type(entry) ~= "table" then
      return false, "invalid_entry", "条目 #" .. tostring(index) .. " 不是表"
    end
    if not is_non_empty_string(entry.key) then
      return false, "invalid_key", "条目 #" .. tostring(index) .. " 缺少业务键"
    end
    if seenKeys[entry.key] then
      return false, "duplicate_key", "重复业务键: " .. entry.key
    end
    seenKeys[entry.key] = true
    if not VALID_CATEGORIES[entry.category] then
      return false, "invalid_category", entry.key
    end
    if not is_non_empty_string(entry.displayName) then
      return false, "invalid_display_name", entry.key
    end
    if not VALID_ASSET_TYPES[entry.assetType] then
      return false, "invalid_asset_type", entry.key
    end

    if entry.status == S.SELECTED then
      if not VALID_SELECTED_SOURCES[entry.source] then
        return false, "invalid_source", entry.key
      end
      if not is_valid_official_uri(entry.assetUri, entry.assetType) then
        return false, "invalid_asset_uri", entry.key
      end
      if not is_non_empty_string(entry.officialName) then
        return false, "missing_official_name", entry.key
      end
      if entry.gapReason ~= nil or entry.latestMilestone ~= nil then
        return false, "unexpected_gap_fields", entry.key
      end
      if entry.csvRef ~= nil then
        if type(entry.csvRef) ~= "table"
          or not is_non_empty_string(entry.csvRef.file)
          or not is_non_empty_string(entry.csvRef.id)
          or not is_non_empty_string(entry.csvRef.name)
        then
          return false, "invalid_csv_ref", entry.key
        end
      end
      if entry.candidates ~= nil then
        if type(entry.candidates) ~= "table" then
          return false, "invalid_candidates", entry.key
        end
        for cIndex = 1, #entry.candidates do
          if not is_valid_official_uri(entry.candidates[cIndex], nil) then
            return false, "invalid_candidate_uri", entry.key
          end
        end
      end
    elseif entry.status == S.GAP then
      if entry.assetUri ~= nil then
        return false, "gap_must_not_have_asset_uri", entry.key
      end
      if entry.source ~= SRC.PENDING_ART_GAP then
        return false, "invalid_gap_source", entry.key
      end
      if not is_non_empty_string(entry.gapReason) then
        return false, "missing_gap_reason", entry.key
      end
      if MILESTONE_ORDER[entry.latestMilestone] == nil then
        return false, "invalid_latest_milestone", entry.key
      end
      if entry.temporaryFallbackUri ~= nil
        and not is_valid_official_uri(entry.temporaryFallbackUri, entry.assetType)
      then
        return false, "invalid_temporary_fallback_uri", entry.key
      end
    else
      return false, "invalid_status", entry.key
    end
  end

  return true, nil, nil
end

function official_catalog.get_catalog()
  return {
    version = official_catalog.CATALOG_VERSION,
    categories = deep_copy(official_catalog.ORDERED_CATEGORIES),
    entries = deep_copy(ENTRIES),
  }
end

function official_catalog.get_entry(key)
  if not is_non_empty_string(key) then
    return nil
  end
  local entry = ENTRIES_BY_KEY[key]
  if not entry then
    return nil
  end
  return deep_copy(entry)
end

function official_catalog.list_by_category(category)
  local result = {}
  if not VALID_CATEGORIES[category] then
    return result
  end
  for index = 1, #ENTRIES do
    local entry = ENTRIES[index]
    if entry.category == category then
      result[#result + 1] = deep_copy(entry)
    end
  end
  return result
end

function official_catalog.list_gaps(maxMilestone)
  local result = {}
  local maxRank = nil
  if maxMilestone ~= nil then
    maxRank = MILESTONE_ORDER[maxMilestone]
    if maxRank == nil then
      return result
    end
  end
  for index = 1, #ENTRIES do
    local entry = ENTRIES[index]
    if entry.status == S.GAP then
      if maxRank == nil or MILESTONE_ORDER[entry.latestMilestone] <= maxRank then
        result[#result + 1] = deep_copy(entry)
      end
    end
  end
  return result
end

function official_catalog.get_summary()
  local summary = {
    total = #ENTRIES,
    selected = 0,
    gap = 0,
    byCategory = {},
    gapsByMilestone = {
      M1 = 0,
      M2 = 0,
      M3 = 0,
    },
  }
  for _, category in ipairs(official_catalog.ORDERED_CATEGORIES) do
    summary.byCategory[category] = { total = 0, selected = 0, gap = 0 }
  end
  for index = 1, #ENTRIES do
    local entry = ENTRIES[index]
    local bucket = summary.byCategory[entry.category]
    bucket.total = bucket.total + 1
    if entry.status == S.SELECTED then
      summary.selected = summary.selected + 1
      bucket.selected = bucket.selected + 1
    else
      summary.gap = summary.gap + 1
      bucket.gap = bucket.gap + 1
      summary.gapsByMilestone[entry.latestMilestone] =
        summary.gapsByMilestone[entry.latestMilestone] + 1
    end
  end
  return summary
end

return official_catalog
