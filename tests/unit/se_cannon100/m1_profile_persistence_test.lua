local constants = require("common.m0.constants")
local profile_schema = require("server.rules.profile_schema")
local profile_store = require("server.rules.profile_store")
local growth_ledger = require("server.rules.growth_ledger")
local datastore_bridge = require("server.host.datastore_bridge")
local datastore_fixture = require("tests.support.datastore_fixture")

local function base_isolation(alias)
  return {
    mapId = "m1_profile_test_map",
    environment = "studio_test",
    dataStoreName = "se_cannon100_m1_profile_test",
    testScope = "m1_profile_scope",
    testAccountAlias = alias or "test_alpha",
  }
end

local function open_test_store(backend, writerTag, config)
  local cfg = type(config) == "table" and config or {}
  return profile_store.new({
    storage = backend:open_handle("se_cannon100_m1_profile_test", "m1_profile_scope", writerTag),
    isolation = base_isolation("test_alpha"),
    leaseTtlSeconds = cfg.leaseTtlSeconds or 60,
    leaseRenewIntervalSeconds = cfg.leaseRenewIntervalSeconds,
    leaseWaitRetrySeconds = cfg.leaseWaitRetrySeconds,
    maxConflictRetries = cfg.maxConflictRetries,
    shutdownWaitTimeoutSeconds = cfg.shutdownWaitTimeoutSeconds,
  })
end

local function acquire(store, accountKey, entryId, ownerId, nowSeconds)
  return store:acquire_entry({
    accountKey = accountKey,
    actorKind = constants.ACTOR_KINDS.PLAYER,
    entryId = entryId,
    ownerId = ownerId,
    testAccountAlias = "test_alpha",
  }, nowSeconds)
end

local function legacy_v1_profile(accountKey, isolation)
  return {
    schemaVersion = 1,
    revision = 8,
    accountKey = accountKey,
    actorKind = constants.ACTOR_KINDS.PLAYER,
    storageKey = accountKey,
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
    wallet = { diamondBalance = 275 },
    entitlements = {
      autoAimOwned = true,
      autoAimEnabled = false,
      creditedCounts = {
        auto_aim = 1,
        diamond_100 = 2,
        ["diamond_100:10002"] = 2,
      },
      deliveryEvidence = {
        auto_aim = { source = "m0_fixture", owned = true },
        diamond_100 = { source = "m0_fixture", deliveries = { "legacy-dlv-1", "legacy-dlv-2" } },
      },
      pendingVerifications = {},
      revocationRecords = {},
      pendingReconcile = false,
    },
    unknownLegacyPreference = {
      autoAimToggleLast = "off",
      nested = { keep = true },
    },
  }
end

describe("M1-B1 主档升级、成长账本与持久化", function()
  it("新档默认值对齐 1 级、0 经验、0 万贝里、默认霰弹与一次首选，session 只复制必要字段", function()
    local backend = datastore_fixture.new()
    local store = open_test_store(backend, "srv-default")
    local acquired = acquire(store, "u_new", "entry-default", "owner-default", 100)

    assert.is_true(acquired.ok)
    assert.is_true(acquired.createdNew)
    assert.are.equal(profile_schema.SCHEMA_VERSION, acquired.profile.schemaVersion)
    assert.are.same({ level = 1, xpQuarters = 0, skills = {}, choices = { 1, 10, 23 } }, acquired.profile.growth)
    assert.are.same({ diamondBalance = 0, beriBalance = 0 }, acquired.profile.wallet)
    assert.are.same({ owned = { 1, 6, 14, 20 }, ammoId = 1 }, acquired.profile.equipment)
    assert.are.same({ incomingKills = {}, outgoingDeaths = {} }, acquired.profile.reconciliation)
    assert.is_nil(acquired.profile.pendingDeath)

    assert.are.same({
      confirmedProgress = 0,
      growth = { level = 1, xpQuarters = 0, skills = {}, choices = { 1, 10, 23 } },
      wallet = { diamondBalance = 0, beriBalance = 0 },
      equipment = { owned = { 1, 6, 14, 20 }, ammoId = 1 },
      entitlements = {
        autoAimOwned = false,
        autoAimEnabled = false,
        diamondBalance = 0,
      },
      pendingDeath = nil,
    }, acquired.sessionProfileData)
    assert.is_nil(acquired.sessionProfileData.reconciliation)

    -- 乱序说明：M2 的 equipment.effective 属于结构内未知保留字段，session 只原样深拷贝。
    local withEffective = profile_schema.deep_copy(acquired.profile)
    withEffective.equipment.effective = { sailId = 6, armorId = 10, skinKey = "skin_01" }
    local session = profile_schema.to_session_profile_data(withEffective)
    assert.are.same({ sailId = 6, armorId = 10, skinKey = "skin_01" }, session.equipment.effective)
    session.equipment.effective.armorId = 11
    assert.are.equal(10, withEffective.equipment.effective.armorId)
  end)

  it("SE JSON 浮点整数 1.0 可校验，稀疏数组与空槽被拒绝", function()
    local backend = datastore_fixture.new()
    local store = open_test_store(backend, "srv-json")
    local profile = acquire(store, "u_json", "entry-json", "owner-json", 100).profile
    assert.is_true(profile_schema.validate_profile(profile))

    local floatIntegers = profile_schema.deep_copy(profile)
    floatIntegers.schemaVersion = 2.0
    floatIntegers.revision = 5.0
    floatIntegers.growth.level = 2.0
    floatIntegers.growth.xpQuarters = 37.0
    floatIntegers.growth.choices = { 1.0, 10.0, 23.0 }
    floatIntegers.wallet.beriBalance = 250.0
    floatIntegers.equipment.owned = { 1.0, 6.0, 14.0, 20.0 }
    floatIntegers.equipment.ammoId = 2.0
    assert.is_true(profile_schema.validate_profile(floatIntegers))

    local sparseChoices = profile_schema.deep_copy(profile)
    sparseChoices.growth.choices = { [1] = 1, [3] = 23 }
    local okChoices, choicesReason = profile_schema.validate_profile(sparseChoices)
    assert.is_false(okChoices)
    assert.are.equal(profile_schema.CANCEL_REASON.INVALID_PROFILE, choicesReason)

    local sparseHistory = profile_schema.deep_copy(profile)
    sparseHistory.deathHistory = { [1] = { deathId = "d1" }, [3] = { deathId = "d3" } }
    assert.is_false(profile_schema.validate_profile(sparseHistory))

    local keyedAsObject = profile_schema.deep_copy(profile)
    keyedAsObject.growth.choices = { first = 1, second = 10, third = 23 }
    assert.is_false(profile_schema.validate_profile(keyedAsObject))

    local holePending = profile_schema.deep_copy(profile)
    holePending.pendingDeath = {
      deathId = "d1",
      status = "pending",
      level = 1,
      xpQuarters = 0,
      skills = {},
      choices = { 1, 10, 23 },
      postDeathRewards = { [1] = { xpQuarters = 100 }, [3] = { xpQuarters = 100 } },
    }
    assert.is_false(profile_schema.validate_profile(holePending))
  end)

  it("写档前挡住本人快照无法传输的皮肤、阵亡编号和非整数进度", function()
    local store = open_test_store(datastore_fixture.new(), "wire")
    local data = acquire(store, "wire", "entry", "owner", 100).profile
    for _, invalid in ipairs({ 99, 1.5, "", false, {}, string.rep("s", 161) }) do
      data.equipment.skinKey = invalid
      assert.is_nil(profile_schema.upgrade_profile(data))
    end
    data.equipment.skinKey = "skin_10"
    data.testProgress = 7.5
    assert.is_nil(profile_schema.upgrade_profile(data))
    data.testProgress = 7.0
    data.pendingDeath = {
      deathId = string.rep("d", 160), status = "pending", level = 1, xpQuarters = 0,
      skills = {}, choices = { 1, 10, 23 },
    }
    assert.is_table(profile_schema.upgrade_profile(data))
    data.pendingDeath.deathId = data.pendingDeath.deathId .. "d"
    assert.is_nil(profile_schema.upgrade_profile(data))
    local result = growth_ledger.new({ profileStore = store }):record_pending_death({
      accountKey = "wire", entryId = "entry", deathId = data.pendingDeath.deathId,
    }, 101)
    assert.is_false(result.ok)
    assert.is_nil(store:get_active_lease("wire").profile.pendingDeath)
    assert.are.equal(1, store:get_active_lease("wire").profile.revision)
  end)

  it("缺少权益标记的旧档补默认值，格式异常的标记进入保护恢复", function()
    local legacy = legacy_v1_profile("wire", base_isolation())
    legacy.entitlements.autoAimEnabled = nil
    local restored = assert(profile_schema.upgrade_profile(legacy))
    assert.is_false(restored.entitlements.autoAimEnabled)
    legacy.entitlements.autoAimOwned = 1
    assert.is_nil(profile_schema.upgrade_profile(legacy))
    assert.are.equal(1, legacy.entitlements.autoAimOwned)
  end)

  it("恢复旧账本已追加的权益列表，拒绝断档和非整数份数，保留未知商品记录", function()
    local legacy = legacy_v1_profile("shop", base_isolation())
    local entitlements = legacy.entitlements
    entitlements.pendingVerifications = { { verificationId = "v1" }, __count = 0 }
    entitlements.revocationRecords = { { revocationId = "r1" }, __count = 0 }
    entitlements.creditedCounts.unknown = { __count = 0 }
    local restored = assert(profile_schema.upgrade_profile(legacy))
    assert.are.same({ { verificationId = "v1" } }, restored.entitlements.pendingVerifications)
    assert.are.same({ { revocationId = "r1" } }, restored.entitlements.revocationRecords)
    assert.are.same({ __count = 0 }, restored.entitlements.creditedCounts.unknown)
    assert.are.equal(0, entitlements.revocationRecords.__count)
    entitlements.revocationRecords[3] = { revocationId = "r3" }
    assert.is_nil(profile_schema.upgrade_profile(legacy))
    for _, key in ipairs({ "diamond_100", "diamond_100:10002", "auto_aim" }) do
      restored.entitlements.creditedCounts[key] = 1.5
      assert.is_false(profile_schema.validate_profile(restored))
      assert.is_nil(profile_schema.upgrade_profile(restored))
      restored.entitlements.creditedCounts[key] = 1
    end
  end)

  it("SE 读回非空数组带 __count，重进、追加和操作回执仍为稠密数组", function()
    local backend = datastore_fixture.new()
    local store = open_test_store(backend, "writer")
    local account = "u_count"
    local stored = acquire(store, account, "initial", "owner", 100).profile
    stored.growth.choices.__count = 3
    stored.equipment.owned.__count = 4
    stored.processedOps.earlier = { result = { owned = { 1, 6, 14, 20, __count = 4 } } }
    stored.extra = { __count = 1, name = "persist" }
    local draft = assert(profile_schema.upgrade_profile(stored))
    assert.are.same({ 1, 10, 23 }, draft.growth.choices)
    assert.are.same({ 1, 6, 14, 20 }, draft.processedOps.earlier.result.owned)
    assert.are.same(stored.extra, draft.extra)
    assert.are.equal(3, stored.growth.choices.__count)
    stored.growth.choices.__count = 4
    assert.is_nil(profile_schema.upgrade_profile(stored))
    stored.growth.choices.__count = 3
    backend:seed_raw("se_cannon100_m1_profile_test", "m1_profile_scope", account, stored)
    local nextStore = open_test_store(backend, "second")
    assert.is_true(acquire(nextStore, account, "again", "owner-2", 170).ok)
    local ledger = growth_ledger.new({ profileStore = nextStore })
    local selected = ledger:choose_skill({
      accountKey = account, entryId = "again", businessId = "select", choiceNumber = 1, skillId = 10,
    }, 171)
    assert.is_true(selected.ok)
    assert.are.same({ 10 }, selected.profile.growth.skills)
    assert.are.same({}, selected.profile.growth.choices)
  end)

  it("SE 读回空数组仅归一化已知序列，旧档兼容并保留带 __count=0 的未知对象", function()
    local backend = datastore_fixture.new()
    local account = "u_empty_sequences"
    local store = open_test_store(backend, "srv-empty-writer")
    local stored = acquire(store, account, "initial", "owner-empty", 100).profile
    stored.growth.skills = { __count = 0 }
    stored.growth.choices = { __count = 0 }
    stored.equipment.owned = { __count = 0 }
    stored.deathHistory = { __count = 0 }
    stored.reconciliation.incomingKills = { __count = 0 }
    stored.reconciliation.outgoingDeaths = { __count = 0 }
    stored.pendingDeath = {
      deathId = "death-empty-sequences",
      status = "pending",
      level = 1,
      xpQuarters = 0,
      skills = { __count = 0 },
      choices = { __count = 0 },
      growthSnapshot = {
        level = 1,
        xpQuarters = 0,
        skills = { __count = 0 },
        choices = { __count = 0 },
        metadata = { __count = 0, source = "growth_snapshot" },
      },
      postDeathRewards = { __count = 0 },
      metadata = { __count = 0 },
    }
    stored.extra = { __count = 0, name = "persist_zero_count" }
    stored.zeroCountMetadata = { __count = 0 }

    local draft = assert(profile_schema.upgrade_profile(stored))
    for _, field in ipairs({
      draft.growth.skills,
      draft.growth.choices,
      draft.equipment.owned,
      draft.deathHistory,
      draft.reconciliation.incomingKills,
      draft.reconciliation.outgoingDeaths,
      draft.pendingDeath.skills,
      draft.pendingDeath.choices,
      draft.pendingDeath.growthSnapshot.skills,
      draft.pendingDeath.growthSnapshot.choices,
      draft.pendingDeath.postDeathRewards,
    }) do
      assert.are.same({}, field)
    end
    assert.are.same({ __count = 0, name = "persist_zero_count" }, draft.extra)
    assert.are.same({ __count = 0 }, draft.zeroCountMetadata)
    assert.are.same({ __count = 0, source = "growth_snapshot" }, draft.pendingDeath.growthSnapshot.metadata)
    assert.are.same({ __count = 0 }, draft.pendingDeath.metadata)
    assert.are.same({ __count = 0 }, stored.growth.skills)

    local wrongLength = profile_schema.deep_copy(stored)
    wrongLength.growth.skills = { 10, __count = 0 }
    assert.is_nil(profile_schema.upgrade_profile(wrongLength))

    local sparse = profile_schema.deep_copy(stored)
    sparse.reconciliation.outgoingDeaths = {
      [1] = { deathId = "d1" },
      [3] = { deathId = "d3" },
      __count = 3,
    }
    assert.is_nil(profile_schema.upgrade_profile(sparse))

    local objectInSequence = profile_schema.deep_copy(stored)
    objectInSequence.deathHistory = { __count = 0, note = "not_an_array" }
    assert.is_nil(profile_schema.upgrade_profile(objectInSequence))

    backend:seed_raw("se_cannon100_m1_profile_test", "m1_profile_scope", account, stored)
    local readStore = open_test_store(backend, "srv-empty-reader")
    local acquired = acquire(readStore, account, "rejoin", "owner-empty-2", 170)
    assert.is_true(acquired.ok)
    assert.is_false(acquired.createdNew)
    assert.are.same({}, acquired.profile.growth.skills)
    assert.are.same({}, acquired.profile.pendingDeath.postDeathRewards)
    assert.are.same({ __count = 0, name = "persist_zero_count" }, acquired.profile.extra)
    assert.are.same({ __count = 0 }, acquired.profile.zeroCountMetadata)

    local legacy = legacy_v1_profile("u_legacy_empty", base_isolation("test_alpha"))
    legacy.growth = {
      level = 1,
      xpQuarters = 0,
      skills = { __count = 0 },
      choices = { __count = 0 },
    }
    legacy.equipment = { owned = { __count = 0 }, ammoId = 1 }
    legacy.deathHistory = { __count = 0 }
    legacy.reconciliation = {
      incomingKills = { __count = 0 },
      outgoingDeaths = { __count = 0 },
      metadata = { __count = 0 },
    }
    legacy.pendingDeath = {
      deathId = "legacy-empty-sequences",
      level = 1,
      xpQuarters = 0,
      skills = { __count = 0 },
      choices = { __count = 0 },
      postDeathRewards = { __count = 0 },
    }
    local upgradedLegacy = assert(profile_schema.upgrade_profile(legacy))
    assert.are.equal(2, upgradedLegacy.schemaVersion)
    assert.are.same({}, upgradedLegacy.growth.skills)
    assert.are.same({}, upgradedLegacy.equipment.owned)
    assert.are.same({}, upgradedLegacy.deathHistory)
    assert.are.same({}, upgradedLegacy.reconciliation.incomingKills)
    assert.are.same({}, upgradedLegacy.reconciliation.outgoingDeaths)
    assert.are.same({}, upgradedLegacy.pendingDeath.postDeathRewards)
    assert.are.same({ __count = 0 }, upgradedLegacy.reconciliation.metadata)
  end)

  it("M0 schemaVersion=1 旧档连续加载两次保持进度、钻石、永久自瞄开关、操作与商品累计份数并保留未知字段", function()
    local backend = datastore_fixture.new()
    local legacy = legacy_v1_profile("u_veteran", base_isolation("test_alpha"))
    backend:seed_raw("se_cannon100_m1_profile_test", "m1_profile_scope", "u_veteran", legacy)

    local pureOnce = assert(profile_schema.upgrade_profile(legacy))
    local pureTwice = assert(profile_schema.upgrade_profile(pureOnce))
    assert.are.equal(2, pureOnce.schemaVersion)
    assert.are.same(pureOnce.growth, pureTwice.growth)
    assert.are.same(pureOnce.entitlements, pureTwice.entitlements)
    assert.are.same(pureOnce.unknownLegacyPreference, pureTwice.unknownLegacyPreference)

    local store1 = open_test_store(backend, "srv-legacy-1")
    local first = acquire(store1, "u_veteran", "legacy-entry-1", "owner-legacy-1", 100)
    assert.is_true(first.ok)
    assert.is_false(first.createdNew)
    assert.is_false(first.takeover)
    assert.are.equal(4, first.epoch)
    assert.are.equal(2, first.profile.schemaVersion)
    assert.are.equal(7, first.profile.testProgress)
    assert.are.equal(275, first.profile.wallet.diamondBalance)
    assert.are.equal(0, first.profile.wallet.beriBalance)
    assert.is_true(first.profile.entitlements.autoAimOwned)
    assert.is_false(first.profile.entitlements.autoAimEnabled)
    assert.are.equal(2, first.profile.entitlements.creditedCounts.diamond_100)
    assert.are.equal(2, first.profile.entitlements.creditedCounts["diamond_100:10002"])
    assert.is_true(first.profile.entitlements.deliveryEvidence.diamond_100 ~= nil)
    assert.is_true(first.profile.processedOps["legacy:island:1"] ~= nil)
    assert.are.equal("off", first.profile.unknownLegacyPreference.autoAimToggleLast)
    assert.are.same({ level = 1, xpQuarters = 0, skills = {}, choices = { 1, 10, 23 } }, first.profile.growth)
    assert.are.same({ owned = { 1, 6, 14, 20 }, ammoId = 1 }, first.profile.equipment)

    assert.is_true(store1:release_entry({
      accountKey = "u_veteran",
      entryId = "legacy-entry-1",
    }, 110).ok)
    local store2 = open_test_store(backend, "srv-legacy-2")
    local second = acquire(store2, "u_veteran", "legacy-entry-2", "owner-legacy-2", 120)
    assert.is_true(second.ok)
    assert.is_false(second.createdNew)

    for _, field in ipairs({
      "testProgress",
      "processedOps",
      "wallet",
      "entitlements",
      "growth",
      "equipment",
      "deathHistory",
      "reconciliation",
      "unknownLegacyPreference",
    }) do
      assert.are.same(first.profile[field], second.profile[field], "连续加载字段不一致: " .. field)
    end

    local persisted = backend:peek_raw("se_cannon100_m1_profile_test", "m1_profile_scope", "u_veteran")
    assert.are.equal(2, persisted.schemaVersion)
    assert.are.equal("off", persisted.unknownLegacyPreference.autoAimToggleLast)
    assert.are.equal(2, persisted.entitlements.creditedCounts["diamond_100:10002"])
  end)

  it("同一出船两次不同刷新批次各入账一次，同编号重放返回原结果，消费后重放旧通知不回补", function()
    local backend = datastore_fixture.new()
    local store = open_test_store(backend, "srv-reward")
    local acquired = acquire(store, "u_reward", "ship-1", "owner-reward", 100)
    assert.is_true(acquired.ok)
    local ledger = growth_ledger.new({ profileStore = store })

    local first = ledger:credit_reward({
      accountKey = "u_reward",
      entryId = "ship-1",
      eventType = "island_refresh",
      businessId = "ship-1:refresh:1",
      xpQuarters = 100,
      beri = 300,
      metadata = { islandId = "island_2", batch = 1 },
    }, 105)
    assert.is_true(first.ok)
    assert.is_true(first.mutated)
    assert.is_false(first.idempotentReplay)
    assert.are.equal(100, first.profile.growth.xpQuarters)
    assert.are.equal(300, first.profile.wallet.beriBalance)
    assert.are.equal(0, first.profile.testProgress)
    assert.are.equal(300, first.opResult.beriAfter)

    local second = ledger:credit_reward({
      accountKey = "u_reward",
      entryId = "ship-1",
      eventType = "island_refresh",
      businessId = "ship-1:refresh:2",
      xpQuarters = 100,
      beri = 300,
      metadata = { islandId = "island_2", batch = 2 },
    }, 106)
    assert.is_true(second.ok)
    assert.is_true(second.mutated)
    assert.are.equal(200, second.profile.growth.xpQuarters)
    assert.are.equal(600, second.profile.wallet.beriBalance)

    local revisionBeforeReplay = second.profile.revision
    local replay = ledger:credit_reward({
      accountKey = "u_reward",
      entryId = "ship-1",
      eventType = "island_refresh",
      businessId = "ship-1:refresh:1",
      xpQuarters = 100,
      beri = 300,
    }, 107)
    assert.is_true(replay.ok)
    assert.is_true(replay.idempotentReplay)
    assert.is_false(replay.mutated)
    assert.are.equal(revisionBeforeReplay, replay.profile.revision)
    assert.are.same(first.opResult, replay.opResult)
    assert.are.equal("island_2", replay.opResult.metadata.islandId)
    assert.are.equal(200, replay.profile.growth.xpQuarters)
    assert.are.equal(600, replay.profile.wallet.beriBalance)

    local spent = ledger:spend_beri({
      accountKey = "u_reward",
      entryId = "ship-1",
      businessId = "shop:spend:1",
      amount = 250,
      reason = "test_purchase",
    }, 110)
    assert.is_true(spent.ok)
    assert.is_true(spent.mutated)
    assert.are.equal(350, spent.profile.wallet.beriBalance)

    local replayAfterSpend = ledger:credit_reward({
      accountKey = "u_reward",
      entryId = "ship-1",
      eventType = "island_refresh",
      businessId = "ship-1:refresh:1",
      xpQuarters = 100,
      beri = 300,
    }, 111)
    assert.is_true(replayAfterSpend.ok)
    assert.is_true(replayAfterSpend.idempotentReplay)
    assert.is_false(replayAfterSpend.mutated)
    assert.are.equal(350, replayAfterSpend.profile.wallet.beriBalance)
    assert.are.equal(200, replayAfterSpend.profile.growth.xpQuarters)
    -- 原回执仍保留当时到账后的 300，新余额未被旧通知回补。
    assert.are.equal(300, replayAfterSpend.opResult.beriAfter)

    -- 去重键包含事件类型：同一业务编号换事件类型属于不同事件。
    local otherEventType = ledger:credit_reward({
      accountKey = "u_reward",
      entryId = "ship-1",
      eventType = "bottle_pickup",
      businessId = "ship-1:refresh:1",
      xpQuarters = 25,
      beri = 50,
    }, 112)
    assert.is_true(otherEventType.ok)
    assert.is_true(otherEventType.mutated)
    assert.are.equal(225, otherEventType.profile.growth.xpQuarters)
    assert.are.equal(400, otherEventType.profile.wallet.beriBalance)
  end)

  it("M2 账本买弹、换弹、余额与回执同次提交，重复购买不扣款，余额不足整笔回滚并保留 equipment.effective", function()
    local backend = datastore_fixture.new()
    local store = open_test_store(backend, "srv-ammo")
    assert.is_true(acquire(store, "u_ammo", "entry-ammo", "owner-ammo", 100).ok)
    local ledger = growth_ledger.new({
      profileStore = store,
      is_cannon_ammo = require("common.m2.weapons").is_cannon_ammo,
    })
    local grant = ledger:credit_reward({
      accountKey = "u_ammo",
      entryId = "entry-ammo",
      eventType = "test_grant",
      businessId = "grant-500",
      beri = 500,
    }, 101)
    assert.is_true(grant.ok)
    assert.are.equal(500, grant.profile.wallet.beriBalance)

    local seeded = store:apply_account_mutation({
      accountKey = "u_ammo",
      entryId = "entry-ammo",
      opId = "seed-effective-equipment",
      opType = "seed_equipment_effective",
      mutator = function(draft)
        draft.equipment.effective = { sailId = 6, armorId = 10, skinKey = "skin_02" }
        return true, { seeded = true }
      end,
    }, 102)
    assert.is_true(seeded.ok)

    local buyAmmo2 = ledger:purchase({
      accountKey = "u_ammo",
      entryId = "entry-ammo",
      businessId = "buy-ammo-2-attempt-1",
      itemId = 2,
    }, 103)
    assert.is_true(buyAmmo2.ok)
    assert.is_true(buyAmmo2.mutated)
    assert.are.equal(400, buyAmmo2.profile.wallet.beriBalance)
    assert.are.same({ 1, 2, 6, 14, 20 }, buyAmmo2.profile.equipment.owned)
    assert.are.same({ sailId = 6, armorId = 10, skinKey = "skin_02" }, buyAmmo2.profile.equipment.effective)

    local replayBuy = ledger:purchase({
      accountKey = "u_ammo",
      entryId = "entry-ammo",
      businessId = "buy-ammo-2-attempt-1",
      itemId = 2,
    }, 104)
    assert.is_true(replayBuy.idempotentReplay)
    assert.are.equal(400, replayBuy.profile.wallet.beriBalance)

    local duplicateRequest = ledger:purchase({
      accountKey = "u_ammo",
      entryId = "entry-ammo",
      businessId = "buy-ammo-2-attempt-2",
      itemId = 2,
    }, 105)
    assert.is_true(duplicateRequest.ok)
    assert.is_true(duplicateRequest.duplicateNoop)
    assert.are.equal(2, duplicateRequest.opResult.itemId)
    assert.are.equal(0, duplicateRequest.opResult.costBeri)
    assert.are.equal(400, duplicateRequest.result.beriAfter)
    assert.is_false(duplicateRequest.mutated)
    assert.are.equal(400, duplicateRequest.profile.wallet.beriBalance)

    local buyAmmo3 = ledger:purchase({
      accountKey = "u_ammo",
      entryId = "entry-ammo",
      businessId = "buy-ammo-3",
      itemId = 3,
    }, 106)
    assert.is_true(buyAmmo3.ok)
    assert.are.equal(200, buyAmmo3.profile.wallet.beriBalance)
    assert.are.same({ 1, 2, 3, 6, 14, 20 }, buyAmmo3.profile.equipment.owned)

    local insufficient = ledger:purchase({
      accountKey = "u_ammo",
      entryId = "entry-ammo",
      businessId = "buy-ammo-4",
      itemId = 4,
    }, 107)
    assert.is_false(insufficient.ok)
    assert.are.equal("insufficient_beri", insufficient.reason)
    assert.are.equal(200, store:get_active_lease("u_ammo").profile.wallet.beriBalance)
    assert.are.same({ 1, 2, 3, 6, 14, 20 }, store:get_active_lease("u_ammo").profile.equipment.owned)
    assert.is_nil(store:get_active_lease("u_ammo").profile.processedOps["ammo_purchase:buy-ammo-4"])

    local equip2 = ledger:equip_ammo({
      accountKey = "u_ammo",
      entryId = "entry-ammo",
      businessId = "equip-ammo-2",
      ammoId = 2,
    }, 108)
    assert.is_true(equip2.ok)
    assert.are.equal(2, equip2.profile.equipment.ammoId)
    assert.are.same({ sailId = 6, armorId = 10, skinKey = "skin_02" }, equip2.profile.equipment.effective)

    local equipReplay = ledger:equip_ammo({
      accountKey = "u_ammo",
      entryId = "entry-ammo",
      businessId = "equip-ammo-2",
      ammoId = 2,
    }, 109)
    assert.is_true(equipReplay.idempotentReplay)

    local equipAgain = ledger:equip_ammo({
      accountKey = "u_ammo",
      entryId = "entry-ammo",
      businessId = "equip-ammo-2-again",
      ammoId = 2,
    }, 110)
    assert.is_true(equipAgain.ok)
    assert.is_true(equipAgain.duplicateNoop)
    assert.are.equal(2, equipAgain.opResult.ammoId)
    assert.are.equal(2, equipAgain.result.previousAmmoId)
    assert.are.equal(2, equipAgain.profile.equipment.ammoId)

    local notOwned = ledger:equip_ammo({
      accountKey = "u_ammo",
      entryId = "entry-ammo",
      businessId = "equip-ammo-4",
      ammoId = 4,
    }, 111)
    assert.is_false(notOwned.ok)
    assert.are.equal("ammo_not_owned", notOwned.reason)
    assert.are.equal(2, store:get_active_lease("u_ammo").profile.equipment.ammoId)

    local moreBeri = ledger:credit_reward({
      accountKey = "u_ammo",
      entryId = "entry-ammo",
      eventType = "test_grant",
      businessId = "grant-m2-ammo",
      beri = 1000,
    }, 112)
    assert.is_true(moreBeri.ok)
    for _, ammoId in ipairs({ 4, 5 }) do
      local bought = ledger:purchase({
        accountKey = "u_ammo",
        entryId = "entry-ammo",
        businessId = "buy-ammo-m2-" .. ammoId,
        itemId = ammoId,
      }, 113)
      assert.is_true(bought.ok)
      local equipped = ledger:equip_ammo({
        accountKey = "u_ammo",
        entryId = "entry-ammo",
        businessId = "equip-ammo-m2-" .. ammoId,
        ammoId = ammoId,
      }, 114)
      assert.is_true(equipped.ok)
      assert.are.equal(ammoId, equipped.profile.equipment.ammoId)
    end
  end)

  it("显式 M1 配置与旧快照统一只放行弹种 1、2，拒绝 3..5 与错包且无扣款不改档", function()
    local m1_weapons = require("common.m1.weapons")
    local m2_weapons = require("common.m2.weapons")
    local ship_stats = require("common.m1.ship_stats")
    for ammoId = 1, 5 do
      assert.are.equal(ammoId <= 2, m1_weapons.is_cannon_ammo(ammoId))
      assert.is_true(m2_weapons.is_cannon_ammo(ammoId))
      local shot, reason = m1_weapons.snapshot(ship_stats.resolve({ ammoId = ammoId }), "cannon", 10)
      if ammoId <= 2 then
        assert.is_not_nil(shot)
      else
        assert.is_nil(shot)
        assert.are.equal("invalid_ammo", reason)
      end
    end
    assert.is_false(m1_weapons.is_cannon_ammo("1"))
    assert.is_false(m1_weapons.is_cannon_ammo(nil))

    local backend = datastore_fixture.new()
    local store = open_test_store(backend, "srv-m1-ammo-scope")
    local account, entry = "u_m1_scope", "entry-m1-scope"
    assert.is_true(acquire(store, account, entry, "owner-m1-scope", 100).ok)
    local ledger = growth_ledger.new({ profileStore = store, is_cannon_ammo = m1_weapons.is_cannon_ammo })
    assert.is_true(ledger:credit_reward({
      accountKey = account, entryId = entry, eventType = "test_grant", businessId = "grant-m1-scope", beri = 5000,
    }, 101).ok)
    local seeded = store:apply_account_mutation({
      accountKey = account, entryId = entry, opId = "seed-legacy-ammo", opType = "seed_legacy_ammo",
      mutator = function(draft)
        draft.growth.level = 8
        draft.equipment.owned = { 1, 3, 5, 6, 14, 20 }
        return true
      end,
    }, 102)
    assert.is_true(seeded.ok)

    local function assertProfileUnchanged(beforeProfile, label)
      local current = store:get_active_lease(account).profile
      assert.are.same(beforeProfile, current, label)
      assert.is_true(profile_schema.validate_profile(current))
    end

    local beforeReject = store:get_active_lease(account).profile
    for _, ammoId in ipairs({ 3, 4, 5 }) do
      local rejectedBuy = ledger:purchase({
        accountKey = account, entryId = entry, businessId = "buy-locked-" .. ammoId, itemId = ammoId,
      }, 103)
      assert.is_false(rejectedBuy.ok)
      assert.are.equal("invalid_ammo", rejectedBuy.reason)
      local rejectedEquip = ledger:equip_ammo({
        accountKey = account, entryId = entry, businessId = "equip-locked-" .. ammoId, ammoId = ammoId,
      }, 104)
      assert.is_false(rejectedEquip.ok)
      assert.are.equal("invalid_ammo", rejectedEquip.reason)
      assertProfileUnchanged(beforeReject, "未开放弹种不得扣款或改档 " .. ammoId)
      assert.is_nil(store:get_active_lease(account).profile.processedOps["ammo_purchase:buy-locked-" .. ammoId])
      assert.is_nil(store:get_active_lease(account).profile.processedOps["ammo_equip:equip-locked-" .. ammoId])
    end

    for index, badAmmoId in ipairs({ "3", 1.5, 0, 6, {}, true }) do
      local badEquip = ledger:equip_ammo({
        accountKey = account, entryId = entry, businessId = "bad-equip-" .. index, ammoId = badAmmoId,
      }, 105)
      assert.is_false(badEquip.ok)
      assert.are.equal("invalid_ammo", badEquip.reason)
    end
    local badNilEquip = ledger:equip_ammo({
      accountKey = account, entryId = entry, businessId = "bad-equip-nil", ammoId = nil,
    }, 105)
    assert.is_false(badNilEquip.ok)
    assert.are.equal("invalid_ammo", badNilEquip.reason)
    for index, badItemId in ipairs({ "2", 2.5, 0, 99, {} }) do
      local badBuy = ledger:purchase({
        accountKey = account, entryId = entry, businessId = "bad-buy-" .. index, itemId = badItemId,
      }, 106)
      assert.is_false(badBuy.ok)
    end
    assertProfileUnchanged(beforeReject, "错包不得扣款或改档")

    local buy2 = {
      accountKey = account, entryId = entry, businessId = "m1-buy-2", itemId = 2,
    }
    local bought2 = ledger:purchase(buy2, 107)
    assert.is_true(bought2.ok)
    assert.are.equal(4900, bought2.profile.wallet.beriBalance)
    assert.are.same({ 1, 2, 3, 5, 6, 14, 20 }, bought2.profile.equipment.owned)
    local replayBuy2 = ledger:purchase(buy2, 108)
    assert.is_true(replayBuy2.idempotentReplay)
    assert.are.equal(4900, replayBuy2.profile.wallet.beriBalance)
    assert.are.same(bought2.profile.equipment.owned, replayBuy2.profile.equipment.owned)

    local equip2 = {
      accountKey = account, entryId = entry, businessId = "m1-equip-2", ammoId = 2,
    }
    assert.is_true(ledger:equip_ammo(equip2, 109).ok)
    assert.is_true(ledger:equip_ammo(equip2, 110).idempotentReplay)
    assert.are.equal(2, store:get_active_lease(account).profile.equipment.ammoId)

    local buyCannon = ledger:purchase({
      accountKey = account, entryId = entry, businessId = "m1-buy-cannon-15", itemId = 15,
    }, 111)
    assert.is_true(buyCannon.ok)
    assert.are.equal(4830, buyCannon.profile.wallet.beriBalance)
    assert.is_true(require("common.m2.equipment").is_owned(buyCannon.profile.equipment.owned, 15))
    assert.is_true(require("common.m2.equipment").is_owned(buyCannon.profile.equipment.owned, 3))
  end)

  it("冻结后未附命中顺序的收益只暂存一次，不能改写本次阵亡基数", function()
    local store = open_test_store(datastore_fixture.new(), "srv-death-order")
    assert.is_true(acquire(store, "u", "e", "owner", 100).ok)
    local ledger = growth_ledger.new({ profileStore = store })
    assert.is_true(ledger:record_pending_death({ accountKey = "u", entryId = "e", deathId = "d" }, 101).ok)
    local reward = {
      accountKey = "u", entryId = "e", eventType = "kill_reward", businessId = "peer",
      xpQuarters = 200, beri = 60,
    }
    local first = ledger:credit_reward(reward, 102)
    assert.is_true(first.opResult.deferredUntilRevival)
    local again = ledger:credit_reward(reward, 103)
    assert.is_true(again.idempotentReplay)
    assert.are.equal(1, #again.profile.pendingDeath.postDeathRewards)
    assert.are.equal(0, again.profile.wallet.beriBalance)
    assert.are.equal(0, again.profile.growth.xpQuarters)
  end)

  it("待处理阵亡冻结成长与倒计时，死后收益暂存，重进恢复完整快照并保留双档对账数据", function()
    local backend = datastore_fixture.new()
    local store1 = open_test_store(backend, "srv-death-1")
    assert.is_true(acquire(store1, "u_death", "ship-death-1", "owner-death-1", 100).ok)
    local ledger1 = growth_ledger.new({ profileStore = store1 })

    local seeded = store1:apply_account_mutation({
      accountKey = "u_death",
      entryId = "ship-death-1",
      opId = "seed-m2-growth-and-reconcile",
      opType = "seed_fixture",
      mutator = function(draft)
        draft.growth = {
          level = 2,
          xpQuarters = 300,
          skills = { 1 },
          choices = { 2, 6, 19 },
          m2TalentNote = "keep_growth_unknown",
        }
        draft.wallet.beriBalance = 40
        draft.reconciliation.incomingKills[1] = {
          deathId = "peer-death-0",
          status = "clue_pending",
          hitOrder = 3,
          xpQuarters = 200,
          beri = 600,
          unknownClueField = "keep_clue_unknown",
        }
        draft.reconciliation.outgoingDeaths[1] = {
          deathId = "outgoing-death-0",
          status = "reward_pending",
          hitOrder = 4,
          xpQuarters = 200,
          beri = 600,
        }
        return true, { seeded = true }
      end,
    }, 101)
    assert.is_true(seeded.ok)

    local frozen = ledger1:record_pending_death({
      accountKey = "u_death",
      entryId = "ship-death-1",
      deathId = "death-u_death-1",
      hitOrder = 10,
      reviveDelaySeconds = 20,
    }, 110)
    assert.is_true(frozen.ok)
    assert.is_true(frozen.mutated)
    local pending = frozen.profile.pendingDeath
    assert.are.equal("death-u_death-1", pending.deathId)
    assert.are.equal("pending", pending.status)
    assert.are.equal(10, pending.hitOrder)
    assert.are.equal(2, pending.level)
    assert.are.equal(300, pending.xpQuarters)
    assert.are.same({ 1 }, pending.skills)
    assert.are.same({ 2, 6, 19 }, pending.choices)
    assert.are.equal(110, pending.frozenAtSeconds)
    assert.are.equal(130, pending.reviveAtSeconds)
    assert.are.same({}, pending.postDeathRewards)
    assert.are.equal("keep_growth_unknown", pending.growthSnapshot.m2TalentNote)

    local deferred = ledger1:credit_reward({
      accountKey = "u_death",
      entryId = "ship-death-1",
      eventType = "kill_reward",
      businessId = "kill-in-flight-after-death",
      hitOrder = 11,
      xpQuarters = 200,
      beri = 600,
    }, 112)
    assert.is_true(deferred.ok)
    assert.is_true(deferred.opResult.deferredUntilRevival)
    assert.are.equal(300, deferred.profile.growth.xpQuarters)
    assert.are.equal(40, deferred.profile.wallet.beriBalance)
    assert.are.equal(1, #deferred.profile.pendingDeath.postDeathRewards)
    assert.are.equal("kill_reward", deferred.profile.pendingDeath.postDeathRewards[1].eventType)

    local deferredReplay = ledger1:credit_reward({
      accountKey = "u_death",
      entryId = "ship-death-1",
      eventType = "kill_reward",
      businessId = "kill-in-flight-after-death",
      hitOrder = 11,
      xpQuarters = 200,
      beri = 600,
    }, 113)
    assert.is_true(deferredReplay.idempotentReplay)
    assert.are.equal(1, #deferredReplay.profile.pendingDeath.postDeathRewards)

    assert.is_true(store1:release_entry({
      accountKey = "u_death",
      entryId = "ship-death-1",
    }, 120).ok)

    local store2 = open_test_store(backend, "srv-death-2")
    local rejoined = acquire(store2, "u_death", "ship-death-2", "owner-death-2", 140)
    assert.is_true(rejoined.ok)
    assert.is_false(rejoined.createdNew)
    assert.are.equal(2, rejoined.profile.growth.level)
    assert.are.equal(300, rejoined.profile.growth.xpQuarters)
    assert.are.equal(40, rejoined.profile.wallet.beriBalance)
    assert.are.equal("death-u_death-1", rejoined.profile.pendingDeath.deathId)
    assert.are.equal("keep_growth_unknown", rejoined.profile.pendingDeath.growthSnapshot.m2TalentNote)
    assert.are.equal(1, #rejoined.profile.pendingDeath.postDeathRewards)
    assert.are.equal(200, rejoined.profile.pendingDeath.postDeathRewards[1].xpQuarters)
    assert.are.equal(600, rejoined.profile.pendingDeath.postDeathRewards[1].beri)
    assert.are.equal("peer-death-0", rejoined.profile.reconciliation.incomingKills[1].deathId)
    assert.are.equal("keep_clue_unknown", rejoined.profile.reconciliation.incomingKills[1].unknownClueField)
    assert.are.equal("outgoing-death-0", rejoined.profile.reconciliation.outgoingDeaths[1].deathId)
    assert.are.same(rejoined.profile.pendingDeath, rejoined.sessionProfileData.pendingDeath)
    assert.is_true(profile_schema.validate_profile(rejoined.profile))

    local ledger2 = growth_ledger.new({ profileStore = store2 })
    local anotherDeath = ledger2:record_pending_death({
      accountKey = "u_death",
      entryId = "ship-death-2",
      deathId = "death-u_death-2",
      hitOrder = 20,
    }, 141)
    assert.is_false(anotherDeath.ok)
    assert.are.equal("pending_death_exists", anotherDeath.reason)
    assert.are.equal("death-u_death-1", store2:get_active_lease("u_death").profile.pendingDeath.deathId)

    local sameDeathDifferentRequest = ledger2:record_pending_death({
      accountKey = "u_death",
      entryId = "ship-death-2",
      businessId = "duplicate-freeze-notification",
      deathId = "death-u_death-1",
      hitOrder = 10,
    }, 142)
    assert.is_true(sameDeathDifferentRequest.ok)
    assert.is_true(sameDeathDifferentRequest.duplicateNoop)
    assert.is_false(sameDeathDifferentRequest.mutated)
    assert.are.equal(110, store2:get_active_lease("u_death").profile.pendingDeath.frozenAtSeconds)
  end)

  it("未知写回读、接管后旧持有者被拒、离场后迟到回调失效且续约失败在到期前停止新增写入", function()
    local backend = datastore_fixture.new()
    local store = open_test_store(backend, "srv-fault")
    assert.is_true(acquire(store, "u_fault", "entry-fault", "owner-fault", 100).ok)
    local ledger = growth_ledger.new({ profileStore = store })

    backend:queue_update_fault("u_fault", { kind = "unknown_after_commit", message = "timeout_after_commit" })
    local afterCommit = ledger:credit_reward({
      accountKey = "u_fault",
      entryId = "entry-fault",
      eventType = "island_refresh",
      businessId = "fault:committed",
      xpQuarters = 100,
      beri = 300,
    }, 105)
    assert.is_true(afterCommit.ok)
    assert.is_true(afterCommit.recoveredFromUnknown)
    assert.are.equal(300, afterCommit.profile.wallet.beriBalance)
    assert.are.equal(100, afterCommit.profile.growth.xpQuarters)

    backend:queue_update_fault("u_fault", { kind = "unknown_not_committed", message = "timeout_before_commit" })
    local afterRetry = ledger:credit_reward({
      accountKey = "u_fault",
      entryId = "entry-fault",
      eventType = "island_refresh",
      businessId = "fault:not-committed",
      xpQuarters = 100,
      beri = 100,
    }, 107)
    assert.is_true(afterRetry.ok)
    assert.is_true(afterRetry.retriedAfterReconcile)
    assert.are.equal(400, afterRetry.profile.wallet.beriBalance)
    assert.are.equal(200, afterRetry.profile.growth.xpQuarters)

    -- 续约结果未知时，即使未到原到期时刻也拒绝新增写入；后续续约成功才恢复。
    backend:queue_update_fault("u_fault", { kind = "unknown_not_committed", message = "renew_timeout" })
    backend:queue_get_fault("u_fault", { message = "renew_readback_timeout" })
    local failedRenew = store:renew_lease("u_fault", "entry-fault", 125)
    assert.is_false(failedRenew.ok)
    assert.are.equal(profile_schema.COMMIT_STATUS.UNKNOWN, failedRenew.status)
    local writeCallsBefore = #backend.calls
    local blockedWrite = ledger:credit_reward({
      accountKey = "u_fault",
      entryId = "entry-fault",
      eventType = "island_refresh",
      businessId = "fault:blocked-before-expiry",
      beri = 10,
    }, 126)
    assert.is_false(blockedWrite.ok)
    assert.are.equal(profile_schema.CANCEL_REASON.LEASE_RENEW_FAILED, blockedWrite.reason)
    assert.are.equal(writeCallsBefore, #backend.calls)
    assert.is_true(store:renew_lease("u_fault", "entry-fault", 130).ok)
    local resumedWrite = ledger:credit_reward({
      accountKey = "u_fault",
      entryId = "entry-fault",
      eventType = "island_refresh",
      businessId = "fault:resumed",
      beri = 10,
    }, 131)
    assert.is_true(resumedWrite.ok)
    assert.are.equal(410, resumedWrite.profile.wallet.beriBalance)

    -- 损坏写（稀疏成长候选数组）在转换函数内复验并整笔取消，不污染主档。
    local sparseWrite = store:apply_account_mutation({
      accountKey = "u_fault",
      entryId = "entry-fault",
      opId = "corrupt-sparse-array",
      opType = "corrupt_test",
      mutator = function(draft)
        draft.growth.choices = { [1] = 1, [3] = 23 }
        return true, { corrupted = true }
      end,
    }, 132)
    assert.is_false(sparseWrite.ok)
    assert.are.equal(profile_schema.CANCEL_REASON.INVALID_PROFILE, sparseWrite.reason)
    assert.are.same({ 1, 10, 23 }, store:get_active_lease("u_fault").profile.growth.choices)

    -- 双写入者：乙接管后甲迟到写入与释放均被取消。
    local storeA = open_test_store(backend, "srv-owner-a")
    local storeB = open_test_store(backend, "srv-owner-b")
    assert.is_true(acquire(storeA, "u_takeover", "entry-a", "owner-a", 100).ok)
    local takeover = acquire(storeB, "u_takeover", "entry-b", "owner-b", 200)
    assert.is_true(takeover.ok)
    assert.is_true(takeover.takeover)
    assert.are.equal(2, takeover.epoch)
    local ledgerB = growth_ledger.new({ profileStore = storeB })
    assert.is_true(ledgerB:credit_reward({
      accountKey = "u_takeover",
      entryId = "entry-b",
      eventType = "island_refresh",
      businessId = "b:refresh:1",
      beri = 50,
    }, 201).ok)
    local ledgerA = growth_ledger.new({ profileStore = storeA })
    local staleWrite = ledgerA:credit_reward({
      accountKey = "u_takeover",
      entryId = "entry-a",
      eventType = "island_refresh",
      businessId = "a:stale-write",
      beri = 999,
    }, 205)
    assert.is_false(staleWrite.ok)
    assert.are.equal(profile_schema.CANCEL_REASON.LEASE_LOST, staleWrite.reason)
    local staleRelease = storeA:release_entry({
      accountKey = "u_takeover",
      entryId = "entry-a",
    }, 206)
    assert.is_false(staleRelease.ok)
    assert.are.equal(profile_schema.CANCEL_REASON.LEASE_LOST, staleRelease.reason)
    local persistedTakeover = backend:peek_raw("se_cannon100_m1_profile_test", "m1_profile_scope", "u_takeover")
    assert.are.equal("owner-b", persistedTakeover.lease.ownerId)
    assert.are.equal(2, persistedTakeover.lease.epoch)
    assert.are.equal(50, persistedTakeover.wallet.beriBalance)

    -- 离场后队列里迟到的回调即便执行也无法再写旧入场，异步守卫同时失效。
    assert.is_true(acquire(store, "u_late", "entry-late-1", "owner-late-1", 300).ok)
    local lateLedger = growth_ledger.new({ profileStore = store })
    local oldGuard = store:create_async_guard("u_late", "entry-late-1")
    local lateWriteResult = nil
    local lateGuardResult = nil
    store:enqueue_account_task("u_late", "entry-late-1", "late-op", function()
      lateWriteResult = lateLedger:credit_reward({
        accountKey = "u_late",
        entryId = "entry-late-1",
        eventType = "late_notification",
        businessId = "late:1",
        beri = 700,
      }, 305)
      lateGuardResult = store:verify_async_guard(oldGuard, "u_late", "entry-late-1")
      return lateWriteResult
    end)
    assert.is_true(store:release_entry({
      accountKey = "u_late",
      entryId = "entry-late-1",
    }, 306).ok)
    assert.is_true(acquire(store, "u_late", "entry-late-2", "owner-late-2", 310).ok)
    local stepped = store:step_account_queue("u_late")
    assert.is_true(stepped.ok)
    assert.is_false(lateWriteResult.ok)
    assert.are.equal(profile_schema.CANCEL_REASON.LEASE_LOST, lateWriteResult.reason)
    assert.is_false(lateGuardResult)
    assert.are.equal(0, store:get_active_lease("u_late").profile.wallet.beriBalance)
    assert.is_nil(store:get_active_lease("u_late").profile.processedOps["late_notification:late:1"])
  end)

  it("M1 升级先抽一次再提交，冲突、回包丢失与重进沿用同一批候选", function()
    local backend = datastore_fixture.new()
    local store = open_test_store(backend, "writer")
    local account, entry = "u_learn", "entry-1"
    assert.is_true(acquire(store, account, entry, "owner", 100).ok)
    local draws = 0
    local ledger = growth_ledger.new({ profileStore = store, rng = function(first)
      draws = draws + 1
      return first
    end })
    local choice = { accountKey = account, entryId = entry, businessId = "pick-1", choiceNumber = 1, skillId = 10 }
    assert.is_true(ledger:choose_skill(choice, 101).ok)
    local reward = {
      accountKey = account, entryId = entry, eventType = "test_reward", businessId = "xp-1",
      beri = 320, xpQuarters = 250 * 4,
    }
    backend:queue_update_fault(account, { kind = "version_conflict" })
    backend:queue_update_fault(account, { kind = "unknown_after_commit" })
    local result = ledger:credit_reward(reward, 102)
    assert.is_true(result.ok)
    assert.is_true(result.recoveredFromUnknown)
    assert.are.same({ level = 3, xpQuarters = 0, skills = { 10 }, choices = { 1, 2, 6 } }, result.profile.growth)
    assert.are.equal(3, draws)
    assert.is_true(ledger:credit_reward(reward, 103).idempotentReplay)
    assert.are.equal(3, draws)
    choice.businessId, choice.skillId = "old-pick", 1
    assert.are.equal("stale_choice", ledger:choose_skill(choice, 104).reason)
    choice.choiceNumber, choice.skillId = 2, 19
    assert.are.equal("hidden_choice", ledger:choose_skill(choice, 105).reason)
    assert.is_true(store:release_entry({ accountKey = account, entryId = entry }, 106).ok)
    local restored = acquire(open_test_store(backend, "second"), account, "entry-2", "owner-2", 107)
    assert.are.same(result.profile.growth, restored.profile.growth)
    assert.are.equal(320, restored.profile.wallet.beriBalance)
  end)

  it("接管二级满经验旧档时补升一次，连升后仍按原候选、必出舰体的顺序补选", function()
    local backend = datastore_fixture.new()
    local store = open_test_store(backend, "m2")
    local account = "u_return"
    local old = acquire(store, account, "old", "m1", 0).profile
    old.growth = { level = 2.0, xpQuarters = 600.0, skills = { 10 }, choices = { 2, 6, 19 } }
    backend:seed_raw(old.isolation.dataStoreName, old.isolation.testScope, account, old)
    assert.are.equal(2, store:read_account_profile({ accountKey = account }).record.growth.level)
    local joined = acquire(store, account, "new", "m2", 100)
    assert.are.same({ level = 3, xpQuarters = 0, skills = { 10 }, choices = { 2, 6, 19 } },
      joined.sessionProfileData.growth)
    local ledger = growth_ledger.new({ profileStore = store, rng = function(first) return first end })
    local reward = ledger:credit_reward({
      accountKey = account, entryId = "new", eventType = "chest", businessId = "gain", xpQuarters = 1800,
    }, 101)
    assert.are.equal(5, reward.profile.growth.level)
    assert.are.same({ 2, 6, 19 }, reward.profile.growth.choices)
    local chosen = ledger:choose_skill({
      accountKey = account, entryId = "new", businessId = "pick", choiceNumber = 2, skillId = 19,
    }, 102)
    assert.are.same({ 1, 2, 27 }, chosen.profile.growth.choices)
    local again = acquire(store, account, "next", "m3", 200)
    assert.are.same(chosen.profile.growth, again.profile.growth)
  end)

  it("M2 从二级主档升阶、补买前桅并重放，回读余额与实际航速", function()
    local backend = datastore_fixture.new()
    local store = open_test_store(backend, "m2")
    local account, entry = "u_sail", "sail"
    assert.is_true(acquire(store, account, entry, "owner", 100).ok)
    local seeded = store:apply_business_event({
      accountKey = account, entryId = entry, eventType = "test", businessId = "seed",
      mutator = function(draft)
        draft.growth = { level = 2.0, xpQuarters = 0.0, skills = { 10.0, 19.0 }, choices = {} }
        draft.wallet.beriBalance = 320.0
        return true
      end,
    }, 101)
    assert.is_true(seeded.ok)
    local ledger = growth_ledger.new({ profileStore = store, maxLevel = 32 })
    local xp = ledger:credit_reward({
      accountKey = account, entryId = entry, eventType = "test", businessId = "xp", xpQuarters = 600,
    }, 102)
    assert.are.equal(3, xp.profile.growth.level)
    local choice = { accountKey = account, entryId = entry, businessId = "learn", choiceNumber = 3, skillId = 27 }
    assert.is_true(ledger:choose_skill(choice, 103).ok)
    assert.is_true(ledger:choose_skill(choice, 104).idempotentReplay)
    local buy = { accountKey = account, entryId = entry, businessId = "buy", itemId = 7 }
    local bought = ledger:purchase(buy, 105)
    assert.is_true(bought.ok)
    assert.is_true(ledger:purchase(buy, 106).idempotentReplay)
    local persisted = store:read_account_profile({ accountKey = account }).record
    assert.are.equal(20, persisted.wallet.beriBalance)
    assert.are.equal(13, require("common.m2.ship_stats").resolve(persisted).speed)
  end)

  it("旧版主档已有已学项但缺少候选字段时保留学习顺序，补升后再发牌", function()
    local backend = datastore_fixture.new()
    local store = open_test_store(backend, "recovery")
    local old = acquire(store, "u_legacy", "old", "m1", 0).profile
    old.schemaVersion = 1
    old.growth = { level = 2, xpQuarters = 600, skills = { 10, 19 } }
    backend:seed_raw(old.isolation.dataStoreName, old.isolation.testScope, "u_legacy", old)
    local result = acquire(store, "u_legacy", "new", "m2", 100)
    assert.is_true(result.ok)
    assert.are.same({ 10, 19 }, result.profile.growth.skills)
    assert.are.equal(3, result.profile.growth.level)
    assert.are.equal(27, result.profile.growth.choices[3])
  end)

  it("接管前拒绝越界、缺前置、已学冲突或超出卡槽的旧技能，保留原档", function()
    local backend = datastore_fixture.new()
    local store = open_test_store(backend, "recovery")
    local account = "u_bad_skill"
    local old = acquire(store, account, "old", "m1", 0).profile
    local ds, scope = old.isolation.dataStoreName, old.isolation.testScope
    for _, row in ipairs({
      { { 10 }, { 33 } }, { { 33 }, { 1 } }, { { 10 }, { 10 } }, { { 10 }, { 27 } },
      { { 10 }, { 3 } }, { { 10, 20 }, {} }, { { 10 }, { 1, 2, 6, 19 } },
    }) do
      old.growth = { level = 2, xpQuarters = 600, skills = row[1], choices = row[2] }
      backend:seed_raw(ds, scope, account, old)
      local result = acquire(store, account, "next", "m2", 100)
      assert.is_false(result.allowSpawn)
      assert.are.equal("invalid_profile", result.reason)
      assert.are.same(old, backend:peek_raw(ds, scope, account))
    end
  end)

  it("接管前拒绝没有待选次数或漏掉本次必出舰体的候选，原档逐项保留", function()
    local backend = datastore_fixture.new()
    local store = open_test_store(backend, "recovery")
    local account = "u_bad_choices"
    local old = acquire(store, account, "old", "m1", 0).profile
    local ds, scope = old.isolation.dataStoreName, old.isolation.testScope
    for _, value in ipairs({
      { level = 2, xpQuarters = 600, skills = { 10, 19 }, choices = { 1, 2, 6 } },
      { level = 2, xpQuarters = 600, skills = { 10, 19 }, choices = { 1, 2, 27 } },
      { level = 3, xpQuarters = 0, skills = { 10, 19 }, choices = { 1, 2, 6 } },
      { level = 7, xpQuarters = 200, skills = { 10, 19, 27, 20, 21, 22 }, choices = { 1, 2, 6 } },
    }) do
      old.growth = value
      backend:seed_raw(ds, scope, account, old)
      local result = acquire(store, account, "next", "m2", 100)
      assert.is_false(result.allowSpawn)
      assert.are.equal("invalid_profile", result.reason)
      assert.are.same(old, backend:peek_raw(ds, scope, account))
    end
  end)

  it("接管拒绝超出等级门槛的损坏经验并原样保留旧档", function()
    local backend = datastore_fixture.new()
    local store = open_test_store(backend, "recovery")
    local account = "u_corrupt"
    local old = acquire(store, account, "old", "m1", 0).profile
    old.growth = { level = 2, xpQuarters = 601, skills = { 10, 19 }, choices = {} }
    local ds, scope = old.isolation.dataStoreName, old.isolation.testScope
    backend:seed_raw(ds, scope, account, old)
    local result = acquire(store, account, "next", "m2", 100)
    assert.is_false(result.allowSpawn)
    assert.are.equal("invalid_profile", result.reason)
    assert.are.same(old, backend:peek_raw(ds, scope, account))
  end)

  it("读失败与未知新版进入保护恢复且不覆盖存储，双档对账数组可完整读回", function()
    local backend = datastore_fixture.new()
    local store = open_test_store(backend, "srv-recovery")
    backend:queue_get_fault("u_unreadable", { message = "service_unavailable" })
    local readFailed = acquire(store, "u_unreadable", "entry-unreadable", "owner-unreadable", 100)
    assert.is_false(readFailed.ok)
    assert.are.equal("recovering", readFailed.state)
    assert.are.equal("read_failed", readFailed.reason)
    assert.is_false(readFailed.allowSpawn)
    assert.is_nil(readFailed.profile)
    assert.is_nil(backend:peek_raw("se_cannon100_m1_profile_test", "m1_profile_scope", "u_unreadable"))

    local future = legacy_v1_profile("u_future", base_isolation("test_alpha"))
    future.schemaVersion = profile_schema.SCHEMA_VERSION + 1
    future.futureOnlyField = { preserve = "exactly" }
    backend:seed_raw("se_cannon100_m1_profile_test", "m1_profile_scope", "u_future", future)
    local futureAcquire = acquire(store, "u_future", "entry-future", "owner-future", 100)
    assert.is_false(futureAcquire.ok)
    assert.are.equal("recovering", futureAcquire.state)
    assert.are.equal(profile_schema.CANCEL_REASON.UNSUPPORTED_SCHEMA_VERSION, futureAcquire.reason)
    assert.is_false(futureAcquire.allowSpawn)
    local rawFuture = backend:peek_raw("se_cannon100_m1_profile_test", "m1_profile_scope", "u_future")
    assert.are.equal(profile_schema.SCHEMA_VERSION + 1, rawFuture.schemaVersion)
    assert.are.equal("exactly", rawFuture.futureOnlyField.preserve)

    local uncachedRead = store:read_account_profile({ accountKey = "u_future" })
    assert.is_false(uncachedRead.ok)
    assert.are.equal(profile_schema.CANCEL_REASON.UNSUPPORTED_SCHEMA_VERSION, uncachedRead.reason)

    assert.is_true(acquire(store, "u_reconcile", "entry-reconcile", "owner-reconcile", 100).ok)
    local recorded = store:apply_account_mutation({
      accountKey = "u_reconcile",
      entryId = "entry-reconcile",
      opId = "reconcile-array-fixture",
      opType = "reconcile_fixture",
      mutator = function(draft)
        draft.reconciliation.incomingKills = {
          {
            deathId = "death-b",
            status = "clue_pending",
            hitOrder = 2,
            xpQuarters = 200,
            beri = 600,
            victimAccountKey = "u_victim",
            victimEntryId = "entry-victim",
            victimEpoch = 1,
          },
        }
        draft.reconciliation.outgoingDeaths = {
          {
            deathId = "death-a",
            status = "reward_pending",
            hitOrder = 1,
            xpQuarters = 200,
            beri = 600,
            killerAccountKey = "u_killer",
            killerEntryId = "entry-killer",
            killerEpoch = 1,
          },
        }
        return true, { recorded = true }
      end,
    }, 105)
    assert.is_true(recorded.ok)
    assert.is_true(store:release_entry({ accountKey = "u_reconcile", entryId = "entry-reconcile" }, 106).ok)

    local store2 = open_test_store(backend, "srv-recovery-2")
    local reconciliationReadback = acquire(store2, "u_reconcile", "entry-reconcile-2", "owner-reconcile-2", 110)
    assert.is_true(reconciliationReadback.ok)
    assert.are.equal("death-b", reconciliationReadback.profile.reconciliation.incomingKills[1].deathId)
    assert.are.equal(2, reconciliationReadback.profile.reconciliation.incomingKills[1].hitOrder)
    assert.are.equal("death-a", reconciliationReadback.profile.reconciliation.outgoingDeaths[1].deathId)
    assert.are.equal("u_killer", reconciliationReadback.profile.reconciliation.outgoingDeaths[1].killerAccountKey)
    local reread = store2:read_account_profile({ accountKey = "u_reconcile" })
    assert.is_true(reread.ok)
    assert.are.same(reconciliationReadback.profile.reconciliation, reread.record.reconciliation)
  end)

  it("datastore_bridge 可临时注入独立存储句柄并沿用同一主档租约与持久化路径", function()
    local backend = datastore_fixture.new()
    local injected = backend:open_handle("se_cannon100_m1_profile_test", "m1_profile_scope", "srv-bridge-injected")
    local previousGame = rawget(_G, "game")
    local fakeGame = {
      GetService = function(_, serviceName)
        if serviceName == "World" then
          return { GetServerTime = function() return 100 end }
        end
        if serviceName == "RunService" then
          return { IsStudio = function() return true end }
        end
        if serviceName == "Task" then
          return {
            Spawn = function(_, fn) fn() end,
            Wait = function() end,
          }
        end
        return nil
      end,
    }
    rawset(_G, "game", fakeGame)
    local ok, err = pcall(function()
      local bridge = datastore_bridge.new({
        storage = injected,
        mapId = "m1_profile_test_map",
        environment = "studio_test",
        dataStoreName = "se_cannon100_m1_profile_test",
        testScope = "m1_profile_scope",
        testAccountAlias = "test_alpha",
      })
      assert.is_true(bridge.store.persistent)
      local acquired = acquire(bridge.store, "u_bridge", "entry-bridge", "owner-bridge", 100)
      assert.is_true(acquired.ok)
      assert.is_true(acquired.createdNew)
      assert.is_true(bridge.store:release_entry({
        accountKey = "u_bridge",
        entryId = "entry-bridge",
      }, 110).ok)
      local raw = backend:peek_raw("se_cannon100_m1_profile_test", "m1_profile_scope", "u_bridge")
      assert.are.equal(profile_schema.SCHEMA_VERSION, raw.schemaVersion)
      assert.are.equal(110, raw.lease.releasedAtSeconds)
      assert.is_nil(raw.lease.ownerId)
    end)
    rawset(_G, "game", previousGame)
    assert.is_true(ok, err)
  end)
end)
