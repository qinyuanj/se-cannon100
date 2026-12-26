local protocol = require("common.m0.protocol")
local registry = require("server.rules.session_registry")
local sync = require("client.rules.sync_client")

local function join()
  local server = registry.new({ runId = "sea", spawnPoints = { { capacity = 2 } } })
  local sender = { accountKey = "alpha", actorKind = "player" }
  local client = sync.new({ runId = "alpha" })
  sync.set_network_ready(client, true)
  local request = sync.start_sync(client, 0).message
  local reply = registry.handle_sync_request(server, sender, request, 0)
  assert.are.equal("applied", sync.handle_server_message(client, reply.message, 0).action)
  return server, sender, client
end

local function salvo()
  return {
    kind = "salvo", id = "burst", voyageId = "sea:voyage:1", firedAt = 5,
    weapon = "cannon", ammo = "grape", side = "right", hullTier = 1, scale = 1,
    shipPosition = { x = 0, y = 0, z = 0 }, shipHeadingDeg = 90,
    origin = { x = 0, y = 1, z = 0 }, target = { x = 50, y = 0, z = 0 },
    duration = 1.25, inFlight = { 1, 2, 3 },
  }
end

describe("本人战斗同步", function()
  it("船位由引擎复制，下一次本人进度仍连续，手动重请相同状态能结束等待", function()
    local server, sender, client = join()
    for x = 1, 5 do
      registry.update_ship_pose(server, "alpha", { x = x, y = 0, z = 0 }, 90)
    end
    local progress = registry.update_progress_and_entitlements(server, "alpha", 3)
    assert.are.equal("applied", sync.handle_server_message(client, progress, 1).action)
    assert.are.equal(5, client.currentSnapshot.shipPosition.x)
    local request = sync.retry_sync(client, 2).message
    local repeatSync = registry.handle_sync_request(server, sender, request, 2)
    sync.handle_server_message(client, repeatSync.message, 2)
    assert.is_false(sync.get_status_summary(client).awaitingSnapshot)
    assert.are.equal("noop", sync.tick(client, 3).action)
    assert.are.equal(1, registry.get_occupied_capacity(server))
  end)

  it("旧协议与异构建首包均在占泊之前拒绝，客户端也拒绝异构建快照", function()
    local server = registry.new({ runId = "sea", spawnPoints = { { capacity = 1 } } })
    local sender = { accountKey = "alpha" }
    local request = protocol.build_sync_request("first")
    request.protocolVersion = 1
    assert.are.equal("protocol_mismatch", registry.handle_sync_request(server, sender, request, 0).reason)
    request = protocol.build_sync_request("another")
    request.buildTag = "other"
    assert.are.equal("protocol_mismatch", registry.handle_sync_request(server, sender, request, 0).reason)
    assert.are.equal(0, registry.get_occupied_capacity(server))
    local reply = registry.handle_sync_request(server, sender, protocol.build_sync_request("new"), 0)
    reply.message.buildTag = "other"
    assert.is_false(protocol.validate_sync_snapshot(reply.message))
  end)

  it("开火只上传有编号的点按、拖动或目标点意图，拒绝夹带的身份和裁定字段", function()
    local combat = require("common.m1.combat_protocol")
    local _, _, client = join()
    local drag = { weapon = "cannon", aimMode = "drag", direction = { x = 0.6, z = 0.8 }, rangeFraction = 0 }
    local request = sync.weapon_intent(client, drag, 0).message
    assert.are.equal("weapon_intent", request.type)
    assert.are.equal("sea:entry:1", request.entryId)
    assert.are.equal("sea:voyage:1", request.voyageId)
    assert.is_true(combat.validate_weapon_intent(request))
    for _, key in ipairs({ "userId", "accountKey", "damage", "cooldownUntil", "targetPlayer", "salvo" }) do
      request[key] = 99
      assert.is_false(combat.validate_weapon_intent(request))
      request[key] = nil
    end
    request.direction.x = math.huge
    assert.is_false(combat.validate_weapon_intent(request))
    assert.are.equal(0.6, drag.direction.x)
    local tap = { weapon = "torpedo", aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1 }
    local second = sync.weapon_intent(client, tap, 0).message
    assert.are_not.equal(request.operationId, second.operationId)
    assert.is_true(combat.validate_weapon_intent(second))
    tap.rangeFraction = 0.5
    assert.is_nil(sync.weapon_intent(client, tap, 0).message)
    local point = { weapon = "cannon", aimMode = "drag", target = { x = 7, y = 0, z = 8 } }
    assert.is_true(combat.validate_weapon_intent(sync.weapon_intent(client, point, 0).message))
    point.target.x = 0 / 0
    assert.is_nil(sync.weapon_intent(client, point, 0).message)
  end)

  it("只让当前船的可信请求进入规则，重放原操作返回原回执，无规则明确拒绝", function()
    local server, sender, client = join()
    local intent = { weapon = "cannon", aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1 }
    local msg = sync.weapon_intent(client, intent, 0).message
    local calls = 0
    local function rule(session, action, now)
      calls = calls + 1
      assert.are.equal("alpha", session.accountKey)
      assert.are.equal("cannon", action.weapon)
      assert.are.equal(5, now)
      return { accepted = false, reason = "in_harbor", cooldownUntil = 6 }
    end
    local function submit()
      return registry.handle_weapon_intent(server, sender, msg, 5, rule)
    end
    local voyage = msg.voyageId
    msg.voyageId = "old"
    assert.are.equal("stale_voyage", submit().reason)
    msg.voyageId = voyage
    msg.accountKey = "beta"
    assert.are.equal("invalid_payload", submit().reason)
    msg.accountKey = nil
    assert.are.equal(0, calls)
    local first = submit().message
    assert.are.equal("weapon_receipt", first.type)
    assert.are.equal("in_harbor", first.reason)
    assert.are.equal(6, first.cooldownUntil)
    assert.are.equal(msg.operationId, first.operationId)
    assert.are.same(first, submit().message)
    assert.are.equal(1, calls)
    local other = sync.weapon_intent(client, intent, 1).message
    local refused = registry.handle_weapon_intent(server, sender, other, 7)
    assert.is_false(refused.message.accepted)
    assert.are.equal("weapon_unhandled", refused.message.reason)
  end)

  it("漏收回执按原编号重发，齐射与冷却从原回执恢复，重复回执只应用一次", function()
    local server, sender, client = join()
    local intent = { weapon = "cannon", aimMode = "drag", target = { x = 50, y = 0, z = 0 } }
    local request = sync.weapon_intent(client, intent, 5).message
    local volley = salvo()
    local function fire()
      return { accepted = true, cooldownUntil = 7, salvo = volley }
    end
    local first = registry.handle_weapon_intent(server, sender, request, 5, fire).message
    volley.inFlight[1] = 99
    local resend = sync.tick(client, 6)
    assert.are.same(request, resend.message)
    local reply = registry.handle_weapon_intent(server, sender, resend.message, 6).message
    assert.are.same(first, reply)
    assert.are.same({ 1, 2, 3 }, reply.salvo.inFlight)
    local applied = sync.handle_server_message(client, reply, 6)
    assert.are.equal("receipt", applied.action)
    assert.are.equal(7, client.currentSnapshot.combat.cooldowns.cannon)
    assert.are.equal("ignored_receipt", sync.handle_server_message(client, reply, 6).action)
    assert.are.equal("noop", sync.tick(client, 7).action)
    local snapshot = registry.build_snapshot_for(server, "alpha")
    assert.are.equal(7, snapshot.combat.cooldowns.cannon)
    assert.are.equal(reply.snapshotVersion, snapshot.snapshotVersion)
  end)

  it("本人漏收成长与阵亡后，后续回执触发本人补发，旧包不倒退", function()
    local server, sender, client = join()
    local snapshot = client.currentSnapshot
    local growth = { level = 2, experience = 50, balance = 320, skills = { 10, 19 }, choices = { 1, 2, 6 } }
    local status = { cooldowns = {}, hp = 0, growth = growth, death = { id = "sink", reviveAt = 30 } }
    local lost = registry.update_combat_state(server, sender, snapshot.entryId, snapshot.voyageId, status)
    growth.balance = 0
    local req = sync.weapon_intent(client, {
      weapon = "cannon", aimMode = "tap", direction = { x = 1, z = 0 }, rangeFraction = 1,
    }, 5)
    local denied = registry.handle_weapon_intent(server, sender, req.message, 5).message
    local gap = sync.handle_server_message(client, denied, 5)
    assert.are.equal("version_gap_resync", gap.action)
    assert.are.equal("weapon_unhandled", gap.receipt.reason)
    local reply = registry.handle_sync_request(server, sender, gap.message, 6)
    local state = sync.handle_server_message(client, reply.message, 6).snapshot.combat
    assert.are.equal(320, state.growth.balance)
    assert.are.same({ 10, 19 }, state.growth.skills)
    assert.are.equal(30, state.death.reviveAt)
    assert.are.equal("ignored_stale_version", sync.handle_server_message(client, lost, 7).action)
    status.hp = -1
    assert.is_nil(registry.update_combat_state(server, sender, snapshot.entryId, snapshot.voyageId, status))
  end)
end)
