-- M0 两件样品商品的业务目录配置（纯 Lua，零引擎依赖）。
-- 不变式：严禁按展示名匹配商品；未分配的正式编号（rawId/productId/commodityId）保持 nil 待核，绝不猜测占位。
local catalog = {}

catalog.BUSINESS_IDS = {
  AUTO_AIM = "auto_aim",
  DIAMOND_100 = "diamond_100",
}

catalog.ORDERED_BUSINESS_IDS = {
  catalog.BUSINESS_IDS.AUTO_AIM,
  catalog.BUSINESS_IDS.DIAMOND_100,
}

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

local DEFAULT_ITEMS = {
  [catalog.BUSINESS_IDS.AUTO_AIM] = {
    businessId = catalog.BUSINESS_IDS.AUTO_AIM,
    currency = "GOLD",
    currencyCode = catalog.CURRENCY_TYPES.GOLD,
    price = 20,
    consumptionMode = catalog.CONSUMPTION_MODES.PERMANENT,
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
  [catalog.BUSINESS_IDS.DIAMOND_100] = {
    businessId = catalog.BUSINESS_IDS.DIAMOND_100,
    currency = "GALLERY",
    currencyCode = catalog.CURRENCY_TYPES.GALLERY,
    price = 100,
    diamondPerUnit = 100,
    consumptionMode = catalog.CONSUMPTION_MODES.AMOUNT,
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
}

-- 按环境登记的本图绑定表；正式编号未分配前显式留 nil 待核。
catalog.ENVIRONMENT_BINDINGS = {
  studio_test = {
    auto_aim = { rawId = nil, productId = nil, commodityId = nil, commodityInfos = {} },
    diamond_100 = { rawId = nil, productId = nil, commodityId = nil, commodityInfos = {} },
  },
  server_test = {
    auto_aim = { rawId = nil, productId = nil, commodityId = nil, commodityInfos = {} },
    diamond_100 = { rawId = nil, productId = nil, commodityId = nil, commodityInfos = {} },
  },
  production = {
    auto_aim = { rawId = nil, productId = nil, commodityId = nil, commodityInfos = {} },
    diamond_100 = { rawId = nil, productId = nil, commodityId = nil, commodityInfos = {} },
  },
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

local function clone_item(base, envBinding, overrideBinding)
  local merged = {
    businessId = base.businessId,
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
    orderedIds = { catalog.BUSINESS_IDS.AUTO_AIM, catalog.BUSINESS_IDS.DIAMOND_100 },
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
