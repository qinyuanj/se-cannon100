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
local ballistics = require("common.domain.ballistics")
local shipStats = require("common.domain.ship_stats")
local projectile = require("server.rules.projectile")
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
-- 甲乙沿用已验证的西南/东南射线：炮口到宝箱约 21.2m，仍在默认主炮 25m 射程内；
-- 双船间距 30m 超过主炮自瞄粗筛，避免自动瞄准互射造成两船主炮冷却错相。
local CHEST_CONTEST_SLOTS = {
  { x = -15, z = -15 },
  { x = 15, z = -15 },
}
local CHEST_APPROACH_METERS = 40
local POSE_APPROACH_TOLERANCE = 0.5
local POSE_ARRIVE_TOLERANCE = 0.25
local CHEST_CONTEST_TOLERANCE = 0.08
local GATE_PROBE_STAND_METERS = 12
local HUNTER_CIRCLE_CENTER = { x = 0, z = 118 }
local HUNTER_CIRCLE_RADIUS = 8
local HUNTER_KEEPALIVE = 0.1
local SCENARIO_STAGE_TIMEOUT = 90
local TREE_OCCLUSION_ANCHOR = { x = -10, z = -20 }
-- 十杀对局放在东港外东北侧的安静海域：距最近泊位 69m 以上（超出 60m 鱼雷自瞄范围），
-- 距东港闸门约 73m；甲为进攻船（保持自瞄+副炮补射），乙为受击船（通过正式权益账本关自瞄）。
-- 两船均取东港 1 号门北侧泊位，去程与复活出港航线都留在八角港界外侧，不擦固定岩岸。
local GODLIKE_DUEL = {
  ACE = { x = 225, z = 74 },
  VICTIM = { x = 225, z = 60 },
  START_DELAY = 2,
  MIN_ELAPSED = 3,
}

local scene = seaMap.get_scene()
local sea = scene.sea
local mapX, mapZ = (sea.minX + sea.maxX) / 2, (sea.minZ + sea.maxZ) / 2
local centerChestTarget
for _, island in ipairs(scene.islands or {}) do
  if island.chest and (island.key == "center"
    or (math.abs(island.center.x) < 1e-6 and math.abs(island.center.z) < 1e-6)) then
    centerChestTarget = { x = island.chest.x, y = island.chest.y, z = island.chest.z }
    break
  end
end
assert(centerChestTarget, "center_chest_missing")

local harborInfo = {}
for _, harbor in ipairs(scene.harbors) do
  local info = { harbor = harbor, inner = {}, outer = {} }
  for _, gate in ipairs(harbor.gates) do
    local gx, gz = (gate.a.x + gate.b.x) / 2, (gate.a.z + gate.b.z) / 2
    local dx, dz = gx - harbor.center.x, gz - harbor.center.z
    local len = math.sqrt(dx * dx + dz * dz)
    local item = { name = gate.name, x = gx, z = gz, ox = dx / len, oz = dz / len }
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
  CHEST_CONTEST_SLOTS = CHEST_CONTEST_SLOTS,
  GODLIKE_DUEL_ACE = GODLIKE_DUEL.ACE,
  GODLIKE_DUEL_VICTIM = GODLIKE_DUEL.VICTIM,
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

-- 满阶船的炮口相对船心约有 1.8m 水平偏移。基准试射点是炮口投影而非船心，
-- 用正式弹道反推船位，确保实机发炮时炮口落在文档标定位置。
function plan.chest_firing_pose(ship, anchor, target, headingDeg, at)
  if type(ship) ~= "table" or type(anchor) ~= "table" or type(target) ~= "table" then
    return nil
  end
  local heading = tonumber(headingDeg) or 0
  local firedAt = tonumber(at) or 0
  local y = sea and sea.y or 0
  local intent = { weapon = "cannon", aimMode = "drag", target = target }
  local position = { x = anchor.x, y = y, z = anchor.z }
  for _ = 1, 6 do
    local preview = ballistics.project(ship, { position = position, headingDeg = heading }, intent, firedAt)
    if not preview or not preview.salvo or not preview.salvo.origin then return nil end
    local origin = preview.salvo.origin
    local dx, dz = anchor.x - origin.x, anchor.z - origin.z
    position = { x = position.x + dx, y = y, z = position.z + dz }
    if math.abs(dx) < 1e-9 and math.abs(dz) < 1e-9 then break end
  end
  local final = ballistics.project(ship, { position = position, headingDeg = heading }, intent, firedAt)
  if not final or not final.salvo then return nil end
  local origin = final.salvo.origin
  if math.abs(origin.x - anchor.x) > 1e-6 or math.abs(origin.z - anchor.z) > 1e-6 then
    return nil
  end
  return {
    position = position,
    headingDeg = heading,
    origin = { x = origin.x, y = origin.y, z = origin.z },
    target = final.salvo.target,
    requestedDistance = final.requestedDistance,
    range = final.range,
    side = final.salvo.side,
    scale = final.salvo.scale,
  }
end

function plan.same_batch_contestants(shots, pickupEvent, tolerance)
  local object = type(pickupEvent) == "table" and (pickupEvent.object or pickupEvent.target) or nil
  local eventTime = type(pickupEvent) == "table" and pickupEvent.time or nil
  if type(shots) ~= "table" or type(object) ~= "table"
    or object.id == nil or object.batch == nil or type(eventTime) ~= "number" then
    return {}
  end
  local limit = type(tolerance) == "number" and math.abs(tolerance) or 0.05
  local seen, contestants = {}, {}
  for _, shot in ipairs(shots) do
    if type(shot) == "table" and shot.accountKey ~= nil
      and shot.chestId == object.id and shot.chestBatch == object.batch
      and type(shot.impactAt) == "number"
      and math.abs(shot.impactAt - eventTime) <= limit
      and not seen[shot.accountKey] then
      seen[shot.accountKey] = true
      contestants[#contestants + 1] = shot.accountKey
    end
  end
  table.sort(contestants)
  return contestants
end

function plan.impact_progress(impact)
  local salvo = impact and impact.shot and impact.shot.salvo
  local point = impact and impact.position
  if type(salvo) ~= "table" or type(point) ~= "table" then return 0 end
  local origin, target = salvo.origin, salvo.target
  if type(origin) ~= "table" or type(target) ~= "table" then return 0 end
  local dx, dz = target.x - origin.x, target.z - origin.z
  local lengthSquared = dx * dx + dz * dz
  if lengthSquared <= 1e-12 then return 0 end
  local ratio = ((point.x - origin.x) * dx + (point.z - origin.z) * dz) / lengthSquared
  return math.max(0, math.min(1, ratio))
end

function plan.gate_probe_pose(ship, harbor, descriptor, at)
  if type(descriptor) ~= "table" then return nil end
  local x, z = tonumber(descriptor.x), tonumber(descriptor.z)
  local ox, oz = tonumber(descriptor.ox), tonumber(descriptor.oz)
  if not (x and z and ox and oz) then return nil end
  local length = math.sqrt(ox * ox + oz * oz)
  if length <= 1e-9 then return nil end
  ox, oz = ox / length, oz / length
  local y = sea and sea.y or 0
  local stand = {
    x = x + ox * GATE_PROBE_STAND_METERS,
    y = y,
    z = z + oz * GATE_PROBE_STAND_METERS,
  }
  local target = {
    x = x - ox * GATE_PROBE_STAND_METERS,
    y = y,
    z = z - oz * GATE_PROBE_STAND_METERS,
  }
  local headingDeg = math.deg(math.atan(-ox, -oz))
  local pose = plan.chest_firing_pose(ship, stand, target, headingDeg, at)
  if not pose then return nil end
  pose.stand = stand
  pose.target = target
  pose.harborId = harbor and harbor.id
  pose.gateName = descriptor.name
  return pose
end

function plan.gate_scenario_score(park, descriptor)
  if type(park) ~= "table" or type(descriptor) ~= "table" then return 1000 end
  local gx = tonumber(descriptor.x) or 0
  local gz = tonumber(descriptor.z) or 0
  local ox = tonumber(descriptor.ox) or 0
  local oz = tonumber(descriptor.oz) or 0
  local standX = gx + ox * GATE_PROBE_STAND_METERS
  local standZ = gz + oz * GATE_PROBE_STAND_METERS
  local dx, dz = park.x - standX, park.z - standZ
  return math.sqrt(dx * dx + dz * dz)
end

function plan.duel_route(slot, target)
  if type(target) ~= "table" then return {} end
  if type(slot) == "table" and slot.gateIndex == 2 then
    return {
      { x = 185, z = -48 },
      { x = 240, z = -24 },
      { x = target.x, z = target.z },
    }
  end
  return { { x = target.x, z = target.z } }
end

function plan.duel_depart_route(slot, harborId, target)
  if type(target) ~= "table" or type(slot) ~= "table" then return {} end
  if harborId == slot.harborId then
    local routes = { slot.gate, slot.gateExit }
    for _, point in ipairs(plan.duel_route(slot, target)) do routes[#routes + 1] = point end
    return routes
  end
  local info = harborInfo[harborId]
  if not info then return {} end
  local bestGate, bestScore
  for _, gate in ipairs(info.inner) do
    local exitPt = gate_exit(gate)
    local dx, dz = target.x - exitPt.x, target.z - exitPt.z
    local score = dx * dx + dz * dz
    if not bestScore or score < bestScore then
      bestGate, bestScore = gate, score
    end
  end
  if not bestGate then return {} end
  local exitPt = gate_exit(bestGate)
  local routes = {
    { x = bestGate.x, z = bestGate.z },
    { x = exitPt.x, z = exitPt.z },
  }
  if harborId == "harbor_south" then
    routes[#routes + 1] = { x = 240, z = -24 }
  end
  routes[#routes + 1] = { x = target.x, z = target.z }
  return routes
end

function plan.duel_stations_ready(ace, victim, acePosition, victimPosition)
  local function near(position, target)
    if type(position) ~= "table" then return false end
    local dx = (tonumber(position.x) or math.huge) - target.x
    local dz = (tonumber(position.z) or math.huge) - target.z
    return dx * dx + dz * dz <= 4.0 * 4.0
  end
  if type(ace) ~= "table" or type(victim) ~= "table" then return false end
  if ace.dead or ace.deathId or victim.dead or victim.deathId then return false end
  if ace.godlikeTransit or ace.godlikeTransitDone or victim.godlikeTransit then return false end
  return ace.targetKey == "duel:ace" and victim.targetKey == "duel:victim"
    and near(acePosition, GODLIKE_DUEL.ACE)
    and near(victimPosition, GODLIKE_DUEL.VICTIM)
end

function plan.duel_isolation_accounts(boats, aceKey, victimKey)
  local keys = {}
  for _, boat in ipairs(boats or {}) do
    if type(boat) == "table" and boat.key ~= nil and boat.key ~= aceKey and boat.key ~= victimKey
      and not boat.reserve and boat.harborId == "harbor_east" then
      keys[#keys + 1] = boat.key
    end
  end
  table.sort(keys, function(first, second) return tostring(first) < tostring(second) end)
  return keys
end

function plan.hunt_target(sceneArg, ship, pose, candidates, selfKey, at)
  if not (sceneArg and ship and pose and pose.position and candidates) then return nil end
  local now = tonumber(at) or 0
  local best, bestHp, bestDist = nil, math.huge, math.huge
  for _, item in ipairs(candidates) do
    if type(item) == "table" and item.accountKey ~= nil and item.accountKey ~= selfKey
      and type(item.shipPosition) == "table" and type(item.combat) == "table" then
      local state = item.combat
      local position = item.shipPosition
      if not combat.is_sunk(state) and not combat.needs_first_choice(state)
        and not fleetGeometry.in_harbor(sceneArg, position)
        and not (state.shieldUntil and now < state.shieldUntil) then
        local target = { x = position.x, y = sceneArg.sea.y, z = position.z }
        local preview = ballistics.project(ship, {
          position = pose.position,
          headingDeg = pose.headingDeg or 0,
        }, { weapon = "cannon", aimMode = "drag", target = target }, now)
        if preview and preview.requestedDistance <= preview.range then
          local hp = type(state.hp) == "number" and state.hp or math.huge
          local dx, dz = position.x - pose.position.x, position.z - pose.position.z
          local distSquared = dx * dx + dz * dz
          if not best or hp < bestHp
            or (hp == bestHp and (distSquared < bestDist
              or (distSquared == bestDist and tostring(item.accountKey) < tostring(best.accountKey)))) then
            best = {
              accountKey = item.accountKey,
              position = target,
              hp = state.hp,
              distance = math.sqrt(distSquared),
              preview = preview,
            }
            bestHp, bestDist = hp, distSquared
          end
        end
      end
    end
  end
  return best
end

function plan.revive_accepted(result)
  if type(result) ~= "table" then return false end
  if result.action == "receipt" or result.action == "replay" then
    return type(result.message) == "table" and result.message.accepted == true
  end
  if result.accepted ~= nil then return result.accepted == true end
  return false
end

-- 复活受理回调在重生替换 sessionsByAccount 前写入提交时 session 的 weaponReceipts，
-- 轮询同时保留新旧引用，避免异步写入恰好落在重生同帧时丢掉受理回执。
function plan.pending_revive_receipt(currentSession, originSession, operationId)
  local function lookup(session)
    local receipts = type(session) == "table" and session.weaponReceipts or nil
    if type(receipts) ~= "table" then return nil end
    return receipts[operationId]
  end
  local current = lookup(currentSession)
  if type(current) == "table" then return current end
  local origin = lookup(originSession)
  if type(origin) == "table" then return origin end
  if current ~= nil then return current end
  return origin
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
  boat.firingPose = nil
  boat.arriveTolerance = nil
  boat.waypointTolerance = nil
  boat.godlikeTransit = nil
  boat.scenarioRole = nil
  boat.hunterActive = nil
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
  boat.arriveTolerance = nil
  boat.waypointTolerance = nil
  return slot
end

function plan.ensure_route(boat, position, at, phaseIdx)
  if not boat or not position then return end
  if boat.firingPose then
    local desiredKey = "pose:" .. tostring(boat.firingPose.id or "1")
    if boat.targetKey == desiredKey and boat.routes then return end
    release_gate_lock(boat)
    boat.targetKey = desiredKey
    local pose = boat.firingPose.pose
    local destination = pose and pose.position or boat.firingPose
    local heading = pose and (pose.headingDeg or 0) or 0
    local yaw = math.rad(heading)
    local forwardX, forwardZ = math.sin(yaw), math.cos(yaw)
    local lead = boat.firingPose.lead or CHEST_APPROACH_METERS
    boat.routes = {
      { x = destination.x - forwardX * lead, z = destination.z - forwardZ * lead },
      { x = destination.x, z = destination.z },
    }
    boat.wp = 1
    boat.arrived = false
    boat.meleeMoving = true
    boat.arriveTolerance = boat.firingPose.tolerance or POSE_ARRIVE_TOLERANCE
    boat.waypointTolerance = POSE_APPROACH_TOLERANCE
    boat.refresh = at
    return
  end
  local slot = boat.slot
  if not slot then return end
  local center = harborInfo[slot.harborId].harbor.center
  if boat.godlikeTransit == "in" then
    local desiredKey = "godlike_in:" .. slot.key
    if boat.targetKey == desiredKey and boat.routes then return end
    boat.targetKey = desiredKey
    boat.routes = {
      slot.park, slot.laneSlot, slot.laneEntry, slot.gateExit, slot.gate,
      { x = center.x, z = center.z },
    }
    boat.wp = 1
    boat.arrived = false
    boat.meleeMoving = false
    boat.arriveTolerance = nil
    boat.waypointTolerance = nil
    boat.refresh = at
    return
  end
  if boat.godlikeTransit == "out" then
    local desiredKey = "godlike_out:" .. slot.key
    if boat.targetKey == desiredKey and boat.routes then return end
    boat.targetKey = desiredKey
    boat.routes = {
      { x = center.x, z = center.z }, slot.gate, slot.gateExit,
      slot.laneEntry, slot.laneSlot, slot.park,
    }
    boat.wp = 1
    boat.arrived = false
    boat.meleeMoving = false
    boat.arriveTolerance = nil
    boat.waypointTolerance = nil
    boat.refresh = at
    return
  end
  if boat.duelRole then
    local target = boat.duelRole == "ace" and GODLIKE_DUEL.ACE or GODLIKE_DUEL.VICTIM
    local inHarbor = fleetGeometry.in_harbor(scene, position)
    if inHarbor then
      release_gate_lock(boat)
      local desiredKey = "duel_out:" .. tostring(slot.key)
      if boat.targetKey == desiredKey and boat.routes then return end
      boat.targetKey = desiredKey
      local currentInfo = harbor_of(position)
      local currentHarborId = currentInfo and currentInfo.harbor.id or slot.harborId
      boat.routes = plan.duel_depart_route(slot, currentHarborId, target)
      boat.wp = 1
      boat.arrived = false
      boat.meleeMoving = true
      boat.arriveTolerance = FINAL_TOLERANCE
      boat.waypointTolerance = WAYPOINT_TOLERANCE
      boat.refresh = at
      return
    end
    release_gate_lock(boat)
    local desiredKey = "duel:" .. tostring(boat.duelRole)
    if boat.targetKey == desiredKey and boat.routes then return end
    boat.targetKey = desiredKey
    boat.routes = plan.duel_route(slot, target)
    boat.wp = 1
    boat.arrived = false
    boat.meleeMoving = true
    boat.arriveTolerance = FINAL_TOLERANCE
    boat.waypointTolerance = nil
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
  boat.arriveTolerance = nil
  boat.waypointTolerance = nil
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
    local tolerance = final and (boat.arriveTolerance or FINAL_TOLERANCE)
      or (boat.waypointTolerance or WAYPOINT_TOLERANCE)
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
local aimQueue, aimRetries, aimPending = nil, {}, {}
local aimStartedAt, aimDeadline, rampStart
local reviveQueue, nextReviveAt, nextRepairAt, nextAmmoAt
local stepMs, battleMs = {}, {}
local segExtra, segStepMs, segBattleMs = {}, {}, {}
local perBot, voyageOwner, rosterSet, rosterIds, boatByAccount = {}, {}, {}, {}, {}
local streaks, godlikeDone = {}, {}
local stats = {
  firesAccepted = 0, firesRejected = 0, cannonShots = 0, torpedoShots = 0,
  shipHits = 0, selfHits = 0, nonRosterHits = 0, igniteHits = 0, igniteTicks = 0,
  respawns = 0, redepartures = 0, reviveRequests = 0, reviveRejected = 0,
  reviveAccepted = 0, reviveRespawned = 0, reviveRedeparted = 0,
  repairs = 0, repairRejected = 0, repairRequests = 0,
  purchaseRequests = 0, selectRequests = 0, shopRequests = 0,
  ammoObserved = 0, selectObserved = 0,
  chests = 0, bottles = 0, kills = 0, maxStreak = 0, godlikeEvents = 0,
  chestContest = 0, treeBlocks = 0, gateBlocks = 0,
  godlikeGateIn = 0, godlikeGateOut = 0, godlikeCenter = 0, hunterShots = 0, hunterKills = 0,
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
      chestContest = 0, treeBlocks = 0, gateBlocks = 0,
      reviveAccepted = 0, reviveRespawned = 0, reviveRedeparted = 0,
      godlikeGateIn = 0, godlikeGateOut = 0, godlikeCenter = 0,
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
  boat.overflowExit = nil
end

local function ensure_route(boat, session, at, phaseIdx)
  local position = session.shipPosition
  if not position then return end
  if boat.overflowExit then return end
  if not boat.slot and not boat.firingPose then
    local origin = harbor_of(position)
    if not origin then return end
    local slot = plan.acquire(batch.layout, boat, origin.harbor.id)
    if not slot then
      local gate = origin.inner and origin.inner[1]
      if not gate then return end
      boat.overflowExit = true
      boat.targetKey = "overflow_exit:" .. tostring(origin.harbor.id)
      boat.routes = {
        { x = gate.x, z = gate.z },
        { x = gate.x + gate.ox * EXIT_METERS, z = gate.z + gate.oz * EXIT_METERS },
      }
      boat.wp = 1
      boat.arrived = false
      boat.meleeMoving = true
      boat.arriveTolerance = FINAL_TOLERANCE
      boat.waypointTolerance = WAYPOINT_TOLERANCE
      boat.refresh = at
      return
    end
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

local function mark_revive_respawn(boat, deathId, at)
  if not batch or not boat or not deathId then return end
  batch.reviveSettled = batch.reviveSettled or {}
  if batch.reviveSettled[deathId] then return end
  local session = reg.sessionsByAccount[boat.key]
  local state = session and session.combat
  if not state or (state.death and state.death.id == deathId) then return end
  batch.reviveSettled[deathId] = true
  stats.reviveRespawned = stats.reviveRespawned + 1
  bump("reviveRespawned", 1, at)
  if boat.outside then
    stats.reviveRedeparted = stats.reviveRedeparted + 1
    bump("reviveRedeparted", 1, at)
  elseif not boat.deathId then
    boat.reviveRedepartPending = true
  end
  boat.reviveAcceptedDeathId = nil
end

local function note_revive_receipt(receipt, at, explicitAccountKey)
  if not batch or not receipt then return end
  batch.reviveSeen = batch.reviveSeen or {}
  local operationId = receipt.operationId or receipt.deathId or "unknown"
  if batch.reviveSeen[operationId] then return end
  batch.reviveSeen[operationId] = true
  stats.reviveAccepted = stats.reviveAccepted + 1
  bump("reviveAccepted", 1, at)
  local accountKey = explicitAccountKey or (receipt.voyageId and voyageOwner[receipt.voyageId] or nil)
  local boat = accountKey and boatByAccount[accountKey] or nil
  if not boat then
    for _, candidate in ipairs(batch.mainBoats or {}) do
      local session = reg.sessionsByAccount[candidate.key]
      if session and (session.entryId == receipt.entryId or session.voyageId == receipt.voyageId) then
        boat = candidate
        break
      end
    end
  end
  if boat then
    boat.reviveAcceptedDeathId = receipt.deathId
    boat.reviveAcceptedAt = at
    mark_revive_respawn(boat, receipt.deathId, at)
  end
end

local pendingRevives = {}

local function record_revive_rejection(reason)
  stats.reviveRejected = stats.reviveRejected + 1
  local key = token(reason or "revive_rejected")
  reviveRejectReasons[key] = (reviveRejectReasons[key] or 0) + 1
end

local function poll_pending_revives(at)
  if #pendingRevives == 0 then return end
  local remaining = {}
  for _, item in ipairs(pendingRevives) do
    local session = reg.sessionsByAccount[item.accountKey]
    local receipt = plan.pending_revive_receipt(session, item.session, item.operationId)
    if type(receipt) == "table" then
      if receipt.accepted == true and plan.revive_accepted({ action = "receipt", message = receipt }) then
        note_revive_receipt(receipt, at, item.accountKey)
      else
        record_revive_rejection(receipt.reason or "revive_rejected")
      end
    else
      if at - item.sentAt < 240 then
        remaining[#remaining + 1] = item
      else
        record_revive_rejection("revive_pending_timeout")
      end
    end
  end
  pendingRevives = remaining
end

local function process_revive_queue(at)
  poll_pending_revives(at)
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
          if result and result.action == "pending" then
            pendingRevives[#pendingRevives + 1] = {
              accountKey = session.accountKey, deathId = death.id,
              operationId = operationId, sentAt = at, session = session,
            }
          elseif plan.revive_accepted(result) then
            note_revive_receipt(result.message or result, at, session.accountKey)
          elseif result and result.action == "rejected" then
            record_revive_rejection(result.reason)
          elseif result and result.message and result.message.accepted == false then
            record_revive_rejection(result.message.reason)
          elseif result and result.action ~= "pending" then
            record_revive_rejection(result.reason or "revive_unknown")
          end
        else
          record_revive_rejection("revive_payload_invalid")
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

local function ensure_scenario(at)
  if batch.scenario then return batch.scenario end
  local scenario = {
    startedAt = at,
    tree = { state = "pending", attempts = 0 },
    gate = { state = "pending", attempts = 0 },
    chest = {
      started = false, done = false, sameBatch = false, attempts = 0, shots = {},
      slots = {
        { state = "pending", attempts = 0 },
        { state = "pending", attempts = 0 },
      },
    },
    bySalvo = {},
  }
  batch.scenario = scenario
  return scenario
end

local function next_scenario_operation(session, tag)
  batch.scenarioSeq = (batch.scenarioSeq or 0) + 1
  return string.format("%s:m4%s:%d", session.voyageId or "voy", tag, batch.scenarioSeq)
end

local function session_for_boat(boat)
  if not boat then return nil end
  local session = reg.sessionsByAccount[boat.key]
  local state = session and session.combat
  if not session or not session.shipPosition or not state then return nil end
  if boat.dead or boat.deathId or state.death or combat.is_sunk(state)
    or combat.needs_first_choice(state) then
    return nil
  end
  return session, state
end

local function detach_role_boat(role, at)
  local boat = role and role.boat
  if boat then
    boat.scenarioRole = nil
    boat.firingPose = nil
    boat.targetKey = nil
    boat.routes = nil
    boat.wp = 1
    boat.arrived = false
    boat.arriveTolerance = nil
    boat.waypointTolerance = nil
    boat.meleeMoving = false
    boat.gateWaiting = false
    boat.refresh = at or 0
  end
  if role then
    role.boat = nil
    role.pose = nil
    role.anchor = nil
    role.target = nil
    role.impactDeadline = nil
  end
end

local function validate_role(role, at)
  if not role or role.done or role.abandoned then return end
  if role.state == "fired" then
    if role.impactDeadline and at >= role.impactDeadline then
      role.lastResult = "impact_timeout"
      role.state = "pending"
      detach_role_boat(role, at)
      role.retryAt = at + 0.5
    end
    return
  end
  if not role.boat then return end
  local session = session_for_boat(role.boat)
  if not session or not role.boat.firingPose then
    detach_role_boat(role, at)
    role.state = "pending"
    role.retryAt = at + 0.2
  end
end

local function gate_probe_descriptor()
  local info = harborInfo.harbor_south
  if not info then return nil, nil end
  local descriptor
  for _, gate in ipairs(info.inner or {}) do
    if gate.name == "harbor_south_gate_1" then
      descriptor = gate
      break
    end
  end
  if not descriptor then descriptor = (info.inner and info.inner[1]) or (info.outer and info.outer[1]) end
  if not descriptor then return nil, nil end
  return info, descriptor
end

local function select_scenario_boat(roleName)
  local best, bestScore
  for _, boat in ipairs(batch.mainBoats) do
    if not boat.hunterMode and not boat.scenarioRole and not boat.firingPose
      and not boat.godlikeTransit and not boat.duelRole and not boat.reserve and boat.slot then
      local session = session_for_boat(boat)
      if session and not fleetGeometry.in_harbor(scene, session.shipPosition) then
        local harborId = boat.harborId
        local park = boat.park or session.shipPosition
        local score
        if roleName == "tree" then
          if harborId == "harbor_south" then score = math.abs(park.x) * 0.02
          elseif harborId == "harbor_west" or harborId == "harbor_east" then score = 30 + math.abs(park.x) * 0.02
          else score = 80 + math.abs(park.x) * 0.02 end
        elseif roleName == "gate" then
          local _, descriptor = gate_probe_descriptor()
          score = plan.gate_scenario_score(park, descriptor)
        else
          local wantX = roleName == "chest1" and CHEST_CONTEST_SLOTS[1].x or CHEST_CONTEST_SLOTS[2].x
          if harborId == "harbor_south" then score = math.abs(park.x - wantX) * 0.05
          elseif harborId == "harbor_west" or harborId == "harbor_east" then
            score = 40 + math.abs(park.x - wantX) * 0.05
          else score = 90 + math.abs(park.x - wantX) * 0.05 end
        end
        if not boat.arrived then score = score + 25 end
        score = score + (boat.index or 0) * 0.0001
        if not bestScore or score < bestScore
          or (score == bestScore and tostring(boat.key) < tostring(best.key)) then
          best, bestScore = boat, score
        end
      end
    end
  end
  if not best then return nil end
  return best, reg.sessionsByAccount[best.key]
end

local function assign_scenario_role(roleName, role, at, poseBuilder)
  if role.boat or role.done or role.abandoned then return false end
  if role.retryAt and at < role.retryAt then return false end
  local boat, session = select_scenario_boat(roleName)
  if not boat or not session then return false end
  local ship = shipStats.resolve(session.combat)
  local pose, anchor, target = poseBuilder(ship, session)
  if not pose or not target then
    role.retryAt = at + 0.5
    return false
  end
  local intent = { weapon = "cannon", aimMode = "drag", target = target }
  local preview = ballistics.project(ship, {
    position = pose.position, headingDeg = pose.headingDeg,
  }, intent, at)
  if not preview or preview.requestedDistance > preview.range
    or not projectile.valid_target(scene, target) then
    role.retryAt = at + 0.5
    return false
  end
  boat.scenarioRole = roleName
  boat.firingPose = {
    id = roleName, pose = pose, lead = CHEST_APPROACH_METERS, tolerance = POSE_ARRIVE_TOLERANCE,
  }
  boat.targetKey = nil
  boat.routes = nil
  boat.wp = 1
  boat.arrived = false
  boat.arriveTolerance = nil
  boat.waypointTolerance = nil
  boat.meleeMoving = true
  boat.gateWaiting = false
  boat.refresh = at
  role.boat = boat
  role.boatKey = boat.key
  role.pose = pose
  role.anchor = anchor
  role.target = target
  role.gateName = pose.gateName
  role.obstacle = nil
  role.progress = nil
  role.salvoId = nil
  role.impactDeadline = nil
  role.state = "moving"
  role.assignedAt = at
  role.retryAt = nil
  return true
end

local function select_hunter(at)
  local best, bestScore
  for _, boat in ipairs(batch.mainBoats) do
    if not boat.hunterMode and not boat.scenarioRole and not boat.firingPose
      and not boat.godlikeTransit and not boat.duelRole and not boat.reserve and boat.slot then
      local session = session_for_boat(boat)
      if session and not fleetGeometry.in_harbor(scene, session.shipPosition) then
        local park = boat.park or session.shipPosition
        local score = math.abs(park.x - HUNTER_CIRCLE_CENTER.x)
          + math.abs(park.z - HUNTER_CIRCLE_CENTER.z) * 0.3
        if boat.harborId == "harbor_north" then score = score * 0.5 end
        if not boat.arrived then score = score + 20 end
        score = score + (boat.index or 0) * 0.0001
        if not bestScore or score < bestScore
          or (score == bestScore and tostring(boat.key) < tostring(best.key)) then
          best, bestScore = boat, score
        end
      end
    end
  end
  if best then
    best.hunterMode = true
    best.hunterPatrolAngle = 0
    best.hunterRefresh = at
    batch.hunter = best
  end
  return best
end

local function ensure_duel()
  if batch.duel then return batch.duel end
  batch.duel = {
    state = "selecting", ace = nil, victim = nil, aimDisabled = false, reason = "none",
  }
  return batch.duel
end

local function set_duel_auto_aim(session, enabled, at, tag)
  local ledger = main.entitlementLedger
  if not ledger or type(ledger.set_auto_aim_enabled) ~= "function" then return false, "no_ledger" end
  local opId = string.format("%s:m4duel:%s:%s", tostring(session.voyageId or "voy"), tag, enabled and "on" or "off")
  local res = ledger:set_auto_aim_enabled({
    accountKey = session.accountKey, entryId = session.entryId,
    enabled = enabled == true, opId = opId, nowSeconds = at,
  })
  if not res or not res.ok then return false, tostring(res and res.reason or "toggle_failed") end
  local data = res.sessionProfileData or (res.profile and schema.to_session_profile_data(res.profile))
  if type(data) ~= "table" or type(data.entitlements) ~= "table" then return false, "missing_profile" end
  registry.update_progress_and_entitlements(reg, session.accountKey, data.confirmedProgress, data.entitlements)
  return true, "ok"
end

local function restore_duel_aim(duel, at, tag)
  if not duel then return true end
  local restored = true
  if duel.aimDisabled and duel.victim then
    local session = reg.sessionsByAccount[duel.victim.key]
    if session then
      local ok, reason = set_duel_auto_aim(session, true, at, tag or "on")
      if ok then duel.aimDisabled = false
      else
        duel.reason = "aim_on_" .. tostring(reason)
        restored = false
      end
    else
      duel.aimDisabled = false
    end
  end
  if duel.isolated then
    local keys = {}
    for key in pairs(duel.isolated) do keys[#keys + 1] = key end
    table.sort(keys, function(first, second) return tostring(first) < tostring(second) end)
    for _, key in ipairs(keys) do
      local session = reg.sessionsByAccount[key]
      if session then
        local ok, reason = set_duel_auto_aim(session, true, at, "iso_on")
        if ok then
          duel.isolated[key] = nil
        else
          duel.reason = "iso_on_" .. tostring(reason)
          restored = false
        end
      else
        duel.isolated[key] = nil
      end
    end
  end
  return restored
end

local function isolate_duel_attackers(duel, at)
  if not duel or not duel.ace or not duel.victim then return 0 end
  duel.isolated = duel.isolated or {}
  local count = 0
  for _, key in ipairs(plan.duel_isolation_accounts(batch.mainBoats, duel.ace.key, duel.victim.key)) do
    if not duel.isolated[key] then
      local session = reg.sessionsByAccount[key]
      if session and session.entitlements and session.entitlements.autoAimEnabled then
        local ok, reason = set_duel_auto_aim(session, false, at, "iso_off")
        if ok then
          duel.isolated[key] = true
          count = count + 1
        else
          duel.reason = "iso_off_" .. tostring(reason)
        end
      end
    end
  end
  return count
end

local function pick_duel_pair()
  local candidates = {}
  for _, boat in ipairs(batch.mainBoats) do
    if not boat.reserve and not boat.hunterMode and not boat.scenarioRole and not boat.firingPose
      and not boat.godlikeTransit and not boat.duelRole and boat.harborId == "harbor_east"
      and boat.park and boat.slot and boat.slot.gateIndex == 1 and boat.park.z > 0 then
      local session = session_for_boat(boat)
      if session then candidates[#candidates + 1] = boat end
    end
  end
  table.sort(candidates, function(first, second)
    local firstZ, secondZ = math.abs(first.park.z), math.abs(second.park.z)
    if firstZ ~= secondZ then return firstZ < secondZ end
    return tostring(first.key) < tostring(second.key)
  end)
  if #candidates < 2 then return nil, nil end
  return candidates[1], candidates[2]
end

local function update_godlike_duel(at)
  local duel = ensure_duel()
  if duel.state == "done" then return end
  local duelElapsed = windowStart and math.max(0, at - windowStart) or (at - started)
  if duel.state == "selecting" then
    if at - started < GODLIKE_DUEL.START_DELAY then return end
    local ace, victim = pick_duel_pair()
    if not ace or not victim then return end
    ace.duelRole = "ace"
    victim.duelRole = "victim"
    duel.ace, duel.victim = ace, victim
    duel.state = "arming"
    duel.reason = "arming"
    print(string.format("M4_SOAK DUEL select run=%s ace=%s victim=%s elapsed=%.3f",
      runtime.banner.runId, tostring(ace.botId), tostring(victim.botId), duelElapsed))
    return
  end
  local ace, victim = duel.ace, duel.victim
  if not ace or not victim then return end
  if duel.state == "arming" then
    local aceEntry, victimEntry = perBot[ace.key], perBot[victim.key]
    if at - started >= GODLIKE_DUEL.MIN_ELAPSED
      and (aceEntry and (aceEntry.fires or 0) >= 1)
      and (victimEntry and (victimEntry.fires or 0) >= 1) then
      local aceSession = reg.sessionsByAccount[ace.key]
      local victimSession = reg.sessionsByAccount[victim.key]
      if not aceSession or not victimSession then return end
      local ok, reason = set_duel_auto_aim(victimSession, false, at, "off")
      if ok then
        duel.aimDisabled = true
        duel.state = "staging"
        duel.reason = "staging"
        local isolated = isolate_duel_attackers(duel, at)
        duel.isolatedCount = isolated
        print(string.format("M4_SOAK DUEL isolate run=%s ace=%s victim=%s isolated=%d elapsed=%.3f",
          runtime.banner.runId, tostring(ace.botId), tostring(victim.botId), isolated, duelElapsed))
      else
        duel.reason = "aim_off_" .. tostring(reason)
      end
    end
    return
  end
  if duel.state == "staging" then
    local aceSession = reg.sessionsByAccount[ace.key]
    local victimSession = reg.sessionsByAccount[victim.key]
    if not aceSession or not victimSession then return end
    local aceReady = session_for_boat(ace)
    local victimReady = session_for_boat(victim)
    if not aceReady or not victimReady then return end
    if fleetGeometry.in_harbor(scene, aceSession.shipPosition)
      or fleetGeometry.in_harbor(scene, victimSession.shipPosition) then
      return
    end
    if not plan.duel_stations_ready(ace, victim, aceSession.shipPosition, victimSession.shipPosition) then
      return
    end
    duel.state = "running"
    duel.reason = "running"
    print(string.format("M4_SOAK DUEL start run=%s ace=%s victim=%s isolated=%d elapsed=%.3f",
      runtime.banner.runId, tostring(ace.botId), tostring(victim.botId),
      duel.isolatedCount or 0, duelElapsed))
    return
  end
  if duel.state == "running" and ace.godlikeTransitDone then
    if not restore_duel_aim(duel, at, "on") then return end
    ace.duelRole = nil
    victim.duelRole = nil
    if ace.routes then ace.targetKey, ace.routes, ace.arrived = nil, nil, false end
    if victim.routes then victim.targetKey, victim.routes, victim.arrived = nil, nil, false end
    duel.aceKills = streaks[ace.key] or 0
    duel.state = "done"
    if duel.reason == "running" then duel.reason = "done" end
    print(string.format("M4_SOAK DUEL done run=%s ace=%s victim=%s godlike=%d gateIn=%d center=%d gateOut=%d elapsed=%.3f",
      runtime.banner.runId, tostring(ace.botId), tostring(victim.botId), stats.godlikeEvents,
      stats.godlikeGateIn, stats.godlikeCenter, stats.godlikeGateOut, duelElapsed))
  end
end

local function prepare_scenarios(at)
  update_godlike_duel(at)
  local sc = ensure_scenario(at)
  if not batch.hunter then select_hunter(at) end
  validate_role(sc.tree, at)
  validate_role(sc.gate, at)
  if not sc.tree.done and not sc.tree.abandoned and not sc.tree.boat then
    local anchor = { x = TREE_OCCLUSION_ANCHOR.x, z = TREE_OCCLUSION_ANCHOR.z }
    assign_scenario_role("tree", sc.tree, at, function(ship)
      local pose = plan.chest_firing_pose(ship, anchor, centerChestTarget, 0, at)
      return pose, anchor, centerChestTarget
    end)
  end
  if not sc.gate.done and not sc.gate.abandoned and not sc.gate.boat then
    local info, descriptor = gate_probe_descriptor()
    if info and descriptor then
      assign_scenario_role("gate", sc.gate, at, function(ship)
        local pose = plan.gate_probe_pose(ship, info.harbor, descriptor, at)
        if not pose then return nil end
        return pose, descriptor, pose.target
      end)
    end
  end
  local elapsed = at - sc.startedAt
  if not sc.chest.started then
    local stageDone = (sc.tree.done and sc.gate.done) or elapsed >= SCENARIO_STAGE_TIMEOUT
    if stageDone then
      if not sc.tree.done and not sc.tree.abandoned then
        sc.tree.abandoned = true
        sc.tree.state = "abandoned"
        print(string.format("M4_SOAK SCENARIO run=%s role=tree state=abandoned elapsed=%.3f",
          runtime.banner.runId, elapsed))
        if sc.tree.boat then detach_role_boat(sc.tree, at) end
      end
      if not sc.gate.done and not sc.gate.abandoned then
        sc.gate.abandoned = true
        sc.gate.state = "abandoned"
        print(string.format("M4_SOAK SCENARIO run=%s role=gate state=abandoned elapsed=%.3f attempts=%d reason=%s",
          runtime.banner.runId, elapsed, sc.gate.attempts or 0,
          token(sc.gate.lastReason or sc.gate.lastResult or "none")))
        if sc.gate.boat then detach_role_boat(sc.gate, at) end
      end
      sc.chest.started = true
      sc.chest.startedAt = at
      if not (sc.tree.done and sc.gate.done) then
        print(string.format("M4_SOAK SCENARIO run=%s role=chest state=started elapsed=%.3f tree=%s gate=%s",
          runtime.banner.runId, elapsed, token(sc.tree.state), token(sc.gate.state)))
      end
    end
  end
  if sc.chest.started and not sc.chest.done then
    local chest = center_chest_active()
    if chest then
      local chestTarget = {
        x = chest.position.x, y = chest.position.y or centerChestTarget.y, z = chest.position.z,
      }
      for index = 1, 2 do
        local slot = sc.chest.slots[index]
        local roleName = "chest" .. tostring(index)
        validate_role(slot, at)
        slot.target = chestTarget
        if not slot.boat and not slot.done and not slot.abandoned then
          local anchor = CHEST_CONTEST_SLOTS[index]
          assign_scenario_role(roleName, slot, at, function(ship)
            local pose = plan.chest_firing_pose(ship, anchor, chestTarget, 0, at)
            return pose, anchor, chestTarget
          end)
        end
      end
    else
      for index = 1, 2 do validate_role(sc.chest.slots[index], at) end
    end
  end
end

local function try_fire_role(sc, roleName, role, at)
  if not role or role.done or role.abandoned or role.state ~= "moving" then return end
  if role.retryAt and at < role.retryAt then return end
  local boat = role.boat
  if not boat or not boat.arrived or not role.target then return end
  local session, state = session_for_boat(boat)
  if not session then return end
  if state.sealedUntil and at < state.sealedUntil then return end
  local cooldown = state.cooldowns and state.cooldowns.cannon
  if cooldown and at < cooldown then return end
  local target = role.target
  if not projectile.valid_target(scene, target) then return end
  local intent = { weapon = "cannon", aimMode = "drag", target = target }
  local ship = shipStats.resolve(state)
  local preview = ballistics.project(ship, {
    position = session.shipPosition, headingDeg = session.shipHeadingDeg or 0,
  }, intent, at)
  if not preview or preview.requestedDistance > preview.range then
    role.retryAt = at + 0.25
    return
  end
  local payload = combat.build_weapon_intent(session.entryId, session.voyageId,
    next_scenario_operation(session, roleName), intent, session.connectionEpoch)
  if not payload then return end
  local result = runtime.submit_weapon_intent(runtime, session, payload, at)
  local receipt = result and result.action == "receipt" and result.message or nil
  role.attempts = (role.attempts or 0) + 1
  if receipt and receipt.accepted == true and receipt.salvo then
    role.state = "fired"
    role.firedAt = at
    role.salvoId = receipt.salvo.id
    role.impactDeadline = receipt.salvo.firedAt + receipt.salvo.duration + 2.0
    sc.bySalvo[receipt.salvo.id] = {
      role = roleName, boatKey = boat.key, target = target,
      firedAt = receipt.salvo.firedAt, impactAt = receipt.salvo.firedAt + receipt.salvo.duration,
    }
  else
    role.lastReason = token(receipt and receipt.reason or (result and result.reason) or "rejected")
    role.retryAt = at + 0.5
  end
end

local function chest_slot_ready(slot, at)
  if not slot.boat or not slot.boat.arrived or slot.done or slot.abandoned then return nil end
  if slot.nextFireAt and at < slot.nextFireAt then return nil end
  local session, state = session_for_boat(slot.boat)
  if not session then return nil end
  if state.sealedUntil and at < state.sealedUntil then return nil end
  local cooldown = state.cooldowns and state.cooldowns.cannon
  if cooldown and at < cooldown then return nil end
  return session, state
end

local function fire_chest_contest(sc, at)
  local chest = sc.chest
  if not chest.started or chest.done then return end
  local active = center_chest_active()
  if not active then return end
  local first, firstState = chest_slot_ready(chest.slots[1], at)
  local second, secondState = chest_slot_ready(chest.slots[2], at)
  if not (first and second) then return end
  local target = {
    x = active.position.x, y = active.position.y or centerChestTarget.y, z = active.position.z,
  }
  if not projectile.valid_target(scene, target) then return end
  local function preview_ok(session, state)
    local ship = shipStats.resolve(state)
    local preview = ballistics.project(ship, {
      position = session.shipPosition, headingDeg = session.shipHeadingDeg or 0,
    }, { weapon = "cannon", aimMode = "drag", target = target }, at)
    return preview ~= nil and preview.requestedDistance <= preview.range
  end
  if not (preview_ok(first, firstState) and preview_ok(second, secondState)) then
    chest.slots[1].nextFireAt = at + 0.25
    chest.slots[2].nextFireAt = at + 0.25
    return
  end
  chest.attempts = (chest.attempts or 0) + 1
  local sessions = { first, second }
  for index = 1, 2 do
    local session = sessions[index]
    local payload = combat.build_weapon_intent(session.entryId, session.voyageId,
      next_scenario_operation(session, "chest"),
      { weapon = "cannon", aimMode = "drag", target = target }, session.connectionEpoch)
    if payload then
      local result = runtime.submit_weapon_intent(runtime, session, payload, at)
      local receipt = result and result.action == "receipt" and result.message or nil
      if receipt and receipt.accepted == true and receipt.salvo then
        chest.shots[#chest.shots + 1] = {
          accountKey = session.accountKey,
          chestId = active.id,
          chestBatch = active.batch,
          firedAt = receipt.salvo.firedAt,
          duration = receipt.salvo.duration,
          impactAt = receipt.salvo.firedAt + receipt.salvo.duration,
          salvoId = receipt.salvo.id,
        }
        sc.bySalvo[receipt.salvo.id] = {
          role = "chest" .. tostring(index), chest = true, target = target,
          firedAt = receipt.salvo.firedAt, impactAt = receipt.salvo.firedAt + receipt.salvo.duration,
        }
      else
        chest.slots[index].lastReason = token(receipt and receipt.reason
          or (result and result.reason) or "rejected")
      end
    end
  end
  chest.slots[1].nextFireAt = at + 2.2
  chest.slots[2].nextFireAt = at + 2.2
end

local function fire_scenarios(at)
  local sc = batch.scenario
  if not sc then return end
  try_fire_role(sc, "tree", sc.tree, at)
  try_fire_role(sc, "gate", sc.gate, at)
  fire_chest_contest(sc, at)
end

local function hunt_candidates(selfKey)
  local list = {}
  for _, boat in ipairs(batch.mainBoats) do
    if boat.key ~= selfKey and not boat.scenarioRole and not boat.godlikeTransit
      and not boat.duelRole and not boat.dead and not boat.deathId then
      local session = reg.sessionsByAccount[boat.key]
      if session and session.shipPosition and session.combat then
        list[#list + 1] = {
          accountKey = boat.key,
          shipPosition = session.shipPosition,
          shipHeadingDeg = session.shipHeadingDeg,
          combat = session.combat,
        }
      end
    end
  end
  return list
end

local function chase_goal_for(selfKey, position, at)
  local best, bestScore
  for _, boat in ipairs(batch.mainBoats) do
    if boat.key ~= selfKey and not boat.scenarioRole and not boat.godlikeTransit
      and not boat.duelRole and not boat.dead and not boat.deathId then
      local session = reg.sessionsByAccount[boat.key]
      local state = session and session.combat
      if session and session.shipPosition and state and not state.death and not combat.is_sunk(state)
        and not combat.needs_first_choice(state) then
        local targetPosition = session.shipPosition
        if not fleetGeometry.in_harbor(scene, targetPosition) then
          local dx, dz = targetPosition.x - position.x, targetPosition.z - position.z
          local distance = math.sqrt(dx * dx + dz * dz)
          local maxHp = type(state.maxHp) == "number" and state.maxHp > 0 and state.maxHp or 1
          local hp = type(state.hp) == "number" and state.hp or maxHp
          local score = distance + (hp / maxHp) * 25
          if state.shieldUntil and at < state.shieldUntil then score = score + 400 end
          score = score + (boat.index or 0) * 0.0001
          if not best or score < bestScore
            or (score == bestScore and tostring(boat.key) < tostring(best.key)) then
            best = { accountKey = boat.key, position = { x = targetPosition.x, y = scene.sea.y, z = targetPosition.z } }
            bestScore = score
          end
        end
      end
    end
  end
  return best
end

local function avoid_islands(position, dirX, dirZ)
  for _, island in ipairs(scene.islands or {}) do
    local cx, cz = island.center.x, island.center.z
    local radius = (island.radius or 24) + 6
    local ox, oz = position.x - cx, position.z - cz
    local centerDistance = math.sqrt(ox * ox + oz * oz)
    if centerDistance < radius then
      local rx, rz = ox / centerDistance, oz / centerDistance
      local tx, tz = -rz, rx
      if tx * dirX + tz * dirZ < 0 then tx, tz = -tx, -tz end
      dirX, dirZ = tx * 0.85 + rx * 0.15, tz * 0.85 + rz * 0.15
    elseif centerDistance > 1e-3 then
      local forward = ox * dirX + oz * dirZ
      if forward < 0 then
        local along = -forward
        if along < 35 then
          local px, pz = ox + dirX * along, oz + dirZ * along
          local perpendicular = math.sqrt(px * px + pz * pz)
          if perpendicular < radius then
            local rx, rz = ox / centerDistance, oz / centerDistance
            local tx, tz = -rz, rx
            if tx * dirX + tz * dirZ < 0 then tx, tz = -tx, -tz end
            dirX, dirZ = tx * 0.85 + dirX * 0.15, tz * 0.85 + dirZ * 0.15
          end
        end
      end
    end
  end
  local length = math.sqrt(dirX * dirX + dirZ * dirZ)
  if length < 1e-6 then return 0, 1 end
  return dirX / length, dirZ / length
end

local function drive_hunter(boat, session, at)
  local state = session.combat
  local position = session.shipPosition
  if not position then return end
  if not boat.hunterActive then
    release_gate_lock(boat)
    boat.hunterActive = true
    boat.arrived = false
    boat.targetKey = nil
    boat.routes = nil
    boat.gateWaiting = false
    boat.meleeMoving = false
  end
  local ship = shipStats.resolve(state)
  local pose = { position = position, headingDeg = session.shipHeadingDeg or 0 }
  local target = plan.hunt_target(scene, ship, pose, hunt_candidates(boat.key), boat.key, at)
  if target and at >= (boat.hunterNextFireAt or 0) then
    local cooldown = state.cooldowns and state.cooldowns.cannon
    if (not cooldown or at >= cooldown) and not (state.sealedUntil and at < state.sealedUntil) then
      local payload = combat.build_weapon_intent(session.entryId, session.voyageId,
        next_scenario_operation(session, "hunt"),
        { weapon = "cannon", aimMode = "drag", target = target.position }, session.connectionEpoch)
      if payload then
        local result = runtime.submit_weapon_intent(runtime, session, payload, at)
        local receipt = result and result.action == "receipt" and result.message or nil
        if receipt and receipt.accepted == true and receipt.salvo then
          boat.hunterNextFireAt = at + 0.4
          stats.hunterShots = stats.hunterShots + 1
        else
          boat.hunterNextFireAt = at + 0.25
        end
      end
    end
  end
  local orbiting = target ~= nil
  local goalPosition = target and target.position or nil
  if not goalPosition then
    local chase = chase_goal_for(boat.key, position, at)
    if chase then goalPosition = chase.position end
  end
  if not goalPosition then
    boat.hunterPatrolAngle = ((boat.hunterPatrolAngle or 0) + HUNTER_KEEPALIVE * 0.7) % (2 * math.pi)
    goalPosition = {
      x = HUNTER_CIRCLE_CENTER.x + math.cos(boat.hunterPatrolAngle) * HUNTER_CIRCLE_RADIUS,
      z = HUNTER_CIRCLE_CENTER.z + math.sin(boat.hunterPatrolAngle) * HUNTER_CIRCLE_RADIUS,
    }
  end
  local dx, dz = goalPosition.x - position.x, goalPosition.z - position.z
  local distance = math.sqrt(dx * dx + dz * dz)
  local dirX, dirZ
  if distance < 1e-3 then
    dirX, dirZ = 0, 1
  elseif orbiting then
    local nx, nz = dx / distance, dz / distance
    if distance < 12 then
      local radial = math.min(1, (12 - distance) / 12)
      dirX, dirZ = -nz * 0.8 - nx * radial, nx * 0.8 - nz * radial
    elseif distance > 20 then
      dirX, dirZ = nx, nz
    else
      dirX, dirZ = -nz, nx
    end
  else
    dirX, dirZ = dx / distance, dz / distance
  end
  dirX, dirZ = avoid_islands(position, dirX, dirZ)
  if at >= (boat.hunterRefresh or 0) then
    local result = batch.runner:submit_turn(boat.key, dirX, dirZ, 1)
    if not result.accepted then error("hunter_steer_rejected:" .. tostring(result.reason)) end
    boat.hunterRefresh = at + HUNTER_KEEPALIVE
  end
end

local function reberth_near_harbor(boat, position)
  local bestId, bestDistance
  for harborId, info in pairs(harborInfo) do
    local center = info.harbor.center
    local dx, dz = position.x - center.x, position.z - center.z
    local distance = dx * dx + dz * dz
    if not bestDistance or distance < bestDistance
      or (distance == bestDistance and tostring(harborId) < tostring(bestId)) then
      bestId, bestDistance = harborId, distance
    end
  end
  if bestId and plan.acquire(batch.layout, boat, bestId) then return true end
  local ids = {}
  for harborId in pairs(harborInfo) do ids[#ids + 1] = harborId end
  table.sort(ids)
  for _, harborId in ipairs(ids) do
    if plan.acquire(batch.layout, boat, harborId) then return true end
  end
  return false
end

local function start_godlike_transit(boat, session, at)
  if not batch or not boat or boat.reserve then return false end
  if boat.godlikeTransitDone or boat.godlikeTransit then return false end
  if boat.scenarioRole or boat.firingPose then return false end
  if (streaks[boat.key] or 0) < bounty.GODLIKE_STREAK then return false end
  local position = session and session.shipPosition
  if not position or fleetGeometry.in_harbor(scene, position) then return false end
  if batch.godlikeActiveBoat and batch.godlikeActiveBoat ~= boat then return false end
  if not reberth_near_harbor(boat, position) then return false end
  boat.godlikeTransit = "in"
  boat.godlikeInsideRecorded = false
  boat.targetKey = nil
  boat.routes = nil
  boat.arrived = false
  boat.meleeMoving = false
  boat.gateWaiting = false
  boat.refresh = at
  batch.godlikeActiveBoat = boat
  boat.hunterMode, boat.hunterActive = nil, nil
  return true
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
      boat.reviveRedepartPending = false
      boat.reviveRespawnPendingDeath = nil
      if batch.godlikeActiveBoat == boat then batch.godlikeActiveBoat = nil end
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
    local clearedDeathId = boat.deathId
    boat.deathId = nil
    boat.dead = false
    stats.respawns = stats.respawns + 1
    bot_stat(boat.key).respawns = bot_stat(boat.key).respawns + 1
    bump("respawns", 1, at)
    if boat.reviveAcceptedDeathId == clearedDeathId then
      boat.reviveRespawnPendingDeath = clearedDeathId
    end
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
        if boat.godlikeTransit == "out" then
          stats.godlikeGateOut = stats.godlikeGateOut + 1
          bump("godlikeGateOut", 1, at)
          boat.godlikeTransit = nil
          boat.godlikeTransitDone = true
          if batch.godlikeActiveBoat == boat then batch.godlikeActiveBoat = nil end
          boat.targetKey = nil
          boat.routes = nil
          boat.arrived = false
          boat.meleeMoving = false
          boat.gateWaiting = false
          boat.refresh = at
        end
        if boat.reviveRedepartPending then
          stats.reviveRedeparted = stats.reviveRedeparted + 1
          bump("reviveRedeparted", 1, at)
          boat.reviveRedepartPending = false
        end
      else
        stats.gateEntries = stats.gateEntries + 1
        bump("gateEntries", 1, at)
        if boat.godlikeTransit == "in" and not boat.godlikeInsideRecorded then
          stats.godlikeGateIn = stats.godlikeGateIn + 1
          bump("godlikeGateIn", 1, at)
          boat.godlikeInsideRecorded = true
        end
      end
    end
  end
  if boat.reviveRespawnPendingDeath then
    local deathId = boat.reviveRespawnPendingDeath
    boat.reviveRespawnPendingDeath = nil
    mark_revive_respawn(boat, deathId, at)
  end
  if not combat.needs_first_choice(state) then
    if boat.duelRole ~= "victim" and (phaseIdx >= 3 or (boat.hunterMode and not boat.godlikeTransit)) then
      try_repair(boat, session, at)
    end
    if phaseIdx >= 3 then
      try_ignite_setup(boat, session, at)
    end
    if not boat.godlikeTransit and not boat.godlikeTransitDone and boat.outside
      and (streaks[boat.key] or 0) >= bounty.GODLIKE_STREAK then
      start_godlike_transit(boat, session, at)
    end
    if boat.godlikeTransit == "in" and boat.arrived then
      stats.godlikeCenter = stats.godlikeCenter + 1
      boat.godlikeTransit = "out"
      boat.targetKey = nil
      boat.routes = nil
      boat.arrived = false
      boat.meleeMoving = false
      boat.gateWaiting = false
      boat.refresh = at
    end
    if boat.godlikeTransit then
      ensure_route(boat, session, at, phaseIdx)
      steer(boat, session, at)
    elseif boat.hunterMode and boat.outside then
      drive_hunter(boat, session, at)
    else
      ensure_route(boat, session, at, phaseIdx)
      steer(boat, session, at)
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
  restore_duel_aim(batch.duel, at, "on")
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
  local expected = plan.targetedHost and plan.targetedHost.expected_aim_count() or ROBOT_COUNT
  if pending == 0 or stats.enabled + pending < expected then return end
  for _, item in pairs(aimPending) do
    registry.update_progress_and_entitlements(reg, item.session.accountKey, item.data.confirmedProgress, item.data.entitlements)
    runtime:send_snapshot(item.session.accountKey)
    stats.enabled = stats.enabled + 1
  end
  aimPending = {}
end

plan.targetedHost = (function()
  local SOFT_HP = 720
  local AIM_COUNT = 1
  local ROBOT_TOTAL = 17
  local WINDOW_SECONDS_TARGETED = 180
  local function station(x, z) return { x = x, z = z } end
  local roleSpecs = {
    { role = "ace", station = station(225, 60) },
    { role = "victim", station = station(187.5, 95) },
    { role = "prey_ace", station = station(245, 60), shooterTarget = 4 },
    { role = "prey_ace", station = station(240.3208889, 72.8556032), shooterTarget = 5 },
    { role = "prey_ace", station = station(228.4729636, 79.6961552), shooterTarget = 6 },
    { role = "prey_ace", station = station(215, 77.3205081), shooterTarget = 7 },
    { role = "prey_ace", station = station(206.2062294, 66.8404040), shooterTarget = 8 },
    { role = "prey_ace", station = station(206.2062294, 53.1595960), shooterTarget = 9 },
    { role = "prey_ace", station = station(215, 42.6794919), shooterTarget = 10 },
    { role = "prey_ace", station = station(228.4729636, 40.3038448), shooterTarget = 11 },
    { role = "prey_ace", station = station(240.3208889, 47.1443968), shooterTarget = 3 },
    { role = "prey_victim", station = station(202.5, 95), shooterTarget = 13 },
    { role = "prey_victim", station = station(192.1352549, 109.2655522), shooterTarget = 14 },
    { role = "prey_victim", station = station(175.3647451, 103.8171791), shooterTarget = 15 },
    { role = "prey_victim", station = station(175.3647451, 86.1828209), shooterTarget = 16 },
    { role = "prey_victim", station = station(192.1352549, 80.7344478), shooterTarget = 12 },
    { role = "helper_victim", station = station(170, 95), shooterTarget = 2 },
  }
  local targetedPlan = {
    SOFT_HP = SOFT_HP,
    AIM_COUNT = AIM_COUNT,
    ROBOT_TOTAL = ROBOT_TOTAL,
    VICTIM_GOAL = 5,
    GODLIKE_GOAL = 10,
    VICTIM_FINAL_STATION = station(225, 75),
    HELPER_RETREAT = station(110, 95),
  }
  -- 集结后 17 船分散停在四港外侧的临海泊位排，先垂直驶离泊位排，再沿各港
  -- 安全航道转场。先内圈（含中心 ace）后外圈错峰放行：内圈从半径 30m 的
  -- 径向通道入位，外圈先到半径 75m 的预进近点再径向入位；外圈 12 号位改从
  -- 东北侧进近，避开 13 号位，避免射线穿港或穿过已泊邻船。
  local TARGET_CENTER = station(225, 60)
  local TARGET_STAGING_HEADWAY = 5.0
  local TARGET_LAUNCH_ORDER = { 1, 3, 4, 5, 6, 7, 9, 10, 11, 8, 12, 2, 16, 15, 13, 17, 14 }
  local TARGET_LAUNCH_SLOT = {}
  for launchIndex, boatIndex in ipairs(TARGET_LAUNCH_ORDER) do
    TARGET_LAUNCH_SLOT[boatIndex] = launchIndex
  end
  targetedPlan.TARGET_CENTER = TARGET_CENTER
  targetedPlan.TARGET_STAGING_HEADWAY = TARGET_STAGING_HEADWAY
  function targetedPlan.launch_order()
    local out = {}
    for index, boatIndex in ipairs(TARGET_LAUNCH_ORDER) do out[index] = boatIndex end
    return out
  end
  function targetedPlan.launch_delay(index)
    return ((TARGET_LAUNCH_SLOT[index] or 1) - 1) * TARGET_STAGING_HEADWAY
  end
  function targetedPlan.staging_routes(harborId, position, target, index)
    if type(position) ~= "table" or type(target) ~= "table" then return {} end
    local dx, dz = target.x - TARGET_CENTER.x, target.z - TARGET_CENTER.z
    local radius = math.sqrt(dx * dx + dz * dz)
    local outer = radius > 25
    local routes
    if harborId == "harbor_south" then
      if outer then
        routes = {
          { x = position.x, z = -116 }, { x = 260, z = -116 },
          { x = 285, z = -40 }, { x = 285, z = 120 },
        }
      else
        routes = { { x = position.x, z = -116 }, { x = 235, z = -116 }, { x = 235, z = 50 } }
      end
    elseif harborId == "harbor_north" then
      routes = { { x = position.x, z = 116 } }
    elseif harborId == "harbor_east" then
      routes = { { x = 116, z = position.z }, { x = 116, z = 45 } }
    else
      routes = { { x = -116, z = position.z }, { x = -116, z = 60 } }
    end
    if radius < 1 then
      routes[#routes + 1] = { x = TARGET_CENTER.x, z = TARGET_CENTER.z }
      return routes
    end
    if outer then
      local angle = (index == 12) and 100 or math.deg(math.atan(dz, dx))
      local ux, uz = math.cos(math.rad(angle)), math.sin(math.rad(angle))
      local approachRadius = radius + 6
      routes[#routes + 1] = { x = TARGET_CENTER.x + ux * 75, z = TARGET_CENTER.z + uz * 75 }
      routes[#routes + 1] = {
        x = TARGET_CENTER.x + ux * approachRadius,
        z = TARGET_CENTER.z + uz * approachRadius,
      }
    else
      routes[#routes + 1] = { x = TARGET_CENTER.x + dx / radius * 30, z = TARGET_CENTER.z + dz / radius * 30 }
    end
    routes[#routes + 1] = { x = target.x, z = target.z }
    return routes
  end
  function targetedPlan.roles()
    local out = {}
    for index, spec in ipairs(roleSpecs) do
      out[index] = {
        index = index, role = spec.role, station = station(spec.station.x, spec.station.z),
        shooterTarget = spec.shooterTarget,
      }
    end
    return out
  end
  function targetedPlan.should_soften_fire(targetHp)
    return type(targetHp) == "number" and targetHp > SOFT_HP
  end
  function targetedPlan.next_stage(current, input)
    input = type(input) == "table" and input or {}
    if current == "soften" and input.allSoftened == true then return "victim_kills" end
    if current == "victim_kills" and (tonumber(input.victimKills) or 0) >= 5 then return "ace_kills" end
    if current == "ace_kills" and (tonumber(input.aceStreak) or 0) >= 10 then return "transit" end
    if current == "transit" and input.transitDone == true then return "done" end
    return current
  end

  local td = nil
  local hooks = nil

  local function install_hooks()
    assert(hooks == nil, "targeted_hooks_already_installed")
    local saved = { sendMessage = runtime.send_message }
    runtime.send_message = function(self, accountKey, message, ...)
      local result = saved.sendMessage(self, accountKey, message, ...)
      if type(message) == "table" and message.type == constants.MESSAGE_TYPES.KILL_BROADCAST
        and type(message.events) == "table" and td.acePlayerId then
        local hasShutdown, hasStreak = false, false
        for _, event in ipairs(message.events) do
          if event.killerPlayerId == td.acePlayerId then
            if event.type == bounty.BROADCAST_TYPES.SHUTDOWN then
              hasShutdown = true
              td.shutdownBroadcasts = (td.shutdownBroadcasts or 0) + 1
              td.shutdownEndedStreak = math.max(td.shutdownEndedStreak or 0, tonumber(event.endedStreak) or 0)
              td.shutdownVictimId = event.victimPlayerId or td.shutdownVictimId
            elseif event.type == bounty.BROADCAST_TYPES.STREAK then
              hasStreak = true
              td.streakBroadcasts = (td.streakBroadcasts or 0) + 1
              td.streakBroadcastMax = math.max(td.streakBroadcastMax or 0, tonumber(event.streak) or 0)
              if (tonumber(event.streak) or 0) >= bounty.GODLIKE_STREAK then
                td.godlikeBroadcasts = (td.godlikeBroadcasts or 0) + 1
              end
            end
          end
        end
        if hasShutdown or hasStreak then
          td.killBroadcasts = (td.killBroadcasts or 0) + 1
          if accountKey == observerAccount then
            td.observerBroadcasts = (td.observerBroadcasts or 0) + 1
            if hasShutdown and hasStreak then td.observerDualBroadcasts = (td.observerDualBroadcasts or 0) + 1 end
          end
          if hasShutdown and hasStreak then td.dualBroadcasts = (td.dualBroadcasts or 0) + 1 end
        end
      end
      return result
    end
    local okBoard, liveLeaderboard = pcall(require, "server.rules.live_leaderboard")
    if okBoard and type(liveLeaderboard) == "table" and type(liveLeaderboard.new) == "function" then
      local boardMeta = getmetatable(liveLeaderboard.new())
      if type(boardMeta) == "table" and type(boardMeta.record_kill) == "function" then
        saved.boardMeta, saved.recordKill = boardMeta, boardMeta.record_kill
        boardMeta.record_kill = function(self, event)
          td.board = self
          local result = saved.recordKill(self, event)
          if type(result) == "table" and result.ok and not result.duplicate
            and event.killerAccountKey == td.aceKey then
            td.boardAceKills = (td.boardAceKills or 0) + 1
            if result.terminatorAwarded then
              td.terminatorAwards = (td.terminatorAwards or 0) + 1
              local frozen = result.frozenVictim
              td.terminatorVictimTitles = table.concat(frozen and frozen.leaderTitles or {}, ",")
            end
            for _, item in ipairs(result.broadcasts or {}) do
              if item.type == bounty.BROADCAST_TYPES.STREAK
                and (tonumber(item.streak) or 0) >= bounty.GODLIKE_STREAK then
                td.boardGodlikeBroadcasts = (td.boardGodlikeBroadcasts or 0) + 1
              end
            end
          end
          return result
        end
      end
    end
    local okAim, autoAimRule = pcall(require, "server.rules.auto_aim")
    if okAim and type(autoAimRule) == "table" and type(autoAimRule.select_target) == "function" then
      saved.autoAimRule, saved.selectTarget = autoAimRule, autoAimRule.select_target
      autoAimRule.select_target = function(state, session, weapon, at, candidates, damageable)
        local target, reason = saved.selectTarget(state, session, weapon, at, candidates, damageable)
        if td.aceKey and session and session.accountKey == td.aceKey then
          if reason == "in_harbor" then
            td.harborAimBlocks = (td.harborAimBlocks or 0) + 1
          elseif target ~= nil then
            td.aimSelections = (td.aimSelections or 0) + 1
          end
        end
        return target, reason
      end
    end
    hooks = saved
    td.hookBoard = saved.recordKill ~= nil
    td.hookAim = saved.selectTarget ~= nil
  end

  local function release_hooks()
    if not hooks then return end
    runtime.send_message = hooks.sendMessage
    if hooks.boardMeta and hooks.recordKill then hooks.boardMeta.record_kill = hooks.recordKill end
    if hooks.autoAimRule and hooks.selectTarget then hooks.autoAimRule.select_target = hooks.selectTarget end
    hooks = nil
  end

  local function role_count_hp(index)
    local boat = td and td.byIndex and td.byIndex[index]
    local session = boat and reg.sessionsByAccount[boat.key]
    local state = session and session.combat
    if not state or state.death or combat.is_sunk(state) or combat.needs_first_choice(state) then return nil, session, boat end
    return tonumber(state.hp), session, boat
  end

  local function all_softened()
    for index = 2, 16 do
      local hp, _, boat = role_count_hp(index)
      if not hp or not boat.targetedArrived or targetedPlan.should_soften_fire(hp) then return false end
    end
    return true
  end

  local function update_death(boat, session, at)
    local state = session and session.combat
    local death = state and state.death
    if death then
      if boat.deathId ~= death.id then
        boat.deathId, boat.dead = death.id, true
        boat.targetedArrived, boat.targetedRoute = false, false
        reset_route(boat)
        queue_revive(boat, session, death, at)
      end
      return true
    end
    if boat.deathId then
      local cleared = boat.deathId
      boat.deathId, boat.dead = nil, false
      stats.respawns = stats.respawns + 1
      bot_stat(boat.key).respawns = bot_stat(boat.key).respawns + 1
      bump("respawns", 1, at)
      if boat.reviveAcceptedDeathId == cleared then boat.reviveRespawnPendingDeath = cleared end
      reset_route(boat)
      boat.targetedArrived, boat.targetedRoute = false, false
    end
    return false
  end

  local function stage_staged_boat(boat, session, at)
    local state = session.combat
    local position = session.shipPosition
    if not position or not state then return false end
    if combat.needs_first_choice(state) then
      poll_first_choice(boat, session, at)
      return false
    end
    if boat.targetedArrived then return true end
    if not boat.targetedStagingRoute then
      local delay = targetedPlan.launch_delay(boat.index)
      if at - (td.stagingStartedAt or at) + 1e-6 < delay then return false end
      boat.routes = targetedPlan.staging_routes(boat.harborId, position, boat.targetedStation, boat.index)
      assert(#boat.routes > 0, "targeted_staging_route_missing:" .. tostring(boat.botId))
      boat.wp = 1
      boat.arrived = false
      boat.meleeMoving = true
      boat.targetKey = "targeted:staging:" .. tostring(boat.index)
      boat.arriveTolerance = FINAL_TOLERANCE
      boat.waypointTolerance = WAYPOINT_TOLERANCE
      boat.refresh = at
      boat.targetedStagingRoute = true
    end
    plan.step_boat(boat, position, at, batch.runner, boatByAccount)
    if boat.arrived then
      boat.targetedArrived = true
      boat.targetedRoute = true
      print(string.format("M4_SOAK TARGETED STATION run=%s bot=%s role=%s x=%.1f z=%.1f elapsed=%.3f",
        runtime.banner.runId, tostring(boat.botId), tostring(boat.targetedRole),
        position.x, position.z, at - (td.windowStart or at)))
    end
    return boat.targetedArrived == true
  end

  local function stage_boat(boat, session, at)
    if batch.phase == "staging" and td.stagingStartedAt then return stage_staged_boat(boat, session, at) end
    local state = session.combat
    local position = session.shipPosition
    if not position or not state then return false end
    if combat.needs_first_choice(state) then
      poll_first_choice(boat, session, at)
      return false
    end
    if boat.targetedArrived then return true end
    if not boat.targetedRoute then
      local inHarbor = fleetGeometry.in_harbor(scene, position)
      local info = inHarbor and harbor_of(position) or nil
      if inHarbor and not info then return false end
      if inHarbor and not boat.slot then
        if not reberth_near_harbor(boat, position) then return false end
      end
      release_gate_lock(boat)
      if inHarbor then
        local harborId = info.harbor.id
        boat.routes = plan.duel_depart_route(boat.slot, harborId, boat.targetedStation)
      else
        boat.routes = plan.duel_route(boat.slot, boat.targetedStation)
      end
      assert(#boat.routes > 0, "targeted_route_missing:" .. tostring(boat.botId))
      boat.wp = 1
      boat.arrived = false
      boat.meleeMoving = true
      boat.targetKey = "targeted:" .. tostring(boat.targetedRole) .. ":" .. tostring(boat.index)
      boat.arriveTolerance = FINAL_TOLERANCE
      boat.waypointTolerance = WAYPOINT_TOLERANCE
      boat.refresh = at
      boat.targetedRoute = true
    end
    plan.step_boat(boat, position, at, batch.runner, boatByAccount)
    if boat.arrived then
      boat.targetedArrived = true
      print(string.format("M4_SOAK TARGETED STATION run=%s bot=%s role=%s x=%.1f z=%.1f elapsed=%.3f",
        runtime.banner.runId, tostring(boat.botId), tostring(boat.targetedRole),
        position.x, position.z, at - (td.windowStart or at)))
      return true
    end
    return false
  end

  local function submit_targeted_shot(boat, session, targetSession, at)
    local state, targetState = session.combat, targetSession and targetSession.combat
    if not state or not targetState or state.death or targetState.death
      or combat.is_sunk(state) or combat.is_sunk(targetState) then return false end
    if at < (boat.targetedNextShotAt or 0) then return false end
    local cooldown = state.cooldowns and state.cooldowns.cannon
    if cooldown and at < cooldown then return false end
    local pos = targetSession.shipPosition
    if not pos then return false end
    local intent = { weapon = "cannon", aimMode = "drag", target = { x = pos.x, y = sea.y, z = pos.z } }
    local ship = shipStats.resolve(state)
    local preview = ballistics.project(ship, {
      position = session.shipPosition, headingDeg = session.shipHeadingDeg or 0,
    }, intent, at)
    if not preview or preview.requestedDistance > preview.range then
      boat.targetedNextShotAt = at + 0.25
      boat.targetedLastReason = "out_of_range"
      return false
    end
    boat.targetedShotSeq = (boat.targetedShotSeq or 0) + 1
    local opId = string.format("%s:m4target:%s:%d", tostring(session.voyageId or "voy"),
      tostring(boat.targetedRole or "x"), boat.targetedShotSeq)
    local payload = combat.build_weapon_intent(session.entryId, session.voyageId, opId, intent, session.connectionEpoch)
    if not payload then return false end
    local result = runtime.submit_weapon_intent(runtime, session, payload, at)
    local receipt = result and result.action == "receipt" and result.message or nil
    if receipt and receipt.accepted == true then
      boat.targetedAccepted = (boat.targetedAccepted or 0) + 1
      boat.targetedNextShotAt = at + 0.1
      return true
    end
    boat.targetedNextShotAt = at + 0.25
    boat.targetedLastReason = token(receipt and receipt.reason
      or (type(result) == "table" and result.reason) or "rejected")
    return false
  end

  local function request_ace_aim(at)
    if td.aceAimRequested then return end
    local session = reg.sessionsByAccount[td.aceKey]
    assert(session, "targeted_ace_session_missing")
    td.aceAimRequested, td.aceAimRequestedAt = true, at
    aimRetries, aimPending = {}, {}
    aimQueue = { session }
    stats.requested = 0
    aimStartedAt, aimDeadline, rampStart = at, at + 30, at
    advance_aim(at)
    print(string.format("M4_SOAK TARGETED AIM_REQUEST run=%s ace=%s elapsed=%.3f", runtime.banner.runId,
      tostring(td.ace.botId), at - (td.windowStart or at)))
  end

  local api = {}
  function api.robot_count() return ROBOT_TOTAL end
  function api.window_seconds() return WINDOW_SECONDS_TARGETED end
  function api.expected_aim_count() return AIM_COUNT end
  function api.is_active() return td ~= nil end
  api.plan = targetedPlan

  function api.activate()
    assert(td == nil, "targeted_already_active")
    td = {
      stage = "loaded", killBroadcasts = 0, shutdownBroadcasts = 0, streakBroadcasts = 0,
      godlikeBroadcasts = 0, dualBroadcasts = 0, boardAceKills = 0, terminatorAwards = 0,
      aimSelections = 0, harborAimBlocks = 0, harborFireSubmits = 0,
    }
    install_hooks()
    print(string.format("M4_SOAK TARGETED_HOOKS run=%s boardHook=%s aimHook=%s",
      runtime.banner.runId, tostring(td.hookBoard), tostring(td.hookAim)))
  end

  function api.arm()
    assert(td and batch and batch.phase == "formed", "targeted_arm_requires_formed")
    local byIndex = {}
    for _, boat in ipairs(batch.mainBoats) do byIndex[boat.index] = boat end
    local roles = targetedPlan.roles()
    assert(#roles == ROBOT_COUNT and #batch.mainBoats == ROBOT_COUNT, "targeted_roster_mismatch")
    for index, spec in ipairs(roles) do
      local boat = assert(byIndex[index], "targeted_boat_missing:" .. tostring(index))
      local session = assert(reg.sessionsByAccount[boat.key], "targeted_session_missing:" .. tostring(boat.key))
      local growth = session.combat and session.combat.growth
      assert(growth and growth.level == 32 and #(growth.skills or {}) == 32,
        "targeted_requires_full_tier_seed:" .. tostring(boat.botId))
      boat.targetedRole = spec.role
      boat.targetedStation = spec.station
      boat.targetedShooterTarget = spec.shooterTarget
      boat.routes, boat.targetKey, boat.arrived = nil, nil, false
      boat.targetedRoute, boat.targetedArrived, boat.revivedIdle = false, false, false
      boat.targetedStagingRoute = false
      boat.idleStopped = false
      print(string.format("M4_SOAK TARGETED START run=%s bot=%s role=%s harbor=%s x=%.1f z=%.1f",
        runtime.banner.runId, tostring(boat.botId), tostring(spec.role), tostring(boat.harborId or "none"),
        tonumber(session.shipPosition and session.shipPosition.x) or 0,
        tonumber(session.shipPosition and session.shipPosition.z) or 0))
    end
    td.byIndex = byIndex
    td.ace, td.victim, td.helper = byIndex[1], byIndex[2], byIndex[17]
    td.aceKey, td.victimKey = td.ace.key, td.victim.key
    td.acePlayerId = (reg.sessionsByAccount[td.aceKey] or {}).playerId
    td.victimPlayerId = (reg.sessionsByAccount[td.victimKey] or {}).playerId
    batch.phase, td.stage = "staging", "staging"
    td.stagingStartedAt = nil
    print(string.format("M4_SOAK TARGETED ARM run=%s roster=%d ace=%s victim=%s softHp=%d",
      runtime.banner.runId, #batch.mainBoats, tostring(td.ace.botId), tostring(td.victim.botId), SOFT_HP))
  end

  function api.begin()
    assert(td and batch and batch.phase == "ready", "targeted_begin_requires_ready")
    local at = now()
    local startedOk, reason = plan.start_window(at)
    assert(startedOk, "targeted_window_start_failed:" .. tostring(reason))
    td.windowStart = windowStart or at
    td.fightStart, td.softenStartedAt = td.windowStart, at
    td.stage, td.state = "soften", "running"
    print(string.format("M4_SOAK TARGETED_BEGIN run=%s windowStart=%.3f roster=%d ace=%s victim=%s softHp=%d",
      runtime.banner.runId, td.windowStart, #batch.mainBoats, tostring(td.ace.botId),
      tostring(td.victim.botId), SOFT_HP))
  end

  function api.on_fire(sender, result)
    if not td or not td.aceKey or not sender or sender.accountKey ~= td.aceKey then return end
    if sender.shipPosition and fleetGeometry.in_harbor(scene, sender.shipPosition) then
      td.harborFireSubmits = (td.harborFireSubmits or 0) + 1
      local receipt = type(result) == "table" and result.action == "receipt" and result.message or nil
      if receipt and receipt.accepted == true then
        td.harborFiresAccepted = (td.harborFiresAccepted or 0) + 1
      end
    end
  end

  function api.stop(_at)
    release_hooks()
    if td then td.state = "stopped" end
  end

  local function progress_soften(at)
    if at < (td.nextProgressAt or 0) then return end
    td.nextProgressAt = at + 10
    local low, firing, totalHp = 0, 0, 0
    for index = 2, 16 do
      local hp, _, boat = role_count_hp(index)
      if hp then
        totalHp = totalHp + hp
        if not targetedPlan.should_soften_fire(hp) then low = low + 1 end
        if not boat.targetedArrived then firing = firing + 1 end
      end
    end
    print(string.format("M4_SOAK TARGETED SOFTEN run=%s elapsed=%.3f low=%d/15 lowHpOrMoving=%d totalHp=%d stage=%s",
      runtime.banner.runId, at - td.windowStart, low, firing, totalHp, td.stage))
  end

  local function capture_final_stats()
    if td.finalAceSnapshot then return end
    local aceSession = reg.sessionsByAccount[td.aceKey]
    if td.board then
      local snapshot = td.board:get_player_snapshot(td.aceKey)
      if snapshot then
        td.finalAceSnapshot = snapshot
        td.finalAceTitles = snapshot.shipTitles or {}
      end
      local maxRows = td.board:get_board("max_streak")
      if type(maxRows) == "table" then td.finalAceBoardTop = maxRows[1] end
    end
    if aceSession and aceSession.combat and aceSession.combat.streak ~= nil then
      td.finalAceAuthorityStreak = aceSession.combat.streak
    end
  end

  local function fight_tick(at)
    local roles = roleSpecs
    for _, boat in ipairs(batch.mainBoats) do
      local session = reg.sessionsByAccount[boat.key]
      if session then
        if boat == td.ace and td.stage == "transit" then
          drive_boat(boat, session, at, 1)
          if boat.godlikeTransitDone and not td.doneAt then
            capture_final_stats()
            td.doneAt, td.stage, td.state = at, "done", "done"
            batch.phase = "completed"
            print(string.format("M4_SOAK TARGETED_DONE run=%s elapsed=%.3f transit=%.3f godlike=%d gateIn=%d center=%d gateOut=%d",
              runtime.banner.runId, at - td.windowStart, at - (td.tenthAt or at), stats.godlikeEvents,
              stats.godlikeGateIn, stats.godlikeCenter, stats.godlikeGateOut))
          end
        elseif not update_death(boat, session, at) then
          local role = boat.targetedRole
          local heldInHarbor = (role == "prey_victim" and td.stage ~= "soften")
            or (role == "prey_ace" and (td.stage == "ace_kills" or td.stage == "transit" or td.stage == "done"))
            or (boat == td.victim and (td.stage == "transit" or td.stage == "done"))
          if boat == td.ace then
            if not boat.targetedArrived then stage_boat(boat, session, at) end
          elseif boat == td.victim and td.victimMoving then
            if not boat.arrived then plan.step_boat(boat, session.shipPosition, at, batch.runner, boatByAccount) end
          elseif boat == td.helper and td.helperMoving then
            if not boat.arrived then plan.step_boat(boat, session.shipPosition, at, batch.runner, boatByAccount) end
          elseif not heldInHarbor and not boat.targetedArrived then
            stage_boat(boat, session, at)
          end
        end
      end
    end
    process_revive_queue(at)
    advance_aim(at)
    flush_pending_aim()
    if td.stage == "soften" then
      for index = 3, 17 do
        local targetIndex = roles[index].shooterTarget
        local attackerHp, session, boat = role_count_hp(index)
        local targetHp, targetSession, targetBoat = role_count_hp(targetIndex)
        if not targetHp then error("targeted_soften_target_lost:" .. tostring(targetIndex)) end
        if attackerHp and boat.targetedArrived and targetBoat.targetedArrived
          and targetedPlan.should_soften_fire(targetHp) then
          submit_targeted_shot(boat, session, targetSession, at)
        end
      end
      if all_softened() then
        td.softenDoneAt, td.stage = at, "victim_kills"
        td.helperMoving = true
        release_gate_lock(td.helper)
        local retreat = targetedPlan.HELPER_RETREAT
        td.helper.routes = { { x = retreat.x, z = retreat.z } }
        td.helper.wp, td.helper.arrived = 1, false
        td.helper.targetedArrived, td.helper.targetedRoute = false, false
        td.helper.meleeMoving = true
        td.helper.arriveTolerance, td.helper.waypointTolerance = FINAL_TOLERANCE, WAYPOINT_TOLERANCE
        td.helper.refresh = at
        print(string.format("M4_SOAK TARGETED SOFTENED run=%s elapsed=%.3f", runtime.banner.runId, at - td.windowStart))
      else
        progress_soften(at)
      end
    elseif td.stage == "victim_kills" then
      local victimHp, victimSession, victimBoat = role_count_hp(2)
      assert(victimHp and victimSession, "targeted_victim_lost")
      local victimKills = (perBot[td.victimKey].kills or 0) - (td.victimStartKills or 0)
      local nextStage = targetedPlan.next_stage(td.stage, { victimKills = victimKills })
      if nextStage ~= td.stage then
        td.victimFiveAt = at
        td.victimStreakAtFive = math.max(streaks[td.victimKey] or 0, victimSession.combat.streak or 0)
        td.stage = nextStage
        request_ace_aim(at)
        print(string.format("M4_SOAK TARGETED VICTIM_FIVE run=%s victim=%s streak=%d elapsed=%.3f",
          runtime.banner.runId, tostring(victimBoat.botId), td.victimStreakAtFive, at - td.windowStart))
      else
        local targetIndex = 12 + victimKills
        local targetHp2, targetSession = role_count_hp(targetIndex)
        if targetHp2 and targetSession and victimBoat.targetedArrived then
          submit_targeted_shot(victimBoat, victimSession, targetSession, at)
        end
      end
    elseif td.stage == "ace_kills" or td.stage == "transit" then
      local aceSession = reg.sessionsByAccount[td.aceKey]
      local aceStreak = math.max(streaks[td.aceKey] or 0, aceSession and aceSession.combat.streak or 0)
      if td.stage == "ace_kills" and aceStreak >= 9 and not td.victimMoving then
        local victimBoat = td.victim
        local target = targetedPlan.VICTIM_FINAL_STATION
        td.victimMoving, td.victimMoveAt = true, at
        release_gate_lock(victimBoat)
        victimBoat.routes = { { x = target.x, z = target.z } }
        victimBoat.wp, victimBoat.arrived, victimBoat.targetedArrived = 1, false, false
        victimBoat.meleeMoving, victimBoat.arriveTolerance = true, FINAL_TOLERANCE
        victimBoat.waypointTolerance, victimBoat.refresh = WAYPOINT_TOLERANCE, at
        print(string.format("M4_SOAK TARGETED VICTIM_MOVE run=%s aceStreak=%d elapsed=%.3f",
          runtime.banner.runId, aceStreak, at - td.windowStart))
      end
      if td.stage == "ace_kills" and aceStreak >= 10 then
        if start_godlike_transit(td.ace, aceSession, at) then
          td.tenthAt, td.stage = at, "transit"
          print(string.format("M4_SOAK TARGETED TEN run=%s ace=%s streak=%d elapsed=%.3f aimEnabled=%d",
            runtime.banner.runId, tostring(td.ace.botId), aceStreak, at - td.windowStart, stats.enabled))
        else
          td.lastError = "transit_start_pending"
        end
      end
    end
  end

  function api.tick(at)
    if not td or not batch then return end
    if batch.phase == "staging" then
      td.stagingStartedAt = td.stagingStartedAt or at
      local all = true
      for _, boat in ipairs(batch.mainBoats) do
        local session = reg.sessionsByAccount[boat.key]
        if not session then error("targeted_session_lost:" .. tostring(boat.key)) end
        if update_death(boat, session, at) then
          error("targeted_staging_death:" .. tostring(boat.botId))
        end
        if not stage_boat(boat, session, at) then all = false end
      end
      process_revive_queue(at)
      if all then
        batch.phase, td.stage = "ready", "ready"
        print(string.format("M4_SOAK TARGETED READY run=%s setup=%.3f roster=%d",
          runtime.banner.runId, at - started, #batch.mainBoats))
      end
    elseif batch.phase == "soaking" then
      fight_tick(at)
    elseif batch.phase == "completed" then
      process_revive_queue(at)
    end
  end

  function api.report(fields, at)
    local nowAt = at or now()
    local aceSession = td.aceKey and reg.sessionsByAccount[td.aceKey] or nil
    local victimSession = td.victimKey and reg.sessionsByAccount[td.victimKey] or nil
    local snapshot = td.finalAceSnapshot or (td.board and td.board:get_player_snapshot(td.aceKey) or nil)
    local top = td.finalAceBoardTop
    if not top then
      local maxRows = td.board and td.board:get_board("max_streak") or nil
      top = type(maxRows) == "table" and maxRows[1] or nil
    end
    local titles = td.finalAceTitles or (snapshot and snapshot.shipTitles) or {}
    local authorityStreak = td.finalAceAuthorityStreak
    if authorityStreak == nil then
      authorityStreak = aceSession and aceSession.combat and aceSession.combat.streak or 0
    end
    local function add(key, value) fields[#fields + 1] = key .. "=" .. tostring(value) end
    add("targeted", "true")
    add("targetedStage", td.stage)
    add("targetedError", token(td.lastError or "none"))
    add("targetedRoster", ROBOT_TOTAL)
    add("targetedAceBot", token(td.ace and td.ace.botId or "none"))
    add("targetedAcePlayerId", token(td.acePlayerId or "none"))
    add("targetedVictimBot", token(td.victim and td.victim.botId or "none"))
    add("targetedVictimPlayerId", token(td.victimPlayerId or (victimSession and victimSession.playerId) or "none"))
    add("targetedElapsed", string.format("%.3f", td.windowStart and (nowAt - td.windowStart) or 0))
    add("targetedSoftenedElapsed", string.format("%.3f",
      td.softenDoneAt and td.softenDoneAt - td.windowStart or 0))
    add("targetedVictimFiveElapsed", string.format("%.3f",
      td.victimFiveAt and td.victimFiveAt - td.windowStart or 0))
    add("targetedTenthElapsed", string.format("%.3f", td.tenthAt and td.tenthAt - td.windowStart or 0))
    add("targetedTransitElapsed", string.format("%.3f",
      td.doneAt and td.tenthAt and td.doneAt - td.tenthAt or 0))
    add("targetedDoneElapsed", string.format("%.3f", td.doneAt and td.doneAt - td.windowStart or 0))
    add("targetedAimEnabled", stats.enabled)
    add("targetedAimSelections", td.aimSelections or 0)
    add("targetedHarborAimBlocks", td.harborAimBlocks or 0)
    add("targetedHarborFireSubmits", td.harborFireSubmits or 0)
    add("targetedHarborFiresAccepted", td.harborFiresAccepted or 0)
    add("targetedVictimStreakAtFive", td.victimStreakAtFive or 0)
    add("targetedAceAuthorityStreak", authorityStreak)
    add("targetedAceBoardStreak", snapshot and snapshot.streak or 0)
    add("targetedAceAuthorityMaxStreak", snapshot and snapshot.maxStreak or 0)
    add("targetedAceBoardKills", snapshot and snapshot.kills or 0)
    add("targetedAceHasTerminator", snapshot and snapshot.hasTerminator == true)
    add("targetedAceRedName", snapshot and snapshot.isRedName == true)
    add("targetedAceBoardTitle", token(top and top.boardTitle or "none"))
    add("targetedAceShipTitles", token(table.concat(titles, ",")))
    add("targetedAceEarnedBounty", snapshot and snapshot.earnedBounty or 0)
    add("targetedAceCurrentBounty", snapshot and snapshot.currentBounty or 0)
    add("targetedBoardAceKills", td.boardAceKills or 0)
    add("targetedTerminatorAwards", td.terminatorAwards or 0)
    add("targetedTerminatorVictimTitles", token(td.terminatorVictimTitles ~= "" and td.terminatorVictimTitles or "none"))
    add("targetedBoardGodlikeBroadcasts", td.boardGodlikeBroadcasts or 0)
    add("targetedKillBroadcasts", td.killBroadcasts or 0)
    add("targetedObserverBroadcasts", td.observerBroadcasts or 0)
    add("targetedObserverDualBroadcasts", td.observerDualBroadcasts or 0)
    add("targetedDualBroadcasts", td.dualBroadcasts or 0)
    add("targetedShutdownBroadcasts", td.shutdownBroadcasts or 0)
    add("targetedShutdownEndedStreak", td.shutdownEndedStreak or 0)
    add("targetedShutdownVictim", token(td.shutdownVictimId or "none"))
    add("targetedStreakBroadcasts", td.streakBroadcasts or 0)
    add("targetedStreakBroadcastMax", td.streakBroadcastMax or 0)
    add("targetedGodlikeBroadcasts", td.godlikeBroadcasts or 0)
    add("targetedBoardHook", td.hookBoard == true)
    add("targetedAimHook", td.hookAim == true)
    add("targetedSoftHp", SOFT_HP)
    if victimSession and victimSession.combat then
      add("targetedVictimAlive", not combat.is_sunk(victimSession.combat))
    end
  end

  return api
end)()

local function start_window(at)
  local outsideCount = 0
  for _, boat in ipairs(batch.mainBoats) do
    local session = reg.sessionsByAccount[boat.key]
    local state = session and session.combat
    if session and session.shipPosition and state and not combat.is_sunk(state)
      and not combat.needs_first_choice(state)
      and not fleetGeometry.in_harbor(scene, session.shipPosition) then
      outsideCount = outsideCount + 1
      soak:set_bot_harbor_state(boat.key, true, at)
    end
  end
  if outsideCount ~= ROBOT_COUNT then
    return false, string.format("outside=%d/%d", outsideCount, ROBOT_COUNT)
  end
  local eval = soak:evaluate(at)
  if not (eval.ok and eval.state == soakLib.STATES.RUNNING) then
    return false, string.format("state=%s outside=%d/%d", tostring(eval.state), outsideCount, ROBOT_COUNT)
  end
  if #(eval.activeRosterIds or {}) ~= ROBOT_COUNT then
    return false, string.format("roster=%d/%d", #(eval.activeRosterIds or {}), ROBOT_COUNT)
  end
  windowStart = eval.windowStartSeconds
  phaseIndex = 1
  batch.phase = "soaking"
  print(string.format("M4_SOAK BEGIN run=%s attempt=%d windowStart=%.3f roster=%d capacity=%d",
    runtime.banner.runId, eval.attemptCount, windowStart, #rosterIds, registry.get_total_capacity(reg)))
  return true, eval
end
plan.start_window = start_window

local function tick(at)
  if not batch or stopped or failure then return end
  if plan.targetedHost and plan.targetedHost.is_active() and batch.phase ~= "forming" then
    plan.targetedHost.tick(at)
    return
  end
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
    if nextPhase ~= currentPhase then
      phaseIndex = nextPhase
      print(string.format("M4_SOAK PHASE run=%s index=%d name=%s elapsed=%.3f",
        runtime.banner.runId, nextPhase, PHASE_NAMES[nextPhase], elapsed))
      if nextPhase == 2 then
        local marked = plan.mark_melee_row(batch.mainBoats, function(b)
          if b.hunterMode or b.scenarioRole or b.firingPose or b.godlikeTransit or b.duelRole then return false end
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
    prepare_scenarios(at)
    for _, boat in ipairs(batch.mainBoats) do
      local session = reg.sessionsByAccount[boat.key]
      drive_boat(boat, session, at, phaseIndex or 1)
    end
    fire_scenarios(at)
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
  if batch and plan.targetedHost and plan.targetedHost.is_active() and batch.phase ~= "soaking" and victimKey then
    local position = victim.shipPosition
    print(string.format("M4_SOAK TARGETED SINK run=%s phase=%s victim=%s attacker=%s cause=%s self=%s x=%.1f z=%.1f elapsed=%.3f",
      tostring(runtime.banner.runId), tostring(batch.phase), tostring(victimKey), tostring(attackerKey or "none"),
      tostring(record.cause or "none"), tostring(record.selfInflicted == true),
      tonumber(position and position.x) or 0, tonumber(position and position.z) or 0, at - (started or at)))
  end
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
    local attackerBoat = boatByAccount[attackerKey]
    if attackerBoat and attackerBoat.hunterMode then
      stats.hunterKills = stats.hunterKills + 1
    end
    if attackerBoat and batch and not attackerBoat.reserve
      and not attackerBoat.scenarioRole and not attackerBoat.firingPose
      and not attackerBoat.godlikeTransit and not attackerBoat.godlikeTransitDone
      and not attackerBoat.duelRole
      and streak >= 6 and attackerBoat ~= batch.hunter then
      local current = batch.hunter
      if not current or not current.hunterMode or (streaks[current.key] or 0) < streak then
        if current and current.hunterMode then
          current.hunterMode = nil
          current.hunterActive = nil
          current.targetKey = nil
          current.routes = nil
          current.arrived = false
          current.refresh = at
        end
        attackerBoat.hunterMode = true
        attackerBoat.hunterActive = nil
        attackerBoat.hunterPatrolAngle = 0
        attackerBoat.hunterRefresh = at
        attackerBoat.targetKey = nil
        attackerBoat.routes = nil
        attackerBoat.arrived = false
        batch.hunter = attackerBoat
      end
    end
    bump("kills", 1, at)
    if streak >= bounty.GODLIKE_STREAK and not godlikeDone[attackerKey] then
      godlikeDone[attackerKey] = true
      stats.godlikeEvents = stats.godlikeEvents + 1
      bump("godlike", 1, at)
    end
  end
end

local function handle_scenario_impact(impact, at)
  local sc = batch and batch.scenario
  local shot = impact and impact.shot
  local salvo = shot and shot.salvo
  if not sc or not salvo or not salvo.id then return end
  local meta = sc.bySalvo[salvo.id]
  if not meta or meta.chest then return end
  local role = meta.role == "tree" and sc.tree or (meta.role == "gate" and sc.gate or nil)
  if not role or role.done or role.abandoned or role.state ~= "fired"
    or role.salvoId ~= salvo.id then
    return
  end
  local progress = plan.impact_progress(impact)
  if meta.role == "tree" then
    if impact.kind == "terrain" and progress >= 0.5 and progress <= 0.9 then
      role.done = true
      role.state = "done"
      role.obstacle = token(impact.obstacle or "terrain")
      role.progress = progress
      stats.treeBlocks = stats.treeBlocks + 1
      bump("treeBlocks", 1, at)
      print(string.format("M4_SOAK SCENARIO run=%s role=tree state=done obstacle=%s progress=%.3f",
        runtime.banner.runId, tostring(role.obstacle), progress))
      detach_role_boat(role, at)
      return
    end
  elseif meta.role == "gate" then
    if impact.kind == "gate"
      and (not role.gateName or not impact.obstacle or impact.obstacle == role.gateName) then
      role.done = true
      role.state = "done"
      role.obstacle = token(impact.obstacle or "gate")
      role.progress = progress
      stats.gateBlocks = stats.gateBlocks + 1
      bump("gateBlocks", 1, at)
      print(string.format("M4_SOAK SCENARIO run=%s role=gate state=done obstacle=%s progress=%.3f",
        runtime.banner.runId, tostring(role.obstacle), progress))
      detach_role_boat(role, at)
      return
    end
  end
  role.lastResult = token(impact.kind or "miss")
  role.progress = progress
end

local function handle_impact(impact, at)
  handle_scenario_impact(impact, at)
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
    local sc = batch and batch.scenario
    local chest = sc and sc.chest
    if chest and chest.started and not chest.done and object and object.position
      and math.abs(object.position.x) <= 2 and math.abs(object.position.z) <= 2 then
      local contestants = plan.same_batch_contestants(chest.shots, event, CHEST_CONTEST_TOLERANCE)
      if #contestants >= 2 then
        chest.done = true
        chest.sameBatch = true
        chest.contestants = contestants
        chest.pickedAt = event.time
        stats.chestContest = stats.chestContest + 1
        bump("chestContest", 1, at)
        for index = 1, 2 do
          local slot = chest.slots[index]
          slot.done = true
          slot.state = "done"
          if slot.boat then detach_role_boat(slot, at) end
        end
      end
    end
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
  if plan.targetedHost then plan.targetedHost.on_fire(sender, result) end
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
  local scenario = batch and batch.scenario
  local treeRole = scenario and scenario.tree
  local gateRole = scenario and scenario.gate
  local chestRole = scenario and scenario.chest
  local duel = batch and batch.duel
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
    "chestContest=" .. tostring(stats.chestContest),
    "treeBlocks=" .. tostring(stats.treeBlocks),
    "treeObstacle=" .. token(treeRole and treeRole.obstacle or "none"),
    "treeProgress=" .. string.format("%.3f", treeRole and treeRole.progress or 0),
    "gateBlocks=" .. tostring(stats.gateBlocks),
    "gateObstacle=" .. token(gateRole and gateRole.obstacle or "none"),
    "gateProgress=" .. string.format("%.3f", gateRole and gateRole.progress or 0),
    "reviveAccepted=" .. tostring(stats.reviveAccepted),
    "reviveRespawned=" .. tostring(stats.reviveRespawned),
    "reviveRedeparted=" .. tostring(stats.reviveRedeparted),
    "godlikeGateIn=" .. tostring(stats.godlikeGateIn),
    "godlikeGateOut=" .. tostring(stats.godlikeGateOut),
    "godlikeCenter=" .. tostring(stats.godlikeCenter),
    "hunterShots=" .. tostring(stats.hunterShots),
    "hunterKills=" .. tostring(stats.hunterKills),
    "duelState=" .. token(duel and duel.state or "none"),
    "duelReason=" .. token(duel and duel.reason or "none"),
    "duelAce=" .. token(duel and duel.ace and duel.ace.botId or "none"),
    "duelVictim=" .. token(duel and duel.victim and duel.victim.botId or "none"),
    "duelAceStreak=" .. tostring(duel and duel.ace and (streaks[duel.ace.key] or 0) or 0),
    "duelAceKills=" .. tostring(duel and duel.aceKills or 0),
    "treeState=" .. token(treeRole and treeRole.state or "none"),
    "treeAttempts=" .. tostring(treeRole and treeRole.attempts or 0),
    "treeResult=" .. token(treeRole and (treeRole.lastReason or treeRole.lastResult) or "none"),
    "gateState=" .. token(gateRole and gateRole.state or "none"),
    "gateAttempts=" .. tostring(gateRole and gateRole.attempts or 0),
    "gateResult=" .. token(gateRole and (gateRole.lastReason or gateRole.lastResult) or "none"),
    "chestState=" .. token(chestRole and (chestRole.done and "done" or (chestRole.started and "started" or "pending")) or "none"),
    "chestAttempts=" .. tostring(chestRole and chestRole.attempts or 0),
  }
  if plan.targetedHost and plan.targetedHost.is_active() then plan.targetedHost.report(fields, at) end
  local line = table.concat(fields, " ")
  if cleaned then
    finalSample = line
    print("M4_SOAK RESULT " .. line)
    batch.phase = "stoppedClean"
  end
  return line
end

function probe.start(targetBots, targetWindowSeconds, options)
  assert(not batch and not stopped, "M4 soak 已启动")
  local targetedRequested = type(options) == "table" and options.targeted == true
  local wantBots = math.floor(tonumber(targetBots) or DEFAULT_ROBOT_COUNT)
  if targetedRequested then
    wantBots = plan.targetedHost.robot_count()
    ROBOT_COUNT = wantBots
    RESERVE_COUNT = 0
    WINDOW_SECONDS = plan.targetedHost.window_seconds()
    WAVE_TARGETS = { ROBOT_COUNT }
  else
    assert(wantBots >= 8 and wantBots <= 100, "invalid_target_bots")
    ROBOT_COUNT = wantBots
    RESERVE_COUNT = wantBots >= 100 and DEFAULT_RESERVE_COUNT or 0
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
  end
  TOTAL_SLOTS = 1 + ROBOT_COUNT + RESERVE_COUNT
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
  pendingRevives = {}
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
  if targetedRequested then plan.targetedHost.activate() end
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
  if plan.targetedHost and plan.targetedHost.is_active() then
    plan.targetedHost.arm()
    return probe.read()
  end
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
  if plan.targetedHost and plan.targetedHost.is_active() then
    plan.targetedHost.begin()
    return probe.read()
  end
  if batch.phase == "soaking" or batch.phase == "completed" then return probe.read() end
  assert(batch.phase == "ready", "未完成集结或自瞄未开启")
  local startedOk, reason = start_window(now())
  assert(startedOk, "soak 窗口未启动:" .. tostring(reason))
  return probe.read()
end

function probe.stop()
  if batch and not stopped then
    stopped = now()
    if plan.targetedHost then plan.targetedHost.stop(stopped) end
    pcall(restore_duel_aim, batch.duel, stopped, "on")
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

function probe.start_targeted()
  return probe.start(nil, nil, { targeted = true })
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
    "chestContest=" .. tostring(extra.chestContest or 0),
    "treeBlocks=" .. tostring(extra.treeBlocks or 0),
    "gateBlocks=" .. tostring(extra.gateBlocks or 0),
    "reviveAccepted=" .. tostring(extra.reviveAccepted or 0),
    "reviveRespawned=" .. tostring(extra.reviveRespawned or 0),
    "reviveRedeparted=" .. tostring(extra.reviveRedeparted or 0),
    "godlikeGateIn=" .. tostring(extra.godlikeGateIn or 0),
    "godlikeGateOut=" .. tostring(extra.godlikeGateOut or 0),
    "godlikeCenter=" .. tostring(extra.godlikeCenter or 0),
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
plan.targeted = plan.targetedHost.plan
main.m4Soak600Probe = probe
return probe.read()
