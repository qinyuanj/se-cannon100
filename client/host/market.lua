local catalog = require("common.core.catalog")
local icons = require("common.assets.official_catalog")
local shop_view = require("client.rules.shop_view")
local set_enabled = require("client.host.set_button_enabled")
local contains = require("client.host.ammo_shop").is_point_inside
local hasAssets, assets = pcall(require, "data.CustomAsset")
local images = hasAssets and assets.image

local market = {}
local ROWS = 5
local ROW_HEIGHT = 76
local WIDTH, HEIGHT = 700, 510
local PANEL_IMAGE = "official://image/11017"
local titles = { ships = "战舰商城", gold = "金豆商城" }
local pages = { ships = {}, gold = {} }
for _, id in ipairs(catalog.ORDERED_BUSINESS_IDS) do
  local list = catalog.get_default_item(id).diamondPrice and pages.ships or pages.gold
  list[#list + 1] = id
end

local function panel_image(panel, parent, key, width, height, layer)
  local node = game:CreateUnit("EUIImage", {
    Parent = parent, Name = "market_" .. key, Image = PANEL_IMAGE, Anchor = Vector2.New(0.5, 0.5),
    Position = Vector2.New(parent.Size.x / 2, parent.Size.y / 2), Size = Vector2.New(width, height),
    Color = Color.New(14, 39, 61, 250), LocalZOrder = layer, Visible = false,
    TouchEnabled = true, SwallowTouchEnabled = true,
  })
  panel.childNodes[#panel.childNodes + 1] = node
  if node.OnTouchBegan and panel.interruptInput then
    panel.connections[#panel.connections + 1] = node.OnTouchBegan:Connect(function()
      panel.interruptInput()
    end)
  end
  return node
end

local function icon(panel, parent, key, x, y, size)
  local node = game:CreateUnit("EUIImage", {
    Parent = parent, Name = "market_" .. key, Image = PANEL_IMAGE, Anchor = Vector2.New(0, 1),
    Position = Vector2.New(x, parent.Size.y - y), Size = Vector2.New(size, size), TouchEnabled = false,
  })
  panel.childNodes[#panel.childNodes + 1] = node
  return node
end

function market.build(panel, parent)
  local root = panel_image(panel, parent, "list", WIDTH, HEIGHT, 94)
  local pack = panel_image(panel, parent, "pack", 460, 218, 96)
  local ui = { root = root, pack = pack, rows = {}, entries = {}, shown = {}, page = 1 }
  local function button(container, key, x, y, width, title, click)
    local node = panel:_create_button(container, "market_" .. key, x, y, width, 42, title, click)
    set_enabled(node, true)
    return node
  end
  for index, key in ipairs({ "ships", "gold" }) do
    local entry = button(parent, key, 184 + (index - 1) * 152, 146, 140, titles[key], function()
      panel:open_market(key)
    end)
    entry.LocalZOrder = 95
    ui.entries[index] = entry
  end
  ui.title = panel:_create_label(root, "market_title", 22, 10, 540, 42, "", 23)
  button(root, "close", WIDTH - 110, 10, 90, "关闭", function() panel:close_market() end)
  for i = 1, ROWS do
    local y = 62 + (i - 1) * ROW_HEIGHT
    local row = {}
    ui.rows[i] = row
    row.icon = icon(panel, root, "icon_" .. i, 20, y, 64)
    row.name = panel:_create_label(root, "market_name_" .. i, 98, y, 304, 30, "", 21)
    row.status = panel:_create_label(root, "market_status_" .. i, 98, y + 30, 304, 30, "", 17)
    row.status.TextColor = Color.New(139, 220, 237, 255)
    row.action = button(root, "local_" .. i, 410, y + 10, 128, "", function()
      panel:send_shop_action(row.owned and "equip_skin" or "buy_skin", row.id)
    end)
    row.pay = button(root, "pay_" .. i, 550, y + 10, 130, "", function()
      panel:request_open_purchase_panel(row.id)
    end)
  end
  ui.default = button(root, "default", 20, 454, 140, "默认外观", function()
    panel:send_shop_action("equip_skin", "default")
  end)
  ui.reconcile = button(root, "reconcile", 180, 454, 130, "核对", function()
    panel:request_reconcile()
  end)
  ui.previous = button(root, "previous", 330, 454, 118, "上一页", function()
    ui.page = ui.page - 1
    panel:render()
  end)
  ui.pageLabel = panel:_create_label(root, "market_page", 476, 454, 70, 42, "", 20)
  ui.next = button(root, "next", 550, 454, 130, "下一页", function()
    ui.page = ui.page + 1
    panel:render()
  end)
  ui.packIcon = icon(panel, pack, "pack_icon", 28, 30, 96)
  ui.packName = panel:_create_label(pack, "market_pack_name", 154, 30, 290, 40, "", 28)
  ui.reward = panel:_create_label(pack, "market_reward", 154, 80, 290, 40, "", 22)
  ui.reward.TextColor = Color.New(255, 218, 115, 255)
  button(pack, "pack_close", 28, 150, 180, "稍后再说", function()
    ui.packId = nil
    panel:render()
  end)
  ui.buy = button(pack, "pack_buy", 232, 150, 200, "", function()
    panel:request_open_purchase_panel(ui.packId)
  end)
  return ui
end

local function render_row(row, view)
  local visible = view ~= nil
  row.name.Visible, row.status.Visible, row.icon.Visible, row.pay.Visible = visible, visible, visible, visible
  row.action.Visible = visible and view.diamondPrice ~= nil
  if not visible then return end
  row.id, row.owned = view.businessId, view.owned
  row.icon.Image = icons.icon_uri("icon_goods_" .. row.id, images)
  row.name.Text = view.title
  local count = view.owned and 1 or view.creditedCount
  local limit = view.permanentLimit > 0 and string.format("  %d/%d", count, view.permanentLimit) or ""
  row.status.Text = view.statusLabel .. limit .. view.detail
  row.pay.ButtonText = view.priceLabel
  set_enabled(row.pay, view.canOpenPanel)
  if row.action.Visible then
    row.action.ButtonText = view.owned and (view.equipped and "已装备" or "装备") or view.diamondPrice .. "钻石"
    set_enabled(row.action, view.canBuyDiamonds or (view.owned and not view.equipped))
  end
end

function market.render(panel)
  local ui, state = panel.market, panel.viewState
  if ui.entryId ~= state.entryId then
    ui.entryId, ui.tab, ui.packId, ui.shown = state.entryId, nil, nil, {}
  end
  if ui.packId and shop_view.get_item_view(state, ui.packId).owned then ui.packId = nil end
  local opened
  if not ui.packId and not panel:is_purchase_panel_open() then
    for _, id in ipairs({ "starter_pack", "ship_pack" }) do
      if (id == "starter_pack" or ui.tab == "ships") and not ui.shown[id]
        and shop_view.get_item_view(state, id).offer then
        ui.packId, ui.shown[id], opened = id, true, true
        break
      end
    end
  end
  ui.pack.Visible = ui.packId ~= nil
  ui.root.Visible = ui.tab ~= nil and not ui.pack.Visible
  if ui.packId then
    local view = shop_view.get_item_view(state, ui.packId)
    ui.packIcon.Image = icons.icon_uri("icon_goods_" .. ui.packId, images)
    ui.packName.Text, ui.reward.Text = view.title, view.detail
    ui.buy.ButtonText = view.priceLabel
    set_enabled(ui.buy, view.canOpenPanel)
    if opened then
      if panel.interruptInput then panel.interruptInput() end
      panel:send_shop_action("show_pack", ui.packId)
    end
  end
  if not ui.root.Visible then return end
  local ids = pages[ui.tab]
  local count = math.ceil(#ids / ROWS)
  ui.title.Text = string.format("%s     %d万贝里    %d钻石", titles[ui.tab],
    panel.ammoShopState.balance or 0, state.diamondBalance)
  ui.default.Visible = ui.tab == "ships"
  set_enabled(ui.reconcile, shop_view.get_status_summary(state).canReconcile)
  ui.pageLabel.Text = ui.page .. " / " .. count
  set_enabled(ui.previous, ui.page > 1)
  set_enabled(ui.next, ui.page < count)
  for index, row in ipairs(ui.rows) do
    local id = ids[(ui.page - 1) * ROWS + index]
    render_row(row, id and shop_view.get_item_view(state, id))
  end
end

function market.contains(ui, point)
  return ui and (contains(ui.root, point) or contains(ui.pack, point)
    or contains(ui.entries[1], point) or contains(ui.entries[2], point))
end

return market
