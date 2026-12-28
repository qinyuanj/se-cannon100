local constants = require("common.core.constants")
local protocol = require("common.protocol.protocol")
local input_mapper = require("client.rules.input_mapper")

describe("client.rules.input_mapper 相机相对方向换算与松手即停规则", function()
  it("未绑定入场与出船时不发送操控消息", function()
    local mapper = input_mapper.new()
    local res = input_mapper.sample(mapper, {
      keys = { forward = true },
      cameraForward = { x = 0, z = -1 },
    }, 1.0)
    assert.are.equal("blocked_not_bound", res.action)
    assert.is_nil(res.message)
  end)

  it("摇杆与键鼠输入相对相机朝向换算为水平单位方向，保持指哪转哪", function()
    local mapper = input_mapper.new()
    input_mapper.bind_ship(mapper, "run:entry:1", "run:voyage:1")

    -- 场景 1：相机面朝 -Z，右手边为 +X；按下 W（前）+ D（右）-> 归一化 (+sqrt(2)/2, -sqrt(2)/2)
    local r1 = input_mapper.sample(mapper, {
      keys = { forward = true, right = true },
      cameraForward = { x = 0, z = -1 },
    }, 1.0)
    assert.are.equal("send_control_input", r1.action)
    assert.are.equal(1, r1.message.inputSeq)
    assert.is_false(r1.message.isStop)
    assert.are.equal(1, r1.message.throttle)
    local diag = math.sqrt(0.5)
    assert.is_true(math.abs(r1.message.dirX - diag) < 1e-6)
    assert.is_true(math.abs(r1.message.dirZ - (-diag)) < 1e-6)
    local okProto = protocol.validate_control_input(r1.message, "u1", constants.ACTOR_KINDS.PLAYER)
    assert.is_true(okProto)

    -- 场景 2：相机面朝 +X（东），摇杆向右推 (x=1, y=0, length=0.6) -> 世界水平方向为 +Z（南）且力度 0.6
    local r2 = input_mapper.sample(mapper, {
      joystick = { x = 1, y = 0, length = 0.6 },
      cameraForward = { x = 1, z = 0 },
    }, 1.05)
    assert.are.equal("send_control_input", r2.action)
    assert.are.equal(2, r2.message.inputSeq)
    assert.is_true(math.abs(r2.message.dirX - 0) < 1e-6)
    assert.is_true(math.abs(r2.message.dirZ - 1) < 1e-6)
    assert.is_true(math.abs(r2.message.throttle - 0.6) < 1e-6)
    assert.is_false(r2.message.isStop)

    -- 场景 3：显式传入 cameraRight 时严格按传入水平基换算，且超限摇杆力度钳制到 1
    local r3 = input_mapper.sample(mapper, {
      joystick = { x = 0, y = 2, length = 3.5 },
      cameraForward = { x = 0, z = 1 },
      cameraRight = { x = -1, z = 0 },
    }, 1.1)
    assert.are.equal("send_control_input", r3.action)
    assert.are.equal(3, r3.message.inputSeq)
    assert.is_true(math.abs(r3.message.dirX - 0) < 1e-6)
    assert.is_true(math.abs(r3.message.dirZ - 1) < 1e-6)
    assert.are.equal(1, r3.message.throttle)
  end)

  it("松手或落入死区后立即发送停止指令且后续静止不重复刷包", function()
    local mapper = input_mapper.new()
    input_mapper.bind_ship(mapper, "run:entry:1", "run:voyage:1")

    local move = input_mapper.sample(mapper, {
      keys = { forward = true },
      cameraForward = { x = 0, z = 1 },
    }, 1.0)
    assert.are.equal("send_control_input", move.action)
    assert.are.equal(1, move.message.inputSeq)
    assert.is_false(move.message.isStop)

    -- 松手（无键且摇杆偏移低于死区）立即发送 isStop = true
    local stopNow = input_mapper.sample(mapper, {
      joystick = { x = 0.01, y = 0.01, length = 0.02 },
      cameraForward = { x = 0, z = 1 },
    }, 1.02)
    assert.are.equal("send_control_input", stopNow.action)
    assert.are.equal(2, stopNow.message.inputSeq)
    assert.is_true(stopNow.message.isStop)
    assert.are.equal(0, stopNow.message.throttle)
    assert.are.equal(0, stopNow.message.dirX)
    assert.are.equal(0, stopNow.message.dirZ)

    -- 持续静止不再刷停止包
    local idle = input_mapper.sample(mapper, {
      cameraForward = { x = 0, z = 1 },
    }, 1.2)
    assert.are.equal("noop", idle.action)
    assert.is_nil(idle.message)
  end)

  it("持续按住同一方向按续发间隔重发防超时，切换新出船时重置序号", function()
    local mapper = input_mapper.new({ keepAliveSeconds = 0.15 })
    input_mapper.bind_ship(mapper, "run:entry:1", "run:voyage:1")

    local s1 = input_mapper.sample(mapper, {
      keys = { forward = true },
      cameraForward = { x = 0, z = 1 },
    }, 1.0)
    assert.are.equal("send_control_input", s1.action)
    assert.are.equal(1, s1.message.inputSeq)

    -- 间隔不足 0.15s 且方向/力度未变 -> noop
    local s2 = input_mapper.sample(mapper, {
      keys = { forward = true },
      cameraForward = { x = 0, z = 1 },
    }, 1.05)
    assert.are.equal("noop", s2.action)

    -- 达到 0.15s 续发间隔 -> 递增序号重发以维持权威航行不触发 0.5s 超时
    local s3 = input_mapper.sample(mapper, {
      keys = { forward = true },
      cameraForward = { x = 0, z = 1 },
    }, 1.15)
    assert.are.equal("send_control_input", s3.action)
    assert.are.equal(2, s3.message.inputSeq)
    assert.is_false(s3.message.isStop)

    -- 同一入场/出船重复绑定（例如角色重建）不重置输入序号
    local rebindSame = input_mapper.bind_ship(mapper, "run:entry:1", "run:voyage:1")
    assert.are.equal("kept", rebindSame.action)
    local stopExplicit = input_mapper.submit_stop(mapper, 1.2)
    assert.are.equal("send_control_input", stopExplicit.action)
    assert.are.equal(3, stopExplicit.message.inputSeq)
    assert.is_true(stopExplicit.message.isStop)

    -- 正式重进/新出船绑定新 voyageId -> 重置输入序号为 0
    local bindNew = input_mapper.bind_ship(mapper, "run:entry:2", "run:voyage:2")
    assert.are.equal("bound", bindNew.action)
    local nextMove = input_mapper.sample(mapper, {
      keys = { forward = true },
      cameraForward = { x = 0, z = 1 },
    }, 2.0)
    assert.are.equal("send_control_input", nextMove.action)
    assert.are.equal("run:entry:2", nextMove.message.entryId)
    assert.are.equal("run:voyage:2", nextMove.message.voyageId)
    assert.are.equal(1, nextMove.message.inputSeq)
  end)

  it("支持 cameraYawDeg 兜底、forceStop 与解绑重置，且载荷可直接被服务端操控规则校验", function()
    local ship_control = require("server.rules.ship_control")
    local mapper = input_mapper.new()
    local ctrl = ship_control.new()

    ship_control.register_ship(ctrl, {
      accountKey = "u1",
      entryId = "run:entry:1",
      voyageId = "run:voyage:1",
      position = { x = 0, y = 0, z = 0 },
      headingDeg = 0,
    }, 0)
    input_mapper.bind_ship(mapper, "run:entry:1", "run:voyage:1")

    -- cameraYawDeg = 90 对应朝 +X，按前键 -> 世界方向 (+1, 0)
    local moveMsg = input_mapper.sample(mapper, {
      keys = { forward = true },
      cameraYawDeg = 90,
    }, 0.1)
    assert.are.equal("send_control_input", moveMsg.action)
    local accepted = ship_control.submit_input(
      ctrl,
      { accountKey = "u1", actorKind = constants.ACTOR_KINDS.PLAYER },
      moveMsg.message,
      0.1
    )
    assert.is_true(accepted.accepted)
    ship_control.step(ctrl, 0.2, 0.3)
    local ship = ship_control.get_ship(ctrl, "u1")
    assert.is_true(math.abs(ship.position.x - 2.0) < 1e-6)
    assert.is_true(math.abs(ship.headingDeg - 90) < 1e-4)

    -- forceStop 立即发出停止包，服务端立即停船
    local stopMsg = input_mapper.sample(mapper, {
      keys = { forward = true },
      forceStop = true,
      cameraYawDeg = 90,
    }, 0.35)
    assert.are.equal("send_control_input", stopMsg.action)
    assert.is_true(stopMsg.message.isStop)
    local stopAcc = ship_control.submit_input(
      ctrl,
      { accountKey = "u1", actorKind = constants.ACTOR_KINDS.PLAYER },
      stopMsg.message,
      0.35
    )
    assert.is_true(stopAcc.accepted)
    assert.is_false(stopAcc.ship.isMoving)

    -- 解绑后不再发包
    input_mapper.unbind_ship(mapper)
    local blocked = input_mapper.sample(mapper, { keys = { forward = true }, cameraYawDeg = 90 }, 0.4)
    assert.are.equal("blocked_not_bound", blocked.action)
  end)
end)
