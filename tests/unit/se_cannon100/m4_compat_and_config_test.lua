local profile_schema = require("server.rules.profile_schema")
local schema_compat = require("common.domain.schema_compat")
local config_snapshot_guard = require("server.rules.config_snapshot_guard")
local ordered_signal = require("tests.support.ordered_signal")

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

local function make_valid_v3_profile()
  local profile = make_valid_v2_profile()
  profile.schemaVersion = 3
  profile.activity = {
    schemaVersion = 1,
    grantedTotals = {
      diamonds = 0,
      beri = 0,
    },
    signIn = {
      claimedDays = 0,
      lastClaimDayIndex = nil,
      lastClaimDayKey = nil,
      claimedByDayKey = {},
      claimedHistory = {},
    },
    dailyShare = {
      claimedByDayKey = {},
      claimedCount = 0,
    },
    permanentTasks = {
      claimed = {
        like = false,
        favorite = false,
        subscribe = false,
      },
      pendingVerification = {},
    },
    invite = {
      highestObservedCount = 0,
      claimedThresholds = {},
      totalGrantedDiamonds = 0,
    },
    fanClub = {
      claimedHighestLevel = 0,
      highestObservedLevel = 0,
      totalGrantedBeri = 0,
      pendingVerification = nil,
    },
  }
  profile.historyRank = {
    revision = 7,
    dirtyBoards = {},
    boardRevisions = {
      max_bounty = 7,
      net_kills = 7,
      total_bounty = 7,
    },
    syncedRevisions = {
      max_bounty = 7,
      net_kills = 7,
      total_bounty = 7,
    },
  }
  return profile
end

describe("common.domain.schema_compat (旧档四态兼容与保护)", function()
  it("当前完整 v3 主档通过迁移保持幂等，不修改原表并保留未知扩展字段", function()
    local source = make_valid_v3_profile()
    source.seasonPass = { season = 3, level = 12 }
    source.historyStats = { revision = 9, netKills = 4 }

    local first = schema_compat.migrate_profile(source)
    assert.is_true(first.ok, tostring(first.reason))
    assert.are.equal(schema_compat.PROFILE_STATES.CURRENT, first.state)
    assert.is_true(first.allowOverwrite)
    assert.is_false(first.recoveryProtected)
    assert.are.equal(schema_compat.RECOVERY_STATES.NONE, first.recoveryState)
    assert.is_false(first.changed)
    assert.is_false(first.migrated)
    assert.are.equal(3, first.sourceSchemaVersion)
    assert.are.equal(3, first.targetSchemaVersion)
    assert.are.equal(3, first.supportedSchemaVersion)
    assert.are.same({}, first.repairedFields)
    assert.are.same({ "historyStats", "seasonPass" }, first.preservedUnknownFields)
    assert.are.same(source, first.profile)
    assert.is_not.equal(source, first.profile)

    -- 严格幂等：对迁移结果再跑一次完全等价
    local second = schema_compat.migrate_profile(first.profile)
    assert.is_true(second.ok)
    assert.are.equal(schema_compat.PROFILE_STATES.CURRENT, second.state)
    assert.is_false(second.changed)
    assert.are.same(first.profile, second.profile)
  end)

  it("未知新版档（schemaVersion=4 高于当前支持版本 3）严格拒绝覆写并输出恢复态保护信号", function()
    local futureProfile = make_valid_v3_profile()
    futureProfile.schemaVersion = 4
    futureProfile.futureSeasonData = { season = 4, rankPoints = 1880 }

    local result = schema_compat.migrate_profile(futureProfile)
    assert.is_false(result.ok)
    assert.are.equal(schema_compat.PROFILE_STATES.UNKNOWN_FUTURE, result.state)
    assert.is_false(result.allowOverwrite)
    assert.is_true(result.recoveryProtected)
    assert.are.equal(schema_compat.RECOVERY_STATES.RECOVERING, result.recoveryState)
    assert.are.equal(schema_compat.REASONS.UNSUPPORTED_SCHEMA_VERSION, result.reason)
    assert.is_nil(result.profile)
    assert.are.equal(4, result.sourceSchemaVersion)
    assert.are.equal(3, result.supportedSchemaVersion)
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

    local missingLease = make_valid_v3_profile()
    missingLease.lease = nil
    local leaseRes = schema_compat.migrate_profile(missingLease)
    assert.is_false(leaseRes.ok)
    assert.are.equal(schema_compat.PROFILE_STATES.CORRUPTED, leaseRes.state)
    assert.is_false(leaseRes.allowOverwrite)
    assert.is_true(leaseRes.recoveryProtected)
    assert.are.equal(schema_compat.RECOVERY_STATES.RECOVERING, leaseRes.recoveryState)
    assert.is_nil(leaseRes.profile)
    assert.are.same(missingLease, leaseRes.originalSnapshot)

    local missingProcessedOps = make_valid_v3_profile()
    missingProcessedOps.processedOps = nil
    local opsRes = schema_compat.migrate_profile(missingProcessedOps)
    assert.is_false(opsRes.ok)
    assert.are.equal(schema_compat.PROFILE_STATES.CORRUPTED, opsRes.state)
    assert.is_false(opsRes.allowOverwrite)
    assert.is_true(opsRes.recoveryProtected)
    assert.is_nil(opsRes.profile)
  end)

  it("旧版 v1 主档安全升级至 v3，补齐 activity/historyRank，归一 SE __count 与浮点整型并保持二次迁移幂等", function()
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
    assert.is_true(res.ok, tostring(res.reason))
    assert.are.equal(schema_compat.PROFILE_STATES.LEGACY, res.state)
    assert.is_true(res.allowOverwrite)
    assert.is_false(res.recoveryProtected)
    assert.are.equal(schema_compat.RECOVERY_STATES.NONE, res.recoveryState)
    assert.is_true(res.changed)
    assert.is_true(res.migrated)
    assert.are.equal(1, res.sourceSchemaVersion)
    assert.are.equal(3, res.targetSchemaVersion)
    assert.are.same({ "customBlob", "seasonBanner" }, res.preservedUnknownFields)

    -- 绝不原地修改入参
    assert.are.same(legacyBefore, legacy)

    local p = res.profile
    assert.are.equal(3, p.schemaVersion)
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

    -- v3 正式 activity 与 historyRank 初始化（kills=1, deaths=1 -> net_kills=0 不脏；max_bounty=90, total_bounty=70 标脏）
    assert.are.equal(1, p.activity.schemaVersion)
    assert.is_nil(p.activity.wallet)
    assert.are.same({ diamonds = 0, beri = 0 }, p.activity.grantedTotals)
    assert.are.equal(0, p.activity.signIn.claimedDays)
    assert.are.same({ like = false, favorite = false, subscribe = false }, p.activity.permanentTasks.claimed)
    assert.are.equal(4, p.historyRank.revision)
    assert.are.same({ max_bounty = true, total_bounty = true }, p.historyRank.dirtyBoards)
    assert.are.same({ max_bounty = 4, net_kills = 0, total_bounty = 4 }, p.historyRank.boardRevisions)
    assert.are.same({ max_bounty = 0, net_kills = 0, total_bounty = 0 }, p.historyRank.syncedRevisions)

    local validV1ToV3, errV1ToV3 = profile_schema.validate_profile(p)
    assert.is_true(validV1ToV3, tostring(errV1ToV3))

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

  it("旧版 v2 主档安全升级至 v3，补齐 activity 与 historyRank 并与 profile_schema.upgrade_profile 对齐", function()
    local v2 = make_valid_v2_profile()
    v2.customTag = "v2_keep"

    local res = schema_compat.migrate_profile(v2)
    assert.is_true(res.ok, tostring(res.reason))
    assert.are.equal(schema_compat.PROFILE_STATES.LEGACY, res.state)
    assert.is_true(res.changed)
    assert.is_true(res.migrated)
    assert.are.equal(2, res.sourceSchemaVersion)
    assert.are.equal(3, res.targetSchemaVersion)
    assert.are.same({ "customTag" }, res.preservedUnknownFields)

    local upgraded, upgradeErr = profile_schema.upgrade_profile(v2)
    assert.is_table(upgraded, tostring(upgradeErr))

    local p = res.profile
    assert.are.equal(3, p.schemaVersion)
    assert.is_nil(p.activity.wallet)
    assert.are.same(upgraded.activity, p.activity)
    assert.are.same(upgraded.historyRank, p.historyRank)
    assert.are.equal(7, p.historyRank.revision)
    assert.are.same({ max_bounty = true, net_kills = true, total_bounty = true }, p.historyRank.dirtyBoards)
    assert.are.same({ max_bounty = 7, net_kills = 7, total_bounty = 7 }, p.historyRank.boardRevisions)
    assert.are.same({ max_bounty = 0, net_kills = 0, total_bounty = 0 }, p.historyRank.syncedRevisions)
    assert.are.equal("v2_keep", p.customTag)

    local validOk, validErr = profile_schema.validate_profile(p)
    assert.is_true(validOk, tostring(validErr))

    -- 二次迁移幂等
    local second = schema_compat.migrate_profile(p)
    assert.is_true(second.ok)
    assert.are.equal(schema_compat.PROFILE_STATES.CURRENT, second.state)
    assert.is_false(second.changed)
    assert.are.same(p, second.profile)

    -- 缺 statistics 的 v2 档升级至 v3 同样派生统计与 historyRank
    local v2NoStats = make_valid_v2_profile()
    v2NoStats.statistics = nil
    local resNoStats = schema_compat.migrate_profile(v2NoStats)
    assert.is_true(resNoStats.ok, tostring(resNoStats.reason))
    local upNoStats = assert(profile_schema.upgrade_profile(v2NoStats))
    assert.are.same(upNoStats.statistics, resNoStats.profile.statistics)
    assert.are.same(upNoStats.historyRank, resNoStats.profile.historyRank)
  end)

  it("缺字段 v3 主档安全补齐非关键子域（含缺 activity/historyRank 及其子字段），且 classify_profile 一致", function()
    local partial = make_valid_v3_profile()
    partial.reviveCounts = nil
    partial.statistics = {
      entry = { kills = 0, deaths = 0, bestStreak = 0, maxBounty = 0, bountyEarned = 0 },
    }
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
    partial.activity = nil
    partial.historyRank = nil
    partial.seasonBadge = { rank = 1 }

    local cls = schema_compat.classify_profile(partial)
    assert.is_true(cls.ok, tostring(cls.reason))
    assert.are.equal(schema_compat.PROFILE_STATES.MISSING_FIELDS, cls.state)
    assert.is_true(cls.allowOverwrite)
    assert.is_false(cls.recoveryProtected)
    assert.is_true(#cls.missingFields > 0)

    local res = schema_compat.migrate_profile(partial)
    assert.is_true(res.ok, tostring(res.reason))
    assert.are.equal(schema_compat.PROFILE_STATES.MISSING_FIELDS, res.state)
    assert.is_true(res.allowOverwrite)
    assert.is_false(res.recoveryProtected)
    assert.is_true(res.changed)
    assert.is_false(res.migrated)
    assert.are.same({ "seasonBadge" }, res.preservedUnknownFields)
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
    assert.are.equal(1, p.activity.schemaVersion)
    assert.is_nil(p.activity.wallet)
    assert.are.equal(7, p.historyRank.revision)
    assert.is_true(p.historyRank.dirtyBoards.max_bounty)
    assert.is_true(p.historyRank.dirtyBoards.net_kills)
    assert.are.same({ rank = 1 }, p.seasonBadge)
    assert.is_true(profile_schema.validate_profile(p))

    -- 再次迁移进入当前态且幂等
    local second = schema_compat.migrate_profile(p)
    assert.is_true(second.ok)
    assert.are.equal(schema_compat.PROFILE_STATES.CURRENT, second.state)
    assert.is_false(second.changed)
    assert.are.same({}, second.repairedFields)

    -- 局部缺失 activity 与 historyRank 子字段补齐（保留已有活动记录）
    local subPartial = make_valid_v3_profile()
    subPartial.activity.grantedTotals = nil
    subPartial.activity.fanClub = nil
    subPartial.activity.permanentTasks.claimed.subscribe = nil
    subPartial.activity.signIn.claimedDays = 1
    subPartial.activity.signIn.claimedByDayKey = { ["2026-12-28"] = true }
    subPartial.activity.signIn.claimedHistory = {
      { dayIndex = 20815, dayKey = "2026-12-28", rewardDiamonds = 100 },
    }
    subPartial.historyRank.dirtyBoards = nil
    subPartial.historyRank.syncedRevisions.total_bounty = nil
    local subRes = schema_compat.migrate_profile(subPartial)
    assert.is_true(subRes.ok, tostring(subRes.reason))
    assert.are.equal(schema_compat.PROFILE_STATES.MISSING_FIELDS, subRes.state)
    assert.are.equal(1, subRes.profile.activity.signIn.claimedDays)
    assert.is_false(subRes.profile.activity.permanentTasks.claimed.subscribe)
    assert.are.same({ diamonds = 0, beri = 0 }, subRes.profile.activity.grantedTotals)
    assert.are.equal(0, subRes.profile.activity.fanClub.claimedHighestLevel)
    assert.are.equal(0, subRes.profile.historyRank.syncedRevisions.total_bounty)
    assert.is_true(subRes.profile.historyRank.dirtyBoards.total_bounty)
    assert.is_nil(subRes.profile.historyRank.dirtyBoards.max_bounty)
    assert.is_true(profile_schema.validate_profile(subRes.profile))
  end)

  it("profile_schema.upgrade_profile 接通缺字段修复：补全当前版、保留未知扩展、不改入参并拒绝未来版与损坏档", function()
    local partial = make_valid_v3_profile()
    partial.activity = nil
    partial.historyRank = nil
    partial.seasonBadge = { rank = 1 }
    partial.growth.seasonMarker = { keep = "nested" }
    local before = schema_compat.deep_copy(partial)

    local upgraded, err = profile_schema.upgrade_profile(partial)
    assert.is_table(upgraded, tostring(err))
    assert.are.equal(profile_schema.SCHEMA_VERSION, upgraded.schemaVersion)
    assert.is_table(upgraded.activity)
    assert.is_table(upgraded.historyRank)
    assert.is_true(profile_schema.validate_profile(upgraded))
    assert.are.same({ rank = 1 }, upgraded.seasonBadge)
    assert.are.same({ keep = "nested" }, upgraded.growth.seasonMarker)
    assert.is_true(schema_compat.deep_equals(before, partial))
    assert.is_nil(partial.activity)
    assert.is_nil(partial.historyRank)

    local future = make_valid_v3_profile()
    future.schemaVersion = profile_schema.SCHEMA_VERSION + 1
    future.seasonBadge = { rank = 99 }
    local futureBefore = schema_compat.deep_copy(future)
    local futureUpgraded, futureReason = profile_schema.upgrade_profile(future)
    assert.is_nil(futureUpgraded)
    assert.are.equal("unsupported_schema_version", futureReason)
    assert.is_true(schema_compat.deep_equals(futureBefore, future))

    local corrupted = make_valid_v3_profile()
    corrupted.growth.level = 0
    corrupted.wallet = "corrupted"
    local corruptedBefore = schema_compat.deep_copy(corrupted)
    local corruptedUpgraded, corruptedReason = profile_schema.upgrade_profile(corrupted)
    assert.is_nil(corruptedUpgraded)
    assert.is_string(corruptedReason)
    assert.is_true(schema_compat.deep_equals(corruptedBefore, corrupted))
  end)

  it("v3 activity 与 historyRank 的 SE 浮点整化、claimedHistory __count 剥离与 invite 字符串档位键归整", function()
    local seRecord = make_valid_v3_profile()
    seRecord.schemaVersion = 3.0
    seRecord.activity = {
      schemaVersion = 1.0,
      grantedTotals = { diamonds = 2740.0, beri = 300.0 },
      signIn = {
        claimedDays = 1.0,
        lastClaimDayIndex = 20815.0,
        lastClaimDayKey = "2026-12-28",
        claimedByDayKey = { ["2026-12-28"] = true },
        claimedHistory = {
          { dayIndex = 20815.0, dayKey = "2026-12-28", rewardDiamonds = 100.0 },
          __count = 1,
        },
      },
      dailyShare = {
        claimedByDayKey = {
          ["2026-12-28"] = { dayIndex = 20815.0, mapId = "m4_map", rewardDiamonds = 100.0 },
        },
        claimedCount = 1.0,
      },
      permanentTasks = {
        claimed = { like = true, favorite = false, subscribe = false },
        pendingVerification = {},
      },
      invite = {
        highestObservedCount = 5.0,
        claimedThresholds = { ["1"] = true, ["3"] = true, ["5"] = true },
        totalGrantedDiamonds = 2340.0,
      },
      fanClub = {
        claimedHighestLevel = 3.0,
        highestObservedLevel = 4.0,
        totalGrantedBeri = 300.0,
        pendingVerification = { status = "pending_verification", observedLevel = 4.0 },
      },
    }
    seRecord.historyRank = {
      revision = 7.0,
      dirtyBoards = { net_kills = true },
      boardRevisions = { max_bounty = 7.0, net_kills = 7.0, total_bounty = 7.0 },
      syncedRevisions = { max_bounty = 7.0, net_kills = 5.0, total_bounty = 7.0 },
    }

    local res = schema_compat.migrate_profile(seRecord)
    assert.is_true(res.ok, tostring(res.reason))
    local act = res.profile.activity
    assert.are.equal("integer", math.type(act.schemaVersion))
    assert.are.equal("integer", math.type(act.grantedTotals.diamonds))
    assert.are.equal("integer", math.type(act.grantedTotals.beri))
    assert.are.equal("integer", math.type(act.signIn.claimedDays))
    assert.are.equal("integer", math.type(act.signIn.lastClaimDayIndex))
    assert.is_nil(act.signIn.claimedHistory.__count)
    assert.are.equal("integer", math.type(act.signIn.claimedHistory[1].dayIndex))
    assert.are.equal("integer", math.type(act.signIn.claimedHistory[1].rewardDiamonds))
    assert.are.equal("integer", math.type(act.dailyShare.claimedCount))
    assert.are.equal("integer", math.type(act.invite.highestObservedCount))
    assert.are.equal("integer", math.type(act.invite.totalGrantedDiamonds))
    assert.are.same({ [1] = true, [3] = true, [5] = true }, act.invite.claimedThresholds)
    assert.is_nil(act.invite.claimedThresholds["1"])
    assert.are.equal("integer", math.type(act.fanClub.claimedHighestLevel))
    assert.are.equal("integer", math.type(act.fanClub.highestObservedLevel))
    assert.are.equal("integer", math.type(act.fanClub.totalGrantedBeri))

    local hr = res.profile.historyRank
    assert.are.equal("integer", math.type(hr.revision))
    assert.are.equal("integer", math.type(hr.boardRevisions.max_bounty))
    assert.are.equal("integer", math.type(hr.syncedRevisions.net_kills))

    local validOk, validErr = profile_schema.validate_profile(res.profile)
    assert.is_true(validOk, tostring(validErr))

    -- 空 claimedHistory = { __count = 0 } 正确剥离
    local emptyHist = make_valid_v3_profile()
    emptyHist.activity.signIn.claimedHistory = { __count = 0 }
    local emptyRes = schema_compat.migrate_profile(emptyHist)
    assert.is_true(emptyRes.ok, tostring(emptyRes.reason))
    assert.are.same({}, emptyRes.profile.activity.signIn.claimedHistory)
    assert.is_nil(emptyRes.profile.activity.signIn.claimedHistory.__count)
  end)

  it("业务子域类型损坏或越界（含 v3 activity/historyRank 非法态）拒绝覆写并停在恢复态", function()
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
      {
        name = "v3 activity schemaVersion 非 1",
        mutate = function(p)
          p.activity.schemaVersion = 2
        end,
      },
      {
        name = "v3 activity.signIn.claimedDays 超上限 8",
        mutate = function(p)
          p.activity.signIn.claimedDays = 8
        end,
      },
      {
        name = "v3 activity.signIn.claimedHistory 长度与 claimedDays 不符",
        mutate = function(p)
          p.activity.signIn.claimedDays = 1
          p.activity.signIn.claimedHistory = {}
        end,
      },
      {
        name = "v3 activity.permanentTasks.claimed.like 非布尔",
        mutate = function(p)
          p.activity.permanentTasks.claimed.like = 1
        end,
      },
      {
        name = "v3 activity.permanentTasks.pendingVerification.subscribe 非表",
        mutate = function(p)
          p.activity.permanentTasks.pendingVerification.subscribe = "invalid"
        end,
      },
      {
        name = "v3 activity.dailyShare.claimedCount 为负",
        mutate = function(p)
          p.activity.dailyShare.claimedCount = -1
        end,
      },
      {
        name = "v3 activity.invite.highestObservedCount 非整数",
        mutate = function(p)
          p.activity.invite.highestObservedCount = 1.5
        end,
      },
      {
        name = "v3 activity.fanClub.claimedHighestLevel 为负",
        mutate = function(p)
          p.activity.fanClub.claimedHighestLevel = -1
        end,
      },
      {
        name = "v3 historyRank.revision 超过主档 revision",
        mutate = function(p)
          p.historyRank.revision = p.revision + 1
        end,
      },
      {
        name = "v3 historyRank.boardRevisions 超出 historyRank.revision",
        mutate = function(p)
          p.historyRank.boardRevisions.max_bounty = p.historyRank.revision + 1
        end,
      },
      {
        name = "v3 historyRank.syncedRevisions 超过 boardRevisions",
        mutate = function(p)
          p.historyRank.boardRevisions.net_kills = 5
          p.historyRank.syncedRevisions.net_kills = 6
        end,
      },
      {
        name = "v3 historyRank.dirtyBoards 与修订差值矛盾",
        mutate = function(p)
          p.historyRank.syncedRevisions.total_bounty = 3
          p.historyRank.dirtyBoards.total_bounty = nil
        end,
      },
    }

    for _, case in ipairs(cases) do
      local bad = make_valid_v3_profile()
      case.mutate(bad)
      local res = schema_compat.migrate_profile(bad)
      assert.is_false(res.ok, case.name)
      assert.are.equal(schema_compat.PROFILE_STATES.CORRUPTED, res.state, case.name)
      assert.is_false(res.allowOverwrite, case.name)
      assert.is_true(res.recoveryProtected, case.name)
      assert.are.equal(schema_compat.RECOVERY_STATES.RECOVERING, res.recoveryState, case.name)
      assert.is_nil(res.profile, case.name)
      assert.are.same(bad, res.originalSnapshot, case.name)
      -- 与 profile_schema.validate_profile 对 v3 损坏档的拒绝结果保持一致
      local psOk = profile_schema.validate_profile(bad)
      assert.is_false(psOk, "profile_schema 亦应拒绝: " .. case.name)
    end
  end)

  it("上一版本构建兼容读取契约：同 v3 带未知扩展字段透传保留、单调补发验收、v2 读 v3 与 v3 读 v4 拒绝覆写", function()
    local upgradedV3 = make_valid_v3_profile()
    upgradedV3.seasonPass = { season = 4, points = 500 }
    upgradedV3.historyStats = { revision = 15, netKills = 12 }
    upgradedV3.activity.futureBonus = { enabled = true }
    upgradedV3.activity.signIn.extraSignTag = "keep_sign_in"
    upgradedV3.historyRank.extraRankTag = "keep_rank"
    upgradedV3.wallet.eventCurrency = 99
    upgradedV3.entitlements.vipMeta = { tier = 2, badge = "founder" }
    upgradedV3.lease.clusterTag = "cn_east_1"
    upgradedV3.isolation.regionTag = "east"
    upgradedV3.statistics.seasonTag = "s2"
    upgradedV3.statistics.history.extraScore = 77
    upgradedV3.pendingDeath = {
      deathId = "pd_compat_1",
      status = "pending",
      level = 3,
      xpQuarters = 80,
      skills = { 1, 2, 27 },
      choices = {},
      frozenBounty = 120,
      postDeathRewards = {},
      pauseReasons = {},
      customPendingTag = "keep_pending",
    }
    upgradedV3.revivalSpawn = {
      deathId = "death_0",
      voyageId = "voyage_2",
      settlementMode = "normal",
      spawnedConfirmed = true,
      committedAtSeconds = 905,
      shieldDurationSeconds = 5,
      customSpawnTag = "keep_spawn",
    }
    upgradedV3.deathHistory[1].customHistoryTag = "keep_history"
    upgradedV3.reconciliation.incomingKills = {
      {
        deathId = "d_rec_1",
        status = "clue_pending",
        victimAccountKey = "v_1",
        killerAccountKey = "acc_player_1001",
        hitOrder = 5,
        beri = 120,
        xpQuarters = 400,
      },
    }
    upgradedV3.reconciliation.outgoingDeaths = {
      {
        deathId = "d_out_1",
        status = "reward_pending",
        victimAccountKey = "acc_player_1001",
        killerAccountKey = "k_1",
        hitOrder = 2,
        beri = 90,
        xpQuarters = 300,
      },
    }

    -- 契约 A：同 v3 构建（默认 previousSupportedVersion = 3）读带未知顶层与嵌套扩展字段的 v3 档，100% 透传保留
    local passthroughReport = schema_compat.check_previous_build_compatibility(upgradedV3, {
      previousSupportedVersion = 3,
    })
    assert.is_true(passthroughReport.ok, tostring(passthroughReport.reason))
    assert.are.equal("compatible_passthrough", passthroughReport.mode)
    assert.is_true(passthroughReport.allowOverwrite)
    assert.is_false(passthroughReport.recoveryProtected)
    assert.is_true(passthroughReport.unknownFieldsPreserved)
    assert.is_true(passthroughReport.deliveryBasisPreserved)
    assert.are.same(upgradedV3.seasonPass, passthroughReport.profile.seasonPass)
    assert.are.same({ enabled = true }, passthroughReport.profile.activity.futureBonus)
    assert.are.equal("keep_sign_in", passthroughReport.profile.activity.signIn.extraSignTag)
    assert.are.equal("keep_rank", passthroughReport.profile.historyRank.extraRankTag)
    assert.are.equal("east", passthroughReport.profile.isolation.regionTag)
    assert.are.equal("s2", passthroughReport.profile.statistics.seasonTag)
    assert.are.equal(77, passthroughReport.profile.statistics.history.extraScore)
    assert.are.equal("keep_pending", passthroughReport.profile.pendingDeath.customPendingTag)
    assert.are.equal("keep_spawn", passthroughReport.profile.revivalSpawn.customSpawnTag)
    assert.are.equal("keep_history", passthroughReport.profile.deathHistory[1].customHistoryTag)

    -- 契约 A2：同 v3 构建对扩展档执行合法单调补发写入，兼容检查通过
    local afterGrant = schema_compat.deep_copy(passthroughReport.profile, false)
    afterGrant.revision = afterGrant.revision + 1
    afterGrant.wallet.diamondBalance = afterGrant.wallet.diamondBalance + 100
    afterGrant.processedOps["repair:pay:dlv_3"] = { opId = "repair:pay:dlv_3", status = "committed" }
    afterGrant.entitlements.creditedCounts.diamond_100 = 3
    afterGrant.entitlements.creditedCounts["diamond_100:10001"] = 3
    afterGrant.entitlements.deliveryEvidence.diamond_100.deliveries.dlv_3 = { deliveryId = "dlv_3", units = 1 }
    afterGrant.entitlements.deliveryEvidence.diamond_100.versions["10001"] = 3
    afterGrant.reconciliation.incomingKills[1].status = "credited"
    afterGrant.reconciliation.incomingKills[2] = {
      deathId = "d_rec_2",
      status = "credited",
      victimAccountKey = "v_2",
      killerAccountKey = "acc_player_1001",
      hitOrder = 8,
      beri = 150,
      xpQuarters = 400,
    }
    afterGrant.reconciliation.outgoingDeaths[1].status = "confirmed"
    local grantReport = schema_compat.check_previous_build_compatibility(upgradedV3, {
      previousSupportedVersion = 3,
      afterRecord = afterGrant,
    })
    assert.is_true(grantReport.ok, tostring(grantReport.reason))
    assert.is_true(grantReport.unknownFieldsPreserved)
    assert.is_true(grantReport.deliveryBasisPreserved)
    assert.are.equal(600, grantReport.profile.wallet.diamondBalance)
    assert.are.equal(3, grantReport.profile.entitlements.creditedCounts.diamond_100)

    -- 契约 B：若写入后丢失未知顶层/嵌套字段（含 activity/historyRank 子域扩展键）或削减交付依据，必须可证伪地失败
    local lostTop = schema_compat.deep_copy(passthroughReport.profile, false)
    lostTop.seasonPass = nil
    local rLostTop = schema_compat.check_previous_build_compatibility(upgradedV3, {
      previousSupportedVersion = 3,
      afterRecord = lostTop,
    })
    assert.is_false(rLostTop.ok)
    assert.is_false(rLostTop.unknownFieldsPreserved)
    assert.are.equal("unknown_fields_lost", rLostTop.reason)

    local lostNestedCases = {
      function(p) p.wallet.eventCurrency = nil end,
      function(p) p.isolation.regionTag = nil end,
      function(p) p.statistics.seasonTag = nil end,
      function(p) p.statistics.history.extraScore = nil end,
      function(p) p.pendingDeath.customPendingTag = nil end,
      function(p) p.revivalSpawn.customSpawnTag = nil end,
      function(p) p.deathHistory[1].customHistoryTag = nil end,
      function(p) p.activity.futureBonus = nil end,
      function(p) p.activity.signIn.extraSignTag = nil end,
      function(p) p.historyRank.extraRankTag = nil end,
    }
    for idx, mutate in ipairs(lostNestedCases) do
      local broken = schema_compat.deep_copy(passthroughReport.profile, false)
      mutate(broken)
      local rep = schema_compat.check_previous_build_compatibility(upgradedV3, {
        previousSupportedVersion = 3,
        afterRecord = broken,
      })
      assert.is_false(rep.ok, "nested unknown loss case #" .. tostring(idx))
      assert.is_false(rep.unknownFieldsPreserved, "nested unknown loss case #" .. tostring(idx))
      assert.are.equal("unknown_fields_lost", rep.reason, "nested unknown loss case #" .. tostring(idx))
    end

    local shrunkCounts = schema_compat.deep_copy(passthroughReport.profile, false)
    shrunkCounts.entitlements.creditedCounts.diamond_100 = 1
    local rShrunk = schema_compat.check_previous_build_compatibility(upgradedV3, {
      previousSupportedVersion = 3,
      afterRecord = shrunkCounts,
    })
    assert.is_false(rShrunk.ok)
    assert.is_false(rShrunk.deliveryBasisPreserved)
    assert.are.equal("delivery_basis_lost", rShrunk.reason)

    local droppedDelivery = schema_compat.deep_copy(passthroughReport.profile, false)
    droppedDelivery.entitlements.deliveryEvidence.diamond_100.deliveries.dlv_1 = nil
    local rDropped = schema_compat.check_previous_build_compatibility(upgradedV3, {
      previousSupportedVersion = 3,
      afterRecord = droppedDelivery,
    })
    assert.is_false(rDropped.ok)
    assert.is_false(rDropped.deliveryBasisPreserved)
    assert.are.equal("delivery_basis_lost", rDropped.reason)

    -- 契约 C1：已升级至 schemaVersion=3 后构建回退至只支持 v2 的旧版，必须拒绝覆写并保护原档
    local rollbackV2ReadV3 = schema_compat.check_previous_build_compatibility(upgradedV3, {
      previousSupportedVersion = 2,
    })
    assert.is_true(rollbackV2ReadV3.ok)
    assert.are.equal("protected_reject_overwrite", rollbackV2ReadV3.mode)
    assert.is_false(rollbackV2ReadV3.allowOverwrite)
    assert.is_true(rollbackV2ReadV3.recoveryProtected)
    assert.are.equal(schema_compat.RECOVERY_STATES.RECOVERING, rollbackV2ReadV3.recoveryState)
    assert.are.equal(schema_compat.REASONS.UNSUPPORTED_SCHEMA_VERSION, rollbackV2ReadV3.reason)
    assert.is_nil(rollbackV2ReadV3.profile)
    assert.are.same(upgradedV3, rollbackV2ReadV3.originalSnapshot)

    -- 契约 C2：未来 schemaVersion=4 档回退至当前 v3 构建，同样拒绝覆写并保护原档
    local upgradedV4 = schema_compat.deep_copy(upgradedV3, false)
    upgradedV4.schemaVersion = 4
    upgradedV4.v4GuildState = { guildId = "g_77", contribution = 500 }
    local rollbackV3ReadV4 = schema_compat.check_previous_build_compatibility(upgradedV4, {
      previousSupportedVersion = 3,
    })
    assert.is_true(rollbackV3ReadV4.ok)
    assert.are.equal("protected_reject_overwrite", rollbackV3ReadV4.mode)
    assert.is_false(rollbackV3ReadV4.allowOverwrite)
    assert.is_true(rollbackV3ReadV4.recoveryProtected)
    assert.are.same(upgradedV4, rollbackV3ReadV4.originalSnapshot)

    -- 契约 C3：上一版本 v2 构建读带未知字段的 v2 档仍能干净透传且不强塞 v3 字段
    local v2WithExtra = make_valid_v2_profile()
    v2WithExtra.futurePreview = { tag = "preview" }
    local v2Report = schema_compat.check_previous_build_compatibility(v2WithExtra, {
      previousSupportedVersion = 2,
    })
    assert.is_true(v2Report.ok, tostring(v2Report.reason))
    assert.are.equal("compatible_passthrough", v2Report.mode)
    assert.is_nil(v2Report.profile.activity)
    assert.is_nil(v2Report.profile.historyRank)
    assert.are.same({ tag = "preview" }, v2Report.profile.futurePreview)

    -- 契约 D：损坏原档不能被误判为正常兼容通过
    local corrupted = schema_compat.deep_copy(upgradedV3, false)
    corrupted.wallet.diamondBalance = -50
    local corruptedReport = schema_compat.check_previous_build_compatibility(corrupted, {
      previousSupportedVersion = 3,
    })
    assert.is_false(corruptedReport.ok)
    assert.are.equal("corrupted_rejected", corruptedReport.mode)
    assert.is_false(corruptedReport.allowOverwrite)
    assert.is_true(corruptedReport.recoveryProtected)
  end)

  it("对齐 profile_schema v3 新建档语义：statistics==nil 为 CURRENT 且不改档，lease.entryId 与浮点整型归一严格一致", function()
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
    assert.are.equal(3, created.schemaVersion)
    local migratedCreated = schema_compat.migrate_profile(created)
    assert.is_true(migratedCreated.ok, tostring(migratedCreated.reason))
    assert.are.equal(schema_compat.PROFILE_STATES.CURRENT, migratedCreated.state)
    assert.is_false(migratedCreated.changed)
    assert.are.same({}, migratedCreated.repairedFields)
    assert.is_nil(migratedCreated.profile.statistics)
    assert.are.same(created.activity, migratedCreated.profile.activity)
    assert.are.same(created.historyRank, migratedCreated.profile.historyRank)
    local validCreated, errCreated = profile_schema.validate_profile(migratedCreated.profile)
    assert.is_true(validCreated, tostring(errCreated))

    -- lease.entryId == "" 仅在 statistics ~= nil 时校验拒绝（与 profile_schema.validate_profile 严格一致）
    local emptyEntryNoStats = schema_compat.deep_copy(created, false)
    emptyEntryNoStats.lease.entryId = ""
    local psOkNoStats = profile_schema.validate_profile(emptyEntryNoStats)
    local scNoStats = schema_compat.migrate_profile(emptyEntryNoStats)
    assert.are.equal(psOkNoStats, scNoStats.ok)

    local emptyEntryWithStats = make_valid_v3_profile()
    emptyEntryWithStats.lease.entryId = ""
    local psOkWithStats = profile_schema.validate_profile(emptyEntryWithStats)
    local scWithStats = schema_compat.migrate_profile(emptyEntryWithStats)
    assert.is_false(psOkWithStats)
    assert.is_false(scWithStats.ok)

    -- 补齐全部 deathHistory 与 reconciliation 浮点整型归一
    local floatRecord = make_valid_v3_profile()
    floatRecord.deathHistory = {
      {
        deathId = "d_float_1",
        settlementMode = "revive_now",
        hitOrder = 4.0,
        receiveSeq = 12.0,
        removedSkill = 10.0,
        spentReviveCount = 1.0,
        beforePenalty = {
          level = 1.0,
          xpQuarters = 40.0,
          retainedSkill = 1.0,
        },
      },
    }
    floatRecord.reconciliation.incomingKills = {
      {
        deathId = "d_float_k",
        status = "credited",
        killerLevel = 5.0,
        victimLevel = 4.0,
        hitOrder = 7.0,
        beri = 200.0,
        xpQuarters = 300.0,
      },
    }
    local normRes = schema_compat.migrate_profile(floatRecord)
    assert.is_true(normRes.ok, tostring(normRes.reason))
    local dh = normRes.profile.deathHistory[1]
    assert.are.equal("integer", math.type(dh.receiveSeq))
    assert.are.equal("integer", math.type(dh.removedSkill))
    assert.are.equal("integer", math.type(dh.spentReviveCount))
    assert.are.equal("integer", math.type(dh.beforePenalty.retainedSkill))
    assert.are.equal("integer", math.type(normRes.profile.reconciliation.incomingKills[1].killerLevel))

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
    assert.is_true(migratedV1.ok, tostring(migratedV1.reason))
    assert.are.equal(3, migratedV1.profile.schemaVersion)
    local validV1, errV1 = profile_schema.validate_profile(migratedV1.profile)
    assert.is_true(validV1, tostring(errV1))
  end)
end)

local function make_signal()
  return ordered_signal()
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

  it("清除试玩覆盖先校验再落底层防状态撕裂，且同值覆盖清除同步更新快照 testingOverrideKeys", function()
    local service = make_fake_config_service({
      configVersion = 1,
      cannonReloadSeconds = 2.0,
      bountyMultiplier = 2.0,
      reviveBaseSeconds = 10,
    }, { isStudio = true })

    local guard = config_snapshot_guard.new({
      configService = service,
      schema = make_combat_config_schema(),
      isStudio = true,
      compatibilityValidator = function(candidate)
        if candidate.cannonReloadSeconds * candidate.bountyMultiplier > 5.0 then
          return false, "budget_exceeded"
        end
        return true
      end,
    })
    assert.is_true(guard:load(10).ok)

    -- 1. 先把 cannonReloadSeconds 压低到 1.0，再把 bountyMultiplier 拉高到 4.0（1.0 * 4.0 = 4.0 合法）
    assert.is_true(guard:set_testing_value("cannonReloadSeconds", 1.0, 11).ok)
    assert.is_true(guard:set_testing_value("bountyMultiplier", 4.0, 12).ok)
    local clearCallsBefore = service._calls.clearTesting

    -- 尝试单独清除 cannonReloadSeconds（恢复为 2.0 后 2.0 * 4.0 = 8.0 > 5.0 违反兼容校验）：
    -- 必须先校验拒绝且绝不调用底层 ClearTestingValue，底层仍保留 1.0
    local badClear = guard:clear_testing_value("cannonReloadSeconds", 13)
    assert.is_false(badClear.ok)
    assert.are.equal(config_snapshot_guard.REASONS.COMPATIBILITY_FAILED, badClear.reason)
    assert.are.equal(clearCallsBefore, service._calls.clearTesting)
    assert.are.equal(1.0, service._testingOverrides.cannonReloadSeconds)
    assert.are.equal(1.0, guard:get_value("cannonReloadSeconds"))

    -- 2. 同值多覆盖清除：对 reviveBaseSeconds 设与发布值相同的覆盖 10，清除后快照 testingOverrideKeys 不得滞留脏键
    assert.is_true(guard:set_testing_value("reviveBaseSeconds", 10, 14).ok)
    assert.are.same(
      { "bountyMultiplier", "cannonReloadSeconds", "reviveBaseSeconds" },
      guard:get_active_snapshot().testingOverrideKeys
    )
    local clearedSame = guard:clear_testing_value("reviveBaseSeconds", 15)
    assert.is_true(clearedSame.ok)
    assert.are.same({ "bountyMultiplier", "cannonReloadSeconds" }, guard:get_stats().testingOverrideKeys)
    assert.are.same({ "bountyMultiplier", "cannonReloadSeconds" }, guard:get_active_snapshot().testingOverrideKeys)

    -- 3. 批量清除全部覆盖时恢复为纯净已发布基线（2.0 * 2.0 = 4.0 合法）
    local clearedAll = guard:clear_all_testing_values(16)
    assert.is_true(clearedAll.ok)
    assert.are.same({}, guard:get_active_snapshot().testingOverrideKeys)
    assert.are.same({}, guard:get_stats().testingOverrideKeys)
  end)

  it("DEFAULTS_FALLBACK 期间试玩覆盖后恢复正式配置不污染远端发布基线且保持快照自洽", function()
    local service = make_fake_config_service({
      configVersion = 5,
      cannonReloadSeconds = 1.6,
      bountyMultiplier = 1.4,
      reviveBaseSeconds = 12,
    }, { isStudio = true })
    service._faults.failNextGetConfig = "boot_timeout"

    local guard = config_snapshot_guard.new({
      configService = service,
      schema = make_combat_config_schema(),
      isStudio = true,
    })

    local fallbackRes = guard:load(1)
    assert.is_false(fallbackRes.ok)
    assert.is_true(fallbackRes.usedDefaultsFallback)
    assert.is_true(guard:set_testing_value("cannonReloadSeconds", 0.75, 2).ok)
    assert.are.equal(0.75, guard:get_value("cannonReloadSeconds"))
    assert.are.same({ "cannonReloadSeconds" }, guard:get_active_snapshot().testingOverrideKeys)

    -- 服务恢复后通过 refresh() 拉取正式配置：未覆盖键切至远端发布值，覆盖键仍保持 0.75 且 testingOverrideKeys 一致
    local recovered = guard:refresh(10)
    assert.is_true(recovered.ok)
    assert.are.equal(1.4, guard:get_value("bountyMultiplier"))
    assert.are.equal(0.75, guard:get_value("cannonReloadSeconds"))
    assert.are.same({ "cannonReloadSeconds" }, guard:get_active_snapshot().testingOverrideKeys)
    assert.are.same({ "cannonReloadSeconds" }, guard:get_stats().testingOverrideKeys)

    -- 清除覆盖后必须恢复到真正的远端发布值 1.6（绝不能被 fallback/覆盖值 0.75 污染）
    local cleared = guard:clear_testing_value("cannonReloadSeconds", 12)
    assert.is_true(cleared.ok)
    assert.are.equal(1.6, guard:get_value("cannonReloadSeconds"))
    assert.are.same({}, guard:get_active_snapshot().testingOverrideKeys)

    -- 场景 2：DEFAULTS_FALLBACK 期间试玩覆盖了某键，服务恢复后的新远端值与旧测试覆盖组合违反兼容校验时，
    -- 必须安全清除不兼容试玩覆盖并以纯净远端发布值恢复，保证 snapshot.values 与 testingOverrideKeys 100% 自洽
    local service2 = make_fake_config_service({
      configVersion = 6,
      cannonReloadSeconds = 1.5,
      bountyMultiplier = 3.0, -- 1.5 * 3.0 = 4.5 <= 5.0 合法，但若叠加旧覆盖 cannonReloadSeconds=2.5 则 7.5 > 5.0 冲突
      reviveBaseSeconds = 12,
    }, { isStudio = true })
    service2._faults.failNextGetConfig = "boot_timeout_2"
    local guard2 = config_snapshot_guard.new({
      configService = service2,
      schema = make_combat_config_schema(),
      isStudio = true,
      compatibilityValidator = function(candidate)
        if candidate.cannonReloadSeconds * candidate.bountyMultiplier > 5.0 then
          return false, "budget_exceeded"
        end
        return true
      end,
    })
    assert.is_true(guard2:load(1).usedDefaultsFallback)
    assert.is_true(guard2:set_testing_value("cannonReloadSeconds", 2.5, 2).ok) -- 2.5 * 1.0 = 2.5 合法
    local rec2 = guard2:load(10)
    assert.is_true(rec2.ok)
    assert.is_true(rec2.clearedIncompatibleOverrides)
    assert.are.equal(1.5, guard2:get_value("cannonReloadSeconds"))
    assert.are.equal(3.0, guard2:get_value("bountyMultiplier"))
    assert.are.same({}, guard2:get_active_snapshot().testingOverrideKeys)
    assert.are.same({}, guard2:get_stats().testingOverrideKeys)
    assert.is_nil(service2._testingOverrides.cannonReloadSeconds)
  end)

  it("load_for_player 拒绝 nil 玩家且禁止同一实例混调全局与玩家加载；订阅 GetValueChangedSignal 并在 dispose 清理", function()
    local service = make_fake_config_service({
      configVersion = 1,
      cannonReloadSeconds = 2.0,
      bountyMultiplier = 1.0,
      reviveBaseSeconds = 10,
    }, {
      isStudio = true,
      playerBuckets = {
        p_1 = { bountyMultiplier = 1.5 },
        p_2 = { bountyMultiplier = 2.5 },
      },
    })

    local playerGuard = config_snapshot_guard.new({
      configService = service,
      schema = make_combat_config_schema(),
      isStudio = true,
    })

    local nilPlayer = playerGuard:load_for_player(nil, 10)
    assert.is_false(nilPlayer.ok)
    assert.are.equal(config_snapshot_guard.REASONS.INVALID_PLAYER, nilPlayer.reason)
    assert.are.equal(0, service._calls.getConfigForPlayer)

    assert.is_true(playerGuard:load_for_player({ UserId = "p_1" }, 11).ok)
    assert.are.equal(1.5, playerGuard:get_value("bountyMultiplier"))

    -- 禁止混用全局 load() 或切换为其他玩家覆盖
    local mixedGlobal = playerGuard:load(12)
    assert.is_false(mixedGlobal.ok)
    assert.are.equal(config_snapshot_guard.REASONS.LOAD_MODE_MISMATCH, mixedGlobal.reason)
    assert.are.equal(1.5, playerGuard:get_value("bountyMultiplier"))

    local mixedOther = playerGuard:load_for_player({ UserId = "p_2" }, 13)
    assert.is_false(mixedOther.ok)
    assert.are.equal(config_snapshot_guard.REASONS.LOAD_MODE_MISMATCH, mixedOther.reason)
    assert.are.equal(1.5, playerGuard:get_value("bountyMultiplier"))

    -- 订阅了受管键 GetValueChangedSignal：外部直接调用 service:SetTestingValue 时同步到活动冻结快照
    local rawSnap = service._snapshots[1]
    assert.are.equal(1, rawSnap._valueSignals.cannonReloadSeconds:listener_count())
    service:SetTestingValue("cannonReloadSeconds", 0.9)
    assert.are.equal(0.9, playerGuard:get_value("cannonReloadSeconds"))

    -- dispose 清理所有 UpdateAvailable 与 GetValueChangedSignal 连接
    playerGuard:dispose()
    assert.are.equal(0, rawSnap.UpdateAvailable:listener_count())
    assert.are.equal(0, rawSnap._valueSignals.cannonReloadSeconds:listener_count())

    -- 超过 MAX_SAFE_INTEGER 的浮点大数在 integer 类型校验下被拒绝
    local bigIntSchema = make_combat_config_schema()
    bigIntSchema.configVersion = { type = "integer", required = true, min = 1, default = 1 }
    local bigService = make_fake_config_service({
      configVersion = 9007199254740992,
      cannonReloadSeconds = 2.0,
      bountyMultiplier = 1.0,
      reviveBaseSeconds = 10,
    })
    local bigGuard = config_snapshot_guard.new({
      configService = bigService,
      schema = bigIntSchema,
    })
    local bigRes = bigGuard:load(20)
    assert.is_false(bigRes.ok)
    assert.are.equal(config_snapshot_guard.REASONS.VALIDATION_FAILED, bigRes.reason)
  end)
end)
