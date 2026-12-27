-- PC 战斗 HUD、武器冷却叠加、落点预览准星与服务端时钟反馈。只经 EUI 信号交互。

local official_catalog = require("common.assets.official_catalog")
-- EmmyLua 工作区忽略 common/packages 镜像。
---@diagnostic disable-next-line: unresolved-require
local spoke = require("common.packages.spoke.api")
local ballistics = require("common.m1.ballistics")
local scene_config = require("common.m1.scene_config")
local combat_view = require("client.rules.combat_view")
local combat_vfx = require("client.host.combat_vfx")

local combat_hud = {}
local Methods = {}
Methods.__index = Methods

local IMAGE_BUTTON = "official://image/11018"
local IMAGE_PANEL = "official://image/11017"
local IMAGE_HP_FILL = "official://image/30007"
local IMAGE_HP_BG = "official://image/30008"
local IMAGE_CD_RING = "official://image/30013"
local IMAGE_LOCK = "official://image/30031"
local IMAGE_SPRINT = "official://image/14050"
local MAX_FEEDBACK_LOG = 30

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
        shipPresentation = options.shipPresentation,
        scene = scene_config.get_scene(),
        uiBuilt = false,
        stopped = false,
        nodes = {},
        overlayNodes = {},
        connections = {},
        overlayConnections = {},
        overlayTargets = {},
        ammoWidgets = {},
        ammoFlashUntil = {},
        weaponFlashUntil = {},
        previewDots = {},
        receipt = {
            cooldowns = {},
        },
        feedbackLog = {},
        lastFeedback = nil,
        toastUntil = 0,
        latestAim = nil,
        lastScopeKey = nil,
        lastAreaObjects = {},
        lastSnapshot = nil,
        shipActionRequests = 0,
        colors = {
            text = Color.New(245, 248, 255, 255),
            darkText = Color.New(15, 30, 46, 255),
            outline = Color.New(8, 16, 28, 230),
            panel = Color.New(15, 34, 52, 205),
            hp = Color.New(255, 255, 255, 255),
            hpLow = Color.New(255, 95, 80, 255),
            cyan = Color.New(110, 215, 255, 255),
            gold = Color.New(255, 210, 90, 255),
            warning = Color.New(255, 155, 85, 255),
            danger = Color.New(255, 105, 95, 255),
            owned = Color.New(52, 128, 156, 245),
            locked = Color.New(115, 134, 149, 245),
            disabledIcon = Color.New(175, 190, 205, 255),
            white = Color.New(255, 255, 255, 255),
            ringMask = Color.New(16, 24, 36, 185),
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

    for ammoId = 1, 5 do
        local entry = official_catalog.get_entry(string.format("icon_accessory_%02d", ammoId))
        self.assetSelection.ammoIcons[ammoId] = entry and (entry.assetUri or entry.temporaryFallbackUri) or nil
        self.assetSelection.ammoIconFallback[ammoId] = not (entry and entry.assetUri)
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

function Methods:_listen(signal, callback, overlays)
    if not signal or not signal.Connect then
        return
    end
    local conn = safe_call(function()
        return signal:Connect(callback)
    end)
    if conn then
        local list = overlays and self.overlayConnections or self.connections
        list[#list + 1] = conn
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
    self.overlayConnections = {}
    self.ammoWidgets = {}
    self.previewDots = {}

    local root = self:_track(safe_call(function()
        return self.world:CreateUnit("EUILayout", {
            Parent = parentRoot,
            Name = "panel_战斗HUD",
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
            disconnect_all(self.overlayConnections)
            disconnect_all(self.connections)
            self.overlayNodes = {}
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

    local radius = math.min(screen.x * 0.078, screen.y * 0.13)
    local panelW = math.min(640, math.max(360, screen.x * 0.36))
    local panelH = 156
    local panel = self:_track(safe_call(function()
        return self.world:CreateUnit("EUIImage", {
            Parent = root,
            Name = "panel_生命弹位",
            Anchor = Vector2.New(0.5, 0),
            Position = Vector2.New(screen.x * 0.5, 36),
            Size = Vector2.New(panelW, panelH),
            Image = IMAGE_PANEL,
            Color = self.colors.panel,
            TouchEnabled = false,
            Visible = true,
        })
    end))
    if not panel then
        self:destroy_ui()
        return false
    end

    local hpBg = self:_track(safe_call(function()
        return self.world:CreateUnit("EUIImage", {
            Parent = panel, Name = "img_生命底",
            Anchor = Vector2.New(0.5, 0.5), Position = Vector2.New(panelW * 0.5, 126),
            Size = Vector2.New(panelW - 48, 28), Image = IMAGE_HP_BG,
            Color = Color.New(30, 42, 54, 240), TouchEnabled = false,
        })
    end))
    local hpBar = self:_track(safe_call(function()
        return self.world:CreateUnit("EUILoadingBar", {
            Parent = panel, Name = "bar_自身生命",
            Anchor = Vector2.New(0.5, 0.5), Position = Vector2.New(panelW * 0.5, 126),
            Size = Vector2.New(panelW - 56, 22), Image = IMAGE_HP_FILL,
            Percent = 100, Color = self.colors.hp, TouchEnabled = false,
        })
    end))
    local hpLabel = self:_label(panel, "label_自身生命", "500 / 500", 22, self.colors.text,
        Vector2.New(panelW * 0.5, 126), Vector2.New(panelW - 56, 30))
    local shieldLabel = self:_label(panel, "label_自身护盾", "", 17, self.colors.cyan,
        Vector2.New(panelW * 0.5, 148), Vector2.New(panelW - 80, 22))
    if shieldLabel then shieldLabel.Visible = false end
    local statusLabel = self:_label(panel, "label_战斗状态", "就绪", 19, self.colors.text,
        Vector2.New(panelW * 0.25, 97), Vector2.New(panelW * 0.5, 26))
    local ammoNameLabel = self:_label(panel, "label_当前弹种", "当前：霰弹", 19, self.colors.gold,
        Vector2.New(panelW * 0.75, 97), Vector2.New(panelW * 0.5, 26))

    if not hpBg or not hpBar or not hpLabel or not statusLabel or not ammoNameLabel then
        self:destroy_ui()
        return false
    end
    self.hpBar, self.hpLabel = hpBar, hpLabel
    self.shieldLabel, self.statusLabel, self.ammoNameLabel = shieldLabel, statusLabel, ammoNameLabel

    local slotWidth = (panelW - 24) / #combat_view.AMMO_ORDER
    for slotIndex, ammoId in ipairs(combat_view.AMMO_ORDER) do
        local x = 12 + slotWidth * (slotIndex - 0.5)
        local button = self:_track(safe_call(function()
            return self.world:CreateUnit("EUIButton", {
                Parent = panel,
                Name = "btn_弹位_" .. tostring(ammoId),
                Anchor = Vector2.New(0.5, 0.5),
                Position = Vector2.New(x, 55),
                Size = Vector2.New(58, 58),
                NormalImage = IMAGE_BUTTON,
                PressImage = IMAGE_BUTTON,
                ButtonNormalColor = self.colors.owned,
                ButtonPressColor = self.colors.gold,
                TouchEnabled = true,
                SwallowTouchEnabled = true,
                Disabled = false,
                Visible = true,
            })
        end))
        if button then
            local icon = self:_track(safe_call(function()
                return self.world:CreateUnit("EUIImage", {
                    Parent = button, Name = "img_弹位图标",
                    Anchor = Vector2.New(0.5, 0.5), Position = Vector2.New(29, 29),
                    Size = Vector2.New(36, 36), Image = self.assetSelection.ammoIcons[ammoId],
                    TouchEnabled = false,
                })
            end))
            local nameLabel = self:_label(panel, "label_弹种_" .. slotIndex, combat_view.AMMO_NAMES[ammoId],
                17, self.colors.text, Vector2.New(x, 14), Vector2.New(slotWidth, 24))
            local lockIcon = self:_track(safe_call(function()
                return self.world:CreateUnit("EUIImage", {
                    Parent = button, Name = "img_弹位锁",
                    Anchor = Vector2.New(0.5, 0.5), Position = Vector2.New(49, 11),
                    Size = Vector2.New(24, 24), Image = IMAGE_LOCK,
                    TouchEnabled = false, Visible = false,
                })
            end))
            if lockIcon then lockIcon.Visible = false end
            self.ammoWidgets[ammoId] = {
                button = button, icon = icon, lockIcon = lockIcon, nameLabel = nameLabel, slotIndex = slotIndex,
            }
            self:_listen(button.OnTouchBegan, function()
                self:_interrupt_input()
            end)
            self:_listen(button.OnClicked, function()
                self:_interrupt_input()
                self:_request_select_ammo(ammoId)
            end)
        end
    end

    local sprintSize = math.max(64, math.min(94, radius * 0.62))
    local sprintButton = self:_track(safe_call(function()
        return self.world:CreateUnit("EUIButton", {
            Parent = root, Name = "btn_冲刺",
            Anchor = Vector2.New(0.5, 0.5),
            Position = Vector2.New(screen.x - 4.15 * radius, 2.55 * radius),
            Size = Vector2.New(sprintSize, sprintSize),
            NormalImage = IMAGE_BUTTON, PressImage = IMAGE_BUTTON,
            ButtonNormalColor = self.colors.cyan, ButtonPressColor = self.colors.gold,
            TouchEnabled = true, SwallowTouchEnabled = true, Disabled = false, Visible = true,
        })
    end))
    if sprintButton then
        self.sprintButton = sprintButton
        self.sprintIcon = self:_track(safe_call(function()
            return self.world:CreateUnit("EUIImage", {
                Parent = sprintButton, Name = "img_冲刺图标",
                Anchor = Vector2.New(0.5, 0.5), Position = Vector2.New(sprintSize * 0.5, sprintSize * 0.60),
                Size = Vector2.New(sprintSize * 0.48, sprintSize * 0.48), Image = IMAGE_SPRINT,
                TouchEnabled = false,
            })
        end))
        local sprintLabel = self:_label(sprintButton, "label_冲刺", "冲刺", 18, self.colors.darkText,
            Vector2.New(sprintSize * 0.5, sprintSize * 0.22), Vector2.New(sprintSize * 0.9, 24))
        if sprintLabel then
            sprintLabel.OutlineEnabled = false
        end
        self.sprintLabel = sprintLabel
        self:_listen(sprintButton.OnTouchBegan, function()
            self:_interrupt_input()
        end)
        self:_listen(sprintButton.OnClicked, function()
            self:_interrupt_input()
            self:_request_sprint()
        end)
    end

    local toast = self:_track(safe_call(function()
        return self.world:CreateUnit("EUIImage", {
            Parent = root, Name = "panel_战斗提示",
            Anchor = Vector2.New(0.5, 0.5), Position = Vector2.New(screen.x * 0.5, panelH + 66),
            Size = Vector2.New(440, 34), Image = IMAGE_PANEL,
            Color = Color.New(24, 34, 48, 225), TouchEnabled = false, Visible = false,
        })
    end))
    if toast then
        self.toastNode = toast
        self.toastLabel = self:_label(toast, "label_战斗提示", "", 20, self.colors.gold,
            Vector2.New(220, 17), Vector2.New(428, 30))
        toast.Visible = false
    end

    self:_create_preview_nodes()
    self.uiBuilt = true
    self:render(self.runtimeInstance and self:_current_snapshot(self.runtimeInstance) or self.lastSnapshot)
    return true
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
    self.hpBar, self.hpLabel = nil, nil
    self.shieldLabel, self.statusLabel, self.ammoNameLabel = nil, nil, nil
    self.sprintButton = nil
    self.sprintIcon = nil
    self.sprintLabel = nil
    self.toastNode, self.toastLabel = nil, nil
    self.ammoWidgets = {}
    self.overlayTargets = {}
    self.cannonOverlay, self.torpedoOverlay = nil, nil
    self.cannonRing, self.cannonText, self.cannonLimit = nil, nil, nil
    self.torpedoRing, self.torpedoText = nil, nil
    self.reticleNode, self.reticleRing, self.reticleLabel = nil, nil, nil
    self.previewDots = {}
end

function Methods:destroy_ui()
    disconnect_all(self.overlayConnections)
    for index = #self.overlayNodes, 1, -1 do
        destroy_eui(self.overlayNodes[index])
        self.overlayNodes[index] = nil
    end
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
    if result == false then
        return false
    end
    if type(result) == "table" and result.accepted == false then
        self:notify(combat_view.reason_text(result.reason, result.cooldownUntil, self:_now(runtimeInstance), result.action),
            result.reason)
        return false
    end
    return true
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
    local sent = self:_send_ship_action({ action = "select_ammo", ammoId = ammoId })
    if sent then
        local now = self:_now(self.runtimeInstance)
        self.ammoFlashUntil[ammoId] = now + 0.2
    end
    self:_render_now()
    return sent
end

function Methods:notify(text, reason)
    local now = self:_now(self.runtimeInstance)
    self.lastFeedback = { text = text, reason = reason, at = now }
    self.toastUntil = now + 2.0
    self.feedbackLog[#self.feedbackLog + 1] = self.lastFeedback
    if #self.feedbackLog > MAX_FEEDBACK_LOG then
        table.remove(self.feedbackLog, 1)
    end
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

function Methods:_current_view(runtimeInstance)
    local snapshot = self:_current_snapshot(runtimeInstance)
    local pose = self:_ship_pose(snapshot)
    local now = self:_now(runtimeInstance)
    local r = self.receipt
    local cooldowns = snapshot and snapshot.combat and snapshot.combat.cooldowns or {}
    local overrides = {
        shipPosition = pose and pose.position,
        ammoId = r.ammoId,
        sprintUntil = r.sprintUntil,
        sprintCooldownUntil = r.sprintCooldownUntil or (r.cooldowns and r.cooldowns.sprint),
        cannonCooldownUntil = r.cooldowns.cannon or cooldowns.cannon,
        torpedoCooldownUntil = r.cooldowns.torpedo or cooldowns.torpedo,
    }
    -- 若快照已给出更新后的对应字段，清掉回执临时覆盖，避免遮住后续服务端变化。
    if r.ammoId and snapshot and snapshot.combat and snapshot.combat.ammoId == r.ammoId then
        r.ammoId = nil
    end
    if r.sprintUntil and snapshot and snapshot.combat and snapshot.combat.sprintUntil == r.sprintUntil then
        r.sprintUntil = nil
    end
    return combat_view.build(snapshot, now, overrides, self.scene)
end

function Methods:render(snapshot)
    if snapshot then
        self.lastSnapshot = snapshot
    end
    local view = self:_current_view(self.runtimeInstance)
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
        end
        self.statusLabel.Text = status
        self.statusLabel.TextColor = color
    end
    if self.ammoNameLabel then
        self.ammoNameLabel.Text = "当前：" .. view.ammoName .. (view.selectedAmmoOwned and "" or "（未解锁）")
        self.ammoNameLabel.TextColor = view.selectedAmmoOwned and self.colors.gold or self.colors.warning
    end

    for ammoId, widget in pairs(self.ammoWidgets) do
        local slot = view.slots[widget.slotIndex]
        if slot and widget.button then
            local flashing = (self.ammoFlashUntil[ammoId] or 0) > now
            if flashing then
                widget.button.ButtonNormalColor = self.colors.warning
            elseif slot.selected then
                widget.button.ButtonNormalColor = self.colors.gold
            elseif slot.locked then
                widget.button.ButtonNormalColor = self.colors.locked
            else
                widget.button.ButtonNormalColor = self.colors.owned
            end
            if widget.icon then
                widget.icon.Color = slot.locked and self.colors.disabledIcon or self.colors.white
            end
            if widget.lockIcon then widget.lockIcon.Visible = slot.locked end
            if widget.nameLabel then
                widget.nameLabel.TextColor = slot.selected and self.colors.gold
                    or (slot.locked and self.colors.disabledIcon or self.colors.text)
            end
        end
    end

    if self.sprintButton then
        local flashing = (self.weaponFlashUntil.sprint or 0) > now
        if flashing then
            self.sprintButton.ButtonNormalColor = self.colors.danger
        elseif view.sprintActive then
            self.sprintButton.ButtonNormalColor = self.colors.gold
        elseif view.sprintCooldown > 0 then
            self.sprintButton.ButtonNormalColor = Color.New(85, 115, 135, 245)
        else
            self.sprintButton.ButtonNormalColor = self.colors.cyan
        end
        local label = self.sprintLabel
        if label then
            label.Text = view.sprintActive and "生效" or (view.sprintCooldown > 0 and string.format("%.0fs", view.sprintCooldown) or "冲刺")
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
            Parent = overlay, Name = "ring_装填遮罩",
            Anchor = Vector2.New(0.5, 0.5), Position = Vector2.New(size.x * 0.5, size.y * 0.5),
            Size = Vector2.New(size.x * 0.96, size.y * 0.96), Image = IMAGE_CD_RING,
            Percent = 0, Color = self.colors.ringMask, TouchEnabled = false, Visible = false,
        })
    end), true)
    local text = self:_label(overlay, "label_冷却秒数", "", math.max(13, math.floor(size.x * 0.20)),
        self.colors.text, Vector2.New(size.x * 0.5, size.y * 0.48), Vector2.New(size.x * 0.9, 26), nil, true)
    if text then text.Visible = false end
    local limit = self:_label(overlay, "label_武器限制", "", 13, self.colors.warning,
        Vector2.New(size.x * 0.5, size.y + 12), Vector2.New(size.x * 1.45, 22), nil, true)
    if limit then limit.Visible = false end
    return { root = overlay, ring = ring, text = text, limit = limit }
end

function Methods:_sync_weapon_overlays(view)
    local buttons = self.shipPresentation and self.shipPresentation.get_weapon_buttons
        and self.shipPresentation.get_weapon_buttons() or nil
    for _, pair in ipairs({
        { key = "cannon", button = buttons and buttons.cannon, field = "cannonOverlay" },
        { key = "torpedo", button = buttons and buttons.torpedo, field = "torpedoOverlay" },
    }) do
        local current = self[pair.field]
        if pair.button then
            if not current or current.button ~= pair.button or not current.root then
                if current then
                    local staleNodes = {}
                    for index = #self.overlayNodes, 1, -1 do
                        local node = self.overlayNodes[index]
                        if node == current.root or node == current.ring or node == current.text or node == current.limit then
                            destroy_eui(node)
                            staleNodes[node] = true
                            table.remove(self.overlayNodes, index)
                        end
                    end
                    for index = #self.nodes, 1, -1 do
                        if staleNodes[self.nodes[index]] then
                            table.remove(self.nodes, index)
                        end
                    end
                end
                current = self:_make_weapon_overlay(pair.key, pair.button)
                if current then
                    current.button = pair.button
                    self[pair.field] = current
                else
                    self[pair.field] = nil
                end
            end
            current = self[pair.field]
            if current then
                local remaining = pair.key == "cannon" and view.cannonCooldown or view.torpedoCooldown
                local total = pair.key == "cannon" and view.cannonTotal or view.torpedoTotal
                if current.ring then
                    current.ring.Visible = remaining > 0.02
                    current.ring.Percent = math.min(100, remaining / math.max(1, total) * 100)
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
        elseif current then
            if current.root then destroy_eui(current.root) end
            self[pair.field] = nil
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
        local physics = safe_call(function()
            return game:GetService("PhysicsService")
        end)
        local island = safe_call(function()
            return self.world:FindFirstChild(self.scene.island.name)
        end)
        local canRaycast = physics and physics.Raycast and rawget(_G, "RaycastParams")
            and Enums and Enums.RaycastFilterType
        if canRaycast then
            local params = safe_call(function()
                local p = RaycastParams.New()
                if island and Enums.RaycastFilterType.Include then
                    p.FilterType = Enums.RaycastFilterType.Include
                    p.FilterDescendantsInstances = { island }
                else
                    p.FilterType = Enums.RaycastFilterType.Exclude
                    p.FilterDescendantsInstances = {}
                end
                return p
            end)
            local tx, tz = projected.surfaceTarget.x, projected.surfaceTarget.z
            local topY = math.max(self.scene.sea.y, pose.position.y) + 30
            local hit = params and safe_call(function()
                return physics:Raycast(Vector3.New(tx, topY, tz),
                    Vector3.New(0, self.scene.sea.y - 2 - topY, 0), params)
            end)
            if hit and hit.Position and hit.Position.y >= self.scene.sea.y - 0.1
                and hit.Position.y <= self.scene.sea.y + 6 then
                projected.surfaceTarget = { x = hit.Position.x, y = hit.Position.y, z = hit.Position.z }
            end
        end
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

function Methods:_scope_key(runtimeInstance, snapshot)
    local syncState = runtimeInstance and runtimeInstance.syncState
    local voyageId = (snapshot and snapshot.voyageId) or (syncState and syncState.currentSnapshot and syncState.currentSnapshot.voyageId)
    local entryId = (snapshot and snapshot.entryId) or (syncState and syncState.currentSnapshot and syncState.currentSnapshot.entryId)
    local epoch = (snapshot and snapshot.connectionEpoch) or (syncState and syncState.currentSnapshot and syncState.currentSnapshot.connectionEpoch)
    local characterId = syncState and syncState.characterId or self.boundCharacterId
    if not voyageId and not entryId and not characterId then
        return nil
    end
    return table.concat({ tostring(entryId), tostring(voyageId), tostring(epoch), tostring(characterId) }, "|")
end

function Methods:_check_scope(runtimeInstance, snapshot)
    local key = self:_scope_key(runtimeInstance, snapshot)
    if key and self.lastScopeKey and key ~= self.lastScopeKey then
        self.vfx:clear()
        self.lastAreaObjects = {}
        self.receipt = { cooldowns = {} }
        self.currentPreview = nil
        self.latestAim = nil
        if self.reticleNode then self.reticleNode.Visible = false end
        for _, dot in ipairs(self.previewDots or {}) do dot.node.Visible = false end
    end
    if key then self.lastScopeKey = key end
end

function Methods:_render_now()
    self:render(self:_current_snapshot(self.runtimeInstance))
end

function Methods:on_snapshot(runtimeInstance, snapshot)
    self.runtimeInstance = runtimeInstance
    if snapshot then self.lastSnapshot = snapshot end
    self:_check_scope(runtimeInstance, snapshot)
    if not self.uiBuilt then self:_ensure_ui() end
    self:_render_now()
end

function Methods:on_area_changed(runtimeInstance, objects, hit)
    self.runtimeInstance = runtimeInstance
    self:_check_scope(runtimeInstance, self:_current_snapshot(runtimeInstance))
    local now = self:_now(runtimeInstance)
    self.lastAreaObjects = objects or {}
    self.vfx:sync_salvos(self.lastAreaObjects, now)
    if hit then
        self.vfx:impact(hit, now)
    end
    self.vfx:update_ships(self.lastAreaObjects, self:_current_snapshot(runtimeInstance), self.shipPresentation, now)
    if not self.uiBuilt then self:_ensure_ui() end
    self:_render_now()
end

function Methods:on_receipt(runtimeInstance, msg)
    self.runtimeInstance = runtimeInstance
    if type(msg) ~= "table" then
        return
    end
    local now = self:_now(runtimeInstance)
    local r = self.receipt
    if type(msg.cooldownUntil) == "number" then
        if msg.action == "sprint" then
            r.sprintCooldownUntil = msg.cooldownUntil
        elseif msg.weapon == "cannon" or msg.weapon == "torpedo" then
            r.cooldowns[msg.weapon] = msg.cooldownUntil
        end
    end

    if msg.action == "sprint" then
        if msg.accepted then
            local snapshot = self:_current_snapshot(runtimeInstance)
            local combat = snapshot and snapshot.combat or {}
            r.sprintUntil = msg.sprintUntil or combat.sprintUntil
            local activeUntil = r.sprintUntil or 0
            if activeUntil > now then
                self:notify("冲刺已生效", nil)
            else
                self:notify("冲刺请求已受理", nil)
            end
        else
            self.weaponFlashUntil.sprint = now + 0.45
            self:notify(combat_view.reason_text(msg.reason, msg.cooldownUntil, now, "sprint"), msg.reason)
        end
    elseif msg.action == "select_ammo" then
        if msg.accepted then
            local snapshot = self:_current_snapshot(runtimeInstance)
            local ammoId = msg.ammoId or (snapshot and snapshot.combat and snapshot.combat.ammoId)
            r.ammoId = ammoId
            local ammoName = combat_view.AMMO_NAMES[ammoId] or tostring(ammoId)
            self:notify("已切换：" .. ammoName, nil)
        else
            if type(msg.ammoId) == "number" then
                self.ammoFlashUntil[msg.ammoId] = now + 0.45
            end
            self:notify("切弹失败：" .. combat_view.reason_text(msg.reason, msg.cooldownUntil, now), msg.reason)
        end
    elseif msg.action ~= nil then
        if not msg.accepted then
            self:notify(combat_view.reason_text(msg.reason, msg.cooldownUntil, now, msg.action), msg.reason)
        end
    elseif msg.weapon == "cannon" or msg.weapon == "torpedo" then
        if msg.accepted then
            if type(msg.salvo) == "table" then
                self.vfx:observe_salvo(msg.salvo, now)
            end
        else
            self.weaponFlashUntil[msg.weapon] = now + 0.45
            self:notify(combat_view.reason_text(msg.reason, msg.cooldownUntil, now), msg.reason)
        end
    end
    if not self.uiBuilt then self:_ensure_ui() end
    self:_render_now()
end

function Methods:on_character_removing(runtimeInstance)
    self.runtimeInstance = runtimeInstance
    self.boundCharacterId = nil
    self.vfx:clear()
    self.lastAreaObjects = {}
    self.latestAim = nil
    self.currentPreview = nil
    if self.reticleNode then self.reticleNode.Visible = false end
    for _, dot in ipairs(self.previewDots or {}) do dot.node.Visible = false end
end

function Methods:play_salvo(salvo, nowSeconds)
    local now = nowSeconds or self:_now(self.runtimeInstance)
    return self.vfx:observe_salvo(salvo, now)
end

function Methods:clear_effects()
    self.vfx:clear()
end

function Methods:is_input_blocked(point)
    if not point or not self.uiBuilt then return false end
    local candidates = { self.sprintButton }
    for _, widget in pairs(self.ammoWidgets or {}) do
        candidates[#candidates + 1] = widget.button
    end
    for _, node in ipairs(candidates) do
        if node and safe_call(function() return node.Visible end) then
            local hit = safe_call(function() return node:HitTest(point) end)
            if hit == true then return true end
            local pos, size = node.Position, node.Size
            if pos and size and math.abs(point.x - pos.x) <= size.x * 0.5
                and math.abs(point.y - pos.y) <= size.y * 0.5 then
                return true
            end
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
    local now = self:_now(runtimeInstance)
    if not self.uiBuilt then self:_ensure_ui() end
    self.vfx:update_ships(self.lastAreaObjects, self:_current_snapshot(runtimeInstance), self.shipPresentation, now)
    self.vfx:update(now)
    self:render(self:_current_snapshot(runtimeInstance))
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
        overlayConnectionCount = #self.overlayConnections,
        previewSubscriptionActive = self.previewSubscription ~= nil and not self.stopped,
        assetSelection = self.assetSelection,
    }
end

function Methods:stop()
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
    self.vfx:destroy()
    self:destroy_ui()
    self.latestAim = nil
    self.currentPreview = nil
end

function combat_hud.compose_runtime_hooks(hud, baseHooks)
    local base = type(baseHooks) == "table" and baseHooks or {}
    local composed = shallow_hooks(base)
    composed.isWeaponInputBlocked = function(point)
        return hud:is_input_blocked(point) or safe_call(base.isWeaponInputBlocked, point) == true
    end
    composed.canUseWeapon = function(weapon)
        return hud:can_use_weapon(weapon)
    end
    composed.onWeaponDenied = function(weapon, reason)
        hud:on_weapon_denied(weapon, reason)
    end
    composed.onSnapshotApplied = function(runtimeInstance, snapshot)
        safe_call(base.onSnapshotApplied, runtimeInstance, snapshot)
        hud:on_snapshot(runtimeInstance, snapshot)
    end
    composed.onAreaChanged = function(runtimeInstance, objects, hit)
        safe_call(base.onAreaChanged, runtimeInstance, objects, hit)
        hud:on_area_changed(runtimeInstance, objects, hit)
    end
    composed.onWeaponReceipt = function(runtimeInstance, msg)
        hud:on_receipt(runtimeInstance, msg)
        safe_call(base.onWeaponReceipt, runtimeInstance, msg)
    end
    composed.onHeartbeat = function(runtimeInstance, deltaTime, elapsedSeconds)
        safe_call(base.onHeartbeat, runtimeInstance, deltaTime, elapsedSeconds)
        hud:tick(runtimeInstance)
    end
    composed.onCharacterRemoving = function(runtimeInstance)
        safe_call(base.onCharacterRemoving, runtimeInstance)
        hud:on_character_removing(runtimeInstance)
    end
    composed.onWeaponTimeout = function(runtimeInstance, operationId)
        hud:notify(combat_view.reason_text("weapon_timeout", nil, hud:_now(runtimeInstance)), "weapon_timeout")
        safe_call(base.onWeaponTimeout, runtimeInstance, operationId)
    end
    return composed
end

return combat_hud
