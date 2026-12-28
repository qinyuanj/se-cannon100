-- 首次入场先看同一批宝箱，再让观察船从齐射视距外驶入。
local run = game:GetService("RunService")
assert(run:IsStudio() and (run:IsServer() or run:IsClient()), "仅限 SE 试玩")
local server = run:IsServer()
local main = require(server and "server.main" or "client.main")
if main.joinProbe then return main.joinProbe.read() end
local world = game:GetService("World")
local runtime = main.runtime
local probe = {}
local fields = {}
local function add(key, value)
  fields[#fields + 1] = key .. "=" .. tostring(value)
end

function probe.read()
  return "M1_JOIN run=" .. runtime.banner.runId .. " " .. table.concat(fields, " ")
end

if not server then
  local hud = main.combatHud.vfx
  local original = runtime.hooks.onAreaChanged
  local mapper = require("client.rules.input_mapper")
  local sample = mapper.sample
  local presentation = main.shipPresentation
  local camera = game:GetService("CameraService").LiveCamera
  local tracking, yaw, distance = camera.TrackingUnit, camera.Yaw, camera.Distance
  local active, seen, moving = false, nil, false
  local function observe(instance, objects, hit)
    if original then original(instance, objects, hit) end
    if not active then return end
    if hit and hit.salvoId == seen then probe.hits = probe.hits + 1 end
    for id, object in pairs(objects) do
      if not seen and object.kind == "salvo" then
        seen = id
        local item = hud.projectiles[id .. ":1"]
        local elapsed = world:GetServerTime() - object.firedAt
        add("salvo", id)
        add("elapsed", elapsed)
        add("duration", object.duration)
        add("fraction", elapsed / object.duration)
        add("flight", #object.inFlight)
        add("spawned", hud.stats.spawnedProjectiles - probe.spawned)
        add("flashes", hud.stats.muzzleFlashes - probe.flashes)
        if item then
          local dx = object.target.x - object.origin.x
          add("visual", (item.position.x - object.origin.x) / dx)
        end
      end
    end
  end
  runtime.hooks.onAreaChanged = observe

  function probe.approach()
    assert(not active, "请先停止上一轮观察")
    fields, active, moving = {}, true, true
    probe.hits, probe.spawned, probe.flashes = 0, hud.stats.spawnedProjectiles, hud.stats.muzzleFlashes
    add("initial", runtime.syncState.area.version)
    camera.Yaw = 270
    return probe.read()
  end

  mapper.sample = function(state, raw, now)
    if moving and state == presentation.state.mapper then
      local unit = presentation:get_bound_ship_unit()
      if not unit or unit:GetPivot().Position.x <= 130 then
        moving = false
        raw.forceStop = true
      else
        local rx = mapper.world_direction(raw, 1, 0)
        local fx = mapper.world_direction(raw, 0, 1)
        raw.joystick = { x = -rx, y = -fx, length = 1 }
      end
    end
    return sample(state, raw, now)
  end

  function probe.stop()
    runtime.hooks.onAreaChanged, mapper.sample = original, sample
    camera.TrackingUnit, camera.Yaw, camera.Distance = tracking, yaw, distance
    main.joinProbe = nil
    add("hits", probe.hits or 0)
    add("remaining", next(hud.projectiles) ~= nil)
    return probe.read()
  end
else
  assert((main.profileBridge.isolation.testScope or ""):match("^m1_contest_%w+$"), "请使用隔离档")
  local before = assert(runtime.beforeJoin, "请先让机器人开箱")
  local bot = assert(runtime.registry.sessionsByAccount.bot_auto_1)
  local observer
  for _, current in pairs(runtime.registry.sessionsByAccount) do
    if current.actorKind == "player" then observer = current end
  end
  assert(observer and observer.voyageId and before.occupied == 1, "需要开箱后首次入场的玩家")
  function probe.island()
    local site = runtime.pickups.sites[1]
    assert(math.abs(observer.shipPosition.x - 150) < 0.5 and math.abs(observer.shipPosition.z - 124) < 0.5)
    return table.concat({
      "M1_ISLAND", "entry=" .. observer.entryId, "before=" .. before.occupied,
      "claimed=" .. before.id, "paidAt=" .. before.at, "batch=" .. site.batch,
      "active=" .. tostring(site.active), "next=" .. tostring(site.respawnAt),
    }, " ")
  end

  local ballistics = require("common.domain.ballistics")
  local stats = require("common.domain.ship_stats").resolve(bot.combat)
  local preview = assert(ballistics.project(stats, {
    position = { x = 10, y = 0, z = 60 }, headingDeg = 90,
  }, { weapon = "cannon", aimMode = "tap" }, 0))
  local edge = preview.salvo.target.x + runtime.areaState.distance + preview.radius
  function probe.approach_point()
    return "M1_APPROACH x=" .. (edge + 10) .. " z=" .. preview.salvo.target.z .. " botX=" .. bot.shipPosition.x
  end
  local ready, salvo
  local step = run.PostSimulation:Connect(function()
    if not ready then return end
    local x = observer.shipPosition.x
    if x > edge + 6 then ready = "approaching" end
    if ready == "approaching" and x <= edge + 5 then
      ready = false
      local result = main.botRunner:submit_weapon("auto_1", "cannon")
      add("op", result.operationId)
      add("accepted", result.accepted)
      if not result.accepted then add("reason", result.reason) return end
      salvo = result.message.salvo
      add("salvo", salvo.id)
      add("fireX", x)
      add("at", salvo.firedAt)
      add("duration", salvo.duration)
    end
  end)
  local heartbeat = run.Heartbeat:Connect(function()
    if not salvo then return end
    local view = runtime.areaState.views[observer.entryId]
    if view and view.visible[salvo.id] then
      local elapsed = world:GetServerTime() - salvo.firedAt
      add("viewX", observer.shipPosition.x)
      add("elapsed", elapsed)
      add("fraction", elapsed / salvo.duration)
      add("version", view.version)
      salvo = nil
    end
  end)

  function probe.arm()
    assert(not ready and not salvo, "上一轮尚未结束")
    fields = {}
    add("claimed", before.id)
    add("paidAt", before.at)
    add("before", before.occupied)
    add("entry", observer.entryId)
    add("edge", edge)
    assert(math.abs(bot.shipPosition.x - 10) < 0.2 and math.abs(bot.shipPosition.z - 60) < 0.2)
    assert(observer.shipPosition.x > edge + 6)
    ready = true
    return probe.read()
  end

  function probe.stop()
    step:Disconnect()
    heartbeat:Disconnect()
    main.joinProbe = nil
    return probe.read()
  end
end

main.joinProbe = probe
return probe.read()
