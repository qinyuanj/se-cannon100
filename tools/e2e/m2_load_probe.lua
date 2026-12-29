local run = game:GetService("RunService")
assert(run:IsStudio() and run:IsServer(), "仅限 Studio 服务端")
local main = require("server.main")
local bridge = main.profileBridge
assert(bridge.isolation.testScope:match("^m1_contest_load%w+$"), "需要独立负载档")
if main.loadProbe then return main.loadProbe.read() end

local fleet = require("server.host.bot_fleet")
local runner = require("server.host.bot_runner")
local registry = require("server.rules.session_registry")
local combat = require("common.protocol.combat_protocol")
local aim = require("server.rules.auto_aim")
local selectTarget = aim.select_target
local battle = require("server.rules.battle")
local geometry = require("server.rules.combat_geometry")
local catalog = require("common.core.catalog")
local schema = require("server.rules.profile_schema")
local prefix = require("common.core.constants").SHIP_UNIT_NAME_PREFIX
local utils = require("server.host.host_utils")
local world = game:GetService("World")
local profile = game:GetService("ProfileService")
local runtime, store = main.runtime, main.profileStore
local reg = runtime.registry
local simulate, advance = runtime.hooks.onSimulationStep, battle.advance
local submit = runtime.submit_weapon_intent
local writes = assert(bridge.loadStats, "请重新部署负载临时入口")
local batch, started, firing, aiming, steady, stopped, failure
local motionMs, battleMs, steadyMs = {}, {}, {}
local hits, autoSalvos = {}, {}
local WINDOW_SECONDS = 3
local returnToBattle
local RETURN_DISTANCE = 40
local constants = require("common.core.constants")
local knownReasons = {
  leave_write_timeout = true, release_timeout = true, shutdown_timeout = true,
  killer_lease_changed = true, update_error_unknown = true, conflict_exhausted = true,
}
for _, reason in pairs(schema.CANCEL_REASON) do knownReasons[reason] = true end
local window, stopWrites
local guard, firingSample, aimQueue, completedAt, nextCleanupCheck
local finalSample, matchedPhase, read_sample
local VOLLEY_TIMEOUT, AIM_TIMEOUT, ACTIVE_SECONDS = 60, 90, 60
local RAMP_SECONDS = 3
local IMMEDIATE_AIM_FLEET_LIMIT = 8
local rampStart
local aimRetries = {}
local windows = {}
local frameBounds = {}
local stats = {
  respawns = 0, redepartures = 0,
  steadySeconds = 0, idleSeconds = 0, steadyWrites = 0, steadyReturned = 0,
  targetShips = 0, windowShots = 0,
  cannon = 0, torpedo = 0, autoCannon = 0, autoTorpedo = 0, hits = 0, volleyHits = 0, autoHits = 0, enabled = 0,
}
local probe = {}

local function now() return world:GetServerTime() end

local logBounds
local function boundary_time()
  local at = now()
  if logBounds then print(string.format("M2_BOUND %.17g", at)) end
  return at
end

-- windows 的毫秒舍入会累积漂移，保留双端可直接比较的世界时刻。
local function record_bounds(phase, first, last)
  if last > first then
    frameBounds[#frameBounds + 1] = string.format("%s:%.17g:%.17g", phase, first, last)
  end
end

local function p95(samples)
  if #samples == 0 then return 0 end
  table.sort(samples)
  return samples[math.ceil(#samples * 0.95)]
end

local function fleet_counts()
  local alive, full, player = 0, 0, nil
  for _, session in ipairs(registry.list_active_sessions(reg)) do
    if session.shipPosition and session.combat and not combat.is_sunk(session.combat) then
      alive = alive + 1
      if session.actorKind == constants.ACTOR_KINDS.PLAYER then player = session.shipPosition end
      if session.combat.hullTier == 7 then full = full + 1 end
    end
  end
  return alive, full, player
end

local function begin_window(at)
  window = {
    start = at, writes = writes.writes, returned = writes.returned,
    shots = stats.autoCannon + stats.autoTorpedo, targets = {}, samples = {},
  }
end

local function observe_target(state, session, ...)
  local target, result, deadline = selectTarget(state, session, ...)
  if window and target then window.targets[session.voyageId] = true end
  return target, result, deadline
end

local function finish_window(at)
  local seconds = at - window.start
  local alive = fleet_counts()
  local targets = 0
  for _ in pairs(window.targets) do targets = targets + 1 end
  local shots = stats.autoCannon + stats.autoTorpedo - window.shots
  stats.targetShips, stats.windowShots = targets, shots
  local active = alive >= 2 and targets > 0 and shots > 0
  if active then
    record_bounds("autoAim", window.start, at)
    stats.steadySeconds = stats.steadySeconds + seconds
    stats.steadyWrites = stats.steadyWrites + writes.writes - window.writes
    stats.steadyReturned = stats.steadyReturned + writes.returned - window.returned
    for _, ms in ipairs(window.samples) do steadyMs[#steadyMs + 1] = ms end
  else
    stats.idleSeconds = stats.idleSeconds + seconds
  end
  windows[#windows + 1] = string.format("%.3f:%d:%d:%d:%s", seconds, alive, targets, shots, active and "on" or "off")
  print("M2_LOAD WINDOW " .. windows[#windows] .. " steady=" .. stats.steadySeconds
    .. " cannon=" .. stats.autoCannon .. " torpedo=" .. stats.autoTorpedo .. " hits=" .. stats.autoHits
    .. " writes=" .. stats.steadyWrites .. " returned=" .. stats.steadyReturned)
  begin_window(at)
end

local function resume_battle(boat, index, at)
  local session = reg.sessionsByAccount[boat.key]
  local death = session.combat.death
  if death then
    if boat.deathId == death.id then return end
    local request = assert(combat.build_ship_action(session.entryId, session.voyageId, death.id .. ":load", {
      action = "revive", route = "revive_safe", deathId = death.id,
    }, session.connectionEpoch))
    local result = runtime:submit_weapon_intent(session, request, at)
    assert(result.action == "pending" or result.message and result.message.accepted, result.reason or "revive_failed")
    boat.deathId = death.id
    return
  end
  local position = session.shipPosition
  if boat.deathId and position then
    boat.deathId, boat.refresh = nil, at
    stats.respawns = stats.respawns + 1
    local harbor = geometry.harbor_at(reg.scene or reg.harbor, position) or reg.harbor
    boat.harbor = harbor
    local east = position.x > harbor.center.x
    local north = position.z > harbor.center.z or position.z == harbor.center.z and index % 2 == 0
    local gate = harbor.gates[east and (north and 2 or 3) or (north and 1 or 4)]
    boat.gate = { x = (gate.a.x + gate.b.x) / 2, z = (gate.a.z + gate.b.z) / 2 }
  end
  if not boat.gate or at < boat.refresh then return end
  local harbor = boat.harbor or reg.harbor
  local center = harbor.center
  local dx, dz = boat.gate.x - position.x, boat.gate.z - position.z
  if not geometry.in_harbor(harbor, position) then
    dx, dz = position.x - center.x, position.z - center.z
    if dx * dx + dz * dz >= RETURN_DISTANCE ^ 2 then
      assert(batch.runner:submit_stop(boat.key).accepted)
      boat.gate, boat.harbor = nil, nil
      stats.redepartures = stats.redepartures + 1
      return
    end
  end
  local distance = math.sqrt(dx * dx + dz * dz)
  if distance < 1 then dx, dz, distance = 0, boat.gate.z, math.abs(boat.gate.z) end
  local result = batch.runner:submit_turn(boat.key, dx / distance, dz / distance, 1)
  assert(result.accepted, result.reason)
  boat.refresh = at + constants.CONTROL_INPUT_KEEPALIVE_SECONDS
end

local function measured_step(instance, dt)
  if window and now() - window.start >= WINDOW_SECONDS then finish_window(boundary_time()) end
  profile:ProfileBegin("M2.sailing")
  if batch.phase == "sailing" and not failure then
    local ok, reason = pcall(batch.step, batch, now())
    if not ok then failure = tostring(reason) end
  elseif returnToBattle and not failure then
    local at = now()
    for index, boat in ipairs(batch.boats) do
      local ok, reason = pcall(resume_battle, boat, index, at)
      if not ok then failure = tostring(reason) break end
    end
  end
  simulate(instance, dt)
  local ms = profile:ProfileEnd()
  if not firing then motionMs[#motionMs + 1] = ms end
end

local function measured_battle(...)
  profile:ProfileBegin("M2.battle")
  local frame = advance(...)
  local ms = profile:ProfileEnd()
  if firing then
    battleMs[#battleMs + 1] = ms
    if window then window.samples[#window.samples + 1] = ms end
    for _, impact in ipairs(frame.impacts) do
      local phase = autoSalvos[impact.shot.salvo.id] and "autoHits" or "volleyHits"
      stats[phase] = stats[phase] + #impact.victims
      stats.hits = stats.hits + #impact.victims
      for _, victim in ipairs(impact.victims) do
        local key = string.format("%s:%d:%s:%.6f", impact.shot.salvo.id, impact.index, victim.targetVoyageId, victim.hp)
        hits[key] = phase
      end
    end
  end
  return frame
end

local function observe_fire(instance, sender, intent, at, options)
  local result = submit(instance, sender, intent, at, options)
  local salvo = result.action == "receipt" and result.message and result.message.salvo
  if salvo and intent.operationId:find(":auto_aim:", 1, true) then
    autoSalvos[salvo.id] = true
    local key = salvo.weapon == "cannon" and "autoCannon" or "autoTorpedo"
    stats[key] = stats[key] + #salvo.inFlight
  end
  return result
end

local function in_flight()
  local count = 0
  for _, object in pairs(runtime.areaState.objects) do
    if object.kind == "salvo" then count = count + #object.inFlight end
  end
  return count
end

function probe.start(size, recordBoundaries)
  assert(not batch and not stopped, "负载已启动")
  local bots = runner.new(main, { testEnabled = true, logRosterOnChange = false })
  local reason
  batch, reason = fleet.start(bots, size)
  if not batch then
    bots:stop()
    error(reason)
  end
  logBounds = recordBoundaries
  started = boundary_time()
  -- 首批满阶模型冷加载可阻塞心跳超过 1 秒。先让起始帧走完，整段阻塞计入航行窗。
  runtime.hooks.onSimulationStep = function(instance, dt)
    runtime.hooks.onSimulationStep = measured_step
    simulate(instance, dt)
  end
  battle.advance = measured_battle
  runtime.submit_weapon_intent = observe_fire
  aim.select_target = observe_target
  print("M2_LOAD BEGIN run=" .. runtime.banner.runId .. " size=" .. size)
  return probe.read()
end

local function aim_deadline()
  return aiming + (stats.aimWaitSeconds or 0) + AIM_TIMEOUT
end

local function enable_aim(session)
  local params = {
    accountKey = session.accountKey, entryId = session.entryId, businessId = catalog.BUSINESS_IDS.AUTO_AIM,
    platformQuery = { ok = true, hasCommodity = true, count = 1, isSimulated = true },
    trigger = "M2Load",
  }
  bridge:enqueue_write(runtime, params, function(_, request, at)
    if stopped or at >= aim_deadline() then return { ok = false, reason = "aim_timeout" } end
    request.nowSeconds = at
    return main.entitlementLedger:reconcile_business_item(request)
  end, function(result, valid)
    if stopped or failure then return end
    local data = result.sessionProfileData or (result.profile and schema.to_session_profile_data(result.profile))
    if not valid or not result.ok or not data or not data.entitlements.autoAimEnabled then
      local reason = result.reason or result.error or "aim_failed"
      if valid and (result.retryable or reason == schema.CANCEL_REASON.LEASE_RENEW_FAILED) then
        local at = now() + math.max(constants.SYNC_RETRY_INTERVAL_SECONDS, result.retryAfterSeconds or 0)
        if at < aim_deadline() then
          aimRetries[session.accountKey] = { session = session, at = at }
          return
        end
        reason = "aim_timeout"
      end
      failure = reason
      return
    end
    registry.update_progress_and_entitlements(reg, session.accountKey, data.confirmedProgress, data.entitlements)
    runtime:send_snapshot(session.accountKey)
    stats.enabled = stats.enabled + 1
    if stats.enabled == batch.size then
      steady = boundary_time()
      bridge.setLoadReadPhase("steady")
      stats.rampSeconds = steady - aiming
      print("M2_LOAD STEADY enabled=" .. stats.enabled .. " ramp=" .. stats.rampSeconds)
      begin_window(steady)
    end
  end)
end

local function advance_aim(at)
  local dueRetries = {}
  for key, retry in pairs(aimRetries) do
    if retry.at <= at then dueRetries[#dueRetries + 1] = key end
  end
  table.sort(dueRetries)
  for _, key in ipairs(dueRetries) do
    local retry = aimRetries[key]
    aimRetries[key] = nil
    enable_aim(retry.session)
  end
  if not aimQueue then return end
  if at < rampStart then return end
  if stats.requested == 0 then rampStart = at end
  local due = math.min(#aimQueue, 1 + math.floor((at - rampStart) * #aimQueue / RAMP_SECONDS))
  while stats.requested < due do
    stats.requested = stats.requested + 1
    enable_aim(aimQueue[stats.requested])
  end
  if stats.requested == #aimQueue then aimQueue = nil end
end

function probe.aim(redeploy)
  assert(firing and not aiming and not stopped and not failure)
  aiming = boundary_time()
  record_bounds("volley", firing, aiming)
  returnToBattle = redeploy
  stats.volleySteps, stats.volleyP95 = #battleMs, p95(battleMs)
  stats.volleyMax = battleMs[#battleMs] or 0
  print("M2_LOAD AIM volleyHits=" .. stats.volleyHits .. " inFlight=" .. in_flight())
  local sessions = registry.list_active_sessions(reg)
  if batch.size > IMMEDIATE_AIM_FLEET_LIMIT then
    aimQueue, stats.requested = sessions, 0
    rampStart = aiming
    -- #94 首艘解锁后就会交火。先为整队选定有足够余额的起始窗，避免击沉结算挤占尾批解锁。
    local quota = store.governor:snapshot(aiming).quota
    if quota then
      local reads = (quota.readLimit or math.huge) - quota.readsUsed
      local writesLeft = (quota.writeLimit or math.huge) - quota.writesUsed
      if math.min(reads, writesLeft) - quota.reserved < #sessions then
        rampStart = (quota.windowId + 1) * quota.windowSeconds
      end
      stats.aimWaitSeconds = rampStart - aiming
    end
    advance_aim(aiming)
  else
    for _, session in ipairs(sessions) do enable_aim(session) end
  end
  return probe.read()
end

local function with_match(line)
  return line .. " matched=" .. tostring(matchedPhase ~= nil)
    .. " volleyMatched=" .. tostring(matchedPhase == "volleyHits")
    .. " autoMatched=" .. tostring(matchedPhase == "autoHits")
end

function probe.firing()
  return firingSample and with_match(firingSample) or probe.read()
end

local function supervise()
  local at = now()
  if stopped then
    if nextCleanupCheck and at < nextCleanupCheck then return end
    nextCleanupCheck = at + 0.5
    if at - stopped >= 90 or probe.read():find("cleaned=true", 1, true) then
      guard:Disconnect()
    end
    return
  end
  if not completedAt and stats.steadySeconds >= ACTIVE_SECONDS then completedAt = at end
  local reason
  if failure then reason = "failed"
  elseif completedAt and at - completedAt >= 1 then reason = "complete"
  elseif not aiming and at - firing >= VOLLEY_TIMEOUT then reason = "volley_timeout"
  elseif aiming and at >= aim_deadline() then reason = "aim_timeout"
  end
  if reason then
    stats.stopReason = reason
    firingSample = read_sample()
    print("M2_LOAD STOP " .. probe.firing())
    probe.stop()
  else
    advance_aim(at)
  end
end

function probe.fire(deferAim)
  assert(batch and batch.phase == "formed" and not failure)
  batch.runner:log_roster()
  firing = boundary_time()
  record_bounds("sailing", started, firing)
  profile:ProfileBegin("M2.volley")
  local ok, totals = pcall(batch.fire, batch, firing)
  stats.fireMs = profile:ProfileEnd()
  if not ok then error(totals) end
  for key, value in pairs(totals) do stats[key] = value end
  stats.peakInFlight = in_flight()
  print("M2_LOAD VOLLEY cannon=" .. stats.cannon .. " torpedo=" .. stats.torpedo
    .. " inFlight=" .. stats.peakInFlight .. " fireMs=" .. stats.fireMs)
  guard = run.Heartbeat:Connect(supervise)
  if not deferAim then return probe.aim() end
  return probe.read()
end

function probe.stop()
  if batch and not stopped then
    stopped, stopWrites = now(), writes.writes
    bridge.setLoadReadPhase("cleanup")
    aimQueue, aimRetries = nil, {}
    if guard and not firingSample then guard:Disconnect() end
    aim.select_target = selectTarget
    runtime.hooks.onSimulationStep, battle.advance = simulate, advance
    runtime.submit_weapon_intent = submit
    batch:stop()
  end
  return probe.read()
end

local function summarize_reasons(items)
  if #items == 0 then return "none" end
  local counts, fields = {}, {}
  for _, item in ipairs(items) do
    local reason = knownReasons[item.reason] and item.reason or "other"
    counts[reason] = (counts[reason] or 0) + 1
  end
  for reason, count in pairs(counts) do fields[#fields + 1] = reason .. ":" .. count end
  table.sort(fields)
  return table.concat(fields, ",")
end

function read_sample()
  local at = stopped or now()
  local ships, outside, units = main.shipBody:list_ship_poses(), 0, 0
  for _, ship in ipairs(ships) do
    if not geometry.in_harbor(reg.scene or reg.harbor, ship.position) then outside = outside + 1 end
  end
  for _, unit in ipairs(world:GetDescendants()) do
    if type(unit.Name) == "string" and unit.Name:sub(1, #prefix) == prefix then units = units + 1 end
  end
  local alive, fullShips, player = fleet_counts()
  local occupied = registry.get_occupied_capacity(reg)
  local botLeases, listeners = 0, 0
  if stopped then
    for _, boat in ipairs(batch.boats) do
      if store:get_active_lease(boat.key) then botLeases = botLeases + 1 end
    end
  end
  for _ in pairs(bridge.saveCompletionListeners) do listeners = listeners + 1 end
  local inFlight = in_flight()
  local unresolved = store:list_unresolved_saves()
  local pendingAcquires = store:pending_acquire_count()
  local pendingSaves = #store:list_pending_save_tasks()
  local cleaned = stopped and batch:cleared() and occupied == 1 and #ships <= 1 and units == #ships
    and botLeases == 0 and listeners == 0 and writes.writing == 0 and inFlight == 0
    and pendingSaves == 0 and pendingAcquires == 0
    and #unresolved == 0 and not next(runtime.areaState.shotsBySalvo)
  local fields = {
    "M2_LOAD", "run=" .. runtime.banner.runId, "phase=" .. (batch and batch.phase or "idle"),
    "error=" .. tostring(failure or "none"):gsub("%s+", "_"),
    "clients=" .. #utils.iter_players_sorted(game:GetService("Players")),
    "occupied=" .. occupied, "capacity=" .. registry.get_total_capacity(reg),
    "ships=" .. #ships, "units=" .. units, "outside=" .. outside, "fullShips=" .. fullShips,
    "playerX=" .. (player and player.x or "none"), "playerZ=" .. (player and player.z or "none"),
    "persistent=" .. tostring(store.persistent), "cleaned=" .. tostring(cleaned == true),
    "pending=" .. pendingSaves, "pendingAcquires=" .. pendingAcquires, "unresolved=" .. #unresolved,
    "unresolvedReasons=" .. summarize_reasons(unresolved),
    "elapsed=" .. (started and at - started or 0), "combat=" .. (firing and at - firing or 0),
    "botLeases=" .. (stopped and botLeases or "unsampled"), "listeners=" .. listeners, "inFlight=" .. inFlight,
    "sailing=" .. (started and (firing or at) - started or 0),
    "firedAt=" .. (firing or 0), "volleySeconds=" .. (firing and (aiming or at) - firing or 0),
    "alive=" .. alive, "aimSeconds=" .. (steady and at - steady or 0),
    "windows=" .. (#windows > 0 and table.concat(windows, ",") or "none"),
    "frameBounds=" .. (#frameBounds > 0 and table.concat(frameBounds, ",") or "none"),
    "cleanupSeconds=" .. (stopped and now() - stopped or 0),
    "cleanupWrites=" .. (stopped and writes.writes - stopWrites or 0),
  }
  for name, samples in pairs({ motion = motionMs, battle = battleMs, steady = steadyMs }) do
    stats[name .. "Steps"] = #samples
    stats[name .. "P95"] = p95(samples)
    stats[name .. "Max"] = samples[#samples] or 0
  end
  for key, value in pairs(writes) do fields[#fields + 1] = key .. "=" .. value end
  for key, value in pairs(stats) do fields[#fields + 1] = key .. "=" .. value end
  local line = table.concat(fields, " ")
  if cleaned then
    finalSample = line
    print("M2_LOAD RESULT " .. with_match(line))
    batch, autoSalvos = nil, nil
  end
  return line
end

function probe.read(clientHit)
  if clientHit then
    matchedPhase = hits[clientHit]
  end
  return with_match(finalSample or read_sample())
end

function probe.readStats()
  local record = bridge.readLoadStats()
  local function json_string(value)
    local escaped = value:gsub('[%z\1-\31\127\\"]', function(char)
      if char == "\\" or char == '"' then return string.format("%q", char):sub(2, -2) end
      return string.format("\\u%04x", char:byte())
    end)
    return '"' .. escaped .. '"'
  end
  local function json_object(value)
    local fields = {}
    for key, item in pairs(value) do
      local kind = type(item)
      local encoded = kind == "table" and json_object(item) or kind == "string" and json_string(item) or tostring(item)
      fields[#fields + 1] = json_string(key) .. ":" .. encoded
    end
    table.sort(fields)
    return "{" .. table.concat(fields, ",") .. "}"
  end
  return json_object(record)
end

main.loadProbe = probe
return probe.read()
