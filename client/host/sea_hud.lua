local constants = require("common.core.constants")
local protocol = require("common.protocol.sea_protocol")
local catalog = require("common.core.catalog")
local shop_view = require("client.rules.shop_view")
local set_enabled = require("client.host.set_button_enabled")
local layout = require("client.rules.hud_layout")
local currency = require("common.core.currency_format")
local widgets = require("client.host.hud_widgets")
local stats_panel = require("client.host.stats_panel")
local banner = require("client.host.broadcast_banner")
local activity_panel = require("client.host.activity_panel")
local activity_view = require("client.rules.activity_panel_view")
local stats_view = require("client.rules.stats_panel_view")

local sea_hud = {}
local Methods = {}
Methods.__index = Methods

local function build_top(ui, root)
    local rect = ui.geometry.topLevel.top5Bounty
    local top = ui:rect(root, "EUIImage", rect, nil, {
        Color = ui.colors.BG_PANEL, Opacity = layout.STYLE.BG_PANEL_ALPHA / 255,
    })
    local width, height = rect.width / ui.scale, rect.height / ui.scale
    local barHeight = layout.TOP5_COLLAPSED_HEIGHT
    local list = ui:list(top, "list_top5Rows", 0, barHeight, width, height - barHeight, false)
    local title, toggle
    toggle = ui:button(top, "btn_toggleTop5", 0, 0, width, barHeight, "", function()
        list.Visible = not list.Visible
        local h = list.Visible and rect.height or math.floor(barHeight * ui.scale + 0.5)
        top.Size = Vector2.New(rect.width, h)
        toggle.Position = Vector2.New(toggle.Position.x, h - toggle.Size.y / 2)
        title.Text = list.Visible and "赏格前五    收起" or "赏格前五    展开"
    end)
    toggle.ButtonNormalColor = ui.colors.ACCENT_GOLD
    title = ui:label(toggle, "label_top5Title", 0, 0, width, barHeight, "赏格前五    收起", 22, ui.colors.BG_SEA_DEEP)
    local rows = {}
    local rowHeight = (height - barHeight) / 5
    for i = 1, 5 do
        local row = ui:node(list, "EUILayout", "panel_top5Row_" .. i, 0, 0, width, rowHeight, { Visible = false })
        ui:label(row, "label_top5Rank_" .. i, 0, 0, 32, rowHeight, tostring(i), 20, ui.colors.ACCENT_GOLD)
        rows[i] = {
            root = row,
            name = ui:label(row, "label_top5Name_" .. i, 32, 0, 118, rowHeight, "", 18),
            bounty = ui:label(row, "label_top5Bounty_" .. i, 150, 0, width - 150, rowHeight, "", 17),
        }
    end
    return rows
end

function Methods:close()
    if self.stats.root.Visible then
        self.stats.root.Visible = false
        self:request("close")
    end
    self.activity.root.Visible = false
    self.mask.Visible = false
end

function Methods:enter(id)
    local shop = self.ui.hud.shop
    if not shop then return end
    self:close()
    if id == "stats" then
        self.mask.Visible, self.stats.root.Visible = true, true
        self.stats:select("realtime")
    elseif id == "activity" then
        self.mask.Visible, self.activity.root.Visible = true, true
        self:request_activity("refresh")
    elseif id == "accessory_shop" then
        shop:open_ammo_shop()
    elseif id == "gold_shop" or id == "skin_shop" then
        shop:open_market(id == "gold_shop" and "gold" or "ships")
    end
end

local function build_entries(self, root)
    local ui = self.ui
    local top = ui.geometry.topLevel
    local rect = top.topEntries
    local entries = ui:rect(root, "EUILayout", rect)
    for _, entry in ipairs(ui.geometry.entries) do
        local button = ui:button_rect(entries, entry, rect, entry.label, function() self:enter(entry.id) end)
        button.ButtonNormalColor = ui.hud.colors.cyan
        button.ButtonTextColor = ui.colors.BG_SEA_DEEP
        if entry.id == "activity" then
            self.badge = ui:label(button, "label_activityBadge", 110, 0, 32, 28, "", 20, ui.colors.ACCENT_RED)
        end
    end
    local wallet = ui:rect(root, "EUIImage", top.currencyBar, nil, { Color = ui.colors.BG_PANEL })
    self.beri = ui:label(wallet, "label_beriBalance", 0, 0, 230, 56, "", 19, ui.colors.ACCENT_GOLD)
    self.diamonds = ui:label(wallet, "label_diamondBalance", 230, 0, 150, 56, "", 19, ui.colors.ACCENT_BLUE)
end

local function build_steer(self, root)
    local ui = self.ui
    local rect = ui.geometry.topLevel.steerControl
    local panel = ui:rect(root, "EUILayout", rect)
    local size = rect.width / ui.scale
    local circle = "official://image/30013"
    ui:node(panel, "EUIImage", "img_steerBase", 0, 0, size, size, {
        Image = circle, Color = ui.colors.BG_SEA_DEEP, Opacity = 0.55,
    })
    self.knob = ui:node(panel, "EUIImage", "img_steerKnob", 0, 0, size / 3, size / 3, {
        Image = circle, Color = ui.colors.ACCENT_GOLD,
    })
    self.knob.Anchor = Vector2.New(0.5, 0.5)
    self.steerCenter = rect.width / 2
    self.steerRadius = (rect.width - self.knob.Size.x) / 2
    self:steer(0, 0)
end

function Methods:steer(x, y)
    if self.steerX == x and self.steerY == y then return end
    self.steerX, self.steerY = x, y
    self.knob.Position = Vector2.New(self.steerCenter + x * self.steerRadius, self.steerCenter + y * self.steerRadius)
end

local function build_actions(self, root)
    local ui = self.ui
    local frame, actions = ui.geometry.topLevel.actionCluster, ui.geometry.actions
    local cluster = ui:rect(root, "EUILayout", frame)
    self.weaponMount = { root = cluster, frame = frame, actions = actions }
    self.aim = ui:button_rect(cluster, actions.autoAimToggle, frame, "", function()
        local shop = ui.hud.shop
        if not shop then return end
        local current = shop_view.get_item_view(shop.viewState, catalog.BUSINESS_IDS.AUTO_AIM)
        shop:request_toggle_auto_aim(not current.autoAimEnabled)
    end)
    self.aim.ButtonDisableColor = ui.colors.TXT_SECONDARY
    self.aimState = ui:label(self.aim, "label_autoAimState", 0, 0, 104, 56, "自瞄未解锁", 18, ui.colors.BG_SEA_DEEP)
    self.sprint = ui:button_rect(cluster, actions.sprint, frame, "", function()
        ui.hud:_interrupt_input()
        ui.hud:_request_sprint()
    end)
    ui:node(self.sprint, "EUIImage", "img_冲刺图标", 30, 8, 44, 44, { Image = ui.hud.assetSelection.sprint })
    self.sprintRing = ui:cooldown(self.sprint, "ring_sprintCD")
    self.sprintLabel = ui:label(self.sprint, "label_冲刺", 0, 54, 104, 30, "冲刺", 19, ui.colors.BG_SEA_DEEP)
end

-- 按钮挂在主屏上，选卡面板仍统一处理按键、倒计时和输入拦截。
function Methods:mount_skills(bottom)
    ---@type HudWidgets
    local ui = self.ui
    local cluster = self.weaponMount
    local actions = cluster.actions
    local pending = ui:button_rect(bottom, ui.geometry.bottomBars.pendingSkill, ui.geometry.topLevel.bottomCenter, "")
    local repair = ui:button_rect(cluster.root, actions.damageControl, cluster.frame, "")
    local ram = ui:rect(cluster.root, "EUILayout", actions.ramStatus, cluster.frame)
    pending.Visible, repair.Visible = false, false
    ui:label(pending, "label_pendingSkill", 0, 0, 170, 30, "展开选卡", 18)
    ui:label(repair, "label_damageControl", 0, 8, 104, 36, "损管", 21, ui.colors.BG_SEA_DEEP)
    self.skillMount = {
        pending = pending, repair = repair,
        count = ui:label(pending, "label_pendingSkillCount", 166, 0, 54, 30, "", 20, ui.colors.ACCENT_GOLD),
        state = ui:label(repair, "label_damageControlState", 0, 44, 104, 36, "", 17, ui.colors.BG_SEA_DEEP),
        ring = ui:cooldown(repair, "ring_damageControlCD"),
        ram = ui:label(ram, "label_ramStatus", 0, 0, 132, 80, "", 19, ui.colors.ACCENT_GOLD),
    }
end

local function aim_text(aim)
    if not aim.owned then return "自瞄未解锁" end
    return aim.autoAimEnabled and "自瞄开启" or "自瞄关闭"
end

function Methods:show_wallet()
    local shop = self.ui.hud.shop
    if not shop then return end
    local aim = shop_view.get_item_view(shop.viewState, catalog.BUSINESS_IDS.AUTO_AIM)
    self.aimState.Text = aim_text(aim)
    self.aim.ButtonNormalColor = aim.autoAimEnabled and self.ui.colors.ACCENT_BLUE or self.ui.hud.colors.cyan
    set_enabled(self.aim, aim.canToggleAutoAim)
    self.beri.Text = currency.format_compact(shop.ammoShopState.balance) or "核对中"
    self.diamonds.Text = currency.format_diamond(shop.viewState.diamondBalance) or "核对中"
end

function sea_hud.Init(hud, root, screen)
    local ui = widgets.Init(hud, screen)
    local self = setmetatable({
        ui = ui, top = build_top(ui, root),
        requests = {}, banner = banner.Init(ui, root),
    }, Methods)
    build_actions(self, root)
    build_steer(self, root)
    self.mask = ui:node(root, "EUIImage", "mask_modalBackdrop", 0, 0, screen.x / ui.scale, screen.y / ui.scale, {
        Color = ui.colors.BG_SEA_DEEP, Opacity = 0.7, Visible = false, LocalZOrder = 100,
        TouchEnabled = true, SwallowTouchEnabled = true,
    })
    self.stats = stats_panel.Init(ui, root, function(mode, tab) self:request(mode, tab) end,
        function() self:close() end)
    build_entries(self, root)
    self.activity = activity_panel.Init(ui, root, self.badge, function(action) self:request_activity(action) end,
        function() self:close() end)
    self:show_wallet()
    return self
end

-- 同一连接可重建节点，序号跟随战斗 HUD，避免上一棵节点树的回包命中新订阅。
local function next_request_id(hud, kind)
    hud.seaRequestSerial = hud.seaRequestSerial + 1
    return kind .. ":" .. hud.seaRequestSerial
end

function Methods:request_activity(action)
    if not self.ready or (self.claiming and action == "sign_in") then return end
    self.activityId = next_request_id(self.ui.hud, "activity")
    self.claiming = self.claiming or action == "sign_in"
    self.activity:render(self.activityModel, self.claiming)
    self.runtime:send_message(protocol.build_activity_request(self.snapshot, self.activityId, action))
end

function Methods:receive_activity(msg)
    if msg.requestId then
        if msg.requestId ~= self.activityId then return end
        self.claiming, self.activityId = false, nil
    elseif self.activityVersion and msg.version <= self.activityVersion then
        return
    end
    if not self.activityVersion or msg.version > self.activityVersion then
        self.activityVersion = msg.version
        self.activityModel = activity_view.build(msg.state, msg.runtimeCtx)
    end
    self.activity:render(self.activityModel, self.claiming, msg.reason)
end

function Methods:request(mode, tabId)
    if not self.ready then return end
    local id = next_request_id(self.ui.hud, "stats")
    local message = protocol.build_stats_request(self.snapshot, id, mode, tabId)
    if mode ~= "hud" then self.requests.realtime, self.requests.history = nil, nil end
    if mode ~= "close" then self.requests[mode] = { id = id, tabId = tabId or "bounty" } end
    self.runtime:send_message(message)
end

function Methods:show_top(rows, playerId)
    local model = layout.build_top5_bounty(rows, { selfPlayerId = playerId })
    for i, item in ipairs(self.top) do
        local row = model.rows[i]
        item.root.Visible = row ~= nil
        item.name.Text = row and row.displayName or ""
        item.name.TextColor = row and row.isSelf and self.ui.colors.ACCENT_GREEN or self.ui.colors.TXT_PRIMARY
        item.bounty.Text = row and row.bountyText or ""
    end
end

function Methods:reset_scope(snapshot)
    self.entryId, self.epoch = snapshot.entryId, snapshot.connectionEpoch
    self.requests = {}
    self.banner:reset()
    self.claiming, self.activityId, self.activityModel, self.activityVersion = false, nil, nil, nil
    self.activity:render()
    self:show_top({})
end

local function ready(snapshot)
    return snapshot.entryId and snapshot.connectionEpoch
        and snapshot.recoveryStatus == constants.RECOVERY_STATUS.READY
end

function Methods:sync(runtime, snapshot)
    if not snapshot then return end
    self.runtime, self.snapshot = runtime, snapshot
    if self.entryId ~= snapshot.entryId or self.epoch ~= snapshot.connectionEpoch then
        self:reset_scope(snapshot)
    end
    self.ready = ready(snapshot)
    if snapshot.combat and snapshot.combat.death then self:close() end
    if self.ready then self:subscribe() end
end

function Methods:subscribe()
    if self.requests.hud then return end
    self:request("hud")
    if self.stats.root.Visible then
        local model = self.stats.model
        self.stats:select(model.mode, model.requestedTabId or model.tabId)
    elseif self.activity.root.Visible then
        self:request_activity("refresh")
    end
end

local function apply_rows(current, msg)
    local rows = {}
    if msg.baseVersion then
        for i = 1, msg.totalCount do rows[i] = current.rows[i] end
    end
    for _, row in ipairs(msg.rows) do rows[row.rank] = row end
    current.version, current.rows = msg.version, rows
    return rows
end

local function matches_request(current, msg)
    return current and current.id == msg.requestId and current.tabId == (msg.requestedTabId or msg.tabId)
end

local function apply_live(self, current, msg)
    if current.version and current.version >= msg.version then return end
    if msg.baseVersion and msg.baseVersion ~= current.version then
        self:request(msg.mode, msg.mode == "realtime" and msg.tabId or nil)
        return
    end
    local rows = apply_rows(current, msg)
    if msg.mode == "hud" then
        self:show_top(rows, msg.selfPlayerId)
    else
        self.stats:render(stats_view.build_realtime({ tabId = msg.tabId, rows = rows, selfPlayerId = msg.selfPlayerId }))
    end
end

function Methods:receive_stats(msg)
    local current = self.requests[msg.mode]
    if not matches_request(current, msg) then return end
    if msg.mode == "history" then
        self.requests.history = nil
        self.stats:render(stats_view.build_history(msg), msg.reason and "历史榜暂不可用，请重试" or nil)
        return
    end
    apply_live(self, current, msg)
end

function Methods:receive(msg)
    if not self.ready or not protocol.valid_message(msg, self.snapshot) then return false end
    if msg.type == constants.MESSAGE_TYPES.KILL_BROADCAST then
        self.banner:receive(msg.events)
    elseif msg.type == constants.MESSAGE_TYPES.ACTIVITY_SYNC then
        self:receive_activity(msg)
    elseif msg.type == constants.MESSAGE_TYPES.STATS_SYNC then
        self:receive_stats(msg)
    else
        return false
    end
    return true
end

return sea_hud
