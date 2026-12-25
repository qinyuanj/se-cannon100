-- 客户端两件样品商品最小 EUI 入口与系统购买面板装配层（不搭建 24 项完整商店）。
-- 约束：传给 EUI 的向量与颜色统一使用 Vector2.New / Color.New；销毁节点先隐藏再移除并 Destroy。
local catalog = require("common.m0.catalog")
local constants = require("common.m0.constants")
local shop_view = require("client.rules.shop_view")

local shop_panel = {}
local PanelMethods = {}
PanelMethods.__index = PanelMethods

local PANEL_POS_X = 24
local PANEL_POS_Y = 120
local PANEL_WIDTH = 360
local PANEL_HEIGHT = 176
local ROW_HEIGHT = 44

local COLOR_TEXT = { r = 1, g = 1, b = 1, a = 1 }
local COLOR_BTN_ACTIVE = { r = 0.18, g = 0.56, b = 0.88, a = 1 }
local COLOR_BTN_DISABLED = { r = 0.4, g = 0.4, b = 0.4, a = 1 }

local function safe_call(fn, ...)
  if type(fn) == "function" then
    return fn(...)
  end
  return nil
end

local function make_color(c)
  return Color.New(c.r, c.g, c.b, c.a)
end

local function disconnect_list(connections)
  if not connections then
    return
  end
  for index = #connections, 1, -1 do
    local conn = connections[index]
    if conn and conn.Disconnect then
      conn:Disconnect()
    end
    connections[index] = nil
  end
end

local function destroy_eui_node(node)
  if not node then
    return
  end
  node.Visible = false
  if node.RemoveFromParent then
    pcall(node.RemoveFromParent, node)
  end
  if node.Destroy then
    pcall(node.Destroy, node)
  end
end

function shop_panel.create()
  local playersService = game:GetService("Players")
  local okSvc, commodityService = pcall(function()
    return game:GetService("CommodityService")
  end)

  local panel = {
    playersService = playersService,
    commodityService = okSvc and commodityService or nil,
    viewState = shop_view.new(),
    runtimeInstance = nil,
    uiBuilt = false,
    rootNode = nil,
    childNodes = {},
    headerLabel = nil,
    itemWidgets = {},
    connections = {},
  }
  return setmetatable(panel, PanelMethods)
end

function PanelMethods:_get_local_player()
  return self.playersService and self.playersService.LocalPlayer or nil
end

function PanelMethods:_get_eui_root()
  local localPlayer = self:_get_local_player()
  if not localPlayer or not localPlayer.PlayerGui or not localPlayer.PlayerGui.EuiManager then
    return nil
  end
  local ok, root = pcall(localPlayer.PlayerGui.EuiManager.GetRootNode, localPlayer.PlayerGui.EuiManager)
  if ok then
    return root
  end
  return nil
end

function PanelMethods:_create_label(parent, name, x, y, w, h, text, fontSize)
  local node = game:CreateUnit("EUITextLabel", {
    Parent = parent,
    Name = name,
    Position = Vector2.New(x, y),
    Size = Vector2.New(w, h),
    Text = text,
    TextColor = make_color(COLOR_TEXT),
    FontSize = fontSize or 18,
    Visible = true,
  })
  if node then
    self.childNodes[#self.childNodes + 1] = node
  end
  return node
end

function PanelMethods:_create_button(parent, name, x, y, w, h, text, onClicked)
  local btn = game:CreateUnit("EUIButton", {
    Parent = parent,
    Name = name,
    Position = Vector2.New(x, y),
    Size = Vector2.New(w, h),
    ButtonText = text,
    ButtonNormalColor = make_color(COLOR_BTN_ACTIVE),
    ButtonDisableColor = make_color(COLOR_BTN_DISABLED),
    ButtonTextColor = make_color(COLOR_TEXT),
    ButtonTextFontSize = 16,
    TouchEnabled = true,
    Disabled = true,
    Visible = true,
  })
  if btn then
    self.childNodes[#self.childNodes + 1] = btn
    if btn.OnClicked and type(onClicked) == "function" then
      self.connections[#self.connections + 1] = btn.OnClicked:Connect(onClicked)
    end
  end
  return btn
end

function PanelMethods:_ensure_ui()
  if self.uiBuilt then
    return true
  end
  local parentRoot = self:_get_eui_root()
  if not parentRoot then
    return false
  end

  local container = game:CreateUnit("EUILayout", {
    Parent = parentRoot,
    Name = "m0_sample_shop_panel",
    Position = Vector2.New(PANEL_POS_X, PANEL_POS_Y),
    Size = Vector2.New(PANEL_WIDTH, PANEL_HEIGHT),
    Visible = true,
  })
  if not container then
    return false
  end

  self.rootNode = container
  self.headerLabel = self:_create_label(container, "m0_shop_header", 8, 6, 344, 28, "M0 样品商店 | 钻石: 0", 18)

  local autoAimY = 42
  local autoAimLabel = self:_create_label(container, "m0_auto_aim_status", 8, autoAimY, 176, ROW_HEIGHT, "自动瞄准: 恢复中", 16)
  local autoAimBuyBtn = self:_create_button(
    container,
    "m0_auto_aim_buy_btn",
    190,
    autoAimY + 4,
    72,
    36,
    "购买",
    function()
      self:request_open_purchase_panel(catalog.BUSINESS_IDS.AUTO_AIM)
    end
  )
  local autoAimToggleBtn = self:_create_button(
    container,
    "m0_auto_aim_toggle_btn",
    268,
    autoAimY + 4,
    84,
    36,
    "自瞄: 关",
    function()
      local current = shop_view.get_item_view(self.viewState, catalog.BUSINESS_IDS.AUTO_AIM)
      self:request_toggle_auto_aim(not current.autoAimEnabled)
    end
  )
  self.itemWidgets[catalog.BUSINESS_IDS.AUTO_AIM] = {
    label = autoAimLabel,
    buyButton = autoAimBuyBtn,
    toggleButton = autoAimToggleBtn,
  }

  local diamondY = autoAimY + ROW_HEIGHT + 10
  local diamondLabel = self:_create_label(container, "m0_diamond_100_status", 8, diamondY, 250, ROW_HEIGHT, "100钻石: 恢复中", 16)
  local diamondBuyBtn = self:_create_button(
    container,
    "m0_diamond_100_buy_btn",
    268,
    diamondY + 4,
    84,
    36,
    "购买",
    function()
      self:request_open_purchase_panel(catalog.BUSINESS_IDS.DIAMOND_100)
    end
  )
  self.itemWidgets[catalog.BUSINESS_IDS.DIAMOND_100] = {
    label = diamondLabel,
    buyButton = diamondBuyBtn,
  }

  self.uiBuilt = true
  self:render()
  return true
end

function PanelMethods:render()
  if not self.uiBuilt then
    return
  end
  if self.headerLabel then
    self.headerLabel.Text = string.format("M0 样品商店 | 钻石: %d", tonumber(self.viewState.diamondBalance) or 0)
  end

  local autoAimView = shop_view.get_item_view(self.viewState, catalog.BUSINESS_IDS.AUTO_AIM)
  local autoAimWidgets = self.itemWidgets[catalog.BUSINESS_IDS.AUTO_AIM]
  if autoAimWidgets then
    if autoAimWidgets.label then
      autoAimWidgets.label.Text = string.format("自动瞄准: %s", autoAimView.statusLabel)
    end
    if autoAimWidgets.buyButton then
      autoAimWidgets.buyButton.Disabled = not autoAimView.canOpenPanel
    end
    if autoAimWidgets.toggleButton then
      autoAimWidgets.toggleButton.Disabled = not autoAimView.canToggleAutoAim
      autoAimWidgets.toggleButton.ButtonText = autoAimView.autoAimEnabled and "自瞄: 开" or "自瞄: 关"
    end
  end

  local diamondView = shop_view.get_item_view(self.viewState, catalog.BUSINESS_IDS.DIAMOND_100)
  local diamondWidgets = self.itemWidgets[catalog.BUSINESS_IDS.DIAMOND_100]
  if diamondWidgets then
    if diamondWidgets.label then
      diamondWidgets.label.Text = string.format(
        "100钻石: %s (%d/%d)",
        diamondView.statusLabel,
        diamondView.creditedCount,
        diamondView.permanentLimit
      )
    end
    if diamondWidgets.buyButton then
      diamondWidgets.buyButton.Disabled = not diamondView.canOpenPanel
    end
  end
end

function PanelMethods:request_open_purchase_panel(businessId)
  local res = shop_view.request_open_panel(self.viewState, businessId)
  if res.action == "send_open_panel_request" and self.runtimeInstance and self.runtimeInstance.send_message then
    self.runtimeInstance:send_message(res.message)
  end
  return res
end

function PanelMethods:request_toggle_auto_aim(enabled)
  local res = shop_view.request_toggle_auto_aim(self.viewState, enabled)
  if res.action == "send_auto_aim_toggle" and self.runtimeInstance and self.runtimeInstance.send_message then
    self.runtimeInstance:send_message(res.message)
  end
  return res
end

function PanelMethods:handle_server_message(runtimeInstance, payload)
  if type(payload) ~= "table" then
    return false
  end
  self.runtimeInstance = runtimeInstance

  if payload.type == constants.MESSAGE_TYPES.SHOP_STATE_SYNC then
    shop_view.apply_shop_state_sync(self.viewState, payload)
    self:_ensure_ui()
    self:render()
    return true
  end

  if payload.type == constants.MESSAGE_TYPES.SHOP_OPEN_PANEL_RESULT then
    local action = shop_view.handle_open_panel_result(self.viewState, payload)
    if action.action == "show_purchase_panel" then
      local localPlayer = self:_get_local_player()
      if localPlayer and self.commodityService and self.commodityService.ShowGoodsPurchasePanel then
        pcall(
          self.commodityService.ShowGoodsPurchasePanel,
          self.commodityService,
          localPlayer,
          action.rawId,
          action.showTimeSeconds
        )
      end
    end
    self:render()
    return true
  end

  return false
end

function PanelMethods:stop()
  disconnect_list(self.connections)
  for index = #self.childNodes, 1, -1 do
    destroy_eui_node(self.childNodes[index])
    self.childNodes[index] = nil
  end
  destroy_eui_node(self.rootNode)
  self.rootNode = nil
  self.headerLabel = nil
  self.itemWidgets = {}
  self.uiBuilt = false
end

function shop_panel.compose_runtime_hooks(panel, baseHooks)
  local base = type(baseHooks) == "table" and baseHooks or {}
  return {
    onBindPresentation = base.onBindPresentation,

    onSnapshotApplied = function(runtimeInstance, snapshot)
      panel.runtimeInstance = runtimeInstance
      if snapshot then
        shop_view.apply_recovery_status(panel.viewState, snapshot.recoveryStatus, snapshot)
        panel:_ensure_ui()
        panel:render()
      end
      safe_call(base.onSnapshotApplied, runtimeInstance, snapshot)
    end,

    onSyncStatusChanged = function(runtimeInstance, recoveryStatus, detail)
      panel.runtimeInstance = runtimeInstance
      shop_view.apply_recovery_status(panel.viewState, recoveryStatus, detail)
      panel:_ensure_ui()
      panel:render()
      safe_call(base.onSyncStatusChanged, runtimeInstance, recoveryStatus, detail)
    end,

    onCustomMessage = function(runtimeInstance, payload)
      if panel:handle_server_message(runtimeInstance, payload) then
        return true
      end
      return safe_call(base.onCustomMessage, runtimeInstance, payload)
    end,

    onHeartbeat = function(runtimeInstance, deltaTime, elapsedSeconds)
      panel.runtimeInstance = runtimeInstance
      if not panel.uiBuilt then
        panel:_ensure_ui()
      end
      safe_call(base.onHeartbeat, runtimeInstance, deltaTime, elapsedSeconds)
    end,
  }
end

return shop_panel
