local constants = require("common.core.constants")
local protocol = require("common.protocol.protocol")
local session_registry = require("server.rules.session_registry")

local function sample_spawns()
  return {
    { id = "spawn_north", position = { x = 10, y = 0, z = 20 }, headingDeg = 90, capacity = 2 },
    { id = "spawn_south", position = { x = -30, y = 0, z = -40 }, headingDeg = 270, capacity = 1 },
  }
end

describe("server.rules.session_registry 唯一入场、出船与泊位规则", function()
  it("四港从两个旧出生点出船和复活都朝西北门，单港沿用原摆角", function()
    local scene = require("common.domain.sea_map").get_scene()
    local geometry = require("common.domain.harbor_geometry")
    local spawns = {
      { id = "a", position = scene.harbor.berths[1], headingDeg = -90, capacity = 1 },
      { id = "b", position = scene.harbor.berths[2], headingDeg = 0, capacity = 1 },
    }
    local reg = session_registry.new({ runId = "ports", spawnPoints = spawns, scene = scene })
    local seen = { a = {}, b = {} }
    for i = 1, 54 do
      local result = session_registry.register_player(reg, { accountKey = "u" .. i }, 0)
      local ship = result.session
      assert.are.equal(315, ship.shipHeadingDeg)
      for _, port in ipairs(scene.harbors) do
        if geometry.in_harbor(port, ship.shipPosition) then
          seen[ship.spawnPointId][port.dir] = true
        end
      end
    end
    local ports = { north = true, south = true, west = true, east = true }
    assert.are.same({ a = ports, b = ports }, seen)

    local player = session_registry.register_player(reg, { accountKey = "returning", requiresRecovery = true }, 1)
    session_registry.complete_recovery(reg, "returning", { pendingDeath = { deathId = "d" } }, 2)
    local revived = session_registry.respawn(reg, "returning", player.session.entryId, {
      deathId = "d", voyageId = "next", shieldDurationSeconds = 3,
      profile = { statistics = { entry = { bountyEarned = 0 } } },
    }, 3, function(ship) assert.are.equal(315, ship.shipHeadingDeg) end)
    assert.are.equal(315, revived.message.shipHeadingDeg)

    local single = session_registry.new({ runId = "single", spawnPoints = spawns, harbor = scene.harbor })
    for _, spawn in ipairs(spawns) do
      local result = session_registry.register_player(single, { accountKey = spawn.id }, 0)
      assert.are.equal(spawn.headingDeg, result.session.shipHeadingDeg)
      assert.are.same(spawn.position, result.session.shipPosition)
    end
  end)

  it("协议版本不匹配或伪造身份的同步请求被拒绝且不建入场与不出船", function()
    local reg = session_registry.new({
      runId = "srv-run-1",
      spawnPoints = sample_spawns(),
    })

    local badVerReq = protocol.build_sync_request("req-bad-ver")
    badVerReq.protocolVersion = constants.PROTOCOL_VERSION + 99
    local r1 = session_registry.handle_sync_request(reg, {
      accountKey = "u1",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "conn-1",
    }, badVerReq, 1)

    assert.are.equal("reject", r1.action)
    assert.are.equal(constants.REJECT_REASON.PROTOCOL_MISMATCH, r1.reason)
    assert.are.equal(constants.MESSAGE_TYPES.SYNC_REJECTED, r1.message.type)
    assert.are.equal(0, #session_registry.list_active_sessions(reg))

    local spoofReq = protocol.build_sync_request("req-spoof")
    spoofReq.userId = "u2"
    local r2 = session_registry.handle_sync_request(reg, {
      accountKey = "u1",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "conn-1",
    }, spoofReq, 2)

    assert.are.equal("reject", r2.action)
    assert.are.equal(constants.REJECT_REASON.IDENTITY_MISMATCH, r2.reason)
    assert.are.equal(0, #session_registry.list_active_sessions(reg))
  end)

  it("按玩家身份与当前连接去重，GetPlayers 补齐和重复同步请求均不重复入场或出船", function()
    local reg = session_registry.new({
      runId = "srv-run-2",
      spawnPoints = sample_spawns(),
    })

    local first = session_registry.register_player(reg, {
      accountKey = "u1",
      displayName = "TesterA",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "conn-1",
      requiresRecovery = false,
    }, 10)
    assert.are.equal("spawned", first.action)
    assert.is_truthy(first.session.entryId)
    assert.is_truthy(first.session.voyageId)

    -- GetPlayers 补齐同一连接应幂等去重
    local dup = session_registry.register_player(reg, {
      accountKey = "u1",
      displayName = "TesterA",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "conn-1",
      requiresRecovery = false,
    }, 10)
    assert.are.equal("deduplicated", dup.action)
    assert.are.equal(first.session.entryId, dup.session.entryId)
    assert.are.equal(first.session.voyageId, dup.session.voyageId)
    assert.are.equal(1, session_registry.get_occupied_capacity(reg))

    -- 重复同步请求只返回当前快照，不建新船也不新增入场
    local sync1 = session_registry.handle_sync_request(reg, {
      accountKey = "u1",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "conn-1",
    }, protocol.build_sync_request("req-1"), 11)
    local sync2 = session_registry.handle_sync_request(reg, {
      accountKey = "u1",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "conn-1",
    }, protocol.build_sync_request("req-2"), 12)

    assert.are.equal("snapshot", sync1.action)
    assert.are.equal("snapshot", sync2.action)
    assert.are.equal("req-1", sync1.message.requestId)
    assert.are.equal("req-2", sync2.message.requestId)
    assert.are.equal(first.session.entryId, sync2.message.entryId)
    assert.are.equal(first.session.voyageId, sync2.message.voyageId)
    assert.are.equal(sync1.message.snapshotVersion, sync2.message.snapshotVersion)
    assert.are.equal(1, session_registry.get_occupied_capacity(reg))
  end)

  it("恢复期间先返回恢复状态且不建船，恢复完成后分配泊位并下发可操控快照", function()
    local reg = session_registry.new({
      runId = "srv-run-3",
      spawnPoints = sample_spawns(),
    })

    local join = session_registry.register_player(reg, {
      accountKey = "u1",
      displayName = "TesterA",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "conn-1",
      requiresRecovery = true,
    }, 5)
    assert.are.equal("recovering", join.action)
    assert.is_nil(join.session.voyageId)
    assert.are.equal(0, session_registry.get_occupied_capacity(reg))

    local during = session_registry.handle_sync_request(reg, {
      accountKey = "u1",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "conn-1",
    }, protocol.build_sync_request("req-recovering"), 6)
    assert.are.equal("snapshot", during.action)
    assert.are.equal(constants.RECOVERY_STATUS.RECOVERING, during.message.recoveryStatus)
    assert.is_false(during.message.controllable)
    assert.is_nil(during.message.voyageId)

    local done = session_registry.complete_recovery(reg, "u1", {
      confirmedProgress = 2,
      entitlements = { autoAimOwned = true, autoAimEnabled = false, diamondBalance = 200 },
    }, 7)
    assert.are.equal("spawned", done.action)
    assert.are.equal(constants.RECOVERY_STATUS.READY, done.message.recoveryStatus)
    assert.is_true(done.message.controllable)
    assert.are.equal(join.session.entryId, done.message.entryId)
    assert.is_truthy(done.message.voyageId)
    assert.is_true(done.message.snapshotVersion > during.message.snapshotVersion)
    assert.are.equal(2, done.message.confirmedProgress)
    assert.are.equal(200, done.message.entitlements.diamondBalance)
    assert.is_true(done.message.entitlements.autoAimOwned)
    assert.is_false(done.message.entitlements.autoAimEnabled)
    assert.are.equal(1, session_registry.get_occupied_capacity(reg))

    -- 读档瞬时失败（FAILED）后，客户端再次发 SYNC_REQUEST 必须重置回 RECOVERING 并标注 retryRecovery=true
    session_registry.register_player(reg, {
      accountKey = "u_retry",
      displayName = "TesterRetry",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "conn-retry",
      requiresRecovery = true,
    }, 10)
    local failed = session_registry.fail_recovery(reg, "u_retry", 11)
    assert.are.equal("recovery_failed", failed.action)
    assert.are.equal(constants.RECOVERY_STATUS.FAILED, failed.session.recoveryStatus)

    local retrySync = session_registry.handle_sync_request(reg, {
      accountKey = "u_retry",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "conn-retry",
    }, protocol.build_sync_request("req-retry-failed"), 12)
    assert.are.equal("snapshot", retrySync.action)
    assert.is_true(retrySync.retryRecovery)
    assert.are.equal(constants.RECOVERY_STATUS.RECOVERING, retrySync.session.recoveryStatus)
    assert.are.equal(constants.RECOVERY_STATUS.RECOVERING, retrySync.message.recoveryStatus)
    assert.is_true(retrySync.message.snapshotVersion > failed.session.snapshotVersion)
  end)

  it("按本图出生点实际容量和位置分配泊位，不硬编码单实例上限为 100", function()
    local reg = session_registry.new({
      runId = "srv-run-4",
      spawnPoints = sample_spawns(),
    })
    assert.are.equal(3, session_registry.get_total_capacity(reg))

    local a = session_registry.register_player(reg, {
      accountKey = "u1",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "c1",
      requiresRecovery = false,
    }, 1)
    local b = session_registry.register_player(reg, {
      accountKey = "bot_1",
      actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
      connectionId = "bot-c1",
      requiresRecovery = false,
    }, 2)
    local c = session_registry.register_player(reg, {
      accountKey = "u2",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "c2",
      requiresRecovery = false,
    }, 3)
    local overflow = session_registry.register_player(reg, {
      accountKey = "u3",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "c3",
      requiresRecovery = false,
    }, 4)

    assert.are.equal("spawn_north", a.session.spawnPointId)
    assert.are.equal("spawn_north", b.session.spawnPointId)
    assert.are.equal("spawn_south", c.session.spawnPointId)
    assert.are.same({ x = -30, y = 0, z = -40 }, c.session.shipPosition)
    assert.are.equal(270, c.session.shipHeadingDeg)

    assert.are.equal("capacity_full", overflow.action)
    assert.are.equal(constants.REJECT_REASON.SPAWN_CAPACITY_FULL, overflow.reason)
    assert.are.equal(3, session_registry.get_occupied_capacity(reg))

    local roster = session_registry.list_active_sessions(reg)
    assert.are.equal(3, #roster)
    assert.are.equal(constants.ACTOR_KINDS.PLAYER, roster[1].actorKind)
    assert.are.equal(constants.ACTOR_KINDS.LOCAL_BOT, roster[2].actorKind)
  end)

  it("角色晚到或重建只重新挂接表现，不重建船或新建入场", function()
    local reg = session_registry.new({
      runId = "srv-run-5",
      spawnPoints = sample_spawns(),
    })
    local joined = session_registry.register_player(reg, {
      accountKey = "u1",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "c1",
      requiresRecovery = false,
    }, 1)

    local rebind1 = session_registry.handle_character_rebind(reg, "u1", "char-1")
    local rebind2 = session_registry.handle_character_rebind(reg, "u1", "char-2")

    assert.are.equal("rebind_visual", rebind1.action)
    assert.are.equal("rebind_visual", rebind2.action)
    assert.are.equal(joined.session.entryId, rebind2.entryId)
    assert.are.equal(joined.session.voyageId, rebind2.voyageId)
    assert.are.equal("char-2", rebind2.characterId)
    assert.are.equal(1, session_registry.get_occupied_capacity(reg))
  end)

  it("短时失联停船保留原船且拒绝操作，接回同一入场恢复原船与操控", function()
    local reg = session_registry.new({
      runId = "srv-run-6",
      spawnPoints = sample_spawns(),
    })
    local joined = session_registry.register_player(reg, {
      accountKey = "u1",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "c1",
      requiresRecovery = false,
    }, 1)
    session_registry.update_ship_pose(reg, "u1", { x = 55, y = 0, z = 66 }, 135)

    local disc = session_registry.mark_disconnected(reg, "u1", 10)
    assert.are.equal("disconnected", disc.action)
    assert.is_true(disc.stopShip)
    assert.is_true(disc.pauseAutoAim)
    assert.are.equal(1, session_registry.get_occupied_capacity(reg))

    local okDuringDisc, reasonDisc = session_registry.validate_action_authority(
      reg,
      { accountKey = "u1", actorKind = constants.ACTOR_KINDS.PLAYER },
      joined.session.entryId,
      joined.session.voyageId
    )
    assert.is_false(okDuringDisc)
    assert.are.equal(constants.REJECT_REASON.SESSION_NOT_ACTIVE, reasonDisc)

    local resumed = session_registry.register_player(reg, {
      accountKey = "u1",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "c2",
      requiresRecovery = false,
    }, 15)
    assert.are.equal("reconnected", resumed.action)
    assert.are.equal(joined.session.entryId, resumed.session.entryId)
    assert.are.equal(joined.session.voyageId, resumed.session.voyageId)
    assert.are.same({ x = 55, y = 0, z = 66 }, resumed.session.shipPosition)
    assert.are.equal(135, resumed.session.shipHeadingDeg)

    local okAfter, reasonAfter = session_registry.validate_action_authority(
      reg,
      { accountKey = "u1", actorKind = constants.ACTOR_KINDS.PLAYER },
      joined.session.entryId,
      joined.session.voyageId
    )
    assert.is_true(okAfter, tostring(reasonAfter))
  end)

  it("正式离场回收船体与泊位，拒绝旧入场与旧出船操作，重进分配新入场与新出船", function()
    local reg = session_registry.new({
      runId = "srv-run-7",
      spawnPoints = sample_spawns(),
    })
    local first = session_registry.register_player(reg, {
      accountKey = "u1",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "c1",
      requiresRecovery = false,
    }, 1)
    local oldEntryId = first.session.entryId
    local oldVoyageId = first.session.voyageId

    local left = session_registry.leave_session(reg, "u1", 20)
    assert.are.equal("cleanup_ship", left.action)
    assert.are.equal(oldEntryId, left.entryId)
    assert.are.equal(oldVoyageId, left.voyageId)
    assert.are.equal(constants.ACTOR_KINDS.PLAYER, left.actorKind)
    assert.are.equal(0, session_registry.get_occupied_capacity(reg))

    local okAfterLeave, reasonAfterLeave = session_registry.validate_action_authority(
      reg,
      { accountKey = "u1", actorKind = constants.ACTOR_KINDS.PLAYER },
      oldEntryId,
      oldVoyageId
    )
    assert.is_false(okAfterLeave)
    assert.are.equal(constants.REJECT_REASON.STALE_ENTRY, reasonAfterLeave)

    local second = session_registry.register_player(reg, {
      accountKey = "u1",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "c2",
      requiresRecovery = false,
    }, 25)
    assert.are.equal("spawned", second.action)
    assert.are_not.equal(oldEntryId, second.session.entryId)
    assert.are_not.equal(oldVoyageId, second.session.voyageId)

    -- 旧入场编号或旧出船编号均被拒绝
    local okOldEntry, reasonOldEntry = session_registry.validate_action_authority(
      reg,
      { accountKey = "u1", actorKind = constants.ACTOR_KINDS.PLAYER },
      oldEntryId,
      second.session.voyageId
    )
    assert.is_false(okOldEntry)
    assert.are.equal(constants.REJECT_REASON.STALE_ENTRY, reasonOldEntry)

    local okOldVoyage, reasonOldVoyage = session_registry.validate_action_authority(
      reg,
      { accountKey = "u1", actorKind = constants.ACTOR_KINDS.PLAYER },
      second.session.entryId,
      oldVoyageId
    )
    assert.is_false(okOldVoyage)
    assert.are.equal(constants.REJECT_REASON.STALE_VOYAGE, reasonOldVoyage)
  end)
end)
