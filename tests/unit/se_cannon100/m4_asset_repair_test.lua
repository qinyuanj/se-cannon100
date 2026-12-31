local repair_ledger = require("common.domain.repair_ledger")

describe("common.domain.repair_ledger (异常资产修复台账与状态机)", function()
  it("创建单条修复台账包含全部必备字段且保持不可变拷贝", function()
    local inputDelta = { diamonds = 100, units = 1 }
    local record, err = repair_ledger.create_record({
      repairId = "rep-pay-001",
      accountKey = "acct_repair_1",
      environment = "studio_test",
      anomalyType = repair_ledger.ANOMALY_TYPES.PAYMENT_UNKNOWN_OR_DUPLICATE,
      businessId = "diamond_100",
      originalDeliveryId = "dlv_diamond_100_2",
      profileRevision = 7,
      knownDelta = inputDelta,
      sourceChannel = repair_ledger.SOURCE_CHANNELS.MANUAL_AUDIT,
      nowSeconds = 1000,
    })

    assert.is_nil(err)
    assert.is_table(record)
    assert.are.equal("rep-pay-001", record.repairId)
    assert.are.equal("acct_repair_1", record.accountKey)
    assert.are.equal("studio_test", record.environment)
    assert.are.equal("payment_unknown_or_duplicate", record.anomalyType)
    assert.are.equal("diamond_100", record.businessId)
    assert.are.equal("dlv_diamond_100_2", record.originalDeliveryId)
    assert.are.equal(7, record.profileRevision)
    assert.are.equal(1000, record.createdAtSeconds)
    assert.are.equal(1000, record.updatedAtSeconds)
    assert.are.equal(repair_ledger.STATUS.OPEN, record.status)
    assert.are.same({ diamonds = 100, beri = 0, units = 1, reviveNow = 0, reviveSafe = 0 }, record.knownDelta)
    assert.is_nil(record.resolution)
    assert.are.equal(1, #record.auditTrail)

    -- 外部篡改输入不影响已创建台账
    inputDelta.diamonds = 99999
    assert.are.equal(100, record.knownDelta.diamonds)

    local okValid, validErr = repair_ledger.validate_record(record)
    assert.is_true(okValid)
    assert.is_nil(validErr)
  end)

  it("拒绝非法异常类型、非法商品编号、空账号与非整数差额", function()
    local rec1, err1 = repair_ledger.create_record({
      repairId = "rep-bad-1",
      accountKey = "",
      environment = "studio_test",
      anomalyType = repair_ledger.ANOMALY_TYPES.PAYMENT_UNKNOWN_OR_DUPLICATE,
      nowSeconds = 10,
    })
    assert.is_nil(rec1)
    assert.are.equal("invalid_account_key", err1)

    local rec2, err2 = repair_ledger.create_record({
      repairId = "rep-bad-2",
      accountKey = "acct_1",
      environment = "studio_test",
      anomalyType = "made_up_type",
      nowSeconds = 10,
    })
    assert.is_nil(rec2)
    assert.are.equal("invalid_anomaly_type", err2)

    local rec3, err3 = repair_ledger.create_record({
      repairId = "rep-bad-3",
      accountKey = "acct_1",
      environment = "studio_test",
      anomalyType = repair_ledger.ANOMALY_TYPES.PAYMENT_UNKNOWN_OR_DUPLICATE,
      businessId = "not_in_catalog",
      nowSeconds = 10,
    })
    assert.is_nil(rec3)
    assert.are.equal("invalid_business_id", err3)

    local rec4, err4 = repair_ledger.create_record({
      repairId = "rep-bad-4",
      accountKey = "acct_1",
      environment = "studio_test",
      anomalyType = repair_ledger.ANOMALY_TYPES.PAYMENT_UNKNOWN_OR_DUPLICATE,
      knownDelta = { diamonds = 12.5 },
      nowSeconds = 10,
    })
    assert.is_nil(rec4)
    assert.are.equal("invalid_known_delta", err4)
  end)

  it("严禁将截图、客户端成功提示、随机编号或可变库存视作交付证明，并确保可信凭据生成与修复单号无关的去重键", function()
    local untrustedCases = {
      {
        evidence = { kind = repair_ledger.EVIDENCE_KINDS.SCREENSHOT, imageRef = "receipt.png" },
        deliveryId = "dlv_fake_1",
        expectedReason = "untrusted_evidence_screenshot",
      },
      {
        evidence = { kind = repair_ledger.EVIDENCE_KINDS.CLIENT_PROMPT, message = "充值成功" },
        deliveryId = "dlv_fake_2",
        expectedReason = "untrusted_evidence_client_prompt",
      },
      {
        evidence = { kind = repair_ledger.EVIDENCE_KINDS.CLIENT_TOAST, message = "已到账100钻" },
        deliveryId = "dlv_fake_3",
        expectedReason = "untrusted_evidence_client_toast",
      },
      {
        evidence = { kind = repair_ledger.EVIDENCE_KINDS.RANDOM_ID, rawId = "rand-998877" },
        deliveryId = "rand-998877",
        expectedReason = "untrusted_evidence_random_id",
      },
      {
        evidence = { kind = repair_ledger.EVIDENCE_KINDS.SYNTHETIC_ORDER_ID, rawId = "synth-123" },
        deliveryId = "synth-123",
        expectedReason = "untrusted_evidence_synthetic_order_id",
      },
      {
        evidence = { kind = repair_ledger.EVIDENCE_KINDS.MUTABLE_INVENTORY_ONLY, observedCount = 1 },
        deliveryId = nil,
        expectedReason = "mutable_inventory_only_pending",
      },
      {
        evidence = {
          kind = repair_ledger.EVIDENCE_KINDS.TRUSTED_MANUAL_CREDENTIAL,
          deliveryId = "rand-flag-1",
          isRandom = true,
        },
        deliveryId = "rand-flag-1",
        expectedReason = "untrusted_evidence_random_id",
      },
      {
        evidence = { kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_CONFIRMATION, deliveryId = "" },
        deliveryId = "",
        expectedReason = "missing_original_delivery_id",
      },
    }

    for _, case in ipairs(untrustedCases) do
      local verdict = repair_ledger.evaluate_delivery_evidence(case.evidence, case.deliveryId)
      assert.is_false(verdict.trusted, "伪证据绝不可信: " .. case.expectedReason)
      assert.are.equal("pending_verification", verdict.outcome)
      assert.are.equal(case.expectedReason, verdict.reason)
      assert.is_nil(verdict.originalDeliveryId)
    end

    -- 可靠累计份数模式需要非负整数 observedCumulativeCount 与平台依据标识，缺任一项均挂起待核对
    local badCumCount = repair_ledger.evaluate_delivery_evidence({
      kind = repair_ledger.EVIDENCE_KINDS.MONOTONIC_CUMULATIVE_COUNT,
      observedCumulativeCount = -1,
      commodityVersion = "100001",
    })
    assert.is_false(badCumCount.trusted)
    assert.are.equal("invalid_observed_cumulative_count", badCumCount.reason)

    local badCumBasis = repair_ledger.evaluate_delivery_evidence({
      kind = repair_ledger.EVIDENCE_KINDS.MONOTONIC_CUMULATIVE_COUNT,
      observedCumulativeCount = 2,
    })
    assert.is_false(badCumBasis.trusted)
    assert.are.equal("missing_platform_basis_identifier", badCumBasis.reason)

    local goodCum = repair_ledger.evaluate_delivery_evidence({
      kind = repair_ledger.EVIDENCE_KINDS.MONOTONIC_CUMULATIVE_COUNT,
      observedCumulativeCount = 2,
      commodityVersion = "100001",
      sourceKey = "commodity_service:100001",
    })
    assert.is_true(goodCum.trusted)
    assert.are.equal(2, goodCum.observedCumulativeCount)
    assert.are.equal("100001", goodCum.commodityVersion)

    local trustedAuto = repair_ledger.evaluate_delivery_evidence({
      kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID,
      deliveryId = "dlv_diamond_100_2",
    })
    local trustedManual = repair_ledger.evaluate_delivery_evidence({
      kind = repair_ledger.EVIDENCE_KINDS.TRUSTED_MANUAL_CREDENTIAL,
      deliveryId = "dlv_diamond_100_2",
      ticketId = "cs-888",
    })
    local trustedLate = repair_ledger.evaluate_delivery_evidence({
      kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_CONFIRMATION,
      deliveryId = "dlv_diamond_100_2",
    })

    assert.is_true(trustedAuto.trusted)
    assert.is_true(trustedManual.trusted)
    assert.is_true(trustedLate.trusted)
    assert.are.equal("dlv_diamond_100_2", trustedAuto.originalDeliveryId)
    assert.are.equal("dlv_diamond_100_2", trustedManual.originalDeliveryId)
    assert.are.equal("dlv_diamond_100_2", trustedLate.originalDeliveryId)

    -- 确认死状态与死枚举已清理
    assert.is_nil(repair_ledger.STATUS.READY_TO_APPLY)
    assert.is_nil(repair_ledger.STATUS.REJECTED)
    assert.is_nil(repair_ledger.EVIDENCE_KINDS.PLATFORM_REVOCATION_RESULT)
    assert.is_nil(repair_ledger.RESOLUTION_CODES.DEFERRED_OFFLINE_TODO)
    assert.is_nil(repair_ledger.RESOLUTION_CODES.REJECTED_UNTRUSTED_EVIDENCE)
    assert.is_nil(repair_ledger.make_delivery_dedup_key)
  end)

  it("强制执行状态机合法跃迁、终态不可逆、以及额外补偿的一次性编号与原因守卫", function()
    local openRec = assert(repair_ledger.create_record({
      repairId = "rep-rev-001",
      accountKey = "acct_rev_1",
      environment = "production",
      anomalyType = repair_ledger.ANOMALY_TYPES.OVERGRANT_MISDEBIT_OR_REVOCATION,
      businessId = "diamond_100",
      originalDeliveryId = "dlv_rev_1",
      profileRevision = 12,
      knownDelta = { diamonds = -100, units = -1 },
      nowSeconds = 500,
    }))

    -- 无平台核实结果直接跃迁到 REVOCATION_DEBITED 必须被状态机拒绝
    local badRevDebit, badRevErr = repair_ledger.transition_record(openRec, {
      toStatus = repair_ledger.STATUS.CLOSED,
      nowSeconds = 505,
      resolution = {
        code = repair_ledger.RESOLUTION_CODES.REVOCATION_DEBITED,
        summary = "未经核实强扣",
      },
    })
    assert.is_nil(badRevDebit)
    assert.are.equal("platform_result_verification_required", badRevErr)

    -- 挂起留待人工裁定
    local suspended, err1 = repair_ledger.transition_record(openRec, {
      toStatus = repair_ledger.STATUS.SUSPENDED_FOR_MANUAL_RULING,
      reason = "spent_balance_dispute",
      actor = "system_revocation_guard",
      nowSeconds = 510,
      suspendedTransactions = { "rev_1001" },
    })
    assert.is_nil(err1)
    assert.are.equal(repair_ledger.STATUS.SUSPENDED_FOR_MANUAL_RULING, suspended.status)
    assert.are.same({ "rev_1001" }, suspended.suspendedTransactions)
    -- 原记录未被原地修改
    assert.are.equal(repair_ledger.STATUS.OPEN, openRec.status)

    -- 结案带额外补偿但缺少 compensationId 或 compensationReason 时拒绝跃迁
    local badComp, errComp = repair_ledger.transition_record(suspended, {
      toStatus = repair_ledger.STATUS.CLOSED,
      nowSeconds = 520,
      resolution = {
        code = repair_ledger.RESOLUTION_CODES.COMPENSATION_GRANTED,
        summary = "补偿50钻",
        compensationDiamonds = 50,
      },
    })
    assert.is_nil(badComp)
    assert.are.equal("compensation_id_required", errComp)

    local badCompReason, errCompReason = repair_ledger.transition_record(suspended, {
      toStatus = repair_ledger.STATUS.CLOSED,
      nowSeconds = 520,
      compensationId = "comp-once-1",
      resolution = {
        code = repair_ledger.RESOLUTION_CODES.COMPENSATION_GRANTED,
        summary = "补偿50钻",
        compensationDiamonds = 50,
      },
    })
    assert.is_nil(badCompReason)
    assert.are.equal("compensation_reason_required", errCompReason)

    -- 补齐一次性编号与原因后允许结案
    local closed, errClose = repair_ledger.transition_record(suspended, {
      toStatus = repair_ledger.STATUS.CLOSED,
      nowSeconds = 525,
      actor = "gm_auditor_1",
      compensationId = "comp-once-1",
      compensationReason = "平台扣款延迟致体验受损一次性补偿",
      resolution = {
        code = repair_ledger.RESOLUTION_CODES.COMPENSATION_GRANTED,
        summary = "保留现状并发放一次性补偿50钻",
        compensationDiamonds = 50,
      },
    })
    assert.is_nil(errClose)
    assert.are.equal(repair_ledger.STATUS.CLOSED, closed.status)
    assert.are.equal("comp-once-1", closed.compensationId)
    assert.are.equal(3, #closed.auditTrail)

    -- 终态禁止逆向跳转
    local reopened, errReopen = repair_ledger.transition_record(closed, {
      toStatus = repair_ledger.STATUS.OPEN,
      nowSeconds = 530,
    })
    assert.is_nil(reopened)
    assert.are.equal("illegal_status_transition", errReopen)
  end)

  it("单账号试算在余额不足或争议撤销时拦截自动扣回并提示挂起，批量修复必须先单账号试算且校验目标归属", function()
    local profile = {
      accountKey = "acct_preview_1",
      revision = 9,
      isolation = { environment = "production" },
      wallet = { diamondBalance = 40, beriBalance = 500 },
      reviveCounts = { revive_now = 1, revive_safe = 0 },
    }

    -- 已消费余额不足（余额 40，待撤 100）：禁止自动扣回，必须挂起交人工裁定
    local spentPreview = repair_ledger.preview_manual_adjustment(profile, {
      accountKey = "acct_preview_1",
      environment = "production",
      expectedRevision = 9,
      deltaDiamonds = -100,
      platformResultVerified = true,
      reason = "platform_refund_revocation",
    })
    assert.is_true(spentPreview.ok)
    assert.is_false(spentPreview.canAutoApply)
    assert.is_true(spentPreview.involvesSpentBalance)
    assert.are.equal("suspend_for_manual_ruling", spentPreview.recommendedAction)
    assert.are.equal(40, spentPreview.projectedDiamondBalance)
    assert.are.equal(60, spentPreview.shortfallDiamonds)

    -- 无平台结果时禁止自动扣回（钻石、万贝里、复活次数一视同仁）
    local unverifiedPreview = repair_ledger.preview_manual_adjustment(profile, {
      accountKey = "acct_preview_1",
      environment = "production",
      expectedRevision = 9,
      deltaDiamonds = -20,
      platformResultVerified = false,
      reason = "suspected_overgrant",
    })
    assert.is_true(unverifiedPreview.ok)
    assert.is_false(unverifiedPreview.canAutoApply)
    assert.are.equal("suspend_for_manual_ruling", unverifiedPreview.recommendedAction)
    assert.are.equal("platform_result_unverified", unverifiedPreview.reason)

    local unverifiedBeri = repair_ledger.preview_manual_adjustment(profile, {
      accountKey = "acct_preview_1",
      environment = "production",
      expectedRevision = 9,
      deltaBeri = -100,
      platformResultVerified = false,
    })
    assert.is_true(unverifiedBeri.ok)
    assert.is_false(unverifiedBeri.canAutoApply)
    assert.are.equal("platform_result_unverified", unverifiedBeri.reason)

    local disputedBeri = repair_ledger.preview_manual_adjustment(profile, {
      accountKey = "acct_preview_1",
      environment = "production",
      expectedRevision = 9,
      deltaBeri = -100,
      platformResultVerified = true,
      disputed = true,
    })
    assert.is_true(disputedBeri.ok)
    assert.is_false(disputedBeri.canAutoApply)
    assert.are.equal("disputed_revocation", disputedBeri.reason)

    local spentRevive = repair_ledger.preview_manual_adjustment(profile, {
      accountKey = "acct_preview_1",
      environment = "production",
      expectedRevision = 9,
      deltaReviveSafe = -1,
      platformResultVerified = true,
      disputed = false,
    })
    assert.is_true(spentRevive.ok)
    assert.is_false(spentRevive.canAutoApply)
    assert.is_true(spentRevive.involvesSpentBalance)
    assert.are.equal("insufficient_revive_count_spent", spentRevive.reason)

    -- 批量修复未完成单账号试算或账号不在目标范围均被拒绝
    local batchDenied = repair_ledger.preview_manual_adjustment(profile, {
      accountKey = "acct_preview_1",
      environment = "production",
      expectedRevision = 9,
      deltaDiamonds = -20,
      platformResultVerified = true,
      isBatchOperation = true,
      singleAccountPreviewVerified = false,
      targetAccounts = { "acct_preview_1", "acct_preview_2" },
    })
    assert.is_false(batchDenied.ok)
    assert.are.equal("single_account_preview_required", batchDenied.reason)

    local batchOutOfScope = repair_ledger.preview_manual_adjustment(profile, {
      accountKey = "acct_preview_1",
      environment = "production",
      expectedRevision = 9,
      deltaDiamonds = -20,
      platformResultVerified = true,
      isBatchOperation = true,
      singleAccountPreviewVerified = true,
      targetAccounts = { "acct_other_1", "acct_other_2" },
    })
    assert.is_false(batchOutOfScope.ok)
    assert.are.equal("account_not_in_batch_scope", batchOutOfScope.reason)

    -- 余额充足且具备平台确认结果且非争议：允许自动执行
    local okPreview = repair_ledger.preview_manual_adjustment(profile, {
      accountKey = "acct_preview_1",
      environment = "production",
      expectedRevision = 9,
      deltaDiamonds = -30,
      deltaBeri = -200,
      deltaReviveNow = -1,
      platformResultVerified = true,
      disputed = false,
      reason = "confirmed_platform_refund",
    })
    assert.is_true(okPreview.ok)
    assert.is_true(okPreview.canAutoApply)
    assert.is_false(okPreview.involvesSpentBalance)
    assert.are.equal("apply_adjustment", okPreview.recommendedAction)
    assert.are.equal(10, okPreview.projectedDiamondBalance)
    assert.are.equal(300, okPreview.projectedBeriBalance)
    assert.are.equal(0, okPreview.projectedReviveNow)
  end)

  it("构造并校验离线待办任务结构", function()
    local todo, err = repair_ledger.create_offline_todo({
      todoId = "todo-1",
      repairId = "rep-off-1",
      accountKey = "acct_offline_1",
      environment = "studio_test",
      anomalyType = repair_ledger.ANOMALY_TYPES.PAYMENT_UNKNOWN_OR_DUPLICATE,
      businessId = "diamond_100",
      originalDeliveryId = "dlv_offline_1",
      knownDelta = { diamonds = 100, units = 1 },
      evidence = {
        kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID,
        deliveryId = "dlv_offline_1",
      },
      sourceChannel = repair_ledger.SOURCE_CHANNELS.MANUAL_AUDIT,
      nowSeconds = 2000,
    })
    assert.is_nil(err)
    assert.are.equal("todo-1", todo.todoId)
    assert.are.equal("rep-off-1", todo.repairId)
    assert.are.equal("pending", todo.status)
    assert.are.equal(0, todo.attempts)
  end)
end)

local catalog = require("common.core.catalog")
local profile_store = require("server.rules.profile_store")
local diamond_ledger = require("server.rules.diamond_ledger")
local asset_repair = require("server.rules.asset_repair")
local datastore_fixture = require("tests.support.datastore_fixture")

local DATASTORE_NAME = "se_cannon100_m4_repair_test"
local TEST_SCOPE = "m4_repair_scope"

local function build_test_harness()
  local backend = datastore_fixture.new({ initialTimeMs = 1000000 })
  local envCatalog = catalog.build_environment_catalog("studio_test", {
    diamond_100 = { commodityId = 100001 },
    revive_now = { commodityId = 100002 },
    revive_safe = { commodityId = 100003 },
    auto_aim = { commodityId = 100004 },
    berry_200 = { commodityId = 100005 },
    starter_pack = { commodityId = 100006 },
    ship_pack = { commodityId = 100007 },
    skin_01 = { commodityId = 100008 },
  })
  local isolation = {
    mapId = "m4_repair_map",
    environment = "studio_test",
    dataStoreName = DATASTORE_NAME,
    testScope = TEST_SCOPE,
    testAccountAlias = "m4_repair_unit",
  }
  local function open_writer(writerTag)
    local store = profile_store.new({
      storage = backend:open_handle(DATASTORE_NAME, TEST_SCOPE, writerTag),
      isolation = isolation,
      leaseTtlSeconds = 60,
    })
    local ledger = diamond_ledger.new({
      envCatalog = envCatalog,
      profileStore = store,
      defaultBasis = diamond_ledger.DELIVERY_BASIS.UNIQUE_DELIVERY_ID,
    })
    local repair = asset_repair.new({
      envCatalog = envCatalog,
      profileStore = store,
      environment = "studio_test",
    })
    return store, ledger, repair
  end
  return backend, envCatalog, open_writer
end

describe("server.rules.asset_repair (支付补发、无缓存回读与离线待办)", function()
  it("自动恢复、人工核对与迟到通知共用同一原始交付依据，换修复单号重放仍只入账一次", function()
    local _, envCatalog, open_writer = build_test_harness()
    local store, ledger, repair = open_writer("writer-A")

    local acq = store:acquire_entry({
      accountKey = "acct_shared_dlv",
      entryId = "entry-1",
      ownerId = "owner-A",
      testAccountAlias = "m4_repair_unit",
    }, 100)
    assert.is_true(acq.ok)

    -- 1. 自动恢复指向 dlv_2 入账 100 钻
    local autoRes = repair:reconcile_payment_delivery({
      repairId = "rep-auto-001",
      accountKey = "acct_shared_dlv",
      entryId = "entry-1",
      businessId = "diamond_100",
      originalDeliveryId = "dlv_2",
      units = 1,
      sourceChannel = repair_ledger.SOURCE_CHANNELS.AUTO_RECOVER,
      evidence = {
        kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID,
        deliveryId = "dlv_2",
      },
      nowSeconds = 105,
    })
    assert.is_true(autoRes.ok)
    assert.is_true(autoRes.credited)
    assert.are.equal(100, autoRes.deltaDiamonds)
    assert.are.equal(100, autoRes.diamondBalance)
    assert.are.equal(repair_ledger.STATUS.CLOSED, autoRes.record.status)
    assert.are.equal(repair_ledger.RESOLUTION_CODES.CREDITED_BY_ORIGINAL_DELIVERY, autoRes.record.resolution.code)

    -- 2. 人工核对更换全新 repairId，仍指向 dlv_2：恢复显示不双发，修订号不变
    local manualRes = repair:reconcile_payment_delivery({
      repairId = "rep-manual-999",
      accountKey = "acct_shared_dlv",
      entryId = "entry-1",
      businessId = "diamond_100",
      originalDeliveryId = "dlv_2",
      units = 1,
      sourceChannel = repair_ledger.SOURCE_CHANNELS.MANUAL_AUDIT,
      evidence = {
        kind = repair_ledger.EVIDENCE_KINDS.TRUSTED_MANUAL_CREDENTIAL,
        deliveryId = "dlv_2",
        ticketId = "cs-10086",
      },
      nowSeconds = 110,
    })
    assert.is_true(manualRes.ok)
    assert.is_false(manualRes.credited)
    assert.is_true(manualRes.alreadyCredited)
    assert.are.equal(0, manualRes.deltaDiamonds)
    assert.are.equal(100, manualRes.diamondBalance)
    assert.are.equal(autoRes.profileRevision, manualRes.profileRevision)
    assert.are.equal(repair_ledger.STATUS.CLOSED, manualRes.record.status)
    assert.are.equal(
      repair_ledger.RESOLUTION_CODES.ALREADY_CREDITED_DISPLAY_RESTORED,
      manualRes.record.resolution.code
    )

    -- 3. 平台迟到通知直接经由生产 diamond_ledger:reconcile 重放同一 dlv_2：共用主档 deliveryEvidence 零双发
    local readLatest = store:read_account_profile({ accountKey = "acct_shared_dlv", nowSeconds = 112 })
    assert.is_true(readLatest.ok)
    local lateRes = ledger:reconcile({
      store = store,
      accountKey = "acct_shared_dlv",
      entryId = "entry-1",
      profile = readLatest.record,
      item = catalog.find_by_business_id(envCatalog, "diamond_100"),
      platformQuery = {
        deliveryBasis = diamond_ledger.DELIVERY_BASIS.UNIQUE_DELIVERY_ID,
        deliveryId = "dlv_2",
        units = 1,
      },
      nowSeconds = 115,
    })
    assert.is_true(lateRes.ok)
    assert.is_false(lateRes.mutated)
    assert.are.equal(0, lateRes.deltaDiamonds)
    assert.are.equal("duplicate_delivery_noop", lateRes.grantOutcome)
    assert.are.equal(100, lateRes.profile.wallet.diamondBalance)
    assert.are.equal(1, lateRes.profile.entitlements.creditedCounts.diamond_100)
  end)

  it("拒绝将截图、客户端提示、随机编号或可变库存视作交付证明，绝不入账并留待核对", function()
    local _, _, open_writer = build_test_harness()
    local store, _, repair = open_writer("writer-A")

    local acq = store:acquire_entry({
      accountKey = "acct_fake_ev",
      entryId = "entry-1",
      ownerId = "owner-A",
      testAccountAlias = "m4_repair_unit",
    }, 100)
    assert.is_true(acq.ok)

    local rejectedInputs = {
      {
        repairId = "rep-shot-1",
        evidence = { kind = repair_ledger.EVIDENCE_KINDS.SCREENSHOT, imageRef = "pay.png" },
        originalDeliveryId = "dlv_from_shot",
        expectedReason = "untrusted_evidence_screenshot",
      },
      {
        repairId = "rep-toast-1",
        evidence = { kind = repair_ledger.EVIDENCE_KINDS.CLIENT_PROMPT, text = "购买成功" },
        originalDeliveryId = "dlv_from_toast",
        expectedReason = "untrusted_evidence_client_prompt",
      },
      {
        repairId = "rep-rand-1",
        evidence = { kind = repair_ledger.EVIDENCE_KINDS.RANDOM_ID, rawId = "rnd-8811" },
        originalDeliveryId = "rnd-8811",
        expectedReason = "untrusted_evidence_random_id",
      },
      {
        repairId = "rep-mut-1",
        evidence = { kind = repair_ledger.EVIDENCE_KINDS.MUTABLE_INVENTORY_ONLY, observedCount = 2 },
        originalDeliveryId = nil,
        expectedReason = "mutable_inventory_only_pending",
      },
    }

    for index, item in ipairs(rejectedInputs) do
      local res = repair:reconcile_payment_delivery({
        repairId = item.repairId,
        accountKey = "acct_fake_ev",
        entryId = "entry-1",
        businessId = "diamond_100",
        originalDeliveryId = item.originalDeliveryId,
        sourceChannel = repair_ledger.SOURCE_CHANNELS.MANUAL_AUDIT,
        evidence = item.evidence,
        nowSeconds = 100 + index,
      })
      assert.is_false(res.ok)
      assert.is_false(res.credited)
      assert.are.equal(item.expectedReason, res.reason)
      assert.are.equal(repair_ledger.STATUS.PENDING_VERIFICATION, res.record.status)
    end

    local afterRead = store:read_account_profile({ accountKey = "acct_fake_ev", nowSeconds = 120 })
    assert.is_true(afterRead.ok)
    assert.are.equal(0, afterRead.record.wallet.diamondBalance)
    assert.is_nil(afterRead.record.entitlements.creditedCounts.diamond_100)
  end)

  it("写档结果未知时以 UseCache=false 且 WithKeyInfo=true 无缓存回读确认，避免误判双发；修订冲突拒绝盲写", function()
    local backend, _, open_writer = build_test_harness()
    local store, _, repair = open_writer("writer-A")

    local acq = store:acquire_entry({
      accountKey = "acct_unknown_readback",
      entryId = "entry-1",
      ownerId = "owner-A",
      testAccountAlias = "m4_repair_unit",
    }, 100)
    assert.is_true(acq.ok)
    local storageKey = acq.profile.storageKey

    -- 注入过时缓存（0 钻）和一次写后丢回包（unknown_after_commit）
    backend:set_stale_cache(DATASTORE_NAME, TEST_SCOPE, storageKey, acq.profile)
    backend:queue_update_fault(storageKey, { kind = "unknown_after_commit", message = "timeout_after_commit" })

    local res = repair:reconcile_payment_delivery({
      repairId = "rep-unk-1",
      accountKey = "acct_unknown_readback",
      entryId = "entry-1",
      businessId = "diamond_100",
      originalDeliveryId = "dlv_unk_1",
      sourceChannel = repair_ledger.SOURCE_CHANNELS.AUTO_RECOVER,
      evidence = {
        kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID,
        deliveryId = "dlv_unk_1",
      },
      nowSeconds = 105,
    })
    assert.is_true(res.ok)
    assert.are.equal(100, res.diamondBalance)
    assert.are.equal(repair_ledger.STATUS.CLOSED, res.record.status)

    -- 验证至少发生过一次 UseCache=false 且 WithKeyInfo=true 的无缓存回读
    local sawUncachedRead = false
    for _, call in ipairs(backend.calls) do
      if call.op == "get" and call.storageKey == storageKey and call.useCache == false and call.withKeyInfo == true then
        sawUncachedRead = true
        break
      end
    end
    assert.is_true(sawUncachedRead)

    -- 预期修订号不匹配时拒绝写入（UpdateAsync 转换校验）
    local mismatchRes = repair:reconcile_payment_delivery({
      repairId = "rep-rev-mismatch",
      accountKey = "acct_unknown_readback",
      entryId = "entry-1",
      businessId = "diamond_100",
      originalDeliveryId = "dlv_unk_2",
      expectedRevision = 999,
      sourceChannel = repair_ledger.SOURCE_CHANNELS.MANUAL_AUDIT,
      evidence = {
        kind = repair_ledger.EVIDENCE_KINDS.TRUSTED_MANUAL_CREDENTIAL,
        deliveryId = "dlv_unk_2",
      },
      nowSeconds = 108,
    })
    assert.is_false(mismatchRes.ok)
    assert.are.equal("revision_mismatch", mismatchRes.reason)
  end)

  it("离线账号先登记待办，待下次取得合法写入权后再串行核对并落盘一次", function()
    local _, _, open_writer = build_test_harness()
    local store, _, repair = open_writer("writer-A")

    -- 账号尚未取得活跃租约（离线态）
    local offlineRes = repair:reconcile_payment_delivery({
      repairId = "rep-offline-1",
      accountKey = "acct_offline_queue",
      entryId = nil,
      businessId = "diamond_100",
      originalDeliveryId = "dlv_off_1",
      sourceChannel = repair_ledger.SOURCE_CHANNELS.MANUAL_AUDIT,
      evidence = {
        kind = repair_ledger.EVIDENCE_KINDS.TRUSTED_MANUAL_CREDENTIAL,
        deliveryId = "dlv_off_1",
      },
      nowSeconds = 200,
    })
    assert.is_true(offlineRes.ok)
    assert.is_true(offlineRes.deferred)
    assert.is_false(offlineRes.credited)
    assert.are.equal(repair_ledger.STATUS.OFFLINE_QUEUED, offlineRes.record.status)
    assert.are.equal(1, #repair:list_offline_todos("acct_offline_queue"))

    -- 账号上线并取得合法写入权
    local acq = store:acquire_entry({
      accountKey = "acct_offline_queue",
      entryId = "entry-online-1",
      ownerId = "owner-A",
      testAccountAlias = "m4_repair_unit",
    }, 250)
    assert.is_true(acq.ok)

    local flushRes = repair:flush_offline_todos("acct_offline_queue", "entry-online-1", 255)
    assert.is_true(flushRes.ok)
    assert.are.equal(1, flushRes.processedCount)
    assert.are.equal(1, flushRes.appliedCount)
    assert.are.equal(0, #repair:list_offline_todos("acct_offline_queue"))

    local afterRead = store:read_account_profile({ accountKey = "acct_offline_queue", nowSeconds = 256 })
    assert.is_true(afterRead.ok)
    assert.are.equal(100, afterRead.record.wallet.diamondBalance)
    assert.are.equal(1, afterRead.record.entitlements.creditedCounts.diamond_100)

    -- 再次 flush 无剩余待办，零额外写入
    local flushAgain = repair:flush_offline_todos("acct_offline_queue", "entry-online-1", 257)
    assert.are.equal(0, flushAgain.processedCount)
  end)
end)

local history_rank_sync = require("server.rules.history_rank_sync")
local history_rank_schema = require("common.domain.history_rank_schema")
local profile_schema = require("server.rules.profile_schema")
local m3_test_helpers = require("tests.support.m3_test_helpers")

describe("server.rules.asset_repair (撤销挂起、补偿、阵亡对账、主档损坏与历史榜重建)", function()
  it("已消费或有争议的平台撤销暂停受影响交易、保留现状挂起留待人工裁定，裁定与一次性补偿严格幂等", function()
    local _, _, open_writer = build_test_harness()
    local store, ledger, repair = open_writer("writer-A")

    local acq = store:acquire_entry({
      accountKey = "acct_revoke_spent",
      entryId = "entry-rev-1",
      ownerId = "owner-A",
      testAccountAlias = "m4_repair_unit",
    }, 100)
    assert.is_true(acq.ok)

    -- 先入账 100 钻，再消费 60 钻（余额余 40 钻）
    local grant = repair:reconcile_payment_delivery({
      repairId = "rep-seed-grant",
      accountKey = "acct_revoke_spent",
      entryId = "entry-rev-1",
      businessId = "diamond_100",
      originalDeliveryId = "dlv_orig_100",
      sourceChannel = repair_ledger.SOURCE_CHANNELS.AUTO_RECOVER,
      evidence = {
        kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID,
        deliveryId = "dlv_orig_100",
      },
      nowSeconds = 105,
    })
    assert.is_true(grant.ok)
    assert.are.equal(100, grant.diamondBalance)

    local spend = ledger:spend_diamonds({
      accountKey = "acct_revoke_spent",
      entryId = "entry-rev-1",
      opId = "spend-skin-part-1",
      amount = 60,
      reason = "shop_purchase",
      nowSeconds = 110,
    })
    assert.is_true(spend.ok)
    assert.are.equal(40, spend.diamondBalance)

    -- 平台撤销 100 钻：余额仅 40（已消费 60），必须暂停受影响交易、保留现状 40 钻并挂起留待人工裁定
    local revRes = repair:handle_revocation_or_adjustment({
      repairId = "rep-rev-spent-1",
      revocationId = "plat-rev-9001",
      accountKey = "acct_revoke_spent",
      entryId = "entry-rev-1",
      businessId = "diamond_100",
      originalDeliveryId = "dlv_orig_100",
      revokedUnits = 1,
      revokedDiamonds = 100,
      platformResultVerified = true,
      disputed = true,
      nowSeconds = 120,
    })
    assert.is_true(revRes.ok)
    assert.is_true(revRes.suspended)
    assert.is_true(revRes.involvesSpentBalance)
    assert.are.equal(40, revRes.diamondBalance)
    assert.are.equal(repair_ledger.STATUS.SUSPENDED_FOR_MANUAL_RULING, revRes.record.status)
    assert.is_true(repair:is_account_frozen("acct_revoke_spent"))

    -- 冻结期间再次发起普通扣减调整应被暂停守卫拦截
    local blockedDuringFreeze = repair:handle_revocation_or_adjustment({
      repairId = "rep-rev-blocked-2",
      revocationId = "plat-rev-9002",
      accountKey = "acct_revoke_spent",
      entryId = "entry-rev-1",
      businessId = "diamond_100",
      revokedUnits = 1,
      revokedDiamonds = 10,
      platformResultVerified = true,
      nowSeconds = 122,
    })
    assert.is_false(blockedDuringFreeze.ok)
    assert.are.equal("account_transactions_frozen", blockedDuringFreeze.reason)

    -- 确认主档保留了原购买凭据与撤销记录，余额仍为 40
    local snapBeforeRuling = store:read_account_profile({ accountKey = "acct_revoke_spent", nowSeconds = 125 })
    assert.are.equal(40, snapBeforeRuling.record.wallet.diamondBalance)
    assert.are.equal(1, snapBeforeRuling.record.entitlements.creditedCounts.diamond_100)
    assert.are.equal(1, #snapBeforeRuling.record.entitlements.revocationRecords)
    assert.are.equal("plat-rev-9001", snapBeforeRuling.record.entitlements.revocationRecords[1].revocationId)

    -- 人工裁定：扣回 20 钻留 20 钻并解除冻结结案
    local ruling = repair:resolve_manual_ruling({
      repairId = "rep-rev-spent-1",
      rulingId = "ruling-001",
      accountKey = "acct_revoke_spent",
      entryId = "entry-rev-1",
      decision = "partial_debit",
      debitDiamonds = 20,
      decidedBy = "gm_lead_1",
      reason = "核实已消费部分豁免，剩余余额折半扣回",
      nowSeconds = 130,
    })
    assert.is_true(ruling.ok)
    assert.are.equal(20, ruling.diamondBalance)
    assert.are.equal(repair_ledger.STATUS.CLOSED, ruling.record.status)
    assert.is_false(repair:is_account_frozen("acct_revoke_spent"))

    -- 同一 rulingId 重放不二次扣钻
    local rulingReplay = repair:resolve_manual_ruling({
      repairId = "rep-rev-spent-1",
      rulingId = "ruling-001",
      accountKey = "acct_revoke_spent",
      entryId = "entry-rev-1",
      decision = "partial_debit",
      debitDiamonds = 20,
      decidedBy = "gm_lead_1",
      reason = "重复提交",
      nowSeconds = 132,
    })
    assert.is_true(rulingReplay.ok)
    assert.is_true(rulingReplay.alreadyApplied)
    assert.are.equal(20, rulingReplay.diamondBalance)

    -- 额外一次性补偿：缺原因被拒；合规发一次后换 repairId 重放同一 compensationId 仍只发一次
    local badComp = repair:grant_compensation({
      repairId = "rep-comp-bad",
      compensationId = "comp-once-77",
      accountKey = "acct_revoke_spent",
      entryId = "entry-rev-1",
      diamonds = 50,
      reason = "",
      nowSeconds = 135,
    })
    assert.is_false(badComp.ok)
    assert.are.equal("compensation_reason_required", badComp.reason)

    local comp1 = repair:grant_compensation({
      repairId = "rep-comp-1",
      compensationId = "comp-once-77",
      accountKey = "acct_revoke_spent",
      entryId = "entry-rev-1",
      diamonds = 50,
      reason = "撤销核对延迟一次性体验补偿",
      nowSeconds = 136,
    })
    assert.is_true(comp1.ok)
    assert.is_true(comp1.credited)
    assert.are.equal(70, comp1.diamondBalance)

    local comp2 = repair:grant_compensation({
      repairId = "rep-comp-2-different-id",
      compensationId = "comp-once-77",
      accountKey = "acct_revoke_spent",
      entryId = "entry-rev-1",
      diamonds = 50,
      reason = "撤销核对延迟一次性体验补偿",
      nowSeconds = 138,
    })
    assert.is_true(comp2.ok)
    assert.is_false(comp2.credited)
    assert.is_true(comp2.alreadyGranted)
    assert.are.equal(70, comp2.diamondBalance)
  end)

  it("阵亡、击沉与成长错位按 ADR-0005 双档对读：全量校验收款人、金额、扣次、技能惩罚、单边幻影与等待期采购", function()
    local _, _, open_writer = build_test_harness()
    local _, _, repair = open_writer("writer-A")

    local victimProfile = {
      accountKey = "acct_victim",
      revision = 10,
      growth = {
        level = 2,
        xpQuarters = 0,
        skills = { 1, 10 },
        choices = {},
      },
      entitlements = {
        skins = { skin_01 = { paid = 6800, gold = false, refunded = false } },
      },
      processedOps = {
        ["shop:buy:skin_01"] = { opId = "shop:buy:skin_01", status = "committed" },
      },
      deathHistory = {
        {
          deathId = "death-42",
          settlementMode = "normal",
          hitOrder = 100,
          spentReviveCount = 0,
          removedSkill = 27,
          beforePenalty = {
            level = 3,
            xpQuarters = 120,
            skills = { 1, 10, 27 },
          },
          postDeathRewards = {
            { hitOrder = 105, xpQuarters = 40, beri = 60, eventType = "chest" },
          },
        },
      },
      reconciliation = {
        incomingKills = {},
        outgoingDeaths = {
          {
            deathId = "death-42",
            victimAccountKey = "acct_victim",
            killerAccountKey = "acct_killer",
            hitOrder = 100,
            xpQuarters = 200,
            beri = 240,
            status = "confirmed",
          },
        },
      },
    }
    local killerProfile = {
      accountKey = "acct_killer",
      revision = 8,
      reconciliation = {
        incomingKills = {
          {
            deathId = "death-42",
            victimAccountKey = "acct_victim",
            killerAccountKey = "acct_killer",
            hitOrder = 100,
            xpQuarters = 200,
            beri = 240,
            status = "credited",
          },
        },
        outgoingDeaths = {},
      },
    }

    local okMatch = repair:reconcile_death_mismatch({
      repairId = "rep-death-ok",
      accountKey = "acct_victim",
      deathId = "death-42",
      victimProfile = victimProfile,
      killerProfile = killerProfile,
      waitPeriodPurchases = {
        { opId = "shop:buy:skin_01", businessId = "skin_01", kind = "skin" },
      },
      nowSeconds = 300,
    })
    assert.is_true(okMatch.ok)
    assert.is_true(okMatch.consistent, table.concat(okMatch.discrepancies or {}, ","))
    assert.are.equal(1, okMatch.deathSettlementCount)
    assert.are.equal(repair_ledger.STATUS.CLOSED, okMatch.record.status)

    -- 1. 击沉方缺少对应 incomingKills 时进入待核对
    local missingKiller = {
      accountKey = "acct_killer",
      revision = 8,
      reconciliation = { incomingKills = {}, outgoingDeaths = {} },
    }
    local mismatch = repair:reconcile_death_mismatch({
      repairId = "rep-death-miss",
      accountKey = "acct_victim",
      deathId = "death-42",
      victimProfile = victimProfile,
      killerProfile = missingKiller,
      nowSeconds = 305,
    })
    assert.is_true(mismatch.ok)
    assert.is_false(mismatch.consistent)
    assert.are.equal(repair_ledger.STATUS.PENDING_VERIFICATION, mismatch.record.status)
    assert.are.equal("missing_killer_credit", mismatch.discrepancies[1])

    -- 2. 乙档有 outgoing 但未提供 killerProfile：绝不跳过直接结案
    local noKillerProfile = repair:reconcile_death_mismatch({
      repairId = "rep-death-nokiller",
      accountKey = "acct_victim",
      deathId = "death-42",
      victimProfile = victimProfile,
      nowSeconds = 306,
    })
    assert.is_false(noKillerProfile.consistent)
    assert.are.equal("killer_profile_unavailable", noKillerProfile.discrepancies[1])

    -- 3. 乙档缺 outgoing 但甲档有幻影 incomingKills
    local victimNoOutgoing = profile_schema.deep_copy(victimProfile)
    victimNoOutgoing.reconciliation.outgoingDeaths = {}
    local phantomRes = repair:reconcile_death_mismatch({
      repairId = "rep-death-phantom",
      accountKey = "acct_victim",
      deathId = "death-42",
      victimProfile = victimNoOutgoing,
      killerProfile = killerProfile,
      nowSeconds = 307,
    })
    assert.is_false(phantomRes.consistent)
    assert.are.equal("phantom_killer_credit_without_victim_outgoing", phantomRes.discrepancies[1])

    -- 4. 赏金/经验金额不一致与收款人不匹配
    local badAmountKiller = profile_schema.deep_copy(killerProfile)
    badAmountKiller.reconciliation.incomingKills[1].beri = 999
    local amtRes = repair:reconcile_death_mismatch({
      repairId = "rep-death-amount",
      accountKey = "acct_victim",
      deathId = "death-42",
      victimProfile = victimProfile,
      killerProfile = badAmountKiller,
      nowSeconds = 308,
    })
    assert.is_false(amtRes.consistent)
    assert.are.equal("reward_amount_mismatch", amtRes.discrepancies[1])

    -- 5. 复活扣次错误（revive_now 却 spentReviveCount=0）、技能惩罚顺序错误、等待期采购丢失与死后奖励 hitOrder 倒挂
    local badVictim = profile_schema.deep_copy(victimProfile)
    badVictim.deathHistory[1].settlementMode = "revive_now"
    badVictim.deathHistory[1].spentReviveCount = 0
    badVictim.deathHistory[1].removedSkill = 1 -- 应移除最后学会的 27
    badVictim.deathHistory[1].postDeathRewards = {
      { hitOrder = 50, xpQuarters = 40, beri = 60 }, -- 早于阵亡 hitOrder=100
    }
    badVictim.processedOps = {}
    badVictim.entitlements.skins = {}
    local multiErr = repair:reconcile_death_mismatch({
      repairId = "rep-death-multi-err",
      accountKey = "acct_victim",
      deathId = "death-42",
      victimProfile = badVictim,
      killerProfile = killerProfile,
      waitPeriodPurchases = {
        { opId = "shop:buy:skin_01", businessId = "skin_01", kind = "skin" },
      },
      nowSeconds = 309,
    })
    assert.is_false(multiErr.consistent)
    local joined = table.concat(multiErr.discrepancies, ",")
    assert.is_truthy(joined:find("paid_revive_spent_count_mismatch", 1, true))
    assert.is_truthy(joined:find("removed_skill_order_mismatch", 1, true))
    assert.is_truthy(joined:find("post_death_reward_hit_order_invalid", 1, true))
    assert.is_truthy(joined:find("wait_period_purchase_missing", 1, true))
  end)

  it("主档损坏暂停资产变化、从历史备份合成晚到收益/消费/永久权益并重建历史三榜（净击杀允许下降为负）", function()
    local _, _, open_writer = build_test_harness()
    local store, _, repair = open_writer("writer-A")

    -- 预置旧自定义存档历史三榜：原净击杀 +8，原最大赏格 2400，原累计赏金 3000
    local archivePort = m3_test_helpers.make_archive_port()
    local archiveRef = archivePort:player_ref("acct_corrupt_1")
    archivePort:set_raw(archiveRef, "se_cannon100_hist_max_bounty", 2400)
    archivePort:set_raw(
      archiveRef,
      "se_cannon100_hist_net_kills",
      history_rank_schema.encode_board_value(history_rank_schema.BOARD_IDS.NET_KILLS, 8)
    )
    archivePort:set_raw(archiveRef, "se_cannon100_hist_total_bounty", 3000)
    local rankSync = history_rank_sync.new({ port = archivePort })

    -- 准备一个合法的历史备份档（含 dlv_1 的 100 钻）
    local acq = store:acquire_entry({
      accountKey = "acct_corrupt_1",
      entryId = "entry-corrupt-1",
      ownerId = "owner-A",
      testAccountAlias = "m4_repair_unit",
    }, 400)
    assert.is_true(acq.ok)
    local seeded = repair:reconcile_payment_delivery({
      repairId = "rep-corrupt-seed",
      accountKey = "acct_corrupt_1",
      entryId = "entry-corrupt-1",
      businessId = "diamond_100",
      originalDeliveryId = "dlv_backup_1",
      sourceChannel = repair_ledger.SOURCE_CHANNELS.AUTO_RECOVER,
      evidence = { kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID, deliveryId = "dlv_backup_1" },
      nowSeconds = 405,
    })
    assert.is_true(seeded.ok)
    local backupProfile = profile_schema.clone_profile(seeded.profile)
    backupProfile.statistics = {
      entry = { kills = 0, deaths = 0, bestStreak = 0, maxBounty = 0, bountyEarned = 0 },
      history = { kills = 10, deaths = 2, bestStreak = 4, maxBounty = 2400, bountyEarned = 3000 },
    }

    -- 损坏标记触发暂停变化（在当前租约有效期内执行）
    repair:freeze_account_for_corruption("acct_corrupt_1", "corrupted_datastore_payload", 420)
    assert.is_true(repair:is_account_frozen("acct_corrupt_1"))

    -- 冻结期间拒绝普通支付补发变更该账号资产
    local blockedPay = repair:reconcile_payment_delivery({
      repairId = "rep-corrupt-blocked-pay",
      accountKey = "acct_corrupt_1",
      entryId = "entry-corrupt-1",
      businessId = "diamond_100",
      originalDeliveryId = "dlv_blocked_during_freeze",
      sourceChannel = repair_ledger.SOURCE_CHANNELS.AUTO_RECOVER,
      evidence = { kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID, deliveryId = "dlv_blocked_during_freeze" },
      nowSeconds = 422,
    })
    assert.is_false(blockedPay.ok)
    assert.are.equal("account_transactions_frozen", blockedPay.reason)

    -- 执行主档损坏恢复与历史三榜重建：
    -- 1. 重放已在备份中的 dlv_backup_1（绝不双发）+ 新增晚到已确认 dlv_late_2 (+100 钻)
    -- 2. 保留备份后已确认消费 spend_post_1 (-60 钻) -> 净余额应为 100 + 100 - 60 = 140
    -- 3. 保留永久权益 autoAimOwned = true
    -- 4. 存疑线索 suspect-x 标待核对不入账
    -- 5. 已确认主档战绩 deaths 增至 14（kills=10, deaths=14 -> netKills = -4，maxBounty=3600, totalBounty=5200）
    local recRes = repair:recover_corrupted_profile_and_rebuild_ranks({
      repairId = "rep-corrupt-recover-1",
      accountKey = "acct_corrupt_1",
      entryId = "entry-corrupt-1",
      backupProfile = backupProfile,
      confirmedLateDeliveries = {
        { businessId = "diamond_100", deliveryId = "dlv_backup_1", units = 1 },
        { businessId = "diamond_100", deliveryId = "dlv_late_2", units = 1 },
      },
      confirmedPostBackupSpends = {
        { spendId = "spend_post_1", diamonds = 60, reason = "skin_discount" },
      },
      confirmedPermanentEntitlements = {
        autoAimOwned = true,
      },
      confirmedHistoryStats = {
        kills = 10,
        deaths = 14,
        bestStreak = 4,
        maxBounty = 3600,
        bountyEarned = 5200,
      },
      suspectItems = {
        {
          verificationId = "suspect-x",
          businessId = "diamond_100",
          reason = "unverified_screenshot_during_outage",
        },
      },
      historyRankSync = rankSync,
      remoteMaxBoardRevision = 3,
      nowSeconds = 430,
    })

    assert.is_true(recRes.ok, tostring(recRes.reason))
    assert.is_false(repair:is_account_frozen("acct_corrupt_1"))
    assert.are.equal(repair_ledger.STATUS.CLOSED, recRes.record.status)
    assert.are.equal(140, recRes.profile.wallet.diamondBalance)
    assert.are.equal(2, recRes.profile.entitlements.creditedCounts.diamond_100)
    assert.is_true(recRes.profile.entitlements.autoAimOwned)
    assert.are.equal(1, #recRes.profile.entitlements.pendingVerifications)
    assert.are.equal("suspect-x", recRes.profile.entitlements.pendingVerifications[1].verificationId)

    local okValid, validErr = profile_schema.validate_profile(recRes.profile)
    assert.is_true(okValid, tostring(validErr))

    -- 核验历史三榜：net_kills 必须从 +8 下降为 -4，其余两榜升至新高，写入值均为合法非负整数
    local netRaw = archivePort:peek_raw(archiveRef, "se_cannon100_hist_net_kills")
    assert.are.equal(
      history_rank_schema.encode_board_value(history_rank_schema.BOARD_IDS.NET_KILLS, -4),
      netRaw
    )
    assert.are.equal(3600, archivePort:peek_raw(archiveRef, "se_cannon100_hist_max_bounty"))
    assert.are.equal(5200, archivePort:peek_raw(archiveRef, "se_cannon100_hist_total_bounty"))
    assert.are.equal(3, #archivePort.writeCalls)
    for _, call in ipairs(archivePort.writeCalls) do
      assert.is_true(history_rank_schema.is_valid_archive_value(call.value))
    end
  end)

  it("首日签到 100 钻原子写入主档且同日换 opId 重放绝不双发", function()
    local _, _, open_writer = build_test_harness()
    local store, _, repair = open_writer("writer-A")

    local acq = store:acquire_entry({
      accountKey = "acct_signin_1",
      entryId = "entry-sign-1",
      ownerId = "owner-A",
      testAccountAlias = "m4_repair_unit",
    }, 1000)
    assert.is_true(acq.ok)

    local serverDay1Time = 1735660800 + 3600 -- 北京时间自然日内
    local first = repair:claim_sign_in_into_profile({
      accountKey = "acct_signin_1",
      entryId = "entry-sign-1",
      opId = "signin-op-A",
      serverTimeSeconds = serverDay1Time,
      nowSeconds = 1005,
    })
    assert.is_true(first.ok)
    assert.is_true(first.claimed)
    assert.are.equal(100, first.grantedDiamonds)
    assert.are.equal(100, first.diamondBalance)
    assert.are.equal(1, first.claimedDays)
    assert.is_nil(first.profile.activities)
    assert.is_table(first.profile.activity)
    assert.is_nil(first.profile.activity.wallet)
    assert.are.equal(1, first.profile.activity.signIn.claimedDays)
    assert.are.equal(100, first.profile.activity.grantedTotals.diamonds)
    local okValidSign, errSign = profile_schema.validate_profile(first.profile)
    assert.is_true(okValidSign, tostring(errSign))

    local second = repair:claim_sign_in_into_profile({
      accountKey = "acct_signin_1",
      entryId = "entry-sign-1",
      opId = "signin-op-B-different",
      serverTimeSeconds = serverDay1Time + 60,
      nowSeconds = 1010,
    })
    assert.is_true(second.ok)
    assert.is_false(second.claimed)
    assert.is_true(second.alreadyClaimed)
    assert.are.equal(0, second.grantedDiamonds)
    assert.are.equal(100, second.diamondBalance)
    assert.are.equal(first.profileRevision, second.profileRevision)
  end)

  it("余额充足且平台已确认的无争议撤销自动扣回；缺平台确认或豁免裁定绝不盲扣；写未落盘未知提交回读不误判已到账", function()
    local backend, _, open_writer = build_test_harness()
    local store, _, repair = open_writer("writer-A")

    local acq = store:acquire_entry({
      accountKey = "acct_edge_cases",
      entryId = "entry-edge-1",
      ownerId = "owner-A",
      testAccountAlias = "m4_repair_unit",
    }, 100)
    assert.is_true(acq.ok)
    local storageKey = acq.profile.storageKey

    -- 1. 连续 2 次写未落盘未知提交（耗尽首写 + 回读后自动重试返回 UNKNOWN）：
    -- asset_repair 无缓存回读确认未落盘，不误判已入账且余额仍为 0
    for _ = 1, 2 do
      backend:queue_update_fault(storageKey, { kind = "unknown_not_committed", message = "timeout_before_commit" })
    end
    local unkNotCommitted = repair:reconcile_payment_delivery({
      repairId = "rep-unk-not-committed-1",
      accountKey = "acct_edge_cases",
      entryId = "entry-edge-1",
      businessId = "diamond_100",
      originalDeliveryId = "dlv_edge_1",
      sourceChannel = repair_ledger.SOURCE_CHANNELS.AUTO_RECOVER,
      evidence = { kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID, deliveryId = "dlv_edge_1" },
      nowSeconds = 102,
    })
    assert.is_false(unkNotCommitted.ok)
    assert.is_false(unkNotCommitted.credited)
    assert.are.equal("unknown_commit_unconfirmed", unkNotCommitted.reason)
    assert.are.equal(repair_ledger.STATUS.PENDING_VERIFICATION, unkNotCommitted.record.status)

    -- 随后重试（换新 repairId）正常入账 100 钻，再入第 2 笔到 200 钻
    local retryOk = repair:reconcile_payment_delivery({
      repairId = "rep-unk-retry-2",
      accountKey = "acct_edge_cases",
      entryId = "entry-edge-1",
      businessId = "diamond_100",
      originalDeliveryId = "dlv_edge_1",
      sourceChannel = repair_ledger.SOURCE_CHANNELS.AUTO_RECOVER,
      evidence = { kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID, deliveryId = "dlv_edge_1" },
      nowSeconds = 104,
    })
    assert.is_true(retryOk.ok, tostring(retryOk.reason))
    assert.are.equal(100, retryOk.diamondBalance)

    local secondGrant = repair:reconcile_payment_delivery({
      repairId = "rep-edge-grant-2",
      accountKey = "acct_edge_cases",
      entryId = "entry-edge-1",
      businessId = "diamond_100",
      originalDeliveryId = "dlv_edge_2",
      sourceChannel = repair_ledger.SOURCE_CHANNELS.AUTO_RECOVER,
      evidence = { kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID, deliveryId = "dlv_edge_2" },
      nowSeconds = 106,
    })
    assert.is_true(secondGrant.ok)
    assert.are.equal(200, secondGrant.diamondBalance)

    -- 2. 余额充足且有平台确认且无争议 -> 自动扣回 100 钻，余额变 100 且不冻结
    local autoDebit = repair:handle_revocation_or_adjustment({
      repairId = "rep-rev-auto-1",
      revocationId = "plat-rev-auto-1",
      accountKey = "acct_edge_cases",
      entryId = "entry-edge-1",
      businessId = "diamond_100",
      originalDeliveryId = "dlv_edge_2",
      revokedUnits = 1,
      revokedDiamonds = 100,
      platformResultVerified = true,
      disputed = false,
      nowSeconds = 108,
    })
    assert.is_true(autoDebit.ok)
    assert.is_true(autoDebit.debited)
    assert.is_false(autoDebit.suspended)
    assert.are.equal(100, autoDebit.diamondBalance)
    assert.is_false(repair:is_account_frozen("acct_edge_cases"))
    assert.are.equal(repair_ledger.STATUS.CLOSED, autoDebit.record.status)

    -- 3. 缺平台确认（platformResultVerified = false）即使余额充足也挂起，再由人工裁定豁免（waive）保留 100 钻
    local unverified = repair:handle_revocation_or_adjustment({
      repairId = "rep-rev-unverified-1",
      revocationId = "plat-rev-unverified-1",
      accountKey = "acct_edge_cases",
      entryId = "entry-edge-1",
      businessId = "diamond_100",
      revokedUnits = 1,
      revokedDiamonds = 100,
      platformResultVerified = false,
      nowSeconds = 110,
    })
    assert.is_true(unverified.ok)
    assert.is_true(unverified.suspended)
    assert.are.equal(100, unverified.diamondBalance)
    assert.is_true(repair:is_account_frozen("acct_edge_cases"))

    local waived = repair:resolve_manual_ruling({
      repairId = "rep-rev-unverified-1",
      rulingId = "ruling-waive-1",
      accountKey = "acct_edge_cases",
      entryId = "entry-edge-1",
      decision = "waive",
      decidedBy = "gm_auditor_2",
      reason = "平台未确认退款，豁免扣回保持原余额",
      nowSeconds = 112,
    })
    assert.is_true(waived.ok)
    assert.are.equal(100, waived.diamondBalance)
    assert.is_false(repair:is_account_frozen("acct_edge_cases"))
    assert.are.equal(repair_ledger.RESOLUTION_CODES.MANUAL_RULING_WAIVED, waived.record.resolution.code)

    -- 确定性台账列表导出且拷贝隔离（精确 5 条：unk_not_committed, retryOk, secondGrant, autoDebit, unverified）
    local listed = repair:list_records()
    assert.are.equal(5, #listed)
    assert.are.equal("rep-unk-not-committed-1", listed[1].repairId)
    listed[1].status = "tampered"
    assert.are.equal(repair_ledger.STATUS.PENDING_VERIFICATION, repair:get_record("rep-unk-not-committed-1").status)
  end)

  it("永久权益（皮肤双渠道返钻/自瞄/礼包）与非钻石数量商品补发防重，及可靠累计份数 0,1,1,2,1,2 序列只增不减", function()
    local _, _, open_writer = build_test_harness()
    local store, _, repair = open_writer("writer-A")

    local acq = store:acquire_entry({
      accountKey = "acct_perm_and_cum",
      entryId = "entry-pc-1",
      ownerId = "owner-A",
      testAccountAlias = "m4_repair_unit",
    }, 100)
    assert.is_true(acq.ok)

    -- 1. 预置钻石购肤 skin_01（实付 6800 钻，gold=false）
    local seedSkin = store:apply_account_mutation({
      accountKey = "acct_perm_and_cum",
      entryId = "entry-pc-1",
      opId = "seed_diamond_skin_01",
      opType = "seed_skin",
      mutator = function(draft)
        draft.entitlements.skins.skin_01 = { paid = 6800, gold = false, refunded = false }
        return true, {}
      end,
    }, 101)
    assert.is_true(seedSkin.ok)

    -- 补发金豆皮肤 skin_01：自动触发一次原实扣 6800 钻返还并置 gold=true, refunded=true
    local skinGrant = repair:reconcile_payment_delivery({
      repairId = "rep-skin-1",
      accountKey = "acct_perm_and_cum",
      entryId = "entry-pc-1",
      businessId = "skin_01",
      originalDeliveryId = "dlv_skin_01_a",
      evidence = { kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID, deliveryId = "dlv_skin_01_a" },
      nowSeconds = 102,
    })
    assert.is_true(skinGrant.ok, tostring(skinGrant.reason))
    assert.is_true(skinGrant.credited)
    assert.are.equal(6800, skinGrant.deltaDiamonds)
    assert.are.equal(6800, skinGrant.diamondBalance)
    assert.is_true(skinGrant.profile.entitlements.skins.skin_01.gold)
    assert.is_true(skinGrant.profile.entitlements.skins.skin_01.refunded)

    -- 换 repairId 和不同交付号再次补发 skin_01：永久权益防双发、绝不二次返钻
    local skinDup = repair:reconcile_payment_delivery({
      repairId = "rep-skin-2",
      accountKey = "acct_perm_and_cum",
      entryId = "entry-pc-1",
      businessId = "skin_01",
      originalDeliveryId = "dlv_skin_01_b",
      evidence = { kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID, deliveryId = "dlv_skin_01_b" },
      nowSeconds = 103,
    })
    assert.is_true(skinDup.ok)
    assert.is_false(skinDup.credited)
    assert.is_true(skinDup.alreadyCredited)
    assert.are.equal(6800, skinDup.diamondBalance)

    -- 2. 自瞄与礼包（starter_pack +150 万贝里, ship_pack +6800 钻）只发一次
    local aimGrant = repair:reconcile_payment_delivery({
      repairId = "rep-aim-1",
      accountKey = "acct_perm_and_cum",
      entryId = "entry-pc-1",
      businessId = "auto_aim",
      originalDeliveryId = "dlv_aim_1",
      evidence = { kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID, deliveryId = "dlv_aim_1" },
      nowSeconds = 104,
    })
    assert.is_true(aimGrant.ok and aimGrant.credited)
    assert.is_true(aimGrant.profile.entitlements.autoAimOwned)

    local starterGrant = repair:reconcile_payment_delivery({
      repairId = "rep-starter-1",
      accountKey = "acct_perm_and_cum",
      entryId = "entry-pc-1",
      businessId = "starter_pack",
      originalDeliveryId = "dlv_starter_1",
      evidence = { kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID, deliveryId = "dlv_starter_1" },
      nowSeconds = 105,
    })
    assert.is_true(starterGrant.ok and starterGrant.credited)
    assert.are.equal(150, starterGrant.record.knownDelta.beri)
    assert.are.equal(150, starterGrant.profile.wallet.beriBalance)
    assert.is_true(starterGrant.profile.entitlements.packs.starter_pack.granted)

    local starterDup = repair:reconcile_payment_delivery({
      repairId = "rep-starter-2",
      accountKey = "acct_perm_and_cum",
      entryId = "entry-pc-1",
      businessId = "starter_pack",
      originalDeliveryId = "dlv_starter_1",
      evidence = { kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID, deliveryId = "dlv_starter_1" },
      nowSeconds = 106,
    })
    assert.is_true(starterDup.ok and starterDup.alreadyCredited)
    assert.are.equal(150, starterDup.profile.wallet.beriBalance)

    -- 3. 非钻石数量型商品（berry_200 与 revive_now）完整记录 knownDelta 与入账
    local berryGrant = repair:reconcile_payment_delivery({
      repairId = "rep-berry-1",
      accountKey = "acct_perm_and_cum",
      entryId = "entry-pc-1",
      businessId = "berry_200",
      originalDeliveryId = "dlv_berry_1",
      units = 2,
      evidence = { kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID, deliveryId = "dlv_berry_1" },
      nowSeconds = 107,
    })
    assert.is_true(berryGrant.ok and berryGrant.credited)
    assert.are.equal(400, berryGrant.record.knownDelta.beri)
    assert.are.equal(550, berryGrant.profile.wallet.beriBalance)

    local reviveGrant = repair:reconcile_payment_delivery({
      repairId = "rep-revive-1",
      accountKey = "acct_perm_and_cum",
      entryId = "entry-pc-1",
      businessId = "revive_now",
      originalDeliveryId = "dlv_revive_1",
      units = 1,
      evidence = { kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID, deliveryId = "dlv_revive_1" },
      nowSeconds = 108,
    })
    assert.is_true(reviveGrant.ok and reviveGrant.credited)
    assert.are.equal(1, reviveGrant.record.knownDelta.reviveNow)
    assert.are.equal(1, reviveGrant.profile.reviveCounts.revive_now)

    -- 4. 可靠累计份数模式：对 diamond_100 依次观测 0, 1, 1, 2, 1, 2，增量应严格为 0, 100, 0, 100, 0, 0
    local seq = { 0, 1, 1, 2, 1, 2 }
    local expectedDeltas = { 0, 100, 0, 100, 0, 0 }
    local expectedTotal = 6800
    for idx, observed in ipairs(seq) do
      local cumRes = repair:reconcile_payment_delivery({
        repairId = "rep-cum-" .. tostring(idx),
        accountKey = "acct_perm_and_cum",
        entryId = "entry-pc-1",
        businessId = "diamond_100",
        evidence = {
          kind = repair_ledger.EVIDENCE_KINDS.MONOTONIC_CUMULATIVE_COUNT,
          observedCumulativeCount = observed,
          commodityVersion = "100001",
          sourceKey = "commodity_service:100001",
        },
        nowSeconds = 110 + idx,
      })
      expectedTotal = expectedTotal + expectedDeltas[idx]
      assert.is_true(cumRes.ok, "cum step " .. tostring(idx) .. ": " .. tostring(cumRes.reason))
      assert.are.equal(expectedDeltas[idx], cumRes.deltaDiamonds, "cum delta step " .. tostring(idx))
      assert.are.equal(expectedTotal, cumRes.diamondBalance, "cum balance step " .. tostring(idx))
    end
    local finalRead = store:read_account_profile({ accountKey = "acct_perm_and_cum", nowSeconds = 120 })
    assert.are.equal(2, finalRead.record.entitlements.creditedCounts.diamond_100)
  end)

  it("非钻石/永久权益撤销守卫、多原因独立冻结锁、终态台账防覆写、兼容既有撤销记录与裁定回写", function()
    local _, _, open_writer = build_test_harness()
    local store, ledger, repair = open_writer("writer-A")

    local acq = store:acquire_entry({
      accountKey = "acct_locks_rev",
      entryId = "entry-lr-1",
      ownerId = "owner-A",
      testAccountAlias = "m4_repair_unit",
    }, 100)
    assert.is_true(acq.ok)

    -- 预置 200 钻、300 万贝里、1 次立即复活
    assert.is_true(repair:reconcile_payment_delivery({
      repairId = "rep-lr-d1",
      accountKey = "acct_locks_rev",
      entryId = "entry-lr-1",
      businessId = "diamond_100",
      originalDeliveryId = "dlv_lr_d1",
      units = 2,
      evidence = { kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID, deliveryId = "dlv_lr_d1" },
      nowSeconds = 101,
    }).ok)
    assert.is_true(repair:reconcile_payment_delivery({
      repairId = "rep-lr-b1",
      accountKey = "acct_locks_rev",
      entryId = "entry-lr-1",
      businessId = "berry_200",
      originalDeliveryId = "dlv_lr_b1",
      units = 1,
      evidence = { kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID, deliveryId = "dlv_lr_b1" },
      nowSeconds = 102,
    }).ok)
    assert.is_true(repair:reconcile_payment_delivery({
      repairId = "rep-lr-r1",
      accountKey = "acct_locks_rev",
      entryId = "entry-lr-1",
      businessId = "revive_now",
      originalDeliveryId = "dlv_lr_r1",
      units = 1,
      evidence = { kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID, deliveryId = "dlv_lr_r1" },
      nowSeconds = 103,
    }).ok)

    -- 1. [B-4] 重复使用已终态的 repairId 必须被拒绝且不覆写原台账
    local dupTerminal = repair:reconcile_payment_delivery({
      repairId = "rep-lr-d1",
      accountKey = "acct_locks_rev",
      entryId = "entry-lr-1",
      businessId = "diamond_100",
      originalDeliveryId = "dlv_lr_d2",
      evidence = { kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID, deliveryId = "dlv_lr_d2" },
      nowSeconds = 104,
    })
    assert.is_false(dupTerminal.ok)
    assert.are.equal("repair_record_already_terminal", dupTerminal.reason)
    assert.are.equal("dlv_lr_d1", repair:get_record("rep-lr-d1").originalDeliveryId)

    -- 2. [B-4] 兼容 diamond_ledger:record_platform_revocation 预先写入的 recorded_no_guess_adjustment 记录
    local preRev = ledger:record_platform_revocation({
      accountKey = "acct_locks_rev",
      entryId = "entry-lr-1",
      revocationId = "plat-pre-rev-1",
      revokedUnits = 1,
      revokedDiamonds = 100,
      nowSeconds = 105,
    })
    assert.is_true(preRev.ok)

    local continueRev = repair:handle_revocation_or_adjustment({
      repairId = "rep-lr-continue-rev",
      revocationId = "plat-pre-rev-1",
      accountKey = "acct_locks_rev",
      entryId = "entry-lr-1",
      businessId = "diamond_100",
      revokedUnits = 1,
      revokedDiamonds = 100,
      platformResultVerified = true,
      disputed = false,
      nowSeconds = 106,
    })
    assert.is_true(continueRev.ok, tostring(continueRev.reason))
    assert.is_true(continueRev.debited)
    assert.are.equal(100, continueRev.diamondBalance)
    assert.are.equal(1, #continueRev.profile.entitlements.revocationRecords)
    assert.are.equal("revocation_debited", continueRev.profile.entitlements.revocationRecords[1].status)

    -- 3. [B-2] 非钻石商品（berry_200 未核实、永久皮肤撤销）一律挂起冻结
    local unverifiedBeriRev = repair:handle_revocation_or_adjustment({
      repairId = "rep-lr-beri-susp",
      revocationId = "rev-beri-1",
      accountKey = "acct_locks_rev",
      entryId = "entry-lr-1",
      businessId = "berry_200",
      revokedUnits = 1,
      platformResultVerified = false,
      nowSeconds = 107,
    })
    assert.is_true(unverifiedBeriRev.ok)
    assert.is_true(unverifiedBeriRev.suspended)
    assert.are.equal(200, unverifiedBeriRev.profile.wallet.beriBalance)
    assert.is_true(repair:is_account_frozen("acct_locks_rev"))

    -- 4. [B-3] 冻结期间：补偿与主档签到全部被拦截！
    local blockedComp = repair:grant_compensation({
      repairId = "rep-lr-comp-blocked",
      compensationId = "comp-blocked-1",
      accountKey = "acct_locks_rev",
      entryId = "entry-lr-1",
      diamonds = 50,
      reason = "冻结中尝试补偿",
      nowSeconds = 108,
    })
    assert.is_false(blockedComp.ok)
    assert.are.equal("account_transactions_frozen", blockedComp.reason)

    local blockedSignIn = repair:claim_sign_in_into_profile({
      accountKey = "acct_locks_rev",
      entryId = "entry-lr-1",
      opId = "signin-blocked-1",
      serverTimeSeconds = 1735660800 + 3600,
      nowSeconds = 109,
    })
    assert.is_false(blockedSignIn.ok)
    assert.are.equal("account_transactions_frozen", blockedSignIn.reason)

    -- 5. [B-4] full_debit 缺参/0 扣必须显式拒绝；合法裁定回写主档 revocationRecords
    local zeroFullDebit = repair:resolve_manual_ruling({
      repairId = "rep-lr-beri-susp",
      rulingId = "ruling-zero-bad",
      accountKey = "acct_locks_rev",
      entryId = "entry-lr-1",
      decision = "full_debit",
      decidedBy = "gm_1",
      reason = "测试缺参",
      nowSeconds = 110,
    })
    assert.is_false(zeroFullDebit.ok)
    assert.are.equal("debit_amount_required", zeroFullDebit.reason)

    local okBeriRuling = repair:resolve_manual_ruling({
      repairId = "rep-lr-beri-susp",
      rulingId = "ruling-beri-ok",
      accountKey = "acct_locks_rev",
      entryId = "entry-lr-1",
      decision = "full_debit",
      debitBeri = 200,
      decidedBy = "gm_1",
      reason = "核实后全额扣回 200 万贝里",
      nowSeconds = 111,
    })
    assert.is_true(okBeriRuling.ok, tostring(okBeriRuling.reason))
    assert.are.equal(0, okBeriRuling.profile.wallet.beriBalance)
    assert.is_false(repair:is_account_frozen("acct_locks_rev"))
    local revList = okBeriRuling.profile.entitlements.revocationRecords
    local matchedRev = revList[#revList]
    assert.are.equal("rev-beri-1", matchedRev.revocationId)
    assert.are.equal("manual_ruling_adjusted", matchedRev.status)
    assert.is_true(matchedRev.adjustmentApplied)
    assert.are.equal("ruling-beri-ok", matchedRev.rulingId)

    -- 确认死代码 unfreeze_account 已移除
    assert.is_nil(repair.unfreeze_account)

    -- 6. [B-3] 多原因冻结锁互相隔离：同时存在撤销锁与主档损坏锁时，解除任一锁绝不误解冻另一锁
    local permRev = repair:handle_revocation_or_adjustment({
      repairId = "rep-lr-perm-susp",
      revocationId = "rev-skin-perm-1",
      accountKey = "acct_locks_rev",
      entryId = "entry-lr-1",
      businessId = "skin_01",
      platformResultVerified = true,
      nowSeconds = 112,
    })
    assert.is_true(permRev.ok and permRev.suspended)
    repair:freeze_account_for_corruption("acct_locks_rev", "corrupt_lock_test", 113)
    assert.are.equal(2, #repair:get_freeze_locks("acct_locks_rev"))

    -- 先通过主档恢复 + 历史榜重建解除损坏锁：撤销锁仍生效，账号保持冻结
    local lockPort = m3_test_helpers.make_archive_port()
    local lockRankSync = history_rank_sync.new({ port = lockPort })
    local curSnap = store:read_account_profile({ accountKey = "acct_locks_rev", nowSeconds = 114 })
    local recLockRes = repair:recover_corrupted_profile_and_rebuild_ranks({
      repairId = "rep-lr-recover-keep-rev-lock",
      accountKey = "acct_locks_rev",
      entryId = "entry-lr-1",
      backupProfile = curSnap.record,
      historyRankSync = lockRankSync,
      nowSeconds = 115,
    })
    assert.is_true(recLockRes.ok and recLockRes.rankRebuildCompleted)
    assert.is_true(repair:is_account_frozen("acct_locks_rev"))
    assert.are.equal(1, #repair:get_freeze_locks("acct_locks_rev"))

    -- 再次加上损坏锁后裁定撤销：解除撤销锁后损坏锁仍在，绝不误解冻
    repair:freeze_account_for_corruption("acct_locks_rev", "corrupt_lock_test_2", 116)
    local rulingDuringCorrupt = repair:resolve_manual_ruling({
      repairId = "rep-lr-perm-susp",
      rulingId = "ruling-during-corrupt",
      accountKey = "acct_locks_rev",
      entryId = "entry-lr-1",
      decision = "waive",
      decidedBy = "gm_2",
      reason = "豁免永久权益撤销",
      nowSeconds = 117,
    })
    assert.is_true(rulingDuringCorrupt.ok)
    assert.is_true(repair:is_account_frozen("acct_locks_rev"))
    assert.are.equal(1, #repair:get_freeze_locks("acct_locks_rev"))
  end)

  it("全动作离线待办、底层真实损坏主档恢复、历史榜失败不结案、皮肤 paid 合并与 v3 activity 浮点整化防护", function()
    local backend, _, open_writer = build_test_harness()
    local store, _, repair = open_writer("writer-A")

    -- 1. [M-2] 离线账号同时登记支付补发、补偿与撤销待办（entryId=nil 绝不崩溃），上线后按序串行回放
    local offPay = repair:reconcile_payment_delivery({
      repairId = "rep-off-all-pay",
      accountKey = "acct_off_all",
      entryId = nil,
      businessId = "diamond_100",
      originalDeliveryId = "dlv_off_all_1",
      evidence = { kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID, deliveryId = "dlv_off_all_1" },
      nowSeconds = 10,
    })
    local offComp = repair:grant_compensation({
      repairId = "rep-off-all-comp",
      compensationId = "comp-off-all-1",
      accountKey = "acct_off_all",
      entryId = nil,
      diamonds = 50,
      reason = "离线登记一次性补偿",
      nowSeconds = 11,
    })
    local offRev = repair:handle_revocation_or_adjustment({
      repairId = "rep-off-all-rev",
      revocationId = "rev-off-all-1",
      accountKey = "acct_off_all",
      entryId = nil,
      businessId = "diamond_100",
      revokedUnits = 1,
      revokedDiamonds = 30,
      platformResultVerified = true,
      disputed = false,
      nowSeconds = 12,
    })
    assert.is_true(offPay.ok and offPay.deferred)
    assert.is_true(offComp.ok and offComp.deferred)
    assert.is_true(offRev.ok and offRev.deferred)
    assert.are.equal(3, #repair:list_offline_todos("acct_off_all"))

    local acqOff = store:acquire_entry({
      accountKey = "acct_off_all",
      entryId = "entry-off-all-1",
      ownerId = "owner-A",
      testAccountAlias = "m4_repair_unit",
    }, 20)
    assert.is_true(acqOff.ok)
    local flushed = repair:flush_offline_todos("acct_off_all", "entry-off-all-1", 25)
    assert.is_true(flushed.ok)
    assert.are.equal(3, flushed.processedCount)
    assert.are.equal(0, #repair:list_offline_todos("acct_off_all"))
    local afterFlush = store:read_account_profile({ accountKey = "acct_off_all", nowSeconds = 26 })
    -- 100 (补发) + 50 (补偿) - 30 (撤销扣回) = 120 钻
    assert.are.equal(120, afterFlush.record.wallet.diamondBalance)

    -- 2. [B-10] + Standards #10：正式 v3 activity SE 浮点与 __count 回读不重置签到不双发，且无 activities/wallet 双份结构
    local day1Sec = 1735660800 + 3600
    local sign1 = repair:claim_sign_in_into_profile({
      accountKey = "acct_off_all",
      entryId = "entry-off-all-1",
      opId = "signin-float-1",
      serverTimeSeconds = day1Sec,
      nowSeconds = 30,
    })
    assert.is_true(sign1.ok and sign1.claimed)
    assert.are.equal(220, sign1.diamondBalance)
    assert.is_nil(sign1.profile.activities)
    assert.is_nil(sign1.profile.activity.wallet)
    assert.are.equal(1, sign1.profile.activity.signIn.claimedDays)
    assert.are.equal(100, sign1.profile.activity.grantedTotals.diamonds)

    -- 模拟 SE DataStore 回读将正式 v3 activity 内整数变成 Lua float、附加 __count 与字符串档位键
    local rawKey = acqOff.profile.storageKey
    local rawDoc = backend:peek_raw(DATASTORE_NAME, TEST_SCOPE, rawKey)
    rawDoc.activity.schemaVersion = rawDoc.activity.schemaVersion + 0.0
    rawDoc.activity.grantedTotals.diamonds = rawDoc.activity.grantedTotals.diamonds + 0.0
    rawDoc.activity.grantedTotals.beri = rawDoc.activity.grantedTotals.beri + 0.0
    rawDoc.activity.signIn.claimedDays = rawDoc.activity.signIn.claimedDays + 0.0
    rawDoc.activity.signIn.lastClaimDayIndex = rawDoc.activity.signIn.lastClaimDayIndex + 0.0
    rawDoc.activity.signIn.claimedHistory.__count = 1
    rawDoc.activity.invite.claimedThresholds = { ["1"] = true }
    backend:seed_raw(DATASTORE_NAME, TEST_SCOPE, rawKey, rawDoc)

    local sign2 = repair:claim_sign_in_into_profile({
      accountKey = "acct_off_all",
      entryId = "entry-off-all-1",
      opId = "signin-float-2-different-op",
      serverTimeSeconds = day1Sec + 120,
      nowSeconds = 35,
    })
    assert.is_true(sign2.ok)
    assert.is_false(sign2.claimed)
    assert.is_true(sign2.alreadyClaimed)
    assert.are.equal(0, sign2.grantedDiamonds)
    assert.are.equal(220, sign2.diamondBalance)
    assert.are.equal(1, sign2.claimedDays)
    assert.is_nil(sign2.profile.activities)
    assert.is_nil(sign2.profile.activity.wallet)
    assert.is_true(sign2.profile.activity.invite.claimedThresholds[1])

    -- 3. [B-10] verify_unknown_delivery_readback 依据 processedOps[opId] 精确区分本次新入账与旧渠道已入账
    -- 构造：交付已在旧 processedOps (diamond_100:dlv:...) 中入账，但当前未知提交失败未落新 opId
    local rawDoc2 = backend:peek_raw(DATASTORE_NAME, TEST_SCOPE, rawKey)
    rawDoc2.processedOps["diamond_100:dlv:legacy_batch"] = {
      opId = "diamond_100:dlv:legacy_batch",
      result = { appliedDeliveryIds = { "dlv_legacy_op_only" } },
    }
    backend:seed_raw(DATASTORE_NAME, TEST_SCOPE, rawKey, rawDoc2)
    backend:queue_update_fault(rawKey, { kind = "unknown_not_committed", message = "timeout" })
    backend:queue_update_fault(rawKey, { kind = "unknown_not_committed", message = "timeout" })
    local readbackOld = repair:reconcile_payment_delivery({
      repairId = "rep-old-op-readback",
      accountKey = "acct_off_all",
      entryId = "entry-off-all-1",
      businessId = "diamond_100",
      originalDeliveryId = "dlv_legacy_op_only",
      evidence = { kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID, deliveryId = "dlv_legacy_op_only" },
      nowSeconds = 40,
    })
    assert.is_true(readbackOld.ok)
    assert.is_false(readbackOld.credited)
    assert.is_true(readbackOld.alreadyCredited)

    -- 4. [M-4] + [B-5] 底层 DataStore 真实损坏记录的受控恢复 + 历史榜缺失不结案 + 皮肤 paid 合并 + 万贝里消费回放
    local acqCorrupt = store:acquire_entry({
      accountKey = "acct_real_corrupt",
      entryId = "entry-rc-1",
      ownerId = "owner-A",
      testAccountAlias = "m4_repair_unit",
    }, 100)
    assert.is_true(acqCorrupt.ok)
    local backup = profile_schema.clone_profile(acqCorrupt.profile)
    backup.wallet.diamondBalance = 300
    backup.wallet.beriBalance = 500
    backup.entitlements.skins.skin_01 = { paid = 6800, gold = false, refunded = false }
    backup.activity.permanentTasks.claimed.like = true
    backup.activity.grantedTotals.diamonds = 200
    backup.activity.signIn.claimedDays = 1
    backup.activity.signIn.lastClaimDayIndex = 20088
    backup.activity.signIn.lastClaimDayKey = "2024-12-31"
    backup.activity.signIn.claimedByDayKey["2024-12-31"] = true
    backup.activity.signIn.claimedHistory = {
      { dayIndex = 20088, dayKey = "2024-12-31", rewardDiamonds = 100 },
    }
    local corruptStorageKey = acqCorrupt.profile.storageKey

    -- 真实破坏底层 DataStore payload，使 profile_store 普通读/改直接报 invalid_profile
    backend:seed_raw(DATASTORE_NAME, TEST_SCOPE, corruptStorageKey, { schemaVersion = 3, activity = "BROKEN_PAYLOAD" })
    local brokenRead = store:read_account_profile({ accountKey = "acct_real_corrupt", nowSeconds = 105 })
    assert.is_false(brokenRead.ok)

    repair:freeze_account_for_corruption("acct_real_corrupt", "real_storage_corruption", 106)
    local rawHandle = backend:open_handle(DATASTORE_NAME, TEST_SCOPE, "raw-recovery")

    -- 4a. 未传 historyRankSync 时：主档恢复写入成功但绝不结案 PROFILE_RESTORED_AND_RANKS_REBUILT，且保持冻结
    local noRankRes = repair:recover_corrupted_profile_and_rebuild_ranks({
      repairId = "rep-rc-norank",
      accountKey = "acct_real_corrupt",
      entryId = "entry-rc-1",
      ownerId = "owner-A",
      rawStorage = rawHandle,
      storageKey = corruptStorageKey,
      backupProfile = backup,
      confirmedPostBackupSpends = {
        { spendId = "sp-beri-1", diamonds = 50, beri = 200, reason = "post_backup_mixed_spend" },
      },
      confirmedPermanentEntitlements = {
        skins = { skin_01 = { paid = 0, gold = true, refunded = false } },
      },
      nowSeconds = 108,
    })
    assert.is_false(noRankRes.ok)
    assert.is_true(noRankRes.profileRestored)
    assert.is_false(noRankRes.rankRebuildCompleted)
    assert.are.equal(repair_ledger.STATUS.PENDING_VERIFICATION, noRankRes.record.status)
    assert.is_true(repair:is_account_frozen("acct_real_corrupt"))

    -- 校验底层已恢复合法 v3 主档、保留 activity/historyRank、皮肤保留原 paid=6800 且合并 gold=true、万贝里消费已扣除
    local restoredRead = store:read_account_profile({ accountKey = "acct_real_corrupt", nowSeconds = 110 })
    assert.is_true(restoredRead.ok, tostring(restoredRead.reason))
    assert.are.equal(3, restoredRead.record.schemaVersion)
    assert.are.equal(250, restoredRead.record.wallet.diamondBalance)
    assert.are.equal(300, restoredRead.record.wallet.beriBalance)
    assert.are.equal(6800, restoredRead.record.entitlements.skins.skin_01.paid)
    assert.is_true(restoredRead.record.entitlements.skins.skin_01.gold)
    assert.is_nil(restoredRead.record.activity.wallet)
    assert.is_true(restoredRead.record.activity.permanentTasks.claimed.like)
    assert.are.equal(1, restoredRead.record.activity.signIn.claimedDays)
    assert.is_true(restoredRead.record.historyRank.revision <= restoredRead.record.revision)
    local restoredValid, restoredErr = profile_schema.validate_profile(restoredRead.record)
    assert.is_true(restoredValid, tostring(restoredErr))

    -- 4b. 传入会失败的 historyRankSync 同样停留在 PENDING_VERIFICATION，
    -- 且 apply_backup_baseline 保留并合并当前主档已有去重依据、v3 activity 进度与合法 historyRank
    local failingRankSync = {
      on_player_reenter = function()
        return { attempted = 3, succeeded = 2, failed = 1, hasPendingDirty = true }
      end,
    }
    local acqAfter = store:acquire_entry({
      accountKey = "acct_real_corrupt",
      entryId = "entry-rc-2",
      ownerId = "owner-A",
      testAccountAlias = "m4_repair_unit",
    }, 200)
    assert.is_true(acqAfter.ok)
    -- 在当前可读主档写入一条备份中尚不存在的去重依据 dlv_only_in_current 与后续已领活动记录（favorite + 第 2 天签到）
    assert.is_true(store:apply_account_mutation({
      accountKey = "acct_real_corrupt",
      entryId = "entry-rc-2",
      opId = "seed_current_ev",
      opType = "seed_current_ev",
      mutator = function(draft)
        draft.entitlements.creditedCounts.diamond_100 = 1
        draft.entitlements.deliveryEvidence.diamond_100 = {
          bySource = {},
          deliveries = { dlv_only_in_current = { deliveryId = "dlv_only_in_current", units = 1 } },
          versions = {},
        }
        draft.activity.permanentTasks.claimed.favorite = true
        draft.activity.signIn.claimedDays = 2
        draft.activity.signIn.lastClaimDayIndex = 20089
        draft.activity.signIn.lastClaimDayKey = "2025-01-01"
        draft.activity.signIn.claimedByDayKey["2025-01-01"] = true
        draft.activity.signIn.claimedHistory[2] = {
          dayIndex = 20089,
          dayKey = "2025-01-01",
          rewardDiamonds = 200,
        }
        draft.activity.grantedTotals.diamonds = 550
        return true, {}
      end,
    }, 202).ok)

    local highRevBackup = profile_schema.clone_profile(restoredRead.record)
    highRevBackup.revision = 25
    highRevBackup.historyRank = {
      revision = 25,
      dirtyBoards = { max_bounty = true },
      boardRevisions = { max_bounty = 25, net_kills = 20, total_bounty = 20 },
      syncedRevisions = { max_bounty = 20, net_kills = 20, total_bounty = 20 },
    }
    local failRankRes = repair:recover_corrupted_profile_and_rebuild_ranks({
      repairId = "rep-rc-failrank",
      accountKey = "acct_real_corrupt",
      entryId = "entry-rc-2",
      backupProfile = highRevBackup,
      historyRankSync = failingRankSync,
      nowSeconds = 205,
    })
    assert.is_false(failRankRes.ok)
    assert.is_false(failRankRes.rankRebuildCompleted)
    assert.are.equal(repair_ledger.STATUS.PENDING_VERIFICATION, failRankRes.record.status)
    assert.is_true(repair:is_account_frozen("acct_real_corrupt"))
    assert.is_not_nil(failRankRes.profile.entitlements.deliveryEvidence.diamond_100.deliveries.dlv_only_in_current)
    assert.are.equal(1, failRankRes.profile.entitlements.creditedCounts.diamond_100)
    -- 验证 v3 activity 单调合并：备份的 like 与当前档的 favorite/第 2 天签到全部保留且不含 wallet
    assert.is_nil(failRankRes.profile.activity.wallet)
    assert.is_true(failRankRes.profile.activity.permanentTasks.claimed.like)
    assert.is_true(failRankRes.profile.activity.permanentTasks.claimed.favorite)
    assert.are.equal(2, failRankRes.profile.activity.signIn.claimedDays)
    assert.are.equal(550, failRankRes.profile.activity.grantedTotals.diamonds)
    assert.is_true(failRankRes.profile.historyRank.revision <= failRankRes.profile.revision)
    local failRankValid, failRankErr = profile_schema.validate_profile(failRankRes.profile)
    assert.is_true(failRankValid, tostring(failRankErr))

    -- 4c. 三榜在宿主后台全部未配置时同样不得宣告重建完成或解除冻结。
    local unconfiguredRankSync = {
      on_player_reenter = function()
        return { attempted = 0, succeeded = 0, skipped = 3, unconfigured = 3, failed = 0, hasPendingDirty = false }
      end,
    }
    local unconfiguredRes = repair:recover_corrupted_profile_and_rebuild_ranks({
      repairId = "rep-rc-unconfigured",
      accountKey = "acct_real_corrupt",
      entryId = "entry-rc-2",
      backupProfile = highRevBackup,
      historyRankSync = unconfiguredRankSync,
      nowSeconds = 206,
    })
    assert.is_false(unconfiguredRes.ok)
    assert.is_false(unconfiguredRes.rankRebuildCompleted)
    assert.are.equal(repair_ledger.STATUS.PENDING_VERIFICATION, unconfiguredRes.record.status)
    assert.is_true(repair:is_account_frozen("acct_real_corrupt"))

    -- 5. [M-2] 离线登记 manual_ruling 与 profile_recovery 待办并在上线后串行回放完成
    local acqOff2 = store:acquire_entry({
      accountKey = "acct_off_ruling_rec",
      entryId = "entry-orr-1",
      ownerId = "owner-A",
      testAccountAlias = "m4_repair_unit",
    }, 300)
    assert.is_true(acqOff2.ok)
    local suspForOff = repair:handle_revocation_or_adjustment({
      repairId = "rep-orr-susp",
      revocationId = "rev-orr-1",
      accountKey = "acct_off_ruling_rec",
      entryId = "entry-orr-1",
      businessId = "diamond_100",
      revokedDiamonds = 100,
      platformResultVerified = false,
      nowSeconds = 301,
    })
    assert.is_true(suspForOff.ok and suspForOff.suspended)
    assert.is_true(store:release_entry({
      accountKey = "acct_off_ruling_rec",
      entryId = "entry-orr-1",
      requestId = "rel-orr-1",
    }, 302).ok)

    local offRuling = repair:resolve_manual_ruling({
      repairId = "rep-orr-susp",
      rulingId = "ruling-orr-off",
      accountKey = "acct_off_ruling_rec",
      entryId = nil,
      decision = "waive",
      decidedBy = "gm_off",
      reason = "离线登记豁免裁定",
      nowSeconds = 305,
    })
    assert.is_true(offRuling.ok and offRuling.deferred)

    local orrPort = m3_test_helpers.make_archive_port()
    local orrRankSync = history_rank_sync.new({ port = orrPort })
    local offRec = repair:recover_corrupted_profile_and_rebuild_ranks({
      repairId = "rep-orr-rec-off",
      accountKey = "acct_off_ruling_rec",
      entryId = nil,
      backupProfile = acqOff2.profile,
      historyRankSync = orrRankSync,
      nowSeconds = 306,
    })
    assert.is_true(offRec.ok and offRec.deferred)
    assert.are.equal(2, #repair:list_offline_todos("acct_off_ruling_rec"))

    local acqBack = store:acquire_entry({
      accountKey = "acct_off_ruling_rec",
      entryId = "entry-orr-2",
      ownerId = "owner-A",
      testAccountAlias = "m4_repair_unit",
    }, 310)
    assert.is_true(acqBack.ok)
    local flushOrr = repair:flush_offline_todos("acct_off_ruling_rec", "entry-orr-2", 315)
    assert.is_true(flushOrr.ok)
    assert.are.equal(2, flushOrr.processedCount)
    assert.are.equal(0, #repair:list_offline_todos("acct_off_ruling_rec"))
    assert.is_false(repair:is_account_frozen("acct_off_ruling_rec"))
    assert.are.equal(repair_ledger.STATUS.CLOSED, repair:get_record("rep-orr-susp").status)
    assert.are.equal(repair_ledger.STATUS.CLOSED, repair:get_record("rep-orr-rec-off").status)
  end)
end)
