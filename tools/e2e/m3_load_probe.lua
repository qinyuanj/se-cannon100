-- M3 完整五岛四港五场景负载探针（仅 Studio 服务端注入，经独立隔离档运行）。
-- 场景：scatter 分散航行 / gather 同港聚集 / volley 港外同刻齐射 / autoaim 持续自瞄 / reentry 反复进出。
-- 只经正式接口：runner:spawn_bot / submit_turn / submit_stop / destroy_bot / reenter_bot、
-- runtime:submit_weapon_intent 与自瞄权益账本；实测值不回填理论值。
local run = game:GetService("RunService")
assert(run:IsStudio() and run:IsServer(), "仅限 Studio 服务端")
local main = require("server.main")
local bridge = main.profileBridge
assert(bridge.isolation.testScope:match("^m1_contest_load%w+$"), "需要独立负载档")
if main.m3LoadProbe then return main.m3LoadProbe.read() end

local runnerLib = require("server.host.bot_runner")
local localBot = require("server.rules.local_bot")
local registry = require("server.rules.session_registry")
local combat = require("common.protocol.combat_protocol")
local aim = require("server.rules.auto_aim")
local selectTarget = aim.select_target
local battle = require("server.rules.battle")
local fleetGeometry = require("server.rules.combat_geometry")
local seaMap = require("common.domain.sea_map")
local catalog = require("common.core.catalog")
local schema = require("server.rules.profile_schema")
local constants = require("common.core.constants")
local utils = require("server.host.host_utils")
local prefix = constants.SHIP_UNIT_NAME_PREFIX
local world = game:GetService("World")
local playersService = game:GetService("Players")
local profile = game:GetService("ProfileService")
local runtime, store = main.runtime, main.profileStore
local reg = runtime.registry
local simulate, advance = runtime.hooks.onSimulationStep, battle.advance
local submitIntent = runtime.submit_weapon_intent
local writes = assert(bridge.loadStats, "请重新部署负载临时入口")

local SCENARIO = { scatter = true, gather = true, volley = true, autoaim = true, reentry = true }
local SIZES = { [8] = true, [32] = true, [64] = true, [100] = true }
local OBSERVE_SECONDS = 60
local AIM_TIMEOUT = 120
local RAMP_SECONDS = 3
local IMMEDIATE_AIM_FLEET_LIMIT = 8
local FIRST_CHOICE_TIMEOUT_SECONDS = 30
local BRAKING_METERS = constants.SHIP_BASE_SPEED * constants.SHIP_MAX_STEP_SECONDS
local KEEPALIVE = constants.CONTROL_INPUT_KEEPALIVE_SECONDS
local WAYPOINT_TOLERANCE, FINAL_TOLERANCE = 4.0, 1.0
local EXIT_METERS = 18
local SPAWN_PER_TICK = 6
-- 同时占泊位的机器人上限：满阶船体在四港实测共可停约 84 艘，留出分配余量避免恢复期分配失败。
local SPAWN_WINDOW = 12
-- 集结区：中央岛以北、北港以南的开阔水域，4 排乘 25 列，每舰独占一条纵向航道。
local LANE_SPACING = 5.5
local LANE_BASE_X = -272.25
local LANE_START_Z = 40
local LANE_ROW_Z = { 66, 74, 82, 90 }
local SOUTH_SPLIT_X = 40
local LANE_PREFERRED_X = { harbor_west = -206.25, harbor_north = -68.75, harbor_south = 68.75, harbor_east = 206.25 }
-- 分散航行：四港外缘各 50 条等距航道，沿各自外海短距往返。
-- 横向与纵向都距海界至少 22 米，避免全速折返越界触礁。
local SCATTER_SLOTS = 50
local SCATTER_HALF = 215
local SCATTER_TARGET = 232
local SCATTER_BACK = 222
local SCATTER_FRONT = 240
local SCATTER_SPACING = (SCATTER_HALF * 2) / (SCATTER_SLOTS - 1)
local REENTRY_RADIUS = 55
local REENTRY_ROW_DEPTH = 10
local REENTRY_HALF = 220
local REENTRY_ROW_SLOTS = 50
local REENTRY_SPACING = (REENTRY_HALF * 2) / (REENTRY_ROW_SLOTS - 1)
local HOLD_SECONDS = 1.5
local DESTROY_TIMEOUT = 15
local MAX_CYCLES_PER_SECOND = 6

local scene = seaMap.get_scene()
local sea = scene.sea
local mapX, mapZ = (sea.minX + sea.maxX) / 2, (sea.minZ + sea.maxZ) / 2
local HARBOR_OUTWARD = {
  harbor_north = { x = 0, z = 1 },
  harbor_south = { x = 0, z = -1 },
  harbor_west = { x = -1, z = 0 },
  harbor_east = { x = 1, z = 0 },
}

local harborInfo = {}
for _, harbor in ipairs(scene.harbors) do
  local info = { harbor = harbor, inner = {}, outer = {} }
  for _, gate in ipairs(harbor.gates) do
    local gx, gz = (gate.a.x + gate.b.x) / 2, (gate.a.z + gate.b.z) / 2
    local dx, dz = gx - harbor.center.x, gz - harbor.center.z
    local len = math.sqrt(dx * dx + dz * dz)
    local item = { x = gx, z = gz, ox = dx / len, oz = dz / len }
    item.inner = dx * (mapX - harbor.center.x) + dz * (mapZ - harbor.center.z) > 0
    local list = item.inner and info.inner or info.outer
    list[#list + 1] = item
  end
  harborInfo[harbor.id] = info
end

local batch, started, readyAt, windowStart, windowEnd, stopped, failure
local laneUsed, harborScatterCount
local aimStartedAt, aimDeadline, aimQueue, aimRetries, rampStart
local destroyTokens, destroyRefillAt
local stepMs, battleMs, winStepMs, winBattleMs = {}, {}, {}, {}
local frameBounds = {}
local autoSalvos, windowTargets = {}, {}
local knownReasons = {
  leave_write_timeout = true, release_timeout = true, shutdown_timeout = true,
  killer_lease_changed = true, update_error_unknown = true, conflict_exhausted = true,
}
for _, reason in pairs(schema.CANCEL_REASON) do knownReasons[reason] = true end
local stats = {
  cannon = 0, torpedo = 0, volleyCannon = 0, volleyTorpedo = 0, autoCannon = 0, autoTorpedo = 0,
  hits = 0, volleyHits = 0, autoHits = 0, respawns = 0, redepartures = 0, reviveRequests = 0,
  reentries = 0, enabled = 0, requested = 0, targetShips = 0, windowShots = 0,
}
local probe = {}
local finalSample

local function now()
  return world:GetServerTime()
end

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

local function harbor_of(position)
  local harbor = fleetGeometry.harbor_at(scene, position)
  return harbor and harborInfo[harbor.id]
end

local function pick_gate(info, listName, axis, wantPositive)
  for _, gate in ipairs(info[listName]) do
    local value = axis == "x" and gate.x or gate.z
    local centerValue = axis == "x" and info.harbor.center.x or info.harbor.center.z
    if (value > centerValue) == wantPositive then return gate end
  end
  error("gate_missing:" .. tostring(info.harbor.id) .. ":" .. listName .. ":" .. axis)
end

local function gate_exit(gate)
  return { x = gate.x + gate.ox * EXIT_METERS, z = gate.z + gate.oz * EXIT_METERS }
end

local function lane_target(lane)
  local row = (lane % #LANE_ROW_Z) + 1
  return { x = LANE_BASE_X + lane * LANE_SPACING, z = LANE_ROW_Z[row] }
end

local function lane_for(boat, origin)
  if boat.lane then return boat.lane end
  local preferred = assert(LANE_PREFERRED_X[origin.harbor.id], "lane_preference_missing:" .. tostring(origin.harbor.id))
  local bestLane, bestDistance
  for lane = 0, 99 do
    if not laneUsed[lane] then
      local distance = math.abs(LANE_BASE_X + lane * LANE_SPACING - preferred)
      if not bestDistance or distance < bestDistance then
        bestLane, bestDistance = lane, distance
      end
    end
  end
  assert(bestLane, "staging_lanes_exhausted")
  laneUsed[bestLane] = true
  boat.lane = bestLane
  return boat.lane
end

-- 每舰独占一条纵向航道，避免多港船流在枢纽点同时减速碰撞。
local function staging_lane_route(origin, lane)
  local key = origin.harbor.id
  local target = lane_target(lane)
  local gate
  if key == "harbor_north" then
    gate = pick_gate(origin, "inner", "x", target.x >= 0)
  elseif key == "harbor_south" then
    gate = pick_gate(origin, "inner", "x", target.x >= SOUTH_SPLIT_X)
  elseif key == "harbor_west" or key == "harbor_east" then
    -- 统一走港北侧内门：出门后航线全程位于港界以北，不会折返穿回本港岩岸。
    gate = pick_gate(origin, "inner", "z", true)
  else
    error("staging_origin_unknown:" .. tostring(key))
  end
  local exit = gate_exit(gate)
  local routes = { { x = gate.x, z = gate.z }, exit }
  if key == "harbor_south" then
    if target.x < SOUTH_SPLIT_X then
      routes[#routes + 1] = { x = -40, z = -60 }
      routes[#routes + 1] = { x = -40, z = 34 }
      routes[#routes + 1] = { x = target.x, z = 34 }
    else
      routes[#routes + 1] = { x = 40, z = -60 }
      routes[#routes + 1] = { x = 40, z = 46 }
      routes[#routes + 1] = { x = target.x, z = 46 }
    end
  else
    routes[#routes + 1] = { x = target.x, z = LANE_START_Z }
  end
  routes[#routes + 1] = target
  return routes
end

local function scatter_slot_for(boat, origin)
  local key = origin.harbor.id
  if boat.scatterKey == key then return boat.scatterSlot end
  local used = harborScatterCount[key] or 0
  assert(used < SCATTER_SLOTS, "scatter_slots_exhausted:" .. tostring(key))
  harborScatterCount[key] = used + 1
  boat.scatterKey, boat.scatterSlot = key, used
  return used
end

local function scatter_geometry(key, slot)
  local t = -SCATTER_HALF + slot * SCATTER_SPACING
  if key == "harbor_north" then
    return { x = t, z = SCATTER_TARGET }, { { x = t, z = SCATTER_BACK }, { x = t, z = SCATTER_FRONT } }
  elseif key == "harbor_south" then
    return { x = t, z = -SCATTER_TARGET }, { { x = t, z = -SCATTER_BACK }, { x = t, z = -SCATTER_FRONT } }
  elseif key == "harbor_west" then
    return { x = -SCATTER_TARGET, z = t }, { { x = -SCATTER_BACK, z = t }, { x = -SCATTER_FRONT, z = t } }
  end
  return { x = SCATTER_TARGET, z = t }, { { x = SCATTER_BACK, z = t }, { x = SCATTER_FRONT, z = t } }
end

local function scatter_route(origin, target, patrol)
  local info = origin
  local key = info.harbor.id
  local gate
  if key == "harbor_north" or key == "harbor_south" then
    gate = pick_gate(info, "outer", "x", target.x >= 0)
  else
    gate = pick_gate(info, "outer", "z", target.z >= 0)
  end
  return { { x = gate.x, z = gate.z }, gate_exit(gate), target }, patrol
end

local function outer_hold_route(info, index)
  local key = info.harbor.id
  local direction = assert(HARBOR_OUTWARD[key], "outward_missing:" .. tostring(key))
  local tangentX, tangentZ = direction.z, -direction.x
  local slot = (index - 1) % (REENTRY_ROW_SLOTS * 2)
  local row = math.floor(slot / REENTRY_ROW_SLOTS)
  local lateral = -REENTRY_HALF + (slot % REENTRY_ROW_SLOTS) * REENTRY_SPACING
  local radius = REENTRY_RADIUS + row * REENTRY_ROW_DEPTH
  local target = {
    x = info.harbor.center.x + direction.x * radius + tangentX * lateral,
    z = info.harbor.center.z + direction.z * radius + tangentZ * lateral,
  }
  -- 按目标所在侧选外门：斜向出港后再折向同侧海域，避免贴着港岛岩岸横切。
  local gate
  if key == "harbor_north" or key == "harbor_south" then
    gate = pick_gate(info, "outer", "x", target.x >= info.harbor.center.x)
  else
    gate = pick_gate(info, "outer", "z", target.z >= info.harbor.center.z)
  end
  return {
    { x = gate.x, z = gate.z },
    gate_exit(gate),
    target,
  }
end

local function in_flight()
  local count = 0
  for _, object in pairs(runtime.areaState.objects) do
    if object.kind == "salvo" then count = count + #object.inFlight end
  end
  return count
end

local function fleet_counts()
  local alive, full, outside, player = 0, 0, 0, nil
  for _, session in ipairs(registry.list_active_sessions(reg)) do
    if session.shipPosition and session.combat and not combat.is_sunk(session.combat) then
      alive = alive + 1
      if session.actorKind == constants.ACTOR_KINDS.PLAYER then player = session.shipPosition end
      if session.combat.hullTier == 7 then full = full + 1 end
      if not fleetGeometry.in_harbor(scene, session.shipPosition) then outside = outside + 1 end
    end
  end
  return alive, full, outside, player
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

local function finish_window(at)
  windowEnd = at
  stats.windowSeconds = at - windowStart
  stats.windowShots = stats.cannon + stats.torpedo - (stats.shotsAtWindow or 0)
  local targets = 0
  for _ in pairs(windowTargets) do targets = targets + 1 end
  stats.targetShips = targets
  if batch.scenario == "volley" then
    record_bounds("sailing", started, windowStart)
    record_bounds("volley", windowStart, at)
  elseif batch.scenario == "autoaim" then
    record_bounds("sailing", started, batch.volleyAt)
    record_bounds("volley", batch.volleyAt, windowStart)
    record_bounds("autoAim", windowStart, at)
  else
    record_bounds("sailing", started, windowStart)
    record_bounds("observe", windowStart, at)
  end
  batch.phase = "observed"
  print(string.format("M3_LOAD OBSERVED scenario=%s size=%d window=%.3f", batch.scenario, batch.size, stats.windowSeconds))
end

local function observe_target(state, session, ...)
  local target, result, deadline = selectTarget(state, session, ...)
  if windowStart and not windowEnd and target then windowTargets[session.voyageId] = true end
  return target, result, deadline
end

local function observe_fire(instance, sender, intent, at, options)
  local result = submitIntent(instance, sender, intent, at, options)
  local salvo = result.action == "receipt" and result.message and result.message.salvo
  if salvo then
    local count = #salvo.inFlight
    if salvo.weapon == "cannon" then
      stats.cannon = stats.cannon + count
    else
      stats.torpedo = stats.torpedo + count
    end
    if intent.operationId:find(":auto_aim:", 1, true) then
      autoSalvos[salvo.id] = true
      if salvo.weapon == "cannon" then
        stats.autoCannon = stats.autoCannon + count
      else
        stats.autoTorpedo = stats.autoTorpedo + count
      end
    end
  end
  return result
end

local function measured_battle(...)
  profile:ProfileBegin("M3.battle")
  local frame = advance(...)
  local ms = profile:ProfileEnd()
  battleMs[#battleMs + 1] = ms
  if windowStart and not windowEnd then winBattleMs[#winBattleMs + 1] = ms end
  if frame and frame.impacts then
    for _, impact in ipairs(frame.impacts) do
      local phase = autoSalvos[impact.shot.salvo.id] and "autoHits" or "volleyHits"
      stats[phase] = stats[phase] + #impact.victims
      stats.hits = stats.hits + #impact.victims
    end
  end
  return frame
end

local function steer(boat, session, at)
  local position = session.shipPosition
  while true do
    if boat.wp > #boat.routes then
      if batch.scenario == "scatter" then
        boat.patrolIndex = (boat.patrolIndex or 0) + 1
        local nextPoint = boat.patrol[((boat.patrolIndex - 1) % #boat.patrol) + 1]
        boat.routes[#boat.routes + 1] = { x = nextPoint.x, z = nextPoint.z }
        boat.refresh = at
      else
        if not boat.arrived then
          local result = batch.runner:submit_stop(boat.key)
          if not result.accepted then error("stop_rejected:" .. tostring(result.reason)) end
          boat.arrived = true
        end
        return true
      end
    end
    local target = boat.routes[boat.wp]
    local dx, dz = target.x - position.x, target.z - position.z
    local distance = math.sqrt(dx * dx + dz * dz)
    local final = boat.wp == #boat.routes and batch.scenario ~= "scatter"
    local tolerance = final and FINAL_TOLERANCE or WAYPOINT_TOLERANCE
    if distance > tolerance then
      if at >= (boat.refresh or 0) or (final and distance < BRAKING_METERS) then
        local throttle = final and math.min(1, distance / BRAKING_METERS) or 1
        local result = batch.runner:submit_turn(boat.key, dx / distance, dz / distance, throttle)
        if not result.accepted then error("steer_rejected:" .. tostring(result.reason)) end
        boat.refresh = at + KEEPALIVE
      end
      return false
    end
    boat.wp = boat.wp + 1
    boat.refresh = at
    if boat.wp > #boat.routes and batch.scenario ~= "scatter" then
      if not boat.arrived then
        local result = batch.runner:submit_stop(boat.key)
        if not result.accepted then error("stop_rejected:" .. tostring(result.reason)) end
        boat.arrived = true
      end
      return true
    end
  end
end

local function ensure_routes(boat, session)
  if boat.routes then return end
  local origin = harbor_of(session.shipPosition)
  assert(origin, "spawn_not_in_harbor:" .. boat.key)
  boat.entryId = session.entryId
  if batch.scenario == "scatter" then
    local slot = scatter_slot_for(boat, origin)
    local target, patrol = scatter_geometry(origin.harbor.id, slot)
    boat.routes, boat.patrol = scatter_route(origin, target, patrol)
  elseif batch.scenario == "reentry" then
    boat.routes = outer_hold_route(origin, boat.index)
  else
    boat.routes = staging_lane_route(origin, lane_for(boat, origin))
  end
  boat.wp = 1
end

local function spawn_wave(at)
  local remaining = batch.size - 1 - #batch.boats
  if remaining <= 0 then return end
  local active = 0
  for _, boat in ipairs(batch.boats) do
    local session = reg.sessionsByAccount[boat.key]
    if not session or not session.shipPosition or fleetGeometry.in_harbor(scene, session.shipPosition) then
      active = active + 1
    end
  end
  local quota = math.min(SPAWN_PER_TICK, remaining, math.max(0, SPAWN_WINDOW - active))
  for _ = 1, quota do
    local index = #batch.boats + 1
    local result = batch.runner:spawn_bot("load_" .. index)
    if not result.ok then error("spawn_failed:" .. tostring(result.reason)) end
    batch.boats[#batch.boats + 1] = {
      key = result.identity.accountKey, index = index, refresh = at, wp = 1, arrived = false, state = "sailing",
    }
  end
end

local revive_request

revive_request = function(session, death, at)
  local operationId = string.format("%s:m3revive", death.id)
  local request = assert(combat.build_ship_action(session.entryId, session.voyageId, operationId, {
    action = "revive", route = "revive_safe", deathId = death.id,
  }, session.connectionEpoch))
  local result = submitIntent(runtime, session, request, at)
  assert(result.action == "pending" or (result.message and result.message.accepted), result.reason or "revive_failed")
  stats.reviveRequests = stats.reviveRequests + 1
end

local function poll_first_choice(boat, session, at)
  if not combat.needs_first_choice(session.combat) then return true end
  if at >= (boat.skillPollAt or 0) then
    boat.skillDeadline = boat.skillDeadline or (at + FIRST_CHOICE_TIMEOUT_SECONDS)
    assert(at < boat.skillDeadline, "first_choice_timeout")
    local result = batch.runner:choose_first_skill(boat.key, at)
    assert(result.ok or result.pending or result.accepted or result.retryAtSeconds,
      result.reason or "choose_first_skill_failed")
    boat.skillPollAt = (result.retryAtSeconds or at) + constants.SYNC_RETRY_INTERVAL_SECONDS
    if result.retryAtSeconds then
      boat.skillDeadline = math.max(boat.skillDeadline, result.retryAtSeconds + FIRST_CHOICE_TIMEOUT_SECONDS)
    end
  end
  return false
end

local function reset_boat_route(boat, at)
  boat.arrived, boat.routes, boat.wp, boat.patrolIndex = false, nil, 1, nil
  boat.skillPollAt, boat.skillDeadline, boat.refresh = nil, nil, at
end

local function drive_forming(at)
  local allReady = true
  for _, boat in ipairs(batch.boats) do
    local session = reg.sessionsByAccount[boat.key]
    if not session or session.recoveryStatus == constants.RECOVERY_STATUS.FAILED then
      error("bot_session_failed:" .. boat.key)
    end
    if session.shipPosition and session.combat then
      boat.entryId = session.entryId
      local death = session.combat.death
      if death then
        if boat.deathId ~= death.id then
          revive_request(session, death, at)
          boat.deathId = death.id
        end
        reset_boat_route(boat, at)
        allReady = false
      else
        if boat.deathId then
          boat.deathId = nil
          stats.respawns = stats.respawns + 1
          reset_boat_route(boat, at)
        end
        if not poll_first_choice(boat, session, at) then
          allReady = false
        else
          ensure_routes(boat, session)
          steer(boat, session, at)
          if batch.scenario == "scatter" then
            if boat.wp <= 2 then allReady = false end
          elseif not boat.arrived then
            allReady = false
          end
        end
      end
    else
      allReady = false
    end
  end
  if allReady and #batch.boats == batch.size - 1 then
    batch.phase = "ready"
    readyAt = now()
    print(string.format("M3_LOAD READY scenario=%s size=%d formed=%.3f", batch.scenario, batch.size, readyAt - started))
  end
end

local function drive_scatter(at)
  for _, boat in ipairs(batch.boats) do
    local session = reg.sessionsByAccount[boat.key]
    if session and session.shipPosition and session.combat then
      boat.entryId = session.entryId
      local death = session.combat.death
      if death then
        if boat.deathId ~= death.id then
          revive_request(session, death, at)
          boat.deathId = death.id
        end
        reset_boat_route(boat, at)
      else
        if boat.deathId then
          boat.deathId = nil
          stats.respawns = stats.respawns + 1
          reset_boat_route(boat, at)
        end
        if poll_first_choice(boat, session, at) then
          ensure_routes(boat, session)
          steer(boat, session, at)
        end
      end
    end
  end
end

local function keep_idle_alive(at)
  for _, boat in ipairs(batch.boats) do
    local session = reg.sessionsByAccount[boat.key]
    if session and session.combat then
      local death = session.combat.death
      if death then
        if boat.deathId ~= death.id then
          revive_request(session, death, at)
          boat.deathId = death.id
        end
      elseif boat.deathId then
        boat.deathId = nil
        stats.respawns = stats.respawns + 1
      end
    end
  end
end

local function keep_player_alive(at)
  local playerSession = reg.sessionsByAccount[batch.playerKey]
  if playerSession and playerSession.combat then
    local death = playerSession.combat.death
    if death then
      if batch.playerDeathId ~= death.id then
        revive_request(playerSession, death, at)
        batch.playerDeathId = death.id
      end
    elseif batch.playerDeathId then
      batch.playerDeathId = nil
      stats.respawns = stats.respawns + 1
    end
  end
end

local function drive_autoaim(at)
  for _, boat in ipairs(batch.boats) do
    local session = reg.sessionsByAccount[boat.key]
    if session and session.combat then
      boat.entryId = session.entryId
      local death = session.combat.death
      if death then
        if boat.deathId ~= death.id then
          revive_request(session, death, at)
          boat.deathId = death.id
          boat.arrived = false
          boat.routes = nil
        end
      else
        if boat.deathId and session.shipPosition then
          boat.deathId = nil
          stats.respawns = stats.respawns + 1
          local info = harbor_of(session.shipPosition)
          assert(info, "revived_not_in_harbor")
          boat.routes = outer_hold_route(info, boat.index)
          boat.wp, boat.arrived, boat.refresh, boat.redeploying = 1, false, at, true
        end
        if session.shipPosition and not boat.arrived then
          steer(boat, session, at)
          if boat.arrived and boat.redeploying then
            boat.redeploying = false
            stats.redepartures = stats.redepartures + 1
          end
        end
      end
    end
  end
end

local function allow_destroy(at)
  destroyTokens = math.min(MAX_CYCLES_PER_SECOND, destroyTokens + (at - destroyRefillAt) * MAX_CYCLES_PER_SECOND)
  destroyRefillAt = at
  if destroyTokens >= 1 then
    destroyTokens = destroyTokens - 1
    return true
  end
  return false
end

local function drive_reentry(at)
  for _, boat in ipairs(batch.boats) do
    local status = batch.runner:get_bot_status(boat.key)
    local botPhase = status.ok and status.bot and status.bot.phase or "none"
    if boat.state == "sailing" then
      local session = reg.sessionsByAccount[boat.key]
      if session and session.shipPosition then
        boat.entryId = session.entryId
        if combat.needs_first_choice(session.combat) then
          if at >= (boat.skillPollAt or 0) then
            local result = batch.runner:choose_first_skill(boat.key, at)
            assert(result.ok or result.pending or result.accepted or result.retryAtSeconds,
              result.reason or "choose_first_skill_failed")
            boat.skillPollAt = (result.retryAtSeconds or at) + constants.SYNC_RETRY_INTERVAL_SECONDS
          end
        else
          ensure_routes(boat, session)
          steer(boat, session, at)
        end
      end
      if boat.arrived and at >= (boat.nextCycleAt or 0) and allow_destroy(at) then
        local result = batch.runner:destroy_bot(boat.key)
        assert(result.ok or result.pendingRelease, result.reason or "destroy_failed")
        boat.state, boat.cycleAt = "destroying", at
      end
    elseif boat.state == "destroying" then
      if botPhase == localBot.PHASES.DESTROYED or botPhase == localBot.PHASES.IDLE then
        local residual = status.residual
        if residual and residual.isClean then
          boat.state = "reenter"
        end
      elseif at - boat.cycleAt > DESTROY_TIMEOUT then
        error("destroy_timeout:" .. boat.key)
      end
    elseif boat.state == "reenter" then
      local result = batch.runner:reenter_bot(boat.key)
      assert(result.ok or result.pendingReentry, result.reason or "reenter_failed")
      if result.pendingReentry then
        boat.state, boat.cycleAt = "destroying", at
      elseif result.ok and result.session then
        boat.entryId = result.session.entryId
        boat.state, boat.nextCycleAt = "sailing", at + HOLD_SECONDS
        stats.reentries = stats.reentries + 1
        boat.deathId, boat.arrived, boat.routes, boat.wp, boat.patrolIndex = nil, false, nil, 1, nil
      end
    end
  end
end

local function enable_aim(session)
  local params = {
    accountKey = session.accountKey, entryId = session.entryId, businessId = catalog.BUSINESS_IDS.AUTO_AIM,
    platformQuery = { ok = true, hasCommodity = true, count = 1, isSimulated = true },
    trigger = "M3Load",
  }
  bridge:enqueue_write(runtime, params, function(_, request, at)
    if stopped or at >= aimDeadline then return { ok = false, reason = "aim_timeout" } end
    request.nowSeconds = at
    return main.entitlementLedger:reconcile_business_item(request)
  end, function(result, valid)
    if stopped or failure then return end
    local data = result.sessionProfileData or (result.profile and schema.to_session_profile_data(result.profile))
    if not valid or not result.ok or not data or not data.entitlements.autoAimEnabled then
      local reason = result.reason or result.error or "aim_failed"
      if valid and (result.retryable or reason == schema.CANCEL_REASON.LEASE_RENEW_FAILED) then
        local retryAt = now() + math.max(constants.SYNC_RETRY_INTERVAL_SECONDS, result.retryAfterSeconds or 0)
        if retryAt < aimDeadline then
          aimRetries[session.accountKey] = { session = session, at = retryAt }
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
      windowStart = now()
      stats.shotsAtWindow = stats.cannon + stats.torpedo
      stats.rampSeconds = windowStart - aimStartedAt
      stats.aimWaitSeconds = stats.aimWaitSeconds or 0
      batch.phase = "observing"
      print(string.format("M3_LOAD STEADY scenario=%s size=%d enabled=%d ramp=%.3f wait=%.3f",
        batch.scenario, batch.size, stats.enabled, stats.rampSeconds, stats.aimWaitSeconds))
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

local function tick(at)
  if not batch or failure then return end
  if batch.phase == "forming" then
    spawn_wave(at)
    drive_forming(at)
  elseif batch.phase == "arming" then
    drive_autoaim(at)
    advance_aim(at)
    if not windowStart and at >= aimDeadline then error("aim_timeout") end
  elseif batch.phase == "observing" then
    if batch.scenario == "scatter" then
      drive_scatter(at)
    elseif batch.scenario == "autoaim" then
      drive_autoaim(at)
    elseif batch.scenario == "reentry" then
      drive_reentry(at)
    else
      keep_idle_alive(at)
    end
    if windowStart and not windowEnd and at - windowStart >= OBSERVE_SECONDS then
      finish_window(now())
    end
  end
  if batch then keep_player_alive(at) end
end

local function measured_step(instance, dt)
  profile:ProfileBegin("M3.step")
  if batch and not stopped and not failure then
    local ok, err = pcall(tick, now())
    if not ok then
      failure = tostring(err)
      print("M3_LOAD FAILURE " .. failure)
    end
  end
  simulate(instance, dt)
  local ms = profile:ProfileEnd()
  stepMs[#stepMs + 1] = ms
  if windowStart and not windowEnd then winStepMs[#winStepMs + 1] = ms end
end

local function fire_volley(at)
  local sessions = registry.list_active_sessions(reg)
  assert(#sessions == batch.size, "fleet_size_changed")
  batch.volleyAt = at
  local cannon, torpedo, ships, players = 0, 0, 0, 0
  profile:ProfileBegin("M3.volley")
  for _, session in ipairs(sessions) do
    for _, weapon in ipairs({ "cannon", "torpedo" }) do
      local operationId = session.voyageId .. ":m3:" .. weapon
      local intent = assert(combat.build_weapon_intent(session.entryId, session.voyageId, operationId, {
        weapon = weapon, aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1,
      }, session.connectionEpoch))
      local result = submitIntent(runtime, session, intent, at)
      local receipt = result.action == "receipt" and result.message
      assert(receipt and receipt.accepted, receipt and receipt.reason or result.action)
      local salvo = receipt.salvo
      local registered = runtime.areaState.objects[salvo.id]
      assert(salvo.voyageId == session.voyageId and salvo.firedAt == at and salvo.weapon == weapon
        and registered and #registered.inFlight == #salvo.inFlight, "volley_receipt_mismatch")
      local count = #salvo.inFlight
      if weapon == "cannon" then
        cannon = cannon + count
        stats.volleyCannon = stats.volleyCannon + count
        stats.cannon = stats.cannon + count
      else
        torpedo = torpedo + count
        stats.volleyTorpedo = stats.volleyTorpedo + count
        stats.torpedo = stats.torpedo + count
      end
    end
    ships = ships + 1
    if session.actorKind == constants.ACTOR_KINDS.PLAYER then players = players + 1 end
  end
  stats.volleyMs = profile:ProfileEnd()
  local peak = in_flight()
  stats.volleyShips, stats.volleyPlayers, stats.peakInFlight = ships, players, peak
  print(string.format("M3_LOAD VOLLEY scenario=%s size=%d ships=%d players=%d cannon=%d torpedo=%d inFlight=%d ms=%.3f",
    batch.scenario, batch.size, ships, players, cannon, torpedo, peak, stats.volleyMs))
end

local function cleared_batch()
  if batch.phase ~= "stopped" then return false end
  local unresolved = {}
  for _, save in ipairs(bridge.store:list_unresolved_saves()) do unresolved[save.accountKey] = true end
  for _, boat in ipairs(batch.boats) do
    local status = batch.runner:get_bot_status(boat.key)
    if not status.ok or not status.bot or status.bot.phase ~= localBot.PHASES.DESTROYED
      or not status.residual or not status.residual.isClean
      or bridge.inFlightRecoveryEntries[boat.entryId] or unresolved[boat.key]
      or bridge.store:pending_acquire_count(boat.key) > 0 then
      return false
    end
  end
  return true
end

local function read_sample()
  local at = stopped or now()
  local ships, outside, units = main.shipBody:list_ship_poses(), 0, 0
  for _, ship in ipairs(ships) do
    if not fleetGeometry.in_harbor(scene, ship.position) then outside = outside + 1 end
  end
  for _, unit in ipairs(world:GetDescendants()) do
    if type(unit.Name) == "string" and unit.Name:sub(1, #prefix) == prefix then units = units + 1 end
  end
  local alive, fullShips, _, player = fleet_counts()
  local occupied = registry.get_occupied_capacity(reg)
  local botLeases, listeners = 0, 0
  if stopped and batch then
    for _, boat in ipairs(batch.boats) do
      if store:get_active_lease(boat.key) then botLeases = botLeases + 1 end
    end
  end
  for _ in pairs(bridge.saveCompletionListeners) do listeners = listeners + 1 end
  local inFlight = in_flight()
  local unresolved = store:list_unresolved_saves()
  local pendingAcquires = store:pending_acquire_count()
  local pendingSaves = #store:list_pending_save_tasks()
  local cleaned = stopped and batch ~= nil and cleared_batch() and occupied == 1 and #ships <= 1
    and units == #ships and botLeases == 0 and listeners == 0 and writes.writing == 0 and inFlight == 0
    and pendingSaves == 0 and pendingAcquires == 0
    and #unresolved == 0 and not next(runtime.areaState.shotsBySalvo)
  local serverPingMs = "none"
  for _, playerObject in ipairs(utils.iter_players_sorted(playersService)) do
    local ok, seconds = pcall(function() return playerObject:GetNetworkPing() end)
    if ok and type(seconds) == "number" and seconds == seconds then
      serverPingMs = string.format("%.3f", seconds * 1000)
      break
    end
  end
  local fields = {
    "M3_LOAD", "run=" .. runtime.banner.runId,
    "scenario=" .. (batch and batch.scenario or "none"),
    "phase=" .. (batch and batch.phase or "idle"),
    "error=" .. tostring(failure or "none"):gsub("%s+", "_"),
    "size=" .. tostring(batch and batch.size or 0),
    "clients=" .. #utils.iter_players_sorted(playersService), "serverPingMs=" .. serverPingMs,
    "occupied=" .. occupied, "capacity=" .. registry.get_total_capacity(reg),
    "ships=" .. #ships, "units=" .. units, "outside=" .. outside, "fullShips=" .. fullShips, "alive=" .. alive,
    "playerX=" .. (player and player.x or "none"), "playerZ=" .. (player and player.z or "none"),
    "persistent=" .. tostring(store.persistent), "cleaned=" .. tostring(cleaned == true),
    "pending=" .. pendingSaves, "pendingAcquires=" .. pendingAcquires,
    "unresolved=" .. #unresolved, "unresolvedReasons=" .. summarize_reasons(unresolved),
    "botLeases=" .. (stopped and botLeases or "unsampled"), "listeners=" .. listeners, "inFlight=" .. inFlight,
    "elapsed=" .. (started and (stopped or at) - started or 0),
    "formed=" .. (readyAt and started and readyAt - started or 0),
    "windowSeconds=" .. (stats.windowSeconds or (windowStart and not windowEnd and (at - windowStart) or 0)),
    "observeLeft=" .. (windowStart and not windowEnd and math.max(0, OBSERVE_SECONDS - (at - windowStart)) or 0),
    "frameBounds=" .. (#frameBounds > 0 and table.concat(frameBounds, ",") or "none"),
  }
  for name, samples in pairs({ step = stepMs, battle = battleMs, winStep = winStepMs, winBattle = winBattleMs }) do
    local value = p95(samples)
    stats[name .. "Samples"] = #samples
    stats[name .. "P95"] = value
    stats[name .. "Max"] = samples[#samples] or 0
  end
  for key, value in pairs(writes) do fields[#fields + 1] = key .. "=" .. value end
  for key, value in pairs(stats) do fields[#fields + 1] = key .. "=" .. value end
  local line = table.concat(fields, " ")
  if cleaned then
    finalSample = line
    print("M3_LOAD RESULT " .. line)
    batch = nil
  end
  return line
end

function probe.start(size, scenario)
  assert(not batch and not stopped, "负载已启动")
  assert(SIZES[size] and SCENARIO[scenario], "无效档位或场景")
  local runner = runnerLib.new(main, { testEnabled = true, logRosterOnChange = false })
  assert(runner.enabled, runner.gateReason or "bot_runner_disabled")
  local release = registry.open_bot_slots(reg, size)
  assert(release, "capacity_unavailable")
  local sessions = registry.list_active_sessions(reg)
  assert(#sessions == 1 and sessions[1].actorKind == constants.ACTOR_KINDS.PLAYER, "need_single_player")
  local player = sessions[1]
  assert(player.shipPosition, "player_not_spawned")
  local playerInfo = harbor_of(player.shipPosition)
  assert(playerInfo, "player_not_in_harbor")
  laneUsed, harborScatterCount = {}, {}
  batch = {
    runner = runner, release = release, size = size, scenario = scenario, boats = {}, phase = "forming",
    playerKey = player.accountKey,
  }
  started = now()
  print(string.format("M3_LOAD BEGIN run=%s size=%d scenario=%s", runtime.banner.runId, size, scenario))
  runtime.hooks.onSimulationStep = function(instance, dt)
    runtime.hooks.onSimulationStep = measured_step
    simulate(instance, dt)
  end
  battle.advance = measured_battle
  runtime.submit_weapon_intent = observe_fire
  aim.select_target = observe_target
  return probe.read()
end

function probe.begin()
  assert(batch and batch.phase == "ready" and not stopped and not failure, "未完成集结")
  local at = now()
  if batch.scenario == "volley" or batch.scenario == "autoaim" then
    fire_volley(at)
  end
  if batch.scenario == "autoaim" then
    batch.phase = "volley_wait"
  else
    windowStart = at
    stats.shotsAtWindow = stats.cannon + stats.torpedo
    if batch.scenario == "reentry" then
      destroyTokens, destroyRefillAt = 0, at
    end
    batch.phase = "observing"
  end
  return probe.read()
end

function probe.aim()
  assert(batch and batch.scenario == "autoaim" and batch.phase == "volley_wait" and not stopped and not failure,
    "自瞄未就绪")
  batch.phase = "arming"
  aimRetries = {}
  aimStartedAt = now()
  aimDeadline = aimStartedAt + AIM_TIMEOUT
  local sessions = registry.list_active_sessions(reg)
  assert(#sessions == batch.size, "fleet_size_changed")
  if batch.size > IMMEDIATE_AIM_FLEET_LIMIT then
    aimQueue, stats.requested = sessions, 0
    rampStart = aimStartedAt
    local governor = store.governor
    local quota = governor and type(governor.snapshot) == "function" and governor:snapshot(aimStartedAt).quota
    if quota then
      local reads = (quota.readLimit or math.huge) - quota.readsUsed
      local writesLeft = (quota.writeLimit or math.huge) - quota.writesUsed
      if math.min(reads, writesLeft) - quota.reserved < #sessions then
        rampStart = (quota.windowId + 1) * quota.windowSeconds
      end
      stats.aimWaitSeconds = math.max(0, rampStart - aimStartedAt)
      aimDeadline = aimDeadline + stats.aimWaitSeconds
    end
    advance_aim(aimStartedAt)
  else
    for _, session in ipairs(sessions) do enable_aim(session) end
  end
  print("M3_LOAD AIM requested=" .. tostring(stats.requested) .. " wait=" .. string.format("%.3f", stats.aimWaitSeconds or 0))
  return probe.read()
end

function probe.stop()
  if batch and not stopped then
    stopped = now()
    bridge.setLoadReadPhase("cleanup")
    aimQueue, aimRetries = nil, {}
    aim.select_target = selectTarget
    runtime.hooks.onSimulationStep, battle.advance = simulate, advance
    runtime.submit_weapon_intent = submitIntent
    if batch.phase ~= "stopped" then batch.phase = "stopped" end
    batch.runner:stop()
    batch.release()
  end
  return probe.read()
end

function probe.read()
  return finalSample or read_sample()
end

main.m3LoadProbe = probe
return probe.read()
