local catalog = require("common.core.catalog")
local constants = require("common.core.constants")
local profile_store = require("server.rules.profile_store")
local entitlement_ledger = require("server.rules.entitlement_ledger")
local diamond_ledger = require("server.rules.diamond_ledger")
local shop_view = require("client.rules.shop_view")
local datastore_fixture = require("tests.support.datastore_fixture")
local commodity_fixture = require("tests.support.commodity_fixture")

describe("M0 diamond_100 累计份数记账、永久限购、消费重放与待核对结算", function()
  local TEST_ISOLATION = {
    mapId = "m0_test_map",
    environment = "studio_test",
    dataStoreName = "se_cannon100_m0_test_profiles",
    testScope = "m0_diamond_suite",
    testAccountAlias = "account_a",
  }

  local function create_harness(options)
    local opts = type(options) == "table" and options or {}
    local dsFixture = opts.dsFixture or datastore_fixture.new()
    local storageHandle = dsFixture:open_handle(
      TEST_ISOLATION.dataStoreName,
      TEST_ISOLATION.testScope,
      opts.writerTag or "srv-1"
    )
    local store = profile_store.new({
      storage = storageHandle,
      isolation = TEST_ISOLATION,
    })
    local envCatalog = catalog.build_environment_catalog(
      "studio_test",
      opts.bindings or commodity_fixture.build_default_bindings()
    )
    local cFixture = opts.cFixture or commodity_fixture.new()
    local ledger = entitlement_ledger.new({
      envCatalog = envCatalog,
      profileStore = store,
    })
    local dLedger = diamond_ledger.new({
      envCatalog = envCatalog,
      profileStore = store,
      entitlementLedger = ledger,
      defaultBasis = opts.defaultBasis or diamond_ledger.DELIVERY_BASIS.MONOTONIC_CUMULATIVE_COUNT,
    })
    for _, id in ipairs(envCatalog.orderedIds) do
      if envCatalog.items[id].consumptionMode == catalog.CONSUMPTION_MODES.AMOUNT then
        ledger:register_reconcile_handler(id, dLedger:create_reconcile_handler())
      end
    end
    return dsFixture, store, envCatalog, cFixture, ledger, dLedger
  end

  local function acquire_account(store, accountKey, entryId, ownerId, nowSeconds, alias)
    local res = store:acquire_entry({
      accountKey = accountKey,
      entryId = entryId,
      ownerId = ownerId,
      testAccountAlias = alias or accountKey,
    }, nowSeconds)
    assert.is_true(res.ok, tostring(res.reason))
    return res
  end

  local function seed_legacy_shop(backend)
    backend:seed_raw(TEST_ISOLATION.dataStoreName, TEST_ISOLATION.testScope, "account_a", {
      schemaVersion = 1.0, revision = 8.0, testProgress = 7.0, processedOps = {},
      accountKey = "account_a", lease = { epoch = 3.0, expiresAtSeconds = 0 },
      wallet = { diamondBalance = 275.0 },
      entitlements = {
        autoAimOwned = true, autoAimEnabled = false,
        creditedCounts = { auto_aim = 1.0, diamond_100 = 2.0, ["diamond_100:10002"] = 2.0 },
        pendingVerifications = { __count = 0 }, revocationRecords = { __count = 0 },
      },
    })
  end

  it("旧档浮点整数份数可同步到客户端，补发第三份只增 100 钻", function()
    local backend, store, _, goods, ledger = create_harness()
    seed_legacy_shop(backend)
    acquire_account(store, "account_a", "entry", "owner", 100)
    local view = shop_view.new()
    local function check_shop(count, balance)
      local snapshot = ledger:build_account_shop_state({
        accountKey = "account_a", entryId = "entry", snapshotVersion = count,
        runtimeGoods = goods:get_goods(),
      })
      assert.are.equal("applied", shop_view.apply_shop_state_sync(view, snapshot).action)
      assert.are.equal(count, shop_view.get_item_view(view, "diamond_100").creditedCount)
      assert.is_true(shop_view.get_item_view(view, "auto_aim").owned)
      assert.are.equal(balance, view.diamondBalance)
      assert.are.equal("integer", math.type(view.diamondBalance))
    end
    check_shop(2, 275)
    goods:set_commodity_count("account_a", 10002, 3)
    local result = ledger:reconcile_business_item({
      accountKey = "account_a", entryId = "entry", businessId = "diamond_100",
      trigger = "GoodsPurchaseCompleted", countBefore = 2, nowSeconds = 101,
      platformQuery = goods:query_account_commodity("account_a", 10002, true),
    })
    assert.are.equal(100, result.deltaDiamonds)
    check_shop(3, 375)
  end)

  it("旧档空权益列表追加待核对和撤销记录后，重进仍各有一条且无过期长度标记", function()
    local backend, store, _, _, ledger, diamonds = create_harness()
    seed_legacy_shop(backend)
    acquire_account(store, "account_a", "entry", "owner", 100)
    local pending = ledger:reconcile_business_item({
      accountKey = "account_a", entryId = "entry", businessId = "diamond_100",
      trigger = "GoodsPurchaseCompleted", nowSeconds = 101,
      platformQuery = {
        ok = true, hasCommodity = true, count = 3, verificationId = "pending-1",
        deliveryBasis = diamond_ledger.DELIVERY_BASIS.MUTABLE_INVENTORY_ONLY,
        externalEvidence = { receiptRef = "receipt-1" },
      },
    })
    assert.is_true(pending.mutated)
    assert.is_true(diamonds:record_platform_revocation({
      accountKey = "account_a", entryId = "entry", revocationId = "revoke-1",
      revokedUnits = 1, nowSeconds = 102,
    }).mutated)
    assert.is_true(store:release_entry({ accountKey = "account_a", entryId = "entry" }, 103).ok)
    local _, nextStore = create_harness({ dsFixture = backend, writerTag = "srv-2" })
    local entitlements = acquire_account(nextStore, "account_a", "next", "owner-2", 104).profile.entitlements
    assert.are.equal("pending-1", entitlements.pendingVerifications[1].verificationId)
    assert.are.equal("revoke-1", entitlements.revocationRecords[1].revocationId)
    assert.are.same({ entitlements.pendingVerifications[1] }, entitlements.pendingVerifications)
    assert.are.same({ entitlements.revocationRecords[1] }, entitlements.revocationRecords)
  end)

  it("初始 0 钻石买第 1 份余额为 100 且单次主档转换原子更新，同笔重放仍为 100，第 2 份漏通知后重进补到 200，乙账号仍为 0", function()
    local dsFixture, store, _, cFixture, ledger = create_harness()
    acquire_account(store, "account_a", "entry-a-1", "owner-1", 100, "account_a")
    acquire_account(store, "account_b", "entry-b-1", "owner-1", 100, "account_b")

    assert.are.equal(0, store:get_active_lease("account_a").profile.wallet.diamondBalance)
    assert.are.equal(0, store:get_active_lease("account_b").profile.wallet.diamondBalance)
    local revBefore = store:get_active_lease("account_a").profile.revision

    -- 1) 买第 1 份（累计份数变为 1）
    cFixture:set_commodity_count("account_a", 10002, 1)
    ledger:record_purchase_completed({
      accountKey = "account_a",
      entryId = "entry-a-1",
      goodsId = "raw_diamond_100_001",
      goodsNum = 1,
      isSimulated = true,
      nowSeconds = 110,
    })
    local firstRes = ledger:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "diamond_100",
      trigger = "GoodsPurchaseCompleted",
      countBefore = 0,
      platformQuery = cFixture:query_account_commodity("account_a", 10002, true),
      nowSeconds = 110,
    })
    assert.is_true(firstRes.ok)
    assert.is_true(firstRes.mutated)
    assert.are.equal(100, firstRes.deltaDiamonds)
    assert.are.equal(1, firstRes.deltaUnits)
    assert.are.equal("granted", firstRes.grantOutcome)
    assert.are.equal(diamond_ledger.DELIVERY_BASIS.MONOTONIC_CUMULATIVE_COUNT, firstRes.deliveryBasis)

    local profileA = store:get_active_lease("account_a").profile
    -- 单次主档转换原子更新余额、已入账份数（含道具版本键）与交付依据，revision 严格只增 1
    assert.are.equal(revBefore + 1, profileA.revision)
    assert.are.equal(100, profileA.wallet.diamondBalance)
    assert.are.equal(1, profileA.entitlements.creditedCounts.diamond_100)
    assert.are.equal(1, profileA.entitlements.creditedCounts["diamond_100:10002"])
    assert.is_table(profileA.entitlements.deliveryEvidence.diamond_100)

    -- 2) 同笔重放仍为 100，不重复增发，revision 不变
    local replayRes = ledger:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "diamond_100",
      trigger = "CommodityObtain",
      isBringInto = false,
      countBefore = 1,
      platformQuery = cFixture:query_account_commodity("account_a", 10002, true),
      nowSeconds = 111,
    })
    assert.is_true(replayRes.ok)
    assert.is_false(replayRes.mutated)
    assert.are.equal(0, replayRes.deltaDiamonds)
    assert.are.equal("already_credited_noop", replayRes.grantOutcome)
    assert.are.equal(100, store:get_active_lease("account_a").profile.wallet.diamondBalance)
    assert.are.equal(revBefore + 1, store:get_active_lease("account_a").profile.revision)

    -- 3) 第 2 份购买发生但漏发回调通知（平台侧已到 2 份，服务端未收到回调）
    cFixture:set_commodity_count("account_a", 10002, 2)
    -- 正式离场并清空内存进程，模拟重新入场
    local rel = store:release_entry({ accountKey = "account_a", entryId = "entry-a-1" }, 120)
    assert.is_true(rel.ok)

    local _, store2, _, _, ledger2 = create_harness({
      dsFixture = dsFixture,
      cFixture = cFixture,
      writerTag = "srv-2",
    })
    local acq2 = acquire_account(store2, "account_a", "entry-a-2", "owner-2", 130, "account_a")
    local entryRes = ledger2:reconcile_on_entry({
      accountKey = "account_a",
      entryId = "entry-a-2",
      queryByBusinessId = {
        diamond_100 = cFixture:query_account_commodity("account_a", 10002, true),
      },
      nowSeconds = 131,
    })
    assert.is_true(entryRes.ok)
    assert.is_true(entryRes.items.diamond_100.mutated)
    assert.are.equal(100, entryRes.items.diamond_100.deltaDiamonds)
    assert.are.equal(1, entryRes.items.diamond_100.deltaUnits)
    assert.are.equal(200, entryRes.profile.wallet.diamondBalance)
    assert.are.equal(2, entryRes.profile.entitlements.creditedCounts.diamond_100)
    assert.are.equal(2, entryRes.profile.entitlements.creditedCounts["diamond_100:10002"])
    assert.are.equal(200, entryRes.sessionProfileData.entitlements.diamondBalance)

    -- 乙账号全程不受影响，余额与已入账份数仍为 0；甲账号重进后的商店同步处于 READY 态
    local profileB = store:get_active_lease("account_b").profile
    assert.are.equal(0, profileB.wallet.diamondBalance)
    assert.are.equal(0, profileB.entitlements.creditedCounts.diamond_100 or 0)
    assert.are.equal("ready", acq2.state)
    local shopAfterEntry = ledger2:build_account_shop_state({
      accountKey = "account_a",
      entryId = "entry-a-2",
      snapshotVersion = 1,
      runtimeGoods = cFixture:get_goods(),
    })
    assert.are.equal(constants.RECOVERY_STATUS.READY, shopAfterEntry.recoveryStatus)
  end)

  it("累计份数观察序列 0、1、1、2、1、2 依次仅入账 0、100、0、100、0、0，倒退绝不下调已入账份数，且按道具版本独立计数", function()
    local _, store, _, cFixture, ledger = create_harness()
    acquire_account(store, "account_a", "entry-a-1", "owner-1", 200, "account_a")

    local observedSeq = { 0, 1, 1, 2, 1, 2 }
    local expectedDeltas = { 0, 100, 0, 100, 0, 0 }
    local expectedCredited = { 0, 1, 1, 2, 2, 2 }
    local actualDeltas = {}

    for index = 1, #observedSeq do
      local observed = observedSeq[index]
      cFixture:set_commodity_count("account_a", 10002, observed)
      local res = ledger:reconcile_business_item({
        accountKey = "account_a",
        entryId = "entry-a-1",
        businessId = "diamond_100",
        trigger = "CommodityObtain",
        platformQuery = cFixture:query_account_commodity("account_a", 10002, true),
        nowSeconds = 200 + index,
      })
      assert.is_true(res.ok)
      actualDeltas[index] = res.deltaDiamonds
      local profile = store:get_active_lease("account_a").profile
      assert.are.equal(expectedCredited[index], profile.entitlements.creditedCounts["diamond_100:10002"] or 0)
      assert.are.equal(expectedCredited[index], profile.entitlements.creditedCounts.diamond_100 or 0)
      if index == 5 then
        assert.are.equal("count_regression_noop", res.grantOutcome)
      end
    end

    assert.are.same(expectedDeltas, actualDeltas)
    local afterSeqProfile = store:get_active_lease("account_a").profile
    assert.are.equal(200, afterSeqProfile.wallet.diamondBalance)
    assert.are.equal(2, afterSeqProfile.entitlements.creditedCounts["diamond_100:10002"])

    -- 道具版本升级为 10002:v2（新版本累计计数从 1 起步，不与旧版本 2 冲突，总份数增至 3）
    local v2Res = ledger:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "diamond_100",
      trigger = "GoodsPurchaseCompleted",
      platformQuery = {
        ok = true,
        hasCommodity = true,
        count = 1,
        commodityVersion = "10002:v2",
        sourceKey = "commodity_service:10002:v2",
        deliveryBasis = diamond_ledger.DELIVERY_BASIS.MONOTONIC_CUMULATIVE_COUNT,
        isSimulated = true,
      },
      nowSeconds = 220,
    })
    assert.is_true(v2Res.ok)
    assert.is_true(v2Res.mutated)
    assert.are.equal(100, v2Res.deltaDiamonds)
    local afterV2 = store:get_active_lease("account_a").profile
    assert.are.equal(300, afterV2.wallet.diamondBalance)
    assert.are.equal(2, afterV2.entitlements.creditedCounts["diamond_100:10002"])
    assert.are.equal(1, afterV2.entitlements.creditedCounts["diamond_100:10002:v2"])
    assert.are.equal(3, afterV2.entitlements.creditedCounts.diamond_100)
  end)

  it("同一种交付来源仅采用唯一入账依据：支持逐笔唯一交付编号幂等入账，且同源严禁混用唯一编号与累计份数", function()
    local _, store, _, _, ledger = create_harness()
    acquire_account(store, "account_a", "entry-a-1", "owner-1", 300, "account_a")

    -- 来源 A 锁定为逐笔唯一交付编号
    local d1 = ledger:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "diamond_100",
      trigger = "GoodsPurchaseCompleted",
      platformQuery = {
        ok = true,
        hasCommodity = true,
        count = 1,
        sourceKey = "platform_receipt_source",
        deliveryBasis = diamond_ledger.DELIVERY_BASIS.UNIQUE_DELIVERY_ID,
        deliveryId = "dlv-0001",
        units = 1,
        isSimulated = true,
      },
      nowSeconds = 301,
    })
    assert.is_true(d1.ok)
    assert.is_true(d1.mutated)
    assert.are.equal(100, d1.deltaDiamonds)
    assert.are.equal(diamond_ledger.DELIVERY_BASIS.UNIQUE_DELIVERY_ID, d1.deliveryBasis)

    -- 同一交付编号重放不重复入账
    local d1Replay = ledger:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "diamond_100",
      trigger = "GoodsPurchaseCompleted",
      platformQuery = {
        ok = true,
        hasCommodity = true,
        count = 1,
        sourceKey = "platform_receipt_source",
        deliveryBasis = diamond_ledger.DELIVERY_BASIS.UNIQUE_DELIVERY_ID,
        deliveryId = "dlv-0001",
        units = 1,
        isSimulated = true,
      },
      nowSeconds = 302,
    })
    assert.is_true(d1Replay.ok)
    assert.is_false(d1Replay.mutated)
    assert.are.equal(0, d1Replay.deltaDiamonds)
    assert.are.equal("duplicate_delivery_noop", d1Replay.grantOutcome)
    assert.are.equal(100, store:get_active_lease("account_a").profile.wallet.diamondBalance)

    -- 同一来源尝试切换为累计份数入账：严格拒绝混用，余额与份数零变更
    local mixedReject = ledger:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "diamond_100",
      trigger = "EntryReconcile",
      platformQuery = {
        ok = true,
        hasCommodity = true,
        count = 2,
        sourceKey = "platform_receipt_source",
        deliveryBasis = diamond_ledger.DELIVERY_BASIS.MONOTONIC_CUMULATIVE_COUNT,
        isSimulated = true,
      },
      nowSeconds = 303,
    })
    assert.is_false(mixedReject.ok)
    assert.is_false(mixedReject.mutated)
    assert.are.equal(0, mixedReject.deltaDiamonds)
    assert.are.equal("basis_conflict_rejected", mixedReject.grantOutcome)
    assert.are.equal(100, store:get_active_lease("account_a").profile.wallet.diamondBalance)
    assert.are.equal(1, store:get_active_lease("account_a").profile.entitlements.creditedCounts.diamond_100)

    -- 来源 B 锁定为累计份数后，同样禁止混用唯一交付编号
    acquire_account(store, "account_b", "entry-b-1", "owner-1", 310, "account_b")
    local bCum = ledger:reconcile_business_item({
      accountKey = "account_b",
      entryId = "entry-b-1",
      businessId = "diamond_100",
      trigger = "CommodityObtain",
      platformQuery = {
        ok = true,
        hasCommodity = true,
        count = 1,
        sourceKey = "commodity_service:10002",
        deliveryBasis = diamond_ledger.DELIVERY_BASIS.MONOTONIC_CUMULATIVE_COUNT,
        isSimulated = true,
      },
      nowSeconds = 311,
    })
    assert.is_true(bCum.ok)
    assert.are.equal(100, bCum.deltaDiamonds)

    local bMixedReject = ledger:reconcile_business_item({
      accountKey = "account_b",
      entryId = "entry-b-1",
      businessId = "diamond_100",
      trigger = "GoodsPurchaseCompleted",
      platformQuery = {
        ok = true,
        hasCommodity = true,
        count = 2,
        sourceKey = "commodity_service:10002",
        deliveryBasis = diamond_ledger.DELIVERY_BASIS.UNIQUE_DELIVERY_ID,
        deliveryId = "dlv-b-0002",
        units = 1,
        isSimulated = true,
      },
      nowSeconds = 312,
    })
    assert.is_false(bMixedReject.ok)
    assert.is_false(bMixedReject.mutated)
    assert.are.equal("basis_conflict_rejected", bMixedReject.grantOutcome)
    assert.are.equal(100, store:get_active_lease("account_b").profile.wallet.diamondBalance)
    assert.are.equal(1, store:get_active_lease("account_b").profile.entitlements.creditedCounts.diamond_100)
  end)

  it("永久限购 5 次：买满前 4 份离场重进买第 5 份余额 500，第 6 份被本地与平台限购拦截，跨入场与跨日保留且乙档独立", function()
    local dsFixture, store, _, cFixture, ledger = create_harness()
    acquire_account(store, "account_a", "entry-a-1", "owner-1", 400, "account_a")
    acquire_account(store, "account_b", "entry-b-1", "owner-1", 400, "account_b")

    -- 1) 甲账号买满前 4 份
    for step = 1, 4 do
      local openCheck = ledger:validate_open_panel({
        accountKey = "account_a",
        entryId = "entry-a-1",
        businessId = "diamond_100",
        runtimeGoods = cFixture:get_goods(),
      })
      assert.is_true(openCheck.allowed)

      local buyRes = cFixture:simulate_purchase("account_a", {
        goodsId = "raw_diamond_100_001",
        commodityId = 10002,
        goodsNum = 1,
        delta = 1,
        enforcePlatformLimit = true,
      })
      assert.is_true(buyRes.allowed)

      local rec = ledger:reconcile_business_item({
        accountKey = "account_a",
        entryId = "entry-a-1",
        businessId = "diamond_100",
        trigger = "GoodsPurchaseCompleted",
        platformQuery = cFixture:query_account_commodity("account_a", 10002, true),
        nowSeconds = 400 + step,
      })
      assert.is_true(rec.ok)
      assert.are.equal(100, rec.deltaDiamonds)
    end

    assert.are.equal(400, store:get_active_lease("account_a").profile.wallet.diamondBalance)
    assert.are.equal(4, store:get_active_lease("account_a").profile.entitlements.creditedCounts.diamond_100)

    -- 客户端同步显示「已到账」且仍允许开窗买第 5 份
    local viewA = shop_view.new()
    shop_view.apply_shop_state_sync(viewA, ledger:build_account_shop_state({
      accountKey = "account_a",
      entryId = "entry-a-1",
      snapshotVersion = 1,
      recoveryStatus = constants.RECOVERY_STATUS.READY,
      runtimeGoods = cFixture:get_goods(),
    }))
    local view4 = shop_view.get_item_view(viewA, "diamond_100")
    assert.are.equal(constants.SHOP_ITEM_STATUS.DELIVERED, view4.status)
    assert.are.equal(4, view4.creditedCount)
    assert.is_true(view4.canOpenPanel)

    -- 2) 正式离场并重进，买第 5 份后余额 500
    assert.is_true(store:release_entry({ accountKey = "account_a", entryId = "entry-a-1" }, 420).ok)

    local _, store2, _, _, ledger2 = create_harness({
      dsFixture = dsFixture,
      cFixture = cFixture,
      writerTag = "srv-2",
    })
    acquire_account(store2, "account_a", "entry-a-2", "owner-2", 430, "account_a")
    assert.are.equal(400, store2:get_active_lease("account_a").profile.wallet.diamondBalance)
    assert.is_true(ledger2:validate_open_panel({
      accountKey = "account_a",
      entryId = "entry-a-2",
      businessId = "diamond_100",
      runtimeGoods = cFixture:get_goods(),
    }).allowed)

    local buy5 = cFixture:simulate_purchase("account_a", {
      goodsId = "raw_diamond_100_001",
      commodityId = 10002,
      goodsNum = 1,
      delta = 1,
      enforcePlatformLimit = true,
    })
    assert.is_true(buy5.allowed)
    local rec5 = ledger2:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-2",
      businessId = "diamond_100",
      trigger = "GoodsPurchaseCompleted",
      platformQuery = cFixture:query_account_commodity("account_a", 10002, true),
      nowSeconds = 431,
    })
    assert.is_true(rec5.ok)
    assert.are.equal(100, rec5.deltaDiamonds)
    assert.are.equal(500, store2:get_active_lease("account_a").profile.wallet.diamondBalance)
    assert.are.equal(5, store2:get_active_lease("account_a").profile.entitlements.creditedCounts.diamond_100)

    -- 3) 第 6 份被本地前置校验与平台限购同时拦截，且即使平台计数强行上报 6 也不得超发
    local open6 = ledger2:validate_open_panel({
      accountKey = "account_a",
      entryId = "entry-a-2",
      businessId = "diamond_100",
      runtimeGoods = cFixture:get_goods(),
    })
    assert.is_false(open6.allowed)
    assert.are.equal(constants.REJECT_REASON.PURCHASE_LIMIT_REACHED, open6.reason)

    local platform6 = cFixture:simulate_purchase("account_a", {
      goodsId = "raw_diamond_100_001",
      commodityId = 10002,
      goodsNum = 1,
      delta = 1,
      enforcePlatformLimit = true,
    })
    assert.is_false(platform6.allowed)
    assert.are.equal("platform_purchase_limit_reached", platform6.reason)

    local overflowRes = ledger2:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-2",
      businessId = "diamond_100",
      trigger = "EntryReconcile",
      platformQuery = {
        ok = true,
        hasCommodity = true,
        count = 6,
        isSimulated = true,
      },
      nowSeconds = 432,
    })
    assert.is_true(overflowRes.ok)
    assert.is_false(overflowRes.mutated)
    assert.are.equal(0, overflowRes.deltaDiamonds)
    assert.are.equal("limit_reached_blocked", overflowRes.grantOutcome)
    assert.are.equal(500, store2:get_active_lease("account_a").profile.wallet.diamondBalance)
    assert.are.equal(5, store2:get_active_lease("account_a").profile.entitlements.creditedCounts.diamond_100)

    -- 客户端同步显示「已达限购」且禁止开窗
    shop_view.apply_shop_state_sync(viewA, ledger2:build_account_shop_state({
      accountKey = "account_a",
      entryId = "entry-a-2",
      snapshotVersion = 2,
      recoveryStatus = constants.RECOVERY_STATUS.READY,
      runtimeGoods = cFixture:get_goods(),
    }))
    local view5 = shop_view.get_item_view(viewA, "diamond_100")
    assert.are.equal(constants.SHOP_ITEM_STATUS.LIMIT_REACHED, view5.status)
    assert.is_true(view5.limitReached)
    assert.is_false(view5.canOpenPanel)

    -- 4) 跨入场与跨日（+86400 秒以上）后限购状态依然保留
    assert.is_true(store2:release_entry({ accountKey = "account_a", entryId = "entry-a-2" }, 440).ok)
    local nextDayNow = 440 + 86400 + 3600
    local _, store3, _, _, ledger3 = create_harness({
      dsFixture = dsFixture,
      cFixture = cFixture,
      writerTag = "srv-3",
    })
    acquire_account(store3, "account_a", "entry-a-3", "owner-3", nextDayNow, "account_a")
    local openNextDay = ledger3:validate_open_panel({
      accountKey = "account_a",
      entryId = "entry-a-3",
      businessId = "diamond_100",
      runtimeGoods = cFixture:get_goods(),
    })
    assert.is_false(openNextDay.allowed)
    assert.are.equal(constants.REJECT_REASON.PURCHASE_LIMIT_REACHED, openNextDay.reason)
    assert.are.equal(5, cFixture:get_platform_purchase_count("account_a", "raw_diamond_100_001"))

    -- 5) 乙账号限购额度完全独立，跨日重新入场后仍可正常开窗并买第 1 份
    acquire_account(store3, "account_b", "entry-b-2", "owner-3", nextDayNow, "account_b")
    local openB = ledger3:validate_open_panel({
      accountKey = "account_b",
      entryId = "entry-b-2",
      businessId = "diamond_100",
      runtimeGoods = cFixture:get_goods(),
    })
    assert.is_true(openB.allowed)
    local buyB1 = cFixture:simulate_purchase("account_b", {
      goodsId = "raw_diamond_100_001",
      commodityId = 10002,
      goodsNum = 1,
      delta = 1,
      enforcePlatformLimit = true,
    })
    assert.is_true(buyB1.allowed)
    local recB1 = ledger3:reconcile_business_item({
      accountKey = "account_b",
      entryId = "entry-b-2",
      businessId = "diamond_100",
      trigger = "GoodsPurchaseCompleted",
      platformQuery = cFixture:query_account_commodity("account_b", 10002, true),
      nowSeconds = nextDayNow + 1,
    })
    assert.is_true(recB1.ok)
    assert.are.equal(100, store3:get_active_lease("account_b").profile.wallet.diamondBalance)
    assert.are.equal(1, store3:get_active_lease("account_b").profile.entitlements.creditedCounts.diamond_100)
  end)

  it("入账 100 钻石后带操作编号花掉，再重放原回调、离场重进与人工复查余额保持 0 且原份数仍记为已入账", function()
    local dsFixture, store, _, cFixture, ledger, dLedger = create_harness()
    acquire_account(store, "account_a", "entry-a-1", "owner-1", 500, "account_a")

    -- 1) 入账第 1 份 100 钻石
    cFixture:set_commodity_count("account_a", 10002, 1)
    local grant1 = ledger:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "diamond_100",
      trigger = "GoodsPurchaseCompleted",
      platformQuery = cFixture:query_account_commodity("account_a", 10002, true),
      nowSeconds = 501,
    })
    assert.is_true(grant1.ok)
    assert.are.equal(100, store:get_active_lease("account_a").profile.wallet.diamondBalance)
    assert.are.equal(1, store:get_active_lease("account_a").profile.entitlements.creditedCounts.diamond_100)

    -- 2) 使用带操作编号的钻石扣减规则花掉 100 钻石
    local spendRes = dLedger:spend_diamonds({
      accountKey = "account_a",
      entryId = "entry-a-1",
      opId = "spend:m0_verify:1",
      amount = 100,
      reason = "m0_spend_replay_verification",
      nowSeconds = 505,
    })
    assert.is_true(spendRes.ok)
    assert.is_false(spendRes.idempotentReplay)
    assert.are.equal(0, spendRes.diamondBalance)
    assert.are.equal(100, spendRes.spentAmount)
    assert.are.equal(0, store:get_active_lease("account_a").profile.wallet.diamondBalance)
    -- 已入账份数绝不因钻石被花掉而回退
    assert.are.equal(1, store:get_active_lease("account_a").profile.entitlements.creditedCounts.diamond_100)
    assert.are.equal(1, store:get_active_lease("account_a").profile.entitlements.creditedCounts["diamond_100:10002"])

    -- 同一扣减操作编号重放返回原结果（幂等），且余额不足时新扣减被拒
    local spendReplay = dLedger:spend_diamonds({
      accountKey = "account_a",
      entryId = "entry-a-1",
      opId = "spend:m0_verify:1",
      amount = 100,
      reason = "m0_spend_replay_verification",
      nowSeconds = 506,
    })
    assert.is_true(spendReplay.ok)
    assert.is_true(spendReplay.idempotentReplay)
    assert.are.equal(0, spendReplay.diamondBalance)

    local insufficient = dLedger:spend_diamonds({
      accountKey = "account_a",
      entryId = "entry-a-1",
      opId = "spend:m0_verify:2",
      amount = 10,
      reason = "m0_spend_replay_verification",
      nowSeconds = 507,
    })
    assert.is_false(insufficient.ok)
    assert.are.equal("insufficient_diamonds", insufficient.reason)
    assert.are.equal(0, store:get_active_lease("account_a").profile.wallet.diamondBalance)

    -- 3) 重放原 GoodsPurchaseCompleted / CommodityObtain 回调并核对：余额仍为 0，原份数仍为 1
    ledger:record_purchase_completed({
      accountKey = "account_a",
      entryId = "entry-a-1",
      goodsId = "raw_diamond_100_001",
      goodsNum = 1,
      isSimulated = true,
      nowSeconds = 510,
    })
    local replayCb = ledger:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "diamond_100",
      trigger = "GoodsPurchaseCompleted",
      platformQuery = cFixture:query_account_commodity("account_a", 10002, true),
      nowSeconds = 510,
    })
    assert.is_true(replayCb.ok)
    assert.is_false(replayCb.mutated)
    assert.are.equal(0, replayCb.deltaDiamonds)
    assert.are.equal(0, store:get_active_lease("account_a").profile.wallet.diamondBalance)
    assert.are.equal(1, store:get_active_lease("account_a").profile.entitlements.creditedCounts.diamond_100)

    -- 4) 正式离场并重新入场重查：余额仍为 0，原份数仍为 1
    assert.is_true(store:release_entry({ accountKey = "account_a", entryId = "entry-a-1" }, 520).ok)
    local _, store2, _, _, ledger2 = create_harness({
      dsFixture = dsFixture,
      cFixture = cFixture,
      writerTag = "srv-2",
    })
    acquire_account(store2, "account_a", "entry-a-2", "owner-2", 530, "account_a")
    local reEntryRes = ledger2:reconcile_on_entry({
      accountKey = "account_a",
      entryId = "entry-a-2",
      queryByBusinessId = {
        diamond_100 = cFixture:query_account_commodity("account_a", 10002, true),
      },
      nowSeconds = 531,
    })
    assert.is_true(reEntryRes.ok)
    assert.is_false(reEntryRes.items.diamond_100.mutated)
    assert.are.equal(0, store2:get_active_lease("account_a").profile.wallet.diamondBalance)
    assert.are.equal(1, store2:get_active_lease("account_a").profile.entitlements.creditedCounts.diamond_100)

    -- 5) 人工复查再次核对：余额仍为 0，原份数仍为 1
    local manualReview = ledger2:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-2",
      businessId = "diamond_100",
      trigger = "ManualReview",
      platformQuery = cFixture:query_account_commodity("account_a", 10002, true),
      nowSeconds = 535,
    })
    assert.is_true(manualReview.ok)
    assert.is_false(manualReview.mutated)
    assert.are.equal(0, manualReview.deltaDiamonds)
    assert.are.equal(0, store2:get_active_lease("account_a").profile.wallet.diamondBalance)
    assert.are.equal(1, store2:get_active_lease("account_a").profile.entitlements.creditedCounts.diamond_100)
  end)

  it("仅查得到可变当前库存且无历史依据时，保留「交付依据待核实」记录与外部消费证据且不自动入账，取得可信凭据后沿同一路径仅结算一次并去重", function()
    local _, store, _, cFixture, ledger, dLedger = create_harness()
    acquire_account(store, "account_a", "entry-a-1", "owner-1", 600, "account_a")

    -- 1) 可变库存来源查到当前库存为 1 且无历史变化可复查，附带外部消费证据
    local pendingRes = ledger:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "diamond_100",
      trigger = "GoodsPurchaseCompleted",
      platformQuery = {
        ok = true,
        hasCommodity = true,
        count = 1,
        sourceKey = "mutable_inventory_source",
        deliveryBasis = diamond_ledger.DELIVERY_BASIS.MUTABLE_INVENTORY_ONLY,
        verificationId = "verify:acc_a:receipt_001",
        externalEvidence = {
          receiptRef = "ext-receipt-001",
          channel = "studio_payment",
          reportedGoodsNum = 1,
        },
        isSimulated = true,
      },
      nowSeconds = 601,
    })
    assert.is_true(pendingRes.ok)
    assert.is_true(pendingRes.mutated)
    assert.are.equal(0, pendingRes.deltaDiamonds)
    assert.are.equal(0, pendingRes.deltaUnits)
    assert.are.equal("pending_verification_recorded", pendingRes.grantOutcome)
    assert.are.equal("verify:acc_a:receipt_001", pendingRes.verificationId)

    -- 未自动入账，余额与已入账份数均保持 0，主档保留「交付依据待核实」记录与外部消费证据
    local profilePending = store:get_active_lease("account_a").profile
    assert.are.equal(0, profilePending.wallet.diamondBalance)
    assert.are.equal(0, profilePending.entitlements.creditedCounts.diamond_100 or 0)
    assert.are.equal(1, #profilePending.entitlements.pendingVerifications)
    local pv = profilePending.entitlements.pendingVerifications[1]
    assert.are.equal("verify:acc_a:receipt_001", pv.verificationId)
    assert.are.equal("diamond_100", pv.businessId)
    assert.are.equal("交付依据待核实", pv.statusLabel)
    assert.is_false(pv.resolved)
    assert.are.equal(1, pv.observedInventoryCount)
    assert.are.equal("ext-receipt-001", pv.externalEvidence.receiptRef)

    -- 同证据再次触发核对不会生成重复待核对条目，也绝不自动入账
    local dupPending = ledger:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "diamond_100",
      trigger = "EntryReconcile",
      platformQuery = {
        ok = true,
        hasCommodity = true,
        count = 1,
        sourceKey = "mutable_inventory_source",
        deliveryBasis = diamond_ledger.DELIVERY_BASIS.MUTABLE_INVENTORY_ONLY,
        verificationId = "verify:acc_a:receipt_001",
        externalEvidence = {
          receiptRef = "ext-receipt-001",
        },
        isSimulated = true,
      },
      nowSeconds = 602,
    })
    assert.is_true(dupPending.ok)
    assert.is_false(dupPending.mutated)
    assert.are.equal(0, dupPending.deltaDiamonds)
    assert.are.equal("pending_verification_exists", dupPending.grantOutcome)
    assert.are.equal(1, #store:get_active_lease("account_a").profile.entitlements.pendingVerifications)

    -- 未显式传 verificationId 时按稳定特征去重：跨不同时间戳多次重查同一未变可变库存只保留 1 条待核对记录
    acquire_account(store, "account_c", "entry-c-1", "owner-1", 600, "account_c")
    local autoId1 = ledger:reconcile_business_item({
      accountKey = "account_c",
      entryId = "entry-c-1",
      businessId = "diamond_100",
      trigger = "GoodsPurchaseCompleted",
      platformQuery = {
        ok = true,
        hasCommodity = true,
        count = 1,
        sourceKey = "mutable_inventory_source",
        deliveryBasis = diamond_ledger.DELIVERY_BASIS.MUTABLE_INVENTORY_ONLY,
        isSimulated = true,
      },
      nowSeconds = 605,
    })
    assert.is_true(autoId1.ok)
    assert.is_true(autoId1.mutated)
    assert.are.equal("pending_verification_recorded", autoId1.grantOutcome)

    local autoId2 = ledger:reconcile_business_item({
      accountKey = "account_c",
      entryId = "entry-c-1",
      businessId = "diamond_100",
      trigger = "EntryReconcile",
      platformQuery = {
        ok = true,
        hasCommodity = true,
        count = 1,
        sourceKey = "mutable_inventory_source",
        deliveryBasis = diamond_ledger.DELIVERY_BASIS.MUTABLE_INVENTORY_ONLY,
        isSimulated = true,
      },
      nowSeconds = 625,
    })
    assert.is_true(autoId2.ok)
    assert.is_false(autoId2.mutated)
    assert.are.equal("pending_verification_exists", autoId2.grantOutcome)
    assert.are.equal(autoId1.verificationId, autoId2.verificationId)
    assert.are.equal(1, #store:get_active_lease("account_c").profile.entitlements.pendingVerifications)

    -- 客户端同步显示「待核对」且暂停重复购买
    local viewA = shop_view.new()
    shop_view.apply_shop_state_sync(viewA, ledger:build_account_shop_state({
      accountKey = "account_a",
      entryId = "entry-a-1",
      snapshotVersion = 1,
      recoveryStatus = constants.RECOVERY_STATUS.READY,
      runtimeGoods = cFixture:get_goods(),
    }))
    local pendingView = shop_view.get_item_view(viewA, "diamond_100")
    assert.are.equal(constants.SHOP_ITEM_STATUS.PENDING_VERIFICATION, pendingView.status)
    assert.are.equal("待核对", pendingView.statusLabel)
    assert.is_false(pendingView.canOpenPanel)

    -- 2) 不可信凭据类型被拒，绝不结算
    local badCred = dLedger:settle_pending_verification({
      accountKey = "account_a",
      entryId = "entry-a-1",
      verificationId = "verify:acc_a:receipt_001",
      credential = {
        credentialId = "cred-untrusted-001",
        credentialType = "client_claim",
        confirmedUnits = 1,
      },
      nowSeconds = 605,
    })
    assert.is_false(badCred.ok)
    assert.are.equal("untrusted_credential_type", badCred.reason)
    assert.are.equal(0, store:get_active_lease("account_a").profile.wallet.diamondBalance)

    -- 3) 取得平台确认凭据后，沿同一记账路径单次主档转换结算一次
    local revBeforeSettle = store:get_active_lease("account_a").profile.revision
    local settleRes = dLedger:settle_pending_verification({
      accountKey = "account_a",
      entryId = "entry-a-1",
      verificationId = "verify:acc_a:receipt_001",
      credential = {
        credentialId = "plat-confirm-001",
        credentialType = diamond_ledger.CREDENTIAL_TYPES.PLATFORM_CONFIRMATION,
        confirmedUnits = 1,
        evidence = { auditor = "platform_ops" },
      },
      nowSeconds = 610,
    })
    assert.is_true(settleRes.ok)
    assert.is_true(settleRes.mutated)
    assert.are.equal(100, settleRes.deltaDiamonds)
    assert.are.equal(1, settleRes.deltaUnits)
    assert.are.equal("settled", settleRes.grantOutcome)

    local settledProfile = store:get_active_lease("account_a").profile
    assert.are.equal(revBeforeSettle + 1, settledProfile.revision)
    assert.are.equal(100, settledProfile.wallet.diamondBalance)
    assert.are.equal(1, settledProfile.entitlements.creditedCounts.diamond_100)
    assert.are.equal(1, settledProfile.entitlements.creditedCounts["diamond_100:10002"])
    assert.is_true(settledProfile.entitlements.pendingVerifications[1].resolved)
    assert.are.equal("plat-confirm-001", settledProfile.entitlements.pendingVerifications[1].resolvedDeliveryId)

    -- 重复结算同一 verificationId 幂等去重
    local settleReplay = dLedger:settle_pending_verification({
      accountKey = "account_a",
      entryId = "entry-a-1",
      verificationId = "verify:acc_a:receipt_001",
      credential = {
        credentialId = "plat-confirm-001",
        credentialType = diamond_ledger.CREDENTIAL_TYPES.PLATFORM_CONFIRMATION,
        confirmedUnits = 1,
      },
      nowSeconds = 611,
    })
    assert.is_true(settleReplay.ok)
    assert.is_false(settleReplay.mutated)
    assert.are.equal(0, settleReplay.deltaDiamonds)
    assert.are.equal("already_resolved_noop", settleReplay.grantOutcome)
    assert.are.equal(100, store:get_active_lease("account_a").profile.wallet.diamondBalance)

    -- 若再把同一 credentialId 作为新待核对或唯一交付编号重放，同样因共用 deliveries 去重表而拒绝二次入账
    local replayViaDelivery = ledger:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "diamond_100",
      trigger = "GoodsPurchaseCompleted",
      platformQuery = {
        ok = true,
        hasCommodity = true,
        count = 1,
        sourceKey = "platform_receipt_source",
        deliveryBasis = diamond_ledger.DELIVERY_BASIS.UNIQUE_DELIVERY_ID,
        deliveryId = "plat-confirm-001",
        units = 1,
        isSimulated = true,
      },
      nowSeconds = 612,
    })
    assert.is_true(replayViaDelivery.ok)
    assert.is_false(replayViaDelivery.mutated)
    assert.are.equal(0, replayViaDelivery.deltaDiamonds)
    assert.are.equal("duplicate_delivery_noop", replayViaDelivery.grantOutcome)
    assert.are.equal(100, store:get_active_lease("account_a").profile.wallet.diamondBalance)

    -- 客户端同步恢复为「已到账」且允许继续购买后续份数
    shop_view.apply_shop_state_sync(viewA, ledger:build_account_shop_state({
      accountKey = "account_a",
      entryId = "entry-a-1",
      snapshotVersion = 2,
      recoveryStatus = constants.RECOVERY_STATUS.READY,
      runtimeGoods = cFixture:get_goods(),
    }))
    local settledView = shop_view.get_item_view(viewA, "diamond_100")
    assert.are.equal(constants.SHOP_ITEM_STATUS.DELIVERED, settledView.status)
    assert.is_true(settledView.canOpenPanel)
  end)

  it("平台撤销涉及已消费余额时只记录原始值与当前账本快照，绝不凭猜测调整余额或已入账份数", function()
    local _, store, _, cFixture, ledger, dLedger = create_harness()
    acquire_account(store, "account_a", "entry-a-1", "owner-1", 700, "account_a")

    -- 入账 100 钻石并花掉 100 钻石（余额变为 0，已入账份数为 1）
    cFixture:set_commodity_count("account_a", 10002, 1)
    ledger:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "diamond_100",
      trigger = "GoodsPurchaseCompleted",
      platformQuery = cFixture:query_account_commodity("account_a", 10002, true),
      nowSeconds = 701,
    })
    local spent = dLedger:spend_diamonds({
      accountKey = "account_a",
      entryId = "entry-a-1",
      opId = "spend:before_revoke:1",
      amount = 100,
      reason = "m0_spend_replay_verification",
      nowSeconds = 702,
    })
    assert.is_true(spent.ok)
    assert.are.equal(0, store:get_active_lease("account_a").profile.wallet.diamondBalance)

    -- 收到平台撤销 1 份（100 钻）通知：涉及已消费余额
    local rawPlatformPayload = {
      platformEvent = "RefundRevoked",
      goodsId = "raw_diamond_100_001",
      revokedUnits = 1,
      revokedAmount = 100,
      reasonCode = "chargeback_test",
    }
    local revokeRes = dLedger:record_platform_revocation({
      accountKey = "account_a",
      entryId = "entry-a-1",
      revocationId = "revoke:001",
      revokedUnits = 1,
      revokedDiamonds = 100,
      rawPayload = rawPlatformPayload,
      nowSeconds = 710,
    })
    assert.is_true(revokeRes.ok)
    assert.is_true(revokeRes.mutated)
    assert.is_true(revokeRes.involvesSpentBalance)
    assert.is_false(revokeRes.balanceAdjusted)
    assert.is_false(revokeRes.creditedCountAdjusted)
    assert.are.equal("revocation_recorded_only", revokeRes.grantOutcome)

    local afterRevoke = store:get_active_lease("account_a").profile
    -- 余额与已入账份数均零修改
    assert.are.equal(0, afterRevoke.wallet.diamondBalance)
    assert.are.equal(1, afterRevoke.entitlements.creditedCounts.diamond_100)
    assert.are.equal(1, afterRevoke.entitlements.creditedCounts["diamond_100:10002"])
    -- 原始撤销值与账本现场快照完整保留
    assert.are.equal(1, #afterRevoke.entitlements.revocationRecords)
    local rec = afterRevoke.entitlements.revocationRecords[1]
    assert.are.equal("revoke:001", rec.revocationId)
    assert.are.equal(1, rec.revokedUnits)
    assert.are.equal(100, rec.revokedDiamonds)
    assert.is_true(rec.involvesSpentBalance)
    assert.is_false(rec.adjustmentApplied)
    assert.are.equal(0, rec.observedDiamondBalance)
    assert.are.equal(1, rec.observedCreditedUnits)
    assert.are.same(rawPlatformPayload, rec.rawPayload)

    -- 同一 revocationId 重放幂等去重，不重复追加记录
    local revokeReplay = dLedger:record_platform_revocation({
      accountKey = "account_a",
      entryId = "entry-a-1",
      revocationId = "revoke:001",
      revokedUnits = 1,
      revokedDiamonds = 100,
      rawPayload = rawPlatformPayload,
      nowSeconds = 711,
    })
    assert.is_true(revokeReplay.ok)
    assert.is_false(revokeReplay.mutated)
    assert.is_true(revokeReplay.idempotentReplay)
    assert.are.equal(1, #store:get_active_lease("account_a").profile.entitlements.revocationRecords)
  end)

  it("可信人工凭据沿同一路径结算且同样受永久限购 5 次约束，可变库存为 0 且无外部证据时不产生无效待核对", function()
    local _, store, _, _, ledger, dLedger = create_harness()
    acquire_account(store, "account_a", "entry-a-1", "owner-1", 800, "account_a")

    -- 可变库存为 0 且无外部证据 -> noop，不产生无效待核对
    local zeroMutable = ledger:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "diamond_100",
      trigger = "EntryReconcile",
      platformQuery = {
        ok = true,
        hasCommodity = false,
        count = 0,
        sourceKey = "mutable_inventory_source",
        deliveryBasis = diamond_ledger.DELIVERY_BASIS.MUTABLE_INVENTORY_ONLY,
        isSimulated = true,
      },
      nowSeconds = 801,
    })
    assert.is_true(zeroMutable.ok)
    assert.is_false(zeroMutable.mutated)
    assert.are.equal("mutable_inventory_zero_noop", zeroMutable.grantOutcome)
    assert.are.equal(0, #store:get_active_lease("account_a").profile.entitlements.pendingVerifications)

    -- 记录 2 条待核对（各 1 份），先买满 4 份，第 1 条人工凭据结算到 5 份（500 钻），第 2 条受永久限购 5 拦截
    local cum4 = ledger:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "diamond_100",
      trigger = "EntryReconcile",
      platformQuery = {
        ok = true,
        hasCommodity = true,
        count = 4,
        sourceKey = "commodity_service:10002",
        deliveryBasis = diamond_ledger.DELIVERY_BASIS.MONOTONIC_CUMULATIVE_COUNT,
        isSimulated = true,
      },
      nowSeconds = 802,
    })
    assert.is_true(cum4.ok)
    assert.are.equal(400, store:get_active_lease("account_a").profile.wallet.diamondBalance)

    ledger:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "diamond_100",
      trigger = "ManualReview",
      platformQuery = {
        ok = true,
        hasCommodity = true,
        count = 1,
        sourceKey = "mutable_inventory_source",
        deliveryBasis = diamond_ledger.DELIVERY_BASIS.MUTABLE_INVENTORY_ONLY,
        verificationId = "verify:manual:1",
        externalEvidence = { ticket = "ops-001" },
        isSimulated = true,
      },
      nowSeconds = 803,
    })
    ledger:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "diamond_100",
      trigger = "ManualReview",
      platformQuery = {
        ok = true,
        hasCommodity = true,
        count = 1,
        sourceKey = "mutable_inventory_source",
        deliveryBasis = diamond_ledger.DELIVERY_BASIS.MUTABLE_INVENTORY_ONLY,
        verificationId = "verify:manual:2",
        externalEvidence = { ticket = "ops-002" },
        isSimulated = true,
      },
      nowSeconds = 804,
    })

    local settle5 = dLedger:settle_pending_verification({
      accountKey = "account_a",
      entryId = "entry-a-1",
      verificationId = "verify:manual:1",
      credential = {
        credentialId = "manual-cred-001",
        credentialType = diamond_ledger.CREDENTIAL_TYPES.TRUSTED_MANUAL_CREDENTIAL,
        confirmedUnits = 1,
      },
      nowSeconds = 805,
    })
    assert.is_true(settle5.ok)
    assert.is_true(settle5.mutated)
    assert.are.equal(100, settle5.deltaDiamonds)
    assert.are.equal(500, store:get_active_lease("account_a").profile.wallet.diamondBalance)
    assert.are.equal(5, store:get_active_lease("account_a").profile.entitlements.creditedCounts.diamond_100)

    -- 已满 5 份，第 2 条待核对即便凭人工凭据结算也不得突破永久限购 5
    local settle6 = dLedger:settle_pending_verification({
      accountKey = "account_a",
      entryId = "entry-a-1",
      verificationId = "verify:manual:2",
      credential = {
        credentialId = "manual-cred-002",
        credentialType = diamond_ledger.CREDENTIAL_TYPES.TRUSTED_MANUAL_CREDENTIAL,
        confirmedUnits = 1,
      },
      nowSeconds = 806,
    })
    assert.is_true(settle6.ok)
    assert.is_false(settle6.mutated)
    assert.are.equal(0, settle6.deltaDiamonds)
    assert.are.equal("limit_reached_blocked", settle6.grantOutcome)
    assert.are.equal(500, store:get_active_lease("account_a").profile.wallet.diamondBalance)
    assert.are.equal(5, store:get_active_lease("account_a").profile.entitlements.creditedCounts.diamond_100)
  end)
  it("M2 商城礼包购肤后两包钻石丢回包、换服接管与重放仍为 200", function()
    local backend, store, _, _, ledger = create_harness({ bindings = commodity_fixture.shop_catalog() })
    local first = acquire_account(store, "account_a", "e1", "srv-1", 10)
    assert.are.equal(0, first.profile.wallet.diamondBalance)
    local pack = { ok = true, hasCommodity = true, isSimulated = true }
    local granted = ledger:reconcile_business_item({
      accountKey = "account_a", entryId = "e1", businessId = "ship_pack", platformQuery = pack, nowSeconds = 11,
    })
    assert.are.equal(6800, granted.profile.wallet.diamondBalance)
    local purchase = {
      accountKey = "account_a", entryId = "e1", businessId = "skin_01",
      action = "buy_skin", operationId = "buy", nowSeconds = 12,
    }
    local bought = ledger:shop_action(purchase)
    assert.is_true(bought.ok)
    assert.are.equal(0, bought.profile.wallet.diamondBalance)
    assert.are.equal(11, require("common.domain.ship_stats").resolve(bought.profile).speed)
    assert.is_true(ledger:shop_action(purchase).idempotentReplay)
    local function delivery(id)
      return { ok = true, deliveryId = id, units = 1, isSimulated = true }
    end
    backend:queue_update_fault(store:get_active_lease("account_a").storageKey, { kind = "unknown_after_commit" })
    local paid = ledger:reconcile_business_item({
      accountKey = "account_a", entryId = "e1", businessId = "diamond_100",
      platformQuery = delivery("first"), nowSeconds = 13,
    })
    assert.are.equal(100, paid.profile.wallet.diamondBalance)
    assert.is_true(store:release_entry({ accountKey = "account_a", entryId = "e1" }, 14).ok)
    local _, nextStore, _, _, nextLedger = create_harness({
      dsFixture = backend, writerTag = "srv-2", bindings = commodity_fixture.shop_catalog(),
    })
    acquire_account(nextStore, "account_a", "e2", "srv-2", 15)
    assert.is_false(ledger:shop_action(purchase).ok)
    for _, id in ipairs({ "second", "first", "second" }) do
      local res = nextLedger:reconcile_on_entry({
        accountKey = "account_a", entryId = "e2", nowSeconds = 16,
        queryByBusinessId = { ship_pack = pack, diamond_100 = delivery(id) },
      })
      assert.is_true(res.ok)
      assert.are.equal(200, res.profile.wallet.diamondBalance)
      assert.are.equal("skin_01", res.profile.equipment.skinKey)
      assert.is_true(res.profile.entitlements.packs.ship_pack.granted)
    end
  end)
  it("M2 商城金豆先到拒钻购，迟到只退实扣一次并保留改装", function()
    local _, store, _, _, ledger = create_harness({ bindings = commodity_fixture.shop_catalog() })
    acquire_account(store, "account_a", "e1", "srv-1", 10)
    local function deliver(id)
      return ledger:reconcile_business_item({
        accountKey = "account_a", entryId = "e1", businessId = id, nowSeconds = 11,
        trigger = "GoodsPurchaseCompleted", platformQuery = { ok = true, hasCommodity = true, isSimulated = true },
      }).profile
    end
    local function action(id, kind)
      return ledger:shop_action({
        accountKey = "account_a", entryId = "e1", businessId = id, action = kind,
        operationId = kind .. id, nowSeconds = 11,
      })
    end
    deliver("ship_pack")
    assert.are.equal("skin_02", deliver("skin_02").equipment.skinKey)
    assert.are.equal("already_owned", action("skin_02", "buy_skin").detail)
    assert.are.equal("insufficient_diamonds", action("skin_10", "buy_skin").detail)
    assert.is_true(action("skin_01", "buy_skin").ok)
    assert.is_true(action("skin_02", "equip_skin").ok)
    for _ = 1, 2 do
      local profile = deliver("skin_01")
      assert.are.equal(6800, profile.wallet.diamondBalance)
      assert.are.equal("skin_02", profile.equipment.skinKey)
    end
    local equipped = action("skin_01", "equip_skin")
    assert.are.equal(11, require("common.domain.ship_stats").resolve(equipped.profile).speed)
    assert.are.equal(6800, equipped.profile.wallet.diamondBalance)
  end)
  it("M2 商城按商品分别核对重复购买，复活只加次数，裸库存保留待核对", function()
    local _, store, _, _, ledger, amounts = create_harness({
      bindings = commodity_fixture.shop_catalog(), defaultBasis = diamond_ledger.DELIVERY_BASIS.MUTABLE_INVENTORY_ONLY,
    })
    acquire_account(store, "account_a", "e1", "srv-1", 10)
    local function check(id, proof)
      proof.ok, proof.isSimulated = true, true
      local result = ledger:reconcile_business_item({
        accountKey = "account_a", entryId = "e1", businessId = id, nowSeconds = 11, platformQuery = proof,
      })
      assert.is_true(result.ok, result.grantOutcome)
      return result.profile
    end
    for _ = 1, 2 do
      assert.are.equal(200, check("berry_200", { deliveryId = "berry" }).wallet.beriBalance)
      assert.are.equal(500, check("diamond_500", { deliveryId = "diamonds" }).wallet.diamondBalance)
      assert.are.equal(2, check("revive_now", { countSemantics = "monotonic_cumulative", count = 2 }).reviveCounts.revive_now)
      assert.are.equal(1, check("revive_safe", { deliveryId = "safe" }).reviveCounts.revive_safe)
    end
    local held = check("revive_now", { count = 5 })
    assert.are.equal(2, held.reviveCounts.revive_now)
    assert.is_nil(held.pendingDeath)
    local pending = held.entitlements.pendingVerifications[1]
    assert.are.equal("revive_now", pending.businessId)
    local result = amounts:settle_pending_verification({
      accountKey = "account_a", entryId = "e1", businessId = "revive_now",
      verificationId = pending.verificationId, nowSeconds = 12,
      credential = { credentialType = "platform_confirmation", credentialId = "another" },
    })
    assert.is_false(result.ok)
    assert.are.equal("basis_conflict_rejected", result.reason)
  end)
  local function pending_shop()
    local bindings, runtimeGoods = commodity_fixture.shop_catalog()
    local _, store, _, _, ledger, amounts = create_harness({ bindings = bindings })
    acquire_account(store, "account_a", "e1", "srv-1", 10)
    local function observe(id, trigger, count, verificationId)
      return ledger:reconcile_business_item({
        accountKey = "account_a", entryId = "e1", businessId = id, trigger = trigger, nowSeconds = 11,
        platformQuery = {
          ok = true, isSimulated = true, sourceKey = "shared", commodityVersion = "v1",
          countSemantics = "mutable_inventory", count = count, verificationId = verificationId,
        },
      })
    end
    local function settle(id, verificationId, receipt)
      return amounts:settle_pending_verification({
        accountKey = "account_a", entryId = "e1", businessId = id, verificationId = verificationId,
        credential = { credentialType = "platform_confirmation", credentialId = receipt }, nowSeconds = 12,
      })
    end
    local function item(id)
      local view = shop_view.new()
      shop_view.apply_shop_state_sync(view, ledger:build_account_shop_state({
        accountKey = "account_a", entryId = "e1", runtimeGoods = runtimeGoods,
      }))
      return shop_view.get_item_view(view, id)
    end
    return store, observe, settle, item
  end

  it("两种复活同来源、版本、库存及核对号时，分别查重、结算与解锁", function()
    for _, explicit in ipairs({ false, true }) do
      local store, observe, settle, item = pending_shop()
      local key = explicit and "same" or nil
      local now = observe("revive_now", "GoodsPurchaseCompleted", 1, key)
      local safe = observe("revive_safe", "GoodsPurchaseCompleted", 1, key)
      assert.is_true(now.mutated and safe.mutated)
      assert.is_false(observe("revive_safe", "CommodityObtain", 1, key).mutated)
      assert.are.equal(1, settle("revive_safe", safe.verificationId, "paid").deltaUnits)
      assert.are.equal("待核对", item("revive_now").statusLabel)
      assert.are.equal(1, settle("revive_now", now.verificationId, "paid").deltaUnits)
      local saved = store:get_active_lease("account_a").profile
      assert.are.same({ revive_now = 1, revive_safe = 1 }, saved.reviveCounts)
    end
  end)

  it("复活购买零库存到获得一份沿用同一线索，确认后重查库存保持解锁", function()
    local store, observe, settle, item = pending_shop()
    local first = observe("revive_safe", "GoodsPurchaseCompleted", 0)
    local second = observe("revive_safe", "CommodityObtain", 1)
    assert.are.equal(first.verificationId, second.verificationId)
    assert.are.equal(1, item("revive_safe").pendingVerificationCount)
    assert.are.equal(1, settle("revive_safe", second.verificationId, "proof").deltaUnits)
    assert.are.equal(0, settle("revive_safe", first.verificationId, "proof").deltaUnits)
    observe("revive_safe", "EntryReconcile", 1)
    assert.are.equal(0, item("revive_safe").pendingVerificationCount)
    assert.is_true(item("revive_safe").canOpenPanel)
    assert.are.equal(1, store:get_active_lease("account_a").profile.reviveCounts.revive_safe)
  end)

  it("复活复购时库存从一到二只留一条待核对，确认后可再次购买", function()
    local store, observe, settle, item = pending_shop()
    local first = observe("revive_safe", "GoodsPurchaseCompleted", 0)
    observe("revive_safe", "CommodityObtain", 1)
    assert.are.equal(1, settle("revive_safe", first.verificationId, "first").deltaUnits)
    local purchase = observe("revive_safe", "GoodsPurchaseCompleted", 1)
    local delivery = observe("revive_safe", "CommodityObtain", 2)
    assert.are.equal(purchase.verificationId, delivery.verificationId)
    assert.are.equal(1, item("revive_safe").pendingVerificationCount)
    assert.are.equal(1, settle("revive_safe", delivery.verificationId, "second").deltaUnits)
    observe("revive_safe", "EntryReconcile", 2)
    assert.are.equal(0, item("revive_safe").pendingVerificationCount)
    assert.is_true(item("revive_safe").canOpenPanel)
    assert.are.equal(2, store:get_active_lease("account_a").profile.reviveCounts.revive_safe)
  end)

  it("复购先收到获得通知再收到购买旧库存时仍沿用同一待核对项", function()
    local _, observe, settle, item = pending_shop()
    local first = observe("revive_safe", "CommodityObtain", 1)
    assert.are.equal(1, settle("revive_safe", first.verificationId, "first").deltaUnits)
    local delivery = observe("revive_safe", "CommodityObtain", 2)
    local purchase = observe("revive_safe", "GoodsPurchaseCompleted", 1)
    assert.are.equal(delivery.verificationId, purchase.verificationId)
    assert.are.equal(1, settle("revive_safe", purchase.verificationId, "second").deltaUnits)
    observe("revive_safe", "EntryReconcile", 2)
    assert.is_true(item("revive_safe").canOpenPanel)
  end)

  it("首笔免惩罚复活凭据误投第二笔时仍待核对，真凭据到账后解锁", function()
    local store, observe, settle, item = pending_shop()
    local first = observe("revive_safe", "GoodsPurchaseCompleted", 1)
    assert.are.equal(1, settle("revive_safe", first.verificationId, "paid-1").deltaUnits)
    local second = observe("revive_safe", "CommodityObtain", 2)
    local duplicate = settle("revive_safe", second.verificationId, "paid-1")
    assert.is_false(duplicate.mutated)
    assert.are.equal(1, item("revive_safe").pendingVerificationCount)
    assert.are.equal(1, settle("revive_safe", second.verificationId, "paid-2").deltaUnits)
    assert.are.equal(0, settle("revive_safe", second.verificationId, "paid-2").deltaUnits)
    assert.is_true(item("revive_safe").canOpenPanel)
    local saved = store:read_account_profile({ accountKey = "account_a" }).record
    assert.are.equal(2, saved.reviveCounts.revive_safe)
  end)

  it("同一真实凭据能关闭旧档的两条复活线索，重放只加一次且不覆盖原回执", function()
    local store, observe, settle, item = pending_shop()
    observe("revive_now", "GoodsPurchaseCompleted", 0, "old:1")
    observe("revive_now", "CommodityObtain", 1, "old:2")
    assert.are.equal(2, item("revive_now").pendingVerificationCount)
    assert.are.equal(1, settle("revive_now", "old:1", "tx").deltaUnits)
    assert.are.equal(0, settle("revive_now", "old:2", "tx").deltaUnits)
    assert.are.equal(0, settle("revive_now", "old:2", "tx").deltaUnits)
    assert.are.equal(0, item("revive_now").pendingVerificationCount)
    assert.is_true(item("revive_now").canOpenPanel)
    local saved = store:get_active_lease("account_a").profile
    assert.are.equal("old:1", saved.entitlements.deliveryEvidence.revive_now.deliveries.tx.verificationId)
    assert.are.equal(1, saved.reviveCounts.revive_now)
  end)

  it("带逗号单号与两笔复活交付互不吞单，旧批次回执重放不再加次", function()
    local _, store, _, _, ledger = create_harness({ bindings = commodity_fixture.shop_catalog() })
    acquire_account(store, "account_a", "e1", "srv-1", 10)
    local function deliver(...)
      local rows = {}
      for _, id in ipairs({ ... }) do rows[#rows + 1] = { deliveryId = id } end
      local result = ledger:reconcile_business_item({
        accountKey = "account_a", entryId = "e1", businessId = "revive_safe", nowSeconds = 12,
        platformQuery = { ok = true, isSimulated = true, deliveries = rows },
      })
      assert.is_true(result.ok)
      return store:get_active_lease("account_a").profile.reviveCounts.revive_safe
    end
    assert.are.equal(1, deliver("a,b"))
    assert.are.equal(3, deliver("a", "b"))
    assert.are.equal(3, deliver("b", "a", "a,b"))
    assert.is_true(store:apply_account_mutation({
      accountKey = "account_a", entryId = "e1",
      opId = "revive_safe:dlv:old,x", opType = "revive_safe_unique_delivery_credit",
      mutator = function(draft)
        draft.reviveCounts.revive_safe = 4
        return true, { appliedDeliveryIds = { "old,x" }, deltaUnits = 1 }
      end,
    }, 13).ok)
    assert.are.equal(4, deliver("old,x"))
    assert.are.equal(6, deliver("old", "x"))
  end)

  it("复活交付从商城与成长入口交错重放，同一凭据只加一次", function()
    local _, store, _, _, ledger = create_harness({ bindings = commodity_fixture.shop_catalog() })
    acquire_account(store, "account_a", "e1", "srv-1", 10)
    local growth = require("server.rules.growth_ledger").new({ profileStore = store })
    local function credit(id)
      local result = growth:credit_revive_count({
        accountKey = "account_a", entryId = "e1", businessId = "revive_safe", deliveryId = id,
      }, 11)
      assert.is_true(result.ok)
      return result.creditedUnits
    end
    local function reconcile()
      local result = ledger:reconcile_business_item({
        accountKey = "account_a", entryId = "e1", businessId = "revive_safe", nowSeconds = 11,
        platformQuery = { ok = true, isSimulated = true, deliveries = { { deliveryId = "a" }, { deliveryId = "b" } } },
      })
      assert.is_true(result.ok)
      return result.profile.reviveCounts.revive_safe
    end
    assert.are.equal(1, credit("a"))
    assert.are.equal(2, reconcile())
    assert.are.equal(0, credit("b"))
    assert.are.equal(1, credit("c"))
    assert.are.equal(0, credit("b"))
    assert.are.equal(3, reconcile())
  end)

  it("M2 商城达标旧档核对后补弹，展示、购买和发放分开持久化", function()
    for _, quarters in ipairs({ 299, 300, 301 }) do
      local backend, store, _, goods, ledger = create_harness({ bindings = commodity_fixture.shop_catalog() })
      seed_legacy_shop(backend)
      local old = backend:peek_raw(TEST_ISOLATION.dataStoreName, TEST_ISOLATION.testScope, "account_a")
      old.growth = { level = 2, xpQuarters = quarters, skills = { 10 }, choices = { 1, 19, 23 } }
      backend:seed_raw(TEST_ISOLATION.dataStoreName, TEST_ISOLATION.testScope, "account_a", old)
      acquire_account(store, "account_a", "e1", "srv-1", 10)
      local function offer(current, entry, id)
        local view = shop_view.new()
        shop_view.apply_shop_state_sync(view, current:build_account_shop_state({
          accountKey = "account_a", entryId = entry, runtimeGoods = goods:get_goods(),
        }))
        return shop_view.get_item_view(view, id).offer
      end
      local query = { ok = true, hasCommodity = false, count = 0, isSimulated = true }
      local function reconcile(current, entry)
        return current:reconcile_on_entry({
          accountKey = "account_a", entryId = entry, nowSeconds = entry == "e1" and 14 or 18,
          queryByBusinessId = { starter_pack = query, ship_pack = query },
        })
      end
      assert.is_false(offer(ledger, "e1", "starter_pack"))
      reconcile(ledger, "e1")
      assert.are.equal(quarters >= 300, offer(ledger, "e1", "starter_pack"))
      assert.is_true(offer(ledger, "e1", "ship_pack"))
      local shown = ledger:shop_action({
        accountKey = "account_a", entryId = "e1", businessId = "ship_pack", action = "show_pack",
        operationId = "open", nowSeconds = 15,
      })
      assert.is_true(shown.profile.entitlements.packs.ship_pack.shown)
      assert.is_false(shown.profile.entitlements.packs.ship_pack.purchased)
      assert.is_false(shown.profile.entitlements.packs.ship_pack.granted)
      assert.is_true(store:release_entry({ accountKey = "account_a", entryId = "e1" }, 16).ok)
      local _, nextStore, _, _, nextLedger = create_harness({
        dsFixture = backend, writerTag = "srv-2", bindings = commodity_fixture.shop_catalog(),
      })
      acquire_account(nextStore, "account_a", "e2", "srv-2", 17)
      reconcile(nextLedger, "e2")
      assert.is_false(offer(nextLedger, "e2", "ship_pack"))
      query.hasCommodity = true
      for _ = 1, 2 do
        local profile = reconcile(nextLedger, "e2").profile
        assert.is_true(profile.entitlements.packs.ship_pack.purchased)
        assert.is_true(profile.entitlements.packs.ship_pack.granted)
        assert.are.equal(7075, profile.wallet.diamondBalance)
        assert.are.equal(150, profile.wallet.beriBalance)
        assert.is_false(offer(nextLedger, "e2", "starter_pack"))
      end
    end
  end)
  it("M2 商城十款皮肤逐款实扣，倒序金豆补发与重放共返 83000 钻", function()
    local _, store, _, _, ledger = create_harness({ bindings = commodity_fixture.shop_catalog() })
    acquire_account(store, "account_a", "e1", "srv-1", 10)
    local function grant(id, query)
      query.isSimulated, query.ok = true, true
      return ledger:reconcile_business_item({
        accountKey = "account_a", entryId = "e1", businessId = id, platformQuery = query, nowSeconds = 11,
      }).profile
    end
    grant("diamond_3000", { deliveryId = "large", units = 27 })
    assert.are.equal(83000, grant("diamond_500", { deliveryId = "small", units = 4 }).wallet.diamondBalance)
    for i = 1, 10 do
      local id = string.format("skin_%02d", i)
      local bought = ledger:shop_action({
        accountKey = "account_a", entryId = "e1", businessId = id,
        action = "buy_skin", operationId = id, nowSeconds = 11,
      })
      assert.is_true(bought.ok)
      assert.are.equal(id, bought.profile.equipment.skinKey)
      assert.are.equal(i <= 5 and 6800 or 9800, bought.opResult.paid)
    end
    assert.are.equal(0, store:get_active_lease("account_a").profile.wallet.diamondBalance)
    for _ = 1, 2 do
      for i = 10, 1, -1 do
        local profile = grant(string.format("skin_%02d", i), { hasCommodity = true })
        assert.are.equal("skin_10", profile.equipment.skinKey)
      end
      assert.are.equal(83000, store:get_active_lease("account_a").profile.wallet.diamondBalance)
    end
  end)
end)
