local official_catalog = require("common.assets.official_catalog")
local constants = require("common.core.constants")
---@diagnostic disable-next-line: unresolved-require
local spoke = require("common.packages.spoke.api")
local ballistics = require("common.domain.ballistics")
local sea_map = require("common.domain.sea_map")
local combat_view = require("client.rules.combat_view")
local ship_appearance_resolver = require("client.rules.ship_appearance_resolver")
local combat_vfx = require("client.host.combat_vfx")
local local_sfx = require("client.host.local_sfx")
local sea_hud = require("client.host.sea_hud")
local widgets = require("client.host.hud_widgets")
local hud_layout = require("client.rules.hud_layout")
local hasAssets, assets = pcall(require, "data.CustomAsset")
local customImages = hasAssets and assets.image

local combat_hud = {}
local Methods = {}
Methods.__index = Methods

local IMAGE_BUTTON = "official://image/11018"
local IMAGE_HP_FRAME = "official://image/11180"
local IMAGE_HP_FILL = "official://image/30007"
local IMAGE_HP_BG = "official://image/30008"
local IMAGE_XP_FILL = "official://image/30003"
local IMAGE_XP_BG = "official://image/30010"
local IMAGE_LV_BADGE = "official://image/10059"
local IMAGE_STATUS_STRIP = "official://image/11099"
local IMAGE_CD_RING = "official://image/30013"
local IMAGE_LOCK = "official://image/30031"
local IMAGE_SPRINT = "official://image/14050"
local IMAGE_AURA = "official://image/11064"
local IMAGE_TOAST = "official://image/10045"
local MAX_FEEDBACK_LOG = 30
local AIM_RAY_DEPTH_METERS = 2
local AIM_WATER_TOLERANCE_METERS = 0.1
local AIM_MAX_HEIGHT_METERS = 6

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

local function disconnect_all(connections)
    local list = connections or {}
    for index = #list, 1, -1 do
        local conn = list[index]
        if conn and conn.Disconnect then
            pcall(function()
                conn:Disconnect()
            end)
        end
        list[index] = nil
    end
end

local function destroy_eui(node)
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

local function destroy_scene_node(node)
    if not node then
        return
    end
    local children = safe_call(function()
        return node:GetChildren()
    end)
    for _, child in ipairs(children or {}) do
        safe_call(function()
            child.Visible = false
        end)
    end
    safe_call(function()
        node.Visible = false
    end)
    safe_call(function()
        node:RemoveFromParent()
    end)
    destroy_eui(node)
end

local function shallow_hooks(base)
    local copy = {}
    for key, value in pairs(base or {}) do
        copy[key] = value
    end
    return copy
end

function combat_hud.new(options)
    options = options or {}
    local world = options.world or safe_call(function()
        return game:GetService("World")
    end)
    assert(world, "world required")
    local sceneGui = options.sceneGui or safe_call(function()
        return game:GetService("SceneGui")
    end)
    local self = setmetatable({
        world = world,
        sceneGui = sceneGui,
        vfx = options.vfx or combat_vfx.new({ world = world, sceneGui = sceneGui }),
        sfx = options.sfx or local_sfx.new({ soundService = options.soundService }),
        shipPresentation = options.shipPresentation,
        scene = options.scene or sea_map.get_scene(),
        uiBuilt = false,
        stopped = false,
        nodes = {},
        overlayNodes = {},
        connections = {},
        ammoWidgets = {},
        ammoFlashUntil = {},
        weaponFlashUntil = {},
        previewDots = {},
        feedbackLog = {},
        lastFeedback = nil,
        toastUntil = 0,
        latestAim = nil,
        lastScopeKey = nil,
        lastAreaObjects = {},
        areaNeedsResync = false,
        lastSnapshot = nil,
        shipActionRequests = 0,
        seaRequestSerial = 0,
        colors = {
            text = Color.New(255, 248, 235, 255),
            darkText = Color.New(42, 21, 9, 255),
            outline = Color.New(31, 16, 7, 245),
            panel = Color.New(59, 34, 20, 224),
            hp = Color.New(255, 77, 79, 255),
            hpLow = Color.New(255, 55, 55, 255),
            cyan = Color.New(122, 226, 255, 255),
            gold = Color.New(255, 210, 87, 255),
            warning = Color.New(255, 165, 85, 255),
            danger = Color.New(255, 105, 95, 255),
            owned = Color.New(78, 48, 29, 245),
            locked = Color.New(66, 52, 42, 240),
            disabledIcon = Color.New(178, 186, 194, 255),
            white = Color.New(255, 255, 255, 255),
            ringMask = Color.New(18, 24, 32, 185),
        },
        assetSelection = {
            reticle = official_catalog.get_entry("icon_goods_auto_aim").assetUri,
            sprint = IMAGE_SPRINT,
            lock = IMAGE_LOCK,
            hpFill = IMAGE_HP_FILL,
            hpBg = IMAGE_HP_BG,
            ammoIcons = {},
            ammoIconFallback = {},
        },
    }, Methods)

    for _, ammoId in ipairs(combat_view.AMMO_ORDER) do
        local _, icon, fallback = combat_view.accessory(ammoId, customImages)
        self.assetSelection.ammoIcons[ammoId] = icon
        self.assetSelection.ammoIconFallback[ammoId] = fallback
    end

    if self.shipPresentation and self.shipPresentation.weaponPreview then
        self.previewSubscription = self.shipPresentation.weaponPreview:subscribe(function(aim)
            self.latestAim = aim
            self:_render_preview(self.runtimeInstance)
        end)
    end
    self.combatState = spoke.State.new(nil)
    self.combatSubscription = self.combatState:subscribe(function(view)
        if view and not self.stopped then
            self:_apply_view(view)
        end
    end)
    return self
end

function Methods:_now(runtimeInstance)
    local serverNow = safe_call(function()
        return self.world:GetServerTime()
    end)
    if type(serverNow) == "number" and serverNow == serverNow then
        self.lastServerNow = serverNow
        return serverNow
    end
    if runtimeInstance and type(runtimeInstance.elapsedSeconds) == "number" and self.lastServerNow == nil then
        return runtimeInstance.elapsedSeconds
    end
    return self.lastServerNow or 0
end

function Methods:_track(node, overlays)
    if node then
        local list = overlays and self.overlayNodes or self.nodes
        list[#list + 1] = node
    end
    return node
end

function Methods:_listen(signal, callback)
    if not signal or not signal.Connect then
        return
    end
    local conn = safe_call(function()
        return signal:Connect(callback)
    end)
    if conn then
        self.connections[#self.connections + 1] = conn
    end
end

function Methods:_label(parent, name, text, fontSize, color, position, size, align, trackOverlays)
    local label = self:_track(safe_call(function()
        return self.world:CreateUnit("EUITextLabel", {
            Parent = parent,
            Name = name,
            Anchor = Vector2.New(0.5, 0.5),
            Position = position,
            Size = size,
            Text = text,
            FontSize = fontSize,
            TextColor = color or self.colors.text,
            TextHorizontalAlignment = align or (Enums and Enums.EUITextHorizontalAlignment and Enums.EUITextHorizontalAlignment.Center) or nil,
            TextVerticalAlignment = Enums and Enums.EUITextVerticalAlignment and Enums.EUITextVerticalAlignment.Center or nil,
            OutlineEnabled = true,
            OutlineColor = self.colors.outline,
            OutlineWidth = 2,
            TouchEnabled = false,
        })
    end), trackOverlays == true)
    return label
end

function Methods:_ensure_ui()
    if self.uiBuilt and self.rootNode then
        return true
    end
    if self.stopped then
        return false
    end
    local manager = safe_call(function()
        local players = game:GetService("Players")
        local player = players and players.LocalPlayer
        return player and player.PlayerGui and player.PlayerGui.EuiManager
    end)
    local parentRoot = manager and safe_call(function()
        return manager:GetRootNode()
    end) or nil
    if not parentRoot then
        return false
    end
    local screen = manager and safe_call(function()
        return manager:GetDeviceResolution()
    end) or parentRoot.Size
    if not screen or screen.x <= 0 or screen.y <= 0 then
        return false
    end

    self:destroy_ui()
    self.nodes = {}
    self.overlayNodes = {}
    self.connections = {}
    self.ammoWidgets = {}
    self.previewDots = {}

    local root = self:_track(safe_call(function()
        return self.world:CreateUnit("EUILayout", {
            Parent = parentRoot,
            Name = "panel_m3HudRoot",
            Anchor = Vector2.New(0, 0),
            Position = Vector2.New(0, 0),
            Size = Vector2.New(screen.x, screen.y),
            TouchEnabled = false,
            SwallowTouchEnabled = false,
            Visible = true,
        })
    end))
    if not root then
        return false
    end
    self.rootNode = root
    self:_listen(root.Destroying, function()
        if self.rootNode == root then
            self:_clear_weapon_overlays()
            disconnect_all(self.connections)
            self.nodes = {}
            if self.reticleNode then
                destroy_scene_node(self.reticleNode)
            end
            for _, dot in pairs(self.previewDots or {}) do
                destroy_scene_node(dot.node)
            end
            self.rootNode = nil
            self.uiBuilt = false
            self:_clear_ui_refs()
        end
    end)

    self.sea = sea_hud.Init(self, root, screen)
    self.sea:sync(self.runtimeInstance, self:_current_snapshot(self.runtimeInstance))
    local ui = self.sea.ui
    local bottom, bars = ui.geometry.topLevel.bottomCenter, ui.geometry.bottomBars
    -- 方案 Y：拆掉底部巨型砖盒，以透明容器承载 11099 轻透状态条、11180 异形血条框、细经验条与 5 正圆弹位。
    local panel = ui:rect(root, "EUILayout", bottom)
    self.sea:mount_skills(panel)
    local statusRect = bars.statusBar
    local stX = (statusRect.x - bottom.x) / ui.scale
    local stY = (statusRect.y - bottom.y) / ui.scale
    local stW, stH = statusRect.width / ui.scale, statusRect.height / ui.scale
    local leftAlign = Enums and Enums.EUITextHorizontalAlignment and Enums.EUITextHorizontalAlignment.Left
    local rightAlign = Enums and Enums.EUITextHorizontalAlignment
        and (Enums.EUITextHorizontalAlignment.Right or Enums.EUITextHorizontalAlignment.Center)
    local statusStrip = ui:node(panel, "EUIImage", "panel_combatStatus", stX, stY, stW, stH, {
        Image = IMAGE_STATUS_STRIP, Color = ui.colors.BG_STRIP, Opacity = 0.80,
    })
    self.statusLabel = ui:label(statusStrip, "label_战斗状态", 12, 0, stW * 0.44, stH, "",
        hud_layout.FONT_BASE.STATUS, self.colors.cyan, { align = leftAlign, outlineWidth = 3 })
    self.shieldLabel = ui:label(statusStrip, "label_自身护盾", stW * 0.32, 0, stW * 0.36, stH, "",
        hud_layout.FONT_BASE.STATUS, self.colors.cyan, { outlineWidth = 3 })
    self.ammoNameLabel = ui:label(statusStrip, "label_当前弹种", stW * 0.54, 0, stW * 0.44 - 12, stH, "",
        hud_layout.FONT_BASE.STATUS, self.colors.gold, { align = rightAlign, outlineWidth = 3 })
    self.effectsLabel = ui:label(panel, "label_持续效果", stX, stY - 30, stW, 28, "",
        hud_layout.FONT_BASE.STATUS, self.colors.warning, { outlineWidth = 3 })

    -- 11180 原生异形血条框（左侧圆形等级徽章 + 右侧鲜红血条）
    local hpRect = bars.hpBar
    local hpX = (hpRect.x - bottom.x) / ui.scale
    local hpY = (hpRect.y - bottom.y) / ui.scale
    local hpW, hpH = hpRect.width / ui.scale, hpRect.height / ui.scale
    ui:node(panel, "EUIImage", "img_hpFrame", hpX - 4, hpY - 6, hpW + 8, hpH + 12, {
        Image = IMAGE_HP_FRAME, Color = ui.colors.BG_PANEL, Opacity = 0.94,
    })
    local lvSize = hpH + 4
    local barInnerX = hpX + lvSize - 4
    local barInnerW = math.max(120, hpW - lvSize - 4)
    local barInnerH = math.max(18, hpH - 18)
    local barInnerY = hpY + (hpH - barInnerH) * 0.5
    ui:node(panel, "EUIImage", "img_bar_hp", barInnerX, barInnerY, barInnerW, barInnerH, {
        Image = IMAGE_HP_BG, Color = widgets.color("#2B110E"),
    })
    self.hpBar = ui:node(panel, "EUILoadingBar", "bar_hp", barInnerX, barInnerY, barInnerW, barInnerH, {
        Image = IMAGE_HP_FILL, Color = self.colors.hp,
    })
    self.hpLabel = ui:label(self.hpBar, "label_hp", 0, 0, barInnerW, barInnerH, "",
        hud_layout.FONT_BASE.HP, self.colors.white, { outlineWidth = 3 })
    local lvBadge = ui:node(panel, "EUIImage", "img_levelBadge", hpX - 2, hpY - 2, lvSize, lvSize, {
        Image = IMAGE_LV_BADGE, Color = self.colors.white,
    })
    self.levelBadgeLabel = ui:label(lvBadge, "label_levelBadge", 0, 0, lvSize, lvSize, "Lv1",
        20, self.colors.text, { outlineWidth = 3 })

    -- 纤细暖金斜纹经验条
    local xpRect = bars.xpBar
    local xpX = (xpRect.x - bottom.x) / ui.scale
    local xpY = (xpRect.y - bottom.y) / ui.scale
    local xpW, xpH = xpRect.width / ui.scale, xpRect.height / ui.scale
    ui:node(panel, "EUIImage", "img_bar_xp", xpX, xpY, xpW, xpH, {
        Image = IMAGE_XP_BG, Color = ui.colors.BG_PANEL, Opacity = 0.92,
    })
    self.xpBar = ui:node(panel, "EUILoadingBar", "bar_xp", xpX, xpY, xpW, xpH, {
        Image = IMAGE_XP_FILL, Color = self.colors.gold,
    })
    self.growthLabel = ui:label(self.xpBar, "label_levelXp", 0, -2, xpW, xpH + 4, "",
        hud_layout.FONT_BASE.XP, self.colors.text, { outlineWidth = 3 })

    -- 5 固定正圆去套圈弹药槽（本体纯白阻断级联乘黑，底层 ringBg 承接细金边/暖石板，原图占 94%）
    local first = ui.geometry.ammoSlots[1]
    local ammo = ui:node(panel, "EUILayout", "panel_ammoBar",
        (first.x - bottom.x) / ui.scale, (first.y - bottom.y) / ui.scale,
        bars.xpBar.width / ui.scale, first.height / ui.scale)
    for i, slot in ipairs(hud_layout.build_ammo_slots().slots) do
        local rect = ui.geometry.ammoSlots[i]
        local slotSz = math.min(rect.width, rect.height) / ui.scale
        local relX = (rect.x - first.x) / ui.scale
        local button = ui:button(ammo, slot.nodeName, relX, 0, slotSz, slotSz, "", function()
            self:_interrupt_input()
            self:_request_select_ammo(slot.ammoId)
        end, {
            image = IMAGE_BUTTON,
            normalColor = self.colors.white,
            pressColor = ui.colors.CREAM_HIGHLIGHT,
            disableColor = Color.New(242, 242, 242, 255),
            nineSlice = false,
        })
        local aura = ui:node(button, "EUIImage", "img_ammoAura_" .. i,
            -slotSz * 0.20, -slotSz * 0.20, slotSz * 1.40, slotSz * 1.40, {
                Image = IMAGE_AURA, Color = self.colors.gold, Opacity = 0.65, Visible = false,
            })
        local ringBg = ui:node(button, "EUIImage", "img_ammoRing_" .. i,
            -1, -1, slotSz + 2, slotSz + 2, {
                Image = IMAGE_BUTTON, Color = self.colors.locked,
            })
        local icoPad = slotSz * 0.03
        self.ammoWidgets[slot.ammoId] = {
            button = button, slotIndex = i, aura = aura, ringBg = ringBg,
            icon = ui:node(button, "EUIImage", "img_ammoIcon_" .. i,
                icoPad, icoPad, slotSz - icoPad * 2, slotSz - icoPad * 2, {
                    Image = self.assetSelection.ammoIcons[slot.ammoId],
                }),
            lockIcon = ui:node(button, "EUIImage", "img_ammoLock_" .. i, slotSz - 28, 2, 26, 26,
                { Image = IMAGE_LOCK, Visible = false }),
            nameLabel = ui:label(button, "label_ammoName_" .. i, -10, slotSz - 24, slotSz + 20, 26, slot.name,
                hud_layout.FONT_BASE.AMMO_NAME, self.colors.text, { outlineWidth = 4 }),
        }
    end

    self.sprintButton, self.sprintLabel = self.sea.sprint, self.sea.sprintLabel

    local toastW = math.floor(320 * ui.scale)
    local toastH = math.floor(40 * ui.scale)
    local toast = self:_track(safe_call(function()
        return self.world:CreateUnit("EUIImage", {
            Parent = root, Name = "panel_战斗提示",
            Anchor = Vector2.New(0.5, 0.5), Position = Vector2.New(bottom.centerX, screen.y - bottom.y + 52 * ui.scale),
            Size = Vector2.New(toastW, toastH), Image = IMAGE_TOAST,
            Color = Color.New(255, 224, 140, 255), TouchEnabled = false, Visible = false,
        })
    end))
    if toast then
        self.toastNode = toast
        self.toastLabel = self:_label(toast, "label_战斗提示", "", hud_layout.scaled_font(20, ui.scale),
            self.colors.text, Vector2.New(toastW * 0.5, toastH * 0.5), Vector2.New(toastW - 20, toastH - 4))
        toast.Visible = false
    end

    self:_create_preview_nodes()
    self.uiBuilt = true
    self:render(self.runtimeInstance and self:_current_snapshot(self.runtimeInstance) or self.lastSnapshot)
    return true
end

local function is_ship_hull(unit)
    local prefix = constants.SHIP_UNIT_NAME_PREFIX
    return unit.Name:sub(1, #prefix) == prefix
end

function Methods:_create_preview_nodes()
    if not self.sceneGui then
        return
    end
    local reticle = safe_call(function()
        return self.sceneGui:CreateSceneNodeAtPosition(Vector3.New(0, 0, 0), { Name = "hud_落点准星" })
    end)
    if not reticle and self.sceneGui.EuiManager then
        reticle = safe_call(function()
            return self.sceneGui.EuiManager:CreateSceneNodeAtPosition(Vector3.New(0, 0, 0), { Name = "hud_落点准星" })
        end)
    end
    if reticle then
        safe_call(function()
            reticle.Size = Vector2.New(68, 68)
            reticle.AutoScaleEnabled = false
            reticle.MaxVisibleDistance = 180
            reticle.TouchEnabled = false
            reticle.SwallowTouchEnabled = false
            reticle.Visible = false
        end)
        local ring = safe_call(function()
            return self.world:CreateUnit("EUIImage", {
                Parent = reticle, Name = "img_落点环",
                Anchor = Vector2.New(0.5, 0.5), Position = Vector2.New(34, 38),
                Size = Vector2.New(52, 52), Image = self.assetSelection.reticle,
                Color = self.colors.gold, TouchEnabled = false,
            })
        end)
        local label = safe_call(function()
            return self.world:CreateUnit("EUITextLabel", {
                Parent = reticle, Name = "label_落点信息",
                Anchor = Vector2.New(0.5, 0.5), Position = Vector2.New(34, 10),
                Size = Vector2.New(140, 28), Text = "", FontSize = 19,
                TextHorizontalAlignment = Enums.EUITextHorizontalAlignment.Center,
                TextColor = self.colors.gold, OutlineEnabled = true,
                OutlineColor = self.colors.outline, OutlineWidth = 2, TouchEnabled = false,
            })
        end)
        self.reticleNode, self.reticleRing, self.reticleLabel = reticle, ring, label
    end

    for index = 1, 3 do
        local dot = safe_call(function()
            return self.sceneGui:CreateSceneNodeAtPosition(Vector3.New(0, 0, 0), { Name = "hud_预览弹道点_" .. index })
        end)
        if not dot and self.sceneGui.EuiManager then
            dot = safe_call(function()
                return self.sceneGui.EuiManager:CreateSceneNodeAtPosition(Vector3.New(0, 0, 0), { Name = "hud_预览弹道点_" .. index })
            end)
        end
        if dot then
            safe_call(function()
                dot.Size = Vector2.New(12, 12)
                dot.AutoScaleEnabled = false
                dot.MaxVisibleDistance = 180
                dot.TouchEnabled = false
                dot.SwallowTouchEnabled = false
                dot.Visible = false
            end)
            local img = safe_call(function()
                return self.world:CreateUnit("EUIImage", {
                    Parent = dot, Name = "img_弹道点",
                    Anchor = Vector2.New(0.5, 0.5), Position = Vector2.New(6, 6),
                    Size = Vector2.New(12, 12), Image = IMAGE_BUTTON,
                    Color = self.colors.gold, TouchEnabled = false,
                })
            end)
            if img then
                self.previewDots[index] = { node = dot, img = img }
            else
                destroy_scene_node(dot)
            end
        end
    end
end

function Methods:_clear_ui_refs()
    self.sea = nil
    self.hpBar, self.hpLabel, self.xpBar, self.levelBadgeLabel = nil, nil, nil, nil
    self.shieldLabel, self.statusLabel, self.ammoNameLabel = nil, nil, nil
    self.growthLabel, self.effectsLabel = nil, nil
    self.sprintButton = nil
    self.sprintLabel = nil
    self.toastNode, self.toastLabel = nil, nil
    self.ammoWidgets = {}
    self.reticleNode, self.reticleRing, self.reticleLabel = nil, nil, nil
    self.previewDots = {}
end

function Methods:_clear_weapon_overlays()
    for index = #self.overlayNodes, 1, -1 do
        destroy_eui(self.overlayNodes[index])
        self.overlayNodes[index] = nil
    end
    self.cannonOverlay, self.torpedoOverlay = nil, nil
end

function Methods:destroy_ui()
    self:_clear_weapon_overlays()
    disconnect_all(self.connections)
    if self.reticleNode then
        destroy_scene_node(self.reticleNode)
    end
    for _, dot in pairs(self.previewDots or {}) do
        destroy_scene_node(dot.node)
    end
    for index = #self.nodes, 1, -1 do
        destroy_eui(self.nodes[index])
        self.nodes[index] = nil
    end
    self.rootNode = nil
    self.uiBuilt = false
    self:_clear_ui_refs()
end

function Methods:_interrupt_input()
    local hooks = self.shipPresentation and self.shipPresentation.hooks
    if hooks and hooks.onInputInterrupted then
        safe_call(hooks.onInputInterrupted)
    end
end

function Methods:_send_ship_action(action)
    local runtimeInstance = self.runtimeInstance
    if self.stopped or not runtimeInstance or type(runtimeInstance.send_ship_action) ~= "function" then
        self:notify("战斗操作入口未接入", "ship_action_unavailable")
        return false
    end
    self.shipActionRequests = self.shipActionRequests + 1
    local ok, result = pcall(function()
        return runtimeInstance:send_ship_action(action)
    end)
    if not ok then
        self:notify("战斗请求发送失败", "send_failed")
        return false
    end
    if not result then
        return false
    end
    if type(result) == "table" and result.accepted == false then
        self:_notify_rejection(result)
        return false
    end
    return true, type(result) == "table" and result.operationId or nil
end

function Methods:_request_sprint()
    self:_send_ship_action({ action = "sprint" })
    self:_render_now()
end

function Methods:_request_select_ammo(ammoId)
    local view = self:_current_view(self.runtimeInstance)
    local owned = view and view.ownedSet[ammoId]
    if not owned then
        local now = self:_now(self.runtimeInstance)
        self.ammoFlashUntil[ammoId] = now + 0.45
        self:notify(combat_view.reason_text("ammo_locked", nil, now), "ammo_locked")
        return false
    end
    local sent, id = self:_send_ship_action({ action = "select_ammo", ammoId = ammoId })
    if sent then
        -- 只预选外观。装备和装填仍从权威快照读取。
        self.pendingAmmo = { operationId = id, ammoId = ammoId }
    end
    self:_render_now()
    return sent
end

function Methods:notify(text, reason, deadline)
    local now = self:_now(self.runtimeInstance)
    self.lastFeedback = { text = text, reason = reason, at = now }
    self.toastUntil = math.min(now + 2.0, deadline or math.huge)
    self.feedbackLog[#self.feedbackLog + 1] = self.lastFeedback
    if #self.feedbackLog > MAX_FEEDBACK_LOG then
        table.remove(self.feedbackLog, 1)
    end
end

function Methods:_notify_rejection(msg)
    local action = msg.action or msg.weapon
    local text = combat_view.reason_text(msg.reason, nil, self:_now(self.runtimeInstance), action)
    if action == "select_ammo" then text = "切弹失败：" .. text end
    self:notify(text, msg.reason, msg.cooldownUntil)
end

function Methods:on_weapon_denied(weapon, reason)
    local now = self:_now(self.runtimeInstance)
    self.weaponFlashUntil[weapon] = now + 0.45
    self:notify(combat_view.reason_text(reason, nil, now, weapon == "sprint" and "sprint" or nil), reason)
    self:_render_now()
end

function Methods:_current_snapshot(runtimeInstance)
    return (runtimeInstance and runtimeInstance.currentSnapshot)
        or (runtimeInstance and runtimeInstance.syncState and runtimeInstance.syncState.currentSnapshot)
        or self.lastSnapshot
end

function Methods:_current_view(runtimeInstance, now)
    local snapshot = self:_current_snapshot(runtimeInstance)
    local pose = self:_ship_pose(snapshot)
    return combat_view.build(snapshot, now or self:_now(runtimeInstance), {
        shipPosition = pose and pose.position,
    }, self.scene)
end

function Methods:render(snapshot, now)
    if snapshot then
        self.lastSnapshot = snapshot
    end
    local view = self:_current_view(self.runtimeInstance, now)
    self.combatState:set(view)
end

function Methods:_apply_view(view)
    if not self.uiBuilt then
        return
    end
    local now = view.serverNow
    if self.hpBar then
        self.hpBar.Percent = view.hpRatio * 100
        self.hpBar.Color = view.hpRatio < 0.3 and self.colors.hpLow or self.colors.hp
    end
    if self.hpLabel then
        self.hpLabel.Text = string.format("%d / %d", math.floor(view.hp + 0.5), math.floor(view.maxHp + 0.5))
    end
    self.xpBar.Percent = view.xpRatio * 100
    self.growthLabel.Text = view.growthText
    if self.levelBadgeLabel then
        local lv = tonumber(tostring(view.growthText):match("(%d+)")) or 1
        self.levelBadgeLabel.Text = "Lv" .. tostring(lv)
    end
    if self.effectsLabel then self.effectsLabel.Text = view.dead and "" or view.effectsText end
    if self.shieldLabel then
        self.shieldLabel.Visible = view.shieldActive
        if view.shieldActive then
            self.shieldLabel.Text = string.format("护盾生效 %.1fs", view.shieldRemaining)
        end
    end
    if self.statusLabel then
        local status = "就绪"
        local color = self.colors.text
        if view.dead then
            status, color = "已沉船 · 等待复活", self.colors.danger
        elseif view.sealed then
            status, color = string.format("封印中 %.1fs", view.sealedRemaining), self.colors.warning
        elseif view.inHarbor then
            status, color = "港内休整 · 禁攻", self.colors.cyan
        elseif view.sprintActive then
            status, color = string.format("冲刺生效 %.1fs", view.sprintRemaining), self.colors.cyan
        elseif view.cannonCooldown > 0 and view.torpedoCooldown > 0 then
            status = "炮雷装填中"
        elseif view.cannonCooldown > 0 then
            status = "鱼雷就绪"
        elseif view.torpedoCooldown > 0 then
            status = "火炮就绪"
        end
        self.statusLabel.Text = status
        self.statusLabel.TextColor = color
    end
    if self.ammoNameLabel then
        self.ammoNameLabel.Text = "当前：" .. view.ammoName .. (view.selectedAmmoOwned and "" or "（未解锁）")
        self.ammoNameLabel.TextColor = view.selectedAmmoOwned and self.colors.gold or self.colors.warning
    end

    local lockedIconTint = Color.New(168, 168, 180, 255)
    local lockedTextTint = Color.New(226, 212, 194, 255)
    local pending = self.pendingAmmo
    local highlight = pending and view.ownedSet[pending.ammoId] and pending.ammoId or view.selectedAmmoId
    for ammoId, widget in pairs(self.ammoWidgets) do
        local slot = view.slots[widget.slotIndex]
        if slot and widget.button then
            local flashing = (self.ammoFlashUntil[ammoId] or 0) > now
            local selected = slot.owned and ammoId == highlight
            local ringColor = self.colors.owned
            if selected then
                ringColor = self.colors.gold
            elseif flashing then
                ringColor = self.colors.warning
            elseif slot.locked then
                ringColor = self.colors.locked
            end
            if widget.ringBg then
                widget.ringBg.Color = ringColor
            end
            if widget.aura then widget.aura.Visible = selected end
            if widget.icon then
                widget.icon.Color = slot.locked and lockedIconTint or self.colors.white
            end
            if widget.lockIcon then widget.lockIcon.Visible = slot.locked end
            if widget.nameLabel then
                widget.nameLabel.TextColor = selected and self.colors.gold
                    or (slot.locked and lockedTextTint or self.colors.text)
            end
        end
    end

    if self.sprintButton then
        widgets.update_cooldown(self.sea.sprintRing, view.sprintCooldown, view.sprintTotal)
        local flashing = (self.weaponFlashUntil.sprint or 0) > now
        local ringColor = self.colors.darkText
        if flashing then
            ringColor = self.colors.danger
        elseif view.sprintActive then
            ringColor = self.colors.gold
        elseif view.sprintCooldown > 0 then
            ringColor = self.colors.locked
        end
        if self.sea.sprintRingBg then
            self.sea.sprintRingBg.Color = ringColor
        end
        local label = self.sprintLabel
        if label then
            label.Text = view.sprintActive and "生效" or (view.sprintCooldown > 0 and math.ceil(view.sprintCooldown) .. "s" or "冲刺")
        end
    end

    self:_sync_weapon_overlays(view)
    if self.toastNode then
        local show = now < self.toastUntil and self.lastFeedback ~= nil
        self.toastNode.Visible = show
        if show and self.toastLabel then
            self.toastLabel.Text = self.lastFeedback.text
        end
    end
end

function Methods:_make_weapon_overlay(weapon, button)
    local size = button.Size
    local overlay = self:_track(safe_call(function()
        return self.world:CreateUnit("EUILayout", {
            Parent = button, Name = "overlay_" .. (weapon == "cannon" and "火炮" or "鱼雷") .. "冷却",
            Anchor = Vector2.New(0, 0), Position = Vector2.New(0, 0),
            Size = Vector2.New(size.x, size.y), TouchEnabled = false, Visible = true,
        })
    end), true)
    if not overlay then
        return nil
    end
    local ring = self:_track(safe_call(function()
        return self.world:CreateUnit("EUIProgressTimer", {
            Parent = overlay, Name = "ring_" .. weapon .. "CD",
            Anchor = Vector2.New(0.5, 0.5), Position = Vector2.New(size.x * 0.5, size.y * 0.5),
            Size = Vector2.New(size.x * 0.94, size.y * 0.94), Image = IMAGE_CD_RING,
            Percent = 0, Color = self.colors.ringMask, TouchEnabled = false, Visible = false,
        })
    end), true)
    local text = self:_label(overlay, "label_冷却秒数_" .. weapon, "", math.max(18, math.floor(size.x * 0.30)),
        self.colors.text, Vector2.New(size.x * 0.5, size.y * 0.54), Vector2.New(size.x * 0.9, size.y * 0.42), nil, true)
    if text then
        text.OutlineWidth = 4
        text.Visible = false
    end
    -- 限制文案置于开炮按钮顶部内沿（远离鱼雷底部文字与撞击徽章），零碰撞且双背景高对比。
    local limit = self:_label(overlay, "label_武器限制_" .. weapon, "", math.max(13, math.floor(size.x * 0.11)),
        self.colors.danger, Vector2.New(size.x * 0.5, size.y * 0.84), Vector2.New(size.x * 0.92, 24), nil, true)
    if limit then
        limit.OutlineWidth = 3
        limit.Visible = false
    end
    return { root = overlay, ring = ring, text = text, limit = limit }
end

function Methods:_sync_weapon_overlays(view)
    local buttons = self.shipPresentation and self.shipPresentation.get_weapon_buttons
        and self.shipPresentation.get_weapon_buttons() or nil
    if (self.cannonOverlay and self.cannonOverlay.button ~= (buttons and buttons.cannon))
        or (self.torpedoOverlay and self.torpedoOverlay.button ~= (buttons and buttons.torpedo)) then
        self:_clear_weapon_overlays()
    end
    if not buttons then return end
    for _, pair in ipairs({
        { key = "cannon", button = buttons.cannon, field = "cannonOverlay" },
        { key = "torpedo", button = buttons.torpedo, field = "torpedoOverlay" },
    }) do
        local current = self[pair.field]
        if pair.button then
            if not current then
                current = self:_make_weapon_overlay(pair.key, pair.button)
                if current then
                    current.button = pair.button
                    self[pair.field] = current
                end
            end
            if current then
                local remaining = pair.key == "cannon" and view.cannonCooldown or view.torpedoCooldown
                local total = pair.key == "cannon" and view.cannonTotal or view.torpedoTotal
                if current.ring then
                    widgets.update_cooldown(current.ring, remaining, total)
                end
                if current.text then
                    current.text.Visible = remaining > 0.05
                    if remaining > 0.05 then
                        current.text.Text = string.format("%.1f", remaining)
                    end
                end
                if current.limit and pair.key == "cannon" then
                    local allowed, reason = combat_view.can_use_weapon(
                        "cannon", self:_current_snapshot(self.runtimeInstance), { ammoId = view.selectedAmmoId }
                    )
                    local text, visible = "", false
                    if not allowed and reason == "ammo_locked" then
                        text, visible = "弹位未解锁", true
                    elseif view.inHarbor then
                        text, visible = "港内禁攻", true
                    elseif view.sealed then
                        text, visible = "封印中", true
                    end
                    current.limit.Visible = visible
                    if visible then current.limit.Text = text end
                elseif current.limit then
                    current.limit.Visible = false
                end
            end
        end
    end
end

function Methods:_ship_pose(snapshot)
    local shipUnit = self.shipPresentation and self.shipPresentation.get_bound_ship_unit
        and self.shipPresentation:get_bound_ship_unit() or nil
    if shipUnit then
        local pivot = safe_call(function()
            return shipUnit:GetPivot()
        end)
        if pivot and pivot.Position and pivot.LookVector then
            local look = pivot.LookVector
            local scale = safe_call(function()
                return shipUnit:GetScale()
            end)
            if type(scale) ~= "number" then
                scale = type(scale) == "table" and tonumber(scale.x) or nil
            end
            if not scale or scale <= 0 then
                scale = 1
            end
            return {
                position = { x = pivot.Position.x, y = pivot.Position.y, z = pivot.Position.z },
                headingDeg = math.deg(math.atan(look.x, look.z)),
                forward = { x = look.x, z = look.z },
                scale = scale,
            }
        end
    end
    local pos = snapshot and snapshot.shipPosition
    if pos then
        return {
            position = { x = pos.x, y = pos.y, z = pos.z },
            headingDeg = snapshot.shipHeadingDeg or 0,
        }
    end
    return nil
end

local function aim_params(world)
    local excluded = {}
    for _, unit in ipairs(world:GetChildren()) do
        if is_ship_hull(unit) then
            excluded[#excluded + 1] = unit
        end
    end
    -- EggyAPI 同时声明了玩家表和按 UserId 枚举的迭代器。
    local players = safe_call(function()
        return game:GetService("Players")
    end)
    if not players then return nil end
    local ok, iter, state, key = pcall(players.GetPlayers, players)
    if not ok then iter, state, key = nil, nil, nil end
    if type(iter) == "table" then iter, state, key = pairs(iter) end
    if type(iter) == "function" then
        for _, player in iter, state, key do
            local character = type(player) == "table" and player.Character or nil
            if character then
                excluded[#excluded + 1] = character
            end
        end
    end
    local ctor = RaycastParams
    if not ctor then return nil end
    local params = safe_call(ctor.New, ctor)
    if not params then return nil end
    params.FilterType = Enums.RaycastFilterType.Exclude
    params.FilterDescendantsInstances = excluded
    return params
end

local function aim_surface(world, target, seaY)
    local physics = safe_call(function()
        return game:GetService("PhysicsService")
    end)
    if not physics then return nil end
    local params = aim_params(world)
    if not params then return nil end
    local origin = Vector3.New(target.x, seaY + AIM_MAX_HEIGHT_METERS, target.z)
    local delta = Vector3.New(0, -AIM_MAX_HEIGHT_METERS - AIM_RAY_DEPTH_METERS, 0)
    local hit = safe_call(physics.Raycast, physics, origin, delta, params)
    if not hit then return nil end
    local point = hit.Position
    if point.y >= seaY - AIM_WATER_TOLERANCE_METERS and point.y <= seaY + AIM_MAX_HEIGHT_METERS then
        return { x = point.x, y = point.y, z = point.z }
    end
end

function Methods:_render_preview(runtimeInstance)
    local preview = self.reticleNode
    local dots = self.previewDots or {}
    local function hide()
        self.currentPreview = nil
        if preview then preview.Visible = false end
        for _, dot in ipairs(dots) do
            dot.node.Visible = false
        end
    end
    if self.stopped or not preview then
        self.currentPreview = nil
        return
    end
    local aim = self.latestAim
    if not aim or aim.cancelled or aim.weapon ~= "cannon" then
        hide()
        return
    end
    local snapshot = self:_current_snapshot(runtimeInstance)
    local pose = self:_ship_pose(snapshot)
    if not pose then
        hide()
        return
    end
    local now = self:_now(runtimeInstance)
    local projected = combat_view.project_aim(
        pose, aim, snapshot and snapshot.combat or {}, now, self.scene.sea.y
    )
    if not projected then
        hide()
        return
    end
    if type(aim.target) ~= "table" then
        projected.surfaceTarget = aim_surface(self.world, projected.surfaceTarget, self.scene.sea.y)
            or projected.surfaceTarget
    end
    self.currentPreview = projected
    local target = projected.surfaceTarget
    safe_call(function()
        preview.Position = Vector3.New(target.x, target.y + 0.2, target.z)
        preview.Visible = true
    end)
    if self.reticleRing then
        self.reticleRing.Color = projected.side == "left" and self.colors.cyan or self.colors.gold
    end
    if self.reticleLabel then
        local distance = math.sqrt((target.x - pose.position.x) ^ 2 + (target.z - pose.position.z) ^ 2)
        self.reticleLabel.Text = string.format("%s %.0fm", projected.side == "left" and "左舷" or "右舷", distance)
    end
    for index, fraction in ipairs({ 0.25, 0.5, 0.75 }) do
        local dot = dots[index]
        if dot then
            local sampleAt = projected.salvo.firedAt + projected.salvo.duration * fraction
            local point = ballistics.sample(projected.salvo, 1, sampleAt)
            safe_call(function()
                dot.node.Position = Vector3.New(point.x, point.y, point.z)
                dot.node.Visible = true
            end)
        end
    end
end

function Methods._scope_key(runtimeInstance, snapshot)
    local syncState = runtimeInstance and runtimeInstance.syncState
    local voyageId = (snapshot and snapshot.voyageId) or (syncState and syncState.currentSnapshot and syncState.currentSnapshot.voyageId)
    local entryId = (snapshot and snapshot.entryId) or (syncState and syncState.currentSnapshot and syncState.currentSnapshot.entryId)
    local epoch = (snapshot and snapshot.connectionEpoch) or (syncState and syncState.currentSnapshot and syncState.currentSnapshot.connectionEpoch)
    if not voyageId and not entryId then
        return nil
    end
    return table.concat({ tostring(entryId), tostring(voyageId), tostring(epoch) }, "|")
end

function Methods:_check_scope(runtimeInstance, snapshot)
    local key = self._scope_key(runtimeInstance, snapshot)
    if key and self.lastScopeKey and key ~= self.lastScopeKey then
        self:clear_effects()
        self.lastFeedback, self.pendingAmmo = nil, nil
        self.lastAreaObjects = {}
        self.areaNeedsResync = false
        self.currentPreview = nil
        self.latestAim = nil
        if self.reticleNode then self.reticleNode.Visible = false end
        for _, dot in ipairs(self.previewDots or {}) do dot.node.Visible = false end
    end
    if key then self.lastScopeKey = key end
end

function Methods:_resume_area(runtimeInstance)
    if not self.areaNeedsResync then return end
    local syncState = runtimeInstance and runtimeInstance.syncState
    if not (syncState and syncState.characterId ~= nil) then return end
    self.areaNeedsResync = false
    local area = syncState.area
    self.lastAreaObjects = area and type(area.objects) == "table" and area.objects or {}
    local now = self:_now(runtimeInstance)
    local snapshot = self:_current_snapshot(runtimeInstance)
    self.vfx:prepare_ship_appearances(self.lastAreaObjects, snapshot, self.shipPresentation, now)
    self.vfx:sync_salvos(self.lastAreaObjects, now)
    self.vfx:update_ships(
        self.lastAreaObjects, snapshot, self.shipPresentation, now
    )
end

function Methods:_render_now()
    self:render(self:_current_snapshot(self.runtimeInstance))
end

function Methods:on_snapshot(runtimeInstance, snapshot)
    self.runtimeInstance = runtimeInstance
    if snapshot then self.lastSnapshot = snapshot end
    self:_check_scope(runtimeInstance, snapshot)
    self:_check_upgrade_sfx(runtimeInstance, snapshot)
    if self.pendingAmmo and snapshot and snapshot.combat and snapshot.combat.ammoId == self.pendingAmmo.ammoId then
        self.pendingAmmo = nil
    end
    self:_resume_area(runtimeInstance)
    if not self.uiBuilt then self:_ensure_ui() end
    if self.sea then self.sea:sync(runtimeInstance, snapshot) end
    self:_render_now()
end

function Methods:_check_upgrade_sfx(runtimeInstance, snapshot)
    local combat = type(snapshot) == "table" and type(snapshot.combat) == "table" and snapshot.combat or {}
    local growth = type(combat.growth) == "table" and combat.growth or {}
    local level = tonumber(growth.level or combat.level) or nil
    local hullTier = tonumber(combat.hullTier) or nil
    local key = tostring(snapshot and snapshot.entryId or "") .. "|" .. tostring(snapshot and snapshot.voyageId or "")
    local baseline = self.upgradeBaseline
    if not baseline or baseline.key ~= key then
        self.upgradeBaseline = { key = key, level = level or 1, hullTier = hullTier or 1 }
        return
    end
    local nextLevel = level or baseline.level
    local nextTier = hullTier or baseline.hullTier
    if nextLevel > baseline.level or nextTier > baseline.hullTier then
        self.sfx:play("sfx_level_up", self:_now(runtimeInstance))
    end
    baseline.level, baseline.hullTier = nextLevel, nextTier
end

function Methods:on_area_changed(runtimeInstance, objects, hit, first, last)
    if first ~= false then
        self.areaPacketNow = self:_now(runtimeInstance)
        self.runtimeInstance = runtimeInstance
        self:_check_scope(runtimeInstance, self:_current_snapshot(runtimeInstance))
        self.areaNeedsResync = false
        self.lastAreaObjects = objects or {}
        self.vfx:prepare_ship_appearances(
            self.lastAreaObjects, self:_current_snapshot(runtimeInstance), self.shipPresentation, self.areaPacketNow
        )
        self.vfx:sync_salvos(self.lastAreaObjects, self.areaPacketNow)
    end
    local now = self.areaPacketNow or self:_now(runtimeInstance)
    if hit then
        self.vfx:impact(hit, now)
    end
    if last == false then return end
    self.areaPacketNow = nil
    local snapshot = self:_current_snapshot(runtimeInstance)
    self.vfx:update_ships(self.lastAreaObjects, snapshot, self.shipPresentation, now)
    self.areaShipsAt, self.areaSnapshot = now, snapshot
    if not self.uiBuilt then self:_ensure_ui() end
    self:render(snapshot, now)
end

function Methods:on_area_ram(runtimeInstance, rams)
    self.runtimeInstance = runtimeInstance
    local now = self:_now(runtimeInstance)
    for _, ram in ipairs(rams or {}) do
        self.vfx:ram(ram, now)
    end
end

function Methods:on_receipt(runtimeInstance, msg)
    self.runtimeInstance = runtimeInstance
    if type(msg) ~= "table" then
        return
    end
    local snapshot = self:_current_snapshot(runtimeInstance)
    if self.pendingAmmo and msg.action == "select_ammo" and self.pendingAmmo.operationId == msg.operationId then
        self.pendingAmmo = nil
    end
    if msg.snapshotVersion and msg.snapshotVersion < (snapshot and snapshot.snapshotVersion or 0) then
        return
    end
    local now = self:_now(runtimeInstance)
    if msg.accepted and msg.salvo then
        local presented = self.shipPresentation and self.shipPresentation.get_visible_appearance
            and self.shipPresentation:get_visible_appearance() or nil
        self.vfx:observe_salvo(msg.salvo, now, {
            skin = snapshot and snapshot.combat and snapshot.combat.skin,
            forceSimplified = presented ~= nil
                and presented.adapterKind ~= ship_appearance_resolver.ADAPTER_KINDS.PRESET,
        })
    end

    if msg.action == "sprint" then
        if msg.accepted then
            local combat = snapshot and snapshot.combat or {}
            local activeUntil = msg.sprintUntil or combat.sprintUntil or 0
            if activeUntil > now then
                self:notify("冲刺已生效", nil)
            else
                self:notify("冲刺请求已受理", nil)
            end
        else
            self.weaponFlashUntil.sprint = now + 0.45
            self:_notify_rejection(msg)
        end
    elseif msg.action == "select_ammo" then
        if msg.accepted then
            local ammoId = msg.ammoId or (snapshot and snapshot.combat and snapshot.combat.ammoId)
            local ammoName = combat_view.AMMO_NAMES[ammoId] or tostring(ammoId)
            self:notify("已切换：" .. ammoName, nil)
        else
            if type(msg.ammoId) == "number" then
                self.ammoFlashUntil[msg.ammoId] = now + 0.45
            end
            self:_notify_rejection(msg)
        end
    elseif not msg.accepted and (msg.weapon == "cannon" or msg.weapon == "torpedo") then
        self.weaponFlashUntil[msg.weapon] = now + 0.45
        self:_notify_rejection(msg)
    end
    if not self.uiBuilt then self:_ensure_ui() end
    self:_render_now()
end

function Methods:on_character_removing(runtimeInstance)
    self.runtimeInstance = runtimeInstance
    self.vfx:clear_presentation()
    self.areaShipsAt, self.areaSnapshot = nil, nil
    self.lastAreaObjects = {}
    self.areaNeedsResync = true
    self.latestAim = nil
    self.currentPreview = nil
    if self.reticleNode then self.reticleNode.Visible = false end
    for _, dot in ipairs(self.previewDots or {}) do dot.node.Visible = false end
end

function Methods:on_bind_presentation(runtimeInstance)
    self.runtimeInstance = runtimeInstance
    self:_resume_area(runtimeInstance)
end

function Methods:play_salvo(salvo, nowSeconds)
    local now = nowSeconds or self:_now(self.runtimeInstance)
    return self.vfx:observe_salvo(salvo, now)
end

function Methods:clear_effects()
    self.areaShipsAt, self.areaSnapshot = nil, nil
    self.vfx:clear()
end

function Methods:is_input_blocked(point)
    if not point or not self.uiBuilt then return false end
    if self.sea and self.sea.mask.Visible then return true end
    local candidates = { self.sprintButton, self.sea.aim }
    for _, widget in pairs(self.ammoWidgets or {}) do
        candidates[#candidates + 1] = widget.button
    end
    for _, node in ipairs(candidates) do
        if node and safe_call(function() return node.Visible end) then
            local hit = safe_call(function() return node:HitTest(point) end)
            if hit == true then return true end
        end
    end
    return false
end

function Methods:can_use_weapon(weapon)
    local view = self:_current_view(self.runtimeInstance)
    return combat_view.can_use_weapon(
        weapon, self:_current_snapshot(self.runtimeInstance), { ammoId = view.selectedAmmoId }
    )
end

function Methods:tick(runtimeInstance)
    self.runtimeInstance = runtimeInstance
    if self.stopped then return end
    self:_check_scope(runtimeInstance, self:_current_snapshot(runtimeInstance))
    self:_resume_area(runtimeInstance)
    local now = self:_now(runtimeInstance)
    if not self.uiBuilt then self:_ensure_ui() end
    local snapshot = self:_current_snapshot(runtimeInstance)
    if self.areaShipsAt ~= now or self.areaSnapshot ~= snapshot then
        self.vfx:update_ships(self.lastAreaObjects, snapshot, self.shipPresentation, now, true)
    end
    self.areaShipsAt, self.areaSnapshot = nil, nil
    self.vfx:update(now)
    self:render(snapshot, now)
    if self.sea and self.shipPresentation and self.shipPresentation.get_steering then
        self.sea:steer(self.shipPresentation:get_steering())
    end
    self:_render_preview(runtimeInstance)
end

function Methods:get_debug_snapshot()
    local view = self:_current_view(self.runtimeInstance)
    local vfxDebug = self.vfx:get_debug()
    local slots = {}
    for index, slot in ipairs(view.slots) do
        slots[index] = { ammoId = slot.ammoId, owned = slot.owned, selected = slot.selected, locked = slot.locked }
    end
    local preview = self.currentPreview and {
        origin = self.currentPreview.origin,
        target = self.currentPreview.surfaceTarget,
        side = self.currentPreview.side,
        duration = self.currentPreview.duration,
        selectedAmmoId = self.currentPreview.selectedAmmoId,
    } or nil
    return {
        uiBuilt = self.uiBuilt,
        serverNow = view.serverNow,
        inHarbor = view.inHarbor,
        hp = view.hp,
        maxHp = view.maxHp,
        shieldActive = view.shieldActive,
        shieldRemaining = view.shieldRemaining,
        selectedAmmoId = view.selectedAmmoId,
        selectedAmmoOwned = view.selectedAmmoOwned,
        slots = slots,
        cannonCooldown = view.cannonCooldown,
        torpedoCooldown = view.torpedoCooldown,
        sprintCooldown = view.sprintCooldown,
        sprintActive = view.sprintActive,
        sprintRemaining = view.sprintRemaining,
        toast = (self.lastFeedback and view.serverNow < self.toastUntil) and self.lastFeedback.text or nil,
        lastReason = self.lastFeedback and self.lastFeedback.reason or nil,
        feedbackCount = #self.feedbackLog,
        shipActionRequests = self.shipActionRequests,
        preview = preview,
        vfx = vfxDebug,
        connectionCount = #self.connections,
        previewSubscriptionActive = self.previewSubscription ~= nil and not self.stopped,
        assetSelection = self.assetSelection,
    }
end

function Methods:stop()
    self.vfx:destroy()
    if self.stopped then return end
    self.stopped = true
    if self.previewSubscription then
        self.previewSubscription:dispose()
        self.previewSubscription = nil
    end
    if self.combatSubscription then
        self.combatSubscription:dispose()
        self.combatSubscription = nil
    end
    self:destroy_ui()
    self.latestAim = nil
    self.currentPreview = nil
end

function combat_hud.compose_runtime_hooks(hud, baseHooks)
    local base = type(baseHooks) == "table" and baseHooks or {}
    local composed = shallow_hooks(base)
    composed.onShopChanged = function(shop)
        hud.shop = shop
        if hud.sea then hud.sea:show_wallet() end
    end
    composed.isWeaponInputBlocked = function(point)
        return hud:is_input_blocked(point) or safe_call(base.isWeaponInputBlocked, point) == true
    end
    composed.getSkillMount = function() return hud.sea and hud.sea.skillMount end
    composed.getWeaponMount = function()
        if not hud.uiBuilt then hud:_ensure_ui() end
        return hud.sea and hud.sea.weaponMount
    end
    composed.canUseWeapon = function(weapon)
        return hud:can_use_weapon(weapon)
    end
    composed.onWeaponDenied = function(weapon, reason)
        hud:on_weapon_denied(weapon, reason)
    end
    composed.onCustomMessage = function(runtimeInstance, msg)
        if hud.sea and hud.sea:receive(msg) then return true end
        return safe_call(base.onCustomMessage, runtimeInstance, msg)
    end
    composed.onSnapshotApplied = function(runtimeInstance, snapshot)
        safe_call(base.onSnapshotApplied, runtimeInstance, snapshot)
        hud:on_snapshot(runtimeInstance, snapshot)
    end
    composed.onBindPresentation = function(runtimeInstance, bindInfo, character)
        safe_call(base.onBindPresentation, runtimeInstance, bindInfo, character)
        hud:on_bind_presentation(runtimeInstance)
    end
    composed.onAreaChanged = function(runtimeInstance, objects, hit, first, last)
        safe_call(base.onAreaChanged, runtimeInstance, objects, hit, first, last)
        hud:on_area_changed(runtimeInstance, objects, hit, first, last)
    end
    composed.onAreaRam = function(runtimeInstance, rams)
        safe_call(base.onAreaRam, runtimeInstance, rams)
        hud:on_area_ram(runtimeInstance, rams)
    end
    composed.onWeaponReceipt = function(runtimeInstance, msg)
        hud:on_receipt(runtimeInstance, msg)
        safe_call(base.onWeaponReceipt, runtimeInstance, msg)
    end
    composed.onHeartbeat = function(runtimeInstance, deltaTime, elapsedSeconds)
        safe_call(base.onHeartbeat, runtimeInstance, deltaTime, elapsedSeconds)
        hud:tick(runtimeInstance)
        if hud.sea then hud.sea.banner:tick(deltaTime) end
    end
    composed.onCharacterRemoving = function(runtimeInstance)
        safe_call(base.onCharacterRemoving, runtimeInstance)
        hud:on_character_removing(runtimeInstance)
    end
    composed.onStop = function(runtimeInstance)
        hud:stop()
        safe_call(base.onStop, runtimeInstance)
    end
    composed.onWeaponTimeout = function(runtimeInstance, operationId)
        if hud.pendingAmmo and hud.pendingAmmo.operationId == operationId then hud.pendingAmmo = nil end
        hud:notify(combat_view.reason_text("weapon_timeout", nil, hud:_now(runtimeInstance)), "weapon_timeout")
        safe_call(base.onWeaponTimeout, runtimeInstance, operationId)
    end
    return composed
end

return combat_hud
