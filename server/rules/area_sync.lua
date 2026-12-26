-- 每个观察者仅为自己实际收到的变化编号。对象替换产生新版本，移动只参与视距筛选。
local combat = require("common.m1.combat_protocol")
local area = {}

function area.new(viewDistance)
  return { distance = viewDistance, objects = {}, views = {} }
end

function area.publish(field, object)
  if not combat.valid_object(object) then return false end
  field.objects[object.id] = combat.copy(object)
  field.dirty = true
  if object.kind == "salvo" then
    field.nextExpiry = math.min(field.nextExpiry or math.huge, object.firedAt + object.duration)
  end
  return true
end

-- 只把当前船公开的状态变化放入视野。本人余额、学习顺序和冷却不会触发区域更新。
function area.publish_ship(field, voyageId, position, state)
  local last = field.objects[voyageId]
  if last and last.hp == state.hp and last.hullTier == state.hullTier and last.skin == state.skin then return end
  area.publish(field, {
    kind = "ship", id = voyageId, position = position, hp = state.hp, hullTier = state.hullTier, skin = state.skin,
  })
end

function area.remove(field, id)
  field.objects[id] = nil
  field.dirty = true
end

function area.move_ship(field, id, position)
  local ship = field.objects[id]
  if ship and ship.kind == "ship" then
    ship.position = combat.copy(position)
    field.dirty = true
  end
end

function area.leave(field, entryId, voyageId)
  field.views[entryId] = nil
  if not voyageId then return end
  area.remove(field, voyageId)
  for id, object in pairs(field.objects) do
    if object.voyageId == voyageId then area.remove(field, id) end
  end
end

local function expire(field, now)
  if not field.nextExpiry or now < field.nextExpiry then return end
  field.nextExpiry = nil
  for id, obj in pairs(field.objects) do
    if obj.kind == "salvo" then
      local deadline = obj.firedAt + obj.duration
      if now >= deadline then
        area.remove(field, id)
      else
        field.nextExpiry = math.min(field.nextExpiry or math.huge, deadline)
      end
    end
  end
end

function area.take_changes(field, now)
  expire(field, now)
  local changed = field.dirty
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
          targetVoyageId = impact.targetVoyageId, position = impact.position, radius = impact.radius,
          hp = impact.hp, deathId = impact.deathId,
        }
        if not combat.valid_hit(hit) then return false end
      end
      local remaining = combat.copy(salvo)
      table.remove(remaining.inFlight, i)
      field.objects[id] = #remaining.inFlight > 0 and remaining or nil
      field.dirty = true
      return true, hit
    end
  end
  return false
end

-- 按剩余航线到观察者的最短水平距离筛选，包含服务端给出的爆炸范围。
local function nearby(observer, object, distance, now)
  local point = object.position or object.origin
  local dx, dz = observer.x - point.x, observer.z - point.z
  if object.kind == "salvo" then
    local x, z = object.target.x - point.x, object.target.z - point.z
    local lengthSquared = x * x + z * z
    if lengthSquared > 0 then
      local progress = math.max(0, (now - object.firedAt) / object.duration)
      local ratio = math.max(progress, math.min(1, (dx * x + dz * z) / lengthSquared))
      dx, dz = dx - ratio * x, dz - ratio * z
    end
  end
  return dx * dx + dz * dz <= (distance + (object.radius or 0)) ^ 2
end

function area.refresh(field, session, now, request, hit)
  if not session.shipPosition or not session.voyageId then return nil end
  local view = field.views[session.entryId]
  if request then
    if not combat.valid_area_request(request) or request.entryId ~= session.entryId
      or request.voyageId ~= session.voyageId then return nil end
    if not view or view.voyageId ~= session.voyageId then
      view = { version = 0, voyageId = session.voyageId, visible = {} }
      field.views[session.entryId] = view
    end
  end
  if not view or view.voyageId ~= session.voyageId then return nil end
  expire(field, now)
  local visible, changes, removed = {}, {}, {}
  for id, object in pairs(field.objects) do
    if nearby(session.shipPosition, object, field.distance, now) then
      visible[id] = object
      if object ~= view.visible[id] then changes[id] = object end
    end
  end
  for id in pairs(view.visible) do
    if not visible[id] then removed[#removed + 1] = id end
  end
  -- 命中是一次性事件，补发只包含现存对象。发射方和受击方也需要本次命中。
  if hit and (request or (session.voyageId ~= hit.voyageId and session.voyageId ~= hit.targetVoyageId
    and not nearby(session.shipPosition, hit, field.distance, now))) then hit = nil end
  if next(changes) or #removed > 0 or hit then
    view.version = view.version + 1
    view.visible = visible
  elseif not request then
    return nil
  end
  return combat.build_area_message(session, view.version, request, request and visible or changes, removed, hit)
end

return area
