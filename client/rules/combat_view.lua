local ballistics = require("common.domain.ballistics")
local harbor_geometry = require("common.domain.harbor_geometry")
local ship_stats = require("common.domain.ship_stats")
local weapons = require("common.domain.weapons")
local catalog = require("common.assets.official_catalog")

local hud_layout = require("client.rules.hud_layout")

local combat_view = {}
local SPRINT_COOLDOWN = ship_stats.resolve().sprint.cooldown

combat_view.AMMO_ORDER = hud_layout.AMMO_SLOT_ORDER
combat_view.DEFAULT_AMMO_ID = hud_layout.DEFAULT_AMMO_ID

function combat_view.accessory(id, customImages)
    local key = string.format("icon_accessory_%02d", id)
    local entry = catalog.get_entry(key)
    local icon = catalog.icon_uri(key, customImages)
    return entry.displayName, icon, icon == entry.temporaryFallbackUri
end

combat_view.AMMO_NAMES = {}
for _, id in ipairs(combat_view.AMMO_ORDER) do
    combat_view.AMMO_NAMES[id] = combat_view.accessory(id)
end

local REASON_TEXTS = {
    cooldown = "装填未就绪",
    in_harbor = "港内禁攻",
    sealed = "封印中",
    ammo_locked = "弹位未解锁",
    locked_ammo = "弹位未解锁",
    invalid_ammo = "弹种无效",
    insufficient_coins = "金币不足",
    insufficient_gold = "金币不足",
    dead = "已沉船，等待复活",
    session_not_active = "战斗会话未激活",
    not_owner = "无操控权限",
    invalid_weapon = "武器无效",
    invalid_aim = "落点无效",
    out_of_range = "超出射程",
    ship_action_unavailable = "冲刺同步未接入",
    weapon_timeout = "操作超时，请重试",
    rate_limited = "操作过于频繁",
}

local function finite_number(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function clamp01(value)
    if value < 0 then
        return 0
    end
    if value > 1 then
        return 1
    end
    return value
end

local function learned_set(learned)
    local set = {}
    if type(learned) ~= "table" then
        return set
    end
    for key, value in pairs(learned) do
        if type(key) == "number" and value == true then
            set[key] = true
        elseif type(value) == "number" then
            set[value] = true
        end
    end
    return set
end

---@param value any
---@return number
function combat_view.as_number(value, fallback)
    if finite_number(value) then
        return value
    end
    return fallback or 0
end

---@param combat table|nil
---@return table<integer, boolean>
function combat_view.owned_set(combat)
    local owned = {}
    local list = type(combat) == "table" and combat.ownedAmmo
    if type(list) ~= "table" then
        owned[combat_view.DEFAULT_AMMO_ID] = true
        return owned
    end
    for _, ammoId in ipairs(list) do
        if finite_number(ammoId) and ammoId % 1 == 0 and ammoId >= 1 and ammoId <= 5 then
            owned[ammoId] = true
        end
    end
    if next(owned) == nil then
        owned[combat_view.DEFAULT_AMMO_ID] = true
    end
    return owned
end

---@param combat table|nil
---@return number
function combat_view.selected_ammo_id(combat)
    local selected = type(combat) == "table" and combat.ammoId
    if finite_number(selected) and selected % 1 == 0 and selected >= 1 and selected <= 5 then
        return selected
    end
    return combat_view.DEFAULT_AMMO_ID
end

---@param reason any
---@param cooldownUntil number|nil
---@param serverNow number
---@param action string|nil
---@return string
function combat_view.reason_text(reason, cooldownUntil, serverNow, action)
    local text = REASON_TEXTS[reason] or (type(reason) == "string" and reason ~= "" and reason) or "操作被拒绝"
    if action == "sprint" and reason == "cooldown" then
        text = "冲刺冷却中"
    elseif reason == "cooldown" and action == "cannon" then
        text = "火炮装填未就绪"
    elseif reason == "cooldown" and action == "torpedo" then
        text = "鱼雷装填未就绪"
    elseif action == "sprint" and reason == "sealed" then
        text = "封印中，无法冲刺"
    end
    local remaining = finite_number(cooldownUntil) and (cooldownUntil - serverNow) or 0
    if remaining > 0.05 and (reason == "cooldown" or reason == "sealed") then
        text = string.format("%s %.1f 秒", text, remaining)
    end
    return text
end

---@param point table|nil
---@param harbor table|nil
---@return boolean
function combat_view.point_in_harbor(point, harbor)
    if type(point) ~= "table" or type(harbor) ~= "table" then
        return false
    end
    if type(harbor.boundary) == "table" then
        return #harbor.boundary >= 3 and harbor_geometry.in_harbor(harbor, point)
    end
    local bounds = harbor.berthArea
    if type(bounds) == "table" then
        return point.x >= bounds.minX and point.x <= bounds.maxX
            and point.z >= bounds.minZ and point.z <= bounds.maxZ
    end
    return false
end

---@param snapshot table|nil
---@param serverNow number
---@param overrides table|nil
---@param sceneConfig table|nil
---@return table
function combat_view.build(snapshot, serverNow, overrides, sceneConfig)
    snapshot = snapshot or {}
    overrides = overrides or {}
    local combat = snapshot.combat or {}
    local voyage = snapshot.voyage or {}
    local cooldowns = combat.cooldowns or {}
    local owned = combat_view.owned_set(combat)
    local selected = overrides.ammoId or combat_view.selected_ammo_id(combat)
    local hp = combat_view.as_number(combat.hp, 500)
    local maxHp = math.max(1, combat_view.as_number(combat.maxHp, 500))
    local shieldUntil = overrides.shieldUntil or combat_view.as_number(combat.shieldUntil, 0)
    local sprintUntil = overrides.sprintUntil or combat_view.as_number(combat.sprintUntil, 0)
    local sprintCooldownUntil = overrides.sprintCooldownUntil
        or combat_view.as_number(cooldowns.sprint, 0)
    local cannonCooldownUntil = overrides.cannonCooldownUntil
        or combat_view.as_number(cooldowns.cannon, 0)
    local torpedoCooldownUntil = overrides.torpedoCooldownUntil
        or combat_view.as_number(cooldowns.torpedo, 0)
    local sealedUntil = combat_view.as_number(combat.sealedUntil, 0)

    local growth = type(combat.growth) == "table" and combat.growth or {}
    local learned = learned_set(growth.skills)
    local level = combat_view.as_number(growth.level or combat.level or voyage.level, 1)

    local slots = {}
    for index, ammoId in ipairs(combat_view.AMMO_ORDER) do
        slots[index] = {
            index = index,
            ammoId = ammoId,
            name = combat_view.AMMO_NAMES[ammoId],
            owned = owned[ammoId] == true,
            selected = selected == ammoId and owned[ammoId] == true,
            locked = not owned[ammoId],
        }
    end

    local pos = overrides.shipPosition or snapshot.shipPosition or combat.position
    local inHarbor = false
    if sceneConfig and pos then
        for _, harbor in ipairs(sceneConfig.harbors or { sceneConfig.harbor }) do
            if combat_view.point_in_harbor(pos, harbor) then
                inHarbor = true
                break
            end
        end
    end

    local sealed = sealedUntil > serverNow
    local levelInfo = ship_stats.level_info(level)
    local experience = levelInfo.xpToNext == 0 and "满级"
        or string.format("经验 %g/%d", growth.experience or 0, levelInfo.xpToNext)
    local effects = {}
    if (combat.stunnedUntil or 0) > serverNow then effects[#effects + 1] = "撞击停顿" end
    if (combat.chainStacks or 0) > 0 then effects[#effects + 1] = "减速 " .. combat.chainStacks .. " 层" end
    if (combat.igniteStacks or 0) > 0 then effects[#effects + 1] = "点燃 " .. combat.igniteStacks .. " 层" end
    if (combat.repairUntil or 0) > serverNow then effects[#effects + 1] = "损管恢复中" end
    if learned[1] then
        local ram = math.max(0, (cooldowns.ram or 0) - serverNow)
        effects[#effects + 1] = ram > 0 and string.format("撞击 %.1fs", ram) or "撞击就绪"
    end
    local sprintRemaining = math.max(0, sprintCooldownUntil - serverNow)
    return {
        voyageId = snapshot.voyageId or combat.voyageId or voyage.voyageId,
        hp = math.max(0, math.min(maxHp, hp)),
        maxHp = maxHp,
        hpRatio = clamp01(hp / maxHp),
        xpRatio = levelInfo.xpToNext == 0 and 1 or clamp01((growth.experience or 0) / levelInfo.xpToNext),
        growthText = string.format("%d 级   %s", level, experience),
        effectsText = table.concat(effects, "   "),
        shieldRemaining = math.max(0, shieldUntil - serverNow),
        shieldActive = shieldUntil > serverNow,
        shieldUntil = shieldUntil,
        sealedRemaining = math.max(0, sealedUntil - serverNow),
        sealed = sealed,
        dead = combat.death ~= nil or hp <= 0,
        inHarbor = inHarbor,
        ownedSet = owned,
        ownedAmmo = type(combat.ownedAmmo) == "table" and combat.ownedAmmo or { 1 },
        selectedAmmoId = selected,
        selectedAmmoOwned = owned[selected] == true,
        ammoName = combat_view.AMMO_NAMES[selected] or "霰弹",
        slots = slots,
        cannonCooldown = math.max(0, cannonCooldownUntil - serverNow),
        cannonCooldownUntil = cannonCooldownUntil,
        cannonTotal = weapons.cooldown("cannon", level, learned),
        torpedoCooldown = math.max(0, torpedoCooldownUntil - serverNow),
        torpedoCooldownUntil = torpedoCooldownUntil,
        torpedoTotal = weapons.cooldown("torpedo", level, learned),
        sprintCooldown = sprintRemaining,
        sprintTotal = SPRINT_COOLDOWN,
        sprintCooldownUntil = sprintCooldownUntil,
        sprintActive = sprintUntil > serverNow,
        sprintUntil = sprintUntil,
        sprintRemaining = math.max(0, sprintUntil - serverNow),
        serverNow = serverNow,
    }
end

---@param weapon string
---@param snapshot table|nil
---@param overrides table|nil
---@return boolean, string|nil
function combat_view.can_use_weapon(weapon, snapshot, overrides)
    if weapon ~= "cannon" and weapon ~= "torpedo" then
        return false, "invalid_weapon"
    end
    local combat = (snapshot and snapshot.combat) or {}
    if weapon == "cannon" then
        local owned = combat_view.owned_set(combat)
        local selected = (overrides and overrides.ammoId) or combat_view.selected_ammo_id(combat)
        if selected < 1 or selected > 5 then
            return false, "invalid_ammo"
        end
        if not owned[selected] then
            return false, "ammo_locked"
        end
    end
    return true, nil
end

---@param pose table 含 position（x/y/z 或 Vector3）与 headingRad（或 headingDeg / forward）
---@param aim table|nil weapon_controls 的预览状态
---@param combat table|nil
---@param serverNow number
---@param seaY number|nil
---@return table|nil
function combat_view.project_aim(pose, aim, combat, serverNow, seaY, profile)
    if type(pose) ~= "table" or type(aim) ~= "table" or not aim.weapon then
        return nil
    end
    local p = pose.position
    if type(p) ~= "table" and type(p) ~= "userdata" then
        return nil
    end
    local forward = pose.forward
    local headingDeg = pose.headingDeg
    if headingDeg == nil and pose.headingRad ~= nil then
        headingDeg = math.deg(pose.headingRad)
    end
    headingDeg = headingDeg or 0
    local heading = math.rad(headingDeg)
    local fx, fz
    if type(forward) == "table" or type(forward) == "userdata" then
        fx, fz = forward.x, forward.z
    else
        fx, fz = math.sin(heading), math.cos(heading)
    end
    local length = math.sqrt(fx * fx + fz * fz)
    if length < 1e-6 then
        fx, fz = math.sin(heading), math.cos(heading)
        length = 1
    end
    fx, fz = fx / length, fz / length

    local intent = {
        weapon = aim.weapon,
        aimMode = aim.aimMode or "drag",
        direction = aim.direction or { x = fx, z = fz },
        rangeFraction = aim.rangeFraction or 1,
    }
    if type(aim.target) == "table" then
        intent.target = aim.target
    end

    combat = combat or {}
    local selectedAmmo = combat.ammoId or combat_view.DEFAULT_AMMO_ID
    local growth = type(combat.growth) == "table" and combat.growth or {}
    local statsProfile = {
        level = growth.level or combat.level or (profile and profile.level) or 1,
        skills = type(growth.skills) == "table" and growth.skills or {},
        equipment = combat.equipment,
        ammoId = selectedAmmo,
        skinKey = combat.skin,
        streak = combat.streak,
    }
    local ship = ship_stats.resolve(statsProfile)
    local fullPose = {
        position = { x = p.x, y = p.y, z = p.z },
        headingDeg = headingDeg,
        scale = pose.scale,
        voyageId = pose.voyageId or combat.voyageId or "preview",
        accountKey = pose.accountKey,
        entryId = pose.entryId,
    }
    local shot = ballistics.project(ship, fullPose, intent, serverNow, "preview")
    if not shot or not shot.salvo then
        return nil
    end
    local salvo = shot.salvo
    local targetY = salvo.target.y
    if aim.weapon == "cannon" and type(aim.target) ~= "table" then
        targetY = seaY ~= nil and seaY or targetY
    end
    return {
        salvo = salvo,
        origin = { x = salvo.origin.x, y = salvo.origin.y, z = salvo.origin.z },
        target = { x = salvo.target.x, y = salvo.target.y, z = salvo.target.z },
        surfaceTarget = { x = salvo.target.x, y = targetY, z = salvo.target.z },
        side = salvo.side,
        weapon = aim.weapon,
        selectedAmmoId = selectedAmmo,
        duration = salvo.duration,
    }
end

---@param salvo table
---@param index integer
---@param now number
---@return table
function combat_view.projectile_pose(salvo, index, now)
    return ballistics.sample(salvo, index, now)
end

return combat_view
