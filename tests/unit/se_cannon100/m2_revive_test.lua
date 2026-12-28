local profile_schema = require("server.rules.profile_schema")
local profile_store = require("server.rules.profile_store")
local growth_ledger = require("server.rules.growth_ledger")
local revival = require("server.rules.revival")
local growth = require("common.domain.growth")
local equipment = require("common.domain.equipment")
local combat_protocol = require("common.protocol.combat_protocol")
local datastore_fixture = require("tests.support.datastore_fixture")

local DS_NAME = "se_cannon100_m2_revive_unit"
local SCOPE = "m2_revive_unit_scope"

local function first_index(minimum)
  return minimum
end

local function isolation()
  return {
    mapId = "m2_revive_map",
    environment = "studio_test",
    dataStoreName = DS_NAME,
    testScope = SCOPE,
    testAccountAlias = "m2_revive_unit",
  }
end

local function open_store(backend, writerTag)
  return profile_store.new({
    storage = backend:open_handle(DS_NAME, SCOPE, writerTag or "writer-1"),
    isolation = isolation(),
    leaseTtlSeconds = 600,
  })
end

local function acquire(store, accountKey, entryId, ownerId, nowSeconds)
  return store:acquire_entry({
    accountKey = accountKey,
    entryId = entryId,
    ownerId = ownerId,
    testAccountAlias = "m2_revive_unit",
  }, nowSeconds)
end

local function new_ledger(store, maxLevel)
  return growth_ledger.new({
    profileStore = store,
    maxLevel = maxLevel or growth.MAX_LEVEL,
    rng = first_index,
  })
end

local function seed_profile(store, entryId, spec)
  local s = spec or {}
  local res = store:apply_account_mutation({
    accountKey = s.accountKey or "u_revive",
    entryId = entryId,
    opId = "seed:" .. tostring(s.seedId or "1"),
    opType = "seed_fixture",
    mutator = function(draft)
      draft.growth = s.growth or {
        level = 8, xpQuarters = 300,
        skills = { 10, 19, 27, 20, 21, 22, 28 },
        choices = { 1, 2, 6 },
      }
      draft.wallet.beriBalance = s.beri or 150
      draft.reviveCounts = s.counts or { revive_now = 1, revive_safe = 1 }
      draft.entitlements.creditedCounts.revive_now = draft.reviveCounts.revive_now
      draft.entitlements.creditedCounts.revive_safe = draft.reviveCounts.revive_safe
      return true, { ok = true }
    end,
  }, 100)
  assert.is_true(res.ok, tostring(res.reason))
end

local function freeze_lv8(ledger, entryId, nowSeconds, extra)
  local params = {
    accountKey = "u_revive", entryId = entryId, voyageId = "voyage-old-1",
    deathId = "death-lv8-1", hitOrder = 100, frozenBounty = 70,
  }
  for key, value in pairs(extra or {}) do params[key] = value end
  local res = ledger:record_pending_death(params, nowSeconds or 123.456)
  assert.is_true(res.ok, tostring(res.reason))
  return res
end

local function committed_updates(backend, sinceIndex)
  local count = 0
  for index = (sinceIndex or 0) + 1, #backend.calls do
    local call = backend.calls[index]
    if call.op == "update" and call.outcome == "committed" then count = count + 1 end
  end
  return count
end

local function contains(list, value)
  for _, item in ipairs(list or {}) do
    if item == value then return true end
  end
  return false
end

describe("M2 三路复活规则与持久化边界", function()
  it("旧档满经验且有未决阵亡时先恢复原倒计时，仅免惩罚保留的经验触发补升", function()
    for _, route in ipairs({ "normal", "revive_safe" }) do
      local backend = datastore_fixture.new()
      local store = open_store(backend)
      assert.is_true(acquire(store, "u_revive", "old", "m1", 100).ok)
      local old = { level = 2, xpQuarters = 600, skills = { 10, 19 }, choices = {} }
      seed_profile(store, "old", { growth = old })
      assert.is_true(new_ledger(store):record_pending_death({
        accountKey = "u_revive", entryId = "old", deathId = "sunk", voyageId = "ship",
      }, 101).ok)
      assert.is_true(store:release_entry({ accountKey = "u_revive", entryId = "old" }, 102).ok)
      local nextStore = open_store(backend, "next")
      local joined = acquire(nextStore, "u_revive", "new", "m2", 103).sessionProfileData
      assert.are.same(old, joined.growth)
      assert.are.same(old, joined.pendingDeath.growthSnapshot)
      assert.are.equal(121, joined.pendingDeath.reviveAtSeconds)
      local result = new_ledger(nextStore):settle_revival({
        accountKey = "u_revive", entryId = "new", deathId = "sunk", route = route, newVoyageId = "next",
      }, 121)
      assert.is_true(result.ok, result.reason)
      local expected = route == "normal" and { 1, 0, { 10 }, {} } or { 3, 0, { 10, 19 }, { 1, 2, 27 } }
      local current = result.profile.growth
      assert.are.same(expected, { current.level, current.xpQuarters, current.skills, current.choices })
    end
  end)

  it("8 级测试档普通与立即复活数值、免惩罚复活保留数值严格符合路线图 125", function()
    local cases = {
      { route = "normal", newCount = 1, safeCount = 1 },
      { route = "revive_now", newCount = 0, safeCount = 1 },
      { route = "revive_safe", newCount = 1, safeCount = 0 },
    }
    for index, case in ipairs(cases) do
      local backend = datastore_fixture.new()
      local store = open_store(backend, "writer-" .. index)
      local ledger = new_ledger(store)
      assert.is_true(acquire(store, "u_revive", "entry-1", "owner-1", 123.456).ok)
      seed_profile(store, "entry-1")
      local freezeAt = 123.456
      freeze_lv8(ledger, "entry-1", freezeAt)

      local profileBefore = store:get_active_lease("u_revive").profile
      assert.is_true(math.abs((profileBefore.pendingDeath.reviveAtSeconds - freezeAt) - 50) < 1e-9)
      assert.is_true(math.abs(profileBefore.pendingDeath.reviveAtSeconds - 173.456) < 1e-9)
      local initialView = revival.timer_view(profileBefore.pendingDeath, freezeAt)
      assert.is_true(math.abs(initialView.remainingSeconds - 50) < 1e-9)

      local buy = ledger:purchase({
        accountKey = "u_revive", entryId = "entry-1", businessId = "buy-solid-" .. index, itemId = 2,
      }, 130.25)
      assert.is_true(buy.ok)
      assert.are.equal(50, buy.profile.wallet.beriBalance)
      assert.is_true(equipment.is_owned(buy.profile.equipment.owned, 2))

      local deferred = ledger:credit_reward({
        accountKey = "u_revive", entryId = "entry-1", eventType = "kill_reward",
        businessId = "post-kill-" .. index, hitOrder = 101, xpQuarters = 200, beri = 60,
      }, 135.75)
      assert.is_true(deferred.ok and deferred.opResult.deferredUntilRevival)
      assert.are.equal(50, deferred.profile.wallet.beriBalance, "死后暂存收益在复活结算前不入钱包")

      local beforeCalls = #backend.calls
      local settled
      if case.route == "normal" then
        settled = ledger:tick_revival({
          accountKey = "u_revive", entryId = "entry-1", deathId = "death-lv8-1",
          newVoyageId = "reg-voyage-" .. index,
        }, 173.456)
      else
        settled = ledger:settle_revival({
          accountKey = "u_revive", entryId = "entry-1", deathId = "death-lv8-1",
          route = case.route, requestId = "req-" .. index, newVoyageId = "reg-voyage-" .. index,
        }, 160.125)
      end
      assert.is_true(settled.ok and settled.settled, tostring(settled.reason))
      assert.are.equal(case.route, settled.settlementMode)
      assert.are.equal(1, committed_updates(backend, beforeCalls))

      local profile = settled.profile
      local summary = revival.ship_summary(profile)
      assert.are.equal(case.newCount, profile.reviveCounts.revive_now)
      assert.are.equal(case.safeCount, profile.reviveCounts.revive_safe)
      assert.are.equal(110, summary.beriBalance)
      assert.is_true(summary.hasSolidAmmo)
      assert.is_nil(profile.pendingDeath)
      assert.are.equal(1, #profile.deathHistory)
      assert.are.equal("voyage-old-1", profile.deathHistory[1].previousVoyageId)

      if case.route == "revive_safe" then
        assert.are.equal(8, summary.level)
        assert.are.equal(125, summary.experience)
        assert.are.equal(450, summary.xpToNext)
        assert.are.equal(7, #summary.skills)
        assert.are.same({ 1, 2, 6 }, summary.choices)
        assert.are.equal(3, summary.hullTier)
        assert.are.equal(8, summary.cannonCount)
      else
        assert.are.equal(7, summary.level)
        assert.are.equal(50, summary.experience)
        assert.are.equal(400, summary.xpToNext)
        assert.are.equal(6, #summary.skills)
        assert.is_false(contains(summary.skills, 28))
        assert.is_true(contains(summary.choices, 28))
        assert.are.same({ 1, 2, 28 }, summary.choices)
        assert.are.equal(28, settled.opResult.removedSkill)
        assert.are.equal(2, summary.hullTier)
        assert.are.equal(4, summary.cannonCount)
      end

      local combat = revival.build_combat_state(profile, { shieldUntilSeconds = 165.5 })
      assert.is_true(combat_protocol.valid_state(combat))
      assert.are.equal(combat.maxHp, combat.hp)
      assert.are.equal(0, combat.streak)
      assert.are.equal(165.5, combat.shieldUntil)
      assert.is_nil(combat.death)
      assert.are.equal(summary.experience, combat.growth.experience)
    end
  end)

  it("结算在单次存储更新内完成扣次与成长变更，重放与竞争请求零提交零二次扣次", function()
    local backend = datastore_fixture.new()
    local store = open_store(backend)
    local ledger = new_ledger(store)
    acquire(store, "u_revive", "entry-1", "owner-1", 100)
    seed_profile(store, "entry-1")
    freeze_lv8(ledger, "entry-1", 100)

    local callsBefore = #backend.calls
    local first = ledger:settle_revival({
      accountKey = "u_revive", entryId = "entry-1", deathId = "death-lv8-1",
      route = "revive_now", requestId = "req-now-a", newVoyageId = "reg-ship-1",
    }, 105.5)
    assert.is_true(first.ok and first.mutated and not first.idempotentReplay)
    assert.are.equal(1, committed_updates(backend, callsBefore))

    local rawAfter = backend:peek_raw(DS_NAME, SCOPE, store:get_active_lease("u_revive").storageKey)
    assert.is_nil(rawAfter.pendingDeath)
    assert.are.equal(0, rawAfter.reviveCounts.revive_now)
    assert.are.equal(1, rawAfter.reviveCounts.revive_safe)
    assert.are.equal(1, #rawAfter.deathHistory)
    assert.is_not_nil(rawAfter.processedOps["revive_settle:death-lv8-1"])
    assert.is_not_nil(rawAfter.revivalSpawn)

    local callsAfterFirst = #backend.calls
    local sameRequestReplay = ledger:settle_revival({
      accountKey = "u_revive", entryId = "entry-1", deathId = "death-lv8-1",
      route = "revive_now", requestId = "req-now-a", newVoyageId = "reg-ship-1",
    }, 106.5)
    assert.is_true(sameRequestReplay.ok and sameRequestReplay.idempotentReplay and not sameRequestReplay.mutated)
    assert.are.equal(first.newVoyageId, sameRequestReplay.newVoyageId)
    assert.are.same(first.opResult, sameRequestReplay.opResult)
    assert.is_true(sameRequestReplay.requestMatched)

    local lateLoser = ledger:settle_revival({
      accountKey = "u_revive", entryId = "entry-1", deathId = "death-lv8-1",
      route = "revive_safe", newVoyageId = "reg-ship-2",
    }, 105.5)
    assert.is_true(lateLoser.ok and lateLoser.alreadySettled and not lateLoser.mutated)
    assert.are.equal("revive_now", lateLoser.settlementMode)
    assert.are.same(first.opResult, lateLoser.opResult)
    assert.is_false(lateLoser.requestMatched)
    assert.are.equal(1, lateLoser.profile.reviveCounts.revive_safe)
    assert.are.equal(0, lateLoser.profile.reviveCounts.revive_now)
    assert.are.equal(callsAfterFirst, #backend.calls)
    assert.are.equal(0, committed_updates(backend, callsAfterFirst))
  end)

  it("同刻 tick 优先有效主动请求并按接收序号裁定，次数不足或错配死亡号的主动请求跳过", function()
    local function run_tick(nowReviveNowCount, activeDefs)
      local backend = datastore_fixture.new()
      local store = open_store(backend)
      local ledger = new_ledger(store)
      acquire(store, "u_revive", "entry-1", "owner-1", 100)
      seed_profile(store, "entry-1", { counts = { revive_now = nowReviveNowCount, revive_safe = 1 } })
      freeze_lv8(ledger, "entry-1", 100)
      local activeRequests = {}
      for _, def in ipairs(activeDefs) do
        activeRequests[#activeRequests + 1] = {
          deathId = def.deathId or "death-lv8-1", route = def.route,
          receiveSeq = def.receiveSeq, requestId = def.requestId, newVoyageId = "reg-tick-1",
        }
      end
      local callsBefore = #backend.calls
      local res = ledger:tick_revival({
        accountKey = "u_revive", entryId = "entry-1", deathId = "death-lv8-1",
        activeRequests = activeRequests, newVoyageId = "reg-tick-1",
      }, 150)
      assert.are.equal(1, committed_updates(backend, callsBefore))
      return res
    end

    local r1 = run_tick(1, {
      { route = "revive_safe", receiveSeq = 20, requestId = "r-safe" },
      { route = "revive_now", receiveSeq = 10, requestId = "r-now" },
    })
    assert.are.equal("revive_now", r1.settlementMode)

    local r2 = run_tick(1, {
      { route = "revive_safe", receiveSeq = 5, requestId = "r-safe" },
      { route = "revive_now", receiveSeq = 10, requestId = "r-now" },
    })
    assert.are.equal("revive_safe", r2.settlementMode)

    local r3 = run_tick(0, {
      { route = "revive_now", receiveSeq = 1 },
    })
    assert.are.equal("normal", r3.settlementMode)
    assert.are.equal(1, r3.profile.reviveCounts.revive_safe)

    local r4 = run_tick(1, {
      { route = "revive_now", receiveSeq = 1, deathId = "other-death" },
    })
    assert.are.equal("normal", r4.settlementMode)
    assert.are.equal(1, r4.profile.reviveCounts.revive_now)
  end)

  it("M1 专项：1 级 150 余额等待购弹重发请求停最后 1 秒，关店走完 1 秒且重进只结算一次", function()
    local backend = datastore_fixture.new()
    local store = open_store(backend)
    local ledger = new_ledger(store)
    acquire(store, "u_revive", "entry-1", "owner-1", 100.25)
    seed_profile(store, "entry-1", {
      growth = { level = 1, xpQuarters = 120, skills = {}, choices = { 1, 10, 23 } },
      beri = 150, counts = { revive_now = 0, revive_safe = 0 },
    })
    local frozen = ledger:record_pending_death({
      accountKey = "u_revive", entryId = "entry-1", deathId = "death-lv1-1", voyageId = "voyage-lv1",
    }, 100.25)
    assert.is_true(frozen.ok)
    assert.is_true(math.abs((frozen.profile.pendingDeath.reviveAtSeconds - 100.25) - 15) < 1e-9)

    local pauseOpen = ledger:set_revival_pause({
      accountKey = "u_revive", entryId = "entry-1", deathId = "death-lv1-1", shopOpen = true,
    }, 114.5)
    assert.is_true(pauseOpen.ok and pauseOpen.paused)
    assert.are.equal(1, pauseOpen.remainingSeconds)

    local held = ledger:tick_revival({
      accountKey = "u_revive", entryId = "entry-1", deathId = "death-lv1-1", newVoyageId = "reg-lv1-ship",
    }, 120.0)
    assert.is_false(held.settled)
    assert.is_true(held.paused)
    assert.are.equal(1, held.remainingSeconds)

    local buy = ledger:purchase({
      accountKey = "u_revive", entryId = "entry-1", businessId = "m1-solid-buy", itemId = 2,
    }, 120.1)
    assert.is_true(buy.ok and buy.profile.wallet.beriBalance == 50)

    local reRequestNormal = ledger:settle_revival({
      accountKey = "u_revive", entryId = "entry-1", deathId = "death-lv1-1",
      route = "normal", newVoyageId = "reg-lv1-ship",
    }, 120.2)
    assert.is_false(reRequestNormal.ok)
    assert.are.equal("countdown_paused", reRequestNormal.reason)

    local closeShop = ledger:set_revival_pause({
      accountKey = "u_revive", entryId = "entry-1", deathId = "death-lv1-1", shopOpen = false,
    }, 120.25)
    assert.is_true(closeShop.ok and not closeShop.paused)
    assert.are.equal(1, closeShop.remainingSeconds)

    local tooEarly = ledger:tick_revival({
      accountKey = "u_revive", entryId = "entry-1", deathId = "death-lv1-1", newVoyageId = "reg-lv1-ship",
    }, 121.2 - 0.05)
    assert.is_false(tooEarly.settled)

    local due = ledger:tick_revival({
      accountKey = "u_revive", entryId = "entry-1", deathId = "death-lv1-1", newVoyageId = "reg-lv1-ship",
    }, 121.25)
    assert.is_true(due.ok and due.settled, tostring(due.reason))
    assert.are.equal("normal", due.settlementMode)
    assert.are.equal(1, due.profile.growth.level)
    assert.are.equal(0, due.profile.growth.xpQuarters)
    assert.are.equal(50, due.profile.wallet.beriBalance)
    assert.are.equal(1, #due.profile.deathHistory)

    assert.is_true(store:release_entry({ accountKey = "u_revive", entryId = "entry-1" }, 122).ok)
    local store2 = open_store(backend, "writer-2")
    local rejoined = acquire(store2, "u_revive", "entry-2", "owner-2", 122.5)
    assert.is_true(rejoined.ok)
    assert.is_nil(rejoined.profile.pendingDeath)
    assert.are.equal(1, #rejoined.profile.deathHistory)
    assert.are.equal(50, rejoined.profile.wallet.beriBalance)
    assert.is_true(equipment.is_owned(rejoined.profile.equipment.owned, 2))
  end)

  it("购买弹窗、多原因暂停叠加与断线重进用新入场号继续旧阵亡", function()
    local backend = datastore_fixture.new()
    local store = open_store(backend)
    local ledger = new_ledger(store)
    acquire(store, "u_revive", "entry-1", "owner-1", 50.5)
    seed_profile(store, "entry-1")
    freeze_lv8(ledger, "entry-1", 50.5, { reviveAtSeconds = 60.5 })

    local p1 = ledger:set_revival_pause({
      accountKey = "u_revive", entryId = "entry-1", deathId = "death-lv8-1",
      shopOpen = true, purchaseOpen = true,
    }, 58.25)
    assert.is_true(p1.paused)

    local badDeathPause = ledger:set_revival_pause({
      accountKey = "u_revive", entryId = "entry-1", deathId = "wrong-death", shopOpen = false,
    }, 59)
    assert.is_false(badDeathPause.ok and badDeathPause.mutated)
    assert.are.equal("death_mismatch", badDeathPause.reason)

    local p2 = ledger:set_revival_pause({
      accountKey = "u_revive", entryId = "entry-1", deathId = "death-lv8-1", shopOpen = false,
    }, 61.75)
    assert.is_true(p2.ok and p2.paused, "shop 关闭但 purchase 弹窗未关仍暂停")
    assert.is_true(p2.remainingSeconds >= 1)

    local p3 = ledger:set_revival_pause({
      accountKey = "u_revive", entryId = "entry-1", deathId = "death-lv8-1",
      purchaseOpen = false, offline = true,
    }, 62.125)
    assert.is_true(p3.paused)
    assert.are.same({ offline = true }, p3.pauseReasons)

    assert.is_true(store:release_entry({ accountKey = "u_revive", entryId = "entry-1" }, 65).ok)
    local store2 = open_store(backend, "writer-2")
    local rejoined = acquire(store2, "u_revive", "entry-2", "owner-2", 200.375)
    assert.is_true(rejoined.ok)
    assert.are.equal("death-lv8-1", rejoined.profile.pendingDeath.deathId)
    assert.is_true(revival.is_paused(rejoined.profile.pendingDeath))
    assert.are.equal(1, revival.remaining_seconds(rejoined.profile.pendingDeath, 200.375))
    assert.is_not_nil(rejoined.sessionProfileData.reviveCounts)
    assert.are.equal(1, rejoined.sessionProfileData.reviveCounts.revive_now)

    local ledger2 = new_ledger(store2)
    local resume = ledger2:set_revival_pause({
      accountKey = "u_revive", entryId = "entry-2", deathId = "death-lv8-1", offline = false,
    }, 200.375)
    assert.is_true(resume.ok and not resume.paused)
    assert.are.equal(1, resume.remainingSeconds)

    local tickRes = ledger2:tick_revival({
      accountKey = "u_revive", entryId = "entry-2", deathId = "death-lv8-1", newVoyageId = "reg-rejoin-ship",
    }, 201.375)
    assert.is_true(tickRes.ok and tickRes.settled, tostring(tickRes.reason))
    assert.are.equal("normal", tickRes.settlementMode)
  end)

  it("写档后建船前与建船后断线重进可区分，护盾自首次建船起算且重连沿用原到期时刻", function()
    local backend = datastore_fixture.new()
    local store = open_store(backend)
    local ledger = new_ledger(store)
    acquire(store, "u_revive", "entry-1", "owner-1", 200)
    seed_profile(store, "entry-1")
    freeze_lv8(ledger, "entry-1", 200)

    local settled = ledger:settle_revival({
      accountKey = "u_revive", entryId = "entry-1", deathId = "death-lv8-1",
      route = "revive_now", newVoyageId = "reg-voyage-42",
    }, 210.125)
    assert.is_true(settled.ok)
    local dataWhilePendingShip = profile_schema.to_session_profile_data(settled.profile)
    assert.is_nil(dataWhilePendingShip.reviveCounts, "pendingDeath 清空后不再投影 reviveCounts")
    assert.are.equal("reg-voyage-42", dataWhilePendingShip.revivalSpawn.voyageId)

    assert.is_true(store:release_entry({ accountKey = "u_revive", entryId = "entry-1" }, 211).ok)
    local storeB = open_store(backend, "writer-B")
    local ledgerB = new_ledger(storeB)
    local acqB = acquire(storeB, "u_revive", "entry-2", "owner-B", 211.25)
    assert.is_true(acqB.ok)
    local beforeBuild = revival.get_spawn_state(storeB:get_active_lease("u_revive").profile, 211.25)
    assert.are.equal("committed_pending_spawn", beforeBuild.state)
    assert.is_true(beforeBuild.needsSpawn)
    assert.are.equal("reg-voyage-42", beforeBuild.voyageId)
    assert.is_nil(beforeBuild.shieldUntil)

    local confirmed = ledgerB:confirm_revival_spawn({
      accountKey = "u_revive", entryId = "entry-2", voyageId = "reg-voyage-42",
    }, 215.375)
    assert.is_true(confirmed.ok)
    assert.are.equal(215.375, confirmed.firstSpawnAtSeconds)
    assert.are.equal(220.375, confirmed.shieldUntilSeconds)

    local wrongVoyage = ledgerB:confirm_revival_spawn({
      accountKey = "u_revive", entryId = "entry-2", voyageId = "reg-wrong-voyage",
    }, 216)
    assert.is_false(wrongVoyage.ok)
    assert.are.equal("spawn_voyage_mismatch", wrongVoyage.reason)

    assert.is_true(storeB:release_entry({ accountKey = "u_revive", entryId = "entry-2" }, 217).ok)
    local storeC = open_store(backend, "writer-C")
    local ledgerC = new_ledger(storeC)
    acquire(storeC, "u_revive", "entry-3", "owner-C", 217.5)
    local afterBuild = revival.get_spawn_state(storeC:get_active_lease("u_revive").profile, 217.5)
    assert.are.equal("spawned", afterBuild.state)
    assert.is_false(afterBuild.needsSpawn)
    assert.are.equal("reg-voyage-42", afterBuild.voyageId)
    assert.are.equal(220.375, afterBuild.shieldUntil)

    local confirmAgain = ledgerC:confirm_revival_spawn({
      accountKey = "u_revive", entryId = "entry-3", voyageId = "reg-voyage-42",
    }, 219.75)
    assert.is_true(confirmAgain.ok and confirmAgain.idempotentReplay)
    assert.are.equal(215.375, confirmAgain.firstSpawnAtSeconds)
    assert.are.equal(220.375, confirmAgain.shieldUntilSeconds)
  end)

  it("迟到与重复交付只累加次数不自动复活，旧死亡与新入场请求均不能误扣或重复结算", function()
    local backend = datastore_fixture.new()
    local store = open_store(backend)
    local ledger = new_ledger(store)
    acquire(store, "u_revive", "entry-1", "owner-1", 100)
    seed_profile(store, "entry-1", { counts = { revive_now = 0, revive_safe = 0 } })
    freeze_lv8(ledger, "entry-1", 100)
    local settledD1 = ledger:settle_revival({
      accountKey = "u_revive", entryId = "entry-1", deathId = "death-lv8-1",
      route = "normal", newVoyageId = "reg-d1-ship",
    }, 150)
    assert.is_true(settledD1.ok and settledD1.settled)

    local creditParams = {
      accountKey = "u_revive", entryId = "entry-1", businessId = "revive_now",
      units = 1, deliveryId = "platform-delivery-001", deathId = "death-lv8-1",
    }
    local credit1 = ledger:credit_revive_count(creditParams, 151)
    assert.is_true(credit1.ok)
    assert.are.equal(1, credit1.creditedUnits)
    assert.are.equal(1, credit1.reviveCounts.revive_now)
    assert.is_true(credit1.lateForDeath)
    assert.are.equal("已到账，使用一次", credit1.notice)
    assert.is_false(credit1.appliedToDeath)
    assert.is_nil(credit1.profile.pendingDeath)
    assert.are.equal("normal", credit1.profile.deathHistory[1].settlementMode)

    local creditReplay = ledger:credit_revive_count(creditParams, 152)
    assert.is_true(creditReplay.ok and creditReplay.idempotentReplay)
    assert.are.equal(0, creditReplay.creditedUnits)
    assert.are.equal(1, creditReplay.reviveCounts.revive_now)
    assert.are.equal(1, creditReplay.profile.entitlements.creditedCounts.revive_now)

    local callsBeforeReplay = #backend.calls
    local replay = ledger:settle_revival({
      accountKey = "u_revive", entryId = "entry-1", deathId = "death-lv8-1",
      route = "normal", newVoyageId = "reg-d1-ship",
    }, 152.5)
    assert.are.same(settledD1.opResult, replay.opResult)
    assert.are.equal(0, replay.reviveCounts.revive_now)
    assert.are.equal(1, replay.profile.reviveCounts.revive_now)
    local timer = ledger:tick_revival({
      accountKey = "u_revive", entryId = "entry-1", deathId = "death-lv8-1",
    }, 152.75)
    assert.is_true(timer.alreadySettled)
    assert.is_false(timer.settled)
    assert.are.same(settledD1.opResult, timer.opResult)
    assert.are.equal(callsBeforeReplay, #backend.calls)

    assert.is_false(ledger:credit_revive_count({
      accountKey = "u_revive", entryId = "entry-1", businessId = "diamond_100", operationId = "x1",
    }, 153).ok)
    assert.is_false(ledger:credit_revive_count({
      accountKey = "u_revive", entryId = "entry-1", businessId = "revive_now",
    }, 153).ok)
    local unverified = ledger:credit_revive_count({
      accountKey = "u_revive", entryId = "entry-1", businessId = "revive_safe",
      operationId = "client-op", requestId = "client-request",
    }, 153)
    assert.is_false(unverified.ok)
    assert.are.equal("delivery_id_required", unverified.reason)
    assert.are.equal(0, unverified.profile.reviveCounts.revive_safe)

    local d2Freeze = ledger:record_pending_death({
      accountKey = "u_revive", entryId = "entry-1", deathId = "death-d2", voyageId = "reg-d1-ship",
      hitOrder = 200,
    }, 160)
    assert.is_true(d2Freeze.ok)

    local staleD1Use = ledger:settle_revival({
      accountKey = "u_revive", entryId = "entry-1", deathId = "death-lv8-1",
      route = "revive_now", newVoyageId = "reg-stale-ship",
    }, 161)
    assert.is_false(staleD1Use.ok)
    assert.are.equal("death_mismatch", staleD1Use.reason)
    assert.are.equal(1, store:get_active_lease("u_revive").profile.reviveCounts.revive_now)
    assert.are.equal("death-d2", store:get_active_lease("u_revive").profile.pendingDeath.deathId)

    local oldEntryUse = ledger:settle_revival({
      accountKey = "u_revive", entryId = "entry-OLD", deathId = "death-d2",
      route = "revive_now", newVoyageId = "reg-stale-ship",
    }, 161.5)
    assert.is_false(oldEntryUse.ok)
    assert.are.equal("lease_lost", oldEntryUse.reason)

    local useOnD2 = ledger:settle_revival({
      accountKey = "u_revive", entryId = "entry-1", deathId = "death-d2",
      route = "revive_now", newVoyageId = "reg-d2-ship",
    }, 162)
    assert.is_true(useOnD2.ok and useOnD2.settled)
    assert.are.equal(0, useOnD2.profile.reviveCounts.revive_now)
    assert.are.equal(2, #useOnD2.profile.deathHistory)
    assert.are.equal("revive_now", useOnD2.profile.deathHistory[2].settlementMode)

    local creditAfterUse = ledger:credit_revive_count(creditParams, 163)
    assert.is_true(creditAfterUse.ok and creditAfterUse.idempotentReplay)
    assert.are.equal(0, creditAfterUse.profile.reviveCounts.revive_now)
    assert.are.equal(0, creditAfterUse.reviveCounts.revive_now)
    local overflow = ledger:credit_revive_count({
      accountKey = "u_revive", entryId = "entry-1", businessId = "revive_now",
      deliveryId = "overflow", units = profile_schema.MAX_SAFE_INTEGER,
    }, 164)
    assert.is_false(overflow.ok)
    assert.are.equal("count_overflow", overflow.reason)
    assert.are.equal(0, overflow.profile.reviveCounts.revive_now)
  end)

  it("首次成长与技能回退：1 级只清经验保技能，按学习顺序回退最后学会项，M1 上限 2 与 8 级兼容", function()
    local backend = datastore_fixture.new()
    local store = open_store(backend)
    local ledger = new_ledger(store)
    acquire(store, "u_revive", "entry-1", "owner-1", 100)
    seed_profile(store, "entry-1", {
      growth = { level = 1, xpQuarters = 250, skills = { 10 }, choices = {} },
    })
    freeze_lv8(ledger, "entry-1", 100)
    local r1 = ledger:settle_revival({
      accountKey = "u_revive", entryId = "entry-1", deathId = "death-lv8-1",
      route = "normal", newVoyageId = "reg-g1",
    }, 151)
    assert.is_true(r1.ok and r1.settled)
    assert.are.equal(1, r1.profile.growth.level)
    assert.are.equal(0, r1.profile.growth.xpQuarters)
    assert.are.same({ 10 }, r1.profile.growth.skills)
    assert.is_nil(r1.opResult.removedSkill)

    local ledger2Store = open_store(backend, "writer-second")
    local ledger2 = new_ledger(ledger2Store)
    acquire(ledger2Store, "u_revive_second", "entry-2", "owner-2", 200)
    seed_profile(ledger2Store, "entry-2", {
      seedId = "2",
      accountKey = "u_revive_second",
      growth = { level = 4, xpQuarters = 80, skills = { 10, 1, 27, 19 }, choices = {} },
    })
    assert.is_true(ledger2:record_pending_death({
      accountKey = "u_revive_second", entryId = "entry-2", deathId = "death-order-2",
    }, 201).ok)
    local r2 = ledger2:settle_revival({
      accountKey = "u_revive_second", entryId = "entry-2", deathId = "death-order-2",
      route = "normal", newVoyageId = "reg-g2",
    }, 251)
    assert.is_true(r2.ok and r2.settled)
    assert.are.equal(19, r2.opResult.removedSkill)
    assert.are.same({ 10, 1, 27 }, r2.profile.growth.skills)
    assert.are.equal(3, r2.profile.growth.level)

    local storeM1 = open_store(backend, "writer-m1")
    local m1Ledger = new_ledger(storeM1, 2)
    acquire(storeM1, "u_m1", "entry-m1", "owner-m1", 100)
    assert.is_true(storeM1:apply_account_mutation({
      accountKey = "u_m1", entryId = "entry-m1", opId = "seed-m1-cap",
      mutator = function(draft)
        draft.growth = { level = 1, xpQuarters = 0, skills = { 10 }, choices = {} }
        return true, {}
      end,
    }, 100).ok)
    local capped = m1Ledger:credit_reward({
      accountKey = "u_m1", entryId = "entry-m1", eventType = "xp", businessId = "big-xp", xpQuarters = 9999,
    }, 101)
    assert.is_true(capped.ok)
    assert.are.equal(2, capped.profile.growth.level)

    local storeM2 = open_store(backend, "writer-m2")
    local m2Ledger = growth_ledger.new({ profileStore = storeM2, rng = first_index })
    acquire(storeM2, "u_lv8", "entry-8", "owner-8", 100)
    assert.is_true(storeM2:apply_account_mutation({
      accountKey = "u_lv8", entryId = "entry-8", opId = "seed-lv8-cap",
      mutator = function(draft)
        draft.growth = { level = 8, xpQuarters = 0, skills = { 10, 19, 27, 20, 21, 22, 28 }, choices = { 1, 2, 6 } }
        return true, {}
      end,
    }, 100).ok)
    local higherAllowed = m2Ledger:credit_reward({
      accountKey = "u_lv8", entryId = "entry-8", eventType = "xp", businessId = "lv8-xp", xpQuarters = 200,
    }, 101)
    assert.is_true(higherAllowed.ok, tostring(higherAllowed.reason))
    assert.are.equal(8, higherAllowed.profile.growth.level)
    assert.are.equal(200, higherAllowed.profile.growth.xpQuarters)
  end)

  it("SE 模拟全数值浮点与空数组 __count 读回后字段归一化且后续阵亡/暂停/结算正确恢复", function()
    local backend = datastore_fixture.new()
    local store = open_store(backend, "writer-seed")
    local ledger = new_ledger(store)
    acquire(store, "u_revive", "entry-1", "owner-1", 123.456)
    seed_profile(store, "entry-1")
    freeze_lv8(ledger, "entry-1", 123.456)
    local reward1 = ledger:credit_reward({
      accountKey = "u_revive", entryId = "entry-1", eventType = "kill_reward",
      businessId = "se-float-reward-1", hitOrder = 101, xpQuarters = 200, beri = 60,
    }, 124.125)
    assert.is_true(reward1.ok and reward1.opResult.deferredUntilRevival)

    local lease = store:get_active_lease("u_revive")
    assert.is_true(store:release_entry({ accountKey = "u_revive", entryId = "entry-1" }, 124.5).ok)
    local raw = backend:peek_raw(DS_NAME, SCOPE, lease.storageKey)
    local function to_float_numbers(value)
      if type(value) == "number" then
        return value + 0.0
      end
      if type(value) == "table" then
        local out = {}
        for k, v in pairs(value) do out[to_float_numbers(k)] = to_float_numbers(v) end
        return out
      end
      return value
    end
    local seRaw = to_float_numbers(raw)
    seRaw.pendingDeath.pauseReasons = { __count = 0 }
    seRaw.pendingDeath.postDeathRewards.__count = 1
    assert.is_true(math.type(seRaw.pendingDeath.hitOrder) == "float")
    assert.is_true(math.type(seRaw.reviveCounts.revive_now) == "float")

    local backend2 = datastore_fixture.new()
    backend2:seed_raw(DS_NAME, SCOPE, lease.storageKey, seRaw)
    local store2 = profile_store.new({
      storage = backend2:open_handle(DS_NAME, SCOPE, "writer-restore"),
      isolation = isolation(),
      leaseTtlSeconds = 600,
    })
    local acq = acquire(store2, "u_revive", "entry-2", "owner-2", 125.625)
    assert.is_true(acq.ok, tostring(acq.reason))
    local restored = store2:get_active_lease("u_revive").profile
    local p = restored.pendingDeath
    assert.is_true(math.type(p.hitOrder) == "integer" and p.hitOrder == 100)
    assert.is_true(math.type(p.xpQuarters) == "integer" and p.xpQuarters == 300)
    assert.is_true(math.type(p.skills[1]) == "integer")
    assert.is_true(math.type(restored.reviveCounts.revive_now) == "integer" and restored.reviveCounts.revive_now == 1)
    assert.is_true(math.type(restored.reviveCounts.revive_safe) == "integer")
    assert.is_true(math.type(p.postDeathRewards[1].xpQuarters) == "integer" and p.postDeathRewards[1].xpQuarters == 200)
    assert.is_true(math.type(p.postDeathRewards[1].hitOrder) == "integer" and p.postDeathRewards[1].hitOrder == 101)
    assert.is_nil(p.postDeathRewards.__count)
    assert.is_nil(next(p.pauseReasons))
    assert.are.equal(123.456, p.frozenAtSeconds)
    assert.is_true(math.abs(p.reviveAtSeconds - 173.456) < 1e-9)
    assert.are.equal(200, acq.sessionProfileData.pendingDeath.postDeathRewards[1].xpQuarters)
    assert.are.equal(1, acq.sessionProfileData.reviveCounts.revive_now)

    local ledger2 = new_ledger(store2)
    local reward2 = ledger2:credit_reward({
      accountKey = "u_revive", entryId = "entry-2", eventType = "kill_reward",
      businessId = "se-float-reward-2", hitOrder = 102, xpQuarters = 200, beri = 60,
    }, 126.75)
    assert.is_true(reward2.ok and reward2.opResult.deferredUntilRevival)
    assert.are.equal(2, #reward2.profile.pendingDeath.postDeathRewards)

    local settled = ledger2:settle_revival({
      accountKey = "u_revive", entryId = "entry-2", deathId = "death-lv8-1",
      route = "revive_safe", newVoyageId = "reg-after-float", requestId = "req-float-safe",
    }, 128.375)
    assert.is_true(settled.ok and settled.settled, tostring(settled.reason))
    assert.are.equal("revive_safe", settled.settlementMode)
    assert.are.equal(0, settled.profile.reviveCounts.revive_safe)
    assert.are.equal(1, settled.profile.reviveCounts.revive_now)
    local summary = revival.ship_summary(settled.profile)
    assert.are.equal(8, summary.level)
    assert.are.equal(175, summary.experience, "75 + 两笔各 50 经验 = 175")
    assert.are.equal(270, summary.beriBalance, "150 + 两笔各 60 万贝里 = 270")
    assert.are.equal(1, #settled.profile.deathHistory)
  end)

  it("参数与状态守卫：非法路由、缺失 newVoyageId、未到期普通请求均零写入拒绝", function()
    local backend = datastore_fixture.new()
    local store = open_store(backend)
    local ledger = new_ledger(store)
    acquire(store, "u_revive", "entry-1", "owner-1", 100)
    seed_profile(store, "entry-1")
    freeze_lv8(ledger, "entry-1", 100)
    local revBefore = store:get_active_lease("u_revive").profile.revision

    local badRoute = ledger:settle_revival({
      accountKey = "u_revive", entryId = "entry-1", deathId = "death-lv8-1", route = "revive_ad",
      newVoyageId = "v1",
    }, 101)
    assert.is_false(badRoute.ok and badRoute.settled)
    assert.are.equal("invalid_route", badRoute.reason)

    local missingVoyage = ledger:settle_revival({
      accountKey = "u_revive", entryId = "entry-1", deathId = "death-lv8-1", route = "revive_now",
    }, 102)
    assert.is_false(missingVoyage.ok)
    assert.are.equal("new_voyage_id_required", missingVoyage.reason)

    local notDue = ledger:settle_revival({
      accountKey = "u_revive", entryId = "entry-1", deathId = "death-lv8-1", route = "normal",
      newVoyageId = "v1",
    }, 149.5)
    assert.is_false(notDue.ok)
    assert.are.equal("countdown_not_due", notDue.reason)
    assert.are.equal(revBefore, store:get_active_lease("u_revive").profile.revision)

    local newLeaseProfile = profile_schema.create_new_profile({
      accountKey = "fresh", ownerId = "o", nowSeconds = 1,
      isolation = isolation(),
    })
    local proj = profile_schema.to_session_profile_data(newLeaseProfile)
    assert.is_nil(proj.reviveCounts)
    assert.is_nil(proj.revivalSpawn)
  end)
end)
