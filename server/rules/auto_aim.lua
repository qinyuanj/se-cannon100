-- 永久自瞄纯规则：只读取会话已确认权益，按水平距离与稳定平局选择射程内可伤害目标。
local constants = require("common.m0.constants")
local ballistics = require("common.m1.ballistics")
local combat_protocol = require("common.m1.combat_protocol")
local ship_stats = require("common.m1.ship_stats")
local weapons = require("common.m2.weapons")
local geometry = require("server.rules.combat_geometry")
local projectile = require("server.rules.projectile")
local continuous_effects = require("server.rules.continuous_effects")

local auto_aim = {
  WEAPONS = { "cannon", "torpedo" },
}

local function horizontal_distance_squared(first, second)
  local dx, dz = first.x - second.x, first.z - second.z
  return dx * dx + dz * dz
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

function auto_aim.select_target(state, session, weapon, now, sessions)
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

  local shot, reason = weapons.snapshot(ship_stats.resolve(session.combat), weapon, now)
  if not shot then
    return nil, reason
  end

  local ship = ship_stats.resolve(session.combat)
  local pose = {
    accountKey = session.accountKey,
    entryId = session.entryId,
    voyageId = session.voyageId,
    position = session.shipPosition,
    headingDeg = session.shipHeadingDeg or 0,
  }
  -- 基准炮口到船心的水平径向偏移左右对称，用于不丢可达候选的粗筛。
  local reference = ballistics.project(ship, pose, { weapon = weapon, aimMode = "tap" }, now, nil)
  local muzzleRadius = 0
  if reference and reference.salvo and reference.salvo.origin then
    local origin = reference.salvo.origin
    muzzleRadius = math.sqrt(horizontal_distance_squared(origin, session.shipPosition))
  end
  local coarseLimit = shot.range + muzzleRadius
  local coarseLimitSquared = coarseLimit * coarseLimit

  local candidates = {}
  for _, candidate in ipairs(sessions or {}) do
    if candidate.accountKey ~= session.accountKey and candidate.voyageId ~= session.voyageId
      and is_ship_damageable_target(state, candidate, now) then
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
