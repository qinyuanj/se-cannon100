local script = "tools/e2e/m3_commodity_audit.lua"

local json = require("dkjson")

local function editor_result(service)
  local editor = {
    GetService = function(_, name)
      assert.are.equal("CommodityService", name)
      return service
    end,
  }
  local env = { editor = editor, pcall = pcall, type = type, pairs = pairs, ipairs = ipairs,
    string = string, table = table, tostring = tostring, error = error }
  return assert(loadfile(script, "t", env))()
end

local function read_editor(service)
  local text = editor_result(service)
  assert.is_string(text)
  return (json.decode(text))
end

describe("M3 商业化编辑态回读", function()
  it("仅凭两个只读列表保留空商品和独立道具，允许先盘点后登记", function()
    local snapshot = read_editor({
      GetGoodsList = function() return {} end,
      GetCommodityList = function() return { { Eid = 37, ActiveUse = false, Name = "展示", Tags = {} } } end,
    })
    assert.are.same({ goods = {}, commodities = { { Eid = 37, ActiveUse = false } } }, snapshot)
  end)

  it("区分编辑器列表接口异常与空目录，保留另一路成功回读", function()
    local snapshot = read_editor({
      GetGoodsList = function() return { { RawId = "fixture" } } end,
      GetCommodityList = function() error("field 'Icon' got number, expected String") end,
    })
    assert.are.same({ { RawId = "fixture" } }, snapshot.goods)
    assert.is_nil(snapshot.commodities)
    assert.matches("Icon", snapshot.errors.GetCommodityList)
  end)
end)

local core = require("common.core.catalog")
local catalog = require("common.domain.commerce_catalog")
local assets = require("common.assets.official_catalog")
local fixture = require("tests.support.commodity_fixture")

local function full_receipt()
  -- 用旧目录的独立夹具构建编辑态返回值。币种 ID 和限购周期仅为本用例的对照数据。
  local source, runtime = fixture.shop_catalog()
  local proof = {
    bindings = {}, coinIds = { GOLD = 81, GALLERY = 82 },
    commodityCurrencies = { GOLD = 91, GALLERY = 92 }, permanentLimitType = 7,
  }
  local goods, commodities, rows = {}, {}, {}
  for _, id in ipairs(core.ORDERED_BUSINESS_IDS) do
    local item = core.get_default_item(id)
    local binding = source[id]
    local row = runtime[binding.rawId]
    local icon = assets.get_entry("icon_goods_" .. id)
    proof.bindings[id] = { rawId = binding.rawId, commodityId = binding.commodityId }
    goods[#goods + 1] = {
      RawId = row.RawId, Name = "同名", CommodityInfos = row.CommodityInfos,
      GetType = 1, BuyCoinId = proof.coinIds[item.currency], BuyCoinNum = row.Price[item.currencyCode],
      Discount = 1, PurchaseLimit = row.PurchaseLimit, BatchLimit = row.BatchLimit,
      PurchaseLimitType = row.PurchaseLimit == 0 and 0 or 7,
      Icon = icon and icon.assetUri, Visible = true, ShowInMall = false, Status = 0,
    }
    table.insert(commodities, 1, {
      Eid = binding.commodityId, Price = item.price, CurrencyType = proof.commodityCurrencies[item.currency],
      PurchaseLimit = item.permanentLimit, ConsumptionMode = item.consumptionMode, ActiveUse = false,
    })
    rows[id] = { goods = goods[#goods], commodity = commodities[1] }
  end
  local snapshot = { goods = goods, commodities = commodities }
  return { success = true, execution_mode = "sync_eval", result = snapshot }, proof, rows
end

local audit = require("tools.e2e.m3_commodity_audit")

local function rejected(reply, proof, reason)
  local report = audit.check(reply, proof)
  assert.is_false(report.ok, reason)
  assert.is_nil(report.bindings, reason)
  assert.are.same({ reason }, report.errors)
end

describe("M3 商品绑定候选表", function()
  it("同名乱序的 24 项凭双 ID 注入两个目录，保留显隐状态和未分配的正式编号", function()
    local reply, proof = full_receipt()
    local report = audit.check(reply, proof)
    assert.are.same({}, report.errors)
    assert.is_true(report.ok)
    assert.are.equal(24, report.matched)
    assert.are.same({ visible = true, showInMall = false, status = 0 }, report.visibility.diamond_3000)
    assert.are.same({
      rawId = "raw_diamond_100_001", commodityId = 10002,
      commodityInfos = { { commodityId = 10002, commodityNum = 1 } },
      purchaseLimitType = 7, visible = true,
    }, report.bindings.diamond_100)
    for _, consumer in ipairs({ catalog, core }) do
      local env = consumer.build_environment_catalog("studio_test", report.bindings)
      for _, id in ipairs(catalog.ORDERED_BUSINESS_IDS) do
        local item = env.items[id]
        assert.are.equal(proof.bindings[id].rawId, item.rawId)
        assert.are.equal(proof.bindings[id].commodityId, item.commodityInfos[1].commodityId)
        assert.is_nil(item.productId)
      end
    end
  end)

  it("单道具商品凭 0/0 和道具双币定价核准全部 24 项", function()
    local reply, proof, rows = full_receipt()
    proof.priceSource, proof.coinIds = "commodity", nil
    for _, goods in ipairs(reply.result.goods) do
      goods.BuyCoinId, goods.BuyCoinNum = 0, 0
    end
    local report = audit.check(reply, proof)
    assert.are.same({}, report.errors)
    assert.are.equal(24, report.matched)
    assert.is_true(report.ok)

    rows.berry_50.goods.BuyCoinId = nil
    rows.diamond_100.goods.BuyCoinNum = 100
    assert.are.same({ "berry_50.BuyCoinId", "diamond_100.BuyCoinNum" }, audit.check(reply, proof).errors)
  end)

  it("拒绝失败、异步、截断和缺少任一列表的回执", function()
    local reply, proof = full_receipt()
    reply.success = false
    rejected(reply, proof, "receipt")
    reply.success, reply.execution_mode = true, "execute_only"
    rejected(reply, proof, "receipt")
    reply.execution_mode, reply.result_truncated = "sync_eval", true
    rejected(reply, proof, "receipt")
    reply.result_truncated, reply.result.commodities = false, nil
    rejected(reply, proof, "commodities")
    reply.result = { goods = {}, commodities = {} }
    rejected(reply, proof, "goods")
  end)

  it("两份回读和人工登记必须各自完整且身份唯一，禁止靠名称、价格或序号补齐", function()
    local reply, proof = full_receipt()
    rejected(reply, nil, "bindings")
    local ids = proof.bindings
    local original = ids.auto_aim
    ids.auto_aim = nil
    rejected(reply, proof, "bindings")
    ids.auto_aim = ids.starter_pack
    rejected(reply, proof, "bindings")
    ids.auto_aim = { rawId = original.rawId, commodityId = ids.starter_pack.commodityId }
    rejected(reply, proof, "bindings")
    ids.auto_aim = { rawId = original.rawId, commodityId = ids.starter_pack.commodityId + 0.0 }
    rejected(reply, proof, "bindings")
    ids.auto_aim, ids.unknown = original, original
    rejected(reply, proof, "bindings")
    ids.unknown = nil

    local goods, commodities = reply.result.goods, reply.result.commodities
    goods[26] = goods[1]
    rejected(reply, proof, "goods")
    goods[26], goods[1].RawId = nil, goods[2].RawId
    rejected(reply, proof, "goods")
    goods[1].RawId = "unregistered"
    rejected(reply, proof, "bindings")
    goods[1].RawId, commodities[1].Eid = original.rawId, commodities[2].Eid
    rejected(reply, proof, "commodities")
    commodities[1].Eid = -1
    rejected(reply, proof, "commodities")
  end)

  it("同价 5 金豆错配、漏发、额外项和数量漂移都不给出部分绑定", function()
    local reply, proof, rows = full_receipt()
    local starter = rows.starter_pack.goods
    local actual = starter.CommodityInfos[1]
    for _, infos in ipairs({
      { { CommodityId = proof.bindings.berry_50.commodityId, CommodityNum = 1 } },
      {},
      { actual, [3] = actual },
      { { CommodityId = actual.CommodityId, CommodityNum = 2 } },
    }) do
      starter.CommodityInfos = infos
      rejected(reply, proof, "starter_pack.CommodityInfos")
    end
  end)

  it("实付 88 逐字段核对双表币种、价格、获取方式和折扣，未确认货币编码时阻断", function()
    local reply, proof, rows = full_receipt()
    local pack = rows.diamond_3000
    for _, mismatch in ipairs({
      { pack.goods, "BuyCoinNum", 150 },
      { pack.goods, "Discount", 0.58 },
      { pack.goods, "BuyCoinId", proof.coinIds.GALLERY },
      { pack.goods, "GetType", 2 },
      { pack.commodity, "CurrencyType", proof.coinIds.GOLD },
      { pack.commodity, "CurrencyType", catalog.CURRENCY_TYPES.GOLD },
      { pack.commodity, "Price", 87 },
    }) do
      local row, field, bad = table.unpack(mismatch)
      local original = row[field]
      row[field] = bad
      rejected(reply, proof, "diamond_3000." .. field)
      row[field] = original
    end
    local currencies = proof.commodityCurrencies
    proof.commodityCurrencies = nil
    rejected(reply, proof, "commodityCurrencies")
    proof.commodityCurrencies = { GOLD = currencies.GOLD, GALLERY = currencies.GOLD }
    rejected(reply, proof, "commodityCurrencies")
    proof.commodityCurrencies = currencies
    proof.coinIds.GOLD = proof.coinIds.GALLERY
    rejected(reply, proof, "coinIds")
    proof.coinIds = nil
    rejected(reply, proof, "coinIds")
  end)

  it("限购周期须有独立依据，两个列表的限购、道具消耗和复活主动使用都须一致", function()
    local reply, proof, rows = full_receipt()
    rows.revive_safe.commodity.ActiveUse = true
    rows.revive_now.commodity.ActiveUse = nil
    rows.auto_aim.commodity.ConsumptionMode = 1
    rows.starter_pack.goods.BatchLimit = 0
    rows.berry_50.commodity.PurchaseLimit = 0
    rows.diamond_100.goods.PurchaseLimit = 99
    rows.skin_10.goods.PurchaseLimitType = 0
    local report = audit.check(reply, proof)
    assert.are.same({
      "berry_50.Commodity.PurchaseLimit", "diamond_100.Goods.PurchaseLimit", "starter_pack.BatchLimit",
      "auto_aim.ConsumptionMode", "revive_now.ActiveUse", "revive_safe.ActiveUse", "skin_10.PurchaseLimitType",
    }, report.errors)
    assert.are.equal(17, report.matched)
    assert.is_nil(report.bindings)
    proof.permanentLimitType = nil
    rejected(reply, proof, "permanentLimitType")
  end)

  it("逐款比对已登记商店图，同价皮肤互换或缺图均失败", function()
    local reply, proof, rows = full_receipt()
    local first, second = rows.skin_01.goods, rows.skin_02.goods
    first.Icon, second.Icon = second.Icon, first.Icon
    rows.skin_10.goods.Icon = nil
    local report = audit.check(reply, proof)
    assert.are.same({ "skin_01.Icon", "skin_02.Icon", "skin_10.Icon" }, report.errors)
    assert.is_nil(report.bindings)
  end)

  it("区分平台明确隐藏与显隐字段缺失，防止候选表回落到目录默认值", function()
    local reply, proof, rows = full_receipt()
    rows.revive_now.goods.Visible = false
    assert.is_false(audit.check(reply, proof).bindings.revive_now.visible)
    rows.revive_now.goods.Visible = nil
    rows.berry_200.goods.Status = "0"
    rows.skin_02.goods.ShowInMall = nil
    local report = audit.check(reply, proof)
    assert.are.same({ "berry_200.Status", "revive_now.Visible", "skin_02.ShowInMall" }, report.errors)
    assert.is_nil(report.bindings)
  end)

  it("命令行从两份离线 JSON 输出审计报告，截断时非零退出且无绑定", function()
    local fs = require("tests.support.fs_fixture")
    local seam = require("tools.seam")
    local interpreter = require("tests.support.interpreter")
    local reply, proof = full_receipt()
    local snapshot = reply.result
    reply.result = editor_result({
      GetGoodsList = function() return snapshot.goods end,
      GetCommodityList = function() return snapshot.commodities end,
    })
    assert.is_string(reply.result)
    assert.is_nil(json.decode(reply.result).goods[1].Name)
    assert.are.equal("同名", snapshot.goods[1].Name)
    local dir = fs.temp_dir()
    local ok, err = pcall(function()
      local receipt_path, proof_path = dir .. "/reply.json", dir .. "/proof.json"
      fs.write_file(proof_path, json.encode(proof))
      local command = { argv = { interpreter.path(), script, receipt_path, proof_path }, cwd = fs.repo_root() }
      for _, truncated in ipairs({ false, true }) do
        reply.result_truncated = truncated
        fs.write_file(receipt_path, json.encode(reply))
        local code, output = seam.capture(command)
        local report = assert(json.decode(output))
        assert.are.equal(truncated and 1 or 0, code, output)
        assert.are.equal(not truncated, report.ok)
        assert.are.equal(not truncated, report.bindings ~= nil)
      end
    end)
    fs.rmrf(dir)
    if not ok then error(err) end
  end)
end)
