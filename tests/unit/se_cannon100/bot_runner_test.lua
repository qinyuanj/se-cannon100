local constants = require("common.m0.constants")
local combat = require("common.m1.combat_protocol")
local route_config = require("common.m0.route_config")
local scene_config = require("common.m1.scene_config")
local local_bot = require("server.rules.local_bot")
local session_registry = require("server.rules.session_registry")
local ship_control = require("server.rules.ship_control")
local signal = require("tests.support.ordered_signal")

local scene = scene_config.get_scene()
local mark = route_config.get_approach()[6]
local secondBerth = scene.harbor.berths[2]
local BOT_ID = "duel_1"
local BOT_ACCOUNT_KEY = local_bot.BOT_ACCOUNT_PREFIX .. BOT_ID
local PLAYER_KEY = "1001"
local PLAYER_NAME = "M1剧本机器人"

local function load_map_modules(gameObject)
  local env = setmetatable({
    game = gameObject,
    print = function() end,
  }, { __index = _G })
  local utils = assert(loadfile("server/host/host_utils.lua", "t", env))()
  env.require = function(name)
    if name == "server.host.host_utils" then
      return utils
    end
    return require(name)
  end
  return {
    host_utils = utils,
    datastore_bridge = assert(loadfile("server/host/datastore_bridge.lua", "t", env))(),
    route_tracker = assert(loadfile("server/host/route_tracker.lua", "t", env))(),
    runtime = assert(loadfile("server/host/runtime.lua", "t", env))(),
    bot_runner = assert(loadfile("server/host/bot_runner.lua", "t", env))(),
  }
end

local function spawn_unit(name, x, z, capacity)
  return {
    Name = name,
    Position = { x = x, y = 0, z = z },
    CFrame = { LookVector = { x = 0, y = 0, z = 1 } },
    Capacity = capacity,
    IsA = function(_, className)
      return className == "SpawnLocationUnit"
    end,
  }
end

local function start_bus()
  local bus = {
    now = 5,
    tasks = {},
    lastHeading = {},
  }
  local guid = 0
  local remote = { OnServerEvent = signal(), OnClientEvent = signal() }
  function remote:FireClient() end
  local playersService = { PlayerAdded = signal(), PlayerRemoving = signal() }
  function playersService:GetPlayers() return {} end
  function playersService:GetPlayerByUserId() return nil end
  local runService = {
    IsStudio = function() return true end,
    IsServer = function() return true end,
    PreSimulation = signal(),
    PostSimulation = signal(),
    Heartbeat = signal(),
  }
  local world = {
    GetServerTime = function() return bus.now end,
    GetDescendants = function()
      return {
        spawn_unit("player_mark", mark.x, mark.z, 1),
        spawn_unit("bot_berth_2", secondBerth.x, secondBerth.z, 1),
      }
    end,
  }
  local taskService = {
    Spawn = function(_, fn)
      bus.tasks[#bus.tasks + 1] = fn
    end,
    Wait = function() end,
  }
  local services = {
    RunService = runService,
    Players = playersService,
    ReplicatedStorage = {
      FindFirstChild = function(_, name)
        if name == constants.REMOTE_EVENT_NAME then
          return remote
        end
      end,
    },
    World = world,
    Task = taskService,
  }
  local gameObject = {
    JobId = "job-bot-runner-test",
    GenerateGUID = function()
      guid = guid + 1
      return "guid-" .. tostring(guid)
    end,
  }
  function gameObject:GetService(name)
    return services[name]
  end

  local modules = load_map_modules(gameObject)
  bus.modules = modules
  bus.gameObject = gameObject
  bus.run = runService
  bus.world = world

  local profileBridge = modules.datastore_bridge.new({})
  local routeTracker = modules.route_tracker.new({ profileBridge = profileBridge })
  local controller = ship_control.new({ seaBounds = scene.sea })
  local shipBody = {
    controller = controller,
    get_ship_pose = function(_, accountKey)
      return ship_control.get_ship(controller, accountKey)
    end,
  }
  bus.profileBridge = profileBridge
  bus.routeTracker = routeTracker
  bus.shipBody = shipBody
  bus.controller = controller

  local baseHooks = {
    combat = { scene = scene, sweep = function() end },
    progression = require("server.host.progression").new(profileBridge),
    onSessionSpawned = function(_, session)
      ship_control.register_ship(controller, {
        accountKey = session.accountKey,
        entryId = session.entryId,
        voyageId = session.voyageId,
        position = session.shipPosition,
        headingDeg = session.shipHeadingDeg,
      }, bus.now)
      return true
    end,
    onSessionCleanup = function(_, cleanup)
      ship_control.unregister_ship(controller, cleanup.accountKey, cleanup.entryId, cleanup.voyageId)
      routeTracker:handle_session_cleanup(cleanup)
    end,
    onSimulationStep = function(_, dt)
      bus.pendingStep = ship_control.step(controller, dt, bus.now)
    end,
    onPostSimulation = function(instance)
      local stepResult = bus.pendingStep
      bus.pendingStep = nil
      if stepResult then
        for _, snap in ipairs(stepResult.ships) do
          local previousHeading = bus.lastHeading[snap.accountKey]
          if snap.moved or previousHeading == nil
            or math.abs(snap.headingDeg - previousHeading) > 1e-6 then
            bus.lastHeading[snap.accountKey] = snap.headingDeg
            instance:update_ship_pose(snap.accountKey, snap.position, snap.headingDeg)
          end
        end
        routeTracker:handle_after_step(stepResult, instance)
      end
    end,
  }
  local composed = modules.datastore_bridge.create_runtime_hooks(profileBridge, baseHooks)
  local runtime = modules.runtime.start(composed)
  bus.runtime = runtime

  function bus:flush_tasks()
    local processed = 0
    while #self.tasks > 0 do
      local fn = table.remove(self.tasks, 1)
      fn()
      processed = processed + 1
      assert.is_true(processed < 10000)
    end
  end
  function bus:frame(dt)
    self.now = self.now + dt
    self.run.PreSimulation:emit(dt)
    self.run.PostSimulation:emit(dt)
    self.run.Heartbeat:emit(dt)
    self:flush_tasks()
  end
  function bus:register_player()
    local registered = session_registry.register_player(runtime.registry, {
      accountKey = PLAYER_KEY,
      displayName = PLAYER_NAME,
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "test:player",
      requiresRecovery = false,
    }, self.now)
    assert.are.equal("spawned", registered.action)
    assert.are_not.equal(false, composed.onSessionSpawned(runtime, registered.session, nil))
    self.playerVoyageId = registered.session.voyageId
    return registered.session
  end
  function bus:new_runner(extra)
    local deps = {
      runtime = runtime,
      shipBody = shipBody,
      profileBridge = profileBridge,
      routeTracker = routeTracker,
    }
    for key, value in pairs(extra or {}) do
      deps[key] = value
    end
    return modules.bot_runner.new(deps, { testEnabled = true })
  end
  function bus:hook_runner(runner)
    local previous = runtime.hooks.onSimulationStep
    local wrapped = function(runtimeInstance, dt)
      runner:step(dt)
      previous(runtimeInstance, dt)
    end
    runtime.hooks.onSimulationStep = wrapped
    return function()
      if runtime.hooks.onSimulationStep == wrapped then
        runtime.hooks.onSimulationStep = previous
      end
    end
  end
  return bus
end

local function bring_bot_to_duel_ready(bus, runner)
  local spawned = runner:spawn_bot(BOT_ID, { displayName = PLAYER_NAME })
  assert.is_true(spawned.ok, spawned.reason)
  local entering = runner:get_bot_status(BOT_ID)
  assert.are.equal(local_bot.PHASES.ENTERING, entering.bot.phase)
  assert.is_nil(entering.session.voyageId)

  bus:flush_tasks()
  local sailing = runner:get_bot_status(BOT_ID)
  assert.are.equal(local_bot.PHASES.SAILING, sailing.bot.phase)
  assert.are.equal(BOT_ACCOUNT_KEY, sailing.accountKey)
  assert.is_near(secondBerth.x, sailing.pose.position.x, 1e-6)
  assert.is_near(secondBerth.z, sailing.pose.position.z, 1e-6)
  assert.are_not.equal(bus.playerVoyageId, sailing.session.voyageId)
  assert.are.equal("bot_berth_2#2", sailing.bot.spawnPointId)
  assert.are.equal(constants.ACTOR_KINDS.LOCAL_BOT, sailing.session.actorKind)

  local playerPose = bus.shipBody:get_ship_pose(PLAYER_KEY)
  local started = runner:sail_duel(BOT_ID, playerPose, { harbor = scene.harbor })
  assert.is_true(started.ok, started.reason)
  assert.are.equal("sailing", runner.duel.state.phase)

  local frames = 0
  local minimumDistance = math.huge
  local maximumZ = -math.huge
  while runner.duel.state.phase == "sailing" and frames < 2000 do
    bus:frame(1 / 30)
    frames = frames + 1
    local pose = bus.shipBody:get_ship_pose(BOT_ACCOUNT_KEY)
    local player = bus.shipBody:get_ship_pose(PLAYER_KEY)
    local distance = math.sqrt(
      (pose.position.x - player.position.x) ^ 2 + (pose.position.z - player.position.z) ^ 2
    )
    if distance < minimumDistance then
      minimumDistance = distance
    end
    if pose.position.z > maximumZ then
      maximumZ = pose.position.z
    end
  end
  assert.are.equal("arrived", runner.duel.state.phase)
  assert.is_true(frames < 2000)
  return minimumDistance, maximumZ
end

local function count_salvos(runtime, voyageId)
  local count = 0
  for _, object in pairs(runtime.areaState.objects) do
    if object.kind == "salvo" and object.voyageId == voyageId then
      count = count + 1
    end
  end
  return count
end

describe("server.host.bot_runner 剧本出航与还击", function()
  it("bot 平台 provider 被覆盖后 stop 复原原值，不传 bridge 时保持宿主原值", function()
    local bus = start_bus()
    local original = function()
      return { ok = true, isSimulated = true }
    end
    local fakeBridge = {
      botPlatformProvider = original,
      calls = {},
    }
    function fakeBridge:set_bot_platform_provider(provider)
      self.botPlatformProvider = provider
      self.calls[#self.calls + 1] = provider
    end

    local runner = bus:new_runner({ commodityBridge = fakeBridge })
    assert.is_true(runner.enabled)
    assert.are_not.equal(original, fakeBridge.botPlatformProvider)
    assert.are.equal("function", type(fakeBridge.botPlatformProvider))
    runner:stop()
    assert.are.equal(original, fakeBridge.botPlatformProvider)

    local direct = bus:new_runner()
    assert.are.equal(original, fakeBridge.botPlatformProvider)
    direct:stop()
    assert.are.equal(original, fakeBridge.botPlatformProvider)
  end)

  it("spawn_bot 异步 recovery 后从第二泊位真实出港，绕开玩家停在正前方 30.65 米朝南", function()
    local bus = start_bus()
    bus:register_player()
    local runner = bus:new_runner()
    local unhook = bus:hook_runner(runner)
    local minimumDistance, maximumZ = bring_bot_to_duel_ready(bus, runner)
    unhook()

    local pose = bus.shipBody:get_ship_pose(BOT_ACCOUNT_KEY)
    local playerPose = bus.shipBody:get_ship_pose(PLAYER_KEY)
    local metrics = require("server.rules.duel_bot").measure(runner.duel.state, pose, playerPose)
    assert.is_true(metrics.duelReady)
    assert.is_true(metrics.playerCheck.ok)
    assert.is_near(30.65, metrics.gapMeters, 0.05)
    assert.is_near(0, metrics.lateralMeters, 0.05)
    assert.is_near(0, metrics.headingErrorDeg, 0.05)
    assert.is_false(pose.isMoving)
    assert.is_true(minimumDistance > 6)
    assert.is_true(maximumZ > mark.z + 30.65 + 3)
  end)

  it("到位后双方正式火炮各三发两中，机器人同号重放不重发且装填拒绝可观察", function()
    local bus = start_bus()
    bus:register_player()
    local runner = bus:new_runner()
    local unhook = bus:hook_runner(runner)
    bring_bot_to_duel_ready(bus, runner)

    local fired = runner:submit_weapon(BOT_ID, "cannon")
    assert.is_true(fired.ok)
    assert.are.equal("receipt", fired.action)
    assert.is_true(fired.accepted, fired.reason)
    assert.are.equal("cannon", fired.weapon)
    assert.are.equal(3, #fired.message.salvo.inFlight)
    assert.is_truthy(fired.operationId:match("^duel:bot_duel_1:cannon:%d+$"))
    local salvoId = fired.message.salvo.id
    local botSession = session_registry.get_session(bus.runtime.registry, BOT_ACCOUNT_KEY)
    assert.are.equal(1, count_salvos(bus.runtime, botSession.voyageId))

    local replayed = runner:replay_weapon(BOT_ID, fired.payload)
    assert.is_true(replayed.ok)
    assert.are.equal("replay", replayed.action)
    assert.is_true(replayed.accepted)
    assert.are.equal(fired.operationId, replayed.operationId)
    assert.are.equal(salvoId, replayed.message.salvo.id)
    assert.are.equal(1, count_salvos(bus.runtime, botSession.voyageId))

    for _ = 1, 40 do
      bus:frame(1 / 30)
    end
    unhook()
    local playerSession = session_registry.get_session(bus.runtime.registry, PLAYER_KEY)
    local botSessionAfter = session_registry.get_session(bus.runtime.registry, BOT_ACCOUNT_KEY)
    assert.are.equal(420, playerSession.combat.hp)
    assert.are.equal(420, bus.runtime.areaState.objects[bus.playerVoyageId].hp)
    assert.are.equal(500, botSessionAfter.combat.hp)

    local cooldown = runner:submit_weapon(BOT_ID, "cannon")
    assert.is_true(cooldown.ok)
    assert.is_false(cooldown.accepted)
    assert.are.equal("cooldown", cooldown.reason)
    assert.is_nil(cooldown.message.salvo)
    assert.are_not.equal(fired.operationId, cooldown.operationId)

    local playerIntent = combat.build_weapon_intent(
      playerSession.entryId,
      playerSession.voyageId,
      "test:player:cannon:1",
      { weapon = "cannon", aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1 },
      playerSession.connectionEpoch
    )
    local playerResult = bus.runtime:submit_weapon_intent({
      accountKey = PLAYER_KEY,
      displayName = PLAYER_NAME,
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = playerSession.connectionId,
    }, playerIntent, bus.now)
    assert.are.equal("receipt", playerResult.action)
    assert.is_true(playerResult.message.accepted, playerResult.message.reason)
    assert.are.equal(3, #playerResult.message.salvo.inFlight)

    local unhook2 = bus:hook_runner(runner)
    for _ = 1, 40 do
      bus:frame(1 / 30)
    end
    unhook2()
    assert.are.equal(420, session_registry.get_session(bus.runtime.registry, BOT_ACCOUNT_KEY).combat.hp)
    assert.are.equal(420, session_registry.get_session(bus.runtime.registry, PLAYER_KEY).combat.hp)

    local weaponLogs = {}
    for _, entry in ipairs(local_bot.get_logs(runner.state)) do
      if entry.event == "bot_weapon_intent" then
        weaponLogs[#weaponLogs + 1] = entry
      end
    end
    assert.is_true(#weaponLogs >= 3)
    assert.are.equal(BOT_ACCOUNT_KEY, weaponLogs[1].accountKey)
    assert.are.equal(fired.operationId, weaponLogs[1].detail.operationId)
    assert.is_true(weaponLogs[1].detail.accepted)
    assert.are.equal(salvoId, weaponLogs[1].detail.salvoId)
  end)

  it("destroy_bot 等异步离场保存后核对零残留，只清理自己的机器人并保留同名玩家", function()
    local bus = start_bus()
    bus:register_player()
    local runner = bus:new_runner()
    local spawned = runner:spawn_bot(BOT_ID, { displayName = PLAYER_NAME })
    assert.is_true(spawned.ok)
    bus:flush_tasks()
    assert.are.equal(local_bot.PHASES.SAILING, runner:get_bot_status(BOT_ID).bot.phase)

    local before = runner:get_bot_status(BOT_ID)
    assert.is_false(before.residual.isClean)
    assert.is_true(before.residual.hasActiveSession)
    assert.is_true(before.residual.hasActiveShip)
    assert.is_true(before.residual.hasActiveLease)

    local callbackResult
    local returned = runner:destroy_bot(BOT_ID, function(done)
      callbackResult = done
    end)
    assert.is_true(returned.pendingRelease)
    assert.is_nil(callbackResult)
    assert.is_nil(session_registry.get_session(bus.runtime.registry, BOT_ACCOUNT_KEY))
    assert.is_nil(ship_control.get_ship(bus.controller, BOT_ACCOUNT_KEY))
    assert.is_not_nil(bus.profileBridge.store:get_active_lease(BOT_ACCOUNT_KEY))
    assert.is_not_nil(session_registry.get_session(bus.runtime.registry, PLAYER_KEY))
    assert.is_not_nil(ship_control.get_ship(bus.controller, PLAYER_KEY))
    assert.is_false(runner:get_bot_status(BOT_ID).residual.isClean)

    bus:flush_tasks()
    assert.is_not_nil(callbackResult)
    assert.is_true(callbackResult.ok)
    assert.is_true(callbackResult.residual.isClean)
    local after = runner:get_bot_status(BOT_ID)
    assert.are.equal(local_bot.PHASES.DESTROYED, after.bot.phase)
    assert.is_true(after.residual.isClean)
    assert.is_false(after.residual.hasActiveSession)
    assert.is_false(after.residual.hasActiveShip)
    assert.is_false(after.residual.hasActiveLease)
    assert.is_false(after.residual.hasRouteProgress)
    assert.are.equal(0, after.residual.pendingMessageCount)
    assert.is_false(after.residual.berthStillOccupied)
    assert.is_not_nil(session_registry.get_session(bus.runtime.registry, PLAYER_KEY))
    assert.is_not_nil(ship_control.get_ship(bus.controller, PLAYER_KEY))
    assert.are.equal(PLAYER_NAME, session_registry.get_session(bus.runtime.registry, PLAYER_KEY).displayName)

    local rerun = bus:new_runner()
    local respawned = rerun:spawn_bot(BOT_ID, { displayName = PLAYER_NAME })
    assert.is_true(respawned.ok, respawned.reason)
    bus:flush_tasks()
    local status = rerun:get_bot_status(BOT_ID)
    assert.are.equal(local_bot.PHASES.SAILING, status.bot.phase)
    assert.is_near(secondBerth.x, status.pose.position.x, 1e-6)
    assert.is_near(secondBerth.z, status.pose.position.z, 1e-6)
    assert.is_not_nil(status.session.voyageId)
    assert.are_not.equal(before.session.voyageId, status.session.voyageId)

    local done = rerun:destroy_bot(BOT_ID)
    assert.is_true(done.pendingRelease)
    bus:flush_tasks()
    assert.is_true(rerun:get_bot_status(BOT_ID).residual.isClean)
  end)
end)

local function parse_status(line)
  assert.are.equal("string", type(line))
  assert.is_nil(line:find("\n", 1, true))
  local fields = {}
  for key, value in line:gmatch("([%w_]+)=([^%s]+)") do
    fields[key] = value
  end
  return fields
end

describe("tools/e2e/m1_duel_probe", function()
  it("Studio 服务端注入后自动注册第二角色，可读、航行、还击、重放、清理并重跑", function()
    local bus = start_bus()
    bus:register_player()
    local main = {
      runtime = bus.runtime,
      shipBody = bus.shipBody,
      profileBridge = bus.profileBridge,
      routeTracker = bus.routeTracker,
    }
    local sentinel = function()
      return { ok = true, isSimulated = true }
    end
    main.commodityBridge = {
      botPlatformProvider = sentinel,
    }
    function main.commodityBridge:set_bot_platform_provider(provider)
      self.botPlatformProvider = provider
    end
    local env = setmetatable({
      game = bus.gameObject,
      print = function() end,
      require = function(name)
        if name == "server.main" then
          return main
        end
        if name == "server.host.bot_runner" then
          return bus.modules.bot_runner
        end
        return require(name)
      end,
    }, { __index = _G })
    local chunk = assert(loadfile("tools/e2e/m1_duel_probe.lua", "t", env))
    local originalStep = bus.runtime.hooks.onSimulationStep
    local originalFinishShot = bus.runtime.finish_shot

    local injected = parse_status(chunk())
    assert.are.equal("server", injected.side)
    assert.are.equal("active", injected.probe)
    assert.are.equal("entering", injected.botPhase)
    assert.are.equal("bot_duel_1", injected.bot)
    assert.are.equal("false", injected.duelReady)
    assert.are.equal("none", injected.lastOp)
    assert.are.equal("none", injected.lastAccepted)
    assert.are.equal("none", injected.lastSalvo)
    assert.are.equal("false", injected.cleaned)
    assert.is_not_nil(main.duelProbe)
    assert.are_not.equal(originalStep, bus.runtime.hooks.onSimulationStep)
    assert.are.equal(originalFinishShot, bus.runtime.finish_shot)
    assert.are.equal(sentinel, main.commodityBridge.botPlatformProvider)

    bus:flush_tasks()
    local sailing = parse_status(main.duelProbe.read())
    assert.are.equal("sailing", sailing.botPhase)
    assert.are.equal("false", sailing.duelReady)
    assert.are.equal("500", sailing.botHp)
    assert.are.equal("500", sailing.playerHp)

    local requested = parse_status(main.duelProbe.sail())
    assert.are.equal("sailing", requested.script)
    assert.are.equal("running", requested.sailing)
    assert.are.equal("none", requested.error)

    local ready
    for _ = 1, 2000 do
      bus:frame(1 / 30)
      ready = parse_status(main.duelProbe.read())
      if ready.duelReady == "true" then
        break
      end
    end
    assert.are.equal("true", ready.duelReady)
    assert.are.equal("arrived", ready.script)
    assert.are.equal("arrived", ready.phase)
    assert.is_true(math.abs(tonumber(ready.gap) - 30.65) <= 0.05)
    assert.is_true(math.abs(tonumber(ready.lateral)) <= 0.05)
    assert.is_true(math.abs(tonumber(ready.headingErr)) <= 0.05)
    assert.are.equal("false", ready.moving)
    assert.are.equal("false", ready.cleaned)

    local fired = parse_status(main.duelProbe.fire("cannon"))
    assert.are.equal("receipt", fired.lastAction)
    assert.are.equal("true", fired.lastAccepted)
    assert.are.equal("cannon", fired.lastWeapon)
    assert.are_not.equal("none", fired.lastOp)
    assert.are_not.equal("none", fired.lastSalvo)
    assert.are.equal("3", fired.lastShots)
    assert.are.equal("1", fired.fires)
    local opId, salvoId = fired.lastOp, fired.lastSalvo

    local replayed = parse_status(main.duelProbe.replay())
    assert.are.equal("replay", replayed.lastAction)
    assert.are.equal("true", replayed.lastAccepted)
    assert.are.equal(opId, replayed.lastOp)
    assert.are.equal(salvoId, replayed.lastSalvo)
    assert.are.equal("1", replayed.replays)
    assert.are.equal("3", replayed.lastShots)

    local afterHit
    for _ = 1, 40 do
      bus:frame(1 / 30)
      afterHit = parse_status(main.duelProbe.read())
    end
    assert.are.equal("420", afterHit.playerHp)
    assert.are.equal("500", afterHit.botHp)

    local stopping = parse_status(main.duelProbe.stop())
    assert.are.equal("true", stopping.stopped)
    assert.are.equal("false", stopping.cleaned)
    assert.are.equal("true", stopping.pending)
    assert.are.equal("stopping", stopping.phase)
    assert.are.equal(originalStep, bus.runtime.hooks.onSimulationStep)

    bus:flush_tasks()
    local cleaned = parse_status(main.duelProbe.read())
    assert.are.equal("stopped", cleaned.phase)
    assert.are.equal("true", cleaned.cleaned)
    assert.are.equal("false", cleaned.pending)
    assert.are.equal("true", cleaned.ok)
    assert.are.equal("false", cleaned.duelReady)
    assert.are.equal("none", cleaned.error)
    assert.are.equal(sentinel, main.commodityBridge.botPlatformProvider)
    assert.are.equal(originalFinishShot, bus.runtime.finish_shot)
    assert.is_not_nil(session_registry.get_session(bus.runtime.registry, PLAYER_KEY))

    local rerun = parse_status(chunk())
    assert.are_not.equal("stopped", rerun.phase)
    assert.are.equal("entering", rerun.botPhase)
    bus:flush_tasks()
    local rerunSailing = parse_status(main.duelProbe.read())
    assert.are.equal("sailing", rerunSailing.botPhase)
    assert.are.equal("false", rerunSailing.cleaned)
    local rerunStopped = parse_status(main.duelProbe.stop())
    assert.are.equal("true", rerunStopped.stopped)
    bus:flush_tasks()
    local rerunCleaned = parse_status(main.duelProbe.read())
    assert.are.equal("true", rerunCleaned.cleaned)
    assert.are.equal(originalStep, bus.runtime.hooks.onSimulationStep)
  end)
end)
