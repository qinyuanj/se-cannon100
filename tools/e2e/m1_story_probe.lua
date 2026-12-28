-- 七步剧本只提供航行输入和抽数。船位、奖励、伤害和复活均由运行时推进。
local run = game:GetService("RunService")
assert(run:IsStudio() and (run:IsServer() or run:IsClient()), "仅限 SE 试玩")
local server = run:IsServer()
local main = require(server and "server.main" or "client.main")
local contest = assert(main.contestProbe, "请先启动双船争夺探针")
if contest.story then return contest.story.read() end

local world = game:GetService("World")
local camera = not server and game:GetService("CameraService").LiveCamera
local originalYaw = camera and camera.Yaw
local story = { leg = "idle", index = 1, waypoints = {} }
local trace = {}
local cleanup
local CROSS_ANCHOR = { x = 135, z = 114 }

local function local_role()
  return server and (contest.bot_side or "B") or (contest.pc_side or "A")
end

local function approach_points()
  local approach = require("common.m0.route_config").get_approach()
  local points = {}
  for index = 1, 6 do points[index] = approach[index] end
  return points
end

-- 角色船位：服务端读角色会话；客户端本角色读当前船体，对手角色读区域同步对象。
local function position_of(role)
  if server then
    local actor = contest.role_session(role)
    if actor and actor.shipPosition then return actor.shipPosition end
    return CROSS_ANCHOR
  end
  local presentation = main.shipPresentation
  local snapshot = main.runtime.syncState.currentSnapshot
  if role == (contest.pc_side or "A") then
    local unit = presentation:get_bound_ship_unit()
    if unit then return unit:GetPivot().Position end
    return CROSS_ANCHOR
  end
  local ownVoyage = snapshot and snapshot.voyageId
  for _, object in pairs(main.runtime.syncState.area.objects or {}) do
    if object.kind == "ship" and object.id ~= ownVoyage and object.position then
      story.otherPos = object.position
      return object.position
    end
  end
  return story.otherPos or CROSS_ANCHOR
end

local function island_points(role)
  local heading = role == "A" and 45 or -45
  local state = server and contest.session("B").combat or main.runtime.syncState.currentSnapshot.combat
  local mark = contest.island_mark(heading, state)
  return { { x = mark.x - 9 * mark.dx, z = mark.z - 9 * mark.dz }, mark }
end

local function course(leg)
  local role = local_role()
  if leg == "island" then return island_points(role) end
  if leg == "race" then return { { x = role == "B" and 160 or 154, z = 70 } } end
  if leg == "depart" then
    local points = server and approach_points() or {}
    points[#points + 1] = { x = role == "B" and 178 or 142, z = 70 }
    return points
  end
  local aPos = position_of("A")
  local az = aPos.z or CROSS_ANCHOR.z
  local ax = aPos.x or CROSS_ANCHOR.x
  if leg == "cross" then
    if role == "A" then
      return { { x = 128, z = 114 }, { x = 135, z = 114, dx = 1, dz = 0 } }
    end
    local distance = require("server.rules.duel_bot").DISTANCE_METERS
    return { { x = 174, z = az }, { x = ax + distance, z = az, dx = -1, dz = 0 } }
  end
  if leg == "close" then
    return { { x = ax + 25, z = az, dx = -1, dz = 0 } }
  end
  if leg == "return" then
    -- 乙从复活泊位出港回到甲附近 25 米朝西对准甲。
    local points = approach_points()
    points[#points + 1] = { x = 174, z = az }
    points[#points + 1] = { x = ax + 25, z = az, dx = -1, dz = 0 }
    return points
  end
  if leg == "redeploy" then
    -- 甲离场重进后从泊位走西北门，经 (128,80) 到交火点 (135,114) 朝东。
    local points = approach_points()
    points[#points + 1] = { x = 128, z = 80 }
    points[#points + 1] = { x = 128, z = 114 }
    points[#points + 1] = { x = 135, z = 114, dx = 1, dz = 0 }
    return points
  end
  error("未知航段 " .. tostring(leg))
end

function story.read()
  return table.concat({
    "M1_STORY", "run=" .. main.runtime.banner.runId, "leg=" .. story.leg, "index=" .. story.index,
    "done=" .. tostring(story.index > #story.waypoints), "error=" .. tostring(story.error),
    "fired=" .. #trace, "sunkAt=" .. tostring(story.sunkAt),
    "role=" .. local_role(),
  }, " ")
end

function story.sail(leg)
  assert(story.index > #story.waypoints, "请先等上一航段结束")
  story.waypoints = course(leg)
  if camera then
    camera.Yaw = leg == "island" and (local_role() == "A" and 45 or -45) or 90
  end
  story.leg, story.index, story.deadline = leg, 1, world:GetServerTime() + 45
  return story.read()
end

local function steer(position)
  if world:GetServerTime() > story.deadline then
    story.error = "navigation_timeout"
    story.index = #story.waypoints + 1
    return
  end
  while story.index <= #story.waypoints do
    local point = story.waypoints[story.index]
    local dx, dz = point.x - position.x, point.z - position.z
    local distance = math.sqrt(dx * dx + dz * dz)
    if point.dx then
      distance = dx * point.dx + dz * point.dz
      dx, dz = point.dx, point.dz
    end
    if distance > (server and 0.01 or 0.1) then
      local throttle = math.min(1, distance / (server and 2.5 or 4))
      return dx, dz, server and throttle or math.max(0.07, throttle)
    end
    story.index = story.index + 1
  end
end

if server then
  local runtime = main.runtime
  local pickups = runtime.pickups
  local originalRandom = pickups.random
  local xy, other = { 160, 70 }, 0
  pickups.random = function()
    if #xy > 0 then return table.remove(xy, 1) end
    other = other + 1
    if other % 2 == 1 then return -200 + other end
    return -150
  end
  contest.roll("chest", 1)
  contest.roll("bottle", 1)
  local fire, sunk = runtime.hooks.onWeaponIntent, runtime.hooks.onShipSunk
  local replyAt
  runtime.hooks.onWeaponIntent = function(instance, actor, intent, now)
    local result = fire(instance, actor, intent, now)
    if result.salvo then
      local salvo = result.salvo
      local side = actor.actorKind == "player" and (contest.pc_side or "A") or (contest.bot_side or "B")
      trace[#trace + 1] = table.concat({ side, intent.operationId, salvo.id, salvo.ammo, now }, " ")
      if side == "A" and (contest.bot_side or "B") == "B" and story.leg == "island" and #trace == 1 then
        replyAt = now + 0.15
      end
    end
    return result
  end
  runtime.hooks.onShipSunk = function(instance, event)
    story.sunkAt = event.time
    if sunk then return sunk(instance, event) end
  end
  function story.shots() return table.concat(trace, "\n") end
  local connection = run.PreSimulation:Connect(function()
    local ship = contest.session("B")
    if ship and ship.shipPosition and not (ship.combat and ship.combat.death)
      and story.index <= #story.waypoints then
      local dx, dz, throttle = steer(ship.shipPosition)
      local result
      if dx then
        result = contest.runner:submit_turn(contest.botId, dx, dz, throttle)
      else
        result = contest.runner:submit_stop(contest.botId)
      end
      if not result.accepted then
        story.error = result.reason
        story.index = #story.waypoints + 1
      end
    end
    if replyAt and world:GetServerTime() >= replyAt then
      replyAt = nil
      if not contest.fire():find(":salvo:", 1, true) then story.error = "reply_rejected" end
    end
  end)
  cleanup = function()
    connection:Disconnect()
    runtime.hooks.onWeaponIntent, runtime.hooks.onShipSunk = fire, sunk
    pickups.random = originalRandom
    contest.roll("chest")
    contest.roll("bottle")
  end
else
  local mapper = require("client.rules.input_mapper")
  local sample = mapper.sample
  local presentation = main.shipPresentation
  mapper.sample = function(state, raw, now)
    local snapshot = main.runtime.syncState.currentSnapshot
    local alive = snapshot and snapshot.voyageId == presentation.state.boundVoyageId
      and not (snapshot.combat and snapshot.combat.death)
    if state == presentation.state.mapper and alive and story.index <= #story.waypoints then
      local dx, dz, throttle = steer(presentation:get_bound_ship_unit():GetPivot().Position)
      if dx then
        local rx, rz = mapper.world_direction(raw, 1, 0)
        local fx, fz = mapper.world_direction(raw, 0, 1)
        raw.joystick = { x = rx * dx + rz * dz, y = fx * dx + fz * dz, length = throttle }
      else
        raw.forceStop = true
      end
    end
    return sample(state, raw, now)
  end
  cleanup = function()
    mapper.sample = sample
    if camera then camera.Yaw = originalYaw end
  end
end

function story.stop()
  cleanup()
  contest.story = nil
end

contest.story = story
return story.read()
