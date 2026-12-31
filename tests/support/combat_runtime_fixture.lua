-- 仅替代 EggyAPI 的信号、事件传输与时钟。两端均走地图自身的 runtime.start。
local fixture = {}

local signal = require("tests.support.ordered_signal")

function fixture.probe(bus, side, phase)
  local env = setmetatable({
    game = { GetService = function() return { IsStudio = function() return true end } end },
    require = function(name)
      if name == side .. ".main" then return { runtime = bus[side] } end
      return require(name)
    end,
    print = function() end,
  }, { __index = _G })
  local file = assert(io.open("tools/e2e/m1_sync_probe.lua", "rb"))
  local source = file:read("a")
  file:close()
  source = source:gsub("__SIDE__", side):gsub("__PHASE__", phase):gsub("__RUN_ID__", "probe27")
  return assert(load(source, "probe", "t", env))()
end

function fixture.player(id)
  return {
    UserId = id, GetName = function() return id end,
    CharacterAdded = signal(), CharacterRemoving = signal(), LoseClient = signal(), OnRelay = signal(),
  }
end

function fixture.start(serverHooks, clientHooks, dropFirst, runPrefix, playerId)
  local player = fixture.player(playerId or "alpha")
  local bus = { player = player, now = 5, sent = {}, received = {} }
  local remote = { OnServerEvent = signal(), OnClientEvent = signal() }
  local players = { LocalPlayer = player, PlayerAdded = signal(), PlayerRemoving = signal() }
  function players:GetPlayers() return { self.LocalPlayer } end
  function players:GetPlayerByUserId(id)
    if self.LocalPlayer.UserId == id then return self.LocalPlayer end
  end
  local function spawn()
    return { Capacity = 3, IsA = function(_, name) return name == "SpawnLocationUnit" end }
  end
  local services = {
    Players = players,
    RunService = { Heartbeat = signal(), PreSimulation = signal(), PostSimulation = signal(),
      IsStudio = function() return true end },
    World = {
      GetServerTime = function() return bus.now end,
      GetDescendants = function() return { spawn() } end,
    },
    ReplicatedStorage = { FindFirstChild = function(_, name)
      if name == "se_cannon100_m0_sync" then return remote end
    end },
  }
  local serial = 0
  local env = setmetatable({
    game = {
      GetService = function(_, name) return services[name] end,
      IsLoaded = function() return true end,
      GenerateGUID = function()
        serial = serial + 1
        return (runPrefix or "") .. "guid" .. serial
      end,
    },
    print = function() end,
  }, { __index = _G })
  local function load_map(path)
    return assert(loadfile(path, "t", env))()
  end
  local utils = load_map("server/host/host_utils.lua")
  local boot_context = load_map("server/host/boot_context.lua")
  env.require = function(name)
    if name == "server.host.host_utils" then return utils end
    if name == "server.host.boot_context" then return boot_context end
    return require(name)
  end
  function remote:FireServer(payload)
    bus.sent[#bus.sent + 1] = payload
    if dropFirst and #bus.sent == 1 then return end
    if bus.dropAreas and payload.type == "area_request" then return end
    self.OnServerEvent:emit(players.LocalPlayer, payload)
  end
  function remote:FireClient(recipient, payload)
    if recipient == players.LocalPlayer then
      bus.received[#bus.received + 1] = payload
      if bus.drop == payload.type then
        bus.drop = nil
        return
      end
      self.OnClientEvent:emit(payload)
    end
  end
  function bus:post(seconds)
    self.now = self.now + seconds
    services.RunService.PostSimulation:emit(seconds)
  end
  function bus:step(seconds)
    self:post(seconds)
    services.RunService.Heartbeat:emit(seconds)
  end
  bus.run = services.RunService
  bus.remote, bus.players = remote, players
  local effectiveServerHooks = {}
  for key, value in pairs(serverHooks or {}) do
    effectiveServerHooks[key] = value
  end
  if effectiveServerHooks.getConfigValue == nil then
    effectiveServerHooks.getConfigValue = function(key, fallback)
      if key == "ai_fill_enabled" then return false end
      return fallback
    end
  end
  if effectiveServerHooks.testGates == nil and effectiveServerHooks.storageScope == nil then
    effectiveServerHooks.testGateMode = effectiveServerHooks.testGateMode or "test"
    effectiveServerHooks.storageScope = {
      mode = "test",
      production = false,
      environment = "studio_test",
      testScope = "m0_test",
    }
  end
  bus.server = load_map("server/host/runtime.lua").start(effectiveServerHooks)
  bus.client = load_map("client/host/runtime.lua").start(clientHooks)
  return bus
end

return fixture
