-- M2 三路复活 5 事件 120 排列 × 6 切换点（共 720 组）共享离线重放器。
-- 使用生产 profile_store、growth_ledger、revival 规则与 DataStore 存储夹具，每组独立隔离存储与新旧写入者接管。
local profile_schema = require("server.rules.profile_schema")
local profile_store = require("server.rules.profile_store")
local growth_ledger = require("server.rules.growth_ledger")
local revival = require("server.rules.revival")
local combat_protocol = require("common.m1.combat_protocol")
local equipment_rules = require("common.m2.equipment")
local growth_rules = require("common.m2.growth")
local datastore_fixture = require("tests.support.datastore_fixture")

local M = {
  ACCOUNT_KEY = "acct_m2_revive_8",
  DEATH_ID = "death_m2_revive_8_1",
  SUNK_VOYAGE_ID = "voyage_sunk_lv8",
  NEW_VOYAGE_ID = "voyage_registry_new_100",
  FREEZE_T = 123.456,
  REVIVE_DELAY = 50,
  REVIVE_AT = 173.456,
  SPAWN_CONFIRM_T = 190.456,
  CUT_POINTS = 6,
  EVENT_KEYS = { "countdown", "use_now", "use_safe", "wait_buy_ammo", "inflight_kill" },
  EVENT_LABELS = {
    countdown = "倒计时",
    use_now = "使用立即",
    use_safe = "使用免罚",
    wait_buy_ammo = "等待购弹",
    inflight_kill = "在途击沉",
  },
}

local DATASTORE_NAME = "se_cannon100_m2_revive_test"
local SCOPE = "m2_revive_scope"

local function first_index(minimum)
  return minimum
end

local function base_isolation()
  return {
    mapId = "m2_revive_map",
    environment = "studio_test",
    dataStoreName = DATASTORE_NAME,
    testScope = SCOPE,
    testAccountAlias = "m2_revive_replay",
  }
end

local function open_store(backend, writerTag)
  return profile_store.new({
    storage = backend:open_handle(DATASTORE_NAME, SCOPE, writerTag),
    isolation = base_isolation(),
    leaseTtlSeconds = 600,
  })
end

local function open_ledger(store)
  return growth_ledger.new({
    profileStore = store,
    maxLevel = growth_rules.MAX_LEVEL,
    rng = first_index,
  })
end

local function acquire(store, entryId, ownerId, nowSeconds)
  return store:acquire_entry({
    accountKey = M.ACCOUNT_KEY,
    entryId = entryId,
    ownerId = ownerId,
    testAccountAlias = "m2_revive_replay",
  }, nowSeconds)
end

-- 关店后最少保留 1 秒，下一事件在这一秒走完后再执行。
local function step_time(index, after)
  return (after or M.REVIVE_AT) + 1.25 * index
end

local function deep_equal(left, right)
  if type(left) ~= type(right) then return false end
  if type(left) ~= "table" then return left == right end
  for key, value in pairs(left) do
    if not deep_equal(value, right[key]) then return false end
  end
  for key in pairs(right) do
    if left[key] == nil then return false end
  end
  return true
end

local function position_of(order, target)
  for position, key in ipairs(order) do
    if key == target then return position end
  end
  return nil
end

function M.expected_outcome(order)
  for position, key in ipairs(order) do
    if key == "countdown" then return revival.ROUTE.NORMAL, position end
    if key == "use_now" then return revival.ROUTE.REVIVE_NOW, position end
    if key == "use_safe" then return revival.ROUTE.REVIVE_SAFE, position end
  end
  return nil, nil
end

function M.expected_route(order)
  return (M.expected_outcome(order))
end

local function expected_profile(route)
  local isSafe = route == revival.ROUTE.REVIVE_SAFE
  local removedSkill
  if not isSafe then removedSkill = 28 end
  return {
    route = route,
    growth = isSafe and {
      level = 8,
      xpQuarters = 500,
      skills = { 10, 19, 27, 20, 21, 22, 28 },
      choices = { 1, 2, 6 },
    } or {
      level = 7,
      xpQuarters = 200,
      skills = { 10, 19, 27, 20, 21, 22 },
      choices = { 1, 2, 28 },
    },
    equipment = { owned = { 1, 2, 6, 14, 20 }, ammoId = 1 },
    reviveCounts = {
      revive_now = route == revival.ROUTE.REVIVE_NOW and 0 or 1,
      revive_safe = route == revival.ROUTE.REVIVE_SAFE and 0 or 1,
    },
    creditedCounts = { revive_now = 1, revive_safe = 1 },
    wallet = { diamondBalance = 0, beriBalance = 110 },
    removedSkill = removedSkill,
    spentReviveCount = route == revival.ROUTE.NORMAL and 0 or 1,
    requestId = route == revival.ROUTE.REVIVE_NOW and "req-revive-now-1"
      or (route == revival.ROUTE.REVIVE_SAFE and "req-revive-safe-1" or nil),
    receiveSeq = route == revival.ROUTE.REVIVE_NOW and 2
      or (route == revival.ROUTE.REVIVE_SAFE and 3 or 0),
    shieldUntil = M.SPAWN_CONFIRM_T + revival.SHIELD_SECONDS,
  }
end

local function expected_history(expected, entryId, settledAt, deferredReward)
  return {
    deathId = M.DEATH_ID,
    settlementMode = expected.route,
    route = expected.route,
    requestId = expected.requestId,
    opId = profile_schema.make_event_op_id(revival.EVENT_TYPE.SETTLE, M.DEATH_ID),
    entryId = entryId,
    receiveSeq = expected.receiveSeq,
    previousVoyageId = M.SUNK_VOYAGE_ID,
    newVoyageId = M.NEW_VOYAGE_ID,
    settledAtSeconds = settledAt,
    removedSkill = expected.removedSkill,
    spentReviveCount = expected.spentReviveCount,
    beriDelta = deferredReward and 60 or 0,
    xpQuartersDelta = deferredReward and 200 or 0,
  }
end

local function check_settled_profile(profile, expected, check, prefix)
  check(type(profile) == "table", prefix .. "_profile_present")
  if type(profile) ~= "table" then return nil end
  check(profile.pendingDeath == nil, prefix .. "_pending_cleared")
  check(deep_equal(profile.growth, expected.growth), prefix .. "_growth_full",
    profile.growth and (tostring(profile.growth.level) .. ":" .. tostring(profile.growth.xpQuarters)) or nil)
  check(deep_equal(profile.equipment, expected.equipment), prefix .. "_equipment_full")
  check(deep_equal(profile.reviveCounts, expected.reviveCounts), prefix .. "_revive_counts_full",
    profile.reviveCounts and (tostring(profile.reviveCounts.revive_now) .. "/"
      .. tostring(profile.reviveCounts.revive_safe)) or nil)
  check(deep_equal(profile.wallet, expected.wallet), prefix .. "_wallet_full",
    profile.wallet and profile.wallet.beriBalance or nil)
  check(type(profile.entitlements) == "table"
    and deep_equal(profile.entitlements.creditedCounts, expected.creditedCounts),
    prefix .. "_credited_counts_full")

  local summary = revival.ship_summary(profile)
  local isSafe = expected.route == revival.ROUTE.REVIVE_SAFE
  check(summary.level == expected.growth.level and summary.xpQuarters == expected.growth.xpQuarters
    and summary.experience == expected.growth.xpQuarters / 4
    and summary.xpToNext == (isSafe and 450 or 400), prefix .. "_summary_growth",
    tostring(summary.level) .. ":" .. tostring(summary.experience))
  check(summary.hullTier == (isSafe and 3 or 2) and summary.cannonCount == (isSafe and 8 or 4),
    prefix .. "_summary_ship", tostring(summary.hullTier) .. ":" .. tostring(summary.cannonCount))
  check(summary.beriBalance == 110 and summary.hasSolidAmmo == true,
    prefix .. "_summary_wallet_ammo", summary.beriBalance)
  return summary
end

local function check_revival_spawn(profile, expected, settledAt, confirmed, check, prefix)
  local expectedSpawn = {
    deathId = M.DEATH_ID,
    voyageId = M.NEW_VOYAGE_ID,
    previousVoyageId = M.SUNK_VOYAGE_ID,
    settlementMode = expected.route,
    committedAtSeconds = settledAt,
    spawnedConfirmed = confirmed,
    shieldDurationSeconds = revival.SHIELD_SECONDS,
  }
  if confirmed then
    expectedSpawn.firstSpawnAtSeconds = M.SPAWN_CONFIRM_T
    expectedSpawn.shieldUntilSeconds = expected.shieldUntil
  end
  check(deep_equal(profile.revivalSpawn, expectedSpawn), prefix .. "_spawn_full")
  if not confirmed then return end

  local state = revival.get_spawn_state(profile, M.SPAWN_CONFIRM_T + 1)
  check(state.state == "spawned" and state.needsSpawn == false
    and state.settlementMode == expected.route
    and state.voyageId == M.NEW_VOYAGE_ID and state.previousVoyageId == M.SUNK_VOYAGE_ID
    and state.shieldStarted == true and state.firstSpawnAtSeconds == M.SPAWN_CONFIRM_T
    and state.shieldUntilSeconds == expected.shieldUntil
    and state.shieldDurationSeconds == revival.SHIELD_SECONDS
    and state.streak == 0 and deep_equal(state.reviveCounts, expected.reviveCounts),
    prefix .. "_spawn_state", state.state)
end

local function is_rejected_lease_write(result)
  if type(result) ~= "table" or result.ok ~= false or result.mutated ~= false then return false end
  local reason = result.reason
  return reason == profile_schema.CANCEL_REASON.LEASE_LOST
    or reason == profile_schema.CANCEL_REASON.EPOCH_MISMATCH
    or reason == profile_schema.CANCEL_REASON.LEASE_EXPIRED
    or reason == profile_schema.CANCEL_REASON.LEASE_RENEW_FAILED
end

local function verify_stale_ledger(backend, ledger, entryId, storageKey, label, nowSeconds, check)
  local beforeRaw = backend:peek_raw(DATASTORE_NAME, SCOPE, storageKey)
  local beforeRevision = beforeRaw and beforeRaw.revision
  local beforeCalls = #backend.calls
  local settle = ledger:settle_revival({
    accountKey = M.ACCOUNT_KEY,
    entryId = entryId,
    deathId = M.DEATH_ID,
    route = revival.ROUTE.REVIVE_NOW,
    requestId = label .. "-settle",
    newVoyageId = "voyage_" .. label,
  }, nowSeconds + 0.001)
  local settleRejected = is_rejected_lease_write(settle)
  check(settleRejected, label .. "_settle_rejected", settle and settle.reason)

  local reward = ledger:credit_reward({
    accountKey = M.ACCOUNT_KEY,
    entryId = entryId,
    eventType = "kill_reward",
    businessId = label .. "-reward",
    hitOrder = 102,
    xpQuarters = 4,
    beri = 1,
  }, nowSeconds + 0.002)
  local rewardRejected = is_rejected_lease_write(reward)
  check(rewardRejected, label .. "_reward_rejected", reward and reward.reason)

  local afterRaw = backend:peek_raw(DATASTORE_NAME, SCOPE, storageKey)
  local rawUnchanged = deep_equal(beforeRaw, afterRaw)
  check(rawUnchanged, label .. "_raw_unchanged")
  check(afterRaw ~= nil and afterRaw.revision == beforeRevision, label .. "_revision_unchanged",
    afterRaw and afterRaw.revision)
  local committed = 0
  for index = beforeCalls + 1, #backend.calls do
    local call = backend.calls[index]
    if call.op == "update" and call.outcome == "committed" then
      committed = committed + 1
    end
  end
  check(committed == 0, label .. "_no_committed_write", committed)
  return settleRejected and rewardRejected and rawUnchanged and committed == 0
end

function M.permutations()
  local result = {}
  local items = M.EVENT_KEYS
  local perm = {}
  local used = {}
  local function visit(depth)
    if depth > 5 then
      local copy = {}
      for index = 1, 5 do copy[index] = items[perm[index]] end
      result[#result + 1] = { permIndex = #result + 1, order = copy }
      return
    end
    for index = 1, 5 do
      if not used[index] then
        used[index] = true
        perm[depth] = index
        visit(depth + 1)
        used[index] = nil
      end
    end
  end
  visit(1)
  return result
end

local function record_problem(env, label, detail)
  env.problems[#env.problems + 1] = label
    .. (detail ~= nil and ("(" .. tostring(detail) .. ")") or "")
end

local function execute_event(env, key, atSeconds)
  local base = { accountKey = M.ACCOUNT_KEY, entryId = env.entryId, newVoyageId = M.NEW_VOYAGE_ID }
  if key == "countdown" then
    base.deathId = M.DEATH_ID
    return env.ledger:tick_revival(base, atSeconds)
  end
  if key == "use_now" then
    base.deathId = M.DEATH_ID
    base.route = revival.ROUTE.REVIVE_NOW
    base.requestId = "req-revive-now-1"
    base.receiveSeq = 2
    return env.ledger:settle_revival(base, atSeconds)
  end
  if key == "use_safe" then
    base.deathId = M.DEATH_ID
    base.route = revival.ROUTE.REVIVE_SAFE
    base.requestId = "req-revive-safe-1"
    base.receiveSeq = 3
    return env.ledger:settle_revival(base, atSeconds)
  end
  if key == "wait_buy_ammo" then
    local beforeLease = env.ledger.profileStore:get_active_lease(M.ACCOUNT_KEY)
    local pendingBefore = beforeLease ~= nil and beforeLease.profile.pendingDeath ~= nil
    local shopOpen = env.ledger:set_revival_pause({
      accountKey = M.ACCOUNT_KEY, entryId = env.entryId, deathId = M.DEATH_ID, shopOpen = true,
    }, atSeconds)
    local minHold = revival.MIN_HOLD_SECONDS
    if pendingBefore then
      env.pendingPauseChecks = env.pendingPauseChecks + 1
      local shopOpenOk = shopOpen.ok == true and shopOpen.paused == true and shopOpen.mutated == true
      if not shopOpenOk then
        record_problem(env, "shop_pause_open_failed",
          tostring(shopOpen.reason) .. ":" .. tostring(shopOpen.paused))
      end
      if type(shopOpen.remainingSeconds) ~= "number" or shopOpen.remainingSeconds < minHold then
        record_problem(env, "shop_pause_minimum_hold", shopOpen.remainingSeconds)
      end
      local openLease = env.ledger.profileStore:get_active_lease(M.ACCOUNT_KEY)
      local openPending = openLease and openLease.profile.pendingDeath
      if not openPending or type(openPending.pauseReasons) ~= "table"
        or openPending.pauseReasons.shop ~= true or openPending.pausedAtSeconds == nil then
        record_problem(env, "shop_pause_not_persisted")
      end
      local held = env.ledger:tick_revival({
        accountKey = M.ACCOUNT_KEY, entryId = env.entryId, deathId = M.DEATH_ID,
      }, atSeconds + 0.01)
      if held.ok ~= true or held.settled ~= false or held.mutated ~= false
        or held.paused ~= true or held.reason ~= "countdown_paused"
        or type(held.remainingSeconds) ~= "number" or held.remainingSeconds < minHold then
        record_problem(env, "shop_failed_to_hold_normal_expiry",
          tostring(held.reason) .. ":" .. tostring(held.remainingSeconds))
      end
    elseif shopOpen.ok ~= false or shopOpen.mutated ~= false
      or shopOpen.reason ~= "no_pending_death" then
      record_problem(env, "shop_open_after_settlement_failed",
        tostring(shopOpen.ok) .. ":" .. tostring(shopOpen.reason))
    end
    local buy = env.ledger:purchase({
      accountKey = M.ACCOUNT_KEY, entryId = env.entryId, businessId = "buy-solid-wait-1", itemId = 2,
    }, atSeconds + 0.02)
    if buy.ok ~= true then record_problem(env, "buy_solid_failed", buy.reason) end
    if pendingBefore then env.pendingPauseChecks = env.pendingPauseChecks + 1 end
    local shopClose = env.ledger:set_revival_pause({
      accountKey = M.ACCOUNT_KEY, entryId = env.entryId, deathId = M.DEATH_ID, shopOpen = false,
    }, atSeconds + 0.05)
    if pendingBefore then
      if shopClose.ok ~= true or shopClose.paused ~= false or shopClose.mutated ~= true then
        record_problem(env, "shop_pause_close_failed",
          tostring(shopClose.reason) .. ":" .. tostring(shopClose.paused))
      end
      if type(shopClose.remainingSeconds) ~= "number" or shopClose.remainingSeconds < minHold then
        record_problem(env, "shop_resume_minimum_hold", shopClose.remainingSeconds)
      end
      local closeLease = env.ledger.profileStore:get_active_lease(M.ACCOUNT_KEY)
      local closePending = closeLease and closeLease.profile.pendingDeath
      if not closePending or closePending.pausedAtSeconds ~= nil
        or type(closePending.pauseReasons) ~= "table" or closePending.pauseReasons.shop ~= nil then
        record_problem(env, "shop_pause_not_cleared_on_close")
      end
      local resumed = env.ledger:tick_revival({
        accountKey = M.ACCOUNT_KEY, entryId = env.entryId, deathId = M.DEATH_ID,
      }, atSeconds + 0.06)
      if resumed.ok ~= true or resumed.settled ~= false or resumed.mutated ~= false
        or resumed.paused ~= false or resumed.reason ~= "countdown_not_due"
        or type(resumed.remainingSeconds) ~= "number"
        or resumed.remainingSeconds <= 0 or resumed.remainingSeconds >= minHold then
        record_problem(env, "shop_countdown_not_resumed",
          tostring(resumed.reason) .. ":" .. tostring(resumed.remainingSeconds))
      end
    elseif shopClose.ok ~= false or shopClose.mutated ~= false
      or shopClose.reason ~= "no_pending_death" then
      record_problem(env, "shop_close_after_settlement_failed",
        tostring(shopClose.ok) .. ":" .. tostring(shopClose.reason))
    end
    return buy
  end
  if key == "inflight_kill" then
    return env.ledger:credit_reward({
      accountKey = M.ACCOUNT_KEY,
      entryId = env.entryId,
      eventType = "kill_reward",
      businessId = "kill-inflight-lv1-1",
      hitOrder = 101,
      xpQuarters = 200,
      beri = 60,
      metadata = { victimLevel = 1 },
    }, atSeconds)
  end
  error("unknown replay event: " .. tostring(key))
end

local function seed_level_eight(store, entryId)
  return store:apply_account_mutation({
    accountKey = M.ACCOUNT_KEY,
    entryId = entryId,
    opId = "seed-m2-revive-lv8",
    opType = "seed_fixture",
    mutator = function(draft)
      draft.growth = {
        level = 8,
        xpQuarters = 300,
        skills = { 10, 19, 27, 20, 21, 22, 28 },
        choices = { 1, 2, 6 },
      }
      draft.wallet.beriBalance = 150
      draft.equipment = equipment_rules.new()
      draft.reviveCounts = { revive_now = 1, revive_safe = 1 }
      draft.entitlements.creditedCounts.revive_now = 1
      draft.entitlements.creditedCounts.revive_safe = 1
      return true, { seeded = true }
    end,
  }, M.FREEZE_T)
end

function M.run_group(spec)
  local order = spec.order
  local cutPoint = spec.cutPoint
  local permIndex = spec.permIndex or 1
  local expectedRoute, routePosition = M.expected_outcome(order)
  local entryA = "entry-owner-A"
  local entryB = "entry-rejoin-B"
  local entryC = "entry-after-spawn-C"
  local expectedWriter = routePosition <= cutPoint and "A" or "B"
  local expectedEntry = expectedWriter == "A" and entryA or entryB
  local inflightPosition = position_of(order, "inflight_kill")
  local deferredReward = inflightPosition ~= nil and inflightPosition < routePosition
  local expected = expected_profile(expectedRoute)
  local problems = {}
  local function check(cond, label, detail)
    if not cond then
      problems[#problems + 1] = label .. (detail ~= nil and ("(" .. tostring(detail) .. ")") or "")
    end
  end

  local backend = datastore_fixture.new()
  local storeA = open_store(backend, "writer-A")
  local ledgerA = open_ledger(storeA)
  local acquiredA = acquire(storeA, entryA, "owner-A", M.FREEZE_T)
  check(acquiredA.ok == true and acquiredA.createdNew == true, "initial_acquire", acquiredA.reason)

  local seeded = seed_level_eight(storeA, entryA)
  check(seeded.ok == true, "seed_lv8", seeded.reason)
  local initialSummary = revival.ship_summary(storeA:get_active_lease(M.ACCOUNT_KEY).profile)
  check(initialSummary.level == 8 and initialSummary.experience == 75 and initialSummary.xpToNext == 450,
    "initial_level_xp")
  check(initialSummary.hullTier == 3 and initialSummary.cannonCount == 8, "initial_cannon")

  local frozen = ledgerA:record_pending_death({
    accountKey = M.ACCOUNT_KEY,
    entryId = entryA,
    voyageId = M.SUNK_VOYAGE_ID,
    deathId = M.DEATH_ID,
    hitOrder = 100,
    frozenBounty = 70,
  }, M.FREEZE_T)
  check(frozen.ok == true and frozen.mutated == true, "freeze_ok", frozen.reason)
  local pending = frozen.profile and frozen.profile.pendingDeath
  check(pending ~= nil and math.abs(pending.reviveAtSeconds - M.REVIVE_AT) < 1e-6,
    "freeze_delay_50_float", pending and pending.reviveAtSeconds)
  check(pending and pending.voyageId == M.SUNK_VOYAGE_ID and pending.entryId == entryA, "freeze_voyage_entry")

  local settlementWrites = 0
  local settlementWriters = { A = 0, B = 0 }
  local committedSettlementWriter = nil
  local committedSettlementAt = nil
  local function perform(env, key, at, writer)
    local result = execute_event(env, key, at)
    if result.settled and result.mutated then
      settlementWrites = settlementWrites + 1
      settlementWriters[writer] = (settlementWriters[writer] or 0) + 1
      committedSettlementWriter = writer
      committedSettlementAt = at
    end
    return result
  end
  local envA = {
    ledger = ledgerA,
    entryId = entryA,
    problems = problems,
    pendingPauseChecks = 0,
  }
  for index = 1, cutPoint do
    perform(envA, order[index], step_time(index), "A")
  end

  -- 切换点：释放旧持有者并重建全新 store / ledger / owner / entryId，随后在新所有者上重放全部 5 事件。
  local switchNow = cutPoint == 0 and (M.FREEZE_T + 40) or (step_time(cutPoint) + 0.1)
  local released = storeA:release_entry({ accountKey = M.ACCOUNT_KEY, entryId = entryA }, switchNow)
  check(released.ok == true and released.released == true, "release_owner_A", released.reason)

  local storeB = open_store(backend, "writer-B")
  local ledgerB = open_ledger(storeB)
  local rejoinNow = switchNow + 0.02
  local acquiredB = acquire(storeB, entryB, "owner-B", rejoinNow)
  check(acquiredB.ok == true and acquiredB.createdNew == false, "reacquire_owner_B", acquiredB.reason)

  local revAtSwitch = storeB:get_active_lease(M.ACCOUNT_KEY).profile.revision
  local staleEntryRes = ledgerB:settle_revival({
    accountKey = M.ACCOUNT_KEY, entryId = entryA, deathId = M.DEATH_ID, route = revival.ROUTE.REVIVE_NOW,
    newVoyageId = "voyage_registry_should_not_use",
  }, rejoinNow + 0.01)
  check(staleEntryRes.ok == false and staleEntryRes.reason == profile_schema.CANCEL_REASON.LEASE_LOST
    and staleEntryRes.mutated == false, "old_entry_rejected", staleEntryRes.reason)

  local staleDeathRes = ledgerB:settle_revival({
    accountKey = M.ACCOUNT_KEY, entryId = entryB, deathId = "stale_old_death_999",
    route = revival.ROUTE.REVIVE_NOW, newVoyageId = "voyage_registry_should_not_use",
  }, rejoinNow + 0.015)
  local leaseProfileAfterStale = storeB:get_active_lease(M.ACCOUNT_KEY).profile
  check(staleDeathRes.ok == false and (staleDeathRes.reason == "death_mismatch"
    or staleDeathRes.reason == "no_pending_death"), "stale_death_rejected", staleDeathRes.reason)
  if leaseProfileAfterStale.pendingDeath then
    check(leaseProfileAfterStale.reviveCounts.revive_now == 1 and leaseProfileAfterStale.reviveCounts.revive_safe == 1,
      "stale_death_no_deduction")
  end
  check(storeB:get_active_lease(M.ACCOUNT_KEY).profile.revision == revAtSwitch, "stale_requests_zero_writes")

  local spawnObservedBeforeRebuild = false
  if leaseProfileAfterStale.pendingDeath == nil and leaseProfileAfterStale.revivalSpawn then
    spawnObservedBeforeRebuild = true
    local state = revival.get_spawn_state(leaseProfileAfterStale, rejoinNow)
    check(state.state == "committed_pending_spawn" and state.needsSpawn == true
      and state.shieldUntil == nil and state.shieldStarted == false,
      "pending_spawn_distinguished_on_rejoin", state.state)
  end

  local envB = {
    ledger = ledgerB,
    entryId = entryB,
    problems = problems,
    pendingPauseChecks = 0,
  }
  local replayStart = math.max(M.REVIVE_AT, rejoinNow)
  local expectedSettledAt = expectedWriter == "A"
    and step_time(routePosition) or step_time(routePosition, replayStart)
  local expectedHistory = expected_history(expected, expectedEntry, expectedSettledAt, deferredReward)
  for index, key in ipairs(order) do
    perform(envB, key, step_time(index, replayStart), "B")
  end

  -- 在新所有者上再次重放三路结算请求，验证修订号与账面完全不再变化。
  local revAfterReplay = storeB:get_active_lease(M.ACCOUNT_KEY).profile.revision
  for _, key in ipairs({ "countdown", "use_now", "use_safe" }) do
    perform(envB, key, step_time(#order, replayStart) + 0.5, "B")
  end
  local leaseB = storeB:get_active_lease(M.ACCOUNT_KEY)
  local rawB = backend:peek_raw(DATASTORE_NAME, SCOPE, leaseB.storageKey)
  check(leaseB.profile.revision == revAfterReplay, "replay_revision_unchanged")
  check(deep_equal(leaseB.profile, rawB), "b_lease_matches_persisted")
  check_settled_profile(rawB, expected, check, "b_persisted")
  local historyCountB = 0
  for _, entry in ipairs(rawB.deathHistory or {}) do
    if entry.deathId == M.DEATH_ID then historyCountB = historyCountB + 1 end
  end
  check(historyCountB == 1 and #rawB.deathHistory == 1, "death_settled_once",
    tostring(historyCountB))
  check(deep_equal(rawB.deathHistory[1], expectedHistory), "b_history_full")
  check_revival_spawn(rawB, expected, expectedSettledAt, false, check, "b_pre_confirm")

  local otherWriter = expectedWriter == "A" and "B" or "A"
  check(settlementWrites == 1, "single_settlement_across_owners", settlementWrites)
  check(settlementWriters[expectedWriter] == 1 and settlementWriters[otherWriter] == 0,
    "expected_writer_" .. expectedWriter,
    "actual=" .. tostring(committedSettlementWriter) .. ",writes=" .. tostring(settlementWrites))
  check(committedSettlementWriter == expectedWriter, "settlement_winner_" .. expectedWriter,
    committedSettlementWriter)
  check(committedSettlementAt ~= nil
    and math.abs(committedSettlementAt - expectedSettledAt) < 1e-6,
    "settlement_time_matches_expected_writer",
    tostring(committedSettlementAt) .. ":" .. tostring(expectedSettledAt))

  local spawnBeforeConfirm = revival.get_spawn_state(rawB, M.SPAWN_CONFIRM_T - 0.1)
  check(spawnBeforeConfirm.state == "committed_pending_spawn" and spawnBeforeConfirm.needsSpawn == true
    and spawnBeforeConfirm.voyageId == M.NEW_VOYAGE_ID and spawnBeforeConfirm.shieldUntil == nil,
    "committed_before_build_state", spawnBeforeConfirm.state)
  local preBuildCombat = revival.build_combat_state(rawB, { shieldUntilSeconds = spawnBeforeConfirm.shieldUntil })
  check(combat_protocol.valid_state(preBuildCombat) == true and preBuildCombat.shieldUntil == nil
    and preBuildCombat.hp == preBuildCombat.maxHp and preBuildCombat.streak == 0,
    "pre_build_combat_full_hp_no_shield_yet")

  local confirmed = ledgerB:confirm_revival_spawn({
    accountKey = M.ACCOUNT_KEY, entryId = entryB, voyageId = spawnBeforeConfirm.voyageId,
  }, M.SPAWN_CONFIRM_T)
  local expectedShieldUntil = expected.shieldUntil
  check(confirmed.ok == true and confirmed.mutated == true
    and confirmed.firstSpawnAtSeconds == M.SPAWN_CONFIRM_T
    and confirmed.shieldUntilSeconds == expectedShieldUntil,
    "confirm_spawn_shield_5", confirmed.shieldUntilSeconds)
  local rawConfirmed = backend:peek_raw(DATASTORE_NAME, SCOPE, leaseB.storageKey)
  check_settled_profile(rawConfirmed, expected, check, "confirmed_b_persisted")
  check(deep_equal(rawConfirmed.deathHistory[1], expectedHistory), "confirmed_b_history_full")
  check_revival_spawn(rawConfirmed, expected, expectedSettledAt, true, check, "confirmed_b_persisted")

  -- 建船后再次切换所有者（owner C），核对沿用同一出船编号与原护盾到期时刻、不触发二次结算。
  local releasedB = storeB:release_entry({ accountKey = M.ACCOUNT_KEY, entryId = entryB }, M.SPAWN_CONFIRM_T + 0.5)
  check(releasedB.ok == true, "release_owner_B_after_build")
  local storeC = open_store(backend, "writer-C")
  local ledgerC = open_ledger(storeC)
  local acquiredC = acquire(storeC, entryC, "owner-C", M.SPAWN_CONFIRM_T + 1)
  check(acquiredC.ok == true, "reacquire_owner_C_after_build", acquiredC.reason)
  local leaseC = storeC:get_active_lease(M.ACCOUNT_KEY)
  local profileC = leaseC.profile
  local rawC = backend:peek_raw(DATASTORE_NAME, SCOPE, leaseC.storageKey)
  check(deep_equal(profileC, rawC), "c_return_matches_persisted")
  check_settled_profile(profileC, expected, check, "c_returned")
  check_settled_profile(rawC, expected, check, "c_persisted")
  check(deep_equal(rawC.deathHistory[1], expectedHistory), "c_persisted_history_full")
  check_revival_spawn(profileC, expected, expectedSettledAt, true, check, "c_returned")
  check_revival_spawn(rawC, expected, expectedSettledAt, true, check, "c_persisted")
  local settleOps = 0
  for opId in pairs(rawC.processedOps or {}) do
    if opId:match("^revive_settle:") then settleOps = settleOps + 1 end
  end
  check(rawC.processedOps[expectedHistory.opId] ~= nil and settleOps == 1,
    "settlement_op_persisted_once", settleOps)

  local spawnAfter = revival.get_spawn_state(rawC, M.SPAWN_CONFIRM_T + 1)
  check(spawnAfter.state == "spawned" and spawnAfter.needsSpawn == false
    and spawnAfter.voyageId == M.NEW_VOYAGE_ID and spawnAfter.shieldUntil == expectedShieldUntil,
    "after_build_rejoin_keeps_voyage_and_shield", spawnAfter.state)
  local combatC = revival.build_combat_state(rawC, { shieldUntilSeconds = spawnAfter.shieldUntil })
  local expectedCombatGrowth = {
    level = expected.growth.level,
    experience = expected.growth.xpQuarters / 4,
    balance = 110,
    skills = profile_schema.deep_copy(expected.growth.skills),
    choices = profile_schema.deep_copy(expected.growth.choices),
    pendingChoices = expected.growth.level - #expected.growth.skills,
  }
  local isSafe = expectedRoute == revival.ROUTE.REVIVE_SAFE
  check(combat_protocol.valid_state(combatC) == true and combatC.shieldUntil == expectedShieldUntil
    and combatC.hp == combatC.maxHp and combatC.streak == 0 and combatC.death == nil
    and combatC.ammoId == 1 and deep_equal(combatC.ownedAmmo, { 1, 2 })
    and deep_equal(combatC.equipment, { owned = { 6, 14, 20 } })
    and combatC.hullTier == (isSafe and 3 or 2)
    and deep_equal(combatC.growth, expectedCombatGrowth), "spawned_combat_state_valid")

  local staleWriterRejections = 0
  local staleWriters = {
    { name = "A", ledger = ledgerA, entryId = entryA },
    { name = "B", ledger = ledgerB, entryId = entryB },
  }
  for _, stale in ipairs(staleWriters) do
    local label = "stale_old_" .. stale.name .. "_after_C"
    local rejected = verify_stale_ledger(
      backend, stale.ledger, stale.entryId, leaseC.storageKey, label, M.SPAWN_CONFIRM_T + 1, check)
    if rejected then staleWriterRejections = staleWriterRejections + 1 end
  end
  check(deep_equal(backend:peek_raw(DATASTORE_NAME, SCOPE, leaseC.storageKey), rawC),
    "c_raw_unchanged_after_stale_old_writers")

  local beforeLateCalls = #backend.calls
  local beforeLateRaw = backend:peek_raw(DATASTORE_NAME, SCOPE, leaseC.storageKey)
  local lateConfirm = ledgerC:confirm_revival_spawn({
    accountKey = M.ACCOUNT_KEY, entryId = entryC, voyageId = M.NEW_VOYAGE_ID,
  }, expectedShieldUntil + 1)
  check(lateConfirm.ok == true and lateConfirm.idempotentReplay == true
    and lateConfirm.mutated == false and lateConfirm.shieldUntilSeconds == expectedShieldUntil
    and lateConfirm.firstSpawnAtSeconds == M.SPAWN_CONFIRM_T,
    "reconfirm_keeps_shield_deadline", lateConfirm.shieldUntilSeconds)
  local rawAfterC = backend:peek_raw(DATASTORE_NAME, SCOPE, leaseC.storageKey)
  check(deep_equal(rawAfterC, beforeLateRaw), "late_confirm_raw_unchanged")
  local lateCommitted = 0
  for index = beforeLateCalls + 1, #backend.calls do
    local call = backend.calls[index]
    if call.op == "update" and call.outcome == "committed" then
      lateCommitted = lateCommitted + 1
    end
  end
  check(lateCommitted == 0, "late_confirm_zero_committed_writes", lateCommitted)
  check_settled_profile(rawAfterC, expected, check, "final_c_persisted")
  check_revival_spawn(rawAfterC, expected, expectedSettledAt, true, check, "final_c_persisted")

  local deathEntry = rawAfterC.deathHistory and rawAfterC.deathHistory[1]
  local historyCountForDeath = 0
  for _, entry in ipairs(rawAfterC.deathHistory or {}) do
    if entry.deathId == M.DEATH_ID then historyCountForDeath = historyCountForDeath + 1 end
  end
  local settlementWriter = deathEntry and (deathEntry.entryId == entryA and "A"
    or (deathEntry.entryId == entryB and "B" or nil)) or nil
  local summaryC = revival.ship_summary(rawAfterC)

  return {
    permIndex = permIndex,
    cutPoint = cutPoint,
    order = table.concat(order, "|"),
    expectedRoute = expectedRoute,
    expectedWriter = expectedWriter,
    settlementWriter = settlementWriter,
    settlementMode = deathEntry and deathEntry.settlementMode or nil,
    deathHistoryCount = #rawAfterC.deathHistory,
    deathEntryCount = historyCountForDeath,
    settleMutations = settlementWrites,
    reviveNowLeft = rawAfterC.reviveCounts.revive_now,
    reviveSafeLeft = rawAfterC.reviveCounts.revive_safe,
    beriBalance = summaryC.beriBalance,
    level = summaryC.level,
    experience = summaryC.experience,
    xpQuarters = summaryC.xpQuarters,
    xpToNext = summaryC.xpToNext,
    cannonCount = summaryC.cannonCount,
    hullTier = summaryC.hullTier,
    choices = summaryC.choices,
    removedSkill = deathEntry and deathEntry.removedSkill or nil,
    newVoyageId = rawAfterC.revivalSpawn and rawAfterC.revivalSpawn.voyageId or nil,
    shieldUntil = rawAfterC.revivalSpawn and rawAfterC.revivalSpawn.shieldUntilSeconds or nil,
    pendingPauseChecks = envA.pendingPauseChecks + envB.pendingPauseChecks,
    staleWriterRejections = staleWriterRejections,
    observedCommittedBeforeBuildOnSwitch = spawnObservedBeforeRebuild,
    passed = #problems == 0,
    problems = problems,
  }
end

function M.run_all(options)
  local cfg = type(options) == "table" and options or {}
  local startedAt = os.clock()
  local perms = M.permutations()
  local rows = {}
  local byRoute = { normal = 0, revive_now = 0, revive_safe = 0 }
  local byExpectedWriter = { A = 0, B = 0 }
  local bySettlementWriter = { A = 0, B = 0 }
  local byCutPoint = { [0] = 0 }
  for cut = 1, M.CUT_POINTS - 1 do byCutPoint[cut] = 0 end
  local failed = 0
  local observedRebuildBeforeSpawnCount = 0
  local pendingPauseChecks = 0
  local staleWriterRejections = 0

  for _, perm in ipairs(perms) do
    if not cfg.permFilter or cfg.permFilter(perm.permIndex) then
      for cutPoint = 0, M.CUT_POINTS - 1 do
        local row = M.run_group({
          permIndex = perm.permIndex,
          cutPoint = cutPoint,
          order = perm.order,
        })
        rows[#rows + 1] = row
        if byExpectedWriter[row.expectedWriter] ~= nil then
          byExpectedWriter[row.expectedWriter] = byExpectedWriter[row.expectedWriter] + 1
        end
        if bySettlementWriter[row.settlementWriter] ~= nil then
          bySettlementWriter[row.settlementWriter] = bySettlementWriter[row.settlementWriter] + 1
        end
        pendingPauseChecks = pendingPauseChecks + (row.pendingPauseChecks or 0)
        staleWriterRejections = staleWriterRejections + (row.staleWriterRejections or 0)
        if row.passed then
          byRoute[row.settlementMode] = (byRoute[row.settlementMode] or 0) + 1
          byCutPoint[row.cutPoint] = (byCutPoint[row.cutPoint] or 0) + 1
        else
          failed = failed + 1
        end
        if row.observedCommittedBeforeBuildOnSwitch then
          observedRebuildBeforeSpawnCount = observedRebuildBeforeSpawnCount + 1
        end
      end
    end
  end

  return {
    total = #rows,
    passed = #rows - failed,
    failed = failed,
    expectedTotal = 120 * M.CUT_POINTS,
    permutationsCount = #perms,
    cutPointsPerPermutation = M.CUT_POINTS,
    byRoute = byRoute,
    byExpectedWriter = byExpectedWriter,
    bySettlementWriter = bySettlementWriter,
    byCutPoint = byCutPoint,
    pendingPauseChecks = pendingPauseChecks,
    staleWriterRejections = staleWriterRejections,
    observedRebuildBeforeSpawnCount = observedRebuildBeforeSpawnCount,
    durationSeconds = os.clock() - startedAt,
    rows = rows,
  }
end

function M.format_summary(summary)
  local lines = {
    string.format("M2 三路复活离线重放：total=%d passed=%d failed=%d permutations=%d cuts=%d",
      summary.total, summary.passed, summary.failed, summary.permutationsCount, summary.cutPointsPerPermutation),
    string.format("按胜出路线分组：normal=%d revive_now=%d revive_safe=%d",
      summary.byRoute.normal or 0, summary.byRoute.revive_now or 0, summary.byRoute.revive_safe or 0),
    string.format("按结算写入者分组：expectedA=%d expectedB=%d actualA=%d actualB=%d",
      summary.byExpectedWriter.A or 0, summary.byExpectedWriter.B or 0,
      summary.bySettlementWriter.A or 0, summary.bySettlementWriter.B or 0),
    string.format("关键断言计数：pendingPauseChecks=%d staleWriterRejections=%d",
      summary.pendingPauseChecks or 0, summary.staleWriterRejections or 0),
  }
  local cutParts = {}
  for cut = 0, M.CUT_POINTS - 1 do
    cutParts[#cutParts + 1] = string.format("k=%d:%d", cut, summary.byCutPoint[cut] or 0)
  end
  lines[#lines + 1] = "按切换点通过数：" .. table.concat(cutParts, " ")
  lines[#lines + 1] = string.format("切换时捕获已写档未建船状态组数=%d，耗时=%.3fs",
    summary.observedRebuildBeforeSpawnCount or 0, summary.durationSeconds or 0)
  return table.concat(lines, "\n")
end

local CSV_HEADER = table.concat({
  "groupIndex", "permIndex", "cutPoint", "order", "expectedRoute", "expectedWriter",
  "settlementWriter", "settlementMode", "pendingPauseChecks", "staleWriterRejections",
  "deathHistoryCount", "settleMutations", "reviveNowLeft", "reviveSafeLeft",
  "beriBalance", "level", "experience", "xpToNext", "cannonCount", "hullTier",
  "removedSkill", "passed",
}, ",")

local function csv_field(value)
  if value == nil then return "" end
  if type(value) == "boolean" then return value and "true" or "false" end
  return tostring(value)
end

-- 导出全部逐组核对结果 CSV，供离线复核或外部表格汇总。
function M.format_csv_rows(summary)
  local lines = { CSV_HEADER }
  for index, row in ipairs(summary.rows or {}) do
    local fields = {
      index, row.permIndex, row.cutPoint, row.order, row.expectedRoute, row.expectedWriter,
      row.settlementWriter, row.settlementMode, row.pendingPauseChecks, row.staleWriterRejections,
      row.deathHistoryCount, row.settleMutations, row.reviveNowLeft, row.reviveSafeLeft,
      row.beriBalance, row.level, row.experience, row.xpToNext, row.cannonCount, row.hullTier,
      row.removedSkill or "", row.passed,
    }
    for i = 1, #fields do fields[i] = csv_field(fields[i]) end
    lines[#lines + 1] = table.concat(fields, ",")
  end
  return table.concat(lines, "\n")
end

return M
