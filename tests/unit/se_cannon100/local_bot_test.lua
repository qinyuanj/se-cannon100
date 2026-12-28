local catalog = require("common.core.catalog")
local constants = require("common.core.constants")
local protocol = require("common.protocol.protocol")
local route_config = require("common.domain.route_config")
local entitlement_ledger = require("server.rules.entitlement_ledger")
local island_route = require("server.rules.island_route")
local profile_schema = require("server.rules.profile_schema")
local profile_store = require("server.rules.profile_store")
local session_registry = require("server.rules.session_registry")
local ship_control = require("server.rules.ship_control")
local local_bot = require("server.rules.local_bot")
local datastore_fixture = require("tests.support.datastore_fixture")
local island_route_fixture = require("tests.support.island_route_fixture")

local function make_isolation(alias)
  return {
    mapId = "m0_test_map",
    environment = "studio_test",
    dataStoreName = "se_cannon100_m0_bot_test",
    testScope = "m0_bot_scope",
    testAccountAlias = alias or "test_alpha",
  }
end

local function make_spawn_points()
  return {
    { id = "spawn_north", position = { x = 0, y = 0, z = 40 }, headingDeg = 90, capacity = 2 },
    { id = "spawn_east", position = { x = 40, y = 0, z = 0 }, headingDeg = 180, capacity = 1 },
  }
end

describe("server.rules.local_bot", function()
  it("严格门控：仅 isStudio=true 且 testEnabled=true 时允许创建与接入本地机器人", function()
    local ok1, reason1 = local_bot.is_enabled({ isStudio = false, testEnabled = false })
    assert.is_false(ok1)
    assert.are.equal("not_studio", reason1)

    local ok2, reason2 = local_bot.is_enabled({ isStudio = false, testEnabled = true })
    assert.is_false(ok2)
    assert.are.equal("not_studio", reason2)

    local ok3, reason3 = local_bot.is_enabled({ isStudio = true, testEnabled = false })
    assert.is_false(ok3)
    assert.are.equal("test_disabled", reason3)

    local ok4, reason4 = local_bot.is_enabled({})
    assert.is_false(ok4)
    assert.are.equal("not_studio", reason4)

    local ok5, reason5 = local_bot.is_enabled({ isStudio = true, testEnabled = true })
    assert.is_true(ok5)
    assert.is_nil(reason5)

    -- 门控未通过时，即使尝试入场也会被拒绝且记录拒绝日志
    local prodState = local_bot.new({
      isStudio = false,
      testEnabled = true,
      playSessionId = "prod-session-1",
      runId = "srv-prod-1",
    })
    assert.is_false(local_bot.can_spawn(prodState))
    local rejected = local_bot.enter_and_spawn(prodState, {}, { botId = "alpha" }, 10)
    assert.is_false(rejected.ok)
    assert.are.equal("not_studio", rejected.reason)
    assert.are.equal(0, #local_bot.list_bots(prodState))
    local logs = local_bot.get_logs(prodState)
    assert.are.equal(1, #logs)
    assert.are.equal("bot_rejected", logs[1].event)
    assert.are.equal("not_studio", logs[1].reason)
  end)

  it("为本地机器人分配独立测试身份与独立测试键，与甲/乙真人测试档完全隔离", function()
    local identity = local_bot.build_bot_identity({
      botId = "alpha",
      displayName = "演练艇甲",
    })
    assert.are.equal("alpha", identity.botId)
    assert.are.equal("bot_alpha", identity.accountKey)
    assert.are.equal("bot_alpha", identity.storageKey)
    assert.is_truthy(identity.storageKey:match("^[%w_]+$"))
    assert.are.equal(constants.ACTOR_KINDS.LOCAL_BOT, identity.actorKind)
    assert.are.equal("演练艇甲", identity.displayName)
    assert.are.equal("local_bot_alpha", identity.testAccountAlias)

    -- 与甲/乙真人玩家键完全不同
    local playerAlphaKey = profile_schema.build_storage_key("u_alpha", constants.ACTOR_KINDS.PLAYER)
    local playerBetaKey = profile_schema.build_storage_key("u_beta", constants.ACTOR_KINDS.PLAYER)
    assert.are_not.equal(playerAlphaKey, identity.storageKey)
    assert.are_not.equal(playerBetaKey, identity.storageKey)
  end)

  it("全链路经真实入场/主档/泊位/出船生成机器人战舰，与甲/乙主档隔离并在日志中区分引擎真实玩家名单与机器人", function()
    local backend = datastore_fixture.new()
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_bot_test", "m0_bot_scope", "srv-studio-1"),
      isolation = make_isolation("test_alpha"),
      leaseTtlSeconds = 60,
    })
    local registry = session_registry.new({
      runId = "srv-studio-1",
      spawnPoints = make_spawn_points(),
    })
    local ctrl = ship_control.new()

    -- 真人甲、乙先入场出船，并分别写入已知进度以验证隔离
    local joinAlpha = session_registry.register_player(registry, {
      accountKey = "u_alpha",
      displayName = "PlayerAlpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "conn-alpha",
      requiresRecovery = true,
    }, 10)
    local acqAlpha = store:acquire_entry({
      accountKey = "u_alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = joinAlpha.session.entryId,
      ownerId = "owner-alpha-1",
      testAccountAlias = "test_alpha",
    }, 10)
    assert.is_true(acqAlpha.ok)
    store:record_test_progress({
      accountKey = "u_alpha",
      entryId = joinAlpha.session.entryId,
      opId = "alpha_op_1",
      delta = 1,
    }, 11)
    local spawnAlpha = session_registry.complete_recovery(registry, "u_alpha", { confirmedProgress = 1 }, 11)
    assert.are.equal("spawned", spawnAlpha.action)
    assert.are.equal("spawn_north", spawnAlpha.session.spawnPointId)
    assert.are.equal(1, spawnAlpha.session.slotIndex)

    local joinBeta = session_registry.register_player(registry, {
      accountKey = "u_beta",
      displayName = "PlayerBeta",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "conn-beta",
      requiresRecovery = true,
    }, 12)
    local acqBeta = store:acquire_entry({
      accountKey = "u_beta",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = joinBeta.session.entryId,
      ownerId = "owner-beta-1",
      testAccountAlias = "test_beta",
    }, 12)
    assert.is_true(acqBeta.ok)
    local spawnBeta = session_registry.complete_recovery(registry, "u_beta", acqBeta.sessionProfileData, 12)
    assert.are.equal("spawned", spawnBeta.action)
    assert.are.equal("spawn_north", spawnBeta.session.spawnPointId)
    assert.are.equal(2, spawnBeta.session.slotIndex)

    -- 此时仅剩 spawn_east 的 1 个泊位；本地机器人必须经真实泊位规则落到 spawn_east#1
    local botState = local_bot.new({
      isStudio = true,
      testEnabled = true,
      playSessionId = "studio-session-42",
      runId = "srv-studio-1",
    })
    local deps = {
      registry = registry,
      shipControl = ctrl,
      profileStore = store,
    }

    local entered = local_bot.enter_and_spawn(botState, deps, {
      botId = "drill_1",
      displayName = "LocalBotDrill1",
      ownerId = "bot-owner-guid-1",
    }, 15)
    assert.is_true(entered.ok)
    assert.are.equal("bot_drill_1", entered.identity.accountKey)
    assert.are.equal("bot_drill_1", entered.identity.storageKey)
    assert.are.equal("spawn_east", entered.session.spawnPointId)
    assert.are.equal(1, entered.session.slotIndex)
    assert.are.equal(3, session_registry.get_occupied_capacity(registry))
    assert.is_table(ship_control.get_ship(ctrl, "bot_drill_1"))
    assert.are.equal(entered.session.voyageId, ship_control.get_ship(ctrl, "bot_drill_1").voyageId)

    -- 主档存储键完全隔离：机器人落盘在 bot_drill_1，甲乙未受任何影响
    local botRaw = backend:peek_raw("se_cannon100_m0_bot_test", "m0_bot_scope", "bot_drill_1")
    local alphaRaw = backend:peek_raw("se_cannon100_m0_bot_test", "m0_bot_scope", "u_alpha")
    local betaRaw = backend:peek_raw("se_cannon100_m0_bot_test", "m0_bot_scope", "u_beta")
    assert.is_table(botRaw)
    assert.are.equal(constants.ACTOR_KINDS.LOCAL_BOT, botRaw.actorKind)
    assert.are.equal(0, botRaw.testProgress)
    assert.are.equal(1, alphaRaw.testProgress)
    assert.are.equal(0, betaRaw.testProgress)

    -- 本图泊位已满时，第 2 个机器人按真实容量被拒绝且自动释放刚申请的租约
    local fullRes = local_bot.enter_and_spawn(botState, deps, {
      botId = "drill_2",
      ownerId = "bot-owner-guid-2",
    }, 16)
    assert.is_false(fullRes.ok)
    assert.are.equal(constants.REJECT_REASON.SPAWN_CAPACITY_FULL, fullRes.reason)
    assert.is_nil(session_registry.get_session(registry, "bot_drill_2"))
    assert.is_nil(ship_control.get_ship(ctrl, "bot_drill_2"))
    assert.is_nil(store:get_active_lease("bot_drill_2"))

    -- 运行名单与日志清晰区分引擎真实玩家名单与本地机器人名单
    local roster = local_bot.build_roster_snapshot(botState, {
      { accountKey = "u_beta", displayName = "PlayerBeta" },
      { accountKey = "u_alpha", displayName = "PlayerAlpha" },
    }, registry)
    assert.are.equal("studio-session-42", roster.playSessionId)
    assert.are.equal("srv-studio-1", roster.runId)
    assert.are.equal(2, roster.enginePlayerCount)
    assert.are.equal(1, roster.localBotCount)
    assert.are.equal(3, roster.activeSessionsTotal)
    assert.are.equal(3, roster.occupiedBerths)
    assert.are.equal(3, roster.totalBerths)
    assert.are.equal("u_alpha", roster.enginePlayers[1].accountKey)
    assert.are.equal("u_beta", roster.enginePlayers[2].accountKey)
    assert.are.equal("bot_drill_1", roster.localBots[1].accountKey)
    assert.are.equal("bot_drill_1", roster.localBots[1].storageKey)
    assert.are.equal(entered.session.entryId, roster.localBots[1].entryId)
    assert.are.equal(entered.session.voyageId, roster.localBots[1].voyageId)

    local rosterLine = local_bot.format_roster_log(roster)
    assert.is_truthy(rosterLine:find("session=studio-session-42", 1, true))
    assert.is_truthy(rosterLine:find("run=srv-studio-1", 1, true))
    assert.is_truthy(rosterLine:find("enginePlayers(2)=[u_alpha,u_beta]", 1, true))
    assert.is_truthy(rosterLine:find("localBots(1)=[bot_drill_1", 1, true))
    assert.is_truthy(rosterLine:find("berths=3/3", 1, true))
  end)

  it("主档读取失败时本地机器人保持恢复失败态、不建空档、不出船也不占泊位", function()
    local backend = datastore_fixture.new()
    backend:queue_get_fault("bot_fail", { message = "simulated_datastore_down" })
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_bot_test", "m0_bot_scope", "srv-studio-fail"),
      isolation = make_isolation("local_bot_fail"),
    })
    local registry = session_registry.new({
      runId = "srv-studio-fail",
      spawnPoints = make_spawn_points(),
    })
    local ctrl = ship_control.new()
    local botState = local_bot.new({
      isStudio = true,
      testEnabled = true,
      playSessionId = "studio-session-fail",
      runId = "srv-studio-fail",
    })

    local res = local_bot.enter_and_spawn(botState, {
      registry = registry,
      shipControl = ctrl,
      profileStore = store,
    }, {
      botId = "fail",
      ownerId = "bot-owner-fail",
    }, 20)
    assert.is_false(res.ok)
    assert.are.equal("read_failed", res.reason)
    assert.are.equal(0, session_registry.get_occupied_capacity(registry))
    assert.is_nil(ship_control.get_ship(ctrl, "bot_fail"))
    assert.is_nil(backend:peek_raw("se_cannon100_m0_bot_test", "m0_bot_scope", "bot_fail"))
  end)

  it("全链路复用真实操控序号/转向/停船/移动碰撞与绕岛航线结算，并完成销毁清理旧船旧消息泊位后重新入场无残留", function()
    local backend = datastore_fixture.new()
    local route = route_config.get_default_route()
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_bot_test", "m0_bot_scope", "srv-studio-drill"),
      isolation = make_isolation("test_alpha"),
      leaseTtlSeconds = 60,
    })
    local registry = session_registry.new({
      runId = "srv-studio-drill",
      spawnPoints = {
        { id = "spawn_north", position = island_route_fixture.north_approach(route), headingDeg = 90, capacity = 1 },
      },
    })
    local ctrl = ship_control.new({
      shoreObstacles = {
        {
          id = "island_2",
          kind = "circle",
          x = route.islandCenter.x,
          z = route.islandCenter.z,
          radius = route.islandApproxRadiusMeters,
        },
      },
    })
    local routeState = island_route.new({ route = route })

    -- 预先建立真人甲档案（进度 0），用于确认机器人航线结算完全不影响甲档
    local joinAlpha = session_registry.register_player(registry, {
      accountKey = "u_alpha",
      displayName = "Alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "conn-a",
      requiresRecovery = true,
    }, 1)
    local acqAlpha = store:acquire_entry({
      accountKey = "u_alpha",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      entryId = joinAlpha.session.entryId,
      ownerId = "owner-a",
      testAccountAlias = "test_alpha",
    }, 1)
    assert.is_true(acqAlpha.ok)
    session_registry.leave_session(registry, "u_alpha", 2)
    store:release_entry({ accountKey = "u_alpha", entryId = joinAlpha.session.entryId }, 2)
    assert.are.equal(0, session_registry.get_occupied_capacity(registry))

    local botState = local_bot.new({
      isStudio = true,
      testEnabled = true,
      playSessionId = "studio-drill-session",
      runId = "srv-studio-drill",
    })
    local deps = {
      registry = registry,
      shipControl = ctrl,
      profileStore = store,
      routeState = routeState,
    }

    -- 1) 入场 + 出船（占用唯一的 spawn_north#1）
    local firstEnter = local_bot.enter_and_spawn(botState, deps, {
      botId = "sailor",
      ownerId = "bot-owner-cycle-1",
    }, 10)
    assert.is_true(firstEnter.ok)
    local botKey = firstEnter.identity.accountKey
    local firstEntryId = firstEnter.session.entryId
    local firstVoyageId = firstEnter.session.voyageId
    assert.are.equal("spawn_north", firstEnter.session.spawnPointId)
    assert.are.equal(1, firstEnter.session.slotIndex)
    assert.are.equal(1, session_registry.get_occupied_capacity(registry))

    -- 2) 严格递增输入序号：向南直冲「海岛2」验证岸边碰撞不穿岛 + 旧输入序号被真实 ship_control 拒绝
    local turnSouth = local_bot.submit_turn(botState, deps, botKey, 0, -1, 1, 10.1)
    assert.is_true(turnSouth.accepted)
    assert.are.equal(1, turnSouth.payload.inputSeq)
    assert.are.equal(180, turnSouth.ship.headingDeg)

    -- 重放旧 inputSeq=1 必须被拒绝
    local staleSeq = local_bot.submit_control(botState, deps, botKey, {
      inputSeq = 1,
      dirX = 1,
      dirZ = 0,
      throttle = 1,
      isStop = false,
    }, 10.15)
    assert.is_false(staleSeq.accepted)
    assert.are.equal(constants.REJECT_REASON.STALE_INPUT_SEQ, staleSeq.reason)

    -- 持续向南驶向海岛2，验证真实碰撞校正（船心距离岛心 >= 岛半径 24 + 船半径 2.5 = 26.5）
    local t = 10.1
    local hitShore = false
    for _ = 1, 20 do
      local turnAgain = local_bot.submit_turn(botState, deps, botKey, 0, -1, 1, t)
      assert.is_true(turnAgain.accepted)
      t = t + 0.2
      local stepped = local_bot.step_and_settle(botState, deps, 0.2, t)
      local shipNow = ship_control.get_ship(ctrl, botKey)
      local dx = shipNow.position.x - route.islandCenter.x
      local dz = shipNow.position.z - route.islandCenter.z
      local distFromIsland = math.sqrt(dx * dx + dz * dz)
      assert.is_true(distFromIsland >= 26.5 - 1e-4)
      if stepped.stepResult.ships[1].collidedShore then
        hitShore = true
      end
    end
    assert.is_true(hitShore)

    -- 3) 转向与停船：提交停船后立即停船，继续步进不位移
    local stopRes = local_bot.submit_stop(botState, deps, botKey, t + 0.05)
    assert.is_true(stopRes.accepted)
    assert.is_false(stopRes.ship.isMoving)
    local posAtStop = ship_control.get_ship(ctrl, botKey).position
    local afterStopStep = local_bot.step_and_settle(botState, deps, 0.2, t + 0.25)
    local posAfterStop = ship_control.get_ship(ctrl, botKey).position
    assert.are.equal(0, #afterStopStep.routeCommits)
    assert.is_true(math.abs(posAfterStop.x - posAtStop.x) < 1e-6)
    assert.is_true(math.abs(posAfterStop.z - posAtStop.z) < 1e-6)

    -- 4) 沿绕「海岛2」航点操控完成一整圈并走真实航线结算到独立测试键主档
    local waypoints = island_route_fixture.waypoints(route)
    local completedCommit = nil
    t = t + 0.3
    for _, wp in ipairs(waypoints) do
      for _ = 1, 50 do
        local shipNow = ship_control.get_ship(ctrl, botKey)
        local dx = wp.x - shipNow.position.x
        local dz = wp.z - shipNow.position.z
        if (dx * dx + dz * dz) <= 4 then
          break
        end
        local moveRes = local_bot.submit_turn(botState, deps, botKey, dx, dz, 1, t)
        assert.is_true(moveRes.accepted)
        t = t + 0.2
        local settled = local_bot.step_and_settle(botState, deps, 0.2, t)
        if #settled.routeCommits > 0 then
          completedCommit = settled.routeCommits[1]
          break
        end
      end
      if completedCommit then
        break
      end
    end
    assert.is_table(completedCommit)
    assert.is_true(completedCommit.ok)
    assert.are.equal(1, completedCommit.confirmedProgress)
    assert.are.equal(1, session_registry.get_session(registry, botKey).confirmedProgress)
    -- 真人甲档仍为 0
    assert.are.equal(0, backend:peek_raw("se_cannon100_m0_bot_test", "m0_bot_scope", "u_alpha").testProgress)

    -- 5) 销毁并清理旧船、旧消息、航线进度、泊位与主档租约，核验零残留
    local destroyed = local_bot.destroy_and_cleanup(botState, deps, botKey, t + 1)
    assert.is_true(destroyed.ok)
    assert.are.equal(firstEntryId, destroyed.cleanedEntryId)
    assert.are.equal(firstVoyageId, destroyed.cleanedVoyageId)
    assert.are.equal("spawn_north", destroyed.cleanedSpawnPointId)
    assert.are.equal(1, destroyed.cleanedSlotIndex)
    assert.is_true(destroyed.residual.isClean)
    assert.is_false(destroyed.residual.hasActiveSession)
    assert.is_false(destroyed.residual.hasActiveShip)
    assert.is_false(destroyed.residual.hasRouteProgress)
    assert.is_false(destroyed.residual.hasActiveLease)
    assert.are.equal(0, destroyed.residual.pendingMessageCount)
    assert.is_false(destroyed.residual.berthStillOccupied)
    assert.are.equal(0, session_registry.get_occupied_capacity(registry))

    -- 6) 重放旧入场/旧出船操控消息必须被真实规则拒绝
    local stalePayload = protocol.build_control_input({
      entryId = firstEntryId,
      voyageId = firstVoyageId,
      inputSeq = 999,
      dirX = 1,
      dirZ = 0,
      throttle = 1,
      isStop = false,
    })
    local okAuth, authReason = session_registry.validate_action_authority(
      registry,
      { accountKey = botKey, actorKind = constants.ACTOR_KINDS.LOCAL_BOT },
      firstEntryId,
      firstVoyageId
    )
    assert.is_false(okAuth)
    assert.are.equal(constants.REJECT_REASON.STALE_ENTRY, authReason)
    local staleShipSubmit = ship_control.submit_input(
      ctrl,
      { accountKey = botKey, actorKind = constants.ACTOR_KINDS.LOCAL_BOT },
      stalePayload,
      t + 2
    )
    assert.is_false(staleShipSubmit.accepted)
    assert.are.equal(constants.REJECT_REASON.STALE_ENTRY, staleShipSubmit.reason)

    -- 7) 重新入场：获全新 entryId/voyageId、读回已确认进度 1、复用已释放的 spawn_north#1 泊位
    local reentry = local_bot.enter_and_spawn(botState, deps, {
      botId = "sailor",
      ownerId = "bot-owner-cycle-2",
    }, t + 5)
    assert.is_true(reentry.ok)
    assert.is_true(reentry.isReentry)
    assert.are.equal(2, reentry.bot.cycleCount)
    assert.are_not.equal(firstEntryId, reentry.session.entryId)
    assert.are_not.equal(firstVoyageId, reentry.session.voyageId)
    assert.are.equal("spawn_north", reentry.session.spawnPointId)
    assert.are.equal(1, reentry.session.slotIndex)
    assert.are.equal(1, reentry.session.confirmedProgress)
    assert.are.equal(1, session_registry.get_occupied_capacity(registry))

    -- 重新入场后，旧出船操控依然被拒绝，新出船从 inputSeq=1 正常转向与停船
    local staleAfterReentry = ship_control.submit_input(
      ctrl,
      { accountKey = botKey, actorKind = constants.ACTOR_KINDS.LOCAL_BOT },
      stalePayload,
      t + 6
    )
    assert.is_false(staleAfterReentry.accepted)
    assert.are.equal(constants.REJECT_REASON.STALE_ENTRY, staleAfterReentry.reason)

    local newTurn = local_bot.submit_turn(botState, deps, botKey, 1, 0, 0.8, t + 6.1)
    assert.is_true(newTurn.accepted)
    assert.are.equal(1, newTurn.payload.inputSeq)
    assert.are.equal(reentry.session.entryId, newTurn.payload.entryId)
    assert.are.equal(reentry.session.voyageId, newTurn.payload.voyageId)

    local newStop = local_bot.submit_stop(botState, deps, botKey, t + 6.3)
    assert.is_true(newStop.accepted)
    assert.are.equal(2, newStop.payload.inputSeq)
    assert.is_false(newStop.ship.isMoving)
  end)

  it("演练剧本驱动仅覆盖入场/出船/转向/停船/销毁/重进，不包含开炮、漂流瓶或复活", function()
    local phases = {
      local_bot.plan_drill_action({ phase = local_bot.PHASES.IDLE, enteredAtSeconds = 0 }, 0),
      local_bot.plan_drill_action({ phase = local_bot.PHASES.SAILING, enteredAtSeconds = 10 }, 10.5),
      local_bot.plan_drill_action({ phase = local_bot.PHASES.SAILING, enteredAtSeconds = 10 }, 12.5),
      local_bot.plan_drill_action({ phase = local_bot.PHASES.SAILING, enteredAtSeconds = 10 }, 14.5),
      local_bot.plan_drill_action({ phase = local_bot.PHASES.SAILING, enteredAtSeconds = 10 }, 16.5),
      local_bot.plan_drill_action({ phase = local_bot.PHASES.DESTROYED, destroyedAtSeconds = 16.5 }, 18.0),
    }
    assert.are.equal("enter_and_spawn", phases[1].action)
    assert.are.equal("turn", phases[2].action)
    assert.are.equal("turn", phases[3].action)
    assert.are.equal("stop", phases[4].action)
    assert.are.equal("destroy_and_cleanup", phases[5].action)
    assert.are.equal("reenter", phases[6].action)
  end)

  it("机器人平台接口提供器返回明确带 isSimulated/providerKind 标识的模拟结果，绝不冒充真实平台回调或污染真人实测", function()
    local backend = datastore_fixture.new()
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_bot_test", "m0_bot_scope", "srv-studio-plat"),
      isolation = make_isolation("local_bot_plat"),
      leaseTtlSeconds = 60,
    })
    local registry = session_registry.new({
      runId = "srv-studio-plat",
      spawnPoints = make_spawn_points(),
    })
    local ctrl = ship_control.new()

    local envCatalog = catalog.build_environment_catalog("studio_test", {
      auto_aim = {
        rawId = "raw_auto_aim_studio",
        productId = "prod_auto_aim_studio",
        commodityId = 7001,
      },
      diamond_100 = {
        rawId = "raw_diamond_100_studio",
        productId = "prod_diamond_100_studio",
        commodityId = 7002,
      },
    })
    local ledger = entitlement_ledger.new({
      envCatalog = envCatalog,
      profileStore = store,
    })

    local botState = local_bot.new({
      isStudio = true,
      testEnabled = true,
      playSessionId = "studio-plat-session",
      runId = "srv-studio-plat",
    })
    local enterRes = local_bot.enter_and_spawn(botState, {
      registry = registry,
      shipControl = ctrl,
      profileStore = store,
    }, {
      botId = "plat_1",
      ownerId = "bot-owner-plat-1",
    }, 10)
    assert.is_true(enterRes.ok)
    local botKey = enterRes.identity.accountKey

    -- 构造机器人平台模拟提供器（模拟 HasCommodity / GetCommodityCount，不依赖真实 Player）
    local provider = local_bot.create_platform_provider(botState, {
      [botKey] = {
        [7001] = { hasCommodity = true, count = 1 },
        [7002] = { hasCommodity = false, count = 0 },
      },
    })

    -- 1) 对已注册本地机器人返回明确标识的模拟结果且不抛异常
    local botAutoAim = provider(botKey, 7001, catalog.BUSINESS_IDS.AUTO_AIM)
    assert.is_true(botAutoAim.ok)
    assert.is_true(botAutoAim.hasCommodity)
    assert.are.equal(1, botAutoAim.count)
    assert.is_true(botAutoAim.isSimulated)
    assert.are.equal("local_bot_mock", botAutoAim.providerKind)
    assert.are.equal(constants.ACTOR_KINDS.LOCAL_BOT, botAutoAim.actorKind)

    -- 2) 未配置默认值的商品安全返回 hasCommodity=false, count=0 且保留模拟标识
    local botDefault = provider(botKey, 9999, "unknown_biz")
    assert.is_true(botDefault.ok)
    assert.is_false(botDefault.hasCommodity)
    assert.are.equal(0, botDefault.count)
    assert.is_true(botDefault.isSimulated)
    assert.are.equal("local_bot_mock", botDefault.providerKind)

    -- 3) 传入真人账号键必须被拒绝（防止误把真人平台查询替换为机器人模拟值）
    local realRejected = provider("u_alpha", 7001, catalog.BUSINESS_IDS.AUTO_AIM)
    assert.is_false(realRejected.ok)
    assert.are.equal("not_local_bot", realRejected.error)
    assert.is_true(realRejected.isSimulated)
    assert.are.equal("local_bot_mock", realRejected.providerKind)

    -- 4) 非 Studio 状态下构造的提供器一律拒绝模拟返回
    local prodState = local_bot.new({
      isStudio = false,
      testEnabled = true,
      playSessionId = "prod-plat",
      runId = "srv-prod-plat",
    })
    local prodProvider = local_bot.create_platform_provider(prodState, {})
    local prodRes = prodProvider(botKey, 7001, catalog.BUSINESS_IDS.AUTO_AIM)
    assert.is_false(prodRes.ok)
    assert.are.equal("not_studio", prodRes.error)
    assert.is_true(prodRes.isSimulated)

    -- 5) 将模拟查询结果接入 entitlement_ledger 入场核对：
    --    机器人可安全走通核对而不抛异常；审计日志明确标注 simulated_reconcile / isSimulated=true；
    --    且真实平台实收回调过滤结果为 0，observedPlatformMappings 保持空（绝不冒充实测）。
    local recRes = ledger:reconcile_on_entry({
      accountKey = botKey,
      entryId = enterRes.session.entryId,
      queryByBusinessId = {
        auto_aim = botAutoAim,
        diamond_100 = provider(botKey, 7002, catalog.BUSINESS_IDS.DIAMOND_100),
      },
      nowSeconds = 11,
    })
    assert.is_true(recRes.ok)
    assert.is_true(recRes.profile.entitlements.autoAimOwned)
    assert.is_true(recRes.profile.entitlements.deliveryEvidence.auto_aim.isSimulated)

    local auditLog = ledger:get_audit_log()
    assert.are.equal(2, #auditLog)
    for _, entry in ipairs(auditLog) do
      assert.is_true(entry.isSimulated)
      assert.are.equal("simulated_reconcile", entry.source)
      assert.are_not.equal("GoodsPurchaseCompleted", entry.callbackName)
      assert.are_not.equal("CommodityObtain", entry.callbackName)
    end
    assert.are.equal(0, #ledger:get_observed_platform_mappings())
    assert.are.equal(0, #local_bot.filter_real_platform_callbacks(auditLog))

    -- 6) 真人玩家实际收到真实平台回调时，filter_real_platform_callbacks 与 observedPlatformMappings 只记录实收结果
    ledger:record_purchase_completed({
      accountKey = "u_alpha",
      entryId = nil,
      goodsId = "raw_auto_aim_studio",
      goodsNum = 1,
      isSimulated = false,
      nowSeconds = 12,
    })
    local realCallbacks = local_bot.filter_real_platform_callbacks(ledger:get_audit_log())
    assert.are.equal(1, #realCallbacks)
    assert.are.equal("u_alpha", realCallbacks[1].accountKey)
    assert.are.equal("GoodsPurchaseCompleted", realCallbacks[1].callbackName)
    assert.is_false(realCallbacks[1].isSimulated)
    assert.are.equal(1, #ledger:get_observed_platform_mappings())
    assert.are.equal("u_alpha", ledger:get_observed_platform_mappings()[1].accountKey)
  end)

  it("活跃机器人重复入场保持唯一入场与唯一出船，销毁时清空挂起旧消息并输出可核对的结构化事件日志", function()
    local backend = datastore_fixture.new()
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_bot_test", "m0_bot_scope", "srv-studio-dedup"),
      isolation = make_isolation("local_bot_dedup"),
      leaseTtlSeconds = 60,
    })
    local registry = session_registry.new({
      runId = "srv-studio-dedup",
      spawnPoints = make_spawn_points(),
    })
    local ctrl = ship_control.new()
    local botState = local_bot.new({
      isStudio = true,
      testEnabled = true,
      playSessionId = "studio-dedup-session",
      runId = "srv-studio-dedup",
    })
    local deps = {
      registry = registry,
      shipControl = ctrl,
      profileStore = store,
    }

    local first = local_bot.enter_and_spawn(botState, deps, {
      botId = "solo",
      ownerId = "bot-owner-solo-1",
    }, 10)
    assert.is_true(first.ok)
    assert.are.equal(1, first.bot.cycleCount)

    local turn1 = local_bot.submit_turn(botState, deps, first.identity.accountKey, 1, 0, 1, 11)
    assert.is_true(turn1.accepted)
    assert.are.equal(1, turn1.payload.inputSeq)

    -- 活跃状态重复入场：必须去重，保持原 entryId/voyageId/cycleCount/inputSeq
    local dup = local_bot.enter_and_spawn(botState, deps, {
      botId = "solo",
      ownerId = "bot-owner-solo-dup",
    }, 12)
    assert.is_true(dup.ok)
    assert.is_true(dup.deduplicated)
    assert.are.equal(first.session.entryId, dup.session.entryId)
    assert.are.equal(first.session.voyageId, dup.session.voyageId)
    assert.are.equal(1, dup.bot.cycleCount)
    assert.are.equal(1, ship_control.get_ship(ctrl, first.identity.accountKey).lastInputSeq)

    -- 提交一条被拒绝的旧序号消息（会滞留在 pendingMessages），销毁后必须彻底清空
    local badSeq = local_bot.submit_control(botState, deps, first.identity.accountKey, {
      inputSeq = 1,
      dirX = 0,
      dirZ = 1,
      throttle = 1,
      isStop = false,
    }, 12.5)
    assert.is_false(badSeq.accepted)
    assert.are.equal(1, local_bot.get_bot(botState, first.identity.accountKey).pendingMessageCount)

    local destroyed = local_bot.destroy_and_cleanup(botState, deps, first.identity.accountKey, 13)
    assert.is_true(destroyed.ok)
    assert.are.equal(1, destroyed.clearedMessages)
    assert.is_true(destroyed.residual.isClean)
    assert.are.equal(0, destroyed.residual.pendingMessageCount)

    -- 核验事件日志格式化输出包含试玩会话、运行编号、账号键、独立存储键与销毁清理事件
    local logs = local_bot.get_logs(botState)
    local lastLog = logs[#logs]
    assert.are.equal("bot_destroyed", lastLog.event)
    local formatted = local_bot.format_event_log(lastLog)
    assert.is_truthy(formatted:find("bot_destroyed", 1, true))
    assert.is_truthy(formatted:find("session=studio-dedup-session", 1, true))
    assert.is_truthy(formatted:find("run=srv-studio-dedup", 1, true))
    assert.is_truthy(formatted:find("acct=bot_solo", 1, true))
    assert.is_truthy(formatted:find("key=bot_solo", 1, true))
  end)

  it("提供分步宿主状态同步接口，支持恢复失败重置、销毁残留核对与完整日志记录", function()
    local backend = datastore_fixture.new()
    local store = profile_store.new({
      storage = backend:open_handle("se_cannon100_m0_bot_test", "m0_bot_scope", "srv-host-step"),
      isolation = make_isolation("local_bot_step"),
      leaseTtlSeconds = 60,
    })
    local registry = session_registry.new({
      runId = "srv-host-step",
      spawnPoints = make_spawn_points(),
    })
    local ctrl = ship_control.new()
    local botState = local_bot.new({
      isStudio = true,
      testEnabled = true,
      playSessionId = "studio-step-session",
      runId = "srv-host-step",
    })
    local deps = {
      registry = registry,
      shipControl = ctrl,
      profileStore = store,
    }

    local began = local_bot.begin_host_entry(botState, { botId = "step_1" }, 10)
    assert.is_true(began.ok)
    local botKey = began.identity.accountKey
    assert.are.equal("bot_step_1", botKey)
    assert.are.equal("bot_step_1", began.identity.storageKey)

    local reg = session_registry.register_player(registry, {
      accountKey = botKey,
      displayName = began.identity.displayName,
      actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
      connectionId = began.identity.connectionId,
      requiresRecovery = true,
    }, 10)
    local regRec = local_bot.record_host_register_result(botState, botKey, reg, 10)
    assert.is_true(regRec.ok)
    assert.are.equal(local_bot.PHASES.ENTERING, local_bot.get_bot(botState, botKey).phase)

    -- 模拟读档失败：sync_host_session 必须把机器人从 ENTERING 恢复为 IDLE 并记录失败日志
    local failed = session_registry.fail_recovery(registry, botKey, 11)
    local failedSync = local_bot.sync_host_session(botState, botKey, failed.session, 11)
    assert.are.equal("recovery_failed", failedSync.transition)
    assert.are.equal(local_bot.PHASES.IDLE, local_bot.get_bot(botState, botKey).phase)

    -- 再次恢复并出船成功：sync_host_session 切为 SAILING 并记录出船日志
    local completed = session_registry.complete_recovery(registry, botKey, { confirmedProgress = 0 }, 12)
    assert.are.equal("spawned", completed.action)
    ship_control.register_ship(ctrl, {
      accountKey = botKey,
      entryId = completed.session.entryId,
      voyageId = completed.session.voyageId,
      position = completed.session.shipPosition,
      headingDeg = completed.session.shipHeadingDeg,
    }, 12)
    local spawnedSync = local_bot.sync_host_session(botState, botKey, completed.session, 12)
    assert.are.equal("spawned", spawnedSync.transition)
    assert.are.equal(local_bot.PHASES.SAILING, local_bot.get_bot(botState, botKey).phase)
    assert.are.equal(1, local_bot.get_bot(botState, botKey).cycleCount)

    -- 标记销毁中并在离场清理后完成核对
    local leaving = local_bot.begin_host_destroy(botState, botKey, 15)
    assert.is_true(leaving.ok)
    assert.are.equal(local_bot.PHASES.DESTROYING, local_bot.get_bot(botState, botKey).phase)
    assert.are.equal("wait", local_bot.plan_drill_action(local_bot.get_bot(botState, botKey), 16).action)

    local cleanup = session_registry.leave_session(registry, botKey, 15)
    ship_control.unregister_ship(ctrl, botKey, cleanup.entryId, cleanup.voyageId)
    local doneDestroy = local_bot.complete_host_destroy(botState, deps, botKey, cleanup, 16)
    assert.is_true(doneDestroy.ok)
    assert.is_true(doneDestroy.residual.isClean)
    assert.are.equal(local_bot.PHASES.DESTROYED, local_bot.get_bot(botState, botKey).phase)

    local logs = local_bot.get_logs(botState)
    local events = {}
    for _, entry in ipairs(logs) do
      events[entry.event] = true
    end
    assert.is_true(events.bot_entered)
    assert.is_true(events.bot_recovery_failed)
    assert.is_true(events.bot_spawned)
    assert.is_true(events.bot_destroyed)
  end)
end)
