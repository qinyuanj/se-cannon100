local constants = require("common.core.constants")
local manifest = require("common.assets.migrated_manifest")
local combat = require("common.protocol.combat_protocol")
local ballistics = require("common.domain.ballistics")
local area = {}

area.CLAIM_REPLAY_SECONDS = constants.SYNC_RETRY_INTERVAL_SECONDS * constants.SYNC_MAX_RETRY_COUNT
-- 视野内全部 50 只瓶子、10 秒内的两次补瓶和岛上宝箱可以同时补发。
area.CLAIM_REPLAY_LIMIT = 64

function area.new(viewDistance)
  return { distance = viewDistance, objects = {}, views = {}, shotsBySalvo = {} }
end

function area.publish(field, object, shot)
  if not combat.valid_object(object) then return false end
  field.objects[object.id] = combat.copy(object)
  field.shotsBySalvo[object.id] = shot
  field.dirty = true
  if object.kind == "salvo" then
    field.nextExpiry = math.min(field.nextExpiry or math.huge, object.firedAt + object.duration)
  end
  return true
end

local function same_position(first, second)
  return type(first) == "table" and type(second) == "table"
    and first.x == second.x and first.y == second.y and first.z == second.z
end

local function same_overhead(first, second)
  if first == second then return true end
  if not first or not second or first.playerId ~= second.playerId or first.displayName ~= second.displayName
    or first.alive ~= second.alive or first.streak ~= second.streak or first.hasTerminator ~= second.hasTerminator
    or #first.leaderBoards ~= #second.leaderBoards then return false end
  for i, board in ipairs(first.leaderBoards) do
    if board ~= second.leaderBoards[i] then return false end
  end
  return true
end

function area.update_overhead(field, voyageId, overhead)
  local ship = field.objects[voyageId]
  if not ship or same_overhead(ship.overhead, overhead) then return end
  local updated = combat.copy(ship)
  updated.overhead = overhead
  area.publish(field, updated)
end

local function same_public_ship(previous, current)
  return previous ~= nil and previous.kind == "ship"
    and previous.hp == current.hp and previous.hullTier == current.hullTier
    and previous.skin == current.skin and previous.maxHp == current.maxHp
    and previous.tenKillScaled == current.tenKillScaled
    and previous.shieldUntil == current.shieldUntil
    and previous.igniteStacks == current.igniteStacks
    and previous.chainStacks == current.chainStacks
    and previous.repairUntil == current.repairUntil
    and same_overhead(previous.overhead, current.overhead)
end

-- 只把当前船公开的状态变化放入视野。本人余额、学习顺序和冷却不会触发区域更新。
function area.publish_ship(field, voyageId, position, state, now)
  local public = {
    kind = "ship", id = voyageId, position = position, hp = state.hp, hullTier = state.hullTier, skin = state.skin,
    maxHp = state.maxHp, shieldUntil = state.shieldUntil,
    tenKillScaled = manifest.ten_kill_scaled(state.streak) or nil,
    overhead = field.objects[voyageId] and field.objects[voyageId].overhead,
  }
  local ignite = state.igniteStacks
  if type(ignite) == "number" and ignite >= 1 and ignite <= 10 and ignite == math.floor(ignite) then
    public.igniteStacks = ignite
  end
  local chain = state.chainStacks
  if type(chain) == "number" and chain >= 1 and chain <= 3 and chain == math.floor(chain) then
    public.chainStacks = chain
  end
  if type(now) == "number" and type(state.repairUntil) == "number" and state.repairUntil > now then
    public.repairUntil = state.repairUntil
  end
  if same_public_ship(field.objects[voyageId], public) then
    area.move_ship(field, voyageId, position)
    return false
  end
  return area.publish(field, public)
end

function area.remove(field, id)
  field.objects[id] = nil
  field.shotsBySalvo[id] = nil
  field.dirty = true
end

function area.move_ship(field, id, position)
  local ship = field.objects[id]
  if not ship or ship.kind ~= "ship" then return false end
  if same_position(ship.position, position) then return false end
  local moved = combat.copy(ship)
  moved.position = combat.copy(position)
  if not combat.valid_object(moved) then return false end
  field.objects[id] = moved
  field.dirty = true
  return true
end

function area.leave(field, entryId, voyageId)
  field.views[entryId] = nil
  if not voyageId then return end
  area.remove(field, voyageId)
  for id, object in pairs(field.objects) do
    local shot = field.shotsBySalvo[id]
    if object.voyageId == voyageId or (shot and shot.entryId == entryId) then area.remove(field, id) end
  end
end

local function expire(field, now)
  if not field.nextExpiry or now < field.nextExpiry then return end
  field.nextExpiry = nil
  for id, obj in pairs(field.objects) do
    if obj.kind == "salvo" then
      local deadline = obj.firedAt + obj.duration
      if now >= deadline and not field.shotsBySalvo[id] then
        area.remove(field, id)
      else
        field.nextExpiry = math.min(field.nextExpiry or math.huge, deadline)
      end
    end
  end
end

-- 仅清理已完成物理步的到期弹。区域查询可隐藏弹体，结算仍能逐发提交终点命中。
function area.take_changes(field, simulatedThrough)
  if simulatedThrough then expire(field, simulatedThrough) end
  if simulatedThrough then
    local expiredRepairs = {}
    for id, obj in pairs(field.objects) do
      if obj.kind == "ship" and obj.repairUntil ~= nil and simulatedThrough >= obj.repairUntil then
        expiredRepairs[#expiredRepairs + 1] = id
      end
    end
    for _, id in ipairs(expiredRepairs) do
      local current = field.objects[id]
      if current then
        local updated = combat.copy(current)
        updated.repairUntil = nil
        area.publish(field, updated)
      end
    end
  end
  local changed = field.dirty or field.nextExpiry ~= nil
  field.dirty = false
  return changed
end

function area.finish_shot(field, id, index, impact)
  local salvo = field.objects[id]
  if not salvo or salvo.kind ~= "salvo" then return false end
  for i, shot in ipairs(salvo.inFlight) do
    if shot == index then
      local hit
      if impact then
        hit = {
          salvoId = id, voyageId = salvo.voyageId, shotIndex = index,
          targetVoyageId = impact.targetVoyageId, position = combat.copy(impact.position), radius = impact.radius,
          hp = impact.hp, deathId = impact.deathId,
          surface = impact.surface, shieldedVoyageId = impact.shieldedVoyageId,
        }
        if not combat.valid_hit(hit) then return false end
      end
      local remaining = combat.copy(salvo)
      table.remove(remaining.inFlight, i)
      if #remaining.inFlight > 0 then
        field.objects[id] = remaining
      else
        area.remove(field, id)
      end
      field.dirty = true
      return true, hit
    end
  end
  return false
end

-- 按剩余航线到观察者的最短水平距离筛选，包含服务端给出的爆炸范围。
local function nearby(observer, object, distance, now)
  local radiusSquared = (distance + (object.radius or 0)) ^ 2
  if object.kind ~= "salvo" then
    local dx, dz = observer.x - object.position.x, observer.z - object.position.z
    return dx * dx + dz * dz <= radiusSquared
  end
  if now >= object.firedAt + object.duration or object.duration == 0 then return false end
  local x, z = object.target.x - object.origin.x, object.target.z - object.origin.z
  local lengthSquared = x * x + z * z
  local progress = math.max(0, (now - object.firedAt) / object.duration)
  for _, index in ipairs(object.inFlight) do
    local ox, _, oz = ballistics.projectile_offset(object, index)
    local dx, dz = observer.x - object.origin.x - ox, observer.z - object.origin.z - oz
    if lengthSquared > 0 then
      local ratio = math.max(progress, math.min(1, (dx * x + dz * z) / lengthSquared))
      dx, dz = dx - ratio * x, dz - ratio * z
    end
    if dx * dx + dz * dz <= radiusSquared then return true end
  end
  return false
end

local function visible_events(events, field, session, now)
  local relevant = {}
  for _, event in ipairs(events or {}) do
    if session.voyageId == event.voyageId or session.voyageId == event.targetVoyageId
      or session.voyageId == event.shieldedVoyageId
      or nearby(session.shipPosition, event, field.distance, now) then
      relevant[#relevant + 1] = event
    end
  end
  return relevant
end

local function visible_rams(events, session)
  local relevant = {}
  for _, event in ipairs(events or {}) do
    local related = session.voyageId == event.voyageId or session.voyageId == event.targetVoyageId
    if related then
      relevant[#relevant + 1] = event
    elseif session.shipPosition and event.position then
      local dx = (session.shipPosition.x or 0) - (event.position.x or 0)
      local dz = (session.shipPosition.z or 0) - (event.position.z or 0)
      if dx * dx + dz * dz <= 35 * 35 then
        relevant[#relevant + 1] = event
      end
    end
  end
  return relevant
end

local function claim_key(claim)
  return claim.item .. "\0" .. claim.id .. "\0" .. tostring(claim.batch)
end

local function prune_claims(view, now)
  local kept = {}
  for _, entry in ipairs(view.claimHistory or {}) do
    if now - entry.sentAt <= area.CLAIM_REPLAY_SECONDS then kept[#kept + 1] = entry end
  end
  view.claimHistory = kept
end

local function remember_claims(view, claims, now)
  prune_claims(view, now)
  local known = {}
  for _, entry in ipairs(view.claimHistory) do known[claim_key(entry.claim)] = true end
  for _, claim in ipairs(claims) do
    local key = claim_key(claim)
    if not known[key] then
      known[key] = true
      view.claimHistory[#view.claimHistory + 1] = {
        version = view.version, sentAt = now, claim = combat.copy(claim),
      }
    end
  end
  while #view.claimHistory > area.CLAIM_REPLAY_LIMIT do table.remove(view.claimHistory, 1) end
end

local function missed_claims(view, appliedVersion, now)
  prune_claims(view, now)
  local missed = {}
  for _, entry in ipairs(view.claimHistory) do
    if entry.version > appliedVersion then missed[#missed + 1] = entry.claim end
  end
  return missed
end

function area.refresh(field, session, now, request, hits, claims, rams)
  if not session.shipPosition or not session.voyageId then return nil end
  local view = field.views[session.entryId]
  local existing = view ~= nil and view.voyageId == session.voyageId
    and view.connectionEpoch == session.connectionEpoch
  if request then
    if not combat.valid_area_request(request) or request.entryId ~= session.entryId
      or request.voyageId ~= session.voyageId or request.connectionEpoch ~= (session.connectionEpoch or 1) then return nil end
    if not existing then
      view = {
        version = 0, voyageId = session.voyageId, connectionEpoch = session.connectionEpoch,
        visible = {}, claimHistory = {},
      }
      field.views[session.entryId] = view
    end
  end
  if not existing and not request then return nil end
  local visible, changes, removed = {}, {}, {}
  for id, object in pairs(field.objects) do
    if nearby(session.shipPosition, object, field.distance, now) then
      visible[id] = object
      local previous = view.visible[id]
      if previous ~= object and (object.kind ~= "ship" or not same_public_ship(previous, object)) then
        changes[id] = object
      end
    end
  end
  for id in pairs(view.visible) do
    if not visible[id] then removed[#removed + 1] = id end
  end
  local relevant = visible_events(not request and hits, field, session, now)
  local pickups = visible_events(not request and claims, field, session, now)
  local ramEvents = visible_rams(not request and rams, session)
  if next(changes) or #removed > 0 or #relevant > 0 or #pickups > 0 or #ramEvents > 0 then
    view.version = view.version + 1
    view.visible = visible
    if not request and #pickups > 0 then remember_claims(view, pickups, now) end
  elseif not request then
    return nil
  end
  if request and existing and request.appliedAreaVersion ~= nil then
    pickups = missed_claims(view, request.appliedAreaVersion, now)
  end
  return combat.build_area_message(
    session, view.version, request, request and visible or changes, removed, relevant, pickups, ramEvents
  )
end

return area
