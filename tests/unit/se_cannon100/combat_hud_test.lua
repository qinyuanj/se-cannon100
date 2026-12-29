local signal = require("tests.support.ordered_signal")
local ship_fixture = require("tests.support.ship_probe_fixture")
local constants = require("common.core.constants")
local ballistics = require("common.domain.ballistics")
local ship_stats = require("common.domain.ship_stats")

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

local function rects_overlap(a, b)
  local function bounds(node)
    local anchor = node.Anchor or vec(0.5, 0.5)
    local pos = screen_position(node)
    local left = pos.x - node.Size.x * anchor.x
    local bottom = pos.y - node.Size.y * anchor.y
    return left, bottom, left + node.Size.x, bottom + node.Size.y
  end
  local l1, b1, r1, t1 = bounds(a)
  local l2, b2, r2, t2 = bounds(b)
  return l1 < r2 and r1 > l2 and b1 < t2 and t1 > b2
end

local function make_scene()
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

  local screen = make_node("EUILayout", { Name = "EuiRoot", Size = vec(1920, 1080), Anchor = vec(0, 0), Position = vec(0, 0), Visible = true })
  local manager = {
    GetRootNode = function() return screen end,
    GetDeviceResolution = function() return vec(1920, 1080) end,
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
      local root = make_node("ModelUnit", { Name = "prefab_root", Position = vec(0, 0, 0) })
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

  local presentation = env.require("client.host.ship_presentation")
  local shipPresentation = presentation.create({ appearanceAdapter = presentation.create_simplified_hull_adapter() })
  local shop_panel = env.require("client.host.shop_panel")
  local combat_hud = env.require("client.host.combat_hud")
  local shopPanel = shop_panel.create()
  local combatHud = combat_hud.new({
    world = world, sceneGui = sceneGui, shipPresentation = shipPresentation,
  })

  local snapshot = {
    entryId = "entry", voyageId = "v1", connectionEpoch = 1, controllable = true,
    shipPosition = { x = 50, y = 0, z = 50 }, shipHeadingDeg = 0,
    combat = { hp = 500, maxHp = 500, ammoId = 1, ownedAmmo = { 1 }, cooldowns = {}, sprintUntil = 0 },
  }
  local runtime = {
    banner = { runId = "test-run" }, elapsedSeconds = 0,
    syncState = { currentSnapshot = snapshot, characterId = "char-1" },
    send_weapon_intent = function(_, intent)
      state.shots[#state.shots + 1] = intent
      return { operationId = "op:" .. tostring(#state.shots) }
    end,
    send_control_input = function(_, message) state.controls[#state.controls + 1] = message end,
    send_ship_action = function(_, action)
      state.shipActions[#state.shipActions + 1] = action
      return { operationId = "ship-op:" .. tostring(#state.shipActions) }
    end,
  }
  local hooks = shop_panel.compose_runtime_hooks(
    shopPanel, combat_hud.compose_runtime_hooks(combatHud, shipPresentation.hooks)
  )
  runtime.hooks = hooks

  local character = {}
  local function tick(seconds)
    state.serverNow = state.serverNow + (seconds or 0)
    runtime.elapsedSeconds = runtime.elapsedSeconds + (seconds or 0)
    hooks.onHeartbeat(runtime, seconds or 0, runtime.elapsedSeconds)
  end
  local function apply_combat(patch, topPatch)
    local combat = {}
    for key, value in pairs(snapshot.combat) do combat[key] = value end
    for key, value in pairs(patch or {}) do combat[key] = value end
    snapshot.combat = combat
    for key, value in pairs(topPatch or {}) do snapshot[key] = value end
    runtime.syncState.currentSnapshot = snapshot
    hooks.onSnapshotApplied(runtime, snapshot)
  end
  local function bind()
    runtime.syncState.currentSnapshot = snapshot
    hooks.onSnapshotApplied(runtime, snapshot)
    hooks.onBindPresentation(runtime, snapshot, character)
    tick(0.05)
  end
  bind()

  return {
    env = env, world = world, worldRoot = worldRoot, screen = screen, state = state, input = input,
    hull = hull, island = island, shipPresentation = shipPresentation, shopPanel = shopPanel,
    combatHud = combatHud, hooks = hooks, runtime = runtime, snapshot = snapshot,
    tick = tick, apply_combat = apply_combat, character = character,
  }
end

local function find_scene_node(state, name)
  for _, node in ipairs(state.sceneNodes) do
    if not node._destroyed and node.Name == name then return node end
  end
  return nil
end

local function damage_labels(state)
  local labels = {}
  for _, node in ipairs(state.sceneNodes) do
    if not node._destroyed and node.Name:match("^float_damage") then
      labels[#labels + 1] = node:FindFirstChild("label_伤害飘字")
    end
  end
  return labels
end

local function make_area_salvo(id, firedAt, inFlight)
  return {
    kind = "salvo", id = id, voyageId = "v1", firedAt = firedAt, duration = 1.25,
    weapon = "cannon", ammo = "grape", side = "right", hullTier = 1, scale = 1, shipHeadingDeg = 0,
    origin = { x = 51.1, y = 0.4, z = 50.547 }, target = { x = 51.1, y = 0, z = 75.547 },
    inFlight = inFlight or { 1, 2, 3 }, radius = 3,
  }
end

describe("M1-A7 战斗 HUD 与齐射宿主表现", function()
  it("无个人快照刷新时跟随实船出入港，门线仍受保护，己船不显示附近血条", function()
    local s = make_scene()
    local berth = { x = 181.5, y = 0, z = 0 }
    s.apply_combat({}, { shipPosition = berth })
    s.hooks.onAreaChanged(s.runtime, { v1 = { kind = "ship", id = "v1", position = berth, hp = 500 } }, nil)
    s.hull:PivotTo(ship_fixture.cframe(164.826, 0, 38.997, 0))
    s.tick(0.05)
    assert.is_false(s.combatHud.combatState:now().inHarbor)
    assert.are.equal(0, s.combatHud:get_debug_snapshot().vfx.nearbyHpBars)
    assert.are.same(berth, s.snapshot.shipPosition)
    local scene = require("common.domain.scene_config").get_scene()
    for _, gate in ipairs(scene.harbor.gates) do
      s.hull:PivotTo(ship_fixture.cframe((gate.a.x + gate.b.x) / 2, 0, (gate.a.z + gate.b.z) / 2, 0))
      s.tick(0.05)
      assert.is_true(s.combatHud.combatState:now().inHarbor)
    end
  end)

  it("保留武器按钮与商店坐标，五弹位顺序正确且所有交互区互不遮挡", function()
    local s = make_scene()
    local buttons = s.shipPresentation.get_weapon_buttons()
    local cannon, torpedo, cancel = buttons.cannon, buttons.torpedo, buttons.cancel
    assert.is_near(1653.24, cannon.Position.x, 0.01)
    assert.is_near(259.74, cannon.Position.y, 0.01)
    assert.is_near(1449.66, torpedo.Position.x, 0.01)
    assert.is_near(224.64, torpedo.Position.y, 0.01)
    assert.is_near(1554.96, cancel.Position.x, 0.01)
    assert.is_near(245.7, cancel.Size.x, 0.01)
    assert.is_near(95.472, cancel.Size.y, 0.01)

    local b2 = s.screen:FindFirstChild("btn_弹位_2", true)
    local b1 = s.screen:FindFirstChild("btn_弹位_1", true)
    local b3 = s.screen:FindFirstChild("btn_弹位_3", true)
    local b4 = s.screen:FindFirstChild("btn_弹位_4", true)
    local b5 = s.screen:FindFirstChild("btn_弹位_5", true)
    assert.is_true(b2.Position.x < b1.Position.x and b1.Position.x < b3.Position.x)
    assert.is_true(b3.Position.x < b4.Position.x and b4.Position.x < b5.Position.x)
    assert.is_true(b2:FindFirstChild("img_弹位锁").Visible)
    assert.is_false(b1:FindFirstChild("img_弹位锁").Visible)
    for index, name in ipairs({ "实心弹", "霰弹", "链弹", "爆破弹", "燃烧弹" }) do
      local button = ({ b2, b1, b3, b4, b5 })[index]
      local label = s.screen:FindFirstChild("label_弹种_" .. index, true)
      assert.are.equal(name, label.Text)
      assert.are.equal(button.Position.x, label.Position.x)
      assert.is_false(label.TouchEnabled)
    end

    local sprint = s.screen:FindFirstChild("btn_冲刺", true)
    local shopRect = s.shopPanel.rootNode
    local wasdRect = { Position = vec(170, 170), Size = vec(340, 340), Anchor = vec(0.5, 0.5) }
    local interactive = { sprint, b2, b1, b3, b4, b5 }
    for i, a in ipairs(interactive) do
      assert.is_false(rects_overlap(a, cannon))
      assert.is_false(rects_overlap(a, torpedo))
      assert.is_false(rects_overlap(a, cancel))
      assert.is_false(rects_overlap(a, shopRect))
      assert.is_false(rects_overlap(a, wasdRect))
      for j = i + 1, #interactive do
        assert.is_false(rects_overlap(a, interactive[j]))
      end
    end
    local overlay = s.screen:FindFirstChild("overlay_火炮冷却", true)
    assert.is_not_nil(overlay)
    assert.is_false(overlay.TouchEnabled)
    assert.is_false(overlay:FindFirstChild("ring_装填遮罩").TouchEnabled)
  end)

  it("战斗面板重建时回收武器按钮下的旧遮罩，每个按钮只留一个", function()
    local s = make_scene()
    local buttons = s.shipPresentation.get_weapon_buttons()
    local old = buttons.cannon:FindFirstChild("overlay_火炮冷却")
    s.screen:FindFirstChild("panel_战斗HUD", true):Destroy()
    s.tick(0.1)
    assert.is_true(old._destroyed)
    for _, weapon in ipairs({ "cannon", "torpedo" }) do
      local count = 0
      for _, node in ipairs(buttons[weapon]:GetChildren()) do
        if node.Name:find("^overlay_") then count = count + 1 end
      end
      assert.are.equal(1, count)
    end
  end)

  it("装填、冲刺读服务时钟；冷却与港内点按照发请求并由拒绝回执提示", function()
    local s = make_scene()
    s.apply_combat({ cooldowns = { cannon = 105, sprint = 118 }, sprintUntil = 104 })
    s.runtime.elapsedSeconds = 888
    s.state.serverNow = 100
    s.tick(1)
    local d = s.combatHud:get_debug_snapshot()
    assert.is_near(101, d.serverNow, 1e-6) -- serverNow 由 tick 推进，而非 elapsedSeconds=888
    assert.is_near(4, d.cannonCooldown, 1e-6)
    assert.is_true(d.sprintActive)
    assert.is_near(3, d.sprintRemaining, 1e-6)
    local cdText = s.screen:FindFirstChild("overlay_火炮冷却", true):FindFirstChild("label_冷却秒数")
    assert.is_true(cdText.Visible)
    assert.are.equal("4.0", cdText.Text)

    local cannon = s.shipPresentation.get_weapon_buttons().cannon
    cannon.OnTouchBegan:Fire({ TouchID = 1, BeganPosition = cannon.Position })
    cannon.OnTouchEnded:Fire({ TouchID = 1, EndedPosition = cannon.Position })
    assert.are.equal(1, #s.state.shots)
    s.hooks.onWeaponReceipt(s.runtime, { weapon = "cannon", accepted = false, reason = "cooldown", cooldownUntil = 105 })
    s.tick(0.7)
    assert.are.equal("3.3", cdText.Text)
    assert.are.equal("火炮装填未就绪", s.screen:FindFirstChild("label_战斗提示", true).Text)
    s.tick(3)
    s.hooks.onWeaponReceipt(s.runtime, { weapon = "cannon", accepted = false, reason = "cooldown", cooldownUntil = 105 })
    s.tick(0.4)
    assert.is_false(cdText.Visible)
    assert.is_nil(s.combatHud:get_debug_snapshot().toast)

    s.apply_combat({ cooldowns = { cannon = 110 } })
    assert.is_true(cdText.Visible)
    s.hull:PivotTo(ship_fixture.cframe(187.5, 0, 0, 0))
    s.apply_combat({ cooldowns = {} }, { shipPosition = { x = 187.5, y = 0, z = 0 } })
    assert.are.equal(0, s.combatHud:get_debug_snapshot().cannonCooldown)
    assert.is_true(s.combatHud.combatState:now().inHarbor)
    assert.is_truthy(s.screen:FindFirstChild("label_战斗状态", true).Text:find("港内", 1, true))
    cannon = s.shipPresentation.get_weapon_buttons().cannon
    cannon.OnTouchBegan:Fire({ TouchID = 2, BeganPosition = cannon.Position })
    cannon.OnTouchEnded:Fire({ TouchID = 2, EndedPosition = cannon.Position })
    assert.are.equal(2, #s.state.shots)
    s.hooks.onWeaponReceipt(s.runtime, { weapon = "cannon", accepted = false, reason = "in_harbor" })
    assert.is_truthy(s.combatHud:get_debug_snapshot().toast:find("港内禁攻", 1, true))
  end)

  it("配件购买失败由商店显示，战斗提示继续显示武器拒绝原因", function()
    local s = make_scene()
    s.apply_combat({})
    s.hooks.onWeaponReceipt(s.runtime, { weapon = "cannon", accepted = false, reason = "in_harbor" })
    s.hooks.onWeaponReceipt(s.runtime, { action = "purchase_ammo", accepted = false, reason = "insufficient_beri" })
    assert.are.equal("港内禁攻", s.combatHud:get_debug_snapshot().toast)
  end)

  it("补发快照后到达的旧回执不能切回旧弹种、冲刺或装填时间", function()
    local s = make_scene()
    s.apply_combat({
      ammoId = 1, ownedAmmo = { 1, 2 }, sprintUntil = 0, cooldowns = { cannon = 106, sprint = 118 },
    }, { snapshotVersion = 9 })
    s.hooks.onWeaponReceipt(s.runtime, { action = "select_ammo", accepted = true, ammoId = 2, snapshotVersion = 6 })
    s.hooks.onWeaponReceipt(s.runtime, {
      action = "sprint", accepted = true, sprintUntil = 103, cooldownUntil = 128, snapshotVersion = 7,
    })
    s.hooks.onWeaponReceipt(s.runtime, {
      weapon = "cannon", accepted = false, reason = "cooldown", cooldownUntil = 102, snapshotVersion = 8,
    })
    s.hooks.onWeaponReceipt(s.runtime, {
      weapon = "cannon", accepted = true, snapshotVersion = 7,
      salvo = make_area_salvo("stale", s.state.serverNow - 0.1, { 1, 2, 3 }),
    })
    local view = s.combatHud:get_debug_snapshot()
    assert.are.equal(1, view.selectedAmmoId)
    assert.is_false(view.sprintActive)
    assert.is_near(118 - view.serverNow, view.sprintCooldown, 1e-6)
    assert.is_near(106 - view.serverNow, view.cannonCooldown, 1e-6)
    assert.is_nil(view.toast)
    assert.are.equal(0, view.vfx.activeProjectileCount)
    assert.are.equal(0, view.vfx.stats.muzzleFlashes)
  end)

  it("锁定弹位拦截不发送，冲刺与已购切弹走 send_ship_action 且未回执不伪造状态", function()
    local s = make_scene()
    s.screen:FindFirstChild("btn_弹位_2", true).OnClicked:Fire()
    assert.are.equal(0, #s.state.shipActions)
    assert.are.equal("ammo_locked", s.combatHud:get_debug_snapshot().lastReason)

    s.screen:FindFirstChild("btn_冲刺", true).OnClicked:Fire()
    assert.are.same({ { action = "sprint" } }, s.state.shipActions)
    assert.is_false(s.combatHud:get_debug_snapshot().sprintActive)
    s.hooks.onWeaponReceipt(s.runtime, { action = "sprint", accepted = false, reason = "cooldown", cooldownUntil = 106 })
    local d = s.combatHud:get_debug_snapshot()
    assert.is_truthy(d.toast:find("冲刺冷却中", 1, true))
    assert.is_false(d.sprintActive)

    s.apply_combat({ sprintUntil = 106, cooldowns = { sprint = 130 } })
    s.hooks.onWeaponReceipt(s.runtime, { action = "sprint", accepted = true, sprintUntil = 106, cooldownUntil = 130 })
    assert.is_true(s.combatHud:get_debug_snapshot().sprintActive)
    assert.are.equal("冲刺已生效", s.combatHud:get_debug_snapshot().toast)

    s.apply_combat({ ammoId = 4, ownedAmmo = { 1 } })
    local cannon = s.shipPresentation.get_weapon_buttons().cannon
    cannon.OnTouchBegan:Fire({ TouchID = 5, BeganPosition = cannon.Position })
    cannon.OnTouchEnded:Fire({ TouchID = 5, EndedPosition = cannon.Position })
    assert.are.equal(0, #s.state.shots)
    assert.are.equal("ammo_locked", s.combatHud:get_debug_snapshot().lastReason)

    s.apply_combat({ ammoId = 1, ownedAmmo = { 1, 2 } })
    s.screen:FindFirstChild("btn_弹位_2", true).OnClicked:Fire()
    assert.are.same({ action = "select_ammo", ammoId = 2 }, s.state.shipActions[#s.state.shipActions])
    assert.are.equal(1, s.combatHud:get_debug_snapshot().selectedAmmoId)
    s.apply_combat({ ammoId = 2 })
    s.hooks.onWeaponReceipt(s.runtime, { action = "select_ammo", accepted = true, ammoId = 2 })
    assert.are.equal(2, s.combatHud:get_debug_snapshot().selectedAmmoId)
    assert.are.equal("已切换：实心弹", s.combatHud:get_debug_snapshot().toast)
    s.hooks.onWeaponReceipt(s.runtime, { action = "select_ammo", accepted = false, reason = "ammo_locked", ammoId = 5 })
    assert.is_truthy(s.combatHud:get_debug_snapshot().toast:find("弹位未解锁", 1, true))
  end)

  it("预览读实时船体位姿与海/岛面落点，左右挂点与 A3 参数一致，拖入取消区不发射", function()
    local s = make_scene()
    local buttons = s.shipPresentation.get_weapon_buttons()
    local cannon = buttons.cannon
    s.hull:PivotTo(ship_fixture.cframe(50, 0, 50, 0))
    s.tick(0.03)
    cannon.OnTouchBegan:Fire({ TouchID = 9, BeganPosition = cannon.Position })
    local dragPoint = vec(cannon.Position.x + 45, cannon.Position.y)
    cannon.OnTouchMoved:Fire({ TouchID = 9, MovedPosition = dragPoint })
    local aim = s.shipPresentation.weaponPreview:now()
    assert.is_not_nil(aim)
    assert.is_not_nil(s.combatHud.currentPreview)
    assert.are.equal("right", s.combatHud.currentPreview.side)
    assert.is_true(s.combatHud.currentPreview.origin.x > 50)
    local firstTarget = { x = s.combatHud.currentPreview.salvo.target.x, z = s.combatHud.currentPreview.salvo.target.z }

    s.hull:PivotTo(ship_fixture.cframe(55, 0, 52, math.rad(90)))
    s.tick(0.05)
    local stats = ship_stats.resolve({ level = 1, ammoId = 1 })
    local expected = ballistics.project(stats, {
      position = { x = 55, y = 0, z = 52 }, headingDeg = 90, voyageId = "v1",
    }, { weapon = "cannon", aimMode = aim.aimMode, direction = { x = aim.direction.x, z = aim.direction.z }, rangeFraction = aim.rangeFraction }, s.state.serverNow, "preview")
    assert.is_near(expected.salvo.origin.x, s.combatHud.currentPreview.origin.x, 1e-6)
    assert.is_near(expected.salvo.target.x, s.combatHud.currentPreview.salvo.target.x, 1e-6)
    assert.is_near(expected.salvo.target.z, s.combatHud.currentPreview.salvo.target.z, 1e-6)
    assert.is_true(math.abs(firstTarget.x - expected.salvo.target.x) > 0.1
      or math.abs(firstTarget.z - expected.salvo.target.z) > 0.1)
    assert.is_near(0, s.combatHud.currentPreview.surfaceTarget.y, 1e-6)

    s.state.groundHeight = 1.2
    s.combatHud:_render_preview(s.runtime)
    assert.is_near(1.2, s.combatHud:get_debug_snapshot().preview.target.y, 1e-6)
    s.state.groundHeight = nil

    cannon.OnTouchMoved:Fire({ TouchID = 9, MovedPosition = buttons.cancel.Position })
    cannon.OnTouchEnded:Fire({ TouchID = 9, EndedPosition = buttons.cancel.Position })
    assert.are.equal(0, #s.state.shots)
    assert.is_nil(s.combatHud:get_debug_snapshot().preview)
    assert.is_false(find_scene_node(s.state, "hud_落点准星").Visible)
  end)

  it("首帧横移和停船后反向起步时尾迹均在本次位移后方", function()
    local s = make_scene()
    for _, x in ipairs({ 51, 50 }) do
      s.hull:PivotTo(ship_fixture.cframe(x, 0, 50, 0))
      s.tick(0.1)
      local wake = assert(s.combatHud.vfx.shipVisuals.v1.wakeFx)
      assert.is_near(x == 51 and 48.4 or 52.6, wake.Position.x, 1e-6)
      assert.is_near(50, wake.Position.z, 1e-6)
      s.tick(0.1)
      assert.are.equal(0, s.combatHud:get_debug_snapshot().vfx.wakeEffectCount)
    end
  end)

  it("远船实体晚于区域包时按名递归查找，不逐船生成全场后代列表", function()
    local s = make_scene()
    local scans = 0
    function s.world:GetDescendants()
      scans = scans + 1
      return {}
    end
    local lateHull
    function s.world:FindFirstChild(name, recursive)
      if recursive and name == constants.SHIP_UNIT_NAME_PREFIX .. "late" then return lateHull end
    end
    local area = { late = { kind = "ship", id = "late", position = vec(1, 0, 1), hp = 300 } }
    s.hooks.onAreaChanged(s.runtime, area, nil)
    s.tick(0.1)
    assert.equal(0, scans)
    lateHull = make_node("WorldUnit", {
      Name = constants.SHIP_UNIT_NAME_PREFIX .. "late", Position = vec(65, 0, 55), ModelVisible = true,
    })
    lateHull.Parent = s.worldRoot
    s.tick(0.1)
    assert.equal(lateHull, s.combatHud.vfx.shipVisuals.late.hull)
    assert.equal(0, scans)
  end)

  it("远船实体按缓存复用，销毁后换绑，离场清引用并重新查找", function()
    local s = make_scene()
    local lookups = 0
    local originalFind = s.world.FindFirstChild
    function s.world:FindFirstChild(name, recursive)
      lookups = lookups + 1
      return originalFind(self, name, recursive)
    end
    local area = {}
    local hulls = {}
    for index = 1, 99 do
      local id = string.format("far-%03d", index)
      local hull = make_node("WorldUnit", {
        Name = constants.SHIP_UNIT_NAME_PREFIX .. id, Position = vec(index, 0, index), ModelVisible = true,
      })
      hull.Parent = s.worldRoot
      hulls[id] = hull
      area[id] = { kind = "ship", id = id, position = vec(index, 0, index), hp = 300, maxHp = 500 }
    end
    s.hooks.onAreaChanged(s.runtime, area, nil)
    assert.are.equal(99, lookups)
    for _ = 1, 5 do s.tick(0.1) end
    s.hooks.onAreaChanged(s.runtime, area, nil, true, true)
    s.tick(0.1)
    assert.are.equal(99, lookups)

    local target = hulls["far-007"]
    target:PivotTo(ship_fixture.cframe(107, 0, 207, 0))
    s.tick(0.1)
    local visual = s.combatHud.vfx.shipVisuals["far-007"]
    assert.are.equal(target, visual.hull)
    assert.is_near(107, visual.barNode.Position.x, 1e-6)
    assert.is_near(207, visual.barNode.Position.z, 1e-6)

    target:Destroy()
    s.tick(0.1)
    assert.are.equal(100, lookups)
    local replacement = make_node("WorldUnit", {
      Name = constants.SHIP_UNIT_NAME_PREFIX .. "far-007", Position = vec(207, 0, 307), ModelVisible = true,
    })
    replacement.Parent = s.worldRoot
    s.tick(0.1)
    assert.are.equal(101, lookups)
    visual = s.combatHud.vfx.shipVisuals["far-007"]
    assert.are.equal(replacement, visual.hull)
    assert.is_false(replacement.ModelVisible)
    assert.is_near(207, visual.barNode.Position.x, 1e-6)
    assert.is_near(307, visual.barNode.Position.z, 1e-6)

    area["far-007"] = nil
    s.hooks.onAreaChanged(s.runtime, area, nil, true, true)
    assert.is_nil(s.combatHud.vfx.shipVisuals["far-007"])
    assert.is_true(replacement.ModelVisible)
    area["far-007"] = { kind = "ship", id = "far-007", position = vec(207, 0, 307), hp = 300, maxHp = 500 }
    s.hooks.onAreaChanged(s.runtime, area, nil, true, true)
    assert.are.equal(102, lookups)
    assert.are.equal(replacement, s.combatHud.vfx.shipVisuals["far-007"].hull)

    s.combatHud.vfx:clear_presentation()
    assert.is_nil(s.combatHud.vfx.shipIndex)
    assert.is_nil(s.combatHud.vfx.shipVisuals["far-007"])
    assert.is_true(replacement.ModelVisible)
  end)

  local function fail_setter_once(target, field)
    local mt = getmetatable(target)
    local value = target[field]
    rawset(target, field, nil)
    local failed = false
    setmetatable(target, {
      __index = function(node, key)
        if key == field then return value end
        return mt.__index[key] or rawget(node, key)
      end,
      __newindex = function(node, key, nextValue)
        if key ~= field then return mt.__newindex(node, key, nextValue) end
        if not failed then failed = true error("瞬时 setter 失败") end
        value = nextValue
      end,
    })
  end

  it("血条位置和生命文案 setter 瞬时失败后仍用相同输入补写", function()
    local s = make_scene()
    local ship = { kind = "ship", id = "v2", position = vec(1, 0, 1), hp = 350, maxHp = 500 }
    local area = { v2 = ship }
    s.hooks.onAreaChanged(s.runtime, area)
    local bar = assert(find_scene_node(s.state, "hud_舰船血条"))
    local label = assert(bar:FindFirstChild("label_生命"))
    fail_setter_once(bar, "Position")
    fail_setter_once(label, "Text")
    ship.hp = 250
    ship.position = vec(5, 0, 1)
    s.hooks.onAreaChanged(s.runtime, area)
    assert.are.equal(1, bar.Position.x)
    assert.are.equal("350 / 500", label.Text)
    s.tick(0.1)
    assert.are.equal(5, bar.Position.x)
    assert.are.equal("250 / 500", label.Text)
  end)

  it("血条文案失败后生命回到原值时，已改变的进度条也恢复", function()
    local s = make_scene()
    local ship = { kind = "ship", id = "v2", position = vec(1, 0, 1), hp = 350, maxHp = 500 }
    local area = { v2 = ship }
    s.hooks.onAreaChanged(s.runtime, area)
    local bar = assert(find_scene_node(s.state, "hud_舰船血条"))
    local label = assert(bar:FindFirstChild("label_生命"))
    local progress = assert(bar:FindFirstChild("bar_生命"))
    assert.are.equal(70, progress.Percent)
    fail_setter_once(label, "Text")
    ship.hp = 250
    s.hooks.onAreaChanged(s.runtime, area)
    assert.are.equal(50, progress.Percent)
    assert.are.equal("350 / 500", label.Text)
    ship.hp = 350
    s.hooks.onAreaChanged(s.runtime, area)
    assert.are.equal(70, progress.Percent)
    assert.are.equal("350 / 500", label.Text)
  end)

  it("血条按差值写入，hp 原地归零与复活重建不残留旧缓存", function()
    local s = make_scene()
    local remoteHull = make_node("WorldUnit", {
      Name = constants.SHIP_UNIT_NAME_PREFIX .. "v2", Position = vec(65, 0, 55), ModelVisible = true,
    })
    remoteHull.Parent = s.worldRoot
    local remote = {
      kind = "ship", id = "v2", position = vec(1, 0, 1), hp = 350, maxHp = 500, shieldUntil = 104,
    }
    local area = { v2 = remote }
    s.hooks.onAreaChanged(s.runtime, area, nil)
    s.tick(0.1)
    local barNode = assert(s.combatHud.vfx.shipVisuals.v2.barNode)
    local hpBar = barNode:FindFirstChild("bar_生命")
    local hpLabel = barNode:FindFirstChild("label_生命")
    local shieldLabel = barNode:FindFirstChild("label_护盾")

    local writes = {}
    local function track(node, tag, keys)
      local mt = getmetatable(node)
      local methods = mt.__index
      writes[tag] = {}
      local shadow = {}
      for _, key in ipairs(keys) do rawset(node, key, nil) end
      setmetatable(node, {
        __index = function(target, key)
          if shadow[key] ~= nil then return shadow[key] end
          local value = rawget(target, key)
          if value ~= nil then return value end
          return methods[key]
        end,
        __newindex = function(_, key, value)
          local bucket = writes[tag]
          bucket[key] = (bucket[key] or 0) + 1
          shadow[key] = value
        end,
      })
    end
    track(barNode, "bar", { "Position" })
    track(hpBar, "hpBar", { "Percent" })
    track(hpLabel, "hpLabel", { "Text" })
    track(shieldLabel, "shield", { "Visible", "Text" })

    s.tick(0.1)
    assert.are.equal(nil, writes.bar.Position)
    assert.are.equal(nil, writes.hpBar.Percent)
    assert.are.equal(nil, writes.hpLabel.Text)
    assert.are.equal(nil, writes.shield.Visible)
    assert.are.equal(nil, writes.shield.Text)

    remoteHull:PivotTo(ship_fixture.cframe(70, 0, 55, 0))
    s.tick(0.1)
    assert.are.equal(1, writes.bar.Position)
    assert.are.equal(nil, writes.hpBar.Percent)
    assert.are.equal(nil, writes.hpLabel.Text)

    writes.bar.Position = nil
    remote.hp = 250
    s.tick(0.1)
    assert.are.equal(1, writes.hpBar.Percent)
    assert.are.equal(1, writes.hpLabel.Text)
    assert.are.equal("250 / 500", hpLabel.Text)
    assert.are.equal(nil, writes.bar.Position)
    assert.are.equal(nil, writes.shield.Visible)

    writes.hpBar.Percent, writes.hpLabel.Text, writes.shield.Text = nil, nil, nil
    s.state.serverNow = 101.2
    s.tick(0.1)
    assert.are.equal(1, writes.shield.Text)
    assert.are.equal("护盾 3s", shieldLabel.Text)
    assert.are.equal(nil, writes.shield.Visible)
    assert.are.equal(nil, writes.hpBar.Percent)

    writes.shield.Text = nil
    s.state.serverNow = 104.2
    s.tick(0.1)
    assert.are.equal(1, writes.shield.Visible)
    assert.is_false(shieldLabel.Visible)
    assert.are.equal(nil, writes.shield.Text)

    remote.hp = 0
    s.tick(0.1)
    assert.is_nil(s.combatHud.vfx.shipVisuals.v2)
    assert.is_true(remoteHull.ModelVisible)
    assert.is_true(barNode._destroyed)

    remote.hp = 300
    s.tick(0.1)
    local rebuilt = s.combatHud.vfx.shipVisuals.v2
    assert.are_not.equal(barNode, rebuilt.barNode)
    assert.are.equal(60, rebuilt.barNode:FindFirstChild("bar_生命").Percent)
    assert.are.equal("300 / 500", rebuilt.barNode:FindFirstChild("label_生命").Text)
    assert.is_false(rebuilt.barNode:FindFirstChild("label_护盾").Visible)
  end)

  it("区域包与心跳同刻刷新时保留本帧船尾迹，下一帧停船收回", function()
    local s = make_scene()
    s.hull:PivotTo(ship_fixture.cframe(51, 0, 50, 0))
    s.state.serverNow = s.state.serverNow + 0.1
    s.hooks.onAreaChanged(s.runtime, {}, nil, true, true)
    s.tick(0)
    assert.are.equal(1, s.combatHud:get_debug_snapshot().vfx.wakeEffectCount)
    s.tick(0.1)
    assert.are.equal(0, s.combatHud:get_debug_snapshot().vfx.wakeEffectCount)
  end)

  it("两个位姿包之间的静止心跳沿用同一条尾迹，保持朝向，停船后及时移除", function()
    local s = make_scene()
    s.hull:PivotTo(ship_fixture.cframe(51, 0, 50, 0))
    s.tick(0.1)
    local wake = assert(s.combatHud.vfx.shipVisuals.v1.wakeFx)
    for _ = 1, 3 do s.tick(1 / 60) end
    assert.are.equal(wake, s.combatHud.vfx.shipVisuals.v1.wakeFx)
    assert.is_near(48.4, wake.Position.x, 1e-6)
    assert.is_near(50, wake.Position.z, 1e-6)
    s.hull:PivotTo(ship_fixture.cframe(52, 0, 50, 0))
    s.tick(1 / 60)
    assert.are.equal(wake, s.combatHud.vfx.shipVisuals.v1.wakeFx)
    assert.is_near(49.4, wake.Position.x, 1e-6)
    s.tick(0.1)
    assert.are.equal(0, s.combatHud:get_debug_snapshot().vfx.wakeEffectCount)
    assert.is_true(wake._destroyed)
  end)

  it("远船离开视野后同款新船复用模型，旧船恢复可见，换本船时销毁闲置模型", function()
    local s = make_scene()
    local function enter(id, x)
      local hull = make_node("WorldUnit", {
        Name = constants.SHIP_UNIT_NAME_PREFIX .. id, Position = vec(x, 0, 55), ModelVisible = true,
      })
      hull.Parent = s.world
      local remote = { kind = "ship", id = id, position = hull.Position, hullTier = 7, hp = 350, maxHp = 500 }
      s.hooks.onAreaChanged(s.runtime, { [id] = remote }, nil)
      return hull, assert(hull:FindFirstChild("prefab_root"))
    end
    local first, model = enter("a", 60)
    local firstX, loads = model:GetPivot().Position.x, #s.state.loads
    s.hooks.onAreaChanged(s.runtime, {}, nil)
    assert.is_true(first.ModelVisible)
    assert.is_nil(first:FindFirstChild("prefab_root"))
    assert.is_true(model.Parent == s.world)
    assert.is_near(-500, model:GetPivot().Position.y, 1e-6)
    s.tick(20)
    local second, attached = enter("b", 67)
    assert.are.equal(loads, #s.state.loads)
    assert.are.equal(model, attached)
    assert.is_false(second.ModelVisible)
    assert.is_near(firstX + 7, attached:GetPivot().Position.x, 1e-6)
    assert.is_near(0, attached:GetPivot().Position.y, 1e-6)
    s.hooks.onAreaChanged(s.runtime, {}, nil)
    s.apply_combat({}, { voyageId = "next", connectionEpoch = 2 })
    assert.is_true(model._destroyed)
  end)

  it("远船回收挪位失败时恢复旧船并销毁外观，避免留下无人绑定的可见船模", function()
    local s = make_scene()
    local hull = make_node("WorldUnit", {
      Name = constants.SHIP_UNIT_NAME_PREFIX .. "remote", Position = vec(65, 0, 55), ModelVisible = true,
    })
    hull.Parent = s.world
    s.hooks.onAreaChanged(s.runtime, { remote = { kind = "ship", id = "remote", hp = 500, hullTier = 7 } })
    local model = assert(hull:FindFirstChild("prefab_root"))
    function model:PivotTo() error("模型已失效") end
    s.hooks.onAreaChanged(s.runtime, {})
    assert.is_true(model._destroyed)
    assert.is_true(hull.ModelVisible)
    assert.are.equal(0, s.combatHud:get_debug_snapshot().vfx.idleShips)
    assert.are.equal(0, hull.AncestryChanged:listener_count())
  end)

  it("远船先于离场包销毁仍可复用整船，换肤和十杀缩放各自隔离，闲置到期回收", function()
    local s = make_scene()
    local function ship(id)
      local hull = make_node("WorldUnit", {
        Name = constants.SHIP_UNIT_NAME_PREFIX .. id, Position = vec(65, 0, 55), ModelVisible = true,
      })
      hull.Parent = s.world
      return hull
    end
    local function show(id, skin, scaled)
      local remote = { kind = "ship", id = id, position = vec(65, 0, 55), hp = 350, maxHp = 500,
        hullTier = 7, skin = skin, tenKillScaled = scaled }
      s.hooks.onAreaChanged(s.runtime, { [id] = remote }, nil)
    end
    local original = ship("a")
    show("a", "skin_01", false)
    local normal = assert(original:FindFirstChild("prefab_root"))
    original:Destroy()
    assert.is_false(normal._destroyed)
    assert.are.equal(0, original.AncestryChanged:listener_count())
    local current = ship("b")
    show("b", "skin_01", true)
    local large = assert(current:FindFirstChild("prefab_root"))
    assert.are_not.equal(normal, large)
    show("b", "skin_02", false)
    local other = assert(current:FindFirstChild("prefab_root"))
    assert.are_not.equal(normal, other)
    show("b", "skin_01", false)
    assert.are.equal(normal, current:FindFirstChild("prefab_root"))
    s.hooks.onAreaChanged(s.runtime, {}, nil)
    assert.are.equal(0, current.AncestryChanged:listener_count())
    s.tick(30.1)
    assert.is_true(large._destroyed)
    assert.is_true(other._destroyed)
    assert.is_true(normal._destroyed)
    assert.are.equal(0, s.combatHud:get_debug_snapshot().vfx.idleShips)
  end)

  it("附近舰船头顶血条跟实体位置，护盾到期移除，换船重连与 stop 清理无残留和重复监听", function()
    local s = make_scene()
    local remoteHull = make_node("WorldUnit", {
      Name = constants.SHIP_UNIT_NAME_PREFIX .. "v2", Position = vec(65, 0, 55), ModelVisible = true,
    })
    remoteHull.Parent = s.worldRoot
    local remote = { kind = "ship", id = "v2", position = { x = 1, y = 0, z = 1 }, hp = 350, maxHp = 500, shieldUntil = 104 }
    s.hooks.onAreaChanged(s.runtime, { v2 = remote }, nil)
    s.tick(0.1)
    local d = s.combatHud:get_debug_snapshot()
    assert.are.equal(1, d.vfx.nearbyHpBars)
    assert.is_true(d.vfx.shieldEffectCount >= 1)
    local barNode = find_scene_node(s.state, "hud_舰船血条")
    assert.is_near(65, barNode.Position.x, 1e-6)
    assert.is_near(55, barNode.Position.z, 1e-6)
    assert.is_near(70, barNode:FindFirstChild("bar_生命").Percent, 1e-6)
    assert.are.equal("350 / 500", barNode:FindFirstChild("label_生命").Text)
    assert.is_false(remoteHull.ModelVisible)
    local model = assert(remoteHull:FindFirstChild("prefab_root"))
    local startX = model:GetPivot().Position.x

    remoteHull:PivotTo(ship_fixture.cframe(72, 0, 58, 0))
    s.tick(0.1)
    assert.is_near(72, barNode.Position.x, 1e-6)
    assert.is_near(startX + 7, model:GetPivot().Position.x, 1e-6)
    s.state.serverNow = 105
    s.tick(0.1)
    assert.is_false(barNode:FindFirstChild("label_护盾").Visible)

    local connCount = d.connectionCount
    s.apply_combat({}, { voyageId = "next", connectionEpoch = 2 })
    s.tick(0.1)
    assert.are.equal(0, s.combatHud:get_debug_snapshot().vfx.nearbyHpBars)
    assert.is_true(remoteHull.ModelVisible)
    assert.is_true(model._destroyed)
    assert.are.equal(connCount, s.combatHud:get_debug_snapshot().connectionCount)
    s.hooks.onCharacterRemoving(s.runtime)
    assert.is_nil(s.shipPresentation.weaponPreview:now())
    assert.is_true(s.combatHud:get_debug_snapshot().previewSubscriptionActive)

    s.combatHud:stop()
    s.combatHud:stop()
    assert.is_false(s.combatHud:get_debug_snapshot().uiBuilt)
    assert.are.equal(0, s.combatHud:get_debug_snapshot().connectionCount)
    assert.is_false(s.combatHud:get_debug_snapshot().previewSubscriptionActive)
    s.tick(0.1)
    assert.is_false(s.combatHud:get_debug_snapshot().uiBuilt)
    s.shipPresentation:stop()
    assert.are.equal(0, s.input.InputBegan:listener_count())
  end)

  it("船体销毁和阵亡快照无论谁先到都立即解绑，旧区域包不会复原尾迹或护盾", function()
    for _, destroyFirst in ipairs({ true, false }) do
      local s = make_scene()
      local camera = s.env.game:GetService("CameraService").LiveCamera
      local alive = { kind = "ship", id = "v1", hp = 500, shieldUntil = 130, position = s.snapshot.shipPosition }
      s.hooks.onAreaChanged(s.runtime, { v1 = alive })
      assert.are.equal(s.hull, camera.TrackingUnit)
      assert.are.equal(1, s.combatHud:get_debug_snapshot().vfx.shieldEffectCount)
      if destroyFirst then
        s.hull.AncestryChanged:Fire(s.hull, s.worldRoot)
        assert.are.equal(s.hull, s.shipPresentation:get_bound_ship_unit())
        s.hull.Parent = nil
        s.hull.AncestryChanged:Fire(s.hull, nil)
        assert.is_nil(s.shipPresentation:get_bound_ship_unit())
        s.tick(0.1)
        s.hull:Destroy()
      end
      local reads = 0
      s.hull.GetPivot = function() reads = reads + 1 end
      s.apply_combat({ hp = 0, death = { id = "d1", reviveAt = 120 } }, { controllable = false })
      assert.is_nil(s.shipPresentation:get_bound_ship_unit())
      assert.are_not.equal(s.hull, camera.TrackingUnit)
      s.hooks.onAreaChanged(s.runtime, { v1 = alive })
      s.tick(0.1)
      if not destroyFirst then s.hull:Destroy() end
      s.tick(0.1)
      assert.are.equal(0, reads)
      assert.are.equal(0, s.input.InputBegan:listener_count())
      assert.are.equal(0, s.combatHud:get_debug_snapshot().vfx.shieldEffectCount)
    end
  end)

  it("停止客户端同时回收船体挂接、武器、商店与战斗界面", function()
    local s = make_scene()
    local player = s.env.game:GetService("Players").LocalPlayer
    player.CharacterAdded, player.CharacterRemoving = signal(), signal()
    s.env.game.GenerateGUID = function() return "stop" end
    s.env.print = function() end
    local client = s.env.require("client.host.runtime").start(s.hooks)
    assert.is_true(s.shopPanel.uiBuilt)
    assert.is_true(s.combatHud.uiBuilt)
    assert.are.equal(s.hull, s.shipPresentation:get_bound_ship_unit())
    client:stop()
    client:stop()
    assert.are.equal(0, player.CharacterAdded:listener_count())
    assert.are.equal(0, s.input.InputBegan:listener_count())
    assert.are.equal(0, s.hull.AncestryChanged:listener_count())
    assert.is_nil(s.shipPresentation:get_bound_ship_unit())
    assert.is_false(s.shopPanel.uiBuilt)
    assert.is_false(s.combatHud.uiBuilt)
    assert.is_false(s.combatHud:get_debug_snapshot().previewSubscriptionActive)
  end)

  it("同轮中炮被树干截断，客户端先收回第 2 发，再按第 1、3 发对靶船的实际扣血飘字", function()
    local registry = require("server.rules.session_registry")
    local s = make_scene()
    local treeX, targetX = 10, 25
    local function sweep(a, b, radius)
      if math.abs(a.z) <= radius and a.x < treeX and b.x >= treeX then
        return (treeX - a.x) / (b.x - a.x), "树干"
      end
    end
    local bus = require("tests.support.combat_runtime_fixture").start({
      combat = { scene = require("common.domain.scene_config").get_scene(), sweep = sweep },
    }, s.hooks)
    s.world.GetServerTime = function() return bus.now end
    local target = assert(bus.server:register_bot({ accountKey = "target" }).session)
    bus.server:update_ship_pose("alpha", { x = 0, y = 0, z = 0 }, 0)
    bus.server:update_ship_pose("target", { x = targetX, y = 0, z = 0 }, 0)
    bus:step(0)
    local request = assert(bus.client:send_weapon_intent({
      weapon = "cannon", aimMode = "drag", direction = { x = 1, z = 0 }, rangeFraction = 1,
    }))
    bus:step(0)
    local salvo
    for _, msg in ipairs(bus.received) do
      if msg.type == constants.MESSAGE_TYPES.WEAPON_RECEIPT and msg.operationId == request.operationId then
        salvo = assert(msg.salvo, msg.reason)
      end
    end
    local area = bus.client.syncState.area.objects
    local id = assert(salvo).id
    assert.are.same({ 1, 2, 3 }, area[id].inFlight)
    local flying = s.combatHud:get_debug_snapshot().vfx
    assert.are.equal(3, flying.activeProjectileCount)
    assert.is_true(flying.projectiles[id .. ":2"].position.x < treeX)

    local halfway = salvo.duration / 2
    bus:step(halfway)
    assert.are.same({ 1, 3 }, area[id].inFlight)
    local partial = s.combatHud:get_debug_snapshot().vfx
    assert.are.equal(2, partial.activeProjectileCount)
    assert.is_nil(partial.projectiles[id .. ":2"])
    for _, index in ipairs({ 1, 3 }) do
      local pose = partial.projectiles[id .. ":" .. index].position
      assert.is_near(13.6, pose.x, 1e-6)
      assert.is_near(index == 1 and 0.547 or -0.547, pose.z, 1e-6)
    end
    assert.are.equal(500, registry.get_session(bus.server.registry, "target").combat.hp)
    assert.are.equal(500, area[target.voyageId].hp)
    assert.are.equal(0, partial.stats.damageTexts)
    assert.are.equal(1, partial.stats.waterSplashes)
    assert.are.equal(0, partial.stats.impacts)

    local beforeExpiry = 1.2
    bus:step(beforeExpiry - halfway)
    local hits = {}
    for _, msg in ipairs(bus.received) do
      if msg.type == constants.MESSAGE_TYPES.AREA_DELTA then
        for _, hit in ipairs(msg.hits or {}) do hits[#hits + 1] = hit end
      end
    end
    assert.are.equal(3, #hits)
    local blocked = hits[1]
    assert.are.same({ id, 2, 3 }, { blocked.salvoId, blocked.shotIndex, blocked.radius })
    assert.is_near(treeX, blocked.position.x, 1e-6)
    assert.is_near(0, blocked.position.z, 1e-6)
    assert.is_nil(blocked.targetVoyageId)
    assert.is_nil(blocked.hp)
    local function check_hit(hit, index, z, hp)
      assert.are.same({ id, index, target.voyageId, hp }, {
        hit.salvoId, hit.shotIndex, hit.targetVoyageId, hit.hp,
      })
      assert.is_near(z, hit.position.z, 1e-6)
      assert.is_true(hit.position.x > targetX - constants.SHIP_HULL_SIZE.x / 2 and hit.position.x < targetX)
    end
    check_hit(hits[2], 1, 0.547, 460)
    check_hit(hits[3], 3, -0.547, 420)
    assert.are.equal(420, registry.get_session(bus.server.registry, "target").combat.hp)
    assert.are.equal(420, area[target.voyageId].hp)
    assert.is_nil(area[id])
    local final = s.combatHud:get_debug_snapshot().vfx
    assert.are.equal(0, final.activeProjectileCount)
    assert.are.equal(2, final.stats.impacts)
    local labels = damage_labels(s.state)
    assert.are.equal(2, #labels)
    assert.are.same({ "-40", "-40" }, { labels[1].Text, labels[2].Text })
    local bar = find_scene_node(s.state, "hud_舰船血条")
    assert.are.equal("420 / 500", bar:FindFirstChild("label_生命").Text)
    for _, hit in ipairs(hits) do
      local effect = hit.targetVoyageId and "^fx_vfx_hit_explosion" or "^fx_vfx_water_splash"
      local pos = hit.position
      local matches = 0
      for _, node in ipairs(s.world:GetDescendants()) do
        if node.Name:match(effect) and (node.Position - vec(pos.x, pos.y, pos.z)).Magnitude < 1e-6 then
          matches = matches + 1
        end
      end
      assert.are.equal(1, matches)
    end
  end)

  it("迟到补现、三发平行轨迹与鱼雷尾迹、命中/护盾/门线与飘字去重和清理", function()
    local s = make_scene()
    local late = make_area_salvo("late", 99.5, { 2, 3 })
    s.state.serverNow = 100
    s.hooks.onAreaChanged(s.runtime, { [late.id] = late }, nil)
    s.tick(0)
    local d = s.combatHud:get_debug_snapshot()
    assert.are.equal(2, d.vfx.activeProjectileCount)
    assert.are.equal(0, d.vfx.stats.muzzleFlashes)
    local expected = ballistics.sample(late, 2, 100)
    local root = s.combatHud.vfx.projectiles["late:2"].root
    assert.is_true(root.Parent == s.world)
    local mesh = assert(root:FindFirstChildWhichIsA("WorldUnit"))
    assert.is_near(0, (mesh:GetPivot().Position - vec(expected.x, expected.y, expected.z)).Magnitude, 1e-5)
    assert.is_near(expected.x, d.vfx.projectiles["late:2"].position.x, 1e-6)
    assert.is_near(expected.y, d.vfx.projectiles["late:2"].position.y, 1e-6)
    assert.is_near(expected.z, d.vfx.projectiles["late:2"].position.z, 1e-6)

    -- 同一区域帧两个命中广播（inFlight 已是最终 {3}，area hp 已是最终 420）。
    local enemyHull = make_node("WorldUnit", {
      Name = constants.SHIP_UNIT_NAME_PREFIX .. "enemy1", Position = vec(0, 0, 8),
    })
    enemyHull.Parent = s.worldRoot
    s.hooks.onAreaChanged(s.runtime, {}, nil)
    local shipBefore = { kind = "ship", id = "enemy1", position = { x = 0, y = 0, z = 8 }, hp = 500, maxHp = 500 }
    local salvo = make_area_salvo("multi", 101, { 1, 2, 3 })
    salvo.origin = { x = 0, y = 0.4, z = 0 }
    salvo.target = { x = 0, y = 0, z = 25 }
    s.state.serverNow = 101.05
    s.hooks.onWeaponReceipt(s.runtime, { weapon = "cannon", accepted = true, cooldownUntil = 105, salvo = salvo })
    s.hooks.onAreaChanged(s.runtime, { multi = salvo, enemy1 = shipBefore }, nil)
    s.tick(0.05) -- serverNow=101.1
    d = s.combatHud:get_debug_snapshot()
    assert.are.equal(3, d.vfx.activeProjectileCount)
    assert.are.equal(1, d.vfx.stats.muzzleFlashes)
    for index = 1, 3 do
      local pose = d.vfx.projectiles["multi:" .. index].position
      local expectedPose = ballistics.sample(salvo, index, 101.1)
      assert.is_near(expectedPose.x, pose.x, 1e-6)
      assert.is_near(expectedPose.y, pose.y, 1e-6)
      assert.is_near(expectedPose.z, pose.z, 1e-6)
    end
    local p1, p2 = d.vfx.projectiles["multi:1"].position, d.vfx.projectiles["multi:2"].position
    local p3 = d.vfx.projectiles["multi:3"].position
    assert.is_near(0.547, math.sqrt((p2.x - p1.x) ^ 2 + (p2.z - p1.z) ^ 2), 1e-6)
    assert.is_near(0.547, math.sqrt((p3.x - p2.x) ^ 2 + (p3.z - p2.z) ^ 2), 1e-6)

    local shipAfter = { kind = "ship", id = "enemy1", position = shipBefore.position, hp = 420, maxHp = 500 }
    local afterTwo = {}
    for key, value in pairs(salvo) do afterTwo[key] = value end
    afterTwo.inFlight = { 3 }
    local objects = { multi = afterTwo, enemy1 = shipAfter }
    local hit1 = { salvoId = "multi", shotIndex = 1, position = { x = 0, y = 1, z = 8 }, targetVoyageId = "enemy1", hp = 460 }
    local hit2 = { salvoId = "multi", shotIndex = 2, position = { x = 0, y = 1, z = 9 }, targetVoyageId = "enemy1", hp = 420 }
    s.hooks.onAreaChanged(s.runtime, objects, hit1)
    s.hooks.onAreaChanged(s.runtime, objects, hit2)
    s.hooks.onAreaChanged(s.runtime, objects, hit1) -- 重复命中广播
    s.tick(0.05)
    d = s.combatHud:get_debug_snapshot()
    assert.are.equal(1, d.vfx.activeProjectileCount)
    assert.are.equal(2, d.vfx.stats.impacts)
    assert.are.equal(2, d.vfx.activeFloatCount)
    assert.are.equal(1, d.vfx.stats.duplicateHitsIgnored)
    local labels = damage_labels(s.state)
    assert.are.equal(2, #labels)
    assert.are.equal("-40", labels[1].Text)
    assert.are.equal("-40", labels[2].Text)
    assert.is_false(rects_overlap(labels[1], labels[2]))
    for _, label in ipairs(labels) do
      assert.is_false(rects_overlap(label, s.combatHud.vfx.shipVisuals.enemy1.hpLabel))
    end

    -- 护盾期间命中只出现护盾波纹，不新增伤害飘字；门线/落水无目标命中产生水花且无伤害飘字。
    local shieldShip = { kind = "ship", id = "shieldTarget", position = { x = 0, y = 0, z = 10 }, hp = 500, maxHp = 500, shieldUntil = 106 }
    s.hooks.onAreaChanged(s.runtime, { enemy1 = shipAfter, shieldTarget = shieldShip }, nil)
    local rippleBefore = d.vfx.stats.shieldRipples
    local floatBefore = s.combatHud:get_debug_snapshot().vfx.activeFloatCount
    s.combatHud.vfx:impact({ salvoId = "shieldShot", shotIndex = 1, position = { x = 0, y = 1, z = 10 }, targetVoyageId = "shieldTarget", hp = 500 }, s.state.serverNow)
    s.combatHud.vfx:impact({ salvoId = "gateShot", shotIndex = 1, position = { x = 160, y = 0.5, z = 9 } }, s.state.serverNow)
    s.tick(0.05)
    d = s.combatHud:get_debug_snapshot()
    assert.are.equal(rippleBefore + 1, d.vfx.stats.shieldRipples)
    assert.are.equal(1, d.vfx.stats.waterSplashes)
    assert.are.equal(floatBefore, d.vfx.activeFloatCount)

    -- 鱼雷尾迹与持续位置回放。
    s.combatHud:clear_effects()
    local torpedo = {
      kind = "salvo", id = "torp", voyageId = "v1", firedAt = s.state.serverNow, duration = 3,
      weapon = "torpedo", ammo = "salted_fish", side = "bow", hullTier = 1, scale = 1, shipHeadingDeg = 0,
      origin = { x = 10, y = -0.5, z = 10 }, target = { x = 10, y = -0.5, z = 70 },
      inFlight = { 1 }, radius = 2.5,
    }
    s.hooks.onAreaChanged(s.runtime, { torp = torpedo }, nil)
    s.tick(0.2)
    d = s.combatHud:get_debug_snapshot()
    assert.is_true(d.vfx.projectiles["torp:1"].hasTrail)
    local tp = d.vfx.projectiles["torp:1"].position
    local te = ballistics.sample(torpedo, 1, s.state.serverNow)
    assert.is_near(te.x, tp.x, 1e-6)
    assert.is_near(te.z, tp.z, 1e-6)

    -- 服务时间到期即清掉剩余在途弹与尾迹；离场再次清空。
    s.state.serverNow = torpedo.firedAt + torpedo.duration + 0.1
    s.tick(0.05)
    assert.are.equal(0, s.combatHud:get_debug_snapshot().vfx.activeProjectileCount)
    assert.is_nil(next(s.combatHud.vfx.projectiles))
    s.hooks.onCharacterRemoving(s.runtime)
    assert.are.equal(0, s.combatHud:get_debug_snapshot().vfx.activeEffectCount)
    assert.are.equal(0, s.combatHud:get_debug_snapshot().vfx.activeFloatCount)
  end)

  it("出视后炮弹和鱼雷退出战场，按武器原地复用，闲置超时和停局均释放", function()
    local s = make_scene()
    local function fire(id, weapon, x)
      local salvo = make_area_salvo(id, s.state.serverNow, { 1 })
      salvo.weapon = weapon
      salvo.origin.x, salvo.target.x = x, x
      s.hooks.onAreaChanged(s.runtime, { [id] = salvo })
      local root = assert(s.world:FindFirstChild("弹体_" .. weapon .. "_1"))
      assert.is_true(root.Parent == s.world)
      assert.is_near(x, root:GetPivot().Position.x, 1e-6)
      return root
    end
    local cannon = fire("a", "cannon", 10)
    s.hooks.onAreaChanged(s.runtime, {})
    local function assert_parked(root, weapon)
      assert.is_true(root.Parent == s.world)
      assert.is_nil(s.world:FindFirstChild("弹体_" .. weapon .. "_1"))
      local mesh = assert(root:FindFirstChildWhichIsA("WorldUnit"))
      assert.is_near(-500, mesh:GetPivot().Position.y, 1e-6)
      assert.is_false(mesh.CanCollide)
      assert.is_false(mesh.CanTouch)
      assert.is_false(mesh.CanQuery)
      assert.is_false(mesh.PhysicsActive)
    end
    assert_parked(cannon, "cannon")
    local torpedo = fire("b", "torpedo", 20)
    s.tick(1.3)
    assert_parked(torpedo, "torpedo")
    assert.are.equal(0, s.combatHud:get_debug_snapshot().vfx.activeEffectCount)
    assert.is_true(cannon == fire("c", "cannon", 30))
    s.hooks.onAreaChanged(s.runtime, {})
    assert.is_true(torpedo == fire("d", "torpedo", 40))
    assert.is_true(s.combatHud:get_debug_snapshot().vfx.projectiles["d:1"].hasTrail)
    s.tick(1.3)
    s.tick(15)
    assert.is_true(cannon._destroyed)
    assert.is_true(torpedo._destroyed)

    local idle = fire("e", "cannon", 50)
    s.hooks.onAreaChanged(s.runtime, {})
    local live = fire("f", "torpedo", 60)
    s.combatHud:stop()
    assert.is_true(idle._destroyed)
    assert.is_true(live._destroyed)
    local view = s.combatHud:get_debug_snapshot().vfx
    assert.are.same({ 6, 6, 0, 0 }, {
      view.stats.spawnedProjectiles, view.stats.removedProjectiles, view.activeProjectileCount, view.activeEffectCount,
    })
  end)

  it("停局断开心跳后弹体连续两次销毁失败，解除挂接并在停局内完成回收", function()
    local s = make_scene()
    local env = setmetatable({ require = function() return s end }, { __index = s.env })
    assert(loadfile("tools/e2e/m2_load_client.lua", "t", env))()
    s.hooks.onAreaChanged(s.runtime, { c = make_area_salvo("c", s.state.serverNow, { 1 }) })
    local root = assert(s.world:FindFirstChild("弹体_cannon_1"))
    local destroy, calls = root.Destroy, 0
    function root:Destroy()
      calls = calls + 1
      if calls <= 2 then error("暂时无法销毁") end
      destroy(self)
    end
    s.hooks.onStop(s.runtime)
    assert.is_true(root._destroyed)
    assert.is_nil(root.Parent)
    s.hooks.onStop(s.runtime)
    assert.equal(3, calls)
    local closed = s.loadView.stop()
    assert.matches("spawned=1 removed=1", closed)
    assert.matches("pendingDestroy=0", closed)
    assert.matches("cleaned=true", closed)
  end)

  it("停局销毁持续失败时先脱离世界，重复停止只处理剩余实例", function()
    local s = make_scene()
    s.hooks.onAreaChanged(s.runtime, { c = make_area_salvo("c", s.state.serverNow, { 1 }) })
    local root = assert(s.world:FindFirstChild("弹体_cannon_1"))
    local destroy = root.Destroy
    function root:Destroy() error("暂时无法销毁") end
    s.hooks.onStop(s.runtime)
    assert.is_nil(root.Parent)
    assert.is_false(root._destroyed)
    assert.equal(1, s.combatHud:get_debug_snapshot().vfx.pendingDestroy)
    root.Destroy = destroy
    s.hooks.onStop(s.runtime)
    assert.is_true(root._destroyed)
    local closed = s.combatHud:get_debug_snapshot().vfx
    assert.equal(0, closed.pendingDestroy)
    assert.equal(1, closed.stats.removedProjectiles)
  end)

  it("弹体闲置到期或换船时销毁失败，清场须等下次心跳真正移除残留实例", function()
    for _, recycle in ipairs({ "idle", "change" }) do
      local s = make_scene()
      local env = setmetatable({ require = function() return s end }, { __index = s.env })
      assert(loadfile("tools/e2e/m2_load_client.lua", "t", env))()
      s.hooks.onAreaChanged(s.runtime, { c = make_area_salvo("c", s.state.serverNow, { 1 }) })
      local root = assert(s.world:FindFirstChild("弹体_cannon_1"))
      local destroy = root.Destroy
      function root:Destroy()
        self.Destroy = destroy
        error("暂时无法销毁")
      end
      if recycle == "idle" then
        s.hooks.onAreaChanged(s.runtime, {})
        s.tick(14)
      else
        s.hooks.onCharacterRemoving(s.runtime)
      end
      assert.is_true(root.Parent == s.world)
      assert.matches("cleaned=false", s.loadView.read())
      s.tick(0.1)
      assert.is_true(root._destroyed)
      assert.matches("cleaned=true", s.loadView.stop())
    end
  end)

  it("小队仅有一艘远船在视野时也准备满阶双舰的首轮炮和雷，离场立即清空", function()
    local s = make_scene()
    s.apply_combat({ hullTier = 7 })
    s.hooks.onAreaChanged(s.runtime, {
      near = { kind = "ship", id = "near", position = vec(70, 0, 60), hp = 500, hullTier = 7 },
    })
    for _ = 1, 45 do s.tick(1 / 30) end
    local ready = s.combatHud:get_debug_snapshot().vfx
    assert.are.same({ 36, 4 }, { ready.idleCannon, ready.idleTorpedo })
    s.hooks.onCharacterRemoving(s.runtime)
    local cleared = s.combatHud:get_debug_snapshot().vfx
    assert.are.same({ 0, 0 }, { cleared.idleCannon, cleared.idleTorpedo })
    assert.is_nil(s.world:FindFirstChild("闲置弹体"))
  end)

  it("密集舰队航行期间按心跳预备一轮齐射，首发复用，散场后释放余量", function()
    local s = make_scene()
    s.apply_combat({ hullTier = 7 })
    local area = {}
    for i = 1, 3 do
      local id = "near-" .. i
      area[id] = { kind = "ship", id = id, position = vec(i, 0, 10), hullTier = 7, hp = 500 }
    end
    s.hooks.onAreaChanged(s.runtime, area)
    s.tick(1 / 30)
    local first = s.combatHud:get_debug_snapshot().vfx
    assert.are.equal(1, first.idleCannon + first.idleTorpedo)
    for _ = 2, 80 do s.tick(1 / 30) end
    s.tick(12)
    local ready = s.combatHud:get_debug_snapshot().vfx
    assert.are.same({ 72, 8, 0, 0 }, {
      ready.idleCannon, ready.idleTorpedo, ready.activeProjectileCount, ready.stats.spawnedProjectiles,
    })
    local nearby = area["near-1"]
    area["near-1"] = nil
    s.hooks.onAreaChanged(s.runtime, area)
    s.tick(1)
    area["near-1"] = nearby
    s.hooks.onAreaChanged(s.runtime, area)
    s.tick(1)
    assert.are.equal(80, s.combatHud:get_debug_snapshot().vfx.stats.createdProjectileRoots)
    area.fire = make_area_salvo("fire", s.state.serverNow, { 1, 2, 3 })
    s.hooks.onAreaChanged(s.runtime, area)
    local fired = s.combatHud:get_debug_snapshot().vfx
    assert.are.same({ 80, 3, 3 }, {
      fired.stats.createdProjectileRoots, fired.stats.reusedProjectileRoots, fired.stats.spawnedProjectiles,
    })
    s.hooks.onAreaChanged(s.runtime, {})
    s.tick(10.1)
    local done = s.combatHud:get_debug_snapshot().vfx
    assert.are.same({ 0, 0, 3 }, { done.idleCannon, done.idleTorpedo, done.stats.removedProjectiles })
    assert.is_nil(s.world:FindFirstChild("闲置弹体"))
  end)

  it("百船同输入的客户端弹体走完创建、更新、复用、换船与清空", function()
    local function replay()
      local s = make_scene()
      local function volley(tag)
        local objects = {
          target = { kind = "ship", id = "target", position = vec(80, 0, 80), hp = 500, maxHp = 500 },
        }
        for ship = 1, 100 do
          for _, weapon in ipairs({ "cannon", "torpedo" }) do
            local id = tag .. "-" .. ship .. "-" .. weapon
            local inFlight = {}
            for index = 1, weapon == "cannon" and 18 or 2 do inFlight[index] = index end
            local salvo = make_area_salvo(id, s.state.serverNow, inFlight)
            salvo.weapon, salvo.hullTier = weapon, 7
            salvo.voyageId = "fleet-" .. ship
            objects[id] = salvo
          end
        end
        return objects
      end
      local first = volley("first")
      s.hooks.onAreaChanged(s.runtime, first)
      local before = s.combatHud:get_debug_snapshot().vfx
      assert.are.equal(2000, before.activeProjectileCount)
      local start = before.projectiles["first-1-cannon:1"].position.z
      s.tick(0.25)
      local during = s.combatHud:get_debug_snapshot().vfx
      assert.is_true(during.projectiles["first-1-cannon:1"].position.z > start)
      assert.are.equal(2000, during.stats.updatedProjectiles)
      first.target = nil
      s.hooks.onAreaChanged(s.runtime, first)
      assert.are.equal(0, s.combatHud:get_debug_snapshot().vfx.nearbyHpBars)
      s.hooks.onAreaChanged(s.runtime, {})
      local idle = s.combatHud:get_debug_snapshot().vfx
      assert.are.same({ 1800, 200 }, { idle.idleCannon, idle.idleTorpedo })
      s.hooks.onAreaChanged(s.runtime, volley("second"))
      local active = s.combatHud:get_debug_snapshot().vfx
      assert.are.equal(2000, active.activeProjectileCount)
      assert.are.equal(2000, active.stats.createdProjectileRoots)
      assert.are.equal(2000, active.stats.reusedProjectileRoots)
      s.runtime.syncState.area = { version = 0, objects = {} }
      s.apply_combat({ hp = 500 }, { voyageId = "new-voyage" })
      s.tick(0.05)
      s.combatHud:stop()
      local done = s.combatHud:get_debug_snapshot().vfx
      assert.are.same({ 0, 0, 0, 0 }, {
        done.activeProjectileCount, done.idleCannon, done.idleTorpedo, done.activeEffectCount,
      })
      return { done.stats.createdProjectileRoots, done.stats.reusedProjectileRoots,
        done.stats.updatedProjectiles, done.stats.removedProjectiles }
    end
    local baseline = { 2000, 2000, 2000, 4000 }
    assert.are.same(baseline, replay())
    assert.are.same(baseline, replay())
  end)

  it("同包命中共用包首时刻判断护盾，跨过失效时刻的下一包正常爆炸", function()
    local s = make_scene()
    local now = s.state.serverNow
    local enemy = { kind = "ship", id = "enemy", position = vec(10, 0, 8), hp = 500, shieldUntil = now + 0.05 }
    local objects = { enemy = enemy }
    s.hooks.onAreaChanged(s.runtime, objects)
    s.world.GetServerTime = function()
      local time = now
      now = now + 0.1
      return time
    end
    for index = 1, 3 do
      s.hooks.onAreaChanged(s.runtime, objects, {
        salvoId = "shield", shotIndex = index, position = enemy.position, targetVoyageId = "enemy",
      }, index ~= 2, index ~= 1)
    end
    local stats = s.combatHud:get_debug_snapshot().vfx.stats
    assert.are.same({ 2, 1 }, { stats.shieldRipples, stats.impacts })
  end)

  it("远船池满后解绑的船模即使销毁失败也要脱离船体，停局回收所有实例", function()
    local s = make_scene()
    local ships, hulls, roots = {}, {}, {}
    for i = 1, 17 do
      local id = "remote" .. i
      hulls[i] = make_node("WorldUnit", {
        Name = constants.SHIP_UNIT_NAME_PREFIX .. id, Position = vec(60 + i, 0, 55), ModelVisible = true,
      })
      hulls[i].Parent = s.world
      ships[id] = { kind = "ship", id = id, hp = 500, hullTier = 7 }
    end
    s.hooks.onAreaChanged(s.runtime, ships)
    for i, hull in ipairs(hulls) do roots[i] = assert(hull:FindFirstChild("prefab_root")) end
    s.hooks.onAreaChanged(s.runtime, { remote17 = ships.remote17 })
    assert.equal(16, s.combatHud:get_debug_snapshot().vfx.idleShips)
    local root = roots[17]
    local destroy, failures = root.Destroy, 2
    function root:Destroy()
      if failures > 0 then
        failures = failures - 1
        error("暂时无法销毁")
      end
      destroy(self)
    end
    s.hooks.onAreaChanged(s.runtime, {})
    assert.is_true(hulls[17].ModelVisible)
    assert.is_false(root.Parent == hulls[17])
    assert.equal(1, s.combatHud:get_debug_snapshot().vfx.pendingDestroy)
    s.hooks.onStop(s.runtime)
    for _, model in ipairs(roots) do assert.is_true(model._destroyed) end
    local closed = s.combatHud:get_debug_snapshot().vfx
    assert.equal(0, closed.idleShips)
    assert.equal(0, closed.pendingDestroy)
    assert.equal(0, closed.activeRemoteShips)
  end)

  it("远船血条创建失败时，已绑定的静止船模仍阻止清场", function()
    local s = make_scene()
    local env = setmetatable({ require = function() return s end }, { __index = s.env })
    assert(loadfile("tools/e2e/m2_load_client.lua", "t", env))()
    s.env.game:GetService("SceneGui").CreateSceneNodeAtPosition = function() return nil end
    local hull = make_node("WorldUnit", {
      Name = constants.SHIP_UNIT_NAME_PREFIX .. "remote", Position = vec(65, 0, 55), ModelVisible = true,
    })
    hull.Parent = s.world
    s.hooks.onAreaChanged(s.runtime, { remote = { kind = "ship", id = "remote", hp = 500, hullTier = 7 } })
    assert.is_not_nil(hull:FindFirstChild("prefab_root"))
    assert.is_false(hull.ModelVisible)
    local live = s.loadView.read()
    assert.matches("bars=0", live)
    assert.matches("cleaned=false", live)
    assert.matches("activeRemoteShips=1", live)
    assert.equal(1, s.combatHud:get_debug_snapshot().vfx.activeRemoteShips)
    s.hooks.onStop(s.runtime)
    assert.is_true(hull.ModelVisible)
    local closed = s.loadView.stop()
    assert.matches("activeRemoteShips=0", closed)
    assert.matches("cleaned=true", closed)
  end)

  it("压测回收必须等闲置炮弹、鱼雷和远船全部释放", function()
    local s = make_scene()
    local env = setmetatable({ require = function() return s end }, { __index = s.env })
    assert(loadfile("tools/e2e/m2_load_client.lua", "t", env))()
    local cannon = make_area_salvo("c", s.state.serverNow, { 1 })
    local torpedo = make_area_salvo("t", s.state.serverNow, { 1 })
    torpedo.weapon = "torpedo"
    s.hooks.onAreaChanged(s.runtime, { c = cannon, t = torpedo })
    s.hooks.onAreaChanged(s.runtime, {})
    s.tick(3)
    local waiting = s.loadView.read()
    assert.matches("cleaned=false", waiting)
    assert.matches("idleCannon=1 idleTorpedo=1", waiting)
    local hull = make_node("WorldUnit", {
      Name = constants.SHIP_UNIT_NAME_PREFIX .. "remote", Position = vec(65, 0, 55), ModelVisible = true,
    })
    hull.Parent = s.world
    s.hooks.onAreaChanged(s.runtime, { remote = { kind = "ship", id = "remote", hp = 500, hullTier = 7 } })
    local model = assert(hull:FindFirstChild("prefab_root"))
    s.hooks.onAreaChanged(s.runtime, {})
    s.tick(8)
    local idle = s.loadView.read()
    assert.matches("idleCannon=0 idleTorpedo=0 idleShips=1", idle)
    assert.matches("cleaned=false", idle)
    s.tick(22.1)
    local closed = s.loadView.stop()
    assert.is_true(model._destroyed)
    assert.matches("idleCannon=0 idleTorpedo=0 idleShips=0", closed)
    assert.matches("cleaned=true", closed)
  end)

  it("样板负载客户端记录同包受击、飘字和回收前后的实例数", function()
    local s = make_scene()
    local env = setmetatable({ require = function() return s end }, { __index = s.env })
    assert(loadfile("tools/e2e/m2_load_client.lua", "t", env))()
    local target = { kind = "ship", id = "front", position = vec(0, 0, 8), hp = 500, maxHp = 500 }
    local objects = { front = target }
    s.hooks.onAreaChanged(s.runtime, objects, nil, true, true)
    s.tick(0.1)
    for index = 1, 2 do
      target.hp = target.hp - 40
      s.hooks.onAreaChanged(s.runtime, objects, {
        salvoId = "dual", shotIndex = index, targetVoyageId = "front", position = target.position, hp = target.hp,
      }, index == 1, index == 2)
    end
    s.tick(0.05)
    local line = s.loadView.read()
    assert.matches("maxPacketHits=2", line)
    assert.matches("sample=dual:1:front:460", line)
    assert.matches("latest=dual:2:front:420", line)
    assert.matches("damageTexts=2", line)
    assert.matches("cleaned=false", line)
    s.hooks.onAreaChanged(s.runtime, {}, nil, true, true)
    s.tick(3)
    assert.matches("cleaned=true", s.loadView.stop())
  end)

  it("同包双雷波及两船，逐目标飘字、逐弹爆炸，重复致死消息只播一次沉船", function()
    local s = make_scene()
    local objects = {}
    for _, id in ipairs({ "front", "wing" }) do
      local position = { x = id == "front" and 0 or 3, y = 0, z = 8 }
      objects[id] = { kind = "ship", id = id, position = position, hp = 500, maxHp = 500 }
    end
    local now = s.state.serverNow
    objects.dual = {
      kind = "salvo", id = "dual", voyageId = "v1", firedAt = now, duration = 3,
      weapon = "torpedo", ammo = "salted_fish", side = "bow", hullTier = 7, scale = 1, shipHeadingDeg = 0,
      origin = { x = 0.5, y = -0.5, z = 0 }, target = { x = 0.5, y = -0.5, z = 60 },
      inFlight = { 1, 2 }, radius = 2.5,
    }
    s.hooks.onAreaChanged(s.runtime, objects, nil, true, true)
    s.tick(0.2)
    local view = s.combatHud:get_debug_snapshot().vfx
    assert.is_near(0.5, view.projectiles["dual:1"].position.x, 1e-6)
    assert.is_near(-0.5, view.projectiles["dual:2"].position.x, 1e-6)
    assert.is_near(4, view.projectiles["dual:2"].position.z, 1e-6)
    objects.dual = nil
    objects.front.hp, objects.wing.hp = 0, 180
    local function hit(index, id, hp, first, last)
      s.hooks.onAreaChanged(s.runtime, objects, {
        salvoId = "dual", shotIndex = index, targetVoyageId = id, position = objects[id].position,
        hp = hp, deathId = hp == 0 and "sunk" or nil,
      }, first, last)
    end
    hit(1, "front", 180, true, false)
    hit(1, "wing", 180, false, false)
    hit(2, "front", 0, false, true)
    hit(2, "front", 0, true, true)
    s.tick(0.05)
    view = s.combatHud:get_debug_snapshot().vfx
    assert.are.same({ 0, 2, 3, 1, 1 }, {
      view.activeProjectileCount, view.stats.impacts, view.activeFloatCount,
      view.stats.sinkSounds, view.stats.duplicateHitsIgnored,
    })
  end)

  it("角色晚到或重建保留同一航次区域，重建后恢复剩余在飞弹与附近舰船表现", function()
    for _, repopulateWhileAbsent in ipairs({ false, true }) do
      local s = make_scene()
      local salvo = make_area_salvo("rebuild", 99.5, { 1, 2, 3 })
      local remote = {
        kind = "ship", id = "v2", position = { x = 60, y = 0, z = 55 },
        hp = 350, maxHp = 500, hullTier = 1, skin = "basic",
      }
      local objects = { rebuild = salvo, v2 = remote }
      local areaState = { version = 1, objects = objects }
      s.state.serverNow = 100
      s.runtime.syncState.area = areaState
      s.hooks.onAreaChanged(s.runtime, objects, nil)
      local d = s.combatHud:get_debug_snapshot()
      assert.are.equal(3, d.vfx.activeProjectileCount)
      assert.are.equal(1, d.vfx.nearbyHpBars)

      s.runtime.syncState.characterId = nil
      s.hooks.onCharacterRemoving(s.runtime)
      d = s.combatHud:get_debug_snapshot()
      assert.are.equal(0, d.vfx.activeProjectileCount)
      assert.are.equal(0, d.vfx.activeEffectCount)
      assert.are.equal(0, d.vfx.nearbyHpBars)
      assert.is_true(d.previewSubscriptionActive)

      if repopulateWhileAbsent then
        areaState.version = 2
        areaState.objects = {
          rebuild = make_area_salvo("rebuild", 99.5, { 1, 2, 3 }),
          v2 = remote,
        }
        s.hooks.onAreaChanged(s.runtime, areaState.objects, nil)
        d = s.combatHud:get_debug_snapshot()
        assert.are.equal(3, d.vfx.activeProjectileCount)
        assert.are.equal(1, d.vfx.nearbyHpBars)
      end

      s.runtime.syncState.characterId = "char-2"
      s.hooks.onBindPresentation(s.runtime, {
        action = "bind_presentation", entryId = "entry", voyageId = "v1",
        characterId = "char-2", shipPosition = s.snapshot.shipPosition, shipHeadingDeg = 0,
      }, {})
      s.tick(0.05)
      d = s.combatHud:get_debug_snapshot()
      assert.are.equal(3, d.vfx.activeProjectileCount)
      assert.are.equal(1, d.vfx.nearbyHpBars)
      assert.are.equal("350 / 500", find_scene_node(s.state, "hud_舰船血条"):FindFirstChild("label_生命").Text)
      for index = 1, 3 do
        assert.is_not_nil(d.vfx.projectiles["rebuild:" .. index])
      end
      s.combatHud:stop()
    end
  end)

  it("角色重建不重播已命中弹，复活进入新航次回收旧弹、旧区域表现并挂接晚到新船", function()
    local s = make_scene()
    local full = make_area_salvo("persist", 99.5, { 1, 2, 3 })
    local remote = {
      kind = "ship", id = "enemy2", position = { x = 60, y = 0, z = 55 },
      hp = 350, maxHp = 500, hullTier = 1, skin = "basic",
    }
    local areaState = { version = 1, objects = { persist = full, enemy2 = remote } }
    s.state.serverNow = 100
    s.runtime.syncState.area = areaState
    s.hooks.onAreaChanged(s.runtime, areaState.objects, nil)
    local hit = {
      salvoId = "persist", shotIndex = 1, targetVoyageId = "enemy2", hp = 350,
      position = { x = 60, y = 1, z = 55 },
    }
    local remaining = make_area_salvo("persist", 99.5, { 2, 3 })
    areaState.version = 2
    areaState.objects = { persist = remaining, enemy2 = remote }
    s.hooks.onAreaChanged(s.runtime, areaState.objects, hit)
    local d = s.combatHud:get_debug_snapshot()
    assert.are.equal(2, d.vfx.activeProjectileCount)
    assert.are.equal(1, d.vfx.stats.impacts)
    assert.is_nil(d.vfx.projectiles["persist:1"])

    s.runtime.syncState.characterId = nil
    s.hooks.onCharacterRemoving(s.runtime)
    s.runtime.syncState.characterId = "char-2"
    s.hooks.onBindPresentation(s.runtime, {
      action = "bind_presentation", entryId = "entry", voyageId = "v1",
      characterId = "char-2", shipPosition = s.snapshot.shipPosition, shipHeadingDeg = 0,
    }, {})
    s.tick(0.05)
    s.hooks.onWeaponReceipt(s.runtime, {
      weapon = "cannon", accepted = true, cooldownUntil = 105, salvo = full,
    })
    s.tick(0.05)
    d = s.combatHud:get_debug_snapshot()
    assert.are.equal(2, d.vfx.activeProjectileCount)
    assert.are.equal(1, d.vfx.stats.impacts)
    assert.is_nil(d.vfx.projectiles["persist:1"])
    assert.is_not_nil(d.vfx.projectiles["persist:2"])
    assert.is_not_nil(d.vfx.projectiles["persist:3"])

    -- 复活快照进入新航次时同步层先清空区域对象，HUD 同一拍回收旧画面。
    s.runtime.syncState.area = { version = 0, objects = {} }
    s.apply_combat({ hp = 500 }, { voyageId = "v2" })
    s.tick(0.05)
    d = s.combatHud:get_debug_snapshot()
    assert.are.equal(0, d.vfx.activeProjectileCount)
    assert.are.equal(0, d.vfx.activeEffectCount)
    assert.are.equal(0, d.vfx.nearbyHpBars)
    assert.is_nil(s.shipPresentation:get_bound_ship_unit())
    assert.is_true(s.hull.ModelVisible == nil or s.hull.ModelVisible ~= false)

    local newHull = make_node("WorldUnit", {
      Name = constants.SHIP_UNIT_NAME_PREFIX .. "v2", Position = vec(55, 0, 45), ModelVisible = true,
    })
    newHull.Parent = s.worldRoot
    s.tick(0.1)
    assert.are.equal(newHull, s.shipPresentation:get_bound_ship_unit())
    assert.are_not.equal(s.hull, s.shipPresentation:get_bound_ship_unit())
    assert.are.equal(0, s.combatHud:get_debug_snapshot().vfx.activeProjectileCount)
    s.combatHud:stop()
  end)

  it("满阶集中交火按目标汇总实际扣血，跨帧续击复用飘字，重复命中不累加", function()
    local s = make_scene()
    local objects = {}
    for index = 1, 32 do
      local id = "ship" .. index
      objects[id] = { kind = "ship", id = id, position = vec(index, 0, 8), hp = 2000, maxHp = 2000 }
    end
    s.hooks.onAreaChanged(s.runtime, objects, nil, true, true)
    s.tick(0.1)
    for shot = 1, 18 do
      for index = 1, 32 do
        local ship = objects["ship" .. index]
        ship.hp = ship.hp - (index == 1 and 40 or 50)
        local hit = {
          salvoId = "broadside" .. index, shotIndex = shot, targetVoyageId = ship.id,
          position = ship.position, hp = ship.hp,
        }
        s.hooks.onAreaChanged(s.runtime, objects, hit, index == 1, index == 32)
        if index == 32 then s.hooks.onAreaChanged(s.runtime, objects, hit, true, true) end
      end
      if shot % 6 == 0 then s.tick(0.1) end
    end
    local view = s.combatHud:get_debug_snapshot().vfx
    assert.are.equal(32, view.stats.damageTexts)
    assert.are.equal(32, view.activeFloatCount)
    assert.are.equal(32, view.activeEffectCount)
    assert.are.equal(18, view.stats.duplicateHitsIgnored)
    local damage = {}
    for _, label in ipairs(damage_labels(s.state)) do
      damage[label.Parent.Position.x] = label.Text
    end
    assert.are.equal("-720", damage[1])
    for index = 2, 32 do assert.are.equal("-900", damage[index]) end
    local created = #s.state.sceneNodes
    s.state.serverNow = s.state.serverNow + 1.2
    objects.ship1.position = vec(44, 2, 9)
    for index = 1, 2 do
      objects.ship1.hp = objects.ship1.hp - 40
      s.hooks.onAreaChanged(s.runtime, objects, {
        salvoId = "next", shotIndex = index, targetVoyageId = "ship1",
        position = objects.ship1.position, hp = objects.ship1.hp,
      }, index == 1, index == 2)
    end
    s.tick(0)
    assert.are.equal(2, s.combatHud:get_debug_snapshot().vfx.activeFloatCount)
    assert.are.equal(created, #s.state.sceneNodes)
    local visible = {}
    for _, label in ipairs(damage_labels(s.state)) do
      local node = label.Parent
      if node.Visible then
        assert.is_true(label.Visible)
        assert.are.equal("-40", label.Text)
        assert.is_near(0, (node.Position - vec(44, 5.1, 9)).Magnitude, 1e-6)
        assert.are.equal(1, node.Opacity)
        assert.are.equal(16, label.Position.y)
        visible[#visible + 1] = label
      else
        assert.is_false(label.Visible)
      end
    end
    assert.are.equal(2, #visible)
    assert.is_false(rects_overlap(visible[1], visible[2]))
    s.tick(1.2)
    assert.are.equal(0, s.combatHud:get_debug_snapshot().vfx.activeFloatCount)
  end)

  it("成片飘字逐舰显示，闲置最多保留 32 组，清场等到最后一组销毁", function()
    local s = make_scene()
    local env = setmetatable({ require = function() return s end }, { __index = s.env })
    assert(loadfile("tools/e2e/m2_load_client.lua", "t", env))()
    local ships = {}
    for i = 1, 33 do
      local id = "ship" .. i
      ships[id] = { kind = "ship", id = id, position = vec(i, 0, 8), hp = 500 }
    end
    s.hooks.onAreaChanged(s.runtime, ships)
    for i = 1, 33 do
      local ship = ships["ship" .. i]
      s.hooks.onAreaChanged(s.runtime, {}, {
        salvoId = "last" .. i, shotIndex = 1, targetVoyageId = ship.id, position = ship.position, hp = 460,
      }, i == 1, i == 33)
    end
    s.tick(0)
    assert.matches("floats=33", s.loadView.read())
    s.tick(1.2)
    assert.are.equal(32, #damage_labels(s.state))
    s.tick(1.65)
    local waiting = s.loadView.read()
    assert.matches("idleEffects=0", waiting)
    assert.matches("floats=0 bars=0", waiting)
    assert.matches("cleaned=false", waiting)
    assert.matches("idleFloats=32", waiting)
    s.tick(0.2)
    assert.are.equal(0, #damage_labels(s.state))
    assert.matches("cleaned=true", s.loadView.stop())
  end)

  local function hit_ship(s, ship, salvoId, hp)
    ship.hp = hp
    s.hooks.onAreaChanged(s.runtime, { [ship.id] = ship }, {
      salvoId = salvoId, shotIndex = 1, targetVoyageId = ship.id, position = ship.position, hp = hp,
    }, true, true)
    s.tick(0)
  end

  it("闲置飘字恢复透明度失败时销毁旧节点，同一心跳补建新目标的扣血", function()
    local s = make_scene()
    local first = { kind = "ship", id = "first", position = vec(1, 0, 8), hp = 500 }
    s.hooks.onAreaChanged(s.runtime, { first = first })
    hit_ship(s, first, "one", 460)
    local old = assert(damage_labels(s.state)[1]).Parent
    s.tick(1.2)
    assert.is_false(old.Visible)
    fail_setter_once(old, "Opacity")
    local nextShip = { kind = "ship", id = "next", position = vec(6, 0, 9), hp = 500 }
    s.hooks.onAreaChanged(s.runtime, { next = nextShip })
    hit_ship(s, nextShip, "two", 400)
    assert.is_true(old._destroyed)
    local labels = damage_labels(s.state)
    assert.are.equal(1, #labels)
    assert.are.equal("-100", labels[1].Text)
    assert.is_true(labels[1].Parent.Visible)
    assert.are.equal(6, labels[1].Parent.Position.x)
    assert.are.equal(1, labels[1].Parent.Opacity)
  end)

  it("到期隐藏失败的飘字立即销毁，同帧命中仍显示新伤害", function()
    local s = make_scene()
    local ship = { kind = "ship", id = "enemy", position = vec(5, 0, 8), hp = 500 }
    s.hooks.onAreaChanged(s.runtime, { enemy = ship })
    hit_ship(s, ship, "one", 460)
    local old = assert(damage_labels(s.state)[1]).Parent
    fail_setter_once(old, "Visible")
    s.state.serverNow = s.state.serverNow + 1.2
    hit_ship(s, ship, "two", 420)
    assert.is_true(old._destroyed)
    local labels = damage_labels(s.state)
    assert.are.equal(1, #labels)
    assert.are.equal("-40", labels[1].Text)
  end)

  it("换船清空闲置飘字，销毁失败由心跳重试，新航次的闲置飘字由停局收回", function()
    local s = make_scene()
    local env = setmetatable({ require = function() return s end }, { __index = s.env })
    assert(loadfile("tools/e2e/m2_load_client.lua", "t", env))()
    local ship = { kind = "ship", id = "enemy", position = vec(5, 0, 8), hp = 500 }
    s.hooks.onAreaChanged(s.runtime, { enemy = ship })
    hit_ship(s, ship, "before", 460)
    local old = assert(damage_labels(s.state)[1]).Parent
    s.tick(1.2)
    assert.matches("idleFloats=1", s.loadView.read())
    local destroy = old.Destroy
    function old:Destroy()
      self.Destroy = destroy
      error("暂时无法销毁")
    end
    s.snapshot.voyageId = "next"
    s.hooks.onAreaChanged(s.runtime, {})
    local waiting = s.loadView.read()
    assert.matches("idleFloats=0", waiting)
    assert.matches("pendingDestroy=1", waiting)
    assert.matches("cleaned=false", waiting)
    s.tick(0.05)
    assert.is_true(old._destroyed)
    assert.matches("cleaned=true", s.loadView.read())
    s.hooks.onAreaChanged(s.runtime, { enemy = ship })
    hit_ship(s, ship, "after", 400)
    local label = assert(damage_labels(s.state)[1])
    assert.are.equal("-60", label.Text)
    s.tick(1.2)
    assert.matches("idleFloats=1", s.loadView.read())
    s.hooks.onStop(s.runtime)
    assert.is_true(label._destroyed)
    assert.matches("cleaned=true", s.loadView.stop())
  end)

  it("密集命中同船最多叠两层爆炸，不遮挡其他受击船，逐弹记录仍完整", function()
    local s = make_scene()
    local function impact(target, index)
      s.hooks.onAreaChanged(s.runtime, {}, {
        salvoId = "barrage", shotIndex = index, targetVoyageId = target, position = vec(index, 0, 8),
      })
    end
    for i = 1, 18 do impact("front", i) end
    impact("wing", 19)
    local vfx = s.combatHud:get_debug_snapshot().vfx
    assert.are.same({ 19, 3 }, { vfx.stats.impacts, vfx.activeEffectCount })
    local positions = {}
    for _, node in ipairs(s.world:GetChildren()) do
      if node.Name:match("^fx_vfx_hit_explosion") then positions[node.Position.x] = true end
    end
    assert.are.same({ [1] = true, [2] = true, [19] = true }, positions)
    s.tick(0.9)
    impact("front", 20)
    assert.are.equal(1, s.combatHud:get_debug_snapshot().vfx.activeEffectCount)
    s.hooks.onCharacterRemoving(s.runtime)
    impact("front", 21)
    impact("front", 22)
    assert.are.equal(2, s.combatHud:get_debug_snapshot().vfx.activeEffectCount)
  end)

  it("爆炸在新命中点重播，闲置时隐藏，清场回执等到实例销毁", function()
    local s = make_scene()
    local env = setmetatable({ require = function() return s end }, { __index = s.env })
    assert(loadfile("tools/e2e/m2_load_client.lua", "t", env))()
    local function impact(id, x)
      s.hooks.onAreaChanged(s.runtime, {}, {
        salvoId = id, shotIndex = 1, targetVoyageId = "enemy", position = vec(x, 0, 8),
      })
    end
    impact("one", 10)
    local fx
    for _, unit in ipairs(s.world:GetDescendants()) do
      if unit.Name:match("^fx_vfx_hit_explosion") then fx = unit end
    end
    assert.is_not_nil(fx)
    assert.are.equal(0, fx.Duration)
    s.tick(1)
    assert.is_false(fx.Visible)
    assert.matches("idleEffects=1", s.loadView.read())
    assert.matches("cleaned=false", s.loadView.read())
    impact("two", 20)
    assert.are.equal(1, fx.restarts)
    assert.is_true(fx.Visible)
    assert.are.equal(20, fx.Position.x)
    assert.matches("idleEffects=0", s.loadView.read())
    s.tick(1)
    s.tick(1.9)
    assert.is_true(fx._destroyed)
    assert.matches("cleaned=true", s.loadView.stop())
  end)

  it("密集落水不挤占有效命中爆炸，特效到期后可再次显示并随离场清空", function()
    local s = make_scene()
    local objects, hits = {}, {}
    for index = 1, 32 do
      local id = "ship" .. index
      objects[id] = { kind = "ship", id = id, position = vec(index, 0, 8), hp = 500, maxHp = 500 }
      local salvo = make_area_salvo("volley" .. index, s.state.serverNow, {})
      salvo.voyageId = "ship" .. (index % 32 + 1)
      salvo.hullTier = 7
      for shot = 1, 18 do
        salvo.inFlight[shot] = shot
        local hit = { salvoId = salvo.id, shotIndex = shot, position = salvo.target }
        if shot == 18 then
          hit.targetVoyageId, hit.position, hit.hp = id, objects[id].position, 460
        end
        hits[#hits + 1] = hit
      end
      objects[salvo.id] = salvo
    end
    s.hooks.onAreaChanged(s.runtime, objects, nil, true, true)
    s.tick(0.1)
    local view = s.combatHud:get_debug_snapshot().vfx
    assert.are.equal(576, view.activeProjectileCount)
    assert.are.equal(20, view.activeEffectCount)
    for index = 1, 32 do
      objects["volley" .. index] = nil
      objects["ship" .. index].hp = 460
    end
    for i, hit in ipairs(hits) do
      s.hooks.onAreaChanged(s.runtime, objects, hit, i == 1, i == #hits)
    end
    s.tick(0.1)
    view = s.combatHud:get_debug_snapshot().vfx
    assert.are.equal(0, view.activeProjectileCount)
    assert.are.equal(32, view.activeFloatCount)
    assert.are.equal(72, view.activeEffectCount)
    assert.are.equal(20, view.stats.muzzleFlashes)
    assert.are.equal(20, view.stats.waterSplashes)
    local explosions = {}
    for _, unit in ipairs(s.world:GetDescendants()) do
      if unit.Name:match("^fx_vfx_hit_explosion") then explosions[unit.Position.x] = true end
    end
    for index = 1, 32 do assert.is_true(explosions[index]) end
    s.tick(1)
    assert.are.equal(0, s.combatHud:get_debug_snapshot().vfx.activeEffectCount)
    s.hooks.onAreaChanged(s.runtime, objects, { salvoId = "next", shotIndex = 1, position = vec(1, 0, 8) }, true, true)
    assert.are.equal(1, s.combatHud:get_debug_snapshot().vfx.activeEffectCount)
    s.hooks.onCharacterRemoving(s.runtime)
    assert.are.equal(0, s.combatHud:get_debug_snapshot().vfx.activeEffectCount)
  end)
end)
