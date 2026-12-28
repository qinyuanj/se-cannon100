-- M3 全量 24 项付费商品零引擎依赖目录真源（纯 Lua）。
-- 不变式：
-- 1. 严禁按展示名匹配商品；仅允许按业务编号、rawId、productId 或 commodityId 匹配。
-- 2. 未分配的正式编号（rawId/productId/commodityId）保持 nil 待核，不伪造占位。
-- 3. auto_aim 与 diamond_100 的核心配置字段与 common/m0/catalog.lua 严格一致。
local m0_catalog = require("common.m0.catalog")
local ship_stats = require("common.m2.ship_stats")

local commerce_catalog = {}

commerce_catalog.CURRENCY_TYPES = {
  GALLERY = m0_catalog.CURRENCY_TYPES.GALLERY,
  GOLD = m0_catalog.CURRENCY_TYPES.GOLD,
}

commerce_catalog.CURRENCY_NAMES = {
  [m0_catalog.CURRENCY_TYPES.GALLERY] = "GALLERY",
  [m0_catalog.CURRENCY_TYPES.GOLD] = "GOLD",
}

commerce_catalog.CONSUMPTION_MODES = {
  PERMANENT = m0_catalog.CONSUMPTION_MODES.PERMANENT,
  AMOUNT = m0_catalog.CONSUMPTION_MODES.AMOUNT,
  TIME = m0_catalog.CONSUMPTION_MODES.TIME,
}

commerce_catalog.GOODS_STATUS = {
  PendingApproval = m0_catalog.GOODS_STATUS.PendingApproval,
  Pending = m0_catalog.GOODS_STATUS.Pending,
  InProgress = m0_catalog.GOODS_STATUS.InProgress,
  Normal = m0_catalog.GOODS_STATUS.Normal,
  ReviewFail = m0_catalog.GOODS_STATUS.ReviewFail,
  Ban = m0_catalog.GOODS_STATUS.Ban,
  Deleted = m0_catalog.GOODS_STATUS.Deleted,
  Offshelf = m0_catalog.GOODS_STATUS.Offshelf,
}

commerce_catalog.CATEGORIES = {
  BERRY_PACK = "berry_pack",
  DIAMOND_PACK = "diamond_pack",
  GIFT_PACK = "gift_pack",
  FEATURE = "feature",
  REVIVE = "revive",
  SKIN = "skin",
}

commerce_catalog.BUSINESS_IDS = {
  BERRY_50 = "berry_50",
  BERRY_200 = "berry_200",
  BERRY_600 = "berry_600",
  BERRY_2000 = "berry_2000",
  DIAMOND_100 = "diamond_100",
  DIAMOND_200 = "diamond_200",
  DIAMOND_500 = "diamond_500",
  DIAMOND_1500 = "diamond_1500",
  DIAMOND_3000 = "diamond_3000",
  STARTER_PACK = "starter_pack",
  SHIP_PACK = "ship_pack",
  AUTO_AIM = "auto_aim",
  REVIVE_NOW = "revive_now",
  REVIVE_SAFE = "revive_safe",
  SKIN_01 = "skin_01",
  SKIN_02 = "skin_02",
  SKIN_03 = "skin_03",
  SKIN_04 = "skin_04",
  SKIN_05 = "skin_05",
  SKIN_06 = "skin_06",
  SKIN_07 = "skin_07",
  SKIN_08 = "skin_08",
  SKIN_09 = "skin_09",
  SKIN_10 = "skin_10",
}

commerce_catalog.ORDERED_BUSINESS_IDS = {
  commerce_catalog.BUSINESS_IDS.BERRY_50,
  commerce_catalog.BUSINESS_IDS.BERRY_200,
  commerce_catalog.BUSINESS_IDS.BERRY_600,
  commerce_catalog.BUSINESS_IDS.BERRY_2000,
  commerce_catalog.BUSINESS_IDS.DIAMOND_100,
  commerce_catalog.BUSINESS_IDS.DIAMOND_200,
  commerce_catalog.BUSINESS_IDS.DIAMOND_500,
  commerce_catalog.BUSINESS_IDS.DIAMOND_1500,
  commerce_catalog.BUSINESS_IDS.DIAMOND_3000,
  commerce_catalog.BUSINESS_IDS.STARTER_PACK,
  commerce_catalog.BUSINESS_IDS.SHIP_PACK,
  commerce_catalog.BUSINESS_IDS.AUTO_AIM,
  commerce_catalog.BUSINESS_IDS.REVIVE_NOW,
  commerce_catalog.BUSINESS_IDS.REVIVE_SAFE,
  commerce_catalog.BUSINESS_IDS.SKIN_01,
  commerce_catalog.BUSINESS_IDS.SKIN_02,
  commerce_catalog.BUSINESS_IDS.SKIN_03,
  commerce_catalog.BUSINESS_IDS.SKIN_04,
  commerce_catalog.BUSINESS_IDS.SKIN_05,
  commerce_catalog.BUSINESS_IDS.SKIN_06,
  commerce_catalog.BUSINESS_IDS.SKIN_07,
  commerce_catalog.BUSINESS_IDS.SKIN_08,
  commerce_catalog.BUSINESS_IDS.SKIN_09,
  commerce_catalog.BUSINESS_IDS.SKIN_10,
}

commerce_catalog.ORDERED_SKIN_IDS = {
  commerce_catalog.BUSINESS_IDS.SKIN_01,
  commerce_catalog.BUSINESS_IDS.SKIN_02,
  commerce_catalog.BUSINESS_IDS.SKIN_03,
  commerce_catalog.BUSINESS_IDS.SKIN_04,
  commerce_catalog.BUSINESS_IDS.SKIN_05,
  commerce_catalog.BUSINESS_IDS.SKIN_06,
  commerce_catalog.BUSINESS_IDS.SKIN_07,
  commerce_catalog.BUSINESS_IDS.SKIN_08,
  commerce_catalog.BUSINESS_IDS.SKIN_09,
  commerce_catalog.BUSINESS_IDS.SKIN_10,
}

local function make_skin_entry(businessId, displayName, goldPrice, diamondPrice, sourceNameQuirk)
  return {
    businessId = businessId,
    displayName = displayName,
    sourceNameQuirk = sourceNameQuirk,
    category = commerce_catalog.CATEGORIES.SKIN,
    currency = "GOLD",
    currencyCode = commerce_catalog.CURRENCY_TYPES.GOLD,
    price = goldPrice,
    diamondPrice = diamondPrice,
    consumptionMode = commerce_catalog.CONSUMPTION_MODES.PERMANENT,
    permanentLimit = 1,
    purchaseLimitType = nil,
    batchLimit = 1,
    quantity = 1,
    visible = true,
    skinKey = businessId,
    skinModifiers = ship_stats.skin_modifiers(businessId),
    rawId = nil,
    productId = nil,
    commodityId = nil,
    commodityInfos = {},
  }
end

local DEFAULT_ITEMS = {
  [commerce_catalog.BUSINESS_IDS.BERRY_50] = {
    businessId = commerce_catalog.BUSINESS_IDS.BERRY_50,
    displayName = "50 万贝里",
    category = commerce_catalog.CATEGORIES.BERRY_PACK,
    currency = "GOLD",
    currencyCode = commerce_catalog.CURRENCY_TYPES.GOLD,
    price = 5,
    berryPerUnit = 50,
    consumptionMode = commerce_catalog.CONSUMPTION_MODES.AMOUNT,
    permanentLimit = 999,
    purchaseLimitType = nil,
    batchLimit = 1,
    quantity = 1,
    visible = true,
    rawId = nil,
    productId = nil,
    commodityId = nil,
    commodityInfos = {},
  },
  [commerce_catalog.BUSINESS_IDS.BERRY_200] = {
    businessId = commerce_catalog.BUSINESS_IDS.BERRY_200,
    displayName = "200 万贝里",
    category = commerce_catalog.CATEGORIES.BERRY_PACK,
    currency = "GOLD",
    currencyCode = commerce_catalog.CURRENCY_TYPES.GOLD,
    price = 18,
    berryPerUnit = 200,
    consumptionMode = commerce_catalog.CONSUMPTION_MODES.AMOUNT,
    permanentLimit = 999,
    purchaseLimitType = nil,
    batchLimit = 1,
    quantity = 1,
    visible = true,
    rawId = nil,
    productId = nil,
    commodityId = nil,
    commodityInfos = {},
  },
  [commerce_catalog.BUSINESS_IDS.BERRY_600] = {
    businessId = commerce_catalog.BUSINESS_IDS.BERRY_600,
    displayName = "600 万贝里",
    category = commerce_catalog.CATEGORIES.BERRY_PACK,
    currency = "GOLD",
    currencyCode = commerce_catalog.CURRENCY_TYPES.GOLD,
    price = 48,
    berryPerUnit = 600,
    consumptionMode = commerce_catalog.CONSUMPTION_MODES.AMOUNT,
    permanentLimit = 999,
    purchaseLimitType = nil,
    batchLimit = 1,
    quantity = 1,
    visible = true,
    rawId = nil,
    productId = nil,
    commodityId = nil,
    commodityInfos = {},
  },
  [commerce_catalog.BUSINESS_IDS.BERRY_2000] = {
    businessId = commerce_catalog.BUSINESS_IDS.BERRY_2000,
    displayName = "2,000 万贝里",
    category = commerce_catalog.CATEGORIES.BERRY_PACK,
    currency = "GOLD",
    currencyCode = commerce_catalog.CURRENCY_TYPES.GOLD,
    price = 96,
    berryPerUnit = 2000,
    consumptionMode = commerce_catalog.CONSUMPTION_MODES.AMOUNT,
    permanentLimit = 999,
    purchaseLimitType = nil,
    batchLimit = 1,
    quantity = 1,
    visible = true,
    rawId = nil,
    productId = nil,
    commodityId = nil,
    commodityInfos = {},
  },
  [commerce_catalog.BUSINESS_IDS.DIAMOND_100] = {
    businessId = commerce_catalog.BUSINESS_IDS.DIAMOND_100,
    displayName = "100 钻石",
    category = commerce_catalog.CATEGORIES.DIAMOND_PACK,
    currency = "GALLERY",
    currencyCode = commerce_catalog.CURRENCY_TYPES.GALLERY,
    price = 100,
    diamondPerUnit = 100,
    consumptionMode = commerce_catalog.CONSUMPTION_MODES.AMOUNT,
    permanentLimit = 5,
    purchaseLimitType = nil,
    batchLimit = 1,
    quantity = 1,
    visible = true,
    rawId = nil,
    productId = nil,
    commodityId = nil,
    commodityInfos = {},
  },
  [commerce_catalog.BUSINESS_IDS.DIAMOND_200] = {
    businessId = commerce_catalog.BUSINESS_IDS.DIAMOND_200,
    displayName = "200 钻石",
    category = commerce_catalog.CATEGORIES.DIAMOND_PACK,
    currency = "GOLD",
    currencyCode = commerce_catalog.CURRENCY_TYPES.GOLD,
    price = 10,
    diamondPerUnit = 200,
    consumptionMode = commerce_catalog.CONSUMPTION_MODES.AMOUNT,
    permanentLimit = 99,
    purchaseLimitType = nil,
    batchLimit = 1,
    quantity = 1,
    visible = true,
    rawId = nil,
    productId = nil,
    commodityId = nil,
    commodityInfos = {},
  },
  [commerce_catalog.BUSINESS_IDS.DIAMOND_500] = {
    businessId = commerce_catalog.BUSINESS_IDS.DIAMOND_500,
    displayName = "500 钻石",
    category = commerce_catalog.CATEGORIES.DIAMOND_PACK,
    currency = "GOLD",
    currencyCode = commerce_catalog.CURRENCY_TYPES.GOLD,
    price = 18,
    diamondPerUnit = 500,
    consumptionMode = commerce_catalog.CONSUMPTION_MODES.AMOUNT,
    permanentLimit = 99,
    purchaseLimitType = nil,
    batchLimit = 1,
    quantity = 1,
    visible = true,
    rawId = nil,
    productId = nil,
    commodityId = nil,
    commodityInfos = {},
  },
  [commerce_catalog.BUSINESS_IDS.DIAMOND_1500] = {
    businessId = commerce_catalog.BUSINESS_IDS.DIAMOND_1500,
    displayName = "1,500 钻石",
    category = commerce_catalog.CATEGORIES.DIAMOND_PACK,
    currency = "GOLD",
    currencyCode = commerce_catalog.CURRENCY_TYPES.GOLD,
    price = 48,
    diamondPerUnit = 1500,
    consumptionMode = commerce_catalog.CONSUMPTION_MODES.AMOUNT,
    permanentLimit = 99,
    purchaseLimitType = nil,
    batchLimit = 1,
    quantity = 1,
    visible = true,
    rawId = nil,
    productId = nil,
    commodityId = nil,
    commodityInfos = {},
  },
  [commerce_catalog.BUSINESS_IDS.DIAMOND_3000] = {
    businessId = commerce_catalog.BUSINESS_IDS.DIAMOND_3000,
    displayName = "3,000 钻石",
    category = commerce_catalog.CATEGORIES.DIAMOND_PACK,
    currency = "GOLD",
    currencyCode = commerce_catalog.CURRENCY_TYPES.GOLD,
    -- 平台 GoodsInfo.Price 已含 5.8 折，实付价恒为 88 金豆；listPrice=150 仅用于展示原价。
    price = 88,
    listPrice = 150,
    diamondPerUnit = 3000,
    consumptionMode = commerce_catalog.CONSUMPTION_MODES.AMOUNT,
    permanentLimit = 99,
    purchaseLimitType = nil,
    batchLimit = 1,
    quantity = 1,
    visible = true,
    rawId = nil,
    productId = nil,
    commodityId = nil,
    commodityInfos = {},
  },
  [commerce_catalog.BUSINESS_IDS.STARTER_PACK] = {
    businessId = commerce_catalog.BUSINESS_IDS.STARTER_PACK,
    displayName = "新手礼包",
    category = commerce_catalog.CATEGORIES.GIFT_PACK,
    currency = "GOLD",
    currencyCode = commerce_catalog.CURRENCY_TYPES.GOLD,
    price = 5,
    berryPerUnit = 150,
    autoPopupTrigger = "level_2_half_exp",
    autoPopupMinExp = 175,
    consumptionMode = commerce_catalog.CONSUMPTION_MODES.PERMANENT,
    permanentLimit = 1,
    purchaseLimitType = nil,
    batchLimit = 1,
    quantity = 1,
    visible = true,
    rawId = nil,
    productId = nil,
    commodityId = nil,
    commodityInfos = {},
  },
  [commerce_catalog.BUSINESS_IDS.SHIP_PACK] = {
    businessId = commerce_catalog.BUSINESS_IDS.SHIP_PACK,
    displayName = "钻石战舰礼包",
    category = commerce_catalog.CATEGORIES.GIFT_PACK,
    currency = "GOLD",
    currencyCode = commerce_catalog.CURRENCY_TYPES.GOLD,
    price = 120,
    diamondPerUnit = 6800,
    autoPopupTrigger = "first_open_ship_shop",
    consumptionMode = commerce_catalog.CONSUMPTION_MODES.PERMANENT,
    permanentLimit = 1,
    purchaseLimitType = nil,
    batchLimit = 1,
    quantity = 1,
    visible = true,
    rawId = nil,
    productId = nil,
    commodityId = nil,
    commodityInfos = {},
  },
  [commerce_catalog.BUSINESS_IDS.AUTO_AIM] = {
    businessId = commerce_catalog.BUSINESS_IDS.AUTO_AIM,
    displayName = "自瞄",
    category = commerce_catalog.CATEGORIES.FEATURE,
    currency = "GOLD",
    currencyCode = commerce_catalog.CURRENCY_TYPES.GOLD,
    price = 20,
    unlocksAutoAim = true,
    consumptionMode = commerce_catalog.CONSUMPTION_MODES.PERMANENT,
    permanentLimit = 1,
    purchaseLimitType = nil,
    batchLimit = 1,
    quantity = 1,
    visible = true,
    rawId = nil,
    productId = nil,
    commodityId = nil,
    commodityInfos = {},
  },
  [commerce_catalog.BUSINESS_IDS.REVIVE_NOW] = {
    businessId = commerce_catalog.BUSINESS_IDS.REVIVE_NOW,
    displayName = "立即复活",
    category = commerce_catalog.CATEGORIES.REVIVE,
    currency = "GALLERY",
    currencyCode = commerce_catalog.CURRENCY_TYPES.GALLERY,
    price = 100,
    reviveType = "now",
    reviveChargesPerUnit = 1,
    consumptionMode = commerce_catalog.CONSUMPTION_MODES.AMOUNT,
    permanentLimit = 0,
    purchaseLimitType = nil,
    batchLimit = 1,
    quantity = 1,
    visible = true,
    rawId = nil,
    productId = nil,
    commodityId = nil,
    commodityInfos = {},
  },
  [commerce_catalog.BUSINESS_IDS.REVIVE_SAFE] = {
    businessId = commerce_catalog.BUSINESS_IDS.REVIVE_SAFE,
    displayName = "免惩罚复活",
    category = commerce_catalog.CATEGORIES.REVIVE,
    currency = "GOLD",
    currencyCode = commerce_catalog.CURRENCY_TYPES.GOLD,
    price = 5,
    reviveType = "safe",
    reviveChargesPerUnit = 1,
    consumptionMode = commerce_catalog.CONSUMPTION_MODES.AMOUNT,
    permanentLimit = 0,
    purchaseLimitType = nil,
    batchLimit = 1,
    quantity = 1,
    visible = true,
    rawId = nil,
    productId = nil,
    commodityId = nil,
    commodityInfos = {},
  },
  [commerce_catalog.BUSINESS_IDS.SKIN_01] = make_skin_entry("skin_01", "前进梅丽号", 198, 6800, nil),
  [commerce_catalog.BUSINESS_IDS.SKIN_02] = make_skin_entry("skin_02", "千里阳光号", 198, 6800, nil),
  [commerce_catalog.BUSINESS_IDS.SKIN_03] = make_skin_entry("skin_03", "奥罗·杰克逊号", 198, 6800, nil),
  -- 策划《皮肤商店》第 4 号存在重字，界面展示名已校正，业务逻辑禁止按名匹配。
  [commerce_catalog.BUSINESS_IDS.SKIN_04] = make_skin_entry("skin_04", "莫比迪克号", 198, 6800, "duplicate_char"),
  [commerce_catalog.BUSINESS_IDS.SKIN_05] = make_skin_entry("skin_05", "红色势力号", 198, 6800, nil),
  [commerce_catalog.BUSINESS_IDS.SKIN_06] = make_skin_entry("skin_06", "黑珍珠号", 298, 9800, nil),
  -- 策划《皮肤商店》第 7 号末尾含不可见字符，界面展示名已校正，业务逻辑禁止按名匹配。
  [commerce_catalog.BUSINESS_IDS.SKIN_07] = make_skin_entry("skin_07", "飞翔的荷兰人号", 298, 9800, "trailing_invisible_char"),
  [commerce_catalog.BUSINESS_IDS.SKIN_08] = make_skin_entry("skin_08", "安妮女王复仇号", 298, 9800, nil),
  [commerce_catalog.BUSINESS_IDS.SKIN_09] = make_skin_entry("skin_09", "沉默玛丽号", 298, 9800, nil),
  [commerce_catalog.BUSINESS_IDS.SKIN_10] = make_skin_entry("skin_10", "努力号", 298, 9800, nil),
}

local function build_empty_env_bindings()
  local map = {}
  for _, businessId in ipairs(commerce_catalog.ORDERED_BUSINESS_IDS) do
    map[businessId] = { rawId = nil, productId = nil, commodityId = nil, commodityInfos = {} }
  end
  return map
end

-- 按环境登记的本图绑定表；正式编号未分配前显式留 nil 待核。
commerce_catalog.ENVIRONMENT_BINDINGS = {
  studio_test = build_empty_env_bindings(),
  server_test = build_empty_env_bindings(),
  production = build_empty_env_bindings(),
}

local function is_non_empty_string(value)
  return type(value) == "string" and #value > 0
end

local function is_positive_integer(value)
  return type(value) == "number" and math.type(value) == "integer" and value >= 1
end

local function normalize_optional_string(value)
  if is_non_empty_string(value) then
    return value
  end
  return nil
end

local function clone_commodity_infos(list)
  local result = {}
  if type(list) ~= "table" then
    return result
  end
  for index = 1, #list do
    local entry = list[index]
    if type(entry) == "table" then
      local cId = entry.commodityId or entry.CommodityId
      local cNum = entry.commodityNum or entry.CommodityNum
      if is_positive_integer(cId) and is_positive_integer(cNum) then
        result[#result + 1] = {
          commodityId = cId,
          commodityNum = cNum,
        }
      end
    end
  end
  return result
end

local function clone_skin_modifiers(modifiers)
  if type(modifiers) ~= "table" then
    return nil
  end
  local copy = {}
  for key, value in pairs(modifiers) do
    copy[key] = value
  end
  return copy
end

local function clone_item(base, envBinding, overrideBinding)
  local merged = {
    businessId = base.businessId,
    displayName = base.displayName,
    sourceNameQuirk = base.sourceNameQuirk,
    category = base.category,
    currency = base.currency,
    currencyCode = base.currencyCode,
    price = base.price,
    listPrice = base.listPrice,
    berryPerUnit = base.berryPerUnit,
    diamondPerUnit = base.diamondPerUnit,
    diamondPrice = base.diamondPrice,
    unlocksAutoAim = base.unlocksAutoAim,
    reviveType = base.reviveType,
    reviveChargesPerUnit = base.reviveChargesPerUnit,
    autoPopupTrigger = base.autoPopupTrigger,
    autoPopupMinExp = base.autoPopupMinExp,
    skinKey = base.skinKey,
    skinModifiers = clone_skin_modifiers(base.skinModifiers),
    consumptionMode = base.consumptionMode,
    permanentLimit = base.permanentLimit,
    purchaseLimitType = base.purchaseLimitType,
    batchLimit = base.batchLimit,
    quantity = base.quantity,
    visible = base.visible,
    rawId = normalize_optional_string(base.rawId),
    productId = normalize_optional_string(base.productId),
    commodityId = is_positive_integer(base.commodityId) and base.commodityId or nil,
    commodityInfos = clone_commodity_infos(base.commodityInfos),
  }

  local function apply_binding(binding)
    if type(binding) ~= "table" then
      return
    end
    if binding.rawId ~= nil then
      merged.rawId = normalize_optional_string(binding.rawId)
    end
    if binding.productId ~= nil then
      merged.productId = normalize_optional_string(binding.productId)
    end
    if binding.commodityId ~= nil then
      merged.commodityId = is_positive_integer(binding.commodityId) and binding.commodityId or nil
    end
    if binding.commodityInfos ~= nil then
      merged.commodityInfos = clone_commodity_infos(binding.commodityInfos)
    end
    if binding.purchaseLimitType ~= nil and math.type(binding.purchaseLimitType) == "integer" then
      merged.purchaseLimitType = binding.purchaseLimitType
    end
    if binding.visible ~= nil then
      merged.visible = binding.visible == true
    end
  end

  apply_binding(envBinding)
  apply_binding(overrideBinding)

  if #merged.commodityInfos == 0 and is_positive_integer(merged.commodityId) then
    merged.commodityInfos = {
      {
        commodityId = merged.commodityId,
        commodityNum = merged.quantity,
      },
    }
  end

  return merged
end

-- 仅用于规范化展示文本，剥离首尾空白、零宽字符、BOM 与不间断空格；绝不用于商品查找或对账匹配。
local INVISIBLE_EDGE_PATTERNS = {
  "\226\128\139", -- U+200B ZERO WIDTH SPACE
  "\226\128\140", -- U+200C ZERO WIDTH NON-JOINER
  "\226\128\141", -- U+200D ZERO WIDTH JOINER
  "\239\187\191", -- U+FEFF BOM / ZWNBSP
  "\194\160", -- U+00A0 NO-BREAK SPACE
  "\227\128\128", -- U+3000 IDEOGRAPHIC SPACE
}

function commerce_catalog.sanitize_display_name(rawName)
  if type(rawName) ~= "string" then
    return ""
  end
  local cleaned = rawName
  local changed = true
  while changed do
    changed = false
    local trimmed = cleaned:gsub("^%s+", ""):gsub("%s+$", "")
    if trimmed ~= cleaned then
      cleaned = trimmed
      changed = true
    end
    for _, seq in ipairs(INVISIBLE_EDGE_PATTERNS) do
      local seqLen = #seq
      if #cleaned >= seqLen and cleaned:sub(1, seqLen) == seq then
        cleaned = cleaned:sub(seqLen + 1)
        changed = true
      end
      if #cleaned >= seqLen and cleaned:sub(#cleaned - seqLen + 1) == seq then
        cleaned = cleaned:sub(1, #cleaned - seqLen)
        changed = true
      end
    end
  end
  return cleaned
end

function commerce_catalog.is_valid_business_id(businessId)
  return DEFAULT_ITEMS[businessId] ~= nil
end

function commerce_catalog.get_default_item(businessId)
  local base = DEFAULT_ITEMS[businessId]
  if not base then
    return nil
  end
  return clone_item(base, nil, nil)
end

function commerce_catalog.build_environment_catalog(environment, overrideBindings)
  local envName = is_non_empty_string(environment) and environment or "studio_test"
  local envDefaults = commerce_catalog.ENVIRONMENT_BINDINGS[envName] or {}
  local overrides = type(overrideBindings) == "table" and overrideBindings or {}

  local orderedCopy = {}
  local items = {}
  for index, businessId in ipairs(commerce_catalog.ORDERED_BUSINESS_IDS) do
    orderedCopy[index] = businessId
    local base = DEFAULT_ITEMS[businessId]
    items[businessId] = clone_item(base, envDefaults[businessId], overrides[businessId])
  end

  return {
    environment = envName,
    orderedIds = orderedCopy,
    items = items,
  }
end

function commerce_catalog.find_by_business_id(envCatalog, businessId)
  if type(envCatalog) ~= "table" or type(envCatalog.items) ~= "table" then
    return nil
  end
  if not is_non_empty_string(businessId) then
    return nil
  end
  return envCatalog.items[businessId]
end

function commerce_catalog.find_by_commodity_id(envCatalog, commodityId)
  if type(envCatalog) ~= "table" or type(envCatalog.items) ~= "table" or not is_positive_integer(commodityId) then
    return nil
  end
  for _, businessId in ipairs(commerce_catalog.ORDERED_BUSINESS_IDS) do
    local item = envCatalog.items[businessId]
    if item then
      if item.commodityId == commodityId then
        return item
      end
      for _, info in ipairs(item.commodityInfos or {}) do
        if info.commodityId == commodityId then
          return item
        end
      end
    end
  end
  return nil
end

function commerce_catalog.find_by_goods_id(envCatalog, goodsId)
  if type(envCatalog) ~= "table" or type(envCatalog.items) ~= "table" or not is_non_empty_string(goodsId) then
    return nil, nil
  end
  for _, businessId in ipairs(commerce_catalog.ORDERED_BUSINESS_IDS) do
    local item = envCatalog.items[businessId]
    if item then
      if is_non_empty_string(item.rawId) and item.rawId == goodsId then
        return item, "rawId"
      end
      if is_non_empty_string(item.productId) and item.productId == goodsId then
        return item, "productId"
      end
    end
  end
  return nil, nil
end

-- 严格解析交付目标：仅允许按 businessId / rawId / productId / goodsId / commodityId 匹配；
-- 严禁按展示名（displayName / name）匹配；多键并存时强交叉校验归属同一商品。
function commerce_catalog.resolve_delivery_target(envCatalog, descriptor)
  if type(descriptor) ~= "table" then
    return nil, "invalid_descriptor"
  end

  local hasBusinessId = descriptor.businessId ~= nil
  local hasGoodsId = descriptor.rawId ~= nil or descriptor.productId ~= nil or descriptor.goodsId ~= nil
  local hasCommodityId = descriptor.commodityId ~= nil
  local hasAnyIdentity = hasBusinessId or hasGoodsId or hasCommodityId

  if not hasAnyIdentity then
    if descriptor.displayName ~= nil or descriptor.name ~= nil then
      return nil, "name_matching_forbidden"
    end
    return nil, "missing_target_identifier"
  end

  local matchedItem = nil
  local matchedBy = nil

  local function bind_or_check(item, sourceName)
    if not item then
      return false, "target_not_found"
    end
    if matchedItem == nil then
      matchedItem = item
      matchedBy = sourceName
      return true, nil
    end
    if matchedItem.businessId ~= item.businessId then
      return false, "cross_item_mismatch_rejected"
    end
    return true, nil
  end

  if hasBusinessId then
    local item = commerce_catalog.find_by_business_id(envCatalog, descriptor.businessId)
    local ok, err = bind_or_check(item, "businessId")
    if not ok then
      return nil, err
    end
  end

  if descriptor.rawId ~= nil then
    local item, col = commerce_catalog.find_by_goods_id(envCatalog, descriptor.rawId)
    if col ~= "rawId" then
      item = nil
    end
    local ok, err = bind_or_check(item, "rawId")
    if not ok then
      return nil, err
    end
  end

  if descriptor.productId ~= nil then
    local item, col = commerce_catalog.find_by_goods_id(envCatalog, descriptor.productId)
    if col ~= "productId" then
      item = nil
    end
    local ok, err = bind_or_check(item, "productId")
    if not ok then
      return nil, err
    end
  end

  if descriptor.goodsId ~= nil then
    local item, col = commerce_catalog.find_by_goods_id(envCatalog, descriptor.goodsId)
    local ok, err = bind_or_check(item, col or "goodsId")
    if not ok then
      return nil, err
    end
  end

  if hasCommodityId then
    local item = commerce_catalog.find_by_commodity_id(envCatalog, descriptor.commodityId)
    local ok, err = bind_or_check(item, "commodityId")
    if not ok then
      return nil, err
    end
  end

  return matchedItem, matchedBy
end

function commerce_catalog.is_binding_ready_for_runtime(item)
  return type(item) == "table"
    and is_non_empty_string(item.rawId)
    and is_positive_integer(item.commodityId)
    and type(item.commodityInfos) == "table"
    and #item.commodityInfos > 0
end

function commerce_catalog.validate_unique_bindings(envCatalog)
  local conflicts = {}
  if type(envCatalog) ~= "table" or type(envCatalog.items) ~= "table" then
    return {
      ok = false,
      conflicts = { { field = "catalog", detail = "invalid_catalog" } },
    }
  end

  local seenRawIds = {}
  local seenProductIds = {}
  local seenCommodityIds = {}

  for _, businessId in ipairs(commerce_catalog.ORDERED_BUSINESS_IDS) do
    local item = envCatalog.items[businessId]
    if item then
      if is_non_empty_string(item.rawId) then
        if seenRawIds[item.rawId] then
          conflicts[#conflicts + 1] = {
            field = "rawId",
            value = item.rawId,
            firstBusinessId = seenRawIds[item.rawId],
            duplicateBusinessId = businessId,
          }
        else
          seenRawIds[item.rawId] = businessId
        end
      end

      if is_non_empty_string(item.productId) then
        if seenProductIds[item.productId] then
          conflicts[#conflicts + 1] = {
            field = "productId",
            value = item.productId,
            firstBusinessId = seenProductIds[item.productId],
            duplicateBusinessId = businessId,
          }
        else
          seenProductIds[item.productId] = businessId
        end
      end

      if is_positive_integer(item.commodityId) then
        if seenCommodityIds[item.commodityId] then
          conflicts[#conflicts + 1] = {
            field = "commodityId",
            value = item.commodityId,
            firstBusinessId = seenCommodityIds[item.commodityId],
            duplicateBusinessId = businessId,
          }
        else
          seenCommodityIds[item.commodityId] = businessId
        end
      end
    end
  end

  return {
    ok = #conflicts == 0,
    conflicts = conflicts,
  }
end

function commerce_catalog.get_same_price_groups()
  local bucketMap = {}
  local buckets = {}

  for _, businessId in ipairs(commerce_catalog.ORDERED_BUSINESS_IDS) do
    local item = DEFAULT_ITEMS[businessId]
    local key = string.format("%s:%d", item.currency, item.price)
    local bucket = bucketMap[key]
    if not bucket then
      bucket = {
        key = key,
        currency = item.currency,
        currencyCode = item.currencyCode,
        price = item.price,
        businessIds = {},
      }
      bucketMap[key] = bucket
      buckets[#buckets + 1] = bucket
    end
    bucket.businessIds[#bucket.businessIds + 1] = businessId
  end

  local groups = {}
  for _, bucket in ipairs(buckets) do
    if #bucket.businessIds >= 2 then
      groups[#groups + 1] = bucket
    end
  end

  -- 固定排序：先 GOLD 后 GALLERY，同币种按实付价升序。
  table.sort(groups, function(a, b)
    if a.currencyCode ~= b.currencyCode then
      return a.currencyCode > b.currencyCode
    end
    return a.price < b.price
  end)

  return groups
end

function commerce_catalog.compute_catalog_totals()
  local totals = {
    itemCount = 0,
    goldItemCount = 0,
    goldTotalPrice = 0,
    galleryItemCount = 0,
    galleryTotalPrice = 0,
    totalBerries = 0,
    totalDiamonds = 0,
    skinCount = 0,
    skinDiamondTotalPrice = 0,
    permanentItemCount = 0,
    amountItemCount = 0,
  }

  for _, businessId in ipairs(commerce_catalog.ORDERED_BUSINESS_IDS) do
    local item = DEFAULT_ITEMS[businessId]
    totals.itemCount = totals.itemCount + 1

    if item.currencyCode == commerce_catalog.CURRENCY_TYPES.GOLD then
      totals.goldItemCount = totals.goldItemCount + 1
      totals.goldTotalPrice = totals.goldTotalPrice + item.price
    elseif item.currencyCode == commerce_catalog.CURRENCY_TYPES.GALLERY then
      totals.galleryItemCount = totals.galleryItemCount + 1
      totals.galleryTotalPrice = totals.galleryTotalPrice + item.price
    end

    if item.berryPerUnit then
      totals.totalBerries = totals.totalBerries + item.berryPerUnit
    end
    if item.diamondPerUnit then
      totals.totalDiamonds = totals.totalDiamonds + item.diamondPerUnit
    end
    if item.category == commerce_catalog.CATEGORIES.SKIN then
      totals.skinCount = totals.skinCount + 1
      totals.skinDiamondTotalPrice = totals.skinDiamondTotalPrice + (item.diamondPrice or 0)
    end

    if item.consumptionMode == commerce_catalog.CONSUMPTION_MODES.PERMANENT then
      totals.permanentItemCount = totals.permanentItemCount + 1
    elseif item.consumptionMode == commerce_catalog.CONSUMPTION_MODES.AMOUNT then
      totals.amountItemCount = totals.amountItemCount + 1
    end
  end

  return totals
end

return commerce_catalog
