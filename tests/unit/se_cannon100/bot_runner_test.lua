local constants = require("common.m0.constants")
local combat = require("common.m1.combat_protocol")
local harbor_geometry = require("common.m1.harbor_geometry")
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

local function start_bus(options)
  local opts = type(options) == "table" and options or {}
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
  local playerSpawn = type(opts.playerSpawn) == "table" and opts.playerSpawn or mark
  local world = {
    GetServerTime = function() return bus.now end,
    GetDescendants = function()
      return {
        spawn_unit(opts.playerSpawnName or "player_mark", playerSpawn.x, playerSpawn.z, 1),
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

  local combatHooks = {
    scene = scene,
    sweep = opts.sweep or function() end,
  }
  if opts.pickups then
    combatHooks.pickups = opts.pickups
  end
  local baseHooks = {
    combat = combatHooks,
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
  function bus:new_runner(extra, config)
    local deps = {
      runtime = runtime,
      shipBody = shipBody,
      profileBridge = profileBridge,
      routeTracker = routeTracker,
    }
    for key, value in pairs(extra or {}) do
      deps[key] = value
    end
    local runnerConfig = { testEnabled = true }
    for key, value in pairs(type(config) == "table" and config or {}) do
      runnerConfig[key] = value
    end
    return modules.bot_runner.new(deps, runnerConfig)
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
  -- 与 server/main.lua 及实机探针一致：先让主线完成本帧仿真步，再推进自主决策。
  function bus:hook_runner_after(runner)
    local previous = runtime.hooks.onSimulationStep
    local wrapped = function(runtimeInstance, dt)
      previous(runtimeInstance, dt)
      runner:step(dt)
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

local function pickup_random(low, high)
  assert(math.type(low) == "integer" and math.type(high) == "integer")
  if low == 1 and high == 100 then
    return 10
  elseif high > 200 then
    return 180
  end
  return 100
end

-- 离线用圆柱近似世界树干，验证自主弹道不会穿树干；真实扫掠仍由实机探针读取。
local function trunk_aware_sweep(from, to, radius)
  local dx, dz = to.x - from.x, to.z - from.z
  local lengthSquared = dx * dx + dz * dz
  local trunkRadius = 0.55
  local nearest, nearestRatio = math.huge, 0
  for _, tree in ipairs(scene.island.trees) do
    local ratio = 0
    if lengthSquared > 1e-12 then
      ratio = math.max(0, math.min(1, ((tree.x - from.x) * dx + (tree.z - from.z) * dz) / lengthSquared))
    end
    local x, z = from.x + dx * ratio, from.z + dz * ratio
    local gap = math.sqrt((tree.x - x) ^ 2 + (tree.z - z) ^ 2)
    if gap < nearest then
      nearest, nearestRatio = gap, ratio
    end
  end
  if nearest <= radius + trunkRadius then
    return nearestRatio, "trunk"
  end
  return nil
end

local function fire_player_cannon(bus, sequence, target)
  local playerSession = session_registry.get_session(bus.runtime.registry, PLAYER_KEY)
  local operationId = "test:player:autonomous:" .. tostring(sequence)
  local payload = combat.build_weapon_intent(
    playerSession.entryId,
    playerSession.voyageId,
    operationId,
    {
      weapon = "cannon",
      aimMode = "drag",
      target = { x = target.x, y = scene.sea.y, z = target.z },
    },
    playerSession.connectionEpoch
  )
  return bus.runtime:submit_weapon_intent({
    accountKey = PLAYER_KEY,
    displayName = PLAYER_NAME,
    actorKind = constants.ACTOR_KINDS.PLAYER,
    connectionId = playerSession.connectionId,
  }, payload, bus.now)
end

describe("server.host.bot_runner 自主模式入场、首选与回收", function()
  it("测试开关关闭时双条件门控拒绝入场，身份、会话、船、租约与泊位均无残留", function()
    local bus = start_bus()
    bus:register_player()
    local runner = bus:new_runner(nil, {
      testEnabled = false,
      autoAutonomous = true,
    })
    assert.is_false(runner.enabled)
    assert.are.equal(local_bot.GATE_REASONS.TEST_DISABLED, runner.gateReason)
    runner:step(1 / 30)
    bus:flush_tasks()
    assert.is_nil(local_bot.get_bot(runner.state, BOT_ACCOUNT_KEY))
    assert.are.equal(0, #local_bot.list_bots(runner.state))
    local residual = local_bot.inspect_residual(runner.state, runner:_rule_deps(), BOT_ACCOUNT_KEY)
    assert.is_true(residual.isClean)
    assert.is_false(residual.hasActiveSession)
    assert.is_false(residual.hasActiveShip)
    assert.is_false(residual.hasActiveLease)
    assert.is_false(residual.hasRouteProgress)
    assert.are.equal(0, residual.pendingMessageCount)
    assert.is_false(residual.berthStillOccupied)
    local denied = runner:start_autonomous("auto_1")
    assert.is_false(denied.ok)
    assert.are.equal(local_bot.GATE_REASONS.TEST_DISABLED, denied.reason)
  end)

  it("主入口自动模式先走正常读档入场并由正式路径首选技能10，stop 后异步释放全部残留", function()
    local bus = start_bus()
    bus:register_player()
    local runner = bus:new_runner(nil, {
      autoAutonomous = true,
    })
    assert.is_true(runner.autoAutonomous)
    local unhook = bus:hook_runner_after(runner)
    bus:frame(1 / 30)
    bus:flush_tasks()
    local status = runner:get_bot_status("auto_1")
    assert.are.equal(local_bot.PHASES.SAILING, status.bot.phase)
    assert.are.equal(constants.ACTOR_KINDS.LOCAL_BOT, status.session.actorKind)
    assert.are.equal(10, status.session.combat.growth.skills[1])
    assert.are.equal(1, #status.session.combat.growth.skills)
    assert.are.same({}, status.session.combat.growth.choices)

    bus:frame(1 / 30)
    local autonomous = runner:get_autonomous_status("auto_1")
    assert.is_true(autonomous.ok)
    assert.are.equal(10, autonomous.firstSkill)
    assert.are.equal("departing", autonomous.phase)
    assert.are.equal("turn", autonomous.lastPlan.action)
    assert.is_true(autonomous.turns >= 1)
    local explicit = runner:choose_first_skill("auto_1")
    assert.is_true(explicit.ok, explicit.reason)
    assert.is_true(explicit.alreadyChosen)
    assert.is_true(explicit.accepted)
    assert.are.equal(10, explicit.skillId)
    assert.are.equal(1, explicit.choiceNumber)

    assert.is_true(runner:get_bot_status("auto_1").pose.isMoving)
    runner:stop_autonomous()
    assert.is_false(runner:get_bot_status("auto_1").pose.isMoving)
    runner:stop()
    bus:flush_tasks()
    status = runner:get_bot_status("auto_1")
    assert.are.equal(local_bot.PHASES.DESTROYED, status.bot.phase)
    assert.is_true(status.residual.isClean)
    assert.is_false(status.residual.hasActiveSession)
    assert.is_false(status.residual.hasActiveShip)
    assert.is_false(status.residual.hasActiveLease)
    assert.is_false(status.residual.hasRouteProgress)
    assert.are.equal(0, status.residual.pendingMessageCount)
    assert.is_false(status.residual.berthStillOccupied)
    assert.is_false(runner.autoAutonomous)
    assert.is_not_nil(session_registry.get_session(bus.runtime.registry, PLAYER_KEY))
    unhook()
  end)

  it("主入口自动模式遇首次读档失败退回 IDLE 后按间隔重试，不永久停在旧脚本记录", function()
    local bus = start_bus()
    bus:register_player()
    local runner = bus:new_runner(nil, { autoAutonomous = true })
    local unhook = bus:hook_runner_after(runner)
    bus.now = bus.now + 1 / 30
    bus.run.PreSimulation:emit(1 / 30)
    assert.is_true(runner.autonomous ~= nil)
    local failed = bus.runtime:fail_recovery("bot_auto_1")
    assert.are.equal("recovery_failed", failed.action)
    bus:flush_tasks()
    bus:frame(1 / 30)
    assert.is_nil(session_registry.get_session(bus.runtime.registry, "bot_auto_1"))
    local idle = runner:get_bot_status("auto_1")
    assert.are.equal(local_bot.PHASES.IDLE, idle.bot.phase)
    for _ = 1, 35 do
      bus:frame(1 / 30)
    end
    local retried = runner:get_bot_status("auto_1")
    assert.are.equal(local_bot.PHASES.SAILING, retried.bot.phase)
    local autonomous = runner:get_autonomous_status("auto_1")
    assert.is_true(autonomous.ok)
    assert.are.equal(10, autonomous.firstSkill)
    assert.are.equal("departing", autonomous.phase)
    runner:stop()
    bus:flush_tasks()
    assert.is_true(runner:get_bot_status("auto_1").residual.isClean)
    unhook()
  end)

  it("自主出港后按真实位姿驶向射位，避开树干直击宝箱并由船体接触拾瓶入账", function()
    local bus = start_bus({
      pickups = { idPrefix = "autonomous-test", random = pickup_random },
      sweep = trunk_aware_sweep,
    })
    bus:register_player()
    local runner = bus:new_runner()
    local spawned = runner:spawn_bot(BOT_ID)
    assert.is_true(spawned.ok, spawned.reason)
    bus:flush_tasks()
    local ready = runner:get_bot_status(BOT_ID)
    assert.are.equal(local_bot.PHASES.SAILING, ready.bot.phase)
    assert.are.equal(10, ready.session.combat.growth.skills[1])
    local started = runner:start_autonomous(BOT_ID, { engageRadius = 0 })
    assert.is_true(started.ok, started.reason)
    local unhook = bus:hook_runner_after(runner)

    local sawDeparting, sawChestApproach, sawAligning, sawFiring = false, false, false, false
    local chestBalance, finalBalance = nil, 0
    local frames = 0
    while frames < 1800 do
      bus:frame(1 / 30)
      frames = frames + 1
      local status = runner:get_bot_status(BOT_ID)
      local phase = runner.autonomous.lastPlan and runner.autonomous.lastPlan.phase
      sawDeparting = sawDeparting or phase == "departing"
      sawChestApproach = sawChestApproach or phase == "sailing_chest"
      sawAligning = sawAligning or phase == "aligning_chest"
      sawFiring = sawFiring or phase == "firing_chest"
      local balance = status.session.combat.growth.balance
      if not chestBalance and balance >= 300 then
        chestBalance = balance
      end
      finalBalance = balance
      if balance >= 350 then
        break
      end
    end
    unhook()
    assert.is_true(sawDeparting)
    assert.is_true(sawChestApproach)
    assert.is_true(sawAligning)
    assert.is_true(sawFiring)
    assert.are.equal(300, chestBalance)
    assert.is_true(finalBalance >= 350)
    local autonomous = runner:get_autonomous_status(BOT_ID)
    assert.is_true(autonomous.acceptedFires >= 1)
    assert.is_true(autonomous.fires >= autonomous.acceptedFires)
    assert.is_true(autonomous.turns > 0)
    assert.is_true(autonomous.stops > 0)
    assert.is_nil(autonomous.error)
    local chest = bus.runtime.areaState.objects["autonomous-test:chest:1:1"]
    assert.is_nil(chest)
    assert.is_not_nil(autonomous.lastFire.operationId:match("^auto:"))
  end)

  it("从东泊位出港先在本侧北出到第二检查点纬度，再西行绕开西泊位玩家船并穿西北门", function()
    local firstBerth = scene.harbor.berths[1]
    local bus = start_bus({
      playerSpawn = { x = firstBerth.x, z = firstBerth.z },
    })
    bus:register_player()
    local playerStart = bus.shipBody:get_ship_pose(PLAYER_KEY)
    assert.is_near(firstBerth.x, playerStart.position.x, 1e-6)
    assert.is_near(firstBerth.z, playerStart.position.z, 1e-6)
    local runner = bus:new_runner()
    local spawned = runner:spawn_bot(BOT_ID)
    assert.is_true(spawned.ok, spawned.reason)
    bus:flush_tasks()
    local started = runner:start_autonomous(BOT_ID, { engageRadius = 0 })
    assert.is_true(started.ok, started.reason)
    local unhook = bus:hook_runner_after(runner)

    local sawBypass, arrived = false, false
    local maxPlayerDrift = 0
    for _ = 1, 1200 do
      bus:frame(1 / 30)
      local playerPose = bus.shipBody:get_ship_pose(PLAYER_KEY)
      local dx = playerPose.position.x - firstBerth.x
      local dz = playerPose.position.z - firstBerth.z
      maxPlayerDrift = math.max(maxPlayerDrift, math.sqrt(dx * dx + dz * dz))
      local plan = runner.autonomous.lastPlan or {}
      if plan.reason == "east_berth_bypass" then
        sawBypass = true
        assert.are.equal(1, plan.harborLeg)
        assert.is_true(harbor_geometry.in_harbor(scene.harbor, { x = plan.waypointX, z = plan.waypointZ }))
      end
      if plan.phase == "holding" and plan.reason == "no_targets" then
        arrived = true
        break
      end
    end
    unhook()
    assert.is_true(sawBypass)
    assert.is_true(arrived)
    assert.is_true(maxPlayerDrift < 0.01, string.format("玩家船被推离泊位 %.4f 米", maxPlayerDrift))
    local finalPose = bus.shipBody:get_ship_pose(BOT_ACCOUNT_KEY)
    assert.is_false(harbor_geometry.in_harbor(scene.harbor, finalPose.position))
    local autonomous = runner:get_autonomous_status(BOT_ID)
    assert.is_nil(autonomous.error)
    assert.is_true(autonomous.turns > 0)
    runner:stop()
    bus:flush_tasks()
    assert.is_true(runner:get_bot_status(BOT_ID).residual.isClean)
  end)

  it("自主追击开火、受击后停战被玩家击沉，等普通复活并重新出港", function()
    local bus = start_bus()
    bus:register_player()
    local runner = bus:new_runner()
    local spawned = runner:spawn_bot(BOT_ID)
    assert.is_true(spawned.ok, spawned.reason)
    bus:flush_tasks()
    local ready = runner:get_bot_status(BOT_ID)
    assert.are.equal(10, ready.session.combat.growth.skills[1])
    local originalVoyage = ready.session.voyageId
    local started = runner:start_autonomous(BOT_ID)
    assert.is_true(started.ok, started.reason)
    local unhook = bus:hook_runner_after(runner)

    local sawDeparting, sawChasing, sawFiringEnemy = false, false, false
    local playerHit
    for _ = 1, 900 do
      bus:frame(1 / 30)
      local plan = runner.autonomous.lastPlan or {}
      sawDeparting = sawDeparting or plan.phase == "departing"
      sawChasing = sawChasing or plan.phase == "chasing_enemy"
      sawFiringEnemy = sawFiringEnemy or plan.phase == "firing_enemy"
      local playerSession = session_registry.get_session(bus.runtime.registry, PLAYER_KEY)
      if playerSession.combat.hp < 500 then
        playerHit = playerSession.combat.hp
        break
      end
    end
    assert.is_true(sawDeparting)
    assert.is_true(sawChasing)
    assert.is_true(sawFiringEnemy)
    assert.are.equal(380, playerHit)
    local firing = runner:get_autonomous_status(BOT_ID)
    assert.is_true(firing.acceptedFires >= 1)
    assert.are.equal("enemy", firing.lastPlan.targetKind)
    assert.is_not_nil(firing.lastFire.operationId:match("^auto:"))

    local passive = runner:set_autonomous_options(BOT_ID, { engageRadius = 0 })
    assert.is_true(passive.ok, passive.reason)
    bus:frame(1 / 30)
    local hold = runner:get_autonomous_status(BOT_ID)
    assert.is_true(hold.lastPlan.targetKind == nil or hold.lastPlan.targetKind ~= "enemy")

    local sequence = 0
    local nextFireAt = 0
    local respawned = false
    for _ = 1, 3600 do
      local status = runner:get_bot_status(BOT_ID)
      local combatState = status.session and status.session.combat
      if status.session and status.session.voyageId == originalVoyage
        and combatState and not combat.is_sunk(combatState)
        and status.pose and bus.now >= nextFireAt then
        sequence = sequence + 1
        local receipt = fire_player_cannon(bus, sequence, status.pose.position)
        assert.are.equal("receipt", receipt.action)
        local playerPose = bus.shipBody:get_ship_pose(PLAYER_KEY)
        assert.is_true(receipt.message.accepted, string.format(
          "%s bot=(%.3f,%.3f) player=(%.3f,%.3f) heading=%.3f",
          tostring(receipt.message.reason),
          status.pose.position.x,
          status.pose.position.z,
          playerPose.position.x,
          playerPose.position.z,
          playerPose.headingDeg
        ))
        nextFireAt = receipt.message.cooldownUntil + 0.01
      end
      bus:frame(1 / 30)
      if (runner.autonomous and runner.autonomous.respawns or 0) >= 1 then
        respawned = true
        break
      end
    end
    assert.is_true(respawned, "机器人未在等待时间内完成普通复活")
    assert.is_true(sequence >= 4)
    local afterRespawn = runner:get_bot_status(BOT_ID)
    local autonomous = runner:get_autonomous_status(BOT_ID)
    assert.are.equal(1, autonomous.sinks)
    assert.are.equal(1, autonomous.respawns)
    assert.is_true(autonomous.hitsTaken >= 1)
    assert.are.equal(1, autonomous.state.deathCount)
    assert.are.equal(1, autonomous.state.respawnCount)
    assert.are.equal(2, autonomous.state.spawnCount)
    assert.are.not_equal(originalVoyage, afterRespawn.session.voyageId)
    assert.are.equal(local_bot.PHASES.SAILING, afterRespawn.bot.phase)
    assert.are.equal(500, afterRespawn.session.combat.hp)
    assert.is_nil(afterRespawn.session.combat.death)
    assert.is_true(afterRespawn.session.combat.shieldUntil > bus.now)
    assert.are.equal("departing", autonomous.phase)
    assert.are.equal("turn", autonomous.lastPlan.action)

    local spawnPose = afterRespawn.pose.position
    local turnsAtRespawn = autonomous.turns
    for _ = 1, 90 do
      bus:frame(1 / 30)
    end
    unhook()
    local cruising = runner:get_bot_status(BOT_ID)
    local cruisingAuto = runner:get_autonomous_status(BOT_ID)
    local dx = cruising.pose.position.x - spawnPose.x
    local dz = cruising.pose.position.z - spawnPose.z
    assert.is_true(math.sqrt(dx * dx + dz * dz) > 0.5)
    assert.is_true(cruisingAuto.turns > turnsAtRespawn)
    assert.are.equal("departing", cruisingAuto.phase)
    assert.are.equal(originalVoyage ~= cruising.session.voyageId, true)
  end)
end)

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

describe("tools/e2e/m1_autonomous_probe", function()
  it("Studio 服务端注入后沿主线之后推进、可读自主状态、停战恢复交战、清理并重跑", function()
    local bus = start_bus()
    bus:register_player()
    local sentinel = function()
      return { ok = true, isSimulated = true }
    end
    local providerCalls = 0
    local main = {
      runtime = bus.runtime,
      shipBody = bus.shipBody,
      profileBridge = bus.profileBridge,
      routeTracker = bus.routeTracker,
      commodityBridge = {
        botPlatformProvider = sentinel,
      },
    }
    function main.commodityBridge:set_bot_platform_provider(provider)
      providerCalls = providerCalls + 1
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
    local chunk = assert(loadfile("tools/e2e/m1_autonomous_probe.lua", "t", env))
    local originalStep = bus.runtime.hooks.onSimulationStep

    local injectedLine = chunk()
    assert.is_not_nil(injectedLine:match("^M1_AUTO "))
    local injected = parse_status(injectedLine)
    assert.are.equal("server", injected.side)
    assert.are.equal("active", injected.probe)
    assert.are.equal("entering", injected.botPhase)
    assert.are.equal("bot_auto_1", injected.bot)
    assert.are.equal("false", injected.cleaned)
    assert.are.equal("true", injected.ok)
    assert.is_not_nil(main.autonomousProbe)
    assert.are_not.equal(originalStep, bus.runtime.hooks.onSimulationStep)
    assert.are.equal(sentinel, main.commodityBridge.botPlatformProvider)
    assert.are.equal(0, providerCalls)

    bus:flush_tasks()
    bus:frame(1 / 30)
    local running = parse_status(main.autonomousProbe.read())
    assert.are.equal("sailing", running.botPhase)
    assert.are.equal("active", running.probe)
    assert.are.equal("10", running.firstSkill)
    assert.are.equal("chosen", running.firstChoice)
    assert.are.equal("departing", running.decision)
    assert.are.equal("turn", running.action)
    assert.is_true(tonumber(running.decisions) >= 1)
    assert.is_true(tonumber(running.turns) >= 1)
    assert.are.equal("true", running.ok)
    local berthX = tonumber(running.x)
    local berthZ = tonumber(running.z)

    for _ = 1, 30 do
      bus:frame(1 / 30)
    end
    running = parse_status(main.autonomousProbe.read())
    local dx = tonumber(running.x) - berthX
    local dz = tonumber(running.z) - berthZ
    assert.is_true(math.sqrt(dx * dx + dz * dz) > 0.5)
    assert.is_true(tonumber(running.turns) > 1)
    assert.are.equal("departing", running.decision)

    local passive = parse_status(main.autonomousProbe.passive())
    assert.are.equal("true", passive.ok)
    bus:frame(1 / 30)
    passive = parse_status(main.autonomousProbe.read())
    assert.are.equal("true", passive.ok)
    assert.are.equal("none", passive.target)
    local engaged = parse_status(main.autonomousProbe.engage(45))
    assert.are.equal("true", engaged.ok)

    local stopping = parse_status(main.autonomousProbe.stop())
    assert.are.equal("true", stopping.stopped)
    assert.are.equal("true", stopping.pending)
    assert.are.equal("false", stopping.cleaned)
    assert.are.equal("stopping", stopping.phase)
    assert.are.equal(originalStep, bus.runtime.hooks.onSimulationStep)
    bus:flush_tasks()
    local cleaned = parse_status(main.autonomousProbe.read())
    assert.are.equal("stopped", cleaned.phase)
    assert.are.equal("true", cleaned.cleaned)
    assert.are.equal("true", cleaned.ok)
    assert.are.equal("false", cleaned.pending)
    assert.are.equal("true", cleaned.residualClean)
    assert.are.equal("false", cleaned.residualSession)
    assert.are.equal("false", cleaned.residualShip)
    assert.are.equal("false", cleaned.residualLease)
    assert.are.equal("false", cleaned.residualRoute)
    assert.are.equal("0", cleaned.residualMessages)
    assert.are.equal("false", cleaned.residualBerth)
    assert.is_not_nil(session_registry.get_session(bus.runtime.registry, PLAYER_KEY))
    assert.are.equal(originalStep, bus.runtime.hooks.onSimulationStep)
    assert.are.equal(sentinel, main.commodityBridge.botPlatformProvider)
    assert.are.equal(0, providerCalls)

    local rerun = parse_status(chunk())
    assert.are_not.equal("stopped", rerun.phase)
    assert.are.equal("entering", rerun.botPhase)
    assert.are.equal("false", rerun.cleaned)
    bus:flush_tasks()
    bus:frame(1 / 30)
    local rerunRunning = parse_status(main.autonomousProbe.read())
    assert.are.equal("sailing", rerunRunning.botPhase)
    assert.are.equal("10", rerunRunning.firstSkill)
    assert.are.equal("departing", rerunRunning.decision)
    local rerunStopped = parse_status(main.autonomousProbe.stop())
    assert.are.equal("true", rerunStopped.stopped)
    bus:flush_tasks()
    local rerunCleaned = parse_status(main.autonomousProbe.read())
    assert.are.equal("true", rerunCleaned.cleaned)
    assert.are.equal("true", rerunCleaned.ok)
    assert.are.equal(originalStep, bus.runtime.hooks.onSimulationStep)
  end)

  it("隔离档主入口自动模式已拉起 auto_1 时探针直接接管，停用后不被自动拉起且可独立重跑", function()
    local bus = start_bus()
    bus:register_player()
    local mainRunner = bus:new_runner(nil, { autoAutonomous = true })
    local unhook = bus:hook_runner_after(mainRunner)
    bus:frame(1 / 30)
    bus:flush_tasks()
    bus:frame(1 / 30)
    assert.is_true(mainRunner.autoAutonomous)
    local running = mainRunner:get_autonomous_status("auto_1")
    assert.is_true(running.ok)
    assert.are.equal(10, running.firstSkill)
    assert.are.equal("departing", running.phase)

    local main = {
      runtime = bus.runtime,
      shipBody = bus.shipBody,
      profileBridge = bus.profileBridge,
      routeTracker = bus.routeTracker,
      botRunner = mainRunner,
    }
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
    local chunk = assert(loadfile("tools/e2e/m1_autonomous_probe.lua", "t", env))
    local originalStep = bus.runtime.hooks.onSimulationStep

    local injected = parse_status(chunk())
    assert.are.equal("active", injected.probe)
    assert.are.equal("sailing", injected.botPhase)
    assert.are.equal("10", injected.firstSkill)
    assert.are.equal("departing", injected.decision)
    assert.is_nil(mainRunner.error)
    assert.are.equal(mainRunner, main.botRunner)
    assert.are.equal(originalStep, bus.runtime.hooks.onSimulationStep)

    for _ = 1, 30 do
      bus:frame(1 / 30)
    end
    local advanced = parse_status(main.autonomousProbe.read())
    assert.are.equal("departing", advanced.decision)
    assert.is_true(tonumber(advanced.turns) > tonumber(injected.turns))
    local passive = parse_status(main.autonomousProbe.passive())
    assert.are.equal("true", passive.ok)
    local engaged = parse_status(main.autonomousProbe.engage(60))
    assert.are.equal("true", engaged.ok)

    local stopping = parse_status(main.autonomousProbe.stop())
    assert.are.equal("true", stopping.stopped)
    assert.is_false(mainRunner.autoAutonomous)
    assert.are.equal(originalStep, bus.runtime.hooks.onSimulationStep)
    bus:flush_tasks()
    local cleaned = parse_status(main.autonomousProbe.read())
    assert.are.equal("stopped", cleaned.phase)
    assert.are.equal("true", cleaned.cleaned)
    assert.are.equal("true", cleaned.residualClean)
    for _ = 1, 10 do
      bus:frame(1 / 30)
    end
    local held = mainRunner:get_bot_status("auto_1")
    assert.are.equal(local_bot.PHASES.DESTROYED, held.bot.phase)
    assert.is_true(held.residual.isClean)
    assert.is_nil(session_registry.get_session(bus.runtime.registry, "bot_auto_1"))

    local rerun = parse_status(chunk())
    assert.are_not.equal("stopped", rerun.phase)
    assert.are.equal("entering", rerun.botPhase)
    bus:flush_tasks()
    bus:frame(1 / 30)
    local rerunRunning = parse_status(main.autonomousProbe.read())
    assert.are.equal("sailing", rerunRunning.botPhase)
    assert.are.equal("10", rerunRunning.firstSkill)
    assert.are.equal("departing", rerunRunning.decision)
    local rerunStopped = parse_status(main.autonomousProbe.stop())
    assert.are.equal("true", rerunStopped.stopped)
    bus:flush_tasks()
    local rerunCleaned = parse_status(main.autonomousProbe.read())
    assert.are.equal("true", rerunCleaned.cleaned)
    assert.are.equal("true", rerunCleaned.ok)
    assert.are.equal(originalStep, bus.runtime.hooks.onSimulationStep)
    unhook()
  end)
end)
