-- 客户端只输出瞄准意图，具体射程和发射条件由战斗规则解释。
local input_mapper = require("client.rules.input_mapper")
local weapons = require("common.domain.weapons")
local weapon_gesture = {}
weapon_gesture.__index = weapon_gesture

local TAP_FRACTION = 0.04

local function finite(value)
  return type(value) == "number" and math.abs(value) < math.huge
end

local function valid_point(point)
  return point and finite(point.x) and finite(point.y)
end

function weapon_gesture.new(radius)
  assert(finite(radius) and radius > 0, "瞄准半径必须为正数")
  return setmetatable({ radius = radius }, weapon_gesture)
end

function weapon_gesture:begin(weapon, touchId, point)
  if self.active or not finite(touchId) or not valid_point(point) then return false end
  if not weapons.is_known(weapon) then return false end
  self.active = { weapon = weapon, touchId = touchId, x = point.x, y = point.y, dx = 0, dy = 0 }
  return true
end

function weapon_gesture:move(weapon, touchId, point, cancelled)
  local active = self.active
  if not active or active.weapon ~= weapon or active.touchId ~= touchId then
    return false
  end
  if not valid_point(point) then
    self:cancel()
    return false
  end
  active.dx, active.dy = point.x - active.x, point.y - active.y
  active.cancelled = cancelled
  return true
end

function weapon_gesture:preview(view)
  local active = self.active
  if not active then return nil end
  if active.cancelled then return { weapon = active.weapon, cancelled = true } end
  local distance = math.sqrt(active.dx * active.dx + active.dy * active.dy)
  local fraction = math.min(1, distance / self.radius)
  if fraction > TAP_FRACTION then
    local dx, dz, length = input_mapper.world_direction(view, active.dx, active.dy)
    if length == 0 or not finite(length) then return nil end
    return {
      weapon = active.weapon,
      aimMode = "drag",
      direction = { x = dx, z = dz },
      rangeFraction = fraction,
    }
  end
  local forward = view.shipForward
  if not forward or not finite(forward.x) or not finite(forward.z) then return nil end
  local length = math.sqrt(forward.x * forward.x + forward.z * forward.z)
  if length == 0 or not finite(length) then return nil end
  return {
    weapon = active.weapon,
    aimMode = "tap",
    direction = { x = forward.x / length, z = forward.z / length },
    rangeFraction = 1,
  }
end

function weapon_gesture:cancel()
  self.active = nil
end

function weapon_gesture:release(weapon, touchId, point, cancelled, view)
  -- 部分 PC 输入只派发开始和结束，结束位置也必须参与瞄准。
  if not self:move(weapon, touchId, point, cancelled) then return nil end
  local intent = self:preview(view)
  self:cancel()
  if not intent or intent.cancelled then return nil end
  return intent
end

return weapon_gesture
