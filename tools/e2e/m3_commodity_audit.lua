-- 编辑态用 exec --platform editor --expect-edit-mode --file 回读，离线核对见 docs/monetization.md。
if _ENV.editor then
  local service = _ENV.editor:GetService("CommodityService")
  local snapshot = {}
  -- 编辑态文档提示部分模板的数字 Icon 会使 GetCommodityList 在 SDK 类型校验时抛错。
  local function read(method, fields)
    local ok, rows = pcall(service[method], service)
    if not ok or type(rows) ~= "table" then
      snapshot.errors = snapshot.errors or {}
      snapshot.errors[method] = ok and "invalid_list" or rows
      return nil
    end
    local result = {}
    for index, row in pairs(rows) do
      local entry = {}
      for _, key in ipairs(fields) do
        entry[key] = row[key]
      end
      result[index] = entry
    end
    return result
  end
  snapshot.goods = read("GetGoodsList", {
    "RawId", "CommodityInfos", "GetType", "BuyCoinId", "BuyCoinNum", "Discount", "PurchaseLimit",
    "PurchaseLimitType", "BatchLimit", "Visible", "ShowInMall", "Status", "Icon",
  })
  snapshot.commodities = read("GetCommodityList", {
    "Eid", "Price", "CurrencyType", "PurchaseLimit", "ConsumptionMode", "ActiveUse",
  })
  return snapshot
end

local catalog = require("common.domain.commerce_catalog")
local images = require("common.assets.custom_image_manifest")
local audit = {}
local COIN_PURCHASE = 1 -- EggyAPI 的 Enums.GoodsGetType.Coin

local function exact_array(rows, count)
  if type(rows) ~= "table" then return false end
  local size = 0
  for key in pairs(rows) do
    if math.type(key) ~= "integer" or key < 1 or key > count then return false end
    size = size + 1
  end
  return size == count
end

local function index_by(rows, field)
  if not exact_array(rows, #catalog.ORDERED_BUSINESS_IDS) then return nil end
  local result = {}
  for _, row in ipairs(rows) do
    if type(row) ~= "table" then return nil end
    local key = row[field]
    if field == "RawId" then
      if type(key) ~= "string" or not key:find("%S") then return nil end
    elseif math.type(key) ~= "integer" or key < 1 then
      return nil
    end
    if result[key] then return nil end
    result[key] = row
  end
  return result
end

local function complete_bindings(bindings, goods, commodities)
  if type(bindings) ~= "table" then return false end
  for id in pairs(bindings) do
    if not catalog.is_valid_business_id(id) then return false end
  end
  for _, id in ipairs(catalog.ORDERED_BUSINESS_IDS) do
    local row = bindings[id]
    if type(row) ~= "table" or math.type(row.commodityId) ~= "integer"
      or not goods[row.rawId] or not commodities[row.commodityId] then
      return false
    end
  end
  return catalog.validate_unique_bindings({ items = bindings }).ok
end

local function blocked(reason)
  return { ok = false, matched = 0, errors = { reason } }
end

local function check_item(errors, item, product, commodity, proof)
  local before = #errors
  local function expect(field, valid)
    if not valid then errors[#errors + 1] = item.businessId .. "." .. field end
  end

  local infos = product.CommodityInfos
  local info = exact_array(infos, 1) and infos[1]
  expect("CommodityInfos", type(info) == "table" and info.CommodityId == commodity.Eid
    and info.CommodityNum == item.quantity)
  -- 编辑态只认直接定价，折扣系数无法证明运行时折后价及其取整方式。
  expect("GetType", product.GetType == COIN_PURCHASE)
  expect("BuyCoinId", product.BuyCoinId == proof.coinIds[item.currency])
  expect("BuyCoinNum", product.BuyCoinNum == item.price)
  expect("Discount", product.Discount == 1)
  expect("CurrencyType", commodity.CurrencyType == item.currencyCode)
  expect("Price", commodity.Price == item.price)
  expect("Goods.PurchaseLimit", product.PurchaseLimit == item.permanentLimit)
  expect("Commodity.PurchaseLimit", commodity.PurchaseLimit == item.permanentLimit)
  expect("PurchaseLimitType", math.type(product.PurchaseLimitType) == "integer"
    and (item.permanentLimit == 0 or product.PurchaseLimitType == proof.permanentLimitType))
  expect("BatchLimit", product.BatchLimit == item.batchLimit)
  expect("ConsumptionMode", commodity.ConsumptionMode == item.consumptionMode)
  expect("ActiveUse", commodity.ActiveUse == false)
  expect("Visible", type(product.Visible) == "boolean")
  expect("ShowInMall", type(product.ShowInMall) == "boolean")
  expect("Status", math.type(product.Status) == "integer")
  if item.skinKey then
    local uri = images["icon_goods_" .. item.skinKey]
    expect("Icon", type(uri) == "string" and uri:match("^custom://%S+$") and product.Icon == uri)
  end
  if #errors == before then return info end
end

function audit.check(reply, proof)
  if type(reply) ~= "table" or reply.success ~= true or reply.execution_mode ~= "sync_eval"
    or reply.result_truncated or type(reply.result) ~= "table" or reply.result.errors then
    return blocked("receipt")
  end

  local snapshot = reply.result
  local goods = index_by(snapshot.goods, "RawId")
  if not goods then return blocked("goods") end
  local commodities = index_by(snapshot.commodities, "Eid")
  if not commodities then return blocked("commodities") end
  if type(proof) ~= "table" or not complete_bindings(proof.bindings, goods, commodities) then
    return blocked("bindings")
  end

  -- 编辑态 BuyCoinId 是支付货币 ID，公开合同未声明它与 CurrencyType 枚举同值。
  local coins = proof.coinIds
  if type(coins) ~= "table" or math.type(coins.GOLD) ~= "integer"
    or math.type(coins.GALLERY) ~= "integer" or coins.GOLD == coins.GALLERY then
    return blocked("coinIds")
  end

  if math.type(proof.permanentLimitType) ~= "integer" then return blocked("permanentLimitType") end

  local report = { errors = {}, visibility = {}, matched = 0 }
  local bindings = {}
  for _, id in ipairs(catalog.ORDERED_BUSINESS_IDS) do
    local expected = proof.bindings[id]
    local product = goods[expected.rawId]
    local commodity = commodities[expected.commodityId]
    local item = catalog.get_default_item(id)
    local info = check_item(report.errors, item, product, commodity, proof)
    report.visibility[id] = { visible = product.Visible, showInMall = product.ShowInMall, status = product.Status }
    if info then
      bindings[id] = {
        rawId = product.RawId,
        commodityId = commodity.Eid,
        commodityInfos = { { commodityId = info.CommodityId, commodityNum = info.CommodityNum } },
        purchaseLimitType = product.PurchaseLimitType,
        visible = product.Visible,
      }
      report.matched = report.matched + 1
    end
  end
  report.ok = report.matched == #catalog.ORDERED_BUSINESS_IDS
  if report.ok then report.bindings = bindings end
  return report
end

if ... == "tools.e2e.m3_commodity_audit" then return audit end

local json = require("dkjson")
local seam = require("tools.seam")

local function read_json(path)
  local content = seam.read_file(path)
  if not content then return nil end
  local text = seam.strip_utf8_bom(content)
  local data, pos, err = json.decode(text, 1, json.null)
  if err or text:find("%S", pos) then return nil end
  return data
end

if #arg ~= 2 then
  io.stderr:write("用法：lua tools/e2e/m3_commodity_audit.lua <编辑态回执.json> <登记凭据.json>\n")
  os.exit(2)
end
local report = audit.check(read_json(arg[1]), read_json(arg[2]))
print(json.encode(report, { indent = true }))
os.exit(report.ok and 0 or 1)
