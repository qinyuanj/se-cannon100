-- 只消费正式快照字段与 onPickupClaim 钩子；探针接口为 get_models() 与 get_notice()。
local official_catalog = require("common.assets.official_catalog")
local effect_pool = require("client.host.effect_pool")
local vfx_spec_resolver = require("client.rules.vfx_spec_resolver")
local hud_layout = require("client.rules.hud_layout")
local reward_view = require("client.rules.reward_view")

local reward_presenter = {}
local Methods = {}
Methods.__index = Methods

local IMAGE_FADE_STRIP = "official://image/15009"
local IMAGE_NOTICE = "official://image/10045"
local PICKUP_CATALOG_KEY = { chest = "scene_island_chest", bottle = "scene_drift_bottle" }
local PICKUP_LABEL = { chest = "宝箱", bottle = "漂流瓶" }
local PICKUP_SCALE = { chest = 1.0, bottle = 0.12 }
local MODEL_Y_OFFSET = 0.15
local BEACON_CATALOG_KEY = { chest = "scene_chest_beacon", bottle = "scene_bottle_ring" }
local BEACON_NAME_PREFIX = { chest = "fx_宝箱光柱_", bottle = "fx_漂流瓶水圈_" }
local CHEST_BEACON_Y_OFFSET = MODEL_Y_OFFSET
-- 实测 official://mesh/54531 在 Scale.y=1.508 时网格顶高达 17.0 m，严压在中央 17.5 m 石拱之下避免穿模抢主地标。
local CHEST_BEACON_SCALE = { x = 0.56, y = 1.508, z = 0.56 }
local CHEST_BEACON_ALPHA = 0.58
local CHEST_BEACON_COLOR_RGB = { 255, 224, 132 }
local BOTTLE_RING_Y = 0.20
local BOTTLE_RING_SCALE = { x = 0.60, y = 0.08, z = 0.60 }
local BOTTLE_RING_SKIN_NAME = "skin_漂流瓶水圈"
local BOTTLE_RING_MESH_URI = official_catalog.get_entry(BEACON_CATALOG_KEY.bottle).assetUri
local BOTTLE_RING_SKIN_ID = "official://skin/"
    .. assert(BOTTLE_RING_MESH_URI and BOTTLE_RING_MESH_URI:match("^official://mesh/(%d+)$"),
        "invalid scene_bottle_ring mesh uri")
    .. "_0"
local BOTTLE_RING_COLOR_RGB = { 212, 246, 236 }
-- SE 引擎 MaterialParam.MaterialTransparentMode 枚举值：2 表示半透明混合模式（使 MaterialAlpha 生效）。
local BOTTLE_RING_TRANSPARENT_MODE = 2
local BOTTLE_RING_ALPHA = 0.46
local BOTTLE_RING_EMISSIVE_INTENSITY_1 = 1.2
local NO_COLLIDE_FIELDS = { "CanCollide", "CanQuery", "CanTouch", "PhysicsActive" }
local ROW_HEIGHT = 28
local PANEL_PADDING = 10
local NOTICE_GAP = 9

local function safe_call(fn, ...)
    if type(fn) ~= "function" then return nil end
    local ok, result = pcall(fn, ...)
    return ok and result or nil
end

local function finite(value)
    return type(value) == "number" and value == value
        and value ~= math.huge and value ~= -math.huge
end

local function whole(value)
    return finite(value) and value % 1 == 0
end

local function non_empty(value)
    return type(value) == "string" and #value > 0
end

local function valid_position(value)
    return type(value) == "table" and finite(value.x) and finite(value.y) and finite(value.z)
end

local function copy_position(value)
    return { x = value.x, y = value.y, z = value.z }
end

local function shallow_hooks(base)
    local copy = {}
    for key, value in pairs(base or {}) do copy[key] = value end
    return copy
end

local function disconnect_all(connections)
    for index = #connections, 1, -1 do
        local conn = connections[index]
        if conn and conn.Disconnect then
            safe_call(function() conn:Disconnect() end)
        end
        connections[index] = nil
    end
end

local function destroy_unit(unit)
    if not unit then return end
    safe_call(function() unit.Visible = false end)
    safe_call(function() unit:RemoveFromParent() end)
    safe_call(function() unit:Destroy() end)
end

local function self_voyage_id(snapshot)
    if type(snapshot) ~= "table" then return nil end
    local voyageId = snapshot.voyageId
        or (type(snapshot.combat) == "table" and snapshot.combat.voyageId)
        or (type(snapshot.voyage) == "table" and snapshot.voyage.voyageId)
    return non_empty(voyageId) and voyageId or nil
end

local function make_color3(rgb)
    if Color3 and type(Color3.FromRGB) == "function" then
        return Color3.FromRGB(rgb[1], rgb[2], rgb[3])
    end
    return Color.New(rgb[1], rgb[2], rgb[3], 255)
end

local function make_material_param(props)
    if MaterialParam and type(MaterialParam.New) == "function" then
        return MaterialParam.New(props)
    end
    return props
end

local function beacon_position(item, position)
    if item == "bottle" then
        return Vector3.New(position.x, BOTTLE_RING_Y, position.z)
    end
    return Vector3.New(position.x, position.y + CHEST_BEACON_Y_OFFSET, position.z)
end

local function beacon_scale(item)
    local scale = item == "bottle" and BOTTLE_RING_SCALE or CHEST_BEACON_SCALE
    return Vector3.New(scale.x, scale.y, scale.z)
end

local function disable_part_collision(unit)
    for _, field in ipairs(NO_COLLIDE_FIELDS) do
        safe_call(function() unit[field] = false end)
    end
end

local function set_model_position(model, position)
    safe_call(function()
        model.unit.Position = Vector3.New(position.x, position.y + MODEL_Y_OFFSET, position.z)
    end)
    if model.beaconUnit then
        safe_call(function()
            model.beaconUnit.Position = beacon_position(model.item, position)
        end)
    end
    model.position = copy_position(position)
end

function reward_presenter.new(options)
    options = options or {}
    local world = options.world or safe_call(function() return game:GetService("World") end)
    assert(world, "world required")
    return setmetatable({
        world = world,
        shipPresentation = options.shipPresentation,
        view = reward_view.new(),
        models = {},
        nodes = {},
        connections = {},
        labels = {},
        uiBuilt = false,
        stopped = false,
        rootNode = nil,
        noticeNode = nil,
        noticeLabel = nil,
        panelNode = nil,
        runtimeInstance = nil,
        lastSnapshot = nil,
        lastServerNow = nil,
        lastScopeKey = nil,
        pausedForCharacter = false,
        currentNotice = nil,
        noticeQueue = {},
        rainUnit = nil,
        rainSerial = nil,
        rainHost = nil,
        rainOwner = nil,
        vfxResolver = vfx_spec_resolver.new(),
        colors = nil,
    }, Methods)
end

function Methods:_now(runtimeInstance)
    local serverNow = safe_call(function() return self.world:GetServerTime() end)
    if finite(serverNow) then
        self.lastServerNow = serverNow
        return serverNow
    end
    if runtimeInstance and finite(runtimeInstance.elapsedSeconds) and self.lastServerNow == nil then
        return runtimeInstance.elapsedSeconds
    end
    return self.lastServerNow or 0
end

function Methods:_current_snapshot(runtimeInstance)
    return (runtimeInstance and runtimeInstance.syncState and runtimeInstance.syncState.currentSnapshot)
        or self.lastSnapshot
end

function Methods:_check_scope(runtimeInstance, snapshot)
    local syncState = runtimeInstance and runtimeInstance.syncState
    local voyageId = (snapshot and snapshot.voyageId)
        or (syncState and syncState.currentSnapshot and syncState.currentSnapshot.voyageId)
    local entryId = (snapshot and snapshot.entryId)
        or (syncState and syncState.currentSnapshot and syncState.currentSnapshot.entryId)
    local epoch = (snapshot and snapshot.connectionEpoch)
        or (syncState and syncState.currentSnapshot and syncState.currentSnapshot.connectionEpoch)
    local characterId = syncState and syncState.characterId
    if not voyageId and not entryId and not characterId then return end
    local key = table.concat({ tostring(entryId), tostring(voyageId), tostring(epoch), tostring(characterId) }, "|")
    if self.lastScopeKey and key ~= self.lastScopeKey then
        self:_clear_transient()
    end
    self.lastScopeKey = key
end

function Methods:_resume_for_character(runtimeInstance)
    if not self.pausedForCharacter then return end
    local syncState = runtimeInstance and runtimeInstance.syncState
    if not (syncState and syncState.characterId ~= nil) then return end
    self.pausedForCharacter = false
    if not self.view.dead and syncState.area and type(syncState.area.objects) == "table" then
        self:_sync_models(syncState.area.objects)
    end
end

function Methods:_clear_transient()
    self.currentNotice, self.noticeQueue = nil, {}
    self:_destroy_rain()
    self:_clear_models()
end

function Methods:_listen(signal, callback)
    if not signal or type(signal.Connect) ~= "function" then return end
    local conn = safe_call(function() return signal:Connect(callback) end)
    if conn then self.connections[#self.connections + 1] = conn end
end

function Methods:_create_eui(kind, props)
    local node = safe_call(function() return self.world:CreateUnit(kind, props) end)
    if node then self.nodes[#self.nodes + 1] = node end
    return node
end

function Methods:_label(parent, name, text, fontSize, color, position, size, alignMode)
    local align = Enums and Enums.EUITextHorizontalAlignment
    local vertical = Enums and Enums.EUITextVerticalAlignment
    local hAlign = align and align.Center or nil
    local anchor = Vector2.New(0.5, 0.5)
    if alignMode == "left" or alignMode == true then
        hAlign = align and align.Left or nil
        anchor = Vector2.New(0, 0.5)
    elseif alignMode == "right" then
        hAlign = align and (align.Right or align.Center) or nil
        anchor = Vector2.New(1, 0.5)
    end
    return self:_create_eui("EUITextLabel", {
        Parent = parent, Name = name,
        Anchor = anchor,
        Position = position, Size = size, Text = text, FontSize = fontSize,
        TextColor = color, TextHorizontalAlignment = hAlign,
        TextVerticalAlignment = vertical and vertical.Center or nil,
        OutlineEnabled = true, OutlineColor = self.colors.outline, OutlineWidth = 3,
        TouchEnabled = false, SwallowTouchEnabled = false, Visible = true,
    })
end

function Methods:_ensure_ui()
    if self.uiBuilt and self.rootNode then return true end
    if self.stopped then return false end
    local manager = safe_call(function()
        local players = game:GetService("Players")
        local player = players and players.LocalPlayer
        return player and player.PlayerGui and player.PlayerGui.EuiManager
    end)
    local parentRoot = manager and safe_call(function() return manager:GetRootNode() end) or nil
    local screen = manager and safe_call(function() return manager:GetDeviceResolution() end)
        or (parentRoot and parentRoot.Size)
    if not parentRoot or not screen or not finite(screen.x) or not finite(screen.y)
        or screen.x <= 0 or screen.y <= 0 then
        return false
    end
    self:destroy_ui()
    local geometry = hud_layout.compute_layout(screen.x, screen.y)
    local scale = geometry.screen.scale
    local statusRect = geometry.topLevel.rewardStatus
    local noticeRect = geometry.topLevel.rewardNotice
    self.rowHeight = statusRect.rowHeight or math.max(18, math.floor(ROW_HEIGHT * scale + 0.5))
    self.panelPadding = statusRect.padY or math.max(4, math.floor(PANEL_PADDING * scale + 0.5))
    self.noticeGap = statusRect.gapY or math.max(4, math.floor(NOTICE_GAP * scale + 0.5))
    self.panelWidth = statusRect.width
    self.colors = {
        text = Color.New(255, 248, 235, 255), gold = Color.New(255, 210, 87, 255),
        cyan = Color.New(122, 226, 255, 255), warning = Color.New(255, 165, 85, 255),
        success = Color.New(124, 255, 178, 255), outline = Color.New(31, 16, 7, 245),
        panel = Color.New(56, 32, 18, 255), notice = Color.New(255, 255, 255, 255),
    }
    local root = self:_create_eui("EUILayout", {
        Parent = parentRoot, Name = "panel_奖励反馈",
        Anchor = Vector2.New(0, 0), Position = Vector2.New(0, 0), Size = Vector2.New(screen.x, screen.y),
        TouchEnabled = false, SwallowTouchEnabled = false, Visible = true,
    })
    if not root then return false end
    self.rootNode = root
    self:_listen(root.Destroying, function()
        if self.rootNode ~= root then return end
        disconnect_all(self.connections)
        self.nodes, self.labels, self.rowStrips = {}, {}, {}
        self.rootNode, self.noticeNode, self.noticeLabel, self.panelNode = nil, nil, nil, nil
        self.uiBuilt = false
        self:_clear_transient()
    end)
    local panelW = statusRect.width
    local panelTopY = screen.y - statusRect.y
    local rightX = statusRect.right
    local font = hud_layout.scaled_font(hud_layout.FONT_BASE.REWARD_LINE, scale)
    local summaryFont = hud_layout.scaled_font(hud_layout.FONT_BASE.REWARD_SUMMARY, scale)
    local noticeFont = hud_layout.scaled_font(hud_layout.FONT_BASE.REWARD_NOTICE, scale)
    local noticeH = noticeRect.height
    -- 方案 Y：右上奖励提示采用 10045 斜纹亮金条，奖励状态采用透明容器 + 逐行 15009 右实左渐隐条，与货币条严格共右轴线。
    local notice = self:_create_eui("EUIImage", {
        Parent = root, Name = "panel_奖励提示", Anchor = Vector2.New(1, 1),
        Position = Vector2.New(rightX, screen.y - noticeRect.y), Size = Vector2.New(panelW, noticeH),
        Image = IMAGE_NOTICE, Color = self.colors.notice, LocalZOrder = 18,
        TouchEnabled = false, SwallowTouchEnabled = false, Visible = false,
    })
    local panel = self:_create_eui("EUILayout", {
        Parent = root, Name = "panel_奖励状态", Anchor = Vector2.New(1, 1),
        Position = Vector2.New(rightX, panelTopY),
        Size = Vector2.New(panelW, self.rowHeight),
        LocalZOrder = 18, TouchEnabled = false, SwallowTouchEnabled = false, Visible = false,
    })
    if not notice or not panel then
        self:destroy_ui()
        return false
    end
    self.noticeNode, self.panelNode = notice, panel
    self.noticeLabel = self:_label(notice, "label_奖励提示", "", noticeFont, self.colors.text,
        Vector2.New(panelW * 0.5, noticeH * 0.5), Vector2.New(panelW - 20, noticeH - 4), "center")
    local rows = {
        { "summary", "label_奖励摘要", 0.80 },
        { "earned", "label_奖励本局赏金", 0.68 },
        { "kill", "label_奖励击沉收益", 0.72 },
        { "pickup", "label_奖励领取", 0.72 },
        { "effectsA", "label_奖励效果一", 0.66 },
        { "effectsB", "label_奖励效果二", 0.66 },
    }
    self.rowStrips = {}
    for _, row in ipairs(rows) do
        local strip = self:_create_eui("EUIImage", {
            Parent = panel, Name = "img_" .. row[2] .. "_bg",
            Anchor = Vector2.New(1, 0.5),
            Position = Vector2.New(panelW, 0),
            Size = Vector2.New(panelW, math.max(16, self.rowHeight - 2)),
            Image = IMAGE_FADE_STRIP, Color = self.colors.panel, Opacity = row[3],
            FlippedX = true, TouchEnabled = false, SwallowTouchEnabled = false, Visible = false,
        })
        self.rowStrips[row[1]] = strip
        local size = row[1] == "summary" and summaryFont or font
        self.labels[row[1]] = self:_label(panel, row[2], "", size, self.colors.text,
            Vector2.New(panelW - 10, 0), Vector2.New(panelW - 20, self.rowHeight), "right")
    end
    if not self.noticeLabel or not self.labels.summary then
        self:destroy_ui()
        return false
    end
    self.uiBuilt = true
    self:_render_ui(self.runtimeInstance, self:_now(self.runtimeInstance))
    return true
end

function Methods:destroy_ui()
    disconnect_all(self.connections)
    self.rootNode, self.noticeNode, self.noticeLabel, self.panelNode = nil, nil, nil, nil
    self.labels, self.rowStrips, self.uiBuilt = {}, {}, false
    local nodes = self.nodes
    self.nodes = {}
    for index = #nodes, 1, -1 do
        destroy_unit(nodes[index])
        nodes[index] = nil
    end
end

function Methods:_pump_notice(now)
    if self.currentNotice and now >= self.currentNotice.expiresAt then
        self.currentNotice = nil
    end
    if self.currentNotice == nil and #self.noticeQueue > 0 then
        local nextNotice = table.remove(self.noticeQueue, 1)
        nextNotice.startedAt = now
        nextNotice.expiresAt = now + nextNotice.duration
        self.currentNotice = nextNotice
    end
end

function Methods:_enqueue_events(events, now)
    if not events or #events == 0 then return end
    local existing = {}
    if self.currentNotice then existing[self.currentNotice.key] = self.currentNotice end
    for _, queued in ipairs(self.noticeQueue) do existing[queued.key] = queued end
    for _, event in ipairs(events) do
        local notice = existing[event.key]
        if not notice then
            notice = { key = event.key }
            existing[event.key] = notice
            self.noticeQueue[#self.noticeQueue + 1] = notice
        end
        notice.text, notice.kind, notice.duration = event.text, event.kind, event.duration
        if notice == self.currentNotice then notice.expiresAt = now + event.duration end
    end
    self:_pump_notice(now)
end

function Methods:_render_ui(runtimeInstance, nowSeconds)
    if not self.uiBuilt or self.stopped then return end
    local now = finite(nowSeconds) and nowSeconds or self:_now(runtimeInstance)
    self:_pump_notice(now)
    local desc = reward_view.describe(self.view, now)
    local suppressed = self.pausedForCharacter
    local colors = self.colors
    local notice = self.currentNotice
    local showNotice = notice ~= nil and now < notice.expiresAt and not suppressed
    if self.noticeNode then self.noticeNode.Visible = showNotice end
    if self.noticeLabel then
        if showNotice then
            self.noticeLabel.Text = notice.text
            self.noticeLabel.TextColor = notice.kind == "confirmed" and colors.success
                or notice.kind == "claim" and colors.cyan
                or notice.kind == "pending" and colors.warning or colors.gold
        else
            self.noticeLabel.Text = ""
        end
    end
    local showPanel = desc.panelVisible and not suppressed
    if self.panelNode then self.panelNode.Visible = showPanel end
    if not showPanel then return end
    local killColor = desc.killReward
        and (desc.killReward.status == "confirmed" and colors.success or colors.warning) or colors.text
    local pickupColor = desc.pickup
        and (desc.pickup.status == "confirmed" and colors.success or colors.warning)
        or colors.gold
    local lines = {
        { "summary", desc.summaryLine, colors.gold },
        { "earned", desc.earnedLine, colors.text },
        { "kill", desc.killLine, killColor, desc.killReward },
        { "pickup", desc.pickupLine, pickupColor, desc.pickup },
        { "effectsA", desc.effectsLineA, colors.cyan },
        { "effectsB", desc.effectsLineB, colors.cyan },
    }
    local count = 0
    for _, item in ipairs(lines) do
        local receipt = item[4]
        local showingReceipt = showNotice and receipt and receipt.key == notice.key
        item.visible = item[2] ~= nil and item[2] ~= "" and not showingReceipt
        if item.visible then count = count + 1 end
    end
    local rowH = self.rowHeight or ROW_HEIGHT
    local padY = self.panelPadding or PANEL_PADDING
    local noticeGap = self.noticeGap or NOTICE_GAP
    local panelW = self.panelWidth or self.panelNode.Size.x
    local height = count * rowH + 2 * padY
    local panel = self.panelNode
    if panel.Size.y ~= height then
        panel.Size = Vector2.New(panel.Size.x, height)
        self.noticeNode.Position = Vector2.New(panel.Position.x, panel.Position.y - height - noticeGap)
    end
    local y = height - padY - rowH * 0.5
    for _, item in ipairs(lines) do
        local label = self.labels[item[1]]
        local strip = self.rowStrips and self.rowStrips[item[1]]
        if strip then
            strip.Visible = item.visible
            if item.visible and strip.Position.y ~= y then
                strip.Position = Vector2.New(panelW, y)
            end
        end
        if label then
            label.Visible = item.visible
            label.Text = item[2] or ""
            label.TextColor = item[3]
            if label.Visible then
                if label.Position.y ~= y then label.Position = Vector2.New(panelW - 10, y) end
                y = y - rowH
            end
        end
    end
end

function Methods:_destroy_model(key)
    local model = self.models[key]
    if not model then return end
    self.models[key] = nil
    destroy_unit(model.unit)
    destroy_unit(model.beaconUnit)
end

function Methods:_clear_models()
    for key in pairs(self.models) do self:_destroy_model(key) end
end

function Methods:_create_beacon(object)
    local catalogKey = BEACON_CATALOG_KEY[object.item]
    local entry = catalogKey and official_catalog.get_entry(catalogKey) or nil
    local beaconUri = entry and entry.assetUri
    local prefix = BEACON_NAME_PREFIX[object.item]
    if not beaconUri or not prefix then return nil, nil, nil end
    local beaconName = prefix .. tostring(object.id)
    local position = beacon_position(object.item, object.position)
    local scale = beacon_scale(object.item)
    local beacon = safe_call(function()
        return self.world:CreateUnit("RenderUnit", {
            Name = beaconName, RenderMeshId = beaconUri,
            Position = position, Scale = scale, CastShadow = false,
        })
    end)
    if not beacon then return nil, nil, nil end
    disable_part_collision(beacon)
    safe_call(function() beacon.CastShadow = false end)
    safe_call(function() beacon.Parent = self.world end)
    safe_call(function() beacon.Name = beaconName end)
    safe_call(function() beacon.Scale = scale end)
    -- SE 运行时 RenderUnit（UseSkinList=false）只写 ModelColor1，不写 ModelColor2~4 以防副槽重载冲掉主槽染色。
    safe_call(function() beacon.UseSkinList = false end)
    if type(beacon.SetRenderMeshWithDefaultSkin) == "function" then
        safe_call(function() beacon:SetRenderMeshWithDefaultSkin(beaconUri) end)
    end
    if object.item == "chest" then
        safe_call(function() beacon.ModelColor1 = make_color3(CHEST_BEACON_COLOR_RGB) end)
        safe_call(function() beacon.ModelAlpha = CHEST_BEACON_ALPHA end)
    elseif object.item == "bottle" then
        local skin = safe_call(function()
            return self.world:CreateUnit("SkinUnit", {
                Name = BOTTLE_RING_SKIN_NAME,
                Parent = beacon,
                UseSkinList = false,
                SkinId = BOTTLE_RING_SKIN_ID,
            })
        end)
        if skin then
            safe_call(function() skin.Parent = beacon end)
            safe_call(function() skin.UseSkinList = false end)
            safe_call(function() skin.SkinId = BOTTLE_RING_SKIN_ID end)
            safe_call(function()
                skin.MaterialParam = make_material_param({
                    MaterialTransparentMode = BOTTLE_RING_TRANSPARENT_MODE,
                    MaterialAlpha = BOTTLE_RING_ALPHA,
                    MaterialEmissiveIntensity1 = BOTTLE_RING_EMISSIVE_INTENSITY_1,
                })
            end)
            safe_call(function() skin.ModelColor1 = make_color3(BOTTLE_RING_COLOR_RGB) end)
        end
    end
    return beacon, beaconName, beaconUri
end

function Methods:_create_model(object)
    local entry = official_catalog.get_entry(PICKUP_CATALOG_KEY[object.item])
    local meshUri = entry and entry.assetUri
    if not meshUri then return nil end
    local scale = PICKUP_SCALE[object.item]
    local name = "pickup_" .. PICKUP_LABEL[object.item] .. "_" .. tostring(object.id)
    local unit = safe_call(function()
        return self.world:CreateUnit("RenderUnit", {
            Name = name, RenderMeshId = meshUri,
            Position = Vector3.New(object.position.x, object.position.y + MODEL_Y_OFFSET, object.position.z),
            Scale = Vector3.New(scale, scale, scale),
        })
    end)
    if not unit then return nil end
    if self.stopped then
        destroy_unit(unit)
        return nil
    end
    disable_part_collision(unit)
    safe_call(function() unit.Parent = self.world end)
    safe_call(function() unit.Name = name end)
    safe_call(function() unit.Scale = Vector3.New(scale, scale, scale) end)
    local beaconUnit, beaconName, beaconUri = self:_create_beacon(object)
    if self.stopped then
        destroy_unit(unit)
        destroy_unit(beaconUnit)
        return nil
    end
    local model = {
        id = object.id, item = object.item, batch = object.batch, meshUri = meshUri,
        scale = scale, name = name, unit = unit,
        beaconUnit = beaconUnit, beaconName = beaconName, beaconUri = beaconUri,
        position = copy_position(object.position),
    }
    set_model_position(model, object.position)
    return model
end

function Methods:_sync_models(objects)
    local active = {}
    for _, object in pairs(objects or {}) do
        if type(object) == "table" and object.kind == "pickup"
            and (object.item == "chest" or object.item == "bottle")
            and non_empty(object.id) and whole(object.batch) and valid_position(object.position) then
            active[tostring(object.id)] = object
        end
    end
    local kept = {}
    for key, model in pairs(self.models) do
        local object = active[key]
        if not object or object.item ~= model.item or object.batch ~= model.batch then
            self:_destroy_model(key)
        else
            kept[key] = true
            local old = model.position
            if old.x ~= object.position.x or old.y ~= object.position.y or old.z ~= object.position.z then
                set_model_position(model, object.position)
            end
        end
    end
    for key, object in pairs(active) do
        if not kept[key] then
            local model = self:_create_model(object)
            if model then self.models[key] = model end
        end
    end
end

function Methods:_ship_position(runtimeInstance, snapshot)
    local shipUnit = self.shipPresentation and self.shipPresentation.get_bound_ship_unit
        and self.shipPresentation:get_bound_ship_unit() or nil
    local pivot = shipUnit and safe_call(function() return shipUnit:GetPivot() end)
    if pivot and valid_position(pivot.Position) then return copy_position(pivot.Position) end
    local snap = snapshot or self:_current_snapshot(runtimeInstance)
    if snap and valid_position(snap.shipPosition) then return copy_position(snap.shipPosition) end
    return nil
end

function Methods:_destroy_rain()
    if self.rainUnit then
        local pool = effect_pool.for_world(self.world)
        if pool then pool:release(self.rainUnit, self._lastSyncNow or 0) end
        self.rainUnit = nil
    end
    self.rainSerial = nil
    if self.rainOwner and self.vfxResolver then
        self.vfxResolver:release_owner(self.rainOwner)
    end
    self.rainOwner = nil
end

local function rain_host(shipPresentation)
    local shipUnit = shipPresentation and shipPresentation.get_bound_ship_unit
        and shipPresentation:get_bound_ship_unit() or nil
    if not shipUnit then return nil, nil end
    local host = safe_call(function()
        if shipUnit.Kind == "WorldUnit" or shipUnit.Kind == "RenderUnit" then return shipUnit end
        local isPart = shipUnit.IsA and shipUnit:IsA("BasePart")
        if isPart then return shipUnit end
        local child = shipUnit.FindFirstChildWhichIsA
            and (shipUnit:FindFirstChildWhichIsA("WorldUnit", true)
                or shipUnit:FindFirstChildWhichIsA("RenderUnit", true))
        if child then return child end
        if isPart == nil and shipUnit.Kind ~= "ModelUnit" then return shipUnit end
        return nil
    end)
    local pivot = safe_call(function() return shipUnit:GetPivot() end)
    if not host or not pivot then return nil, nil end
    return host, pivot.Position.y - host.Position.y
end

function Methods:_sync_rain(runtimeInstance, snapshot, now)
    local desc = reward_view.describe(self.view, now)
    local rain = self.view.rain
    local remaining = desc.rainRemaining
    if self.stopped or desc.dead or rain == nil or remaining <= 0.05 then
        if self.rainUnit then self:_destroy_rain() else self.rainSerial = nil end
        return
    end
    local position = self:_ship_position(runtimeInstance, snapshot)
    if not position then return end
    local host, dy = rain_host(self.shipPresentation)
    if not host then return end
    local pool = effect_pool.for_world(self.world)
    self._lastSyncNow = now
    if pool.now ~= now or pool.beganAt ~= now then
        pool.beganAt = now
        pool:begin_frame(now, false)
    end
    local appearance = self.shipPresentation and self.shipPresentation.get_visible_appearance
        and self.shipPresentation:get_visible_appearance() or nil
    local snapshotId = snapshot and (snapshot.voyageId or (snapshot.combat and snapshot.combat.voyageId)) or "self"
    local event = {
        group = "rain",
        isLooping = true,
        isSelf = true,
        voyageId = snapshotId,
        position = { x = position.x, y = position.y, z = position.z },
        hullKey = appearance and appearance.key or "ship_lv1",
        scaleMultiplier = appearance and appearance.scaleMultiplier or 1,
        pivotYOffset = dy or 0,
        duration = math.min(2, remaining),
        id = "rain|" .. tostring(rain.serial),
    }
    if self.rainUnit and self.rainSerial == rain.serial then
        local updated = self.vfxResolver:refresh_owner(snapshotId, {
            appearance = appearance,
            hullKey = event.hullKey,
            hullTier = 1,
            scaleMultiplier = event.scaleMultiplier,
            pivotYOffset = dy or 0,
            selfVoyageId = snapshotId,
        })
        if updated.rain and pool:refresh(self.rainUnit, updated.rain) then return end
    end
    self:_destroy_rain()
    local spec = self.vfxResolver:resolve(event, {
        now = now,
        selfVoyageId = snapshotId,
        observerPosition = position,
    })
    if not spec then return end
    local effect = pool:acquire(spec, host)
    if not effect then return end
    self.rainUnit, self.rainSerial, self.rainHost = effect, rain.serial, host
    self.rainOwner = tostring(snapshotId)
end

function Methods:on_snapshot(runtimeInstance, snapshot)
    self.runtimeInstance = runtimeInstance
    if type(snapshot) ~= "table" or self.stopped then return end
    self.lastSnapshot = snapshot
    self:_check_scope(runtimeInstance, snapshot)
    self:_resume_for_character(runtimeInstance)
    local now = self:_now(runtimeInstance)
    local result = reward_view.apply_snapshot(self.view, snapshot, now)
    if result.entryChanged or result.voyageChanged then self:_clear_transient() end
    if result.dead then
        self:_clear_transient()
    else
        local area = runtimeInstance and runtimeInstance.syncState and runtimeInstance.syncState.area
        if area and type(area.objects) == "table" then self:_sync_models(area.objects) end
        self:_enqueue_events(result.events, now)
    end
    self:_sync_rain(runtimeInstance, snapshot, now)
    if not self.uiBuilt then self:_ensure_ui() end
    self:_render_ui(runtimeInstance, now)
end

function Methods:on_area_changed(runtimeInstance, objects)
    self.runtimeInstance = runtimeInstance
    if self.stopped then return end
    self:_check_scope(runtimeInstance, self:_current_snapshot(runtimeInstance))
    self:_resume_for_character(runtimeInstance)
    if self.pausedForCharacter or self.view.dead then return end
    self:_sync_models(objects or {})
end

function Methods:on_pickup_claim(runtimeInstance, claim)
    self.runtimeInstance = runtimeInstance
    if self.stopped then return nil, "stopped" end
    self:_check_scope(runtimeInstance, self:_current_snapshot(runtimeInstance))
    self:_resume_for_character(runtimeInstance)
    local now = self:_now(runtimeInstance)
    local snapshot = self:_current_snapshot(runtimeInstance)
    local entryId = type(snapshot) == "table" and snapshot.entryId or nil
    local event, reason = reward_view.apply_claim(
        self.view, claim, self_voyage_id(snapshot), entryId, now
    )
    if not event then return nil, reason end
    if self.view.dead or self.pausedForCharacter then
        return nil, "suppressed"
    end
    self:_enqueue_events({ event }, now)
    if not self.uiBuilt then self:_ensure_ui() end
    self:_render_ui(runtimeInstance, now)
    return event
end

function Methods:on_character_removing(runtimeInstance)
    self.runtimeInstance = runtimeInstance
    self.pausedForCharacter = true
    self:_clear_transient()
    if self.uiBuilt then self:_render_ui(runtimeInstance, self:_now(runtimeInstance)) end
end

function Methods:tick(runtimeInstance)
    runtimeInstance = runtimeInstance or self.runtimeInstance
    self.runtimeInstance = runtimeInstance
    if self.stopped then return end
    local snapshot = self:_current_snapshot(runtimeInstance)
    self:_check_scope(runtimeInstance, snapshot)
    self:_resume_for_character(runtimeInstance)
    local now = self:_now(runtimeInstance)
    self:_pump_notice(now)
    self:_sync_rain(runtimeInstance, snapshot, now)
    if not self.uiBuilt then self:_ensure_ui() end
    self:_render_ui(runtimeInstance, now)
end

function Methods:get_models()
    local list = {}
    for _, model in pairs(self.models) do
        list[#list + 1] = {
            id = model.id, item = model.item, batch = model.batch, meshUri = model.meshUri,
            scale = model.scale, unitName = model.name,
            beaconUnitName = model.beaconUnit and model.beaconName or nil,
            beaconUri = model.beaconUnit and model.beaconUri or nil,
            position = copy_position(model.position),
        }
    end
    table.sort(list, function(a, b) return a.id < b.id end)
    return list
end

function Methods:get_notice()
    if self.stopped or self.pausedForCharacter or self.view.dead then
        return nil
    end
    local now = self:_now(self.runtimeInstance)
    self:_pump_notice(now)
    local notice = self.currentNotice
    if not notice then return nil end
    return {
        text = notice.text,
        kind = notice.kind,
        remaining = math.max(0, notice.expiresAt - now),
    }
end

function Methods:stop()
    if self.stopped then return end
    self.stopped = true
    self:_clear_transient()
    self:destroy_ui()
    self.runtimeInstance, self.lastSnapshot = nil, nil
    self.lastScopeKey, self.pausedForCharacter, self.lastServerNow = nil, false, nil
end

function reward_presenter.compose_runtime_hooks(presenter, baseHooks)
    local base = type(baseHooks) == "table" and baseHooks or {}
    local composed = shallow_hooks(base)
    composed.onSnapshotApplied = function(runtimeInstance, snapshot)
        safe_call(base.onSnapshotApplied, runtimeInstance, snapshot)
        presenter:on_snapshot(runtimeInstance, snapshot)
    end
    composed.onAreaChanged = function(runtimeInstance, objects, hit, first, last)
        safe_call(base.onAreaChanged, runtimeInstance, objects, hit, first, last)
        if last ~= false then presenter:on_area_changed(runtimeInstance, objects) end
    end
    composed.onPickupClaim = function(runtimeInstance, claim)
        safe_call(base.onPickupClaim, runtimeInstance, claim)
        presenter:on_pickup_claim(runtimeInstance, claim)
    end
    composed.onHeartbeat = function(runtimeInstance, deltaTime, elapsedSeconds)
        safe_call(base.onHeartbeat, runtimeInstance, deltaTime, elapsedSeconds)
        presenter:tick(runtimeInstance)
    end
    composed.onCharacterRemoving = function(runtimeInstance)
        safe_call(base.onCharacterRemoving, runtimeInstance)
        presenter:on_character_removing(runtimeInstance)
    end
    composed.onStop = function(runtimeInstance)
        presenter:stop()
        safe_call(base.onStop, runtimeInstance)
    end
    return composed
end

return reward_presenter
