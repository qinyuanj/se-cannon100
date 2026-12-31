local ship_presentation = require("client.host.ship_presentation")
local combat_protocol = require("common.protocol.combat_protocol")
local ship_stats = require("common.domain.ship_stats")
local official_catalog = require("common.assets.official_catalog")
local migrated_manifest = require("common.assets.migrated_manifest")
local salvo_replay = require("client.rules.salvo_replay")
local vfx_spec_resolver = require("client.rules.vfx_spec_resolver")
local effect_pool = require("client.host.effect_pool")
local ship_appearance_resolver = require("client.rules.ship_appearance_resolver")
local banner_view = require("client.rules.broadcast_banner_view")
local widgets = require("client.host.hud_widgets")

local combat_vfx = {}

local HP_BAR_IMAGE = "official://image/30007"
local HP_BG_IMAGE = "official://image/30008"
local SCENE_NODE_WIDTH = 128
local SCENE_NODE_HEIGHT = 54
local HP_BAR_BASE_OFFSET_Y = 3.1
local OVERHEAD_BASE_OFFSET_Y = 4.5

local function visual_scale(visual)
    return visual and visual.scaleMultiplier or migrated_manifest.SHIP_VISUAL_SCALE
end

local function bar_offset_y(visual)
    return HP_BAR_BASE_OFFSET_Y * visual_scale(visual)
end

local function overhead_offset_y(visual)
    return OVERHEAD_BASE_OFFSET_Y * visual_scale(visual)
end

local OVERHEAD_WIDTH, OVERHEAD_HEIGHT = 780, 64
local MAX_HP_DISTANCE = 105
local WAKE_MIN_SPEED_METERS_PER_SECOND = 0.9
-- #93 两次 30 Hz 位姿复制之间可到达多个心跳和区域包，给尾迹保留两个仿真步。
local WAKE_HOLD_SECONDS = 2 / 30
local FLOAT_DURATION = 1.1
local FLOAT_WIDTH, FLOAT_HEIGHT = 80, 32
local INDIVIDUAL_FLOAT_LIMIT = 20
local FLOAT_MERGE_SECONDS = FLOAT_DURATION / 2
-- #93 百舰交火曾同时显示 32 条飘字。按首次显示计时，长帧也不延后清场。
local MAX_IDLE_FLOATS = 32
local FLOAT_RETENTION_SECONDS = 3
-- #62 百艘满阶舰一轮齐射的闲置上限，仅约束已离场的实例。
local IDLE_LIMIT = { cannon = 1800, torpedo = 200 }
-- #93 八船样板首轮仅两艘满阶舰在视野内，同帧冷建 40 弹就可能错过整次按键。
local MIN_WARMUP_PROJECTILES = 40
local PROJECTILE_IDLE_SECONDS = 10
local SHIP_IDLE_SECONDS = 30
-- #97 百舰密集交火可同时有超过半数七阶舰阵亡待复活，复用池上限对齐满员容量，避免复活同步重加载 242 子件预设卡顿。
local MAX_IDLE_SHIP_MODELS = 100
local STOP_DESTROY_RETRIES = 2
local STAGING_Y_METERS = -500
local WARM_ORDER = {
    { "muzzle_cannon", "vfx_muzzle_flash", false, 0.35 },
    { "hit_explosion", "vfx_hit_explosion", false, 0.75 },
    { "surface_hit", "vfx_water_splash", false, 0.65 },
    { "shield_ripple", "vfx_shield_ripple", false, 0.50 },
    { "ship_sink", "vfx_water_splash", false, 1.35 },
    { "shield_aura", "vfx_shield", true, nil },
    { "ship_wake", "vfx_ship_wake", true, nil },
    { "torpedo_trail", "vfx_torpedo_trail", true, nil },
}

local PROJECTILE_ASSET_KEY = {
    cannon = "projectile_normal",
    torpedo = "projectile_torpedo",
}

local FALLBACK_MESH = {
    cannon = "official://mesh/90001",
    torpedo = "official://mesh/400799",
}

local function vector3(point, fallbackY)
    return Vector3.New(point.x or 0, point.y or fallbackY or 0, point.z or 0)
end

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

local function destroy_unit(unit)
    if not unit then return true end
    return pcall(function() unit:Destroy() end)
end

local function release_root(instance, root)
    if not root then return end
    if destroy_unit(root) then
        instance.pendingDestroy[root] = nil
        return true
    else
        -- 已出战场的实例仍可能挂在世界中。销毁成功前由后续心跳继续接管。
        instance.pendingDestroy[root] = true
    end
end

local function destroy_scene_node(instance, node)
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
    release_root(instance, node)
end

local function detach_ship(instance, visual)
    if visual.ancestry then
        visual.ancestry:Disconnect()
        visual.ancestry = nil
    end
    if visual.handle then
        local pool = instance.idleShips
        local ok, root = pcall(visual.adapter.detach, visual.handle, visual.hull, instance.staging)
        if not ok then
            release_root(instance, visual.handle.rootUnit)
        elseif root and #pool >= MAX_IDLE_SHIP_MODELS then
            release_root(instance, root)
        elseif root then
            pool[#pool + 1] = {
                root = root, uri = visual.modelUri, scale = visual.modelScale,
                expiresAt = instance.currentNow + SHIP_IDLE_SECONDS,
            }
        end
    end
    visual.handle, visual.adapter, visual.hull, visual.appearanceKey = nil, nil, nil, nil
    visual.scaleMultiplier, visual.salvoAppearance = nil, nil
end

local function attach_remote_ship(instance, adapter, plan, hull, voyageId)
    local pool = instance.idleShips
    -- #93 七阶预设有 242 个子件。只复用同资源、同缩放的模型，出船和旧船可见性每次重新绑定。
    for i, item in ipairs(pool) do
        if item.uri == plan.presetUri and item.scale == plan.scale then
            table.remove(pool, i)
            local handle = safe_call(adapter.attach, hull, { voyageId = voyageId, preparedRoot = item.root })
            if handle then return handle end
            release_root(instance, item.root)
            break
        end
    end
    return adapter.attach(hull, { voyageId = voyageId })
end

local function set_salvo_appearance(instance, visual, source)
    local previous = visual.salvoAppearance
    if previous and previous.skin == source.skin and previous.forceSimplified == source.forceSimplified then
        return
    end
    visual.salvoAppearance = source
    instance.replay:refresh_ship_appearance(visual.voyageId, source)
end

local function apply_effective_appearance(instance, visual, effective, skin)
    visual.scaleMultiplier = effective.scaleMultiplier or 1
    set_salvo_appearance(instance, visual, {
        skin = skin,
        forceSimplified = effective.adapterKind ~= ship_appearance_resolver.ADAPTER_KINDS.PRESET,
    })
end

local function follow_remote_ship(instance, visual, hull, pivot, object)
    local baseKey = "ship_lv" .. tostring(object.hullTier or 1)
    local key = object.skin or baseKey
    if visual.hull ~= hull or visual.appearanceKey ~= key or visual.tenKillScaled ~= object.tenKillScaled then
        detach_ship(instance, visual)
        local adapter, plan = ship_presentation.create_manifest_appearance_adapter({
            shipKey = key, fallbackShipKey = baseKey, tenKillScaled = object.tenKillScaled,
        })
        local handle = attach_remote_ship(instance, adapter, plan, hull, visual.voyageId)
        if not handle and plan.adapterKind == ship_appearance_resolver.ADAPTER_KINDS.PRESET then
            adapter, plan = ship_presentation.create_manifest_appearance_adapter({
                shipKey = key, fallbackShipKey = baseKey, tenKillScaled = object.tenKillScaled,
                forceSimplified = true, simplifiedReason = "preset_attach_failed",
            })
            handle = attach_remote_ship(instance, adapter, plan, hull, visual.voyageId)
        end
        visual.hull, visual.adapter, visual.appearanceKey = hull, adapter, key
        visual.tenKillScaled = object.tenKillScaled
        visual.modelUri, visual.modelScale = plan.presetUri, plan.scale
        visual.handle = handle
        visual.scaleMultiplier = plan.scaleMultiplier or 1
        set_salvo_appearance(instance, visual, {
            skin = object.skin,
            forceSimplified = plan.adapterKind ~= ship_appearance_resolver.ADAPTER_KINDS.PRESET,
        })
        if visual.handle and visual.handle.rootUnit and hull.AncestryChanged then
            visual.ancestry = hull.AncestryChanged:Connect(function(child, parent)
                if child == hull and not parent and visual.hull == hull then
                    detach_ship(instance, visual)
                end
            end)
        end
    elseif visual.handle and visual.adapter.follow then
        visual.adapter.follow(visual.handle, pivot)
    end
end

local function own_effective_appearance(shipPresentation, combat)
    if shipPresentation and type(shipPresentation.get_visible_appearance) == "function" then
        local presented = shipPresentation:get_visible_appearance()
        if presented then
            return presented
        end
    end
    local baseKey = "ship_lv" .. tostring(combat.hullTier or 1)
    return ship_appearance_resolver.resolve({
        shipKey = combat.skin or baseKey,
        fallbackShipKey = baseKey,
        tenKillScaled = migrated_manifest.ten_kill_scaled(combat.streak),
    })
end

local function pivot_projectile(root, position, direction, up)
    local p = vector3(position)
    local ok, cf = pcall(CFrame.LookAlong, p, direction, up)
    root:PivotTo(ok and cf or CFrame.New(p))
end

local function disable_collision_tree(root)
    if not root then
        return
    end
    local list = { root }
    local descendants = safe_call(function()
        return root:GetDescendants()
    end)
    for _, child in ipairs(descendants or {}) do
        list[#list + 1] = child
    end
    for _, unit in ipairs(list) do
        safe_call(function()
            if unit.IsA and unit:IsA("WorldUnit") then
                unit.CanCollide = false
                unit.CanQuery = false
                unit.CanTouch = false
                unit.PhysicsActive = false
            end
        end)
    end
end

local function create_eui(world, kind, props)
    return safe_call(function()
        return world:CreateUnit(kind, props)
    end)
end

local function park_projectile(root, staging)
    if root.Parent ~= staging.parent then return false end
    root.Name = "闲置弹体"
    root:PivotTo(staging.pivot)
    return true
end

local function take_idle(pool)
    local item = pool[pool.head]
    if item then
        pool[pool.head] = nil
        pool.head = pool.head + 1
    end
    return item
end

local function keep_idle(pool, item, expiresAt)
    item.expiresAt = expiresAt
    pool.tail = pool.tail + 1
    pool[pool.tail] = item
end

function combat_vfx.new(deps)
    local up = Vector3.New(0, 1, 0)
    local world = assert(deps.world, "world required")
    local idleFloats = {}
    local idle = { cannon = { head = 1, tail = 0 }, torpedo = { head = 1, tail = 0 } }
    local instance = {
        world = world,
        sceneGui = deps.sceneGui or safe_call(function()
            return game:GetService("SceneGui")
        end),
        assetService = deps.assetService or safe_call(function()
            return game:GetService("AssetService")
        end),
        soundService = deps.soundService or safe_call(function()
            return game:GetService("SoundService")
        end),
        replay = salvo_replay.new(),
        projectiles = {},
        shipVisuals = {},
        idleShips = {},
        pendingDestroy = {},
        staging = { parent = deps.world, pivot = CFrame.New(0, STAGING_Y_METERS, 0) },
        shipIndex = nil,
        effectPool = deps.effectPool or effect_pool.for_world(world),
        vfxResolver = vfx_spec_resolver.new(),
        effectNodes = {},
        floats = {},
        pendingDamage = {},
        pendingTargets = {},
        templates = {},
        lastHp = {},
        shieldUntilById = {},
        lastSoundAt = {},
        serial = 0,
        destroyed = false,
        stats = {
            spawnedProjectiles = 0,
            createdProjectileRoots = 0,
            reusedProjectileRoots = 0,
            updatedProjectiles = 0,
            removedProjectiles = 0,
            muzzleFlashes = 0,
            impacts = 0,
            waterSplashes = 0,
            shieldRipples = 0,
            damageTexts = 0,
            sinkSounds = 0,
            duplicateHitsIgnored = 0,
        },
    }

    local function uri_for(key)
        local entry = official_catalog.get_entry(key)
        return entry and (entry.assetUri or entry.temporaryFallbackUri) or nil
    end

    local function next_name(prefix)
        instance.serial = instance.serial + 1
        return prefix .. "_" .. tostring(instance.serial)
    end

    local function play_sound(key, volume)
        local now = instance.currentNow or 0
        local minGap = key == "sfx_cannon_hit" and 0.05 or 0.08
        if instance.lastSoundAt[key] and now - instance.lastSoundAt[key] < minGap then
            return
        end
        local uri = uri_for(key)
        if not uri or not instance.soundService then
            return
        end
        instance.lastSoundAt[key] = now
        safe_call(function()
            instance.soundService:PlayLocalSound(uri, volume or 50, 1)
        end)
    end

    local function pool_host(unit)
        if not unit then return nil end
        if unit.Kind == "WorldUnit" or unit.Kind == "RenderUnit" then return unit end
        local isPart = safe_call(function() return unit:IsA("BasePart") end)
        if isPart then return unit end
        local child = safe_call(function() return unit:FindFirstChildWhichIsA("WorldUnit", true) end)
            or safe_call(function() return unit:FindFirstChildWhichIsA("RenderUnit", true) end)
        if child then return child end
        if isPart == nil and unit.Kind ~= "ModelUnit" then return unit end
        return nil
    end

    local function begin_effect_frame(now, inCombat)
        if instance.effectPool.now ~= now or instance.effectPool.beganAt ~= now then
            instance.effectPool.beganAt = now
            instance.effectPool:begin_frame(now, inCombat == true)
        end
    end

    local function acquire_effect(event, host)
        instance.currentNow = instance.currentNow or 0
        begin_effect_frame(instance.currentNow, next(instance.projectiles) ~= nil or event.inCombat == true)
        event.now = instance.currentNow
        local ctx = {
            selfVoyageId = instance.selfVoyageId,
            observerPosition = instance.observerPosition or instance.currentPosition,
            now = instance.currentNow,
        }
        local spec, reason = instance.vfxResolver:resolve(event, ctx)
        if not spec then return nil, reason end
        local node, status = instance.effectPool:acquire(spec, host)
        if node then instance.effectNodes[node] = true end
        return node, reason, spec, status
    end

    local function release_effect(node, now)
        if not node then return end
        instance.effectPool:release(node, now or instance.currentNow or 0)
    end

    local function make_bar_nodes(node, width, accent)
        local bg = create_eui(instance.world, "EUIImage", {
            Name = "img_血条底",
            Image = HP_BG_IMAGE,
            Size = Vector2.New(width, 10),
            Anchor = Vector2.New(0.5, 0.5),
            Position = Vector2.New(width / 2 + 6, 10),
            Color = Color.New(30, 36, 46, 220),
            TouchEnabled = false,
        })
        local fill = create_eui(instance.world, "EUILoadingBar", {
            Name = "bar_生命",
            Image = HP_BAR_IMAGE,
            Percent = 100,
            Size = Vector2.New(width - 4, 6),
            Anchor = Vector2.New(0.5, 0.5),
            Position = Vector2.New(width / 2 + 6, 10),
            Color = accent or Color.New(90, 220, 120, 255),
            TouchEnabled = false,
        })
        local label = create_eui(instance.world, "EUITextLabel", {
            Name = "label_生命",
            FontSize = 19,
            TextColor = Color.New(255, 255, 255, 255),
            OutlineEnabled = true, OutlineWidth = 2, OutlineColor = Color.New(8, 16, 28, 230),
            Anchor = Vector2.New(0.5, 0.5),
            Position = Vector2.New(width / 2 + 6, 27),
            Size = Vector2.New(width, 24),
            TouchEnabled = false,
        })
        local shield = create_eui(instance.world, "EUITextLabel", {
            Name = "label_护盾",
            Text = "护盾",
            FontSize = 12,
            TextColor = Color.New(110, 210, 255, 255),
            Anchor = Vector2.New(0.5, 0),
            Position = Vector2.New(width / 2 + 6, 39),
            Size = Vector2.New(width, 14),
            Visible = false,
            TouchEnabled = false,
        })
        if bg then bg.Parent = node end
        if fill then fill.Parent = node end
        if label then label.Parent = node end
        if shield then shield.Parent = node end
        return fill, shield, label
    end

    local function create_scene_node(position, name, width, height)
        local node
        if instance.sceneGui then
            node = safe_call(function()
                return instance.sceneGui:CreateSceneNodeAtPosition(vector3(position), { Name = name })
            end)
            if not node and instance.sceneGui.EuiManager then
                node = safe_call(function()
                    return instance.sceneGui.EuiManager:CreateSceneNodeAtPosition(vector3(position), { Name = name })
                end)
            end
        end
        if not node then
            return nil
        end
        safe_call(function()
            node.Size = Vector2.New(width or SCENE_NODE_WIDTH, height or SCENE_NODE_HEIGHT)
            node.AutoScaleEnabled = false
            node.MaxVisibleDistance = MAX_HP_DISTANCE
            node.TouchEnabled = false
            node.SwallowTouchEnabled = false
        end)
        return node
    end

    local function ensure_ship_bar(visual)
        if visual.barNode then
            return true
        end
        local node = create_scene_node(visual.lastPos or { x = 0, y = 2, z = 0 }, "hud_舰船血条", SCENE_NODE_WIDTH, SCENE_NODE_HEIGHT)
        if not node then
            return false
        end
        local fill, shieldLabel, hpLabel = make_bar_nodes(
            node, 116, Color.New(95, 210, 125, 255)
        )
        if not fill or not shieldLabel or not hpLabel then
            destroy_scene_node(instance, node)
            return false
        end
        visual.barNode = node
        visual.hpBar = fill
        visual.shieldLabel = shieldLabel
        visual.hpLabel = hpLabel
        return true
    end

    local function remove_ship_bar(visual)
        if visual.barNode then
            destroy_scene_node(instance, visual.barNode)
        end
        visual.barNode = nil
        visual.hpBar = nil
        visual.hpLabel = nil
        visual.shieldLabel = nil
        visual.barPosition = nil
        visual.barHp = nil
        visual.barMaxHp = nil
        visual.barShieldVisible = nil
        visual.barShieldSeconds = nil
    end

    local function remove_overhead(visual)
        if visual.overhead then
            destroy_scene_node(instance, visual.overhead.root)
            visual.overhead = nil
        end
    end

    local function create_overhead(visual, position)
        local id = visual.voyageId
        local root = create_scene_node(position, "panel_overhead_" .. id, OVERHEAD_WIDTH, OVERHEAD_HEIGHT)
        if not root then return end
        local function line(prefix, y)
            return create_eui(instance.world, "EUITextLabel", {
                Parent = root, Name = prefix .. id, Text = "", TouchEnabled = false,
                Position = Vector2.New(OVERHEAD_WIDTH / 2, y), Size = Vector2.New(OVERHEAD_WIDTH, 30),
                TextHorizontalAlignment = Enums.EUITextHorizontalAlignment.Center,
                OutlineEnabled = true, OutlineColor = Color.New(8, 16, 28, 255), OutlineWidth = 2,
            })
        end
        local name, titles = line("label_name_", 15), line("label_titles_", 47)
        if not name or not titles then
            destroy_scene_node(instance, root)
            return
        end
        return { root = root, name = name, titles = titles }
    end

    local function update_overhead(visual, position, state)
        if not state or not state.alive then
            remove_overhead(visual)
            return
        end
        local tag = visual.overhead or create_overhead(visual, position)
        if not tag then return end
        visual.overhead = tag
        if tag.state ~= state then
            local model = banner_view.build_ship_overhead(state)
            local style = model.titleStyle
            local labels = {}
            for i, title in ipairs(model.titles) do labels[i] = title.label end
            tag.name.Text = string.format("%s  ·  %d 连杀", model.displayName, model.streak)
            tag.name.FontSize = model.nameFontSize
            tag.name.TextColor = widgets.color(model.nameColor)
            tag.titles.Text = table.concat(labels, "  ")
            tag.titles.FontSize = style.fontSize
            tag.titles.TextColor = widgets.color(style.textColor)
            tag.titles.OutlineColor = widgets.color(style.strokeColor)
            tag.titles.OutlineWidth = style.strokeWidth
            tag.titles.Visible = #labels > 0
            tag.state, tag.scale = state, model.axisScale
        end
        local y = position.y + overhead_offset_y(visual)
        if tag.x ~= position.x or tag.y ~= y or tag.z ~= position.z then
            tag.root.Position = Vector3.New(position.x, y, position.z)
            tag.x, tag.y, tag.z = position.x, y, position.z
        end
    end

    local function ship_base_event(visual, speed)
        local appearance = {
            key = visual.vfxHullKey or visual.appearanceKey or ("ship_lv" .. tostring(visual.hullTier or 1)),
            scaleMultiplier = visual.scaleMultiplier or 1,
            hullTier = visual.hullTier or 1,
        }
        return {
            voyageId = visual.voyageId,
            isSelf = visual.isSelf == true,
            position = visual.lastPos or { x = 0, y = 0, z = 0 },
            hullKey = appearance.key,
            hullTier = appearance.hullTier,
            scaleMultiplier = appearance.scaleMultiplier,
            appearance = appearance,
            pivotYOffset = visual.pivotYOffset or 0,
            speed = speed,
            inCombat = true,
        }
    end

    local function refresh_status_nodes(visual)
        for _, item in pairs(visual.statusFx or {}) do
            local entry = instance.effectPool.entries[item.node]
            if entry then
                instance.effectPool:refresh(item.node, entry.spec)
                item.spec = entry.spec
            end
        end
    end

    local function reconcile_status_nodes()
        for _, visual in pairs(instance.shipVisuals) do
            for kind, item in pairs(visual.statusFx or {}) do
                if not instance.vfxResolver:has_status(visual.voyageId, kind) then
                    release_effect(item.node)
                    visual.statusFx[kind] = nil
                end
            end
        end
    end

    local function sync_status_fx(visual, host, baseEvent)
        local status = visual.status or {}
        visual.statusFx = visual.statusFx or {}
        local desired = {
            ignite = status.igniteStacks,
            chain = status.chainStacks,
            repair = status.repairUntil,
        }
        for _, kind in ipairs({ "ignite", "chain", "repair" }) do
            local item = visual.statusFx[kind]
            if item and not instance.vfxResolver:has_status(visual.voyageId, kind) then
                release_effect(item.node)
                visual.statusFx[kind] = nil
                item = nil
            end
            if item and not instance.effectPool.entries[item.node] then
                instance.vfxResolver:release_status(visual.voyageId, kind)
                visual.statusFx[kind] = nil
                item = nil
            end
            local active = desired[kind] ~= nil
            if active and not item then
                local event = {}
                for key, value in pairs(baseEvent) do event[key] = value end
                event.group = "status_loop"
                event.statusKind = kind
                event.isLooping = true
                event.id = "status_loop|" .. tostring(visual.voyageId) .. "|" .. kind
                event.stacks = kind == "ignite" and desired.ignite
                    or (kind == "chain" and desired.chain or 1)
                local node, _, spec = acquire_effect(event, host)
                if node and spec then
                    visual.statusFx[kind] = { node = node, spec = spec }
                end
                reconcile_status_nodes()
            elseif not active and item then
                instance.vfxResolver:release_status(visual.voyageId, kind)
                release_effect(item.node)
                visual.statusFx[kind] = nil
            elseif active and item and kind ~= "repair" then
                local wanted = desired[kind]
                if item.spec and item.spec.stacks ~= wanted then
                    item.spec.stacks = wanted
                    if host then
                        instance.vfxResolver:refresh_owner(visual.voyageId, {
                            appearance = {
                                key = visual.vfxHullKey or visual.appearanceKey or ("ship_lv" .. tostring(visual.hullTier or 1)),
                                scaleMultiplier = visual.scaleMultiplier or 1,
                                hullTier = visual.hullTier or 1,
                            },
                            hullKey = visual.vfxHullKey,
                            hullTier = visual.hullTier,
                            scaleMultiplier = visual.scaleMultiplier,
                            pivotYOffset = visual.pivotYOffset,
                            selfVoyageId = instance.selfVoyageId,
                        })
                        refresh_status_nodes(visual)
                    end
                end
            end
        end
    end

    local function ensure_ship_fx(visual, shieldActive, wakeActive, speed)
        local host = visual.vfxHost or pool_host(visual.hull)
        visual.vfxHost = host
        local baseEvent = ship_base_event(visual, speed)
        if visual.shieldFx and not instance.effectPool.entries[visual.shieldFx] then
            instance.vfxResolver:release_owner_group(visual.voyageId, "shield_aura")
            visual.shieldFx = nil
        end
        if visual.wakeFx and not instance.effectPool.entries[visual.wakeFx] then
            instance.vfxResolver:release_owner_group(visual.voyageId, "ship_wake")
            visual.wakeFx = nil
        end
        if shieldActive and not visual.shieldFx then
            local event = {}
            for key, value in pairs(baseEvent) do event[key] = value end
            event.group = "shield_aura"
            event.isLooping = true
            event.id = "shield_aura|" .. tostring(visual.voyageId)
            visual.shieldFx = acquire_effect(event, host)
        elseif not shieldActive and visual.shieldFx then
            instance.vfxResolver:release_owner_group(visual.voyageId, "shield_aura")
            release_effect(visual.shieldFx)
            visual.shieldFx = nil
        end
        if wakeActive and not visual.wakeFx then
            local event = {}
            for key, value in pairs(baseEvent) do event[key] = value end
            event.group = "ship_wake"
            event.isLooping = true
            event.id = "ship_wake|" .. tostring(visual.voyageId)
            visual.wakeFx = acquire_effect(event, host)
        elseif not wakeActive and visual.wakeFx then
            instance.vfxResolver:release_owner_group(visual.voyageId, "ship_wake")
            release_effect(visual.wakeFx)
            visual.wakeFx = nil
        end
        sync_status_fx(visual, host, baseEvent)
    end

    local function remove_ship_visual(key)
        local visual = instance.shipVisuals[key]
        if not visual then
            return
        end
        detach_ship(instance, visual)
        remove_ship_bar(visual)
        remove_overhead(visual)
        if visual.vfxHost then
            instance.effectPool:release_by_host(visual.vfxHost)
        end
        if visual.hull then
            local host = pool_host(visual.hull)
            if host then instance.effectPool:release_by_host(host) end
        end
        release_effect(visual.shieldFx)
        release_effect(visual.wakeFx)
        for _, item in pairs(visual.statusFx or {}) do
            release_effect(item.node)
        end
        instance.vfxResolver:release_owner(key)
        visual.shieldFx, visual.wakeFx, visual.statusFx = nil, nil, {}
        instance.shipVisuals[key] = nil
        instance.shieldUntilById[key] = nil
        if not instance.pendingTargets[key] then instance.lastHp[key] = nil end
    end

    local function template_for(weapon)
        local cacheKey = weapon == "torpedo" and "torpedo" or "cannon"
        if instance.templates[cacheKey] ~= nil then
            return instance.templates[cacheKey] or nil
        end
        local assetKey = PROJECTILE_ASSET_KEY[weapon] or PROJECTILE_ASSET_KEY.cannon
        local entry = migrated_manifest.get_entry(assetKey)
        local template = nil
        if entry and instance.assetService then
            local roots = safe_call(function()
                return instance.assetService:LoadUnitAssetByData(entry.prefabUri, { Position = Vector3.New(0, STAGING_Y_METERS, 0) })
            end)
            template = roots and roots[1] or nil
        end
        if template then
            disable_collision_tree(template)
            safe_call(function()
                template.Name = "tpl_炮弹"
                template.Parent = nil
            end)
            instance.templates[cacheKey] = template
            return template
        end
        instance.templates[cacheKey] = false
        return nil
    end

    local function new_projectile_root(weapon, position)
        local template = template_for(weapon)
        local root
        if template then
            root = safe_call(function()
                return template:Clone()
            end)
            if root then
                -- 预设根的枢轴默认为原点，单个网格仍带有加载坐标与制作朝向。
                local mesh = root:FindFirstChildWhichIsA("WorldUnit", true)
                if mesh then
                    local center = mesh:GetPivot().Position
                    root.WorldPivot = CFrame.New(center.x, center.y, center.z)
                else
                    release_root(instance, root)
                    root = nil
                end
            end
        end
        if not root then
            root = create_eui(instance.world, "RenderUnit", {
                Name = next_name("projectile"),
                RenderMeshId = FALLBACK_MESH[weapon] or FALLBACK_MESH.cannon,
                Position = vector3(position),
            })
        end
        disable_collision_tree(root)
        return root
    end

    local function activate(root, action, direction)
        root.Name = "弹体_" .. action.salvo.weapon .. "_" .. action.index
        if root.Parent ~= instance.world then root.Parent = instance.world end
        pivot_projectile(root, action.position, direction, up)
        return true
    end

    local function create_projectile(action, direction)
        local salvo = action.salvo
        local key = action.salvoId .. ":" .. tostring(action.index)
        if instance.projectiles[key] then return end

        local item = take_idle(idle[salvo.weapon])
        if item and not safe_call(activate, item.root, action, direction) then
            release_root(instance, item.root)
            item = nil
        end
        if not item then
            local root = new_projectile_root(salvo.weapon, action.position)
            if not root then return end
            if not safe_call(activate, root, action, direction) then
                release_root(instance, root)
                return
            end
            item = { root = root }
            instance.stats.createdProjectileRoots = instance.stats.createdProjectileRoots + 1
        else
            instance.stats.reusedProjectileRoots = instance.stats.reusedProjectileRoots + 1
        end
        item.salvo, item.index = salvo, action.index
        item.offset, item.position = action.offset, action.position
        item.expiresAt = nil
        item.movedAt = action.now
        if salvo.weapon == "torpedo" then
            local host = pool_host(item.root)
            item.trail = acquire_effect({
                group = "torpedo_trail",
                isLooping = true,
                ownerKey = key,
                hostKey = key,
                isSelf = tostring(salvo.voyageId) == tostring(instance.selfVoyageId),
                position = action.position,
                anchorMode = "projectile_local",
                id = "torpedo_trail|" .. key,
            }, host)
        end
        instance.projectiles[key] = item
        instance.stats.spawnedProjectiles = instance.stats.spawnedProjectiles + 1
    end

    local function remove_projectile(salvoId, index, clearing)
        local key = tostring(salvoId) .. ":" .. tostring(index)
        local item = instance.projectiles[key]
        if not item then
            return false
        end
        release_effect(item.trail)
        local weapon = item.salvo.weapon
        local pool = idle[weapon]
        if not clearing and pool.tail - pool.head + 1 < IDLE_LIMIT[weapon]
            and safe_call(park_projectile, item.root, instance.staging) then
            item.salvo, item.offset, item.position, item.trail = nil, nil, nil, nil
            keep_idle(pool, item, instance.currentNow + PROJECTILE_IDLE_SECONDS)
        else
            release_root(instance, item.root)
        end
        instance.projectiles[key] = nil
        instance.stats.removedProjectiles = instance.stats.removedProjectiles + 1
        return true
    end

    local function set_reserve(weapon, demand)
        local pool = idle[weapon]
        local count = math.min(demand, IDLE_LIMIT[weapon])
        if count < (pool.reserve or 0) then
            -- #93 进出视野会反复改变需求。按退出预备状态的时刻计闲置时间。
            pool.shrinkAt = instance.currentNow + PROJECTILE_IDLE_SECONDS
        end
        pool.reserve = count
    end

    -- #93 只在航行空隙每心跳准备一个实例，避免首轮齐射在同一帧克隆整支舰队的弹体。
    local function prepare_one(weapon)
        local pool = idle[weapon]
        if pool.tail - pool.head + 1 >= (pool.reserve or 0) then return false end
        local root = new_projectile_root(weapon, instance.staging.pivot.Position)
        if not root then return true end
        local parked = safe_call(function()
            root.Parent = instance.world
            return park_projectile(root, instance.staging)
        end)
        if parked then
            keep_idle(pool, { root = root }, instance.currentNow + PROJECTILE_IDLE_SECONDS)
            instance.stats.createdProjectileRoots = instance.stats.createdProjectileRoots + 1
        else
            release_root(instance, root)
        end
        return true
    end

    local function release_idle(now)
        for i = #idleFloats, 1, -1 do
            local item = idleFloats[i]
            if now >= item.startAt + FLOAT_RETENTION_SECONDS or now < item.startAt then
                destroy_scene_node(instance, table.remove(idleFloats, i).node)
            end
        end
        for i = #instance.idleShips, 1, -1 do
            if instance.idleShips[i].expiresAt <= now then
                release_root(instance, table.remove(instance.idleShips, i).root)
            end
        end
        for _, pool in pairs(idle) do
            while now >= (pool.shrinkAt or 0) and pool.tail - pool.head + 1 > (pool.reserve or 0)
                and pool[pool.head].expiresAt <= now do
                release_root(instance, take_idle(pool).root)
            end
        end
    end

    local function apply_actions(actions)
        local lastDirection, direction
        for _, action in ipairs(actions or {}) do
            if action.type == "spawn_projectile" then
                if lastDirection ~= action.direction then
                    lastDirection = action.direction
                    direction = vector3(lastDirection)
                end
                create_projectile(action, direction)
            elseif action.type == "remove_projectile" then
                remove_projectile(action.salvoId, action.index)
            elseif action.type == "muzzle" then
                local salvo = action.salvo
                local visual = salvo and instance.shipVisuals[tostring(salvo.voyageId)]
                local key = visual and (visual.vfxHullKey or visual.appearanceKey) or ("ship_lv" .. tostring(salvo and salvo.hullTier or 1))
                local entry = migrated_manifest.get_entry(key)
                local muzzle = entry and entry.calibration and entry.calibration.muzzleOffset
                    or { x = 1.10, y = 0.32, z = 0 }
                local host = visual and pool_host(visual.hull)
                if acquire_effect({
                    group = "muzzle_cannon",
                    voyageId = salvo and salvo.voyageId,
                    side = salvo and salvo.side,
                    position = action.position,
                    hullKey = key,
                    hullTier = salvo and salvo.hullTier or 1,
                    scaleMultiplier = visual and visual.scaleMultiplier or migrated_manifest.SHIP_VISUAL_SCALE,
                    muzzleOffset = muzzle,
                    pivotYOffset = visual and visual.pivotYOffset or 0,
                }, host) then
                    instance.stats.muzzleFlashes = instance.stats.muzzleFlashes + 1
                end
                play_sound("sfx_cannon_fire", 55)
            elseif action.type == "torpedo_launch" then
                local salvo = action.salvo
                acquire_effect({
                    group = "surface_hit",
                    voyageId = salvo and salvo.voyageId,
                    position = action.position,
                    launch = true,
                    radius = 0.45,
                    ammo = salvo and salvo.ammo,
                    id = "torpedo_launch|" .. tostring(salvo and salvo.id),
                    isSelf = tostring(salvo and salvo.voyageId) == tostring(instance.selfVoyageId),
                })
            elseif action.type == "impact" then
                local hit = action.hit
                local pos = hit.position or { x = 0, y = 0, z = 0 }
                local targetId = hit.targetVoyageId
                local sourceVoyage = action.voyageId or hit.voyageId
                if targetId == nil and sourceVoyage == nil then
                    sourceVoyage = instance.selfVoyageId
                end
                local surface = hit.surface
                local legacy = surface == nil or (surface ~= "ship" and surface ~= "shield"
                    and surface ~= "chest" and surface ~= "terrain" and surface ~= "gate"
                    and surface ~= "water" and surface ~= "boundary")
                if legacy then
                    local shielded = targetId
                        and (instance.shieldUntilById[targetId] or 0) > (instance.currentNow or 0)
                    if shielded then
                        local visual = instance.shipVisuals[tostring(targetId)]
                        if acquire_effect({
                            group = "shield_ripple",
                            voyageId = targetId,
                            targetVoyageId = targetId,
                            position = pos,
                            hullKey = visual and visual.vfxHullKey or "ship_lv1",
                            hullTier = visual and visual.hullTier or 1,
                            scaleMultiplier = visual and visual.scaleMultiplier or 1,
                        }) then
                            instance.stats.shieldRipples = instance.stats.shieldRipples + 1
                        end
                    elseif targetId ~= nil then
                        acquire_effect({
                            group = "hit_explosion",
                            voyageId = sourceVoyage,
                            targetVoyageId = targetId,
                            position = pos,
                            ammo = action.ammo,
                            ammoId = action.ammoId,
                            radius = action.radius,
                        })
                        instance.stats.impacts = instance.stats.impacts + 1
                        play_sound("sfx_cannon_hit", 48)
                    else
                        if acquire_effect({
                            group = "surface_hit",
                            voyageId = sourceVoyage,
                            position = pos,
                            ammo = action.ammo,
                            radius = action.radius or 1,
                        }) then
                            instance.stats.waterSplashes = instance.stats.waterSplashes + 1
                        end
                        play_sound("sfx_cannon_hit", 32)
                    end
                elseif surface == "ship" then
                    acquire_effect({
                        group = "hit_explosion",
                        surface = "ship",
                        voyageId = sourceVoyage,
                        targetVoyageId = targetId,
                        position = pos,
                        ammo = action.ammo,
                        ammoId = action.ammoId,
                        radius = action.radius,
                    })
                    instance.stats.impacts = instance.stats.impacts + 1
                    play_sound("sfx_cannon_hit", 48)
                elseif surface == "chest" then
                    acquire_effect({
                        group = "hit_explosion",
                        surface = "chest",
                        voyageId = sourceVoyage,
                        targetVoyageId = targetId,
                        position = pos,
                        ammo = action.ammo,
                        ammoId = action.ammoId,
                        radius = action.radius,
                    })
                    play_sound("sfx_cannon_hit", 48)
                elseif surface == "terrain" then
                    acquire_effect({
                        group = "hit_explosion",
                        surface = "terrain",
                        voyageId = sourceVoyage,
                        targetVoyageId = targetId,
                        position = pos,
                        radius = action.radius,
                    })
                elseif surface == "shield" then
                    local shieldedId = hit.shieldedVoyageId
                    local visual = shieldedId and instance.shipVisuals[tostring(shieldedId)]
                    if acquire_effect({
                        group = "shield_ripple",
                        surface = "shield",
                        voyageId = sourceVoyage,
                        shieldedVoyageId = shieldedId,
                        position = pos,
                        hullKey = visual and visual.vfxHullKey or "ship_lv1",
                        hullTier = visual and visual.hullTier or hit.hullTier or 1,
                        scaleMultiplier = visual and visual.scaleMultiplier or hit.scaleMultiplier or 1,
                        isSelf = tostring(sourceVoyage) == tostring(instance.selfVoyageId)
                            or tostring(shieldedId) == tostring(instance.selfVoyageId),
                    }) then
                        instance.stats.shieldRipples = instance.stats.shieldRipples + 1
                    end
                elseif surface == "gate" then
                    acquire_effect({
                        group = "shield_ripple",
                        surface = "gate",
                        voyageId = sourceVoyage,
                        position = pos,
                        gateKey = hit.gateKey,
                    })
                elseif surface == "water" then
                    if acquire_effect({
                        group = "surface_hit",
                        surface = "water",
                        voyageId = sourceVoyage,
                        position = pos,
                        ammo = action.ammo,
                        radius = action.radius or 1,
                    }) then
                        instance.stats.waterSplashes = instance.stats.waterSplashes + 1
                    end
                    play_sound("sfx_cannon_hit", 32)
                end
            elseif action.type == "damage_feedback" then
                local damageTarget = action.hit.targetVoyageId
                instance.pendingDamage[#instance.pendingDamage + 1] = action.hit
                if damageTarget then
                    instance.pendingTargets[damageTarget] = true
                end
            elseif action.type == "sink" then
                play_sound("sfx_ship_sink", 65)
                local hit = action.hit
                local pos = hit.position or { x = 0, y = 0, z = 0 }
                local targetId = hit.targetVoyageId or hit.voyageId
                local visual = targetId and instance.shipVisuals[tostring(targetId)]
                acquire_effect({
                    group = "ship_sink",
                    voyageId = action.voyageId,
                    targetVoyageId = targetId,
                    position = { x = pos.x, y = 0.15, z = pos.z },
                    hullKey = visual and visual.vfxHullKey or "ship_lv1",
                    hullTier = visual and visual.hullTier or hit.hullTier or 1,
                    scaleMultiplier = visual and visual.scaleMultiplier or 1,
                    deathId = hit.deathId,
                })
                instance.stats.sinkSounds = instance.stats.sinkSounds + 1
            end
        end
    end

    local function restore_float(item, anchor, text)
        if item.label.Parent ~= item.node then return false end
        item.node.Position = vector3(anchor)
        item.label.Text = text
        item.label.Position = Vector2.New(FLOAT_WIDTH / 2, FLOAT_HEIGHT / 2)
        item.node.Opacity = 1
        item.label.Visible = true
        item.node.Visible = true
        return true
    end

    local function acquire_float(anchor, text)
        local item = table.remove(idleFloats)
        if item then
            if safe_call(restore_float, item, anchor, text) then return item end
            destroy_scene_node(instance, item.node)
        end
        local node = create_scene_node(
            anchor, next_name("float_damage"), SCENE_NODE_WIDTH + 2 * FLOAT_WIDTH, FLOAT_HEIGHT
        )
        if not node then
            return
        end
        local label = create_eui(instance.world, "EUITextLabel", {
            Name = "label_伤害飘字",
            Text = text,
            FontSize = 24,
            TextColor = Color.New(255, 220, 90, 255),
            OutlineEnabled = true, OutlineWidth = 2, OutlineColor = Color.New(8, 16, 28, 230),
            Anchor = Vector2.New(0.5, 0.5),
            Size = Vector2.New(FLOAT_WIDTH, FLOAT_HEIGHT),
            TouchEnabled = false,
        })
        if not label then
            destroy_scene_node(instance, node)
            return
        end
        label.Parent = node
        return { node = node, label = label }
    end

    function instance:_show_damage(hit, damage, previous)
        local visual = self.shipVisuals[hit.targetVoyageId]
        local position = visual and visual.lastPos or hit.position
        local anchor = { x = position.x, y = position.y + bar_offset_y(visual), z = position.z }
        local total = damage + (previous and previous.damage or 0)
        local text = string.format("-%d", math.floor(total + 0.5))
        if previous then
            previous.damage = total
            previous.label.Text = text
            previous.node.Position = vector3(anchor)
            return
        end
        local item = acquire_float(anchor, text)
        if not item then return end
        item.targetId, item.damage, item.startAt = hit.targetVoyageId, total, self.currentNow
        self.floats[#self.floats + 1] = item
        self.stats.damageTexts = self.stats.damageTexts + 1
    end

    function instance:prepare_ship_appearances(areaObjects, snapshot, shipPresentation, serverNow)
        if self.destroyed then
            return
        end
        self.currentNow = serverNow or self.currentNow
        snapshot = snapshot or {}
        local combat = snapshot.combat or {}
        local selfId = snapshot.voyageId or combat.voyageId or (snapshot.voyage and snapshot.voyage.voyageId)
        if selfId and not combat_protocol.is_sunk(combat) then
            local key = tostring(selfId)
            local visual = self.shipVisuals[key]
            if not visual then
                visual = { voyageId = selfId }
                self.shipVisuals[key] = visual
            end
            apply_effective_appearance(self, visual, own_effective_appearance(shipPresentation, combat), combat.skin)
        end
        for _, object in pairs(areaObjects or {}) do
            if type(object) == "table" and object.kind == "ship" and object.hp ~= 0 then
                local voyageId = object.voyageId or object.id
                if voyageId and voyageId ~= selfId then
                    local key = tostring(voyageId)
                    local visual = self.shipVisuals[key]
                    if not visual then
                        visual = { voyageId = voyageId }
                        self.shipVisuals[key] = visual
                    end
                    local unit = ship_presentation.find_authoritative_ship(self.world, voyageId, visual.hull)
                    local pivot = unit and unit:GetPivot()
                    if pivot then
                        follow_remote_ship(self, visual, unit, pivot, object)
                    else
                        local baseKey = "ship_lv" .. tostring(object.hullTier or 1)
                        local plan = ship_appearance_resolver.resolve({
                            shipKey = object.skin or baseKey,
                            fallbackShipKey = baseKey,
                            tenKillScaled = object.tenKillScaled == true,
                        })
                        apply_effective_appearance(self, visual, plan, object.skin)
                    end
                end
            end
        end
    end

    function instance:observe_salvo(salvo, serverNow, appearanceSource)
        if self.destroyed then
            return {}
        end
        self.currentNow = serverNow
        local actions = self.replay:observe_salvo(salvo, serverNow, false, appearanceSource)
        apply_actions(actions)
        return actions
    end

    function instance:sync_salvos(objects, serverNow)
        if self.destroyed then
            return {}
        end
        self.currentNow = serverNow
        local appearances = {}
        for key, visual in pairs(self.shipVisuals) do
            if visual.salvoAppearance then
                appearances[visual.voyageId or key] = visual.salvoAppearance
            end
        end
        local actions = self.replay:reconcile_area(objects, serverNow, appearances)
        apply_actions(actions)
        return actions
    end

    function instance:impact(hit, serverNow)
        if self.destroyed or type(hit) ~= "table" then
            return
        end
        self.currentNow = serverNow
        local actions, duplicate = self.replay:impact(hit, serverNow)
        apply_actions(actions)
        if duplicate then
            self.stats.duplicateHitsIgnored = self.stats.duplicateHitsIgnored + 1
        end
    end

    function instance:ram(ram, serverNow)
        if self.destroyed or type(ram) ~= "table" or type(ram.position) ~= "table" then
            return false
        end
        self.currentNow = serverNow
        local first = ram.voyageId
        local second = ram.targetVoyageId or ram.otherVoyageId
        local selfId = self.selfVoyageId
        local involved = selfId ~= nil and (tostring(first) == tostring(selfId) or tostring(second) == tostring(selfId))
        local observer = self.observerPosition or self.currentPosition
        local distance = 0
        if not involved then
            if not observer then return false end
            local dx = (observer.x or 0) - (ram.position.x or 0)
            local dz = (observer.z or 0) - (ram.position.z or 0)
            distance = math.sqrt(dx * dx + dz * dz)
            if distance > 35 then return false end
        end
        local function feedback(group, scaleOverride)
            return acquire_effect({
                group = group,
                voyageId = first,
                targetVoyageId = second,
                position = ram.position,
                isSelf = involved,
                distance = distance,
                scaleOverride = scaleOverride,
                inCombat = true,
            }, nil)
        end
        feedback("hit_explosion", 0.34)
        feedback("surface_hit", 0.85)
        play_sound("sfx_cannon_hit", 48)
        self.stats.ramFeedbacks = (self.stats.ramFeedbacks or 0) + 1
        return true
    end

    local function find_ship_unit(shipPresentation, voyageId, isSelf, boundUnit)
        if isSelf and shipPresentation and shipPresentation.get_bound_ship_unit then
            return shipPresentation:get_bound_ship_unit()
        end
        return ship_presentation.find_authoritative_ship(instance.world, voyageId, boundUnit)
    end

    local function update_ship_bar(visual, position, hp, maxHp, shieldUntil, serverNow)
        local bar = visual.barNode
        if not bar then
            return
        end
        local x, y, z = position.x, position.y + bar_offset_y(visual), position.z
        local lastPosition = visual.barPosition
        if not lastPosition or lastPosition.x ~= x or lastPosition.y ~= y or lastPosition.z ~= z then
            local applied = pcall(function()
                bar.Position = Vector3.New(x, y, z)
            end)
            if applied then visual.barPosition = { x = x, y = y, z = z } end
        end
        if visual.hpBar and maxHp > 0 then
            if visual.barHp ~= hp or visual.barMaxHp ~= maxHp then
                local percent = math.max(0, math.min(100, hp / maxHp * 100))
                local label = string.format("%.0f / %.0f", hp, maxHp)
                local applied = pcall(function()
                    visual.hpBar.Percent = percent
                    visual.hpLabel.Text = label
                end)
                if applied then
                    visual.barHp, visual.barMaxHp = hp, maxHp
                else
                    visual.barHp, visual.barMaxHp = nil, nil
                end
            end
        end
        if visual.shieldLabel then
            local active = shieldUntil > serverNow
            if visual.barShieldVisible ~= active then
                local applied = pcall(function()
                    visual.shieldLabel.Visible = active
                end)
                if applied then visual.barShieldVisible = active end
            end
            if active then
                local seconds = math.ceil(shieldUntil - serverNow)
                if visual.barShieldSeconds ~= seconds then
                    local applied = pcall(function()
                        visual.shieldLabel.Text = string.format("护盾 %ds", seconds)
                    end)
                    if applied then visual.barShieldSeconds = seconds end
                end
            else
                visual.barShieldSeconds = nil
            end
        end
    end

    local function status_values(source, serverNow)
        source = type(source) == "table" and source or {}
        local ignite = source.igniteStacks
        if type(ignite) ~= "number" or ignite < 1 then ignite = nil end
        local chain = source.chainStacks
        if type(chain) ~= "number" or chain < 1 then chain = nil end
        local repairUntil = source.repairUntil
        if type(repairUntil) ~= "number" or repairUntil <= serverNow then repairUntil = nil end
        return { igniteStacks = ignite, chainStacks = chain, repairUntil = repairUntil }
    end

    local function update_one_ship(visual, position, hp, maxHp, shieldUntil, serverNow, showBar, status)
        local speed = 0
        if visual.lastPos and serverNow > visual.lastAt then
            local dx, dz = position.x - visual.lastPos.x, position.z - visual.lastPos.z
            speed = math.sqrt(dx * dx + dz * dz) / (serverNow - visual.lastAt)
        end
        local lastPos = visual.lastPos
        if not lastPos or lastPos.x ~= position.x or lastPos.y ~= position.y or lastPos.z ~= position.z then
            visual.lastPos = { x = position.x, y = position.y, z = position.z }
        end
        visual.lastAt = serverNow
        instance.shieldUntilById[visual.voyageId] = shieldUntil
        visual.status = status or visual.status or {}

        if showBar then
            ensure_ship_bar(visual)
        else
            remove_ship_bar(visual)
        end
        update_ship_bar(visual, position, hp, maxHp, shieldUntil, serverNow)

        local moving = speed > WAKE_MIN_SPEED_METERS_PER_SECOND
        if moving then visual.lastWakeAt = serverNow end
        local holdWake = visual.wakeFx and visual.lastWakeAt and serverNow >= visual.lastWakeAt
            and serverNow - visual.lastWakeAt < WAKE_HOLD_SECONDS
        ensure_ship_fx(visual, shieldUntil > serverNow, moving or holdWake, speed)
        local signature = table.concat({
            tostring(visual.vfxHullKey), tostring(visual.scaleMultiplier),
            tostring(visual.pivotYOffset),
        }, "|")
        if visual.vfxSignature ~= signature then
            visual.vfxSignature = signature
            local appearance = {
                key = visual.vfxHullKey,
                scaleMultiplier = visual.scaleMultiplier,
                hullTier = visual.hullTier,
            }
            local updated = instance.vfxResolver:refresh_owner(visual.voyageId, {
                appearance = appearance,
                hullKey = visual.vfxHullKey,
                hullTier = visual.hullTier,
                scaleMultiplier = visual.scaleMultiplier,
                pivotYOffset = visual.pivotYOffset,
                selfVoyageId = instance.selfVoyageId,
            })
            if visual.shieldFx and updated.shield_aura then
                instance.effectPool:refresh(visual.shieldFx, updated.shield_aura)
            end
            if visual.wakeFx and updated.ship_wake then
                instance.effectPool:refresh(visual.wakeFx, updated.ship_wake)
            end
            refresh_status_nodes(visual)
        end
    end

    -- 区域包之间复用候选舰船索引；对象字段仍在循环内逐舰复查，避免把 hp 状态烘进索引。
    local function index_ships(areaObjects, selfId, previous)
        if previous and previous.source == areaObjects and previous.selfId == selfId then
            return previous
        end
        local byId, ids = {}, {}
        for _, object in pairs(areaObjects or {}) do
            local id = type(object) == "table" and object.kind == "ship" and (object.voyageId or object.id) or nil
            if id then
                if not byId[id] then
                    ids[#ids + 1] = id
                end
                byId[id] = object
            end
        end
        if selfId and not byId[selfId] then
            ids[#ids + 1] = selfId
        end
        table.sort(ids)
        return { source = areaObjects, selfId = selfId, ids = ids, byId = byId }
    end

    function instance:update_ships(areaObjects, snapshot, shipPresentation, serverNow, reuseArea)
        if self.destroyed then
            return
        end
        self.currentNow = serverNow
        snapshot = snapshot or {}
        local combat = snapshot.combat or {}
        local selfId = snapshot.voyageId or combat.voyageId or (snapshot.voyage and snapshot.voyage.voyageId)
        self.selfVoyageId = selfId
        local sunk = combat_protocol.is_sunk(combat)
        local activeKeys = {}

        local index = index_ships(areaObjects, selfId, reuseArea and self.shipIndex or nil)
        self.shipIndex = index
        local cannons, torpedoes = 0, 0
        for _, voyageId in ipairs(index.ids) do
            local isSelf = selfId ~= nil and voyageId == selfId
            local object = index.byId[voyageId]
            local visible
            if isSelf then
                visible = not sunk
                if object and object.hp == 0 then object = nil end
            else
                visible = object ~= nil and object.hp ~= 0
            end
            if visible then
                local key = tostring(voyageId)
                local visual = self.shipVisuals[key]
                if not visual then
                    visual = { voyageId = voyageId, lastPos = nil }
                    self.shipVisuals[key] = visual
                end
                local unit = find_ship_unit(shipPresentation, voyageId, isSelf, visual.hull)
                local pivot = unit and unit:GetPivot()
                local host = pool_host(unit)
                local livePos = pivot and pivot.Position
                visual.isSelf = isSelf
                visual.vfxHost = host
                visual.pivotYOffset = pivot and host and (pivot.Position.y - host.Position.y) or 0
                if not isSelf and pivot then
                    follow_remote_ship(instance, visual, unit, pivot, object)
                elseif visual.hull then
                    detach_ship(instance, visual)
                end
                if object and object.position then
                    local oldArea = visual.areaPos
                    if not oldArea or oldArea.x ~= object.position.x
                        or oldArea.y ~= object.position.y or oldArea.z ~= object.position.z then
                        visual.areaPos = { x = object.position.x, y = object.position.y, z = object.position.z }
                    end
                end
                local position = livePos or visual.areaPos or (isSelf and snapshot.shipPosition)
                if position then
                    local tier = isSelf and combat.hullTier or (object and object.hullTier) or 1
                    if ship_stats.gun_columns(tier) then
                        cannons = cannons + ship_stats.cannon_count(tier)
                        torpedoes = torpedoes + ship_stats.torpedo_count(tier)
                    end
                    activeKeys[key] = true
                    local hp = isSelf and (combat.hp or 500) or (object and object.hp) or 500
                    local maxHp = isSelf and (combat.maxHp or (object and object.maxHp)) or (object and object.maxHp)
                    if type(maxHp) ~= "number" or maxHp <= 0 then
                        maxHp = isSelf and 500 or math.max(500, hp)
                    end
                    local shieldUntil = isSelf and (combat.shieldUntil or (object and object.shieldUntil))
                        or (object and object.shieldUntil) or 0
                    local effective
                    if isSelf then
                        effective = own_effective_appearance(shipPresentation, combat)
                    elseif visual.adapter then
                        effective = visual.adapter
                    else
                        local baseKey = "ship_lv" .. tostring(tier or 1)
                        local skin = object and object.skin
                        effective = ship_appearance_resolver.resolve({
                            shipKey = skin or baseKey,
                            fallbackShipKey = baseKey,
                            tenKillScaled = object and object.tenKillScaled == true,
                        })
                    end
                    apply_effective_appearance(self, visual, effective,
                        isSelf and combat.skin or (object and object.skin))
                    visual.hullTier = tier
                    visual.vfxHullKey = isSelf
                        and (combat.skin or ("ship_lv" .. tostring(tier or 1)))
                        or visual.appearanceKey
                        or ("ship_lv" .. tostring(tier or 1))
                    if isSelf then
                        self.currentPosition = { x = position.x, y = position.y, z = position.z }
                        self.observerPosition = self.currentPosition
                    end
                    if hp and not self.pendingTargets[voyageId] then
                        self.lastHp[voyageId] = hp
                    end
                    update_overhead(visual, position, object and object.overhead)
                    local statusSource = isSelf and combat or object
                    update_one_ship(
                        visual, position, hp, maxHp, shieldUntil,
                        serverNow, object ~= nil and not isSelf,
                        status_values(statusSource, serverNow)
                    )
                else
                    remove_ship_bar(visual)
                    remove_overhead(visual)
                    visual.status = {}
                    ensure_ship_fx(visual, false, false)
                end
            end
        end

        local warm = cannons + torpedoes >= MIN_WARMUP_PROJECTILES
        set_reserve("cannon", warm and cannons or 0)
        set_reserve("torpedo", warm and torpedoes or 0)
        local stale = {}
        for key in pairs(self.shipVisuals) do
            if not activeKeys[key] then
                stale[#stale + 1] = key
            end
        end
        for _, key in ipairs(stale) do
            remove_ship_visual(key)
        end
    end

    local function hide_float(item)
        item.label.Visible = false
        item.node.Visible = false
    end

    local function retire_floats(serverNow)
        if #instance.floats == 0 then return end
        local alive = {}
        for _, item in ipairs(instance.floats) do
            local age = serverNow - item.startAt
            if age >= 0 and age < FLOAT_DURATION then
                alive[#alive + 1] = item
            elseif age >= FLOAT_DURATION and age < FLOAT_RETENTION_SECONDS
                and #idleFloats < MAX_IDLE_FLOATS and pcall(hide_float, item) then
                idleFloats[#idleFloats + 1] = item
            else
                destroy_scene_node(instance, item.node)
            end
        end
        instance.floats = alive
    end

    local function update_damage_texts(serverNow)
        if #instance.floats == 0 then return end
        local counts = {}
        for _, item in ipairs(instance.floats) do
            counts[item.targetId] = (counts[item.targetId] or 0) + 1
        end
        for _, item in ipairs(instance.floats) do
            local slot = counts[item.targetId] - 1
            counts[item.targetId] = slot
            local progress = (serverNow - item.startAt) / FLOAT_DURATION
            local x = FLOAT_WIDTH / 2 + (slot % 2) * (SCENE_NODE_WIDTH + FLOAT_WIDTH)
            local y = FLOAT_HEIGHT * (0.5 + slot // 2 + progress)
            item.label.Position = Vector2.New(x, y)
            item.node.Opacity = 1 - progress
        end
    end

    local function flush_damage(self, serverNow)
        if #self.pendingDamage == 0 then return end
        local crowded = #self.pendingDamage + #self.floats > INDIVIDUAL_FLOAT_LIMIT
        local recent = {}
        if crowded then
            for _, item in ipairs(self.floats) do
                if serverNow - item.startAt < FLOAT_MERGE_SECONDS then recent[item.targetId] = item end
            end
        end
        local totals, targets = {}, {}
        for _, hit in ipairs(self.pendingDamage) do
            local targetId = hit.targetVoyageId
            local hpBefore = targetId and self.lastHp[targetId] or nil
            local hpAfter = type(hit.hp) == "number" and hit.hp or nil
            if targetId and hpBefore and hpAfter and hpAfter < hpBefore then
                local damage = hpBefore - hpAfter
                if crowded then
                    if not totals[targetId] then
                        totals[targetId] = { damage = 0 }
                        targets[#targets + 1] = targetId
                    end
                    local total = totals[targetId]
                    total.hit = hit
                    total.damage = total.damage + damage
                else
                    self:_show_damage(hit, damage)
                end
            end
            if targetId and hpAfter then
                self.lastHp[targetId] = hpAfter
            end
        end
        for _, targetId in ipairs(targets) do
            local total = totals[targetId]
            self:_show_damage(total.hit, total.damage, recent[targetId])
        end
        for targetId in pairs(self.pendingTargets) do
            if not self.shipVisuals[targetId] then self.lastHp[targetId] = nil end
        end
        self.pendingDamage = {}
        self.pendingTargets = {}
    end

    function instance:update(serverNow)
        if self.destroyed then
            return
        end
        self.currentNow = serverNow
        begin_effect_frame(serverNow, next(self.projectiles) ~= nil)
        for root in pairs(self.pendingDestroy) do release_root(self, root) end
        release_idle(serverNow)
        if not next(self.projectiles) and not prepare_one("cannon") then prepare_one("torpedo") end
        retire_floats(serverNow)
        flush_damage(self, serverNow)
        apply_actions(self.replay:tick(serverNow))
        if next(self.projectiles) == nil and self.replay:count_active() == 0 then
            self.warmCursor = ((self.warmCursor or 0) % #WARM_ORDER) + 1
            local item = WARM_ORDER[self.warmCursor]
            local uri = uri_for(item[2])
            if uri then
                self.effectPool:warm_one({
                    group = item[1],
                    effectUri = uri,
                    isLooping = item[3],
                    bucketKey = uri .. "|" .. (item[3] and "loop" or "once"),
                    scale = { x = 1, y = 1, z = 1 },
                    worldPosition = { x = 0, y = 0, z = 0 },
                    duration = item[4],
                    mute = true,
                    volume = 0,
                    playRate = 1,
                    enableColor = false,
                }, serverNow)
            end
        end
        local samples = {}
        for _, item in pairs(self.projectiles) do
            if item.movedAt ~= serverNow then
                local salvo = item.salvo
                local sample = samples[salvo]
                if not sample then
                    local point, direction = salvo_replay.sample_motion(salvo, serverNow)
                    sample = { point = point, direction = vector3(direction) }
                    samples[salvo] = sample
                end
                local point, offset = item.position, item.offset
                offset.x, offset.y, offset.z = salvo_replay.projectile_offset(salvo, item.index, serverNow)
                point.x = sample.point.x + offset.x
                point.y = sample.point.y + offset.y
                point.z = sample.point.z + offset.z
                local pivoted = pcall(pivot_projectile, item.root, point, sample.direction, up)
                local trailMoved = true
                if pivoted and trailMoved then
                    item.movedAt = serverNow
                    self.stats.updatedProjectiles = self.stats.updatedProjectiles + 1
                end
            end
            if item.salvo.weapon == "torpedo"
                and (not item.trail or not self.effectPool.entries[item.trail]) then
                local key = item.salvo.id .. ":" .. tostring(item.index)
                self.vfxResolver:release_owner_group(key, "torpedo_trail")
                local host = pool_host(item.root)
                item.trail = acquire_effect({
                    group = "torpedo_trail", isLooping = true, ownerKey = key, hostKey = key,
                    isSelf = tostring(item.salvo.voyageId) == tostring(self.selfVoyageId),
                    position = item.position, anchorMode = "projectile_local",
                    id = "torpedo_trail|" .. key,
                }, host)
            end
        end

        self.effectPool:expire(serverNow)
        self.vfxResolver:expire(serverNow)

        for _, visual in pairs(self.shipVisuals) do
            local status = visual.status
            if status and status.repairUntil and serverNow >= status.repairUntil then
                status.repairUntil = nil
                local host = visual.vfxHost or pool_host(visual.hull)
                sync_status_fx(visual, host, ship_base_event(visual, 0))
            end
        end

        update_damage_texts(serverNow)
    end

    function instance:clear_presentation()
        for key in pairs(self.projectiles) do
            remove_projectile(self.projectiles[key].salvo.id, self.projectiles[key].index, true)
        end
        for key in pairs(self.shipVisuals) do remove_ship_visual(key) end
        idle.cannon.reserve, idle.torpedo.reserve = 0, 0
        idle.cannon.shrinkAt, idle.torpedo.shrinkAt = nil, nil
        release_idle(math.huge)
        self.shieldUntilById = {}
        for node in pairs(self.effectNodes) do
            if self.effectPool.entries[node] then
                self.effectPool:release(node, self.currentNow or 0)
            end
        end
        self.effectNodes = {}
        self.vfxResolver:reset()
        for _, item in ipairs(self.floats) do
            destroy_scene_node(self, item.node)
        end
        self.floats = {}
        self.pendingDamage = {}
        self.pendingTargets = {}
        for _, template in pairs(self.templates) do
            if template then
                release_root(self, template)
            end
        end
        self.templates = {}
        self.lastHp = {}
        self.shipIndex = nil
        self.replay:clear_active()
    end

    function instance:clear()
        self:clear_presentation()
        self.replay:reset()
    end

    function instance:destroy()
        if not self.destroyed then
            self.destroyed = true
            self:clear()
        end
        -- 停局时运行时心跳已断开，销毁失败的根节点先脱离世界，再做有界重试。
        for root in pairs(self.pendingDestroy) do
            safe_call(function() root.Parent = nil end)
            for _ = 1, STOP_DESTROY_RETRIES do
                if release_root(self, root) then break end
            end
        end
    end

    function instance:get_debug()
        local projectiles = {}
        for key, item in pairs(self.projectiles) do
            projectiles[key] = {
                position = { x = item.position.x, y = item.position.y, z = item.position.z },
                weapon = item.salvo.weapon,
                index = item.index,
                hasTrail = item.trail ~= nil,
            }
        end
        local barCount = 0
        local poolSnapshot = self.effectPool:snapshot()
        local resolverSnapshot = self.vfxResolver:snapshot()
        poolSnapshot.preempted = resolverSnapshot.preempted
        poolSnapshot.merged = resolverSnapshot.merged
        poolSnapshot.rejected = (poolSnapshot.rejected or 0) + (resolverSnapshot.rejected or 0)
        poolSnapshot.pendingDestroy = (poolSnapshot.pendingDestroy or 0) + (resolverSnapshot.pendingDestroy or 0)
        poolSnapshot.p0HardDropped = (poolSnapshot.p0HardDropped or 0) + (resolverSnapshot.p0HardDropped or 0)
        local effectCount = poolSnapshot.active
        local idleEffects = poolSnapshot.idle
        local peakActive = poolSnapshot.peakActive or 0
        local loopReused = poolSnapshot.loopReused or 0
        local loopCreated = poolSnapshot.loopCreated or 0
        local loopReuseRate = poolSnapshot.loopReuseRate or 0
        local p0HardDropped = poolSnapshot.p0HardDropped or 0
        local pendingDestroy = 0
        for _ in pairs(self.pendingDestroy) do pendingDestroy = pendingDestroy + 1 end
        local shieldCount, wakeCount, statusCount, activeRemoteShips = 0, 0, 0, 0
        for _, visual in pairs(self.shipVisuals) do
            if visual.handle then activeRemoteShips = activeRemoteShips + 1 end
            if visual.barNode then
                barCount = barCount + 1
            end
            if visual.shieldFx then shieldCount = shieldCount + 1 end
            if visual.wakeFx then wakeCount = wakeCount + 1 end
            for _ in pairs(visual.statusFx or {}) do statusCount = statusCount + 1 end
        end
        return {
            idleCannon = idle.cannon.tail - idle.cannon.head + 1,
            idleTorpedo = idle.torpedo.tail - idle.torpedo.head + 1,
            idleShips = #self.idleShips,
            idleFloats = #idleFloats,
            activeRemoteShips = activeRemoteShips,
            idleEffects = idleEffects,
            pendingDestroy = pendingDestroy,
            activeProjectileCount = (function()
                local count = 0
                for _ in pairs(projectiles) do
                    count = count + 1
                end
                return count
            end)(),
            projectiles = projectiles,
            nearbyHpBars = barCount,
            shieldEffectCount = shieldCount,
            wakeEffectCount = wakeCount,
            statusEffectCount = statusCount,
            activeEffectCount = effectCount,
            peakActive = peakActive,
            loopReused = loopReused,
            loopCreated = loopCreated,
            loopReuseRate = loopReuseRate,
            p0HardDropped = p0HardDropped,
            effectPool = poolSnapshot,
            effectResolver = resolverSnapshot,
            activeFloatCount = #self.floats,
            stats = self.stats,
        }
    end

    return instance
end

return combat_vfx
