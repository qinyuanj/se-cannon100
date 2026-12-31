local constants = require("common.core.constants")
local route_config = require("common.domain.route_config")
local scene_config = require("common.domain.scene_config")
local session_registry = require("server.rules.session_registry")
local ship_control = require("server.rules.ship_control")
local signal = require("tests.support.ordered_signal")

local scene = scene_config.get_scene()
local mark = route_config.get_approach()[6]
local secondBerth = scene.harbor.berths[2]
local PLAYER_KEY = "1001"
local PLAYER_NAME = "M1剧本机器人"

local function load_map_modules(gameObject)
  local env = setmetatable({
    game = gameObject,
    print = function() end,
  }, { __index = _G })
  local utils = assert(loadfile("server/host/host_utils.lua", "t", env))()
  local boot_context = assert(loadfile("server/host/boot_context.lua", "t", env))()
  env.require = function(name)
    if name == "server.host.host_utils" then
      return utils
    end
    if name == "server.host.boot_context" then
      return boot_context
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
    IsStudio = function() return opts.studio ~= false end,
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
    ProfileService = opts.profileService,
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

  local profileBridge = modules.datastore_bridge.new({
    testScope = opts.scope,
    -- 旧用例以纯指数退避为基线；固定窗语义由显式设置 throttleWindowSeconds 的用例覆盖。
    throttleWindowSeconds = opts.throttleWindowSeconds or 0,
  })
  local routeTracker = modules.route_tracker.new({ profileBridge = profileBridge })
  local activeScene = type(opts.scene) == "table" and opts.scene or scene
  local controller = ship_control.new({ seaBounds = activeScene.sea })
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
    scene = activeScene,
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
  composed.getConfigValue = opts.getConfigValue or function(key, fallback)
    if key == "ai_fill_enabled" then return false end
    return fallback
  end
  local isStudio = opts.studio ~= false
  composed.testGateMode = "test"
  composed.storageScope = {
    mode = "test",
    production = false,
    environment = isStudio and "studio_test" or "server_test",
    testScope = "m0_test",
  }
  local runtime = modules.runtime.start(composed)
  bus.runtime = runtime

  function bus:flush_tasks()
    local processed = 0
    while #self.tasks > 0 do
      local fn = table.remove(self.tasks, 1)
      fn()
      processed = processed + 1
      assert(processed < 10000, "机器人夹具的任务队列未收敛")
    end
  end
  function bus:frame(dt)
    self.now = self.now + dt
    self.run.PreSimulation:emit(dt)
    self.run.PostSimulation:emit(dt)
    self.run.Heartbeat:emit(dt)
    self:flush_tasks()
  end
  function bus:register_player(position)
    local registered = session_registry.register_player(runtime.registry, {
      accountKey = PLAYER_KEY,
      displayName = PLAYER_NAME,
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "test:player",
      requiresRecovery = false,
    }, self.now)
    assert(registered.action == "spawned", "测试玩家未成功入场")
    if position then
      runtime:update_ship_pose(PLAYER_KEY, position, 0)
      registered.session = session_registry.get_session(runtime.registry, PLAYER_KEY)
    end
    assert(composed.onSessionSpawned(runtime, registered.session, nil) ~= false, "测试玩家入场回调失败")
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

return {
  start_bus = start_bus,
  playerKey = PLAYER_KEY,
  playerName = PLAYER_NAME,
  scene = scene,
  mark = mark,
}
