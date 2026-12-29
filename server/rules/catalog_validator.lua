-- 服务端商品目录运行时 GetGoods() 校验、开窗前置校验与编辑态回读漂移对比（纯 Lua，零引擎依赖）。
-- 不变式：严禁按展示名回退匹配；未通过价格、币种、可见性、道具内容或限购校验的商品一律禁止打开购买面板。
local catalog = require("common.core.catalog")
local constants = require("common.core.constants")

local catalog_validator = {}

local function is_non_empty_string(value)
  return type(value) == "string" and #value > 0
end

local function is_positive_integer(value)
  return type(value) == "number" and math.type(value) == "integer" and value >= 1
end

local function add_error(list, code, detail)
  list[#list + 1] = {
    code = code,
    detail = detail,
  }
end

local function normalize_commodity_infos(rawList)
  local normalized = {}
  if type(rawList) ~= "table" then
    return normalized
  end
  for index = 1, #rawList do
    local entry = rawList[index]
    if type(entry) == "table" then
      local cId = entry.CommodityId or entry.commodityId
      local cNum = entry.CommodityNum or entry.commodityNum
      normalized[#normalized + 1] = {
        commodityId = cId,
        commodityNum = cNum,
      }
    end
  end
  return normalized
end

local function commodity_infos_equal(expected, actual)
  if #expected ~= #actual or #expected == 0 then
    return false
  end
  for index = 1, #expected do
    if expected[index].commodityId ~= actual[index].commodityId
      or expected[index].commodityNum ~= actual[index].commodityNum then
      return false
    end
  end
  return true
end

local function extract_price_for_currency(priceTable, currencyCode)
  if type(priceTable) ~= "table" then
    return nil, false
  end
  if priceTable[currencyCode] ~= nil then
    return priceTable[currencyCode], true
  end
  return nil, false
end

local function has_any_price_entry(priceTable)
  return type(priceTable) == "table" and next(priceTable) ~= nil
end

local function is_status_allowed(status, environment, options)
  if status == nil or status == catalog.GOODS_STATUS.Normal then
    return true
  end
  if type(options) ~= "table" or options.allowDraftStatus ~= true then
    return false
  end
  return status == catalog.GOODS_STATUS.PendingApproval
    or (environment == "studio_test" and status == catalog.GOODS_STATUS.Pending)
end

local function find_runtime_goods_by_item(runtimeGoods, item)
  if type(runtimeGoods) ~= "table" or type(item) ~= "table" or not is_non_empty_string(item.rawId) then
    return nil
  end
  local direct = runtimeGoods[item.rawId]
  if type(direct) == "table" then
    return direct
  end
  for index = 1, #runtimeGoods do
    local candidate = runtimeGoods[index]
    if type(candidate) == "table" and candidate.RawId == item.rawId then
      return candidate
    end
  end
  return nil
end

function catalog_validator.validate_runtime_item(envCatalog, runtimeGoods, businessId, options)
  local errors = {}
  local warnings = {}
  local item = catalog.find_by_business_id(envCatalog, businessId)
  if not item then
    add_error(errors, "unknown_business_id", tostring(businessId))
    return {
      ok = false,
      businessId = businessId,
      errors = errors,
      warnings = warnings,
    }
  end

  if not is_non_empty_string(item.rawId) then
    add_error(errors, "missing_raw_id_binding", "rawId unassigned")
  end
  if not is_positive_integer(item.commodityId) or type(item.commodityInfos) ~= "table" or #item.commodityInfos == 0 then
    add_error(errors, "missing_commodity_id_binding", "commodityId unassigned")
  end
  if #errors > 0 then
    return {
      ok = false,
      businessId = businessId,
      rawId = item.rawId,
      commodityId = item.commodityId,
      errors = errors,
      warnings = warnings,
    }
  end

  local goodsInfo = find_runtime_goods_by_item(runtimeGoods, item)
  if not goodsInfo then
    add_error(errors, "goods_not_found", item.rawId)
    return {
      ok = false,
      businessId = businessId,
      rawId = item.rawId,
      commodityId = item.commodityId,
      errors = errors,
      warnings = warnings,
    }
  end

  if goodsInfo.RawId ~= nil and goodsInfo.RawId ~= item.rawId then
    add_error(errors, "raw_id_mismatch", tostring(goodsInfo.RawId))
  end

  if is_non_empty_string(item.productId) then
    if goodsInfo.ProductId ~= item.productId then
      add_error(errors, "product_id_mismatch", tostring(goodsInfo.ProductId))
    end
  else
    warnings[#warnings + 1] = {
      code = "product_id_unassigned",
      observedProductId = is_non_empty_string(goodsInfo.ProductId) and goodsInfo.ProductId or nil,
    }
  end

  local actualPrice, hasExpectedCurrency = extract_price_for_currency(goodsInfo.Price, item.currencyCode)
  if not hasExpectedCurrency then
    if has_any_price_entry(goodsInfo.Price) then
      add_error(errors, "currency_mismatch", item.currency)
    else
      add_error(errors, "price_missing", item.currency)
    end
  elseif actualPrice ~= item.price then
    add_error(errors, "price_mismatch", string.format("expected=%s actual=%s", tostring(item.price), tostring(actualPrice)))
  end

  if goodsInfo.Visible ~= item.visible then
    add_error(errors, "visibility_mismatch", tostring(goodsInfo.Visible))
  end
  if goodsInfo.IsForSale == false and item.visible == true then
    add_error(errors, "not_for_sale", "IsForSale=false")
  end
  if not is_status_allowed(goodsInfo.Status, envCatalog.environment, options) then
    add_error(errors, "status_invalid", tostring(goodsInfo.Status))
  end

  local actualInfos = normalize_commodity_infos(goodsInfo.CommodityInfos)
  if not commodity_infos_equal(item.commodityInfos, actualInfos) then
    add_error(errors, "commodity_infos_mismatch", "commodity id or quantity mismatch")
  end

  if goodsInfo.PurchaseLimit ~= item.permanentLimit then
    add_error(
      errors,
      "purchase_limit_mismatch",
      string.format("expected=%s actual=%s", tostring(item.permanentLimit), tostring(goodsInfo.PurchaseLimit))
    )
  end

  if item.purchaseLimitType ~= nil and goodsInfo.PurchaseLimitType ~= item.purchaseLimitType then
    add_error(
      errors,
      "purchase_limit_type_mismatch",
      string.format("expected=%s actual=%s", tostring(item.purchaseLimitType), tostring(goodsInfo.PurchaseLimitType))
    )
  end

  if goodsInfo.BatchLimit ~= item.batchLimit then
    add_error(
      errors,
      "batch_limit_mismatch",
      string.format("expected=%s actual=%s", tostring(item.batchLimit), tostring(goodsInfo.BatchLimit))
    )
  end

  return {
    ok = #errors == 0,
    businessId = businessId,
    rawId = item.rawId,
    productId = is_non_empty_string(goodsInfo.ProductId) and goodsInfo.ProductId or item.productId,
    commodityId = item.commodityId,
    price = actualPrice,
    currency = item.currency,
    permanentLimit = goodsInfo.PurchaseLimit,
    batchLimit = goodsInfo.BatchLimit,
    visible = goodsInfo.Visible == true,
    errors = errors,
    warnings = warnings,
  }
end

function catalog_validator.validate_runtime_catalog(envCatalog, runtimeGoods, options)
  local itemReports = {}
  local allOk = true
  for _, businessId in ipairs(catalog.ORDERED_BUSINESS_IDS) do
    local res = catalog_validator.validate_runtime_item(envCatalog, runtimeGoods, businessId, options)
    itemReports[businessId] = res
    if not res.ok then
      allOk = false
    end
  end
  return {
    ok = allOk,
    environment = type(envCatalog) == "table" and envCatalog.environment or nil,
    items = itemReports,
  }
end

function catalog_validator.validate_open_panel(params)
  assert(type(params) == "table", "params must be a table")
  local businessId = params.businessId
  local item = catalog.find_by_business_id(params.envCatalog, businessId)
  if not item then
    return {
      allowed = false,
      businessId = businessId,
      reason = constants.REJECT_REASON.CATALOG_INVALID,
      errors = { { code = "unknown_business_id", detail = tostring(businessId) } },
    }
  end

  local accountState = type(params.accountState) == "table" and params.accountState or {}
  if accountState.recovering == true or accountState.verifying == true or accountState.queryFailed == true then
    return {
      allowed = false,
      businessId = businessId,
      rawId = item.rawId,
      reason = constants.REJECT_REASON.SHOP_VERIFYING,
    }
  end

  local creditedCount = tonumber(accountState.creditedCount) or 0
  if accountState.owned or (businessId == catalog.BUSINESS_IDS.AUTO_AIM and accountState.autoAimOwned == true) then
    return {
      allowed = false,
      businessId = businessId,
      rawId = item.rawId,
      reason = constants.REJECT_REASON.PURCHASE_LIMIT_REACHED,
    }
  end
  if item.permanentLimit > 0 and creditedCount >= item.permanentLimit then
    return {
      allowed = false,
      businessId = businessId,
      rawId = item.rawId,
      reason = constants.REJECT_REASON.PURCHASE_LIMIT_REACHED,
    }
  end

  local runtimeCheck = catalog_validator.validate_runtime_item(
    params.envCatalog,
    params.runtimeGoods,
    businessId,
    params.options
  )
  if not runtimeCheck.ok then
    return {
      allowed = false,
      businessId = businessId,
      rawId = item.rawId,
      reason = constants.REJECT_REASON.CATALOG_INVALID,
      errors = runtimeCheck.errors,
    }
  end

  return {
    allowed = true,
    businessId = businessId,
    rawId = runtimeCheck.rawId,
    productId = runtimeCheck.productId,
    commodityId = runtimeCheck.commodityId,
    showTimeSeconds = constants.SHOP_DEFAULT_PANEL_SHOW_TIME_SECONDS,
  }
end

local function find_editor_goods(editorGoodsList, rawId)
  if type(editorGoodsList) ~= "table" or not is_non_empty_string(rawId) then
    return nil
  end
  if type(editorGoodsList[rawId]) == "table" then
    return editorGoodsList[rawId]
  end
  for index = 1, #editorGoodsList do
    local entry = editorGoodsList[index]
    if type(entry) == "table" and (entry.RawId == rawId or entry.rawId == rawId) then
      return entry
    end
  end
  return nil
end

local function find_editor_commodity(editorCommodityList, commodityId)
  if type(editorCommodityList) ~= "table" or not is_positive_integer(commodityId) then
    return nil
  end
  if type(editorCommodityList[commodityId]) == "table" then
    return editorCommodityList[commodityId]
  end
  for index = 1, #editorCommodityList do
    local entry = editorCommodityList[index]
    if type(entry) == "table" and (entry.CommodityId == commodityId or entry.commodityId == commodityId) then
      return entry
    end
  end
  return nil
end

local function add_drift(drifts, businessId, code, expected, actual)
  drifts[#drifts + 1] = {
    businessId = businessId,
    code = code,
    expected = expected,
    actual = actual,
  }
end

function catalog_validator.cross_check_editor_snapshot(params)
  assert(type(params) == "table", "params must be a table")
  local envCatalog = params.envCatalog
  local runtimeGoods = params.runtimeGoods
  local editorGoodsList = params.editorGoodsList
  local editorCommodityList = params.editorCommodityList

  local drifts = {}
  local itemReports = {}

  for _, businessId in ipairs(catalog.ORDERED_BUSINESS_IDS) do
    local item = catalog.find_by_business_id(envCatalog, businessId)
    local runtimeRes = catalog_validator.validate_runtime_item(envCatalog, runtimeGoods, businessId, params.options)
    local itemDrifts = {}

    local function record_drift(code, expected, actual)
      add_drift(drifts, businessId, code, expected, actual)
      add_drift(itemDrifts, businessId, code, expected, actual)
    end

    if not runtimeRes.ok then
      for _, err in ipairs(runtimeRes.errors) do
        record_drift("runtime_" .. err.code, "valid", err.detail)
      end
    end

    if item and is_non_empty_string(item.rawId) then
      local editorGoods = find_editor_goods(editorGoodsList, item.rawId)
      local rtGoods = find_runtime_goods_by_item(runtimeGoods, item)
      if not editorGoods then
        record_drift("editor_goods_missing", item.rawId, nil)
      else
        local editorPrice, hasCurrency = extract_price_for_currency(editorGoods.Price, item.currencyCode)
        local runtimePrice = rtGoods and extract_price_for_currency(rtGoods.Price, item.currencyCode) or nil
        if not hasCurrency then
          record_drift("editor_currency_drift", item.currency, "missing")
        elseif editorPrice ~= item.price or (runtimePrice ~= nil and editorPrice ~= runtimePrice) then
          record_drift("editor_runtime_price_drift", runtimePrice or item.price, editorPrice)
        end

        if editorGoods.Visible ~= item.visible or (rtGoods and editorGoods.Visible ~= rtGoods.Visible) then
          record_drift("editor_runtime_visibility_drift", rtGoods and rtGoods.Visible or item.visible, editorGoods.Visible)
        end

        if editorGoods.PurchaseLimit ~= item.permanentLimit
          or (rtGoods and editorGoods.PurchaseLimit ~= rtGoods.PurchaseLimit) then
          record_drift(
            "editor_runtime_purchase_limit_drift",
            rtGoods and rtGoods.PurchaseLimit or item.permanentLimit,
            editorGoods.PurchaseLimit
          )
        end

        local rtLimitType = rtGoods and rtGoods.PurchaseLimitType or nil
        local editorLimitType = editorGoods.PurchaseLimitType
        if (item.purchaseLimitType ~= nil and editorLimitType ~= item.purchaseLimitType)
          or ((rtLimitType ~= nil or editorLimitType ~= nil) and rtLimitType ~= editorLimitType) then
          record_drift(
            "editor_runtime_purchase_limit_type_drift",
            item.purchaseLimitType ~= nil and item.purchaseLimitType or rtLimitType,
            editorLimitType
          )
        end

        if editorGoods.BatchLimit ~= item.batchLimit
          or (rtGoods and editorGoods.BatchLimit ~= rtGoods.BatchLimit) then
          record_drift(
            "editor_runtime_batch_limit_drift",
            rtGoods and rtGoods.BatchLimit or item.batchLimit,
            editorGoods.BatchLimit
          )
        end

        local editorInfos = normalize_commodity_infos(editorGoods.CommodityInfos)
        if not commodity_infos_equal(item.commodityInfos, editorInfos) then
          record_drift("editor_commodity_infos_drift", item.commodityInfos, editorInfos)
        end
      end
    end

    if item and is_positive_integer(item.commodityId) then
      local editorCommodity = find_editor_commodity(editorCommodityList, item.commodityId)
      if not editorCommodity then
        record_drift("editor_commodity_missing", item.commodityId, nil)
      else
        local mode = editorCommodity.ConsumptionMode
        if mode == nil then
          mode = editorCommodity.consumptionMode
        end
        if mode ~= item.consumptionMode then
          record_drift("editor_commodity_mode_drift", item.consumptionMode, mode)
        end
      end
    end

    itemReports[businessId] = {
      ok = #itemDrifts == 0,
      runtimeOk = runtimeRes.ok,
      drifts = itemDrifts,
    }
  end

  return {
    ok = #drifts == 0,
    drifts = drifts,
    items = itemReports,
  }
end

return catalog_validator
