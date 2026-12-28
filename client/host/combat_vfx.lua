local ship_presentation = require("client.host.ship_presentation")
local combat_protocol = require("common.protocol.combat_protocol")
local official_catalog = require("common.assets.official_catalog")
local migrated_manifest = require("common.assets.migrated_manifest")
local salvo_replay = require("client.rules.salvo_replay")

local combat_vfx = {}

local HP_BAR_IMAGE = "official://image/30007"
local HP_BG_IMAGE = "official://image/30008"
local SCENE_NODE_WIDTH = 128
local SCENE_NODE_HEIGHT = 54
local HP_BAR_OFFSET_Y = 3.1
local MAX_HP_DISTANCE = 105
local FLOAT_DURATION = 1.1
local FLOAT_WIDTH, FLOAT_HEIGHT = 80, 32
local INDIVIDUAL_FLOAT_LIMIT = 20
local FLOAT_MERGE_SECONDS = FLOAT_DURATION / 2
local EFFECT_LIMITS = {
    vfx_muzzle_flash = 20,
    vfx_water_splash = 20,
    vfx_hit_explosion = 32,
    shieldRipple = 8,
    sinkSplash = 8,
}

-- #62 百艘满阶舰一轮齐射的闲置上限，仅约束已离场的实例。
local IDLE_LIMIT = { cannon = 1800, torpedo = 200 }
local IDLE_SECONDS = 10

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
    if unit then
        safe_call(function()
            unit:Destroy()
        end)
    end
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
    destroy_unit(node)
end

local function detach_ship(visual)
    if visual.handle then
        safe_call(visual.adapter.detach, visual.handle, visual.hull)
    end
    visual.handle, visual.adapter, visual.hull, visual.appearanceKey = nil, nil, nil, nil
end

local function follow_remote_ship(visual, hull, pivot, object)
    local baseKey = "ship_lv" .. tostring(object.hullTier or 1)
    local key = object.skin or baseKey
    if visual.hull ~= hull or visual.appearanceKey ~= key or visual.tenKillScaled ~= object.tenKillScaled then
        detach_ship(visual)
        local adapter = ship_presentation.create_manifest_appearance_adapter({
            shipKey = key, fallbackShipKey = baseKey, tenKillScaled = object.tenKillScaled,
        })
        visual.hull, visual.adapter, visual.appearanceKey = hull, adapter, key
        visual.tenKillScaled = object.tenKillScaled
        visual.handle = adapter.attach(hull, { voyageId = visual.voyageId })
    elseif visual.handle and visual.adapter.follow then
        visual.adapter.follow(visual.handle, pivot)
    end
end

local function pivot_projectile(root, position, direction, up)
    local p = vector3(position)
    local ok, cf = pcall(CFrame.LookAlong, p, direction, up)
    root:PivotTo(ok and cf or CFrame.New(p))
end

local function move_trail(trail, point)
    trail.Position = vector3(point)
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

local function detach_projectile(root)
    root.Parent = nil
    return root.Parent == nil
end

local function take_idle(pool)
    local item = pool[pool.head]
    if item then
        pool[pool.head] = nil
        pool.head = pool.head + 1
    end
    return item
end

function combat_vfx.new(deps)
    local up = Vector3.New(0, 1, 0)
    local idle = { cannon = { head = 1, tail = 0 }, torpedo = { head = 1, tail = 0 } }
    local instance = {
        world = assert(deps.world, "world required"),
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
        shipIndex = nil,
        effects = {},
        effectCounts = {},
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

    local function spawn_effect(key, position, scale, duration, group)
        group = group or key
        local count = instance.effectCounts[group] or 0
        if EFFECT_LIMITS[group] and count >= EFFECT_LIMITS[group] then
            return nil
        end
        local uri = uri_for(key)
        if not uri then
            return nil
        end
        local fx = create_eui(instance.world, "EffectUnit", {
            EffectId = uri,
            Position = vector3(position),
            Scale = Vector3.New(scale or 1, scale or 1, scale or 1),
            Duration = duration or 0,
            ForceLoop = duration == nil,
            Name = next_name("fx_" .. key),
        })
        if not fx then
            return nil
        end
        safe_call(function()
            fx.Scale = Vector3.New(scale or 1, scale or 1, scale or 1)
            fx.Parent = instance.world
        end)
        instance.effectCounts[group] = count + 1
        instance.effects[fx] = {
            group = group,
            expiresAt = duration and (instance.currentNow or 0) + duration or nil,
        }
        return fx
    end

    local function destroy_tracked_effect(unit)
        local entry = instance.effects[unit]
        if not entry then return end
        instance.effects[unit] = nil
        instance.effectCounts[entry.group] = instance.effectCounts[entry.group] - 1
        destroy_unit(unit)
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
            destroy_scene_node(node)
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
            destroy_scene_node(visual.barNode)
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

    local function ensure_ship_fx(visual, shieldActive, wakeActive)
        if shieldActive and not visual.shieldFx then
            local position = visual.lastPos or { x = 0, y = 0, z = 0 }
            visual.shieldFx = spawn_effect("vfx_shield", { x = position.x, y = position.y + 0.8, z = position.z }, 2.1, nil)
        elseif not shieldActive and visual.shieldFx then
            destroy_tracked_effect(visual.shieldFx)
            visual.shieldFx = nil
        end
        if wakeActive and not visual.wakeFx then
            visual.wakeFx = spawn_effect("vfx_ship_wake", visual.lastPos or { x = 0, y = 0, z = 0 }, 1.1, nil)
        elseif not wakeActive and visual.wakeFx then
            destroy_tracked_effect(visual.wakeFx)
            visual.wakeFx = nil
        end
    end

    local function remove_ship_visual(key)
        local visual = instance.shipVisuals[key]
        if not visual then
            return
        end
        detach_ship(visual)
        remove_ship_bar(visual)
        destroy_tracked_effect(visual.shieldFx)
        destroy_tracked_effect(visual.wakeFx)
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
                return instance.assetService:LoadUnitAssetByData(entry.prefabUri, { Position = Vector3.New(0, -500, 0) })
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

    local function new_projectile_root(salvo, position)
        local template = template_for(salvo.weapon)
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
                    destroy_unit(root)
                    root = nil
                end
            end
        end
        if not root then
            root = create_eui(instance.world, "RenderUnit", {
                Name = next_name("projectile"),
                RenderMeshId = FALLBACK_MESH[salvo.weapon] or FALLBACK_MESH.cannon,
                Position = vector3(position),
            })
        end
        disable_collision_tree(root)
        return root
    end

    local function activate(root, action, direction)
        root.Name = "弹体_" .. action.salvo.weapon .. "_" .. action.index
        root.Parent = instance.world
        pivot_projectile(root, action.position, direction, up)
        return true
    end

    local function create_projectile(action, direction)
        local salvo = action.salvo
        local key = action.salvoId .. ":" .. tostring(action.index)
        if instance.projectiles[key] then return end

        local item = take_idle(idle[salvo.weapon])
        if item and not safe_call(activate, item.root, action, direction) then
            destroy_unit(item.root)
            item = nil
        end
        if not item then
            local root = new_projectile_root(salvo, action.position)
            if not root then return end
            if not safe_call(activate, root, action, direction) then
                destroy_unit(root)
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
            item.trail = spawn_effect("vfx_torpedo_trail", action.position, 0.9, nil)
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
        destroy_tracked_effect(item.trail)
        local weapon = item.salvo.weapon
        local pool = idle[weapon]
        if not clearing and pool.tail - pool.head + 1 < IDLE_LIMIT[weapon]
            and safe_call(detach_projectile, item.root) then
            item.salvo, item.offset, item.position, item.trail = nil, nil, nil, nil
            item.expiresAt = instance.currentNow + IDLE_SECONDS
            pool.tail = pool.tail + 1
            pool[pool.tail] = item
        else
            destroy_unit(item.root)
        end
        instance.projectiles[key] = nil
        instance.stats.removedProjectiles = instance.stats.removedProjectiles + 1
        return true
    end

    local function release_idle(now)
        for _, pool in pairs(idle) do
            while pool[pool.head] and pool[pool.head].expiresAt <= now do
                destroy_unit(take_idle(pool).root)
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
                if spawn_effect("vfx_muzzle_flash", action.position, 1.5, 0.35) then
                    instance.stats.muzzleFlashes = instance.stats.muzzleFlashes + 1
                end
                play_sound("sfx_cannon_fire", 55)
            elseif action.type == "impact" then
                local hit = action.hit
                local pos = hit.position or { x = 0, y = 0, z = 0 }
                local shielded = false
                local targetId = hit.targetVoyageId
                if targetId and (instance.shieldUntilById[targetId] or 0) > (instance.currentNow or 0) then
                    shielded = true
                end
                if shielded then
                    if spawn_effect("vfx_shield", pos, 1.6, 0.5, "shieldRipple") then
                        instance.stats.shieldRipples = instance.stats.shieldRipples + 1
                    end
                elseif targetId ~= nil then
                    spawn_effect("vfx_hit_explosion", pos, 0.3, 0.8)
                    play_sound("sfx_cannon_hit", 48)
                    instance.stats.impacts = instance.stats.impacts + 1
                else
                    if spawn_effect("vfx_water_splash", pos, 0.6, 0.9) then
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
                spawn_effect("vfx_water_splash", action.hit.position, 2.4, 1.4, "sinkSplash")
                instance.stats.sinkSounds = instance.stats.sinkSounds + 1
            end
        end
    end

    function instance:_show_damage(hit, damage, previous)
        local visual = self.shipVisuals[hit.targetVoyageId]
        local position = visual and visual.lastPos or hit.position
        local anchor = { x = position.x, y = position.y + HP_BAR_OFFSET_Y, z = position.z }
        local total = damage + (previous and previous.damage or 0)
        local text = string.format("-%d", math.floor(total + 0.5))
        if previous then
            previous.damage = total
            previous.label.Text = text
            previous.node.Position = vector3(anchor)
            return
        end
        local node = create_scene_node(
            anchor, next_name("float_damage"), SCENE_NODE_WIDTH + 2 * FLOAT_WIDTH, FLOAT_HEIGHT
        )
        if not node then
            return
        end
        local label = create_eui(self.world, "EUITextLabel", {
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
            destroy_scene_node(node)
            return
        end
        label.Parent = node
        self.floats[#self.floats + 1] = {
            node = node,
            label = label,
            targetId = hit.targetVoyageId,
            damage = total,
            startAt = self.currentNow or 0,
        }
        self.stats.damageTexts = self.stats.damageTexts + 1
    end

    function instance:observe_salvo(salvo, serverNow)
        if self.destroyed then
            return {}
        end
        self.currentNow = serverNow
        local actions = self.replay:observe_salvo(salvo, serverNow, false)
        apply_actions(actions)
        return actions
    end

    function instance:sync_salvos(objects, serverNow)
        if self.destroyed then
            return {}
        end
        self.currentNow = serverNow
        local actions = self.replay:reconcile_area(objects, serverNow)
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

    local function find_ship_unit(shipPresentation, voyageId, isSelf, boundUnit)
        if isSelf and shipPresentation and shipPresentation.get_bound_ship_unit then
            return shipPresentation:get_bound_ship_unit()
        end
        return ship_presentation.find_authoritative_ship(instance.world, voyageId, boundUnit)
    end

    -- 血条只写变化字段，避免每帧对同一场景节点重复赋值。
    local function update_ship_bar(visual, position, hp, maxHp, shieldUntil, serverNow)
        local bar = visual.barNode
        if not bar then
            return
        end
        local x, y, z = position.x, position.y + HP_BAR_OFFSET_Y, position.z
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

    local function update_one_ship(visual, position, hp, maxHp, shieldUntil, serverNow, showBar)
        local dx, dz, speed = 0, 0, 0
        if visual.lastPos and serverNow > visual.lastAt then
            dx, dz = position.x - visual.lastPos.x, position.z - visual.lastPos.z
            speed = math.sqrt(dx * dx + dz * dz) / (serverNow - visual.lastAt)
        end
        local lastPos = visual.lastPos
        if not lastPos or lastPos.x ~= position.x or lastPos.y ~= position.y or lastPos.z ~= position.z then
            visual.lastPos = { x = position.x, y = position.y, z = position.z }
        end
        visual.lastAt = serverNow
        instance.shieldUntilById[visual.voyageId] = shieldUntil

        if showBar then
            ensure_ship_bar(visual)
        else
            remove_ship_bar(visual)
        end
        update_ship_bar(visual, position, hp, maxHp, shieldUntil, serverNow)

        ensure_ship_fx(visual, shieldUntil > serverNow, speed > 0.9)
        if visual.wakeFx then
            local yawRad = math.atan(dx, dz)
            local backX = -math.sin(yawRad) * 2.6
            local backZ = -math.cos(yawRad) * 2.6
            safe_call(function()
                visual.wakeFx.Position = Vector3.New(position.x + backX, position.y + 0.05, position.z + backZ)
                local q = rawget(_G, "Quaternion")
                if q and q.FromEulerAngles then
                    visual.wakeFx.Rotation = q.FromEulerAngles(0, yawRad, 0)
                end
            end)
        end
        if shieldUntil > serverNow and visual.shieldFx then
            safe_call(function()
                visual.shieldFx.Position = Vector3.New(position.x, position.y + 0.8, position.z)
            end)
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
        local sunk = combat_protocol.is_sunk(combat)
        local activeKeys = {}

        local index = index_ships(areaObjects, selfId, reuseArea and self.shipIndex or nil)
        self.shipIndex = index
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
                local livePos = pivot and pivot.Position
                if not isSelf and pivot then
                    follow_remote_ship(visual, unit, pivot, object)
                elseif visual.hull then
                    detach_ship(visual)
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
                    activeKeys[key] = true
                    local hp = isSelf and (combat.hp or 500) or (object and object.hp) or 500
                    local maxHp = isSelf and (combat.maxHp or (object and object.maxHp)) or (object and object.maxHp)
                    if type(maxHp) ~= "number" or maxHp <= 0 then
                        maxHp = isSelf and 500 or math.max(500, hp)
                    end
                    local shieldUntil = isSelf and (combat.shieldUntil or (object and object.shieldUntil))
                        or (object and object.shieldUntil) or 0
                    if hp and not self.pendingTargets[voyageId] then
                        self.lastHp[voyageId] = hp
                    end
                    update_one_ship(
                        visual, position, hp, maxHp, shieldUntil,
                        serverNow, object ~= nil and not isSelf
                    )
                else
                    remove_ship_bar(visual)
                    ensure_ship_fx(visual, false, false)
                end
            end
        end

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

    local function update_damage_texts(serverNow)
        if #instance.floats == 0 then return end
        local alive, counts = {}, {}
        for _, item in ipairs(instance.floats) do
            local age = serverNow - item.startAt
            if age >= FLOAT_DURATION or age < 0 then
                destroy_scene_node(item.node)
            else
                alive[#alive + 1] = item
                counts[item.targetId] = (counts[item.targetId] or 0) + 1
            end
        end
        for _, item in ipairs(alive) do
            local slot = counts[item.targetId] - 1
            counts[item.targetId] = slot
            local progress = (serverNow - item.startAt) / FLOAT_DURATION
            local x = FLOAT_WIDTH / 2 + (slot % 2) * (SCENE_NODE_WIDTH + FLOAT_WIDTH)
            local y = FLOAT_HEIGHT * (0.5 + slot // 2 + progress)
            item.label.Position = Vector2.New(x, y)
            item.node.Opacity = 1 - progress
        end
        instance.floats = alive
    end

    local function flush_damage(self, serverNow)
        if #self.pendingDamage == 0 then return end
        local recent, liveCount = {}, 0
        for _, item in ipairs(self.floats) do
            local age = serverNow - item.startAt
            if age >= 0 and age < FLOAT_DURATION then
                liveCount = liveCount + 1
                if age < FLOAT_MERGE_SECONDS then recent[item.targetId] = item end
            end
        end
        local crowded = #self.pendingDamage + liveCount > INDIVIDUAL_FLOAT_LIMIT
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
        release_idle(serverNow)
        flush_damage(self, serverNow)
        apply_actions(self.replay:tick(serverNow))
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
                point.x = sample.point.x + offset.x
                point.y = sample.point.y + offset.y
                point.z = sample.point.z + offset.z
                local pivoted = pcall(pivot_projectile, item.root, point, sample.direction, up)
                local trailMoved = not item.trail or pcall(move_trail, item.trail, point)
                if pivoted and trailMoved then
                    item.movedAt = serverNow
                    self.stats.updatedProjectiles = self.stats.updatedProjectiles + 1
                end
            end
        end

        for unit, entry in pairs(self.effects) do
            if entry.expiresAt and serverNow >= entry.expiresAt then
                destroy_tracked_effect(unit)
            end
        end

        update_damage_texts(serverNow)
    end

    function instance:clear_presentation()
        for key in pairs(self.projectiles) do
            remove_projectile(self.projectiles[key].salvo.id, self.projectiles[key].index, true)
        end
        release_idle(math.huge)
        for key in pairs(self.shipVisuals) do remove_ship_visual(key) end
        self.shieldUntilById = {}
        for unit in pairs(self.effects) do
            destroy_tracked_effect(unit)
        end
        for _, item in ipairs(self.floats) do
            destroy_scene_node(item.node)
        end
        self.floats = {}
        self.pendingDamage = {}
        self.pendingTargets = {}
        for _, template in pairs(self.templates) do
            if template then
                destroy_unit(template)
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
        if self.destroyed then
            return
        end
        self:clear()
        self.destroyed = true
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
        local effectCount = 0
        for _, count in pairs(self.effectCounts) do effectCount = effectCount + count end
        local shieldCount, wakeCount = 0, 0
        for _, visual in pairs(self.shipVisuals) do
            if visual.barNode then
                barCount = barCount + 1
            end
            if visual.shieldFx then shieldCount = shieldCount + 1 end
            if visual.wakeFx then wakeCount = wakeCount + 1 end
        end
        return {
            idleCannon = idle.cannon.tail - idle.cannon.head + 1,
            idleTorpedo = idle.torpedo.tail - idle.torpedo.head + 1,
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
            activeEffectCount = effectCount,
            activeFloatCount = #self.floats,
            stats = self.stats,
        }
    end

    return instance
end

return combat_vfx
