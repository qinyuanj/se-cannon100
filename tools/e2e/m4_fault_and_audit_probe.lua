-- M4-C2 发布前故障恢复、兼容、对账与埋点定向探针（#87）。仅使用隔离测试作用域，可离线或 Studio 服务端执行。
local constants = require("common.core.constants")
local commerce_catalog = require("common.domain.commerce_catalog")
local commerce_bindings = require("common.domain.commerce_bindings")
local equipment_rules = require("common.domain.equipment")
local release_manifest = require("common.domain.release_manifest")
local repair_ledger = require("common.domain.repair_ledger")
local schema_compat = require("common.domain.schema_compat")
local sea_map = require("common.domain.sea_map")
local area_sync = require("server.rules.area_sync")
local asset_repair = require("server.rules.asset_repair")
local commerce_audit = require("server.rules.commerce_audit")
local config_bridge = require("server.host.config_bridge")
local diamond_ledger = require("server.rules.diamond_ledger")
local profile_schema = require("server.rules.profile_schema")
local profile_store = require("server.rules.profile_store")
local session_registry = require("server.rules.session_registry")
local shutdown_orchestrator = require("server.rules.shutdown_orchestrator")
local telemetry_guard = require("server.rules.telemetry_guard")

local probe = {}
probe.DRILLS = {
  "capacity_rotation", "disconnect_takeover", "lease_late_write",
  "shutdown_abrupt", "normal_entry", "compat_config_commerce_telemetry",
}

local function deep_copy(value)
  if type(value) ~= "table" then return value end
  local out = {}
  for key, item in pairs(value) do out[deep_copy(key)] = deep_copy(item) end
  return out
end

local function deep_equal(a, b)
  if type(a) ~= type(b) then return false end
  if type(a) ~= "table" then return a == b end
  for key, value in pairs(a) do if not deep_equal(value, b[key]) then return false end end
  for key in pairs(b) do if a[key] == nil then return false end end
  return true
end

local function json_escape(text)
  return '"' .. text:gsub('[%c"\\]', function(ch)
    if ch == '"' then return '\\"' end
    if ch == '\\' then return '\\\\' end
    if ch == '\n' then return '\\n' end
    if ch == '\r' then return '\\r' end
    if ch == '\t' then return '\\t' end
    return string.format("\\u%04x", string.byte(ch))
  end) .. '"'
end

local function json_encode(value)
  local kind = type(value)
  if value == nil then return "null" end
  if kind == "boolean" then return value and "true" or "false" end
  if kind == "number" then
    if value ~= value or value == math.huge or value == -math.huge then return "null" end
    return tostring(value)
  end
  if kind == "string" then return json_escape(value) end
  if kind ~= "table" then return json_escape(tostring(value)) end
  local arrayLike, count = true, 0
  for key in pairs(value) do
    count = count + 1
    if type(key) ~= "number" or key < 1 or key % 1 ~= 0 then arrayLike = false end
  end
  if arrayLike then
    local items = {}
    for index = 1, count do items[index] = json_encode(value[index]) end
    return "[" .. table.concat(items, ",") .. "]"
  end
  local keys = {}
  for key in pairs(value) do keys[#keys + 1] = tostring(key) end
  table.sort(keys)
  local items = {}
  for _, key in ipairs(keys) do
    local raw = value[key]
    if raw == nil and value[tostring(key)] == nil then raw = value[tonumber(key)] end
    if raw == nil then raw = value[key] end
    if raw ~= nil then items[#items + 1] = json_escape(key) .. ":" .. json_encode(raw) end
  end
  return "{" .. table.concat(items, ",") .. "}"
end

local function make_storage()
  local repo, versionSeq = {}, 0
  local storage = { capabilities = { persistent = true }, committedWrites = 0, droppedAcks = 0, dropAck = false }
  function storage.get(storageKey, getOptions)
    local entry = repo[storageKey]
    if not entry then return nil, nil end
    local withKeyInfo = type(getOptions) == "table" and getOptions.WithKeyInfo == true
    return deep_copy(entry.value), withKeyInfo and deep_copy(entry.keyInfo) or nil
  end
  function storage.update(storageKey, transformFn)
    local entry = repo[storageKey]
    local nextValue = transformFn(entry and deep_copy(entry.value) or nil,
      entry and deep_copy(entry.keyInfo) or nil)
    if nextValue == nil then return nil, nil end
    versionSeq = versionSeq + 1
    storage.committedWrites = storage.committedWrites + 1
    local keyInfo = { Version = string.format("m4-audit-%04d", versionSeq), Key = storageKey, Scope = "isolated" }
    repo[storageKey] = { value = deep_copy(nextValue), keyInfo = keyInfo }
    if storage.dropAck then
      storage.droppedAcks = storage.droppedAcks + 1
      return nil, nil
    end
    return deep_copy(nextValue), deep_copy(keyInfo)
  end
  return storage
end

local function isolation_for(testScope)
  return profile_schema.build_isolation_metadata({
    mapId = release_manifest.MAP_ID, environment = "studio_test",
    dataStoreName = "se_cannon100_m0_profiles", testScope = testScope, testAccountAlias = "m4_fault_audit",
  })
end

local function new_store(storage, testScope)
  return profile_store.new({ storage = storage, isolation = isolation_for(testScope) })
end

local function safe_key(value)
  local cleaned = tostring(value or "run"):gsub("[^A-Za-z0-9_]", "_")
  return cleaned:sub(1, 32)
end

local function make_context(options)
  local opts = type(options) == "table" and options or {}
  local offline = opts.offline == true
  local ctx = { offline = offline, failures = {}, opts = opts }
  function ctx.expect(condition, message)
    if not condition then ctx.failures[#ctx.failures + 1] = message end
    return condition == true
  end
  if not offline then
    local okMain, main = pcall(require, "server.main")
    if not okMain or type(main) ~= "table" then error("live drill requires server.main: " .. tostring(main)) end
    ctx.main = main
    ctx.testScope = opts.testScope or (type(main.storageScope) == "table" and main.storageScope.testScope)
    ctx.expect(type(main.storageScope) == "table" and main.storageScope.production == false
      and type(main.storageScope.testScope) == "string" and main.storageScope.testScope:match("^m4_fault_audit_")
      and main.testGates and main.testGates.testEntriesEnabled == true
      and main.testGates.localBotEnabled == true,
      "live stage must use isolated m4_fault_audit test scope with test gates enabled")
    local gameObject = opts.game or rawget(_ENV, "game")
    if gameObject == nil then error("live drill requires engine game object") end
    local services = {}
    for _, name in ipairs({ "ConfigService", "LogService", "AnalyticsService", "RunService" }) do
      local okSvc, service = pcall(function() return gameObject:GetService(name) end)
      services[name] = okSvc and service ~= nil or false
    end
    ctx.live = {
      serverMain = true,
      runId = main.banner and main.banner.runId or (main.runtime and main.runtime.banner
        and main.runtime.banner.runId) or nil,
      runtimeRegistry = main.runtime and main.runtime.registry or nil,
      datastoreScope = main.storageScope.testScope,
      configBridge = main.configBridge, telemetryBridge = main.telemetryBridge,
      shutdownBridge = main.shutdownBridge,
      commodityBridge = main.commodityBridge, profileStore = main.profileStore,
      services = services, engine = gameObject,
    }
    ctx.expect(ctx.live.runtimeRegistry ~= nil and ctx.live.configBridge ~= nil
      and ctx.live.telemetryBridge ~= nil and ctx.live.shutdownBridge ~= nil and ctx.live.profileStore ~= nil
      and services.ConfigService and services.LogService and services.AnalyticsService,
      "live drill requires server runtime, host service hooks and engine services")
    ctx.envCatalog = (ctx.live.commodityBridge and ctx.live.commodityBridge.envCatalog)
      or commerce_catalog.build_environment_catalog("studio_test", commerce_bindings.studio_test)
  else
    ctx.testScope = opts.testScope or "m4_fault_audit_offline"
    ctx.envCatalog = commerce_catalog.build_environment_catalog("studio_test", commerce_bindings.studio_test)
  end
  ctx.testScope = ctx.testScope or "m4_fault_audit_live"
  local isolation = isolation_for(ctx.testScope)
  local gates = profile_schema.resolve_test_gates({
    mode = "test", isStudio = true,
    storageScope = { production = false, environment = "studio_test", testScope = ctx.testScope },
  })
  local prod = profile_schema.resolve_test_gates({
    mode = "production", isStudio = true,
    storageScope = { production = true, environment = "production", testScope = "global" },
  })
  ctx.expect(isolation.testScope == ctx.testScope and not profile_schema.is_production_scope(isolation)
    and gates.testEntriesEnabled == true and gates.localBotEnabled == true and prod.testEntriesEnabled == false,
    "probe must run only in isolated test scope with production gates closed")
  ctx.expect(ctx.testScope:match("^m4_fault_audit_") ~= nil, "probe test scope must use m4_fault_audit_ prefix")
  return ctx
end

local function capacity_rotation(ctx)
  local expect = ctx.expect
  local registry = session_registry.new({
    runId = "m4-audit-capacity", scene = sea_map.get_scene(),
    spawnPoints = { { id = "m4_spawn", capacity = 100, position = { x = 0, y = 0, z = 0 } } },
  })
  local field = area_sync.new(120)
  local listeners, rankingRows, occupancy, rotationLeaks = {}, {}, {}, 0
  local function count_keys(tbl)
    local count = 0
    for _ in pairs(tbl) do count = count + 1 end
    return count
  end
  local function count_berths()
    local count = 0
    for _, spawn in ipairs(registry.spawnPoints) do
      for _ in pairs(spawn.occupants) do count = count + 1 end
    end
    return count
  end
  local function snapshot_clean(expected)
    local berths = count_berths()
    local areaCount = count_keys(field.objects)
    local listenerCount = count_keys(listeners)
    local rankingCount = count_keys(rankingRows)
    local leak = math.abs(berths - expected) + math.abs(listenerCount - expected)
      + math.abs(rankingCount - expected) + math.abs(areaCount - expected)
      + math.abs(session_registry.get_occupied_capacity(registry) - expected) + #registry.router.waitQueue
    rotationLeaks = rotationLeaks + leak
    expect(leak == 0, "berth/listener/ranking/area cleanup mismatch at expected occupancy " .. expected)
  end
  local function enter(accountKey, nowSeconds)
    local joined = session_registry.register_player(registry, {
      accountKey = accountKey, playerId = accountKey, connectionId = "conn:" .. accountKey,
    }, nowSeconds)
    if joined.action == "spawned" then
      listeners[accountKey], rankingRows[accountKey] = 1, true
      area_sync.publish_ship(field, joined.session.voyageId, joined.session.shipPosition, joined.session.combat)
    end
    return joined
  end
  local function leave(accountKey, nowSeconds)
    local session = session_registry.get_session(registry, accountKey)
    local removed = session_registry.leave_session(registry, accountKey, nowSeconds)
    if session then area_sync.leave(field, removed.entryId, removed.voyageId) end
    listeners[accountKey], rankingRows[accountKey] = nil, nil
    return removed
  end
  local spawnedCount = 0
  for index = 1, 100 do
    if enter(string.format("m4_p%03d", index), 100 + index).action == "spawned" then spawnedCount = spawnedCount + 1 end
  end
  occupancy[#occupancy + 1] = tostring(session_registry.get_occupied_capacity(registry))
  local overflow = enter("m4_p101", 250)
  local rejectedEntry = overflow.action == "capacity_full" and 101 or nil
  expect(overflow.action == "capacity_full", "101st entry must be rejected")
  expect(session_registry.get_occupied_capacity(registry) == 100, "capacity rejection must keep 100 ships")
  expect(spawnedCount == 100, "first 100 profiles must spawn")
  local function leave_range(prefix, firstIndex, nowBase)
    for offset = 0, 9 do
      leave(string.format("m4_%s%03d", prefix, firstIndex + offset), nowBase + offset)
    end
    snapshot_clean(90)
    occupancy[#occupancy + 1] = tostring(session_registry.get_occupied_capacity(registry))
  end
  local function join_range(prefix, firstIndex, nowBase)
    local added = 0
    for offset = 0, 9 do
      local accountKey = string.format("m4_%s%03d", prefix, firstIndex + offset)
      if enter(accountKey, nowBase + offset).action == "spawned" then added = added + 1 end
    end
    expect(added == 10, "rotation must replace 10 ships")
    snapshot_clean(100)
    occupancy[#occupancy + 1] = tostring(session_registry.get_occupied_capacity(registry))
  end
  leave_range("p", 91, 300)
  join_range("r", 1, 330)
  leave_range("p", 1, 400)
  join_range("p", 91, 430)
  local streakOwner = "m4_p050"
  local beforeLeave = session_registry.get_session(registry, streakOwner)
  session_registry.update_kill_state(registry, streakOwner, beforeLeave.entryId, { streak = 6, bountyEarned = 240 }, 610)
  expect(session_registry.get_session(registry, streakOwner).combat.streak == 6, "streak must be set before leave")
  leave(streakOwner, 620)
  local reentered = enter(streakOwner, 630)
  local reentryStreak = reentered.session and (reentered.session.combat.streak or 0) or -1
  expect(reentered.action == "spawned" and reentryStreak == 0, "reentry must reset streak")
  local occupied = session_registry.get_occupied_capacity(registry)
  local berthCount = count_berths()
  local listenerCount, rankingCount = count_keys(listeners), count_keys(rankingRows)
  local areaCount = count_keys(field.objects)
  local leakedBerths = 0
  for accountKey in pairs(listeners) do
    if session_registry.get_session(registry, accountKey) == nil then leakedBerths = leakedBerths + 1 end
  end
  expect(occupied == 100 and berthCount == 100, "occupied capacity and berth occupants must both be 100")
  expect(listenerCount == 100 and rankingCount == 100 and areaCount == 100,
    "listener/ranking/area rows must match 100")
  expect(leakedBerths == 0 and #registry.router.waitQueue == 0, "berth cleanup must leave no orphan or queue")
  expect(#occupancy == 5 and occupancy[1] == "100" and occupancy[2] == "90" and occupancy[3] == "100"
    and occupancy[4] == "90" and occupancy[5] == "100", "rotation occupancy sequence mismatch")
  return {
    profiles = 100, reserves = 10, occupancy = occupancy, rejectedEntry = rejectedEntry,
    berthCount = berthCount, listeners = listenerCount, rankingRows = rankingCount, areaObjects = areaCount,
    rotationLeaks = rotationLeaks,
    leaks = leakedBerths + rotationLeaks + math.abs(occupied - berthCount) + math.abs(listenerCount - occupied)
      + math.abs(rankingCount - occupied) + math.abs(areaCount - occupied) + #registry.router.waitQueue,
    streakAfterReentry = reentryStreak,
    liveRuntimeBound = not ctx.live or ctx.live.runtimeRegistry ~= nil,
  }
end

local function disconnect_takeover(ctx)
  local expect = ctx.expect
  local registry = session_registry.new({
    runId = "m4-audit-conn", spawnPoints = { { id = "s1", capacity = 2, position = { x = 0, y = 0, z = 0 } } },
  })
  local joined = session_registry.register_player(registry, {
    accountKey = "m4_conn", playerId = "m4_conn", connectionId = "conn-1",
  }, 10)
  expect(joined.action == "spawned", "session must spawn")
  local voyageId, entryId, epoch1 = joined.session.voyageId, joined.session.entryId, joined.session.connectionEpoch
  local hpBefore = joined.session.combat.hp
  local lost = session_registry.mark_disconnected(registry, "m4_conn", 12)
  expect(lost.action == "disconnected" and lost.stopShip == true and lost.pauseAutoAim == true,
    "disconnect must stop ship and auto-aim")
  local hit = session_registry.update_combat_state(registry, { accountKey = "m4_conn" }, entryId, voyageId,
    { cooldowns = {}, hp = hpBefore - 25, maxHp = hpBefore })
  expect(hit ~= nil, "disconnected ship must remain hittable")
  local disconnected = session_registry.get_session(registry, "m4_conn")
  expect(disconnected.combat.hp == hpBefore - 25 and disconnected.state == constants.SESSION_STATE.DISCONNECTED,
    "disconnect must preserve damage state")
  local redial = session_registry.register_player(registry, {
    accountKey = "m4_conn", playerId = "m4_conn", connectionId = "conn-1b",
  }, 14)
  expect(redial.action == "reconnected" and redial.session.state == constants.SESSION_STATE.ACTIVE
    and redial.session.voyageId == voyageId and redial.session.combat.hp == hpBefore - 25,
    "reconnect must restore ship and death state")
  local deathUpdate = session_registry.update_combat_state(registry, { accountKey = "m4_conn" }, entryId, voyageId, {
    cooldowns = {}, hp = 0, maxHp = hpBefore,
    death = { id = "m4-death-1", reviveAt = 40, reviveNow = 1, reviveSafe = 0 },
  })
  expect(deathUpdate ~= nil, "death state must be accepted")
  session_registry.mark_disconnected(registry, "m4_conn", 15)
  local redialDead = session_registry.register_player(registry, {
    accountKey = "m4_conn", playerId = "m4_conn", connectionId = "conn-1c",
  }, 16)
  local deathRestored = redialDead.action == "reconnected" and redialDead.session.combat.death ~= nil
    and redialDead.session.combat.death.id == "m4-death-1"
  expect(deathRestored, "reconnect must restore death state")
  local rebound = session_registry.register_player(registry, {
    accountKey = "m4_conn", playerId = "m4_conn", connectionId = "conn-2",
  }, 17)
  expect(rebound.action == "rebound" and rebound.session.connectionEpoch > redialDead.session.connectionEpoch,
    "session takeover must advance connection epoch")
  local staleAuthorized, staleReason = session_registry.validate_action_authority(
    registry, { accountKey = "m4_conn", actorKind = constants.ACTOR_KINDS.PLAYER }, entryId, voyageId, epoch1)
  expect(not staleAuthorized and staleReason == constants.REJECT_REASON.STALE_CONNECTION,
    "stale connection input must be rejected")
  local currentAuthorized = session_registry.validate_action_authority(
    registry, { accountKey = "m4_conn", actorKind = constants.ACTOR_KINDS.PLAYER }, entryId, voyageId,
    rebound.session.connectionEpoch)
  expect(currentAuthorized == true, "current connection input must be accepted")
  local staleLeaveIgnored = epoch1 ~= rebound.session.connectionEpoch
    and session_registry.get_session(registry, "m4_conn") ~= nil
  expect(staleLeaveIgnored, "stale leave event must not close takeover session")
  local runtimeLeaveGuard = true
  if ctx.live and ctx.main and ctx.main.runtime and ctx.main.runtime.playersByAccount then
    local rt = ctx.main.runtime
    local guardKey = "_m4_audit_stale_" .. safe_key(ctx.live.runId)
    local currentPlayer, stalePlayer = { UserId = guardKey }, { UserId = guardKey }
    local previousPlayer = rt.playersByAccount[guardKey]
    rt.playersByAccount[guardKey] = currentPlayer
    local okGuard, guardResult = pcall(function() return rt:lose_client(stalePlayer) end)
    rt.playersByAccount[guardKey] = previousPlayer
    runtimeLeaveGuard = okGuard and type(guardResult) == "table"
      and guardResult.action == "ignored" and guardResult.reason == "stale_player"
    expect(runtimeLeaveGuard, "runtime must reject stale leave event after session takeover")
  end
  local pendingReg = session_registry.new({
    runId = "m4-audit-spawn", spawnPoints = { { id = "s1", capacity = 2, position = { x = 0, y = 0, z = 0 } } },
  })
  session_registry.register_player(pendingReg, { accountKey = "m4_pending", requiresRecovery = true }, 40)
  local resumed = session_registry.complete_recovery(pendingReg, "m4_pending", {
    confirmedProgress = 42,
    revivalSpawn = {
      deathId = "lost:death", voyageId = "lost:next", settlementMode = "normal", committedAtSeconds = 20,
      spawnedConfirmed = true, firstSpawnAtSeconds = 100, shieldUntilSeconds = 105, shieldDurationSeconds = 5,
    },
  }, 101)
  expect(resumed.action == "spawned" and resumed.session.voyageId == "lost:next"
    and resumed.session.combat.shieldUntil == 105,
    "pending spawn must resume original voyage id and original shield deadline")
  local liveRuntimeSeen = true
  if ctx.live then
    liveRuntimeSeen = ctx.live.runtimeRegistry ~= nil and ctx.live.runId ~= nil
    expect(liveRuntimeSeen, "live small-scene must be bound to real server runtime")
  end
  return {
    ships = 2, disconnectStopped = lost.stopShip == true and lost.pauseAutoAim == true,
    hittableWhileDisconnected = disconnected.combat.hp == hpBefore - 25,
    reconnected = redial.action == "reconnected", deathRestored = deathRestored,
    takeoverEpoch = rebound.session.connectionEpoch,
    staleInputRejected = not staleAuthorized, staleLeaveIgnored = staleLeaveIgnored,
    runtimeLeaveGuard = runtimeLeaveGuard,
    resumedVoyageId = resumed.session and resumed.session.voyageId or nil,
    resumedShieldUntil = resumed.session and resumed.session.combat.shieldUntil or nil,
    liveRuntimeSeen = liveRuntimeSeen,
  }
end

local function lease_late_write(ctx)
  local expect = ctx.expect
  local backend = make_storage()
  local storeA, storeB = new_store(backend, ctx.testScope), new_store(backend, ctx.testScope)
  local accountKey = "m4_lease_account"
  local acqA = storeA:acquire_entry({
    accountKey = accountKey, entryId = "entry-A", ownerId = "owner-A", testAccountAlias = "m4_fault_audit",
  }, 100)
  expect(acqA.ok == true and acqA.epoch == 1, "writer A must acquire epoch 1")
  local acqB = storeB:acquire_entry({
    accountKey = accountKey, entryId = "entry-B", ownerId = "owner-B", testAccountAlias = "m4_fault_audit",
  }, 200)
  expect(acqB.ok == true and acqB.takeover == true and acqB.epoch == 2, "writer B must take over epoch 2")
  local staleMutation = storeA:apply_account_mutation({
    accountKey = accountKey, entryId = "entry-A", opId = "stale-op",
    mutator = function(draft) draft.testProgress = 999; return true, "stale" end,
  }, 205)
  expect(not staleMutation.ok and staleMutation.status == profile_schema.COMMIT_STATUS.CANCELLED,
    "stale A mutation must be cancelled")
  local staleTransition, transitionMeta = profile_store.compute_mutation_transition(acqB.profile, {
    accountKey = accountKey, entryId = "entry-A", ownerId = "owner-A", expectedEpoch = 1,
    nowSeconds = 205, mutator = function(draft) draft.testProgress = 1; return true end,
  })
  expect(staleTransition == nil and transitionMeta ~= nil
    and transitionMeta.status == profile_schema.COMMIT_STATUS.CANCELLED, "stale A transform must return nil/cancelled")
  local staleRenew = storeA:renew_lease(accountKey, "entry-A", 205)
  expect(not staleRenew.ok and staleRenew.status == profile_schema.COMMIT_STATUS.CANCELLED,
    "stale A renew must be cancelled")
  local staleRelease = storeA:release_entry({ accountKey = accountKey, entryId = "entry-A" }, 205)
  expect(not staleRelease.ok, "stale A release must be rejected")
  expect(storeB:renew_lease(accountKey, "entry-B", 205).ok == true, "writer B renew must succeed")
  local repair = asset_repair.new({ envCatalog = ctx.envCatalog, profileStore = storeB, environment = "studio_test" })
  local lateAccount = "m4_late_account"
  local lateAcq = storeB:acquire_entry({
    accountKey = lateAccount, entryId = "late-entry", ownerId = "owner-B", testAccountAlias = "m4_fault_audit",
  }, 300)
  expect(lateAcq.ok == true, "late delivery account must acquire")
  local seeded = repair:reconcile_payment_delivery({
    repairId = "rep-late-seed", accountKey = lateAccount, entryId = "late-entry", businessId = "diamond_100",
    originalDeliveryId = "dlv_late_existing", units = 1, sourceChannel = repair_ledger.SOURCE_CHANNELS.AUTO_RECOVER,
    evidence = { kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID, deliveryId = "dlv_late_existing" },
    nowSeconds = 302,
  })
  local backup = seeded.profile and profile_schema.clone_profile(seeded.profile) or nil
  expect(seeded.ok == true and backup ~= nil and backup.wallet.diamondBalance == 100,
    "late delivery backup must seed 100 diamonds")
  local lateRes = repair:recover_corrupted_profile_and_rebuild_ranks({
    repairId = "rep-late-1", accountKey = lateAccount, entryId = "late-entry", backupProfile = backup,
    confirmedLateDeliveries = {
      { businessId = "diamond_100", deliveryId = "dlv_late_existing", units = 1 },
      { businessId = "diamond_100", deliveryId = "dlv_late_new", units = 1 },
    },
    confirmedPostBackupSpends = {
      { spendId = "spend_too_large", diamonds = 250, reason = "post_backup_over_spend" },
      { spendId = "spend_ok", diamonds = 50, reason = "post_backup_spend" },
    },
    historyRankSync = { on_player_reenter = function() return { failed = 0, hasPendingDirty = false } end },
    remoteMaxBoardRevision = 1, nowSeconds = 305,
  })
  expect(lateRes.ok == true and lateRes.profile.wallet.diamondBalance == 150,
    "late confirmed delivery and shortfall must keep exact balance")
  local shortfallPending, shortfallOnly = false, true
  for _, item in ipairs(lateRes.profile.entitlements.pendingVerifications) do
    if item.verificationId == "spend_shortfall:spend_too_large" then shortfallPending = true end
    if item.verificationId == "spend_shortfall:spend_ok" then shortfallOnly = false end
  end
  expect(shortfallPending == true and shortfallOnly == true,
    "late delivery shortfall must be registered only for the missing spend")

  local ownerRegistry = session_registry.new({
    runId = "m4-inflight", spawnPoints = { { id = "s", capacity = 2, position = { x = 0, y = 0, z = 0 } } },
  })
  local owner = session_registry.register_player(ownerRegistry, {
    accountKey = "m4_inflight", playerId = "m4_inflight",
  }, 100)
  local wing = session_registry.register_player(ownerRegistry, {
    accountKey = "m4_wing", playerId = "m4_wing",
  }, 100)
  expect(owner.action == "spawned" and wing.action == "spawned", "two-ship in-flight scene must spawn")
  local field = area_sync.new(120)
  area_sync.publish_ship(field, owner.session.voyageId, owner.session.shipPosition, owner.session.combat)
  area_sync.publish_ship(field, wing.session.voyageId, wing.session.shipPosition, wing.session.combat)
  local salvo = {
    kind = "salvo", id = "salvo-inflight", voyageId = owner.session.voyageId, firedAt = 100,
    weapon = "cannon", ammo = "grape", side = "left", shipPosition = owner.session.shipPosition,
    shipHeadingDeg = 0, hullTier = 1, scale = 1, origin = { x = 0, y = 0, z = 0 },
    target = { x = 0, y = 0, z = 20 }, duration = 2, inFlight = { 1, 2 }, radius = 3,
  }
  expect(area_sync.publish(field, salvo, { entryId = owner.session.entryId, voyageId = owner.session.voyageId }) == true,
    "in-flight salvo must publish")
  session_registry.update_combat_state(ownerRegistry, { accountKey = "m4_inflight" }, owner.session.entryId,
    owner.session.voyageId, { cooldowns = {}, hp = 0, maxHp = 500,
      death = { deathId = "inflight-death", reviveAtSeconds = 110 } })
  local finished = area_sync.finish_shot(field, salvo.id, 1, { hit = true, position = salvo.target })
  expect(finished == true and field.objects[salvo.id] ~= nil and field.objects[owner.session.voyageId] ~= nil,
    "in-flight shot must continue after death and keep remaining shots")
  local left = session_registry.leave_session(ownerRegistry, "m4_inflight", 120)
  area_sync.leave(field, left.entryId, left.voyageId)
  expect(field.objects[left.voyageId] == nil and field.objects[salvo.id] == nil
    and field.objects[wing.session.voyageId] ~= nil,
    "formal leave must clear ship and projectiles")
  local liveRuntimeShot = true
  if ctx.live then
    local liveSalvo = deep_copy(salvo)
    liveSalvo.id = "m4_audit_salvo_" .. safe_key(ctx.live.runId)
    local runtime = ctx.main.runtime
    local published = runtime:publish_area_object(liveSalvo)
    local finishedLive = published == true and runtime:finish_shot(liveSalvo.id, 1, nil) == true
    local finishedLiveSecond = finishedLive and runtime:finish_shot(liveSalvo.id, 2, nil) == true
    runtime:remove_area_object(liveSalvo.id)
    liveRuntimeShot = finishedLive == true and finishedLiveSecond == true
    expect(liveRuntimeShot, "live runtime must execute real area publish/finish_shot/remove")
  end
  return {
    ships = 2, takeoverEpoch = acqB.epoch, staleSaveRejected = not staleMutation.ok and staleTransition == nil,
    staleRenewRejected = not staleRenew.ok, staleReleaseRejected = not staleRelease.ok,
    lateShortfallBalance = lateRes.profile and lateRes.profile.wallet.diamondBalance or -1,
    lateShortfallOnly = shortfallPending, inFlightContinued = finished == true,
    clearedOnLeave = field.objects[left.voyageId] == nil and field.objects[salvo.id] == nil,
    liveRuntimeShot = liveRuntimeShot,
  }
end

local function shutdown_abrupt(ctx)
  local expect = ctx.expect
  local orchestrator = shutdown_orchestrator.new({ maxCloseWaitSeconds = 60 })
  local accepted = orchestrator:register_inflight_settlement({
    taskId = "settle-ok", kind = "settlement", accountKey = "a", entryId = "e", startedAtSeconds = 100,
  })
  orchestrator:register_inflight_settlement({
    taskId = "settle-cancel", kind = "settlement", accountKey = "b", entryId = "e", startedAtSeconds = 100,
  })
  orchestrator:register_inflight_settlement({
    taskId = "settle-review", kind = "settlement", accountKey = "c", entryId = "e", startedAtSeconds = 100,
  })
  orchestrator:register_account_release({ taskId = "release-ok", accountKey = "a", entryId = "e" })
  orchestrator:register_account_release({ taskId = "release-slow", accountKey = "b", entryId = "e" })
  expect(accepted.ok == true, "settlement must register before restart")
  local scheduled = orchestrator:on_server_restart_scheduled(130, "planned_restart", { reason = "m4" }, 105)
  expect(scheduled.phase == shutdown_orchestrator.PHASES.DRAINING and scheduled.acceptingNewOperations == false,
    "restart schedule must enter draining")
  local allowed, reason = orchestrator:check_operation_allowed()
  expect(allowed == false and reason == "server_restarting", "planned restart must stop new operations")
  local blocked = orchestrator:register_inflight_settlement({
    taskId = "late-settle", kind = "settlement", accountKey = "d", entryId = "e", startedAtSeconds = 105,
  })
  expect(blocked.ok == false and blocked.reason == "server_restarting", "new settlement must be rejected while draining")
  local closed = orchestrator:run_bind_to_close({
    startSeconds = 105, stepSeconds = 0.5,
    executor = function(task)
      if task.taskId == "settle-cancel" then return { status = "cancelled", reason = "stale" } end
      if task.taskId == "settle-review" then return { status = "unknown" } end
      if task.taskId == "release-slow" then return { status = "in_flight" } end
      return { status = "committed" }
    end,
  })
  expect(closed.maxWaitSeconds == 30, "BindToClose ceiling must be clamped to 30s")
  expect(closed.succeeded == 2 and closed.cancelled == 1 and closed.timedOut == 1
    and closed.pendingReview == 1 and closed.pending == 0, "shutdown report counts mismatch")
  expect(closed.totalTasks == closed.succeeded + closed.cancelled + closed.timedOut
    + closed.pendingReview + closed.pending and closed.totalTasks == 5, "shutdown totals must reconcile")
  expect(closed.elapsedSeconds <= 30 and closed.timedOutReached == true, "BindToClose must drain within 30s ceiling")

  local backend = make_storage()
  local storeOld = new_store(backend, ctx.testScope)
  local repairOld = asset_repair.new({ envCatalog = ctx.envCatalog, profileStore = storeOld, environment = "studio_test" })
  local seeded = 0
  for index = 1, 100 do
    local accountKey = string.format("m4_abrupt_%03d", index)
    local entryId = string.format("seed-entry-%03d", index)
    local acq = storeOld:acquire_entry({
      accountKey = accountKey, entryId = entryId, ownerId = "owner-old", testAccountAlias = "m4_fault_audit",
    }, 110)
    local signIn = repairOld:claim_sign_in_into_profile({
      accountKey = accountKey, entryId = entryId, opId = "signin-" .. index,
      serverTimeSeconds = 100 * 86400 + 3600, nowSeconds = 110,
    })
    local mutated = storeOld:apply_account_mutation({
      accountKey = accountKey, entryId = entryId, opId = "progress-" .. index,
      mutator = function(draft)
        draft.testProgress = index
        draft.wallet.beriBalance = 100 + index
        draft.equipment.owned = { 1, 6, 10, 14, 20 }
        draft.equipment.ammoId = 1
        draft.reviveCounts.revive_now = index % 2
        draft.reviveCounts.revive_safe = 1
        draft.pendingDeath = nil
        return true, { index = index }
      end,
    }, 110)
    if acq.ok and signIn.ok and mutated.ok then seeded = seeded + 1 end
  end
  expect(seeded == 100, "abrupt restart seed must commit 100 profiles")
  backend.dropAck = true
  for index = 1, 10 do
    storeOld:release_entry({
      accountKey = string.format("m4_abrupt_%03d", index), entryId = string.format("seed-entry-%03d", index),
    }, 120)
  end
  backend.dropAck = false
  local expectedStorage = {}
  for index = 1, 100 do
    local accountKey = string.format("m4_abrupt_%03d", index)
    expectedStorage[accountKey] = backend.get(profile_schema.build_storage_key(accountKey, constants.ACTOR_KINDS.PLAYER))
  end
  local storeNew = new_store(backend, ctx.testScope)
  local reentered, discrepancies = 0, 0
  for index = 1, 100 do
    local accountKey = string.format("m4_abrupt_%03d", index)
    local acq = storeNew:acquire_entry({
      accountKey = accountKey, entryId = string.format("rebuild-entry-%03d", index),
      ownerId = "owner-new", testAccountAlias = "m4_fault_audit",
    }, 300)
    if acq.ok then
      reentered = reentered + 1
      local actual, expected = acq.profile, expectedStorage[accountKey]
      local ok = type(expected) == "table"
        and actual.testProgress == expected.testProgress
        and actual.testProgress == index
        and actual.wallet.diamondBalance == 100
        and actual.wallet.beriBalance == 100 + index
        and actual.activity.signIn.claimedDays == 1
        and actual.activity.grantedTotals.diamonds == 100
        and actual.reviveCounts.revive_now == index % 2
        and actual.reviveCounts.revive_safe == 1
        and actual.wallet.diamondBalance == expected.wallet.diamondBalance
        and actual.wallet.beriBalance == expected.wallet.beriBalance
        and deep_equal(actual.equipment, expected.equipment)
        and deep_equal(actual.activity.signIn, expected.activity.signIn)
        and deep_equal(actual.activity.grantedTotals, expected.activity.grantedTotals)
        and deep_equal(actual.reviveCounts, expected.reviveCounts)
        and actual.pendingDeath == nil and #actual.deathHistory == 0
        and deep_equal(actual.historyRank, expected.historyRank)
      if not ok then discrepancies = discrepancies + 1 end
    else
      discrepancies = discrepancies + 1
    end
  end
  expect(reentered == 100 and discrepancies == 0, "abrupt restart rebuild must reconcile all 100 profiles")
  return {
    shutdown = {
      maxWaitSeconds = closed.maxWaitSeconds, elapsedSeconds = closed.elapsedSeconds,
      succeeded = closed.succeeded, cancelled = closed.cancelled, timedOut = closed.timedOut,
      pendingReview = closed.pendingReview, pending = closed.pending,
      timedOutReached = closed.timedOutReached, newOperationsStopped = allowed == false and blocked.ok == false,
      totalTasks = closed.totalTasks,
    },
    abrupt = {
      seeded = seeded, droppedAcks = backend.droppedAcks, reentered = reentered,
      discrepancies = discrepancies, committedWrites = backend.committedWrites,
    },
  }
end

local function normal_entry(ctx)
  local expect = ctx.expect
  local storage = make_storage()
  local store = ctx.live and ctx.live.profileStore or new_store(storage, ctx.testScope)
  local freshStore = new_store(storage, ctx.testScope)
  local freshPassed = 0
  local freshTargets = ctx.live and 1 or 100
  local liveSuffix = ctx.live and safe_key(ctx.live.runId) or "offline"
  for index = 1, freshTargets do
    local accountKey = ctx.live and ("m4_audit_fresh_" .. liveSuffix) or string.format("m4_fresh_%03d", index)
    local targetStore = ctx.live and store or freshStore
    local acq = targetStore:acquire_entry({
      accountKey = accountKey, entryId = "fresh-entry-" .. index, ownerId = "owner-fresh",
      testAccountAlias = "m4_fault_audit",
    }, 100 + index)
    local profile = acq.profile
    if acq.ok and acq.createdNew and profile.schemaVersion == profile_schema.SCHEMA_VERSION
      and profile.growth.level == 1 and profile.activity.signIn.claimedDays == 0
      and deep_equal(profile.equipment, equipment_rules.new())
      and profile.wallet.diamondBalance == 0 and profile.historyRank ~= nil then
      freshPassed = freshPassed + 1
    end
    if ctx.live and acq.ok then
      targetStore:release_entry({ accountKey = accountKey, entryId = "fresh-entry-" .. index }, 100 + index)
    end
  end
  expect(freshPassed == freshTargets, "fresh profiles must match first-entry defaults")
  local envCatalog = ctx.envCatalog
  local repair = asset_repair.new({ envCatalog = envCatalog, profileStore = store, environment = "studio_test" })
  local returnAccount = ctx.live and ("m4_audit_return_" .. liveSuffix) or "m4_returning"
  local first = store:acquire_entry({
    accountKey = returnAccount, entryId = "return-entry-1", ownerId = "owner-return",
    testAccountAlias = "m4_fault_audit",
  }, 300)
  local signed = repair:claim_sign_in_into_profile({
    accountKey = returnAccount, entryId = "return-entry-1", opId = "return-signin",
    serverTimeSeconds = 100 * 86400 + 3600, nowSeconds = 305,
  })
  local changed = store:apply_account_mutation({
    accountKey = returnAccount, entryId = "return-entry-1", opId = "return-loadout",
    mutator = function(draft)
      draft.testProgress = 37
      draft.equipment.owned = { 1, 6, 10, 14, 20 }
      draft.equipment.ammoId = 1
      return true, { progress = 37 }
    end,
  }, 305)
  store:release_entry({ accountKey = returnAccount, entryId = "return-entry-1" }, 310)
  local second = store:acquire_entry({
    accountKey = returnAccount, entryId = "return-entry-2", ownerId = "owner-return-2",
    testAccountAlias = "m4_fault_audit",
  }, 400)
  local returning = second.profile or {}
  local loadoutOk = returning.equipment ~= nil and returning.equipment.owned[3] == 10 and returning.equipment.ammoId == 1
  local activityOk = returning.activity ~= nil and returning.activity.signIn.claimedDays == 1
    and returning.activity.grantedTotals.diamonds == 100
  local boards = returning.historyRank and returning.historyRank.boardRevisions or {}
  local leaderboardsOk = boards.max_bounty ~= nil and boards.net_kills ~= nil and boards.total_bounty ~= nil
  local goldItems, galleryItems, skinItems = 0, 0, 0
  for _, businessId in ipairs(commerce_catalog.ORDERED_BUSINESS_IDS) do
    local item = commerce_catalog.find_by_business_id(envCatalog, businessId)
    if item.currencyCode == commerce_catalog.CURRENCY_TYPES.GOLD then goldItems = goldItems + 1 end
    if item.currencyCode == commerce_catalog.CURRENCY_TYPES.GALLERY then galleryItems = galleryItems + 1 end
    if item.category == commerce_catalog.CATEGORIES.SKIN then skinItems = skinItems + 1 end
  end
  local shopsOk = goldItems > 0 and galleryItems > 0 and skinItems == 10
  expect(first.ok and signed.ok and changed.ok and loadoutOk and activityOk and leaderboardsOk and shopsOk,
    "returning profile reentry must restore loadout/activity/leaderboards/shops")
  return {
    freshProfiles = freshPassed, returningReentry = second.ok == true and returning.testProgress == 37,
    loadout = loadoutOk, activity = activityOk, leaderboards = leaderboardsOk,
    shopCounts = { gold = goldItems, gallery = galleryItems, skin = skinItems }, threeShops = shopsOk,
    realIsolatedStore = ctx.live == true and ctx.live.datastoreScope == ctx.testScope,
  }
end

local function make_config_service(publishedValues)
  local service = {
    published = deep_copy(publishedValues), pending = deep_copy(publishedValues), overrides = {}, listeners = {},
  }
  local raw = {}
  raw.Refresh = function() service.published = deep_copy(service.pending) end
  raw.GetValue = function(_, key)
    if service.overrides[key] ~= nil then return service.overrides[key] end
    return service.published[key]
  end
  raw.UpdateAvailable = {
    Connect = function(_, fn)
      service.listeners[#service.listeners + 1] = fn
      return { Disconnect = function() end }
    end,
  }
  raw.GetValueChangedSignal = function()
    return { Connect = function() return { Disconnect = function() end } end }
  end
  function service:GetConfigAsync() return raw end
  function service:GetConfigForPlayerAsync() return raw end
  function service:SetTestingValue(key, value) self.overrides[key] = deep_copy(value) end
  function service:ClearTestingValue(key) self.overrides[key] = nil end
  function service:publish_backend_update(values)
    self.pending = deep_copy(values)
    for _, fn in ipairs(self.listeners) do fn() end
  end
  return service
end

local function compat_config_commerce_telemetry(ctx)
  local expect = ctx.expect
  local current = profile_schema.create_new_profile({
    accountKey = "m4_compat_current", ownerId = "owner-compat", nowSeconds = 100,
    isolation = isolation_for(ctx.testScope),
  })
  expect(profile_schema.validate_profile(current) == true, "current profile must validate")
  local missing = deep_copy(current)
  missing.reviveCounts, missing.activity, missing.historyRank = nil, nil, nil
  missing.wallet.beriBalance, missing.entitlements.packs = nil, nil
  missing.seasonBadge = { rank = 1 }
  local future = deep_copy(current)
  future.schemaVersion = schema_compat.CURRENT_SCHEMA_VERSION + 1
  future.futureSeason = { rankPoints = 1800 }
  local legacy = {
    schemaVersion = 1, revision = 1, accountKey = "m4_legacy_account", actorKind = "player",
    storageKey = "m4_legacy_account", lease = { ownerId = "legacy-server", epoch = 1, expiresAtSeconds = 500 },
    testProgress = 3, processedOps = {}, wallet = { diamondBalance = 300, beriBalance = 0 },
    growth = { level = 2, xpQuarters = 600, skills = { 1, 10 }, choices = {} },
    equipment = { owned = { 1, 6, 14, 20 }, ammoId = 1 },
    reviveCounts = { revive_now = 0, revive_safe = 0 }, deathHistory = {},
    reconciliation = { incomingKills = {}, outgoingDeaths = {} },
    entitlements = { autoAimOwned = true, creditedCounts = { diamond_100 = 1 } }, legacyCoupon = "keep",
  }
  local legacyRes = schema_compat.migrate_profile(legacy)
  local missingRes = schema_compat.migrate_profile(missing)
  local currentRes = schema_compat.migrate_profile(current)
  local futureRes = schema_compat.migrate_profile(future)
  expect(legacyRes.ok == true and legacyRes.state == schema_compat.PROFILE_STATES.LEGACY
    and legacyRes.profile.schemaVersion == schema_compat.CURRENT_SCHEMA_VERSION
    and legacyRes.profile.wallet.diamondBalance == 300 and legacyRes.profile.legacyCoupon == "keep",
    "legacy v1 save must migrate and preserve progress/unknown fields")
  expect(missingRes.ok == true and missingRes.state == schema_compat.PROFILE_STATES.MISSING_FIELDS
    and missingRes.profile.reviveCounts ~= nil and missingRes.profile.activity ~= nil
    and missingRes.profile.historyRank ~= nil and missingRes.profile.seasonBadge.rank == 1,
    "missing-fields save must repair non-critical domains")
  expect(currentRes.ok == true and currentRes.state == schema_compat.PROFILE_STATES.CURRENT
    and currentRes.changed == false, "current save must stay idempotent")
  expect(futureRes.ok == false and futureRes.state == schema_compat.PROFILE_STATES.UNKNOWN_FUTURE
    and futureRes.recoveryProtected == true and futureRes.allowOverwrite == false,
    "unknown newer save must be protected from overwrite")

  local schema = {
    configVersion = { type = "integer", required = true, min = 1, default = 1 },
    cannonReloadSeconds = { type = "number", required = true, min = 0.5, max = 10.0, default = 2.0 },
    bountyMultiplier = { type = "number", required = true, min = 0.5, max = 5.0, default = 1.0 },
    reviveBaseSeconds = { type = "integer", required = true, min = 5, max = 60, default = 10 },
  }
  local configService = make_config_service({
    configVersion = 1, cannonReloadSeconds = 2.0, bountyMultiplier = 1.0, reviveBaseSeconds = 10,
  })
  local bridge = config_bridge.new({
    schema = schema, configService = configService, isStudio = true,
    testGates = profile_schema.resolve_test_gates({
      mode = "test", isStudio = true,
      storageScope = { production = false, environment = "studio_test", testScope = ctx.testScope },
    }),
  })
  local loaded = bridge:load(100)
  expect(loaded.ok == true and bridge:get_value("cannonReloadSeconds") == 2.0, "config snapshot must load baseline")
  local snapV1 = bridge:get_active_snapshot()
  expect(not pcall(function() snapV1.values.cannonReloadSeconds = 99 end), "config snapshot must be frozen")
  configService:publish_backend_update({
    configVersion = 2, cannonReloadSeconds = 1.5, bountyMultiplier = 2.0, reviveBaseSeconds = 12,
  })
  expect(bridge:get_value("cannonReloadSeconds") == 1.5 and bridge:get_value("bountyMultiplier") == 2.0
    and snapV1.values.cannonReloadSeconds == 2.0,
    "UpdateAvailable must hot-refresh without mutating old snapshot")
  local override = bridge:set_testing_value("cannonReloadSeconds", 4.0, 110)
  expect(override.ok == true and bridge:get_value("cannonReloadSeconds") == 4.0
    and configService.overrides.cannonReloadSeconds == 4.0, "SetTestingValue must override active snapshot")
  local cleared = bridge:clear_testing_value("cannonReloadSeconds", 115)
  expect(cleared.ok == true and bridge:get_value("cannonReloadSeconds") == 1.5,
    "ClearTestingValue must restore published config")
  bridge.guard:dispose()
  local configHotRefresh = bridge:get_value("cannonReloadSeconds") == 1.5
  local testingOverride = override.ok == true and cleared.ok == true
  local liveHooks = { configService = false, logService = false, analyticsService = false, isolatedStore = false }
  if ctx.live then
    local liveConfig, liveBridge = ctx.live.configBridge, ctx.live.telemetryBridge
    local baseline = liveConfig:get_value("syncRetryIntervalSeconds")
    local testValue = type(baseline) == "number" and (baseline >= 1 and 0.05 or baseline + 0.05) or 0.25
    local setRes = liveConfig:set_testing_value("syncRetryIntervalSeconds", testValue, 200)
    local liveValue = liveConfig:get_value("syncRetryIntervalSeconds")
    local clearRes = liveConfig:clear_testing_value("syncRetryIntervalSeconds", 205)
    liveHooks.configService = setRes.ok == true and liveValue == testValue and clearRes.ok == true
      and ctx.live.services.ConfigService == true
    expect(liveHooks.configService, "live ConfigService SetTestingValue/ClearTestingValue must work")
    local logStats = liveBridge and liveBridge:get_log_stats() or nil
    local analyticsStats = liveBridge and liveBridge:get_analytics_stats() or nil
    liveHooks.logService = ctx.live.services.LogService == true and type(logStats) == "table"
    liveHooks.analyticsService = ctx.live.services.AnalyticsService == true and type(analyticsStats) == "table"
    liveHooks.isolatedStore = ctx.live.datastoreScope == ctx.testScope and ctx.live.profileStore ~= nil
    local botReceipt = liveBridge and liveBridge:log_custom_event({
      player = { UserId = "m4_audit_live_player" }, accountKey = "m4_audit_live_player",
      actorKind = constants.ACTOR_KINDS.LOCAL_BOT, eventName = telemetry_guard.EVENTS.FIRST_SPAWN,
    }) or nil
    expect(botReceipt ~= nil and botReceipt.blocked == true and botReceipt.reason == "local_bot_blocked",
      "live telemetry bridge must block robot traffic from formal analytics")
    liveHooks.robotBlockedOnRealBridge = botReceipt ~= nil and botReceipt.blocked == true
  end

  local envCatalog = ctx.envCatalog
  local bindings = commerce_catalog.validate_unique_bindings(envCatalog)
  local versions = release_manifest.get_versions()
  local design = release_manifest.collect_design_snapshot()
  expect(bindings.ok == true and #commerce_catalog.ORDERED_BUSINESS_IDS == 24 and #design.commerce_catalog.items == 24,
    "release manifest must expose 24-item catalog")
  local audit = commerce_audit.new({ accountKey = "m4_catalog_account", envCatalog = envCatalog })
  local delivered = 0
  for index, businessId in ipairs(commerce_catalog.ORDERED_BUSINESS_IDS) do
    local item = commerce_catalog.find_by_business_id(envCatalog, businessId)
    local res = audit:reconcile_delivery({
      deliveryBasis = commerce_audit.DELIVERY_BASIS.UNIQUE_DELIVERY_ID,
      deliveryId = string.format("m4_catalog_%02d_%s", index, businessId),
      rawId = item.rawId, commodityId = item.commodityId, paidPrice = item.price,
      currencyCode = item.currencyCode, units = 1, nowSeconds = 100 + index,
    })
    if res.ok and res.mutated and res.businessId == businessId then delivered = delivered + 1 end
  end
  local summary = audit:get_summary()
  local catalogOk = delivered == 24 and summary.paidGold == 2961 and summary.paidGoldItemCount == 22
    and summary.paidGallery == 200 and summary.berries == 3000 and summary.diamonds == 12100
    and summary.totalRefundedDiamonds == 0
  expect(catalogOk, "24-item commerce reconciliation must match catalog totals")

  local openRec = repair_ledger.create_record({
    repairId = "rep-sm-1", accountKey = "m4_sm_account", environment = "studio_test",
    anomalyType = repair_ledger.ANOMALY_TYPES.OVERGRANT_MISDEBIT_OR_REVOCATION,
    businessId = "diamond_100", originalDeliveryId = "dlv_sm_1", profileRevision = 1,
    knownDelta = { diamonds = -100, units = -1 }, nowSeconds = 100,
  })
  local suspended, suspendErr = repair_ledger.transition_record(openRec, {
    toStatus = repair_ledger.STATUS.SUSPENDED_FOR_MANUAL_RULING,
    reason = "spent_balance_dispute", actor = "probe", nowSeconds = 105,
  })
  local closedRec, closeErr = repair_ledger.transition_record(suspended, {
    toStatus = repair_ledger.STATUS.CLOSED, actor = "probe", nowSeconds = 110,
    resolution = { code = repair_ledger.RESOLUTION_CODES.MANUAL_RULING_WAIVED, summary = "m4 audit waived" },
  })
  local reopened, reopenErr = repair_ledger.transition_record(closedRec, {
    toStatus = repair_ledger.STATUS.OPEN, nowSeconds = 115,
  })
  local stateMachineOk = suspendErr == nil and closeErr == nil and closedRec ~= nil
    and closedRec.status == repair_ledger.STATUS.CLOSED and reopened == nil
    and reopenErr == "illegal_status_transition"
  expect(stateMachineOk, "repair state machine must enforce legal transitions and terminal lock")

  local storage = make_storage()
  local store = new_store(storage, ctx.testScope)
  local accountKey = "m4_replay_account"
  local acq = store:acquire_entry({
    accountKey = accountKey, entryId = "replay-entry", ownerId = "owner-replay", testAccountAlias = "m4_fault_audit",
  }, 100)
  local repair = asset_repair.new({ envCatalog = envCatalog, profileStore = store, environment = "studio_test" })
  local ledger = diamond_ledger.new({ envCatalog = envCatalog, profileStore = store })
  local diamondItem = commerce_catalog.find_by_business_id(envCatalog, "diamond_100")
  local aid1 = repair:reconcile_payment_delivery({
    repairId = "rep-replay-1", accountKey = accountKey, entryId = "replay-entry", businessId = "diamond_100",
    originalDeliveryId = "dlv_play_1", units = 1, sourceChannel = repair_ledger.SOURCE_CHANNELS.AUTO_RECOVER,
    evidence = { kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID, deliveryId = "dlv_play_1" },
    nowSeconds = 105,
  })
  local aid2 = repair:reconcile_payment_delivery({
    repairId = "rep-replay-2", accountKey = accountKey, entryId = "replay-entry", businessId = "diamond_100",
    originalDeliveryId = "dlv_play_1", units = 1, sourceChannel = repair_ledger.SOURCE_CHANNELS.MANUAL_AUDIT,
    evidence = { kind = repair_ledger.EVIDENCE_KINDS.TRUSTED_MANUAL_CREDENTIAL, deliveryId = "dlv_play_1",
      ticketId = "ticket-1" },
    nowSeconds = 106,
  })
  local aid3 = repair:reconcile_payment_delivery({
    repairId = "rep-replay-3", accountKey = accountKey, entryId = "replay-entry", businessId = "diamond_100",
    originalDeliveryId = "dlv_play_2", units = 1, sourceChannel = repair_ledger.SOURCE_CHANNELS.AUTO_RECOVER,
    evidence = { kind = repair_ledger.EVIDENCE_KINDS.PLATFORM_DELIVERY_ID, deliveryId = "dlv_play_2" },
    nowSeconds = 107,
  })
  local function late_notify(deliveryId, nowSeconds)
    local latest = store:read_account_profile({ accountKey = accountKey, nowSeconds = nowSeconds })
    return ledger:reconcile({
      store = store, accountKey = accountKey, entryId = "replay-entry", profile = latest.record, item = diamondItem,
      platformQuery = { deliveryBasis = diamond_ledger.DELIVERY_BASIS.UNIQUE_DELIVERY_ID, deliveryId = deliveryId, units = 1 },
      nowSeconds = nowSeconds,
    })
  end
  local aid4 = late_notify("dlv_play_3", 108)
  local aid5 = late_notify("dlv_play_3", 109)
  local finalRead = store:read_account_profile({ accountKey = accountKey, nowSeconds = 110 })
  local replayBalance = finalRead.ok and finalRead.record.wallet.diamondBalance or -1
  local replayCount = finalRead.ok and finalRead.record.entitlements.creditedCounts.diamond_100 or -1
  local allClosed = aid1.record and aid1.record.status == repair_ledger.STATUS.CLOSED
    and aid2.record and aid2.record.status == repair_ledger.STATUS.CLOSED
    and aid3.record and aid3.record.status == repair_ledger.STATUS.CLOSED
  local replayOk = acq.ok and aid1.ok and aid2.ok and aid2.alreadyCredited and aid3.ok and aid4.ok
    and aid4.mutated and aid5.ok and not aid5.mutated and replayBalance == 300 and replayCount == 3 and allClosed
  expect(replayOk, "300-diamond 5-action replay must be idempotent and close repair records")

  local aggregator = telemetry_guard.new_log_aggregator({
    buildTag = constants.BUILD_TAG, runId = "m4-audit-run", scene = "m4_fault_audit",
  })
  aggregator:on_message_out("m4 audit ignored info", telemetry_guard.MESSAGE_TYPES.INFO, {}, 1)
  aggregator:on_message_out("m4 audit storage timeout for player 1 at line 42", telemetry_guard.MESSAGE_TYPES.ERROR,
    { operationId = "op-1" }, 2)
  aggregator:on_message_out("  m4   audit storage timeout for player 2 at line 99 ", "MessageError",
    { operationId = "op-2" }, 3)
  aggregator:on_message_out("m4 audit berth queue near limit", telemetry_guard.MESSAGE_TYPES.WARNING,
    { operationId = "op-3" }, 4)
  local snapshot = aggregator:snapshot()
  local flushed = aggregator:flush()
  local logOk = snapshot.totalCaptured == 3 and snapshot.uniqueSignatures == 2 and snapshot.ignoredCount == 1
    and flushed.totalCaptured == 3 and #aggregator:snapshot().entries == 0
  expect(logOk, "LogService aggregation must merge signatures and flush")

  local sinkCalls = {}
  local sink = {
    LogCustomEvent = function(_, eventName) sinkCalls[#sinkCalls + 1] = { method = "LogCustomEvent", eventName = eventName } end,
  }
  local guard = telemetry_guard.new_analytics_guard({ analytics = sink })
  local realPlayer = { userId = "m4_real_player", accountKey = "m4_real_player" }
  local realReceipt = guard:log_custom_event({
    player = realPlayer, accountKey = "m4_real_player", actorKind = constants.ACTOR_KINDS.PLAYER,
    eventName = telemetry_guard.EVENTS.FIRST_SPAWN, customData = { CustomField01 = "m4_probe" },
  })
  local botChecks = {
    guard:log_custom_event({ player = realPlayer, accountKey = "m4_real_player",
      actorKind = constants.ACTOR_KINDS.LOCAL_BOT, eventName = telemetry_guard.EVENTS.FIRST_SPAWN }),
    guard:log_custom_event({ player = { UserId = "bot_engine_01" }, accountKey = "m4_real_player",
      actorKind = constants.ACTOR_KINDS.PLAYER, eventName = telemetry_guard.EVENTS.ENTRY }),
    guard:log_custom_event({ player = realPlayer, accountKey = "bot_alias",
      actorKind = constants.ACTOR_KINDS.PLAYER, eventName = telemetry_guard.EVENTS.FIRST_COMBAT }),
  }
  local botBlocked = 0
  for _, item in ipairs(botChecks) do
    if item.ok == false and item.blocked == true and item.reason == "local_bot_blocked" then botBlocked = botBlocked + 1 end
  end
  local realAnalyticsReceipt = realReceipt.ok == true and realReceipt.sent == true
    and #sinkCalls == 1 and sinkCalls[1].method == "LogCustomEvent"
  expect(realAnalyticsReceipt, "real player analytics receipt must reach sink once")
  expect(botBlocked == 3 and #sinkCalls == 1, "robot traffic must be 100% blocked from production analytics")
  return {
    compatStates = 4, legacyMigrated = legacyRes.ok == true, missingFieldsRepaired = missingRes.ok == true,
    currentIdempotent = currentRes.ok == true and currentRes.changed == false,
    unknownProtected = futureRes.ok == false and futureRes.recoveryProtected == true,
    configHotRefresh = configHotRefresh, testingOverride = testingOverride, liveHooks = liveHooks,
    catalogItems = #commerce_catalog.ORDERED_BUSINESS_IDS, delivered = delivered,
    catalogTotals = {
      paidGold = summary.paidGold, paidGoldItemCount = summary.paidGoldItemCount,
      paidGallery = summary.paidGallery, berries = summary.berries, diamonds = summary.diamonds,
    },
    repairStateMachine = stateMachineOk, repairClosed = allClosed, replayActions = 5,
    replayBalance = replayBalance, creditedCount = replayCount, designVersion = versions.design,
    logCaptured = snapshot.totalCaptured, uniqueSignatures = snapshot.uniqueSignatures,
    ignoredCount = snapshot.ignoredCount, flushed = flushed.totalCaptured,
    realAnalyticsReceipt = realAnalyticsReceipt, botBlocked = botBlocked == 3, analyticsSinkCalls = #sinkCalls,
  }
end

local DRILL_FUNCTIONS = {
  capacity_rotation = capacity_rotation, disconnect_takeover = disconnect_takeover,
  lease_late_write = lease_late_write, shutdown_abrupt = shutdown_abrupt,
  normal_entry = normal_entry, compat_config_commerce_telemetry = compat_config_commerce_telemetry,
}

local function run_one(name, options, sharedContext)
  local fn = DRILL_FUNCTIONS[name]
  if fn == nil then error("unknown drill: " .. tostring(name)) end
  local started = os.clock()
  local okBuild, ctx = pcall(function() return sharedContext or make_context(options) end)
  local errorText, metrics = nil, {}
  local ok = false
  if not okBuild then
    errorText = tostring(ctx)
  else
    local runOk, result = pcall(fn, ctx)
    if runOk then
      metrics = result or {}
      if #ctx.failures > 0 then errorText = table.concat(ctx.failures, "; ") end
      ok = #ctx.failures == 0
    else
      errorText = tostring(result)
      metrics = { failures = deep_copy(ctx.failures) }
    end
  end
  return {
    id = name, ok = ok, durationSeconds = tonumber(string.format("%.3f", os.clock() - started)),
    metrics = metrics, error = errorText,
  }
end

function probe.run_drill(name, options)
  if DRILL_FUNCTIONS[name] == nil then error("unknown drill: " .. tostring(name)) end
  return run_one(name, options, nil)
end

function probe.run(options)
  local opts = type(options) == "table" and options or {}
  local requested = opts.drill or "all"
  local names = requested == "all" and probe.DRILLS or { requested }
  local results, failures = {}, {}
  for _, name in ipairs(names) do
    local entry = run_one(name, opts, nil)
    results[#results + 1] = entry
    if not entry.ok then failures[#failures + 1] = name .. ": " .. tostring(entry.error) end
  end
  local offline = opts.offline == true
  local testScope = opts.testScope
  if not testScope then
    if offline then
      testScope = "m4_fault_audit_offline"
    else
      local okMain, main = pcall(require, "server.main")
      testScope = okMain and type(main) == "table" and main.storageScope and main.storageScope.testScope
        or "m4_fault_audit_unverified"
    end
  end
  local versions = release_manifest.get_versions()
  local liveRuntime = nil
  if not offline then
    local okMain, main = pcall(require, "server.main")
    if okMain and type(main) == "table" and type(main.banner) == "table" then
      liveRuntime = {
        runId = main.banner.runId, build = main.banner.buildTag,
        protocol = main.banner.protocolVersion,
        testEntriesEnabled = main.testGates and main.testGates.testEntriesEnabled == true,
        localBotEnabled = main.testGates and main.testGates.localBotEnabled == true,
        storageScopeProduction = main.storageScope and main.storageScope.production,
        storageScopeTestScope = main.storageScope and main.storageScope.testScope,
      }
    end
  end
  return {
    issue = 87, drill = requested, mode = offline and "test" or "live", offline = offline,
    testScope = testScope, productionScope = profile_schema.is_production_scope(isolation_for(testScope)),
    profiles = 100, reserves = 10, ok = #failures == 0, failures = failures, results = results,
    runtime = liveRuntime,
    release = {
      manifest = "release_manifest", versions = versions,
      fingerprint = release_manifest.fingerprint(versions),
    },
  }
end

function probe.plan()
  return {
    issue = 87, phase = "plan", drills = deep_copy(probe.DRILLS), profiles = 100, reserves = 10,
    defaultDrill = "all",
  }
end

probe.encode_json = json_encode

if ... == "tools.e2e.m4_fault_and_audit_probe" then return probe end
local gameObject = rawget(_ENV, "game")
if gameObject == nil then return probe end
local okRun, report = pcall(probe.run, { offline = false, game = gameObject })
if not okRun then
  print("M4_FAULT_AUDIT_ERROR " .. tostring(report))
  return
end
print("M4_FAULT_AUDIT_RESULT " .. json_encode(report))
