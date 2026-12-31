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

local RANK_BADGE_HEX = { "#FF9F1C", "#4AA8FF", "#D98A4E", "#7A5236", "#7A5236" }

local function build_top(ui, root)
    local rect = ui.geometry.topLevel.top5Bounty
    -- 方案 Y：拆掉大矩形底盒，采用透明容器 + 16346 纯金斜尾书签头 + 逐行 15009 暖棕渐隐条。
    local top = ui:rect(root, "EUILayout", rect)
    local width, height = rect.width / ui.scale, rect.height / ui.scale
    local barHeight = layout.TOP5_COLLAPSED_HEIGHT
    local list = ui:list(top, "list_top5Rows", 0, barHeight + 4, width, height - barHeight - 4, false)
    local title, toggle
    toggle = ui:button(top, "btn_toggleTop5", 10, 0, width - 10, barHeight, "", function()
        list.Visible = not list.Visible
        local h = list.Visible and rect.height or math.floor(barHeight * ui.scale + 0.5)
        top.Size = Vector2.New(rect.width, h)
        toggle.Position = Vector2.New(toggle.Position.x, h - toggle.Size.y / 2)
        title.Text = list.Visible and "赏格前五    收起" or "赏格前五    展开"
    end, {
        image = widgets.IMAGE_BOOKMARK_GOLD,
        normalColor = ui.colors.NAME_NORMAL,
        pressColor = ui.colors.ACCENT_GOLD,
        nineSlice = false,
    })
    -- 左端探出小皇冠装饰
    ui:node(toggle, "EUIImage", "img_top5Crown", -10, -4, 46, 40, {
        Image = widgets.IMAGE_CROWN, Color = ui.colors.NAME_NORMAL,
    })
    title = ui:label(toggle, "label_top5Title", 34, 0, width - 48, barHeight, "赏格前五    收起",
        layout.FONT_BASE.TOP5_TITLE, ui.colors.TXT_PRIMARY, { outlineWidth = 3 })
    local rows = {}
    local rowHeight = (height - barHeight - 4) / 5
    local leftAlign = Enums and Enums.EUITextHorizontalAlignment and Enums.EUITextHorizontalAlignment.Left
    local rightAlign = Enums and Enums.EUITextHorizontalAlignment
        and (Enums.EUITextHorizontalAlignment.Right or Enums.EUITextHorizontalAlignment.Center)
    for i = 1, 5 do
        local row = ui:node(list, "EUILayout", "panel_top5Row_" .. i, 0, 0, width, rowHeight, { Visible = false })
        ui:node(row, "EUIImage", "img_top5RowBg_" .. i, 0, 3, width, rowHeight - 6, {
            Image = widgets.IMAGE_FADE_STRIP, Color = ui.colors.BG_STRIP, Opacity = 0.78,
        })
        local badge = ui:node(row, "EUIImage", "img_top5RankBg_" .. i, 8, (rowHeight - 26) * 0.5, 26, 26, {
            Image = widgets.IMAGE_CIRCLE, Color = widgets.color(RANK_BADGE_HEX[i] or "#7A5236"),
        })
        ui:label(badge, "label_top5Rank_" .. i, 0, 0, 26, 26, tostring(i), 17, ui.colors.NAME_NORMAL,
            { outlineWidth = 2 })
        rows[i] = {
            root = row,
            name = ui:label(row, "label_top5Name_" .. i, 40, 0, 142, rowHeight, "",
                layout.FONT_BASE.TOP5_ROW, ui.colors.TXT_PRIMARY, { align = leftAlign, outlineWidth = 2 }),
            bounty = ui:label(row, "label_top5Bounty_" .. i, 182, 0, width - 190, rowHeight, "",
                layout.FONT_BASE.TOP5_ROW, ui.colors.ACCENT_GOLD, { align = rightAlign, outlineWidth = 2 }),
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
        local iconUri = entry.iconUri
        if not iconUri and entry.iconKey then
            iconUri = layout.resolve_icon(entry.iconKey)
        end
        local button = ui:plaque_button(entries, entry, rect, entry.label, iconUri, entry.tint, function()
            self:enter(entry.id)
        end)
        if entry.id == "activity" then
            local bw = entry.width / ui.scale
            local badgeBg = ui:node(button, "EUIImage", "img_activityBadgeBg", bw - 22, -4, 26, 26, {
                Image = widgets.IMAGE_CIRCLE, Color = ui.colors.ACCENT_RED, Visible = false,
            })
            self.badgeBg = badgeBg
            self.badge = ui:label(button, "label_activityBadge", bw - 22, -4, 26, 26, "", 18,
                ui.colors.NAME_NORMAL, { outlineWidth = 2 })
            self.badge.Visible = false
        end
    end

    -- 右上货币条：两枚 16167 暖棕渐隐槽 + 左探金币/钻石宝箱图标，右缘与奖励区严格共轴。
    local curRect = top.currencyBar
    local curW, curH = curRect.width / ui.scale, curRect.height / ui.scale
    local wallet = ui:rect(root, "EUILayout", curRect)
    local gap = 14
    local beriW = math.floor(curW * 0.56)
    local diaW = curW - beriW - gap
    local rightAlign = Enums and Enums.EUITextHorizontalAlignment
        and (Enums.EUITextHorizontalAlignment.Right or Enums.EUITextHorizontalAlignment.Center)

    local beriSlot = ui:node(wallet, "EUIImage", "img_beriSlot", 0, 2, beriW, curH - 4, {
        Image = widgets.IMAGE_CURRENCY_BAR, Color = ui.colors.BG_CURRENCY, Opacity = 0.90,
    })
    ui:node(beriSlot, "EUIImage", "img_beriIcon", -4, -2, curH, curH, {
        Image = widgets.IMAGE_COIN, Color = ui.colors.NAME_NORMAL,
    })
    self.beri = ui:label(wallet, "label_beriBalance", 36, 0, beriW - 44, curH, "",
        layout.FONT_BASE.CURRENCY, ui.colors.ACCENT_GOLD, { align = rightAlign, outlineWidth = 3 })

    local diaX = beriW + gap
    local diaSlot = ui:node(wallet, "EUIImage", "img_diamondSlot", diaX, 2, diaW, curH - 4, {
        Image = widgets.IMAGE_CURRENCY_BAR, Color = ui.colors.BG_CURRENCY, Opacity = 0.90,
    })
    ui:node(diaSlot, "EUIImage", "img_diamondIcon", -4, -2, curH, curH, {
        Image = widgets.IMAGE_DIAMOND, Color = ui.colors.NAME_NORMAL,
    })
    self.diamonds = ui:label(wallet, "label_diamondBalance", diaX + 36, 0, diaW - 44, curH, "",
        layout.FONT_BASE.CURRENCY, ui.colors.ACCENT_CYAN, { align = rightAlign, outlineWidth = 3 })
end

-- 左下航行直接使用蛋仔原生摇杆，不再叠画自制假摇杆造成视觉重影；保留不可见占位容器维持布局避让。
local function build_steer(self, root)
    local ui = self.ui
    local rect = ui.geometry.topLevel.steerControl
    ui:rect(root, "EUILayout", rect, nil, { Visible = false })
    self.steerX, self.steerY = 0, 0
end

function Methods:steer(x, y)
    self.steerX, self.steerY = x, y
end

local function build_actions(self, root)
    local ui = self.ui
    local frame, actions = ui.geometry.topLevel.actionCluster, ui.geometry.actions
    local cluster = ui:rect(root, "EUILayout", frame)
    self.weaponMount = { root = cluster, frame = frame, actions = actions }

    -- 自瞄/索敌：鱼雷正上方小圆键，去套圈使用 10008 搜索放大镜图标（修正 15114 巫师帽错配）
    local aimSz = actions.autoAimToggle.width / ui.scale
    self.aim, self.aimRingBg = ui:circle_button(cluster, actions.autoAimToggle, frame, function()
        local shop = ui.hud.shop
        if not shop then return end
        local current = shop_view.get_item_view(shop.viewState, catalog.BUSINESS_IDS.AUTO_AIM)
        shop:request_toggle_auto_aim(not current.autoAimEnabled)
    end, {
        normalColor = ui.colors.BORDER_WOOD_DARK,
        pressColor = ui.colors.ACCENT_GOLD,
        disableColor = ui.colors.BORDER_STEEL,
    })
    self.aimGlow = ui:node(self.aim, "EUIImage", "img_autoAimGlow",
        -aimSz * 0.14, -aimSz * 0.14, aimSz * 1.28, aimSz * 1.28, {
            Image = widgets.IMAGE_RING_GLOW, Color = ui.colors.ACCENT_GOLD, Opacity = 0.9, Visible = false,
        })
    local aimIcoPad = aimSz * 0.03
    self.aimIcon = ui:node(self.aim, "EUIImage", "img_autoAimIcon",
        aimIcoPad, aimIcoPad, aimSz - aimIcoPad * 2, aimSz - aimIcoPad * 2, {
            Image = widgets.IMAGE_AUTO_AIM, Color = ui.colors.NAME_NORMAL,
        })
    self.aimState = ui:label(self.aim, "label_autoAimState", -24, aimSz + 2, aimSz + 48, 28, "自瞄未解锁",
        layout.FONT_BASE.AUTO_AIM, ui.colors.TXT_PRIMARY, { outlineWidth = 3 })

    -- 冲刺：左侧拇指弧线下圆键，去套圈 14050 占 94%，名称压底边粗描边
    local sprintSz = actions.sprint.width / ui.scale
    self.sprint, self.sprintRingBg = ui:circle_button(cluster, actions.sprint, frame, function()
        ui.hud:_interrupt_input()
        ui.hud:_request_sprint()
    end, {
        normalColor = ui.colors.BORDER_WOOD_DARK,
        pressColor = ui.colors.ACCENT_GOLD,
    })
    local sprintPad = sprintSz * 0.03
    ui:node(self.sprint, "EUIImage", "img_冲刺图标",
        sprintPad, sprintPad, sprintSz - sprintPad * 2, sprintSz - sprintPad * 2, {
            Image = ui.hud.assetSelection.sprint, Color = ui.colors.NAME_NORMAL,
        })
    self.sprintRing = ui:cooldown(self.sprint, "ring_sprintCD", 0.94)
    self.sprintLabel = ui:label(self.sprint, "label_冲刺", -10, sprintSz - 34, sprintSz + 20, 34, "冲刺",
        layout.FONT_BASE.SKILL_SECONDARY, ui.colors.NAME_NORMAL, { outlineWidth = 4 })
end

-- 按钮挂在主屏上，选卡面板仍统一处理按键、倒计时和输入拦截。
function Methods:mount_skills(bottom)
    ---@type HudWidgets
    local ui = self.ui
    local cluster = self.weaponMount
    local actions = cluster.actions
    local pendingRect = ui.geometry.bottomBars.pendingSkill
    local pendingW, pendingH = pendingRect.width / ui.scale, pendingRect.height / ui.scale
    local pending = ui:button_rect(bottom, pendingRect, ui.geometry.topLevel.bottomCenter, "", nil, {
        image = widgets.IMAGE_STRIPE_GOLD,
        normalColor = ui.colors.NAME_NORMAL,
        pressColor = ui.colors.ACCENT_GOLD,
        nineSlice = false,
    })

    -- 损管：左侧拇指弧线上大圆键，去套圈使用 14118 维修包原图占 94%，文字压底边
    local repairSz = actions.damageControl.width / ui.scale
    local repair, repairRingBg = ui:circle_button(cluster.root, actions.damageControl, cluster.frame, nil, {
        normalColor = ui.colors.BORDER_WOOD_DARK,
        pressColor = ui.colors.ACCENT_GOLD,
    })
    local repairPad = repairSz * 0.03
    local repairIcon = ui:node(repair, "EUIImage", "img_损管图标",
        repairPad, repairPad, repairSz - repairPad * 2, repairSz - repairPad * 2, {
            Image = widgets.IMAGE_REPAIR_ICON, Color = ui.colors.NAME_NORMAL,
        })

    -- 被动撞击：只读暖棕九宫格状态徽章（严禁做成可点击大圆按钮；11082 安全九宫格防拉伸，宽 192 防裁切）
    local ramRect = actions.ramStatus
    local ramW, ramH = ramRect.width / ui.scale, ramRect.height / ui.scale
    local ram = ui:rect(cluster.root, "EUILayout", ramRect, cluster.frame)
    local ramBgProps = {
        Image = widgets.IMAGE_ROUND_RECT, Color = ui.colors.BG_PANEL, Opacity = 0.92,
    }
    local ramStretch = widgets.nine_slice(ramRect.width, ramRect.height, 14)
    if ramStretch then
        ramBgProps.StretchArea = ramStretch
        ramBgProps.StretchAreaPercentEnabled = false
    end
    ui:node(ram, "EUIImage", "img_ramStatusBg", 0, 0, ramW, ramH, ramBgProps)
    local ramIcoSz = math.floor(ramH * 0.66)
    ui:node(ram, "EUIImage", "img_ramStatusIcon", 8, (ramH - ramIcoSz) * 0.5, ramIcoSz, ramIcoSz, {
        Image = widgets.IMAGE_RAM_ICON, Color = ui.colors.NAME_NORMAL,
    })

    pending.Visible, repair.Visible = false, false
    ui:label(pending, "label_pendingSkill", 6, 0, pendingW - 46, pendingH, "展开选卡",
        19, ui.colors.TXT_PRIMARY, { outlineWidth = 3 })
    local repairRing = ui:cooldown(repair, "ring_damageControlCD", 0.94)
    ui:label(repair, "label_damageControl", -10, repairSz - 34, repairSz + 20, 34, "损管",
        layout.FONT_BASE.SKILL_SECONDARY, ui.colors.NAME_NORMAL, { outlineWidth = 4 })
    self.skillMount = {
        pending = pending, repair = repair,
        repairRingBg = repairRingBg, repairIcon = repairIcon,
        count = ui:label(pending, "label_pendingSkillCount", pendingW - 46, 0, 42, pendingH, "",
            20, ui.colors.ACCENT_GOLD, { outlineWidth = 3 }),
        state = ui:label(repair, "label_damageControlState", 0, repairSz * 0.30, repairSz, 36, "",
            26, ui.colors.TXT_PRIMARY, { outlineWidth = 4 }),
        ring = repairRing,
        ram = ui:label(ram, "label_ramStatus", ramIcoSz + 8, 0, ramW - ramIcoSz - 12, ramH, "",
            layout.FONT_BASE.RAM, ui.colors.ACCENT_GOLD, { outlineWidth = 3 }),
    }
end

local function aim_text(aim)
    if not aim.owned then return "自瞄未解锁" end
    return aim.autoAimEnabled and "索敌开启" or "自瞄关闭"
end

function Methods:show_wallet()
    local shop = self.ui.hud.shop
    if not shop then return end
    local aim = shop_view.get_item_view(shop.viewState, catalog.BUSINESS_IDS.AUTO_AIM)
    self.aimState.Text = aim_text(aim)
    self.aimState.TextColor = aim.autoAimEnabled and self.ui.colors.ACCENT_GOLD or self.ui.colors.TXT_PRIMARY
    if self.aimRingBg then
        self.aimRingBg.Color = aim.autoAimEnabled and self.ui.colors.ACCENT_GOLD or self.ui.colors.BORDER_WOOD_DARK
    end
    if self.aimGlow then self.aimGlow.Visible = aim.autoAimEnabled == true end
    if self.aimIcon then
        self.aimIcon.Color = aim.owned and self.ui.colors.NAME_NORMAL or Color.New(182, 182, 194, 255)
    end
    set_enabled(self.aim, aim.canToggleAutoAim)
    self.beri.Text = currency.format_compact(shop.ammoShopState.balance) or "核对中"
    self.diamonds.Text = currency.format_diamond(shop.viewState.diamondBalance) or "核对中"
end

function sea_hud.Init(hud, root, screen)
    local ui = widgets.Init(hud, screen)
    local self = setmetatable({
        ui = ui, top = build_top(ui, root),
        requests = {}, banner = banner.Init(ui, root), onlineNames = {},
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
        function() self:close() end, self.badgeBg)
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

function Methods:remember_names(rows)
    for _, row in ipairs(rows or {}) do
        local playerId = row.playerId
        local displayName = row.displayName
        if type(playerId) == "string" and playerId ~= ""
            and type(displayName) == "string" and #displayName > 0 and #displayName <= 128
            and displayName ~= playerId then
            self.onlineNames[playerId] = displayName
        end
    end
end

function Methods:reset_scope(snapshot)
    self.entryId, self.epoch = snapshot.entryId, snapshot.connectionEpoch
    self.requests = {}
    self.onlineNames = {}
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
    self:remember_names(rows)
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
        local opts = {}
        for key, value in pairs(msg) do opts[key] = value end
        opts.onlineNames = self.onlineNames
        self.stats:render(stats_view.build_history(opts), msg.reason and "历史榜暂不可用，请重试" or nil)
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
