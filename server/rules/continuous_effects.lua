local continuous_effects = {}

local TIME_EPSILON = 1e-9
local CHAIN_LIMIT = 3
local CHAIN_DURATION = 10
local CHAIN_SLOW_PER_STACK = 0.2
local IGNITE_LIMIT = 10
local IGNITE_DURATION = 10
local REPAIR_TICKS = 9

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

-- 物理步先于到期清理。每层只扣除与本步可移动时间重叠的部分。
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
    local stacks = effect and #effect.chain or (combat.chainStacks or 0)
    local sprintBonus = combat.sprintUntil and now < combat.sprintUntil and 100 or 0
    local percent = 100 + sprintBonus - stacks * CHAIN_SLOW_PER_STACK * 100
    return math.max(0, percent / 100)
end

function continuous_effects.is_shielded(combat, at)
    return combat.shieldUntil ~= nil and at < combat.shieldUntil
end

return continuous_effects
