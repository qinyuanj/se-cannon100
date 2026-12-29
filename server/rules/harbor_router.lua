-- M3 四港均衡分流与港内多边形安全水域泊位排布（纯 Lua，零引擎依赖）。
-- 不变式：仅分配存在合法空位的港口；按在港舰船数与预留数之和从少到多、同数轮换；
-- 单港内按多边形安全水域避开岩岸、门线、已有船与其他预留；四港全满时按到达顺序排队。
local constants = require("common.core.constants")
local harbor_geometry = require("common.domain.harbor_geometry")
local sea_map = require("common.domain.sea_map")

local harbor_router = {}

local EPSILON = 1e-9
local HULL = constants.SHIP_HULL_SIZE

harbor_router.SHIP_COLLISION_RADIUS = constants.SHIP_COLLISION_RADIUS
harbor_router.HULL_RADIUS = math.sqrt((HULL.x / 2) ^ 2 + (HULL.z / 2) ^ 2)
harbor_router.SHIP_BUFFER = 0.2
harbor_router.SHORE_BUFFER_METERS = 0.5
harbor_router.GATE_BUFFER_METERS = 2.0
harbor_router.MIN_SHIP_SPACING = 2 * harbor_router.HULL_RADIUS + harbor_router.SHIP_BUFFER
harbor_router.BERTH_GRID_STEP = 6.7
harbor_router.WALL_CLEARANCE = harbor_router.HULL_RADIUS + harbor_router.SHORE_BUFFER_METERS
harbor_router.GATE_CLEARANCE = harbor_router.HULL_RADIUS + harbor_router.GATE_BUFFER_METERS

local function is_finite(value)
  return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function is_non_empty_string(value)
  return type(value) == "string" and value ~= ""
end

local function copy_point(point, fallbackY)
  return {
    x = point.x,
    y = is_finite(point.y) and point.y or (fallbackY or 0),
    z = point.z,
  }
end

local point_segment_distance_squared = sea_map.point_segment_distance_squared

local function hull_radius_from_request(request)
  local hull = (type(request) == "table" and type(request.hullSize) == "table") and request.hullSize or HULL
  local scale = (type(request) == "table" and is_finite(request.scale) and request.scale > 0) and request.scale or 1
  local halfX = (is_finite(hull.x) and hull.x > 0 and hull.x or HULL.x) * scale / 2
  local halfZ = (is_finite(hull.z) and hull.z > 0 and hull.z or HULL.z) * scale / 2
  local radius = math.sqrt(halfX * halfX + halfZ * halfZ)
  return math.max(radius, harbor_router.SHIP_COLLISION_RADIUS * scale), halfX, halfZ
end

local function corners_inside_harbor(harbor, position, halfX, halfZ, headingDeg)
  local rad = math.rad(headingDeg or 0)
  local sinH = math.sin(rad)
  local cosH = math.cos(rad)
  local signs = { { -1, -1 }, { 1, -1 }, { 1, 1 }, { -1, 1 } }
  for index = 1, 4 do
    local sx, sz = signs[index][1] * halfX, signs[index][2] * halfZ
    local wx = position.x + sx * cosH + sz * sinH
    local wz = position.z - sx * sinH + sz * cosH
    if not harbor_geometry.in_harbor(harbor, { x = wx, z = wz }) then
      return false
    end
  end
  return true
end

local function is_safe_in_harbor(harbor, position, wallClearance, gateClearance)
  if type(harbor.boundary) ~= "table" or #harbor.boundary < 3 then
    return false
  end
  if not harbor_geometry.in_harbor(harbor, position) then
    return false
  end
  local wallLimitSq = wallClearance * wallClearance
  local vertices = harbor.boundary
  local count = #vertices
  for index = 1, count do
    local a = vertices[index]
    local b = vertices[index % count + 1]
    if point_segment_distance_squared(position.x, position.z, a.x, a.z, b.x, b.z) < wallLimitSq - EPSILON then
      return false
    end
  end
  local gateLimitSq = gateClearance * gateClearance
  local gates = harbor.gates or {}
  for index = 1, #gates do
    local gate = gates[index]
    if point_segment_distance_squared(position.x, position.z, gate.a.x, gate.a.z, gate.b.x, gate.b.z)
      < gateLimitSq - EPSILON then
      return false
    end
  end
  return true
end

function harbor_router.compute_safe_berths(harbor, opts)
  assert(type(harbor) == "table" and type(harbor.boundary) == "table" and #harbor.boundary >= 3,
    "harbor with convex boundary required")
  local options = type(opts) == "table" and opts or {}
  local shipRadius = is_finite(options.shipRadius) and options.shipRadius > 0
    and options.shipRadius or harbor_router.HULL_RADIUS
  local spacing = is_finite(options.spacing) and options.spacing > 0
    and options.spacing or math.max(2 * shipRadius + harbor_router.SHIP_BUFFER, harbor_router.BERTH_GRID_STEP)
  local wallClearance = is_finite(options.wallClearance) and options.wallClearance >= 0
    and options.wallClearance or (shipRadius + harbor_router.SHORE_BUFFER_METERS)
  local gateClearance = is_finite(options.gateClearance) and options.gateClearance >= 0
    and options.gateClearance or (shipRadius + harbor_router.GATE_BUFFER_METERS)

  local minX, maxX = math.huge, -math.huge
  local minZ, maxZ = math.huge, -math.huge
  for index = 1, #harbor.boundary do
    local v = harbor.boundary[index]
    if v.x < minX then minX = v.x end
    if v.x > maxX then maxX = v.x end
    if v.z < minZ then minZ = v.z end
    if v.z > maxZ then maxZ = v.z end
  end

  local center = harbor.center or { x = (minX + maxX) / 2, y = 0, z = (minZ + maxZ) / 2 }
  local y = is_finite(center.y) and center.y or 0
  local minIx = math.ceil((minX - center.x) / spacing)
  local maxIx = math.floor((maxX - center.x) / spacing)
  local minIz = math.ceil((minZ - center.z) / spacing)
  local maxIz = math.floor((maxZ - center.z) / spacing)

  local candidates = {}
  for iz = minIz, maxIz do
    for ix = minIx, maxIx do
      local point = {
        x = center.x + ix * spacing,
        y = y,
        z = center.z + iz * spacing,
      }
      if is_safe_in_harbor(harbor, point, wallClearance, gateClearance) then
        local dx = point.x - center.x
        local dz = point.z - center.z
        candidates[#candidates + 1] = {
          point = point,
          distSq = dx * dx + dz * dz,
        }
      end
    end
  end

  table.sort(candidates, function(left, right)
    if math.abs(left.distSq - right.distSq) > EPSILON then
      return left.distSq < right.distSq
    end
    if math.abs(left.point.z - right.point.z) > EPSILON then
      return left.point.z < right.point.z
    end
    return left.point.x < right.point.x
  end)

  local result = {}
  for index = 1, #candidates do
    result[index] = candidates[index].point
  end
  return result
end

local function overlaps_circle(ax, az, bx, bz, minDist)
  local dx = ax - bx
  local dz = az - bz
  return dx * dx + dz * dz < (minDist * minDist) - EPSILON
end

local function is_slot_clear(harborState, point, shipRadius, extraShips)
  local entries = harborState.entries
  for index = 1, #entries do
    local entry = entries[index]
    local minDist = shipRadius + entry.hullRadius + harbor_router.SHIP_BUFFER
    if overlaps_circle(point.x, point.z, entry.position.x, entry.position.z, minDist) then
      return false
    end
  end
  local blockers = harborState.blockers
  for index = 1, #blockers do
    local blocker = blockers[index]
    local minDist = shipRadius + blocker.radius + harbor_router.SHIP_BUFFER
    if overlaps_circle(point.x, point.z, blocker.position.x, blocker.position.z, minDist) then
      return false
    end
  end
  if type(extraShips) == "table" then
    for index = 1, #extraShips do
      local ship = extraShips[index]
      if type(ship) == "table" and type(ship.position) == "table" then
        local otherRadius = is_finite(ship.radius) and ship.radius > 0 and ship.radius or harbor_router.HULL_RADIUS
        local minDist = shipRadius + otherRadius + harbor_router.SHIP_BUFFER
        if overlaps_circle(point.x, point.z, ship.position.x, ship.position.z, minDist) then
          return false
        end
      end
    end
  end
  return true
end

local function find_free_berth(harborState, shipRadius, halfX, halfZ, headingDeg, extraShips)
  local harbor = harborState.harbor
  local wallClearance = shipRadius + harbor_router.SHORE_BUFFER_METERS
  local gateClearance = shipRadius + harbor_router.GATE_BUFFER_METERS
  local slots = harborState.safeBerths
  for index = 1, #slots do
    local candidate = slots[index]
    if is_safe_in_harbor(harbor, candidate, wallClearance, gateClearance)
      and corners_inside_harbor(harbor, candidate, halfX, halfZ, headingDeg)
      and is_slot_clear(harborState, candidate, shipRadius, extraShips) then
      return copy_point(candidate, harbor.center.y)
    end
  end
  return nil
end

local function harbor_load(harborState)
  return harborState.occupiedCount + harborState.reservedCount
end

local function copy_record(record)
  return {
    reservationId = record.reservationId,
    accountKey = record.accountKey,
    voyageId = record.voyageId,
    harborId = record.harborId,
    harborDir = record.harborDir,
    status = record.status,
    position = copy_point(record.position),
    berthPosition = copy_point(record.berthPosition),
    headingDeg = record.headingDeg,
    hullRadius = record.hullRadius,
    reservedAt = record.reservedAt,
    spawnedAt = record.spawnedAt,
  }
end

function harbor_router.new(scene, opts)
  local normalized = sea_map.normalize_scene(scene)
  assert(#normalized.harbors > 0, "at least one harbor required")
  local harbors = {}
  local indexByKey = {}
  for index = 1, #normalized.harbors do
    local harbor = normalized.harbors[index]
    local safeBerths = harbor_router.compute_safe_berths(harbor, opts)
    local state = {
      index = index,
      harbor = harbor,
      safeBerths = safeBerths,
      entries = {},
      blockers = {},
      occupiedCount = 0,
      reservedCount = 0,
    }
    harbors[index] = state
    indexByKey[harbor.id] = index
    if harbor.dir then
      indexByKey[harbor.dir] = index
    end
  end
  return {
    sea = normalized.sea,
    harbors = harbors,
    indexByKey = indexByKey,
    nextCursor = 1,
    assignments = {},
    waitQueue = {},
    reservationSeq = 0,
    queueSeq = 0,
  }
end

-- 同步出船直接以在场舰船为准，包含已离开原港又从别处进港的舰船。
function harbor_router.choose_berth(router, request, extraShips)
  local shipRadius, halfX, halfZ = hull_radius_from_request(request)
  local headingDeg = is_finite(request.headingDeg) and request.headingDeg or 0
  local count = #router.harbors
  local bestIndex = nil
  local bestPosition = nil
  local bestLoad = math.huge

  for offset = 0, count - 1 do
    local index = ((router.nextCursor - 1 + offset) % count) + 1
    local harborState = router.harbors[index]
    local load = harbor_load(harborState)
    for _, ship in ipairs(extraShips or {}) do
      if ship.position and harbor_geometry.in_harbor(harborState.harbor, ship.position) then
        load = load + 1
      end
    end
    if load < bestLoad then
      local position = find_free_berth(harborState, shipRadius, halfX, halfZ, headingDeg, extraShips)
      if position then
        bestIndex = index
        bestPosition = position
        bestLoad = load
      end
    end
  end

  if not bestIndex then
    return nil
  end

  router.nextCursor = (bestIndex % count) + 1
  return bestPosition, bestIndex, shipRadius, headingDeg
end

local function try_allocate(router, request, extraShips)
  local bestPosition, bestIndex, shipRadius, headingDeg = harbor_router.choose_berth(router, request, extraShips)
  if not bestIndex then return nil end
  local chosen = router.harbors[bestIndex]
  router.reservationSeq = router.reservationSeq + 1
  local record = {
    reservationId = router.reservationSeq,
    accountKey = request.accountKey,
    voyageId = request.voyageId,
    harborIndex = bestIndex,
    harborId = chosen.harbor.id,
    harborDir = chosen.harbor.dir,
    status = "reserved",
    position = copy_point(bestPosition),
    berthPosition = copy_point(bestPosition),
    headingDeg = headingDeg,
    hullRadius = shipRadius,
    reservedAt = is_finite(request.nowSeconds) and request.nowSeconds or 0,
    spawnedAt = nil,
  }
  chosen.entries[#chosen.entries + 1] = record
  chosen.reservedCount = chosen.reservedCount + 1
  router.assignments[request.accountKey] = record
  return record
end

local function enqueue(router, request)
  for index = 1, #router.waitQueue do
    local queued = router.waitQueue[index]
    if queued.accountKey == request.accountKey then
      queued.voyageId = request.voyageId
      if is_finite(request.headingDeg) then
        queued.headingDeg = request.headingDeg
      end
      if type(request.hullSize) == "table" then
        queued.hullSize = { x = request.hullSize.x, y = request.hullSize.y, z = request.hullSize.z }
      end
      if is_finite(request.scale) and request.scale > 0 then
        queued.scale = request.scale
      end
      if is_finite(request.nowSeconds) then
        queued.nowSeconds = request.nowSeconds
      end
      return {
        status = "queued",
        queuePosition = index,
        queueSeq = queued.queueSeq,
        reused = true,
      }
    end
  end

  router.queueSeq = router.queueSeq + 1
  local entry = {
    queueSeq = router.queueSeq,
    accountKey = request.accountKey,
    voyageId = request.voyageId,
    headingDeg = is_finite(request.headingDeg) and request.headingDeg or 0,
    hullSize = type(request.hullSize) == "table"
      and { x = request.hullSize.x, y = request.hullSize.y, z = request.hullSize.z } or nil,
    scale = is_finite(request.scale) and request.scale or 1,
    nowSeconds = is_finite(request.nowSeconds) and request.nowSeconds or 0,
  }
  router.waitQueue[#router.waitQueue + 1] = entry
  return {
    status = "queued",
    queuePosition = #router.waitQueue,
    queueSeq = entry.queueSeq,
  }
end

function harbor_router.reserve(router, request, extraShips)
  assert(type(router) == "table" and type(router.harbors) == "table", "router required")
  assert(type(request) == "table", "request table required")
  assert(is_non_empty_string(request.accountKey), "request.accountKey required")
  assert(is_non_empty_string(request.voyageId), "request.voyageId required")

  local existing = router.assignments[request.accountKey]
  if existing then
    if existing.voyageId == request.voyageId then
      return {
        status = existing.status,
        reservation = copy_record(existing),
        reused = true,
      }
    end
    return {
      status = "rejected",
      reason = "already_assigned",
      reservation = copy_record(existing),
    }
  end

  if #router.waitQueue > 0 then return enqueue(router, request) end
  local record = try_allocate(router, request, extraShips)
  if record then
    return {
      status = "reserved",
      reservation = copy_record(record),
    }
  end
  return enqueue(router, request)
end

-- 同步建船时会话立即接管船位，和预留路径共用队列，重试时按当前海面选位。
function harbor_router.take_berth(router, request, extraShips)
  local head = router.waitQueue[1]
  if not head or head.accountKey == request.accountKey then
    local position = harbor_router.choose_berth(router, request, extraShips)
    if position then
      if head then table.remove(router.waitQueue, 1) end
      return position
    end
  end
  enqueue(router, request)
end

local function remove_entry_from_harbor(harborState, record)
  for index = 1, #harborState.entries do
    if harborState.entries[index] == record then
      table.remove(harborState.entries, index)
      if record.status == "occupied" then
        harborState.occupiedCount = harborState.occupiedCount - 1
      elseif record.status == "reserved" then
        harborState.reservedCount = harborState.reservedCount - 1
      end
      return true
    end
  end
  return false
end

function harbor_router.drain_queue(router, extraShips)
  assert(type(router) == "table" and type(router.waitQueue) == "table", "router required")
  local promoted = {}
  while #router.waitQueue > 0 do
    local head = router.waitQueue[1]
    local record = try_allocate(router, head, extraShips)
    if not record then
      break
    end
    table.remove(router.waitQueue, 1)
    promoted[#promoted + 1] = copy_record(record)
  end
  return promoted
end

function harbor_router.confirm_spawn(router, accountKey, voyageId, nowSeconds)
  assert(type(router) == "table", "router required")
  assert(is_non_empty_string(accountKey), "accountKey required")
  assert(is_non_empty_string(voyageId), "voyageId required")

  local record = router.assignments[accountKey]
  if not record then
    return { status = "ignored", reason = "not_found" }
  end
  if record.voyageId ~= voyageId then
    return { status = "ignored", reason = "stale_voyage" }
  end
  if record.status == "occupied" then
    return { status = "occupied", record = copy_record(record), reused = true }
  end

  local harborState = router.harbors[record.harborIndex]
  harborState.reservedCount = harborState.reservedCount - 1
  harborState.occupiedCount = harborState.occupiedCount + 1
  record.status = "occupied"
  record.spawnedAt = is_finite(nowSeconds) and nowSeconds or record.reservedAt
  return { status = "occupied", record = copy_record(record) }
end

function harbor_router.release(router, accountKey, voyageId, extraShips)
  assert(type(router) == "table", "router required")
  assert(is_non_empty_string(accountKey), "accountKey required")

  local record = router.assignments[accountKey]
  if record then
    if voyageId ~= nil and record.voyageId ~= voyageId then
      return { status = "ignored", reason = "stale_voyage", promoted = {} }
    end
    local harborState = router.harbors[record.harborIndex]
    remove_entry_from_harbor(harborState, record)
    router.assignments[accountKey] = nil
    local promoted = harbor_router.drain_queue(router, extraShips)
    return {
      status = "released",
      record = copy_record(record),
      promoted = promoted,
    }
  end

  for index = 1, #router.waitQueue do
    local queued = router.waitQueue[index]
    if queued.accountKey == accountKey then
      if voyageId ~= nil and queued.voyageId ~= voyageId then
        return { status = "ignored", reason = "stale_voyage", promoted = {} }
      end
      table.remove(router.waitQueue, index)
      return {
        status = "dequeued",
        accountKey = queued.accountKey,
        voyageId = queued.voyageId,
        promoted = {},
      }
    end
  end

  return { status = "ignored", reason = "not_found", promoted = {} }
end

function harbor_router.update_ship_position(router, accountKey, position, headingDeg, extraShips)
  assert(type(router) == "table", "router required")
  assert(is_non_empty_string(accountKey), "accountKey required")
  assert(type(position) == "table" and is_finite(position.x) and is_finite(position.z), "valid position required")

  local record = router.assignments[accountKey]
  if not record then
    return { status = "ignored", reason = "not_found", promoted = {} }
  end

  local harborState = router.harbors[record.harborIndex]
  record.position = copy_point(position, harborState.harbor.center.y)
  if is_finite(headingDeg) then
    record.headingDeg = headingDeg
  end

  if record.status == "occupied" and not harbor_geometry.in_harbor(harborState.harbor, record.position) then
    remove_entry_from_harbor(harborState, record)
    router.assignments[accountKey] = nil
    local promoted = harbor_router.drain_queue(router, extraShips)
    return {
      status = "left_harbor",
      record = copy_record(record),
      promoted = promoted,
    }
  end

  return {
    status = "in_harbor",
    record = copy_record(record),
    promoted = {},
  }
end

function harbor_router.set_harbor_blockers(router, harborKey, blockers, extraShips)
  assert(type(router) == "table", "router required")
  local index = router.indexByKey[harborKey]
  assert(index ~= nil, "unknown harborKey: " .. tostring(harborKey))
  local harborState = router.harbors[index]
  local nextBlockers = {}
  if type(blockers) == "table" then
    for i = 1, #blockers do
      local item = blockers[i]
      if type(item) == "table" and type(item.position) == "table"
        and is_finite(item.position.x) and is_finite(item.position.z) then
        local radius = is_finite(item.radius) and item.radius > 0 and item.radius or harbor_router.HULL_RADIUS
        nextBlockers[#nextBlockers + 1] = {
          id = item.id,
          position = copy_point(item.position, harborState.harbor.center.y),
          radius = radius,
        }
      end
    end
  end
  harborState.blockers = nextBlockers
  return harbor_router.drain_queue(router, extraShips)
end

function harbor_router.get_assignment(router, accountKey)
  local record = router.assignments[accountKey]
  return record and copy_record(record) or nil
end

function harbor_router.get_wait_queue(router)
  local snapshot = {}
  for index = 1, #router.waitQueue do
    local entry = router.waitQueue[index]
    snapshot[index] = {
      queueSeq = entry.queueSeq,
      accountKey = entry.accountKey,
      voyageId = entry.voyageId,
      headingDeg = entry.headingDeg,
      scale = entry.scale,
      nowSeconds = entry.nowSeconds,
    }
  end
  return snapshot
end

function harbor_router.get_harbor_loads(router)
  local loads = {}
  for index = 1, #router.harbors do
    local state = router.harbors[index]
    local key = state.harbor.dir or state.harbor.id
    loads[key] = {
      harborId = state.harbor.id,
      harborDir = state.harbor.dir,
      occupied = state.occupiedCount,
      reserved = state.reservedCount,
      total = state.occupiedCount + state.reservedCount,
      capacity = #state.safeBerths,
    }
  end
  return loads
end

return harbor_router
