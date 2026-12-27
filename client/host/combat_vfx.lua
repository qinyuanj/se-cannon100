-- 战斗 3D 表现、附近舰船头顶血条、护盾/尾迹与伤害飘字。所有节点均显式回收。

local constants = require("common.m0.constants")
local official_catalog = require("common.assets.official_catalog")
local migrated_manifest = require("common.assets.migrated_manifest")
local combat_view = require("client.rules.combat_view")
local salvo_replay = require("client.rules.salvo_replay")

local combat_vfx = {}

local HP_BAR_IMAGE = "official://image/30007"
local HP_BG_IMAGE = "official://image/30008"
local SCENE_NODE_WIDTH = 128
local SCENE_NODE_HEIGHT = 30
local MAX_HP_DISTANCE = 105
local FLOAT_DURATION = 1.1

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

local function find_world_unit(world, name)
    if not name or name == "" then
        return nil
    end
    local direct = safe_call(function()
        return world:FindFirstChild(name)
    end)
    if direct then
        return direct
    end
    local descendants = safe_call(function()
        return world:GetDescendants()
    end)
    for _, unit in ipairs(descendants or {}) do
        local unitName = safe_call(function()
            return unit.Name
        end)
        if unitName == name then
            return unit
        end
    end
    return nil
end

local function unit_position(unit)
    if not unit then
        return nil
    end
    local pivot = safe_call(function()
        return unit:GetPivot()
    end)
    if pivot and pivot.Position then
        return { x = pivot.Position.x, y = pivot.Position.y, z = pivot.Position.z }
    end
    local pos = safe_call(function()
        return unit.Position
    end)
    if pos then
        return { x = pos.x, y = pos.y, z = pos.z }
    end
    return nil
end

local function orientation_cframe(position, direction)
    if type(CFrame) ~= "table" then
        return nil
    end
    local p = vector3(position)
    local d = vector3(direction or { x = 0, y = 0, z = 1 })
    if d.Magnitude ~= nil and d.Magnitude < 0.001 then
        d = Vector3.New(0, 0, 1)
    end
    local ok, cf = pcall(CFrame.LookAlong, p, d, Vector3.New(0, 1, 0))
    if ok then
        return cf
    end
    return CFrame.New(p)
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

function combat_vfx.new(deps)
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
        effects = {},
        floats = {},
        hitTargetSeen = {},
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
        local uri = uri_for(key)
        if not uri or not instance.soundService then
            return
        end
        local minGap = key == "sfx_cannon_hit" and 0.05 or 0.08
        if instance.lastSoundAt[key] and now - instance.lastSoundAt[key] < minGap then
            return
        end
        instance.lastSoundAt[key] = now
        safe_call(function()
            instance.soundService:PlayLocalSound(uri, volume or 50, 1)
        end)
    end

    local function spawn_effect(key, position, scale, duration, yawRad)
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
            local q = rawget(_G, "Quaternion")
            if yawRad and q and q.FromEulerAngles then
                fx.Rotation = q.FromEulerAngles(0, yawRad, 0)
            end
        end)
        instance.effects[#instance.effects + 1] = {
            unit = fx,
            expiresAt = duration and (instance.currentNow or 0) + duration or nil,
        }
        return fx
    end

    local function destroy_tracked_effect(unit)
        if not unit then
            return
        end
        for index = #instance.effects, 1, -1 do
            if instance.effects[index].unit == unit then
                table.remove(instance.effects, index)
            end
        end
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
        local shield = create_eui(instance.world, "EUITextLabel", {
            Name = "label_护盾",
            Text = "护盾",
            FontSize = 12,
            TextColor = Color.New(110, 210, 255, 255),
            Anchor = Vector2.New(0.5, 0),
            Position = Vector2.New(width / 2 + 6, 18),
            Size = Vector2.New(width, 14),
            Visible = false,
            TouchEnabled = false,
        })
        if bg then bg.Parent = node end
        if fill then fill.Parent = node end
        if shield then shield.Parent = node end
        return fill, shield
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

    local function ensure_ship_bar(visual, hp, maxHp)
        if visual.barNode then
            return true
        end
        local node = create_scene_node(visual.lastPos or { x = 0, y = 2, z = 0 }, "hud_舰船血条", SCENE_NODE_WIDTH, SCENE_NODE_HEIGHT)
        if not node then
            return false
        end
        local fill, shieldLabel = make_bar_nodes(
            node, 116, Color.New(95, 210, 125, 255)
        )
        if not fill or not shieldLabel then
            destroy_scene_node(node)
            return false
        end
        visual.barNode = node
        visual.hpBar = fill
        visual.shieldLabel = shieldLabel
        visual.hpMaxSeen = maxHp
        visual.lastHp = hp
        return true
    end

    local function remove_ship_bar(visual)
        destroy_scene_node(visual.barNode)
        visual.barNode = nil
        visual.hpBar = nil
        visual.shieldLabel = nil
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
        remove_ship_bar(visual)
        destroy_tracked_effect(visual.shieldFx)
        destroy_tracked_effect(visual.wakeFx)
        instance.shipVisuals[key] = nil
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

    local function create_projectile(action)
        local salvo = action.salvo
        local key = action.salvoId .. ":" .. tostring(action.index)
        if instance.projectiles[key] then
            return
        end
        local template = template_for(salvo.weapon)
        local root
        if template then
            root = safe_call(function()
                return template:Clone()
            end)
        else
            root = create_eui(instance.world, "RenderUnit", {
                Name = next_name("projectile"),
                RenderMeshId = FALLBACK_MESH[salvo.weapon] or FALLBACK_MESH.cannon,
                Position = vector3(action.position),
            })
        end
        if not root then
            return
        end
        disable_collision_tree(root)
        safe_call(function()
            root.Name = "弹体_" .. tostring(salvo.weapon) .. "_" .. tostring(action.index)
            root.ModelVisible = true
            root.Parent = instance.world
            local cf = orientation_cframe(action.position, action.direction)
            if cf then
                root:PivotTo(cf)
            end
        end)
        local trail = nil
        if salvo.weapon == "torpedo" then
            trail = spawn_effect("vfx_torpedo_trail", action.position, 0.9, nil)
        end
        instance.projectiles[key] = {
            root = root,
            trail = trail,
            salvo = salvo,
            index = action.index,
            position = action.position,
        }
        instance.stats.spawnedProjectiles = instance.stats.spawnedProjectiles + 1
    end

    local function remove_projectile(salvoId, index)
        local key = tostring(salvoId) .. ":" .. tostring(index)
        local item = instance.projectiles[key]
        if not item then
            return false
        end
        destroy_unit(item.root)
        destroy_tracked_effect(item.trail)
        instance.projectiles[key] = nil
        instance.stats.removedProjectiles = instance.stats.removedProjectiles + 1
        return true
    end

    local function apply_actions(actions)
        for _, action in ipairs(actions or {}) do
            if action.type == "spawn_projectile" then
                create_projectile(action)
            elseif action.type == "remove_projectile" then
                remove_projectile(action.salvoId, action.index)
            elseif action.type == "muzzle" then
                spawn_effect("vfx_muzzle_flash", action.position, 1.5, 0.35)
                play_sound("sfx_cannon_fire", 55)
                instance.stats.muzzleFlashes = instance.stats.muzzleFlashes + 1
            elseif action.type == "impact" then
                local hit = action.hit
                local pos = hit.position or { x = 0, y = 0, z = 0 }
                local shielded = false
                local targetId = hit.targetVoyageId
                if targetId and (instance.shieldUntilById[targetId] or 0) > (instance.currentNow or 0) then
                    shielded = true
                end
                if shielded then
                    spawn_effect("vfx_shield", pos, 1.6, 0.5)
                    instance.stats.shieldRipples = instance.stats.shieldRipples + 1
                elseif targetId ~= nil then
                    spawn_effect("vfx_hit_explosion", pos, 1.5, 0.8)
                    play_sound("sfx_cannon_hit", 48)
                    instance.stats.impacts = instance.stats.impacts + 1
                else
                    spawn_effect("vfx_water_splash", pos, 1.4, 0.9)
                    play_sound("sfx_cannon_hit", 32)
                    instance.stats.waterSplashes = instance.stats.waterSplashes + 1
                end
            end
        end
    end

    function instance:_apply_impact(hit, serverNow, emitFeedback)
        self.currentNow = serverNow
        local targetId = hit.targetVoyageId
        local hpBefore = targetId and self.lastHp[targetId] or nil
        local hpAfter = type(hit.hp) == "number" and hit.hp or nil
        local actions = self.replay:impact(hit, serverNow)
        apply_actions(actions)
        if emitFeedback then
            for _, action in ipairs(actions) do
                if action.type == "damage_feedback" then
                    local damageTarget = action.hit.targetVoyageId
                    self.pendingDamage[#self.pendingDamage + 1] = action.hit
                    if damageTarget then
                        self.pendingTargets[damageTarget] = true
                    end
                end
            end
        elseif targetId and hpBefore and hpAfter then
            self.lastHp[targetId] = hpAfter
        end
        if hit.deathId then
            local sinkKey = tostring(hit.deathId)
            if not self.sunkIds then
                self.sunkIds = {}
            end
            if not self.sunkIds[sinkKey] then
                self.sunkIds[sinkKey] = true
                play_sound("sfx_ship_sink", 65)
                local pos = hit.position or { x = 0, y = 0, z = 0 }
                spawn_effect("vfx_water_splash", { x = pos.x, y = pos.y, z = pos.z }, 2.4, 1.4)
                self.stats.sinkSounds = self.stats.sinkSounds + 1
            end
        end
    end

    function instance:_spawn_damage_text(position, text, isShield)
        local node = create_scene_node(
            { x = position.x, y = (position.y or 0) + 2.2, z = position.z },
            next_name("float_damage"), 150, 36
        )
        if not node then
            return
        end
        local label = create_eui(self.world, "EUITextLabel", {
            Name = "label_伤害飘字",
            Text = text,
            FontSize = 24,
            TextColor = isShield and Color.New(110, 215, 255, 255) or Color.New(255, 220, 90, 255),
            Anchor = Vector2.New(0.5, 0.5),
            Position = Vector2.New(75, 18),
            Size = Vector2.New(150, 32),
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
            base = { x = position.x, y = (position.y or 0) + 2.2, z = position.z },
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
        local feedbackKey = tostring(hit.salvoId) .. ":" .. tostring(hit.shotIndex)
            .. ":" .. tostring(hit.targetVoyageId or "none")
        local wasSeen = self.hitTargetSeen[feedbackKey]
        self.hitTargetSeen[feedbackKey] = true
        self:_apply_impact(hit, serverNow, true)
        if wasSeen then
            self.stats.duplicateHitsIgnored = self.stats.duplicateHitsIgnored + 1
        end
    end

    local function find_ship_unit(shipPresentation, voyageId, isSelf)
        if isSelf and shipPresentation and shipPresentation.get_bound_ship_unit then
            local unit = safe_call(function()
                return shipPresentation:get_bound_ship_unit()
            end)
            if unit then
                return unit
            end
        end
        return find_world_unit(instance.world, constants.SHIP_UNIT_NAME_PREFIX .. tostring(voyageId))
    end

    local function update_one_ship(visual, position, hp, maxHp, shieldUntil, yawRad, serverNow, showBar)
        visual.lastPos = position
        visual.shieldUntil = shieldUntil or 0
        if visual.voyageId then
            instance.shieldUntilById[visual.voyageId] = shieldUntil or 0
        end
        if visual.prevPos and serverNow > (visual.prevAt or serverNow) then
            local dt = serverNow - visual.prevAt
            local dx, dz = position.x - visual.prevPos.x, position.z - visual.prevPos.z
            visual.speed = math.sqrt(dx * dx + dz * dz) / dt
        else
            visual.speed = 0
        end
        visual.prevPos = { x = position.x, y = position.y, z = position.z }
        visual.prevAt = serverNow

        if showBar then
            ensure_ship_bar(visual, hp, maxHp)
        else
            remove_ship_bar(visual)
        end
        if visual.barNode then
            safe_call(function()
                visual.barNode.Position = Vector3.New(position.x, position.y + 3.1, position.z)
            end)
            if visual.hpBar and maxHp > 0 then
                local percent = math.max(0, math.min(100, hp / maxHp * 100))
                safe_call(function()
                    visual.hpBar.Percent = percent
                end)
            end
            if visual.shieldLabel then
                safe_call(function()
                    visual.shieldLabel.Visible = shieldUntil > serverNow
                    if shieldUntil > serverNow then
                        visual.shieldLabel.Text = string.format("护盾 %.0fs", math.max(0, shieldUntil - serverNow))
                    end
                end)
            end
        end

        ensure_ship_fx(visual, shieldUntil > serverNow, visual.speed > 0.9)
        if visual.wakeFx then
            local backX = -math.sin(yawRad or 0) * 2.6
            local backZ = -math.cos(yawRad or 0) * 2.6
            safe_call(function()
                visual.wakeFx.Position = Vector3.New(position.x + backX, position.y + 0.05, position.z + backZ)
                local q = rawget(_G, "Quaternion")
                if q and q.FromEulerAngles then
                    visual.wakeFx.Rotation = q.FromEulerAngles(0, yawRad or 0, 0)
                end
            end)
        end
        if shieldUntil > serverNow and visual.shieldFx then
            safe_call(function()
                visual.shieldFx.Position = Vector3.New(position.x, position.y + 0.8, position.z)
            end)
        end
    end

    function instance:update_ships(areaObjects, snapshot, shipPresentation, serverNow)
        if self.destroyed then
            return
        end
        self.currentNow = serverNow
        snapshot = snapshot or {}
        local combat = snapshot.combat or {}
        local selfId = combat.voyageId or (snapshot.voyage and snapshot.voyage.voyageId)
        local activeKeys = {}

        local shipIds = {}
        local seenShipIds = {}
        for _, object in pairs(areaObjects or {}) do
            local id = type(object) == "table" and object.kind == "ship" and (object.voyageId or object.id) or nil
            if id and not seenShipIds[id] then
                seenShipIds[id] = true
                shipIds[#shipIds + 1] = id
            end
        end
        if selfId and not seenShipIds[selfId] then
            shipIds[#shipIds + 1] = selfId
        end
        table.sort(shipIds)

        local areaById = {}
        for _, object in pairs(areaObjects or {}) do
            if type(object) == "table" and object.kind == "ship" then
                areaById[object.voyageId or object.id] = object
            end
        end

        for _, voyageId in ipairs(shipIds) do
            local object = areaById[voyageId]
            local isSelf = selfId ~= nil and voyageId == selfId
            local unit = find_ship_unit(shipPresentation, voyageId, isSelf)
            local livePos = unit_position(unit)
            local key = tostring(voyageId)
            local visual = self.shipVisuals[key]
            if not visual then
                visual = { voyageId = voyageId, lastPos = nil }
                self.shipVisuals[key] = visual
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
                local headingDeg = isSelf and snapshot.shipHeadingDeg or (object and object.headingDeg) or 0
                if visual.speed and visual.speed > 0.2 and visual.prevPos then
                    -- 航向优先使用位移方向生成尾迹，船头朝向不影响尾迹位置。
                    local prev = visual.lastPositionForHeading or position
                    local dx, dz = position.x - prev.x, position.z - prev.z
                    if dx * dx + dz * dz > 1e-4 then
                        visual.headingYaw = math.atan(dx, dz)
                    end
                end
                visual.lastPositionForHeading = { x = position.x, y = position.y, z = position.z }
                local yawRad = visual.headingYaw or math.rad(headingDeg)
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
                    yawRad, serverNow, object ~= nil and not isSelf
                )
            else
                remove_ship_bar(visual)
                ensure_ship_fx(visual, false, false)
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

    function instance:update(serverNow)
        if self.destroyed then
            return
        end
        self.currentNow = serverNow
        for _, hit in ipairs(self.pendingDamage) do
            local targetId = hit.targetVoyageId
            local hpBefore = targetId and self.lastHp[targetId] or nil
            local hpAfter = type(hit.hp) == "number" and hit.hp or nil
            if targetId and hpBefore and hpAfter and hpAfter < hpBefore then
                local pos = hit.position or { x = 0, y = 1, z = 0 }
                self:_spawn_damage_text(pos, string.format("-%d", math.floor(hpBefore - hpAfter + 0.5)), false)
            end
            if targetId and hpAfter then
                self.lastHp[targetId] = hpAfter
            end
        end
        self.pendingDamage = {}
        self.pendingTargets = {}
        apply_actions(self.replay:tick(serverNow))
        for _, item in pairs(self.projectiles) do
            local point = combat_view.projectile_pose(item.salvo, item.index, serverNow)
            if point then
                item.position = point
                local before = combat_view.projectile_pose(
                    item.salvo, item.index, math.max(item.salvo.firedAt, serverNow - 0.05)
                )
                local dir = { x = point.x - before.x, y = point.y - before.y, z = point.z - before.z }
                safe_call(function()
                    local cf = orientation_cframe(point, dir)
                    if cf then
                        item.root:PivotTo(cf)
                    end
                end)
                if item.trail then
                    safe_call(function()
                        item.trail.Position = vector3(point)
                    end)
                end
            end
        end

        local aliveEffects = {}
        for _, entry in ipairs(self.effects) do
            if entry.expiresAt and serverNow >= entry.expiresAt then
                destroy_unit(entry.unit)
            else
                aliveEffects[#aliveEffects + 1] = entry
            end
        end
        self.effects = aliveEffects

        local aliveFloats = {}
        for _, item in ipairs(self.floats) do
            local age = serverNow - item.startAt
            if age >= FLOAT_DURATION or age < 0 then
                destroy_scene_node(item.node)
            else
                safe_call(function()
                    item.node.Position = Vector3.New(item.base.x, item.base.y + age * 1.8, item.base.z)
                    item.node.Opacity = math.max(0, 1 - age / FLOAT_DURATION)
                end)
                aliveFloats[#aliveFloats + 1] = item
            end
        end
        self.floats = aliveFloats
    end

    function instance:clear()
        for key in pairs(self.projectiles) do
            remove_projectile(self.projectiles[key].salvo.id, self.projectiles[key].index)
        end
        for _, visual in pairs(self.shipVisuals) do
            remove_ship_bar(visual)
            destroy_tracked_effect(visual.shieldFx)
            destroy_tracked_effect(visual.wakeFx)
        end
        self.shipVisuals = {}
        self.shieldUntilById = {}
        for _, entry in ipairs(self.effects) do
            destroy_unit(entry.unit)
        end
        self.effects = {}
        for _, item in ipairs(self.floats) do
            destroy_scene_node(item.node)
        end
        self.floats = {}
        self.hitTargetSeen = {}
        self.pendingDamage = {}
        self.pendingTargets = {}
        for _, template in pairs(self.templates) do
            if template then
                destroy_unit(template)
            end
        end
        self.templates = {}
        self.lastHp = {}
        self.sunkIds = {}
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
        local shieldCount, wakeCount = 0, 0
        for _, visual in pairs(self.shipVisuals) do
            if visual.barNode then
                barCount = barCount + 1
            end
            if visual.shieldFx then shieldCount = shieldCount + 1 end
            if visual.wakeFx then wakeCount = wakeCount + 1 end
        end
        return {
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
            activeEffectCount = #self.effects,
            activeFloatCount = #self.floats,
            stats = self.stats,
        }
    end

    return instance
end

return combat_vfx
