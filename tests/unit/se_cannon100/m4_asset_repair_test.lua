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
      assert.is_nil(verdict.dedupKey)
    end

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

    -- 更换不同修复单号，同一 (businessId, originalDeliveryId) 去重主键完全一致
    local key1 = repair_ledger.make_delivery_dedup_key("diamond_100", trustedAuto.originalDeliveryId)
    local key2 = repair_ledger.make_delivery_dedup_key("diamond_100", trustedManual.originalDeliveryId)
    assert.are.equal(key1, key2)
    assert.are.equal("diamond_100:dlv:dlv_diamond_100_2", key1)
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

  it("单账号试算在余额不足或争议撤销时拦截自动扣回并提示挂起，批量修复必须先单账号试算", function()
    local profile = {
      accountKey = "acct_preview_1",
      revision = 9,
      isolation = { environment = "production" },
      wallet = { diamondBalance = 40, beriBalance = 500 },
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

    -- 无平台结果时禁止自动扣回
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

    -- 批量修复未完成单账号试算时被拒绝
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

    -- 余额充足且具备平台确认结果且非争议：允许自动执行
    local okPreview = repair_ledger.preview_manual_adjustment(profile, {
      accountKey = "acct_preview_1",
      environment = "production",
      expectedRevision = 9,
      deltaDiamonds = -30,
      platformResultVerified = true,
      disputed = false,
      reason = "confirmed_platform_refund",
    })
    assert.is_true(okPreview.ok)
    assert.is_true(okPreview.canAutoApply)
    assert.is_false(okPreview.involvesSpentBalance)
    assert.are.equal("apply_adjustment", okPreview.recommendedAction)
    assert.are.equal(10, okPreview.projectedDiamondBalance)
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

local history_rank_schema = require("common.domain.history_rank_schema")
local history_rank_sync = require("server.rules.history_rank_sync")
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

  it("阵亡、击沉与成长错位按 ADR-0005 双档对读：一致结案、缺失收益标待核对", function()
    local _, _, open_writer = build_test_harness()
    local _, _, repair = open_writer("writer-A")

    local victimProfile = {
      accountKey = "acct_victim",
      revision = 10,
      deathHistory = {
        {
          deathId = "death-42",
          settlementMode = "normal",
          hitOrder = 100,
          spentReviveCount = 0,
          removedSkill = 28,
        },
      },
      reconciliation = {
        incomingKills = {},
        outgoingDeaths = {
          { deathId = "death-42", killerAccountKey = "acct_killer", hitOrder = 100, status = "confirmed" },
        },
      },
    }
    local killerProfile = {
      accountKey = "acct_killer",
      revision = 8,
      reconciliation = {
        incomingKills = {
          { deathId = "death-42", victimAccountKey = "acct_victim", hitOrder = 100, status = "credited", beri = 240 },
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
      nowSeconds = 300,
    })
    assert.is_true(okMatch.ok)
    assert.is_true(okMatch.consistent)
    assert.are.equal(1, okMatch.deathSettlementCount)
    assert.are.equal(repair_ledger.STATUS.CLOSED, okMatch.record.status)

    -- 击沉方缺少对应 incomingKills 时进入待核对并报告差额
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
  end)

  it("主档损坏暂停资产变化、从历史备份合成晚到收益/消费/永久权益并重建历史三榜（净击杀允许下降为负）", function()
    local _, _, open_writer = build_test_harness()
    local store, _, repair = open_writer("writer-A")

    -- 预置旧有序存储历史三榜：原净击杀 +8 (revision=3)，原最大赏格 2400 (revision=3)
    local nowRef = { seconds = 500 }
    local stores = m3_test_helpers.make_three_ordered_stores(nil, nowRef)
    stores.max_bounty.update("acct_corrupt_1", function()
      return 2400, { Metas = { revision = "3", boardId = "max_bounty", accountKey = "acct_corrupt_1" } }
    end)
    stores.net_kills.update("acct_corrupt_1", function()
      return 8, { Metas = { revision = "3", boardId = "net_kills", accountKey = "acct_corrupt_1" } }
    end)
    stores.total_bounty.update("acct_corrupt_1", function()
      return 3000, { Metas = { revision = "3", boardId = "total_bounty", accountKey = "acct_corrupt_1" } }
    end)
    local rankSync = history_rank_sync.new({ stores = stores })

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

    -- 核验历史三榜：net_kills 必须从 +8 下降为 -4，其余两榜升至新高，且无非整数写入
    local netVal, netMeta = stores.net_kills:peek("acct_corrupt_1")
    local maxVal = stores.max_bounty:peek("acct_corrupt_1")
    local totVal = stores.total_bounty:peek("acct_corrupt_1")
    assert.are.equal(-4, netVal)
    assert.is_true(tonumber(netMeta.revision) > 3)
    assert.are.equal(3600, maxVal)
    assert.are.equal(5200, totVal)
    assert.are.equal(0, stores.net_kills:non_integer_write_count())
    assert.are.equal(history_rank_schema.BOARD_IDS.NET_KILLS, "net_kills")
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

    -- 确定性台账列表导出且拷贝隔离
    local listed = repair:list_records()
    assert.is_true(#listed >= 5)
    assert.are.equal("rep-unk-not-committed-1", listed[1].repairId)
    listed[1].status = "tampered"
    assert.are.equal(repair_ledger.STATUS.PENDING_VERIFICATION, repair:get_record("rep-unk-not-committed-1").status)
  end)
end)
