local protocol = require("common.protocol.protocol")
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
  it("本人、公开舰船与齐射只接受合法阶数和该阶武器的原始弹序号", function()
    local combat = require("common.protocol.combat_protocol")
    local area = require("server.rules.area_sync")
    local field = area.new(100)
    local server, sender, client = join()
    local snapshot = client.currentSnapshot
    local volley = salvo()
    volley.inFlight = { 18 }
    assert.is_false(area.publish(field, volley))
    volley.hullTier, volley.inFlight = 8, { 2 }
    assert.is_false(combat.valid_object(volley))
    assert.is_false(combat.valid_object({ id = "ship", kind = "ship", hullTier = 8, position = volley.origin }))
    assert.is_nil(registry.update_combat_state(server, sender, snapshot.entryId, snapshot.voyageId,
      { hullTier = 8, cooldowns = {} }))
    volley.hullTier, volley.inFlight = 7, { 2, 7, 18 }
    assert.is_true(area.publish(field, volley))
    volley.weapon, volley.side, volley.ammo = "torpedo", "bow", "salted_fish"
    volley.hullTier, volley.inFlight = 4, { 2 }
    assert.is_false(combat.valid_object(volley))
    volley.hullTier = 5
    assert.is_true(combat.valid_object(volley))
    volley.inFlight = { 3 }
    assert.is_false(combat.valid_object(volley))
  end)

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
    request.protocolVersion = 2
    assert.are.equal("protocol_mismatch", registry.handle_sync_request(server, sender, request, 0).reason)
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
    local combat = require("common.protocol.combat_protocol")
    local _, _, client = join()
    local drag = { weapon = "cannon", aimMode = "drag", direction = { x = 0.6, z = 0.8 }, rangeFraction = 0 }
    local request = sync.weapon_intent(client, drag, 0).message
    assert.are.equal("weapon_intent", request.type)
    assert.are.equal("sea:entry:1", request.entryId)
    assert.are.equal("sea:voyage:1", request.voyageId)
    assert.is_true(combat.validate_weapon_intent(request))
    request.connectionEpoch = nil
    assert.is_false(combat.validate_weapon_intent(request))
    request.connectionEpoch = 1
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

  it("各接收者独立进出视距，补当前拾取批次和仍在途弹，远端变化不占本人或本区版本", function()
    local area = require("server.rules.area_sync")
    local server, _, client = join()
    local field = area.new(10)
    local observer = registry.get_session(server, "alpha")
    observer.shipPosition.x = 200
    local personal = client.lastSnapshotVersion
    local request = sync.request_area(client, 5).message
    local initial = area.refresh(field, observer, 5, request)
    assert.are.equal("area_applied", sync.handle_server_message(client, initial, 5).action)
    local pickup = { kind = "pickup", id = "island", item = "chest", batch = 2, position = { x = 25, y = 0, z = 0 } }
    assert.is_true(area.publish(field, pickup))
    assert.is_true(area.publish(field, salvo()))
    assert.is_nil(area.refresh(field, observer, 5))
    assert.is_true(area.finish_shot(field, "burst", 2))
    observer.shipPosition.x = 25
    local enter = area.refresh(field, observer, 5.5)
    assert.are.equal("area_applied", sync.handle_server_message(client, enter, 5.5).action)
    assert.are.same({ 1, 3 }, client.area.objects.burst.inFlight)
    assert.are.equal(5, client.area.objects.burst.firedAt)
    assert.are.equal(2, client.area.objects.island.batch)
    assert.is_false(client.readiness.character)
    assert.are.equal(personal, client.lastSnapshotVersion)
    observer.shipPosition.x = 100
    local leave = area.refresh(field, observer, 5.6)
    sync.handle_server_message(client, leave, 5.6)
    assert.are.same({}, client.area.objects)
    sync.handle_server_message(client, enter, 5.7)
    assert.are.same({}, client.area.objects)
    observer.shipPosition.x = 25
    local reenter = area.refresh(field, observer, 7)
    sync.handle_server_message(client, reenter, 7)
    assert.is_nil(client.area.objects.burst)
    assert.are.equal(2, client.area.objects.island.batch)
  end)

  it("舰船移动触发视距重算但纯位置不补包，入视出视、重拉与状态变化附带最新位置", function()
    local area = require("server.rules.area_sync")
    local combat_protocol = require("common.protocol.combat_protocol")
    local field = area.new(10)
    local session = {
      entryId = "entry-observer", voyageId = "observer", connectionEpoch = 1,
      shipPosition = { x = 0, y = 0, z = 0 },
    }
    local ship = {
      kind = "ship", id = "target", position = { x = 2, y = 0, z = 0 },
      hp = 500, maxHp = 500, hullTier = 1, skin = "basic",
    }
    local bottle = {
      kind = "pickup", id = "bottle", item = "bottle", batch = 1, position = { x = 3, y = 0, z = 0 },
    }
    assert.is_true(area.publish(field, ship))
    assert.is_true(area.publish(field, bottle))
    local request = combat_protocol.build_area_request(session, "area-open")
    local initial = area.refresh(field, session, 5, request)
    assert.are.equal(1, initial.areaVersion)
    assert.is_not_nil(initial.objects.target)
    assert.is_not_nil(initial.objects.bottle)

    assert.is_true(area.move_ship(field, "target", { x = 6, y = 0, z = 1 }))
    assert.is_true(area.take_changes(field, 5.1))
    assert.is_nil(area.refresh(field, session, 5.1))
    assert.are.equal(1, field.views[session.entryId].version)
    assert.are.equal(6, field.objects.target.position.x)
    assert.are.equal(2, initial.objects.target.position.x)

    assert.is_false(area.move_ship(field, "target", { x = 6, y = 0, z = 1 }))
    assert.is_false(area.take_changes(field, 5.2))

    assert.is_true(area.move_ship(field, "target", { x = 12, y = 0, z = 0 }))
    local left = area.refresh(field, session, 5.3)
    assert.are.equal(2, left.areaVersion)
    assert.is_nil(left.objects.target)
    assert.are.same({ "target" }, left.removed)

    assert.is_true(area.move_ship(field, "target", { x = 5, y = 0, z = 0 }))
    local entered = area.refresh(field, session, 5.4)
    assert.are.equal(3, entered.areaVersion)
    assert.are.same({ x = 5, y = 0, z = 0 }, entered.objects.target.position)
    assert.are.equal(500, entered.objects.target.hp)

    assert.is_true(area.move_ship(field, "target", { x = 7, y = 0, z = 0 }))
    assert.is_true(area.take_changes(field, 5.45))
    assert.is_nil(area.refresh(field, session, 5.45))
    local pulled = area.refresh(
      field, session, 5.5, combat_protocol.build_area_request(session, "area-pull-pos", 3)
    )
    assert.are.equal(3, pulled.areaVersion)
    assert.are.same({ x = 7, y = 0, z = 0 }, pulled.objects.target.position)
    assert.is_not_nil(pulled.objects.bottle)

    assert.is_true(area.move_ship(field, "target", { x = 8, y = 0, z = 0 }))
    local damagedPublic = { hp = 400, maxHp = 500, hullTier = 1, skin = "basic" }
    assert.is_true(area.publish_ship(field, "target", { x = 9, y = 0, z = 0 }, damagedPublic))
    assert.is_true(area.move_ship(field, "target", { x = 9.5, y = 0, z = 0 }))
    local damaged = area.refresh(field, session, 5.6)
    assert.are.equal(4, damaged.areaVersion)
    assert.are.equal(400, damaged.objects.target.hp)
    assert.are.same({ x = 9.5, y = 0, z = 0 }, damaged.objects.target.position)
    assert.are.equal(2, initial.objects.target.position.x)
    assert.is_false(area.publish_ship(field, "target", { x = 9.5, y = 0, z = 0 }, damagedPublic))
  end)

  it("区域先丢响应再丢增量，只重请区域，期间本人回执正常到达，旧快照不能覆盖新对象", function()
    local area = require("server.rules.area_sync")
    local server, sender, client = join()
    local field = area.new(8)
    local observer = registry.get_session(server, "alpha")
    local request = sync.request_area(client, 0).message
    local lost = area.refresh(field, observer, 0, request)
    local retry = sync.tick(client, 1).message
    assert.are.same(request, retry)
    sync.handle_server_message(client, area.refresh(field, observer, 1, retry), 1)
    local bottle = { kind = "pickup", id = "sea", item = "bottle", batch = 1, position = { x = 0, y = 0, z = 0 } }
    area.publish(field, bottle)
    local delayed = area.refresh(field, observer, 2)
    bottle.batch = 2
    area.publish(field, bottle)
    local gap = sync.handle_server_message(client, area.refresh(field, observer, 3), 3)
    assert.are.equal("area_request", gap.message.type)
    assert.is_false(client.awaitingSnapshot)
    local fire = sync.weapon_intent(client, { weapon = "torpedo", aimMode = "tap",
      direction = { x = 1, z = 0 }, rangeFraction = 1 }, 3)
    local reply = registry.handle_weapon_intent(server, sender, fire.message, 3).message
    assert.are.equal("receipt", sync.handle_server_message(client, reply, 3).action)
    local fresh = area.refresh(field, observer, 3, gap.message)
    sync.handle_server_message(client, fresh, 3)
    sync.handle_server_message(client, delayed, 4)
    sync.handle_server_message(client, lost, 4)
    assert.are.equal(2, client.area.objects.sea.batch)
    assert.are.equal("noop", sync.tick(client, 5).action)
  end)

  it("命中只投递给相关玩家，清理最后一弹，晚到的观察者只见舰船当前血量", function()
    local area = require("server.rules.area_sync")
    local server, _, client = join()
    local field = area.new(10)
    local near = registry.get_session(server, "alpha")
    local far = registry.register_player(server, { accountKey = "beta" }, 0).session
    far.shipPosition.x = 500
    local ship = { id = "other-voyage", kind = "ship", hullTier = 1, skin = "basic", hp = 450,
      position = { x = 5, y = 0, z = 0 } }
    assert.is_true(area.publish(field, ship))
    local volley = salvo()
    volley.inFlight = { 3 }
    area.publish(field, volley)
    local request = sync.request_area(client, 5).message
    sync.handle_server_message(client, area.refresh(field, near, 5, request), 5)
    local combat = require("common.protocol.combat_protocol")
    local remote = area.refresh(field, far, 5, combat.build_area_request(far, "far"))
    assert.are.same({}, remote.objects)
    ship.hp = 350
    area.publish(field, ship)
    local finished, hit = area.finish_shot(field, "burst", 3, {
      position = ship.position, targetVoyageId = ship.id, hp = 350, radius = 2,
    })
    assert.is_true(finished)
    assert.is_false(area.finish_shot(field, "burst", 3))
    local delta = area.refresh(field, near, 5.1, nil, { hit })
    local change = sync.handle_server_message(client, delta, 5.1)
    assert.are.equal(3, change.hits[1].shotIndex)
    assert.are.equal("burst", change.hits[1].salvoId)
    assert.are.equal(350, client.area.objects[ship.id].hp)
    assert.is_nil(client.area.objects.burst)
    assert.is_nil(sync.handle_server_message(client, delta, 5.2).hits)
    assert.is_nil(area.refresh(field, far, 5.1, nil, { hit }))
    far.shipPosition.x = 0
    local late = area.refresh(field, far, 5.2)
    assert.are.equal(350, late.objects[ship.id].hp)
    assert.is_nil(late.hits)
    assert.is_nil(late.objects.burst)
    area.remove(field, ship.id)
    sync.handle_server_message(client, area.refresh(field, near, 6), 6)
    assert.are.same({}, client.area.objects)
  end)

  it("护盾命中经协议保留 surface/shieldedVoyageId 并投递给受击舰观察者", function()
    local area = require("server.rules.area_sync")
    local combat = require("common.protocol.combat_protocol")
    local field = area.new(10)
    local protected = {
      entryId = "protected-entry", voyageId = "protected-voyage", connectionEpoch = 1,
      shipPosition = { x = 500, y = 0, z = 0 },
    }
    local stranger = {
      entryId = "stranger-entry", voyageId = "stranger-voyage", connectionEpoch = 1,
      shipPosition = { x = 600, y = 0, z = 0 },
    }
    assert.is_not_nil(area.refresh(field, protected, 1, combat.build_area_request(protected, "r1")))
    assert.is_not_nil(area.refresh(field, stranger, 1, combat.build_area_request(stranger, "r2")))
    local volley = salvo()
    volley.inFlight = { 1 }
    area.publish(field, volley)
    local finished, hit = area.finish_shot(field, volley.id, 1, {
      position = { x = 0, y = 0.5, z = 0 }, radius = 2,
      surface = "shield", shieldedVoyageId = protected.voyageId,
    })
    assert.is_true(finished)
    assert.are.equal("shield", hit.surface)
    assert.are.equal(protected.voyageId, hit.shieldedVoyageId)
    assert.is_nil(hit.targetVoyageId)
    local delta = area.refresh(field, protected, 1.1, nil, { hit })
    assert.is_not_nil(delta)
    assert.are.equal(1, #delta.hits)
    assert.are.equal("shield", delta.hits[1].surface)
    assert.are.equal(protected.voyageId, delta.hits[1].shieldedVoyageId)
    assert.is_nil(area.refresh(field, stranger, 1.1, nil, { hit }))
  end)

  it("宝箱移除随同一增量公布胜者，附近可见，远处与重发不重复播报", function()
    local combat = require("common.protocol.combat_protocol")
    local area = require("server.rules.area_sync")
    local field = area.new(100)
    local _, _, client = join()
    local observer = client.currentSnapshot
    local position = { x = 5, y = 0, z = 0 }
    local box = { kind = "pickup", id = "box:1", item = "chest", batch = 1, position = position }
    assert.is_true(area.publish(field, box))
    local request = sync.request_area(client, 3).message
    sync.handle_server_message(client, area.refresh(field, observer, 3, request), 3)
    assert.are.same(box, client.area.objects[box.id])
    local far = {
      entryId = "other", voyageId = "far", connectionEpoch = 1, shipPosition = { x = 210, y = 0, z = 0 },
    }
    area.refresh(field, far, 3, combat.build_area_request(far, "far"))

    area.remove(field, box.id)
    local claims = { { id = box.id, item = box.item, batch = box.batch, position = position,
      voyageId = "winner", at = 4 } }
    local delta = area.refresh(field, observer, 4, nil, nil, claims)
    local applied = sync.handle_server_message(client, delta, 4)
    assert.are.same(claims, applied.claims)
    assert.is_nil(client.area.objects[box.id])
    assert.is_nil(sync.handle_server_message(client, delta, 4.1).claims)
    assert.is_nil(area.refresh(field, far, 4, nil, nil, claims))
    assert.is_nil(area.refresh(field, observer, 4, request, nil, claims).claims)
    delta.claims[1].balance = 100
    assert.is_false(combat.valid_area_message(delta))
  end)

  it("漏收带归属的增量后版本跳号，修复快照只补原缺口且不重播命中", function()
    local combat = require("common.protocol.combat_protocol")
    local area = require("server.rules.area_sync")
    local field = area.new(100)
    local _, _, client = join()
    local observer = client.currentSnapshot
    local position = { x = observer.shipPosition.x + 5, y = 0, z = observer.shipPosition.z }
    local box = { kind = "pickup", id = "box:1", item = "chest", batch = 1, position = position }
    assert.is_true(area.publish(field, box))
    local request = sync.request_area(client, 1).message
    assert.is_nil(request.appliedAreaVersion)
    local initial = area.refresh(field, observer, 1, request)
    assert.are.equal("area_applied", sync.handle_server_message(client, initial, 1).action)
    assert.are.equal(1, client.area.version)

    area.remove(field, box.id)
    local claims = { { id = box.id, item = box.item, batch = box.batch, position = position,
      voyageId = "winner", at = 2 } }
    local hits = { { salvoId = "burst", voyageId = "winner", shotIndex = 1, position = position, radius = 2 } }
    local lost = area.refresh(field, observer, 2, nil, hits, claims)
    assert.are.equal(2, lost.areaVersion)
    assert.are.same(claims, lost.claims)
    assert.are.same(hits, lost.hits)

    local bottle = { kind = "pickup", id = "bottle:2", item = "bottle", batch = 2,
      position = { x = position.x + 1, y = 0, z = position.z } }
    assert.is_true(area.publish(field, bottle))
    local v3 = area.refresh(field, observer, 3, nil, nil, nil)
    assert.are.equal(3, v3.areaVersion)
    local gap = sync.handle_server_message(client, v3, 3)
    assert.are.equal("send_area_request", gap.action)
    assert.are.equal(1, gap.message.appliedAreaVersion)

    local repair = area.refresh(field, observer, 3.1, gap.message, nil, nil)
    assert.are.equal("area_snapshot", repair.type)
    assert.are.equal(3, repair.areaVersion)
    assert.is_true(repair.claimReplay)
    assert.are.same(claims, repair.claims)
    assert.is_nil(repair.hits)
    assert.is_true(combat.valid_area_message(repair))
    local applied = sync.handle_server_message(client, repair, 3.1)
    assert.are.equal("area_applied", applied.action)
    assert.are.same(claims, applied.claims)
    assert.is_nil(applied.hits)
    assert.are.equal(3, client.area.version)
    assert.is_nil(client.area.objects[box.id])
    assert.are.equal(2, client.area.objects[bottle.id].batch)

    assert.are.equal("ignored_request", sync.handle_server_message(client, repair, 3.2).action)
    assert.are.equal("ignored_stale_version", sync.handle_server_message(client, lost, 3.3).action)
    assert.are.equal("noop", sync.tick(client, 4).action)
  end)

  it("心跳发现漏收归属后，丢失的修复快照可按原请求重取，应用后不再回放", function()
    local combat = require("common.protocol.combat_protocol")
    local area = require("server.rules.area_sync")
    local field = area.new(100)
    local _, _, client = join()
    local observer = client.currentSnapshot
    local position = { x = observer.shipPosition.x + 5, y = 0, z = observer.shipPosition.z }
    local box = { kind = "pickup", id = "box:1", item = "chest", batch = 1, position = position }
    assert.is_true(area.publish(field, box))
    local initial = area.refresh(field, observer, 10, sync.request_area(client, 10).message)
    assert.are.equal("area_applied", sync.handle_server_message(client, initial, 10).action)
    assert.are.equal(1, client.area.version)

    area.remove(field, box.id)
    local claims = { { id = box.id, item = box.item, batch = box.batch, position = position,
      voyageId = "winner", at = 11 } }
    local lost = area.refresh(field, observer, 11, nil, nil, claims)
    assert.are.equal(2, lost.areaVersion)
    assert.are.same(claims, lost.claims)

    local gap = sync.handle_server_message(client, combat.build_versions(observer, lost.areaVersion), 11.1)
    assert.are.equal("send_area_request", gap.action)
    assert.are.equal(1, gap.message.appliedAreaVersion)
    local firstRepair = area.refresh(field, observer, 11.2, gap.message)
    assert.is_true(firstRepair.claimReplay)
    assert.are.same(claims, firstRepair.claims)
    assert.is_nil(firstRepair.hits)
    local retry = sync.tick(client, 12.2)
    assert.are.equal("send_area_request", retry.action)
    assert.are.same(gap.message, retry.message)
    local secondRepair = area.refresh(field, observer, 12.2, retry.message)
    assert.are.equal("area_applied", sync.handle_server_message(client, secondRepair, 12.2).action)
    assert.are.same(claims, secondRepair.claims)
    assert.are.equal("ignored_request", sync.handle_server_message(client, firstRepair, 12.3).action)
    assert.are.equal("ignored_request", sync.handle_server_message(client, secondRepair, 12.4).action)

    local bottle = { kind = "pickup", id = "bottle:2", item = "bottle", batch = 2,
      position = { x = position.x + 1, y = 0, z = position.z } }
    assert.is_true(area.publish(field, bottle))
    local nextDelta = area.refresh(field, observer, 13)
    assert.are.equal(3, nextDelta.areaVersion)
    assert.is_nil(nextDelta.claims)
    local nextGap = sync.handle_server_message(client, combat.build_versions(observer, nextDelta.areaVersion), 13.1)
    assert.are.equal(2, nextGap.message.appliedAreaVersion)
    local noReplay = area.refresh(field, observer, 13.2, nextGap.message)
    assert.are.equal(3, noReplay.areaVersion)
    assert.is_nil(noReplay.claimReplay)
    assert.is_nil(noReplay.claims)
    assert.are.equal("area_applied", sync.handle_server_message(client, noReplay, 13.2).action)
    assert.is_nil(noReplay.claims)
    assert.are.equal("noop", sync.tick(client, 20).action)
  end)

  it("原请求、离场重进、换航次与换代连接都不回放旧归属", function()
    local combat = require("common.protocol.combat_protocol")
    local area = require("server.rules.area_sync")
    local function missed_claim()
      local field = area.new(100)
      local server, sender, client = join()
      local observer = registry.get_session(server, "alpha")
      local position = { x = observer.shipPosition.x + 5, y = 0, z = observer.shipPosition.z }
      local box = { kind = "pickup", id = "box:1", item = "chest", batch = 1, position = position }
      assert.is_true(area.publish(field, box))
      local initial = area.refresh(field, observer, 1, sync.request_area(client, 1).message)
      assert.are.equal("area_applied", sync.handle_server_message(client, initial, 1).action)
      area.remove(field, box.id)
      local claims = { { id = box.id, item = box.item, batch = box.batch, position = position,
        voyageId = "winner", at = 2 } }
      assert.are.same(claims, area.refresh(field, observer, 2, nil, nil, claims).claims)
      return { field = field, server = server, sender = sender, client = client, observer = observer }
    end

    local first = missed_claim()
    local plain = area.refresh(first.field, first.observer, 3,
      combat.build_area_request(first.observer, "plain"))
    assert.is_nil(plain.claimReplay)
    assert.is_nil(plain.claims)
    area.leave(first.field, first.observer.entryId)
    local rejoin = area.refresh(first.field, first.observer, 3.1,
      combat.build_area_request(first.observer, "rejoin", 1))
    assert.is_nil(rejoin.claimReplay)
    assert.is_nil(rejoin.claims)

    local second = missed_claim()
    second.observer.voyageId = "sea:voyage:next"
    local switched = area.refresh(second.field, second.observer, 3,
      combat.build_area_request(second.observer, "switch", 1))
    assert.are.equal("area_snapshot", switched.type)
    assert.is_nil(switched.claimReplay)
    assert.is_nil(switched.claims)

    local third = missed_claim()
    local oldEpoch = third.observer.connectionEpoch
    registry.mark_disconnected(third.server, "alpha", 3)
    local retry = sync.retry_sync(third.client, 3)
    local reply = registry.handle_sync_request(third.server, third.sender, retry.message, 3)
    assert.are.equal("applied", sync.handle_server_message(third.client, reply.message, 3).action)
    assert.is_nil(third.client.area.subscribed)
    assert.are.equal(0, third.client.area.version)
    local request = sync.request_area(third.client, 3.1).message
    assert.is_nil(request.appliedAreaVersion)
    local current = registry.get_session(third.server, "alpha")
    assert.are.equal(oldEpoch + 1, current.connectionEpoch)
    local fresh = area.refresh(third.field, current, 3.1, request)
    assert.is_nil(fresh.claimReplay)
    assert.is_nil(fresh.claims)
  end)

  it("视距外、超过保留时限与超过数量上限的归属不补发", function()
    local combat = require("common.protocol.combat_protocol")
    local area = require("server.rules.area_sync")
    local server, _, client = join()
    local near = registry.get_session(server, "alpha")
    near.shipPosition = { x = 0, y = 0, z = 0 }
    local far = registry.register_player(server, { accountKey = "beta" }, 0).session
    far.shipPosition = { x = 500, y = 0, z = 0 }
    local field = area.new(10)
    assert.are.equal("area_applied",
      sync.handle_server_message(client, area.refresh(field, near, 1, sync.request_area(client, 1).message), 1).action)
    local farRequest = combat.build_area_request(far, "far")
    assert.is_not_nil(area.refresh(field, far, 1, farRequest))
    local box = { kind = "pickup", id = "box:1", item = "chest", batch = 1, position = { x = 5, y = 0, z = 0 } }
    assert.is_true(area.publish(field, box))
    assert.are.equal(1, area.refresh(field, near, 1.1).areaVersion)
    local bottle = { kind = "pickup", id = "bottle:far", item = "bottle", batch = 1,
      position = { x = 500, y = 0, z = 0 } }
    assert.is_true(area.publish(field, bottle))
    assert.are.equal(1, area.refresh(field, far, 1.2).areaVersion)
    area.remove(field, box.id)
    local claims = { { id = box.id, item = box.item, batch = box.batch, position = box.position,
      voyageId = "winner", at = 2 } }
    assert.are.same(claims, area.refresh(field, near, 2, nil, nil, claims).claims)
    assert.is_nil(area.refresh(field, far, 2, nil, nil, claims))
    local farRepair = area.refresh(field, far, 2.1, combat.build_area_request(far, "far-repair", 0))
    assert.is_nil(farRepair.claimReplay)
    assert.is_nil(farRepair.claims)

    local expired = area.refresh(field, near, 2 + area.CLAIM_REPLAY_SECONDS + 0.1,
      combat.build_area_request(near, "expired", 1))
    assert.is_nil(expired.claimReplay)
    assert.is_nil(expired.claims)

    local fieldMany = area.new(100)
    local many, _, manyClient = join()
    local watcher = registry.get_session(many, "alpha")
    assert.are.equal("area_applied", sync.handle_server_message(manyClient,
      area.refresh(fieldMany, watcher, 3, sync.request_area(manyClient, 3).message), 3).action)
    local burst = {}
    for index = 1, area.CLAIM_REPLAY_LIMIT + 1 do
      burst[index] = { id = "bottle:" .. index, item = "bottle", batch = index, voyageId = "winner",
        position = { x = 1, y = 0, z = 0 }, at = 4 }
    end
    local delta = area.refresh(fieldMany, watcher, 4, nil, nil, burst)
    assert.are.equal(#burst, #delta.claims)
    local repair = area.refresh(fieldMany, watcher, 4.1, combat.build_area_request(watcher, "bounded", 0))
    assert.is_true(repair.claimReplay)
    assert.are.equal(area.CLAIM_REPLAY_LIMIT, #repair.claims)
    assert.are.equal("bottle:2", repair.claims[1].id)
    assert.are.equal("bottle:" .. (#burst), repair.claims[#repair.claims].id)
  end)

  it("区域请求与修复标记保持可选且拒绝伪造的修复快照", function()
    local combat = require("common.protocol.combat_protocol")
    local server, _, client = join()
    local observer = registry.get_session(server, "alpha")
    local request = combat.build_area_request(observer, "probe")
    assert.is_nil(request.appliedAreaVersion)
    assert.is_true(combat.valid_area_request(request))
    request.appliedAreaVersion = 0
    assert.is_true(combat.valid_area_request(request))
    request.appliedAreaVersion = -1
    assert.is_false(combat.valid_area_request(request))
    request.appliedAreaVersion = 1.5
    assert.is_false(combat.valid_area_request(request))
    request.appliedAreaVersion = 2
    assert.is_true(combat.valid_area_request(request))

    local claims = { { id = "box:1", item = "chest", batch = 1, position = { x = 1, y = 0, z = 0 },
      voyageId = "winner", at = 4 } }
    local replay = combat.build_area_message(observer, 2, request, {}, {}, nil, claims)
    assert.is_true(replay.claimReplay)
    assert.is_true(combat.valid_area_message(replay))
    replay.claimReplay = false
    assert.is_false(combat.valid_area_message(replay))
    replay.claimReplay = nil
    assert.is_false(combat.valid_area_message(replay))
    local plain = combat.build_area_message(observer, 2, request, {}, {})
    assert.is_nil(plain.claimReplay)
    assert.is_nil(plain.claims)
    assert.is_true(combat.valid_area_message(plain))
    local delta = combat.build_area_message(observer, 2, nil, {}, {}, nil, claims)
    assert.is_nil(delta.claimReplay)
    assert.is_true(combat.valid_area_message(delta))
    delta.claimReplay = true
    assert.is_false(combat.valid_area_message(delta))

    local area = require("server.rules.area_sync")
    local field = area.new(100)
    local fresh = area.refresh(field, observer, 1, sync.request_area(client, 1).message)
    assert.are.equal("area_applied", sync.handle_server_message(client, fresh, 1).action)
    local forged = combat.copy(replay)
    forged.claimReplay = true
    forged.requestId = "forged"
    assert.are.equal("ignored_request", sync.handle_server_message(client, forged, 2).action)
    forged.claimReplay = false
    assert.are.equal("ignored_invalid", sync.handle_server_message(client, forged, 2).action)
  end)

  it("拾取结果仅下发本人，拒收伪造的行号、额外字段和非法截止时间", function()
    local combat = require("common.protocol.combat_protocol")
    local state = {
      cooldowns = {}, boostUntil = 14, stormUntil = 17, rainUntil = 9,
      pickup = { id = "b:7", row = 17, status = "confirmed", at = 7, moved = false },
    }
    assert.is_true(combat.valid_state(state))
    state.pickup.row = 19
    assert.is_false(combat.valid_state(state))
    state.pickup.row = 17
    state.pickup.ownerKey = "forged"
    assert.is_false(combat.valid_state(state))
    state.pickup.ownerKey = nil
    state.rainUntil = math.huge
    assert.is_false(combat.valid_state(state))
  end)

  it("已就绪后迟到的拒绝不再让商店回到失败态，旧协议拒绝也不终止新请求", function()
    local _, _, client = join()
    local late = protocol.build_sync_rejected(client.currentSnapshot.requestId, "protocol_mismatch")
    sync.handle_server_message(client, late, 1)
    assert.are.equal("ready", sync.get_status_summary(client).recoveryStatus)
    local current = sync.retry_sync(client, 2).message
    local old = protocol.build_sync_rejected(current.requestId, "invalid_payload")
    old.protocolVersion = 1
    sync.handle_server_message(client, old, 2)
    assert.is_true(sync.get_status_summary(client).awaitingSnapshot)
    assert.are.equal(current.requestId, sync.tick(client, 3).message.requestId)
  end)

  it("命中表面字段向后兼容，仅接纳合法表面与护盾组合", function()
    local combat = require("common.protocol.combat_protocol")
    local base = {
      salvoId = "burst", voyageId = "winner", shotIndex = 1,
      position = { x = 1, y = 0, z = 2 }, radius = 2,
    }
    assert.is_true(combat.valid_hit(base))
    local function with(extra)
      local hit = combat.copy(base)
      for key, value in pairs(extra) do hit[key] = value end
      return hit
    end
    for _, surface in ipairs({ "ship", "chest", "terrain", "gate", "boundary", "water" }) do
      local hit = with({ surface = surface })
      if surface == "ship" then hit.targetVoyageId, hit.hp = "victim", 350 end
      assert.is_true(combat.valid_hit(hit), surface)
    end
    assert.is_true(combat.valid_hit(with({
      surface = "shield", shieldedVoyageId = "protected",
    })))
    assert.is_true(combat.valid_hit(with({
      surface = "ship", targetVoyageId = "victim", hp = 0, deathId = "victim:death",
    })))
    assert.is_false(combat.valid_hit(with({ surface = "island" })))
    assert.is_false(combat.valid_hit(with({ surface = 3 })))
    assert.is_false(combat.valid_hit(with({ shieldedVoyageId = "protected" })))
    assert.is_false(combat.valid_hit(with({ surface = "ship", shieldedVoyageId = "protected" })))
    assert.is_false(combat.valid_hit(with({ surface = "shield" })))
    assert.is_false(combat.valid_hit(with({
      surface = "shield", shieldedVoyageId = "protected", targetVoyageId = "victim",
    })))
    assert.is_false(combat.valid_hit(with({
      surface = "shield", shieldedVoyageId = "protected", hp = 500,
    })))
    assert.is_false(combat.valid_hit(with({
      surface = "shield", shieldedVoyageId = "protected", deathId = "victim:death",
    })))
    assert.is_false(combat.valid_hit(with({ surface = "ship", extra = true })))

    local session = { entryId = "entry", voyageId = "winner", connectionEpoch = 1 }
    local delta = combat.build_area_message(
      session, 2, nil, {}, {}, { with({ surface = "shield", shieldedVoyageId = "protected" }) }
    )
    assert.is_true(combat.valid_area_message(delta))
    delta.hits[1].shieldedVoyageId = nil
    assert.is_false(combat.valid_area_message(delta))
  end)

  it("公域战舰可选持续状态字段接纳旧报文，非法层数/额外 rainUntil 与 ram 被协议拒绝", function()
    local combat = require("common.protocol.combat_protocol")
    local base = { kind = "ship", id = "s1", position = { x = 0, y = 0, z = 0 }, hp = 500 }
    assert.is_true(combat.valid_object(base))
    local withState = combat.copy(base)
    withState.igniteStacks, withState.chainStacks, withState.repairUntil = 10, 3, 123.5
    assert.is_true(combat.valid_object(withState))
    for _, fields in ipairs({
      { igniteStacks = 0 }, { igniteStacks = 11 }, { igniteStacks = 1.5 },
      { chainStacks = 0 }, { chainStacks = 4 }, { chainStacks = 2.5 },
      { repairUntil = "12" }, { repairUntil = 0 / 0 }, { rainUntil = 10 },
    }) do
      local bad = combat.copy(base)
      for key, value in pairs(fields) do bad[key] = value end
      assert.is_false(combat.valid_object(bad))
    end
    local session = { entryId = "entry", voyageId = "winner", connectionEpoch = 1 }
    local old = combat.build_area_message(session, 1, nil, { s1 = base }, {}, nil, nil)
    assert.is_true(combat.valid_area_message(old))
    assert.is_nil(old.rams)
    local ram = { voyageId = "a", targetVoyageId = "b", position = { x = 1, y = 0, z = 2 } }
    local delta = combat.build_area_message(session, 2, nil, {}, {}, nil, nil, { ram })
    assert.is_true(combat.valid_area_message(delta))
    assert.are.equal(1, #delta.rams)
    assert.is_false(combat.valid_area_message(combat.build_area_message(
      session, 2, nil, {}, {}, nil, nil, { { voyageId = "a", targetVoyageId = "a", position = ram.position } }
    )))
    assert.is_false(combat.valid_area_message(combat.build_area_message(
      session, 2, nil, {}, {}, nil, nil, { { voyageId = "a", targetVoyageId = "b", position = ram.position, extra = true } }
    )))
    local snapshot = combat.build_area_message(session, 1, { requestId = "area-1" }, {}, {}, nil, nil)
    snapshot.rams = { ram }
    assert.is_false(combat.valid_area_message(snapshot))
  end)

  it("公域战舰仅层数与损管起止触发差量，归零/过期立即省略且普通巡航稳态零增发", function()
    local combat = require("common.protocol.combat_protocol")
    local area = require("server.rules.area_sync")
    local field = area.new(100)
    local session = {
      entryId = "entry", voyageId = "watcher", connectionEpoch = 1,
      shipPosition = { x = 0, y = 0, z = 0 },
    }
    local request = combat.build_area_request(session, "area-state", nil)
    local state = { hp = 500, maxHp = 500, hullTier = 1, streak = 0 }
    assert.is_true(area.publish_ship(field, "s1", { x = 1, y = 0, z = 0 }, state, 10))
    local snapshot = area.refresh(field, session, 10, request)
    assert.is_not_nil(snapshot)
    assert.is_nil(snapshot.objects.s1.igniteStacks)
    assert.is_true(area.take_changes(field, 10))
    assert.is_nil(area.refresh(field, session, 10))
    assert.is_false(area.publish_ship(field, "s1", { x = 1, y = 0, z = 0 }, state, 10))

    state.igniteStacks = 3
    assert.is_true(area.publish_ship(field, "s1", { x = 1, y = 0, z = 0 }, state, 10))
    local ignited = area.refresh(field, session, 10)
    assert.are.equal(3, ignited.objects.s1.igniteStacks)
    assert.is_nil(ignited.objects.s1.chainStacks)
    assert.is_nil(ignited.objects.s1.repairUntil)
    assert.is_false(area.publish_ship(field, "s1", { x = 1, y = 0, z = 0 }, state, 10))

    state.chainStacks, state.repairUntil = 2, 20
    assert.is_true(area.publish_ship(field, "s1", { x = 1, y = 0, z = 0 }, state, 10))
    local both = area.refresh(field, session, 10)
    assert.are.equal(2, both.objects.s1.chainStacks)
    assert.are.equal(20, both.objects.s1.repairUntil)

    assert.is_true(area.take_changes(field, 20))
    local expired = area.refresh(field, session, 20)
    assert.is_nil(expired.objects.s1.repairUntil)
    assert.are.equal(3, expired.objects.s1.igniteStacks)
    assert.are.equal(2, expired.objects.s1.chainStacks)

    state.igniteStacks, state.chainStacks = 0, 0
    assert.is_true(area.publish_ship(field, "s1", { x = 1, y = 0, z = 0 }, state, 20))
    local cleared = area.refresh(field, session, 20)
    assert.is_nil(cleared.objects.s1.igniteStacks)
    assert.is_nil(cleared.objects.s1.chainStacks)
    state.repairUntil = 20
    assert.is_false(area.publish_ship(field, "s1", { x = 1, y = 0, z = 0 }, state, 20))
    state.repairUntil = 21
    assert.is_true(area.publish_ship(field, "s1", { x = 1, y = 0, z = 0 }, state, 20))
    local active = area.refresh(field, session, 20)
    assert.are.equal(21, active.objects.s1.repairUntil)
  end)

  it("无畏撞击经区域增量仅投递给当事双方与 35m 内近战观察者，客户端透传且快照不含", function()
    local area = require("server.rules.area_sync")
    local combat = require("common.protocol.combat_protocol")
    local server = registry.new({ runId = "sea", spawnPoints = { { capacity = 4 } } })
    local function join_at(accountKey, x)
      local joined = registry.register_player(server, { accountKey = accountKey }, 0).session
      joined.shipPosition.x = x
      return joined
    end
    local actor = join_at("actor", 500)
    local victim = join_at("victim", -3)
    local near = join_at("near", 30)
    local far = join_at("far", 40)
    local field = area.new(100)
    for _, session in ipairs({ actor, victim, near, far }) do
      assert.is_not_nil(area.refresh(field, session, 1, combat.build_area_request(session, "area-" .. session.entryId)))
    end
    local ram = {
      voyageId = actor.voyageId, targetVoyageId = victim.voyageId, position = { x = 0, y = 0, z = 0 },
    }
    local forNear = area.refresh(field, near, 2, nil, nil, nil, { ram })
    assert.are.equal(1, #forNear.rams)
    assert.are.equal(actor.voyageId, forNear.rams[1].voyageId)
    assert.is_nil(area.refresh(field, far, 2, nil, nil, nil, { ram }))
    local forActor = area.refresh(field, actor, 2, nil, nil, nil, { ram })
    assert.are.equal(victim.voyageId, forActor.rams[1].targetVoyageId)
    local forVictim = area.refresh(field, victim, 2, nil, nil, nil, { ram })
    assert.are.equal(actor.voyageId, forVictim.rams[1].voyageId)
    assert.is_nil(area.refresh(field, near, 3, combat.build_area_request(near, "area-again")).rams)
  end)
end)
