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
  SPAWN_CONFIRM_T = 180.456,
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

function M.step_time(index)
  return M.REVIVE_AT + 0.25 * index
end

function M.expected_route(order)
  for _, key in ipairs(order) do
    if key == "countdown" then return revival.ROUTE.NORMAL end
    if key == "use_now" then return revival.ROUTE.REVIVE_NOW end
    if key == "use_safe" then return revival.ROUTE.REVIVE_SAFE end
  end
  return nil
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

local function contains(list, value)
  for _, item in ipairs(list or {}) do
    if item == value then return true end
  end
  return false
end

local function execute_event(env, key, atSeconds)
  local base = { accountKey = M.ACCOUNT_KEY, entryId = env.entryId, newVoyageId = M.NEW_VOYAGE_ID }
  if key == "countdown" then
    base.deathId = M.DEATH_ID
    local lease = env.ledger.profileStore:get_active_lease(M.ACCOUNT_KEY)
    local pending = lease and lease.profile.pendingDeath or nil
    local fireAt = atSeconds
    if pending and pending.status == "pending" and not revival.is_paused(pending)
      and pending.reviveAtSeconds and pending.reviveAtSeconds > atSeconds then
      fireAt = pending.reviveAtSeconds
    end
    return env.ledger:tick_revival(base, fireAt)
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
    local shopOpen = env.ledger:set_revival_pause({
      accountKey = M.ACCOUNT_KEY, entryId = env.entryId, deathId = M.DEATH_ID, shopOpen = true,
    }, atSeconds)
    local shopOk = shopOpen.ok == true or shopOpen.reason == "no_pending_death"
    if not shopOk then env.problems[#env.problems + 1] = "shop_open_failed:" .. tostring(shopOpen.reason) end
    if shopOpen.ok and shopOpen.paused then
      local held = env.ledger:tick_revival({
        accountKey = M.ACCOUNT_KEY, entryId = env.entryId, deathId = M.DEATH_ID,
      }, atSeconds + 0.02)
      if held.settled ~= false or (held.remainingSeconds ~= nil and held.remainingSeconds < 1) then
        env.problems[#env.problems + 1] = "shop_failed_to_hold_normal_expiry"
      end
    end
    local buy = env.ledger:purchase({
      accountKey = M.ACCOUNT_KEY, entryId = env.entryId, businessId = "buy-solid-wait-1", itemId = 2,
    }, atSeconds + 0.01)
    if buy.ok ~= true then env.problems[#env.problems + 1] = "buy_solid_failed:" .. tostring(buy.reason) end
    local shopClose = env.ledger:set_revival_pause({
      accountKey = M.ACCOUNT_KEY, entryId = env.entryId, deathId = M.DEATH_ID, shopOpen = false,
    }, atSeconds + 0.05)
    local closeOk = shopClose.ok == true or shopClose.reason == "no_pending_death"
    if not closeOk then env.problems[#env.problems + 1] = "shop_close_failed:" .. tostring(shopClose.reason) end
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
  local expectedRoute = M.expected_route(order)
  local problems = {}
  local function check(cond, label, detail)
    if not cond then
      problems[#problems + 1] = label .. (detail ~= nil and ("(" .. tostring(detail) .. ")") or "")
    end
  end

  local backend = datastore_fixture.new()
  local storeA = open_store(backend, "writer-A")
  local ledgerA = open_ledger(storeA)
  local entryA = "entry-owner-A"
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

  local envA = { ledger = ledgerA, entryId = entryA, problems = problems }
  for index = 1, cutPoint do
    execute_event(envA, order[index], M.step_time(index))
  end

  -- 切换点：释放旧持有者并重建全新 store / ledger / owner / entryId，随后在新所有者上重放全部 5 事件。
  local switchNow = cutPoint == 0 and (M.FREEZE_T + 40) or (M.step_time(cutPoint) + 0.1)
  local released = storeA:release_entry({ accountKey = M.ACCOUNT_KEY, entryId = entryA }, switchNow)
  check(released.ok == true and released.released == true, "release_owner_A", released.reason)

  local storeB = open_store(backend, "writer-B")
  local ledgerB = open_ledger(storeB)
  local entryB = "entry-rejoin-B"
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

  local envB = { ledger = ledgerB, entryId = entryB, problems = problems }
  for index = 1, 5 do
    local res = execute_event(envB, order[index], M.step_time(index))
    if res and res.settled == true and res.mutated == true then
      envB.settleCount = (envB.settleCount or 0) + 1
    end
  end

  -- 在新所有者上再次重放三路结算请求，验证修订号与账面完全不再变化。
  local revAfterReplay = storeB:get_active_lease(M.ACCOUNT_KEY).profile.revision
  for _, key in ipairs({ "countdown", "use_now", "use_safe" }) do
    execute_event(envB, key, M.step_time(5) + 0.5)
  end
  local profileAfterDup = storeB:get_active_lease(M.ACCOUNT_KEY).profile
  check(profileAfterDup.revision == revAfterReplay, "replay_revision_unchanged")

  local historyCountForDeath = 0
  for _, entry in ipairs(profileAfterDup.deathHistory or {}) do
    if entry.deathId == M.DEATH_ID then historyCountForDeath = historyCountForDeath + 1 end
  end
  check(historyCountForDeath == 1 and #profileAfterDup.deathHistory == 1, "death_settled_once",
    tostring(historyCountForDeath))
  check(profileAfterDup.pendingDeath == nil, "pending_death_cleared")

  local summary = revival.ship_summary(profileAfterDup)
  local isSafe = expectedRoute == revival.ROUTE.REVIVE_SAFE
  local expectedReviveNowLeft = expectedRoute == revival.ROUTE.REVIVE_NOW and 0 or 1
  local expectedReviveSafeLeft = expectedRoute == revival.ROUTE.REVIVE_SAFE and 0 or 1

  check(profileAfterDup.reviveCounts.revive_now == expectedReviveNowLeft
    and profileAfterDup.reviveCounts.revive_safe == expectedReviveSafeLeft,
    "revive_counts_deduction", tostring(profileAfterDup.reviveCounts.revive_now)
      .. "/" .. tostring(profileAfterDup.reviveCounts.revive_safe))
  check(profileAfterDup.entitlements.creditedCounts.revive_now == 1
    and profileAfterDup.entitlements.creditedCounts.revive_safe == 1, "credited_history_unchanged")
  check(summary.beriBalance == 110, "beri_110", summary.beriBalance)
  check(summary.hasSolidAmmo == true, "solid_ammo_owned")

  if isSafe then
    check(summary.level == 8 and summary.experience == 125 and summary.xpToNext == 450,
      "safe_growth_kept_and_post_xp", tostring(summary.level) .. ":" .. tostring(summary.experience))
    check(summary.xpQuarters == 500, "safe_xp_quarters", summary.xpQuarters)
    check(summary.cannonCount == 8 and summary.hullTier == 3, "safe_cannon_8")
    check(#summary.skills == 7 and contains(summary.skills, 28), "safe_skills_7")
    check(#summary.choices == 3 and summary.choices[1] == 1 and summary.choices[2] == 2 and summary.choices[3] == 6,
      "safe_original_choices")
  else
    check(summary.level == 7 and summary.experience == 50 and summary.xpToNext == 400,
      "penalty_growth_and_post_xp", tostring(summary.level) .. ":" .. tostring(summary.experience))
    check(summary.xpQuarters == 200, "penalty_xp_quarters", summary.xpQuarters)
    check(summary.cannonCount == 4 and summary.hullTier == 2, "penalty_cannon_4")
    check(#summary.skills == 6 and not contains(summary.skills, 28), "penalty_skills_6_removed_28")
    check(contains(summary.choices, 28) and #summary.choices == 3, "penalty_redelivered_with_28")
    if summary.choices[1] ~= 1 or summary.choices[2] ~= 2 or summary.choices[3] ~= 28 then
      problems[#problems + 1] = "penalty_deterministic_choices_1_2_28"
    end
  end

  local spawnBeforeConfirm = revival.get_spawn_state(profileAfterDup, M.SPAWN_CONFIRM_T - 0.1)
  check(spawnBeforeConfirm.state == "committed_pending_spawn" and spawnBeforeConfirm.needsSpawn == true
    and spawnBeforeConfirm.voyageId == M.NEW_VOYAGE_ID and spawnBeforeConfirm.shieldUntil == nil,
    "committed_before_build_state", spawnBeforeConfirm.state)
  local preBuildCombat = revival.build_combat_state(profileAfterDup, { shieldUntilSeconds = spawnBeforeConfirm.shieldUntil })
  check(combat_protocol.valid_state(preBuildCombat) == true and preBuildCombat.shieldUntil == nil
    and preBuildCombat.hp == preBuildCombat.maxHp and preBuildCombat.streak == 0,
    "pre_build_combat_full_hp_no_shield_yet")

  local confirmed = ledgerB:confirm_revival_spawn({
    accountKey = M.ACCOUNT_KEY, entryId = entryB, voyageId = spawnBeforeConfirm.voyageId,
  }, M.SPAWN_CONFIRM_T)
  local expectedShieldUntil = M.SPAWN_CONFIRM_T + 5
  check(confirmed.ok == true and confirmed.shieldUntilSeconds == expectedShieldUntil,
    "confirm_spawn_shield_5", confirmed.shieldUntilSeconds)

  -- 建船后再次切换所有者（owner C），核对沿用同一出船编号与原护盾到期时刻、不触发二次结算。
  local releasedB = storeB:release_entry({ accountKey = M.ACCOUNT_KEY, entryId = entryB }, 181)
  check(releasedB.ok == true, "release_owner_B_after_build")
  local storeC = open_store(backend, "writer-C")
  local ledgerC = open_ledger(storeC)
  local entryC = "entry-after-spawn-C"
  local acquiredC = acquire(storeC, entryC, "owner-C", 181.5)
  check(acquiredC.ok == true, "reacquire_owner_C_after_build", acquiredC.reason)
  local profileC = storeC:get_active_lease(M.ACCOUNT_KEY).profile
  local spawnAfter = revival.get_spawn_state(profileC, 181.5)
  check(spawnAfter.state == "spawned" and spawnAfter.needsSpawn == false
    and spawnAfter.voyageId == M.NEW_VOYAGE_ID and spawnAfter.shieldUntil == expectedShieldUntil,
    "after_build_rejoin_keeps_voyage_and_shield", spawnAfter.state)
  local combatC = revival.build_combat_state(profileC, { shieldUntilSeconds = spawnAfter.shieldUntil })
  check(combat_protocol.valid_state(combatC) == true and combatC.shieldUntil == expectedShieldUntil
    and combatC.hp == combatC.maxHp and combatC.streak == 0 and combatC.death == nil
    and combatC.growth.balance == 110, "spawned_combat_state_valid")
  local lateConfirm = ledgerC:confirm_revival_spawn({
    accountKey = M.ACCOUNT_KEY, entryId = entryC, voyageId = M.NEW_VOYAGE_ID,
  }, 190.25)
  check(lateConfirm.ok == true and lateConfirm.shieldUntilSeconds == expectedShieldUntil,
    "reconfirm_keeps_shield_deadline")

  local deathEntry = nil
  for _, entry in ipairs(profileC.deathHistory or {}) do
    if entry.deathId == M.DEATH_ID then deathEntry = entry end
  end
  check(deathEntry ~= nil and deathEntry.newVoyageId == M.NEW_VOYAGE_ID
    and deathEntry.previousVoyageId == M.SUNK_VOYAGE_ID, "death_history_voyage_links")
  check(deathEntry ~= nil and (deathEntry.entryId == entryB
    or (cutPoint > 0 and deathEntry.entryId == entryA)), "death_history_entry_recorded")
  check(envB.settleCount == nil or envB.settleCount <= 1, "at_most_one_new_settlement_on_owner_B")

  return {
    permIndex = permIndex,
    cutPoint = cutPoint,
    order = table.concat(order, "|"),
    expectedRoute = expectedRoute,
    settlementMode = deathEntry and deathEntry.settlementMode or nil,
    deathHistoryCount = #profileC.deathHistory,
    deathEntryCount = historyCountForDeath,
    settleMutations = envB.settleCount or 0,
    reviveNowLeft = profileC.reviveCounts.revive_now,
    reviveSafeLeft = profileC.reviveCounts.revive_safe,
    beriBalance = summary.beriBalance,
    level = summary.level,
    experience = summary.experience,
    xpQuarters = summary.xpQuarters,
    xpToNext = summary.xpToNext,
    cannonCount = summary.cannonCount,
    hullTier = summary.hullTier,
    choices = summary.choices,
    removedSkill = deathEntry and deathEntry.removedSkill or nil,
    newVoyageId = spawnAfter.voyageId,
    shieldUntil = spawnAfter.shieldUntil,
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
  local byCutPoint = { [0] = 0 }
  for cut = 1, M.CUT_POINTS - 1 do byCutPoint[cut] = 0 end
  local failed = 0
  local observedRebuildBeforeSpawnCount = 0

  for _, perm in ipairs(perms) do
    if not cfg.permFilter or cfg.permFilter(perm.permIndex) then
      for cutPoint = 0, M.CUT_POINTS - 1 do
        local row = M.run_group({
          permIndex = perm.permIndex,
          cutPoint = cutPoint,
          order = perm.order,
        })
        rows[#rows + 1] = row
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
    byCutPoint = byCutPoint,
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
  "groupIndex", "permIndex", "cutPoint", "order", "expectedRoute", "settlementMode",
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
      index, row.permIndex, row.cutPoint, row.order, row.expectedRoute, row.settlementMode,
      row.deathHistoryCount, row.settleMutations, row.reviveNowLeft, row.reviveSafeLeft,
      row.beriBalance, row.level, row.experience, row.xpToNext, row.cannonCount, row.hullTier,
      row.removedSkill, row.passed,
    }
    for i = 1, #fields do fields[i] = csv_field(fields[i]) end
    lines[#lines + 1] = table.concat(fields, ",")
  end
  return table.concat(lines, "\n")
end

return M
