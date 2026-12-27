-- M1 奖励视图：只消费正式快照字段与领取事件，不依赖引擎。
local reward_view = {}

local RAIN_SECONDS = 2.0
local PICKUP_NOTICE_SECONDS = 2.8
local CLAIM_MAX_AGE = 12.0
local MAX_SEEN = 2048

local ROW_VALUE = {
    [2] = "300 万贝里", [3] = "500 万贝里", [4] = "700 万贝里", [5] = "1,000 万贝里",
    [6] = "50 钻石", [7] = "100 钻石", [8] = "200 钻石",
    [9] = "本级经验 25%", [10] = "本级经验 50%",
    [11] = "50 万贝里", [12] = "100 万贝里", [13] = "无敌盾（10 秒）", [14] = "加速符（10 秒）",
    [15] = "生命符（回复 20%）", [16] = "大风暴（50 米减速 10 秒）",
    [17] = "迷航（安全转移）", [18] = "封印（禁攻 10 秒）",
}
local STREAK_LABEL = {
    [1] = "击杀！", [2] = "双杀！", [3] = "三杀！", [4] = "四杀！", [5] = "五杀！",
    [6] = "六连杀！", [7] = "七连杀！", [8] = "八连杀！", [9] = "九连杀！", [10] = "超神！",
}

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

local function format_quarters(quarters)
    quarters = math.floor(quarters)
    local whole_part = quarters // 4
    local remainder = quarters % 4
    local fraction = remainder == 0 and "" or remainder == 1 and ".25" or remainder == 2 and ".5" or ".75"
    return tostring(whole_part) .. fraction
end

local function with_commas(integer)
    local digits = tostring(math.floor(integer))
    local groups = {}
    while #digits > 3 do
        groups[1] = digits:sub(-3)
        table.insert(groups, 1, ",")
        digits = digits:sub(1, -4)
    end
    table.insert(groups, 1, digits)
    return table.concat(groups)
end

local function scaled_text(integer_part, remainder, width, unit)
    local fraction = remainder == 0 and ""
        or string.format(".%0" .. tostring(width) .. "d", remainder):gsub("0+$", "")
    return with_commas(integer_part) .. fraction .. " " .. unit
end

-- 协议金额以万贝里原值计；严格超过 10,000 万才进到亿，超过 100,000,000 万才进到兆。
local function format_beri(value)
    local amount = math.floor(value)
    if amount <= 10000 then
        return with_commas(amount) .. " 万贝里"
    end
    if amount <= 100000000 then
        return scaled_text(amount // 10000, amount % 10000, 4, "亿贝里")
    end
    return scaled_text(amount // 100000000, amount % 100000000, 8, "兆贝里")
end

local function remember(state, key, value)
    if state.seen[key] == nil then
        state.order[#state.order + 1] = key
    end
    state.seen[key] = value
    while #state.order > MAX_SEEN do
        state.seen[table.remove(state.order, 1)] = nil
    end
end

local function parse_pickup(raw)
    if type(raw) ~= "table" or not non_empty(raw.id) or not whole(raw.row)
        or raw.row < 2 or raw.row > 18 or not finite(raw.at) or raw.at < 0
        or (raw.status ~= "pending" and raw.status ~= "confirmed") then
        return nil
    end
    local effect = raw.row >= 13
    local value = ROW_VALUE[raw.row]
    local xpQuarters, moved = nil, nil
    if (raw.row == 9 or raw.row == 10) and whole(raw.xpQuarters) and raw.xpQuarters >= 0 then
        xpQuarters = raw.xpQuarters
        value = format_quarters(xpQuarters) .. " 经验"
    elseif raw.row == 17 and type(raw.moved) == "boolean" then
        moved = raw.moved
        value = moved and "迷航 · 已安全转移" or "迷航 · 留在原地"
    end
    local pool = raw.row <= 10 and "chest" or "bottle"
    local title = pool == "chest" and "宝箱" or "漂流瓶"
    local statusText = raw.status == "confirmed" and (effect and "已生效" or "已到账") or "待核对"
    return {
        id = raw.id, row = raw.row, status = raw.status, at = raw.at,
        xpQuarters = xpQuarters, moved = moved, title = title, statusText = statusText, value = value,
        noticeUntil = effect and raw.at + PICKUP_NOTICE_SECONDS or nil,
        text = title .. " · " .. statusText .. " · " .. value,
    }
end

local function parse_kill_reward(raw)
    if type(raw) ~= "table" or not non_empty(raw.deathId)
        or (raw.status ~= "pending" and raw.status ~= "confirmed")
        or not whole(raw.beri) or raw.beri < 0 or not whole(raw.xpQuarters) or raw.xpQuarters < 0 then
        return nil
    end
    local statusText = raw.status == "confirmed" and "已到账" or "待核对"
    return {
        deathId = raw.deathId, status = raw.status, beri = raw.beri, xpQuarters = raw.xpQuarters,
        statusText = statusText, text = "击沉收益 · " .. statusText .. " · " .. format_beri(raw.beri)
            .. " + " .. format_quarters(raw.xpQuarters) .. " 经验",
    }
end

local function parse_summary(combat)
    return {
        streak = whole(combat.streak) and combat.streak >= 0 and combat.streak or nil,
        bounty = whole(combat.bounty) and combat.bounty >= 0 and combat.bounty or nil,
        bountyEarned = whole(combat.bountyEarned) and combat.bountyEarned >= 0 and combat.bountyEarned or nil,
    }
end

local function pickup_key(pickup)
    return "p|" .. pickup.id .. "|" .. tostring(pickup.at) .. "|" .. tostring(pickup.row)
end

local function clear_pickup(state)
    if state.pickup then remember(state, "x|" .. pickup_key(state.pickup), true) end
    state.pickup = nil
end

local function clear_kill(state)
    if state.killReward then remember(state, "x|k|" .. state.killReward.deathId, true) end
    state.killReward = nil
end

local function reset_voyage(state)
    clear_pickup(state)
    clear_kill(state)
    state.deadlines = {}
    if state.rain then
        state.rain, state.rainSerial = nil, state.rainSerial + 1
    end
    state.dead, state.voyageKey = false, nil
end

local function reset(state)
    reset_voyage(state)
    state.summary = {}
    state.seen, state.order = {}, {}
    state.initialized = false
end

function reward_view.new()
    local state = { rainSerial = 0 }
    reset(state)
    return state
end

local function pickup_event(pickup, key, baseline)
    if baseline then return nil end
    local confirmed = pickup.status == "confirmed"
    return {
        key = key,
        kind = confirmed and "confirmed" or "pending",
        text = pickup.title .. "奖励" .. pickup.statusText .. "：" .. pickup.value,
        duration = confirmed and PICKUP_NOTICE_SECONDS or 2.6,
        noticeUntil = pickup.noticeUntil,
    }
end

local function kill_event(kill, baseline)
    if baseline then return nil end
    local confirmed = kill.status == "confirmed"
    return {
        key = "k|" .. kill.deathId,
        kind = confirmed and "confirmed" or "pending",
        text = "击沉收益" .. kill.statusText .. "：" .. format_beri(kill.beri)
            .. " + " .. format_quarters(kill.xpQuarters) .. " 经验",
        duration = confirmed and 2.9 or 2.7,
    }
end

---应用一份正式同步快照；返回本次新产生的一次性播报事件。
function reward_view.apply_snapshot(state, snapshot, now)
    snapshot = type(snapshot) == "table" and snapshot or {}
    now = finite(now) and now or 0
    local entryId = non_empty(snapshot.entryId) and snapshot.entryId or nil
    local voyageId = non_empty(snapshot.voyageId) and snapshot.voyageId or nil
    local baseline, entryChanged, voyageChanged = not state.initialized, false, false
    if state.initialized and state.entryKey ~= entryId then
        reset(state)
        baseline, entryChanged = true, true
    elseif state.initialized and voyageId ~= nil and state.voyageKey ~= nil
        and voyageId ~= state.voyageKey then
        reset_voyage(state)
        voyageChanged = true
    end
    state.entryKey, state.initialized = entryId, true
    if voyageId ~= nil then state.voyageKey = voyageId end

    local events = {}
    local combat = type(snapshot.combat) == "table" and snapshot.combat or {}
    local dead = combat.death ~= nil or (finite(combat.hp) and combat.hp <= 0)

    local pickup = parse_pickup(combat.pickup)
    if pickup then
        local key = pickup_key(pickup)
        pickup.key = key
        local stale = state.pickup ~= nil and pickup.at < state.pickup.at
        if not state.seen["x|" .. key] and not stale then
            local previous = state.seen[key] or 0
            local rank = pickup.status == "confirmed" and 2 or 1
            if rank >= previous then
                if rank > previous then
                    remember(state, key, rank)
                    local event = pickup_event(pickup, key, baseline)
                    if event then events[#events + 1] = event end
                end
                state.pickup = pickup
            end
        end
    else
        clear_pickup(state)
    end

    local kill = parse_kill_reward(combat.killReward)
    if kill then
        local key = "k|" .. kill.deathId
        kill.key = key
        if not state.seen["x|" .. key] then
            local previous = state.seen[key] or 0
            local rank = kill.status == "confirmed" and 2 or 1
            if rank >= previous then
                if rank > previous then
                    remember(state, key, rank)
                    local event = kill_event(kill, baseline)
                    if event then events[#events + 1] = event end
                end
                state.killReward = kill
            end
        end
    else
        clear_kill(state)
    end

    local previousSummary = state.summary or {}
    local summary = parse_summary(combat)
    state.summary = summary
    if not baseline then
        local streakUp = summary.streak ~= nil and summary.streak > 0
            and summary.streak > (previousSummary.streak or 0)
        local earnedUp = summary.bountyEarned ~= nil
            and summary.bountyEarned > (previousSummary.bountyEarned or 0)
        local bountyUp = summary.bounty ~= nil and summary.bounty > (previousSummary.bounty or 0)
        local text = nil
        if streakUp then
            local label = STREAK_LABEL[summary.streak]
                or (summary.streak > 10 and ("超神 " .. summary.streak .. " 连杀") or (summary.streak .. " 连杀"))
            local parts = { label }
            -- 击沉回执可能先于升级到账，排队期间的金额由实时状态栏展示。
            if not kill then
                if summary.bounty ~= nil then parts[#parts + 1] = "赏格 " .. format_beri(summary.bounty) end
                if summary.bountyEarned ~= nil then
                    parts[#parts + 1] = "本局赏金 " .. format_beri(summary.bountyEarned)
                end
            end
            text = table.concat(parts, " · ")
        elseif earnedUp then
            text = "本局赏金 " .. format_beri(summary.bountyEarned)
        elseif bountyUp and summary.streak == previousSummary.streak then
            text = "当前赏格 " .. format_beri(summary.bounty)
        end
        if text then
            events[#events + 1] = {
                key = "g|" .. tostring(entryId) .. "|" .. tostring(summary.streak)
                    .. "|" .. tostring(summary.bounty) .. "|" .. tostring(summary.bountyEarned),
                kind = "progress", text = text, duration = 2.5,
            }
        end
    end

    local deadlines = {
        boostUntil = finite(combat.boostUntil) and combat.boostUntil or nil,
        stormUntil = finite(combat.stormUntil) and combat.stormUntil or nil,
        sealedUntil = finite(combat.sealedUntil) and combat.sealedUntil or nil,
        shieldUntil = finite(combat.shieldUntil) and combat.shieldUntil or nil,
        rainUntil = finite(combat.rainUntil) and combat.rainUntil or nil,
    }
    local previousDeadlines = state.deadlines or {}
    state.deadlines, state.dead = deadlines, dead
    if dead then
        if state.rain then state.rain, state.rainSerial = nil, state.rainSerial + 1 end
    else
        local rainUntil, stormUntil = deadlines.rainUntil, deadlines.stormUntil
        local trigger = (rainUntil ~= nil and rainUntil > now
                and (baseline or rainUntil > (previousDeadlines.rainUntil or 0)))
            or (rainUntil == nil and stormUntil ~= nil and stormUntil > now
                and stormUntil > (previousDeadlines.stormUntil or 0))
        if trigger then
            local endsAt = now + RAIN_SECONDS
            if rainUntil ~= nil and rainUntil > now then endsAt = math.min(endsAt, rainUntil) end
            if state.rain == nil or endsAt > state.rain.endsAt then
                state.rainSerial = state.rainSerial + 1
                state.rain = { endsAt = endsAt, serial = state.rainSerial }
            end
        elseif state.rain and now >= state.rain.endsAt then
            state.rain, state.rainSerial = nil, state.rainSerial + 1
        end
    end
    return {
        baseline = baseline, entryChanged = entryChanged, voyageChanged = voyageChanged,
        dead = dead, events = events,
    }
end

---应用一次区域领取归属事件；本人航次、旧批次与重复回包均不产生提示。
function reward_view.apply_claim(state, claim, selfVoyageId, entryId, now)
    if type(claim) ~= "table" or not non_empty(claim.id)
        or (claim.item ~= "chest" and claim.item ~= "bottle")
        or not whole(claim.batch) or claim.batch < 0 or not valid_position(claim.position)
        or not non_empty(claim.voyageId) or not finite(claim.at) or claim.at < 0 then
        return nil, "invalid_claim"
    end
    local ownVoyageId = selfVoyageId or state.voyageKey
    if ownVoyageId ~= nil and claim.voyageId == ownVoyageId then
        return nil, "self_claim"
    end
    if entryId ~= nil and state.entryKey ~= nil and entryId ~= state.entryKey then
        return nil, "stale_entry"
    end
    if finite(now) and now - claim.at > CLAIM_MAX_AGE then
        return nil, "stale_claim"
    end
    local key = "c|" .. claim.item .. "|" .. claim.id .. "|" .. tostring(claim.batch)
    if state.seen[key] then
        return nil, "duplicate_claim"
    end
    remember(state, key, true)
    return {
        key = key,
        kind = "claim",
        text = claim.item == "chest" and "对手开启宝箱 · 180 秒后刷新"
            or "对手拾取漂流瓶 · 每 5 秒刷新",
        duration = 2.2,
    }
end

local function remaining_until(deadline, now)
    return finite(deadline) and math.max(0, deadline - now) or 0
end

---生成当前面板可见文案；只读视图状态。
function reward_view.describe(state, now)
    now = finite(now) and now or 0
    local dead = state.dead == true
    local effects_a, effects_b = {}, {}
    local killLine, pickupLine, rainRemaining = "", "", 0
    if not dead then
        local deadlines = state.deadlines or {}
        local shield = remaining_until(deadlines.shieldUntil, now)
        local boost = remaining_until(deadlines.boostUntil, now)
        local storm = remaining_until(deadlines.stormUntil, now)
        local sealed = remaining_until(deadlines.sealedUntil, now)
        if state.rain then rainRemaining = math.max(0, state.rain.endsAt - now) end
        if shield > 0.05 then effects_a[#effects_a + 1] = string.format("护盾 %.1fs", shield) end
        if boost > 0.05 then effects_a[#effects_a + 1] = string.format("加速 %.1fs", boost) end
        if rainRemaining > 0.05 then effects_a[#effects_a + 1] = string.format("暴雨 %.1fs", rainRemaining) end
        if storm > 0.05 then effects_b[#effects_b + 1] = string.format("风暴 %.1fs", storm) end
        if sealed > 0.05 then effects_b[#effects_b + 1] = string.format("封印 %.1fs", sealed) end
        if state.killReward then killLine = state.killReward.text end
        local pickup = state.pickup
        if pickup and (not pickup.noticeUntil or now < pickup.noticeUntil) then pickupLine = pickup.text end
    end
    local summary = state.summary or {}
    local parts = {}
    if summary.bounty ~= nil then parts[#parts + 1] = "赏格 " .. format_beri(summary.bounty) end
    if summary.streak ~= nil then parts[#parts + 1] = "连杀 " .. tostring(summary.streak) end
    local summaryLine = table.concat(parts, " · ")
    local earnedLine = summary.bountyEarned ~= nil and ("本局赏金 " .. format_beri(summary.bountyEarned)) or ""
    local effectsLineA, effectsLineB = table.concat(effects_a, " · "), table.concat(effects_b, " · ")
    return {
        dead = dead, killReward = state.killReward, pickup = state.pickup,
        summaryLine = summaryLine, earnedLine = earnedLine, killLine = killLine, pickupLine = pickupLine,
        effectsLineA = effectsLineA, effectsLineB = effectsLineB, rainRemaining = rainRemaining,
        panelVisible = not dead and (summaryLine ~= "" or earnedLine ~= "" or killLine ~= ""
            or pickupLine ~= "" or effectsLineA ~= "" or effectsLineB ~= ""),
    }
end

return reward_view
