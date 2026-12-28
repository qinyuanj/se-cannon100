local signal = require("tests.support.ordered_signal")
local constants = require("common.core.constants")
local skill_view = require("client.rules.skill_view")

local vec = function(x, y)
  return { x = x or 0, y = y or 0 }
end

local function screen_position(node)
  if not node or not node.Parent or type(node.Parent.Kind) ~= "string"
    or not node.Parent.Kind:match("^EUI") then
    return node and node.Position or vec(0, 0)
  end
  local parent = node.Parent
  local parentPosition = screen_position(parent)
  local parentAnchor = parent.Anchor or vec(0, 0)
  return vec(
    parentPosition.x - parent.Size.x * parentAnchor.x + node.Position.x,
    parentPosition.y - parent.Size.y * parentAnchor.y + node.Position.y
  )
end

local function node_rect(node)
  local position = screen_position(node)
  local anchor = node.Anchor or vec(0.5, 0.5)
  local left = position.x - node.Size.x * anchor.x
  local bottom = position.y - node.Size.y * anchor.y
  return {
    left = left,
    bottom = bottom,
    right = left + node.Size.x,
    top = bottom + node.Size.y,
    center = vec(left + node.Size.x * 0.5, bottom + node.Size.y * 0.5),
  }
end

local function rects_overlap(a, b)
  return a.left < b.right and a.right > b.left and a.bottom < b.top and a.top > b.bottom
end

local function make_node(kind, props)
  local node = {}
  for key, value in pairs(props or {}) do
    if key ~= "Parent" then
      node[key] = value
    end
  end
  node.Kind = kind
  node._children = {}
  node._destroyed = false
  node.OnTouchBegan = signal()
  node.OnTouchMoved = signal()
  node.OnTouchEnded = signal()
  node.OnClicked = signal()
  node.Destroying = signal()
  node.AncestryChanged = signal()
  node.Anchor = node.Anchor or (kind:match("^EUI") and vec(0.5, 0.5) or vec(0, 0))
  node.Position = node.Position or vec(0, 0)
  node.Size = node.Size or vec(0, 0)

  local methods = {}
  function methods.GetChildren(target)
    local list = {}
    for _, child in ipairs(target._children) do
      if not child._destroyed then
        list[#list + 1] = child
      end
    end
    return list
  end
  function methods.FindFirstChild(target, name, recursive)
    for _, child in ipairs(target._children) do
      if not child._destroyed and child.Name == name then
        return child
      end
    end
    if recursive then
      for _, child in ipairs(target._children) do
        if not child._destroyed then
          local found = child:FindFirstChild(name, true)
          if found then
            return found
          end
        end
      end
    end
    return nil
  end
  function methods.RemoveFromParent(target)
    local parent = rawget(target, "Parent")
    if parent and parent._children then
      for index, child in ipairs(parent._children) do
        if child == target then
          table.remove(parent._children, index)
          break
        end
      end
    end
    rawset(target, "Parent", nil)
  end
  function methods.HitTest(target, point)
    if target._destroyed or target.Visible == false or not point then
      return false
    end
    local rect = node_rect(target)
    return point.x >= rect.left and point.x <= rect.right
      and point.y >= rect.bottom and point.y <= rect.top
  end
  function methods.GetWorldPosition(target)
    return screen_position(target)
  end
  function methods.Destroy(target)
    if target._destroyed then
      return
    end
    target.Destroying:Fire()
    target.AncestryChanged:Fire(target, nil)
    target:RemoveFromParent()
    local children = target:GetChildren()
    for _, child in ipairs(children) do
      child:Destroy()
    end
    target.Visible = false
    target._destroyed = true
  end

  setmetatable(node, {
    __index = methods,
    __newindex = function(target, key, value)
      if key == "Parent" then
        local old = rawget(target, "Parent")
        if old and old._children then
          for index, child in ipairs(old._children) do
            if child == target then
              table.remove(old._children, index)
              break
            end
          end
        end
        rawset(target, "Parent", value)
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

local function make_scene(options)
  options = options or {}
  local screenHeight = options.height or 1080
  local state = {
    serverNow = 100,
    shipActions = {},
    interrupts = 0,
    baseBlocked = false,
    baseCalls = { snapshots = 0, receipts = 0, heartbeats = 0, stops = 0, timeouts = 0 },
    lastOperationId = nil,
    failOnce = options.failOnce,
  }
  local screen = make_node("EUILayout", {
    Name = "EuiRoot",
    Anchor = vec(0, 0),
    Position = vec(0, 0),
    Size = vec(options.width or 1920, screenHeight),
    Visible = true,
  })
  local manager = {
    GetRootNode = function()
      return screen
    end,
    GetDeviceResolution = function()
      return screen.Size
    end,
  }
  local world = {
    GetServerTime = function()
      return state.serverNow
    end,
    CreateUnit = function(_, kind, props)
      if props.Name == state.failOnce then
        state.failOnce = nil
        return nil
      end
      return make_node(kind, props)
    end,
  }
  local services = {
    Players = { LocalPlayer = { PlayerGui = { EuiManager = manager } } },
    World = world,
    UserInputService = {
      ConvertUIToScreenPosition = function(_, point)
        return vec(point.x * 0.5, (screenHeight - point.y) * 0.5)
      end,
      ConvertScreenToUIPosition = function(_, point)
        return vec(point.x * 2, screenHeight - point.y * 2)
      end,
    },
  }
  local env = setmetatable({
    game = {
      GetService = function(_, name)
        return services[name]
      end,
      CreateUnit = function(_, kind, props)
        return world:CreateUnit(kind, props)
      end,
    },
    Vector2 = { New = vec },
    Color = {
      New = function(r, g, b, a)
        return { r = r, g = g, b = b, a = a }
      end,
    },
    Enums = {
      EUITextHorizontalAlignment = { Left = 0, Center = 1 },
      EUITextVerticalAlignment = { Center = 1 },
    },
  }, { __index = _G })
  env._G = env
  function env.require(name)
    if name:match("^client%.host%.") then
      return assert(loadfile(name:gsub("%.", "/") .. ".lua", "t", env))()
    end
    return require(name)
  end
  local panelModule = env.require("client.host.skill_panel")
  local panel = panelModule.create()
  local runtime = {
    elapsedSeconds = 0,
    send_ship_action = function(_, intent)
      state.shipActions[#state.shipActions + 1] = intent
      local operationId = "op:" .. tostring(#state.shipActions)
      state.lastOperationId = operationId
      return {
        type = "ship_action",
        operationId = operationId,
        action = intent.action,
        choiceNumber = intent.choiceNumber,
        skillId = intent.skillId,
      }
    end,
  }
  local baseHooks = {
    onSnapshotApplied = function()
      state.baseCalls.snapshots = state.baseCalls.snapshots + 1
    end,
    onInputInterrupted = function()
      state.interrupts = state.interrupts + 1
    end,
    isWeaponInputBlocked = function(point)
      state.lastBlockedPoint = point
      return state.baseBlocked == true
    end,
    onWeaponReceipt = function()
      state.baseCalls.receipts = state.baseCalls.receipts + 1
    end,
    onHeartbeat = function()
      state.baseCalls.heartbeats = state.baseCalls.heartbeats + 1
    end,
    onSyncStatusChanged = function() end,
    onStop = function()
      state.baseCalls.stops = state.baseCalls.stops + 1
    end,
    onWeaponTimeout = function()
      state.baseCalls.timeouts = state.baseCalls.timeouts + 1
    end,
  }
  local hooks = panelModule.compose_runtime_hooks(panel, baseHooks)
  runtime.hooks = hooks

  local function tick(seconds)
    local delta = seconds or 0
    state.serverNow = state.serverNow + delta
    runtime.elapsedSeconds = runtime.elapsedSeconds + delta
    hooks.onHeartbeat(runtime, delta, runtime.elapsedSeconds)
  end
  local function resize(width, height)
    screen.Size = vec(width, height)
    screenHeight = height
    tick(0)
  end

  return {
    state = state,
    screen = screen,
    world = world,
    runtime = runtime,
    panel = panel,
    hooks = hooks,
    baseHooks = baseHooks,
    tick = tick,
    resize = resize,
  }
end

local function make_snapshot(options)
  options = options or {}
  local growthValue = options.growth or {
    level = 1,
    experience = 0,
    balance = 0,
    skills = {},
    choices = { 1, 10, 23 },
    pendingChoices = 1,
  }
  local skills = growthValue.skills or {}
  local level = growthValue.level
  return {
    entryId = options.entryId or "entry-1",
    voyageId = options.voyageId or "voyage-1",
    connectionEpoch = options.connectionEpoch or 1,
    snapshotVersion = options.snapshotVersion or 1,
    recoveryStatus = options.recoveryStatus or constants.RECOVERY_STATUS.READY,
    controllable = options.controllable == true,
    combat = {
      hp = options.hp or 500,
      maxHp = options.maxHp or 500,
      cooldowns = options.cooldowns or {},
      death = options.death,
      sealedUntil = options.sealedUntil,
      growth = {
        level = level,
        experience = growthValue.experience,
        balance = growthValue.balance or 0,
        skills = skills,
        choices = growthValue.choices or {},
        pendingChoices = growthValue.pendingChoices or math.max(0, level - #skills),
      },
    },
  }
end

local function assert_inside_screen(entry, width, height)
  assert.is_not_nil(entry.center, entry.name)
  assert.is_true(entry.center.x >= -0.001, entry.name)
  assert.is_true(entry.center.y >= -0.001, entry.name)
  assert.is_true(entry.center.x <= width + 0.001, entry.name)
  assert.is_true(entry.center.y <= height + 0.001, entry.name)
end

local function device_to_ui(point, screenHeight)
  return vec(point.x * 2, screenHeight - point.y * 2)
end

local function find_entry(interactables, name)
  for _, entry in ipairs(interactables.list) do
    if entry.name == name then
      return entry
    end
  end
  return nil
end

describe("M1 选卡 EUI 面板与宿主接线", function()
  it("第三张升阶卡显示双管鱼雷专图", function()
    local scene = make_scene()
    local snapshot = make_snapshot({ growth = {
      level = 12, experience = 0, choices = { 1, 26, 30 },
      skills = { 10, 19, 27, 20, 21, 28, 22, 23, 29, 24, 25 },
    } })
    scene.hooks.onSnapshotApplied(scene.runtime, snapshot)
    local icon = scene.screen:FindFirstChild("m1_skill_icon_3", true)
    assert.are.equal("custom://0h956cukmW36o5uMM", icon.Image)
  end)

  it("同手换肤刷新下一档生命，补选只剩一张时禁用旧格", function()
    local scene = make_scene()
    local first = make_snapshot()
    first.combat.skin = "skin_02"
    scene.hooks.onSnapshotApplied(scene.runtime, first)
    local text = scene.screen:FindFirstChild("m1_skill_description_3", true)
    assert.matches("最大生命 660", text.Text, 1, true)
    scene.hooks.onSnapshotApplied(scene.runtime, make_snapshot({ snapshotVersion = 2 }))
    assert.matches("最大生命 550", text.Text, 1, true)
    local last = make_snapshot({ snapshotVersion = 3, growth = {
      level = 24, experience = 0, choices = { 10 },
      skills = { 1, 2, 3, 4, 5, 6, 7, 8, 9, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32 },
    } })
    scene.hooks.onSnapshotApplied(scene.runtime, last)
    for index = 2, 3 do
      local button = scene.screen:FindFirstChild("m1_skill_choice_" .. index, true)
      assert.is_false(button.Visible)
      assert.is_true(button.Disabled)
      button.OnClicked:Fire()
    end
    assert.are.equal(0, #scene.state.shipActions)
  end)

  it("首选全屏展示三项候选并公开可点按位置，锁港、拦截操作且只发约定字段", function()
    local scene = make_scene()
    local panel = scene.panel
    local snapshot = make_snapshot({ controllable = false })
    scene.hooks.onSnapshotApplied(scene.runtime, snapshot)
    assert.are.equal(1, scene.state.baseCalls.snapshots)
    assert.is_true(panel.uiBuilt)
    assert.is_true(panel:is_open())
    assert.is_true(panel:locks_harbor())
    assert.is_false(panel:collapse())
    assert.is_true(panel:is_open())
    assert.is_true(scene.state.interrupts >= 1)
    assert.is_true(scene.hooks.isWeaponInputBlocked(vec(10, 10)))

    local backdrop = scene.screen:FindFirstChild("m1_skill_modal_backdrop", true)
    local card = scene.screen:FindFirstChild("m1_skill_panel", true)
    local header = scene.screen:FindFirstChild("m1_skill_header", true)
    local status = scene.screen:FindFirstChild("m1_skill_status", true)
    local learned = scene.screen:FindFirstChild("m1_skill_learned", true)
    local collapse = scene.screen:FindFirstChild("m1_skill_collapse_btn", true)
    local repair = scene.screen:FindFirstChild("m1_skill_repair_btn", true)
    assert.is_true(backdrop.Visible)
    assert.is_not_nil(card)
    assert.matches("Lv.1", header.Text, 1, true)
    assert.matches("0/100", header.Text, 1, true)
    assert.matches("余额 0", header.Text, 1, true)
    assert.matches("待选 1", header.Text, 1, true)
    assert.matches("港内首选", status.Text, 1, true)
    assert.are.equal("已学技能：无", learned.Text)
    assert.is_false(collapse.Visible)
    assert.is_false(repair.Visible)
    assert.is_true(repair.Disabled)

    local interactables = panel:get_interactables()
    assert.are.same({ x = 960, y = 540 }, interactables.screen)
    for index = 1, 3 do
      local entry = find_entry(interactables, "choice" .. tostring(index))
      assert.are.equal(interactables["choice" .. tostring(index)], entry)
      assert.are.equal(snapshot.combat.growth.choices[index], entry.skillId)
      assert.are.equal(skill_view.skill_meta(entry.skillId).name, entry.skillName)
      assert.is_true(entry.visible)
      assert.is_true(entry.enabled)
      assert.is_true(entry.available)
      assert_inside_screen(entry, interactables.screen.x, interactables.screen.y)
      local node = scene.screen:FindFirstChild("m1_skill_choice_" .. tostring(index), true)
      local uiPoint = device_to_ui(entry.center, 1080)
      assert.is_true(node:HitTest(uiPoint))
      assert.is_true(scene.hooks.isWeaponInputBlocked(uiPoint))
      assert.is_true(node.Visible)
      if index > 1 then
        local previous = scene.screen:FindFirstChild("m1_skill_choice_" .. tostring(index - 1), true)
        assert.is_false(rects_overlap(node_rect(previous), node_rect(node)))
      end
    end
    assert.are.equal(interactables.choice2.center, find_entry(interactables, "choice2").center)
    assert.is_false(interactables.collapse.visible)
    assert.is_false(interactables.collapse.available)
    assert.is_nil(interactables.collapse.center)
    assert.is_false(interactables.pending.available)
    assert.is_nil(interactables.pending.center)
    assert.is_false(interactables.repair.visible)
    assert.is_false(interactables.repair.available)
    assert.is_nil(interactables.repair.center)

    local choiceTwo = scene.screen:FindFirstChild("m1_skill_choice_2", true)
    choiceTwo.OnClicked:Fire()
    assert.are.same({
      { action = "choose_skill", choiceNumber = 1, skillId = 10 },
    }, scene.state.shipActions)
    choiceTwo.OnClicked:Fire()
    assert.are.equal(1, #scene.state.shipActions)
    assert.is_true(choiceTwo.Disabled)
    local opId = scene.state.lastOperationId
    assert.are.equal("op:1", opId)
    assert.is_false(panel:get_interactables().choice2.available)

    scene.hooks.onWeaponReceipt(scene.runtime, {
      operationId = opId, accepted = false, reason = "hidden_choice",
    })
    assert.are.equal(1, scene.state.baseCalls.receipts)
    local feedback = scene.screen:FindFirstChild("m1_skill_feedback", true)
    assert.is_true(feedback.Visible)
    assert.are.equal("该技能不在本次候选中", feedback.Text)
    assert.is_false(choiceTwo.Disabled)
    assert.is_true(choiceTwo.TouchEnabled)
    choiceTwo.OnClicked:Fire()
    assert.are.equal(2, #scene.state.shipActions)

    scene.hooks.onWeaponReceipt(scene.runtime, {
      operationId = "op:2", accepted = true,
    })
    assert.is_true(panel:is_open())
    assert.is_true(choiceTwo.Disabled)
    local chosen = make_snapshot({
      growth = {
        level = 1, experience = 0, balance = 0,
        skills = { 10 }, choices = {}, pendingChoices = 0,
      },
    })
    scene.hooks.onSnapshotApplied(scene.runtime, chosen)
    assert.is_false(panel:is_open())
    assert.is_false(backdrop.Visible)
    assert.is_true(repair.Visible)
    assert.is_false(repair.Disabled)
    local repairInteractable = panel:get_interactables().repair
    assert.is_true(repairInteractable.available)
    assert.is_not_nil(repairInteractable.center)
    local repairUi = device_to_ui(repairInteractable.center, 1080)
    assert.is_true(repair:HitTest(repairUi))
    assert.is_false(panel:locks_harbor())
  end)

  it("损管按钮只发 repair，冷却与拒绝可重试，死亡和恢复失败隐藏操作", function()
    local scene = make_scene()
    local panel = scene.panel
    local snapshot = make_snapshot({
      growth = {
        level = 2, experience = 0, balance = 0,
        skills = { 10, 19 }, choices = {}, pendingChoices = 0,
      },
      hp = 420,
      maxHp = 600,
    })
    scene.hooks.onSnapshotApplied(scene.runtime, snapshot)
    local repairButton = scene.screen:FindFirstChild("m1_skill_repair_btn", true)
    local repairState = scene.screen:FindFirstChild("m1_skill_repair_state", true)
    assert.is_true(repairButton.Visible)
    assert.is_false(repairButton.Disabled)
    assert.are.equal("就绪", repairState.Text)
    local repairInteractable = panel:get_interactables().repair
    assert.is_true(repairInteractable.available)
    assert.is_not_nil(repairInteractable.center)
    local repairPoint = device_to_ui(repairInteractable.center, 1080)
    assert.is_true(repairButton:HitTest(repairPoint))
    assert.is_true(scene.hooks.isWeaponInputBlocked(repairPoint))
    scene.state.baseBlocked = true
    assert.is_true(scene.hooks.isWeaponInputBlocked(vec(900, 500)))
    scene.state.baseBlocked = false
    assert.is_false(scene.hooks.isWeaponInputBlocked(vec(900, 500)))

    repairButton.OnClicked:Fire()
    assert.are.same({ { action = "repair" } }, scene.state.shipActions)
    repairButton.OnClicked:Fire()
    assert.are.equal(1, #scene.state.shipActions)
    scene.hooks.onWeaponReceipt(scene.runtime, {
      operationId = "op:1", accepted = false, reason = "cooldown",
    })
    local toast = scene.screen:FindFirstChild("m1_skill_feedback_toast", true)
    local toastLabel = scene.screen:FindFirstChild("m1_skill_feedback_toast_label", true)
    assert.is_true(toast.Visible)
    assert.are.equal("损管冷却中", toastLabel.Text)
    assert.is_false(repairButton.Disabled)
    repairButton.OnClicked:Fire()
    assert.are.equal(2, #scene.state.shipActions)

    scene.hooks.onWeaponReceipt(scene.runtime, {
      operationId = "op:2", accepted = true,
    })
    assert.is_true(repairButton.Disabled)
    assert.are.equal("处理中", repairState.Text)
    local cooling = make_snapshot({
      growth = {
        level = 2, experience = 0, balance = 0,
        skills = { 10, 19 }, choices = {}, pendingChoices = 0,
      },
      hp = 520,
      maxHp = 600,
      cooldowns = { repair = scene.state.serverNow + 60 },
      snapshotVersion = 2,
    })
    scene.hooks.onSnapshotApplied(scene.runtime, cooling)
    assert.is_true(repairButton.Disabled)
    assert.are.equal("60s", repairState.Text)
    local coolingRepair = panel:get_interactables().repair
    assert.is_false(coolingRepair.available)
    assert.is_not_nil(coolingRepair.center)
    scene.tick(1)
    assert.are.equal("59s", repairState.Text)
    scene.tick(59)
    assert.is_false(repairButton.Disabled)
    assert.are.equal("就绪", repairState.Text)
    local readyRepair = panel:get_interactables().repair
    assert.is_true(readyRepair.available)
    assert.is_not_nil(readyRepair.center)

    local ramSnapshot = make_snapshot({
      growth = {
        level = 2, experience = 0, balance = 0,
        skills = { 1, 10 }, choices = {}, pendingChoices = 0,
      },
      cooldowns = { ram = scene.state.serverNow + 2 },
      snapshotVersion = 3,
    })
    scene.hooks.onSnapshotApplied(scene.runtime, ramSnapshot)
    local passive = scene.screen:FindFirstChild("m1_skill_passive", true)
    assert.matches("撞击：冷却 2.0s", passive.Text, 1, true)
    scene.tick(2)
    assert.matches("撞击：就绪", passive.Text, 1, true)

    local dead = make_snapshot({
      hp = 0,
      death = { id = "death-1", reviveAt = scene.state.serverNow + 20 },
      growth = {
        level = 2, experience = 0, balance = 0,
        skills = { 10, 19 }, choices = {}, pendingChoices = 0,
      },
      snapshotVersion = 4,
    })
    scene.hooks.onSnapshotApplied(scene.runtime, dead)
    assert.is_false(repairButton.Visible)
    assert.is_false(panel:is_open())
    local deadRepair = panel:get_interactables().repair
    assert.is_false(deadRepair.available)
    assert.is_nil(deadRepair.center)
    scene.hooks.onSyncStatusChanged(scene.runtime, constants.RECOVERY_STATUS.FAILED, {})
    assert.is_false(repairButton.Visible)
  end)

  it("海上待选可收起且不阻断交战，待选入口可展开，新待选与重进自动恢复显示", function()
    local scene = make_scene()
    local panel = scene.panel
    local levelTwo = make_snapshot({
      growth = {
        level = 2, experience = 150, balance = 320,
        skills = { 10 }, choices = { 1, 2, 6 }, pendingChoices = 1,
      },
      hp = 520,
      maxHp = 600,
    })
    scene.hooks.onSnapshotApplied(scene.runtime, levelTwo)
    assert.is_true(panel:is_open())
    assert.is_false(panel:locks_harbor())
    local collapseButton = scene.screen:FindFirstChild("m1_skill_collapse_btn", true)
    assert.is_true(collapseButton.Visible)
    assert.is_false(collapseButton.Disabled)
    assert.is_true(collapseButton.TouchEnabled)
    collapseButton.OnClicked:Fire()
    assert.is_false(panel:is_open())
    local pendingButton = scene.screen:FindFirstChild("m1_skill_pending_btn", true)
    assert.is_true(pendingButton.Visible)
    assert.matches("待选 1 项", pendingButton.ButtonText, 1, true)
    local collapsedInteractables = panel:get_interactables()
    assert.is_true(collapsedInteractables.pending.available)
    assert.is_not_nil(collapsedInteractables.pending.center)
    local pendingPoint = device_to_ui(collapsedInteractables.pending.center, 1080)
    assert.is_true(pendingButton:HitTest(pendingPoint))
    assert.is_true(scene.hooks.isWeaponInputBlocked(pendingPoint))
    assert.is_false(scene.hooks.isWeaponInputBlocked(vec(960, 540)))
    local hiddenChoice = scene.screen:FindFirstChild("m1_skill_choice_1", true)
    hiddenChoice.OnClicked:Fire()
    assert.are.equal(0, #scene.state.shipActions)
    assert.is_false(panel:get_interactables().choice1.available)

    local sameHand = make_snapshot({
      growth = {
        level = 2, experience = 150, balance = 320,
        skills = { 10 }, choices = { 1, 2, 6 }, pendingChoices = 1,
      },
      cooldowns = { repair = 160 },
      snapshotVersion = 2,
    })
    scene.hooks.onSnapshotApplied(scene.runtime, sameHand)
    assert.is_false(panel:is_open())
    assert.is_false(panel:get_interactables().choice1.available)

    pendingButton.OnClicked:Fire()
    assert.is_true(panel:is_open())
    assert.is_false(pendingButton.Visible)
    local newHand = make_snapshot({
      growth = {
        level = 2, experience = 150, balance = 320,
        skills = { 10 }, choices = { 1, 6, 19 }, pendingChoices = 1,
      },
      snapshotVersion = 3,
    })
    scene.hooks.onSnapshotApplied(scene.runtime, newHand)
    assert.is_true(panel:is_open())

    scene.screen:FindFirstChild("m1_skill_choice_1", true).OnClicked:Fire()
    assert.are.equal(1, #scene.state.shipActions)
    assert.is_false(panel:get_interactables().choice1.available)
    panel:collapse()
    assert.is_false(panel:is_open())
    local reentry = make_snapshot({
      entryId = "entry-2",
      voyageId = "voyage-2",
      connectionEpoch = 2,
      growth = {
        level = 2, experience = 0, balance = 0,
        skills = { 10 }, choices = { 1, 2, 6 }, pendingChoices = 1,
      },
    })
    scene.hooks.onSnapshotApplied(scene.runtime, reentry)
    assert.is_true(panel:is_open())
    assert.is_true(panel:get_interactables().choice1.available)
  end)

  it("缩放重建坐标与可点按区域，创建中断可重试，停止后销毁节点并保留基础钩子", function()
    local scene = make_scene({ failOnce = "m1_skill_repair_btn" })
    local panel = scene.panel
    local snapshot = make_snapshot({
      growth = {
        level = 2, experience = 75.25, balance = 320,
        skills = { 10, 19 }, choices = {}, pendingChoices = 0,
      },
      hp = 520,
      maxHp = 600,
    })
    scene.hooks.onSnapshotApplied(scene.runtime, snapshot)
    assert.is_false(panel.uiBuilt)
    assert.is_true(panel:is_open() == false)
    assert.is_true(scene.hooks.isWeaponInputBlocked(vec(900, 500)) == false)
    scene.tick(0.05)
    assert.is_true(panel.uiBuilt)
    local originalCard = scene.screen:FindFirstChild("m1_skill_panel", true)
    assert.is_not_nil(originalCard)
    assert.matches("75.25/150", scene.screen:FindFirstChild("m1_skill_header", true).Text, 1, true)

    scene.resize(1280, 720)
    assert.is_true(panel.uiBuilt)
    assert.is_true(originalCard._destroyed)
    local resizedCard = scene.screen:FindFirstChild("m1_skill_panel", true)
    assert.are_not.equal(originalCard, resizedCard)
    assert.is_near(773.33, resizedCard.Size.x, 0.05)
    assert.is_near(460, resizedCard.Size.y, 0.05)
    local interactables = panel:get_interactables()
    assert.are.same({ x = 640, y = 360 }, interactables.screen)
    assert_inside_screen(interactables.repair, interactables.screen.x, interactables.screen.y)
    local repairButton = scene.screen:FindFirstChild("m1_skill_repair_btn", true)
    assert.is_true(repairButton:HitTest(device_to_ui(interactables.repair.center, 720)))

    scene.resize(800, 600)
    local smallCard = scene.screen:FindFirstChild("m1_skill_panel", true)
    assert.is_near(580, smallCard.Size.x, 0.05)
    assert.is_near(345, smallCard.Size.y, 0.05)
    local smallInteractables = panel:get_interactables()
    assert.are.same({ x = 400, y = 300 }, smallInteractables.screen)
    assert_inside_screen(smallInteractables.repair, smallInteractables.screen.x, smallInteractables.screen.y)
    assert.is_true(scene.screen:FindFirstChild("m1_skill_repair_btn", true):HitTest(
      device_to_ui(smallInteractables.repair.center, 600)
    ))

    local beforeStopRoot = scene.screen:FindFirstChild("m1_skill_root", true)
    scene.hooks.onStop(scene.runtime)
    assert.are.equal(1, scene.state.baseCalls.stops)
    assert.is_false(panel.uiBuilt)
    assert.is_true(beforeStopRoot._destroyed)
    assert.is_false(panel:is_open())
    assert.is_nil(scene.screen:FindFirstChild("m1_skill_root", true))
    assert.is_true(scene.state.baseCalls.heartbeats >= 2)
    assert.are.same({ x = 0, y = 0 }, panel:get_interactables().screen)
  end)
end)
