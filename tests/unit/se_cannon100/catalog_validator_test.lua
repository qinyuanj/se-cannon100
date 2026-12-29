local catalog = require("common.core.catalog")
local catalog_validator = require("server.rules.catalog_validator")

describe("common.m0.catalog 与 server.rules.catalog_validator", function()
  local function build_bound_catalog(environment)
    local bindings = require("tests.support.commodity_fixture").shop_catalog()
    bindings.auto_aim.productId = nil
    bindings.diamond_100.productId = nil
    return catalog.build_environment_catalog(environment or "studio_test", bindings)
  end

  local function build_valid_runtime_goods()
    local _, goods = require("tests.support.commodity_fixture").shop_catalog()
    goods.raw_auto_aim_001.Name = "自动瞄准（展示名可变）"
    goods.raw_auto_aim_001.ProductId = ""
    goods.raw_diamond_100_001.ProductId = ""
    goods.raw_diamond_100_001.PurchaseLimitType = 1
    return goods
  end

  it("默认配置按业务编号登记商品且未分配的正式编号保持 nil 待核", function()
    local envCatalog = catalog.build_environment_catalog("studio_test")
    assert.are.same({
      "auto_aim", "diamond_100", "starter_pack", "ship_pack",
      "berry_50", "berry_200", "berry_600", "berry_2000",
      "diamond_200", "diamond_500", "diamond_1500", "diamond_3000",
      "revive_now", "revive_safe",
      "skin_01", "skin_02", "skin_03", "skin_04", "skin_05",
      "skin_06", "skin_07", "skin_08", "skin_09", "skin_10",
    }, envCatalog.orderedIds)
    assert.are.same(envCatalog.orderedIds, catalog.ORDERED_BUSINESS_IDS)
    local gold, gallery, diamonds = 0, 0, 0
    for _, id in ipairs(envCatalog.orderedIds) do
      local item = envCatalog.items[id]
      assert.is_nil(item.rawId)
      assert.is_nil(item.commodityId)
      if item.currency == "GOLD" then gold = gold + item.price else gallery = gallery + item.price end
      diamonds = diamonds + (item.diamondPrice or 0)
    end
    assert.are.equal(2961, gold)
    assert.are.equal(200, gallery)
    assert.are.equal(83000, diamonds)
    assert.are.equal(88, envCatalog.items.diamond_3000.price)
    assert.are.equal(120, envCatalog.items.ship_pack.price)
    assert.are.equal(198, envCatalog.items.skin_01.price)

    local autoAim = catalog.find_by_business_id(envCatalog, "auto_aim")
    assert.is_table(autoAim)
    assert.are.equal("auto_aim", autoAim.businessId)
    assert.are.equal(catalog.CURRENCY_TYPES.GOLD, autoAim.currencyCode)
    assert.are.equal("GOLD", autoAim.currency)
    assert.are.equal(20, autoAim.price)
    assert.are.equal(catalog.CONSUMPTION_MODES.PERMANENT, autoAim.consumptionMode)
    assert.are.equal(1, autoAim.permanentLimit)
    assert.are.equal(1, autoAim.batchLimit)
    assert.are.equal(1, autoAim.quantity)
    assert.is_true(autoAim.visible)
    assert.is_nil(autoAim.rawId)
    assert.is_nil(autoAim.productId)
    assert.is_nil(autoAim.commodityId)
    assert.are.same({}, autoAim.commodityInfos)

    local defaultDiamond = catalog.get_default_item("diamond_100")
    assert.are.equal(100, defaultDiamond.diamondPerUnit)
    assert.are.equal(5, defaultDiamond.permanentLimit)
    assert.is_nil(defaultDiamond.goodsIdMapping)

    local diamond100 = catalog.find_by_business_id(envCatalog, "diamond_100")
    assert.is_table(diamond100)
    assert.are.equal("diamond_100", diamond100.businessId)
    assert.are.equal(catalog.CURRENCY_TYPES.GALLERY, diamond100.currencyCode)
    assert.are.equal("GALLERY", diamond100.currency)
    assert.are.equal(100, diamond100.price)
    assert.are.equal(100, diamond100.diamondPerUnit)
    assert.are.equal(catalog.CONSUMPTION_MODES.AMOUNT, diamond100.consumptionMode)
    assert.are.equal(5, diamond100.permanentLimit)
    assert.are.equal(1, diamond100.batchLimit)
    assert.are.equal(1, diamond100.quantity)
    assert.is_true(diamond100.visible)
    assert.is_nil(diamond100.rawId)
    assert.is_nil(diamond100.productId)
    assert.is_nil(diamond100.commodityId)
    assert.are.same({}, diamond100.commodityInfos)
  end)

  it("严禁按展示名匹配商品，只能按业务编号、rawId、productId 或 commodityId 匹配", function()
    local envCatalog = build_bound_catalog()

    local byName, col = catalog.find_by_goods_id(envCatalog, "自动瞄准")
    assert.is_nil(byName)
    assert.is_nil(col)

    local byRaw, rawCol = catalog.find_by_goods_id(envCatalog, "raw_auto_aim_001")
    assert.is_table(byRaw)
    assert.are.equal("auto_aim", byRaw.businessId)
    assert.are.equal("rawId", rawCol)

    local byCommodity = catalog.find_by_commodity_id(envCatalog, 10002)
    assert.is_table(byCommodity)
    assert.are.equal("diamond_100", byCommodity.businessId)

    local envWithProd = catalog.build_environment_catalog("production", {
      auto_aim = {
        rawId = "raw_auto_aim_001",
        productId = "prod_auto_aim_999",
        commodityId = 10001,
        commodityInfos = { { commodityId = 10001, commodityNum = 1 } },
      },
    })
    local byProd, prodCol = catalog.find_by_goods_id(envWithProd, "prod_auto_aim_999")
    assert.is_table(byProd)
    assert.are.equal("auto_aim", byProd.businessId)
    assert.are.equal("productId", prodCol)
  end)

  it("运行时 GetGoods() 校验：全部字段匹配时通过，任何价格/币种/可见性/道具/限购偏差均拒绝", function()
    local envCatalog = build_bound_catalog()
    local runtimeGoods = build_valid_runtime_goods()

    local report = catalog_validator.validate_runtime_catalog(envCatalog, runtimeGoods)
    assert.is_true(report.ok)
    assert.is_true(report.items.auto_aim.ok)
    assert.is_true(report.items.diamond_100.ok)

    -- 未分配 rawId 的默认目录无法通过运行时校验
    local unboundCatalog = catalog.build_environment_catalog("studio_test")
    local unboundRes = catalog_validator.validate_runtime_item(unboundCatalog, runtimeGoods, "auto_aim")
    assert.is_false(unboundRes.ok)
    assert.are.equal("missing_raw_id_binding", unboundRes.errors[1].code)

    -- 价格偏差
    runtimeGoods.raw_auto_aim_001.Price = { [catalog.CURRENCY_TYPES.GOLD] = 30 }
    local priceErr = catalog_validator.validate_runtime_item(envCatalog, runtimeGoods, "auto_aim")
    assert.is_false(priceErr.ok)
    assert.are.equal("price_mismatch", priceErr.errors[1].code)

    -- 币种偏差（用乐园币代替金豆）
    runtimeGoods.raw_auto_aim_001.Price = { [catalog.CURRENCY_TYPES.GALLERY] = 20 }
    local currErr = catalog_validator.validate_runtime_item(envCatalog, runtimeGoods, "auto_aim")
    assert.is_false(currErr.ok)
    assert.are.equal("currency_mismatch", currErr.errors[1].code)

    -- 上架可见性与下架状态偏差
    runtimeGoods.raw_auto_aim_001.Price = { [catalog.CURRENCY_TYPES.GOLD] = 20 }
    runtimeGoods.raw_auto_aim_001.Visible = false
    local visErr = catalog_validator.validate_runtime_item(envCatalog, runtimeGoods, "auto_aim")
    assert.is_false(visErr.ok)
    assert.are.equal("visibility_mismatch", visErr.errors[1].code)

    runtimeGoods.raw_auto_aim_001.Visible = true
    runtimeGoods.raw_auto_aim_001.Status = catalog.GOODS_STATUS.Offshelf
    local statusErr = catalog_validator.validate_runtime_item(envCatalog, runtimeGoods, "auto_aim")
    assert.is_false(statusErr.ok)
    assert.are.equal("status_invalid", statusErr.errors[1].code)

    -- 道具内容与数量偏差
    runtimeGoods.raw_auto_aim_001.Status = catalog.GOODS_STATUS.Normal
    runtimeGoods.raw_auto_aim_001.CommodityInfos = { { CommodityId = 10001, CommodityNum = 2 } }
    local itemErr = catalog_validator.validate_runtime_item(envCatalog, runtimeGoods, "auto_aim")
    assert.is_false(itemErr.ok)
    assert.are.equal("commodity_infos_mismatch", itemErr.errors[1].code)

    -- 永久限购与单次限购偏差
    runtimeGoods.raw_diamond_100_001.PurchaseLimit = 10
    local limitErr = catalog_validator.validate_runtime_item(envCatalog, runtimeGoods, "diamond_100")
    assert.is_false(limitErr.ok)
    assert.are.equal("purchase_limit_mismatch", limitErr.errors[1].code)

    runtimeGoods.raw_diamond_100_001.PurchaseLimit = 5
    runtimeGoods.raw_diamond_100_001.BatchLimit = 2
    local batchErr = catalog_validator.validate_runtime_item(envCatalog, runtimeGoods, "diamond_100")
    assert.is_false(batchErr.ok)
    assert.are.equal("batch_limit_mismatch", batchErr.errors[1].code)
  end)

  it("待审核商品仅在 studio_test 启用草稿预览时通过目录校验", function()
    local envCatalog = build_bound_catalog()
    local goods = build_valid_runtime_goods()
    local preview = { allowDraftStatus = true }
    goods.raw_auto_aim_001.Status = catalog.GOODS_STATUS.Pending
    goods.raw_diamond_100_001.Status = catalog.GOODS_STATUS.PendingApproval

    local report = catalog_validator.validate_runtime_catalog(envCatalog, goods, preview)
    assert.are.same({}, report.items.auto_aim.errors)
    assert.is_true(report.ok)
    assert.are.equal(catalog.GOODS_STATUS.Pending, goods.raw_auto_aim_001.Status)
    local disabled = catalog_validator.validate_runtime_item(envCatalog, goods, "auto_aim", { allowDraftStatus = false })
    assert.are.equal("status_invalid", disabled.errors[1].code)
    for _, environment in ipairs({ "server_test", "production" }) do
      local other = build_bound_catalog(environment)
      local check = catalog_validator.validate_runtime_item(other, goods, "auto_aim", preview)
      assert.are.equal("status_invalid", check.errors[1].code)
    end
  end)

  it("草稿预览仍拒绝下架、拒审和隐藏商品", function()
    local envCatalog = build_bound_catalog()
    local goods = build_valid_runtime_goods()
    local status = catalog.GOODS_STATUS
    goods.raw_auto_aim_001.Status = status.Offshelf
    goods.raw_diamond_100_001.Status = status.ReviewFail
    goods.fixture_berry_50.Status = status.Pending
    goods.fixture_berry_50.Visible = false
    local report = catalog_validator.validate_runtime_catalog(envCatalog, goods, { allowDraftStatus = true })
    assert.are.equal("status_invalid", report.items.auto_aim.errors[1].code)
    assert.are.equal("status_invalid", report.items.diamond_100.errors[1].code)
    assert.are.equal("visibility_mismatch", report.items.berry_50.errors[1].code)
  end)

  it("开窗前置校验：校验目录、恢复/核对状态与限购后才返回 RawId", function()
    local envCatalog = build_bound_catalog()
    local runtimeGoods = build_valid_runtime_goods()

    local allowed = catalog_validator.validate_open_panel({
      envCatalog = envCatalog,
      runtimeGoods = runtimeGoods,
      businessId = "auto_aim",
      accountState = {
        recovering = false,
        verifying = false,
        autoAimOwned = false,
        creditedCount = 0,
      },
    })
    assert.is_true(allowed.allowed)
    assert.are.equal("raw_auto_aim_001", allowed.rawId)
    assert.are.equal(10001, allowed.commodityId)

    -- 已拥有或已达永久限购 1 拦截
    local ownedBlocked = catalog_validator.validate_open_panel({
      envCatalog = envCatalog,
      runtimeGoods = runtimeGoods,
      businessId = "auto_aim",
      accountState = {
        recovering = false,
        verifying = false,
        autoAimOwned = true,
        creditedCount = 1,
      },
    })
    assert.is_false(ownedBlocked.allowed)
    assert.are.equal("purchase_limit_reached", ownedBlocked.reason)

    -- 恢复中 / 查询失败核对中暂停购买
    local verifyingBlocked = catalog_validator.validate_open_panel({
      envCatalog = envCatalog,
      runtimeGoods = runtimeGoods,
      businessId = "auto_aim",
      accountState = {
        recovering = false,
        verifying = true,
        autoAimOwned = false,
        creditedCount = 0,
      },
    })
    assert.is_false(verifyingBlocked.allowed)
    assert.are.equal("shop_verifying", verifyingBlocked.reason)

    -- diamond_100 达到永久限购 5 时拦截
    local diamondBlocked = catalog_validator.validate_open_panel({
      envCatalog = envCatalog,
      runtimeGoods = runtimeGoods,
      businessId = "diamond_100",
      accountState = {
        recovering = false,
        verifying = false,
        creditedCount = 5,
      },
    })
    assert.is_false(diamondBlocked.allowed)
    assert.are.equal("purchase_limit_reached", diamondBlocked.reason)
  end)

  it("支持与编辑态 GetGoodsList / GetCommodityList 回读结果交叉核对并发现配置漂移", function()
    local envCatalog = build_bound_catalog()
    local runtimeGoods = build_valid_runtime_goods()

    local editorGoodsList = {
      {
        RawId = "raw_auto_aim_001",
        ProductId = "",
        Price = { [catalog.CURRENCY_TYPES.GOLD] = 20 },
        CommodityInfos = { { CommodityId = 10001, CommodityNum = 1 } },
        Visible = true,
        PurchaseLimit = 1,
        BatchLimit = 1,
      },
      {
        RawId = "raw_diamond_100_001",
        ProductId = "",
        Price = { [catalog.CURRENCY_TYPES.GALLERY] = 100 },
        CommodityInfos = { { CommodityId = 10002, CommodityNum = 1 } },
        Visible = true,
        PurchaseLimit = 5,
        PurchaseLimitType = 1,
        BatchLimit = 1,
      },
    }
    local editorCommodityList = {
      {
        CommodityId = 10001,
        ConsumptionMode = catalog.CONSUMPTION_MODES.PERMANENT,
      },
      {
        CommodityId = 10002,
        ConsumptionMode = catalog.CONSUMPTION_MODES.AMOUNT,
      },
    }

    for index = 3, #envCatalog.orderedIds do
      local item = envCatalog.items[envCatalog.orderedIds[index]]
      editorGoodsList[index] = runtimeGoods[item.rawId]
      editorCommodityList[index] = { CommodityId = item.commodityId, ConsumptionMode = item.consumptionMode }
    end

    local cleanReport = catalog_validator.cross_check_editor_snapshot({
      envCatalog = envCatalog,
      runtimeGoods = runtimeGoods,
      editorGoodsList = editorGoodsList,
      editorCommodityList = editorCommodityList,
    })
    assert.is_true(cleanReport.ok)
    assert.are.equal(0, #cleanReport.drifts)

    -- 制造编辑态与运行时漂移：diamond_100 编辑态价格改为 120、限购周期类型改为 2、道具模式误改为 PERMANENT
    editorGoodsList[2].Price = { [catalog.CURRENCY_TYPES.GALLERY] = 120 }
    editorGoodsList[2].PurchaseLimitType = 2
    editorCommodityList[2].ConsumptionMode = catalog.CONSUMPTION_MODES.PERMANENT

    local driftReport = catalog_validator.cross_check_editor_snapshot({
      envCatalog = envCatalog,
      runtimeGoods = runtimeGoods,
      editorGoodsList = editorGoodsList,
      editorCommodityList = editorCommodityList,
    })
    assert.is_false(driftReport.ok)
    assert.is_true(#driftReport.drifts >= 3)

    local codes = {}
    for _, drift in ipairs(driftReport.drifts) do
      codes[drift.code] = true
    end
    assert.is_true(codes.editor_runtime_price_drift)
    assert.is_true(codes.editor_runtime_purchase_limit_type_drift)
    assert.is_true(codes.editor_commodity_mode_drift)
  end)
end)
