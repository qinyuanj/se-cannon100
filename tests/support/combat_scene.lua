local signal = require("tests.support.ordered_signal")
local ship_fixture = require("tests.support.ship_probe_fixture")
local constants = require("common.core.constants")
local vec = ship_fixture.vector
local clone_tree
local screen_position

screen_position = function(node)
  if not node.Parent or not node.Parent.Kind or not node.Parent.Kind:match("^EUI") then
    return node.Position
  end
  local parent = node.Parent
  local parentPos = screen_position(parent)
  local parentAnchor = parent.Anchor or vec(0, 0)
  return vec(
    parentPos.x - parent.Size.x * parentAnchor.x + node.Position.x,
    parentPos.y - parent.Size.y * parentAnchor.y + node.Position.y
  )
end

local function make_node(kind, props)
  local node = {}
  for key, value in pairs(props or {}) do
    node[key] = value
  end
  node.Kind = kind
  node._children = {}
  node._destroyed = false
  node.OnTouchBegan = signal()
  node.OnTouchMoved = signal()
  node.OnTouchEnded = signal()
  node.OnClicked = signal()
  node.AncestryChanged = signal()
  node.Destroying = signal()
  if kind:match("^EUI") and not node.Anchor then
    node.Anchor = vec(0.5, 0.5)
  end
  node.Position = node.Position or (kind == "EUISceneNode" and vec(0, 0, 0) or vec(0, 0, 0))

  local methods = {}
  function methods.GetChildren(target)
    local list = {}
    for _, child in ipairs(target._children) do
      if not child._destroyed then list[#list + 1] = child end
    end
    return list
  end
  function methods.GetDescendants(target)
    local list = {}
    local function visit(parent)
      for _, child in ipairs(parent:GetChildren()) do
        list[#list + 1] = child
        visit(child)
      end
    end
    visit(target)
    return list
  end
  function methods.FindFirstChildWhichIsA(target, name)
    for _, child in ipairs(target:GetChildren()) do
      if child:IsA(name) then return child end
    end
  end
  function methods.FindFirstChild(target, name, recursive)
    for _, child in ipairs(target._children) do
      if not child._destroyed and child.Name == name then return child end
    end
    if recursive then
      for _, child in ipairs(target._children) do
        if not child._destroyed then
          local found = child:FindFirstChild(name, true)
          if found then return found end
        end
      end
    end
    return nil
  end
  function methods.RemoveFromParent(target)
    target.Parent = nil
  end
  function methods.HitTest(target, point)
    if target._destroyed or target.Visible == false then return false end
    local anchor = target.Anchor or vec(0.5, 0.5)
    local pos = screen_position(target)
    local left = pos.x - target.Size.x * anchor.x
    local bottom = pos.y - target.Size.y * anchor.y
    return point.x >= left and point.x <= left + target.Size.x
      and point.y >= bottom and point.y <= bottom + target.Size.y
  end
  function methods.IsA(target, className)
    if target.Kind == className or className == "Unit" then return true end
    if className == "BasePart" and (target.Kind == "WorldUnit" or target.Kind == "RenderUnit") then
      return true
    end
    return false
  end
  function methods.GetPivot(target)
    if target._pivot then return target._pivot end
    if target.WorldPivot then return target.WorldPivot end
    local p = target.Position or vec(0, 0, 0)
    return ship_fixture.cframe(p.x, p.y, p.z, math.rad(target.HeadingDeg or 0))
  end
  function methods.PivotTo(target, cf)
    if target.Kind == "ModelUnit" then
      local old = target:GetPivot()
      for _, child in ipairs(target:GetChildren()) do
        child:PivotTo(cf * old:ToObjectSpace(child:GetPivot()))
      end
    end
    target._pivot = cf
    target.Position = cf.Position
  end
  function methods.ScaleTo(target, factor)
    target.ScaleFactor = (target.ScaleFactor or 1) * factor
  end
  function methods.Clone(target)
    return clone_tree(target)
  end
  function methods.Restart(target)
    assert(target.Kind == "EffectUnit" and not target._destroyed)
    target.restarts = (target.restarts or 0) + 1
  end
  function methods.Destroy(target)
    if target._destroyed then return end
    target.Parent = nil
    target.AncestryChanged:Fire(target, nil)
    target.Destroying:Fire()
    local children = target:GetChildren()
    for _, child in ipairs(children) do child:Destroy() end
    target.Visible = false
    target._destroyed = true
  end

  setmetatable(node, {
    __index = methods,
    __newindex = function(target, key, value)
      if target.Kind == "ModelUnit" and key == "ModelVisible" then error("容器没有 ModelVisible") end
      if key == "Parent" then
        local old = methods.Parent
        if old and old._children then
          for index, child in ipairs(old._children) do
            if child == target then table.remove(old._children, index) break end
          end
        end
        methods.Parent = value
        if value and value._children then
          value._children[#value._children + 1] = target
        end
      else
        rawset(target, key, value)
      end
    end,
  })
  if props and props.Parent then
    local parent = props.Parent
    node.Parent = nil
    node.Parent = parent
  end
  return node
end

clone_tree = function(template)
  local props = {}
  for key, value in pairs(template) do
    if key ~= "Parent" and key ~= "_children" and key ~= "_parent" and type(value) ~= "function"
      and not key:match("^On") and key ~= "Destroying" and key ~= "AncestryChanged" then
      props[key] = value
    end
  end
  local copy = make_node(template.Kind, props)
  for _, child in ipairs(template._children) do
    local childCopy = clone_tree(child)
    childCopy.Parent = copy
  end
  return copy
end

local function create(width, height)
  local state = {
    serverNow = 100,
    groundHeight = nil,
    sceneNodes = {},
    sounds = {},
    loads = {},
    shipActions = {},
    shots = {},
    controls = {},
    coreEnabled = { true, true, true, true, true },
  }
  local world = make_node("World", { Name = "World" })
  function world:GetServerTime() return state.serverNow end
  function world:CreateUnit(kind, props)
    local node = make_node(kind, props)
    if node.Parent == nil and not kind:match("^EUI") then node.Parent = world end
    return node
  end
  local worldRoot = world

  local screen = make_node("EUILayout", { Name = "EuiRoot", Size = vec(width or 1920, height or 1080), Anchor = vec(0, 0), Position = vec(0, 0), Visible = true })
  local manager = {
    GetRootNode = function() return screen end,
    GetDeviceResolution = function() return screen.Size end,
  }
  local sceneGui
  sceneGui = {
    EuiManager = {
      CreateSceneNodeAtPosition = function(_, position, info)
        return sceneGui:CreateSceneNodeAtPosition(position, info)
      end,
    },
    CreateSceneNodeAtPosition = function(_, position, info)
      local node = make_node("EUISceneNode", {
        Name = (info and info.Name) or "SceneNode", Position = position, Size = vec(100, 30), Visible = true,
      })
      state.sceneNodes[#state.sceneNodes + 1] = node
      return node
    end,
  }
  local assetService = {
    LoadUnitAssetByData = function(_, uri, overrides)
      state.loads[#state.loads + 1] = uri
      local root = make_node("ModelUnit", { Name = "prefab_root", SourceUri = uri, Position = vec(0, 0, 0) })
      local meshId = uri:find("668de777", 1, true) and "official://mesh/400799" or "official://mesh/90001"
      local child = make_node("WorldUnit", {
        Name = "弹体网格", Parent = root, Position = overrides.Position, RenderMeshId = meshId, ModelVisible = true,
      })
      return { root, child }
    end,
  }
  local soundService = {
    PlayLocalSound = function(_, uri, volume, rate)
      state.sounds[#state.sounds + 1] = { uri = uri, volume = volume, rate = rate }
    end,
  }
  local physics = {
    Raycast = function(_, origin)
      if not state.groundHeight then return nil end
      return { Position = vec(origin.x, state.groundHeight, origin.z) }
    end,
  }
  local input = {
    stick = vec(0, 0), InputBegan = signal(), InputChanged = signal(), InputEnded = signal(),
    JoystickStart = signal(), JoystickMove = signal(), JoystickEnd = signal(), WindowFocusReleased = signal(),
    IsKeyDown = function() return false end,
    IsMouseButtonPressed = function() return false end,
    GetLastInputType = function() return nil end,
    GetJoystickMoveVector = function(target) return target.stick end,
    GetJoystickMoveLength = function(target) return target.stick.Magnitude end,
    ConvertUIToScreenPosition = function(_, point) return vec(point.x / 2, (1080 - point.y) / 2) end,
  }
  local services = {
    RunService = { IsStudio = function() return true end, IsClient = function() return true end, Heartbeat = signal() },
    World = world, CameraService = { LiveCamera = { CFrame = ship_fixture.cframe(0, 20, 30, 0) } },
    UserInputService = input, Players = { LocalPlayer = { PlayerGui = { EuiManager = manager } } },
    SceneGui = sceneGui, AssetService = assetService, SoundService = soundService, PhysicsService = physics,
    StarterGui = {
      GetCoreGuiEnabled = function(_, kind) return state.coreEnabled[kind] ~= false end,
      SetCoreGuiEnabled = function(_, kind, enabled) state.coreEnabled[kind] = enabled end,
    },
  }
  local env
  env = setmetatable({
    game = { GetService = function(_, name) return services[name] end, CreateUnit = world.CreateUnit },
    Vector2 = { New = vec }, Vector3 = { New = vec },
    CFrame = {
      New = ship_fixture.cframe,
      FromEulerAnglesYXZ = function(_, yaw) return ship_fixture.cframe(0, 0, 0, yaw) end,
      LookAlong = function(pos, dir) return ship_fixture.cframe(pos.x, pos.y, pos.z, math.atan(dir.x, dir.z)) end,
    },
    Quaternion = { FromEulerAngles = function(x, y, z) return { x = x, y = y, z = z } end },
    RaycastParams = { New = function() return {} end },
    Color = { New = function(...) return { ... } end },
    Enums = {
      CoreGuiType = { All = 0, Joystick = 1, JumpButton = 2, RollButton = 3, RushButton = 4, LiftButton = 5 },
      EUITextHorizontalAlignment = { Left = 0, Center = 1 }, EUITextVerticalAlignment = { Center = 1 },
      KeyCode = { Escape = 27, W = 87, A = 65, S = 83, D = 68 }, CameraMode = { FOLLOW = 1 },
      UserInputState = { Cancel = 3 }, UserInputType = { None = 0, MouseButton1 = 1, Keyboard = 6, Touch = 7 },
      RaycastFilterType = { Include = 1, Exclude = 2 }, EUIProgressDirection = { Normal = 0 },
      EUIScrollDirection = { Vertical = 1 },
      EUIArrangeMode = { SingleLine = 1 }, EUIOverflowPolicy = { AutoScroll = 3 },
    },
  }, { __index = _G })
  env._G = env
  env.require = function(name)
    if name:match("^client%.host%.") then
      return assert(loadfile(name:gsub("%.", "/") .. ".lua", "t", env))()
    end
    return require(name)
  end

  local hull = make_node("WorldUnit", {
    Name = constants.SHIP_UNIT_NAME_PREFIX .. "v1", Position = vec(50, 0, 50), ModelVisible = true,
  })
  hull.Parent = worldRoot
  local island = make_node("WorldUnit", { Name = "海岛2", Position = vec(150, 0, 150) })
  island.Parent = worldRoot

  return {
    env = env, world = world, screen = screen, state = state, input = input,
    hull = hull, island = island, sceneGui = sceneGui, services = services,
  }
end

local function start(width, height)
  local scene = create(width, height)
  local env, services = scene.env, scene.services
  local require_module = env.require
  env.require = function(name)
    if name == "common.protocol.sea_protocol" then
      local available, protocol = pcall(require, name)
      if available then return protocol end
      -- #77 合入前只模拟已约定的外部收发边界。
      return {
        build_stats_request = function(snapshot, requestId, mode, tabId)
          return {
            type = "stats_request", entryId = snapshot.entryId, connectionEpoch = snapshot.connectionEpoch,
            requestId = requestId, mode = mode, tabId = tabId,
          }
        end,
        build_activity_request = function(snapshot, requestId, action)
          return {
            type = "activity_request", entryId = snapshot.entryId, connectionEpoch = snapshot.connectionEpoch,
            requestId = requestId, action = action,
          }
        end,
        valid_message = function(msg, snapshot)
          return msg.entryId == snapshot.entryId and msg.connectionEpoch == snapshot.connectionEpoch
            and msg.protocolVersion == constants.PROTOCOL_VERSION and msg.buildTag == constants.BUILD_TAG
        end,
      }
    end
    return require_module(name)
  end
  local player = services.Players.LocalPlayer
  player.CharacterAdded, player.CharacterRemoving = signal(), signal()
  player.Character = {}
  env.game.GenerateGUID = function() return "test" end
  env.game.IsLoaded = function() return true end
  env.print = function() end
  scene.messages = {}
  scene.remote = {
    OnClientEvent = signal(),
    FireServer = function(_, message) table.insert(scene.messages, message) end,
  }
  services.ReplicatedStorage = { FindFirstChild = function() return scene.remote end }
  scene.main = assert(loadfile("client/main.lua", "t", env))()
  local runtime = scene.main.runtime
  scene.runtime = runtime
  scene.snapshot = {
    entryId = "entry", voyageId = "v1", connectionEpoch = 1, controllable = true, recoveryStatus = "ready",
    shipPosition = { x = 50, y = 0, z = 50 }, shipHeadingDeg = 0,
    combat = { hp = 500, maxHp = 500, ammoId = 1, ownedAmmo = { 1 }, cooldowns = {}, hullTier = 1 },
  }
  function scene:apply()
    runtime.syncState.currentSnapshot = self.snapshot
    runtime.syncState.hasAuthorizedShip = self.snapshot.recoveryStatus == constants.RECOVERY_STATUS.READY
    runtime.hooks.onSnapshotApplied(runtime, self.snapshot)
  end
  function scene:tick(seconds)
    self.state.serverNow = self.state.serverNow + seconds
    services.RunService.Heartbeat:Fire(seconds)
  end
  scene:apply()
  runtime.hooks.onBindPresentation(runtime, scene.snapshot, player.Character)
  scene:tick(0)
  return scene
end

return { create = create, start = start, make_node = make_node, screen_position = screen_position }
