local profile_schema = require("server.rules.profile_schema")
local schema_compat = require("common.domain.schema_compat")
local config_snapshot_guard = require("server.rules.config_snapshot_guard")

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

local function make_signal()
  local listeners = {}
  local nextId = 0
  return {
    Connect = function(_self, fn)
      nextId = nextId + 1
      local id = nextId
      listeners[id] = fn
      return {
        connected = true,
        Disconnect = function(conn)
          conn.connected = false
          listeners[id] = nil
        end,
      }
    end,
    Fire = function(_self, ...)
      local ids = {}
      for id in pairs(listeners) do
        ids[#ids + 1] = id
      end
      table.sort(ids)
      for _, id in ipairs(ids) do
        local fn = listeners[id]
        if fn then
          fn(...)
        end
      end
    end,
    listener_count = function(_self)
      local n = 0
      for _ in pairs(listeners) do
        n = n + 1
      end
      return n
    end,
  }
end

local function make_fake_config_service(initialPublished, options)
  local opts = options or {}
  local isStudio = opts.isStudio == true
  local published = schema_compat.deep_copy(initialPublished or {}, false)
  local playerBuckets = schema_compat.deep_copy(opts.playerBuckets or {}, false)
  local testingOverrides = {}
  local snapshots = {}
  local calls = {
    getConfig = 0,
    getConfigForPlayer = 0,
    refresh = 0,
    setTesting = 0,
    clearTesting = 0,
  }
  local faults = {
    failNextGetConfig = nil,
    failNextRefresh = nil,
    silentFailNextRefresh = false,
    failGetValueKey = nil,
  }

  local function materialize_for(playerKey)
    local merged = schema_compat.deep_copy(published, false)
    if playerKey and playerBuckets[playerKey] then
      for k, v in pairs(playerBuckets[playerKey]) do
        merged[k] = schema_compat.deep_copy(v, false)
      end
    end
    return merged
  end

  local function create_snapshot(playerKey)
    local data = materialize_for(playerKey)
    local valueSignals = {}
    local updateSignal = make_signal()
    local snap = {
      Outdated = false,
      UpdateAvailable = updateSignal,
      _playerKey = playerKey,
      _data = data,
      _valueSignals = valueSignals,
    }
    function snap:GetValue(key)
      if faults.failGetValueKey == key then
        error("simulated GetValue error for " .. tostring(key))
      end
      if isStudio and testingOverrides[key] ~= nil then
        return schema_compat.deep_copy(testingOverrides[key], false)
      end
      return schema_compat.deep_copy(self._data[key], false)
    end
    function snap:GetValueChangedSignal(key)
      if not self._valueSignals[key] then
        self._valueSignals[key] = make_signal()
      end
      return self._valueSignals[key]
    end
    function snap:Refresh()
      calls.refresh = calls.refresh + 1
      if faults.failNextRefresh then
        local msg = faults.failNextRefresh
        faults.failNextRefresh = nil
        error(msg)
      end
      if faults.silentFailNextRefresh then
        faults.silentFailNextRefresh = false
        -- 模拟静默未刷新成功：Outdated 保持 true
        return
      end
      local oldData = self._data
      local fresh = materialize_for(self._playerKey)
      -- 严格模拟 SE 原地刷新且无返回值
      for k in pairs(oldData) do
        oldData[k] = nil
      end
      for k, v in pairs(fresh) do
        oldData[k] = v
      end
      self.Outdated = false
    end
    snapshots[#snapshots + 1] = snap
    return snap
  end

  local service = {
    _calls = calls,
    _faults = faults,
    _snapshots = snapshots,
    _testingOverrides = testingOverrides,
  }

  function service:GetConfigAsync()
    calls.getConfig = calls.getConfig + 1
    if faults.failNextGetConfig then
      local msg = faults.failNextGetConfig
      faults.failNextGetConfig = nil
      error(msg)
    end
    return create_snapshot(nil)
  end

  function service:GetConfigForPlayerAsync(player)
    calls.getConfigForPlayer = calls.getConfigForPlayer + 1
    if faults.failNextGetConfig then
      local msg = faults.failNextGetConfig
      faults.failNextGetConfig = nil
      error(msg)
    end
    local key = type(player) == "table" and (player.UserId or player.accountKey) or tostring(player)
    return create_snapshot(key)
  end

  function service:SetTestingValue(key, value)
    calls.setTesting = calls.setTesting + 1
    if not isStudio then
      return
    end
    local oldValue = testingOverrides[key]
    testingOverrides[key] = schema_compat.deep_copy(value, false)
    for _, snap in ipairs(snapshots) do
      local sig = snap._valueSignals[key]
      if sig then
        sig:Fire(value, oldValue ~= nil and oldValue or snap._data[key])
      end
    end
  end

  function service:ClearTestingValue(key)
    calls.clearTesting = calls.clearTesting + 1
    if not isStudio then
      return
    end
    local oldValue = testingOverrides[key]
    testingOverrides[key] = nil
    for _, snap in ipairs(snapshots) do
      local sig = snap._valueSignals[key]
      if sig then
        sig:Fire(snap._data[key], oldValue)
      end
    end
  end

  function service:publish_backend_update(newPublished)
    published = schema_compat.deep_copy(newPublished, false)
    for _, snap in ipairs(snapshots) do
      snap.Outdated = true
      snap.UpdateAvailable:Fire()
    end
  end

  return service
end

local function make_combat_config_schema()
  return {
    configVersion = { type = "integer", required = true, min = 1, default = 1 },
    cannonReloadSeconds = { type = "number", required = true, min = 0.5, max = 10.0, default = 2.0 },
    bountyMultiplier = { type = "number", required = true, min = 0.5, max = 5.0, default = 1.0 },
    reviveBaseSeconds = { type = "integer", required = true, min = 5, max = 60, default = 10 },
    enableNewHarborBanner = { type = "boolean", required = false, default = false },
  }
end

describe("server.rules.config_snapshot_guard (ConfigService 快照热更新守卫)", function()
  it("初始加载物化不可变冻结快照，支持按玩家分桶与 UpdateAvailable 后 Refresh 原地刷新隔离", function()
    local service = make_fake_config_service({
      configVersion = 1,
      cannonReloadSeconds = 2.0,
      bountyMultiplier = 1.0,
      reviveBaseSeconds = 10,
      enableNewHarborBanner = false,
    }, {
      playerBuckets = {
        p_vip = { bountyMultiplier = 1.5 },
      },
    })

    local guard = config_snapshot_guard.new({
      configService = service,
      schema = make_combat_config_schema(),
    })

    local loaded = guard:load(100)
    assert.is_true(loaded.ok)
    assert.is_false(loaded.usedDefaultsFallback)
    assert.are.equal(1, loaded.snapshot.version)
    assert.are.equal(1, loaded.snapshot.configVersion)
    assert.are.equal(2.0, loaded.snapshot.values.cannonReloadSeconds)
    assert.are.equal(1.0, guard:get_value("bountyMultiplier"))
    assert.is_false(guard:has_update_available())

    -- 冻结快照防外部篡改
    local snapV1 = guard:get_active_snapshot()
    local mutateOk = pcall(function()
      snapV1.values.cannonReloadSeconds = 999
    end)
    assert.is_false(mutateOk)
    assert.are.equal(2.0, snapV1.values.cannonReloadSeconds)

    -- 后台发布新配置：触发 UpdateAvailable，刷新前活动快照仍为 V1
    service:publish_backend_update({
      configVersion = 2,
      cannonReloadSeconds = 1.5,
      bountyMultiplier = 2.0,
      reviveBaseSeconds = 12,
      enableNewHarborBanner = true,
    })
    assert.is_true(guard:has_update_available())
    assert.are.equal(1, guard:get_active_snapshot().version)
    assert.are.equal(2.0, guard:get_value("cannonReloadSeconds"))

    -- 显式 Refresh：底层原地刷新不会污染先前物化的 snapV1
    local refreshed = guard:refresh(120)
    assert.is_true(refreshed.ok)
    assert.is_true(refreshed.changed)
    assert.is_false(refreshed.retainedLastKnownGood)
    assert.are.equal(2, refreshed.snapshot.version)
    assert.are.equal(2, refreshed.snapshot.configVersion)
    assert.are.equal(1.5, guard:get_value("cannonReloadSeconds"))
    assert.are.equal(2.0, guard:get_value("bountyMultiplier"))
    assert.is_false(guard:has_update_available())

    -- 原 snapV1 保持不可变，未被底层原地 Refresh 污染
    assert.are.equal(1, snapV1.version)
    assert.are.equal(2.0, snapV1.values.cannonReloadSeconds)
    assert.are.equal(1.0, snapV1.values.bountyMultiplier)

    -- 按玩家分桶加载
    local playerGuard = config_snapshot_guard.new({
      configService = service,
      schema = make_combat_config_schema(),
    })
    local playerLoaded = playerGuard:load_for_player({ UserId = "p_vip" }, 125)
    assert.is_true(playerLoaded.ok)
    assert.are.equal(1.5, playerGuard:get_value("bountyMultiplier"))

    -- 销毁释放信号监听
    guard:dispose()
    playerGuard:dispose()
    assert.are.equal(0, service._snapshots[1].UpdateAvailable:listener_count())
  end)

  it("Refresh 抛错、静默保持 Outdated、GetValue 异常或新值不合规时完整保留上次可用快照", function()
    local service = make_fake_config_service({
      configVersion = 1,
      cannonReloadSeconds = 2.0,
      bountyMultiplier = 1.0,
      reviveBaseSeconds = 10,
    })
    local guard = config_snapshot_guard.new({
      configService = service,
      schema = make_combat_config_schema(),
    })
    assert.is_true(guard:load(10).ok)
    local lastGood = guard:get_active_snapshot()

    -- 失败 1：Refresh 抛错
    service:publish_backend_update({
      configVersion = 2,
      cannonReloadSeconds = 1.8,
      bountyMultiplier = 1.2,
      reviveBaseSeconds = 12,
    })
    service._faults.failNextRefresh = "datastore_timeout"
    local r1 = guard:refresh(20)
    assert.is_false(r1.ok)
    assert.is_true(r1.retainedLastKnownGood)
    assert.are.equal(config_snapshot_guard.REASONS.REFRESH_ERROR, r1.reason)
    assert.are.equal(lastGood, guard:get_active_snapshot())
    assert.are.equal(1, guard:get_active_snapshot().version)
    assert.are.equal(2.0, guard:get_value("cannonReloadSeconds"))

    -- 失败 2：Refresh 未抛错但 Outdated 仍为 true（静默失败）
    service._faults.silentFailNextRefresh = true
    local r2 = guard:refresh(25)
    assert.is_false(r2.ok)
    assert.is_true(r2.retainedLastKnownGood)
    assert.are.equal(config_snapshot_guard.REASONS.SNAPSHOT_STILL_OUTDATED, r2.reason)
    assert.are.equal(lastGood, guard:get_active_snapshot())

    -- 失败 3：GetValue 抛错
    service._faults.failGetValueKey = "bountyMultiplier"
    local r3 = guard:refresh(30)
    assert.is_false(r3.ok)
    assert.is_true(r3.retainedLastKnownGood)
    assert.are.equal(config_snapshot_guard.REASONS.GET_VALUE_ERROR, r3.reason)
    assert.are.equal(lastGood, guard:get_active_snapshot())
    service._faults.failGetValueKey = nil

    -- 失败 4：后台发布了越界/缺失必填键的配置，拒绝切换并保留 V1
    service:publish_backend_update({
      configVersion = 3,
      cannonReloadSeconds = 0.01, -- 低于 min=0.5
      bountyMultiplier = 1.5,
      reviveBaseSeconds = 10,
    })
    local r4 = guard:refresh(35)
    assert.is_false(r4.ok)
    assert.is_true(r4.retainedLastKnownGood)
    assert.are.equal(config_snapshot_guard.REASONS.VALIDATION_FAILED, r4.reason)
    assert.are.equal(1, guard:get_active_snapshot().version)
    assert.are.equal(2.0, guard:get_value("cannonReloadSeconds"))

    local stats = guard:get_stats()
    assert.are.equal(4, stats.refreshFailureCount)
    assert.are.equal(4, stats.consecutiveFailures)
    assert.is_true(stats.usingLastKnownGood)

    -- 随后发布合法配置并刷新成功，失败计数清零
    service:publish_backend_update({
      configVersion = 4,
      cannonReloadSeconds = 1.6,
      bountyMultiplier = 1.25,
      reviveBaseSeconds = 11,
    })
    local r5 = guard:refresh(40)
    assert.is_true(r5.ok)
    assert.are.equal(2, guard:get_active_snapshot().version)
    assert.are.equal(1.6, guard:get_value("cannonReloadSeconds"))
    assert.are.equal(0, guard:get_stats().consecutiveFailures)
    assert.is_false(guard:get_stats().usingLastKnownGood)
  end)

  it("初始加载失败时按 defaults 安全兜底，服务恢复后平滑切至正式快照", function()
    local service = make_fake_config_service({
      configVersion = 5,
      cannonReloadSeconds = 1.75,
      bountyMultiplier = 1.3,
      reviveBaseSeconds = 12,
    })
    service._faults.failNextGetConfig = "service_booting"

    local guard = config_snapshot_guard.new({
      configService = service,
      schema = make_combat_config_schema(),
    })

    local failedLoad = guard:load(1)
    assert.is_false(failedLoad.ok)
    assert.is_true(failedLoad.usedDefaultsFallback)
    assert.are.equal(0, guard:get_active_snapshot().version)
    assert.are.equal(config_snapshot_guard.SNAPSHOT_SOURCE.DEFAULTS_FALLBACK, guard:get_active_snapshot().source)
    assert.are.equal(2.0, guard:get_value("cannonReloadSeconds"))
    assert.is_true(guard:get_stats().usingDefaultsFallback)

    -- 服务恢复后重新 load 或 refresh 切换到正式版本 1
    local recovered = guard:load(10)
    assert.is_true(recovered.ok)
    assert.is_false(recovered.usedDefaultsFallback)
    assert.are.equal(1, guard:get_active_snapshot().version)
    assert.are.equal(5, guard:get_active_snapshot().configVersion)
    assert.are.equal(1.75, guard:get_value("cannonReloadSeconds"))
    assert.is_false(guard:get_stats().usingDefaultsFallback)
  end)

  it("SetTestingValue/ClearTestingValue 在生产模式为严格 noop，在试玩模式可控覆盖且清除后恢复最新已发布值", function()
    local prodService = make_fake_config_service({
      configVersion = 1,
      cannonReloadSeconds = 2.0,
      bountyMultiplier = 1.0,
      reviveBaseSeconds = 10,
    }, { isStudio = false })

    local prodGuard = config_snapshot_guard.new({
      configService = prodService,
      schema = make_combat_config_schema(),
      -- 默认 isStudio = false
    })
    assert.is_true(prodGuard:load(10).ok)

    local prodSet = prodGuard:set_testing_value("cannonReloadSeconds", 0.6, 11)
    assert.is_false(prodSet.ok)
    assert.is_false(prodSet.applied)
    assert.are.equal(config_snapshot_guard.REASONS.NOT_IN_STUDIO, prodSet.reason)
    assert.are.equal(0, prodService._calls.setTesting)
    assert.are.equal(2.0, prodGuard:get_value("cannonReloadSeconds"))
    assert.are.equal(1, prodGuard:get_active_snapshot().version)

    local prodClear = prodGuard:clear_testing_value("cannonReloadSeconds", 12)
    assert.is_false(prodClear.ok)
    assert.are.equal(config_snapshot_guard.REASONS.NOT_IN_STUDIO, prodClear.reason)
    assert.are.equal(0, prodService._calls.clearTesting)

    -- 试玩模式：覆盖、校验越界拦截、覆盖期后台热更其他键、清除后恢复最新已发布值
    local studioService = make_fake_config_service({
      configVersion = 1,
      cannonReloadSeconds = 2.0,
      bountyMultiplier = 1.0,
      reviveBaseSeconds = 10,
    }, { isStudio = true })
    local studioGuard = config_snapshot_guard.new({
      configService = studioService,
      schema = make_combat_config_schema(),
      isStudio = true,
    })
    assert.is_true(studioGuard:load(20).ok)

    local changedEvents = {}
    studioService._snapshots[1]:GetValueChangedSignal("cannonReloadSeconds"):Connect(function(newVal, oldVal)
      changedEvents[#changedEvents + 1] = { newVal = newVal, oldVal = oldVal }
    end)

    -- 非法越界测试值必须被拒，防止试玩打爆数值不变式
    local badOverride = studioGuard:set_testing_value("cannonReloadSeconds", 0.01, 21)
    assert.is_false(badOverride.ok)
    assert.is_false(badOverride.applied)
    assert.are.equal(config_snapshot_guard.REASONS.VALIDATION_FAILED, badOverride.reason)
    assert.are.equal(2.0, studioGuard:get_value("cannonReloadSeconds"))

    local badKey = studioGuard:set_testing_value("unknownKey", 123, 21)
    assert.is_false(badKey.ok)
    assert.are.equal(config_snapshot_guard.REASONS.INVALID_KEY, badKey.reason)

    -- 合法覆盖生效
    local okSet = studioGuard:set_testing_value("cannonReloadSeconds", 0.75, 22)
    assert.is_true(okSet.ok)
    assert.is_true(okSet.applied)
    assert.are.equal(2, okSet.snapshot.version)
    assert.are.equal(0.75, studioGuard:get_value("cannonReloadSeconds"))
    assert.are.same({ "cannonReloadSeconds" }, studioGuard:get_stats().testingOverrideKeys)
    assert.are.equal(1, #changedEvents)
    assert.are.equal(0.75, changedEvents[1].newVal)

    -- 覆盖期间后台发布了新配置：bountyMultiplier -> 2.2，cannonReloadSeconds -> 1.6
    studioService:publish_backend_update({
      configVersion = 2,
      cannonReloadSeconds = 1.6,
      bountyMultiplier = 2.2,
      reviveBaseSeconds = 12,
    })
    local refreshed = studioGuard:refresh(25)
    assert.is_true(refreshed.ok)
    -- 未被覆盖的键拿到最新已发布值，被试玩覆盖的键继续保持测试值 0.75
    assert.are.equal(2.2, studioGuard:get_value("bountyMultiplier"))
    assert.are.equal(0.75, studioGuard:get_value("cannonReloadSeconds"))

    -- 清除测试覆盖后，立刻恢复为后台最新已发布值 1.6（而非旧值 2.0）
    local cleared = studioGuard:clear_testing_value("cannonReloadSeconds", 30)
    assert.is_true(cleared.ok)
    assert.is_true(cleared.applied)
    assert.are.equal(1.6, studioGuard:get_value("cannonReloadSeconds"))
    assert.are.equal(2.2, studioGuard:get_value("bountyMultiplier"))
    assert.are.same({}, studioGuard:get_stats().testingOverrideKeys)
    assert.are.equal(2, #changedEvents)
    assert.are.equal(1.6, changedEvents[2].newVal)

    -- 批量清除多个试玩覆盖
    assert.is_true(studioGuard:set_testing_value("bountyMultiplier", 3.5, 31).ok)
    assert.is_true(studioGuard:set_testing_value("reviveBaseSeconds", 20, 32).ok)
    local clearedAll = studioGuard:clear_all_testing_values(33)
    assert.is_true(clearedAll.ok)
    assert.are.same({ "bountyMultiplier", "reviveBaseSeconds" }, clearedAll.clearedKeys)
    assert.are.equal(2.2, studioGuard:get_value("bountyMultiplier"))
    assert.are.equal(12, studioGuard:get_value("reviveBaseSeconds"))
  end)

  it("在途齐射与已发生阵亡锁定原快照版本，不受后续热更、试玩覆盖、失败或配置回退影响", function()
    local service = make_fake_config_service({
      configVersion = 1,
      cannonReloadSeconds = 2.0,
      bountyMultiplier = 1.0,
      reviveBaseSeconds = 10,
    }, { isStudio = true })

    local guard = config_snapshot_guard.new({
      configService = service,
      schema = make_combat_config_schema(),
      isStudio = true,
    })
    assert.is_true(guard:load(100).ok)

    -- V1 时刻：发射在途齐射 salvo_alpha，并冻结阵亡 death_beta
    local salvoA = guard:lock_salvo("salvo_alpha", { attackerId = "p1", hullTier = 4 }, 101)
    assert.is_true(salvoA.ok)
    assert.are.equal(1, salvoA.handle.lockedAtVersion)
    assert.are.equal(1, salvoA.handle.configVersion)

    local deathB = guard:lock_death("death_beta", { victimId = "p2", hitOrder = 7 }, 102)
    assert.is_true(deathB.ok)
    assert.are.equal(1, deathB.handle.lockedAtVersion)
    assert.are.equal(1, deathB.handle.configVersion)

    -- 重复锁定同一编号拒绝覆写
    local dupSalvo = guard:lock_salvo("salvo_alpha", { attackerId = "p1_new" }, 103)
    assert.is_false(dupSalvo.ok)
    assert.are.equal(config_snapshot_guard.REASONS.SALVO_ALREADY_LOCKED, dupSalvo.reason)
    assert.are.equal(salvoA.handle, dupSalvo.handle)

    local dupDeath = guard:lock_death("death_beta", { victimId = "p2_new" }, 103)
    assert.is_false(dupDeath.ok)
    assert.are.equal(config_snapshot_guard.REASONS.DEATH_ALREADY_LOCKED, dupDeath.reason)
    assert.are.equal(deathB.handle, dupDeath.handle)

    -- 热更至 V2 并发射新齐射 salvo_gamma
    service:publish_backend_update({
      configVersion = 2,
      cannonReloadSeconds = 1.4,
      bountyMultiplier = 2.5,
      reviveBaseSeconds = 15,
    })
    assert.is_true(guard:refresh(110).ok)
    local salvoG = guard:lock_salvo("salvo_gamma", { attackerId = "p3" }, 111)
    assert.is_true(salvoG.ok)
    assert.are.equal(2, salvoG.handle.lockedAtVersion)

    -- 依次经历试玩覆盖、清除、刷新失败与后台回退配置
    assert.is_true(guard:set_testing_value("bountyMultiplier", 4.5, 112).ok)
    assert.is_true(guard:clear_testing_value("bountyMultiplier", 113).ok)
    service._faults.failNextRefresh = "transient_network_drop"
    assert.is_false(guard:refresh(114).ok)
    service:publish_backend_update({
      configVersion = 1,
      cannonReloadSeconds = 2.0,
      bountyMultiplier = 1.0,
      reviveBaseSeconds = 10,
    })
    assert.is_true(guard:refresh(115).ok)

    -- 全部已锁定在途齐射与未决阵亡严格保持原冻结快照值与版本号
    assert.are.equal(1, guard:get_salvo_snapshot("salvo_alpha").lockedAtVersion)
    assert.are.equal(2.0, guard:get_salvo_value("salvo_alpha", "cannonReloadSeconds"))
    assert.are.equal(1.0, guard:get_salvo_value("salvo_alpha", "bountyMultiplier"))

    assert.are.equal(1, guard:get_death_snapshot("death_beta").lockedAtVersion)
    assert.are.equal(10, guard:get_death_value("death_beta", "reviveBaseSeconds"))
    assert.are.equal(1.0, guard:get_death_value("death_beta", "bountyMultiplier"))

    assert.are.equal(2, guard:get_salvo_snapshot("salvo_gamma").lockedAtVersion)
    assert.are.equal(1.4, guard:get_salvo_value("salvo_gamma", "cannonReloadSeconds"))
    assert.are.equal(2.5, guard:get_salvo_value("salvo_gamma", "bountyMultiplier"))

    -- 释放句柄计数归零
    assert.are.equal(2, guard:get_stats().activeSalvoLockCount)
    assert.are.equal(1, guard:get_stats().activeDeathLockCount)
    assert.is_true(guard:release_salvo("salvo_alpha"))
    assert.is_false(guard:release_salvo("salvo_alpha"))
    assert.is_nil(guard:get_salvo_snapshot("salvo_alpha"))
    assert.is_true(guard:release_salvo("salvo_gamma"))
    assert.is_true(guard:release_death("death_beta"))
    assert.are.equal(0, guard:get_stats().activeSalvoLockCount)
    assert.are.equal(0, guard:get_stats().activeDeathLockCount)
  end)

  it("配置回退兼容校验与跨字段不变式守卫拦截不兼容切换，并保护在途锁定句柄与支持自动刷新", function()
    local service = make_fake_config_service({
      configVersion = 2,
      cannonReloadSeconds = 2.0,
      bountyMultiplier = 2.0,
      reviveBaseSeconds = 12,
    })

    local guard = config_snapshot_guard.new({
      configService = service,
      schema = make_combat_config_schema(),
      autoRefreshOnUpdate = true,
      compatibilityValidator = function(candidate, _previous)
        if candidate.cannonReloadSeconds * candidate.bountyMultiplier > 6.0 then
          return false, "bounty_dps_budget_exceeded"
        end
        return true
      end,
    })
    assert.is_true(guard:load(200).ok)
    assert.is_true(guard:lock_salvo("salvo_v2", { attackerId = "p9" }, 201).ok)
    assert.is_true(guard:lock_death("death_v2", { victimId = "p8" }, 202).ok)

    -- 回退至兼容的 V1 候选配置：通过并报告仍在途的锁定版本
    local okRollback = guard:check_rollback_compatibility({
      configVersion = 1,
      cannonReloadSeconds = 2.0,
      bountyMultiplier = 1.0,
      reviveBaseSeconds = 10,
    })
    assert.is_true(okRollback.ok)
    assert.is_true(okRollback.locksPreserved)
    assert.are.equal(1, okRollback.activeSalvoLockCount)
    assert.are.equal(1, okRollback.activeDeathLockCount)
    assert.are.same({ 1 }, okRollback.inFlightVersions)
    assert.are.equal(1, okRollback.validatedValues.configVersion)

    -- 回退至违反跨字段不变式的配置：被明确拒绝
    local badCompat = guard:check_rollback_compatibility({
      configVersion = 1,
      cannonReloadSeconds = 3.0,
      bountyMultiplier = 3.0, -- 3.0 * 3.0 = 9.0 > 6.0
      reviveBaseSeconds = 10,
    })
    assert.is_false(badCompat.ok)
    assert.are.equal(config_snapshot_guard.REASONS.COMPATIBILITY_FAILED, badCompat.reason)
    assert.are.equal("bounty_dps_budget_exceeded", badCompat.error)

    -- 后台推送违反跨字段不变式的更新：autoRefreshOnUpdate 自动触发刷新但被拒，仍保留 V2
    service:publish_backend_update({
      configVersion = 3,
      cannonReloadSeconds = 4.0,
      bountyMultiplier = 2.0,
      reviveBaseSeconds = 12,
    })
    assert.are.equal(1, guard:get_active_snapshot().version)
    assert.are.equal(2, guard:get_value("configVersion"))
    assert.is_true(guard:get_stats().usingLastKnownGood)

    -- 后台推送合规回退配置 V1：autoRefreshOnUpdate 自动完成切换，而在途锁仍维持 V2
    service:publish_backend_update({
      configVersion = 1,
      cannonReloadSeconds = 2.0,
      bountyMultiplier = 1.0,
      reviveBaseSeconds = 10,
    })
    assert.are.equal(2, guard:get_active_snapshot().version)
    assert.are.equal(1, guard:get_value("configVersion"))
    assert.are.equal(2.0, guard:get_salvo_value("salvo_v2", "bountyMultiplier"))
    assert.are.equal(12, guard:get_death_value("death_v2", "reviveBaseSeconds"))
  end)

  it("重入刷新阻断、嵌套表值递归冻结与刷新失败不污染已发布基线", function()
    local service = make_fake_config_service({
      configVersion = 1,
      cannonReloadSeconds = 2.0,
      bountyMultiplier = 1.0,
      reviveBaseSeconds = 10,
      tierWeights = { low = 1, high = 3 },
    }, { isStudio = true })

    local schema = make_combat_config_schema()
    schema.tierWeights = { type = "table", required = true, default = { low = 1, high = 2 } }

    local reentrantResult = nil
    local guard
    guard = config_snapshot_guard.new({
      configService = service,
      schema = schema,
      isStudio = function()
        return true
      end,
      onSnapshotChanged = function(newSnap, oldSnap)
        if oldSnap ~= nil and newSnap.version == 2 then
          reentrantResult = guard:refresh(305)
        end
      end,
    })

    assert.is_true(guard:load(300).ok)
    local snapV1 = guard:get_active_snapshot()
    local lock = guard:lock_salvo("salvo_nested", { nested = { tag = "v1" } }, 301)
    assert.is_true(lock.ok)
    -- 锁定句柄直接共享原不可变快照引用且深层字段不可篡改
    assert.are.equal(snapV1, lock.handle.snapshot)
    local nestedMutateOk = pcall(function()
      lock.handle.snapshot.values.tierWeights.high = 999
    end)
    assert.is_false(nestedMutateOk)
    assert.are.equal(3, guard:get_salvo_value("salvo_nested", "tierWeights").high)

    -- 刷新回调内尝试重入 refresh 必须被阻断且不死锁
    service:publish_backend_update({
      configVersion = 2,
      cannonReloadSeconds = 1.8,
      bountyMultiplier = 1.5,
      reviveBaseSeconds = 11,
      tierWeights = { low = 2, high = 4 },
    })
    assert.is_true(guard:refresh(304).ok)
    assert.is_not_nil(reentrantResult)
    assert.is_false(reentrantResult.ok)
    assert.are.equal(config_snapshot_guard.REASONS.REFRESH_IN_PROGRESS, reentrantResult.reason)
    -- 锁复位后下一次正常刷新可继续工作
    service:publish_backend_update({
      configVersion = 3,
      cannonReloadSeconds = 1.5,
      bountyMultiplier = 1.5,
      reviveBaseSeconds = 11,
      tierWeights = { low = 2, high = 5 },
    })
    assert.is_true(guard:refresh(310).ok)
    assert.are.equal(5, guard:get_value("tierWeights").high)
    assert.are.equal(3, guard:get_salvo_value("salvo_nested", "tierWeights").high)
  end)
end)
