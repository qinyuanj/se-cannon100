-- 服务端简化船体权威操控、超时停船与碰撞校正规则（纯 Lua，零引擎依赖）。
-- 不变式：同一步所有船体基于步起始位姿统一计算候选位姿并经确定性碰撞校正后写回；
-- 历史已关闭入场/出船、旧连接代次及同代次非严格递增输入序号一律拒绝，不污染当前船位与航向。
local constants = require("common.core.constants")
local protocol = require("common.protocol.protocol")
local sprint = require("common.domain.ship_stats").resolve({}).sprint
local continuous_effects = require("server.rules.continuous_effects")

local ship_control = {}

local COLLISION_SOLVE_ITERATIONS = 4
local EPSILON = constants.SHIP_DIRECTION_EPSILON
local TIME_EPSILON = 1e-9

local function is_finite_number(value)
  return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function normalize_heading_deg(deg)
  local angle = (tonumber(deg) or 0) % 360
  if angle < 0 then
    angle = angle + 360
  end
  return angle
end

local function clamp(value, minValue, maxValue)
  if value < minValue then
    return minValue
  end
  if value > maxValue then
    return maxValue
  end
  return value
end

local function heading_from_dir(dirX, dirZ)
  return normalize_heading_deg(math.deg(math.atan(dirX, dirZ)))
end

local function clone_ship(ship)
  if not ship then
    return nil
  end
  return {
    accountKey = ship.accountKey,
    entryId = ship.entryId,
    voyageId = ship.voyageId,
    spawnOrder = ship.spawnOrder,
    position = { x = ship.position.x, y = ship.position.y, z = ship.position.z },
    headingDeg = ship.headingDeg,
    radius = ship.radius,
    baseSpeed = ship.baseSpeed,
    lastInputEpoch = ship.lastInputEpoch,
    lastInputSeq = ship.lastInputSeq,
    moveDirX = ship.moveDirX,
    moveDirZ = ship.moveDirZ,
    throttle = ship.throttle,
    isMoving = ship.isMoving,
    lastValidInputAtSeconds = ship.lastValidInputAtSeconds,
    stopReason = ship.stopReason,
    collidedShore = ship.collidedShore == true,
    collidedShip = ship.collidedShip == true,
  }
end

local function normalize_obstacle(item, index)
  if type(item) ~= "table" then
    return nil
  end
  local kind = item.kind
  local id = tostring(item.id or ("obstacle_" .. tostring(index)))
  if kind == "circle" then
    local radius = tonumber(item.radius)
    if is_finite_number(item.x) and is_finite_number(item.z) and is_finite_number(radius) and radius > 0 then
      return {
        id = id,
        kind = "circle",
        x = item.x,
        z = item.z,
        radius = radius,
      }
    end
  elseif kind == "aabb" then
    if is_finite_number(item.minX) and is_finite_number(item.maxX)
      and is_finite_number(item.minZ) and is_finite_number(item.maxZ) then
      return {
        id = id,
        kind = "aabb",
        minX = math.min(item.minX, item.maxX),
        maxX = math.max(item.minX, item.maxX),
        minZ = math.min(item.minZ, item.maxZ),
        maxZ = math.max(item.minZ, item.maxZ),
      }
    end
  end
  return nil
end

local function ordered_ships(state)
  local list = {}
  for _, ship in pairs(state.shipsByAccount) do
    list[#list + 1] = ship
  end
  table.sort(list, function(a, b)
    return a.spawnOrder < b.spawnOrder
  end)
  return list
end

local function clear_motion(ship, reason)
  ship.moveDirX = 0
  ship.moveDirZ = 0
  ship.throttle = 0
  ship.isMoving = false
  ship.stopReason = reason
end

function ship_control.new(config)
  local cfg = type(config) == "table" and config or {}
  local obstacles = {}
  if type(cfg.shoreObstacles) == "table" then
    for index, item in ipairs(cfg.shoreObstacles) do
      local normalized = normalize_obstacle(item, index)
      if normalized then
        obstacles[#obstacles + 1] = normalized
      end
    end
  end

  local seaBounds = nil
  if type(cfg.seaBounds) == "table"
    and is_finite_number(cfg.seaBounds.minX) and is_finite_number(cfg.seaBounds.maxX)
    and is_finite_number(cfg.seaBounds.minZ) and is_finite_number(cfg.seaBounds.maxZ) then
    seaBounds = {
      minX = math.min(cfg.seaBounds.minX, cfg.seaBounds.maxX),
      maxX = math.max(cfg.seaBounds.minX, cfg.seaBounds.maxX),
      minZ = math.min(cfg.seaBounds.minZ, cfg.seaBounds.maxZ),
      maxZ = math.max(cfg.seaBounds.minZ, cfg.seaBounds.maxZ),
    }
  end

  return {
    baseSpeed = is_finite_number(cfg.baseSpeed) and cfg.baseSpeed > 0
      and cfg.baseSpeed or constants.SHIP_BASE_SPEED,
    shipRadius = is_finite_number(cfg.shipRadius) and cfg.shipRadius > 0
      and cfg.shipRadius or constants.SHIP_COLLISION_RADIUS,
    inputTimeoutSeconds = is_finite_number(cfg.inputTimeoutSeconds) and cfg.inputTimeoutSeconds > 0
      and cfg.inputTimeoutSeconds or constants.CONTROL_INPUT_TIMEOUT_SECONDS,
    maxStepSeconds = is_finite_number(cfg.maxStepSeconds) and cfg.maxStepSeconds > 0
      and cfg.maxStepSeconds or constants.SHIP_MAX_STEP_SECONDS,
    shoreObstacles = obstacles,
    seaBounds = seaBounds,
    spawnSeq = 0,
    shipsByAccount = {},
    closedEntryIds = {},
    closedVoyageIds = {},
  }
end

function ship_control.set_shore_obstacles(state, obstacles)
  local nextList = {}
  if type(obstacles) == "table" then
    for index, item in ipairs(obstacles) do
      local normalized = normalize_obstacle(item, index)
      if normalized then
        nextList[#nextList + 1] = normalized
      end
    end
  end
  state.shoreObstacles = nextList
  return #nextList
end

function ship_control.add_shore_obstacle(state, obstacle)
  local normalized = normalize_obstacle(obstacle, #state.shoreObstacles + 1)
  if not normalized then
    return false
  end
  state.shoreObstacles[#state.shoreObstacles + 1] = normalized
  return true
end

function ship_control.register_ship(state, params, nowSeconds)
  assert(type(params) == "table", "params must be a table")
  assert(type(params.accountKey) == "string" and #params.accountKey > 0, "accountKey required")
  assert(type(params.entryId) == "string" and #params.entryId > 0, "entryId required")
  assert(type(params.voyageId) == "string" and #params.voyageId > 0, "voyageId required")

  local prev = state.shipsByAccount[params.accountKey]
  if prev then
    if prev.entryId ~= params.entryId then
      state.closedEntryIds[prev.entryId] = true
    end
    if prev.voyageId ~= params.voyageId then
      state.closedVoyageIds[prev.voyageId] = true
    end
  end

  state.spawnSeq = state.spawnSeq + 1
  local pos = type(params.position) == "table" and params.position or { x = 0, y = 0, z = 0 }
  local ship = {
    accountKey = params.accountKey,
    entryId = params.entryId,
    voyageId = params.voyageId,
    spawnOrder = state.spawnSeq,
    position = {
      x = is_finite_number(pos.x) and pos.x or 0,
      y = is_finite_number(pos.y) and pos.y or 0,
      z = is_finite_number(pos.z) and pos.z or 0,
    },
    headingDeg = normalize_heading_deg(params.headingDeg),
    radius = is_finite_number(params.radius) and params.radius > 0
      and params.radius or state.shipRadius,
    baseSpeed = is_finite_number(params.baseSpeed) and params.baseSpeed > 0
      and params.baseSpeed or state.baseSpeed,
    lastInputEpoch = 1,
    lastInputSeq = 0,
    moveDirX = 0,
    moveDirZ = 0,
    throttle = 0,
    isMoving = false,
    lastValidInputAtSeconds = is_finite_number(nowSeconds) and nowSeconds or 0,
    stopReason = "idle",
    collidedShore = false,
    collidedShip = false,
  }
  state.shipsByAccount[params.accountKey] = ship
  return {
    action = "registered",
    ship = clone_ship(ship),
  }
end

function ship_control.unregister_ship(state, accountKey, entryId, voyageId, keepEntry)
  local ship = state.shipsByAccount[accountKey]
  if not ship or (entryId and ship.entryId ~= entryId) or (voyageId and ship.voyageId ~= voyageId) then
    return { action = "ignored" }
  end
  if not keepEntry then state.closedEntryIds[ship.entryId] = true end
  state.closedVoyageIds[ship.voyageId] = true
  state.shipsByAccount[accountKey] = nil
  return {
    action = "unregistered",
    accountKey = accountKey,
    entryId = ship.entryId,
    voyageId = ship.voyageId,
  }
end

function ship_control.stop_ship(state, accountKey, reason)
  local ship = state.shipsByAccount[accountKey]
  if not ship then
    return { action = "ignored", reason = constants.REJECT_REASON.SHIP_NOT_FOUND }
  end
  clear_motion(ship, reason or "stop_command")
  return {
    action = "stopped",
    ship = clone_ship(ship),
  }
end

function ship_control.get_ship(state, accountKey)
  return clone_ship(state.shipsByAccount[accountKey])
end

function ship_control.list_ships(state)
  local ordered = ordered_ships(state)
  local out = {}
  for index = 1, #ordered do
    out[index] = clone_ship(ordered[index])
  end
  return out
end

function ship_control.submit_input(state, sender, payload, nowSeconds)
  local accountKey = type(sender) == "table" and sender.accountKey or nil
  local actorKind = type(sender) == "table" and sender.actorKind or constants.ACTOR_KINDS.PLAYER
  local okMsg, msgReason = protocol.validate_control_input(payload, accountKey, actorKind)
  if not okMsg then
    return { accepted = false, reason = msgReason }
  end

  if state.closedEntryIds[payload.entryId] then
    return { accepted = false, reason = constants.REJECT_REASON.STALE_ENTRY }
  end
  if state.closedVoyageIds[payload.voyageId] then
    return { accepted = false, reason = constants.REJECT_REASON.STALE_VOYAGE }
  end

  local ship = state.shipsByAccount[accountKey]
  if not ship then
    return { accepted = false, reason = constants.REJECT_REASON.SHIP_NOT_FOUND }
  end
  if ship.entryId ~= payload.entryId then
    return { accepted = false, reason = constants.REJECT_REASON.STALE_ENTRY }
  end
  if ship.voyageId ~= payload.voyageId then
    return { accepted = false, reason = constants.REJECT_REASON.STALE_VOYAGE }
  end
  if payload.connectionEpoch < ship.lastInputEpoch then
    return { accepted = false, reason = constants.REJECT_REASON.STALE_CONNECTION }
  end
  local newConnection = payload.connectionEpoch > ship.lastInputEpoch
  if not newConnection and payload.inputSeq <= ship.lastInputSeq then
    return { accepted = false, reason = constants.REJECT_REASON.STALE_INPUT_SEQ }
  end

  if newConnection then
    clear_motion(ship, "connection_changed")
    ship.lastInputEpoch = payload.connectionEpoch
    ship.lastInputSeq = 0
  end
  ship.lastInputSeq = payload.inputSeq
  local now = is_finite_number(nowSeconds) and nowSeconds or 0

  if payload.isStop then
    clear_motion(ship, "stop_command")
    ship.lastValidInputAtSeconds = now
    return { accepted = true, action = "stopped", ship = clone_ship(ship) }
  end

  local clampedThrottle = clamp(payload.throttle, constants.SHIP_MIN_THROTTLE, constants.SHIP_MAX_THROTTLE)
  local dirLen = math.sqrt(payload.dirX * payload.dirX + payload.dirZ * payload.dirZ)
  if clampedThrottle <= 0 or dirLen <= EPSILON then
    clear_motion(ship, "stop_command")
    ship.lastValidInputAtSeconds = now
    return { accepted = true, action = "stopped", ship = clone_ship(ship) }
  end

  local nx = payload.dirX / dirLen
  local nz = payload.dirZ / dirLen
  ship.moveDirX = nx
  ship.moveDirZ = nz
  ship.throttle = clampedThrottle
  ship.headingDeg = heading_from_dir(nx, nz)
  ship.isMoving = true
  ship.lastValidInputAtSeconds = now
  ship.stopReason = "none"

  return { accepted = true, action = "moving", ship = clone_ship(ship) }
end

local function push_out_of_circle(x, z, radius, obs, fallbackX, fallbackZ)
  local dx = x - obs.x
  local dz = z - obs.z
  local minDist = radius + obs.radius
  local distSq = dx * dx + dz * dz
  if distSq >= minDist * minDist then
    return x, z, false
  end

  local dist = math.sqrt(distSq)
  local nx, nz
  if dist > EPSILON then
    nx = dx / dist
    nz = dz / dist
  else
    local fdx = fallbackX - obs.x
    local fdz = fallbackZ - obs.z
    local flen = math.sqrt(fdx * fdx + fdz * fdz)
    if flen > EPSILON then
      nx = fdx / flen
      nz = fdz / flen
    else
      nx, nz = 1, 0
    end
  end
  return obs.x + nx * minDist, obs.z + nz * minDist, true
end

local function push_out_of_aabb(x, z, radius, obs, fallbackX, fallbackZ)
  local closestX = clamp(x, obs.minX, obs.maxX)
  local closestZ = clamp(z, obs.minZ, obs.maxZ)
  local dx = x - closestX
  local dz = z - closestZ
  local distSq = dx * dx + dz * dz
  if distSq >= radius * radius and (x ~= closestX or z ~= closestZ) then
    return x, z, false
  end

  if distSq > EPSILON * EPSILON then
    local dist = math.sqrt(distSq)
    local nx = dx / dist
    local nz = dz / dist
    return closestX + nx * radius, closestZ + nz * radius, true
  end

  -- 船心落入矩形内部时，按离四条边最近的方向推离（优先与起始点一致侧防穿墙）
  local distLeft = math.abs(x - obs.minX)
  local distRight = math.abs(obs.maxX - x)
  local distBottom = math.abs(z - obs.minZ)
  local distTop = math.abs(obs.maxZ - z)

  if fallbackX <= obs.minX then
    return obs.minX - radius, z, true
  elseif fallbackX >= obs.maxX then
    return obs.maxX + radius, z, true
  elseif fallbackZ <= obs.minZ then
    return x, obs.minZ - radius, true
  elseif fallbackZ >= obs.maxZ then
    return x, obs.maxZ + radius, true
  end

  local minEdge = math.min(distLeft, distRight, distBottom, distTop)
  if minEdge == distLeft then
    return obs.minX - radius, z, true
  elseif minEdge == distRight then
    return obs.maxX + radius, z, true
  elseif minEdge == distBottom then
    return x, obs.minZ - radius, true
  else
    return x, obs.maxZ + radius, true
  end
end

local function resolve_shore_and_bounds(state, x, z, radius, startX, startZ)
  local hitShore = false
  local rx, rz = x, z
  for _, obs in ipairs(state.shoreObstacles) do
    local hit
    if obs.kind == "circle" then
      rx, rz, hit = push_out_of_circle(rx, rz, radius, obs, startX, startZ)
    elseif obs.kind == "aabb" then
      rx, rz, hit = push_out_of_aabb(rx, rz, radius, obs, startX, startZ)
    end
    if hit then
      hitShore = true
    end
  end

  local bounds = state.seaBounds
  if bounds then
    local minX = bounds.minX + radius
    local maxX = bounds.maxX - radius
    local minZ = bounds.minZ + radius
    local maxZ = bounds.maxZ - radius
    if minX <= maxX then
      local clampedX = clamp(rx, minX, maxX)
      if clampedX ~= rx then
        rx = clampedX
        hitShore = true
      end
    end
    if minZ <= maxZ then
      local clampedZ = clamp(rz, minZ, maxZ)
      if clampedZ ~= rz then
        rz = clampedZ
        hitShore = true
      end
    end
  end

  return rx, rz, hitShore
end

local function travel_distance(ship, session, now, dt, effect)
  local speed = ship.baseSpeed * ship.throttle
  if not session or session.voyageId ~= ship.voyageId then return speed * dt end
  local combat = session.combat
  local start = math.max(now - dt, combat.stunnedUntil or -math.huge)
  if start >= now then return 0 end
  local integral = continuous_effects.speed_integral(effect, combat, session, start, now, sprint.duration)
  return speed * integral
end

function ship_control.step(state, dtSeconds, nowSeconds, externalResolver, sessions, effectsByAccount)
  local rawDt = is_finite_number(dtSeconds) and dtSeconds or 0
  local dt = rawDt > 0 and math.min(rawDt, state.maxStepSeconds) or 0
  local now = is_finite_number(nowSeconds) and nowSeconds or 0

  local ships = ordered_ships(state)
  local count = #ships
  if count == 0 then
    return { steppedCount = 0, ships = {}, movedShips = {} }
  end

  -- 1) 同一步起始船位快照 + 超时自动停船判定 + 统一候选位姿计算
  local records = {}
  local maxSubsteps = 1
  for index = 1, count do
    local ship = ships[index]
    local timedOut = false
    if ship.isMoving and (now - ship.lastValidInputAtSeconds) + TIME_EPSILON >= state.inputTimeoutSeconds then
      clear_motion(ship, "timeout")
      timedOut = true
    end

    local startX = ship.position.x
    local startY = ship.position.y
    local startZ = ship.position.z
    local dx = 0
    local dz = 0
    if dt > 0 and ship.isMoving then
      local effect = effectsByAccount and effectsByAccount[ship.accountKey]
      local dist = travel_distance(ship, sessions and sessions[ship.accountKey], now, dt, effect)
      dx = ship.moveDirX * dist
      dz = ship.moveDirZ * dist
      local stepLimit = math.max(ship.radius * 0.5, 0.25)
      local needed = math.ceil(dist / stepLimit)
      if needed > maxSubsteps then
        maxSubsteps = needed
      end
    end

    records[index] = {
      ship = ship,
      startX = startX,
      startY = startY,
      startZ = startZ,
      curX = startX,
      curZ = startZ,
      stepDx = dx,
      stepDz = dz,
      timedOut = timedOut,
      collidedShore = false,
      collidedShip = false,
    }
  end

  -- 2) 子步推进 + 船体间分离与岸边障碍迭代校正（防止高速或贴岸穿墙）
  local subDxScale = 1 / maxSubsteps
  for _ = 1, maxSubsteps do
    for index = 1, count do
      local rec = records[index]
      rec.prevSubX = rec.curX
      rec.prevSubZ = rec.curZ
      rec.curX = rec.curX + rec.stepDx * subDxScale
      rec.curZ = rec.curZ + rec.stepDz * subDxScale
    end

    for _ = 1, COLLISION_SOLVE_ITERATIONS do
      for i = 1, count - 1 do
        local recA = records[i]
        for j = i + 1, count do
          local recB = records[j]
          local sepX = recB.curX - recA.curX
          local sepZ = recB.curZ - recA.curZ
          local minDist = recA.ship.radius + recB.ship.radius
          local distSq = sepX * sepX + sepZ * sepZ
          if distSq < minDist * minDist then
            local dist = math.sqrt(distSq)
            local nx, nz
            if dist > EPSILON then
              nx = sepX / dist
              nz = sepZ / dist
            else
              nx, nz = 1, 0
            end
            local halfPush = (minDist - dist) * 0.5
            recA.curX = recA.curX - nx * halfPush
            recA.curZ = recA.curZ - nz * halfPush
            recB.curX = recB.curX + nx * halfPush
            recB.curZ = recB.curZ + nz * halfPush
            recA.collidedShip = true
            recB.collidedShip = true
          end
        end
      end

      for index = 1, count do
        local rec = records[index]
        local rx, rz, hitShore = resolve_shore_and_bounds(
          state, rec.curX, rec.curZ, rec.ship.radius, rec.prevSubX, rec.prevSubZ
        )
        rec.curX = rx
        rec.curZ = rz
        if hitShore then
          rec.collidedShore = true
        end
      end
    end
  end

  -- 3) 可选宿主物理碰撞兜底（例如 PhysicsService 扫掠查询）
  if type(externalResolver) == "function" then
    for index = 1, count do
      local rec = records[index]
      local resolved, hitExternal = externalResolver(
        clone_ship(rec.ship),
        { x = rec.startX, y = rec.startY, z = rec.startZ },
        { x = rec.curX, y = rec.startY, z = rec.curZ }
      )
      if type(resolved) == "table" and is_finite_number(resolved.x) and is_finite_number(resolved.z) then
        local rx, rz, hitShore = resolve_shore_and_bounds(
          state, resolved.x, resolved.z, rec.ship.radius, rec.startX, rec.startZ
        )
        rec.curX = rx
        rec.curZ = rz
        if hitExternal or hitShore then
          rec.collidedShore = true
        end
      end
    end
  end

  local snapshots = {}
  local movedShips = {}
  for index = 1, count do
    local rec = records[index]
    local ship = rec.ship
    local moved = math.abs(rec.curX - rec.startX) > EPSILON or math.abs(rec.curZ - rec.startZ) > EPSILON
    ship.position.x = rec.curX
    ship.position.z = rec.curZ
    ship.collidedShore = rec.collidedShore
    ship.collidedShip = rec.collidedShip

    local snap = clone_ship(ship)
    snap.moved = moved
    snap.timedOut = rec.timedOut
    snapshots[index] = snap
    if moved or rec.timedOut or rec.collidedShore or rec.collidedShip then
      movedShips[#movedShips + 1] = snap
    end
  end

  return {
    steppedCount = count,
    ships = snapshots,
    movedShips = movedShips,
  }
end

return ship_control
