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
