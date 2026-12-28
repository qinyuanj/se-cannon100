local constants = require("common.core.constants")
local growth = require("common.domain.growth")
local combat = require("common.protocol.combat_protocol")
local profile_schema = require("server.rules.profile_schema")
local profile_store = require("server.rules.profile_store")
local growth_ledger = require("server.rules.growth_ledger")
local kill_settlement = require("server.rules.kill_settlement")
local datastore_fixture = require("tests.support.datastore_fixture")

local scopeSeq = 0

local function new_env(rng)
  scopeSeq = scopeSeq + 1
  local scope = "m1_kill_rules_scope_" .. scopeSeq
  local backend = datastore_fixture.new()
  local store = profile_store.new({
    storage = backend:open_handle("se_cannon100_m1_kill_rules", scope, "rules"),
    isolation = {
      mapId = "m1_kill_rules_map",
      environment = "studio_test",
      dataStoreName = "se_cannon100_m1_kill_rules",
      testScope = scope,
      testAccountAlias = "kill_rules_alias",
    },
    leaseTtlSeconds = 300,
  })
  local ledger = growth_ledger.new({ profileStore = store, rng = rng })
  local function acquire(accountKey, entryId, seed)
    local acc = store:acquire_entry({
      accountKey = accountKey,
      entryId = entryId,
      actorKind = constants.ACTOR_KINDS.PLAYER,
      ownerId = "owner_" .. accountKey .. "_" .. entryId,
      testAccountAlias = "kill_rules_alias",
    }, 1000)
    assert.is_true(acc.ok, tostring(acc.reason))
    if seed then
      local mutated = store:apply_account_mutation({
        accountKey = accountKey,
        entryId = entryId,
        mutator = function(draft)
          seed(draft)
          return true
        end,
      }, 1000)
      assert.is_true(mutated.ok)
    end
    return acc
  end
  return { backend = backend, store = store, ledger = ledger, acquire = acquire }
end

local function clue_params(killerEntryId, deathId, extra)
  local params = {
    accountKey = "alpha",
    entryId = killerEntryId or "entry_alpha",
    deathId = deathId or "death_1",
    killerAccountKey = "alpha",
    killerEntryId = "entry_alpha",
    killerVoyageId = "voyage_alpha_1",
    killerEpoch = 1,
    victimAccountKey = "bravo",
    victimEntryId = "entry_bravo",
    victimVoyageId = "voyage_bravo_1",
    victimEpoch = 1,
    victimLevel = 1,
    victimStreak = 0,
    frozenBounty = 60,
    reviveAtSeconds = 1015,
    hitOrder = 10,
    xpQuarters = 200,
    beri = 60,
  }
  for key, value in pairs(extra or {}) do params[key] = value end
  return params
end

local function committed_count(backend, storageKey)
  local count = 0
  for _, call in ipairs(backend.calls) do
    if call.op == "update" and call.storageKey == storageKey
      and call.outcome and call.outcome ~= "cancelled" then
      count = count + 1
    end
  end
  return count
end

describe("#36 击沉规则与四步账本", function()
  it("赏格倍率表与冻结赏格、固定经验符合 M1 与满级算例", function()
    assert.are.equal(60, kill_settlement.bounty_amount(60, 0))
    assert.are.equal(60, kill_settlement.bounty_amount(60, 1))
    assert.are.equal(90, kill_settlement.bounty_amount(60, 2))
    assert.are.equal(120, kill_settlement.bounty_amount(60, 3))
    assert.are.equal(150, kill_settlement.bounty_amount(60, 4))
    assert.are.equal(180, kill_settlement.bounty_amount(60, 5))
    assert.are.equal(210, kill_settlement.bounty_amount(60, 6))
    assert.are.equal(240, kill_settlement.bounty_amount(60, 7))
    assert.are.equal(270, kill_settlement.bounty_amount(60, 8))
    assert.are.equal(300, kill_settlement.bounty_amount(60, 9))
    assert.are.equal(600, kill_settlement.bounty_amount(60, 10))
    assert.are.equal(660, kill_settlement.bounty_amount(60, 11))
    assert.are.equal(105, kill_settlement.current_bounty(2, 2))
    assert.are.equal(70, kill_settlement.current_bounty(2, 0))
    assert.are.equal(11000, kill_settlement.current_bounty(32, 10))
    assert.are.equal(12100, kill_settlement.current_bounty(32, 11))

    local first = kill_settlement.reward_for_victim(1, 0)
    assert.are.same({ xpQuarters = 200, beri = 60, frozenBounty = 60, victimLevel = 1, victimStreak = 0 }, first)
    local second = kill_settlement.reward_for_victim(2, 2)
    assert.are.equal(300, second.xpQuarters)
    assert.are.equal(105, second.beri)
    assert.are.equal(70, kill_settlement.reward_for_victim(2, 0).beri)
    assert.are.equal(growth.level_info(32).killXp * 4, kill_settlement.reward_for_victim(32, 0).xpQuarters)
  end)

  it("combat_protocol 放行击沉可选字段并拒绝畸形回执", function()
    local base = { cooldowns = {}, hp = 500, maxHp = 500, streak = 2 }
    assert.is_true(combat.valid_state(base))
    local okState = combat.copy(base)
    okState.bounty = 90
    okState.bountyEarned = 120
    okState.killReward = { deathId = "d1", status = "pending", beri = 60, xpQuarters = 200 }
    assert.is_true(combat.valid_state(okState))
    okState.killReward.status = "confirmed"
    assert.is_true(combat.valid_state(okState))

    local badStatus = combat.copy(okState)
    badStatus.killReward.status = "done"
    assert.is_false(combat.valid_state(badStatus))
    local badField = combat.copy(okState)
    badField.killReward.extra = 1
    assert.is_false(combat.valid_state(badField))
    local badBeri = combat.copy(okState)
    badBeri.killReward.beri = -1
    assert.is_false(combat.valid_state(badBeri))
    local badEarned = combat.copy(okState)
    badEarned.bountyEarned = 1.5
    assert.is_false(combat.valid_state(badEarned))
  end)

  it("第 2 步单事务原子写入乙档 pendingDeath 与待发确认，重复与冲突拒绝不覆盖", function()
    local env = new_env()
    env.acquire("bravo", "entry_bravo", function(draft)
      draft.growth = { level = 1, xpQuarters = 80, skills = { 10 }, choices = {} }
    end)
    local params = clue_params("entry_alpha", "death_1", {
      accountKey = "bravo", entryId = "entry_bravo", voyageId = "voyage_bravo_1",
      xpQuarters = 200, beri = 60,
    })
    local first = env.ledger:confirm_kill_death(params, 1005)
    assert.is_true(first.ok)
    local lease = env.store:get_active_lease("bravo")
    assert.are.equal("death_1", lease.profile.pendingDeath.deathId)
    assert.are.equal("voyage_bravo_1", lease.profile.pendingDeath.voyageId)
    assert.are.equal(1015, lease.profile.pendingDeath.reviveAtSeconds)
    assert.are.equal(80, lease.profile.pendingDeath.xpQuarters)
    assert.are.equal(1, #lease.profile.reconciliation.outgoingDeaths)
    assert.is_nil(lease.profile.processedOps[profile_schema.make_event_op_id("death_freeze", "death_1")])
    assert.is_truthy(lease.profile.processedOps[profile_schema.make_event_op_id("kill_death_confirm", "death_1")])

    local replay = env.ledger:confirm_kill_death(params, 1006)
    assert.is_true(replay.ok)
    assert.is_false(replay.mutated)
    assert.are.equal(1, #env.store:get_active_lease("bravo").profile.reconciliation.outgoingDeaths)

    local other = clue_params("entry_alpha", "death_2", {
      accountKey = "bravo", entryId = "entry_bravo", voyageId = "voyage_bravo_2",
      victimVoyageId = "voyage_bravo_2",
    })
    local rejected = env.ledger:confirm_kill_death(other, 1007)
    assert.is_false(rejected.ok)
    assert.are.equal("pending_death_exists", rejected.reason)

    local draft = profile_schema.deep_copy(env.store:get_active_lease("bravo").profile)
    local wrongKiller = clue_params("entry_alpha", "death_1", { killerAccountKey = "someone_else" })
    local okMatch, matchReason = kill_settlement.apply_confirm(draft, wrongKiller, 1008)
    assert.is_false(okMatch)
    assert.are.equal("killer_mismatch", matchReason)
    local emptyDraft = profile_schema.deep_copy(draft)
    emptyDraft.pendingDeath = nil
    emptyDraft.deathHistory = {}
    local okNoDeath, noDeathReason = kill_settlement.apply_confirm(emptyDraft,
      clue_params("entry_alpha", "death_404"), 1008)
    assert.is_false(okNoDeath)
    assert.are.equal("victim_death_not_recorded", noDeathReason)
  end)

  it("仅见线索不动钱包经验；乙复活清 pendingDeath 后甲仍凭待发确认只入账一次并完成回执", function()
    local env = new_env()
    env.acquire("alpha", "entry_alpha", function(draft) draft.wallet.beriBalance = 200 end)
    env.acquire("bravo", "entry_bravo")

    local params = clue_params("entry_alpha", "death_1")
    local clueRes = env.ledger:register_kill_clue(params, 1001)
    assert.is_true(clueRes.ok)
    local alphaProfile = env.store:get_active_lease("alpha").profile
    assert.are.equal(200, alphaProfile.wallet.beriBalance)
    assert.are.equal(0, alphaProfile.growth.xpQuarters)
    assert.are.equal(kill_settlement.INCOMING.CLUE_PENDING, alphaProfile.reconciliation.incomingKills[1].status)

    local confirmParams = clue_params("entry_alpha", "death_1", {
      accountKey = "bravo", entryId = "entry_bravo", voyageId = "voyage_bravo_1",
    })
    assert.is_true(env.ledger:confirm_kill_death(confirmParams, 1002).ok)

    local settled = env.ledger:settle_revival({
      accountKey = "bravo", entryId = "entry_bravo", deathId = "death_1",
      route = "normal", newVoyageId = "voyage_bravo_2", requestId = "req_bravo_1",
    }, 1020)
    assert.is_true(settled.ok, tostring(settled.reason))
    local bravoAfterRevive = env.store:get_active_lease("bravo").profile
    assert.is_nil(bravoAfterRevive.pendingDeath)
    assert.are.equal(1, #bravoAfterRevive.deathHistory)
    assert.are.equal(kill_settlement.OUTGOING.PENDING, bravoAfterRevive.reconciliation.outgoingDeaths[1].status)
    local readBack = env.store:read_account_profile({ accountKey = "bravo", actorKind = constants.ACTOR_KINDS.PLAYER })
    assert.is_true(kill_settlement.verify_victim_confirmation(readBack.record, params))

    local credit = env.ledger:credit_kill_reward(params, 1021)
    assert.is_true(credit.ok)
    alphaProfile = env.store:get_active_lease("alpha").profile
    assert.are.equal(260, alphaProfile.wallet.beriBalance)
    assert.are.equal(200, alphaProfile.growth.xpQuarters)
    assert.are.equal(kill_settlement.INCOMING.CREDITED, alphaProfile.reconciliation.incomingKills[1].status)

    local alphaKey = profile_schema.build_storage_key("alpha", constants.ACTOR_KINDS.PLAYER)
    local writesBefore = committed_count(env.backend, alphaKey)
    local creditAgain = env.ledger:credit_kill_reward(params, 1022)
    assert.is_true(creditAgain.ok)
    assert.is_false(creditAgain.mutated)
    assert.are.equal(writesBefore, committed_count(env.backend, alphaKey))
    alphaProfile = env.store:get_active_lease("alpha").profile
    assert.are.equal(260, alphaProfile.wallet.beriBalance)
    assert.are.equal(200, alphaProfile.growth.xpQuarters)

    local kread = env.store:read_account_profile({ accountKey = "alpha", actorKind = constants.ACTOR_KINDS.PLAYER })
    assert.is_true(kill_settlement.verify_killer_credit(kread.record, "death_1", "alpha"))

    local receiptParams = { accountKey = "bravo", entryId = "entry_bravo", deathId = "death_1" }
    assert.is_true(env.ledger:confirm_kill_receipt(receiptParams, 1023).ok)
    local secondReceipt = env.ledger:confirm_kill_receipt(receiptParams, 1024)
    assert.is_true(secondReceipt.ok)
    assert.is_false(secondReceipt.mutated)
    local bravoFinal = env.store:get_active_lease("bravo").profile
    assert.are.equal(kill_settlement.OUTGOING.CONFIRMED, bravoFinal.reconciliation.outgoingDeaths[1].status)

    local cancelled = env.ledger:cancel_kill_clue(params, 1025)
    assert.is_false(cancelled.ok)
  end)

  it("写后丢回包与版本冲突下重试只产生一笔赏金与经验", function()
    for _, faultKind in ipairs({ "unknown_after_commit", "unknown_not_committed", "version_conflict" }) do
      local env = new_env()
      env.acquire("alpha", "entry_alpha", function(draft) draft.wallet.beriBalance = 200 end)
      local params = clue_params("entry_alpha", "death_fault_" .. faultKind)
      assert.is_true(env.ledger:register_kill_clue(params, 1001).ok)
      local alphaKey = profile_schema.build_storage_key("alpha", constants.ACTOR_KINDS.PLAYER)
      env.backend:queue_update_fault(alphaKey, { kind = faultKind })

      local first = env.ledger:credit_kill_reward(params, 1002)
      local second = env.ledger:credit_kill_reward(params, 1003)
      local profile = env.store:get_active_lease("alpha").profile
      assert.is_true(first.ok or second.ok, faultKind .. " 首次与重试均失败")
      assert.are.equal(260, profile.wallet.beriBalance, faultKind)
      assert.are.equal(200, profile.growth.xpQuarters, faultKind)
      local found = 0
      for _, entry in ipairs(profile.reconciliation.incomingKills) do
        if entry.deathId == params.deathId and entry.status == kill_settlement.INCOMING.CREDITED then
          found = found + 1
        end
      end
      assert.are.equal(1, found)
    end
  end)

  it("没有本次线索、目标航次变化或收款金额变化时拒绝到账", function()
    local env = new_env()
    env.acquire("alpha", "entry_alpha")
    local original = clue_params()
    assert.is_false(env.ledger:credit_kill_reward(original, 1000).ok)
    assert.is_true(env.ledger:register_kill_clue(original, 1001).ok)
    for _, patch in ipairs({ { victimVoyageId = "other" }, { beri = 105 }, { hitOrder = 99 } }) do
      local invalid = clue_params(nil, nil, patch)
      assert.is_false(env.ledger:credit_kill_reward(invalid, 1002).ok)
    end
    local record = env.store:get_active_lease("alpha").profile
    assert.are.equal(0, record.wallet.beriBalance)
    assert.are.equal(0, record.growth.xpQuarters)
    assert.are.equal("clue_pending", record.reconciliation.incomingKills[1].status)
  end)

  it("甲死亡期间按 hitOrder 区分：前于阵亡的收益进惩罚快照，晚于阵亡的收益复活后入账", function()
    local deferredEnv = new_env()
    deferredEnv.acquire("alpha", "entry_alpha", function(draft)
      draft.growth = { level = 1, xpQuarters = 0, skills = { 10 }, choices = {} }
      draft.wallet.beriBalance = 10
    end)
    assert.is_true(deferredEnv.ledger:record_pending_death({
      accountKey = "alpha", entryId = "entry_alpha", deathId = "alpha_self_death",
      hitOrder = 50, voyageId = "voyage_alpha_1", reviveAtSeconds = 1015, frozenBounty = 60,
    }, 1000).ok)
    local postParams = clue_params("entry_alpha", "post_death_kill", {
      hitOrder = 60, xpQuarters = 200, beri = 60,
    })
    assert.is_true(deferredEnv.ledger:register_kill_clue(postParams, 1001).ok)
    local deferred = deferredEnv.ledger:credit_kill_reward(postParams, 1001)
    assert.is_true(deferred.ok)
    assert.is_true(deferred.result.deferredUntilRevival)
    local draftBeforeRevive = deferredEnv.store:get_active_lease("alpha").profile
    assert.are.equal(0, draftBeforeRevive.growth.xpQuarters)
    assert.are.equal(10, draftBeforeRevive.wallet.beriBalance)
    assert.are.equal(1, #draftBeforeRevive.pendingDeath.postDeathRewards)
    assert.are.equal(kill_settlement.INCOMING.CREDITED,
      draftBeforeRevive.reconciliation.incomingKills[1].status)

    local revived = deferredEnv.ledger:settle_revival({
      accountKey = "alpha", entryId = "entry_alpha", deathId = "alpha_self_death",
      route = "normal", newVoyageId = "voyage_alpha_2", requestId = "req_alpha_2",
    }, 1016)
    assert.is_true(revived.ok, tostring(revived.reason))
    assert.is_true(revived.settled)
    local afterRevive = deferredEnv.store:get_active_lease("alpha").profile
    assert.are.equal(70, afterRevive.wallet.beriBalance)
    assert.are.equal(200, afterRevive.growth.xpQuarters)
    assert.is_nil(afterRevive.pendingDeath)

    local preEnv = new_env()
    preEnv.acquire("alpha", "entry_alpha", function(draft)
      draft.growth = { level = 1, xpQuarters = 0, skills = { 10 }, choices = {} }
      draft.wallet.beriBalance = 0
    end)
    assert.is_true(preEnv.ledger:record_pending_death({
      accountKey = "alpha", entryId = "entry_alpha", deathId = "alpha_self_death",
      hitOrder = 50, voyageId = "voyage_alpha_1", reviveAtSeconds = 1015, frozenBounty = 60,
    }, 1000).ok)
    local preParams = clue_params("entry_alpha", "pre_death_kill", {
      hitOrder = 40, xpQuarters = 200, beri = 60,
    })
    assert.is_true(preEnv.ledger:register_kill_clue(preParams, 1001).ok)
    local preCredit = preEnv.ledger:credit_kill_reward(preParams, 1001)
    assert.is_true(preCredit.ok)
    assert.is_false(preCredit.result.deferredUntilRevival == true)
    local preDraft = preEnv.store:get_active_lease("alpha").profile
    assert.are.equal(60, preDraft.wallet.beriBalance)
    assert.are.equal(200, preDraft.growth.xpQuarters)
    assert.are.equal(200, preDraft.pendingDeath.growthSnapshot.xpQuarters)
    assert.are.equal(200, preDraft.pendingDeath.xpQuarters)
    assert.are.equal(0, #preDraft.pendingDeath.postDeathRewards)

    local preRevived = preEnv.ledger:settle_revival({
      accountKey = "alpha", entryId = "entry_alpha", deathId = "alpha_self_death",
      route = "normal", newVoyageId = "voyage_alpha_2", requestId = "req_alpha_2",
    }, 1016)
    assert.is_true(preRevived.ok, tostring(preRevived.reason))
    assert.is_true(preRevived.settled)
    local preAfter = preEnv.store:get_active_lease("alpha").profile
    assert.are.equal(60, preAfter.wallet.beriBalance)
    assert.are.equal(0, preAfter.growth.xpQuarters)
  end)

  it("先击沉后阵亡的迟到收益按原航次复活路线处理，免惩罚保留经验", function()
    for _, route in ipairs({ "normal", "revive_now", "revive_safe" }) do
      local env = new_env()
      env.acquire("alpha", "entry_alpha", function(draft)
        draft.growth = { level = 1, xpQuarters = 0, skills = { 10 }, choices = {} }
        draft.reviveCounts = { revive_now = 1, revive_safe = 1 }
      end)
      local params = clue_params()
      assert.is_true(env.ledger:register_kill_clue(params, 1000).ok)
      assert.is_true(env.ledger:record_pending_death({
        accountKey = "alpha", entryId = "entry_alpha", deathId = "lost",
        hitOrder = 11, voyageId = params.killerVoyageId, reviveAtSeconds = 1016,
      }, 1001).ok)
      local revived = env.ledger:settle_revival({
        accountKey = "alpha", entryId = "entry_alpha", deathId = "lost",
        route = route, newVoyageId = "new_ship", requestId = "revive",
      }, 1016)
      assert.is_true(revived.settled, revived.reason)
      assert.is_true(env.ledger:credit_kill_reward(params, 1017).ok)
      assert.is_true(env.ledger:credit_kill_reward(params, 1018).ok)
      local saved = env.store:get_active_lease("alpha").profile
      assert.are.equal(11, saved.deathHistory[1].hitOrder)
      assert.are.equal(route == "revive_safe" and 200 or 0, saved.growth.xpQuarters)
      assert.are.equal(60, saved.wallet.beriBalance)
      assert.are.equal(200, saved.reconciliation.incomingKills[1].xpQuarters)
    end
  end)

  it("击沉经验跨免惩罚和普通复活补发与及时到账一致", function()
    for _, late in ipairs({ false, true }) do
      local env = new_env(function(first) return first end)
      env.acquire("alpha", "entry_alpha", function(draft)
        draft.growth = { level = 2, xpQuarters = 400, skills = { 10, 19 }, choices = {} }
        draft.reviveCounts.revive_safe = 1
      end)
      local params = clue_params()
      assert.is_true(env.ledger:register_kill_clue(params, 1000).ok)
      if not late then assert.is_true(env.ledger:credit_kill_reward(params, 1000).ok) end
      local voyage = params.killerVoyageId
      for i, route in ipairs({ "revive_safe", "normal" }) do
        local at = 1000 + i * 30
        assert.is_true(env.ledger:record_pending_death({
          accountKey = "alpha", entryId = "entry_alpha", deathId = route,
          hitOrder = 10 + i, voyageId = voyage, reviveAtSeconds = at,
        }, at - 25).ok)
        voyage = "ship_" .. i
        assert.is_true(env.ledger:settle_revival({
          accountKey = "alpha", entryId = "entry_alpha", deathId = route,
          route = route, newVoyageId = voyage,
        }, at).settled)
      end
      assert.is_true(env.ledger:credit_kill_reward(params, 1061).ok)
      local saved = env.store:get_active_lease("alpha").profile
      assert.are.same({ 2, 0, { 10 }, 60 }, {
        saved.growth.level, saved.growth.xpQuarters, saved.growth.skills, saved.wallet.beriBalance,
      })
      assert.are.same({ 1, 2, 6 }, saved.growth.choices)
    end
  end)

  it("迟到击沉先补足二级升级再受罚，复活后赚到的经验与重放余额都保留", function()
    for _, route in ipairs({ "normal", "revive_now" }) do
      local env = new_env()
      env.acquire("alpha", "entry_alpha", function(draft)
        draft.growth = { level = 2, xpQuarters = 400, skills = { 10, 19 }, choices = {} }
        draft.reviveCounts = { revive_now = 1, revive_safe = 0 }
      end)
      local params = clue_params()
      assert.is_true(env.ledger:register_kill_clue(params, 1000).ok)
      assert.is_true(env.ledger:record_pending_death({
        accountKey = "alpha", entryId = "entry_alpha", deathId = "lost",
        hitOrder = 11, voyageId = params.killerVoyageId, reviveAtSeconds = 1021,
      }, 1001).ok)
      assert.is_true(env.ledger:settle_revival({
        accountKey = "alpha", entryId = "entry_alpha", deathId = "lost",
        route = route, newVoyageId = "new_ship", requestId = "revive",
      }, 1021).settled)
      assert.is_true(env.ledger:credit_reward({
        accountKey = "alpha", entryId = "entry_alpha", businessId = "later",
        eventType = "pickup", xpQuarters = 100, voyageId = "new_ship",
      }, 1022).ok)
      for at = 1023, 1024 do
        assert.is_true(env.ledger:credit_kill_reward(params, at).ok)
        local saved = env.store:get_active_lease("alpha").profile
        assert.are.same({ 2, 100, { 10 }, 60 }, {
          saved.growth.level, saved.growth.xpQuarters, saved.growth.skills, saved.wallet.beriBalance,
        })
        assert.are.equal(3, #saved.growth.choices)
      end
    end
  end)

  local function upgrade_after_revival()
    local env = new_env(function(first) return first end)
    env.acquire("alpha", "entry_alpha", function(draft)
      draft.growth = { level = 1, xpQuarters = 200, skills = { 10 }, choices = {} }
    end)
    local params = clue_params()
    assert.is_true(env.ledger:register_kill_clue(params, 1000).ok)
    assert.is_true(env.ledger:record_pending_death({
      accountKey = "alpha", entryId = "entry_alpha", deathId = "lost",
      hitOrder = 11, voyageId = params.killerVoyageId, reviveAtSeconds = 1016,
    }, 1001).ok)
    assert.is_true(env.ledger:settle_revival({
      accountKey = "alpha", entryId = "entry_alpha", deathId = "lost",
      route = "normal", newVoyageId = "new_ship",
    }, 1016).settled)
    assert.is_true(env.ledger:credit_reward({
      accountKey = "alpha", entryId = "entry_alpha", businessId = "later",
      eventType = "pickup", xpQuarters = 400, voyageId = "new_ship",
    }, 1017).ok)
    return env, params
  end

  it("迟到升级补扣阵亡时已学的损管，保留复活后学的撞击并补选", function()
    local env, params = upgrade_after_revival()
    assert.is_true(env.ledger:choose_skill({
      accountKey = "alpha", entryId = "entry_alpha", businessId = "chosen", choiceNumber = 2, skillId = 1,
    }, 1018).ok)
    for at = 1019, 1020 do
      assert.is_true(env.ledger:credit_kill_reward(params, at).ok)
      local saved = env.store:read_account_profile({ accountKey = "alpha" }).record
      assert.are.same({ level = 2, xpQuarters = 0, skills = { 1 }, choices = { 2, 6, 10 } }, saved.growth)
      assert.are.equal(10, saved.deathHistory[1].removedSkill)
    end
  end)

  it("补扣后原第二项未达首选等级时退回待选次数，仍可按顺序重学", function()
    local env, params = upgrade_after_revival()
    assert.is_true(env.ledger:choose_skill({
      accountKey = "alpha", entryId = "entry_alpha", businessId = "chosen", choiceNumber = 2, skillId = 2,
    }, 1018).ok)
    local credit = env.ledger:credit_kill_reward(params, 1019)
    assert.is_true(credit.ok, credit.reason)
    assert.are.same({ level = 2, xpQuarters = 0, skills = {}, choices = { 1, 10, 23 } }, credit.profile.growth)
    local picked = env.ledger:choose_skill({
      accountKey = "alpha", entryId = "entry_alpha", businessId = "again", choiceNumber = 1, skillId = 10,
    }, 1020)
    assert.are.same({ 1, 2, 6 }, picked.profile.growth.choices)
  end)

  it("迟到惩罚只扣原先的损管，后一次降级后重学的同名技能保留", function()
    local env, params = upgrade_after_revival()
    assert.is_true(env.ledger:record_pending_death({
      accountKey = "alpha", entryId = "entry_alpha", deathId = "again",
      hitOrder = 12, voyageId = "new_ship", reviveAtSeconds = 1038,
    }, 1018).ok)
    assert.is_true(env.ledger:settle_revival({
      accountKey = "alpha", entryId = "entry_alpha", deathId = "again",
      route = "normal", newVoyageId = "third_ship",
    }, 1038).settled)
    assert.is_true(env.ledger:choose_skill({
      accountKey = "alpha", entryId = "entry_alpha", businessId = "relearn", choiceNumber = 1, skillId = 10,
    }, 1039).ok)
    local saved = env.ledger:credit_kill_reward(params, 1040).profile
    assert.are.same({ 10 }, saved.growth.skills)
    assert.are.equal(10, saved.deathHistory[1].removedSkill)
    assert.is_nil(saved.deathHistory[2].removedSkill)
  end)

  it("一级阵亡前迟到的升级不删除复活后才学习的技能", function()
    local env = new_env()
    env.acquire("alpha", "entry_alpha")
    local params = clue_params(nil, nil, { xpQuarters = 400 })
    assert.is_true(env.ledger:register_kill_clue(params, 1000).ok)
    assert.is_true(env.ledger:record_pending_death({
      accountKey = "alpha", entryId = "entry_alpha", deathId = "lost",
      hitOrder = 11, voyageId = params.killerVoyageId, reviveAtSeconds = 1016,
    }, 1001).ok)
    assert.is_true(env.ledger:settle_revival({
      accountKey = "alpha", entryId = "entry_alpha", deathId = "lost",
      route = "normal", newVoyageId = "new_ship",
    }, 1016).settled)
    assert.is_true(env.ledger:choose_skill({
      accountKey = "alpha", entryId = "entry_alpha", businessId = "chosen", choiceNumber = 1, skillId = 10,
    }, 1017).ok)
    local saved = env.ledger:credit_kill_reward(params, 1018).profile
    assert.are.same({ 10 }, saved.growth.skills)
    assert.are.equal(0, saved.growth.xpQuarters)
  end)

  it("撤销守卫只在乙同代释放或 epoch 前进且查无记录时放行，读失败一律保留线索", function()
    local clue = clue_params("entry_alpha", "death_cancel")
    local activeRecord = {
      accountKey = "bravo",
      lease = { epoch = 1, ownerId = "owner_bravo" },
      reconciliation = { outgoingDeaths = {} },
      deathHistory = {},
    }
    assert.is_false(kill_settlement.can_cancel_clue({ ok = false }, clue))
    assert.is_false(kill_settlement.can_cancel_clue({ ok = true, found = false }, clue))
    assert.is_false(kill_settlement.can_cancel_clue({ ok = true, found = true, record = activeRecord }, clue))

    local withPending = profile_schema.deep_copy(activeRecord)
    withPending.pendingDeath = { deathId = clue.deathId }
    assert.is_false(kill_settlement.can_cancel_clue({ ok = true, found = true, record = withPending }, clue))
    local withOutgoing = profile_schema.deep_copy(activeRecord)
    withOutgoing.reconciliation.outgoingDeaths[1] = { deathId = clue.deathId }
    assert.is_false(kill_settlement.can_cancel_clue({ ok = true, found = true, record = withOutgoing }, clue))

    local released = profile_schema.deep_copy(activeRecord)
    released.lease = { epoch = 1, ownerId = nil, releasedAtSeconds = 1005 }
    assert.is_true(kill_settlement.can_cancel_clue({ ok = true, found = true, record = released }, clue))
    local advanced = profile_schema.deep_copy(activeRecord)
    advanced.lease.epoch = 2
    assert.is_true(kill_settlement.can_cancel_clue({ ok = true, found = true, record = advanced }, clue))
  end)

  it("schema 升级把 reconciliation 数值字段的浮点回读归一化", function()
    local env = new_env()
    env.acquire("alpha", "entry_alpha")
    assert.is_true(env.ledger:register_kill_clue(clue_params("entry_alpha", "death_float"), 1001).ok)
    local raw = env.store:get_active_lease("alpha").profile
    raw.reconciliation.incomingKills[1].xpQuarters = 200.0
    raw.reconciliation.incomingKills[1].beri = 60.0
    raw.reconciliation.incomingKills[1].hitOrder = 10.0
    local upgraded = profile_schema.upgrade_profile(raw)
    assert.is_not_nil(upgraded)
    assert.are.equal(200, upgraded.reconciliation.incomingKills[1].xpQuarters)
    assert.are.equal(60, upgraded.reconciliation.incomingKills[1].beri)
    assert.are.equal(10, upgraded.reconciliation.incomingKills[1].hitOrder)
    assert.is_true(committed_count(env.backend, "alpha") >= 1)
  end)
end)
