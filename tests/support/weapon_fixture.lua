-- 从正常表现钩子和引擎的公开信号驱动控件，记录交给 runtime 的输入。
local ship = require("tests.support.ship_probe_fixture")
local vec = ship.vector

local function signal()
  local callbacks = {}
  return {
    Connect = function(_, callback)
      callbacks[callback] = true
      return { Disconnect = function() callbacks[callback] = nil end }
    end,
    Fire = function(_, ...)
      for callback in pairs(callbacks) do callback(...) end
    end,
  }
end

return function(failOnce)
  local nodes, shots, controls = {}, {}, {}
  local screen = { Size = vec(1920, 1080) }
  local manager = {
    GetRootNode = function() return screen end,
    GetDeviceResolution = function() return screen.Size end,
  }
  local input = {
    stick = vec(0, 0), InputBegan = signal(), InputChanged = signal(), InputEnded = signal(),
  }
  function input:IsMouseButtonPressed() return self.mouseDown == true end
  function input:GetJoystickMoveVector() return self.stick end
  function input:GetJoystickMoveLength() return self.stick.Magnitude end
  local camera = { CFrame = ship.cframe() }
  local hull = { GetPivot = function() return ship.cframe() end }
  local world = { FindFirstChild = function() return hull end }
  function world.CreateUnit(_world, _kind, props)
    if props.Name == failOnce then
      failOnce = nil
      return nil
    end
    nodes[props.Name] = props
    props.OnTouchBegan, props.OnTouchMoved, props.OnTouchEnded = signal(), signal(), signal()
    props.OnClicked, props.Destroying = signal(), signal()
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
    World = world,
    CameraService = { LiveCamera = camera },
    UserInputService = input,
    Players = { LocalPlayer = { PlayerGui = { EuiManager = manager } } },
  }
  local env = setmetatable({
    game = { GetService = function(_, name) return services[name] end, CreateUnit = world.CreateUnit },
    Vector2 = { New = vec }, Vector3 = { New = vec }, CFrame = { New = ship.cframe },
    Color = { New = function(...) return { ... } end },
    Enums = {
      EUITextHorizontalAlignment = { Left = 0, Center = 1 }, EUITextVerticalAlignment = { Center = 1 },
      KeyCode = { Escape = 27 }, UserInputState = { Cancel = 3 }, UserInputType = { MouseButton1 = 1 },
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
    nodes = nodes, input = input, camera = camera, presentation = instance,
    runtime = runtime, hooks = hooks, shots = shots, controls = controls,
  }
  function scene:tick(seconds)
    runtime.elapsedSeconds = runtime.elapsedSeconds + seconds
    hooks.onHeartbeat(runtime, seconds, runtime.elapsedSeconds)
  end
  function scene:bind(voyageId)
    local snapshot = { entryId = "entry", voyageId = voyageId, controllable = true }
    hooks.onSnapshotApplied(runtime, snapshot)
    hooks.onBindPresentation(runtime, snapshot, {})
    self:tick(0.03)
  end
  scene:bind("first")
  return scene
end
