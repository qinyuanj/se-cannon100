-- 从正常表现钩子和引擎的公开信号驱动控件，记录交给 runtime 的输入。
local ship = require("tests.support.ship_probe_fixture")
local vec = ship.vector

local signal = require("tests.support.ordered_signal")

local function probe_session(scene)
  local main = { runtime = scene.runtime, shipPresentation = scene.presentation }
  local logs = {}
  local env = setmetatable({
    require = function(name)
      if name == "client.main" then return main end
      return require(name)
    end,
    print = function(line) logs[#logs + 1] = line end,
  }, { __index = scene.env })
  return assert(loadfile("tools/e2e/m1_weapon_probe.lua", "t", env)), main, logs
end

return function(failOnce, coreEnabled, focusMode)
  local nodes, shots, controls = {}, {}, {}
  local screen = { Size = vec(1920, 1080) }
  function screen:FindFirstChild(name) return nodes[name] end
  local manager = {
    GetRootNode = function() return screen end,
    GetDeviceResolution = function() return screen.Size end,
  }
  local input = {
    stick = vec(0, 0), InputBegan = signal(), InputChanged = signal(), InputEnded = signal(),
    JoystickStart = signal(), JoystickMove = signal(), JoystickEnd = signal(),
  }
  if focusMode == "throws" then
    setmetatable(input, { __index = function(_, key)
      if key == "WindowFocusReleased" then error("未知输入事件 " .. key) end
    end })
  elseif focusMode ~= "missing" then
    input.WindowFocusReleased = signal()
  end
  function input:ConvertUIToScreenPosition(point) return vec(point.x / 2, (1080 - point.y) / 2) end
  function input:IsKeyDown(key) return self.heldKey == key end
  function input:IsMouseButtonPressed() return self.mouseDown == true end
  function input:GetLastInputType() return self.lastType end
  function input:GetJoystickMoveVector() return self.stick end
  function input:GetJoystickMoveLength() return self.stick.Magnitude end
  local camera = { CFrame = ship.cframe() }
  local hull = { pivot = ship.cframe(), GetPivot = function(self) return self.pivot end }
  local world = { FindFirstChild = function() return hull end }
  function world.CreateUnit(_world, _kind, props)
    if props.Name == failOnce then
      failOnce = nil
      return nil
    end
    nodes[props.Name] = props
    props.OnTouchBegan, props.OnTouchMoved, props.OnTouchEnded = signal(), signal(), signal()
    props.OnClicked, props.Destroying = signal(), signal()
    function props:GetWorldPosition() return self.Position end
    function props:HitTest(point)
      local origin = self.Position
      local left = origin.x - self.Size.x * self.Anchor.x
      local bottom = origin.y - self.Size.y * self.Anchor.y
      return point.x >= left and point.x <= left + self.Size.x and point.y >= bottom and point.y <= bottom + self.Size.y
    end
    function props:RemoveFromParent() self.Parent = nil end
    function props:Destroy()
      self.Destroying:Fire()
      self.Parent = nil
      nodes[self.Name] = nil
    end
    return props
  end
  local services = {
    RunService = {
      IsStudio = function() return true end, IsClient = function() return true end, Heartbeat = signal(),
    },
    World = world,
    CameraService = { LiveCamera = camera },
    UserInputService = input,
    Players = { LocalPlayer = { PlayerGui = { EuiManager = manager } } },
  }
  local coreWrites = {}
  if coreEnabled then
    services.StarterGui = {
      GetCoreGuiEnabled = function(_, kind) return coreEnabled[kind] end,
      SetCoreGuiEnabled = function(_, kind, enabled)
        coreWrites[#coreWrites + 1] = { kind, enabled }
        coreEnabled[kind] = enabled
      end,
    }
  end
  local env = setmetatable({
    game = { GetService = function(_, name) return services[name] end, CreateUnit = world.CreateUnit },
    Vector2 = { New = vec }, Vector3 = { New = vec }, CFrame = { New = ship.cframe },
    Color = { New = function(...) return { ... } end },
    Enums = {
      CoreGuiType = { All = 0, Joystick = 1, JumpButton = 2, RollButton = 3, RushButton = 4,
        LiftButton = 5, BattleButton = 6 },
      EUITextHorizontalAlignment = { Left = 0, Center = 1 }, EUITextVerticalAlignment = { Center = 1 },
      KeyCode = { Escape = 27, W = 87, A = 65, S = 83, D = 68, Up = 38, Down = 40, Left = 37, Right = 39 },
      UserInputState = { Cancel = 3 }, UserInputType = { None = 0, MouseButton1 = 1, Keyboard = 6, Touch = 7 },
    },
  }, { __index = _G })
  function env.require(name)
    if name:match("^client%.host%.") then
      return assert(loadfile(name:gsub("%.", "/") .. ".lua", "t", env))()
    end
    return require(name)
  end
  local presentation = env.require("client.host.ship_presentation")
  local instance = presentation.create({ appearanceAdapter = presentation.create_simplified_hull_adapter() })
  local runtime = {
    banner = { runId = "cli-1" },
    send_weapon_intent = function(_, intent)
      shots[#shots + 1] = intent
      return { operationId = "cli:op:" .. #shots }
    end,
    send_control_input = function(_, message) controls[#controls + 1] = message end,
    elapsedSeconds = 0,
  }
  local shop_panel = env.require("client.host.shop_panel")
  local hooks = shop_panel.compose_runtime_hooks(shop_panel.create(), instance.hooks)
  runtime.hooks = hooks
  local scene = {
    probe = probe_session,
    env = env, hull = hull, run = services.RunService, coreWrites = coreWrites,
    nodes = nodes, input = input, camera = camera, presentation = instance,
    runtime = runtime, hooks = hooks, shots = shots, controls = controls,
  }
  function scene:tick(seconds)
    runtime.elapsedSeconds = runtime.elapsedSeconds + seconds
    hooks.onHeartbeat(runtime, seconds, runtime.elapsedSeconds)
    services.RunService.Heartbeat:Fire(seconds)
  end
  function scene:bind(voyageId)
    local snapshot = { entryId = "entry", voyageId = voyageId, controllable = true, connectionEpoch = 1 }
    hooks.onSnapshotApplied(runtime, snapshot)
    hooks.onBindPresentation(runtime, snapshot, {})
    self:tick(0.03)
  end
  scene:bind("first")
  return scene
end
