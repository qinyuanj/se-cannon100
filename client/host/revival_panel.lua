local assets = require("common.assets.official_catalog")
local catalog = require("common.core.catalog")
local growth_rules = require("common.domain.growth")
local skill_view = require("client.rules.skill_view")
local shop_view = require("client.rules.shop_view")
local set_button_enabled = require("client.host.set_button_enabled")

local revival_panel = {}
local Methods = {}
Methods.__index = Methods

local routes = { "revive_now", "revive_safe" }

local function penalty(growth)
  if growth.level == 1 then return "保留等级和技能，清空本级经验" end
  local last = skill_view.skill_meta(growth.skills[#growth.skills])
  local loss = last and "  ·  失去" .. last.name or ""
  return string.format("降至 %d 级  ·  清空本级经验%s", growth.level - 1, loss)
end

function Methods:build()
  local player = game:GetService("Players").LocalPlayer
  local manager = player and player.PlayerGui and player.PlayerGui.EuiManager
  local parent = manager and manager:GetRootNode()
  if not parent then return end
  local screen = parent.Size
  local scale = math.min(1, screen.x / 960, screen.y / 540)
  local function size(x, y) return Vector2.New(x * scale, y * scale) end
  local center = Vector2.New(0.5, 0.5)
  local world = game:GetService("World")
  local root = world:CreateUnit("EUILayout", {
    Parent = parent, Name = "revival_root", Anchor = Vector2.New(0, 0), Size = screen,
    Position = Vector2.New(0, 0), LocalZOrder = 90, TouchEnabled = false, Visible = true,
  })
  world:CreateUnit("EUIImage", {
    Parent = root, Name = "revival_shade", Image = "official://image/11017",
    Anchor = Vector2.New(0, 0), Size = screen, Position = Vector2.New(0, 0),
    Opacity = 0.6, Color = Color.New(5, 19, 36, 255), TouchEnabled = true, SwallowTouchEnabled = true,
  })
  self.renderedDeath, self.root = nil, root
  local panel = world:CreateUnit("EUIImage", {
    Parent = root, Name = "revival_panel", Image = "official://image/11017", LocalZOrder = 1,
    Anchor = center, Size = size(892, 448), Position = Vector2.New(screen.x / 2, screen.y / 2),
    Color = Color.New(14, 39, 61, 245), TouchEnabled = true, SwallowTouchEnabled = true,
  })
  local function label(name, y, font, color, x, width)
    return world:CreateUnit("EUITextLabel", {
      Parent = panel, Name = name, Anchor = center, Position = size(x or 446, y), Size = size(width or 840, font + 16),
      Text = "", TextColor = color, FontSize = math.floor(font * scale),
      TextHorizontalAlignment = Enums.EUITextHorizontalAlignment.Center,
      TextVerticalAlignment = Enums.EUITextVerticalAlignment.Center, TouchEnabled = false,
    })
  end
  local function button(name, text, x, y, width, color, onClick)
    local node = world:CreateUnit("EUIButton", {
      Parent = panel, Name = name, Anchor = center, Position = size(x, y), Size = size(width, 68),
      NormalImage = "official://image/10047", PressImage = "official://image/10048",
      DisableImage = "official://image/10047", ButtonDisableColor = Color.New(145, 158, 172, 255),
      ButtonNormalColor = color, ButtonText = text, ButtonTextColor = Color.New(10, 30, 47, 255),
      ButtonTextFontSize = math.floor(23 * scale), TouchEnabled = true, SwallowTouchEnabled = true,
    })
    self.connections[#self.connections + 1] = node.OnClicked:Connect(onClick)
    return node
  end
  local gold, cyan = Color.New(255, 213, 100, 255), Color.New(121, 225, 255, 255)
  local white = Color.New(244, 249, 255, 255)
  self.timer = label("revival_timer", 393, 32, gold)
  self.penalty = label("revival_penalty", 334, 21, white)
  self.hint = label("revival_hint", 292, 20, cyan)
  self.details = {}
  for index, route in ipairs(routes) do
    local x = index == 1 and 237 or 655
    self.details[route] = label(route .. "_detail", 244, 20, white, x, 392)
    self.buttons[route] = button(route, "", x, 180, 392, index == 1 and cyan or gold, function()
      self:use(route)
    end)
    world:CreateUnit("EUIImage", {
      Parent = self.buttons[route], Name = "icon_" .. route, Anchor = center,
      Position = size(36, 34), Size = size(44, 44), TouchEnabled = false,
      Image = assets.get_entry("icon_goods_" .. route).assetUri,
    })
  end
  self.shopButton = button("revival_shop", "配件商店", 446, 78, 244, white, function()
    if self.shop:is_purchase_panel_open() then
      self.shop:notify_panel_cancelled()
    else
      self.shop:open_ammo_shop()
    end
    self:update()
  end)
  self.connections[#self.connections + 1] = root.Destroying:Connect(function() self.root = nil end)
end

function Methods:use(route)
  if not self.death or self.death.settling or self.pending or self.shop:is_purchase_panel_open() then return end
  if (self.death[catalog.REVIVE_COUNT_FIELDS[route]] or 0) == 0 then
    self.notice = nil
    self.shop:request_open_purchase_panel(route)
    self:update()
    return
  end
  local msg = self.runtime:send_ship_action({ action = "revive", route = route, deathId = self.death.id })
  self.pending = msg and msg.operationId
  self.notice = nil
  if not msg then self.notice = "暂时无法使用，请稍后再试" end
  self:update()
end

function Methods:update()
  local death = self.death
  if not death then return end
  if not self.root then self:build() end
  if not self.root then return end
  local open = self.shop:is_ammo_shop_open() or self.shop:is_market_open()
  if self.root.Visible == open then self.root.Visible = not open end
  if open then return end
  local remaining = math.max(death.paused and 1 or 0, math.ceil(death.reviveAt - self.world:GetServerTime()))
  local purchase = self.shop:is_purchase_panel_open()
  if self.renderedDeath == death and self.remaining == remaining and self.renderedPending == self.pending
    and self.renderedPurchase == purchase and self.renderedShop == self.shop.viewState.lastShopSyncVersion then return end
  self.renderedShop = self.shop.viewState.lastShopSyncVersion
  self.renderedDeath, self.remaining, self.renderedPending = death, remaining, self.pending
  self.renderedPurchase = purchase
  self.shopButton.ButtonText = purchase and "继续回港" or "配件商店"
  self.timer.Text = death.settling and "正在安排泊位" or string.format(
    "普通复活  ·  免费  ·  剩 %d 秒（共 %d 秒）", remaining, growth_rules.revive_delay_seconds(self.growth.level)
  )
  self.penalty.Text = "普通与立即复活  ·  " .. penalty(self.growth)
  local hint = purchase and "购买期间倒计时停在最后 1 秒。返回后点「继续回港」"
    or "以下两种均跳过等待，免惩罚复活保留等级、经验、技能和待选"
  self.hint.Text = self.pending and "正在确认复活" or self.notice or hint
  for _, route in ipairs(routes) do
    local available = death[catalog.REVIVE_COUNT_FIELDS[route]] or 0
    local node = self.buttons[route]
    local item = shop_view.get_item_view(self.shop.viewState, route)
    local credited = available > 0 and "  ·  已到账" or ""
    self.details[route].Text = string.format("%s / 次  ·  剩 %d 次%s", item.priceLabel, available, credited)
    local action = available > 0 and "使用 1 次" or (item.canOpenPanel and "购买" or item.statusLabel)
    node.ButtonText = "    " .. item.title .. "  " .. action
    set_button_enabled(node, not self.pending and not purchase and not death.settling
      and (available > 0 or item.canOpenPanel))
  end
  set_button_enabled(self.shopButton, self.pending == nil and not death.settling)
end

function Methods:close()
  for _, connection in ipairs(self.connections) do connection:Disconnect() end
  self.connections, self.buttons, self.details = {}, {}, nil
  if self.root then self.root:RemoveFromParent() end
  self.root, self.pending, self.notice, self.death = nil, nil, nil, nil
  self.timer, self.hint, self.penalty, self.shopButton, self.renderedDeath = nil, nil, nil, nil, nil
end

function revival_panel.attach(shop, hooks)
  local panel = setmetatable({
    shop = shop, world = game:GetService("World"), connections = {}, buttons = {},
  }, Methods)
  local snapshot, heartbeat = hooks.onSnapshotApplied, hooks.onHeartbeat
  local receipt, timeout, stop = hooks.onWeaponReceipt, hooks.onWeaponTimeout, hooks.onStop
  hooks.onSnapshotApplied = function(runtime, message)
    snapshot(runtime, message)
    local state = message.combat
    if not state.death or not state.growth then
      if panel.death then panel:close() end
      return
    end
    if panel.death and panel.death.id ~= state.death.id then panel:close() end
    if panel.connectionEpoch ~= message.connectionEpoch then
      panel.pending, panel.notice = nil, nil
      panel.connectionEpoch = message.connectionEpoch
    end
    panel.runtime, panel.death, panel.growth = runtime, state.death, state.growth
    panel:update()
  end
  hooks.onHeartbeat = function(runtime, dt, elapsed)
    heartbeat(runtime, dt, elapsed)
    if panel.death then panel:update() end
  end
  hooks.onWeaponReceipt = function(runtime, msg)
    receipt(runtime, msg)
    if msg.action == "revive" and msg.operationId == panel.pending then
      panel.pending = nil
      if not msg.accepted then panel.notice = "复活次数不可用，普通复活继续倒计时" end
    end
  end
  hooks.onWeaponTimeout = function(runtime, id)
    if panel.pending == id then
      panel.pending, panel.notice = nil, "正在核对复活结果"
      runtime:retry_sync()
    end
    timeout(runtime, id)
  end
  hooks.onStop = function(runtime)
    panel:close()
    stop(runtime)
  end
  return panel
end

return revival_panel
