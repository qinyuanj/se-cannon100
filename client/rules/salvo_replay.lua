local ballistics = require("common.domain.ballistics")
local ship_stats = require("common.domain.ship_stats")
local weapons = require("common.domain.weapons")
local manifest = require("common.assets.migrated_manifest")
local ship_appearance_resolver = require("client.rules.ship_appearance_resolver")

local salvo_replay = {}

local RETAIN_SECONDS = 30
local MAX_RETAINED_KEYS = 4096
local FRESH_MUZZLE_SECONDS = 0.2
local DIRECTION_INTERVAL_SECONDS = 0.05
local MIN_DIRECTION_LENGTH = 1e-6

local function finite_number(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function copy_position(point)
    return { x = point.x, y = point.y, z = point.z }
end

local function launch_weight(salvo, now)
    local duration = math.min(FRESH_MUZZLE_SECONDS, salvo.duration)
    if duration <= 0 then
        return 0
    end
    local weight = math.min(1, 1 - (now - salvo.firedAt) / duration)
    return weight > 0 and weight or 0
end

local function resolve_cannon_appearance(salvo, source)
    if salvo.weapon ~= "cannon" then return nil end
    local skin, forceSimplified
    if type(source) == "table" then
        skin = source.skin
        forceSimplified = source.forceSimplified == true
    elseif type(source) == "string" then
        skin = source
    end
    local baseKey = "ship_lv" .. tostring(salvo.hullTier)
    local requestedKey = type(skin) == "string" and skin ~= "" and skin or baseKey
    local plan = ship_appearance_resolver.resolve({
        shipKey = requestedKey,
        fallbackShipKey = baseKey,
        forceSimplified = forceSimplified,
    })
    if plan.adapterKind ~= ship_appearance_resolver.ADAPTER_KINDS.PRESET then
        return nil
    end
    return plan
end

-- ADR 0002/0003：预设外观按实际有效表现倍率展开炮列，弹道和鱼雷管沿用权威参数。
local function launch_shift(salvo, appearance)
    if not appearance then return nil end
    local baseEntry = manifest.get_entry("ship_lv" .. tostring(salvo.hullTier))
    if not baseEntry or not baseEntry.calibration or not baseEntry.calibration.muzzleOffset then return nil end
    local base = baseEntry.calibration.muzzleOffset
    local art = appearance.muzzleOffset
    local visualScale = appearance.scaleMultiplier or 1
    local columns = ship_stats.gun_columns(salvo.hullTier)
    local frontSpacing = ballistics.cannon_row_half_span(columns)
    local across = (math.abs(art.x) - base.x) * (salvo.side == "left" and -1 or 1)
    local along = art.z - base.z + frontSpacing * (visualScale - 1)
    local height = art.y - base.y
    if across == 0 and along == 0 and height == 0 then return nil end
    local yaw = math.rad(salvo.shipHeadingDeg or 0)
    local scale = salvo.scale or 1
    return {
        x = (across * math.cos(yaw) + along * math.sin(yaw)) * scale,
        y = height * scale,
        z = (along * math.cos(yaw) - across * math.sin(yaw)) * scale,
    }
end

function salvo_replay.projectile_offset(salvo, index, now)
    local ox, oy, oz = ballistics.projectile_offset(salvo, index)
    if salvo.weapon ~= "cannon" then
        return ox, oy, oz
    end
    local weight = launch_weight(salvo, now)
    if weight <= 0 then
        return ox, oy, oz
    end
    local factor = 1 + ((salvo.muzzleVisualScale or 1) - 1) * weight
    return ox * factor, oy * factor, oz * factor
end

local function apply_appearance(salvo, source)
    local appearance = resolve_cannon_appearance(salvo, source)
    salvo.launchShift = launch_shift(salvo, appearance)
    salvo.muzzleVisualScale = appearance and appearance.scaleMultiplier or 1
end

local function copy_salvo(salvo, source)
    local copy = {
        kind = "salvo",
        id = salvo.id,
        voyageId = salvo.voyageId,
        firedAt = salvo.firedAt,
        duration = salvo.duration,
        weapon = salvo.weapon,
        ammo = salvo.ammo,
        ammoId = salvo.ammoId,
        side = salvo.side,
        hullTier = salvo.hullTier,
        scale = salvo.scale or 1,
        shipHeadingDeg = salvo.shipHeadingDeg or 0,
        origin = copy_position(salvo.origin),
        target = copy_position(salvo.target),
        inFlight = {},
        radius = salvo.radius,
    }
    apply_appearance(copy, source)
    return copy
end

local function valid_salvo(salvo)
    if type(salvo) ~= "table" or type(salvo.id) ~= "string" or salvo.id == "" then
        return false
    end
    if not finite_number(salvo.firedAt) or not finite_number(salvo.duration) or salvo.duration <= 0 then
        return false
    end
    if not weapons.is_known(salvo.weapon) or not ship_stats.gun_columns(salvo.hullTier) then
        return false
    end
    if type(salvo.origin) ~= "table" or type(salvo.target) ~= "table"
        or type(salvo.inFlight) ~= "table" then
        return false
    end
    return type(salvo.origin.x) == "number" and type(salvo.origin.y) == "number"
        and type(salvo.origin.z) == "number" and type(salvo.target.x) == "number"
        and type(salvo.target.y) == "number" and type(salvo.target.z) == "number"
end

local function shot_key(salvoId, index)
    return tostring(salvoId) .. ":" .. tostring(index)
end

local function target_key(hit)
    if hit.targetVoyageId ~= nil then
        return tostring(hit.targetVoyageId)
    end
    if hit.position and type(hit.position.x) == "number" then
        return string.format("%.2f,%.2f,%.2f", hit.position.x, hit.position.y or 0, hit.position.z)
    end
    return "unknown"
end

local function new_retention()
    local retained = {
        values = {},
        head = nil,
        tail = nil,
        count = 0,
        lastNow = nil,
    }

    local function pop_oldest(self)
        local node = self.head
        if not node then
            return
        end
        self.head = node.next
        if not self.head then
            self.tail = nil
        end
        self.values[node.key] = nil
        self.count = self.count - 1
    end

    function retained:remember(key, value, now)
        if self.values[key] ~= nil then
            return
        end
        if self.lastNow == nil or now > self.lastNow then
            self.lastNow = now
        end
        self.values[key] = value
        local node = { key = key, expiresAt = self.lastNow + RETAIN_SECONDS, next = nil }
        if self.tail then
            self.tail.next = node
        else
            self.head = node
        end
        self.tail = node
        self.count = self.count + 1
        if self.count > MAX_RETAINED_KEYS then
            pop_oldest(self)
        end
    end

    function retained:prune(now)
        if self.lastNow == nil or now > self.lastNow then
            self.lastNow = now
        end
        while self.head and now > self.head.expiresAt do
            pop_oldest(self)
        end
    end

    function retained:clear()
        self.values = {}
        self.head = nil
        self.tail = nil
        self.count = 0
        self.lastNow = nil
    end

    return retained
end

local function visual_point(salvo, now)
    local point = ballistics.sample(salvo, 1, now)
    local shift = salvo.launchShift
    if shift then
        local weight = launch_weight(salvo, now)
        if weight > 0 then
            point.x = point.x + shift.x * weight
            point.y = point.y + shift.y * weight
            point.z = point.z + shift.z * weight
        end
    end
    return point
end

-- 同轮弹体共享表现近似朝向；离膛窗内逐发收缩到权威炮列偏移，脱离窗口后恢复平行飞行。
function salvo_replay.sample_motion(salvo, now)
    local point = visual_point(salvo, now)
    local before = visual_point(salvo, math.max(salvo.firedAt, now - DIRECTION_INTERVAL_SECONDS))
    local dx, dy, dz = point.x - before.x, point.y - before.y, point.z - before.z
    local length = math.sqrt(dx * dx + dy * dy + dz * dz)
    if length <= MIN_DIRECTION_LENGTH then
        dx, dy, dz = salvo.target.x - salvo.origin.x, 0, salvo.target.z - salvo.origin.z
        length = math.sqrt(dx * dx + dz * dz)
        if length == 0 then
            return point, { x = 0, y = 0, z = 1 }
        end
    end
    return point, { x = dx / length, y = dy / length, z = dz / length }
end

function salvo_replay.new()
    local finishedCache = new_retention()
    local impactedCache = new_retention()
    local feedbackCache = new_retention()
    local muzzleCache = new_retention()
    local sinkCache = new_retention()
    local instance = {
        entries = {},
        finished = finishedCache.values,
        impacted = impactedCache.values,
        hitFeedback = feedbackCache.values,
        muzzlePlayed = muzzleCache.values,
    }

    local function prune(now)
        finishedCache:prune(now)
        impactedCache:prune(now)
        feedbackCache:prune(now)
        muzzleCache:prune(now)
        sinkCache:prune(now)
    end

    local function spawn_action(entry, index, now, sample, direction, progress)
        local salvo = entry.salvo
        local ox, oy, oz = salvo_replay.projectile_offset(salvo, index, now)
        entry.shots[index] = true
        return {
            type = "spawn_projectile",
            salvo = salvo,
            salvoId = salvo.id,
            index = index,
            position = { x = sample.x + ox, y = sample.y + oy, z = sample.z + oz },
            direction = direction,
            progress = progress,
            offset = { x = ox, y = oy, z = oz },
            now = now,
        }
    end

    local function remove_shot(entry, index, now, markFinished)
        local removed = entry.shots[index] ~= nil
        if removed then
            entry.shots[index] = nil
        end
        if markFinished then
            finishedCache:remember(shot_key(entry.salvo.id, index), true, now)
        end
        if not removed then
            return nil
        end
        return {
            type = "remove_projectile",
            salvoId = entry.salvo.id,
            index = index,
        }
    end

    local function remove_remaining(entry, now, finished, actions)
        for index = 1, entry.shotCount do
            if entry.shots[index] then
                actions[#actions + 1] = remove_shot(entry, index, now, finished)
            end
        end
    end

    local function unchanged(entry, inFlight, now)
        if not entry or not entry.seenInArea or type(inFlight) ~= "table" then
            return false
        end
        local salvo = entry.salvo
        if now >= salvo.firedAt + salvo.duration then
            return next(entry.shots) == nil
        end
        local previous = salvo.inFlight
        if #previous ~= #inFlight then return false end
        for i = 1, #previous do
            if previous[i] ~= inFlight[i] then return false end
        end
        return true
    end

    local function reconcile_flight_indices(entry, inFlight, now, actions, initial)
        local flightSet = {}
        for _, index in ipairs(inFlight) do
            flightSet[index] = true
        end
        local salvo = entry.salvo
        local deadline = salvo.firedAt + salvo.duration
        local nextFlight = initial and salvo.inFlight or {}
        for index = 1, entry.shotCount do
            if not flightSet[index] or now >= deadline then
                local action = remove_shot(entry, index, now, true)
                if action then
                    actions[#actions + 1] = action
                end
            elseif entry.shots[index] or (initial and not finishedCache.values[shot_key(salvo.id, index)]) then
                nextFlight[#nextFlight + 1] = index
            end
        end
        salvo.inFlight = nextFlight
    end

    local function observe(salvo, now, fromArea, actions, appearanceSource)
        if not valid_salvo(salvo) then return end
        local entry = instance.entries[salvo.id]
        local initial = entry == nil
        if initial then
            entry = {
                salvo = copy_salvo(salvo, appearanceSource),
                shots = {},
                seenInArea = fromArea == true,
                shotCount = weapons.shot_count(salvo.weapon, salvo.hullTier),
            }
            instance.entries[salvo.id] = entry
            if now - salvo.firedAt <= FRESH_MUZZLE_SECONDS and now - salvo.firedAt >= -0.2
                and muzzleCache.values[salvo.id] == nil then
                muzzleCache:remember(salvo.id, salvo.firedAt, now)
                if entry.salvo.weapon == "cannon" then
                    actions[#actions + 1] = {
                        type = "muzzle",
                        salvo = entry.salvo,
                        position = visual_point(entry.salvo, salvo.firedAt),
                    }
                elseif entry.salvo.weapon == "torpedo" then
                    local origin = entry.salvo.origin
                    actions[#actions + 1] = {
                        type = "torpedo_launch",
                        salvo = entry.salvo,
                        position = { x = origin.x, y = 0.12, z = origin.z },
                    }
                end
            end
        elseif fromArea then
            entry.seenInArea = true
        end

        reconcile_flight_indices(entry, salvo.inFlight, now, actions, initial)
        if not initial then return end
        if #entry.salvo.inFlight == 0 then return end
        local point, direction = salvo_replay.sample_motion(entry.salvo, now)
        local progress = math.min(1, math.max(0, now - salvo.firedAt) / salvo.duration)
        for _, index in ipairs(entry.salvo.inFlight) do
            actions[#actions + 1] = spawn_action(entry, index, now, point, direction, progress)
        end
    end

    function instance:observe_salvo(salvo, now, fromArea, appearanceSource)
        local _ = self
        local actions = {}
        observe(salvo, now, fromArea, actions, appearanceSource)
        return actions
    end

    function instance:refresh_ship_appearance(voyageId, appearanceSource)
        for _, entry in pairs(self.entries) do
            if entry.salvo.voyageId == voyageId then
                apply_appearance(entry.salvo, appearanceSource)
            end
        end
    end

    function instance:reconcile_area(objects, now, appearances)
        local actions = {}
        local salvosById, sources = {}, {}
        for _, object in pairs(objects or {}) do
            if type(object) == "table" and object.kind == "salvo" and type(object.id) == "string" then
                salvosById[object.id] = object
            elseif type(object) == "table" and object.kind == "ship" then
                local voyageId = object.voyageId or object.id
                if voyageId then
                    sources[voyageId] = (type(appearances) == "table" and appearances[voyageId])
                        or { skin = object.skin }
                end
            end
        end
        if type(appearances) == "table" then
            for voyageId, source in pairs(appearances) do
                sources[voyageId] = source
            end
        end
        local changedIds = {}
        for id, salvo in pairs(salvosById) do
            if not unchanged(self.entries[id], salvo.inFlight, now) then
                changedIds[#changedIds + 1] = id
            end
        end
        table.sort(changedIds)
        for _, id in ipairs(changedIds) do
            local salvo = salvosById[id]
            observe(salvo, now, true, actions, sources[salvo.voyageId])
        end
        local removedIds = {}
        for id, entry in pairs(self.entries) do
            if entry.seenInArea and not salvosById[id] then
                removedIds[#removedIds + 1] = id
            end
        end
        table.sort(removedIds)
        for _, id in ipairs(removedIds) do
            local entry = self.entries[id]
            local expired = now >= entry.salvo.firedAt + entry.salvo.duration
            remove_remaining(entry, now, expired, actions)
            self.entries[id] = nil
        end
        return actions
    end

    function instance:impact(hit, now)
        local actions = {}
        if type(hit) ~= "table" or type(hit.salvoId) ~= "string" then
            return actions, false
        end
        local index = hit.shotIndex
        if type(index) ~= "number" or index < 1 then
            return actions, false
        end
        local key = shot_key(hit.salvoId, index)
        local feedbackKey = key .. ":" .. target_key(hit)
        local duplicate = feedbackCache.values[feedbackKey] ~= nil
        local entry = self.entries[hit.salvoId]
        if entry and entry.shots[index] then
            local action = remove_shot(entry, index, now, true)
            if action then
                actions[#actions + 1] = action
            end
        else
            finishedCache:remember(key, true, now)
        end

        if impactedCache.values[key] == nil then
            impactedCache:remember(key, true, now)
            local salvo = entry and entry.salvo
            actions[#actions + 1] = {
                type = "impact",
                hit = hit,
                voyageId = salvo and salvo.voyageId or hit.voyageId,
                weapon = salvo and salvo.weapon or hit.weapon,
                ammo = salvo and salvo.ammo or hit.ammo,
                ammoId = salvo and salvo.ammoId or hit.ammoId,
                radius = salvo and salvo.radius or hit.radius,
            }
        end

        if not duplicate then
            feedbackCache:remember(feedbackKey, true, now)
            if hit.targetVoyageId ~= nil or type(hit.hp) == "number" then
                actions[#actions + 1] = { type = "damage_feedback", hit = hit }
            end
        end
        if hit.deathId and not sinkCache.values[hit.deathId] then
            sinkCache:remember(hit.deathId, true, now)
            actions[#actions + 1] = {
                type = "sink",
                hit = hit,
                voyageId = entry and entry.salvo.voyageId or hit.voyageId,
                radius = entry and entry.salvo.radius or hit.radius,
                ammo = entry and entry.salvo.ammo or hit.ammo,
            }
        end
        return actions, duplicate
    end

    function instance:tick(now)
        prune(now)
        local actions = {}
        local ids = {}
        for id, entry in pairs(self.entries) do
            if now >= entry.salvo.firedAt + entry.salvo.duration then
                ids[#ids + 1] = id
            end
        end
        table.sort(ids)
        for _, id in ipairs(ids) do
            local entry = instance.entries[id]
            local deadline = entry.salvo.firedAt + entry.salvo.duration
            if next(entry.shots) then
                remove_remaining(entry, now, true, actions)
            end
            if now >= deadline + 0.5 then
                self.entries[id] = nil
            end
        end
        return actions
    end

    function instance:reset()
        self.entries = {}
        finishedCache:clear()
        impactedCache:clear()
        feedbackCache:clear()
        muzzleCache:clear()
        sinkCache:clear()
        self.finished = finishedCache.values
        self.impacted = impactedCache.values
        self.hitFeedback = feedbackCache.values
        self.muzzlePlayed = muzzleCache.values
    end

    function instance:clear_active()
        self.entries = {}
    end

    function instance:count_active()
        local count = 0
        for _, entry in pairs(self.entries) do
            for _ in pairs(entry.shots) do
                count = count + 1
            end
        end
        return count
    end

    return instance
end

return salvo_replay
