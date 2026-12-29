local sea_map = require("common.domain.sea_map")
local route_config = require("common.domain.route_config")
local verify = {}
local GATE_HALF_SWEEP_METERS = 12

local function offset(origin, toward, meters)
  local dx, dz = toward.x - origin.x, toward.z - origin.z
  local scale = meters / math.sqrt(dx * dx + dz * dz)
  return { x = origin.x + dx * scale, z = origin.z + dz * scale }
end

-- #75 的直线航时以港心、岛心估算，实船必须先穿门心并离开礁石再转向。
local function approach(route, harbor)
  local nearest, middle, best = nil, nil, math.huge
  for _, gate in ipairs(harbor.gates) do
    local x, z = (gate.a.x + gate.b.x) / 2, (gate.a.z + gate.b.z) / 2
    local distance = (x - route.to.x) ^ 2 + (z - route.to.z) ^ 2
    if distance < best then
      nearest, middle, best = gate.name, { x = x, z = z }, distance
    end
  end
  local outside = offset(middle, route.from, -GATE_HALF_SWEEP_METERS)
  return {
    id = route.id, gate = nearest,
    points = {
      { x = route.from.x, z = route.from.z }, middle, outside,
      offset(route.to, outside, route_config.ORBIT_OFFSET_METERS),
    },
  }
end

function verify.plan()
  local scene = sea_map.get_scene()
  local routes, gates = {}, {}
  for index, route in ipairs(scene.routes) do
    routes[index] = approach(route, scene.harborByDir[route.harborDir])
  end
  for index, gate in ipairs(scene.gates) do gates[index] = gate.name end
  assert(#routes == 20 and #gates == 16, "五岛四港航线或门缺失")
  return { phase = "plan", all_passed = false, routes = routes, gates = gates }
end

return verify
