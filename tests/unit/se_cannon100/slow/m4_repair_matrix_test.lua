-- M4-A2 300 钻石 720 组补发重放离线矩阵：
-- 起始态：第 1 笔 100 钻（dlv_diamond_100_1）已由 writer-old 落盘并交棒 writer-A，当前余额 100 钻；
-- 5 动作（auto_recover / manual_audit / late_notify / day1_sign_in / stale_old_server_write）× 120 排列 × 6 中断点 = 720 组。
-- 终态恒等式：每组余额精确 300 钻石、第 2 笔三路对称抢先各 240 组、旧服晚写 1080 次全拒、换修复单号重放修订号不变。
local catalog = require("common.core.catalog")
local repair_ledger = require("common.domain.repair_ledger")
local profile_schema = require("server.rules.profile_schema")
local profile_store = require("server.rules.profile_store")
local diamond_ledger = require("server.rules.diamond_ledger")
local asset_repair = require("server.rules.asset_repair")
local datastore_fixture = require("tests.support.datastore_fixture")
local m3_test_helpers = require("tests.support.m3_test_helpers")

local DATASTORE_NAME = "se_cannon100_m4_repair_matrix"
local TEST_SCOPE = "m4_repair_matrix_scope"
local ACCOUNT_KEY = "acct_m4_matrix_300"
local DELIVERY_1 = "dlv_diamond_100_1"
local DELIVERY_2 = "dlv_diamond_100_2"
local SERVER_DAY1_SECONDS = 1735660800 + 3600
local LEASE_TTL_SECONDS = 60

local ACTIONS = {
  "auto_recover",
  "manual_audit",
  "late_notify",
  "day1_sign_in",
  "stale_old_server_write",
}

local SHARED_ENV_CATALOG = catalog.build_environment_catalog("studio_test", {
  diamond_100 = { commodityId = 100001 },
})
local DIAMOND_ITEM = catalog.find_by_business_id(SHARED_ENV_CATALOG, "diamond_100")

local ISOLATION = {
  mapId = "m4_repair_matrix_map",
  environment = "studio_test",
  dataStoreName = DATASTORE_NAME,
  testScope = TEST_SCOPE,
  testAccountAlias = "m4_repair_matrix",
}

local function is_lease_rejection(reason)
  return reason == profile_schema.CANCEL_REASON.LEASE_LOST
    or reason == profile_schema.CANCEL_REASON.EPOCH_MISMATCH
    or reason == profile_schema.CANCEL_REASON.LEASE_EXPIRED
    or reason == profile_schema.CANCEL_REASON.LEASE_RENEW_FAILED
end

local function find_first_write_step(perm)
  for idx = 1, #perm do
    if perm[idx] ~= "stale_old_server_write" then
      return idx
    end
  end
  error("permutation must contain at least one mutating action")
end

local function count_backend_recovery_calls(calls, storageKey)
  local unknownAfterCommit = 0
  local uncachedReadbacks = 0
  for index = 1, #calls do
    local call = calls[index]
    if call.storageKey == storageKey then
      if call.op == "update" and call.outcome == "unknown_after_commit" then
        unknownAfterCommit = unknownAfterCommit + 1
      elseif call.op == "get" and call.useCache == false and call.withKeyInfo == true then
        uncachedReadbacks = uncachedReadbacks + 1
      end
    end
  end
  return unknownAfterCommit, uncachedReadbacks
end

local function open_writer(backend, writerTag)
  local store = profile_store.new({
    storage = backend:open_handle(DATASTORE_NAME, TEST_SCOPE, writerTag),
    isolation = ISOLATION,
    leaseTtlSeconds = LEASE_TTL_SECONDS,
  })
  local ledger = diamond_ledger.new({
    envCatalog = SHARED_ENV_CATALOG,
    profileStore = store,
    defaultBasis = diamond_ledger.DELIVERY_BASIS.UNIQUE_DELIVERY_ID,
  })
  local repair = asset_repair.new({
    envCatalog = SHARED_ENV_CATALOG,
    profileStore = store,
    environment = "studio_test",
  })
  return {
    store = store,
    ledger = ledger,
    repair = repair,
  }
end

local function execute_action(action, ctx, phaseTag, stepNowSeconds)
  local activeWriter = ctx.activeWriter
  local entryId = ctx.activeEntryId
  local caseKey = ctx.caseKey

  if action == "auto_recover" then
    local res = activeWriter.repair:reconcile_payment_delivery({
      repairId = "rep-auto-" .. phaseTag .. "-" .. caseKey,
      accountKey = ACCOUNT_KEY,
      entryId = entryId,
      businessId = "diamond_100",
      originalDeliveryId = DELIVERY_2,
      units = 1,
      sourceChannel = repair_ledger.SOURCE_CHANNELS.AUTO_RECOVER,
      evidence = {
        kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID,
        deliveryId = DELIVERY_2,
      },
      deferIfOffline = false,
      nowSeconds = stepNowSeconds,
    })
    assert.is_true(res.ok, caseKey .. " auto_recover 失败: " .. tostring(res.reason))
    if res.credited and ctx.winningChannel == nil then
      ctx.winningChannel = "auto_recover"
    end
    return
  end

  if action == "manual_audit" then
    -- 中断前后显式更换不同 repairId，验证仅共用 originalDeliveryId 仍绝不双发。
    local res = activeWriter.repair:reconcile_payment_delivery({
      repairId = "rep-manual-" .. phaseTag .. "-" .. caseKey,
      accountKey = ACCOUNT_KEY,
      entryId = entryId,
      businessId = "diamond_100",
      originalDeliveryId = DELIVERY_2,
      units = 1,
      sourceChannel = repair_ledger.SOURCE_CHANNELS.MANUAL_AUDIT,
      evidence = {
        kind = repair_ledger.EVIDENCE_KINDS.TRUSTED_MANUAL_CREDENTIAL,
        deliveryId = DELIVERY_2,
        ticketId = "ticket-" .. phaseTag .. "-" .. caseKey,
      },
      deferIfOffline = false,
      nowSeconds = stepNowSeconds,
    })
    assert.is_true(res.ok, caseKey .. " manual_audit 失败: " .. tostring(res.reason))
    if res.credited and ctx.winningChannel == nil then
      ctx.winningChannel = "manual_audit"
    end
    return
  end

  if action == "late_notify" then
    -- 迟到通知直接经生产 diamond_ledger:reconcile 重查，实证与 asset_repair 共用主档 deliveryEvidence 真源。
    local latest = activeWriter.store:read_account_profile({
      accountKey = ACCOUNT_KEY,
      nowSeconds = stepNowSeconds,
    })
    assert.is_true(latest.ok, caseKey .. " late_notify 读档失败")
    local res = activeWriter.ledger:reconcile({
      store = activeWriter.store,
      accountKey = ACCOUNT_KEY,
      entryId = entryId,
      profile = latest.record,
      item = DIAMOND_ITEM,
      platformQuery = {
        deliveryBasis = diamond_ledger.DELIVERY_BASIS.UNIQUE_DELIVERY_ID,
        deliveryId = DELIVERY_2,
        units = 1,
      },
      nowSeconds = stepNowSeconds,
    })
    assert.is_true(res.ok, caseKey .. " late_notify reconcile 失败: " .. tostring(res.error or res.grantOutcome))
    if res.mutated and res.deltaDiamonds == 100 and ctx.winningChannel == nil then
      ctx.winningChannel = "late_notify"
    end
    return
  end

  if action == "day1_sign_in" then
    local res = activeWriter.repair:claim_sign_in_into_profile({
      accountKey = ACCOUNT_KEY,
      entryId = entryId,
      opId = "signin-" .. phaseTag .. "-" .. caseKey,
      serverTimeSeconds = SERVER_DAY1_SECONDS,
      nowSeconds = stepNowSeconds,
    })
    assert.is_true(res.ok, caseKey .. " day1_sign_in 失败: " .. tostring(res.reason))
    return
  end

  if action == "stale_old_server_write" then
    -- 使用独立毒丸 deliveryId 发起旧服晚写：若租约守卫失守会立即把余额写破 300 钻。
    local staleWriter = ctx.staleWriter
    local staleEntryId = ctx.staleEntryId
    local beforeRaw = ctx.backend:peek_raw(DATASTORE_NAME, TEST_SCOPE, ctx.storageKey)
    local staleRes = staleWriter.repair:reconcile_payment_delivery({
      repairId = "rep-stale-" .. phaseTag .. "-" .. caseKey,
      accountKey = ACCOUNT_KEY,
      entryId = staleEntryId,
      businessId = "diamond_100",
      originalDeliveryId = "dlv_stale_poison_" .. phaseTag,
      units = 1,
      sourceChannel = repair_ledger.SOURCE_CHANNELS.AUTO_RECOVER,
      evidence = {
        kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID,
        deliveryId = "dlv_stale_poison_" .. phaseTag,
      },
      deferIfOffline = false,
      nowSeconds = stepNowSeconds,
    })
    assert.is_false(staleRes.ok, caseKey .. " 旧服晚写必须被拒")
    assert.is_true(
      is_lease_rejection(staleRes.reason),
      caseKey .. " 旧服晚写拒绝原因异常: " .. tostring(staleRes.reason)
    )
    local afterRaw = ctx.backend:peek_raw(DATASTORE_NAME, TEST_SCOPE, ctx.storageKey)
    assert.are.same(beforeRaw, afterRaw, caseKey .. " 旧服晚写不得改变底层存储")
    ctx.staleRejections = ctx.staleRejections + 1
    return
  end

  error("unknown action: " .. tostring(action))
end

local function run_single_case(permIndex, perm, cutPoint)
  local caseKey = string.format("p%03d_c%d", permIndex, cutPoint)
  local backend = datastore_fixture.new({ initialTimeMs = 1000000 })

  -- 种子阶段：writer-old (epoch=1) 建档并写入第 1 笔 100 钻，保留过期租约句柄以便中断前演练旧服晚写。
  local writerOld = open_writer(backend, "writer-old")
  local acqOld = writerOld.store:acquire_entry({
    accountKey = ACCOUNT_KEY,
    entryId = "entry-old",
    ownerId = "owner-old",
    testAccountAlias = "m4_repair_matrix",
  }, 100)
  assert.is_true(acqOld.ok, caseKey .. " writer-old 建档失败")
  local storageKey = acqOld.profile.storageKey

  local seedCredit = writerOld.repair:reconcile_payment_delivery({
    repairId = "rep-seed-1-" .. caseKey,
    accountKey = ACCOUNT_KEY,
    entryId = "entry-old",
    businessId = "diamond_100",
    originalDeliveryId = DELIVERY_1,
    units = 1,
    sourceChannel = repair_ledger.SOURCE_CHANNELS.AUTO_RECOVER,
    evidence = {
      kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID,
      deliveryId = DELIVERY_1,
    },
    deferIfOffline = false,
    nowSeconds = 105,
  })
  assert.is_true(seedCredit.ok and seedCredit.diamondBalance == 100, caseKey .. " 种子 100 钻失败")

  -- writer-A (epoch=2) 在旧租约到期后接管，此时余额 100 钻，writer-old 已失权。
  local writerA = open_writer(backend, "writer-A")
  local acqA = writerA.store:acquire_entry({
    accountKey = ACCOUNT_KEY,
    entryId = "entry-A",
    ownerId = "owner-A",
    testAccountAlias = "m4_repair_matrix",
  }, 200)
  assert.is_true(acqA.ok and acqA.profile.wallet.diamondBalance == 100, caseKey .. " writer-A 接管失败")

  local ctx = {
    caseKey = caseKey,
    backend = backend,
    storageKey = storageKey,
    activeWriter = writerA,
    activeEntryId = "entry-A",
    staleWriter = writerOld,
    staleEntryId = "entry-old",
    winningChannel = nil,
    staleRejections = 0,
  }

  local firstWriteIdx = find_first_write_step(perm)
  local injectInPhase1 = cutPoint == 2
  local injectInPhase2 = cutPoint == 0

  -- 阶段 1：在中断点 cutPoint 之前执行排列前 cutPoint 个动作。
  -- cutPoint == 2 时，在首个必然产生落盘写入的动作步（firstWriteIdx <= 2）前注入过时缓存与 unknown_after_commit。
  for idx = 1, cutPoint do
    if injectInPhase1 and idx == firstWriteIdx then
      local staleSnapshot = backend:peek_raw(DATASTORE_NAME, TEST_SCOPE, storageKey)
      backend:set_stale_cache(DATASTORE_NAME, TEST_SCOPE, storageKey, staleSnapshot)
      backend:queue_update_fault(storageKey, { kind = "unknown_after_commit", message = "phase1_write_timeout" })
    end
    execute_action(perm[idx], ctx, "A", 205 + idx)
  end

  if cutPoint == 4 then
    local staleSnapshot = backend:peek_raw(DATASTORE_NAME, TEST_SCOPE, storageKey)
    backend:set_stale_cache(DATASTORE_NAME, TEST_SCOPE, storageKey, staleSnapshot)
  end

  -- 中断点：模拟突然中断，writer-A 租约过期并保留旧句柄作为新的失权旧服，writer-B (epoch=3) 接管。
  local writerB = open_writer(backend, "writer-B")
  local acqB = writerB.store:acquire_entry({
    accountKey = ACCOUNT_KEY,
    entryId = "entry-B",
    ownerId = "owner-B",
    testAccountAlias = "m4_repair_matrix",
  }, 400)
  assert.is_true(acqB.ok, caseKey .. " writer-B 接管失败")

  ctx.activeWriter = writerB
  ctx.activeEntryId = "entry-B"
  ctx.staleWriter = writerA
  ctx.staleEntryId = "entry-A"

  -- 阶段 2：新服 writer-B 完整重放全部 5 个动作；cutPoint == 0 时在首个必然落盘步注入过时缓存与 unknown_after_commit。
  for idx = 1, #perm do
    if injectInPhase2 and idx == firstWriteIdx then
      local staleSnapshot = backend:peek_raw(DATASTORE_NAME, TEST_SCOPE, storageKey)
      backend:set_stale_cache(DATASTORE_NAME, TEST_SCOPE, storageKey, staleSnapshot)
      backend:queue_update_fault(storageKey, { kind = "unknown_after_commit", message = "phase2_write_timeout" })
    end
    execute_action(perm[idx], ctx, "B", 405 + idx)
  end

  local unknownTriggered, uncachedReads = count_backend_recovery_calls(backend.calls, storageKey)
  if injectInPhase1 or injectInPhase2 then
    assert.are.equal(1, unknownTriggered, caseKey .. " unknown_after_commit 必须真实触发且不被 noop 吞噬")
    assert.is_true(uncachedReads >= 1, caseKey .. " 写后丢回包后必须发生无缓存回读")
  else
    assert.are.equal(0, unknownTriggered, caseKey .. " 未注入组不应触发 unknown_after_commit")
  end

  -- 终态无缓存回读与精确 300 钻石核验。
  local finalRead = writerB.store:read_account_profile({
    accountKey = ACCOUNT_KEY,
    nowSeconds = 420,
  })
  assert.is_true(finalRead.ok and type(finalRead.record) == "table", caseKey .. " 终态回读失败")
  local finalProfile = finalRead.record
  local okValid, validErr = profile_schema.validate_profile(finalProfile)
  assert.is_true(okValid, caseKey .. " 终态主档非法: " .. tostring(validErr))
  assert.are.equal(300, finalProfile.wallet.diamondBalance, caseKey .. " 终态余额必须精确为 300 钻石")
  assert.are.equal(2, finalProfile.entitlements.creditedCounts.diamond_100, caseKey .. " diamond_100 累计应为 2")

  local deliveries = finalProfile.entitlements.deliveryEvidence.diamond_100.deliveries
  assert.is_not_nil(deliveries[DELIVERY_1], caseKey .. " 缺少第 1 笔交付依据")
  assert.is_not_nil(deliveries[DELIVERY_2], caseKey .. " 缺少第 2 笔交付依据")
  assert.is_nil(deliveries["dlv_stale_poison_A"], caseKey .. " 不得出现旧服 A 毒丸交付")
  assert.is_nil(deliveries["dlv_stale_poison_B"], caseKey .. " 不得出现旧服 B 毒丸交付")
  assert.is_nil(finalProfile.activities, caseKey .. " 不得残留旧临时字段 activities")
  assert.is_table(finalProfile.activity, caseKey .. " 必须写入正式 v3 activity 字段")
  assert.is_nil(finalProfile.activity.wallet, caseKey .. " v3 activity 不得含双份 wallet")
  assert.are.equal(1, finalProfile.activity.signIn.claimedDays, caseKey .. " 首日签到天数必须为 1")
  assert.are.equal(100, finalProfile.activity.grantedTotals.diamonds, caseKey .. " 首日签到累计发放应为 100 钻")

  -- 额外再换全新 repairId 重放人工核对一次，验证余额仍为 300 且修订号零增长。
  local extraManual = writerB.repair:reconcile_payment_delivery({
    repairId = "rep-manual-verify-" .. caseKey,
    accountKey = ACCOUNT_KEY,
    entryId = "entry-B",
    businessId = "diamond_100",
    originalDeliveryId = DELIVERY_2,
    units = 1,
    sourceChannel = repair_ledger.SOURCE_CHANNELS.MANUAL_AUDIT,
    evidence = {
      kind = repair_ledger.EVIDENCE_KINDS.TRUSTED_MANUAL_CREDENTIAL,
      deliveryId = DELIVERY_2,
      ticketId = "verify-" .. caseKey,
    },
    deferIfOffline = false,
    nowSeconds = 425,
  })
  assert.is_true(extraManual.ok)
  assert.is_true(extraManual.alreadyCredited)
  assert.are.equal(300, extraManual.diamondBalance)
  assert.are.equal(finalProfile.revision, extraManual.profileRevision)

  return {
    winningChannel = ctx.winningChannel,
    staleRejections = ctx.staleRejections,
    unknownAfterCommitTriggered = unknownTriggered,
    unknownAfterCommitAction = (injectInPhase1 or injectInPhase2) and perm[firstWriteIdx] or nil,
  }
end

describe("M4-A2 300 钻石 720 组补发重放离线矩阵", function()
  it("5 动作 120 种排列 × 6 处中断点合计 720 组全绿，每组终值精确为 300 钻石且写后丢回包真实触发 240 次", function()
    local permutations = m3_test_helpers.generate_permutations(ACTIONS)
    assert.are.equal(120, #permutations)

    local totalCases = 0
    local byCutPoint = { [0] = 0, [1] = 0, [2] = 0, [3] = 0, [4] = 0, [5] = 0 }
    local byWinningChannel = {
      auto_recover = 0,
      manual_audit = 0,
      late_notify = 0,
    }
    local unknownByAction = {
      auto_recover = 0,
      manual_audit = 0,
      late_notify = 0,
      day1_sign_in = 0,
    }
    local totalStaleRejections = 0
    local unknownAfterCommitTriggered = 0

    for permIndex = 1, #permutations do
      local perm = permutations[permIndex]
      for cutPoint = 0, 5 do
        local outcome = run_single_case(permIndex, perm, cutPoint)
        totalCases = totalCases + 1
        byCutPoint[cutPoint] = byCutPoint[cutPoint] + 1
        assert.is_not_nil(outcome.winningChannel, "必须由三路之一完成第 2 笔入账")
        byWinningChannel[outcome.winningChannel] = byWinningChannel[outcome.winningChannel] + 1
        totalStaleRejections = totalStaleRejections + outcome.staleRejections
        unknownAfterCommitTriggered = unknownAfterCommitTriggered + outcome.unknownAfterCommitTriggered
        if outcome.unknownAfterCommitAction ~= nil then
          unknownByAction[outcome.unknownAfterCommitAction] = unknownByAction[outcome.unknownAfterCommitAction] + 1
        end
      end
    end

    assert.are.equal(720, totalCases)
    for cutPoint = 0, 5 do
      assert.are.equal(120, byCutPoint[cutPoint], "中断点 k=" .. tostring(cutPoint) .. " 应有 120 组")
    end
    assert.are.same({
      auto_recover = 240,
      manual_audit = 240,
      late_notify = 240,
    }, byWinningChannel)
    assert.are.equal(1080, totalStaleRejections)
    assert.are.equal(240, unknownAfterCommitTriggered)
    assert.are.same({
      auto_recover = 60,
      manual_audit = 60,
      late_notify = 60,
      day1_sign_in = 60,
    }, unknownByAction)
  end)
end)
