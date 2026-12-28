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
local helm = assert(main.m1Helm, "请先加载航行探针")
local story = { leg = "idle" }
local trace = {}
local cleanup
local role = server and contest.bot_side or contest.pc_side

local function approach_points()
  local approach = require("common.domain.route_config").get_approach()
  local points = {}
  for index = 1, 6 do points[index] = approach[index] end
  return points
end

local function island_points()
  local heading = role == "A" and 45 or -45
  local state = server and contest.session("B").combat or main.runtime.syncState.currentSnapshot.combat
  local mark = contest.island_mark(heading, state)
  return { { x = mark.x - 9 * mark.dx, z = mark.z - 9 * mark.dz }, mark }
end

local function course(leg, ax, az, crossGap)
  if leg == "island" then return island_points() end
  if leg == "race" then return { { x = role == "B" and 160 or 154, z = 70 } } end
  if leg == "depart" then
    local points = server and approach_points() or {}
    points[#points + 1] = { x = role == "B" and 178 or 142, z = 70 }
    return points
  end
  if leg == "cross" then
    if role == "A" then
      return { { x = 128, z = 114 }, { x = 135, z = 114, dx = 1, dz = 0 } }
    end
    return { { x = 174, z = az }, { x = ax + crossGap, z = az, dx = -1, dz = 0 } }
  end
  if leg == "close" then
    return { { x = ax + 25, z = az, dx = -1, dz = 0 } }
  end
  if leg == "return" then
    local points = approach_points()
    points[#points + 1] = { x = 174, z = az }
    points[#points + 1] = { x = ax + 25, z = az, dx = -1, dz = 0 }
    return points
  end
  if leg == "redeploy" then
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
    "M1_STORY", "run=" .. main.runtime.banner.runId, "leg=" .. story.leg, "index=" .. helm.index,
    "done=" .. tostring(helm.index > #helm.points), "error=" .. tostring(helm.error),
    "fired=" .. #trace, "sunkAt=" .. tostring(story.sunkAt),
    "role=" .. role,
  }, " ")
end

function story.sail(leg, ax, az, crossGap)
  helm.follow(course(leg, ax, az, crossGap))
  if camera then
    camera.Yaw = leg == "island" and (role == "A" and 45 or -45) or 90
  end
  story.leg = leg
  return story.read()
end

if server then
  local runtime = main.runtime
  helm.bottles("160,70")
  contest.roll("chest", 1)
  contest.roll("bottle", 1)
  local fire, sunk = runtime.hooks.onWeaponIntent, runtime.hooks.onShipSunk
  local replyAt
  runtime.hooks.onWeaponIntent = function(instance, actor, intent, now)
    local result = fire(instance, actor, intent, now)
    if result.salvo then
      local salvo = result.salvo
      local side = actor.actorKind == "player" and contest.pc_side or contest.bot_side
      trace[#trace + 1] = table.concat({ side, intent.operationId, salvo.id, salvo.ammo, now }, " ")
      if side == "A" and intent.weapon == "cannon" then story.lastCannonA = intent end
      if side == "A" and contest.bot_side == "B" and story.leg == "island" and #trace == 1 then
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
    if replyAt and (main.gmClock and main.gmClock.now() or world:GetServerTime()) >= replyAt then
      replyAt = nil
      if not contest.fire():find(":salvo:", 1, true) then helm.error = "reply_rejected" end
    end
  end)
  cleanup = function()
    connection:Disconnect()
    runtime.hooks.onWeaponIntent, runtime.hooks.onShipSunk = fire, sunk
    contest.roll("chest")
    contest.roll("bottle")
  end
else
  cleanup = function()
    if camera then camera.Yaw = originalYaw end
  end
end

function story.stop()
  cleanup()
  helm.stop()
  contest.story = nil
end

contest.story = story
return story.read()
