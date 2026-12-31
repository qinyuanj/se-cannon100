local constants = require("common.core.constants")
local combat = require("common.protocol.combat_protocol")
local seaMap = require("common.domain.sea_map")
local pickups = require("server.rules.pickups")
local registry = require("server.rules.session_registry")
local profile_schema = require("server.rules.profile_schema")
local telemetry_bridge = require("server.host.telemetry_bridge")
local transport = require("tests.support.combat_runtime_fixture")
local kill_runtime = require("tests.support.kill_runtime_fixture")

local AI_KIND = constants.ACTOR_KINDS.PRODUCTION_AI

local function start_production(config, guard, extraHooks)
  local hooks = {
    combat = {
      scene = seaMap.get_scene(),
      sweep = function() end,
      pickups = { idPrefix = "ai-runtime" },
    },
    getConfigValue = function(key, fallback)
      if config[key] ~= nil then
        return config[key]
      end
      return fallback
    end,
    testGateMode = "production",
    storageScope = {
      production = true,
      environment = "production",
      testScope = "production",
    },
    configGuard = guard,
  }
  for key, value in pairs(extraHooks or {}) do
    hooks[key] = value
  end
  return transport.start(hooks)
end

local function ai_sessions(runtime)
  local result = {}
  for accountKey, session in pairs(runtime.registry.sessionsByAccount) do
    if session.actorKind == AI_KIND then
      result[#result + 1] = { accountKey = accountKey, session = session }
    end
  end
  table.sort(result, function(first, second)
    return first.accountKey < second.accountKey
  end)
  return result
end

local function disable_ai_strategy(runtime, accountKey)
  local record = runtime.productionAI:get_record(accountKey)
  assert.is_not_nil(record)
  record.controller.options.engageRadius = 0
  record.controller.options.disengageRadius = 0
  record.controller.options.fireRange = 0
end

local function fire(runtime, session, operationId, direction)
  local sender = {
    accountKey = session.accountKey,
    playerId = session.playerId,
    displayName = session.displayName,
    actorKind = session.actorKind,
    connectionId = session.connectionId,
  }
  local payload = assert(combat.build_weapon_intent(
    session.entryId,
    session.voyageId,
    operationId,
    {
      weapon = "cannon",
      aimMode = "tap",
      direction = direction,
      rangeFraction = 1,
    },
    session.connectionEpoch
  ))
  local result = runtime:submit_weapon_intent(sender, payload)
  assert.is_true(result.message.accepted, tostring(result.message.reason))
  return result
end

describe("正式服补房 AI 宿主装配", function()
  it("关测正式服默认目标为 80，每 2 秒至多补 4 艘且首轮选好首选技能", function()
    local bus = start_production({})
    local runtime = bus.server
    local config = runtime.production_ai_config()
    assert.is_true(config.enabled)
    assert.are.equal(80, config.targetPopulation)
    assert.are.equal(80, runtime.productionAI:snapshot().targetPopulation)

    bus:step(0.1)
    assert.are.equal(4, #ai_sessions(runtime))
    assert.are.equal(5, runtime.registry.occupiedCapacity)
    assert.are.equal(4, runtime.productionAI:snapshot().botCount)
    assert.are.equal(5, #runtime.rankings.board:get_board("bounty"))

    bus:step(1.8)
    assert.are.equal(4, #ai_sessions(runtime))
    assert.are.equal(4, runtime.productionAI:snapshot().botCount)

    bus:step(0.2)
    local bots = ai_sessions(runtime)
    assert.are.equal(8, #bots)
    assert.are.equal(9, runtime.registry.occupiedCapacity)
    assert.are.equal(8, runtime.productionAI:snapshot().botCount)
    assert.are.equal(9, #runtime.rankings.board:get_board("bounty"))
    local names = {}
    for _, item in ipairs(bots) do
      assert.are.same({ 10 }, item.session.combat.growth.skills)
      local name = item.session.displayName
      assert.is_nil(names[name])
      names[name] = true
      assert.are.equal(item.accountKey, item.session.playerId)
      assert.are.equal(name, runtime.rankings.board:get_player_snapshot(item.accountKey).displayName)
      assert.are.equal(name, runtime.areaState.objects[item.session.voyageId].overhead.displayName)
    end
  end)

  it("关测模式下按配置补房、首选技能，关停时清空泊位实体弹体与榜单", function()
    local config = { ai_fill_enabled = true, ai_target_population = 5 }
    local locked, released = {}, {}
    local guard = {
      lock_salvo = function(_, salvoId)
        locked[#locked + 1] = salvoId
        return { ok = true }
      end,
      release_salvo = function(_, salvoId)
        released[#released + 1] = salvoId
        return { ok = true }
      end,
      lock_death = function()
        return { ok = true }
      end,
      release_death = function()
        return { ok = true }
      end,
    }
    local bus = start_production(config, guard)
    local runtime = bus.server
    assert.are.equal("production", runtime.testGates.mode)
    assert.is_true(runtime.testGates.productionScope)
    assert.is_false(runtime.testGates.localBotEnabled)
    assert.is_false(runtime.testGates.testEntriesEnabled)

    bus:step(1)
    local bots = ai_sessions(runtime)
    assert.are.equal(4, #bots)
    assert.are.equal(5, runtime.registry.occupiedCapacity)
    for _, item in ipairs(bots) do
      assert.are.same({ 10 }, item.session.combat.growth.skills)
      assert.is_true(profile_schema.validate_profile(
        runtime.productionAI:get_record(item.accountKey).memory.profile
      ))
    end
    bus:step(1)
    assert.are.equal(4, #ai_sessions(runtime))

    config.ai_target_population = 9
    bus:step(1)
    bots = ai_sessions(runtime)
    assert.are.equal(8, #bots)
    assert.are.equal(9, runtime.registry.occupiedCapacity)
    for _, item in ipairs(bots) do
      disable_ai_strategy(runtime, item.accountKey)
    end
    local alpha = registry.get_session(runtime.registry, "alpha")
    local shooter = bots[1].session
    runtime:update_ship_pose("alpha", { x = 0, y = 0.5, z = 25 }, 180)
    runtime:update_ship_pose(shooter.accountKey, { x = 0, y = 0.5, z = 50 }, 180)
    runtime:update_combat_state(shooter, { hp = 500, cooldowns = {} })
    bus:step(0)
    local shot = fire(runtime, registry.get_session(runtime.registry, shooter.accountKey), "clear-salvo",
      { x = 0, z = -1 })
    local salvoId = shot.message.salvo.id
    assert.are.equal(salvoId, locked[#locked])
    assert.is_not_nil(runtime.areaState.objects[salvoId])
    runtime.effectsByAccount[shooter.accountKey] = { stunnedUntil = 99 }
    local oldVoyages = {}
    local firstOldVoyage = shooter.voyageId
    for _, item in ipairs(bots) do
      oldVoyages[item.session.voyageId] = true
    end

    config.ai_target_population = 0
    runtime.productionAI.population.nextPatrolAt = bus.now + 0.001
    bus:step(0.01)
    assert.are.equal(0, #ai_sessions(runtime))
    assert.are.equal(1, runtime.registry.occupiedCapacity)
    assert.are.equal(1, #runtime.rankings.board:get_board("bounty"))
    assert.are.equal(1, #runtime.rankings.board:get_board("kills"))
    assert.are.same({}, runtime.productionAI.records)
    assert.are.equal(0, runtime.productionAI:snapshot().botCount)
    for objectId, object in pairs(runtime.areaState.objects) do
      assert.is_nil(oldVoyages[object.voyageId], "残留区域对象 " .. objectId)
    end
    assert.is_nil(runtime.areaState.objects[salvoId])
    assert.is_nil(next(runtime.salvoConfigLocks))
    assert.is_nil(next(runtime.deathConfigLocks))
    assert.are.equal(salvoId, released[#released])
    assert.is_nil(runtime.effectsByAccount[shooter.accountKey])
    assert.is_nil(registry.get_session(runtime.registry, bots[1].accountKey))
    assert.are_not.equal(firstOldVoyage, registry.get_session(runtime.registry, "alpha").voyageId)
    assert.is_not_nil(alpha)
  end)

  it("最后一名真人离场立即清空补房 AI、泊位、实体与榜单残留", function()
    local config = { ai_fill_enabled = true, ai_target_population = 4 }
    local bus = start_production(config)
    local runtime = bus.server
    bus:step(1)
    local bots = ai_sessions(runtime)
    assert.are.equal(3, #bots)
    local botVoyages = {}
    local botEntries = {}
    for _, item in ipairs(bots) do
      botVoyages[item.session.voyageId] = true
      botEntries[#botEntries + 1] = item.session.entryId
    end
    assert.are.equal(4, runtime.registry.occupiedCapacity)

    bus.players.PlayerRemoving:emit(bus.player)
    assert.are.equal(0, #ai_sessions(runtime))
    assert.are.equal(0, runtime.registry.occupiedCapacity)
    assert.are.same({}, runtime.productionAI.records)
    assert.are.equal(0, runtime.productionAI:snapshot().botCount)
    for _, boardId in ipairs({ "bounty", "reward", "kills", "net_kills", "max_streak" }) do
      assert.are.same({}, runtime.rankings.board:get_board(boardId))
    end
    for objectId, object in pairs(runtime.areaState.objects) do
      assert.is_nil(botVoyages[object.voyageId], "残留区域对象 " .. objectId)
    end
    for _, entryId in ipairs(botEntries) do
      assert.is_nil(runtime.registry.closedEntryIds[entryId])
    end
    assert.is_nil(next(runtime.salvoConfigLocks))
    assert.is_nil(next(runtime.deathConfigLocks))
  end)

  it("两次巡检间观测到目标归零立即清场且恢复配置不接回旧 AI", function()
    local config = { ai_fill_enabled = true, ai_target_population = 4 }
    local bus = start_production(config)
    local runtime = bus.server
    bus:step(0.1)
    local oldBots = ai_sessions(runtime)
    assert.are.equal(3, #oldBots)
    local oldKeys, oldEntries = {}, {}
    for _, item in ipairs(oldBots) do
      oldKeys[item.accountKey] = true
      oldEntries[#oldEntries + 1] = item.session.entryId
    end
    assert.is_true(runtime.productionAI.population.nextPatrolAt > bus.now)

    config.ai_target_population = 0
    bus:step(0.01)
    assert.are.equal(0, #ai_sessions(runtime))
    assert.are.same({}, runtime.productionAI.records)
    assert.are.equal(0, runtime.productionAI:snapshot().botCount)
    for _, entryId in ipairs(oldEntries) do
      assert.is_nil(runtime.registry.closedEntryIds[entryId])
    end

    config.ai_target_population = 4
    bus:step(0.01)
    assert.are.equal(0, #ai_sessions(runtime))
    bus:step(2.1)
    local freshBots = ai_sessions(runtime)
    assert.are.equal(3, #freshBots)
    for _, item in ipairs(freshBots) do
      assert.is_nil(oldKeys[item.accountKey])
    end
  end)

  it("补房关闭不依赖测试门控，重新开启目标后继续补房", function()
    local config = { ai_fill_enabled = false, ai_target_population = 3 }
    local bus = start_production(config)
    bus:step(1)
    assert.are.equal(0, #ai_sessions(bus.server))
    config.ai_fill_enabled = true
    bus:step(2)
    assert.are.equal(2, #ai_sessions(bus.server))
    assert.are.equal(3, bus.server.registry.occupiedCapacity)
  end)

  it("补房 AI 经权威控制提交操船请求，并沿开放拾取路径入账内存奖励", function()
    local controls = {}
    local config = { ai_fill_enabled = true, ai_target_population = 2 }
    local bus = start_production(config, nil, {
      onControlInput = function(_, sender, payload)
        controls[#controls + 1] = {
          accountKey = sender.accountKey,
          actorKind = sender.actorKind,
          entryId = payload.entryId,
          voyageId = payload.voyageId,
          connectionEpoch = payload.connectionEpoch,
          dirX = payload.dirX,
          dirZ = payload.dirZ,
          throttle = payload.throttle,
          isStop = payload.isStop,
        }
        return { accepted = true }
      end,
    })
    local runtime = bus.server
    bus:step(0.1)
    local bot = ai_sessions(runtime)[1]
    assert.is_not_nil(bot)
    bus:step(0.1)
    local record = runtime.productionAI:get_record(bot.accountKey)
    assert.is_not_nil(record.lastControl)
    assert.is_true(#controls >= 1)
    assert.are.equal(bot.accountKey, controls[1].accountKey)
    assert.are.equal(AI_KIND, controls[1].actorKind)
    assert.are.equal(bot.session.entryId, controls[1].entryId)
    assert.are.equal(bot.session.voyageId, controls[1].voyageId)
    assert.are.equal(bot.session.connectionEpoch, controls[1].connectionEpoch)

    pickups.set_roll(runtime.pickups, "bottle", 1)
    local bottle = assert(pickups.spawn_bottle(runtime.pickups, bus.now).object)
    assert.is_true(runtime:publish_area_object(bottle))
    runtime:update_ship_pose(bot.accountKey, bottle.position, 0)
    bus:step(0.1)
    local current = registry.get_session(runtime.registry, bot.accountKey)
    assert.are.equal("confirmed", current.combat.pickup.status)
    assert.are.equal(bottle.id, current.combat.pickup.id)
    assert.are.equal(50, record.memory.profile.wallet.beriBalance)
    assert.is_nil(runtime.pickups.bottles[bottle.id])
    assert.is_nil(runtime.areaState.objects[bottle.id])
  end)

  it("满员时新真人入场先顶掉已阵亡 AI，再无阵亡时按本局赏格榜让位", function()
    local config = { ai_fill_enabled = true, ai_target_population = 100 }
    local bus = start_production(config)
    local runtime = bus.server
    runtime.productionAI.population.fillBatchLimit = 99
    bus:step(0.1)
    local bots = ai_sessions(runtime)
    assert.are.equal(99, #bots)
    assert.are.equal(100, runtime.registry.occupiedCapacity)
    local available = {}
    for _, name in ipairs(require("server.rules.ai_names").available({})) do
      available[name] = true
    end
    for _, item in ipairs(bots) do
      assert.is_true(available[item.session.displayName])
      available[item.session.displayName] = nil
      disable_ai_strategy(runtime, item.accountKey)
    end
    local deadKey = bots[1].accountKey
    runtime.productionAI.population:on_bot_sunk(deadKey, 1, 900)

    local bravo = assert(runtime:relay_client(transport.player("bravo")).action == "spawned")
    assert.is_true(bravo)
    assert.is_not_nil(registry.get_session(runtime.registry, "bravo"))
    assert.is_nil(registry.get_session(runtime.registry, deadKey))
    assert.is_nil(runtime.productionAI:get_record(deadKey))
    assert.are.equal(98, runtime.productionAI:snapshot().botCount)
    assert.are.equal(100, runtime.registry.occupiedCapacity)

    runtime.rankings.board:set_player_level(bots[2].accountKey, 2, bus.now)
    local topBounty = assert(runtime.rankings.board:get_top_bounty()[1])
    assert.are.equal(bots[2].accountKey, topBounty.accountKey)
    local charlie = assert(runtime:relay_client(transport.player("charlie")).action == "spawned")
    assert.is_true(charlie)
    assert.is_not_nil(registry.get_session(runtime.registry, "charlie"))
    assert.is_nil(registry.get_session(runtime.registry, bots[2].accountKey))
    assert.is_nil(runtime.productionAI:get_record(bots[2].accountKey))
    assert.is_nil(runtime.rankings.board:get_player_snapshot(bots[2].accountKey))
    assert.are.equal(97, runtime.productionAI:snapshot().botCount)
    assert.are.equal(100, runtime.registry.occupiedCapacity)
  end)

  it("满员时同帧新阵亡 AI 不被入场让位当帧销毁，下一安全帧先清阵亡再入场", function()
    local config = { ai_fill_enabled = true, ai_target_population = 100 }
    local bus = start_production(config)
    local runtime = bus.server
    runtime.productionAI.population.fillBatchLimit = 99
    bus:step(0.1)
    local bots = ai_sessions(runtime)
    assert.are.equal(99, #bots)
    for _, item in ipairs(bots) do
      disable_ai_strategy(runtime, item.accountKey)
    end
    local deadKey = bots[1].accountKey
    runtime.productionAI:on_ship_sunk(bots[1].session, runtime.productionAI.frameSeq)
    runtime.rankings.board:set_player_level(bots[2].accountKey, 2, bus.now)

    local bravoPlayer = transport.player("bravo")
    assert.are.equal("capacity_full", runtime:relay_client(bravoPlayer).action)
    assert.is_nil(registry.get_session(runtime.registry, "bravo"))
    assert.is_not_nil(registry.get_session(runtime.registry, deadKey))
    assert.is_not_nil(runtime.productionAI:get_record(deadKey))
    assert.is_false(runtime.productionAI.population.bots[deadKey].alive)
    assert.is_not_nil(registry.get_session(runtime.registry, bots[2].accountKey))
    assert.are.equal(99, runtime.productionAI:snapshot().botCount)
    assert.are.equal(100, runtime.registry.occupiedCapacity)

    bus:step(0.01)
    assert.are.equal("spawned", runtime:relay_client(bravoPlayer).action)
    assert.is_not_nil(registry.get_session(runtime.registry, "bravo"))
    assert.is_nil(registry.get_session(runtime.registry, deadKey))
    assert.is_not_nil(registry.get_session(runtime.registry, bots[2].accountKey))
    assert.are.equal(98, runtime.productionAI:snapshot().botCount)
    assert.are.equal(100, runtime.registry.occupiedCapacity)
  end)

  it("超额满 10 秒按本局赏格榜强删榜首 AI，并立即转移榜首与头顶标记", function()
    local config = { ai_fill_enabled = true, ai_target_population = 3 }
    local bus = start_production(config)
    local runtime = bus.server
    bus:step(0.1)
    local alpha = registry.get_session(runtime.registry, "alpha")
    local bots = ai_sessions(runtime)
    assert.are.equal(2, #bots)
    for _, item in ipairs(bots) do
      disable_ai_strategy(runtime, item.accountKey)
    end
    local topKey = bots[2].accountKey
    runtime.rankings.board:set_player_level(topKey, 32, bus.now)
    runtime.rankings.board:set_player_level(alpha.accountKey, 2, bus.now)
    runtime:refresh_production_ai_rankings()
    assert.are.equal(topKey, runtime.rankings.board:get_top_bounty()[1].accountKey)
    local topSession = registry.get_session(runtime.registry, topKey)
    local topOverhead = runtime.areaState.objects[topSession.voyageId].overhead
    assert.are.same({ "bounty" }, topOverhead.leaderBoards)

    config.ai_target_population = 1
    bus:step(2)
    local stalled = runtime.productionAI:snapshot()
    assert.are.equal(2, stalled.excessBaseline)
    assert.is_not_nil(stalled.excessStallSince)
    local stalledSince = stalled.excessStallSince
    bus:step(10)
    assert.is_nil(registry.get_session(runtime.registry, topKey))
    assert.is_nil(runtime.productionAI:get_record(topKey))
    assert.are.equal(1, runtime.productionAI:snapshot().botCount)
    assert.are.equal(1, runtime.productionAI:snapshot().excessBaseline)
    assert.are.equal(stalledSince, runtime.productionAI:snapshot().excessStallSince)
    assert.are.equal(alpha.accountKey, runtime.rankings.board:get_leaders().bounty.accountKey)
    local alphaAfter = registry.get_session(runtime.registry, "alpha")
    local alphaOverhead = runtime.areaState.objects[alphaAfter.voyageId].overhead
    assert.are.same({ "bounty" }, alphaOverhead.leaderBoards)
  end)

  it("补房 AI 不触发历史榜、活动埋点或主档写入，埋点计入独立跳过计数", function()
    local config = { ai_fill_enabled = false, ai_target_population = 2 }
    local telemetry = telemetry_bridge.new({})
    local historyKeys, socialKeys = {}, {}
    local bus = start_production(config, nil, {})
    bus.server.hooks.history = {
      enter = function(_, session)
        if session then historyKeys[#historyKeys + 1] = session.accountKey end
      end,
      prepare_leave = function() end,
      step = function() end,
      request = function() end,
    }
    bus.server.hooks.social = {
      enter = function(_, _, session)
        if session then socialKeys[#socialKeys + 1] = session.accountKey end
      end,
      leave = function(_, accountKey) socialKeys[#socialKeys + 1] = accountKey end,
      prepare_leave = function() end,
      step = function() end,
      stop = function() end,
    }
    telemetry_bridge.install_runtime_hooks(telemetry, bus.server.hooks)
    local before = telemetry:get_queue_stats()
    assert.are.equal(0, #ai_sessions(bus.server))
    config.ai_fill_enabled = true
    bus.server.productionAI.population.nextPatrolAt = bus.now + 0.001
    bus:step(0.01)
    local bots = ai_sessions(bus.server)
    assert.is_true(#bots >= 1)
    local after = telemetry:get_queue_stats()
    assert.are.equal(before.queuedPlayerEvents, after.queuedPlayerEvents)
    assert.is_true(after.skippedProductionAi > before.skippedProductionAi)
    config.ai_target_population = 0
    bus.server.productionAI.population.nextPatrolAt = bus.now + 0.001
    bus:step(0.01)
    assert.are.equal(0, #ai_sessions(bus.server))
    for _, key in ipairs(historyKeys) do
      assert.is_nil(key:find("production_ai_", 1, true))
    end
    for _, key in ipairs(socialKeys) do
      assert.is_nil(tostring(key):find("production_ai_", 1, true))
    end
    telemetry:dispose()
  end)

  it("AI 击杀入账本局经验赏金与连杀，并能在阵亡后按复活流程返回", function()
    local config = { ai_fill_enabled = true, ai_target_population = 3 }
    local bus = start_production(config)
    local runtime = bus.server
    bus:step(1)
    local bots = ai_sessions(runtime)
    assert.are.equal(2, #bots)
    for _, item in ipairs(bots) do
      disable_ai_strategy(runtime, item.accountKey)
    end
    local attackerKey, victimKey = bots[1].accountKey, bots[2].accountKey
    runtime:update_ship_pose(attackerKey, { x = 0, y = 0.5, z = 50 }, 180)
    runtime:update_ship_pose(victimKey, { x = 0, y = 0.5, z = 25 }, 0)
    for _, key in ipairs({ attackerKey, victimKey }) do
      runtime:update_combat_state(registry.get_session(runtime.registry, key), {
        hp = 40,
        cooldowns = {},
      })
    end
    bus:step(0)
    fire(runtime, registry.get_session(runtime.registry, attackerKey), "ai-kill", { x = 0, z = -1 })
    local oldVoyage = registry.get_session(runtime.registry, victimKey).voyageId
    local victimName = bots[2].session.displayName
    bus:step(1.25)
    local victim = registry.get_session(runtime.registry, victimKey)
    local death = assert(victim and victim.combat.death)
    assert.are.equal(1, runtime.rankings.board:get_player_snapshot(attackerKey).kills)
    assert.are.equal(1, runtime.rankings.board:get_player_snapshot(attackerKey).streak)
    assert.are.equal(60, runtime.rankings.board:get_player_snapshot(attackerKey).earnedBounty)
    local record = runtime.productionAI:get_record(attackerKey)
    assert.are.equal(60, record.memory.profile.wallet.beriBalance)
    assert.are.equal(60, record.memory.profile.statistics.entry.bountyEarned)
    assert.are.equal(200, record.memory.profile.growth.xpQuarters)
    local attackerSession = registry.get_session(runtime.registry, attackerKey)
    assert.are.equal(1, attackerSession.combat.streak)
    assert.are.equal(60, attackerSession.combat.bountyEarned)
    assert.are.equal("confirmed", attackerSession.combat.killReward.status)

    bus:step(death.reviveAt - bus.now + 0.01)
    local revived = registry.get_session(runtime.registry, victimKey)
    assert.is_nil(revived.combat.death)
    assert.are_not.equal(oldVoyage, revived.voyageId)
    assert.are.equal(victimName, revived.displayName)
    assert.are.equal(victimName, runtime.rankings.board:get_player_snapshot(victimKey).displayName)
    assert.are.same({ 10 }, revived.combat.growth.skills)
    assert.is_true(revived.combat.shieldUntil > bus.now)
    assert.is_true(runtime.rankings.board:get_player_snapshot(victimKey).alive)
    assert.is_true(profile_schema.validate_profile(
      runtime.productionAI:get_record(victimKey).memory.profile
    ))
  end)

  it("AI 在复活边界因超额退场时重置 10 秒停滞计时", function()
    local config = { ai_fill_enabled = true, ai_target_population = 3 }
    local bus = start_production(config)
    local runtime = bus.server
    bus:step(1)
    local bots = ai_sessions(runtime)
    assert.are.equal(2, #bots)
    for _, item in ipairs(bots) do
      disable_ai_strategy(runtime, item.accountKey)
    end
    local victimKey = bots[2].accountKey
    local alpha = registry.get_session(runtime.registry, "alpha")
    local victim = registry.get_session(runtime.registry, victimKey)
    runtime:update_ship_pose("alpha", { x = 0, y = 0.5, z = 0 }, 0)
    runtime:update_ship_pose(victimKey, { x = 0, y = 0.5, z = 25 }, 180)
    runtime:update_combat_state(alpha, { hp = 500, cooldowns = {} })
    runtime:update_combat_state(victim, { hp = 40, cooldowns = {} })

    config.ai_target_population = 1
    bus:step(0)
    local stalled = runtime.productionAI:snapshot()
    assert.are.equal(2, stalled.excessBaseline)
    assert.is_not_nil(stalled.excessStallSince)
    fire(runtime, alpha, "ai-revive-stall-kill", { x = 0, z = 1 })
    bus:step(1.25)
    victim = assert(registry.get_session(runtime.registry, victimKey))
    local death = assert(victim and victim.combat.death)
    local record = assert(runtime.productionAI:get_record(victimKey))
    assert.is_true(runtime.productionAI:_step_dead(record, victim, death.reviveAt))
    assert.is_nil(registry.get_session(runtime.registry, victimKey))
    assert.are.equal(1, runtime.productionAI:snapshot().botCount)
    assert.are.equal(1, runtime.productionAI:snapshot().excessBaseline)
    assert.are.equal(death.reviveAt, runtime.productionAI:snapshot().excessStallSince)
  end)

  it("补房 AI 阵亡后击沉目标，经验挂起到复活惩罚后入账且赏金保留", function()
    local config = { ai_fill_enabled = true, ai_target_population = 4 }
    local bus = start_production(config)
    local runtime = bus.server
    bus:step(0.1)
    local bots = ai_sessions(runtime)
    assert.are.equal(3, #bots)
    for _, item in ipairs(bots) do
      disable_ai_strategy(runtime, item.accountKey)
    end
    local deadShooterKey = bots[1].accountKey
    local victimKey = bots[2].accountKey
    local executorKey = bots[3].accountKey
    runtime:update_ship_pose(executorKey, { x = 0, y = 0.5, z = 75 }, 180)
    runtime:update_ship_pose(deadShooterKey, { x = 0, y = 0.5, z = 50 }, 180)
    runtime:update_ship_pose(victimKey, { x = 0, y = 0.5, z = 25 }, 0)
    runtime:update_combat_state(registry.get_session(runtime.registry, deadShooterKey), {
      hp = 40,
      cooldowns = {},
    })
    runtime:update_combat_state(registry.get_session(runtime.registry, victimKey), {
      hp = 40,
      cooldowns = {},
    })
    runtime:update_combat_state(registry.get_session(runtime.registry, executorKey), {
      hp = 500,
      cooldowns = {},
    })
    bus:step(0)
    fire(runtime, registry.get_session(runtime.registry, executorKey), "posthumous-c-to-a", {
      x = 0,
      z = -1,
    })
    bus:step(0.1)
    fire(runtime, registry.get_session(runtime.registry, deadShooterKey), "posthumous-a-to-b", {
      x = 0,
      z = -1,
    })
    bus:step(1.16)
    local killerSession = assert(registry.get_session(runtime.registry, deadShooterKey))
    local death = assert(killerSession.combat and killerSession.combat.death)
    assert.is_nil(registry.get_session(runtime.registry, victimKey).combat.death)
    bus:step(0.1)

    local killerRecord = runtime.productionAI:get_record(deadShooterKey)
    assert.is_true(runtime.rankings.board:get_player_snapshot(deadShooterKey).alive == false)
    assert.are.equal(1, runtime.rankings.board:get_player_snapshot(deadShooterKey).kills)
    assert.are.equal(60, killerRecord.memory.profile.wallet.beriBalance)
    assert.are.equal(0, killerRecord.memory.profile.growth.xpQuarters)
    assert.are.equal(200, killerRecord.memory.pendingPosthumous.xpQuarters)
    local killerAfterShot = assert(registry.get_session(runtime.registry, deadShooterKey))
    assert.are.equal(0, killerAfterShot.combat.killReward.xpQuarters)
    assert.are.equal("confirmed", killerAfterShot.combat.killReward.status)
    assert.is_not_nil(assert(registry.get_session(runtime.registry, victimKey)).combat.death)

    bus:step(death.reviveAt - bus.now + 0.01)
    local revived = assert(registry.get_session(runtime.registry, deadShooterKey))
    assert.is_nil(revived.combat.death)
    assert.are.equal(1, revived.combat.growth.level)
    assert.are.equal(50, revived.combat.growth.experience)
    assert.are.equal(0, killerRecord.memory.pendingPosthumous.xpQuarters)
    assert.are.equal(60, killerRecord.memory.profile.wallet.beriBalance)
    assert.are.equal(60, killerRecord.memory.profile.statistics.entry.bountyEarned)
    assert.are.equal(60, revived.combat.bountyEarned)
  end)

  it("同帧内先增连杀再阵亡的 AI 按最新赏格冻结，真人只入账一次", function()
    local config = { ai_fill_enabled = true, ai_target_population = 4 }
    local bus = kill_runtime(nil, nil, nil, {
      scene = seaMap.get_scene(),
      configureHooks = function(_, hooks)
        hooks.getConfigValue = function(key, fallback)
          if config[key] ~= nil then
            return config[key]
          end
          return fallback
        end
      end,
    })
    bus:drain()
    local runtime = bus.server
    local bots = ai_sessions(runtime)
    assert.are.equal(3, #bots)
    for _, item in ipairs(bots) do
      disable_ai_strategy(runtime, item.accountKey)
    end
    local attackerKey = bots[1].accountKey
    local firstVictimKey = bots[2].accountKey
    local secondVictimKey = bots[3].accountKey
    runtime:update_ship_pose("bravo", { x = -100, y = 0.5, z = -100 }, 0)
    runtime:update_ship_pose("alpha", { x = 0, y = 0.5, z = 75 }, 180)
    runtime:update_ship_pose(attackerKey, { x = 0, y = 0.5, z = 50 }, 180)
    runtime:update_ship_pose(firstVictimKey, { x = 0, y = 0.5, z = 25 }, 0)
    runtime:update_ship_pose(secondVictimKey, { x = 30, y = 0.5, z = 100 }, 0)
    for _, key in ipairs({ "alpha", attackerKey, firstVictimKey, secondVictimKey }) do
      runtime:update_combat_state(registry.get_session(runtime.registry, key), {
        hp = key == firstVictimKey and 40 or 500,
        cooldowns = {},
      })
    end
    bus:step(0)
    fire(runtime, registry.get_session(runtime.registry, attackerKey), "freeze-a-kills-b", {
      x = 0,
      z = -1,
    })
    bus:step(1.25)
    assert.are.equal(1, runtime.rankings.board:get_player_snapshot(attackerKey).kills)
    assert.are.equal(1, runtime.rankings.board:get_player_snapshot(attackerKey).streak)

    runtime:update_ship_pose(attackerKey, { x = 0, y = 0.5, z = 50 }, 180)
    runtime:update_ship_pose(secondVictimKey, { x = 0, y = 0.5, z = 25 }, 0)
    runtime:update_ship_pose("alpha", { x = 0, y = 0.5, z = 75 }, 180)
    runtime:update_combat_state(registry.get_session(runtime.registry, attackerKey), {
      hp = 40,
      cooldowns = {},
    })
    runtime:update_combat_state(registry.get_session(runtime.registry, secondVictimKey), {
      hp = 40,
      cooldowns = {},
    })
    runtime:update_combat_state(registry.get_session(runtime.registry, "alpha"), {
      hp = 500,
      cooldowns = {},
    })
    bus:step(0)
    fire(runtime, registry.get_session(runtime.registry, attackerKey), "freeze-a-kills-d", {
      x = 0,
      z = -1,
    })
    fire(runtime, registry.get_session(runtime.registry, "alpha"), "freeze-alpha-kills-a", {
      x = 0,
      z = -1,
    })
    bus:step(1.25)
    bus:drain()
    local attackerAfter = assert(registry.get_session(runtime.registry, attackerKey))
    local death = assert(attackerAfter.combat and attackerAfter.combat.death)
    assert.is_not_nil(assert(registry.get_session(runtime.registry, secondVictimKey)).combat.death)
    local attackerRow = runtime.rankings.board:get_player_snapshot(attackerKey)
    assert.are.equal(2, attackerRow.kills)
    assert.are.equal(2, attackerRow.maxStreak)
    local credited
    for _, item in ipairs(bus:profile("alpha").reconciliation.incomingKills) do
      if item.deathId == death.id then
        credited = item
        break
      end
    end
    credited = assert(credited)
    assert.are.equal("credited", credited.status)
    assert.are.equal(105, credited.frozenBounty)
    assert.are.equal(105, credited.beri)
    assert.are.equal(305, bus:profile("alpha").wallet.beriBalance)
    assert.are.equal(105, bus:profile("alpha").statistics.entry.bountyEarned)
    assert.are.equal(105, runtime.rankings.board:get_player_snapshot("alpha").earnedBounty)
  end)

  it("玩家击沉补房 AI 走主档结算，不产生 AI 存档任务", function()
    local config = { ai_fill_enabled = true, ai_target_population = 2 }
    local bus = kill_runtime(nil, nil, nil, {
      configureHooks = function(_, hooks)
        hooks.getConfigValue = function(key, fallback)
          if config[key] ~= nil then
            return config[key]
          end
          return fallback
        end
      end,
    })
    bus:drain()
    local bots = ai_sessions(bus.server)
    assert.are.equal(1, #bots)
    local aiKey = bots[1].accountKey
    disable_ai_strategy(bus.server, aiKey)
    local cleanups = {}
    local scheduledLeaves = {}
    local saveOnCleanup = bus.saveOnCleanup
    local originalSchedule = bus.bridge.schedule_leave_save
    bus.bridge.schedule_leave_save = function(self, cleanup, ...)
      scheduledLeaves[#scheduledLeaves + 1] = cleanup
      return originalSchedule(self, cleanup, ...)
    end
    bus.server.hooks.onSessionCleanup = function(runtimeInstance, cleanup, player)
      cleanups[#cleanups + 1] = {
        accountKey = cleanup and cleanup.accountKey,
        actorKind = cleanup and cleanup.actorKind,
      }
      return saveOnCleanup(runtimeInstance, cleanup, player)
    end
    local alpha = bus:session()
    local target = registry.get_session(bus.server.registry, aiKey)
    local aiEntryId = target.entryId
    bus.server:update_ship_pose("alpha", { x = 0, y = 0.5, z = 0 }, 0)
    bus.server:update_ship_pose(aiKey, { x = 0, y = 0.5, z = 25 }, 180)
    bus.server:update_combat_state(alpha, { hp = 500, cooldowns = {} })
    bus.server:update_combat_state(target, { hp = 40, cooldowns = {} })
    bus:step(0)
    local sender = {
      accountKey = alpha.accountKey,
      playerId = alpha.playerId,
      displayName = alpha.displayName,
      actorKind = alpha.actorKind,
      connectionId = alpha.connectionId,
    }
    local msg = assert(combat.build_weapon_intent(alpha.entryId, alpha.voyageId, "alpha-kill-ai", {
      weapon = "cannon",
      aimMode = "tap",
      direction = { x = 0, z = 1 },
      rangeFraction = 1,
    }, alpha.connectionEpoch))
    assert.is_true(bus.server:submit_weapon_intent(sender, msg).message.accepted)
    bus:step(1.25)
    bus:drain()
    assert.is_not_nil(registry.get_session(bus.server.registry, aiKey).combat.death)
    local incoming = bus:profile().reconciliation.incomingKills
    assert.are.equal("credited", incoming[#incoming].status)
    assert.are.equal(260, bus:profile().wallet.beriBalance)
    assert.is_nil(bus.bridge.store:get_active_lease(aiKey))
    config.ai_target_population = 0
    bus:step(0.01)
    bus:drain()
    assert.is_nil(registry.get_session(bus.server.registry, aiKey))
    assert.is_nil(bus.server.registry.closedEntryIds[aiEntryId])
    for _, record in pairs(bus.server.rankings.board._processedDeaths) do
      assert.are_not.equal(aiKey, record.victimAccountKey)
      assert.are_not.equal(aiKey, record.killerAccountKey)
    end
    assert.are.equal(1, #cleanups)
    assert.are.equal(aiKey, cleanups[1].accountKey)
    assert.are.equal(AI_KIND, cleanups[1].actorKind)
    assert.are.equal(0, #scheduledLeaves)
  end)

  it("补房 AI 击沉真人时真人的阵亡仍持久化，AI 只记内存收益且可复活真人", function()
    local config = { ai_fill_enabled = true, ai_target_population = 2 }
    local bus = kill_runtime(nil, nil, nil, {
      configureHooks = function(_, hooks)
        hooks.getConfigValue = function(key, fallback)
          if config[key] ~= nil then
            return config[key]
          end
          return fallback
        end
      end,
    })
    bus:drain()
    local bot = ai_sessions(bus.server)[1]
    assert.is_not_nil(bot)
    disable_ai_strategy(bus.server, bot.accountKey)
    local alpha = bus:session("alpha")
    local aiSession = registry.get_session(bus.server.registry, bot.accountKey)
    bus.server:update_ship_pose("alpha", { x = 0, y = 0.5, z = 25 }, 0)
    bus.server:update_ship_pose(bot.accountKey, { x = 0, y = 0.5, z = 50 }, 180)
    bus.server:update_combat_state(alpha, { hp = 40, cooldowns = {} })
    bus.server:update_combat_state(aiSession, { hp = 500, cooldowns = {} })
    bus:step(0)
    local oldVoyage = alpha.voyageId
    fire(bus.server, registry.get_session(bus.server.registry, bot.accountKey), "ai-kill-alpha", {
      x = 0,
      z = -1,
    })
    bus:step(1.25)
    bus:drain()
    local death = assert(bus:session("alpha").combat.death)
    assert.is_not_nil(bus:profile("alpha").pendingDeath)
    assert.are.equal(death.id, bus:profile("alpha").pendingDeath.deathId)
    local record = bus.server.productionAI:get_record(bot.accountKey)
    assert.are.equal(60, record.memory.profile.wallet.beriBalance)
    assert.are.equal(200, record.memory.profile.growth.xpQuarters)
    assert.are.equal(0, #bus:profile("alpha").reconciliation.incomingKills)
    assert.is_nil(bus.bridge.store:get_active_lease(bot.accountKey))

    bus:step(death.reviveAt - bus.now + 0.01)
    bus:drain()
    bus:drain()
    local revived = assert(bus:session("alpha"))
    assert.is_nil(revived.combat.death)
    assert.are_not.equal(oldVoyage, revived.voyageId)
    assert.is_nil(bus:profile("alpha").pendingDeath)
  end)
end)
