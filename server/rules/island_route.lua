-- 服务端绕「海岛2」测试航线跟踪与确定性操作编号派生规则（纯 Lua，零引擎依赖）。
-- 不变式：按 (accountKey, entryId, voyageId) 严格有序推进检查点；同一次出船仅首次完成派生唯一 opId。
local route_config = require("common.domain.route_config")
local session_registry = require("server.rules.session_registry")

local island_route = {
  OP_TYPE = "island_route_complete",
  AUDIT_EVENTS = {
    CONFIRMED = "island_route_progress_confirmed",
    REPLAYED = "island_route_progress_replayed",
    FAILED = "island_route_progress_failed",
  },
}

local DISTANCE_EPSILON = 1e-9

local function is_non_empty_string(value)
  return type(value) == "string" and #value > 0
end

local function is_finite_number(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
end

local function clone_progress_view(record, totalCheckpoints)
  if not record then
    return nil
  end
  return {
    accountKey = record.accountKey,
    entryId = record.entryId,
    voyageId = record.voyageId,
    passedCount = record.passedCount,
    totalCheckpoints = totalCheckpoints,
    nextCheckpointIndex = record.completed and nil or (record.passedCount + 1),
    completed = record.completed,
    opId = record.opId,
    completedAtSeconds = record.completedAtSeconds,
  }
end

local function is_within_checkpoint(position, checkpoint)
  local dx = position.x - checkpoint.x
  local dz = position.z - checkpoint.z
  local maxDist = checkpoint.radiusMeters
  return (dx * dx + dz * dz) <= (maxDist * maxDist + DISTANCE_EPSILON)
end

function island_route.derive_operation_id(routeId, accountKey, entryId, voyageId)
  assert(is_non_empty_string(routeId), "routeId required")
  assert(is_non_empty_string(accountKey), "accountKey required")
  assert(is_non_empty_string(entryId), "entryId required")
  assert(is_non_empty_string(voyageId), "voyageId required")
  return string.format("route:%s:acct:%s:entry:%s:voyage:%s", routeId, accountKey, entryId, voyageId)
end

function island_route.new(config)
  local cfg = type(config) == "table" and config or {}
  local route = cfg.route ~= nil
    and route_config.clone_route(cfg.route)
    or route_config.get_default_route()
  local ok, reason = route_config.validate_route(route)
  assert(ok, "invalid route config: " .. tostring(reason))

  return {
    route = route,
    progressByAccount = {},
  }
end

function island_route.get_progress(state, accountKey)
  assert(type(state) == "table", "state required")
  if not is_non_empty_string(accountKey) then
    return nil
  end
  return clone_progress_view(state.progressByAccount[accountKey], #state.route.checkpoints)
end

function island_route.clear_account(state, accountKey)
  assert(type(state) == "table", "state required")
  if not is_non_empty_string(accountKey) or state.progressByAccount[accountKey] == nil then
    return false
  end
  state.progressByAccount[accountKey] = nil
  return true
end

function island_route.observe_ship_pose(state, shipPose, nowSeconds)
  assert(type(state) == "table", "state required")
  if type(shipPose) ~= "table"
    or not is_non_empty_string(shipPose.accountKey)
    or not is_non_empty_string(shipPose.entryId)
    or not is_non_empty_string(shipPose.voyageId)
    or type(shipPose.position) ~= "table"
    or not is_finite_number(shipPose.position.x)
    or not is_finite_number(shipPose.position.z) then
    return { action = "ignored", reason = "invalid_pose" }
  end

  local now = is_finite_number(nowSeconds) and nowSeconds or 0
  local route = state.route
  local checkpoints = route.checkpoints
  local totalCount = #checkpoints
  local accountKey = shipPose.accountKey

  local record = state.progressByAccount[accountKey]
  local resetForNewVoyage = false
  if not record or record.entryId ~= shipPose.entryId or record.voyageId ~= shipPose.voyageId then
    resetForNewVoyage = record ~= nil
    record = {
      accountKey = accountKey,
      entryId = shipPose.entryId,
      voyageId = shipPose.voyageId,
      passedCount = 0,
      completed = false,
      opId = nil,
      completedAtSeconds = nil,
    }
    state.progressByAccount[accountKey] = record
  end

  if record.completed then
    return {
      action = "already_completed",
      resetForNewVoyage = false,
      passedCount = record.passedCount,
      totalCheckpoints = totalCount,
      nextCheckpointIndex = nil,
      opId = record.opId,
      progress = clone_progress_view(record, totalCount),
    }
  end

  local advancedIds = {}
  while record.passedCount < totalCount do
    local nextCp = checkpoints[record.passedCount + 1]
    if not is_within_checkpoint(shipPose.position, nextCp) then
      break
    end
    record.passedCount = record.passedCount + 1
    advancedIds[#advancedIds + 1] = nextCp.id
  end

  if record.passedCount >= totalCount then
    local opId = island_route.derive_operation_id(
      route.routeId,
      accountKey,
      shipPose.entryId,
      shipPose.voyageId
    )
    record.completed = true
    record.opId = opId
    record.completedAtSeconds = now
    local completion = {
      routeId = route.routeId,
      islandName = route.islandName,
      accountKey = accountKey,
      entryId = shipPose.entryId,
      voyageId = shipPose.voyageId,
      opId = opId,
      opType = island_route.OP_TYPE,
      delta = route.progressDelta,
      completedAtSeconds = now,
      checkpointCount = totalCount,
      metadata = {
        routeId = route.routeId,
        islandName = route.islandName,
        entryId = shipPose.entryId,
        voyageId = shipPose.voyageId,
      },
    }
    return {
      action = "completed",
      resetForNewVoyage = resetForNewVoyage,
      passedCount = record.passedCount,
      totalCheckpoints = totalCount,
      nextCheckpointIndex = nil,
      advancedCheckpointIds = advancedIds,
      completion = completion,
      progress = clone_progress_view(record, totalCount),
    }
  end

  return {
    action = #advancedIds > 0 and "checkpoint_advanced" or "in_progress",
    resetForNewVoyage = resetForNewVoyage,
    passedCount = record.passedCount,
    totalCheckpoints = totalCount,
    nextCheckpointIndex = record.passedCount + 1,
    advancedCheckpointIds = advancedIds,
    progress = clone_progress_view(record, totalCount),
  }
end

function island_route.observe_step_result(state, stepResult, nowSeconds)
  assert(type(state) == "table", "state required")
  local ships = type(stepResult) == "table" and stepResult.ships or nil
  if type(ships) ~= "table" then
    return { observedCount = 0, observations = {}, completions = {} }
  end

  local observations = {}
  local completions = {}
  for index = 1, #ships do
    local obs = island_route.observe_ship_pose(state, ships[index], nowSeconds)
    observations[index] = obs
    if obs.action == "completed" and obs.completion then
      completions[#completions + 1] = obs.completion
    end
  end

  return {
    observedCount = #ships,
    observations = observations,
    completions = completions,
  }
end

function island_route.build_audit_log(completion, commitResult, context, nowSeconds)
  assert(type(completion) == "table", "completion required")
  local res = type(commitResult) == "table" and commitResult or {}
  local ctx = type(context) == "table" and context or {}
  local effectiveEntryId = is_non_empty_string(ctx.entryId) and ctx.entryId or completion.entryId
  local profile = type(res.profile) == "table" and res.profile or nil
  local isolation = profile and type(profile.isolation) == "table" and profile.isolation or nil

  local event = island_route.AUDIT_EVENTS.FAILED
  if res.ok then
    event = res.idempotentReplay
      and island_route.AUDIT_EVENTS.REPLAYED
      or island_route.AUDIT_EVENTS.CONFIRMED
  end

  local confirmedProgress = nil
  if res.sessionProfileData and res.sessionProfileData.confirmedProgress ~= nil then
    confirmedProgress = res.sessionProfileData.confirmedProgress
  elseif profile and profile.testProgress ~= nil then
    confirmedProgress = profile.testProgress
  end

  return {
    event = event,
    routeId = completion.routeId or route_config.ROUTE_ID,
    islandName = completion.islandName or route_config.ISLAND_NAME,
    opId = completion.opId,
    playSessionId = ctx.playSessionId or "unknown",
    runId = ctx.runId or "unknown",
    accountKey = completion.accountKey,
    testAccountAlias = ctx.testAccountAlias or (isolation and isolation.testAccountAlias) or "unknown",
    entryId = effectiveEntryId,
    voyageId = completion.voyageId,
    status = res.status or (res.ok and "committed" or "unknown"),
    reason = res.reason,
    idempotentReplay = res.idempotentReplay == true,
    recoveredFromUnknown = res.recoveredFromUnknown == true,
    delta = completion.delta or route_config.TEST_PROGRESS_DELTA,
    confirmedProgress = confirmedProgress,
    revision = res.revision,
    snapshotVersion = ctx.snapshotVersion,
    recoverySource = ctx.recoverySource,
    confirmedAtSeconds = is_finite_number(nowSeconds) and nowSeconds or (completion.completedAtSeconds or 0),
  }
end

function island_route.format_audit_log(auditLog)
  assert(type(auditLog) == "table", "auditLog required")
  return string.format(
    "[se-cannon100] %s route=%s opId=%s session=%s run=%s acct=%s alias=%s entry=%s voyage=%s status=%s replay=%s progress=%s rev=%s snap=%s",
    tostring(auditLog.event),
    tostring(auditLog.routeId),
    tostring(auditLog.opId),
    tostring(auditLog.playSessionId),
    tostring(auditLog.runId),
    tostring(auditLog.accountKey),
    tostring(auditLog.testAccountAlias),
    tostring(auditLog.entryId),
    tostring(auditLog.voyageId),
    tostring(auditLog.status),
    tostring(auditLog.idempotentReplay == true),
    tostring(auditLog.confirmedProgress),
    tostring(auditLog.revision),
    tostring(auditLog.snapshotVersion)
  )
end

function island_route.commit_completion(store, completion, context, nowSeconds)
  assert(type(store) == "table" and type(store.record_test_progress) == "function", "profile store required")
  assert(type(completion) == "table", "completion required")
  assert(is_non_empty_string(completion.accountKey), "completion.accountKey required")
  assert(is_non_empty_string(completion.opId), "completion.opId required")

  local ctx = type(context) == "table" and context or {}
  local effectiveEntryId = is_non_empty_string(ctx.entryId) and ctx.entryId or completion.entryId
  assert(is_non_empty_string(effectiveEntryId), "entryId required")

  local commitTime = is_finite_number(nowSeconds) and nowSeconds or (completion.completedAtSeconds or 0)
  local result = store:record_test_progress({
    accountKey = completion.accountKey,
    entryId = effectiveEntryId,
    opId = completion.opId,
    opType = completion.opType or island_route.OP_TYPE,
    delta = completion.delta or route_config.TEST_PROGRESS_DELTA,
    metadata = completion.metadata or {
      routeId = completion.routeId or route_config.ROUTE_ID,
      islandName = completion.islandName or route_config.ISLAND_NAME,
      entryId = completion.entryId,
      voyageId = completion.voyageId,
    },
  }, commitTime)

  local snapshotMessage = nil
  local confirmedProgress = nil
  if result.ok and result.sessionProfileData then
    confirmedProgress = result.sessionProfileData.confirmedProgress
    if ctx.registry then
      local currentSession = session_registry.get_session(ctx.registry, completion.accountKey)
      if currentSession and currentSession.entryId == effectiveEntryId then
        if (not result.idempotentReplay) or currentSession.confirmedProgress ~= confirmedProgress then
          snapshotMessage = session_registry.update_progress_and_entitlements(
            ctx.registry,
            completion.accountKey,
            confirmedProgress,
            result.sessionProfileData.entitlements
          )
        else
          snapshotMessage = session_registry.build_snapshot_for(ctx.registry, completion.accountKey)
        end
      end
    end
  end

  local auditLog = island_route.build_audit_log(completion, result, {
    entryId = effectiveEntryId,
    playSessionId = ctx.playSessionId,
    runId = ctx.runId,
    testAccountAlias = ctx.testAccountAlias,
    recoverySource = ctx.recoverySource,
    snapshotVersion = snapshotMessage and snapshotMessage.snapshotVersion or ctx.snapshotVersion,
  }, commitTime)

  return {
    ok = result.ok == true,
    status = result.status,
    reason = result.reason,
    error = result.error,
    idempotentReplay = result.idempotentReplay == true,
    recoveredFromUnknown = result.recoveredFromUnknown == true,
    opId = completion.opId,
    opResult = result.opResult,
    confirmedProgress = confirmedProgress,
    revision = result.revision,
    attempts = result.attempts,
    profile = result.profile,
    sessionProfileData = result.sessionProfileData,
    snapshotMessage = snapshotMessage,
    auditLog = auditLog,
  }
end

return island_route
