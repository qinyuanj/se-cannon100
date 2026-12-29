local profile_schema = require("server.rules.profile_schema")
local schema_compat = require("common.domain.schema_compat")

local function make_valid_v2_profile()
  return {
    schemaVersion = 2,
    revision = 7,
    accountKey = "acc_player_1001",
    actorKind = "player",
    storageKey = "acc_player_1001",
    isolation = {
      mapId = "m4_map",
      environment = "production",
      dataStoreName = "se_cannon100_profiles",
      testScope = "prod",
      testAccountAlias = "acc_player_1001",
    },
    lease = {
      ownerId = "srv_a",
      epoch = 3,
      expiresAtSeconds = 1200,
      acquiredAtSeconds = 1155,
      renewedAtSeconds = 1180,
      entryId = "entry_1001_3",
    },
    testProgress = 12,
    processedOps = {
      ["kill_credit:death_1"] = {
        opId = "kill_credit:death_1",
        status = "committed",
        result = { levelAfter = 3 },
      },
    },
    growth = {
      level = 3,
      xpQuarters = 80,
      skills = { 1, 2, 27 },
      choices = {},
    },
    wallet = {
      diamondBalance = 500,
      beriBalance = 1200,
    },
    reviveCounts = {
      revive_now = 2,
      revive_safe = 1,
    },
    equipment = {
      owned = { 1, 2, 6, 14, 20 },
      ammoId = 2,
      skinKey = "skin_01",
    },
    deathHistory = {
      {
        deathId = "death_0",
        settlementMode = "normal",
        settledAtSeconds = 900,
        hitOrder = 1,
      },
    },
    reconciliation = {
      incomingKills = {},
      outgoingDeaths = {},
    },
    entitlements = {
      autoAimOwned = true,
      autoAimEnabled = true,
      packs = {
        starter_pack = { shown = true, purchased = true, granted = true },
      },
      skins = {
        skin_01 = { paid = 6800, gold = false, refunded = false },
      },
      creditedCounts = {
        diamond_100 = 2,
        ["diamond_100:10001"] = 2,
      },
      deliveryEvidence = {
        diamond_100 = {
          bySource = { platform = 2 },
          deliveries = { dlv_1 = true, dlv_2 = true },
          versions = { ["10001"] = 2 },
        },
      },
      pendingVerifications = {},
      revocationRecords = {},
      pendingReconcile = false,
    },
    statistics = {
      entry = { kills = 1, deaths = 0, bestStreak = 1, maxBounty = 120, bountyEarned = 80 },
      history = { kills = 5, deaths = 1, bestStreak = 3, maxBounty = 240, bountyEarned = 420 },
    },
  }
end

describe("common.domain.schema_compat (旧档四态兼容与保护)", function()
  it("当前完整 v2 主档通过迁移保持幂等，不修改原表并保留未知扩展字段", function()
    local source = make_valid_v2_profile()
    source.activities = { signInDays = 3, lastDayKey = "2026-12-28" }
    source.historyStats = { revision = 9, netKills = 4 }

    local first = schema_compat.migrate_profile(source)
    assert.is_true(first.ok)
    assert.are.equal(schema_compat.PROFILE_STATES.CURRENT, first.state)
    assert.is_true(first.allowOverwrite)
    assert.is_false(first.recoveryProtected)
    assert.are.equal(schema_compat.RECOVERY_STATES.NONE, first.recoveryState)
    assert.is_false(first.changed)
    assert.is_false(first.migrated)
    assert.are.same({}, first.repairedFields)
    assert.are.same({ "activities", "historyStats" }, first.preservedUnknownFields)
    assert.are.same(source, first.profile)
    assert.is_not.equal(source, first.profile)

    -- 严格幂等：对迁移结果再跑一次完全等价
    local second = schema_compat.migrate_profile(first.profile)
    assert.is_true(second.ok)
    assert.are.equal(schema_compat.PROFILE_STATES.CURRENT, second.state)
    assert.is_false(second.changed)
    assert.are.same(first.profile, second.profile)
  end)

  it("未知新版档（schemaVersion 高于当前支持版本）严格拒绝覆写并输出恢复态保护信号", function()
    local futureProfile = make_valid_v2_profile()
    futureProfile.schemaVersion = 3
    futureProfile.futureSeasonData = { season = 4, rankPoints = 1880 }

    local result = schema_compat.migrate_profile(futureProfile)
    assert.is_false(result.ok)
    assert.are.equal(schema_compat.PROFILE_STATES.UNKNOWN_FUTURE, result.state)
    assert.is_false(result.allowOverwrite)
    assert.is_true(result.recoveryProtected)
    assert.are.equal(schema_compat.RECOVERY_STATES.RECOVERING, result.recoveryState)
    assert.are.equal(schema_compat.REASONS.UNSUPPORTED_SCHEMA_VERSION, result.reason)
    assert.is_nil(result.profile)
    assert.are.equal(3, result.sourceSchemaVersion)
    assert.are.equal(2, result.supportedSchemaVersion)
    -- 原档完整保存在只读快照中，且独立拷贝不受外部修改影响
    assert.are.same(futureProfile, result.originalSnapshot)
    assert.is_not.equal(futureProfile, result.originalSnapshot)
  end)

  it("非表或关键根基字段缺失/损坏的存档拒绝覆写并输出恢复态保护信号", function()
    local nonTable = schema_compat.migrate_profile("corrupted_raw_string")
    assert.is_false(nonTable.ok)
    assert.are.equal(schema_compat.PROFILE_STATES.CORRUPTED, nonTable.state)
    assert.is_false(nonTable.allowOverwrite)
    assert.is_true(nonTable.recoveryProtected)
    assert.are.equal(schema_compat.RECOVERY_STATES.RECOVERING, nonTable.recoveryState)
    assert.are.equal(schema_compat.REASONS.NOT_A_TABLE, nonTable.reason)
    assert.is_nil(nonTable.profile)

    local missingLease = make_valid_v2_profile()
    missingLease.lease = nil
    local leaseRes = schema_compat.migrate_profile(missingLease)
    assert.is_false(leaseRes.ok)
    assert.are.equal(schema_compat.PROFILE_STATES.CORRUPTED, leaseRes.state)
    assert.is_false(leaseRes.allowOverwrite)
    assert.is_true(leaseRes.recoveryProtected)
    assert.are.equal(schema_compat.RECOVERY_STATES.RECOVERING, leaseRes.recoveryState)
    assert.is_nil(leaseRes.profile)
    assert.are.same(missingLease, leaseRes.originalSnapshot)

    local missingProcessedOps = make_valid_v2_profile()
    missingProcessedOps.processedOps = nil
    local opsRes = schema_compat.migrate_profile(missingProcessedOps)
    assert.is_false(opsRes.ok)
    assert.are.equal(schema_compat.PROFILE_STATES.CORRUPTED, opsRes.state)
    assert.is_false(opsRes.allowOverwrite)
    assert.is_true(opsRes.recoveryProtected)
    assert.is_nil(opsRes.profile)
  end)

  it("旧版 v1 主档安全升级至 v2，归一 SE __count 与浮点整型，保留 M1->M2 满经验与未知扩展字段且二次迁移幂等", function()
    local legacy = {
      schemaVersion = 1.0,
      revision = 4.0,
      accountKey = "acc_legacy_2002",
      actorKind = "player",
      storageKey = "acc_legacy_2002",
      lease = {
        ownerId = "srv_old",
        epoch = 2.0,
        expiresAtSeconds = 500.5,
      },
      testProgress = 3.0,
      processedOps = {
        ["kill_credit:d_legacy"] = {
          opId = "kill_credit:d_legacy",
          status = "committed",
          result = { levelAfter = 2.0 },
        },
      },
      wallet = {
        diamondBalance = 300.0,
        legacyCoupon = "coupon_keep_me",
      },
      growth = {
        level = 2.0,
        xpQuarters = 600.0, -- 2 级 150/150 经验满额边界
        skills = { 1.0, 10.0, __count = 2 },
      },
      deathHistory = { __count = 0 },
      reconciliation = {
        incomingKills = {
          {
            deathId = "d_legacy",
            status = "credited",
            killerVoyageId = "v1",
            beri = 70.0,
            xpQuarters = 200.0,
            hitOrder = 1.0,
          },
          __count = 1,
        },
        outgoingDeaths = { __count = 0 },
      },
      entitlements = {
        autoAimOwned = true,
        pendingVerifications = { { id = "pv_legacy" }, __count = 0 },
        revocationRecords = { __count = 0 },
        creditedCounts = { diamond_100 = 3.0 },
        futureTag = { enabled = true },
      },
      pendingDeath = {
        deathId = "pd_legacy_1",
        level = 2.0,
        xpQuarters = 600.0,
        skills = { 1.0, 10.0, __count = 2 },
        choices = { __count = 0 },
        frozenBounty = 90.0,
        postDeathRewards = { __count = 0 },
        pauseReasons = { __count = 0 },
      },
      customBlob = { __count = 7, label = "must_preserve_business_count" },
      seasonBanner = "s0_pioneer",
    }
    local legacyBefore = schema_compat.deep_copy(legacy, false)

    local res = schema_compat.migrate_profile(legacy)
    assert.is_true(res.ok)
    assert.are.equal(schema_compat.PROFILE_STATES.LEGACY, res.state)
    assert.is_true(res.allowOverwrite)
    assert.is_false(res.recoveryProtected)
    assert.are.equal(schema_compat.RECOVERY_STATES.NONE, res.recoveryState)
    assert.is_true(res.changed)
    assert.is_true(res.migrated)
    assert.are.equal(1, res.sourceSchemaVersion)
    assert.are.equal(2, res.targetSchemaVersion)
    assert.are.same({ "customBlob", "seasonBanner" }, res.preservedUnknownFields)

    -- 绝不原地修改入参
    assert.are.same(legacyBefore, legacy)

    local p = res.profile
    assert.are.equal(2, p.schemaVersion)
    assert.are.equal("integer", math.type(p.schemaVersion))
    assert.are.equal("integer", math.type(p.revision))
    assert.are.equal("integer", math.type(p.lease.epoch))
    assert.are.equal(500.5, p.lease.expiresAtSeconds)
    assert.are.equal(300, p.wallet.diamondBalance)
    assert.are.equal("integer", math.type(p.wallet.diamondBalance))
    assert.are.equal(0, p.wallet.beriBalance)
    assert.are.equal("coupon_keep_me", p.wallet.legacyCoupon)

    -- 成长与 SE __count 归一
    assert.are.equal(2, p.growth.level)
    assert.are.equal(600, p.growth.xpQuarters)
    assert.are.same({ 1, 10 }, p.growth.skills)
    assert.are.same({}, p.growth.choices)
    assert.are.equal("integer", math.type(p.growth.skills[1]))
    assert.are.same({ 1, 6, 14, 20 }, p.equipment.owned)
    assert.are.equal(1, p.equipment.ammoId)
    assert.are.same({ revive_now = 0, revive_safe = 0 }, p.reviveCounts)
    assert.are.same({}, p.deathHistory)
    assert.are.same({}, p.reconciliation.outgoingDeaths)
    assert.are.equal(1, #p.reconciliation.incomingKills)
    assert.is_nil(p.reconciliation.incomingKills.__count)
    assert.are.equal(70, p.reconciliation.incomingKills[1].beri)
    assert.are.equal("integer", math.type(p.reconciliation.incomingKills[1].beri))

    -- 权益补齐与未知子字段保留
    assert.is_true(p.entitlements.autoAimOwned)
    assert.is_false(p.entitlements.autoAimEnabled)
    assert.is_false(p.entitlements.pendingReconcile)
    assert.are.same({}, p.entitlements.packs)
    assert.are.same({}, p.entitlements.skins)
    assert.are.same({}, p.entitlements.deliveryEvidence)
    assert.are.equal(3, p.entitlements.creditedCounts.diamond_100)
    assert.are.equal("integer", math.type(p.entitlements.creditedCounts.diamond_100))
    assert.are.same({ { id = "pv_legacy" } }, p.entitlements.pendingVerifications)
    assert.is_nil(p.entitlements.pendingVerifications.__count)
    assert.are.same({}, p.entitlements.revocationRecords)
    assert.are.same({ enabled = true }, p.entitlements.futureTag)

    -- pendingDeath 与统计恢复
    assert.are.equal("pending", p.pendingDeath.status)
    assert.are.same({}, p.pendingDeath.postDeathRewards)
    assert.are.same({}, p.pendingDeath.pauseReasons)
    assert.are.equal(1, p.statistics.history.kills)
    assert.are.equal(1, p.statistics.history.deaths)
    assert.are.equal(70, p.statistics.history.bountyEarned)
    assert.are.equal(90, p.statistics.history.maxBounty)

    -- 未知业务对象内的 __count 不被误剥离
    assert.are.same({ __count = 7, label = "must_preserve_business_count" }, p.customBlob)
    assert.are.equal("s0_pioneer", p.seasonBanner)

    -- 二次迁移幂等
    local rerun = schema_compat.migrate_profile(p)
    assert.is_true(rerun.ok)
    assert.are.equal(schema_compat.PROFILE_STATES.CURRENT, rerun.state)
    assert.is_false(rerun.changed)
    assert.is_false(rerun.migrated)
    assert.are.same(p, rerun.profile)
  end)

  it("缺字段 v2 主档安全补齐非关键子域并保留已有数据与未知字段，且 classify_profile 一致", function()
    local partial = make_valid_v2_profile()
    partial.reviveCounts = nil
    partial.statistics = nil
    partial.wallet.beriBalance = nil
    partial.wallet.eventToken = 42
    partial.entitlements.packs = nil
    partial.entitlements.skins = nil
    partial.entitlements.pendingReconcile = nil
    partial.entitlements.revocationRecords = nil
    partial.reconciliation.outgoingDeaths = nil
    partial.revivalSpawn = {
      deathId = "death_0",
      voyageId = "voyage_2",
      settlementMode = "normal",
      spawnedConfirmed = true,
      committedAtSeconds = 905,
    }
    partial.activities = { signInDays = 1 }

    local cls = schema_compat.classify_profile(partial)
    assert.is_true(cls.ok)
    assert.are.equal(schema_compat.PROFILE_STATES.MISSING_FIELDS, cls.state)
    assert.is_true(cls.allowOverwrite)
    assert.is_false(cls.recoveryProtected)
    assert.is_true(#cls.missingFields > 0)

    local res = schema_compat.migrate_profile(partial)
    assert.is_true(res.ok)
    assert.are.equal(schema_compat.PROFILE_STATES.MISSING_FIELDS, res.state)
    assert.is_true(res.allowOverwrite)
    assert.is_false(res.recoveryProtected)
    assert.is_true(res.changed)
    assert.is_false(res.migrated)
    assert.are.same({ "activities" }, res.preservedUnknownFields)
    assert.are.same(cls.missingFields, res.repairedFields)

    local p = res.profile
    assert.are.same({ revive_now = 0, revive_safe = 0 }, p.reviveCounts)
    assert.are.equal(500, p.wallet.diamondBalance)
    assert.are.equal(0, p.wallet.beriBalance)
    assert.are.equal(42, p.wallet.eventToken)
    assert.are.same({}, p.entitlements.packs)
    assert.are.same({}, p.entitlements.skins)
    assert.is_false(p.entitlements.pendingReconcile)
    assert.are.same({}, p.entitlements.revocationRecords)
    assert.are.same({}, p.reconciliation.outgoingDeaths)
    assert.are.equal(5, p.revivalSpawn.shieldDurationSeconds)
    assert.is_table(p.statistics)
    assert.are.equal(1, p.statistics.history.deaths)
    assert.are.same({ signInDays = 1 }, p.activities)

    -- 再次迁移进入当前态且幂等
    local second = schema_compat.migrate_profile(p)
    assert.is_true(second.ok)
    assert.are.equal(schema_compat.PROFILE_STATES.CURRENT, second.state)
    assert.is_false(second.changed)
    assert.are.same({}, second.repairedFields)
  end)

  it("业务子域类型损坏或越界（负余额、非法技能链、越界等级、非法权益）拒绝覆写并停在恢复态", function()
    local cases = {
      {
        name = "负钻石余额",
        mutate = function(p)
          p.wallet.diamondBalance = -1
        end,
      },
      {
        name = "非整数万贝里",
        mutate = function(p)
          p.wallet.beriBalance = 12.5
        end,
      },
      {
        name = "等级越界 33",
        mutate = function(p)
          p.growth.level = 33
        end,
      },
      {
        name = "本级经验超上限",
        mutate = function(p)
          p.growth = { level = 1, xpQuarters = 401, skills = {}, choices = { 1, 10, 23 } }
        end,
      },
      {
        name = "缺少前置技能的非法技能链",
        mutate = function(p)
          p.growth = { level = 2, xpQuarters = 0, skills = { 1, 11 }, choices = {} }
        end,
      },
      {
        name = "3 级候选漏掉必出舰体升级技能 27",
        mutate = function(p)
          p.growth = { level = 3, xpQuarters = 0, skills = { 1, 2 }, choices = { 3, 6, 10 } }
        end,
      },
      {
        name = "非法弹种编号 6",
        mutate = function(p)
          p.equipment.ammoId = 6
        end,
      },
      {
        name = "礼包未购却标已发",
        mutate = function(p)
          p.entitlements.packs.starter_pack = { shown = true, purchased = false, granted = true }
        end,
      },
      {
        name = "皮肤零实付且非金豆",
        mutate = function(p)
          p.entitlements.skins.skin_01 = { paid = 0, gold = false, refunded = false }
        end,
      },
      {
        name = "商品到账份数为负",
        mutate = function(p)
          p.entitlements.creditedCounts.diamond_100 = -2
        end,
      },
      {
        name = "pendingDeath 状态非法",
        mutate = function(p)
          p.pendingDeath = {
            deathId = "d_bad",
            status = "settled",
            level = 1,
            xpQuarters = 0,
            skills = {},
            choices = { 1, 10, 23 },
          }
        end,
      },
      {
        name = "statistics 负数击杀",
        mutate = function(p)
          p.statistics.history.kills = -1
        end,
      },
    }

    for _, case in ipairs(cases) do
      local bad = make_valid_v2_profile()
      case.mutate(bad)
      local res = schema_compat.migrate_profile(bad)
      assert.is_false(res.ok, case.name)
      assert.are.equal(schema_compat.PROFILE_STATES.CORRUPTED, res.state, case.name)
      assert.is_false(res.allowOverwrite, case.name)
      assert.is_true(res.recoveryProtected, case.name)
      assert.are.equal(schema_compat.RECOVERY_STATES.RECOVERING, res.recoveryState, case.name)
      assert.is_nil(res.profile, case.name)
      assert.are.same(bad, res.originalSnapshot, case.name)
    end
  end)

  it("上一版本构建兼容读取契约：同版本带未知扩展字段透传保留且交付去重依据零丢失，更高版本回退拒绝覆写", function()
    local upgradedV2 = make_valid_v2_profile()
    upgradedV2.activities = {
      schemaVersion = 1,
      signIn = { claimedDays = { [1] = true }, totalClaimed = 1 },
    }
    upgradedV2.historyStats = {
      revision = 15,
      totalKills = 20,
      totalDeaths = 8,
      netKills = 12,
    }
    upgradedV2.wallet.eventCurrency = 99
    upgradedV2.entitlements.vipMeta = { tier = 2, badge = "founder" }
    upgradedV2.lease.clusterTag = "cn_east_1"

    -- 契约 A：上一版本构建（支持 v2）读入、变更核心字段并写回，未知字段与交易去重依据 100% 保留
    local compatReport = schema_compat.check_previous_build_compatibility(upgradedV2, {
      previousSupportedVersion = 2,
      probeCoreMutation = function(profile)
        profile.revision = profile.revision + 1
        profile.wallet.beriBalance = profile.wallet.beriBalance + 150
      end,
    })
    assert.is_true(compatReport.ok)
    assert.are.equal("compatible_passthrough", compatReport.mode)
    assert.is_true(compatReport.allowOverwrite)
    assert.is_false(compatReport.recoveryProtected)
    assert.is_true(compatReport.unknownFieldsPreserved)
    assert.is_true(compatReport.deliveryBasisPreserved)
    assert.are.equal(8, compatReport.profile.revision)
    assert.are.equal(1350, compatReport.profile.wallet.beriBalance)
    assert.are.same(upgradedV2.activities, compatReport.profile.activities)
    assert.are.same(upgradedV2.historyStats, compatReport.profile.historyStats)
    assert.are.equal(99, compatReport.profile.wallet.eventCurrency)
    assert.are.same({ tier = 2, badge = "founder" }, compatReport.profile.entitlements.vipMeta)
    assert.are.equal("cn_east_1", compatReport.profile.lease.clusterTag)
    assert.are.same(upgradedV2.processedOps, compatReport.profile.processedOps)
    assert.are.same(upgradedV2.entitlements.deliveryEvidence, compatReport.profile.entitlements.deliveryEvidence)

    -- 契约 B：若探测变更破坏未知扩展字段或交付依据，契约检查必须可证伪地失败
    local brokenUnknown = schema_compat.check_previous_build_compatibility(upgradedV2, {
      previousSupportedVersion = 2,
      probeCoreMutation = function(profile)
        profile.activities = nil
      end,
    })
    assert.is_false(brokenUnknown.ok)
    assert.is_false(brokenUnknown.unknownFieldsPreserved)
    assert.are.equal("unknown_fields_lost", brokenUnknown.reason)

    local brokenNestedUnknown = schema_compat.check_previous_build_compatibility(upgradedV2, {
      previousSupportedVersion = 2,
      probeCoreMutation = function(profile)
        profile.wallet.eventCurrency = nil
      end,
    })
    assert.is_false(brokenNestedUnknown.ok)
    assert.is_false(brokenNestedUnknown.unknownFieldsPreserved)
    assert.are.equal("unknown_fields_lost", brokenNestedUnknown.reason)

    local brokenDelivery = schema_compat.check_previous_build_compatibility(upgradedV2, {
      previousSupportedVersion = 2,
      probeCoreMutation = function(profile)
        profile.entitlements.deliveryEvidence = {}
      end,
    })
    assert.is_false(brokenDelivery.ok)
    assert.is_false(brokenDelivery.deliveryBasisPreserved)
    assert.are.equal("delivery_basis_lost", brokenDelivery.reason)

    -- 契约 C：已升级至 schemaVersion=3 后构建回退至只支持 v2 的旧版，必须拒绝覆写并保护原档
    local upgradedV3 = schema_compat.deep_copy(upgradedV2, false)
    upgradedV3.schemaVersion = 3
    upgradedV3.v3GuildState = { guildId = "g_77", contribution = 500 }

    local rollbackReport = schema_compat.check_previous_build_compatibility(upgradedV3, {
      previousSupportedVersion = 2,
    })
    assert.is_true(rollbackReport.ok)
    assert.are.equal("protected_reject_overwrite", rollbackReport.mode)
    assert.is_false(rollbackReport.allowOverwrite)
    assert.is_true(rollbackReport.recoveryProtected)
    assert.are.equal(schema_compat.RECOVERY_STATES.RECOVERING, rollbackReport.recoveryState)
    assert.are.equal(schema_compat.REASONS.UNSUPPORTED_SCHEMA_VERSION, rollbackReport.reason)
    assert.is_nil(rollbackReport.profile)
    assert.are.same(upgradedV3, rollbackReport.originalSnapshot)

    -- 契约 D：损坏原档不能被误判为正常兼容通过
    local corrupted = schema_compat.deep_copy(upgradedV2, false)
    corrupted.wallet.diamondBalance = -50
    local corruptedReport = schema_compat.check_previous_build_compatibility(corrupted, {
      previousSupportedVersion = 2,
    })
    assert.is_false(corruptedReport.ok)
    assert.are.equal("corrupted_rejected", corruptedReport.mode)
    assert.is_false(corruptedReport.allowOverwrite)
    assert.is_true(corruptedReport.recoveryProtected)
  end)

  it("迁移产出的 v2 主档（含标准新建档、v1 旧档、缺字段档）全部通过现有 server/rules/profile_schema 校验", function()
    local created = profile_schema.create_new_profile({
      accountKey = "acc_align_3003",
      ownerId = "srv_align",
      nowSeconds = 1000,
      isolation = {
        mapId = "m4_map",
        environment = "studio_test",
        dataStoreName = "se_cannon100_m0_profiles",
        testScope = "m4_test",
        testAccountAlias = "align_3003",
      },
    })
    local migratedCreated = schema_compat.migrate_profile(created)
    assert.is_true(migratedCreated.ok)
    local validCreated, errCreated = profile_schema.validate_profile(migratedCreated.profile)
    assert.is_true(validCreated, tostring(errCreated))

    local legacyV1 = {
      schemaVersion = 1,
      revision = 2,
      accountKey = "acc_align_v1",
      actorKind = "player",
      storageKey = "acc_align_v1",
      lease = { ownerId = "srv_v1", epoch = 1, expiresAtSeconds = 600 },
      testProgress = 0,
      processedOps = {},
      wallet = { diamondBalance = 100 },
    }
    local migratedV1 = schema_compat.migrate_profile(legacyV1)
    assert.is_true(migratedV1.ok)
    local validV1, errV1 = profile_schema.validate_profile(migratedV1.profile)
    assert.is_true(validV1, tostring(errV1))
  end)
end)
