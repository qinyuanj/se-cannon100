-- M4-C1 100 名本地机器人 600 秒（60×10s）持续交火服务端探针（issue #86）。
-- 仅 Studio 服务端注入，运行于 m1_contest_loadm4* 独立隔离档。
-- 真实接线：bot_runner 管理 100 名主机器人 + 10 名候补；soak_window 负责 600 秒窗口与 60 段判定；
-- 包裹 runtime.submit_weapon_intent 以真实回执 accepted==true 记 fire；
-- 包裹 battle.advance 从真实 impact.victims 映射 roster 机器人记 ship-to-ship hit。
local run = game:GetService("RunService")
assert(run:IsStudio() and run:IsServer(), "仅限 Studio 服务端")
local main = require("server.main")
local bridge = main.profileBridge
assert(bridge.isolation.testScope:match("^m1_contest_loadm4[a-z0-9]+$"), "需要 M4 独立负载隔离档")
if main.m4Soak600Probe then return main.m4Soak600Probe.read() end

local runnerLib = require("server.host.bot_runner")
local localBot = require("server.rules.local_bot")
local registry = require("server.rules.session_registry")
local combat = require("common.protocol.combat_protocol")
local battle = require("server.rules.battle")
local fleetGeometry = require("server.rules.combat_geometry")
local seaMap = require("common.domain.sea_map")
local catalog = require("common.core.catalog")
local schema = require("server.rules.profile_schema")
local constants = require("common.core.constants")
local soakLib = require("server.rules.soak_window")
local bounty = require("common.domain.bounty_rules")
local prefix = constants.SHIP_UNIT_NAME_PREFIX
local world = game:GetService("World")
local profile = game:GetService("ProfileService")
local runtime = main.runtime
local store = (type(main.profileStore) == "table" and type(main.profileStore.list_unresolved_saves) == "function")
  and main.profileStore or bridge.store
local reg = runtime.registry
local simulate, advance = runtime.hooks and runtime.hooks.onSimulationStep, battle.advance
local submitIntent = runtime.submit_weapon_intent
local writes = assert(bridge.loadStats, "请重新部署 M4 负载临时入口")

local DEFAULT_ROBOT_COUNT = 100
local DEFAULT_RESERVE_COUNT = 10
local ROBOT_COUNT = DEFAULT_ROBOT_COUNT
local RESERVE_COUNT = DEFAULT_RESERVE_COUNT
local TOTAL_SLOTS = 111 -- 1 个 PC 观察端 + 100 主机器人 + 10 候补
local SEGMENT_SECONDS = soakLib.SEGMENT_DURATION_SECONDS
local SEGMENT_COUNT = soakLib.SEGMENT_COUNT
local WINDOW_SECONDS = soakLib.WINDOW_DURATION_SECONDS
local PHASE_ENDS = { 120, 300, 480 }
local PHASE_NAMES = { "contest", "island_melee", "harbor_auto_repair_ignite", "staggered_revive" }
local WAVE_TARGETS = { 8, 32, 64, 100 }
local SPAWN_PER_TICK = 6
local SPAWN_WINDOW = 12
local RAMP_SECONDS = 3
local IMMEDIATE_AIM_FLEET_LIMIT = 8
local AIM_TIMEOUT = 180
local FIRST_CHOICE_TIMEOUT_SECONDS = 30
local BRAKING_METERS = constants.SHIP_BASE_SPEED * constants.SHIP_MAX_STEP_SECONDS
local KEEPALIVE = constants.CONTROL_INPUT_KEEPALIVE_SECONDS
local WAYPOINT_TOLERANCE, FINAL_TOLERANCE = 4.0, 1.5
local REVIVE_SPACING = { 0.12, 0.12, 0.12, 0.35 }
local REPAIR_INTERVAL = 0.08
local AMMO_INTERVAL = 0.10
local AMMO_RETRY_SECONDS = 6.0
local EXIT_METERS = 12
local LOTS_PER_GATE = 17
local PARK_SPACING = 12
local MELEE_ROW_Z = 72
local MELEE_ROW_COUNT = 15
local FRONT_SLOTS_PER_GATE = 10
local BACK_START_INDEX = 4 -- 跳过靠近港墙的 3 列（±6/±18/±30），后排从 ±42 起共 7 列
local HARBOR_LANE_OFFSET = {
  harbor_north = { axis = "x", laneCoord = 144, frontCoord = 132, backCoord = 156, list = "inner" },
  harbor_south = { axis = "x", laneCoord = -144, frontCoord = -132, backCoord = -156, list = "inner" },
  harbor_west = { axis = "z", laneCoord = -144, frontCoord = -132, backCoord = -156, list = "inner" },
  harbor_east = { axis = "z", laneCoord = 144, frontCoord = 132, backCoord = 156, list = "inner" },
}
local CHEST_CONTEST_SLOTS = {
  { x = -15, z = -15 },
  { x = 15, z = -15 },
}

local scene = seaMap.get_scene()
local sea = scene.sea
local mapX, mapZ = (sea.minX + sea.maxX) / 2, (sea.minZ + sea.maxZ) / 2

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

local function pick_gate(info, listName, axis, wantPositive)
  for _, gate in ipairs(info[listName]) do
    local value = axis == "x" and gate.x or gate.z
    local centerValue = axis == "x" and info.harbor.center.x or info.harbor.center.z
    if (value > centerValue) == wantPositive then return gate end
  end
  error("gate_missing:" .. tostring(info.harbor.id))
end

local function gate_exit(gate)
  return { x = gate.x + gate.ox * EXIT_METERS, z = gate.z + gate.oz * EXIT_METERS }
end

local function harbor_of(position)
  local harbor = fleetGeometry.harbor_at(scene, position)
  return harbor and harborInfo[harbor.id]
end

-- ===== 四港两门外 136 泊位单船放行规划器（离线可测，探针实机复用） =====
local plan = {
  LOTS_PER_GATE = LOTS_PER_GATE,
  PARK_SPACING = PARK_SPACING,
  MELEE_ROW_Z = MELEE_ROW_Z,
  MELEE_ROW_COUNT = MELEE_ROW_COUNT,
}

local function insert_sorted_free(freeList, slot)
  local pos = #freeList + 1
  for index = 1, #freeList do
    if slot.order < freeList[index].order then
      pos = index
      break
    end
  end
  table.insert(freeList, pos, slot)
end

function plan.new_layout()
  local layout = { gateHolders = {} }
  for harborId, cfg in pairs(HARBOR_LANE_OFFSET) do
    local info = assert(harborInfo[harborId], "harbor_missing:" .. tostring(harborId))
    local state = { harborId = harborId, free = {} }
    local gateSpecs
    if cfg.axis == "x" then
      gateSpecs = {
        { gateIndex = 1, gate = pick_gate(info, cfg.list, "x", false), sign = -1 },
        { gateIndex = 2, gate = pick_gate(info, cfg.list, "x", true), sign = 1 },
      }
    else
      gateSpecs = {
        { gateIndex = 1, gate = pick_gate(info, cfg.list, "z", true), sign = 1 },
        { gateIndex = 2, gate = pick_gate(info, cfg.list, "z", false), sign = -1 },
      }
    end
    local function add_slot(spec, slotIndex, colIndex, parkCoord, isFrontRow, order)
      local offset = spec.sign * (PARK_SPACING * 0.5 + (colIndex - 1) * PARK_SPACING)
      local exitPt = gate_exit(spec.gate)
      local laneEntry, laneSlot, park
      if cfg.axis == "x" then
        laneEntry = { x = exitPt.x, z = cfg.laneCoord }
        laneSlot = { x = offset, z = cfg.laneCoord }
        park = { x = offset, z = parkCoord }
      else
        laneEntry = { x = cfg.laneCoord, z = exitPt.z }
        laneSlot = { x = cfg.laneCoord, z = offset }
        park = { x = parkCoord, z = offset }
      end
      state.free[#state.free + 1] = {
        key = string.format("%s:%d:%02d", harborId, spec.gateIndex, slotIndex),
        order = order,
        harborId = harborId,
        gateIndex = spec.gateIndex,
        slotIndex = slotIndex,
        isFrontRow = isFrontRow,
        gate = { x = spec.gate.x, z = spec.gate.z },
        gateExit = exitPt,
        laneEntry = laneEntry,
        laneSlot = laneSlot,
        park = park,
        harborState = state,
        layout = layout,
      }
    end
    local order = 0
    for slotIndex = 1, FRONT_SLOTS_PER_GATE do
      for _, spec in ipairs(gateSpecs) do
        order = order + 1
        add_slot(spec, slotIndex, slotIndex, cfg.frontCoord, true, order)
      end
    end
    for slotIndex = FRONT_SLOTS_PER_GATE + 1, LOTS_PER_GATE do
      local colIndex = BACK_START_INDEX + (slotIndex - FRONT_SLOTS_PER_GATE - 1)
      for _, spec in ipairs(gateSpecs) do
        order = order + 1
        add_slot(spec, slotIndex, colIndex, cfg.backCoord, false, order)
      end
    end
    layout[harborId] = state
  end
  return layout
end

local function gate_lock_key(boat)
  if not boat or not boat.harborId or not boat.gateIndex then return nil end
  return boat.harborId .. ":" .. tostring(boat.gateIndex)
end

local function release_gate_lock(boat)
  local slot = boat and boat.slot
  local holders = slot and slot.layout and slot.layout.gateHolders
  local key = gate_lock_key(boat)
  if holders and key and holders[key] == boat.key then
    holders[key] = nil
  end
end

function plan.release(boat)
  if not boat then return end
  release_gate_lock(boat)
  local slot = boat.slot
  if slot and slot.harborState then
    insert_sorted_free(slot.harborState.free, slot)
  end
  boat.slot = nil
  boat.harborId = nil
  boat.gateIndex = nil
  boat.park = nil
  boat.routes = nil
  boat.wp = 1
  boat.arrived = false
  boat.targetKey = nil
  boat.meleeMoving = false
  boat.gateWaiting = false
  boat.chestTarget = nil
  boat.godlikeTransit = nil
end

function plan.acquire(layout, boat, harborId)
  assert(layout and boat and harborId, "acquire_args_invalid")
  if boat.slot then plan.release(boat) end
  local state = layout[harborId]
  if not state or #state.free == 0 then return nil end
  local slot = table.remove(state.free, 1)
  boat.slot = slot
  boat.harborId = slot.harborId
  boat.gateIndex = slot.gateIndex
  boat.park = slot.park
  boat.arrived = false
  boat.meleeMoving = false
  boat.gateWaiting = false
  boat.targetKey = nil
  boat.routes = nil
  boat.wp = 1
  return slot
end

function plan.ensure_route(boat, position, at, phaseIdx)
  if not boat or not position then return end
  if boat.chestTarget then
    local desiredKey = "chest:" .. tostring(boat.chestTarget.id or "1")
    if boat.targetKey == desiredKey and boat.routes then return end
    release_gate_lock(boat)
    boat.targetKey = desiredKey
    boat.routes = { { x = boat.chestTarget.x, z = boat.chestTarget.z } }
    boat.wp = 1
    boat.arrived = false
    boat.meleeMoving = true
    boat.refresh = at
    return
  end
  local slot = boat.slot
  if not slot then return end
  if boat.godlikeTransit == "in" then
    local desiredKey = "godlike_in:" .. slot.key
    if boat.targetKey == desiredKey and boat.routes then return end
    local center = harborInfo[slot.harborId].harbor.center
    boat.targetKey = desiredKey
    boat.routes = { slot.laneSlot, slot.laneEntry, slot.gateExit, slot.gate, { x = center.x, z = center.z } }
    boat.wp = 1
    boat.arrived = false
    boat.meleeMoving = false
    boat.refresh = at
    return
  end
  if (phaseIdx or 1) >= 2 and slot.meleeActive and slot.park.z > 0 then
    boat.meleeRow = true
  end
  local wantMelee = (phaseIdx or 1) >= 2 and boat.meleeRow == true and slot.park.z > 0
  local desiredKey = (wantMelee and "melee:" or "park:") .. slot.key
  if boat.targetKey == desiredKey and boat.routes then return end
  boat.targetKey = desiredKey
  boat.wp = 1
  boat.arrived = false
  boat.refresh = at
  local inHarbor = fleetGeometry.in_harbor(scene, position)
  if wantMelee then
    local meleePt = { x = slot.park.x, z = MELEE_ROW_Z }
    if not inHarbor then
      release_gate_lock(boat)
      boat.meleeMoving = true
      boat.routes = { meleePt }
    else
      boat.meleeMoving = false
      boat.routes = { slot.gate, slot.gateExit, slot.laneEntry, slot.laneSlot, slot.park, meleePt }
    end
  else
    boat.meleeMoving = false
    if inHarbor then
      boat.routes = { slot.gate, slot.gateExit, slot.laneEntry, slot.laneSlot, slot.park }
    else
      boat.routes = { slot.park }
    end
  end
end

function plan.mark_melee_row(boats, predicate)
  local candidates = {}
  for _, boat in ipairs(boats or {}) do
    boat.meleeRow = false
    if boat.harborId == "harbor_north" and boat.slot and boat.slot.isFrontRow and boat.park and boat.park.z > 0
      and (not predicate or predicate(boat)) then
      candidates[#candidates + 1] = boat
    end
  end
  table.sort(candidates, function(first, second)
    local firstArr = first.arrived == true and 0 or 1
    local secondArr = second.arrived == true and 0 or 1
    if firstArr ~= secondArr then return firstArr < secondArr end
    local firstAbs = math.abs(first.park.x)
    local secondAbs = math.abs(second.park.x)
    if firstAbs ~= secondAbs then return firstAbs < secondAbs end
    if first.park.x ~= second.park.x then return first.park.x < second.park.x end
    return tostring(first.key) < tostring(second.key)
  end)
  local marked = math.min(MELEE_ROW_COUNT, #candidates)
  for index = 1, marked do
    candidates[index].meleeRow = true
    if candidates[index].slot then
      candidates[index].slot.meleeActive = true
    end
  end
  return marked
end

local function active_gate_holder(holders, key, byKey, selfKey)
  local holderKey = holders[key]
  if not holderKey then return nil end
  if holderKey == selfKey then return holderKey end
  local other = byKey and byKey[holderKey]
  if not other or other.dead or other.arrived or other.meleeMoving
    or gate_lock_key(other) ~= key then
    holders[key] = nil
    return nil
  end
  return holderKey
end

function plan.step_boat(boat, position, at, runner, byKey)
  if not boat or not position or not boat.routes then return false end
  if boat.arrived then return true end
  local slot = boat.slot
  local holders = slot and slot.layout and slot.layout.gateHolders
  local lockKey = (slot and not boat.meleeMoving) and gate_lock_key(boat) or nil
  local inHarbor = fleetGeometry.in_harbor(scene, position)
  if not inHarbor then
    boat.leftHarbor = true
  elseif boat.leftHarbor then
    boat.returning = true
  end
  local needsGate = inHarbor or boat.godlikeTransit == "in"
  if holders and lockKey then
    local holder = active_gate_holder(holders, lockKey, byKey, boat.key)
    if holder and holder ~= boat.key and needsGate then
      if not boat.gateWaiting then
        local stopRes = runner:submit_stop(boat.key)
        if not stopRes.accepted then error("stop_rejected:" .. tostring(stopRes.reason)) end
        boat.gateWaiting = true
      end
      return false
    end
    if not holder and needsGate then
      holders[lockKey] = boat.key
    end
    boat.gateWaiting = false
  end
  while true do
    if boat.wp > #boat.routes then
      if not boat.arrived then
        local result = runner:submit_stop(boat.key)
        if not result.accepted then error("stop_rejected:" .. tostring(result.reason)) end
        boat.arrived = true
        release_gate_lock(boat)
      end
      return true
    end
    local target = boat.routes[boat.wp]
    local dx, dz = target.x - position.x, target.z - position.z
    local distance = math.sqrt(dx * dx + dz * dz)
    local final = boat.wp == #boat.routes
    local tolerance = final and FINAL_TOLERANCE or WAYPOINT_TOLERANCE
    if distance > tolerance then
      if at >= (boat.refresh or 0) or (final and distance < BRAKING_METERS) then
        local throttle = final and math.min(1, distance / BRAKING_METERS) or 1
        local result = runner:submit_turn(boat.key, dx / distance, dz / distance, throttle)
        if not result.accepted then error("steer_rejected:" .. tostring(result.reason)) end
        boat.refresh = at + KEEPALIVE
      end
      return false
    end
    boat.wp = boat.wp + 1
    boat.refresh = at
    if boat.returning and boat.wp > 2 and boat.godlikeTransit ~= "in" then
      release_gate_lock(boat)
    end
    if boat.meleeRow and not boat.meleeMoving and boat.wp == #boat.routes and #boat.routes > 1 then
      release_gate_lock(boat)
      boat.meleeMoving = true
    end
  end
end

local function now()
  return world:GetServerTime()
end

local function token(value)
  return (tostring(value or "none"):gsub("%s+", "_"))
end

local function p95_pair(samples)
  local count = #samples
  if count == 0 then return 0, 0 end
  local copy = {}
  for index = 1, count do copy[index] = samples[index] end
  table.sort(copy)
  return copy[math.ceil(count * 0.95)], copy[count]
end

local function summarize_reasons(map)
  local fields = {}
  for reason, count in pairs(map) do fields[#fields + 1] = reason .. ":" .. count end
  table.sort(fields)
  if #fields == 0 then return "none" end
  return table.concat(fields, ",")
end

local batch, soak, started, readyAt, windowStart, stopped, failure, finalSample
local phaseIndex, finalEval
local aimQueue, aimRetries, aimPending, aimStartedAt, aimDeadline, rampStart
local reviveQueue, nextReviveAt, nextRepairAt, nextAmmoAt
local stepMs, battleMs = {}, {}
local segExtra, segStepMs, segBattleMs = {}, {}, {}
local perBot, voyageOwner, rosterSet, rosterIds, boatByAccount = {}, {}, {}, {}, {}
local streaks, godlikeDone = {}, {}
local stats = {
  firesAccepted = 0, firesRejected = 0, cannonShots = 0, torpedoShots = 0,
  shipHits = 0, selfHits = 0, nonRosterHits = 0, igniteHits = 0, igniteTicks = 0,
  respawns = 0, redepartures = 0, reviveRequests = 0, reviveRejected = 0,
  repairs = 0, repairRejected = 0, repairRequests = 0,
  purchaseRequests = 0, selectRequests = 0, shopRequests = 0,
  ammoObserved = 0, selectObserved = 0,
  chests = 0, bottles = 0, kills = 0, maxStreak = 0, godlikeEvents = 0,
  gateEntries = 0, gateExits = 0, enabled = 0, reservesSpawned = 0,
  formed8 = 0, formed32 = 0, formed64 = 0, formed100 = 0, formed = 0, aimSeconds = 0,
  waveIndex = 1, spawnedMain = 0, departedMain = 0, reserveTried = 0,
}
local fireRejectReasons, repairRejectReasons, reviveRejectReasons = {}, {}, {}
local observerAccount = "none"
local capacityMode = "none"
local probe = {}

local function ensure_seg(index)
  local seg = segExtra[index]
  if not seg then
    seg = {
      cannon = 0, torpedo = 0, hits = 0, respawns = 0, redepartures = 0, repairs = 0,
      igniteHits = 0, igniteTicks = 0, chests = 0, bottles = 0, kills = 0, godlike = 0,
      gateEntries = 0, gateExits = 0, purchaseRequests = 0, selectRequests = 0,
    }
    segExtra[index] = seg
    segStepMs[index] = {}
    segBattleMs[index] = {}
  end
  return seg
end

local function segment_of(at)
  if not windowStart then return nil end
  local offset = at - windowStart
  if offset < 0 or offset >= WINDOW_SECONDS then return nil end
  local index = math.floor(offset / SEGMENT_SECONDS) + 1
  if index < 1 then index = 1 elseif index > SEGMENT_COUNT then index = SEGMENT_COUNT end
  return index
end

local function bump(field, amount, at)
  local index = segment_of(at or now())
  if not index then return end
  local seg = ensure_seg(index)
  seg[field] = (seg[field] or 0) + (amount or 1)
end

local function bot_stat(accountKey)
  local entry = perBot[accountKey]
  if not entry then
    entry = { fires = 0, hullHits = 0, kills = 0, deaths = 0, respawns = 0, repairs = 0 }
    perBot[accountKey] = entry
  end
  return entry
end

local function refresh_voyage_owners()
  for accountKey, session in pairs(reg.sessionsByAccount) do
    if session.voyageId then voyageOwner[session.voyageId] = accountKey end
  end
end

local function in_flight()
  local count = 0
  for _, object in pairs(runtime.areaState.objects) do
    if object.kind == "salvo" then count = count + #object.inFlight end
  end
  return count
end

local function fleet_counts()
  local alive, outside = 0, 0
  for accountKey, session in pairs(reg.sessionsByAccount) do
    if rosterSet[accountKey] and session.shipPosition and session.combat
      and not combat.is_sunk(session.combat) then
      alive = alive + 1
      if not fleetGeometry.in_harbor(scene, session.shipPosition) then outside = outside + 1 end
    end
  end
  return alive, outside
end

-- ===== 机器人驾驶与阶段动作 =====

local function reset_route(boat)
  plan.release(boat)
end

local function ensure_route(boat, session, at, phaseIdx)
  local position = session.shipPosition
  if not position then return end
  if not boat.slot and not boat.chestTarget then
    local origin = harbor_of(position)
    if not origin then return end
    local slot = plan.acquire(batch.layout, boat, origin.harbor.id)
    assert(slot, "berth_pool_exhausted:" .. tostring(origin.harbor.id) .. ":" .. tostring(boat.key))
  end
  plan.ensure_route(boat, position, at, phaseIdx)
end

local function steer(boat, session, at)
  local position = session.shipPosition
  if not position or not boat.routes then return false end
  return plan.step_boat(boat, position, at, batch.runner, boatByAccount)
end

local function poll_first_choice(boat, session, at)
  if not combat.needs_first_choice(session.combat) then return true end
  if at >= (boat.skillPollAt or 0) then
    boat.skillDeadline = boat.skillDeadline or (at + FIRST_CHOICE_TIMEOUT_SECONDS)
    assert(at < boat.skillDeadline, "first_choice_timeout:" .. boat.key)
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

local function enable_aim(session)
  local params = {
    accountKey = session.accountKey, entryId = session.entryId, businessId = catalog.BUSINESS_IDS.AUTO_AIM,
    platformQuery = { ok = true, hasCommodity = true, count = 1, isSimulated = true },
    trigger = "M4Soak",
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
      failure = "aim_failed:" .. tostring(reason)
      return
    end
    aimPending[session.accountKey] = { session = session, data = data }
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
  if not rampStart then return end
  if at < rampStart then return end
  local requested = stats.requested or 0
  local ramp = (bridge.store and bridge.store.persistent) and RAMP_SECONDS or 0.2
  local due = math.min(#aimQueue, 1 + math.floor((at - rampStart) * #aimQueue / ramp))
  while requested < due do
    requested = requested + 1
    enable_aim(aimQueue[requested])
  end
  stats.requested = requested
  if requested >= #aimQueue then aimQueue = nil end
end

local function start_aim_for_all(at)
  local sessions = registry.list_active_sessions(reg)
  local list = {}
  for _, session in ipairs(sessions) do
    if rosterSet[session.accountKey] and session.shipPosition and session.combat
      and not combat.is_sunk(session.combat) and not combat.needs_first_choice(session.combat) then
      list[#list + 1] = session
    end
  end
  assert(#list == ROBOT_COUNT, "aim_fleet_incomplete:" .. tostring(#list))
  aimRetries, aimPending = {}, {}
  aimQueue, stats.requested = list, 0
  aimStartedAt = at
  aimDeadline = at + AIM_TIMEOUT
  rampStart = at
  if #list > IMMEDIATE_AIM_FLEET_LIMIT then
    local governor = store.governor
    local quota = governor and type(governor.snapshot) == "function" and governor:snapshot(at).quota
    if quota then
      local reads = (quota.readLimit or math.huge) - quota.readsUsed
      local writesLeft = (quota.writeLimit or math.huge) - quota.writesUsed
      if math.min(reads, writesLeft) - quota.reserved < #list then
        rampStart = (quota.windowId + 1) * quota.windowSeconds
      end
      stats.aimWaitSeconds = math.max(0, rampStart - at)
      aimDeadline = aimDeadline + stats.aimWaitSeconds
    end
  end
  advance_aim(at)
  print(string.format("M4_SOAK AIM run=%s requested=%d wait=%.3f",
    runtime.banner.runId, stats.requested or 0, stats.aimWaitSeconds or 0))
end

local function queue_revive(boat, session, death, at)
  local spacing = REVIVE_SPACING[phaseIndex or 1] or 0.12
  local due = math.max(at, nextReviveAt or 0)
  nextReviveAt = due + spacing
  reviveQueue[#reviveQueue + 1] = {
    boat = boat, accountKey = session.accountKey, deathId = death.id,
    entryId = session.entryId, voyageId = session.voyageId, due = due,
  }
end

local function process_revive_queue(at)
  if #reviveQueue == 0 then return end
  local pending = {}
  for _, item in ipairs(reviveQueue) do
    if item.due <= at then
      local session = reg.sessionsByAccount[item.accountKey]
      local death = session and session.combat and session.combat.death
      if session and death and death.id == item.deathId then
        local operationId = string.format("%s:m4revive:%s", item.voyageId or "rev", item.deathId)
        local request = combat.build_ship_action(session.entryId, session.voyageId, operationId, {
          action = "revive", route = "revive_safe", deathId = death.id,
        }, session.connectionEpoch)
        if request then
          stats.reviveRequests = stats.reviveRequests + 1
          local result = submitIntent(runtime, session, request, at)
          if result and result.action == "rejected" then
            stats.reviveRejected = stats.reviveRejected + 1
            local reason = token(result.reason)
            reviveRejectReasons[reason] = (reviveRejectReasons[reason] or 0) + 1
          elseif result and result.message and result.message.accepted == false then
            stats.reviveRejected = stats.reviveRejected + 1
            local reason = token(result.message.reason)
            reviveRejectReasons[reason] = (reviveRejectReasons[reason] or 0) + 1
          end
        else
          stats.reviveRejected = stats.reviveRejected + 1
          reviveRejectReasons.revive_payload_invalid = (reviveRejectReasons.revive_payload_invalid or 0) + 1
        end
      end
    else
      pending[#pending + 1] = item
    end
  end
  reviveQueue = pending
end

local function submit_action(boat, session, intent, at, kind)
  local operationId = string.format("%s:m4%s:%d", session.voyageId or "voy", kind, (boat.actionSeq or 0) + 1)
  boat.actionSeq = (boat.actionSeq or 0) + 1
  local payload = combat.build_ship_action(session.entryId, session.voyageId, operationId, intent, session.connectionEpoch)
  if not payload then return nil end
  return submitIntent(runtime, session, payload, at)
end

local function try_repair(boat, session, at)
  local state = session.combat
  if not state or not state.hp or not state.maxHp or state.hp >= state.maxHp * 0.78 then return end
  if state.cooldowns and state.cooldowns.repair and at < state.cooldowns.repair then return end
  if at < nextRepairAt then return end
  nextRepairAt = at + REPAIR_INTERVAL
  boat.repairTriedAt = boat.repairTriedAt or 0
  if at - boat.repairTriedAt < 1.0 then return end
  boat.repairTriedAt = at
  stats.repairRequests = stats.repairRequests + 1
  local result = submit_action(boat, session, { action = "repair" }, at, "repair")
  local accepted = result and (result.accepted == true or (result.message and result.message.accepted == true))
  if accepted then
    stats.repairs = stats.repairs + 1
    bot_stat(session.accountKey).repairs = bot_stat(session.accountKey).repairs + 1
    bump("repairs", 1, at)
  else
    stats.repairRejected = stats.repairRejected + 1
    local reason = token(result and (result.reason or (result.message and result.message.reason)) or "no_result")
    repairRejectReasons[reason] = (repairRejectReasons[reason] or 0) + 1
  end
end

local function try_ignite_setup(boat, session, at)
  local state = session.combat
  if not state then return end
  local owned = state.ownedAmmo or {}
  local has5 = false
  for _, id in ipairs(owned) do
    if id == 5 then has5 = true break end
  end
  if has5 and not boat.ammoOwnedSeen then
    boat.ammoOwnedSeen = true
    stats.ammoObserved = stats.ammoObserved + 1
  end
  if state.ammoId == 5 and not boat.ammoSelectedSeen then
    boat.ammoSelectedSeen = true
    stats.selectObserved = stats.selectObserved + 1
  end
  if at < nextAmmoAt then return end
  if not has5 and at >= (boat.purchaseRetryAt or 0) then
    local entry = perBot[boat.key]
    if entry and entry.kills >= 1 then
      nextAmmoAt = at + AMMO_INTERVAL
      boat.purchaseRetryAt = at + AMMO_RETRY_SECONDS
      stats.purchaseRequests = stats.purchaseRequests + 1
      bump("purchaseRequests", 1, at)
      submit_action(boat, session, { action = "purchase_ammo", ammoId = 5 }, at, "buy")
    end
  elseif has5 and state.ammoId ~= 5 and at >= (boat.selectRetryAt or 0) then
    nextAmmoAt = at + AMMO_INTERVAL
    boat.selectRetryAt = at + AMMO_RETRY_SECONDS
    stats.selectRequests = stats.selectRequests + 1
    bump("selectRequests", 1, at)
    submit_action(boat, session, { action = "select_ammo", ammoId = 5 }, at, "sel")
  end
end

local function center_chest_active()
  for _, object in pairs(runtime.areaState.objects or {}) do
    if object.kind == "pickup" and object.item == "chest" and object.position
      and math.abs(object.position.x) <= 2 and math.abs(object.position.z) <= 2 then
      return object
    end
  end
  return nil
end

local function assign_chest_contest(at)
  if batch.chestContestAssigned or stats.chests > 0 then return end
  local candidates = {}
  for _, boat in ipairs(batch.mainBoats) do
    if not boat.dead and boat.arrived and boat.harborId == "harbor_south" and boat.park then
      candidates[#candidates + 1] = boat
    end
  end
  table.sort(candidates, function(a, b)
    local aDist = math.abs(math.abs(a.park.x) - 18)
    local bDist = math.abs(math.abs(b.park.x) - 18)
    if aDist ~= bDist then return aDist < bDist end
    return a.park.x < b.park.x
  end)
  if #candidates < 2 then return end
  local picked = {}
  for _, boat in ipairs(candidates) do
    if #picked == 0 and boat.park.x < 0 then
      picked[1] = boat
    elseif #picked == 1 and boat.park.x > 0 then
      picked[2] = boat
      break
    end
  end
  if #picked < 2 then return end
  batch.chestContestAssigned = true
  batch.chestContestUntil = at + 45
  for idx = 1, 2 do
    local boat = picked[idx]
    boat.chestTarget = { id = idx, x = CHEST_CONTEST_SLOTS[idx].x, z = CHEST_CONTEST_SLOTS[idx].z }
    boat.chestShotAt = 0
    boat.targetKey = nil
    boat.routes = nil
    boat.arrived = false
  end
end

local function step_chest_contest(boat, session, at)
  if not boat.chestTarget then return end
  if stats.chests > 0 or (batch.chestContestUntil and at >= batch.chestContestUntil) then
    boat.chestTarget = nil
    boat.targetKey = nil
    boat.routes = nil
    boat.arrived = false
    return
  end
  if not boat.arrived then return end
  if at < (boat.chestShotAt or 0) then return end
  local chest = center_chest_active()
  if not chest then
    boat.chestTarget = nil
    boat.targetKey = nil
    boat.routes = nil
    boat.arrived = false
    return
  end
  boat.chestShotAt = at + 2.2
  local operationId = string.format("%s:m4chest:%d", session.voyageId or "voy", (boat.actionSeq or 0) + 1)
  boat.actionSeq = (boat.actionSeq or 0) + 1
  local payload = combat.build_weapon_intent(session.entryId, session.voyageId, operationId, {
    weapon = "cannon",
    aimMode = "drag",
    target = { x = chest.position.x, y = chest.position.y or 1.2, z = chest.position.z },
  }, session.connectionEpoch)
  if payload then
    submitIntent(runtime, session, payload, at)
  end
end

local function spawn_next_main(at)
  if stats.spawnedMain >= ROBOT_COUNT then return end
  local target = WAVE_TARGETS[stats.waveIndex] or ROBOT_COUNT
  if stats.spawnedMain >= target then return end
  local inHarbor = 0
  for _, boat in ipairs(batch.mainBoats) do
    local session = reg.sessionsByAccount[boat.key]
    if session and session.shipPosition and fleetGeometry.in_harbor(scene, session.shipPosition) then
      inHarbor = inHarbor + 1
    end
  end
  local quota = math.min(SPAWN_PER_TICK, target - stats.spawnedMain, math.max(0, SPAWN_WINDOW - inHarbor))
  for _ = 1, quota do
    local index = stats.spawnedMain + 1
    local botId = string.format("soak_%03d", index)
    local result = batch.runner:spawn_bot(botId)
    if not result.ok then error("spawn_failed:" .. tostring(result.reason)) end
    local accountKey = result.identity.accountKey
    local boat = {
      key = accountKey, botId = botId, index = index, lane = index - 1, refresh = at, wp = 1,
      arrived = false, outside = false, operated = false, departedOnce = false,
    }
    batch.boats[#batch.boats + 1] = boat
    batch.mainBoats[#batch.mainBoats + 1] = boat
    boatByAccount[accountKey] = boat
    rosterSet[accountKey] = true
    rosterIds[#rosterIds + 1] = accountKey
    perBot[accountKey] = { fires = 0, hullHits = 0, kills = 0, deaths = 0, respawns = 0, repairs = 0 }
    stats.spawnedMain = index
    soak:register_bot(accountKey, at)
  end
end

local function spawn_reserves(at)
  if stats.reservesSpawned >= RESERVE_COUNT then return end
  if at < (batch.nextReserveAt or 0) then return end
  batch.nextReserveAt = at + 0.5
  local index = stats.reservesSpawned + 1
  local botId = string.format("soak_r%02d", index)
  local result = batch.runner:spawn_bot(botId)
  if result.ok then
    local boat = {
      key = result.identity.accountKey, botId = botId, index = ROBOT_COUNT + index, reserve = true,
      refresh = at, wp = 1, arrived = false, outside = false, operated = false, departedOnce = false,
    }
    batch.boats[#batch.boats + 1] = boat
    batch.reserveBoats[#batch.reserveBoats + 1] = boat
    boatByAccount[boat.key] = boat
    perBot[boat.key] = { fires = 0, hullHits = 0, kills = 0, deaths = 0, respawns = 0, repairs = 0 }
    stats.reservesSpawned = index
  else
    stats.reserveCapacityFull = (stats.reserveCapacityFull or 0) + 1
    batch.reserveBlocked = tostring(result.reason or "unknown")
    stats.reservesSpawned = RESERVE_COUNT
  end
end

local function note_milestone(at)
  if stats.formed8 == 0 and stats.departedMain >= 8 then stats.formed8 = at - started end
  if stats.formed32 == 0 and stats.departedMain >= 32 then stats.formed32 = at - started end
  if stats.formed64 == 0 and stats.departedMain >= 64 then stats.formed64 = at - started end
  if stats.formed100 == 0 and stats.departedMain >= 100 then stats.formed100 = at - started end
  while stats.waveIndex < #WAVE_TARGETS and stats.departedMain >= WAVE_TARGETS[stats.waveIndex] do
    stats.waveIndex = stats.waveIndex + 1
  end
end

local function drive_boat(boat, session, at, phaseIdx)
  assert(session, "roster_session_missing:" .. boat.key)
  if session.recoveryStatus == constants.RECOVERY_STATUS.FAILED then
    error("bot_session_failed:" .. boat.key)
  end
  local state = session.combat
  local death = state and state.death
  if death then
    if boat.deathId ~= death.id then
      boat.deathId = death.id
      boat.dead = true
      boat.deathSince = at
      boat.purchaseTried = false
      queue_revive(boat, session, death, at)
      reset_route(boat)
    end
    if phaseIdx == 4 and not boat.purchaseTried and at - (boat.deathSince or at) >= 1 then
      boat.purchaseTried = true
      stats.purchaseRequests = stats.purchaseRequests + 1
      bump("purchaseRequests", 1, at)
      submit_action(boat, session, { action = "purchase_ammo", ammoId = 2, deathId = death.id }, at, "sunkbuy")
    end
    return
  end
  if boat.deathId then
    boat.deathId = nil
    boat.dead = false
    stats.respawns = stats.respawns + 1
    bot_stat(boat.key).respawns = bot_stat(boat.key).respawns + 1
    bump("respawns", 1, at)
    reset_route(boat)
  end
  local position = session.shipPosition
  if not position then return end
  boat.entryId = session.entryId
  local outside = not fleetGeometry.in_harbor(scene, position)
  if outside ~= boat.outside then
    boat.outside = outside
    if not boat.reserve then
      if outside and batch.phase == "soaking" then
        soak:set_bot_harbor_state(boat.key, true, at)
      elseif not outside then
        soak:set_bot_harbor_state(boat.key, false, at)
      end
      if outside then
        if not boat.departedOnce then stats.departedMain = stats.departedMain + 1 end
        note_milestone(at)
        if boat.departedOnce then
          stats.redepartures = stats.redepartures + 1
          bump("redepartures", 1, at)
        end
        boat.departedOnce = true
        boat.operated = true
        stats.gateExits = stats.gateExits + 1
        bump("gateExits", 1, at)
      else
        stats.gateEntries = stats.gateEntries + 1
        bump("gateEntries", 1, at)
      end
    end
  end
  if not combat.needs_first_choice(state) then
    if phaseIdx >= 3 then
      try_repair(boat, session, at)
      try_ignite_setup(boat, session, at)
      if not batch.godlikeTransitStarted and (streaks[boat.key] or 0) >= bounty.GODLIKE_STREAK
        and boat.arrived and boat.slot and not boat.meleeRow and not boat.chestTarget then
        batch.godlikeTransitStarted = true
        boat.godlikeTransit = "in"
        boat.targetKey = nil
        boat.routes = nil
        boat.arrived = false
      end
    end
    if boat.godlikeTransit == "in" and boat.arrived then
      boat.godlikeTransit = nil
      boat.targetKey = nil
      boat.routes = nil
      boat.arrived = false
    end
    ensure_route(boat, session, at, phaseIdx)
    steer(boat, session, at)
    if boat.chestTarget then
      step_chest_contest(boat, session, at)
    end
  else
    poll_first_choice(boat, session, at)
  end
end

local function phase_of(elapsed)
  if elapsed < PHASE_ENDS[1] then return 1 end
  if elapsed < PHASE_ENDS[2] then return 2 end
  if elapsed < PHASE_ENDS[3] then return 3 end
  return 4
end

local function finish_window(at, eval)
  finalEval = eval
  batch.phase = "completed"
  local missingFire = #eval.missingFireSegments
  local missingHit = #eval.missingHitSegments
  local inactive = #eval.inactiveBotIds
  print(string.format("M4_SOAK WINDOW run=%s state=%s attempt=%d seconds=%.3f missingFire=%d missingHit=%d inactive=%d",
    runtime.banner.runId, eval.state, eval.attemptCount, at - (windowStart or at), missingFire, missingHit, inactive))
end

-- 100 份自瞄权益全部落盘后一次性生效，避免先启用者开火击沉后启用者的船。
local function flush_pending_aim()
  local pending = 0
  for _ in pairs(aimPending) do pending = pending + 1 end
  if pending == 0 or stats.enabled + pending < ROBOT_COUNT then return end
  for _, item in pairs(aimPending) do
    registry.update_progress_and_entitlements(reg, item.session.accountKey, item.data.confirmedProgress, item.data.entitlements)
    runtime:send_snapshot(item.session.accountKey)
    stats.enabled = stats.enabled + 1
  end
  aimPending = {}
end

local function start_window(at)
  local outsideCount = 0
  for _, boat in ipairs(batch.mainBoats) do
    local session = reg.sessionsByAccount[boat.key]
    if session and session.shipPosition and not fleetGeometry.in_harbor(scene, session.shipPosition) then
      outsideCount = outsideCount + 1
      soak:set_bot_harbor_state(boat.key, true, at)
    end
  end
  local eval = soak:evaluate(at)
  if not (eval.ok and eval.state == soakLib.STATES.RUNNING) then
    return false, string.format("state=%s outside=%d/%d", tostring(eval.state), outsideCount, ROBOT_COUNT)
  end
  windowStart = eval.windowStartSeconds
  phaseIndex = 1
  batch.phase = "soaking"
  print(string.format("M4_SOAK BEGIN run=%s attempt=%d windowStart=%.3f roster=%d capacity=%d",
    runtime.banner.runId, eval.attemptCount, windowStart, #rosterIds, registry.get_total_capacity(reg)))
  return true, eval
end

local function tick(at)
  if not batch or stopped or failure then return end
  refresh_voyage_owners()
  local currentPhase = phaseIndex or 1
  if batch.phase == "forming" then
    spawn_next_main(at)
    for _, boat in ipairs(batch.mainBoats) do
      local session = reg.sessionsByAccount[boat.key]
      drive_boat(boat, session, at, 1)
    end
    process_revive_queue(at)
    note_milestone(at)
    local allOut = stats.spawnedMain == ROBOT_COUNT and stats.departedMain == ROBOT_COUNT
    local allArrived = true
    for _, boat in ipairs(batch.mainBoats) do
      local session = reg.sessionsByAccount[boat.key]
      local state = session and session.combat
      if not state or state.death or not boat.outside or not boat.arrived or boat.routes == nil then
        allArrived = false
        break
      end
    end
    if allOut and allArrived then
      batch.phase = "formed"
      stats.formed = at - started
      print(string.format("M4_SOAK FORMED run=%s formed=%.3f out=%d lanes=%d",
        runtime.banner.runId, at - started, stats.departedMain, #batch.mainBoats))
    end
  elseif batch.phase == "formed" then
    for _, boat in ipairs(batch.mainBoats) do
      local session = reg.sessionsByAccount[boat.key]
      drive_boat(boat, session, at, 1)
    end
    process_revive_queue(at)
  elseif batch.phase == "arming" then
    advance_aim(at)
    flush_pending_aim()
    for _, boat in ipairs(batch.mainBoats) do
      local session = reg.sessionsByAccount[boat.key]
      drive_boat(boat, session, at, 1)
    end
    process_revive_queue(at)
    if stats.enabled >= ROBOT_COUNT then
      batch.phase = "ready"
      readyAt = at
      stats.formed = readyAt - started
      stats.aimSeconds = stats.aimSeconds or (readyAt - (aimStartedAt or readyAt))
      print(string.format("M4_SOAK READY run=%s formed=%.3f aimEnabled=%d aimWait=%.3f",
        runtime.banner.runId, readyAt - started, stats.enabled, stats.aimWaitSeconds or 0))
      local startedOk, reason = start_window(at)
      if not startedOk then error("soak_window_start_failed:" .. tostring(reason)) end
    elseif at >= aimDeadline then
      error("aim_timeout:enabled=" .. tostring(stats.enabled))
    end
  elseif batch.phase == "ready" then
    spawn_reserves(at)
    for _, boat in ipairs(batch.mainBoats) do
      local session = reg.sessionsByAccount[boat.key]
      drive_boat(boat, session, at, 1)
    end
    process_revive_queue(at)
  elseif batch.phase == "soaking" then
    spawn_reserves(at)
    local elapsed = at - windowStart
    local nextPhase = phase_of(elapsed)
    if elapsed >= 12 and not batch.chestContestAssigned and ROBOT_COUNT >= 100 then
      assign_chest_contest(at)
    end
    if nextPhase ~= currentPhase then
      phaseIndex = nextPhase
      print(string.format("M4_SOAK PHASE run=%s index=%d name=%s elapsed=%.3f",
        runtime.banner.runId, nextPhase, PHASE_NAMES[nextPhase], elapsed))
      if nextPhase == 2 then
        local marked = plan.mark_melee_row(batch.mainBoats, function(b)
          local s = reg.sessionsByAccount[b.key]
          return not b.dead and s and s.combat and not combat.is_sunk(s.combat)
        end)
        print(string.format("M4_SOAK MELEE_ROW run=%s marked=%d targetZ=%d",
          runtime.banner.runId, marked, MELEE_ROW_Z))
      end
    end
    local eval = soak:evaluate(at)
    if eval.ok and (eval.state == soakLib.STATES.COMPLETED_PASS or eval.state == soakLib.STATES.COMPLETED_FAIL) then
      finish_window(at, eval)
      return
    elseif eval.ok and eval.state == soakLib.STATES.WAITING_ASSEMBLY then
      error("soak_window_interrupted:attempt=" .. tostring(eval.attemptCount)
        .. ":interruptions=" .. tostring(eval.interruptionCount))
    end
    for _, boat in ipairs(batch.mainBoats) do
      local session = reg.sessionsByAccount[boat.key]
      drive_boat(boat, session, at, phaseIndex or 1)
    end
    process_revive_queue(at)
    eval = soak:evaluate(at)
    if eval.ok and (eval.state == soakLib.STATES.COMPLETED_PASS or eval.state == soakLib.STATES.COMPLETED_FAIL) then
      finish_window(at, eval)
    elseif eval.ok and eval.state == soakLib.STATES.WAITING_ASSEMBLY then
      error("soak_window_interrupted:attempt=" .. tostring(eval.attemptCount)
        .. ":interruptions=" .. tostring(eval.interruptionCount))
    end
  elseif batch.phase == "completed" then
    process_revive_queue(at)
  end
end

-- ===== 真实链路采集包裹 =====

local function handle_sunk(record, at)
  local victim = record.victim
  local victimKey = victim and victim.accountKey
  local attackerKey = record.attacker
  if victimKey and rosterSet[victimKey] then
    streaks[victimKey] = 0
    bot_stat(victimKey).deaths = bot_stat(victimKey).deaths + 1
  end
  if attackerKey and rosterSet[attackerKey] and attackerKey ~= victimKey then
    local streak = (streaks[attackerKey] or 0) + 1
    streaks[attackerKey] = streak
    stats.kills = stats.kills + 1
    if streak > stats.maxStreak then stats.maxStreak = streak end
    bot_stat(attackerKey).kills = bot_stat(attackerKey).kills + 1
    bump("kills", 1, at)
    if streak >= bounty.GODLIKE_STREAK and not godlikeDone[attackerKey] then
      godlikeDone[attackerKey] = true
      stats.godlikeEvents = stats.godlikeEvents + 1
      bump("godlike", 1, at)
    end
  end
end

local function handle_impact(impact, at)
  local shot = impact.shot
  if not shot then return end
  local attackerKey = shot.accountKey
  if not attackerKey or not rosterSet[attackerKey] then return end
  local victims = impact.victims or {}
  local ammo = shot.ammo
  for _, victim in ipairs(victims) do
    local targetKey = voyageOwner[victim.targetVoyageId]
    if targetKey == attackerKey then
      stats.selfHits = stats.selfHits + 1
    elseif targetKey and rosterSet[targetKey] then
      soak:record_hit({
        attackerBotId = attackerKey, targetBotId = targetKey, targetKind = "ship",
      }, at)
      stats.shipHits = stats.shipHits + 1
      bot_stat(attackerKey).hullHits = bot_stat(attackerKey).hullHits + 1
      bump("hits", 1, at)
      if ammo == "incendiary" then
        stats.igniteHits = stats.igniteHits + 1
        bump("igniteHits", 1, at)
      end
    else
      stats.nonRosterHits = stats.nonRosterHits + 1
    end
  end
end

local function handle_pickup(event, at)
  local object = event.object
  local item = object and object.item or event.item or "unknown"
  if item == "chest" then
    stats.chests = stats.chests + 1
    bump("chests", 1, at)
  elseif item == "bottle" then
    stats.bottles = stats.bottles + 1
    bump("bottles", 1, at)
  end
end

local function measured_battle(...)
  profile:ProfileBegin("M4.battle")
  local frame = advance(...)
  local ms = profile:ProfileEnd()
  battleMs[#battleMs + 1] = ms
  local segIndex = batch and batch.phase == "soaking" and segment_of(now()) or nil
  if segIndex then
    ensure_seg(segIndex)
    local list = segBattleMs[segIndex]
    list[#list + 1] = ms
  end
  if frame and batch and not stopped then
    local at = now()
    if frame.sunk then
      for _, record in ipairs(frame.sunk) do handle_sunk(record, at) end
    end
    if frame.impacts then
      for _, impact in ipairs(frame.impacts) do handle_impact(impact, at) end
    end
    if frame.pickups then
      for _, event in ipairs(frame.pickups) do handle_pickup(event, at) end
    end
    if frame.ticks then
      for _ = 1, #frame.ticks do
        stats.igniteTicks = stats.igniteTicks + 1
        bump("igniteTicks", 1, at)
      end
    end
  end
  return frame
end

local function observe_fire(instance, sender, intent, at, options)
  local result = submitIntent(instance, sender, intent, at, options)
  if not batch or stopped or failure then return result end
  local accountKey = sender and sender.accountKey
  if not accountKey then return result end
  local inRoster = rosterSet[accountKey] == true
  local boat = boatByAccount[accountKey]
  if type(intent) == "table" and intent.action ~= nil then return result end
  if not inRoster then return result end
  at = now()
  local receipt = result and result.action == "receipt" and result.message or nil
  if receipt and receipt.accepted == true then
    soak:record_fire({ botId = accountKey, accepted = true, operated = boat and boat.operated ~= false }, at)
    stats.firesAccepted = stats.firesAccepted + 1
    bot_stat(accountKey).fires = bot_stat(accountKey).fires + 1
    local salvo = receipt.salvo
    local count = salvo and #(salvo.inFlight or {}) or 0
    if salvo and salvo.weapon == "cannon" then
      stats.cannonShots = stats.cannonShots + count
      bump("cannon", count, at)
    elseif salvo and salvo.weapon == "torpedo" then
      stats.torpedoShots = stats.torpedoShots + count
      bump("torpedo", count, at)
    end
  elseif receipt and receipt.accepted == false then
    soak:record_fire({ botId = accountKey, accepted = false, operated = boat and boat.operated ~= false }, at)
    stats.firesRejected = stats.firesRejected + 1
    local reason = token(receipt.reason)
    fireRejectReasons[reason] = (fireRejectReasons[reason] or 0) + 1
  end
  return result
end

local function measured_step(instance, dt)
  profile:ProfileBegin("M4.step")
  if batch and not stopped and not failure then
    local at = now()
    local ok, err = pcall(tick, at)
    if not ok then
      failure = tostring(err)
      print("M4_SOAK FAILURE run=" .. tostring(runtime.banner.runId) .. " error=" .. token(failure))
    end
  end
  simulate(instance, dt)
  local ms = profile:ProfileEnd()
  stepMs[#stepMs + 1] = ms
  if batch and batch.phase == "soaking" then
    local segIndex = segment_of(now())
    if segIndex then
      ensure_seg(segIndex)
      local list = segStepMs[segIndex]
      list[#list + 1] = ms
    end
  end
end

-- ===== 清场与回执 =====

local function cleared_batch()
  if batch.phase ~= "stopped" then return false end
  local unresolved = {}
  for _, save in ipairs(bridge.store:list_unresolved_saves()) do unresolved[save.accountKey] = true end
  for _, boat in ipairs(batch.boats) do
    local status = batch.runner:get_bot_status(boat.key)
    if not status.ok or not status.bot or status.bot.phase ~= localBot.PHASES.DESTROYED
      or not status.residual or not status.residual.isClean
      or bridge.inFlightRecoveryEntries[boat.key] or unresolved[boat.key]
      or (boat.entryId and bridge.inFlightRecoveryEntries[boat.entryId])
      or bridge.store:pending_acquire_count(boat.key) > 0 then
      return false
    end
  end
  return true
end

local function current_eval()
  if finalEval then return finalEval end
  if soak then
    local eval = soak:evaluate(stopped or now())
    if eval.ok then return eval end
  end
  return nil
end

local function read_sample()
  local at = stopped or now()
  local eval = current_eval()
  local ships, outside = main.shipBody:list_ship_poses(), 0
  for _, ship in ipairs(ships) do
    if not fleetGeometry.in_harbor(scene, ship.position) then outside = outside + 1 end
  end
  local units = "unsampled"
  if stopped then
    local count = 0
    for _, unit in ipairs(world:GetDescendants()) do
      if type(unit.Name) == "string" and unit.Name:sub(1, #prefix) == prefix then count = count + 1 end
    end
    units = count
  end
  local occupied = reg.spawnPoints and registry.get_occupied_capacity(reg)
    or (type(reg.get_occupied_capacity) == "function" and reg:get_occupied_capacity() or 0)
  local totalCapacity = reg.spawnPoints and registry.get_total_capacity(reg)
    or (type(reg.get_total_capacity) == "function" and reg:get_total_capacity() or 0)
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
  local baseline = batch and batch.baselineOccupied or 0
  local cleaned = stopped and batch ~= nil and cleared_batch() and occupied == baseline and #ships <= baseline
    and units == #ships and botLeases == 0 and listeners == 0 and writes.writing == 0 and inFlight == 0
    and pendingSaves == 0 and pendingAcquires == 0
    and #unresolved == 0 and not next(runtime.areaState.shotsBySalvo)
  local firesAccepted, shipHits, missingFire, missingHit, inactive = stats.firesAccepted, stats.shipHits, 0, 0, 0
  local segmentsOk, segmentsClosed = 0, 0
  local activeRosterCount = 0
  if eval then
    activeRosterCount = eval.activeRosterIds and #eval.activeRosterIds or 0
    missingFire = eval.missingFireSegments and #eval.missingFireSegments or 0
    missingHit = eval.missingHitSegments and #eval.missingHitSegments or 0
    inactive = eval.inactiveBotIds and #eval.inactiveBotIds or 0
    if eval.segments then
      for index = 1, SEGMENT_COUNT do
        local seg = eval.segments[index]
        if seg then
          if seg.acceptedFires > 0 and seg.shipToShipHits > 0 then segmentsOk = segmentsOk + 1 end
          if seg.acceptedFires > 0 or seg.shipToShipHits > 0 then segmentsClosed = segmentsClosed + 1 end
        end
      end
    end
  end
  local firedBots = 0
  for _, boat in ipairs(batch and batch.mainBoats or {}) do
    local entry = perBot[boat.key]
    if entry and entry.fires > 0 then firedBots = firedBots + 1 end
  end
  local operatedBots = eval and eval.state ~= soakLib.STATES.RUNNING and eval.state ~= soakLib.STATES.WAITING_ASSEMBLY
    and (ROBOT_COUNT - inactive) or firedBots
  local stepP95, stepMax = p95_pair(stepMs)
  local battleP95, battleMax = p95_pair(battleMs)
  local alive, outsideMain = 0, 0
  if batch then alive, outsideMain = fleet_counts() end
  local curSegment = 0
  if windowStart then
    local elapsed = (stopped or at) - windowStart
    if elapsed >= 0 then curSegment = math.min(SEGMENT_COUNT, math.floor(elapsed / SEGMENT_SECONDS) + 1) end
  end
  local fields = {
    "M4_SOAK", "run=" .. runtime.banner.runId,
    "phase=" .. tostring(batch and batch.phase or "idle"),
    "error=" .. token(failure or "none"),
    "state=" .. tostring(eval and eval.state or "none"),
    "attempt=" .. tostring(eval and eval.attemptCount or 0),
    "interruptions=" .. tostring(eval and eval.interruptionCount or 0),
    "windowStart=" .. string.format("%.3f", windowStart or 0),
    "elapsed=" .. string.format("%.3f", windowStart and ((stopped or at) - windowStart) or 0),
    "remaining=" .. string.format("%.3f", eval and eval.remainingSeconds or WINDOW_SECONDS),
    "segment=" .. tostring(curSegment),
    "segmentsOk=" .. tostring(segmentsOk), "segmentsClosed=" .. tostring(segmentsClosed),
    "missingFire=" .. tostring(missingFire), "missingHit=" .. tostring(missingHit),
    "inactiveBots=" .. tostring(inactive), "operatedBots=" .. tostring(operatedBots),
    "firedBots=" .. tostring(firedBots), "roster=" .. tostring(#rosterIds),
    "activeRoster=" .. tostring(activeRosterCount),
    "fires=" .. tostring(firesAccepted), "firesRejected=" .. tostring(stats.firesRejected),
    "cannon=" .. tostring(stats.cannonShots), "torpedo=" .. tostring(stats.torpedoShots),
    "shipHits=" .. tostring(shipHits), "selfHits=" .. tostring(stats.selfHits),
    "nonRosterHits=" .. tostring(stats.nonRosterHits),
    "igniteHits=" .. tostring(stats.igniteHits), "igniteTicks=" .. tostring(stats.igniteTicks),
    "respawns=" .. tostring(stats.respawns), "redepartures=" .. tostring(stats.redepartures),
    "reviveReq=" .. tostring(stats.reviveRequests), "reviveRejected=" .. tostring(stats.reviveRejected),
    "repairs=" .. tostring(stats.repairs), "repairReq=" .. tostring(stats.repairRequests),
    "repairRejected=" .. tostring(stats.repairRejected),
    "purchaseReq=" .. tostring(stats.purchaseRequests), "selectReq=" .. tostring(stats.selectRequests),
    "ammoOwned=" .. tostring(stats.ammoObserved), "ammoSelected=" .. tostring(stats.selectObserved),
    "chests=" .. tostring(stats.chests), "bottles=" .. tostring(stats.bottles),
    "kills=" .. tostring(stats.kills), "maxStreak=" .. tostring(stats.maxStreak),
    "godlike=" .. tostring(stats.godlikeEvents),
    "gateIn=" .. tostring(stats.gateEntries), "gateOut=" .. tostring(stats.gateExits),
    "enabled=" .. tostring(stats.enabled),
    "spawned=" .. tostring(stats.spawnedMain), "departed=" .. tostring(stats.departedMain),
    "reserves=" .. tostring(stats.reservesSpawned), "reserveBlocked=" .. token(batch and batch.reserveBlocked or "none"),
    "formed8=" .. string.format("%.3f", stats.formed8), "formed32=" .. string.format("%.3f", stats.formed32),
    "formed64=" .. string.format("%.3f", stats.formed64), "formed100=" .. string.format("%.3f", stats.formed100),
    "formed=" .. string.format("%.3f", stats.formed),
    "aimWait=" .. string.format("%.3f", stats.aimWaitSeconds or 0),
    "alive=" .. tostring(alive), "outside=" .. tostring(outsideMain),
    "capacity=" .. tostring(totalCapacity), "capacityMode=" .. capacityMode,
    "observer=" .. token(observerAccount),
    "stepN=" .. tostring(#stepMs), "stepP95=" .. string.format("%.3f", stepP95),
    "stepMax=" .. string.format("%.3f", stepMax),
    "battleN=" .. tostring(#battleMs), "battleP95=" .. string.format("%.3f", battleP95),
    "battleMax=" .. string.format("%.3f", battleMax),
    "cleaned=" .. tostring(cleaned == true),
    "ships=" .. tostring(#ships), "units=" .. tostring(units), "occupied=" .. tostring(occupied),
    "inFlight=" .. tostring(inFlight), "botLeases=" .. tostring(stopped and botLeases or "unsampled"),
    "listeners=" .. tostring(listeners), "pending=" .. tostring(pendingSaves),
    "pendingAcquires=" .. tostring(pendingAcquires), "unresolved=" .. tostring(#unresolved),
    "writing=" .. tostring(writes.writing),
    "fireReject=" .. summarize_reasons(fireRejectReasons):sub(1, 120),
    "repairReject=" .. summarize_reasons(repairRejectReasons):sub(1, 120),
    "reviveReject=" .. summarize_reasons(reviveRejectReasons):sub(1, 120),
    "allSegmentsFireHit=" .. tostring(eval ~= nil and eval.state == soakLib.STATES.COMPLETED_PASS),
  }
  local line = table.concat(fields, " ")
  if cleaned then
    finalSample = line
    print("M4_SOAK RESULT " .. line)
    batch.phase = "stoppedClean"
  end
  return line
end

function probe.start(targetBots, targetWindowSeconds)
  assert(not batch and not stopped, "M4 soak 已启动")
  local wantBots = math.floor(tonumber(targetBots) or DEFAULT_ROBOT_COUNT)
  assert(wantBots >= 8 and wantBots <= 100, "invalid_target_bots")
  ROBOT_COUNT = wantBots
  RESERVE_COUNT = wantBots >= 100 and DEFAULT_RESERVE_COUNT or 0
  TOTAL_SLOTS = 1 + ROBOT_COUNT + RESERVE_COUNT
  if targetWindowSeconds and tonumber(targetWindowSeconds) then
    WINDOW_SECONDS = math.max(10, math.floor(tonumber(targetWindowSeconds)))
  else
    WINDOW_SECONDS = soakLib.WINDOW_DURATION_SECONDS
  end
  if ROBOT_COUNT < 100 then
    WAVE_TARGETS = { math.min(8, ROBOT_COUNT), ROBOT_COUNT }
  else
    WAVE_TARGETS = { 8, 32, 64, 100 }
  end
  -- 关测模式下主入口 botRunner 默认 autoAutonomous=true，会自行拉起 bot_auto_1 并攻击名册机器人。
  -- 先停用并销毁它，保证 100+10 名册机器人是场上唯一的本地机器人来源。
  if main.botRunner and type(main.botRunner.stop) == "function" then
    main.botRunner.autoAutonomous = false
    main.botRunner.autoDrill = false
    main.botRunner:stop()
  end
  local runner = runnerLib.new(main, { testEnabled = true, logRosterOnChange = false })
  assert(runner.enabled, runner.gateReason or "bot_runner_disabled")
  local needBotSlots = ROBOT_COUNT + RESERVE_COUNT
  local release = registry.open_bot_slots(reg, needBotSlots)
  capacityMode = "open_bot_slots_" .. tostring(needBotSlots)
  if not release then
    release = registry.open_bot_slots(reg, registry.get_total_capacity(reg))
    assert(release, "bot_slots_unavailable")
    local spawn = reg.spawnPoints[#reg.spawnPoints]
    assert(spawn, "spawn_point_missing")
    spawn.botSlots = math.max(0, TOTAL_SLOTS - registry.get_total_capacity(reg))
    capacityMode = "router_bot_slots_" .. tostring(TOTAL_SLOTS)
  end
  soak = soakLib.new({ requiredBotCount = ROBOT_COUNT })
  reviveQueue, nextReviveAt, nextRepairAt, nextAmmoAt = {}, 0, 0, 0
  local baselineOccupied = 0
  for _, session in ipairs(registry.list_active_sessions(reg)) do
    if session.actorKind == constants.ACTOR_KINDS.PLAYER then
      baselineOccupied = baselineOccupied + 1
    end
  end
  batch = {
    runner = runner, release = release, boats = {}, mainBoats = {}, reserveBoats = {},
    layout = plan.new_layout(),
    phase = "forming", baselineOccupied = baselineOccupied,
  }
  for _, session in ipairs(registry.list_active_sessions(reg)) do
    if session.actorKind == constants.ACTOR_KINDS.PLAYER then
      observerAccount = session.accountKey
      break
    end
  end
  started = now()
  print(string.format("M4_SOAK LOADED run=%s capacity=%d mode=%s observer=%s",
    runtime.banner.runId, registry.get_total_capacity(reg), capacityMode, token(observerAccount)))
  runtime.hooks.onSimulationStep = function(instance, dt)
    runtime.hooks.onSimulationStep = measured_step
    simulate(instance, dt)
  end
  battle.advance = measured_battle
  runtime.submit_weapon_intent = observe_fire
  return probe.read()
end

function probe.arm()
  assert(batch and not stopped and not failure, "探针未启动或已停止")
  if batch.phase == "soaking" or batch.phase == "completed" then return probe.read() end
  assert(batch.phase == "formed" or batch.phase == "arming" or batch.phase == "ready", "尚未完成集结")
  if batch.phase == "formed" then
    batch.phase = "arming"
    start_aim_for_all(now())
  end
  return probe.read()
end

function probe.begin()
  assert(batch and not stopped and not failure, "探针未启动或已停止")
  if batch.phase == "soaking" or batch.phase == "completed" then return probe.read() end
  assert(batch.phase == "ready", "未完成集结或自瞄未开启")
  local startedOk, reason = start_window(now())
  assert(startedOk, "soak 窗口未启动:" .. tostring(reason))
  return probe.read()
end

function probe.stop()
  if batch and not stopped then
    stopped = now()
    if not finalEval and soak then
      local eval = soak:evaluate(stopped)
      if eval.ok then finalEval = eval end
    end
    if bridge.setLoadReadPhase then bridge.setLoadReadPhase("cleanup") end
    aimQueue, aimRetries, aimPending = nil, {}, {}
    runtime.hooks.onSimulationStep, battle.advance = simulate, advance
    runtime.submit_weapon_intent = submitIntent
    for _, boat in ipairs(batch.mainBoats) do
      soak:remove_bot(boat.key, stopped, "soak_stop")
    end
    batch.phase = "stopped"
    batch.runner:stop()
    batch.release()
  end
  return probe.read()
end

function probe.read()
  return finalSample or read_sample()
end

function probe.segment(index)
  local i = tonumber(index) or 0
  if i < 1 or i > SEGMENT_COUNT then return "M4_SEG error=invalid_index" end
  local eval = current_eval()
  local soakSeg = eval and eval.segments and eval.segments[i] or { acceptedFires = 0, rejectedFires = 0, shipToShipHits = 0, nonShipHits = 0 }
  local extra = ensure_seg(i)
  local startAt = windowStart and (windowStart + (i - 1) * SEGMENT_SECONDS) or 0
  local endAt = windowStart and (windowStart + i * SEGMENT_SECONDS) or 0
  local stepP95, stepMax = p95_pair(segStepMs[i] or {})
  local battleP95, battleMax = p95_pair(segBattleMs[i] or {})
  local fields = {
    "M4_SEG", "run=" .. runtime.banner.runId, "index=" .. tostring(i),
    "start=" .. string.format("%.3f", startAt), "end=" .. string.format("%.3f", endAt),
    "acceptedFires=" .. tostring(soakSeg.acceptedFires or 0),
    "rejectedFires=" .. tostring(soakSeg.rejectedFires or 0),
    "shipHits=" .. tostring(soakSeg.shipToShipHits or 0),
    "nonShipHits=" .. tostring(soakSeg.nonShipHits or 0),
    "cannon=" .. tostring(extra.cannon or 0), "torpedo=" .. tostring(extra.torpedo or 0),
    "hits=" .. tostring(extra.hits or 0),
    "respawns=" .. tostring(extra.respawns or 0), "redepartures=" .. tostring(extra.redepartures or 0),
    "repairs=" .. tostring(extra.repairs or 0),
    "igniteHits=" .. tostring(extra.igniteHits or 0), "igniteTicks=" .. tostring(extra.igniteTicks or 0),
    "chests=" .. tostring(extra.chests or 0), "bottles=" .. tostring(extra.bottles or 0),
    "kills=" .. tostring(extra.kills or 0), "godlike=" .. tostring(extra.godlike or 0),
    "gateIn=" .. tostring(extra.gateEntries or 0), "gateOut=" .. tostring(extra.gateExits or 0),
    "purchaseReq=" .. tostring(extra.purchaseRequests or 0), "selectReq=" .. tostring(extra.selectRequests or 0),
    "stepN=" .. tostring(#(segStepMs[i] or {})), "stepP95=" .. string.format("%.3f", stepP95),
    "stepMax=" .. string.format("%.3f", stepMax),
    "battleN=" .. tostring(#(segBattleMs[i] or {})), "battleP95=" .. string.format("%.3f", battleP95),
    "battleMax=" .. string.format("%.3f", battleMax),
  }
  return table.concat(fields, " ")
end

function probe.detail(page)
  local pageSize = 10
  local pageIndex = math.max(1, math.floor(tonumber(page) or 1))
  local pages = math.ceil(#batch.mainBoats / pageSize)
  if pageIndex > pages then return "M4_DETAIL error=page_out_of_range pages=" .. tostring(pages) end
  local tokens = {}
  local first = (pageIndex - 1) * pageSize + 1
  local last = math.min(#batch.mainBoats, pageIndex * pageSize)
  for index = first, last do
    local boat = batch.mainBoats[index]
    local entry = perBot[boat.key] or {}
    tokens[#tokens + 1] = string.format("%d:%d/%d/%d/%d/%d/%d/%s",
      index, entry.fires or 0, entry.hullHits or 0, entry.kills or 0, entry.deaths or 0,
      entry.respawns or 0, entry.repairs or 0, tostring(boat.operated == true))
  end
  return table.concat({
    "M4_DETAIL", "run=" .. runtime.banner.runId, "page=" .. tostring(pageIndex),
    "pages=" .. tostring(pages), "total=" .. tostring(#batch.mainBoats),
    "fields=idx:fires/hits/kills/deaths/respawns/repairs/operated",
    "rows=" .. table.concat(tokens, "|"),
  }, " ")
end

probe._plan = plan
main.m4Soak600Probe = probe
return probe.read()
