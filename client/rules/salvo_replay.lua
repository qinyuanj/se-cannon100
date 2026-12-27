-- 按服务端时间回放的齐射状态机：处理迟到补现、部分终止、去重命中与出视距清理。

local ballistics = require("common.m1.ballistics")
local weapons = require("common.m1.weapons")

local salvo_replay = {}

local RETAIN_SECONDS = 30
local MAX_RETAINED_KEYS = 4096
local FRESH_MUZZLE_SECONDS = 0.2

local function finite_number(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function copy_position(point)
    return { x = point.x, y = point.y, z = point.z }
end

local function normalize_flight(values)
    local indices = {}
    local present = {}
    for _, index in ipairs(values or {}) do
        if type(index) == "number" and index >= 1 and index % 1 == 0 and not present[index] then
            present[index] = true
            indices[#indices + 1] = index
        end
    end
    table.sort(indices)
    return indices, present, indices[#indices] or 0
end

local function copy_salvo(salvo)
    local flight = normalize_flight(salvo.inFlight)
    return {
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
        inFlight = flight,
        radius = salvo.radius,
    }
end

local function valid_salvo(salvo)
    if type(salvo) ~= "table" or type(salvo.id) ~= "string" or salvo.id == "" then
        return false
    end
    if not finite_number(salvo.firedAt) or not finite_number(salvo.duration) or salvo.duration <= 0 then
        return false
    end
    if salvo.weapon ~= "cannon" and salvo.weapon ~= "torpedo" then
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

local function declared_shot_count(salvo)
    local tier = salvo.hullTier
    if not finite_number(tier) or tier < 1 or tier % 1 ~= 0 then
        return 0
    end
    local ok, count = pcall(weapons.shot_count, salvo.weapon, tier)
    if ok and finite_number(count) and count >= 1 then
        return math.floor(count)
    end
    return 0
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

function salvo_replay.new()
    local finishedCache = new_retention()
    local impactedCache = new_retention()
    local feedbackCache = new_retention()
    local muzzleCache = new_retention()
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
    end

    local function spawn_action(entry, index, now)
        local salvo = entry.salvo
        local sample = ballistics.sample(salvo, index, now)
        local elapsed = math.max(0, now - salvo.firedAt)
        local progress = math.min(1, elapsed / salvo.duration)
        local ox, oy, oz = ballistics.projectile_offset(salvo, index)
        local before = ballistics.sample(salvo, index, math.max(salvo.firedAt, now - 0.05))
        local dx, dy, dz = sample.x - before.x, sample.y - before.y, sample.z - before.z
        local directionLength = math.sqrt(dx * dx + dy * dy + dz * dz)
        if directionLength > 1e-6 then
            dx, dy, dz = dx / directionLength, dy / directionLength, dz / directionLength
        else
            local tx, tz = salvo.target.x - salvo.origin.x, salvo.target.z - salvo.origin.z
            local horizontal = math.sqrt(tx * tx + tz * tz)
            dx, dy, dz = horizontal > 0 and tx / horizontal or 0, 0, horizontal > 0 and tz / horizontal or 1
        end
        entry.shots[index] = true
        return {
            type = "spawn_projectile",
            salvo = salvo,
            salvoId = salvo.id,
            index = index,
            position = { x = sample.x, y = sample.y, z = sample.z },
            direction = { x = dx, y = dy, z = dz },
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

    local function drop_entry(salvoId, now, markRemainingFinished)
        local entry = instance.entries[salvoId]
        if not entry then
            return {}
        end
        instance.entries[salvoId] = nil
        local actions = {}
        local indices = {}
        for index in pairs(entry.shots) do
            indices[#indices + 1] = index
        end
        table.sort(indices)
        for _, index in ipairs(indices) do
            local action = remove_shot(entry, index, now, markRemainingFinished)
            if action then
                actions[#actions + 1] = action
            end
        end
        return actions
    end

    local function observe(salvo, now, fromArea)
        if not valid_salvo(salvo) then
            return {}
        end
        local actions = {}
        local entry = instance.entries[salvo.id]
        if entry == nil then
            entry = {
                salvo = copy_salvo(salvo),
                shots = {},
                seenInArea = fromArea == true,
                maxShotIndex = declared_shot_count(salvo),
            }
            instance.entries[salvo.id] = entry
            if now - salvo.firedAt <= FRESH_MUZZLE_SECONDS and now - salvo.firedAt >= -0.2
                and muzzleCache.values[salvo.id] == nil then
                muzzleCache:remember(salvo.id, salvo.firedAt, now)
                actions[#actions + 1] = {
                    type = "muzzle",
                    salvo = entry.salvo,
                    position = copy_position(salvo.origin),
                }
            end
        elseif fromArea then
            entry.seenInArea = true
        end

        local flight, flightSet, maxFlightIndex = normalize_flight(salvo.inFlight)
        if maxFlightIndex > entry.maxShotIndex then
            entry.maxShotIndex = maxFlightIndex
        end
        for index = 1, entry.maxShotIndex do
            if not flightSet[index] then
                finishedCache:remember(shot_key(salvo.id, index), true, now)
            end
        end

        local existing = {}
        for index in pairs(entry.shots) do
            existing[#existing + 1] = index
        end
        table.sort(existing)
        for _, index in ipairs(existing) do
            if not flightSet[index] then
                local action = remove_shot(entry, index, now, true)
                if action then
                    actions[#actions + 1] = action
                end
            end
        end

        local deadline = salvo.firedAt + salvo.duration
        local nextFlight = {}
        for _, index in ipairs(flight) do
            local key = shot_key(salvo.id, index)
            if now >= deadline then
                finishedCache:remember(key, true, now)
            elseif finishedCache.values[key] == nil then
                nextFlight[#nextFlight + 1] = index
            end
        end
        entry.salvo.inFlight = nextFlight

        for _, index in ipairs(nextFlight) do
            if not entry.shots[index] then
                actions[#actions + 1] = spawn_action(entry, index, now)
            end
        end
        return actions
    end

    function instance:observe_salvo(salvo, now, fromArea)
        local _ = self
        return observe(salvo, now, fromArea)
    end

    function instance:reconcile_area(objects, now)
        local actions = {}
        local present = {}
        local salvosById = {}
        local salvoIds = {}
        for _, object in pairs(objects or {}) do
            if type(object) == "table" and object.kind == "salvo" and type(object.id) == "string" then
                present[object.id] = true
                if not salvosById[object.id] then
                    salvoIds[#salvoIds + 1] = object.id
                end
                salvosById[object.id] = object
            end
        end
        table.sort(salvoIds)
        for _, id in ipairs(salvoIds) do
            local observed = observe(salvosById[id], now, true)
            for _, action in ipairs(observed) do
                actions[#actions + 1] = action
            end
        end
        local existingIds = {}
        for id, entry in pairs(self.entries) do
            if entry.seenInArea and not present[id] then
                existingIds[#existingIds + 1] = id
            end
        end
        table.sort(existingIds)
        for _, id in ipairs(existingIds) do
            local entry = self.entries[id]
            local expired = now >= entry.salvo.firedAt + entry.salvo.duration
            for _, action in ipairs(drop_entry(id, now, expired)) do
                actions[#actions + 1] = action
            end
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
            actions[#actions + 1] = {
                type = "impact",
                hit = hit,
                weapon = entry and entry.salvo.weapon or hit.weapon,
            }
        end

        if feedbackCache.values[feedbackKey] == nil then
            feedbackCache:remember(feedbackKey, true, now)
            if hit.targetVoyageId ~= nil or type(hit.hp) == "number" then
                actions[#actions + 1] = { type = "damage_feedback", hit = hit }
            end
        end
        return actions, duplicate
    end

    function instance:tick(now)
        prune(now)
        local actions = {}
        local ids = {}
        for id in pairs(self.entries) do
            ids[#ids + 1] = id
        end
        table.sort(ids)
        for _, id in ipairs(ids) do
            local entry = instance.entries[id]
            local deadline = entry.salvo.firedAt + entry.salvo.duration
            local indices = {}
            for index in pairs(entry.shots) do
                indices[#indices + 1] = index
            end
            table.sort(indices)
            for _, index in ipairs(indices) do
                if now >= deadline then
                    local action = remove_shot(entry, index, now, true)
                    if action then
                        actions[#actions + 1] = action
                    end
                end
            end
            if next(entry.shots) == nil and now >= deadline + 0.5 then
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
        self.finished = finishedCache.values
        self.impacted = impactedCache.values
        self.hitFeedback = feedbackCache.values
        self.muzzlePlayed = muzzleCache.values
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
