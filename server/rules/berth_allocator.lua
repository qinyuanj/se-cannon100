local radius = require("common.core.constants").SHIP_COLLISION_RADIUS
local ship_stats = require("common.domain.ship_stats")
local harbor_router = require("server.rules.harbor_router")
local berth_allocator = {}

function berth_allocator.choose_port(router, session, voyageId, headingDeg, sessions)
  local ships = {}
  for _, other in pairs(sessions) do
    if other.voyageId and other.accountKey ~= session.accountKey and not other.combat.death then
      local hull = ship_stats.hull(other.combat.hullTier, other.combat.streak)
      ships[#ships + 1] = { position = other.shipPosition, radius = hull.reach }
    end
  end
  local hull = ship_stats.hull(session.combat and session.combat.hullTier)
  return harbor_router.take_berth(router, {
    accountKey = session.accountKey, voyageId = voyageId, hullSize = hull.size, headingDeg = headingDeg,
  }, ships)
end

local function overlap(a, b)
  return (a.x - b.x) ^ 2 + (a.z - b.z) ^ 2 < (2 * radius) ^ 2
end

local function available(position, sessions)
  for _, other in pairs(sessions) do
    if other.voyageId and not (other.combat and other.combat.death)
      and (overlap(position, other.shipPosition)
        or (other.berthPosition and overlap(position, other.berthPosition))) then
      return false
    end
  end
  return true
end

function berth_allocator.choose(harbor, origin, sessions)
  if not harbor or available(origin, sessions) then return origin end
  local bounds = harbor.berthArea
  for _, point in ipairs(harbor.berths) do
    if point.x >= bounds.minX + radius and point.x <= bounds.maxX - radius
      and point.z >= bounds.minZ + radius and point.z <= bounds.maxZ - radius
      and available(point, sessions) then
      return point
    end
  end
  for z = bounds.minZ + radius, bounds.maxZ - radius, radius do
    for x = bounds.minX + radius, bounds.maxX - radius, radius do
      local point = { x = x, y = origin.y, z = z }
      if available(point, sessions) then return point end
    end
  end
end

return berth_allocator
