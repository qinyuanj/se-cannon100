local constants = require("common.core.constants")
local registry = require("server.rules.session_registry")
local progression = require("server.host.progression")
local default_scene = require("common.domain.scene_config").get_scene()
local fixture = require("tests.support.combat_runtime_fixture")
local backend = require("tests.support.datastore_fixture")

local scopeSeq = 0

local function start_two(seedProfile, previous, now, options)
  local opts = options or {}
  local scene = opts.scene or default_scene
  scopeSeq = scopeSeq + 1
  local dataStoreName = "se_cannon100_m1_kill_it"
  local testScope = previous and previous.bridge.isolation.testScope or "m1_kill_it_scope_" .. scopeSeq
  local backendFixture = previous and previous.backendFixture or backend.new()
  local run = "kill" .. scopeSeq .. "-"
  local bus
  local tasks = {}
  local guidSeq = 0
  local services = {
    World = { GetServerTime = function() return bus.now end },
    Task = {
      Spawn = function(_, fn) tasks[#tasks + 1] = fn end,
      Wait = function(_, seconds) bus.now = bus.now + seconds end,
    },
    RunService = { IsStudio = function() return true end },
  }
  local env = setmetatable({
    game = {
      GetService = function(_, name) return services[name] end,
      BindToClose = function(_, callback) bus.shutdown = callback end,
      GenerateGUID = function()
        guidSeq = guidSeq + 1
        return run .. guidSeq
      end,
    },
    print = function() end,
  }, { __index = _G })
  local boot_context = assert(loadfile("server/host/boot_context.lua", "t", env))()
  env.require = function(name)
    if name == "server.host.boot_context" then return boot_context end
    return require(name)
  end
  local datastore_bridge = assert(loadfile("server/host/datastore_bridge.lua", "t", env))()
  local bridge = datastore_bridge.new({
    storage = backendFixture:open_handle(dataStoreName, testScope, run),
    mapId = "m1_kill_it_map",
    environment = "studio_test",
    dataStoreName = dataStoreName,
    testScope = testScope,
    testAccountAlias = "kill_it_alpha",
    leaseTtlSeconds = opts.leaseTtlSeconds or 300,
    shutdownWaitTimeoutSeconds = opts.shutdownWaitTimeoutSeconds,
    -- 默认夹具只验证指数退避与租约语义；固定窗对齐由显式传入 throttleWindowSeconds 的用例覆盖。
    throttleWindowSeconds = opts.throttleWindowSeconds or 0,
  })
  local service = progression.new(bridge)
  local hooks = {
    combat = { scene = scene, sweep = function() end },
    progression = service,
    requiresRecovery = function() return true end,
  }
  hooks.onControlInput = opts.onControlInput
  if opts.configureHooks then opts.configureHooks(bridge, hooks) end
  if previous then hooks = datastore_bridge.create_runtime_hooks(bridge, hooks) end
  local playerId = opts.playerId or "alpha"
  bus = fixture.start(hooks, {}, nil, run, playerId)
  bus.now = now or bus.now

  function bus:session(accountKey)
    return registry.get_session(self.server.registry, accountKey or playerId)
  end

  function bus:profile(accountKey)
    local lease = bridge.store:get_active_lease(accountKey or playerId)
    return lease and lease.profile or nil
  end

  function bus:drain()
    for _ = 1, 30 do
      if #tasks == 0 then
        self:step(0)
        if #tasks == 0 then return end
      else
        local batch = {}
        while #tasks > 0 do batch[#batch + 1] = table.remove(tasks, 1) end
        for _, fn in ipairs(batch) do fn() end
      end
    end
  end

  function bus:drain_until(predicate, maxSteps)
    for _ = 1, maxSteps or 400 do
      if predicate() then return true end
      if #tasks == 0 then
        self:step(0)
        if #tasks == 0 then break end
      else
        local fn = table.remove(tasks, 1)
        fn()
      end
    end
    return predicate()
  end

  function bus:close()
    bridge:bind_to_close(self.server)
    bridge.taskService.Wait = function(_, seconds)
      self.now = self.now + seconds
      if tasks[1] then table.remove(tasks, 1)() end
    end
    self.shutdown("test")
  end

  function bus:drop_pending_tasks()
    while #tasks > 0 do table.remove(tasks, 1) end
  end

  bus.bridge, bus.service, bus.backendFixture = bridge, service, backendFixture
  if previous then
    bus:drain()
    return bus
  end

  local function recover(accountKey, entryId, actorKind)
    local acc = bridge.store:acquire_entry({
      accountKey = accountKey, entryId = entryId, actorKind = actorKind,
      ownerId = "owner_" .. accountKey, testAccountAlias = accountKey,
    }, bus.now)
    assert(acc.ok, tostring(acc.reason))
    acc = bridge.store:apply_account_mutation({
      accountKey = accountKey, entryId = entryId,
      mutator = function(draft)
        draft.growth = { level = 1, xpQuarters = 0, skills = { 10 }, choices = {} }
        draft.wallet.beriBalance = accountKey == playerId and 200 or 0
        if seedProfile then seedProfile(draft) end
        return true
      end,
    }, bus.now)
    assert(acc.ok, tostring(acc.reason))
    local recovered = bus.server:complete_recovery(accountKey, acc.sessionProfileData)
    assert(recovered)
  end

  recover(playerId, bus:session().entryId, constants.ACTOR_KINDS.PLAYER)
  bus.server:register_bot({ accountKey = "bravo", requiresRecovery = true })
  recover("bravo", bus:session("bravo").entryId, constants.ACTOR_KINDS.LOCAL_BOT)
  bus:drain()

  local composed = datastore_bridge.create_runtime_hooks(bridge, hooks)
  if opts.composeHooks then
    bus.server.hooks.allowsSessionActions = composed.allowsSessionActions
  end
  bus.saveOnCleanup = datastore_bridge.create_runtime_hooks(bridge).onSessionCleanup
  return bus
end

return start_two
