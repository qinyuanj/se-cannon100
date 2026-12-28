local constants = require("common.core.constants")
local protocol = require("common.protocol.protocol")
local scene_config = require("common.domain.scene_config")
local session_registry = require("server.rules.session_registry")

local HULL_RADIUS = constants.SHIP_COLLISION_RADIUS

local function copy_point(point)
  return { x = point.x, y = point.y, z = point.z }
end

local function scene_harbor()
  return scene_config.get_scene().harbor
end

local function scene_spawns(harbor)
  return {
    { id = "SpawnLocation#1", position = copy_point(harbor.berths[1]), headingDeg = 0, capacity = 1 },
    { id = "SpawnLocation#2", position = copy_point(harbor.berths[2]), headingDeg = 0, capacity = 1 },
  }
end

local function register(reg, accountKey, connectionId, nowSeconds)
  return session_registry.register_player(reg, {
    accountKey = accountKey,
    displayName = accountKey,
    actorKind = constants.ACTOR_KINDS.PLAYER,
    connectionId = connectionId or ("conn:" .. accountKey),
    requiresRecovery = false,
  }, nowSeconds or 1)
end

local function assert_inside_berth_area(position, area)
  assert.is_true(position.x - HULL_RADIUS >= area.minX - 1e-9)
  assert.is_true(position.x + HULL_RADIUS <= area.maxX + 1e-9)
  assert.is_true(position.z - HULL_RADIUS >= area.minZ - 1e-9)
  assert.is_true(position.z + HULL_RADIUS <= area.maxZ + 1e-9)
end

local function assert_no_overlap(first, second)
  local dx = first.x - second.x
  local dz = first.z - second.z
  local minDistance = HULL_RADIUS * 2
  assert.is_true(dx * dx + dz * dz >= minDistance * minDistance - 1e-9)
end

describe("M1 双船分泊与建船失败回收", function()
  it("出港后原泊位可复用，入场席位仍占用，返港实船仍阻挡建船", function()
    local harbor = scene_harbor()
    local spawns = scene_spawns(harbor)
    spawns[1].capacity = 3
    local reg = session_registry.new({ runId = "reuse", spawnPoints = spawns, harbor = harbor })
    local west = register(reg, "west").session
    local east = register(reg, "east").session
    session_registry.update_ship_pose(reg, "west", { x = 155, y = 0, z = 32 }, 0)
    local nextShip = register(reg, "next").session
    assert.same(west.shipPosition, nextShip.shipPosition)
    assert.are.equal(3, session_registry.get_occupied_capacity(reg))
    session_registry.update_ship_pose(reg, "next", { x = 155, y = 0, z = -32 }, 0)
    session_registry.update_ship_pose(reg, "west", west.shipPosition, 0)
    local last = register(reg, "last").session
    assert_no_overlap(west.shipPosition, last.shipPosition)
    assert_no_overlap(east.shipPosition, last.shipPosition)
    assert.are.equal("capacity_full", register(reg, "overflow").action)
  end)

  it("本图双出生点保持原位、朝向、slot 与容量，前两艘分别落在 181.5 和 193.5", function()
    local harbor = scene_harbor()
    local reg = session_registry.new({
      runId = "berth-run-1",
      spawnPoints = scene_spawns(harbor),
      harbor = harbor,
    })

    assert.are.equal(2, session_registry.get_total_capacity(reg))

    local first = register(reg, "u1", "c1", 1)
    local second = register(reg, "u2", "c2", 2)
    local overflow = register(reg, "u3", "c3", 3)

    assert.are.equal("spawned", first.action)
    assert.are.equal("SpawnLocation#1", first.session.spawnPointId)
    assert.are.equal(1, first.session.slotIndex)
    assert.are.same({ x = 181.5, y = 0, z = 0 }, first.session.shipPosition)
    assert.are.equal(0, first.session.shipHeadingDeg)

    assert.are.equal("spawned", second.action)
    assert.are.equal("SpawnLocation#2", second.session.spawnPointId)
    assert.are.equal(1, second.session.slotIndex)
    assert.are.same({ x = 193.5, y = 0, z = 0 }, second.session.shipPosition)
    assert.are.equal(0, second.session.shipHeadingDeg)
    assert_no_overlap(first.session.shipPosition, second.session.shipPosition)

    assert.are.equal("capacity_full", overflow.action)
    assert.are.equal(constants.REJECT_REASON.SPAWN_CAPACITY_FULL, overflow.reason)
    assert.are.equal(2, session_registry.get_occupied_capacity(reg))
  end)

  it("原出生点优先，后续 slot 遇占用时按港内候选空位错开并保留出生点朝向", function()
    local harbor = scene_harbor()
    local reg = session_registry.new({
      runId = "berth-run-2",
      spawnPoints = {
        { id = "SpawnLocation#1", position = copy_point(harbor.berths[1]), headingDeg = 30, capacity = 3 },
      },
      harbor = harbor,
    })

    local first = register(reg, "u1", "c1", 1)
    local second = register(reg, "u2", "c2", 2)
    local third = register(reg, "u3", "c3", 3)

    assert.are.equal("spawned", first.action)
    assert.are.equal(1, first.session.slotIndex)
    assert.are.equal(30, first.session.shipHeadingDeg)
    assert.are.same({ x = 181.5, y = 0, z = 0 }, first.session.shipPosition)

    assert.are.equal("spawned", second.action)
    assert.are.equal("SpawnLocation#1", second.session.spawnPointId)
    assert.are.equal(2, second.session.slotIndex)
    assert.are.equal(30, second.session.shipHeadingDeg)
    assert.are.same({ x = 193.5, y = 0, z = 0 }, second.session.shipPosition)
    assert_no_overlap(first.session.shipPosition, second.session.shipPosition)

    assert.are.equal("spawned", third.action)
    assert.are.equal("SpawnLocation#1", third.session.spawnPointId)
    assert.are.equal(3, third.session.slotIndex)
    assert.are.equal(30, third.session.shipHeadingDeg)
    assert_inside_berth_area(third.session.shipPosition, harbor.berthArea)
    assert_no_overlap(third.session.shipPosition, first.session.shipPosition)
    assert_no_overlap(third.session.shipPosition, second.session.shipPosition)
    assert.are.equal(3, session_registry.get_occupied_capacity(reg))
  end)

  it("新船按真实船体半径避开移动中的实船与仍保留的泊位预留", function()
    local harbor = scene_harbor()
    local spawns = scene_spawns(harbor)
    spawns[1].headingDeg = 30
    spawns[2].headingDeg = 120
    local reg = session_registry.new({
      runId = "berth-run-3",
      spawnPoints = spawns,
      harbor = harbor,
    })

    local first = register(reg, "u1", "c1", 1)
    assert.are.same({ x = 181.5, y = 0, z = 0 }, first.session.shipPosition)
    session_registry.update_ship_pose(reg, "u1", { x = 190, y = 0, z = 0 }, 77)

    local second = register(reg, "u2", "c2", 2)
    assert.are.equal("spawned", second.action)
    assert.are.equal("SpawnLocation#2", second.session.spawnPointId)
    assert.are.equal(1, second.session.slotIndex)
    assert.are.equal(120, second.session.shipHeadingDeg)
    assert.is_true(math.abs(second.session.shipPosition.x - 193.5) > 1e-6
      or math.abs(second.session.shipPosition.z) > 1e-6)
    assert_inside_berth_area(second.session.shipPosition, harbor.berthArea)
    assert_no_overlap(second.session.shipPosition, { x = 190, y = 0, z = 0 })
    assert_no_overlap(second.session.shipPosition, { x = 181.5, y = 0, z = 0 })
    assert.are.equal(2, session_registry.get_occupied_capacity(reg))
  end)

  it("fail_spawn 仅同出船号且活跃时释放预留，保留可重试失败快照并拒绝陈旧失败", function()
    local harbor = scene_harbor()
    local reg = session_registry.new({
      runId = "berth-run-4",
      spawnPoints = scene_spawns(harbor),
      harbor = harbor,
    })

    local first = register(reg, "u1", "c1", 1)
    local second = register(reg, "u2", "c2", 2)
    local firstEntryId = first.session.entryId
    local firstVoyageId = first.session.voyageId
    local secondVoyageId = second.session.voyageId

    local wrongVoyage = session_registry.fail_spawn(reg, "u1", "stale-voyage", 3)
    assert.are.equal("ignored", wrongVoyage.action)
    assert.are.equal(constants.REJECT_REASON.STALE_VOYAGE, wrongVoyage.reason)
    assert.are.equal(2, session_registry.get_occupied_capacity(reg))

    session_registry.mark_disconnected(reg, "u1", 4)
    local inactive = session_registry.fail_spawn(reg, "u1", firstVoyageId, 5)
    assert.are.equal("ignored", inactive.action)
    assert.are.equal(constants.REJECT_REASON.SESSION_NOT_ACTIVE, inactive.reason)
    assert.are.equal(2, session_registry.get_occupied_capacity(reg))

    local resumed = register(reg, "u1", "c1-reconnected", 6)
    assert.are.equal("reconnected", resumed.action)
    assert.are.equal(firstVoyageId, resumed.session.voyageId)
    assert.are.same({ x = 181.5, y = 0, z = 0 }, resumed.session.shipPosition)
    local versionBefore = resumed.session.snapshotVersion

    local failed = session_registry.fail_spawn(reg, "u1", firstVoyageId, 10)
    assert.are.equal("spawn_failed", failed.action)
    assert.are.equal("u1", failed.accountKey)
    assert.are.equal(firstEntryId, failed.entryId)
    assert.are.equal(firstVoyageId, failed.voyageId)
    assert.are.equal("SpawnLocation#1", failed.spawnPointId)
    assert.are.equal(1, failed.slotIndex)
    assert.are.equal(1, session_registry.get_occupied_capacity(reg))

    local failedView = session_registry.get_session(reg, "u1")
    assert.are.equal(constants.SESSION_STATE.RECOVERING, failedView.state)
    assert.are.equal(constants.RECOVERY_STATUS.FAILED, failedView.recoveryStatus)
    assert.is_nil(failedView.voyageId)
    assert.is_nil(failedView.spawnPointId)
    assert.is_nil(failedView.slotIndex)
    assert.is_nil(failedView.shipPosition)
    assert.is_nil(failedView.shipHeadingDeg)
    assert.is_true(failedView.snapshotVersion > versionBefore)

    local validSnapshot, snapshotReason = protocol.validate_sync_snapshot(failed.message)
    assert.is_true(validSnapshot, tostring(snapshotReason))
    assert.are.equal(constants.RECOVERY_STATUS.FAILED, failed.message.recoveryStatus)
    assert.is_false(failed.message.controllable)
    assert.is_nil(failed.message.voyageId)
    assert.is_nil(failed.message.shipPosition)

    local authorized, authReason = session_registry.validate_action_authority(
      reg,
      { accountKey = "u1", actorKind = constants.ACTOR_KINDS.PLAYER },
      firstEntryId,
      firstVoyageId
    )
    assert.is_false(authorized)
    assert.are.equal(constants.REJECT_REASON.STALE_VOYAGE, authReason)

    local secondView = session_registry.get_session(reg, "u2")
    assert.are.equal(secondVoyageId, secondView.voyageId)
    assert.are.equal("SpawnLocation#2", secondView.spawnPointId)
    assert.are.same({ x = 193.5, y = 0, z = 0 }, secondView.shipPosition)

    local duplicate = session_registry.fail_spawn(reg, "u1", firstVoyageId, 11)
    assert.are.equal("ignored", duplicate.action)
    assert.are.equal(constants.REJECT_REASON.STALE_VOYAGE, duplicate.reason)
    assert.are.equal(1, session_registry.get_occupied_capacity(reg))

    local missing = session_registry.fail_spawn(reg, "ghost", firstVoyageId, 12)
    assert.are.equal("missing_session", missing.action)
    assert.are.equal(constants.REJECT_REASON.STALE_ENTRY, missing.reason)

    local replacement = register(reg, "u3", "c3", 13)
    assert.are.equal("spawned", replacement.action)
    assert.are.equal("SpawnLocation#1", replacement.session.spawnPointId)
    assert.are.same({ x = 181.5, y = 0, z = 0 }, replacement.session.shipPosition)
    assert.are.equal(2, session_registry.get_occupied_capacity(reg))

    local staleWhileReused = session_registry.fail_spawn(reg, "u1", firstVoyageId, 14)
    assert.are.equal("ignored", staleWhileReused.action)
    assert.are.equal(constants.REJECT_REASON.STALE_VOYAGE, staleWhileReused.reason)
    assert.are.equal("u3", reg.spawnPoints[1].occupants[1])
    assert.are.equal(2, session_registry.get_occupied_capacity(reg))

    session_registry.leave_session(reg, "u3", 14)
    assert.are.equal(1, session_registry.get_occupied_capacity(reg))

    local retry = session_registry.handle_sync_request(reg, {
      accountKey = "u1",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "c1-reconnected",
    }, protocol.build_sync_request("req-berth-retry"), 20)
    assert.are.equal("snapshot", retry.action)
    assert.is_true(retry.retryRecovery)
    assert.are.equal(constants.RECOVERY_STATUS.RECOVERING, retry.session.recoveryStatus)
    assert.are.equal(constants.RECOVERY_STATUS.RECOVERING, retry.message.recoveryStatus)
    assert.is_nil(retry.session.voyageId)
    assert.is_false(retry.message.controllable)

    local respawned = session_registry.complete_recovery(reg, "u1", nil, 21)
    assert.are.equal("spawned", respawned.action)
    assert.are.equal(firstEntryId, respawned.session.entryId)
    assert.are_not.equal(firstVoyageId, respawned.session.voyageId)
    assert.are.equal("SpawnLocation#1", respawned.session.spawnPointId)
    assert.are.equal(1, respawned.session.slotIndex)
    assert.are.same({ x = 181.5, y = 0, z = 0 }, respawned.session.shipPosition)
    assert.are.equal(2, session_registry.get_occupied_capacity(reg))

    local staleAfterRespawn = session_registry.fail_spawn(reg, "u1", firstVoyageId, 22)
    assert.are.equal("ignored", staleAfterRespawn.action)
    assert.are.equal(constants.REJECT_REASON.STALE_VOYAGE, staleAfterRespawn.reason)
    assert.are.equal(respawned.session.voyageId, session_registry.get_session(reg, "u1").voyageId)
    assert.are.equal(2, session_registry.get_occupied_capacity(reg))
    assert.are.same({ x = 193.5, y = 0, z = 0 }, session_registry.get_session(reg, "u2").shipPosition)
  end)

  it("短时重连与同出船恢复不移位，正式离场释放原泊位", function()
    local harbor = scene_harbor()
    local reg = session_registry.new({
      runId = "berth-run-5",
      spawnPoints = scene_spawns(harbor),
      harbor = harbor,
    })

    local first = register(reg, "u1", "c1", 1)
    session_registry.update_ship_pose(reg, "u1", { x = 186.25, y = 0, z = 3.5 }, 72.5)
    session_registry.mark_disconnected(reg, "u1", 2)

    local resumed = register(reg, "u1", "c1-new", 3)
    assert.are.equal("reconnected", resumed.action)
    assert.are.equal(first.session.entryId, resumed.session.entryId)
    assert.are.equal(first.session.voyageId, resumed.session.voyageId)
    assert.are.equal("SpawnLocation#1", resumed.session.spawnPointId)
    assert.are.equal(1, resumed.session.slotIndex)
    assert.are.same({ x = 186.25, y = 0, z = 3.5 }, resumed.session.shipPosition)
    assert.are.equal(72.5, resumed.session.shipHeadingDeg)
    assert.are.equal(1, session_registry.get_occupied_capacity(reg))

    local recovered = session_registry.complete_recovery(reg, "u1", nil, 4)
    assert.are.equal("updated", recovered.action)
    assert.are.equal(first.session.voyageId, recovered.session.voyageId)
    assert.are.same({ x = 186.25, y = 0, z = 3.5 }, recovered.session.shipPosition)
    assert.are.equal(72.5, recovered.session.shipHeadingDeg)
    assert.are.equal(1, session_registry.get_occupied_capacity(reg))

    local second = register(reg, "u2", "c2", 5)
    assert.are.equal("spawned", second.action)
    assert.are.same({ x = 193.5, y = 0, z = 0 }, second.session.shipPosition)
    assert.are.equal(2, session_registry.get_occupied_capacity(reg))

    local left = session_registry.leave_session(reg, "u1", 6)
    assert.are.equal("cleanup_ship", left.action)
    assert.are.equal("SpawnLocation#1", left.spawnPointId)
    assert.are.equal(1, session_registry.get_occupied_capacity(reg))

    local replacement = register(reg, "u3", "c3", 7)
    assert.are.equal("spawned", replacement.action)
    assert.are.equal("SpawnLocation#1", replacement.session.spawnPointId)
    assert.are.same({ x = 181.5, y = 0, z = 0 }, replacement.session.shipPosition)
    assert.are.same({ x = 193.5, y = 0, z = 0 }, session_registry.get_session(reg, "u2").shipPosition)
    assert.are.equal(2, session_registry.get_occupied_capacity(reg))
  end)

  it("港内没有合法候选空位时不占用 slot，也不泄漏已占用计数", function()
    local reg = session_registry.new({
      runId = "berth-run-7",
      spawnPoints = {
        { id = "dock", position = { x = 181.5, y = 0, z = 0 }, headingDeg = 45, capacity = 2 },
      },
      harbor = {
        center = { x = 181.5, y = 0, z = 0 },
        berthArea = { minX = 180, maxX = 183, minZ = -1.5, maxZ = 1.5 },
        berths = {},
      },
    })

    local first = register(reg, "u1", "c1", 1)
    local rejected = register(reg, "u2", "c2", 2)
    assert.are.equal("spawned", first.action)
    assert.are.same({ x = 181.5, y = 0, z = 0 }, first.session.shipPosition)
    assert.are.equal(45, first.session.shipHeadingDeg)
    assert.are.equal("capacity_full", rejected.action)
    assert.are.equal(constants.REJECT_REASON.SPAWN_CAPACITY_FULL, rejected.reason)
    assert.are.equal(1, session_registry.get_occupied_capacity(reg))
    assert.is_nil(session_registry.get_session(reg, "u2"))

    session_registry.leave_session(reg, "u1", 3)
    assert.are.equal(0, session_registry.get_occupied_capacity(reg))
    local retry = register(reg, "u2", "c2", 4)
    assert.are.equal("spawned", retry.action)
    assert.are.equal(1, retry.session.slotIndex)
    assert.are.same({ x = 181.5, y = 0, z = 0 }, retry.session.shipPosition)
    assert.are.equal(1, session_registry.get_occupied_capacity(reg))
  end)

  it("旧调用未传 harbor 时保持原容量与出生点位置语义", function()
    local reg = session_registry.new({
      runId = "berth-run-6",
      spawnPoints = {
        { id = "legacy", position = { x = 10, y = 0, z = 20 }, headingDeg = 90, capacity = 2 },
      },
    })

    local first = register(reg, "u1", "c1", 1)
    local second = register(reg, "u2", "c2", 2)
    assert.are.equal(2, session_registry.get_total_capacity(reg))
    assert.are.same({ x = 10, y = 0, z = 20 }, first.session.shipPosition)
    assert.are.same({ x = 10, y = 0, z = 20 }, second.session.shipPosition)
    assert.are.equal(90, first.session.shipHeadingDeg)
    assert.are.equal(90, second.session.shipHeadingDeg)
    assert.are.equal(1, first.session.slotIndex)
    assert.are.equal(2, second.session.slotIndex)
    assert.are.equal(2, session_registry.get_occupied_capacity(reg))

    local failed = session_registry.fail_spawn(reg, "u1", first.session.voyageId, 3)
    assert.are.equal("spawn_failed", failed.action)
    assert.are.equal(1, session_registry.get_occupied_capacity(reg))
    assert.is_nil(reg.spawnPoints[1].occupants[1])
    assert.are.equal("u2", reg.spawnPoints[1].occupants[2])

    local sync = session_registry.handle_sync_request(reg, {
      accountKey = "u1",
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = "c1",
    }, protocol.build_sync_request("req-legacy-retry"), 4)
    assert.are.equal("snapshot", sync.action)
    assert.is_true(sync.retryRecovery)
    local retry = session_registry.complete_recovery(reg, "u1", nil, 5)
    assert.are.equal("spawned", retry.action)
    assert.are.equal(1, retry.session.slotIndex)
    assert.are.same({ x = 10, y = 0, z = 20 }, retry.session.shipPosition)
    assert.are.equal(2, session_registry.get_occupied_capacity(reg))
  end)
end)
