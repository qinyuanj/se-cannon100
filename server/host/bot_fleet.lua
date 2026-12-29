local constants = require("common.core.constants")
local combat = require("common.protocol.combat_protocol")
local weapons = require("common.domain.weapons")
local geometry = require("server.rules.combat_geometry")
local registry = require("server.rules.session_registry")
local local_bot = require("server.rules.local_bot")
local datastore_governor = require("server.rules.datastore_governor")

local fleet = {}
fleet.__index = fleet
local SIZES = { [8] = true, [32] = true, [64] = true, [100] = true }
local GRID_SIDE = 5
local OUTER_METERS, SPACING_METERS = 64, 8
local INNER_METERS = OUTER_METERS - (GRID_SIDE - 1) * SPACING_METERS
local ARRIVAL_METERS = 0.35
local BRAKING_METERS = constants.SHIP_BASE_SPEED * constants.SHIP_MAX_STEP_SECONDS
local FIRST_CHOICE_TIMEOUT_SECONDS = 30
local SMALL_FLEET_SIZE = 8
local SMALL_EAST_NEAR_Z_METERS = INNER_METERS + 4
-- 非东港双船南北相距 20m，确保落入满阶默认霰弹 25m 射程内持续交火且不触港界。
local SMALL_PAIRED_GAP_METERS = 20
local SMALL_PAIRED_OFFSET_X_METERS = 12

-- 每道门外从远到近逐排停船，最内侧的转弯航道最后才占用。
local function course(batch, position)
  local reg = batch.runner.runtime.registry
  local harbor = geometry.harbor_at(reg.scene or reg.harbor, position) or reg.harbor
  local center = harbor.center
  local east = position.x > center.x
  local multiHarbor = reg.scene and type(reg.scene.harbors) == "table" and #reg.scene.harbors > 1
  if multiHarbor and batch.size == SMALL_FLEET_SIZE then
    local paired = batch.smallCounts[harbor] or 0
    batch.smallCounts[harbor] = paired + 1
    local gate = harbor.gates[east and 2 or 1]
    local sideX = east and INNER_METERS or -INNER_METERS
    if harbor == reg.harbor then
      -- 东港与玩家保持 28m 南北对位，兼顾首轮齐射命中与玩家 6s 操船检查存活。
      local column = OUTER_METERS - paired * SPACING_METERS
      return {
        geometry.gate_center(gate),
        { x = center.x + sideX, z = center.z + INNER_METERS },
        { x = center.x - column, z = center.z + SMALL_EAST_NEAR_Z_METERS },
      }
    end
    local targetZ = paired % 2 == 0 and (OUTER_METERS - SMALL_PAIRED_GAP_METERS) or OUTER_METERS
    return {
      geometry.gate_center(gate),
      { x = center.x + sideX, z = center.z + INNER_METERS },
      { x = center.x - SMALL_PAIRED_OFFSET_X_METERS, z = center.z + targetZ },
    }
  end
  local directions = batch.lanes[harbor]
  if not directions then
    directions = { west = { north = 1, south = 0 }, east = { north = 0, south = 0 } }
    batch.lanes[harbor] = directions
  end
  local lanes = east and directions.east or directions.west
  local north = lanes.north <= lanes.south
  local lane = north and "north" or "south"
  local index = lanes[lane]
  lanes[lane] = index + 1
  local gate = harbor.gates[east and (north and 2 or 3) or (north and 1 or 4)]
  local function offset(x, z)
    return { x = center.x + (east and x or -x), z = center.z + (north and z or -z) }
  end
  local row = OUTER_METERS - math.floor(index / GRID_SIDE) * SPACING_METERS
  local column = OUTER_METERS - index % GRID_SIDE * SPACING_METERS
  return {
    geometry.gate_center(gate),
    offset(INNER_METERS, INNER_METERS), offset(INNER_METERS, row), offset(column, row),
  }
end

function fleet.start(runner, size)
  if not runner.enabled then return nil, runner.gateReason end
  local isolation = runner.profileBridge.isolation
  if not isolation.testScope:match("^m1_contest_load%w+$") then return nil, "load_scope_required" end
  if not SIZES[size] then return nil, "invalid_size" end
  local reg = runner.runtime.registry
  local sessions = registry.list_active_sessions(reg)
  local player = sessions[1]
  if #sessions ~= 1 or player.actorKind ~= constants.ACTOR_KINDS.PLAYER
    or not player.shipPosition or geometry.in_harbor(reg.scene or reg.harbor, player.shipPosition) then
    return nil, "player_not_outside"
  end
  local release = registry.open_bot_slots(reg, size)
  if not release then return nil, "capacity_unavailable" end
  return setmetatable({
    runner = runner, release = release, size = size, boats = {}, phase = "sailing",
    lanes = {}, smallCounts = {},
  }, fleet)
end

local function steer(batch, boat, position, now)
  if not boat.points then
    boat.points = course(batch, position)
    boat.index = 1
  end
  while boat.points[boat.index] do
    local target = boat.points[boat.index]
    local dx, dz = target.x - position.x, target.z - position.z
    local distance = math.sqrt(dx * dx + dz * dz)
    if distance > ARRIVAL_METERS then
      if now >= boat.refresh or distance < BRAKING_METERS then
        local throttle = math.min(1, distance / BRAKING_METERS)
        local result = batch.runner:submit_turn(boat.key, dx / distance, dz / distance, throttle)
        assert(result.accepted, result.reason)
        boat.refresh = now + constants.CONTROL_INPUT_KEEPALIVE_SECONDS
      end
      return
    end
    boat.index = boat.index + 1
    boat.refresh = now
  end
  local result = batch.runner:submit_stop(boat.key)
  assert(result.accepted, result.reason)
  boat.arrived = true
end

function fleet:step(now)
  if self.phase ~= "sailing" then return self.phase end
  local reg = self.runner.runtime.registry
  local canSpawn, formed = true, true
  for _, boat in ipairs(self.boats) do
    local session = reg.sessionsByAccount[boat.key]
    assert(session and session.recoveryStatus ~= constants.RECOVERY_STATUS.FAILED, boat.key)
    if not boat.arrived then
      if not session.shipPosition or geometry.in_harbor(reg.scene or reg.harbor, session.shipPosition) then
        canSpawn = false
      end
      if session.shipPosition then
        if not combat.needs_first_choice(session.combat) then
          steer(self, boat, session.shipPosition, now)
        else
          if not boat.firstChoiceDeadline then
            boat.firstChoiceDeadline = now + FIRST_CHOICE_TIMEOUT_SECONDS
            local window = self.runner.profileBridge.store.governor.throttleWindowSeconds
            boat.firstChoiceLimit = boat.firstChoiceDeadline + (window or datastore_governor.DEFAULT_THROTTLE_WINDOW_SECONDS)
          end
          assert(now < boat.firstChoiceDeadline, "first_choice_timeout")
          if now >= (boat.firstChoicePollAt or now) then
            local result = self.runner:choose_first_skill(boat.key, now)
            assert(result.pending or result.accepted or result.retryAtSeconds, result.reason)
            boat.firstChoicePollAt = result.retryAtSeconds or now + constants.SYNC_RETRY_INTERVAL_SECONDS
            if result.retryAtSeconds then
              local afterRetry = result.retryAtSeconds + FIRST_CHOICE_TIMEOUT_SECONDS
              boat.firstChoiceDeadline = math.max(boat.firstChoiceDeadline, math.min(boat.firstChoiceLimit, afterRetry))
            end
          end
        end
      end
      formed = formed and boat.arrived
    end
  end
  if canSpawn and #self.boats < self.size - 1 then
    local wave = math.min(#reg.harbor.berths, self.size - 1 - #self.boats)
    for _ = 1, wave do
      local result = self.runner:spawn_bot("load_" .. (#self.boats + 1))
      assert(result.ok, result.reason)
      self.boats[#self.boats + 1] = {
        key = result.identity.accountKey, entryId = result.session.entryId, refresh = now,
      }
    end
  elseif formed then
    self.phase = "formed"
  end
  return self.phase
end

function fleet:fire(now)
  if self.phase ~= "formed" then return false end
  local runtime = self.runner.runtime
  local sessions = registry.list_active_sessions(runtime.registry)
  assert(#sessions == self.size, "船队数量变化")
  self.phase = "firing"
  local totals = { cannon = 0, torpedo = 0, volleyShips = 0, volleyPlayers = 0 }
  for _, session in ipairs(sessions) do
    for _, weapon in ipairs({ "cannon", "torpedo" }) do
      local id = session.voyageId .. ":load:" .. weapon
      local intent = assert(combat.build_weapon_intent(session.entryId, session.voyageId, id, {
        weapon = weapon, aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1,
      }, session.connectionEpoch))
      local result = runtime:submit_weapon_intent(session, intent, now)
      local receipt = result.action == "receipt" and result.message
      assert(receipt and receipt.accepted, receipt and receipt.reason or result.action)
      local salvo = receipt.salvo
      local registered = runtime.areaState.objects[salvo.id]
      local tier = session.combat.hullTier or 1
      local expected = weapons.shot_count(weapon, tier)
      assert(salvo.voyageId == session.voyageId and salvo.firedAt == now and salvo.weapon == weapon
        and salvo.hullTier == tier and #salvo.inFlight == expected and result.shot
        and runtime.areaState.shotsBySalvo[salvo.id] == result.shot and registered
        and #registered.inFlight == expected, "齐射回执异常")
      for i = 1, expected do
        assert(salvo.inFlight[i] == i and registered.inFlight[i] == i, "在途弹序异常")
      end
      totals[weapon] = totals[weapon] + #salvo.inFlight
    end
    totals.volleyShips = totals.volleyShips + 1
    if session.actorKind == constants.ACTOR_KINDS.PLAYER then
      totals.volleyPlayers = totals.volleyPlayers + 1
    end
  end
  return totals
end

function fleet:stop()
  if self.phase == "stopped" then return end
  self.phase = "stopped"
  self.runner:stop()
  self.release()
end

function fleet:cleared()
  if self.phase ~= "stopped" then return false end
  local bridge = self.runner.profileBridge
  local unresolved = {}
  for _, save in ipairs(bridge.store:list_unresolved_saves()) do unresolved[save.accountKey] = true end
  for _, boat in ipairs(self.boats) do
    local status = self.runner:get_bot_status(boat.key)
    if status.bot.phase ~= local_bot.PHASES.DESTROYED or not status.residual.isClean
      or bridge.inFlightRecoveryEntries[boat.entryId] or unresolved[boat.key]
      or bridge.store:pending_acquire_count(boat.key) > 0 then return false end
  end
  return true
end

return fleet
