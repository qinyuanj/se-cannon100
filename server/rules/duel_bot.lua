-- 服务端 Studio 双船剧本机器人：按真实操船规则从第二泊位出港，绕开停泊玩家后
-- 建成面对面试射线。只生成操控计划与站位判定，不直接改船位、航向或战斗状态。
local constants = require("common.m0.constants")
local route_config = require("common.m0.route_config")

local duel_bot = {
  DISTANCE_METERS = 30.65,
  DISTANCE_TOLERANCE_METERS = 0.05,
  LATERAL_TOLERANCE_METERS = 0.05,
  HEADING_SOUTH_DEG = 180,
  HEADING_TOLERANCE_DEG = 0.05,
  PLAYER_MARK_RADIUS_METERS = 4,
  PLAYER_NORTH_COS_MIN = 0.999,
  BOT_BERTH_RADIUS_METERS = 0.5,
  TRANSIT_EPSILON_METERS = 0.0005,
  STOP_EPSILON_METERS = 0.005,
  PATH_PLAYER_MARGIN_METERS = 1,
}

local function finite(value)
  return type(value) == "number" and value == value
    and value ~= math.huge and value ~= -math.huge
end

local function position_ok(position)
  return type(position) == "table"
    and finite(position.x) and finite(position.y) and finite(position.z)
end

local function pose_ok(pose)
  return type(pose) == "table" and position_ok(pose.position) and finite(pose.headingDeg)
end

local function angle_delta(fromDeg, toDeg)
  local delta = (toDeg - fromDeg) % 360
  if delta > 180 then
    delta = delta - 360
  end
  return delta
end

local function segment_distance(point, a, b)
  local dx, dz = b.x - a.x, b.z - a.z
  local lengthSquared = dx * dx + dz * dz
  local ratio = 0
  if lengthSquared > 0 then
    ratio = ((point.x - a.x) * dx + (point.z - a.z) * dz) / lengthSquared
    ratio = math.max(0, math.min(1, ratio))
  end
  local x, z = a.x + dx * ratio, a.z + dz * ratio
  return math.sqrt((point.x - x) ^ 2 + (point.z - z) ^ 2)
end

function duel_bot.new(config)
  local cfg = type(config) == "table" and config or {}
  return {
    botId = cfg.botId,
    phase = "idle",
    reason = nil,
    anchor = nil,
    waypoints = {},
    legIndex = 0,
    startedAtSeconds = nil,
    completedAtSeconds = nil,
  }
end

function duel_bot.validate_player(pose)
  local mark = route_config.get_approach()[6]
  if not pose_ok(pose) then
    return {
      ok = false,
      reason = "player_pose_missing",
      mark = mark,
      markDistance = math.huge,
      northCos = -1,
    }
  end
  local dx, dz = pose.position.x - mark.x, pose.position.z - mark.z
  local markDistance = math.sqrt(dx * dx + dz * dz)
  local northCos = math.cos(math.rad(pose.headingDeg))
  local ok = pose.isMoving ~= true
    and markDistance <= duel_bot.PLAYER_MARK_RADIUS_METERS
    and northCos >= duel_bot.PLAYER_NORTH_COS_MIN
  local reason = nil
  if pose.isMoving == true then
    reason = "player_moving"
  elseif markDistance > duel_bot.PLAYER_MARK_RADIUS_METERS then
    reason = "player_not_at_mark"
  elseif northCos < duel_bot.PLAYER_NORTH_COS_MIN then
    reason = "player_not_north"
  end
  return {
    ok = ok,
    reason = reason,
    mark = mark,
    markDistance = markDistance,
    northCos = northCos,
  }
end

function duel_bot.validate_bot_start(botPose, harbor)
  local berth = harbor and harbor.berths and harbor.berths[2] or nil
  if not pose_ok(botPose) or not position_ok(berth) then
    return {
      ok = false,
      reason = "bot_pose_missing",
      berthDistance = math.huge,
    }
  end
  local dx, dz = botPose.position.x - berth.x, botPose.position.z - berth.z
  local berthDistance = math.sqrt(dx * dx + dz * dz)
  local ok = berthDistance <= duel_bot.BOT_BERTH_RADIUS_METERS
  local reason = nil
  if not ok then
    reason = "bot_not_at_second_berth"
  end
  return {
    ok = ok,
    reason = reason,
    berthDistance = berthDistance,
  }
end

function duel_bot.min_player_clearance(waypoints, playerPosition)
  local best = math.huge
  for index = 1, #waypoints - 1 do
    local distance = segment_distance(playerPosition, waypoints[index], waypoints[index + 1])
    if distance < best then
      best = distance
    end
  end
  return best
end

function duel_bot.build_waypoints(anchor, harbor)
  if not pose_ok(anchor) then
    return nil, "player_pose_missing"
  end
  local gate = harbor and harbor.gates and harbor.gates[1] or nil
  if not gate or not position_ok(gate.a) or not position_ok(gate.b) then
    return nil, "northwest_gate_missing"
  end

  local approach = route_config.get_approach()
  local waypoints = {}
  for index = 1, 5 do
    local point = approach[index]
    waypoints[#waypoints + 1] = {
      x = point.x,
      z = point.z,
      kind = index == 4 and "gate" or "approach",
    }
  end

  -- 门外从西侧出口向东北绕开停在第六折点的玩家，再回北侧对齐正南航线。
  local bypassX = gate.b.x - 0.5
  local bypassZ = anchor.position.z + 1
  local topZ = anchor.position.z + 38.5
  waypoints[#waypoints + 1] = { x = bypassX, z = bypassZ, kind = "player_bypass" }
  waypoints[#waypoints + 1] = { x = bypassX, z = topZ, kind = "north_run" }
  waypoints[#waypoints + 1] = { x = anchor.position.x, z = topZ, kind = "align" }
  waypoints[#waypoints + 1] = {
    x = anchor.position.x,
    z = anchor.position.z + duel_bot.DISTANCE_METERS,
    kind = "final",
    final = true,
    headingDeg = duel_bot.HEADING_SOUTH_DEG,
  }

  local minimumClearance = duel_bot.PATH_PLAYER_MARGIN_METERS + constants.SHIP_COLLISION_RADIUS * 2
  local clearance = duel_bot.min_player_clearance(waypoints, anchor.position)
  if clearance < minimumClearance then
    return nil, "player_path_blocked", clearance
  end
  return waypoints, nil, clearance
end

function duel_bot.begin_sail(state, params)
  assert(type(state) == "table", "state required")
  assert(type(params) == "table", "params required")
  if state.phase == "sailing" or state.phase == "arrived" then
    return { ok = true, deduplicated = true, phase = state.phase }
  end
  local playerCheck = duel_bot.validate_player(params.playerPose)
  if not playerCheck.ok then
    return { ok = false, reason = playerCheck.reason, playerCheck = playerCheck }
  end
  local botCheck = duel_bot.validate_bot_start(params.botPose, params.harbor)
  if not botCheck.ok then
    return { ok = false, reason = botCheck.reason, botCheck = botCheck }
  end
  local waypoints, reason, clearance = duel_bot.build_waypoints(params.playerPose, params.harbor)
  if not waypoints then
    return { ok = false, reason = reason, playerClearance = clearance }
  end

  state.phase = "sailing"
  state.reason = nil
  local anchorPosition = {
    x = params.playerPose.position.x,
    y = params.playerPose.position.y,
    z = params.playerPose.position.z,
  }
  state.anchor = {
    x = anchorPosition.x,
    y = anchorPosition.y,
    z = anchorPosition.z,
    position = anchorPosition,
    headingDeg = params.playerPose.headingDeg,
  }
  state.waypoints = waypoints
  state.legIndex = 1
  state.startedAtSeconds = tonumber(params.nowSeconds) or 0
  state.completedAtSeconds = nil
  return {
    ok = true,
    phase = state.phase,
    waypointCount = #waypoints,
    playerClearance = clearance,
  }
end

function duel_bot.step(state, botPose, nowSeconds)
  assert(type(state) == "table", "state required")
  if state.phase ~= "sailing" then
    return { action = "wait", phase = state.phase }
  end
  if not pose_ok(botPose) then
    return { action = "wait", phase = state.phase, reason = "bot_pose_missing" }
  end

  local waypoints = state.waypoints
  while state.legIndex <= #waypoints do
    local waypoint = waypoints[state.legIndex]
    local dx = waypoint.x - botPose.position.x
    local dz = waypoint.z - botPose.position.z
    local remaining = math.sqrt(dx * dx + dz * dz)
    local final = waypoint.final == true
    local epsilon = final and duel_bot.STOP_EPSILON_METERS or duel_bot.TRANSIT_EPSILON_METERS
    if remaining > epsilon then
      local dirX, dirZ = dx / remaining, dz / remaining
      if final then
        dirX, dirZ = 0, -1
      end
      local baseSpeed = finite(botPose.baseSpeed) and botPose.baseSpeed > 0
        and botPose.baseSpeed or constants.SHIP_BASE_SPEED
      -- 以规则允许的最大单步位移限速，任意合法仿真步长都不会跨过目标点。
      local maxStepDistance = baseSpeed * constants.SHIP_MAX_STEP_SECONDS
      local throttle = remaining >= maxStepDistance and 1 or math.max(0.000001, remaining / maxStepDistance)
      return {
        action = "turn",
        dirX = dirX,
        dirZ = dirZ,
        throttle = math.min(1, throttle),
        phase = state.phase,
        waypointIndex = state.legIndex,
        waypointCount = #waypoints,
        kind = waypoint.kind,
        remaining = remaining,
      }
    end
    if final then
      state.phase = "arrived"
      state.completedAtSeconds = tonumber(nowSeconds) or 0
      return {
        action = "stop",
        phase = state.phase,
        waypointIndex = state.legIndex,
        waypointCount = #waypoints,
        kind = waypoint.kind,
        remaining = remaining,
      }
    end
    state.legIndex = state.legIndex + 1
  end

  state.phase = "arrived"
  state.completedAtSeconds = tonumber(nowSeconds) or 0
  return { action = "stop", phase = state.phase, waypointIndex = state.legIndex, waypointCount = #waypoints }
end

function duel_bot.measure(state, botPose, playerPose)
  local anchor = state and state.anchor or nil
  local reference = pose_ok(playerPose) and playerPose or anchor
  local result = {
    phase = state and state.phase or "idle",
    waypointIndex = state and state.legIndex or 0,
    waypointCount = state and #state.waypoints or 0,
    gapMeters = math.huge,
    lateralMeters = math.huge,
    distanceMeters = math.huge,
    headingErrorDeg = math.huge,
    anchorGapMeters = math.huge,
    anchorLateralMeters = math.huge,
    playerCheck = nil,
    duelReady = false,
  }
  if type(reference) == "table" and position_ok(reference.position) and finite(reference.headingDeg) then
    local yaw = math.rad(reference.headingDeg)
    local forwardX, forwardZ = math.sin(yaw), math.cos(yaw)
    if pose_ok(botPose) then
      local dx, dz = botPose.position.x - reference.position.x, botPose.position.z - reference.position.z
      result.gapMeters = dx * forwardX + dz * forwardZ
      result.lateralMeters = dx * forwardZ - dz * forwardX
      result.distanceMeters = math.sqrt(dx * dx + dz * dz)
      result.headingErrorDeg = math.abs(angle_delta(duel_bot.HEADING_SOUTH_DEG, botPose.headingDeg))
    end
    if anchor and pose_ok(botPose) then
      local dx, dz = botPose.position.x - anchor.x, botPose.position.z - anchor.z
      result.anchorGapMeters = dx * forwardX + dz * forwardZ
      result.anchorLateralMeters = dx * forwardZ - dz * forwardX
    end
  end
  result.playerCheck = duel_bot.validate_player(playerPose)
  result.duelReady = result.phase == "arrived"
    and pose_ok(botPose)
    and botPose.isMoving ~= true
    and result.playerCheck.ok
    and math.abs(result.gapMeters - duel_bot.DISTANCE_METERS) <= duel_bot.DISTANCE_TOLERANCE_METERS
    and math.abs(result.lateralMeters) <= duel_bot.LATERAL_TOLERANCE_METERS
    and result.headingErrorDeg <= duel_bot.HEADING_TOLERANCE_DEG
  return result
end

function duel_bot.cancel(state, reason, nowSeconds)
  if type(state) ~= "table" then
    return
  end
  state.phase = "cancelled"
  state.reason = reason or "cancelled"
  state.completedAtSeconds = tonumber(nowSeconds) or 0
end

return duel_bot
