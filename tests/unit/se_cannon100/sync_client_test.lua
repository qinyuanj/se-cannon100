local constants = require("common.core.constants")
local protocol = require("common.protocol.protocol")
local combat = require("common.protocol.combat_protocol")
local sync_client = require("client.rules.sync_client")

local function make_ready_snapshot(requestId, entryId, voyageId, version, progress)
  return protocol.build_sync_snapshot({
    requestId = requestId,
    recoveryStatus = constants.RECOVERY_STATUS.READY,
    entryId = entryId,
    voyageId = voyageId,
    snapshotVersion = version,
    shipPosition = { x = 10, y = 0, z = 20 },
    shipHeadingDeg = 90,
    confirmedProgress = progress or 0,
    entitlements = { autoAimOwned = false, autoAimEnabled = false, diamondBalance = 0 },
    controllable = true,
  })
end

describe("client.rules.sync_client 同步补发、超时、版本筛选与独立就绪", function()
  it("强制先注册监听（网络就绪）再发快照请求，且场景、角色、网络独立判定不阻塞", function()
    local client = sync_client.new({ runId = "cli-run-1" })

    -- 未注册监听前拒绝发起同步请求
    local blocked = sync_client.start_sync(client, 0)
    assert.are.equal("blocked_network_not_ready", blocked.action)

    -- 仅网络就绪即可发起请求，不等待场景或角色
    sync_client.set_network_ready(client, true)
    local started = sync_client.start_sync(client, 0)
    assert.are.equal("send_sync_request", started.action)
    assert.are.equal(constants.MESSAGE_TYPES.SYNC_REQUEST, started.message.type)
    assert.is_false(client.readiness.scene)
    assert.is_false(client.readiness.character)
    assert.is_true(client.readiness.network)

    -- 场景就绪独立推进，不依赖角色
    sync_client.set_scene_ready(client, true)
    assert.is_true(client.readiness.scene)
    assert.is_false(client.readiness.character)
  end)

  it("首包丢失时每秒补发一次、最多补发 10 次并沿用同一请求编号，超时后停留恢复/重试态且不在本地建档建船", function()
    local client = sync_client.new({ runId = "cli-run-2" })
    sync_client.set_network_ready(client, true)

    local initial = sync_client.start_sync(client, 0)
    local reqId = initial.message.requestId
    assert.are.equal("send_sync_request", initial.action)

    -- 未满 1 秒不补发
    assert.are.equal("noop", sync_client.tick(client, 0.5).action)

    -- 第 1～10 秒共补发 10 次，且全部沿用同一请求编号
    for second = 1, constants.SYNC_MAX_RETRY_COUNT do
      local step = sync_client.tick(client, second)
      assert.are.equal("send_sync_request", step.action)
      assert.are.equal(reqId, step.message.requestId)
      assert.are.equal(second, step.retriesUsed)
    end

    -- 第 11 秒进入超时恢复/重试态，不再补发，且本地无船无快照
    local timedOut = sync_client.tick(client, constants.SYNC_MAX_RETRY_COUNT + 1)
    assert.are.equal("sync_timed_out", timedOut.action)
    assert.are.equal(constants.RECOVERY_STATUS.TIMED_OUT, client.recoveryStatus)
    assert.is_nil(client.currentSnapshot)
    assert.is_false(client.hasAuthorizedShip)
    assert.are.equal("noop", sync_client.tick(client, 20).action)

    -- 手动重试分配新的请求编号
    local retried = sync_client.retry_sync(client, 25)
    assert.are.equal("send_sync_request", retried.action)
    assert.are_not.equal(reqId, retried.message.requestId)
  end)

  it("忽略非当前请求回包；收到匹配当前请求的恢复中与可操控快照后停止补发", function()
    local client = sync_client.new({ runId = "cli-run-3" })
    sync_client.set_network_ready(client, true)
    sync_client.set_scene_ready(client, true)
    sync_client.set_character_ready(client, true, "char-1")

    local started = sync_client.start_sync(client, 0)
    local reqId = started.message.requestId

    -- 错请求编号被丢弃且继续补发
    local wrongRes = sync_client.handle_server_message(
      client,
      make_ready_snapshot("other-req", "entry-1", "voyage-1", 1),
      0.5
    )
    assert.are.equal("ignored_request", wrongRes.action)
    assert.are.equal("send_sync_request", sync_client.tick(client, 1).action)

    -- 匹配当前请求的恢复中快照停止补发，但不建船
    local recoveringMsg = protocol.build_sync_snapshot({
      requestId = reqId,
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
    local recRes = sync_client.handle_server_message(client, recoveringMsg, 1.2)
    assert.are.equal("applied", recRes.action)
    assert.are.equal(constants.RECOVERY_STATUS.RECOVERING, client.recoveryStatus)
    assert.is_false(client.hasAuthorizedShip)
    assert.are.equal("noop", sync_client.tick(client, 2).action)

    -- 恢复完成推送版本 2 可操控快照，触发表现挂接
    local readyRes = sync_client.handle_server_message(
      client,
      make_ready_snapshot(reqId, "entry-1", "voyage-1", 2, 1),
      1.5
    )
    assert.are.equal("applied", readyRes.action)
    assert.is_true(client.hasAuthorizedShip)
    assert.is_true(readyRes.shouldBindPresentation)
    assert.are.equal(1, client.currentSnapshot.confirmedProgress)
  end)

  it("阵亡快照保留航次收取在途命中，角色重建也不再挂接旧船", function()
    local client = sync_client.new({ runId = "sunk" })
    sync_client.set_network_ready(client, true)
    sync_client.set_scene_ready(client, true)
    sync_client.set_character_ready(client, true, "char-1")
    local req = sync_client.start_sync(client, 0).requestId
    local first = make_ready_snapshot(req, "entry", "old", 1)
    assert.is_true(sync_client.handle_server_message(client, first, 1).shouldBindPresentation)
    local area = sync_client.request_area(client, 1).message
    local full = combat.build_area_message(first, 1, area, {})
    assert.are.equal("area_applied", sync_client.handle_server_message(client, full, 1).action)
    local sunk = make_ready_snapshot(req, "entry", "old", 2)
    sunk.controllable = false
    sunk.combat = { hp = 0, cooldowns = {}, death = { id = "death1", reviveAt = 18 } }
    local result = sync_client.handle_server_message(client, sunk, 2)
    assert.are.equal("applied", result.action)
    assert.is_false(result.shouldBindPresentation)
    assert.are.equal("old", client.currentSnapshot.voyageId)
    local hit = { salvoId = "shot", voyageId = "old", shotIndex = 1, position = first.shipPosition }
    local delta = combat.build_area_message(sunk, 2, nil, {}, { "old" }, { hit })
    assert.are.same({ hit }, sync_client.handle_server_message(client, delta, 3).hits)
    sync_client.set_character_ready(client, false)
    assert.are_not.equal("bind_presentation", sync_client.set_character_ready(client, true, "char-2").action)
    local fresh = make_ready_snapshot(req, "entry", "new", 3)
    assert.is_true(sync_client.handle_server_message(client, fresh, 18).shouldBindPresentation)
  end)

  it("丢弃旧入场与旧版本快照，检测到版本缺失时触发重发并正常收敛", function()
    local client = sync_client.new({ runId = "cli-run-4" })
    sync_client.set_network_ready(client, true)

    local s1 = sync_client.start_sync(client, 0)
    local applied1 = sync_client.handle_server_message(
      client,
      make_ready_snapshot(s1.message.requestId, "entry-1", "voyage-1", 1),
      0.2
    )
    assert.are.equal("applied", applied1.action)

    -- 旧版本或同版本被丢弃
    local dupVer = sync_client.handle_server_message(
      client,
      make_ready_snapshot(s1.message.requestId, "entry-1", "voyage-1", 1),
      0.3
    )
    assert.are.equal("ignored_stale_version", dupVer.action)

    -- 缺版本（从 1 跳到 3）触发重新请求
    local gap = sync_client.handle_server_message(
      client,
      make_ready_snapshot("server-push", "entry-1", "voyage-1", 3),
      0.5
    )
    assert.are.equal("version_gap_resync", gap.action)
    assert.are.equal(constants.MESSAGE_TYPES.SYNC_REQUEST, gap.message.type)
    assert.are_not.equal(s1.message.requestId, gap.message.requestId)

    -- 收到补发请求的响应 v=3，正常收敛不循环
    local recovered = sync_client.handle_server_message(
      client,
      make_ready_snapshot(gap.message.requestId, "entry-1", "voyage-1", 3, 2),
      0.8
    )
    assert.are.equal("applied", recovered.action)
    assert.are.equal(3, client.lastSnapshotVersion)

    -- 正式离场并开始新入场后，旧入场 entry-1 的迟到包被丢弃
    sync_client.mark_entry_closed(client, "entry-1")
    local s2 = sync_client.retry_sync(client, 5)
    local lateOldEntry = sync_client.handle_server_message(
      client,
      make_ready_snapshot(s2.message.requestId, "entry-1", "voyage-1", 4),
      5.2
    )
    assert.are.equal("ignored_entry", lateOldEntry.action)

    local newEntry = sync_client.handle_server_message(
      client,
      make_ready_snapshot(s2.message.requestId, "entry-2", "voyage-2", 1),
      5.3
    )
    assert.are.equal("applied", newEntry.action)
    assert.are.equal("entry-2", client.activeEntryId)
  end)

  it("角色晚到或重建仅触发重新挂接表现，不重置当前快照或发起新同步", function()
    local client = sync_client.new({ runId = "cli-run-5" })
    sync_client.set_network_ready(client, true)
    sync_client.set_scene_ready(client, true)

    -- 角色尚未到达时先完成网络快照恢复
    local s1 = sync_client.start_sync(client, 0)
    local applied = sync_client.handle_server_message(
      client,
      make_ready_snapshot(s1.message.requestId, "entry-1", "voyage-1", 1),
      0.2
    )
    assert.are.equal("applied", applied.action)
    assert.is_false(applied.shouldBindPresentation)

    -- 角色晚到：触发挂接角色、外观与相机
    local lateChar = sync_client.set_character_ready(client, true, "char-first")
    assert.are.equal("bind_presentation", lateChar.action)
    assert.are.equal("entry-1", lateChar.entryId)
    assert.are.equal("voyage-1", lateChar.voyageId)
    assert.are.equal("char-first", lateChar.characterId)

    -- 角色重建：仍只触发重新挂接，沿用同一 entryId 与 voyageId
    local rebuiltChar = sync_client.set_character_ready(client, true, "char-rebuilt")
    assert.are.equal("bind_presentation", rebuiltChar.action)
    assert.are.equal("entry-1", rebuiltChar.entryId)
    assert.are.equal("voyage-1", rebuiltChar.voyageId)
    assert.are.equal("char-rebuilt", rebuiltChar.characterId)
    assert.is_false(client.awaitingSnapshot)
  end)

  it("收到协议拒绝回包时停止补发、停留失败态且不在本地新建船", function()
    local client = sync_client.new({ runId = "cli-run-6" })
    sync_client.set_network_ready(client, true)
    local s1 = sync_client.start_sync(client, 0)

    local rejected = sync_client.handle_server_message(
      client,
      protocol.build_sync_rejected(s1.message.requestId, constants.REJECT_REASON.PROTOCOL_MISMATCH),
      0.2
    )
    assert.are.equal("rejected", rejected.action)
    assert.are.equal(constants.REJECT_REASON.PROTOCOL_MISMATCH, rejected.reason)
    assert.are.equal(constants.RECOVERY_STATUS.FAILED, client.recoveryStatus)
    assert.is_false(client.hasAuthorizedShip)
    assert.are.equal("noop", sync_client.tick(client, 2).action)

    local summary = sync_client.get_status_summary(client)
    assert.are.equal(constants.RECOVERY_STATUS.FAILED, summary.recoveryStatus)
    assert.are.equal(constants.REJECT_REASON.PROTOCOL_MISMATCH, summary.lastRejectReason)

    sync_client.retry_sync(client, 3)
    assert.is_nil(sync_client.get_status_summary(client).lastRejectReason)
  end)
end)
