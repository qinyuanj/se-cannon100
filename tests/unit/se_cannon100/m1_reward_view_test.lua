local reward_view = require("client.rules.reward_view")

local function snapshot(entryId, combat, voyageId)
    return {
        entryId = entryId, voyageId = voyageId or "v1", connectionEpoch = 1,
        shipPosition = { x = 10, y = 0, z = 20 }, combat = combat or {},
    }
end

local function event_texts(events)
    local texts = {}
    for index, event in ipairs(events) do texts[index] = event.text end
    return texts
end

local function claim(id, item, batch, voyageId, at)
    return {
        id = id, item = item, batch = batch, voyageId = voyageId, at = at,
        position = { x = 10, y = 0, z = 20 },
    }
end

describe("M1 奖励视图纯规则", function()
    it("按正式字段还原 17 行奖励、经验四分之一精度与两档收益状态", function()
        local chestExpected = {
            [2] = "300 万贝里", [3] = "500 万贝里", [4] = "700 万贝里", [5] = "1,000 万贝里",
            [6] = "50 钻石", [7] = "100 钻石", [8] = "200 钻石",
            [9] = "本级经验 25%", [10] = "本级经验 50%",
        }
        for row, value in pairs(chestExpected) do
            local view = reward_view.new()
            reward_view.apply_snapshot(view, snapshot("e1", { hp = 500 }), 99)
            local event = reward_view.apply_snapshot(view, snapshot("e1", {
                hp = 500, pickup = { id = "chest_" .. row, row = row, status = "confirmed", at = 100 },
            }), 100).events[1]
            assert.are.equal("宝箱 · 已到账 · " .. value, reward_view.describe(view, 100).pickupLine)
            assert.are.equal("宝箱奖励已到账：" .. value, event.text)
        end
        local bottleExpected = {
            [11] = "50 万贝里", [12] = "100 万贝里", [13] = "无敌盾（10 秒）",
            [14] = "加速符（10 秒）", [15] = "生命符（回复 20%）",
            [16] = "大风暴（50 米减速 10 秒）", [17] = "迷航（安全转移）", [18] = "封印（禁攻 10 秒）",
        }
        for row, value in pairs(bottleExpected) do
            local view = reward_view.new()
            reward_view.apply_snapshot(view, snapshot("e1", { hp = 500 }), 99)
            local event = reward_view.apply_snapshot(view, snapshot("e1", {
                hp = 500, pickup = { id = "bottle_" .. row, row = row, status = "confirmed", at = 100 },
            }), 100).events[1]
            local prefix = row >= 13 and "漂流瓶 · 已生效 · " or "漂流瓶 · 已到账 · "
            assert.are.equal(prefix .. value, reward_view.describe(view, 100).pickupLine)
            assert.is_truthy(event.text:find("已生效", 1, true) or row < 13)
            if row >= 13 then assert.are.equal("", reward_view.describe(view, 111).pickupLine) end
        end
        local xp_view = reward_view.new()
        reward_view.apply_snapshot(xp_view, snapshot("e1", { hp = 500 }), 99)
        local xp = reward_view.apply_snapshot(xp_view, snapshot("e1", {
            hp = 500, pickup = { id = "xp", row = 9, status = "confirmed", at = 100, xpQuarters = 150 },
        }), 100).events[1]
        assert.are.equal("宝箱奖励已到账：37.5 经验", xp.text)
        assert.are.equal(150, xp_view.pickup.xpQuarters)

        local moved_view = reward_view.new()
        reward_view.apply_snapshot(moved_view, snapshot("e1", {
            hp = 500, pickup = { id = "m1", row = 17, status = "confirmed", at = 100, moved = true },
        }), 100)
        assert.are.equal("漂流瓶 · 已生效 · 迷航 · 已安全转移",
            reward_view.describe(moved_view, 100).pickupLine)
        local stay_view = reward_view.new()
        reward_view.apply_snapshot(stay_view, snapshot("e1", {
            hp = 500, pickup = { id = "m2", row = 17, status = "confirmed", at = 100, moved = false },
        }), 100)
        assert.are.equal("漂流瓶 · 已生效 · 迷航 · 留在原地",
            reward_view.describe(stay_view, 100).pickupLine)

        local kill_view = reward_view.new()
        reward_view.apply_snapshot(kill_view, snapshot("e1", { hp = 500 }), 99)
        local pending = reward_view.apply_snapshot(kill_view, snapshot("e1", {
            hp = 500, killReward = { deathId = "d1", status = "pending", beri = 60, xpQuarters = 200 },
        }), 100).events[1]
        assert.are.equal("击沉收益待核对：60 万贝里 + 50 经验", pending.text)
        local kill_confirm = reward_view.apply_snapshot(kill_view, snapshot("e1", {
            hp = 500, killReward = { deathId = "d1", status = "confirmed", beri = 60, xpQuarters = 200 },
        }), 101).events[1]
        assert.are.equal("击沉收益已到账：60 万贝里 + 50 经验", kill_confirm.text)
        assert.are.equal("击沉收益 · 已到账 · 60 万贝里 + 50 经验",
            reward_view.describe(kill_view, 101).killLine)

        local invalid = reward_view.new()
        local result = reward_view.apply_snapshot(invalid, snapshot("e1", {
            hp = 500,
            pickup = { id = "bad", row = 1, status = "pending", at = 100 },
            killReward = { deathId = "bad", status = "pending", beri = 60, xpQuarters = 1.5 },
        }), 100)
        assert.are.same({}, result.events)
        local big = reward_view.new()
        reward_view.apply_snapshot(big, snapshot("e1", { hp = 500 }), 99)
        reward_view.apply_snapshot(big, snapshot("e1", { hp = 500, streak = 1, bounty = 12340, bountyEarned = 120 }), 100)
        assert.are.equal("赏格 1.234 亿贝里 · 连杀 1", reward_view.describe(big, 100).summaryLine)
        local expected = {
            [9999] = "赏格 9,999 万贝里 · 连杀 1",
            [10000] = "赏格 10,000 万贝里 · 连杀 1",
            [10001] = "赏格 1.0001 亿贝里 · 连杀 1",
            [100000000] = "赏格 10,000 亿贝里 · 连杀 1",
            [100010000] = "赏格 1.0001 兆贝里 · 连杀 1",
        }
        for amount, line in pairs(expected) do
            reward_view.apply_snapshot(big, snapshot("e1", { hp = 500, streak = 1, bounty = amount }), 100)
            assert.are.equal(line, reward_view.describe(big, 100).summaryLine)
        end
    end)

    it("基线不播报，领取与击沉收益按状态各播一次，清空后旧回包不复活", function()
        local view = reward_view.new()
        local first = reward_view.apply_snapshot(view, snapshot("e1", {
            hp = 500, streak = 0, bounty = 60, bountyEarned = 0, shieldUntil = 105,
            pickup = { id = "chest_1", row = 2, status = "pending", at = 100 },
            killReward = { deathId = "d1", status = "pending", beri = 60, xpQuarters = 200 },
        }), 100)
        assert.is_true(first.baseline)
        assert.are.same({}, first.events)
        local desc = reward_view.describe(view, 100)
        assert.are.equal("赏格 60 万贝里 · 连杀 0", desc.summaryLine)
        assert.are.equal("本局赏金 0 万贝里", desc.earnedLine)
        assert.are.equal("宝箱 · 待核对 · 300 万贝里", desc.pickupLine)
        assert.are.equal("击沉收益 · 待核对 · 60 万贝里 + 50 经验", desc.killLine)
        assert.are.equal("护盾 5.0s", desc.effectsLineA)

        local same = reward_view.apply_snapshot(view, snapshot("e1", {
            hp = 500, streak = 0, bounty = 60, bountyEarned = 0,
            pickup = { id = "chest_1", row = 2, status = "pending", at = 100 },
            killReward = { deathId = "d1", status = "pending", beri = 60, xpQuarters = 200 },
        }), 101)
        assert.are.same({}, same.events)
        local confirmed = reward_view.apply_snapshot(view, snapshot("e1", {
            hp = 500,
            pickup = { id = "chest_1", row = 2, status = "confirmed", at = 100 },
            killReward = { deathId = "d1", status = "confirmed", beri = 60, xpQuarters = 200 },
        }), 102)
        assert.are.same({
            "宝箱奖励已到账：300 万贝里",
            "击沉收益已到账：60 万贝里 + 50 经验",
        }, event_texts(confirmed.events))
        local repeat_confirm = reward_view.apply_snapshot(view, snapshot("e1", {
            hp = 500,
            pickup = { id = "chest_1", row = 2, status = "confirmed", at = 100 },
            killReward = { deathId = "d1", status = "confirmed", beri = 60, xpQuarters = 200 },
        }), 103)
        assert.are.same({}, repeat_confirm.events)
        reward_view.apply_snapshot(view, snapshot("e1", { hp = 500 }), 104)
        assert.is_nil(reward_view.describe(view, 104).pickup)
        local replay = reward_view.apply_snapshot(view, snapshot("e1", {
            hp = 500, pickup = { id = "chest_1", row = 2, status = "confirmed", at = 100 },
        }), 105)
        assert.are.same({}, replay.events)
        assert.is_nil(reward_view.describe(view, 105).pickup)
        local kill_replay = reward_view.apply_snapshot(view, snapshot("e1", {
            hp = 500,
            killReward = { deathId = "d1", status = "confirmed", beri = 60, xpQuarters = 200 },
        }), 106)
        assert.are.same({}, kill_replay.events)
        assert.is_nil(reward_view.describe(view, 106).killReward)
        assert.are.equal("", reward_view.describe(view, 106).killLine)
    end)

    it("入场切换重建基线，领取归属过滤本人、重复批次、旧回包与非法字段", function()
        local view = reward_view.new()
        reward_view.apply_snapshot(view, snapshot("e1", { hp = 500 }), 100)
        local self_event, self_reason = reward_view.apply_claim(view, claim("c1", "chest", 1, "v1", 100), "v1", "e1", 100)
        assert.is_nil(self_event)
        assert.are.equal("self_claim", self_reason)
        local chest = reward_view.apply_claim(view, claim("c1", "chest", 1, "v2", 100), "v1", "e1", 100)
        assert.are.equal("对手开启宝箱 · 180 秒后刷新", chest.text)
        assert.are.equal("claim", chest.kind)
        local duplicate_event, duplicate_reason = reward_view.apply_claim(
            view, claim("c1", "chest", 1, "v3", 101), "v1", "e1", 101
        )
        assert.is_nil(duplicate_event)
        assert.are.equal("duplicate_claim", duplicate_reason)
        local bottle = reward_view.apply_claim(view, claim("b1", "bottle", 4, "v2", 100), "v1", "e1", 100)
        assert.are.equal("对手拾取漂流瓶 · 每 5 秒刷新", bottle.text)
        assert.are.equal("stale_claim",
            select(2, reward_view.apply_claim(view, claim("b2", "bottle", 5, "v2", 80), "v1", "e1", 100)))
        assert.are.equal("invalid_claim",
            select(2, reward_view.apply_claim(view, { id = "x", item = "chest", batch = 1 }, "v1", "e1", 100)))
        assert.are.equal("stale_entry",
            select(2, reward_view.apply_claim(view, claim("c3", "chest", 9, "v2", 100), "v1", "e2", 100)))
        assert.are.equal("对手拾取漂流瓶 · 每 5 秒刷新",
            reward_view.apply_claim(view, claim("c1", "bottle", 1, "v2", 100), nil, "e1", 100).text)
        assert.are.equal("self_claim",
            select(2, reward_view.apply_claim(view, claim("b9", "bottle", 9, "v1", 100), nil, "e1", 100)))

        reward_view.apply_snapshot(view, snapshot("e1", {
            hp = 500, pickup = { id = "bottle_1", row = 11, status = "pending", at = 101 },
        }), 101)
        local changed = reward_view.apply_snapshot(view, snapshot("e2", {
            hp = 500, pickup = { id = "bottle_1", row = 11, status = "pending", at = 101 },
        }), 102)
        assert.is_true(changed.baseline)
        assert.is_true(changed.entryChanged)
        assert.are.same({}, changed.events)
        assert.are.equal("bottle_1", reward_view.describe(view, 102).pickup.id)
    end)

    it("连杀赏格与本局赏金只在增长时播报，暴雨限 2 秒并随风暴刷新、死亡清空", function()
        local view = reward_view.new()
        reward_view.apply_snapshot(view, snapshot("e1", {
            hp = 500, streak = 0, bounty = 60, bountyEarned = 0, stormUntil = 110,
        }), 100)
        assert.are.equal("击杀！ · 赏格 60 万贝里 · 本局赏金 60 万贝里",
            reward_view.apply_snapshot(view, snapshot("e1", {
                hp = 500, streak = 1, bounty = 60, bountyEarned = 60, stormUntil = 110,
            }), 100.5).events[1].text)
        assert.are.equal("双杀！ · 赏格 105 万贝里 · 本局赏金 120 万贝里",
            reward_view.apply_snapshot(view, snapshot("e1", {
                hp = 500, streak = 2, bounty = 105, bountyEarned = 120, stormUntil = 110,
            }), 101).events[1].text)
        assert.are.equal("本局赏金 180 万贝里",
            reward_view.apply_snapshot(view, snapshot("e1", {
                hp = 500, streak = 2, bounty = 105, bountyEarned = 180, stormUntil = 110,
            }), 101.2).events[1].text)
        assert.are.equal("当前赏格 140 万贝里",
            reward_view.apply_snapshot(view, snapshot("e1", {
                hp = 500, streak = 2, bounty = 140, bountyEarned = 180, stormUntil = 110,
            }), 101.4).events[1].text)
        assert.are.same({}, reward_view.apply_snapshot(view, snapshot("e1", {
            hp = 500, streak = 2, bounty = 140, bountyEarned = 180, stormUntil = 110,
        }), 101.6).events)
        local desc = reward_view.describe(view, 101.6)
        assert.are.equal("赏格 140 万贝里 · 连杀 2", desc.summaryLine)
        assert.are.equal("本局赏金 180 万贝里", desc.earnedLine)

        local rain = reward_view.new()
        reward_view.apply_snapshot(rain, snapshot("e1", {
            hp = 500, stormUntil = 110, boostUntil = 109, sealedUntil = 108, rainUntil = 120,
        }), 100)
        local rain_desc = reward_view.describe(rain, 100)
        assert.are.equal("加速 9.0s · 暴雨 2.0s", rain_desc.effectsLineA)
        assert.are.equal("风暴 10.0s · 封印 8.0s", rain_desc.effectsLineB)
        local serial = rain.rain.serial
        reward_view.apply_snapshot(rain, snapshot("e1", { hp = 500, stormUntil = 110 }), 101)
        assert.are.equal(serial, rain.rain.serial)
        assert.are.equal("1.0", string.format("%.1f", reward_view.describe(rain, 101).rainRemaining))
        reward_view.apply_snapshot(rain, snapshot("e1", { hp = 500, stormUntil = 115 }), 101.5)
        assert.is_true(rain.rain.serial > serial)
        assert.are.equal("2.0", string.format("%.1f", reward_view.describe(rain, 101.5).rainRemaining))
        assert.are.equal(0, reward_view.describe(rain, 104).rainRemaining)
        reward_view.apply_snapshot(rain, snapshot("e1", {
            hp = 0, death = { id = "death-1", reviveAt = 120 }, stormUntil = 115,
        }), 104.5)
        assert.is_nil(rain.rain)
        local dead_desc = reward_view.describe(rain, 104.5)
        assert.is_true(dead_desc.dead)
        assert.is_false(dead_desc.panelVisible)
        assert.are.equal("", dead_desc.effectsLineA)
        assert.are.equal("", dead_desc.effectsLineB)
    end)

    it("迟到的风暴快照只显示尚余的减速时间", function()
        local view = reward_view.new()
        reward_view.apply_snapshot(view, snapshot("e1", {
            hp = 500, stormUntil = 110, rainUntil = 102,
        }), 105)
        local desc = reward_view.describe(view, 105)
        assert.are.equal(0, desc.rainRemaining)
        assert.are.equal("风暴 5.0s", desc.effectsLineB)
    end)

    it("复活换出船编号清临时表现与暴雨，保留入场统计，新航次旧回包不复活", function()
        local view = reward_view.new()
        local confirmed = {
            hp = 500, streak = 2, bounty = 105, bountyEarned = 120, stormUntil = 110,
            pickup = { id = "chest_1", row = 2, status = "confirmed", at = 100 },
            killReward = { deathId = "d1", status = "confirmed", beri = 60, xpQuarters = 200 },
        }
        reward_view.apply_snapshot(view, snapshot("e1", confirmed), 100)
        assert.is_truthy(view.rain)
        local serial = view.rain.serial
        local revived = reward_view.apply_snapshot(view, snapshot("e1", {
            hp = 500, streak = 0, bounty = 60, bountyEarned = 120, stormUntil = 130,
            pickup = confirmed.pickup, killReward = confirmed.killReward,
        }, "v2"), 100.5)
        assert.is_true(revived.voyageChanged)
        assert.is_false(revived.baseline)
        assert.are.same({}, revived.events)
        assert.is_true(view.rain.serial > serial)
        assert.is_nil(view.pickup)
        assert.is_nil(view.killReward)
        local desc = reward_view.describe(view, 100.5)
        assert.are.equal("赏格 60 万贝里 · 连杀 0", desc.summaryLine)
        assert.are.equal("本局赏金 120 万贝里", desc.earnedLine)
        assert.are.equal("", desc.pickupLine)
        assert.are.equal("", desc.killLine)
        assert.are.equal("暴雨 2.0s", desc.effectsLineA)
        assert.are.equal("风暴 29.5s", desc.effectsLineB)
        local next_kill = reward_view.apply_snapshot(view, snapshot("e1", {
            hp = 500, streak = 1, bounty = 60, bountyEarned = 180, stormUntil = 130,
        }, "v2"), 101)
        assert.are.equal("击杀！ · 赏格 60 万贝里 · 本局赏金 180 万贝里", next_kill.events[1].text)
        local direct = reward_view.new()
        reward_view.apply_snapshot(direct, snapshot("e1", {
            hp = 500, streak = 1, stormUntil = 110,
        }), 100)
        assert.is_truthy(direct.rain)
        reward_view.apply_snapshot(direct, snapshot("e1", { hp = 500, streak = 0 }, "v2"), 100.5)
        assert.is_nil(direct.rain)
        assert.are.equal(0, reward_view.describe(direct, 100.5).rainRemaining)
    end)
end)

local function make_signal()
    local signal = { _handlers = {} }
    function signal:Connect(fn)
        self._handlers[#self._handlers + 1] = fn
        return {
            Disconnect = function()
                for index = #signal._handlers, 1, -1 do
                    if signal._handlers[index] == fn then table.remove(signal._handlers, index) end
                end
            end,
        }
    end
    function signal:Fire(...)
        local handlers = {}
        for index, fn in ipairs(self._handlers) do handlers[index] = fn end
        for _, fn in ipairs(handlers) do fn(...) end
    end
    return signal
end

local function copy_list(list)
    local copy = {}
    for index, value in ipairs(list) do copy[index] = value end
    return copy
end

local function make_node(kind, props)
    local node = {}
    for key, value in pairs(props or {}) do node[key] = value end
    node.Kind, node._children, node._destroyed = kind, {}, false
    node.Destroying = make_signal()
    node.Position = node.Position or { x = 0, y = 0, z = 0 }
    local methods = {}
    function methods.IsA(target, className) return target.Kind == className or className == "Unit" end
    function methods.GetChildren(target)
        local list = {}
        for _, child in ipairs(target._children) do
            if not child._destroyed then list[#list + 1] = child end
        end
        return list
    end
    function methods.FindFirstChildOfClass(target, className)
        for _, child in ipairs(target._children) do
            if not child._destroyed and child.Kind == className then return child end
        end
        return nil
    end
    function methods.SetRenderMeshWithDefaultSkin(target, uri)
        target.RenderMeshId = uri
        target.SkinId = "official://skin/" .. tostring(uri:match("(%d+)$") or "0") .. "_0"
        target._defaultSkinBound = true
    end
    function methods.RemoveFromParent(target) target.Parent = nil end
    function methods.GetPivot(target) return { Position = target.Position } end
    function methods.Destroy(target)
        if target._destroyed then return end
        target.Parent, target.Visible, target._destroyed = nil, false, true
        target.Destroying:Fire()
        for _, child in ipairs(copy_list(target._children)) do child:Destroy() end
    end
    setmetatable(node, {
        __index = methods,
        __newindex = function(target, key, value)
            if key == "Parent" then
                local old = rawget(target, "_parent")
                if old and old._children then
                    for index, child in ipairs(old._children) do
                        if child == target then table.remove(old._children, index) break end
                    end
                end
                rawset(target, "_parent", value)
                rawset(target, "Parent", value)
                if value and value._children then value._children[#value._children + 1] = target end
            else
                rawset(target, key, value)
            end
        end,
    })
    if props and props.Parent then
        local parent = props.Parent
        node.Parent = nil
        node.Parent = parent
    end
    return node
end

local function make_host(screenW, screenH, hostOpts)
    hostOpts = hostOpts or {}
    local state = { serverNow = 100, units = {}, euiCalls = 0 }
    local world = { _children = {} }
    function world:GetServerTime() return state.serverNow end
    function world:CreateUnit(kind, props)
        if state.onCreateUnit then
            local intercepted, replacement = state.onCreateUnit(kind, props)
            if intercepted then return replacement end
        end
        if kind:match("^EUI") then state.euiCalls = state.euiCalls + 1 end
        local node = make_node(kind, props)
        if node.Parent == nil then node.Parent = world end
        state.units[#state.units + 1] = node
        return node
    end
    local screen = make_node("EUILayout", { Name = "EuiRoot", Size = { x = screenW, y = screenH } })
    local manager = {
        GetRootNode = function() return screen end,
        GetDeviceResolution = function() return { x = screenW, y = screenH } end,
    }
    local ship = make_node("WorldUnit", { Name = "己船", Position = { x = 15, y = 0, z = 25 } })
    local shipPresentation = { get_bound_ship_unit = function() return ship end }
    local services = {
        World = world,
        Players = { LocalPlayer = { PlayerGui = { EuiManager = manager } } },
    }
    local env
    env = setmetatable({
        game = {
            GetService = function(_, name) return services[name] end,
            CreateUnit = function(_, kind, props) return world:CreateUnit(kind, props) end,
        },
        Vector2 = { New = function(x, y) return { x = x, y = y } end },
        Vector3 = { New = function(x, y, z) return { x = x, y = y, z = z } end },
        Color = { New = function(r, g, b, a) return { r = r, g = g, b = b, a = a } end },
        Color3 = { FromRGB = function(r, g, b) return { r = r, g = g, b = b, _kind = "Color3" } end },
        MaterialParam = not hostOpts.noMaterialParam and {
            New = function(props)
                local copy = { _kind = "MaterialParam" }
                for k, v in pairs(props or {}) do copy[k] = v end
                return copy
            end,
        } or nil,
        Enums = {
            EUITextHorizontalAlignment = { Left = 0, Center = 1, Right = 2 },
            EUITextVerticalAlignment = { Center = 1 },
        },
    }, { __index = _G })
    env._G = hostOpts.isolateGlobalTable and {} or env
    env.require = function(name)
        if name:match("^client%.") then
            return assert(loadfile(name:gsub("%.", "/") .. ".lua", "t", env))()
        end
        return require(name)
    end
    local module = env.require("client.host.reward_presenter")
    local presenter = module.new({ world = world, shipPresentation = shipPresentation })
    local runtime = { elapsedSeconds = 0, syncState = { currentSnapshot = nil, characterId = "char-1" } }
    local function hooks_with(base)
        local hooks = module.compose_runtime_hooks(presenter, base or {})
        runtime.hooks = hooks
        return hooks
    end
    local function tick(seconds)
        state.serverNow = state.serverNow + seconds
        runtime.elapsedSeconds = runtime.elapsedSeconds + seconds
        runtime.hooks.onHeartbeat(runtime, seconds, runtime.elapsedSeconds)
    end
    return {
        presenter = presenter, world = world, state = state, ship = ship, runtime = runtime,
        hooks_with = hooks_with, tick = tick,
    }
end

local function find_unit(state, name)
    for _, unit in ipairs(state.units) do
        if not unit._destroyed and unit.Name == name then return unit end
    end
    return nil
end

local function active_effect_count(state)
    local count = 0
    for _, unit in ipairs(state.units) do
        if not unit._destroyed and unit.Kind == "EffectUnit" and unit.Visible ~= false then
            count = count + 1
        end
    end
    return count
end

local function alive_count(state, kind)
    local count = 0
    for _, unit in ipairs(state.units) do
        if not unit._destroyed and unit.Kind == kind then count = count + 1 end
    end
    return count
end

local function alive_matching(state, kind, prefix)
    local count = 0
    for _, unit in ipairs(state.units) do
        if not unit._destroyed and unit.Kind == kind
            and (prefix == nil or (type(unit.Name) == "string" and unit.Name:sub(1, #prefix) == prefix)) then
            count = count + 1
        end
    end
    return count
end

local function created_count(state, kind, name)
    local count = 0
    for _, unit in ipairs(state.units) do
        if unit.Kind == kind and (name == nil or unit.Name == name) then count = count + 1 end
    end
    return count
end

local function created_matching(state, kind, prefix)
    local count = 0
    for _, unit in ipairs(state.units) do
        if unit.Kind == kind
            and (prefix == nil or (type(unit.Name) == "string" and unit.Name:sub(1, #prefix) == prefix)) then
            count = count + 1
        end
    end
    return count
end

local function alive_beacon_count(state)
    return alive_matching(state, "RenderUnit", "fx_宝箱光柱_")
        + alive_matching(state, "RenderUnit", "fx_漂流瓶水圈_")
end

local function created_beacon_count(state)
    return created_matching(state, "RenderUnit", "fx_宝箱光柱_")
        + created_matching(state, "RenderUnit", "fx_漂流瓶水圈_")
end

local function model_by_id(models, id)
    for _, model in ipairs(models) do
        if model.id == id then return model end
    end
    return nil
end

local function node_rect(node)
    local anchor = node.Anchor or { x = 0.5, y = 0.5 }
    return {
        left = node.Position.x - node.Size.x * anchor.x,
        top = node.Position.y - node.Size.y * anchor.y,
        width = node.Size.x, height = node.Size.y,
    }
end

local function rects_overlap(a, b)
    return a.left < b.left + b.width and a.left + a.width > b.left
        and a.top < b.top + b.height and a.top + a.height > b.top
end

local function apply_snapshot(h, hooks, combat, voyageId)
    local snap = snapshot("e1", combat, voyageId)
    h.runtime.syncState.currentSnapshot = snap
    hooks.onSnapshotApplied(h.runtime, snap)
    return snap
end

describe("M1 奖励宿主表现与生命周期", function()
    it("require/new 不建节点；基线只显示紧凑状态面板且不抢触控", function()
        local h = make_host(1280, 720)
        assert.are.equal(0, #h.state.units)
        assert.are.equal(0, h.state.euiCalls)
        local hooks = h.hooks_with({})
        apply_snapshot(h, hooks, {
            hp = 500, streak = 0, bounty = 60, bountyEarned = 0, shieldUntil = 105,
            pickup = { id = "chest_1", row = 2, status = "pending", at = 100 },
            killReward = { deathId = "d1", status = "pending", beri = 60, xpQuarters = 200 },
        })
        assert.is_true(h.presenter.uiBuilt)
        assert.is_true(find_unit(h.state, "panel_奖励状态").Visible)
        assert.is_false(find_unit(h.state, "panel_奖励提示").Visible)
        assert.is_nil(h.presenter:get_notice())
        assert.are.equal("赏格 60 万贝里 · 连杀 0", h.presenter.labels.summary.Text)
        assert.are.equal("本局赏金 0 万贝里", h.presenter.labels.earned.Text)
        assert.are.equal("击沉收益 · 待核对 · 60 万贝里 + 50 经验", h.presenter.labels.kill.Text)
        assert.are.equal("宝箱 · 待核对 · 300 万贝里", h.presenter.labels.pickup.Text)
        assert.are.equal("护盾 5.0s", h.presenter.labels.effectsA.Text)
        local root = find_unit(h.state, "panel_奖励反馈")
        assert.is_false(root.TouchEnabled)
        assert.is_false(root.SwallowTouchEnabled)
        for _, name in ipairs({
            "panel_奖励状态", "panel_奖励提示", "label_奖励提示", "label_奖励摘要",
        }) do
            assert.is_false(find_unit(h.state, name).TouchEnabled)
        end
        hooks.onStop(h.runtime)
    end)

    it("动态模型随区域对象增删、移动与批次更换重建，探针接口可查询", function()
        local h = make_host(1280, 720)
        local hooks = h.hooks_with({})
        apply_snapshot(h, hooks, { hp = 500 })
        local chest = {
            kind = "pickup", id = "chest_a", item = "chest", batch = 1,
            position = { x = 12, y = 0, z = 24 },
        }
        local bottle = {
            kind = "pickup", id = "bottle_b", item = "bottle", batch = 7,
            position = { x = -3, y = 0, z = 8 },
        }
        hooks.onAreaChanged(h.runtime, { chest_a = chest, bottle_b = bottle }, nil)
        local models = h.presenter:get_models()
        assert.are.equal(2, #models)
        assert.are.same({ "bottle_b", "chest_a" }, { models[1].id, models[2].id })
        local chest_model = model_by_id(models, "chest_a")
        assert.are.equal("official://mesh/56715", chest_model.meshUri)
        assert.are.equal("official://mesh/55502", model_by_id(models, "bottle_b").meshUri)
        local bottle_unit = find_unit(h.state, model_by_id(models, "bottle_b").unitName)
        assert.are.equal(0.12, bottle_unit.Scale.x)
        local chest_unit = find_unit(h.state, chest_model.unitName)
        assert.are.equal("RenderUnit", chest_unit.Kind)
        assert.is_false(chest_unit.CanCollide)
        assert.is_false(chest_unit.CanQuery)
        assert.is_false(chest_unit.CanTouch)
        assert.is_false(chest_unit.PhysicsActive)
        assert.are.equal(0.15, chest_unit.Position.y)
        assert.are.equal(24, chest_unit.Position.z)
        assert.are.equal(1.0, chest_unit.Scale.x)

        hooks.onAreaChanged(h.runtime, { chest_a = chest, bottle_b = bottle }, nil)
        assert.are.equal(2, alive_matching(h.state, "RenderUnit", "pickup_"))
        assert.are.equal(2, alive_beacon_count(h.state))
        assert.are.equal(4, alive_count(h.state, "RenderUnit"))
        assert.are.equal(1, alive_count(h.state, "SkinUnit"))
        assert.are.equal(2, created_matching(h.state, "RenderUnit", "pickup_"))
        assert.are.equal(2, created_beacon_count(h.state))
        local moved = {
            kind = "pickup", id = "chest_a", item = "chest", batch = 1,
            position = { x = 20, y = 0, z = 30 },
        }
        hooks.onAreaChanged(h.runtime, { chest_a = moved, bottle_b = bottle }, nil)
        assert.are.equal(20, chest_unit.Position.x)
        assert.are.equal(0.15, chest_unit.Position.y)
        assert.are.equal(30, chest_unit.Position.z)
        assert.are.equal(2, created_matching(h.state, "RenderUnit", "pickup_"))
        assert.are.equal(2, created_beacon_count(h.state))

        hooks.onAreaChanged(h.runtime, { chest_a = moved }, nil)
        assert.are.equal(1, #h.presenter:get_models())
        assert.are.equal("chest_a", h.presenter:get_models()[1].id)
        assert.are.equal(1, alive_matching(h.state, "RenderUnit", "pickup_"))
        assert.are.equal(1, alive_beacon_count(h.state))
        assert.are.equal(0, alive_count(h.state, "SkinUnit"))
        local new_batch = {
            kind = "pickup", id = "chest_a", item = "chest", batch = 2,
            position = { x = 20, y = 0, z = 30 },
        }
        hooks.onAreaChanged(h.runtime, { chest_a = new_batch }, nil)
        local rebuilt = h.presenter:get_models()
        assert.are.equal(1, #rebuilt)
        assert.are.equal(2, rebuilt[1].batch)
        assert.are.equal(3, created_matching(h.state, "RenderUnit", "pickup_"))
        assert.are.equal(3, created_beacon_count(h.state))
        assert.are.equal(1, alive_matching(h.state, "RenderUnit", "pickup_"))
        assert.are.equal(1, alive_beacon_count(h.state))

        hooks.onAreaChanged(h.runtime, {
            bad = { kind = "pickup", id = "bad", item = "chest", batch = 1, position = { x = 0, y = 0 } },
            ship = { kind = "ship", id = "ship", position = { x = 0, y = 0, z = 0 } },
            missing = { kind = "pickup", id = "missing", item = "bottle", batch = 1 },
        }, nil)
        assert.are.same({}, h.presenter:get_models())
        assert.are.equal(0, alive_count(h.state, "RenderUnit"))
        assert.are.equal(0, alive_count(h.state, "SkinUnit"))
        hooks.onStop(h.runtime)
    end)

    it("宝箱光柱与漂流瓶单环水圈按精调规格 1:1 创建、同步位移且只写 ModelColor1", function()
        local h = make_host(1280, 720)
        local hooks = h.hooks_with({})
        apply_snapshot(h, hooks, { hp = 500 })
        local chest = {
            kind = "pickup", id = "chest_ne", item = "chest", batch = 1,
            position = { x = 150, y = 1.2, z = 150 },
        }
        local bottle = {
            kind = "pickup", id = "bottle_east", item = "bottle", batch = 3,
            position = { x = 175, y = 0, z = 75 },
        }
        hooks.onAreaChanged(h.runtime, { chest_ne = chest, bottle_east = bottle }, nil)

        local models = h.presenter:get_models()
        local chestModel = model_by_id(models, "chest_ne")
        local bottleModel = model_by_id(models, "bottle_east")
        assert.are.equal("fx_宝箱光柱_chest_ne", chestModel.beaconUnitName)
        assert.are.equal("official://mesh/54531", chestModel.beaconUri)
        assert.are.equal("fx_漂流瓶水圈_bottle_east", bottleModel.beaconUnitName)
        assert.are.equal("official://mesh/59269", bottleModel.beaconUri)

        local chestBeacon = find_unit(h.state, "fx_宝箱光柱_chest_ne")
        assert.is_truthy(chestBeacon)
        assert.are.equal("RenderUnit", chestBeacon.Kind)
        assert.are.equal(h.world, chestBeacon.Parent)
        assert.are.equal("official://mesh/54531", chestBeacon.RenderMeshId)
        assert.is_false(chestBeacon.CastShadow)
        assert.is_false(chestBeacon.CanCollide)
        assert.is_false(chestBeacon.CanQuery)
        assert.is_false(chestBeacon.CanTouch)
        assert.is_false(chestBeacon.PhysicsActive)
        assert.is_false(chestBeacon.UseSkinList)
        assert.is_true(chestBeacon._defaultSkinBound)
        assert.is_near(150, chestBeacon.Position.x, 1e-6)
        assert.is_near(1.35, chestBeacon.Position.y, 1e-6)
        assert.is_near(150, chestBeacon.Position.z, 1e-6)
        assert.is_near(0.56, chestBeacon.Scale.x, 1e-6)
        assert.is_near(1.508, chestBeacon.Scale.y, 1e-6)
        assert.is_near(0.56, chestBeacon.Scale.z, 1e-6)
        assert.is_near(0.58, chestBeacon.ModelAlpha, 1e-6)
        assert.are.same({ r = 255, g = 224, b = 132, _kind = "Color3" }, chestBeacon.ModelColor1)
        assert.is_nil(chestBeacon.ModelColor2)
        assert.is_nil(chestBeacon.ModelColor3)
        assert.is_nil(chestBeacon.ModelColor4)

        local bottleBeacon = find_unit(h.state, "fx_漂流瓶水圈_bottle_east")
        assert.is_truthy(bottleBeacon)
        assert.are.equal("RenderUnit", bottleBeacon.Kind)
        assert.are.equal(h.world, bottleBeacon.Parent)
        assert.are.equal("official://mesh/59269", bottleBeacon.RenderMeshId)
        assert.is_false(bottleBeacon.CastShadow)
        assert.is_false(bottleBeacon.CanCollide)
        assert.is_false(bottleBeacon.CanQuery)
        assert.is_false(bottleBeacon.CanTouch)
        assert.is_false(bottleBeacon.PhysicsActive)
        assert.is_near(175, bottleBeacon.Position.x, 1e-6)
        assert.is_near(0.20, bottleBeacon.Position.y, 1e-6)
        assert.is_near(75, bottleBeacon.Position.z, 1e-6)
        assert.is_near(0.60, bottleBeacon.Scale.x, 1e-6)
        assert.is_near(0.08, bottleBeacon.Scale.y, 1e-6)
        assert.is_near(0.60, bottleBeacon.Scale.z, 1e-6)
        assert.is_nil(bottleBeacon.ModelColor2)
        assert.is_nil(bottleBeacon.ModelColor3)
        assert.is_nil(bottleBeacon.ModelColor4)

        local ringSkin = bottleBeacon:FindFirstChildOfClass("SkinUnit")
        assert.is_truthy(ringSkin)
        assert.are.equal(bottleBeacon, ringSkin.Parent)
        assert.is_false(ringSkin.UseSkinList)
        assert.are.equal("official://skin/59269_0", ringSkin.SkinId)
        assert.are.same({ r = 212, g = 246, b = 236, _kind = "Color3" }, ringSkin.ModelColor1)
        assert.is_nil(ringSkin.ModelColor2)
        assert.is_nil(ringSkin.ModelColor3)
        assert.is_nil(ringSkin.ModelColor4)
        assert.is_table(ringSkin.MaterialParam)
        assert.are.equal("MaterialParam", ringSkin.MaterialParam._kind)
        assert.are.equal(2, ringSkin.MaterialParam.MaterialTransparentMode)
        assert.is_near(0.46, ringSkin.MaterialParam.MaterialAlpha, 1e-6)
        assert.is_near(1.2, ringSkin.MaterialParam.MaterialEmissiveIntensity1, 1e-6)

        -- 同包幂等与位移同步（不重建；宝箱 y+0.15，漂流瓶恒定 y=0.20）
        hooks.onAreaChanged(h.runtime, { chest_ne = chest, bottle_east = bottle }, nil)
        assert.are.equal(2, created_beacon_count(h.state))
        hooks.onAreaChanged(h.runtime, {
            chest_ne = {
                kind = "pickup", id = "chest_ne", item = "chest", batch = 1,
                position = { x = 160, y = 2.5, z = 140 },
            },
            bottle_east = {
                kind = "pickup", id = "bottle_east", item = "bottle", batch = 3,
                position = { x = 180, y = 0.5, z = 90 },
            },
        }, nil)
        assert.are.equal(2, created_beacon_count(h.state))
        assert.is_near(160, chestBeacon.Position.x, 1e-6)
        assert.is_near(2.65, chestBeacon.Position.y, 1e-6)
        assert.is_near(140, chestBeacon.Position.z, 1e-6)
        assert.is_near(180, bottleBeacon.Position.x, 1e-6)
        assert.is_near(0.20, bottleBeacon.Position.y, 1e-6)
        assert.is_near(90, bottleBeacon.Position.z, 1e-6)

        -- 拾取/击破与换 batch 零孤儿
        hooks.onAreaChanged(h.runtime, {
            chest_ne = {
                kind = "pickup", id = "chest_ne", item = "chest", batch = 2,
                position = { x = 160, y = 2.5, z = 140 },
            },
        }, nil)
        assert.is_true(chestBeacon._destroyed)
        assert.is_false(chestBeacon.Visible)
        assert.is_nil(chestBeacon.Parent)
        assert.is_true(bottleBeacon._destroyed)
        assert.is_false(bottleBeacon.Visible)
        assert.is_nil(bottleBeacon.Parent)
        assert.is_true(ringSkin._destroyed)
        assert.are.equal(1, alive_matching(h.state, "RenderUnit", "pickup_"))
        assert.are.equal(1, alive_beacon_count(h.state))
        assert.are.equal(0, alive_count(h.state, "SkinUnit"))
        assert.are_not.equal(chestBeacon, find_unit(h.state, "fx_宝箱光柱_chest_ne"))

        hooks.onStop(h.runtime)
        assert.are.equal(0, alive_count(h.state, "RenderUnit"))
        assert.are.equal(0, alive_count(h.state, "SkinUnit"))
    end)

    it("漂流瓶水圈不依赖 rawget(_G) 读取 MaterialParam，缺失时安全降级且皮肤 URI 随目录推导", function()
        local official_catalog = require("common.assets.official_catalog")
        local ringMesh = official_catalog.get_entry("scene_bottle_ring").assetUri
        local expectedSkin = "official://skin/" .. assert(ringMesh:match("^official://mesh/(%d+)$")) .. "_0"

        local isolated = make_host(1280, 720, { isolateGlobalTable = true })
        local hooks = isolated.hooks_with({})
        apply_snapshot(isolated, hooks, { hp = 500 })
        hooks.onAreaChanged(isolated.runtime, {
            b1 = { kind = "pickup", id = "b1", item = "bottle", batch = 1, position = { x = 10, y = 0, z = 20 } },
        }, nil)
        local beacon = find_unit(isolated.state, "fx_漂流瓶水圈_b1")
        local skin = assert(beacon and beacon:FindFirstChildOfClass("SkinUnit"))
        assert.are.equal(expectedSkin, skin.SkinId)
        assert.are.equal("MaterialParam", skin.MaterialParam._kind)
        assert.are.equal(2, skin.MaterialParam.MaterialTransparentMode)
        hooks.onStop(isolated.runtime)

        local fallback = make_host(1280, 720, { noMaterialParam = true })
        local fbHooks = fallback.hooks_with({})
        apply_snapshot(fallback, fbHooks, { hp = 500 })
        fbHooks.onAreaChanged(fallback.runtime, {
            b2 = { kind = "pickup", id = "b2", item = "bottle", batch = 1, position = { x = 10, y = 0, z = 20 } },
        }, nil)
        local fbBeacon = find_unit(fallback.state, "fx_漂流瓶水圈_b2")
        local fbSkin = assert(fbBeacon and fbBeacon:FindFirstChildOfClass("SkinUnit"))
        assert.is_nil(fbSkin.MaterialParam._kind)
        assert.are.equal(2, fbSkin.MaterialParam.MaterialTransparentMode)
        fbHooks.onStop(fallback.runtime)
    end)

    it("伴生 beaconUnit 在切 scope、root.Destroying 与 stop 全路径零孤儿，伴生创建失败安全降级", function()
        local h = make_host(1280, 720)
        local hooks = h.hooks_with({})
        local objects = {
            chest_a = { kind = "pickup", id = "chest_a", item = "chest", batch = 1, position = { x = 10, y = 1.2, z = 20 } },
            bottle_b = { kind = "pickup", id = "bottle_b", item = "bottle", batch = 1, position = { x = -10, y = 0, z = 15 } },
        }
        h.runtime.syncState.area = { objects = objects }
        apply_snapshot(h, hooks, { hp = 500 }, "v1")
        assert.are.equal(2, alive_matching(h.state, "RenderUnit", "pickup_"))
        assert.are.equal(2, alive_beacon_count(h.state))
        assert.are.equal(1, alive_count(h.state, "SkinUnit"))

        -- 切 scope（voyageId 变更）清旧建新零孤儿
        local oldChestBeacon = find_unit(h.state, "fx_宝箱光柱_chest_a")
        local oldBottleBeacon = find_unit(h.state, "fx_漂流瓶水圈_bottle_b")
        apply_snapshot(h, hooks, { hp = 500 }, "v2")
        assert.is_true(oldChestBeacon._destroyed)
        assert.is_true(oldBottleBeacon._destroyed)
        assert.are.equal(2, alive_beacon_count(h.state))
        assert.are.equal(1, alive_count(h.state, "SkinUnit"))

        -- 切 scope（connectionEpoch 变更，空区域清零）
        h.runtime.syncState.area = { objects = {} }
        local epochSnap = snapshot("e1", { hp = 500 }, "v2")
        epochSnap.connectionEpoch = 2
        h.runtime.syncState.currentSnapshot = epochSnap
        hooks.onSnapshotApplied(h.runtime, epochSnap)
        assert.are.equal(0, alive_count(h.state, "RenderUnit"))
        assert.are.equal(0, alive_count(h.state, "SkinUnit"))

        -- root.Destroying 清空全部主模型与伴生节点
        h.runtime.syncState.area = { objects = objects }
        hooks.onAreaChanged(h.runtime, objects, nil)
        assert.are.equal(2, alive_beacon_count(h.state))
        assert.are.equal(1, alive_count(h.state, "SkinUnit"))
        local root = find_unit(h.state, "panel_奖励反馈")
        root:Destroy()
        assert.are.equal(0, alive_count(h.state, "RenderUnit"))
        assert.are.equal(0, alive_count(h.state, "SkinUnit"))

        -- 伴生创建失败（返回 nil / 抛错）与子 SkinUnit 失败均仅降级，不阻断主模型
        h.state.onCreateUnit = function(kind, props)
            if kind == "RenderUnit" and props and type(props.Name) == "string" then
                if props.Name:find("fx_宝箱光柱_", 1, true) then return true, nil end
                if props.Name:find("fx_漂流瓶水圈_", 1, true) then error("beacon_boom") end
            end
            return false
        end
        hooks.onAreaChanged(h.runtime, objects, nil)
        local degradedModels = h.presenter:get_models()
        assert.are.equal(2, #degradedModels)
        assert.are.equal(2, alive_matching(h.state, "RenderUnit", "pickup_"))
        assert.are.equal(0, alive_beacon_count(h.state))
        assert.is_nil(model_by_id(degradedModels, "chest_a").beaconUnitName)
        assert.is_nil(model_by_id(degradedModels, "chest_a").beaconUri)
        assert.is_nil(model_by_id(degradedModels, "bottle_b").beaconUnitName)
        assert.is_nil(model_by_id(degradedModels, "bottle_b").beaconUri)
        -- 降级状态下位移与销毁照常执行无报错
        hooks.onAreaChanged(h.runtime, {
            chest_a = { kind = "pickup", id = "chest_a", item = "chest", batch = 1, position = { x = 30, y = 1.2, z = 40 } },
        }, nil)
        assert.are.equal(1, alive_matching(h.state, "RenderUnit", "pickup_"))
        assert.are.equal(30, find_unit(h.state, "pickup_宝箱_chest_a").Position.x)

        -- 漂流瓶子 SkinUnit 创建抛错也不阻断主模型，销毁时零孤儿
        h.state.onCreateUnit = function(kind)
            if kind == "SkinUnit" then error("skin_boom") end
            return false
        end
        hooks.onAreaChanged(h.runtime, { bottle_b = objects.bottle_b }, nil)
        assert.are.equal(1, alive_matching(h.state, "RenderUnit", "pickup_"))
        assert.are.equal(1, alive_matching(h.state, "RenderUnit", "fx_漂流瓶水圈_"))
        assert.are.equal(0, alive_count(h.state, "SkinUnit"))

        hooks.onStop(h.runtime)
        assert.are.equal(0, alive_count(h.state, "RenderUnit"))
        assert.are.equal(0, alive_count(h.state, "SkinUnit"))
        -- stop 后不再创建任何节点
        h.state.onCreateUnit = nil
        hooks.onAreaChanged(h.runtime, objects, nil)
        assert.are.equal(0, alive_count(h.state, "RenderUnit"))
    end)

    it("本人领取只走 combat.pickup，对手领取短暂提示并去重，收益与进展串行播报", function()
        local h = make_host(1280, 720)
        local hooks = h.hooks_with({})
        apply_snapshot(h, hooks, { hp = 500, streak = 0, bounty = 60, bountyEarned = 0 })
        hooks.onPickupClaim(h.runtime, claim("chest_1", "chest", 1, "v1", 100))
        assert.is_nil(h.presenter:get_notice())
        hooks.onPickupClaim(h.runtime, claim("chest_1", "chest", 1, "v2", 100))
        local notice = h.presenter:get_notice()
        assert.are.equal("对手开启宝箱 · 180 秒后刷新", notice.text)
        assert.are.equal("claim", notice.kind)
        assert.is_true(notice.remaining > 2.0)
        assert.is_true(find_unit(h.state, "panel_奖励提示").Visible)
        assert.are.equal("对手开启宝箱 · 180 秒后刷新", find_unit(h.state, "label_奖励提示").Text)
        hooks.onPickupClaim(h.runtime, claim("chest_1", "chest", 1, "v2", 100))
        assert.are.equal("duplicate_claim",
            select(2, h.presenter:on_pickup_claim(h.runtime, claim("chest_1", "chest", 1, "v2", 100))))
        assert.are.equal("stale_claim",
            select(2, h.presenter:on_pickup_claim(h.runtime, claim("old", "chest", 9, "v2", 80))))
        h.tick(2.3)
        assert.is_nil(h.presenter:get_notice())
        assert.is_false(find_unit(h.state, "panel_奖励提示").Visible)

        hooks.onPickupClaim(h.runtime, claim("bottle_2", "bottle", 5, "v2", 102.3))
        assert.are.equal("对手拾取漂流瓶 · 每 5 秒刷新", h.presenter:get_notice().text)
        h.tick(2.3)
        assert.is_nil(h.presenter:get_notice())
        apply_snapshot(h, hooks, {
            hp = 500, streak = 0, bounty = 60, bountyEarned = 0,
            pickup = { id = "chest_1", row = 2, status = "pending", at = 102.3 },
        })
        assert.are.equal("宝箱奖励待核对：300 万贝里", h.presenter:get_notice().text)
        assert.are.equal("pending", h.presenter:get_notice().kind)
        apply_snapshot(h, hooks, {
            hp = 500, streak = 2, bounty = 105, bountyEarned = 120,
            pickup = { id = "chest_1", row = 2, status = "confirmed", at = 102.3 },
            killReward = { deathId = "d1", status = "pending", beri = 60, xpQuarters = 200 },
        })
        assert.are.equal("confirmed", h.presenter:get_notice().kind)
        h.tick(2.6)
        assert.are.equal("宝箱奖励已到账：300 万贝里", h.presenter:get_notice().text)
        assert.are.equal("confirmed", h.presenter:get_notice().kind)
        assert.are.equal("赏格 105 万贝里 · 连杀 2", h.presenter.labels.summary.Text)
        assert.are.equal("本局赏金 120 万贝里", h.presenter.labels.earned.Text)
        assert.are.equal("宝箱 · 已到账 · 300 万贝里", h.presenter.labels.pickup.Text)
        assert.are.equal("击沉收益 · 待核对 · 60 万贝里 + 50 经验", h.presenter.labels.kill.Text)
        h.tick(2.8)
        assert.are.equal("击沉收益待核对：60 万贝里 + 50 经验", h.presenter:get_notice().text)
        h.tick(2.7)
        assert.are.equal("双杀！", h.presenter:get_notice().text)
        h.tick(2.6)
        assert.is_nil(h.presenter:get_notice())

        apply_snapshot(h, hooks, {
            hp = 500, streak = 2, bounty = 105, bountyEarned = 120,
            pickup = { id = "chest_1", row = 2, status = "confirmed", at = 102.3 },
            killReward = { deathId = "d1", status = "confirmed", beri = 60, xpQuarters = 200 },
        })
        assert.are.equal("击沉收益已到账：60 万贝里 + 50 经验", h.presenter:get_notice().text)
        assert.are.equal("击沉收益 · 已到账 · 60 万贝里 + 50 经验", h.presenter.labels.kill.Text)
        apply_snapshot(h, hooks, {
            hp = 500, streak = 2, bounty = 105, bountyEarned = 120,
            pickup = { id = "chest_1", row = 2, status = "confirmed", at = 102.3 },
            killReward = { deathId = "d1", status = "confirmed", beri = 60, xpQuarters = 200 },
        })
        assert.are.equal("击沉收益已到账：60 万贝里 + 50 经验", h.presenter:get_notice().text)
        hooks.onStop(h.runtime)
    end)

    it("暴雨最多 2 秒并随风暴刷新，死亡清模型与提示，复活后按区域快照重建", function()
        local h = make_host(1280, 720)
        local hooks = h.hooks_with({})
        local chest = {
            kind = "pickup", id = "chest_a", item = "chest", batch = 1,
            position = { x = 12, y = 0, z = 24 },
        }
        h.runtime.syncState.area = { objects = { chest_a = chest } }
        apply_snapshot(h, hooks, {
            hp = 500, stormUntil = 110, pickup = { id = "bottle_1", row = 16, status = "confirmed", at = 100 },
        })
        hooks.onAreaChanged(h.runtime, h.runtime.syncState.area.objects, nil)
        assert.are.equal(1, alive_matching(h.state, "RenderUnit", "pickup_"))
        assert.are.equal(1, alive_beacon_count(h.state))
        local rain_unit = find_unit(h.state, "fx_奖励暴雨")
        assert.is_truthy(rain_unit)
        assert.are.equal("official://effect/1850", rain_unit.EffectId)
        assert.are.equal(0, rain_unit.Duration)
        assert.is_true(rain_unit.ForceLoop)
        assert.are.equal(2, rain_unit.Scale.x)
        assert.are.equal(h.ship, rain_unit.Parent)
        assert.are.equal(6, rain_unit.PivotLocalOffset.y)
        assert.is_true(h.presenter.labels.effectsA.Text:find("暴雨", 1, true) ~= nil)
        h.tick(1.9)
        assert.is_false(rain_unit._destroyed)
        h.tick(0.2)
        assert.is_false(rain_unit.Visible)
        assert.are.equal(h.world, rain_unit.Parent)
        assert.are.equal(1, created_count(h.state, "EffectUnit", "fx_奖励暴雨"))

        apply_snapshot(h, hooks, { hp = 500, stormUntil = 110 })
        h.tick(0.1)
        assert.are.equal(1, created_count(h.state, "EffectUnit", "fx_奖励暴雨"))
        apply_snapshot(h, hooks, { hp = 500, stormUntil = 115 })
        assert.are.equal(1, created_count(h.state, "EffectUnit", "fx_奖励暴雨"))
        local refreshed = find_unit(h.state, "fx_奖励暴雨")
        h.ship.Position = { x = 30, y = 0, z = 40 }
        h.tick(0.2)
        assert.are.equal(rain_unit, refreshed)
        assert.are.equal(h.ship, refreshed.Parent)
        assert.are.equal(6, refreshed.PivotLocalOffset.y)

        apply_snapshot(h, hooks, {
            hp = 500, stormUntil = 115,
            pickup = { id = "bottle_2", row = 13, status = "confirmed", at = 105 },
            killReward = { deathId = "d2", status = "pending", beri = 60, xpQuarters = 200 },
        })
        assert.is_truthy(h.presenter:get_notice())
        apply_snapshot(h, hooks, {
            hp = 0, death = { id = "death-1", reviveAt = 130 }, stormUntil = 115,
        })
        assert.is_nil(h.presenter:get_notice())
        assert.are.equal(0, alive_count(h.state, "RenderUnit"))
        assert.are.equal(0, active_effect_count(h.state))
        assert.is_false(find_unit(h.state, "panel_奖励状态").Visible)
        assert.is_false(find_unit(h.state, "panel_奖励提示").Visible)
        h.tick(0.1)
        assert.are.equal(0, active_effect_count(h.state))

        apply_snapshot(h, hooks, { hp = 500 }, "v2")
        assert.are.equal(1, alive_matching(h.state, "RenderUnit", "pickup_"))
        assert.are.equal(1, alive_beacon_count(h.state))
        assert.are.equal(0, active_effect_count(h.state))
        hooks.onStop(h.runtime)
        assert.are.equal(0, alive_count(h.state, "RenderUnit"))
        assert.are.equal(0, active_effect_count(h.state))
    end)

    it("角色移除与 stop 清理全部节点、模型、暴雨、提示与连接，并保留既有 hooks", function()
        local h = make_host(1280, 720)
        local calls = {}
        local base = {
            onSnapshotApplied = function() calls[#calls + 1] = "snapshot" end,
            onAreaChanged = function() calls[#calls + 1] = "area" end,
            onPickupClaim = function() calls[#calls + 1] = "claim" end,
            onHeartbeat = function() calls[#calls + 1] = "heartbeat" end,
            onCharacterRemoving = function() calls[#calls + 1] = "char" end,
            onStop = function() calls[#calls + 1] = "stop" end,
        }
        local hooks = h.hooks_with(base)
        apply_snapshot(h, hooks, {
            hp = 500, stormUntil = 110,
            pickup = { id = "chest_1", row = 2, status = "confirmed", at = 100 },
        })
        hooks.onAreaChanged(h.runtime, {
            chest_a = { kind = "pickup", id = "chest_a", item = "chest", batch = 1, position = { x = 1, y = 0, z = 1 } },
        }, nil)
        hooks.onPickupClaim(h.runtime, claim("bottle_2", "bottle", 2, "v2", 100))
        assert.are.same({ "snapshot", "area", "claim" }, calls)
        assert.are.equal(1, alive_matching(h.state, "RenderUnit", "pickup_"))
        assert.are.equal(1, alive_beacon_count(h.state))
        assert.are.equal(1, active_effect_count(h.state))
        assert.is_truthy(h.presenter:get_notice())

        local ui_nodes = {}
        for _, unit in ipairs(h.state.units) do
            if unit.Kind:match("^EUI") then ui_nodes[#ui_nodes + 1] = unit end
        end
        hooks.onCharacterRemoving(h.runtime)
        assert.are.equal("char", calls[4])
        assert.is_true(h.presenter.pausedForCharacter)
        assert.is_nil(h.presenter:get_notice())
        assert.are.equal(0, alive_count(h.state, "RenderUnit"))
        assert.are.equal(0, active_effect_count(h.state))
        assert.is_false(find_unit(h.state, "panel_奖励状态").Visible)
        assert.is_false(find_unit(h.state, "panel_奖励提示").Visible)
        assert.is_true(#ui_nodes > 0)

        hooks.onStop(h.runtime)
        assert.are.equal("stop", calls[5])
        assert.is_true(h.presenter.stopped)
        for _, unit in ipairs(ui_nodes) do assert.is_true(unit._destroyed) end
        assert.are.equal(0, alive_count(h.state, "RenderUnit"))
        assert.are.equal(0, active_effect_count(h.state))
        assert.are.equal(0, #h.presenter.connections)
        assert.are.equal(0, #h.presenter.nodes)
        h.presenter:stop()
        assert.are.same({ "snapshot", "area", "claim", "char", "stop" }, calls)
    end)

    it("角色重建后解除暂停，从当前区域恢复模型、暴雨与状态面板", function()
        local h = make_host(1280, 720)
        local hooks = h.hooks_with({})
        local chest = {
            kind = "pickup", id = "chest_a", item = "chest", batch = 1,
            position = { x = 12, y = 0, z = 24 },
        }
        h.runtime.syncState.area = { objects = { chest_a = chest } }
        apply_snapshot(h, hooks, {
            hp = 500, stormUntil = 110,
            pickup = { id = "bottle_1", row = 13, status = "confirmed", at = 100 },
        })
        hooks.onAreaChanged(h.runtime, h.runtime.syncState.area.objects, nil)
        assert.are.equal(1, alive_matching(h.state, "RenderUnit", "pickup_"))
        assert.are.equal(1, alive_beacon_count(h.state))
        assert.are.equal(1, active_effect_count(h.state))
        h.runtime.syncState.characterId = nil
        hooks.onCharacterRemoving(h.runtime)
        assert.is_true(h.presenter.pausedForCharacter)
        assert.is_false(find_unit(h.state, "panel_奖励状态").Visible)
        assert.are.equal(0, alive_count(h.state, "RenderUnit"))
        assert.are.equal(0, active_effect_count(h.state))

        h.tick(0.1)
        assert.is_true(h.presenter.pausedForCharacter)
        assert.are.equal(0, alive_count(h.state, "RenderUnit"))
        h.runtime.syncState.characterId = "char-2"
        h.tick(0.1)
        assert.is_false(h.presenter.pausedForCharacter)
        assert.are.equal(1, #h.presenter:get_models())
        assert.are.equal(1, alive_matching(h.state, "RenderUnit", "pickup_"))
        assert.are.equal(1, alive_beacon_count(h.state))
        assert.are.equal(1, active_effect_count(h.state))
        assert.is_true(find_unit(h.state, "panel_奖励状态").Visible)
        assert.is_nil(h.presenter:get_notice())
        hooks.onStop(h.runtime)
        assert.are.equal(0, alive_count(h.state, "RenderUnit"))
        assert.are.equal(0, active_effect_count(h.state))
    end)

    it("击沉到账触发升级时，排队的双杀提示沿用最新赏格栏", function()
        local h = make_host(1280, 720)
        local hooks = h.hooks_with({})
        apply_snapshot(h, hooks, { hp = 420, streak = 1, bounty = 60, bountyEarned = 60 })
        apply_snapshot(h, hooks, {
            hp = 420, streak = 2, bounty = 90, bountyEarned = 60,
            killReward = { deathId = "d2", status = "pending", beri = 60, xpQuarters = 200 },
        })
        apply_snapshot(h, hooks, {
            hp = 520, streak = 2, bounty = 105, bountyEarned = 120,
            killReward = { deathId = "d2", status = "confirmed", beri = 60, xpQuarters = 200 },
        })
        h.tick(3)
        assert.are.equal("双杀！", h.presenter:get_notice().text)
        assert.are.equal("赏格 105 万贝里 · 连杀 2", h.presenter.labels.summary.Text)
        assert.are.equal("本局赏金 120 万贝里", h.presenter.labels.earned.Text)
        hooks.onStop(h.runtime)
    end)

    it("前序播报占屏超过拾取时刻 2.8 秒时，效果瓶提示仍完整播一次且不重复", function()
        local h = make_host(1280, 720)
        local hooks = h.hooks_with({})
        apply_snapshot(h, hooks, { hp = 500 })
        apply_snapshot(h, hooks, {
            hp = 500, streak = 1, bounty = 60, bountyEarned = 60,
            killReward = { deathId = "d1", status = "confirmed", beri = 60, xpQuarters = 200 },
        })
        h.tick(1)
        local seal = { id = "seal_bottle", row = 18, status = "confirmed", at = h.state.serverNow }
        apply_snapshot(h, hooks, { hp = 500, pickup = seal, sealedUntil = seal.at + 10 })
        h.tick(1.9)
        assert.are.equal("击杀！", h.presenter:get_notice().text)
        h.tick(2.5)
        local notice = h.presenter:get_notice()
        assert.is_truthy(notice)
        assert.are.equal("漂流瓶奖励已生效：封印（禁攻 10 秒）", notice.text)
        assert.are.equal("confirmed", notice.kind)
        assert.is_true(notice.remaining > 2.7)
        assert.is_true(find_unit(h.state, "panel_奖励提示").Visible)
        assert.are.equal("漂流瓶奖励已生效：封印（禁攻 10 秒）", find_unit(h.state, "label_奖励提示").Text)

        apply_snapshot(h, hooks, { hp = 500, pickup = seal, sealedUntil = seal.at + 10 })
        h.tick(2.8)
        assert.is_nil(h.presenter:get_notice())
        assert.is_false(find_unit(h.state, "panel_奖励提示").Visible)
        apply_snapshot(h, hooks, { hp = 500, pickup = seal, sealedUntil = seal.at + 10 })
        assert.is_nil(h.presenter:get_notice())
        hooks.onStop(h.runtime)
    end)

    it("先后确认两笔收益时，屏幕和队列中对应的待核对提示都及时替换", function()
        local h = make_host(1920, 1080)
        local hooks = h.hooks_with({})
        apply_snapshot(h, hooks, { hp = 500, streak = 0, bounty = 60, bountyEarned = 0 })
        local labels = h.presenter.labels
        local panel = find_unit(h.state, "panel_奖励状态")
        local initialHeight = panel.Size.y
        assert.is_true(labels.summary.Position.y > labels.earned.Position.y)
        for _, status in ipairs({ "pending", "confirmed" }) do
            apply_snapshot(h, hooks, {
                hp = 500, streak = 0, bounty = 60, bountyEarned = 0,
                pickup = { id = "c", row = 2, status = status, at = 100 },
                killReward = { deathId = "d", status = status, beri = 105, xpQuarters = 300 },
            })
            assert.are.equal(status, h.presenter:get_notice().kind)
        end
        assert.is_true(panel.Size.y > initialHeight)
        assert.is_true(labels.earned.Position.y > labels.kill.Position.y)
        assert.is_false(labels.pickup.Visible)
        assert.is_true(labels.kill.Visible)
        h.tick(3)
        assert.are.equal("击沉收益已到账：105 万贝里 + 75 经验", h.presenter:get_notice().text)
        assert.is_true(labels.pickup.Visible)
        assert.is_false(labels.kill.Visible)
        h.tick(3)
        assert.is_nil(h.presenter:get_notice())
        assert.is_true(labels.kill.Visible)
        assert.is_true(labels.kill.Position.y > labels.pickup.Position.y)
        hooks.onStop(h.runtime)
    end)

    it("右上奖励区避开样品窗、战斗 HUD、武器与损管控件", function()
        for _, size in ipairs({ { 960, 540 }, { 1280, 720 }, { 1920, 1080 } }) do
            local h = make_host(size[1], size[2])
            local hooks = h.hooks_with({})
            apply_snapshot(h, hooks, {
                hp = 500, streak = 2, bounty = 105, bountyEarned = 120,
                stormUntil = 110, shieldUntil = 108,
                killReward = { deathId = "d", status = "confirmed", beri = 105, xpQuarters = 300 },
                pickup = { id = "chest_1", row = 2, status = "confirmed", at = 100 },
            })
            local panel_rect = node_rect(find_unit(h.state, "panel_奖励状态"))
            local notice_rect = node_rect(find_unit(h.state, "panel_奖励提示"))
            local radius = math.min(size[1] * 0.078, size[2] * 0.13)
            local repair_size = math.max(58, radius * 0.82)
            local sprint_size = math.max(64, math.min(94, radius * 0.62))
            local occupied = {
                sample = { left = 32, top = 196, width = 560, height = 210 },
                hud = {
                    left = size[1] * 0.5 - math.min(640, math.max(360, size[1] * 0.36)) * 0.5,
                    top = 36, width = math.min(640, math.max(360, size[1] * 0.36)), height = 180,
                },
                cannon = {
                    left = size[1] - 1.9 * radius - radius * 0.58, top = 1.85 * radius - radius * 0.58,
                    width = radius * 1.16, height = radius * 1.16,
                },
                torpedo = {
                    left = size[1] - 3.35 * radius - radius * 0.5, top = 1.6 * radius - radius * 0.5,
                    width = radius, height = radius,
                },
                sprint = {
                    left = size[1] - 4.15 * radius - sprint_size * 0.5,
                    top = 2.55 * radius - sprint_size * 0.5, width = sprint_size, height = sprint_size,
                },
                repair = {
                    left = size[1] - 5.05 * radius - repair_size * 0.5,
                    top = size[2] - math.max(2 * radius, 36 + 156 + 30 + repair_size * 0.5) - repair_size * 0.5,
                    width = repair_size, height = repair_size,
                },
            }
            for name, rect in pairs(occupied) do
                assert.is_false(rects_overlap(panel_rect, rect), "奖励面板遮挡 " .. name)
                assert.is_false(rects_overlap(notice_rect, rect), "奖励提示遮挡 " .. name)
            end
            assert.is_true(panel_rect.left >= size[1] * 0.6 and panel_rect.top >= 230)
            assert.is_true(notice_rect.top + notice_rect.height < panel_rect.top)
            assert.is_true(panel_rect.left + panel_rect.width <= size[1] and panel_rect.top + panel_rect.height <= size[2])
            hooks.onStop(h.runtime)
        end
    end)
end)
