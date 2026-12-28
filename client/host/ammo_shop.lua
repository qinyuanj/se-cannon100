local set_button_enabled = require("client.host.set_button_enabled")

local ammo_shop_eui = {}

local ROOT_NAME = "m1_ammo_shop_panel"
local PANEL_HEIGHT = 540
local ROW_HEIGHT = 56
local ROW_TOP = 354
local ICON_SIZE = 42
local TAB_BOTTOM = 362
local TAB_HEIGHT = 40
local SIDE_MARGIN = 18
local FONT_HEADER = 24
local FONT_BODY = 20
local FONT_SMALL = 18
local FONT_DETAIL = 16
local FONT_BUTTON = 19
local PANEL_IMAGE = "official://image/11017"
local BUTTON_NORMAL_IMAGE = "official://image/10047"
local BUTTON_PRESSED_IMAGE = "official://image/10048"

local function safe_call(fn, ...)
  if type(fn) == "function" then
    return pcall(fn, ...)
  end
  return false, nil
end

local function call_bool(fn, ...)
  if type(fn) ~= "function" then
    return false
  end
  local ok, value = pcall(fn, ...)
  return ok and value or false
end

local function center_pos(left, bottom, w, h)
  return Vector2.New(left + w * 0.5, bottom + h * 0.5)
end

local function create_label(panel, parent, name, left, bottom, w, h, text, fontSize, align)
  local node = game:CreateUnit("EUITextLabel", {
    Parent = parent,
    Name = name,
    Anchor = Vector2.New(0.5, 0.5),
    Position = center_pos(left, bottom, w, h),
    Size = Vector2.New(w, h),
    Text = text,
    TextColor = panel.colors.white,
    TextHorizontalAlignment = align or Enums.EUITextHorizontalAlignment.Left,
    TextVerticalAlignment = Enums.EUITextVerticalAlignment.Center,
    TouchEnabled = false,
    FontSize = fontSize or FONT_BODY,
    Visible = true,
  })
  if node then
    panel.childNodes[#panel.childNodes + 1] = node
  end
  return node
end

local function create_button(panel, parent, name, left, bottom, w, h, text, onClicked)
  local btn = game:CreateUnit("EUIButton", {
    Parent = parent,
    Name = name,
    Anchor = Vector2.New(0.5, 0.5),
    Position = center_pos(left, bottom, w, h),
    Size = Vector2.New(w, h),
    ButtonText = text,
    NormalImage = BUTTON_NORMAL_IMAGE,
    PressImage = BUTTON_PRESSED_IMAGE,
    DisableImage = BUTTON_NORMAL_IMAGE,
    ButtonNormalColor = panel.colors.white,
    ButtonDisableColor = panel.colors.disabled,
    ButtonTextColor = panel.colors.buttonText,
    ButtonTextFontSize = FONT_BUTTON,
    TouchEnabled = true,
    SwallowTouchEnabled = true,
    Disabled = false,
    Visible = true,
  })
  if btn then
    panel.childNodes[#panel.childNodes + 1] = btn
    if btn.OnTouchBegan then
      panel.connections[#panel.connections + 1] = btn.OnTouchBegan:Connect(function()
        safe_call(panel.interruptInput)
      end)
    end
    if btn.OnClicked then
      panel.connections[#panel.connections + 1] = btn.OnClicked:Connect(function()
        safe_call(panel.interruptInput)
        onClicked()
      end)
    end
  end
  return btn
end

function ammo_shop_eui.root_name()
  return ROOT_NAME
end

local function build_item(panel, page, panelW, index, id, isAmmo)
  local bottom = ROW_TOP - index * ROW_HEIGHT
  local buttonW, buttonH = 96, 44
  local switchLeft = panelW - SIDE_MARGIN - buttonW
  local buyLeft = isAmmo and switchLeft - 10 - buttonW or switchLeft
  local statusW = 112
  local statusLeft = buyLeft - 8 - statusW
  local labelLeft = SIDE_MARGIN + ICON_SIZE + 10
  local titleHeight = ROW_HEIGHT / 2
  local icon = game:CreateUnit("EUIImage", {
    Parent = page, Name = "ammo_shop_icon_" .. id,
    Anchor = Vector2.New(0.5, 0.5),
    Position = center_pos(SIDE_MARGIN, bottom, ICON_SIZE, ROW_HEIGHT),
    Size = Vector2.New(ICON_SIZE, ICON_SIZE),
    TouchEnabled = false, Visible = true,
  })
  panel.childNodes[#panel.childNodes + 1] = icon
  local buttonBottom = bottom + (ROW_HEIGHT - buttonH) / 2
  local row = {
    page = page,
    icon = icon,
    label = create_label(panel, page, "ammo_shop_label_" .. id, labelLeft, bottom + ROW_HEIGHT - titleHeight,
      statusLeft - labelLeft, titleHeight, "", FONT_BODY),
    detailLabel = create_label(panel, page, "ammo_shop_detail_" .. id, labelLeft, bottom,
      buyLeft - labelLeft, titleHeight, "", FONT_DETAIL),
    statusLabel = create_label(panel, page, "ammo_shop_state_" .. id, statusLeft, bottom + titleHeight,
      statusW, titleHeight, "核对中", FONT_SMALL, Enums.EUITextHorizontalAlignment.Center),
    buyButton = create_button(panel, page, "ammo_shop_buy_" .. id, buyLeft, buttonBottom,
      buttonW, buttonH, "购买", function() panel:request_purchase_ammo(id) end),
  }
  if isAmmo then
    row.switchButton = create_button(panel, page, "ammo_shop_switch_" .. id, switchLeft, buttonBottom,
      buttonW, buttonH, "切弹", function() panel:request_select_ammo(id) end)
  end
  return row
end

function ammo_shop_eui.build(panel, parentRoot, categories)
  if not parentRoot then
    return nil
  end
  local rootW = (parentRoot.Size and parentRoot.Size.x) or 1920
  local rootH = (parentRoot.Size and parentRoot.Size.y) or 1080
  local panelBottom = math.max(0, math.floor((rootH - PANEL_HEIGHT) / 2))
  local panelW = math.min(680, rootW)
  local leftX = math.floor((rootW - panelW) * 0.5 + 0.5)
  if rootW >= 1300 then
    leftX = math.max(600, leftX)
  end
  leftX = math.max(0, math.min(math.max(0, rootW - panelW), leftX))

  local root = game:CreateUnit("EUIImage", {
    Parent = parentRoot,
    Name = ROOT_NAME,
    Anchor = Vector2.New(0, 0),
    Position = Vector2.New(leftX, panelBottom),
    Size = Vector2.New(panelW, PANEL_HEIGHT),
    Image = PANEL_IMAGE,
    Color = panel.colors.background,
    TouchEnabled = true,
    SwallowTouchEnabled = true,
    LocalZOrder = 60,
    Visible = false,
  })
  if not root then
    return nil
  end
  panel.childNodes[#panel.childNodes + 1] = root
  if root.OnTouchBegan then
    panel.connections[#panel.connections + 1] = root.OnTouchBegan:Connect(function()
      safe_call(panel.interruptInput)
    end)
  end

  local entryButton = create_button(
    panel, parentRoot, "m1_ammo_shop_entry_btn", 32, 892, 140, 40,
    "配件商店", function()
      if panel:is_ammo_shop_open() then
        panel:close_ammo_shop()
      else
        panel:open_ammo_shop()
      end
    end
  )
  if entryButton then
    entryButton.LocalZOrder = 15
  end

  local headerLabel = create_label(
    panel, root, "ammo_shop_header", 18, 486, panelW - 160, 36,
    "配件商店 | 万贝里：核对中", FONT_HEADER, Enums.EUITextHorizontalAlignment.Left
  )
  local closeButton = create_button(
    panel, root, "ammo_shop_close_btn", panelW - 116, 488, 96, 32,
    "关闭", function() panel:close_ammo_shop() end
  )
  local statusLabel = create_label(
    panel, root, "ammo_shop_status", 18, 448, panelW - 36, 32,
    "当前：霰弹 | 同步核对中", FONT_SMALL, Enums.EUITextHorizontalAlignment.Left
  )
  local hintLabel = create_label(
    panel, root, "ammo_shop_hint", 18, 410, panelW - 36, 30,
    "战斗中打开商店仍可受击", FONT_SMALL, Enums.EUITextHorizontalAlignment.Left
  )

  local widgets = {
    entryButton = entryButton,
    root = root,
    headerLabel = headerLabel,
    statusLabel = statusLabel,
    hintLabel = hintLabel,
    closeButton = closeButton,
    items = {},
    tabs = {},
    pages = {},
    category = categories[1],
  }
  local tabStep = (panelW - 2 * SIDE_MARGIN) / #categories
  for index, category in ipairs(categories) do
    local key = category.key
    local page = game:CreateUnit("EUILayout", {
      Parent = root, Name = "ammo_shop_page_" .. key, Anchor = Vector2.New(0, 0),
      Position = Vector2.New(0, 0), Size = Vector2.New(panelW, ROW_TOP),
      TouchEnabled = false, Visible = index == 1,
    })
    panel.childNodes[#panel.childNodes + 1] = page
    widgets.pages[key] = page
    local tab = create_button(panel, root, "ammo_shop_tab_" .. key,
      SIDE_MARGIN + (index - 1) * tabStep, TAB_BOTTOM, tabStep - 6, TAB_HEIGHT, category.name, function()
        local previous = widgets.category.key
        widgets.pages[previous].Visible = false
        set_button_enabled(widgets.tabs[previous], true)
        widgets.category = category
        page.Visible = true
        set_button_enabled(widgets.tabs[key], false)
        panel:_render_ammo_shop()
      end)
    widgets.tabs[key] = tab
    set_button_enabled(tab, index ~= 1)
    for row, id in ipairs(category.ids) do
      widgets.items[id] = build_item(panel, page, panelW, row, id, key == "ammo")
    end
  end
  return widgets
end

function ammo_shop_eui.render(widgets, view)
  if not widgets or not view then
    return
  end
  if widgets.root then
    widgets.root.Visible = view.open == true
  end
  if widgets.headerLabel then
    widgets.headerLabel.Text = view.headerText
  end
  if widgets.statusLabel then
    widgets.statusLabel.Text = view.statusText
  end
  if widgets.hintLabel then
    widgets.hintLabel.Text = view.hintText
  end
  for _, item in ipairs(view.items or {}) do
    local w = widgets.items[item.ammoId]
    if w then
      if w.icon and w.icon.Image ~= item.icon then w.icon.Image = item.icon end
      if w.detailLabel then w.detailLabel.Text = item.detail end
      if w.label then
        w.label.Text = item.gear and item.owned and item.name
          or string.format("%s  %d万贝里", item.name, item.price)
      end
      if w.statusLabel then
        w.statusLabel.Text = item.statusLabel
      end
      if w.buyButton then
        set_button_enabled(w.buyButton, item.canBuy)
        w.buyButton.ButtonText = item.buyLabel
      end
      if w.switchButton then
        set_button_enabled(w.switchButton, item.canSwitch)
        w.switchButton.ButtonText = item.switchLabel
      end
    end
  end
end

local function node_anchor_point(node, depth)
  local pos = node and node.Position
  if not pos then
    return 0, 0
  end
  depth = depth or 0
  local px, py = pos.x, pos.y
  local ok, parent = pcall(function() return node.Parent end)
  if not ok or not parent or depth >= 16 then
    return px, py
  end
  local pSize, pPos, pAnchor = parent.Size, parent.Position, parent.Anchor
  if pSize and pPos then
    local ax, ay = node_anchor_point(parent, depth + 1)
    local anchorX = (pAnchor and pAnchor.x) or 0
    local anchorY = (pAnchor and pAnchor.y) or 0
    px = ax - pSize.x * anchorX + pos.x
    py = ay - pSize.y * anchorY + pos.y
  end
  return px, py
end

local function node_center(node)
  local ax, ay = node_anchor_point(node)
  local size, anchor = node.Size, node.Anchor
  if not size then
    return ax, ay
  end
  local anchorX = (anchor and anchor.x) or 0.5
  local anchorY = (anchor and anchor.y) or 0.5
  return ax + size.x * (0.5 - anchorX), ay + size.y * (0.5 - anchorY)
end

function ammo_shop_eui.is_point_inside(node, point)
  if not node or not point or node.Visible == false then
    return false
  end
  local cx, cy = node_center(node)
  local w = (node.Size and node.Size.x) or 0
  local h = (node.Size and node.Size.y) or 0
  if point.x >= cx - w * 0.5 and point.x <= cx + w * 0.5
    and point.y >= cy - h * 0.5 and point.y <= cy + h * 0.5 then
    return true
  end
  return call_bool(function() return node:HitTest(point) end)
end

function ammo_shop_eui.compute_positions(widgets)
  local result = {}
  if not widgets then
    return result
  end
  local inputService = nil
  safe_call(function()
    inputService = game:GetService("UserInputService")
  end)

  local function add(key, node, parentVisible)
    if not node then
      return
    end
    local cx, cy = node_center(node)
    local px, py = cx, cy
    if inputService and inputService.ConvertUIToScreenPosition then
      local ok, point = pcall(function()
        return inputService:ConvertUIToScreenPosition(Vector2.New(cx, cy))
      end)
      if ok and point then
        px, py = point.x, point.y
      end
    end
    local visible = node.Visible == true and parentVisible ~= false
    result[key] = {
      nodeName = node.Name,
      uiX = cx,
      uiY = cy,
      px = px,
      py = py,
      x = px,
      y = py,
      visible = visible,
      disabled = node.Disabled == true,
    }
  end

  add("entry", widgets.entryButton, true)
  add("panel", widgets.root, true)
  add("close", widgets.closeButton, widgets.root.Visible == true)
  for key, tab in pairs(widgets.tabs) do
    add("tab_" .. key, tab, widgets.root.Visible)
  end
  for ammoId, w in pairs(widgets.items or {}) do
    local visible = widgets.root.Visible and w.page.Visible
    add("buy_" .. ammoId, w.buyButton, visible)
    add("switch_" .. ammoId, w.switchButton, visible)
  end
  return result
end

return ammo_shop_eui
