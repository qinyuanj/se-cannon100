local m0_catalog = require("common.core.catalog")
local commerce_catalog = require("common.domain.commerce_catalog")
local ship_stats = require("common.domain.ship_stats")
local commerce_audit = require("server.rules.commerce_audit")

local function build_full_24_bindings()
  local bindings = {}
  for index, businessId in ipairs(commerce_catalog.ORDERED_BUSINESS_IDS) do
    local commodityId = 30000 + index
    bindings[businessId] = {
      rawId = string.format("raw_m3_%02d_%s", index, businessId),
      productId = string.format("prod_m3_%02d_%s", index, businessId),
      commodityId = commodityId,
      commodityInfos = {
        { commodityId = commodityId, commodityNum = 1 },
      },
    }
  end
  return bindings
end

describe("M3-C2 common.m3.commerce_catalog 24项商品目录真源", function()
  it("完整覆盖24项业务编号并与common/m0/catalog的auto_aim和diamond_100字段完全一致", function()
    assert.are.equal(24, #commerce_catalog.ORDERED_BUSINESS_IDS)

    local expectedOrder = {
      "berry_50",
      "berry_200",
      "berry_600",
      "berry_2000",
      "diamond_100",
      "diamond_200",
      "diamond_500",
      "diamond_1500",
      "diamond_3000",
      "starter_pack",
      "ship_pack",
      "auto_aim",
      "revive_now",
      "revive_safe",
      "skin_01",
      "skin_02",
      "skin_03",
      "skin_04",
      "skin_05",
      "skin_06",
      "skin_07",
      "skin_08",
      "skin_09",
      "skin_10",
    }
    assert.are.same(expectedOrder, commerce_catalog.ORDERED_BUSINESS_IDS)

    -- 枚举与 M0 真源一致
    assert.are.same(m0_catalog.CURRENCY_TYPES, commerce_catalog.CURRENCY_TYPES)
    assert.are.same(m0_catalog.CURRENCY_NAMES, commerce_catalog.CURRENCY_NAMES)
    assert.are.same(m0_catalog.CONSUMPTION_MODES, commerce_catalog.CONSUMPTION_MODES)
    assert.are.same(m0_catalog.GOODS_STATUS, commerce_catalog.GOODS_STATUS)

    -- 与 common/m0/catalog.lua 的 2 件样品全字段交叉校验
    local crossFields = {
      "businessId",
      "currency",
      "currencyCode",
      "price",
      "diamondPerUnit",
      "consumptionMode",
      "permanentLimit",
      "purchaseLimitType",
      "batchLimit",
      "quantity",
      "visible",
      "rawId",
      "productId",
      "commodityId",
      "commodityInfos",
    }
    for _, sampleId in ipairs({ "auto_aim", "diamond_100" }) do
      local m0Item = m0_catalog.get_default_item(sampleId)
      local m3Item = commerce_catalog.get_default_item(sampleId)
      assert.is_table(m0Item)
      assert.is_table(m3Item)
      for _, field in ipairs(crossFields) do
        assert.are.same(m0Item[field], m3Item[field], sampleId .. "." .. field)
      end
    end

    -- diamond_3000 实付 88 金豆（原价 150 仅作展示）
    local diamond3000 = commerce_catalog.get_default_item("diamond_3000")
    assert.are.equal("GOLD", diamond3000.currency)
    assert.are.equal(commerce_catalog.CURRENCY_TYPES.GOLD, diamond3000.currencyCode)
    assert.are.equal(88, diamond3000.price)
    assert.are.equal(150, diamond3000.listPrice)
    assert.are.equal(3000, diamond3000.diamondPerUnit)
    assert.are.equal(99, diamond3000.permanentLimit)

    -- 10 款皮肤属性与 common/m2/ship_stats.lua 保持一致
    for index = 1, 10 do
      local skinId = string.format("skin_%02d", index)
      local skinItem = commerce_catalog.get_default_item(skinId)
      assert.is_table(skinItem)
      assert.are.equal(skinId, skinItem.skinKey)
      assert.are.equal(commerce_catalog.CONSUMPTION_MODES.PERMANENT, skinItem.consumptionMode)
      assert.are.equal(1, skinItem.permanentLimit)
      assert.are.equal(index <= 5 and 198 or 298, skinItem.price)
      assert.are.equal(index <= 5 and 6800 or 9800, skinItem.diamondPrice)
      assert.are.same(ship_stats.skin_modifiers(skinId), skinItem.skinModifiers)
    end
  end)

  it("正确处理皮肤4重字与皮肤7尾随不可见字符且严禁按展示名匹配", function()
    local envCatalog = commerce_catalog.build_environment_catalog("studio_test", build_full_24_bindings())

    local skin04 = commerce_catalog.find_by_business_id(envCatalog, "skin_04")
    local skin07 = commerce_catalog.find_by_business_id(envCatalog, "skin_07")
    assert.are.equal("莫比迪克号", skin04.displayName)
    assert.are.equal("duplicate_char", skin04.sourceNameQuirk)
    assert.are.equal("飞翔的荷兰人号", skin07.displayName)
    assert.are.equal("trailing_invisible_char", skin07.sourceNameQuirk)

    -- 清洗工具仅用于展示名规范化，绝不参与逻辑匹配
    assert.are.equal("飞翔的荷兰人号", commerce_catalog.sanitize_display_name("飞翔的荷兰人号\226\128\139\239\187\191 "))

    -- 无论原名、重字名还是带尾随不可见字符的名字，按名查找一律返回 nil
    local forbiddenNames = {
      "莫比迪克号",
      "莫比迪克克号",
      "莫莫比迪克号",
      "飞翔的荷兰人号",
      "飞翔的荷兰人号\226\128\139",
      "飞翔的荷兰人号\194\160",
      "飞翔的荷兰人号 ",
      "前进梅丽号",
      "50 万贝里",
      "自瞄",
    }
    for _, nameCandidate in ipairs(forbiddenNames) do
      assert.is_nil(commerce_catalog.find_by_business_id(envCatalog, nameCandidate))
      local byGoods, col = commerce_catalog.find_by_goods_id(envCatalog, nameCandidate)
      assert.is_nil(byGoods)
      assert.is_nil(col)

      local target, err = commerce_catalog.resolve_delivery_target(envCatalog, {
        displayName = nameCandidate,
        name = nameCandidate,
      })
      assert.is_nil(target)
      assert.are.equal("name_matching_forbidden", err)
    end

    -- 合法途径：仅通过 businessId、rawId、productId 或 commodityId 精准匹配
    local byRaw, rawCol = commerce_catalog.find_by_goods_id(envCatalog, skin04.rawId)
    assert.are.equal("skin_04", byRaw.businessId)
    assert.are.equal("rawId", rawCol)

    local byProd, prodCol = commerce_catalog.find_by_goods_id(envCatalog, skin07.productId)
    assert.are.equal("skin_07", byProd.businessId)
    assert.are.equal("productId", prodCol)

    local byCommodity = commerce_catalog.find_by_commodity_id(envCatalog, skin07.commodityId)
    assert.are.equal("skin_07", byCommodity.businessId)
  end)

  it("精确导出6组同价分组、全目录总账与唯一绑定冲突校验", function()
    local groups = commerce_catalog.get_same_price_groups()
    assert.are.equal(6, #groups)

    local expectedGroups = {
      {
        key = "GOLD:5",
        currency = "GOLD",
        currencyCode = commerce_catalog.CURRENCY_TYPES.GOLD,
        price = 5,
        businessIds = { "berry_50", "starter_pack", "revive_safe" },
      },
      {
        key = "GOLD:18",
        currency = "GOLD",
        currencyCode = commerce_catalog.CURRENCY_TYPES.GOLD,
        price = 18,
        businessIds = { "berry_200", "diamond_500" },
      },
      {
        key = "GOLD:48",
        currency = "GOLD",
        currencyCode = commerce_catalog.CURRENCY_TYPES.GOLD,
        price = 48,
        businessIds = { "berry_600", "diamond_1500" },
      },
      {
        key = "GOLD:198",
        currency = "GOLD",
        currencyCode = commerce_catalog.CURRENCY_TYPES.GOLD,
        price = 198,
        businessIds = { "skin_01", "skin_02", "skin_03", "skin_04", "skin_05" },
      },
      {
        key = "GOLD:298",
        currency = "GOLD",
        currencyCode = commerce_catalog.CURRENCY_TYPES.GOLD,
        price = 298,
        businessIds = { "skin_06", "skin_07", "skin_08", "skin_09", "skin_10" },
      },
      {
        key = "GALLERY:100",
        currency = "GALLERY",
        currencyCode = commerce_catalog.CURRENCY_TYPES.GALLERY,
        price = 100,
        businessIds = { "diamond_100", "revive_now" },
      },
    }
    assert.are.same(expectedGroups, groups)

    local totals = commerce_catalog.compute_catalog_totals()
    assert.are.equal(24, totals.itemCount)
    assert.are.equal(22, totals.goldItemCount)
    assert.are.equal(2961, totals.goldTotalPrice)
    assert.are.equal(2, totals.galleryItemCount)
    assert.are.equal(200, totals.galleryTotalPrice)
    assert.are.equal(3000, totals.totalBerries)
    assert.are.equal(12100, totals.totalDiamonds)
    assert.are.equal(10, totals.skinCount)
    assert.are.equal(83000, totals.skinDiamondTotalPrice)
    assert.are.equal(13, totals.permanentItemCount)
    assert.are.equal(11, totals.amountItemCount)

    -- 完整绑定无冲突
    local bindings = build_full_24_bindings()
    local envCatalog = commerce_catalog.build_environment_catalog("studio_test", bindings)
    local checkOk = commerce_catalog.validate_unique_bindings(envCatalog)
    assert.is_true(checkOk.ok)
    assert.are.same({}, checkOk.conflicts)

    -- 同价组内两个商品共用同一个 rawId 或 commodityId 必须报错
    bindings.starter_pack.rawId = bindings.berry_50.rawId
    bindings.revive_safe.commodityId = bindings.berry_50.commodityId
    bindings.revive_safe.commodityInfos = { { commodityId = bindings.berry_50.commodityId, commodityNum = 1 } }
    local conflictCatalog = commerce_catalog.build_environment_catalog("studio_test", bindings)
    local checkBad = commerce_catalog.validate_unique_bindings(conflictCatalog)
    assert.is_false(checkBad.ok)
    assert.are.equal(2, #checkBad.conflicts)
    assert.are.same({
      {
        field = "rawId",
        value = bindings.berry_50.rawId,
        firstBusinessId = "berry_50",
        duplicateBusinessId = "starter_pack",
      },
      {
        field = "commodityId",
        value = bindings.berry_50.commodityId,
        firstBusinessId = "berry_50",
        duplicateBusinessId = "revive_safe",
      },
    }, checkBad.conflicts)

    -- resolve_delivery_target 多键指向不同商品（即使同价）必须拦截
    local cleanCatalog = commerce_catalog.build_environment_catalog("studio_test", build_full_24_bindings())
    local berry50 = commerce_catalog.find_by_business_id(cleanCatalog, "berry_50")
    local starterPack = commerce_catalog.find_by_business_id(cleanCatalog, "starter_pack")
    local mismatchTarget, mismatchErr = commerce_catalog.resolve_delivery_target(cleanCatalog, {
      rawId = berry50.rawId,
      commodityId = starterPack.commodityId,
    })
    assert.is_nil(mismatchTarget)
    assert.are.equal("cross_item_mismatch_rejected", mismatchErr)
  end)
end)

describe("M3-C2 server.rules.m3.commerce_audit 24项全套对账、防串单与双渠道返还", function()
  it("隔离档24项正序各交付1份再逆序重放，总账与终值精确吻合且重放不增", function()
    local envCatalog = commerce_catalog.build_environment_catalog("studio_test", build_full_24_bindings())
    local audit = commerce_audit.new({
      accountKey = "acc_full_24_isolated",
      envCatalog = envCatalog,
    })

    -- diamond_3000 传原价 150 金豆必须被拒，实付价必须为 88 金豆
    local diamond3000Item = commerce_catalog.find_by_business_id(envCatalog, "diamond_3000")
    local badPriceRes = audit:reconcile_delivery({
      deliveryBasis = commerce_audit.DELIVERY_BASIS.UNIQUE_DELIVERY_ID,
      deliveryId = "dlv_bad_price_d3000",
      rawId = diamond3000Item.rawId,
      commodityId = diamond3000Item.commodityId,
      paidPrice = 150,
      currencyCode = commerce_catalog.CURRENCY_TYPES.GOLD,
      units = 1,
      nowSeconds = 100,
    })
    assert.is_false(badPriceRes.ok)
    assert.is_false(badPriceRes.mutated)
    assert.are.equal("price_mismatch_rejected", badPriceRes.outcome)

    -- 24 项正序各交付 1 份
    local recordedRequests = {}
    for index, businessId in ipairs(commerce_catalog.ORDERED_BUSINESS_IDS) do
      local item = commerce_catalog.find_by_business_id(envCatalog, businessId)
      local req = {
        deliveryBasis = commerce_audit.DELIVERY_BASIS.UNIQUE_DELIVERY_ID,
        deliveryId = string.format("dlv_full_%02d_%s", index, businessId),
        rawId = item.rawId,
        commodityId = item.commodityId,
        paidPrice = item.price,
        currencyCode = item.currencyCode,
        units = 1,
        nowSeconds = 100 + index,
      }
      recordedRequests[index] = req
      local res = audit:reconcile_delivery(req)
      assert.is_true(res.ok, businessId .. " delivery failed: " .. tostring(res.outcome))
      assert.is_true(res.mutated, businessId .. " should mutate")
      assert.are.equal(businessId, res.businessId)
    end

    local function assert_full_24_summary(summary)
      assert.are.equal(2961, summary.paidGold)
      assert.are.equal(22, summary.paidGoldItemCount)
      assert.are.equal(200, summary.paidGallery)
      assert.are.equal(2, summary.paidGalleryItemCount)
      assert.are.equal(3000, summary.berries)
      assert.are.equal(12100, summary.diamonds)
      assert.are.equal(10, summary.ownedSkinCount)
      assert.are.same(commerce_catalog.ORDERED_SKIN_IDS, summary.ownedSkins)
      assert.is_true(summary.autoAimOwned)
      assert.is_true(summary.packsClaimed.starter_pack)
      assert.is_true(summary.packsClaimed.ship_pack)
      assert.are.equal(1, summary.packsClaimedCount.starter_pack)
      assert.are.equal(1, summary.packsClaimedCount.ship_pack)
      assert.are.equal(1, summary.reviveCharges.now)
      assert.are.equal(1, summary.reviveCharges.safe)
      assert.are.equal(0, summary.totalRefundedDiamonds)
      for _, businessId in ipairs(commerce_catalog.ORDERED_BUSINESS_IDS) do
        assert.are.equal(1, summary.creditedCountsByBusiness[businessId], businessId .. " credited count")
      end
    end

    assert_full_24_summary(audit:get_summary())

    -- 关闭自瞄偏好后逆序重放 24 项，偏好与所有账面终值均保持不变
    local toggleRes = audit:set_auto_aim_enabled(false)
    assert.is_true(toggleRes.ok)

    for index = #recordedRequests, 1, -1 do
      local replayRes = audit:reconcile_delivery(recordedRequests[index])
      assert.is_true(replayRes.ok)
      assert.is_false(replayRes.mutated)
      assert.are.equal("duplicate_delivery_noop", replayRes.outcome)
    end

    -- 即使换新 deliveryId 重放永久商品（礼包/自瞄/皮肤），也幂等不重复入账、不覆写自瞄关闭偏好
    for _, permId in ipairs({ "starter_pack", "ship_pack", "auto_aim", "skin_04", "skin_07" }) do
      local item = commerce_catalog.find_by_business_id(envCatalog, permId)
      local dupPermRes = audit:reconcile_delivery({
        deliveryBasis = commerce_audit.DELIVERY_BASIS.UNIQUE_DELIVERY_ID,
        deliveryId = "dlv_perm_second_" .. permId,
        rawId = item.rawId,
        commodityId = item.commodityId,
        paidPrice = item.price,
        currencyCode = item.currencyCode,
        units = 1,
        nowSeconds = 500,
      })
      assert.is_true(dupPermRes.ok)
      assert.is_false(dupPermRes.mutated)
      assert.are.equal("already_owned_noop", dupPermRes.outcome)
    end

    local finalSummary = audit:get_summary()
    assert_full_24_summary(finalSummary)
    assert.is_false(finalSummary.autoAimEnabled)
  end)

  it("6组同价商品交错交付、跨项串单拦截与交错重放零串单", function()
    local envCatalog = commerce_catalog.build_environment_catalog("studio_test", build_full_24_bindings())
    local audit = commerce_audit.new({
      accountKey = "acc_same_price_isolation",
      envCatalog = envCatalog,
    })

    local groups = commerce_catalog.get_same_price_groups()
    assert.are.equal(6, #groups)

    -- 构造跨组轮转交错序列（按组内第1、第2、...轮次交替投递全部 19 项）
    local interleaved = {}
    local maxGroupSize = 0
    for _, group in ipairs(groups) do
      if #group.businessIds > maxGroupSize then
        maxGroupSize = #group.businessIds
      end
    end
    for slot = 1, maxGroupSize do
      for _, group in ipairs(groups) do
        local businessId = group.businessIds[slot]
        if businessId then
          interleaved[#interleaved + 1] = {
            group = group,
            businessId = businessId,
          }
        end
      end
    end
    assert.are.equal(19, #interleaved)

    local deliveredByBusiness = {}
    for index, entry in ipairs(interleaved) do
      local item = commerce_catalog.find_by_business_id(envCatalog, entry.businessId)
      local req = {
        deliveryBasis = commerce_audit.DELIVERY_BASIS.UNIQUE_DELIVERY_ID,
        deliveryId = string.format("dlv_sp_%02d_%s", index, entry.businessId),
        rawId = item.rawId,
        commodityId = item.commodityId,
        paidPrice = item.price,
        currencyCode = item.currencyCode,
        units = 1,
        nowSeconds = 1000 + index,
      }
      deliveredByBusiness[entry.businessId] = req
      local res = audit:reconcile_delivery(req)
      assert.is_true(res.ok, entry.businessId)
      assert.is_true(res.mutated, entry.businessId)
      assert.are.equal(entry.businessId, res.businessId)
    end

    -- 每组内部进行三类防串单攻击：同 deliveryId 换项重放、rawId/commodityId 错配、仅按展示名交付
    for _, group in ipairs(groups) do
      local ids = group.businessIds
      for i = 1, #ids do
        local nextIndex = (i % #ids) + 1
        local itemA = commerce_catalog.find_by_business_id(envCatalog, ids[i])
        local itemB = commerce_catalog.find_by_business_id(envCatalog, ids[nextIndex])

        -- 1. 复用 A 的 deliveryId 试图冒领同价的 B
        local hijackRes = audit:reconcile_delivery({
          deliveryBasis = commerce_audit.DELIVERY_BASIS.UNIQUE_DELIVERY_ID,
          deliveryId = deliveredByBusiness[itemA.businessId].deliveryId,
          rawId = itemB.rawId,
          commodityId = itemB.commodityId,
          paidPrice = itemB.price,
          currencyCode = itemB.currencyCode,
          units = 1,
          nowSeconds = 2000,
        })
        assert.is_false(hijackRes.ok)
        assert.is_false(hijackRes.mutated)
        assert.are.equal("delivery_id_business_conflict", hijackRes.outcome)

        -- 2. A 的 rawId 混搭同价 B 的 commodityId
        local mixRes = audit:reconcile_delivery({
          deliveryBasis = commerce_audit.DELIVERY_BASIS.UNIQUE_DELIVERY_ID,
          deliveryId = "dlv_mix_" .. itemA.businessId .. "_" .. itemB.businessId,
          rawId = itemA.rawId,
          commodityId = itemB.commodityId,
          paidPrice = itemA.price,
          currencyCode = itemA.currencyCode,
          units = 1,
          nowSeconds = 2001,
        })
        assert.is_false(mixRes.ok)
        assert.is_false(mixRes.mutated)
        assert.are.equal("cross_item_mismatch_rejected", mixRes.outcome)

        -- 3. 仅按展示名发起交付（特别含皮肤 4 重字与皮肤 7 尾随不可见字符）
        local namePayload = itemA.displayName
        if itemA.businessId == "skin_04" then
          namePayload = "莫比迪克克号"
        elseif itemA.businessId == "skin_07" then
          namePayload = "飞翔的荷兰人号\226\128\139"
        end
        local nameRes = audit:reconcile_delivery({
          deliveryBasis = commerce_audit.DELIVERY_BASIS.UNIQUE_DELIVERY_ID,
          deliveryId = "dlv_name_only_" .. itemA.businessId,
          displayName = namePayload,
          paidPrice = itemA.price,
          currencyCode = itemA.currencyCode,
          units = 1,
          nowSeconds = 2002,
        })
        assert.is_false(nameRes.ok)
        assert.is_false(nameRes.mutated)
        assert.are.equal("name_matching_forbidden", nameRes.outcome)
      end
    end

    -- 逆序交错重放全部 19 笔合法单
    for index = #interleaved, 1, -1 do
      local businessId = interleaved[index].businessId
      local replayRes = audit:reconcile_delivery(deliveredByBusiness[businessId])
      assert.is_true(replayRes.ok)
      assert.is_false(replayRes.mutated)
      assert.are.equal("duplicate_delivery_noop", replayRes.outcome)
    end

    -- 核对 6 组同价共 19 项的精确终值与零串单账面
    local summary = audit:get_summary()
    assert.are.equal(2627, summary.paidGold)
    assert.are.equal(17, summary.paidGoldItemCount)
    assert.are.equal(200, summary.paidGallery)
    assert.are.equal(2, summary.paidGalleryItemCount)
    assert.are.equal(1000, summary.berries)
    assert.are.equal(2100, summary.diamonds)
    assert.are.equal(10, summary.ownedSkinCount)
    assert.is_true(summary.packsClaimed.starter_pack)
    assert.is_false(summary.packsClaimed.ship_pack)
    assert.is_false(summary.autoAimOwned)
    assert.are.equal(1, summary.reviveCharges.now)
    assert.are.equal(1, summary.reviveCharges.safe)
    assert.are.equal(19, summary.processedDeliveryCount)

    -- 5 项非同价商品均保持 0 份，未被任何同价单误串
    for _, soloId in ipairs({ "berry_2000", "diamond_200", "diamond_3000", "ship_pack", "auto_aim" }) do
      assert.are.equal(0, summary.creditedCountsByBusiness[soloId], soloId .. " should stay 0")
    end
  end)

  it("独立档备83000钻买齐10肤再收同款金豆交付精确返还83000钻且重放不增", function()
    local envCatalog = commerce_catalog.build_environment_catalog("studio_test", build_full_24_bindings())
    local audit = commerce_audit.new({
      accountKey = "acc_skin_dual_channel_83k",
      envCatalog = envCatalog,
      initialDiamonds = 83000,
    })

    -- 钻石购肤严禁按展示名匹配
    local nameBuyRes = audit:purchase_skin_with_diamonds({
      displayName = "莫比迪克克号",
      opId = "op_bad_name_skin04",
      nowSeconds = 10,
    })
    assert.is_false(nameBuyRes.ok)
    assert.is_false(nameBuyRes.mutated)
    assert.are.equal("name_matching_forbidden", nameBuyRes.outcome)

    local nameBuyRes7 = audit:purchase_skin_with_diamonds({
      displayName = "飞翔的荷兰人号\226\128\139",
      opId = "op_bad_name_skin07",
      nowSeconds = 11,
    })
    assert.is_false(nameBuyRes7.ok)
    assert.are.equal("name_matching_forbidden", nameBuyRes7.outcome)

    -- 依次用钻石买齐 10 款皮肤
    local totalSpent = 0
    for index, skinId in ipairs(commerce_catalog.ORDERED_SKIN_IDS) do
      local item = commerce_catalog.find_by_business_id(envCatalog, skinId)
      local buyRes = audit:purchase_skin_with_diamonds({
        businessId = skinId,
        opId = "op_diamond_buy_" .. skinId,
        nowSeconds = 100 + index,
      })
      assert.is_true(buyRes.ok, skinId)
      assert.is_true(buyRes.mutated, skinId)
      assert.are.equal("purchased_with_diamonds", buyRes.outcome)
      assert.are.equal(item.diamondPrice, buyRes.diamondsSpent)
      totalSpent = totalSpent + buyRes.diamondsSpent

      -- 同一 opId 重放幂等不重复扣钻
      local opReplayRes = audit:purchase_skin_with_diamonds({
        businessId = skinId,
        opId = "op_diamond_buy_" .. skinId,
        nowSeconds = 100 + index,
      })
      assert.is_true(opReplayRes.ok)
      assert.is_false(opReplayRes.mutated)
      assert.are.equal("duplicate_op_noop", opReplayRes.outcome)
    end

    assert.are.equal(83000, totalSpent)
    local afterDiamondSummary = audit:get_summary()
    assert.are.equal(0, afterDiamondSummary.diamonds)
    assert.are.equal(10, afterDiamondSummary.ownedSkinCount)
    assert.are.equal(0, afterDiamondSummary.totalRefundedDiamonds)

    -- 逆序收到 10 款皮肤的平台金豆交付，逐款精确返还实扣钻石
    local goldDeliveries = {}
    for index = #commerce_catalog.ORDERED_SKIN_IDS, 1, -1 do
      local skinId = commerce_catalog.ORDERED_SKIN_IDS[index]
      local item = commerce_catalog.find_by_business_id(envCatalog, skinId)
      local req = {
        deliveryBasis = commerce_audit.DELIVERY_BASIS.UNIQUE_DELIVERY_ID,
        deliveryId = "dlv_gold_skin_" .. skinId,
        rawId = item.rawId,
        commodityId = item.commodityId,
        paidPrice = item.price,
        currencyCode = item.currencyCode,
        units = 1,
        nowSeconds = 200 + index,
      }
      goldDeliveries[#goldDeliveries + 1] = req
      local res = audit:reconcile_delivery(req)
      assert.is_true(res.ok, skinId)
      assert.is_true(res.mutated, skinId)
      assert.are.equal("granted_with_diamond_refund", res.outcome)
      assert.are.equal(item.diamondPrice, res.refundedDiamonds)
    end

    local afterRefundSummary = audit:get_summary()
    assert.are.equal(83000, afterRefundSummary.diamonds)
    assert.are.equal(83000, afterRefundSummary.totalRefundedDiamonds)
    assert.are.equal(2480, afterRefundSummary.paidGold)
    assert.are.equal(10, afterRefundSummary.ownedSkinCount)
    for _, skinId in ipairs(commerce_catalog.ORDERED_SKIN_IDS) do
      local skinRec = afterRefundSummary.skins[skinId]
      assert.is_true(skinRec.owned)
      assert.is_true(skinRec.channels.diamond)
      assert.is_true(skinRec.channels.gold)
      assert.is_true(skinRec.refundCompleted)
      assert.are.equal(skinRec.diamondPaid, skinRec.refundedDiamonds)
    end

    -- 重放两轮（原 deliveryId 与新 deliveryId）均不增加钻石、返还额与实付额
    for _, req in ipairs(goldDeliveries) do
      local r1 = audit:reconcile_delivery(req)
      assert.is_true(r1.ok)
      assert.is_false(r1.mutated)
      assert.are.equal(0, r1.refundedDiamonds)
      assert.are.equal("duplicate_delivery_noop", r1.outcome)

      local r2 = audit:reconcile_delivery({
        deliveryBasis = commerce_audit.DELIVERY_BASIS.UNIQUE_DELIVERY_ID,
        deliveryId = req.deliveryId .. "_second_notify",
        rawId = req.rawId,
        commodityId = req.commodityId,
        paidPrice = req.paidPrice,
        currencyCode = req.currencyCode,
        units = 1,
        nowSeconds = 500,
      })
      assert.is_true(r2.ok)
      assert.is_false(r2.mutated)
      assert.are.equal(0, r2.refundedDiamonds)
      assert.are.equal("already_owned_noop", r2.outcome)
    end

    local finalSummary = audit:get_summary()
    assert.are.equal(83000, finalSummary.diamonds)
    assert.are.equal(83000, finalSummary.totalRefundedDiamonds)
    assert.are.equal(2480, finalSummary.paidGold)

    -- 反向竞态：先收到金豆皮肤，再尝试钻石购同款直接拒购不扣钻；余额不足购皮肤也直接拒绝
    local reverseAudit = commerce_audit.new({
      accountKey = "acc_skin_reverse_race",
      envCatalog = envCatalog,
      initialDiamonds = 9799,
    })
    local skin01 = commerce_catalog.find_by_business_id(envCatalog, "skin_01")
    local goldFirst = reverseAudit:reconcile_delivery({
      deliveryBasis = commerce_audit.DELIVERY_BASIS.UNIQUE_DELIVERY_ID,
      deliveryId = "dlv_reverse_skin01",
      rawId = skin01.rawId,
      commodityId = skin01.commodityId,
      paidPrice = skin01.price,
      currencyCode = skin01.currencyCode,
      units = 1,
      nowSeconds = 10,
    })
    assert.is_true(goldFirst.ok)
    assert.are.equal("granted", goldFirst.outcome)
    assert.are.equal(0, goldFirst.refundedDiamonds)

    local dupDiamondBuy = reverseAudit:purchase_skin_with_diamonds({
      businessId = "skin_01",
      opId = "op_reverse_dup_skin01",
      nowSeconds = 11,
    })
    assert.is_false(dupDiamondBuy.ok)
    assert.is_false(dupDiamondBuy.mutated)
    assert.are.equal("already_owned_rejected", dupDiamondBuy.outcome)

    local shortBalanceBuy = reverseAudit:purchase_skin_with_diamonds({
      businessId = "skin_06",
      opId = "op_reverse_short_skin06",
      nowSeconds = 12,
    })
    assert.is_false(shortBalanceBuy.ok)
    assert.is_false(shortBalanceBuy.mutated)
    assert.are.equal("insufficient_diamonds", shortBalanceBuy.outcome)
    assert.are.equal(9799, reverseAudit:get_summary().diamonds)
  end)

  it("支持三种对账模式隔离、累计份数回退不重发、限购拦截与复活消耗不回退已入账份数", function()
    local envCatalog = commerce_catalog.build_environment_catalog("studio_test", build_full_24_bindings())
    local audit = commerce_audit.new({
      accountKey = "acc_modes_and_limits",
      envCatalog = envCatalog,
    })

    local diamond100 = commerce_catalog.find_by_business_id(envCatalog, "diamond_100")

    -- 1. 可靠累计份数序列 0, 1, 1, 2, 1, 2 -> 仅增量发放 0, 100, 0, 100, 0, 0
    local observedSeq = { 0, 1, 1, 2, 1, 2 }
    local expectedDeltas = { 0, 100, 0, 100, 0, 0 }
    for idx, count in ipairs(observedSeq) do
      local res = audit:reconcile_delivery({
        deliveryBasis = commerce_audit.DELIVERY_BASIS.MONOTONIC_CUMULATIVE_COUNT,
        sourceKey = "src_d100_cum",
        rawId = diamond100.rawId,
        commodityId = diamond100.commodityId,
        observedCount = count,
        nowSeconds = 10 + idx,
      })
      assert.is_true(res.ok)
      assert.are.equal(expectedDeltas[idx], res.deltaDiamonds)
    end
    assert.are.equal(200, audit:get_summary().diamonds)

    -- 同一来源混用 unique_delivery_id 必须拒绝
    local mixBasisRes = audit:reconcile_delivery({
      deliveryBasis = commerce_audit.DELIVERY_BASIS.UNIQUE_DELIVERY_ID,
      sourceKey = "src_d100_cum",
      deliveryId = "dlv_mix_basis_d100",
      rawId = diamond100.rawId,
      commodityId = diamond100.commodityId,
      units = 1,
      nowSeconds = 30,
    })
    assert.is_false(mixBasisRes.ok)
    assert.are.equal("basis_conflict_rejected", mixBasisRes.outcome)

    -- 补齐到永久限购上限 5 份得 500 钻，第 6 份拦截
    local reachLimitRes = audit:reconcile_delivery({
      deliveryBasis = commerce_audit.DELIVERY_BASIS.MONOTONIC_CUMULATIVE_COUNT,
      sourceKey = "src_d100_cum",
      rawId = diamond100.rawId,
      commodityId = diamond100.commodityId,
      observedCount = 5,
      nowSeconds = 31,
    })
    assert.is_true(reachLimitRes.ok)
    assert.are.equal(300, reachLimitRes.deltaDiamonds)
    assert.are.equal(500, audit:get_summary().diamonds)

    local overLimitRes = audit:reconcile_delivery({
      deliveryBasis = commerce_audit.DELIVERY_BASIS.MONOTONIC_CUMULATIVE_COUNT,
      sourceKey = "src_d100_cum",
      rawId = diamond100.rawId,
      commodityId = diamond100.commodityId,
      observedCount = 6,
      nowSeconds = 32,
    })
    assert.is_false(overLimitRes.ok)
    assert.are.equal("limit_reached_blocked", overLimitRes.outcome)
    assert.are.equal(500, audit:get_summary().diamonds)

    -- 2. 仅有当前库存模式挂起待核对且不盲发，重复观察幂等
    local berry50 = commerce_catalog.find_by_business_id(envCatalog, "berry_50")
    local pending1 = audit:reconcile_delivery({
      deliveryBasis = commerce_audit.DELIVERY_BASIS.MUTABLE_INVENTORY_ONLY,
      rawId = berry50.rawId,
      commodityId = berry50.commodityId,
      observedCount = 1,
      externalEvidence = { note = "disconnect_after_consume" },
      nowSeconds = 40,
    })
    assert.is_true(pending1.ok)
    assert.is_true(pending1.mutated)
    assert.are.equal("pending_verification_recorded", pending1.outcome)
    assert.are.equal(0, audit:get_summary().berries)
    assert.are.equal(1, audit:get_summary().pendingVerificationCount)

    local pending2 = audit:reconcile_delivery({
      deliveryBasis = commerce_audit.DELIVERY_BASIS.MUTABLE_INVENTORY_ONLY,
      rawId = berry50.rawId,
      commodityId = berry50.commodityId,
      observedCount = 1,
      nowSeconds = 41,
    })
    assert.is_true(pending2.ok)
    assert.is_false(pending2.mutated)
    assert.are.equal("pending_verification_exists", pending2.outcome)
    assert.are.equal(1, audit:get_summary().pendingVerificationCount)

    -- 3. 消耗复活次数不回退已入账份数，且同阵亡编号幂等
    local reviveSafe = commerce_catalog.find_by_business_id(envCatalog, "revive_safe")
    local grantRevive = audit:reconcile_delivery({
      deliveryBasis = commerce_audit.DELIVERY_BASIS.UNIQUE_DELIVERY_ID,
      deliveryId = "dlv_revive_safe_1",
      rawId = reviveSafe.rawId,
      commodityId = reviveSafe.commodityId,
      units = 1,
      nowSeconds = 50,
    })
    assert.is_true(grantRevive.ok)
    assert.are.equal(1, audit:get_summary().reviveCharges.safe)

    local use1 = audit:consume_revive_charge({
      reviveType = "safe",
      deathId = "death_001",
      nowSeconds = 60,
    })
    assert.is_true(use1.ok)
    assert.is_true(use1.mutated)
    assert.are.equal(0, audit:get_summary().reviveCharges.safe)
    assert.are.equal(1, audit:get_summary().creditedCountsByBusiness.revive_safe)

    -- 同一 deathId 重复消费幂等；再次消费因余次为 0 拒绝
    local useReplay = audit:consume_revive_charge({
      reviveType = "safe",
      deathId = "death_001",
      nowSeconds = 61,
    })
    assert.is_true(useReplay.ok)
    assert.is_false(useReplay.mutated)
    assert.are.equal("duplicate_death_consume_noop", useReplay.outcome)

    local useEmpty = audit:consume_revive_charge({
      reviveType = "safe",
      deathId = "death_002",
      nowSeconds = 62,
    })
    assert.is_false(useEmpty.ok)
    assert.are.equal("insufficient_revive_charges", useEmpty.outcome)

    -- 重放原交付单不会因余次已消耗而补发
    local replayRevive = audit:reconcile_delivery({
      deliveryBasis = commerce_audit.DELIVERY_BASIS.UNIQUE_DELIVERY_ID,
      deliveryId = "dlv_revive_safe_1",
      rawId = reviveSafe.rawId,
      commodityId = reviveSafe.commodityId,
      units = 1,
      nowSeconds = 63,
    })
    assert.is_true(replayRevive.ok)
    assert.is_false(replayRevive.mutated)
    assert.are.equal(0, audit:get_summary().reviveCharges.safe)
  end)
end)
