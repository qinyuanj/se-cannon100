local catalog = require("common.core.catalog")
local constants = require("common.core.constants")
local protocol = require("common.protocol.protocol")
local profile_store = require("server.rules.profile_store")
local entitlement_ledger = require("server.rules.entitlement_ledger")
local shop_view = require("client.rules.shop_view")
local datastore_fixture = require("tests.support.datastore_fixture")
local commodity_fixture = require("tests.support.commodity_fixture")

describe("M0 商品协议、auto_aim 永久权益账本与客户端最小视图", function()
  local TEST_ISOLATION = {
    mapId = "m0_test_map",
    environment = "studio_test",
    dataStoreName = "se_cannon100_m0_test_profiles",
    testScope = "m0_shop_suite",
    testAccountAlias = "account_a",
  }

  local function create_harness()
    local dsFixture = datastore_fixture.new()
    local storageHandle = dsFixture:open_handle(TEST_ISOLATION.dataStoreName, TEST_ISOLATION.testScope, "srv-1")
    local store = profile_store.new({
      storage = storageHandle,
      isolation = TEST_ISOLATION,
    })
    local envCatalog = catalog.build_environment_catalog("studio_test", commodity_fixture.build_default_bindings())
    local cFixture = commodity_fixture.new()
    local ledger = entitlement_ledger.new({
      envCatalog = envCatalog,
      profileStore = store,
    })
    return dsFixture, store, envCatalog, cFixture, ledger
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

  it("商品协议校验：开窗请求、核对请求与自瞄开关偏好切换均校验身份且不信任客户端资产字段", function()
    local openReq = protocol.build_shop_open_panel_request({
      entryId = "entry-a-1",
      businessId = "auto_aim",
    })
    local okOpen, errOpen = protocol.validate_shop_open_panel_request(
      openReq, "account_a", constants.ACTOR_KINDS.PLAYER
    )
    assert.is_true(okOpen, tostring(errOpen))

    local badBiz = protocol.build_shop_open_panel_request({
      entryId = "entry-a-1",
      businessId = "unknown_item",
    })
    local okBad, errBad = protocol.validate_shop_open_panel_request(
      badBiz, "account_a", constants.ACTOR_KINDS.PLAYER
    )
    assert.is_false(okBad)
    assert.are.equal(constants.REJECT_REASON.INVALID_PAYLOAD, errBad)

    local spoofToggle = protocol.build_auto_aim_toggle_request({
      entryId = "entry-a-1",
      enabled = false,
    })
    spoofToggle.userId = "account_b"
    local okSpoof, errSpoof = protocol.validate_auto_aim_toggle_request(
      spoofToggle, "account_a", constants.ACTOR_KINDS.PLAYER
    )
    assert.is_false(okSpoof)
    assert.are.equal(constants.REJECT_REASON.IDENTITY_MISMATCH, errSpoof)

    local recReq = protocol.build_shop_reconcile_request({
      entryId = "entry-a-1",
      businessId = "auto_aim",
      trigger = "client_report",
    })
    local okRec, errRec = protocol.validate_shop_reconcile_request(
      recReq, "account_a", constants.ACTOR_KINDS.PLAYER
    )
    assert.is_true(okRec, tostring(errRec))
  end)

  it("回调和客户端上报仅触发核对且绝不直接加资产或拼接伪造平台订单号，并按序记录审计字段与真实 goodsId 映射", function()
    local _, store, _, cFixture, ledger = create_harness()
    acquire_account(store, "account_a", "entry-a-1", "owner-1", 100, "account_a")

    -- 仅收到回调但平台查询返回未持有（count=0）：绝不直接加资产
    local cbPurchase = ledger:record_purchase_completed({
      accountKey = "account_a",
      entryId = "entry-a-1",
      goodsId = "raw_auto_aim_001",
      goodsNum = 1,
      isSimulated = false,
      nowSeconds = 101,
    })
    assert.are.equal("trigger_reconcile", cbPurchase.action)
    assert.are.equal("auto_aim", cbPurchase.businessId)
    assert.are.equal("rawId", cbPurchase.goodsIdMappedColumn)
    assert.is_nil(cbPurchase.platformOrderId)

    -- 真实平台 goodsId 映射应被单独记录（与模拟结果分离）
    local mappings = ledger:get_observed_platform_mappings()
    assert.are.equal(1, #mappings)
    assert.are.equal("raw_auto_aim_001", mappings[1].goodsId)
    assert.are.equal("rawId", mappings[1].mappedColumn)
    assert.is_false(mappings[1].isSimulated)

    -- 模拟回调不会混入真实平台 goodsId 映射表
    ledger:record_purchase_completed({
      accountKey = "account_a",
      entryId = "entry-a-1",
      goodsId = "prod_auto_aim_001",
      goodsNum = 1,
      isSimulated = true,
      nowSeconds = 102,
    })
    assert.are.equal(1, #ledger:get_observed_platform_mappings())

    -- 此时平台尚未真正发放，按客户端上报触发核对仍保持未拥有
    local reportRes = ledger:record_client_report({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "auto_aim",
      trigger = "client_report",
      nowSeconds = 103,
    })
    assert.are.equal("trigger_reconcile", reportRes.action)

    local queryZero = cFixture:query_account_commodity("account_a", 10001, true)
    local recRes = ledger:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "auto_aim",
      trigger = "client_report",
      platformQuery = queryZero,
      nowSeconds = 103,
    })
    assert.is_false(recRes.mutated)
    assert.are.equal("not_owned_noop", recRes.grantOutcome)
    assert.is_false(store:get_active_lease("account_a").profile.entitlements.autoAimOwned)

    -- 检查审计日志严格按序递增，记录回调名、前后持有量、交付依据、入账结果与主档版本
    local log = ledger:get_audit_log()
    assert.are.equal(4, #log)
    assert.are.equal(1, log[1].seq)
    assert.are.equal("GoodsPurchaseCompleted", log[1].callbackName)
    assert.are.equal("triggered_reconcile_only", log[1].grantOutcome)
    assert.are.equal(3, log[3].seq)
    assert.are.equal("ClientReconcileReport", log[3].callbackName)
    assert.are.equal(4, log[4].seq)
    assert.are.equal(0, log[4].countBefore)
    assert.are.equal(0, log[4].countAfter)
    assert.are.equal(1, log[4].profileRevision)
  end)

  it("auto_aim 必测闭环：模拟购买一次永久拥有、关闭自瞄后离场重进仍拥有且关闭、重复通知与跨局携带不再发放", function()
    local dsFixture, store, envCatalog, cFixture, ledger = create_harness()
    acquire_account(store, "account_a", "entry-a-1", "owner-1", 100, "account_a")
    acquire_account(store, "account_b", "entry-b-1", "owner-1", 100, "account_b")

    -- 1) 模拟甲账号购买 1 次 auto_aim
    cFixture:set_commodity_count("account_a", 10001, 1)
    ledger:record_purchase_completed({
      accountKey = "account_a",
      entryId = "entry-a-1",
      goodsId = "raw_auto_aim_001",
      goodsNum = 1,
      isSimulated = true,
      nowSeconds = 110,
    })
    ledger:record_commodity_obtain({
      accountKey = "account_a",
      entryId = "entry-a-1",
      commodityId = 10001,
      consumeNum = 1,
      isBringInto = false,
      isSimulated = true,
      nowSeconds = 110,
    })

    local q1 = cFixture:query_account_commodity("account_a", 10001, true)
    local unlockRes = ledger:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "auto_aim",
      trigger = "GoodsPurchaseCompleted",
      isBringInto = false,
      countBefore = 0,
      platformQuery = q1,
      nowSeconds = 110,
    })
    assert.is_true(unlockRes.ok)
    assert.is_true(unlockRes.mutated)
    assert.are.equal("granted", unlockRes.grantOutcome)
    assert.are.equal("has_commodity_permanent", unlockRes.deliveryBasis)
    assert.is_true(unlockRes.profile.entitlements.autoAimOwned)
    assert.is_true(unlockRes.profile.entitlements.autoAimEnabled)
    assert.are.equal(1, unlockRes.profile.entitlements.creditedCounts.auto_aim)
    local revisionAfterUnlock = unlockRes.profile.revision

    -- 乙账号不受影响
    assert.is_false(store:get_active_lease("account_b").profile.entitlements.autoAimOwned)

    -- 2) 关闭自瞄开关偏好并原子落盘
    local toggleOff = ledger:set_auto_aim_enabled({
      accountKey = "account_a",
      entryId = "entry-a-1",
      enabled = false,
      nowSeconds = 120,
    })
    assert.is_true(toggleOff.ok)
    assert.is_true(toggleOff.profile.entitlements.autoAimOwned)
    assert.is_false(toggleOff.profile.entitlements.autoAimEnabled)
    assert.are.equal(revisionAfterUnlock + 1, toggleOff.profile.revision)

    -- 3) 重复通知与跨局携带（isBringInto=true）不再发放且不覆写开关偏好
    local dupRes = ledger:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "auto_aim",
      trigger = "CommodityObtain",
      isBringInto = true,
      countBefore = 1,
      platformQuery = cFixture:query_account_commodity("account_a", 10001, true),
      nowSeconds = 125,
    })
    assert.is_true(dupRes.ok)
    assert.is_false(dupRes.mutated)
    assert.are.equal("already_owned_noop", dupRes.grantOutcome)
    assert.is_true(store:get_active_lease("account_a").profile.entitlements.autoAimOwned)
    assert.is_false(store:get_active_lease("account_a").profile.entitlements.autoAimEnabled)

    -- 4) 正式离场并清空服务端内存，新建 store + ledger 重进
    local rel = store:release_entry({ accountKey = "account_a", entryId = "entry-a-1" }, 130)
    assert.is_true(rel.ok)

    local storageHandle2 = dsFixture:open_handle(TEST_ISOLATION.dataStoreName, TEST_ISOLATION.testScope, "srv-2")
    local store2 = profile_store.new({
      storage = storageHandle2,
      isolation = TEST_ISOLATION,
    })
    local ledger2 = entitlement_ledger.new({
      envCatalog = envCatalog,
      profileStore = store2,
    })
    local reenter = acquire_account(store2, "account_a", "entry-a-2", "owner-2", 140, "account_a")
    assert.is_true(reenter.profile.entitlements.autoAimOwned)
    assert.is_false(reenter.profile.entitlements.autoAimEnabled)

    local entryRec = ledger2:reconcile_on_entry({
      accountKey = "account_a",
      entryId = "entry-a-2",
      queryByBusinessId = {
        auto_aim = cFixture:query_account_commodity("account_a", 10001, true),
      },
      nowSeconds = 141,
    })
    assert.is_true(entryRec.ok)
    assert.is_false(entryRec.items.auto_aim.mutated)
    assert.are.equal("already_owned_noop", entryRec.items.auto_aim.grantOutcome)
    local restored = store2:get_active_lease("account_a").profile
    assert.is_true(restored.entitlements.autoAimOwned)
    assert.is_false(restored.entitlements.autoAimEnabled)

    -- 5) 复购受永久限购 1 拦截
    local shopState = ledger2:build_account_shop_state({
      accountKey = "account_a",
      entryId = "entry-a-2",
      snapshotVersion = 3,
      recoveryStatus = constants.RECOVERY_STATUS.READY,
      runtimeGoods = cFixture:get_goods(),
    })
    local openCheck = ledger2:validate_open_panel({
      accountKey = "account_a",
      entryId = "entry-a-2",
      businessId = "auto_aim",
      runtimeGoods = cFixture:get_goods(),
    })
    assert.is_false(openCheck.allowed)
    assert.are.equal(constants.REJECT_REASON.PURCHASE_LIMIT_REACHED, openCheck.reason)
    assert.is_false(shopState.items[1].canOpenPanel)
    assert.is_true(shopState.items[1].owned)
    assert.is_false(shopState.items[1].autoAimEnabled)
  end)

  it("事件早于读档或离场后到达时标记账号待核对，由当前写入者在入场时主动重查并入账", function()
    local dsFixture, store, envCatalog, cFixture, ledger = create_harness()

    -- 1) 早于读档到达的回调：标记待核对，不报错也不直接写档
    cFixture:set_commodity_count("account_a", 10001, 1)
    local earlyCb = ledger:record_commodity_obtain({
      accountKey = "account_a",
      entryId = nil,
      commodityId = 10001,
      consumeNum = 1,
      isBringInto = false,
      isSimulated = true,
      nowSeconds = 200,
    })
    assert.are.equal("deferred_pending_reconcile", earlyCb.action)
    assert.is_true(ledger:is_account_pending_reconcile("account_a"))

    -- 入场读档后，当前写入者主动重查并完成入账且清除待核对标记
    acquire_account(store, "account_a", "entry-a-1", "owner-1", 210, "account_a")
    local entryRes = ledger:reconcile_on_entry({
      accountKey = "account_a",
      entryId = "entry-a-1",
      queryByBusinessId = {
        auto_aim = cFixture:query_account_commodity("account_a", 10001, true),
      },
      nowSeconds = 211,
    })
    assert.is_true(entryRes.ok)
    assert.is_true(entryRes.items.auto_aim.mutated)
    assert.is_true(store:get_active_lease("account_a").profile.entitlements.autoAimOwned)
    assert.is_false(ledger:is_account_pending_reconcile("account_a"))

    -- 2) 持有活跃租约时查询失败会把 pendingReconcile=true 持久化到主档，换全新实例重进仍可恢复待核对态
    cFixture:queue_query_fault("account_a", 10001, "transient_query_error")
    local failBeforeLeave = ledger:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "auto_aim",
      trigger = "EntryReconcile",
      platformQuery = cFixture:query_account_commodity("account_a", 10001, true),
      nowSeconds = 218,
    })
    assert.is_false(failBeforeLeave.ok)
    assert.is_true(store:get_active_lease("account_a").profile.entitlements.pendingReconcile)

    -- 离场后换全新 store2 + ledger2（零内存状态）重进：仅从持久化主档即可恢复 pendingReconcile=true
    store:release_entry({ accountKey = "account_a", entryId = "entry-a-1" }, 220)
    local afterLeave = ledger:record_purchase_completed({
      accountKey = "account_a",
      entryId = nil,
      goodsId = "raw_auto_aim_001",
      goodsNum = 1,
      isSimulated = true,
      nowSeconds = 225,
    })
    assert.are.equal("deferred_pending_reconcile", afterLeave.action)
    assert.is_true(ledger:is_account_pending_reconcile("account_a"))

    local store2 = profile_store.new({
      storage = dsFixture:open_handle(TEST_ISOLATION.dataStoreName, TEST_ISOLATION.testScope, "srv-2"),
      isolation = TEST_ISOLATION,
    })
    local ledger2 = entitlement_ledger.new({
      envCatalog = envCatalog,
      profileStore = store2,
    })
    local acq2 = acquire_account(store2, "account_a", "entry-a-2", "owner-2", 230, "account_a")
    assert.is_true(acq2.profile.entitlements.pendingReconcile)
    assert.is_true(ledger2:is_account_pending_reconcile("account_a"))
    local reEntryRes = ledger2:reconcile_on_entry({
      accountKey = "account_a",
      entryId = "entry-a-2",
      queryByBusinessId = {
        auto_aim = cFixture:query_account_commodity("account_a", 10001, true),
      },
      nowSeconds = 231,
    })
    assert.is_true(reEntryRes.ok)
    assert.is_false(reEntryRes.items.auto_aim.mutated)
    assert.are.equal("already_owned_noop", reEntryRes.items.auto_aim.grantOutcome)
    assert.is_false(ledger2:is_account_pending_reconcile("account_a"))
    assert.is_false(store2:get_active_lease("account_a").profile.entitlements.pendingReconcile)
  end)

  it("平台查询失败时保留已有主档记录、状态显示核对中并暂停重复购买", function()
    local _, store, _, cFixture, ledger = create_harness()
    acquire_account(store, "account_a", "entry-a-1", "owner-1", 300, "account_a")

    -- 先解锁并关闭开关偏好，确认查询失败不会破坏已有主档记录
    cFixture:set_commodity_count("account_a", 10001, 1)
    ledger:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "auto_aim",
      trigger = "GoodsPurchaseCompleted",
      platformQuery = cFixture:query_account_commodity("account_a", 10001, true),
      nowSeconds = 301,
    })
    ledger:set_auto_aim_enabled({
      accountKey = "account_a",
      entryId = "entry-a-1",
      enabled = false,
      nowSeconds = 302,
    })

    -- 注入查询失败
    cFixture:queue_query_fault("account_a", 10001, "platform_rpc_timeout")
    local failedQuery = cFixture:query_account_commodity("account_a", 10001, true)
    local failRes = ledger:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "auto_aim",
      trigger = "EntryReconcile",
      platformQuery = failedQuery,
      nowSeconds = 310,
    })
    assert.is_false(failRes.ok)
    assert.is_false(failRes.mutated)
    assert.are.equal("query_failed_preserved", failRes.grantOutcome)
    assert.is_true(ledger:is_account_pending_reconcile("account_a"))

    -- 原主档记录完整保留
    local preserved = store:get_active_lease("account_a").profile
    assert.is_true(preserved.entitlements.autoAimOwned)
    assert.is_false(preserved.entitlements.autoAimEnabled)

    -- 未拥有账号查询失败同样显示核对中并暂停购买
    acquire_account(store, "account_b", "entry-b-1", "owner-1", 315, "account_b")
    cFixture:queue_query_fault("account_b", 10001, "platform_rpc_timeout")
    ledger:reconcile_business_item({
      accountKey = "account_b",
      entryId = "entry-b-1",
      businessId = "auto_aim",
      trigger = "EntryReconcile",
      platformQuery = cFixture:query_account_commodity("account_b", 10001, true),
      nowSeconds = 316,
    })

    local openBlocked = ledger:validate_open_panel({
      accountKey = "account_b",
      entryId = "entry-b-1",
      businessId = "auto_aim",
      runtimeGoods = cFixture:get_goods(),
    })
    assert.is_false(openBlocked.allowed)
    assert.are.equal(constants.REJECT_REASON.SHOP_VERIFYING, openBlocked.reason)

    local syncPayload = ledger:build_account_shop_state({
      accountKey = "account_b",
      entryId = "entry-b-1",
      snapshotVersion = 2,
      recoveryStatus = constants.RECOVERY_STATUS.READY,
      runtimeGoods = cFixture:get_goods(),
    })
    local viewState = shop_view.new()
    shop_view.apply_shop_state_sync(viewState, syncPayload)
    local autoAimView = shop_view.get_item_view(viewState, "auto_aim")
    assert.are.equal(constants.SHOP_ITEM_STATUS.VERIFYING, autoAimView.status)
    assert.is_false(autoAimView.canOpenPanel)
  end)

  it("客户端最小视图覆盖恢复中/核对中/已拥有/已到账/待核对/已达限购，且开窗取消对甲乙账号零变更", function()
    local _, store, _, cFixture, ledger = create_harness()
    acquire_account(store, "account_a", "entry-a-1", "owner-1", 400, "account_a")
    acquire_account(store, "account_b", "entry-b-1", "owner-1", 400, "account_b")

    -- 1) 初始恢复中状态，以及超时/失败态区分与重试/进度摘要、术语统一为「自瞄」
    local viewA = shop_view.new()
    local initialAutoAim = shop_view.get_item_view(viewA, "auto_aim")
    assert.are.equal(constants.SHOP_ITEM_STATUS.RECOVERING, initialAutoAim.status)
    assert.is_truthy(initialAutoAim.title:find("自瞄", 1, true))
    assert.is_nil(initialAutoAim.title:find("自动瞄准", 1, true))
    assert.is_false(initialAutoAim.canOpenPanel)

    shop_view.apply_recovery_status(viewA, constants.RECOVERY_STATUS.TIMED_OUT, { requestId = "req-1" })
    local timedOutSummary = shop_view.get_status_summary(viewA)
    assert.are.equal(constants.RECOVERY_STATUS.TIMED_OUT, timedOutSummary.recoveryStatus)
    assert.are.equal("同步超时", timedOutSummary.recoveryLabel)
    assert.is_true(timedOutSummary.canRetrySync)
    assert.is_false(timedOutSummary.canReconcile)
    assert.are.equal("同步超时", shop_view.get_item_view(viewA, "auto_aim").statusLabel)

    shop_view.apply_recovery_status(viewA, constants.RECOVERY_STATUS.FAILED, {
      reason = constants.REJECT_REASON.PROTOCOL_MISMATCH,
    })
    local failedSummary = shop_view.get_status_summary(viewA)
    assert.are.equal(constants.RECOVERY_STATUS.FAILED, failedSummary.recoveryStatus)
    assert.are.equal("恢复失败", failedSummary.recoveryLabel)
    assert.are.equal(constants.REJECT_REASON.PROTOCOL_MISMATCH, failedSummary.lastRejectReason)
    assert.is_true(failedSummary.canRetrySync)
    assert.are.equal("恢复失败", shop_view.get_item_view(viewA, "auto_aim").statusLabel)

    shop_view.apply_recovery_status(viewA, constants.RECOVERY_STATUS.READY, {
      entryId = "entry-a-1",
      confirmedProgress = 3,
      entitlements = { autoAimOwned = false, autoAimEnabled = false, diamondBalance = 0 },
    })
    local readySummary = shop_view.get_status_summary(viewA)
    assert.are.equal(3, readySummary.confirmedProgress)
    assert.is_false(readySummary.canRetrySync)
    assert.is_true(readySummary.canReconcile)
    assert.is_nil(readySummary.lastRejectReason)

    local manualReconcile = shop_view.request_reconcile(viewA, nil, "manual_refresh")
    assert.are.equal("send_reconcile_request", manualReconcile.action)
    assert.are.equal(constants.MESSAGE_TYPES.SHOP_RECONCILE_REQUEST, manualReconcile.message.type)
    assert.are.equal("entry-a-1", manualReconcile.message.entryId)

    -- 2) 同步就绪目录后，按服务端 RawId 开窗并取消：甲、乙主档与平台库存零变化
    local syncA = ledger:build_account_shop_state({
      accountKey = "account_a",
      entryId = "entry-a-1",
      snapshotVersion = 1,
      recoveryStatus = constants.RECOVERY_STATUS.READY,
      runtimeGoods = cFixture:get_goods(),
    })
    shop_view.apply_shop_state_sync(viewA, syncA)
    local openReqAction = shop_view.request_open_panel(viewA, "auto_aim")
    assert.are.equal("send_open_panel_request", openReqAction.action)

    local serverOpenCheck = ledger:validate_open_panel({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "auto_aim",
      runtimeGoods = cFixture:get_goods(),
    })
    assert.is_true(serverOpenCheck.allowed)
    assert.are.equal("raw_auto_aim_001", serverOpenCheck.rawId)

    local panelAction = shop_view.handle_open_panel_result(viewA, protocol.build_shop_open_panel_result({
      entryId = "entry-a-1",
      businessId = "auto_aim",
      allowed = true,
      rawId = serverOpenCheck.rawId,
      showTimeSeconds = 0,
    }))
    assert.are.equal("show_purchase_panel", panelAction.action)
    assert.are.equal("raw_auto_aim_001", panelAction.rawId)

    local beforeProfileA = store:get_active_lease("account_a").profile
    local beforeProfileB = store:get_active_lease("account_b").profile
    cFixture:simulate_open_and_cancel_panel("account_a", panelAction.rawId)
    local cancelRes = shop_view.handle_panel_cancelled(viewA, "auto_aim")
    assert.are.equal("panel_cancelled", cancelRes.action)
    assert.is_false(cancelRes.stateChanged)

    assert.are.same(beforeProfileA, store:get_active_lease("account_a").profile)
    assert.are.same(beforeProfileB, store:get_active_lease("account_b").profile)
    assert.are.same({}, cFixture:snapshot_inventory("account_a"))
    assert.are.same({}, cFixture:snapshot_inventory("account_b"))

    -- 3) 验证已拥有、已到账、待核对、已达限购四种视图投影
    shop_view.apply_shop_state_sync(viewA, protocol.build_shop_state_sync({
      entryId = "entry-a-1",
      snapshotVersion = 2,
      recoveryStatus = constants.RECOVERY_STATUS.READY,
      reconciling = false,
      pendingReconcile = false,
      diamondBalance = 200,
      items = {
        {
          businessId = "auto_aim",
          rawId = "raw_auto_aim_001",
          catalogValid = true,
          owned = true,
          autoAimEnabled = false,
          creditedCount = 1,
          permanentLimit = 1,
          pendingVerificationCount = 0,
          queryFailed = false,
          canOpenPanel = false,
          blockReason = constants.REJECT_REASON.PURCHASE_LIMIT_REACHED,
        },
        {
          businessId = "diamond_100",
          rawId = "raw_diamond_100_001",
          catalogValid = true,
          owned = false,
          autoAimEnabled = false,
          creditedCount = 2,
          permanentLimit = 5,
          pendingVerificationCount = 0,
          queryFailed = false,
          canOpenPanel = true,
          blockReason = nil,
        },
      },
    }))
    assert.are.equal(constants.SHOP_ITEM_STATUS.OWNED, shop_view.get_item_view(viewA, "auto_aim").status)
    assert.is_true(shop_view.get_item_view(viewA, "auto_aim").canToggleAutoAim)
    assert.are.equal(constants.SHOP_ITEM_STATUS.DELIVERED, shop_view.get_item_view(viewA, "diamond_100").status)
    assert.is_true(shop_view.get_item_view(viewA, "diamond_100").canOpenPanel)

    -- 待核对
    shop_view.apply_shop_state_sync(viewA, protocol.build_shop_state_sync({
      entryId = "entry-a-1",
      snapshotVersion = 3,
      recoveryStatus = constants.RECOVERY_STATUS.READY,
      reconciling = false,
      pendingReconcile = false,
      diamondBalance = 200,
      items = {
        {
          businessId = "auto_aim",
          rawId = "raw_auto_aim_001",
          catalogValid = true,
          owned = true,
          autoAimEnabled = false,
          creditedCount = 1,
          permanentLimit = 1,
          pendingVerificationCount = 0,
          queryFailed = false,
          canOpenPanel = false,
          blockReason = constants.REJECT_REASON.PURCHASE_LIMIT_REACHED,
        },
        {
          businessId = "diamond_100",
          rawId = "raw_diamond_100_001",
          catalogValid = true,
          owned = false,
          autoAimEnabled = false,
          creditedCount = 2,
          permanentLimit = 5,
          pendingVerificationCount = 1,
          queryFailed = false,
          canOpenPanel = false,
          blockReason = constants.REJECT_REASON.SHOP_VERIFYING,
        },
      },
    }))
    assert.are.equal(
      constants.SHOP_ITEM_STATUS.PENDING_VERIFICATION,
      shop_view.get_item_view(viewA, "diamond_100").status
    )

    -- 已达限购（5/5）
    shop_view.apply_shop_state_sync(viewA, protocol.build_shop_state_sync({
      entryId = "entry-a-1",
      snapshotVersion = 4,
      recoveryStatus = constants.RECOVERY_STATUS.READY,
      reconciling = false,
      pendingReconcile = false,
      diamondBalance = 500,
      items = {
        {
          businessId = "auto_aim",
          rawId = "raw_auto_aim_001",
          catalogValid = true,
          owned = true,
          autoAimEnabled = false,
          creditedCount = 1,
          permanentLimit = 1,
          pendingVerificationCount = 0,
          queryFailed = false,
          canOpenPanel = false,
          blockReason = constants.REJECT_REASON.PURCHASE_LIMIT_REACHED,
        },
        {
          businessId = "diamond_100",
          rawId = "raw_diamond_100_001",
          catalogValid = true,
          owned = false,
          autoAimEnabled = false,
          creditedCount = 5,
          permanentLimit = 5,
          pendingVerificationCount = 0,
          queryFailed = false,
          canOpenPanel = false,
          blockReason = constants.REJECT_REASON.PURCHASE_LIMIT_REACHED,
        },
      },
    }))
    assert.are.equal(constants.SHOP_ITEM_STATUS.LIMIT_REACHED, shop_view.get_item_view(viewA, "diamond_100").status)
    assert.is_false(shop_view.get_item_view(viewA, "diamond_100").canOpenPanel)
  end)

  it("预留商品记账扩展点：下游 #9 注册 diamond_100 处理器即可经统一核对与审计链路执行", function()
    local _, store, _, cFixture, ledger = create_harness()
    acquire_account(store, "account_a", "entry-a-1", "owner-1", 500, "account_a")

    local capturedContext = nil
    ledger:register_reconcile_handler("diamond_100", function(ctx)
      capturedContext = ctx
      return {
        ok = true,
        mutated = false,
        grantOutcome = "custom_handler_invoked",
        deliveryBasis = "cumulative_count",
        profileRevision = ctx.profile.revision,
        profile = ctx.profile,
      }
    end)

    cFixture:set_commodity_count("account_a", 10002, 1)
    local res = ledger:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "diamond_100",
      trigger = "GoodsPurchaseCompleted",
      platformQuery = cFixture:query_account_commodity("account_a", 10002, true),
      nowSeconds = 501,
    })
    assert.is_true(res.ok)
    assert.are.equal("custom_handler_invoked", res.grantOutcome)
    assert.is_table(capturedContext)
    assert.are.equal("account_a", capturedContext.accountKey)
    assert.are.equal(1, capturedContext.platformQuery.count)
  end)

  it("全服平台回调单次注册守卫、合并持有不降级、未拥有禁切开关及目录未配置视图边界", function()
    local _, store, _, cFixture, ledger = create_harness()
    acquire_account(store, "account_a", "entry-a-1", "owner-1", 600, "account_a")

    -- 1) GoodsPurchaseCompleted 与 CommodityObtain 全服仅注册一次
    local bindCalls = 0
    local firstOk = ledger:register_platform_callbacks_once(function()
      bindCalls = bindCalls + 1
      cFixture:connect_purchase_completed(function() end)
      cFixture:connect_commodity_obtain(function() end)
    end)
    local secondOk, secondReason = ledger:register_platform_callbacks_once(function()
      bindCalls = bindCalls + 1
      cFixture:connect_purchase_completed(function() end)
      cFixture:connect_commodity_obtain(function() end)
    end)
    assert.is_true(firstOk)
    assert.is_false(secondOk)
    assert.are.equal("already_registered", secondReason)
    assert.are.equal(1, bindCalls)
    assert.are.equal(1, #cFixture.purchaseListeners)
    assert.are.equal(1, #cFixture.obtainListeners)

    -- 2) 未拥有时切换自瞄开关被拒
    local deniedToggle = ledger:set_auto_aim_enabled({
      accountKey = "account_a",
      entryId = "entry-a-1",
      enabled = true,
      nowSeconds = 601,
    })
    assert.is_false(deniedToggle.ok)
    assert.are.equal(constants.REJECT_REASON.ENTITLEMENT_NOT_OWNED, deniedToggle.reason)

    -- 3) 拥有后即使平台 HasCommodity 返回 false，合并判断仍保留永久拥有不降级
    cFixture:set_commodity_count("account_a", 10001, 1)
    ledger:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "auto_aim",
      trigger = "GoodsPurchaseCompleted",
      platformQuery = cFixture:query_account_commodity("account_a", 10001, true),
      nowSeconds = 602,
    })
    cFixture:set_commodity_count("account_a", 10001, 0)
    local mergedKeep = ledger:reconcile_business_item({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "auto_aim",
      trigger = "EntryReconcile",
      platformQuery = cFixture:query_account_commodity("account_a", 10001, true),
      nowSeconds = 605,
    })
    assert.is_true(mergedKeep.ok)
    assert.is_false(mergedKeep.mutated)
    assert.are.equal("already_owned_noop", mergedKeep.grantOutcome)
    assert.are.equal("profile_permanent_record", mergedKeep.deliveryBasis)
    assert.is_true(store:get_active_lease("account_a").profile.entitlements.autoAimOwned)

    -- 4) 客户端视图在目录未配置时显示不可购并拒绝开窗，且丢弃旧版本状态同步
    local view = shop_view.new()
    shop_view.apply_shop_state_sync(view, protocol.build_shop_state_sync({
      entryId = "entry-a-1",
      snapshotVersion = 5,
      recoveryStatus = constants.RECOVERY_STATUS.READY,
      reconciling = false,
      pendingReconcile = false,
      diamondBalance = 0,
      items = {
        {
          businessId = "auto_aim",
          rawId = nil,
          catalogValid = false,
          owned = false,
          autoAimEnabled = false,
          creditedCount = 0,
          permanentLimit = 1,
          pendingVerificationCount = 0,
          queryFailed = false,
          canOpenPanel = false,
          blockReason = constants.REJECT_REASON.CATALOG_INVALID,
        },
        {
          businessId = "diamond_100",
          rawId = nil,
          catalogValid = false,
          owned = false,
          autoAimEnabled = false,
          creditedCount = 0,
          permanentLimit = 5,
          pendingVerificationCount = 0,
          queryFailed = false,
          canOpenPanel = false,
          blockReason = constants.REJECT_REASON.CATALOG_INVALID,
        },
      },
    }))
    assert.are.equal(constants.SHOP_ITEM_STATUS.UNAVAILABLE, shop_view.get_item_view(view, "auto_aim").status)
    assert.is_false(shop_view.get_item_view(view, "auto_aim").canOpenPanel)
    assert.are.equal("blocked", shop_view.request_open_panel(view, "auto_aim").action)
    assert.are.equal("blocked", shop_view.request_toggle_auto_aim(view, true).action)

    local stale = shop_view.apply_shop_state_sync(view, protocol.build_shop_state_sync({
      entryId = "entry-a-1",
      snapshotVersion = 4,
      recoveryStatus = constants.RECOVERY_STATUS.READY,
      reconciling = false,
      pendingReconcile = false,
      diamondBalance = 999,
      items = {},
    }))
    assert.are.equal("ignored_stale_version", stale.action)
    assert.are.equal(0, view.diamondBalance)

    -- 5) entitlement_ledger 与 diamond_ledger 统一按跨版本聚合 creditedCounts 判定永久限购
    store:apply_account_mutation({
      accountKey = "account_a",
      entryId = "entry-a-1",
      opId = "seed_versioned_credited_counts",
      opType = "test_seed",
      mutator = function(draft)
        draft.entitlements.creditedCounts.diamond_100 = 2
        draft.entitlements.creditedCounts["diamond_100:10002"] = 3
        draft.entitlements.creditedCounts["diamond_100:10002:v2"] = 2
        return true, {}
      end,
    }, 610)
    local openDiamondCheck = ledger:validate_open_panel({
      accountKey = "account_a",
      entryId = "entry-a-1",
      businessId = "diamond_100",
      runtimeGoods = cFixture:get_goods(),
    })
    assert.is_false(openDiamondCheck.allowed)
    assert.are.equal(constants.REJECT_REASON.PURCHASE_LIMIT_REACHED, openDiamondCheck.reason)
    local shopSnap = ledger:build_account_shop_state({
      accountKey = "account_a",
      entryId = "entry-a-1",
      snapshotVersion = 6,
      recoveryStatus = constants.RECOVERY_STATUS.READY,
      runtimeGoods = cFixture:get_goods(),
    })
    assert.are.equal(5, shopSnap.items[2].creditedCount)
    assert.is_false(shopSnap.items[2].canOpenPanel)
  end)
end)
