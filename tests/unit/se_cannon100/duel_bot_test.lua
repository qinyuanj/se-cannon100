local route_config = require("common.domain.route_config")
local scene = require("common.domain.scene_config").get_scene()
local duel_bot = require("server.rules.duel_bot")

local function pose(x, z, headingDeg, moving)
  return {
    position = { x = x, y = 0, z = z },
    headingDeg = headingDeg or 0,
    isMoving = moving == true,
  }
end

local mark = route_config.get_approach()[6]
local playerPose = pose(mark.x, mark.z, 0, false)
local secondBerth = scene.harbor.berths[2]
local botPose = pose(secondBerth.x, secondBerth.z, 0, false)

describe("server.rules.duel_bot", function()
  it("实船在折点附近停止收敛仍能转向，最后一段只按南向余量停车", function()
    local state = duel_bot.new({ botId = "duel_1" })
    assert.is_true(duel_bot.begin_sail(state, {
      playerPose = playerPose, botPose = botPose, harbor = scene.harbor,
    }).ok)
    local turn = duel_bot.step(state, pose(174.5007, 0, 270, true), 10)
    assert.are.equal(2, turn.waypointIndex)
    assert.is_true(turn.dirZ > 0.99)
    state.legIndex = #state.waypoints
    local finish = state.waypoints[state.legIndex]
    local stop = duel_bot.step(state, pose(finish.x + 0.004, finish.z + 0.004, 180, true), 25)
    assert.are.equal("stop", stop.action)
  end)

  it("玩家须停船在 approach[6] 四米内并朝北", function()
    local missing = duel_bot.validate_player(nil)
    assert.is_false(missing.ok)
    assert.are.equal("player_pose_missing", missing.reason)

    local far = duel_bot.validate_player(pose(mark.x + 5, mark.z, 0, false))
    assert.is_false(far.ok)
    assert.are.equal("player_not_at_mark", far.reason)

    local moving = duel_bot.validate_player(pose(mark.x, mark.z, 0, true))
    assert.is_false(moving.ok)
    assert.are.equal("player_moving", moving.reason)

    local wrongHeading = duel_bot.validate_player(pose(mark.x, mark.z, 180, false))
    assert.is_false(wrongHeading.ok)
    assert.are.equal("player_not_north", wrongHeading.reason)

    local ok = duel_bot.validate_player(playerPose)
    assert.is_true(ok.ok)
    assert.is_nil(ok.reason)
    assert.is_near(0, ok.markDistance, 1e-9)
    assert.is_near(1, ok.northCos, 1e-9)
  end)

  it("机器人须位于第二泊位，成功时 reason 为 nil", function()
    local missing = duel_bot.validate_bot_start(nil, scene.harbor)
    assert.is_false(missing.ok)
    assert.are.equal("bot_pose_missing", missing.reason)

    local berth1 = scene.harbor.berths[1]
    local wrongBerth = duel_bot.validate_bot_start(pose(berth1.x, berth1.z, 0, false), scene.harbor)
    assert.is_false(wrongBerth.ok)
    assert.are.equal("bot_not_at_second_berth", wrongBerth.reason)
    assert.is_near(12, wrongBerth.berthDistance, 1e-9)

    local ok = duel_bot.validate_bot_start(botPose, scene.harbor)
    assert.is_true(ok.ok)
    assert.is_nil(ok.reason)
    assert.is_near(0, ok.berthDistance, 1e-9)
  end)

  it("航路沿 approach 前五点穿西北门，绕到玩家正前方 30.65 米并留足净空", function()
    local waypoints, reason = duel_bot.build_waypoints(playerPose, scene.harbor)
    assert.is_nil(reason)
    assert.are.equal(9, #waypoints)

    local approach = route_config.get_approach()
    for index = 1, 5 do
      assert.is_near(approach[index].x, waypoints[index].x, 1e-9)
      assert.is_near(approach[index].z, waypoints[index].z, 1e-9)
    end
    assert.are.equal("gate", waypoints[4].kind)
    assert.are.equal(178, waypoints[6].x)
    assert.are.equal(mark.z + 1, waypoints[6].z)
    assert.are.equal("north_run", waypoints[7].kind)
    assert.are.equal(mark.z + 38.5, waypoints[7].z)
    assert.are.equal("align", waypoints[8].kind)

    local final = waypoints[9]
    assert.is_true(final.final)
    assert.are.equal("final", final.kind)
    assert.are.equal(180, final.headingDeg)
    assert.is_near(mark.x, final.x, 1e-9)
    assert.is_near(mark.z + duel_bot.DISTANCE_METERS, final.z, 1e-9)

    local clearance = duel_bot.min_player_clearance(waypoints, playerPose.position)
    assert.is_true(clearance >= 6)

    local missingHarbor, missingReason = duel_bot.build_waypoints(playerPose, nil)
    assert.is_nil(missingHarbor)
    assert.are.equal("northwest_gate_missing", missingReason)

    local blocked, blockedReason = duel_bot.build_waypoints(pose(178, 39, 0, false), scene.harbor)
    assert.is_nil(blocked)
    assert.are.equal("player_path_blocked", blockedReason)
  end)

  it("begin_sail 校验玩家和起点后进入 sailing，已航行时幂等", function()
    local state = duel_bot.new({ botId = "duel_1" })
    local wrongPlayer = duel_bot.begin_sail(state, {
      playerPose = pose(mark.x + 8, mark.z, 0, false),
      botPose = botPose,
      harbor = scene.harbor,
      nowSeconds = 1,
    })
    assert.is_false(wrongPlayer.ok)
    assert.are.equal("player_not_at_mark", wrongPlayer.reason)
    assert.are.equal("idle", state.phase)

    local wrongBot = duel_bot.begin_sail(state, {
      playerPose = playerPose,
      botPose = pose(scene.harbor.berths[1].x, scene.harbor.berths[1].z, 0, false),
      harbor = scene.harbor,
      nowSeconds = 2,
    })
    assert.is_false(wrongBot.ok)
    assert.are.equal("bot_not_at_second_berth", wrongBot.reason)
    assert.are.equal("idle", state.phase)

    local started = duel_bot.begin_sail(state, {
      playerPose = playerPose,
      botPose = botPose,
      harbor = scene.harbor,
      nowSeconds = 3,
    })
    assert.is_true(started.ok)
    assert.are.equal("sailing", state.phase)
    assert.are.equal(1, state.legIndex)
    assert.are.equal(9, started.waypointCount)
    assert.is_true(started.playerClearance >= 6)
    assert.is_near(mark.x, state.anchor.position.x, 1e-9)
    assert.is_near(mark.z, state.anchor.position.z, 1e-9)
    assert.are.equal(0, state.anchor.headingDeg)

    local again = duel_bot.begin_sail(state, {
      playerPose = playerPose,
      botPose = botPose,
      harbor = scene.harbor,
      nowSeconds = 4,
    })
    assert.is_true(again.ok)
    assert.is_true(again.deduplicated)
  end)

  it("按最大单步位移限速，经过折点不越点，末段强制向南并停船到位", function()
    local state = duel_bot.new({ botId = "duel_1" })
    assert.are.equal("wait", duel_bot.step(state, botPose, 0).action)
    assert.is_true(duel_bot.begin_sail(state, {
      playerPose = playerPose,
      botPose = botPose,
      harbor = scene.harbor,
      nowSeconds = 10,
    }).ok)
    assert.are.equal("wait", duel_bot.step(state, nil, 11).action)

    local first = duel_bot.step(state, botPose, 12)
    assert.are.equal("turn", first.action)
    assert.are.equal(1, first.waypointIndex)
    assert.is_near(-1, first.dirX, 1e-9)
    assert.is_near(0, first.dirZ, 1e-9)
    assert.are.equal(1, first.throttle)

    local firstPoint = route_config.get_approach()[1]
    local near = duel_bot.step(state, pose(firstPoint.x + 1, firstPoint.z, 180, true), 13)
    assert.are.equal("turn", near.action)
    assert.is_near(0.4, near.throttle, 1e-9)
    local maxStepDistance = 10 * 0.25 * near.throttle
    assert.is_near(1, maxStepDistance, 1e-9)

    local arrivedFirst = duel_bot.step(state, pose(firstPoint.x, firstPoint.z, 180, true), 14)
    assert.is_nil(arrivedFirst.reason)
    assert.are.equal(2, state.legIndex)
    assert.are.equal("turn", arrivedFirst.action)
    assert.are.equal(2, arrivedFirst.waypointIndex)

    state.legIndex = #state.waypoints
    local final = state.waypoints[#state.waypoints]
    local beforeFinal = duel_bot.step(state, pose(mark.x + 0.01, final.z + 1, 170, true), 15)
    assert.are.equal("turn", beforeFinal.action)
    assert.are.equal(0, beforeFinal.dirX)
    assert.are.equal(-1, beforeFinal.dirZ)
    assert.is_near(0.4, beforeFinal.throttle, 1e-4)

    local stop = duel_bot.step(state, pose(mark.x + 0.002, final.z + 0.002, 180, true), 16)
    assert.are.equal("stop", stop.action)
    assert.are.equal("arrived", state.phase)
    assert.are.equal(16, state.completedAtSeconds)
    assert.are.equal("wait", duel_bot.step(state, pose(mark.x, final.z, 180, false), 17).action)
  end)

  it("measure 仅在停止、正南、横向与距离误差均在容差内且玩家就位时 duelReady", function()
    local state = duel_bot.new({ botId = "duel_1" })
    assert.is_true(duel_bot.begin_sail(state, {
      playerPose = playerPose,
      botPose = botPose,
      harbor = scene.harbor,
      nowSeconds = 20,
    }).ok)
    local finalZ = mark.z + duel_bot.DISTANCE_METERS
    local ready = duel_bot.measure(state, pose(mark.x, finalZ, 180, false), playerPose)
    assert.is_false(ready.duelReady)
    assert.is_near(30.65, ready.gapMeters, 1e-9)
    assert.is_near(0, ready.lateralMeters, 1e-9)

    state.phase = "arrived"
    ready = duel_bot.measure(state, pose(mark.x, finalZ, 180, false), playerPose)
    assert.is_true(ready.duelReady)
    assert.is_true(ready.playerCheck.ok)
    assert.is_near(30.65, ready.gapMeters, 1e-9)
    assert.is_near(0, ready.lateralMeters, 1e-9)
    assert.is_near(0, ready.headingErrorDeg, 1e-9)
    assert.is_near(30.65, ready.anchorGapMeters, 1e-9)
    assert.is_near(0, ready.anchorLateralMeters, 1e-9)

    assert.is_true(duel_bot.measure(state, pose(mark.x + 0.04, finalZ + 0.04, 180.04, false), playerPose).duelReady)
    assert.is_false(duel_bot.measure(state, pose(mark.x, finalZ + 0.06, 180, false), playerPose).duelReady)
    assert.is_false(duel_bot.measure(state, pose(mark.x + 0.06, finalZ, 180, false), playerPose).duelReady)
    assert.is_false(duel_bot.measure(state, pose(mark.x, finalZ, 180.06, false), playerPose).duelReady)
    assert.is_false(duel_bot.measure(state, pose(mark.x, finalZ, 179.9, false), playerPose).duelReady == true)
    assert.is_false(duel_bot.measure(state, pose(mark.x, finalZ, 180, true), playerPose).duelReady)
    assert.is_false(duel_bot.measure(state, pose(mark.x, finalZ, 180, false), pose(mark.x, mark.z + 5, 0, false)).duelReady)

    local withoutPlayer = duel_bot.measure(state, pose(mark.x, finalZ, 180, false), nil)
    assert.is_false(withoutPlayer.duelReady)
    assert.is_near(30.65, withoutPlayer.gapMeters, 1e-9)
    assert.is_near(0, withoutPlayer.headingErrorDeg, 1e-9)
    assert.is_false(withoutPlayer.playerCheck.ok)
  end)

  it("cancel 记录取消阶段、原因与时刻", function()
    local state = duel_bot.new({ botId = "duel_1" })
    duel_bot.cancel(state, "cancelled", 30)
    assert.are.equal("cancelled", state.phase)
    assert.are.equal("cancelled", state.reason)
    assert.are.equal(30, state.completedAtSeconds)
    assert.are.equal("wait", duel_bot.step(state, botPose, 31).action)

    duel_bot.cancel(nil, "ignored", 32)
  end)
end)
