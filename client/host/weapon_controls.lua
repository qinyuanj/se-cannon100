-- 武器只从 EUI 取得触点，摇杆和 WASD 仍由操船输入独立采样。
local constants = require("common.core.constants")
local official_catalog = require("common.assets.official_catalog")
local weapon_gesture = require("client.rules.weapon_gesture")
local destroy_root = require("client.host.hud_widgets").remove

local weapon_controls = {}
weapon_controls.__index = weapon_controls
local FULL_DRAG_WIDTH_FRACTION = 0.078
local FULL_DRAG_HEIGHT_FRACTION = 0.13

local function create_button(world, root, title, iconKey, position, size, color, name)
  local button = world:CreateUnit("EUIButton", {
    Parent = root, Name = name or "btn_" .. title,
    Position = position, Size = Vector2.New(size, size),
    NormalImage = "official://image/11018", PressImage = "official://image/11018",
    ButtonNormalColor = color, ButtonPressColor = Color.New(255, 244, 187, 255),
    TouchEnabled = true, SwallowTouchEnabled = true, Visible = true,
  })
  if not button then return nil end
  local icon = world:CreateUnit("EUIImage", {
    Parent = button, Name = "img_" .. title,
    Position = Vector2.New(size * 0.5, size * 0.61),
    Size = Vector2.New(size * 0.56, size * 0.56),
    Image = official_catalog.get_entry(iconKey).assetUri,
    TouchEnabled = false,
  })
  local label = world:CreateUnit("EUITextLabel", {
    Parent = button, Name = "label_" .. title,
    Position = Vector2.New(size * 0.5, size * 0.22),
    Size = Vector2.New(size * 0.84, size * 0.27),
    Text = title, FontSize = math.floor(size * 0.18),
    TextHorizontalAlignment = Enums.EUITextHorizontalAlignment.Center,
    TextVerticalAlignment = Enums.EUITextVerticalAlignment.Center,
    TextColor = Color.New(13, 34, 54, 255), TouchEnabled = false,
  })
  if not icon or not label then return nil end
  return { button = button, label = label }
end

local function hide_action_buttons()
  local gui = game:GetService("StarterGui")
  if not gui or not Enums.CoreGuiType then return nil end
  local buttons = {
    Enums.CoreGuiType.JumpButton, Enums.CoreGuiType.RollButton,
    Enums.CoreGuiType.RushButton, Enums.CoreGuiType.LiftButton,
  }
  local previous = {}
  for _, kind in ipairs(buttons) do
    previous[kind] = gui:GetCoreGuiEnabled(kind)
    if previous[kind] then gui:SetCoreGuiEnabled(kind, false) end
  end
  return function()
    for _, kind in ipairs(buttons) do
      gui:SetCoreGuiEnabled(kind, previous[kind])
    end
  end
end

function weapon_controls.Init(preview, readView, submit, isBlocked, options)
  local players = game:GetService("Players")
  local player = players and players.LocalPlayer
  local manager = player and player.PlayerGui and player.PlayerGui.EuiManager
  local parent = manager and manager:GetRootNode()
  if not parent then return nil end

  local world = game:GetService("World")
  local screen = manager:GetDeviceResolution()
  if not screen or screen.x <= 0 or screen.y <= 0 then return nil end
  local radius = math.min(screen.x * FULL_DRAG_WIDTH_FRACTION, screen.y * FULL_DRAG_HEIGHT_FRACTION)
  local mount = options and options.mount
  local offsetX, offsetY = 0, 0
  if mount then
    parent = mount.root
    offsetX, offsetY = mount.frame.x, screen.y - mount.frame.bottom
  end
  local root = world:CreateUnit("EUILayout", {
    Name = "panel_武器", Parent = parent,
    Position = Vector2.New(0, 0), Anchor = Vector2.New(0, 0), Size = mount and parent.Size or screen,
    TouchEnabled = false, Visible = true,
  })
  if not root then return nil end
  local function weapon_button(key, title, icon, x, y, size, color)
    local rect = mount and mount.actions[key]
    if rect then x, y, size = rect.centerX, screen.y - rect.centerY, rect.width end
    return create_button(world, root, title, icon, Vector2.New(x - offsetX, y - offsetY), size, color,
      rect and rect.name)
  end
  local cannon = weapon_button("fireCannon", "火炮", "icon_accessory_14",
    screen.x - 1.9 * radius, 1.85 * radius, radius * 1.16, Color.New(255, 200, 80, 255))
  local torpedo = weapon_button("fireTorpedo", "鱼雷", "icon_accessory_20",
    screen.x - 3.35 * radius, 1.6 * radius, radius, Color.New(111, 210, 255, 255))
  local cancelCenter = Vector2.New(screen.x - 2.6 * radius, 3.6 * radius)
  local cancel = world:CreateUnit("EUIButton", {
    Name = "btn_取消瞄准", Parent = root,
    Position = Vector2.New(cancelCenter.x - offsetX, cancelCenter.y - offsetY),
    Size = Vector2.New(1.75 * radius, 0.68 * radius),
    NormalImage = "official://image/10067", ButtonText = "拖至此处取消",
    ButtonTextFontSize = math.floor(radius * 0.18),
    TouchEnabled = false, Visible = false,
  })
  if not cannon or not torpedo or not cancel then
    destroy_root(root)
    return nil
  end
  local gesture = weapon_gesture.new(radius)
  local self = setmetatable({
    root = root, gesture = gesture, preview = preview, readView = readView, connections = {},
    buttons = { cannon = cannon.button, torpedo = torpedo.button, cancel = cancel },
  }, weapon_controls)

  local function weapon_allowed(weapon)
    if not options or not options.canUseWeapon then return true end
    local allowed, reason = options.canUseWeapon(weapon)
    if allowed == false then
      if options.onDenied then options.onDenied(weapon, reason) end
      return false
    end
    return true
  end

  ---@param signal Signal
  local function listen(signal, callback)
    self.connections[#self.connections + 1] = signal:Connect(callback)
  end

  -- 销毁通知内只撤销输入，等退出引擎的销毁回调再移除其余节点。
  local function watch(node)
    listen(node.Destroying, function()
      if node == root then self.root = nil end
      self:disconnect()
    end)
  end
  watch(root)
  watch(cancel)

  local input = game:GetService("UserInputService")
  local function interrupt(event)
    if not gesture.active then return end
    if event.KeyCode == Enums.KeyCode.Escape then
      self:cancel()
      return
    end
    if event.UserInputState ~= Enums.UserInputState.Cancel then return end
    -- 全局 InputObject 没有 EUI 的 TouchID，不能据此判定某根手指已取消。
    local source = event.UserInputType
    local globalCancel = source == Enums.UserInputType.None or (source == nil and event.KeyCode == nil)
    if globalCancel or (self.mouseGesture and source == Enums.UserInputType.MouseButton1) then
      self:cancel()
    end
  end
  listen(input.InputBegan, interrupt)
  listen(input.InputChanged, interrupt)
  listen(input.InputEnded, interrupt)
  -- 本图实测可订阅 WindowFocusReleased，EggyAPI.lua 尚未导出，旧宿主读取未知成员可能抛错。
  local ok, focusReleased = pcall(function() return input.WindowFocusReleased end)
  if ok and focusReleased then
    listen(focusReleased, function() self:cancel() end)
  end

  -- 触摸位置和根节点同为左下原点。取消区只做命中判断，保持原按钮持有触点。
  local function over_cancel(point)
    if not point then return false end
    if isBlocked and isBlocked(point) then return true end
    return math.abs(point.x - cancelCenter.x) <= cancel.Size.x / 2
      and math.abs(point.y - cancelCenter.y) <= cancel.Size.y / 2
  end

  local function bind(weapon, button)
    watch(button)
    listen(button.OnTouchBegan, function(info)
      if not info.BeganPosition or (isBlocked and isBlocked(info.BeganPosition)) then return end
      if not weapon_allowed(weapon) then return end
      if gesture:begin(weapon, info.TouchID, info.BeganPosition) then
        self.mouseGesture = input:IsMouseButtonPressed(Enums.UserInputType.MouseButton1)
          and input:GetLastInputType() ~= Enums.UserInputType.Touch
        preview:set(gesture:preview(readView()))
      end
    end)
    listen(button.OnTouchMoved, function(info)
      local point = info.MovedPosition
      if gesture:move(weapon, info.TouchID, point, over_cancel(point)) then
        preview:set(gesture:preview(readView()))
      elseif not gesture.active then
        preview:set(nil)
      end
    end)
    listen(button.OnTouchEnded, function(info)
      local point = info.EndedPosition
      local intent = gesture:release(weapon, info.TouchID, point, over_cancel(point), readView())
      if not gesture.active then preview:set(nil) end
      if intent and weapon_allowed(weapon) then submit(intent) end
    end)
  end

  bind("cannon", cannon.button)
  bind("torpedo", torpedo.button)
  self.subscription = preview:subscribe(function(aim)
    cancel.Visible = aim ~= nil
    cancel.ButtonText = aim and aim.cancelled and "松手取消" or "拖至此处取消"
    cannon.label.Text, torpedo.label.Text = "火炮", "鱼雷"
    if aim and aim.aimMode == "drag" then
      local label = aim.weapon == "cannon" and cannon.label or torpedo.label
      label.Text = string.format("%.0f%%", aim.rangeFraction * 100)
    end
  end)
  self.restoreButtons = hide_action_buttons()
  return self
end

function weapon_controls:update(input, deltaTime)
  if not self.gesture.active then return end
  -- PC 失焦时可能漏掉抬起。只对确实采到鼠标按下的手势检查丢键。
  local lostMouse = self.mouseGesture and not input:IsMouseButtonPressed(Enums.UserInputType.MouseButton1)
  if lostMouse or deltaTime >= constants.CONTROL_INPUT_TIMEOUT_SECONDS then
    self:cancel()
    return
  end
  local current = self.preview:now()
  if current and current.cancelled then return end
  local aim = self.gesture:preview(self.readView())
  if not aim or not current or aim.direction.x ~= current.direction.x or aim.direction.z ~= current.direction.z then
    self.preview:set(aim)
  end
end

function weapon_controls:cancel()
  self.gesture:cancel()
  self.preview:set(nil)
end

function weapon_controls:disconnect()
  if self.disconnected then return end
  self.disconnected = true
  for _, connection in ipairs(self.connections) do connection:Disconnect() end
  self.subscription:dispose()
  self:cancel()
  if self.restoreButtons then self.restoreButtons() end
end

function weapon_controls:Destroy()
  self:disconnect()
  if not self.root then return end
  destroy_root(self.root)
  self.root = nil
end

return weapon_controls
