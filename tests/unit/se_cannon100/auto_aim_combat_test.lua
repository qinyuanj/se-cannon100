local constants = require("common.core.constants")
local protocol = require("common.protocol.protocol")
local combat = require("common.protocol.combat_protocol")
local scene = require("common.domain.scene_config").get_scene()
local profile_schema = require("server.rules.profile_schema")
local profile_store = require("server.rules.profile_store")
local session_registry = require("server.rules.session_registry")
local geometry = require("server.rules.combat_geometry")
local projectile_rule = require("server.rules.projectile")
local auto_aim_rule = require("server.rules.auto_aim")
local fixture = require("tests.support.combat_runtime_fixture")
local start_two = require("tests.support.kill_runtime_fixture")
local datastore_fixture = require("tests.support.datastore_fixture")
local commodity_fixture = require("tests.support.commodity_fixture")
local catalog = require("common.core.catalog")

local ENTITLED = { autoAimOwned = true, autoAimEnabled = true, diamondBalance = 0 }

local function pos(x, z)
  return { x = x, y = scene.sea.y, z = z }
end

local function make_bus(sweep)
  local bus = fixture.start({
    combat = { scene = scene, sweep = sweep or function() return nil end },
  })
  bus.server.autoAimLogEnabled = true
  return bus
end

local function set_entitlements(bus, accountKey, entitlements)
  session_registry.update_progress_and_entitlements(bus.server.registry, accountKey, 0, entitlements)
end

local function selectable_session(accountKey, x, z, entitled)
  return {
    accountKey = accountKey,
    entryId = "entry-" .. accountKey,
    voyageId = "voyage-" .. accountKey,
    state = constants.SESSION_STATE.ACTIVE,
    entitlements = entitled and { autoAimOwned = true, autoAimEnabled = true } or nil,
    shipPosition = pos(x, z),
    shipHeadingDeg = 0,
    combat = {
      hp = 500,
      maxHp = 500,
      hullTier = 1,
      skin = "skin_01",
      cooldowns = {},
      growth = { skills = {}, choices = {} },
    },
  }
end

local function receipts_for(bus, accountKey)
  local internal = bus.server.registry.sessionsByAccount[accountKey]
  local list = {}
  for _, receipt in pairs(internal.weaponReceipts or {}) do
    if type(receipt) == "table" and receipt.weapon then
      list[#list + 1] = receipt
    end
  end
  for _, entry in ipairs(bus.server.autoAimLog or {}) do
    if entry.accountKey == accountKey then
      list[#list + 1] = {
        operationId = entry.operationId,
        weapon = entry.weapon,
        accepted = entry.accepted,
        reason = entry.reason,
        cooldownUntil = entry.cooldownUntil,
        salvo = entry.salvoId and { id = entry.salvoId, firedAt = entry.firedAt } or nil,
      }
    end
  end
  table.sort(list, function(a, b)
    local at = a.salvo and a.salvo.firedAt or 0
    local bt = b.salvo and b.salvo.firedAt or 0
    if at ~= bt then return at < bt end
    return a.operationId < b.operationId
  end)
  return list
end

local function count_accepted(list, weapon, isAuto)
  local count = 0
  for _, receipt in ipairs(list) do
    local auto = receipt.operationId:find(":auto_aim:", 1, true) ~= nil
    if receipt.accepted and receipt.weapon == weapon and (isAuto == nil or auto == isAuto) then
      count = count + 1
    end
  end
  return count
end

describe("永久自瞄索敌与 PostSimulation 发射", function()
  it("旧服冷却回读期间到期停控，原租约确认后恢复自瞄", function()
    local controls = 0
    local bus = start_two(nil, nil, nil, {
      composeHooks = true, leaseTtlSeconds = 30,
      onControlInput = function() controls = controls + 1 end,
    })
    bus.server.autoAimLogEnabled = true
    local store = bus.bridge.store
    local callsBefore = #bus.backendFixture.calls
    debug.sethook(function() error("旧服冷却回归超出指令上限", 0) end, "", 100000)
    local ok, err = pcall(function()
      local alpha = bus:session()
      set_entitlements(bus, "alpha", ENTITLED)
      bus.server:update_ship_pose("alpha", pos(-100, -50), 0)
      bus.server:update_ship_pose("bravo", pos(-80, -50), 0)
      bus.backendFixture:queue_update_fault("alpha", { kind = "unknown_after_commit" })
      bus.backendFixture:queue_get_fault("alpha", { message = "311 NormalReadSpaceThrottle" })
      bus.now = 30
      assert.is_false(store:renew_lease("alpha", alpha.entryId, bus.now).ok)

      bus.now = 35
      local input = protocol.build_control_input({
        entryId = alpha.entryId, voyageId = alpha.voyageId, connectionEpoch = alpha.connectionEpoch,
        inputSeq = 1, dirX = 1, dirZ = 0, throttle = 1,
      })
      bus.remote:FireServer(input)
      local shot = combat.build_weapon_intent(alpha.entryId, alpha.voyageId, "manual-expired", {
        weapon = "cannon", aimMode = "tap", direction = { x = 1, z = 0 }, rangeFraction = 1,
      }, alpha.connectionEpoch)
      local result = bus.server:submit_weapon_intent(alpha, shot, bus.now)
      assert.are.equal("lease_unavailable", result.reason)
      bus:post(0)
      assert.are.equal(0, controls)
      assert.are.equal(0, #bus.server.autoAimLog)
      assert.are.equal(alpha.entryId, bus:session().entryId)

      assert.is_true(store:renew_lease("alpha", alpha.entryId, 45).ok)
      bus.now = 45
      bus.remote:FireServer(input)
      bus:post(0)
    end)
    debug.sethook()
    assert.is_true(ok, tostring(err))
    assert.are.equal(3, #bus.backendFixture.calls - callsBefore)
    assert.are.equal(1, controls)
    assert.is_true(#bus.server.autoAimLog > 0)
  end)

  it("三船交火两件武器按各自射程选敌，换位后分别重锁，手动鱼雷优先", function()
    local bus = make_bus()
    local server = bus.server
    local stern, side = pos(-100, -74.9), pos(-75.05, -50)
    server:update_ship_pose("alpha", pos(-100, -50), 0)
    server:register_bot({ accountKey = "bravo" })
    local charlie = server:register_bot({ accountKey = "charlie" }).session
    assert(server:update_combat_state(charlie, { cooldowns = {}, hp = 230 }))
    server:update_ship_pose("bravo", stern, 0)
    server:update_ship_pose("charlie", side, 0)
    set_entitlements(bus, "alpha", ENTITLED)
    bus:step(0)
    local function check(index, weapon, target)
      local shot = assert(server.autoAimLog[index])
      assert.are.same({ true, weapon, target }, { shot.accepted, shot.weapon, shot.target })
    end
    check(1, "cannon", side)
    check(2, "torpedo", stern)
    bus:step(2)
    local ahead = pos(-100, -35)
    server:update_ship_pose("bravo", ahead, 0)
    bus:step(4)
    check(3, "cannon", ahead)
    local close = pos(-90, -50)
    server:update_ship_pose("charlie", close, 0)
    bus:step(4)
    check(4, "torpedo", close)
    bus:step(2)
    check(5, "cannon", close)
    bus:step(6)
    assert.are.equal(0, session_registry.get_session(server.registry, "charlie").combat.hp)
    check(6, "cannon", ahead)
    assert(bus.client:send_weapon_intent({
      weapon = "torpedo", aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1,
    }))
    bus:step(2)
    assert.are.equal(6, #server.autoAimLog)
    assert.are.equal(1, count_accepted(receipts_for(bus, "alpha"), "torpedo", false))
  end)

  it("距离 40 时只有射程覆盖的鱼雷发射并命中，索敌只读会话已确认权益", function()
    local bus = make_bus()
    bus.server:update_ship_pose("alpha", pos(-100, -50), 90)
    local bot = assert(bus.server:register_bot({ accountKey = "target_b" }).session)
    bus.server:update_ship_pose("target_b", pos(-60, -50), 270)
    set_entitlements(bus, "alpha", ENTITLED)

    bus:post(0)
    local alphaReceipts = receipts_for(bus, "alpha")
    assert.are.equal(0, count_accepted(alphaReceipts, "cannon"))
    assert.are.equal(1, count_accepted(alphaReceipts, "torpedo", true))
    assert.is_nil(session_registry.get_session(bus.server.registry, "alpha").combat.cooldowns.cannon)
    local serverTorpedoCooldown = session_registry.get_session(bus.server.registry, "alpha").combat.cooldowns.torpedo
    assert.is_true(serverTorpedoCooldown > bus.now)
    assert.are.equal(serverTorpedoCooldown, bus.client.syncState.currentSnapshot.combat.cooldowns.torpedo)
    assert.is_false(bus.client.syncState.awaitingSnapshot)

    bus:step(3)
    assert.is_true(session_registry.get_session(bus.server.registry, "target_b").combat.hp < bot.combat.hp)

    set_entitlements(bus, "alpha", { autoAimOwned = false, autoAimEnabled = true, diamondBalance = 0 })
    assert.is_false(session_registry.get_session(bus.server.registry, "alpha").entitlements.autoAimOwned)
    bus:step(20)
    assert.are.equal(1, count_accepted(receipts_for(bus, "alpha"), "torpedo", true))
  end)

  it("等距目标按 accountKey 字典序稳定平局，与输入遍历顺序无关", function()
    local bus = make_bus()
    bus.server:update_ship_pose("alpha", pos(-100, -50), 0)
    bus.server:register_bot({ accountKey = "target_z" })
    bus.server:register_bot({ accountKey = "target_a" })
    bus.server:update_ship_pose("target_z", pos(-80, -50), 0)
    bus.server:update_ship_pose("target_a", pos(-100, -30), 0)
    set_entitlements(bus, "alpha", ENTITLED)

    local state = { scene = scene }
    local shooter = session_registry.get_session(bus.server.registry, "alpha")
    local first = session_registry.get_session(bus.server.registry, "target_a")
    local second = session_registry.get_session(bus.server.registry, "target_z")
    assert.are.equal("target_a", auto_aim_rule.select_target(state, shooter, "torpedo", bus.now, { first, second }).accountKey)
    assert.are.equal("target_a", auto_aim_rule.select_target(state, shooter, "torpedo", bus.now, { second, first }).accountKey)
  end)

  it("等距跨格索敌即使先扫到字典序靠后的目标也选 accountKey 最小者", function()
    local shooter = selectable_session("alpha", -96, -96, true)
    local earlierCell = selectable_session("target-z", -110, -96)
    local laterCell = selectable_session("target-a", -82, -96)
    for _, candidates in ipairs({ { earlierCell, laterCell }, { laterCell, earlierCell } }) do
      local index = auto_aim_rule.build_index(candidates)
      for _, weapon in ipairs(auto_aim_rule.WEAPONS) do
        local target = auto_aim_rule.select_target({ scene = scene }, shooter, weapon, 5, index)
        assert.are.equal("target-a", target.accountKey)
      end
    end
  end)

  it("空间索引让射手只读取粗筛范围内的候选位置，不逐帧触碰全场舰船", function()
    local bus = make_bus()
    local sessions = { selectable_session("alpha", -200, -200, true) }
    for index = 1, 99 do
      local accountKey = string.format("target-%03d", index)
      local x = index == 1 and -180 or (-280 + (index % 10) * 52)
      local z = index == 1 and -200 or (-240 + (index // 10) * 48)
      sessions[#sessions + 1] = selectable_session(accountKey, x, z)
    end
    local state = { scene = scene }
    local shooter = sessions[1]
    local index = auto_aim_rule.build_index(sessions)
    local damageable, accesses = {}, 0
    for _, candidate in ipairs(sessions) do
      damageable[candidate] = true
      if candidate ~= shooter then
        local position = candidate.shipPosition
        candidate.shipPosition = setmetatable({}, {
          __index = function(_, key)
            accesses = accesses + 1
            return position[key]
          end,
        })
      end
    end
    local direct = auto_aim_rule.select_target(state, shooter, "cannon", bus.now, sessions, damageable)
    local directAccesses = accesses
    accesses = 0
    local indexed = auto_aim_rule.select_target(state, shooter, "cannon", bus.now, index, damageable)
    assert.are.equal(direct.accountKey, indexed.accountKey)
    -- 粗筛读取 99 艘候选各 x/z，命中预览再读取选中目标一次 x/z。
    assert.are.equal(200, directAccesses)
    assert.is_true(accesses > 0 and accesses < directAccesses)
  end)

  it("自瞄运行阶段每步只建一次候选索引，并把索引交给两件武器的索敌", function()
    local bus = make_bus()
    bus.server:update_ship_pose("alpha", pos(-100, -50), 0)
    bus.server:register_bot({ accountKey = "target" })
    bus.server:update_ship_pose("target", pos(-80, -50), 0)
    set_entitlements(bus, "alpha", ENTITLED)
    local originalBuild, originalSelect = auto_aim_rule.build_index, auto_aim_rule.select_target
    local builds, indexedCalls = 0, 0
    auto_aim_rule.build_index = function(...)
      builds = builds + 1
      return originalBuild(...)
    end
    auto_aim_rule.select_target = function(state, session, weapon, now, candidatesOrIndex, damageable)
      if candidatesOrIndex.cells then indexedCalls = indexedCalls + 1 end
      return originalSelect(state, session, weapon, now, candidatesOrIndex, damageable)
    end
    local ok, err = pcall(function() bus:post(0) end)
    auto_aim_rule.build_index, auto_aim_rule.select_target = originalBuild, originalSelect
    if not ok then error(err) end
    assert.are.equal(1, builds)
    assert.are.equal(2, indexedCalls)
    assert.is_true(#receipts_for(bus, "alpha") > 0)
  end)

  it("船心近但炮口超程的目标被跳过，选择炮口可达目标；仅有炮口超程目标时不提交不刷日志", function()
    local bus = make_bus()
    bus.server:update_ship_pose("alpha", pos(-100, -50), 0)
    bus.server:register_bot({ accountKey = "target_unreachable" })
    bus.server:register_bot({ accountKey = "target_reachable" })
    -- 船尾正后方 24.9m：船心更近，但炮口距离约 25.47m > 25m；侧向 24.95m 炮口距离约 23.86m。
    bus.server:update_ship_pose("target_unreachable", pos(-100, -74.9), 0)
    bus.server:update_ship_pose("target_reachable", pos(-75.05, -50), 0)
    set_entitlements(bus, "alpha", ENTITLED)
    local shooter = session_registry.get_session(bus.server.registry, "alpha")
    local unreachable = session_registry.get_session(bus.server.registry, "target_unreachable")
    local reachable = session_registry.get_session(bus.server.registry, "target_reachable")
    local state = { scene = scene }

    local selected = auto_aim_rule.select_target(state, shooter, "cannon", bus.now, { unreachable, reachable })
    assert.is_not_nil(selected)
    assert.are.equal("target_reachable", selected.accountKey)

    local only_unreachable = auto_aim_rule.select_target(state, shooter, "cannon", bus.now, { unreachable })
    assert.is_nil(only_unreachable)

    local isolatedBus = make_bus()
    isolatedBus.server:update_ship_pose("alpha", pos(-100, -50), 0)
    isolatedBus.server:register_bot({ accountKey = "target_unreachable" })
    isolatedBus.server:update_ship_pose("target_unreachable", pos(-100, -74.9), 0)
    set_entitlements(isolatedBus, "alpha", ENTITLED)
    for _ = 1, 12 do isolatedBus:step(0.05) end
    for _, entry in ipairs(isolatedBus.server.autoAimLog) do
      assert.are_not.equal("cannon", entry.weapon)
    end
    assert.is_nil(session_registry.get_session(isolatedBus.server.registry, "alpha").combat.cooldowns.cannon)
  end)

  it("无权益玩家不触发自动；关闭日志开关后自动发射仍生效但不写 autoAimLog", function()
    local bus = make_bus()
    bus.server:update_ship_pose("alpha", pos(-100, -50), 0)
    bus.server:register_bot({ accountKey = "target" })
    bus.server:update_ship_pose("target", pos(-80, -50), 0)
    bus.server.autoAimLogEnabled = false
    local version_before = session_registry.get_session(bus.server.registry, "alpha").snapshotVersion
    bus:step(0.5)
    assert.are.equal(0, #bus.server.autoAimLog)
    assert.are.equal(version_before, session_registry.get_session(bus.server.registry, "alpha").snapshotVersion)

    set_entitlements(bus, "alpha", ENTITLED)
    bus:post(0)
    assert.are.equal(0, #bus.server.autoAimLog)
    assert.is_true(session_registry.get_session(bus.server.registry, "alpha").combat.cooldowns.torpedo ~= nil)
  end)

  local function leave_harbor()
    local bus = make_bus()
    bus.server:register_bot({ accountKey = "target" })
    bus.server:update_ship_pose("target", pos(154, 34), 135)
    bus.server:update_ship_pose("alpha", pos(169.55, 17.95), -45)
    set_entitlements(bus, "alpha", ENTITLED)
    bus:post(0)
    bus.server:update_ship_pose("alpha", pos(169.35, 18.15), -45)
    bus:post(1 / 30)
    return bus
  end

  it("出港操舵比点炮早到一步时，手动首炮与自动鱼雷一起发射", function()
    local bus = leave_harbor()
    assert.are.equal(0, #bus.server.autoAimLog)
    local diagonal = 1 / math.sqrt(2)
    assert(bus.client:send_weapon_intent({
      weapon = "cannon", aimMode = "tap", direction = { x = -diagonal, z = diagonal }, rangeFraction = 1,
    }))
    bus:post(1 / 30)
    local list = receipts_for(bus, "alpha")
    assert.are.equal(1, count_accepted(list, "cannon", false))
    assert.are.equal(0, count_accepted(list, "cannon", true))
    assert.are.equal(1, count_accepted(list, "torpedo", true))
    assert.are.equal(list[1].salvo.firedAt, list[2].salvo.firedAt)
  end)

  it("出港后没有手动请求时，自瞄只等一个物理步", function()
    local bus = leave_harbor()
    assert.are.equal(0, #bus.server.autoAimLog)
    bus:post(1 / 30)
    local list = receipts_for(bus, "alpha")
    assert.are.equal(1, count_accepted(list, "cannon", true))
    assert.are.equal(1, count_accepted(list, "torpedo", true))
  end)

  it("同一步有效手动火炮优先且同武器只发一轮，自动鱼雷仍可发射；无效手动不抢占", function()
    local bus = make_bus()
    bus.server:update_ship_pose("alpha", pos(-100, -50), 0)
    bus.server:register_bot({ accountKey = "target" })
    bus.server:update_ship_pose("target", pos(-82, -50), 0)
    set_entitlements(bus, "alpha", ENTITLED)

    local manual = bus.client:send_weapon_intent({
      weapon = "cannon", aimMode = "drag", direction = { x = 0, z = 1 }, rangeFraction = 1,
    })
    bus:post(0)
    local list = receipts_for(bus, "alpha")
    assert.are.equal(1, count_accepted(list, "cannon"))
    assert.are.equal(1, count_accepted(list, "torpedo", true))
    for _, receipt in ipairs(list) do
      if receipt.weapon == "cannon" and receipt.accepted then
        assert.are.equal(manual.operationId, receipt.operationId)
      end
    end

    bus:post(0)
    assert.are.equal(1, count_accepted(receipts_for(bus, "alpha"), "cannon"))
    assert.are.equal(1, count_accepted(receipts_for(bus, "alpha"), "torpedo", true))

    local secondBus = make_bus()
    secondBus.server:update_ship_pose("alpha", pos(-100, -50), 0)
    secondBus.server:register_bot({ accountKey = "target" })
    secondBus.server:update_ship_pose("target", pos(-82, -50), 0)
    set_entitlements(secondBus, "alpha", ENTITLED)
    secondBus.client:send_weapon_intent({
      weapon = "cannon", aimMode = "drag", target = pos(200, -50),
    })
    secondBus:post(0)
    local secondList = receipts_for(secondBus, "alpha")
    assert.are.equal(0, count_accepted(secondList, "cannon", false))
    assert.are.equal(1, count_accepted(secondList, "cannon", true))
  end)

  it("同一步手动火炮与自动鱼雷并发时回执与新快照按版本顺序到达，不触发版本缺口补发", function()
    local bus = make_bus()
    bus.server:update_ship_pose("alpha", pos(-100, -50), 0)
    bus.server:register_bot({ accountKey = "target" })
    bus.server:update_ship_pose("target", pos(-82, -50), 0)
    set_entitlements(bus, "alpha", ENTITLED)
    local manual = bus.client:send_weapon_intent({
      weapon = "cannon", aimMode = "drag", target = pos(-82, -50),
    })
    bus:post(0)

    local list = receipts_for(bus, "alpha")
    assert.are.equal(1, count_accepted(list, "cannon", false))
    assert.are.equal(1, count_accepted(list, "torpedo", true))
    assert.is_false(bus.client.syncState.awaitingSnapshot)
    local server_version = bus.server.registry.sessionsByAccount.alpha.snapshotVersion
    assert.are.equal(server_version, bus.client.syncState.lastSnapshotVersion)
    local client_cd = bus.client.syncState.currentSnapshot.combat.cooldowns
    assert.is_true(client_cd.cannon > bus.now and client_cd.torpedo > bus.now)
    assert.is_not_nil(manual.operationId)
  end)

  it("关闭、失联、入港、封印、无合法目标、港内与护盾目标均停止自动发射", function()
    local bus = make_bus()
    bus.server:update_ship_pose("alpha", pos(-100, -50), 0)
    bus.server:register_bot({ accountKey = "target" })
    bus.server:update_ship_pose("target", pos(-80, -50), 0)
    set_entitlements(bus, "alpha", ENTITLED)
    local shooter = session_registry.get_session(bus.server.registry, "alpha")
    local target = session_registry.get_session(bus.server.registry, "target")
    local state = { scene = scene }
    assert.is_not_nil(auto_aim_rule.select_target(state, shooter, "torpedo", bus.now, { target }))

    local function with_session(patch)
      local copy = combat.copy(shooter)
      for key, value in pairs(patch) do copy[key] = value end
      return copy
    end

    local noAuto = { autoAimOwned = true, autoAimEnabled = false, diamondBalance = 0 }
    assert.is_nil(auto_aim_rule.select_target(state, with_session({ entitlements = noAuto }), "torpedo", bus.now, { target }))
    assert.is_nil(auto_aim_rule.select_target(state, with_session({ state = constants.SESSION_STATE.DISCONNECTED }), "torpedo", bus.now, { target }))
    assert.is_nil(auto_aim_rule.select_target(state, with_session({ shipPosition = pos(187.5, 0) }), "torpedo", bus.now, { target }))
    assert.is_nil(auto_aim_rule.select_target(state, with_session({ combat = { cooldowns = {}, sealedUntil = bus.now + 5 } }), "torpedo", bus.now, { target }))

    local shieldTarget = combat.copy(target)
    shieldTarget.combat.shieldUntil = bus.now + 5
    assert.is_nil(auto_aim_rule.select_target(state, shooter, "torpedo", bus.now, { shieldTarget }))
    local harborTarget = combat.copy(target)
    harborTarget.shipPosition = pos(187.5, 0)
    assert.is_nil(auto_aim_rule.select_target(state, shooter, "torpedo", bus.now, { harborTarget }))
    local deadTarget = combat.copy(target)
    deadTarget.combat.hp = 0
    assert.is_nil(auto_aim_rule.select_target(state, shooter, "torpedo", bus.now, { deadTarget }))
    assert.is_nil(auto_aim_rule.select_target(state, shooter, "torpedo", bus.now, {}))
  end)

  it("自动弹体复用手动命中、树干 sweep 与港门拦截路径", function()
    local bus = make_bus(function() return 0.25, "tree_trunk" end)
    bus.server:update_ship_pose("alpha", pos(-100, -50), 90)
    local bot = assert(bus.server:register_bot({ accountKey = "target" }).session)
    bus.server:update_ship_pose("target", pos(-60, -50), 270)
    set_entitlements(bus, "alpha", ENTITLED)
    local originalTrace = projectile_rule.trace
    local kinds = {}
    projectile_rule.trace = function(frame, shot, index, ignoreChests)
      local event = originalTrace(frame, shot, index, ignoreChests)
      if event and shot.accountKey == "alpha" then kinds[event.kind] = true end
      return event
    end
    bus:step(2)
    bus:step(2)
    projectile_rule.trace = originalTrace
    assert.is_true(kinds.terrain == true)
    assert.are.equal(bot.combat.hp, session_registry.get_session(bus.server.registry, "target").combat.hp)

    local gateBus = make_bus()
    gateBus.server:update_ship_pose("alpha", pos(214, 18), 270)
    local gateBot = assert(gateBus.server:register_bot({ accountKey = "gate_target" }).session)
    gateBus.server:update_ship_pose("gate_target", pos(160, 18), 90)
    assert.is_false(geometry.in_harbor(scene.harbor, pos(214, 18)))
    assert.is_false(geometry.in_harbor(scene.harbor, pos(160, 18)))
    set_entitlements(gateBus, "alpha", ENTITLED)
    local gateKinds = {}
    projectile_rule.trace = function(frame, shot, index, ignoreChests)
      local event = originalTrace(frame, shot, index, ignoreChests)
      if event and shot.accountKey == "alpha" then gateKinds[event.kind] = true end
      return event
    end
    gateBus:step(4)
    gateBus:step(4)
    projectile_rule.trace = originalTrace
    assert.is_true(gateKinds.gate == true)
    assert.are.equal(gateBot.combat.hp, session_registry.get_session(gateBus.server.registry, "gate_target").combat.hp)
  end)

  it("apply_profile 更新钻石且不覆盖已确认偏好，旧档重进恢复拥有、关闭偏好与钻石余额", function()
    local backend = datastore_fixture.new()
    local isolation = {
      mapId = "map", environment = "studio_test", dataStoreName = "ds", testScope = "scope", testAccountAlias = "a",
    }
    local store = profile_store.new({ storage = backend:open_handle("ds", "scope", "w1"), isolation = isolation })
    local envCatalog = catalog.build_environment_catalog("studio_test", commodity_fixture.build_default_bindings())
    local ledger = require("server.rules.entitlement_ledger").new({ envCatalog = envCatalog, profileStore = store })
    assert.is_true(store:acquire_entry({ accountKey = "alpha", entryId = "old-entry", ownerId = "o1" }, 10).ok)
    local cFixture = commodity_fixture.new()
    cFixture:set_commodity_count("alpha", 10001, 1)
    ledger:reconcile_business_item({
      accountKey = "alpha", entryId = "old-entry", businessId = "auto_aim",
      platformQuery = cFixture:query_account_commodity("alpha", 10001, true), nowSeconds = 11,
    })
    ledger:set_auto_aim_enabled({ accountKey = "alpha", entryId = "old-entry", enabled = false, opId = "off-1" }, 12)
    local dLedger = require("server.rules.diamond_ledger").new({ envCatalog = envCatalog, profileStore = store })
    ledger:register_reconcile_handler("diamond_100", dLedger:create_reconcile_handler())
    ledger:reconcile_business_item({
      accountKey = "alpha", entryId = "old-entry", businessId = "diamond_100",
      platformQuery = {
        ok = true, hasCommodity = true, count = 1, commodityId = 10002,
        deliveryBasis = require("server.rules.diamond_ledger").DELIVERY_BASIS.MONOTONIC_CUMULATIVE_COUNT,
        sourceKey = "commodity_service:10002", isSimulated = true,
      },
      nowSeconds = 13,
    })
    assert.is_true(store:release_entry({ accountKey = "alpha", entryId = "old-entry" }, 14).ok)

    local store2 = profile_store.new({ storage = backend:open_handle("ds", "scope", "w2"), isolation = isolation })
    local reg = session_registry.new({ runId = "run2", spawnPoints = { { id = "s", capacity = 1, position = pos(0, 0) } } })
    local regSession = session_registry.register_player(reg, { accountKey = "alpha", requiresRecovery = true }, 15).session
    local acquired = store2:acquire_entry({ accountKey = "alpha", entryId = regSession.entryId, ownerId = "o2" }, 16)
    assert.is_true(acquired.ok)
    local completed = session_registry.complete_recovery(reg, "alpha", acquired.sessionProfileData, 17)
    assert.is_true(completed.session.entitlements.autoAimOwned)
    assert.is_false(completed.session.entitlements.autoAimEnabled)
    assert.are.equal(100, completed.session.entitlements.diamondBalance)

    local bus = make_bus()
    set_entitlements(bus, "alpha", { autoAimOwned = true, autoAimEnabled = false, diamondBalance = 100 })
    local alpha = session_registry.get_session(bus.server.registry, "alpha")
    bus.server:apply_profile(alpha, {
      growth = acquired.sessionProfileData.growth, wallet = { diamondBalance = 75 },
      equipment = acquired.sessionProfileData.equipment, entitlements = {
        autoAimOwned = true, autoAimEnabled = true, diamondBalance = 75,
      },
    })
    local updated = session_registry.get_session(bus.server.registry, "alpha").entitlements
    assert.is_true(updated.autoAimOwned)
    assert.is_false(updated.autoAimEnabled)
    assert.are.equal(75, updated.diamondBalance)

    local reg3 = session_registry.new({ runId = "run3", spawnPoints = { { id = "s", capacity = 1, position = pos(0, 0) } } })
    session_registry.register_player(reg3, { accountKey = "alpha", requiresRecovery = true }, 20)
    session_registry.update_progress_and_entitlements(reg3, "alpha", 0, {
      autoAimOwned = true, autoAimEnabled = true, diamondBalance = 100,
    })
    local recoveredAfterToggle = session_registry.complete_recovery(reg3, "alpha", acquired.sessionProfileData, 21)
    assert.is_true(recoveredAfterToggle.session.entitlements.autoAimEnabled)
  end)

  it("手动旧回执冷却后重放不阻碍自动，真实 LoseClient 失联停止自动", function()
    local bus = make_bus()
    bus.server:update_ship_pose("alpha", pos(-100, -50), 0)
    bus.server:register_bot({ accountKey = "target" })
    bus.server:update_ship_pose("target", pos(-82, -50), 0)
    local manual = bus.client:send_weapon_intent({
      weapon = "cannon", aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1,
    })
    bus:step(0)
    assert.are.equal(1, count_accepted(receipts_for(bus, "alpha"), "cannon", false))
    bus:step(12)
    assert.are.equal(0, count_accepted(receipts_for(bus, "alpha"), "cannon", true))

    set_entitlements(bus, "alpha", ENTITLED)
    bus.remote:FireServer(manual)
    bus:step(0)
    assert.are.equal(1, count_accepted(receipts_for(bus, "alpha"), "cannon", false))
    assert.are.equal(1, count_accepted(receipts_for(bus, "alpha"), "cannon", true))
    assert.is_nil(bus.server.registry.sessionsByAccount.alpha.weaponReceipts[bus.server.autoAimLog[#bus.server.autoAimLog].operationId])

    local lostBus = make_bus()
    lostBus.server:update_ship_pose("alpha", pos(-100, -50), 0)
    lostBus.server:register_bot({ accountKey = "target" })
    lostBus.server:update_ship_pose("target", pos(-80, -50), 0)
    set_entitlements(lostBus, "alpha", ENTITLED)
    lostBus.player.LoseClient:emit()
    assert.are.equal(constants.SESSION_STATE.DISCONNECTED, session_registry.get_session(lostBus.server.registry, "alpha").state)
    lostBus:step(12)
    assert.are.equal(0, count_accepted(receipts_for(lostBus, "alpha"), "cannon", true))
    assert.are.equal(0, count_accepted(receipts_for(lostBus, "alpha"), "torpedo", true))
  end)
end)

describe("自瞄开关桥接幂等、并发与重放", function()
  it("未持有拒绝开启；同号重放与并发开关按队列顺序只提交一次且不覆盖后续偏好", function()
    local bus = fixture.start()
    local accountKey = "alpha"
    local entryId = session_registry.get_session(bus.server.registry, accountKey).entryId
    local backend = datastore_fixture.new()
    local isolation = {
      mapId = "map", environment = "studio_test", dataStoreName = "ds2", testScope = "scope2", testAccountAlias = "a",
    }
    local store = profile_store.new({ storage = backend:open_handle("ds2", "scope2", "w"), isolation = isolation })
    assert.is_true(store:acquire_entry({ accountKey = accountKey, entryId = entryId, ownerId = "owner-a" }, 100).ok)

    local env = setmetatable({
      game = {
        GetService = function(_, name)
          if name == "RunService" then return { IsStudio = function() return true end } end
          return { GetServerTime = function() return 100 end }
        end,
      },
      print = function() end,
    }, { __index = _G })
    local bridgeClass = assert(loadfile("server/host/commodity_bridge.lua", "t", env))()
    local profileBridge = {
      store = store,
      isolation = { environment = "studio_test" },
      _pump_account_queue = function() end,
    }
    local bridge = bridgeClass.new(profileBridge)
    local sender = { accountKey = accountKey, actorKind = constants.ACTOR_KINDS.PLAYER }

    local unowned = protocol.build_auto_aim_toggle_request({ entryId = entryId, enabled = true, operationId = "deny-1" })
    assert.is_true(bridge:handle_client_message(bus.server, sender, unowned, nil))
    store:drain_account_queue(accountKey)
    assert.is_false(session_registry.get_session(bus.server.registry, accountKey).entitlements.autoAimEnabled)

    bridge.ledger:reconcile_business_item({
      accountKey = accountKey, entryId = entryId, businessId = "auto_aim",
      platformQuery = { ok = true, hasCommodity = true, count = 1, isSimulated = true }, nowSeconds = 101,
    })
    local profileData = profile_schema.to_session_profile_data(store:get_active_lease(accountKey).profile)
    session_registry.update_progress_and_entitlements(bus.server.registry, accountKey, profileData.confirmedProgress, profileData.entitlements)
    local revisionBefore = store:get_active_lease(accountKey).profile.revision

    local off = protocol.build_auto_aim_toggle_request({ entryId = entryId, enabled = false, operationId = "toggle-off" })
    local on = protocol.build_auto_aim_toggle_request({ entryId = entryId, enabled = true, operationId = "toggle-on" })
    bridge:handle_client_message(bus.server, sender, off, nil)
    bridge:handle_client_message(bus.server, sender, off, nil)
    bridge:handle_client_message(bus.server, sender, on, nil)
    bridge:handle_client_message(bus.server, sender, off, nil)
    assert.are.equal(4, store:get_pending_queue_depth(accountKey))
    store:drain_account_queue(accountKey)

    local finalProfile = store:get_active_lease(accountKey).profile
    assert.is_true(finalProfile.entitlements.autoAimEnabled)
    assert.are.equal(revisionBefore + 2, finalProfile.revision)
    assert.is_true(session_registry.get_session(bus.server.registry, accountKey).entitlements.autoAimEnabled)
    local toggleAudits = 0
    for _, entry in ipairs(bridge.ledger:get_audit_log()) do
      if entry.callbackName == "AutoAimToggle" and entry.grantOutcome == "toggle_updated" then
        toggleAudits = toggleAudits + 1
      end
    end
    assert.are.equal(2, toggleAudits)

    local stale = protocol.build_auto_aim_toggle_request({ entryId = "stale-entry", enabled = false, operationId = "stale" })
    bridge:handle_client_message(bus.server, sender, stale, nil)
    assert.are.equal(0, store:get_pending_queue_depth(accountKey))
    local badOp = protocol.build_auto_aim_toggle_request({ entryId = entryId, enabled = true, operationId = 42 })
    assert.is_false(protocol.validate_auto_aim_toggle_request(badOp, accountKey, constants.ACTOR_KINDS.PLAYER))
  end)
end)
