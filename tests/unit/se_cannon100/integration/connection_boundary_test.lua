local constants = require("common.core.constants")
local protocol = require("common.protocol.protocol")
local combat = require("common.protocol.combat_protocol")
local scene = require("common.domain.scene_config").get_scene()
local registry = require("server.rules.session_registry")
local progression = require("server.host.progression")
local input_mapper = require("client.rules.input_mapper")
local shop_view = require("client.rules.shop_view")
local fixture = require("tests.support.combat_runtime_fixture")
local datastore_fixture = require("tests.support.datastore_fixture")
local commodity_fixture = require("tests.support.commodity_fixture")
local signal = require("tests.support.ordered_signal")

local tap = { weapon = "cannon", aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1 }

local function start_progression_bus(seed)
  local bus
  local tasks = {}
  local backendFixture = datastore_fixture.new()
  local guidSeq = 0
  local services = {
    World = { GetServerTime = function() return bus.now end },
    Task = { Spawn = function(_, fn) tasks[#tasks + 1] = fn end },
    RunService = { IsStudio = function() return true end },
  }
  local env = setmetatable({
    game = {
      GetService = function(_, name) return services[name] end,
      BindToClose = function(_, callback) bus.shutdown = callback end,
      GenerateGUID = function()
        guidSeq = guidSeq + 1
        return "bridge-guid-" .. guidSeq
      end,
    },
    print = function() end,
  }, { __index = _G })
  local boot_context = assert(loadfile("server/host/boot_context.lua", "t", env))()
  env.require = function(name)
    if name == "server.host.boot_context" then return boot_context end
    return require(name)
  end
  local datastore_bridge = assert(loadfile("server/host/datastore_bridge.lua", "t", env))()
  local bridge = datastore_bridge.new({
    storage = backendFixture:open_handle("progression", "test", "world"),
    leaseTtlSeconds = 300,
  })
  local service = progression.new(bridge)
  local serverHooks = {
    combat = { scene = scene, sweep = function() end },
    progression = service,
    requiresRecovery = function() return true end,
  }
  local receipts = {}
  bus = fixture.start(serverHooks, {
    onWeaponReceipt = function(_, msg) receipts[#receipts + 1] = msg end,
  })
  bus.receipts = receipts
  function bus:session()
    return registry.get_session(self.server.registry, "alpha")
  end
  function bus:record()
    return bridge.store:get_active_lease("alpha").profile
  end
  function bus:drain()
    while #tasks > 0 do table.remove(tasks, 1)() end
    self:step(0)
  end
  local session = bus:session()
  local acquired = bridge.store:acquire_entry({
    accountKey = "alpha", entryId = session.entryId, actorKind = constants.ACTOR_KINDS.PLAYER,
    ownerId = "owner", testAccountAlias = "alpha",
  }, bus.now)
  assert.is_true(acquired.ok)
  if seed then
    acquired = bridge.store:apply_account_mutation({
      accountKey = "alpha", entryId = session.entryId, mutator = function(draft)
        seed(draft)
        return true
      end,
    }, bus.now)
    assert.is_true(acquired.ok)
  end
  bus.server:complete_recovery("alpha", acquired.sessionProfileData)
  return bus
end

local function sink_alpha(bus, online)
  local target = bus.server:register_bot({ accountKey = "target" }).session
  bus.server:update_ship_pose("alpha", { x = 0, y = 0.5, z = 0 }, 0)
  bus.server:update_ship_pose("target", { x = 0, y = 0.5, z = 25 }, 180)
  bus.server:update_combat_state(bus:session(), { hp = 40, cooldowns = {} })
  bus:step(0)
  if not online then bus.server:lose_client(bus.player) end
  local botShot = assert(combat.build_weapon_intent(target.entryId, target.voyageId, "sink-offline", {
    weapon = "cannon", aimMode = "tap", direction = { x = 0, z = -1 }, rangeFraction = 1,
  }, target.connectionEpoch))
  assert.is_true(bus.server:submit_weapon_intent(target, botShot).message.accepted)
  bus:step(1.25)
  bus:drain()
  return bus:session()
end

local function start_shop_bus(withCombat, domain)
  local bus
  local tasks = {}
  local backendFixture = domain and domain.storage or datastore_fixture.new()
  local run = domain and domain.run or ""
  local bindings, goods = commodity_fixture.shop_catalog()
  local cFixture = commodity_fixture.new({ runtimeGoods = goods })
  cFixture:set_commodity_count("alpha", 10001, 1)
  local commodityService = {
    GetGoods = function() return cFixture:get_goods() end,
    HasCommodity = function(_, player, commodityId)
      return cFixture:query_account_commodity(tostring(player.UserId), commodityId, false).hasCommodity
    end,
    GetCommodityCount = function(_, player, commodityId)
      return cFixture:query_account_commodity(tostring(player.UserId), commodityId, false).count
    end,
    GoodsPurchaseCompleted = signal(),
    CommodityObtain = signal(),
  }
  local services = {
    World = { GetServerTime = function() return bus and bus.now or 10 end },
    Task = {
      Spawn = function(_, fn) tasks[#tasks + 1] = fn end,
      Wait = function(_, seconds)
        bus.now = bus.now + seconds
        if domain and domain.wait then domain.wait() end
      end,
    },
    RunService = { IsStudio = function() return true end },
    CommodityService = commodityService,
    MessageService = domain and domain.messages,
  }
  local guidSeq = 0
  local env = setmetatable({
    game = {
      GetService = function(_, name) return services[name] end,
      BindToClose = function(_, callback) bus.shutdown = callback end,
      GenerateGUID = function()
        guidSeq = guidSeq + 1
        return run .. "shop-guid-" .. guidSeq
      end,
    },
    print = function() end,
  }, { __index = _G })
  local boot_context = assert(loadfile("server/host/boot_context.lua", "t", env))()
  env.require = function(name)
    if name == "server.host.boot_context" then return boot_context end
    return require(name)
  end
  local datastore_bridge = assert(loadfile("server/host/datastore_bridge.lua", "t", env))()
  local commodity_bridge = assert(loadfile("server/host/commodity_bridge.lua", "t", env))()
  local bridge = datastore_bridge.new({
    storage = backendFixture:open_handle("shop", "test", "world"),
    leaseTtlSeconds = 300,
  })
  local cBridge = commodity_bridge.new(bridge, {
    catalogBindings = bindings,
  })
  local serverHooks = commodity_bridge.compose_runtime_hooks(
    cBridge, datastore_bridge.create_runtime_hooks(bridge, withCombat and {
      combat = { scene = scene, sweep = function() end }, progression = progression.new(bridge),
    })
  )
  local shop = shop_view.new()
  bus = fixture.start(serverHooks, {
    onCustomMessage = function(_, msg)
      if msg.type == constants.MESSAGE_TYPES.SHOP_STATE_SYNC then shop_view.apply_shop_state_sync(shop, msg) end
    end,
  }, nil, run)
  function bus:item(id)
    return shop_view.get_item_view(shop, id)
  end
  function bus:drain()
    while #tasks > 0 do table.remove(tasks, 1)() end
    self:step(0)
  end
  function bus:session()
    return registry.get_session(self.server.registry, "alpha")
  end
  bus:drain()
  bus:drain()
  bus.client:retry_sync()
  return bus, bridge, cFixture, commodityService, bindings, cBridge
end

describe("C2 服务器会话与连接边界", function()
  it("lose_client/relay_client 可直接调用，回调只认当前连接代次的信号监听", function()
    local bus = fixture.start()
    local server = bus.server
    assert.are.equal("function", type(server.lose_client))
    assert.are.equal("function", type(server.relay_client))

    local conns = server.playerConnections.alpha
    local oldLoseCallback = conns[2].callback
    local oldRelayCallback = conns[3].callback

    local firstRelay = server:relay_client(bus.player)
    assert.is_not_nil(firstRelay)
    local afterRelay = registry.get_session(server.registry, "alpha")
    assert.are.equal(2, afterRelay.connectionEpoch)
    assert.are.equal(constants.SESSION_STATE.ACTIVE, afterRelay.state)

    -- OnRelay 重绑监听后，旧连接的迟到 LoseClient 与旧 OnRelay 回调均不得生效。
    oldLoseCallback()
    oldRelayCallback()
    local unchanged = registry.get_session(server.registry, "alpha")
    assert.are.equal(constants.SESSION_STATE.ACTIVE, unchanged.state)
    assert.are.equal(2, unchanged.connectionEpoch)

    local disc = server:lose_client(bus.player)
    assert.are.equal("disconnected", disc.action)
    assert.is_true(disc.stopShip)
    assert.is_true(disc.pauseAutoAim)
    assert.are.equal(2, disc.session.connectionEpoch)
    local versionAfterLoss = disc.session.snapshotVersion
    local secondDisc = server:lose_client(bus.player)
    assert.are.equal("ignored", secondDisc.action)
    assert.are.equal(versionAfterLoss, registry.get_session(server.registry, "alpha").snapshotVersion)

    local resumed = server:relay_client(bus.player)
    assert.are.equal("reconnected", resumed.action)
    assert.are.equal(constants.SESSION_STATE.ACTIVE, resumed.session.state)
    assert.are.equal(3, resumed.session.connectionEpoch)
    assert.are.equal(afterRelay.voyageId, resumed.session.voyageId)

    -- 重绑后的新信号回调仍可正常工作。
    bus.player.LoseClient:emit()
    assert.are.equal(constants.SESSION_STATE.DISCONNECTED,
      registry.get_session(server.registry, "alpha").state)
    bus.player.OnRelay:emit()
    assert.are.equal(constants.SESSION_STATE.ACTIVE,
      registry.get_session(server.registry, "alpha").state)
  end)

  it("非当前绑定 Player 的 lose_client/relay_client 与迟到 PlayerRemoving 均被忽略", function()
    local bus = fixture.start()
    local server = bus.server
    local originalPlayer = bus.player
    local nextPlayer = fixture.player("alpha")
    bus.players.LocalPlayer = nextPlayer
    bus.players.PlayerAdded:emit(nextPlayer)
    local rebound = registry.get_session(server.registry, "alpha")
    assert.are.equal(2, rebound.connectionEpoch)

    local loss = server:lose_client(originalPlayer)
    assert.are.equal("ignored", loss.action)
    local relay = server:relay_client(originalPlayer)
    assert.are.equal("ignored", relay.action)
    bus.players.PlayerRemoving:emit(originalPlayer)

    local current = registry.get_session(server.registry, "alpha")
    assert.is_not_nil(current)
    assert.are.equal(constants.SESSION_STATE.ACTIVE, current.state)
    assert.are.equal(2, current.connectionEpoch)
    assert.are.equal(nextPlayer, server.playersByAccount.alpha)

    bus.players.PlayerRemoving:emit(nextPlayer)
    assert.is_nil(registry.get_session(server.registry, "alpha"))
    assert.are.equal(0, registry.get_occupied_capacity(server.registry))
    assert.is_nil(server.playerConnections.alpha)
    assert.are.equal(0, nextPlayer.LoseClient.listener_count())
    assert.are.equal(0, nextPlayer.OnRelay.listener_count())
  end)

  it("OnRelay 后旧代次与缺代次的操船输入不触发操控钩子，当前代次正常受理", function()
    local received = {}
    local bus = fixture.start({
      onControlInput = function(_, _, payload) received[#received + 1] = payload end,
    })
    bus.player.OnRelay:emit()
    local current = registry.get_session(bus.server.registry, "alpha")
    assert.are.equal(2, current.connectionEpoch)

    local function control(epoch, seq)
      return protocol.build_control_input({
        entryId = current.entryId, voyageId = current.voyageId, connectionEpoch = epoch,
        inputSeq = seq, dirX = 1, dirZ = 0, throttle = 1, isStop = false,
      })
    end

    bus.remote:FireServer(control(1, 9000))
    local missingEpoch = control(2, 9001)
    missingEpoch.connectionEpoch = nil
    bus.remote:FireServer(missingEpoch)
    assert.are.equal(0, #received)

    bus.remote:FireServer(control(current.connectionEpoch, 100))
    assert.are.equal(1, #received)
    assert.are.equal(current.connectionEpoch, received[1].connectionEpoch)
  end)

  it("主动同步接回时旧监听失效，连续顶号清空上一台客户端的操控", function()
    local stops = {}
    local bus = fixture.start({
      onSessionDisconnected = function(_, stopped) stops[#stops + 1] = stopped.accountKey end,
    })
    local old = bus.server.playerConnections.alpha[2].callback
    bus.player.LoseClient:emit()
    bus.client:retry_sync()
    assert.are.equal(2, bus.client.syncState.currentSnapshot.connectionEpoch)
    old()
    assert.are.equal("active", registry.get_session(bus.server.registry, "alpha").state)
    bus.player.OnRelay:emit()
    assert.are.equal(3, bus.client.syncState.currentSnapshot.connectionEpoch)
    assert.are.same({ "alpha", "alpha" }, stops)
    assert.are.equal(1, bus.player.LoseClient.listener_count())
  end)

  it("协议 6 无代次字段的历史操控、开窗和偏好仅在首次连接生效", function()
    local bus = start_shop_bus()
    local session = bus:session()
    session.combat.growth.skills = { 10 }
    session.combat.growth.choices = {}
    bus.server:update_combat_state(session, session.combat)
    local controls = 0
    bus.server.hooks.onControlInput = function() controls = controls + 1 end
    local function legacy(msg)
      msg.connectionEpoch = nil
      bus.remote:FireServer(msg)
    end
    local function send()
      legacy(protocol.build_control_input({
        entryId = session.entryId, voyageId = session.voyageId, inputSeq = 1, dirX = 1, throttle = 1,
      }))
      legacy(protocol.build_shop_open_panel_request({ entryId = session.entryId, businessId = "diamond_100" }))
      legacy(protocol.build_auto_aim_toggle_request({
        entryId = session.entryId, enabled = not bus:session().entitlements.autoAimEnabled,
      }))
      bus:drain()
    end
    send()
    assert.are.equal(1, controls)
    local enabled = bus:session().entitlements.autoAimEnabled
    assert.are_not.equal(session.entitlements.autoAimEnabled, enabled)
    bus.player.OnRelay:emit()
    send()
    assert.are.equal(1, controls)
    assert.are.equal(enabled, bus:session().entitlements.autoAimEnabled)
    local opened = 0
    for _, packet in ipairs(bus.received) do
      if packet.type == constants.MESSAGE_TYPES.SHOP_OPEN_PANEL_RESULT and packet.allowed then
        opened = opened + 1
      end
    end
    assert.are.equal(1, opened)
  end)

  it("input_mapper 更新代次时沿用同船递增序号并携带最新代次", function()
    local mapper = input_mapper.new()
    input_mapper.bind_ship(mapper, "entry-1", "voyage-1", 1)
    local first = input_mapper.sample(mapper, { keys = { forward = true } }, 1)
    assert.are.equal(1, first.message.connectionEpoch)
    assert.are.equal(1, first.message.inputSeq)

    assert.are.equal("function", type(input_mapper.set_connection_epoch))
    input_mapper.set_connection_epoch(mapper, 2)
    local after = input_mapper.sample(mapper, { keys = { forward = true } }, 1.2)
    assert.are.equal(2, after.message.connectionEpoch)
    assert.is_true(after.message.inputSeq > first.message.inputSeq)
    assert.is_true(protocol.validate_control_input(after.message, "u1", constants.ACTOR_KINDS.PLAYER))
  end)

  it("失联期间原船可受击沉船，重连恢复阵亡等待且解除离线暂停并拒绝旧船旧代次", function()
    local bus = start_progression_bus(function(profile)
      profile.growth = { level = 1, xpQuarters = 0, skills = { 10 }, choices = {} }
    end)
    local before = bus:session()
    assert.is_true(before.combat.hp > 0)

    local voyageBefore = bus:session().voyageId
    bus.server:lose_client(bus.player)
    assert.are.equal(constants.SESSION_STATE.DISCONNECTED, bus:session().state)

    local oldFire = combat.build_weapon_intent(
      bus:session().entryId, voyageBefore, "while-offline", tap, bus:session().connectionEpoch
    )
    bus.remote:FireServer(oldFire)
    bus:step(0.2)
    assert.is_nil(registry.get_session(bus.server.registry, "alpha").combat.cooldowns.cannon)
    assert.are.equal(voyageBefore, bus:session().voyageId)

    -- 失联期间被敌方真实齐射击沉（再次 lose_client 幂等忽略）。
    local sunk = sink_alpha(bus, false)
    assert.are.equal(constants.SESSION_STATE.DISCONNECTED, sunk.state)
    assert.is_not_nil(sunk.combat.death)
    assert.are.equal(0, sunk.combat.hp)
    assert.are.equal(voyageBefore, sunk.voyageId)

    local oldEpoch = sunk.connectionEpoch
    bus.server:relay_client(bus.player)
    bus:drain()
    bus:drain()
    bus.client:retry_sync()

    local resumed = bus:session()
    assert.are.equal(constants.SESSION_STATE.ACTIVE, resumed.state)
    assert.is_true(resumed.connectionEpoch > oldEpoch)
    local snapshot = bus.client.syncState.currentSnapshot
    assert.is_true(protocol.validate_sync_snapshot(snapshot))
    assert.is_not_nil(snapshot.combat.death)
    assert.are.equal(sunk.combat.death.id, snapshot.combat.death.id)
    assert.is_false(snapshot.controllable)
    assert.is_falsy(snapshot.combat.death.paused)

    local allowed, reason = registry.validate_action_authority(
      bus.server.registry, { accountKey = "alpha" }, resumed.entryId, "stale-voyage", resumed.connectionEpoch
    )
    assert.is_false(allowed)
    assert.are.equal(constants.REJECT_REASON.STALE_VOYAGE, reason)
  end)

  it("PlayerAdded 新 Player 对象接回失联沉船会话：回收旧监听并恢复阵亡等待", function()
    local bus = start_progression_bus(function(profile)
      profile.growth = { level = 1, xpQuarters = 0, skills = { 10 }, choices = {} }
    end)
    local sunk = sink_alpha(bus, false)
    assert.are.equal(constants.SESSION_STATE.DISCONNECTED, sunk.state)
    assert.is_not_nil(sunk.combat.death)

    local newPlayer = fixture.player("alpha")
    bus.players.LocalPlayer = newPlayer
    bus.players.PlayerAdded:emit(newPlayer)
    bus:drain()
    bus:drain()

    assert.are.equal(0, bus.player.LoseClient.listener_count())
    assert.are.equal(0, bus.player.OnRelay.listener_count())
    assert.is_true(newPlayer.LoseClient.listener_count() > 0)
    assert.are.equal(newPlayer, bus.server.playersByAccount.alpha)

    local resumed = bus:session()
    assert.are.equal(constants.SESSION_STATE.ACTIVE, resumed.state)
    assert.is_true(resumed.connectionEpoch > sunk.connectionEpoch)
    local snapshot = bus.client.syncState.currentSnapshot
    assert.is_true(protocol.validate_sync_snapshot(snapshot))
    assert.is_not_nil(snapshot.combat.death)
    assert.is_falsy(snapshot.combat.death.paused)
    assert.is_false(snapshot.controllable)
  end)

  it("旧代次武器与购物/选弹动作经正常总线不改战斗与主档，迟到回执被忽略", function()
    local bus = start_progression_bus(function(profile)
      profile.growth = { level = 1, xpQuarters = 0, skills = { 10 }, choices = {} }
      profile.wallet.beriBalance = 500
      profile.equipment = { owned = { 1, 2 }, ammoId = 2 }
    end)
    local initial = bus:session()
    local entryId, voyageId = initial.entryId, initial.voyageId
    assert.are.equal(500, bus:record().wallet.beriBalance)

    bus.player.OnRelay:emit()
    local current = bus:session()

    bus.remote:FireServer(combat.build_weapon_intent(entryId, voyageId, "old-fire", tap, 1))
    bus.remote:FireServer(combat.build_ship_action(entryId, voyageId, "old-select",
      { action = "select_ammo", ammoId = 1 }, 1))
    bus.remote:FireServer(combat.build_ship_action(entryId, voyageId, "old-buy",
      { action = "purchase_ammo", ammoId = 2 }, 1))
    bus.remote:FireServer(combat.build_ship_action(entryId, voyageId, "old-sprint",
      { action = "sprint" }, 1))
    bus:step(0)
    bus:drain()
    for _ = 1, 5 do
      bus:step(1)
      bus:drain()
    end
    assert.are.equal(current.connectionEpoch, bus.client.syncState.currentSnapshot.connectionEpoch)

    local after = bus:session()
    assert.is_nil(after.combat.cooldowns.cannon)
    assert.is_nil(after.combat.sprintUntil)
    assert.are.equal(2, after.combat.ammoId)
    assert.are.same({ 1, 2 }, after.combat.ownedAmmo)
    assert.are.equal(500, after.combat.growth.balance)
    assert.are.equal(500, bus:record().wallet.beriBalance)
    assert.are.equal(2, bus:record().equipment.ammoId)

    -- 新代次正常动作仍可执行，而旧代次回执包不能改变新代次快照或触发回执回调。
    bus.client:send_weapon_intent(tap)
    bus:step(0)
    bus.client:send_ship_action({ action = "sprint" })
    bus:step(0)
    assert.is_truthy(bus:session().combat.sprintUntil)
    assert.is_truthy(bus.client.syncState.currentSnapshot.combat.cooldowns.cannon)
    local versionBeforeLate = bus.client.syncState.currentSnapshot.snapshotVersion
    local receiptsBeforeLate = #bus.receipts
    local staleReceipt = combat.build_receipt(
      { entryId = entryId, voyageId = voyageId, connectionEpoch = 1, operationId = "old-fire", weapon = "cannon" },
      versionBeforeLate + 5, { accepted = false, reason = "cooldown" }
    )
    bus.remote.OnClientEvent:emit(staleReceipt)
    assert.are.equal(versionBeforeLate, bus.client.syncState.currentSnapshot.snapshotVersion)
    assert.are.equal(receiptsBeforeLate, #bus.receipts)
  end)

  it("旧代次自瞄开关与迟到排队的旧任务均不改偏好，当前代次正常切换", function()
    local bus, bridge = start_shop_bus()
    local session = bus:session()
    assert.are.equal(constants.SESSION_STATE.ACTIVE, session.state)
    local initialEnabled = session.entitlements.autoAimEnabled
    local initialRevision = bridge.store:get_active_lease("alpha").profile.revision

    bus.player.OnRelay:emit()
    local afterRelay = bus:session()
    assert.are.equal(2, afterRelay.connectionEpoch)

    local staleToggle = protocol.build_auto_aim_toggle_request({
      entryId = session.entryId, connectionEpoch = 1,
      enabled = not initialEnabled, operationId = "stale-toggle",
    })
    bus.remote:FireServer(staleToggle)
    bus:drain()
    bus:drain()
    assert.are.equal(initialEnabled, bus:session().entitlements.autoAimEnabled)
    assert.are.equal(initialRevision, bridge.store:get_active_lease("alpha").profile.revision)
    assert.are.equal(0, bridge.store:get_pending_queue_depth("alpha"))

    -- 入队时是当前代次，但队列执行前发生顶号：旧任务在写档前也必须作废。
    local queuedBeforeRelay = protocol.build_auto_aim_toggle_request({
      entryId = session.entryId, connectionEpoch = afterRelay.connectionEpoch,
      enabled = not initialEnabled, operationId = "queued-before-relay",
    })
    bus.remote:FireServer(queuedBeforeRelay)
    assert.are.equal(1, bridge.store:get_pending_queue_depth("alpha"))
    bus.player.OnRelay:emit()
    bus:drain()
    bus:drain()
    assert.are.equal(initialEnabled, bus:session().entitlements.autoAimEnabled)
    assert.are.equal(initialRevision, bridge.store:get_active_lease("alpha").profile.revision)

    local currentEpoch = bus:session().connectionEpoch
    local freshToggle = protocol.build_auto_aim_toggle_request({
      entryId = session.entryId, connectionEpoch = currentEpoch,
      enabled = not initialEnabled, operationId = "fresh-toggle",
    })
    bus.remote:FireServer(freshToggle)
    bus:drain()
    bus:drain()
    assert.are.equal(not initialEnabled, bus:session().entitlements.autoAimEnabled)
  end)

  it("排队中的旧连接核对不写入新连接，当前客户端只能挂起无凭据库存", function()
    local bus, bridge, goods = start_shop_bus()
    local session = bus:session()
    goods:set_commodity_count("alpha", 10002, 1)
    local function query(epoch)
      bus.remote:FireServer(protocol.build_shop_reconcile_request({
        entryId = session.entryId, connectionEpoch = epoch, businessId = "diamond_100",
      }))
    end
    local function balance()
      return bridge.store:get_active_lease("alpha").profile.wallet.diamondBalance
    end
    assert.are.equal(0, balance())
    query(session.connectionEpoch)
    assert.are.equal(1, bridge.store:get_pending_queue_depth("alpha"))
    bus.player.OnRelay:emit()
    bus:drain()
    assert.are.equal(0, balance())
    assert.are.equal(0, #bridge.store:get_active_lease("alpha").profile.entitlements.pendingVerifications)
    query(bus:session().connectionEpoch)
    bus:drain()
    assert.are.equal(0, balance())
    assert.are.equal(0, bus:session().entitlements.diamondBalance)
    local pending = bridge.store:get_active_lease("alpha").profile.entitlements.pendingVerifications
    assert.are.equal(1, #pending)
    assert.are.equal("diamond_100", pending[1].businessId)
  end)

  it("M2 商城成长跨过 175 时主动推送新手礼包，已展示不再弹", function()
    local bus, bridge = start_shop_bus()
    local service = progression.new(bridge)
    local function reward(id, quarters)
      service:credit_reward(bus.server, bus:session(), { eventType = "chest", businessId = id, xpQuarters = quarters })
      bus:drain()
      return bus:item("starter_pack").offer
    end
    assert.is_false(reward("first", 699))
    assert.is_true(reward("second", 2))
    local session = bus:session()
    bus.remote:FireServer(protocol.build_shop_action_request({
      entryId = session.entryId, connectionEpoch = session.connectionEpoch,
      action = "show_pack", businessId = "starter_pack", operationId = "shown",
    }))
    bus:drain()
    assert.is_false(reward("third", 400))
  end)

  it("M2 商城从购买通知到主档换装与快照，开窗限购和重放共读一份权益", function()
    local bus, bridge, goods, service, bindings = start_shop_bus()
    local function grant(id)
      goods:set_commodity_count("alpha", bindings[id].commodityId, 1)
      service.GoodsPurchaseCompleted:emit(bindings[id].rawId, 1, bus.player)
      bus:drain()
    end
    local function send(id, action)
      local session = bus:session()
      local request = protocol.build_shop_action_request({
        entryId = session.entryId, connectionEpoch = session.connectionEpoch,
        action = action, businessId = id, operationId = action .. id,
      })
      bus.remote:FireServer(request)
      bus:drain()
    end
    grant("ship_pack")
    assert.are.equal(6800, bus:session().entitlements.diamondBalance)
    assert.is_true(bus:item("ship_pack").owned)
    assert.is_false(bus:item("ship_pack").canOpenPanel)
    assert.is_true(bus:item("skin_01").canBuyDiamonds)
    local voyage = bus:session().voyageId
    send("skin_01", "buy_skin")
    assert.are.equal("skin_01", bus:session().combat.skin)
    assert.are.equal(0, bus:session().entitlements.diamondBalance)
    assert.is_true(bus:item("skin_01").equipped)
    assert.is_false(bus:item("skin_01").canOpenPanel)
    grant("skin_01")
    grant("skin_01")
    assert.are.equal(6800, bus:session().entitlements.diamondBalance)
    grant("skin_02")
    assert.are.equal("skin_02", bus:session().combat.skin)
    send("skin_01", "buy_skin")
    assert.are.equal("skin_02", bus:session().combat.skin)
    send("skin_01", "equip_skin")
    assert.are.equal("skin_01", bus:session().combat.skin)
    send("default", "equip_skin")
    assert.is_nil(bus:session().combat.skin)
    assert.are.equal(voyage, bus:session().voyageId)
    assert.are.equal(6800, bridge.store:get_active_lease("alpha").profile.wallet.diamondBalance)
  end)

  it("礼包展示请求受理后立即离场，释放租约前记账，重进不再自动弹出", function()
    local bus, bridge = start_shop_bus(true)
    local session = bus:session()
    assert.is_true(bus:item("ship_pack").offer)
    bus.remote:FireServer(protocol.build_shop_action_request({
      entryId = session.entryId, connectionEpoch = session.connectionEpoch,
      action = "show_pack", businessId = "ship_pack", operationId = "shown",
    }))
    bus.players.PlayerRemoving:emit(bus.player)
    bus:drain()
    local saved = bridge.store:read_account_profile(session).record
    assert.is_nil(saved.lease.ownerId)
    assert.is_true(saved.entitlements.packs.ship_pack and saved.entitlements.packs.ship_pack.shown)
    bus.players.PlayerAdded:emit(bus.player)
    bus:drain()
    assert.is_false(bus:item("ship_pack").offer)
  end)

  it("购肤写入已提交、回包前接回原船，按新连接同步余额与装备", function()
    local bus, bridge, goods, service, bindings = start_shop_bus(true)
    goods:set_commodity_count("alpha", bindings.ship_pack.commodityId, 1)
    service.GoodsPurchaseCompleted:emit(bindings.ship_pack.rawId, 1, bus.player)
    bus:drain()
    local before = bus:session()
    assert.are.equal(6800, before.entitlements.diamondBalance)
    local store = bridge.store
    local apply = store.apply_account_mutation
    function store:apply_account_mutation(params, now)
      local result = apply(self, params, now)
      if result.ok and result.profile.wallet.diamondBalance == 0 then
        bus.player.LoseClient:emit()
        bus.player.OnRelay:emit()
      end
      return result
    end
    bus.remote:FireServer(protocol.build_shop_action_request({
      entryId = before.entryId, connectionEpoch = before.connectionEpoch,
      action = "buy_skin", businessId = "skin_01", operationId = "pay",
    }))
    bus:drain()
    bus.client:retry_sync()
    local current = bus:session()
    assert.are_not.equal(before.connectionEpoch, current.connectionEpoch)
    assert.are.equal(before.voyageId, current.voyageId)
    assert.is_true(bus:item("skin_01").equipped)
    assert.are.equal(0, current.entitlements.diamondBalance)
    assert.are.equal("skin_01", bus.client.syncState.currentSnapshot.combat.skin)
  end)

  it("关服停收平台交付与商店新请求，已受理的皮肤入账后才释放", function()
    local bus, bridge, goods, service, bindings = start_shop_bus(true)
    local session = bus:session()
    local function notify(id)
      goods:set_commodity_count("alpha", bindings[id].commodityId, 1)
      service.GoodsPurchaseCompleted:emit(bindings[id].rawId, 1, bus.player)
    end
    notify("skin_01")
    bridge:bind_to_close(bus.server)
    local late = false
    bridge.taskService.Wait = function(_, seconds)
      bus.now = bus.now + seconds
      if not late then
        late = true
        notify("skin_02")
        service.CommodityObtain:emit(bindings.skin_02.commodityId, 1, bus.player, false)
        bus.remote:FireServer(protocol.build_shop_reconcile_request({
          entryId = session.entryId, connectionEpoch = session.connectionEpoch, businessId = "skin_02",
        }))
      end
      bus:drain()
    end
    bus.shutdown("test")
    local saved = bridge.store:read_account_profile(session).record
    assert.is_true(saved.entitlements.skins.skin_01.gold)
    assert.is_nil(saved.entitlements.skins.skin_02)
    assert.is_nil(saved.lease.ownerId)
  end)

  local function shared_domain()
    local topic = signal()
    return {
      run = "old", storage = datastore_fixture.new(),
      messages = {
        SubscribeAsync = function(_, _, fn) return topic:Connect(fn) end,
        PublishAsync = function(_, _, msg) topic:emit({ Data = msg }) end,
      },
    }
  end

  it("接管催办只回收原代次的船和租约，新持有者续约失效后也停收", function()
    local domain = shared_domain()
    local old = start_shop_bus(true, domain)
    local before = old:session()
    domain.run = "new"
    domain.wait = function() old:drain() end
    local bus, bridge = start_shop_bus(true, domain)
    assert.is_nil(old:session())
    assert.are.equal(0, registry.get_occupied_capacity(old.server.registry))
    assert.are.equal(2, bridge.store:get_active_lease("alpha").epoch)
    assert.are_not.equal(before.entryId, bus:session().entryId)
    bus.now = bus.now + 301
    bus.run.PreSimulation:emit(301)
    bus:drain()
    assert.is_nil(bus:session())
    bus.client:retry_sync()
    bus:drain()
    assert.is_nil(bus:session())
  end)

  it("旧服晚到的交付只通知新持有者查证，丢消息后同域重进仍恢复皮肤", function()
    local domain = shared_domain()
    local old, _, _, platform, bindings = start_shop_bus(true, domain)
    old.players.PlayerRemoving:emit(old.player)
    old:drain()
    domain.run = "new"
    local bus, bridge, goods = start_shop_bus(true, domain)
    local function notify(id)
      platform.GoodsPurchaseCompleted:emit(bindings[id].rawId, 999, old.player)
      old:drain()
      bus:drain()
    end
    for _, id in ipairs({ "skin_01", "ship_pack", "revive_safe", "diamond_100" }) do
      notify(id)
      assert.are.equal("待核对", bus:item(id).statusLabel, id)
      assert.is_false(bus:item(id).canOpenPanel)
    end
    assert.is_false(bus:item("ship_pack").offer)
    platform.CommodityObtain:emit(bindings.revive_now.commodityId, 1, old.player, false)
    old:drain()
    bus:drain()
    assert.are.equal("待核对", bus:item("revive_now").statusLabel)
    assert.is_nil(bus:session().combat.skin)
    goods:set_commodity_count("alpha", bindings.skin_01.commodityId, 1)
    notify("skin_01")
    notify("skin_01")
    local confirmed = bridge.store:read_account_profile(bus:session()).record
    assert.is_true(confirmed.entitlements.skins.skin_01.gold)
    assert.are.equal(1, confirmed.entitlements.creditedCounts.skin_01)
    bus.remote:FireServer(protocol.build_shop_action_request({
      entryId = bus:session().entryId, connectionEpoch = bus:session().connectionEpoch,
      action = "equip_skin", businessId = "skin_01", operationId = "equip",
    }))
    bus:drain()
    assert.are.equal("skin_01", bus:session().combat.skin)
    domain.messages.PublishAsync = function() error("丢失消息") end
    goods:set_commodity_count("alpha", bindings.skin_02.commodityId, 1)
    notify("skin_02")
    assert.is_nil(bridge.store:read_account_profile(bus:session()).record.entitlements.skins.skin_02)
    bus.players.PlayerRemoving:emit(bus.player)
    bus:drain()
    bus.players.PlayerAdded:emit(bus.player)
    bus:drain()
    local saved = bridge.store:read_account_profile(bus:session()).record
    assert.is_truthy(saved.entitlements.skins.skin_02)
    assert.are.equal("skin_01", bus:session().combat.skin)
  end)

  it("M2 商城开窗后改装，迟到金豆权益只解锁，主动核对可恢复查询失败", function()
    local bus, _, goods, service, bindings = start_shop_bus()
    local session = bus:session()
    local function send(builder, id, kind)
      bus.remote:FireServer(builder({
        entryId = session.entryId, connectionEpoch = session.connectionEpoch,
        action = kind, businessId = id, operationId = kind,
      }))
      bus:drain()
    end
    send(protocol.build_shop_open_panel_request, "skin_01")
    local last = bus.received[#bus.received]
    assert.is_true(last.allowed)
    goods:set_commodity_count("alpha", bindings.skin_02.commodityId, 1)
    service.GoodsPurchaseCompleted:emit(bindings.skin_02.rawId, 1, bus.player)
    bus:drain()
    goods:set_commodity_count("alpha", bindings.skin_01.commodityId, 1)
    service.GoodsPurchaseCompleted:emit(bindings.skin_01.rawId, 1, bus.player)
    bus:drain()
    assert.are.equal("skin_02", bus:session().combat.skin)
    send(protocol.build_shop_action_request, "skin_01", "equip_skin")
    assert.are.equal("skin_01", bus:session().combat.skin)
    local original = service.HasCommodity
    service.HasCommodity = function() error("读取失败") end
    send(protocol.build_shop_reconcile_request, "skin_03")
    assert.are.equal("核对中", bus:item("skin_03").statusLabel)
    service.HasCommodity = original
    send(protocol.build_shop_reconcile_request)
    assert.is_true(bus:item("skin_03").canOpenPanel)
  end)

  it("阵亡开窗按本次编号核价，通知只待核对，凭据到账后主动使用且拒绝旧窗", function()
    local bus, bridge, _, service, bindings, commerce = start_shop_bus(true)
    local session = sink_alpha(bus, true)
    local death = assert(session.combat.death)
    local function open(id)
      bus.remote:FireServer(protocol.build_shop_open_panel_request({
        entryId = session.entryId, connectionEpoch = session.connectionEpoch,
        businessId = "revive_safe", operationId = "open", deathId = id,
      }))
      local reply = bus.received[#bus.received]
      assert.are.equal(constants.MESSAGE_TYPES.SHOP_OPEN_PANEL_RESULT, reply.type)
      assert.are.equal("open", reply.operationId)
      assert.are.equal(id, reply.deathId)
      return reply.allowed
    end
    assert.is_false(open("previous"))
    assert.is_true(open(death.id))
    service.GoodsPurchaseCompleted:emit(bindings.revive_safe.rawId, 9, bus.player)
    bus:drain()
    assert.are.equal("待核对", bus:item("revive_safe").statusLabel)
    assert.are.equal(0, bus.client.syncState.currentSnapshot.combat.death.reviveSafe)
    local function record() return bridge.store:get_active_lease("alpha").profile end
    local verification = record().entitlements.pendingVerifications[1]
    local proof = {
      accountKey = "alpha", entryId = session.entryId, businessId = "revive_safe",
      verificationId = verification.verificationId, nowSeconds = bus.now,
      credential = { credentialType = "platform_confirmation", credentialId = "isolated-safe" },
    }
    local function refresh()
      assert.is_true(commerce.diamondLedger:settle_pending_verification(proof).ok)
      bus.remote:FireServer(protocol.build_shop_reconcile_request({
        entryId = session.entryId, connectionEpoch = session.connectionEpoch, businessId = "revive_safe",
      }))
      bus:drain()
    end
    refresh()
    assert.are.equal(1, bus.client.syncState.currentSnapshot.combat.death.reviveSafe)
    assert.are.equal(0, #record().deathHistory)
    assert.is_false(open(death.id))
    assert.is_truthy(bus.client:send_ship_action({ action = "revive", route = "revive_safe" }))
    bus:step(0)
    bus:drain()
    bus:drain()
    refresh()
    assert.are.equal("revive_safe", record().deathHistory[1].settlementMode)
    assert.are.equal(0, record().reviveCounts.revive_safe)
    assert.is_false(open(death.id))
  end)

  it("M2 商城永久礼包在通知先到时显示待核对，持有确认后只到账一次", function()
    local bus, _, goods, service, bindings = start_shop_bus()
    local item = bindings.starter_pack
    service.GoodsPurchaseCompleted:emit(item.rawId, 1, bus.player)
    bus:drain()
    assert.are.equal("待核对", bus:item("starter_pack").statusLabel)
    assert.is_false(bus:item("starter_pack").offer)
    assert.is_false(bus:item("starter_pack").canOpenPanel)
    assert.are.equal(0, bus:session().combat.growth.balance)
    goods:set_commodity_count("alpha", item.commodityId, 1)
    for _ = 1, 2 do
      service.CommodityObtain:emit(item.commodityId, 1, bus.player, true)
      bus:drain()
      assert.is_true(bus:item("starter_pack").owned)
      assert.are.equal(0, bus:item("starter_pack").pendingVerificationCount)
      assert.are.equal(150, bus:session().combat.growth.balance)
    end
  end)

  it("购买通知先到且查无凭据，重放只保留一份待核对", function()
    local bus, bridge, _, service = start_shop_bus()
    for _ = 1, 2 do
      service.GoodsPurchaseCompleted:emit("raw_diamond_100_001", 2, bus.player)
      bus:drain()
    end
    local profile = bridge.store:get_active_lease("alpha").profile
    assert.are.equal(0, profile.wallet.diamondBalance)
    assert.are.equal(1, #profile.entitlements.pendingVerifications)
  end)

  it("旧代次开窗、旧入场或旧代次核对请求被拒绝且不污染新会话商店视图", function()
    local bus, bridge = start_shop_bus()
    local session = bus:session()
    assert.are.equal(constants.RECOVERY_STATUS.READY, session.recoveryStatus)
    local beforeRevision = bridge.store:get_active_lease("alpha").profile.revision

    bus.player.OnRelay:emit()
    local current = bus:session()
    local receivedBefore = #bus.received

    bus.remote:FireServer(protocol.build_shop_open_panel_request({
      entryId = session.entryId, connectionEpoch = 1, businessId = "diamond_100",
    }))
    bus.remote:FireServer(protocol.build_shop_open_panel_request({
      entryId = session.entryId, connectionEpoch = current.connectionEpoch, businessId = "diamond_100",
    }))
    local panelMessages = {}
    for i = receivedBefore + 1, #bus.received do
      local msg = bus.received[i]
      if msg.type == constants.MESSAGE_TYPES.SHOP_OPEN_PANEL_RESULT then
        panelMessages[#panelMessages + 1] = msg
      end
    end
    assert.are.equal(1, #panelMessages)
    assert.is_true(panelMessages[1].allowed)
    assert.are.equal(current.connectionEpoch, panelMessages[1].connectionEpoch)

    bus.remote:FireServer(protocol.build_shop_reconcile_request({
      entryId = "other-entry", connectionEpoch = current.connectionEpoch, businessId = "auto_aim",
    }))
    bus.remote:FireServer(protocol.build_shop_reconcile_request({
      entryId = current.entryId, connectionEpoch = 1, businessId = "auto_aim",
    }))
    assert.are.equal(0, bridge.store:get_pending_queue_depth("alpha"))
    bus:drain()
    assert.are.equal(beforeRevision, bridge.store:get_active_lease("alpha").profile.revision)
  end)

  it("shop_view 丢弃旧入场商店同步与旧代次开窗回执，并携带当前代次请求", function()
    local view = shop_view.new()
    shop_view.apply_recovery_status(view, constants.RECOVERY_STATUS.READY, {
      entryId = "entry-new", connectionEpoch = 3, confirmedProgress = 0,
      entitlements = { autoAimOwned = true, autoAimEnabled = false, diamondBalance = 0 },
    })
    shop_view.apply_shop_state_sync(view, protocol.build_shop_state_sync({
      entryId = "entry-new", connectionEpoch = 3, snapshotVersion = 1,
      recoveryStatus = constants.RECOVERY_STATUS.READY,
      reconciling = false, pendingReconcile = false, diamondBalance = 0,
      items = {
        {
          businessId = "auto_aim", rawId = "raw_auto_aim_001", catalogValid = true,
          owned = false, autoAimEnabled = false, creditedCount = 0, permanentLimit = 1,
          pendingVerificationCount = 0, queryFailed = false, canOpenPanel = true,
        },
        {
          businessId = "diamond_100", rawId = "raw_diamond_100_001", catalogValid = true,
          owned = false, autoAimEnabled = false, creditedCount = 0, permanentLimit = 5,
          pendingVerificationCount = 0, queryFailed = false, canOpenPanel = true,
        },
      },
    }))
    local open = shop_view.request_open_panel(view, "auto_aim")
    assert.are.equal(3, open.message.connectionEpoch)

    local lateResult = protocol.build_shop_open_panel_result({
      entryId = "entry-new", businessId = "auto_aim", connectionEpoch = 2,
      allowed = true, rawId = "raw_auto_aim_001",
    })
    local handled = shop_view.handle_open_panel_result(view, lateResult)
    assert.are_not.equal("show_purchase_panel", handled.action)
    assert.is_nil(view.activePanel)

    local staleSync = shop_view.apply_shop_state_sync(view, protocol.build_shop_state_sync({
      entryId = "entry-new", connectionEpoch = 1, snapshotVersion = 99,
      recoveryStatus = constants.RECOVERY_STATUS.READY,
      reconciling = false, pendingReconcile = false, diamondBalance = 777,
      items = {},
    }))
    assert.are_not.equal("applied", staleSync.action)
    assert.are.equal("entry-new", view.entryId)
    assert.are.equal(0, view.diamondBalance)
  end)
end)
