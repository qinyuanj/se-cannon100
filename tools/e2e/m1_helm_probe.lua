-- 试玩航路只提供摇杆采样或机器人操舵，进度取自每步实际船位。
local run = game:GetService("RunService")
assert(run:IsStudio() and (run:IsServer() or run:IsClient()), "仅限 SE 试玩")
local server = run:IsServer()
local main = require(server and "server.main" or "client.main")
if main.m1Helm then return main.m1Helm.read() end
local runtime = main.runtime
local world = game:GetService("World")
local helm = { points = {}, index = 1 }
local seaScene = require("common.domain.sea_map").get_scene()
local harbor = seaScene.harbor
local harborGeometry = require("common.domain.harbor_geometry")
local GATE_EXIT_CLEARANCE_METERS = 12
local disconnect

function helm.read()
  return table.concat({
    "M1_HELM", "done=" .. tostring(helm.index > #helm.points), "index=" .. helm.index,
    "error=" .. tostring(helm.error), "x=" .. tostring(helm.x), "z=" .. tostring(helm.z),
    "inputSeq=" .. (helm.lastControl and helm.lastControl.inputSeq or -1), "key=" .. (helm.key or "none"),
    "forwardX=" .. tostring(helm.forwardX), "forwardZ=" .. tostring(helm.forwardZ),
  }, " ")
end

function helm.follow(points, delivery)
  assert(helm.index > #helm.points, "上一航段未结束")
  helm.index, helm.points, helm.delivery = 1, points, delivery
  helm.deadline = world:GetServerTime() + 55
  return helm.read()
end

function helm.course(x, z, heading, delivery)
  local points = {}
  local position
  if server then
    position = helm.bot().shipPosition
  else
    position = main.shipPresentation:get_bound_ship_unit():GetPivot().Position
  end
  local currentHarbor
  for _, candidate in ipairs(seaScene.harbors) do
    if harborGeometry.in_harbor(candidate, { x = position.x, z = position.z }) then
      currentHarbor = candidate
      break
    end
  end
  if currentHarbor == harbor then
    local approach = require("common.domain.route_config").get_approach()
    if position.x > harbor.center.x then
      points[1] = { x = position.x, z = 7 }
      points[2] = { x = approach[1].x, z = 7 }
    else
      points[1] = approach[1]
    end
    for i = 2, 6 do points[#points + 1] = approach[i] end
  elseif currentHarbor then
    -- 非东港按距目标最近的门先穿门心再外延离开环礁，避免直线驶向目标时触碰本港岩岸。
    local bestGate, bestMiddle, bestDist = nil, nil, math.huge
    for _, gate in ipairs(currentHarbor.gates) do
      local mx, mz = (gate.a.x + gate.b.x) / 2, (gate.a.z + gate.b.z) / 2
      local dist = (mx - x) ^ 2 + (mz - z) ^ 2
      if dist < bestDist then
        bestGate, bestMiddle, bestDist = gate, { x = mx, z = mz }, dist
      end
    end
    if bestGate then
      local nx = bestMiddle.x - currentHarbor.center.x
      local nz = bestMiddle.z - currentHarbor.center.z
      local nlen = math.sqrt(nx * nx + nz * nz)
      points[#points + 1] = bestMiddle
      points[#points + 1] = {
        x = bestMiddle.x + nx * (GATE_EXIT_CLEARANCE_METERS / nlen),
        z = bestMiddle.z + nz * (GATE_EXIT_CLEARANCE_METERS / nlen),
      }
    end
  end
  local finish = { x = x, z = z }
  if heading then
    local angle = math.rad(heading)
    finish.dx, finish.dz = math.sin(angle), math.cos(angle)
    points[#points + 1] = { x = x - 5 * finish.dx, z = z - 5 * finish.dz }
  end
  points[#points + 1] = finish
  return helm.follow(points, delivery)
end

local function steer(position, state)
  helm.x, helm.z = position.x, position.z
  local pickup = state.pickup
  if pickup and pickup.id == helm.delivery and (pickup.row == 17 or not helm.points[#helm.points].dx) then
    helm.index = #helm.points + 1
    return
  end
  if world:GetServerTime() > helm.deadline then
    helm.error = "navigation_timeout"
    helm.index = #helm.points + 1
    return
  end
  while helm.index <= #helm.points do
    local point = helm.points[helm.index]
    local dx, dz = point.x - position.x, point.z - position.z
    local distance = math.sqrt(dx * dx + dz * dz)
    if point.dx then
      distance = dx * point.dx + dz * point.dz
      dx, dz = point.dx, point.dz
    elseif distance > 0 then
      dx, dz = dx / distance, dz / distance
    end
    if distance > (server and 0.01 or 0.1) then
      local throttle = math.min(1, distance / (server and 2.5 or 4))
      return dx, dz, server and throttle or math.max(0.07, throttle)
    end
    helm.index = helm.index + 1
  end
end

if server then
  local scope = main.profileBridge.isolation.testScope
  assert(scope:match("^m1_contest_%w+$") and not scope:match("^m1_contest_gm"), "需要独立验收域")
  local contest = main.contestProbe
  local runner = contest and contest.runner or main.botRunner
  local botId = contest and contest.botId or "auto_1"
  function helm.bot() return runtime.registry.sessionsByAccount["bot_" .. botId] end
  local connection = run.PreSimulation:Connect(function()
    if helm.index > #helm.points then return end
    local ship = helm.bot()
    if not ship or not ship.shipPosition or ship.combat.death then return end
    local dx, dz, throttle = steer(ship.shipPosition, ship.combat)
    local result
    if dx then
      result = runner:submit_turn(botId, dx, dz, throttle)
    else
      result = runner:submit_stop(botId)
    end
    if not result.accepted then
      helm.error = result.reason
      helm.index = #helm.points + 1
    end
  end)

  local sea = runtime.pickups
  local random = sea.random
  local pickups = require("server.rules.pickups")
  function helm.bottles(plan)
    local coords = {}
    for x, z in plan:gmatch("(-?%d+),(-?%d+)") do
      coords[#coords + 1] = tonumber(x)
      coords[#coords + 1] = tonumber(z)
    end
    local index = 0
    sea.random = function(low, high)
      if low == 1 and high == 100 then return random(low, high) end
      index = index + 1
      local value = coords[index] or (index % 2 == 1 and -210 + index % 100 or -150)
      assert(value >= low and value <= high, "预定坐标超出合法抽样范围")
      return value
    end
    return "planned"
  end

  function helm.bottle(x, z, roll)
    for id, bottle in pairs(sea.bottles) do
      local p = bottle.object.position
      if p.x == x and p.z == z then
        pickups.set_roll(sea, "bottle", roll)
        return id
      end
    end
    return "waiting"
  end

  function helm.received(side, id)
    local ship = contest.session(side)
    local pickup = ship and ship.combat.pickup
    if not pickup or pickup.id ~= id or pickup.status ~= "confirmed" then return "waiting" end
    pickups.set_roll(sea, "bottle", nil)
    return "row=" .. pickup.row
  end

  disconnect = function()
    connection:Disconnect()
    sea.random = random
    pickups.set_roll(sea, "bottle", nil)
  end
else
  local mapper = require("client.rules.input_mapper")
  local sample = mapper.sample
  local presentation = main.shipPresentation
  mapper.sample = function(state, raw, now)
    local snapshot = runtime.syncState.currentSnapshot
    if state == presentation.state.mapper and helm.index <= #helm.points and snapshot
      and snapshot.voyageId == presentation.state.boundVoyageId and not snapshot.combat.death then
      local dx, dz, throttle = steer(presentation:get_bound_ship_unit():GetPivot().Position, snapshot.combat)
      if dx then
        local rx, rz = mapper.world_direction(raw, 1, 0)
        local fx, fz = mapper.world_direction(raw, 0, 1)
        raw.joystick = { x = rx * dx + rz * dz, y = fx * dx + fz * dz, length = throttle }
      else
        raw.forceStop = true
      end
    end
    local result = sample(state, raw, now)
    if result.action == "send_control_input" and not result.message.isStop then
      helm.lastControl = result.message
      -- 重开地图后镜头可能朝向任意方位，操船验收用这次采样的水平前向。
      local keys = raw.keys
      helm.key, helm.forwardX, helm.forwardZ = nil, nil, nil
      if result.inputSource == "keyboard" and keys.forward ~= keys.backward and not keys.left and not keys.right then
        helm.key = keys.forward and "W" or "S"
        helm.forwardX, helm.forwardZ = mapper.world_direction(raw, 0, 1)
      end
    end
    return result
  end
  disconnect = function() mapper.sample = sample end
end

function helm.stop()
  disconnect()
  main.m1Helm = nil
  return "stopped"
end

main.m1Helm = helm
return helm.read()
