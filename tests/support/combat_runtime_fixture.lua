-- 仅替代 EggyAPI 的信号、事件传输与时钟。两端均走地图自身的 runtime.start。
local fixture = {}

local function signal()
  local listeners = {}
  local event = { registrations = 0 }
  function event:Connect(listener)
    self.registrations = self.registrations + 1
    listeners[listener] = true
    return { Disconnect = function() listeners[listener] = nil end }
  end
  function event:emit(...)
    for listener in pairs(listeners) do listener(...) end
  end
  return event
end

function fixture.player(id)
  return {
    UserId = id, GetName = function() return id end,
    CharacterAdded = signal(), CharacterRemoving = signal(), LoseClient = signal(), OnRelay = signal(),
  }
end

function fixture.start(serverHooks, clientHooks, dropFirst)
  local player = fixture.player("alpha")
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
    RunService = { Heartbeat = signal(), PreSimulation = signal(), IsStudio = function() return true end },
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
        return "guid" .. serial
      end,
    },
    print = function() end,
  }, { __index = _G })
  local function load_map(path)
    return assert(loadfile(path, "t", env))()
  end
  local utils = load_map("server/host/host_utils.lua")
  env.require = function(name)
    if name == "server.host.host_utils" then return utils end
    return require(name)
  end
  function remote:FireServer(payload)
    bus.sent[#bus.sent + 1] = payload
    if dropFirst and #bus.sent == 1 then return end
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
  function bus:step(seconds)
    self.now = self.now + seconds
    services.RunService.Heartbeat:emit(seconds)
  end
  bus.remote, bus.players = remote, players
  bus.server = load_map("server/host/runtime.lua").start(serverHooks)
  bus.client = load_map("client/host/runtime.lua").start(clientHooks)
  return bus
end

return fixture
