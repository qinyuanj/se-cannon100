local continuous_effects = {}

local TIME_EPSILON = 1e-9
local CHAIN_LIMIT = 3
local CHAIN_DURATION = 10
local CHAIN_SLOW_PER_STACK = 0.2
local IGNITE_LIMIT = 10
local IGNITE_DURATION = 10
local REPAIR_TICKS = 9
local SPRINT_DURATION = 5
local BOOST_DURATION = 10
local STORM_DURATION = 10
local STORM_FACTOR = 0.5

local function copy_scalar_fields(source)
    local result = {}
    for key, value in pairs(source or {}) do
        if type(value) ~= "table" then
            result[key] = value
        end
    end
    return result
end

local function next_order(effect)
    effect.nextOrder = (effect.nextOrder or 0) + 1
    return effect.nextOrder
end

local function copy_layer(layer)
    local result = {}
    for key, value in pairs(layer) do
        result[key] = value
    end
    return result
end

local function find_earliest_ignite(effect)
    local best, bestIndex
    for index, layer in ipairs(effect.ignite) do
        if not best or layer.nextTickAt < best.nextTickAt - TIME_EPSILON
            or (math.abs(layer.nextTickAt - best.nextTickAt) <= TIME_EPSILON and layer.order < best.order) then
            best, bestIndex = layer, index
        end
    end
    return best, bestIndex
end

function continuous_effects.new()
    return {
        chain = {},
        ignite = {},
        nextOrder = 0,
        repair = nil,
    }
end

function continuous_effects.chain_stacks(effect)
    return effect and #effect.chain or 0
end

function continuous_effects.ignite_stacks(effect)
    return effect and #effect.ignite or 0
end

function continuous_effects.add_chain(effect, source, at)
    if #effect.chain >= CHAIN_LIMIT then
        return nil
    end
    local layer = copy_scalar_fields(source)
    layer.order = next_order(effect)
    layer.appliedAt = at
    layer.expiresAt = at + CHAIN_DURATION
    effect.chain[#effect.chain + 1] = layer
    return layer
end

function continuous_effects.add_ignite(effect, source, at, tickDamage)
    if #effect.ignite >= IGNITE_LIMIT then
        return nil
    end
    local layer = copy_scalar_fields(source)
    layer.order = next_order(effect)
    layer.appliedAt = at
    layer.nextTickAt = at + 1
    layer.expiresAt = at + IGNITE_DURATION
    layer.ticksRemaining = IGNITE_DURATION
    layer.damage = tickDamage
    effect.ignite[#effect.ignite + 1] = layer
    return layer
end

function continuous_effects.next_chain_expiry(effect)
    local best
    for _, layer in ipairs(effect.chain) do
        if not best or layer.expiresAt < best.expiresAt - TIME_EPSILON
            or (math.abs(layer.expiresAt - best.expiresAt) <= TIME_EPSILON and layer.order < best.order) then
            best = layer
        end
    end
    return best and best.expiresAt or nil, best
end

function continuous_effects.expire_chains(effect, at)
    local removed = {}
    local remaining = {}
    for _, layer in ipairs(effect.chain) do
        if layer.expiresAt <= at + TIME_EPSILON then
            removed[#removed + 1] = layer
        else
            remaining[#remaining + 1] = layer
        end
    end
    effect.chain = remaining
    return removed
end

function continuous_effects.next_ignite_tick(effect)
    local layer = find_earliest_ignite(effect)
    return layer and layer.nextTickAt or nil, layer
end

function continuous_effects.consume_ignite_tick(effect, layer)
    local _, index = find_earliest_ignite(effect)
    if not index or effect.ignite[index] ~= layer then
        for candidateIndex, candidate in ipairs(effect.ignite) do
            if candidate == layer then
                index = candidateIndex
                break
            end
        end
    end
    if not index then
        return nil
    end
    local result = copy_layer(layer)
    result.time = layer.nextTickAt
    result.remainingTicks = layer.ticksRemaining - 1
    if result.remainingTicks <= 0 then
        table.remove(effect.ignite, index)
        result.expired = true
    else
        layer.nextTickAt = layer.nextTickAt + 1
        layer.ticksRemaining = result.remainingTicks
        result.expired = false
    end
    return result
end

function continuous_effects.start_repair(effect, at, heal, ticks)
    local count = ticks or REPAIR_TICKS
    effect.repair = {
        startedAt = at,
        expiresAt = at + count,
        heal = heal,
        totalTicks = count,
        ticksRemaining = count,
        nextTickAt = at + 1,
    }
    return effect.repair
end

function continuous_effects.next_repair_tick(effect)
    if not effect.repair or effect.repair.ticksRemaining <= 0 then
        return nil
    end
    return effect.repair.nextTickAt
end

function continuous_effects.consume_repair_tick(effect)
    local repair = effect.repair
    if not repair or repair.ticksRemaining <= 0 then
        return nil
    end
    local result = {
        time = repair.nextTickAt,
        heal = repair.heal,
        remainingTicks = repair.ticksRemaining - 1,
        expired = repair.ticksRemaining <= 1,
    }
    if result.expired then
        effect.repair = nil
    else
        repair.nextTickAt = repair.nextTickAt + 1
        repair.ticksRemaining = result.remainingTicks
    end
    return result
end

function continuous_effects.clear_damage(effect)
    local removed = { chain = #effect.chain, ignite = #effect.ignite }
    effect.chain = {}
    effect.ignite = {}
    return removed
end

function continuous_effects.clear_all(effect)
    local removed = continuous_effects.clear_damage(effect)
    removed.repair = effect.repair ~= nil
    effect.repair = nil
    return removed
end

function continuous_effects.chain_slow_seconds(effect, session, startTime, endTime)
    if not effect or effect.voyageId ~= session.voyageId then
        return (session.combat.chainStacks or 0) * CHAIN_SLOW_PER_STACK * (endTime - startTime)
    end
    local duration = 0
    for _, layer in ipairs(effect.chain) do
        local start = math.max(startTime, layer.appliedAt)
        local finish = math.min(endTime, layer.expiresAt)
        duration = duration + math.max(0, finish - start)
    end
    return duration * CHAIN_SLOW_PER_STACK
end

function continuous_effects.speed_multiplier(effect, combat, now)
    return continuous_effects.speed_factor_at(
        effect,
        combat,
        nil,
        now,
        SPRINT_DURATION
    )
end

function continuous_effects.is_shielded(combat, at)
    return combat.shieldUntil ~= nil and at < combat.shieldUntil
end

local function within_window(deadline, startTime, at)
    if deadline == nil or at >= deadline - TIME_EPSILON then
        return false
    end
    return startTime == nil or at >= startTime - TIME_EPSILON
end

local function window_start(effect, session, field, deadline, duration)
    if not deadline then
        return nil
    end
    if effect and (session == nil or effect.voyageId == session.voyageId)
        and type(effect[field]) == "number" then
        return effect[field]
    end
    return deadline - duration
end

local function chain_stacks_at(effect, combat, session, at)
    if effect and (session == nil or effect.voyageId == session.voyageId) then
        if session == nil then
            return #(effect.chain or {})
        end
        if type(effect.chain) == "table" then
            local count = 0
            for _, layer in ipairs(effect.chain) do
                if layer.appliedAt <= at + TIME_EPSILON and at < layer.expiresAt - TIME_EPSILON then
                    count = count + 1
                end
            end
            return count
        end
    end
    return combat.chainStacks or 0
end

-- 速度倍率：实际速度 = 基础速度 × max(0, 1 + 加速倍率 − 0.2 × 链弹层数) × 风暴系数。
-- 冲刺（5 秒）与加速符（10 秒）独立计时，只取 +100% 一次；大风暴期间整体减半。
function continuous_effects.speed_factor_at(effect, combat, session, at, sprintDuration)
    local stacks = chain_stacks_at(effect, combat, session, at)
    local sprintDurationSeconds = sprintDuration or SPRINT_DURATION
    local sprintActive = within_window(
        combat.sprintUntil,
        window_start(effect, session, "sprintStartedAt", combat.sprintUntil, sprintDurationSeconds),
        at
    )
    local boostActive = within_window(
        combat.boostUntil,
        window_start(effect, session, "boostStartedAt", combat.boostUntil, BOOST_DURATION),
        at
    )
    local stormActive = within_window(
        combat.stormUntil,
        window_start(effect, session, "stormStartedAt", combat.stormUntil, STORM_DURATION),
        at
    )
    local acceleration = (sprintActive or boostActive) and 1 or 0
    local factor = math.max(0, 1 + acceleration - stacks * CHAIN_SLOW_PER_STACK)
    if stormActive then
        factor = factor * STORM_FACTOR
    end
    return factor
end

-- 按时间断点精确积分一段时间内的速度倍率，覆盖跨步的冲刺、加速符、链弹与风暴。
function continuous_effects.speed_integral(effect, combat, session, startTime, endTime, sprintDuration)
    if endTime <= startTime + TIME_EPSILON then
        return 0
    end
    local bucket = session and effect and effect.voyageId == session.voyageId and effect or nil
    local points = { startTime, endTime }
    local function add_point(value)
        if value and value > startTime + TIME_EPSILON and value < endTime - TIME_EPSILON then
            points[#points + 1] = value
        end
    end
    if bucket and type(bucket.chain) == "table" then
        for _, layer in ipairs(bucket.chain) do
            add_point(layer.appliedAt)
            add_point(layer.expiresAt)
        end
    end
    if combat.sprintUntil then
        add_point(combat.sprintUntil - (sprintDuration or SPRINT_DURATION))
        add_point(combat.sprintUntil)
    end
    if combat.boostUntil then
        add_point(window_start(effect, session, "boostStartedAt", combat.boostUntil, BOOST_DURATION))
        add_point(combat.boostUntil)
    end
    if combat.stormUntil then
        add_point(window_start(effect, session, "stormStartedAt", combat.stormUntil, STORM_DURATION))
        add_point(combat.stormUntil)
    end
    table.sort(points)
    local integral = 0
    for index = 1, #points - 1 do
        local first, second = points[index], points[index + 1]
        if second > first + TIME_EPSILON then
            local middle = (first + second) / 2
            integral = integral + (second - first)
                * continuous_effects.speed_factor_at(effect, combat, session, middle, sprintDuration)
        end
    end
    return integral
end

return continuous_effects
