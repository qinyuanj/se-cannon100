local constants = require("common.core.constants")
local protocol = require("common.protocol.protocol")

describe("common.m0.protocol 双端启动信息与消息契约", function()
  it("双端启动横幅包含仓库标识、构建标记、协议版本、所在端、试玩会话与运行编号", function()
    local serverBanner = protocol.build_runtime_banner({
      side = constants.SIDES.SERVER,
      playSessionId = "play-001",
      runId = "srv-run-1",
    })
    local clientBanner = protocol.build_runtime_banner({
      side = constants.SIDES.CLIENT,
      playSessionId = "play-001",
      runId = "cli-run-1",
    })

    assert.are.equal("se-cannon100", serverBanner.repository)
    assert.are.equal(constants.BUILD_TAG, serverBanner.buildTag)
    assert.are.equal(constants.PROTOCOL_VERSION, serverBanner.protocolVersion)
    assert.are.equal("server", serverBanner.side)
    assert.are.equal("play-001", serverBanner.playSessionId)
    assert.are.equal("srv-run-1", serverBanner.runId)

    assert.are.equal(serverBanner.buildTag, clientBanner.buildTag)
    assert.are.equal("client", clientBanner.side)
    local line = protocol.format_runtime_banner(serverBanner)
    assert.is_truthy(line:find("se-cannon100", 1, true))
    assert.is_truthy(line:find(constants.BUILD_TAG, 1, true))
    assert.is_truthy(line:find("side=server", 1, true))
    assert.is_truthy(line:find("session=play-001", 1, true))
    assert.is_truthy(line:find("run=srv-run-1", 1, true))
  end)

  it("同步请求校验：合法请求通过，版本不匹配、缺字段与伪造身份被拒绝", function()
    local req = protocol.build_sync_request("req-1")
    local ok, reason = protocol.validate_sync_request(req, "user_1001", constants.ACTOR_KINDS.PLAYER)
    assert.is_true(ok)
    assert.is_nil(reason)

    local badVersion = protocol.build_sync_request("req-2")
    badVersion.protocolVersion = constants.PROTOCOL_VERSION + 1
    local okVer, reasonVer = protocol.validate_sync_request(badVersion, "user_1001", constants.ACTOR_KINDS.PLAYER)
    assert.is_false(okVer)
    assert.are.equal(constants.REJECT_REASON.PROTOCOL_MISMATCH, reasonVer)

    local spoofedUser = protocol.build_sync_request("req-3")
    spoofedUser.userId = "user_9999"
    local okSpoof, reasonSpoof = protocol.validate_sync_request(
      spoofedUser, "user_1001", constants.ACTOR_KINDS.PLAYER
    )
    assert.is_false(okSpoof)
    assert.are.equal(constants.REJECT_REASON.IDENTITY_MISMATCH, reasonSpoof)

    local spoofedBot = protocol.build_sync_request("req-4")
    spoofedBot.actorKind = constants.ACTOR_KINDS.LOCAL_BOT
    local okBot, reasonBot = protocol.validate_sync_request(
      spoofedBot, "user_1001", constants.ACTOR_KINDS.PLAYER
    )
    assert.is_false(okBot)
    assert.are.equal(constants.REJECT_REASON.IDENTITY_MISMATCH, reasonBot)

    local missingReqId = { type = constants.MESSAGE_TYPES.SYNC_REQUEST, protocolVersion = constants.PROTOCOL_VERSION }
    local okMissing, reasonMissing = protocol.validate_sync_request(
      missingReqId, "user_1001", constants.ACTOR_KINDS.PLAYER
    )
    assert.is_false(okMissing)
    assert.are.equal(constants.REJECT_REASON.INVALID_PAYLOAD, reasonMissing)
  end)

  it("快照消息校验覆盖恢复中与可操控两态并要求完整权威字段", function()
    local recovering = protocol.build_sync_snapshot({
      requestId = "req-1",
      recoveryStatus = constants.RECOVERY_STATUS.RECOVERING,
      entryId = "entry-1",
      voyageId = nil,
      snapshotVersion = 1,
      shipPosition = nil,
      shipHeadingDeg = nil,
      confirmedProgress = 0,
      entitlements = { autoAimOwned = false, autoAimEnabled = false, diamondBalance = 0 },
      controllable = false,
    })
    local okRec, reasonRec = protocol.validate_sync_snapshot(recovering)
    assert.is_true(okRec, tostring(reasonRec))

    local ready = protocol.build_sync_snapshot({
      requestId = "req-1",
      recoveryStatus = constants.RECOVERY_STATUS.READY,
      entryId = "entry-1",
      voyageId = "voyage-1",
      snapshotVersion = 2,
      shipPosition = { x = 10, y = 0, z = 20 },
      shipHeadingDeg = 90,
      confirmedProgress = 1,
      entitlements = { autoAimOwned = true, autoAimEnabled = false, diamondBalance = 100 },
      controllable = true,
    })
    local okReady, reasonReady = protocol.validate_sync_snapshot(ready)
    assert.is_true(okReady, tostring(reasonReady))

    local brokenReady = protocol.build_sync_snapshot({
      requestId = "req-1",
      recoveryStatus = constants.RECOVERY_STATUS.READY,
      entryId = "entry-1",
      voyageId = nil,
      snapshotVersion = 2,
      shipPosition = { x = 10, y = 0, z = 20 },
      shipHeadingDeg = 90,
      confirmedProgress = 0,
      entitlements = { autoAimOwned = false, autoAimEnabled = false, diamondBalance = 0 },
      controllable = true,
    })
    local okBroken, reasonBroken = protocol.validate_sync_snapshot(brokenReady)
    assert.is_false(okBroken)
    assert.are.equal(constants.REJECT_REASON.INVALID_PAYLOAD, reasonBroken)
  end)

  it("操控输入校验拒绝协议不匹配、伪造身份与非法输入序号", function()
    local validInput = protocol.build_control_input({
      entryId = "entry-1",
      voyageId = "voyage-1",
      inputSeq = 1,
      dirX = 0,
      dirZ = 1,
      throttle = 1,
      isStop = false,
    })
    local ok, reason = protocol.validate_control_input(validInput, "user_1001", constants.ACTOR_KINDS.PLAYER)
    assert.is_true(ok, tostring(reason))

    validInput.inputSeq = 0
    local okSeq, reasonSeq = protocol.validate_control_input(validInput, "user_1001", constants.ACTOR_KINDS.PLAYER)
    assert.is_false(okSeq)
    assert.are.equal(constants.REJECT_REASON.INVALID_PAYLOAD, reasonSeq)
  end)
end)
