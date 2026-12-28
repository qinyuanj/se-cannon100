local constants = require("common.core.constants")
local protocol = require("common.protocol.protocol")
local ship_control = require("server.rules.ship_control")

local function make_sender(accountKey, actorKind)
  return {
    accountKey = accountKey,
    actorKind = actorKind or constants.ACTOR_KINDS.PLAYER,
  }
end

local function make_input(entryId, voyageId, seq, dirX, dirZ, throttle, isStop, connectionEpoch)
  return protocol.build_control_input({
    entryId = entryId,
    voyageId = voyageId,
    connectionEpoch = connectionEpoch,
    inputSeq = seq,
    dirX = dirX,
    dirZ = dirZ,
    throttle = throttle,
    isStop = isStop == true,
  })
end

describe("server.rules.ship_control 权威操控与碰撞校正规则", function()
  it("拒绝旧输入序号、重复序号、过期入场/出船与伪造身份越权操控 #dedup_input_seq", function()
    local ctrl = ship_control.new()
    ship_control.register_ship(ctrl, {
      accountKey = "u1",
      entryId = "run:entry:1",
      voyageId = "run:voyage:1",
      position = { x = 0, y = 0, z = 0 },
      headingDeg = 0,
    }, 10)

    local senderA = make_sender("u1")
    local ok1 = ship_control.submit_input(ctrl, senderA, make_input("run:entry:1", "run:voyage:1", 2, 1, 0, 1, false), 10.1)
    assert.is_true(ok1.accepted)
    assert.are.equal("moving", ok1.action)
    assert.are.equal(2, ok1.ship.lastInputSeq)

    -- 重复序号与旧序号均被拒绝
    local dupSeq = ship_control.submit_input(ctrl, senderA, make_input("run:entry:1", "run:voyage:1", 2, 0, 1, 1, false), 10.2)
    assert.is_false(dupSeq.accepted)
    assert.are.equal(constants.REJECT_REASON.STALE_INPUT_SEQ, dupSeq.reason)

    local oldSeq = ship_control.submit_input(ctrl, senderA, make_input("run:entry:1", "run:voyage:1", 1, 0, 1, 1, false), 10.2)
    assert.is_false(oldSeq.accepted)
    assert.are.equal(constants.REJECT_REASON.STALE_INPUT_SEQ, oldSeq.reason)

    -- 过期入场与过期出船被拒绝
    local badEntry = ship_control.submit_input(ctrl, senderA, make_input("run:entry:99", "run:voyage:1", 3, 0, 1, 1, false), 10.2)
    assert.is_false(badEntry.accepted)
    assert.are.equal(constants.REJECT_REASON.STALE_ENTRY, badEntry.reason)

    local badVoyage = ship_control.submit_input(ctrl, senderA, make_input("run:entry:1", "run:voyage:99", 3, 0, 1, 1, false), 10.2)
    assert.is_false(badVoyage.accepted)
    assert.are.equal(constants.REJECT_REASON.STALE_VOYAGE, badVoyage.reason)

    -- 其他玩家尝试越权操控 u1 的入场/出船被拒绝
    local intruder = make_sender("u2")
    local hijack = ship_control.submit_input(ctrl, intruder, make_input("run:entry:1", "run:voyage:1", 3, 0, 1, 1, false), 10.2)
    assert.is_false(hijack.accepted)
    assert.are.equal(constants.REJECT_REASON.SHIP_NOT_FOUND, hijack.reason)

    -- 伪造载荷中的 userId 同样被拒绝
    local spoofed = make_input("run:entry:1", "run:voyage:1", 3, 0, 1, 1, false)
    spoofed.userId = "u2"
    local spoofRes = ship_control.submit_input(ctrl, senderA, spoofed, 10.2)
    assert.is_false(spoofRes.accepted)
    assert.are.equal(constants.REJECT_REASON.IDENTITY_MISMATCH, spoofRes.reason)
  end)

  it("异常方向长度归一化与力度限幅到 [0, 1]，基础速度 10 推进且松手/停止立即停船", function()
    local ctrl = ship_control.new()
    ship_control.register_ship(ctrl, {
      accountKey = "u1",
      entryId = "run:entry:1",
      voyageId = "run:voyage:1",
      position = { x = 0, y = 2, z = 0 },
      headingDeg = 0,
    }, 0)

    local sender = make_sender("u1")
    -- 传入超大方向 (300, 400) 与超限力度 5，必须归一化为 (0.6, 0.8) 且力度钳制为 1
    local res = ship_control.submit_input(ctrl, sender, make_input("run:entry:1", "run:voyage:1", 1, 300, 400, 5, false), 0)
    assert.is_true(res.accepted)
    assert.is_true(math.abs(res.ship.moveDirX - 0.6) < 1e-6)
    assert.is_true(math.abs(res.ship.moveDirZ - 0.8) < 1e-6)
    assert.are.equal(1, res.ship.throttle)
    assert.is_true(res.ship.isMoving)

    -- 推进 0.2s，位移应为 10 * 1 * 0.2 = 2 米 -> (1.2, 2, 1.6)
    local step1 = ship_control.step(ctrl, 0.2, 0.2)
    assert.are.equal(1, step1.steppedCount)
    local ship1 = ship_control.get_ship(ctrl, "u1")
    assert.is_true(math.abs(ship1.position.x - 1.2) < 1e-6)
    assert.are.equal(2, ship1.position.y)
    assert.is_true(math.abs(ship1.position.z - 1.6) < 1e-6)

    -- 提交停止指令立即停船，保持原航向且下一步不再位移
    local stopRes = ship_control.submit_input(ctrl, sender, make_input("run:entry:1", "run:voyage:1", 2, 0, 0, 0, true), 0.25)
    assert.is_true(stopRes.accepted)
    assert.are.equal("stopped", stopRes.action)
    assert.is_false(stopRes.ship.isMoving)
    assert.are.equal(0, stopRes.ship.throttle)
    assert.is_true(math.abs(stopRes.ship.headingDeg - ship1.headingDeg) < 1e-6)

    ship_control.step(ctrl, 0.2, 0.45)
    local ship2 = ship_control.get_ship(ctrl, "u1")
    assert.is_true(math.abs(ship2.position.x - 1.2) < 1e-6)
    assert.is_true(math.abs(ship2.position.z - 1.6) < 1e-6)

    -- 负力度按停船处理
    local negRes = ship_control.submit_input(ctrl, sender, make_input("run:entry:1", "run:voyage:1", 3, 1, 0, -2, false), 0.5)
    assert.is_true(negRes.accepted)
    assert.are.equal("stopped", negRes.action)
    assert.is_false(negRes.ship.isMoving)
  end)

  it("超过 0.5 秒无有效输入自动停船且不再漂移", function()
    local ctrl = ship_control.new()
    ship_control.register_ship(ctrl, {
      accountKey = "u1",
      entryId = "run:entry:1",
      voyageId = "run:voyage:1",
      position = { x = 0, y = 0, z = 0 },
      headingDeg = 0,
    }, 1.0)

    local sender = make_sender("u1")
    ship_control.submit_input(ctrl, sender, make_input("run:entry:1", "run:voyage:1", 1, 0, 1, 1, false), 1.0)

    -- t=1.2 (距上次输入 0.2s < 0.5s) 正常推进 2 米
    ship_control.step(ctrl, 0.2, 1.2)
    local mid = ship_control.get_ship(ctrl, "u1")
    assert.is_true(mid.isMoving)
    assert.is_true(math.abs(mid.position.z - 2.0) < 1e-6)

    -- t=1.5 (距上次输入达到 0.5s) 触发超时自动停船，本步不继续前进
    ship_control.step(ctrl, 0.2, 1.5)
    local stopped = ship_control.get_ship(ctrl, "u1")
    assert.is_false(stopped.isMoving)
    assert.are.equal("timeout", stopped.stopReason)
    assert.is_true(math.abs(stopped.position.z - 2.0) < 1e-6)
  end)

  it("直冲、急转、贴岸绕圆岛与矩形岸边时经碰撞校正绝不穿岸", function()
    local island = { id = "island_2", kind = "circle", x = 20, z = 0, radius = 8 }
    local cliff = { id = "north_shore", kind = "aabb", minX = -50, maxX = 50, minZ = 18, maxZ = 25 }
    local ctrl = ship_control.new({
      shipRadius = 2.5,
      shoreObstacles = { island, cliff },
      seaBounds = { minX = -40, maxX = 40, minZ = -40, maxZ = 40 },
    })

    ship_control.register_ship(ctrl, {
      accountKey = "u1",
      entryId = "run:entry:1",
      voyageId = "run:voyage:1",
      position = { x = 8, y = 0, z = 0 },
      headingDeg = 90,
    }, 0)

    local sender = make_sender("u1")
    local minClearance = island.radius + 2.5

    -- 直冲圆形海岛，持续多步推进，验证绝不穿入岛体
    for stepIdx = 1, 10 do
      local t = stepIdx * 0.1
      ship_control.submit_input(ctrl, sender, make_input("run:entry:1", "run:voyage:1", stepIdx, 1, 0, 1, false), t)
      ship_control.step(ctrl, 0.1, t)
      local s = ship_control.get_ship(ctrl, "u1")
      local dist = math.sqrt((s.position.x - island.x) ^ 2 + (s.position.z - island.z) ^ 2)
      assert.is_true(dist >= minClearance - 1e-5, "ship penetrated circular island: " .. tostring(dist))
    end
    assert.is_true(ship_control.get_ship(ctrl, "u1").collidedShore)

    -- 急转斜向贴岸绕岛并冲向北侧矩形岸边，验证既沿切向滑行绕岛又不穿矩形岸边
    for stepIdx = 11, 45 do
      local t = stepIdx * 0.1
      ship_control.submit_input(ctrl, sender, make_input("run:entry:1", "run:voyage:1", stepIdx, 0.7, 0.7, 1, false), t)
      ship_control.step(ctrl, 0.1, t)
      local s = ship_control.get_ship(ctrl, "u1")
      local distIsland = math.sqrt((s.position.x - island.x) ^ 2 + (s.position.z - island.z) ^ 2)
      assert.is_true(distIsland >= minClearance - 1e-5)
      -- 不得穿入北岸矩形 [minZ=18, maxZ=25]
      assert.is_true(s.position.z <= cliff.minZ - 2.5 + 1e-5, "ship penetrated rectangular shore: " .. tostring(s.position.z))
    end

    -- 验证急转后航向已指向东北 (45°)
    local afterTurn = ship_control.get_ship(ctrl, "u1")
    assert.is_true(math.abs(afterTurn.headingDeg - 45) < 1e-4)
  end)

  it("双船同一步基于起始位姿迎面对撞时分离不重叠", function()
    local ctrl = ship_control.new({ shipRadius = 2.5 })
    ship_control.register_ship(ctrl, {
      accountKey = "u1",
      entryId = "run:entry:1",
      voyageId = "run:voyage:1",
      position = { x = -3.0, y = 0, z = 0 },
      headingDeg = 90,
    }, 0)
    ship_control.register_ship(ctrl, {
      accountKey = "u2",
      entryId = "run:entry:2",
      voyageId = "run:voyage:2",
      position = { x = 3.0, y = 0, z = 0 },
      headingDeg = 270,
    }, 0)

    ship_control.submit_input(ctrl, make_sender("u1"), make_input("run:entry:1", "run:voyage:1", 1, 1, 0, 1, false), 0.1)
    ship_control.submit_input(ctrl, make_sender("u2"), make_input("run:entry:2", "run:voyage:2", 1, -1, 0, 1, false), 0.1)

    local res = ship_control.step(ctrl, 0.2, 0.2)
    assert.are.equal(2, res.steppedCount)
    local s1 = ship_control.get_ship(ctrl, "u1")
    local s2 = ship_control.get_ship(ctrl, "u2")
    local dist = math.sqrt((s2.position.x - s1.position.x) ^ 2 + (s2.position.z - s1.position.z) ^ 2)

    assert.is_true(s1.collidedShip)
    assert.is_true(s2.collidedShip)
    assert.is_true(dist >= 5.0 - 1e-5, "ships overlapped: " .. tostring(dist))
    -- 同一步对称迎撞应保持对称位姿
    assert.is_true(math.abs(s1.position.x + s2.position.x) < 1e-5)
  end)

  it("短时失联停船保留原船且接回可继续操控；正式重进后重放旧操控不影响新船位与航向", function()
    local ctrl = ship_control.new()
    ship_control.register_ship(ctrl, {
      accountKey = "u1",
      entryId = "run:entry:1",
      voyageId = "run:voyage:1",
      position = { x = 0, y = 0, z = 0 },
      headingDeg = 0,
    }, 0)

    local sender = make_sender("u1")
    ship_control.submit_input(ctrl, sender, make_input("run:entry:1", "run:voyage:1", 1, 1, 0, 1, false), 0.1)
    ship_control.step(ctrl, 0.1, 0.2)

    -- 短时失联停船但保留原船
    local stopDisc = ship_control.stop_ship(ctrl, "u1", "disconnected")
    assert.are.equal("stopped", stopDisc.action)
    assert.is_false(stopDisc.ship.isMoving)
    assert.are.equal("disconnected", stopDisc.ship.stopReason)
    local posAtDisconnect = stopDisc.ship.position.x

    ship_control.step(ctrl, 0.1, 0.3)
    assert.is_true(math.abs(ship_control.get_ship(ctrl, "u1").position.x - posAtDisconnect) < 1e-6)

    -- 接回同一入场后继续以递增序号操控
    local resume = ship_control.submit_input(ctrl, sender, make_input("run:entry:1", "run:voyage:1", 2, 0, 1, 1, false), 0.4)
    assert.is_true(resume.accepted)
    assert.are.equal("moving", resume.action)

    -- 正式离场并重新入场，分配新 entryId 与 voyageId
    local unreg = ship_control.unregister_ship(ctrl, "u1")
    assert.are.equal("unregistered", unreg.action)

    ship_control.register_ship(ctrl, {
      accountKey = "u1",
      entryId = "run:entry:2",
      voyageId = "run:voyage:2",
      position = { x = 50, y = 0, z = -20 },
      headingDeg = 180,
    }, 5.0)

    -- 重放旧入场、旧出船操控（即使 inputSeq 更大）必须被彻底拒绝
    local replayOldEntry = ship_control.submit_input(
      ctrl, sender, make_input("run:entry:1", "run:voyage:1", 99, 1, 0, 1, false), 5.1
    )
    assert.is_false(replayOldEntry.accepted)
    assert.are.equal(constants.REJECT_REASON.STALE_ENTRY, replayOldEntry.reason)

    local replayOldVoyage = ship_control.submit_input(
      ctrl, sender, make_input("run:entry:2", "run:voyage:1", 100, 1, 0, 1, false), 5.1
    )
    assert.is_false(replayOldVoyage.accepted)
    assert.are.equal(constants.REJECT_REASON.STALE_VOYAGE, replayOldVoyage.reason)

    -- 推进模拟步后新船船位与航向完全不受任何影响
    ship_control.step(ctrl, 0.2, 5.2)
    local currentShip = ship_control.get_ship(ctrl, "u1")
    assert.are.equal(50, currentShip.position.x)
    assert.are.equal(-20, currentShip.position.z)
    assert.are.equal(180, currentShip.headingDeg)
    assert.are.equal(0, currentShip.lastInputSeq)
  end)

  it("新客户端接管失联同船后以新代次 seq=1 操船，旧代次与同代次回放均不改变当前船 #reject_stale_connection", function()
    local ctrl = ship_control.new()
    ship_control.register_ship(ctrl, {
      accountKey = "u1",
      entryId = "run:entry:1",
      voyageId = "run:voyage:1",
      position = { x = 0, y = 0, z = 0 },
      headingDeg = 0,
    }, 0)

    local sender = make_sender("u1")
    assert.is_true(ship_control.submit_input(
      ctrl, sender, make_input("run:entry:1", "run:voyage:1", 1, 1, 0, 1, false, 1), 0.1
    ).accepted)
    assert.is_true(ship_control.submit_input(
      ctrl, sender, make_input("run:entry:1", "run:voyage:1", 2, 1, 0, 1, false, 1), 0.2
    ).accepted)
    local stopped = ship_control.stop_ship(ctrl, "u1", "disconnected").ship
    assert.is_false(stopped.isMoving)

    -- 新客户端序号从 1 开始，首个移动包即可生效。
    local takeover = ship_control.submit_input(
      ctrl, sender, make_input("run:entry:1", "run:voyage:1", 1, 0, 1, 1, false, 2), 0.3
    )
    assert.is_true(takeover.accepted)
    assert.are.equal("moving", takeover.action)
    assert.are.equal(2, takeover.ship.lastInputEpoch)
    assert.are.equal(1, takeover.ship.lastInputSeq)
    assert.is_near(0, takeover.ship.headingDeg, 1e-6)
    assert.is_true(takeover.ship.isMoving)

    local current = ship_control.get_ship(ctrl, "u1")
    local duplicate = ship_control.submit_input(
      ctrl, sender, make_input("run:entry:1", "run:voyage:1", 1, 0, 0, 0, true, 2), 0.35
    )
    assert.is_false(duplicate.accepted)
    assert.are.equal(constants.REJECT_REASON.STALE_INPUT_SEQ, duplicate.reason)
    assert.are.same(current, ship_control.get_ship(ctrl, "u1"))

    assert.is_true(ship_control.submit_input(
      ctrl, sender, make_input("run:entry:1", "run:voyage:1", 3, 1, 0, 1, false, 2), 0.4
    ).accepted)
    current = ship_control.get_ship(ctrl, "u1")
    local rollback = ship_control.submit_input(
      ctrl, sender, make_input("run:entry:1", "run:voyage:1", 2, 0, 0, 0, true, 2), 0.45
    )
    assert.is_false(rollback.accepted)
    assert.are.equal(constants.REJECT_REASON.STALE_INPUT_SEQ, rollback.reason)
    assert.are.same(current, ship_control.get_ship(ctrl, "u1"))

    local staleAfterTakeover = ship_control.submit_input(
      ctrl, sender, make_input("run:entry:1", "run:voyage:1", 100, 0, -1, 1, false, 1), 0.5
    )
    assert.is_false(staleAfterTakeover.accepted)
    assert.are.equal(constants.REJECT_REASON.STALE_CONNECTION, staleAfterTakeover.reason)
    assert.are.same(current, ship_control.get_ship(ctrl, "u1"))

    ship_control.step(ctrl, 0.1, 0.5)
    local moved = ship_control.get_ship(ctrl, "u1")
    assert.is_near(1, moved.position.x, 1e-6)
    assert.is_near(0, moved.position.z, 1e-6)
    assert.is_near(90, moved.headingDeg, 1e-6)
  end)

  it("顶号后新客户端以新代次 seq=1 停住旧连接的运动，旧代次不能恢复移动", function()
    local ctrl = ship_control.new()
    ship_control.register_ship(ctrl, {
      accountKey = "u1",
      entryId = "run:entry:1",
      voyageId = "run:voyage:1",
      position = { x = 0, y = 0, z = 0 },
      headingDeg = 0,
    }, 0)

    local sender = make_sender("u1")
    assert.is_true(ship_control.submit_input(
      ctrl, sender, make_input("run:entry:1", "run:voyage:1", 10, 1, 0, 1, false, 1), 0.1
    ).accepted)
    assert.is_true(ship_control.get_ship(ctrl, "u1").isMoving)

    local stop = ship_control.submit_input(
      ctrl, sender, make_input("run:entry:1", "run:voyage:1", 1, 0, 0, 0, true, 2), 0.15
    )
    assert.is_true(stop.accepted)
    assert.are.equal("stopped", stop.action)
    assert.is_false(stop.ship.isMoving)
    local stopped = ship_control.get_ship(ctrl, "u1")

    local staleMove = ship_control.submit_input(
      ctrl, sender, make_input("run:entry:1", "run:voyage:1", 11, 0, 1, 1, false, 1), 0.2
    )
    assert.is_false(staleMove.accepted)
    assert.are.equal(constants.REJECT_REASON.STALE_CONNECTION, staleMove.reason)
    assert.are.same(stopped, ship_control.get_ship(ctrl, "u1"))

    ship_control.step(ctrl, 0.2, 0.35)
    assert.are.same(stopped, ship_control.get_ship(ctrl, "u1"))
  end)

  it("原客户端同船顶号接回沿用该客户端的递增序号，旧代次高序号不能改写新运动", function()
    local ctrl = ship_control.new()
    ship_control.register_ship(ctrl, {
      accountKey = "u1",
      entryId = "run:entry:1",
      voyageId = "run:voyage:1",
      position = { x = 0, y = 0, z = 0 },
      headingDeg = 0,
    }, 0)

    local sender = make_sender("u1")
    assert.is_true(ship_control.submit_input(
      ctrl, sender, make_input("run:entry:1", "run:voyage:1", 10, 0, 1, 1, false, 1), 0.1
    ).accepted)

    local resumed = ship_control.submit_input(
      ctrl, sender, make_input("run:entry:1", "run:voyage:1", 11, 1, 0, 1, false, 2), 0.15
    )
    assert.is_true(resumed.accepted)
    assert.are.equal("moving", resumed.action)
    assert.are.equal(2, resumed.ship.lastInputEpoch)
    assert.are.equal(11, resumed.ship.lastInputSeq)
    assert.is_near(90, resumed.ship.headingDeg, 1e-6)
    assert.is_true(resumed.ship.isMoving)
    local current = ship_control.get_ship(ctrl, "u1")

    local replayedSeq = ship_control.submit_input(
      ctrl, sender, make_input("run:entry:1", "run:voyage:1", 10, 0, 0, 0, true, 2), 0.2
    )
    assert.is_false(replayedSeq.accepted)
    assert.are.equal(constants.REJECT_REASON.STALE_INPUT_SEQ, replayedSeq.reason)
    assert.are.same(current, ship_control.get_ship(ctrl, "u1"))

    local staleMove = ship_control.submit_input(
      ctrl, sender, make_input("run:entry:1", "run:voyage:1", 999, 0, -1, 1, false, 1), 0.2
    )
    assert.is_false(staleMove.accepted)
    assert.are.equal(constants.REJECT_REASON.STALE_CONNECTION, staleMove.reason)
    assert.are.same(current, ship_control.get_ship(ctrl, "u1"))

    ship_control.step(ctrl, 0.1, 0.25)
    local moved = ship_control.get_ship(ctrl, "u1")
    assert.is_near(1, moved.position.x, 1e-6)
    assert.is_near(0, moved.position.z, 1e-6)
    assert.is_near(90, moved.headingDeg, 1e-6)
  end)

  it("大步长卡顿被钳制且子步扫掠不穿透薄岸墙，本地机器人与玩家共用同一操控校验", function()
    local thinWall = { id = "thin_wall", kind = "aabb", minX = 4, maxX = 5, minZ = -20, maxZ = 20 }
    local ctrl = ship_control.new({
      shipRadius = 2.5,
      shoreObstacles = { thinWall },
    })
    ship_control.register_ship(ctrl, {
      accountKey = "bot_1",
      entryId = "run:entry:bot1",
      voyageId = "run:voyage:bot1",
      position = { x = 0, y = 0, z = 0 },
      headingDeg = 90,
    }, 0)

    local botSender = make_sender("bot_1", constants.ACTOR_KINDS.LOCAL_BOT)
    local okBot = ship_control.submit_input(
      ctrl, botSender, make_input("run:entry:bot1", "run:voyage:bot1", 1, 1, 0, 1, false), 0.1
    )
    assert.is_true(okBot.accepted)

    -- 即使传入异常大 dt=5.0，钳制与子步校正后仍停在薄墙左侧 (x <= 4 - 2.5 = 1.5)
    ship_control.step(ctrl, 5.0, 0.2)
    local botShip = ship_control.get_ship(ctrl, "bot_1")
    assert.is_true(botShip.collidedShore)
    assert.is_true(botShip.position.x <= thinWall.minX - 2.5 + 1e-5, "bot penetrated thin wall: " .. tostring(botShip.position.x))
  end)
end)
