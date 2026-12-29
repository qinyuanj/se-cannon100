local profile_schema = require("server.rules.profile_schema")
local settlement = require("server.rules.kill_settlement")
local catalog = require("common.core.catalog")
local diamond_ledger = require("server.rules.diamond_ledger")
local growth = require("common.domain.growth")
local equipment_rules = require("common.domain.equipment")
local ship_stats = require("common.domain.ship_stats")
local weapons = require("common.domain.weapons")

local revival = {
  ROUTE = {
    NORMAL = "normal",
    REVIVE_NOW = "revive_now",
    REVIVE_SAFE = "revive_safe",
  },
  ACTIVE_ROUTES = {
    revive_now = true,
    revive_safe = true,
  },
  PAUSE_REASON = {
    SHOP = "shop",
    PURCHASE = "purchase",
    OFFLINE = "offline",
  },
  SHIELD_SECONDS = 5,
  MIN_HOLD_SECONDS = 1,
  LATE_CREDIT_NOTICE = "已到账，使用一次",
  DEFAULT_MAX_LEVEL = growth.MAX_LEVEL,
  EVENT_TYPE = {
    SETTLE = "revive_settle",
    CREDIT = "revive_credit",
    SPAWN_CONFIRM = "revive_spawn_confirm",
  },
}

local PAUSE_FIELD_TO_REASON = {
  shopOpen = "shop",
  purchaseOpen = "purchase",
  offline = "offline",
}

-- ADR 0004：同一出船按命中顺序定位，阵亡后收益从下一次惩罚开始补算。
function revival.penalty_index(profile, voyageId, hitOrder)
  if not voyageId or not hitOrder then return nil end
  for index = #profile.deathHistory, 1, -1 do
    local death = profile.deathHistory[index]
    if death.previousVoyageId == voyageId then
      local first = death.hitOrder and hitOrder < death.hitOrder and index or index + 1
      for i = first, #profile.deathHistory do
        local entry = profile.deathHistory[i]
        local route = entry.settlementMode or entry.route
        if route == revival.ROUTE.NORMAL or route == revival.ROUTE.REVIVE_NOW then return i end
      end
      break
    end
  end
  return nil
end

local function is_non_empty_string(value)
  return type(value) == "string" and #value > 0
end

local function is_finite_number(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
end

local function is_non_negative_integer(value)
  return is_finite_number(value)
    and value == math.floor(value)
    and math.abs(value) <= profile_schema.MAX_SAFE_INTEGER
    and value >= 0
end

local function is_positive_integer(value)
  return is_non_negative_integer(value) and value >= 1
end

local function deep_copy(value)
  return profile_schema.deep_copy(value)
end

function revival.is_route(route)
  return route == revival.ROUTE.NORMAL or revival.ACTIVE_ROUTES[route] == true
end

local function is_revive_business_id(businessId)
  return profile_schema.is_revive_business_id(businessId)
end

local function active_pause_reasons(pending)
  local result = {}
  local reasons = type(pending) == "table" and pending.pauseReasons or nil
  if type(reasons) == "table" then
    for key, value in pairs(reasons) do
      if key ~= "__count" and type(key) == "string" and value == true then
        result[key] = true
      end
    end
  end
  return result
end

local function is_paused(pending)
  if type(pending) ~= "table" then
    return false
  end
  return next(active_pause_reasons(pending)) ~= nil or pending.pausedAtSeconds ~= nil
end
revival.is_paused = is_paused

local function raw_remaining_seconds(pending, nowSeconds)
  local deadline = tonumber(pending.reviveAtSeconds)
  if deadline == nil then
    local anchor = tonumber(pending.timerAnchorSeconds) or tonumber(pending.frozenAtSeconds) or nowSeconds
    deadline = anchor + (tonumber(pending.remainingSeconds) or 0)
  end
  return deadline - nowSeconds
end

function revival.remaining_seconds(pending, nowSeconds)
  if type(pending) ~= "table" or not is_finite_number(nowSeconds) then
    return nil
  end
  local raw = raw_remaining_seconds(pending, nowSeconds)
  if is_paused(pending) then
    return math.max(revival.MIN_HOLD_SECONDS, raw)
  end
  if raw <= 1e-6 then
    return 0
  end
  return raw
end

function revival.is_due(pending, nowSeconds)
  if type(pending) ~= "table" or pending.status ~= "pending" or is_paused(pending) then
    return false
  end
  if not is_finite_number(nowSeconds) then
    return false
  end
  return raw_remaining_seconds(pending, nowSeconds) <= 1e-6
end

function revival.timer_view(pending, nowSeconds)
  if type(pending) ~= "table" then
    return nil
  end
  local paused = is_paused(pending)
  local remaining = revival.remaining_seconds(pending, nowSeconds)
  return {
    remainingSeconds = remaining,
    paused = paused,
    reviveAtSeconds = (paused and (nowSeconds + remaining)) or pending.reviveAtSeconds,
    pauseReasons = active_pause_reasons(pending),
    pausedAtSeconds = pending.pausedAtSeconds,
  }
end

local function pause_reasons_equal(a, b)
  for key in pairs(a) do
    if b[key] ~= true then return false end
  end
  for key in pairs(b) do
    if a[key] ~= true then return false end
  end
  return true
end

local function resolve_store(ctx)
  if type(ctx) == "table" and type(ctx.profileStore) == "table" then
    return ctx.profileStore
  end
  return ctx
end

local function attach_current_state(store, accountKey, result)
  local lease = store and store.get_active_lease and store:get_active_lease(accountKey) or nil
  if lease and lease.profile then
    result.profile = profile_schema.clone_profile(lease.profile)
    result.sessionProfileData = profile_schema.to_session_profile_data(lease.profile)
    result.revision = lease.profile.revision
  end
  return result
end

local function fail_without_write(store, accountKey, reason, extra)
  local result = {
    ok = false,
    settled = false,
    mutated = false,
    idempotentReplay = false,
    reason = reason,
  }
  for key, value in pairs(extra or {}) do
    result[key] = value
  end
  return attach_current_state(store, accountKey, result)
end

local function normalize_store_mutation(store, accountKey, result)
  result.mutated = result.ok == true and result.idempotentReplay ~= true
  result.idempotentReplay = result.idempotentReplay == true
  if not result.ok then
    if result.reason == profile_schema.CANCEL_REASON.ABORTED_BY_MUTATOR and result.detail ~= nil then
      local detail = result.detail
      result.reason = type(detail) == "table" and (detail.reason or "aborted_by_mutator") or tostring(detail)
      result.detail = detail
    end
    result.settled = false
    return attach_current_state(store, accountKey, result)
  end
  return result
end

local function check_lease_entry(store, accountKey, entryId)
  local lease = store:get_active_lease(accountKey)
  if not lease or lease.entryId ~= entryId then
    return nil, profile_schema.CANCEL_REASON.LEASE_LOST
  end
  return lease, nil
end

local function sorted_deferred_rewards(pending)
  local source = (type(pending) == "table" and type(pending.postDeathRewards) == "table") and pending.postDeathRewards or {}
  local items = {}
  for index = 1, #source do
    items[#items + 1] = { index = index, reward = source[index] }
  end
  table.sort(items, function(a, b)
    local ah = a.reward.hitOrder or math.huge
    local bh = b.reward.hitOrder or math.huge
    if ah ~= bh then return ah < bh end
    return a.index < b.index
  end)
  local ordered = {}
  for _, item in ipairs(items) do
    ordered[#ordered + 1] = item.reward
  end
  return ordered
end

local function snapshot_growth_fields(g)
  return {
    level = g.level,
    xpQuarters = g.xpQuarters,
    skills = deep_copy(g.skills or {}),
    choices = deep_copy(g.choices or {}),
  }
end

local function growth_matches(g, snapshot)
  if not g or g.level ~= snapshot.level or g.xpQuarters ~= snapshot.xpQuarters then
    return false
  end
  if #g.skills ~= #snapshot.skills or #g.choices ~= #snapshot.choices then return false end
  for index = 1, #g.skills do
    if g.skills[index] ~= snapshot.skills[index] then return false end
  end
  for index = 1, #g.choices do
    if g.choices[index] ~= snapshot.choices[index] then
      return false
    end
  end
  return true
end

local function rewards_match(pending, snapshot)
  local current = (pending and type(pending.postDeathRewards) == "table") and pending.postDeathRewards or {}
  if #current ~= #snapshot then
    return false
  end
  for index = 1, #snapshot do
    local a, b = current[index], snapshot[index]
    if a.businessId ~= b.businessId or a.eventType ~= b.eventType
      or a.xpQuarters ~= b.xpQuarters or a.beri ~= b.beri or a.hitOrder ~= b.hitOrder then
      return false
    end
  end
  return true
end

local function find_history_entry(profile, deathId)
  local history = (type(profile) == "table" and type(profile.deathHistory) == "table") and profile.deathHistory or {}
  for index = 1, #history do
    if history[index].deathId == deathId then
      return history[index]
    end
  end
  return nil
end

local function settlement_result(result, requestedRoute)
  local receipt = result.opResult
  result.settled = requestedRoute ~= nil
  result.won = not result.idempotentReplay
  result.alreadySettled = result.idempotentReplay
  result.settlementMode = receipt.settlementMode
  result.route = receipt.settlementMode
  result.requestMatched = requestedRoute and receipt.settlementMode == requestedRoute
  result.newVoyageId = receipt.newVoyageId
  result.reviveCounts = deep_copy(receipt.reviveCounts or result.profile.reviveCounts)
  return result
end

local function replay_settlement(store, params, profile, history)
  local opId = profile_schema.make_event_op_id(revival.EVENT_TYPE.SETTLE, history.deathId)
  local committed = profile.processedOps[opId]
  return attach_current_state(store, params.accountKey, {
    ok = true, mutated = false, idempotentReplay = true, duplicateNoop = true,
    reason = "death_already_settled", opId = opId,
    opResult = deep_copy(committed and committed.result or history),
  })
end

function revival.settle(ctx, params, nowSeconds)
  assert(type(params) == "table", "revive params required")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(is_non_empty_string(params.entryId), "entryId required")
  assert(is_non_empty_string(params.deathId), "deathId required")
  assert(is_finite_number(nowSeconds), "nowSeconds must be a finite number")
  local store = resolve_store(ctx)
  assert(type(store) == "table", "profileStore required")

  local route = params.route or params.mode
  if not revival.is_route(route) then
    return fail_without_write(store, params.accountKey, "invalid_route", { route = route })
  end
  local receiveSeq = params.receiveSeq
  if receiveSeq ~= nil and not is_non_negative_integer(receiveSeq) then
    return fail_without_write(store, params.accountKey, "invalid_receive_seq", { route = route })
  end
  local requestedNewVoyageId = params.newVoyageId
  if not is_non_empty_string(requestedNewVoyageId) or #requestedNewVoyageId > 160 then
    return fail_without_write(store, params.accountKey, "new_voyage_id_required", { route = route })
  end

  local maxLevel = (type(ctx) == "table" and ctx.maxLevel) or revival.DEFAULT_MAX_LEVEL
  local rng = type(ctx) == "table" and ctx.rng or nil

  for attempt = 1, 3 do
    local lease, leaseReason = check_lease_entry(store, params.accountKey, params.entryId)
    if not lease then
      return fail_without_write(store, params.accountKey, leaseReason, { route = route })
    end
    local draftProfile = lease.profile
    local pending = draftProfile.pendingDeath
    if type(pending) ~= "table" or pending.status ~= "pending" then
      local historyEntry = find_history_entry(draftProfile, params.deathId)
      if historyEntry and historyEntry.settlementMode then
        local replay = replay_settlement(store, params, draftProfile, historyEntry)
        return settlement_result(replay, route)
      end
      return fail_without_write(store, params.accountKey, "no_pending_death", { route = route })
    end
    if pending.deathId ~= params.deathId then
      return fail_without_write(store, params.accountKey, "death_mismatch", {
        route = route,
        pendingDeathId = pending.deathId,
      })
    end
    if route == revival.ROUTE.NORMAL then
      if is_paused(pending) then
        return fail_without_write(store, params.accountKey, "countdown_paused", { route = route })
      end
      if not revival.is_due(pending, nowSeconds) then
        return fail_without_write(store, params.accountKey, "countdown_not_due", {
          route = route,
          remainingSeconds = revival.remaining_seconds(pending, nowSeconds),
        })
      end
    else
      local available = (draftProfile.reviveCounts and draftProfile.reviveCounts[route]) or 0
      if available < 1 then
        return fail_without_write(store, params.accountKey, "insufficient_revive_count", {
          route = route,
          reviveCounts = deep_copy(draftProfile.reviveCounts),
        })
      end
    end

    local baseGrowth = pending.growthSnapshot or {
      level = pending.level, xpQuarters = pending.xpQuarters,
      skills = pending.skills, choices = pending.choices,
    }
    local plannedGrowth, removedSkill
    if route == revival.ROUTE.REVIVE_SAFE then
      plannedGrowth = growth.grant_xp(baseGrowth, 0, rng, math.max(maxLevel, baseGrowth.level)).growth
    else
      local penalty = growth.apply_death_penalty(baseGrowth, rng)
      plannedGrowth = penalty.growth
      removedSkill = penalty.removedSkill
    end
    plannedGrowth = snapshot_growth_fields(plannedGrowth)

    local orderedRewards = sorted_deferred_rewards(pending)
    local beriFromRewards = 0
    local rawXpFromRewards = 0
    local effectiveCap = math.max(maxLevel, plannedGrowth.level)
    for _, reward in ipairs(orderedRewards) do
      local xpQuarters = reward.xpQuarters or 0
      if xpQuarters > 0 then
        local granted = growth.grant_xp(plannedGrowth, xpQuarters, rng, math.max(effectiveCap, plannedGrowth.level))
        if not granted.ok then
          return fail_without_write(store, params.accountKey, "deferred_reward_invalid", { route = route })
        end
        plannedGrowth = granted.growth
        rawXpFromRewards = rawXpFromRewards + xpQuarters
        effectiveCap = math.max(maxLevel, plannedGrowth.level)
      end
      beriFromRewards = beriFromRewards + (reward.beri or 0)
    end
    local sourceGrowthSnapshot = snapshot_growth_fields(draftProfile.growth)
    local rewardSnapshot = deep_copy(pending.postDeathRewards or {})
    local newVoyageId = requestedNewVoyageId
    local requestId = params.requestId or params.operationId
    local opId = profile_schema.make_event_op_id(revival.EVENT_TYPE.SETTLE, params.deathId)

    local rawResult = store:apply_business_event({
      accountKey = params.accountKey,
      entryId = params.entryId,
      eventType = revival.EVENT_TYPE.SETTLE,
      businessId = params.deathId,
      mutator = function(draft)
        local currentPending = draft.pendingDeath
        if type(currentPending) ~= "table" or currentPending.status ~= "pending" then
          return false, "death_already_settled"
        end
        if currentPending.deathId ~= params.deathId then
          return false, "death_mismatch"
        end
        if route == revival.ROUTE.NORMAL then
          if is_paused(currentPending) then return false, "countdown_paused" end
          if not revival.is_due(currentPending, nowSeconds) then return false, "countdown_not_due" end
        else
          if not draft.reviveCounts then draft.reviveCounts = profile_schema.default_revive_counts() end
          if (draft.reviveCounts[route] or 0) < 1 then return false, "insufficient_revive_count" end
        end
        if not growth_matches(draft.growth, sourceGrowthSnapshot)
          or not rewards_match(currentPending, rewardSnapshot) then
          return false, "revival_state_changed"
        end
        local beriAfter = draft.wallet.beriBalance + beriFromRewards
        if beriAfter > profile_schema.MAX_SAFE_INTEGER then
          return false, "balance_overflow"
        end

        local spentCount = route ~= revival.ROUTE.NORMAL and 1 or 0
        if spentCount > 0 then
          draft.reviveCounts[route] = draft.reviveCounts[route] - 1
        end
        draft.growth = deep_copy(plannedGrowth)
        draft.wallet.beriBalance = beriAfter
        for _, reward in ipairs(orderedRewards) do settlement.pay_deferred_bounty(draft, reward) end
        draft.pendingDeath = nil
        draft.deathHistory[#draft.deathHistory + 1] = {
          deathId = params.deathId,
          settlementMode = route,
          route = route,
          requestId = requestId,
          opId = opId,
          entryId = params.entryId,
          receiveSeq = receiveSeq or 0,
          hitOrder = currentPending.hitOrder,
          beforePenalty = route ~= revival.ROUTE.REVIVE_SAFE and {
            level = baseGrowth.level, xpQuarters = baseGrowth.xpQuarters,
            retainedSkill = baseGrowth.level == 1 and baseGrowth.skills[1] or nil,
          } or nil,
          previousVoyageId = currentPending.voyageId,
          newVoyageId = newVoyageId,
          settledAtSeconds = nowSeconds,
          removedSkill = removedSkill,
          spentReviveCount = spentCount,
          beriDelta = beriFromRewards,
          xpQuartersDelta = rawXpFromRewards,
        }
        draft.revivalSpawn = {
          deathId = params.deathId,
          voyageId = newVoyageId,
          previousVoyageId = currentPending.voyageId,
          settlementMode = route,
          committedAtSeconds = nowSeconds,
          spawnedConfirmed = false,
          shieldDurationSeconds = revival.SHIELD_SECONDS,
        }
        return true, {
          deathId = params.deathId,
          settlementMode = route,
          route = route,
          requestId = requestId,
          receiveSeq = receiveSeq or 0,
          spentReviveCount = spentCount,
          reviveCounts = deep_copy(draft.reviveCounts),
          removedSkill = removedSkill,
          level = draft.growth.level,
          xpQuarters = draft.growth.xpQuarters,
          beriBalance = draft.wallet.beriBalance,
          beriDeltaFromDeath = beriFromRewards,
          xpQuartersDeltaFromDeath = rawXpFromRewards,
          appliedPostDeathRewards = #orderedRewards,
          newVoyageId = newVoyageId,
          previousVoyageId = currentPending.voyageId,
          entryId = params.entryId,
          settledAtSeconds = nowSeconds,
          shieldDurationSeconds = revival.SHIELD_SECONDS,
          spawnedConfirmed = false,
        }
      end,
    }, nowSeconds)

    local result = normalize_store_mutation(store, params.accountKey, rawResult)
    if result.ok then
      return settlement_result(result, route)
    end
    if result.reason ~= "revival_state_changed" or attempt >= 3 then
      result.settled = false
      result.won = false
      return result
    end
  end
  return fail_without_write(store, params.accountKey, "revival_state_changed", { route = route })
end

function revival.tick(ctx, params, nowSeconds)
  assert(type(params) == "table", "tick params required")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(is_non_empty_string(params.entryId), "entryId required")
  assert(is_finite_number(nowSeconds), "nowSeconds must be a finite number")
  local store = resolve_store(ctx)
  local lease, leaseReason = check_lease_entry(store, params.accountKey, params.entryId)
  if not lease then
    return fail_without_write(store, params.accountKey, leaseReason)
  end
  local profile = lease.profile
  local pending = profile.pendingDeath
  if type(pending) ~= "table" or pending.status ~= "pending" then
    local historyEntry = params.deathId and find_history_entry(profile, params.deathId) or nil
    if historyEntry and historyEntry.settlementMode then
      local replay = replay_settlement(store, params, profile, historyEntry)
      return settlement_result(replay)
    end
    return attach_current_state(store, params.accountKey, {
      ok = true, settled = false, alreadySettled = false, mutated = false,
      idempotentReplay = false, reason = "no_pending_death",
      reviveCounts = deep_copy(profile.reviveCounts),
    })
  end

  local reviveCounts = profile.reviveCounts or profile_schema.default_revive_counts()
  local candidates = {}
  local activeRequests = params.activeRequests or {}
  for index = 1, #activeRequests do
    local req = activeRequests[index]
    if type(req) == "table" and req.deathId == pending.deathId
      and revival.ACTIVE_ROUTES[req.route] == true and (reviveCounts[req.route] or 0) >= 1 then
      candidates[#candidates + 1] = {
        route = req.route,
        deathId = req.deathId,
        requestId = req.requestId,
        receiveSeq = is_non_negative_integer(req.receiveSeq) and req.receiveSeq or index,
        newVoyageId = req.newVoyageId or params.newVoyageId,
        order = index,
      }
    end
  end
  table.sort(candidates, function(a, b)
    if a.receiveSeq ~= b.receiveSeq then return a.receiveSeq < b.receiveSeq end
    return a.order < b.order
  end)

  local normalDue = revival.is_due(pending, nowSeconds)
    and (params.deathId == nil or params.deathId == pending.deathId)
  if normalDue then
    candidates[#candidates + 1] = {
      route = revival.ROUTE.NORMAL,
      deathId = pending.deathId,
      requestId = params.requestId,
      newVoyageId = params.newVoyageId,
      order = #candidates + 1,
    }
  end

  if #candidates == 0 then
    local reason = is_paused(pending) and "countdown_paused" or "countdown_not_due"
    if params.deathId ~= nil and params.deathId ~= pending.deathId then
      reason = "death_mismatch"
    end
    local result = {
      ok = true,
      settled = false,
      mutated = false,
      idempotentReplay = false,
      reason = reason,
      remainingSeconds = revival.remaining_seconds(pending, nowSeconds),
      paused = is_paused(pending),
      reviveCounts = deep_copy(reviveCounts),
    }
    return attach_current_state(store, params.accountKey, result)
  end

  local lastResult
  for _, candidate in ipairs(candidates) do
    local settled = revival.settle(ctx, {
      accountKey = params.accountKey,
      entryId = params.entryId,
      deathId = candidate.deathId,
      route = candidate.route,
      requestId = candidate.requestId,
      receiveSeq = candidate.receiveSeq,
      newVoyageId = candidate.newVoyageId,
    }, nowSeconds)
    if settled.ok and settled.settled then
      settled.activeCandidates = #activeRequests
      return settled
    end
    lastResult = settled
  end
  lastResult.remainingSeconds = revival.remaining_seconds(pending, nowSeconds)
  return lastResult
end

local function updated_pause_reasons(pending, params)
  local reasons = active_pause_reasons(pending)
  local specified = false
  for field, reason in pairs(PAUSE_FIELD_TO_REASON) do
    if params[field] ~= nil then
      specified = true
      reasons[reason] = params[field] == true or nil
    end
  end
  if specified then return reasons end
end

function revival.set_pause(ctx, params, nowSeconds)
  assert(type(params) == "table", "pause params required")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(is_non_empty_string(params.entryId), "entryId required")
  assert(is_non_empty_string(params.deathId), "deathId required")
  assert(is_finite_number(nowSeconds), "nowSeconds must be a finite number")
  local store = resolve_store(ctx)

  local lease, leaseReason = check_lease_entry(store, params.accountKey, params.entryId)
  if not lease then
    return fail_without_write(store, params.accountKey, leaseReason)
  end
  local pending = lease.profile.pendingDeath
  if type(pending) ~= "table" or pending.status ~= "pending" then
    return fail_without_write(store, params.accountKey, "no_pending_death")
  end
  if pending.deathId ~= params.deathId then
    return fail_without_write(store, params.accountKey, "death_mismatch", { pendingDeathId = pending.deathId })
  end

  local requested = updated_pause_reasons(pending, params)
  if not requested then
    return fail_without_write(store, params.accountKey, "invalid_pause_fields")
  end
  local willPause = next(requested) ~= nil
  if is_paused(pending) == willPause and pause_reasons_equal(active_pause_reasons(pending), requested)
    and store:get_confirmed_lease(params.accountKey, nowSeconds) then
    local view = revival.timer_view(pending, nowSeconds)
    view.ok = true
    view.mutated = false
    view.idempotentReplay = false
    view.paused = willPause
    view.deathId = params.deathId
    return attach_current_state(store, params.accountKey, view)
  end

  local rawResult = store:apply_account_mutation({
    accountKey = params.accountKey,
    entryId = params.entryId,
    opId = params.pauseRequestId and table.concat({
      "revival_pause", params.deathId, params.entryId, lease.epoch, params.pauseRequestId,
    }, ":"),
    opType = "revival_pause",
    mutator = function(draft)
      local currentPending = draft.pendingDeath
      if type(currentPending) ~= "table" or currentPending.status ~= "pending" then
        return false, "no_pending_death"
      end
      if currentPending.deathId ~= params.deathId then
        return false, "death_mismatch"
      end
      -- 恢复写可能已落盘而回包丢失，只在权威档案上合并本次指定的暂停原因。
      local newReasons = updated_pause_reasons(currentPending, params)
      local pauseNow = next(newReasons) ~= nil
      local remaining = revival.remaining_seconds(currentPending, nowSeconds)
      if pauseNow then
        currentPending.remainingSeconds = math.max(revival.MIN_HOLD_SECONDS, remaining or revival.MIN_HOLD_SECONDS)
        currentPending.pausedAtSeconds = currentPending.pausedAtSeconds or nowSeconds
        currentPending.timerAnchorSeconds = currentPending.timerAnchorSeconds or currentPending.frozenAtSeconds or nowSeconds
      else
        local resumedRemaining = math.max(0, remaining or 0)
        currentPending.reviveAtSeconds = nowSeconds + resumedRemaining
        currentPending.remainingSeconds = resumedRemaining
        currentPending.timerAnchorSeconds = nowSeconds
        currentPending.pausedAtSeconds = nil
      end
      currentPending.pauseReasons = deep_copy(newReasons)
      return true, {
        deathId = params.deathId,
        paused = pauseNow,
        remainingSeconds = revival.remaining_seconds(currentPending, nowSeconds),
        pauseReasons = deep_copy(currentPending.pauseReasons),
        reviveAtSeconds = pauseNow and (nowSeconds + currentPending.remainingSeconds) or currentPending.reviveAtSeconds,
      }
    end,
  }, nowSeconds)

  local result = normalize_store_mutation(store, params.accountKey, rawResult)
  if result.ok then
    local opResult = result.opResult or {}
    result.paused = opResult.paused
    result.remainingSeconds = opResult.remainingSeconds
    result.reviveAtSeconds = opResult.reviveAtSeconds
    result.pauseReasons = opResult.pauseReasons
    result.deathId = params.deathId
  end
  return result
end

function revival.confirm_spawn(ctx, params, nowSeconds)
  assert(type(params) == "table", "confirm spawn params required")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(is_non_empty_string(params.entryId), "entryId required")
  assert(is_non_empty_string(params.voyageId), "voyageId required")
  assert(is_finite_number(nowSeconds), "nowSeconds must be a finite number")
  local store = resolve_store(ctx)
  local lease, leaseReason = check_lease_entry(store, params.accountKey, params.entryId)
  if not lease then
    return fail_without_write(store, params.accountKey, leaseReason)
  end

  local rawResult = store:apply_account_mutation({
    accountKey = params.accountKey,
    entryId = params.entryId,
    opId = revival.EVENT_TYPE.SPAWN_CONFIRM .. ":" .. params.voyageId,
    opType = revival.EVENT_TYPE.SPAWN_CONFIRM,
    mutator = function(draft)
      local rs = draft.revivalSpawn
      if type(rs) ~= "table" or rs.voyageId ~= params.voyageId then
        return false, "spawn_voyage_mismatch"
      end
      if draft.pendingDeath and draft.pendingDeath.status == "pending" then
        return false, "death_pending"
      end
      local alreadyConfirmed = rs.spawnedConfirmed == true
      if not alreadyConfirmed then
        rs.spawnedConfirmed = true
        rs.firstSpawnAtSeconds = nowSeconds
        rs.shieldUntilSeconds = nowSeconds + (rs.shieldDurationSeconds or revival.SHIELD_SECONDS)
      end
      return true, {
        voyageId = rs.voyageId,
        deathId = rs.deathId,
        settlementMode = rs.settlementMode,
        spawnedConfirmed = true,
        alreadyConfirmed = alreadyConfirmed,
        firstSpawnAtSeconds = rs.firstSpawnAtSeconds,
        shieldUntilSeconds = rs.shieldUntilSeconds,
        shieldDurationSeconds = rs.shieldDurationSeconds or revival.SHIELD_SECONDS,
      }
    end,
  }, nowSeconds)

  local result = normalize_store_mutation(store, params.accountKey, rawResult)
  if result.ok then
    local opResult = result.opResult or {}
    result.voyageId = opResult.voyageId
    result.spawnedConfirmed = true
    result.firstSpawnAtSeconds = opResult.firstSpawnAtSeconds
    result.shieldUntilSeconds = opResult.shieldUntilSeconds
    result.alreadyConfirmed = opResult.alreadyConfirmed == true
  end
  return result
end

function revival.credit_count(ctx, params, nowSeconds)
  assert(type(params) == "table", "revive credit params required")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(is_non_empty_string(params.entryId), "entryId required")
  assert(is_finite_number(nowSeconds), "nowSeconds must be a finite number")
  local store = resolve_store(ctx)

  local businessId = params.businessId or params.route or params.reviveType
  if not is_revive_business_id(businessId) then
    return fail_without_write(store, params.accountKey, "invalid_revive_business_id", { businessId = businessId })
  end
  local units = params.units or params.count or 1
  if not is_positive_integer(units) then
    return fail_without_write(store, params.accountKey, "invalid_units", { businessId = businessId })
  end
  local deliveryId = params.deliveryId
  if deliveryId ~= nil and not is_non_empty_string(deliveryId) then
    return fail_without_write(store, params.accountKey, "invalid_delivery_id", { businessId = businessId })
  end
  if deliveryId == nil then
    return fail_without_write(store, params.accountKey, "delivery_id_required", { businessId = businessId })
  end
  if params.deathId ~= nil and not is_non_empty_string(params.deathId) then
    return fail_without_write(store, params.accountKey, "invalid_death_id", { businessId = businessId })
  end

  local opId = revival.EVENT_TYPE.CREDIT .. ":" .. businessId .. ":delivery:" .. deliveryId
  local lease, leaseReason = check_lease_entry(store, params.accountKey, params.entryId)
  if not lease then
    return fail_without_write(store, params.accountKey, leaseReason)
  end

  local rawResult = store:apply_account_mutation({
    accountKey = params.accountKey,
    entryId = params.entryId,
    opId = opId,
    opType = revival.EVENT_TYPE.CREDIT,
    mutator = function(draft)
      local credit = diamond_ledger.apply_unique_delivery(draft, catalog.get_default_item(businessId), {
        deliveryId = deliveryId, units = units,
      }, nil, nowSeconds)
      if not credit.applied then return false, credit.reason end
      local pending = draft.pendingDeath
      local pendingDeathId = (type(pending) == "table") and pending.deathId or nil
      local lateForDeath = params.deathId ~= nil and pendingDeathId ~= params.deathId
      return true, {
        businessId = businessId,
        route = businessId,
        creditedUnits = units,
        availableCount = draft.reviveCounts[businessId],
        totalCredited = credit.totalCredited,
        reviveCounts = deep_copy(draft.reviveCounts),
        deliveryId = deliveryId,
        targetDeathId = params.deathId,
        pendingDeathId = pendingDeathId,
        lateForDeath = lateForDeath,
        appliedToDeath = false,
        notice = revival.LATE_CREDIT_NOTICE,
        noticeCode = "revive_count_credited",
        creditedAtSeconds = nowSeconds,
      }
    end,
  }, nowSeconds)

  local result = normalize_store_mutation(store, params.accountKey, rawResult)
  if result.reason == "duplicate_delivery_noop" then
    result.ok, result.idempotentReplay, result.reason = true, true, nil
  end
  if result.ok then
    local opResult = result.opResult or {}
    result.creditedUnits = result.idempotentReplay and 0 or (opResult.creditedUnits or 0)
    result.businessId = businessId
    result.reviveCounts = deep_copy(result.profile.reviveCounts)
    result.notice = opResult.notice
    result.noticeCode = opResult.noticeCode
    result.lateForDeath = opResult.lateForDeath == true
    result.appliedToDeath = false
  end
  return result
end

function revival.get_spawn_state(profile, nowSeconds)
  profile = type(profile) == "table" and profile or {}
  local now = is_finite_number(nowSeconds) and nowSeconds or 0
  local pending = profile.pendingDeath
  if type(pending) == "table" and pending.status == "pending" then
    return {
      state = "dead_pending",
      needsSpawn = false,
      deathId = pending.deathId,
      previousVoyageId = pending.voyageId,
      voyageId = nil,
      remainingSeconds = revival.remaining_seconds(pending, now),
      paused = is_paused(pending),
      reviveAtSeconds = pending.reviveAtSeconds,
      shieldStarted = false,
      shieldUntil = nil,
      shieldUntilSeconds = nil,
      reviveCounts = deep_copy(profile.reviveCounts or profile_schema.default_revive_counts()),
    }
  end
  local rs = profile.revivalSpawn
  if type(rs) == "table" then
    local confirmed = rs.spawnedConfirmed == true
    return {
      state = confirmed and "spawned" or "committed_pending_spawn",
      needsSpawn = not confirmed,
      deathId = rs.deathId,
      settlementMode = rs.settlementMode,
      voyageId = rs.voyageId,
      previousVoyageId = rs.previousVoyageId,
      committedAtSeconds = rs.committedAtSeconds,
      shieldStarted = confirmed,
      firstSpawnAtSeconds = rs.firstSpawnAtSeconds,
      shieldUntil = confirmed and rs.shieldUntilSeconds or nil,
      shieldUntilSeconds = confirmed and rs.shieldUntilSeconds or nil,
      shieldDurationSeconds = rs.shieldDurationSeconds or revival.SHIELD_SECONDS,
      streak = 0,
      reviveCounts = deep_copy(profile.reviveCounts or profile_schema.default_revive_counts()),
    }
  end
  return {
    state = "alive_or_unspawned",
    needsSpawn = false,
    voyageId = nil,
    shieldStarted = false,
    shieldUntil = nil,
    shieldUntilSeconds = nil,
    streak = 0,
    reviveCounts = deep_copy(profile.reviveCounts or profile_schema.default_revive_counts()),
  }
end

function revival.ship_summary(profile)
  profile = profile or {}
  local growthData = profile.growth or { level = 1, xpQuarters = 0, skills = {}, choices = {} }
  local equipment = profile.equipment or equipment_rules.new()
  local stats = ship_stats.resolve({ growth = growthData, equipment = equipment })
  local levelInfo = growth.level_info(growthData.level)
  return {
    level = growthData.level,
    xpQuarters = growthData.xpQuarters,
    experience = growthData.xpQuarters / 4,
    xpToNext = levelInfo.xpToNext,
    skills = deep_copy(growthData.skills or {}),
    choices = deep_copy(growthData.choices or {}),
    hullTier = stats.hullTier,
    cannonCount = stats.cannonCount,
    maxHp = stats.maxHp,
    ammoId = stats.ammoId,
    hasSolidAmmo = equipment_rules.is_owned(equipment.owned or {}, 2),
    beriBalance = profile.wallet and profile.wallet.beriBalance or 0,
  }
end

function revival.build_combat_state(profile, options)
  profile = profile or {}
  local growthData = profile.growth
  local equipment = profile.equipment or equipment_rules.new()
  local ownedAmmo, gear = { 1 }, {}
  for _, id in ipairs(equipment.owned or {}) do
    if equipment_rules.is_gear(id) then
      gear[#gear + 1] = id
    elseif id ~= 1 and weapons.is_cannon_ammo(id) then
      ownedAmmo[#ownedAmmo + 1] = id
    end
  end
  local ammoId = equipment_rules.is_owned(ownedAmmo, equipment.ammoId) and equipment.ammoId or 1
  local result = {
    cooldowns = {},
    ownedAmmo = ownedAmmo,
    ammoId = ammoId,
    equipment = #gear > 0 and { owned = gear } or nil,
    skin = equipment.skinKey,
    growth = growthData and {
      level = growthData.level,
      experience = growthData.xpQuarters / 4,
      balance = (profile.wallet and profile.wallet.beriBalance) or 0,
      skills = deep_copy(growthData.skills or {}),
      choices = deep_copy(growthData.choices or {}),
      pendingChoices = math.max(0, growthData.level - #(growthData.skills or {})),
    },
    streak = growthData and 0,
  }
  local stats = ship_stats.resolve(result)
  result.hp, result.maxHp = stats.maxHp, stats.maxHp
  result.hullTier, result.skin = stats.hullTier, stats.skinKey
  if type(options) == "table" and is_finite_number(options.shieldUntilSeconds) then
    result.shieldUntil = options.shieldUntilSeconds
  end
  return result
end

return revival
