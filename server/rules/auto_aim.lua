-- 永久自瞄纯规则：只读取会话已确认权益，按水平距离与稳定平局选择射程内可伤害目标。
local constants = require("common.core.constants")
local ballistics = require("common.domain.ballistics")
local combat_protocol = require("common.protocol.combat_protocol")
local ship_stats = require("common.domain.ship_stats")
local geometry = require("server.rules.combat_geometry")
local projectile = require("server.rules.projectile")
local continuous_effects = require("server.rules.continuous_effects")

local auto_aim = {
  WEAPONS = { "cannon", "torpedo" },
}
local CANDIDATE_CELL_SIZE = 32

local function horizontal_distance_squared(first, second)
  local dx, dz = first.x - second.x, first.z - second.z
  return dx * dx + dz * dz
end

local function finite_number(value)
  return type(value) == "number" and value == value and value > -math.huge and value < math.huge
end

-- 每步按舰位重建一次网格，每个射手的粗筛只触及射程覆盖到的邻近格。
function auto_aim.build_index(sessions, cellSize)
  local size = cellSize or CANDIDATE_CELL_SIZE
  assert(finite_number(size) and size > 0, "invalid cell size")
  local cells = {}
  for _, candidate in ipairs(sessions or {}) do
    local position = type(candidate) == "table" and candidate.shipPosition or nil
    local x = type(position) == "table" and position.x or nil
    local z = type(position) == "table" and position.z or nil
    if finite_number(x) and finite_number(z) then
      local cx, cz = math.floor(x / size), math.floor(z / size)
      local column = cells[cx]
      if not column then
        column = {}
        cells[cx] = column
      end
      local bucket = column[cz]
      if not bucket then
        bucket = {}
        column[cz] = bucket
      end
      bucket[#bucket + 1] = candidate
    end
  end
  return { cellSize = size, cells = cells }
end

local function nearby_sessions(index, position, radius)
  local size = index.cellSize
  local minX, maxX = math.floor((position.x - radius) / size), math.floor((position.x + radius) / size)
  local minZ, maxZ = math.floor((position.z - radius) / size), math.floor((position.z + radius) / size)
  local result = {}
  for cx = minX, maxX do
    local column = index.cells[cx]
    if column then
      for cz = minZ, maxZ do
        local bucket = column[cz]
        if bucket then
          for _, candidate in ipairs(bucket) do result[#result + 1] = candidate end
        end
      end
    end
  end
  return result
end

local function is_ship_damageable_target(state, candidate, now)
  if not candidate or not candidate.accountKey or not candidate.voyageId
    or not candidate.shipPosition or not candidate.combat then
    return false
  end
  if candidate.state ~= nil and candidate.state ~= constants.SESSION_STATE.ACTIVE
    and candidate.state ~= constants.SESSION_STATE.DISCONNECTED then
    return false
  end
  if combat_protocol.is_sunk(candidate.combat) or geometry.in_harbor(state.scene.harbor, candidate.shipPosition)
    or continuous_effects.is_shielded(candidate.combat, now) then
    return false
  end
  return true
end

-- 可伤害性只在同一步结算完毕后的索敌阶段共用，射程仍由各武器的炮口复核。
function auto_aim.select_target(state, session, weapon, now, sessions, damageable, index)
  if type(state) ~= "table" or not state.scene or type(session) ~= "table"
    or not session.shipPosition or not session.combat then
    return nil, "invalid_session"
  end
  local entitlements = session.entitlements
  if type(entitlements) ~= "table" or entitlements.autoAimOwned ~= true
    or entitlements.autoAimEnabled ~= true then
    return nil, "not_enabled"
  end
  if session.state ~= nil and session.state ~= constants.SESSION_STATE.ACTIVE then
    return nil, "session_not_active"
  end
  if session.recoveryStatus ~= nil and session.recoveryStatus ~= constants.RECOVERY_STATUS.READY then
    return nil, "session_not_ready"
  end
  if combat_protocol.is_sunk(session.combat) or combat_protocol.needs_first_choice(session.combat) then
    return nil, "not_damageable"
  end
  if geometry.in_harbor(state.scene.harbor, session.shipPosition) then
    return nil, "in_harbor"
  end
  if session.combat.sealedUntil and now < session.combat.sealedUntil then
    return nil, "sealed"
  end
  local cooldownDeadline = session.combat.cooldowns and session.combat.cooldowns[weapon]
  if cooldownDeadline and now < cooldownDeadline then
    return nil, "cooldown", cooldownDeadline
  end

  local ship = ship_stats.resolve(session.combat)
  local pose = { position = session.shipPosition, headingDeg = session.shipHeadingDeg or 0 }
  local reference, reason = ballistics.project(ship, pose, { weapon = weapon, aimMode = "tap" }, now)
  if not reference then return nil, reason end
  -- 左右两舷的炮口到船心等距，粗筛时要额外留出这段距离。
  local muzzleRadius = math.sqrt(horizontal_distance_squared(reference.salvo.origin, session.shipPosition))
  local coarseLimit = reference.range + muzzleRadius
  local coarseLimitSquared = coarseLimit * coarseLimit

  local candidates = {}
  damageable = damageable or {}
  local pool = sessions or {}
  if index then
    pool = nearby_sessions(index, session.shipPosition, coarseLimit)
  end
  for _, candidate in ipairs(pool) do
    if damageable[candidate] == nil then
      damageable[candidate] = is_ship_damageable_target(state, candidate, now)
    end
    if damageable[candidate] and candidate.accountKey ~= session.accountKey and candidate.voyageId ~= session.voyageId then
      local distanceSquared = horizontal_distance_squared(session.shipPosition, candidate.shipPosition)
      if distanceSquared <= coarseLimitSquared then
        candidates[#candidates + 1] = { session = candidate, distanceSquared = distanceSquared }
      end
    end
  end
  table.sort(candidates, function(a, b)
    if a.distanceSquared ~= b.distanceSquared then return a.distanceSquared < b.distanceSquared end
    return tostring(a.session.accountKey) < tostring(b.session.accountKey)
  end)

  for _, item in ipairs(candidates) do
    local pos = item.session.shipPosition
    local intent = {
      weapon = weapon,
      aimMode = "drag",
      target = { x = pos.x, y = state.scene.sea.y, z = pos.z },
    }
    if projectile.valid_target(state.scene, intent.target) then
      local preview = ballistics.project(ship, pose, intent, now, nil)
      if preview and preview.requestedDistance <= preview.range then
        return item.session, preview
      end
    end
  end
  return nil, "no_reachable_target"
end

return auto_aim
