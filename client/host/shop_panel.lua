-- 约束：传给 EUI 的向量与颜色统一使用 Vector2.New / Color.New；销毁节点先隐藏再移除并 Destroy。
local catalog = require("common.core.catalog")
local constants = require("common.core.constants")
local shop_view = require("client.rules.shop_view")
local ammo_shop_rules = require("client.rules.ammo_shop")
local ammo_shop_eui = require("client.host.ammo_shop")
local set_button_enabled = require("client.host.set_button_enabled")
local hasAssets, assets = pcall(require, "data.CustomAsset")
local customImages = hasAssets and assets.image

local market = require("client.host.market")
local local_sfx = require("client.host.local_sfx")
local shop_panel = {}
local PanelMethods = {}
PanelMethods.__index = PanelMethods

local PANEL_LEFT_X = 32
local OPEN_TIMEOUT_SECONDS = constants.SYNC_RETRY_INTERVAL_SECONDS * (constants.SYNC_MAX_RETRY_COUNT + 1)
local PANEL_TOP_MARGIN = 196
local PANEL_WIDTH = 560
local PANEL_HEIGHT = 210
local CONTENT_LEFT_X = 16
local HEADER_POS_Y = 10
local HEADER_WIDTH = 528
local HEADER_HEIGHT = 32
local STATUS_ROW_Y = 50
local STATUS_LABEL_WIDTH = 332
local STATUS_ROW_HEIGHT = 40
local ACTION_BTN_WIDTH = 88
local ACTION_BTN_HEIGHT = 36
local RECONCILE_BTN_X = PANEL_WIDTH - CONTENT_LEFT_X - ACTION_BTN_WIDTH
local RETRY_BTN_X = RECONCILE_BTN_X - 8 - ACTION_BTN_WIDTH
local ROW_HEIGHT = 44
local ROW_GAP_Y = 8
local AUTO_AIM_ROW_Y = STATUS_ROW_Y + STATUS_ROW_HEIGHT + ROW_GAP_Y
local AUTO_AIM_LABEL_WIDTH = 256
local AUTO_AIM_BUY_BTN_X = 280
local AUTO_AIM_BUY_BTN_WIDTH = 120
local AUTO_AIM_TOGGLE_BTN_X = 408
local AUTO_AIM_TOGGLE_BTN_WIDTH = 136
local DIAMOND_ROW_Y = AUTO_AIM_ROW_Y + ROW_HEIGHT + ROW_GAP_Y
local DIAMOND_LABEL_WIDTH = 384
local DIAMOND_BUY_BTN_X = AUTO_AIM_TOGGLE_BTN_X
local DIAMOND_BUY_BTN_WIDTH = AUTO_AIM_TOGGLE_BTN_WIDTH
local ROW_BTN_HEIGHT = 44
local FONT_SIZE_HEADER = 24
local FONT_SIZE_BODY = 20
local FONT_SIZE_BUTTON = 20
local PANEL_IMAGE = "official://image/11017"
local BUTTON_NORMAL_IMAGE = "official://image/10047"
local BUTTON_PRESSED_IMAGE = "official://image/10048"

local function safe_call(fn, ...)
  if type(fn) == "function" then
    return fn(...)
  end
  return nil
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
    colors = {
      white = Color.New(255, 255, 255, 255),
      disabled = Color.New(160, 170, 185, 255),
      buttonText = Color.New(13, 34, 54, 255),
      background = Color.New(15, 38, 62, 210),
    },
    viewState = shop_view.new(),
    runtimeInstance = nil,
    uiBuilt = false,
    rootNode = nil,
    childNodes = {},
    headerLabel = nil,
    statusLabel = nil,
    retryButton = nil,
    reconcileButton = nil,
    itemWidgets = {},
    connections = {},
    ammoShopState = ammo_shop_rules.new({ customImages = customImages }),
    ammoShopWidgets = nil,
    ammoShopUiBuilt = false,
    lastSnapshot = nil,
    sfx = local_sfx.new(),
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
    Anchor = Vector2.New(0, 1),
    Position = Vector2.New(x, parent.Size.y - y),
    Size = Vector2.New(w, h),
    Text = text,
    TextColor = self.colors.white,
    TextHorizontalAlignment = Enums.EUITextHorizontalAlignment.Left,
    TextVerticalAlignment = Enums.EUITextVerticalAlignment.Center,
    TouchEnabled = false,
    FontSize = fontSize or FONT_SIZE_HEADER,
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
    Anchor = Vector2.New(0, 1),
    Position = Vector2.New(x, parent.Size.y - y),
    Size = Vector2.New(w, h),
    ButtonText = text,
    NormalImage = BUTTON_NORMAL_IMAGE,
    PressImage = BUTTON_PRESSED_IMAGE,
    DisableImage = BUTTON_NORMAL_IMAGE,
    ButtonNormalColor = self.colors.white,
    ButtonDisableColor = self.colors.disabled,
    ButtonTextColor = self.colors.buttonText,
    ButtonTextFontSize = FONT_SIZE_BUTTON,
    TouchEnabled = true,
    SwallowTouchEnabled = true,
    Disabled = true,
    Visible = true,
  })
  if btn then
    self.childNodes[#self.childNodes + 1] = btn
    if self.interruptInput then
      self.connections[#self.connections + 1] = btn.OnTouchBegan:Connect(self.interruptInput)
    end
    if btn.OnClicked and type(onClicked) == "function" then
      self.connections[#self.connections + 1] = btn.OnClicked:Connect(function()
        safe_call(self.interruptInput)
        onClicked()
      end)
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

  -- EUI 从父节点左下角计位，面板和行统一以左上角为锚点。
  local container = game:CreateUnit("EUIImage", {
    Parent = parentRoot,
    Name = "m0_sample_shop_panel",
    Anchor = Vector2.New(0, 1),
    Position = Vector2.New(PANEL_LEFT_X, parentRoot.Size.y - PANEL_TOP_MARGIN),
    Size = Vector2.New(PANEL_WIDTH, PANEL_HEIGHT),
    Image = PANEL_IMAGE,
    Color = self.colors.background,
    TouchEnabled = true,
    SwallowTouchEnabled = true,
    LocalZOrder = 10,
    Visible = true,
  })
  if not container then
    return false
  end

  self.rootNode = container
  if self.interruptInput then
    self.connections[#self.connections + 1] = container.OnTouchBegan:Connect(self.interruptInput)
  end
  self.headerLabel = self:_create_label(
    container,
    "m0_shop_header",
    CONTENT_LEFT_X,
    HEADER_POS_Y,
    HEADER_WIDTH,
    HEADER_HEIGHT,
    "海战商店 | 万贝里: 0 | 钻石: 0",
    FONT_SIZE_HEADER
  )
  self.statusLabel = self:_create_label(
    container,
    "m0_recovery_status",
    CONTENT_LEFT_X,
    STATUS_ROW_Y,
    STATUS_LABEL_WIDTH,
    STATUS_ROW_HEIGHT,
    "同步状态: 恢复中",
    FONT_SIZE_BODY
  )
  self.retryButton = self:_create_button(
    container,
    "m0_retry_sync_btn",
    RETRY_BTN_X,
    STATUS_ROW_Y + 2,
    ACTION_BTN_WIDTH,
    ACTION_BTN_HEIGHT,
    "重试",
    function()
      self:request_retry_sync()
    end
  )
  self.reconcileButton = self:_create_button(
    container,
    "m0_reconcile_btn",
    RECONCILE_BTN_X,
    STATUS_ROW_Y + 2,
    ACTION_BTN_WIDTH,
    ACTION_BTN_HEIGHT,
    "核对",
    function()
      self:request_reconcile()
    end
  )

  local autoAimLabel = self:_create_label(
    container,
    "m0_auto_aim_status",
    CONTENT_LEFT_X,
    AUTO_AIM_ROW_Y,
    AUTO_AIM_LABEL_WIDTH,
    ROW_HEIGHT,
    "自瞄: 恢复中",
    FONT_SIZE_BODY
  )
  local autoAimBuyBtn = self:_create_button(
    container,
    "m0_auto_aim_buy_btn",
    AUTO_AIM_BUY_BTN_X,
    AUTO_AIM_ROW_Y,
    AUTO_AIM_BUY_BTN_WIDTH,
    ROW_BTN_HEIGHT,
    "购买",
    function()
      self:request_open_purchase_panel(catalog.BUSINESS_IDS.AUTO_AIM)
    end
  )
  local autoAimToggleBtn = self:_create_button(
    container,
    "m0_auto_aim_toggle_btn",
    AUTO_AIM_TOGGLE_BTN_X,
    AUTO_AIM_ROW_Y,
    AUTO_AIM_TOGGLE_BTN_WIDTH,
    ROW_BTN_HEIGHT,
    "自瞄: 关闭",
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

  local diamondLabel = self:_create_label(
    container,
    "m0_diamond_100_status",
    CONTENT_LEFT_X,
    DIAMOND_ROW_Y,
    DIAMOND_LABEL_WIDTH,
    ROW_HEIGHT,
    "100钻石: 恢复中",
    FONT_SIZE_BODY
  )
  local diamondBuyBtn = self:_create_button(
    container,
    "m0_diamond_100_buy_btn",
    DIAMOND_BUY_BTN_X,
    DIAMOND_ROW_Y,
    DIAMOND_BUY_BTN_WIDTH,
    ROW_BTN_HEIGHT,
    "购买",
    function()
      self:request_open_purchase_panel(catalog.BUSINESS_IDS.DIAMOND_100)
    end
  )
  self.itemWidgets[catalog.BUSINESS_IDS.DIAMOND_100] = {
    label = diamondLabel,
    buyButton = diamondBuyBtn,
  }

  self.market = market.build(self, parentRoot)
  self:_ensure_ammo_shop_ui(parentRoot)
  self.uiBuilt = true
  self:render()
  return true
end

function PanelMethods:render()
  if not self.uiBuilt then
    return
  end
  local summary = shop_view.get_status_summary(self.viewState)
  if self.headerLabel then
    self.headerLabel.Text = string.format(
      "海战商店 | 万贝里: %d | 钻石: %d",
      tonumber(self.ammoShopState.balance) or 0,
      tonumber(summary.diamondBalance) or 0
    )
  end
  if self.statusLabel then
    local reason = summary.lastRejectReason or summary.lastBlockReason
    if type(reason) == "string" and #reason > 0 then
      self.statusLabel.Text = string.format("同步状态: %s (%s)", summary.recoveryLabel, reason)
    else
      self.statusLabel.Text = string.format("同步状态: %s", summary.recoveryLabel)
    end
  end
  if self.retryButton then
    set_button_enabled(self.retryButton, summary.canRetrySync)
  end
  if self.reconcileButton then
    set_button_enabled(self.reconcileButton, summary.canReconcile)
  end

  local autoAimView = shop_view.get_item_view(self.viewState, catalog.BUSINESS_IDS.AUTO_AIM)
  local autoAimWidgets = self.itemWidgets[catalog.BUSINESS_IDS.AUTO_AIM]
  if autoAimWidgets then
    if autoAimWidgets.label then
      autoAimWidgets.label.Text = string.format("自瞄: %s", autoAimView.statusLabel)
    end
    if autoAimWidgets.buyButton then
      autoAimWidgets.buyButton.ButtonText = autoAimView.priceLabel
      set_button_enabled(autoAimWidgets.buyButton, autoAimView.canOpenPanel)
    end
    if autoAimWidgets.toggleButton then
      set_button_enabled(autoAimWidgets.toggleButton, autoAimView.canToggleAutoAim)
      autoAimWidgets.toggleButton.ButtonText = autoAimView.autoAimEnabled and "自瞄: 开启" or "自瞄: 关闭"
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
      diamondWidgets.buyButton.ButtonText = diamondView.priceLabel
      set_button_enabled(diamondWidgets.buyButton, diamondView.canOpenPanel)
    end
  end
  self:_render_ammo_shop()
  market.render(self)
  if self.onShopChanged then
    self.rootNode.Visible = summary.canRetrySync or summary.recoveryStatus == constants.RECOVERY_STATUS.FAILED
    for _, button in ipairs(self.market.entries) do button.Visible = false end
    if self.ammoShopWidgets then self.ammoShopWidgets.entryButton.Visible = false end
    self.onShopChanged(self)
  end
  self:_sync_death_shop_notice()
end

function PanelMethods:send_shop_action(action, id)
  local runtime = self.runtimeInstance
  local message = shop_view.request_action(self.viewState, runtime.syncState, action, id)
  if message then runtime:send_message(message) end
end

local function cancel_open_request(state)
  if state.activePanel and state.activePanel.opening then shop_view.handle_panel_cancelled(state) end
end

function PanelMethods:open_market(tab)
  cancel_open_request(self.viewState)
  self.ammoShopState.open = false
  self.market.tab, self.market.page = tab, 1
  self:render()
end

function PanelMethods:close_market()
  cancel_open_request(self.viewState)
  self.market.tab = nil
  self:render()
end

function PanelMethods:is_market_open()
  return self.market ~= nil and (self.market.tab ~= nil or self.market.packId ~= nil)
end

function PanelMethods:_get_clock()
  local rt = self.runtimeInstance
  if rt and type(rt.elapsedSeconds) == "number" then
    return rt.elapsedSeconds
  end
  return 0
end

function PanelMethods:_get_server_now()
  local ok, serverNow = pcall(function()
    return game:GetService("World"):GetServerTime()
  end)
  if ok and type(serverNow) == "number" then
    return serverNow
  end
  return self:_get_clock()
end

function PanelMethods:_current_snapshot()
  local rt = self.runtimeInstance
  return (rt and (rt.currentSnapshot or (rt.syncState and rt.syncState.currentSnapshot)))
    or self.lastSnapshot
end

function PanelMethods:_ensure_ammo_shop_ui(parentRoot)
  if self.ammoShopUiBuilt and self.ammoShopWidgets and self.ammoShopWidgets.root then
    return true
  end
  local rootParent = parentRoot or self:_get_eui_root()
  if not rootParent then
    return false
  end
  local ok, widgets = pcall(ammo_shop_eui.build, self, rootParent, ammo_shop_rules.CATEGORIES)
  if not ok or not widgets then
    return false
  end
  self.ammoShopWidgets = widgets
  self.ammoShopUiBuilt = true
  return true
end

function PanelMethods:_render_ammo_shop()
  if not self.ammoShopUiBuilt then
    return
  end
  local view = ammo_shop_rules.project(
    self.ammoShopState, self:_get_clock(), self:_get_server_now(), self.ammoShopWidgets.category.ids
  )
  ammo_shop_eui.render(self.ammoShopWidgets, view)
  return view
end

function PanelMethods:_sync_ammo_from_snapshot()
  local snapshot = self:_current_snapshot()
  if snapshot then
    local previousDeath = self.ammoShopState.deathId
    local applied = ammo_shop_rules.apply_snapshot(self.ammoShopState, snapshot, self:_get_clock())
    local death = snapshot.combat and snapshot.combat.death
    if death and (death.id ~= previousDeath or applied.reentered or self.shopEpoch ~= snapshot.connectionEpoch) then
      self.ammoShopState.deathShopNotified = false
      if death.paused then self.ammoShopState.deathShopNotified = nil end
      self.shopOperation = nil
    end
    self.shopEpoch = snapshot.connectionEpoch
    local active = self.viewState.activePanel
    if active and active.opening and death then
      local count = catalog.REVIVE_COUNT_FIELDS[active.businessId]
      if death.settling or (count and (death[count] or 0) > 0) then
        shop_view.handle_panel_cancelled(self.viewState)
      end
    end
    if applied.reentered and self.ammoShopState.open then
      self.ammoShopState.open = false
    end
    self:_sync_death_shop_notice()
  end
end

function PanelMethods:_send_ammo_ship_action(intent)
  local rt = self.runtimeInstance
  if not rt or type(rt.send_ship_action) ~= "function" then
    return false, "ship_action_unavailable"
  end
  local ok, msg, reason = pcall(rt.send_ship_action, rt, intent)
  if not ok then
    return false, "send_failed"
  end
  if type(msg) == "table" and msg.accepted == false then
    return false, msg.reason or reason or "send_failed"
  end
  if msg == nil or msg == false then
    return false, reason or "send_failed"
  end
  return true, msg
end

function PanelMethods:is_purchase_panel_open()
  return self.viewState.activePanel ~= nil
end

function PanelMethods:_sync_death_shop_notice()
  local active = self.viewState.activePanel
  local state = self.ammoShopState
  if active and ((active.expiresAt and self:_get_clock() >= active.expiresAt)
    or (active.deathId and active.deathId ~= state.deathId)) then
    shop_view.handle_panel_cancelled(self.viewState, active.businessId)
  end
  local shouldNotify = state.dead and (state.open or self:is_market_open() or self:is_purchase_panel_open())
  if shouldNotify ~= state.deathShopNotified then
    local sent, msg = self:_send_ammo_ship_action({ action = "shop", open = shouldNotify })
    if sent then
      state.deathShopNotified = shouldNotify
      self.shopOperation = msg.operationId
    end
  end
end

function PanelMethods:open_ammo_shop()
  if not self.ammoShopState.open then self.ammoShopState.notice = nil end
  local snapshot = self:_current_snapshot()
  if snapshot then
    ammo_shop_rules.apply_snapshot(self.ammoShopState, snapshot, self:_get_clock())
  end
  self.ammoShopState.open = true
  if self.market then self:close_market() end
  safe_call(self.interruptInput)
  if self:_ensure_ui() then
    self:_ensure_ammo_shop_ui()
  end
  self:_sync_death_shop_notice()
  self:_render_ammo_shop()
  return true
end

function PanelMethods:close_ammo_shop()
  self.ammoShopState.open = false
  self:_sync_death_shop_notice()
  self:_render_ammo_shop()
  return true
end

function PanelMethods:is_ammo_shop_open()
  return self.ammoShopState.open == true
end

function PanelMethods:request_purchase_ammo(ammoId)
  local state = self.ammoShopState
  local snapshot = self:_current_snapshot()
  if snapshot and not state.hasSnapshot then
    ammo_shop_rules.apply_snapshot(state, snapshot, self:_get_clock())
  end
  local res = ammo_shop_rules.request_purchase(state, ammoId, self:_get_clock())
  if res.action == "send_ship_action" then
    local sent, msgOrReason = self:_send_ammo_ship_action(res.intent)
    res.sent = sent
    if sent then
      local operationId = type(msgOrReason) == "table" and msgOrReason.operationId or nil
      ammo_shop_rules.bind_operation(state, "purchase", res.ammoId, operationId)
    else
      ammo_shop_rules.fail_pending_send(state, "purchase", res.ammoId, msgOrReason, self:_get_clock())
    end
  end
  self:_render_ammo_shop()
  return res
end

function PanelMethods:request_select_ammo(ammoId)
  local state = self.ammoShopState
  local snapshot = self:_current_snapshot()
  if snapshot and not state.hasSnapshot then
    ammo_shop_rules.apply_snapshot(state, snapshot, self:_get_clock())
  end
  local res = ammo_shop_rules.request_select(state, ammoId, self:_get_clock())
  if res.action == "send_ship_action" then
    local sent, msgOrReason = self:_send_ammo_ship_action(res.intent)
    res.sent = sent
    if sent then
      local operationId = type(msgOrReason) == "table" and msgOrReason.operationId or nil
      ammo_shop_rules.bind_operation(state, "select", res.ammoId, operationId)
    else
      ammo_shop_rules.fail_pending_send(state, "select", res.ammoId, msgOrReason, self:_get_clock())
    end
  end
  self:_render_ammo_shop()
  return res
end

function PanelMethods:handle_weapon_receipt(runtimeInstance, msg)
  if runtimeInstance then
    self.runtimeInstance = runtimeInstance
  end
  local res = ammo_shop_rules.apply_receipt(self.ammoShopState, msg, self:_get_clock())
  if res.action == "applied" and msg.accepted == true
    and (msg.action == "purchase_ammo" or msg.action == "purchase_equipment") then
    self:_play_purchase_sfx()
  end
  self:_sync_ammo_from_snapshot()
  if res.action ~= "unhandled" then
    self:_render_ammo_shop()
  end
  return res
end

function PanelMethods:_play_purchase_sfx()
  if self.sfx then
    self.sfx:play("sfx_shop_purchase", self:_get_clock())
  end
end

function PanelMethods:get_ammo_shop_state()
  self:_sync_ammo_from_snapshot()
  self:_render_ammo_shop()
  local view = ammo_shop_rules.project(
    self.ammoShopState, self:_get_clock(), self:_get_server_now()
  )
  view.positions = self:get_ammo_shop_positions()
  view.isWeaponInputBlockedOpen = self:is_ammo_shop_open()
  return view
end

function PanelMethods:get_ammo_shop_positions()
  if not self.ammoShopUiBuilt then
    self:_ensure_ammo_shop_ui()
  end
  return ammo_shop_eui.compute_positions(self.ammoShopWidgets)
end

function PanelMethods:get_confirmed_purchase()
  return self.ammoShopState.lastConfirmedPurchase
end

function PanelMethods:request_retry_sync()
  if self.runtimeInstance and type(self.runtimeInstance.retry_sync) == "function" then
    return self.runtimeInstance:retry_sync()
  end
  return nil
end

function PanelMethods:request_reconcile(businessId)
  local res = shop_view.request_reconcile(self.viewState, businessId, "manual_refresh")
  if res.action == "send_reconcile_request" and self.runtimeInstance and self.runtimeInstance.send_message then
    self.viewState.reconciling = true
    self:render()
    self.runtimeInstance:send_message(res.message)
  end
  return res
end

function PanelMethods:notify_panel_cancelled(businessId)
  local res = shop_view.handle_panel_cancelled(self.viewState, businessId)
  self:_sync_death_shop_notice()
  self:render()
  return res
end

function PanelMethods:request_open_purchase_panel(businessId)
  if self:is_purchase_panel_open() or not self.runtimeInstance or not self.runtimeInstance.send_message then
    return { action = "blocked" }
  end
  local res = shop_view.request_open_panel(self.viewState, businessId, self.runtimeInstance.syncState)
  if res.action == "send_open_panel_request" then
    self.viewState.activePanel.expiresAt = self:_get_clock() + OPEN_TIMEOUT_SECONDS
    self:_sync_death_shop_notice()
    self.runtimeInstance:send_message(res.message)
  end
  self:render()
  return res
end

function PanelMethods:request_toggle_auto_aim(enabled)
  local sync = self.runtimeInstance and self.runtimeInstance.syncState
  local res = shop_view.request_toggle_auto_aim(self.viewState, enabled, sync)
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
    -- 新客户端没有上局入场的历史，只有本人快照能确认当前入场。
    local snapshot = self:_current_snapshot()
    if snapshot and snapshot.entryId ~= payload.entryId then return true end
    local previous
    if self.viewState.hasShopSync and self.viewState.entryId == payload.entryId then
      previous = {}
      for id, item in pairs(self.viewState.rawItems or {}) do
        previous[id] = { owned = item.owned == true, creditedCount = item.creditedCount or 0 }
      end
    end
    local result = shop_view.apply_shop_state_sync(self.viewState, payload)
    if result.action == "applied" and previous then
      for _, item in ipairs(payload.items or {}) do
        local old = previous[item.businessId]
        if old and ((item.owned == true and not old.owned)
          or (type(item.creditedCount) == "number" and item.creditedCount > old.creditedCount)) then
          self:_play_purchase_sfx()
          break
        end
      end
    end
    self:_ensure_ui()
    self:render()
    return true
  end

  if payload.type == constants.MESSAGE_TYPES.SHOP_OPEN_PANEL_RESULT then
    self:_sync_death_shop_notice()
    local action = shop_view.handle_open_panel_result(self.viewState, payload)
    if action.action == "show_purchase_panel" then
      safe_call(self.interruptInput)
      local localPlayer = self:_get_local_player()
      local opened = false
      if localPlayer and self.commodityService and self.commodityService.ShowGoodsPurchasePanel then
        opened = pcall(
          self.commodityService.ShowGoodsPurchasePanel,
          self.commodityService,
          localPlayer,
          action.rawId,
          action.showTimeSeconds
        )
      end
      if not opened then
        shop_view.handle_panel_cancelled(self.viewState, action.businessId)
      elseif action.showTimeSeconds > 0 then
        self.viewState.activePanel.expiresAt = self:_get_clock() + action.showTimeSeconds
      end
    end
    self:_sync_death_shop_notice()
    self:render()
    return true
  end

  if (payload.action == "purchase_ammo" or payload.action == "purchase_equipment" or payload.action == "select_ammo")
    and payload.accepted ~= nil and payload.operationId ~= nil then
    self:handle_weapon_receipt(runtimeInstance, payload)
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
  self.statusLabel = nil
  self.retryButton = nil
  self.reconcileButton = nil
  self.itemWidgets = {}
  self.uiBuilt = false
  self.market = nil
  self.ammoShopWidgets = nil
  self.ammoShopUiBuilt = false
  self.ammoShopState.open = false
  self.ammoShopState.deathShopNotified = false
end

function shop_panel.compose_runtime_hooks(panel, baseHooks)
  local base = type(baseHooks) == "table" and baseHooks or {}
  local composed = shallow_copy_hooks(base)

  panel.onShopChanged = base.onShopChanged
  panel.interruptInput = function()
    safe_call(base.onInputInterrupted, panel.runtimeInstance)
  end
  -- 系统购买窗没有关闭信号。恢复驾驶或开火时，清除之前的开窗状态。
  composed.onPlayInput = function(runtimeInstance)
    if panel:is_purchase_panel_open() then panel:notify_panel_cancelled() end
    safe_call(base.onPlayInput, runtimeInstance)
  end
  composed.isWeaponInputBlocked = function(point)
    if market.contains(panel.market, point) then return true end
    local root = panel.rootNode
    if root and root.Visible then
      local ok, hit = pcall(function() return root:HitTest(point) end)
      if (ok and hit) or (not ok and ammo_shop_eui.is_point_inside(root, point)) then
        return true
      end
    end
    if panel:is_ammo_shop_open() and panel.ammoShopWidgets then
      if ammo_shop_eui.is_point_inside(panel.ammoShopWidgets.root, point) then
        return true
      end
    end
    if panel.ammoShopWidgets and panel.ammoShopWidgets.entryButton then
      if ammo_shop_eui.is_point_inside(panel.ammoShopWidgets.entryButton, point) then
        return true
      end
    end
    return safe_call(base.isWeaponInputBlocked, point)
  end

  composed.onSnapshotApplied = function(runtimeInstance, snapshot)
    panel.runtimeInstance = runtimeInstance
    if snapshot then
      panel.lastSnapshot = snapshot
      shop_view.apply_recovery_status(panel.viewState, snapshot.recoveryStatus, snapshot)
      panel:_sync_ammo_from_snapshot()
      panel:_ensure_ui()
      panel:render()
    end
    safe_call(base.onSnapshotApplied, runtimeInstance, snapshot)
  end

  composed.onSyncStatusChanged = function(runtimeInstance, recoveryStatus, detail)
    panel.runtimeInstance = runtimeInstance
    shop_view.apply_recovery_status(panel.viewState, recoveryStatus, detail)
    panel:_ensure_ui()
    panel:render()
    safe_call(base.onSyncStatusChanged, runtimeInstance, recoveryStatus, detail)
  end

  composed.onWeaponReceipt = function(runtimeInstance, msg)
    panel:handle_weapon_receipt(runtimeInstance, msg)
    safe_call(base.onWeaponReceipt, runtimeInstance, msg)
  end

  composed.onWeaponTimeout = function(runtimeInstance, operationId)
    panel.runtimeInstance = runtimeInstance
    if operationId == panel.shopOperation then
      panel.shopOperation = nil
      panel.ammoShopState.deathShopNotified = nil
      panel:_sync_death_shop_notice()
    end
    if ammo_shop_rules.handle_timeout(panel.ammoShopState, operationId, panel:_get_clock()) then
      panel:_render_ammo_shop()
    end
    safe_call(base.onWeaponTimeout, runtimeInstance, operationId)
  end

  composed.onCustomMessage = function(runtimeInstance, payload)
    if panel:handle_server_message(runtimeInstance, payload) then
      return true
    end
    return safe_call(base.onCustomMessage, runtimeInstance, payload)
  end

  composed.onHeartbeat = function(runtimeInstance, deltaTime, elapsedSeconds)
    panel.runtimeInstance = runtimeInstance
    if not panel.uiBuilt then
      panel:_ensure_ui()
    end
    panel:_sync_ammo_from_snapshot()
    ammo_shop_rules.tick(panel.ammoShopState, panel:_get_clock())
    if panel:is_ammo_shop_open() then
      panel:_render_ammo_shop()
    end
    safe_call(base.onHeartbeat, runtimeInstance, deltaTime, elapsedSeconds)
  end

  composed.onStop = function(runtimeInstance)
    panel:stop()
    safe_call(base.onStop, runtimeInstance)
  end

  return composed
end

return shop_panel
