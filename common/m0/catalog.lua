-- 不变式：严禁按展示名匹配商品；未分配的正式编号（rawId/productId/commodityId）保持 nil 待核，绝不猜测占位。
local catalog = {}

catalog.BUSINESS_IDS = {
  AUTO_AIM = "auto_aim",
  DIAMOND_100 = "diamond_100",
}

catalog.ORDERED_BUSINESS_IDS = {}
catalog.REVIVE_COUNT_FIELDS = { revive_now = "reviveNow", revive_safe = "reviveSafe" }

-- 数值与 EggyAPI Enums.CurrencyType / Enums.ConsumptionMode / Enums.GoodsStatus 对齐，纯规则层不直接引用引擎全局。
catalog.CURRENCY_TYPES = {
  GALLERY = 0,
  GOLD = 1,
}

catalog.CURRENCY_NAMES = {
  [0] = "GALLERY",
  [1] = "GOLD",
}

catalog.CONSUMPTION_MODES = {
  PERMANENT = 0,
  AMOUNT = 1,
  TIME = 2,
}

catalog.GOODS_STATUS = {
  PendingApproval = 0,
  Pending = 1,
  InProgress = 2,
  Normal = 3,
  ReviewFail = 4,
  Ban = 5,
  Deleted = 6,
  Offshelf = 7,
}

local DEFAULT_ITEMS = {}

local function register(id, name, price, limit, options)
  local item = options or {}
  item.businessId = id
  item.name = name
  item.currency = item.currency or "GOLD"
  item.currencyCode = catalog.CURRENCY_TYPES[item.currency]
  item.price = price
  item.permanentLimit = limit
  item.consumptionMode = limit == 1 and catalog.CONSUMPTION_MODES.PERMANENT or catalog.CONSUMPTION_MODES.AMOUNT
  item.batchLimit = 1
  item.quantity = 1
  item.visible = true
  DEFAULT_ITEMS[id] = item
  catalog.ORDERED_BUSINESS_IDS[#catalog.ORDERED_BUSINESS_IDS + 1] = id
end

register("auto_aim", "自瞄", 20, 1)
register("diamond_100", "100钻石", 100, 5, { currency = "GALLERY", diamondPerUnit = 100 })
register("starter_pack", "新手礼包", 5, 1, { pack = true, beriPerUnit = 150 })
register("ship_pack", "钻石战舰礼包", 120, 1, { pack = true, diamondPerUnit = 6800 })
register("berry_50", "50万贝里", 5, 999, { beriPerUnit = 50 })
register("berry_200", "200万贝里", 18, 999, { beriPerUnit = 200 })
register("berry_600", "600万贝里", 48, 999, { beriPerUnit = 600 })
register("berry_2000", "2000万贝里", 96, 999, { beriPerUnit = 2000 })
register("diamond_200", "200钻石", 10, 99, { diamondPerUnit = 200 })
register("diamond_500", "500钻石", 18, 99, { diamondPerUnit = 500 })
register("diamond_1500", "1500钻石", 48, 99, { diamondPerUnit = 1500 })
register("diamond_3000", "3000钻石", 88, 99, { diamondPerUnit = 3000 })
register("revive_now", "立即复活", 100, 0, { currency = "GALLERY" })
register("revive_safe", "免惩罚复活", 5, 0)

local skinNames = {
  "前进梅丽号", "千里阳光号", "奥罗·杰克逊号", "莫比迪克号", "红色势力号",
  "黑珍珠号", "飞翔的荷兰人号", "安妮女王复仇号", "沉默玛丽号", "努力号",
}
for index, name in ipairs(skinNames) do
  local premium = index > 5
  register(string.format("skin_%02d", index), name, premium and 298 or 198, 1, {
    diamondPrice = premium and 9800 or 6800,
  })
end

catalog.ENVIRONMENT_BINDINGS = { studio_test = {}, server_test = {}, production = {} }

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

local function clone_item(base, envBinding, overrideBinding)
  local merged = {
    businessId = base.businessId,
    name = base.name,
    pack = base.pack,
    diamondPrice = base.diamondPrice,
    beriPerUnit = base.beriPerUnit,
    currency = base.currency,
    currencyCode = base.currencyCode,
    price = base.price,
    diamondPerUnit = base.diamondPerUnit,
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

function catalog.valid_shop_action(action, id)
  local item = DEFAULT_ITEMS[id]
  if action == "show_pack" then return item ~= nil and item.pack == true end
  if id == "default" then return action == "equip_skin" end
  return item ~= nil and item.diamondPrice ~= nil and (action == "buy_skin" or action == "equip_skin")
end

function catalog.is_valid_business_id(businessId)
  return DEFAULT_ITEMS[businessId] ~= nil
end

function catalog.get_default_item(businessId)
  local base = DEFAULT_ITEMS[businessId]
  if not base then
    return nil
  end
  return clone_item(base, nil, nil)
end

function catalog.build_environment_catalog(environment, overrideBindings)
  local envName = is_non_empty_string(environment) and environment or "studio_test"
  local envDefaults = catalog.ENVIRONMENT_BINDINGS[envName] or {}
  local overrides = type(overrideBindings) == "table" and overrideBindings or {}

  local items = {}
  for _, businessId in ipairs(catalog.ORDERED_BUSINESS_IDS) do
    local base = DEFAULT_ITEMS[businessId]
    items[businessId] = clone_item(base, envDefaults[businessId], overrides[businessId])
  end

  return {
    environment = envName,
    orderedIds = { table.unpack(catalog.ORDERED_BUSINESS_IDS) },
    items = items,
  }
end

function catalog.find_by_business_id(envCatalog, businessId)
  if type(envCatalog) ~= "table" or type(envCatalog.items) ~= "table" then
    return nil
  end
  return envCatalog.items[businessId]
end

function catalog.find_by_commodity_id(envCatalog, commodityId)
  if type(envCatalog) ~= "table" or type(envCatalog.items) ~= "table" or not is_positive_integer(commodityId) then
    return nil
  end
  for _, businessId in ipairs(catalog.ORDERED_BUSINESS_IDS) do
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

function catalog.find_by_goods_id(envCatalog, goodsId)
  if type(envCatalog) ~= "table" or type(envCatalog.items) ~= "table" or not is_non_empty_string(goodsId) then
    return nil, nil
  end
  for _, businessId in ipairs(catalog.ORDERED_BUSINESS_IDS) do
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

function catalog.is_binding_ready_for_runtime(item)
  return type(item) == "table"
    and is_non_empty_string(item.rawId)
    and is_positive_integer(item.commodityId)
    and type(item.commodityInfos) == "table"
    and #item.commodityInfos > 0
end

return catalog
