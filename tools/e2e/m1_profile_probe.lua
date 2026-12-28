-- M1-B1 主档隔离实机探针：仅 Studio 服务端经 editor-cli 临时注入执行。
-- 使用专用 DataStore、专用作用域与每次运行唯一的测试键；键已存在时拒绝覆盖，不接触普通账号或固定存档。
local profile_schema = require("server.rules.profile_schema")
local growth_ledger = require("server.rules.growth_ledger")
local datastore_bridge = require("server.host.datastore_bridge")
local entitlement_ledger = require("server.rules.entitlement_ledger")
local catalog = require("common.core.catalog")
local protocol = require("common.protocol.protocol")

local PROBE_DATASTORE_NAME = "se_cannon100_m1_b1_probe"
local PROBE_TEST_SCOPE = "m1_b1_probe"
local PROBE_MAP_ID = "m1_b1_probe_map"
local PROBE_ENVIRONMENT = "studio_test"

local okRun, runService = pcall(function()
  return game:GetService("RunService")
end)
if not okRun or not runService
  or type(runService.IsStudio) ~= "function"
  or runService:IsStudio() ~= true
  or type(runService.IsServer) ~= "function"
  or runService:IsServer() ~= true then
  local line = "M1_PROFILE_PROBE ok=false err=studio_server_only"
  print(line)
  return line
end

local okMain, main = pcall(require, "server.main")
if not okMain or type(main) ~= "table" then
  local line = "M1_PROFILE_PROBE ok=false err=main_unavailable"
  print(line)
  return line
end
-- 同一局重复注入只读取现有回执，不创建第二个探针或第二个测试键。
if type(main.m1ProfileProbe) == "table" and type(main.m1ProfileProbe.read) == "function" then
  local okRead, existingReceipt = pcall(main.m1ProfileProbe.read)
  if okRead and type(existingReceipt) == "string"
    and existingReceipt:find("M1_PROFILE_PROBE", 1, true) ~= nil then
    print(existingReceipt)
    return existingReceipt
  end
end

local okTask, taskService = pcall(function()
  return game:GetService("Task")
end)
if not okTask or not taskService or type(taskService.Spawn) ~= "function" then
  local line = "M1_PROFILE_PROBE ok=false err=task_service_unavailable"
  print(line)
  return line
end

local function check_write(result, operation, replay)
  assert(result.ok and result.idempotentReplay == replay, string.format(
    "%s失败 status=%s reason=%s detail=%s error=%s replay=%s", operation, tostring(result.status),
    tostring(result.reason), tostring(result.detail), tostring(result.error), tostring(result.idempotentReplay)))
end

local function run_probe(runId)
  assert(PROBE_DATASTORE_NAME ~= profile_schema.DEFAULT_DATASTORE_NAME, "探针不得使用普通主档集合")
  assert(PROBE_TEST_SCOPE ~= profile_schema.DEFAULT_TEST_SCOPE, "探针不得使用默认测试作用域")

  local accountKey = "probe_" .. runId
  local testAccountAlias = "probe_alias_" .. runId
  local storageKey = profile_schema.build_storage_key(accountKey, "player")
  assert(storageKey ~= profile_schema.DEFAULT_TEST_ACCOUNT_ALIAS, "探针键不得等于固定测试账号")
  assert(#storageKey <= profile_schema.MAX_DATASTORE_IDENTIFIER_LENGTH, "探针键超过存储长度上限")

  local isolation = profile_schema.build_isolation_metadata({
    mapId = PROBE_MAP_ID,
    environment = PROBE_ENVIRONMENT,
    dataStoreName = PROBE_DATASTORE_NAME,
    testScope = PROBE_TEST_SCOPE,
    testAccountAlias = testAccountAlias,
  })

  local handle1, openErr1 = datastore_bridge.open_se_datastore_handle(PROBE_DATASTORE_NAME, PROBE_TEST_SCOPE)
  assert(handle1 ~= nil, "隔离 DataStore 不可用: " .. tostring(openErr1))
  local existing = handle1.get(storageKey, { UseCache = false, WithKeyInfo = true })
  assert(existing == nil, "唯一探针键已存在，拒绝覆盖")

  local legacyV1 = {
    schemaVersion = 1,
    revision = 8,
    accountKey = accountKey,
    actorKind = "player",
    storageKey = storageKey,
    isolation = isolation,
    lease = {
      ownerId = nil,
      epoch = 3,
      expiresAtSeconds = 0,
      acquiredAtSeconds = 10,
      renewedAtSeconds = 10,
      releasedAtSeconds = 20,
    },
    testProgress = 7,
    processedOps = {
      ["legacy:island:1"] = {
        opId = "legacy:island:1",
        opType = "test_progress",
        appliedAtRevision = 7,
        appliedAtSeconds = 15,
        result = { testProgress = 7 },
      },
    },
    wallet = { diamondBalance = 275.0 },
    entitlements = {
      autoAimOwned = true,
      autoAimEnabled = false,
      creditedCounts = {
        auto_aim = 1.0,
        diamond_100 = 2.0,
        ["diamond_100:10002"] = 2.0,
      },
      deliveryEvidence = {
        auto_aim = { source = "m0_fixture", owned = true },
        diamond_100 = { source = "m0_fixture", deliveries = { "legacy-dlv-1", "legacy-dlv-2" } },
      },
      pendingVerifications = { __count = 0 },
      revocationRecords = { __count = 0 },
      pendingReconcile = false,
    },
    legacyNote = "keep_unknown_v1_field",
  }
  handle1.update(storageKey, function(current)
    assert(current == nil, "探针写入前发现已有键，拒绝覆盖")
    return legacyV1
  end)

  local function run_first_pass()
    local bridge1 = datastore_bridge.new({
      storage = handle1,
      mapId = PROBE_MAP_ID,
      environment = PROBE_ENVIRONMENT,
      dataStoreName = PROBE_DATASTORE_NAME,
      testScope = PROBE_TEST_SCOPE,
      testAccountAlias = testAccountAlias,
      leaseTtlSeconds = 30,
    })
    local now1 = bridge1:_now()
    local entry1 = "probe-entry-1-" .. runId
    local owner1 = game:GenerateGUID()
    local acquired = bridge1.store:acquire_entry({
      accountKey = accountKey,
      actorKind = "player",
      entryId = entry1,
      ownerId = owner1,
      testAccountAlias = testAccountAlias,
    }, now1)
    assert(acquired.ok == true, "旧档读入失败 " .. tostring(acquired.reason))
    assert(acquired.createdNew == false, "旧档不得被当成新档")
    assert(acquired.profile.schemaVersion == profile_schema.SCHEMA_VERSION, "旧档未升级到当前格式")
    assert(acquired.profile.testProgress == 7, "旧测试进度丢失")
    assert(acquired.profile.wallet.diamondBalance == 275, "旧钻石余额丢失")
    assert(acquired.profile.entitlements.autoAimOwned == true, "旧永久自瞄丢失")
    assert(acquired.profile.entitlements.autoAimEnabled == false, "旧自瞄开关被改写")
    assert(acquired.profile.legacyNote == "keep_unknown_v1_field", "旧档未知字段丢失")
    assert(acquired.profile.processedOps["legacy:island:1"] ~= nil, "旧操作回执丢失")
    assert(acquired.profile.entitlements.creditedCounts.diamond_100 == 2, "旧商品累计份数丢失")

    local beforeLine = string.format(
      "M1_PROFILE_BEFORE schema=%s revision=%s progress=%d diamond=%d beri=%d level=%d xpQuarters=%d ammo=%d",
      tostring(legacyV1.schemaVersion),
      tostring(legacyV1.revision),
      acquired.profile.testProgress,
      acquired.profile.wallet.diamondBalance,
      acquired.profile.wallet.beriBalance,
      acquired.profile.growth.level,
      acquired.profile.growth.xpQuarters,
      acquired.profile.equipment.ammoId
    )

    local ledger1 = growth_ledger.new({ profileStore = bridge1.store })
    local firstRefresh = ledger1:credit_reward({
      accountKey = accountKey,
      entryId = entry1,
      eventType = "island_refresh",
      businessId = runId .. ":refresh:1",
      xpQuarters = 100,
      beri = 300,
      metadata = { source = "isolated_probe" },
    }, bridge1:_now())
    check_write(firstRefresh, "第一次刷新入账", false)
    local secondRefresh = ledger1:credit_reward({
      accountKey = accountKey,
      entryId = entry1,
      eventType = "island_refresh",
      businessId = runId .. ":refresh:2",
      xpQuarters = 100,
      beri = 300,
    }, bridge1:_now())
    check_write(secondRefresh, "第二次刷新入账", false)
    local replayRefresh = ledger1:credit_reward({
      accountKey = accountKey,
      entryId = entry1,
      eventType = "island_refresh",
      businessId = runId .. ":refresh:1",
      xpQuarters = 100,
      beri = 300,
    }, bridge1:_now())
    check_write(replayRefresh, "同编号重放", true)
    local purchase = ledger1:purchase({
      accountKey = accountKey,
      entryId = entry1,
      businessId = runId .. ":purchase:ammo2",
      itemId = 2,
    }, bridge1:_now())
    check_write(purchase, "购买实心弹", false)
    local equip = ledger1:equip_ammo({
      accountKey = accountKey,
      entryId = entry1,
      businessId = runId .. ":equip:ammo2",
      ammoId = 2,
    }, bridge1:_now())
    check_write(equip, "换装实心弹", false)

    local released = bridge1.store:release_entry({
      accountKey = accountKey,
      entryId = entry1,
    }, bridge1:_now())
    assert(released.ok == true and released.released == true, "探针离场释放失败")
    return {
      beforeLine = beforeLine,
      firstMutated = firstRefresh.mutated,
      secondMutated = secondRefresh.mutated,
      replayIdempotent = replayRefresh.idempotentReplay,
      purchaseMutated = purchase.mutated,
      equipMutated = equip.mutated,
    }
  end

  -- 第一轮桥、账本、租约与存储句柄随函数返回全部丢弃；用全新句柄和 store 再次读档。
  local firstPass = run_first_pass()

  local handle2, openErr2 = datastore_bridge.open_se_datastore_handle(PROBE_DATASTORE_NAME, PROBE_TEST_SCOPE)
  assert(handle2 ~= nil, "隔离 DataStore 新句柄不可用: " .. tostring(openErr2))
  local stored = assert(handle2.get(storageKey, { UseCache = false }))
  local rawShape = string.format("M1_PROFILE_RAW skills=%s history=%s owned=%s levelType=%s",
    tostring(stored.growth.skills.__count), tostring(stored.deathHistory.__count),
    tostring(stored.equipment.owned.__count), math.type(stored.growth.level))
  local bridge2 = datastore_bridge.new({
    storage = handle2,
    mapId = PROBE_MAP_ID,
    environment = PROBE_ENVIRONMENT,
    dataStoreName = PROBE_DATASTORE_NAME,
    testScope = PROBE_TEST_SCOPE,
    testAccountAlias = testAccountAlias,
    leaseTtlSeconds = 30,
  })
  local entry2 = "probe-entry-2-" .. runId
  local owner2 = game:GenerateGUID()
  local reloaded = bridge2.store:acquire_entry({
    accountKey = accountKey,
    actorKind = "player",
    entryId = entry2,
    ownerId = owner2,
    testAccountAlias = testAccountAlias,
  }, bridge2:_now())
  assert(reloaded.ok == true, "清空进程状态后读回失败: " .. tostring(reloaded.reason))
  assert(reloaded.createdNew == false, "跨次读回错误创建新档")
  local finalProfile = reloaded.profile
  assert(finalProfile.schemaVersion == profile_schema.SCHEMA_VERSION, "读回版本不符")
  assert(finalProfile.testProgress == 7, "读回旧测试进度不符")
  assert(finalProfile.wallet.diamondBalance == 275, "读回旧钻石余额不符")
  assert(finalProfile.wallet.beriBalance == 500, "读回万贝里余额不符")
  assert(finalProfile.growth.level == 1 and finalProfile.growth.xpQuarters == 200, "读回成长不符")
  assert(finalProfile.equipment.ammoId == 2, "读回已装弹种不符")
  assert(finalProfile.entitlements.autoAimOwned == true and finalProfile.entitlements.autoAimEnabled == false, "读回自瞄权益不符")
  assert(finalProfile.entitlements.creditedCounts.diamond_100 == 2, "读回商品累计份数不符")
  assert(finalProfile.legacyNote == "keep_unknown_v1_field", "读回未知字段丢失")
  assert(next(finalProfile.entitlements.pendingVerifications) == nil
    and next(finalProfile.entitlements.revocationRecords) == nil, "空权益序列仍含旧长度标记")
  local shop = entitlement_ledger.new({
    profileStore = bridge2.store,
    envCatalog = catalog.build_environment_catalog(PROBE_ENVIRONMENT),
  }):build_account_shop_state({ accountKey = accountKey, entryId = entry2, runtimeGoods = {} })
  assert(protocol.validate_shop_state_sync(shop), "重进后商店快照未通过协议校验")
  local counts = {}
  for _, item in ipairs(shop.items) do counts[item.businessId] = item.creditedCount end
  assert(counts.auto_aim == 1 and counts.diamond_100 == 2 and shop.diamondBalance == 275, "商店权益或余额不符")
  local owned = {}
  for index = 1, #finalProfile.equipment.owned do
    owned[index] = tostring(finalProfile.equipment.owned[index])
  end

  local released2 = bridge2.store:release_entry({
    accountKey = accountKey,
    entryId = entry2,
  }, bridge2:_now())
  assert(released2.ok == true, "第二次释放失败")

  local lines = {
    string.format(
      "M1_PROFILE_PROBE ok=true store=%s scope=%s key=%s run=%s injected=true",
      PROBE_DATASTORE_NAME,
      PROBE_TEST_SCOPE,
      storageKey,
      runId
    ),
    firstPass.beforeLine,
    rawShape,
    string.format("M1_PROFILE_SHOP valid=true autoAim=%d packs=%d diamond=%d",
      counts.auto_aim, counts.diamond_100, shop.diamondBalance),
    string.format(
      "M1_PROFILE_WRITE first=%s second=%s replay=%s purchase=%s equip=%s",
      tostring(firstPass.firstMutated),
      tostring(firstPass.secondMutated),
      tostring(firstPass.replayIdempotent),
      tostring(firstPass.purchaseMutated),
      tostring(firstPass.equipMutated)
    ),
    string.format(
      "M1_PROFILE_AFTER schema=%s revision=%s progress=%d diamond=%d beri=%d level=%d xpQuarters=%d ammo=%d owned=%s unknown=%s",
      tostring(finalProfile.schemaVersion),
      tostring(finalProfile.revision),
      finalProfile.testProgress,
      finalProfile.wallet.diamondBalance,
      finalProfile.wallet.beriBalance,
      finalProfile.growth.level,
      finalProfile.growth.xpQuarters,
      finalProfile.equipment.ammoId,
      table.concat(owned, ","),
      tostring(finalProfile.legacyNote)
    ),
  }
  return table.concat(lines, "\n")
end

local runId = string.lower(string.gsub(game:GenerateGUID(), "[^%w]", "")):sub(1, 24)
assert(#runId >= 8, "无法生成独立运行编号")
local scheduledLine = string.format(
  "M1_PROFILE_PROBE scheduled=true store=%s scope=%s key=%s run=%s",
  PROBE_DATASTORE_NAME,
  PROBE_TEST_SCOPE,
  profile_schema.build_storage_key("probe_" .. runId, "player"),
  runId
)
local receipt = scheduledLine
local holder = {
  _update = function(text)
    receipt = text
  end,
  read = function()
    return receipt
  end,
}
main.m1ProfileProbe = holder
print(scheduledLine)

taskService:Spawn(function()
  local ok, output = xpcall(function()
    return run_probe(runId)
  end, function(err)
    return tostring(err)
  end)
  if not ok then
    local failedLine = string.format(
      "M1_PROFILE_PROBE ok=false run=%s err=%s",
      runId,
      tostring(output):gsub("\n", " | ")
    )
    local failedReceipt = scheduledLine .. "\n" .. failedLine
    holder._update(failedReceipt)
    print(failedReceipt)
    return
  end
  local finalReceipt = scheduledLine .. "\n" .. output
  holder._update(finalReceipt)
  print(finalReceipt)
end)

return main.m1ProfileProbe.read()
