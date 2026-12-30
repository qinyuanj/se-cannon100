local skill_view = require("client.rules.skill_view")
local widgets = require("client.host.hud_widgets")
local set_button_enabled = require("client.host.set_button_enabled")
local hasAssets, assets = pcall(require, "data.CustomAsset")
local customImages = hasAssets and assets.image

local skill_panel = {}
local PanelMethods = {}
PanelMethods.__index = PanelMethods

local PANEL_IMAGE = "official://image/11017"
local CARD_IMAGE = "official://image/11082"
local BUTTON_IMAGE = "official://image/10047"
local BUTTON_PRESS_IMAGE = "official://image/10048"
local MAX_CHOICES = 3

local function safe_call(fn, ...)
  if type(fn) ~= "function" then
    return nil
  end
  local ok, result = pcall(fn, ...)
  if ok then
    return result
  end
  return nil
end

local function finite_number(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
end

local function shallow_copy_hooks(hooks)
  local copied = {}
  if type(hooks) == "table" then
    for key, value in pairs(hooks) do
      copied[key] = value
    end
  end
  return copied
end

local function disconnect_list(connections)
  if type(connections) ~= "table" then
    return
  end
  for index = #connections, 1, -1 do
    local connection = connections[index]
    if connection and connection.Disconnect then
      pcall(function()
        connection:Disconnect()
      end)
    end
    connections[index] = nil
  end
end

local function destroy_eui_node(node)
  if not node then
    return
  end
  safe_call(function()
    node.Visible = false
  end)
  safe_call(function()
    node:RemoveFromParent()
  end)
  safe_call(function()
    node:Destroy()
  end)
end

local function clamp(value, minimum, maximum)
  return math.max(minimum, math.min(maximum, value))
end

function skill_panel.create()
  local playersService = safe_call(function()
    return game:GetService("Players")
  end)
  local world = safe_call(function()
    return game:GetService("World")
  end)
  local panel = {
    playersService = playersService,
    world = world,
    inputService = nil,
    inputServiceResolved = false,
    colors = {
      white = Color.New(255, 255, 255, 255),
      text = Color.New(242, 247, 255, 255),
      muted = Color.New(180, 198, 215, 255),
      darkText = Color.New(13, 34, 54, 255),
      panel = Color.New(15, 38, 62, 238),
      backdrop = Color.New(5, 12, 22, 188),
      button = Color.New(255, 255, 255, 255),
      buttonPressed = Color.New(255, 210, 90, 255),
      buttonDisabled = Color.New(92, 111, 128, 235),
      gold = Color.New(255, 210, 90, 255),
      cyan = Color.New(110, 215, 255, 255),
      warning = Color.New(255, 155, 85, 255),
      danger = Color.New(255, 105, 95, 255),
      success = Color.New(125, 235, 165, 255),
      outline = Color.New(7, 17, 30, 235),
      toast = Color.New(20, 34, 50, 238),
    },
    viewState = skill_view.new({ customImages = customImages }),
    currentView = nil,
    runtimeInstance = nil,
    uiBuilt = false,
    stopped = false,
    destroying = false,
    invalidating = false,
    rootNode = nil,
    backdropNode = nil,
    cardNode = nil,
    headerLabel = nil,
    statusLabel = nil,
    learnedLabel = nil,
    passiveLabel = nil,
    feedbackLabel = nil,
    collapseButton = nil,
    pendingButton = nil,
    repairButton = nil,
    repairTitleLabel = nil,
    repairStateLabel = nil,
    feedbackToast = nil,
    feedbackToastLabel = nil,
    choiceWidgets = {},
    nodes = {},
    connections = {},
    layout = nil,
    screenWidth = 0,
    screenHeight = 0,
    lastNow = 0,
    lastRenderKey = nil,
  }
  return setmetatable(panel, PanelMethods)
end

function PanelMethods:_get_input_service()
  if not self.inputServiceResolved then
    self.inputServiceResolved = true
    self.inputService = safe_call(function()
      return game:GetService("UserInputService")
    end)
  end
  return self.inputService
end

function PanelMethods:_get_eui_manager()
  local localPlayer = self.playersService and self.playersService.LocalPlayer or nil
  return localPlayer and localPlayer.PlayerGui and localPlayer.PlayerGui.EuiManager or nil
end

function PanelMethods:_get_eui_root()
  local manager = self:_get_eui_manager()
  if not manager then
    return nil
  end
  local ok, root = pcall(manager.GetRootNode, manager)
  if ok then
    return root
  end
  return nil
end

function PanelMethods:_now(runtimeInstance)
  if self.world and type(self.world.GetServerTime) == "function" then
    local ok, serverNow = pcall(self.world.GetServerTime, self.world)
    if ok and finite_number(serverNow) then
      self.lastNow = serverNow
      return serverNow
    end
  end
  if runtimeInstance and finite_number(runtimeInstance.elapsedSeconds) then
    self.lastNow = runtimeInstance.elapsedSeconds
    return self.lastNow
  end
  return self.lastNow
end

function PanelMethods:_track(node)
  if node then
    self.nodes[#self.nodes + 1] = node
  end
  return node
end

function PanelMethods:_listen(signal, callback)
  if not signal or type(signal.Connect) ~= "function" then
    return
  end
  local ok, connection = pcall(function()
    return signal:Connect(callback)
  end)
  if ok and connection then
    self.connections[#self.connections + 1] = connection
  end
end

function PanelMethods:_create_unit(kind, props)
  local ok, node = pcall(function()
    if type(game.CreateUnit) == "function" then
      return game:CreateUnit(kind, props)
    elseif self.world and type(self.world.CreateUnit) == "function" then
      return self.world:CreateUnit(kind, props)
    end
    return nil
  end)
  if not ok or not node then
    return nil
  end
  return self:_track(node)
end

function PanelMethods:_create_label(parent, name, left, top, width, height, text, fontSize, align, color, parentHeight)
  return self:_create_unit("EUITextLabel", {
    Parent = parent,
    Name = name,
    Anchor = Vector2.New(0, 1),
    Position = Vector2.New(left, parentHeight - top),
    Size = Vector2.New(width, height),
    Text = text,
    TextColor = color or self.colors.text,
    TextHorizontalAlignment = align or Enums.EUITextHorizontalAlignment.Left,
    TextVerticalAlignment = Enums.EUITextVerticalAlignment.Center,
    OutlineEnabled = true,
    OutlineColor = self.colors.outline,
    OutlineWidth = 2,
    TextWrapped = true,
    TouchEnabled = false,
    FontSize = fontSize,
    Visible = true,
  })
end

function PanelMethods:_create_button(parent, name, left, top, width, height, text, fontSize, parentHeight, useCard)
  local image = useCard and CARD_IMAGE or BUTTON_IMAGE
  local props = {
    Parent = parent,
    Name = name,
    Anchor = Vector2.New(0, 1),
    Position = Vector2.New(left, parentHeight - top),
    Size = Vector2.New(width, height),
    ButtonText = text or "",
    NormalImage = image,
    PressImage = useCard and CARD_IMAGE or BUTTON_PRESS_IMAGE,
    DisableImage = image,
    ButtonNormalColor = useCard and Color.New(255, 240, 206, 255) or self.colors.button,
    ButtonPressColor = self.colors.buttonPressed,
    ButtonDisableColor = self.colors.buttonDisabled,
    ButtonTextColor = self.colors.darkText,
    ButtonTextFontSize = fontSize,
    TouchEnabled = true,
    SwallowTouchEnabled = true,
    Disabled = true,
    Visible = true,
  }
  if useCard then
    local stretch = widgets.nine_slice(width, height, 18)
    if stretch then
      props.StretchArea = stretch
      props.StretchAreaPercentEnabled = false
    end
  end
  return self:_create_unit("EUIButton", props)
end

function PanelMethods:_clear_refs()
  self.rootNode = nil
  self.backdropNode = nil
  self.cardNode = nil
  self.headerLabel = nil
  self.statusLabel = nil
  self.learnedLabel = nil
  self.passiveLabel = nil
  self.feedbackLabel = nil
  self.collapseButton = nil
  self.skillMount = nil
  self.pendingButton = nil
  self.repairButton = nil
  self.repairTitleLabel = nil
  self.repairStateLabel = nil
  self.feedbackToast = nil
  self.feedbackToastLabel = nil
  self.choiceWidgets = {}
  self.layout = nil
  self.screenWidth = 0
  self.screenHeight = 0
  self.lastRenderKey = nil
end

function PanelMethods:_invalidate_ui()
  if self.invalidating then
    return
  end
  self.invalidating = true
  disconnect_list(self.connections)
  self.connections = {}
  self.nodes = {}
  self:_clear_refs()
  self.uiBuilt = false
  self.invalidating = false
end

function PanelMethods:_destroy_ui()
  if self.destroying then
    return
  end
  self.destroying = true
  disconnect_list(self.connections)
  self.connections = {}
  for index = #self.nodes, 1, -1 do
    destroy_eui_node(self.nodes[index])
    self.nodes[index] = nil
  end
  self.nodes = {}
  self:_clear_refs()
  self.uiBuilt = false
  self.destroying = false
end

local function compute_layout(screenWidth, screenHeight)
  local scale = clamp(math.min(screenWidth / 1920, screenHeight / 1080), 0.5, 1.25)
  local margin = math.max(8, 16 * scale)
  local cardWidth = math.min(1160 * scale, screenWidth - margin * 2)
  local cardHeight = math.min(690 * scale, screenHeight - margin * 2)
  local padding = math.max(16, 36 * scale)
  local gap = math.max(8, 16 * scale)
  local choiceWidth = (cardWidth - padding * 2 - gap * 2) / MAX_CHOICES
  local collapseWidth = math.max(72, 112 * scale)
  local collapseHeight = math.max(34, 44 * scale)
  local headerCenterY = math.max(22, 40 * scale)
  local collapseLeft = cardWidth - padding - collapseWidth
  local radius = math.min(screenWidth * 0.078, screenHeight * 0.13)
  local repairSize = math.max(58, radius * 0.82)
  local repairCenterX = screenWidth - 5.05 * radius
  local repairCenterY = math.max(2 * radius, 36 + 156 + 30 + repairSize * 0.5)
  local pendingWidth = math.min(screenWidth - margin * 2, math.max(220, 300 * scale))
  local pendingHeight = math.max(44, 52 * scale)
  local toastWidth = math.min(screenWidth - margin * 2, math.max(300, 620 * scale))
  local toastHeight = math.max(36, 46 * scale)
  local pendingTop = math.max(10, 40 * scale)

  return {
    scale = scale,
    screenWidth = screenWidth,
    screenHeight = screenHeight,
    cardWidth = cardWidth,
    cardHeight = cardHeight,
    padding = padding,
    gap = gap,
    choiceWidth = choiceWidth,
    choiceTop = 146 * scale,
    choiceHeight = 325 * scale,
    collapseWidth = collapseWidth,
    collapseHeight = collapseHeight,
    collapseLeft = collapseLeft,
    headerCenterY = headerCenterY,
    headerHeight = math.max(24, 40 * scale),
    headerWidth = math.max(120, collapseLeft - padding - math.max(8, 14 * scale)),
    statusCenterY = math.max(48, 99 * scale),
    statusHeight = math.max(20, 28 * scale),
    learnedCenterY = 504 * scale,
    learnedHeight = math.max(22, 32 * scale),
    passiveCenterY = 555 * scale,
    passiveHeight = math.max(20, 28 * scale),
    feedbackCenterY = 621 * scale,
    feedbackHeight = math.max(22, 34 * scale),
    repairSize = repairSize,
    repairLeft = repairCenterX - repairSize * 0.5,
    repairTop = screenHeight - repairCenterY - repairSize * 0.5,
    pendingLeft = (screenWidth - pendingWidth) * 0.5,
    pendingTop = pendingTop,
    pendingWidth = pendingWidth,
    pendingHeight = pendingHeight,
    toastLeft = (screenWidth - toastWidth) * 0.5,
    toastTop = pendingTop + pendingHeight + math.max(6, 10 * scale),
    toastWidth = toastWidth,
    toastHeight = toastHeight,
    fontHeader = math.max(15, math.floor(28 * scale + 0.5)),
    fontBody = math.max(13, math.floor(20 * scale + 0.5)),
    fontSmall = math.max(12, math.floor(19 * scale + 0.5)),
    fontChoice = math.max(15, math.floor(28 * scale + 0.5)),
    fontButton = math.max(13, math.floor(19 * scale + 0.5)),
  }
end

local function build_standalone_buttons(self, root, layout, screenHeight)
  local pendingButton = self:_create_unit("EUIButton", {
    Parent = root,
    Name = "m1_skill_pending_btn",
    Anchor = Vector2.New(0, 1),
    Position = Vector2.New(layout.pendingLeft, screenHeight - layout.pendingTop),
    Size = Vector2.New(layout.pendingWidth, layout.pendingHeight),
    ButtonText = "待选 0 项 · 展开选卡",
    NormalImage = BUTTON_IMAGE,
    PressImage = BUTTON_PRESS_IMAGE,
    DisableImage = BUTTON_IMAGE,
    ButtonNormalColor = self.colors.gold,
    ButtonPressColor = self.colors.cyan,
    ButtonDisableColor = self.colors.buttonDisabled,
    ButtonTextColor = self.colors.darkText,
    ButtonTextFontSize = layout.fontButton,
    TouchEnabled = true,
    SwallowTouchEnabled = true,
    Disabled = true,
    Visible = false,
    LocalZOrder = 52,
  })
  if not pendingButton then
    self:_destroy_ui()
    return false
  end
  self.pendingButton = pendingButton
  local repairButton = self:_create_button(
    root,
    "m1_skill_repair_btn",
    layout.repairLeft,
    layout.repairTop,
    layout.repairSize,
    layout.repairSize,
    "",
    layout.fontButton,
    screenHeight
  )
  if not repairButton then
    self:_destroy_ui()
    return false
  end
  repairButton.LocalZOrder = 52
  self.repairButton = repairButton
  local repairTitle = self:_create_label(
    repairButton,
    "m1_skill_repair_title",
    0,
    layout.repairSize * 0.13,
    layout.repairSize,
    layout.repairSize * 0.38,
    "损管",
    layout.fontBody,
    Enums.EUITextHorizontalAlignment.Center,
    self.colors.darkText,
    layout.repairSize
  )
  local repairState = self:_create_label(
    repairButton,
    "m1_skill_repair_state",
    0,
    layout.repairSize * 0.50,
    layout.repairSize,
    layout.repairSize * 0.32,
    "未习得",
    layout.fontSmall,
    Enums.EUITextHorizontalAlignment.Center,
    self.colors.darkText,
    layout.repairSize
  )
  if not repairTitle or not repairState then
    self:_destroy_ui()
    return false
  end
  repairTitle.OutlineEnabled = false
  repairState.OutlineEnabled = false
  self.repairTitleLabel = repairTitle
  self.repairStateLabel = repairState
  return true
end

function PanelMethods:_ensure_ui()
  if self.stopped then
    return false
  end
  local manager = self:_get_eui_manager()
  local parentRoot = self:_get_eui_root()
  if not manager or not parentRoot then
    return false
  end
  local screen = safe_call(function()
    return manager.GetDeviceResolution(manager)
  end) or parentRoot.Size
  local screenWidth = screen and tonumber(screen.x) or nil
  local screenHeight = screen and tonumber(screen.y) or nil
  if not screenWidth or not screenHeight or screenWidth <= 0 or screenHeight <= 0 then
    return false
  end

  local mount = self.getSkillMount and self.getSkillMount()
  if self.uiBuilt then
    if self.rootNode and self.rootNode.Parent == nil then
      self:_invalidate_ui()
    elseif self.screenWidth == screenWidth and self.screenHeight == screenHeight and self.skillMount == mount then
      return true
    else
      self:_destroy_ui()
    end
  end

  local layout = compute_layout(screenWidth, screenHeight)
  self.layout = layout
  self.screenWidth = screenWidth
  self.screenHeight = screenHeight

  local root = self:_create_unit("EUILayout", {
    Parent = parentRoot,
    Name = "m1_skill_root",
    Anchor = Vector2.New(0, 0),
    Position = Vector2.New(0, 0),
    Size = Vector2.New(screenWidth, screenHeight),
    TouchEnabled = false,
    SwallowTouchEnabled = false,
    LocalZOrder = 20,
    Visible = false,
  })
  if not root then
    self:_destroy_ui()
    return false
  end
  self.rootNode = root
  self:_listen(root.Destroying, function()
    if self.rootNode == root and not self.destroying then
      self:_invalidate_ui()
    end
  end)

  local backdrop = self:_create_unit("EUIImage", {
    Parent = root,
    Name = "m1_skill_modal_backdrop",
    Anchor = Vector2.New(0, 0),
    Position = Vector2.New(0, 0),
    Size = Vector2.New(screenWidth, screenHeight),
    Image = PANEL_IMAGE,
    Color = self.colors.backdrop,
    Opacity = 0.55,
    TouchEnabled = true,
    SwallowTouchEnabled = true,
    LocalZOrder = 40,
    Visible = false,
  })
  if not backdrop then
    self:_destroy_ui()
    return false
  end
  self.backdropNode = backdrop
  self:_listen(backdrop.OnTouchBegan, function()
    self:_interrupt_input()
  end)

  local card = self:_create_unit("EUIImage", {
    Parent = root,
    LocalZOrder = 41,
    Name = "m1_skill_panel",
    Anchor = Vector2.New(0.5, 0.5),
    Position = Vector2.New(screenWidth * 0.5, screenHeight * 0.5),
    Size = Vector2.New(layout.cardWidth, layout.cardHeight),
    Image = PANEL_IMAGE,
    Color = self.colors.panel,
    TouchEnabled = true,
    SwallowTouchEnabled = true,
    Visible = false,
  })
  if not card then
    self:_destroy_ui()
    return false
  end
  self.cardNode = card
  self:_listen(card.OnTouchBegan, function()
    self:_interrupt_input()
  end)

  local cardHeight = layout.cardHeight
  self.headerLabel = self:_create_label(
    card,
    "m1_skill_header",
    layout.padding,
    layout.headerCenterY - layout.headerHeight * 0.5,
    layout.headerWidth,
    layout.headerHeight,
    "技能选择",
    layout.fontHeader,
    Enums.EUITextHorizontalAlignment.Left,
    self.colors.text,
    cardHeight
  )
  self.statusLabel = self:_create_label(
    card,
    "m1_skill_status",
    layout.padding,
    layout.statusCenterY - layout.statusHeight * 0.5,
    layout.cardWidth - layout.padding * 2,
    layout.statusHeight,
    "",
    layout.fontBody,
    Enums.EUITextHorizontalAlignment.Center,
    self.colors.cyan,
    cardHeight
  )
  self.learnedLabel = self:_create_label(
    card,
    "m1_skill_learned",
    layout.padding,
    layout.learnedCenterY - layout.learnedHeight * 0.5,
    layout.cardWidth - layout.padding * 2,
    layout.learnedHeight,
    "已学技能：无",
    layout.fontSmall,
    Enums.EUITextHorizontalAlignment.Left,
    self.colors.text,
    cardHeight
  )
  self.passiveLabel = self:_create_label(
    card,
    "m1_skill_passive",
    layout.padding,
    layout.passiveCenterY - layout.passiveHeight * 0.5,
    layout.cardWidth - layout.padding * 2,
    layout.passiveHeight,
    "",
    layout.fontSmall,
    Enums.EUITextHorizontalAlignment.Left,
    self.colors.gold,
    cardHeight
  )
  self.feedbackLabel = self:_create_label(
    card,
    "m1_skill_feedback",
    layout.padding,
    layout.feedbackCenterY - layout.feedbackHeight * 0.5,
    layout.cardWidth - layout.padding * 2,
    layout.feedbackHeight,
    "",
    layout.fontBody,
    Enums.EUITextHorizontalAlignment.Center,
    self.colors.warning,
    cardHeight
  )
  self.collapseButton = self:_create_button(
    card,
    "m1_skill_collapse_btn",
    layout.collapseLeft,
    layout.headerCenterY - layout.collapseHeight * 0.5,
    layout.collapseWidth,
    layout.collapseHeight,
    "收起",
    layout.fontButton,
    cardHeight
  )
  if not self.headerLabel or not self.statusLabel or not self.learnedLabel
    or not self.passiveLabel or not self.feedbackLabel
    or not self.collapseButton then
    self:_destroy_ui()
    return false
  end
  self:_listen(self.collapseButton.OnTouchBegan, function()
    self:_interrupt_input()
  end)
  self:_listen(self.collapseButton.OnClicked, function()
    self:_interrupt_input()
    self:collapse()
  end)

  for index = 1, MAX_CHOICES do
    local left = layout.padding + (index - 1) * (layout.choiceWidth + layout.gap)
    local button = self:_create_button(
      card,
      "m1_skill_choice_" .. tostring(index),
      left,
      layout.choiceTop,
      layout.choiceWidth,
      layout.choiceHeight,
      "",
      layout.fontChoice,
      cardHeight,
      true
    )
    if not button then
      self:_destroy_ui()
      return false
    end
    local iconSize = 86 * layout.scale
    local icon = self:_create_unit("EUIImage", {
      Parent = button, Name = "m1_skill_icon_" .. index, Anchor = Vector2.New(0.5, 0.5),
      Position = Vector2.New(layout.choiceWidth * 0.5, layout.choiceHeight * 0.76),
      Size = Vector2.New(iconSize, iconSize), TouchEnabled = false,
    })
    local label = self:_create_label(
      button, "m1_skill_choice_label_" .. index, 0, layout.choiceHeight * 0.40,
      layout.choiceWidth, layout.choiceHeight * 0.13, "", layout.fontChoice,
      Enums.EUITextHorizontalAlignment.Center, self.colors.darkText, layout.choiceHeight
    )
    local description = self:_create_label(
      button, "m1_skill_description_" .. index, layout.gap, layout.choiceHeight * 0.53,
      layout.choiceWidth - 2 * layout.gap, layout.choiceHeight * 0.30, "", layout.fontSmall,
      Enums.EUITextHorizontalAlignment.Center, self.colors.darkText, layout.choiceHeight
    )
    if not icon or not label or not description then
      self:_destroy_ui()
      return false
    end
    label.OutlineEnabled = false
    description.OutlineEnabled = false
    self.choiceWidgets[index] = { button = button, label = label, description = description, icon = icon }
    self:_listen(button.OnTouchBegan, function()
      self:_interrupt_input()
    end)
    self:_listen(button.OnClicked, function()
      self:_interrupt_input()
      self:request_choice(index)
    end)
  end

  self.skillMount = mount
  if mount then
    self.pendingButton, self.repairButton, self.repairStateLabel = mount.pending, mount.repair, mount.state
  elseif not build_standalone_buttons(self, root, layout, screenHeight) then
    return false
  end
  self:_listen(self.pendingButton.OnTouchBegan, function() self:_interrupt_input() end)
  self:_listen(self.pendingButton.OnClicked, function()
    self:_interrupt_input()
    self:expand()
  end)
  self:_listen(self.repairButton.OnTouchBegan, function() self:_interrupt_input() end)
  self:_listen(self.repairButton.OnClicked, function()
    self:_interrupt_input()
    self:request_repair()
  end)

  local toast = self:_create_unit("EUIImage", {
    Parent = root,
    Name = "m1_skill_feedback_toast",
    Anchor = Vector2.New(0, 1),
    Position = Vector2.New(layout.toastLeft, screenHeight - layout.toastTop),
    Size = Vector2.New(layout.toastWidth, layout.toastHeight),
    Image = PANEL_IMAGE,
    Color = self.colors.toast,
    TouchEnabled = false,
    SwallowTouchEnabled = false,
    LocalZOrder = 54,
    Visible = false,
  })
  if not toast then
    self:_destroy_ui()
    return false
  end
  self.feedbackToast = toast
  self.feedbackToastLabel = self:_create_label(
    toast,
    "m1_skill_feedback_toast_label",
    layout.padding * 0.5,
    layout.toastHeight * 0.12,
    layout.toastWidth - layout.padding,
    layout.toastHeight * 0.76,
    "",
    layout.fontBody,
    Enums.EUITextHorizontalAlignment.Center,
    self.colors.warning,
    layout.toastHeight
  )
  if not self.feedbackToastLabel then
    self:_destroy_ui()
    return false
  end

  self.lastRenderKey = nil
  self.uiBuilt = true
  return true
end

function PanelMethods:_refresh_view(now)
  local at = now or self:_now(self.runtimeInstance)
  local view = skill_view.project(self.viewState, at)
  self.currentView = view
  return view
end

local function choice_labels_key(view)
  local parts = {}
  for index = 1, MAX_CHOICES do
    local choice = view.choices[index]
    parts[index] = choice and table.concat({ tostring(choice.enabled), choice.skillId, choice.description }, ":") or "-"
  end
  return table.concat(parts, "|")
end

local function view_key(view)
  return table.concat({
    tostring(view.open),
    tostring(view.collapsed),
    tostring(view.ready),
    tostring(view.dead),
    tostring(view.firstChoice),
    tostring(view.needsPrompt),
    tostring(view.canCollapse),
    tostring(view.canChoose),
    tostring(view.canRepair),
    tostring(view.showRepair),
    tostring(view.level),
    view.experienceLabel,
    tostring(view.balance),
    tostring(view.pendingCount),
    view.statusLabel,
    view.learnedLabel,
    view.passiveLabel,
    view.repairLabel,
    view.feedback and (view.feedback.kind .. ":" .. view.feedback.text) or "",
    choice_labels_key(view),
  }, "||")
end

function PanelMethods:_render(view)
  view = view or self:_refresh_view()
  self.currentView = view
  if not self.uiBuilt then
    return view
  end
  local renderKey = view_key(view)
  if renderKey == self.lastRenderKey then
    return view
  end
  self.lastRenderKey = renderKey

  local rootVisible = view.open
    or (view.needsPrompt and view.collapsed)
    or view.showRepair
    or (view.feedback ~= nil and not view.open)
  if self.rootNode then
    self.rootNode.Visible = rootVisible
  end
  if self.backdropNode then
    self.backdropNode.Visible = view.open
    self.cardNode.Visible = view.open
  end

  if self.headerLabel then
    self.headerLabel.Text = string.format(
      "技能选择    Lv.%d    经验 %s    余额 %d 万贝里    待选 %d",
      view.level,
      view.experienceLabel,
      view.balance,
      view.pendingCount
    )
  end
  if self.statusLabel then
    self.statusLabel.Text = view.statusLabel
    self.statusLabel.TextColor = view.dead and self.colors.danger or self.colors.cyan
  end
  if self.learnedLabel then
    self.learnedLabel.Text = view.learnedLabel
  end
  if self.passiveLabel then
    self.passiveLabel.Text = view.passiveLabel
  end
  if self.feedbackLabel then
    self.feedbackLabel.Visible = view.open and view.feedback ~= nil
    if view.feedback then
      self.feedbackLabel.Text = view.feedback.text
      self.feedbackLabel.TextColor = view.feedback.kind == "success"
        and self.colors.success or self.colors.warning
    end
  end
  if self.collapseButton then
    self.collapseButton.Visible = view.open and view.canCollapse
    set_button_enabled(self.collapseButton, view.canCollapse)
    self.collapseButton.ButtonNormalColor = view.canCollapse and self.colors.button or self.colors.buttonDisabled
  end

  for index = 1, MAX_CHOICES do
    local widget = self.choiceWidgets[index]
    local choice = view.choices[index]
    local visible = view.open and choice ~= nil
    if widget and widget.button and widget.label then
      widget.button.Visible = visible
      widget.label.Visible = visible
      set_button_enabled(widget.button, visible and choice.enabled)
      if choice then
        widget.button.ButtonNormalColor = choice.enabled and self.colors.button or self.colors.buttonDisabled
        widget.icon.Image = choice.icon
        widget.label.Text = choice.name
        widget.description.Text = choice.description
      end
    end
  end

  if self.pendingButton then
    local visible = view.needsPrompt and view.collapsed and not view.open
    self.pendingButton.Visible = visible
    set_button_enabled(self.pendingButton, view.ready)
    if self.skillMount then
      self.skillMount.count.Text = tostring(view.pendingCount)
      self.skillMount.ram.Text = "撞击 · " .. view.ramLabel
      widgets.update_cooldown(self.skillMount.ring, view.repairCooldownRemaining, view.repairCooldownTotal)
    else
      self.pendingButton.ButtonText = view.pendingPrompt
    end
  end
  if self.repairButton then
    local visible = view.showRepair and not view.open
    self.repairButton.Visible = visible
    set_button_enabled(self.repairButton, view.canRepair)
    if self.skillMount then
      -- 挂载至主屏去套圈损管圆键时，本体保持纯白阻断 SE 级联乘黑，状态色改由底层环与图标承载。
      self.repairButton.ButtonNormalColor = self.colors.white
      if self.skillMount.repairRingBg then
        self.skillMount.repairRingBg.Color = view.canRepair
          and Color.New(43, 22, 11, 255) or Color.New(91, 67, 52, 255)
      end
      if self.skillMount.repairIcon then
        self.skillMount.repairIcon.Color = view.canRepair
          and self.colors.white or Color.New(182, 188, 198, 255)
      end
    else
      self.repairButton.ButtonNormalColor = view.canRepair and self.colors.cyan or self.colors.buttonDisabled
    end
    if self.repairTitleLabel then
      self.repairTitleLabel.Text = "损管"
    end
    if self.repairStateLabel then
      self.repairStateLabel.Text = view.repairLabel
      if self.skillMount then
        local showCenter = (not view.canRepair) or ((view.repairCooldownRemaining or 0) > 0.05)
        self.repairStateLabel.Visible = showCenter
      end
    end
  end
  if self.feedbackToast and self.feedbackToastLabel then
    local visible = view.feedback ~= nil and not view.open
    self.feedbackToast.Visible = visible
    if view.feedback then
      self.feedbackToastLabel.Text = view.feedback.text
      self.feedbackToastLabel.TextColor = view.feedback.kind == "success"
        and self.colors.success or self.colors.warning
    end
  end
  return view
end

function PanelMethods:_interrupt_input()
  if type(self.interruptInput) == "function" then
    safe_call(self.interruptInput)
  end
end

function PanelMethods:_bind_runtime(runtimeInstance)
  if runtimeInstance == nil then
    return
  end
  if self.runtimeInstance and self.runtimeInstance ~= runtimeInstance then
    skill_view.reset(self.viewState)
    self.currentView = nil
    self.lastRenderKey = nil
  end
  self.runtimeInstance = runtimeInstance
end

function PanelMethods:apply_snapshot(runtimeInstance, snapshot)
  if self.stopped then
    return self.currentView
  end
  local wasOpen = self:is_open()
  local oldRuntime = self.runtimeInstance
  self:_bind_runtime(runtimeInstance)
  local runtimeChanged = oldRuntime ~= nil and runtimeInstance ~= nil and oldRuntime ~= runtimeInstance
  local now = self:_now(runtimeInstance)
  local change = skill_view.apply_snapshot(self.viewState, snapshot, now)
  if runtimeChanged then
    change.scopeChanged = true
  end
  local view = self:_refresh_view(now)
  if view.open and (not wasOpen or change.scopeChanged or change.handChanged) then
    self:_interrupt_input()
  end
  self:_ensure_ui()
  return self:_render(view)
end

function PanelMethods:apply_recovery_status(runtimeInstance, recoveryStatus)
  if self.stopped then
    return self.currentView
  end
  local wasOpen = self:is_open()
  self:_bind_runtime(runtimeInstance)
  local now = self:_now(self.runtimeInstance)
  skill_view.set_recovery_status(self.viewState, recoveryStatus)
  local view = self:_refresh_view(now)
  if view.open and not wasOpen then
    self:_interrupt_input()
  end
  self:_ensure_ui()
  return self:_render(view)
end

function PanelMethods:handle_receipt(runtimeInstance, receipt)
  if self.stopped then
    return nil
  end
  self:_bind_runtime(runtimeInstance)
  local now = self:_now(self.runtimeInstance)
  local result = skill_view.handle_receipt(self.viewState, receipt, now)
  if result.action ~= "ignored" then
    local view = self:_refresh_view(now)
    self:_ensure_ui()
    self:_render(view)
  end
  return result
end

function PanelMethods:handle_timeout(runtimeInstance, operationId)
  if self.stopped then
    return nil
  end
  self:_bind_runtime(runtimeInstance)
  local now = self:_now(self.runtimeInstance)
  local result = skill_view.handle_timeout(self.viewState, operationId, now)
  if result.action == "timeout" then
    local view = self:_refresh_view(now)
    self:_ensure_ui()
    self:_render(view)
  end
  return result
end

function PanelMethods:_send_intent(decision)
  if not decision or decision.action ~= "send_ship_action" then
    return false, decision and decision.reason or "invalid_request"
  end
  local now = self:_now(self.runtimeInstance)
  local action = decision.intent.action
  local runtimeInstance = self.runtimeInstance
  if not runtimeInstance or type(runtimeInstance.send_ship_action) ~= "function" then
    skill_view.record_send_failure(self.viewState, action, "send_failed", now)
    self:_render(self:_refresh_view(now))
    return false, "send_failed"
  end
  local ok, result, why = pcall(runtimeInstance.send_ship_action, runtimeInstance, decision.intent)
  if not ok or result == nil or result == false then
    local normalized = not ok and "send_failed" or (why or "send_failed")
    skill_view.record_send_failure(self.viewState, action, normalized, now)
    self:_render(self:_refresh_view(now))
    return false, normalized
  end
  local record = skill_view.record_send(self.viewState, decision.intent, result, now)
  self:_render(self:_refresh_view(now))
  return record, why
end

function PanelMethods:request_choice(choiceIndex)
  if self.stopped then
    return false, "session_not_active"
  end
  local decision = skill_view.request_choice(
    self.viewState,
    choiceIndex,
    self:_now(self.runtimeInstance)
  )
  return self:_send_intent(decision)
end

function PanelMethods:request_repair()
  if self.stopped then
    return false, "session_not_active"
  end
  local decision = skill_view.request_repair(self.viewState, self:_now(self.runtimeInstance))
  return self:_send_intent(decision)
end

function PanelMethods:is_open()
  if self.stopped then
    return false
  end
  return self.currentView ~= nil and self.currentView.open == true
end

function PanelMethods:locks_harbor()
  if self.stopped then
    return false
  end
  return self.currentView ~= nil and self.currentView.locksHarbor == true
end

function PanelMethods:collapse()
  if self.stopped then
    return false
  end
  local collapsed, view = skill_view.collapse(self.viewState, self:_now(self.runtimeInstance))
  if collapsed then
    self:_interrupt_input()
    self.currentView = view
    self:_ensure_ui()
    self:_render(view)
  end
  return collapsed
end

function PanelMethods:expand()
  if self.stopped then
    return false
  end
  local wasOpen = self:is_open()
  local expanded, view = skill_view.expand(self.viewState, self:_now(self.runtimeInstance))
  if expanded and not wasOpen then
    self:_interrupt_input()
    self.currentView = view
    self:_ensure_ui()
    self:_render(view)
  end
  return expanded
end

function PanelMethods:notify(text, reason)
  if self.stopped then
    return false
  end
  self.viewState.feedback = {
    text = type(text) == "string" and text ~= "" and text or skill_view.reason_text(reason),
    reason = reason,
    kind = "error",
    at = self:_now(self.runtimeInstance),
  }
  local view = self:_refresh_view()
  self:_ensure_ui()
  self:_render(view)
  return true
end

function PanelMethods:on_heartbeat(runtimeInstance)
  if self.stopped then
    return
  end
  self:_bind_runtime(runtimeInstance)
  local now = self:_now(self.runtimeInstance)
  skill_view.prune(self.viewState, now)
  self:_ensure_ui()
  local view = self:_refresh_view(now)
  if self.uiBuilt then
    self:_render(view)
  end
end

local function screen_position(node, stopNode)
  if not node or node == stopNode then
    local position = node and node.Position or nil
    return {
      x = position and tonumber(position.x) or 0,
      y = position and tonumber(position.y) or 0,
    }
  end
  local parent = node.Parent
  local ownPosition = node.Position or {}
  local ownX = tonumber(ownPosition.x) or 0
  local ownY = tonumber(ownPosition.y) or 0
  if not parent then
    return { x = ownX, y = ownY }
  end
  local parentPosition = screen_position(parent, stopNode)
  local parentAnchor = parent.Anchor or {}
  local parentSize = parent.Size or {}
  return {
    x = parentPosition.x - (tonumber(parentSize.x) or 0) * (tonumber(parentAnchor.x) or 0) + ownX,
    y = parentPosition.y - (tonumber(parentSize.y) or 0) * (tonumber(parentAnchor.y) or 0) + ownY,
  }
end

local function node_ui_rect(node, stopNode)
  if not node then
    return nil
  end
  local position = screen_position(node, stopNode)
  local anchor = node.Anchor or {}
  local size = node.Size or {}
  local width = tonumber(size.x) or 0
  local height = tonumber(size.y) or 0
  local left = position.x - width * (tonumber(anchor.x) or 0)
  local bottom = position.y - height * (tonumber(anchor.y) or 0)
  return {
    left = left,
    bottom = bottom,
    right = left + width,
    top = bottom + height,
    width = width,
    height = height,
    center = { x = left + width * 0.5, y = bottom + height * 0.5 },
  }
end

-- EUI 坐标原点在左下角，设备像素原点在左上角。
function PanelMethods:_to_device(uiX, uiY)
  local input = self:_get_input_service()
  if input and type(input.ConvertUIToScreenPosition) == "function" then
    local ok, point = pcall(input.ConvertUIToScreenPosition, input, Vector2.New(uiX, uiY))
    if ok and point and finite_number(point.x) and finite_number(point.y) then
      return { x = point.x, y = point.y }
    end
  end
  return { x = uiX, y = uiY }
end

function PanelMethods:_device_screen()
  if not finite_number(self.screenWidth) or not finite_number(self.screenHeight)
    or self.screenWidth <= 0 or self.screenHeight <= 0 then
    return { x = 0, y = 0 }
  end
  local bottomLeft = self:_to_device(0, 0)
  local topRight = self:_to_device(self.screenWidth, self.screenHeight)
  local width = math.abs(topRight.x - bottomLeft.x)
  local height = math.abs(topRight.y - bottomLeft.y)
  if width <= 0 or height <= 0 then
    return { x = self.screenWidth, y = self.screenHeight }
  end
  return { x = width, y = height }
end

function PanelMethods:_node_center_device(node)
  if not node then
    return nil
  end
  local world
  if type(node.GetWorldPosition) == "function" then
    local ok, point = pcall(node.GetWorldPosition, node)
    if ok and point and finite_number(point.x) and finite_number(point.y) then
      world = { x = point.x, y = point.y }
    end
  end
  world = world or screen_position(node, self.rootNode)
  local anchor = node.Anchor or {}
  local size = node.Size or {}
  local anchorX = tonumber(anchor.x) or 0.5
  local anchorY = tonumber(anchor.y) or 0.5
  local uiX = world.x + (tonumber(size.x) or 0) * (0.5 - anchorX)
  local uiY = world.y + (tonumber(size.y) or 0) * (0.5 - anchorY)
  return self:_to_device(uiX, uiY)
end

function PanelMethods:_point_hits_node(node, point)
  if not node or node.Visible == false or type(point) ~= "table" then
    return false
  end
  if type(node.HitTest) == "function" then
    local ok, hit = pcall(node.HitTest, node, point)
    if ok then
      return hit == true
    end
  end
  local rect = node_ui_rect(node, self.rootNode)
  return rect ~= nil
    and point.x >= rect.left
    and point.x <= rect.right
    and point.y >= rect.bottom
    and point.y <= rect.top
end

function PanelMethods:is_pointer_blocked(point)
  if self.stopped then
    return false
  end
  if self:is_open() then
    return true
  end
  if self.pendingButton and self.pendingButton.Visible
    and self:_point_hits_node(self.pendingButton, point) then
    return true
  end
  if self.repairButton and self.repairButton.Visible
    and self:_point_hits_node(self.repairButton, point) then
    return true
  end
  return false
end

function PanelMethods:_make_interactable(name, node, visible, enabled, extra)
  local actualVisible = visible == true and node ~= nil and node.Visible ~= false
  local available = actualVisible and enabled == true
  local entry = {
    name = name,
    visible = actualVisible,
    enabled = available,
    available = available,
    center = actualVisible and self:_node_center_device(node) or nil,
  }
  if type(extra) == "table" then
    for key, value in pairs(extra) do
      entry[key] = value
    end
  end
  return entry
end

function PanelMethods:get_interactables()
  if self.stopped then
    return { screen = { x = 0, y = 0 }, list = {} }
  end
  local view = self.currentView or self:_refresh_view()
  local result = {
    screen = self:_device_screen(),
    list = {},
  }
  for index = 1, MAX_CHOICES do
    local widget = self.choiceWidgets[index]
    local choice = view.choices[index]
    local entry = self:_make_interactable(
      "choice" .. tostring(index),
      widget and widget.button or nil,
      view.open and choice ~= nil,
      choice and choice.enabled or false,
      {
        index = index,
        skillId = choice and choice.skillId or nil,
        skillName = choice and choice.name or nil,
      }
    )
    result["choice" .. tostring(index)] = entry
    result.list[#result.list + 1] = entry
  end
  local collapseEntry = self:_make_interactable(
    "collapse",
    self.collapseButton,
    view.open and view.canCollapse,
    view.canCollapse
  )
  result.collapse = collapseEntry
  result.list[#result.list + 1] = collapseEntry

  local pendingEntry = self:_make_interactable(
    "pending",
    self.pendingButton,
    view.needsPrompt and view.collapsed and not view.open,
    view.ready,
    { pendingCount = view.pendingCount }
  )
  result.pending = pendingEntry
  result.list[#result.list + 1] = pendingEntry

  local repairEntry = self:_make_interactable(
    "repair",
    self.repairButton,
    view.showRepair and not view.open,
    view.canRepair,
    {
      skillId = 10,
      repairLabel = view.repairLabel,
      cooldownRemaining = view.repairCooldownRemaining,
    }
  )
  result.repair = repairEntry
  result.list[#result.list + 1] = repairEntry
  return result
end

function PanelMethods:stop()
  if self.stopped then
    return
  end
  self.stopped = true
  self:_destroy_ui()
  skill_view.reset(self.viewState)
  self.currentView = nil
  self.runtimeInstance = nil
  self.interruptInput = nil
end

function skill_panel.compose_runtime_hooks(panel, baseHooks)
  local base = type(baseHooks) == "table" and baseHooks or {}
  local composed = shallow_copy_hooks(base)

  panel.getSkillMount = base.getSkillMount
  panel.interruptInput = function()
    safe_call(base.onInputInterrupted, panel.runtimeInstance)
  end

  composed.isWeaponInputBlocked = function(point)
    local panelBlocked = panel:is_pointer_blocked(point)
    local baseBlocked = safe_call(base.isWeaponInputBlocked, point) == true
    return panelBlocked or baseBlocked
  end

  composed.onSnapshotApplied = function(runtimeInstance, snapshot)
    safe_call(base.onSnapshotApplied, runtimeInstance, snapshot)
    panel:apply_snapshot(runtimeInstance, snapshot)
  end

  composed.onSyncStatusChanged = function(runtimeInstance, recoveryStatus, detail)
    safe_call(base.onSyncStatusChanged, runtimeInstance, recoveryStatus, detail)
    panel:apply_recovery_status(runtimeInstance, recoveryStatus)
  end

  composed.onWeaponReceipt = function(runtimeInstance, receipt)
    panel:handle_receipt(runtimeInstance, receipt)
    safe_call(base.onWeaponReceipt, runtimeInstance, receipt)
  end

  composed.onWeaponTimeout = function(runtimeInstance, operationId)
    panel:handle_timeout(runtimeInstance, operationId)
    safe_call(base.onWeaponTimeout, runtimeInstance, operationId)
  end

  composed.onHeartbeat = function(runtimeInstance, deltaTime, elapsedSeconds)
    safe_call(base.onHeartbeat, runtimeInstance, deltaTime, elapsedSeconds)
    panel:on_heartbeat(runtimeInstance)
  end

  composed.onCharacterRemoving = function(runtimeInstance)
    panel:_interrupt_input()
    safe_call(base.onCharacterRemoving, runtimeInstance)
  end

  composed.onStop = function(runtimeInstance)
    panel:stop()
    safe_call(base.onStop, runtimeInstance)
  end

  return composed
end

return skill_panel
